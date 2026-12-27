import Foundation
import SwiftData
import Testing
import BearCore
@testable import BearApp

@Suite("File ownership and record replacement")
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
        // Exercise the writer even if parallel SwiftData tests occupy all
        // the shared workers. Keep the timeout as a guard against spinning.
        Thread.detachNewThread {
            writer.append(Data("中".utf8))
            done.signal()
        }
        let completed = done.wait(timeout: .now() + 2)
        try fm.moveItem(at: moved, to: folder)
        try #require(completed == .success)
        #expect(writer.writeFailed)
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
        let urlForImport = root.appendingPathComponent("empty.bearrecords")
        try RecordArchive.write(from: ModelContext(try memoryContainer()), to: urlForImport)
        let archive = try RecordArchive(reading: urlForImport)
        if success {
            try archive.replaceRecords(in: context)
        } else {
            #expect(throws: (any Error).self) {
                try archive.replaceRecords(in: context) { _ in throw CocoaError(.fileWriteUnknown) }
            }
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

    @Test("Manual deletion after retention refunds only the selected completed executions")
    @MainActor
    func deletionAfterRetention() async throws {
        let container = try memoryContainer()
        let context = container.mainContext
        let task = ScheduledTask(name: "limited", repeatType: .everyMinute,
                                 endRepeatType: .afterCount, endRepeatCount: 100)
        task.executionCount = 99
        let pending = Date().addingTimeInterval(120)
        task.nextRunAt = pending
        context.insert(task)
        let cutoff = Date(timeIntervalSince1970: 100)
        for index in 0..<99 {
            let log = ExecutionLog(task: task)
            log.status = .success
            log.startedAt = index < 97 ? .distantPast : cutoff
            context.insert(log)
        }
        try context.save()
        let deleted = await LogRetentionManager.deleteExpiredLogs(in: container, before: cutoff)
        #expect(deleted == 97)
        #expect(task.executionCount == 99)
        let survivor = try #require(context.fetch(ExecutionLog.history(for: task.id)).first)
        LogDeletion.delete([survivor, survivor], in: context)
        #expect(task.executionCount == 98)
        #expect(task.nextRunAt == pending)
        let saved = ModelContext(container)
        #expect(try saved.fetchCount(FetchDescriptor<ExecutionLog>()) == 1)
        #expect(try saved.fetch(FetchDescriptor<ScheduledTask>()).first?.executionCount == 98)
    }

    @Test("ZIP exports retain same-second logs differing only by case or a numeric suffix")
    @MainActor
    func distinctArchiveEntries() throws {
        let root = try temporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let container = try memoryContainer()
        let context = container.mainContext
        let names = ["Build", "build", "Build-2", "BUILD", "Test"]
        let logs = names.map { name in
            let task = ScheduledTask(name: name)
            context.insert(task)
            let log = ExecutionLog(task: task)
            log.status = .success
            log.startedAt = Date(timeIntervalSince1970: 100)
            log.stdout = "output \(name)"
            context.insert(log)
            return log
        }
        try context.save()
        let zip = root.appendingPathComponent("logs.zip")
        try LogExporter.makeZip(folderName: "History", logs: { visit in
            for log in logs { try visit(log) }
        }, to: zip)
        let extract = Process()
        extract.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        extract.arguments = ["-x", "-k", zip.path, root.path]
        try extract.run()
        extract.waitUntilExit()
        try #require(extract.terminationStatus == 0)
        let files = try fm.contentsOfDirectory(at: root.appendingPathComponent("History"),
                                               includingPropertiesForKeys: nil).filter { $0.pathExtension == "log" }
        #expect(Set(files.map { $0.lastPathComponent.lowercased() }).count == names.count)
        let outputs = try files.map { try String(contentsOf: $0, encoding: .utf8).components(separatedBy: "\n").last ?? "" }
        #expect(Set(outputs) == Set(names.map { "output \($0)" }))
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
