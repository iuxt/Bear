import Foundation
import SwiftData
import Testing
import TaskTickCore
@testable import TaskTickApp

@Suite("Scheduling and execution regressions")
struct ExecutionRegressionTests {
    @Test("Large scripts with an early syntax error return a diagnostic")
    func earlyExit() async {
        let body = "#!/bin/bash\nthen\n" + String(repeating: "echo ok\n", count: 12_000)
        let result = await ScriptValidator.validate(scriptBody: body, uiShell: "/bin/bash")
        guard case .error(let message) = result else { Issue.record("Missing syntax error"); return }
        #expect(message.contains("then"))
    }

    @Test("Read failures, missing lines, changed snapshots and empty selections never install crontab")
    func failedRead() throws {
        let snapshot = "@daily echo test\n"
        let entries = CrontabImporter.parseSnapshot(snapshot)
        var installs = 0
        func install(_ body: String) -> Bool { installs += 1; return true }
        for output in ["", "# removed\n", snapshot + "# external edit\n", "@daily echo other\n"] {
            #expect(!CrontabImporter.commentOutEntriesBlocking(entries, read: { output }, install: install))
        }
        #expect(!CrontabImporter.commentOutEntriesBlocking(entries, read: { throw CocoaError(.fileReadUnknown) }, install: install))
        #expect(!CrontabImporter.commentOutEntriesBlocking([], read: { snapshot }, install: install))
        #expect(!CrontabImporter.commentOutEntriesBlocking(entries + entries, read: { snapshot }, install: install))
        #expect(installs == 0)
        #expect(!CrontabImporter.commentOutEntriesBlocking(entries, read: { snapshot }, install: { _ in false }))
    }

