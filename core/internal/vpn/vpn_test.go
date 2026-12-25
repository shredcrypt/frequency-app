package vpn

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"frequency/core/internal/store"
	"golang.org/x/crypto/curve25519"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

func genWGKeyPair(t *testing.T) (privB64, pubB64 string, privHex, pubHex string) {
	t.Helper()
	var priv [32]byte
	if _, err := rand.Read(priv[:]); err != nil {
		t.Fatal(err)
	}
	priv[0] &= 248
	priv[31] &= 127
	priv[31] |= 64
	pub, err := curve25519.X25519(priv[:], curve25519.Basepoint)
	if err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(priv[:]),
		base64.StdEncoding.EncodeToString(pub),
		hex.EncodeToString(priv[:]),
		hex.EncodeToString(pub)
}

func openTestStore(t *testing.T) *store.Store {
	t.Helper()
	key := bytes.Repeat([]byte{7}, 32)
	st, err := store.New(filepath.Join(t.TempDir(), "test.db"), key)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	return st
}

func TestParseConfigAndSecurity(t *testing.T) {
	priv1, pub1, _, _ := genWGKeyPair(t)
	_, peerPub, _, _ := genWGKeyPair(t)
	_, pskB64, _, _ := genWGKeyPair(t)

	raw := fmt.Sprintf(`
# ProtonVPN-style config
[Interface]
PrivateKey = %s # inline comment
Address = 10.2.0.2/32, 2a07:b944::2:2/128
DNS = 10.2.0.1, 2a07:b944::2:1
PostUp = rm -rf /tmp/evil

[Peer]
PublicKey = %s
PresharedKey = %s
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = 203.0.113.66:51820
PersistentKeepalive = 25
`, priv1, peerPub, pskB64)

	cfg, err := ParseConfig(raw)
	if err != nil {
		t.Fatalf("ParseConfig failed: %v", err)
	}
	defer cfg.Wipe()

	if cfg.ClientPublicKey != pub1 {
		t.Fatalf("derived public key mismatch: got %q want %q", cfg.ClientPublicKey, pub1)
	}
	if !cfg.HasIPv4 || !cfg.HasIPv6 {
		t.Fatalf("expected dual-stack, got ipv4=%v ipv6=%v", cfg.HasIPv4, cfg.HasIPv6)
	}
	if cfg.MTU != 1280 {
		t.Fatalf("expected default MTU 1280, got %d", cfg.MTU)
	}
	if len(cfg.DNS) != 2 {
		t.Fatalf("expected 2 DNS servers, got %v", cfg.DNS)
	}
	uapi := cfg.UAPI("")
	if !strings.Contains(uapi, "preshared_key=") || !strings.Contains(uapi, "endpoint=203.0.113.66:51820") {
		t.Fatalf("unexpected UAPI: %s", uapi)
	}

	// IPv4-only config must drop IPv6 DNS if present, and keep HasIPv6=false.
	v4Raw := fmt.Sprintf(`
[Interface]
PrivateKey = %s
Address = 10.2.0.2/32
DNS = 10.2.0.1, 2a07:b944::2:1
MTU = 1500
[Peer]
PublicKey = %s
Endpoint = 203.0.113.219:51820
`, priv1, peerPub)
	v4Cfg, err := ParseConfig(v4Raw)
	if err != nil {
		t.Fatalf("v4 ParseConfig failed: %v", err)
	}
	defer v4Cfg.Wipe()
	if v4Cfg.HasIPv6 || !v4Cfg.HasIPv4 {
		t.Fatalf("expected IPv4-only, got v4=%v v6=%v", v4Cfg.HasIPv4, v4Cfg.HasIPv6)
	}
	if v4Cfg.MTU != 1420 {
		t.Fatalf("expected clamped MTU 1420, got %d", v4Cfg.MTU)
	}
	if len(v4Cfg.DNS) != 1 || !v4Cfg.DNS[0].Is4() {
		t.Fatalf("expected single IPv4 DNS, got %v", v4Cfg.DNS)
	}

	// Errors must NEVER leak PrivateKey or PresharedKey.
	badRaw := fmt.Sprintf(`
[Interface]
PrivateKey = %s
Address = not-an-ip
[Peer]
PublicKey = %s
PresharedKey = %s
Endpoint = 1.2.3.4:51820
`, priv1, peerPub, pskB64)
	if _, err := ParseConfig(badRaw); err == nil {
		t.Fatal("expected error for bad address")
	} else if strings.Contains(err.Error(), priv1) || strings.Contains(err.Error(), pskB64) {
		t.Fatalf("error leaked secret material: %v", err)
	}
}

