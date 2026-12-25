package vpn

import (
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"frequency/core/internal/store"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

const (
	StateStopped      = "stopped"
	StateConnecting   = "connecting"
	StateConnected    = "connected"
	StateReconnecting = "reconnecting"
	StateError        = "error"
)

// TunnelStatus is the non-secret runtime + config view of a WireGuard tunnel.
type TunnelStatus struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Endpoint string `json:"endpoint"`
	HasIPv6  bool   `json:"has_ipv6"`
	State    string `json:"state"`
	ExitIP   string `json:"exit_ip"`
	Country  string `json:"country"`
	Error    string `json:"error"`
	// Held: the exit address changed, so nothing is let through until the app has compared the new one (Approve).
	Held      bool  `json:"held"`
	CreatedAt int64 `json:"created_at"`
}

// StartResult includes ephemeral loopback SOCKS5 credentials kept strictly in-memory by Swift.
type StartResult struct {
	TunnelStatus
	Port     int    `json:"port"`
	Username string `json:"username"`
	Password string `json:"password"`
}

type ImportItem struct {
	Name   string `json:"name"`
	Config string `json:"config"`
}

type ImportOutcome struct {
	Tunnel         TunnelStatus `json:"tunnel"`
	AlreadyExisted bool         `json:"already_existed"`
}

type CheckResult struct {
	TunnelStatus
	LatencyMS   int   `json:"latency_ms"`
	DomainDials int64 `json:"domain_dials"`
	IPDials     int64 `json:"ip_dials"`
}

type ProbeResult struct {
	ExitIP    string
	Country   string
	LatencyMS int
}

type TunnelStore interface {
	ListVPNTunnels(ctx context.Context) ([]store.VPNTunnel, error)
	GetVPNTunnel(ctx context.Context, id string) (store.VPNTunnel, error)
	SaveVPNTunnel(ctx context.Context, t store.VPNTunnel) error
	DeleteVPNTunnel(ctx context.Context, id string) error
}

type managedTunnel struct {
	status        TunnelStatus
	hasIPv6       bool
	starting      chan struct{}
	startErr      error
	port          int
	username      string
	password      string
	devMu         sync.Mutex
	dev           *device.Device
	devClosed     bool
	tnet          *netstack.Net
	socks         *SOCKS5Proxy
	stopCh        chan struct{}
	reconnectWake chan struct{}
	lookNow       chan struct{}
	reconnecting  bool
	generation    uint64
}

func (mt *managedTunnel) bindUpdate() error {
	mt.devMu.Lock()
	defer mt.devMu.Unlock()
	if mt.dev == nil || mt.devClosed {
		return nil
	}
	return mt.dev.BindUpdate()
}

func (mt *managedTunnel) closeDev() {
	mt.devMu.Lock()
	if mt.devClosed || mt.dev == nil {
		mt.devMu.Unlock()
		return
	}
	mt.devClosed = true
	dev := mt.dev
	mt.dev = nil
	mt.devMu.Unlock()
	dev.Close()
}

type Manager struct {
	store   TunnelStore
	onState func(TunnelStatus)

	mu                sync.Mutex
	tunnels           map[string]*managedTunnel
	probeHook         func(ctx context.Context, tnet *netstack.Net, hasIPv6 bool) (ProbeResult, error)
	monitorInterval   time.Duration
	monitorRetryDelay time.Duration
	reconnectSteps    []time.Duration
}

func NewManager(st TunnelStore, onState func(TunnelStatus)) *Manager {
	return &Manager{
		store:             st,
		onState:           onState,
		tunnels:           map[string]*managedTunnel{},
		monitorInterval:   45 * time.Second,
		monitorRetryDelay: 2 * time.Second,
		reconnectSteps:    []time.Duration{3 * time.Second, 6 * time.Second, 10 * time.Second, 15 * time.Second},
	}
}

// List returns all saved tunnels merged with live runtime status (never secrets).
func (m *Manager) List(ctx context.Context) ([]TunnelStatus, error) {
	rows, err := m.store.ListVPNTunnels(ctx)
	if err != nil {
		return nil, err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]TunnelStatus, 0, len(rows))
	for _, r := range rows {
		if mt, ok := m.tunnels[r.ID]; ok {
			st := mt.status
			st.Name = r.Name
			st.Endpoint = r.Endpoint
			st.CreatedAt = r.CreatedAt
			out = append(out, st)
			continue
		}
		hasV6 := false
		if cfg, perr := ParseConfig(r.Config); perr == nil {
			hasV6 = cfg.HasIPv6
			cfg.Wipe()
		}
		out = append(out, TunnelStatus{
			ID:        r.ID,
			Name:      r.Name,
			Endpoint:  r.Endpoint,
			HasIPv6:   hasV6,
			State:     StateStopped,
			CreatedAt: r.CreatedAt,
		})
	}
	return out, nil
}

