package fanvue

import (
	"context"
	"log/slog"
	"math"
	"net/url"
	"strings"
	"sync"
	"time"
)

// Vault, media shared in a chat, and per-fan stats. All on demand (the app asks only while the vault
// picker or a fan's chat is open); nothing here polls. Media links Fanvue returns are signed and
// expire, so they're never stored — the app shows them and lets them go.

type variant struct {
	VariantType string   `json:"variantType"`
	URL         string   `json:"url"`
	Width       *float64 `json:"width"`
	Height      *float64 `json:"height"`
	LengthMs    *float64 `json:"lengthMs"`
}

func pick(vs []variant, kind string) *variant {
	for i := range vs {
		if vs[i].VariantType == kind && vs[i].URL != "" {
			return &vs[i]
		}
	}
	return nil
}

func lengthOf(vs []variant) int {
	for _, v := range vs {
		if v.LengthMs != nil && *v.LengthMs > 0 {
			return int(*v.LengthMs)
		}
	}
	return 0
}

// VaultItem is one piece of media in your Fanvue vault.
type VaultItem struct {
	UUID     string   `json:"uuid"`
	Type     string   `json:"type"` // image, video, audio, document
	Name     string   `json:"name"`
	Thumb    string   `json:"thumb"`
	LengthMs int      `json:"length_ms"`
	Price    *float64 `json:"recommended_price"` // dollars, as Fanvue suggests
	Created  string   `json:"created"`
}

// Vault lists your media library (or one of your vault folders), newest first, 30 at a time.
// Uses Fanvue's /v1 API: the older unversioned path answers too but ignores `variants`, so it
// returns no picture links at all.
func (c *Connector) Vault(ctx context.Context, cursor, mediaType, name, folder string) ([]VaultItem, string, error) {
	q := url.Values{"size": {"30"}, "variants": {"thumbnail,thumbnail_gallery,main"}}
	path := "/v1/media"
	if folder != "" {
		path = "/v1/vault/folders/" + url.PathEscape(folder) + "/media"
		q.Set("sort", "addedAt")
		q.Set("order", "desc")
	} else {
		q.Set("status", "ready")
	}
	if cursor != "" {
		q.Set("cursor", cursor)
	}
	if mediaType != "" {
		q.Set("mediaType", mediaType)
	}
	if name = strings.TrimSpace(name); name != "" {
		q.Set("name", name)
	}
	var res struct {
		Data []struct {
			UUID             string    `json:"uuid"`
			Status           string    `json:"status"`
			URL              string    `json:"url"`
			MediaType        string    `json:"mediaType"`
			Name             *string   `json:"name"`
			Caption          *string   `json:"caption"`
			RecommendedPrice *float64  `json:"recommendedPrice"`
			CreatedAt        string    `json:"createdAt"`
			Variants         []variant `json:"variants"`
		} `json:"data"`
		NextCursor *string `json:"nextCursor"`
	}
	if err := c.cl.do(ctx, "GET", path+"?"+q.Encode(), nil, &res); err != nil {
		return nil, "", err
	}
	out := make([]VaultItem, 0, len(res.Data))
	withThumb := 0
	for _, m := range res.Data {
		if m.Status != "" && m.Status != "ready" {
			continue // still processing: nothing to show or send yet
		}
		it := VaultItem{UUID: m.UUID, Type: m.MediaType, LengthMs: lengthOf(m.Variants), Price: m.RecommendedPrice, Created: m.CreatedAt}
		if m.Name != nil {
			it.Name = *m.Name
		} else if m.Caption != nil {
			it.Name = *m.Caption
		}
		for _, k := range []string{"thumbnail", "thumbnail_gallery"} {
			if v := pick(m.Variants, k); v != nil && it.Thumb == "" {
				it.Thumb = v.URL
			}
		}
		if it.Thumb == "" && m.MediaType == "image" { // full picture (the app shrinks it)
			if v := pick(m.Variants, "main"); v != nil {
				it.Thumb = v.URL
			} else {
				it.Thumb = m.URL
			}
		}
		if it.Thumb != "" {
			withThumb++
		}
		out = append(out, it)
	}
	slog.Info("fanvue vault", "folder", folder != "", "items", len(out), "with_picture", withThumb)
	next := ""
	if res.NextCursor != nil {
		next = *res.NextCursor
	}
	return out, next, nil
}

