package remote

import (
	"context"
	"errors"
	"io"
	"net"
	"os"
	"path"
	"strconv"
	"strings"
	"time"

	"github.com/hirochachacha/go-smb2"
)

// NTSTATUS codes (MS-ERREF) the app explains.
const (
	statusNoSuchFile         = 0xC000000F
	statusAccessDenied       = 0xC0000022
	statusObjectNameNotFound = 0xC0000034
	statusObjectNameInvalid  = 0xC0000033
	statusObjectPathInvalid  = 0xC0000039
	statusObjectPathNotFound = 0xC000003A
	statusNoSuchUser         = 0xC0000064
	statusWrongPassword      = 0xC000006A
	statusLogonFailure       = 0xC000006D
	statusAccountRestriction = 0xC000006E
	statusPasswordExpired    = 0xC0000071
	statusAccountDisabled    = 0xC0000072
	statusBadNetworkName     = 0xC00000CC
	statusLogonTypeNotGrant  = 0xC000015B
	statusNotFound           = 0xC0000225
	statusAccountLockedOut   = 0xC0000234
)

// ntStatusError is the reason for an NTSTATUS failure.
func ntStatusError(code uint32) error {
	switch code {
	case statusAccessDenied, statusNoSuchUser, statusWrongPassword, statusLogonFailure,
		statusAccountRestriction, statusPasswordExpired, statusAccountDisabled,
		statusLogonTypeNotGrant, statusAccountLockedOut:
		return ErrAuth
	case statusNoSuchFile, statusObjectNameNotFound, statusObjectPathNotFound,
		statusObjectNameInvalid, statusObjectPathInvalid, statusBadNetworkName, statusNotFound:
		return ErrNotFound
	}
	return ErrServer
}

func smbError(err error) error {
	var r *smb2.ResponseError
	if errors.As(err, &r) {
		return ntStatusError(r.Code)
	}
	var s1 *smb1Status
	if errors.As(err, &s1) {
		return ntStatusError(s1.Code)
	}
	if errors.Is(err, errSMB1Format) {
		return ErrServer
	}
	var t *smb2.TransportError
	if errors.As(err, &t) {
		return networkErrorOr(t.Err, ErrUnreachable)
	}
	if os.IsNotExist(err) {
		return ErrNotFound
	}
	if os.IsPermission(err) {
		return ErrAuth
	}
	return err
}

type smbSession struct {
	conn    net.Conn
	session *smb2.Session
	stop    func() bool
	shares  map[string]*smb2.Share // Mounted for readAt, while the session is pooled.
}

// closeTimeout bounds the polite goodbye (log off, unmount): some servers never answer
// it, and closing the connection ends the session anyway.
var closeTimeout = 500 * time.Millisecond

func (s *smbSession) close() {
	s.stop()
	for _, fs := range s.shares {
		umount(fs)
	}
	ctx, cancel := context.WithTimeout(context.Background(), closeTimeout)
	_ = s.session.WithContext(ctx).Logoff()
	cancel()
	_ = s.conn.Close()
}

func umount(fs *smb2.Share) {
	ctx, cancel := context.WithTimeout(context.Background(), closeTimeout)
	_ = fs.WithContext(ctx).Umount()
	cancel()
}

// smbClient is a signed-in connection to an SMB server.
type smbClient interface {
	list(ctx context.Context, p string) ([]Entry, error)
	fetch(ctx context.Context, p, dir string, max int64, progress Progress) (Info, error)
	readAt(ctx context.Context, p string, off int64, n int) ([]byte, int64, error)
	close()
}

