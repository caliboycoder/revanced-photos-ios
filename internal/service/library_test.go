package service

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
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

// Issue #73: a failed job must not block importing the same media again.
func TestFailedJobDoesNotBlockReimport(t *testing.T) {
	e := newEngine(t, nil)
	first := importWith(t, e, "asset-1", "same")
	first.State = "failed"
	first.Error = "upload_failed_check_account_and_network"
	second := importWith(t, e, "", "same")
	if second.State != "pending" {
		t.Fatalf("re-import was cancelled as a duplicate of a failed job: %s", second.State)
	}
	if first.State != "cancelled" || first.Error != "superseded" {
		t.Fatalf("failed job not superseded: %s/%s", first.State, first.Error)
	}
	if second.Asset != "asset-1" {
		t.Fatalf("library link not carried over: %q", second.Asset)
	}
	// A pending or completed job still deduplicates.
	third := importWith(t, e, "", "same")
	if third.State != "cancelled" {
		t.Fatalf("duplicate of a pending job queued again: %s", third.State)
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
