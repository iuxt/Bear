import AppKit
import Testing
@testable import TaskTickApp

@MainActor
@Test("Menu bar states load matching template artwork")
func menuBarIcons() {
    for icon in [MenuBarIcon.idle, MenuBarIcon.running] {
        #expect(icon.isValid)
        #expect(icon.isTemplate)
        #expect(icon.size == NSSize(width: 20, height: 18))
    }
    #expect(MenuBarIcon.idle.tiffRepresentation != MenuBarIcon.running.tiffRepresentation)
}
