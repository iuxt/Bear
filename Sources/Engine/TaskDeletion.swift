import BearCore
import SwiftData

/// All three delete actions must drop the stopped service's cached tail, but
/// only once its deletion is durable. Never read a model after the commit.
@MainActor
enum TaskDeletion {
    static func delete(_ task: ScheduledTask, in context: ModelContext) throws {
        guard !RecordTransfer.shared.isRestoring,
              task.modelContext === context, !task.isDeleted else { return }
        let id = task.id
        let name = task.name
        let logPath = task.serviceLogPath
        let rotations = task.serviceLogRotationCount
        let paths = task.executionLogs.compactMap(\.outputFilePath)
        ScriptExecutor.shared.cancel(taskId: id)
        if TaskSelectionState.shared.selectedTask === task {
            TaskSelectionState.shared.selectedTask = nil
        }
        context.delete(task)
        try context.save()
        LiveOutputManager.shared.stopTracking(taskId: id)
        LogFileWriter.deleteFile(for: name, taskId: id, path: logPath,
                                 rotationCount: rotations, executionFilePaths: paths)
        TaskScheduler.shared.rebuildSchedule()
    }
}
