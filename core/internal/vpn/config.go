package vpn

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strconv"
	"strings"

	"golang.org/x/crypto/curve25519"
)

const (
	defaultMTU       = 1280
	minMTU           = 1280
	maxMTU           = 1420
	defaultKeepalive = 25
)

// Config represents a parsed, validated WireGuard client configuration.
// Sensitive fields (privateKey, presharedKey) are unexported and never included in errors or JSON.
type Config struct {
	privateKey          [32]byte
	ClientPublicKey     string
	Addresses           []netip.Addr
	DNS                 []netip.Addr
	MTU                 int
	HasIPv4             bool
	HasIPv6             bool
	peerPublicKey       [32]byte
	presharedKey        [32]byte
	hasPresharedKey     bool
	Endpoint            string // host:port as normalized
	AllowedIPs          []netip.Prefix
	PersistentKeepalive int
}

// ParseConfig parses standard WireGuard INI text (.conf).
// Errors never echo PrivateKey or PresharedKey values.
func ParseConfig(raw string) (*Config, error) {
	raw = strings.TrimPrefix(raw, "\ufeff") // some editors put an invisible mark in front
	if len(strings.TrimSpace(raw)) == 0 {
		return nil, errors.New("WireGuard config file is empty.")
	}
	var section string
	var hasInterface, hasPeer bool
	var ifacePrivate, ifaceAddr, ifaceDNS, ifaceMTU string
	var peerPub, peerPSK, peerEndpoint, peerAllowed, peerKeepalive string

	for lineNum, line := range strings.Split(raw, "\n") {
		if idx := strings.IndexByte(line, '#'); idx >= 0 {
			line = line[:idx]
		}
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			sec := strings.ToLower(strings.TrimSpace(line[1 : len(line)-1]))
			switch sec {
			case "interface":
				if hasInterface {
					return nil, errors.New("WireGuard config has more than one [Interface] section.")
				}
				hasInterface = true
				section = "interface"
			case "peer":
				if hasPeer {
					return nil, errors.New("WireGuard config with multiple [Peer] sections is not supported.")
				}
				hasPeer = true
				section = "peer"
			default:
				return nil, fmt.Errorf("Unsupported section [%s] on line %d.", sec, lineNum+1)
			}
			continue
		}
		eq := strings.IndexByte(line, '=')
		if eq < 0 {
			return nil, fmt.Errorf("Couldn't read WireGuard config line %d.", lineNum+1)
		}
		key := strings.ToLower(strings.TrimSpace(line[:eq]))
		val := strings.TrimSpace(line[eq+1:])
		switch section {
		case "interface":
			switch key {
			case "privatekey":
				ifacePrivate = val
			case "address":
				if ifaceAddr != "" && val != "" {
					ifaceAddr += "," + val
				} else {
					ifaceAddr = val
				}
			case "dns":
				if ifaceDNS != "" && val != "" {
					ifaceDNS += "," + val
				} else {
					ifaceDNS = val
				}
			case "mtu":
				ifaceMTU = val
			case "listenport", "table", "saveconfig", "preup", "postup", "predown", "postdown":
				// Safely ignored (never execute shell commands from imported files).
			}
		case "peer":
			switch key {
			case "publickey":
				peerPub = val
			case "presharedkey":
				peerPSK = val
			case "endpoint":
				peerEndpoint = val
			case "allowedips":
				if peerAllowed != "" && val != "" {
					peerAllowed += "," + val
				} else {
					peerAllowed = val
				}
			case "persistentkeepalive":
				peerKeepalive = val
			}
		default:
			return nil, fmt.Errorf("Config line %d is outside [Interface] or [Peer].", lineNum+1)
		}
	}

	if !hasInterface || !hasPeer {
		return nil, errors.New("WireGuard config must contain [Interface] and [Peer] sections.")
	}

	cfg := &Config{
		MTU:                 defaultMTU,
		PersistentKeepalive: defaultKeepalive,
	}

	priv, err := decodeWGKey(ifacePrivate)
	if err != nil {
		return nil, errors.New("WireGuard config is missing a valid PrivateKey.")
	}
	cfg.privateKey = priv
	pubBytes, err := curve25519.X25519(priv[:], curve25519.Basepoint)
	if err != nil {
		return nil, errors.New("WireGuard PrivateKey is not usable.")
	}
	cfg.ClientPublicKey = base64.StdEncoding.EncodeToString(pubBytes)

	if strings.TrimSpace(ifaceAddr) == "" {
		return nil, errors.New("WireGuard config is missing an interface Address.")
	}
	for _, part := range strings.Split(ifaceAddr, ",") {
		p := strings.TrimSpace(part)
		if p == "" {
			continue
		}
		var addr netip.Addr
		if pref, perr := netip.ParsePrefix(p); perr == nil {
			addr = pref.Addr()
		} else if a, aerr := netip.ParseAddr(p); aerr == nil {
			addr = a
		} else {
			return nil, fmt.Errorf("Invalid interface Address %q in WireGuard config.", p)
		}
		if addr.Is4() {
			cfg.HasIPv4 = true
		} else if addr.Is6() {
			cfg.HasIPv6 = true
		}
		cfg.Addresses = append(cfg.Addresses, addr)
	}
	if len(cfg.Addresses) == 0 {
		return nil, errors.New("WireGuard config has no valid interface Address.")
	}

	if ifaceMTU != "" {
		m, merr := strconv.Atoi(ifaceMTU)
		if merr != nil || m <= 0 {
			return nil, fmt.Errorf("Invalid MTU %q in WireGuard config.", ifaceMTU)
		}
		if m < minMTU {
			m = minMTU
		} else if m > maxMTU {
			m = maxMTU
		}
		cfg.MTU = m
	}

	if strings.TrimSpace(ifaceDNS) != "" {
		for _, part := range strings.Split(ifaceDNS, ",") {
			p := strings.TrimSpace(part)
			if p == "" {
				continue
			}
			a, aerr := netip.ParseAddr(p)
			if aerr != nil {
				if isSearchDomain(p) {
					continue // wg-quick allows search domains here; names are resolved in full, so they aren't needed
				}
				return nil, fmt.Errorf("Invalid DNS server %q in WireGuard config.", p)
			}
			// Keep only DNS servers reachable over the tunnel's configured IP family.
			if (a.Is4() && cfg.HasIPv4) || (a.Is6() && cfg.HasIPv6) {
				cfg.DNS = append(cfg.DNS, a)
			}
		}
	}
	if len(cfg.DNS) == 0 {
		if cfg.HasIPv4 {
			cfg.DNS = append(cfg.DNS, netip.MustParseAddr("1.1.1.1"), netip.MustParseAddr("9.9.9.9"))
		} else {
			cfg.DNS = append(cfg.DNS, netip.MustParseAddr("2606:4700:4700::1111"))
		}
	}

	pub, err := decodeWGKey(peerPub)
	if err != nil {
		return nil, errors.New("WireGuard config is missing a valid Peer PublicKey.")
	}
	cfg.peerPublicKey = pub

	if strings.TrimSpace(peerPSK) != "" {
		psk, err := decodeWGKey(peerPSK)
		if err != nil {
			return nil, errors.New("WireGuard config has an invalid PresharedKey.")
		}
		cfg.presharedKey = psk
		cfg.hasPresharedKey = true
	}

	if strings.TrimSpace(peerEndpoint) == "" {
		return nil, errors.New("WireGuard config is missing a Peer Endpoint.")
	}
	host, portStr, err := net.SplitHostPort(strings.TrimSpace(peerEndpoint))
	if err != nil || host == "" {
		return nil, fmt.Errorf("Invalid Peer Endpoint %q in WireGuard config.", peerEndpoint)
	}
	portNum, err := strconv.Atoi(portStr)
	if err != nil || portNum < 1 || portNum > 65535 {
		return nil, fmt.Errorf("Invalid Peer Endpoint port in %q.", peerEndpoint)
	}
	cfg.Endpoint = net.JoinHostPort(host, strconv.Itoa(portNum))

	if strings.TrimSpace(peerAllowed) == "" {
		peerAllowed = "0.0.0.0/0, ::/0"
	}
	for _, part := range strings.Split(peerAllowed, ",") {
		p := strings.TrimSpace(part)
		if p == "" {
			continue
		}
		if pref, perr := netip.ParsePrefix(p); perr == nil {
			cfg.AllowedIPs = append(cfg.AllowedIPs, pref.Masked())
		} else if a, aerr := netip.ParseAddr(p); aerr == nil {
			cfg.AllowedIPs = append(cfg.AllowedIPs, netip.PrefixFrom(a, a.BitLen()))
		} else {
			return nil, fmt.Errorf("Invalid AllowedIPs entry %q in WireGuard config.", p)
		}
	}
	if len(cfg.AllowedIPs) == 0 {
		return nil, errors.New("WireGuard config has no valid AllowedIPs.")
	}

	if peerKeepalive != "" {
		k, kerr := strconv.Atoi(peerKeepalive)
		if kerr != nil || k < 0 || k > 65535 {
			return nil, fmt.Errorf("Invalid PersistentKeepalive %q in WireGuard config.", peerKeepalive)
		}
		if k > 0 {
			cfg.PersistentKeepalive = k
		}
	}

	return cfg, nil
}

