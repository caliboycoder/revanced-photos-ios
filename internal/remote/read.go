package remote

// Ranged reads of files on a server, for the app's thumbnails: ImageIO and AVFoundation
// read the few parts of a photo or video they need (an embedded preview, a movie's
// index and first frame) instead of the whole file. SMB connections are kept for a
// few seconds between reads, because a thumbnail takes several of them.

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

// ReadMax bounds one read: its reply (base64, about 4/3 of it) must stay under the
// core's message limit (service.MaxMessage, 60,000 bytes), or it is refused whole.
const ReadMax = 40 << 10

// ReadFileMax bounds one read into a file (ReadToFile): a whole photo for a thumbnail.
const ReadFileMax = 16 << 20

// ReadTimeout bounds one read.
var ReadTimeout = 60 * time.Second

// Read returns up to n bytes of the file at p from offset (fewer at its end, none past
// it) and the file's size.
func Read(ctx context.Context, s Server, p string, offset int64, n int) ([]byte, int64, error) {
	if n > ReadMax {
		return nil, 0, ErrInvalid
	}
	return read(ctx, s, p, offset, n)
}

// ReadToFile writes up to n bytes of the file at p from offset into a new file in dir
// and returns its name, the bytes written and the file's size. One read on the server
// (one open, then reads in order) instead of many small ones.
func ReadToFile(ctx context.Context, s Server, p string, offset int64, n int, dir string) (string, int64, int64, error) {
	if n > ReadFileMax {
		return "", 0, 0, ErrInvalid
	}
	data, size, err := read(ctx, s, p, offset, n)
	if err != nil {
		return "", 0, 0, err
	}
	f, err := os.CreateTemp(dir, ".read-*")
	if err != nil {
		return "", 0, 0, ErrInvalid
	}
	_, err = f.Write(data)
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		_ = os.Remove(f.Name())
		if errors.Is(err, syscall.ENOSPC) {
			return "", 0, 0, ErrNoSpace
		}
		return "", 0, 0, ErrServer
	}
	return filepath.Base(f.Name()), int64(len(data)), size, nil
}

func read(ctx context.Context, s Server, p string, offset int64, n int) ([]byte, int64, error) {
	if !validPath(p) || strings.Trim(p, "/") == "" || offset < 0 || n <= 0 {
		return nil, 0, ErrInvalid
	}
	ctx, cancel := context.WithTimeout(ctx, ReadTimeout)
	defer cancel()
	var data []byte
	var size int64
	var err error
	switch s.Kind {
	case "smb":
		data, size, err = readSMB(ctx, s, p, offset, n)
	case "webdav":
		var dav *davClient
		if dav, err = cachedDAV(s); err == nil {
			data, size, err = dav.readAt(ctx, p, offset, n)
		}
	default:
		err = ErrInvalid
	}
	if err != nil {
		return nil, 0, Reason(ctx, err)
	}
	return data, size, nil
}

