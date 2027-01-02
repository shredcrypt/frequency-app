// Package store is the encrypted SQLite (SQLCipher) message store.
// The core process is the only writer. The Swift UI opens the same file read-only.
package store

import (
	"context"
	"database/sql"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/url"
	"os"
	"strconv"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	sqlite3 "github.com/mattn/go-sqlite3"
)

//go:embed schema.sql
var schemaSQL string

var (
	rwDriverOnce sync.Once
	roDriverOnce sync.Once
)

// registerDriver registers the singleton SQLCipher driver (read-write or read-only) whose
// connect hook applies our pragmas without leaking sql.Register entries across opens.
// The key itself goes in SQLCipher's `hexkey` URI parameter, which is applied inside sqlite3_open
// before the driver runs any statement (a PRAGMA key in the hook would be too late on reopen).
func registerDriver(readOnly bool) string {
	if readOnly {
		const name = "sqlcipher-ro"
		roDriverOnce.Do(func() {
			sql.Register(name, &sqlite3.SQLiteDriver{
				ConnectHook: func(c *sqlite3.SQLiteConn) error {
					stmts := []string{
						`PRAGMA cipher_memory_security = OFF`, // process-global guard (default OFF in SQLCipher 4.5+; runs after initial DSN hexkey open)
						`PRAGMA query_only = ON`,
						`PRAGMA busy_timeout = 10000`,
						`PRAGMA temp_store = MEMORY`,
						`PRAGMA cache_size = -4096`, // 4 MB decrypted page cache (allocated lazily, released on ShrinkMemory)
					}
					for _, s := range stmts {
						if _, err := c.Exec(s, nil); err != nil {
							return fmt.Errorf("store: %s: %w", strings.SplitN(s, "=", 2)[0], err)
						}
					}
					return nil
				},
			})
		})
		return name
	}
	const name = "sqlcipher-rw"
	rwDriverOnce.Do(func() {
		sql.Register(name, &sqlite3.SQLiteDriver{
			ConnectHook: func(c *sqlite3.SQLiteConn) error {
				stmts := []string{
					`PRAGMA cipher_memory_security = OFF`, // process-global guard (default OFF in SQLCipher 4.5+; runs after initial DSN hexkey open)
					`PRAGMA busy_timeout = 5000`,
					`PRAGMA journal_mode = WAL`,
					`PRAGMA synchronous = NORMAL`,
					`PRAGMA foreign_keys = ON`,
					`PRAGMA temp_store = MEMORY`,
					`PRAGMA cache_size = -4096`,          // 4 MB page cache for writer
					`PRAGMA wal_autocheckpoint = 1000`,   // checkpoint ~4 MB WAL bursts automatically
					`PRAGMA journal_size_limit = 8388608`, // truncate on-disk WAL to <= 8 MB after checkpoints
				}
				for _, s := range stmts {
					if _, err := c.Exec(s, nil); err != nil {
						return fmt.Errorf("store: %s: %w", strings.SplitN(s, "=", 2)[0], err)
					}
				}
				return nil
			},
		})
	})
	return name
}

const readPoolMaxIdleConns = 1

// isFileURI reports whether path already starts with a SQLite file: URI scheme (case-insensitive per RFC 3986).
func isFileURI(path string) bool {
	return len(path) >= 5 && strings.EqualFold(path[:5], "file:")
}

// sqliteDSN builds a SQLite URI DSN without double-prefixing existing file: URIs,
// escaping %, ?, and # in plain filesystem paths and overriding required query keys safely.
// Callers passing pre-built file: URIs with literal '+' in query values must percent-encode '+' as %2b.
func sqliteDSN(path string, params ...[2]string) (string, error) {
	var base string
	q := url.Values{}
	if isFileURI(path) {
		raw := "file:" + path[5:] // SQLite's sqlite3ParseUri requires lowercase "file:"
		if idx := strings.IndexByte(raw, '#'); idx >= 0 {
			raw = raw[:idx]
		}
		if idx := strings.IndexByte(raw, '?'); idx >= 0 {
			base = raw[:idx]
			parsed, err := url.ParseQuery(raw[idx+1:])
			if err != nil {
				return "", fmt.Errorf("store: invalid URI query in %q: %w", base, err)
			}
			q = parsed
		} else {
			base = raw
		}
	} else {
		r := strings.NewReplacer("%", "%25", "?", "%3f", "#", "%23")
		base = "file:" + r.Replace(path)
	}
	for _, kv := range params {
		q.Set(kv[0], kv[1])
	}
	if len(q) == 0 {
		return base, nil
	}
	return base + "?" + strings.ReplaceAll(q.Encode(), "+", "%20"), nil
}

// redactDSNPath strips any URI query or fragment so secret parameters (like hexkey) never leak into errors or logs.
func redactDSNPath(path string) string {
	if !isFileURI(path) {
		return path
	}
	if idx := strings.IndexAny(path, "?#"); idx >= 0 {
		return path[:idx]
	}
	return path
}

// Open opens (creating if needed) an encrypted writer database at path with a 32-byte key.
func Open(path string, key []byte) (*sql.DB, error) {
	if len(key) != 32 {
		return nil, errors.New("store: key must be 32 bytes")
	}
	// SQLCipher `hexkey`: the 32 random Keychain bytes, stretched with PBKDF2-HMAC-SHA512.
	// The Swift UI opens with the identical `PRAGMA hexkey` — keep the two in sync.
	dsn, err := sqliteDSN(path, [2]string{"hexkey", hex.EncodeToString(key)}, [2]string{"_txlock", "immediate"})
	if err != nil {
		return nil, err
	}
	db, err := sql.Open(registerDriver(false), dsn)
	if err != nil {
		return nil, err
	}
	// One writer connection avoids SQLITE_BUSY churn and keeps memory flat.
	db.SetMaxOpenConns(1)
	db.SetConnMaxIdleTime(0)
	if err := db.Ping(); err != nil {
		db.Close()
		return nil, fmt.Errorf("store: open %s: %w", redactDSNPath(path), err)
	}
	return db, nil
}

