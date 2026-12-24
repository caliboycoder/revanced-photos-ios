package service

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"path"
	"sync"
	"sync/atomic"
	"time"

	"github.com/tqmane/gunshot/internal/remote"
)

// Downloads from links and network servers (remote_* requests). They run outside the
// engine lock, read or write only the folder the app names, and only in the embedded
// core: the jailbreak daemon serves other processes and refuses them.

type transfer struct {
	done, total atomic.Int64
	cancel      context.CancelFunc
}

type listing struct {
	entries []remote.Entry
	at      time.Time
}

type expansion struct {
	album *remote.Album
	at    time.Time
}
type remoteState struct {
	mu         sync.Mutex
	transfers  map[string]*transfer
	listings   map[string]*listing
	expansions map[string]*expansion
}

// listingTTL keeps a folder listing for paging; listingKeep bounds the cache.
const (
	listingTTL  = 5 * time.Minute
	listingKeep = 8
	pageBudget  = 45000 // Bytes of entries per reply, under MaxMessage.
)

func validTransferID(id string) bool {
	if len(id) == 0 || len(id) > 64 {
		return false
	}
	for _, c := range id {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-') {
			return false
		}
	}
	return true
}

func remoteOp(op string) bool {
	switch op {
	case "remote_list", "remote_expand", "remote_read", "remote_fetch", "remote_check", "remote_progress", "remote_cancel":
		return true
	}
	return false
}

func (e *Engine) handleRemote(r Request) (any, error) {
	if e.nativeRelay != nil {
		return nil, errRequest
	}
	switch r.Op {
	case "remote_list":
		return e.remoteList(r)
	case "remote_expand":
		return e.remoteExpand(r)
	case "remote_read":
		// Part of a file on a server (for a thumbnail): into a new file in r.Dest, or
		// (small reads) in the reply.
		if r.Remote == nil || r.Offset < 0 || r.Length <= 0 {
			return nil, errRequest
		}
		if r.Dest != "" {
			if r.Length > remote.ReadFileMax || remote.CheckDest(r.Dest, e.root) != nil {
				return nil, errRequest
			}
			name, n, size, err := remote.ReadToFile(context.Background(), *r.Remote, r.Path, r.Offset, r.Length, r.Dest)
			if err != nil {
				return nil, err
			}
			return map[string]any{"file": name, "length": n, "size": size}, nil
		}
		if r.Length > remote.ReadMax {
			return nil, errRequest
		}
		data, size, err := remote.Read(context.Background(), *r.Remote, r.Path, r.Offset, r.Length)
		if err != nil {
			return nil, err
		}
		return map[string]any{"data": data, "size": size}, nil
	case "remote_fetch":
		return e.remoteFetch(r)
	case "remote_check":
		if !accountExists(r.Account) {
			return nil, errRequest
		}
		return e.remoteCheck(r)
	case "remote_progress":
		if !validTransferID(r.ID) {
			return nil, errRequest
		}
		e.remote.mu.Lock()
		t := e.remote.transfers[r.ID]
		e.remote.mu.Unlock()
		if t == nil {
			return map[string]any{"active": false}, nil
		}
		return map[string]any{"active": true, "done": t.done.Load(), "total": t.total.Load()}, nil
	case "remote_cancel":
		if !validTransferID(r.ID) {
			return nil, errRequest
		}
		e.remote.mu.Lock()
		t := e.remote.transfers[r.ID]
		e.remote.mu.Unlock()
		if t != nil {
			t.cancel()
		}
		return map[string]any{"cancelled": t != nil}, nil
	}
	return nil, errRequest
}

func listingKey(s remote.Server, path string) string {
	b, _ := json.Marshal(s) // In memory only; includes the password so accounts differ.
	sum := sha256.Sum256(append(append(b, 0), path...))
	return hex.EncodeToString(sum[:])
}

