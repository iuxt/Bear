import SwiftUI
import SwiftData
import BearCore

struct LogDetailView: View {
    let log: ExecutionLog

    var body: some View {
        WithLogOutput(log: log, live: true) { output, _ in
            detail(output)
        }
    }

    private func detail(_ output: StoredLogOutput) -> some View {
        // The output pane takes the leftover height instead of sitting in a
        // page-wide ScrollView: a tall window should show more log lines, not
        // a taller blank area under a fixed-height box. The metadata above it
        // keeps its own scroller so it stays reachable in a short window.
        VStack(alignment: .leading, spacing: 0) {
            // Metadata is short and fixed — no scroller, so it can't get
            // greedy and steal height from the output pane below.
            VStack(alignment: .leading, spacing: 20) {
                // Header
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: log.status.iconName)
                        .font(.title2)
                        .scaleEffect(log.status.iconScale)
                        .foregroundStyle(log.status.color)
                        .frame(width: 44, height: 44)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))

                    VStack(alignment: .leading, spacing: 4) {
                        Text(log.task?.name ?? L10n.tr("log.unknown_task"))
                            .font(.title2)
                            .fontWeight(.bold)
                        Text(log.startedAt.formatted(date: .complete, time: .standard))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    StatusBadge(status: log.status)
                }

                Divider()

                // Info card
                ContentCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(L10n.tr("log.detail.title"), systemImage: "info.circle")
                            .font(.headline)

                        VStack(spacing: 8) {
                            infoRow(L10n.tr("log.detail.trigger"),
                                    value: log.triggeredBy.displayName)

                            if let exitCode = log.exitCode {
                                infoRow(L10n.tr("log.detail.exit_code"), value: "\(exitCode)")
                            }

                            if let duration = log.durationMs {
                                infoRow(L10n.tr("log.detail.duration"), value: ExecutionLog.formatDuration(duration))
                            }

                            if let finished = log.finishedAt {
                                infoRow(L10n.tr("log.detail.finished"),
                                        value: finished.formatted(date: .abbreviated, time: .standard))
                            }
                            if let path = log.outputFilePath {
                                LogFileLocationView(path: path)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if log.status == .timeout {
                    TimeoutNoticeView(timeoutSeconds: log.task?.timeoutSeconds)
                }

                if log.status == .failure, SudoTTYFailure.matches(stderr: output.stderr) {
                    SudoNoticeView()
                }

                // Running indicator
                if log.status == .running {
                    ContentCard {
                        HStack {
                            Text(L10n.tr("status.running"))
                                .font(.subheadline)
                                .foregroundStyle(.blue)
                            Spacer()
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
            }
            .padding(20)

            // Combined output (terminal-like). Color reflects run status.
            let combined = [output.stdout, output.stderr]
                .compactMap { $0?.isEmpty == false ? $0 : nil }
                .joined(separator: "\n")
            if !combined.isEmpty {
                let isFailure = log.status == .failure || log.status == .timeout
                // Always use the virtualized view: completed logs can store
                // up to 512KB of stdout and SwiftUI's `Text` still chokes
                // on layout for big strings even when there's no streaming.
                OutputSection(content: combined, isFailure: isFailure)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                    .frame(maxHeight: .infinity)
            }
        }
    }

    private func infoRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.subheadline)
                .fontWeight(.medium)
        }
    }
}

/// Share the same verified streams across both log sheets and the last-output
/// card. Keep the preview visible while loading, but defer copying until ready.
struct WithLogOutput<Content: View>: View {
    let log: ExecutionLog?
    var live = false
    @ViewBuilder let content: (StoredLogOutput, Bool) -> Content
    @ObservedObject private var liveOutput = LiveOutputManager.shared

    private struct Request: Equatable {
        let id: UUID
        let path: String
        let ranges: Data
    }

    @State private var loaded: (request: Request, output: StoredLogOutput)?

    var body: some View {
        if live, let log, log.status == .running, let id = log.task?.id, liveOutput.isTracking(id) {
            content(StoredLogOutput(stdout: liveOutput.stdout(for: id), stderr: liveOutput.stderr(for: id)), false)
        } else if let log, !log.outputFileDeleted, let path = log.outputFilePath, let ranges = log.outputFileRanges {
            let request = Request(id: log.id, path: path, ranges: ranges)
            let preview = StoredLogOutput(log)
            let ready = loaded?.request == request ? loaded?.output : nil
            content(ready ?? preview, ready == nil)
                .task(id: request) {
                    let output = await Task.detached(priority: .userInitiated) {
                        preview.resolved(at: path)
                    }.value
                    if !Task.isCancelled { loaded = (request, output) }
                }
        } else {
            content(log.map(StoredLogOutput.init) ?? StoredLogOutput(stdout: nil, stderr: nil), false)
        }
    }
}

struct OutputSection: View {
    let content: String
    let isFailure: Bool

    var body: some View {
        ContentCard {
            VStack(alignment: .leading, spacing: 10) {
                Label {
                    Text(L10n.tr("log.detail.output"))
                } icon: {
                    Image(systemName: isFailure ? "exclamationmark.triangle" : "text.alignleft")
                        .foregroundStyle(isFailure ? Color.red : .primary)
                }
                .font(.headline)

                // No maxHeight — the pane grows with the window so a taller
                // window shows more lines (issue #42). LogTextView is
                // virtualized, so an unbounded height costs nothing.
                LogTextView(text: content)
                    .frame(minHeight: 120, maxHeight: .infinity)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSurface()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }
}
