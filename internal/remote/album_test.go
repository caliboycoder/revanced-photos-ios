package remote

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeServices answers requests for any host: the rewrite puts the real host first in
// the path ("/photos.google.com/share/...").
type fakeServices struct {
	mu       sync.Mutex
	handlers map[string]http.HandlerFunc // By host.
	requests []string                    // "host path"
}

func newFakeServices(t *testing.T) *fakeServices {
	f := &fakeServices{handlers: map[string]http.HandlerFunc{}}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		host, rest, _ := strings.Cut(strings.TrimPrefix(r.URL.Path, "/"), "/")
		r.URL.Path = "/" + rest
		f.mu.Lock()
		f.requests = append(f.requests, host+" "+r.URL.Path)
		h := f.handlers[host]
		f.mu.Unlock()
		if h == nil {
			http.Error(w, "no such host", http.StatusBadGateway)
			return
		}
		h(w, r)
	}))
	t.Cleanup(server.Close)
	local, _ := url.Parse(server.URL)
	testRewrite = func(u *url.URL) *url.URL {
		c := *u
		c.Scheme, c.Host = "http", local.Host
		c.Path = "/" + u.Hostname() + u.Path
		c.RawPath = ""
		return &c
	}
	t.Cleanup(func() { testRewrite = nil })
	sharedAlbumBases = sync.Map{}
	cmmShares = sync.Map{}
	googleAlbums = sync.Map{}
	return f
}

func (f *fakeServices) handle(host string, h http.HandlerFunc) {
	f.mu.Lock()
	f.handlers[host] = h
	f.mu.Unlock()
}

func (f *fakeServices) count(prefix string) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	n := 0
	for _, r := range f.requests {
		if strings.HasPrefix(r, prefix) {
			n++
		}
	}
	return n
}

func readJSON(t *testing.T, r *http.Request) map[string]any {
	t.Helper()
	var v map[string]any
	if err := json.NewDecoder(r.Body).Decode(&v); err != nil {
		t.Errorf("request body: %v", err)
	}
	return v
}

func fetched(t *testing.T, dir, name string) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(dir, name))
	if err != nil {
		t.Fatalf("%s: %v", name, err)
	}
	return string(b)
}

var albumJPEG = "\xff\xd8\xff\xe0 a photo"

func TestAlbumKinds(t *testing.T) {
	for raw, want := range map[string]string{
		"https://photos.app.goo.gl/AbCdEf123":                                                          "google_photos",
		"https://photos.google.com/share/AF1QipAbcdefghij?key=Zm9vYmFyYmF6cXV4":                        "google_photos",
		"https://photos.google.com/u/1/share/AF1QipAbcdefghij?key=Zm9vYmFyYmF6cXV4":                    "google_photos",
		"https://photos.google.com/share/AF1QipAbcdefghij/photo/AF1QipZyxwvutsrq?key=Zm9vYmFyYmF6cXV4": "google_photos",
		"https://photos.google.com/album/AF1QipAbcdefghij":                                             "", // Private: needs sign-in.
		"https://www.icloud.com/sharedalbum/#B1e5ZhN2vMlt0Z":                                           "icloud_shared_album",
		"https://www.icloud.com/sharedalbum/en-us/#B1e5ZhN2vMlt0Z":                                     "icloud_shared_album",
		"https://share.icloud.com/photos/0AziOmDe1WNzvXgu_t4uOStgg":                                    "icloud_link",
		"https://www.icloud.com/photos/#0AziOmDe1WNzvXgu_t4uOStgg":                                     "icloud_link",
		"https://photos.icloud.com/shared/album/0bdZYPjRYBpqLBb8g0O5jkHOw":                             "icloud_link",
		"https://photos.icloud.com/photos":                                                             "",
		"https://www.icloud.com/iclouddrive/0abc#file":                                                 "",
		"https://www.dropbox.com/s/abc/IMG_1.JPG":                                                      "",
		"https://example.com/photo.jpg":                                                                "",
	} {
		u, _ := url.Parse(raw)
		if got := albumKind(u); got != want {
			t.Errorf("%s: %q, want %q", raw, got, want)
		}
	}
	if _, err := ExpandLink(context.Background(), "https://example.com/photo.jpg"); !errors.Is(err, ErrNotAlbum) {
		t.Fatalf("file link: %v", err)
	}
	if sharedAlbumPartition("B1e5ZhN2vMlt0Z") != 102 || sharedAlbumPartition("A2bcdefghijk") != 2 {
		t.Fatal("partition")
	}
}

