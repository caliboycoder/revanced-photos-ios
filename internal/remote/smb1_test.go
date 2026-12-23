package remote

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"math/rand"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"
)

func unhex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(strings.ReplaceAll(s, " ", ""))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// The examples of MS-NLMP 4.2.2 (NTLMv1) and 4.2.4 (NTLMv2).
func TestNTLMVectors(t *testing.T) {
	server := unhex(t, "0123456789abcdef")
	client := unhex(t, "aaaaaaaaaaaaaaaa")
	if got := hex.EncodeToString(ntowfv1("Password")); got != "a4f49c406510bdcab6824ee7c30fd852" {
		t.Fatalf("NTOWFv1 %s", got)
	}
	if got := hex.EncodeToString(ntlmv1(ntowfv1("Password"), server)); got != "67c43011f30298a2ad35ece64f16331c44bdbed927841f94" {
		t.Fatalf("NTLMv1 %s", got)
	}
	key := ntowfv2("User", "Password", "Domain")
	if got := hex.EncodeToString(key); got != "0c868a403bfd7a93a3001ef22ef02e3f" {
		t.Fatalf("NTOWFv2 %s", got)
	}
	if got := hex.EncodeToString(lmv2(key, server, client)); got != "86c35097ac9cec102554764a57cccc19aaaaaaaaaaaaaaaa" {
		t.Fatalf("LMv2 %s", got)
	}
	// AV pairs of 4.2.4: MsvAvNbDomainName "Domain", MsvAvNbComputerName "Server", MsvAvEOL.
	info := append([]byte{2, 0, 12, 0}, utf16le("Domain")...)
	info = append(info, 1, 0, 12, 0)
	info = append(info, utf16le("Server")...)
	info = append(info, 0, 0, 0, 0)
	if got := hex.EncodeToString(ntlmv2(key, server, client, 0, info)[:16]); got != "68cd0ab851e51c96aabc927bebef6a1c" {
		t.Fatalf("NTProofStr %s", got)
	}
}

func TestFiletime(t *testing.T) {
	want := time.Date(2023, 7, 14, 10, 30, 0, 0, time.UTC).Unix()
	if got := unixTime(uint64(want)*10000000 + 116444736000000000); got != want {
		t.Fatalf("unixTime %d", got)
	}
	if unixTime(0) != 0 || unixTime(1<<63) != 0 {
		t.Fatal("unset times")
	}
}

// fakeSMB1 is an SMB1-only server with one share, "Photos", for the client's tests.
type fakeSMB1 struct {
	password string
	acceptV2 bool // Otherwise NTLMv2 is refused, as by the Time Capsule.
	guestV2  bool // NTLMv2 signs in as a guest.
	mode     byte
	caps     uint32
	page     int  // FIND entries per reply.
	split    bool // Send transaction replies in several parts.
	files    map[string][]byte
	dirs     map[string][]string
	// corrupt, when set, may change the n-th reply of a connection.
	corrupt func(n int, reply []byte) []byte

	mu       sync.Mutex
	conns    []net.Conn
	vcs      map[net.Conn][]uint16 // VcNumber of each session setup, by connection.
	setups   int
	v1Logins int
	v2Logins int
	opened   int
	closed   int
}

var testChallenge = []byte{1, 2, 3, 4, 5, 6, 7, 8}

