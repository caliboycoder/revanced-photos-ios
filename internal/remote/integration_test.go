package remote

import (
	"bytes"
	"context"
	"crypto/sha1"
	"crypto/sha256"
	"errors"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"testing"
)

// Real servers, when available (not in CI). Each serves a folder with:
//
//	IMG_0001.JPG, notes.txt, 2023/big.mp4 (20 MB), 2023/Trip/été 1.MOV
//
// GS_TEST_SMB="host:port|user|password|share" (for example impacket smbserver.py -smb2support,
// or without -smb2support for SMB1; impacket's SMB1 sign-in accepts any password, so set
// GS_TEST_SMB_ANY_PASSWORD=1 then)
// GS_TEST_WEBDAV="url|user|password" (for example wsgidav with Basic and Digest)
// GS_TEST_SHARE_DIR is the served folder, to compare bytes.
// GS_TEST_SMB_REFUSES="host" is an SMB server (for example an AirPort Time Capsule) that
// must refuse a made-up password with auth_failed.
func realServers(t *testing.T) map[string]struct {
	server Server
	root   string
} {
	out := map[string]struct {
		server Server
		root   string
	}{}
	if v := os.Getenv("GS_TEST_SMB"); v != "" {
		p := strings.Split(v, "|")
		host, port, _ := strings.Cut(p[0], ":")
		n, _ := strconv.Atoi(port)
		out["smb"] = struct {
			server Server
			root   string
		}{Server{Kind: "smb", Host: host, Port: n, User: p[1], Password: p[2]}, "/" + p[3]}
	}
	if v := os.Getenv("GS_TEST_WEBDAV"); v != "" {
		p := strings.Split(v, "|")
		out["webdav"] = struct {
			server Server
			root   string
		}{Server{Kind: "webdav", URL: p[0], User: p[1], Password: p[2]}, "/"}
	}
	if len(out) == 0 {
		t.Skip("no real servers configured")
	}
	return out
}

func TestRealServerRefuses(t *testing.T) {
	host := os.Getenv("GS_TEST_SMB_REFUSES")
	if host == "" {
		t.Skip("no server configured")
	}
	s := Server{Kind: "smb", Host: host, User: "gunshot-test", Password: "not-the-password"}
	for _, p := range []string{"/", "/Data"} {
		if _, err := List(context.Background(), s, p); !errors.Is(err, ErrAuth) {
			t.Fatalf("%s: %v", p, err)
		}
	}
}