func TestGooglePhotosAlbum(t *testing.T) {
	f := newFakeServices(t)
	const album, key = "AF1QipAlbumKey0123456789", "S2V5Rm9yVGhlQWxidW0"
	share := "https://photos.google.com/share/" + album + "?key=" + key
	f.handle("photos.app.goo.gl", func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/short":
			if r.URL.Query().Get("_imcp") == "" {
				io.WriteString(w, "<html>open in the app</html>") // What browsers get.
				return
			}
			http.Redirect(w, r, share, http.StatusFound)
		case "/evil":
			http.Redirect(w, r, "https://evil.example/share/"+album+"?key="+key, http.StatusFound)
		default:
			http.NotFound(w, r)
		}
	})
	item := func(id, path string, ms int64, video bool) []any {
		meta := map[string]any{"15": 15110}
		if video {
			meta["76647426"] = []any{12000}
		}
		return []any{id, []any{"https://lh3.googleusercontent.com/pw/" + path, 4000, 3000}, ms, "dedup", 0, ms, nil, nil, 2, meta}
	}
	pages := map[string][]any{
		"":      {nil, []any{item("AF1QipPhoto000001", "photo1", 1700000000000, false), item("AF1QipVideo000002", "video2", 1700000100000, true)}, "page2", []any{album, "Trip  to\nRome"}},
		"page2": {nil, []any{item("AF1QipPhoto000003", "photo3", 1700000200000, false), item("AF1QipPhoto000001", "photo1", 1700000000000, false)}, ""},
	}
	gone := false
	f.handle("photos.google.com", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/_/PhotosUi/data/batchexecute" || r.URL.Query().Get("rpcids") != "snAcKc" || r.Method != "POST" {
			http.NotFound(w, r)
			return
		}
		r.ParseForm()
		var envelope [][][]any
		if err := json.Unmarshal([]byte(r.PostForm.Get("f.req")), &envelope); err != nil {
			t.Errorf("f.req: %v", err)
			return
		}
		var inner []any
		json.Unmarshal([]byte(envelope[0][0][1].(string)), &inner)
		if inner[0] != album || inner[3] != key {
			t.Errorf("snAcKc request %v", inner)
		}
		token, _ := inner[1].(string)
		var payload any
		if !gone {
			b, _ := json.Marshal(pages[token])
			payload = string(b)
		}
		reply, _ := json.Marshal([]any{[]any{"wrb.fr", "snAcKc", payload, nil, nil, nil, "generic"}, []any{"di", 30}})
		fmt.Fprintf(w, ")]}'\n\n%s\n", reply)
	})
	f.handle("lh3.googleusercontent.com", func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/pw/photo1=d":
			w.Header().Set("Content-Disposition", `attachment;filename="%E7%84%A1%E9%A1%8C.jpg"`)
			w.Header().Set("Content-Type", "image/jpeg")
			io.WriteString(w, albumJPEG)
		case "/pw/video2=dv":
			w.Header().Set("Content-Disposition", `attachment;filename="VID_2.mp4"`)
			w.Header().Set("Content-Type", "video/mp4")
			io.WriteString(w, "\x00\x00\x00\x18ftypmp42 a video")
		default:
			http.NotFound(w, r)
		}
	})
	ctx := context.Background()
	got, err := ExpandLink(ctx, "https://photos.app.goo.gl/short")
	if err != nil {
		t.Fatal(err)
	}
	if got.Kind != "google_photos" || got.Title != "Trip to Rome" || got.Reduced || len(got.Items) != 3 {
		t.Fatalf("album %+v", got)
	}
	if !got.Items[1].Video || got.Items[0].Video || got.Items[0].Date != 1700000000 || got.Items[2].Date != 1700000200 {
		t.Fatalf("items %+v", got.Items)
	}
	dir := t.TempDir()
	info, err := FetchAlbumItem(ctx, "https://photos.app.goo.gl/short", got.Items[0].Ref, dir, 0, nil)
	if err != nil || info.Name != "無題.jpg" || fetched(t, dir, info.Name) != albumJPEG {
		t.Fatalf("photo %+v %v", info, err)
	}
	info, err = FetchAlbumItem(ctx, "https://photos.app.goo.gl/short", got.Items[1].Ref, dir, 0, nil)
	if err != nil || info.Name != "VID_2.mp4" {
		t.Fatalf("video %+v %v", info, err)
	}
	// One photo of an album.
	one, err := ExpandLink(ctx, "https://photos.google.com/share/"+album+"/photo/AF1QipPhoto000003?key="+key)
	if err != nil || len(one.Items) != 1 || one.Items[0].Ref != "p:AF1QipPhoto000003:https://lh3.googleusercontent.com/pw/photo3" {
		t.Fatalf("one photo %+v %v", one, err)
	}
	// Refs only reach Google's photo servers.
	for _, ref := range []string{"p:AF1QipPhoto000001:https://evil.example/pw/x", "p:AF1QipPhoto000001:http://lh3.googleusercontent.com/pw/x",
		"x:AF1QipPhoto000001:https://lh3.googleusercontent.com/pw/x", "p:AF1QipPhoto000001:https://lh3.googleusercontent.com/pw/x=s0",
		"p:https://lh3.googleusercontent.com/pw/x", "p:bad id:https://lh3.googleusercontent.com/pw/x"} {
		if _, err := FetchAlbumItem(ctx, share, ref, dir, 0, nil); !errors.Is(err, ErrInvalid) {
			t.Errorf("ref %s: %v", ref, err)
		}
	}
	// A photo URL that ran out: the album is listed again for a new one.
	expired := "p:AF1QipPhoto000001:https://lh3.googleusercontent.com/pw/expired"
	info, err = FetchAlbumItem(ctx, "https://photos.app.goo.gl/short", expired, t.TempDir(), 0, nil)
	if err != nil || info.Name != "無題.jpg" {
		t.Fatalf("refreshed URL %+v %v", info, err)
	}
	if _, err := FetchAlbumItem(ctx, "https://photos.app.goo.gl/short", "p:AF1QipGone00000001:https://lh3.googleusercontent.com/pw/expired", t.TempDir(), 0, nil); !errors.Is(err, ErrNotFound) {
		t.Fatalf("removed photo: %v", err)
	}
	if _, err := ExpandLink(ctx, "https://photos.app.goo.gl/missing"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing short link: %v", err)
	}
	if _, err := ExpandLink(ctx, "https://photos.app.goo.gl/evil"); !errors.Is(err, ErrUnsupportedLink) {
		t.Fatalf("redirect elsewhere: %v", err)
	}
	gone = true
	if _, err := ExpandLink(ctx, share); !errors.Is(err, ErrNotFound) {
		t.Fatalf("deleted album: %v", err)
	}
}