func TestStoreImportDedupAndEncryption(t *testing.T) {
	st := openTestStore(t)
	mgr := NewManager(st, nil)
	ctx := context.Background()

	priv1, _, _, _ := genWGKeyPair(t)
	priv2, _, _, _ := genWGKeyPair(t)
	_, peerPub, _, _ := genWGKeyPair(t)

	conf1 := fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.2.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 203.0.113.66:51820\n", priv1, peerPub)
	conf2 := fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.2.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 203.0.113.65:51820\n", priv2, peerPub)

	out1, err := mgr.Import(ctx, "US-1", conf1)
	if err != nil {
		t.Fatal(err)
	}
	if out1.AlreadyExisted {
		t.Fatal("first import should not be marked AlreadyExisted")
	}

	// Re-importing identical key+endpoint returns existing entry instead of duplicating.
	outDup, err := mgr.Import(ctx, "US-1 copy", conf1)
	if err != nil {
		t.Fatal(err)
	}
	if !outDup.AlreadyExisted || outDup.Tunnel.ID != out1.Tunnel.ID {
		t.Fatalf("expected deduplicated tunnel %s, got %+v", out1.Tunnel.ID, outDup)
	}

	// Same name with different key/endpoint gets a unique suffix.
	out2, err := mgr.Import(ctx, "US-1", conf2)
	if err != nil {
		t.Fatal(err)
	}
	if out2.AlreadyExisted || out2.Tunnel.Name != "US-1 (2)" {
		t.Fatalf("expected renamed tunnel 'US-1 (2)', got %+v", out2)
	}

	list, err := mgr.List(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(list) != 2 {
		t.Fatalf("expected 2 tunnels, got %d", len(list))
	}
}

func TestSOCKS5AuthRemoteDNSAndKillSwitch(t *testing.T) {
	// Echo TCP server on localhost acting as our remote destination.
	echoLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer echoLn.Close()
	echoAddr := echoLn.Addr().(*net.TCPAddr)
	go func() {
		for {
			c, err := echoLn.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = io.Copy(conn, conn)
			}(c)
		}
	}()

	var dialedHost, dialedNet string
	proxy, err := NewSOCKS5Proxy("user1", "pass1", func(ctx context.Context, network, host string, port uint16) (net.Conn, error) {
		dialedNet = network
		dialedHost = host
		return (&net.Dialer{}).DialContext(ctx, "tcp4", joinHostPort("127.0.0.1", uint16(echoAddr.Port)))
	})
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()

	addr := fmt.Sprintf("127.0.0.1:%d", proxy.Port())

	// 1. Reject No-Auth (0x00).
	c1, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = c1.Write([]byte{0x05, 0x01, 0x00})
	var resp [2]byte
	if _, err := io.ReadFull(c1, resp[:]); err != nil || resp[1] != 0xFF {
		t.Fatalf("expected 0xFF rejection for no-auth, got %x err=%v", resp, err)
	}
	_ = c1.Close()

	// 2. Reject wrong password.
	c2, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = c2.Write([]byte{0x05, 0x01, 0x02})
	_, _ = io.ReadFull(c2, resp[:])
	_, _ = c2.Write([]byte{0x01, 0x05, 'u', 's', 'e', 'r', '1', 0x05, 'w', 'r', 'o', 'n', 'g'})
	if _, err := io.ReadFull(c2, resp[:]); err != nil || resp[1] == 0x00 {
		t.Fatalf("expected auth failure, got %x err=%v", resp, err)
	}
	_ = c2.Close()

	// 3. Valid auth + domain name (ATYP=0x03) + relay + kill switch on Close().
	c3, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c3.Close()
	_, _ = c3.Write([]byte{0x05, 0x01, 0x02})
	_, _ = io.ReadFull(c3, resp[:])
	_, _ = c3.Write([]byte{0x01, 0x05, 'u', 's', 'e', 'r', '1', 0x05, 'p', 'a', 's', 's', '1'})
	if _, err := io.ReadFull(c3, resp[:]); err != nil || resp[1] != 0x00 {
		t.Fatalf("expected auth ok, got %x err=%v", resp, err)
	}
	domain := "instagram.com"
	req := make([]byte, 0, 7+len(domain))
	req = append(req, 0x05, 0x01, 0x00, 0x03, byte(len(domain)))
	req = append(req, []byte(domain)...)
	var pb [2]byte
	binary.BigEndian.PutUint16(pb[:], 443)
	req = append(req, pb[:]...)
	_, _ = c3.Write(req)

	var rep [10]byte
	if _, err := io.ReadFull(c3, rep[:]); err != nil || rep[1] != 0x00 {
		t.Fatalf("expected CONNECT success, got %x err=%v", rep, err)
	}
	if dialedHost != domain || dialedNet != "tcp" {
		t.Fatalf("expected remote DNS domain %q, got host=%q net=%q", domain, dialedHost, dialedNet)
	}
	_, _ = c3.Write([]byte("ping"))
	var pong [4]byte
	if _, err := io.ReadFull(c3, pong[:]); err != nil || string(pong[:]) != "ping" {
		t.Fatalf("echo failed: %q err=%v", pong, err)
	}

	// Kill switch: closing proxy closes active connection immediately.
	if err := proxy.Close(); err != nil {
		t.Fatal(err)
	}
	_ = c3.SetReadDeadline(time.Now().Add(time.Second))
	var one [1]byte
	if _, err := c3.Read(one[:]); err == nil {
		t.Fatal("expected active connection to close when proxy closed")
	}
}

