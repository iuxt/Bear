import Testing
import Foundation
@testable import BearApp
@testable import BearCore

// Issue #41: per-task time zone. Wall-clock times of a schedule are interpreted
// in the task's `timeZoneIdentifier` when set, instead of the system time zone.
@Suite("Per-task time zone scheduling")
struct TimeZoneSchedulingTests {

    private func calendar(_ identifier: String) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: identifier)!
        return cal
    }

    private func date(_ cal: Calendar, _ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int) -> Date {
        cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: 0))!
    }

    @Test("Cron searches midnight again after a day that started at 01:00")
    func cronAfterMidnightGap() throws {
        let santiago = calendar("America/Santiago")
        let cron = try CronExpression(parsing: "30 0 * * *")
        let beforeGap = date(santiago, 2024, 9, 7, 12, 0)
        #expect(cron.nextFireDate(after: beforeGap, calendar: santiago) == date(santiago, 2024, 9, 9, 0, 30))
    }

    @Test("Time-only preview and save ignore the hidden date in the task's zone")
    @MainActor
    func timeOnlyEditor() {
        let zone = calendar("Pacific/Kiritimati")
        let now = date(zone, 2027, 1, 1, 1, 0)
        let expected = date(zone, 2027, 1, 1, 9, 0)
        let hidden = date(zone, 2027, 2, 10, 9, 0).addingTimeInterval(37)
        var config = TaskScheduleConfiguration(hasDate: false, scheduledDate: hidden, timeZoneID: zone.timeZone.identifier)
        let task = ScheduledTask()
        config.apply(to: task, asOf: now)
        #expect(task.scheduledDate == expected)
        #expect(config.nextRun(after: now, taskID: task.id, executionCount: 0) == expected)
        #expect(TaskScheduler.shared.computeNextRunDate(for: task, after: now) == expected)
        #expect(TaskScheduler.shared.computeNextRunDate(for: task, after: expected) == date(zone, 2027, 1, 2, 9, 0))
        config.additionalTimes = [DateComponents(hour: 7, minute: 30)]
        #expect(config.nextRun(after: now, taskID: task.id, executionCount: 0) == date(zone, 2027, 1, 1, 7, 30))
        config.hasDate = true
        #expect(config.nextRun(after: now, taskID: task.id, executionCount: 0) == date(zone, 2027, 2, 10, 9, 0))
    }

    @Test("Repair a cached hidden future date once and preserve the weekly phase on edits")
    @MainActor
    func timeOnlyRepair() {
        let zone = calendar("UTC")
        let now = date(zone, 2027, 1, 1, 8, 0)
        let anchor = date(zone, 2027, 1, 1, 9, 0)
        let task = ScheduledTask(scheduledDate: date(zone, 2027, 2, 10, 9, 0), repeatType: .weekly)
        task.timeZoneIdentifier = "UTC"
        task.hasDate = false
        task.nextRunAt = task.scheduledDate
        task.alignTimeOnlySchedule(asOf: now)
        #expect(task.scheduledDate == anchor)
        #expect(task.nextRunAt == nil)

        var edit = TaskScheduleConfiguration(hasDate: false, scheduledDate: anchor, originalTimeOnlyAnchor: anchor,
                                             repeatType: .weekly, timeZoneID: "UTC")
        let later = date(zone, 2027, 1, 3, 10, 0)
        edit.apply(to: task, asOf: later)
        #expect(task.scheduledDate == anchor)
        #expect(TaskScheduler.shared.computeNextRunDate(for: task, after: later) == date(zone, 2027, 1, 8, 9, 0))
        edit.scheduledDate = date(zone, 2027, 1, 1, 10, 30)
        #expect(edit.nextRun(after: later, taskID: task.id, executionCount: 0) == date(zone, 2027, 1, 8, 10, 30))
    }

    @Test("The entire final day is included across short and long DST days", arguments: [(3, 8), (11, 1)])
    @MainActor
    func inclusiveEndDate(_ month: Int, _ day: Int) {
        let zone = calendar("America/New_York")
        let now = date(zone, 2026, month, day, 12, 0)
        let last = date(zone, 2026, month, day, 23, 59)
        var config = TaskScheduleConfiguration(
            scheduledDate: date(zone, 2026, 1, 1, 23, 59), endRepeatType: .onDate,
            endRepeatDate: date(zone, 2026, month, day, 9, 0), timeZoneID: zone.timeZone.identifier
        )
        let id = UUID()
        #expect(config.nextRun(after: now, taskID: id, executionCount: 0) == last)
        config.scheduledDate = date(zone, 2026, 1, 1, 8, 0)
        config.additionalTimes = [DateComponents(hour: 23, minute: 59)]
        #expect(config.nextRun(after: now, taskID: id, executionCount: 0) == last)
        config.useCron = true
        config.cronExpression = "59 23 * * *"
        #expect(config.nextRun(after: now, taskID: id, executionCount: 0) == last)
        config.cronExpression = "0 0 * * *"
        #expect(config.nextRun(after: last, taskID: id, executionCount: 0) == nil)
    }

    @Test("scheduleTimeZone roundtrips and defaults to nil (follow system)")
    @MainActor
    func timeZoneRoundtrip() {
        let task = ScheduledTask(name: "tz", scriptBody: "echo hi")
        #expect(task.timeZoneIdentifier == nil)
        #expect(task.scheduleTimeZone == nil)
        #expect(task.scheduleCalendar.timeZone == TimeZone.current)

        task.scheduleTimeZone = TimeZone(identifier: "Asia/Tokyo")
        #expect(task.timeZoneIdentifier == "Asia/Tokyo")
        #expect(task.scheduleTimeZone?.identifier == "Asia/Tokyo")
        #expect(task.scheduleCalendar.timeZone.identifier == "Asia/Tokyo")
    }

    @Test("Unknown identifier degrades to system time zone, not a crash or freeze")
    @MainActor
    func invalidIdentifierDegrades() {
        let task = ScheduledTask(name: "tz-bad", scriptBody: "echo hi", repeatType: .daily)
        task.timeZoneIdentifier = "Not/AZone"
        #expect(task.scheduleTimeZone == nil)
        #expect(task.scheduleCalendar.timeZone == TimeZone.current)

        // Scheduling still works (falls back to system-tz interpretation).
        let next = TaskScheduler.shared.computeNextRunDate(for: task, after: Date())
        #expect(next != nil)
    }

    @Test("Daily task keeps its wall-clock hour in the task's zone")
    @MainActor
    func dailyTaskFiresAtTaskZoneWallClock() {
        let tokyo = calendar("Asia/Tokyo")
        // Anchored: daily at 09:00 Tokyo, starting 2026-01-05.
        let scheduled = date(tokyo, 2026, 1, 5, 9, 0)
        let task = ScheduledTask(
            name: "tz-daily",
            scriptBody: "echo hi",
            scheduledDate: scheduled,
            repeatType: .daily
        )
        task.timeZoneIdentifier = "Asia/Tokyo"

        // "Now" = 2026-01-10 13:30 Tokyo → next fire must be 2026-01-11 09:00 Tokyo.
        let now = date(tokyo, 2026, 1, 10, 13, 30)
        let next = TaskScheduler.shared.computeNextRunDate(for: task, after: now)
        #expect(next == date(tokyo, 2026, 1, 11, 9, 0))
    }

    @Test("DST spring-forward: wall clock stays put in the task's zone")
    @MainActor
    func dstSpringForwardKeepsWallClock() {
        let newYork = calendar("America/New_York")
        // US DST began 2026-03-08 02:00. Daily 09:00 New York across the gap.
        let scheduled = date(newYork, 2026, 3, 7, 9, 0)  // EST (UTC-5)
        let task = ScheduledTask(
            name: "tz-dst",
            scriptBody: "echo hi",
            scheduledDate: scheduled,
            repeatType: .daily
        )
        task.timeZoneIdentifier = "America/New_York"

        let now = date(newYork, 2026, 3, 7, 10, 0)
        let next = TaskScheduler.shared.computeNextRunDate(for: task, after: now)
        #expect(next != nil)
        if let next {
            // Still 09:00 on the NY wall clock (EDT, UTC-4)...
            #expect(newYork.component(.hour, from: next) == 9)
            #expect(newYork.component(.day, from: next) == 8)
            // ...which is only 23 real hours after the previous fire.
            #expect(next.timeIntervalSince(scheduled) == 23 * 3600)
        }
    }

    @Test("DST gap day fires at the adjusted time, then recovers the wall clock")
    @MainActor
    func dstGapDayAdjustsThenRecovers() {
        let newYork = calendar("America/New_York")
        // Daily 02:30 New York. 2026-03-08 has no 02:30 (spring-forward gap).
        let scheduled = date(newYork, 2026, 3, 6, 2, 30)
        let task = ScheduledTask(
            name: "tz-dst-gap",
            scriptBody: "echo hi",
            scheduledDate: scheduled,
            repeatType: .daily
        )
        task.timeZoneIdentifier = "America/New_York"

        // Gap day itself: 02:30 doesn't exist → adjusted forward to 03:30 EDT.
        let beforeGap = date(newYork, 2026, 3, 7, 3, 0)
        let onGapDay = TaskScheduler.shared.computeNextRunDate(for: task, after: beforeGap)
        #expect(onGapDay != nil)
        if let onGapDay {
            #expect(newYork.component(.day, from: onGapDay) == 8)
            #expect(newYork.component(.hour, from: onGapDay) == 3)
            #expect(newYork.component(.minute, from: onGapDay) == 30)
        }

        // The day after must return to 02:30 — no permanent drift.
        let afterGap = date(newYork, 2026, 3, 8, 4, 0)
        let recovered = TaskScheduler.shared.computeNextRunDate(for: task, after: afterGap)
        #expect(recovered != nil)
        if let recovered {
            #expect(newYork.component(.day, from: recovered) == 9)
            #expect(newYork.component(.hour, from: recovered) == 2)
            #expect(newYork.component(.minute, from: recovered) == 30)
        }
    }

    @Test("Weekday skip across a DST gap keeps the wall clock")
    @MainActor
    func weekdaySkipAcrossGapKeepsWallClock() {
        let newYork = calendar("America/New_York")
        // Weekdays-only 02:30 NY; gap Sunday 2026-03-08 sits inside the skip.
        let scheduled = date(newYork, 2026, 3, 6, 2, 30)  // Friday
        let task = ScheduledTask(
            name: "tz-dst-weekday",
            scriptBody: "echo hi",
            scheduledDate: scheduled,
            repeatType: .weekdays
        )
        task.timeZoneIdentifier = "America/New_York"

        // After Saturday: next weekday fire is Monday 03-09 at 02:30, not 03:30.
        let now = date(newYork, 2026, 3, 7, 10, 0)
        let next = TaskScheduler.shared.computeNextRunDate(for: task, after: now)
        #expect(next != nil)
        if let next {
            #expect(newYork.component(.day, from: next) == 9)
            #expect(newYork.component(.hour, from: next) == 2)
            #expect(newYork.component(.minute, from: next) == 30)
        }
    }

    @Test("DST fall-back day fires once at the configured wall clock")
    @MainActor
    func dstFallBackFiresOnceAtWallClock() {
        let newYork = calendar("America/New_York")
        // Daily 01:30 NY. 2026-11-01 repeats 01:00–02:00 (fall-back).
        let scheduled = date(newYork, 2026, 10, 30, 1, 30)
        let task = ScheduledTask(
            name: "tz-dst-fallback",
            scriptBody: "echo hi",
            scheduledDate: scheduled,
            repeatType: .daily
        )
        task.timeZoneIdentifier = "America/New_York"

        let now = date(newYork, 2026, 10, 31, 2, 0)
        let next = TaskScheduler.shared.computeNextRunDate(for: task, after: now)
        #expect(next != nil)
        if let next {
            #expect(newYork.component(.day, from: next) == 1)
            #expect(newYork.component(.hour, from: next) == 1)
            #expect(newYork.component(.minute, from: next) == 30)
            // And the following day steps cleanly past the repeated hour.
            let after = TaskScheduler.shared.computeNextRunDate(for: task, after: next)
            #expect(after != nil)
            if let after {
                #expect(newYork.component(.day, from: after) == 2)
                #expect(newYork.component(.hour, from: after) == 1)
                #expect(newYork.component(.minute, from: after) == 30)
            }
        }
    }

    @Test("Additional times are evaluated in the task's zone")
    @MainActor
    func additionalTimesUseTaskZone() {
        let tokyo = calendar("Asia/Tokyo")
        let scheduled = date(tokyo, 2026, 1, 5, 9, 0)
        let task = ScheduledTask(
            name: "tz-extras",
            scriptBody: "echo hi",
            scheduledDate: scheduled,
            repeatType: .daily
        )
        task.timeZoneIdentifier = "Asia/Tokyo"
        task.additionalTimes = [DateComponents(hour: 18, minute: 30)]

        // Now = 2026-01-10 10:00 Tokyo → today's 18:30 Tokyo slot is next.
        let now = date(tokyo, 2026, 1, 10, 10, 0)
        let next = TaskScheduler.shared.computeNextRunDate(for: task, after: now)
        #expect(next == date(tokyo, 2026, 1, 10, 18, 30))
    }

    @Test("Cron expressions honor the task's zone")
    @MainActor
    func cronUsesTaskZone() throws {
        let tokyo = calendar("Asia/Tokyo")
        let cron = try CronExpression(parsing: "0 9 * * *")
        let now = date(tokyo, 2026, 1, 10, 13, 30)
        let next = cron.nextFireDate(after: now, calendar: tokyo)
        #expect(next == date(tokyo, 2026, 1, 11, 9, 0))
    }

    @Test("Nil time zone preserves existing system-zone behavior")
    @MainActor
    func nilTimeZoneMatchesSystemBehavior() {
        let system = Calendar.current
        var comps = system.dateComponents([.year, .month, .day], from: Date())
        comps.hour = 9
        comps.minute = 0
        comps.second = 0
        let scheduled = system.date(from: comps)!

        let task = ScheduledTask(
            name: "tz-nil",
            scriptBody: "echo hi",
            scheduledDate: scheduled,
            repeatType: .daily
        )
        // timeZoneIdentifier left nil.
        let next = TaskScheduler.shared.computeNextRunDate(for: task, after: Date())
        #expect(next != nil)
        if let next {
            #expect(system.component(.hour, from: next) == 9)
            #expect(system.component(.minute, from: next) == 0)
        }
    }
}