// Folders lists your vault folders (names), oldest first, as on Fanvue.
func (c *Connector) Folders(ctx context.Context) ([]string, error) {
	var names []string
	cursor := ""
	for page := 0; page < 5; page++ {
		q := url.Values{"size": {"50"}}
		if cursor != "" {
			q.Set("cursor", cursor)
		}
		var res struct {
			Data []struct {
				Name string `json:"name"`
			} `json:"data"`
			NextCursor *string `json:"nextCursor"`
		}
		if err := c.cl.do(ctx, "GET", "/v1/vault/folders?"+q.Encode(), nil, &res); err != nil {
			return names, err
		}
		for _, f := range res.Data {
			names = append(names, f.Name)
		}
		if res.NextCursor == nil || *res.NextCursor == "" {
			break
		}
		cursor = *res.NextCursor
	}
	return names, nil
}

// ChatMediaItem is one photo/video exchanged with a fan (either direction).
type ChatMediaItem struct {
	UUID        string `json:"uuid"`
	MessageUUID string `json:"message_uuid"`
	Type        string `json:"type"`
	Thumb       string `json:"thumb"`
	Main        string `json:"main"`
	LengthMs    int    `json:"length_ms"`
	FromMe      bool   `json:"from_me"`
	PriceCents  int    `json:"price_cents"` // 0 = free
	Purchased   bool   `json:"purchased"`
	SentAt      string `json:"sent_at"`
}

// ChatMedia lists media shared with a fan, newest first.
func (c *Connector) ChatMedia(ctx context.Context, fan, cursor string, limit int) ([]ChatMediaItem, string, error) {
	q := url.Values{"limit": {itoa(limit)}}
	if cursor != "" {
		q.Set("cursor", cursor)
	}
	var res struct {
		Data []struct {
			UUID        string    `json:"uuid"`
			MessageUUID string    `json:"messageUuid"`
			MediaType   string    `json:"mediaType"`
			SentAt      string    `json:"sentAt"`
			OwnerUUID   string    `json:"ownerUuid"`
			Variants    []variant `json:"variants"`
			PurchasedAt *string   `json:"purchasedAt"`
			Pricing     *struct {
				USD struct {
					Price float64 `json:"price"`
				} `json:"USD"`
			} `json:"pricing"`
		} `json:"data"`
		NextCursor *string `json:"nextCursor"`
	}
	if err := c.cl.do(ctx, "GET", "/v1/chats/"+url.PathEscape(fan)+"/media?"+q.Encode(), nil, &res); err != nil {
		return nil, "", err
	}
	out := make([]ChatMediaItem, 0, len(res.Data))
	for _, m := range res.Data {
		it := ChatMediaItem{UUID: m.UUID, MessageUUID: m.MessageUUID, Type: m.MediaType, SentAt: m.SentAt,
			FromMe: m.OwnerUUID == c.acct.RemoteID, LengthMs: lengthOf(m.Variants), Purchased: m.PurchasedAt != nil}
		if m.Pricing != nil {
			it.PriceCents = cents(m.Pricing.USD.Price)
		}
		if v := pick(m.Variants, "thumbnail"); v != nil {
			it.Thumb = v.URL
		} else if v := pick(m.Variants, "thumbnail_gallery"); v != nil {
			it.Thumb = v.URL
		} else if v := pick(m.Variants, "blurred"); v != nil {
			it.Thumb = v.URL
		}
		if v := pick(m.Variants, "main"); v != nil {
			it.Main = v.URL
			if it.Thumb == "" && it.Type == "image" {
				it.Thumb = v.URL
			}
		}
		out = append(out, it)
	}
	next := ""
	if res.NextCursor != nil {
		next = *res.NextCursor
	}
	return out, next, nil
}

// FanStats is what a fan has spent and their subscription, for the chat header.
type FanStats struct {
	Status         string `json:"status"` // subscriber, expired, follower, not_contactable
	SpentCents     int    `json:"spent_cents"`
	TipsCents      int    `json:"tips_cents"`
	MaxSingleCents int    `json:"max_single_cents"`
	LastPurchase   string `json:"last_purchase"`
	SubscribedAt   string `json:"subscribed_at"`
	RenewsAt       string `json:"renews_at"`
	AutoRenew      bool   `json:"auto_renew"`
}

