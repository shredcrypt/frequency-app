package telegram

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"testing"
	"time"

	"github.com/gotd/td/bin"
	"github.com/gotd/td/tg"
	"github.com/gotd/td/tgerr"

	"frequency/core/internal/connector"
	"frequency/core/internal/store"
)

// fakeAPI stands in for Telegram: each request type gets a scripted reply.
type fakeAPI struct {
	handle func(in bin.Encoder) (bin.Encoder, error)
	calls  []string
}

func (f *fakeAPI) Invoke(_ context.Context, in bin.Encoder, out bin.Decoder) error {
	f.calls = append(f.calls, fmt.Sprintf("%T", in))
	resp, err := f.handle(in)
	if err != nil {
		return err
	}
	var b bin.Buffer
	if err := resp.Encode(&b); err != nil {
		return err
	}
	return out.Decode(&b)
}

func (f *fakeAPI) count(typ string) int {
	n := 0
	for _, c := range f.calls {
		if c == typ {
			n++
		}
	}
	return n
}

type fakeSink struct{ st *store.Store }

func (s fakeSink) Store() *store.Store               { return s.st }
func (s fakeSink) ChatsChanged(...int64)             {}
func (s fakeSink) Notify(int64, int64, int64)        {}
func (s fakeSink) AccountState(int64, string, string) {}
func (s fakeSink) DataDir() string                   { return "" }
func (s fakeSink) UICall(string, any, any) error     { return nil }

func newConn(t *testing.T, api *fakeAPI) (*Connector, *store.Store) {
	t.Helper()
	st, err := store.New(filepath.Join(t.TempDir(), "f.db"), bytes.Repeat([]byte{1}, 32))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	hub := NewHub(st, st.DB)
	hub.init()
	id, err := st.UpsertAccount(context.Background(), "telegram", "1", "TG")
	if err != nil {
		t.Fatal(err)
	}
	acct, _ := st.Account(context.Background(), id)
	c := &Connector{acct: acct, sink: fakeSink{st}, hub: hub, uid: 1, peers: map[string]int64{}}
	if api != nil {
		c.api = tg.NewClient(api)
	}
	return c, st
}

func savedKey(t *testing.T, c *Connector, peer string) (int64, bool) {
	t.Helper()
	var h int64
	err := c.hub.stateDB.QueryRow(`SELECT access_hash FROM tg_peers WHERE owner = ? AND peer = ?`, c.uid, peer).Scan(&h)
	return h, err == nil
}

func users(us ...*tg.User) tg.Entities {
	e := tg.Entities{Users: map[int64]*tg.User{}, Chats: map[int64]*tg.Chat{}, Channels: map[int64]*tg.Channel{}}
	for _, u := range us {
		e.Users[u.ID] = u
	}
	return e
}

