import SwiftUI

/// Keep persistent content on the system's grouped surface, below floating controls.
struct ContentCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        GroupBox {
            content()
                .padding(8)
        }
    }
}

extension View {
    /// Script previews, file paths and logs share a readable inset surface.
    func textSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return background(Color(nsColor: .textBackgroundColor), in: shape)
            .overlay(shape.strokeBorder(.separator, lineWidth: 0.5).allowsHitTesting(false))
    }

    /// Only for standalone overlays. System toolbars, menus and sheets supply their own material.
    @ViewBuilder
    func floatingSurface(in shape: some InsettableShape) -> some View {
        if #available(macOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(.separator, lineWidth: 0.5).allowsHitTesting(false))
        }
    }
}
