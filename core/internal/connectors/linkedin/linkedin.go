// Package linkedin connects LinkedIn messaging. You sign in on linkedin.com's real page inside
// Frequency (one-off window); we keep only the session cookies (encrypted DB) and use LinkedIn's
// own realtime stream, like the website does.
package linkedin

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"go.mau.fi/mautrix-linkedin/pkg/linkedingo"

	"frequency/core/internal/connector"
	"frequency/core/internal/mailfmt"
	"frequency/core/internal/store"
)

type creds struct {
	Cookies      string `json:"cookies"` // Cookie header
	UserAgent    string `json:"ua"`
	PageInstance string `json:"pi"`
	XLiTrack     string `json:"tr"`
}

func (c creds) client(ctx context.Context, me linkedingo.URN, sync string, h linkedingo.Handlers) (*linkedingo.Client, error) {
	jar, err := linkedingo.NewJarFromCookieHeader(c.Cookies)
	if err != nil {
		return nil, err
	}
	cl := linkedingo.NewClient(ctx, me, jar, c.PageInstance, c.XLiTrack, sync, h)
	hdr := http.Header{}
	if c.UserAgent != "" {
		hdr.Set("User-Agent", c.UserAgent)
	}
	cl.SetBrowserHeaders(hdr)
	return cl, nil
}

// Login verifies the cookies captured from the login window and returns (memberID, name, secret).
func Login(ctx context.Context, cookies, userAgent string) (string, string, string, error) {
	if !strings.Contains(cookies, "li_at=") {
		return "", "", "", errors.New("LinkedIn sign-in didn't finish (no session cookie yet)")
	}
	c := creds{Cookies: cookies, UserAgent: userAgent}
	cl, err := c.client(ctx, linkedingo.NewURN(""), "", linkedingo.Handlers{})
	if err != nil {
		return "", "", "", err
	}
	p, err := cl.GetCurrentUserProfile(ctx)
	if err != nil {
		return "", "", "", fmt.Errorf("LinkedIn rejected the session: %w", err)
	}
	id := p.MiniProfile.EntityURN.ID()
	if id == "" {
		return "", "", "", errors.New("LinkedIn didn't return your profile")
	}
	secret, _ := json.Marshal(c)
	return p.MiniProfile.EntityURN.String(), strings.TrimSpace(p.MiniProfile.FirstName + " " + p.MiniProfile.LastName), string(secret), nil
}

func Factory(a store.Account, s connector.Sink) (connector.Connector, error) {
	return &Connector{acct: a, sink: s}, nil
}

type Connector struct {
	acct store.Account
	sink connector.Sink
	mu   sync.Mutex
	cl   *linkedingo.Client
	stop context.CancelFunc
}

func (l *Connector) Network() string { return "linkedin" }

func (l *Connector) Start(ctx context.Context) error {
	st := l.sink.Store()
	raw, _ := st.Secret(ctx, l.acct.ID, "session")
	var c creds
	if raw == "" || json.Unmarshal([]byte(raw), &c) != nil {
		l.sink.AccountState(l.acct.ID, "needs_login", "Sign in to LinkedIn again (Settings → Accounts)")
		return nil
	}
	syncTok, _ := st.SyncState(ctx, l.acct.ID, "sync_token")
	rctx, cancel := context.WithCancel(context.Background())
	l.stop = cancel
	cl, err := c.client(rctx, linkedingo.NewURN(l.acct.RemoteID), syncTok, linkedingo.Handlers{
		ClientConnection: func(ctx context.Context, _ *linkedingo.ClientConnection) {
			l.sink.AccountState(l.acct.ID, "connected", "")
		},
		TransientDisconnect: func(ctx context.Context, err error) {
			l.sink.AccountState(l.acct.ID, "connecting", "Reconnecting…")
		},
		BadCredentials: func(ctx context.Context, err error) {
			l.sink.AccountState(l.acct.ID, "needs_login", "LinkedIn signed you out — sign in again in Settings")
		},
		DecoratedEvent: func(ctx context.Context, e *linkedingo.DecoratedEvent) { l.event(ctx, e) },
		ConversationsSyncToken: func(ctx context.Context, tok string) {
			_ = l.sink.Store().SetSyncState(context.Background(), l.acct.ID, "sync_token", tok)
		},
	})
	if err != nil {
		return err
	}
	l.mu.Lock()
	l.cl = cl
	l.mu.Unlock()
	go func() {
		l.importRecent(rctx)
		backoff := 5 * time.Second
		for rctx.Err() == nil {
			if err := cl.RealtimeConnect(rctx); err != nil && rctx.Err() == nil {
				slog.Warn("linkedin realtime", "err", err)
			}
			select {
			case <-rctx.Done():
				return
			case <-time.After(backoff):
			}
			backoff = min(backoff*2, 5*time.Minute)
		}
	}()
	return nil
}