func TestICloudSharedAlbum(t *testing.T) {
	f := newFakeServices(t)
	const token = "B1e5ZhN2vMlt0Z"
	f.handle("p102-sharedstreams.icloud.com", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(330)
		io.WriteString(w, `{"X-Apple-MMe-Host":"p05-sharedstreams.icloud.com"}`)
	})
	removed := false
	f.handle("p05-sharedstreams.icloud.com", func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/" + token + "/sharedstreams/webstream":
			if v := readJSON(t, r); v["streamCtag"] != nil {
				t.Errorf("webstream body %v", v)
			}
			io.WriteString(w, `{"streamName":"Family","photos":[
			 {"photoGuid":"G-1","dateCreated":"2024-11-03T14:53:30Z","derivatives":{
			   "342":{"checksum":"small1","fileSize":"77429"},"2049":{"checksum":"big1","fileSize":"803878"}}},
			 {"photoGuid":"G-2","mediaAssetType":"video","dateCreated":"2024-11-04T10:00:00Z","derivatives":{
			   "PosterFrame":{"checksum":"poster2","fileSize":"99999999"},"360p":{"checksum":"v360","fileSize":"1002615"},"720p":{"checksum":"v720","fileSize":"3155834"}}},
			 {"photoGuid":"G-3","derivatives":{}}]}`)
		case "/" + token + "/sharedstreams/webasseturls":
			v := readJSON(t, r)
			guids, _ := v["photoGuids"].([]any)
			if len(guids) != 1 {
				t.Errorf("webasseturls %v", v)
			}
			items := map[string]any{}
			switch {
			case removed:
			case guids[0] == "G-1":
				items["big1"] = map[string]string{"url_location": "cvws.icloud-content.com", "url_path": "/S/AAA/IMG_1305.JPG?o=x"}
				items["small1"] = map[string]string{"url_location": "cvws.icloud-content.com", "url_path": "/S/BBB/IMG_1305.JPG?o=y"}
			case guids[0] == "G-2":
				items["v720"] = map[string]string{"url_location": "evil.example", "url_path": "/S/CCC/IMG_1306.MP4"}
			}
			json.NewEncoder(w).Encode(map[string]any{"items": items})
		default:
			http.NotFound(w, r)
		}
	})
	f.handle("cvws.icloud-content.com", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/S/AAA/IMG_1305.JPG" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "image/jpeg")
		io.WriteString(w, albumJPEG)
	})
	ctx := context.Background()
	link := "https://www.icloud.com/sharedalbum/#" + token
	album, err := ExpandLink(ctx, link)
	if err != nil {
		t.Fatal(err)
	}
	if album.Kind != "icloud_shared_album" || album.Title != "Family" || !album.Reduced || len(album.Items) != 2 {
		t.Fatalf("album %+v", album)
	}
	if album.Items[0].Ref != "G-1/big1" || album.Items[0].Size != 803878 || album.Items[0].Date != 1730645610 ||
		album.Items[1].Ref != "G-2/v720" || !album.Items[1].Video {
		t.Fatalf("items %+v", album.Items)
	}
	dir := t.TempDir()
	info, err := FetchAlbumItem(ctx, link, album.Items[0].Ref, dir, 0, nil)
	if err != nil || info.Name != "IMG_1305.JPG" || fetched(t, dir, info.Name) != albumJPEG {
		t.Fatalf("fetch %+v %v", info, err)
	}
	// The partition the server named is remembered.
	if n := f.count("p102-"); n != 1 {
		t.Fatalf("partition redirects %d", n)
	}
	if _, err := FetchAlbumItem(ctx, link, album.Items[1].Ref, dir, 0, nil); !errors.Is(err, ErrServer) {
		t.Fatalf("download elsewhere: %v", err)
	}
	removed = true
	if _, err := FetchAlbumItem(ctx, link, album.Items[0].Ref, dir, 0, nil); !errors.Is(err, ErrNotFound) {
		t.Fatalf("removed item: %v", err)
	}
	if _, err := FetchAlbumItem(ctx, link, "no-slash", dir, 0, nil); !errors.Is(err, ErrInvalid) {
		t.Fatalf("bad ref: %v", err)
	}
	// A redirect to a host that is not iCloud's.
	sharedAlbumBases = sync.Map{}
	f.handle("p102-sharedstreams.icloud.com", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(330)
		io.WriteString(w, `{"X-Apple-MMe-Host":"evil.example"}`)
	})
	if _, err := ExpandLink(ctx, link); !errors.Is(err, ErrServer) {
		t.Fatalf("bad partition: %v", err)
	}
	f.handle("p102-sharedstreams.icloud.com", func(w http.ResponseWriter, r *http.Request) { http.NotFound(w, r) })
	if _, err := ExpandLink(ctx, link); !errors.Is(err, ErrNotFound) {
		t.Fatalf("deleted album: %v", err)
	}
	if _, err := ExpandLink(ctx, "https://www.icloud.com/sharedalbum/#bad!"); !errors.Is(err, ErrUnsupportedLink) {
		t.Fatalf("bad token: %v", err)
	}
}

