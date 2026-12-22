package remote

import (
	"bufio"
	"context"
	"errors"
	"mime"
	"net/http"
	"net/url"
	"path"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"
)

var driveID = regexp.MustCompile(`^[A-Za-z0-9_-]{10,200}$`)

// DownloadURL turns a share link into a direct download link. Dropbox and Google
// Drive file links are rewritten; folder and album pages are refused (albums are
// listed with ExpandLink and their items fetched with FetchAlbumItem).
func DownloadURL(raw string) (*url.URL, error) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Hostname() == "" || u.User != nil || len(raw) > 4096 {
		return nil, ErrUnsupportedLink
	}
	host := strings.ToLower(u.Hostname())
	switch {
	case host == "dropbox.com" || host == "www.dropbox.com":
		// /s/<id>/<name> and /scl/fi/<id>/<name> are files; /sh/ and /scl/fo/ are folders.
		if !strings.HasPrefix(u.Path, "/s/") && !strings.HasPrefix(u.Path, "/scl/fi/") {
			return nil, ErrUnsupportedLink
		}
		q := u.Query()
		q.Del("raw")
		q.Set("dl", "1")
		u.RawQuery = q.Encode()
		u.Scheme = "https"
		return u, nil
	case host == "drive.google.com" || host == "docs.google.com":
		id := ""
		if parts := strings.Split(strings.Trim(u.Path, "/"), "/"); len(parts) >= 3 && parts[0] == "file" && parts[1] == "d" {
			id = parts[2]
		} else if u.Path == "/open" || u.Path == "/uc" {
			id = u.Query().Get("id")
		}
		if !driveID.MatchString(id) {
			return nil, ErrUnsupportedLink // Folders, Docs and other pages.
		}
		// The usercontent host with confirm=t serves large files without the virus-scan page.
		return &url.URL{Scheme: "https", Host: "drive.usercontent.google.com", Path: "/download",
			RawQuery: url.Values{"id": {id}, "export": {"download"}, "confirm": {"t"}}.Encode()}, nil
	case host == "photos.app.goo.gl" || host == "photos.google.com" || host == "share.icloud.com" ||
		(host == "www.icloud.com" && strings.HasPrefix(u.Path, "/photos")):
		return nil, ErrUnsupportedLink // Album pages, not files.
	}
	return u, nil
}

func linkClient(redirects *int) *http.Client {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.ResponseHeaderTimeout = HeaderTimeout
	transport.DialContext = (&netDialer{}).DialContext
	return &http.Client{Transport: transport, CheckRedirect: func(req *http.Request, via []*http.Request) error {
		*redirects++
		if len(via) >= 10 {
			return ErrServer
		}
		if req.URL.Scheme != "https" && req.URL.Scheme != "http" {
			return ErrUnsupportedLink
		}
		return nil
	}}
}

// FetchLink downloads the photo or video behind a link into dir. Web pages and other
// non-media answers are refused.
func FetchLink(ctx context.Context, raw, dir string, max int64, progress Progress) (Info, error) {
	u, err := DownloadURL(raw)
	if err != nil {
		return Info{}, err
	}
	return fetchMedia(ctx, u, dir, max, progress)
}

// fetchMedia downloads the photo or video at u into dir, named after the server's
// Content-Disposition or the URL. Web pages and other non-media answers are refused.
func fetchMedia(ctx context.Context, u *url.URL, dir string, max int64, progress Progress) (Info, error) {
	parent := ctx
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	w := newWatchdog(cancel)
	defer w.stop()
	redirects := 0
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, forTransport(u).String(), nil)
	if err != nil {
		return Info{}, ErrUnsupportedLink
	}
	req.Header.Set("Accept", "image/*,video/*,*/*;q=0.5")
	resp, err := linkClient(&redirects).Do(req)
	if err != nil {
		if errors.Is(err, ErrUnsupportedLink) {
			return Info{}, ErrUnsupportedLink
		}
		return Info{}, finish(parent, w, err)
	}
	defer resp.Body.Close()
	switch {
	case resp.StatusCode == http.StatusOK:
	case resp.StatusCode == 401 || resp.StatusCode == 403:
		return Info{}, ErrAuth // Private or needs a sign-in.
	case resp.StatusCode == 404 || resp.StatusCode == 410:
		return Info{}, ErrNotFound
	default:
		return Info{}, ErrServer
	}
	contentType, _, _ := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	contentType = strings.ToLower(contentType)
	if strings.HasPrefix(contentType, "text/") || strings.Contains(contentType, "html") ||
		strings.Contains(contentType, "json") || strings.Contains(contentType, "xml") {
		return Info{}, ErrNotMedia
	}
	body := bufio.NewReaderSize(resp.Body, 4096)
	head, _ := body.Peek(512)
	if sniffed := http.DetectContentType(head); strings.HasPrefix(sniffed, "text/html") || strings.HasPrefix(sniffed, "text/xml") {
		return Info{}, ErrNotMedia
	}
	name := ""
	if _, params, err := mime.ParseMediaType(resp.Header.Get("Content-Disposition")); err == nil {
		name = params["filename"] // mime decodes filename* into filename.
		// Some servers (Google Photos) percent-encode a plain filename.
		if decoded, err := url.PathUnescape(name); err == nil && decoded != name && utf8.ValidString(decoded) {
			name = decoded
		}
	}
	if name == "" {
		name = path.Base(resp.Request.URL.Path)
		if name == "/" || name == "." {
			name = ""
		}
	}
	name = CleanName(name)
	if !IsMediaName(name) {
		ext, ok := typeExtensions[contentType]
		if !ok {
			return Info{}, ErrNotMedia
		}
		name = CleanName(strings.TrimSuffix(name, path.Ext(name)) + ext)
	}
	size, err := copyFile(ctx, w, body, dir, name, resp.ContentLength, max, progress)
	if err != nil {
		return Info{}, finish(parent, w, err)
	}
	var mod int64
	if t, err := http.ParseTime(resp.Header.Get("Last-Modified")); err == nil && t.After(time.Unix(0, 0)) {
		mod = t.Unix()
	}
	return Info{Name: name, Size: size, Mod: mod}, nil
}
