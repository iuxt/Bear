import BearCore
import CryptoKit
import Foundation
import SwiftData

/// A .bearrecords file contains a JSON header, one JSON line per execution,
/// then the SHA-256 of all preceding bytes. Process large output files one
/// run at a time. Dates use Foundation's native precision, including fractions.
struct RecordArchive: Sendable {
    static let fileExtension = "bearrecords"
    private static let format = "bear-records-v1"
    private static let newline = Data([0x0a])
    private let header: Header
    private let history: Data
    var taskCount: Int { header.tasks.count }
    private let logIDs: Set<UUID>
    var logCount: Int { logIDs.count }

    /// The live database was replaced, but the independent read-back failed.
    /// Callers must discard stale models and reconcile the new store.
    struct CommittedRestoreError: Error {
        let underlying: Error
    }

    private struct Header: Codable {
        let format: String
        let exportDate: Date
        let tasks: [TaskRecord]

        func validate() throws -> Set<UUID> {
            let ids = Set(tasks.map(\.id))
            guard format == RecordArchive.format, ids.count == tasks.count,
                  tasks.allSatisfy({ $0.executionCount >= 0 }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return ids
        }
    }

    private struct TaskRecord: Codable {
        let id: UUID
        let configuration: TaskConfiguration
        let updatedAt: Date
        let lastRunAt: Date?
        let lastManualRunAt: Date?
        let executionCount: Int

        init(_ task: ScheduledTask) {
            id = task.id
            configuration = TaskConfiguration(task)
            updatedAt = task.updatedAt
            lastRunAt = task.lastRunAt
            lastManualRunAt = task.lastManualRunAt
            executionCount = task.executionCount
        }

        func makeTask() -> ScheduledTask {
            let task = configuration.makeTask()
            // The UUID links history and identifies the owner of custom service logs.
            task.id = id
            task.updatedAt = updatedAt
            task.lastRunAt = lastRunAt
            task.lastManualRunAt = lastManualRunAt
            task.executionCount = executionCount
            return task
        }
    }

    private struct Run: Codable {
        let id: UUID
        let taskID: UUID?
        let startedAt: Date
        let finishedAt: Date?
        let status: ExecutionStatus
        let exitCode: Int?
        let stdout: String?
        let stderr: String?
        let durationMs: Int?
        let triggeredBy: TriggerType
        let outputFileDeleted: Bool
        let output: Data?

        init(_ log: ExecutionLog) throws {
            id = log.id
            taskID = log.task?.id
            startedAt = log.startedAt
            finishedAt = log.finishedAt
            status = log.status
            exitCode = log.exitCode
            durationMs = log.durationMs
            triggeredBy = log.triggeredBy
            outputFileDeleted = log.outputFileDeleted
            // A run's file can contain much more than the truncated database output.
            if !outputFileDeleted, let path = log.outputFilePath,
               FileManager.default.fileExists(atPath: path) {
                let url = URL(fileURLWithPath: path)
                guard LogFileWriter.owns(url, owner: nil) else { throw CocoaError(.fileReadNoPermission) }
                output = try Data(contentsOf: url)
            } else {
                output = nil
            }
            // Preserve the v1 archive format, including separate stream text.
            let streams = StoredLogOutput(log).resolved(from: output)
            stdout = streams.stdout
            stderr = streams.stderr
        }

        func insert(task: ScheduledTask?, into context: ModelContext, directory: URL?, asOf date: Date) throws {
            let log = ExecutionLog(task: task, triggeredBy: triggeredBy)
            log.id = id
            log.startedAt = startedAt
            // A snapshot cannot transfer ownership of a running process or PID.
            log.status = status == .running ? .cancelled : status
            log.finishedAt = status == .running ? max(startedAt, date) : finishedAt
            log.exitCode = exitCode
            StoredLogOutput(stdout: stdout, stderr: stderr, file: output).apply(to: log)
            log.durationMs = durationMs
            log.outputFileDeleted = outputFileDeleted
            if let output, let directory {
                let url = LogFileWriter.executionFileURL(in: directory, logId: id, startedAt: startedAt)
                try output.write(to: url, options: .withoutOverwriting)
                log.outputFilePath = url.path
            }
            context.insert(log)
        }
    }

    @discardableResult
    static func write(from context: ModelContext, to url: URL) throws -> (tasks: Int, logs: Int) {
        let tasks = try context.fetch(FetchDescriptor<ScheduledTask>()).map(TaskRecord.init)
        let header = Header(format: format, exportDate: Date(), tasks: tasks)
        let ids = try header.validate()
        let fm = FileManager.default
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".bear-\(UUID())")
        guard fm.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        defer { try? fm.removeItem(at: temporary) }
        let file = try FileHandle(forWritingTo: temporary)
        defer { try? file.close() }
        let encoder = JSONEncoder()
        var hash = SHA256()
        func append(_ item: some Encodable) throws {
            var data = try encoder.encode(item)
            data.append(newline)
            hash.update(data: data)
            try file.write(contentsOf: data)
        }
        try append(header)
        var seen = Set<UUID>()
        try context.enumerate(FetchDescriptor<ExecutionLog>(), batchSize: 100) { log in
            let run = try Run(log)
            guard seen.insert(run.id).inserted, run.taskID.map(ids.contains) ?? true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try append(run)
        }
        try file.write(contentsOf: Data(hash.finalize()))
        try file.close()
        // Atomic replacement also protects an earlier export on a failed write.
        guard rename(temporary.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return (tasks.count, seen.count)
    }

