import Testing
import Foundation
import SwiftData
import BearCore
@testable import BearApp

@Suite("ScriptExecutor Tests")
struct ScriptExecutorTests {
    @Test("Restore drains running processes, rejects new runs, then allows execution again")
    @MainActor
    func restoreDrainsAndSuspendsExecution() async throws {
        let schema = Schema([ScheduledTask.self, ExecutionLog.self])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let executor = ScriptExecutor()
        defer {
            executor.cancelAll()
            executor.resumeAfterRestore()
        }
        let task = ScheduledTask(
            name: "restore-running", scriptBody: "sleep 30", shell: "/bin/sh",
            timeoutSeconds: 60, notifyOnSuccess: false, notifyOnFailure: false
        )
        context.insert(task)
        let run = Task { @MainActor in
            _ = await executor.execute(task: task, modelContext: context)
        }
        // Always join the task before any assertion can throw and tear down
        // the SwiftData container while PID registration is queued.
        let startedProcess = try? await waitForProcess(taskId: task.id, in: executor)
        await executor.suspendAndDrainForRestore()
        await run.value
        let process = try #require(startedProcess)
        let pid = process.processIdentifier
        let log = try #require(task.executionLogs.first)
        #expect(log.status == .cancelled)
        #expect(log.finishedAt != nil)
        #expect(!process.isRunning)
        #expect(!ProcessReconciler.isAlive(pid: pid))
        #expect(executor.runningProcesses.isEmpty)
        #expect(!TaskScheduler.shared.runningTaskIDs.contains(task.id))

        let count = try context.fetchCount(FetchDescriptor<ExecutionLog>())
        task.scriptBody = "echo resumed"
        let blocked = await executor.execute(task: task, modelContext: context)
        #expect(blocked.status == .cancelled)
        #expect(try context.fetchCount(FetchDescriptor<ExecutionLog>()) == count)

        executor.resumeAfterRestore()
        let resumed = await executor.execute(task: task, modelContext: context)
        #expect(resumed.status == .success)
        #expect(resumed.stdout == "resumed")

        // A queued request retaining an old task cannot resurrect it after restore.
        context.delete(task)
        try context.save()
        let stale = await executor.execute(task: task, modelContext: context)
        #expect(stale.status == .cancelled)
        #expect(try context.fetchCount(FetchDescriptor<ExecutionLog>()) == 0)
    }

    @Test("Executor singleton exists")
    @MainActor
    func executorExists() {
        #expect(ScriptExecutor.shared === ScriptExecutor.shared)
    }

    @Test("A ninth bounded execution does not block the main actor")
    @MainActor
    func boundedQueueDoesNotBlockMainActor() async throws {
        let schema = Schema([ScheduledTask.self, ExecutionLog.self])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let executor = ScriptExecutor()
        let gate = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { executor.cancelAll(); try? FileManager.default.removeItem(at: gate) }
        var jobs: [Task<Void, Never>] = []
        for index in 0..<9 {
            let task = ScheduledTask(
                name: "bounded-\(index)",
                scriptBody: "while [ ! -f \(ScriptExecutor.singleQuoted(gate.path)) ]; do /bin/sleep 0.05; done",
                shell: "/bin/sh", timeoutSeconds: 12, notifyOnSuccess: false, notifyOnFailure: false
            )
            context.insert(task)
            jobs.append(Task { @MainActor in
                _ = await executor.execute(task: task, modelContext: context)
            })
        }

        // MainActor must be able to release all eight workers while the ninth
        // waits. A blocked actor would reach the process timeout first.
        do {
            let deadline = Date().addingTimeInterval(9)
            while executor.runningProcesses.count < 8, Date() < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(executor.runningProcesses.count == 8)
            #expect(try context.fetchCount(FetchDescriptor<ExecutionLog>()) == 9)
            try Data().write(to: gate)
        } catch {
            await executor.suspendAndDrainForRestore()
            for job in jobs { await job.value }
            throw error
        }
        for job in jobs { await job.value }
        let logs = try context.fetch(FetchDescriptor<ExecutionLog>())
        #expect(logs.count == 9 && logs.allSatisfy { $0.status == .success })
    }

