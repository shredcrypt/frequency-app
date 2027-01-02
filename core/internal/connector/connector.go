// Package connector defines the contract every network (iMessage, Gmail, WhatsApp, …) implements.
package connector

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"frequency/core/internal/mailfmt"
	"frequency/core/internal/store"
)

// Outgoing is one message the user sent from Frequency.
type Outgoing struct {
	MessageID    int64    `json:"message_id"`
	ChatRemoteID string   `json:"chat_remote_id"`
	Text         string   `json:"text"`
	ReplyTo      string   `json:"reply_to,omitempty"`
	Files        []string `json:"files,omitempty"`
	ChatID       int64    `json:"chat_id,omitempty"`
	Mail         *Mail    `json:"mail,omitempty"` // set for email

	// Media describes Files, one for one (size in pixels, length, small preview).
	Media []Media `json:"-"`
	// TS is when the person sent it (Unix ms), the same on every try. Networks that let the sender
	// name a message build the name from it, so a second try can never arrive as a second message.
	TS int64 `json:"-"`
	// OnProgress hears how much of the files is uploaded. Use Progress, which allows nil.
	OnProgress func(sent, total int64) `json:"-"`
	// BeforeSend is asked right before the message itself goes out. Use GoingOut, which allows nil.
	BeforeSend func() error `json:"-"`
}

// Media is what the app knows about one file being sent.
type Media struct {
	Path       string `json:"path"`
	Mime       string `json:"mime"`
	Width      int    `json:"width"`
	Height     int    `json:"height"`
	DurationMS int64  `json:"duration_ms"`
	Thumb      string `json:"thumb"` // small JPEG on disk, "" = none
}

// ErrStopped: the person pressed Stop while the file was still uploading. Nothing was sent.
var ErrStopped = errors.New("stopped before it was sent")

// Progress reports uploaded bytes.
func (o Outgoing) Progress(sent, total int64) {
	if o.OnProgress != nil {
		o.OnProgress(sent, total)
	}
}

// GoingOut must be called after the uploads and right before the message is sent. After it returns
// nil the message can't be stopped any more; an error means it was stopped and must not be sent.
func (o Outgoing) GoingOut() error {
	if o.BeforeSend != nil {
		return o.BeforeSend()
	}
	return nil
}

// FileMedia returns what is known about Files[i].
func (o Outgoing) FileMedia(i int) Media {
	if i < len(o.Media) {
		return o.Media[i]
	}
	return Media{Path: o.Files[i], Mime: mailfmt.MimeFor(o.Files[i])}
}

// Mail is an outgoing email (new, reply, reply-all or forward).
type Mail struct {
	From      string   `json:"from"` // address; empty = account default
	To        []string `json:"to"`
	Cc        []string `json:"cc,omitempty"`
	Bcc       []string `json:"bcc,omitempty"`
	Subject   string   `json:"subject"`
	Text      string   `json:"text"`
	HTML      string   `json:"html,omitempty"`
	InReplyTo string   `json:"in_reply_to,omitempty"` // local message id being replied to/forwarded
	Forward   bool     `json:"forward,omitempty"`
}

// FlagSyncer is implemented by networks where archive/unread live on the server (mail).
type FlagSyncer interface {
	SetArchived(ctx context.Context, chatRemoteID string, archived bool) error
	SetUnread(ctx context.Context, chatRemoteID string, unread bool) error
}

// ManyReader is implemented by networks that can mark many chats read in one go (mail).
type ManyReader interface {
	MarkManyRead(ctx context.Context, chatRemoteIDs []string) error
}

// BodyFetcher downloads a message's full content on demand (mail bodies are fetched when opened).
type BodyFetcher interface {
	FetchBody(ctx context.Context, messageID int64) (store.MailBody, error)
}

// AttachmentFetcher downloads one attachment to a local file and returns its path.
type AttachmentFetcher interface {
	FetchAttachment(ctx context.Context, messageID int64, ref, name string) (string, error)
}

// AvatarFetcher returns a local path to a small profile picture for a chat ("" = none).
type AvatarFetcher interface {
	Avatar(ctx context.Context, chatRemoteID, kind string) (string, error)
}

// Refresher is poked when a push notification says an account has news (Gmail Pub/Sub).
type Refresher interface {
	Refresh()
}

type Connector interface {
	Network() string
	Start(ctx context.Context) error
	Stop()
	Send(ctx context.Context, out Outgoing) (remoteID string, err error)
	MarkRead(ctx context.Context, chatRemoteID string) error
}

// Sink is how connectors hand incoming data to the engine (which writes the store and pings the UI).
type Sink interface {
	Store() *store.Store
	// ChatsChanged tells the UI to refresh chat rows (and the open timeline if it is one of them).
	ChatsChanged(chatIDs ...int64)
	// Notify asks the UI to show a native notification for a new incoming message.
	Notify(accountID, chatID, messageID int64)
	AccountState(accountID int64, state, detail string)
	// DataDir is the core's private directory (attachment cache lives under it).
	DataDir() string
	// UICall asks the Frequency app to do something only it may do (e.g. drive Messages).
	UICall(method string, params, out any) error
}

// RateLimitedError is returned by Send when the platform pushed back.
// The engine pauses the account for 2× RetryAfter and requeues the message.
type RateLimitedError struct {
	RetryAfter time.Duration
	Reason     string
}

func (e *RateLimitedError) Error() string {
	return fmt.Sprintf("rate limited by server (%s), retry after %s", e.Reason, e.RetryAfter)
}

func AsRateLimited(err error) (*RateLimitedError, bool) {
	var rl *RateLimitedError
	ok := errors.As(err, &rl)
	return rl, ok
}

// PlainError is a failure that trying again won't fix. Plain is shown to the person as it is:
// plain words, what happened and what to do. The engine does not retry it.
type PlainError struct {
	Plain string
	Err   error
}

func (e *PlainError) Error() string { return e.Plain }
func (e *PlainError) Unwrap() error { return e.Err }

func AsPlain(err error) (*PlainError, bool) {
	var p *PlainError
	ok := errors.As(err, &p)
	return p, ok
}

// Brief is the one line of an error worth showing: libraries (gotd) put a stack trace into
// Error(), so the message is its last non-empty line.
func Brief(err error) string {
	if err == nil {
		return ""
	}
	if p, ok := AsPlain(err); ok {
		return p.Plain
	}
	s := err.Error()
	last := s
	for _, line := range strings.Split(s, "\n") {
		line = strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(line), "- "))
		if line != "" {
			last = line
		}
	}
	if len(last) > 300 {
		last = last[:300]
	}
	return last
}