func TestLoopbackWireGuardEndToEnd(t *testing.T) {
	// Stand up a real local WireGuard peer ("VPN server") using netstack over 127.0.0.1 UDP.
	cPrivB64, _, _, cPubHex := genWGKeyPair(t)
	_, sPubB64, sPrivHex, _ := genWGKeyPair(t)

	sTun, sNet, err := netstack.CreateNetTUN(
		[]netip.Addr{netip.MustParseAddr("10.77.0.1")},
		[]netip.Addr{netip.MustParseAddr("1.1.1.1")},
		1280,
	)
	if err != nil {
		t.Fatal(err)
	}
	sDev := device.NewDevice(sTun, conn.NewDefaultBind(), &device.Logger{
		Verbosef: device.DiscardLogf,
		Errorf:   device.DiscardLogf,
	})
	defer sDev.Close()

	sUAPI := fmt.Sprintf("private_key=%s\nlisten_port=0\nreplace_peers=true\npublic_key=%s\nallowed_ip=10.77.0.2/32\n", sPrivHex, cPubHex)
	if err := sDev.IpcSet(sUAPI); err != nil {
		t.Fatal(err)
	}
	if err := sDev.Up(); err != nil {
		t.Fatal(err)
	}
	// Read assigned listen_port from server UAPI.
	sGet, err := sDev.IpcGet()
	if err != nil {
		t.Fatal(err)
	}
	var listenPort string
	for _, line := range strings.Split(sGet, "\n") {
		if p, ok := strings.CutPrefix(strings.TrimSpace(line), "listen_port="); ok {
			listenPort = p
		}
	}
	if listenPort == "" || listenPort == "0" {
		t.Fatalf("unexpected server listen port in:\n%s", sGet)
	}

	// Serve HTTP strictly inside the VPN server's virtual netstack interface (10.77.0.1:8080).
	ln, err := sNet.ListenTCPAddrPort(netip.MustParseAddrPort("10.77.0.1:8080"))
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = fmt.Fprintf(w, "wg-ok:%s", r.RemoteAddr)
	})}
	go func() { _ = srv.Serve(ln) }()
	defer srv.Close()

	st := openTestStore(t)
	var states []string
	mgr := NewManager(st, func(s TunnelStatus) {
		states = append(states, s.State)
	})
	// Hook probe to talk to the local WireGuard server over the tunnel!
	mgr.probeHook = func(ctx context.Context, tnet *netstack.Net, hasIPv6 bool) (ProbeResult, error) {
		c := &http.Client{
			Transport: &http.Transport{
				DialContext: func(dctx context.Context, network, addr string) (net.Conn, error) {
					return tnet.DialContext(dctx, "tcp4", addr)
				},
			},
		}
		resp, err := c.Get("http://10.77.0.1:8080/probe")
		if err != nil {
			return ProbeResult{}, err
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		if !strings.HasPrefix(string(b), "wg-ok:") {
			return ProbeResult{}, fmt.Errorf("unexpected probe body %q", b)
		}
		return ProbeResult{ExitIP: "198.51.100.42", Country: "US", LatencyMS: 5}, nil
	}

	conf := fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.77.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 127.0.0.1:%s\n", cPrivB64, sPubB64, listenPort)
	ctx := context.Background()
	imp, err := mgr.Import(ctx, "LoopbackWG", conf)
	if err != nil {
		t.Fatal(err)
	}
	res, err := mgr.Start(ctx, imp.Tunnel.ID)
	if err != nil {
		t.Fatalf("Manager.Start failed: %v", err)
	}
	if res.ExitIP != "198.51.100.42" || res.Port == 0 || res.Username == "" || res.Password == "" {
		t.Fatalf("unexpected start result: %+v", res)
	}

	// Send real HTTP traffic through the SOCKS5 proxy -> client netstack -> WireGuard crypto -> server netstack!
	socksConn, err := net.Dial("tcp4", fmt.Sprintf("127.0.0.1:%d", res.Port))
	if err != nil {
		t.Fatal(err)
	}
	_, _ = socksConn.Write([]byte{0x05, 0x01, 0x02})
	var r2 [2]byte
	_, _ = io.ReadFull(socksConn, r2[:])
	authReq := []byte{0x01, byte(len(res.Username))}
	authReq = append(authReq, []byte(res.Username)...)
	authReq = append(authReq, byte(len(res.Password)))
	authReq = append(authReq, []byte(res.Password)...)
	_, _ = socksConn.Write(authReq)
	_, _ = io.ReadFull(socksConn, r2[:])
	if r2[1] != 0x00 {
		t.Fatalf("SOCKS5 auth failed: %x", r2)
	}
	// CONNECT 10.77.0.1:8080
	var pb [2]byte
	binary.BigEndian.PutUint16(pb[:], 8080)
	_, _ = socksConn.Write([]byte{0x05, 0x01, 0x00, 0x01, 10, 77, 0, 1, pb[0], pb[1]})
	var rep [10]byte
	if _, err := io.ReadFull(socksConn, rep[:]); err != nil || rep[1] != 0x00 {
		t.Fatalf("SOCKS5 connect over WG failed: %x err=%v", rep, err)
	}
	_, _ = socksConn.Write([]byte("GET /hello HTTP/1.0\r\nHost: 10.77.0.1\r\n\r\n"))
	httpRaw, _ := io.ReadAll(socksConn)
	_ = socksConn.Close()
	if !strings.Contains(string(httpRaw), "wg-ok:10.77.0.2:") {
		t.Fatalf("expected HTTP response through WireGuard tunnel from 10.77.0.2, got:\n%s", httpRaw)
	}

	mgr.StopAll()
	list, _ := mgr.List(ctx)
	if len(list) != 1 || list[0].State != StateStopped {
		t.Fatalf("expected stopped state after StopAll, got %+v", list)
	}
}

