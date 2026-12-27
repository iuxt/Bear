import SwiftUI
import SwiftData
import BearCore

struct SettingsView: View {
    // General
    @ObservedObject private var updates = AppUpdater.shared
    @ObservedObject private var launchAtLogin = LaunchAtLogin.shared
    @AppStorage("defaultShell") private var defaultShell = "/bin/zsh"
    @AppStorage("defaultTimeout") private var defaultTimeout = 300
    @AppStorage("appearanceMode") private var appearanceMode = "system"
    @AppStorage("showMenuBarIcon") private var showMenuBarIcon = true

    // Notifications
    @AppStorage("notificationsEnabled") private var notificationsEnabled = true

    // Logs
    @AppStorage("logRetentionDays") private var logRetentionDays = 30
    @AppStorage("logs.streamManualToFile") private var streamManualToFile = true

    @ObservedObject private var languageManager = LanguageManager.shared

    @ObservedObject private var transfer = RecordTransfer.shared

    // Log cleanup
    @State private var showCleanupConfirm = false
    @State private var showCleanupResult = false
    @State private var cleanupDeletedCount = 0
    @State private var isCleaningLogs = false

    /// The tab bar, as data. Both the `tabItem` labels and the window width
    /// below read from here — a width computed from a second, hand-copied list
    /// of titles would drift the first time a tab is added or renamed.
    enum Tab: String, CaseIterable {
        case general = "settings.general"
        case notifications = "settings.notifications"
        case transfer = "settings.transfer"
        case logs = "settings.logs"
        case about = "settings.about"

        var title: String { L10n.tr(rawValue) }