func b64(s string) string { return base64.StdEncoding.EncodeToString([]byte(s)) }

func TestICloudLink(t *testing.T) {
	f := newFakeServices(t)
	const guid = "0AziOmDe1WNzvXgu_t4uOStgg"
	resolveMode := "ok"
	resolves := 0
	f.handle("ckdatabasews.icloud.com", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/database/1/com.apple.photos.cloud/production/public/records/resolve" {
			http.NotFound(w, r)
			return
		}
		v := readJSON(t, r)
		if fmt.Sprint(v["shortGUIDs"]) != "[map[value:"+guid+"]]" {
			t.Errorf("resolve body %v", v)
		}
		resolves++
		switch resolveMode {
		case "expired":
			io.WriteString(w, `{"results":[{"shortGUID":{"value":"x"},"reason":"Share not found","serverErrorCode":"NOT_FOUND"}]}`)
		case "private":
			io.WriteString(w, `{"results":[{"zoneID":{"zoneName":"CMM-1"},"databaseScope":"SHARED","requireAppleLogin":true}]}`)
		default:
			fmt.Fprintf(w, `{"results":[{"containerIdentifier":"com.apple.photos.cloud","databaseScope":"SHARED",
			  "zoneID":{"zoneName":"CMM-ABC","ownerRecordName":"_owner","zoneType":"REGULAR_CUSTOM_ZONE"},
			  "rootRecord":{"recordName":"root","recordType":"CMMRoot","fields":{"assetCount":{"value":3,"type":"INT64"}}},
			  "share":{"recordName":"share","recordType":"cloudkit.share","fields":{"cloudkit.title":{"value":"Beach day","type":"STRING"}}},
			  "anonymousPublicAccess":{"token":"tok-%d","tokenTTL":3600,"databasePartition":"https://p46-ckdatabasews.icloud.com:443","resolvedPartitionNumber":46}}]}`, resolves)
		}
	})
	master := func(name, file, itemType string, live bool) map[string]any {
		fields := map[string]any{
			"filenameEnc":         map[string]any{"value": b64(file), "type": "ENCRYPTED_BYTES"},
			"itemType":            map[string]any{"value": itemType, "type": "STRING"},
			"resOriginalFileType": map[string]any{"value": itemType, "type": "STRING"},
			"resOriginalRes":      map[string]any{"value": map[string]any{"downloadURL": "https://cvws.icloud-content.com/B/" + name + "/${f}?o=1", "size": 100, "fileChecksum": "c"}, "type": "ASSETID"},
		}
		if live {
			fields["resOriginalVidComplRes"] = map[string]any{"value": map[string]any{"downloadURL": "https://cvws.icloud-content.com/B/" + name + "-live/${f}?o=2", "size": 50}, "type": "ASSETID"}
		}
		return map[string]any{"recordName": name, "recordType": "CPLMaster", "fields": fields}
	}
	asset := func(name, masterName string, ms int64) map[string]any {
		return map[string]any{"recordName": name, "recordType": "CPLAsset", "fields": map[string]any{
			"masterRef": map[string]any{"value": map[string]any{"recordName": masterName}, "type": "REFERENCE"},
			"assetDate": map[string]any{"value": ms, "type": "TIMESTAMP"}}}
	}
	masters := map[string]map[string]any{
		"M1": master("M1", "IMG_0001.HEIC", "public.heic", true),
		"M2": master("M2", "IMG_0002.MOV", "com.apple.quicktime-movie", false),
		"M3": master("M3", "IMG_0003.JPG", "public.albumJPEG", false),
	}
	failLookups := 0
	f.handle("p46-ckdatabasews.icloud.com", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		if q.Get("publicAccessAuthToken") == "" || q.Get("remapEnums") != "true" {
			t.Errorf("query %v", q)
		}
		v := readJSON(t, r)
		if z, _ := v["zoneID"].(map[string]any); z["zoneName"] != "CMM-ABC" || z["ownerRecordName"] != "_owner" {
			t.Errorf("zone %v", v["zoneID"])
		}
		switch r.URL.Path {
		case "/database/1/com.apple.photos.cloud/production/shared/records/query":
			query := v["query"].(map[string]any)
			if query["recordType"] != "CPLAssetAndMasterByAssetDateWithoutHiddenOrDeleted" {
				t.Errorf("record type %v", query["recordType"])
			}
			rank := -1.0
			for _, f := range query["filterBy"].([]any) {
				f := f.(map[string]any)
				if f["fieldName"] == "startRank" {
					rank = f["fieldValue"].(map[string]any)["value"].(float64)
				}
			}
			var records []any
			switch rank {
			case 0:
				records = []any{asset("A1", "M1", 1700000000123), masters["M1"], asset("A2", "M2", 1700000100000), masters["M2"]}
			case 2:
				records = []any{asset("A3", "M3", 1700000200000), masters["M3"]}
			default:
				t.Errorf("rank %v", rank)
			}
			json.NewEncoder(w).Encode(map[string]any{"records": records})
		case "/database/1/com.apple.photos.cloud/production/shared/records/lookup":
			if failLookups > 0 {
				failLookups--
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			name := v["records"].([]any)[0].(map[string]any)["recordName"].(string)
			m, ok := masters[name]
			if !ok {
				json.NewEncoder(w).Encode(map[string]any{"records": []any{map[string]any{"recordName": name, "serverErrorCode": "NOT_FOUND"}}})
				return
			}
			json.NewEncoder(w).Encode(map[string]any{"records": []any{m}})
		default:
			http.NotFound(w, r)
		}
	})
	f.handle("cvws.icloud-content.com", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/octet-stream")
		switch r.URL.Path {
		case "/B/M1/IMG_0001.HEIC":
			io.WriteString(w, "heic-still")
		case "/B/M1-live/IMG_0001.MOV":
			io.WriteString(w, "live-video")
		case "/B/M2/IMG_0002.MOV":
			io.WriteString(w, "a-movie")
		default:
			http.NotFound(w, r)
		}
	})
	ctx := context.Background()
	link := "https://share.icloud.com/photos/" + guid
	album, err := ExpandLink(ctx, link)
	if err != nil {
		t.Fatal(err)
	}
	if album.Kind != "icloud_link" || album.Title != "Beach day" || album.Reduced || len(album.Items) != 3 {
		t.Fatalf("album %+v", album)
	}
	if a := album.Items[0]; a.Ref != "M1" || a.Name != "IMG_0001.HEIC" || a.Size != 150 || a.Date != 1700000000 || a.Video {
		t.Fatalf("live photo %+v", a)
	}
	if !album.Items[1].Video || album.Items[2].Name != "IMG_0003.JPG" {
		t.Fatalf("items %+v", album.Items)
	}
	dir := t.TempDir()
	info, err := FetchAlbumItem(ctx, link, "M1", dir, 0, nil)
	if err != nil || info.Name != "IMG_0001.HEIC" || info.Pair != "IMG_0001.MOV" ||
		fetched(t, dir, info.Name) != "heic-still" || fetched(t, dir, info.Pair) != "live-video" {
		t.Fatalf("live photo %+v %v", info, err)
	}
	// No room for the video: the still alone.
	dir = t.TempDir()
	if info, err := FetchAlbumItem(ctx, link, "M1", dir, int64(len("heic-still")), nil); err != nil || info.Pair != "" {
		t.Fatalf("still only %+v %v", info, err)
	}
	info, err = FetchAlbumItem(ctx, "https://www.icloud.com/photos/#"+guid, "M2", t.TempDir(), 0, nil)
	if err != nil || info.Name != "IMG_0002.MOV" || info.Pair != "" {
		t.Fatalf("video %+v %v", info, err)
	}
	// A token that ran out: the link is resolved again.
	before := resolves
	failLookups = 1
	if _, err := FetchAlbumItem(ctx, link, "M2", t.TempDir(), 0, nil); err != nil || resolves != before+1 {
		t.Fatalf("new token: %v %d", err, resolves-before)
	}
	if _, err := FetchAlbumItem(ctx, link, "M9", t.TempDir(), 0, nil); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing item: %v", err)
	}
	resolveMode = "expired"
	if _, err := ExpandLink(ctx, link); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expired: %v", err)
	}
	resolveMode = "private"
	if _, err := ExpandLink(ctx, link); !errors.Is(err, ErrAuth) {
		t.Fatalf("private: %v", err)
	}
}