func TestNetworkChangedConcurrentWithStop(t *testing.T) {
	cPrivB64, _, _, _ := genWGKeyPair(t)
	_, sPubB64, _, _ := genWGKeyPair(t)
	st := openTestStore(t)
	mgr := NewManager(st, nil)
	mgr.probeHook = func(ctx context.Context, tnet *netstack.Net, hasIPv6 bool) (ProbeResult, error) {
		return ProbeResult{ExitIP: "198.51.100.77", Country: "US", LatencyMS: 2}, nil
	}
	conf := fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.77.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 127.0.0.1:51820\n", cPrivB64, sPubB64)
	imp, err := mgr.Import(context.Background(), "RaceWG", conf)
	if err != nil {
		t.Fatal(err)
	}

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		for i := 0; i < 50; i++ {
			_, _ = mgr.Start(context.Background(), imp.Tunnel.ID)
			mgr.Stop(imp.Tunnel.ID)
		}
	}()
	go func() {
		defer wg.Done()
		for i := 0; i < 80; i++ {
			mgr.NetworkChanged()
			time.Sleep(time.Millisecond)
		}
	}()
	wg.Wait()
	mgr.StopAll()
}

func TestStartImmediatelyAfterStopDuringConnect(t *testing.T) {
	cPrivB64, _, _, _ := genWGKeyPair(t)
	_, sPubB64, _, _ := genWGKeyPair(t)
	st := openTestStore(t)
	mgr := NewManager(st, nil)

	firstEntered := make(chan struct{})
	var attempt atomic.Int32
	mgr.probeHook = func(ctx context.Context, tnet *netstack.Net, hasIPv6 bool) (ProbeResult, error) {
		cur := attempt.Add(1)
		if cur == 1 {
			close(firstEntered)
			<-ctx.Done()
			return ProbeResult{}, ctx.Err()
		}
		return ProbeResult{ExitIP: "198.51.100.88", Country: "GB", LatencyMS: 3}, nil
	}
	conf := fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.77.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 127.0.0.1:51820\n", cPrivB64, sPubB64)
	imp, err := mgr.Import(context.Background(), "RestartWG", conf)
	if err != nil {
		t.Fatal(err)
	}

	firstDone := make(chan error, 1)
	go func() {
		_, err := mgr.Start(context.Background(), imp.Tunnel.ID)
		firstDone <- err
	}()
	<-firstEntered
	mgr.Stop(imp.Tunnel.ID)

	res, err := mgr.Start(context.Background(), imp.Tunnel.ID)
	if err != nil {
		t.Fatalf("second Start right after Stop failed: %v", err)
	}
	if res.ExitIP != "198.51.100.88" {
		t.Fatalf("unexpected exit IP: %+v", res)
	}
	<-firstDone
	mgr.StopAll()
}

