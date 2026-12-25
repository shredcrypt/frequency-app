package telegram

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strconv"
	"strings"

	"github.com/gotd/td/tg"
	"github.com/gotd/td/tgerr"

	"frequency/core/internal/connector"
	"frequency/core/internal/store"
)

// A Telegram chat is addressed by its id plus a key ("access hash") that Telegram hands out.
// When the saved key is wrong, every request for that chat fails with one of these.
func stalePeer(err error) bool {
	return tgerr.Is(err, "PEER_ID_INVALID", "CHANNEL_INVALID", "CHAT_ID_INVALID", "USER_ID_INVALID")
}

func peerKind(key string) string {
	switch {
	case strings.HasPrefix(key, "ch"):
		return "channel"
	case strings.HasPrefix(key, "c"):
		return "group"
	case strings.HasPrefix(key, "u"):
		return "person"
	}
	return "unknown"
}

// withPeer runs one request for a chat. If Telegram rejects the saved key, the key is looked
// up again (once) and the request repeated, so one stale key never loses a message.
func (t *Connector) withPeer(ctx context.Context, key string, do func(tg.InputPeerClass) error) error {
	peer, err := t.inputPeer(ctx, key)
	if err == nil {
		if err = do(peer); !stalePeer(err) {
			return err
		}
	}
	slog.Warn("telegram chat key rejected, looking it up again", "kind", peerKind(key), "err", connector.Brief(err))
	fresh, rerr := t.repairPeer(ctx, key)
	if rerr != nil {
		slog.Warn("telegram chat key repair failed", "kind", peerKind(key), "err", connector.Brief(rerr))
		return rerr
	}
	slog.Info("telegram chat key repaired", "kind", peerKind(key))
	return do(fresh)
}

// fullKey returns the usable key for a chat from one reply's users/chats (never a "min" one).
func fullKey(e tg.Entities, key string) (int64, bool) {
	switch {
	case strings.HasPrefix(key, "ch"):
		id, _ := strconv.ParseInt(key[2:], 10, 64)
		if c := e.Channels[id]; c != nil && !c.Min && c.AccessHash != 0 {
			return c.AccessHash, true
		}
	case strings.HasPrefix(key, "u"):
		id, _ := strconv.ParseInt(key[1:], 10, 64)
		if u := e.Users[id]; u != nil && !u.Min && u.AccessHash != 0 {
			return u.AccessHash, true
		}
	}
	return 0, false
}

// repairPeer finds the current key for a chat:
// people and channels: your chat list (up to 300 chats), then a message already saved from that chat;
// small groups have no key, so the only fix is following a group that was upgraded to a supergroup.
func (t *Connector) repairPeer(ctx context.Context, key string) (tg.InputPeerClass, error) {
	api := t.client()
	if api == nil {
		return nil, errors.New("Telegram isn't connected")
	}
	if strings.HasPrefix(key, "c") && !strings.HasPrefix(key, "ch") {
		return t.repairGroup(ctx, api, key)
	}
	// 1. The chat list, 100 at a time.
	req := &tg.MessagesGetDialogsRequest{OffsetPeer: &tg.InputPeerEmpty{}, Limit: 100}
	for page := 0; page < 3; page++ {
		res, err := api.MessagesGetDialogs(ctx, req)
		if err != nil {
			return nil, err
		}
		var dialogs []tg.DialogClass
		var msgs []tg.MessageClass
		var users []tg.UserClass
		var chats []tg.ChatClass
		switch v := res.(type) {
		case *tg.MessagesDialogs: // the whole list in one reply
			dialogs, msgs, users, chats = v.Dialogs, v.Messages, v.Users, v.Chats
			page = 3
		case *tg.MessagesDialogsSlice:
			dialogs, msgs, users, chats = v.Dialogs, v.Messages, v.Users, v.Chats
		}
		e := entities(users, chats)
		t.remember(ctx, e)
		if _, ok := fullKey(e, key); ok {
			return t.inputPeer(ctx, key)
		}
		next, ok := nextDialogsPage(dialogs, msgs, e)
		if !ok {
			break
		}
		req = next
	}
	// 2. A message already saved from this chat (a person's messages come back with the full user).
	if strings.HasPrefix(key, "u") {
		rows, err := t.sink.Store().DB.QueryContext(ctx, `SELECT m.remote_id FROM messages m JOIN chats c ON c.id = m.chat_id
			WHERE c.account_id = ? AND c.remote_id = ? AND m.remote_id != '' ORDER BY m.ts DESC LIMIT 5`, t.acct.ID, key)
		if err == nil {
			var ids []tg.InputMessageClass
			for rows.Next() {
				var r string
				if rows.Scan(&r) == nil {
					if n, err := strconv.Atoi(r); err == nil && n > 0 {
						ids = append(ids, &tg.InputMessageID{ID: n})
					}
				}
			}
			rows.Close()
			if len(ids) > 0 {
				if res, err := api.MessagesGetMessages(ctx, ids); err == nil {
					if mm, ok := res.(interface {
						GetUsers() []tg.UserClass
						GetChats() []tg.ChatClass
					}); ok {
						e := entities(mm.GetUsers(), mm.GetChats())
						t.remember(ctx, e)
						if _, ok := fullKey(e, key); ok {
							return t.inputPeer(ctx, key)
						}
					}
				}
			}
		}
	}
	// 3. Your Telegram contacts (one request), for a person who is in neither place.
	if strings.HasPrefix(key, "u") {
		if res, err := api.ContactsGetContacts(ctx, 0); err == nil {
			if cc, ok := res.(*tg.ContactsContacts); ok {
				e := entities(cc.Users, nil)
				t.remember(ctx, e)
				if _, ok := fullKey(e, key); ok {
					return t.inputPeer(ctx, key)
				}
			}
		}
	}
	return nil, &connector.PlainError{Plain: "Telegram wouldn't accept this chat from Frequency. Open this chat in the Telegram app once (send or receive one message there), then press Retry here."}
}

