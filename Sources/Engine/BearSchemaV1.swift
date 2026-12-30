import Foundation
import SwiftData

/// Frozen shape of the final unversioned store. Keep these names and types
/// independent of the live models so older stores can still be opened.
enum BearSchemaV1: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)
    static var models: [any PersistentModel.Type] { [ScheduledTask.self, ExecutionLog.self] }

    @Model
    final class ScheduledTask {
        var id: UUID = UUID()
        var serialNumber: Int = 0
        var name: String = ""
        var scriptBody: String = ""
        var scriptFilePath: String?
        var preRunCommand: String = ""
        var shell: String = ""
        var scheduleType: String = ""
        var cronExpression: String?
        var intervalSeconds: Int?
        var scheduledDate: Date?
        var hasDate: Bool = true
        var hasTime: Bool = true
        var repeatTypeRaw: String = "daily"
        var endRepeatTypeRaw: String = "never"
        var endRepeatDate: Date?
        var endRepeatCount: Int?
        var executionCount: Int = 0
        var customIntervalValue: Int = 1
        var customIntervalUnitRaw: String = "day"
        var additionalTimesJSON: String?
        var isEnabled: Bool = false
        var isManualOnly: Bool = false
        var isBackgroundService: Bool = false
        var serviceAutoStart: Bool = true
        var serviceRestartPolicyRaw: String = "onFailure"
        var serviceRestartDelaySeconds: Int = 3
        var serviceLogEnabled: Bool = true
        var serviceLogPath: String? = nil
        var serviceLogMaxSizeMB: Int = 10
        var serviceLogRotationCount: Int = 5
        var createdAt: Date = Date()
        var updatedAt: Date = Date()
        var lastRunAt: Date?
        var lastManualRunAt: Date?
        var nextRunAt: Date?
        var workingDirectory: String?
        var environmentVariablesJSON: String?
        var timeoutSeconds: Int = 0
        var notifyOnSuccess: Bool = false
        var notifyOnFailure: Bool = false
        var notifyOnlyWhenOutput: Bool = false
        var notificationTemplateEnabled: Bool = false
        var notificationTemplate: String = ""
        var runMissedExecution: Bool = false
        var runOnLaunch: Bool = false
        var strongReminder: Bool = false
        var ignoreExitCode: Bool = false
        var notifyOnAction: Bool = false
        var jitterSeconds: Int = 0
        var timeZoneIdentifier: String? = nil
        var scheduleAnchorTimeZoneIdentifier: String? = nil
        @Relationship(deleteRule: .cascade, inverse: \ExecutionLog.task)
        var executionLogs: [ExecutionLog] = []
        init() {}
    }

    @Model
    final class ExecutionLog {
        var id: UUID = UUID()
        @Relationship(deleteRule: .noAction, minimumModelCount: 0, maximumModelCount: 1)
        var task: ScheduledTask?
        var startedAt: Date = Date()
        var finishedAt: Date?
        var statusRaw: String = "running"
        var exitCode: Int?
        var stdout: String?
        var stderr: String?
        var durationMs: Int?
        var triggeredByRaw: String = "manual"
        var outputFilePath: String? = nil
        var outputFileDeleted: Bool = false
        var pid: Int32?
        var processStartTime: String?
        init() {}
    }
}