func TestCheckRetriesAndKeepsFreshTunnelAlive(t *testing.T) {
	cPrivB64, _, _, _ := genWGKeyPair(t)
	_, sPubB64, _, _ := genWGKeyPair(t)
	st := openTestStore(t)
	mgr := NewManager(st, nil)

	var calls int
	var probeMu sync.Mutex
	mgr.probeHook = func(ctx context.Context, tnet *netstack.Net, hasIPv6 bool) (ProbeResult, error) {
		probeMu.Lock()
		defer probeMu.Unlock()
		calls++
		if calls == 1 || calls == 3 || calls == 4 {
			if calls == 1 {
				return ProbeResult{ExitIP: "198.51.100.99", Country: "US", LatencyMS: 2}, nil
			}
			return ProbeResult{ExitIP: "198.51.100.99", Country: "US", LatencyMS: 2}, nil
		}
		return ProbeResult{}, errors.New("temporary probe timeout")
	}

	conf := fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.77.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 127.0.0.1:51820\n", cPrivB64, sPubB64)
	imp, err := mgr.Import(context.Background(), "CheckWG", conf)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := mgr.Start(context.Background(), imp.Tunnel.ID); err != nil {
		t.Fatal(err)
	}

	// First Check call hits fail (#2) then retry success (#3).
	chk, err := mgr.Check(context.Background(), imp.Tunnel.ID)
	if err != nil {
		t.Fatalf("expected retry in Check to succeed, got %v", err)
	}
	if chk.ExitIP != "198.51.100.99" {
		t.Fatalf("unexpected Check exit IP: %+v", chk)
	}

	// Make both Check attempts fail; with zero/fresh handshake age (<180s), Check must NOT disconnect tunnel.
	mgr.probeHook = func(ctx context.Context, tnet *netstack.Net, hasIPv6 bool) (ProbeResult, error) {
		return ProbeResult{}, errors.New("probe server unreachable")
	}
	_, err = mgr.Check(context.Background(), imp.Tunnel.ID)
	if err == nil {
		t.Fatal("expected Check error when both probes fail")
	}
	list, _ := mgr.List(context.Background())
	if len(list) != 1 || list[0].State != StateConnected {
		t.Fatalf("expected tunnel to stay connected on check server blip, got %+v", list)
	}
	mgr.StopAll()
}

func TestFriendlyTunnelErrorsHaveNoJargon(t *testing.T) {
	cases := []error{
		context.DeadlineExceeded,
		errors.New(`Get "https://icanhazip.com": context deadline exceeded`),
		errors.New("tunnel DNS failed: lookup instagram.com: no such host"),
		errors.New("dial tcp 203.0.113.71:443: connect: connection refused"),
		context.Canceled,
		errors.New("EOF"),
	}
	for _, err := range cases {
		msg := friendlyTunnelError("US-1", err)
		for _, bad := range []string{"http://", "https://", "context ", "deadline exceeded", "EOF", "dial ", "icanhazip", "wireguard", "webrtc"} {
			if containsFold(msg, bad) {
				t.Fatalf("friendlyTunnelError leaked jargon %q in %q (raw=%v)", bad, msg, err)
			}
		}
	}
}

func TestMonitorDetectsExitIPChangeOnTick(t *testing.T) {
	cPrivB64, _, _, _ := genWGKeyPair(t)
	_, sPubB64, _, _ := genWGKeyPair(t)
	st := openTestStore(t)

	changedCh := make(chan string, 8)
	var currentIP atomic.Value
	currentIP.Store("198.51.100.10")

	mgr := NewManager(st, func(s TunnelStatus) {
		if s.State == StateConnected && s.ExitIP != "" {
			select {
			case changedCh <- s.ExitIP:
			default:
			}
		}
	})
	mgr.monitorInterval = 30 * time.Millisecond
	mgr.probeHook = func(ctx context.Context, tnet *netstack.Net, hasIPv6 bool) (ProbeResult, error) {
		ip, _ := currentIP.Load().(string)
		return ProbeResult{ExitIP: ip, Country: "US", LatencyMS: 2}, nil
	}

	conf := fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.77.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 127.0.0.1:51820\n", cPrivB64, sPubB64)
	imp, err := mgr.Import(context.Background(), "MonitorWG", conf)
	if err != nil {
		t.Fatal(err)
	}
	res, err := mgr.Start(context.Background(), imp.Tunnel.ID)
	if err != nil || res.ExitIP != "198.51.100.10" {
		t.Fatalf("unexpected start result: %+v err=%v", res, err)
	}

	// Simulate tunnel exit IP changing mid-session.
	currentIP.Store("198.51.100.20")
	deadline := time.After(2 * time.Second)
	for {
		select {
		case ip := <-changedCh:
			if ip == "198.51.100.20" {
				mgr.StopAll()
				return
			}
		case <-deadline:
			mgr.StopAll()
			t.Fatal("timed out waiting for monitor tick to emit new exit IP")
		}
	}
}