// remoteList pages one folder listing: cursor 0 lists the server again, later pages
// come from that listing.
func (e *Engine) remoteList(r Request) (any, error) {
	if r.Remote == nil || r.Cursor < 0 {
		return nil, errRequest
	}
	key := listingKey(*r.Remote, r.Path)
	e.remote.mu.Lock()
	cached := e.remote.listings[key]
	if cached != nil && time.Since(cached.at) > listingTTL {
		delete(e.remote.listings, key)
		cached = nil
	}
	e.remote.mu.Unlock()
	if r.Cursor == 0 || cached == nil {
		entries, err := remote.List(context.Background(), *r.Remote, r.Path)
		var untrusted *remote.UntrustedError
		if errors.As(err, &untrusted) {
			return map[string]any{"untrusted": untrusted.Fingerprint}, nil
		}
		if err != nil {
			return nil, err
		}
		cached = &listing{entries: entries, at: time.Now()}
		e.remote.mu.Lock()
		if e.remote.listings == nil {
			e.remote.listings = map[string]*listing{}
		}
		for len(e.remote.listings) >= listingKeep { // Drop the oldest listings.
			oldest := ""
			for k, l := range e.remote.listings {
				if oldest == "" || l.at.Before(e.remote.listings[oldest].at) {
					oldest = k
				}
			}
			delete(e.remote.listings, oldest)
		}
		e.remote.listings[key] = cached
		e.remote.mu.Unlock()
	}
	if r.Cursor > len(cached.entries) {
		return nil, errRequest
	}
	page := []remote.Entry{}
	size := 0
	next := -1
	for i := r.Cursor; i < len(cached.entries); i++ {
		b, _ := json.Marshal(cached.entries[i])
		if len(page) > 0 && size+len(b)+1 > pageBudget {
			next = i
			break
		}
		page = append(page, cached.entries[i])
		size += len(b) + 1
	}
	return map[string]any{"entries": page, "next": next, "total": len(cached.entries)}, nil
}

// remoteExpand pages the photos and videos of a shared album link: cursor 0 reads the
// album again, later pages come from that reading. A link to one file answers
// {"album": false}.
func (e *Engine) remoteExpand(r Request) (any, error) {
	if r.URL == "" || len(r.URL) > 4096 || r.Cursor < 0 || (r.ID != "" && !validTransferID(r.ID)) {
		return nil, errRequest
	}
	sum := sha256.Sum256([]byte(r.URL))
	key := hex.EncodeToString(sum[:])
	e.remote.mu.Lock()
	cached := e.remote.expansions[key]
	if cached != nil && time.Since(cached.at) > listingTTL {
		delete(e.remote.expansions, key)
		cached = nil
	}
	e.remote.mu.Unlock()
	if r.Cursor == 0 || cached == nil {
		// With an id, remote_progress reports the items found so far ("done") and
		// remote_cancel stops the reading.
		ctx := context.Background()
		var found func(int)
		if r.ID != "" {
			var t *transfer
			var end func()
			var err error
			if ctx, t, end, err = e.startTransfer(r.ID); err != nil {
				return nil, err
			}
			defer end()
			found = func(n int) { t.done.Store(int64(n)) }
		}
		album, err := remote.Expand(ctx, r.URL, found)
		if errors.Is(err, remote.ErrNotAlbum) {
			return map[string]any{"album": false}, nil
		}
		if err != nil {
			return nil, err
		}
		cached = &expansion{album: album, at: time.Now()}
		e.remote.mu.Lock()
		if e.remote.expansions == nil {
			e.remote.expansions = map[string]*expansion{}
		}
		kept := len(album.Items)
		for _, x := range e.remote.expansions {
			kept += len(x.album.Items)
		}
		// Drop the oldest while too many albums, or too many items, are kept.
		for len(e.remote.expansions) > 0 && (len(e.remote.expansions) >= listingKeep || kept > expansionKeep) {
			oldest := ""
			for k, x := range e.remote.expansions {
				if oldest == "" || x.at.Before(e.remote.expansions[oldest].at) {
					oldest = k
				}
			}
			kept -= len(e.remote.expansions[oldest].album.Items)
			delete(e.remote.expansions, oldest)
		}
		e.remote.expansions[key] = cached
		e.remote.mu.Unlock()
	}
	items := cached.album.Items
	if r.Cursor > len(items) {
		return nil, errRequest
	}
	page := []remote.AlbumItem{}
	size := 0
	next := -1
	for i := r.Cursor; i < len(items); i++ {
		b, _ := json.Marshal(items[i])
		if len(page) > 0 && size+len(b)+1 > pageBudget {
			next = i
			break
		}
		page = append(page, items[i])
		size += len(b) + 1
	}
	return map[string]any{"album": true, "kind": cached.album.Kind, "title": cached.album.Title,
		"reduced": cached.album.Reduced, "truncated": cached.album.Truncated, "items": page, "next": next,
		"total": len(items)}, nil
}

