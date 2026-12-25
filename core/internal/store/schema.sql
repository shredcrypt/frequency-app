-- Frequency message store. All timestamps are Unix milliseconds.
-- The core is the only writer; the Swift UI opens this file read-only.

CREATE TABLE IF NOT EXISTS accounts (
    id            INTEGER PRIMARY KEY,
    network       TEXT    NOT NULL,              -- imessage, gmail, imap, whatsapp, signal, telegram, messenger, linkedin, instagram
    remote_id     TEXT    NOT NULL,              -- e.g. email address, phone number, IG handle
    display_name  TEXT    NOT NULL DEFAULT '',
    space         TEXT    NOT NULL DEFAULT 'personal' CHECK (space IN ('personal','work')),
    enabled       INTEGER NOT NULL DEFAULT 1,
    state         TEXT    NOT NULL DEFAULT 'disconnected', -- connecting, connected, disconnected, needs_login, error
    state_detail  TEXT    NOT NULL DEFAULT '',
    config        TEXT    NOT NULL DEFAULT '{}',  -- non-secret JSON settings
    created_at    INTEGER NOT NULL,
    UNIQUE (network, remote_id)
);

CREATE TABLE IF NOT EXISTS chats (
    id             INTEGER PRIMARY KEY,
    account_id     INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    remote_id      TEXT    NOT NULL,
    kind           TEXT    NOT NULL DEFAULT 'dm',  -- dm, group, channel, mail_thread
    title          TEXT    NOT NULL DEFAULT '',
    avatar_path    TEXT,
    last_ts        INTEGER NOT NULL DEFAULT 0,
    last_preview   TEXT    NOT NULL DEFAULT '',
    last_sender    TEXT    NOT NULL DEFAULT '',
    last_from_me   INTEGER NOT NULL DEFAULT 0,
    unread         INTEGER NOT NULL DEFAULT 0,
    marked_unread  INTEGER NOT NULL DEFAULT 0,
    pinned         INTEGER NOT NULL DEFAULT 0,
    archived       INTEGER NOT NULL DEFAULT 0,
    muted_until    INTEGER NOT NULL DEFAULT 0,     -- -1 = forever
    low_priority   INTEGER NOT NULL DEFAULT 0,
    snooze_until   INTEGER NOT NULL DEFAULT 0,
    space_override TEXT    CHECK (space_override IN ('personal','work')),
    draft          TEXT    NOT NULL DEFAULT '',
    has_contacted  INTEGER NOT NULL DEFAULT 0,     -- we have sent at least once (rate limiter: "new person")
    UNIQUE (account_id, remote_id)
);
CREATE INDEX IF NOT EXISTS chats_list_idx ON chats (archived, pinned DESC, low_priority ASC, last_ts DESC, kind);
CREATE INDEX IF NOT EXISTS chats_unread_partial ON chats (archived, account_id, kind, low_priority, muted_until, snooze_until, space_override) WHERE archived = 0 AND (unread > 0 OR marked_unread = 1);

CREATE TABLE IF NOT EXISTS messages (
    id              INTEGER PRIMARY KEY,
    chat_id         INTEGER NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
    remote_id       TEXT,                          -- NULL until the network confirms an outgoing message
    sender_id       TEXT    NOT NULL DEFAULT '',
    sender_name     TEXT    NOT NULL DEFAULT '',
    is_from_me      INTEGER NOT NULL DEFAULT 0,
    ts              INTEGER NOT NULL,
    edited_ts       INTEGER NOT NULL DEFAULT 0,
    kind            TEXT    NOT NULL DEFAULT 'text', -- text, image, video, audio, file, sticker, system, email
    body            TEXT    NOT NULL DEFAULT '',
    reply_to        TEXT,                          -- remote_id of the replied-to message
    status          TEXT    NOT NULL DEFAULT 'sent', -- queued, sending, sent, delivered, read, failed
    queued_until    INTEGER NOT NULL DEFAULT 0,    -- rate limiter: when a queued message will go out
    reactions       TEXT    NOT NULL DEFAULT '[]', -- JSON [{"key":"❤️","sender":"..","from_me":0}]
    deleted         INTEGER NOT NULL DEFAULT 0,
    error           TEXT    NOT NULL DEFAULT ''
);
CREATE UNIQUE INDEX IF NOT EXISTS messages_remote ON messages (chat_id, remote_id) WHERE remote_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS messages_chat_ts_id_idx ON messages (chat_id, ts DESC, id DESC);
CREATE INDEX IF NOT EXISTS messages_remote_lookup ON messages (remote_id);

