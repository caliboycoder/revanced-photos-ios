package remote

// A small SMB1 (CIFS, "NT LM 0.12") client for servers that speak nothing newer, such
// as the AirPort Time Capsule and old NAS. It signs in with NTLMv2, then NTLMv1 (all
// such servers accept), lists shares (RAP NetShareEnum) and folders (TRANS2 FIND), and
// reads files (NT_CREATE_ANDX + READ_ANDX). One request at a time on one connection,
// no goroutines; every field read from the server is bounds-checked. Message layouts
// are those of MS-CIFS 2.2; offsets in replies count from the SMB header.

import (
	"context"
	"crypto/des"
	"crypto/hmac"
	"crypto/md5"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"path"
	"strings"
	"sync/atomic"
	"time"
	"unicode/utf16"
	"unicode/utf8"

	"golang.org/x/crypto/md4"
)

const (
	smb1Close        = 0x04
	smb1Transaction  = 0x25
	smb1ReadAndX     = 0x2E
	smb1Transaction2 = 0x32
	smb1FindClose2   = 0x34
	smb1TreeDisconn  = 0x71
	smb1Negotiate    = 0x72
	smb1SessionSetup = 0x73
	smb1LogoffAndX   = 0x74
	smb1TreeConnect  = 0x75
	smb1NTCreateAndX = 0xA2

	smb1Flags2Unicode = 0x8000
	smb1Flags2        = 0x0001 | 0x4000 | smb1Flags2Unicode // Long names, NT status, Unicode.
	smb1CapNTSMBs     = 0x00000010
	smb1CapExtSec     = 0x80000000
	smb1ClientCaps    = 0x04 | 0x08 | 0x10 | 0x40 // Unicode, large files, NT SMBs, NT status.
	smb1ClientBuffer  = 0xFFFF                    // The largest reply this client accepts.

	trans2FindFirst2  = 0x0001
	trans2FindNext2   = 0x0002
	findBothDirectory = 0x0104 // SMB_FIND_FILE_BOTH_DIRECTORY_INFO
	findEntryHeader   = 94     // Its size before FileName.

	statusInvalidParameter = 0xC000000D
	statusBufferOverflow   = 0x80000005 // More data than fits: part of a reply, not a failure.
)

// smb1Status is a failure NTSTATUS a server sent.
type smb1Status struct{ Code uint32 }

func (e *smb1Status) Error() string { return "smb1 status" }

var errSMB1Format = errors.New("smb1 malformed reply")

type smb1Conn struct {
	conn          net.Conn
	host          string
	mid, uid, pid uint16
	sessionKey    uint32
	challenge     []byte
	domain        string // The server's domain or workgroup, from its negotiate reply.
	maxBuffer     int    // The largest request the server accepts.
	trees         map[string]uint16
	timeout       time.Duration // Per request.
	vc            uint16        // This connection's virtual circuit number.
	stop          func() bool
}

type smb1Reply struct {
	raw    []byte // From the SMB header on.
	status uint32
	words  []byte
	data   []byte
}

func le16(b []byte, i int) uint16 { return binary.LittleEndian.Uint16(b[i:]) }
func le32(b []byte, i int) uint32 { return binary.LittleEndian.Uint32(b[i:]) }
func le64(b []byte, i int) uint64 { return binary.LittleEndian.Uint64(b[i:]) }

// utf16le is s in UTF-16LE without a terminator; utf16z adds one.
func utf16le(s string) []byte {
	units := utf16.Encode([]rune(s))
	b := make([]byte, 2*len(units))
	for i, u := range units {
		binary.LittleEndian.PutUint16(b[2*i:], u)
	}
	return b
}

func utf16z(s string) []byte { return append(utf16le(s), 0, 0) }

// fromUTF16 decodes UTF-16LE up to the first zero unit.
func fromUTF16(b []byte) string {
	units := make([]uint16, 0, len(b)/2)
	for i := 0; i+1 < len(b); i += 2 {
		u := le16(b, i)
		if u == 0 {
			break
		}
		units = append(units, u)
	}
	return string(utf16.Decode(units))
}