// The bug behind "my Telegram message didn't go through": a cut-down ("min") copy of a person,
// seen in a shared group, replaced the key that messages to them need.
func TestRememberNeverKeepsMinKeys(t *testing.T) {
	c, _ := newConn(t, nil)
	ctx := context.Background()
	c.remember(ctx, users(&tg.User{ID: 5, AccessHash: 999}))
	c.remember(ctx, users(&tg.User{ID: 5, AccessHash: 111, Min: true}))
	if h, _ := savedKey(t, c, "u5"); h != 999 {
		t.Fatalf("a min user replaced the real key: %d", h)
	}
	c.remember(ctx, users(&tg.User{ID: 5, AccessHash: 0}))
	if h, _ := savedKey(t, c, "u5"); h != 999 {
		t.Fatalf("an empty key replaced the real key: %d", h)
	}
	c.remember(ctx, users(&tg.User{ID: 6, AccessHash: 222, Min: true}))
	if _, ok := savedKey(t, c, "u6"); ok {
		t.Fatal("a min-only user was saved")
	}
	e := users()
	e.Channels[7] = &tg.Channel{Photo: &tg.ChatPhotoEmpty{}, ID: 7, AccessHash: 70}
	c.remember(ctx, e)
	e.Channels[7] = &tg.Channel{Photo: &tg.ChatPhotoEmpty{}, ID: 7, AccessHash: 71, Min: true}
	c.remember(ctx, e)
	if h, _ := savedKey(t, c, "ch7"); h != 70 {
		t.Fatalf("a min channel replaced the real key: %d", h)
	}
	// A new connector starts with an empty memory: the first sighting must not rewrite the row either.
	c2 := &Connector{acct: c.acct, sink: c.sink, hub: c.hub, uid: 1, peers: map[string]int64{}}
	c2.remember(ctx, users(&tg.User{ID: 5, AccessHash: 111, Min: true}))
	if h, _ := savedKey(t, c, "u5"); h != 999 {
		t.Fatalf("after a restart a min user replaced the real key: %d", h)
	}
	// A real new key (Telegram does change them) still wins.
	c2.remember(ctx, users(&tg.User{ID: 5, AccessHash: 1000}))
	if h, _ := savedKey(t, c, "u5"); h != 1000 {
		t.Fatalf("a new full key was not saved: %d", h)
	}
}

func invalid() error { return tgerr.New(400, "PEER_ID_INVALID") }

func sendTo(in bin.Encoder) (tg.InputPeerClass, bool) {
	if r, ok := in.(*tg.MessagesSendMessageRequest); ok {
		return r.Peer, true
	}
	return nil, false
}

// A stale saved key: the send is refused once, the key is looked up in the chat list, and the
// same send goes through. One message, one lookup.
func TestSendRepairsStaleKeyFromChatList(t *testing.T) {
	api := &fakeAPI{}
	c, _ := newConn(t, api)
	ctx := context.Background()
	c.remember(ctx, users(&tg.User{ID: 5, AccessHash: 111})) // saved, but wrong
	api.handle = func(in bin.Encoder) (bin.Encoder, error) {
		if peer, ok := sendTo(in); ok {
			if u, ok := peer.(*tg.InputPeerUser); ok && u.UserID == 5 && u.AccessHash == 999 {
				return &tg.UpdateShortSentMessage{ID: 77}, nil
			}
			return nil, invalid()
		}
		if _, ok := in.(*tg.MessagesGetDialogsRequest); ok {
			return &tg.MessagesDialogs{Users: []tg.UserClass{&tg.User{ID: 5, AccessHash: 999}}}, nil
		}
		return nil, fmt.Errorf("unexpected %T", in)
	}
	id, err := c.Send(ctx, connector.Outgoing{ChatRemoteID: "u5", Text: "hi"})
	if err != nil || id != "77" {
		t.Fatalf("send after repair: id=%q err=%v", id, err)
	}
	if h, _ := savedKey(t, c, "u5"); h != 999 {
		t.Fatalf("repaired key not saved: %d", h)
	}
	if n := api.count("*tg.MessagesSendMessageRequest"); n != 2 {
		t.Fatalf("expected the send to be tried exactly twice, got %d", n)
	}
	if n := api.count("*tg.MessagesGetDialogsRequest"); n != 1 {
		t.Fatalf("expected one chat-list lookup, got %d", n)
	}
	// The next message uses the repaired key straight away.
	if _, err := c.Send(ctx, connector.Outgoing{ChatRemoteID: "u5", Text: "again"}); err != nil {
		t.Fatal(err)
	}
	if n := api.count("*tg.MessagesGetDialogsRequest"); n != 1 {
		t.Fatalf("a good key was looked up again (%d lookups)", n)
	}
}

