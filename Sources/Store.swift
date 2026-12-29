import Foundation
import SQLite3

struct Baseline: Codable, Equatable {
    let file: String
    let high: Int64
}

struct TaskRecord: Decodable {
    let id: Int64
    let submission_id: UUID
    let request, source, state: String
    let title, reason: String?
    let deactivated: Double?
    let hidden: Bool
}

// One short read transaction per observation, including a fresh WAL snapshot.
final class Store {
    private var db: OpaquePointer?
    private let file: String

    static func current() throws -> Store {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.openai.sky.dive/Tasks")
        guard let profiles = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil),
              profiles.count == 1, let profile = profiles.first else { throw Failure.store_unavailable }
        return try Store(profile.appendingPathComponent("primary.sqlite3"))
    }

    init(_ url: URL) throws {
        var st = stat()
        guard url.resolvingSymlinksInPath().path == url.path,
              lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
              st.st_uid == getuid(), st.st_nlink == 1 else { throw Failure.store_unavailable }
        file = "\(st.st_dev)-\(st.st_ino)"
        for suffix in ["-wal", "-shm", "-journal"] {
            let path = url.path + suffix
            if lstat(path, &st) == 0 {
                guard st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(), st.st_nlink == 1
                else { throw Failure.store_unavailable }
            } else if errno != ENOENT { throw Failure.store_unavailable }
        }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              sqlite3_db_readonly(db, "main") == 1,
              sqlite3_exec(db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; BEGIN", nil, nil, nil) == SQLITE_OK
        else { throw Failure.store_unavailable }
        guard try number("PRAGMA user_version") == 4,
              try number("SELECT count(*) FROM sqlite_schema WHERE type='table' AND name IN ('tasks','pending')") == 2,
              try number("SELECT count(*) FROM pragma_table_info('tasks') WHERE (name='id' AND type='INTEGER' AND pk=1) OR (name='record' AND type='BLOB')") == 2
        else { throw Failure.unsupported_schema }
    }

    deinit { sqlite3_close(db) }

    private func query<T>(_ sql: String, _ values: [String] = [],
                          _ body: (OpaquePointer) throws -> T) throws -> T {
        var pointer: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &pointer, nil) == SQLITE_OK, let s = pointer
        else { throw Failure.store_unavailable }
        defer { sqlite3_finalize(s) }
        for (i, value) in values.enumerated() {
            guard sqlite3_bind_text(s, Int32(i+1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
            else { throw Failure.store_unavailable }
        }
        return try body(s)
    }

    private func number(_ sql: String, _ values: [String] = []) throws -> Int64 {
        try query(sql, values) { s in
            guard sqlite3_step(s) == SQLITE_ROW, sqlite3_column_type(s, 0) == SQLITE_INTEGER
            else { throw Failure.store_unavailable }
            return sqlite3_column_int64(s, 0)
        }
    }

    func baseline(excluding id: String? = nil) throws -> Baseline {
        guard try number("SELECT EXISTS(SELECT 1 FROM pending)") == 0,
              try number("""
                SELECT EXISTS(SELECT 1 FROM tasks
                WHERE json_extract(CAST(record AS TEXT),'$.state') IS NOT 'done')
                """) == 0 else { throw Failure.busy }
        // Refuse re-use even if a different build directory lost its local receipt.
        if let id, try number("""
            SELECT EXISTS(SELECT 1 FROM tasks
            WHERE instr(json_extract(CAST(record AS TEXT),'$.request'),?)=1)
            """, [Ticket.tag(id)]) != 0 { throw Failure.duplicate_id }
        return Baseline(file: file, high: try number("SELECT coalesce(max(id),0) FROM tasks"))
    }

    func verifyUnreceived(_ ticket: Ticket) throws {
        guard try match(ticket) == nil else { throw Failure.release_refused }
        guard try baseline(excluding: ticket.id) == ticket.base else { throw Failure.store_changed }
        // A malformed or relocated tag must not count as proof of absence.
        guard try number("""
            SELECT EXISTS(SELECT 1 FROM tasks
            WHERE json_type(CAST(record AS TEXT),'$.request') IS NOT 'text'
               OR instr(upper(json_extract(CAST(record AS TEXT),'$.request')),?) > 0)
            """, [ticket.id]) == 0 else { throw Failure.release_refused }
    }

    func match(_ t: Ticket) throws -> TaskRecord? {
        guard t.base.file == file else { throw Failure.store_changed }
        let sql = """
            SELECT id,record FROM tasks WHERE id > CAST(? AS INTEGER)
            AND instr(json_extract(CAST(record AS TEXT),'$.request'),?)=1 LIMIT 2
            """
        return try query(sql, [String(t.base.high), t.tag]) { s in
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { return nil }
            guard rc == SQLITE_ROW else { throw Failure.store_unavailable }
            let key = sqlite3_column_int64(s, 0)
            let size = sqlite3_column_bytes(s, 1)
            guard sqlite3_column_type(s, 1) == SQLITE_BLOB, (1...65536).contains(size),
                  let data = sqlite3_column_blob(s, 1),
                  let r = try? JSONDecoder().decode(TaskRecord.self, from: Data(bytes: data, count: Int(size))),
                  r.id == key, r.source == "typed", digest(r.request) == t.hash,
                  r.submission_id != UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0))
            else { throw Failure.unsupported_record }
            guard sqlite3_step(s) == SQLITE_DONE,
                  t.task == nil || (t.task == key && t.submission == r.submission_id),
                  try number("""
                    SELECT count(*) FROM tasks
                    WHERE lower(json_extract(CAST(record AS TEXT),'$.submission_id'))=?
                    """, [r.submission_id.uuidString.lowercased()]) == 1
            else { throw Failure.ambiguous }
            return r
        }
    }
}
