import Foundation
import SQLite3

/// Local persistence: one SQLite database in the app support folder, on the system's own sqlite3.
/// Config, benchmarks, chats and request history all live here; the old JSON files are imported
/// once and moved aside as `<name>.migrated` backups.
///
/// Every call runs on one serial queue, so the connection never has to be shared; blocking
/// finishes when the caller needs the result, and `runLater`/`kvSetLater` don't.
final class Database {
    static let shared = Database()

    /// The database holds API keys, like the old config.json: the folder is 0700, the file 0600.
    /// Rollback journals briefly exist inside the folder during a write, so the folder mode — not the
    /// file mode — is what keeps a stray journal copy of the keys out of other users' hands.
    static var file: URL { Store.dir.appending(path: "spark-control.sqlite3") }

    private let queue = DispatchQueue(label: "sparkcontrol.database")
    fileprivate var handle: OpaquePointer?
    private var writesSincePrune = 0

    private init() { queue.sync { openAndMigrate() } }

    /// Close and reopen at the current `file`. The self-check points `Store.dir` at a temp folder
    /// and calls this, so tests never touch the real app's data.
    static func reopen() { shared.reopenOnQueue() }

    private func reopenOnQueue() { queue.sync { close(); openAndMigrate() } }

    private func close() {
        if let handle { sqlite3_close_v2(handle) }
        handle = nil
    }

