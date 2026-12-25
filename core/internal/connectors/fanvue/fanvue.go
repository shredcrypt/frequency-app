package fanvue

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"frequency/core/internal/connector"
	"frequency/core/internal/store"
)

// How often new messages are checked. One small request per poll (plus one per chat with news).
// Fanvue has no live connection for apps (its webhooks need a public server), so we ask every 5 s:
// ~12 small requests a minute, well inside Fanvue's 200/min allowance.
const pollEvery = 5 * time.Second

type chatUser struct {
	UUID        string  `json:"uuid"`
	Handle      string  `json:"handle"`
	DisplayName string  `json:"displayName"`
	Nickname    *string `json:"nickname"`
	AvatarURL   *string `json:"avatarUrl"`
}

func (u chatUser) name() string {
	if u.Nickname != nil && strings.TrimSpace(*u.Nickname) != "" {
		return *u.Nickname
	}
	if u.DisplayName != "" {
		return u.DisplayName
	}
	return "@" + u.Handle
}

type chatSummary struct {
	IsRead      bool     `json:"isRead"`
	Unread      int      `json:"unreadMessagesCount"`
	User        chatUser `json:"user"`
	LastMessage *struct {
		UUID       string `json:"uuid"`
		SenderUUID string `json:"senderUuid"`
	} `json:"lastMessage"`
}

type apiMessage struct {
	UUID   string  `json:"uuid"`
	Text   *string `json:"text"`
	SentAt *string `json:"sentAt"`
	Sender struct {
		UUID string `json:"uuid"`
	} `json:"sender"`
	HasMedia  *bool   `json:"hasMedia"`
	MediaType *string `json:"mediaType"`
	Pricing   *struct {
		USD struct {
			Price int `json:"price"`
		} `json:"USD"`
	} `json:"pricing"`
	PurchasedAt *string `json:"purchasedAt"`
	IsRead      bool    `json:"isRead"`
}

type page[T any] struct {
	Data       []T `json:"data"`
	Pagination struct {
		HasMore bool `json:"hasMore"`
	} `json:"pagination"`
}

func Factory(a store.Account, s connector.Sink) (connector.Connector, error) {
	return &Connector{
		acct:        a,
		sink:        s,
		avatars:     map[string]string{},
		lastMsg:     map[string]string{},
		unreadChats: map[int64]bool{},
		seenChecked: map[int64]time.Time{},
	}, nil
}

type Connector struct {
	acct             store.Account
	sink             connector.Sink
	cl               *client
	stop             context.CancelFunc
	mu               sync.Mutex
	avatars          map[string]string // fan uuid → avatar URL (from the chat list)
	lastMsg          map[string]string // fan uuid → lastMessage UUID cache
	unreadChats      map[int64]bool    // chat ids known to have unread > 0
	unreadSeeded     bool
	seenChecked      map[int64]time.Time // chat id → last seen-tick check time
	earnPath         string              // tips/unlocks endpoint, once known
	lastEarn         time.Time
	lastEarnSyncSave time.Time
	earnOff          bool // the token lacks read:insights: stop asking
	kick             chan struct{}
}

func (c *Connector) Network() string { return "fanvue" }

func (c *Connector) Start(ctx context.Context) error {
	st := c.sink.Store()
	app, err := LoadApp(ctx, st)
	if err != nil {
		return err
	}
	sess, _ := st.Secret(ctx, c.acct.ID, "session")
	var tok token
	if json.Unmarshal([]byte(sess), &tok) != nil || tok.Access == "" {
		c.sink.AccountState(c.acct.ID, "needs_login", "Sign in to Fanvue again (Settings → Accounts)")
		return nil
	}
	c.cl = &client{app: app, tok: tok, save: func(t token) {
		b, err := json.Marshal(t)
		if err != nil {
			slog.Error("fanvue save sign-in", "err", err)
			return
		}
		if err := st.SetSecret(context.Background(), c.acct.ID, "session", string(b)); err != nil {
			slog.Error("fanvue save sign-in", "err", err)
		}
	}, reload: func() (token, bool) {
		var t token
		s, err := st.Secret(context.Background(), c.acct.ID, "session")
		return t, err == nil && json.Unmarshal([]byte(s), &t) == nil && t.Access != ""
	}, claim: func(ctx context.Context) (func(), bool, error) {
		// Held across the refresh so a second core (an update, a relaunch) can't rotate the same sign-in.
		return st.ClaimSyncLock(ctx, c.acct.ID, "fanvue.refresh", 4*time.Minute)
	}}
	c.kick = make(chan struct{}, 1)
	lctx, cancel := context.WithCancel(context.Background())
	c.stop = cancel
	c.sink.AccountState(c.acct.ID, "connecting", "")
	go c.loop(lctx)
	return nil
}

