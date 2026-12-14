package service

import "time"

// estimateWindow: uploads completed within it measure the current speed.
const estimateWindow = 30 * 60

// RecentPage is the number of jobs per "recent" page (newest first).
const RecentPage = 25

// queueStats summarises the queue for the status row without sending the whole
// history: a settings screen polls it every two seconds, and a large history sent
// page by page on each poll crowded out the uploads.
func (e *Engine) queueStats(now time.Time) map[string]any {
	var items, problems int
	var bytes, recentBytes int64
	var recentCount int
	var firstStart, lastEnd float64
	var singleBytes, singleSeconds float64
	for _, j := range e.state.Jobs {
		switch j.State {
		case "pending", "preparing", "uploading", "committing":
			items++
			bytes += max(j.Total-j.Uploaded, 0)
			if isProblem(j) {
				problems++
			}
			continue
		case "failed":
			problems++
			continue
		case "completed":
		default:
			continue
		}
		if j.Total <= 0 || j.DurationMs <= 0 {
			continue
		}
		singleBytes += float64(j.Total)
		singleSeconds += float64(j.DurationMs) / 1000
		started := float64(j.StartedMs) / 1000
		if j.Completed > 0 && started > 0 && float64(now.Unix()-j.Completed) <= estimateWindow {
			recentBytes += j.Total
			recentCount++
			if firstStart == 0 || started < firstStart {
				firstStart = started
			}
			lastEnd = max(lastEnd, float64(j.Completed))
		}
	}
	rate := 0.0
	if recentCount >= 2 && lastEnd-firstStart >= 10 {
		rate = float64(recentBytes) / (lastEnd - firstStart)
	} else if singleSeconds > 0 {
		rate = singleBytes / singleSeconds * float64(max(min(e.state.Options.Concurrent, items), 1))
	}
	return map[string]any{"total": len(e.state.Jobs), "items": items, "bytes": bytes, "problems": problems, "bytesPerSecond": rate}
}

// recentPage returns jobs newest first; cursor counts jobs already returned.
func (e *Engine) recentPage(cursor int) (any, error) {
	n := len(e.state.Jobs)
	if cursor < 0 || cursor > n {
		return nil, errRequest
	}
	end := min(cursor+RecentPage, n)
	jobs := make([]*Job, 0, end-cursor)
	for i := cursor; i < end; i++ {
		jobs = append(jobs, e.state.Jobs[n-1-i])
	}
	next := -1
	if end < n {
		next = end
	}
	return map[string]any{"jobs": jobs, "next": next, "online": e.online, "wifi": e.wifi, "charging": e.charging}, nil
}

func isProblem(j *Job) bool {
	return j.State == "failed" || (j.State == "pending" && (j.Error == "upload_failed_retrying" || j.Error == "waiting_for_native_auth"))
}

// problemsPage pages through failed and retrying jobs only; cursor counts them.
func (e *Engine) problemsPage(cursor int) (any, error) {
	if cursor < 0 {
		return nil, errRequest
	}
	jobs, seen := make([]*Job, 0, RecentPage), 0
	next := -1
	for _, j := range e.state.Jobs {
		if !isProblem(j) {
			continue
		}
		if seen >= cursor {
			if len(jobs) == RecentPage {
				next = seen
				break
			}
			jobs = append(jobs, j)
		}
		seen++
	}
	if cursor > seen && next < 0 {
		return nil, errRequest
	}
	return map[string]any{"jobs": jobs, "next": next}, nil
}
