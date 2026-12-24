// Package remote downloads photos and videos from links and network servers (SMB and
// WebDAV) into a local folder, for the app to queue. It never stores credentials and
// never writes outside the folder it is given.
package remote

import (
	"context"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
	"unicode"
	"unicode/utf8"
)

// Server is a network server. The password is sent with each request by the app,
// which keeps it in the keychain; it is never logged or returned.
type Server struct {
	Kind     string `json:"kind"`           // "smb" or "webdav"
	Host     string `json:"host,omitempty"` // smb: host name or address
	Port     int    `json:"port,omitempty"` // smb: default 445
	URL      string `json:"url,omitempty"`  // webdav: base URL, http or https
	User     string `json:"user,omitempty"`
	Password string `json:"password,omitempty"`
	Domain   string `json:"domain,omitempty"` // smb workgroup or domain
	Pin      string `json:"pin,omitempty"`    // webdav https: SHA-256 hex of the certificate the user trusted
}

// Entry is one item of a folder listing.
type Entry struct {
	Name string `json:"n"`
	Dir  bool   `json:"d,omitempty"`
	Size int64  `json:"s,omitempty"`
	Mod  int64  `json:"m,omitempty"` // Unix time, 0 if unknown
}

// Info describes a downloaded file.
type Info struct {
	Name string `json:"name"`
	Size int64  `json:"size"`
	Mod  int64  `json:"mod,omitempty"`
	Pair string `json:"pair,omitempty"` // A Live Photo's video, next to Name.
}

// Fixed failure reasons; their text is the reason word sent to the app.
var (
	ErrAuth        = errors.New("auth_failed")
	ErrNotFound    = errors.New("not_found")
	ErrUnreachable = errors.New("unreachable")
	// ErrRefused: the host answered, but nothing listens on that port.
	ErrRefused = errors.New("connection_refused")
	// ErrNoShareList: an SMB server did not list its shares; the address must name one.
	ErrNoShareList     = errors.New("no_share_list")
	ErrTimeout         = errors.New("timeout")
	ErrNotMedia        = errors.New("not_media")
	ErrUnsupportedLink = errors.New("unsupported_link")
	ErrNoSpace         = errors.New("no_space")
	ErrCancelled       = errors.New("cancelled")
	ErrServer          = errors.New("server_error")
	ErrInvalid         = errors.New("invalid_request")
)

// UntrustedError reports an HTTPS certificate the system does not trust (or one that
// differs from the trusted pin). Fingerprint is its SHA-256 in hex.
type UntrustedError struct{ Fingerprint string }

func (e *UntrustedError) Error() string { return "untrusted_certificate" }

// Timeouts; tests shorten them.
var (
	DialTimeout   = 15 * time.Second
	HeaderTimeout = 60 * time.Second
	StallTimeout  = 2 * time.Minute // No bytes received for this long.
)

// Progress receives bytes written and the expected total (-1 when unknown).
type Progress func(done, total int64)

// networkError maps connection failures to fixed reasons. A context error is kept
// for the caller to decide between a cancel and a stall.
func networkError(err error) error {
	if err == nil {
		return nil
	}
	var untrusted *UntrustedError
	if errors.As(err, &untrusted) {
		return untrusted
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return err
	}
	var netErr net.Error
	if errors.As(err, &netErr) && netErr.Timeout() {
		return ErrTimeout
	}
	if errors.Is(err, syscall.ECONNREFUSED) {
		return ErrRefused
	}
	var dns *net.DNSError
	if errors.As(err, &dns) ||
		errors.Is(err, syscall.EHOSTUNREACH) || errors.Is(err, syscall.ENETUNREACH) ||
		errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.EPIPE) ||
		errors.Is(err, io.ErrUnexpectedEOF) {
		return ErrUnreachable
	}
	var op *net.OpError
	if errors.As(err, &op) {
		return ErrUnreachable
	}
	return err
}

// watchdog cancels a transfer when no progress is reported for StallTimeout.
type watchdog struct {
	timer   *time.Timer
	stalled chan struct{}
}

func newWatchdog(cancel context.CancelFunc) *watchdog {
	w := &watchdog{stalled: make(chan struct{})}
	w.timer = time.AfterFunc(StallTimeout, func() {
		close(w.stalled)
		cancel()
	})
	return w
}
func (w *watchdog) kick() { w.timer.Reset(StallTimeout) }
func (w *watchdog) stop() { w.timer.Stop() }
func (w *watchdog) fired() bool {
	select {
	case <-w.stalled:
		return true
	default:
		return false
	}
}

// finish turns the error of a transfer into a fixed reason.
func finish(parent context.Context, w *watchdog, err error) error {
	if err == nil {
		return nil
	}
	if w != nil && w.fired() {
		return ErrTimeout
	}
	if parent.Err() != nil {
		return ErrCancelled
	}
	if errors.Is(err, syscall.ENOSPC) || errors.Is(err, ErrNoSpace) {
		return ErrNoSpace
	}
	return networkError(err)
}