    @Test("A failed crontab process or invalid UTF-8 never reaches installation")
    func readProcessFailure() throws {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: script) }
        let entries = CrontabImporter.parseSnapshot("@daily echo test\n")
        for command in ["exit 1", "echo '@daily echo test'; exit 1", "printf '\\377'"] {
            try ("#!/bin/sh\n" + command + "\n").write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            var writes = 0
            let success = CrontabImporter.commentOutEntriesBlocking(entries, read: {
                try CrontabImporter.readSnapshot(executable: script)
            }, install: { _ in writes += 1; return true })
            #expect(!success && writes == 0)
        }
        try "#!/bin/sh\necho '@daily echo test'\n".write(to: script, atomically: false, encoding: .utf8)
        #expect(try CrontabImporter.readSnapshot(executable: script) == "@daily echo test\n")
    }

    @Test("Identical commands in different environments are independently selectable")
    func identicalLines() throws {
        let input = "MODE=a\n@daily ./sync\nMODE=b\n  @daily ./sync\n"
        let entries = CrontabImporter.parseSnapshot(input)
        try #require(entries.count == 2)
        #expect(entries.map(\.lineIndex) == [1, 3])
        #expect(entries[1].environment["MODE"] == "b")
        var result = ""
        let ok = CrontabImporter.commentOutEntriesBlocking([entries[1]], read: { input }) {
            result = $0
            return true
        }
        #expect(ok)
        #expect(result == "MODE=a\n@daily ./sync\nMODE=b\n# [TaskTick imported]   @daily ./sync\n")
    }

    @Test("Cron rejects all empty list items", arguments: [",", ",1", "1,", "1,,2", ",,"])
    func malformedList(_ expression: String) {
        #expect(throws: CronExpression.ParseError.self) {
            try CronExpression(parsing: "\(expression) * * * *")
        }
    }

    @Test("Leap-day search includes the boundary, even across 2100", arguments: [(2024, 2028), (2096, 2104)])
    func leapDay(_ years: (Int, Int)) throws {
        let cron = try CronExpression(parsing: "0 9 29 2 *")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        func feb29(_ year: Int) -> Date {
            calendar.date(from: DateComponents(year: year, month: 2, day: 29, hour: 9))!
        }
        #expect(cron.nextFireDate(after: feb29(years.0), calendar: calendar) == feb29(years.1))
    }

    @Test("Additional times use the same minute precision as the anchor")
    @MainActor
    func firstMinute() throws {
        let first = try #require(ISO8601DateFormatter().date(from: "2026-02-03T09:00:00Z"))
        let task = ScheduledTask(scheduledDate: first.addingTimeInterval(35.5), repeatType: .daily)
        task.timeZoneIdentifier = "UTC"
        task.additionalTimes = [DateComponents(hour: 8, minute: 30), DateComponents(hour: 18, minute: 0)]
        let scheduler = TaskScheduler()
        #expect(scheduler.computeNextRunDate(for: task, after: first.addingTimeInterval(-3600)) == first)
        #expect(scheduler.computeNextRunDate(for: task, after: first) == first.addingTimeInterval(9 * 3600))
    }

    @Test("A manual run crossing the only due occurrence re-arms scheduling",
          arguments: [(5, false, false), (5, false, true), (120, true, false), (120, false, false)])
    @MainActor
    func manualOverlap(_ scenario: (Int, Bool, Bool)) async throws {
        let container = try memoryContainer()
        let context = container.mainContext
        let executor = ScriptExecutor()
        let scheduler = TaskScheduler(executor: executor)
        scheduler.configure(modelContext: context)
        scheduler.isRunning = true
        let gate = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let task = ScheduledTask(name: UUID().uuidString,
            scriptBody: "while [ ! -f \(ScriptExecutor.singleQuoted(gate.path)) ]; do /bin/sleep 0.05; done",
            shell: "/bin/sh", timeoutSeconds: 12, notifyOnSuccess: false, notifyOnFailure: false)
        task.intervalSeconds = 300
        task.scheduledDate = nil
        task.runMissedExecution = scenario.1
        context.insert(task)
        if scenario.2 {
            let future = ScheduledTask(name: "later")
            future.nextRunAt = Date().addingTimeInterval(3600)
            context.insert(future)
        }
        try context.save()
        defer {
            scheduler.stop()
            executor.cancelAll()
            try? FileManager.default.removeItem(at: gate)
            LogFileWriter.deleteFile(for: task.name, taskId: task.id,
                                     executionFilePaths: task.executionLogs.compactMap(\.outputFilePath))
        }
        let run = Task { @MainActor in _ = await executor.execute(task: task, modelContext: context) }
        let deadline = Date().addingTimeInterval(8)
        while executor.runningProcesses[task.id] == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(scheduler.runningTaskIDs.contains(task.id))
        task.nextRunAt = Date().addingTimeInterval(-Double(scenario.0))
        try context.save()
        scheduler.rebuildSchedule()
        try Data().write(to: gate)
        await run.value
        let finished = Date().addingTimeInterval(8)
        while scheduler.runningTaskIDs.contains(task.id), Date() < finished {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!scheduler.runningTaskIDs.contains(task.id))
        #expect(task.executionCount == (scenario.0 <= 60 || scenario.1 ? 2 : 1))
        #expect((task.nextRunAt ?? .distantPast) > Date())
    }

    @Test("Startup respects a manual stop and a duplicate only restarts after manual launch")
    @MainActor
    func serviceLifecycle() async throws {
        let container = try memoryContainer()
        let context = container.mainContext
        let executor = ScriptExecutor()
        let scheduler = TaskScheduler(executor: executor, isLaunchAtLoginEnabled: { true })
        scheduler.configure(modelContext: context)
        scheduler.isRunning = true
        defer { scheduler.stop(); executor.cancelAll() }
        let original = ScheduledTask(name: "service", scriptBody: "exit 0", shell: "/bin/sh",
                                     notifyOnSuccess: false, notifyOnFailure: false)
        original.isBackgroundService = true
        original.isManualOnly = true
        original.serviceLogEnabled = false
        original.serviceAutoStart = true
        original.serviceRestartPolicy = .always
        original.serviceLogPath = "/unused"
        context.insert(original)
        let copy = TaskListView.duplicate(original)
        context.insert(copy)
        try context.save()
        #expect(copy.isEnabled && !copy.serviceAutoStart && copy.serviceLogPath == nil)
        executor.cancel(taskId: original.id)
        scheduler.startBackgroundServices()
        #expect(scheduler.runningTaskIDs.isEmpty)
        _ = await executor.execute(task: copy, modelContext: context)
        #expect(executor.serviceRestartDates[copy.id] != nil)
        executor.cancel(taskId: copy.id)
        LiveOutputManager.shared.stopTracking(taskId: copy.id)
    }

    @Test("The process fingerprint uses kernel seconds and microseconds, independent of time zone")
    func kernelFingerprint() throws {
        let pid = getpid()
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        try #require(proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size)
        let expected = "bsd:\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)"
        #expect(ProcessReconciler.startTime(pid: pid) == expected)
        #expect(ProcessReconciler.Identity(pid: pid, startTime: expected).isCurrent)
        #expect(!ProcessReconciler.Identity(pid: pid, startTime: expected + "1").isCurrent)
    }

    @MainActor
    @Test("A verified legacy ps fingerprint is upgraded during adoption")
    func upgradeFingerprint() throws {
        let container = try memoryContainer()
        let context = container.mainContext
        let task = ScheduledTask(name: "legacy")
        context.insert(task)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-p", String(getpid()), "-o", "lstart="]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let log = ExecutionLog(task: task)
        log.pid = getpid()
        log.processStartTime = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        context.insert(log)
        try context.save()
        let executor = ScriptExecutor()
        executor.reconcileRunningLogs(in: context)
        #expect(log.processStartTime == ProcessReconciler.startTime(pid: getpid()))
        #expect(executor.adoptedProcesses[task.id]?.isCurrent == true)
    }

    private func memoryContainer() throws -> ModelContainer {
        try ModelContainer(for: ScheduledTask.self, ExecutionLog.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }
}
