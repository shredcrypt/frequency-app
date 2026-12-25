package engine

import (
	"context"
	"encoding/json"
	"errors"

	"frequency/core/internal/vpn"
)

func (e *Engine) handleVPN(ctx context.Context, method string, params json.RawMessage) (any, bool, error) {
	switch method {
	case "vpn.list":
		list, err := e.VPN.List(ctx)
		return map[string]any{"tunnels": list}, true, err

	case "vpn.import":
		p, err := decode[struct {
			Name   string           `json:"name"`
			Config string           `json:"config"`
			Items  []vpn.ImportItem `json:"items"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		if len(p.Items) > 0 {
			var outcomes []vpn.ImportOutcome
			var errs []string
			for _, it := range p.Items {
				res, ierr := e.VPN.Import(ctx, it.Name, it.Config)
				if ierr != nil {
					errs = append(errs, it.Name+": "+ierr.Error())
				} else {
					outcomes = append(outcomes, res)
				}
			}
			return map[string]any{"items": outcomes, "errors": errs}, true, nil
		}
		if p.Config == "" {
			return nil, true, errors.New("WireGuard config is missing.")
		}
		res, err := e.VPN.Import(ctx, p.Name, p.Config)
		return res, true, err

	case "vpn.delete":
		p, err := decode[struct {
			ID string `json:"id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		return nil, true, e.VPN.Delete(ctx, p.ID)

	case "vpn.start":
		p, err := decode[struct {
			ID string `json:"id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		res, err := e.VPN.Start(ctx, p.ID)
		return res, true, err

	case "vpn.stop":
		p, err := decode[struct {
			ID string `json:"id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		e.VPN.Stop(p.ID)
		return nil, true, nil

	case "vpn.approve":
		p, err := decode[struct {
			ID string `json:"id"`
			IP string `json:"ip"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		return nil, true, e.VPN.Approve(p.ID, p.IP)

	case "vpn.look":
		p, err := decode[struct {
			ID string `json:"id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		e.VPN.LookNow(p.ID)
		return nil, true, nil

	case "vpn.check":
		p, err := decode[struct {
			ID string `json:"id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		res, err := e.VPN.Check(ctx, p.ID)
		return res, true, err

	default:
		return nil, false, nil
	}
}
