import Foundation
import SwiftData
import BearCore

/// Imports tasks from the system crontab.
struct CrontabImporter {
    private static let importedTimeoutSeconds = 300

    struct CrontabEntry: Sendable {
        let cronExpression: String
        let command: String
        let originalLine: String
        fileprivate(set) var lineIndex = -1
        fileprivate var snapshot: String?
        let environment: [String: String]

        // Bear can offer "on app launch" as an explicit approximation of
        // @reboot, but it must never disable that system startup entry.
        var isReboot: Bool { cronExpression == "@reboot" }

        func canReplaceOriginal(with task: ScheduledTask) -> Bool {
            guard !isReboot, let script else { return false }
            return task.isEnabled && !task.isManualOnly && !task.isBackgroundService
                && task.scriptFilePath == nil && task.scriptBody == script
                && task.shell == (environment["SHELL"] ?? "/bin/sh")
                && (task.environmentVariables ?? [:]) == environment
                && task.preRunCommand.isEmpty && task.workingDirectory == nil
                && task.timeoutSeconds == CrontabImporter.importedTimeoutSeconds
                && task.schedule == .cron && task.cronExpression == cronExpression
                && task.timeZoneIdentifier == environment["CRON_TZ"]
                && task.endRepeatType == .never && task.jitterSeconds == 0
                && !task.runOnLaunch && !task.runMissedExecution && task.nextRunAt != nil
        }

        /// cron parses '%' even inside shell quotes. Bear doesn't supply cron's
        /// stdin payload or its macOS power-source condition.
        var script: String? {
            guard !command.isEmpty,
                  command.split(maxSplits: 1, whereSeparator: \.isWhitespace).first != "@AppleNotOnBattery"
            else { return nil }
            guard command.contains("%") else { return command }
            var result = ""
            var escaped = false
            for scalar in command.unicodeScalars {
                if escaped {
                    if scalar != "%" { result.append("\\") }
                    escaped = false
                } else if scalar == "\\" {
                    escaped = true
                    continue
                } else if scalar == "%" {
                    return nil
                }
                result.unicodeScalars.append(scalar)
            }
            if escaped { result.append("\\") }
            return result
        }

        init(
            cronExpression: String,
            command: String,
            originalLine: String,
            environment: [String: String] = [:]
        ) {
            self.cronExpression = cronExpression
            self.command = command
            self.originalLine = originalLine
            self.environment = environment
        }
    }

    /// Read current user's crontab entries
    static func readCrontab() async throws -> (entries: [CrontabEntry], skippedLines: [Int]) {
        try await Task.detached(priority: .userInitiated) {
            parseSnapshotReport(try readSnapshot(allowMissing: true))
        }.value
    }