// CarriesAllIPv4 tells whether every website could be reached through this tunnel over IPv4, the only way accounts use it.
func (c *Config) CarriesAllIPv4() bool {
	if !c.HasIPv4 {
		return false
	}
	for _, s := range []string{"1.1.1.1", "157.240.22.174", "203.0.112.1"} {
		ip, covered := netip.MustParseAddr(s), false
		for _, p := range c.AllowedIPs {
			covered = covered || p.Contains(ip)
		}
		if !covered {
			return false
		}
	}
	return true
}

// UAPI returns the wireguard-go UAPI configuration string for IpcSet.
// resolvedEndpoint must be an IP:port string when available.
func (c *Config) UAPI(resolvedEndpoint string) string {
	var b strings.Builder
	b.WriteString("private_key=")
	b.WriteString(hex.EncodeToString(c.privateKey[:]))
	b.WriteString("\nreplace_peers=true\npublic_key=")
	b.WriteString(hex.EncodeToString(c.peerPublicKey[:]))
	b.WriteByte('\n')
	if c.hasPresharedKey {
		b.WriteString("preshared_key=")
		b.WriteString(hex.EncodeToString(c.presharedKey[:]))
		b.WriteByte('\n')
	}
	ep := resolvedEndpoint
	if ep == "" {
		ep = c.Endpoint
	}
	b.WriteString("endpoint=")
	b.WriteString(ep)
	b.WriteByte('\n')
	b.WriteString("persistent_keepalive_interval=")
	b.WriteString(strconv.Itoa(c.PersistentKeepalive))
	b.WriteByte('\n')
	for _, pref := range c.AllowedIPs {
		b.WriteString("allowed_ip=")
		b.WriteString(pref.String())
		b.WriteByte('\n')
	}
	return b.String()
}

