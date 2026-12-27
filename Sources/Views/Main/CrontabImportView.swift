import SwiftUI
import SwiftData
import BearCore

struct CrontabImportView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    @State private var entries: [CrontabImporter.CrontabEntry] = []
    @State private var skippedLines: [Int] = []
    @State private var selectedEntries: Set<Int> = []
    @State private var readFailed = false
    @State private var writing = false
    @State private var isLoading = true
    @State private var importCompleted = false
    @State private var importedCount = 0
    @State private var showingCommentConfirm = false
    @State private var importedEntries: [CrontabImporter.CrontabEntry] = []
    @State private var importedIDs: [UUID] = []

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.tr("crontab.import.title"))
                        .font(.headline)
                    Text(L10n.tr("crontab.import.description"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !skippedLines.isEmpty {
                        let lines = skippedLines.map(String.init).joined(separator: ", ")
                        Text(L10n.tr("crontab.import.skipped", lines))
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(3)
                            .help(lines)
                    }
                }
                Spacer()
            }
            .padding()

            Divider()

            if isLoading {
                Spacer()
                ProgressView()
                    .padding()
                Spacer()
            } else if entries.isEmpty {
                Spacer()
                ContentUnavailableView(
                    L10n.tr(readFailed ? "error.import_failed.title" : "crontab.import.empty"),
                    systemImage: "tray",
                    description: Text(L10n.tr(readFailed ? "crontab.read_failed" : "crontab.import.empty_description"))
                )
                Spacer()
            } else if importCompleted {
                Spacer()
                VStack(spacing: 16) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 48))
                        .foregroundStyle(.green)
                    Text(L10n.tr("crontab.import.success", importedCount))
                        .font(.headline)
                }
                Spacer()
            } else {
                // Entry list
                List(entries, id: \.lineIndex, selection: $selectedEntries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.command)
                            .font(.system(.body, design: .monospaced))
                            .lineLimit(2)
                        HStack(spacing: 8) {
                            Image(systemName: "clock")
                                .font(.caption2)
                            Text("#\(entry.lineIndex + 1)")
                            Text(entry.cronExpression)
                                .font(.system(.caption, design: .monospaced))
                        }
                        .foregroundStyle(.secondary)
                        if entry.isReboot {
                            Text(L10n.tr("crontab.import.reboot"))
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    .padding(.vertical, 2)
                    .tag(entry.lineIndex)
                }
            }

            Divider()

            // Actions
            HStack {
                if !importCompleted {
                    Button(L10n.tr("editor.cancel")) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .pointerCursor()
                    Spacer()
                    if !entries.isEmpty {
                        Button(L10n.tr("crontab.import.select_all")) {
                            selectedEntries = Set(entries.map(\.lineIndex))
                        }
                        .pointerCursor()

                        Button(L10n.tr("crontab.import.action")) {
                            performImport()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(selectedEntries.isEmpty)
                        .pointerCursor()
                    }
                } else {
                    Spacer()
                    Button(L10n.tr("crontab.import.done")) { dismiss() }
                        .disabled(writing)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .pointerCursor()
                }
            }
            .padding()
        }
        .frame(width: 520, height: 420)
        .onAppear { loadCrontab() }
        .alert(L10n.tr("crontab.comment.title"), isPresented: $showingCommentConfirm) {
            Button(L10n.tr("crontab.comment.yes"), role: .destructive) {
                guard RecordTransfer.shared.canImportCrontab(in: modelContext) else { return }
                let entries = importedEntries
                writing = true
                Task {
                    defer { writing = false }
                    if !(await RecordTransfer.shared.commentImportedCrontab(
                        entries, taskIDs: importedIDs, in: modelContext
                    )) {
                        let alert = NSAlert()
                        alert.messageText = L10n.tr("crontab.comment.failed")
                        alert.alertStyle = .warning
                        alert.runModal()
                    }
                }
            }
            Button(L10n.tr("crontab.comment.no"), role: .cancel) {}
        } message: {
            Text(L10n.tr("crontab.comment.message"))
        }
    }

    private func loadCrontab() {
        isLoading = true
        Task {
            let loaded = try? await CrontabImporter.readCrontab()
            readFailed = loaded == nil
            entries = loaded?.entries ?? []
            skippedLines = loaded?.skippedLines ?? []
            selectedEntries = Set(entries.filter { !$0.isReboot }.map(\.lineIndex))
            isLoading = false
        }
    }

    private func performImport() {
        guard RecordTransfer.shared.canImportCrontab(in: modelContext) else { return }
        let selected = entries.filter { selectedEntries.contains($0.lineIndex) }
        var savedIDs: [UUID] = []
        do {
            importedCount = try CrontabImporter.importEntries(selected, into: modelContext) { ids in
                savedIDs = ids
            }
        } catch {
            presentErrorAlert(titleKey: "error.import_failed.title",
                              messageKey: "error.import_save_failed",
                              error: error)
            return
        }
        guard importedCount > 0, importedCount == selected.count else { return }
        let replaceable = zip(selected, savedIDs).filter { !$0.0.isReboot }
        importedEntries = replaceable.map { $0.0 }
        importedIDs = replaceable.map { $0.1 }
        TaskScheduler.shared.rebuildSchedule()

        withAnimation {
            importCompleted = true
        }

        guard !importedEntries.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            showingCommentConfirm = true
        }
    }
}