func TestMonitorReconnectsInPlaceOnSameIP(t *testing.T) {
	cPrivB64, _, _, _ := genWGKeyPair(t)
	_, sPubB64, _, _ := genWGKeyPair(t)
	st := openTestStore(t)

	events := make(chan string, 16)
	var failMode atomic.Bool
	mgr := NewManager(st, func(s TunnelStatus) {
		select {
		case events <- s.State:
		default:
		}
	})
	mgr.monitorInterval = 25 * time.Millisecond
	mgr.monitorRetryDelay = 15 * time.Millisecond
	mgr.reconnectSteps = []time.Duration{200 * time.Millisecond, 200 * time.Millisecond, 200 * time.Millisecond, 200 * time.Millisecond}
	mgr.probeHook = func(ctx context.Context, tnet *netstack.Net, hasIPv6 bool) (ProbeResult, error) {
		if failMode.Load() {
			return ProbeResult{}, errors.New("temporary drop")
		}
		return ProbeResult{ExitIP: "198.51.100.55", Country: "US", LatencyMS: 2}, nil
	}

	conf := fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.77.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 127.0.0.1:51820\n", cPrivB64, sPubB64)
	imp, err := mgr.Import(context.Background(), "ReconnectWG", conf)
	if err != nil {
		t.Fatal(err)
	}
	res, err := mgr.Start(context.Background(), imp.Tunnel.ID)
	if err != nil {
		t.Fatal(err)
	}

	failMode.Store(true)
	waitState := func(want string) {
		t.Helper()
		dead := time.After(2 * time.Second)
		for {
			select {
			case s := <-events:
				if s == want {
					return
				}
			case <-dead:
				t.Fatalf("timed out waiting for state %q", want)
			}
		}
	}
	waitState(StateReconnecting)

	// While reconnecting, SOCKS5 port stays open but refuses dials fail-closed.
	c, err := net.Dial("tcp4", fmt.Sprintf("127.0.0.1:%d", res.Port))
	if err != nil {
		t.Fatalf("expected loopback port to stay bound while reconnecting: %v", err)
	}
	_, _ = c.Write([]byte{0x05, 0x01, 0x02})
	var r2 [2]byte
	_, _ = io.ReadFull(c, r2[:])
	authReq := append([]byte{0x01, byte(len(res.Username))}, []byte(res.Username)...)
	authReq = append(authReq, byte(len(res.Password)))
	authReq = append(authReq, []byte(res.Password)...)
	_, _ = c.Write(authReq)
	_, _ = io.ReadFull(c, r2[:])
	_, _ = c.Write([]byte{0x05, 0x01, 0x00, 0x01, 1, 1, 1, 1, 0, 80})
	var rep [10]byte
	if _, err := io.ReadFull(c, rep[:]); err != nil || rep[1] == 0x00 {
		_ = c.Close()
		t.Fatalf("expected SOCKS5 CONNECT refusal while paused/reconnecting, got rep=%x err=%v", rep, err)
	}
	_ = c.Close()

	// Network returns on the same IP: tunnel recovers on the same port without StateError.
	failMode.Store(false)
	waitState(StateConnected)
	mgr.StopAll()
}

func TestMonitorTripsKillSwitchAfterLongOutage(t *testing.T) {
	cPrivB64, _, _, _ := genWGKeyPair(t)
	_, sPubB64, _, _ := genWGKeyPair(t)
	st := openTestStore(t)

	events := make(chan string, 16)
	var failMode atomic.Bool
	mgr := NewManager(st, func(s TunnelStatus) {
		select {
		case events <- s.State:
		default:
		}
	})
	mgr.monitorInterval = 25 * time.Millisecond
	mgr.monitorRetryDelay = 15 * time.Millisecond
	mgr.reconnectSteps = []time.Duration{20 * time.Millisecond, 20 * time.Millisecond}
	mgr.probeHook = func(ctx context.Context, tnet *netstack.Net, hasIPv6 bool) (ProbeResult, error) {
		if failMode.Load() {
			return ProbeResult{}, errors.New("prolonged outage")
		}
		return ProbeResult{ExitIP: "198.51.100.66", Country: "US", LatencyMS: 2}, nil
	}

	conf := fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.77.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 127.0.0.1:51820\n", cPrivB64, sPubB64)
	imp, err := mgr.Import(context.Background(), "KillAfterGraceWG", conf)
	if err != nil {
		t.Fatal(err)
	}
	res, err := mgr.Start(context.Background(), imp.Tunnel.ID)
	if err != nil {
		t.Fatal(err)
	}

	failMode.Store(true)
	seenReconnecting := false
	dead := time.After(2 * time.Second)
	for {
		select {
		case s := <-events:
			if s == StateReconnecting {
				seenReconnecting = true
			} else if s == StateError {
				if !seenReconnecting {
					t.Fatal("expected StateReconnecting before StateError")
				}
				if _, derr := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", res.Port), 200*time.Millisecond); derr == nil {
					t.Fatal("expected SOCKS5 listener to be closed after kill switch")
				}
				mgr.StopAll()
				return
			}
		case <-dead:
			mgr.StopAll()
			t.Fatal("timed out waiting for StateError after grace window")
		}
	}
}

