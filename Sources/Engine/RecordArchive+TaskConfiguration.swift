import BearCore
import Foundation

extension RecordArchive {
    /// Task settings embedded in a record archive. TaskRecord stores the identity and run history.
    struct TaskConfiguration: Codable {
        let name: String
        let scriptBody: String
        let scriptFilePath: String?
        let preRunCommand: String
        let shell: String
        let scheduledDate: Date?
        let repeatType: String
        let endRepeatType: String
        let endRepeatDate: Date?
        let endRepeatCount: Int?
        let cronExpression: String?
        let intervalSeconds: Int?
        let workingDirectory: String?
        let environmentVariablesJSON: String?
        let notifyOnAction: Bool
        let hasDate: Bool
        let hasTime: Bool
        let timeoutSeconds: Int
        let notifyOnSuccess: Bool
        let notifyOnFailure: Bool
        let isEnabled: Bool
        let customIntervalValue: Int
        let customIntervalUnit: String
        let runMissedExecution: Bool
        let runOnLaunch: Bool
        let strongReminder: Bool
        let ignoreExitCode: Bool
        let notifyOnlyWhenOutput: Bool
        let createdAt: Date
        let isManualOnly: Bool
        let additionalTimes: [String]?
        let scheduleType: String
        let jitterSeconds: Int?
        let timeZoneIdentifier: String?
        let scheduleAnchorTimeZoneIdentifier: String?
        let notificationTemplateEnabled: Bool?
        let notificationTemplate: String?
        let isBackgroundService: Bool?
        let serviceAutoStart: Bool
        let serviceRestartPolicy: String
        let serviceRestartDelaySeconds: Int
        let serviceLogEnabled: Bool
        let serviceLogPath: String?
        let serviceLogMaxSizeMB: Int
        let serviceLogRotationCount: Int

        init(_ task: ScheduledTask) {
            name = task.name
            scriptBody = task.scriptBody
            scriptFilePath = task.scriptFilePath
            preRunCommand = task.preRunCommand
            shell = task.shell
            scheduledDate = task.scheduledDate
            repeatType = task.repeatTypeRaw
            endRepeatType = task.endRepeatTypeRaw
            endRepeatDate = task.endRepeatDate
            endRepeatCount = task.endRepeatCount
            cronExpression = task.cronExpression
            intervalSeconds = task.intervalSeconds
            workingDirectory = task.workingDirectory
            environmentVariablesJSON = task.environmentVariablesJSON
            notifyOnAction = task.notifyOnAction
            hasDate = task.hasDate
            hasTime = task.hasTime
            timeoutSeconds = task.timeoutSeconds
            notifyOnSuccess = task.notifyOnSuccess
            notifyOnFailure = task.notifyOnFailure
            isEnabled = task.isEnabled
            customIntervalValue = task.customIntervalValue
            customIntervalUnit = task.customIntervalUnitRaw
            runMissedExecution = task.runMissedExecution
            runOnLaunch = task.runOnLaunch
            strongReminder = task.strongReminder
            ignoreExitCode = task.ignoreExitCode
            notifyOnlyWhenOutput = task.notifyOnlyWhenOutput
            createdAt = task.createdAt
            isManualOnly = task.isManualOnly
            additionalTimes = {
                let raw = task.additionalTimes.compactMap { comps -> String? in
                    guard let h = comps.hour, let m = comps.minute else { return nil }
                    return String(format: "%02d:%02d", h, m)
                }
                return raw.isEmpty ? nil : raw
            }()
            scheduleType = task.scheduleType
            jitterSeconds = task.jitterSeconds > 0 ? task.jitterSeconds : nil
            timeZoneIdentifier = task.timeZoneIdentifier
            scheduleAnchorTimeZoneIdentifier = task.scheduleAnchorTimeZoneIdentifier
            notificationTemplateEnabled = task.notificationTemplateEnabled ? true : nil
            notificationTemplate = task.notificationTemplate.isEmpty ? nil : task.notificationTemplate
            isBackgroundService = task.isBackgroundService ? true : nil
            serviceAutoStart = task.serviceAutoStart
            serviceRestartPolicy = task.serviceRestartPolicyRaw
            serviceRestartDelaySeconds = task.serviceRestartDelaySeconds
            serviceLogEnabled = task.serviceLogEnabled
            serviceLogPath = task.serviceLogPath
            serviceLogMaxSizeMB = task.serviceLogMaxSizeMB
            serviceLogRotationCount = task.serviceLogRotationCount
        }

        func makeTask() -> ScheduledTask {
            let task = ScheduledTask(
                name: name,
                scriptBody: scriptBody,
                shell: shell,
                scheduledDate: scheduledDate,
                repeatType: RepeatType(rawValue: repeatType) ?? .daily,
                endRepeatType: EndRepeatType(rawValue: endRepeatType) ?? .never,
                endRepeatDate: endRepeatDate,
                endRepeatCount: endRepeatCount,
                isEnabled: isEnabled,
                workingDirectory: workingDirectory,
                timeoutSeconds: timeoutSeconds,
                notifyOnSuccess: notifyOnSuccess,
                notifyOnFailure: notifyOnFailure
            )
            task.environmentVariablesJSON = environmentVariablesJSON
            task.notifyOnAction = notifyOnAction
            task.hasDate = hasDate
            task.hasTime = hasTime
            task.scriptFilePath = scriptFilePath
            task.preRunCommand = preRunCommand
            task.cronExpression = cronExpression
            task.intervalSeconds = intervalSeconds
            task.scheduleType = scheduleType
            task.jitterSeconds = jitterSeconds ?? 0
            task.timeZoneIdentifier = timeZoneIdentifier
            task.scheduleAnchorTimeZoneIdentifier = scheduleAnchorTimeZoneIdentifier ?? task.scheduleCalendar.timeZone.identifier
            task.customIntervalValue = customIntervalValue
            task.customIntervalUnitRaw = customIntervalUnit
            task.runMissedExecution = runMissedExecution
            task.runOnLaunch = runOnLaunch
            task.strongReminder = strongReminder
            task.ignoreExitCode = ignoreExitCode
            task.notifyOnlyWhenOutput = notifyOnlyWhenOutput
            task.notificationTemplateEnabled = notificationTemplateEnabled ?? false
            task.notificationTemplate = notificationTemplate ?? ""
            task.isBackgroundService = isBackgroundService ?? false
            task.isManualOnly = isManualOnly || task.isBackgroundService
            task.serviceAutoStart = serviceAutoStart
            task.serviceRestartPolicyRaw = serviceRestartPolicy
            task.serviceRestartDelaySeconds = max(1, serviceRestartDelaySeconds)
            task.serviceLogEnabled = serviceLogEnabled
            task.serviceLogPath = serviceLogPath
            task.serviceLogMaxSizeMB = max(1, serviceLogMaxSizeMB)
            task.serviceLogRotationCount = max(0, serviceLogRotationCount)
            if let strings = additionalTimes, !strings.isEmpty {
                let comps = strings.compactMap { s -> DateComponents? in
                    let parts = s.split(separator: ":")
                    guard parts.count == 2,
                          let h = Int(parts[0]), (0...23).contains(h),
                          let m = Int(parts[1]), (0...59).contains(m)
                    else { return nil }
                    return DateComponents(hour: h, minute: m)
                }
                task.additionalTimes = comps
            }
            task.createdAt = createdAt
            return task
        }
    }
}
