package remote

import (
	"context"
	"crypto/sha1"
	"errors"
	"io"
	"os"
	"strings"
	"time"
)

// ListTimeout bounds one folder listing; ExpandTimeout the reading of an album link
// (100 items per iCloud request, 300 per Google page).
var (
	ListTimeout   = 2 * time.Minute
	ExpandTimeout = 30 * time.Minute // Each request has its own limits (HeaderTimeout).
)

// Reason reduces any error to the fixed reasons above, so nothing else (paths, server
// replies, credentials) ever reaches the app.
func Reason(ctx context.Context, err error) error {
	if err == nil {
		return nil
	}
	var untrusted *UntrustedError
	if errors.As(err, &untrusted) {
		return untrusted
	}
	for _, known := range []error{ErrAuth, ErrNotFound, ErrUnreachable, ErrRefused, ErrNoShareList,
		ErrTimeout, ErrNotMedia, ErrUnsupportedLink, ErrNoSpace, ErrCancelled, ErrServer, ErrInvalid} {
		if errors.Is(err, known) {
			return known
		}
	}
	if ctx.Err() != nil {
		return ErrCancelled
	}
	mapped := networkError(err)
	if mapped != err {
		return Reason(ctx, mapped)
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return ErrTimeout
	}
	return ErrServer
}

func validPath(p string) bool {
	return len(p) <= 4096 && !strings.ContainsRune(p, 0) && !strings.Contains("/"+p+"/", "/../")
}

// List returns the entries of a folder. On SMB, "/" lists the shares.
func List(ctx context.Context, s Server, p string) ([]Entry, error) {
	if !validPath(p) {
		return nil, ErrInvalid
	}
	ctx, cancel := context.WithTimeout(ctx, ListTimeout)
	defer cancel()
	var entries []Entry
	var err error
	switch s.Kind {
	case "smb":
		var session smbClient
		if session, err = dialSMB(ctx, s); err == nil {
			entries, err = session.list(ctx, p)
			session.close()
		}
	case "webdav":
		var dav *davClient
		if dav, err = newDAV(s); err == nil {
			entries, err = dav.list(ctx, p)
		}
	default:
		err = ErrInvalid
	}
	return entries, Reason(ctx, err)
}

// Fetch downloads one file from a server into dir.
func Fetch(ctx context.Context, s Server, p, dir string, max int64, progress Progress) (Info, error) {
	if !validPath(p) || strings.Trim(p, "/") == "" {
		return Info{}, ErrInvalid
	}
	var info Info
	var err error
	switch s.Kind {
	case "smb":
		var session smbClient
		if session, err = dialSMB(ctx, s); err == nil {
			info, err = session.fetch(ctx, p, dir, max, progress)
			session.close()
		}
	case "webdav":
		var dav *davClient
		if dav, err = newDAV(s); err == nil {
			info, err = dav.fetch(ctx, p, dir, max, progress)
		}
	default:
		err = ErrInvalid
	}
	if err != nil {
		return Info{}, Reason(ctx, err)
	}
	return info, nil
}

// Hash reads a whole server file without storing it, and returns its SHA-1 (the
// fingerprint Google Photos looks items up by) and size.
func Hash(ctx context.Context, s Server, p string, progress Progress) ([]byte, int64, error) {
	h := sha1.New()
	info, err := Fetch(context.WithValue(ctx, sinkKey{}, io.Writer(h)), s, p, os.TempDir(), 0, progress)
	if err != nil {
		return nil, 0, err
	}
	return h.Sum(nil), info.Size, nil
}

// Expand lists the photos and videos of a shared album link (ErrNotAlbum for a link
// to one file), reporting the items found so far to found (may be nil).
func Expand(ctx context.Context, raw string, found func(int)) (*Album, error) {
	ctx, cancel := context.WithTimeout(ctx, ExpandTimeout)
	defer cancel()
	album, err := ExpandLinkProgress(ctx, raw, found)
	if errors.Is(err, ErrNotAlbum) {
		return nil, ErrNotAlbum
	}
	if err != nil {
		return nil, Reason(ctx, err)
	}
	return album, nil
}

// FetchFromAlbum downloads one item of a shared album link into dir.
func FetchFromAlbum(ctx context.Context, raw, ref, dir string, max int64, progress Progress) (Info, error) {
	info, err := FetchAlbumItem(ctx, raw, ref, dir, max, progress)
	if err != nil {
		return Info{}, Reason(ctx, err)
	}
	return info, nil
}

// Link downloads the photo or video behind a link into dir.
func Link(ctx context.Context, raw, dir string, max int64, progress Progress) (Info, error) {
	info, err := FetchLink(ctx, raw, dir, max, progress)
	if err != nil {
		return Info{}, Reason(ctx, err)
	}
	return info, nil
}
