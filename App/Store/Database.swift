import CSQLCipher
import Foundation

/// Read-only SQLCipher connection to the core's database.
/// The UI only ever queries the rows it is about to show, so memory stays flat no matter how much history you have.
/// All SQLite access is serialized onto a single dedicated read queue so queries can run off MainActor
/// without opening a second SQLCipher connection (zero extra RAM).
final class Database: @unchecked Sendable {
    private static let maxCachedStatements = 128
    private static let queueSpecificKey = DispatchSpecificKey<UInt8>()

    private let queue: DispatchQueue
    private var db: OpaquePointer?
    private var stmts: [String: OpaquePointer] = [:]
    private var stmtOrder: [String] = []
    private var loggedLegacyFallback = false
    private let flagLock = NSLock()
    private var _hasMailFlags = false

    /// Thread-safe snapshot of whether `chats.mail_flags` exists (updated on `queue` at open / schema refresh).
    var hasMailFlags: Bool {
        flagLock.lock()
        defer { flagLock.unlock() }
        return _hasMailFlags
    }

    private func setHasMailFlags(_ value: Bool) {
        flagLock.lock()
        _hasMailFlags = value
        flagLock.unlock()
    }

    init(url: URL, key: Data) throws {
        let q = DispatchQueue(label: "local.frequency.db.read", qos: .userInitiated)
        q.setSpecific(key: Self.queueSpecificKey, value: 1)
        self.queue = q

        let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK else { throw DBError.open(rc) }
        // Disable per-page mlock/memset_s before key setup (matching Go core).
        try execUnlocked("PRAGMA cipher_memory_security = OFF")
        // Same key form as the core (SQLCipher `hexkey`: the 32 Keychain bytes, stretched with PBKDF2).
        try execUnlocked("PRAGMA hexkey = '\(key.hex)'")
        try execUnlocked("PRAGMA query_only = 1")
        try execUnlocked("PRAGMA cache_size = -4096")
        try execUnlocked("PRAGMA temp_store = MEMORY")
        try execUnlocked("PRAGMA busy_timeout = 3000")
        // Single startup query verifies the encryption key (fails loudly on wrong key) and reads schema flags.
        let cols = try queryUnlocked("PRAGMA table_info(chats)", cache: false) { $0.string(1) }
        self.setHasMailFlags(cols.contains("mail_flags"))
    }

    /// Opens the encrypted SQLCipher database off the main thread so PBKDF2 key derivation never stalls launch.
    static func openAsync(url: URL, key: Data) async throws -> Database {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    cont.resume(returning: try Database(url: url, key: key))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    deinit {
        for (_, s) in stmts { sqlite3_finalize(s) }
        sqlite3_close(db)
    }

    /// Runs a read closure asynchronously on the database's serial queue so MainActor stays responsive.
    func read<T: Sendable>(_ work: @escaping @Sendable (Database) -> T) async -> T {
        await withCheckedContinuation { cont in
            queue.async { [self] in
                cont.resume(returning: work(self))
            }
        }
    }

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    }