// nextDialogsPage builds the request for the next 100 chats: Telegram pages the list by the
// last chat's newest message (date, id) and the chat itself.
func nextDialogsPage(dialogs []tg.DialogClass, msgs []tg.MessageClass, e tg.Entities) (*tg.MessagesGetDialogsRequest, bool) {
	for i := len(dialogs) - 1; i >= 0; i-- {
		d, ok := dialogs[i].(*tg.Dialog)
		if !ok {
			continue
		}
		var peer tg.InputPeerClass
		switch p := d.Peer.(type) {
		case *tg.PeerUser:
			if u := e.Users[p.UserID]; u != nil {
				peer = &tg.InputPeerUser{UserID: u.ID, AccessHash: u.AccessHash}
			}
		case *tg.PeerChat:
			peer = &tg.InputPeerChat{ChatID: p.ChatID}
		case *tg.PeerChannel:
			if c := e.Channels[p.ChannelID]; c != nil {
				peer = &tg.InputPeerChannel{ChannelID: c.ID, AccessHash: c.AccessHash}
			}
		}
		if peer == nil {
			continue
		}
		for _, m := range msgs {
			if mm, ok := m.(*tg.Message); ok && mm.ID == d.TopMessage && peerKey(mm.PeerID) == peerKey(d.Peer) {
				return &tg.MessagesGetDialogsRequest{OffsetDate: mm.Date, OffsetID: mm.ID, OffsetPeer: peer, Limit: 100}, true
			}
		}
	}
	return nil, false
}

// repairGroup: a small group has no key. "Invalid" there means the group was upgraded to a
// supergroup (it then lives on as a channel) or you are no longer in it.
func (t *Connector) repairGroup(ctx context.Context, api *tg.Client, key string) (tg.InputPeerClass, error) {
	id, _ := strconv.ParseInt(key[1:], 10, 64)
	res, err := api.MessagesGetChats(ctx, []int64{id})
	if err != nil {
		return nil, err
	}
	for _, c := range res.GetChats() {
		switch g := c.(type) {
		case *tg.Chat:
			if g.ID != id {
				continue
			}
			if in, ok := g.MigratedTo.(*tg.InputChannel); ok && in.ChannelID != 0 {
				chKey := "ch" + strconv.FormatInt(in.ChannelID, 10)
				t.mu.Lock()
				t.peers[chKey] = in.AccessHash
				t.mu.Unlock()
				_, _ = t.hub.stateDB.ExecContext(ctx, `INSERT INTO tg_peers (owner, peer, access_hash) VALUES (?, ?, ?) ON CONFLICT DO UPDATE SET access_hash = excluded.access_hash`, t.uid, chKey, in.AccessHash)
				// Keep the same chat row (and its history) pointing at the upgraded group, unless
				// the upgraded group already has its own row.
				_, _ = t.sink.Store().DB.ExecContext(ctx, `UPDATE chats SET remote_id = ? WHERE account_id = ? AND remote_id = ?
					AND NOT EXISTS (SELECT 1 FROM chats WHERE account_id = ? AND remote_id = ?)`, chKey, t.acct.ID, key, t.acct.ID, chKey)
				slog.Info("telegram group was upgraded to a supergroup, following it")
				return &tg.InputPeerChannel{ChannelID: in.ChannelID, AccessHash: in.AccessHash}, nil
			}
			if g.Left || g.Deactivated {
				return nil, &connector.PlainError{Plain: "You are no longer in this Telegram group, so the message can't be sent there."}
			}
		case *tg.ChatForbidden:
			if g.ID == id {
				return nil, &connector.PlainError{Plain: "You are no longer in this Telegram group, so the message can't be sent there."}
			}
		}
	}
	return nil, &connector.PlainError{Plain: "Telegram wouldn't accept this group from Frequency. Open the group in the Telegram app once, then press Retry here."}
}