// Import validates and stores a WireGuard .conf into SQLCipher, deduplicating identical configs.
func (m *Manager) Import(ctx context.Context, name, rawConfig string) (ImportOutcome, error) {
	cfg, err := ParseConfig(rawConfig)
	if err != nil {
		return ImportOutcome{}, err
	}
	defer cfg.Wipe()
	if !cfg.CarriesAllIPv4() {
		return ImportOutcome{}, errors.New("This VPN file covers only part of the internet, or only IPv6. Use one that carries all traffic over IPv4.")
	}

	cleanName := strings.TrimSpace(name)
	if cleanName == "" {
		cleanName = cfg.Endpoint
	}
	identity := cfg.IdentityKey()

	existing, err := m.store.ListVPNTunnels(ctx)
	if err != nil {
		return ImportOutcome{}, err
	}
	usedNames := map[string]bool{}
	for _, e := range existing {
		usedNames[strings.ToLower(e.Name)] = true
		if e.PublicKey == identity {
			m.mu.Lock()
			st := TunnelStatus{
				ID:        e.ID,
				Name:      e.Name,
				Endpoint:  e.Endpoint,
				HasIPv6:   cfg.HasIPv6,
				State:     StateStopped,
				CreatedAt: e.CreatedAt,
			}
			if mt, ok := m.tunnels[e.ID]; ok {
				st = mt.status
			}
			m.mu.Unlock()
			return ImportOutcome{Tunnel: st, AlreadyExisted: true}, nil
		}
	}

	finalName := uniqueName(cleanName, usedNames)
	id := newRandomHex(16)
	now := store.Now()
	row := store.VPNTunnel{
		ID:        id,
		Name:      finalName,
		Config:    rawConfig,
		Endpoint:  cfg.Endpoint,
		PublicKey: identity,
		CreatedAt: now,
	}
	if err := m.store.SaveVPNTunnel(ctx, row); err != nil {
		return ImportOutcome{}, err
	}
	st := TunnelStatus{
		ID:        id,
		Name:      finalName,
		Endpoint:  cfg.Endpoint,
		HasIPv6:   cfg.HasIPv6,
		State:     StateStopped,
		CreatedAt: now,
	}
	m.emit(st)
	slog.Info("vpn: imported tunnel", "id", id, "name", finalName, "endpoint", cfg.Endpoint)
	return ImportOutcome{Tunnel: st, AlreadyExisted: false}, nil
}

func (m *Manager) Delete(ctx context.Context, id string) error {
	m.Stop(id)
	m.mu.Lock()
	delete(m.tunnels, id)
	m.mu.Unlock()
	if err := m.store.DeleteVPNTunnel(ctx, id); err != nil {
		return err
	}
	slog.Info("vpn: deleted tunnel", "id", id)
	return nil
}

// Start brings up the isolated WireGuard netstack + authenticated loopback SOCKS5 proxy and verifies
// the live exit IP through the tunnel before returning. Concurrent callers coalesce onto one startup.
func (m *Manager) Start(ctx context.Context, id string) (StartResult, error) {
	for {
		m.mu.Lock()
		mt := m.tunnels[id]
		if mt != nil && mt.status.State == StateConnected && mt.socks != nil && mt.tnet != nil && !isClosed(mt.stopCh) {
			res := StartResult{
				TunnelStatus: mt.status,
				Port:         mt.port,
				Username:     mt.username,
				Password:     mt.password,
			}
			m.mu.Unlock()
			return res, nil
		}
		if mt != nil && mt.starting != nil {
			ch := mt.starting
			wasStopped := isClosed(mt.stopCh)
			m.mu.Unlock()
			select {
			case <-ch:
				m.mu.Lock()
				cur := m.tunnels[id]
				if wasStopped || cur != mt || isClosed(mt.stopCh) || (cur != nil && cur.status.State == StateStopped) {
					m.mu.Unlock()
					continue
				}
				if cur != nil && cur.status.State == StateConnected && cur.socks != nil && cur.tnet != nil {
					res := StartResult{
						TunnelStatus: cur.status,
						Port:         cur.port,
						Username:     cur.username,
						Password:     cur.password,
					}
					m.mu.Unlock()
					return res, nil
				}
				err := errors.New("That VPN tunnel couldn't connect right now. Try again or pick another tunnel.")
				if cur != nil && cur.startErr != nil {
					err = cur.startErr
				}
				m.mu.Unlock()
				return StartResult{}, err
			case <-ctx.Done():
				return StartResult{}, ctx.Err()
			}
		}

		// No active start in progress — claim startup slot.
		row, err := m.store.GetVPNTunnel(ctx, id)
		if err != nil {
			m.mu.Unlock()
			if errors.Is(err, store.ErrNotFound) {
				return StartResult{}, errors.New("That VPN tunnel was removed.")
			}
			return StartResult{}, err
		}
		cfg, perr := ParseConfig(row.Config)
		if perr != nil {
			m.mu.Unlock()
			return StartResult{}, perr
		}

		var gen uint64 = 1
		var oldSocks *SOCKS5Proxy
		var oldMT *managedTunnel
		if mt != nil {
			// Detach any leftover resources before starting fresh.
			oldSocks, oldMT = m.detachLocked(mt)
			gen = mt.generation + 1
		}
		ch := make(chan struct{})
		mt = &managedTunnel{
			status: TunnelStatus{
				ID:        row.ID,
				Name:      row.Name,
				Endpoint:  row.Endpoint,
				HasIPv6:   cfg.HasIPv6,
				State:     StateConnecting,
				CreatedAt: row.CreatedAt,
			},
			hasIPv6:       cfg.HasIPv6,
			starting:      ch,
			stopCh:        make(chan struct{}),
			reconnectWake: make(chan struct{}, 1),
			lookNow:       make(chan struct{}, 1),
			generation:    gen,
		}
		m.tunnels[id] = mt
		connecting := mt.status // a Stop may change it as soon as the lock is gone
		m.mu.Unlock()
		closeDetached(oldSocks, oldMT)
		m.emit(connecting)

		res, startErr := m.bootTunnel(ctx, mt, gen, cfg)
		cfg.Wipe()

		m.mu.Lock()
		mt.startErr = startErr
		if mt.starting == ch {
			mt.starting = nil
			close(ch)
		}
		m.mu.Unlock()

		if startErr != nil {
			return StartResult{}, startErr
		}
		return res, nil
	}
}

