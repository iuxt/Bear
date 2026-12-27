import BearCore
import Foundation
import SwiftData
import Testing
@testable import BearApp

@Suite("Manual record transfer")
struct RecordArchiveTests {
    private func memoryStore() throws -> ModelContainer {
        try ModelContainer(for: ScheduledTask.self, ExecutionLog.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    @Test("Archived tasks preserve schedule and notification settings")
    func taskSettings() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = ModelContext(try memoryStore())
        let task = ScheduledTask(name: "Configured", scriptBody: "echo ok", timeoutSeconds: 120,
                                 notifyOnSuccess: false, notifyOnFailure: true)
        task.notifyOnAction = true
        task.hasDate = false
        task.hasTime = false
        task.notifyOnlyWhenOutput = true
        task.strongReminder = true
        task.notificationTemplateEnabled = true
        task.notificationTemplate = "Result: {{output}}"
        context.insert(task)
        try context.save()

        let url = root.appendingPathComponent("settings.bearrecords")
        try RecordArchive.write(from: context, to: url)
        try RecordArchive(reading: url).replaceRecords(in: context, logRoot: root)
        let restored = try #require(context.fetch(FetchDescriptor<ScheduledTask>()).first)
        #expect(restored.name == "Configured")
        #expect(restored.scriptBody == "echo ok")
        #expect(restored.timeoutSeconds == 120)
        #expect(!restored.hasDate && !restored.hasTime)
        #expect(!restored.notifyOnSuccess && restored.notifyOnFailure)
        #expect(restored.notifyOnAction && restored.notifyOnlyWhenOutput)
        #expect(restored.strongReminder && restored.notificationTemplateEnabled)
        #expect(restored.notificationTemplate == "Result: {{output}}")
    }

    @Test("Round trip preserves task identity, history and output beyond the display limit")
    func roundTrip() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = ModelContext(try memoryStore())
        let task = ScheduledTask(name: "same", scriptBody: "echo 1")
        let other = ScheduledTask(name: "same", scriptBody: "echo 2")
        other.isManualOnly = true
        task.executionCount = 4321
        task.lastRunAt = Date(timeIntervalSinceReferenceDate: 123.125)
        task.lastManualRunAt = Date(timeIntervalSinceReferenceDate: 43.75)
        task.environmentVariables = ["SAMPLE": "值"]
        context.insert(task)
        context.insert(other)
        let file = root.appendingPathComponent("full.log")
        let bytes = Data(repeating: 65, count: ExecutionLog.maxOutputSize + 100)
        try bytes.write(to: file)
        let first = ExecutionLog(task: task, triggeredBy: .schedule)
        first.startedAt = Date(timeIntervalSinceReferenceDate: 123.0625)
        first.status = .failure
        first.exitCode = 2
        first.durationMs = 125
        first.finishedAt = first.startedAt.addingTimeInterval(0.125)
        first.stdout = "shortened\noutput"
        first.stderr = "错误"
        first.outputFilePath = file.path
        context.insert(first)
        let active = ExecutionLog(task: other)
        active.pid = 999
        active.processStartTime = "old"
        context.insert(active)
        let orphan = ExecutionLog()
        orphan.outputFileDeleted = true
        orphan.status = .success
        context.insert(orphan)
        for _ in 0..<2000 {
            let log = ExecutionLog(task: task)
            log.status = .success
            context.insert(log)
        }
        try context.save()
        let ids = (task.id, other.id, first.id, active.id, orphan.id)
        let url = root.appendingPathComponent("export.bearrecords")
        let counts = try RecordArchive.write(from: context, to: url)
        #expect(counts == (2, 2003))
        let archive = try RecordArchive(reading: url)
        try Data("replaced after confirmation".utf8).write(to: url)
        try archive.replaceRecords(in: context, logRoot: root)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let restored = ModelContext(context.container)
        let tasks = try restored.fetch(FetchDescriptor<ScheduledTask>())
        #expect(tasks.count == 2)
        let one = try #require(tasks.first { $0.id == ids.0 })
        #expect(one.executionCount == 4321)
        #expect(one.lastRunAt == Date(timeIntervalSinceReferenceDate: 123.125))
        #expect(one.lastManualRunAt == Date(timeIntervalSinceReferenceDate: 43.75))
        #expect(one.environmentVariables == ["SAMPLE": "值"])
        #expect(one.executionLogs.count == 2001)
        let logs = try restored.fetch(FetchDescriptor<ExecutionLog>())
        #expect(logs.count == 2003)
        let saved = try #require(logs.first { $0.id == ids.2 })
        #expect(saved.task === one)
        #expect(saved.startedAt == Date(timeIntervalSinceReferenceDate: 123.0625))
        #expect(saved.finishedAt == saved.startedAt.addingTimeInterval(0.125))
        #expect(saved.status == .failure && saved.triggeredBy == .schedule)
        #expect(saved.durationMs == 125 && saved.exitCode == 2)
        #expect(saved.stdout == "shortened\noutput" && saved.stderr == "错误")
        let output = try #require(saved.outputFilePath)
        #expect(try Data(contentsOf: URL(fileURLWithPath: output)) == bytes)
        let stopped = try #require(logs.first { $0.id == ids.3 })
        #expect(stopped.task?.id == ids.1)
        #expect(stopped.status == .cancelled && stopped.finishedAt != nil)
        #expect(stopped.pid == nil && stopped.processStartTime == nil)
        let unlinked = try #require(logs.first { $0.id == ids.4 })
        #expect(unlinked.task == nil && unlinked.outputFileDeleted)
    }