func TestSOCKS5ProxyCountsDomainAndIPDials(t *testing.T) {
	proxy, err := NewSOCKS5Proxy("u", "p", func(ctx context.Context, network, host string, port uint16) (net.Conn, error) {
		return nil, errors.New("dial refused")
	})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = proxy.Close() }()

	socksDial := func(targetReq []byte) {
		c, derr := net.Dial("tcp4", fmt.Sprintf("127.0.0.1:%d", proxy.Port()))
		if derr != nil {
			t.Fatal(derr)
		}
		defer func() { _ = c.Close() }()
		_, _ = c.Write([]byte{0x05, 0x01, 0x02})
		var r [2]byte
		_, _ = io.ReadFull(c, r[:])
		_, _ = c.Write([]byte{0x01, 0x01, 'u', 0x01, 'p'})
		_, _ = io.ReadFull(c, r[:])
		_, _ = c.Write(targetReq)
		var rep [10]byte
		_, _ = io.ReadFull(c, rep[:])
	}

	dom := append([]byte{0x05, 0x01, 0x00, 0x03, byte(len("cloudflare.com"))}, []byte("cloudflare.com")...)
	dom = append(dom, 0x01, 0xbb)
	socksDial(dom)

	domCount, ipCount := proxy.Stats()
	if domCount != 1 || ipCount != 0 {
		t.Fatalf("after domain dial expected (1, 0), got (%d, %d)", domCount, ipCount)
	}

	socksDial([]byte{0x05, 0x01, 0x00, 0x01, 1, 1, 1, 1, 0x01, 0xbb})
	domCount, ipCount = proxy.Stats()
	if domCount != 1 || ipCount != 1 {
		t.Fatalf("after IP dial expected (1, 1), got (%d, %d)", domCount, ipCount)
	}
}

func TestLookNowFindsDeadTunnelBeforeTheNextTick(t *testing.T) {
	cPrivB64, _, _, _ := genWGKeyPair(t)
	_, sPubB64, _, _ := genWGKeyPair(t)
	st := openTestStore(t)
	states := make(chan string, 32)
	mgr := NewManager(st, func(s TunnelStatus) { states <- s.State })
	mgr.monitorInterval = time.Hour // only LookNow can trigger a look
	mgr.monitorRetryDelay = 5 * time.Millisecond
	mgr.reconnectSteps = []time.Duration{5 * time.Millisecond, 5 * time.Millisecond}

	var mu sync.Mutex
	failures := 0
	mgr.probeHook = func(ctx context.Context, tnet *netstack.Net, hasIPv6 bool) (ProbeResult, error) {
		mu.Lock()
		defer mu.Unlock()
		if failures > 0 {
			failures--
			return ProbeResult{}, errors.New("no answer")
		}
		return ProbeResult{ExitIP: "198.51.100.99", Country: "US", LatencyMS: 2}, nil
	}
	mgr.LookNow("unknown") // must be harmless

	conf := fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.77.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 127.0.0.1:51820\n", cPrivB64, sPubB64)
	imp, err := mgr.Import(context.Background(), "LookWG", conf)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := mgr.Start(context.Background(), imp.Tunnel.ID); err != nil {
		t.Fatal(err)
	}
	defer mgr.StopAll()
	waitFor := func(want string) {
		t.Helper()
		deadline := time.After(5 * time.Second)
		for {
			select {
			case got := <-states:
				if got == want {
					return
				}
			case <-deadline:
				t.Fatalf("never became %s", want)
			}
		}
	}
	waitFor(StateConnected)

	mu.Lock()
	failures = 2 // the look and its retry; the first reconnect step answers again
	mu.Unlock()
	mgr.LookNow(imp.Tunnel.ID)
	waitFor(StateReconnecting)
	waitFor(StateConnected)
}

