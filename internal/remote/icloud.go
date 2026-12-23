package remote

// iCloud Shared Albums (www.icloud.com/sharedalbum/#TOKEN, and the newer
// photos.icloud.com/shared/album/GUID) and iCloud Links (share.icloud.com/photos/GUID),
// through the public endpoints iCloud.com uses for people without an Apple Account.

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"path"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// ---- iCloud Shared Albums ----

var sharedAlbumToken = regexp.MustCompile(`^[A-Za-z0-9]{10,64}$`)

// sharedAlbumBase is the sharedstreams URL of an album.
func sharedAlbumBase(token string) string {
	return fmt.Sprintf("https://p%02d-sharedstreams.icloud.com/%s/sharedstreams", sharedAlbumPartition(token), token)
}

// sharedAlbumPartition is the server partition a token names, as iCloud.com computes
// it: base 62 of the second character ("A..." tokens) or of the second and third.
func sharedAlbumPartition(token string) int {
	const digits = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
	part := token[1:3]
	if token[0] == 'A' {
		part = token[1:2]
	}
	n := 0
	for _, c := range part {
		n = n*62 + strings.IndexRune(digits, c)
	}
	if n < 1 || n > 999 {
		return 23 // The server answers with the right one (330).
	}
	return n
}

func sharedAlbumTokenOf(u *url.URL) (string, error) {
	token := strings.TrimPrefix(u.Fragment, "/")
	if i := strings.IndexAny(token, ";?&/"); i >= 0 {
		token = token[:i]
	}
	if !sharedAlbumToken.MatchString(token) {
		return "", ErrUnsupportedLink
	}
	return token, nil
}

var sharedStreamHost = regexp.MustCompile(`^p[0-9]{1,3}-sharedstreams\.icloud\.com$`)

// sharedAlbumBases remembers the partition the server named for a token.
var sharedAlbumBases sync.Map

type sharedDerivative struct {
	Checksum string `json:"checksum"`
	FileSize string `json:"fileSize"`
	Width    string `json:"width"`
	Height   string `json:"height"`
}

type sharedPhoto struct {
	PhotoGUID   string                      `json:"photoGuid"`
	MediaType   string                      `json:"mediaAssetType"`
	DateCreated string                      `json:"dateCreated"`
	Derivatives map[string]sharedDerivative `json:"derivatives"`
}

type sharedStream struct {
	Host       string        `json:"X-Apple-MMe-Host"`
	StreamName string        `json:"streamName"`
	Photos     []sharedPhoto `json:"photos"`
}

// sharedAlbumCall posts to the album's endpoint, following one partition redirect.
func sharedAlbumCall(ctx context.Context, token, endpoint string, body, out any) error {
	base, _ := sharedAlbumBases.Load(token)
	b, _ := base.(string)
	if b == "" {
		b = sharedAlbumBase(token)
	}
	payload, _ := json.Marshal(body)
	for attempt := 0; attempt < 2; attempt++ {
		target, err := url.Parse(b + "/" + endpoint)
		if err != nil || !sharedStreamHost.MatchString(target.Hostname()) || !trustedHost(target, "icloud.com") {
			return ErrServer
		}
		status, _, data, err := apiCall(ctx, "POST", target.String(), "text/plain", payload, map[string]string{"Origin": "https://www.icloud.com"})
		if err != nil {
			return err
		}
		if status == 330 { // The album lives in another partition.
			var moved sharedStream
			if json.Unmarshal(data, &moved) != nil || !sharedStreamHost.MatchString(moved.Host) {
				return ErrServer
			}
			b = "https://" + moved.Host + "/" + token + "/sharedstreams"
			continue
		}
		if status != 200 {
			return statusReason(status)
		}
		sharedAlbumBases.Store(token, b)
		if json.Unmarshal(data, out) != nil {
			return ErrServer
		}
		return nil
	}
	return ErrServer
}

// bestDerivative is the largest copy the album keeps of an item (never the video's
// poster frame).
func bestDerivative(p sharedPhoto) (sharedDerivative, bool) {
	var best sharedDerivative
	var bestSize int64 = -1
	keys := make([]string, 0, len(p.Derivatives))
	for k := range p.Derivatives {
		keys = append(keys, k)
	}
	sort.Strings(keys) // Same choice every time.
	for _, k := range keys {
		d := p.Derivatives[k]
		if k == "PosterFrame" || d.Checksum == "" {
			continue
		}
		size, _ := strconv.ParseInt(d.FileSize, 10, 64)
		if size > bestSize {
			best, bestSize = d, size
		}
	}
	return best, bestSize >= 0
}

