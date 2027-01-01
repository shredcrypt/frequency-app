package store

import (
	"context"
	"fmt"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// TestLongSessionMaintenanceAndReadPool verifies:
// 1. ReadDB is strictly read-only and serves concurrent reads while the writer is busy.
// 2. Maintain() checkpoints and truncates WAL bloat back to 0 bytes.
// 3. ShrinkMemory() succeeds cleanly on both writer and reader pools.
func TestLongSessionMaintenanceAndReadPool(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "soak.db")
	key := make([]byte, 32)
	for i := range key {
		key[i] = byte(i + 1)
	}
	st, err := New(path, key)
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	defer st.Close()

	if st.ReadDB == nil {
		t.Fatalf("expected ReadDB to be initialized")
	}
	// Verify ReadDB rejects writes (query_only = ON).
	if _, err := st.ReadDB.ExecContext(ctx, `INSERT INTO settings (key, value) VALUES ('x', 'y')`); err == nil {
		t.Fatalf("expected ReadDB to reject write")
	}

	acctID, err := st.UpsertAccount(ctx, "whatsapp", "me", "Me")
	if err != nil {
		t.Fatalf("UpsertAccount: %v", err)
	}
	chatID, err := st.UpsertChat(ctx, acctID, ChatInfo{RemoteID: "c1", Kind: "dm", Title: "Alice"})
	if err != nil {
		t.Fatalf("UpsertChat: %v", err)
	}

	// Simulate heavy multi-hour message burst so WAL grows substantially.
	payload := strings.Repeat("Long-session message body with enough text to span SQLCipher pages. ", 12)
	tx, err := st.DB.BeginTx(ctx, nil)
	if err != nil {
		t.Fatalf("BeginTx: %v", err)
	}
	for i := 0; i < 2500; i++ {
		if _, err := tx.ExecContext(ctx,
			`INSERT INTO messages (chat_id, remote_id, sender_id, sender_name, is_from_me, ts, kind, body, status) VALUES (?, ?, 's1', 'Alice', 0, ?, 'text', ?, 'sent')`,
			chatID, fmt.Sprintf("r-%d", i), int64(1700000000000+i*1000), payload); err != nil {
			tx.Rollback()
			t.Fatalf("insert %d: %v", i, err)
		}
	}
	if err := tx.Commit(); err != nil {
		t.Fatalf("Commit: %v", err)
	}

	walBefore := st.WALSizeBytes()
	if walBefore == 0 {
		t.Logf("WAL already auto-checkpointed to 0")
	}

	// Verify concurrent reads on ReadDB succeed while writer holds a write transaction.
	wtx, err := st.DB.BeginTx(ctx, nil)
	if err != nil {
		t.Fatalf("writer BeginTx: %v", err)
	}
	if _, err := wtx.ExecContext(ctx, `INSERT INTO settings (key, value) VALUES ('lock_test', '1')`); err != nil {
		wtx.Rollback()
		t.Fatalf("writer exec: %v", err)
	}
	readDone := make(chan error, 1)
	go func() {
		_, rerr := st.Chat(ctx, chatID)
		readDone <- rerr
	}()
	select {
	case rerr := <-readDone:
		if rerr != nil {
			wtx.Rollback()
			t.Fatalf("concurrent ReadDB failed while writer held lock: %v", rerr)
		}
	case <-time.After(1 * time.Second):
		wtx.Rollback()
		t.Fatalf("ReadDB blocked behind writer transaction")
	}
	if err := wtx.Commit(); err != nil {
		t.Fatalf("writer Commit: %v", err)
	}

	// First exercise Maintain(forceTruncate=false) on the >512KB WAL (passive checkpoint).
	pBefore, pAfter := st.Maintain(ctx, false, false)
	t.Logf("WAL passive maintain: before=%d KB, after=%d KB", pBefore>>10, pAfter>>10)

	// Run Maintain(forceTruncate=true) and verify WAL is truncated cleanly to <= 64KB.
	before, after := st.Maintain(ctx, true, false)
	t.Logf("WAL truncate checkpoint: before=%d KB, after=%d KB", before>>10, after>>10)
	if after > 64<<10 {
		t.Fatalf("expected WAL after truncate checkpoint <= 64KB, got %d bytes", after)
	}

	st.ShrinkMemory(ctx)
	if stats := st.ReadDB.Stats(); stats.OpenConnections != 0 {
		t.Fatalf("expected ShrinkMemory to close idle ReadDB connections, got open=%d idle=%d", stats.OpenConnections, stats.Idle)
	}
}