func (m *Manager) bootTunnel(ctx context.Context, mt *managedTunnel, gen uint64, cfg *Config) (StartResult, error) {
	bootCtx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	go func() {
		select {
		case <-mt.stopCh:
			cancel()
		case <-bootCtx.Done():
		}
	}()

	resolvedEP, err := resolveEndpoint(bootCtx, cfg.Endpoint)
	if err != nil {
		return StartResult{}, m.failStart(mt, gen, err, friendlyTunnelError(mt.status.Name, fmt.Errorf("resolve %s: %w", cfg.Endpoint, err)))
	}

	tunDev, tnet, err := netstack.CreateNetTUN(cfg.Addresses, cfg.DNS, cfg.MTU)
	if err != nil {
		return StartResult{}, m.failStart(mt, gen, err, friendlyTunnelError(mt.status.Name, err))
	}

	wgLogger := &device.Logger{
		Verbosef: device.DiscardLogf,
		Errorf: func(format string, args ...any) {
			slog.Warn("wg device", "id", mt.status.ID, "msg", fmt.Sprintf(format, args...))
		},
	}
	dev := device.NewDevice(tunDev, conn.NewDefaultBind(), wgLogger)
	if err := dev.IpcSet(cfg.UAPI(resolvedEP)); err != nil {
		dev.Close()
		return StartResult{}, m.failStart(mt, gen, err, friendlyTunnelError(mt.status.Name, err))
	}
	if err := dev.Up(); err != nil {
		dev.Close()
		return StartResult{}, m.failStart(mt, gen, err, friendlyTunnelError(mt.status.Name, err))
	}

	user := newRandomHex(16)
	pass := newRandomHex(16)
	// IPv4 only: accounts are told apart by their IPv4 exit address, so no page may leave by an address nobody compared.
	dialFn := makeTunnelDialer(tnet, false)
	proxy, err := NewSOCKS5Proxy(user, pass, dialFn)
	if err != nil {
		dev.Close()
		return StartResult{}, m.failStart(mt, gen, err, friendlyTunnelError(mt.status.Name, err))
	}

	// Check whether Stop was called while bringing up the device.
	m.mu.Lock()
	canceled := m.tunnels[mt.status.ID] != mt || mt.generation != gen || isClosed(mt.stopCh)
	m.mu.Unlock()
	if canceled {
		_ = proxy.Close()
		dev.Close()
		return StartResult{}, fmt.Errorf("%s was stopped before it finished connecting.", mt.status.Name)
	}

	// Mandatory handshake + exit-IP probe through the WireGuard tunnel (fail-closed before returning).
	probe, err := m.runProbe(bootCtx, tnet, cfg.HasIPv6)
	if err != nil {
		_ = proxy.Close()
		dev.Close()
		return StartResult{}, m.failStart(mt, gen, err, friendlyTunnelError(mt.status.Name, err))
	}

	m.mu.Lock()
	if m.tunnels[mt.status.ID] != mt || mt.generation != gen || isClosed(mt.stopCh) {
		m.mu.Unlock()
		_ = proxy.Close()
		dev.Close()
		return StartResult{}, fmt.Errorf("%s was stopped before it finished connecting.", mt.status.Name)
	}
	mt.devMu.Lock()
	mt.dev = dev
	mt.devClosed = false
	mt.devMu.Unlock()
	mt.tnet = tnet
	mt.socks = proxy
	mt.port = proxy.Port()
	mt.username = user
	mt.password = pass
	mt.status.State = StateConnected
	mt.status.ExitIP = probe.ExitIP
	mt.status.Country = probe.Country
	mt.status.Error = ""
	st := mt.status
	stopCh := mt.stopCh
	m.mu.Unlock()

	m.emit(st)
	slog.Info("vpn: tunnel connected", "id", st.ID, "name", st.Name, "exit_ip", st.ExitIP, "country", st.Country, "latency_ms", probe.LatencyMS)

	go m.monitor(mt, gen, stopCh)
	return StartResult{
		TunnelStatus: st,
		Port:         proxy.Port(),
		Username:     user,
		Password:     pass,
	}, nil
}

