package service

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"syscall"
	"time"
)

// AssetPage is the number of jobs per "assets" page; it keeps replies under MaxMessage.
const AssetPage = 200

// remoteHashLookup is replaceable in tests; it must not hold the engine lock.
var remoteHashLookup = remoteHashExists

// Native code supplies identity from the kernel audit trailer, never JSON.
func roleAllowed(role, op string) bool {
	switch op {
	case "conditions":
		return role == "daemon"
	case "album_catalog", "album_status", "upload_summary", "job", "ping", "list", "accounts", "options", "retry", "cancel", "clear_completed", "clear_failed", "clear_all", "retry_failed", "assets", "uploaded", "backlog", "file_states", "queue_stats", "recent", "problems", "remote_hash", "integrity", "live_pair", "remote_list", "remote_expand", "remote_read", "remote_fetch", "remote_check", "remote_progress", "remote_cancel":
		return role == "photos" || role == "googlephotos" || role == "settings"
	case "album_batch", "begin", "append", "seal":
		return role == "photos" || role == "googlephotos"
	case "account_native", "native_bearer", "native_bearer_clear":
		return role == "googlephotos"
	case "integrity_fix", "album_retarget", "album_configure", "album_retry", "album_resolve", "configure", "account_add", "account_remove", "account_select":
		return role == "settings" || role == "googlephotos"
	default:
		return false
	}
}