func serverKey(s Server) string {
	b, _ := json.Marshal(s) // In memory only; the password is part of it so accounts differ.
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// ---- SMB connections kept between reads ----

// PoolIdle is how long an unused SMB connection is kept; poolPerServer how many.
var PoolIdle = 15 * time.Second

const poolPerServer = 4

type pooledSMB struct {
	client smbClient
	cancel context.CancelFunc
	timer  *time.Timer
}

var smbPool = struct {
	sync.Mutex
	idle map[string][]*pooledSMB
}{idle: map[string][]*pooledSMB{}}

func (p *pooledSMB) discard() {
	p.client.close()
	p.cancel()
}

// takeSMB returns a kept connection (reused true) or a new one.
func takeSMB(s Server, key string) (*pooledSMB, bool, error) {
	smbPool.Lock()
	if list := smbPool.idle[key]; len(list) > 0 {
		p := list[len(list)-1]
		smbPool.idle[key] = list[:len(list)-1]
		if len(smbPool.idle[key]) == 0 {
			delete(smbPool.idle, key)
		}
		smbPool.Unlock()
		p.timer.Stop()
		return p, true, nil
	}
	smbPool.Unlock()
	// The connection outlives this read, so it does not end with the read's context.
	life, cancel := context.WithCancel(context.Background())
	client, err := dialSMB(life, s)
	if err != nil {
		cancel()
		return nil, false, err
	}
	return &pooledSMB{client: client, cancel: cancel}, false, nil
}

func putSMB(key string, p *pooledSMB) {
	smbPool.Lock()
	if len(smbPool.idle[key]) >= poolPerServer {
		smbPool.Unlock()
		p.discard()
		return
	}
	smbPool.idle[key] = append(smbPool.idle[key], p)
	p.timer = time.AfterFunc(PoolIdle, func() {
		smbPool.Lock()
		found := false
		list := smbPool.idle[key]
		for i, q := range list {
			if q == p {
				smbPool.idle[key] = append(list[:i:i], list[i+1:]...)
				if len(smbPool.idle[key]) == 0 {
					delete(smbPool.idle, key)
				}
				found = true
				break
			}
		}
		smbPool.Unlock()
		if found {
			p.discard()
		}
	})
	smbPool.Unlock()
}

// lasting reports errors that a new connection would give too.
func lasting(err error) bool {
	for _, e := range []error{ErrAuth, ErrNotFound, ErrInvalid, ErrNoShareList, ErrRefused} {
		if errors.Is(err, e) {
			return true
		}
	}
	return false
}

func readSMB(ctx context.Context, s Server, p string, offset int64, n int) ([]byte, int64, error) {
	key := serverKey(s)
	for attempt := 0; ; attempt++ {
		conn, reused, err := takeSMB(s, key)
		if err != nil {
			return nil, 0, err
		}
		data, size, err := conn.client.readAt(ctx, p, offset, n)
		if err == nil {
			putSMB(key, conn)
			return data, size, nil
		}
		conn.discard()
		// A kept connection the server closed meanwhile: once more on a new one.
		if !reused || attempt > 0 || lasting(err) || ctx.Err() != nil {
			return nil, 0, err
		}
	}
}

// ---- WebDAV ----

// davClients keeps one client per server, so reads reuse HTTP connections.
var davClients = struct {
	sync.Mutex
	byKey map[string]*davClient
}{byKey: map[string]*davClient{}}

func cachedDAV(s Server) (*davClient, error) {
	key := serverKey(s)
	davClients.Lock()
	defer davClients.Unlock()
	if c := davClients.byKey[key]; c != nil {
		return c, nil
	}
	c, err := newDAV(s)
	if err != nil {
		return nil, err
	}
	if len(davClients.byKey) >= 8 {
		for k, old := range davClients.byKey {
			old.http.CloseIdleConnections()
			delete(davClients.byKey, k)
		}
	}
	davClients.byKey[key] = c
	return c, nil
}

// readAt asks for a byte range. A server that ignores ranges answers the whole file:
// its start serves a read from offset 0, anything else is refused.
func (c *davClient) readAt(ctx context.Context, p string, off int64, n int) ([]byte, int64, error) {
	header := http.Header{"Range": {fmt.Sprintf("bytes=%d-%d", off, off+int64(n)-1)}}
	resp, err := c.do(ctx, http.MethodGet, c.target(p, false), nil, header)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusPartialContent:
		start, size, ok := contentRange(resp.Header.Get("Content-Range"))
		if !ok || start != off {
			return nil, 0, ErrServer
		}
		data, err := io.ReadAll(io.LimitReader(resp.Body, int64(n)))
		if err != nil {
			return nil, 0, networkErrorOr(err, ErrUnreachable)
		}
		return data, size, nil
	case http.StatusRequestedRangeNotSatisfiable: // At or past the end.
		_, size, ok := contentRange(resp.Header.Get("Content-Range"))
		if !ok {
			return nil, 0, ErrServer
		}
		return []byte{}, size, nil
	case http.StatusOK:
		if off != 0 || resp.ContentLength < 0 {
			return nil, 0, ErrServer
		}
		data, err := io.ReadAll(io.LimitReader(resp.Body, int64(n)))
		if err != nil {
			return nil, 0, networkErrorOr(err, ErrUnreachable)
		}
		return data, resp.ContentLength, nil
	}
	return nil, 0, statusError(resp.StatusCode)
}

// contentRange reads "bytes 0-99/1234" (or "bytes */1234") into the start and size.
func contentRange(v string) (int64, int64, bool) {
	v, ok := strings.CutPrefix(strings.TrimSpace(v), "bytes ")
	if !ok {
		return 0, 0, false
	}
	span, total, ok := strings.Cut(v, "/")
	size, err := strconv.ParseInt(total, 10, 64)
	if !ok || err != nil || size < 0 {
		return 0, 0, false
	}
	if span == "*" {
		return 0, size, true
	}
	first, _, ok := strings.Cut(span, "-")
	start, err := strconv.ParseInt(first, 10, 64)
	if !ok || err != nil || start < 0 {
		return 0, 0, false
	}
	return start, size, true
}