// What Telegram's refusals mean, in plain words. Anything not listed is shown with its code.
var plainCodes = map[string]string{
	"USER_IS_BLOCKED":           "You blocked this person on Telegram, so the message can't be sent. Unblock them in the Telegram app first.",
	"YOU_BLOCKED_USER":          "You blocked this person on Telegram, so the message can't be sent. Unblock them in the Telegram app first.",
	"INPUT_USER_DEACTIVATED":    "This Telegram account was deleted, so messages can't reach it.",
	"USER_DEACTIVATED":          "This Telegram account was deleted, so messages can't reach it.",
	"CHAT_WRITE_FORBIDDEN":      "You aren't allowed to write in this Telegram chat.",
	"CHAT_SEND_PLAIN_FORBIDDEN": "This Telegram chat doesn't allow text messages.",
	"CHAT_SEND_MEDIA_FORBIDDEN": "This Telegram chat doesn't allow photos or files.",
	"CHAT_RESTRICTED":           "Telegram has restricted this chat, so messages can't be sent there.",
	"CHAT_ADMIN_REQUIRED":       "Only admins can do that in this Telegram chat.",
	"USER_BANNED_IN_CHANNEL":    "Telegram has limited your account from writing in groups and channels for now.",
	"CHANNEL_PRIVATE":           "You are no longer in this Telegram channel or group.",
	"PEER_FLOOD":                "Telegram is limiting your account from messaging people you haven't talked to. Wait a while before trying again.",
	"MESSAGE_TOO_LONG":          "This message is too long for Telegram (4,096 characters is the limit). Split it into shorter messages.",
	"MEDIA_CAPTION_TOO_LONG":    "The text under this photo or file is too long for Telegram. Shorten it or send the text on its own.",
	"MESSAGE_EMPTY":             "The message is empty.",
	"MESSAGE_ID_INVALID":        "Telegram can't find that message any more.",
	"MESSAGE_NOT_MODIFIED":      "The message already says that.",
	"MESSAGE_EDIT_TIME_EXPIRED": "This message is too old to edit on Telegram.",
	"MESSAGE_DELETE_FORBIDDEN":  "Telegram doesn't let you delete that message.",
	"REACTION_INVALID":          "This Telegram chat doesn't allow that reaction.",
	"PRIVACY_PREMIUM_REQUIRED":  "This person only accepts messages from Telegram Premium accounts or their contacts.",
	"SCHEDULE_TOO_MUCH":         "There are too many scheduled messages in this Telegram chat.",
	"AUTH_KEY_UNREGISTERED":     "Telegram signed this Mac out. Link Telegram again in Settings → Accounts.",
	"SESSION_REVOKED":           "Telegram signed this Mac out. Link Telegram again in Settings → Accounts.",
	"USER_DEACTIVATED_BAN":      "Telegram has banned this account.",
}

// plainErr turns a Telegram failure into what the person should read. "Slow down" replies stay
// rate limits (the engine waits and retries); refusals become plain words and are not retried;
// anything else (network trouble, Telegram's own errors) keeps one short line and is retried.
func plainErr(err error) error {
	if err == nil {
		return nil
	}
	if _, ok := connector.AsRateLimited(err); ok {
		return err
	}
	if d, ok := tgerr.AsFloodWait(err); ok {
		return &connector.RateLimitedError{RetryAfter: d, Reason: "telegram FLOOD_WAIT"}
	}
	if _, ok := connector.AsPlain(err); ok {
		return err
	}
	if rpc, ok := tgerr.As(err); ok {
		if words, ok := plainCodes[rpc.Type]; ok {
			return &connector.PlainError{Plain: words, Err: err}
		}
		if stalePeer(err) {
			return &connector.PlainError{Plain: "Telegram wouldn't accept this chat from Frequency. Open this chat in the Telegram app once (send or receive one message there), then press Retry here.", Err: err}
		}
		if rpc.Code >= 400 && rpc.Code < 500 && rpc.Code != 420 {
			return &connector.PlainError{Plain: fmt.Sprintf("Telegram refused this (its reason: %s).", rpc.Type), Err: err}
		}
		return fmt.Errorf("Telegram had a problem (%s). Trying again.", rpc.Type)
	}
	return errors.New(connector.Brief(err))
}

