package remote

// Shared albums and multi-photo links: one link stands for many photos and videos.
// ExpandLink lists them; FetchAlbumItem downloads one, fetching a fresh download URL
// when the service hands out short-lived ones. Supported: Google Photos shared albums
// and links, iCloud Shared Albums (the older sharedalbum links and the newer
// photos.icloud.com/shared/album links), and iCloud Links ("Copy iCloud Link").

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// AlbumItem is one photo or video of an album.
type AlbumItem struct {
	Ref   string `json:"r"`           // Opaque, for FetchAlbumItem.
	Name  string `json:"n,omitempty"` // File name, when the listing has it.
	Video bool   `json:"v,omitempty"`
	Size  int64  `json:"s,omitempty"` // Bytes, 0 if unknown.
	Date  int64  `json:"d,omitempty"` // Capture date, Unix seconds; 0 if unknown.
}

// Album is the content of a shared album or link.
type Album struct {
	Kind  string // "google_photos", "icloud_shared_album" or "icloud_link"
	Title string
	// Reduced: the service keeps smaller copies, not the originals (iCloud Shared
	// Albums: photos up to about 2048 pixels on the long side, videos at 720p).
	Reduced bool
	Items   []AlbumItem
	// Truncated: the album has more than MaxAlbumItems; Items holds the first ones.
	Truncated bool
}

// MaxAlbumItems guards against a service that never stops paging; it is not a limit
// users meet (a Google Photos album holds at most 20,000 items, and iCloud Shared
// Albums are bounded only by the owner's storage).
const MaxAlbumItems = 100000

// albumKind names the service of a link, or "" for a link to one file.
func albumKind(u *url.URL) string {
	host := strings.ToLower(u.Hostname())
	switch {
	case host == "photos.app.goo.gl" || host == "goo.gl" && strings.HasPrefix(u.Path, "/photos/"):
		return "google_photos"
	case host == "photos.google.com":
		if _, _, _, ok := googleShare(u); ok {
			return "google_photos"
		}
	case host == "www.icloud.com" || host == "icloud.com":
		if strings.HasPrefix(u.Path, "/sharedalbum") {
			return "icloud_shared_album"
		}
		if strings.HasPrefix(u.Path, "/photos") {
			return "icloud_link"
		}
	case host == "share.icloud.com":
		if strings.HasPrefix(u.Path, "/photos/") {
			return "icloud_link"
		}
	case host == "photos.icloud.com":
		// The newer Shared Albums (photos.icloud.com/shared/album/GUID) are read like
		// iCloud Links: the same records in a "SharedCollection" zone.
		if strings.HasPrefix(u.Path, "/shared/") {
			return "icloud_link"
		}
	}
	return ""
}

func parseLink(raw string) (*url.URL, error) {
	raw = strings.TrimSpace(raw)
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Hostname() == "" || u.User != nil || len(raw) > 4096 {
		return nil, ErrUnsupportedLink
	}
	return u, nil
}

// ErrNotAlbum: the link is to one file (FetchLink downloads it).
var ErrNotAlbum = errors.New("not_album")

// ExpandLink lists the photos and videos of a shared album or link, or returns
// ErrNotAlbum for any other link.
func ExpandLink(ctx context.Context, raw string) (*Album, error) {
	return ExpandLinkProgress(ctx, raw, nil)
}

// ExpandLinkProgress is ExpandLink reporting the number of items found so far to found
// (may be nil) while a large album is read.
func ExpandLinkProgress(ctx context.Context, raw string, found func(int)) (*Album, error) {
	u, err := parseLink(raw)
	if err != nil {
		return nil, err
	}
	if found == nil {
		found = func(int) {}
	}
	var album *Album
	switch albumKind(u) {
	case "google_photos":
		album, err = expandGoogle(ctx, u, found)
	case "icloud_shared_album":
		album, err = expandSharedAlbum(ctx, u)
	case "icloud_link":
		album, err = expandICloudLink(ctx, u, found)
	default:
		return nil, ErrNotAlbum
	}
	if err != nil {
		return nil, err
	}
	// The readers stop after more than MaxAlbumItems, so a cut is known.
	if len(album.Items) > MaxAlbumItems {
		album.Items = album.Items[:MaxAlbumItems]
		album.Truncated = true
	}
	return album, nil
}

