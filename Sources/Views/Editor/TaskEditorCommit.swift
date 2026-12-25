import Foundation
import SwiftData
import BearCore

/// Stage edits off-context. Undo only editor-owned values on failure so a
/// concurrent run or pending edits to other tasks are never rolled back.
@MainActor
enum TaskEditorCommit {
    enum Failure: Error { case deleted }

    static func validate(_ task: ScheduledTask?, id: UUID?, in context: ModelContext) throws {
        guard let id else { return }
        guard let task, task.modelContext === context, !task.isDeleted else { throw Failure.deleted }
        let request = FetchDescriptor<ScheduledTask>(predicate: #Predicate { $0.id == id })
        guard try context.fetch(request).contains(where: { $0 === task }) else { throw Failure.deleted }
    }

    static func save(_ draft: ScheduledTask, existing: ScheduledTask?, in context: ModelContext,
                     commit: (ModelContext) throws -> Void = { try $0.save() }) throws -> ScheduledTask {
        guard let existing else {
            context.insert(draft)
            do { try commit(context) }
            catch { context.delete(draft); throw error }
            return draft
        }
        try validate(existing, id: draft.id, in: context)
        var undo: [@MainActor () -> Void] = []
        @MainActor
        func apply<T: Equatable>(_ key: ReferenceWritableKeyPath<ScheduledTask, T>) {
            let old = existing[keyPath: key]
            guard old != draft[keyPath: key] else { return }
            undo.append { existing[keyPath: key] = old }
            existing[keyPath: key] = draft[keyPath: key]
        }
        apply(\.name)
        apply(\.shell)
        apply(\.preRunCommand)
        apply(\.workingDirectory)
        apply(\.timeoutSeconds)
        apply(\.notifyOnSuccess)
        apply(\.notifyOnFailure)
        apply(\.notifyOnAction)
        apply(\.notifyOnlyWhenOutput)
        apply(\.notificationTemplateEnabled)
        apply(\.notificationTemplate)
        apply(\.strongReminder)
        apply(\.ignoreExitCode)
        apply(\.isEnabled)
        apply(\.updatedAt)
        apply(\.isBackgroundService)
        apply(\.serviceAutoStart)
        apply(\.serviceRestartPolicyRaw)
        apply(\.serviceRestartDelaySeconds)
        apply(\.serviceLogEnabled)
        apply(\.serviceLogPath)
        apply(\.serviceLogMaxSizeMB)
        apply(\.serviceLogRotationCount)
        apply(\.isManualOnly)
        apply(\.hasDate)
        apply(\.hasTime)
        apply(\.scheduledDate)
        apply(\.repeatTypeRaw)
        apply(\.customIntervalValue)
        apply(\.customIntervalUnitRaw)
        apply(\.scheduleType)
        apply(\.cronExpression)
        apply(\.intervalSeconds)
        apply(\.timeZoneIdentifier)
        apply(\.scheduleAnchorTimeZoneIdentifier)
        apply(\.jitterSeconds)
        apply(\.endRepeatTypeRaw)
        apply(\.endRepeatDate)
        apply(\.endRepeatCount)
        apply(\.runMissedExecution)
        apply(\.runOnLaunch)
        apply(\.additionalTimesJSON)
        apply(\.scriptFilePath)
        apply(\.scriptBody)
        apply(\.nextRunAt)
        do { try commit(context) }
        catch {
            for restore in undo.reversed() { restore() }
            throw error
        }
        return existing
    }
}