    @Test("Corrupt archives are rejected and a failed save removes staged files only")
    func safety() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = ModelContext(try memoryStore())
        let task = ScheduledTask(name: "original")
        context.insert(task)
        let log = ExecutionLog(task: task)
        log.status = .success
        log.stdout = "history"
        let file = root.appendingPathComponent("old.log")
        try Data("file".utf8).write(to: file)
        log.outputFilePath = file.path
        context.insert(log)
        try context.save()
        let url = root.appendingPathComponent("archive.bearrecords")
        try RecordArchive.write(from: context, to: url)
        let archive = try RecordArchive(reading: url)
        var data = try Data(contentsOf: url)
        let range = try #require(data.range(of: Data("history".utf8)))
        data[range.lowerBound] = 65
        try data.write(to: url)
        #expect(throws: (any Error).self) { try RecordArchive(reading: url) }
        try data.dropLast(60).write(to: url)
        #expect(throws: (any Error).self) { try RecordArchive(reading: url) }
        #expect(throws: (any Error).self) {
            try archive.replaceRecords(in: context, logRoot: root) { _ in
                throw CocoaError(.fileWriteUnknown)
            }
        }
        #expect(try context.fetch(FetchDescriptor<ScheduledTask>()) == [task])
        #expect(try context.fetch(FetchDescriptor<ExecutionLog>()) == [log])
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["archive.bearrecords", "old.log"])
    }

    @Test("Read-back failures retain live outputs but never install or retain a rejected staging store",
          arguments: [false, true])
    func failedVerification(_ staged: Bool) throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = ModelContext(try memoryStore())
        let file = root.appendingPathComponent("source.log")
        let bytes = Data("archived output".utf8)
        try bytes.write(to: file)
        let log = ExecutionLog()
        log.status = .success
        log.outputFilePath = file.path
        source.insert(log)
        try source.save()
        let url = root.appendingPathComponent("archive.bearrecords")
        try RecordArchive.write(from: source, to: url)
        let archive = try RecordArchive(reading: url)
        let container = try memoryStore()
        var installed = false
        let install: (() throws -> Void)? = staged ? { installed = true } : nil
        do {
            try archive.replaceRecords(in: ModelContext(container), logRoot: root, commit: { replacement in
                try replacement.save()
                let other = ModelContext(container)
                other.insert(ExecutionLog())
                try other.save()
            }, installStagedStore: install)
            Issue.record("An extra row must fail verification")
        } catch let error as RecordArchive.CommittedRestoreError {
            #expect(!staged)
            #expect((error.underlying as? CocoaError)?.code == .fileWriteUnknown)
        } catch let error as CocoaError {
            #expect(staged)
            #expect(error.code == .fileWriteUnknown)
        }
        #expect(!installed)
        let check = ModelContext(container)
        let rows = try check.fetch(FetchDescriptor<ExecutionLog>())
        let path = try #require(rows.first { $0.id == log.id }?.outputFilePath)
        let restored = URL(fileURLWithPath: path)
        if staged {
            #expect(!FileManager.default.fileExists(atPath: restored.deletingLastPathComponent().path))
        } else {
            #expect(try Data(contentsOf: restored) == bytes)
        }
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test("Recovery mode persists tasks and history")
    func recovery() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = ModelContext(try memoryStore())
        let task = ScheduledTask(name: "restored")
        context.insert(task)
        let log = ExecutionLog(task: task)
        log.status = .timeout
        context.insert(log)
        try context.save()
        let url = root.appendingPathComponent("archive.bearrecords")
        try RecordArchive.write(from: context, to: url)
        let destination = root.appendingPathComponent("bear.store")
        try StoreRecovery.restore(RecordArchive(reading: url), to: destination, logRoot: root)
        let schema = Schema([ScheduledTask.self, ExecutionLog.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: destination)])
        let recovered = try ModelContext(container).fetch(FetchDescriptor<ExecutionLog>())
        #expect(recovered.count == 1)
        #expect(recovered.first?.task?.id == task.id)
        #expect(recovered.first?.status == .timeout)
    }

    @Test("Renaming a task-only backup or choosing a directory cannot import it")
    func unsupportedFiles() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("renamed.bearrecords")
        let json = #"{"format":"bear-backup-v1","appVersion":"1","exportDate":"2026-01-01T00:00:00Z","taskCount":0,"tasks":[]}"#
        try Data(json.utf8).write(to: url)
        #expect(throws: (any Error).self) { try RecordArchive(reading: url) }
        #expect(throws: (any Error).self) { try RecordArchive(reading: root) }
    }

    @Test("Service log ownership and the remaining run budget survive record transfer")
    func serviceAndRunLimit() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = ModelContext(try memoryStore())
        let service = ScheduledTask(name: "service")
        service.isBackgroundService = true
        let file = root.appendingPathComponent("service.log")
        service.serviceLogPath = file.path
        let writer = try #require(LogFileWriter(taskName: service.name, taskId: service.id,
                                                path: file.path, append: true))
        writer.close()
        let limited = ScheduledTask(name: "limited", endRepeatType: .afterCount, endRepeatCount: 10)
        limited.executionCount = 9
        context.insert(service)
        context.insert(limited)
        try context.save()
        let url = root.appendingPathComponent("records.bearrecords")
        try RecordArchive.write(from: context, to: url)
        try RecordArchive(reading: url).replaceRecords(in: context, logRoot: root)
        let tasks = try context.fetch(FetchDescriptor<ScheduledTask>())
        let restoredService = try #require(tasks.first { $0.isBackgroundService })
        #expect(LogFileWriter.owns(file, owner: restoredService.id))
        let restoredTask = try #require(tasks.first { !$0.isBackgroundService })
        #expect(restoredTask.executionCount == 9)
        #expect(restoredTask.endRepeatCount == 10)
    }

    @Test("Reimport replaces the same IDs and an empty archive restores an empty store")
    @MainActor
    func reimport() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try memoryStore()
        let context = container.mainContext
        let url = root.appendingPathComponent("export.bearrecords")
        try RecordArchive.write(from: context, to: url)
        let empty = try RecordArchive(reading: url)
        let task = ScheduledTask(name: "saved")
        let taskID = task.id
        context.insert(task)
        let log = ExecutionLog(task: task)
        log.status = .success
        context.insert(log)
        try context.save()
        try RecordArchive.write(from: context, to: url)
        let snapshot = try RecordArchive(reading: url)
        task.name = "later"
        try context.save()
        for archive in [snapshot, snapshot, empty] {
            try await Task.detached {
                try archive.replaceRecords(in: ModelContext(container), logRoot: root)
            }.value
            let current = try context.fetch(FetchDescriptor<ScheduledTask>())
            #expect(current.count == archive.taskCount)
            #expect(try context.fetchCount(FetchDescriptor<ExecutionLog>()) == archive.logCount)
            if archive.taskCount > 0 {
                #expect(current.first?.name == "saved")
                #expect(current.first?.id == taskID)
                #expect(current.first?.executionLogs.count == 1)
            }
        }
    }

    @Test("Failed export preserves the previous archive")
    func failedExport() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("export.bearrecords")
        let context = ModelContext(try memoryStore())
        let task = ScheduledTask(name: "saved")
        context.insert(task)
        try context.save()
        try RecordArchive.write(from: context, to: url)
        let log = ExecutionLog(task: task)
        log.outputFilePath = root.path
        context.insert(log)
        try context.save()
        #expect(throws: (any Error).self) { try RecordArchive.write(from: context, to: url) }
        let archive = try RecordArchive(reading: url)
        #expect(archive.taskCount == 1)
        #expect(archive.logCount == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["export.bearrecords"])
    }
}