func (m *Manager) failStart(mt *managedTunnel, gen uint64, rawErr error, friendly string) error {
	slog.Warn("vpn: tunnel failed to start", "id", mt.status.ID, "name", mt.status.Name, "err", rawErr)
	userErr := errors.New(friendly)
	m.mu.Lock()
	if m.tunnels[mt.status.ID] == mt && mt.generation == gen && !isClosed(mt.stopCh) {
		mt.status.State = StateError
		mt.status.ExitIP = ""
		mt.status.Country = ""
		mt.status.Error = friendly
		st := mt.status
		m.mu.Unlock()
		m.emit(st)
		return userErr
	}
	m.mu.Unlock()
	return userErr
}

func (m *Manager) Stop(id string) {
	m.mu.Lock()
	mt, ok := m.tunnels[id]
	if !ok {
		m.mu.Unlock()
		return
	}
	socks, detached := m.detachLocked(mt)
	mt.status.State = StateStopped
	mt.status.ExitIP = ""
	mt.status.Country = ""
	mt.status.Error = ""
	st := mt.status
	m.mu.Unlock()
	closeDetached(socks, detached)
	m.emit(st)
	slog.Info("vpn: tunnel stopped", "id", id, "name", st.Name)
}

func (m *Manager) StopAll() {
	m.mu.Lock()
	ids := make([]string, 0, len(m.tunnels))
	for id := range m.tunnels {
		ids = append(ids, id)
	}
	m.mu.Unlock()
	for _, id := range ids {
		m.Stop(id)
	}
}

func (m *Manager) Check(ctx context.Context, id string) (CheckResult, error) {
	m.mu.Lock()
	mt := m.tunnels[id]
	if mt == nil || mt.tnet == nil || mt.status.State != StateConnected || isClosed(mt.stopCh) {
		m.mu.Unlock()
		return CheckResult{}, errors.New("This VPN tunnel isn't connected right now.")
	}
	name := mt.status.Name
	tnet := mt.tnet
	hasV6 := mt.hasIPv6
	gen := mt.generation
	stopCh := mt.stopCh
	m.mu.Unlock()

	probeOnce := func() (ProbeResult, error) {
		probeCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
		defer cancel()
		return m.runProbe(probeCtx, tnet, hasV6)
	}
	probe, err := probeOnce()
	if err != nil {
		slog.Warn("vpn: manual check failed, retrying once", "id", id, "name", name, "err", err)
		select {
		case <-time.After(1500 * time.Millisecond):
			probe, err = probeOnce()
		case <-stopCh:
			return CheckResult{}, errors.New("This VPN tunnel was stopped.")
		case <-ctx.Done():
			return CheckResult{}, ctx.Err()
		}
	}
	if err != nil {
		slog.Warn("vpn: manual check failed after retry", "id", id, "name", name, "err", err)
		return CheckResult{}, fmt.Errorf("Couldn't reach the check server through %s right now. Try again in a moment.", name)
	}

	m.mu.Lock()
	if m.tunnels[id] != mt || mt.generation != gen || isClosed(mt.stopCh) {
		m.mu.Unlock()
		return CheckResult{}, errors.New("This VPN tunnel was stopped.")
	}
	socks := mt.socks
	st, _ := m.recordProbeLocked(mt, probe)
	m.mu.Unlock()
	holdIfAsked(st, socks)
	m.emit(st)
	var dom, ip int64
	if socks != nil {
		dom, ip = socks.Stats()
	}
	return CheckResult{TunnelStatus: st, LatencyMS: probe.LatencyMS, DomainDials: dom, IPDials: ip}, nil
}