// Wipe clears sensitive key material from memory.
func (c *Config) Wipe() {
	clear(c.privateKey[:])
	clear(c.presharedKey[:])
}

// IdentityKey returns a deterministic fingerprint for deduplicating imports of the same peer/keypair.
func (c *Config) IdentityKey() string {
	h := sha256.Sum256([]byte(c.ClientPublicKey + "|" + hex.EncodeToString(c.peerPublicKey[:]) + "|" + c.Endpoint))
	return hex.EncodeToString(h[:16])
}

func decodeWGKey(s string) ([32]byte, error) {
	var out [32]byte
	s = strings.TrimSpace(s)
	if s == "" {
		return out, errors.New("empty key")
	}
	raw, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		raw, err = base64.RawStdEncoding.DecodeString(s)
	}
	if err != nil || len(raw) != 32 {
		return out, errors.New("invalid key length")
	}
	copy(out[:], raw)
	return out, nil
}

// isSearchDomain tells a name such as "corp.example" from a mistyped address such as "10.2.0" or "10.2.0.300".
func isSearchDomain(s string) bool {
	if len(s) > 253 || strings.Contains(s, ":") {
		return false
	}
	labels := strings.Split(strings.TrimSuffix(s, "."), ".")
	for _, l := range labels {
		if l == "" || len(l) > 63 || l[0] == '-' || l[len(l)-1] == '-' {
			return false
		}
		for _, r := range l {
			if !(r == '-' || r >= '0' && r <= '9' || r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z') {
				return false
			}
		}
	}
	last := labels[len(labels)-1]
	return strings.ContainsFunc(last, func(r rune) bool { return r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' })
}