func (c *Connector) Stop() {
	if c.stop != nil {
		c.stop()
	}
}

// Client lets the engine use this account for scheduling posts.
func (c *Connector) Client() (*client, bool) { return c.cl, c.cl != nil }

func (c *Connector) loop(ctx context.Context) {
	st := c.sink.Store()
	if v, _ := st.SyncState(ctx, c.acct.ID, "init"); v == "" {
		if err := c.poll(ctx, 3, false); err != nil {
			c.fail(err)
			if errors.Is(err, errSignedOut) {
				<-ctx.Done()
				return
			}
		} else {
			_ = st.SetSyncState(ctx, c.acct.ID, "init", "1")
		}
	}
	backoff := pollEvery
	consecFails := 0
	for {
		if err := c.poll(ctx, 1, true); err != nil {
			if errors.Is(err, errSignedOut) {
				c.fail(err)
				<-ctx.Done()
				return
			}
			consecFails++
			if strings.Contains(err.Error(), "sign in again") || consecFails >= 3 {
				c.fail(err)
			} else if !errors.Is(err, context.Canceled) {
				slog.Info("fanvue transient poll error", "attempt", consecFails, "err", err)
			}
			if rl, ok := connector.AsRateLimited(err); ok {
				backoff = 2 * rl.RetryAfter
			} else if backoff < 5*time.Minute {
				backoff *= 2
			}
		} else {
			consecFails = 0
			c.sink.AccountState(c.acct.ID, "connected", "")
			backoff = pollEvery
			if !c.earnOff && time.Since(c.lastEarn) >= earnEvery {
				c.lastEarn = time.Now()
				if err := c.pollEarnings(ctx); err != nil && !errors.Is(err, context.Canceled) {
					slog.Warn("fanvue tips", "err", err)
					if strings.Contains(err.Error(), ": 403") {
						c.earnOff = true
					}
				}
			}
		}
		timer := time.NewTimer(backoff)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		case <-c.kick: // Refresh: check now and forget the backoff
			timer.Stop()
			backoff = pollEvery
			c.lastEarn = time.Time{}
		}
	}
}

// Refresh checks Fanvue right away (the Refresh button, or opening a Fanvue chat).
func (c *Connector) Refresh() {
	if c.kick == nil {
		return
	}
	select {
	case c.kick <- struct{}{}:
	default:
	}
}

func (c *Connector) fail(err error) {
	if errors.Is(err, context.Canceled) {
		return
	}
	slog.Warn("fanvue", "err", err)
	state := "error"
	if errors.Is(err, errSignedOut) || strings.Contains(err.Error(), "sign in again") || strings.Contains(err.Error(), "Sign in again") {
		state = "needs_login"
	}
	c.sink.AccountState(c.acct.ID, state, err.Error())
}

func (c *Connector) seedUnread(ctx context.Context) {
	c.mu.Lock()
	seeded := c.unreadSeeded
	c.mu.Unlock()
	if seeded {
		return
	}
	rows, err := c.sink.Store().DB.QueryContext(ctx, `SELECT id FROM chats WHERE account_id = ? AND unread > 0`, c.acct.ID)
	if err != nil {
		return
	}
	defer rows.Close()
	c.mu.Lock()
	if !c.unreadSeeded {
		for rows.Next() {
			var id int64
			if rows.Scan(&id) == nil {
				c.unreadChats[id] = true
			}
		}
		c.unreadSeeded = true
	}
	c.mu.Unlock()
}

