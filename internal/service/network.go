package service

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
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

type remoteState struct {
	mu        sync.Mutex
	transfers map[string]*transfer
	listings  map[string]*listing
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
	case "remote_list", "remote_fetch", "remote_progress", "remote_cancel":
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
	case "remote_fetch":
		return e.remoteFetch(r)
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

// remoteFetch downloads one file (from a server path or a link) into r.Dest. r.Max
// limits its size (the space the app has for it; 0: no limit). It blocks until done;
// remote_progress and remote_cancel follow it by r.ID.
func (e *Engine) remoteFetch(r Request) (any, error) {
	if !validTransferID(r.ID) || (r.Remote == nil) == (r.URL == "") || r.Max < 0 {
		return nil, errRequest
	}
	if err := remote.CheckDest(r.Dest, e.root); err != nil {
		return nil, errRequest
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	t := &transfer{cancel: cancel}
	t.total.Store(-1)
	e.remote.mu.Lock()
	if e.remote.transfers == nil {
		e.remote.transfers = map[string]*transfer{}
	}
	if e.remote.transfers[r.ID] != nil {
		e.remote.mu.Unlock()
		return nil, errRequest
	}
	e.remote.transfers[r.ID] = t
	e.remote.mu.Unlock()
	defer func() {
		e.remote.mu.Lock()
		delete(e.remote.transfers, r.ID)
		e.remote.mu.Unlock()
	}()
	progress := func(done, total int64) {
		t.done.Store(done)
		t.total.Store(total)
	}
	var info remote.Info
	var err error
	if r.URL != "" {
		info, err = remote.Link(ctx, r.URL, r.Dest, r.Max, progress)
	} else {
		info, err = remote.Fetch(ctx, *r.Remote, r.Path, r.Dest, r.Max, progress)
	}
	if err != nil {
		return nil, err
	}
	return info, nil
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
