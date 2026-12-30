import Foundation
import SQLite3
import os

/// Best-effort WAL checkpoints before opening and when shutting down.
/// Keep SQLite's journal mode intact. Store snapshots must still include
/// committed WAL pages if another connection prevented a checkpoint.
public enum StoreHardener {
    private static let logger = Logger(subsystem: "iuxt.bear", category: "StoreHardener")

    /// Try to flush pending WAL pages into the main database.
    /// No-op if the store doesn't exist yet (first launch).
    public static func hardenStore(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }

        var db: OpaquePointer?
        let openResult = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil)
        guard openResult == SQLITE_OK, let db else {
            let msg = errorMessage(db) ?? "open failed"
            logger.error("Cannot open store for hardening: \(msg) (code \(openResult))")
            sqlite3_close(db)
            return
        }
        defer { sqlite3_close(db) }

        runPragma(db: db, sql: "PRAGMA wal_checkpoint(TRUNCATE);", action: "checkpoint WAL")
    }

    /// Flush any pending WAL into the main DB. Safe to call while SwiftData holds
    /// the store open — SQLite coordinates concurrent checkpoints via its own
    /// locking. Called at shutdown before the app exits.
    public static func checkpoint(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return
        }
        defer { sqlite3_close(db) }
        runPragma(db: db, sql: "PRAGMA wal_checkpoint(TRUNCATE);", action: "checkpoint WAL")
    }

    private static func runPragma(db: OpaquePointer, sql: String, action: String) {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown"
            logger.error("Failed to \(action): \(msg) (code \(rc))")
            sqlite3_free(errMsg)
        }
    }

    private static func errorMessage(_ db: OpaquePointer?) -> String? {
        guard let db, let cStr = sqlite3_errmsg(db) else { return nil }
        return String(cString: cStr)
    }
}