// OpenReadOnly opens a concurrent read-only pool to the same SQLCipher database so reads never queue behind writes.
func OpenReadOnly(path string, key []byte) (*sql.DB, error) {
	if len(key) != 32 {
		return nil, errors.New("store: key must be 32 bytes")
	}
	dsn, err := sqliteDSN(path, [2]string{"hexkey", hex.EncodeToString(key)}, [2]string{"mode", "ro"})
	if err != nil {
		return nil, err
	}
	db, err := sql.Open(registerDriver(true), dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(2)
	db.SetMaxIdleConns(readPoolMaxIdleConns)
	db.SetConnMaxIdleTime(2 * time.Minute)
	if err := db.Ping(); err != nil {
		db.Close()
		return nil, fmt.Errorf("store: open ro %s: %w", redactDSNPath(path), err)
	}
	return db, nil
}

// Store wraps the message database with the operations connectors need.
type Store struct {
	DB             *sql.DB // single writer connection
	ReadDB         *sql.DB // concurrent read-only pool (query_only = ON)
	path           string
	lastOptimize   atomic.Int64 // unix nanos of last PRAGMA optimize
	maintaining    atomic.Bool  // single-flight guard for Maintain
	unarchiveOnNew atomic.Bool
	// lastRemoved is the highest id of a message taken back before it was sent. SQLite would give that
	// number to the next message, and everything filed under it (an upload, a preview) with it.
	lastRemoved atomic.Int64

	stmtInsertMsg            *sql.Stmt
	stmtChatFromMe           *sql.Stmt
	stmtChatFromMeClearDraft *sql.Stmt
	stmtChatIncoming         *sql.Stmt
	stmtChatIncomingUnarch   *sql.Stmt
	stmtChatLookup           *sql.Stmt
	stmtChatByID             *sql.Stmt
	stmtAccountByID          *sql.Stmt
	stmtInsertOutgoingMsg    *sql.Stmt
	stmtPutOutbox            *sql.Stmt
	stmtDeleteOutbox         *sql.Stmt
	stmtInsertRateEvent      *sql.Stmt
	stmtMarkSent             *sql.Stmt
}

const (
	sqlInsertMsg = `
		INSERT INTO messages (id, chat_id, remote_id, sender_id, sender_name, is_from_me, ts, kind, body, reply_to, status)
		VALUES (CASE WHEN ?1 >= (SELECT COALESCE(MAX(id), 0) FROM messages) AND ?1 > 0 THEN ?1 + 1 END, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT (chat_id, remote_id) WHERE remote_id IS NOT NULL DO NOTHING
		RETURNING id`
	sqlInsertOutgoingMsg = `
		INSERT INTO messages (id, chat_id, remote_id, sender_id, sender_name, is_from_me, ts, kind, body, reply_to, status, queued_until)
		VALUES (CASE WHEN ?1 >= (SELECT COALESCE(MAX(id), 0) FROM messages) AND ?1 > 0 THEN ?1 + 1 END, ?, ?, ?, ?, 1, ?, ?, ?, ?, ?, ?)
		RETURNING id`
	sqlChatFromMe = `
		UPDATE chats SET last_ts = MAX(last_ts, ?), last_preview = CASE WHEN ? >= last_ts THEN ? ELSE last_preview END,
			last_sender = '', last_from_me = 1, has_contacted = 1, unread = 0, marked_unread = 0
		WHERE id = ?`
	sqlChatFromMeClearDraft = `
		UPDATE chats SET last_ts = MAX(last_ts, ?), last_preview = CASE WHEN ? >= last_ts THEN ? ELSE last_preview END,
			last_sender = '', last_from_me = 1, has_contacted = 1, unread = 0, marked_unread = 0, draft = ''
		WHERE id = ?`
	sqlChatIncoming = `
		UPDATE chats SET last_ts = MAX(last_ts, ?), last_preview = CASE WHEN ? >= last_ts THEN ? ELSE last_preview END,
			last_sender = ?, last_from_me = 0, unread = unread + 1
		WHERE id = ?`
	sqlChatIncomingUnarch = `
		UPDATE chats SET last_ts = MAX(last_ts, ?), last_preview = CASE WHEN ? >= last_ts THEN ? ELSE last_preview END,
			last_sender = ?, last_from_me = 0, unread = unread + 1,
			archived = CASE WHEN low_priority = 0 THEN 0 ELSE archived END
		WHERE id = ?`
	sqlChatLookup      = `SELECT id, kind, title FROM chats WHERE account_id = ? AND remote_id = ?`
	sqlChatByID        = `SELECT id, account_id, remote_id, kind, title, has_contacted FROM chats WHERE id = ?`
	sqlAccountByID     = `SELECT id, network, remote_id, display_name, space, enabled, state, state_detail, config FROM accounts WHERE id = ?`
	sqlPutOutbox       = `
		INSERT INTO outbox (message_id, account_id, not_before, attempts, payload) VALUES (?, ?, ?, ?, ?)
		ON CONFLICT (message_id) DO UPDATE SET not_before = excluded.not_before, attempts = excluded.attempts, payload = excluded.payload`
	sqlDeleteOutbox    = `DELETE FROM outbox WHERE message_id = ?`
	sqlInsertRateEvent = `INSERT INTO ratelimit_events (account_id, bucket, ts) VALUES (?, ?, ?)`
	sqlMarkSent        = `UPDATE messages SET status = 'sent', remote_id = COALESCE(?, remote_id), error = '', queued_until = 0 WHERE id = ?`
)

func New(path string, key []byte) (*Store, error) {
	// Overlap the read-only pool's PBKDF2 key derivation with the writer open when an existing
	// WAL database already has its -shm file on disk (e.g. another process holds a reader open
	// or after an unclean exit). Cleanly closed DBs have no -shm and open sequentially to avoid
	// mode=ro recovery failures; if an overlapped open fails, we retry once after migrate().
	var (
		roDone chan struct{}
		readDB *sql.DB
		rerr   error
	)
	if path != "" && path != ":memory:" && !isFileURI(path) {
		if st, serr := os.Stat(path); serr == nil && st.Size() > 0 {
			if _, shmErr := os.Stat(path + "-shm"); shmErr == nil {
				roDone = make(chan struct{})
				go func() {
					defer close(roDone)
					// CGO PBKDF2 key derivation and ConnectHook pragmas are not interruptible via PingContext,
					// so let the overlapped open complete without an artificially tight timeout.
					readDB, rerr = OpenReadOnly(path, key)
				}()
			}
		}
	}
	roTransferred := false
	defer func() {
		if roTransferred {
			return
		}
		if roDone != nil {
			<-roDone
		}
		if readDB != nil {
			_ = readDB.Close()
		}
	}()

	db, err := Open(path, key)
	if err != nil {
		return nil, err
	}
	var userVer int
	if err := db.QueryRow(`PRAGMA user_version`).Scan(&userVer); err != nil {
		db.Close()
		return nil, fmt.Errorf("store: version: %w", err)
	}
	// Only run base schema DDL on brand-new databases; existing DBs are upgraded via migrate().
	if userVer == 0 {
		if _, err := db.Exec(schemaSQL); err != nil {
			db.Close()
			return nil, fmt.Errorf("store: schema: %w", err)
		}
	}
	migrated, err := migrate(db)
	if err != nil {
		db.Close()
		return nil, fmt.Errorf("store: %w", err)
	}
	if userVer == 0 || migrated {
		_, _ = db.Exec(`PRAGMA optimize`)
	}
	if roDone != nil {
		<-roDone
		if rerr != nil {
			// Retry once now that the writer has completed WAL setup and migrations.
			readDB, rerr = OpenReadOnly(path, key)
		}
	} else {
		readDB, rerr = OpenReadOnly(path, key)
	}
	if rerr != nil {
		slog.Warn("store: read-only pool unavailable, falling back to writer", "err", rerr)
	}
	s := &Store{DB: db, ReadDB: readDB, path: path}
	roTransferred = true
	s.lastOptimize.Store(time.Now().UnixNano())
	if v, ok, _ := s.Setting(context.Background(), "chat.unarchiveOnNew"); ok && v == "1" {
		s.unarchiveOnNew.Store(true)
	}
	if v, ok, _ := s.Setting(context.Background(), lastRemovedKey); ok {
		n, _ := strconv.ParseInt(v, 10, 64)
		s.lastRemoved.Store(n)
	}
	prep := func(target *sql.DB, dst **sql.Stmt, q string) error {
		st, perr := target.Prepare(q)
		if perr != nil {
			return perr
		}
		*dst = st
		return nil
	}
	for _, pair := range []struct {
		target *sql.DB
		dst    **sql.Stmt
		q      string
	}{
		{db, &s.stmtInsertMsg, sqlInsertMsg},
		{db, &s.stmtChatFromMe, sqlChatFromMe},
		{db, &s.stmtChatFromMeClearDraft, sqlChatFromMeClearDraft},
		{db, &s.stmtChatIncoming, sqlChatIncoming},
		{db, &s.stmtChatIncomingUnarch, sqlChatIncomingUnarch},
		{db, &s.stmtChatLookup, sqlChatLookup},
		{s.Reader(), &s.stmtChatByID, sqlChatByID},
		{s.Reader(), &s.stmtAccountByID, sqlAccountByID},
		{db, &s.stmtInsertOutgoingMsg, sqlInsertOutgoingMsg},
		{db, &s.stmtPutOutbox, sqlPutOutbox},
		{db, &s.stmtDeleteOutbox, sqlDeleteOutbox},
		{db, &s.stmtInsertRateEvent, sqlInsertRateEvent},
		{db, &s.stmtMarkSent, sqlMarkSent},
	} {
		if err := prep(pair.target, pair.dst, pair.q); err != nil {
			s.Close()
			return nil, err
		}
	}
	return s, nil
}

// Reader returns the concurrent read-only pool when available, falling back to the writer DB.
func (s *Store) Reader() *sql.DB {
	if s != nil && s.ReadDB != nil {
		return s.ReadDB
	}
	return s.DB
}

func (s *Store) Close() error {
	for _, st := range []*sql.Stmt{
		s.stmtInsertMsg, s.stmtChatFromMe, s.stmtChatFromMeClearDraft, s.stmtChatIncoming,
		s.stmtChatIncomingUnarch, s.stmtChatLookup, s.stmtChatByID, s.stmtAccountByID,
		s.stmtInsertOutgoingMsg, s.stmtPutOutbox, s.stmtDeleteOutbox, s.stmtInsertRateEvent,
		s.stmtMarkSent,
	} {
		if st != nil {
			_ = st.Close()
		}
	}
	if s.ReadDB != nil {
		_ = s.ReadDB.Close()
		s.ReadDB = nil
	}
	if s.DB != nil {
		_, _ = s.DB.Exec(`PRAGMA wal_checkpoint(TRUNCATE)`)
		return s.DB.Close()
	}
	return nil
}

// WALSizeBytes returns the current on-disk size of the SQLite WAL file (0 if absent).
func (s *Store) WALSizeBytes() int64 {
	if s == nil || s.path == "" || s.path == ":memory:" || isFileURI(s.path) {
		return 0
	}
	st, err := os.Stat(s.path + "-wal")
	if err != nil {
		return 0
	}
	return st.Size()
}

// Checkpoint flushes WAL frames back into the main database file so multi-hour sessions never accumulate WAL bloat.
func (s *Store) Checkpoint(ctx context.Context, truncate bool) (busy, logFrames, checkpointed int, err error) {
	if s == nil || s.DB == nil {
		return 0, 0, 0, nil
	}
	mode := "PASSIVE"
	if truncate {
		mode = "TRUNCATE"
	}
	err = s.DB.QueryRowContext(ctx, `PRAGMA wal_checkpoint(`+mode+`)`).Scan(&busy, &logFrames, &checkpointed)
	return busy, logFrames, checkpointed, err
}

// Maintain performs periodic long-session SQLCipher maintenance: WAL checkpointing and optional PRAGMA optimize.
func (s *Store) Maintain(ctx context.Context, forceTruncate, runOptimize bool) (walBefore, walAfter int64) {
	if s == nil || s.DB == nil {
		return 0, 0
	}
	if !s.maintaining.CompareAndSwap(false, true) {
		cur := s.WALSizeBytes()
		return cur, cur
	}
	defer s.maintaining.Store(false)
	walBefore = s.WALSizeBytes()
	const truncateThreshold = 4 << 20 // 4 MB
	const passiveThreshold = 512 << 10 // 512 KB
	if forceTruncate || walBefore >= truncateThreshold {
		if busy, _, _, err := s.Checkpoint(ctx, true); err != nil {
			slog.Warn("store: wal truncate checkpoint failed", "err", err)
		} else if busy != 0 {
			slog.Warn("store: wal truncate checkpoint busy", "wal_kb", walBefore>>10)
		}
	} else if walBefore >= passiveThreshold {
		if _, _, _, err := s.Checkpoint(ctx, false); err != nil {
			slog.Warn("store: wal passive checkpoint failed", "err", err)
		}
	}
	if runOptimize {
		nowNS := time.Now().UnixNano()
		last := s.lastOptimize.Load()
		if nowNS-last >= int64(2*time.Hour) && s.lastOptimize.CompareAndSwap(last, nowNS) {
			_, _ = s.DB.ExecContext(ctx, `PRAGMA optimize`)
		}
	}
	walAfter = s.WALSizeBytes()
	return walBefore, walAfter
}

// ShrinkMemory releases unused SQLCipher page caches on both writer and reader pools.
func (s *Store) ShrinkMemory(ctx context.Context) {
	if s == nil {
		return
	}
	if s.DB != nil {
		_, _ = s.DB.ExecContext(ctx, `PRAGMA shrink_memory`)
	}
	if s.ReadDB != nil {
		// Drop currently idle reader connections immediately so their SQLCipher page caches are freed back to the OS
		// without opening a throwaway reader connection (any in-flight reader expires after ConnMaxIdleTime).
		s.ReadDB.SetMaxIdleConns(0)
		s.ReadDB.SetMaxIdleConns(readPoolMaxIdleConns)
	}
}

func Now() int64 { return time.Now().UnixMilli() }

// ---- accounts ----

type Account struct {
	ID          int64  `json:"id"`
	Network     string `json:"network"`
	RemoteID    string `json:"remote_id"`
	DisplayName string `json:"display_name"`
	Space       string `json:"space"`
	Enabled     bool   `json:"enabled"`
	State       string `json:"state"`
	StateDetail string `json:"state_detail"`
	Config      string `json:"config"`
}

func (s *Store) UpsertAccount(ctx context.Context, network, remoteID, name string) (int64, error) {
	var id int64
	err := s.DB.QueryRowContext(ctx, `
		INSERT INTO accounts (network, remote_id, display_name, created_at) VALUES (?, ?, ?, ?)
		ON CONFLICT (network, remote_id) DO UPDATE SET display_name = CASE WHEN excluded.display_name != '' THEN excluded.display_name ELSE display_name END
		RETURNING id`, network, remoteID, name, Now()).Scan(&id)
	return id, err
}

func (s *Store) Accounts(ctx context.Context) ([]Account, error) {
	rows, err := s.Reader().QueryContext(ctx, `SELECT id, network, remote_id, display_name, space, enabled, state, state_detail, config FROM accounts ORDER BY id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Account
	for rows.Next() {
		var a Account
		if err := rows.Scan(&a.ID, &a.Network, &a.RemoteID, &a.DisplayName, &a.Space, &a.Enabled, &a.State, &a.StateDetail, &a.Config); err != nil {
			return nil, err
		}
		out = append(out, a)
	}
	return out, rows.Err()
}

func (s *Store) Account(ctx context.Context, id int64) (Account, error) {
	var a Account
	var row *sql.Row
	if s.stmtAccountByID != nil {
		row = s.stmtAccountByID.QueryRowContext(ctx, id)
	} else {
		row = s.Reader().QueryRowContext(ctx, sqlAccountByID, id)
	}
	err := row.Scan(&a.ID, &a.Network, &a.RemoteID, &a.DisplayName, &a.Space, &a.Enabled, &a.State, &a.StateDetail, &a.Config)
	return a, err
}

func (s *Store) SetAccountState(ctx context.Context, id int64, state, detail string) error {
	_, err := s.DB.ExecContext(ctx, `UPDATE accounts SET state = ?, state_detail = ? WHERE id = ? AND (state != ? OR state_detail != ?)`, state, detail, id, state, detail)
	return err
}

func (s *Store) SetAccountSpace(ctx context.Context, id int64, space string) error {
	_, err := s.DB.ExecContext(ctx, `UPDATE accounts SET space = ? WHERE id = ? AND space != ?`, space, id, space)
	return err
}

func (s *Store) SetAccountEnabled(ctx context.Context, id int64, enabled bool) error {
	_, err := s.DB.ExecContext(ctx, `UPDATE accounts SET enabled = ? WHERE id = ? AND enabled != ?`, enabled, id, enabled)
	return err
}

// ---- chats ----

type ChatInfo struct {
	RemoteID string
	Kind     string // dm, group, channel, mail_thread
	Title    string
}

type Chat struct {
	ID           int64  `json:"id"`
	AccountID    int64  `json:"account_id"`
	RemoteID     string `json:"remote_id"`
	Kind         string `json:"kind"`
	Title        string `json:"title"`
	HasContacted bool   `json:"has_contacted"`
}

// UpsertChat returns the local chat id, creating the row if needed. Title only overwrites when non-empty.
func (s *Store) UpsertChat(ctx context.Context, accountID int64, c ChatInfo) (int64, error) {
	if c.Kind == "" {
		c.Kind = "dm"
	}
	var id int64
	var kind, title string
	var err error
	if s.stmtChatLookup != nil {
		err = s.stmtChatLookup.QueryRowContext(ctx, accountID, c.RemoteID).Scan(&id, &kind, &title)
	} else {
		err = s.DB.QueryRowContext(ctx, sqlChatLookup, accountID, c.RemoteID).Scan(&id, &kind, &title)
	}
	if err == nil {
		if kind == c.Kind && (c.Title == "" || title == c.Title) {
			return id, nil
		}
		newTitle := title
		if c.Title != "" {
			newTitle = c.Title
		}
		if _, err := s.DB.ExecContext(ctx, `UPDATE chats SET kind = ?, title = ? WHERE id = ?`, c.Kind, newTitle, id); err != nil {
			return 0, err
		}
		if kind != c.Kind {
			if c.Kind == "mail_thread" {
				if err := s.RecomputeMailThread(ctx, id); err != nil {
					return 0, err
				}
			} else if kind == "mail_thread" {
				if _, err := s.DB.ExecContext(ctx, `UPDATE chats SET mail_flags = 0 WHERE id = ?`, id); err != nil {
					return 0, err
				}
			}
		}
		return id, nil
	}
	err = s.DB.QueryRowContext(ctx, `
		INSERT INTO chats (account_id, remote_id, kind, title) VALUES (?, ?, ?, ?)
		ON CONFLICT (account_id, remote_id) DO UPDATE SET
			title = CASE WHEN excluded.title != '' THEN excluded.title ELSE title END,
			kind = excluded.kind
		RETURNING id`, accountID, c.RemoteID, c.Kind, c.Title).Scan(&id)
	return id, err
}

func (s *Store) Chat(ctx context.Context, id int64) (Chat, error) {
	var c Chat
	var row *sql.Row
	if s.stmtChatByID != nil {
		row = s.stmtChatByID.QueryRowContext(ctx, id)
	} else {
		row = s.Reader().QueryRowContext(ctx, sqlChatByID, id)
	}
	err := row.Scan(&c.ID, &c.AccountID, &c.RemoteID, &c.Kind, &c.Title, &c.HasContacted)
	return c, err
}

// ChatFlags is a partial update; nil fields are left alone.
type ChatFlags struct {
	Pinned        *bool   `json:"pinned,omitempty"`
	Archived      *bool   `json:"archived,omitempty"`
	LowPriority   *bool   `json:"low_priority,omitempty"`
	MarkedUnread  *bool   `json:"marked_unread,omitempty"`
	MutedUntil    *int64  `json:"muted_until,omitempty"`
	SnoozeUntil   *int64  `json:"snooze_until,omitempty"`
	SpaceOverride *string `json:"space_override,omitempty"` // "" clears the override
	Draft         *string `json:"draft,omitempty"`
}

func (s *Store) SetChatFlags(ctx context.Context, chatID int64, f ChatFlags) error {
	var sets []string
	var args []any
	add := func(col string, v any) { sets = append(sets, col+" = ?"); args = append(args, v) }
	if f.Pinned != nil {
		add("pinned", *f.Pinned)
	}
	if f.Archived != nil {
		add("archived", *f.Archived)
	}
	if f.LowPriority != nil {
		add("low_priority", *f.LowPriority)
	}
	if f.MarkedUnread != nil {
		add("marked_unread", *f.MarkedUnread)
	}
	if f.MutedUntil != nil {
		add("muted_until", *f.MutedUntil)
	}
	if f.SnoozeUntil != nil {
		add("snooze_until", *f.SnoozeUntil)
	}
	if f.SpaceOverride != nil {
		if *f.SpaceOverride == "" {
			add("space_override", nil)
		} else {
			add("space_override", *f.SpaceOverride)
		}
	}
	if f.Draft != nil {
		add("draft", *f.Draft)
	}
	if len(sets) == 0 {
		return nil
	}
	args = append(args, chatID)
	_, err := s.DB.ExecContext(ctx, `UPDATE chats SET `+strings.Join(sets, ", ")+` WHERE id = ?`, args...)
	return err
}

func (s *Store) MarkChatRead(ctx context.Context, chatID int64) error {
	_, err := s.DB.ExecContext(ctx, `UPDATE chats SET unread = 0, marked_unread = 0 WHERE id = ? AND (unread != 0 OR marked_unread != 0)`, chatID)
	return err
}

// MarkChatsRead clears many chats at once and returns the ones that really were unread.
func (s *Store) MarkChatsRead(ctx context.Context, ids []int64) ([]Chat, error) {
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	var out []Chat
	for chunk := range slices.Chunk(ids, 500) {
		marks := strings.TrimSuffix(strings.Repeat("?,", len(chunk)), ",")
		args := make([]any, len(chunk))
		for i, id := range chunk {
			args[i] = id
		}
		const unread = ` AND (unread != 0 OR marked_unread != 0)`
		rows, err := tx.QueryContext(ctx, `SELECT id, account_id, remote_id, kind, title FROM chats WHERE id IN (`+marks+`)`+unread, args...)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var c Chat
			if err := rows.Scan(&c.ID, &c.AccountID, &c.RemoteID, &c.Kind, &c.Title); err != nil {
				rows.Close()
				return nil, err
			}
			out = append(out, c)
		}
		if err := rows.Close(); err != nil {
			return nil, err
		}
		if err := rows.Err(); err != nil {
			return nil, err
		}
		if _, err := tx.ExecContext(ctx, `UPDATE chats SET unread = 0, marked_unread = 0 WHERE id IN (`+marks+`)`+unread, args...); err != nil {
			return nil, err
		}
	}
	return out, tx.Commit()
}

// ---- messages ----

type Message struct {
	ID         int64  `json:"id"`
	ChatID     int64  `json:"chat_id"`
	RemoteID   string `json:"remote_id,omitempty"`
	SenderID   string `json:"sender_id"`
	SenderName string `json:"sender_name"`
	IsFromMe   bool   `json:"is_from_me"`
	TS         int64  `json:"ts"`
	Kind       string `json:"kind"`
	Body       string `json:"body"`
	ReplyTo    string `json:"reply_to,omitempty"`
	Status     string `json:"status"`
}

func nullable(s string) any {
	if s == "" {
		return nil
	}
	return s
}

// InsertMessage stores a message and updates the chat summary. Returns (id, inserted).
// Incoming messages bump unread and auto-unarchive the chat, like Beeper.
func (s *Store) InsertMessage(ctx context.Context, m Message) (int64, bool, error) {
	if m.Kind == "" {
		m.Kind = "text"
	}
	if m.Status == "" {
		m.Status = "sent"
	}
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return 0, false, err
	}
	defer tx.Rollback()
	var id int64
	if s.stmtInsertMsg != nil {
		err = tx.StmtContext(ctx, s.stmtInsertMsg).QueryRowContext(ctx, s.lastRemoved.Load(), m.ChatID, nullable(m.RemoteID), m.SenderID, m.SenderName, m.IsFromMe, m.TS, m.Kind, m.Body, nullable(m.ReplyTo), m.Status).Scan(&id)
	} else {
		err = tx.QueryRowContext(ctx, sqlInsertMsg, s.lastRemoved.Load(), m.ChatID, nullable(m.RemoteID), m.SenderID, m.SenderName, m.IsFromMe, m.TS, m.Kind, m.Body, nullable(m.ReplyTo), m.Status).Scan(&id)
	}
	if errors.Is(err, sql.ErrNoRows) {
		return 0, false, nil // duplicate
	}
	if err != nil {
		return 0, false, err
	}
	preview := previewOf(m)
	if m.IsFromMe {
		if s.stmtChatFromMe != nil {
			_, err = tx.StmtContext(ctx, s.stmtChatFromMe).ExecContext(ctx, m.TS, m.TS, preview, m.ChatID)
		} else {
			_, err = tx.ExecContext(ctx, sqlChatFromMe, m.TS, m.TS, preview, m.ChatID)
		}
	} else if s.unarchiveOnNew.Load() {
		if s.stmtChatIncomingUnarch != nil {
			_, err = tx.StmtContext(ctx, s.stmtChatIncomingUnarch).ExecContext(ctx, m.TS, m.TS, preview, m.SenderName, m.ChatID)
		} else {
			_, err = tx.ExecContext(ctx, sqlChatIncomingUnarch, m.TS, m.TS, preview, m.SenderName, m.ChatID)
		}
	} else {
		if s.stmtChatIncoming != nil {
			_, err = tx.StmtContext(ctx, s.stmtChatIncoming).ExecContext(ctx, m.TS, m.TS, preview, m.SenderName, m.ChatID)
		} else {
			_, err = tx.ExecContext(ctx, sqlChatIncoming, m.TS, m.TS, preview, m.SenderName, m.ChatID)
		}
	}
	if err != nil {
		return 0, false, err
	}
	return id, true, tx.Commit()
}

func previewOf(m Message) string {
	p := m.Body
	if p == "" {
		switch m.Kind {
		case "image":
			return "📷 Photo"
		case "video":
			return "🎥 Video"
		case "audio":
			return "🎤 Voice message"
		case "file":
			return "📎 File"
		case "sticker":
			return "Sticker"
		case "gif":
			return "GIF"
		}
		return ""
	}
	var b strings.Builder
	runeCount := 0
	inSpace := true
	needSpace := false
	for _, r := range p {
		if unicode.IsSpace(r) {
			if !inSpace {
				needSpace = true
			}
			inSpace = true
			continue
		}
		inSpace = false
		if needSpace {
			if runeCount >= 140 {
				b.WriteString("…")
				return b.String()
			}
			if b.Cap() == 0 {
				b.Grow(min(len(p), 256))
			}
			b.WriteByte(' ')
			runeCount++
			needSpace = false
		}
		if runeCount >= 140 {
			b.WriteString("…")
			return b.String()
		}
		if b.Cap() == 0 {
			b.Grow(min(len(p), 256))
		}
		b.WriteRune(r)
		runeCount++
	}
	return b.String()
}

func (s *Store) Message(ctx context.Context, id int64) (Message, error) {
	var m Message
	var remote, reply sql.NullString
	err := s.Reader().QueryRowContext(ctx, `SELECT id, chat_id, remote_id, sender_id, sender_name, is_from_me, ts, kind, body, reply_to, status FROM messages WHERE id = ?`, id).
		Scan(&m.ID, &m.ChatID, &remote, &m.SenderID, &m.SenderName, &m.IsFromMe, &m.TS, &m.Kind, &m.Body, &reply, &m.Status)
	m.RemoteID, m.ReplyTo = remote.String, reply.String
	return m, err
}

func (s *Store) SetMessageStatus(ctx context.Context, id int64, status, remoteID, errText string, queuedUntil int64) error {
	_, err := s.DB.ExecContext(ctx, `
		UPDATE messages SET status = ?, remote_id = COALESCE(?, remote_id), error = ?, queued_until = ? WHERE id = ?`,
		status, nullable(remoteID), errText, queuedUntil, id)
	return err
}

const lastRemovedKey = "messages.lastRemoved"

// DeleteUnsent removes a message that never went out and puts the chat's one-line summary back to
// whatever is now its newest message.
func (s *Store) DeleteUnsent(ctx context.Context, id int64) error {
	m, err := s.Message(ctx, id)
	if err != nil {
		return err
	}
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx, `DELETE FROM messages WHERE id = ?`, id); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO settings (key, value) VALUES (?1, ?2)
		ON CONFLICT (key) DO UPDATE SET value = excluded.value WHERE CAST(value AS INTEGER) < CAST(excluded.value AS INTEGER)`,
		lastRemovedKey, strconv.FormatInt(id, 10)); err != nil {
		return err
	}
	for { // set even if the rest fails: a skipped number costs nothing
		old := s.lastRemoved.Load()
		if old >= id || s.lastRemoved.CompareAndSwap(old, id) {
			break
		}
	}
	if m.Kind == "email" { // mail threads write their own summary
		return tx.Commit()
	}
	var last Message
	err = tx.QueryRowContext(ctx, `SELECT ts, kind, body, sender_name, is_from_me FROM messages WHERE chat_id = ? ORDER BY ts DESC, id DESC LIMIT 1`, m.ChatID).
		Scan(&last.TS, &last.Kind, &last.Body, &last.SenderName, &last.IsFromMe)
	if err == nil {
		if last.IsFromMe {
			last.SenderName = ""
		}
		_, err = tx.ExecContext(ctx, `UPDATE chats SET last_ts = ?, last_preview = ?, last_sender = ?, last_from_me = ? WHERE id = ?`,
			last.TS, previewOf(last), last.SenderName, last.IsFromMe, m.ChatID)
	} else if errors.Is(err, sql.ErrNoRows) { // the only message there was: keep the chat in the list
		_, err = tx.ExecContext(ctx, `UPDATE chats SET last_preview = '', last_from_me = 0 WHERE id = ?`, m.ChatID)
	}
	if err != nil {
		return err
	}
	return tx.Commit()
}

// SetStatusByRemote updates delivery/read receipts reported by the network.
func (s *Store) SetStatusByRemote(ctx context.Context, chatID int64, remoteID, status string) error {
	_, err := s.DB.ExecContext(ctx, `UPDATE messages SET status = ? WHERE chat_id = ? AND remote_id = ?`, status, chatID, remoteID)
	return err
}

// UpgradeOutgoing moves your messages in a chat sent at or before ts up to status
// ("delivered" or "read"). It never moves a message backwards (read stays read).
func (s *Store) UpgradeOutgoing(ctx context.Context, chatID int64, status string, ts int64) (int64, error) {
	rank := `CASE status WHEN 'read' THEN 3 WHEN 'delivered' THEN 2 WHEN 'sent' THEN 1 ELSE 0 END`
	want := map[string]int{"sent": 1, "delivered": 2, "read": 3}[status]
	res, err := s.DB.ExecContext(ctx, `UPDATE messages SET status = ?
		WHERE chat_id = ? AND is_from_me = 1 AND ts <= ? AND status IN ('sent','delivered','read') AND `+rank+` < ?`,
		status, chatID, ts, want)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

// ---- outbox ----

// OutboxItem is a pending outgoing message. Msg and ChatRemoteID are optional in-memory hints
// populated on fresh sends so delivery skips redundant SQLite lookups.
type OutboxItem struct {
	MessageID    int64
	AccountID    int64
	NotBefore    int64
	Attempts     int
	Payload      string
	Msg          *Message
	ChatRemoteID string
}

// RateLimitEvent is a rate-limit timestamp persisted atomically with an outgoing message.
type RateLimitEvent struct {
	AccountID int64
	Bucket    string
	TS        int64
}

// InsertOutgoingMessage atomically inserts an outgoing message (including queued_until),
// updates the chat summary (optionally clearing draft), inserts an outbox row when outbox != nil,
// and persists any rate-limit events, all in a single SQLite transaction.
func (s *Store) InsertOutgoingMessage(ctx context.Context, m Message, queuedUntil int64, clearDraft bool, outbox *OutboxItem, rateEvents ...RateLimitEvent) (int64, error) {
	if m.Kind == "" {
		m.Kind = "text"
	}
	if m.Status == "" {
		m.Status = "sending"
	}
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	var id int64
	if s.stmtInsertOutgoingMsg != nil {
		st := tx.StmtContext(ctx, s.stmtInsertOutgoingMsg)
		defer st.Close()
		err = st.QueryRowContext(ctx,
			s.lastRemoved.Load(), m.ChatID, nullable(m.RemoteID), m.SenderID, m.SenderName, m.TS, m.Kind, m.Body, nullable(m.ReplyTo), m.Status, queuedUntil).Scan(&id)
	} else {
		err = tx.QueryRowContext(ctx, sqlInsertOutgoingMsg,
			s.lastRemoved.Load(), m.ChatID, nullable(m.RemoteID), m.SenderID, m.SenderName, m.TS, m.Kind, m.Body, nullable(m.ReplyTo), m.Status, queuedUntil).Scan(&id)
	}
	if err != nil {
		return 0, err
	}
	preview := previewOf(m)
	if clearDraft {
		if s.stmtChatFromMeClearDraft != nil {
			st := tx.StmtContext(ctx, s.stmtChatFromMeClearDraft)
			defer st.Close()
			_, err = st.ExecContext(ctx, m.TS, m.TS, preview, m.ChatID)
		} else {
			_, err = tx.ExecContext(ctx, sqlChatFromMeClearDraft, m.TS, m.TS, preview, m.ChatID)
		}
	} else if s.stmtChatFromMe != nil {
		st := tx.StmtContext(ctx, s.stmtChatFromMe)
		defer st.Close()
		_, err = st.ExecContext(ctx, m.TS, m.TS, preview, m.ChatID)
	} else {
		_, err = tx.ExecContext(ctx, sqlChatFromMe, m.TS, m.TS, preview, m.ChatID)
	}
	if err != nil {
		return 0, err
	}
	if outbox != nil {
		outbox.MessageID = id
		if s.stmtPutOutbox != nil {
			st := tx.StmtContext(ctx, s.stmtPutOutbox)
			defer st.Close()
			_, err = st.ExecContext(ctx, id, outbox.AccountID, outbox.NotBefore, outbox.Attempts, outbox.Payload)
		} else {
			_, err = tx.ExecContext(ctx, sqlPutOutbox, id, outbox.AccountID, outbox.NotBefore, outbox.Attempts, outbox.Payload)
		}
		if err != nil {
			return 0, err
		}
	}
	if len(rateEvents) > 0 {
		var rateStmt *sql.Stmt
		if s.stmtInsertRateEvent != nil {
			rateStmt = tx.StmtContext(ctx, s.stmtInsertRateEvent)
			defer rateStmt.Close()
		}
		for _, ev := range rateEvents {
			if rateStmt != nil {
				_, err = rateStmt.ExecContext(ctx, ev.AccountID, ev.Bucket, ev.TS)
			} else {
				_, err = tx.ExecContext(ctx, sqlInsertRateEvent, ev.AccountID, ev.Bucket, ev.TS)
			}
			if err != nil {
				return 0, err
			}
		}
	}
	return id, tx.Commit()
}

// MarkSentAndDeleteOutbox atomically marks a message as sent and removes its outbox row
// in a single transaction, falling back to an empty remote_id if a duplicate constraint fires.
func (s *Store) MarkSentAndDeleteOutbox(ctx context.Context, messageID int64, remoteID string) error {
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if s.stmtMarkSent != nil {
		st := tx.StmtContext(ctx, s.stmtMarkSent)
		defer st.Close()
		_, err = st.ExecContext(ctx, nullable(remoteID), messageID)
	} else {
		_, err = tx.ExecContext(ctx, sqlMarkSent, nullable(remoteID), messageID)
	}
	if err != nil {
		if remoteID != "" && (strings.Contains(err.Error(), "UNIQUE") || strings.Contains(err.Error(), "constraint")) {
			if _, err2 := tx.ExecContext(ctx, `
				UPDATE messages SET status = 'sent', error = '', queued_until = 0 WHERE id = ?`, messageID); err2 != nil {
				return err2
			}
		} else {
			return err
		}
	}
	if s.stmtDeleteOutbox != nil {
		st := tx.StmtContext(ctx, s.stmtDeleteOutbox)
		defer st.Close()
		_, err = st.ExecContext(ctx, messageID)
	} else {
		_, err = tx.ExecContext(ctx, sqlDeleteOutbox, messageID)
	}
	if err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) PutOutbox(ctx context.Context, it OutboxItem) error {
	if s.stmtPutOutbox != nil {
		_, err := s.stmtPutOutbox.ExecContext(ctx, it.MessageID, it.AccountID, it.NotBefore, it.Attempts, it.Payload)
		return err
	}
	_, err := s.DB.ExecContext(ctx, sqlPutOutbox, it.MessageID, it.AccountID, it.NotBefore, it.Attempts, it.Payload)
	return err
}

func (s *Store) DeleteOutbox(ctx context.Context, messageID int64) error {
	if s.stmtDeleteOutbox != nil {
		_, err := s.stmtDeleteOutbox.ExecContext(ctx, messageID)
		return err
	}
	_, err := s.DB.ExecContext(ctx, sqlDeleteOutbox, messageID)
	return err
}

func (s *Store) Outbox(ctx context.Context) ([]OutboxItem, error) {
	rows, err := s.Reader().QueryContext(ctx, `SELECT message_id, account_id, not_before, attempts, payload FROM outbox ORDER BY not_before, message_id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []OutboxItem
	for rows.Next() {
		var it OutboxItem
		if err := rows.Scan(&it.MessageID, &it.AccountID, &it.NotBefore, &it.Attempts, &it.Payload); err != nil {
			return nil, err
		}
		out = append(out, it)
	}
	return out, rows.Err()
}

// ---- settings & sync state ----

func (s *Store) Setting(ctx context.Context, key string) (string, bool, error) {
	var v string
	err := s.Reader().QueryRowContext(ctx, `SELECT value FROM settings WHERE key = ?`, key).Scan(&v)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	return v, err == nil, err
}

func (s *Store) SetSetting(ctx context.Context, key, value string) error {
	_, err := s.DB.ExecContext(ctx, `INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value`, key, value)
	if err == nil && key == "chat.unarchiveOnNew" {
		s.unarchiveOnNew.Store(value == "1")
	}
	return err
}

func (s *Store) SyncState(ctx context.Context, accountID int64, key string) (string, error) {
	var v string
	err := s.Reader().QueryRowContext(ctx, `SELECT value FROM sync_state WHERE account_id = ? AND key = ?`, accountID, key).Scan(&v)
	if errors.Is(err, sql.ErrNoRows) {
		return "", nil
	}
	return v, err
}

func (s *Store) SetSyncState(ctx context.Context, accountID int64, key, value string) error {
	_, err := s.DB.ExecContext(ctx, `INSERT INTO sync_state (account_id, key, value) VALUES (?, ?, ?) ON CONFLICT (account_id, key) DO UPDATE SET value = excluded.value`, accountID, key, value)
	return err
}

// ClaimSyncLock takes a named lock that survives only as a committed row, so the database stays
// usable while the holder does slow work (a Fanvue sign-in refresh). A second claim fails until
// release or until ttl has passed (a crashed holder must not block forever).
func (s *Store) ClaimSyncLock(ctx context.Context, accountID int64, key string, ttl time.Duration) (release func(), ok bool, err error) {
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return nil, false, err
	}
	defer func() {
		if err != nil {
			_ = tx.Rollback()
		}
	}()
	var v string
	qerr := tx.QueryRowContext(ctx, `SELECT value FROM sync_state WHERE account_id = ? AND key = ?`, accountID, key).Scan(&v)
	if errors.Is(qerr, sql.ErrNoRows) {
		qerr = nil
	}
	if qerr != nil {
		err = qerr
		return nil, false, err
	}
	now := time.Now().UnixMilli()
	if ms, perr := strconv.ParseInt(v, 10, 64); perr == nil && ms > 0 && now-ms < ttl.Milliseconds() {
		err = tx.Rollback()
		return nil, false, err
	}
	stamp := strconv.FormatInt(now, 10)
	if _, err = tx.ExecContext(ctx, `INSERT INTO sync_state (account_id, key, value) VALUES (?, ?, ?) ON CONFLICT (account_id, key) DO UPDATE SET value = excluded.value`, accountID, key, stamp); err != nil {
		return nil, false, err
	}
	if err = tx.Commit(); err != nil {
		return nil, false, err
	}
	return func() {
		_, _ = s.DB.ExecContext(context.Background(), `UPDATE sync_state SET value = '' WHERE account_id = ? AND key = ? AND value = ?`, accountID, key, stamp)
	}, true, nil
}

// ---- reactions ----

type Reaction struct {
	Key    string `json:"key"`
	Sender string `json:"sender"`
	FromMe bool   `json:"from_me"`
}

// ApplyReaction adds (or removes) one sender's reaction on a message identified by its remote id.
// Each sender keeps at most one reaction per message, like every major network.
func (s *Store) ApplyReaction(ctx context.Context, chatID int64, targetRemoteID string, r Reaction, remove bool) (bool, error) {
	var id int64
	var raw string
	err := s.DB.QueryRowContext(ctx, `SELECT id, reactions FROM messages WHERE chat_id = ? AND remote_id = ?`, chatID, targetRemoteID).Scan(&id, &raw)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	var list []Reaction
	_ = json.Unmarshal([]byte(raw), &list)
	kept := list[:0]
	for _, x := range list {
		if x.Sender != r.Sender || x.FromMe != r.FromMe {
			kept = append(kept, x)
		}
	}
	if !remove {
		kept = append(kept, r)
	}
	b, _ := json.Marshal(kept)
	_, err = s.DB.ExecContext(ctx, `UPDATE messages SET reactions = ? WHERE id = ?`, string(b), id)
	return err == nil, err
}

// MergeChats moves every message of chat `from` into chat `into` (same person seen under two ids),
// keeps the newer summary, adds unread counts, and deletes `from`.
func (s *Store) MergeChats(ctx context.Context, from, into int64) error {
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	steps := []string{
		`UPDATE OR IGNORE messages SET chat_id = ? WHERE chat_id = ?`,
		`DELETE FROM messages WHERE chat_id = ?`, // leftovers were duplicates already in `into`
	}
	if _, err := tx.ExecContext(ctx, steps[0], into, from); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, steps[1], from); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `
		UPDATE chats SET
			unread = unread + (SELECT unread FROM chats WHERE id = ?),
			last_ts = (SELECT IFNULL(MAX(ts), 0) FROM messages WHERE chat_id = ?),
			last_preview = IFNULL((SELECT body FROM messages WHERE chat_id = ? ORDER BY ts DESC, id DESC LIMIT 1), last_preview),
			last_from_me = IFNULL((SELECT is_from_me FROM messages WHERE chat_id = ? ORDER BY ts DESC, id DESC LIMIT 1), last_from_me),
			pinned = MAX(pinned, (SELECT pinned FROM chats WHERE id = ?)),
			mail_flags = mail_flags | (SELECT mail_flags FROM chats WHERE id = ?),
			draft = CASE WHEN draft = '' THEN (SELECT draft FROM chats WHERE id = ?) ELSE draft END
		WHERE id = ?`, from, into, into, into, from, from, from, into); err != nil {
		return err
	}
	if txHasTable(ctx, tx, "ai_feedback") {
		if _, err := tx.ExecContext(ctx, `UPDATE ai_feedback SET chat_id = ? WHERE chat_id = ?`, into, from); err != nil {
			return err
		}
	}
	if txHasTable(ctx, tx, "ai_drafts") {
		if _, err := tx.ExecContext(ctx, `DELETE FROM ai_drafts WHERE chat_id = ?`, from); err != nil {
			return err
		}
	}
	if _, err := tx.ExecContext(ctx, `DELETE FROM chats WHERE id = ?`, from); err != nil {
		return err
	}
	return tx.Commit()
}

func txHasTable(ctx context.Context, tx *sql.Tx, name string) bool {
	var ok int
	return tx.QueryRowContext(ctx, `SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?`, name).Scan(&ok) == nil
}