// poll reads the newest chats and pulls messages for any chat whose last message changed.
func (c *Connector) poll(ctx context.Context, pages int, live bool) error {
	st := c.sink.Store()
	c.seedUnread(ctx)
	var touched []int64
	for p := 1; p <= pages; p++ {
		var res page[chatSummary]
		q := url.Values{"page": {fmt.Sprint(p)}, "size": {"20"}, "sortBy": {"most_recent_messages"}}
		if err := c.cl.do(ctx, "GET", "/chats?"+q.Encode(), nil, &res); err != nil {
			return err
		}
		for _, ch := range res.Data {
			if ch.User.AvatarURL != nil {
				c.mu.Lock()
				if c.avatars[ch.User.UUID] != *ch.User.AvatarURL {
					c.avatars[ch.User.UUID] = *ch.User.AvatarURL
				}
				c.mu.Unlock()
			}
			chatID, err := st.UpsertChat(ctx, c.acct.ID, store.ChatInfo{RemoteID: ch.User.UUID, Kind: "dm", Title: ch.User.name()})
			if err != nil {
				continue
			}
			if ch.LastMessage == nil {
				continue
			}
			c.mu.Lock()
			last, cached := c.lastMsg[ch.User.UUID]
			c.mu.Unlock()
			if !cached {
				last, _ = st.SyncState(ctx, c.acct.ID, "lm:"+ch.User.UUID)
				c.mu.Lock()
				c.lastMsg[ch.User.UUID] = last
				c.mu.Unlock()
			}
			if last != ch.LastMessage.UUID {
				if err := c.syncChat(ctx, chatID, ch.User, live && last != ""); err != nil {
					return err
				}
				_ = st.SetSyncState(ctx, c.acct.ID, "lm:"+ch.User.UUID, ch.LastMessage.UUID)
				c.mu.Lock()
				c.lastMsg[ch.User.UUID] = ch.LastMessage.UUID
				c.mu.Unlock()
				touched = append(touched, chatID)
			} else if ch.LastMessage.SenderUUID == c.acct.RemoteID {
				// Your message is last: refresh its "seen" tick now and then (cheap: 5 messages).
				if c.needsSeenCheck(ctx, chatID) {
					_ = c.syncChat(ctx, chatID, ch.User, false)
					touched = append(touched, chatID)
				}
			}
			if ch.IsRead && ch.Unread == 0 {
				c.mu.Lock()
				wasUnread := c.unreadChats[chatID]
				c.mu.Unlock()
				if wasUnread {
					_ = st.MarkChatRead(ctx, chatID)
					c.mu.Lock()
					delete(c.unreadChats, chatID)
					c.mu.Unlock()
					touched = append(touched, chatID)
				}
			}
		}
		if !res.Pagination.HasMore {
			break
		}
	}
	if len(touched) > 0 {
		c.sink.ChatsChanged(touched...)
	}
	return nil
}

// needsSeenCheck: your newest message (sent in the last day) isn't marked seen yet; check at most every 2 min.
func (c *Connector) needsSeenCheck(ctx context.Context, chatID int64) bool {
	c.mu.Lock()
	lastChecked := c.seenChecked[chatID]
	c.mu.Unlock()
	if !lastChecked.IsZero() && time.Since(lastChecked) < 2*time.Minute {
		return false
	}
	st := c.sink.Store()
	var status string
	var ts int64
	err := st.DB.QueryRowContext(ctx, `SELECT status, ts FROM messages WHERE chat_id = ? AND is_from_me = 1 ORDER BY ts DESC LIMIT 1`, chatID).Scan(&status, &ts)
	if err != nil || status == "read" || time.Since(time.UnixMilli(ts)) > 24*time.Hour {
		c.mu.Lock()
		c.seenChecked[chatID] = time.Now()
		c.mu.Unlock()
		return false
	}
	key := fmt.Sprintf("seen:%d", chatID)
	if lastChecked.IsZero() {
		if v, _ := st.SyncState(ctx, c.acct.ID, key); v != "" {
			var t int64
			fmt.Sscan(v, &t)
			if time.Since(time.UnixMilli(t)) < 2*time.Minute {
				c.mu.Lock()
				c.seenChecked[chatID] = time.UnixMilli(t)
				c.mu.Unlock()
				return false
			}
		}
	}
	now := time.Now()
	c.mu.Lock()
	c.seenChecked[chatID] = now
	c.mu.Unlock()
	_ = st.SetSyncState(ctx, c.acct.ID, key, fmt.Sprint(now.UnixMilli()))
	return true
}

