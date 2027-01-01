package engine

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"os"
	"runtime/debug"
	"sort"
	"strings"
	"sync"
	"time"

	"frequency/core/internal/connector"
	"frequency/core/internal/ratelimit"
	"frequency/core/internal/store"
)

// outbox owns every outgoing message from "you pressed Enter" to "the network confirmed it".
// Messages show in the timeline immediately; if the rate limiter says wait, they carry a small clock
// (status "queued", queued_until) and go out when their slot arrives.
type outbox struct {
	e         *Engine
	mu        sync.Mutex
	items     map[int64]*store.OutboxItem // message id -> item
	running   map[int64]*delivery         // handed to a worker
	wake      chan struct{}
	workers   map[lane]chan *store.OutboxItem
	best        map[int64]int64 // message id -> most bytes uploaded in any failed try
	peakItems   int
	peakRunning int
	peakBest    int
	ctx         context.Context
}

// lane: each account sends its messages one after another, and its files one after another, side by
// side. A big video going up never holds back the text you type meanwhile.
type lane struct {
	account int64
	files   bool
}

// delivery is one message being sent right now. Guarded by outbox.mu.
type delivery struct {
	cancel  context.CancelCauseFunc // nil until the worker picks it up
	stopped bool                    // you pressed Stop
	out     bool                    // the message itself is on its way: too late to stop
	done    chan struct{}
}

// parked marks a failed message kept in the outbox table only so Try Again still has everything
// (files, email headers). It is never sent by itself.
const parked = math.MaxInt64

// Time limits. A file upload has no fixed limit, because a big video on slow Wi-Fi is not an error;
// it is given up only when nothing has moved for fileStall.
var (
	textLimit = 60 * time.Second
	fileStall = 4 * time.Minute
)

func newOutbox(e *Engine) *outbox {
	return &outbox{
		e:       e,
		items:   map[int64]*store.OutboxItem{},
		running: map[int64]*delivery{},
		wake:    make(chan struct{}, 1),
		workers: map[lane]chan *store.OutboxItem{},
		best:    map[int64]int64{},
	}
}

func (o *outbox) load(ctx context.Context) error {
	items, err := o.e.store.Outbox(ctx)
	if err != nil {
		return err
	}
	// Messages still marked as sending that nothing will ever send: say so instead of a clock for ever.
	_, _ = o.e.store.DB.ExecContext(ctx, `UPDATE messages SET status = 'failed', error = ? WHERE is_from_me = 1
		AND status IN ('sending', 'queued') AND id NOT IN (SELECT message_id FROM outbox)`,
		"Frequency closed before this was confirmed. Check the chat on your phone before sending it again.")
	o.mu.Lock()
	for i := range items {
		it := items[i]
		if it.NotBefore == parked {
			continue
		}
		o.items[it.MessageID] = &it
	}
	if len(o.items) > o.peakItems {
		o.peakItems = len(o.items)
	}
	o.mu.Unlock()
	o.poke()
	return nil
}

func (o *outbox) poke() {
	select {
	case o.wake <- struct{}{}:
	default:
	}
}

func (o *outbox) put(ctx context.Context, it store.OutboxItem) error {
	if err := o.e.store.PutOutbox(ctx, it); err != nil {
		return err
	}
	o.enqueueLoaded(it)
	return nil
}

// enqueueLoaded registers an outbox item that was already persisted in the same transaction.
// Invariant: all cancel/delete paths (e.g. out.stop) evict o.items[messageID] under o.mu before
// deleting the SQLite row, so an immediate-send it.Msg hint is never delivered after cancellation.
func (o *outbox) enqueueLoaded(it store.OutboxItem) {
	o.mu.Lock()
	o.items[it.MessageID] = &it
	if len(o.items) > o.peakItems {
		o.peakItems = len(o.items)
	}
	o.mu.Unlock()
	o.poke()
}

// compact recreates outbox maps when they have shrunk far below peak so Go releases old bucket arrays.
func (o *outbox) compact() {
	o.mu.Lock()
	defer o.mu.Unlock()
	if n := len(o.items); (n == 0 && o.peakItems >= 32) || (o.peakItems >= 128 && n <= o.peakItems/4) {
		fresh := make(map[int64]*store.OutboxItem, n)
		for k, v := range o.items {
			fresh[k] = v
		}
		o.items = fresh
		o.peakItems = n
	}
	if n := len(o.running); (n == 0 && o.peakRunning >= 32) || (o.peakRunning >= 128 && n <= o.peakRunning/4) {
		fresh := make(map[int64]*delivery, n)
		for k, v := range o.running {
			fresh[k] = v
		}
		o.running = fresh
		o.peakRunning = n
	}
	if n := len(o.best); (n == 0 && o.peakBest >= 32) || (o.peakBest >= 128 && n <= o.peakBest/4) {
		fresh := make(map[int64]int64, n)
		for k, v := range o.best {
			fresh[k] = v
		}
		o.best = fresh
		o.peakBest = n
	}
}

