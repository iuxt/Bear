import Foundation
import SwiftData
import Testing
import TaskTickCore
@testable import TaskTickApp

@Suite("File ownership and snapshot recovery")
struct StorageRegressionTests {
    private let fm = FileManager.default

    private func temporaryDirectory() throws -> URL {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test("Custom paths are retained and directories cannot become logs or rotation targets")
    func safeCustomLogs() throws {
        let root = try temporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let log = root.appendingPathComponent("service.log")
        let archive = root.appendingPathComponent("service.log.1")
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        let note = archive.appendingPathComponent("note.txt")
        try Data("keep".utf8).write(to: note)
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: note)
        for url in [archive, link] {
            #expect(!LogFileWriter.validDestination(url))
            #expect(LogFileWriter(taskName: "service", path: url.path) == nil)
            LogFileWriter.deleteFile(for: "service", path: url.path)
        }
        let id = UUID()
        let writer = try #require(LogFileWriter(taskName: "s", taskId: id, path: log.path,
                                                append: true, maximumBytes: 2, rotationCount: 1))
        writer.append(Data("1234".utf8))
        writer.close()
        LogFileWriter.deleteFile(for: "s", taskId: id, path: log.path, rotationCount: 1)
        #expect(try String(contentsOf: log, encoding: .utf8) == "12")
        #expect(try String(contentsOf: note, encoding: .utf8) == "keep")
    }

    @Test("A missing directory cannot spin the writer at a UTF-8 boundary")
    func noRotationLoop() throws {
        let root = try temporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("logs")
        let writer = try #require(LogFileWriter(taskName: "s", path: folder.appendingPathComponent("out").path,
                                                maximumBytes: 16, rotationCount: 1))
        writer.append(Data(repeating: 65, count: 15))
        let moved = root.appendingPathComponent("moved")
        try fm.moveItem(at: folder, to: moved)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            writer.append(Data("中".utf8))
            done.signal()
        }
        let completed = done.wait(timeout: .now() + 2)
        try fm.moveItem(at: moved, to: folder)
        #expect(completed == .success)
        writer.close()
    }

    @Test("Disabled, shared and never-created custom logs survive cleanup")
    @MainActor
    func sharedCustomLogs() throws {
        let root = try temporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("shared.log")
        let container = try memoryContainer()
        let context = container.mainContext
        let owner = ScheduledTask()
        let other = ScheduledTask()
        for task in [owner, other] {
            task.isBackgroundService = true
            task.serviceLogPath = url.path
            context.insert(task)
        }
        let writer = try #require(LogFileWriter(taskName: "a", taskId: owner.id, path: url.path, append: true))
        writer.append(Data("keep".utf8))
        writer.close()
        #expect(LogFileWriter(taskName: "b", taskId: other.id, path: url.path, append: true) == nil)
        let restored = TaskExporter.restoreTask(from: TaskExporter.makeBackupTask(owner))
        #expect(LogFileWriter.owns(url, owner: restored.id))
        #expect(TaskExporter.makeExported(owner).serviceLogOwner == nil)
        owner.serviceLogEnabled = false
        try context.save()
        for task in [other, owner] {
            try ScriptExecutor().clearLogs(for: task, in: context)
            LogFileWriter.deleteFile(for: task.name, taskId: task.id, path: url.path)
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == "keep")
        let external = root.appendingPathComponent("existing")
        try Data("original".utf8).write(to: external)
        other.serviceLogPath = external.path
        try ScriptExecutor().clearLogs(for: other, in: context)
        #expect(try String(contentsOf: external, encoding: .utf8) == "original")
    }

    @Test("Listing and cleanup reject unrelated, active, linked and changed legacy directories")
    @MainActor
    func legacyDirectories() throws {
        let root = try temporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let base = "default.store"
        func make(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("store".utf8).write(to: url.appendingPathComponent(base))
            return url
        }
        let foreign = try make("OtherProject")
        let mixed = try make("2024-04-01T10-00-00Z")
        let active = try make("2024-04-02T10-00-00Z").appendingPathComponent(base)
        let valid = try make("2024-04-03T10-00-00Z")
        try Data().write(to: mixed.appendingPathComponent("note.txt"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("2024-04-04T10-00-00Z"),
                                  withDestinationURL: valid)
        let entries = DatabaseBackup.entries(in: root, legacyStoreName: base, activeStore: active)
        #expect(entries.count == 1)
        let entry = try #require(entries.first)
        #expect(entry.url.resolvingSymlinksInPath().path == valid.resolvingSymlinksInPath().path)
        let note = valid.appendingPathComponent("added-after-listing")
        try Data().write(to: note)
        DatabaseBackup.remove(entry, storeName: base, activeStore: active)
        DatabaseBackup.pruneOldBackups(in: root, keeping: 1, legacyStoreName: base, activeStore: active)
        for url in [note, active, foreign, mixed, valid.appendingPathComponent(base)] {
            #expect(fm.fileExists(atPath: url.path))
        }
        try fm.removeItem(at: note)
        DatabaseBackup.remove(entry, storeName: base, activeStore: active)
        #expect(!fm.fileExists(atPath: valid.path))
    }

    @Test("Retention uses snapshot dates, protects the committed file and retains the remaining run budget")
    @MainActor
    func snapshotOrdering() throws {
        let root = try temporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let task = ScheduledTask(name: "limited", endRepeatType: .afterCount, endRepeatCount: 10)
        let initial = TaskExporter.makeBackupTask(task)
        task.executionCount = 9
        let current = TaskExporter.makeBackupTask(task)
        #expect(DatabaseBackup.computeContentHash(tasks: [initial]) != DatabaseBackup.computeContentHash(tasks: [current]))
        #expect(TaskExporter.makeExported(task).executionCount == nil)
        let old = root.appendingPathComponent("saved.tasktickbackup")
        let new = root.appendingPathComponent("2026-01-01T01-02-03Z.tasktickbackup")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        func write(_ item: TaskExporter.ExportedTask, at date: Date, to url: URL) throws {
            let payload = BackupPayload(format: BackupPayload.currentFormat, appVersion: "test",
                                        exportDate: date, taskCount: 1, tasks: [item], contentHash: nil)
            try encoder.encode(payload).write(to: url)
        }
        try write(initial, at: Date(timeIntervalSince1970: 123), to: old)
        try write(current, at: Date(), to: new)
        #expect(DatabaseBackup.entries(in: root, legacyStoreName: "default.store").first?.url.lastPathComponent == new.lastPathComponent)
        DatabaseBackup.pruneOldBackups(in: root, keeping: 1, legacyStoreName: "default.store")
        #expect(!fm.fileExists(atPath: old.path))
        try write(initial, at: Date().addingTimeInterval(3600), to: old)
        DatabaseBackup.pruneOldBackups(in: root, keeping: 1, legacyStoreName: "default.store", protecting: new)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let stored = try decoder.decode(BackupPayload.self, from: Data(contentsOf: new))
        let restored = TaskExporter.makeTask(from: try #require(stored.tasks.first))
        #expect(restored.executionCount == 9)
        #expect(restored.endRepeatCount == 10)
        #expect(!fm.fileExists(atPath: old.path))
    }

    @Test("Only committed restores remove the previous execution files", arguments: [true, false])
    @MainActor
    func cleanupAfterCommit(_ success: Bool) throws {
        let root = try temporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let container = try memoryContainer()
        let context = container.mainContext
        let task = ScheduledTask(name: "old")
        context.insert(task)
        let log = ExecutionLog(task: task)
        log.status = .success
        let url = root.appendingPathComponent("old.log")
        let custom = root.appendingPathComponent("custom.log")
        try Data().write(to: url)
        try Data().write(to: custom)
        log.outputFilePath = url.path
        task.serviceLogPath = custom.path
        context.insert(log)
        try context.save()
        let payload = BackupPayload(format: BackupPayload.currentFormat, appVersion: "test",
                                    exportDate: Date(), taskCount: 0, tasks: [], contentHash: nil)
        _ = DatabaseBackup.applyPayloadOnBackground(payload, in: context) { context in
            guard success else { throw CocoaError(.fileWriteUnknown) }
            try context.save()
        }
        #expect(fm.fileExists(atPath: url.path) == !success)
        #expect(fm.fileExists(atPath: custom.path))
        #expect(try context.fetchCount(FetchDescriptor<ExecutionLog>()) == (success ? 0 : 1))
    }

    @Test("Mixed history deletion preserves a running process and its recovery information")
    @MainActor
    func mixedDeletion() throws {
        let container = try memoryContainer()
        let context = container.mainContext
        let task = ScheduledTask(name: "running")
        task.executionCount = 2
        context.insert(task)
        let running = ExecutionLog(task: task)
        running.pid = getpid()
        running.processStartTime = ProcessReconciler.startTime(pid: getpid())
        let ended = ExecutionLog(task: task)
        ended.status = .success
        context.insert(running)
        context.insert(ended)
        try context.save()
        LogDeletion.delete([running], in: context)
        #expect(task.executionCount == 2)
        LogDeletion.delete([running, ended], in: context)
        #expect(task.executionCount == 1)
        #expect(try context.fetchCount(FetchDescriptor<ExecutionLog>()) == 1)
        let executor = ScriptExecutor()
        executor.reconcileRunningLogs(in: context)
        #expect(executor.adoptedProcesses[task.id]?.pid == getpid())
    }

    @Test("Global filters run before the display limit and all-history export has no limit")
    func historyLimit() throws {
        let container = try memoryContainer()
        let context = ModelContext(container)
        let task = ScheduledTask()
        context.insert(task)
        for n in 0...2_000 {
            let log = ExecutionLog(task: task)
            log.startedAt = Date(timeIntervalSince1970: Double(n))
            log.status = n == 0 ? .failure : .success
            context.insert(log)
        }
        try context.save()
        #expect(try context.fetch(LogListView.descriptor(status: nil, limited: true)).count == 2_000)
        #expect(try context.fetch(LogListView.descriptor(status: .failure, limited: true)).count == 1)
        var exported = 0
        try context.enumerate(LogListView.descriptor(status: nil, limited: false), batchSize: 100) { _ in
            exported += 1
        }
        #expect(exported == 2_001)
    }

    private func memoryContainer() throws -> ModelContainer {
        try ModelContainer(for: ScheduledTask.self, ExecutionLog.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }
}
