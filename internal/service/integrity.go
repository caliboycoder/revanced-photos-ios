package service

import (
	"app/backend"
	"os"
	"path/filepath"
	"time"
)

// unfinishedState reports whether a job still needs its staged files.
func unfinishedState(state string) bool {
	return state != "completed" && state != "cancelled"
}

// damagedJob reports whether a waiting or failed job can no longer upload because a
// staged file is missing or has the wrong size. Running and importing jobs are left
// alone: their files are being written or read.
func (e *Engine) damagedJob(j *Job) bool {
	if j.State != "pending" && j.State != "failed" {
		return false
	}
	if _, running := e.active[j.ID]; running {
		return false
	}
	return !e.stagedFilesIntact(j)
}

// leftoverEntries lists entries of the queue folder that no unfinished job uses:
// copies a crash or an older build left behind. Names only, never outside media/.
func (e *Engine) leftoverEntries() (names []string, bytes int64) {
	entries, err := os.ReadDir(filepath.Join(e.root, "media"))
	if err != nil {
		return nil, 0
	}
	for _, entry := range entries {
		name := entry.Name()
		if j := e.jobsByID[name]; j != nil && unfinishedState(j.State) {
			continue
		}
		names = append(names, name)
		_ = filepath.WalkDir(filepath.Join(e.root, "media", name), func(_ string, d os.DirEntry, err error) error {
			if err == nil && d.Type().IsRegular() {
				if info, err := d.Info(); err == nil {
					bytes += info.Size()
				}
			}
			return nil
		})
	}
	return names, bytes
}

// integrity summarizes the queue's own files for the Integrity report. It runs with
// e.mu held and reads only the queue folder.
func (e *Engine) integrity() map[string]any {
	unfinished, damaged := 0, 0
	for _, j := range e.state.Jobs {
		if unfinishedState(j.State) {
			unfinished++
		}
		if e.damagedJob(j) {
			damaged++
		}
	}
	leftover, bytes := e.leftoverEntries()
	return map[string]any{
		"unfinished":    unfinished,
		"damaged":       damaged,
		"leftover":      len(leftover),
		"leftoverBytes": bytes,
		"remembered":    len(e.uploadedList),
	}
}

// fixIntegrity removes what the report found: "damaged" cancels waiting or failed
// jobs whose files are gone (they can never upload); "leftover" deletes queue folder
// entries no unfinished job uses. Returns how many were fixed.
func (e *Engine) fixIntegrity(kind string) (any, error) {
	fixed := 0
	switch kind {
	case "damaged":
		for _, j := range e.state.Jobs {
			if e.damagedJob(j) {
				j.State = "cancelled"
				j.Error = "files_missing"
				j.Next = 0
				fixed++
			}
		}
		if fixed == 0 {
			return map[string]any{"fixed": 0}, nil
		}
		if err := e.save(); err != nil {
			return nil, err
		}
		for _, j := range e.state.Jobs {
			if j.Error == "files_missing" && j.State == "cancelled" {
				_ = os.RemoveAll(e.jobDir(j.ID))
			}
		}
	case "leftover":
		names, _ := e.leftoverEntries()
		media := filepath.Join(e.root, "media")
		for _, name := range names {
			path := filepath.Join(media, name)
			if filepath.Dir(path) != media || name == "." || name == ".." {
				continue // Never leave the queue folder.
			}
			if os.RemoveAll(path) == nil {
				fixed++
			}
		}
	default:
		return nil, errRequest
	}
	return map[string]any{"fixed": fixed}, nil
}

// livePairCheck is replaceable in tests.
var livePairCheck = func(photo, video string) bool {
	items, warnings := backend.ClassifyUploadWork([]string{photo, video}, backend.LivePhotoClassificationOptions{Enabled: true, SkipIncomplete: true}, nil)
	return len(warnings) == 0 && len(items) == 1 && items[0].Kind == backend.UploadWorkLivePhoto
}

// livePair reports whether two files from Files form one Live Photo by the same rule
// the upload uses: matching Apple content identifiers and a Live Photo video track.
// It reads the given paths, so only the embedded core (inside the app that chose the
// files) answers; the jailbreak daemon, which serves other processes, refuses.
func (e *Engine) livePair(r Request) (any, error) {
	if e.nativeRelay != nil || len(r.Paths) != 2 {
		return nil, errRequest
	}
	for _, p := range r.Paths {
		if !filepath.IsAbs(p) || len(p) > 4096 {
			return nil, errRequest
		}
		info, err := os.Stat(p)
		if err != nil || !info.Mode().IsRegular() {
			return map[string]any{"live": false}, nil
		}
	}
	done := make(chan bool, 1)
	go func() { done <- livePairCheck(r.Paths[0], r.Paths[1]) }()
	select {
	case live := <-done:
		return map[string]any{"live": live}, nil
	case <-time.After(30 * time.Second):
		// A stuck read (an unplugged drive) must not hold the import; upload separately.
		return map[string]any{"live": false}, nil
	}
}
