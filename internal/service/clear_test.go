package service

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

func importDistinct(t *testing.T, e *Engine, data string) *Job {
	t.Helper()
	v, err := e.begin(Request{Account: "a@example.com", Quality: "original", Resources: []Resource{{Name: "photo.jpg", Size: int64(len(data))}}}, "photos")
	if err != nil {
		t.Fatal(err)
	}
	j := e.find(v.(map[string]any)["id"].(string))
	if err = e.appendChunk(j, Request{Index: 0, Offset: 0, Data: []byte(data)}); err != nil {
		t.Fatal(err)
	}
	if _, err = e.seal(j); err != nil {
		t.Fatal(err)
	}
	if j.State != "pending" {
		t.Fatalf("fixture import %q is %q, want pending", data, j.State)
	}
	return j
}

func assertJobGone(t *testing.T, e *Engine, id string) {
	t.Helper()
	if e.find(id) != nil {
		t.Fatalf("job %s remains in the index", id)
	}
	if _, err := e.handle(Request{Op: "job", ID: id}, "photos"); err == nil {
		t.Fatalf("job %s remains accessible through the protocol", id)
	}
	if _, err := os.Stat(e.jobDir(id)); !os.IsNotExist(err) {
		t.Fatalf("staging directory of job %s was not deleted: %v", id, err)
	}
}

func TestClearFailedRemovesOnlyFailedJobsAndTheirMedia(t *testing.T) {
	e := newEngine(t, nil)
	pending := importDistinct(t, e, "pending")
	failed := importDistinct(t, e, "failed")
	completed := importDistinct(t, e, "completed")
	alsoFailed := importDistinct(t, e, "also failed")
	importing, err := e.begin(Request{Account: "a@example.com", Quality: "original", Resources: []Resource{{Name: "partial.jpg", Size: 3}}}, "photos")
	if err != nil {
		t.Fatal(err)
	}
	importingID := importing.(map[string]any)["id"].(string)
	failed.State, alsoFailed.State, completed.State = "failed", "failed", "completed"
	if err := e.save(); err != nil {
		t.Fatal(err)
	}
	for _, j := range []*Job{failed, alsoFailed} {
		if _, err := os.Stat(e.jobDir(j.ID)); err != nil {
			t.Fatalf("fixture lacks staged media for a failed job: %v", err)
		}
	}

	backing := e.state.Jobs
	if _, err := e.handle(Request{Op: "clear_failed"}, "settings"); err != nil {
		t.Fatal(err)
	}

	want := []string{pending.ID, completed.ID, importingID}
	if len(e.state.Jobs) != len(want) || len(e.jobsByID) != len(want) {
		t.Fatalf("clear_failed kept %d jobs, want %d", len(e.state.Jobs), len(want))
	}
	for i, id := range want {
		if e.state.Jobs[i].ID != id || e.find(id) == nil {
			t.Fatal("clear_failed removed a live job or reordered the queue")
		}
	}
	assertJobGone(t, e, failed.ID)
	assertJobGone(t, e, alsoFailed.ID)
	for _, j := range backing[len(want):] {
		if j != nil {
			t.Fatal("removed job retained by the queue backing array")
		}
	}
	reopened, err := Open(e.root, nil)
	if err != nil || len(reopened.state.Jobs) != len(want) || reopened.find(failed.ID) != nil {
		t.Fatalf("clear_failed did not persist across a restart: %v", err)
	}
}

