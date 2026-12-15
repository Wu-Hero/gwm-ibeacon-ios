#if os(iOS)
import SwiftUI

/// Glass surface for app cards. Reduce Transparency falls back to a solid panel.
public struct GlassSurface: ViewModifier {
    private let radius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(radius: CGFloat) {
        self.radius = radius
    }

    @ViewBuilder public func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(Color(uiColor: .secondarySystemGroupedBackground),
                              in: .rect(cornerRadius: radius))
        } else {
            content.glassEffect(.regular, in: .rect(cornerRadius: radius))
        }
    }
}

public extension View {
    func gwmGlass(radius: CGFloat) -> some View {
        modifier(GlassSurface(radius: radius))
    }

    /// High-contrast data panel for content that must stay readable on any background.
    func gwmPanel() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: .rect(cornerRadius: 22))
    }
}
#endif