// NetworkChanged rebinds WireGuard outer UDP sockets when Mac Wi-Fi or system VPN changes.
func (m *Manager) NetworkChanged() {
	type target struct {
		mt              *managedTunnel
		id              string
		name            string
		tnet            *netstack.Net
		hasV6           bool
		gen             uint64
		stopCh          chan struct{}
		reconnectWake   chan struct{}
		wasReconnecting bool
	}
	m.mu.Lock()
	var active []target
	for _, mt := range m.tunnels {
		if mt.tnet != nil && (mt.status.State == StateConnected || mt.status.State == StateReconnecting) && !isClosed(mt.stopCh) {
			active = append(active, target{
				mt:              mt,
				id:              mt.status.ID,
				name:            mt.status.Name,
				tnet:            mt.tnet,
				hasV6:           mt.hasIPv6,
				gen:             mt.generation,
				stopCh:          mt.stopCh,
				reconnectWake:   mt.reconnectWake,
				wasReconnecting: mt.reconnecting || mt.status.State == StateReconnecting,
			})
		}
	}
	m.mu.Unlock()
	for _, item := range active {
		if err := item.mt.bindUpdate(); err != nil {
			slog.Warn("vpn: bind update failed", "id", item.id, "err", err)
		} else {
			slog.Info("vpn: rebound tunnel socket after network change", "id", item.id, "name", item.name)
		}
		if item.wasReconnecting {
			if item.reconnectWake != nil {
				select {
				case item.reconnectWake <- struct{}{}:
				default:
				}
			}
			continue
		}
		go func(it target) {
			select {
			case <-it.stopCh:
				return
			case <-time.After(3 * time.Second):
			}
			m.mu.Lock()
			ok := m.tunnels[it.id] == it.mt && it.mt.generation == it.gen && it.mt.tnet != nil && it.mt.status.State == StateConnected && !it.mt.reconnecting && !isClosed(it.stopCh)
			m.mu.Unlock()
			if !ok {
				return
			}
			probe, err := m.runProbeWithStop(it.stopCh, 8*time.Second, it.tnet, it.hasV6)
			if err == nil {
				m.updateProbeStatus(it.mt, it.gen, probe)
				return
			}
			slog.Warn("vpn: post-network-change probe failed, retrying once", "id", it.id, "err", err)
			select {
			case <-it.stopCh:
				return
			case <-time.After(2 * time.Second):
			}
			probe2, err2 := m.runProbeWithStop(it.stopCh, 8*time.Second, it.tnet, it.hasV6)
			if err2 != nil {
				m.beginReconnect(it.mt, it.gen, err2)
				return
			}
			m.updateProbeStatus(it.mt, it.gen, probe2)
		}(item)
	}
}

// LookNow runs the next health check right away instead of at the next tick, because a page just failed to load.
// The same rules apply: two failed probes start a reconnect, one does not.
func (m *Manager) LookNow(id string) {
	m.mu.Lock()
	mt := m.tunnels[id]
	m.mu.Unlock()
	if mt == nil || mt.lookNow == nil {
		return
	}
	select {
	case mt.lookNow <- struct{}{}:
	default:
	}
}

func (m *Manager) monitor(mt *managedTunnel, gen uint64, stopCh chan struct{}) {
	interval := m.monitorInterval
	if interval <= 0 {
		interval = 45 * time.Second
	}
	retryDelay := m.monitorRetryDelay
	if retryDelay <= 0 {
		retryDelay = 2 * time.Second
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		select {
		case <-stopCh:
			return
		case <-ticker.C:
		case <-mt.lookNow:
		}
		{
			m.mu.Lock()
			if m.tunnels[mt.status.ID] != mt || mt.generation != gen || mt.tnet == nil || isClosed(stopCh) {
				m.mu.Unlock()
				return
			}
			if mt.reconnecting || mt.status.State == StateReconnecting {
				m.mu.Unlock()
				continue
			}
			tnet := mt.tnet
			hasV6 := mt.hasIPv6
			m.mu.Unlock()

			probe, err := m.runProbeWithStop(stopCh, 8*time.Second, tnet, hasV6)
			if isClosed(stopCh) {
				return
			}
			if err != nil {
				slog.Warn("vpn: health check failed, retrying before reconnect", "id", mt.status.ID, "err", err)
				select {
				case <-stopCh:
					return
				case <-time.After(retryDelay):
				}
				probe, err = m.runProbeWithStop(stopCh, 8*time.Second, tnet, hasV6)
				if isClosed(stopCh) {
					return
				}
				if err != nil {
					m.beginReconnect(mt, gen, err)
					continue
				}
			}
			m.updateProbeStatus(mt, gen, probe)
		}
	}
}

func (m *Manager) beginReconnect(mt *managedTunnel, gen uint64, rawErr error) {
	m.mu.Lock()
	if m.tunnels[mt.status.ID] != mt || mt.generation != gen || isClosed(mt.stopCh) || mt.reconnecting {
		m.mu.Unlock()
		return
	}
	mt.reconnecting = true
	mt.status.State = StateReconnecting
	mt.status.Error = ""
	socks := mt.socks
	tnet := mt.tnet
	hasV6 := mt.hasIPv6
	name := mt.status.Name
	stopCh := mt.stopCh
	wakeCh := mt.reconnectWake
	st := mt.status
	steps := append([]time.Duration(nil), m.reconnectSteps...)
	m.mu.Unlock()

	if len(steps) == 0 {
		steps = []time.Duration{3 * time.Second, 6 * time.Second, 10 * time.Second, 15 * time.Second}
	}
	if socks != nil {
		socks.SetPaused(true)
	}
	m.emit(st)
	slog.Warn("vpn: tunnel reconnecting", "id", st.ID, "name", name, "err", rawErr)

	lastErr := rawErr
	for _, delay := range steps {
		select {
		case <-stopCh:
			return
		case <-wakeCh:
		case <-time.After(delay):
		}
		if err := mt.bindUpdate(); err != nil {
			slog.Warn("vpn: bind update during reconnect failed", "id", st.ID, "err", err)
		}
		probe, err := m.runProbeWithStop(stopCh, 8*time.Second, tnet, hasV6)
		if isClosed(stopCh) {
			return
		}
		if err != nil {
			lastErr = err
			slog.Warn("vpn: reconnect attempt failed", "id", st.ID, "name", name, "err", err)
			continue
		}

		m.mu.Lock()
		if m.tunnels[mt.status.ID] != mt || mt.generation != gen || isClosed(stopCh) {
			m.mu.Unlock()
			return
		}
		mt.reconnecting = false
		mt.status.State = StateConnected
		recoveredSt, _ := m.recordProbeLocked(mt, probe)
		// Back on the same address: go on. On another one the proxy stays paused until Approve.
		if mt.socks != nil && !recoveredSt.Held {
			mt.socks.SetPaused(false)
		}
		m.mu.Unlock()

		m.emit(recoveredSt)
		slog.Info("vpn: tunnel recovered", "id", recoveredSt.ID, "name", recoveredSt.Name, "exit_ip", recoveredSt.ExitIP, "country", recoveredSt.Country)
		return
	}

	m.tripKillSwitch(mt, gen, lastErr, friendlyDisconnectError(name, lastErr))
}