// dialSMB signs in to a server with SMB2 or SMB3, or with SMB1 if that is all it speaks.
func dialSMB(ctx context.Context, srv Server) (smbClient, error) {
	host := strings.TrimSuffix(strings.TrimPrefix(strings.TrimSpace(srv.Host), "["), "]")
	if host == "" || strings.ContainsAny(host, `/\ `) {
		return nil, ErrInvalid
	}
	port := srv.Port
	if port == 0 {
		port = 445
	}
	if port < 1 || port > 65535 {
		return nil, ErrInvalid
	}
	address := net.JoinHostPort(host, strconv.Itoa(port))
	// Ask which SMB versions the server speaks before the SMB2 client talks to it: an
	// SMB1-only server's replies are not SMB2 packets, and that client cannot parse them.
	if smb1, err := probeSMB(ctx, address); err != nil {
		return nil, err
	} else if smb1 {
		c, err := dialSMB1(ctx, srv, address, host)
		if err != nil {
			return nil, err // Not a nil *smb1Conn in a non-nil interface.
		}
		return c, nil
	}
	conn, err := netDialer{}.DialContext(ctx, "tcp", address)
	if err != nil {
		return nil, err
	}
	// Closing the connection aborts any blocked SMB call when the request is cancelled.
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	_ = conn.SetDeadline(time.Now().Add(HeaderTimeout))
	dialer := &smb2.Dialer{Initiator: &smb2.NTLMInitiator{User: srv.User, Password: srv.Password, Domain: srv.Domain}}
	session, err := guardedDial(ctx, dialer, conn)
	if err != nil {
		stop()
		_ = conn.Close()
		// During sign-in the server only refuses; a reply the client cannot parse (some
		// servers, for example impacket, send a malformed error body) is that refusal.
		var invalid *smb2.InvalidResponseError
		if errors.As(err, &invalid) && ctx.Err() == nil {
			return nil, ErrAuth
		}
		return nil, smbError(err)
	}
	_ = conn.SetDeadline(time.Time{})
	return &smbSession{conn: conn, session: session.WithContext(ctx), stop: stop}, nil
}

