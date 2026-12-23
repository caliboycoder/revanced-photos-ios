package remote

// Google Photos shared albums and links (photos.app.goo.gl/..., photos.google.com/share/
// ...?key=...), read like photos.google.com does for people who are not signed in: the
// "snAcKc" call of its batchexecute endpoint, 300 items per page.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"
)

var googleKey = regexp.MustCompile(`^[A-Za-z0-9_-]{10,300}$`)

// googleShare reads the album key, the access key and (for one photo of an album) the
// photo's key from a photos.google.com share URL.
func googleShare(u *url.URL) (album, key, photo string, ok bool) {
	parts := strings.Split(strings.Trim(u.Path, "/"), "/")
	if len(parts) >= 2 && parts[0] == "u" { // "/u/1/share/..." of a second signed-in account.
		parts = parts[2:]
	}
	if len(parts) < 2 || parts[0] != "share" || !googleKey.MatchString(parts[1]) {
		return "", "", "", false
	}
	key = u.Query().Get("key")
	if !googleKey.MatchString(key) {
		return "", "", "", false
	}
	if len(parts) >= 4 && parts[2] == "photo" {
		if !googleKey.MatchString(parts[3]) {
			return "", "", "", false
		}
		photo = parts[3]
	} else if len(parts) != 2 {
		return "", "", "", false
	}
	return parts[1], key, photo, true
}

// googleShareURL follows a short link (photos.app.goo.gl) to the share URL it names.
func googleShareURL(ctx context.Context, u *url.URL) (*url.URL, error) {
	if strings.ToLower(u.Hostname()) == "photos.google.com" {
		return u, nil
	}
	short := *u
	short.Scheme = "https"
	for attempt := 0; attempt < 2; attempt++ {
		if attempt == 1 { // Browsers get a page; this asks for the redirect itself.
			q := short.Query()
			q.Set("_imcp", "1")
			short.RawQuery = q.Encode()
		}
		status, header, _, err := apiCall(ctx, http.MethodGet, short.String(), "", nil, nil)
		if err != nil {
			return nil, err
		}
		if status == 404 || status == 410 {
			return nil, ErrNotFound
		}
		if status >= 300 && status < 400 {
			target, err := url.Parse(header.Get("Location"))
			if err != nil || !trustedHost(target, "photos.google.com") {
				return nil, ErrUnsupportedLink // Not a Google Photos share.
			}
			if _, _, _, ok := googleShare(target); !ok {
				return nil, ErrUnsupportedLink
			}
			return target, nil
		}
	}
	return nil, ErrServer
}

// googleBatchURL is photos.google.com's endpoint for its page data.
const googleBatchURL = "https://photos.google.com/_/PhotosUi/data/batchexecute"

// googlePage asks for one page of an album; it returns the page's items, the token of
// the next page ("" at the end) and the album's title.
func googlePage(ctx context.Context, album, key, token string) ([]any, string, string, error) {
	var page any
	if token != "" {
		page = token
	}
	inner, _ := json.Marshal([]any{album, page, nil, key})
	envelope, _ := json.Marshal([]any{[]any{[]any{"snAcKc", string(inner), nil, "generic"}}})
	target := googleBatchURL + "?" + url.Values{"rpcids": {"snAcKc"}, "source-path": {"/share/" + album}}.Encode()
	form := []byte(url.Values{"f.req": {string(envelope)}}.Encode())
	status, _, data, err := apiCall(ctx, http.MethodPost, target, "application/x-www-form-urlencoded;charset=UTF-8", form,
		map[string]string{"Origin": "https://photos.google.com"})
	if err != nil {
		return nil, "", "", err
	}
	if status != http.StatusOK {
		return nil, "", "", statusReason(status)
	}
	data = bytes.TrimPrefix(bytes.TrimSpace(data), []byte(")]}'"))
	var envelopes []any
	if json.NewDecoder(bytes.NewReader(data)).Decode(&envelopes) != nil {
		return nil, "", "", ErrServer
	}
	for _, e := range envelopes {
		entry, ok := e.([]any)
		if !ok || len(entry) < 3 || entry[0] != "wrb.fr" || entry[1] != "snAcKc" {
			continue
		}
		payload, ok := entry[2].(string)
		if !ok {
			return nil, "", "", ErrNotFound // No album (deleted, or the link was turned off).
		}
		var content []any
		if json.Unmarshal([]byte(payload), &content) != nil {
			return nil, "", "", ErrServer
		}
		items, _ := at(content, 1).([]any)
		next, _ := at(content, 2).(string)
		title, _ := at(at(content, 3), 1).(string)
		return items, next, title, nil
	}
	return nil, "", "", ErrServer
}

// at is v[i] of a JSON array, or nil.
func at(v any, i int) any {
	a, ok := v.([]any)
	if !ok || i < 0 || i >= len(a) {
		return nil
	}
	return a[i]
}

// googleVideoKey marks a video's metadata (its duration).
const googleVideoKey = "76647426"

