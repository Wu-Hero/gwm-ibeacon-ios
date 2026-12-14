#if os(iOS)
import SwiftUI

/// One glass surface for the app and the widget extension, so the same card never has
/// two looks.
///
/// `interactive` is the real Liquid Glass material. WidgetKit hands the extension a
/// static snapshot without live blur, so `emulated` rebuilds the look from translucent
/// fills, a specular highlight and a hairline edge. Accessibility > Reduce Transparency
/// always falls back to the solid grouped-panel colour in both modes.
public struct GlassSurface: ViewModifier {
    public enum Mode: Sendable, Equatable {
        case interactive
        case emulated
    }

    private let radius: CGFloat
    private let mode: Mode
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(radius: CGFloat, mode: Mode) {
        self.radius = radius
        self.mode = mode
    }

    @ViewBuilder public func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(Color(uiColor: .secondarySystemGroupedBackground),
                              in: .rect(cornerRadius: radius))
        } else if mode == .interactive {
            content.glassEffect(.regular, in: .rect(cornerRadius: radius))
        } else {
            content.background { emulated }
        }
    }

    private var emulated: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let base = scheme == .dark ? 0.10 : 0.50
        let specular = scheme == .dark ? 0.12 : 0.38
        let edge = scheme == .dark ? 0.18 : 0.70
        return ZStack {
            shape.fill(Color.white.opacity(base))
            shape.fill(LinearGradient(colors: [Color.white.opacity(specular), .clear],
                                      startPoint: .top, endPoint: .center))
            shape.strokeBorder(Color.white.opacity(edge), lineWidth: 1)
        }
    }
}

public extension View {
    /// Real Liquid Glass in the app, emulated glass inside a widget snapshot.
    func gwmGlass(radius: CGFloat, mode: GlassSurface.Mode = .interactive) -> some View {
        modifier(GlassSurface(radius: radius, mode: mode))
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