// sendNow is the "Send now" override from right-clicking a queued bubble.
func (o *outbox) sendNow(ctx context.Context, messageID int64) bool {
	o.mu.Lock()
	it, ok := o.items[messageID]
	if ok {
		it.NotBefore = time.Now().UnixMilli()
	}
	o.mu.Unlock()
	if !ok {
		return false
	}
	_ = o.e.store.PutOutbox(ctx, *it)
	o.poke()
	return true
}

// stop takes a message back before it is sent: waiting, or with its file still uploading. An error
// says in plain words why it can't be stopped.
func (o *outbox) stop(ctx context.Context, messageID int64) error {
	o.mu.Lock()
	_, waiting := o.items[messageID]
	d := o.running[messageID]
	switch {
	case !waiting:
		o.mu.Unlock()
		// A failed message is only kept for Try Again: it can always be removed.
		var status string
		_ = o.e.store.DB.QueryRowContext(ctx, `SELECT status FROM messages WHERE id = ?`, messageID).Scan(&status)
		if status != "failed" {
			return errAlreadyOut
		}
		return o.e.store.DeleteOutbox(ctx, messageID)
	case d == nil:
		delete(o.items, messageID)
		o.mu.Unlock()
		return o.e.store.DeleteOutbox(ctx, messageID)
	case d.out:
		o.mu.Unlock()
		return errAlreadyOut
	}
	d.stopped = true
	if d.cancel != nil {
		d.cancel(connector.ErrStopped)
	}
	o.mu.Unlock()
	// From here it can't go out any more (GoingOut refuses). Wait briefly so the upload has let go of the file.
	select {
	case <-d.done:
	case <-time.After(3 * time.Second):
	case <-ctx.Done():
	}
	return nil
}

var errAlreadyOut = errors.New("It had already been sent, so it couldn't be stopped. Right-click it and choose Unsend to take it back.")

func (o *outbox) run(ctx context.Context) {
	o.mu.Lock()
	o.ctx = ctx
	o.mu.Unlock()
	timer := time.NewTimer(time.Hour)
	defer timer.Stop()
	for {
		next := o.dispatchDue()
		wait := time.Hour
		if !next.IsZero() {
			wait = time.Until(next)
		}
		timer.Reset(max(wait, 0))
		select {
		case <-ctx.Done():
			return
		case <-o.wake:
		case <-timer.C:
		}
	}
}

// dispatchDue hands due items to their account worker and returns when the next item becomes due.
func (o *outbox) dispatchDue() time.Time {
	now := time.Now().UnixMilli()
	o.mu.Lock()
	wctx := o.ctx
	if wctx == nil {
		wctx = context.Background()
	}
	var due []*store.OutboxItem
	var next int64
	for id, it := range o.items {
		if o.running[id] != nil {
			continue
		}
		if it.NotBefore <= now {
			due = append(due, it)
		} else if next == 0 || it.NotBefore < next {
			next = it.NotBefore
		}
	}
	sort.Slice(due, func(i, j int) bool {
		if due[i].NotBefore != due[j].NotBefore {
			return due[i].NotBefore < due[j].NotBefore
		}
		return due[i].MessageID < due[j].MessageID
	})
	for _, it := range due {
		l := lane{it.AccountID, hasFiles(it)}
		w := o.workers[l]
		if w == nil {
			w = make(chan *store.OutboxItem, 256)
			o.workers[l] = w
			go o.worker(wctx, w)
		}
		select {
		case w <- it:
			o.running[it.MessageID] = &delivery{done: make(chan struct{})}
			if len(o.running) > o.peakRunning {
				o.peakRunning = len(o.running)
			}
		default: // a full lane must never freeze the app: look again shortly
			if soon := now + 1000; next == 0 || soon < next {
				next = soon
			}
		}
	}
	o.mu.Unlock()
	if next == 0 {
		return time.Time{}
	}
	return time.UnixMilli(next)
}