    private func openAndMigrate() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Store.dir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Store.dir.path)
        let fresh = !fm.fileExists(atPath: Self.file.path)
        guard sqlite3_open_v2(Self.file.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              handle != nil else {
            NSLog("Spark Control: couldn't open \(Self.file.path); continuing without local storage")
            return
        }
        if fresh { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.file.path) }
        // synchronous stays at SQLite's default (FULL): one database file now holds everything the
        // old separate .atomic JSON writes protected from each other, and the .migrated backups stop
        // being current after the first launch — a power loss mid-commit must not cost the whole store.
        // journal_mode=DELETE keeps everything in the owner-only folder (no -wal outside it).
        exec("PRAGMA journal_mode=DELETE;")
        exec("""
        CREATE TABLE IF NOT EXISTS kv(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS requests(
            id TEXT PRIMARY KEY, date REAL NOT NULL, method TEXT NOT NULL DEFAULT '',
            path TEXT NOT NULL DEFAULT '', model TEXT NOT NULL DEFAULT '', client TEXT NOT NULL DEFAULT '',
            user_agent TEXT NOT NULL DEFAULT '', thinking TEXT, status INTEGER NOT NULL DEFAULT 0,
            duration REAL NOT NULL DEFAULT 0, prompt INTEGER NOT NULL DEFAULT 0, completion INTEGER NOT NULL DEFAULT 0,
            cached INTEGER NOT NULL DEFAULT 0, reasoning INTEGER NOT NULL DEFAULT 0, cost REAL NOT NULL DEFAULT 0,
            ttft REAL, decode_time REAL, error TEXT, body_size INTEGER NOT NULL DEFAULT 0, body TEXT,
            usage_only INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX IF NOT EXISTS requests_date ON requests(date DESC);
        CREATE TABLE IF NOT EXISTS chats(
            id TEXT PRIMARY KEY, title TEXT NOT NULL DEFAULT 'New Chat', model TEXT NOT NULL DEFAULT '',
            profile TEXT, system TEXT NOT NULL DEFAULT '', updated REAL NOT NULL, effort TEXT, pos INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS messages(
            id TEXT PRIMARY KEY, chat_id TEXT NOT NULL, seq INTEGER NOT NULL, role TEXT NOT NULL,
            content TEXT NOT NULL DEFAULT '', reasoning TEXT NOT NULL DEFAULT '', stats TEXT, error TEXT, usage TEXT);
        CREATE INDEX IF NOT EXISTS messages_chat ON messages(chat_id, seq);
        CREATE TABLE IF NOT EXISTS attachments(
            id TEXT PRIMARY KEY, message_id TEXT NOT NULL, name TEXT NOT NULL,
            kind TEXT NOT NULL, mime TEXT NOT NULL, data BLOB NOT NULL);
        CREATE INDEX IF NOT EXISTS attachments_message ON attachments(message_id);
        """)
        // Databases from before body_size: ALTER appends the column after body, so the prune reads it from
        // the covering index below, never from the row (reaching a column past a 1 MB body walks its pages).
        if queryNow("SELECT 1 FROM pragma_table_info('requests') WHERE name = 'body_size'").isEmpty {
            exec("""
            ALTER TABLE requests ADD COLUMN body_size INTEGER NOT NULL DEFAULT 0;
            UPDATE requests SET body_size = LENGTH(CAST(body AS BLOB)) WHERE body IS NOT NULL;
            """)
        }
        exec("""
        DROP INDEX IF EXISTS requests_body;
        CREATE INDEX IF NOT EXISTS requests_body_size ON requests(date DESC, body_size) WHERE body_size > 0;
        """)
        Store.migrateJSONFiles(self)
        // "In progress" rows left by a previous session can't be running; say so instead of spinning.
        exec("UPDATE requests SET status = 502, error = COALESCE(error, 'the app quit before the request finished') WHERE status = 0")
    }

    // MARK: Running

    /// A write that needs to land; saves queue behind each other so the UI never waits on sqlite.
    /// (Reads block until earlier writes land — one serial queue keeps the ordering honest.)
    func runLater(_ sql: String, _ args: [Any?] = []) { queue.async { self.execWrite(sql, args) } }

    func rows(_ sql: String, _ args: [Any?] = []) -> [[Any?]] { queue.sync { self.query(sql, args) } }

    func first(_ sql: String, _ args: [Any?] = []) -> [Any?]? { rows(sql, args).first }

    /// One statement, one or many rows of it.
    func scalar(_ sql: String, _ args: [Any?] = []) -> Any? {
        guard let row = first(sql, args) else { return nil }
        return row.isEmpty ? nil : row[0]
    }

    /// All of `body` commits atomically and reports whether it did; a statement failure inside it
    /// rolls the whole thing back, as does a failed COMMIT (which would otherwise strand the
    /// connection mid-transaction, quietly poisoning every write after it).
    /// `body` runs on the database queue, so use `writeNow`/`queryNow` there.
    @discardableResult
    func transaction(_ body: (Database) -> Void) -> Bool { queue.sync { transactionNow(body) } }

    /// `transaction` without waiting; `done` gets the outcome on the database queue.
    func transactionLater(_ body: @escaping (Database) -> Void, done: ((Bool) -> Void)? = nil) {
        queue.async { let ok = self.transactionNow(body); done?(ok) }
    }

    /// The work of `transaction`, for callers already on the database queue (`openAndMigrate`); `transaction` there would deadlock.
    @discardableResult
    func transactionNow(_ body: (Database) -> Void) -> Bool {
        guard execStatement("BEGIN IMMEDIATE", []) else { return false }
        bodyError = false
        body(self)
        if bodyError || !execStatement("COMMIT", []) {
            execStatement("ROLLBACK", []) // never leave the connection mid-transaction: every later BEGIN would fail
            return false
        }
        return true
    }

    /// Set when a statement fails inside the current transaction so `transaction` can roll back.
    private var bodyError = false

    /// Execute directly; only ever called from inside `transaction` or `openAndMigrate` (same serial queue: `run` there would deadlock).
    func writeNow(_ sql: String, _ args: [Any?] = []) { execWrite(sql, args) }
    func queryNow(_ sql: String, _ args: [Any?] = []) -> [[Any?]] { query(sql, args) }

    func kvGetNow(_ key: String) -> String? { queryNow("SELECT value FROM kv WHERE key = ?", [key]).first?.first as? String }
    func kvSetNow(_ key: String, _ value: String) {
        writeNow("INSERT INTO kv(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [key, value])
    }

    /// A barrier: waits for every queued `runLater` write to land. Called before the app terminates.
    func flush() { queue.sync {} }

    /// Request rows survive restarts; prune the oldest past the retention caps, dropping bodies
    /// before their stats so history keeps its totals. The body sweep filters on `body_size > 0`, not
    /// `body IS NOT NULL`, so it reads only the covering `requests_body_size` index, never a row or a body.
    func pruneRequestsSoon() {
        queue.async {
            self.writesSincePrune += 1
            guard self.writesSincePrune >= 64 else { return }
            self.writesSincePrune = 0
            // Stats: the newest 50,000 requests are kept.
            self.execWrite("DELETE FROM requests WHERE date < (SELECT date FROM requests ORDER BY date DESC LIMIT 1 OFFSET 50000)", [])
            // Bodies: the newest 2,000, within a 128 MB byte budget. The inner SELECT applies the LIMIT first
            // (a window can't share a query block with its own LIMIT), so the sum only sees those 2,000 rows.
            self.execWrite("""
            UPDATE requests SET body = NULL, body_size = 0 WHERE body_size > 0 AND (
                date < (SELECT date FROM requests WHERE body_size > 0 ORDER BY date DESC LIMIT 1 OFFSET 2000)
                OR rowid IN (SELECT rowid FROM (
                    SELECT rowid, SUM(body_size) OVER (ORDER BY date DESC) AS kept FROM (
                        SELECT rowid, body_size, date FROM requests WHERE body_size > 0 ORDER BY date DESC LIMIT 2000))
                    WHERE kept > 128 * 1024 * 1024));
            """, [])
        }
    }

    // MARK: Key/value

    func kvGet(_ key: String) -> String? { first("SELECT value FROM kv WHERE key = ?", [key])?.first as? String }
    func kvSetLater(_ key: String, _ value: String) {
        runLater("INSERT INTO kv(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [key, value])
    }

    /// Read an old local JSON file without consuming it; nil when there isn't one.
    func peekJSONFile(_ name: String) -> Data? {
        try? Data(contentsOf: Store.dir.appending(path: name))
    }

    /// Move an imported (or unreadable) old JSON file aside as a backup, never delete it: a file that
    /// resists moving must stay for the next launch's retry, not vanish behind a failed rename.
    func retireJSONFile(_ name: String) {
        let fm = FileManager.default
        let url = Store.dir.appending(path: name)
        guard fm.fileExists(atPath: url.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        var candidates = [Store.dir.appending(path: name + ".migrated")]
        candidates += (0...9).map { Store.dir.appending(path: "\(name).migrated-\(stamp)-\($0)") }
        for backup in candidates where (try? fm.moveItem(at: url, to: backup)) != nil { return }
        NSLog("Spark Control: couldn't move \(name) aside; it stays in place")
    }

    // MARK: sqlite plumbing (only ever called on `queue`)

    private func exec(_ sql: String) {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &err) != SQLITE_OK {
            NSLog("Spark Control: \(err.map { String(cString: $0) } ?? "sqlite error") in \(sql.prefix(120))")
            if let err { sqlite3_free(err) }
        }
    }

    fileprivate func execWrite(_ sql: String, _ args: [Any?]) {
        if !execStatement(sql, args), handle != nil, inTransaction { bodyError = true }
    }

    fileprivate func query(_ sql: String, _ args: [Any?]) -> [[Any?]] { step(sql, args, read: true).rows }

    /// A statement that only reports success; used for PRAGMA/BEGIN/COMMIT and write path checks.
    @discardableResult
    private func execStatement(_ sql: String, _ args: [Any?]) -> Bool {
        if !args.isEmpty { return step(sql, args, read: false).ok }
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            NSLog("Spark Control: \(err.map { String(cString: $0) } ?? "sqlite error (\(rc))") in \(sql.prefix(120))")
            if let err { sqlite3_free(err) }
        }
        return rc == SQLITE_OK
    }

    /// Whether the connection is mid-transaction, so a failure should roll back rather than be ignored.
    private var inTransaction: Bool { sqlite3_get_autocommit(handle) == 0 }

    /// Runs a statement. `rows` are the result (reads); `ok` is false when prepare or a step errored,
    /// so a failure like SQLITE_FULL or a constraint miss isn't silently swallowed.
    private func step(_ sql: String, _ args: [Any?], read: Bool) -> (rows: [[Any?]], ok: Bool) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            NSLog("Spark Control: prepare failed (\(String(cString: sqlite3_errmsg(handle)))) for \(sql.prefix(160))")
            return ([], false)
        }
        defer { sqlite3_finalize(stmt) }
        for (i, arg) in args.enumerated() { bind(stmt, Int32(i + 1), arg) }
        var out: [[Any?]] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                guard read else { break } // a write shouldn't return rows
                var row: [Any?] = []
                for col in 0..<sqlite3_column_count(stmt) {
                    switch sqlite3_column_type(stmt, col) {
                    case SQLITE_INTEGER: row.append(Int(sqlite3_column_int64(stmt, col)))
                    case SQLITE_FLOAT: row.append(sqlite3_column_double(stmt, col))
                    case SQLITE_TEXT: // by byte count: String(cString:) would stop at an embedded NUL
                        let text = sqlite3_column_text(stmt, col)
                        let n = Int(sqlite3_column_bytes(stmt, col))
                        row.append(String(decoding: UnsafeBufferPointer(start: text, count: n), as: UTF8.self))
                    case SQLITE_BLOB:
                        let n = Int(sqlite3_column_bytes(stmt, col))
                        row.append(n == 0 ? Data() : Data(bytes: sqlite3_column_blob(stmt, col), count: n))
                    default: row.append(nil)
                    }
                }
                out.append(row)
            } else if rc == SQLITE_DONE {
                return (out, true)
            } else {
                NSLog("Spark Control: step failed (\(String(cString: sqlite3_errmsg(handle)))) for \(sql.prefix(160))")
                return (out, false)
            }
        }
        return (out, true)
    }

    private func bind(_ stmt: OpaquePointer?, _ i: Int32, _ value: Any?) {
        switch value {
        case nil, is NSNull: sqlite3_bind_null(stmt, i)
        case let v as Bool: sqlite3_bind_int64(stmt, i, v ? 1 : 0)
        case let v as Int: sqlite3_bind_int64(stmt, i, Int64(v))
        case let v as Int64: sqlite3_bind_int64(stmt, i, v)
        case let v as Double: sqlite3_bind_double(stmt, i, v)
        case let v as String:
            // The byte count, not -1: -1 would stop at an embedded NUL and silently truncate the text.
            _ = v.withCString { sqlite3_bind_text(stmt, i, $0, Int32(v.utf8.count), Self.transient) }
        case let v as Data:
            // An empty Data's baseAddress is nil, which sqlite treats as bind_null — that fails a NOT NULL
            // blob column; a zeroblob of length 0 is a genuine empty BLOB.
            if v.isEmpty { sqlite3_bind_zeroblob(stmt, i, 0) } else {
                _ = v.withUnsafeBytes { sqlite3_bind_blob(stmt, i, $0.baseAddress, Int32(v.count), Self.transient) }
            }
        default: sqlite3_bind_text(stmt, i, String(describing: value!), -1, Self.transient)
        }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}
