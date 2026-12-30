import BearCore
import Foundation
import SwiftData
import Testing
@testable import BearApp

@Suite("File-backed execution output")
struct StoredLogOutputTests {
    @Test("Only exact matches are reduced and modified files fall back to valid Unicode previews")
    func verifiedRanges() throws {
        let stdout = String(repeating: "任务🙂", count: 3000)
        let stderr = String(repeating: "error!", count: 2000)
        let bytes = Data(("header\n" + stderr + "\n" + stdout).utf8)
        let saved = StoredLogOutput(stdout: stdout, stderr: stderr, file: bytes)
        #expect(saved.ranges != nil)
        let preview = try #require(saved.stdout)
        #expect(preview.utf8.count <= 8192 && stdout.hasSuffix(preview))
        #expect(saved.resolved(from: bytes).preferredText == stdout)
        let errorsOnly = StoredLogOutput(stdout: "", stderr: stderr, file: bytes)
        #expect(errorsOnly.resolved(from: bytes).preferredText == stderr)
        #expect(saved.resolved(from: bytes).stdout == stdout)
        #expect(saved.resolved(from: bytes).stderr == stderr)
        #expect(saved.resolved(from: nil).stdout == preview)
        #expect(saved.resolved(from: Data(bytes.prefix(6))).stdout == preview)
        var modified = bytes
        modified[modified.endIndex - 1] = 65
        #expect(saved.resolved(from: modified).stdout == preview)
        #expect(saved.resolved(from: modified).stderr == stderr)
        let mixed = StoredLogOutput(stdout: stdout, stderr: stderr, file: Data((stdout + "error").utf8))
        #expect(mixed.stderr == stderr && mixed.stdout == preview)
        let noFile = StoredLogOutput(stdout: stdout, stderr: stderr)
        #expect(noFile.stdout == stdout && noFile.stderr == stderr && noFile.ranges == nil)
        let long = ExecutionLog.truncateOutput(String(repeating: "你🙂", count: 100_000))
        #expect(long.utf8.count <= ExecutionLog.maxOutputSize && !long.contains("�"))
    }

    @Test("Scheduled large output stays available after save, archive replacement, and file removal")
    @MainActor
    func roundTrip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        atexit_b { @Sendable in try? FileManager.default.removeItem(at: root) }
        let container = try BearStore.open(at: root.appendingPathComponent("roundtrip.store"))
        let context = container.mainContext
        let task = ScheduledTask(name: UUID().uuidString, scriptBody: "printf '%20000s' x | tr ' ' a",
                                 shell: "/bin/sh", notifyOnSuccess: false, notifyOnFailure: false)
        context.insert(task)
        let log = await ScriptExecutor().execute(task: task, modelContext: context)
        let file = URL(fileURLWithPath: try #require(log.outputFilePath))
        defer {
            try? FileManager.default.removeItem(at: file)
            LogFileWriter.removeEmptyDirectory(file.deletingLastPathComponent())
        }
        try #require(log.status == .success)
        let text = String(repeating: "a", count: 19999) + "x"
        #expect(log.stdout?.utf8.count == 8192)
        #expect(StoredLogOutput(log).resolved(at: file.path).stdout == text)
        let archive = root.appendingPathComponent("roundtrip.bearrecords")
        try RecordArchive.write(from: context, to: archive)
        try RecordArchive(reading: archive).replaceRecords(in: context, logRoot: root)
        let read = ModelContext(container)
        let restored = try #require(read.fetch(FetchDescriptor<ExecutionLog>()).first)
        let path = try #require(restored.outputFilePath)
        #expect(restored.stdout?.utf8.count == 8192)
        #expect(StoredLogOutput(restored).resolved(at: path).stdout == text)
        try FileManager.default.removeItem(atPath: path)
        #expect(StoredLogOutput(restored).resolved(at: path).stdout == restored.stdout)
    }
}