func (o *outbox) worker(ctx context.Context, ch chan *store.OutboxItem) {
	for {
		select {
		case <-ctx.Done():
			return
		case it, ok := <-ch:
			if !ok {
				return
			}
			o.deliver(it)
		}
	}
}

func hasFiles(it *store.OutboxItem) bool {
	var p struct {
		Files []string `json:"files"`
	}
	return json.Unmarshal([]byte(it.Payload), &p) == nil && len(p.Files) > 0
}

func (o *outbox) deliver(it *store.OutboxItem) {
	e := o.e
	// Bookkeeping never shares the send's time limit: a send that ran out of time must still be
	// able to write down that it failed (otherwise it shows "sending" for ever).
	db := context.Background()
	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)

	o.mu.Lock()
	d := o.running[it.MessageID]
	if d == nil {
		d = &delivery{done: make(chan struct{})}
		o.running[it.MessageID] = d
		if len(o.running) > o.peakRunning {
			o.peakRunning = len(o.running)
		}
	}
	d.cancel = cancel
	stopped := d.stopped
	hintMsg := it.Msg
	it.Msg = nil
	o.mu.Unlock()
	defer close(d.done)

	release := func(keep bool) bool {
		now := time.Now().UnixMilli()
		o.mu.Lock()
		if !keep {
			delete(o.items, it.MessageID)
		}
		delete(o.running, it.MessageID)
		hasDue := false
		for _, item := range o.items {
			if item.AccountID == it.AccountID && item.NotBefore <= now {
				hasDue = true
				break
			}
		}
		o.mu.Unlock()
		return hasDue
	}
	done := func() {
		release(false)
		_ = e.store.DeleteOutbox(db, it.MessageID)
	}
	requeue := func(at int64) {
		o.mu.Lock()
		gone := d.stopped
		it.NotBefore = at
		o.mu.Unlock()
		if gone {
			done()
			return
		}
		_ = e.store.PutOutbox(db, *it)
		release(true)
		o.poke()
	}
	if stopped {
		done()
		return
	}

	var msg store.Message
	var err error
	if hintMsg != nil {
		msg = *hintMsg
	} else {
		msg, err = e.store.Message(db, it.MessageID)
		if err != nil { // message deleted
			done()
			return
		}
	}
	conn := e.connector(it.AccountID)
	if conn == nil {
		// Account not running yet (e.g. still connecting) — try again shortly.
		at := time.Now().Add(10 * time.Second).UnixMilli()
		_ = e.store.SetMessageStatus(db, msg.ID, "queued", "", "waiting for connection", at)
		e.ChatsChanged(msg.ChatID)
		requeue(at)
		return
	}
	chatRemoteID := it.ChatRemoteID
	if chatRemoteID == "" {
		chat, err := e.store.Chat(db, msg.ChatID)
		if err != nil {
			done()
			return
		}
		chatRemoteID = chat.RemoteID
	}
	var out connector.Outgoing
	if it.Payload != "" && it.Payload != "{}" {
		_ = json.Unmarshal([]byte(it.Payload), &out)
	}
	out.MessageID = msg.ID
	out.ChatRemoteID = chatRemoteID
	out.Text = msg.Body
	out.ReplyTo = msg.ReplyTo
	out.TS = msg.TS
	if len(out.Files) > 0 && out.Mail == nil {
		out.Media = e.sentMedia(db, msg.ID, out.Files)
	}
	out.BeforeSend = func() error {
		o.mu.Lock()
		defer o.mu.Unlock()
		if d.stopped {
			return connector.ErrStopped
		}
		d.out = true
		return nil
	}

	if msg.Status != "sending" {
		_ = e.store.SetMessageStatus(db, msg.ID, "sending", "", "", 0)
		e.ChatsChanged(msg.ChatID)
	}
	// The time limit: fixed for text; for files it starts again whenever more of the file has gone up.
	limit := textLimit
	var size int64
	for _, f := range out.Files {
		if st, err := os.Stat(f); err == nil {
			size += st.Size()
		}
	}
	if len(out.Files) > 0 { // networks that can't report progress get time for the size, at a slow 50 KB/s
		limit = fileStall + time.Duration(size/(50<<10))*time.Second
	}
	clock := time.AfterFunc(limit, func() { cancel(context.DeadlineExceeded) })
	defer clock.Stop()
	var pmu sync.Mutex
	var furthest int64
	var told time.Time
	out.OnProgress = func(sent, total int64) {
		pmu.Lock()
		defer pmu.Unlock()
		if sent > furthest {
			furthest = sent
			clock.Reset(fileStall)
		}
		if now := time.Now(); now.Sub(told) >= 200*time.Millisecond || sent >= total {
			told = now
			_ = e.ui.Emit("send_progress", map[string]any{"message_id": msg.ID, "sent": sent, "total": total})
		}
	}

	started := time.Now()
	remoteID, err := sendSafely(ctx, conn, out)
	acctNet := conn.Network()
	o.mu.Lock()
	stopped = d.stopped
	o.mu.Unlock()
	if stopped {
		slog.Info("send stopped by you", "network", acctNet, "message", msg.ID, "files", len(out.Files))
		done()
		return
	}
	pmu.Lock()
	uploaded := furthest
	pmu.Unlock()
	o.mu.Lock()
	if err != nil && uploaded > o.best[msg.ID] {
		o.best[msg.ID] = uploaded
		if len(o.best) > o.peakBest {
			o.peakBest = len(o.best)
		}
		it.Attempts = 0 // more of the file went up than ever before: that is progress, not the same failure again
	} else if err == nil {
		delete(o.best, msg.ID)
	}
	o.mu.Unlock()
	immediate := false
	switch {
	case err == nil:
		if serr := e.store.MarkSentAndDeleteOutbox(db, msg.ID, remoteID); serr != nil {
			slog.Warn("sent, but its network id couldn't be saved", "network", acctNet, "message", msg.ID, "err", serr)
			_ = e.store.SetMessageStatus(db, msg.ID, "sent", "", "", 0)
			_ = e.store.DeleteOutbox(db, it.MessageID)
		}
		immediate = !release(false)
		// Timing: how long the network took, and total from Enter to confirmed.
		slog.Info("sent", "network", acctNet, "message", msg.ID, "files", len(out.Files), "bytes", size,
			"network_ms", time.Since(started).Milliseconds(), "total_ms", time.Now().UnixMilli()-msg.TS)
	case !e.isConnected(it.AccountID) && !isPlain(err) && time.Now().UnixMilli()-msg.TS < 24*3600*1000:
		// The account's connection is down (no internet, VPN switching…): wait for it without using
		// up retries; it goes out the moment the account reconnects (see wakeAccount).
		slog.Info("send waiting for connection", "network", acctNet, "message", msg.ID, "err", err)
		at := time.Now().Add(30 * time.Second).UnixMilli()
		_ = e.store.SetMessageStatus(db, msg.ID, "queued", "", "Waiting for "+networkName(acctNet)+" to reconnect", at)
		requeue(at)
	case isRateLimited(err):
		rl, _ := connector.AsRateLimited(err)
		until := e.limiter.Penalize(it.AccountID, rl.RetryAfter)
		_ = e.store.SetMessageStatus(db, msg.ID, "queued", "", "", until.UnixMilli())
		acct, _ := e.store.Account(db, it.AccountID)
		e.notice(networkName(acct.Network) + " asked Frequency to slow down. Paused sending for " + ratelimit.FormatWait(time.Until(until)) + " to stay safe.")
		requeue(until.UnixMilli())
	default:
		it.Attempts++
		// The reason saved on the message is what the person reads under the bubble: one plain
		// line, never a stack trace.
		reason := connector.Brief(err)
		if isNetworkError(err) || errors.Is(err, context.DeadlineExceeded) {
			reason = "The connection to " + networkName(acctNet) + " was too slow or dropped."
		}
		permanent := isPlain(err)
		slog.Warn("send failed", "network", acctNet, "message", msg.ID, "attempt", it.Attempts, "permanent", permanent,
			"files", len(out.Files), "bytes", size, "uploaded", uploaded, "err", err)
		if permanent || it.Attempts >= 5 {
			// Trying again can't fix a permanent failure: say why now instead of after 5 silent tries.
			_ = e.store.SetMessageStatus(db, msg.ID, "failed", "", reason, 0)
			immediate = !release(false)
			_ = e.store.PutOutbox(db, store.OutboxItem{MessageID: it.MessageID, AccountID: it.AccountID, NotBefore: parked, Payload: it.Payload})
		} else {
			at := time.Now().Add(time.Duration(1<<it.Attempts) * time.Second).UnixMilli()
			_ = e.store.SetMessageStatus(db, msg.ID, "queued", "", reason, at)
			requeue(at)
		}
	}
	if immediate {
		e.ChatsChangedNow(msg.ChatID)
	} else {
		e.ChatsChanged(msg.ChatID)
	}
}