    /// Runs a read closure asynchronously on the serial queue, skipping SQLite immediately (0 µs)
    /// if the caller's Task was already cancelled while queued (prevents stale searches from starving UI reads).
    func readIfNotCancelled<T: Sendable>(_ work: @escaping @Sendable (Database) -> T) async -> T? {
        if Task.isCancelled { return nil }
        let flag = CancellationFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                queue.async { [self] in
                    if flag.isCancelled {
                        cont.resume(returning: nil)
                        return
                    }
                    cont.resume(returning: work(self))
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    /// Re-checks whether `chats.mail_flags` exists (e.g. after core finishes migrating an older database).
    @discardableResult
    func refreshSchemaFlags() -> Bool {
        onQueue {
            let cols = (try? queryUnlocked("PRAGMA table_info(chats)", cache: false) { $0.string(1) }) ?? []
            let present = cols.contains("mail_flags")
            self.setHasMailFlags(present)
            return present
        }
    }

    /// Releases unused SQLCipher page cache back to macOS (called on background / memory pressure).
    func releaseMemory() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if let db = self.db {
                    sqlite3_db_release_memory(db)
                }
                cont.resume()
            }
        }
    }

    /// Logs once when an older pre-v6 database falls back to label-LIKE mail queries.
    func noteLegacyMailFallbackIfNeeded() {
        onQueue {
            guard !loggedLegacyFallback else { return }
            loggedLegacyFallback = true
            AppLog.write("db: mail_flags column absent — using legacy label query fallback")
        }
    }

    /// Executes a query and logs any SQLite error to app.log instead of swallowing failures silently.
    func queryLogged<T>(_ label: String, _ sql: String, _ args: [Any?] = [], cache: Bool = true, map: (Row) -> T) -> [T] {
        do {
            return try query(sql, args, cache: cache, map: map)
        } catch {
            AppLog.write("db: \(label) failed — \(error)")
            return []
        }
    }

    private func onQueue<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: Self.queueSpecificKey) != nil {
            return try body()
        }
        return try queue.sync(execute: body)
    }

    func exec(_ sql: String) throws {
        try onQueue { try execUnlocked(sql) }
    }

    private func execUnlocked(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "?"
            sqlite3_free(err)
            throw DBError.sql(msg)
        }
    }

    /// Runs a prepared statement (`cache: false` for dynamic `IN (...)` lists). `bind` values: Int64, Int, String, Double, nil.
    func query<T>(_ sql: String, _ args: [Any?] = [], cache: Bool = true, map: (Row) -> T) throws -> [T] {
        try onQueue { try queryUnlocked(sql, args, cache: cache, map: map) }
    }

    private func queryUnlocked<T>(_ sql: String, _ args: [Any?] = [], cache: Bool = true, map: (Row) -> T) throws -> [T] {
        let st: OpaquePointer
        if cache {
            st = try prepared(sql)
        } else {
            var tmp: OpaquePointer?
            guard sqlite3_prepare_v3(db, sql, -1, 0, &tmp, nil) == SQLITE_OK, let tmp else {
                throw DBError.sql(String(cString: sqlite3_errmsg(db)))
            }
            st = tmp
        }
        defer {
            if cache {
                sqlite3_reset(st)
                sqlite3_clear_bindings(st)
            } else {
                sqlite3_finalize(st)
            }
        }
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case let v as Int64: sqlite3_bind_int64(st, idx, v)
            case let v as Int: sqlite3_bind_int64(st, idx, Int64(v))
            case let v as Bool: sqlite3_bind_int64(st, idx, v ? 1 : 0)
            case let v as Double: sqlite3_bind_double(st, idx, v)
            case let v as String: sqlite3_bind_text(st, idx, v, -1, SQLITE_TRANSIENT)
            default: sqlite3_bind_null(st, idx)
            }
        }
        var out: [T] = []
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_ROW {
                out.append(map(Row(st: st)))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw DBError.sql(String(cString: sqlite3_errmsg(db)))
            }
        }
        return out
    }

    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let s = stmts[sql] { return s }
        var st: OpaquePointer?
        guard sqlite3_prepare_v3(db, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &st, nil) == SQLITE_OK, let st else {
            throw DBError.sql(String(cString: sqlite3_errmsg(db)))
        }
        if stmts.count >= Self.maxCachedStatements, !stmtOrder.isEmpty {
            let oldest = stmtOrder.removeFirst()
            if let oldStmt = stmts.removeValue(forKey: oldest) {
                sqlite3_finalize(oldStmt)
            }
        }
        stmts[sql] = st
        stmtOrder.append(sql)
        return st
    }

    struct Row {
        let st: OpaquePointer
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(st, i) }
        func bool(_ i: Int32) -> Bool { sqlite3_column_int64(st, i) != 0 }
        func string(_ i: Int32) -> String {
            guard let c = sqlite3_column_text(st, i) else { return "" }
            return String(cString: c)
        }
        func optString(_ i: Int32) -> String? {
            sqlite3_column_type(st, i) == SQLITE_NULL ? nil : string(i)
        }
        /// Returns UTF-8 JSON bytes only when non-empty (skips NULL, `""`, and `"[]"` with zero allocations).
        func jsonData(_ i: Int32) -> Data? {
            guard let ptr = sqlite3_column_text(st, i) else { return nil }
            let len = Int(sqlite3_column_bytes(st, i))
            guard len > 2 else { return nil }
            return Data(bytes: ptr, count: len)
        }
    }

    /// Creates a temporary encrypted SQLCipher fixture (test-app checks only) to verify v6 `mail_flags`,
    /// pre-v6 fallback compatibility, and `openAsync` / `read` MainActor responsiveness end-to-end.
    static func writePerfFixture(url: URL, key: Data, withMailFlags: Bool, threadCount: Int) throws {
        guard AppHome.isTestApp(AppHome.bundleID) else { return }
        var raw: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &raw, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let raw else { throw DBError.open(rc) }
        defer { sqlite3_close(raw) }
        func run(_ sql: String) throws {
            var err: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(raw, sql, nil, nil, &err) != SQLITE_OK {
                let msg = err.map { String(cString: $0) } ?? "?"
                sqlite3_free(err)
                throw DBError.sql(msg)
            }
        }
        try run("PRAGMA hexkey = '\(key.hex)'")
        try run("PRAGMA journal_mode = WAL; PRAGMA synchronous = OFF;")
        let mailFlagsCol = withMailFlags ? ", mail_flags INTEGER NOT NULL DEFAULT 0" : ""
        try run("""
            CREATE TABLE accounts (
                id INTEGER PRIMARY KEY, network TEXT NOT NULL, remote_id TEXT NOT NULL,
                display_name TEXT NOT NULL DEFAULT '', space TEXT NOT NULL DEFAULT 'personal',
                enabled INTEGER NOT NULL DEFAULT 1, state TEXT NOT NULL DEFAULT 'connected',
                state_detail TEXT NOT NULL DEFAULT '', config TEXT NOT NULL DEFAULT '{}', created_at INTEGER NOT NULL
            );
            CREATE TABLE chats (
                id INTEGER PRIMARY KEY, account_id INTEGER NOT NULL, remote_id TEXT NOT NULL,
                kind TEXT NOT NULL DEFAULT 'dm', title TEXT NOT NULL DEFAULT '', avatar_path TEXT,
                last_ts INTEGER NOT NULL DEFAULT 0, last_preview TEXT NOT NULL DEFAULT '',
                last_sender TEXT NOT NULL DEFAULT '', last_from_me INTEGER NOT NULL DEFAULT 0,
                unread INTEGER NOT NULL DEFAULT 0, marked_unread INTEGER NOT NULL DEFAULT 0,
                pinned INTEGER NOT NULL DEFAULT 0, archived INTEGER NOT NULL DEFAULT 0,
                muted_until INTEGER NOT NULL DEFAULT 0, low_priority INTEGER NOT NULL DEFAULT 0,
                snooze_until INTEGER NOT NULL DEFAULT 0, space_override TEXT,
                draft TEXT NOT NULL DEFAULT '', has_contacted INTEGER NOT NULL DEFAULT 0\(mailFlagsCol)
            );
            CREATE TABLE messages (
                id INTEGER PRIMARY KEY, chat_id INTEGER NOT NULL, remote_id TEXT,
                ts INTEGER NOT NULL, kind TEXT NOT NULL DEFAULT 'email', body TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE mail_meta (
                message_id INTEGER PRIMARY KEY, labels TEXT NOT NULL DEFAULT '[]'
            );
            CREATE INDEX chats_list_idx ON chats (archived, pinned DESC, low_priority ASC, last_ts DESC, kind);
            CREATE INDEX messages_chat_ts_id_idx ON messages (chat_id, ts DESC, id DESC);
            INSERT INTO accounts (id, network, remote_id, display_name, created_at) VALUES (1, 'gmail', 'bench@example.com', 'Bench', 1);
            """)
        if withMailFlags {
            try run("""
                CREATE INDEX chats_archive_clean_idx ON chats (archived, pinned DESC, low_priority ASC, last_ts DESC, snooze_until, account_id) WHERE archived = 1 AND (mail_flags & 12) = 0;
                CREATE INDEX chats_mail_archive_idx ON chats (kind, archived, pinned DESC, low_priority ASC, last_ts DESC, snooze_until, account_id) WHERE kind = 'mail_thread' AND archived = 1 AND (mail_flags & 12) = 0;
                CREATE INDEX chats_mail_sent_idx ON chats (kind, pinned DESC, low_priority ASC, last_ts DESC, snooze_until, account_id) WHERE kind = 'mail_thread' AND (mail_flags & 2) != 0;
                """)
        }
        try run("BEGIN")
        var cid: Int64 = 1
        var mid: Int64 = 1
        for i in 0..<threadCount {
            let archived: Int
            let labels: String
            let flags: Int
            switch i % 10 {
            case 0: archived = 0; labels = #"["INBOX"]"#; flags = 16
            case 1: archived = 1; labels = #"["SENT"]"#; flags = 2
            case 2: archived = 1; labels = #"["CATEGORY_UPDATES"]"#; flags = 0
            case 3: archived = 1; labels = #"["TRASH"]"#; flags = 8
            default: archived = 1; labels = #"["SPAM"]"#; flags = 4
            }
            let ts = Int64(1_700_000_000_000 + i)
            if withMailFlags {
                try run("INSERT INTO chats (id, account_id, remote_id, kind, title, last_ts, archived, mail_flags) VALUES (\(cid), 1, 't-\(i)', 'mail_thread', 'Thread \(i)', \(ts), \(archived), \(flags))")
            } else {
                try run("INSERT INTO chats (id, account_id, remote_id, kind, title, last_ts, archived) VALUES (\(cid), 1, 't-\(i)', 'mail_thread', 'Thread \(i)', \(ts), \(archived))")
            }
            for j in 0..<5 {
                try run("INSERT INTO messages (id, chat_id, remote_id, ts, kind, body) VALUES (\(mid), \(cid), 'm-\(i)-\(j)', \(ts + Int64(j)), 'email', 'hello')")
                try run("INSERT INTO mail_meta (message_id, labels) VALUES (\(mid), '\(labels)')")
                mid += 1
            }
            cid += 1
        }
        // The same word index the real library has, so searches here do real work.
        try run("CREATE VIRTUAL TABLE messages_fts USING fts5(body, content='messages', content_rowid='id'); INSERT INTO messages_fts(messages_fts) VALUES ('rebuild');")
        try run("COMMIT; ANALYZE;")
    }
}

enum DBError: Error { case open(Int32), sql(String) }

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
