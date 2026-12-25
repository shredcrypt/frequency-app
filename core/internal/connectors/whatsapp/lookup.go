package whatsapp

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log/slog"
	"net/url"
	"strings"
	"time"
	"unicode"

	"go.mau.fi/whatsmeow/types"

	"frequency/core/internal/connector"
	fstore "frequency/core/internal/store"
)

// OpenPhoneResult describes the chat opened for a phone number lookup.
type OpenPhoneResult struct {
	ChatID    int64  `json:"chat_id"`
	AccountID int64  `json:"account_id"`
	Title     string `json:"title"`
	Phone     string `json:"phone"`
	Already   bool   `json:"already"`
}

// NormalizePhone turns an international phone number (or wa.me / WhatsApp send link)
// into ("+<digits>", "<digits>"). Returns a plain-words error when invalid or missing a country code.
func NormalizePhone(raw string) (string, string, error) {
	s := stripInvisible(strings.TrimSpace(raw))
	if s == "" {
		return "", "", &connector.PlainError{Plain: "Enter a phone number with country code (for example +62 812 3456 7890)."}
	}

	if extracted, isLink := phoneFromWhatsAppLink(s); isLink {
		s = stripInvisible(strings.TrimSpace(extracted))
		if s == "" {
			return "", "", &connector.PlainError{Plain: "That WhatsApp link doesn't contain a phone number."}
		}
	}

	// Allow "(+62) 812..." by removing outer leading "(" before "+".
	if strings.HasPrefix(s, "(+") {
		s = "+" + s[2:]
	}

	hasPlus := strings.HasPrefix(s, "+")
	if hasPlus {
		s = s[1:]
	}

	var b strings.Builder
	for _, r := range s {
		switch {
		case r >= '0' && r <= '9':
			b.WriteRune(r)
		case isPhoneSeparator(r):
			continue
		default:
			return "", "", &connector.PlainError{Plain: "Enter a full phone number with country code (7 to 15 digits, for example +62 812 3456 7890)."}
		}
	}

	digits := b.String()
	if !hasPlus && strings.HasPrefix(digits, "00") && len(digits) > 2 {
		digits = digits[2:]
		hasPlus = true
	}
	if strings.HasPrefix(digits, "0") {
		return "", "", &connector.PlainError{Plain: "Include the country code (for example +62 812… or +1 415…)."}
	}
	if len(digits) < 7 || len(digits) > 15 {
		return "", "", &connector.PlainError{Plain: "Enter a full phone number with country code (7 to 15 digits, for example +62 812 3456 7890)."}
	}
	return "+" + digits, digits, nil
}

func stripInvisible(s string) string {
	return strings.Map(func(r rune) rune {
		if unicode.Is(unicode.Cf, r) { // LTR/RTL marks, zero-width joiners, BOM
			return -1
		}
		return r
	}, s)
}

func isPhoneSeparator(r rune) bool {
	switch r {
	case ' ', '\t', '\u00a0', '\u202f', '-', '–', '—', '(', ')', '.', '/':
		return true
	default:
		return false
	}
}

func phoneFromWhatsAppLink(s string) (string, bool) {
	low := strings.ToLower(s)
	candidate := s
	switch {
	case strings.HasPrefix(low, "wa.me/"):
		candidate = "https://" + s
	case strings.HasPrefix(low, "api.whatsapp.com/") || strings.HasPrefix(low, "web.whatsapp.com/"):
		candidate = "https://" + s
	case strings.HasPrefix(low, "https://") || strings.HasPrefix(low, "http://") || strings.HasPrefix(low, "whatsapp://"):
		// parse as-is
	default:
		return "", false
	}
	u, err := url.Parse(candidate)
	if err != nil {
		return "", false
	}
	host := strings.ToLower(u.Hostname())
	switch {
	case host == "wa.me" || host == "www.wa.me":
		path := strings.Trim(u.Path, "/")
		if i := strings.IndexByte(path, '/'); i >= 0 {
			path = path[:i]
		}
		return path, true
	case host == "api.whatsapp.com" || host == "web.whatsapp.com" || strings.ToLower(u.Scheme) == "whatsapp":
		if p := u.Query().Get("phone"); p != "" {
			return p, true
		}
		return "", true
	default:
		return "", false
	}
}

