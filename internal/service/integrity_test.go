package service

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestIntegrityReportsAndFixesQueueFiles(t *testing.T) {
	e := newEngine(t, nil)
	intact := importWith(t, e, "a-1", "intact")
	missing := importWith(t, e, "a-2", "missing")
	if err := os.Remove(filepath.Join(e.jobDir(missing.ID), "photo.jpg")); err != nil {
		t.Fatal(err)
	}
	short := importWith(t, e, "a-3", "short")
	short.State = "failed"
	short.Error = "upload_failed_check_account_and_network"
	if err := os.WriteFile(filepath.Join(e.jobDir(short.ID), "photo.jpg"), []byte("x"), 0600); err != nil {
		t.Fatal(err)
	}
	running := importWith(t, e, "a-4", "running")
	if err := os.RemoveAll(e.jobDir(running.ID)); err != nil {
		t.Fatal(err)
	}
	e.active[running.ID] = func() {}
	// An import in progress keeps its folder even though its file is still empty.
	v, err := e.begin(Request{Account: "a@example.com", Quality: "original", Resources: []Resource{{Name: "big.mov", Size: 10}}}, "photos")
	if err != nil {
		t.Fatal(err)
	}
	importing := e.find(v.(map[string]any)["id"].(string))
	done := importWith(t, e, "a-5", "done")
	done.State = "completed"
	if err := os.MkdirAll(e.jobDir(done.ID), 0700); err != nil {
		t.Fatal(err)
	}
	junk := filepath.Join(e.root, "media", "junk")
	if err := os.MkdirAll(junk, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(junk, "left.mov"), make([]byte, 100), 0600); err != nil {
		t.Fatal(err)
	}
	e.recordUploaded(uploadedRecord{Asset: "a-9", Completed: 5, Quality: "original"})

	report := e.integrity()
	// done (completed) still counts as a file that stays: its folder is leftover.
	want := map[string]any{"unfinished": 5, "damaged": 2, "leftover": 2, "remembered": 1}
	for k, v := range want {
		if report[k] != v {
			t.Fatalf("%s = %v, want %v (%v)", k, report[k], v, report)
		}
	}
	if report["leftoverBytes"].(int64) < 100+int64(len("done")) {
		t.Fatalf("leftover bytes %v", report["leftoverBytes"])
	}

	if _, err := e.fixIntegrity("other"); !errors.Is(err, errRequest) {
		t.Fatal("unknown fix accepted")
	}
	got, err := e.fixIntegrity("damaged")
	if err != nil || got.(map[string]any)["fixed"] != 2 {
		t.Fatalf("damaged fix: %v %v", got, err)
	}
	for _, j := range []*Job{missing, short} {
		if j.State != "cancelled" || j.Error != "files_missing" {
			t.Fatalf("damaged job not removed: %s/%s", j.State, j.Error)
		}
		if _, err := os.Stat(e.jobDir(j.ID)); !os.IsNotExist(err) {
			t.Fatal("damaged job folder kept")
		}
	}
	if intact.State != "pending" || running.State != "pending" || importing.State != "importing" {
		t.Fatalf("healthy jobs changed: %s %s %s", intact.State, running.State, importing.State)
	}
	got, err = e.fixIntegrity("leftover")
	if err != nil || got.(map[string]any)["fixed"] != 2 {
		t.Fatalf("leftover fix: %v %v", got, err)
	}
	for _, path := range []string{junk, e.jobDir(done.ID)} {
		if _, err := os.Stat(path); !os.IsNotExist(err) {
			t.Fatalf("leftover kept: %s", path)
		}
	}
	for _, j := range []*Job{intact, importing} {
		if _, err := os.Stat(e.jobDir(j.ID)); err != nil {
			t.Fatalf("leftover fix removed a live job folder: %v", err)
		}
	}
	if r := e.integrity(); r["damaged"] != 0 || r["leftover"] != 0 {
		t.Fatalf("after fixes: %v", r)
	}
	// The fix survives a restart.
	reopened, err := Open(e.root, nil)
	if err != nil {
		t.Fatal(err)
	}
	if reopened.find(missing.ID).State != "cancelled" {
		t.Fatal("fix not saved")
	}
}

// The report and fixes go through the protocol; only settings may delete files.
func TestIntegrityOverProtocol(t *testing.T) {
	e := newEngine(t, nil)
	ok := func(reply []byte) bool {
		var r struct {
			OK bool `json:"ok"`
		}
		return json.Unmarshal(reply, &r) == nil && r.OK
	}
	if !ok(e.HandleJSON([]byte(`{"op":"integrity"}`), "settings")) {
		t.Fatal("integrity report refused")
	}
	if ok(e.HandleJSON([]byte(`{"op":"integrity_fix","id":"leftover"}`), "photos")) {
		t.Fatal("photos role may not delete files")
	}
	if !ok(e.HandleJSON([]byte(`{"op":"integrity_fix","id":"leftover"}`), "settings")) {
		t.Fatal("settings fix refused")
	}
}

