package remote

import (
	"bytes"
	"context"
	"crypto/md5"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"hash"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

var jpeg = append([]byte{0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, 'J', 'F', 'I', 'F', 0}, make([]byte, 5000)...)

func files(t *testing.T, dir string) []string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, e := range entries {
		names = append(names, e.Name())
	}
	return names
}

func TestDownloadURL(t *testing.T) {
	for raw, want := range map[string]string{
		"https://example.com/a/IMG 1.jpg":                                    "https://example.com/a/IMG%201.jpg",
		"http://192.168.1.5:8080/x.mov":                                      "http://192.168.1.5:8080/x.mov",
		"https://www.dropbox.com/s/abc123/photo.jpg?dl=0":                    "https://www.dropbox.com/s/abc123/photo.jpg?dl=1",
		"https://www.dropbox.com/scl/fi/xyz/v.mov?rlkey=k&raw=1":             "https://www.dropbox.com/scl/fi/xyz/v.mov?dl=1&rlkey=k",
		"https://drive.google.com/file/d/1AbCdEfGhIjKlMnOp/view?usp=sharing": "https://drive.usercontent.google.com/download?confirm=t&export=download&id=1AbCdEfGhIjKlMnOp",
		"https://drive.google.com/open?id=1AbCdEfGhIjKlMnOp":                 "https://drive.usercontent.google.com/download?confirm=t&export=download&id=1AbCdEfGhIjKlMnOp",
	} {
		u, err := DownloadURL(raw)
		if err != nil || u.String() != want {
			t.Errorf("%s: %v %v, want %s", raw, u, err, want)
		}
	}
	for _, raw := range []string{
		"ftp://example.com/a.jpg", "file:///etc/passwd", "javascript:alert(1)", "example.com/a.jpg",
		"https://user:pass@example.com/a.jpg", "https://www.dropbox.com/sh/abc/folder",
		"https://www.dropbox.com/scl/fo/abc/folder", "https://drive.google.com/drive/folders/1AbCdEfGhIjKlMnOp",
		"https://docs.google.com/document/d/1AbCdEfGhIjKlMnOp/edit", "https://photos.app.goo.gl/abc",
		"https://share.icloud.com/photos/abc", "https://www.icloud.com/photos/#abc", "",
		"https://" + strings.Repeat("a", 5000) + ".com/x.jpg",
	} {
		if _, err := DownloadURL(raw); !errors.Is(err, ErrUnsupportedLink) {
			t.Errorf("%q accepted", raw)
		}
	}
}

func TestCleanName(t *testing.T) {
	for in, want := range map[string]string{
		"IMG_1.HEIC": "IMG_1.HEIC", "../../etc/passwd": "passwd", `a\b\c.jpg`: "c.jpg",
		"..": "download", ".": "download", "": "download", ".hidden.jpg": "hidden.jpg",
		"a:b\x00c\n.jpg": "a_b_c_.jpg", "  spaced.mov  ": "spaced.mov",
	} {
		if got := CleanName(in); got != want {
			t.Errorf("CleanName(%q) = %q, want %q", in, got, want)
		}
	}
	long := strings.Repeat("é", 300) + ".jpeg"
	got := CleanName(long)
	if len(got) > 200 || !strings.HasSuffix(got, ".jpeg") || !strings.HasPrefix(got, "é") {
		t.Fatalf("long name: %d %q", len(got), got[len(got)-10:])
	}
}

func TestCheckDest(t *testing.T) {
	root := t.TempDir()
	queue := filepath.Join(root, "queue")
	inside := filepath.Join(queue, "media")
	outside := filepath.Join(root, "tmp")
	for _, d := range []string{inside, outside} {
		if err := os.MkdirAll(d, 0700); err != nil {
			t.Fatal(err)
		}
	}
	if CheckDest(outside, queue) != nil {
		t.Fatal("valid folder refused")
	}
	for _, bad := range []string{"", "tmp", outside + "/", outside + "/../tmp", queue, inside, filepath.Join(root, "missing")} {
		if CheckDest(bad, queue) == nil {
			t.Errorf("accepted %q", bad)
		}
	}
	file := filepath.Join(outside, "f")
	_ = os.WriteFile(file, nil, 0600)
	if CheckDest(file, queue) == nil {
		t.Fatal("a file accepted as folder")
	}
}