// OpenPhone checks if a phone number is on WhatsApp and opens (or creates) its chat in Frequency.
// Nothing is sent to the other person until the user writes a message.
func (w *Connector) OpenPhone(ctx context.Context, raw string) (OpenPhoneResult, error) {
	e164, digits, err := NormalizePhone(raw)
	if err != nil {
		return OpenPhoneResult{}, err
	}

	// Fast path: if this exact phone chat already exists locally, open it immediately
	// without spending a network lookup (even if WhatsApp is momentarily reconnecting).
	pnJID := types.NewJID(digits, types.DefaultUserServer)
	if id, title, found := w.existingDM(ctx, pnJID.String()); found {
		w.touchEmptyChat(ctx, id)
		w.sink.ChatsChanged(id)
		slog.Info("whatsapp chat opened by phone", "already", true, "local", true)
		return OpenPhoneResult{ChatID: id, AccountID: w.acct.ID, Title: title, Phone: e164, Already: true}, nil
	}

	if w.cli == nil || !w.cli.IsLoggedIn() {
		return OpenPhoneResult{}, &connector.PlainError{Plain: "WhatsApp isn't connected yet. Try again in a moment."}
	}

	res, err := w.cli.IsOnWhatsApp(ctx, []string{e164})
	if err != nil {
		low := strings.ToLower(err.Error())
		if strings.Contains(low, "rate-overlimit") || strings.Contains(low, "rate limit") || strings.Contains(low, "429") {
			return OpenPhoneResult{}, &connector.PlainError{Plain: "WhatsApp asked to wait a moment before checking more numbers.", Err: err}
		}
		slog.Warn("whatsapp phone lookup failed", "err", connector.Brief(err))
		return OpenPhoneResult{}, &connector.PlainError{Plain: "Couldn't check that number on WhatsApp. Check your connection and try again.", Err: err}
	}

	var matched *types.IsOnWhatsAppResponse
	for i := range res {
		if res[i].IsIn && (!res[i].JID.IsEmpty() || !res[i].PhoneNumber.IsEmpty()) {
			matched = &res[i]
			break
		}
	}
	if matched == nil {
		slog.Info("whatsapp phone lookup: not registered")
		return OpenPhoneResult{}, &connector.PlainError{Plain: fmt.Sprintf("%s isn't on WhatsApp.", e164)}
	}

	return w.savePhoneChat(ctx, e164, *matched)
}

func (w *Connector) savePhoneChat(ctx context.Context, e164 string, info types.IsOnWhatsAppResponse) (OpenPhoneResult, error) {
	chatJID := info.JID.ToNonAD()
	if info.PhoneNumber.Server == types.DefaultUserServer {
		chatJID = info.PhoneNumber.ToNonAD()
	} else if chatJID.Server != types.DefaultUserServer {
		chatJID = w.canonical(ctx, chatJID, types.EmptyJID)
	}
	if chatJID.IsEmpty() {
		return OpenPhoneResult{}, errors.New("WhatsApp returned no address for that number.")
	}

	// Reuse an existing chat stored under either the phone JID or the LID.
	candidates := []string{chatJID.String()}
	if alt := info.JID.ToNonAD().String(); alt != "" && alt != chatJID.String() {
		candidates = append(candidates, alt)
	}
	if w.cli != nil && chatJID.Server == types.DefaultUserServer {
		if lid, err := w.cli.Store.LIDs.GetLIDForPN(ctx, chatJID); err == nil && !lid.IsEmpty() {
			if ls := lid.ToNonAD().String(); ls != chatJID.String() {
				candidates = append(candidates, ls)
			}
		}
	}

	for _, rid := range candidates {
		if id, title, found := w.existingDM(ctx, rid); found {
			w.touchEmptyChat(ctx, id)
			w.sink.ChatsChanged(id)
			slog.Info("whatsapp chat opened by phone", "already", true, "lid", strings.HasSuffix(rid, "@lid"))
			return OpenPhoneResult{ChatID: id, AccountID: w.acct.ID, Title: title, Phone: e164, Already: true}, nil
		}
	}

	title := ""
	if n, ok := w.savedName(ctx, chatJID); ok {
		title = n
	} else if !info.JID.IsEmpty() && info.JID.ToNonAD() != chatJID {
		if n, ok := w.savedName(ctx, info.JID); ok {
			title = n
		}
	}
	if title == "" && info.VerifiedName != nil && info.VerifiedName.Details != nil {
		title = strings.TrimSpace(info.VerifiedName.Details.GetVerifiedName())
	}

	fallback := e164
	if chatJID.Server == types.DefaultUserServer {
		fallback = "+" + chatJID.User
	}

	st := w.sink.Store()
	chatID, err := st.UpsertChat(ctx, w.acct.ID, fstore.ChatInfo{RemoteID: chatJID.String(), Kind: "dm", Title: title})
	if err != nil {
		return OpenPhoneResult{}, err
	}
	if title == "" {
		_, _ = st.DB.ExecContext(ctx, `UPDATE chats SET title = ? WHERE id = ? AND title = ''`, fallback, chatID)
		title = fallback
	}
	w.touchEmptyChat(ctx, chatID)
	w.sink.ChatsChanged(chatID)
	slog.Info("whatsapp chat opened by phone", "already", false, "lid", chatJID.Server == types.HiddenUserServer)
	return OpenPhoneResult{ChatID: chatID, AccountID: w.acct.ID, Title: title, Phone: e164, Already: false}, nil
}

func (w *Connector) existingDM(ctx context.Context, remoteID string) (int64, string, bool) {
	var id int64
	var title string
	err := w.sink.Store().DB.QueryRowContext(ctx,
		`SELECT id, title FROM chats WHERE account_id = ? AND remote_id = ? AND kind = 'dm'`,
		w.acct.ID, remoteID,
	).Scan(&id, &title)
	if errors.Is(err, sql.ErrNoRows) || err != nil {
		return 0, "", false
	}
	return id, title, true
}

// A chat with no messages yet has last_ts = 0 and would stay hidden from the chat list.
func (w *Connector) touchEmptyChat(ctx context.Context, chatID int64) {
	_, _ = w.sink.Store().DB.ExecContext(ctx, `UPDATE chats SET last_ts = ? WHERE id = ? AND last_ts = 0`, time.Now().UnixMilli(), chatID)
}