    static func readSnapshot(
        allowMissing: Bool = false, executable: URL = URL(fileURLWithPath: "/usr/bin/crontab")
    ) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = ["-l"]
        process.standardOutput = pipe
        let errors = try ProcessInput.file("")
        process.standardError = errors
        try process.run()
        // Drain while the child is running. Waiting first can deadlock when a
        // large crontab fills the pipe and blocks the child before it exits.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if allowMissing, process.terminationReason == .exit, process.terminationStatus == 1, data.isEmpty {
            try errors.seek(toOffset: 0)
            let diagnostic = try errors.readToEnd() ?? Data()
            if String(decoding: diagnostic, as: UTF8.self).contains("no crontab for") { return "" }
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0,
              let output = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadUnknown) }
        return output
    }

    static func parseSnapshot(_ output: String) -> [CrontabEntry] {
        parseSnapshotReport(output).entries
    }

    static func parseSnapshotReport(_ output: String) -> (entries: [CrontabEntry], skippedLines: [Int]) {
        var entries: [CrontabEntry] = []
        var skippedLines: [Int] = []
        var environment: [String: String] = [:]
        for (index, line) in output.components(separatedBy: "\n").enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if let assignment = parseEnvironmentAssignment(trimmed) {
                environment[assignment.name] = assignment.value
                continue
            }

            if var entry = parseCrontabLine(trimmed, environment: environment), entry.script != nil {
                entry.lineIndex = index
                entry.snapshot = output
                entries.append(entry)
            } else {
                skippedLines.append(index + 1)
            }
        }
        return (entries, skippedLines)
    }

    /// Parse a single crontab line into cron expression + command
    static func parseCrontabLine(
        _ line: String,
        environment: [String: String] = [:]
    ) -> CrontabEntry? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("@") {
            let parts = trimmed.split(
                maxSplits: 1,
                omittingEmptySubsequences: true,
                whereSeparator: { $0.isWhitespace }
            )
            guard parts.count == 2 else { return nil }
            let macro = String(parts[0]).lowercased()
            let command = String(parts[1]).trimmingCharacters(in: .whitespaces)
            guard !command.isEmpty else { return nil }
            let expression: String
            switch macro {
            case "@reboot": expression = "@reboot"
            case "@yearly", "@annually": expression = "0 0 1 1 *"
            case "@monthly": expression = "0 0 1 * *"
            case "@weekly": expression = "0 0 * * 0"
            case "@daily", "@midnight": expression = "0 0 * * *"
            case "@hourly": expression = "0 * * * *"
            default: return nil
            }
            return CrontabEntry(
                cronExpression: expression,
                command: command,
                originalLine: trimmed,
                environment: environment
            )
        }

        let parts = trimmed.split(
            maxSplits: 5,
            omittingEmptySubsequences: true,
            whereSeparator: { $0.isWhitespace }
        )
        guard parts.count >= 6 else { return nil }

        let cronFields = parts[0..<5].joined(separator: " ")
        let command = String(parts[5...].joined(separator: " "))

        guard (try? CronExpression(parsing: cronFields)) != nil else { return nil }

        return CrontabEntry(
            cronExpression: cronFields,
            command: command.trimmingCharacters(in: .whitespaces),
            originalLine: trimmed,
            environment: environment
        )
    }

    /// Crontab assignments apply to all following entries. Preserve quoted
    /// values and optional whitespace around `=` instead of silently dropping
    /// PATH, SHELL, locale and application-specific variables during import.
    static func parseEnvironmentAssignment(_ line: String) -> (name: String, value: String)? {
        guard let equals = line.firstIndex(of: "=") else { return nil }
        let name = String(line[..<equals]).trimmingCharacters(in: .whitespaces)
        guard let first = name.unicodeScalars.first,
              CharacterSet.letters.union(CharacterSet(charactersIn: "_")).contains(first),
              name.unicodeScalars.dropFirst().allSatisfy({
                  CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_")).contains($0)
              }) else { return nil }
        var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        if value.count >= 2,
           (value.hasPrefix("\"") && value.hasSuffix("\"")
            || value.hasPrefix("'") && value.hasSuffix("'")) {
            value = String(value.dropFirst().dropLast())
        }
        return (name, value)
    }

    /// Convert a cron expression to the new RepeatType (best effort)
    static func cronToRepeatType(_ cron: String) -> (repeatType: RepeatType, date: Date?) {
        let calendar = Calendar.current
        let now = Date()

        switch cron {
        case "* * * * *":
            return (.everyMinute, now)
        case "*/5 * * * *":
            return (.every5Minutes, now)
        case "*/15 * * * *":
            return (.every15Minutes, now)
        case "*/30 * * * *":
            return (.every30Minutes, now)
        case let c where c.hasPrefix("0 ") && c.hasSuffix(" * * *"):
            // "0 N * * *" → daily at N:00
            let parts = c.split(separator: " ")
            if parts.count == 5, let hour = Int(parts[1]) {
                var comps = calendar.dateComponents([.year, .month, .day], from: now)
                comps.hour = hour
                comps.minute = 0
                let date = calendar.date(from: comps) ?? now
                return (.daily, date)
            }
            return (.daily, now)
        case let c where c.contains("* * 1"):
            // Weekly Monday
            return (.weekly, now)
        case let c where c.contains("* * 0"):
            // Weekly Sunday
            return (.weekly, now)
        default:
            // For complex expressions, try to parse minute/hour for daily
            let parts = cron.split(separator: " ")
            if parts.count == 5,
               let minute = Int(parts[0]),
               let hour = Int(parts[1]),
               parts[2] == "*", parts[3] == "*", parts[4] == "*" {
                var comps = calendar.dateComponents([.year, .month, .day], from: now)
                comps.hour = hour
                comps.minute = minute
                let date = calendar.date(from: comps) ?? now
                return (.daily, date)
            }
            // Fallback: use hourly with legacy cron
            return (.hourly, now)
        }
    }

    /// Import crontab entries as ScheduledTask objects.
    /// Throws the underlying save error so the caller can present UI;
    /// this keeps the importer free of AppKit/UI dependencies.
    @MainActor
    static func importEntries(
        _ entries: [CrontabEntry], into context: ModelContext,
        didSave: ([UUID]) -> Void = { _ in }
    ) throws -> Int {
        guard !RecordTransfer.shared.isRestoring else { throw CocoaError(.userCancelled) }
        var insertedTasks: [ScheduledTask] = []
        for entry in entries {
            guard let script = entry.script else { continue }
            let isReboot = entry.isReboot
            let scheduleInfo: (repeatType: RepeatType, date: Date?) = isReboot
                ? (RepeatType.never, nil)
                : cronToRepeatType(entry.cronExpression)

            // Generate a name from the command
            let name = generateTaskName(from: entry.command)

            let task = ScheduledTask(
                name: name,
                scriptBody: script,
                shell: entry.environment["SHELL"] ?? "/bin/sh",
                scheduledDate: scheduleInfo.date,
                repeatType: scheduleInfo.repeatType,
                endRepeatType: .never,
                isEnabled: true,
                timeoutSeconds: importedTimeoutSeconds,
                notifyOnFailure: true
            )
            task.environmentVariables = entry.environment.isEmpty ? nil : entry.environment
            if let cronTimeZone = entry.environment["CRON_TZ"],
               TimeZone(identifier: cronTimeZone) != nil {
                task.timeZoneIdentifier = cronTimeZone
            }
            if isReboot {
                task.runOnLaunch = true
                task.schedule = .interval
                task.cronExpression = nil
                task.nextRunAt = nil
            } else {
                // Store original cron for reference and exact scheduling.
                task.cronExpression = entry.cronExpression
                task.schedule = .cron
                task.nextRunAt = TaskScheduler.shared.computeNextRunDate(for: task)
            }

            context.insert(task)
            insertedTasks.append(task)
        }
        guard !insertedTasks.isEmpty else { return 0 }
        do {
            try context.save()
        } catch {
            // Surgically delete the pending inserts rather than calling rollback(),
            // which would also revert unrelated concurrent edits on the same context.
            for task in insertedTasks {
                context.delete(task)
            }
            throw error
        }
        didSave(insertedTasks.map(\.id))
        return insertedTasks.count
    }

    /// Comment out specified lines in the crontab
    static func commentOutEntries(_ entries: [CrontabEntry]) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            commentOutEntriesBlocking(entries)
        }.value
    }

    static func commentOutEntriesBlocking(
        _ entries: [CrontabEntry],
        read: () throws -> String = { try readSnapshot() },
        install: (String) throws -> Bool = installSnapshot
    ) -> Bool {
        do {
            guard let snapshot = entries.first?.snapshot, !snapshot.isEmpty,
                  try read().utf8.elementsEqual(snapshot.utf8) else { return false }
            var lines = snapshot.components(separatedBy: "\n")
            for entry in entries {
                let index = entry.lineIndex
                guard !entry.isReboot, entry.script != nil, entry.snapshot == snapshot, lines.indices.contains(index),
                      lines[index].trimmingCharacters(in: .whitespaces) == entry.originalLine
                else { return false }
                lines[index] = "# [Bear imported] " + lines[index]
            }
            return try install(lines.joined(separator: "\n"))
        } catch {
            return false
        }
    }

    private static func installSnapshot(_ text: String) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/crontab")
        process.arguments = ["-"]
        process.standardInput = try ProcessInput.file(text)
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationReason == .exit && process.terminationStatus == 0
    }

    /// Generate a readable task name from the command
    private static func generateTaskName(from command: String) -> String {
        // Take the first meaningful part of the command
        let cleaned = command
            .replacingOccurrences(of: "&&", with: " ")
            .replacingOccurrences(of: "||", with: " ")
            .replacingOccurrences(of: "|", with: " ")
            .replacingOccurrences(of: ";", with: " ")

        let firstCommand = cleaned.split(separator: " ").first.map(String.init) ?? command

        // Extract just the binary name
        let binary = (firstCommand as NSString).lastPathComponent

        if binary.isEmpty {
            return "Imported Task"
        }
        return "crontab: \(binary)"
    }
}