func expandSharedAlbum(ctx context.Context, u *url.URL) (*Album, error) {
	token, err := sharedAlbumTokenOf(u)
	if err != nil {
		return nil, err
	}
	var stream sharedStream
	if err := sharedAlbumCall(ctx, token, "webstream", map[string]any{"streamCtag": nil}, &stream); err != nil {
		return nil, err
	}
	album := &Album{Kind: "icloud_shared_album", Title: cleanTitle(stream.StreamName), Reduced: true, Items: []AlbumItem{}}
	seen := map[string]bool{}
	for _, p := range stream.Photos {
		d, ok := bestDerivative(p)
		if !ok || p.PhotoGUID == "" || seen[p.PhotoGUID] || strings.ContainsAny(p.PhotoGUID+d.Checksum, "/ ") {
			continue
		}
		seen[p.PhotoGUID] = true
		item := AlbumItem{Ref: p.PhotoGUID + "/" + d.Checksum, Video: p.MediaType == "video"}
		item.Size, _ = strconv.ParseInt(d.FileSize, 10, 64)
		if t, err := time.Parse(time.RFC3339, p.DateCreated); err == nil && t.Unix() > 0 {
			item.Date = t.Unix()
		}
		album.Items = append(album.Items, item)
	}
	return album, nil
}

func fetchSharedAlbumItem(ctx context.Context, u *url.URL, ref, dir string, max int64, progress Progress) (Info, error) {
	token, err := sharedAlbumTokenOf(u)
	if err != nil {
		return Info{}, err
	}
	guid, checksum, ok := strings.Cut(ref, "/")
	if !ok || guid == "" || checksum == "" {
		return Info{}, ErrInvalid
	}
	// Download URLs last about an hour, so each item gets a fresh one.
	var assets struct {
		Items map[string]struct {
			Location string `json:"url_location"`
			Path     string `json:"url_path"`
		} `json:"items"`
	}
	if err := sharedAlbumCall(ctx, token, "webasseturls", map[string]any{"photoGuids": []string{guid}}, &assets); err != nil {
		return Info{}, err
	}
	a, ok := assets.Items[checksum]
	if !ok {
		return Info{}, ErrNotFound // Removed from the album since it was listed.
	}
	target, err := url.Parse("https://" + a.Location + a.Path)
	if err != nil || !strings.HasPrefix(a.Path, "/") || !trustedHost(target, "icloud-content.com") {
		return Info{}, ErrServer
	}
	return fetchMedia(ctx, target, dir, max, progress)
}

// ---- iCloud Links ----

var cmmGUID = regexp.MustCompile(`^[0-9A-Za-z_-]{10,64}$`)

// cloudKitBase is the CloudKit web service that resolves links.
const cloudKitBase = "https://ckdatabasews.icloud.com"

const photosContainer = "/database/1/com.apple.photos.cloud/production/"

func cmmGUIDOf(u *url.URL) (string, error) {
	var guid string
	switch strings.ToLower(u.Hostname()) {
	case "share.icloud.com":
		guid = strings.TrimPrefix(u.Path, "/photos/")
	case "photos.icloud.com": // "/shared/album/GUID"
		parts := strings.Split(strings.Trim(u.Path, "/"), "/")
		guid = parts[len(parts)-1]
		if len(parts) < 2 || parts[0] != "shared" {
			guid = ""
		}
	default:
		guid = strings.TrimPrefix(u.Fragment, "/")
	}
	if i := strings.IndexAny(guid, "/?&#"); i >= 0 {
		guid = guid[:i]
	}
	if !cmmGUID.MatchString(guid) {
		return "", ErrUnsupportedLink
	}
	return guid, nil
}

type ckZoneID struct {
	ZoneName        string `json:"zoneName"`
	OwnerRecordName string `json:"ownerRecordName,omitempty"`
	ZoneType        string `json:"zoneType,omitempty"`
}

type ckField struct {
	Value json.RawMessage `json:"value"`
	Type  string          `json:"type,omitempty"`
}

type ckRecord struct {
	RecordName      string             `json:"recordName"`
	RecordType      string             `json:"recordType"`
	Fields          map[string]ckField `json:"fields"`
	ServerErrorCode string             `json:"serverErrorCode"`
}

