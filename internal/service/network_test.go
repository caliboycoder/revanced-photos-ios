package service

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tqmane/gunshot/internal/remote"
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

func TestRemoteExpandPagesAndFetch(t *testing.T) {
	// A Google Photos album of 900 items, served locally for every host.
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasPrefix(r.URL.Path, "/photos.google.com/"):
			r.ParseForm()
			var envelope [][][]any
			json.Unmarshal([]byte(r.PostForm.Get("f.req")), &envelope)
			var inner []any
			json.Unmarshal([]byte(envelope[0][0][1].(string)), &inner)
			start := 0
			if token, ok := inner[1].(string); ok {
				fmt.Sscan(token, &start)
			}
			var items []any
			for i := start; i < start+300 && i < 900; i++ {
				items = append(items, []any{fmt.Sprintf("AF1QipItem%06d", i), []any{fmt.Sprintf("https://lh3.googleusercontent.com/pw/%s%06d", strings.Repeat("x", 120), i)}, 1700000000000})
			}
			next := ""
			if start+300 < 900 {
				next = fmt.Sprint(start + 300)
			}
			payload, _ := json.Marshal([]any{nil, items, next, []any{"album", "Holiday"}})
			b, _ := json.Marshal([]any{[]any{"wrb.fr", "snAcKc", string(payload)}})
			fmt.Fprintf(w, ")]}'\n%s", b)
		case strings.HasPrefix(r.URL.Path, "/lh3.googleusercontent.com/"):
			w.Header().Set("Content-Type", "image/jpeg")
			w.Header().Set("Content-Disposition", `attachment; filename="IMG_7.JPG"`)
			w.Write([]byte("\xff\xd8\xff\xe0 photo"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	local := strings.TrimPrefix(server.URL, "http://")
	remote.RewriteForTests(func(u *url.URL) *url.URL {
		c := *u
		c.Scheme, c.Host, c.Path, c.RawPath = "http", local, "/"+u.Hostname()+u.Path, ""
		return &c
	})
	defer remote.RewriteForTests(nil)
	e := newEngine(t, nil)
	link := "https://photos.google.com/share/AF1QipAlbum0000001?key=S2V5S2V5S2V5S2V5"
	var items []map[string]any
	pages := 0
	for cursor := 0; cursor >= 0; pages++ {
		r := call(t, e, "settings", map[string]any{"op": "remote_expand", "url": link, "cursor": cursor})
		if !r.OK || len(r.Data) > 60000 {
			t.Fatalf("page %d: %+v (%d bytes)", pages, r, len(r.Data))
		}
		var page struct {
			Album bool             `json:"album"`
			Kind  string           `json:"kind"`
			Title string           `json:"title"`
			Items []map[string]any `json:"items"`
			Next  int              `json:"next"`
			Total int              `json:"total"`
		}
		json.Unmarshal(r.Data, &page)
		if !page.Album || page.Kind != "google_photos" || page.Title != "Holiday" || page.Total != 900 {
			t.Fatalf("page %+v", page)
		}
		items = append(items, page.Items...)
		cursor = page.Next
	}
	if len(items) != 900 || pages < 2 || items[899]["d"].(float64) != 1700000000 {
		t.Fatalf("%d items in %d pages", len(items), pages)
	}
	dest := t.TempDir()
	r := call(t, e, "photos", map[string]any{"op": "remote_fetch", "id": "a-1", "url": link, "ref": items[7]["r"], "dest": dest})
	if !r.OK || !strings.Contains(string(r.Data), `"name":"IMG_7.JPG"`) {
		t.Fatalf("fetch %+v", r)
	}
	if _, err := os.Stat(filepath.Join(dest, "IMG_7.JPG")); err != nil {
		t.Fatal(err)
	}
	// A link to one file is not an album; a ref needs its link.
	r = call(t, e, "settings", map[string]any{"op": "remote_expand", "url": "https://example.com/a.jpg"})
	if !r.OK || string(r.Data) != `{"album":false}` {
		t.Fatalf("file link %+v", r)
	}
	for _, bad := range []map[string]any{
		{"op": "remote_expand"},
		{"op": "remote_expand", "url": link, "cursor": 5000},
		{"op": "remote_fetch", "id": "a-2", "ref": "p:x", "dest": dest},
	} {
		if r := call(t, e, "photos", bad); r.OK {
			t.Fatalf("%v accepted", bad)
		}
	}
	r = call(t, e, "photos", map[string]any{"op": "remote_fetch", "id": "a-3", "url": link, "ref": "p:https://evil.example/x", "dest": dest})
	if r.OK || r.Error != "invalid_request" {
		t.Fatalf("foreign ref %+v", r)
	}
}

func TestRemoteRead(t *testing.T) {
	content := []byte(strings.Repeat("0123456789\xff\x00\x10", 12000)) // 156 KB, binary.
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.ServeContent(w, r, "", time.Time{}, strings.NewReader(string(content)))
	}))
	defer server.Close()
	e := newEngine(t, nil)
	srv := map[string]any{"kind": "webdav", "url": server.URL + "/dav"}
	r := call(t, e, "settings", map[string]any{"op": "remote_read", "remote": srv, "path": "/a.jpg", "offset": 5, "length": 20})
	var got struct {
		Data []byte `json:"data"`
		Size int64  `json:"size"`
	}
	if !r.OK || json.Unmarshal(r.Data, &got) != nil || string(got.Data) != string(content[5:25]) || got.Size != int64(len(content)) {
		t.Fatalf("read %+v", r)
	}
	// The largest reads, as the app makes them for thumbnails: every reply fits the
	// message limit (a larger one would be refused whole) and the bytes add up.
	var whole []byte
	for offset := 0; offset < len(content); offset += remote.ReadMax {
		b, _ := json.Marshal(map[string]any{"op": "remote_read", "remote": srv, "path": "/a.jpg", "offset": offset, "length": remote.ReadMax})
		raw := e.HandleJSON(b, "settings")
		var r reply
		if json.Unmarshal(raw, &r) != nil || !r.OK || len(raw) > MaxMessage {
			t.Fatalf("read at %d: %d bytes: %.100s", offset, len(raw), raw)
		}
		var page struct {
			Data []byte `json:"data"`
		}
		json.Unmarshal(r.Data, &page)
		whole = append(whole, page.Data...)
	}
	if string(whole) != string(content) {
		t.Fatalf("pieces: %d bytes", len(whole))
	}
	// Into a file: the whole file in one read, past the reply limit.
	dest := t.TempDir()
	r = call(t, e, "settings", map[string]any{"op": "remote_read", "remote": srv, "path": "/a.jpg", "offset": 0, "length": remote.ReadFileMax, "dest": dest})
	var file struct {
		File   string `json:"file"`
		Length int64  `json:"length"`
		Size   int64  `json:"size"`
	}
	if !r.OK || json.Unmarshal(r.Data, &file) != nil || file.Length != int64(len(content)) || file.Size != int64(len(content)) {
		t.Fatalf("read into a file %+v", r)
	}
	if b, err := os.ReadFile(filepath.Join(dest, file.File)); err != nil || string(b) != string(content) || strings.Contains(file.File, "/") {
		t.Fatalf("file %q: %d bytes, %v", file.File, len(b), err)
	}
	r = call(t, e, "settings", map[string]any{"op": "remote_read", "remote": srv, "path": "/a.jpg", "offset": 100, "length": 10, "dest": dest})
	json.Unmarshal(r.Data, &file)
	if b, _ := os.ReadFile(filepath.Join(dest, file.File)); !r.OK || string(b) != string(content[100:110]) {
		t.Fatalf("range into a file %+v", r)
	}
	for _, bad := range []map[string]any{
		{"op": "remote_read", "remote": srv, "path": "/a.jpg", "length": remote.ReadFileMax + 1, "dest": dest},
		{"op": "remote_read", "remote": srv, "path": "/a.jpg", "length": 10, "dest": "relative"},
		{"op": "remote_read", "remote": srv, "path": "/a.jpg", "length": 10, "dest": filepath.Join(dest, "missing")},
	} {
		if r := call(t, e, "settings", bad); r.OK {
			t.Fatalf("%v accepted", bad)
		}
	}
	for _, bad := range []map[string]any{
		{"op": "remote_read", "path": "/a.jpg", "length": 20},
		{"op": "remote_read", "remote": srv, "path": "/a.jpg", "length": 0},
		{"op": "remote_read", "remote": srv, "path": "/a.jpg", "length": remote.ReadMax + 1},
		{"op": "remote_read", "remote": srv, "path": "/a.jpg", "offset": -1, "length": 20},
		{"op": "remote_read", "remote": srv, "path": "/", "length": 20},
	} {
		if r := call(t, e, "photos", bad); r.OK {
			t.Fatalf("%v accepted", bad)
		}
	}
}