func (e *Engine) HandleJSON(b []byte, role string) []byte {
	if len(b) > MaxMessage {
		return response(nil, errRequest)
	}
	var r Request
	if json.Unmarshal(b, &r) != nil || !roleAllowed(role, r.Op) {
		return response(nil, errors.New("unauthorized or invalid request"))
	}
	if r.Op == "remote_hash" {
		// A network lookup; it must not hold the lock that uploads report progress under.
		return response(e.remoteHash(r))
	}
	if r.Op == "live_pair" {
		// Reads two files outside the queue; it must not hold the engine lock.
		return response(e.livePair(r))
	}
	if remoteOp(r.Op) {
		// Network downloads take minutes; they never hold the engine lock.
		return response(e.handleRemote(r))
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.stopped {
		return response(nil, errors.New("engine stopped"))
	}
	if e.fault {
		return response(nil, errStorage)
	}
	data, err := e.handle(r, role)
	return response(data, err)
}

// errorKind is the reason sent with a failed reply: a fixed word, never a path,
// account or file name, so the app can say what went wrong (for example no space).
func errorKind(err error) string {
	if kind := remoteErrorKind(err); kind != "" {
		return kind
	}
	switch {
	case errors.Is(err, syscall.ENOSPC):
		return "no_space"
	case errors.Is(err, errQueueFull):
		return "queue_full"
	case errors.Is(err, errRequest):
		return "invalid_request"
	case errors.Is(err, errStorage):
		return "storage_error"
	case errors.Is(err, os.ErrPermission):
		return "permission"
	default:
		return "operation_failed"
	}
}
func response(data any, err error) []byte {
	var v any
	if err != nil {
		v = map[string]any{"ok": false, "error": errorKind(err)}
	} else {
		v = map[string]any{"ok": true, "data": data}
	}
	b, _ := json.Marshal(v)
	if len(b) > MaxMessage {
		return []byte(`{"ok":false,"error":"response_too_large"}`)
	}
	return b
}
func (e *Engine) handle(r Request, role string) (any, error) {
	switch r.Op {
	case "album_catalog":
		if !accountExists(r.Account) {
			return nil, errRequest
		}
		return e.catalogView(r.Account, r.Cursor, r.Confirm)
	case "album_batch":
		if !accountExists(r.Account) {
			return nil, errRequest
		}
		return nil, e.albumBatch(r.Account, r.ID, r.Confirm)
	case "album_status", "album_configure", "album_retry", "album_resolve", "album_retarget":
		if !accountExists(r.Account) {
			return nil, errRequest
		}
		switch r.Op {
		case "album_status":
			return e.albumView(r.Account), nil
		case "album_configure":
			if r.Album == nil {
				return nil, errRequest
			}
			return nil, e.configureAlbum(r.Account, *r.Album)
		case "album_retry":
			return nil, e.retryAlbum(r.Account, r.Confirm)
		case "album_resolve":
			if r.Album == nil {
				return nil, errRequest
			}
			return nil, e.resolveAlbum(r.Account, r.ID, r.Album.AlbumKey)
		case "album_retarget":
			if r.Album == nil {
				return nil, errRequest
			}
			return nil, e.repairAlbum(r.Account, r.ID, r.Album.AlbumKey)
		}
	case "integrity":
		return e.integrity(), nil
	case "integrity_fix":
		return e.fixIntegrity(r.ID)
	case "ping":
		return map[string]any{"version": 1}, nil
	case "options":
		return e.state.Options, nil
	case "upload_summary":
		return e.uploadSummary(), nil
	case "conditions":
		e.online = r.Online
		e.wifi = r.WiFi
		e.charging = r.Charging
		if (e.state.Options.WiFiOnly && !e.wifi) || (e.state.Options.ChargingOnly && !e.charging) {
			// The user's Wi-Fi / charging rules apply at once (no cellular data).
			if e.albumCancel != nil {
				e.albumCancel()
			}
			for _, c := range e.active {
				c()
			}
		}
		e.scheduleOfflineStop()
		return nil, nil
	case "configure":
		if r.Options == nil || !r.Options.valid() {
			return nil, errRequest
		}
		changed := e.state.Options != *r.Options
		e.state.Options = *r.Options
		if r.Options.Paused || (r.Options.WiFiOnly && !e.wifi) || (r.Options.ChargingOnly && !e.charging) {
			if e.albumCancel != nil {
				e.albumCancel()
			}
			for _, c := range e.active {
				c()
			}
		}
		if !changed {
			return nil, nil
		}
		return nil, e.save()
	case "list":
		start := r.Cursor
		if start < 0 || start > len(e.state.Jobs) {
			return nil, errRequest
		}
		end := min(start+25, len(e.state.Jobs))
		next := -1
		if end < len(e.state.Jobs) {
			next = end
		}
		return map[string]any{"jobs": e.state.Jobs[start:end], "next": next, "online": e.online, "wifi": e.wifi, "charging": e.charging}, nil
	case "assets":
		return e.assetPage(r.Cursor)
	case "uploaded":
		return e.uploadedPage(r.Cursor)
	case "backlog":
		return e.backlog(), nil
	case "file_states":
		if !accountExists(r.Account) {
			return nil, errRequest
		}
		return e.fileStates(r.Account, r.Files)
	case "queue_stats":
		return e.queueStats(time.Now()), nil
	case "recent":
		return e.recentPage(r.Cursor)
	case "problems":
		return e.problemsPage(r.Cursor)
	case "accounts", "account_native", "native_bearer", "native_bearer_clear", "account_add", "account_remove", "account_select":
		return e.accounts(r)
	case "begin":
		if !accountExists(r.Account) {
			return nil, errRequest
		}
		return e.begin(r, role)
	case "clear_completed":
		return nil, e.removeJobs(func(j *Job) bool { return j.State == "completed" || j.State == "cancelled" })
	case "clear_failed":
		return nil, e.removeJobs(func(j *Job) bool { return j.State == "failed" })
	case "clear_all":
		// Running uploads stop; a runner that is still stopping finds no job afterwards
		// and leaves the state alone (execute returns when its job is gone).
		for _, c := range e.active {
			c()
		}
		return nil, e.removeJobs(func(*Job) bool { return true })
	case "retry_failed":
		changed := false
		for _, j := range e.state.Jobs {
			if j.State == "failed" {
				j.resetRetry()
				changed = true
			}
		}
		if !changed {
			return nil, nil
		}
		return nil, e.save()
	}
	if !validID(r.ID) {
		return nil, errRequest
	}
	j := e.find(r.ID)
	if j == nil {
		return nil, errRequest
	}
	if (r.Op == "append" || r.Op == "seal") && j.Owner != role {
		return nil, errRequest
	}
	switch r.Op {
	case "job":
		return j, nil
	case "append":
		return nil, e.appendChunk(j, r)
	case "seal":
		return e.seal(j)
	case "cancel":
		if j.State == "completed" || j.State == "cancelled" {
			return nil, errRequest
		}
		j.CancelRequested = true
		if c := e.active[j.ID]; c != nil {
			c()
		} else {
			j.State = "cancelled"
			delete(e.importHashes, j.ID)
		}
		err := e.save()
		if err == nil && j.State == "cancelled" {
			_ = os.RemoveAll(e.jobDir(j.ID))
		}
		return nil, err
	case "retry":
		if j.State != "failed" {
			return nil, errRequest
		}
		j.resetRetry()
		return nil, e.save()
	}
	return nil, errRequest
}

// assetPage lists jobs compactly so the host can match upload history with its
// photo library: a = PhotoKit identifier (may be empty for older jobs), n = first
// file name, t = capture time, s = state, c = completion time, q = quality.
func (e *Engine) assetPage(cursor int) (any, error) {
	if cursor < 0 || cursor > len(e.state.Jobs) {
		return nil, errRequest
	}
	end := min(cursor+AssetPage, len(e.state.Jobs))
	items := make([]map[string]any, 0, end-cursor)
	for _, j := range e.state.Jobs[cursor:end] {
		name := ""
		if len(j.Resources) > 0 {
			name = j.Resources[0].Name
		}
		items = append(items, map[string]any{"id": j.ID, "a": j.Asset, "n": name, "t": j.Timestamp, "s": j.State, "c": j.Completed, "q": j.Quality})
	}
	next := -1
	if end < len(e.state.Jobs) {
		next = end
	}
	return map[string]any{"items": items, "next": next}, nil
}

// remoteHash checks one SHA-1 against the selected (or given) account's library.
// With r.Files (one file: the one that has this SHA-1, as name, size and date), a file
// found counts as uploaded in file_states from then on (Check with Google for Files).
func (e *Engine) remoteHash(r Request) (any, error) {
	sum, err := hex.DecodeString(r.Hash)
	if err != nil || len(sum) != 20 || len(r.Files) > 1 {
		return nil, errRequest
	}
	if len(r.Files) == 1 && (r.Files[0].Name == "" || len(r.Files[0].Name) > 1024 || r.Files[0].Size <= 0) {
		return nil, errRequest
	}
	account := r.Account
	if account == "" {
		e.mu.Lock()
		stopped := e.stopped
		e.mu.Unlock()
		if stopped {
			return nil, errors.New("engine stopped")
		}
		account = selectedAccount()
	}
	if account == "" || !accountExists(account) {
		return nil, errRequest
	}
	return e.hashLookup(account, sum, r.Files)
}

// hashLookup asks Google whether account's library has an item with this SHA-1, and
// records files (validated by remoteHash) as uploaded when it does. It must not hold the
// engine lock during the lookup.
func (e *Engine) hashLookup(account string, sum []byte, files []FileRef) (any, error) {
	found, err := remoteHashLookup(account, sum)
	if err != nil {
		return nil, err
	}
	if found && len(files) > 0 {
		keys := make([]fileKey, 0, len(files))
		for _, f := range files {
			keys = append(keys, makeFileKey(account, f.Name, f.Size, f.Time))
		}
		e.mu.Lock()
		e.recordUploadedFiles(keys)
		e.mu.Unlock()
	}
	return map[string]any{"found": found}, nil
}

// removeJobs drops the matching jobs from the queue, the ID index and the import
// hashes, saves the state, and only then deletes their staged files, so a failed
// write leaves the media in place. The upload history (uploaded.go) is kept.
func (e *Engine) removeJobs(match func(*Job) bool) error {
	next := e.state.Jobs[:0]
	var removed []string
	for _, j := range e.state.Jobs {
		if match(j) {
			removed = append(removed, j.ID)
		} else {
			next = append(next, j)
		}
	}
	if len(removed) == 0 {
		return nil
	}
	clear(e.state.Jobs[len(next):]) // Release removed jobs held by the backing array.
	e.state.Jobs = next
	for _, id := range removed {
		delete(e.jobsByID, id)
		delete(e.importHashes, id)
	}
	if err := e.save(); err != nil {
		return err
	}
	for _, id := range removed {
		_ = os.RemoveAll(e.jobDir(id))
	}
	return nil
}
