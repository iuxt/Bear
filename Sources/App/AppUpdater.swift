import Combine
import Foundation
import Sparkle

@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate, @MainActor SPUStandardUserDriverDelegate {
    static let shared = AppUpdater()

    private var controller: SPUStandardUpdaterController?
    private var settingsObservation: AnyCancellable?
    private var releaseNotesTask: Task<Void, Never>?
    @Published private(set) var canCheckForUpdates = false
    private var isRelaunching = false

    private override init() {
        super.init()
        // Only packaged apps have an update feed. Leave swift run and tests alone.
        guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }

        let controller = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: self, userDriverDelegate: self
        )
        self.controller = controller
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
        // Sparkle also changes these preferences from its own update dialog.
        settingsObservation = updater.publisher(for: \.automaticallyChecksForUpdates)
            .combineLatest(updater.publisher(for: \.automaticallyDownloadsUpdates),
                           updater.publisher(for: \.updateCheckInterval))
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    var isAvailable: Bool { controller != nil }

    var automaticallyChecks: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }

    var automaticallyDownloads: Bool {
        get { controller?.updater.automaticallyDownloadsUpdates ?? false }
        set { controller?.updater.automaticallyDownloadsUpdates = newValue }
    }

    var checkInterval: TimeInterval {
        get { controller?.updater.updateCheckInterval ?? 86400 }
        set { controller?.updater.updateCheckInterval = newValue }
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    // Sparkle calls this for both manual and scheduled update alerts. Only fetch
    // notes for a displayed update, leaving any appcast-supplied notes to Sparkle.
    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        releaseNotesTask?.cancel()
        guard handleShowingUpdate, update.itemDescription == nil, update.releaseNotesURL == nil else { return }
        let release = GitHubReleaseNotes(tag: update.displayVersionString)
        releaseNotesTask = Task { [weak self] in
            let body = await release.fetchBody()
            guard !Task.isCancelled else { return }
            let notes = SparkleReleaseNotes(markdown: release.markdown(body: body), url: release.apiURL)
            self?.controller?.userDriver.showUpdateReleaseNotes(with: notes)
        }
    }

    func standardUserDriverWillFinishUpdateSession() {
        releaseNotesTask?.cancel()
        releaseNotesTask = nil
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        isRelaunching = true
    }

    func consumeRelaunchRequest() -> Bool {
        defer { isRelaunching = false }
        return isRelaunching
    }
}

// SPUDownloadData exposes read-only properties without a public data initializer.
// Use Sparkle's Markdown text view for wrapping, scrolling and link handling.
private final class SparkleReleaseNotes: SPUDownloadData, @unchecked Sendable {
    private let content: Data
    private let source: URL

    init(markdown: String, url: URL) {
        content = Data(markdown.utf8)
        source = url
        super.init()
    }

    required init?(coder: NSCoder) { nil }

    override var data: Data { content }
    override var url: URL { source }
    override var mimeType: String? { "text/markdown" }
    override var textEncodingName: String? { "utf-8" }
}