    init(reading url: URL) throws {
        // Keep a private snapshot between validation, confirmation and restore.
        // The mapping survives unlink, even if the selected file is later replaced.
        let fm = FileManager.default
        let copy = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        try fm.copyItem(at: url, to: copy)
        defer { try? fm.removeItem(at: copy) }
        let data = try Data(contentsOf: copy, options: .mappedIfSafe)
        let body = data.dropLast(SHA256.byteCount)
        guard let firstLine = body.range(of: Self.newline),
              SHA256.hash(data: body).elementsEqual(data.suffix(SHA256.byteCount)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let header = try JSONDecoder().decode(Header.self, from: body[..<firstLine.lowerBound])
        let ids = try header.validate()
        let history = body[firstLine.upperBound...]
        var seen = Set<UUID>()
        try Self.forEachRun(in: history) { run in
            guard seen.insert(run.id).inserted, run.taskID.map(ids.contains) ?? true,
                  !(run.outputFileDeleted && run.output != nil) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        self.header = header
        self.history = history
        logIDs = seen
    }

    private static func forEachRun(in data: Data, _ visit: (Run) throws -> Void) throws {
        let decoder = JSONDecoder()
        var remaining = data
        while !remaining.isEmpty {
            guard let end = remaining.range(of: newline) else { throw CocoaError(.fileReadCorruptFile) }
            try visit(decoder.decode(Run.self, from: remaining[..<end.lowerBound]))
            remaining = remaining[end.upperBound...]
        }
    }

    /// Never use a path from the input file. Staged outputs become durable
    /// when the live context saves or the verified recovery store is installed.
    func replaceRecords(
        in context: ModelContext, logRoot: URL? = nil,
        commit: (ModelContext) throws -> Void = { try $0.save() },
        installStagedStore: (() throws -> Void)? = nil
    ) throws {
        let oldTasks = try context.fetch(FetchDescriptor<ScheduledTask>())
        let oldLogs = try context.fetch(FetchDescriptor<ExecutionLog>())
        let paths = oldLogs.compactMap(\.outputFilePath)
        var tasks: [UUID: ScheduledTask] = [:]
        for item in header.tasks {
            let task = item.makeTask()
            context.insert(task)
            tasks[task.id] = task
        }
        var directory: URL?
        var liveStoreCommitted = false
        do {
            try Self.forEachRun(in: history) { run in
                if run.output != nil && directory == nil {
                    guard let root = logRoot ?? LogFileWriter.logsDirectory() else {
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    let folder = root.appendingPathComponent("import-\(UUID())", isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                            attributes: [.posixPermissions: 0o700])
                    directory = folder
                }
                try run.insert(task: run.taskID.flatMap { tasks[$0] }, into: context,
                               directory: directory, asOf: header.exportDate)
            }
            // Deleting tasks cascades to linked runs. Also remove unlinked history.
            for log in oldLogs where log.task == nil { context.delete(log) }
            for task in oldTasks { context.delete(task) }
            try commit(context)
            liveStoreCommitted = installStagedStore == nil
            try verifyReplacement(in: context.container, taskIDs: Set(tasks.keys))
            try installStagedStore?()
        } catch {
            if liveStoreCommitted { throw CommittedRestoreError(underlying: error) }
            context.rollback()
            if let directory { try? FileManager.default.removeItem(at: directory) }
            throw error
        }
        for path in paths {
            let file = URL(fileURLWithPath: path)
            try? LogFileWriter.removeFile(file)
            LogFileWriter.removeEmptyDirectory(file.deletingLastPathComponent())
        }
    }

    /// A fresh context also sees writes made outside the application's restore gate.
    private func verifyReplacement(in container: ModelContainer, taskIDs: Set<UUID>) throws {
        let check = ModelContext(container)
        var taskRequest = FetchDescriptor<ScheduledTask>()
        taskRequest.propertiesToFetch = [\.id]
        let savedTasks = try check.fetch(taskRequest)
        guard savedTasks.count == taskCount, Set(savedTasks.map(\.id)) == taskIDs else {
            throw CocoaError(.fileWriteUnknown)
        }
        var remaining = logIDs
        var logRequest = FetchDescriptor<ExecutionLog>()
        logRequest.propertiesToFetch = [\.id]
        try check.enumerate(logRequest, batchSize: 256) { row in
            guard remaining.remove(row.id) != nil else { throw CocoaError(.fileWriteUnknown) }
        }
        guard remaining.isEmpty else { throw CocoaError(.fileWriteUnknown) }
    }
}