// sendSafely: a bug in one network's code fails that one message, with a reason, instead of taking
// the whole engine (and every other chat) down with it.
func sendSafely(ctx context.Context, conn connector.Connector, out connector.Outgoing) (id string, err error) {
	defer func() {
		if p := recover(); p != nil {
			slog.Error("send crashed", "network", conn.Network(), "message", out.MessageID, "panic", p, "stack", string(debug.Stack()))
			err = &connector.PlainError{Plain: "Something in Frequency broke while sending this. It's in the log.", Err: fmt.Errorf("panic: %v", p)}
		}
	}()
	return conn.Send(ctx, out)
}

func isPlain(err error) bool {
	_, ok := connector.AsPlain(err)
	return ok
}

// networkName is how the person knows the network ("WhatsApp", not "whatsapp").
func networkName(n string) string {
	switch n {
	case "whatsapp":
		return "WhatsApp"
	case "imessage":
		return "Messages"
	case "linkedin":
		return "LinkedIn"
	case "imap":
		return "your mail server"
	case "":
		return "the network"
	}
	return strings.ToUpper(n[:1]) + n[1:]
}

func isRateLimited(err error) bool {
	_, ok := connector.AsRateLimited(err)
	return ok
}

// wakeAccount: an account just (re)connected — send everything it was holding right away.
func (o *outbox) wakeAccount(accountID int64) {
	now := time.Now().UnixMilli()
	o.mu.Lock()
	var cands []int64
	for id, it := range o.items {
		if it.AccountID == accountID && o.running[id] == nil && it.NotBefore > now {
			cands = append(cands, id)
		}
	}
	o.mu.Unlock()
	if len(cands) == 0 {
		return
	}
	var ready []int64
	for _, id := range cands {
		var status, errText string
		if err := o.e.store.DB.QueryRow(`SELECT status, error FROM messages WHERE id = ?`, id).Scan(&status, &errText); err == nil {
			if status == "queued" && errText != "" { // waiting for connection / retry, not a rate-limit slot
				ready = append(ready, id)
			}
		}
	}
	if len(ready) == 0 {
		return
	}
	o.mu.Lock()
	woke := 0
	for _, id := range ready {
		if it, ok := o.items[id]; ok && o.running[id] == nil && it.NotBefore > now {
			it.NotBefore = now
			woke++
		}
	}
	o.mu.Unlock()
	if woke > 0 {
		o.poke()
	}
}

