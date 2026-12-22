package service

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type reply struct {
	OK    bool            `json:"ok"`
	Error string          `json:"error"`
	Data  json.RawMessage `json:"data"`
}

func call(t *testing.T, e *Engine, role string, req map[string]any) reply {
	t.Helper()
	b, _ := json.Marshal(req)
	var r reply
	if err := json.Unmarshal(e.HandleJSON(b, role), &r); err != nil {
		t.Fatal(err)
	}
	return r
}

func davListing(names int) string {
	var b strings.Builder
	b.WriteString(`<?xml version="1.0"?><D:multistatus xmlns:D="DAV:"><D:response><D:href>/dav/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>`)
	for i := 0; i < names; i++ {
		fmt.Fprintf(&b, `<D:response><D:href>/dav/%s%04d.jpg</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>3</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>`, strings.Repeat("x", 180), i)
	}
	b.WriteString(`</D:multistatus>`)
	return b.String()
}

func TestRemoteListPagesAndFetch(t *testing.T) {
	var lists int
	var mu sync.Mutex
	release := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == "PROPFIND":
			mu.Lock()
			lists++
			mu.Unlock()
			w.WriteHeader(207)
			fmt.Fprint(w, davListing(600))
		case r.URL.Path == "/dav/slow.mov":
			w.Header().Set("Content-Length", "1000000")
			w.Write(make([]byte, 1000))
			w.(http.Flusher).Flush()
			select {
			case <-release:
			case <-r.Context().Done():
			}
		default:
			w.Write([]byte("abc"))
		}
	}))
	defer server.Close()
	defer close(release)
	e := newEngine(t, nil)
	srv := map[string]any{"kind": "webdav", "url": server.URL + "/dav"}
	var all []map[string]any
	cursor := 0
	for pages := 0; cursor >= 0; pages++ {
		r := call(t, e, "settings", map[string]any{"op": "remote_list", "remote": srv, "path": "/", "cursor": cursor})
		if !r.OK || len(r.Data) > MaxMessage {
			t.Fatalf("page %d: %+v (%d bytes)", pages, r.Error, len(r.Data))
		}
		var page struct {
			Entries []map[string]any `json:"entries"`
			Next    int              `json:"next"`
			Total   int              `json:"total"`
		}
		json.Unmarshal(r.Data, &page)
		if page.Total != 600 || pages > 10 {
			t.Fatalf("total %d after %d pages", page.Total, pages)
		}
		all = append(all, page.Entries...)
		cursor = page.Next
	}
	if len(all) != 600 || lists != 1 {
		t.Fatalf("%d entries, %d listings (later pages must use the cached listing)", len(all), lists)
	}
	if r := call(t, e, "settings", map[string]any{"op": "remote_list", "remote": srv, "path": "/", "cursor": 9999}); r.OK {
		t.Fatal("cursor past the end accepted")
	}
	dest := t.TempDir()
	r := call(t, e, "photos", map[string]any{"op": "remote_fetch", "id": "t-1", "remote": srv, "path": "/a.jpg", "dest": dest})
	var info struct{ Name string }
	json.Unmarshal(r.Data, &info)
	if !r.OK || info.Name != "a.jpg" {
		t.Fatalf("fetch: %+v", r)
	}
	if b, _ := os.ReadFile(filepath.Join(dest, "a.jpg")); string(b) != "abc" {
		t.Fatal("fetched bytes")
	}
	// Progress and cancel follow a running download by its id.
	done := make(chan reply, 1)
	go func() {
		done <- call(t, e, "photos", map[string]any{"op": "remote_fetch", "id": "t-2", "remote": srv, "path": "/slow.mov", "dest": t.TempDir()})
	}()
	deadline := time.Now().Add(5 * time.Second)
	for {
		p := call(t, e, "photos", map[string]any{"op": "remote_progress", "id": "t-2"})
		var state struct {
			Active      bool
			Done, Total int64
		}
		json.Unmarshal(p.Data, &state)
		if state.Active && state.Done == 1000 && state.Total == 1000000 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("no progress: %s", p.Data)
		}
		time.Sleep(20 * time.Millisecond)
	}
	if r := call(t, e, "photos", map[string]any{"op": "remote_fetch", "id": "t-2", "remote": srv, "path": "/a.jpg", "dest": t.TempDir()}); r.OK {
		t.Fatal("a second download with a running id")
	}
	call(t, e, "photos", map[string]any{"op": "remote_cancel", "id": "t-2"})
	select {
	case r := <-done:
		if r.OK || r.Error != "cancelled" {
			t.Fatalf("cancelled download: %+v", r)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("cancel did not stop the download")
	}
	if p := call(t, e, "photos", map[string]any{"op": "remote_progress", "id": "t-2"}); !strings.Contains(string(p.Data), `"active":false`) {
		t.Fatalf("finished transfer still listed: %s", p.Data)
	}
}

