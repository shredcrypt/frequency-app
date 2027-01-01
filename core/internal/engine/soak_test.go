package engine

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"frequency/core/internal/ipc"
	"frequency/core/internal/store"
)

func TestEngineLongSessionSoak(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "soak.db")
	key := make([]byte, 32)
	for i := range key {
		key[i] = byte(i + 3)
	}
	st, err := store.New(dbPath, key)
	if err != nil {
		t.Fatalf("store.New: %v", err)
	}
	defer st.Close()

	ui := ipc.NewPeer(bytes.NewReader(nil), io.Discard)
	eng := New(st, ui, nil, dir)

	// Settle baseline goroutines before starting engine background loops.
	runtime.GC()
	time.Sleep(30 * time.Millisecond)
	baseline := runtime.NumGoroutine()

	ctx, cancel := context.WithCancel(context.Background())
	if err := eng.Start(ctx); err != nil {
		cancel()
		t.Fatalf("eng.Start: %v", err)
	}

	// Grow the WAL with synthetic messages.
	acctID, err := st.UpsertAccount(ctx, "whatsapp", "soak-acct", "Soak")
	if err != nil {
		cancel()
		t.Fatalf("UpsertAccount: %v", err)
	}
	chatID, err := st.UpsertChat(ctx, acctID, store.ChatInfo{
		RemoteID: "soak-chat",
		Kind:     "dm",
		Title:    "Soak Chat",
	})
	if err != nil {
		cancel()
		t.Fatalf("UpsertChat: %v", err)
	}
	body := strings.Repeat("soak-payload-", 128)
	tx, err := st.DB.BeginTx(ctx, nil)
	if err != nil {
		cancel()
		t.Fatalf("BeginTx: %v", err)
	}
	for i := 0; i < 600; i++ {
		if _, err := tx.ExecContext(ctx,
			`INSERT INTO messages (chat_id, remote_id, sender_id, sender_name, is_from_me, ts, kind, body, status) VALUES (?, ?, 's1', 'Soak', 0, ?, 'text', ?, 'sent')`,
			chatID, fmt.Sprintf("m-%d", i), int64(1700000000000+i*1000), body); err != nil {
			tx.Rollback()
			cancel()
			t.Fatalf("insert %d: %v", i, err)
		}
	}
	if err := tx.Commit(); err != nil {
		cancel()
		t.Fatalf("Commit: %v", err)
	}

	walPath := dbPath + "-wal"
	beforeInfo, err := os.Stat(walPath)
	if err != nil {
		cancel()
		t.Fatalf("stat WAL before trim: %v", err)
	}
	if beforeInfo.Size() == 0 {
		cancel()
		t.Fatalf("expected non-empty WAL before memory.trim")
	}

	// Trigger memory.trim and confirm WAL is truncated cleanly asynchronously.
	if _, err := eng.Handle("memory.trim", nil); err != nil {
		cancel()
		t.Fatalf("memory.trim: %v", err)
	}
	trimDeadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(trimDeadline) {
		afterInfo, err := os.Stat(walPath)
		if err != nil || afterInfo.Size() == 0 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if afterInfo, err := os.Stat(walPath); err == nil && afterInfo.Size() > 0 {
		cancel()
		t.Fatalf("expected WAL truncated to 0 after memory.trim, got %d bytes", afterInfo.Size())
	}
	t.Logf("engine memory.trim WAL: before=%d KB, after=0 KB", beforeInfo.Size()>>10)

	// StopAll joins maintenanceLoop cleanly; cancel stops outbox; goroutines return to baseline.
	eng.StopAll()
	cancel()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		runtime.GC()
		if runtime.NumGoroutine() <= baseline+1 {
			return
		}
		time.Sleep(25 * time.Millisecond)
	}
	t.Fatalf("goroutine leak after engine shutdown: baseline=%d current=%d", baseline, runtime.NumGoroutine())
}

func TestOutboxMapCompaction(t *testing.T) {
	o := &outbox{
		items:   map[int64]*store.OutboxItem{},
		running: map[int64]*delivery{},
		best:    map[int64]int64{},
	}
	for i := int64(1); i <= 64; i++ {
		o.items[i] = &store.OutboxItem{MessageID: i}
		o.running[i] = &delivery{done: make(chan struct{})}
		o.best[i] = i * 1024
	}
	o.peakItems = len(o.items)
	o.peakRunning = len(o.running)
	o.peakBest = len(o.best)

	for i := int64(1); i <= 64; i++ {
		delete(o.items, i)
		delete(o.running, i)
		delete(o.best, i)
	}
	o.compact()
	if o.peakItems != 0 || o.peakRunning != 0 || o.peakBest != 0 {
		t.Fatalf("expected outbox peaks reset after compaction, got items=%d running=%d best=%d",
			o.peakItems, o.peakRunning, o.peakBest)
	}
}

func TestEngineMaintenanceLoopTicker(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "ticker.db")
	key := make([]byte, 32)
	for i := range key {
		key[i] = byte(i + 9)
	}
	st, err := store.New(dbPath, key)
	if err != nil {
		t.Fatalf("store.New: %v", err)
	}
	defer st.Close()

	ui := ipc.NewPeer(bytes.NewReader(nil), io.Discard)
	eng := New(st, ui, nil, dir)
	eng.maintenanceInterval = 25 * time.Millisecond

	// Seed outbox peak so maintenanceLoop's compactMemory() has observable work.
	eng.out.mu.Lock()
	eng.out.peakItems = 64
	eng.out.mu.Unlock()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := eng.Start(ctx); err != nil {
		t.Fatalf("eng.Start: %v", err)
	}

	deadline := time.Now().Add(1 * time.Second)
	for time.Now().Before(deadline) {
		eng.out.mu.Lock()
		peak := eng.out.peakItems
		eng.out.mu.Unlock()
		if peak == 0 {
			return
		}
		time.Sleep(15 * time.Millisecond)
	}
	t.Fatalf("expected maintenanceLoop ticker to invoke compactMemory and reset outbox peakItems")
}
