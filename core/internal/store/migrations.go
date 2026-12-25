package store

import (
	"database/sql"
	"fmt"
)

// migrations[i] upgrades user_version i+1 → i+2. Version 1 is schema.sql.
var migrations = []string{
	// v2: mail (Gmail + IMAP)
	`ALTER TABLE mail_meta ADD COLUMN rfc_id TEXT NOT NULL DEFAULT '';
	 ALTER TABLE mail_meta ADD COLUMN refs TEXT NOT NULL DEFAULT '';
	 ALTER TABLE mail_meta ADD COLUMN bcc_addrs TEXT NOT NULL DEFAULT '[]';
	 ALTER TABLE mail_meta ADD COLUMN reply_to_addr TEXT NOT NULL DEFAULT '';
	 CREATE TABLE IF NOT EXISTS mail_bodies (
	     message_id  INTEGER PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,
	     text        TEXT NOT NULL DEFAULT '',
	     html        TEXT NOT NULL DEFAULT '',
	     attachments TEXT NOT NULL DEFAULT '[]'
	 );
	 CREATE TABLE IF NOT EXISTS secrets (
	     account_id INTEGER NOT NULL,
	     key        TEXT    NOT NULL,
	     value      TEXT    NOT NULL,
	     PRIMARY KEY (account_id, key)
	 );
	 CREATE INDEX IF NOT EXISTS messages_remote_lookup ON messages (remote_id);`,
	// v3: composite indexes for hot chat/message queries + planner statistics
	`DROP INDEX IF EXISTS chats_inbox;
	 DROP INDEX IF EXISTS chats_list_idx;
	 DROP INDEX IF EXISTS chats_unread_idx;
	 DROP INDEX IF EXISTS chats_space_idx;
	 DROP INDEX IF EXISTS messages_timeline;
	 DROP INDEX IF EXISTS messages_chat_from_ts_idx;
	 CREATE INDEX IF NOT EXISTS chats_list_idx ON chats (archived, pinned DESC, low_priority ASC, last_ts DESC, kind);
	 CREATE INDEX IF NOT EXISTS chats_unread_partial ON chats (archived, account_id, kind, low_priority, muted_until, snooze_until, space_override) WHERE archived = 0 AND (unread > 0 OR marked_unread = 1);
	 CREATE INDEX IF NOT EXISTS messages_chat_ts_id_idx ON messages (chat_id, ts DESC, id DESC);
	 ANALYZE;`,
	// v4: a picture, video or file with a caption was filed as plain text, and the chat only looks for
	// files on messages that aren't: it showed the caption and no file. File them as what they are.
	`UPDATE messages SET kind = (
	     SELECT CASE WHEN a.mime LIKE 'image/gif%' THEN 'gif' WHEN a.mime LIKE 'image/%' THEN 'image' WHEN a.mime LIKE 'video/%' THEN 'video'
	                 WHEN a.mime LIKE 'audio/%' THEN 'audio' ELSE 'file' END
	     FROM attachments a WHERE a.message_id = messages.id ORDER BY a.id LIMIT 1)
	 WHERE kind = 'text' AND id IN (SELECT message_id FROM attachments);`,
	// v5: per-tab isolated WireGuard tunnels (config stored encrypted inside SQLCipher).
	`CREATE TABLE IF NOT EXISTS vpn_tunnels (
	     id         TEXT PRIMARY KEY,
	     name       TEXT NOT NULL,
	     config     TEXT NOT NULL,
	     endpoint   TEXT NOT NULL DEFAULT '',
	     public_key TEXT NOT NULL DEFAULT '',
	     created_at INTEGER NOT NULL
	 );`,
	// v6: denormalized mail_flags bitmask on chats (1=DRAFT, 2=SENT, 4=SPAM, 8=TRASH, 16=INBOX)
	// kept in sync by triggers on mail_meta/messages, plus composite indexes for per-account and mail folder queries.
	// Note: the mail_flags column itself is ensured idempotently in migrate() before running this SQL.
	`UPDATE chats SET mail_flags = COALESCE((
	     SELECT
	         MAX(CASE WHEN mm.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END) |
	         MAX(CASE WHEN mm.labels LIKE '%"SENT"%'  THEN 2 ELSE 0 END) |
	         MAX(CASE WHEN mm.labels LIKE '%"SPAM"%'  THEN 4 ELSE 0 END) |
	         MAX(CASE WHEN mm.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END) |
	         MAX(CASE WHEN mm.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END)
	     FROM messages m JOIN mail_meta mm ON mm.message_id = m.id
	     WHERE m.chat_id = chats.id
	 ), 0)
	 WHERE kind = 'mail_thread';
	 CREATE TRIGGER IF NOT EXISTS mail_meta_ai AFTER INSERT ON mail_meta BEGIN
	     UPDATE chats SET mail_flags = mail_flags
	         | (CASE WHEN new.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END)
	         | (CASE WHEN new.labels LIKE '%"SENT"%'  THEN 2 ELSE 0 END)
	         | (CASE WHEN new.labels LIKE '%"SPAM"%'  THEN 4 ELSE 0 END)
	         | (CASE WHEN new.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END)
	         | (CASE WHEN new.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END)
	     WHERE id = (SELECT chat_id FROM messages WHERE id = new.message_id) AND kind = 'mail_thread';
	 END;
	 CREATE TRIGGER IF NOT EXISTS mail_meta_au AFTER UPDATE OF labels ON mail_meta WHEN new.labels != old.labels BEGIN
	     UPDATE chats SET mail_flags = COALESCE((
	         SELECT
	             MAX(CASE WHEN mm.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"SENT"%'  THEN 2 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"SPAM"%'  THEN 4 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END)
	         FROM messages m JOIN mail_meta mm ON mm.message_id = m.id
	         WHERE m.chat_id = chats.id
	     ), 0)
	     WHERE id = (SELECT chat_id FROM messages WHERE id = new.message_id) AND kind = 'mail_thread';
	 END;
	 CREATE TRIGGER IF NOT EXISTS mail_meta_ad AFTER DELETE ON mail_meta BEGIN
	     UPDATE chats SET mail_flags = COALESCE((
	         SELECT
	             MAX(CASE WHEN mm.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"SENT"%'  THEN 2 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"SPAM"%'  THEN 4 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END)
	         FROM messages m JOIN mail_meta mm ON mm.message_id = m.id
	         WHERE m.chat_id = chats.id
	     ), 0)
	     WHERE id = (SELECT chat_id FROM messages WHERE id = old.message_id) AND kind = 'mail_thread';
	 END;
	 CREATE TRIGGER IF NOT EXISTS messages_ad_mail AFTER DELETE ON messages WHEN old.kind = 'email' BEGIN
	     UPDATE chats SET mail_flags = COALESCE((
	         SELECT
	             MAX(CASE WHEN mm.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"SENT"%'  THEN 2 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"SPAM"%'  THEN 4 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END)
	         FROM messages m JOIN mail_meta mm ON mm.message_id = m.id
	         WHERE m.chat_id = old.chat_id
	     ), 0)
	     WHERE id = old.chat_id AND kind = 'mail_thread';
	 END;
	 CREATE INDEX IF NOT EXISTS chats_account_list_idx ON chats (account_id, archived, pinned DESC, low_priority ASC, last_ts DESC);
	 CREATE INDEX IF NOT EXISTS chats_mail_list_idx ON chats (pinned DESC, low_priority ASC, last_ts DESC, mail_flags, snooze_until, account_id) WHERE kind = 'mail_thread';
	 CREATE INDEX IF NOT EXISTS chats_account_mail_idx ON chats (account_id, pinned DESC, low_priority ASC, last_ts DESC, mail_flags, snooze_until) WHERE kind = 'mail_thread';
	 CREATE INDEX IF NOT EXISTS chats_archive_clean_idx ON chats (archived, pinned DESC, low_priority ASC, last_ts DESC, snooze_until, account_id) WHERE archived = 1 AND (mail_flags & 12) = 0;
	 CREATE INDEX IF NOT EXISTS chats_mail_archive_idx ON chats (kind, archived, pinned DESC, low_priority ASC, last_ts DESC, snooze_until, account_id) WHERE kind = 'mail_thread' AND archived = 1 AND (mail_flags & 12) = 0;
	 CREATE INDEX IF NOT EXISTS chats_mail_draft_idx ON chats (kind, pinned DESC, low_priority ASC, last_ts DESC, snooze_until, account_id) WHERE kind = 'mail_thread' AND (mail_flags & 1) != 0;
	 CREATE INDEX IF NOT EXISTS chats_mail_sent_idx ON chats (kind, pinned DESC, low_priority ASC, last_ts DESC, snooze_until, account_id) WHERE kind = 'mail_thread' AND (mail_flags & 2) != 0;
	 CREATE INDEX IF NOT EXISTS chats_mail_spam_idx ON chats (kind, pinned DESC, low_priority ASC, last_ts DESC, snooze_until, account_id) WHERE kind = 'mail_thread' AND (mail_flags & 4) != 0;
	 CREATE INDEX IF NOT EXISTS chats_mail_trash_idx ON chats (kind, pinned DESC, low_priority ASC, last_ts DESC, snooze_until, account_id) WHERE kind = 'mail_thread' AND (mail_flags & 8) != 0;
	 ANALYZE;`,
	// v7: split mail_meta_au into O(1) bit-addition vs guarded bit-removal triggers so frequent
	// non-folder label writes (UNREAD, STARRED, CATEGORY_*) skip the UPDATE chats and thread-wide
	// message scan (SQLite still evaluates the WHEN predicates, ~66–78 µs vs full thread recompute),
	// and pure folder-bit additions update chats in O(1) without scanning messages.
	`DROP TRIGGER IF EXISTS mail_meta_au;
	 DROP TRIGGER IF EXISTS mail_meta_ad;
	 CREATE TRIGGER IF NOT EXISTS mail_meta_au_add AFTER UPDATE OF labels ON mail_meta
	 WHEN (
	     ((CASE WHEN new.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END)
	      | (CASE WHEN new.labels LIKE '%"SENT"%' THEN 2 ELSE 0 END)
	      | (CASE WHEN new.labels LIKE '%"SPAM"%' THEN 4 ELSE 0 END)
	      | (CASE WHEN new.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END)
	      | (CASE WHEN new.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END))
	     & ~((CASE WHEN old.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END)
	      | (CASE WHEN old.labels LIKE '%"SENT"%' THEN 2 ELSE 0 END)
	      | (CASE WHEN old.labels LIKE '%"SPAM"%' THEN 4 ELSE 0 END)
	      | (CASE WHEN old.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END)
	      | (CASE WHEN old.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END))
	 ) != 0 AND (
	     ((CASE WHEN old.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END)
	      | (CASE WHEN old.labels LIKE '%"SENT"%' THEN 2 ELSE 0 END)
	      | (CASE WHEN old.labels LIKE '%"SPAM"%' THEN 4 ELSE 0 END)
	      | (CASE WHEN old.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END)
	      | (CASE WHEN old.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END))
	     & ~((CASE WHEN new.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END)
	      | (CASE WHEN new.labels LIKE '%"SENT"%' THEN 2 ELSE 0 END)
	      | (CASE WHEN new.labels LIKE '%"SPAM"%' THEN 4 ELSE 0 END)
	      | (CASE WHEN new.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END)
	      | (CASE WHEN new.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END))
	 ) = 0
	 BEGIN
	     UPDATE chats SET mail_flags = mail_flags
	         | (CASE WHEN new.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END)
	         | (CASE WHEN new.labels LIKE '%"SENT"%'  THEN 2 ELSE 0 END)
	         | (CASE WHEN new.labels LIKE '%"SPAM"%'  THEN 4 ELSE 0 END)
	         | (CASE WHEN new.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END)
	         | (CASE WHEN new.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END)
	     WHERE id = (SELECT chat_id FROM messages WHERE id = new.message_id) AND kind = 'mail_thread';
	 END;
	 CREATE TRIGGER IF NOT EXISTS mail_meta_au_remove AFTER UPDATE OF labels ON mail_meta
	 WHEN (
	     ((CASE WHEN old.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END)
	      | (CASE WHEN old.labels LIKE '%"SENT"%' THEN 2 ELSE 0 END)
	      | (CASE WHEN old.labels LIKE '%"SPAM"%' THEN 4 ELSE 0 END)
	      | (CASE WHEN old.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END)
	      | (CASE WHEN old.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END))
	     & ~((CASE WHEN new.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END)
	      | (CASE WHEN new.labels LIKE '%"SENT"%' THEN 2 ELSE 0 END)
	      | (CASE WHEN new.labels LIKE '%"SPAM"%' THEN 4 ELSE 0 END)
	      | (CASE WHEN new.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END)
	      | (CASE WHEN new.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END))
	 ) != 0
	 BEGIN
	     UPDATE chats SET mail_flags = COALESCE((
	         SELECT
	             MAX(CASE WHEN mm.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"SENT"%'  THEN 2 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"SPAM"%'  THEN 4 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END)
	         FROM messages m JOIN mail_meta mm ON mm.message_id = m.id
	         WHERE m.chat_id = chats.id
	     ), 0)
	     WHERE id = (SELECT chat_id FROM messages WHERE id = new.message_id) AND kind = 'mail_thread';
	 END;
	 CREATE TRIGGER IF NOT EXISTS mail_meta_ad AFTER DELETE ON mail_meta
	 WHEN (
	     (CASE WHEN old.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END)
	     | (CASE WHEN old.labels LIKE '%"SENT"%' THEN 2 ELSE 0 END)
	     | (CASE WHEN old.labels LIKE '%"SPAM"%' THEN 4 ELSE 0 END)
	     | (CASE WHEN old.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END)
	     | (CASE WHEN old.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END)
	 ) != 0
	 BEGIN
	     UPDATE chats SET mail_flags = COALESCE((
	         SELECT
	             MAX(CASE WHEN mm.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"SENT"%'  THEN 2 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"SPAM"%'  THEN 4 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END) |
	             MAX(CASE WHEN mm.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END)
	         FROM messages m JOIN mail_meta mm ON mm.message_id = m.id
	         WHERE m.chat_id = chats.id
	     ), 0)
	     WHERE id = (SELECT chat_id FROM messages WHERE id = old.message_id) AND kind = 'mail_thread';
	 END;`,
}