func TestRemoteRequestRules(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		w.Write([]byte("<html>"))
	}))
	defer server.Close()
	e := newEngine(t, nil)
	dest := t.TempDir()
	srv := map[string]any{"kind": "webdav", "url": server.URL}
	for _, bad := range []map[string]any{
		{"op": "remote_fetch", "id": "x", "url": server.URL + "/a.jpg", "dest": "relative"},
		{"op": "remote_fetch", "id": "x", "url": server.URL + "/a.jpg", "dest": filepath.Join(e.root, "media")},
		{"op": "remote_fetch", "id": "x", "url": server.URL + "/a.jpg", "dest": e.root},
		{"op": "remote_fetch", "id": "bad id!", "url": server.URL + "/a.jpg", "dest": dest},
		{"op": "remote_fetch", "id": "x", "dest": dest},
		{"op": "remote_fetch", "id": "x", "url": server.URL + "/a.jpg", "remote": srv, "path": "/a", "dest": dest},
		{"op": "remote_fetch", "id": "x", "url": server.URL + "/a.jpg", "dest": dest, "max": -1},
		{"op": "remote_list"},
		{"op": "remote_progress", "id": ""},
	} {
		if r := call(t, e, "settings", bad); r.OK || r.Error != "invalid_request" {
			t.Errorf("%v: %+v", bad, r)
		}
	}
	_ = os.MkdirAll(filepath.Join(e.root, "media"), 0700)
	// A web page is refused with its reason word, and nothing is left behind.
	if r := call(t, e, "photos", map[string]any{"op": "remote_fetch", "id": "x", "url": server.URL + "/a.jpg", "dest": dest}); r.Error != "not_media" {
		t.Fatalf("html: %+v", r)
	}
	if r := call(t, e, "photos", map[string]any{"op": "remote_fetch", "id": "x", "url": "https://www.dropbox.com/sh/abc/f", "dest": dest}); r.Error != "unsupported_link" {
		t.Fatalf("folder link: %+v", r)
	}
	if left, _ := os.ReadDir(dest); len(left) != 0 {
		t.Fatal("files left")
	}
	// Daemon role and the jailbreak daemon itself never run network downloads.
	if r := call(t, e, "daemon", map[string]any{"op": "remote_list", "remote": srv}); r.OK {
		t.Fatal("daemon role")
	}
	e.EnableNativeRelay()
	if r := call(t, e, "photos", map[string]any{"op": "remote_list", "remote": srv, "path": "/"}); r.OK || r.Error != "invalid_request" {
		t.Fatalf("daemon engine: %+v", r)
	}
}

func TestRemoteUntrustedCertificateReply(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(207)
		fmt.Fprint(w, davListing(1))
	}))
	defer server.Close()
	e := newEngine(t, nil)
	r := call(t, e, "settings", map[string]any{"op": "remote_list", "remote": map[string]any{"kind": "webdav", "url": server.URL + "/dav"}, "path": "/"})
	var data struct{ Untrusted string }
	json.Unmarshal(r.Data, &data)
	if !r.OK || len(data.Untrusted) != 64 {
		t.Fatalf("untrusted: %+v", r)
	}
	r = call(t, e, "settings", map[string]any{"op": "remote_list", "remote": map[string]any{"kind": "webdav", "url": server.URL + "/dav", "pin": data.Untrusted}, "path": "/"})
	if !r.OK || !strings.Contains(string(r.Data), `"entries":[{`) {
		t.Fatalf("pinned: %+v", r)
	}
	// The password is never echoed back.
	r = call(t, e, "settings", map[string]any{"op": "remote_list", "remote": map[string]any{"kind": "webdav", "url": server.URL + "/dav", "pin": data.Untrusted, "user": "u", "password": "hunter2"}, "path": "/"})
	if strings.Contains(string(r.Data), "hunter2") {
		t.Fatal("password in reply")
	}
}
