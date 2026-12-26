import Combine
import Foundation
import Sparkle

@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = AppUpdater()

    private var controller: SPUStandardUpdaterController?
    private var settingsObservation: AnyCancellable?
    @Published private(set) var canCheckForUpdates = false
    private var isRelaunching = false

    private override init() {
        super.init()
        // Only packaged apps have an update feed. Leave swift run and tests alone.
        guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }

        let controller = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil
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

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        isRelaunching = true
    }

    func consumeRelaunchRequest() -> Bool {
        defer { isRelaunching = false }
        return isRelaunching
    }
}
