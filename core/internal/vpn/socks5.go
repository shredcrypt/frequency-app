package vpn

import (
	"context"
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

// DialFunc dials a destination strictly through the WireGuard netstack tunnel.
type DialFunc func(ctx context.Context, network, host string, port uint16) (net.Conn, error)

// SOCKS5Proxy is an authenticated loopback SOCKS5 server wired exclusively to one WireGuard tunnel.
// Closing the proxy immediately tears down both the listener and all active relayed connections
// (fail-closed kill switch).
type SOCKS5Proxy struct {
	ln       net.Listener
	port     int
	username []byte
	password []byte
	dial     DialFunc

	mu          sync.Mutex
	closed      bool
	paused      atomic.Bool
	domainDials atomic.Int64
	ipDials     atomic.Int64
	active      map[net.Conn]struct{}
	wg          sync.WaitGroup
	ctx         context.Context
	cancel      context.CancelFunc
}

func NewSOCKS5Proxy(username, password string, dial DialFunc) (*SOCKS5Proxy, error) {
	if username == "" || password == "" {
		return nil, errors.New("socks5 credentials required")
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	addr, _ := ln.Addr().(*net.TCPAddr)
	ctx, cancel := context.WithCancel(context.Background())
	p := &SOCKS5Proxy{
		ln:       ln,
		port:     addr.Port,
		username: []byte(username),
		password: []byte(password),
		dial:     dial,
		active:   map[net.Conn]struct{}{},
		ctx:      ctx,
		cancel:   cancel,
	}
	p.wg.Add(1)
	go p.serve()
	return p, nil
}

func (p *SOCKS5Proxy) Port() int { return p.port }

func (p *SOCKS5Proxy) Stats() (domainDials, ipDials int64) {
	return p.domainDials.Load(), p.ipDials.Load()
}

// SetPaused blocks new outbound tunnel dials and drops in-flight relays while keeping the
// loopback listener alive on the same port (fail-closed during short reconnects).
func (p *SOCKS5Proxy) SetPaused(on bool) {
	p.paused.Store(on)
	if on {
		p.dropActive()
	}
}

func (p *SOCKS5Proxy) dropActive() {
	p.mu.Lock()
	conns := make([]net.Conn, 0, len(p.active))
	for c := range p.active {
		conns = append(conns, c)
	}
	p.mu.Unlock()
	for _, c := range conns {
		_ = c.Close()
	}
}

func (p *SOCKS5Proxy) Close() error {
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		p.wg.Wait()
		return nil
	}
	p.closed = true
	conns := make([]net.Conn, 0, len(p.active))
	for c := range p.active {
		conns = append(conns, c)
	}
	p.mu.Unlock()

	p.cancel()
	err := p.ln.Close()
	for _, c := range conns {
		_ = c.Close()
	}
	p.wg.Wait()
	return err
}

func (p *SOCKS5Proxy) track(c net.Conn) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return false
	}
	p.active[c] = struct{}{}
	return true
}

func (p *SOCKS5Proxy) untrack(c net.Conn) {
	p.mu.Lock()
	delete(p.active, c)
	p.mu.Unlock()
	_ = c.Close()
}

func (p *SOCKS5Proxy) serve() {
	defer p.wg.Done()
	for {
		c, err := p.ln.Accept()
		if err != nil {
			return
		}
		if !p.track(c) {
			_ = c.Close()
			continue
		}
		p.wg.Add(1)
		go func(conn net.Conn) {
			defer p.wg.Done()
			defer p.untrack(conn)
			p.handle(conn)
		}(c)
	}
}