type ckAsset struct {
	DownloadURL string `json:"downloadURL"`
	Size        int64  `json:"size"`
}

func (r ckRecord) number(name string) int64 {
	f, ok := r.Fields[name]
	if !ok {
		return 0
	}
	var n float64
	if json.Unmarshal(f.Value, &n) != nil {
		return 0
	}
	return int64(n)
}

func (r ckRecord) text(name string) string {
	f, ok := r.Fields[name]
	if !ok {
		return ""
	}
	var s string
	if json.Unmarshal(f.Value, &s) != nil {
		return ""
	}
	if f.Type == "ENCRYPTED_BYTES" || strings.HasSuffix(name, "Enc") {
		b, err := base64.StdEncoding.DecodeString(s)
		if err != nil || !utf8.Valid(b) {
			return ""
		}
		return string(b)
	}
	return s
}

func (r ckRecord) asset(name string) (ckAsset, bool) {
	var a ckAsset
	f, ok := r.Fields[name]
	if !ok || json.Unmarshal(f.Value, &a) != nil || a.DownloadURL == "" {
		return ckAsset{}, false
	}
	return a, true
}

func (r ckRecord) reference(name string) string {
	var ref struct {
		RecordName string `json:"recordName"`
	}
	if f, ok := r.Fields[name]; ok && json.Unmarshal(f.Value, &ref) == nil {
		return ref.RecordName
	}
	return ""
}

// cmmShare is a resolved iCloud Link: where and with which token its records are read.
type cmmShare struct {
	base    string // https://pNN-ckdatabasews.icloud.com:443
	scope   string // "shared", "public" or "private"
	token   string
	zone    ckZoneID
	count   int64
	title   string
	expires time.Time
}

var ckHost = regexp.MustCompile(`^p[0-9]{1,3}-ckdatabasews\.icloud\.com$`)

// cmmShares remembers resolved links for the items' downloads.
var cmmShares sync.Map

func ckErrorReason(code string) error {
	switch code {
	case "NOT_FOUND", "ZONE_NOT_FOUND", "UNKNOWN_ITEM":
		return ErrNotFound
	case "ACCESS_DENIED", "AUTHENTICATION_FAILED", "AUTHENTICATION_REQUIRED", "PERMISSION_FAILURE":
		return ErrAuth
	}
	return ErrServer
}

func resolveCMM(ctx context.Context, guid string, fresh bool) (*cmmShare, error) {
	if !fresh {
		if v, ok := cmmShares.Load(guid); ok {
			if s := v.(*cmmShare); time.Now().Before(s.expires) {
				return s, nil
			}
		}
	}
	var reply struct {
		Results []struct {
			ServerErrorCode       string    `json:"serverErrorCode"`
			RequireAppleLogin     bool      `json:"requireAppleLogin"`
			RootRecord            *ckRecord `json:"rootRecord"`
			Share                 *ckRecord `json:"share"`
			ZoneID                ckZoneID  `json:"zoneID"`
			DatabaseScope         string    `json:"databaseScope"`
			ContainerIdentifier   string    `json:"containerIdentifier"`
			AnonymousPublicAccess *struct {
				Token             string  `json:"token"`
				TokenTTL          float64 `json:"tokenTTL"`
				DatabasePartition string  `json:"databasePartition"`
			} `json:"anonymousPublicAccess"`
		} `json:"results"`
	}
	target := cloudKitBase + photosContainer + "public/records/resolve?remapEnums=true&getCurrentSyncToken=true"
	body := map[string]any{"shortGUIDs": []map[string]string{{"value": guid}}}
	if err := postJSON(ctx, target, "text/plain", body, map[string]string{"Origin": "https://www.icloud.com"}, &reply); err != nil {
		return nil, err
	}
	if len(reply.Results) != 1 {
		return nil, ErrServer
	}
	r := reply.Results[0]
	if r.ServerErrorCode != "" {
		return nil, ckErrorReason(r.ServerErrorCode) // An expired link is NOT_FOUND.
	}
	access := r.AnonymousPublicAccess
	if r.RequireAppleLogin || access == nil || access.Token == "" {
		return nil, ErrAuth // Shared with particular people, not "anyone with the link".
	}
	if r.ContainerIdentifier != "" && r.ContainerIdentifier != "com.apple.photos.cloud" {
		return nil, ErrUnsupportedLink
	}
	base, err := url.Parse(access.DatabasePartition)
	if err != nil || base.Path != "" && base.Path != "/" || !ckHost.MatchString(base.Hostname()) || !trustedHost(base, "icloud.com") {
		return nil, ErrServer
	}
	scope := strings.ToLower(r.DatabaseScope)
	zone := r.ZoneID.ZoneName // CMM-… for iCloud Links, SharedCollection-… for Shared Albums.
	if scope != "shared" && scope != "public" && scope != "private" ||
		!strings.HasPrefix(zone, "CMM") && !strings.HasPrefix(zone, "SharedCollection-") {
		return nil, ErrServer
	}
	// tokenTTL is in milliseconds (1200000 for 20 minutes); a value too small for that
	// would be seconds.
	ttl := time.Duration(access.TokenTTL) * time.Millisecond
	if ttl < time.Minute {
		ttl = time.Duration(access.TokenTTL) * time.Second
	}
	if ttl <= time.Minute || ttl > 15*time.Minute {
		ttl = 15 * time.Minute
	}
	s := &cmmShare{base: strings.TrimSuffix(base.String(), "/"), scope: scope, token: access.Token,
		zone: r.ZoneID, expires: time.Now().Add(ttl - 30*time.Second)}
	if r.RootRecord != nil {
		s.count = r.RootRecord.number("assetCount")
	}
	if r.Share != nil {
		s.title = cleanTitle(r.Share.text("cloudkit.title"))
	}
	cmmShares.Store(guid, s)
	return s, nil
}