// retry puts a failed message back in the queue, with the files it had.
func (o *outbox) retry(ctx context.Context, messageID int64) error {
	m, err := o.e.store.Message(ctx, messageID)
	if err != nil {
		return err
	}
	chat, err := o.e.store.Chat(ctx, m.ChatID)
	if err != nil {
		return err
	}
	o.mu.Lock()
	_, already := o.items[messageID]
	o.mu.Unlock()
	if already {
		// Pressed twice, or the message says "failed" while it is in fact still waiting here: say it is
		// on its way again, so nothing tells you it failed while it is still being tried.
		if m.Status == "failed" {
			_ = o.e.store.SetMessageStatus(ctx, messageID, "sending", "", "", 0)
			o.e.ChatsChanged(m.ChatID)
			o.poke()
		}
		return nil
	}
	if m.RemoteID != "" {
		return errAlreadyOut
	}
	var payload string
	_ = o.e.store.DB.QueryRowContext(ctx, `SELECT payload FROM outbox WHERE message_id = ?`, messageID).Scan(&payload)
	if payload == "" || payload == "{}" {
		// Failed before failed messages kept their details: the files are still listed on the message.
		if m.Kind == "email" {
			return errors.New("this email can't be sent again from here. Open it and send it as a new one.")
		}
		files, err := o.e.keptFiles(ctx, messageID)
		if err != nil {
			return err
		}
		b, _ := json.Marshal(connector.Outgoing{Files: files})
		payload = string(b)
	}
	_ = o.e.store.SetMessageStatus(ctx, messageID, "sending", "", "", 0)
	o.e.ChatsChangedNow(m.ChatID)
	return o.put(ctx, store.OutboxItem{MessageID: messageID, AccountID: chat.AccountID, NotBefore: time.Now().UnixMilli(), Payload: payload})
}