func newFakeSMB1(t *testing.T) (*fakeSMB1, Server) {
	f := &fakeSMB1{password: "S3cret!", mode: 0x03, caps: 0x207c, page: 100,
		files: map[string][]byte{}, dirs: map[string][]string{`\`: nil}}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go f.serve(conn)
		}
	}()
	port := ln.Addr().(*net.TCPAddr).Port
	return f, Server{Kind: "smb", Host: "127.0.0.1", Port: port, User: "ram", Password: "S3cret!"}
}

// add stores a file at a path like `\2023\a.jpg`, creating its folders.
func (f *fakeSMB1) add(p string, data []byte) {
	f.files[p] = data
	for {
		i := strings.LastIndex(p, `\`)
		dir, name := p[:i], p[i+1:]
		if dir == "" {
			dir = `\`
		}
		_, known := f.dirs[dir]
		found := false
		for _, n := range f.dirs[dir] {
			found = found || n == name
		}
		if !found {
			f.dirs[dir] = append(f.dirs[dir], name)
		}
		if known || dir == `\` {
			return
		}
		p = dir
	}
}

func (f *fakeSMB1) set(change func()) {
	f.mu.Lock()
	defer f.mu.Unlock()
	change()
}

func (f *fakeSMB1) count(p *int) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return *p
}

func readString16(b []byte) (string, int) {
	for i := 0; i+1 < len(b); i += 2 {
		if b[i] == 0 && b[i+1] == 0 {
			return fromUTF16(b[:i]), i + 2
		}
	}
	return fromUTF16(b), len(b)
}

// dropConnections closes every connection, as a server that ends idle sessions.
func (f *fakeSMB1) dropConnections() {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, c := range f.conns {
		c.Close()
	}
	f.conns = nil
}

func (f *fakeSMB1) serve(conn net.Conn) {
	f.mu.Lock()
	f.conns = append(f.conns, conn)
	f.mu.Unlock()
	defer conn.Close()
	var uid uint16
	trees := map[uint16]string{}
	findDir := ""
	nextTID := uint16(7)
	replies := 0
	send := func(req []byte, status uint32, words, data []byte) {
		h := make([]byte, 32)
		copy(h, req[:32])
		binary.LittleEndian.PutUint32(h[5:], status)
		h[9] |= 0x80
		binary.LittleEndian.PutUint16(h[10:], 0xC001)
		binary.LittleEndian.PutUint16(h[28:], uid)
		p := append(h, byte(len(words)/2))
		p = append(p, words...)
		p = binary.LittleEndian.AppendUint16(p, uint16(len(data)))
		p = append(p, data...)
		replies++
		f.mu.Lock()
		corrupt := f.corrupt
		f.mu.Unlock()
		if corrupt != nil {
			p = corrupt(replies, p)
		}
		frame := []byte{0, byte(len(p) >> 16), byte(len(p) >> 8), byte(len(p))}
		_, _ = conn.Write(append(frame, p...))
	}
	// transReply sends a TRANSACTION reply (MS-CIFS 2.2.4.33.2), in parts if split.
	transReply := func(req []byte, params, data []byte) {
		type part struct {
			p, d   []byte
			pd, dd int
		}
		parts := []part{{params, data, 0, 0}}
		if f.split && len(data) > 1 {
			half := len(data) / 2
			parts = []part{{params, data[:half], 0, 0}, {nil, data[half:], len(params), half}}
		}
		for _, pt := range parts {
			start := 32 + 1 + 20 + 2
			var b []byte
			for (start+len(b))%4 != 0 {
				b = append(b, 0)
			}
			po := start + len(b)
			b = append(b, pt.p...)
			for (start+len(b))%4 != 0 {
				b = append(b, 0)
			}
			do := start + len(b)
			b = append(b, pt.d...)
			w := make([]byte, 20)
			binary.LittleEndian.PutUint16(w[0:], uint16(len(params)))
			binary.LittleEndian.PutUint16(w[2:], uint16(len(data)))
			binary.LittleEndian.PutUint16(w[6:], uint16(len(pt.p)))
			binary.LittleEndian.PutUint16(w[8:], uint16(po))
			pd := 0
			if pt.p == nil {
				pd = len(params)
			}
			binary.LittleEndian.PutUint16(w[10:], uint16(pd))
			binary.LittleEndian.PutUint16(w[12:], uint16(len(pt.d)))
			binary.LittleEndian.PutUint16(w[14:], uint16(do))
			binary.LittleEndian.PutUint16(w[16:], uint16(pt.dd))
			send(req, 0, w, b)
		}
	}
	for {
		var head [4]byte
		if _, err := io.ReadFull(conn, head[:]); err != nil {
			return
		}
		size := int(head[1])<<16 | int(head[2])<<8 | int(head[3])
		req := make([]byte, size)
		if _, err := io.ReadFull(conn, req); err != nil {
			return
		}
		if size < 35 || string(req[:4]) != "\xffSMB" {
			return
		}
		wc := int(req[32])
		words := req[33 : 33+2*wc]
		data := req[35+2*wc:]
		switch req[4] {
		case smb1Negotiate:
			w := make([]byte, 34)
			w[2] = f.mode
			binary.LittleEndian.PutUint16(w[3:], 10)
			binary.LittleEndian.PutUint16(w[5:], 1)
			binary.LittleEndian.PutUint32(w[7:], 64236)
			binary.LittleEndian.PutUint32(w[15:], 0x1234)
			binary.LittleEndian.PutUint32(w[19:], f.caps)
			w[33] = 8
			send(req, 0, w, append(append([]byte(nil), testChallenge...), utf16z("WORKGROUP")...))
		case smb1SessionSetup:
			lmLen, ntLen := int(le16(words, 14)), int(le16(words, 16))
			nt := data[lmLen : lmLen+ntLen]
			rest := data[lmLen+ntLen:]
			if (61+lmLen+ntLen)%2 == 1 {
				rest = rest[1:]
			}
			user, n := readString16(rest)
			domain, _ := readString16(rest[n:])
			f.mu.Lock()
			if f.vcs == nil {
				f.vcs = map[net.Conn][]uint16{}
			}
			f.vcs[conn] = append(f.vcs[conn], le16(words, 8))
			f.setups++
			ok, guest := false, false
			switch {
			case ntLen == 24:
				ok = bytes.Equal(nt, ntlmv1(ntowfv1(f.password), testChallenge))
				if ok {
					f.v1Logins++
				}
			case ntLen > 24 && f.guestV2:
				ok, guest = true, true
			case ntLen > 24 && f.acceptV2:
				key := ntowfv2(user, f.password, domain)
				ok = domain == "WORKGROUP" && bytes.Equal(nt[:16], hmacMD5(key, testChallenge, nt[16:]))
				if ok {
					f.v2Logins++
				}
			}
			f.mu.Unlock()
			if !ok {
				send(req, statusLogonFailure, nil, nil)
				continue
			}
			uid = 100
			w := []byte{0xFF, 0, 0, 0, 0, 0}
			if guest {
				w[4] = 1
			}
			send(req, 0, w, nil)
		case smb1LogoffAndX:
			uid = 0
			send(req, 0, []byte{0xFF, 0, 0, 0}, nil)
		case smb1TreeConnect:
			if le16(req, 28) != uid || uid == 0 {
				send(req, statusAccessDenied, nil, nil)
				continue
			}
			pw := int(le16(words, 6))
			unc, _ := readString16(data[pw:])
			share := unc[strings.LastIndex(unc, `\`)+1:]
			if share != "IPC$" && share != "Photos" {
				send(req, statusBadNetworkName, nil, nil)
				continue
			}
			trees[nextTID] = share
			binary.LittleEndian.PutUint16(req[24:], nextTID)
			nextTID++
			send(req, 0, []byte{0xFF, 0, 0, 0, 1, 0}, append([]byte("A:\x00"), 0, 0))
		case smb1TreeDisconn, smb1Close, smb1FindClose2:
			send(req, 0, nil, nil)
		case smb1Transaction, smb1Transaction2:
			share, ok := trees[le16(req, 24)]
			pc, po := int(le16(words, 18)), int(le16(words, 20))
			if !ok || po+pc > len(req) {
				send(req, 0xC0000005, nil, nil)
				continue
			}
			params := req[po : po+pc]
			if req[4] == smb1Transaction {
				if share != "IPC$" || le16(params, 0) != 0 {
					send(req, 0xC00000BB, nil, nil)
					continue
				}
				var d []byte
				for _, s := range []struct {
					name string
					kind uint16
				}{{"Photos", 0}, {"IPC$", 3}, {"Printer", 1}} {
					e := make([]byte, 20)
					copy(e, s.name)
					binary.LittleEndian.PutUint16(e[14:], s.kind)
					d = append(d, e...)
				}
				rp := []byte{0, 0, 0, 0, 3, 0, 3, 0}
				transReply(req, rp, d)
				continue
			}
			sub := le16(words, 28)
			var names []string
			var dir string
			first := sub == trans2FindFirst2
			if first {
				pattern, _ := readString16(params[12:])
				dir = strings.TrimSuffix(strings.TrimSuffix(pattern, "*"), `\`)
				if dir == "" {
					dir = `\`
				}
				list, ok := f.dirs[dir]
				if !ok {
					send(req, statusObjectPathNotFound, nil, nil)
					continue
				}
				names = append([]string{".", ".."}, list...)
			} else {
				last, _ := readString16(params[12:])
				dir = findDir
				list := append([]string{".", ".."}, f.dirs[dir]...)
				for i, n := range list {
					if n == last {
						names = list[i+1:]
					}
				}
			}
			findDir = dir
			end := 1
			if len(names) > f.page {
				names, end = names[:f.page], 0
			}
			var d []byte
			for i, n := range names {
				name := utf16le(n)
				e := make([]byte, findEntryHeader+len(name))
				p := strings.TrimSuffix(dir, `\`) + `\` + n
				_, isFile := f.files[p]
				attrs := uint32(0x20)
				if !isFile {
					attrs = 0x10
				}
				binary.LittleEndian.PutUint64(e[24:], uint64(1700000000)*10000000+116444736000000000)
				binary.LittleEndian.PutUint64(e[40:], uint64(len(f.files[p])))
				binary.LittleEndian.PutUint32(e[56:], attrs)
				binary.LittleEndian.PutUint32(e[60:], uint32(len(name)))
				copy(e[findEntryHeader:], name)
				for len(e)%8 != 0 {
					e = append(e, 0xAA)
				}
				if i+1 < len(names) {
					binary.LittleEndian.PutUint32(e[0:], uint32(len(e)))
				}
				d = append(d, e...)
			}
			var rp []byte
			if first {
				rp = []byte{1, 0}
			}
			rp = binary.LittleEndian.AppendUint16(rp, uint16(len(names)))
			rp = binary.LittleEndian.AppendUint16(rp, uint16(end))
			rp = append(rp, 0, 0, 0, 0)
			transReply(req, rp, d)
		case smb1NTCreateAndX:
			name, _ := readString16(data[1:])
			content, ok := f.files[name]
			if !ok {
				send(req, statusObjectNameNotFound, nil, nil)
				continue
			}
			f.mu.Lock()
			f.opened++
			f.mu.Unlock()
			w := make([]byte, 68)
			w[0] = 0xFF
			binary.LittleEndian.PutUint16(w[5:], 0x4242)
			binary.LittleEndian.PutUint64(w[27:], uint64(1700000000)*10000000+116444736000000000)
			binary.LittleEndian.PutUint64(w[55:], uint64(len(content)))
			f.mu.Lock()
			f.files["fid"] = content
			f.mu.Unlock()
			send(req, 0, w, nil)
		case smb1ReadAndX:
			f.mu.Lock()
			content := f.files["fid"]
			f.mu.Unlock()
			off := int(le32(words, 6)) | int(le32(words, 20))<<32
			n := int(le16(words, 10))
			if off > len(content) {
				off = len(content)
			}
			if off+n > len(content) {
				n = len(content) - off
			}
			w := make([]byte, 24)
			w[0] = 0xFF
			binary.LittleEndian.PutUint16(w[10:], uint16(n))
			binary.LittleEndian.PutUint16(w[12:], 60)
			send(req, 0, w, append([]byte{0}, content[off:off+n]...))
		default:
			send(req, 0xC00000BB, nil, nil) // STATUS_NOT_SUPPORTED
		}
	}
}

func shortTimeouts(t *testing.T) {
	old := HeaderTimeout
	HeaderTimeout = 2 * time.Second
	t.Cleanup(func() { HeaderTimeout = old })
}

func TestSMB1Server(t *testing.T) {
	shortTimeouts(t)
	f, s := newFakeSMB1(t)
	f.split = true
	big := make([]byte, 300000)
	rand.New(rand.NewSource(1)).Read(big)
	f.add(`\IMG_0001.JPG`, []byte("jpeg"))
	f.add(`\2023\été 1.MOV`, big)
	for i := 0; i < 250; i++ {
		f.add(fmt.Sprintf(`\Many\p%03d.jpg`, i), []byte{byte(i)})
	}
	ctx := context.Background()

	shares, err := List(ctx, s, "/")
	if err != nil || len(shares) != 1 || shares[0].Name != "Photos" || !shares[0].Dir {
		t.Fatalf("shares %+v %v", shares, err)
	}
	if got := f.count(&f.v1Logins); got != 1 {
		t.Fatalf("NTLMv1 sign-ins %d", got)
	}
	// Each connection has its own nonzero virtual circuit, the same for both of its
	// sign-in attempts (0 would tell the server to end the client's other connections).
	if _, err := List(ctx, s, "/"); err != nil {
		t.Fatal(err)
	}
	f.mu.Lock()
	seen := map[uint16]bool{}
	for _, vcs := range f.vcs {
		for _, vc := range vcs {
			if vc == 0 || vc != vcs[0] {
				t.Errorf("virtual circuits %v", vcs)
			}
		}
		if seen[vcs[0]] {
			t.Errorf("virtual circuit %d on two connections", vcs[0])
		}
		seen[vcs[0]] = true
	}
	f.mu.Unlock()
	if len(seen) < 2 {
		t.Fatalf("%d connections signed in", len(seen))
	}
	root, err := List(ctx, s, "/Photos")
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, e := range root {
		names = append(names, fmt.Sprintf("%s:%v:%d:%d", e.Name, e.Dir, e.Size, e.Mod))
	}
	sort.Strings(names)
	if strings.Join(names, ",") != "2023:true:0:1700000000,IMG_0001.JPG:false:4:1700000000,Many:true:0:1700000000" {
		t.Fatalf("root %v", names)
	}
	many, err := List(ctx, s, "/Photos/Many/")
	if err != nil || len(many) != 250 || many[0].Name != "p000.jpg" || many[249].Name != "p249.jpg" {
		t.Fatalf("pages: %d %v", len(many), err)
	}
	sub, err := List(ctx, s, "/Photos/2023")
	if err != nil || len(sub) != 1 || sub[0].Name != "été 1.MOV" || sub[0].Size != int64(len(big)) {
		t.Fatalf("nested %+v %v", sub, err)
	}

	dir := t.TempDir()
	var last int64
	calls := 0
	info, err := Fetch(ctx, s, "/Photos/2023/été 1.MOV", dir, 0, func(done, total int64) { calls++; last = done })
	if err != nil || info.Name != "été 1.MOV" || info.Size != int64(len(big)) || info.Mod != 1700000000 {
		t.Fatalf("fetch %+v %v", info, err)
	}
	got, _ := os.ReadFile(filepath.Join(dir, info.Name))
	if !bytes.Equal(got, big) || last != int64(len(big)) || calls < 5 {
		t.Fatalf("bytes or progress: %d %d %d", len(got), last, calls)
	}
	if _, err := Fetch(ctx, s, "/Photos/2023/été 1.MOV", t.TempDir(), 1000, nil); !errors.Is(err, ErrNoSpace) {
		t.Fatalf("limit %v", err)
	}
	if _, err := Fetch(ctx, s, "/Photos/nope.jpg", t.TempDir(), 0, nil); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing file %v", err)
	}
	if _, err := List(ctx, s, "/Photos/nope"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing folder %v", err)
	}
	if _, err := List(ctx, s, "/Other"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing share %v", err)
	}
	bad := s
	bad.Password = "wrong"
	if _, err := List(ctx, bad, "/Photos"); !errors.Is(err, ErrAuth) {
		t.Fatalf("wrong password %v", err)
	}
	anonymous := s
	anonymous.User, anonymous.Password = "", ""
	if _, err := List(ctx, anonymous, "/Photos"); !errors.Is(err, ErrAuth) {
		t.Fatalf("anonymous %v", err)
	}

	// A server that checks NTLMv2 gets only that.
	f.set(func() { f.acceptV2 = true })
	before := f.count(&f.setups)
	if _, err := List(ctx, s, "/Photos"); err != nil || f.count(&f.v2Logins) != 1 || f.count(&f.setups) != before+1 {
		t.Fatalf("NTLMv2: %v", err)
	}
	// A guest sign-in for NTLMv2 is dropped for NTLMv1.
	f.set(func() { f.acceptV2, f.guestV2 = false, true })
	v1 := f.count(&f.v1Logins)
	if _, err := List(ctx, s, "/Photos"); err != nil || f.count(&f.v1Logins) != v1+1 {
		t.Fatalf("guest: %v", err)
	}

	cancelled, cancel := context.WithCancel(ctx)
	dir = t.TempDir()
	_, err = Fetch(cancelled, s, "/Photos/2023/été 1.MOV", dir, 0, func(done, total int64) {
		if done > 0 {
			cancel()
		}
	})
	if !errors.Is(err, ErrCancelled) {
		t.Fatalf("cancel %v", err)
	}
	if left, _ := os.ReadDir(dir); len(left) != 0 {
		t.Fatal("partial file kept")
	}
}

func TestSMB1RefusesWeakSecurity(t *testing.T) {
	shortTimeouts(t)
	for name, change := range map[string]func(*fakeSMB1){
		"plain-text passwords": func(f *fakeSMB1) { f.mode = 0x01 },
		"share-level":          func(f *fakeSMB1) { f.mode = 0x02 },
		"signing required":     func(f *fakeSMB1) { f.mode = 0x0F },
		"extended security":    func(f *fakeSMB1) { f.caps |= smb1CapExtSec },
		"no NT requests":       func(f *fakeSMB1) { f.caps &^= smb1CapNTSMBs },
	} {
		f, s := newFakeSMB1(t)
		change(f)
		if _, err := List(context.Background(), s, "/"); !errors.Is(err, ErrServer) {
			t.Errorf("%s: %v", name, err)
		}
		if f.count(&f.setups) != 0 {
			t.Errorf("%s: sent a password", name)
		}
	}
}

// Damaged replies end in an error, never a panic or a hang.
func TestSMB1MalformedReplies(t *testing.T) {
	old, oldClose := HeaderTimeout, closeTimeout
	HeaderTimeout, closeTimeout = 150*time.Millisecond, 50*time.Millisecond
	t.Cleanup(func() { HeaderTimeout, closeTimeout = old, oldClose })
	f, s := newFakeSMB1(t)
	f.split = true
	f.add(`\a.jpg`, bytes.Repeat([]byte{7}, 100000))
	for i := 0; i < 30; i++ {
		f.add(fmt.Sprintf(`\d\%02d.jpg`, i), []byte{1})
	}
	f.page = 7
	r := rand.New(rand.NewSource(2))
	start := time.Now()
	for round := 0; round < 120; round++ {
		target := 1 + r.Intn(14)
		kind := r.Intn(5)
		seed := r.Int63()
		f.set(func() {
			f.corrupt = func(n int, p []byte) []byte {
				if n != target {
					return p
				}
				rr := rand.New(rand.NewSource(seed))
				p = append([]byte(nil), p...)
				switch kind {
				case 0: // Truncated.
					return p[:rr.Intn(len(p)+1)]
				case 1: // Random bytes after the protocol mark.
					for i := 4; i < len(p); i++ {
						if rr.Intn(4) == 0 {
							p[i] = byte(rr.Intn(256))
						}
					}
				case 2: // Huge counts and offsets in the words.
					for i := 33; i+1 < len(p) && i < 33+2*int(p[32]); i += 2 {
						if rr.Intn(2) == 0 {
							binary.LittleEndian.PutUint16(p[i:], 0xFFFF-uint16(rr.Intn(64)))
						}
					}
				case 3: // A word count past the end.
					p[32] = byte(rr.Intn(256))
				case 4: // Extra bytes.
					p = append(p, make([]byte, rr.Intn(100))...)
				}
				return p
			}
		})
		ctx := context.Background()
		began := time.Now()
		_, _ = List(ctx, s, "/")
		_, _ = List(ctx, s, "/Photos/d")
		dir := t.TempDir()
		if info, err := Fetch(ctx, s, "/Photos/a.jpg", dir, 0, nil); err == nil && info.Size != 100000 {
			t.Fatalf("round %d: wrong size %d without an error", round, info.Size)
		}
		if d := time.Since(began); d > 5*time.Second {
			t.Fatalf("round %d (reply %d, damage %d) took %v", round, target, kind, d)
		}
	}
	t.Logf("%v", time.Since(start))
}

func TestSMBProbe(t *testing.T) {
	shortTimeouts(t)
	serve := func(reply []byte) string {
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { ln.Close() })
		go func() {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			defer conn.Close()
			buf := make([]byte, len(smbProbe))
			if _, err := io.ReadFull(conn, buf); err != nil || !bytes.Equal(buf, smbProbe) {
				return
			}
			if reply != nil {
				_, _ = conn.Write(reply)
			}
		}()
		return ln.Addr().String()
	}
	ctx := context.Background()
	for name, c := range map[string]struct {
		reply []byte
		smb1  bool
	}{
		"smb2":     {[]byte("\x00\x00\x00\x40\xfeSMB"), false},
		"smb1":     {[]byte("\x00\x00\x00\x40\xffSMB"), true},
		"other":    {[]byte("HTTP/1.1 400"), false},
		"no reply": {nil, false},
	} {
		smb1, err := probeSMB(ctx, serve(c.reply))
		if err != nil || smb1 != c.smb1 {
			t.Errorf("%s: %v %v", name, smb1, err)
		}
	}
	ln, _ := net.Listen("tcp", "127.0.0.1:0")
	addr := ln.Addr().String()
	ln.Close()
	if _, err := probeSMB(ctx, addr); !errors.Is(Reason(ctx, err), ErrRefused) {
		t.Fatalf("refused: %v", err)
	}
	host, port, _ := net.SplitHostPort(addr)
	var n int
	fmt.Sscan(port, &n)
	if _, err := List(ctx, Server{Kind: "smb", Host: host, Port: n}, "/"); !errors.Is(err, ErrRefused) {
		t.Fatalf("List refused: %v", err)
	}
}

func TestSMB1Read(t *testing.T) {
	shortTimeouts(t)
	oldIdle := PoolIdle
	PoolIdle = 300 * time.Millisecond
	t.Cleanup(func() { PoolIdle = oldIdle })
	f, s := newFakeSMB1(t)
	data := make([]byte, 200000)
	rand.New(rand.NewSource(3)).Read(data)
	f.add(`\a\big.mov`, data)
	ctx := context.Background()
	got, size, err := Read(ctx, s, "/Photos/a/big.mov", 1000, ReadMax)
	if err != nil || size != 200000 || !bytes.Equal(got, data[1000:1000+ReadMax]) {
		t.Fatalf("read: %d of %d, %v", len(got), size, err)
	}
	// The next read reuses the connection: no new sign-in.
	setups := f.count(&f.setups)
	got, _, err = Read(ctx, s, "/Photos/a/big.mov", 199990, 100)
	if err != nil || !bytes.Equal(got, data[199990:]) || f.count(&f.setups) != setups {
		t.Fatalf("end: %d bytes, %v, %d new sign-ins", len(got), err, f.count(&f.setups)-setups)
	}
	if got, size, err := Read(ctx, s, "/Photos/a/big.mov", 200000, 10); err != nil || len(got) != 0 || size != 200000 {
		t.Fatalf("past the end: %d %d %v", len(got), size, err)
	}
	// A kept connection the server closed: read again on a new one.
	f.dropConnections()
	if got, _, err := Read(ctx, s, "/Photos/a/big.mov", 0, 10); err != nil || !bytes.Equal(got, data[:10]) {
		t.Fatalf("after the server closed: %v", err)
	}
	for p, want := range map[string]error{"/Photos/a/none.jpg": ErrNotFound, "/Photos": ErrInvalid, "/": ErrInvalid, "/Other/x.jpg": ErrNotFound} {
		if _, _, err := Read(ctx, s, p, 0, 10); !errors.Is(err, want) {
			t.Errorf("%s: %v, want %v", p, err, want)
		}
	}
	for _, n := range []int{0, -1, ReadMax + 1} {
		if _, _, err := Read(ctx, s, "/Photos/a/big.mov", 0, n); !errors.Is(err, ErrInvalid) {
			t.Errorf("length %d: %v", n, err)
		}
	}
	bad := s
	bad.Password = "wrong"
	if _, _, err := Read(ctx, bad, "/Photos/a/big.mov", 0, 10); !errors.Is(err, ErrAuth) {
		t.Fatalf("wrong password: %v", err)
	}
	// Unused connections are closed after a while.
	time.Sleep(3 * PoolIdle)
	smbPool.Lock()
	left := len(smbPool.idle)
	smbPool.Unlock()
	if left != 0 {
		t.Fatalf("%d servers still have kept connections", left)
	}
}
