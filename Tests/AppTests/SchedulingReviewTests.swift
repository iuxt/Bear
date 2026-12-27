import Foundation
import SwiftData
import Testing
import BearCore
@testable import BearApp

@Suite("Schedule editing and dispatch regressions")
@MainActor
struct SchedulingReviewTests {
    private func utc(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    @Test("Only equivalent crontab commands can be imported and commented")
    func crontabCommands() throws {
        let input = #"""
        # Keep unsupported commands in the original crontab
        0 9 * * * /bin/cat%hello
        @daily date '+\%Y-\%m-\%d'
        0 9 * * * @AppleNotOnBattery echo daily
        @hourly echo 'unescaped %'
        @daily echo \\%stdin
        SHELL=/bin/zsh
        @daily echo ok
        """#
        let report = CrontabImporter.parseSnapshotReport(input)
        #expect(report.skippedLines == [2, 4, 5, 6])
        #expect(report.entries.map(\.lineIndex) == [2, 7])
        let container = try ModelContainer(for: ScheduledTask.self, ExecutionLog.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let unsupported = CrontabImporter.CrontabEntry(
            cronExpression: "@reboot", command: "/bin/cat%hello", originalLine: "@reboot /bin/cat%hello"
        )
        var ids: [UUID] = []
        let imported = try CrontabImporter.importEntries(report.entries + [unsupported], into: context) { ids = $0 }
        let tasks = try context.fetch(FetchDescriptor<ScheduledTask>())
        #expect(imported == 2)
        #expect(Set(ids) == Set(tasks.map(\.id)))
        #expect(tasks.contains { $0.shell == "/bin/sh" && $0.scriptBody == "date '+%Y-%m-%d'" })
        #expect(tasks.contains { $0.shell == "/bin/zsh" && $0.scriptBody == "echo ok" })
        var written = ""
        #expect(CrontabImporter.commentOutEntriesBlocking(report.entries, read: { input }, install: {
            written = $0
            return true
        }))
        let lines = written.components(separatedBy: "\n")
        for (i, line) in input.components(separatedBy: "\n").enumerated() {
            #expect(lines[i] == ([2, 7].contains(i) ? "# [Bear imported] " : "") + line)
        }
    }

    @Test("Renaming a task during jitter keeps the pending run, while cadence edits reschedule",
          arguments: [false, true])
    func pendingJitter(_ cron: Bool) throws {
        let id = UUID(uuidString: "11223344-5566-7788-99AA-BBCCDDEEFF00")!
        let base = utc("2026-09-01T09:00:37Z")
        var config = TaskScheduleConfiguration(scheduledDate: base, useCron: cron,
            cronExpression: "37 0 9 * * *", jitterSeconds: 300, timeZoneID: "UTC")
        let original = ScheduledTask(name: "before")
        original.id = id
        config.apply(to: original)
        let pending = try #require(config.nextRun(after: base.addingTimeInterval(-5), taskID: id, executionCount: 0))
        original.nextRunAt = pending
        let during = base.addingTimeInterval(1)
        #expect(pending > during)
        let draft = ScheduledTask(name: "after")
        draft.id = id
        config.apply(to: draft, asOf: during)
        #expect(TaskScheduleConfiguration.nextRun(for: draft, replacing: original, after: during) == pending)
        #expect(config.nextRun(after: during, taskID: id, executionCount: 0, replacing: original) == pending)
        #expect(config.nextRun(after: pending, taskID: id, executionCount: 0, replacing: original) != pending)
        config.jitterSeconds = 0
        #expect(config.nextRun(after: during, taskID: id, executionCount: 0,
                               replacing: original) == utc("2026-09-02T09:00:37Z"))
    }

    @Test("Renaming a legacy interval keeps its countdown, but changing the interval starts a new one")
    func legacyCountdown() throws {
        let now = utc("2026-09-01T09:00:00Z")
        let original = ScheduledTask(name: "before")
        original.intervalSeconds = 300
        original.nextRunAt = now.addingTimeInterval(7)
        var config = try #require(TaskScheduleConfiguration.legacyInterval(original))
        let draft = ScheduledTask(name: "after")
        draft.id = original.id
        config.apply(to: draft, asOf: now)
        #expect(TaskScheduleConfiguration.nextRun(for: draft, replacing: original, after: now) == original.nextRunAt)
        config.customIntervalValue = 600
        #expect(config.nextRun(after: now, taskID: original.id, executionCount: 0,
                               replacing: original) == now.addingTimeInterval(600))
    }

    @Test("Date-only schedules use the beginning of the day in the task zone")
    func dateOnly() {
        let now = utc("2026-09-01T02:00:00Z")
        for hour in ["01", "13"] {
            let config = TaskScheduleConfiguration(hasTime: false,
                scheduledDate: utc("2026-09-01T\(hour):00:37Z"), timeZoneID: "Asia/Shanghai")
            #expect(config.nextRun(after: now, taskID: UUID(), executionCount: 0) == utc("2026-09-01T16:00:00Z"))
        }
    }

    @Test("One-shot time-only schedules survive a restart and ignore hidden repeat options")
    func timeOnlyOneShot() {
        let now = utc("2026-09-01T10:00:00Z")
        let config = TaskScheduleConfiguration(hasDate: false, scheduledDate: utc("2026-09-01T09:00:37Z"),
            repeatType: .never, endRepeatType: .afterCount, endRepeatCount: 5,
            jitterSeconds: 300, timeZoneID: "UTC", runMissedExecution: true)
        let task = ScheduledTask()
        config.apply(to: task, asOf: now)
        let expected = utc("2026-09-02T09:00:00Z")
        #expect(task.scheduledDate == expected)
        #expect(!task.runMissedExecution && task.jitterSeconds == 0)
        #expect(task.endRepeatType == .never && task.endRepeatCount == nil)
        task.nextRunAt = expected
        task.alignTimeOnlySchedule(asOf: now)
        #expect(task.nextRunAt == expected)
        #expect(TaskScheduler.shared.computeNextRunDate(for: task, after: now) == expected)
        #expect(TaskScheduler.shared.computeNextRunDate(for: task, after: expected) == nil)
    }

    @Test("A time-only one-shot keeps the selected clock after a DST gap and can use a repeated hour",
          arguments: [
              ("America/Los_Angeles", "2026-03-08T19:00:21Z", "2026-03-09T09:30:00Z"),
              ("Australia/Lord_Howe", "2026-10-04T00:00:00Z", "2026-10-04T15:15:00Z"),
              ("America/Los_Angeles", "2026-11-01T09:00:00Z", "2026-11-01T09:30:00Z")
          ])
    func timeOnlyOneShotDST(_ zone: String, _ nowText: String, _ expectedText: String) {
        let now = utc(nowText)
        let expected = utc(expectedText)
        let config = TaskScheduleConfiguration(hasDate: false, scheduledDate: expected,
                                                repeatType: .never, timeZoneID: zone)
        let task = ScheduledTask()
        config.apply(to: task, asOf: now)
        #expect(task.scheduledDate == expected)
        #expect(config.nextRun(after: now, taskID: task.id, executionCount: 0) == expected)
        #expect(TaskScheduler.shared.computeNextRunDate(for: task, after: now) == expected)
    }

    @Test("Saving a service does not overwrite its preference or register login unless requested")
    func autoStart() {
        let service = ScheduledTask()
        service.isBackgroundService = true
        service.serviceAutoStart = true
        var draft = ServiceAutoStartDraft()
        #expect(!draft.displayed(for: service, loginEnabled: false))
        #expect(draft.preference(for: service))
        #expect(!draft.shouldRegisterLogin(for: service))
        #expect(draft.displayed(for: service, loginEnabled: true))
        draft.choice = false
        #expect(!draft.preference(for: service))
        #expect(!draft.shouldRegisterLogin(for: service))
        draft.choice = true
        #expect(draft.shouldRegisterLogin(for: service))
    }

    @Test("Cron skips impossible dates without suppressing a restricted weekday, and honors half-hour DST")
    func cronCalendar() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let feb = utc("2026-02-01T00:00:00Z")
        #expect(try CronExpression(parsing: "0 9 31 2 *").nextFireDate(after: feb, calendar: calendar) == nil)
        #expect(try CronExpression(parsing: "0 9 31 2 1").nextFireDate(after: feb, calendar: calendar)
                == utc("2026-02-02T09:00:00Z"))
        calendar.timeZone = try #require(TimeZone(identifier: "Australia/Lord_Howe"))
        #expect(try CronExpression(parsing: "45 1 * * *").nextFireDate(
            after: utc("2026-04-04T14:45:00Z"), calendar: calendar) == utc("2026-04-04T15:15:00Z"))
        #expect(try CronExpression(parsing: "15 2 * * *").nextFireDate(
            after: utc("2026-10-03T14:40:00Z"), calendar: calendar) == utc("2026-10-04T15:15:00Z"))
    }

    @Test("Startup repairs stale anchors and uncached dates, keeping already scheduled rows intact")
    func startup() throws {
        let container = try ModelContainer(for: ScheduledTask.self, ExecutionLog.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let later = Date().addingTimeInterval(86_400)
        let cached = ScheduledTask(scheduledDate: later)
        cached.nextRunAt = later.addingTimeInterval(20)
        let uncached = ScheduledTask(scheduledDate: later)
        let stale = ScheduledTask(scheduledDate: later, isEnabled: false)
        stale.scheduleAnchorTimeZoneIdentifier = TimeZone.current.identifier == "Asia/Tokyo" ? "GMT" : "Asia/Tokyo"
        let explicit = ScheduledTask(scheduledDate: later)
        explicit.timeZoneIdentifier = "Asia/Shanghai"
        explicit.scheduleAnchorTimeZoneIdentifier = "GMT"
        explicit.nextRunAt = later
        let hidden = ScheduledTask(scheduledDate: later)
        hidden.hasDate = false
        hidden.nextRunAt = later
        for task in [cached, uncached, stale, explicit, hidden] { context.insert(task) }
        try context.save()
        let scheduler = TaskScheduler(executor: ScriptExecutor(), isLaunchAtLoginEnabled: { false })
        defer { scheduler.stop() }
        scheduler.configure(modelContext: context)
        scheduler.start()
        #expect(cached.nextRunAt == later.addingTimeInterval(20))
        #expect(uncached.nextRunAt == later)
        #expect(stale.scheduleAnchorTimeZoneIdentifier == TimeZone.current.identifier)
        #expect(explicit.scheduleAnchorTimeZoneIdentifier == explicit.timeZoneIdentifier)
        #expect(Calendar.current.isDateInToday(hidden.scheduledDate!))
        #expect(hidden.nextRunAt != nil)
    }

    @Test("The timer skips missing, due, disabled and launch-only dates before taking the first future row")
    func nextTimerDate() throws {
        let container = try ModelContainer(for: ScheduledTask.self, ExecutionLog.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let scheduler = TaskScheduler(executor: ScriptExecutor(), isLaunchAtLoginEnabled: { false })
        let now = utc("2026-09-01T10:00:00Z")
        context.insert(ScheduledTask())
        for seconds in [120, 0, 10, -1, 60, 20] {
            let task = ScheduledTask(isEnabled: seconds != 10)
            task.nextRunAt = now.addingTimeInterval(Double(seconds))
            task.runOnLaunch = seconds == 20
            context.insert(task)
        }
        try context.save()
        #expect(try scheduler.nextTimerDate(after: now, in: context) == now.addingTimeInterval(60))
        #expect(try scheduler.nextTimerDate(after: now.addingTimeInterval(120), in: context) == nil)
    }

    @Test("A paused batch cannot consume pending tasks and a resumed pass honors edits")
    func dispatchBatches() async throws {
        let container = try ModelContainer(for: ScheduledTask.self, ExecutionLog.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let scheduler = TaskScheduler(executor: ScriptExecutor(), isLaunchAtLoginEnabled: { false })
        defer { scheduler.stop() }
        scheduler.configure(modelContext: context)
        let due = Date().addingTimeInterval(-1)
        let jobs = (0..<32).map { _ in
            let task = ScheduledTask(endRepeatType: .afterCount, endRepeatCount: 1)
            task.executionCount = 1
            task.nextRunAt = due
            context.insert(task)
            return task
        }
        try context.save()
        scheduler.start()
        scheduler.pauseForRestore()
        let pending = jobs.filter(\.isEnabled)
        try #require(!pending.isEmpty && pending.count < jobs.count)
        try await Task.sleep(for: .milliseconds(30))
        #expect(pending.allSatisfy { $0.isEnabled })
        let future = Date().addingTimeInterval(3600)
        pending[0].nextRunAt = future
        try context.save()
        scheduler.resumeAfterRestore()
        scheduler.rebuildSchedule()
        let deadline = Date().addingTimeInterval(4)
        while jobs.filter(\.isEnabled).count > 1 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(pending[0].isEnabled && pending[0].nextRunAt == future)
        #expect(jobs.filter(\.isEnabled).count == 1)
        #expect(scheduler.runningTaskIDs.isEmpty)
    }
}