// startTransfer registers a request remote_progress and remote_cancel follow by id;
// end removes it.
func (e *Engine) startTransfer(id string) (context.Context, *transfer, func(), error) {
	ctx, cancel := context.WithCancel(context.Background())
	t := &transfer{cancel: cancel}
	t.total.Store(-1)
	e.remote.mu.Lock()
	if e.remote.transfers == nil {
		e.remote.transfers = map[string]*transfer{}
	}
	if e.remote.transfers[id] != nil {
		e.remote.mu.Unlock()
		cancel()
		return nil, nil, nil, errRequest
	}
	e.remote.transfers[id] = t
	e.remote.mu.Unlock()
	return ctx, t, func() {
		e.remote.mu.Lock()
		delete(e.remote.transfers, id)
		e.remote.mu.Unlock()
		cancel()
	}, nil
}

// expansionKeep bounds the album items kept for paging (all cached albums together).
const expansionKeep = 2 * remote.MaxAlbumItems

// remoteFetch downloads one file (from a server path or a link) into r.Dest. r.Max
// limits its size (the space the app has for it; 0: no limit). It blocks until done;
// remote_progress and remote_cancel follow it by r.ID.
func (e *Engine) remoteFetch(r Request) (any, error) {
	if !validTransferID(r.ID) || (r.Remote == nil) == (r.URL == "") || r.Max < 0 || (r.Ref != "" && r.URL == "") {
		return nil, errRequest
	}
	if err := remote.CheckDest(r.Dest, e.root); err != nil {
		return nil, errRequest
	}
	ctx, t, end, err := e.startTransfer(r.ID)
	if err != nil {
		return nil, err
	}
	defer end()
	progress := func(done, total int64) {
		t.done.Store(done)
		t.total.Store(total)
	}
	var info remote.Info
	if r.Ref != "" {
		info, err = remote.FetchFromAlbum(ctx, r.URL, r.Ref, r.Dest, r.Max, progress)
	} else if r.URL != "" {
		info, err = remote.Link(ctx, r.URL, r.Dest, r.Max, progress)
	} else {
		info, err = remote.Fetch(ctx, *r.Remote, r.Path, r.Dest, r.Max, progress)
	}
	if err != nil {
		return nil, err
	}
	return info, nil
}

// remoteCheck reads a server file (nothing is stored) and asks Google Photos whether
// r.Account's library has an item with exactly its bytes. A file found counts as
// uploaded in file_states from then on, by the name, size and date a batch would queue
// it with (r.Timestamp: the listing's date). remote_progress and remote_cancel follow
// it by r.ID.
func (e *Engine) remoteCheck(r Request) (any, error) {
	if !validTransferID(r.ID) || r.Remote == nil || r.Account == "" {
		return nil, errRequest
	}
	ctx, t, end, err := e.startTransfer(r.ID)
	if err != nil {
		return nil, err
	}
	defer end()
	sum, size, err := remote.Hash(ctx, *r.Remote, r.Path, func(done, total int64) {
		t.done.Store(done)
		t.total.Store(total)
	})
	if err != nil {
		return nil, err
	}
	found, err := remoteHashLookup(r.Account, sum)
	if err != nil {
		return nil, err
	}
	if found {
		e.mu.Lock()
		e.recordUploadedFiles([]fileKey{makeFileKey(r.Account, remote.CleanName(path.Base(r.Path)), size, r.Timestamp)})
		e.mu.Unlock()
	}
	return map[string]any{"found": found, "size": size}, nil
}

// remoteErrorKind is the reason word of a remote failure, or "".
func remoteErrorKind(err error) string {
	var untrusted *remote.UntrustedError
	if errors.As(err, &untrusted) {
		return "untrusted_certificate"
	}
	for _, known := range []error{remote.ErrAuth, remote.ErrNotFound, remote.ErrUnreachable,
		remote.ErrRefused, remote.ErrNoShareList,
		remote.ErrTimeout, remote.ErrNotMedia, remote.ErrUnsupportedLink, remote.ErrNoSpace,
		remote.ErrCancelled, remote.ErrServer, remote.ErrInvalid} {
		if errors.Is(err, known) {
			return known.Error()
		}
	}
	return ""
}