func TestRealServers(t *testing.T) {
	share := os.Getenv("GS_TEST_SHARE_DIR")
	ctx := context.Background()
	for kind, c := range realServers(t) {
		t.Run(kind, func(t *testing.T) {
			s, root := c.server, c.root
			if kind == "smb" {
				shares, err := List(ctx, s, "/")
				if err != nil || len(shares) == 0 {
					t.Fatalf("shares: %v %v", shares, err)
				}
				found := false
				for _, e := range shares {
					found = found || (e.Dir && "/"+e.Name == root)
				}
				if !found {
					t.Fatalf("share %s not listed in %v", root, shares)
				}
			}
			entries, err := List(ctx, s, root)
			if err != nil {
				t.Fatal(err)
			}
			var names []string
			for _, e := range entries {
				names = append(names, e.Name+map[bool]string{true: "/"}[e.Dir])
				if e.Name == "IMG_0001.JPG" && (e.Size != 927 || e.Mod == 0) {
					t.Errorf("file entry %+v", e)
				}
			}
			sort.Strings(names)
			if strings.Join(names, ",") != "2023/,IMG_0001.JPG,notes.txt" {
				t.Fatalf("root listing %v", names)
			}
			sub, err := List(ctx, s, root+"/2023/Trip")
			if err != nil || len(sub) != 1 || sub[0].Name != "été 1.MOV" {
				t.Fatalf("nested listing %+v %v", sub, err)
			}
			for _, p := range []string{"IMG_0001.JPG", "2023/Trip/été 1.MOV", "2023/big.mp4"} {
				dir := t.TempDir()
				var calls int
				var last int64
				info, err := Fetch(ctx, s, root+"/"+p, dir, 0, func(done, total int64) { calls++; last = done })
				if err != nil || info.Name != filepath.Base(p) || info.Mod == 0 {
					t.Fatalf("fetch %s: %+v %v", p, info, err)
				}
				got, _ := os.ReadFile(filepath.Join(dir, info.Name))
				if share != "" {
					want, _ := os.ReadFile(filepath.Join(share, p))
					if sha256.Sum256(got) != sha256.Sum256(want) {
						t.Fatalf("%s bytes differ", p)
					}
				}
				if int64(len(got)) != info.Size || last != info.Size || (p == "2023/big.mp4" && calls < 10) {
					t.Fatalf("%s: size %d progress %d calls %d", p, info.Size, last, calls)
				}
			}
			// Ranged reads (thumbnails), several on one kept connection.
			if share != "" {
				want, _ := os.ReadFile(filepath.Join(share, "2023/big.mp4"))
				for _, off := range []int64{0, 12345, int64(len(want)) - 100, int64(len(want))} {
					data, size, err := Read(ctx, s, root+"/2023/big.mp4", off, ReadMax)
					end := off + ReadMax
					if end > int64(len(want)) {
						end = int64(len(want))
					}
					if err != nil || size != int64(len(want)) || !bytes.Equal(data, want[off:end]) {
						t.Fatalf("read at %d: %d bytes of %d, %v", off, len(data), size, err)
					}
				}
				// A large read into a file, as for a whole photo.
				dir := t.TempDir()
				name, n, size, err := ReadToFile(ctx, s, root+"/2023/big.mp4", 1000, ReadFileMax, dir)
				got, _ := os.ReadFile(filepath.Join(dir, name))
				if err != nil || n != ReadFileMax || size != int64(len(want)) || !bytes.Equal(got, want[1000:1000+ReadFileMax]) {
					t.Fatalf("read into a file: %d bytes of %d, %v", n, size, err)
				}
				// Check with Google: the whole file hashed, nothing stored.
				sum, hashed, err := Hash(ctx, s, root+"/2023/big.mp4", nil)
				wantSum := sha1.Sum(want)
				if err != nil || hashed != int64(len(want)) || !bytes.Equal(sum, wantSum[:]) {
					t.Fatalf("hash: %d bytes, %v", hashed, err)
				}
			}
			if _, err := Fetch(ctx, s, root+"/2023/big.mp4", t.TempDir(), 1<<20, nil); !errors.Is(err, ErrNoSpace) {
				t.Fatalf("limit: %v", err)
			}
			if _, err := Fetch(ctx, s, root+"/nope.jpg", t.TempDir(), 0, nil); !errors.Is(err, ErrNotFound) {
				t.Fatalf("missing file: %v", err)
			}
			if _, err := List(ctx, s, root+"/nope"); !errors.Is(err, ErrNotFound) {
				t.Fatalf("missing folder: %v", err)
			}
			bad := s
			bad.Password = "wrong"
			if _, err := List(ctx, bad, root); !errors.Is(err, ErrAuth) && !(kind == "smb" && os.Getenv("GS_TEST_SMB_ANY_PASSWORD") == "1") {
				t.Fatalf("wrong password: %v", err)
			}
			cancelled, cancel := context.WithCancel(ctx)
			progress := func(done, total int64) {
				if done > 1<<20 {
					cancel()
				}
			}
			dir := t.TempDir()
			if _, err := Fetch(cancelled, s, root+"/2023/big.mp4", dir, 0, progress); !errors.Is(err, ErrCancelled) {
				t.Fatalf("cancel: %v", err)
			}
			if left, _ := os.ReadDir(dir); len(left) != 0 {
				t.Fatal("partial file kept after cancel")
			}
		})
	}
}