// call posts to the link's records endpoint.
func (s *cmmShare) call(ctx context.Context, endpoint string, body map[string]any) ([]ckRecord, error) {
	body["zoneID"] = s.zone
	target := s.base + photosContainer + s.scope + "/records/" + endpoint + "?" + url.Values{
		"remapEnums": {"true"}, "getCurrentSyncToken": {"true"}, "publicAccessAuthToken": {s.token}}.Encode()
	var reply struct {
		Records         []ckRecord `json:"records"`
		ServerErrorCode string     `json:"serverErrorCode"`
	}
	if err := postJSON(ctx, target, "text/plain", body, map[string]string{"Origin": "https://www.icloud.com"}, &reply); err != nil {
		return nil, err
	}
	if reply.ServerErrorCode != "" {
		return nil, ckErrorReason(reply.ServerErrorCode)
	}
	return reply.Records, nil
}

func isVideoType(t string) bool {
	t = strings.ToLower(t)
	return strings.Contains(t, "movie") || strings.Contains(t, "mpeg-4") || strings.Contains(t, "video") ||
		strings.Contains(t, "m4v") || strings.Contains(t, "avi")
}

// cmmPage is the number of photos asked for per query (each comes with its master).
const cmmPage = 100

func expandICloudLink(ctx context.Context, u *url.URL, found func(int)) (*Album, error) {
	guid, err := cmmGUIDOf(u)
	if err != nil {
		return nil, err
	}
	share, err := resolveCMM(ctx, guid, true)
	if err != nil {
		return nil, err
	}
	album := &Album{Kind: "icloud_link", Title: share.title, Items: []AlbumItem{}}
	seen := map[string]bool{}
	for rank := 0; len(album.Items) <= MaxAlbumItems; {
		query := func() map[string]any {
			return map[string]any{
				"query": map[string]any{
					"recordType": "CPLAssetAndMasterByAssetDateWithoutHiddenOrDeleted",
					"filterBy": []map[string]any{
						{"fieldName": "direction", "comparator": "EQUALS", "fieldValue": map[string]any{"value": "ASCENDING", "type": "STRING"}},
						{"fieldName": "startRank", "comparator": "EQUALS", "fieldValue": map[string]any{"value": rank, "type": "INT64"}},
					},
				},
				"resultsLimit": 2 * cmmPage,
			}
		}
		records, err := share.call(ctx, "query", query())
		if errors.Is(err, ErrAuth) {
			// The link's token lasts 20 minutes; a large album takes longer to read.
			if share, err = resolveCMM(ctx, guid, true); err == nil {
				records, err = share.call(ctx, "query", query())
			}
		}
		if err != nil {
			return nil, err
		}
		masters := map[string]ckRecord{}
		assets := 0
		for _, r := range records {
			if r.RecordType == "CPLMaster" {
				masters[r.RecordName] = r
			}
		}
		for _, r := range records {
			if r.RecordType != "CPLAsset" {
				continue
			}
			assets++
			name := r.reference("masterRef")
			m, ok := masters[name]
			// Record names are base64 ("Ab+c/d…"); the ref is only sent back in JSON.
			if !ok || seen[name] || name == "" || len(name) > 255 {
				continue
			}
			original, ok := m.asset("resOriginalRes")
			if !ok {
				continue
			}
			seen[name] = true
			item := AlbumItem{Ref: name, Name: CleanName(m.text("filenameEnc")), Size: original.Size,
				Video: isVideoType(m.text("resOriginalFileType")) || isVideoType(m.text("itemType"))}
			if item.Name == "download" {
				item.Name = ""
			}
			if live, ok := m.asset("resOriginalVidComplRes"); ok && !item.Video {
				item.Size += live.Size
			}
			if ms := r.number("assetDate"); ms > 0 {
				item.Date = ms / 1000
			}
			album.Items = append(album.Items, item)
		}
		found(len(album.Items))
		if assets == 0 {
			break
		}
		rank += assets
		if share.count > 0 && int64(rank) >= share.count {
			break
		}
		if err := ctx.Err(); err != nil {
			return nil, err
		}
	}
	return album, nil
}

