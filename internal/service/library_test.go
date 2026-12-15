package service

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

// importWith queues one job with the given content and PhotoKit identifier.
func importWith(t *testing.T, e *Engine, asset, content string) *Job {
	t.Helper()
	r := Request{Account: "a@example.com", Quality: "original", Asset: asset, Resources: []Resource{{Name: "photo.jpg", Size: int64(len(content))}}}
	v, err := e.begin(r, "photos")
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

func TestAssetIdentifierIsStoredAndValidated(t *testing.T) {
	e := newEngine(t, nil)
	j := importWith(t, e, "ABC-123/L0/001", "abc")
	if j.Asset != "ABC-123/L0/001" {
		t.Fatalf("asset not stored: %q", j.Asset)
	}
	for _, bad := range []string{"a\nb", "a\x00b", strings.Repeat("x", 256)} {
		if _, err := e.begin(Request{Account: "a", Quality: "original", Asset: bad, Resources: []Resource{{"b.jpg", 3}}}, "photos"); err == nil {
			t.Fatalf("accepted asset %q", bad)
		}
	}
	reopened, err := Open(e.root, nil)
	if err != nil {
		t.Fatal(err)
	}
	if reopened.find(j.ID).Asset != j.Asset {
		t.Fatal("asset lost on restart")
	}
}

// sealContent imports content like importWith and returns the seal reply.
func sealContent(t *testing.T, e *Engine, asset, content string) (*Job, map[string]any) {
	t.Helper()
	r := Request{Account: "a@example.com", Quality: "original", Asset: asset, Resources: []Resource{{Name: "photo.jpg", Size: int64(len(content))}}}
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

// Issue #73: a failed job must not block importing the same media again. A job that
// used up its retries is revived with its staged files and committed parts.
func TestFailedJobDoesNotBlockReimport(t *testing.T) {
	e := newEngine(t, nil)
	first := importWith(t, e, "", "same")
	first.State = "failed"
	first.Error = "upload_failed_check_account_and_network"
	first.Attempts = 4
	first.Parts = map[string]string{"photo.jpg": "kept"}
	second, reply := sealContent(t, e, "asset-1", "same")
	if second.State != "cancelled" || reply["id"] != first.ID || reply["duplicate"] != true {
		t.Fatalf("re-import did not reuse the failed job: %s %v", second.State, reply)
	}
	if first.State != "pending" || first.Attempts != 0 || first.Error != "" || first.Parts["photo.jpg"] != "kept" {
		t.Fatalf("failed job not revived: %s/%s attempts=%d parts=%v", first.State, first.Error, first.Attempts, first.Parts)
	}
	if first.Asset != "asset-1" {
		t.Fatalf("library link not carried over: %q", first.Asset)
	}
	// A pending or completed job still deduplicates.
	third := importWith(t, e, "", "same")
	if third.State != "cancelled" {
		t.Fatalf("duplicate of a pending job queued again: %s", third.State)
	}
}

// A failed job whose staged files are gone is replaced by the new import, which keeps
// the parts it had committed.
func TestFailedJobWithoutFilesIsReplaced(t *testing.T) {
	e := newEngine(t, nil)
	first := importWith(t, e, "asset-1", "same")
	first.State = "failed"
	first.Error = "upload_failed_check_account_and_network"
	first.Parts = map[string]string{"photo.jpg": "kept"}
	if err := os.RemoveAll(e.jobDir(first.ID)); err != nil {
		t.Fatal(err)
	}
	second, reply := sealContent(t, e, "", "same")
	if second.State != "pending" || reply["id"] != second.ID {
		t.Fatalf("re-import not queued: %s %v", second.State, reply)
	}
	if first.State != "cancelled" || first.Error != "superseded" {
		t.Fatalf("failed job not superseded: %s/%s", first.State, first.Error)
	}
	if second.Asset != "asset-1" || second.Parts["photo.jpg"] != "kept" {
		t.Fatalf("link or parts not carried over: %q %v", second.Asset, second.Parts)
	}
}

// An uncertain commit may already be in Google Photos: a new import (an automatic
// backup request) must not resend it. Only Retry in Pixel does.
func TestUncertainFailureIsNotResentByReimport(t *testing.T) {
	for _, code := range []string{"commit_outcome_unknown", "remote_live_photo_component_exists"} {
		e := newEngine(t, nil)
		first := importWith(t, e, "asset-1", "same")
		first.State = "failed"
		first.Error = code
		second, reply := sealContent(t, e, "", "same")
		if second.State != "cancelled" || reply["id"] != first.ID {
			t.Fatalf("%s: re-import queued a new upload: %s %v", code, second.State, reply)
		}
		if first.State != "failed" || first.Error != code {
			t.Fatalf("%s: uncertain job was changed: %s/%s", code, first.State, first.Error)
		}
	}
}

func TestCompletionTimeIsRecorded(t *testing.T) {
	e := newEngine(t, func(context.Context, []string, string, string, func(Progress)) (string, error) {
		return "media-key", nil
	})
	e.online, e.wifi = true, true
	j := importWith(t, e, "asset-1", "abc")
	before := time.Now().Unix()
	e.Tick()
	waitIdle(t, e)
	if j.State != "completed" || j.Completed < before {
		t.Fatalf("completion not recorded: %s %d", j.State, j.Completed)
	}
}

// Issue #74: a part committed by an earlier attempt is not uploaded again.
func TestCommittedPartsAreSkippedOnRetry(t *testing.T) {
	var attempts [][]string
	runner := func(ctx context.Context, paths []string, _, _ string, cb func(Progress)) (string, error) {
		done := committedParts(ctx)
		var sent []string
		for _, p := range paths {
			name := filepath.Base(p)
			if done[name] != "" {
				continue
			}
			sent = append(sent, name)
		}
		attempts = append(attempts, sent)
		if len(attempts) == 1 {
			cb(Progress{State: "uploading", Part: "preview.jpg", PartKey: "jpg-key"})
			return "", errors.New("second photo failed")
		}
		return done["preview.jpg"], nil
	}
	e := newEngine(t, runner)
	e.online, e.wifi = true, true
	v, err := e.begin(Request{Account: "a", Quality: "original", Resources: []Resource{{"preview.jpg", 1}, {"original.dng", 1}}}, "photos")
	if err != nil {
		t.Fatal(err)
	}
	j := e.find(v.(map[string]any)["id"].(string))
	for i := range j.Resources {
		if err := e.appendChunk(j, Request{Index: i, Offset: 0, Data: []byte{byte('a' + i)}}); err != nil {
			t.Fatal(err)
		}
	}
	if _, err = e.seal(j); err != nil {
		t.Fatal(err)
	}
	e.Tick()
	waitIdle(t, e)
	if j.State != "pending" || j.Parts["preview.jpg"] != "jpg-key" {
		t.Fatalf("first attempt: %s %v", j.State, j.Parts)
	}
	reopened, err := Open(e.root, runner)
	if err != nil {
		t.Fatal(err)
	}
	if reopened.find(j.ID).Parts["preview.jpg"] != "jpg-key" {
		t.Fatal("committed part lost on restart")
	}
	j.Next = 0
	e.Tick()
	waitIdle(t, e)
	if len(attempts) != 2 || strings.Join(attempts[1], ",") != "original.dng" {
		t.Fatalf("retry uploaded committed parts again: %v", attempts)
	}
	if j.State != "completed" || j.MediaKey != "jpg-key" {
		t.Fatalf("retry did not complete with the first key: %s %q", j.State, j.MediaKey)
	}
}

// A restart while committing normally makes the outcome unknown. When every RAW+JPEG
// part had already recorded its commit, the job is complete.
func TestRestartAfterAllPartsCommittedCompletes(t *testing.T) {
	e := newEngine(t, nil)
	v, err := e.begin(Request{Account: "a", Quality: "original", Asset: "raw-1", Resources: []Resource{{"preview.jpg", 1}, {"original.dng", 1}}}, "photos")
	if err != nil {
		t.Fatal(err)
	}
	j := e.find(v.(map[string]any)["id"].(string))
	for i := range j.Resources {
		if err := e.appendChunk(j, Request{Index: i, Offset: 0, Data: []byte{byte('a' + i)}}); err != nil {
			t.Fatal(err)
		}
	}
	if _, err = e.seal(j); err != nil {
		t.Fatal(err)
	}
	other := importWith(t, e, "", "other")
	j.State, other.State = "committing", "committing"
	j.Parts = map[string]string{"preview.jpg": "jpg-key", "original.dng": "dng-key"}
	other.Parts = map[string]string{"photo.jpg": "only"}
	if err = e.save(); err != nil {
		t.Fatal(err)
	}
	reopened, err := Open(e.root, nil)
	if err != nil {
		t.Fatal(err)
	}
	got := reopened.find(j.ID)
	if got.State != "completed" || got.MediaKey != "jpg-key" || got.Completed == 0 {
		t.Fatalf("all parts committed but not completed: %s %q", got.State, got.MediaKey)
	}
	if _, ok := reopened.uploaded["raw-1"]; !ok {
		t.Fatal("completed job not recorded as uploaded")
	}
	if o := reopened.find(other.ID); o.State != "failed" || o.Error != "commit_outcome_unknown" {
		t.Fatalf("single-part commit outcome must stay unknown: %s/%s", o.State, o.Error)
	}
}

func TestAssetsPageListsHistory(t *testing.T) {
	e := newEngine(t, nil)
	for i := 0; i < AssetPage+5; i++ {
		importWith(t, e, "asset-"+string(rune('a'+i%26)), strings.Repeat("x", i+1))
	}
	reply := e.HandleJSON([]byte(`{"op":"assets","cursor":0}`), "settings")
	var page struct {
		OK   bool `json:"ok"`
		Data struct {
			Items []map[string]any `json:"items"`
			Next  int              `json:"next"`
		} `json:"data"`
	}
	if json.Unmarshal(reply, &page) != nil || !page.OK || len(page.Data.Items) != AssetPage || page.Data.Next != AssetPage {
		t.Fatalf("first page wrong: %s", reply[:min(len(reply), 200)])
	}
	if len(reply) > MaxMessage {
		t.Fatal("page larger than the IPC limit")
	}
	item := page.Data.Items[0]
	if item["a"] != "asset-a" || item["n"] != "photo.jpg" || item["s"] != "pending" {
		t.Fatalf("item fields wrong: %v", item)
	}
	reply = e.HandleJSON([]byte(`{"op":"assets","cursor":200}`), "settings")
	if json.Unmarshal(reply, &page) != nil || len(page.Data.Items) != 5 || page.Data.Next != -1 {
		t.Fatal("last page wrong")
	}
	if !roleAllowed("googlephotos", "assets") || roleAllowed("daemon", "assets") {
		t.Fatal("assets role policy wrong")
	}
}

func TestRemoteHashValidatesAndUsesLookup(t *testing.T) {
	e := relayEngine(t, nil)
	previous := remoteHashLookup
	defer func() { remoteHashLookup = previous }()
	var asked string
	remoteHashLookup = func(account string, sum []byte) (bool, error) {
		asked = account
		return sum[0] == 0xaa, nil
	}
	// No account configured: rejected without a lookup.
	reply := e.HandleJSON([]byte(`{"op":"remote_hash","hash":"aa00000000000000000000000000000000000000"}`), "settings")
	if strings.Contains(string(reply), `"ok":true`) || asked != "" {
		t.Fatalf("lookup without an account: %s", reply)
	}
	for _, bad := range []string{"zz", "aa", strings.Repeat("a", 41)} {
		reply = e.HandleJSON([]byte(`{"op":"remote_hash","hash":"`+bad+`"}`), "settings")
		if strings.Contains(string(reply), `"ok":true`) {
			t.Fatalf("accepted hash %q", bad)
		}
	}
	if roleAllowed("daemon", "remote_hash") {
		t.Fatal("daemon may not query the library")
	}
	_ = os.Remove(filepath.Join(e.root, "missing"))
}

func TestStoppedEngineRejectsRequests(t *testing.T) {
	e := newEngine(t, nil)
	e.Close()
	if reply := e.HandleJSON([]byte(`{"op":"ping"}`), "settings"); strings.Contains(string(reply), `"ok":true`) {
		t.Fatal("stopped engine answered")
	}
}

func uploadedAssets(t *testing.T, e *Engine) map[string]bool {
	t.Helper()
	found := map[string]bool{}
	b, _ := json.Marshal(map[string]any{"op": "uploaded", "cursor": 0})
	var out struct {
		Ok   bool
		Data struct {
			Items []struct {
				A string
				S string
			}
		}
	}
	if err := json.Unmarshal(e.HandleJSON(b, "settings"), &out); err != nil || !out.Ok {
		t.Fatal("uploaded op failed")
	}
	for _, item := range out.Data.Items {
		if item.S == "completed" {
			found[item.A] = true
		}
	}
	return found
}

// Clearing the completed history must not make uploaded photos look not backed up.
func TestUploadedAssetsSurviveClearAndRestart(t *testing.T) {
	e := newEngine(t, func(context.Context, []string, string, string, func(Progress)) (string, error) {
		return "media-key", nil
	})
	j := importWith(t, e, "asset-uploaded/L0/001", "photo")
	e.HandleJSON([]byte(`{"op":"conditions","online":true,"wifi":true}`), "daemon")
	e.Tick()
	waitIdle(t, e)
	if j.State != "completed" || !uploadedAssets(t, e)["asset-uploaded/L0/001"] {
		t.Fatalf("completed upload not recorded: %+v", j)
	}
	e.HandleJSON([]byte(`{"op":"clear_completed"}`), "settings")
	if len(e.state.Jobs) != 0 || !uploadedAssets(t, e)["asset-uploaded/L0/001"] {
		t.Fatal("record lost when the history was cleared")
	}
	e.Close()
	next, err := Open(e.root, nil)
	if err != nil {
		t.Fatal(err)
	}
	if !uploadedAssets(t, next)["asset-uploaded/L0/001"] {
		t.Fatal("record lost on restart")
	}
}

// A re-import of media already uploaded without a library link adds the link.
func TestDuplicateImportKeepsLibraryLink(t *testing.T) {
	e := newEngine(t, nil)
	old := importWith(t, e, "", "same")
	old.State = "completed"
	old.Completed = 1700000000
	old.OriginalPolicy = 1
	importWith(t, e, "asset-dup/L0/001", "same")
	if old.Asset != "asset-dup/L0/001" || !uploadedAssets(t, e)["asset-dup/L0/001"] {
		t.Fatalf("duplicate import dropped the link: %+v", old)
	}
}

// Older builds' completed jobs with a link are recorded once at startup.
func TestCompletedJobsAreRecordedAtOpen(t *testing.T) {
	e := newEngine(t, nil)
	j := importWith(t, e, "asset-old/L0/001", "older")
	j.State = "completed"
	j.Completed = 1700000000
	if err := e.save(); err != nil {
		t.Fatal(err)
	}
	next, err := Open(e.root, nil)
	if err != nil {
		t.Fatal(err)
	}
	if !uploadedAssets(t, next)["asset-old/L0/001"] {
		t.Fatal("existing completed job not recorded")
	}
	raw, _ := os.ReadFile(filepath.Join(e.root, "uploaded.jsonl"))
	if strings.Count(string(raw), "asset-old") != 1 {
		t.Fatalf("record written more than once: %q", raw)
	}
	if _, err := Open(e.root, nil); err != nil {
		t.Fatal(err)
	}
	raw, _ = os.ReadFile(filepath.Join(e.root, "uploaded.jsonl"))
	if strings.Count(string(raw), "asset-old") != 1 {
		t.Fatalf("record rewritten on every start: %q", raw)
	}
}

func TestBacklogCountsUnfinishedBytes(t *testing.T) {
	e := newEngine(t, nil)
	a := importWith(t, e, "asset-a/L0/001", "aaaa")
	importWith(t, e, "asset-b/L0/001", "bbbbbb")
	done := importWith(t, e, "asset-c/L0/001", "cc")
	done.State = "completed"
	a.Uploaded = 1
	var out struct {
		Ok   bool
		Data struct{ Items, Bytes int64 }
	}
	if err := json.Unmarshal(e.HandleJSON([]byte(`{"op":"backlog"}`), "googlephotos"), &out); err != nil || !out.Ok {
		t.Fatal("backlog op failed")
	}
	if out.Data.Items != 2 || out.Data.Bytes != 3+6 {
		t.Fatalf("backlog = %+v, want 2 items, 9 bytes", out.Data)
	}
}

func TestQueueStatsAndRecentPage(t *testing.T) {
	e := newEngine(t, nil)
	now := time.Unix(1800000000, 0)
	for i := 0; i < 3; i++ {
		j := importWith(t, e, fmt.Sprintf("done-%d/L0/001", i), fmt.Sprintf("done-%d-..........", i))
		j.State = "completed"
		j.Total = 10000000
		j.StartedMs = (now.Unix() - 100 + int64(i)*20) * 1000
		j.Completed = now.Unix() - 80 + int64(i)*20
		j.DurationMs = 20000
	}
	waiting := importWith(t, e, "waiting/L0/001", "waiting-content")
	waiting.Total, waiting.Uploaded = 10000000, 5000000
	failed := importWith(t, e, "failed/L0/001", "failed-content")
	failed.State = "failed"
	stats := e.queueStats(now)
	// 30 MB over 60 s of wall time.
	if stats["items"] != 1 || stats["bytes"] != int64(5000000) || stats["problems"] != 1 || stats["total"] != 5 {
		t.Fatalf("stats = %+v", stats)
	}
	if rate := stats["bytesPerSecond"].(float64); rate < 499999 || rate > 500001 {
		t.Fatalf("rate = %v", rate)
	}
	page, err := e.recentPage(0)
	if err != nil {
		t.Fatal(err)
	}
	jobs := page.(map[string]any)["jobs"].([]*Job)
	if len(jobs) != 5 || jobs[0] != failed || jobs[4] != e.state.Jobs[0] || page.(map[string]any)["next"] != -1 {
		t.Fatal("recent page is not newest first")
	}
	if _, err := e.recentPage(6); err == nil {
		t.Fatal("accepted a cursor past the end")
	}
	b, _ := json.Marshal(map[string]any{"op": "queue_stats"})
	if !strings.Contains(string(e.HandleJSON(b, "settings")), `"ok":true`) {
		t.Fatal("queue_stats op failed")
	}
}

func TestConcurrentUploadLimit(t *testing.T) {
	o := defaults()
	for _, n := range []int{1, 4, 8} {
		o.Concurrent = n
		if !o.valid() {
			t.Fatalf("rejected %d concurrent uploads", n)
		}
	}
	for _, n := range []int{0, 9} {
		o.Concurrent = n
		if o.valid() {
			t.Fatalf("accepted %d concurrent uploads", n)
		}
	}
}

func TestProblemsPageOnlyProblems(t *testing.T) {
	e := newEngine(t, nil)
	var want []*Job
	for i := 0; i < 60; i++ {
		j := importWith(t, e, "", fmt.Sprintf("content-%03d", i))
		switch i % 3 {
		case 0:
			j.State = "failed"
			want = append(want, j)
		case 1:
			j.State, j.Error = "pending", "upload_failed_retrying"
			want = append(want, j)
		default:
			j.State = "completed"
		}
	}
	var got []*Job
	for cursor := 0; cursor >= 0; {
		page, err := e.problemsPage(cursor)
		if err != nil {
			t.Fatal(err)
		}
		got = append(got, page.(map[string]any)["jobs"].([]*Job)...)
		cursor = page.(map[string]any)["next"].(int)
	}
	if len(got) != len(want) {
		t.Fatalf("got %d problems, want %d", len(got), len(want))
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("problem %d out of order", i)
		}
	}
	if _, err := e.problemsPage(len(want) + 1); err == nil {
		t.Fatal("accepted a cursor past the end")
	}
}

func TestFailedRepliesSayWhy(t *testing.T) {
	for err, want := range map[error]string{
		errRequest:                              "invalid_request",
		errQueueFull:                            "queue_full",
		errStorage:                              "storage_error",
		fmt.Errorf("write: %w", syscall.ENOSPC): "no_space",
		errors.New("secret path /var/x"):        "operation_failed",
	} {
		if got := string(response(nil, err)); got != `{"error":"`+want+`","ok":false}` {
			t.Fatalf("%v -> %s", err, got)
		}
	}
}