// fromOEM decodes a zero-terminated 8-bit string; "" if it is not ASCII or UTF-8.
func fromOEM(b []byte) string {
	if i := strings.IndexByte(string(b), 0); i >= 0 {
		b = b[:i]
	}
	if !utf8.Valid(b) {
		return ""
	}
	return string(b)
}

func (c *smb1Conn) frame(cmd byte, tid uint16, words, bytes []byte) []byte {
	c.mid++
	if c.mid == 0 || c.mid == 0xFFFF { // 0xFFFF is for oplock breaks.
		c.mid = 1
	}
	p := make([]byte, 4+32+1+len(words)+2+len(bytes))
	h := p[4:]
	copy(h, "\xffSMB")
	h[4] = cmd
	h[9] = 0x18 // Case-insensitive, canonical paths.
	binary.LittleEndian.PutUint16(h[10:], smb1Flags2)
	binary.LittleEndian.PutUint16(h[24:], tid)
	binary.LittleEndian.PutUint16(h[26:], c.pid)
	binary.LittleEndian.PutUint16(h[28:], c.uid)
	binary.LittleEndian.PutUint16(h[30:], c.mid)
	h[32] = byte(len(words) / 2)
	copy(h[33:], words)
	binary.LittleEndian.PutUint16(h[33+len(words):], uint16(len(bytes)))
	copy(h[35+len(words):], bytes)
	size := len(p) - 4
	p[1], p[2], p[3] = byte(size>>16), byte(size>>8), byte(size)
	return p
}

// readReply reads the next reply to request mid, skipping keep-alives and anything else.
func (c *smb1Conn) readReply(mid uint16) (*smb1Reply, error) {
	for {
		var head [4]byte
		if _, err := io.ReadFull(c.conn, head[:]); err != nil {
			return nil, err
		}
		size := int(head[1])<<16 | int(head[2])<<8 | int(head[3])
		if size > 1<<20 {
			return nil, errSMB1Format
		}
		raw := make([]byte, size)
		if _, err := io.ReadFull(c.conn, raw); err != nil {
			return nil, err
		}
		if head[0] != 0 || size < 35 || string(raw[:4]) != "\xffSMB" || le16(raw, 30) != mid {
			continue
		}
		wc := int(raw[32])
		if 35+2*wc > size {
			return nil, errSMB1Format
		}
		start := 35 + 2*wc
		bc := int(le16(raw, start-2))
		if start+bc > size {
			return nil, errSMB1Format
		}
		return &smb1Reply{raw: raw, status: le32(raw, 5), words: raw[33 : 33+2*wc], data: raw[start : start+bc]}, nil
	}
}

func failed(status uint32) bool { return status != 0 && status != statusBufferOverflow }

// call sends one request and returns its reply; a failure status is an *smb1Status.
func (c *smb1Conn) call(cmd byte, tid uint16, words, bytes []byte) (*smb1Reply, error) {
	_ = c.conn.SetDeadline(time.Now().Add(c.timeout))
	if _, err := c.conn.Write(c.frame(cmd, tid, words, bytes)); err != nil {
		return nil, err
	}
	r, err := c.readReply(c.mid)
	if err != nil {
		return nil, err
	}
	if failed(r.status) {
		return r, &smb1Status{Code: r.status}
	}
	return r, nil
}

func dialSMB1(ctx context.Context, srv Server, address, host string) (*smb1Conn, error) {
	conn, err := netDialer{}.DialContext(ctx, "tcp", address)
	if err != nil {
		return nil, err
	}
	c := &smb1Conn{conn: conn, host: host, pid: 0xFEFF, trees: map[string]uint16{}, timeout: HeaderTimeout, vc: nextVC()}
	// Closing the connection aborts any blocked call when the request is cancelled.
	c.stop = context.AfterFunc(ctx, func() { _ = conn.Close() })
	if err := c.negotiate(); err != nil {
		c.close()
		return nil, smbError(err)
	}
	if err := c.login(srv.User, srv.Password, srv.Domain); err != nil {
		c.close()
		return nil, smbError(err)
	}
	return c, nil
}