func TestPercentEncodedFilename(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Disposition", `attachment;filename="caf%C3%A9 100%.jpg"`)
		w.Header().Set("Content-Type", "image/jpeg")
		w.Write(bytes.Repeat([]byte{0xff}, 10))
	}))
	defer server.Close()
	dir := t.TempDir()
	info, err := Link(context.Background(), server.URL+"/x", dir, 0, nil)
	// "100%." is not an escape, so the name is kept as sent.
	if err != nil || info.Name != "caf%C3%A9 100%.jpg" {
		t.Fatalf("%+v %v", info, err)
	}
}

func TestAlbumTruncated(t *testing.T) {
	f := newFakeServices(t)
	f.handle("photos.google.com", func(w http.ResponseWriter, r *http.Request) {
		r.ParseForm()
		var envelope [][][]any
		json.Unmarshal([]byte(r.PostForm.Get("f.req")), &envelope)
		var inner []any
		json.Unmarshal([]byte(envelope[0][0][1].(string)), &inner)
		start := 0
		if token, ok := inner[1].(string); ok {
			fmt.Sscan(token, &start)
		}
		var items []any
		for i := start; i < start+300; i++ { // An endless album.
			items = append(items, []any{fmt.Sprintf("AF1QipItem%08d", i), []any{fmt.Sprintf("https://lh3.googleusercontent.com/pw/i%d", i)}, 1700000000000})
		}
		payload, _ := json.Marshal([]any{nil, items, fmt.Sprint(start + 300)})
		b, _ := json.Marshal([]any{[]any{"wrb.fr", "snAcKc", string(payload)}})
		fmt.Fprintf(w, ")]}'\n%s", b)
	})
	album, err := ExpandLink(context.Background(), "https://photos.google.com/share/AF1QipAlbum0000001?key=S2V5S2V5S2V5S2V5")
	if err != nil || len(album.Items) != MaxAlbumItems || !album.Truncated {
		t.Fatalf("%d items, truncated %v, %v", len(album.Items), album != nil && album.Truncated, err)
	}
}

