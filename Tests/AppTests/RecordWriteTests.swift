import Foundation
import BearCore
import SwiftData
import Testing
@testable import BearApp

@Suite("Restore and crontab write boundaries")
@MainActor
struct RecordWriteTests {
    private func store(at root: URL?) throws -> ModelContainer {
        let schema = Schema([ScheduledTask.self, ExecutionLog.self])
        let configuration = root.map {
            ModelConfiguration(schema: schema, url: $0.appendingPathComponent("test.store"), cloudKitDatabase: .none)
        } ?? ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    @Test("An open editor, a delete and an import cannot commit while replacing records")
    func restoreExcludesAppWriters() async throws {
        let db = try store(at: nil)
        let context = db.mainContext
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let job = ScheduledTask(name: "original")
        context.insert(job)
        try context.save()
        try RecordArchive.write(from: context, to: url)
        let archive = try RecordArchive(reading: url)
        let transfer = RecordTransfer.shared
        try await transfer.withRestoreLock {
            try archive.replaceRecords(in: ModelContext(db)) { replacement in
                try TaskDeletion.delete(job, in: context)
                toggleTaskEnabled(job, context: context)
                #expect(job.modelContext === context && job.isEnabled)
                #expect(throws: CocoaError.self) {
                    try TaskEditorCommit.save(ScheduledTask(name: "late"), existing: nil, in: context)
                }
                #expect(throws: CocoaError.self) {
                    try CrontabImporter.importEntries(CrontabImporter.parseSnapshot("0 9 * * * echo ok\n"), into: context)
                }
                try replacement.save()
            }
        }
        #expect(!transfer.isRestoring)
        #expect(try ModelContext(db).fetch(FetchDescriptor<ScheduledTask>()).map(\.name) == ["original"])
        _ = try TaskEditorCommit.save(ScheduledTask(name: "new"), existing: nil, in: context)
        #expect(try context.fetchCount(FetchDescriptor<ScheduledTask>()) == 2)
    }

    @Test("Failure releases the gate, and an out-of-band insertion prevents a false success")
    func restoreFailure() async throws {
        let db = try store(at: nil)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let future = Date().addingTimeInterval(86_400)
        let job = ScheduledTask(name: "scheduled", scheduledDate: future, repeatType: .never)
        db.mainContext.insert(job)
        try db.mainContext.save()
        let id = job.id
        let output = LiveOutputManager()
        output.startTracking(taskId: id)
        try RecordArchive.write(from: db.mainContext, to: url)
        let archive = try RecordArchive(reading: url)
        let transfer = RecordTransfer()
        do {
            try await transfer.withRestoreLock {
                try await transfer.replaceAndRefresh(in: db.mainContext, output: output) {
                    try archive.replaceRecords(in: ModelContext(db)) { replacement in
                        db.mainContext.insert(ScheduledTask(name: "out-of-band"))
                        try db.mainContext.save()
                        try replacement.save()
                    }
                }
            }
            Issue.record("Reported success despite a mismatched store")
        } catch is RecordArchive.CommittedRestoreError {
            #expect(!transfer.isRestoring)
            #expect(!output.isTracking(id))
            let rows = try ModelContext(db).fetch(FetchDescriptor<ScheduledTask>())
            #expect(rows.count == 2)
            #expect(rows.first { $0.id == id }?.nextRunAt == future)
        }
    }

    @Test("A pre-commit failure keeps the current output and releases the restore lock")
    func restoreAbortedBeforeCommit() async throws {
        let db = try store(at: nil)
        let transfer = RecordTransfer()
        let output = LiveOutputManager()
        let id = UUID()
        output.startTracking(taskId: id)
        do {
            try await transfer.withRestoreLock {
                try await transfer.replaceAndRefresh(in: db.mainContext, output: output) {
                    throw CocoaError(.fileWriteNoPermission)
                }
            }
            Issue.record("Expected the failed write to propagate")
        } catch let error as CocoaError {
            #expect(error.code == .fileWriteNoPermission)
            #expect(!transfer.isRestoring && output.isTracking(id))
        }
    }

    @Test("Only confirmed, persistent and unchanged crontab imports can disable originals",
          arguments: [false, true])
    func commentRequiresDurability(_ persistent: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try store(at: persistent ? root : nil)
        let context = db.mainContext
        let transfer = RecordTransfer()
        let entries = CrontabImporter.parseSnapshot("0 9 * * * /bin/echo hello\n")
        #expect(transfer.canImportCrontab(in: context) == persistent)
        var ids = [UUID]()
        _ = try CrontabImporter.importEntries(entries, into: context) { ids = $0 }
        var writes = 0
        let completed = await transfer.commentImportedCrontab(entries, taskIDs: ids, in: context) { _ in
            #expect(transfer.isBusy)
            writes += 1
            return true
        }
        #expect(completed == persistent)
        #expect(!transfer.isBusy)
        let saved = try #require(try context.fetch(FetchDescriptor<ScheduledTask>()).first)
        saved.scriptBody = "echo edited"
        try context.save()
        let changed = await transfer.commentImportedCrontab(entries, taskIDs: ids, in: context) { _ in
            writes += 1
            return true
        }
        #expect(!changed)
        #expect(writes == (persistent ? 1 : 0))
    }

    @Test("Changed execution settings and app-launch approximations cannot replace crontab jobs")
    func crontabConfigurationChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try store(at: root)
        let context = db.mainContext
        let transfer = RecordTransfer()
        let input = "CRON_TZ=UTC\n0 9 * * * echo ok\n@reboot echo ready\n"
        let entries = CrontabImporter.parseSnapshot(input)
        var ids: [UUID] = []
        _ = try CrontabImporter.importEntries(entries, into: context) { ids = $0 }
        try #require(ids.count == 2)
        let task = try #require(try context.fetch(FetchDescriptor<ScheduledTask>()).first { $0.id == ids[0] })
        var writes = 0
        func comment(_ i: Int) async -> Bool {
            await transfer.commentImportedCrontab([entries[i]], taskIDs: [ids[i]], in: context) { _ in
                writes += 1
                return true
            }
        }
        #expect(await comment(0))
        #expect(await comment(1) == false)
        #expect(!CrontabImporter.commentOutEntriesBlocking([entries[1]], read: { input }, install: { _ in
            writes += 1
            return true
        }))
        task.preRunCommand = "exit 1"
        try context.save()
        #expect(await comment(0) == false)
        task.preRunCommand = ""
        task.timeZoneIdentifier = "Pacific/Honolulu"
        try context.save()
        #expect(await comment(0) == false)
        task.timeZoneIdentifier = "UTC"
        task.jitterSeconds = 60
        try context.save()
        #expect(await comment(0) == false)
        #expect(writes == 1)
    }

    @Test("Replacing records evicts output even for a restored service with the same ID")
    func restoreEvictsOldOutput() {
        let manager = LiveOutputManager()
        let id = UUID()
        manager.startTracking(taskId: id)
        manager.appendStdout(taskId: id, data: Data("previous".utf8))
        manager.stopTracking(taskId: id, preservingOutput: true)
        manager.resetAfterRestore()
        #expect(manager.stdout(for: id) == nil)
        #expect(manager.tick.isEmpty)
        #expect(!manager.isTracking(id))
    }

    @Test("Deleting a stopped service removes its cached output")
    func deleteEvictsStoppedService() throws {
        let db = try store(at: nil)
        let service = ScheduledTask(name: UUID().uuidString)
        service.isBackgroundService = true
        db.mainContext.insert(service)
        try db.mainContext.save()
        let id = service.id
        let manager = LiveOutputManager.shared
        manager.startTracking(taskId: id)
        manager.appendStdout(taskId: id, data: Data("old".utf8))
        manager.stopTracking(taskId: id, preservingOutput: true)
        #expect(manager.stdout(for: id) == "old")
        try TaskDeletion.delete(service, in: db.mainContext)
        #expect(manager.stdout(for: id) == nil)
        #expect(manager.tick[id] == nil)
    }
}