func (c *smb1Conn) negotiate() error {
	r, err := c.call(smb1Negotiate, 0, nil, append([]byte{0x02}, "NT LM 0.12\x00"...))
	if err != nil {
		return err
	}
	if len(r.words) != 34 || le16(r.words, 0) != 0 {
		return errSMB1Format
	}
	mode := r.words[2]
	caps := le32(r.words, 19)
	// Only user-level challenge/response sign-in: never plain-text passwords, share-level
	// security, extended (SPNEGO) security or required signing. The client needs the NT
	// requests; it always sends Unicode, which servers that do not set CAP_UNICODE (such
	// as impacket) accept too.
	if mode&0x01 == 0 || mode&0x02 == 0 || mode&0x08 != 0 || caps&smb1CapExtSec != 0 ||
		caps&smb1CapNTSMBs == 0 || r.words[33] != 8 || len(r.data) < 8 {
		return ErrServer
	}
	c.sessionKey = le32(r.words, 15)
	c.maxBuffer = int(le32(r.words, 7))
	c.challenge = append([]byte(nil), r.data[:8]...)
	if le16(r.raw, 10)&smb1Flags2Unicode != 0 {
		c.domain = fromUTF16(r.data[8:])
	} else {
		c.domain = fromOEM(r.data[8:])
	}
	return nil
}

// ntowfv1 is MD4 of the UTF-16LE password (MS-NLMP 3.3.1).
func ntowfv1(password string) []byte {
	h := md4.New()
	h.Write(utf16le(password))
	return h.Sum(nil)
}

func hmacMD5(key []byte, parts ...[]byte) []byte {
	h := hmac.New(md5.New, key)
	for _, p := range parts {
		h.Write(p)
	}
	return h.Sum(nil)
}

// ntowfv2 is MS-NLMP 3.3.2: the user name is upper-cased, the domain is not.
func ntowfv2(user, password, domain string) []byte {
	return hmacMD5(ntowfv1(password), utf16le(strings.ToUpper(user)+domain))
}

// lmv2 is the LMv2 response (MS-NLMP 3.3.2).
func lmv2(key, serverChallenge, clientChallenge []byte) []byte {
	return append(hmacMD5(key, serverChallenge, clientChallenge), clientChallenge...)
}

// ntlmv2 is the NTLMv2 response (MS-NLMP 3.3.2). time is a FILETIME; targetInfo the AV
// pairs including MsvAvEOL. Without extended security the server sends no target
// information, so the client sends only MsvAvEOL.
func ntlmv2(key, serverChallenge, clientChallenge []byte, time uint64, targetInfo []byte) []byte {
	temp := []byte{1, 1, 0, 0, 0, 0, 0, 0}
	temp = binary.LittleEndian.AppendUint64(temp, time)
	temp = append(temp, clientChallenge...)
	temp = append(temp, 0, 0, 0, 0)
	temp = append(temp, targetInfo...)
	temp = append(temp, 0, 0, 0, 0)
	return append(hmacMD5(key, serverChallenge, temp), temp...)
}

func filetimeNow() uint64 { return uint64(time.Now().UnixNano()/100) + 116444736000000000 }

// desKey spreads 7 key bytes over the 8 bytes of a DES key (parity bits unset).
func desKey(k []byte) []byte {
	return []byte{
		k[0] & 0xFE,
		(k[0]<<7 | k[1]>>1) & 0xFE,
		(k[1]<<6 | k[2]>>2) & 0xFE,
		(k[2]<<5 | k[3]>>3) & 0xFE,
		(k[3]<<4 | k[4]>>4) & 0xFE,
		(k[4]<<3 | k[5]>>5) & 0xFE,
		(k[5]<<2 | k[6]>>6) & 0xFE,
		k[6] << 1,
	}
}

// ntlmv1 is the NTLMv1 response DESL(hash, challenge) (MS-NLMP 3.3.1, 6).
func ntlmv1(hash, challenge []byte) []byte {
	key := make([]byte, 21)
	copy(key, hash)
	out := make([]byte, 24)
	for i := 0; i < 3; i++ {
		block, _ := des.NewCipher(desKey(key[7*i : 7*i+7]))
		block.Encrypt(out[8*i:], challenge)
	}
	return out
}