func (l *Connector) Stop() {
	if l.stop != nil {
		l.stop()
	}
	l.mu.Lock()
	if l.cl != nil {
		l.cl.RealtimeDisconnect()
	}
	l.mu.Unlock()
}

func (l *Connector) client() *linkedingo.Client {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.cl
}

func name(p linkedingo.MessagingParticipant) string {
	if m := p.ParticipantType.Member; m != nil {
		return strings.TrimSpace(m.FirstName.Text + " " + m.LastName.Text)
	}
	if o := p.ParticipantType.Organization; o != nil {
		b, _ := json.Marshal(o)
		var v struct{ Name struct{ Text string } }
		_ = json.Unmarshal(b, &v)
		return v.Name.Text
	}
	return "LinkedIn"
}

func (l *Connector) title(c linkedingo.Conversation) string {
	if c.Title != "" {
		return c.Title
	}
	var names []string
	for _, p := range c.ConversationParticipants {
		if p.EntityURN.ID() != linkedingo.NewURN(l.acct.RemoteID).ID() {
			names = append(names, name(p))
		}
	}
	return strings.Join(names, ", ")
}

func (l *Connector) upsertConv(ctx context.Context, c linkedingo.Conversation) int64 {
	kind := "dm"
	if c.GroupChat {
		kind = "group"
	}
	id, err := l.sink.Store().UpsertChat(ctx, l.acct.ID, store.ChatInfo{RemoteID: c.EntityURN.String(), Kind: kind, Title: l.title(c)})
	if err != nil {
		return 0
	}
	return id
}

func (l *Connector) importRecent(ctx context.Context) {
	cl := l.client()
	res, err := cl.GetConversationsUpdatedBefore(ctx, time.Now())
	if err != nil {
		slog.Warn("linkedin conversations", "err", err)
		return
	}
	for _, c := range res.Elements {
		chatID := l.upsertConv(ctx, c)
		if chatID == 0 {
			continue
		}
		for _, m := range c.Messages.Elements {
			l.ingest(ctx, chatID, m, false)
		}
		if c.Read {
			_ = l.sink.Store().MarkChatRead(ctx, chatID)
		}
	}
	l.sink.ChatsChanged()
}

func (l *Connector) event(ctx context.Context, e *linkedingo.DecoratedEvent) {
	d := e.Payload.Data
	switch {
	case d.DecoratedMessage != nil:
		m := d.DecoratedMessage.Result
		conv := m.Conversation
		if conv.EntityURN.String() == "" {
			conv.EntityURN = m.ConversationURN
		}
		chatID := l.upsertConv(ctx, conv)
		if chatID > 0 {
			l.ingest(ctx, chatID, m, true)
		}
	case d.DecoratedConversation != nil:
		if id := l.upsertConv(ctx, d.DecoratedConversation.Result); id > 0 && d.DecoratedConversation.Result.Read {
			_ = l.sink.Store().MarkChatRead(ctx, id)
			l.sink.ChatsChanged(id)
		}
	case d.DecoratedSeenReceipt != nil:
		r := d.DecoratedSeenReceipt.Result
		_, _ = l.sink.Store().DB.ExecContext(ctx, `UPDATE messages SET status = 'read' WHERE remote_id = ? AND is_from_me = 1`, r.Message.EntityURN.String())
		l.sink.ChatsChanged()
	}
}

