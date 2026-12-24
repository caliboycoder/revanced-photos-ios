package service

import (
	"bufio"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/tqmane/gunshot/internal/remote"
)

// File states: which files, by name, size and date, an account already has uploaded or
// queued. The app checks the files of a server folder or a drive before downloading
// them, so a batch that stopped can continue without uploading anything twice. Uploaded
// files stay recorded after the upload history is cleared, like uploaded.jsonl.

// FileRef is one file the app asks about: its name, size in bytes and the date it would
// be queued with (the Unix time of the job's Timestamp).
type FileRef struct {
	Name string `json:"n"`
	Size int64  `json:"s"`
	Time int64  `json:"t"`
}

// FileStatesMax is the most files per "file_states" request.
const FileStatesMax = 500

// maxAliases bounds the other names a job records for media it absorbed (seal).
const maxAliases = 16

type fileKey [16]byte

// makeFileKey identifies a file of an account: the name without letter case, its size
// and its date.
func makeFileKey(account, name string, size, timestamp int64) fileKey {
	h := sha256.New()
	fmt.Fprintf(h, "file1\x00%s\x00%s\x00%d\x00%d", account, strings.ToLower(name), size, timestamp)
	var k fileKey
	copy(k[:], h.Sum(nil))
	return k
}

// jobFileKeys are the keys of a job's files, and of imports of the same media under
// another name or date that the job absorbed.
func jobFileKeys(j *Job) []fileKey {
	keys := make([]fileKey, 0, len(j.Resources)+len(j.Aliases))
	for _, r := range j.Resources {
		keys = append(keys, makeFileKey(j.Account, r.Name, r.Size, j.Timestamp))
	}
	for _, a := range j.Aliases {
		var k fileKey
		if b, err := hex.DecodeString(a); err == nil && len(b) == len(k) {
			copy(k[:], b)
			keys = append(keys, k)
		}
	}
	return keys
}

// addAliases records on target the files of an import it absorbed.
func addAliases(target, absorbed *Job) {
	own := map[fileKey]bool{}
	for _, k := range jobFileKeys(target) {
		own[k] = true
	}
	for _, k := range jobFileKeys(absorbed) {
		if own[k] || len(target.Aliases) >= maxAliases {
			continue
		}
		own[k] = true
		target.Aliases = append(target.Aliases, hex.EncodeToString(k[:]))
	}
}

func (e *Engine) uploadedFilesPath() string { return filepath.Join(e.root, "uploaded-files.txt") }

// loadUploadedFiles reads the append-only key file (one hex key per line); unreadable
// lines are skipped.
func (e *Engine) loadUploadedFiles() {
	e.uploadedFiles = map[fileKey]struct{}{}
	f, err := os.Open(e.uploadedFilesPath())
	if err != nil {
		return
	}
	defer f.Close()
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 256), 256)
	for scanner.Scan() {
		var k fileKey
		if b, err := hex.DecodeString(strings.TrimSpace(scanner.Text())); err == nil && len(b) == len(k) {
			copy(k[:], b)
			e.uploadedFiles[k] = struct{}{}
		}
	}
}

// recordUploadedFiles runs with e.mu held: the keys are uploaded. New ones are appended
// to the key file in one write.
func (e *Engine) recordUploadedFiles(keys []fileKey) {
	if e.uploadedFiles == nil {
		e.uploadedFiles = map[fileKey]struct{}{}
	}
	var b []byte
	for _, k := range keys {
		if _, ok := e.uploadedFiles[k]; ok {
			continue
		}
		e.uploadedFiles[k] = struct{}{}
		b = append(b, hex.EncodeToString(k[:])...)
		b = append(b, '\n')
	}
	if len(b) == 0 {
		return
	}
	f, err := os.OpenFile(e.uploadedFilesPath(), os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0600)
	if err != nil {
		return // Known until the app closes; the history still has the job.
	}
	_, _ = f.Write(b)
	_ = f.Sync()
	_ = f.Close()
}

// recordCompletedFiles adds the files of completed jobs from before the key file existed.
func (e *Engine) recordCompletedFiles() {
	var keys []fileKey
	for _, j := range e.state.Jobs {
		if j.State == "completed" {
			keys = append(keys, jobFileKeys(j)...)
		}
	}
	e.recordUploadedFiles(keys)
}

var fileStateRank = map[string]int{"": 0, "failed": 1, "queued": 2, "uploaded": 3}

// fileStates answers, for each file, "uploaded", "queued" (waiting or uploading),
// "failed" (in Problems), or "" (not known to Pixel).
func (e *Engine) fileStates(account string, files []FileRef) (any, error) {
	if account == "" || len(files) == 0 || len(files) > FileStatesMax {
		return nil, errRequest
	}
	live := map[fileKey]string{}
	for _, j := range e.state.Jobs {
		if j.Account != account {
			continue
		}
		state := ""
		switch j.State {
		case "pending", "preparing", "uploading", "committing":
			state = "queued"
		case "failed":
			state = "failed"
		default:
			continue // Completed jobs are in e.uploadedFiles (recorded in memory even if the write fails).
		}
		for _, k := range jobFileKeys(j) {
			if fileStateRank[state] > fileStateRank[live[k]] {
				live[k] = state
			}
		}
	}
	states := make([]string, len(files))
	for i, f := range files {
		if f.Name == "" || len(f.Name) > 1024 || f.Size <= 0 {
			continue
		}
		// A server file is queued under its cleaned name (remote.CleanName).
		names := []string{f.Name}
		if clean := remote.CleanName(f.Name); clean != f.Name {
			names = append(names, clean)
		}
		for _, name := range names {
			k := makeFileKey(account, name, f.Size, f.Time)
			state := live[k]
			if _, ok := e.uploadedFiles[k]; ok {
				state = "uploaded"
			}
			if fileStateRank[state] > fileStateRank[states[i]] {
				states[i] = state
			}
		}
	}
	return map[string]any{"states": states}, nil
}