        var symbol: String {
            switch self {
            case .general: return "gear"
            case .notifications: return "bell"
            case .transfer: return "arrow.up.arrow.down"
            case .logs: return "doc.text"
            case .about: return "info.circle"
            }
        }
    }

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label(Tab.general.title, systemImage: Tab.general.symbol) }

            notificationsTab
                .tabItem { Label(Tab.notifications.title, systemImage: Tab.notifications.symbol) }

            transferTab
                .tabItem { Label(Tab.transfer.title, systemImage: Tab.transfer.symbol) }

            logsTab
                .tabItem { Label(Tab.logs.title, systemImage: Tab.logs.symbol) }

            aboutTab
                .tabItem { Label(Tab.about.title, systemImage: Tab.about.symbol) }
        }
        .frame(width: Self.windowWidth())
        .fixedSize(horizontal: false, vertical: true)
        .onExitCommand {
            NSApp.keyWindow?.close()
        }
        .onAppear { launchAtLogin.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            launchAtLogin.refresh()
        }
    }

    /// How wide the window has to be for the whole tab bar to stay visible.
    ///
    /// This used to be a hardcoded 680, measured in English (issue #39 item 1).
    /// But the requirement is a pure function of the current language: Chinese
    /// fits all tabs in 680pt with room to spare, while longer translations
    /// can silently push tabs into the macOS "»" overflow menu.
    /// Any fixed number is only ever right for the language it was measured in,
    /// so measure the strings actually about to be drawn.
    ///
    /// Calibrated against the live tab bar via the accessibility API: items are
    /// laid out flush against each other at the 11pt small system font plus a
    /// constant ~12pt of horizontal padding, and macOS collapses the bar once
    /// they need more than the window minus ~8pt at each end. The 16pt used
    /// here is that measured inset with margin to spare.
    static func windowWidth(screenWidth: CGFloat? = nil) -> CGFloat {
        windowWidth(titles: Tab.allCases.map(\.title), screenWidth: screenWidth)
    }

    /// Split out so tests can feed it every language's titles straight from the
    /// `.strings` files instead of re-deriving the formula.
    static func windowWidth(titles: [String], screenWidth: CGFloat? = nil) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let bar = titles.reduce(CGFloat.zero) { total, title in
            total + ceil((title as NSString).size(withAttributes: [.font: font]).width) + itemPadding
        }
        // Never shrink below the familiar 680 — languages that fit should keep
        // the proportions users already know. Never exceed the display either:
        // a pathological translation must not open a window wider than the
        // screen, "»" is the lesser evil at that point.
        let available = (screenWidth ?? NSScreen.main?.visibleFrame.width ?? 1440) - 80
        return min(max(680, ceil(bar) + 2 * barInset), max(680, available))
    }

    /// Measured against the live tab bar (see `windowWidth`), not guessed.
    static let itemPadding: CGFloat = 12
    static let barInset: CGFloat = 16

    // MARK: - General

    private var generalTab: some View {
        Form {
            Section(L10n.tr("settings.general")) {
                Picker(L10n.tr("settings.appearance"), selection: $appearanceMode) {
                    Text(L10n.tr("settings.appearance.system")).tag("system")
                    Text(L10n.tr("settings.appearance.light")).tag("light")
                    Text(L10n.tr("settings.appearance.dark")).tag("dark")
                }
                .onChange(of: appearanceMode) { _, newValue in
                    applyAppearance(newValue)
                }

                Picker(L10n.tr("settings.general.language"), selection: $languageManager.current) {
                    ForEach(AppLanguage.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }

                Toggle(
                    L10n.tr("settings.general.launch_at_login"),
                    isOn: Binding(
                        get: { launchAtLogin.isEnabled },
                        set: { launchAtLogin.setEnabled($0) }
                    )
                )

                Toggle(L10n.tr("settings.general.show_menubar_icon"), isOn: $showMenuBarIcon)
            }

            Section(L10n.tr("settings.general.defaults")) {
                Picker(L10n.tr("settings.general.default_shell"), selection: $defaultShell) {
                    ForEach(AvailableShells.load(including: defaultShell), id: \.self) { shell in
                        Text(shell).tag(shell)
                    }
                }

                LabeledContent(L10n.tr("settings.general.default_timeout")) {
                    HStack(spacing: 6) {
                        TextField("", value: $defaultTimeout, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 70)
                            .multilineTextAlignment(.trailing)
                        Text(L10n.tr("settings.general.seconds"))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Notifications

    private var notificationsTab: some View {
        Form {
            Section {
                Toggle(L10n.tr("settings.notifications.enable"), isOn: $notificationsEnabled)
            } header: {
                Text(L10n.tr("settings.notifications"))
            } footer: {
                Text(L10n.tr("settings.notifications.hint"))
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Import & Export

    private var transferTab: some View {
        Form {
            Section {
                LabeledContent {
                    Button(L10n.tr("transfer.export"), action: transfer.exportRecords)
                        .pointerCursor()
                } label: {
                    Label(L10n.tr("transfer.export_hint"), systemImage: "square.and.arrow.up")
                        .fixedSize(horizontal: false, vertical: true)
                }
                LabeledContent {
                    Button(L10n.tr("transfer.import"), action: transfer.importRecords)
                        .pointerCursor()
                } label: {
                    Label(L10n.tr("transfer.import_hint"), systemImage: "square.and.arrow.down")
                        .fixedSize(horizontal: false, vertical: true)
                }
            } footer: {
                Text(L10n.tr("transfer.privacy"))
            }
        }
        .formStyle(.grouped)
        .disabled(transfer.isBusy)
        .overlay {
            if transfer.isBusy {
                ProgressView()
                    .controlSize(.large)
                    .padding(24)
                    .floatingSurface(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        }
    }

    // MARK: - Logs

    private var logsTab: some View {
        Form {
            Section {
                LabeledContent(L10n.tr("settings.logs.retention")) {
                    HStack(spacing: 6) {
                        TextField("", value: Binding(
                            get: { max(0, logRetentionDays) },
                            set: { if $0 >= 0 { logRetentionDays = $0 } }
                        ), format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 60)
                            .multilineTextAlignment(.trailing)
                        Text(L10n.tr("settings.logs.retention.days"))
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    Button(L10n.tr("settings.logs.cleanup"), role: .destructive) {
                        showCleanupConfirm = true
                    }
                    .pointerCursor()
                    .disabled(isCleaningLogs || transfer.isRestoring || logRetentionDays <= 0)

                    if isCleaningLogs {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            } header: {
                Text(L10n.tr("settings.logs.section"))
            } footer: {
                Text(L10n.tr("settings.logs.retention.hint"))
            }

            Section {
                Toggle(L10n.tr("settings.logs.stream_to_file"), isOn: $streamManualToFile)

                if streamManualToFile, let dir = LogFileWriter.logsDirectory() {
                    HStack(spacing: 8) {
                        Text(dir.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button(L10n.tr("settings.logs.reveal_directory")) {
                            NSWorkspace.shared.activateFileViewerSelecting([dir])
                        }
                        .pointerCursor()
                    }
                }
            } header: {
                Text(L10n.tr("settings.logs.streaming"))
            } footer: {
                Text(L10n.tr("settings.logs.stream_to_file.hint"))
            }
        }
        .formStyle(.grouped)
        .alert(L10n.tr("settings.logs.cleanup.confirm.title"), isPresented: $showCleanupConfirm) {
            Button(L10n.tr("settings.logs.cleanup.cancel"), role: .cancel) {}
            Button(L10n.tr("settings.logs.cleanup.confirm"), role: .destructive) {
                runLogCleanup()
            }
        } message: {
            Text(L10n.tr("settings.logs.cleanup.confirm.message", logRetentionDays))
        }
        .alert(L10n.tr("settings.logs.cleanup.result.title"), isPresented: $showCleanupResult) {
            Button("OK") {}
        } message: {
            Text(L10n.tr("settings.logs.cleanup.result.message", cleanupDeletedCount))
        }
    }

    private func runLogCleanup() {
        guard !RecordTransfer.shared.isRestoring,
              let cutoff = LogRetentionManager.cutoff(for: logRetentionDays) else { return }
        let container = BearApp._sharedModelContainer

        isCleaningLogs = true
        Task {
            // Manual and automatic retention share file cleanup and preserve
            // the durable counter used by count-limited schedules.
            let deleted = await LogRetentionManager.deleteExpiredLogs(in: container, before: cutoff)

            isCleaningLogs = false
            cleanupDeletedCount = deleted
            showCleanupResult = true
        }
    }

    // MARK: - About

    private var aboutTab: some View {
        Form {
            if updates.isAvailable {
                Section(L10n.tr("settings.updates.section")) {
                    Toggle(L10n.tr("settings.updates.auto_check"), isOn: $updates.automaticallyChecks)
                    Picker(L10n.tr("settings.updates.frequency"), selection: $updates.checkInterval) {
                        Text(L10n.tr("settings.updates.frequency.12h")).tag(TimeInterval(43200))
                        Text(L10n.tr("settings.updates.frequency.24h")).tag(TimeInterval(86400))
                        Text(L10n.tr("settings.updates.frequency.3d")).tag(TimeInterval(259200))
                        Text(L10n.tr("settings.updates.frequency.1w")).tag(TimeInterval(604800))
                    }
                    .disabled(!updates.automaticallyChecks)
                    Toggle(L10n.tr("settings.updates.auto_install"), isOn: $updates.automaticallyDownloads)
                        .disabled(!updates.automaticallyChecks)
                    Button(L10n.tr("settings.updates.check_now"), action: updates.checkForUpdates)
                        .disabled(!updates.canCheckForUpdates)
                }
            }

            Section(L10n.tr("settings.about.section")) {
                LabeledContent(
                    L10n.tr("settings.about.version"),
                    value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? AppVersion.current
                )
                LabeledContent(L10n.tr("settings.about.build"), value: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1")

                Text("A native macOS app for managing scheduled tasks.\nNo crontab, no launchd — just Bear.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)

                Text("一款原生 macOS 定时任务管理应用。\n无需 crontab，无需 launchd，交给 Bear。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)

                Link(L10n.tr("settings.about.github"), destination: URL(string: "https://github.com/iuxt")!)
                    .pointerCursor()

                Text(L10n.tr("settings.about.copyright"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .formStyle(.grouped)
    }

    private func applyAppearance(_ mode: String) {
        switch mode {
        case "light":
            NSApp.appearance = NSAppearance(named: .aqua)
        case "dark":
            NSApp.appearance = NSAppearance(named: .darkAqua)
        default:
            NSApp.appearance = nil // follow system
        }
    }

}
