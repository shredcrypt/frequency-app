package engine

import (
	"context"
	"fmt"
	"log/slog"
	"strings"
	"time"

	"frequency/core/internal/connector"
	"frequency/core/internal/store"
)

// Time between two chats when many are marked read at once, so a service never sees a burst.
var markReadGap = 400 * time.Millisecond

// mayTellRead: may the service hear that you read this chat? Mail read state isn't a receipt, nobody sees it.
func (e *Engine) mayTellRead(ctx context.Context, c store.Chat) bool {
	if c.Kind == "mail_thread" {
		return true
	}
	if v, _, _ := e.store.Setting(ctx, "privacy.send_read_receipts"); v == "false" {
		return false
	}
	priv, _, _ := e.store.Setting(ctx, fmt.Sprintf("noreceipts:%d", c.ID))
	return priv != "1"
}

// markAllRead clears the chats here at once, then tells each service in the background.
func (e *Engine) markAllRead(ctx context.Context, ids []int64, private bool) (int, error) {
	chats, err := e.store.MarkChatsRead(ctx, ids)
	if err != nil || len(chats) == 0 {
		return 0, err
	}
	changed := make([]int64, 0, len(chats))
	tell := map[int64][]store.Chat{}
	for _, c := range chats {
		changed = append(changed, c.ID)
		if (!private || c.Kind == "mail_thread") && !strings.HasPrefix(c.RemoteID, "new:") && e.mayTellRead(ctx, c) {
			tell[c.AccountID] = append(tell[c.AccountID], c)
		}
	}
	e.ChatsChangedNow(changed...)
	slog.Info("marked everything read", "chats", len(chats), "accounts_to_tell", len(tell), "private", private)
	for acct, list := range tell {
		go e.tellAllRead(acct, list)
	}
	return len(chats), nil
}

func (e *Engine) tellAllRead(accountID int64, chats []store.Chat) {
	ctx := context.Background()
	c := e.connector(accountID)
	if c == nil {
		slog.Warn("marked read here only: the account isn't running", "account", accountID, "chats", len(chats))
		return
	}
	// A rate limit is waited out once; anything else is the caller's to count.
	try := func(f func(context.Context) error) error {
		once := func() error {
			tctx, cancel := context.WithTimeout(ctx, time.Minute)
			defer cancel()
			return f(tctx)
		}
		err := once()
		if rl, ok := connector.AsRateLimited(err); ok {
			time.Sleep(min(rl.RetryAfter, 2*time.Minute))
			err = once()
		}
		return err
	}
	if many, ok := c.(connector.ManyReader); ok {
		remote := make([]string, len(chats))
		for i, ch := range chats {
			remote[i] = ch.RemoteID
		}
		err := try(func(ctx context.Context) error { return many.MarkManyRead(ctx, remote) })
		if err == nil {
			slog.Info("told the service everything is read", "network", c.Network(), "account", accountID, "chats", len(chats))
			return
		}
		slog.Warn("couldn't mark all read in one go, trying one by one", "network", c.Network(), "account", accountID, "err", err)
	}
	told, newer, failed, inARow := 0, 0, 0, 0
	var last error
	for i, ch := range chats {
		if i > 0 {
			time.Sleep(markReadGap)
		}
		// Something new came in since: you haven't seen that, so nobody is told you have.
		var unread int
		if err := e.store.DB.QueryRowContext(ctx, `SELECT unread FROM chats WHERE id = ?`, ch.ID).Scan(&unread); err != nil || unread > 0 {
			newer++
			continue
		}
		if err := try(func(ctx context.Context) error { return c.MarkRead(ctx, ch.RemoteID) }); err != nil {
			last = err
			failed++
			if inARow++; inARow == 3 { // it isn't working at all: don't keep knocking
				failed += len(chats) - i - 1
				break
			}
			continue
		}
		inARow = 0
		told++
	}
	slog.Info("told the service chats are read", "network", c.Network(), "account", accountID, "told", told, "newer_message", newer, "failed", failed)
	if failed > 0 {
		slog.Warn("some chats weren't marked read on the service", "network", c.Network(), "account", accountID, "failed", failed, "err", last)
		e.notice(fmt.Sprintf("Marked as read in Frequency, but %d of %d chats couldn't be marked read on %s itself. They may still show as unread on your phone.",
			failed, len(chats), networkName(c.Network())))
	}
}
