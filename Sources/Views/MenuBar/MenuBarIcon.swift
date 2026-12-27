import AppKit

@MainActor
enum MenuBarIcon {
    // Both SVGs have the same silhouette and 20 × 18 pt canvas so changing
    // the fill doesn't move the status item. AppKit supplies the tint.
    static let idle = load("Idle", fallback: "alarm")
    static let running = load("Running", fallback: "alarm.fill")

    private final class BundleLocator {}

    private static let resourceBundle: Bundle? = {
        // The packaged app puts the bundle in Contents/Resources. SwiftPM's
        // generated Bundle.module can trap before the system icon fallback runs.
        let name = "Bear_BearApp"
        for host in [Bundle.main, Bundle(for: BundleLocator.self)] {
            if let url = host.url(forResource: name, withExtension: "bundle"),
               let bundle = Bundle(url: url) {
                return bundle
            }
            // Native SwiftPM places resources beside the .xctest bundle,
            // whereas the Xcode build system embeds them inside it.
            let root = host.bundleURL
            let directory = root.pathExtension == "xctest" ? root.deletingLastPathComponent() : root
            if let bundle = Bundle(url: directory.appendingPathComponent("\(name).bundle")) {
                return bundle
            }
        }
        return nil
    }()

    private static func load(_ name: String, fallback: String) -> NSImage {
        let url = resourceBundle?.url(forResource: name, withExtension: "svg", subdirectory: "MenuBar")
        let image = url.flatMap(NSImage.init(contentsOf:))
            ?? NSImage(systemSymbolName: fallback, accessibilityDescription: nil)
            ?? NSImage()
        image.isTemplate = true
        return image
    }
}
