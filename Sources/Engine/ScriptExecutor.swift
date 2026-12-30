import Foundation
import SwiftData
import BearCore

/// Strip ANSI escape sequences and terminal control codes.
/// Safe for plain text — only removes invisible control characters.
func stripANSI(_ text: String) -> String {
    decodeProcessOutput(Data(text.utf8))
}

/// Strip ANSI codes, simulate \r overwrites, and collapse consecutive empty lines.
/// Use for final output (not live streaming).
func cleanTerminalOutput(_ text: String) -> String {
    var cleaned = stripANSI(text)
    // Simulate \r: for lines containing \r, keep only the text after the last \r
    if cleaned.contains("\r") {
        cleaned = cleaned
            .components(separatedBy: "\n")
            .map { line in
                guard line.contains("\r") else { return line }
                let parts = line.components(separatedBy: "\r")
                return parts.last(where: { !$0.isEmpty }) ?? ""
            }
            .joined(separator: "\n")
    }
    // Collapse runs of blank lines into a single blank line
    cleaned = cleaned.replacingOccurrences(
        of: "\\n{3,}",
        with: "\n\n",
        options: .regularExpression
    )
    return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Decode process output data, stripping ANSI escape sequences at the byte level first
/// to avoid corrupted multi-byte UTF-8 sequences (ANSI codes can split CJK characters).
func decodeProcessOutput(_ data: Data) -> String {
    var decoder = ProcessOutputDecoder()
    return decoder.decode(data) + decoder.finish()
}

/// Bounded tail for one output stream. Foundation's Data.removeFirst advances
/// startIndex but can retain the discarded prefix for the lifetime of a run.
/// Copy at most once per full window of discarded bytes to release that storage.
struct ProcessOutputTail {
    let maximumBytes: Int
    private(set) var data = Data()

    mutating func append(_ incoming: Data) {
        guard !incoming.isEmpty, maximumBytes > 0 else { return }
        if incoming.count >= maximumBytes {
            data = incoming.subdata(in: (incoming.endIndex - maximumBytes)..<incoming.endIndex)
        } else {
            data.append(incoming)
            guard data.count > maximumBytes else { return }
            data.removeFirst(data.count - maximumBytes)
        }
        // The retained suffix may start partway through a UTF-8 scalar.
        while let first = data.first, first & 0xc0 == 0x80 { data.removeFirst() }
        if data.startIndex >= maximumBytes {
            data = data.subdata(in: data.indices)
        }
    }

    mutating func clear() {
        data = Data()
    }
}

/// Executes shell scripts using Process (NSTask) with async output capture.
@MainActor
final class ScriptExecutor: ObservableObject {

    @Published var runningProcesses: [UUID: Process] = [:]
    /// Separate from running processes so Stop remains available during backoff.
    @Published private(set) var serviceRestartDates: [UUID: Date] = [:]

    /// Processes that were running when a previous Bear session ended
    /// and we re-acquired on launch. Retain the PID and start-time fingerprint — no Foundation
    /// `Process`, no live output capture. Cancellation works via direct
    /// signals to the process group.
    @Published private(set) var adoptedProcesses: [UUID: ProcessReconciler.Identity] = [:]

    static let shared = ScriptExecutor()
    private let executionSemaphore = DispatchSemaphore(value: 8)
    weak var scheduler: TaskScheduler?
    private var stoppedServiceIDs: Set<UUID> = []

    func canAutoStart(_ id: UUID) -> Bool {
        !stoppedServiceIDs.contains(id) && serviceRestartDates[id] == nil && activeLogs[id] == nil
    }

    private var serviceRestartTasks: [UUID: Task<Void, Never>] = [:]
    private var serviceRestartBackoffs: [UUID: ServiceRestartBackoff] = [:]

    private var adoptedContexts: [UUID: ModelContext] = [:]
    private var adoptedStopTasks: [UUID: Task<Void, Never>] = [:]
    private var adoptedGroups: [UUID: ProcessReconciler.GroupIdentity] = [:]
    nonisolated private static let restartPaused = "[Bear] Cannot confirm the service group has stopped. Automatic restart is paused. Run the service in the foreground."

    private var activeLogs: [UUID: ExecutionLog] = [:]
    private var executionOutputs: [UUID: PipeOutputBuffer] = [:]
    private var executionControls: [UUID: ExecutionControl] = [:]
    private(set) var isSuspendedForRestore = false

    init() {}

    /// Reconcile logs left in `.running` state by a previous session.
    /// Four cases:
    ///   1. log.pid == nil → legacy entry pre-dating this feature. Mark cancelled.
    ///   2. PID dead       → process exited while we were down. Mark cancelled.
    ///   3. PID alive, start time mismatch → PID was recycled to a different
    ///      process. Mark cancelled. NEVER signal — the new owner may be
    ///      anything (Safari, etc.) and killing it would be catastrophic.
    ///   4. PID alive, start time match → adopt. The scheduler reserves these IDs
    ///      before dispatching any time-based or launch-triggered work.
    func reconcileRunningLogs(in context: ModelContext) {
        let runningRaw = ExecutionStatus.running.rawValue
        let descriptor = FetchDescriptor<ExecutionLog>(
            predicate: #Predicate { $0.statusRaw == runningRaw }
        )
        guard let logs = try? context.fetch(descriptor), !logs.isEmpty else { return }

        let now = Date()
        var adopted = 0
        var cancelled = 0

        for log in logs {
            defer {
                if let service = log.task, service.isBackgroundService, log.status != .running {
                    if let pid = log.pid { pauseIfGroupRemains(taskId: service.id, pid: pid) }
                    context.delete(log)
                }
            }
            if let taskID = log.task?.id, activeLogs[taskID] != nil || adoptedProcesses[taskID] != nil { continue }
            guard let pid = log.pid, let recordedStart = log.processStartTime else {
                // Case 1: legacy entry
                log.status = .cancelled
                log.finishedAt = now
                if log.durationMs == nil {
                    log.durationMs = Int(now.timeIntervalSince(log.startedAt) * 1000)
                }
                cancelled += 1
                continue
            }

            if !ProcessReconciler.isAlive(pid: pid) {
                // Case 2: process exited
                log.status = .cancelled
                log.finishedAt = now
                if log.durationMs == nil {
                    log.durationMs = Int(now.timeIntervalSince(log.startedAt) * 1000)
                }
                if (log.stderr ?? "").isEmpty {
                    log.stderr = "[Bear] Process \(pid) exited while the app was not running. Exit code unknown."
                }
                cancelled += 1
                continue
            }

            let identity = ProcessReconciler.Identity(pid: pid, startTime: recordedStart)
            let currentStart = ProcessReconciler.startTime(pid: pid)
            let status = identity.status
            guard status != .gone else {
                // Case 3: PID recycled — do NOT touch the live process
                log.status = .cancelled
                log.finishedAt = now
                if log.durationMs == nil {
                    log.durationMs = Int(now.timeIntervalSince(log.startedAt) * 1000)
                }
                if (log.stderr ?? "").isEmpty {
                    log.stderr = "[Bear] PID \(pid) was recycled by macOS to a different process; this log's owner is presumed dead."
                }
                cancelled += 1
                continue
            }

            // Case 4: adopt
            if let taskID = log.task?.id {
                let fingerprint = status == .current ? currentStart ?? recordedStart : recordedStart
                log.processStartTime = fingerprint
                adoptedProcesses[taskID] = ProcessReconciler.Identity(pid: pid, startTime: fingerprint)
                adoptedContexts[taskID] = context
                if log.task?.isBackgroundService == true {
                    adoptedGroups[taskID] = adoptedProcesses[taskID]?.captureGroup()
                }
                if (log.stdout ?? "").isEmpty == false {
                    log.stdout = (log.stdout ?? "") +
                        "\n\n[Bear] App was restarted while this script kept running. Output capture is paused — Stop will still work."
                }
                adopted += 1
            } else {
                // Orphan log (task was deleted) — clean up
                log.status = .cancelled
                log.finishedAt = now
                cancelled += 1
            }
        }

        try? context.save()

        if adopted > 0 || cancelled > 0 {
            NSLog("Reconcile: adopted \(adopted) running process(es), cancelled \(cancelled) stale log(s)")
        }
    }

    /// Run a task's script and return the execution log entry.
    @discardableResult
    func execute(task: ScheduledTask, triggeredBy: TriggerType = .manual, modelContext: ModelContext) async -> ExecutionLog {
        // A restore replaces task identities. Reject new runs during the swap,
        // including queued UI requests that still hold a deleted task afterward.
        guard !isSuspendedForRestore, task.modelContext != nil else {
            let log = ExecutionLog(triggeredBy: triggeredBy)
            log.status = .cancelled
            log.finishedAt = Date()
            return log
        }
        // All entry points share this guard, including simultaneous runs from different windows.
        if let active = activeLogs[task.id] { return active }
        if adoptedProcesses[task.id] != nil,
           let active = task.executionLogs.first(where: { $0.status == .running }) {
            return active
        }
        if task.isBackgroundService {
            stoppedServiceIDs.remove(task.id)
            serviceRestartTasks.removeValue(forKey: task.id)?.cancel()
            if triggeredBy == .manual {
                serviceRestartBackoffs.removeValue(forKey: task.id)
            }
        }
        // Mark as running so every UI surface (list dot animation, menu bar
        // spinner, detail view stop button) reacts consistently regardless of
        // which entry point triggered the run. Avoid publishing a duplicate
        // change when TaskScheduler.fireTask already reserved the task.
        let coordinator = scheduler ?? TaskScheduler.shared
        let ownsReservation = !coordinator.runningTaskIDs.contains(task.id)
        if ownsReservation { coordinator.runningTaskIDs.insert(task.id) }
        serviceRestartDates.removeValue(forKey: task.id)
        let executionTaskID = task.id
        let startTime = Date()
        let log = ExecutionLog(task: task, triggeredBy: triggeredBy)
        // Keep every consumer (logs, detail view and menu-bar uptime) on the
        // exact same start instant for this launch. This is reset for each
        // supervised service restart because every restart creates a new log.
        log.startedAt = startTime
        activeLogs[executionTaskID] = log
        executionControls[executionTaskID] = ExecutionControl()
        defer {
            activeLogs.removeValue(forKey: executionTaskID)
            executionOutputs.removeValue(forKey: executionTaskID)
            executionControls.removeValue(forKey: executionTaskID)
            runningProcesses.removeValue(forKey: executionTaskID)
            if ownsReservation { coordinator.executionDidFinish(executionTaskID, task: task) }
        }
        modelContext.insert(log)
        // This is a durable execution counter, not a mirror of retained logs.
        // Automatic retention can safely prune history without changing an
        // `afterCount` schedule's already-consumed occurrences.
        if !task.isBackgroundService {
            task.executionCount += 1
        }
        // Bump the manual-run recency NOW (not at end) so long-running scripts
        // — dev servers, watchers, anything that runs for hours — surface to
        // the top of the lists immediately when the user hits play, instead
        // of staying buried until the process eventually exits.
        if triggeredBy == .manual {
            task.lastManualRunAt = startTime
        }
        // Due tasks arrive in groups. Let the next scheduler save include
        // their inserts, or commit them with the path below before spawning.
        let hasHistoryFile = !task.isManualOnly && !task.isBackgroundService
        if triggeredBy != .schedule || !hasHistoryFile {
            do { try modelContext.save() } catch { NSLog("⚠️ ScriptExecutor save failed: \(error)") }
        }

        // Capture task properties before going off main actor
        let shell = task.shell
        let preRunCommand = task.preRunCommand
        let workingDirectory = task.workingDirectory
        let envVars = task.environmentVariables
        let timeoutSeconds = task.timeoutSeconds
        let taskId = task.id
        let ignoreExitCode = task.ignoreExitCode
        let taskName = task.name
        let isBackgroundService = task.isBackgroundService
        let isManualOnly = task.isManualOnly
        let serviceLogEnabled = task.serviceLogEnabled
        let serviceLogPath = task.serviceLogPath
        let serviceLogMaxBytes = min(Int64.max / 1_048_576, Int64(max(1, task.serviceLogMaxSizeMB))) * 1_048_576
        let serviceLogRotationCount = max(0, task.serviceLogRotationCount)
        let notifyOnSuccess = task.notifyOnSuccess
        let notifyOnFailure = task.notifyOnFailure
        let notifyOnlyWhenOutput = task.notifyOnlyWhenOutput
        let strongReminder = task.strongReminder
        // Switch off → empty template → every channel keeps its default wording,
        // while the text the user wrote stays on the task for later.
        let notificationTemplate = task.notificationTemplateEnabled ? task.notificationTemplate : ""
        let logId = log.id

        // Preparation failures use the same finalization, notifications and
        // service supervision as failures from an actual child process.
        var temporaryScriptDirectory: URL?
        defer {
            if let temporaryScriptDirectory { try? FileManager.default.removeItem(at: temporaryScriptDirectory) }
        }
        var preparationError: String?
        var scriptBody = task.scriptBody
        var effectiveShell = shell
        if let filePath = task.scriptFilePath, !filePath.isEmpty {
            do {
                let content = try String(contentsOfFile: filePath, encoding: .utf8)
                let resolved = Self.resolveFileExecution(fileContent: content, filePath: filePath, uiShell: shell)
                effectiveShell = resolved.shell
                scriptBody = resolved.body
            } catch {
                preparationError = "Cannot read script file: \(filePath)"
            }
        } else if Self.parseShebangInvocation(from: scriptBody) != nil {
            do {
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("bear-script-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
                temporaryScriptDirectory = directory
                let file = directory.appendingPathComponent("script")
                try scriptBody.write(to: file, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                let resolved = Self.resolveFileExecution(fileContent: scriptBody, filePath: file.path, uiShell: shell)
                effectiveShell = resolved.shell
                scriptBody = resolved.body
            } catch {
                preparationError = "Cannot prepare inline script: \(error.localizedDescription)"
            }
        }

        // Prepend pre-run commands (e.g. proxy exports) into the same shell invocation
        // so exported env vars are visible to the script that follows.
        let finalScript: String = {
            let trimmed = preRunCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? scriptBody : trimmed + "\n" + scriptBody
        }()

        LiveOutputManager.shared.startTracking(taskId: taskId, waitForRegistration: true)

        // Scheduled jobs always get a distinct file matching their recent-run
        // row. Manual scripts and background services retain their log settings.
        let logFileWriter = await Task.detached(priority: .utility) { () -> LogFileWriter? in
            if isBackgroundService {
                guard serviceLogEnabled else { return nil }
                return LogFileWriter(
                    taskName: taskName, taskId: taskId, path: serviceLogPath,
                    append: true, maximumBytes: serviceLogMaxBytes,
                    rotationCount: serviceLogRotationCount
                )
            }
            if !isManualOnly {
                guard let url = LogFileWriter.executionFileURL(
                    taskName: taskName, logId: logId, startedAt: startTime
                ) else { return nil }
                let writer = LogFileWriter(
                    taskName: taskName, path: url.path,
                    maximumBytes: LogFileWriter.scheduledRunMaximumBytes, truncateAtLimit: true
                )
                let header = "Task: \(taskName)\nStarted: \(startTime.ISO8601Format())\nTrigger: \(triggeredBy.rawValue)\n\n"
                writer?.append(Data(header.utf8))
                return writer
            }
            let enabled = UserDefaults.standard.object(forKey: "logs.streamManualToFile") as? Bool ?? true
            guard enabled else { return nil }
            return LogFileWriter(taskName: taskName, taskId: taskId)
        }.value
        // File creation yields the main actor. Only attach the path to a
        // live row, and make its writer available to Clear before yielding.
        let outputBuffer = PipeOutputBuffer(
            fileWriter: logFileWriter, batcher: LiveOutputManager.shared.outputBuffer(for: taskId),
            expectsServiceLog: isBackgroundService && serviceLogEnabled
        )
        executionOutputs[taskId] = outputBuffer
        if hasHistoryFile, let logFileWriter, log.modelContext === modelContext, !log.isDeleted {
            log.outputFilePath = logFileWriter.fileURL.path
            // Let the first save include sibling paths from the same burst.
            if triggeredBy == .schedule && activeLogs.count > 1 { await Task.yield() }
        }
        guard task.modelContext === modelContext, !task.isDeleted,
              log.modelContext === modelContext, !log.isDeleted else {
            logFileWriter?.discardAfterTaskDeletion()
            LiveOutputManager.shared.stopTracking(taskId: taskId)
            let cancelled = ExecutionLog(triggeredBy: triggeredBy)
            cancelled.status = .cancelled
            cancelled.finishedAt = Date()
            return cancelled
        }
        // Persist the execution count and running row even if opening the
        // file failed. Attempt the save before queueing the child.
        if hasHistoryFile && modelContext.hasChanges {
            do { try modelContext.save() } catch { NSLog("⚠️ Log path save failed: \(error)") }
        }
        var result: ProcessResult
        if let preparationError {
            outputBuffer.appendStderr(Data(preparationError.utf8))
            logFileWriter?.close()
            result = ProcessResult(stdout: "", stderr: decodeProcessOutput(outputBuffer.read().stderr),
                                   exitCode: nil, status: .failure)
        } else {
            result = await runProcess(
                shell: effectiveShell,
                script: finalScript,
                workingDirectory: workingDirectory,
                environmentVariables: envVars,
                timeoutSeconds: timeoutSeconds,
                taskId: taskId,
                ignoreExitCode: ignoreExitCode,
                isBackgroundService: isBackgroundService,
                outputBuffer: outputBuffer
            )
        }

        let endTime = Date()
        let durationMs = Int(endTime.timeIntervalSince(startTime) * 1000)
        var stored = StoredLogOutput(stdout: ExecutionLog.truncateOutput(result.stdout),
                                     stderr: ExecutionLog.truncateOutput(result.stderr))
        if hasHistoryFile, let writer = logFileWriter, writer.hasCompleteFile,
           result.stdout.utf8.count > StoredLogOutput.previewBytes || result.stderr.utf8.count > StoredLogOutput.previewBytes {
            stored = await Task.detached(priority: .utility) { [stored] in
                StoredLogOutput(stdout: stored.stdout, stderr: stored.stderr,
                                file: StoredLogOutput.readFile(at: writer.fileURL))
            }.value
        }

        // A Clear may arrive after the worker captured its final result but
        // before this continuation resumes. Do not restore pre-clear output.
        if let output = executionOutputs[taskId], result.outputGeneration != output.generation {
            result = ProcessResult(stdout: "", stderr: "", exitCode: result.exitCode,
                                   status: result.status, canRestart: result.canRestart)
            stored = StoredLogOutput(stdout: "", stderr: "")
        }

        // Both objects are retained by this run. Check their attachment
        // before touching any persisted field, including their UUIDs.
        let liveLog = log.modelContext === modelContext && !log.isDeleted ? log : nil
        let liveTask = task.modelContext === modelContext && !task.isDeleted ? task : nil

        // Services persist only the running process identity for crash recovery.
        // Their completed output stays in the live buffer, without run history.
        // The original SwiftData object can be invalid after a deletion or
        // context reset. Return a detached result if the live row is gone.
        let completedLog = (isBackgroundService ? nil : liveLog) ?? ExecutionLog(triggeredBy: triggeredBy)
        completedLog.id = logId
        completedLog.startedAt = startTime
        if stored.ranges != nil && (completedLog.outputFilePath == nil || completedLog.outputFileDeleted) {
            stored = StoredLogOutput(stdout: ExecutionLog.truncateOutput(result.stdout),
                                     stderr: ExecutionLog.truncateOutput(result.stderr))
        }
        stored.apply(to: completedLog)
        completedLog.exitCode = result.exitCode
        completedLog.status = result.status
        completedLog.finishedAt = endTime
        completedLog.durationMs = durationMs
        if completedLog.outputFilePath == nil || liveTask?.name != taskName {
            do {
                try TaskLogFiles.materializeHistoryFile(for: completedLog)
            } catch {
                NSLog("⚠️ History log file update failed: \(error)")
            }
        }
        if isBackgroundService, let liveLog {
            modelContext.delete(liveLog)
        }

        if let liveTask {
            if !isBackgroundService {
                liveTask.lastRunAt = endTime
            }
            // Note: lastManualRunAt is set at task START (above) so running
            // scripts surface immediately. No need to update it again here.
            liveTask.updatedAt = endTime
        }

        do { try modelContext.save() } catch { NSLog("⚠️ ScriptExecutor save failed: \(error)") }
        LiveOutputManager.shared.stopTracking(taskId: taskId, preservingOutput: isBackgroundService && liveTask != nil)

        // Send notification using pre-captured properties (safe even if task was deleted)
        let globalNotificationsEnabled = UserDefaults.standard.object(forKey: "notificationsEnabled") as? Bool ?? true
        let durationText = "\(L10n.tr("notification.duration")) \(ExecutionLog.formatDuration(durationMs))"

        // A task's custom reminder text (issue #48) is rendered once and shared
        // by system notifications and the strong reminder below
        // so the same run reads identically wherever the user sees it. nil
        // means "no template configured": each channel keeps its own wording.
        let customBody = NotificationTemplate.render(
            notificationTemplate,
            context: NotificationTemplate.Context(
                taskName: taskName,
                stdout: result.stdout,
                stderr: result.stderr,
                exitCode: result.exitCode,
                durationMs: durationMs,
                succeeded: result.status == .success
            )
        )
        let customNotificationBody = customBody.map(NotificationTemplate.clampForNotification)

        if globalNotificationsEnabled && notifyOnFailure && (result.status == .failure || result.status == .timeout) {
            let exitInfo = "Exit code: \(result.exitCode ?? -1)"
            let stderrLine = result.stderr.components(separatedBy: .newlines).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
            let body = customNotificationBody
                ?? [exitInfo, durationText, stderrLine].filter { !$0.isEmpty }.joined(separator: " · ")
            let title = "[\(L10n.tr("notification.failed"))] \(taskName)"
            NotificationManager.shared.sendNotification(title: title, body: body)
        } else if globalNotificationsEnabled && notifyOnSuccess && result.status == .success {
            // "Notify only when output present" mode: polling scripts stay silent on
            // empty runs and only chirp when they `echo` something meaningful.
            // Whitespace-only stdout counts as no output (a script ending in a stray
            // newline shouldn't fire a notification).
            let trimmedStdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !(notifyOnlyWhenOutput && trimmedStdout.isEmpty) {
                // Prefer stdout, fall back to stderr when stdout has no meaningful content
                let outputSource = ScriptExecutor.hasMeaningfulContent(result.stdout) ? result.stdout : result.stderr
                let outputLine = NotificationTemplate.firstMeaningfulLine(of: outputSource)
                let body = [durationText, outputLine].filter { !$0.isEmpty }.joined(separator: " · ")
                let title = "[\(L10n.tr("notification.succeeded"))] \(taskName)"
                let resolvedBody = customNotificationBody
                    ?? (body.isEmpty ? L10n.tr("notification.success") : body)
                NotificationManager.shared.sendNotification(title: title, body: resolvedBody)
            }
        }

        // Strong reminder: show floating panel with the custom reminder text, or
        // the full output when the task has no template.
        // Prefer stdout (actual results); fall back to stderr only if stdout is truly empty
        if result.status == .success && strongReminder {
            let trimmedStdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            // The panel scrolls, so it shows the unclamped text.
            let output = customBody ?? (trimmedStdout.isEmpty ? result.stderr : result.stdout)
            StrongReminderPanel.shared.show(
                taskName: taskName,
                output: output,
                durationMs: durationMs
            )
        }

        if isBackgroundService && result.canRestart {
            scheduleServiceRestartIfNeeded(taskId: taskId, lastStatus: result.status,
                                          runDuration: endTime.timeIntervalSince(startTime), context: modelContext)
        }

        return completedLog
    }

    /// Remove completed scheduled-run files and history, preserving the durable
    /// execution count so clearing diagnostics cannot re-arm a limited schedule.
    /// Active runs and streaming tasks truncate in place so writing continues.
    /// The active sink also drops pending UI batches before clearing its file.
    func clearLogs(for task: ScheduledTask, in context: ModelContext) throws {
        guard !RecordTransfer.shared.isRestoring else { return }
        let isScheduled = !task.isManualOnly && !task.isBackgroundService
        let activeOutput = executionOutputs[task.id]
        let activeURL = activeOutput?.fileWriter?.fileURL
        let activeFiles = Set(activeURL.map { LogFileWriter.filesIncludingArchives(at: $0) } ?? [])
        let runningFiles = Set(task.executionLogs.compactMap { log -> URL? in
            guard log.status == .running, let path = log.outputFilePath else { return nil }
            return URL(fileURLWithPath: path)
        })
        for url in TaskLogFiles.urls(for: task) where !activeFiles.contains(url) {
            if isScheduled && !runningFiles.contains(url) {
                if FileManager.default.fileExists(atPath: url.path) {
                    try LogFileWriter.removeFile(url)
                }
            } else {
                try LogFileWriter.truncate(url)
            }
        }
        if let activeOutput {
            try activeOutput.clear()
            if let buffer = LiveOutputManager.shared.outputBuffer(for: task.id) {
                LiveOutputManager.shared.outputChanged(taskId: task.id, buffer: buffer)
            }
        } else {
            LiveOutputManager.shared.clear(taskId: task.id)
        }
        for log in task.executionLogs where log.modelContext != nil {
            if isScheduled && log.status != .running {
                context.delete(log)
            } else {
                log.stdout = nil
                log.stderr = nil
                log.outputFileRanges = nil
            }
        }
        try context.save()
    }

    /// Re-launch a managed background command with exponential backoff.
    /// A user Stop (or app shutdown) records an explicit suppression marker,
    /// so an in-flight process completion can never resurrect the service.
    private func scheduleServiceRestartIfNeeded(
        taskId: UUID, lastStatus: ExecutionStatus, runDuration: TimeInterval, context: ModelContext
    ) {
        guard !isSuspendedForRestore, !stoppedServiceIDs.contains(taskId) else { return }
        let descriptor = FetchDescriptor<ScheduledTask>(predicate: #Predicate { $0.id == taskId })
        guard let service = try? context.fetch(descriptor).first,
              service.isEnabled,
              service.isBackgroundService else {
            serviceRestartBackoffs.removeValue(forKey: taskId)
            return
        }

        let shouldRestart: Bool = switch service.serviceRestartPolicy {
        case .never: false
        case .onFailure: lastStatus != .success
        case .always: true
        }
        guard shouldRestart else {
            serviceRestartBackoffs.removeValue(forKey: taskId)
            return
        }

        var backoff = serviceRestartBackoffs[taskId] ?? ServiceRestartBackoff()
        let delay = backoff.nextDelay(initialDelay: service.serviceRestartDelaySeconds, runDuration: runDuration)
        serviceRestartBackoffs[taskId] = backoff
        serviceRestartTasks.removeValue(forKey: taskId)?.cancel()
        serviceRestartDates[taskId] = Date().addingTimeInterval(delay)
        serviceRestartTasks[taskId] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.serviceRestartTasks.removeValue(forKey: taskId)
            guard !self.isSuspendedForRestore,
                  !self.stoppedServiceIDs.contains(taskId),
                  !(self.scheduler ?? TaskScheduler.shared).runningTaskIDs.contains(taskId) else {
                self.serviceRestartDates.removeValue(forKey: taskId)
                self.serviceRestartBackoffs.removeValue(forKey: taskId)
                return
            }
            let descriptor = FetchDescriptor<ScheduledTask>(predicate: #Predicate { $0.id == taskId })
            guard let service = try? context.fetch(descriptor).first,
                  service.isEnabled,
                  service.isBackgroundService,
                  service.serviceRestartPolicy == .always
                    || (service.serviceRestartPolicy == .onFailure && lastStatus != .success) else {
                self.serviceRestartBackoffs.removeValue(forKey: taskId)
                self.serviceRestartDates.removeValue(forKey: taskId)
                return
            }
            // execute marks the run active before clearing the waiting state.
            _ = await self.execute(task: service, triggeredBy: .launch, modelContext: context)
        }
    }

    /// Cancel a running task. Hits both the immediate child (zsh) and the
    /// whole process group so descendants like `node`, `python`, etc. don't
    /// orphan when zsh exits without forwarding SIGTERM.
    ///
    /// Adopted entries (re-acquired from a previous session) only have a
    /// PID and fingerprint — no `Process` object, no waitpid (we're not the parent).
    /// They get SIGTERM with a 3s SIGKILL escalation; we don't waitpid
    /// because launchd has the parent slot.
    func cancel(taskId: UUID) {
        stoppedServiceIDs.insert(taskId)
        serviceRestartTasks.removeValue(forKey: taskId)?.cancel()
        serviceRestartDates.removeValue(forKey: taskId)
        serviceRestartBackoffs.removeValue(forKey: taskId)
        // A queued execution has a control too: Stop prevents it from spawning.
        // The worker owns signals and escalation, even after the leader exits.
        executionControls[taskId]?.requestStop(.cancelled)

        if let identity = adoptedProcesses[taskId] {
            stopAdoptedGroup(taskId: taskId, identity: identity, restartAfterExit: false)
        }
    }

    private func stopAdoptedGroup(taskId: UUID, identity: ProcessReconciler.Identity, restartAfterExit: Bool) {
        guard adoptedStopTasks[taskId] == nil else { return }
        let group = identity.captureGroup() ?? adoptedGroups[taskId]
        adoptedGroups[taskId] = group
        group?.signal(SIGTERM)
        adoptedStopTasks[taskId] = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, self.adoptedProcesses[taskId] == identity else { return }
            if group?.signal(SIGKILL) == true && restartAfterExit {
                // Allow the kernel to reap the last member before evaluating
                // the restart policy. Never wait indefinitely on a stale PGID.
                for _ in 0..<25 {
                    guard ProcessReconciler.groupMayBeAlive(identity.pid) else { break }
                    try? await Task.sleep(for: .milliseconds(20))
                    guard !Task.isCancelled, self.adoptedProcesses[taskId] == identity else { return }
                }
            }
            self.adoptedStopTasks.removeValue(forKey: taskId)
            self.finishAdoption(taskId: taskId, identity: identity, restartAfterExit: restartAfterExit)
            (self.scheduler ?? TaskScheduler.shared).executionDidFinish(taskId)
        }
    }

    /// Adopted runs have no waiting worker. Hold their reservation while
    /// cleaning up any group members we can still positively identify.
    func pollAdoptedProcesses(in context: ModelContext) -> Set<UUID> {
        var exited: Set<UUID> = []
        for (taskId, identity) in adoptedProcesses {
            guard adoptedStopTasks[taskId] == nil, identity.status == .gone else { continue }
            if adoptedGroups[taskId]?.signal(0) == true {
                stopAdoptedGroup(taskId: taskId, identity: identity, restartAfterExit: true)
                continue
            }
            finishAdoption(taskId: taskId, identity: identity, restartAfterExit: true, fallback: context)
            (scheduler ?? TaskScheduler.shared).runningTaskIDs.remove(taskId)
            exited.insert(taskId)
        }
        return exited
    }

    private func finishAdoption(taskId: UUID, identity: ProcessReconciler.Identity,
                                restartAfterExit: Bool, fallback: ModelContext? = nil) {
        adoptedProcesses.removeValue(forKey: taskId)
        adoptedGroups.removeValue(forKey: taskId)
        guard let context = adoptedContexts.removeValue(forKey: taskId) ?? fallback else { return }
        let reason = restartAfterExit ? "exited externally" : "was stopped by user"
        let serviceStart = finalizeAdoptedLog(taskId: taskId,
            reason: "[Bear] Adopted process \(identity.pid) \(reason).", in: context)
        do { try context.save() }
        catch { NSLog("⚠️ Adopted process finalization failed: \(error)") }
        guard restartAfterExit, let serviceStart else { return }
        pauseIfGroupRemains(taskId: taskId, pid: identity.pid)
        // No waitpid relationship survives app restart. An unknown exit
        // counts as abnormal for onFailure/always.
        scheduleServiceRestartIfNeeded(taskId: taskId, lastStatus: .cancelled,
                                      runDuration: Date().timeIntervalSince(serviceStart), context: context)
    }

    private func pauseIfGroupRemains(taskId: UUID, pid: Int32) {
        guard ProcessReconciler.groupMayBeAlive(pid), stoppedServiceIDs.insert(taskId).inserted else { return }
        let output = LiveOutputManager.shared
        output.startTracking(taskId: taskId)
        output.appendStderr(taskId: taskId, data: Data(Self.restartPaused.utf8))
        output.stopTracking(taskId: taskId, preservingOutput: true)
    }

    /// Walk the most-recent `.running` log for `taskId` to a `.cancelled`
    /// terminal state. Used after we signal an adopted process — we don't
    /// have a `Process.waitUntilExit` to flush the log row for us.
    private func finalizeAdoptedLog(taskId: UUID, reason: String, in ctx: ModelContext) -> Date? {
        let runningRaw = ExecutionStatus.running.rawValue
        var descriptor = FetchDescriptor<ExecutionLog>(
            predicate: #Predicate { $0.statusRaw == runningRaw && $0.task?.id == taskId },
            sortBy: [SortDescriptor(\ExecutionLog.startedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        guard let log = try? ctx.fetch(descriptor).first else { return nil }
        if log.task?.isBackgroundService == true {
            let start = log.startedAt
            ctx.delete(log)
            return start
        }
        let now = Date()
        log.status = .cancelled
        log.finishedAt = now
        if log.durationMs == nil {
            log.durationMs = Int(now.timeIntervalSince(log.startedAt) * 1000)
        }
        if (log.stderr ?? "").isEmpty {
            log.stderr = reason
        }
        return nil
    }

    /// Quiesce execution before replacing the store's task records. Keep the
    /// main actor free while workers terminate children, drain pipes and save
    /// their final logs. New runs remain blocked until resumeAfterRestore().
    func suspendAndDrainForRestore() async {
        isSuspendedForRestore = true
        let ids = Set(activeLogs.keys)
            .union(adoptedProcesses.keys)
            .union(serviceRestartTasks.keys)
        for id in ids { cancel(taskId: id) }
        while !activeLogs.isEmpty || !adoptedProcesses.isEmpty {
            // Cancellation of the caller must not permit an early store swap.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                    continuation.resume()
                }
            }
        }
    }

    func resumeAfterRestore() {
        isSuspendedForRestore = false
    }

    /// Synchronously terminate every running script. Designed for app-quit:
    /// SIGTERM the whole tree, give it `graceful` seconds to clean up, then
    /// SIGKILL anything still alive. Blocks the caller — ok during
    /// applicationWillTerminate, since the app is dying anyway.
    ///
    /// Adopted processes (re-acquired from a previous session, with recorded fingerprints)
    /// go through the same two-stage flow via process-group signals.
    func cancelAll(graceful: TimeInterval = 0.3) {
        for control in executionControls.values { control.requestStop(.cancelled) }
        stoppedServiceIDs.formUnion(executionControls.keys)
        stoppedServiceIDs.formUnion(runningProcesses.keys)
        stoppedServiceIDs.formUnion(adoptedProcesses.keys)
        for restartTask in serviceRestartTasks.values { restartTask.cancel() }
        serviceRestartTasks.removeAll()
        serviceRestartDates.removeAll()
        serviceRestartBackoffs.removeAll()
        let processSnapshot = Array(runningProcesses.values)
        // Reuse an in-flight Stop's group proof if its leader already exited.
        let adoptedSnapshot = adoptedProcesses.compactMap { taskId, identity in
            identity.captureGroup() ?? adoptedGroups[taskId]
        }
        for stopTask in adoptedStopTasks.values { stopTask.cancel() }
        adoptedStopTasks.removeAll()
        adoptedGroups.removeAll()
        adoptedContexts.removeAll()
        runningProcesses.removeAll()
        adoptedProcesses.removeAll()

        guard !processSnapshot.isEmpty || !adoptedSnapshot.isEmpty else { return }

        for process in processSnapshot where process.isRunning {
            let pid = process.processIdentifier
            kill(-pid, SIGTERM)
            process.terminate()
        }
        for group in adoptedSnapshot {
            group.signal(SIGTERM)
        }

        Thread.sleep(forTimeInterval: graceful)

        for process in processSnapshot {
            let pid = process.processIdentifier
            kill(-pid, SIGKILL)
            if process.isRunning { kill(pid, SIGKILL) }
        }
        for group in adoptedSnapshot {
            group.signal(SIGKILL)
        }
    }

    /// Persist the running process's PID + start-time fingerprint to its
    /// ExecutionLog row. The worker captures the fingerprint off the main
    /// actor, then this method writes through the context that owns the run.
    private func persistRunningPID(taskId: UUID, pid: Int32, startTime: String?, saveImmediately: Bool) {
        guard let live = activeLogs[taskId], let ctx = live.modelContext, !live.isDeleted else { return }
        live.pid = pid
        live.processStartTime = startTime
        // An already exited child cannot be adopted. Its metadata is saved
        // with the terminal state. Save live PIDs before publishing output.
        if saveImmediately { try? ctx.save() }
    }

    // MARK: - Private

    /// Serialize the pipe reader with user-initiated Clear.
    private final class PipeOutputBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var stdout = ProcessOutputTail(maximumBytes: ExecutionLog.maxOutputSize)
        private var stderr = ProcessOutputTail(maximumBytes: ExecutionLog.maxOutputSize)
        let fileWriter: LogFileWriter?
        private let batcher: IOBatcher?
        private let expectsServiceLog: Bool
        private var reportedLogFailure = false
        private var scanner = NotificationDirectiveScanner()
        private var outputGeneration = 0

        init(fileWriter: LogFileWriter?, batcher: IOBatcher?, expectsServiceLog: Bool) {
            self.fileWriter = fileWriter
            self.batcher = batcher
            self.expectsServiceLog = expectsServiceLog
            reportLogFailureIfNeeded()
        }

        var generation: Int {
            lock.lock(); defer { lock.unlock() }
            return outputGeneration
        }

        func clear() throws {
            lock.lock(); defer { lock.unlock() }
            try fileWriter?.clear(includingArchives: true)
            stdout.clear()
            stderr.clear()
            scanner = NotificationDirectiveScanner()
            batcher?.clear()
            reportedLogFailure = false
            outputGeneration += 1
        }

        func consumeStdout(_ input: Data?) -> [NotificationDirective] {
            lock.lock(); defer { lock.unlock() }
            let (data, directives) = input.map(scanner.feed) ?? scanner.flush()
            stdout.append(data)
            fileWriter?.append(data)
            batcher?.appendStdout(data)
            reportLogFailureIfNeeded()
            return directives
        }

        func appendStderr(_ data: Data) {
            lock.lock(); defer { lock.unlock() }
            stderr.append(data)
            fileWriter?.append(data, stream: .stderr)
            batcher?.appendStderr(data)
            reportLogFailureIfNeeded()
        }

        // A file error should stay visible even if the service keeps running.
        // Write directly to the remaining sinks to avoid retrying a broken file.
        private func reportLogFailureIfNeeded() {
            guard expectsServiceLog, !reportedLogFailure, fileWriter?.writeFailed ?? true else { return }
            reportedLogFailure = true
            let warning = fileWriter == nil
                ? "[Bear] Cannot open the service log. Choose a new file path or check folder permissions."
                : "[Bear] Writing to the service log failed. Check disk space and file permissions."
            let data = Data(("\n" + warning + "\n").utf8)
            stderr.append(data)
            batcher?.appendStderr(data)
        }

        func read() -> (stdout: Data, stderr: Data, generation: Int) {
            lock.lock(); defer { lock.unlock() }
            reportLogFailureIfNeeded()
            return (stdout.data, stderr.data, outputGeneration)
        }
    }

    struct ShebangInvocation: Sendable, Equatable {
        let executable: String
        let arguments: [String]
    }

    /// Extract the interpreter and its arguments from a shebang line.
    ///
    /// - `#!/opt/homebrew/bin/bash` → `/opt/homebrew/bin/bash` (must exist on disk)
    /// - `#!/usr/bin/env python3` → `python3` — a *bare name*, deliberately left for the
    ///   wrapping shell to resolve at run time. By then `runProcess` has applied Homebrew's
    ///   shellenv, so it lands on the same binary the user gets in an interactive terminal.
    ///   Resolving it here against the app's own PATH would pick /usr/bin/python3 (3.9)
    ///   instead — the exact mismatch the brewPrefix in `runProcess` exists to avoid.
    ///
    /// Returns nil when there's no shebang, or an absolute interpreter doesn't exist.
    nonisolated static func parseShebangInvocation(from script: String) -> ShebangInvocation? {
        guard let firstLine = script.components(separatedBy: .newlines).first,
              firstLine.hasPrefix("#!") else { return nil }
        let interpreterLine = firstLine.dropFirst(2).trimmingCharacters(in: .whitespaces)
        var parts = interpreterLine.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        guard let first = parts.first, !first.isEmpty else { return nil }

        if first == "/usr/bin/env" {
            parts.removeFirst()
            if parts.first == "-S" {
                parts.removeFirst()
            }
            // Identify the language for validation. Execution preserves the
            // entire env invocation below instead of discarding these options.
            while let token = parts.first {
                if token == "-u" || token == "--unset" {
                    guard parts.count >= 2 else { return nil }
                    parts.removeFirst(2)
                } else if token.hasPrefix("-") || token.contains("=") {
                    parts.removeFirst()
                } else {
                    break
                }
            }
            guard let executable = parts.first, !executable.isEmpty else { return nil }
            return ShebangInvocation(executable: executable, arguments: Array(parts.dropFirst()))
        }

        if FileManager.default.isExecutableFile(atPath: first) {
            return ShebangInvocation(executable: first, arguments: Array(parts.dropFirst()))
        }
        return nil
    }

    /// Compatibility convenience for validation and interpreter classification.
    nonisolated static func parseShebang(from script: String) -> String? {
        parseShebangInvocation(from: script)?.executable
    }

    /// Shell prelude that drops a run into the user's interactive environment:
    /// Homebrew's shellenv, then the rc file matching the shell.
    ///
    /// Shared by execution and validation so `python3` / `node` / `jq` resolve to the
    /// same binaries in both. Without the Homebrew part they fall back to the system
    /// copies (e.g. /usr/bin/python3 3.9) rather than what's on the user's interactive
    /// $PATH — the mismatch that once surfaced as "script output gets truncated" when
    /// an inline python3 hit a syntax feature newer than 3.9.
    nonisolated static func environmentPrelude(for shell: String) -> String {
        let fm = FileManager.default
        let name = (shell as NSString).lastPathComponent
        let brewPrefix: String
        if let brew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first(where: fm.isExecutableFile(atPath:)) {
            if ["csh", "tcsh"].contains(name) {
                brewPrefix = "eval `\(brew) shellenv csh`; "
            } else {
                // Homebrew otherwise spawns ps to identify its parent shell.
                // Keep auto-detection for custom shells and wrappers.
                let argument = ["/bin/sh", "/bin/bash", "/bin/zsh"].contains(shell) ? " " + name : ""
                brewPrefix = "eval \"$(\(brew) shellenv\(argument) 2>/dev/null)\"; "
            }
        } else {
            brewPrefix = ""
        }
        if shell.hasSuffix("zsh") {
            return brewPrefix + "[ -f ~/.zshrc ] && source ~/.zshrc 2>/dev/null; "
        }
        if shell.hasSuffix("bash") {
            return brewPrefix + "[ -f ~/.bashrc ] && source ~/.bashrc 2>/dev/null; "
        }
        return brewPrefix
    }

    /// csh/tcsh accept -l only as their sole option; noninteractive commands
    /// use -c and still read the shell's normal rc files.
    nonisolated static func shellArguments(for shell: String, command: String) -> [String] {
        let isCShell = ["csh", "tcsh"].contains((shell as NSString).lastPathComponent)
        return (isCShell ? ["-c"] : ["-l", "-c"]) + [environmentPrelude(for: shell) + command]
    }

    /// Whether an interpreter is a shell rather than a language runtime.
    ///
    /// The list comes from `/etc/shells` at run time rather than a hardcoded set of
    /// names, so a user's non-standard login shell is recognized too. Compared by
    /// basename because a shebang may name the interpreter without a path.
    nonisolated static func isShellInterpreter(_ interpreter: String) -> Bool {
        let name = (interpreter as NSString).lastPathComponent
        return AvailableShells.load().contains { ($0 as NSString).lastPathComponent == name }
    }

    /// Wrap a value in single quotes so spaces/quotes in a path can't split the command.
    nonisolated static func singleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Decide which shell wraps the run, and what text that shell is handed, for a
    /// task backed by a script file or a staged inline script.
    ///
    /// The distinction that matters: a shebang names an **interpreter**, which is not
    /// necessarily a **shell**. `runProcess` invokes a wrapping shell, so
    /// we keep the user's shell as the wrapper, preserving rc files,
    /// preRunCommand, environment and cwd, and `exec` the named interpreter
    /// against the file on disk.
    ///
    /// `exec` matters: it replaces the shell process instead of forking a child, so the
    /// interpreter inherits the same PID. Timeout (SIGTERM→SIGKILL), cancellation and
    /// `ProcessReconciler`'s orphan adoption all act on the process actually doing the
    /// work, not on an idle shell wrapper.
    ///
    /// Pure function so it can be tested without SwiftData — see ScriptExecutorTests.
    nonisolated static func resolveFileExecution(
        fileContent: String,
        filePath: String,
        uiShell: String
    ) -> (shell: String, body: String) {
        if let firstLine = fileContent.components(separatedBy: .newlines).first,
           firstLine.hasPrefix("#!") {
            let words = firstLine.dropFirst(2).split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            if words.count == 2, words[0] == "/usr/bin/env" {
                // Preserve env itself so assignments and -u/-i take effect.
                // -S owns the remaining string, including its quotes. Do not
                // split it twice or a quoted value containing spaces is lost.
                let remainder = String(words[1])
                let arguments: [String]
                if let split = remainder.range(of: #"(?:^|\s)-S\s+"#, options: .regularExpression) {
                    arguments = remainder[..<split.lowerBound].split(whereSeparator: { $0.isWhitespace }).map(String.init)
                        + ["-S", String(remainder[split.upperBound...])]
                } else {
                    arguments = remainder.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                }
                let command = (["/usr/bin/env"] + arguments + [filePath])
                    .map(singleQuoted).joined(separator: " ")
                return (uiShell, "exec \(command)")
            }
        }
        guard let invocation = parseShebangInvocation(from: fileContent) else {
            // No usable shebang: fall back to the shell picked in the UI, as before.
            return (uiShell, fileContent)
        }
        let interpreter = invocation.executable
        // Execute every shebang-backed file by path, including shell scripts. Pasting a
        // shell file's contents into `<shell> -c` loses its script identity: `$0` becomes
        // the shell name and `BASH_SOURCE[0]` may be unset (and fatal under `set -u`).
        // Invoking the interpreter with the file path preserves those semantics while the
        // UI-selected wrapper still applies its environment prelude and pre-run command.
        let command = ([interpreter] + invocation.arguments + [filePath])
            .map(singleQuoted)
            .joined(separator: " ")
        return (uiShell, "exec \(command)")
    }

    /// Check if a string contains meaningful printable content (not just whitespace).
    /// Pure string math with no actor state, so `NotificationTemplate` can pick
    /// the same output stream off the main actor.
    nonisolated static func hasMeaningfulContent(_ text: String) -> Bool {
        text.contains(where: { !$0.isWhitespace && !$0.isNewline && ($0.asciiValue.map({ $0 >= 32 }) ?? true) })
    }

    private struct ProcessResult: Sendable {
        let stdout: String
        let stderr: String
        let exitCode: Int?
        let status: ExecutionStatus
        var outputGeneration: Int = 0
        var canRestart = true
    }

    private func runProcess(
        shell: String,
        script: String,
        workingDirectory: String?,
        environmentVariables: [String: String]?,
        timeoutSeconds: Int,
        taskId: UUID,
        ignoreExitCode: Bool = false,
        isBackgroundService: Bool,
        outputBuffer: PipeOutputBuffer
    ) async -> ProcessResult {
        // Use login shell (-l) for .zprofile, then source .zshrc/.bashrc
        // for user environment variables without full interactive mode
        // (which would load oh-my-zsh etc. and slow down execution).
        //
        return await runProcessCore(
            executableURL: URL(fileURLWithPath: shell),
            arguments: Self.shellArguments(for: shell, command: script),
            workingDirectory: workingDirectory,
            environmentVariables: environmentVariables,
            timeoutSeconds: timeoutSeconds,
            taskId: taskId,
            ignoreExitCode: ignoreExitCode,
            isBackgroundService: isBackgroundService,
            outputBuffer: outputBuffer
        )
    }

    /// Lower-level process runner. Handles live output streaming, timeout
    /// (SIGTERM/SIGKILL), cancellation registration, and the bounded-task
    /// semaphore.
    private func runProcessCore(
        executableURL: URL,
        arguments: [String],
        workingDirectory: String?,
        environmentVariables: [String: String]?,
        timeoutSeconds: Int,
        taskId: UUID,
        ignoreExitCode: Bool = false,
        isBackgroundService: Bool,
        outputBuffer: PipeOutputBuffer
    ) async -> ProcessResult {
        let isUnlimited = timeoutSeconds <= 0
        let control = executionControls[taskId] ?? ExecutionControl()
        let semaphore = executionSemaphore
        let logFileWriter = outputBuffer.fileWriter
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                defer { logFileWriter?.close() }
                // Wait off the main actor, with a cancellable queueing period.
                if !isUnlimited {
                    while semaphore.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
                        if control.stopReason != nil {
                            continuation.resume(returning: ProcessResult(
                                stdout: "", stderr: "", exitCode: nil, status: .cancelled))
                            return
                        }
                    }
                }
                defer { if !isUnlimited { semaphore.signal() } }
                guard control.stopReason == nil else {
                    continuation.resume(returning: ProcessResult(
                        stdout: "", stderr: "", exitCode: nil, status: .cancelled))
                    return
                }

                let process = Process()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.executableURL = executableURL
                process.arguments = arguments
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                if let dir = workingDirectory, !dir.isEmpty {
                    process.currentDirectoryURL = URL(fileURLWithPath: dir)
                }
                if let envVars = environmentVariables {
                    process.environment = ProcessInfo.processInfo.environment.merging(envVars) { _, new in new }
                }
                let gate = DirectiveNotificationGate()
                let fireDirective: @Sendable (NotificationDirective) -> Void = { directive in
                    DispatchQueue.main.async {
                        guard gate.count < DirectiveNotificationGate.maxPerRun,
                              UserDefaults.standard.object(forKey: "notificationsEnabled") as? Bool ?? true else { return }
                        gate.count += 1
                        NotificationManager.shared.sendNotification(title: directive.title, body: directive.body ?? "")
                    }
                }
                func consume(_ data: Data, stdout: Bool) {
                    if stdout {
                        outputBuffer.consumeStdout(data).forEach(fireDirective)
                    } else {
                        outputBuffer.appendStderr(data)
                    }
                }

                // Wake the pipe reader promptly when a short child exits. Keep
                // the deadline for cancellation, timeouts, and inherited pipes.
                let exited = DispatchSemaphore(value: 0)
                process.terminationHandler = { _ in exited.signal() }
                do { try process.run() } catch {
                    let message = "Failed to start process: \(error.localizedDescription)"
                    outputBuffer.appendStderr(Data(message.utf8))
                    logFileWriter?.close()
                    let snapshot = outputBuffer.read()
                    let result = ProcessResult(
                        stdout: "", stderr: decodeProcessOutput(snapshot.stderr), exitCode: nil,
                        status: control.stopReason ?? .failure, outputGeneration: snapshot.generation
                    )
                    continuation.resume(returning: result)
                    return
                }
                // Foundation creates a new process group on macOS. A short
                // launcher can be reaped before getpgid. Its surviving group
                // still reserves the PID until the last member exits.
                let pid = process.processIdentifier
                let pgid = getpgid(pid)
                let leaderAlreadyGone = pgid == -1 && errno == ESRCH
                let ownsGroup = pgid == pid || (isBackgroundService && leaderAlreadyGone
                    && kill(-pid, 0) == 0 && !ProcessReconciler.isAlive(pid: pid))
                let capturedStart = ProcessReconciler.startTime(pid: pid)
                // Output can be drained immediately. Publish it after the
                // recovery metadata has been written on the main actor.
                Task { @MainActor in
                    // Comparing the per-run token also works after its
                    // SwiftData log has been invalidated by a context reset.
                    if self.executionControls[taskId] === control {
                        self.runningProcesses[taskId] = process
                        self.persistRunningPID(taskId: taskId, pid: pid, startTime: capturedStart,
                                               saveImmediately: isBackgroundService || process.isRunning)
                        LiveOutputManager.shared.processRegistered(taskId: taskId)
                    }
                }
                func signalTree(_ signal: Int32) {
                    // A live leader after Process has exited means PID reuse.
                    if ownsGroup && (process.isRunning || !ProcessReconciler.isAlive(pid: pid)) {
                        kill(-pid, signal)
                    }
                    if process.isRunning { kill(pid, signal) }
                }

                // One worker reads both pipes without blocking. A descendant that
                // inherits a pipe cannot pin readDataToEndOfFile indefinitely.
                let handles = [stdoutPipe.fileHandleForReading, stderrPipe.fileHandleForReading]
                for handle in handles {
                    let fd = handle.fileDescriptor
                    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
                }
                defer { handles.forEach { try? $0.close() } }
                var eof = [false, false]
                var bytes = [UInt8](repeating: 0, count: 16 * 1024)
                let started = ProcessInfo.processInfo.systemUptime
                var stoppingAt: TimeInterval?
                var exitedAt: TimeInterval?
                var sentKill = false
                var canRestart = true
                while true {
                    for index in 0..<2 where !eof[index] {
                        // Bound each pass so a noisy stream cannot starve stop/deadline checks.
                        for _ in 0..<16 {
                            let count = read(handles[index].fileDescriptor, &bytes, bytes.count)
                            if count > 0 {
                                consume(Data(bytes.prefix(count)), stdout: index == 0)
                            } else {
                                if count == 0 || (errno != EAGAIN && errno != EINTR) { eof[index] = true }
                                break
                            }
                        }
                    }
                    let now = ProcessInfo.processInfo.systemUptime
                    let running = process.isRunning
                    if !running && exitedAt == nil { exitedAt = now }
                    let drained = !running && eof.allSatisfy({ $0 })
                    // A background launcher may redirect both pipes and exit
                    // immediately. Reap its remaining group before returning
                    // to the restart policy, even when both pipes reached EOF.
                    let serviceGroupAlive = isBackgroundService && !running
                        && ProcessReconciler.groupMayBeAlive(pid)
                    if serviceGroupAlive && (!ownsGroup || ProcessReconciler.isAlive(pid: pid)) {
                        canRestart = false
                        break
                    }
                    if drained && control.stopReason == nil && !serviceGroupAlive { break }
                    if !isUnlimited && now - started >= Double(timeoutSeconds) {
                        control.requestStop(.timeout)
                    }
                    // A shell may exit leaving background children holding its pipes.
                    // Give trailing output a bounded grace period, then clean them up.
                    let drainExpired = exitedAt.map { now - $0 >= 3 } ?? false
                    if stoppingAt == nil && (control.stopReason != nil || drainExpired || (drained && serviceGroupAlive)) {
                        stoppingAt = now
                        signalTree(SIGTERM)
                    }
                    if let stoppingAt, now - stoppingAt >= 3 && !sentKill {
                        signalTree(SIGKILL)
                        sentKill = true
                    }
                    if !running, let stoppingAt {
                        if drained && !serviceGroupAlive && (!ownsGroup || kill(-pid, 0) != 0) { break }
                        if now - stoppingAt >= 3.5 {
                            canRestart = !serviceGroupAlive
                            break
                        }
                    }
                    if running {
                        _ = exited.wait(timeout: .now() + .milliseconds(10))
                    } else {
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                }
                // Every exit from the loop has already observed !isRunning.
                // waitUntilExit() would run the worker's run loop again and
                // keep a scarce execution slot occupied after the child exited.
                outputBuffer.consumeStdout(nil).forEach(fireDirective)
                if !canRestart {
                    outputBuffer.appendStderr(Data(("\n" + Self.restartPaused + "\n").utf8))
                }
                logFileWriter?.close()
                let snapshot = outputBuffer.read()
                let exitCode = Int(process.terminationStatus)
                let status = control.stopReason ?? (
                    process.terminationReason == .exit && (exitCode == 0 || ignoreExitCode)
                        ? ExecutionStatus.success : .failure)
                let result = ProcessResult(
                    stdout: cleanTerminalOutput(decodeProcessOutput(snapshot.stdout)),
                    stderr: cleanTerminalOutput(decodeProcessOutput(snapshot.stderr)),
                    exitCode: exitCode, status: status, outputGeneration: snapshot.generation,
                    canRestart: canRestart)
                continuation.resume(returning: result)
            }
        }
    }
}
