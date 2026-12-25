package service

import (
	"bytes"
	"context"
	"crypto/sha1"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tqmane/gunshot/internal/remote"
)

const filesAccount = "a@example.com"

// importFile queues one file the way the app does for a server file or a file from Files.
func importFile(t *testing.T, e *Engine, name, content string, timestamp int64) *Job {
	t.Helper()
	v, err := e.begin(Request{Account: filesAccount, Quality: "original", Timestamp: timestamp, Resources: []Resource{{Name: name, Size: int64(len(content))}}}, "photos")
	if err != nil {
		t.Fatal(err)
	}
	j := e.find(v.(map[string]any)["id"].(string))
	if err = e.appendChunk(j, Request{Index: 0, Offset: 0, Data: []byte(content)}); err != nil {
		t.Fatal(err)
	}
	if _, err = e.seal(j); err != nil {
		t.Fatal(err)
	}
	return j
}

func states(t *testing.T, e *Engine, files ...FileRef) []string {
	t.Helper()
	v, err := e.fileStates(filesAccount, files)
	if err != nil {
		t.Fatal(err)
	}
	return v.(map[string]any)["states"].([]string)
}

func TestFileStatesFollowJobs(t *testing.T) {
	e := newEngine(t, nil)
	queued := importFile(t, e, "IMG_1.JPG", "one", 1000)
	failed := importFile(t, e, "IMG_2.JPG", "two", 2000)
	failed.State = "failed"
	done := importFile(t, e, "IMG_3.JPG", "three", 3000)
	done.State = "completed"
	e.recordUploadedFiles(jobFileKeys(done))
	got := states(t, e,
		FileRef{"img_1.jpg", 3, 1000}, // Letter case does not matter.
		FileRef{"IMG_2.JPG", 3, 2000},
		FileRef{"IMG_3.JPG", 5, 3000},
		FileRef{"IMG_1.JPG", 4, 1000}, // Another size,
		FileRef{"IMG_1.JPG", 3, 1001}, // another date,
		FileRef{"IMG_4.JPG", 3, 1000}, // another name: not this file.
		FileRef{"IMG_1.JPG", 0, 1000}, // Size unknown.
		FileRef{"", 3, 1000},
	)
	want := []string{"queued", "failed", "uploaded", "", "", "", "", ""}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("states = %q, want %q", got, want)
	}
	// Another account has not uploaded them.
	v, _ := e.fileStates("b@example.com", []FileRef{{"IMG_1.JPG", 3, 1000}, {"IMG_3.JPG", 5, 3000}})
	if s := v.(map[string]any)["states"].([]string); s[0] != "" || s[1] != "" {
		t.Fatalf("other account sees %q", s)
	}
	// Cancelled and unfinished imports are not uploads.
	queued.State = "cancelled"
	if s := states(t, e, FileRef{"IMG_1.JPG", 3, 1000}); s[0] != "" {
		t.Fatalf("cancelled job = %q", s[0])
	}
	for _, bad := range [][]FileRef{nil, make([]FileRef, FileStatesMax+1)} {
		if _, err := e.fileStates(filesAccount, bad); err == nil {
			t.Fatalf("accepted %d files", len(bad))
		}
	}
	if _, err := e.fileStates("", []FileRef{{"IMG_1.JPG", 3, 1000}}); err == nil {
		t.Fatal("accepted no account")
	}
	// The protocol refuses an account Pixel does not have.
	reply := e.HandleJSON([]byte(`{"op":"file_states","account":"nobody@example.com","files":[{"n":"IMG_1.JPG","s":3,"t":1000}]}`), "settings")
	if !strings.Contains(string(reply), `"ok":false`) {
		t.Fatalf("unknown account answered: %s", reply)
	}
}

// A server file is queued under its cleaned name; asking with the server's name finds it.
func TestFileStatesMatchCleanedServerNames(t *testing.T) {
	e := newEngine(t, nil)
	importFile(t, e, "Trip_ 1.jpg", "trip", 50) // remote.CleanName("Trip: 1.jpg")
	if s := states(t, e, FileRef{"Trip: 1.jpg", 4, 50}); s[0] != "queued" {
		t.Fatalf("cleaned name = %q", s[0])
	}
}