// The newer iCloud Shared Albums (photos.icloud.com/shared/album/GUID) resolve to a
// SharedCollection zone read like an iCloud Link; record names may hold "+" and "/".
func TestICloudSharedCollection(t *testing.T) {
	f := newFakeServices(t)
	const guid = "0bdZYPjRYBpqLBb8g0O5jkHOw"
	f.handle("ckdatabasews.icloud.com", func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, `{"results":[{"containerIdentifier":"com.apple.photos.cloud","databaseScope":"SHARED",
		  "zoneID":{"zoneName":"SharedCollection-BD74E994","ownerRecordName":"_owner","zoneType":"REGULAR_CUSTOM_ZONE"},
		  "share":{"recordName":"cloudkit.zoneshare","recordType":"cloudkit.share","fields":{"cloudkit.title":{"value":"Trip","type":"STRING"}}},
		  "anonymousPublicAccess":{"token":"tok","tokenTTL":1200000,"databasePartition":"https://p120-ckdatabasews.icloud.com:443","resolvedPartitionNumber":120}}]}`)
	})
	names := []string{"AbChR98f1g67IiUezKDZyoe+BGus", "AQzgdXj+4h+F9FdV8F8C/EPKL5VQ"}
	master := func(name, file string) map[string]any {
		return map[string]any{"recordName": name, "recordType": "CPLMaster", "fields": map[string]any{
			"filenameEnc":    map[string]any{"value": b64(file), "type": "ENCRYPTED_BYTES"},
			"resOriginalRes": map[string]any{"value": map[string]any{"downloadURL": "https://cvws.icloud-content.com/B/x/${f}", "size": 10}}}}
	}
	f.handle("p120-ckdatabasews.icloud.com", func(w http.ResponseWriter, r *http.Request) {
		v := readJSON(t, r)
		records := []any{}
		if strings.HasSuffix(r.URL.Path, "/records/query") {
			rank := v["query"].(map[string]any)["filterBy"].([]any)[1].(map[string]any)["fieldValue"].(map[string]any)["value"].(float64)
			if rank == 0 { // Masters first, then their assets, as iCloud sends them.
				for i, n := range names {
					records = append(records, master(n, fmt.Sprintf("IMG_%d.PNG", i)))
				}
				for i, n := range names {
					records = append(records, map[string]any{"recordName": fmt.Sprint("asset-", i), "recordType": "CPLAsset", "fields": map[string]any{
						"masterRef": map[string]any{"value": map[string]any{"recordName": n}}}})
				}
			}
		} else {
			name := v["records"].([]any)[0].(map[string]any)["recordName"].(string)
			records = append(records, master(name, "IMG_1.PNG"))
		}
		json.NewEncoder(w).Encode(map[string]any{"records": records})
	})
	f.handle("cvws.icloud-content.com", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/png")
		io.WriteString(w, "\x89PNG\r\n\x1a\n12")
	})
	link := "https://photos.icloud.com/shared/album/" + guid
	album, err := ExpandLink(context.Background(), link)
	if err != nil || album.Title != "Trip" || len(album.Items) != 2 || album.Items[1].Ref != names[1] || album.Items[1].Name != "IMG_1.PNG" {
		t.Fatalf("album %+v %v", album, err)
	}
	info, err := FetchAlbumItem(context.Background(), link, names[1], t.TempDir(), 0, nil)
	if err != nil || info.Name != "IMG_1.PNG" || info.Size != 10 {
		t.Fatalf("fetch %+v %v", info, err)
	}
	// The token is kept for its 20 minutes (tokenTTL is in milliseconds), at most 15.
	v, _ := cmmShares.Load(guid)
	if left := time.Until(v.(*cmmShare).expires); left < 10*time.Minute {
		t.Fatalf("token kept for %v", left)
	}
}