func (m *Manager) runProbeWithStop(stopCh chan struct{}, timeout time.Duration, tnet *netstack.Net, hasV6 bool) (ProbeResult, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	done := make(chan struct{})
	defer close(done)
	go func() {
		select {
		case <-stopCh:
			cancel()
		case <-done:
		}
	}()
	return m.runProbe(ctx, tnet, hasV6)
}

func (m *Manager) updateProbeStatus(mt *managedTunnel, gen uint64, probe ProbeResult) {
	m.mu.Lock()
	if m.tunnels[mt.status.ID] != mt || mt.generation != gen || isClosed(mt.stopCh) {
		m.mu.Unlock()
		return
	}
	socks := mt.socks
	st, changed := m.recordProbeLocked(mt, probe)
	m.mu.Unlock()
	if changed {
		holdIfAsked(st, socks)
		m.emit(st)
	}
}

// recordProbeLocked stores what a probe found. A different exit address than before puts the tunnel on hold.
func (m *Manager) recordProbeLocked(mt *managedTunnel, probe ProbeResult) (st TunnelStatus, changed bool) {
	changed = mt.status.ExitIP != probe.ExitIP || mt.status.Country != probe.Country
	if mt.status.ExitIP != "" && mt.status.ExitIP != probe.ExitIP {
		mt.status.Held = true
		if mt.socks != nil {
			mt.socks.paused.Store(true) // no new connection from this moment; open ones are cut by holdIfAsked
		}
		slog.Warn("vpn: exit address changed, holding traffic until it is approved", "id", mt.status.ID, "name", mt.status.Name)
	}
	mt.status.ExitIP = probe.ExitIP
	mt.status.Country = probe.Country
	mt.status.Error = ""
	return mt.status, changed
}

// holdIfAsked cuts the connections that are still open on a held tunnel. Called without the lock.
func holdIfAsked(st TunnelStatus, socks *SOCKS5Proxy) {
	if st.Held && socks != nil {
		socks.dropActive()
	}
}

// Approve lets traffic through again after the app compared the new exit address. The address must still be the same.
func (m *Manager) Approve(id, ip string) error {
	m.mu.Lock()
	mt := m.tunnels[id]
	if mt == nil || mt.socks == nil || mt.status.State != StateConnected || isClosed(mt.stopCh) {
		m.mu.Unlock()
		return errors.New("This VPN tunnel isn't connected right now.")
	}
	if ip == "" || mt.status.ExitIP != ip {
		m.mu.Unlock()
		return errors.New("This VPN tunnel's IP address changed again.")
	}
	if !mt.status.Held {
		m.mu.Unlock()
		return nil
	}
	mt.status.Held = false
	mt.socks.SetPaused(false)
	st := mt.status
	m.mu.Unlock()
	m.emit(st)
	slog.Info("vpn: new exit address approved", "id", id, "name", st.Name)
	return nil
}

func (m *Manager) tripKillSwitch(mt *managedTunnel, gen uint64, rawErr error, friendly string) {
	slog.Warn("vpn: kill switch closed tunnel", "id", mt.status.ID, "name", mt.status.Name, "err", rawErr, "reason", friendly)
	m.mu.Lock()
	if m.tunnels[mt.status.ID] != mt || mt.generation != gen || isClosed(mt.stopCh) {
		m.mu.Unlock()
		return
	}
	socks, detached := m.detachLocked(mt)
	mt.status.State = StateError
	mt.status.ExitIP = ""
	mt.status.Country = ""
	mt.status.Error = friendly
	st := mt.status
	m.mu.Unlock()
	closeDetached(socks, detached)
	m.emit(st)
}

func (m *Manager) detachLocked(mt *managedTunnel) (*SOCKS5Proxy, *managedTunnel) {
	if mt.stopCh != nil && !isClosed(mt.stopCh) {
		close(mt.stopCh)
	}
	socks := mt.socks
	mt.socks = nil
	mt.tnet = nil
	mt.port = 0
	mt.username = ""
	mt.password = ""
	mt.status.Held = false
	return socks, mt
}

