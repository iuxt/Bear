import AppKit

@MainActor
enum MenuBarIcon {
    // Both SVGs have the same silhouette and 20 × 18 pt canvas so changing
    // the fill doesn't move the status item. AppKit supplies the tint.
    static let idle = load("Idle", fallback: "alarm")
    static let running = load("Running", fallback: "alarm.fill")

    private static func load(_ name: String, fallback: String) -> NSImage {
        let url = Bundle.module.url(forResource: name, withExtension: "svg", subdirectory: "MenuBar")
        let image = url.flatMap(NSImage.init(contentsOf:))
            ?? NSImage(systemSymbolName: fallback, accessibilityDescription: nil)
            ?? NSImage()
        image.isTemplate = true
        return image
    }
}