CREATE TABLE IF NOT EXISTS attachments (
    id           INTEGER PRIMARY KEY,
    message_id   INTEGER NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
    mime         TEXT    NOT NULL DEFAULT '',
    name         TEXT    NOT NULL DEFAULT '',
    size         INTEGER NOT NULL DEFAULT 0,
    width        INTEGER NOT NULL DEFAULT 0,
    height       INTEGER NOT NULL DEFAULT 0,
    duration_ms  INTEGER NOT NULL DEFAULT 0,
    remote_ref   TEXT    NOT NULL DEFAULT '',     -- connector-specific handle to download lazily
    local_path   TEXT,
    thumb_path   TEXT
);
CREATE INDEX IF NOT EXISTS attachments_msg ON attachments (message_id);

CREATE TABLE IF NOT EXISTS mail_meta (
    message_id   INTEGER PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,
    subject      TEXT NOT NULL DEFAULT '',
    from_addr    TEXT NOT NULL DEFAULT '',
    to_addrs     TEXT NOT NULL DEFAULT '[]',
    cc_addrs     TEXT NOT NULL DEFAULT '[]',
    labels       TEXT NOT NULL DEFAULT '[]',
    snippet      TEXT NOT NULL DEFAULT '',
    html_path    TEXT,
    body_fetched INTEGER NOT NULL DEFAULT 0
);

-- Full-text search across every chat and email.
CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
    body, content='messages', content_rowid='id', tokenize='unicode61 remove_diacritics 2'
);
CREATE TRIGGER IF NOT EXISTS messages_ai AFTER INSERT ON messages BEGIN
    INSERT INTO messages_fts(rowid, body) VALUES (new.id, new.body);
END;
CREATE TRIGGER IF NOT EXISTS messages_ad AFTER DELETE ON messages BEGIN
    INSERT INTO messages_fts(messages_fts, rowid, body) VALUES ('delete', old.id, old.body);
END;
CREATE TRIGGER IF NOT EXISTS messages_au AFTER UPDATE OF body ON messages BEGIN
    INSERT INTO messages_fts(messages_fts, rowid, body) VALUES ('delete', old.id, old.body);
    INSERT INTO messages_fts(rowid, body) VALUES (new.id, new.body);
END;

-- Outgoing messages waiting for the network or the rate limiter.
CREATE TABLE IF NOT EXISTS outbox (
    message_id  INTEGER PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,
    account_id  INTEGER NOT NULL,
    not_before  INTEGER NOT NULL,
    attempts    INTEGER NOT NULL DEFAULT 0,
    payload     TEXT    NOT NULL DEFAULT '{}'
);

-- Rate limiter history, so hourly/daily windows survive restarts.
CREATE TABLE IF NOT EXISTS ratelimit_events (
    account_id INTEGER NOT NULL,
    bucket     TEXT    NOT NULL,
    ts         INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS ratelimit_events_idx ON ratelimit_events (account_id, ts);

CREATE TABLE IF NOT EXISTS settings (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

-- Cursor/sync state per account (e.g. last iMessage ROWID, Gmail historyId).
CREATE TABLE IF NOT EXISTS sync_state (
    account_id INTEGER NOT NULL,
    key        TEXT    NOT NULL,
    value      TEXT    NOT NULL,
    PRIMARY KEY (account_id, key)
);

-- Built-in isolated WireGuard tunnels (stored encrypted in SQLCipher).
CREATE TABLE IF NOT EXISTS vpn_tunnels (
    id         TEXT PRIMARY KEY,
    name       TEXT NOT NULL,
    config     TEXT NOT NULL,
    endpoint   TEXT NOT NULL DEFAULT '',
    public_key TEXT NOT NULL DEFAULT '',
    created_at INTEGER NOT NULL
);