func TestLinkDownloads(t *testing.T) {
	var hits atomic.Int32
	mux := http.NewServeMux()
	mux.HandleFunc("/photo.jpg", func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		w.Header().Set("Last-Modified", "Sat, 06 May 2023 12:30:00 GMT")
		w.Write(jpeg)
	})
	mux.HandleFunc("/dl", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Header().Set("Content-Disposition", `attachment; filename*=UTF-8''Caf%C3%A9%20trip.MOV`)
		w.Write([]byte("movie-bytes-not-html"))
	})
	mux.HandleFunc("/noext", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/png")
		w.Write([]byte("\x89PNG\r\n\x1a\nrest"))
	})
	mux.HandleFunc("/page", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Write([]byte("<html></html>"))
	})
	mux.HandleFunc("/disguised.jpg", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Write([]byte("<!DOCTYPE html><html><body>virus scan warning</body></html>"))
	})
	mux.HandleFunc("/unknown", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/zip")
		w.Write([]byte("PK\x03\x04"))
	})
	mux.HandleFunc("/private.jpg", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(403) })
	mux.HandleFunc("/gone.jpg", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(404) })
	mux.HandleFunc("/busy.jpg", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(503) })
	mux.HandleFunc("/moved", func(w http.ResponseWriter, r *http.Request) { http.Redirect(w, r, "/photo.jpg", 302) })
	mux.HandleFunc("/to-ftp", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Location", "ftp://example.com/a.jpg")
		w.WriteHeader(302)
	})
	mux.HandleFunc("/loop", func(w http.ResponseWriter, r *http.Request) { http.Redirect(w, r, "/loop", 302) })
	mux.HandleFunc("/short.jpg", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/jpeg")
		w.Header().Set("Content-Length", "100")
		w.Write(jpeg[:20]) // The server ends early.
	})
	server := httptest.NewServer(mux)
	defer server.Close()
	ctx := context.Background()
	dir := t.TempDir()
	var seen []int64
	info, err := Link(ctx, server.URL+"/photo.jpg", dir, 0, func(done, total int64) { seen = append(seen, done) })
	if err != nil || info.Name != "photo.jpg" || info.Size != int64(len(jpeg)) || info.Mod != 1683376200 {
		t.Fatalf("photo: %+v %v", info, err)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "photo.jpg")); string(b) != string(jpeg) || seen[len(seen)-1] != int64(len(jpeg)) {
		t.Fatal("photo bytes or progress wrong")
	}
	// Same name again: never overwrites.
	if _, err := Link(ctx, server.URL+"/photo.jpg", dir, 0, nil); err == nil {
		t.Fatal("overwrote an existing file")
	}
	for path, want := range map[string]string{"/dl": "Café trip.MOV", "/noext": "noext.png", "/moved": "photo.jpg"} {
		d := t.TempDir()
		info, err := Link(ctx, server.URL+path, d, 0, nil)
		if err != nil || info.Name != want || len(files(t, d)) != 1 {
			t.Errorf("%s: %+v %v", path, info, err)
		}
	}
	for path, want := range map[string]error{
		"/page": ErrNotMedia, "/disguised.jpg": ErrNotMedia, "/unknown": ErrNotMedia,
		"/private.jpg": ErrAuth, "/gone.jpg": ErrNotFound, "/busy.jpg": ErrServer,
		"/to-ftp": ErrUnsupportedLink, "/loop": ErrServer, "/short.jpg": ErrUnreachable,
	} {
		d := t.TempDir()
		if _, err := Link(ctx, server.URL+path, d, 0, nil); !errors.Is(err, want) {
			t.Errorf("%s: %v, want %v", path, err, want)
		}
		if left := files(t, d); len(left) != 0 {
			t.Errorf("%s left %v", path, left)
		}
	}
	// Too large for the space the app has: refused before writing, and while writing.
	d := t.TempDir()
	if _, err := Link(ctx, server.URL+"/photo.jpg", d, 100, nil); !errors.Is(err, ErrNoSpace) || len(files(t, d)) != 0 {
		t.Fatalf("max size: %v", err)
	}
	if _, err := Link(ctx, "http://127.0.0.1:1/x.jpg", t.TempDir(), 0, nil); !errors.Is(err, ErrRefused) {
		t.Fatalf("refused connection: %v", err)
	}
}