func closeDetached(socks *SOCKS5Proxy, mt *managedTunnel) {
	if socks != nil {
		_ = socks.Close()
	}
	if mt != nil {
		mt.closeDev()
	}
}

func friendlyTunnelError(name string, err error) string {
	if name == "" {
		name = "The VPN tunnel"
	}
	if err == nil {
		return fmt.Sprintf("%s couldn't connect right now. Try again or pick another tunnel.", name)
	}
	if errors.Is(err, context.Canceled) || containsFold(err.Error(), "stopped") {
		return fmt.Sprintf("%s was stopped before it finished connecting.", name)
	}
	s := err.Error()
	switch {
	case errors.Is(err, context.DeadlineExceeded) || containsFold(s, "deadline exceeded") || containsFold(s, "timed out") || containsFold(s, "i/o timeout"):
		return fmt.Sprintf("%s didn't respond in time. Make sure this server isn't also active in your Mac's VPN app, or try another tunnel.", name)
	case containsFold(s, "tunnel dns failed") || containsFold(s, "no such host") || containsFold(s, "dns") || containsFold(s, "resolve"):
		return fmt.Sprintf("%s couldn't look up websites through the tunnel. Check your internet connection or try another server.", name)
	case containsFold(s, "refused") || containsFold(s, "unreachable") || containsFold(s, "no route") || containsFold(s, "network is down") || containsFold(s, "not connected") || containsFold(s, "broken pipe") || containsFold(s, "reset by peer") || containsFold(s, "eof"):
		return fmt.Sprintf("Couldn't reach the %s server. Check your internet connection or pick another tunnel.", name)
	default:
		return fmt.Sprintf("%s couldn't connect right now. Try again or pick another tunnel.", name)
	}
}

func friendlyDisconnectError(name string, err error) string {
	if name == "" {
		name = "The VPN tunnel"
	}
	if err == nil {
		return fmt.Sprintf("%s lost connection.", name)
	}
	s := err.Error()
	switch {
	case containsFold(s, "network change"):
		return fmt.Sprintf("%s lost connection when your network changed.", name)
	case errors.Is(err, context.DeadlineExceeded) || containsFold(s, "deadline exceeded") || containsFold(s, "timed out") || containsFold(s, "i/o timeout"):
		return fmt.Sprintf("%s stopped responding. Frequency closed the tab so it won't use your Mac's address.", name)
	default:
		return fmt.Sprintf("%s lost connection. Frequency closed the tab so it won't use your Mac's address.", name)
	}
}

func (m *Manager) emit(st TunnelStatus) {
	if m.onState != nil {
		m.onState(st)
	}
}

func (m *Manager) runProbe(ctx context.Context, tnet *netstack.Net, hasIPv6 bool) (ProbeResult, error) {
	if m.probeHook != nil {
		return m.probeHook(ctx, tnet, hasIPv6)
	}
	return probeExitIP(ctx, tnet, hasIPv6)
}

func probeExitIP(ctx context.Context, tnet *netstack.Net, hasIPv6 bool) (ProbeResult, error) {
	// The Mac's own address is looked up over IPv4 too. Only like with like can be compared.
	dialFn := makeTunnelDialer(tnet, false)
	client := &http.Client{
		Transport: &http.Transport{
			DialContext: func(dctx context.Context, network, addr string) (net.Conn, error) {
				host, portStr, err := net.SplitHostPort(addr)
				if err != nil {
					return nil, err
				}
				port, err := strconv.Atoi(portStr)
				if err != nil || port <= 0 || port > 65535 {
					return nil, errors.New("invalid port")
				}
				return dialFn(dctx, network, host, uint16(port))
			},
			DisableKeepAlives: true,
			TLSClientConfig:   &tls.Config{MinVersion: tls.VersionTLS12},
		},
	}
	defer client.CloseIdleConnections()

	targets := []struct {
		url   string
		trace bool
	}{
		{"https://cloudflare.com/cdn-cgi/trace", true},
		{"https://api.ipify.org", false},
		{"https://1.1.1.1/cdn-cgi/trace", true},
		{"https://icanhazip.com", false},
	}
	var lastErr error
	for _, tgt := range targets {
		start := time.Now()
		reqCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
		req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, tgt.url, nil)
		if err != nil {
			cancel()
			lastErr = err
			continue
		}
		req.Header.Set("User-Agent", "Mozilla/5.0")
		resp, err := client.Do(req)
		if err != nil {
			cancel()
			lastErr = err
			slog.Warn("vpn: probe target failed", "url", tgt.url, "err", err)
			continue
		}
		body, readErr := io.ReadAll(io.LimitReader(resp.Body, 4096))
		_ = resp.Body.Close()
		cancel()
		if readErr != nil || resp.StatusCode < 200 || resp.StatusCode >= 300 {
			lastErr = fmt.Errorf("probe %s status=%d", tgt.url, resp.StatusCode)
			slog.Warn("vpn: probe target bad status", "url", tgt.url, "status", resp.StatusCode)
			continue
		}
		latency := int(time.Since(start).Milliseconds())
		ipStr, country := parseProbeResponse(string(body), tgt.trace)
		if ipStr != "" {
			if tgt.url == "https://1.1.1.1/cdn-cgi/trace" {
				dnsCtx, dnsCancel := context.WithTimeout(ctx, 5*time.Second)
				_, dnsErr := tnet.LookupContextHost(dnsCtx, "instagram.com")
				dnsCancel()
				if dnsErr != nil {
					lastErr = fmt.Errorf("tunnel DNS failed: %v", dnsErr)
					slog.Warn("vpn: tunnel dns probe failed", "err", dnsErr)
					continue
				}
			}
			return ProbeResult{ExitIP: ipStr, Country: country, LatencyMS: latency}, nil
		}
		lastErr = errors.New("empty exit IP in probe response")
	}
	if lastErr == nil {
		lastErr = errors.New("tunnel probe timed out")
	}
	return ProbeResult{}, lastErr
}

