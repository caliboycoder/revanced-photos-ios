package service

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"time"
)

type committedPartsKey struct{}

// committedParts returns the resources of a job that an earlier attempt already
// committed, by file name. Runners skip them so a retry never uploads them again.
func committedParts(ctx context.Context) map[string]string {
	parts, _ := ctx.Value(committedPartsKey{}).(map[string]string)
	return parts
}
func (j *Job) resetRetry() {
	j.State = "pending"
	j.Attempts = 0
	j.Next = 0
	j.CancelRequested = false
}

func (e *Engine) Tick() {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.stopped || e.fault || e.state.Options.Paused || !e.online || (e.state.Options.WiFiOnly && !e.wifi) || (e.state.Options.ChargingOnly && !e.charging) {
		return
	}
	now := time.Now().Unix()
	defer e.tickAlbums()
	for _, j := range e.state.Jobs {
		if len(e.active) >= e.state.Options.Concurrent {
			return
		}
		if j.State != "pending" || j.Next > now {
			continue
		}
		// Missing/expired host authorization waits without consuming retry budget.
		if e.nativeAuthorization(j.Account) == "waiting" {
			continue
		}
		j.State = "preparing"
		if j.Quality == "original" {
			j.OriginalPolicy = 1
		}
		j.Attempts++
		j.Uploaded = 0
		j.Error = ""
		j.StartedMs = time.Now().UnixMilli()
		j.DurationMs = 0
		if e.save() != nil {
			return
		}
		parts := make(map[string]string, len(j.Parts))
		for name, key := range j.Parts {
			parts[name] = key
		}
		ctx, cancel := context.WithCancel(context.WithValue(context.Background(), committedPartsKey{}, parts))
		e.active[j.ID] = cancel
		paths := make([]string, 0, len(j.Resources))
		for _, f := range j.Resources {
			paths = append(paths, filepath.Join(e.jobDir(j.ID), f.Name))
		}
		e.wg.Add(1)
		go e.execute(ctx, *j, paths)
	}
}
func (e *Engine) execute(ctx context.Context, snapshot Job, paths []string) {
	defer e.wg.Done()
	key, err := e.runner(ctx, paths, snapshot.Account, snapshot.Quality, func(p Progress) {
		e.mu.Lock()
		defer e.mu.Unlock()
		j := e.find(snapshot.ID)
		if j == nil {
			return
		}
		old := j.State
		if p.State == "uploading" || p.State == "committing" || p.State == "preparing" {
			j.State = p.State
		}
		j.Uploaded = p.Uploaded
		if p.Total > 0 {
			j.Total = p.Total
		}
		partSaved := false
		if p.Part != "" && p.PartKey != "" && j.Parts[p.Part] == "" {
			for _, r := range j.Resources {
				if r.Name == p.Part {
					if j.Parts == nil {
						j.Parts = map[string]string{}
					}
					j.Parts[p.Part] = p.PartKey
					// Every committed item is added to the album, not just the first.
					j.MediaKeys = appendUnique(j.MediaKeys, p.PartKey)
					partSaved = true
				}
			}
		}
		// Byte progress stays in memory; durable phase transitions and committed
		// parts protect crash recovery.
		if (old != j.State || partSaved) && e.save() != nil {
			if cancel := e.active[j.ID]; cancel != nil {
				cancel()
			}
		}
	})
	e.mu.Lock()
	defer e.mu.Unlock()
	j := e.find(snapshot.ID)
	delete(e.active, snapshot.ID)
	if j == nil {
		return
	}
	switch {
	case err == nil && key != "":
		e.state.CompletionRevision++
		j.State = "completed"
		j.Completed = time.Now().Unix()
		if j.StartedMs > 0 {
			j.DurationMs = max(time.Now().UnixMilli()-j.StartedMs, 1)
		}
		e.recordUploaded(uploadedRecord{Asset: j.Asset, Completed: j.Completed, Quality: j.Quality, Account: j.Account})
		e.recordUploadedFiles(jobFileKeys(j))
		j.MediaKey = key
		j.MediaKeys = appendUnique(j.MediaKeys, key)
		for _, r := range j.Resources { // Parts committed by an earlier attempt.
			if part := j.Parts[r.Name]; part != "" {
				j.MediaKeys = appendUnique(j.MediaKeys, part)
			}
		}
		j.Uploaded = j.Total
		j.Error = ""
		e.enqueueAlbum(j)
	case errors.Is(err, errRemoteComponentExists):
		j.State = "failed"
		j.Error = "remote_live_photo_component_exists"
	case j.State == "committing":
		j.State = "failed"
		j.Error = "commit_outcome_unknown"
	case j.CancelRequested:
		j.State = "cancelled"
		j.Error = ""
	case e.stopped || errors.Is(err, context.Canceled) || !e.online:
		// Lifecycle / network pauses do not consume the failure retry budget. A
		// request that failed while the app was away (its connection was suspended)
		// is a pause too.
		if j.Attempts > 0 {
			j.Attempts--
		}
		if !e.stopped {
			j.Interrupted++
		}
		j.State = "pending"
		j.Error = "paused"
	case e.nativeAuthorization(j.Account) == "waiting":
		if j.Attempts > 0 {
			j.Attempts--
		}
		j.State = "pending"
		j.Error = "waiting_for_native_auth"
		j.Next = 0
	case j.Attempts <= e.state.Options.Retries:
		j.State = "pending"
		j.Error = "upload_failed_retrying"
		j.Next = time.Now().Add(time.Second * time.Duration(1<<min(j.Attempts, 10))).Unix()
	default:
		j.State = "failed"
		j.Error = "upload_failed_check_account_and_network"
	}
	if e.save() == nil && (j.State == "completed" || j.State == "cancelled") {
		_ = os.RemoveAll(e.jobDir(j.ID))
	}
}

// offlineGrace is how long a running upload continues after the app leaves the
// foreground or the network drops. Uploads are a single request, so stopping one
// restarts the file from the beginning; a short app switch should not do that.
var offlineGrace = 20 * time.Second

// scheduleOfflineStop runs with e.mu held after the conditions change.
func (e *Engine) scheduleOfflineStop() {
	if e.online {
		if e.offlineTimer != nil {
			e.offlineTimer.Stop()
			e.offlineTimer = nil
		}
		return
	}
	if e.offlineTimer != nil || len(e.active) == 0 {
		return
	}
	e.offlineTimer = time.AfterFunc(offlineGrace, func() {
		e.mu.Lock()
		defer e.mu.Unlock()
		e.offlineTimer = nil
		if e.online || e.stopped {
			return
		}
		for _, c := range e.active {
			c()
		}
	})
}
