package store

import (
	"context"
	"database/sql"
	"errors"
)

var ErrNotFound = errors.New("not found")

// VPNTunnel is a WireGuard tunnel configuration persisted inside the encrypted SQLCipher DB.
// Config contains the raw WireGuard INI text (including PrivateKey) and must never be logged or
// emitted in plain RPC status lists.
type VPNTunnel struct {
	ID        string
	Name      string
	Config    string
	Endpoint  string
	PublicKey string
	CreatedAt int64
}

func (s *Store) ListVPNTunnels(ctx context.Context) ([]VPNTunnel, error) {
	rows, err := s.DB.QueryContext(ctx,
		`SELECT id, name, config, endpoint, public_key, created_at
		 FROM vpn_tunnels
		 ORDER BY name COLLATE NOCASE ASC, created_at ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []VPNTunnel
	for rows.Next() {
		var t VPNTunnel
		if err := rows.Scan(&t.ID, &t.Name, &t.Config, &t.Endpoint, &t.PublicKey, &t.CreatedAt); err != nil {
			return nil, err
		}
		out = append(out, t)
	}
	return out, rows.Err()
}

func (s *Store) GetVPNTunnel(ctx context.Context, id string) (VPNTunnel, error) {
	var t VPNTunnel
	err := s.DB.QueryRowContext(ctx,
		`SELECT id, name, config, endpoint, public_key, created_at
		 FROM vpn_tunnels WHERE id = ?`, id).
		Scan(&t.ID, &t.Name, &t.Config, &t.Endpoint, &t.PublicKey, &t.CreatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return VPNTunnel{}, ErrNotFound
	}
	return t, err
}

func (s *Store) SaveVPNTunnel(ctx context.Context, t VPNTunnel) error {
	_, err := s.DB.ExecContext(ctx,
		`INSERT OR REPLACE INTO vpn_tunnels (id, name, config, endpoint, public_key, created_at)
		 VALUES (?, ?, ?, ?, ?, ?)`,
		t.ID, t.Name, t.Config, t.Endpoint, t.PublicKey, t.CreatedAt)
	return err
}

func (s *Store) DeleteVPNTunnel(ctx context.Context, id string) error {
	_, err := s.DB.ExecContext(ctx, `DELETE FROM vpn_tunnels WHERE id = ?`, id)
	return err
}
