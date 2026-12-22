package remote

import (
	"bytes"
	"context"
	"crypto/md5"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/xml"
	"errors"
	"fmt"
	"hash"
	"io"
	"net"
	"net/http"
	"net/url"
	"path"
	"strconv"
	"strings"
	"sync"
	"time"
)

type netDialer struct{}

func (netDialer) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	d := net.Dialer{Timeout: DialTimeout, KeepAlive: 30 * time.Second}
	return d.DialContext(ctx, network, addr)
}

// Fingerprint is the SHA-256 of a certificate in lower-case hex.
func Fingerprint(cert *x509.Certificate) string {
	sum := sha256.Sum256(cert.Raw)
	return hex.EncodeToString(sum[:])
}

// verifyPeer accepts a certificate the system trusts, or exactly the pinned one.
func verifyPeer(pin string) func(tls.ConnectionState) error {
	return func(cs tls.ConnectionState) error {
		if len(cs.PeerCertificates) == 0 {
			return &UntrustedError{}
		}
		leaf := cs.PeerCertificates[0]
		fp := Fingerprint(leaf)
		if pin != "" {
			if strings.EqualFold(pin, fp) {
				return nil
			}
			return &UntrustedError{Fingerprint: fp}
		}
		intermediates := x509.NewCertPool()
		for _, c := range cs.PeerCertificates[1:] {
			intermediates.AddCert(c)
		}
		if _, err := leaf.Verify(x509.VerifyOptions{DNSName: cs.ServerName, Intermediates: intermediates}); err != nil {
			return &UntrustedError{Fingerprint: fp}
		}
		return nil
	}
}

type davClient struct {
	base       *url.URL
	user, pass string
	http       *http.Client
	mu         sync.Mutex
	challenge  map[string]string // Digest parameters; "scheme" is "digest" or "basic".
	nc         int
}