// The person isn't in the first pages of the chat list: a message saved from that chat gives the key.
func TestSendRepairsStaleKeyFromSavedMessage(t *testing.T) {
	api := &fakeAPI{}
	c, st := newConn(t, api)
	ctx := context.Background()
	c.remember(ctx, users(&tg.User{ID: 5, AccessHash: 111}))
	chat, _ := st.UpsertChat(ctx, c.acct.ID, store.ChatInfo{RemoteID: "u5", Kind: "dm", Title: "Five"})
	if _, _, err := st.InsertMessage(ctx, store.Message{ChatID: chat, RemoteID: "41", TS: 1, Kind: "text", Body: "old"}); err != nil {
		t.Fatal(err)
	}
	api.handle = func(in bin.Encoder) (bin.Encoder, error) {
		if peer, ok := sendTo(in); ok {
			if u, ok := peer.(*tg.InputPeerUser); ok && u.AccessHash == 999 {
				return &tg.UpdateShortSentMessage{ID: 78}, nil
			}
			return nil, invalid()
		}
		switch r := in.(type) {
		case *tg.MessagesGetDialogsRequest:
			return &tg.MessagesDialogs{}, nil
		case *tg.MessagesGetMessagesRequest:
			if len(r.ID) != 1 {
				return nil, fmt.Errorf("asked for %d messages", len(r.ID))
			}
			return &tg.MessagesMessages{Users: []tg.UserClass{&tg.User{ID: 5, AccessHash: 999}}}, nil
		}
		return nil, fmt.Errorf("unexpected %T", in)
	}
	id, err := c.Send(ctx, connector.Outgoing{ChatRemoteID: "u5", Text: "hi"})
	if err != nil || id != "78" {
		t.Fatalf("send after repair: id=%q err=%v", id, err)
	}
}

// Nothing gives the key: the failure is permanent (no 5 silent retries) and says what to do.
func TestSendUnrepairableIsPlainAndPermanent(t *testing.T) {
	api := &fakeAPI{}
	c, _ := newConn(t, api)
	ctx := context.Background()
	c.remember(ctx, users(&tg.User{ID: 5, AccessHash: 111}))
	api.handle = func(in bin.Encoder) (bin.Encoder, error) {
		if _, ok := sendTo(in); ok {
			return nil, invalid()
		}
		if _, ok := in.(*tg.MessagesGetDialogsRequest); ok {
			return &tg.MessagesDialogs{}, nil
		}
		if _, ok := in.(*tg.ContactsGetContactsRequest); ok {
			return &tg.ContactsContacts{}, nil
		}
		return nil, fmt.Errorf("unexpected %T", in)
	}
	_, err := c.Send(ctx, connector.Outgoing{ChatRemoteID: "u5", Text: "hi"})
	p, ok := connector.AsPlain(err)
	if !ok {
		t.Fatalf("expected a plain permanent error, got %v", err)
	}
	if bytes.Contains([]byte(p.Plain), []byte("PEER_ID")) || !bytes.Contains([]byte(p.Plain), []byte("Retry")) {
		t.Fatalf("not plain words with a next step: %q", p.Plain)
	}
	if n := api.count("*tg.MessagesSendMessageRequest"); n != 1 {
		t.Fatalf("the send was repeated without a new key (%d times)", n)
	}
}

// A chat Frequency has no key for at all is looked up before the first try.
func TestSendUnknownChatLooksItUp(t *testing.T) {
	api := &fakeAPI{}
	c, _ := newConn(t, api)
	api.handle = func(in bin.Encoder) (bin.Encoder, error) {
		if peer, ok := sendTo(in); ok {
			if ch, ok := peer.(*tg.InputPeerChannel); ok && ch.AccessHash == 70 {
				return &tg.UpdateShortSentMessage{ID: 5}, nil
			}
			return nil, invalid()
		}
		if _, ok := in.(*tg.MessagesGetDialogsRequest); ok {
			return &tg.MessagesDialogs{Chats: []tg.ChatClass{&tg.Channel{Photo: &tg.ChatPhotoEmpty{}, ID: 7, AccessHash: 70, Title: "News"}}}, nil
		}
		return nil, fmt.Errorf("unexpected %T", in)
	}
	if id, err := c.Send(context.Background(), connector.Outgoing{ChatRemoteID: "ch7", Text: "hi"}); err != nil || id != "5" {
		t.Fatalf("id=%q err=%v", id, err)
	}
}