// sinkKey carries, in a transfer's context, a writer that receives the file instead of
// a new file in the folder (Hash).
type sinkKey struct{}

// copyFile writes src into a new file dir/name (never overwriting) and removes it on
// failure. max > 0 limits the size (the space the app has for it).
func copyFile(ctx context.Context, w *watchdog, src io.Reader, dir, name string, total, max int64, progress Progress) (int64, error) {
	if max > 0 && total > max {
		return 0, ErrNoSpace
	}
	if sink, ok := ctx.Value(sinkKey{}).(io.Writer); ok {
		written, err := copyBuffer(ctx, w, sink, src, total, max, progress)
		if err == nil && total >= 0 && written != total {
			err = io.ErrUnexpectedEOF // The server ended early.
		}
		return written, err
	}
	path := filepath.Join(dir, name)
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return 0, err
	}
	written, err := copyBuffer(ctx, w, f, src, total, max, progress)
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err == nil && total >= 0 && written != total {
		err = io.ErrUnexpectedEOF // The server ended early.
	}
	if err != nil {
		_ = os.Remove(path)
		return 0, err
	}
	return written, nil
}

func copyBuffer(ctx context.Context, w *watchdog, dst io.Writer, src io.Reader, total, max int64, progress Progress) (int64, error) {
	buf := make([]byte, 256<<10)
	var written int64
	if progress != nil {
		progress(0, total)
	}
	for {
		if err := ctx.Err(); err != nil {
			return written, err
		}
		n, rerr := src.Read(buf)
		if n > 0 {
			if max > 0 && written+int64(n) > max {
				return written, ErrNoSpace
			}
			if _, err := dst.Write(buf[:n]); err != nil {
				return written, err
			}
			written += int64(n)
			if w != nil {
				w.kick()
			}
			if progress != nil {
				progress(written, total)
			}
		}
		if rerr == io.EOF {
			return written, nil
		}
		if rerr != nil {
			return written, rerr
		}
	}
}

// CheckDest accepts only an existing local folder outside root (the queue).
func CheckDest(dest, root string) error {
	if dest == "" || !filepath.IsAbs(dest) || filepath.Clean(dest) != dest {
		return ErrInvalid
	}
	info, err := os.Stat(dest)
	if err != nil || !info.IsDir() {
		return ErrInvalid
	}
	if root != "" {
		root = filepath.Clean(root)
		if dest == root || strings.HasPrefix(dest+string(filepath.Separator), root+string(filepath.Separator)) {
			return ErrInvalid
		}
	}
	return nil
}

// CleanName makes a remote file name safe for the queue: one path element of at most
// 200 bytes without control characters, keeping its extension.
func CleanName(name string) string {
	if i := strings.LastIndexAny(name, `/\`); i >= 0 {
		name = name[i+1:]
	}
	name = strings.Map(func(r rune) rune {
		if r == utf8.RuneError || unicode.IsControl(r) || r == ':' {
			return '_'
		}
		return r
	}, name)
	name = strings.TrimSpace(name)
	name = strings.TrimLeft(name, ".")
	if name == "" {
		return "download"
	}
	const limit = 200
	if len(name) > limit {
		ext := filepath.Ext(name)
		if len(ext) > 16 {
			ext = ""
		}
		stem := name[:limit-len(ext)]
		for !utf8.ValidString(stem) {
			stem = stem[:len(stem)-1]
		}
		name = stem + ext
	}
	return name
}

var mediaExtensions = map[string]bool{
	".jpg": true, ".jpeg": true, ".png": true, ".heic": true, ".heif": true, ".gif": true,
	".webp": true, ".avif": true, ".tif": true, ".tiff": true, ".bmp": true, ".dng": true,
	".cr2": true, ".cr3": true, ".nef": true, ".arw": true, ".orf": true, ".raf": true,
	".rw2": true, ".pef": true, ".sr2": true, ".mp4": true, ".mov": true, ".m4v": true,
	".webm": true, ".3gp": true, ".mkv": true, ".avi": true, ".mts": true, ".m2ts": true,
	".mpg": true, ".mpeg": true, ".wmv": true,
}

// IsMediaName reports whether a file name has a photo or video extension.
func IsMediaName(name string) bool {
	return mediaExtensions[strings.ToLower(filepath.Ext(name))]
}

var typeExtensions = map[string]string{
	"image/jpeg": ".jpg", "image/png": ".png", "image/heic": ".heic", "image/heif": ".heif",
	"image/gif": ".gif", "image/webp": ".webp", "image/avif": ".avif", "image/tiff": ".tif",
	"image/bmp": ".bmp", "image/x-adobe-dng": ".dng", "video/mp4": ".mp4",
	"video/quicktime": ".mov", "video/x-m4v": ".m4v", "video/webm": ".webm",
	"video/3gpp": ".3gp", "video/x-matroska": ".mkv", "video/x-msvideo": ".avi",
	"video/mpeg": ".mpg",
}