// splitSMB turns "/share/folder/file" into the share and the path inside it.
func splitSMB(p string) (share, inside string, err error) {
	clean := strings.Trim(path.Clean("/"+p), "/")
	if clean == "" {
		return "", "", nil
	}
	share, inside, _ = strings.Cut(clean, "/")
	if strings.ContainsAny(share, `\:*?"<>|`) || strings.Contains(inside, `\`) {
		return "", "", ErrInvalid
	}
	return share, inside, nil
}

func (s *smbSession) list(ctx context.Context, p string) ([]Entry, error) {
	share, inside, err := splitSMB(p)
	if err != nil {
		return nil, err
	}
	if share == "" {
		names, err := s.session.ListSharenames()
		if err != nil {
			return nil, smbError(err)
		}
		entries := []Entry{}
		for _, name := range names {
			if name != "" && !strings.HasSuffix(name, "$") { // IPC$, ADMIN$, C$...
				entries = append(entries, Entry{Name: name, Dir: true})
			}
		}
		return entries, nil
	}
	fs, err := s.session.Mount(share)
	if err != nil {
		return nil, smbError(err)
	}
	defer umount(fs)
	infos, err := fs.WithContext(ctx).ReadDir(inside)
	if err != nil {
		return nil, smbError(err)
	}
	entries := make([]Entry, 0, len(infos))
	for _, info := range infos {
		name := info.Name()
		if name == "" || name == "." || name == ".." {
			continue
		}
		e := Entry{Name: name, Dir: info.IsDir()}
		if !e.Dir {
			e.Size = info.Size()
		}
		if t := info.ModTime(); t.Unix() > 0 {
			e.Mod = t.Unix()
		}
		entries = append(entries, e)
	}
	return entries, nil
}

func (s *smbSession) fetch(ctx context.Context, p, dir string, max int64, progress Progress) (Info, error) {
	share, inside, err := splitSMB(p)
	if err != nil || share == "" || inside == "" {
		return Info{}, ErrInvalid
	}
	fs, err := s.session.Mount(share)
	if err != nil {
		return Info{}, smbError(err)
	}
	defer umount(fs)
	parent := ctx
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	w := newWatchdog(cancel)
	defer w.stop()
	stop := context.AfterFunc(ctx, func() { _ = s.conn.Close() })
	defer stop()
	f, err := fs.WithContext(ctx).Open(inside)
	if err != nil {
		return Info{}, finishSMB(parent, w, err)
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return Info{}, finishSMB(parent, w, err)
	}
	if info.IsDir() {
		return Info{}, ErrInvalid
	}
	name := CleanName(path.Base(inside))
	// Read exactly the file's size: some servers answer a read past the end with an
	// error response the client rejects, instead of a clean end of file.
	size, err := copyFile(ctx, w, io.LimitReader(f, info.Size()), dir, name, info.Size(), max, progress)
	if err != nil {
		return Info{}, finishSMB(parent, w, err)
	}
	var mod int64
	if t := info.ModTime(); t.Unix() > 0 {
		mod = t.Unix()
	}
	return Info{Name: name, Size: size, Mod: mod}, nil
}

// readAt reads up to n bytes of a file from off and returns them with the file's size.
func (s *smbSession) readAt(ctx context.Context, p string, off int64, n int) ([]byte, int64, error) {
	share, inside, err := splitSMB(p)
	if err != nil || share == "" || inside == "" {
		return nil, 0, ErrInvalid
	}
	fs := s.shares[share]
	if fs == nil {
		if fs, err = s.session.Mount(share); err != nil {
			return nil, 0, smbError(err)
		}
		if s.shares == nil {
			s.shares = map[string]*smb2.Share{}
		}
		s.shares[share] = fs
	}
	f, err := fs.WithContext(ctx).Open(inside)
	if err != nil {
		return nil, 0, smbError(err)
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, 0, smbError(err)
	}
	if info.IsDir() {
		return nil, 0, ErrInvalid
	}
	size := info.Size()
	if off >= size {
		return []byte{}, size, nil
	}
	// Never past the end: some servers answer that with a reply the client rejects.
	if left := size - off; int64(n) > left {
		n = int(left)
	}
	buf := make([]byte, n)
	got, err := f.ReadAt(buf, off)
	if got < n {
		if err == nil {
			err = io.ErrUnexpectedEOF
		}
		return nil, 0, smbError(err)
	}
	return buf, size, nil
}

func finishSMB(parent context.Context, w *watchdog, err error) error {
	if w.fired() {
		return ErrTimeout
	}
	if parent.Err() != nil {
		return ErrCancelled
	}
	if mapped := smbError(err); mapped != err {
		return mapped
	}
	return finish(parent, w, err)
}

// guardedDial runs the SMB2 handshake and turns a panic of the client on a reply it
// cannot parse into an error.
func guardedDial(ctx context.Context, d *smb2.Dialer, conn net.Conn) (session *smb2.Session, err error) {
	defer func() {
		if recover() != nil {
			session, err = nil, ErrServer
		}
	}()
	return d.DialContext(ctx, conn)
}

// smbProbe is the multi-protocol SMB1 NEGOTIATE that every SMB server accepts (MS-SMB2
// 3.3.5.3.1): a server that speaks SMB2 answers with an SMB2 packet, an SMB1-only server
// answers in SMB1 choosing "NT LM 0.12".
var smbProbe = func() []byte {
	dialects := []string{"NT LM 0.12", "SMB 2.002", "SMB 2.???"}
	var body []byte
	for _, d := range dialects {
		body = append(body, 0x02)
		body = append(body, d...)
		body = append(body, 0)
	}
	header := []byte{0xFF, 'S', 'M', 'B', 0x72, 0, 0, 0, 0, 0x18, 0x01, 0xC8}
	header = append(header, make([]byte, 20)...) // PID high, signature, reserved, TID, PID, UID, MID.
	packet := append(header, 0)                  // WordCount
	packet = append(packet, byte(len(body)), byte(len(body)>>8))
	packet = append(packet, body...)
	frame := []byte{0, byte(len(packet) >> 16), byte(len(packet) >> 8), byte(len(packet))}
	return append(frame, packet...)
}()

// probeSMB reports whether the server answers the probe in SMB1, so speaks nothing
// newer. Only a failure to connect is an error: on any other answer, or none, the SMB2
// client tries as before.
func probeSMB(ctx context.Context, address string) (bool, error) {
	conn, err := netDialer{}.DialContext(ctx, "tcp", address)
	if err != nil {
		return false, err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	_ = conn.SetDeadline(time.Now().Add(HeaderTimeout))
	if _, err := conn.Write(smbProbe); err != nil {
		return false, nil
	}
	reply := make([]byte, 8) // The frame length and the protocol of the reply.
	if _, err := io.ReadFull(conn, reply); err != nil {
		return false, nil
	}
	return reply[0] == 0 && string(reply[4:8]) == "\xffSMB", nil
}
