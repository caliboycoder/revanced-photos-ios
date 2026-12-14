package service

import (
	"bufio"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
)

// uploadedRecord remembers that a library asset was uploaded, independently of the
// upload history: "Clear completed history" removes jobs, not these records, so the
// Not backed up and Free up space screens keep knowing what is in Google Photos.
type uploadedRecord struct {
	Asset     string `json:"a"`
	Completed int64  `json:"c"`
	Quality   string `json:"q"`
	Account   string `json:"u,omitempty"`
}

// UploadedPage is the number of records per "uploaded" page; it keeps replies under MaxMessage.
const UploadedPage = 300

func (e *Engine) uploadedPath() string { return filepath.Join(e.root, "uploaded.jsonl") }

// loadUploaded reads the append-only record file; the last line for an asset wins.
// Unreadable lines are skipped rather than failing the queue.
func (e *Engine) loadUploaded() {
	e.uploaded = map[string]int{}
	e.uploadedList = nil
	f, err := os.Open(e.uploadedPath())
	if err != nil {
		return
	}
	defer f.Close()
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 4096), 4096)
	for scanner.Scan() {
		var r uploadedRecord
		if json.Unmarshal(scanner.Bytes(), &r) != nil || !validUploaded(r) {
			continue
		}
		e.setUploaded(r)
	}
}

func validUploaded(r uploadedRecord) bool {
	return r.Asset != "" && validAsset(r.Asset) && r.Completed > 0 && validQuality(r.Quality) && !strings.ContainsAny(r.Account, "\n\r")
}

func (e *Engine) setUploaded(r uploadedRecord) {
	if i, ok := e.uploaded[r.Asset]; ok {
		e.uploadedList[i] = r
		return
	}
	e.uploaded[r.Asset] = len(e.uploadedList)
	e.uploadedList = append(e.uploadedList, r)
}

// recordUploaded runs with e.mu held when a job with a library asset completes.
func (e *Engine) recordUploaded(r uploadedRecord) {
	if !validUploaded(r) {
		return
	}
	if i, ok := e.uploaded[r.Asset]; ok && e.uploadedList[i] == r {
		return
	}
	e.setUploaded(r)
	b, err := json.Marshal(r)
	if err != nil {
		return
	}
	f, err := os.OpenFile(e.uploadedPath(), os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0600)
	if err != nil {
		return // The job itself is still recorded in the history.
	}
	_, _ = f.Write(append(b, '\n'))
	_ = f.Sync()
	_ = f.Close()
}

// recordCompletedJobs adds records for completed jobs from before this file existed.
func (e *Engine) recordCompletedJobs() {
	for _, j := range e.state.Jobs {
		if j.State == "completed" && j.Asset != "" && j.Completed > 0 {
			if _, ok := e.uploaded[j.Asset]; !ok {
				e.recordUploaded(uploadedRecord{Asset: j.Asset, Completed: j.Completed, Quality: j.Quality, Account: j.Account})
			}
		}
	}
}

func (e *Engine) uploadedPage(cursor int) (any, error) {
	if cursor < 0 || cursor > len(e.uploadedList) {
		return nil, errRequest
	}
	end := min(cursor+UploadedPage, len(e.uploadedList))
	items := make([]map[string]any, 0, end-cursor)
	for _, r := range e.uploadedList[cursor:end] {
		items = append(items, map[string]any{"a": r.Asset, "c": r.Completed, "q": r.Quality, "s": "completed"})
	}
	next := -1
	if end < len(e.uploadedList) {
		next = end
	}
	return map[string]any{"items": items, "next": next}, nil
}

// backlog is how much is queued but not uploaded yet: originals copied into the
// queue folder that still take space on the device. Imports wait while it is large.
func (e *Engine) backlog() map[string]any {
	items, bytes := 0, int64(0)
	for _, j := range e.state.Jobs {
		switch j.State {
		case "pending", "preparing", "uploading", "committing":
			items++
			bytes += max(j.Total-j.Uploaded, 0)
		}
	}
	return map[string]any{"items": items, "bytes": bytes}
}
