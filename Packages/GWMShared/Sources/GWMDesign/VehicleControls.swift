import Foundation
import SwiftUI

/// Presentation only. The same labels and symbol weights are used in both processes.
public struct VehicleActionLabel: View {
    private let symbol: String
    private let title: String
    private let active: Bool?
    private let compact: Bool
    private let pending: Bool
    private let controlPalette: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @Environment(\.isEnabled) private var enabled
    @ScaledMetric(relativeTo: .body) private var iconSize = 20.0

    public init(symbol: String, title: String, active: Bool?, compact: Bool = false,
                pending: Bool = false, controlPalette: Bool = false) {
        self.symbol = symbol
        self.title = title
        self.active = active
        self.compact = compact
        self.pending = pending
        self.controlPalette = controlPalette
    }

    public var body: some View {
        let selected = active == true
        return VStack(spacing: compact ? 2 : 6) {
            if controlPalette {
                glyph.vehicleControlIcon(active)
            } else {
                glyph.accessibilityHidden(true)
            }
            Text(title)
                .font(compact ? .system(size: 10, weight: .semibold) : .caption.weight(.semibold))
                .underline(selected && differentiate)
                .lineLimit(compact ? 1 : nil).minimumScaleFactor(compact ? 0.8 : 1)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: compact ? 44 : 54)
        .foregroundStyle(!controlPalette && selected ? (scheme == .dark ? Color(red: 1, green: 0.48, blue: 0.48) :
            Color(red: 0.76, green: 0.15, blue: 0.15)) : Color.primary)
        .opacity(compact || controlPalette || enabled ? 1 : 0.52)
        .overlay(alignment: .topTrailing) {
            if pending {
                Circle().stroke(Color.secondary, lineWidth: 1.5).frame(width: 8, height: 8)
                    .padding(3).accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var glyph: some View {
        if symbol == "sentinel" {
            VehicleGlyph(.sentinel, size: compact ? 16 : iconSize)
        } else {
            Image(systemName: symbol)
                .font(.system(size: compact ? 16 : iconSize, weight: active == true ? .semibold : .medium))
        }
    }
}

public struct VehicleBadge: View {
    private let title: String
    private let symbol: String
    private let active: Bool

    public init(_ title: String, symbol: String, active: Bool) {
        self.title = title
        self.symbol = symbol
        self.active = active
    }

    public var body: some View {
        Label(title, systemImage: symbol)
            .font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
            .foregroundStyle(active ? Color.primary : Color.secondary)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.secondary.opacity(0.11), in: Capsule())
    }
}

/// Scalable line art shared by the controls, settings preview and WidgetKit.
public struct VehicleGlyph: View {
    public enum Kind: Sendable, Equatable { case window, heatedSeat, ventilatedSeat, sentinel }
    private let kind: Kind
    private let size: CGFloat

    public init(_ kind: Kind, size: CGFloat = 20) {
        self.kind = kind
        self.size = size
    }

    public var body: some View {
        Path { path in
            switch kind {
            case .window: Self.window(&path)
            case .heatedSeat:
                Self.seat(&path)
                Self.heatWaves(&path)
            case .ventilatedSeat:
                Self.seat(&path)
                Self.fan(&path)
            case .sentinel: Self.sentinel(&path)
            }
        }
        .applying(CGAffineTransform(scaleX: size / 24, y: size / 24))
        .stroke(style: StrokeStyle(lineWidth: size * 0.078, lineCap: .round, lineJoin: .round))
        .frame(width: size, height: size)
    }

    private static func window(_ path: inout Path) {
        path.move(to: CGPoint(x: 2, y: 12))
        path.addLine(to: CGPoint(x: 10, y: 5))
        path.addQuadCurve(to: CGPoint(x: 13, y: 4), control: CGPoint(x: 11, y: 4))
        path.addLine(to: CGPoint(x: 20, y: 4))
        path.addQuadCurve(to: CGPoint(x: 22, y: 6), control: CGPoint(x: 22, y: 4))
        path.addLine(to: CGPoint(x: 22, y: 18))
        path.addQuadCurve(to: CGPoint(x: 20, y: 20), control: CGPoint(x: 22, y: 20))
        path.addLine(to: CGPoint(x: 4, y: 20))
        path.addQuadCurve(to: CGPoint(x: 2, y: 18), control: CGPoint(x: 2, y: 20))
        path.closeSubpath()
        path.move(to: CGPoint(x: 2, y: 14))
        path.addLine(to: CGPoint(x: 22, y: 14))
    }

    /// The one seat outline both seat glyphs share: head rest, backrest and cushion.
    /// Heating and ventilation differ only in what sits over the cushion.
    private static func seat(_ path: inout Path) {
        path.addRoundedRect(in: CGRect(x: 2, y: 2, width: 4, height: 4), cornerSize: CGSize(width: 1.2, height: 1.2))
        path.move(to: CGPoint(x: 3, y: 9))
        path.addLine(to: CGPoint(x: 5, y: 17))
        path.addQuadCurve(to: CGPoint(x: 10, y: 21), control: CGPoint(x: 6, y: 21))
        path.addLine(to: CGPoint(x: 21, y: 21))
        path.addQuadCurve(to: CGPoint(x: 19, y: 17), control: CGPoint(x: 23, y: 17))
        path.addLine(to: CGPoint(x: 10, y: 17))
        path.addLine(to: CGPoint(x: 7, y: 9))
        path.addQuadCurve(to: CGPoint(x: 3, y: 9), control: CGPoint(x: 5, y: 7))
    }

    private static func heatWaves(_ path: inout Path) {
        for x in [CGFloat(12), 16, 20] {
            path.move(to: CGPoint(x: x, y: 13))
            path.addCurve(to: CGPoint(x: x, y: 4), control1: CGPoint(x: x + 3, y: 10),
                          control2: CGPoint(x: x - 3, y: 8))
        }
    }

    /// Three swept blades around a hub, stroked exactly like the rest of the line art.
    private static func fan(_ path: inout Path) {
        let hub = CGPoint(x: 17, y: 6)
        for step in 0..<3 {
            let angle = Double(step) * 2 * Double.pi / 3
            let root = CGPoint(x: hub.x + 1.4 * CGFloat(cos(angle)),
                               y: hub.y + 1.4 * CGFloat(sin(angle)))
            let tip = CGPoint(x: hub.x + 3.8 * CGFloat(cos(angle)),
                              y: hub.y + 3.8 * CGFloat(sin(angle)))
            let control = CGPoint(x: hub.x + 4.0 * CGFloat(cos(angle - 0.95)),
                                  y: hub.y + 4.0 * CGFloat(sin(angle - 0.95)))
            path.move(to: root)
            path.addQuadCurve(to: tip, control: control)
        }
        path.addEllipse(in: CGRect(x: 16, y: 5, width: 2, height: 2))
    }

    private static func sentinel(_ path: inout Path) {
        path.move(to: CGPoint(x: 12, y: 2))
        path.addLine(to: CGPoint(x: 21, y: 5))
        path.addCurve(to: CGPoint(x: 12, y: 22), control1: CGPoint(x: 21, y: 14), control2: CGPoint(x: 20, y: 18))
        path.addCurve(to: CGPoint(x: 3, y: 5), control1: CGPoint(x: 4, y: 18), control2: CGPoint(x: 3, y: 14))
        path.closeSubpath()
        path.move(to: CGPoint(x: 6, y: 11.5))
        path.addQuadCurve(to: CGPoint(x: 18, y: 11.5), control: CGPoint(x: 12, y: 4.5))
        path.addQuadCurve(to: CGPoint(x: 6, y: 11.5), control: CGPoint(x: 12, y: 18.5))
        path.addEllipse(in: CGRect(x: 11, y: 10.5, width: 2, height: 2))
    }
}
