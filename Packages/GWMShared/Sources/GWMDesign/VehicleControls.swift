import SwiftUI

/// Presentation only. The same labels and symbol weights are used in both processes.
public struct VehicleActionLabel: View {
    private let symbol: String
    private let title: String
    private let active: Bool
    private let compact: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @Environment(\.isEnabled) private var enabled
    @ScaledMetric(relativeTo: .body) private var iconSize = 20.0

    public init(symbol: String, title: String, active: Bool, compact: Bool = false) {
        self.symbol = symbol
        self.title = title
        self.active = active
        self.compact = compact
    }

    public var body: some View {
        VStack(spacing: compact ? 2 : 6) {
            Image(systemName: symbol)
                .font(.system(size: compact ? 16 : iconSize, weight: active ? .semibold : .medium))
                .accessibilityHidden(true)
            Text(title)
                .font(compact ? .system(size: 10, weight: .semibold) : .caption.weight(.semibold))
                .underline(active && differentiate)
                .lineLimit(compact ? 1 : nil).minimumScaleFactor(compact ? 0.8 : 1)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: compact ? 40 : 54)
        .foregroundStyle(active ? (scheme == .dark ? Color(red: 1, green: 0.48, blue: 0.48) :
            Color(red: 0.76, green: 0.15, blue: 0.15)) : Color.primary)
        .opacity(compact || enabled ? 1 : 0.52)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(active ? .isSelected : [])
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