// A small group that was upgraded to a supergroup: the message follows it, and the chat keeps its row.
func TestSendFollowsUpgradedGroup(t *testing.T) {
	api := &fakeAPI{}
	c, st := newConn(t, api)
	ctx := context.Background()
	chat, _ := st.UpsertChat(ctx, c.acct.ID, store.ChatInfo{RemoteID: "c6", Kind: "group", Title: "Team"})
	api.handle = func(in bin.Encoder) (bin.Encoder, error) {
		if peer, ok := sendTo(in); ok {
			if ch, ok := peer.(*tg.InputPeerChannel); ok && ch.ChannelID == 7 && ch.AccessHash == 70 {
				return &tg.UpdateShortSentMessage{ID: 9}, nil
			}
			return nil, invalid()
		}
		if _, ok := in.(*tg.MessagesGetChatsRequest); ok {
			g := &tg.Chat{Photo: &tg.ChatPhotoEmpty{}, ID: 6, Title: "Team", Deactivated: true}
			g.SetMigratedTo(&tg.InputChannel{ChannelID: 7, AccessHash: 70})
			return &tg.MessagesChats{Chats: []tg.ChatClass{g}}, nil
		}
		return nil, fmt.Errorf("unexpected %T", in)
	}
	if id, err := c.Send(ctx, connector.Outgoing{ChatRemoteID: "c6", Text: "hi"}); err != nil || id != "9" {
		t.Fatalf("id=%q err=%v", id, err)
	}
	got, _ := st.Chat(ctx, chat)
	if got.RemoteID != "ch7" {
		t.Fatalf("chat row not moved to the upgraded group: %q", got.RemoteID)
	}
}

func TestGroupYouLeftSaysSo(t *testing.T) {
	api := &fakeAPI{}
	c, _ := newConn(t, api)
	api.handle = func(in bin.Encoder) (bin.Encoder, error) {
		if _, ok := sendTo(in); ok {
			return nil, invalid()
		}
		if _, ok := in.(*tg.MessagesGetChatsRequest); ok {
			return &tg.MessagesChats{Chats: []tg.ChatClass{&tg.Chat{Photo: &tg.ChatPhotoEmpty{}, ID: 6, Left: true}}}, nil
		}
		return nil, fmt.Errorf("unexpected %T", in)
	}
	_, err := c.Send(context.Background(), connector.Outgoing{ChatRemoteID: "c6", Text: "hi"})
	if p, ok := connector.AsPlain(err); !ok || !bytes.Contains([]byte(p.Plain), []byte("no longer in this Telegram group")) {
		t.Fatalf("got %v", err)
	}
}

func TestPlainErr(t *testing.T) {
	if plainErr(nil) != nil {
		t.Fatal("nil")
	}
	if rl, ok := connector.AsRateLimited(plainErr(tgerr.New(420, "FLOOD_WAIT_30"))); !ok || rl.RetryAfter != 30*time.Second {
		t.Fatalf("flood wait not kept as a rate limit: %v", rl)
	}
	p, ok := connector.AsPlain(plainErr(tgerr.New(400, "USER_IS_BLOCKED")))
	if !ok || !bytes.Contains([]byte(p.Plain), []byte("blocked")) {
		t.Fatalf("blocked: %v", p)
	}
	if p, ok := connector.AsPlain(plainErr(tgerr.New(400, "SOMETHING_NEW"))); !ok || !bytes.Contains([]byte(p.Plain), []byte("SOMETHING_NEW")) {
		t.Fatalf("unknown refusal must be permanent and name its code: %v", p)
	}
	// Telegram's own trouble and network errors are retried, in one short line.
	err := plainErr(tgerr.New(500, "INTERNAL"))
	if _, ok := connector.AsPlain(err); ok {
		t.Fatal("a 500 must be retried")
	}
	err = plainErr(errors.New("send text:\n    github.com/x/y.Z\n        file.go:1\n  - connection reset by peer"))
	if err.Error() != "connection reset by peer" {
		t.Fatalf("stack trace kept: %q", err.Error())
	}
}