func newDAV(s Server) (*davClient, error) {
	base, err := url.Parse(s.URL)
	if err != nil || (base.Scheme != "https" && base.Scheme != "http") || base.Hostname() == "" || base.User != nil {
		return nil, ErrInvalid
	}
	base.RawQuery, base.Fragment = "", ""
	if !strings.HasSuffix(base.Path, "/") {
		base.Path += "/"
	}
	base.RawPath = ""
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.ResponseHeaderTimeout = HeaderTimeout
	transport.DialContext = netDialer{}.DialContext
	// Verification happens in VerifyConnection: system trust or the pinned certificate.
	transport.TLSClientConfig = &tls.Config{InsecureSkipVerify: true, VerifyConnection: verifyPeer(s.Pin), MinVersion: tls.VersionTLS12}
	return &davClient{base: base, user: s.User, pass: s.Password, http: &http.Client{
		Transport:     transport,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}, nil
}

// target is the URL of a slash-separated path below the base; dir adds a final slash.
func (c *davClient) target(p string, dir bool) *url.URL {
	u := *c.base
	clean := strings.Trim(path.Clean("/"+p), "/")
	if clean != "" {
		u.Path = c.base.Path + clean
		if dir {
			u.Path += "/"
		}
	}
	return &u
}

func parseChallenge(header string) map[string]string {
	header = strings.TrimSpace(header)
	scheme, rest, _ := strings.Cut(header, " ")
	params := map[string]string{"scheme": strings.ToLower(scheme)}
	for rest != "" {
		rest = strings.TrimLeft(rest, " ,")
		key, value, ok := strings.Cut(rest, "=")
		if !ok {
			break
		}
		key = strings.ToLower(strings.TrimSpace(key))
		value = strings.TrimLeft(value, " ")
		if strings.HasPrefix(value, `"`) {
			var b strings.Builder
			i := 1
			for ; i < len(value); i++ {
				if value[i] == '\\' && i+1 < len(value) {
					i++
					b.WriteByte(value[i])
					continue
				}
				if value[i] == '"' {
					break
				}
				b.WriteByte(value[i])
			}
			params[key] = b.String()
			rest = value[min(i+1, len(value)):]
		} else {
			end := strings.IndexByte(value, ',')
			if end < 0 {
				end = len(value)
			}
			params[key] = strings.TrimSpace(value[:end])
			rest = value[end:]
		}
	}
	return params
}

// pickChallenge prefers Digest (SHA-256, then MD5) over Basic.
func pickChallenge(headers []string) map[string]string {
	var basic, digest map[string]string
	for _, h := range headers {
		c := parseChallenge(h)
		switch c["scheme"] {
		case "digest":
			alg := strings.ToUpper(c["algorithm"])
			if alg == "" || alg == "MD5" || alg == "MD5-SESS" || alg == "SHA-256" || alg == "SHA-256-SESS" {
				if digest == nil || strings.HasPrefix(alg, "SHA-256") {
					digest = c
				}
			}
		case "basic":
			basic = c
		}
	}
	if digest != nil {
		return digest
	}
	return basic
}

func quote(s string) string {
	return `"` + strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(s) + `"`
}

func (c *davClient) authorization(method, uri string) string {
	c.mu.Lock()
	defer c.mu.Unlock()
	ch := c.challenge
	if ch == nil {
		return ""
	}
	if ch["scheme"] == "basic" {
		return "Basic " + base64.StdEncoding.EncodeToString([]byte(c.user+":"+c.pass))
	}
	alg := strings.ToUpper(ch["algorithm"])
	var h func() hash.Hash = md5.New
	if strings.HasPrefix(alg, "SHA-256") {
		h = sha256.New
	}
	sum := func(s string) string {
		x := h()
		io.WriteString(x, s)
		return hex.EncodeToString(x.Sum(nil))
	}
	nonceBytes := make([]byte, 16)
	_, _ = rand.Read(nonceBytes)
	cnonce := hex.EncodeToString(nonceBytes)
	ha1 := sum(c.user + ":" + ch["realm"] + ":" + c.pass)
	if strings.HasSuffix(alg, "-SESS") {
		ha1 = sum(ha1 + ":" + ch["nonce"] + ":" + cnonce)
	}
	ha2 := sum(method + ":" + uri)
	qop := ""
	for _, q := range strings.Split(ch["qop"], ",") {
		if strings.TrimSpace(q) == "auth" {
			qop = "auth"
		}
	}
	fields := []string{"username=" + quote(c.user), "realm=" + quote(ch["realm"]), "nonce=" + quote(ch["nonce"]), "uri=" + quote(uri)}
	if ch["algorithm"] != "" {
		fields = append(fields, "algorithm="+ch["algorithm"])
	}
	if qop != "" {
		c.nc++
		nc := fmt.Sprintf("%08x", c.nc)
		fields = append(fields, "qop=auth", "nc="+nc, "cnonce="+quote(cnonce),
			"response="+quote(sum(ha1+":"+ch["nonce"]+":"+nc+":"+cnonce+":auth:"+ha2)))
	} else {
		fields = append(fields, "response="+quote(sum(ha1+":"+ch["nonce"]+":"+ha2)))
	}
	if ch["opaque"] != "" {
		fields = append(fields, "opaque="+quote(ch["opaque"]))
	}
	return "Digest " + strings.Join(fields, ", ")
}

// do sends a request, answering one authentication challenge and following up to
// three redirects on the same server (never to another host).
func (c *davClient) do(ctx context.Context, method string, target *url.URL, body []byte, header http.Header) (*http.Response, error) {
	challenges := 0
	for redirects := 0; ; {
		req, err := http.NewRequestWithContext(ctx, method, target.String(), bytes.NewReader(body))
		if err != nil {
			return nil, ErrInvalid
		}
		for k, v := range header {
			req.Header[k] = v
		}
		if auth := c.authorization(method, req.URL.RequestURI()); auth != "" {
			req.Header.Set("Authorization", auth)
		}
		resp, err := c.http.Do(req)
		if err != nil {
			return nil, err
		}
		switch {
		case resp.StatusCode == http.StatusUnauthorized:
			challenge := pickChallenge(resp.Header.Values("WWW-Authenticate"))
			drain(resp)
			// A second refusal means wrong credentials, unless the server only renewed
			// an expired (stale) nonce; never answer more than three challenges.
			stale := challenge != nil && strings.EqualFold(challenge["stale"], "true")
			if c.user == "" || challenge == nil || challenges >= 3 || (challenges > 0 && !stale) {
				return nil, ErrAuth
			}
			c.mu.Lock()
			c.challenge, c.nc = challenge, 0
			c.mu.Unlock()
			challenges++
			continue
		case resp.StatusCode >= 300 && resp.StatusCode < 400 && resp.StatusCode != http.StatusNotModified:
			location, err := resp.Location()
			drain(resp)
			redirects++
			if err != nil || redirects > 3 || location.Host != target.Host || location.Scheme != target.Scheme {
				return nil, ErrServer
			}
			target = location
			continue
		}
		return resp, nil
	}
}

func drain(resp *http.Response) {
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	resp.Body.Close()
}

func statusError(code int) error {
	switch {
	case code == 401 || code == 403:
		return ErrAuth
	case code == 404 || code == 410:
		return ErrNotFound
	}
	return ErrServer
}

type multistatus struct {
	Responses []struct {
		Href      string `xml:"href"`
		Propstats []struct {
			Status string `xml:"status"`
			Prop   struct {
				ResourceType struct {
					Collection *struct{} `xml:"collection"`
				} `xml:"resourcetype"`
				Length   string `xml:"getcontentlength"`
				Modified string `xml:"getlastmodified"`
			} `xml:"prop"`
		} `xml:"propstat"`
	} `xml:"response"`
}

const propfindBody = `<?xml version="1.0" encoding="utf-8"?>
<d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/></d:prop></d:propfind>`

func (c *davClient) list(ctx context.Context, p string) ([]Entry, error) {
	target := c.target(p, true)
	resp, err := c.do(ctx, "PROPFIND", target, []byte(propfindBody), http.Header{
		"Depth": {"1"}, "Content-Type": {`application/xml; charset="utf-8"`},
	})
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusMultiStatus {
		if resp.StatusCode == http.StatusMethodNotAllowed || resp.StatusCode == http.StatusOK {
			return nil, ErrServer // Not a WebDAV folder.
		}
		return nil, statusError(resp.StatusCode)
	}
	var ms multistatus
	if err := xml.NewDecoder(io.LimitReader(resp.Body, 32<<20)).Decode(&ms); err != nil {
		return nil, networkErrorOr(err, ErrServer)
	}
	norm := func(s string) string { return "/" + strings.Trim(s, "/") }
	self := norm(resp.Request.URL.Path)
	entries := []Entry{}
	for _, r := range ms.Responses {
		href, err := url.Parse(strings.TrimSpace(r.Href))
		if err != nil {
			continue
		}
		p := norm(href.Path)
		if p == self || path.Dir(p) != self {
			continue // The folder itself, or not a direct child.
		}
		name := path.Base(p)
		if name == "" || name == "." || name == "/" || name == ".." {
			continue
		}
		for _, ps := range r.Propstats {
			if !strings.Contains(ps.Status, " 200") {
				continue
			}
			e := Entry{Name: name, Dir: ps.Prop.ResourceType.Collection != nil}
			if !e.Dir {
				e.Size, _ = strconv.ParseInt(strings.TrimSpace(ps.Prop.Length), 10, 64)
			}
			if t, err := http.ParseTime(strings.TrimSpace(ps.Prop.Modified)); err == nil {
				e.Mod = t.Unix()
			}
			entries = append(entries, e)
			break
		}
	}
	return entries, nil
}

func networkErrorOr(err, fallback error) error {
	if mapped := networkError(err); mapped != err {
		return mapped
	}
	return fallback
}

func (c *davClient) fetch(ctx context.Context, p, dir string, max int64, progress Progress) (Info, error) {
	parent := ctx
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	w := newWatchdog(cancel)
	defer w.stop()
	resp, err := c.do(ctx, http.MethodGet, c.target(p, false), nil, nil)
	if err != nil {
		return Info{}, finishDAV(parent, w, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return Info{}, statusError(resp.StatusCode)
	}
	name := CleanName(path.Base(path.Clean("/" + p)))
	size, err := copyFile(ctx, w, resp.Body, dir, name, resp.ContentLength, max, progress)
	if err != nil {
		return Info{}, finishDAV(parent, w, err)
	}
	var mod int64
	if t, err := http.ParseTime(resp.Header.Get("Last-Modified")); err == nil {
		mod = t.Unix()
	}
	return Info{Name: name, Size: size, Mod: mod}, nil
}

// finishDAV keeps the fixed reasons do() already chose.
func finishDAV(parent context.Context, w *watchdog, err error) error {
	if w.fired() {
		return ErrTimeout
	}
	if parent.Err() != nil {
		return ErrCancelled
	}
	for _, known := range []error{ErrAuth, ErrServer, ErrInvalid, ErrNoSpace} {
		if errors.Is(err, known) {
			return known
		}
	}
	return finish(parent, w, err)
}