// FetchAlbumItem downloads one item of ExpandLink's listing into dir. A Live Photo's
// video comes too, as Info.Pair.
func FetchAlbumItem(ctx context.Context, raw, ref, dir string, max int64, progress Progress) (Info, error) {
	u, err := parseLink(raw)
	if err != nil {
		return Info{}, err
	}
	if ref == "" || len(ref) > 4096 {
		return Info{}, ErrInvalid
	}
	switch albumKind(u) {
	case "google_photos":
		return fetchGoogle(ctx, u, ref, dir, max, progress)
	case "icloud_shared_album":
		return fetchSharedAlbumItem(ctx, u, ref, dir, max, progress)
	case "icloud_link":
		return fetchICloudLinkItem(ctx, u, ref, dir, max, progress)
	}
	return Info{}, ErrUnsupportedLink
}

// apiClient talks to the services' JSON endpoints: no redirects (each service's
// redirects are handled where they are expected).
var apiClient = func() *http.Client {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.ResponseHeaderTimeout = HeaderTimeout
	transport.DialContext = (&netDialer{}).DialContext
	return &http.Client{Transport: transport, Timeout: 2 * time.Minute,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
}()

// apiLimit bounds a JSON reply (an iCloud Shared Album of 5,000 items is about 5 MB).
const apiLimit = 32 << 20

// apiCall sends a request and returns the status and body of the reply.
func apiCall(ctx context.Context, method, target, contentType string, body []byte, headers map[string]string) (int, http.Header, []byte, error) {
	u, err := url.Parse(target)
	if err != nil {
		return 0, nil, nil, ErrInvalid
	}
	req, err := http.NewRequestWithContext(ctx, method, forTransport(u).String(), bytes.NewReader(body))
	if err != nil {
		return 0, nil, nil, ErrInvalid
	}
	if body == nil {
		req.Body = nil
	}
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	resp, err := apiClient.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return 0, nil, nil, ctx.Err()
		}
		return 0, nil, nil, networkErrorOr(err, ErrUnreachable)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, apiLimit+1))
	if err != nil {
		return 0, nil, nil, networkErrorOr(err, ErrUnreachable)
	}
	if len(data) > apiLimit {
		return 0, nil, nil, ErrServer
	}
	return resp.StatusCode, resp.Header, data, nil
}

// statusReason is the reason for an unexpected HTTP status of a service.
func statusReason(status int) error {
	switch {
	case status == 401 || status == 403:
		return ErrAuth
	case status == 404 || status == 410:
		return ErrNotFound
	}
	return ErrServer
}

// postJSON posts body as JSON (with the content type the service expects) and decodes
// a 200 reply into out.
func postJSON(ctx context.Context, target, contentType string, body any, headers map[string]string, out any) error {
	b, err := json.Marshal(body)
	if err != nil {
		return ErrInvalid
	}
	status, _, data, err := apiCall(ctx, http.MethodPost, target, contentType, b, headers)
	if err != nil {
		return err
	}
	if status != http.StatusOK {
		return statusReason(status)
	}
	if json.Unmarshal(data, out) != nil {
		return ErrServer
	}
	return nil
}

// trustedHost reports whether u is https on host or one of its subdomains.
func trustedHost(u *url.URL, domains ...string) bool {
	if u == nil || u.Scheme != "https" || u.User != nil || (u.Port() != "" && u.Port() != "443") {
		return false
	}
	host := strings.ToLower(u.Hostname())
	for _, d := range domains {
		if host == d || strings.HasSuffix(host, "."+d) {
			return true
		}
	}
	return false
}

// testRewrite, in tests, sends a request meant for a service to a local server; the
// checks above always see the real URL.
var testRewrite func(*url.URL) *url.URL

// RewriteForTests sets testRewrite from another package's tests (nil turns it off).
func RewriteForTests(rewrite func(*url.URL) *url.URL) { testRewrite = rewrite }

func forTransport(u *url.URL) *url.URL {
	if testRewrite != nil {
		return testRewrite(u)
	}
	return u
}