func TestUsernameIn(t *testing.T) {
	for in, want := range map[string]string{
		"@BotFather":                      "BotFather",
		" @botfather ":                    "botfather",
		"t.me/botfather":                  "botfather",
		"https://t.me/BotFather?start=x":  "BotFather",
		"http://telegram.me/some_bot/123": "some_bot",
		"botfather":                       "", // a plain word is a name search, not a username
		"@ab":                             "", // too short
		"@1abc":                           "", // must start with a letter
		"@has space":                      "",
		"https://example.com/botfather":   "",
		"":                                "",
	} {
		if got := UsernameIn(in); got != want {
			t.Errorf("UsernameIn(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestSearchAndOpenChat(t *testing.T) {
	api := &fakeAPI{}
	c, st := newConn(t, api)
	ctx := context.Background()
	bot := &tg.User{ID: 93372553, AccessHash: 42, FirstName: "BotFather", Username: "BotFather", Bot: true}
	api.handle = func(in bin.Encoder) (bin.Encoder, error) {
		switch r := in.(type) {
		case *tg.ContactsSearchRequest:
			if r.Q != "botfather" {
				return nil, fmt.Errorf("query sent as %q", r.Q)
			}
			return &tg.ContactsFound{
				MyResults: []tg.PeerClass{&tg.PeerUser{UserID: 8}},
				Results:   []tg.PeerClass{&tg.PeerUser{UserID: 9}, &tg.PeerChannel{ChannelID: 7}, &tg.PeerChannel{ChannelID: 4}, &tg.PeerUser{UserID: 10}},
				Users: []tg.UserClass{
					&tg.User{ID: 8, AccessHash: 80, FirstName: "Bot", LastName: "Father Fan"},
					&tg.User{ID: 9, AccessHash: 90, FirstName: "Hidden", Min: true}, // can't be opened: left out
					&tg.User{ID: 10, AccessHash: 0, FirstName: "NoKey"},              // left out
				},
				Chats: []tg.ChatClass{
					&tg.Channel{Photo: &tg.ChatPhotoEmpty{}, ID: 7, AccessHash: 70, Title: "BotFather News", Username: "botnews", Broadcast: true},
					&tg.Channel{Photo: &tg.ChatPhotoEmpty{}, ID: 4, AccessHash: 40, Title: "Bot makers", Megagroup: true},
				},
			}, nil
		case *tg.ContactsResolveUsernameRequest:
			if r.Username != "botfather" {
				return nil, fmt.Errorf("username sent as %q", r.Username)
			}
			return &tg.ContactsResolvedPeer{Peer: &tg.PeerUser{UserID: bot.ID}, Users: []tg.UserClass{bot}}, nil
		case *tg.MessagesGetHistoryRequest:
			return &tg.MessagesMessages{}, nil
		}
		return nil, fmt.Errorf("unexpected %T", in)
	}
	found, err := c.Search(ctx, "@botfather")
	if err != nil {
		t.Fatal(err)
	}
	if len(found) != 4 {
		t.Fatalf("expected 4 usable results, got %+v", found)
	}
	if found[0].Username != "BotFather" || found[0].Kind != "bot" {
		t.Fatalf("the exact @username must come first: %+v", found[0])
	}
	kinds := map[string]string{}
	for _, f := range found {
		kinds[f.Key] = f.Kind
	}
	if kinds["u8"] != "person" || kinds["ch7"] != "channel" || kinds["ch4"] != "group" {
		t.Fatalf("kinds: %v", kinds)
	}
	if h, _ := savedKey(t, c, "u93372553"); h != 42 {
		t.Fatalf("the result's key was not saved: %d", h)
	}
	// Opening: a chat row that shows in the chat list even with no messages yet.
	chatID, err := c.OpenChat(ctx, found[0].Key)
	if err != nil || chatID == 0 {
		t.Fatalf("open: id=%d err=%v", chatID, err)
	}
	var title string
	var lastTS int64
	if err := st.DB.QueryRow(`SELECT title, last_ts FROM chats WHERE id = ?`, chatID).Scan(&title, &lastTS); err != nil {
		t.Fatal(err)
	}
	if title != "BotFather" || lastTS == 0 {
		t.Fatalf("chat row: title=%q last_ts=%d", title, lastTS)
	}
	if _, err := c.OpenChat(ctx, "u123"); err == nil {
		t.Fatal("opened a chat that was never a search result")
	}
	// A second search marks the chat as already here.
	found, _ = c.Search(ctx, "@botfather")
	if found[0].ChatID != chatID {
		t.Fatalf("known chat not recognised: %+v", found[0])
	}
}

func TestSearchPlainWordDoesOneRequest(t *testing.T) {
	api := &fakeAPI{}
	c, _ := newConn(t, api)
	api.handle = func(in bin.Encoder) (bin.Encoder, error) {
		if _, ok := in.(*tg.ContactsSearchRequest); ok {
			return &tg.ContactsFound{}, nil
		}
		return nil, fmt.Errorf("unexpected %T", in)
	}
	found, err := c.Search(context.Background(), "botfather")
	if err != nil || len(found) != 0 {
		t.Fatalf("found=%v err=%v", found, err)
	}
	if len(api.calls) != 1 {
		t.Fatalf("a plain word must cost one request, made %v", api.calls)
	}
	api.handle = func(in bin.Encoder) (bin.Encoder, error) { return nil, tgerr.New(400, "QUERY_TOO_SHORT") }
	if _, err := c.Search(context.Background(), "b"); err == nil || bytes.Contains([]byte(err.Error()), []byte("QUERY")) {
		t.Fatalf("too-short search must say so in plain words: %v", err)
	}
	api.handle = func(in bin.Encoder) (bin.Encoder, error) { return nil, tgerr.New(420, "FLOOD_WAIT_12") }
	if _, err := c.Search(context.Background(), "bob"); err == nil || !bytes.Contains([]byte(err.Error()), []byte("wait 13 seconds")) {
		t.Fatalf("flood wait: %v", err)
	}
}

// A person in neither the chat list nor a saved message, but in your contacts.
func TestSendRepairsStaleKeyFromContacts(t *testing.T) {
	api := &fakeAPI{}
	c, _ := newConn(t, api)
	ctx := context.Background()
	c.remember(ctx, users(&tg.User{ID: 5, AccessHash: 111}))
	api.handle = func(in bin.Encoder) (bin.Encoder, error) {
		if peer, ok := sendTo(in); ok {
			if u, ok := peer.(*tg.InputPeerUser); ok && u.AccessHash == 999 {
				return &tg.UpdateShortSentMessage{ID: 80}, nil
			}
			return nil, invalid()
		}
		switch in.(type) {
		case *tg.MessagesGetDialogsRequest:
			return &tg.MessagesDialogs{}, nil
		case *tg.ContactsGetContactsRequest:
			return &tg.ContactsContacts{Users: []tg.UserClass{&tg.User{ID: 5, AccessHash: 999}}}, nil
		}
		return nil, fmt.Errorf("unexpected %T", in)
	}
	if id, err := c.Send(ctx, connector.Outgoing{ChatRemoteID: "u5", Text: "hi"}); err != nil || id != "80" {
		t.Fatalf("id=%q err=%v", id, err)
	}
	if n := api.count("*tg.ContactsGetContactsRequest"); n != 1 {
		t.Fatalf("contacts asked %d times", n)
	}
}
