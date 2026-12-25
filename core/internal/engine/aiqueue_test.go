package engine

import (
	"context"
	"testing"
	"time"
)

// Drafts take turns across chats: two at a time, the ones you asked for first, and one stopped
// while it waits leaves the line without taking a turn.
func TestDraftsTakeTurns(t *testing.T) {
	var q aiQueue
	ctx := context.Background()
	r1, _ := q.acquire(ctx, false, 0)
	r2, _ := q.acquire(ctx, false, 0)
	order := make(chan string, 3)
	wait := func(name string, asked bool, c context.Context) {
		go func() {
			r, err := q.acquire(c, asked, 0)
			if err != nil {
				order <- name + " stopped"
				return
			}
			order <- name
			time.Sleep(10 * time.Millisecond)
			r()
		}()
	}
	wait("auto", false, ctx)
	time.Sleep(20 * time.Millisecond)
	stopped, stop := context.WithCancel(ctx)
	wait("replaced", false, stopped)
	time.Sleep(20 * time.Millisecond)
	wait("asked", true, ctx)
	time.Sleep(20 * time.Millisecond)
	if q.queued() != 3 {
		t.Fatalf("queued %d, want 3 (two drafts already running)", q.queued())
	}
	stop()
	if got := <-order; got != "replaced stopped" {
		t.Fatalf("got %q", got)
	}
	r1()
	r1() // twice changes nothing
	if got := <-order; got != "asked" {
		t.Fatalf("%q went first, not the draft you asked for", got)
	}
	r2()
	if got := <-order; got != "auto" {
		t.Fatalf("got %q", got)
	}
	time.Sleep(30 * time.Millisecond)
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.running != 0 || len(q.waiting) != 0 {
		t.Fatalf("running %d waiting %d after everyone finished", q.running, len(q.waiting))
	}
}

// Opening a chat whose draft waits its turn moves it up with the drafts you asked for.
func TestOpenedChatJumpsTheLine(t *testing.T) {
	var q aiQueue
	ctx := context.Background()
	r1, _ := q.acquire(ctx, false, 1)
	r2, _ := q.acquire(ctx, false, 2)
	got := make(chan int64, 2)
	for _, chat := range []int64{3, 4} {
		go func() {
			r, err := q.acquire(ctx, false, chat)
			if err == nil {
				got <- chat
				r()
			}
		}()
		time.Sleep(20 * time.Millisecond)
	}
	if !q.hurry(4) || q.hurry(1) {
		t.Fatal("hurry: a waiting chat wasn't found, or a running one was")
	}
	r1()
	if c := <-got; c != 4 {
		t.Fatalf("chat %d went first, not the one you opened", c)
	}
	r2()
	<-got
}
