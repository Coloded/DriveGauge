import CSQLite
import Foundation

private struct CopyStoreError: LocalizedError {
    let message: String
    var errorDescription: String? { "Журнал копирования · \(message)" }
}

public final class CopyStore {
    private let db: OpaquePointer
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(databaseURL: URL? = nil) throws {
        let url: URL
        if let databaseURL {
            url = databaseURL
        } else {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            let directory = support.appendingPathComponent("DriveGauge", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            url = directory.appendingPathComponent("History.sqlite")
        }
        var connection: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &connection, flags, nil) == SQLITE_OK, let connection else {
            let message = connection.map { String(cString: sqlite3_errmsg($0)) } ?? "Невозможно открыть базу данных"
            if let connection { sqlite3_close(connection) }
            throw CopyStoreError(message: message)
        }
        db = connection
        sqlite3_busy_timeout(db, 1500)
        // Do not change the benchmark schema or its user_version.
        try execute("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS copy_attempts (
                id TEXT PRIMARY KEY NOT NULL,
                request_id TEXT NOT NULL,
                state TEXT NOT NULL,
                payload BLOB NOT NULL
            );
            CREATE INDEX IF NOT EXISTS copy_attempts_request ON copy_attempts(request_id);
            CREATE TABLE IF NOT EXISTS copy_checkpoints (
                request_id TEXT NOT NULL,
                path TEXT NOT NULL,
                payload BLOB NOT NULL,
                PRIMARY KEY(request_id, path)
            ) WITHOUT ROWID;
            """)
    }

    deinit { sqlite3_close(db) }

    public func save(_ report: CopyReport) throws {
        let task = report.request.id.uuidString
        let completed = report.state == .completed && report.errorCount == 0 && report.verificationErrors == 0
        let data = try JSONEncoder().encode(report)
        // The last snapshot and removal of this task's resume records are atomic.
        if completed { try execute("BEGIN IMMEDIATE") }
        do {
            try write("""
                INSERT INTO copy_attempts(id, request_id, state, payload) VALUES(?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET state=excluded.state, payload=excluded.payload
                """, [report.id.uuidString, task, report.state.rawValue], data)
            if completed {
                try write("DELETE FROM copy_checkpoints WHERE request_id=?", [task])
                try execute("COMMIT")
            }
        } catch {
            if completed { try? execute("ROLLBACK") }
            throw error
        }
    }

    public func history() throws -> [CopyReport] {
        // UPSERT preserves rowid; resaving a snapshot never reorders attempts.
        try read("SELECT payload FROM copy_attempts ORDER BY rowid DESC")
    }

    public func unfinished() throws -> [CopyReport] {
        // Filter after ranking, so a completed attempt also hides older pauses.
        try read("""
            SELECT payload FROM copy_attempts
            WHERE rowid IN (SELECT MAX(rowid) FROM copy_attempts GROUP BY request_id)
              AND state != ?
            ORDER BY rowid DESC
            """, [CopyState.completed.rawValue])
    }

    func saveCheckpoint(_ checkpoint: CopyCheckpoint, id: UUID) throws {
        guard checkpoint.requestID == id else {
            throw CopyStoreError(message: "Контрольная точка другой операции")
        }
        try write("""
            INSERT INTO copy_checkpoints(request_id, path, payload) VALUES(?, ?, ?)
            ON CONFLICT(request_id, path) DO UPDATE SET payload=excluded.payload
            """, [id.uuidString, checkpoint.key], JSONEncoder().encode(checkpoint))
    }

    func checkpoints(_ id: UUID) throws -> [String: CopyCheckpoint] {
        var result: [String: CopyCheckpoint] = [:]
        try rows("SELECT payload FROM copy_checkpoints WHERE request_id=?", [id.uuidString]) { data in
            let record = try JSONDecoder().decode(CopyCheckpoint.self, from: data)
            guard record.requestID == id, result[record.key] == nil else {
                throw CopyStoreError(message: "Повреждена контрольная точка")
            }
            result[record.key] = record
        }
        return result
    }

    private var failure: CopyStoreError { CopyStoreError(message: String(cString: sqlite3_errmsg(db))) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }

    private func statement(_ sql: String, _ args: [String], body: (OpaquePointer) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw failure }
        defer { sqlite3_finalize(stmt) }
        for (index, text) in args.enumerated() {
            guard sqlite3_bind_text(stmt, Int32(index + 1), text, -1, transient) == SQLITE_OK else { throw failure }
        }
        try body(stmt)
    }

    private func write(_ sql: String, _ args: [String], _ payload: Data? = nil) throws {
        try statement(sql, args) { stmt in
            if let payload {
                let result = payload.withUnsafeBytes { bytes in
                    sqlite3_bind_blob64(stmt, Int32(args.count + 1), bytes.baseAddress, UInt64(bytes.count), transient)
                }
                guard result == SQLITE_OK else { throw failure }
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure }
        }
    }

    private func rows(_ sql: String, _ args: [String], body: (Data) throws -> Void) throws {
        try statement(sql, args) { stmt in
            while true {
                switch sqlite3_step(stmt) {
                case SQLITE_ROW:
                    guard let blob = sqlite3_column_blob(stmt, 0) else { throw failure }
                    try body(Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 0))))
                case SQLITE_DONE: return
                default: throw failure
                }
            }
        }
    }

    private func read(_ sql: String, _ args: [String] = []) throws -> [CopyReport] {
        let decoder = JSONDecoder()
        var reports: [CopyReport] = []
        try rows(sql, args) { data in
            reports.append(try decoder.decode(CopyReport.self, from: data))
        }
        return reports
    }
}