// cmmURL is a master's download URL for a file name ("${f}" stands for it).
func cmmURL(a ckAsset, name string) (*url.URL, error) {
	target, err := url.Parse(strings.ReplaceAll(a.DownloadURL, "${f}", url.PathEscape(name)))
	if err != nil || !trustedHost(target, "icloud-content.com", "icloud.com") {
		return nil, ErrServer
	}
	return target, nil
}

func fetchICloudLinkItem(ctx context.Context, u *url.URL, ref, dir string, max int64, progress Progress) (Info, error) {
	guid, err := cmmGUIDOf(u)
	if err != nil {
		return Info{}, err
	}
	var master *ckRecord
	for attempt := 0; attempt < 2 && master == nil; attempt++ {
		share, err := resolveCMM(ctx, guid, attempt > 0)
		if err != nil {
			return Info{}, err
		}
		records, err := share.call(ctx, "lookup", map[string]any{"records": []map[string]string{{"recordName": ref}}})
		if err == ErrAuth && attempt == 0 {
			continue // The token ran out; resolve the link again.
		}
		if err != nil {
			return Info{}, err
		}
		if len(records) != 1 || records[0].RecordName != ref {
			return Info{}, ErrServer
		}
		if records[0].ServerErrorCode != "" {
			return Info{}, ckErrorReason(records[0].ServerErrorCode)
		}
		master = &records[0]
	}
	if master == nil {
		return Info{}, ErrAuth
	}
	original, ok := master.asset("resOriginalRes")
	if !ok {
		return Info{}, ErrNotFound
	}
	name := CleanName(master.text("filenameEnc"))
	if !IsMediaName(name) {
		name = "IMG" + path.Ext(name)
	}
	target, err := cmmURL(original, name)
	if err != nil {
		return Info{}, err
	}
	info, err := fetchMedia(ctx, target, dir, max, progress)
	if err != nil {
		return Info{}, err
	}
	// A Live Photo's video: "IMG_1.HEIC" comes with "IMG_1.MOV".
	if live, ok := master.asset("resOriginalVidComplRes"); ok && !isVideoType(master.text("itemType")) {
		room := max
		if room > 0 {
			room -= info.Size
			if room <= 0 {
				return info, nil // No room for the video: the still alone.
			}
		}
		videoName := strings.TrimSuffix(info.Name, path.Ext(info.Name)) + ".MOV"
		if target, err := cmmURL(live, videoName); err == nil {
			if pair, err := fetchMedia(ctx, target, dir, room, nil); err == nil {
				info.Pair = pair.Name
			} else if ctx.Err() != nil {
				return Info{}, ErrCancelled
			}
		}
	}
	return info, nil
}

// cleanTitle keeps an album title displayable: one line, at most 200 bytes.
func cleanTitle(s string) string {
	s = strings.Join(strings.Fields(s), " ")
	if len(s) > 200 {
		s = s[:200]
		for !utf8.ValidString(s) {
			s = s[:len(s)-1]
		}
	}
	return s
}