func (p *SOCKS5Proxy) handle(c net.Conn) {
	// Bound handshake + dial setup; cleared once the tunnel relay starts.
	_ = c.SetDeadline(time.Now().Add(20 * time.Second))

	var hdr [2]byte
	if _, err := io.ReadFull(c, hdr[:]); err != nil || hdr[0] != 0x05 {
		return
	}
	nMethods := int(hdr[1])
	if nMethods <= 0 {
		return
	}
	methods := make([]byte, nMethods)
	if _, err := io.ReadFull(c, methods); err != nil {
		return
	}
	hasUserPass := false
	for _, m := range methods {
		if m == 0x02 {
			hasUserPass = true
			break
		}
	}
	if !hasUserPass {
		_, _ = c.Write([]byte{0x05, 0xFF})
		return
	}
	if _, err := c.Write([]byte{0x05, 0x02}); err != nil {
		return
	}

	// RFC 1929 Username/Password authentication.
	var verLen [2]byte
	if _, err := io.ReadFull(c, verLen[:]); err != nil || verLen[0] != 0x01 {
		return
	}
	uBuf := make([]byte, int(verLen[1]))
	if _, err := io.ReadFull(c, uBuf); err != nil {
		return
	}
	var pLen [1]byte
	if _, err := io.ReadFull(c, pLen[:]); err != nil {
		return
	}
	pBuf := make([]byte, int(pLen[0]))
	if _, err := io.ReadFull(c, pBuf); err != nil {
		return
	}
	uOK := subtle.ConstantTimeCompare(uBuf, p.username) == 1
	pOK := subtle.ConstantTimeCompare(pBuf, p.password) == 1
	if !(uOK && pOK) {
		_, _ = c.Write([]byte{0x01, 0x01})
		return
	}
	if _, err := c.Write([]byte{0x01, 0x00}); err != nil {
		return
	}

	// SOCKS5 request header: VER(1) CMD(1) RSV(1) ATYP(1).
	var req [4]byte
	if _, err := io.ReadFull(c, req[:]); err != nil || req[0] != 0x05 {
		return
	}
	if req[1] != 0x01 { // CONNECT only (never BIND / UDP ASSOCIATE).
		writeReply(c, 0x07)
		return
	}

	var host, netHint string
	switch req[3] {
	case 0x01: // IPv4
		var ip [4]byte
		if _, err := io.ReadFull(c, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
		netHint = "tcp4"
	case 0x03: // Domain name (resolved inside the tunnel)
		var l [1]byte
		if _, err := io.ReadFull(c, l[:]); err != nil {
			return
		}
		if l[0] == 0 {
			writeReply(c, 0x01)
			return
		}
		dom := make([]byte, int(l[0]))
		if _, err := io.ReadFull(c, dom); err != nil {
			return
		}
		host = string(dom)
		netHint = "tcp"
	case 0x04: // IPv6
		var ip [16]byte
		if _, err := io.ReadFull(c, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
		netHint = "tcp6"
	default:
		writeReply(c, 0x08)
		return
	}

	var portBuf [2]byte
	if _, err := io.ReadFull(c, portBuf[:]); err != nil {
		return
	}
	port := binary.BigEndian.Uint16(portBuf[:])
	if port == 0 {
		writeReply(c, 0x01)
		return
	}
	if p.paused.Load() {
		writeReply(c, 0x03)
		return
	}
	if req[3] == 0x03 {
		p.domainDials.Add(1)
	} else {
		p.ipDials.Add(1)
	}

	dialCtx, cancel := context.WithTimeout(p.ctx, 15*time.Second)
	remote, err := p.dial(dialCtx, netHint, host, port)
	cancel()
	if err != nil {
		writeReply(c, socksErrorCode(err))
		return
	}
	// Paused while this was dialing: it must not slip through.
	if p.paused.Load() || !p.track(remote) {
		_ = remote.Close()
		writeReply(c, 0x01)
		return
	}
	defer p.untrack(remote)
	if p.paused.Load() { // paused in between: dropActive may have run before this one was tracked
		writeReply(c, 0x03)
		return
	}

	if err := writeReply(c, 0x00); err != nil {
		return
	}
	_ = c.SetDeadline(time.Time{})

	// Relay bidirectionally; closing either side interrupts the other cleanly on disconnect or Stop().
	done := make(chan struct{}, 2)
	go func() {
		_, _ = io.Copy(remote, c)
		if tc, ok := remote.(interface{ CloseWrite() error }); ok {
			_ = tc.CloseWrite()
		}
		done <- struct{}{}
	}()
	go func() {
		_, _ = io.Copy(c, remote)
		if tc, ok := c.(interface{ CloseWrite() error }); ok {
			_ = tc.CloseWrite()
		}
		done <- struct{}{}
	}()
	<-done
	// Wait briefly for half-closed direction, or exit immediately if proxy is closing.
	select {
	case <-done:
	case <-p.ctx.Done():
	case <-time.After(1500 * time.Millisecond):
	}
}

func writeReply(c net.Conn, rep byte) error {
	_, err := c.Write([]byte{0x05, rep, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
	return err
}

func socksErrorCode(err error) byte {
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		return 0x04
	}
	s := err.Error()
	switch {
	case containsFold(s, "refused"):
		return 0x05
	case containsFold(s, "unreachable"), containsFold(s, "no such host"), containsFold(s, "no suitable address"):
		return 0x04
	default:
		return 0x01
	}
}

func containsFold(s, sub string) bool {
	if len(sub) > len(s) {
		return false
	}
	for i := 0; i <= len(s)-len(sub); i++ {
		match := true
		for j := 0; j < len(sub); j++ {
			a, b := s[i+j], sub[j]
			if a >= 'A' && a <= 'Z' {
				a += 'a' - 'A'
			}
			if b >= 'A' && b <= 'Z' {
				b += 'a' - 'A'
			}
			if a != b {
				match = false
				break
			}
		}
		if match {
			return true
		}
	}
	return false
}

// joinHostPort formats host and numeric port cleanly (for netstack dialing).
func joinHostPort(host string, port uint16) string {
	return net.JoinHostPort(host, strconv.Itoa(int(port)))
}