func (l *Connector) ingest(ctx context.Context, chatID int64, m linkedingo.Message, live bool) {
	st := l.sink.Store()
	me := linkedingo.NewURN(l.acct.RemoteID).ID()
	fromMe := m.Sender.EntityURN.ID() == me
	body := m.Body.Text
	kind := "text"
	type att struct {
		mime, name, url string
		size            int
	}
	var atts []att
	for _, rc := range m.RenderContent {
		switch {
		case rc.VectorImage != nil:
			a := rc.VectorImage.GetLargestArtifact()
			atts = append(atts, att{"image/jpeg", "photo.jpg", rc.VectorImage.RootURL + a.FileIdentifyingURLPathSegment, 0})
			kind = "image"
		case rc.File != nil:
			atts = append(atts, att{rc.File.MediaType, rc.File.Name, rc.File.URL, rc.File.ByteSize})
			kind = "file"
		case rc.Audio != nil:
			atts = append(atts, att{"audio/mp4", "voice.m4a", rc.Audio.URL, 0})
			kind = "audio"
		}
	}
	if body != "" {
		kind = "text"
	}
	if body == "" && len(atts) == 0 {
		return
	}
	senderName := ""
	if !fromMe {
		senderName = name(m.Sender)
	}
	id, inserted, err := st.InsertMessage(ctx, store.Message{
		ChatID: chatID, RemoteID: m.EntityURN.String(), SenderID: m.Sender.EntityURN.String(), SenderName: senderName,
		IsFromMe: fromMe, TS: m.DeliveredAt.UnixMilli(), Kind: kind, Body: body,
	})
	if err != nil || !inserted {
		return
	}
	for _, a := range atts {
		_, _ = st.DB.ExecContext(ctx, `INSERT INTO attachments (message_id, mime, name, size, remote_ref) VALUES (?, ?, ?, ?, ?)`,
			id, a.mime, mailfmt.FixName(a.name, a.mime), a.size, base64.StdEncoding.EncodeToString([]byte(a.url)))
	}
	l.sink.ChatsChanged(chatID)
	if live && !fromMe {
		l.sink.Notify(l.acct.ID, chatID, id)
	}
}

func (l *Connector) Send(ctx context.Context, out connector.Outgoing) (string, error) {
	cl := l.client()
	if cl == nil {
		return "", errors.New("LinkedIn isn't connected")
	}
	if len(out.Files) > 0 {
		return "", &connector.PlainError{Plain: "Frequency can't send files to LinkedIn yet. Send this one from linkedin.com."}
	}
	if err := out.GoingOut(); err != nil {
		return "", err
	}
	res, err := cl.SendMessage(ctx, linkedingo.NewURN(out.ChatRemoteID), linkedingo.SendMessageBody{Text: out.Text}, nil, uuid.NewString(), linkedingo.ConversationStateAccepted)
	if err != nil {
		if strings.Contains(err.Error(), "429") {
			return "", &connector.RateLimitedError{RetryAfter: 5 * time.Minute, Reason: "linkedin"}
		}
		return "", err
	}
	return res.Data.EntityURN.String(), nil
}

func (l *Connector) MarkRead(ctx context.Context, chatRemoteID string) error {
	cl := l.client()
	if cl == nil {
		return nil
	}
	_, err := cl.MarkConversationRead(ctx, linkedingo.NewURN(chatRemoteID))
	return err
}

func (l *Connector) React(ctx context.Context, chatRemoteID, msgRemoteID, senderID, emoji string) error {
	cl := l.client()
	if cl == nil || emoji == "" {
		return errors.New("can't react here")
	}
	return cl.SendReaction(ctx, linkedingo.NewURN(msgRemoteID), emoji)
}

func (l *Connector) FetchAttachment(ctx context.Context, messageID int64, ref, name string) (string, error) {
	cl := l.client()
	if cl == nil {
		return "", errors.New("not connected")
	}
	url, err := base64.StdEncoding.DecodeString(ref)
	if err != nil {
		return "", err
	}
	data, err := cl.DownloadBytes(ctx, string(url))
	if err != nil {
		return "", err
	}
	return mailfmt.SaveFile(l.sink.DataDir(), messageID, name, data)
}