// Completed uploads stay known after the history is cleared and after a restart, and
// completed jobs from older builds are recorded once when the queue opens.
func TestUploadedFilesSurviveClearAndRestart(t *testing.T) {
	runner := func(context.Context, []string, string, string, func(Progress)) (string, error) {
		return "media-key", nil
	}
	e := newEngine(t, runner)
	j := importFile(t, e, "IMG_5.HEIC", "five", 500)
	e.HandleJSON([]byte(`{"op":"conditions","online":true,"wifi":true}`), "daemon")
	e.Tick()
	waitIdle(t, e)
	if j.State != "completed" {
		t.Fatalf("upload did not complete: %s", j.State)
	}
	if s := states(t, e, FileRef{"IMG_5.HEIC", 4, 500}); s[0] != "uploaded" {
		t.Fatalf("completed upload = %q", s[0])
	}
	older := importFile(t, e, "IMG_6.HEIC", "older", 600)
	older.State, older.Completed = "completed", 1700000000
	if err := e.save(); err != nil {
		t.Fatal(err)
	}
	e.HandleJSON([]byte(`{"op":"clear_completed"}`), "settings")
	if len(e.state.Jobs) != 0 {
		t.Fatal("history not cleared")
	}
	if s := states(t, e, FileRef{"IMG_5.HEIC", 4, 500}); s[0] != "uploaded" {
		t.Fatalf("after clearing the history = %q", s[0])
	}
	e.Close()
	next, err := Open(e.root, nil)
	if err != nil {
		t.Fatal(err)
	}
	if s := states(t, next, FileRef{"IMG_5.HEIC", 4, 500}, FileRef{"IMG_6.HEIC", 5, 600}); s[0] != "uploaded" || s[1] != "" {
		t.Fatalf("after restart = %q", s)
	}
	// A completed job of an older build (before the key file) is recorded at open, once.
	_ = os.Remove(next.uploadedFilesPath())
	old := importFile(t, next, "IMG_7.HEIC", "seven", 700)
	old.State, old.Completed = "completed", 1700000000
	if err := next.save(); err != nil {
		t.Fatal(err)
	}
	next.Close()
	for round := 0; round < 2; round++ {
		again, err := Open(e.root, nil)
		if err != nil {
			t.Fatal(err)
		}
		if s := states(t, again, FileRef{"IMG_7.HEIC", 5, 700}); s[0] != "uploaded" {
			t.Fatalf("older completed job = %q", s[0])
		}
		again.Close()
	}
	raw, _ := os.ReadFile(filepath.Join(e.root, "uploaded-files.txt"))
	if lines := strings.Count(string(raw), "\n"); lines != 1 {
		t.Fatalf("key file has %d lines, want 1: %q", lines, raw)
	}
	// A damaged line is skipped.
	if err := os.WriteFile(filepath.Join(e.root, "uploaded-files.txt"), append([]byte("zz\n\n"), raw...), 0600); err != nil {
		t.Fatal(err)
	}
	again, err := Open(e.root, nil)
	if err != nil {
		t.Fatal(err)
	}
	if s := states(t, again, FileRef{"IMG_7.HEIC", 5, 700}); s[0] != "uploaded" {
		t.Fatalf("after a damaged line = %q", s[0])
	}
}

