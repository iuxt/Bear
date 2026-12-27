import Foundation
import SwiftData
import BearCore

/// Shared delete path for execution logs removed from the log lists.
///
/// Deleting selected history rows returns only those executions to the task's
/// run budget. Clear Logs and retention may already have removed other rows
/// while preserving the durable execution count.
enum LogDeletion {
    /// The row to select once `doomed` is removed from `visible`.
    ///
    /// Standard list behavior: land on the nearest surviving row *below* the
    /// deleted block, or fall back to the nearest one *above* when the block
    /// ran to the end. Returns nil only when nothing survives.
    ///
    /// Must be called *before* the delete — afterwards the array has already
    /// changed and the deleted models are invalidated.
    static func selectionAfterDeleting(
        _ doomed: [ExecutionLog],
        from visible: [ExecutionLog]
    ) -> ExecutionLog? {
        let removed = Set(doomed)
        guard let firstIndex = visible.firstIndex(where: { removed.contains($0) }) else {
            return nil
        }
        // Search down from the first removed row, then up from it. A
        // multi-select can be discontiguous, so scan rather than offset.
        if let next = visible[firstIndex...].first(where: { !removed.contains($0) }) {
            return next
        }
        return visible[..<firstIndex].last(where: { !removed.contains($0) })
    }

    /// Deletes `logs` and updates the associated counters in one transaction.
    ///
    /// Skips models already detached from a context so a stale selection
    /// can't trap. No-ops on an empty (or fully stale) input.
    @MainActor
    static func delete(_ logs: [ExecutionLog], in context: ModelContext) {
        guard !RecordTransfer.shared.isRestoring else { return }
        var seen = Set<PersistentIdentifier>()
        let live = logs.filter {
            $0.modelContext === context && !$0.isDeleted && $0.status != .running
                && seen.insert($0.persistentModelID).inserted
        }
        guard !live.isEmpty else { return }

        let fileURLs = live.compactMap { $0.outputFilePath }.map { URL(fileURLWithPath: $0) }
        do {
            try context.transaction {
                var removed: [ScheduledTask: Int] = [:]
                for log in live {
                    if let task = log.task, !task.isBackgroundService {
                        removed[task, default: 0] += 1
                    }
                    context.delete(log)
                }
                for (task, count) in removed {
                    task.executionCount = max(0, task.executionCount - count)
                    if task.isEnabled && task.nextRunAt == nil {
                        task.nextRunAt = TaskScheduler.shared.computeNextRunDate(for: task)
                    }
                }
            }
        } catch {
            NSLog("⚠️ delete logs save failed: \(error)")
            return
        }

        for url in fileURLs { try? LogFileWriter.removeFile(url) }

        TaskScheduler.shared.rebuildSchedule()
    }
}
