import AppKit
import SwiftData
import Foundation
import UniformTypeIdentifiers
import BearCore

/// Exports execution logs as plain-text `.log` files.
///
/// - A single log exports to one `.log` file.
/// - A batch ("Export All") exports to a `.zip` archive holding one `.log`
///   file per log entry — one file per list row, named by the run's date —
///   so the archive mirrors the on-screen log list.
///
/// The file body uses fixed, locale-neutral English field labels (Task, Status,
/// Duration, STDOUT, …) on purpose: a `.log` artifact is a technical document
/// that should stay stable and greppable regardless of the app's UI language.
/// Only the surrounding UI (buttons, save-panel title) is localized.
@MainActor
struct LogExporter {

    /// Export a single log to a `.log` file.
    static func exportLog(_ log: ExecutionLog) {
        let base = "\(fileStamp.string(from: log.startedAt))-\(sanitize(log.task?.name ?? L10n.tr("log.unknown_task")))"
        save(render: { try renderOne(log).write(to: $0, atomically: true, encoding: .utf8) },
             contentType: UTType(filenameExtension: "log") ?? .plainText,
             suggestedName: "\(base).log")
    }

    /// Export a batch of logs to a `.zip` archive, one `.log` per entry.
    /// `nameHint` seeds the archive name (e.g. a task name, or "Bear").
    static func exportLogs(_ logs: [ExecutionLog], nameHint: String) {
        guard !logs.isEmpty else { return }
        exportArchive(nameHint: nameHint) { visit in
            for log in logs where log.modelContext != nil { try visit(log) }
        }
    }

    /// Keep the display limit independent of the export. Fetch in batches so
    /// a long retention period doesn't materialize all output at once.
    static func exportHistory(_ descriptor: FetchDescriptor<ExecutionLog>, in context: ModelContext) {
        exportArchive(nameHint: "Bear") { visit in
            try context.enumerate(descriptor, batchSize: 100) { try visit($0) }
        }
    }

    typealias LogSource = (_ visit: (ExecutionLog) throws -> Void) throws -> Void

    private static func exportArchive(nameHint: String, logs: LogSource) {
        let hint = sanitize(nameHint)
        let folder = "\(hint)-logs-\(fileStamp.string(from: Date()))"
        save(render: { try makeZip(folderName: folder, logs: logs, to: $0) },
             contentType: .zip,
             suggestedName: "\(folder).zip")
    }

    // MARK: - Save panel

    /// Runs the save panel, then hands the chosen URL to `render` (which writes
    /// the file/archive). Write failures surface through the shared error alert.
    private static func save(render: (URL) throws -> Void,
                             contentType: UTType,
                             suggestedName: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [contentType]
        panel.nameFieldStringValue = suggestedName
        panel.title = L10n.tr("log.export.title")

        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            try render(url)
            // Reveal the exported file in Finder (selected, not opened — so a
            // .zip isn't auto-unarchived).
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            presentErrorAlert(titleKey: "error.export_failed.title",
                              messageKey: "error.export_failed.message",
                              error: error)
        }
    }

    // MARK: - Zip

    /// Build a `.zip` at `destination` one log at a time. Uses
    /// `NSFileCoordinator(.forUploading)` — the system's dependency-free zipper —
    /// over a temporary folder so the archive contains `<folderName>/<file>.log`.
    static func makeZip(folderName: String, logs: LogSource, to destination: URL) throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("bear-export-\(UUID().uuidString)", isDirectory: true)
        let dir = tmpRoot.appendingPathComponent(folderName, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        // An archive created on a case-sensitive volume may be extracted on
        // the default case-insensitive one. Keep the original display casing.
        var occurrences: [String: Int] = [:]
        var used = Set<String>()
        try logs { log in
            let base = "\(fileStamp.string(from: log.startedAt))-\(sanitize(log.task?.name ?? L10n.tr("log.unknown_task")))"
            let key = base.folding(options: .caseInsensitive, locale: nil)
            var number = occurrences[key, default: 1]
            var suffix = number == 1 ? "" : "-\(number)"
            while !used.insert(key + suffix).inserted {
                number += 1
                suffix = "-\(number)"
            }
            occurrences[key] = number + 1
            let url = dir.appendingPathComponent("\(base)\(suffix).log")
            try Data(renderOne(log).utf8).write(to: url, options: .withoutOverwriting)
        }

        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        var writeError: Error?
        coordinator.coordinate(readingItemAt: dir, options: [.forUploading], error: &coordError) { zippedURL in
            do {
                if fm.fileExists(atPath: destination.path) {
                    try LogFileWriter.removeFile(destination)
                }
                try fm.copyItem(at: zippedURL, to: destination)
            } catch {
                writeError = error
            }
        }
        if let coordError { throw coordError }
        if let writeError { throw writeError }
    }

    // MARK: - Rendering

    private static func renderOne(_ log: ExecutionLog) -> String {
        let sep = String(repeating: "=", count: 64)
        var lines: [String] = []
        lines.append(sep)
        lines.append(field("Task", log.task?.name ?? L10n.tr("log.unknown_task")))
        lines.append(field("Status", log.status.displayName))
        lines.append(field("Trigger", log.triggeredBy.displayName))
        lines.append(field("Started", bodyStamp.string(from: log.startedAt)))
        if let finished = log.finishedAt {
            lines.append(field("Finished", bodyStamp.string(from: finished)))
        }
        if let ms = log.durationMs {
            lines.append(field("Duration", ExecutionLog.formatDuration(ms)))
        }
        if let code = log.exitCode {
            lines.append(field("Exit Code", "\(code)"))
        }
        lines.append(sep)

        let output = StoredLogOutput(log).resolved(at: log.outputFilePath)
        if let stdout = output.stdout, !stdout.isEmpty {
            lines.append("STDOUT:")
            lines.append(stdout)
        }
        if let stderr = output.stderr, !stderr.isEmpty {
            if output.stdout?.isEmpty == false { lines.append("") }
            lines.append("STDERR:")
            lines.append(stderr)
        }
        return lines.joined(separator: "\n")
    }

    private static func field(_ label: String, _ value: String) -> String {
        // Pad labels to a column so the header block lines up.
        let padded = label.padding(toLength: 12, withPad: " ", startingAt: 0)
        return "\(padded)\(value)"
    }

    // MARK: - Formatters

    /// Compact, filesystem-safe timestamp for filenames.
    private static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    /// Readable timestamp for the file body.
    private static let bodyStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    /// Strip characters that are illegal or awkward in filenames.
    private static func sanitize(_ name: String) -> String {
        let cleaned = name.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Bear" : cleaned
    }
}