func TestLinkStallAndCancel(t *testing.T) {
	old := StallTimeout
	StallTimeout = 300 * time.Millisecond
	defer func() { StallTimeout = old }()
	release := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		w.Header().Set("Content-Length", "100000")
		w.Write(make([]byte, 1000))
		w.(http.Flusher).Flush()
		select {
		case <-release:
		case <-r.Context().Done():
		}
	}))
	defer server.Close()
	defer close(release)
	d := t.TempDir()
	start := time.Now()
	if _, err := Link(context.Background(), server.URL+"/v", d, 0, nil); !errors.Is(err, ErrTimeout) || time.Since(start) > 5*time.Second {
		t.Fatalf("stall: %v after %v", err, time.Since(start))
	}
	if len(files(t, d)) != 0 {
		t.Fatal("partial file kept")
	}
	ctx, cancel := context.WithCancel(context.Background())
	go func() { time.Sleep(100 * time.Millisecond); cancel() }()
	if _, err := Link(ctx, server.URL+"/v", t.TempDir(), 0, nil); !errors.Is(err, ErrCancelled) {
		t.Fatalf("cancel: %v", err)
	}
}

// A WebDAV server with Basic or Digest (MD5 / SHA-256, qop=auth) authentication. The
// Digest check is computed independently from the client code.
type davServer struct {
	scheme, alg string
	user, pass  string
	files       map[string][]byte
	auths       atomic.Int32
	nonce       string
	noRanges    bool // Answer every GET with the whole file.
}

func (d *davServer) authorized(r *http.Request) bool {
	h := r.Header.Get("Authorization")
	if d.scheme == "basic" {
		u, p, ok := r.BasicAuth()
		return ok && u == d.user && p == d.pass
	}
	if !strings.HasPrefix(h, "Digest ") {
		return false
	}
	p := parseChallenge(h)
	var hf func() hash.Hash = md5.New
	if d.alg == "SHA-256" {
		hf = sha256.New
	}
	sum := func(s string) string { x := hf(); io.WriteString(x, s); return hex.EncodeToString(x.Sum(nil)) }
	if p["username"] != d.user || p["nonce"] != d.nonce || p["uri"] != r.URL.RequestURI() || p["qop"] != "auth" {
		return false
	}
	want := sum(sum(d.user+":realm:"+d.pass) + ":" + d.nonce + ":" + p["nc"] + ":" + p["cnonce"] + ":auth:" + sum(r.Method+":"+p["uri"]))
	return p["response"] == want
}

func (d *davServer) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if !d.authorized(r) {
		d.auths.Add(1)
		if d.scheme == "basic" {
			w.Header().Set("WWW-Authenticate", `Basic realm="nas"`)
		} else {
			w.Header().Add("WWW-Authenticate", `Basic realm="nas"`)
			w.Header().Add("WWW-Authenticate", fmt.Sprintf(`Digest realm="realm", nonce=%q, qop="auth,auth-int", algorithm=%s, opaque="o"`, d.nonce, d.alg))
		}
		w.WriteHeader(401)
		return
	}
	switch r.Method {
	case "PROPFIND":
		if r.Header.Get("Depth") != "1" {
			w.WriteHeader(400)
			return
		}
		if r.URL.Path == "/dav/Photos" {
			http.Redirect(w, r, "/dav/Photos/", 301)
			return
		}
		if r.URL.Path != "/dav/Photos/" && r.URL.Path != "/dav/" {
			w.WriteHeader(404)
			return
		}
		w.WriteHeader(207)
		fmt.Fprint(w, `<?xml version="1.0"?><D:multistatus xmlns:D="DAV:">
<D:response><D:href>/dav/Photos/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
<D:response><D:href>/dav/Photos/IMG%201.jpg</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>5011</D:getcontentlength><D:getlastmodified>Sat, 06 May 2023 12:30:00 GMT</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
<D:response><D:href>http://example.invalid/dav/Photos/2023/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
<D:response><D:href>/dav/Photos/2023/deep.jpg</D:href><D:propstat><D:prop><D:resourcetype/></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
<D:response><D:href>/dav/Photos/missing.jpg</D:href><D:propstat><D:prop/><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat></D:response>
<D:response><D:href>/dav/Photos/%C3%A9t%C3%A9.mov</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>4</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
</D:multistatus>`)
	case "GET":
		b, ok := d.files[r.URL.Path]
		if !ok {
			w.WriteHeader(404)
			return
		}
		if d.noRanges {
			w.Header().Set("Content-Length", fmt.Sprint(len(b)))
			w.Header().Set("Last-Modified", "Sat, 06 May 2023 12:30:00 GMT")
			w.Write(b)
			return
		}
		http.ServeContent(w, r, "", time.Date(2023, 5, 6, 12, 30, 0, 0, time.UTC), bytes.NewReader(b))
	default:
		w.WriteHeader(405)
	}
}