// ---- search all of Telegram ----

// Found is one result of a search across all of Telegram.
type Found struct {
	Key      string `json:"key"` // chat key, passed back to OpenChat
	Title    string `json:"title"`
	Username string `json:"username"`
	Kind     string `json:"kind"` // person | bot | group | channel
	ChatID   int64  `json:"chat_id"` // > 0 when this chat is already in Frequency
}

// UsernameIn returns the @username in what was typed ("@BotFather", "t.me/botfather",
// "https://t.me/botfather?start=x"), or "" when it isn't one.
func UsernameIn(q string) string {
	q = strings.TrimSpace(q)
	explicit := false
	low := strings.ToLower(q)
	for _, p := range []string{"https://", "http://"} {
		if strings.HasPrefix(low, p) {
			q, low = q[len(p):], low[len(p):]
		}
	}
	for _, p := range []string{"t.me/", "telegram.me/", "telegram.dog/"} {
		if strings.HasPrefix(low, p) {
			q = q[len(p):]
			explicit = true
			break
		}
	}
	if strings.HasPrefix(q, "@") {
		q = q[1:]
		explicit = true
	}
	if !explicit {
		return ""
	}
	if i := strings.IndexAny(q, "/?#"); i >= 0 {
		q = q[:i]
	}
	if len(q) < 4 || len(q) > 32 {
		return ""
	}
	for i, r := range q {
		letter := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z')
		if !(letter || (i > 0 && ((r >= '0' && r <= '9') || r == '_'))) {
			return ""
		}
	}
	return q
}

func foundFrom(p tg.PeerClass, e tg.Entities) (Found, store.ChatInfo, bool) {
	f := Found{Key: peerKey(p)}
	ci := store.ChatInfo{RemoteID: f.Key, Kind: "dm"}
	switch v := p.(type) {
	case *tg.PeerUser:
		u := e.Users[v.UserID]
		if u == nil || u.Min || u.AccessHash == 0 || u.Deleted || u.Self {
			return f, ci, false
		}
		f.Title, f.Username, f.Kind = userName(u), u.Username, "person"
		if u.Bot {
			f.Kind = "bot"
		}
	case *tg.PeerChat:
		c := e.Chats[v.ChatID]
		if c == nil || c.Deactivated || c.Left {
			return f, ci, false
		}
		f.Title, f.Kind, ci.Kind = c.Title, "group", "group"
	case *tg.PeerChannel:
		c := e.Channels[v.ChannelID]
		if c == nil || c.Min || c.AccessHash == 0 {
			return f, ci, false
		}
		f.Title, f.Username, f.Kind, ci.Kind = c.Title, c.Username, "channel", "channel"
		if c.Megagroup {
			f.Kind, ci.Kind = "group", "group"
		}
	default:
		return f, ci, false
	}
	if f.Title == "" && f.Username != "" {
		f.Title = "@" + f.Username
	}
	ci.Title = f.Title
	return f, ci, f.Title != ""
}