func TestChangedExitAddressIsHeldUntilApproved(t *testing.T) {
	for _, viaReconnect := range []bool{false, true} {
		t.Run(fmt.Sprintf("reconnect=%v", viaReconnect), func(t *testing.T) {
			cPrivB64, _, _, _ := genWGKeyPair(t)
			_, sPubB64, _, _ := genWGKeyPair(t)
			states := make(chan TunnelStatus, 64)
			mgr := NewManager(openTestStore(t), func(s TunnelStatus) { states <- s })
			mgr.monitorInterval = time.Hour
			mgr.monitorRetryDelay = time.Millisecond
			mgr.reconnectSteps = []time.Duration{time.Millisecond}
			var mu sync.Mutex
			ip, failures := "198.51.100.10", 0
			mgr.probeHook = func(context.Context, *netstack.Net, bool) (ProbeResult, error) {
				mu.Lock()
				defer mu.Unlock()
				if failures > 0 {
					failures--
					return ProbeResult{}, errors.New("no answer")
				}
				return ProbeResult{ExitIP: ip, Country: "US"}, nil
			}
			conf := fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.77.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 127.0.0.1:51820\n", cPrivB64, sPubB64)
			imp, err := mgr.Import(context.Background(), "HoldWG", conf)
			if err != nil {
				t.Fatal(err)
			}
			id := imp.Tunnel.ID
			res, err := mgr.Start(context.Background(), id)
			if err != nil {
				t.Fatal(err)
			}
			defer mgr.StopAll()
			if res.Held {
				t.Fatal("a fresh tunnel must not be held")
			}
			mgr.mu.Lock()
			socks := mgr.tunnels[id].socks
			mgr.mu.Unlock()

			mu.Lock()
			ip = "203.0.113.5"
			if viaReconnect {
				failures = 2
			}
			mu.Unlock()
			mgr.LookNow(id)
			deadline := time.After(5 * time.Second)
			for held := false; !held; {
				select {
				case st := <-states:
					held = st.State == StateConnected && st.ExitIP == "203.0.113.5"
					if held && !st.Held {
						t.Fatal("a changed address must be held")
					}
				case <-deadline:
					t.Fatal("never saw the new address")
				}
			}
			if !socks.paused.Load() {
				t.Fatal("traffic was let through before the new address was approved")
			}
			if mgr.Approve(id, "198.51.100.10") == nil || !socks.paused.Load() {
				t.Fatal("approving an old address must not let traffic through")
			}
			// Another look at the same new address doesn't lift the hold either.
			if _, err := mgr.Check(context.Background(), id); err != nil || !socks.paused.Load() {
				t.Fatalf("a check lifted the hold (err=%v)", err)
			}
			if err := mgr.Approve(id, "203.0.113.5"); err != nil || socks.paused.Load() {
				t.Fatalf("approval didn't let traffic through: %v", err)
			}
		})
	}
}

func TestOnlyFilesForAllTrafficAreImported(t *testing.T) {
	priv, _, _, _ := genWGKeyPair(t)
	_, pub, _, _ := genWGKeyPair(t)
	conf := func(addr, allowed string) string {
		return fmt.Sprintf("\ufeff[Interface]\r\nPrivateKey = %s\r\nAddress = %s\r\n[Peer]\r\nPublicKey = %s\r\nEndpoint = 203.0.113.66:51820\r\nAllowedIPs = %s\r\n", priv, addr, pub, allowed)
	}
	for _, c := range []struct {
		addr, allowed string
		ok            bool
	}{
		{"10.2.0.2/32", "0.0.0.0/0, ::/0", true},
		{"10.2.0.2/32", "0.0.0.0/1, 128.0.0.0/1", true},
		{"10.2.0.2/32", "10.0.0.0/8", false},
		{"2a07:b944::2:2/128", "::/0", false},
	} {
		_, err := NewManager(openTestStore(t), nil).Import(context.Background(), "x", conf(c.addr, c.allowed))
		if (err == nil) != c.ok {
			t.Errorf("import address=%s allowed=%s: err=%v", c.addr, c.allowed, err)
		}
		if err != nil && strings.Contains(err.Error(), priv) {
			t.Error("the error shows the private key")
		}
	}
}

func TestDNSLineAndProbeAnswers(t *testing.T) {
	for name, ok := range map[string]bool{"corp.example": true, "lan": true, "10.2.0": false, "10.2.0.300": false, "a_b": false, "x..y": false, "fe80::zz": false} {
		if isSearchDomain(name) != ok {
			t.Errorf("isSearchDomain(%q) = %v", name, !ok)
		}
	}
	cPrivB64, _, _, _ := genWGKeyPair(t)
	_, sPubB64, _, _ := genWGKeyPair(t)
	cfg, err := ParseConfig(fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.2.0.2/32\nDNS = 10.2.0.1, corp.example\n[Peer]\nPublicKey = %s\nEndpoint = 127.0.0.1:51820\n", cPrivB64, sPubB64))
	if err != nil || len(cfg.DNS) != 1 || cfg.DNS[0].String() != "10.2.0.1" {
		t.Fatalf("search domain in the DNS line: cfg=%v err=%v", cfg != nil, err)
	}
	for body, want := range map[string]string{"ip=198.51.100.7\nloc=US": "198.51.100.7", "ip=2001:db8::1\nloc=US": ""} {
		if got, _ := parseProbeResponse(body, true); got != want {
			t.Errorf("parseProbeResponse(%q) = %q", body, got)
		}
	}
}
