package service

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"hash"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"
)

func validID(s string) bool {
	if len(s) != 32 {
		return false
	}
	_, e := hex.DecodeString(s)
	return e == nil
}

// validAsset accepts a PhotoKit local identifier ("UUID/L0/001"). Empty means unknown.
func validAsset(s string) bool {
	if len(s) > 255 {
		return false
	}
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			return false
		}
	}
	return true
}
func safeName(s string) bool {
	return len(s) > 0 && len(s) < 240 && s != "." && s != ".." && filepath.Base(s) == s && !strings.ContainsAny(s, "/\\\x00\n\r")
}
func (e *Engine) begin(r Request, owner string) (any, error) {
	if unfinishedJobs(e.state.Jobs) >= MaxJobs {
		return nil, errQueueFull
	}
	if len(r.Resources) < 1 || len(r.Resources) > 2 {
		return nil, errRequest
	}
	if !validQuality(r.Quality) || r.Account == "" || !validAsset(r.Asset) {
		return nil, errRequest
	}
	seen := map[string]bool{}
	var total int64
	for _, f := range r.Resources {
		if !safeName(f.Name) || seen[strings.ToLower(f.Name)] || f.Size <= 0 || f.Size > 100<<30 {
			return nil, errRequest
		}
		seen[strings.ToLower(f.Name)] = true
		total += f.Size
	}
	idb := make([]byte, 16)
	if _, err := rand.Read(idb); err != nil {
		return nil, err
	}
	id := hex.EncodeToString(idb)
	if err := os.Mkdir(e.jobDir(id), 0700); err != nil {
		return nil, err
	}
	j := &Job{ID: id, Account: r.Account, Quality: r.Quality, Resources: r.Resources, State: "importing", Created: time.Now().Unix(), Timestamp: r.Timestamp, Total: total, Owner: owner, Asset: r.Asset, Reupload: r.Reupload}
	if c := e.state.AlbumConfigs[r.Account]; c != nil && c.Enabled {
		j.AlbumTargets = []string{c.TargetID}
	}
	for _, f := range r.Resources {
		file, err := os.OpenFile(filepath.Join(e.jobDir(id), f.Name), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if err != nil {
			_ = os.RemoveAll(e.jobDir(id))
			return nil, err
		}
		file.Close()
	}
	e.importHashes[id] = make([]hash.Hash, len(r.Resources))
	for i := range r.Resources {
		e.importHashes[id][i] = sha256.New()
	}
	e.state.Jobs = append(e.state.Jobs, j)
	e.jobsByID[id] = j
	if err := e.save(); err != nil {
		return nil, err
	}
	return map[string]any{"id": id}, nil
}
func (e *Engine) appendChunk(j *Job, r Request) error {
	if j.State != "importing" || r.Index < 0 || r.Index >= len(j.Resources) || len(r.Data) == 0 || len(r.Data) > MaxChunk {
		return errRequest
	}
	f, err := os.OpenFile(filepath.Join(e.jobDir(j.ID), j.Resources[r.Index].Name), os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return err
	}
	if st.Size() != r.Offset || r.Offset+int64(len(r.Data)) > j.Resources[r.Index].Size {
		return errRequest
	}
	n, err := f.WriteAt(r.Data, r.Offset)
	if n > 0 {
		e.importHashes[j.ID][r.Index].Write(r.Data[:n])
	}
	if err == nil && n != len(r.Data) {
		err = io.ErrShortWrite
	}
	return err // Durability is required at seal, not each IPC chunk.
}
func (e *Engine) seal(j *Job) (any, error) {
	if j.State != "importing" {
		return nil, errRequest
	}
	h := sha256.New()
	fmt.Fprintf(h, "%s\x00%s\x00", j.Account, j.Quality)
	for index, res := range j.Resources {
		f, err := os.OpenFile(filepath.Join(e.jobDir(j.ID), res.Name), os.O_RDWR, 0600)
		if err != nil {
			return nil, err
		}
		st, err := f.Stat()
		if err != nil || st.Size() != res.Size {
			f.Close()
			return nil, errRequest
		}
		fmt.Fprintf(h, "%d\x00", res.Size)
		h.Write(e.importHashes[j.ID][index].Sum(nil))
		err = f.Sync()
		f.Close()
		if err != nil {
			return nil, err
		}
		if j.Timestamp > 0 {
			t := time.Unix(j.Timestamp, 0)
			if err = os.Chtimes(filepath.Join(e.jobDir(j.ID), res.Name), t, t); err != nil {
				return nil, err
			}
		}
	}
	fingerprint := hex.EncodeToString(h.Sum(nil))
	delete(e.importHashes, j.ID)
	var exhausted *Job
	for _, old := range e.state.Jobs {
		// Older builds could mark original completed from a saver hash match.
		// Do not reuse that unverified completion for a new original request.
		if j.Quality == "original" && old.State == "completed" && old.OriginalPolicy == 0 {
			continue
		}
		// A requested re-upload replaces a completed upload Google Photos no longer has.
		// Queued or uploading copies of the same media still absorb it.
		if j.Reupload && old.State == "completed" {
			continue
		}
		if old.ID != j.ID && old.Fingerprint == fingerprint && old.State == "failed" && old.Error == "upload_failed_check_account_and_network" {
			// A failed job is not proof of an upload: importing the same media again is
			// a retry (issue #73). Prefer a live or completed match; otherwise the
			// exhausted job is revived below. Uncertain commits and remote-component
			// conflicts are not handled here: they stay failed and pin the new import,
			// so an automatic backup request never resends them (Retry in Pixel does).
			if exhausted == nil {
				exhausted = old
			}
			continue
		}
		if old.ID != j.ID && old.Fingerprint == fingerprint && old.State != "cancelled" {
			// The same media is already queued or uploaded: keep this import's library
			// link on that job, or the asset would look not backed up.
			if old.Asset == "" && j.Asset != "" {
				old.Asset = j.Asset
				if old.State == "completed" && old.Completed > 0 {
					e.recordUploaded(uploadedRecord{Asset: j.Asset, Completed: old.Completed, Quality: old.Quality, Account: old.Account})
				}
			}
			for _, target := range j.AlbumTargets {
				old.AlbumTargets = appendUnique(old.AlbumTargets, target)
			}
			// This import's files (another name or date) count as that job's.
			if old.State == "completed" {
				e.recordUploadedFiles(jobFileKeys(j))
			} else {
				addAliases(old, j)
			}
			e.enqueueAlbum(old)
			j.State = "cancelled"
			if err := e.save(); err != nil {
				return nil, err
			}
			_ = os.RemoveAll(e.jobDir(j.ID))
			return map[string]any{"id": old.ID, "duplicate": true}, nil
		}
	}
	if exhausted != nil {
		if e.stagedFilesIntact(exhausted) {
			// Reusing the failed job keeps its staged files and the RAW+JPEG parts it
			// already committed, so the retry does not upload those again (issue #74).
			exhausted.resetRetry()
			exhausted.Error = ""
			if exhausted.Asset == "" && j.Asset != "" {
				exhausted.Asset = j.Asset
			}
			// The retry goes to the album chosen for this import too.
			for _, target := range j.AlbumTargets {
				exhausted.AlbumTargets = appendUnique(exhausted.AlbumTargets, target)
			}
			addAliases(exhausted, j)
			j.State = "cancelled"
			if err := e.save(); err != nil {
				return nil, err
			}
			_ = os.RemoveAll(e.jobDir(j.ID))
			return map[string]any{"id": exhausted.ID, "duplicate": true}, nil
		}
		// Its files are gone: this import replaces it and keeps the committed parts.
		exhausted.State = "cancelled"
		exhausted.Error = "superseded"
		_ = os.RemoveAll(e.jobDir(exhausted.ID))
		for name, key := range exhausted.Parts {
			for _, r := range j.Resources {
				if r.Name == name {
					if j.Parts == nil {
						j.Parts = map[string]string{}
					}
					j.Parts[name] = key
				}
			}
		}
	}
	j.Fingerprint = fingerprint
	if j.Asset == "" {
		// Keep the library link of an earlier, cancelled attempt of the same media.
		for _, old := range e.state.Jobs {
			if old.ID != j.ID && old.Fingerprint == fingerprint && old.Asset != "" {
				j.Asset = old.Asset
				break
			}
		}
	}
	j.State = "pending"
	if err := e.save(); err != nil {
		return nil, err
	}
	return map[string]any{"id": j.ID}, nil
}

// stagedFilesIntact reports whether every resource of a job is still in the queue
// folder at its full size, so the job can be uploaded again without a new import.
func (e *Engine) stagedFilesIntact(j *Job) bool {
	for _, r := range j.Resources {
		st, err := os.Stat(filepath.Join(e.jobDir(j.ID), r.Name))
		if err != nil || !st.Mode().IsRegular() || st.Size() != r.Size {
			return false
		}
	}
	return len(j.Resources) > 0
}