func hasKey(v any, key string, depth int) bool {
	if depth > 6 {
		return false
	}
	switch t := v.(type) {
	case map[string]any:
		if _, ok := t[key]; ok {
			return true
		}
		for _, c := range t {
			if hasKey(c, key, depth+1) {
				return true
			}
		}
	case []any:
		for _, c := range t {
			if hasKey(c, key, depth+1) {
				return true
			}
		}
	}
	return false
}

// googleMediaURL accepts only Google's photo servers.
func googleMediaURL(raw string) (*url.URL, bool) {
	u, err := url.Parse(raw)
	if err != nil || !trustedHost(u, "googleusercontent.com") || u.RawQuery != "" || u.Fragment != "" ||
		strings.Contains(u.Path, "=") || len(raw) > 2048 {
		return nil, false
	}
	return u, true
}

func expandGoogle(ctx context.Context, u *url.URL, found func(int)) (*Album, error) {
	share, err := googleShareURL(ctx, u)
	if err != nil {
		return nil, err
	}
	albumKey, key, photo, _ := googleShare(share)
	album := &Album{Kind: "google_photos", Items: []AlbumItem{}}
	seen := map[string]bool{}
	token := ""
	for pages := 0; pages < MaxAlbumItems/100; pages++ { // A guard; pages hold up to 300.
		items, next, title, err := googlePage(ctx, albumKey, key, token)
		if err != nil {
			return nil, err
		}
		if pages == 0 {
			album.Title = cleanTitle(title)
		}
		added := 0
		for _, raw := range items {
			id, _ := at(raw, 0).(string)
			media, _ := at(at(raw, 1), 0).(string)
			base, ok := googleMediaURL(media)
			if id == "" || !ok || seen[id] || (photo != "" && id != photo) {
				continue
			}
			seen[id] = true
			added++
			item := AlbumItem{Video: hasKey(raw, googleVideoKey, 0)}
			kind := "p:"
			if item.Video {
				kind = "v:"
			}
			item.Ref = kind + id + ":" + base.String()
			if ms, ok := at(raw, 2).(float64); ok && ms > 0 && ms < 4102444800000 {
				item.Date = int64(ms) / 1000
			}
			album.Items = append(album.Items, item)
		}
		found(len(album.Items))
		if next == "" || next == token || len(album.Items) > MaxAlbumItems || (added == 0 && photo == "") ||
			(photo != "" && len(album.Items) > 0) {
			break
		}
		token = next
		if err := ctx.Err(); err != nil {
			return nil, err
		}
	}
	if photo != "" && len(album.Items) == 0 {
		return nil, ErrNotFound
	}
	return album, nil
}

// googleAlbums keeps a fresh listing per link (photo URL by key) for refs whose URL
// stopped working during a long upload.
var googleAlbums sync.Map

type googleListing struct {
	urls map[string]string
	at   time.Time
}

// freshGoogleURL lists the album again (at most every 10 minutes) for a photo's URL.
func freshGoogleURL(ctx context.Context, u *url.URL, id string) (string, bool) {
	key := u.String()
	if v, ok := googleAlbums.Load(key); ok {
		if l := v.(*googleListing); time.Since(l.at) < 10*time.Minute {
			found, ok := l.urls[id]
			return found, ok
		}
	}
	album, err := expandGoogle(ctx, u, func(int) {})
	if err != nil {
		return "", false
	}
	l := &googleListing{urls: map[string]string{}, at: time.Now()}
	for _, item := range album.Items {
		_, rest, _ := strings.Cut(item.Ref, ":")
		itemID, itemURL, _ := strings.Cut(rest, ":")
		l.urls[itemID] = itemURL
	}
	googleAlbums.Store(key, l)
	found, ok := l.urls[id]
	return found, ok
}

func fetchGoogle(ctx context.Context, u *url.URL, ref, dir string, max int64, progress Progress) (Info, error) {
	kind, rest, _ := strings.Cut(ref, ":")
	id, raw, _ := strings.Cut(rest, ":")
	if (kind != "p" && kind != "v") || !googleKey.MatchString(id) {
		return Info{}, ErrInvalid
	}
	if _, ok := googleMediaURL(raw); !ok {
		return Info{}, ErrInvalid
	}
	// "=d" is the original photo, "=dv" the original video, as "Download" gives them.
	suffix := "=d"
	if kind == "v" {
		suffix = "=dv"
	}
	for attempt := 0; ; attempt++ {
		base, ok := googleMediaURL(raw)
		if !ok {
			return Info{}, ErrServer
		}
		target, err := url.Parse(base.String() + suffix)
		if err != nil {
			return Info{}, ErrInvalid
		}
		info, err := fetchMedia(ctx, target, dir, max, progress)
		if attempt == 0 && (errors.Is(err, ErrAuth) || errors.Is(err, ErrNotFound)) && ctx.Err() == nil {
			// The URL from the listing may have run out: ask the album for a new one.
			if fresh, ok := freshGoogleURL(ctx, u, id); ok && fresh != raw {
				raw = fresh
				continue
			}
		}
		return info, err
	}
}
