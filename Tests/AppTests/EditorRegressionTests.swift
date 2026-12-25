import AppKit
import SwiftUI
import SwiftData
import Testing
import BearCore
@testable import BearApp

@Suite("Task editor regressions")
@MainActor
struct EditorRegressionTests {
    private func memoryContainer() throws -> ModelContainer {
        try ModelContainer(for: ScheduledTask.self, ExecutionLog.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    @Test("User shell changes only replace untouched templates")
    func templateChanges() {
        for script in ["#!/usr/bin/env python3\nprint(1)\n", "#!/bin/bash -eu\necho ok\n",
                       "#!/bin/bash\necho test\n", "echo ok"] {
            #expect(TaskEditorView.switchShell(script, from: "/bin/bash", to: "/bin/zsh") == script)
        }
        #expect(TaskEditorView.switchShell("#!/bin/bash\n", from: "/bin/bash", to: "/bin/zsh") == "#!/bin/zsh\n")
    }

    @Test("New tasks read preferences and services retain unlimited timeout")
    func preferences() throws {
        let key = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: key))
        defer { preferences.removePersistentDomain(forName: key) }
        let initial = TaskEditorView.defaults(preferences, service: false)
        #expect(initial.shell == "/bin/zsh" && initial.timeout == 300)
        preferences.set("/bin/bash", forKey: "defaultShell")
        preferences.set(20, forKey: "defaultTimeout")
        let standard = TaskEditorView.defaults(preferences, service: false)
        #expect(standard.shell == "/bin/bash" && standard.timeout == 20)
        let service = TaskEditorView.defaults(preferences, service: true)
        #expect(service.shell == "/bin/bash" && service.timeout == -1)
        preferences.set(0, forKey: "defaultTimeout")
        #expect(TaskEditorView.defaults(preferences, service: false).timeout == 0)
    }

    @Test("A name-only edit preserves an old 300-second interval and the exact inline script",
          arguments: ["#!/usr/bin/env python3\nprint('hello')\n", "#!/bin/bash -eu\necho ok\n"])
    func rename(_ script: String) throws {
        let container = try memoryContainer()
        let context = container.mainContext
        let item = ScheduledTask(name: "old", scriptBody: script, shell: "/bin/bash")
        item.intervalSeconds = 300
        item.scheduledDate = nil
        context.insert(item)
        try context.save()
        let configuration = try #require(TaskScheduleConfiguration.legacyInterval(item))
        let draft = ScheduledTask(name: "renamed", scriptBody: item.scriptBody, shell: item.shell)
        draft.id = item.id
        configuration.apply(to: draft)
        let updated = try TaskEditorCommit.save(draft, existing: item, in: context)
        #expect(updated === item)
        #expect(updated.scriptBody.utf8.elementsEqual(script.utf8))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(TaskScheduler().computeNextRunDate(for: updated, after: now) == now.addingTimeInterval(300))
    }

    @Test("Failed edits cannot leak into a later save or roll back unrelated pending work")
    func failedCommit() throws {
        let container = try memoryContainer()
        let context = container.mainContext
        let original = ScheduledTask(name: "existing", scriptBody: "original", repeatType: .weekly)
        original.executionCount = 6
        original.nextRunAt = Date(timeIntervalSince1970: 2_000_000_000)
        let other = ScheduledTask(name: "unrelated")
        context.insert(original)
        context.insert(other)
        try context.save()
        other.name = "keep pending"
        let draft = ScheduledTask(name: "edited", scriptBody: "changed", repeatType: .monthly)
        draft.id = original.id
        draft.serviceLogPath = "/tmp/new.log"
        draft.isEnabled = !original.isEnabled
        draft.timeoutSeconds = original.timeoutSeconds
        #expect(throws: CocoaError.self) {
            try TaskEditorCommit.save(draft, existing: original, in: context) { _ in
                #expect(original.name == "edited")
                #expect(original.isEnabled == draft.isEnabled)
                original.timeoutSeconds += 1
                throw CocoaError(.fileWriteUnknown)
            }
        }
        try context.save()
        let tasks = try ModelContext(container).fetch(FetchDescriptor<ScheduledTask>())
        #expect(tasks.contains { $0.name == "keep pending" })
        let stored = try #require(tasks.first { $0.name == "existing" })
        #expect(stored.scriptBody == "original" && stored.repeatType == .weekly)
        #expect(stored.executionCount == 6 && stored.serviceLogPath == nil)
        #expect(stored.isEnabled != draft.isEnabled)
        #expect(stored.timeoutSeconds == draft.timeoutSeconds + 1)
        #expect(stored.nextRunAt == Date(timeIntervalSince1970: 2_000_000_000))
        #expect(draft.name == "edited")
    }

    @Test("Deleting a task during editing rejects stale saves but allows a new copy")
    func deletedTask() throws {
        let container = try memoryContainer()
        let context = container.mainContext
        let original = ScheduledTask(name: "old")
        context.insert(original)
        try context.save()
        let draft = ScheduledTask(name: "keep draft")
        draft.id = original.id
        context.delete(original)
        try context.save()
        #expect(throws: TaskEditorCommit.Failure.deleted) {
            try TaskEditorCommit.save(draft, existing: original, in: context)
        }
        #expect(try context.fetchCount(FetchDescriptor<ScheduledTask>()) == 0)
        draft.id = UUID()
        _ = try TaskEditorCommit.save(draft, existing: nil, in: context)
        #expect(try context.fetchCount(FetchDescriptor<ScheduledTask>()) == 1)
    }

    @Test("An editor language refresh preserves the current draft")
    func languageRefresh() async throws {
        let container = try memoryContainer()
        let item = ScheduledTask(name: UUID().uuidString, scriptBody: "#!/usr/bin/env python3\nprint(1)\n",
                                 shell: "/bin/bash")
        container.mainContext.insert(item)
        try container.mainContext.save()
        EditorState.shared.openEdit(item)
        defer { EditorState.shared.close() }
        let host = NSHostingView(rootView: TaskEditorView().modelContainer(container))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func findField(_ view: NSView, name: String) -> NSTextField? {
            if let field = view as? NSTextField, field.stringValue == name { return field }
            for child in view.subviews {
                if let found = findField(child, name: name) { return found }
            }
            return nil
        }
        func render() async throws {
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        try await render()
        let original = item.name
        let field = try #require(findField(host, name: original))
        let draft = "unsaved-" + original
        field.stringValue = draft
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        try await render()
        LanguageManager.shared.revision += 1
        try await render()
        #expect(findField(host, name: draft) != nil)
        #expect(item.name == original)
    }
}