// sessionSetup signs in (the non-extended SESSION_SETUP_ANDX, MS-CIFS 2.2.4.53). It
// reports whether the server let the client in as a guest.
func (c *smb1Conn) sessionSetup(user, domain string, lm, nt []byte) (bool, error) {
	words := make([]byte, 26)
	words[0] = 0xFF // No AndX command.
	binary.LittleEndian.PutUint16(words[4:], smb1ClientBuffer)
	binary.LittleEndian.PutUint16(words[6:], 1) // MaxMpxCount: one request at a time.
	// VcNumber: 0 is for a client's first connection; servers that see it may end the
	// client's other connections (a running download, the thumbnails' kept ones), so
	// each connection gets its own nonzero number (MS-CIFS 2.2.4.53.1).
	binary.LittleEndian.PutUint16(words[8:], c.vc)
	binary.LittleEndian.PutUint32(words[10:], c.sessionKey)
	binary.LittleEndian.PutUint16(words[14:], uint16(len(lm)))
	binary.LittleEndian.PutUint16(words[16:], uint16(len(nt)))
	binary.LittleEndian.PutUint32(words[22:], smb1ClientCaps)
	bytes := append(append([]byte(nil), lm...), nt...)
	if (32+1+len(words)+2+len(bytes))%2 == 1 {
		bytes = append(bytes, 0) // Unicode strings start on an even offset.
	}
	for _, s := range []string{user, domain, "iOS", "Pixel"} {
		bytes = append(bytes, utf16z(s)...)
	}
	r, err := c.call(smb1SessionSetup, 0, words, bytes)
	if err != nil {
		return false, err
	}
	if len(r.words) < 6 {
		return false, errSMB1Format
	}
	c.uid = le16(r.raw, 28)
	return le16(r.words, 4)&0x0001 != 0, nil
}

var vcCounter atomic.Uint32

// nextVC is a virtual circuit number from 1 to 0xFFFF, a new one per connection.
func nextVC() uint16 {
	return uint16(vcCounter.Add(1)%0xFFFF) + 1
}

func (c *smb1Conn) logoff() {
	_, _ = c.call(smb1LogoffAndX, 0, []byte{0xFF, 0, 0, 0}, nil)
	c.uid = 0
}

// refused reports a sign-in failure after which the next way to sign in may succeed.
func refused(err error) bool {
	var s *smb1Status
	if !errors.As(err, &s) {
		return false
	}
	switch s.Code {
	case statusLogonFailure, statusWrongPassword, statusAccessDenied, statusInvalidParameter:
		return true
	}
	return false
}

// login signs in with NTLMv2 and, if the server refuses that, with NTLMv1, which is
// what the Time Capsule and other old servers check. Without a user name and password
// it signs in anonymously. A guest sign-in is kept only when NTLMv1 also gets one.
func (c *smb1Conn) login(user, password, domain string) error {
	if domain == "" {
		domain = c.domain // Local accounts of the server itself.
	}
	if user == "" && password == "" {
		_, err := c.sessionSetup("", "", nil, nil)
		return err
	}
	clientChallenge := make([]byte, 8)
	if _, err := rand.Read(clientChallenge); err != nil {
		return err
	}
	key := ntowfv2(user, password, domain)
	v1 := ntlmv1(ntowfv1(password), c.challenge)
	attempts := [][2][]byte{
		{lmv2(key, c.challenge, clientChallenge), ntlmv2(key, c.challenge, clientChallenge, filetimeNow(), []byte{0, 0, 0, 0})},
		{v1, v1}, // The NT response in both fields: no LM response (MS-NLMP 3.3.1).
	}
	var err error
	for i, a := range attempts {
		var guest bool
		guest, err = c.sessionSetup(user, domain, a[0], a[1])
		if err == nil {
			if guest && i+1 < len(attempts) {
				c.logoff()
				continue
			}
			return nil
		}
		if !refused(err) {
			return err
		}
	}
	return err
}

