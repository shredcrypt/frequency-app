package fanvue

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/url"
	"strings"
	"unicode/utf8"

	"frequency/core/internal/connector"
	"frequency/core/internal/store"
)

// Everything here is from Fanvue's official API description (openapi-v1.json, /v1 paths) and uses
// only what the sign-in already allows (read:chat, write:chat, read:fan).
//
// Not here on purpose: reactions. The official API has no way to react to a message and messages
// carry no reactions, so Frequency does not offer them for Fanvue.

// plain turns a Fanvue failure into words for the person. doing = "unsend this message" etc.
// Rate limits stay rate limits; everything else says what failed and, when Fanvue gave one, its reason.
func plain(err error, doing string) error {
	if err == nil {
		return nil
	}
	if _, ok := connector.AsRateLimited(err); ok {
		return errors.New("Fanvue asked Frequency to slow down. Wait a minute, then try again.")
	}
	var ae *apiError
	if !errors.As(err, &ae) {
		return fmt.Errorf("Couldn't %s: Fanvue didn't answer (%s). Check the internet and try again.", doing, connector.Brief(err))
	}
	switch ae.Status {
	case 401:
		return fmt.Errorf("Couldn't %s: Fanvue signed Frequency out. Sign in to Fanvue again in Settings → Accounts.", doing)
	case 403:
		if strings.Contains(ae.Body, "Insufficient scopes") {
			return fmt.Errorf("Couldn't %s: the Fanvue sign-in doesn't include this permission. In Fanvue Developers → your app → permissions, tick the chat and fan permissions, then sign in again.", doing)
		}
		return fmt.Errorf("Couldn't %s: Fanvue doesn't allow it for this fan%s.", doing, reason(ae))
	case 404:
		return fmt.Errorf("Couldn't %s: Fanvue can't find it any more%s.", doing, reason(ae))
	case 410:
		return fmt.Errorf("Couldn't %s: Fanvue has retired the version of its service that Frequency uses. Frequency needs an update.", doing)
	}
	if ae.Status >= 500 {
		return fmt.Errorf("Couldn't %s: Fanvue is having trouble right now (error %d). Try again in a minute.", doing, ae.Status)
	}
	return fmt.Errorf("Couldn't %s%s.", doing, reason(ae))
}

func reason(ae *apiError) string {
	if said := strings.TrimRight(strings.TrimSpace(ae.Said()), "."); said != "" {
		return " (Fanvue says: " + said + ")"
	}
	return ""
}

// Unsend deletes one of your own messages for the fan too. Fanvue refuses for messages the fan
// has paid for and for mass messages.
func (c *Connector) Unsend(ctx context.Context, chatRemoteID, msgRemoteID string) error {
	if c.cl == nil {
		return errors.New("Fanvue isn't signed in. Sign in again in Settings → Accounts.")
	}
	err := c.cl.do(ctx, "DELETE", "/v1/chats/"+url.PathEscape(chatRemoteID)+"/messages/"+url.PathEscape(msgRemoteID), nil, nil)
	if err != nil {
		slog.Warn("fanvue unsend failed", "err", err)
		return plain(err, "unsend this message")
	}
	slog.Info("fanvue message unsent")
	return nil
}

// SetChatUnread marks the chat unread on Fanvue too, so it is still unread on the website and phone.
func (c *Connector) SetChatUnread(ctx context.Context, chatRemoteID string, unread bool) error {
	if c.cl == nil {
		return errors.New("Fanvue isn't signed in. Sign in again in Settings → Accounts.")
	}
	err := c.cl.do(ctx, "PATCH", "/v1/chats/"+url.PathEscape(chatRemoteID), map[string]any{"isRead": !unread}, nil)
	if err != nil {
		slog.Warn("fanvue mark unread failed", "err", err)
		return plain(err, "mark this chat unread on Fanvue")
	}
	return nil
}

