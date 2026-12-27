import Foundation
import BearCore

/// The editor's schedule is applied identically when previewing and saving.
struct TaskScheduleConfiguration {
    var isManualOnly = false
    var hasDate = true
    var hasTime = true
    var scheduledDate = Date()
    var originalTimeOnlyAnchor: Date?
    var repeatType: RepeatType = .daily
    var customIntervalValue = 1
    var customIntervalUnit: CustomRepeatUnit = .day
    var useCron = false
    var cronExpression = ""
    var additionalTimes: [DateComponents] = []
    var endRepeatType: EndRepeatType = .never
    var endRepeatDate: Date?
    var endRepeatCount: Int?
    var jitterSeconds = 0
    var timeZoneID: String?
    var runMissedExecution = false
    var runOnLaunch = false

    static func legacyInterval(_ task: ScheduledTask) -> Self? {
        guard task.schedule == .interval, task.scheduledDate == nil,
              let seconds = task.intervalSeconds, seconds > 0 else { return nil }
        return Self(hasDate: false, hasTime: false, repeatType: .custom,
                    customIntervalValue: seconds, customIntervalUnit: .second)
    }

    func apply(to task: ScheduledTask, asOf date: Date = Date()) {
        task.isManualOnly = isManualOnly
        task.hasDate = !useCron && hasDate
        task.hasTime = !useCron && hasTime
        task.scheduledDate = !useCron && (hasDate || hasTime) ? scheduledDate : nil
        task.repeatType = repeatType
        task.customIntervalValue = customIntervalValue
        task.customIntervalUnit = customIntervalUnit
        task.schedule = useCron ? .cron : .interval
        task.cronExpression = useCron ? cronExpression.trimmingCharacters(in: .whitespaces) : nil
        task.intervalSeconds = nil
        task.timeZoneIdentifier = timeZoneID
        task.scheduleAnchorTimeZoneIdentifier = task.scheduleCalendar.timeZone.identifier
        if task.hasDate && !task.hasTime {
            task.scheduledDate = task.scheduleCalendar.startOfDay(for: scheduledDate)
        }
        // Changing only the clock must not change the weekday of a weekly task.
        let keepDay = originalTimeOnlyAnchor.map {
            task.scheduleCalendar.isDate($0, inSameDayAs: scheduledDate)
        } ?? false
        task.alignTimeOnlySchedule(asOf: date, resetAnchor: !keepDay || repeatType == .never)
        let repeats = useCron || repeatType != .never
        task.jitterSeconds = repeats ? max(0, jitterSeconds) : 0
        task.endRepeatType = repeats ? endRepeatType : .never
        task.endRepeatDate = task.endRepeatType == .onDate ? endRepeatDate : nil
        task.endRepeatCount = task.endRepeatType == .afterCount ? endRepeatCount : nil
        task.runMissedExecution = repeats && runMissedExecution
        task.runOnLaunch = !isManualOnly && runOnLaunch

        // Preserve extra times across repeat-type changes, excluding duplicate
        // slots and the main time. The scheduler decides which types use them.
        if !useCron && hasTime {
            let main = task.scheduleCalendar.dateComponents([.hour, .minute], from: scheduledDate)
            var seen = Set<Int>()
            if let hour = main.hour, let minute = main.minute { seen.insert(hour * 60 + minute) }
            task.additionalTimes = additionalTimes.filter {
                guard let hour = $0.hour, let minute = $0.minute else { return false }
                return seen.insert(hour * 60 + minute).inserted
            }
        } else {
            task.additionalTimes = []
        }
    }

    @MainActor
    func nextRun(after date: Date = Date(), taskID: UUID, executionCount: Int,
                 replacing existing: ScheduledTask? = nil) -> Date? {
        let preview = ScheduledTask()
        preview.id = taskID
        preview.executionCount = executionCount
        apply(to: preview, asOf: date)
        return Self.nextRun(for: preview, replacing: existing, after: date)
    }

    /// A pending occurrence may already have passed its base time and still
    /// be waiting for jitter. Recomputing from "now" would drop that run.
    @MainActor
    static func nextRun(for draft: ScheduledTask, replacing existing: ScheduledTask?, after date: Date) -> Date? {
        guard draft.isEnabled, !draft.isManualOnly else { return nil }
        if draft.endRepeatType == .afterCount, let limit = draft.endRepeatCount,
           draft.executionCount >= limit { return nil }
        if let existing, existing.id == draft.id, existing.isEnabled, !existing.isManualOnly,
           let pending = existing.nextRunAt, pending > date, sameSchedule(existing, draft) {
            return pending
        }
        return TaskScheduler.shared.computeNextRunDate(for: draft, after: date)
    }

    private static func sameSchedule(_ a: ScheduledTask, _ b: ScheduledTask) -> Bool {
        guard a.schedule == b.schedule, a.timeZoneIdentifier == b.timeZoneIdentifier,
              a.jitterSeconds == b.jitterSeconds, a.endRepeatType == b.endRepeatType,
              a.endRepeatDate == b.endRepeatDate, a.endRepeatCount == b.endRepeatCount else { return false }
        if a.schedule == .cron { return a.cronExpression == b.cronExpression }
        // Merely opening an older interval task converts it to the editor's
        // equivalent unanchored custom repeat. Keep its current countdown.
        if let legacy = legacyInterval(a), b.intervalSeconds == nil {
            return !b.hasDate && !b.hasTime && b.scheduledDate == nil
                && b.repeatType == legacy.repeatType && b.customIntervalValue == legacy.customIntervalValue
                && b.customIntervalUnit == legacy.customIntervalUnit
        }
        return a.hasDate == b.hasDate && a.hasTime == b.hasTime
            && a.scheduledDate == b.scheduledDate && a.repeatType == b.repeatType
            && a.intervalSeconds == b.intervalSeconds && a.customIntervalValue == b.customIntervalValue
            && a.customIntervalUnit == b.customIntervalUnit && a.additionalTimes == b.additionalTimes
    }
}