var (
	statsMu    sync.Mutex
	statsCache = map[string]struct {
		at time.Time
		s  FanStats
	}{}
)

// Stats for one fan (cached 5 minutes, so flipping between chats doesn't ask Fanvue again).
func (c *Connector) FanStats(ctx context.Context, fan string) (FanStats, error) {
	key := c.acct.RemoteID + "/" + fan
	statsMu.Lock()
	if v, ok := statsCache[key]; ok && time.Since(v.at) < 5*time.Minute {
		statsMu.Unlock()
		return v.s, nil
	}
	statsMu.Unlock()
	// Fanvue documents these as "number": accept decimals, round to whole cents.
	type money struct {
		Total    float64 `json:"total"`
		NetTotal float64 `json:"netTotal"`
	}
	var res struct {
		Status   string `json:"status"`
		Spending struct {
			LastValidPurchaseAt *string          `json:"lastValidPurchaseAt"`
			Total               money            `json:"total"`
			MaxSinglePayment    money            `json:"maxSinglePayment"`
			Sources             map[string]money `json:"sources"`
		} `json:"spending"`
		Subscription *struct {
			CreatedAt          *string `json:"createdAt"`
			RenewsAt           *string `json:"renewsAt"`
			AutoRenewalEnabled bool    `json:"autoRenewalEnabled"`
		} `json:"subscription"`
	}
	if err := c.cl.do(ctx, "GET", "/v1/insights/fans/"+url.PathEscape(fan), nil, &res); err != nil {
		return FanStats{}, err
	}
	s := FanStats{Status: res.Status, SpentCents: cents(res.Spending.Total.NetTotal), MaxSingleCents: cents(res.Spending.MaxSinglePayment.Total)}
	if s.SpentCents == 0 {
		s.SpentCents = cents(res.Spending.Total.Total)
	}
	if t, ok := res.Spending.Sources["tip"]; ok {
		s.TipsCents = cents(t.NetTotal)
	}
	if res.Spending.LastValidPurchaseAt != nil {
		s.LastPurchase = *res.Spending.LastValidPurchaseAt
	}
	if sub := res.Subscription; sub != nil {
		if sub.CreatedAt != nil {
			s.SubscribedAt = *sub.CreatedAt
		}
		if sub.RenewsAt != nil {
			s.RenewsAt = *sub.RenewsAt
		}
		s.AutoRenew = sub.AutoRenewalEnabled
	}
	statsMu.Lock()
	if len(statsCache) >= 128 {
		now := time.Now()
		for k, v := range statsCache {
			if now.Sub(v.at) >= 5*time.Minute {
				delete(statsCache, k)
			}
		}
	}
	statsCache[key] = struct {
		at time.Time
		s  FanStats
	}{time.Now(), s}
	statsMu.Unlock()
	return s, nil
}

// SendMedia sends vault media to a fan, optionally locked behind a price (USD cents, min 300) with
// one item shown free as a preview. Text is optional.
func (c *Connector) SendMedia(ctx context.Context, fan, text string, media []string, priceCents int, preview string) (string, error) {
	body := map[string]any{"mediaUuids": media}
	if t := strings.TrimSpace(text); t != "" {
		body["text"] = t
	}
	if priceCents > 0 {
		if priceCents < 300 {
			priceCents = 300
		}
		body["price"] = priceCents
		if preview != "" {
			body["mediaPreviewUuid"] = preview
		}
	}
	var res struct {
		MessageUUID string `json:"messageUuid"`
	}
	err := c.cl.do(ctx, "POST", "/v1/chats/"+url.PathEscape(fan)+"/message", body, &res)
	if err == nil {
		c.Refresh() // shows up in the chat on the next check, right away
	}
	return res.MessageUUID, err
}

func itoa(n int) string {
	if n <= 0 {
		n = 20
	}
	if n > 50 {
		n = 50
	}
	b := []byte{}
	for n > 0 {
		b = append([]byte{byte('0' + n%10)}, b...)
		n /= 10
	}
	return string(b)
}

func cents(v float64) int { return int(math.Round(v)) }