// FanInfo is what the fan panel shows about the chat itself.
type FanInfo struct {
	Online     bool   `json:"online"`
	LastSeenAt string `json:"last_seen_at"` // ISO time, "" = unknown or hidden by the fan
	Muted      bool   `json:"muted"`
	Nickname   string `json:"nickname"`
	Handle     string `json:"handle"`
	Notes      string `json:"notes"`
	NotesAt    string `json:"notes_at"`
	NotesError string `json:"notes_error"` // notes couldn't be read (the rest is still shown)
}

// Info reads the chat's state (online, muted, nickname) and your notes about the fan: two requests,
// made only when the fan panel is opened.
func (c *Connector) Info(ctx context.Context, fan string) (FanInfo, error) {
	var info FanInfo
	if c.cl == nil {
		return info, errors.New("Fanvue isn't signed in. Sign in again in Settings → Accounts.")
	}
	var res struct {
		Data []struct {
			IsMuted    bool    `json:"isMuted"`
			Online     bool    `json:"online"`
			LastSeenAt *string `json:"lastSeenAt"`
			User       struct {
				UUID     string  `json:"uuid"`
				Handle   string  `json:"handle"`
				Nickname *string `json:"nickname"`
			} `json:"user"`
		} `json:"data"`
	}
	q := url.Values{"userUuids": {fan}, "size": {"1"}}
	if err := c.cl.do(ctx, "GET", "/v1/chats?"+q.Encode(), nil, &res); err != nil {
		slog.Warn("fanvue chat info failed", "err", err)
		return info, plain(err, "load this fan's details")
	}
	found := false
	for _, d := range res.Data {
		if d.User.UUID != fan {
			continue
		}
		found = true
		info.Muted, info.Online, info.Handle = d.IsMuted, d.Online, d.User.Handle
		if d.LastSeenAt != nil {
			info.LastSeenAt = *d.LastSeenAt
		}
		if d.User.Nickname != nil {
			info.Nickname = *d.User.Nickname
		}
	}
	var notes struct {
		Notes     *string `json:"notes"`
		UpdatedAt *string `json:"updatedAt"`
	}
	if err := c.cl.do(ctx, "GET", "/v1/chats/"+url.PathEscape(fan)+"/notes", nil, &notes); err != nil {
		slog.Warn("fanvue notes failed", "err", err)
		info.NotesError = plain(err, "load your notes").Error()
	} else {
		if notes.Notes != nil {
			info.Notes = *notes.Notes
		}
		if notes.UpdatedAt != nil {
			info.NotesAt = *notes.UpdatedAt
		}
	}
	slog.Info("fanvue fan info", "chat_found", found, "online", info.Online, "muted", info.Muted, "has_notes", info.Notes != "")
	return info, nil
}

// MaxNotes is Fanvue's limit for notes about one fan.
const MaxNotes = 5000

// SetNotes replaces your notes about the fan (the same notes the Fanvue website shows).
func (c *Connector) SetNotes(ctx context.Context, fan, notes string) (string, error) {
	if c.cl == nil {
		return "", errors.New("Fanvue isn't signed in. Sign in again in Settings → Accounts.")
	}
	if n := utf8.RuneCountInString(notes); n > MaxNotes {
		return "", fmt.Errorf("Notes can be %d characters at most on Fanvue; these are %d.", MaxNotes, n)
	}
	var body any = notes
	if strings.TrimSpace(notes) == "" {
		body = nil
	}
	var res struct {
		Notes *string `json:"notes"`
	}
	if err := c.cl.do(ctx, "PUT", "/v1/chats/"+url.PathEscape(fan)+"/notes", map[string]any{"notes": body}, &res); err != nil {
		slog.Warn("fanvue save notes failed", "err", err)
		return "", plain(err, "save your notes")
	}
	saved := ""
	if res.Notes != nil {
		saved = *res.Notes
	}
	slog.Info("fanvue notes saved", "characters", utf8.RuneCountInString(saved))
	return saved, nil
}

// MaxNickname is Fanvue's limit for a fan's nickname.
const MaxNickname = 30