// Search looks across all of Telegram (people, bots, groups, channels) the way the search box of
// the Telegram app does. One request per search (two when an @username was typed and not found
// by name), so it only runs when the person asks for it.
func (t *Connector) Search(ctx context.Context, query string) ([]Found, error) {
	api := t.client()
	if api == nil {
		return nil, errors.New("Telegram isn't connected yet. Try again in a moment.")
	}
	q := strings.TrimSpace(query)
	name := UsernameIn(q)
	if name != "" {
		q = name
	}
	if q == "" {
		return nil, errors.New("Type a name or @username to search for.")
	}
	var out []Found
	seen := map[string]bool{}
	infos := map[string]store.ChatInfo{}
	add := func(peers []tg.PeerClass, e tg.Entities) {
		for _, p := range peers {
			f, ci, ok := foundFrom(p, e)
			if !ok || seen[f.Key] || len(out) >= 30 {
				continue
			}
			seen[f.Key] = true
			f.ChatID = t.chatIDFor(ctx, p)
			infos[f.Key] = ci
			out = append(out, f)
		}
	}
	res, err := api.ContactsSearch(ctx, &tg.ContactsSearchRequest{Q: q, Limit: 20})
	switch {
	case err == nil:
		e := entities(res.Users, res.Chats)
		t.remember(ctx, e)
		add(res.MyResults, e)
		add(res.Results, e)
	case tgerr.Is(err, "QUERY_TOO_SHORT", "SEARCH_QUERY_EMPTY"):
		if name == "" {
			return nil, errors.New("Type a longer name to search Telegram.")
		}
	default:
		if d, ok := tgerr.AsFloodWait(err); ok {
			return nil, fmt.Errorf("Telegram asked to wait %d seconds before searching again.", int(d.Seconds())+1)
		}
		slog.Warn("telegram search failed", "err", connector.Brief(err))
		return nil, plainErr(err)
	}
	// An exact @username that the name search didn't return: ask for it directly.
	if name != "" {
		exact := false
		for _, f := range out {
			if strings.EqualFold(f.Username, name) {
				exact = true
				break
			}
		}
		if !exact {
			r, err := api.ContactsResolveUsername(ctx, &tg.ContactsResolveUsernameRequest{Username: name})
			switch {
			case err == nil:
				e := entities(r.Users, r.Chats)
				t.remember(ctx, e)
				before := len(out)
				add([]tg.PeerClass{r.Peer}, e)
				if len(out) > before { // the exact match goes first
					last := out[len(out)-1]
					copy(out[1:], out[:len(out)-1])
					out[0] = last
				}
			case tgerr.Is(err, "USERNAME_NOT_OCCUPIED", "USERNAME_INVALID"):
				// nobody has that username: the (possibly empty) name results stand
			default:
				if d, ok := tgerr.AsFloodWait(err); ok {
					return nil, fmt.Errorf("Telegram asked to wait %d seconds before searching again.", int(d.Seconds())+1)
				}
				slog.Warn("telegram username lookup failed", "err", connector.Brief(err))
				if len(out) == 0 {
					return nil, plainErr(err)
				}
			}
		}
	}
	t.mu.Lock()
	t.found = infos
	t.mu.Unlock()
	slog.Info("telegram search", "results", len(out))
	return out, nil
}

// OpenChat makes a search result a chat in Frequency (with its recent messages, if any) and
// returns the local chat id. Nothing is sent to the other side.
func (t *Connector) OpenChat(ctx context.Context, key string) (int64, error) {
	api := t.client()
	if api == nil {
		return 0, errors.New("Telegram isn't connected yet. Try again in a moment.")
	}
	t.mu.Lock()
	ci, ok := t.found[key]
	t.mu.Unlock()
	if !ok {
		return 0, errors.New("That search result is out of date. Search again.")
	}
	st := t.sink.Store()
	chatID, err := st.UpsertChat(ctx, t.acct.ID, ci)
	if err != nil {
		return 0, err
	}
	err = t.withPeer(ctx, key, func(peer tg.InputPeerClass) error {
		hist, err := api.MessagesGetHistory(ctx, &tg.MessagesGetHistoryRequest{Peer: peer, Limit: 30})
		if err != nil {
			return err
		}
		if mm, ok := hist.(interface {
			GetMessages() []tg.MessageClass
			GetUsers() []tg.UserClass
			GetChats() []tg.ChatClass
		}); ok {
			he := entities(mm.GetUsers(), mm.GetChats())
			t.remember(ctx, he)
			for _, m := range mm.GetMessages() {
				if x, ok := m.(*tg.Message); ok {
					t.ingest(ctx, x, he, false)
				}
			}
		}
		return nil
	})
	if err != nil {
		// The chat still opens (you can write the first message); only its old messages are missing.
		slog.Warn("telegram open chat: history not loaded", "kind", peerKind(key), "err", connector.Brief(err))
	}
	// A chat with no messages yet has no "last message" time and would stay out of the chat list.
	_, _ = st.DB.ExecContext(ctx, `UPDATE chats SET last_ts = ? WHERE id = ? AND last_ts = 0`, nowMillis(), chatID)
	t.sink.ChatsChanged(chatID)
	slog.Info("telegram chat opened from search", "kind", peerKind(key))
	return chatID, nil
}
