package service

import (
	"context"
	"errors"

	"github.com/tqmane/gunshot/internal/remote"
)

const MaxMessage = 60000
const MaxChunk = 32768

// MaxConcurrent caps parallel uploads; each one is a separate HTTPS upload of one item.
const MaxConcurrent = 8
const MaxJobs = 10000 // Unfinished jobs only; completed/cancelled history preserves deduplication.

type Resource struct {
	Name string `json:"name"`
	Size int64  `json:"size"`
}
type Options struct {
	Quality      string `json:"quality"`
	Concurrent   int    `json:"concurrent"`
	Retries      int    `json:"retries"`
	WiFiOnly     bool   `json:"wifiOnly"`
	ChargingOnly bool   `json:"chargingOnly"`
	Paused       bool   `json:"paused"`
}

func defaults() Options {
	return Options{Quality: "original", Concurrent: 1, Retries: 3, WiFiOnly: true}
}
func (o Options) valid() bool {
	return validQuality(o.Quality) && o.Concurrent >= 1 && o.Concurrent <= MaxConcurrent && o.Retries >= 0 && o.Retries <= 10
}
func validQuality(q string) bool { return q == "original" || q == "saver" || q == "quota" }

type Job struct {
	MediaKeys       []string   `json:"mediaKeys,omitempty"`
	AlbumTargets    []string   `json:"albumTargets,omitempty"`
	OriginalPolicy  int        `json:"originalPolicy,omitempty"` // 1: original bytes sent without legacy remote-hash shortcut.
	ID              string     `json:"id"`
	Account         string     `json:"account"`
	Quality         string     `json:"quality"`
	State           string     `json:"state"`
	Resources       []Resource `json:"resources"`
	Created         int64      `json:"created"`
	Timestamp       int64      `json:"timestamp"`
	Fingerprint     string     `json:"fingerprint,omitempty"`
	Attempts        int        `json:"attempts"`
	Next            int64      `json:"next,omitempty"`
	Uploaded        int64      `json:"uploaded"`
	Total           int64      `json:"total"`
	Error           string     `json:"error,omitempty"`
	MediaKey        string     `json:"mediaKey,omitempty"`
	CancelRequested bool       `json:"cancelRequested,omitempty"`
	Owner           string     `json:"owner"`
	// Asset is the PhotoKit local identifier the job was exported from, when known.
	// It links upload history to the photo library (not-backed-up list, free up space).
	Asset string `json:"asset,omitempty"`
	// Completed is the Unix time the upload was committed.
	Completed int64 `json:"completed,omitempty"`
	// Parts maps a resource name to the media key it was committed as, for jobs that
	// upload their resources as separate items (RAW+JPEG). A retry skips them.
	Parts map[string]string `json:"parts,omitempty"`
	// StartedMs is when the current attempt started (Unix ms); DurationMs is how long
	// the successful attempt took. Interrupted counts attempts stopped by the app
	// leaving the foreground or the network going away (each restarts the file).
	StartedMs   int64 `json:"startedMs,omitempty"`
	DurationMs  int64 `json:"durationMs,omitempty"`
	Interrupted int   `json:"interrupted,omitempty"`
	// Reupload: imported to replace an upload Google Photos no longer has.
	Reupload bool `json:"reupload,omitempty"`
	// Aliases are file keys (files.go, hex) of imports of the same media under another
	// name or date that this job absorbed; they share its state in "file_states".
	Aliases []string `json:"aliases,omitempty"`
}
type State struct {
	AlbumConfigs       map[string]*AlbumConfig `json:"albumConfigs,omitempty"`
	AlbumTargets       map[string]*AlbumTarget `json:"albumTargets,omitempty"`
	AlbumTasks         []*AlbumTask            `json:"albumTasks,omitempty"`
	CompletionRevision uint64                  `json:"completionRevision,omitempty"`
	Version            int                     `json:"version"`
	Options            Options                 `json:"options"`
	Jobs               []*Job                  `json:"jobs"`
}
type Request struct {
	Album     *AlbumSettings `json:"album,omitempty"`
	Confirm   bool           `json:"confirm,omitempty"`
	NativeID  string         `json:"nativeID,omitempty"`
	Op        string         `json:"op"`
	ID        string         `json:"id,omitempty"`
	Account   string         `json:"account,omitempty"`
	Secret    string         `json:"secret,omitempty"`
	Quality   string         `json:"quality,omitempty"`
	Resources []Resource     `json:"resources,omitempty"`
	Index     int            `json:"index,omitempty"`
	Offset    int64          `json:"offset,omitempty"`
	Data      []byte         `json:"data,omitempty"`
	Timestamp int64          `json:"timestamp,omitempty"`
	Options   *Options       `json:"options,omitempty"`
	Cursor    int            `json:"cursor,omitempty"`
	Online    bool           `json:"online,omitempty"`
	Asset     string         `json:"asset,omitempty"`
	Hash      string         `json:"hash,omitempty"`
	WiFi      bool           `json:"wifi,omitempty"`
	Charging  bool           `json:"charging,omitempty"`
	// Paths are two files for "live_pair" (embedded core only).
	Paths []string `json:"paths,omitempty"`
	// Reupload: a new import of media Pixel already uploaded, for an item Google
	// Photos no longer has. Completed duplicates do not absorb it.
	Reupload bool `json:"reupload,omitempty"`
	// remote_* requests: a server or a link, a path on the server, the local folder to
	// download into, and the most bytes the app has room for (0: no limit).
	Remote *remote.Server `json:"remote,omitempty"`
	URL    string         `json:"url,omitempty"`
	Path   string         `json:"path,omitempty"`
	Dest   string         `json:"dest,omitempty"`
	Max    int64          `json:"max,omitempty"`
	// Ref is one item of a shared album link (from remote_expand) for remote_fetch.
	Ref string `json:"ref,omitempty"`
	// Length is the most bytes remote_read returns (from Offset).
	Length int `json:"length,omitempty"`
	// Files are the files "file_states" asks about (files.go).
	Files []FileRef `json:"files,omitempty"`
}
type Progress struct {
	State           string
	Uploaded, Total int64
	// Part and PartKey report one committed resource of a multi-item job.
	Part, PartKey string
}
type Runner func(context.Context, []string, string, string, func(Progress)) (string, error)

var errRequest = errors.New("invalid request")

// errQueueFull: too many unfinished jobs. errStorage: the queue could not save its
// state (usually no free space); it refuses work until restarted.
var errQueueFull = errors.New("queue full")
var errStorage = errors.New("storage error; restart after checking free space")
