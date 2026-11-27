import Foundation
import SQLite3
#if canImport(VeloDomain)
import VeloDomain
#endif

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Durable ACID SQLite WAL database actor for offline-first local library, upload queue, and user settings.
public actor SQLiteDatabase {
    nonisolated(unsafe) private var handle: OpaquePointer?
    public let databaseURL: URL

    public init(databaseURL: URL) throws {
        self.databaseURL = databaseURL
        let parentDir = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        var rawHandle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let openResult = sqlite3_open_v2(databaseURL.path, &rawHandle, flags, nil)
        guard openResult == SQLITE_OK, let opened = rawHandle else {
            let msg = rawHandle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(openResult))"
            if let rawHandle { sqlite3_close(rawHandle) }
            throw VeloError.persistenceFailure(reason: msg)
        }
        self.handle = opened

        try Self.execRaw(on: opened, sql: "PRAGMA journal_mode = WAL;")
        try Self.execRaw(on: opened, sql: "PRAGMA synchronous = NORMAL;")
        try Self.execRaw(on: opened, sql: "PRAGMA foreign_keys = ON;")
        try Self.execRaw(on: opened, sql: "PRAGMA busy_timeout = 5000;")
        try Self.migrateSchema(on: opened)
    }

    deinit {
        if let handle {
            sqlite3_close_v2(handle)
        }
    }

    private static func execRaw(on db: OpaquePointer, sql: String) throws {
        var errorMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errorMsg)
        if rc != SQLITE_OK {
            let reason = errorMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let errorMsg { sqlite3_free(errorMsg) }
            throw VeloError.persistenceFailure(reason: reason)
        }
    }

    private static func migrateSchema(on db: OpaquePointer) throws {
        let schemaSQL = """
        CREATE TABLE IF NOT EXISTS recordings (
            id TEXT PRIMARY KEY NOT NULL,
            title TEXT NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            payload_json BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_recordings_created_at ON recordings(created_at DESC);

        CREATE TABLE IF NOT EXISTS upload_queue_jobs (
            recording_id TEXT PRIMARY KEY NOT NULL,
            provider TEXT NOT NULL,
            destination_folder_id TEXT,
            session_keychain_key TEXT NOT NULL,
            bytes_uploaded INTEGER NOT NULL DEFAULT 0,
            total_bytes INTEGER NOT NULL DEFAULT 0,
            attempt_count INTEGER NOT NULL DEFAULT 0,
            state_json BLOB NOT NULL,
            updated_at REAL NOT NULL,
            FOREIGN KEY (recording_id) REFERENCES recordings(id) ON DELETE CASCADE
        );

        CREATE TABLE IF NOT EXISTS daily_upload_ledger (
            day_bucket TEXT PRIMARY KEY NOT NULL,
            bytes_uploaded INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS app_preferences (
            pref_key TEXT PRIMARY KEY NOT NULL,
            value_json BLOB NOT NULL,
            updated_at REAL NOT NULL
        );
        """
        try execRaw(on: db, sql: schemaSQL)
    }

    public func execute(_ sql: String, bindings: [SQLValue] = []) throws {
        guard let db = handle else {
            throw VeloError.persistenceFailure(reason: "Database handle closed")
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let statement = stmt else {
            let reason = String(cString: sqlite3_errmsg(db))
            throw VeloError.persistenceFailure(reason: reason)
        }
        defer { sqlite3_finalize(statement) }

        try bind(bindings, to: statement)
        let stepRC = sqlite3_step(statement)
        guard stepRC == SQLITE_DONE || stepRC == SQLITE_ROW else {
            let reason = String(cString: sqlite3_errmsg(db))
            throw VeloError.persistenceFailure(reason: reason)
        }
    }

    public func query(_ sql: String, bindings: [SQLValue] = []) throws -> [[String: SQLValue]] {
        guard let db = handle else {
            throw VeloError.persistenceFailure(reason: "Database handle closed")
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let statement = stmt else {
            let reason = String(cString: sqlite3_errmsg(db))
            throw VeloError.persistenceFailure(reason: reason)
        }
        defer { sqlite3_finalize(statement) }

        try bind(bindings, to: statement)

        var rows: [[String: SQLValue]] = []
        let columnCount = sqlite3_column_count(statement)
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_ROW {
                var row: [String: SQLValue] = [:]
                for col in 0..<columnCount {
                    let colName = String(cString: sqlite3_column_name(statement, col))
                    let colType = sqlite3_column_type(statement, col)
                    switch colType {
                    case SQLITE_INTEGER:
                        row[colName] = .integer(sqlite3_column_int64(statement, col))
                    case SQLITE_FLOAT:
                        row[colName] = .real(sqlite3_column_double(statement, col))
                    case SQLITE_TEXT:
                        if let cStr = sqlite3_column_text(statement, col) {
                            row[colName] = .text(String(cString: cStr))
                        } else {
                            row[colName] = .null
                        }
                    case SQLITE_BLOB:
                        let byteCount = Int(sqlite3_column_bytes(statement, col))
                        if byteCount > 0, let rawPtr = sqlite3_column_blob(statement, col) {
                            row[colName] = .blob(Data(bytes: rawPtr, count: byteCount))
                        } else {
                            row[colName] = .blob(Data())
                        }
                    default:
                        row[colName] = .null
                    }
                }
                rows.append(row)
            } else if rc == SQLITE_DONE {
                break
            } else {
                let reason = String(cString: sqlite3_errmsg(db))
                throw VeloError.persistenceFailure(reason: reason)
            }
        }
        return rows
    }

    private func bind(_ values: [SQLValue], to statement: OpaquePointer) throws {
        for (idx, value) in values.enumerated() {
            let paramIndex = Int32(idx + 1)
            let rc: Int32
            switch value {
            case .null:
                rc = sqlite3_bind_null(statement, paramIndex)
            case .integer(let intVal):
                rc = sqlite3_bind_int64(statement, paramIndex, intVal)
            case .real(let dblVal):
                rc = sqlite3_bind_double(statement, paramIndex, dblVal)
            case .text(let strVal):
                rc = sqlite3_bind_text(statement, paramIndex, strVal, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            case .blob(let dataVal):
                rc = dataVal.withUnsafeBytes { rawBuf in
                    sqlite3_bind_blob(statement, paramIndex, rawBuf.baseAddress, Int32(dataVal.count), SQLITE_TRANSIENT_DESTRUCTOR)
                }
            }
            if rc != SQLITE_OK {
                throw VeloError.persistenceFailure(reason: "Failed binding parameter \(paramIndex) (\(rc))")
            }
        }
    }
}

public enum SQLValue: Sendable, Equatable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}