func TestWebDAV(t *testing.T) {
	ctx := context.Background()
	for _, auth := range []struct{ scheme, alg string }{{"basic", ""}, {"digest", "MD5"}, {"digest", "SHA-256"}} {
		t.Run(auth.scheme+auth.alg, func(t *testing.T) {
			dav := &davServer{scheme: auth.scheme, alg: auth.alg, user: "ram", pass: `p"a\ss`, nonce: "n1",
				files: map[string][]byte{"/dav/Photos/IMG 1.jpg": jpeg, "/dav/Photos/été.mov": []byte("mov!")}}
			server := httptest.NewServer(dav)
			defer server.Close()
			s := Server{Kind: "webdav", URL: server.URL + "/dav", User: "ram", Password: dav.pass}
			entries, err := List(ctx, s, "/Photos")
			if err != nil {
				t.Fatal(err)
			}
			want := []Entry{{Name: "IMG 1.jpg", Size: 5011, Mod: 1683376200}, {Name: "2023", Dir: true}, {Name: "été.mov", Size: 4}}
			if fmt.Sprint(entries) != fmt.Sprint(want) {
				t.Fatalf("entries %+v", entries)
			}
			for _, name := range []string{"IMG 1.jpg", "été.mov"} {
				d := t.TempDir()
				info, err := Fetch(ctx, s, "/Photos/"+name, d, 0, nil)
				if err != nil || info.Name != name {
					t.Fatalf("fetch %s: %+v %v", name, info, err)
				}
				if b, _ := os.ReadFile(filepath.Join(d, name)); string(b) != string(dav.files["/dav/Photos/"+name]) {
					t.Fatal("bytes differ")
				}
			}
			if _, err := Fetch(ctx, s, "/Photos/none.jpg", t.TempDir(), 0, nil); !errors.Is(err, ErrNotFound) {
				t.Fatalf("missing: %v", err)
			}
			if _, err := List(ctx, s, "/Other"); !errors.Is(err, ErrNotFound) {
				t.Fatalf("missing folder: %v", err)
			}
			bad := s
			bad.Password = "wrong"
			before := dav.auths.Load()
			if _, err := List(ctx, bad, "/Photos"); !errors.Is(err, ErrAuth) || dav.auths.Load()-before != 2 {
				t.Fatalf("wrong password: %v after %d challenges", err, dav.auths.Load()-before)
			}
			bad.User = ""
			if _, err := List(ctx, bad, "/Photos"); !errors.Is(err, ErrAuth) {
				t.Fatalf("no user: %v", err)
			}
			if _, err := List(ctx, s, "/a/../../etc"); !errors.Is(err, ErrInvalid) {
				t.Fatalf("dot-dot path: %v", err)
			}
			// Ranged reads for thumbnails.
			for _, c := range []struct {
				off  int64
				n    int
				want []byte
			}{{0, 16, jpeg[:16]}, {100, 50, jpeg[100:150]}, {int64(len(jpeg)) - 10, 100, jpeg[len(jpeg)-10:]}, {int64(len(jpeg)), 10, []byte{}}} {
				data, size, err := Read(ctx, s, "/Photos/IMG 1.jpg", c.off, c.n)
				if err != nil || size != int64(len(jpeg)) || !bytes.Equal(data, c.want) {
					t.Fatalf("read %d+%d: %d bytes of %d, %v", c.off, c.n, len(data), size, err)
				}
			}
			if _, _, err := Read(ctx, s, "/Photos/none.jpg", 0, 10); !errors.Is(err, ErrNotFound) {
				t.Fatalf("read missing: %v", err)
			}
			if _, _, err := Read(ctx, bad, "/Photos/IMG 1.jpg", 0, 10); !errors.Is(err, ErrAuth) {
				t.Fatalf("read without sign-in: %v", err)
			}
			dav.noRanges = true
			if data, size, err := Read(ctx, s, "/Photos/IMG 1.jpg", 0, 8); err != nil || size != int64(len(jpeg)) || !bytes.Equal(data, jpeg[:8]) {
				t.Fatalf("no ranges, start: %v", err)
			}
			if _, _, err := Read(ctx, s, "/Photos/IMG 1.jpg", 8, 8); !errors.Is(err, ErrServer) {
				t.Fatalf("no ranges, middle: %v", err)
			}
			dav.noRanges = false
		})
	}
}

