import BearCore
import Foundation
import SQLite3
import SwiftData
import Testing
@testable import BearApp

@Suite("Versioned Bear store")
struct BearStoreTests {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        atexit_b { @Sendable in try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func indices(at url: URL) throws -> Set<String> {
        var db: OpaquePointer?
        var query: OpaquePointer?
        defer { sqlite3_finalize(query); sqlite3_close(db) }
        try #require(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        try #require(sqlite3_prepare_v2(db, """
            SELECT tbl_name || ':' || CASE WHEN sql LIKE 'CREATE UNIQUE%' THEN 'unique:' ELSE '' END ||
              (SELECT group_concat(name, ',') FROM pragma_index_info(i.name))
            FROM sqlite_master i WHERE type = 'index' AND tbl_name IN ('ZEXECUTIONLOG','ZSCHEDULEDTASK')
            """, -1, &query, nil) == SQLITE_OK)
        var result = Set<String>()
        while sqlite3_step(query) == SQLITE_ROW {
            result.insert(String(cString: sqlite3_column_text(query, 0)))
        }
        return result
    }

    @Test("A failed staged upgrade leaves the original store readable")
    func upgradeFailure() throws {
        let root = try directory()
        let url = root.appendingPathComponent("old.store")
        let schema = Schema(versionedSchema: BearSchemaV1.self)
        let config = ModelConfiguration(schema: schema, url: url)
        let original = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(original)
        let task = BearSchemaV1.ScheduledTask()
        task.name = "preserved"
        context.insert(task)
        try context.save()
        #expect(throws: CocoaError.self) {
            try StoreRecovery.replaceStore(at: url) { _ in
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        let rows = try ModelContext(original).fetch(FetchDescriptor<BearSchemaV1.ScheduledTask>())
        #expect(rows.map(\.name) == ["preserved"])
        let paths = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(!paths.contains { $0.hasPrefix(".bear-recovery-") || $0.hasPrefix("recovery-original-") })
    }

    @Test("A write to the original WAL during migration prevents stale replacement")
    func concurrentSave() throws {
        let root = try directory()
        let url = root.appendingPathComponent("default.store")
        let original = try BearStore.open(at: url)
        let context = ModelContext(original)
        context.insert(ScheduledTask(name: "first"))
        try context.save()
        #expect(throws: StoreRecovery.RecoveryError.sourceChanged) {
            try StoreRecovery.replaceStore(at: url) { copy in
                let staged = try BearStore.open(at: copy)
                context.insert(ScheduledTask(name: "second"))
                try context.save()
                return staged
            }
        }
        let reopened = try BearStore.open(at: url)
        let tasks = try ModelContext(reopened).fetch(FetchDescriptor<ScheduledTask>())
        #expect(Set(tasks.map(\.name)) == ["first", "second"])
    }

    @Test("A fresh or upgraded store uses unique UUIDs and history indices", arguments: [true, false])
    func upgrade(_ legacy: Bool) throws {
        let root = try directory()
        let url = root.appendingPathComponent("default.store")
        if legacy {
            try autoreleasepool {
                let schema = Schema([BearSchemaV1.ScheduledTask.self, BearSchemaV1.ExecutionLog.self])
                let old = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: url)])
                let context = ModelContext(old)
                let duplicate = UUID()
                for name in ["manual", "service", "scheduled"] {
                    let task = BearSchemaV1.ScheduledTask()
                    task.name = name
                    task.id = duplicate
                    task.isBackgroundService = name == "service"
                    task.isManualOnly = name == "manual"
                    task.executionCount = 17
                    task.intervalSeconds = 42
                    task.nextRunAt = Date()
                    context.insert(task)
                    let log = BearSchemaV1.ExecutionLog()
                    log.task = task
                    log.id = duplicate
                    log.stdout = name
                    context.insert(log)
                }
                try context.save()
            }
        }
        try autoreleasepool {
            let store = try BearStore.open(at: url)
            let context = ModelContext(store)
            let tasks = try context.fetch(FetchDescriptor<ScheduledTask>())
            #expect(tasks.count == (legacy ? 3 : 0))
            if legacy {
                #expect(Set(tasks.map(\.id)).count == 3)
                for task in tasks {
                    #expect(task.kind.rawValue == task.name)
                    #expect(task.isManualOnly == (task.name != "scheduled"))
                    #expect((task.nextRunAt != nil) == (task.kind == .scheduled))
                    #expect(task.intervalSeconds == 42 && task.executionCount == 17)
                    #expect(task.executionLogs.count == 1)
                    #expect(task.executionLogs.first?.stdout == task.name)
                }
                #expect(Set(try context.fetch(FetchDescriptor<ExecutionLog>()).map(\.id)).count == 3)
            }
        }
        let reopened = try BearStore.open(at: url)
        #expect(try ModelContext(reopened).fetchCount(FetchDescriptor<ScheduledTask>()) == (legacy ? 3 : 0))
        let originals = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("recovery-original-") }
        #expect(originals.count == (legacy ? 1 : 0))
        let indices = try indices(at: url)
        #expect(indices.contains("ZEXECUTIONLOG:unique:ZID"))
        #expect(indices.contains("ZSCHEDULEDTASK:unique:ZID"))
        if #available(macOS 15, *) {
            #expect(indices.contains("ZEXECUTIONLOG:ZTASK,ZSTARTEDAT,ZID"))
            #expect(indices.contains("ZEXECUTIONLOG:ZSTARTEDAT,ZID"))
            #expect(indices.contains("ZEXECUTIONLOG:ZSTATUSRAW,ZSTARTEDAT,ZID"))
            #expect(indices.contains("ZSCHEDULEDTASK:ZNEXTRUNAT"))
        }
    }
}