// The same media imported under another name or date is absorbed by the queued or
// uploaded job, and then counts as that job's file.
func TestAbsorbedImportsShareTheJobState(t *testing.T) {
	runner := func(context.Context, []string, string, string, func(Progress)) (string, error) {
		return "media-key", nil
	}
	e := newEngine(t, runner)
	first := importFile(t, e, "IMG_8.JPG", "same", 800)
	dup := importFile(t, e, "IMG_8 copy.JPG", "same", 801)
	if dup.State != "cancelled" || len(first.Aliases) != 1 {
		t.Fatalf("copy %s, aliases %v", dup.State, first.Aliases)
	}
	if s := states(t, e, FileRef{"IMG_8 copy.JPG", 4, 801}); s[0] != "queued" {
		t.Fatalf("absorbed copy = %q", s[0])
	}
	e.HandleJSON([]byte(`{"op":"conditions","online":true,"wifi":true}`), "daemon")
	e.Tick()
	waitIdle(t, e)
	if first.State != "completed" {
		t.Fatalf("upload did not complete: %s", first.State)
	}
	// Absorbed into a completed job: recorded at once.
	later := importFile(t, e, "elsewhere.jpg", "same", 900)
	if later.State != "cancelled" {
		t.Fatalf("third copy %s", later.State)
	}
	e.HandleJSON([]byte(`{"op":"clear_completed"}`), "settings")
	got := states(t, e, FileRef{"IMG_8.JPG", 4, 800}, FileRef{"IMG_8 copy.JPG", 4, 801}, FileRef{"elsewhere.jpg", 4, 900})
	if strings.Join(got, ",") != "uploaded,uploaded,uploaded" {
		t.Fatalf("after completion = %q", got)
	}
	// Aliases are bounded and persisted with the job.
	j := importFile(t, e, "bounded.jpg", "bounded", 1)
	for i := 0; i < maxAliases+4; i++ {
		importFile(t, e, fmt.Sprintf("bounded %d.jpg", i), "bounded", 1)
	}
	if len(j.Aliases) != maxAliases {
		t.Fatalf("aliases = %d", len(j.Aliases))
	}
	b, _ := json.Marshal(j)
	var back Job
	if json.Unmarshal(b, &back) != nil || len(back.Aliases) != maxAliases {
		t.Fatal("aliases not persisted")
	}
}

// The largest request fits MaxMessage and its reply does too.
func TestFileStatesLargestRequest(t *testing.T) {
	e := newEngine(t, nil)
	files := make([]FileRef, FileStatesMax)
	for i := range files {
		files[i] = FileRef{fmt.Sprintf("IMG_%05d.HEIC", i), 4_000_000, 1_700_000_000}
	}
	v, err := e.fileStates(filesAccount, files)
	if err != nil {
		t.Fatal(err)
	}
	if b := response(v, nil); strings.Contains(string(b), "response_too_large") || len(b) > MaxMessage {
		t.Fatalf("reply of %d bytes", len(b))
	}
	req, _ := json.Marshal(Request{Op: "file_states", Account: filesAccount, Files: files})
	if len(req) > MaxMessage {
		t.Fatalf("largest request is %d bytes", len(req))
	}
}