func parseProbeResponse(body string, isTrace bool) (ip string, country string) {
	if !isTrace {
		cand := strings.TrimSpace(body)
		if addr, err := netip.ParseAddr(cand); err == nil && addr.Is4() {
			return addr.String(), ""
		}
		return "", ""
	}
	for _, line := range strings.Split(body, "\n") {
		k, v, ok := strings.Cut(strings.TrimSpace(line), "=")
		if !ok {
			continue
		}
		switch k {
		case "ip":
			if addr, err := netip.ParseAddr(strings.TrimSpace(v)); err == nil && addr.Is4() {
				ip = addr.String()
			}
		case "loc":
			country = strings.TrimSpace(v)
		}
	}
	return ip, country
}

func makeTunnelDialer(tnet *netstack.Net, hasIPv6 bool) DialFunc {
	return func(ctx context.Context, networkHint, host string, port uint16) (net.Conn, error) {
		if !hasIPv6 && networkHint == "tcp6" {
			return nil, errors.New("tunnel is IPv4-only")
		}
		if ip, err := netip.ParseAddr(host); err == nil {
			if ip.Is6() && !hasIPv6 {
				return nil, errors.New("tunnel is IPv4-only")
			}
			return tnet.DialContextTCPAddrPort(ctx, netip.AddrPortFrom(ip, port))
		}
		rawAddrs, err := tnet.LookupContextHost(ctx, host)
		if err != nil {
			return nil, err
		}
		var v4, v6 []netip.Addr
		for _, s := range rawAddrs {
			ip, err := netip.ParseAddr(s)
			if err != nil {
				continue
			}
			if ip.Is4() && networkHint != "tcp6" {
				v4 = append(v4, ip)
			} else if ip.Is6() && hasIPv6 && networkHint != "tcp4" {
				v6 = append(v6, ip)
			}
		}
		ordered := append(v4, v6...)
		if len(ordered) == 0 {
			return nil, fmt.Errorf("no suitable address for %s", host)
		}
		var firstErr error
		for i, ip := range ordered {
			attemptCtx := ctx
			var cancel context.CancelFunc
			if deadline, ok := ctx.Deadline(); ok && len(ordered)-i > 1 {
				rem := time.Until(deadline)
				slice := rem / time.Duration(len(ordered)-i)
				if slice < 2*time.Second && rem > 2*time.Second {
					slice = 2 * time.Second
				}
				attemptCtx, cancel = context.WithTimeout(ctx, slice)
			}
			c, err := tnet.DialContextTCPAddrPort(attemptCtx, netip.AddrPortFrom(ip, port))
			if cancel != nil {
				cancel()
			}
			if err == nil {
				return c, nil
			}
			if firstErr == nil {
				firstErr = err
			}
		}
		return nil, firstErr
	}
}

func resolveEndpoint(ctx context.Context, endpoint string) (string, error) {
	host, portStr, err := net.SplitHostPort(endpoint)
	if err != nil {
		return "", err
	}
	if _, err := netip.ParseAddr(host); err == nil {
		return endpoint, nil
	}
	ips, err := net.DefaultResolver.LookupIPAddr(ctx, host)
	if err != nil || len(ips) == 0 {
		return "", fmt.Errorf("couldn't resolve %s", host)
	}
	sort.SliceStable(ips, func(i, j int) bool {
		return (ips[i].IP.To4() != nil) && (ips[j].IP.To4() == nil)
	})
	return net.JoinHostPort(ips[0].IP.String(), portStr), nil
}

func uniqueName(base string, used map[string]bool) string {
	if !used[strings.ToLower(base)] {
		return base
	}
	for n := 2; ; n++ {
		cand := fmt.Sprintf("%s (%d)", base, n)
		if !used[strings.ToLower(cand)] {
			return cand
		}
	}
}

func newRandomHex(byteLen int) string {
	b := make([]byte, byteLen)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func isClosed(ch chan struct{}) bool {
	select {
	case <-ch:
		return true
	default:
		return false
	}
}
