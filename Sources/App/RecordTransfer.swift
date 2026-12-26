import AppKit
import BearCore
import SwiftData
import UniformTypeIdentifiers

/// Shared by Settings and the File menu. Only a validated snapshot goes to
/// the confirmation dialog, so cancelling never pauses or stops a task.
@MainActor
final class RecordTransfer: ObservableObject {
    static let shared = RecordTransfer()
    @Published private(set) var isBusy = false
    private(set) var isRestoring = false
    private let archiveType = UTType(filenameExtension: RecordArchive.fileExtension) ?? .data

    func exportRecords() {
        guard !isBusy else { return }
        let panel = NSSavePanel()
        panel.title = L10n.tr("transfer.export")
        panel.allowedContentTypes = [archiveType]
        panel.canCreateDirectories = true
        let stamp = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "Bear-\(stamp).\(RecordArchive.fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                let container = BearApp._sharedModelContainer
                try container.mainContext.save()
                let counts = try await Task.detached(priority: .userInitiated) {
                    try RecordArchive.write(from: ModelContext(container), to: url)
                }.value
                report("transfer.exported", L10n.tr("transfer.counts", counts.tasks, counts.logs) + "\n" + url.path)
            } catch {
                presentErrorAlert(titleKey: "error.export_failed.title",
                                  messageKey: "error.export_failed.message", error: error)
            }
        }
    }

    func importRecords() {
        guard !isBusy else { return }
        let panel = NSOpenPanel()
        panel.title = L10n.tr("transfer.import")
        panel.allowedContentTypes = [archiveType]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        isBusy = true
        Task {
            defer { isBusy = false }
            let archive: RecordArchive
            do {
                archive = try await Task.detached(priority: .userInitiated) {
                    try RecordArchive(reading: url)
                }.value
            } catch {
                presentErrorAlert(titleKey: "error.import_failed.title",
                                  messageKey: "error.import_decode_failed", error: error)
                return
            }
            let counts = L10n.tr("transfer.counts", archive.taskCount, archive.logCount)
            let summary = url.lastPathComponent + "\n" + counts
            guard confirmImport(summary) else { return }
            do {
                try await restore(archive)
                if BearApp._needsRecovery {
                    restart()
                } else {
                    await TaskLogFiles.backfillHistory(in: BearApp._sharedModelContainer)
                    report("transfer.restored", summary)
                }
            } catch {
                report("error.import_failed.title", error.localizedDescription)
            }
        }
    }

    private func confirmImport(_ summary: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.tr("transfer.confirm")
        alert.informativeText = summary + "\n\n" + L10n.tr("transfer.warning")
        alert.addButton(withTitle: L10n.tr("editor.cancel"))
        alert.addButton(withTitle: L10n.tr("transfer.restore")).hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return false }
        return !BearApp._needsRecovery || AppDelegate.confirmTerminationOfRunningScripts()
    }

    private func restore(_ archive: RecordArchive) async throws {
        let container = BearApp._sharedModelContainer
        let context = container.mainContext
        try context.save()

        isRestoring = true
        let scheduler = TaskScheduler.shared
        let executor = ScriptExecutor.shared
        scheduler.pauseForRestore()
        await executor.suspendAndDrainForRestore()
        var restarting = false
        defer {
            isRestoring = false
            if !restarting {
                executor.resumeAfterRestore()
                scheduler.resumeAfterRestore()
            }
        }

        if BearApp._needsRecovery {
            // A failed database open leaves only an in-memory context. Build
            // a persistent replacement before restarting the app.
            let url = BearApp._storeURL
            try await Task.detached(priority: .userInitiated) {
                try StoreRecovery.restore(archive, to: url)
            }.value
            restarting = true
            return
        }

        try await Task.detached(priority: .userInitiated) {
            try archive.replaceRecords(in: ModelContext(container))
        }.value
        TaskSelectionState.shared.selectedTask = nil
        let now = Date()
        for task in try context.fetch(FetchDescriptor<ScheduledTask>()) {
            _ = task.rebaseScheduleIfNeeded()
            task.alignTimeOnlySchedule(asOf: now)
            if task.isEnabled {
                task.nextRunAt = scheduler.computeNextRunDate(for: task, after: now)
            }
        }
        try context.save()
    }

    private func report(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = L10n.tr(title)
        alert.informativeText = message
        alert.runModal()
    }

    private func restart() {
        let script = """
        while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.5; done
        open \(ScriptExecutor.singleQuoted(Bundle.main.bundlePath))
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        try? process.run()
        AppDelegate.shouldReallyQuit = true
        NSApp.terminate(nil)
    }
}