func TestClearAllStopsRunningUploadAndEmptiesQueue(t *testing.T) {
	started := make(chan struct{})
	stopped := make(chan struct{})
	e := newEngine(t, func(ctx context.Context, paths []string, _ string, _ string, cb func(Progress)) (string, error) {
		cb(Progress{State: "uploading", Uploaded: 1, Total: 3})
		close(started)
		<-ctx.Done()
		close(stopped)
		return "", ctx.Err()
	})
	running := importDistinct(t, e, "running")
	failed := importDistinct(t, e, "failed")
	completed := importDistinct(t, e, "completed")
	failed.State, completed.State = "failed", "completed"
	importing, err := e.begin(Request{Account: "a@example.com", Quality: "original", Resources: []Resource{{Name: "partial.jpg", Size: 3}}}, "photos")
	if err != nil {
		t.Fatal(err)
	}
	importingID := importing.(map[string]any)["id"].(string)
	e.online, e.wifi = true, true
	e.Tick()
	<-started

	e.mu.Lock()
	if running.State != "uploading" {
		e.mu.Unlock()
		t.Fatalf("fixture upload is %q, want uploading", running.State)
	}
	backing := e.state.Jobs
	_, err = e.handle(Request{Op: "clear_all"}, "settings")
	e.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	<-stopped
	waitIdle(t, e)

	e.mu.Lock()
	defer e.mu.Unlock()
	if len(e.state.Jobs) != 0 || len(e.jobsByID) != 0 || len(e.importHashes) != 0 || len(e.active) != 0 {
		t.Fatal("clear_all left jobs, import hashes or active uploads behind, or the worker restored its job")
	}
	for _, j := range backing {
		if j != nil {
			t.Fatal("removed job retained by the queue backing array")
		}
	}
	for _, id := range []string{running.ID, failed.ID, completed.ID, importingID} {
		assertJobGone(t, e, id)
	}
	if err := e.appendChunk(&Job{ID: importingID, Owner: "photos"}, Request{Index: 0, Offset: 0, Data: []byte("abc")}); err == nil {
		t.Fatal("an import cleared mid-transfer still accepts chunks")
	}
	if _, err := e.handle(Request{Op: "append", ID: importingID, Index: 0, Data: []byte("abc")}, "photos"); err == nil {
		t.Fatal("protocol still routes chunks to a cleared import")
	}
	entries, err := os.ReadDir(filepath.Join(e.root, "media"))
	if err != nil || len(entries) != 0 {
		t.Fatalf("clear_all left staged media behind: %v %v", entries, err)
	}
	reopened, err := Open(e.root, nil)
	if err != nil || len(reopened.state.Jobs) != 0 {
		t.Fatalf("empty queue did not persist across a restart: %v", err)
	}
}

func TestQueueAcceptsNewUploadsAfterClearAll(t *testing.T) {
	uploaded := make(chan string, 1)
	e := newEngine(t, func(_ context.Context, paths []string, _ string, _ string, _ func(Progress)) (string, error) {
		uploaded <- filepath.Base(filepath.Dir(paths[0]))
		return "remote-key", nil
	})
	importDistinct(t, e, "old").State = "failed"
	if _, err := e.handle(Request{Op: "clear_all"}, "settings"); err != nil {
		t.Fatal(err)
	}
	fresh := importDistinct(t, e, "old")
	e.online, e.wifi = true, true
	e.Tick()
	waitIdle(t, e)
	if id := <-uploaded; id != fresh.ID || fresh.State != "completed" {
		t.Fatalf("upload after clear_all ran %s in state %q, want %s completed", id, fresh.State, fresh.ID)
	}
}

func TestClearOnEmptyQueueDoesNotRewriteState(t *testing.T) {
	for _, op := range []string{"clear_failed", "clear_all"} {
		t.Run(op, func(t *testing.T) {
			e := newEngine(t, nil)
			if op == "clear_failed" {
				importTest(t, e, "original")
			}
			path := filepath.Join(e.root, "state.json")
			before, err := os.Stat(path)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := e.handle(Request{Op: op}, "settings"); err != nil {
				t.Fatal(err)
			}
			after, err := os.Stat(path)
			if err != nil || !os.SameFile(before, after) {
				t.Fatalf("%s with nothing to remove rewrote the state file: %v", op, err)
			}
		})
	}

}

// Clearing the queue keeps the upload history: Library tools still know which items
// Pixel uploaded after their jobs are gone.
func TestClearAllKeepsUploadHistory(t *testing.T) {
	e := newEngine(t, func(context.Context, []string, string, string, func(Progress)) (string, error) {
		return "remote-key", nil
	})
	v, err := e.begin(Request{Account: "a@example.com", Quality: "original", Asset: "asset-1", Resources: []Resource{{Name: "photo.jpg", Size: 4}}}, "photos")
	if err != nil {
		t.Fatal(err)
	}
	j := e.find(v.(map[string]any)["id"].(string))
	if err = e.appendChunk(j, Request{Index: 0, Data: []byte("data")}); err != nil {
		t.Fatal(err)
	}
	if _, err = e.seal(j); err != nil {
		t.Fatal(err)
	}
	e.online, e.wifi = true, true
	e.Tick()
	waitIdle(t, e)
	if _, err := e.handle(Request{Op: "clear_all"}, "settings"); err != nil {
		t.Fatal(err)
	}
	e.mu.Lock()
	_, known := e.uploaded["asset-1"]
	e.mu.Unlock()
	reopened, err := Open(e.root, nil)
	if err != nil {
		t.Fatal(err)
	}
	_, persisted := reopened.uploaded["asset-1"]
	if !known || !persisted || len(reopened.state.Jobs) != 0 {
		t.Fatalf("history kept %v, after a restart %v, jobs %d", known, persisted, len(reopened.state.Jobs))
	}
}
