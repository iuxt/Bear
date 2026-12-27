import Foundation
import SQLite3
import os

/// One-time migration from the shared Application Support root to a bundleID-
/// namespaced subdirectory.
///
/// Background: pre-v1.4.2 builds wrote `default.store` (release) or
/// `bear-dev.store` (dev) directly into `~/Library/Application Support/`.
/// Apple explicitly warns against this:
///
/// > Two or more apps that use the default location and name will either
/// > overwrite each other's models, or crash because the model on disk doesn't
/// > match the model described in the app.
///
/// `default.store` is the SwiftData convention any other unsandboxed SwiftData
/// app defaults to. When such an app runs, macOS 15's persistent-history logic
/// sees Bear's entities as "removed" and truncates the tables — the silent
/// data-loss failure mode in issue #22 (`dfface` report).
///
/// This migration moves the store into a per-bundleID subdirectory so no other
/// app can ever touch it.
///
/// **Safety invariants** (re-read these before changing anything):
///
/// 1. **Never delete the legacy files.** They stay as a permanent safety net.
///    Worst case the user can manually swap them back in.
/// 2. **Copy-to-tmp-then-rename.** Stage the files together under their original
///    names so the read-only schema check sees any pending WAL pages. Only
///    install a complete, recognizable Bear store.
/// 3. **Rename order: `-wal` → `-shm` → `.store`.** SwiftData decides "the
///    store exists" by checking the main `.store` file. If we renamed `.store`
///    first and crashed, the next launch would see "migrated" but the
///    companion files would still be staged — SQLite would open a
///    partially-configured store. Keeping `.store` last guarantees that as
///    soon as it exists at the final name, its companions already do too.
/// 4. **Size sanity-check after every copy.** A short write on a full disk
///    would corrupt the new store. Size mismatch ⇒ rollback, leave legacy
///    alone, explicitly request recovery without opening an empty database.
/// 5. **Ambiguous states fail safe.** If both legacy and new already have data,
///    use new (don't auto-merge). The operator can recover either manually.
/// 6. **Never throw.** Migration runs inside a `static let` initializer; a
///    throw there would crash the app on launch. Any failure is logged and
///    the caller enters recovery without opening the new path.
public enum StoreMigration {
    private static let logger = Logger(subsystem: "iuxt.bear", category: "StoreMigration")
    /// SwiftData SQLite files in commit order, with the main store last.
    private static let extensions = ["-wal", "-shm", ""]

    public struct Resolution: Sendable {
        public let url: URL
        public let requiresRecovery: Bool
    }

    /// Explicitly reports migration failure: opening a missing path would create
    /// an empty database and silently hide the preserved legacy data.
    public static func resolveStore(
        appSupport: URL = .applicationSupportDirectory,
        bundleID: String = BundleContext.bundleID,
        filename: String = BundleContext.isDev ? "bear-dev.store" : "default.store"
    ) -> Resolution {
        let legacyURL = appSupport.appendingPathComponent(filename)
        let namespaceDir = appSupport.appendingPathComponent(bundleID)
        let newURL = namespaceDir.appendingPathComponent(filename)

        let fm = FileManager.default
        let newExists = fm.fileExists(atPath: newURL.path)
        let legacyExists = fm.fileExists(atPath: legacyURL.path)

        // Case A: new already has a store. Authoritative. Don't migrate or merge.
        if newExists {
            if legacyExists {
                logger.notice("""
                Both new and legacy stores exist. Using new; legacy preserved as a \
                safety net at \(legacyURL.path)
                """)
            }
            return Resolution(url: newURL, requiresRecovery: false)
        }

        // Case B: neither exists → fresh install. Use new path.
        if !legacyExists {
            return Resolution(url: newURL, requiresRecovery: false)
        }

        // Case C: a file at the shared path may belong to another app.
        do {
            if try migrate(from: legacyURL, to: newURL) {
                logger.notice("Store migration succeeded. Legacy preserved at \(legacyURL.path)")
            } else {
                logger.notice("Unrelated store at \(legacyURL.path). Starting a new Bear store.")
            }
            return Resolution(url: newURL, requiresRecovery: false)
        } catch {
            logger.error("Store migration failed: \(error.localizedDescription). Legacy preserved at \(legacyURL.path).")
            return Resolution(url: newURL, requiresRecovery: true)
        }
    }

    /// Inspect only the staged copy. Even a read-only SQLite connection may
    /// update shared memory when it reads the WAL. A damaged or partial Bear
    /// schema is ambiguous and must go through recovery.
    private static func isBearStore(at url: URL) throws -> Bool {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown)
        }

        func count(_ query: String) throws -> Int32 {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW else { throw CocoaError(.fileReadCorruptFile) }
            return sqlite3_column_int(statement, 0)
        }

        let tables = try count("""
            SELECT COUNT(*) FROM sqlite_master
            WHERE type = 'table' AND name IN ('ZSCHEDULEDTASK', 'ZEXECUTIONLOG')
            """)
        if tables == 0, try count("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table'") > 0 {
            return false
        }
        // Match the original SwiftData entities without tying migration to a
        // particular schema version or to optional fields added in later builds.
        guard tables == 2, try count("""
            SELECT COUNT(DISTINCT Z_NAME) FROM Z_PRIMARYKEY
            WHERE Z_NAME IN ('ScheduledTask', 'ExecutionLog') AND EXISTS (SELECT 1 FROM Z_METADATA)
            """) == 2 else { throw CocoaError(.fileReadCorruptFile) }
        return true
    }

    /// Returns false only for an unrelated SQLite database. Failures leave
    /// the legacy trio untouched and request recovery in resolveStore.
    private static func migrate(from legacyURL: URL, to newURL: URL) throws -> Bool {
        let fm = FileManager.default
        let namespace = newURL.deletingLastPathComponent()
        let staging = namespace.appendingPathComponent(".bear-migration-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: namespace, withIntermediateDirectories: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }

        // Check even companions absent from the source. Interrupted migrations
        // must never pair a stale WAL with a new main file.
        var staged: [(copy: URL, destination: URL)] = []
        for ext in extensions {
            let destination = URL(fileURLWithPath: newURL.path + ext)
            guard !fm.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
            let source = URL(fileURLWithPath: legacyURL.path + ext)
            if !ext.isEmpty && !fm.fileExists(atPath: source.path) { continue }
            let copy = staging.appendingPathComponent(source.lastPathComponent)
            let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try fm.copyItem(at: source, to: copy)
            guard try copy.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else {
                throw CocoaError(.fileWriteUnknown)
            }
            staged.append((copy, destination))
        }

        let main = staging.appendingPathComponent(legacyURL.lastPathComponent)
        guard try isBearStore(at: main) else { return false }

        // extensions is ordered with the main store last. On failure remove
        // only the sidecars installed by this attempt.
        var installed: [URL] = []
        do {
            for item in staged {
                try fm.moveItem(at: item.copy, to: item.destination)
                installed.append(item.destination)
            }
        } catch {
            for url in installed { try? fm.removeItem(at: url) }
            throw error
        }
        return true
    }
}