func (c *Connector) syncChat(ctx context.Context, chatID int64, fan chatUser, live bool) error {
	var res page[apiMessage]
	q := url.Values{"page": {"1"}, "size": {"20"}, "markAsRead": {"false"}}
	if err := c.cl.do(ctx, "GET", "/chats/"+url.PathEscape(fan.UUID)+"/messages?"+q.Encode(), nil, &res); err != nil {
		return err
	}
	msgs := res.Data
	sort.Slice(msgs, func(i, j int) bool { return ts(msgs[i]) < ts(msgs[j]) })
	st := c.sink.Store()
	for _, m := range msgs {
		fromMe := m.Sender.UUID == c.acct.RemoteID
		kind, body := describe(m)
		status := ""
		if fromMe {
			status = "delivered"
			if m.IsRead {
				status = "read"
			}
		}
		name := ""
		if !fromMe {
			name = fan.name()
		}
		id, inserted, err := st.InsertMessage(ctx, store.Message{ChatID: chatID, RemoteID: m.UUID, SenderID: m.Sender.UUID,
			SenderName: name, IsFromMe: fromMe, TS: ts(m), Kind: kind, Body: body, Status: status})
		if err != nil {
			continue
		}
		if inserted && !fromMe {
			c.mu.Lock()
			c.unreadChats[chatID] = true
			c.mu.Unlock()
			if live {
				c.sink.Notify(c.acct.ID, chatID, id)
			}
		}
		if !inserted && fromMe && status == "read" {
			_, _ = st.DB.ExecContext(ctx, `UPDATE messages SET status = 'read' WHERE chat_id = ? AND remote_id = ? AND is_from_me = 1
				AND status IN ('sent','delivered')`, chatID, m.UUID)
		}
	}
	return nil
}

func ts(m apiMessage) int64 {
	if m.SentAt != nil {
		if t, err := time.Parse(time.RFC3339Nano, *m.SentAt); err == nil {
			return t.UnixMilli()
		}
	}
	return time.Now().UnixMilli()
}

func describe(m apiMessage) (kind, body string) {
	kind, body = "text", ""
	if m.Text != nil {
		body = strings.TrimSpace(*m.Text)
	}
	if m.HasMedia != nil && *m.HasMedia && m.MediaType != nil {
		label := map[string]string{"image": "📷 Photo", "video": "🎥 Video", "audio": "🎤 Voice note", "document": "📎 File"}[*m.MediaType]
		if label == "" {
			label = "📎 Media"
		}
		if m.Pricing != nil && m.Pricing.USD.Price > 0 {
			label += fmt.Sprintf(" · 💰 $%.2f", float64(m.Pricing.USD.Price)/100)
			if m.PurchasedAt != nil {
				label += " (unlocked)"
			}
		}
		if body == "" {
			body = label
		} else {
			body = label + "\n" + body
		}
	}
	return
}

// Send posts a text (and optional files, uploaded first) to the fan.
func (c *Connector) Send(ctx context.Context, out connector.Outgoing) (string, error) {
	if c.cl == nil {
		return "", errors.New("Fanvue isn't signed in")
	}
	media := []string{}
	for _, f := range out.Files {
		id, err := UploadMedia(ctx, c.cl, f, out.Progress)
		if err != nil {
			return "", err
		}
		if err := WaitReady(ctx, c.cl, id); err != nil {
			return "", err
		}
		media = append(media, id)
	}
	var text any
	if t := strings.TrimSpace(out.Text); t != "" {
		text = t
	}
	var res struct {
		MessageUUID string `json:"messageUuid"`
	}
	if err := out.GoingOut(); err != nil {
		return "", err
	}
	err := c.cl.do(ctx, "POST", "/chats/"+url.PathEscape(out.ChatRemoteID)+"/message",
		map[string]any{"text": text, "mediaUuids": media, "price": nil, "templateUuid": nil}, &res)
	return res.MessageUUID, err
}

func (c *Connector) MarkRead(ctx context.Context, chatRemoteID string) error {
	if c.cl == nil {
		return nil
	}
	return c.cl.do(ctx, "PATCH", "/chats/"+url.PathEscape(chatRemoteID), map[string]any{"isRead": true}, nil)
}

// Avatar downloads the fan's profile picture once (small file on disk).
func (c *Connector) Avatar(ctx context.Context, chatRemoteID, kind string) (string, error) {
	c.mu.Lock()
	u := c.avatars[chatRemoteID]
	c.mu.Unlock()
	if u == "" {
		return "", nil
	}
	dir := filepath.Join(c.sink.DataDir(), "avatars")
	_ = os.MkdirAll(dir, 0o700)
	path := filepath.Join(dir, "fanvue-"+strings.ReplaceAll(filepath.Base(chatRemoteID), ".", "_")+".jpg")
	if _, err := os.Stat(path); err == nil {
		return path, nil
	}
	req, _ := http.NewRequestWithContext(ctx, "GET", u, nil)
	resp, err := httpc.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return "", nil
	}
	f, err := os.Create(path)
	if err != nil {
		return "", err
	}
	_, err = io.Copy(f, io.LimitReader(resp.Body, 5<<20))
	f.Close()
	return path, err
}