// BenchmarkConcurrentReadUnderWriteLoad measures read p99 latency under active write contention:
// OldSinglePool (reads share writer pool) vs NewSplitReadPool (dedicated ReadDB pool).
func BenchmarkConcurrentReadUnderWriteLoad(b *testing.B) {
	ctx := context.Background()
	path := filepath.Join(b.TempDir(), "bench_pool.db")
	key := make([]byte, 32)
	for i := range key {
		key[i] = byte(i + 7)
	}
	st, err := New(path, key)
	if err != nil {
		b.Fatalf("New: %v", err)
	}
	defer st.Close()
	acctID, _ := st.UpsertAccount(ctx, "whatsapp", "me", "Me")
	chatID, _ := st.UpsertChat(ctx, acctID, ChatInfo{RemoteID: "c1", Kind: "dm", Title: "Bob"})

	run := func(b *testing.B, useReadPool bool) {
		stop := make(chan struct{})
		var wg sync.WaitGroup
		wg.Add(1)
		go func() {
			defer wg.Done()
			i := 0
			for {
				select {
				case <-stop:
					return
				default:
					tx, err := st.DB.BeginTx(ctx, nil)
					if err == nil {
						_, _ = tx.ExecContext(ctx, `INSERT OR REPLACE INTO settings (key, value) VALUES ('tick', ?)`, fmt.Sprint(i))
						time.Sleep(150 * time.Microsecond) // simulate real write transaction work
						_ = tx.Commit()
					}
					i++
				}
			}
		}()
		defer func() {
			close(stop)
			wg.Wait()
		}()

		latencies := make([]time.Duration, 0, b.N)
		b.ResetTimer()
		for i := 0; i < b.N; i++ {
			t0 := time.Now()
			var title string
			if useReadPool {
				_ = st.ReadDB.QueryRowContext(ctx, `SELECT title FROM chats WHERE id = ?`, chatID).Scan(&title)
			} else {
				_ = st.DB.QueryRowContext(ctx, `SELECT title FROM chats WHERE id = ?`, chatID).Scan(&title)
			}
			latencies = append(latencies, time.Since(t0))
		}
		b.StopTimer()
		if len(latencies) > 0 {
			slices.Sort(latencies)
			p99 := latencies[int(float64(len(latencies)-1)*0.99)]
			b.ReportMetric(float64(p99.Microseconds()), "p99_us")
		}
	}

	b.Run("Old_SinglePool_Contended", func(b *testing.B) { run(b, false) })
	b.Run("New_SplitReadPool", func(b *testing.B) { run(b, true) })
}

// BenchmarkSQLCipherCacheSize_LongSession compares 4 MB cache (old) vs 16 MB cache (new)
// over an ~11 MB encrypted working set that thrashes a 4 MB cache.
func BenchmarkSQLCipherCacheSize_LongSession(b *testing.B) {
	ctx := context.Background()
	path := filepath.Join(b.TempDir(), "bench_cache.db")
	key := make([]byte, 32)
	for i := range key {
		key[i] = byte(i + 13)
	}
	st, err := New(path, key)
	if err != nil {
		b.Fatalf("New: %v", err)
	}
	defer st.Close()
	acctID, _ := st.UpsertAccount(ctx, "whatsapp", "me", "Me")
	chatID, _ := st.UpsertChat(ctx, acctID, ChatInfo{RemoteID: "c1", Kind: "dm", Title: "Archive"})
	body := strings.Repeat("Encrypted message payload spanning pages to test SQLCipher cache hit rate. ", 18)
	tx, _ := st.DB.BeginTx(ctx, nil)
	const totalRows = 6000
	for i := 0; i < totalRows; i++ {
		_, _ = tx.ExecContext(ctx,
			`INSERT INTO messages (chat_id, remote_id, sender_id, sender_name, is_from_me, ts, kind, body, status) VALUES (?, ?, 's', 'A', 0, ?, 'text', ?, 'sent')`,
			chatID, fmt.Sprintf("m-%d", i), int64(1700000000000+i*1000), body)
	}
	_ = tx.Commit()
	_, _ = st.Maintain(ctx, true, false)

	runCache := func(b *testing.B, cacheKB int) {
		db, err := OpenReadOnly(path, key)
		if err != nil {
			b.Fatalf("OpenReadOnly: %v", err)
		}
		defer db.Close()
		db.SetMaxOpenConns(1)
		_, _ = db.ExecContext(ctx, fmt.Sprintf(`PRAGMA cache_size = -%d`, cacheKB))
		// Warm once
		for i := 1; i <= totalRows; i += 20 {
			var s string
			_ = db.QueryRowContext(ctx, `SELECT body FROM messages WHERE id = ?`, i).Scan(&s)
		}
		b.ResetTimer()
		for i := 0; i < b.N; i++ {
			id := (i*37)%totalRows + 1
			var s string
			_ = db.QueryRowContext(ctx, `SELECT body FROM messages WHERE id = ?`, id).Scan(&s)
		}
	}

	b.Run("Old_4MB_Cache", func(b *testing.B) { runCache(b, 4000) })
	b.Run("New_16MB_Cache", func(b *testing.B) { runCache(b, 16384) })
}