func (c *smb1Conn) tree(share string) (uint16, error) {
	if tid, ok := c.trees[share]; ok {
		return tid, nil
	}
	words := make([]byte, 8)
	words[0] = 0xFF
	binary.LittleEndian.PutUint16(words[6:], 1) // Password: one zero byte (user-level).
	// The bytes start at an odd offset; after the password byte the path is aligned.
	bytes := []byte{0}
	bytes = append(bytes, utf16z(`\\`+c.host+`\`+share)...)
	bytes = append(bytes, "?????\x00"...)
	r, err := c.call(smb1TreeConnect, 0, words, bytes)
	if err != nil {
		return 0, err
	}
	tid := le16(r.raw, 24)
	c.trees[share] = tid
	return tid, nil
}

// maxReply is the most data to ask for in one reply.
func (c *smb1Conn) maxReply() int {
	n := c.maxBuffer
	if n > smb1ClientBuffer {
		n = smb1ClientBuffer
	}
	n -= 128 // Headers.
	if n > 61440 {
		n = 61440
	}
	if n < 1024 {
		n = 1024
	}
	return n
}

// transact sends a TRANSACTION or TRANSACTION2 request (MS-CIFS 2.2.4.33, 2.2.4.46) in
// one part and reassembles the reply, which may come in several.
func (c *smb1Conn) transact(cmd byte, tid uint16, setup []uint16, name, params []byte) ([]byte, []byte, error) {
	wc := 14 + len(setup)
	bytesStart := 32 + 1 + 2*wc + 2
	var bytes []byte
	if bytesStart%2 == 1 {
		bytes = append(bytes, 0) // The Unicode name starts on an even offset.
	}
	bytes = append(bytes, name...)
	for (bytesStart+len(bytes))%4 != 0 {
		bytes = append(bytes, 0)
	}
	paramOffset := bytesStart + len(bytes)
	bytes = append(bytes, params...)
	words := make([]byte, 2*wc)
	binary.LittleEndian.PutUint16(words[0:], uint16(len(params)))  // TotalParameterCount
	binary.LittleEndian.PutUint16(words[4:], 1024)                 // MaxParameterCount
	binary.LittleEndian.PutUint16(words[6:], uint16(c.maxReply())) // MaxDataCount
	binary.LittleEndian.PutUint16(words[18:], uint16(len(params))) // ParameterCount
	binary.LittleEndian.PutUint16(words[20:], uint16(paramOffset))
	binary.LittleEndian.PutUint16(words[24:], uint16(paramOffset+len(params))) // DataOffset, no data.
	words[26] = byte(len(setup))
	for i, s := range setup {
		binary.LittleEndian.PutUint16(words[28+2*i:], s)
	}
	r, err := c.call(cmd, tid, words, bytes)
	if err != nil {
		return nil, nil, err
	}
	var rparams, rdata []byte
	wantParams, wantData, gotParams, gotData := 0, 0, 0, 0
	for part := 0; ; part++ {
		w := r.words
		if len(w) < 20 {
			return nil, nil, errSMB1Format
		}
		totalParams, totalData := int(le16(w, 0)), int(le16(w, 2))
		pc, po, pd := int(le16(w, 6)), int(le16(w, 8)), int(le16(w, 10))
		dc, do, dd := int(le16(w, 12)), int(le16(w, 14)), int(le16(w, 16))
		if part == 0 {
			rparams, rdata = make([]byte, totalParams), make([]byte, totalData)
			wantParams, wantData = totalParams, totalData
		}
		// The totals may only shrink in later parts.
		if totalParams < wantParams {
			wantParams = totalParams
		}
		if totalData < wantData {
			wantData = totalData
		}
		if po+pc > len(r.raw) || do+dc > len(r.raw) || pd+pc > len(rparams) || dd+dc > len(rdata) {
			return nil, nil, errSMB1Format
		}
		copy(rparams[pd:], r.raw[po:po+pc])
		copy(rdata[dd:], r.raw[do:do+dc])
		gotParams += pc
		gotData += dc
		if gotParams >= wantParams && gotData >= wantData {
			return rparams[:wantParams], rdata[:wantData], nil
		}
		if pc+dc == 0 || part >= 1024 {
			return nil, nil, errSMB1Format
		}
		if r, err = c.readReply(c.mid); err != nil {
			return nil, nil, err
		}
		if failed(r.status) {
			return nil, nil, &smb1Status{Code: r.status}
		}
	}
}

// shares lists the disk shares with RAP NetShareEnum (MS-RAP 3.2.5.1), which every
// SMB1 server answers. RAP names have at most 12 characters; a share with a longer
// name can still be opened from the address.
func (c *smb1Conn) shares() ([]Entry, error) {
	tid, err := c.tree("IPC$")
	if err != nil {
		return nil, err
	}
	params := []byte{0, 0} // RAP opcode 0, NetShareEnum.
	params = append(params, "WrLeh\x00B13BWz\x00"...)
	params = binary.LittleEndian.AppendUint16(params, 1) // Level 1.
	params = binary.LittleEndian.AppendUint16(params, uint16(c.maxReply()))
	rp, rd, err := c.transact(smb1Transaction, tid, nil, utf16z(`\PIPE\LANMAN`), params)
	var status *smb1Status
	if errors.As(err, &status) {
		return nil, ErrNoShareList // RAP not supported.
	}
	if err != nil {
		return nil, err
	}
	if len(rp) < 8 || le16(rp, 0) != 0 && le16(rp, 0) != 234 { // NERR_Success, ERROR_MORE_DATA.
		return nil, ErrNoShareList
	}
	count := int(le16(rp, 4))
	entries := []Entry{}
	for i := 0; i < count && 20*i+20 <= len(rd); i++ {
		e := rd[20*i : 20*i+20] // NetworkName[13], Pad, Type, RemarkOffset.
		name := fromOEM(e[:13])
		if name != "" && !strings.HasSuffix(name, "$") && le16(e, 14) == 0 { // Disk shares.
			entries = append(entries, Entry{Name: name, Dir: true})
		}
	}
	if len(entries) == 0 {
		return nil, ErrNoShareList
	}
	return entries, nil
}

func smb1Path(inside string) string {
	return `\` + strings.ReplaceAll(strings.Trim(inside, "/"), "/", `\`)
}

// unixTime is a FILETIME in Unix seconds, 0 if unset or before 1970.
func unixTime(v uint64) int64 {
	if v < 116444736000000000 || v > 1<<62 {
		return 0
	}
	return int64((v - 116444736000000000) / 10000000)
}

func (c *smb1Conn) list(ctx context.Context, p string) ([]Entry, error) {
	entries, err := c.listFolder(ctx, p)
	if err != nil {
		return nil, smbError(err)
	}
	return entries, nil
}

// findParams are the FIND_FIRST2 parameters (MS-CIFS 2.2.6.2.1) for every entry of a
// folder, or FIND_NEXT2's (2.2.6.3.1) to continue after the entry named after.
func findParams(sid uint16, first bool, pattern string) []byte {
	params := make([]byte, 12)
	if first {
		binary.LittleEndian.PutUint16(params[0:], 0x0016) // Hidden, system, folders.
		binary.LittleEndian.PutUint16(params[2:], 512)
		binary.LittleEndian.PutUint16(params[4:], 0x0002) // Close at the end.
		binary.LittleEndian.PutUint16(params[6:], findBothDirectory)
	} else {
		binary.LittleEndian.PutUint16(params[0:], sid)
		binary.LittleEndian.PutUint16(params[2:], 512)
		binary.LittleEndian.PutUint16(params[4:], findBothDirectory)
		binary.LittleEndian.PutUint16(params[10:], 0x000A) // Close at the end, continue.
	}
	return append(params, utf16z(pattern)...)
}

// parseFind reads SMB_FIND_FILE_BOTH_DIRECTORY_INFO entries (MS-CIFS 2.2.8.1.7) and
// returns the name of the last one.
func parseFind(data []byte, count int, entries []Entry) ([]Entry, string, error) {
	last := ""
	for off, n := 0, 0; n < count; n++ {
		if off+findEntryHeader > len(data) {
			return nil, "", errSMB1Format
		}
		next := int(le32(data, off))
		nameLen := int(le32(data, off+60))
		if nameLen > len(data)-off-findEntryHeader {
			return nil, "", errSMB1Format
		}
		name := fromUTF16(data[off+findEntryHeader : off+findEntryHeader+nameLen])
		last = name
		if name != "" && name != "." && name != ".." {
			e := Entry{Name: name, Dir: le32(data, off+56)&0x10 != 0, Mod: unixTime(le64(data, off+24))}
			if !e.Dir {
				e.Size = int64(le64(data, off+40) & (1<<63 - 1))
			}
			entries = append(entries, e)
		}
		if next == 0 {
			break
		}
		off += next
	}
	return entries, last, nil
}

func (c *smb1Conn) listFolder(ctx context.Context, p string) ([]Entry, error) {
	share, inside, err := splitSMB(p)
	if err != nil {
		return nil, err
	}
	if share == "" {
		return c.shares()
	}
	tid, err := c.tree(share)
	if err != nil {
		return nil, err
	}
	pattern := smb1Path(inside)
	if !strings.HasSuffix(pattern, `\`) {
		pattern += `\`
	}
	pattern += "*"
	rp, rd, err := c.transact(smb1Transaction2, tid, []uint16{trans2FindFirst2}, []byte{0, 0}, findParams(0, true, pattern))
	if err != nil {
		return nil, err
	}
	if len(rp) < 10 {
		return nil, errSMB1Format
	}
	sid, count, end := le16(rp, 0), int(le16(rp, 2)), le16(rp, 4)
	entries := []Entry{}
	for round := 0; ; round++ {
		var last string
		if entries, last, err = parseFind(rd, count, entries); err != nil {
			return nil, err
		}
		if end != 0 || count == 0 || last == "" {
			return entries, nil
		}
		if round >= 1000 || len(entries) >= 200000 {
			_, _ = c.call(smb1FindClose2, tid, binary.LittleEndian.AppendUint16(nil, sid), nil)
			return entries, nil
		}
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		if rp, rd, err = c.transact(smb1Transaction2, tid, []uint16{trans2FindNext2}, []byte{0, 0}, findParams(sid, false, last)); err != nil {
			return nil, err
		}
		if len(rp) < 8 {
			return nil, errSMB1Format
		}
		count, end = int(le16(rp, 0)), le16(rp, 2)
	}
}

// smb1File reads an open file with READ_ANDX (MS-CIFS 2.2.4.42).
type smb1File struct {
	c      *smb1Conn
	tid    uint16
	fid    uint16
	offset int64
	size   int64
}

func (f *smb1File) Read(p []byte) (int, error) {
	if f.offset >= f.size {
		return 0, io.EOF
	}
	chunk := f.c.maxReply()
	if chunk > len(p) {
		chunk = len(p)
	}
	if left := f.size - f.offset; int64(chunk) > left {
		chunk = int(left)
	}
	words := make([]byte, 24)
	words[0] = 0xFF
	binary.LittleEndian.PutUint16(words[4:], f.fid)
	binary.LittleEndian.PutUint32(words[6:], uint32(f.offset))
	binary.LittleEndian.PutUint16(words[10:], uint16(chunk)) // MaxCountOfBytesToReturn
	binary.LittleEndian.PutUint16(words[12:], uint16(chunk)) // MinCountOfBytesToReturn
	binary.LittleEndian.PutUint32(words[20:], uint32(f.offset>>32))
	r, err := f.c.call(smb1ReadAndX, f.tid, words, nil)
	if err != nil {
		return 0, err
	}
	if len(r.words) < 24 {
		return 0, errSMB1Format
	}
	length, offset := int(le16(r.words, 10)), int(le16(r.words, 12))
	if length == 0 {
		return 0, io.ErrUnexpectedEOF // The file is shorter than it was.
	}
	if length > chunk || offset+length > len(r.raw) {
		return 0, errSMB1Format
	}
	n := copy(p, r.raw[offset:offset+length])
	f.offset += int64(n)
	return n, nil
}

func (c *smb1Conn) fetch(ctx context.Context, p, dir string, max int64, progress Progress) (Info, error) {
	share, inside, err := splitSMB(p)
	if err != nil || share == "" || inside == "" {
		return Info{}, ErrInvalid
	}
	parent := ctx
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	w := newWatchdog(cancel)
	defer w.stop()
	stop := context.AfterFunc(ctx, func() { _ = c.conn.Close() })
	defer stop()
	tid, err := c.tree(share)
	if err != nil {
		return Info{}, finishSMB(parent, w, err)
	}
	fid, size, mod, err := c.open(tid, inside)
	if err != nil {
		return Info{}, finishSMB(parent, w, err)
	}
	defer c.closeFile(tid, fid)
	file := &smb1File{c: c, tid: tid, fid: fid, size: size}
	cleanName := CleanName(path.Base(inside))
	written, err := copyFile(ctx, w, file, dir, cleanName, size, max, progress)
	if err != nil {
		return Info{}, finishSMB(parent, w, err)
	}
	return Info{Name: cleanName, Size: written, Mod: mod}, nil
}

// open opens a file for reading (NT_CREATE_ANDX, MS-CIFS 2.2.4.64) and returns its
// handle, size and modification time; a folder is ErrInvalid.
func (c *smb1Conn) open(tid uint16, inside string) (uint16, int64, int64, error) {
	name := utf16z(smb1Path(inside))
	words := make([]byte, 48)
	words[0] = 0xFF
	binary.LittleEndian.PutUint16(words[5:], uint16(len(name)-2)) // NameLength, in bytes.
	binary.LittleEndian.PutUint32(words[15:], 0x00020089)         // Read data, EAs, attributes; read control.
	binary.LittleEndian.PutUint32(words[31:], 0x07)               // Others may read, write, delete.
	binary.LittleEndian.PutUint32(words[35:], 1)                  // FILE_OPEN.
	binary.LittleEndian.PutUint32(words[39:], 0x40)               // FILE_NON_DIRECTORY_FILE.
	binary.LittleEndian.PutUint32(words[43:], 2)                  // SECURITY_IMPERSONATION.
	bytes := []byte{0}                                            // The name starts on an even offset.
	bytes = append(bytes, name...)
	r, err := c.call(smb1NTCreateAndX, tid, words, bytes)
	if err != nil {
		return 0, 0, 0, err
	}
	if len(r.words) < 68 {
		return 0, 0, 0, ErrServer
	}
	fid := le16(r.words, 5)
	if r.words[67] != 0 {
		c.closeFile(tid, fid)
		return 0, 0, 0, ErrInvalid // A folder.
	}
	return fid, int64(le64(r.words, 55) & (1<<63 - 1)), unixTime(le64(r.words, 27)), nil
}

func (c *smb1Conn) closeFile(tid, fid uint16) {
	_, _ = c.call(smb1Close, tid, []byte{byte(fid), byte(fid >> 8), 0xFF, 0xFF, 0xFF, 0xFF}, nil)
}

// readAt reads up to n bytes of a file from off.
func (c *smb1Conn) readAt(ctx context.Context, p string, off int64, n int) ([]byte, int64, error) {
	share, inside, err := splitSMB(p)
	if err != nil || share == "" || inside == "" {
		return nil, 0, ErrInvalid
	}
	stop := context.AfterFunc(ctx, func() { _ = c.conn.Close() })
	defer stop()
	tid, err := c.tree(share)
	if err != nil {
		return nil, 0, smbError(err)
	}
	fid, size, _, err := c.open(tid, inside)
	if err != nil {
		return nil, 0, smbError(err)
	}
	defer c.closeFile(tid, fid)
	if off >= size {
		return []byte{}, size, nil
	}
	if left := size - off; int64(n) > left {
		n = int(left)
	}
	buf := make([]byte, n)
	file := &smb1File{c: c, tid: tid, fid: fid, offset: off, size: off + int64(n)}
	if _, err := io.ReadFull(file, buf); err != nil {
		return nil, 0, smbError(err)
	}
	return buf, size, nil
}

// close says goodbye briefly (some servers never answer) and closes the connection.
func (c *smb1Conn) close() {
	c.stop()
	c.timeout = closeTimeout
	alive := true
	for _, tid := range c.trees {
		if _, err := c.call(smb1TreeDisconn, tid, nil, nil); err != nil && !isStatus(err) {
			alive = false
			break
		}
	}
	if alive && c.uid != 0 {
		c.logoff()
	}
	_ = c.conn.Close()
}

func isStatus(err error) bool {
	var s *smb1Status
	return errors.As(err, &s)
}