// Check with Google for a server file: the file is read (not stored), its SHA-1 looked
// up, and a match counts as uploaded from then on, also after a restart.
func TestRemoteCheckRecordsFilesGoogleHas(t *testing.T) {
	release := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/dav/Trip: 1.jpg", "/dav/new.jpg":
			w.Write([]byte(strings.TrimPrefix(r.URL.Path, "/dav/")))
		case "/dav/slow.mov":
			w.Header().Set("Content-Length", "1000000")
			w.Write(make([]byte, 1000))
			w.(http.Flusher).Flush()
			select {
			case <-release:
			case <-r.Context().Done():
			}
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	defer close(release)
	old := remoteHashLookup
	defer func() { remoteHashLookup = old }()
	inGoogle := sha1.Sum([]byte("Trip: 1.jpg"))
	var asked []string
	var mu sync.Mutex
	remoteHashLookup = func(account string, sum []byte) (bool, error) {
		mu.Lock()
		asked = append(asked, account)
		mu.Unlock()
		return bytes.Equal(sum, inGoogle[:]), nil
	}
	e := newEngine(t, nil)
	srv := &remote.Server{Kind: "webdav", URL: server.URL + "/dav"}
	check := func(id, p string) (map[string]any, error) {
		v, err := e.remoteCheck(Request{ID: id, Remote: srv, Path: p, Account: filesAccount, Timestamp: 77})
		if err != nil {
			return nil, err
		}
		return v.(map[string]any), nil
	}
	found, err := check("c-1", "/Trip: 1.jpg")
	if err != nil || found["found"] != true || found["size"] != int64(11) {
		t.Fatalf("found: %v %v", found, err)
	}
	missing, err := check("c-2", "/new.jpg")
	if err != nil || missing["found"] != false {
		t.Fatalf("missing: %v %v", missing, err)
	}
	if _, err := check("c-3", "/gone.jpg"); !errors.Is(err, remote.ErrNotFound) {
		t.Fatalf("gone: %v", err)
	}
	if len(asked) != 2 || asked[0] != filesAccount {
		t.Fatalf("lookups %v", asked)
	}
	// The browser asks with the server's name, size and listing date.
	got := states(t, e, FileRef{"Trip: 1.jpg", 11, 77}, FileRef{"new.jpg", 7, 77}, FileRef{"Trip: 1.jpg", 11, 78})
	if strings.Join(got, ",") != "uploaded,," {
		t.Fatalf("states %q", got)
	}
	e.Close()
	next, err := Open(e.root, nil)
	if err != nil {
		t.Fatal(err)
	}
	if s := states(t, next, FileRef{"Trip: 1.jpg", 11, 77}); s[0] != "uploaded" {
		t.Fatalf("after restart %q", s[0])
	}
	// Progress and cancel follow it by id; bad requests are refused.
	done := make(chan error, 1)
	go func() {
		_, err := next.remoteCheck(Request{ID: "c-4", Remote: srv, Path: "/slow.mov", Account: filesAccount, Timestamp: 1})
		done <- err
	}()
	deadline := time.Now().Add(5 * time.Second)
	for {
		p := call(t, next, "photos", map[string]any{"op": "remote_progress", "id": "c-4"})
		if strings.Contains(string(p.Data), `"done":1000`) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("no progress: %s", p.Data)
		}
		time.Sleep(20 * time.Millisecond)
	}
	call(t, next, "photos", map[string]any{"op": "remote_cancel", "id": "c-4"})
	select {
	case err := <-done:
		if !errors.Is(err, remote.ErrCancelled) {
			t.Fatalf("cancelled check: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("cancel did not stop the check")
	}
	for _, bad := range []Request{
		{ID: "", Remote: srv, Path: "/new.jpg", Account: filesAccount},
		{ID: "c-5", Path: "/new.jpg", Account: filesAccount},
		{ID: "c-6", Remote: srv, Path: "/new.jpg"},
	} {
		if _, err := next.remoteCheck(bad); err == nil {
			t.Fatalf("accepted %+v", bad)
		}
	}
	if r := call(t, next, "settings", map[string]any{"op": "remote_check", "id": "c-7", "remote": srv, "path": "/new.jpg", "account": "nobody@example.com"}); r.OK {
		t.Fatal("unknown account accepted")
	}
}

// Check with Google for a file from Files: the app hashes it and sends its name, size
// and date with the hash; a match counts as uploaded from then on.
func TestHashLookupRecordsFilesGoogleHas(t *testing.T) {
	old := remoteHashLookup
	defer func() { remoteHashLookup = old }()
	inGoogle := sha1.Sum([]byte("drive photo"))
	remoteHashLookup = func(account string, sum []byte) (bool, error) {
		if account != filesAccount {
			t.Fatalf("account %q", account)
		}
		return bytes.Equal(sum, inGoogle[:]), nil
	}
	e := newEngine(t, nil)
	v, err := e.hashLookup(filesAccount, inGoogle[:], []FileRef{{"IMG_1.HEIC", 11, 300}})
	if err != nil || v.(map[string]any)["found"] != true {
		t.Fatalf("found: %v %v", v, err)
	}
	other := sha1.Sum([]byte("new"))
	if v, _ := e.hashLookup(filesAccount, other[:], []FileRef{{"IMG_2.HEIC", 3, 300}}); v.(map[string]any)["found"] != false {
		t.Fatalf("missing: %v", v)
	}
	if v, _ := e.hashLookup(filesAccount, inGoogle[:], nil); v.(map[string]any)["found"] != true {
		t.Fatal("without files")
	}
	got := states(t, e, FileRef{"IMG_1.HEIC", 11, 300}, FileRef{"IMG_2.HEIC", 3, 300})
	if strings.Join(got, ",") != "uploaded," {
		t.Fatalf("states %q", got)
	}
	// Bad file descriptions are refused before anything is asked.
	hash := fmt.Sprintf("%x", inGoogle)
	for _, files := range [][]FileRef{{{"a.jpg", 1, 1}, {"b.jpg", 1, 1}}, {{"", 1, 1}}, {{"a.jpg", 0, 1}}} {
		if _, err := e.remoteHash(Request{Hash: hash, Account: filesAccount, Files: files}); err == nil {
			t.Fatalf("accepted %+v", files)
		}
	}
}
