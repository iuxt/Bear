import Foundation
import SQLite3
import SwiftData
import Testing
@testable import BearApp
@testable import BearCore

@Suite("Store recovery and migration regressions")
struct StoreRecoveryRegressionTests {
    @Test("Failed migration explicitly requests recovery and preserves legacy data")
    func migrationFailureIsExplicit() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("default.store")
        let namespace = root.appendingPathComponent("test.bundle")
        try Data("legacy-data".utf8).write(to: legacy)
        // Deterministic directory creation failure without permission assumptions.
        try Data("blocking-file".utf8).write(to: namespace)
        let result = StoreMigration.resolveStore(appSupport: root, bundleID: "test.bundle", filename: "default.store")
        #expect(result.requiresRecovery)
        #expect(result.url == namespace.appendingPathComponent("default.store"))
        #expect(!FileManager.default.fileExists(atPath: result.url.path))
        #expect(try Data(contentsOf: legacy) == Data("legacy-data".utf8))
        #expect(try Data(contentsOf: namespace) == Data("blocking-file".utf8))
    }

    @Test("Migration copies all sidecars, preserves legacy files and is idempotent")
    func successfulMigration() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for suffix in ["", "-wal", "-shm"] {
            try Data("legacy\(suffix)".utf8).write(to: root.appendingPathComponent("default.store" + suffix))
        }
        let result = StoreMigration.resolveStore(appSupport: root, bundleID: "test.bundle", filename: "default.store")
        #expect(!result.requiresRecovery)
        for suffix in ["", "-wal", "-shm"] {
            let expected = Data("legacy\(suffix)".utf8)
            #expect(try Data(contentsOf: root.appendingPathComponent("default.store" + suffix)) == expected)
            #expect(try Data(contentsOf: URL(fileURLWithPath: result.url.path + suffix)) == expected)
        }
        let second = StoreMigration.resolveStore(appSupport: root, bundleID: "test.bundle", filename: "default.store")
        #expect(!second.requiresRecovery)
        #expect(second.url == result.url)
    }

    @Test("Interrupted migration refuses ambiguous sidecars without opening a new store")
    func interruptedMigrationRequestsRecovery() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("legacy".utf8).write(to: root.appendingPathComponent("default.store"))
        let directory = root.appendingPathComponent("test.bundle")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let wal = directory.appendingPathComponent("default.store-wal")
        try Data("interrupted-wal".utf8).write(to: wal)
        let result = StoreMigration.resolveStore(appSupport: root, bundleID: "test.bundle", filename: "default.store")
        #expect(result.requiresRecovery)
        #expect(!FileManager.default.fileExists(atPath: result.url.path))
        #expect(try Data(contentsOf: wal) == Data("interrupted-wal".utf8))
    }

    @Test("Record recovery preserves the original store and sidecars")
    @MainActor
    func recordRecovery() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try makeArchive(in: root)
        let live = root.appendingPathComponent("live.store")
        let original = Data("original live main".utf8)
        try original.write(to: live)
        for suffix in ["-wal", "-shm"] {
            try Data("old\(suffix)".utf8).write(to: URL(fileURLWithPath: live.path + suffix))
        }
        try StoreRecovery.restore(archive, to: live)
        #expect(!FileManager.default.fileExists(atPath: live.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: live.path + "-shm"))
        let preserved = try #require(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first(where: { $0.lastPathComponent.hasPrefix("recovery-original-") }))
        #expect(try Data(contentsOf: preserved.appendingPathComponent(live.lastPathComponent)) == original)
        #expect(try Data(contentsOf: preserved.appendingPathComponent(live.lastPathComponent + "-wal")) == Data("old-wal".utf8))
        let schema = Schema([ScheduledTask.self, ExecutionLog.self])
        let restored = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, url: live)])
        let tasks = try restored.mainContext.fetch(FetchDescriptor<ScheduledTask>())
        #expect(tasks.count == 1)
        #expect(tasks.first?.name == "restored")
        #expect(tasks.first?.scheduleAnchorTimeZoneIdentifier == "GMT")
    }

    @Test("Failed atomic replacement rolls the live sidecars back")
    @MainActor
    func failedInstallationRollsBack() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try makeArchive(in: root)
        // A main-path directory makes the final rename fail after staging sidecars.
        let live = root.appendingPathComponent("live.store")
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        let marker = live.appendingPathComponent("keep")
        try Data("original".utf8).write(to: marker)
        for suffix in ["-wal", "-shm"] {
            try Data("live\(suffix)".utf8).write(to: URL(fileURLWithPath: live.path + suffix))
        }
        #expect(throws: (any Error).self) { try StoreRecovery.restore(archive, to: live) }
        #expect(try Data(contentsOf: marker) == Data("original".utf8))
        for suffix in ["-wal", "-shm"] {
            #expect(try Data(contentsOf: URL(fileURLWithPath: live.path + suffix)) == Data("live\(suffix)".utf8))
        }
    }

    @Test("A valid SQLite file without Bear tables is rejected")
    func unrelatedSQLiteIsRejected() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("foreign.sqlite")
        var db: OpaquePointer?
        #expect(sqlite3_open(source.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "CREATE TABLE other (value TEXT)", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        #expect(throws: (any Error).self) { try RecordArchive(reading: source) }
    }

    private func makeArchive(in root: URL) throws -> RecordArchive {
        let container = try ModelContainer(for: ScheduledTask.self, ExecutionLog.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let task = ScheduledTask(name: "restored")
        task.scheduleAnchorTimeZoneIdentifier = "GMT"
        context.insert(task)
        try context.save()
        let url = root.appendingPathComponent("records.bearrecords")
        try RecordArchive.write(from: context, to: url)
        return try RecordArchive(reading: url)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bear-store-regression-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
