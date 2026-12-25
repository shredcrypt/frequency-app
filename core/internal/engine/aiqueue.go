package engine

import (
	"context"
	"slices"
	"sync"
)

// aiParallelDrafts is how many drafts are written at the same time, across all chats. The free
// models allow only so many requests a minute (OpenRouter's free models about 20, Groq's 8,000
// tokens): five chats writing at once would all hit that limit together, fail together and come
// back together. In turn, each one gets its draft a little later instead of none failing.
const aiParallelDrafts = 2

// aiQueue lets drafts take turns. A draft you asked for (you opened the chat, pressed New draft or a
// tone) goes ahead of ones started by themselves for a message nobody is looking at yet.
type aiQueue struct {
	mu      sync.Mutex
	running int
	waiting []*aiWaiter
}

type aiWaiter struct {
	ch    chan struct{}
	asked bool
	chat  int64
}

// acquire waits for a turn; the returned release ends it (call it once). A run stopped while it
// waits (a newer draft for the same chat) leaves the line.
func (q *aiQueue) acquire(ctx context.Context, asked bool, chat int64) (func(), error) {
	q.mu.Lock()
	if q.running < aiParallelDrafts && len(q.waiting) == 0 {
		q.running++
		q.mu.Unlock()
		return q.releaser(), nil
	}
	w := &aiWaiter{ch: make(chan struct{}), asked: asked, chat: chat}
	q.insert(w)
	q.mu.Unlock()
	select {
	case <-w.ch:
		return q.releaser(), nil
	case <-ctx.Done():
		q.mu.Lock()
		if idx := slices.Index(q.waiting, w); idx >= 0 {
			q.waiting = slices.Delete(q.waiting, idx, idx+1)
			q.mu.Unlock()
			return nil, ctx.Err()
		}
		q.mu.Unlock()
		q.releaser()() // its turn came just as it was stopped: the next one takes it
		return nil, ctx.Err()
	}
}

// insert puts a waiter in line: one you asked for after the others you asked for, ahead of the rest.
// (Under mu.)
func (q *aiQueue) insert(w *aiWaiter) {
	i := len(q.waiting)
	if w.asked {
		i = 0
		for i < len(q.waiting) && q.waiting[i].asked {
			i++
		}
	}
	q.waiting = slices.Insert(q.waiting, i, w)
}

// hurry: you opened a chat whose draft waits its turn: it moves up with the ones you asked for.
// False when it isn't waiting (it is being written, or there is none).
func (q *aiQueue) hurry(chat int64) bool {
	q.mu.Lock()
	defer q.mu.Unlock()
	for i, w := range q.waiting {
		if w.chat == chat {
			if !w.asked {
				q.waiting = slices.Delete(q.waiting, i, i+1)
				w.asked = true
				q.insert(w)
			}
			return true
		}
	}
	return false
}

func (q *aiQueue) releaser() func() {
	var once sync.Once
	return func() {
		once.Do(func() {
			q.mu.Lock()
			defer q.mu.Unlock()
			if len(q.waiting) > 0 { // the turn goes straight to the next in line
				w := q.waiting[0]
				q.waiting = q.waiting[1:]
				close(w.ch)
				return
			}
			q.running--
		})
	}
}

// full: every turn is taken, so a new draft would wait.
func (q *aiQueue) full() bool {
	q.mu.Lock()
	defer q.mu.Unlock()
	return q.running >= aiParallelDrafts
}

// queued is how many drafts wait for a turn.
func (q *aiQueue) queued() int {
	q.mu.Lock()
	defer q.mu.Unlock()
	return len(q.waiting)
}