func TestWebDAVCertificatePinning(t *testing.T) {
	dav := &davServer{scheme: "basic", user: "u", pass: "p", files: map[string][]byte{"/dav/Photos/IMG 1.jpg": jpeg}}
	server := httptest.NewTLSServer(dav)
	defer server.Close()
	ctx := context.Background()
	s := Server{Kind: "webdav", URL: server.URL + "/dav", User: "u", Password: "p"}
	_, err := List(ctx, s, "/Photos")
	var untrusted *UntrustedError
	if !errors.As(err, &untrusted) || untrusted.Fingerprint != Fingerprint(server.Certificate()) {
		t.Fatalf("self-signed: %v", err)
	}
	s.Pin = strings.ToUpper(untrusted.Fingerprint)
	if entries, err := List(ctx, s, "/Photos"); err != nil || len(entries) != 3 {
		t.Fatalf("pinned: %v", err)
	}
	if _, err := Fetch(ctx, s, "/Photos/IMG 1.jpg", t.TempDir(), 0, nil); err != nil {
		t.Fatalf("pinned fetch: %v", err)
	}
	s.Pin = strings.Repeat("0", 64)
	if _, err := List(ctx, s, "/Photos"); !errors.As(err, &untrusted) {
		t.Fatalf("wrong pin: %v", err)
	}
}

func TestDigestParser(t *testing.T) {
	c := parseChallenge(`Digest realm="a, \"b\"", nonce=abc, qop="auth", algorithm=MD5-sess,stale=TRUE`)
	if c["scheme"] != "digest" || c["realm"] != `a, "b"` || c["nonce"] != "abc" || c["qop"] != "auth" || c["algorithm"] != "MD5-sess" || c["stale"] != "TRUE" {
		t.Fatalf("%v", c)
	}
	if pickChallenge([]string{`Basic realm="x"`, `Digest realm="x", nonce="1", algorithm=MD5`, `Digest realm="x", nonce="2", algorithm=SHA-256`})["nonce"] != "2" {
		t.Fatal("prefers SHA-256 digest")
	}
	if pickChallenge([]string{`Digest realm="x", nonce="1", algorithm=SHA-512-256`})["scheme"] != "" {
		t.Fatal("unsupported algorithm picked")
	}
}

func TestReasonsAreFixed(t *testing.T) {
	ctx := context.Background()
	if Reason(ctx, errors.New("secret path /Users/x and password")) != ErrServer {
		t.Fatal("unknown error passed through")
	}
	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	if Reason(cancelled, errors.New("x")) != ErrCancelled {
		t.Fatal("cancel")
	}
	if !errors.Is(Reason(ctx, fmt.Errorf("wrap: %w", ErrAuth)), ErrAuth) {
		t.Fatal("wrapped")
	}
}