    @Test("A scheduled burst persists queued runs and cancels one before it can spawn")
    @MainActor
    func scheduledBurstPersistsQueuedRuns() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = root.appendingPathComponent("release")
        let schema = Schema([ScheduledTask.self, ExecutionLog.self])
        let config = ModelConfiguration(schema: schema, url: root.appendingPathComponent("burst.store"),
                                        cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        context.autosaveEnabled = false
        let executor = ScriptExecutor()
        let scheduler = TaskScheduler(executor: executor, isLaunchAtLoginEnabled: { false })
        scheduler.configure(modelContext: context)
        let due = Date().addingTimeInterval(-1)
        let jobs = (0..<10).map { index in
            let name = "burst-\(root.lastPathComponent)-\(index)"
            let script = """
            echo ran >> \(ScriptExecutor.singleQuoted(root.appendingPathComponent(name).path))
            while [ ! -f \(ScriptExecutor.singleQuoted(gate.path)) ]; do /bin/sleep 0.05; done
            echo done-\(name)
            """
            let job = ScheduledTask(name: name, scriptBody: script, shell: "/bin/sh",
                                    scheduledDate: due, repeatType: .never, timeoutSeconds: 20,
                                    notifyOnSuccess: false, notifyOnFailure: false)
            job.environmentVariables = ["HOME": root.path]
            job.nextRunAt = due
            context.insert(job)
            return job
        }
        try context.save()
        defer {
            for path in jobs.flatMap({ $0.executionLogs.compactMap(\.outputFilePath) }) {
                let file = URL(fileURLWithPath: path)
                try? LogFileWriter.removeFile(file)
                LogFileWriter.removeEmptyDirectory(file.deletingLastPathComponent())
            }
        }

        @MainActor
        func waitUntil(_ ready: () throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            while try !ready() {
                try #require(ContinuousClock.now < deadline, "Timed out waiting for the scheduled burst")
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        scheduler.start()
        do {
            // Neither the order of the due query nor semaphore acquisition is guaranteed.
            try await waitUntil {
                guard executor.runningProcesses.count == 8 else { return false }
                let reader = ModelContext(container)
                let logs = try reader.fetch(FetchDescriptor<ExecutionLog>())
                return logs.count == jobs.count && logs.allSatisfy { $0.outputFilePath != nil }
            }
            let live = executor.runningProcesses.mapValues(\.processIdentifier)
            let ids = Set(jobs.map(\.id))
            try #require(scheduler.runningTaskIDs == ids)
            try #require(Set(live.values).count == 8)
            let cancelledID = try #require(ids.subtracting(live.keys).first)
            var paths = [UUID: String]()
            let snapshot = ModelContext(container)
            let scheduled = try snapshot.fetch(FetchDescriptor<ScheduledTask>())
            try #require(Set(scheduled.map(\.id)) == ids)
            for job in scheduled {
                #expect(job.executionCount == 1 && !job.isEnabled && job.nextRunAt == nil)
                try #require(job.executionLogs.count == 1)
                let log = try #require(job.executionLogs.first)
                #expect(log.status == .running && log.triggeredBy == .schedule && log.finishedAt == nil)
                let path = try #require(log.outputFilePath)
                #expect(FileManager.default.fileExists(atPath: path))
                paths[log.id] = path
                #expect(log.pid == live[job.id])
                if let pid = live[job.id] {
                    let start = try #require(log.processStartTime)
                    #expect(ProcessReconciler.Identity(pid: pid, startTime: start).isCurrent)
                } else {
                    #expect(log.processStartTime == nil)
                }
            }
            #expect(Set(paths.values).count == jobs.count)

            // Cancel while all eight slots remain occupied. The other queued run must still start.
            executor.cancel(taskId: cancelledID)
            try await waitUntil { !scheduler.runningTaskIDs.contains(cancelledID) }
            #expect(executor.runningProcesses.mapValues(\.processIdentifier) == live)
            try Data().write(to: gate)
            try await waitUntil { scheduler.runningTaskIDs.isEmpty }
            #expect(executor.runningProcesses.isEmpty)

            let finished = ModelContext(container)
            let saved = try finished.fetch(FetchDescriptor<ScheduledTask>())
            #expect(Set(saved.map(\.id)) == ids)
            #expect(try finished.fetchCount(FetchDescriptor<ExecutionLog>()) == jobs.count)
            for job in saved {
                #expect(job.executionCount == 1 && !job.isEnabled && job.nextRunAt == nil)
                try #require(job.executionLogs.count == 1)
                let log = try #require(job.executionLogs.first)
                let path = try #require(paths[log.id])
                #expect(log.outputFilePath == path && log.finishedAt != nil)
                let marker = root.appendingPathComponent(job.name)
                if job.id == cancelledID {
                    #expect(log.status == .cancelled && log.pid == nil && log.exitCode == nil)
                    #expect(!FileManager.default.fileExists(atPath: marker.path))
                } else {
                    #expect(log.status == .success && log.exitCode == 0 && log.stdout == "done-\(job.name)")
                    #expect(try String(contentsOf: marker, encoding: .utf8) == "ran\n")
                    #expect(try String(contentsOfFile: path, encoding: .utf8).contains("done-\(job.name)\n"))
                }
            }
        } catch {
            scheduler.stop()
            await executor.suspendAndDrainForRestore()
            throw error
        }
        scheduler.stop()
        await executor.suspendAndDrainForRestore()
    }

    @Test("User cancellation is recorded separately from timeout")
    @MainActor
    func cancellationStatus() async throws {
        let schema = Schema([ScheduledTask.self, ExecutionLog.self])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let executor = ScriptExecutor()
        let task = ScheduledTask(
            name: "cancel", scriptBody: "sleep 10", shell: "/bin/sh",
            timeoutSeconds: 30, notifyOnSuccess: false, notifyOnFailure: false
        )
        context.insert(task)
        let run = Task { @MainActor in
            _ = await executor.execute(task: task, modelContext: context)
        }
        try? await Task.sleep(for: .milliseconds(150))
        executor.cancel(taskId: task.id)
        await run.value

        let log = try #require(task.executionLogs.first)
        #expect(log.status == .cancelled)
    }

    @Test("A process crash is recorded as failure")
    @MainActor
    func crashStatus() async throws {
        let schema = Schema([ScheduledTask.self, ExecutionLog.self])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let executor = ScriptExecutor()
        let task = ScheduledTask(
            name: "crash", scriptBody: "kill -KILL $$", shell: "/bin/sh",
            timeoutSeconds: 30, notifyOnSuccess: false, notifyOnFailure: false
        )
        context.insert(task)

        let log = await executor.execute(task: task, modelContext: context)

        #expect(log.status == .failure)
    }

    @Test("Timeout kills descendants that ignore SIGTERM")
    @MainActor
    func timeoutKillsResistantDescendants() async throws {
        let schema = Schema([ScheduledTask.self, ExecutionLog.self])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let executor = ScriptExecutor()
        let task = ScheduledTask(
            name: "timeout-tree",
            scriptBody: "trap '' TERM\nsleep 20 & wait",
            shell: "/bin/sh",
            timeoutSeconds: 1,
            notifyOnSuccess: false,
            notifyOnFailure: false
        )
        context.insert(task)

        let started = Date()
        let log = await executor.execute(task: task, modelContext: context)

        #expect(log.status == .timeout)
        #expect(
            Date().timeIntervalSince(started) < 8,
            "A resistant descendant should be killed after the bounded escalation period"
        )
    }

    @Test("Long streams discard backing storage and preserve a valid UTF-8 suffix")
    func boundedTailStorage() {
        let limit = ExecutionLog.maxOutputSize
        var stdout = ProcessOutputTail(maximumBytes: limit)
        var stderr = ProcessOutputTail(maximumBytes: limit)
        let chunk = Data(repeating: 65, count: 16 * 1024)
        for _ in 0..<1024 {
            stdout.append(chunk)
            stderr.append(chunk)
        }
        // Count alone cannot detect retained prefixes in Data.
        #expect(stdout.data.endIndex < 2 * limit)
        #expect(stderr.data.endIndex < 2 * limit)
        #expect(stdout.data.count == limit)
        stdout.clear()
        #expect(stdout.data.isEmpty)
        #expect(stderr.data.count == limit)
        stdout.append(Data("🙂".utf8))
        stdout.append(Data(repeating: 66, count: limit - 2))
        #expect(stdout.data.count == limit - 2)
        #expect(stdout.data.first == 66)
        let suffix = Data("末尾".utf8)
        stdout.append(suffix.prefix(2))
        stdout.append(suffix.dropFirst(2))
        #expect(String(data: stdout.data, encoding: .utf8)?.hasSuffix("末尾") == true)
        var oversized = Data(repeating: 67, count: limit * 3)
        oversized.append(suffix)
        stderr.append(oversized.dropFirst(1))
        #expect(stderr.data.count == limit)
        #expect(stderr.data.startIndex == 0)
        #expect(stderr.data.suffix(suffix.count) == suffix)
    }

    @Test("A redirected service child is gone before restart can be scheduled", arguments: [false, true])
    @MainActor
    func redirectedServiceChild(_ ignoresTerm: Bool) async throws {
        let container = try ModelContainer(for: ScheduledTask.self, ExecutionLog.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let executor = ScriptExecutor()
        let service = ScheduledTask(
            name: "redirected-child",
            scriptBody: (ignoresTerm ? "trap '' TERM\n" : "")
                + "/bin/sleep 10 </dev/null >/dev/null 2>&1 & echo $!; exit 0",
            shell: "/bin/sh", timeoutSeconds: -1, notifyOnSuccess: false, notifyOnFailure: false
        )
        service.isManualOnly = true
        service.isBackgroundService = true
        service.serviceLogEnabled = false
        service.serviceRestartPolicy = .always
        service.serviceRestartDelaySeconds = 10
        context.insert(service)
        defer {
            executor.cancelAll()
            LiveOutputManager.shared.stopTracking(taskId: service.id)
        }
        let result = await executor.execute(task: service, modelContext: context)
        let pid = try #require(Int32(result.stdout ?? ""))
        #expect(result.status == .success)
        #expect(!ProcessReconciler.isAlive(pid: pid))
        #expect(executor.serviceRestartDates[service.id] != nil)
        executor.cancel(taskId: service.id)
        #expect(executor.serviceRestartDates[service.id] == nil)
    }

    @Test("Deleting a task during launch returns a detached result and discards late PID updates")
    @MainActor
    func deleteDuringLaunch() async throws {
        let container = try ModelContainer(for: ScheduledTask.self, ExecutionLog.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let executor = ScriptExecutor()
        let task = ScheduledTask(name: "delete-at-start-\(UUID())", scriptBody: "exec /bin/sleep 10",
                                 shell: "/bin/sh", notifyOnSuccess: false, notifyOnFailure: false)
        let id = task.id
        context.insert(task)
        let run = Task { @MainActor in
            let result = await executor.execute(task: task, modelContext: context)
            return (result.status, result.modelContext == nil)
        }
        // The executor creates the output path just before dispatching its worker.
        let deadline = ContinuousClock.now + .seconds(15)
        while task.executionLogs.first?.outputFilePath == nil, ContinuousClock.now < deadline {
            await Task.yield()
        }
        let path = task.executionLogs.first?.outputFilePath
        defer {
            if let path {
                let file = URL(fileURLWithPath: path)
                try? LogFileWriter.removeFile(file)
                LogFileWriter.removeEmptyDirectory(file.deletingLastPathComponent())
            }
        }
        executor.cancel(taskId: id)
        context.delete(task)
        let save = Result { try context.save() }
        let (status, detached) = await run.value
        try save.get()
        #expect(path != nil)
        #expect(status == .cancelled)
        #expect(detached)
        #expect(executor.runningProcesses[id] == nil)
        #expect(try context.fetchCount(FetchDescriptor<ExecutionLog>()) == 0)
    }

    @Test("Service log errors are visible once and leave the script status intact", arguments: [false, true])
    @MainActor
    func serviceLogFailure(_ duringRotation: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try ModelContainer(for: ScheduledTask.self, ExecutionLog.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let executor = ScriptExecutor()
        let service = ScheduledTask(name: "log-failure", scriptBody: "echo ok; echo more >&2",
                                    shell: "/bin/sh", timeoutSeconds: -1,
                                    notifyOnSuccess: false, notifyOnFailure: false)
        service.isManualOnly = true
        service.isBackgroundService = true
        service.serviceRestartPolicy = .never
        service.serviceLogEnabled = true
        service.serviceLogMaxSizeMB = 1
        service.serviceLogRotationCount = 1
        let file = root.appendingPathComponent("service.log")
        service.serviceLogPath = file.path
        context.insert(service)
        defer {
            executor.cancelAll()
            LiveOutputManager.shared.stopTracking(taskId: service.id)
        }
        let existing = duringRotation ? file.appendingPathExtension("1") : file
        try Data("keep".utf8).write(to: existing)
        if duringRotation {
            let writer = try #require(LogFileWriter(taskName: service.name, taskId: service.id,
                                                    path: file.path, append: true))
            writer.close()
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 1_048_576)
            try handle.close()
        }
        let result = await executor.execute(task: service, modelContext: context)
        #expect(result.status == .success)
        #expect(result.stdout == "ok")
        let warning = duringRotation ? "Writing to the service log failed" : "Cannot open the service log"
        #expect(result.stderr?.components(separatedBy: warning).count == 2)
        #expect(result.stderr?.contains("more") == true)
        #expect(LiveOutputManager.shared.stderr(for: service.id)?.contains(warning) == true)
        #expect(try String(contentsOf: existing, encoding: .utf8) == "keep")
    }

    @Test("Ordinary task output is bounded")
    @MainActor
    func ordinaryOutputIsBounded() async throws {
        let schema = Schema([ScheduledTask.self, ExecutionLog.self])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let executor = ScriptExecutor()
        let task = ScheduledTask(
            name: "bounded-output",
            scriptBody: "yes x | head -c 1048576",
            shell: "/bin/sh",
            timeoutSeconds: 5,
            notifyOnSuccess: false,
            notifyOnFailure: false
        )
        context.insert(task)

        let log = await executor.execute(task: task, modelContext: context)

        #expect(log.status == .success)
        #expect((log.stdout ?? "").utf8.count <= ExecutionLog.maxOutputSize)
    }

    @MainActor
    private func waitForProcess(
        taskId: UUID,
        in executor: ScriptExecutor
    ) async throws -> Process? {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let process = executor.runningProcesses[taskId] {
                return process
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return executor.runningProcesses[taskId]
    }

    @Test("Known shells retain login, Homebrew, and rc setup while custom shells use detection")
    func shellEnvironmentSetup() {
        let hasBrew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].contains {
            FileManager.default.isExecutableFile(atPath: $0)
        }
        for name in ["sh", "bash", "zsh"] {
            let arguments = ScriptExecutor.shellArguments(for: "/bin/" + name, command: "echo ready")
            #expect(arguments.prefix(2) == ["-l", "-c"])
            let command = arguments.last ?? ""
            #expect(command.hasSuffix("echo ready"))
            #expect(command.contains("brew shellenv " + name + " ") == hasBrew)
            #expect(command.contains("source ~/." + name + "rc") == (name != "sh"))
        }
        let custom = ScriptExecutor.environmentPrelude(for: "/custom/bin/sh")
        #expect(custom.contains("brew shellenv 2>/dev/null") == hasBrew)
        let csh = ScriptExecutor.shellArguments(for: "/bin/tcsh", command: "echo ready")
        #expect(csh.first == "-c")
        #expect(csh.last?.contains("brew shellenv csh") == hasBrew)
    }

    /// Reproduces the ipcheck output-truncation bug: runs the same ipcheck
    /// script through the exact Process+Pipe+decode+clean pipeline the app
    /// uses, and asserts that the proxycheck section and 综合建议 block — both
    /// emitted from a single inline `python3 -c` heredoc — survive intact.
    ///
    /// Skipped automatically when the script or a local proxy on 127.0.0.1:7890
    /// isn't available, so CI without network doesn't fail.
    @Test("ipcheck output is not silently truncated")
    func ipcheckOutputSurvivesProcessingPipeline() async throws {
        let scriptPath = "/Users/gefangshuai/Documents/Dev/script/paths/ipcheck"
        guard FileManager.default.fileExists(atPath: scriptPath) else {
            // Local dev machine fixture — not available in CI
            return
        }
        guard let scriptBody = try? String(contentsOfFile: scriptPath, encoding: .utf8) else {
            return
        }

        let preRun = """
        export https_proxy=http://127.0.0.1:7890
        export http_proxy=http://127.0.0.1:7890
        export all_proxy=socks5://127.0.0.1:7891
        """
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ScriptExecutor.shellArguments(for: "/bin/bash", command: preRun + "\n" + scriptBody)
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var data = Data()
            func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
            func read() -> Data { lock.lock(); defer { lock.unlock() }; return data }
        }
        let stdoutBox = Box()
        let stderrBox = Box()

        let outHandle = stdoutPipe.fileHandleForReading
        let errHandle = stderrPipe.fileHandleForReading
        outHandle.readabilityHandler = { handle in
            let d = handle.availableData
            guard !d.isEmpty else { handle.readabilityHandler = nil; return }
            stdoutBox.append(d)
        }
        errHandle.readabilityHandler = { handle in
            let d = handle.availableData
            guard !d.isEmpty else { handle.readabilityHandler = nil; return }
            stderrBox.append(d)
        }

        try process.run()
        process.waitUntilExit()

        outHandle.readabilityHandler = nil
        errHandle.readabilityHandler = nil
        stdoutBox.append(outHandle.readDataToEndOfFile())
        stderrBox.append(errHandle.readDataToEndOfFile())
        let stdoutData = stdoutBox.read()
        let stderrData = stderrBox.read()

        // Pipeline the app applies to captured bytes
        let rawStdout = decodeProcessOutput(stdoutData)
        let cleanedStdout = cleanTerminalOutput(rawStdout)
        let rawStderr = decodeProcessOutput(stderrData)

        // If there's no proxy locally, skip — otherwise the script fails as
        // expected and the assertions wouldn't be meaningful.
        if cleanedStdout.contains("无法获取出口 IP") {
            return
        }

        // These three fragments are each emitted by a different layer of the
        // script. If any single one is missing, we know which layer got eaten.
        let expectations: [(label: String, needle: String)] = [
            ("ipinfo.io bash section",          "归属信息 (ipinfo.io)"),
            ("proxycheck header (bash echo)",   "风控评分 (proxycheck.io)"),
            ("proxycheck details (python3)",    "Risk Score"),
            ("综合建议 block (python3)",         "💡 综合建议"),
            ("链接尾部 (bash echo)",             "查住宅代理挂靠"),
        ]

        for (label, needle) in expectations {
            #expect(
                cleanedStdout.contains(needle),
                "Missing '\(label)' in app-processed output.\nSTDOUT:\n\(cleanedStdout)\n\nSTDERR:\n\(rawStderr)"
            )
        }
    }

    // MARK: - Shebang / interpreter resolution

    @Test("Shebang parsing handles env form, absolute paths and junk")
    @MainActor
    func shebangParsing() {
        // `#!/usr/bin/env <name>` yields a bare name, left for the shell to resolve on PATH.
        #expect(ScriptExecutor.parseShebang(from: "#!/usr/bin/env python3\nprint(1)") == "python3")
        #expect(ScriptExecutor.parseShebang(from: "#!/usr/bin/env -S python3 -u\n") == "python3")
        #expect(ScriptExecutor.parseShebang(from: "#!/usr/bin/env bash\n") == "bash")
        // Absolute interpreters are only accepted when they exist on disk.
        #expect(ScriptExecutor.parseShebang(from: "#!/bin/bash\necho hi") == "/bin/bash")
        #expect(ScriptExecutor.parseShebang(from: "#!/nope/nonexistent\n") == nil)
        // Malformed / absent.
        #expect(ScriptExecutor.parseShebang(from: "echo hi") == nil)
        #expect(ScriptExecutor.parseShebang(from: "") == nil)
        #expect(ScriptExecutor.parseShebang(from: "#!/usr/bin/env\n") == nil)
        #expect(
            ScriptExecutor.parseShebangInvocation(from: "#!/usr/bin/env -S python3 -u\n")
                == .init(executable: "python3", arguments: ["-u"])
        )
        #expect(
            ScriptExecutor.parseShebangInvocation(from: "#!/bin/bash -e\n")
                == .init(executable: "/bin/bash", arguments: ["-e"])
        )
    }

    @Test("Shell interpreters are told apart from language interpreters")
    @MainActor
    func shellInterpreterDetection() {
        #expect(ScriptExecutor.isShellInterpreter("/bin/bash"))
        #expect(ScriptExecutor.isShellInterpreter("/bin/zsh"))
        #expect(ScriptExecutor.isShellInterpreter("bash"))  // bare name from the env form
        #expect(!ScriptExecutor.isShellInterpreter("python3"))
        #expect(!ScriptExecutor.isShellInterpreter("/usr/bin/python3"))
        #expect(!ScriptExecutor.isShellInterpreter("node"))
    }

    @Test("Non-shell script files are exec'd instead of pasted into the shell")
    @MainActor
    func nonShellFileIsExeced() {
        let resolved = ScriptExecutor.resolveFileExecution(
            fileContent: "#!/usr/bin/env python3\nprint(1)",
            filePath: "/tmp/a b.py",  // space in the path must survive quoting
            uiShell: "/bin/zsh"
        )
        #expect(resolved.shell == "/bin/zsh")
        #expect(resolved.body == "exec '/usr/bin/env' 'python3' '/tmp/a b.py'")
    }

    @Test("Shebang arguments are preserved when executing a script file")
    @MainActor
    func shebangArgumentsArePreserved() {
        let envResolved = ScriptExecutor.resolveFileExecution(
            fileContent: "#!/usr/bin/env -S python3 -u\nprint(1)",
            filePath: "/tmp/a.py",
            uiShell: "/bin/zsh"
        )
        #expect(envResolved.body == "exec '/usr/bin/env' '-S' 'python3 -u' '/tmp/a.py'")

        let shellResolved = ScriptExecutor.resolveFileExecution(
            fileContent: "#!/bin/bash -e\nfalse\necho unreachable",
            filePath: "/tmp/a.sh",
            uiShell: "/bin/zsh"
        )
        #expect(shellResolved.shell == "/bin/zsh")
        #expect(shellResolved.body == "exec '/bin/bash' '-e' '/tmp/a.sh'")
    }

    /// A quote in the path must not be able to end the quoted argument and let the
    /// rest of the filename run as shell code.
    @Test("Quotes in the script path are neutralised")
    @MainActor
    func quotesInPathAreEscaped() {
        let resolved = ScriptExecutor.resolveFileExecution(
            fileContent: "#!/usr/bin/env python3\n",
            filePath: "/tmp/it's; rm -rf ~/.py",
            uiShell: "/bin/zsh"
        )
        #expect(resolved.body == "exec '/usr/bin/env' 'python3' '/tmp/it'\\''s; rm -rf ~/.py'")
    }

    @Test("An absolute non-shell interpreter also gets the exec path")
    @MainActor
    func absoluteNonShellInterpreterIsExeced() {
        let resolved = ScriptExecutor.resolveFileExecution(
            fileContent: "#!/usr/bin/python3\nprint(1)",
            filePath: "/tmp/x.py",
            uiShell: "/bin/zsh"
        )
        #expect(resolved.shell == "/bin/zsh")
        #expect(resolved.body == "exec '/usr/bin/python3' '/tmp/x.py'")
    }

    @Test("Absolute-shell script files are executed by path")
    @MainActor
    func shellFileIsExeced() {
        let content = "#!/bin/bash\necho hi"
        let resolved = ScriptExecutor.resolveFileExecution(
            fileContent: content, filePath: "/tmp/x.sh", uiShell: "/bin/zsh"
        )
        #expect(resolved.shell == "/bin/zsh")
        #expect(resolved.body == "exec '/bin/bash' '/tmp/x.sh'")
    }

    @Test("A bash script file keeps BASH_SOURCE when run end to end")
    @MainActor
    func bashSourceSurvivesFileExecution() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bear-bash-source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("probe.sh")
        try """
        #!/bin/bash
        set -u
        script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        printf '%s\\n' "$script_dir"
        """.write(to: file, atomically: true, encoding: .utf8)

        let content = try String(contentsOf: file, encoding: .utf8)
        let resolved = ScriptExecutor.resolveFileExecution(
            fileContent: content, filePath: file.path, uiShell: "/bin/zsh"
        )

        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: resolved.shell)
        process.arguments = ["-l", "-c", resolved.body]
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()
        let output = String(
            decoding: stdoutPipe.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let error = String(
            decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        )
        process.waitUntilExit()

        #expect(process.terminationStatus == 0, "stderr: \(error)")
        #expect(output == dir.path)
    }

    @Test("Missing shebang falls back to the shell picked in the UI")
    @MainActor
    func noShebangFallsBack() {
        let resolved = ScriptExecutor.resolveFileExecution(
            fileContent: "echo hi", filePath: "/tmp/x", uiShell: "/bin/zsh"
        )
        #expect(resolved.shell == "/bin/zsh")
        #expect(resolved.body == "echo hi")
    }

    /// Regression for the `zsh:76: parse error near ')'` report: a
    /// `#!/usr/bin/env python3` file used to be pasted verbatim into `zsh -l -c`,
    /// so zsh tried to parse Python and died on the first parenthesis. Runs the
    /// real assembly through a real Process, the way `runProcess` does.
    @Test("A python script file actually runs end to end")
    @MainActor
    func pythonFileRunsEndToEnd() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bear-shebang-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Parentheses and quotes on purpose — this is exactly what a shell chokes on.
        let file = dir.appendingPathComponent("probe.py")
        try """
        #!/usr/bin/env python3
        import os
        values = (1, 2, 3)
        print("sum=%d" % sum(values))
        print("pid=%d" % os.getpid())
        """.write(to: file, atomically: true, encoding: .utf8)

        let content = try String(contentsOf: file, encoding: .utf8)
        let resolved = ScriptExecutor.resolveFileExecution(
            fileContent: content, filePath: file.path, uiShell: "/bin/zsh"
        )

        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: resolved.shell)
        process.arguments = ["-l", "-c", resolved.body]
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()
        let shellPID = process.processIdentifier
        let out = String(decoding: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let err = String(decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()

        #expect(out.contains("sum=6"), "stdout: \(out)\nstderr: \(err)")
        #expect(process.terminationStatus == 0, "stderr: \(err)")

        // `exec` must replace the shell rather than fork a child, otherwise the
        // timeout's SIGTERM/SIGKILL and cancellation would hit an idle wrapper
        // while the interpreter kept running.
        #expect(
            out.contains("pid=\(shellPID)"),
            "interpreter should inherit the shell's PID via exec. stdout: \(out)"
        )
    }
}