func TestReuploadReplacesOnlyCompletedDuplicates(t *testing.T) {
	e := newEngine(t, func(context.Context, []string, string, string, func(Progress)) (string, error) {
		return "media-key", nil
	})
	e.online, e.wifi = true, true
	first := importWith(t, e, "asset-1", "same")
	e.Tick()
	waitIdle(t, e)
	if first.State != "completed" || first.OriginalPolicy != 1 {
		t.Fatalf("first upload: %s %d", first.State, first.OriginalPolicy)
	}
	// A normal re-import is absorbed by the completed upload.
	_, reply := sealContent(t, e, "asset-1", "same")
	if reply["id"] != first.ID {
		t.Fatalf("normal re-import not deduplicated: %v", reply)
	}
	// A requested re-upload is queued as a new upload.
	reup, reply := sealReupload(t, e, "asset-1", "same")
	if reply["id"] != reup.ID || reup.State != "pending" || !reup.Reupload {
		t.Fatalf("re-upload not queued: %s %v", reup.State, reply)
	}
	// While it waits, another re-upload of the same media joins it.
	second, reply := sealReupload(t, e, "asset-1", "same")
	if second.State != "cancelled" || reply["id"] != reup.ID {
		t.Fatalf("queued re-upload duplicated: %s %v", second.State, reply)
	}
	e.Tick()
	waitIdle(t, e)
	if reup.State != "completed" {
		t.Fatalf("re-upload did not complete: %s", reup.State)
	}
}

func sealReupload(t *testing.T, e *Engine, asset, content string) (*Job, map[string]any) {
	t.Helper()
	r := Request{Account: "a@example.com", Quality: "original", Asset: asset, Reupload: true, Resources: []Resource{{Name: "photo.jpg", Size: int64(len(content))}}}
	v, err := e.begin(r, "photos")
	if err != nil {
		t.Fatal(err)
	}
	j := e.find(v.(map[string]any)["id"].(string))
	if err = e.appendChunk(j, Request{Index: 0, Offset: 0, Data: []byte(content)}); err != nil {
		t.Fatal(err)
	}
	reply, err := e.seal(j)
	if err != nil {
		t.Fatal(err)
	}
	return j, reply.(map[string]any)
}

func TestLivePairChecksOnlyInTheEmbeddedCore(t *testing.T) {
	dir := t.TempDir()
	photo, video := filepath.Join(dir, "IMG_1.HEIC"), filepath.Join(dir, "IMG_1.MOV")
	for _, p := range []string{photo, video} {
		if err := os.WriteFile(p, []byte("not a live photo"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	e := newEngine(t, nil)
	// The real rule: files without Apple Live Photo metadata are not a pair.
	got, err := e.livePair(Request{Paths: []string{photo, video}})
	if err != nil || got.(map[string]any)["live"] != false {
		t.Fatalf("plain files paired: %v %v", got, err)
	}
	old := livePairCheck
	t.Cleanup(func() { livePairCheck = old })
	calls := 0
	livePairCheck = func(a, b string) bool { calls++; return a == photo && b == video }
	got, err = e.livePair(Request{Paths: []string{photo, video}})
	if err != nil || got.(map[string]any)["live"] != true || calls != 1 {
		t.Fatalf("pair: %v %v", got, err)
	}
	for _, bad := range [][]string{{photo}, {photo, video, video}, {"IMG_1.HEIC", video}} {
		if _, err := e.livePair(Request{Paths: bad}); !errors.Is(err, errRequest) {
			t.Fatalf("bad paths accepted: %v", bad)
		}
	}
	got, err = e.livePair(Request{Paths: []string{photo, filepath.Join(dir, "gone.MOV")}})
	if err != nil || got.(map[string]any)["live"] != false || calls != 1 {
		t.Fatalf("missing file: %v %v", got, err)
	}
	// The jailbreak daemon serves other processes: it never reads paths for them.
	e.EnableNativeRelay()
	if _, err := e.livePair(Request{Paths: []string{photo, video}}); !errors.Is(err, errRequest) || calls != 1 {
		t.Fatal("daemon read a path for a client")
	}
}

// Real files written like the Camera app (testdata/livephoto, made with the AVFoundation
// generator kept next to them): only a matching identifier with a still-image-time
// track pairs, exactly as the upload itself decides.
func TestLivePairWithRealFiles(t *testing.T) {
	e := newEngine(t, nil)
	dir, err := filepath.Abs("testdata/livephoto")
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		photo, video string
		live         bool
	}{
		{"IMG_0001.JPG", "IMG_0001.MOV", true},  // A Live Photo.
		{"IMG_0004.JPG", "IMG_0004.MOV", true},  // Another one.
		{"IMG_0005.HEIC", "IMG_0005.MOV", true}, // HEIC, as the iPhone saves it.
		{"IMG_0002.JPG", "IMG_0002.MOV", false}, // Same name, no identifiers.
		{"IMG_0003.JPG", "IMG_0003.MOV", false}, // Identifier but no Live Photo video track.
		{"IMG_0001.JPG", "IMG_0004.MOV", false}, // Different identifiers.
	} {
		got, err := e.livePair(Request{Paths: []string{filepath.Join(dir, tc.photo), filepath.Join(dir, tc.video)}})
		if err != nil || got.(map[string]any)["live"] != tc.live {
			t.Errorf("%s + %s: %v %v, want live=%v", tc.photo, tc.video, got, err, tc.live)
		}
	}
}