// SetNickname gives the fan a private name only you see; it also becomes the chat's name here.
func (c *Connector) SetNickname(ctx context.Context, fan, name string) error {
	if c.cl == nil {
		return errors.New("Fanvue isn't signed in. Sign in again in Settings → Accounts.")
	}
	name = strings.TrimSpace(name)
	if n := utf8.RuneCountInString(name); n > MaxNickname {
		return fmt.Errorf("A nickname can be %d characters at most on Fanvue; this one is %d.", MaxNickname, n)
	}
	if err := c.cl.do(ctx, "PATCH", "/v1/chats/"+url.PathEscape(fan), map[string]any{"nickname": name}, nil); err != nil {
		slog.Warn("fanvue nickname failed", "err", err)
		return plain(err, "save the nickname")
	}
	if name != "" {
		if id, err := c.sink.Store().UpsertChat(ctx, c.acct.ID, store.ChatInfo{RemoteID: fan, Kind: "dm", Title: name}); err == nil {
			c.sink.ChatsChanged(id)
		}
	} else {
		c.Refresh() // the next check brings the fan's own name back
	}
	slog.Info("fanvue nickname saved", "cleared", name == "")
	return nil
}

// SetMuted turns Fanvue's own notifications for this chat off or on (website and phone).
func (c *Connector) SetMuted(ctx context.Context, fan string, muted bool) error {
	if c.cl == nil {
		return errors.New("Fanvue isn't signed in. Sign in again in Settings → Accounts.")
	}
	if err := c.cl.do(ctx, "PATCH", "/v1/chats/"+url.PathEscape(fan), map[string]any{"isMuted": muted}, nil); err != nil {
		slog.Warn("fanvue mute failed", "err", err)
		what := "mute this chat on Fanvue"
		if !muted {
			what = "unmute this chat on Fanvue"
		}
		return plain(err, what)
	}
	slog.Info("fanvue chat mute changed", "muted", muted)
	return nil
}

// Template is one of the saved replies made on Fanvue ("template messages").
type Template struct {
	UUID       string   `json:"uuid"`
	Name       string   `json:"name"`
	Text       string   `json:"text"`
	PriceCents int      `json:"price_cents"` // 0 = free
	Media      []string `json:"media"`
	Preview    string   `json:"preview"`
	Folder     string   `json:"folder"`
}

// Templates lists your saved replies, 50 at a time. next is "" on the last page.
func (c *Connector) Templates(ctx context.Context, cursor string) ([]Template, string, error) {
	if c.cl == nil {
		return nil, "", errors.New("Fanvue isn't signed in. Sign in again in Settings → Accounts.")
	}
	q := url.Values{"size": {"50"}}
	if cursor != "" {
		q.Set("cursor", cursor)
	}
	var res struct {
		Data []struct {
			UUID             string   `json:"uuid"`
			Name             *string  `json:"name"`
			Text             *string  `json:"text"`
			Price            *float64 `json:"price"`
			MediaUUIDs       []string `json:"mediaUuids"`
			MediaPreviewUUID *string  `json:"mediaPreviewUuid"`
			FolderName       *string  `json:"folderName"`
		} `json:"data"`
		NextCursor *string `json:"nextCursor"`
	}
	if err := c.cl.do(ctx, "GET", "/v1/chats/templates?"+q.Encode(), nil, &res); err != nil {
		slog.Warn("fanvue templates failed", "err", err)
		return nil, "", plain(err, "load your saved replies")
	}
	out := make([]Template, 0, len(res.Data))
	withMedia := 0
	for _, d := range res.Data {
		t := Template{UUID: d.UUID, Media: d.MediaUUIDs}
		if t.Media == nil {
			t.Media = []string{}
		}
		if d.Name != nil {
			t.Name = *d.Name
		}
		if d.Text != nil {
			t.Text = *d.Text
		}
		if d.Price != nil {
			t.PriceCents = cents(*d.Price)
		}
		if d.MediaPreviewUUID != nil {
			t.Preview = *d.MediaPreviewUUID
		}
		if d.FolderName != nil {
			t.Folder = *d.FolderName
		}
		if len(t.Media) > 0 {
			withMedia++
		}
		out = append(out, t)
	}
	next := ""
	if res.NextCursor != nil {
		next = *res.NextCursor
	}
	slog.Info("fanvue templates", "items", len(out), "with_media", withMedia, "more", next != "")
	return out, next, nil
}