// largeICloudAlbum serves an iCloud Shared Album (SharedCollection zone) of n items in
// pages of 100, whose token is refused once after expireAfter pages.
func largeICloudAlbum(t *testing.T, n, expireAfter int) (*fakeServices, *int) {
	f := newFakeServices(t)
	resolves := 0
	f.handle("ckdatabasews.icloud.com", func(w http.ResponseWriter, r *http.Request) {
		resolves++
		fmt.Fprintf(w, `{"results":[{"containerIdentifier":"com.apple.photos.cloud","databaseScope":"SHARED",
		  "zoneID":{"zoneName":"SharedCollection-BIG","ownerRecordName":"_owner"},
		  "anonymousPublicAccess":{"token":"tok-%d","tokenTTL":1200000,"databasePartition":"https://p120-ckdatabasews.icloud.com:443"}}]}`, resolves)
	})
	var mu sync.Mutex
	pages := 0
	f.handle("p120-ckdatabasews.icloud.com", func(w http.ResponseWriter, r *http.Request) {
		v := readJSON(t, r)
		mu.Lock()
		pages++
		expired := pages == expireAfter+1 && r.URL.Query().Get("publicAccessAuthToken") == "tok-1"
		mu.Unlock()
		if expired {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		rank := int(v["query"].(map[string]any)["filterBy"].([]any)[1].(map[string]any)["fieldValue"].(map[string]any)["value"].(float64))
		records := []any{}
		for i := rank; i < rank+100 && i < n; i++ {
			name := fmt.Sprintf("M%06d", i)
			records = append(records, map[string]any{"recordName": name, "recordType": "CPLMaster", "fields": map[string]any{
				"filenameEnc":    map[string]any{"value": b64(fmt.Sprintf("IMG_%06d.JPG", i)), "type": "ENCRYPTED_BYTES"},
				"resOriginalRes": map[string]any{"value": map[string]any{"downloadURL": "https://cvws.icloud-content.com/B/x/${f}", "size": 10}}}},
				map[string]any{"recordName": fmt.Sprint("A", i), "recordType": "CPLAsset", "fields": map[string]any{
					"masterRef": map[string]any{"value": map[string]any{"recordName": name}}}})
		}
		json.NewEncoder(w).Encode(map[string]any{"records": records})
	})
	return f, &resolves
}

// Albums larger than the old 20,000-item cap are read whole, the token is renewed when
// it runs out during a long reading, and the items found are reported as they come.
func TestLargeAlbumNotCut(t *testing.T) {
	const n = 25000
	_, resolves := largeICloudAlbum(t, n, 120)
	var reports []int
	album, err := ExpandLinkProgress(context.Background(), "https://photos.icloud.com/shared/album/0bdZYPjRYBpqLBb8g0O5jkHOw", func(found int) {
		reports = append(reports, found)
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(album.Items) != n || album.Truncated || album.Items[n-1].Ref != fmt.Sprintf("M%06d", n-1) {
		t.Fatalf("%d items, truncated %v", len(album.Items), album.Truncated)
	}
	if *resolves != 2 {
		t.Fatalf("the link was resolved %d times, want 2 (once more after the token ran out)", *resolves)
	}
	if len(reports) < n/100 || reports[0] != 100 || reports[len(reports)-1] != n {
		t.Fatalf("progress reports %d, first %v", len(reports), reports[:min(3, len(reports))])
	}
	for i := 1; i < len(reports); i++ {
		if reports[i] < reports[i-1] {
			t.Fatal("progress went backwards")
		}
	}
}

// A cancelled reading stops between pages.
func TestExpandCancel(t *testing.T) {
	largeICloudAlbum(t, 50000, 1000000)
	ctx, cancel := context.WithCancel(context.Background())
	_, err := ExpandLinkProgress(ctx, "https://photos.icloud.com/shared/album/0bdZYPjRYBpqLBb8g0O5jkHOw", func(found int) {
		if found >= 1000 {
			cancel()
		}
	})
	if !errors.Is(err, context.Canceled) && !errors.Is(Reason(ctx, err), ErrCancelled) {
		t.Fatalf("cancel: %v", err)
	}
}