func migrate(db *sql.DB) (bool, error) {
	var v int
	if err := db.QueryRow(`PRAGMA user_version`).Scan(&v); err != nil {
		return false, err
	}
	if v == 0 {
		v = 1
		if _, err := db.Exec(`PRAGMA user_version = 1`); err != nil {
			return false, err
		}
	}
	migrated := false
	for v-1 < len(migrations) {
		tx, err := db.Begin()
		if err != nil {
			return migrated, err
		}
		if v+1 == 6 {
			if err := ensureColumn(tx, "chats", "mail_flags", "INTEGER NOT NULL DEFAULT 0"); err != nil {
				tx.Rollback()
				return migrated, fmt.Errorf("migration %d: %w", v+1, err)
			}
		}
		if _, err := tx.Exec(migrations[v-1]); err != nil {
			tx.Rollback()
			return migrated, fmt.Errorf("migration %d: %w", v+1, err)
		}
		if _, err := tx.Exec(fmt.Sprintf(`PRAGMA user_version = %d`, v+1)); err != nil {
			tx.Rollback()
			return migrated, err
		}
		if err := tx.Commit(); err != nil {
			return migrated, err
		}
		migrated = true
		v++
	}
	return migrated, nil
}

func ensureColumn(tx *sql.Tx, table, column, def string) error {
	rows, err := tx.Query(`PRAGMA table_info(` + table + `)`)
	if err != nil {
		return err
	}
	found := false
	for rows.Next() {
		var cid int
		var name, ctype string
		var notnull int
		var dflt sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err == nil && name == column {
			found = true
		}
	}
	if err := rows.Close(); err != nil {
		return err
	}
	if found {
		return nil
	}
	_, err = tx.Exec(`ALTER TABLE ` + table + ` ADD COLUMN ` + column + ` ` + def)
	return err
}