// remote_expand with an id reports the items found while a large album is read, and
// remote_cancel stops the reading.
func TestRemoteExpandProgressAndCancel(t *testing.T) {
	const n = 3000
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasPrefix(r.URL.Path, "/ckdatabasews.icloud.com/"):
			fmt.Fprint(w, `{"results":[{"containerIdentifier":"com.apple.photos.cloud","databaseScope":"SHARED",
			  "zoneID":{"zoneName":"SharedCollection-X","ownerRecordName":"_o"},
			  "anonymousPublicAccess":{"token":"tok","tokenTTL":1200000,"databasePartition":"https://p120-ckdatabasews.icloud.com:443"}}]}`)
		case strings.HasPrefix(r.URL.Path, "/p120-ckdatabasews.icloud.com/"):
			time.Sleep(20 * time.Millisecond)
			var v map[string]any
			json.NewDecoder(r.Body).Decode(&v)
			rank := int(v["query"].(map[string]any)["filterBy"].([]any)[1].(map[string]any)["fieldValue"].(map[string]any)["value"].(float64))
			records := []any{}
			for i := rank; i < rank+100 && i < n; i++ {
				name := fmt.Sprintf("M%05d", i)
				records = append(records, map[string]any{"recordName": name, "recordType": "CPLMaster", "fields": map[string]any{
					"resOriginalRes": map[string]any{"value": map[string]any{"downloadURL": "https://cvws.icloud-content.com/x/${f}", "size": 1}}}},
					map[string]any{"recordName": fmt.Sprint("A", i), "recordType": "CPLAsset", "fields": map[string]any{
						"masterRef": map[string]any{"value": map[string]any{"recordName": name}}}})
			}
			json.NewEncoder(w).Encode(map[string]any{"records": records})
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	local := strings.TrimPrefix(server.URL, "http://")
	remote.RewriteForTests(func(u *url.URL) *url.URL {
		c := *u
		c.Scheme, c.Host, c.Path, c.RawPath = "http", local, "/"+u.Hostname()+u.Path, ""
		return &c
	})
	defer remote.RewriteForTests(nil)
	e := newEngine(t, nil)
	link := "https://photos.icloud.com/shared/album/0bdZYPjRYBpqLBb8g0O5jkHOw"
	progress := func(id string) (bool, float64) {
		var p struct {
			Active bool    `json:"active"`
			Done   float64 `json:"done"`
		}
		json.Unmarshal(call(t, e, "settings", map[string]any{"op": "remote_progress", "id": id}).Data, &p)
		return p.Active, p.Done
	}
	// Whole: progress grows while it reads, and the transfer is gone afterwards.
	done := make(chan reply, 1)
	go func() {
		done <- call(t, e, "settings", map[string]any{"op": "remote_expand", "url": link, "cursor": 0, "id": "x-1"})
	}()
	var seen []float64
	for len(done) == 0 {
		if active, n := progress("x-1"); active {
			seen = append(seen, n)
		}
		time.Sleep(15 * time.Millisecond)
	}
	r := <-done
	var page struct {
		Total int `json:"total"`
	}
	if !r.OK || json.Unmarshal(r.Data, &page) != nil || page.Total != n {
		t.Fatalf("expand %+v", r)
	}
	if len(seen) < 3 || seen[len(seen)-1] <= seen[0] {
		t.Fatalf("progress seen %v", seen)
	}
	if active, _ := progress("x-1"); active {
		t.Fatal("the transfer is still registered")
	}
	// Cancelled midway.
	go func() {
		done <- call(t, e, "settings", map[string]any{"op": "remote_expand", "url": link, "cursor": 0, "id": "x-2"})
	}()
	for {
		if _, n := progress("x-2"); n >= 500 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	call(t, e, "settings", map[string]any{"op": "remote_cancel", "id": "x-2"})
	if r := <-done; r.OK || r.Error != "cancelled" {
		t.Fatalf("cancelled expand %+v", r)
	}
	if r := call(t, e, "settings", map[string]any{"op": "remote_expand", "url": link, "id": "bad id!"}); r.OK {
		t.Fatal("bad id accepted")
	}
}
