import SwiftUI

/// One red family for every active control on both the app and the widget.
public enum VehicleControlPalette {
    public static func active(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 1, green: 0.48, blue: 0.48) : Color(red: 0.76, green: 0.15, blue: 0.15)
    }
}

/// Control glyphs represent measured or pending state. Active controls are red; an unknown
/// switch stays grey with a question mark instead of borrowing a real state colour.
public struct VehicleSwitchStyle: ViewModifier {
    let measured: Bool?
    @Environment(\.colorScheme) private var scheme

    public static func color(_ measured: Bool?, scheme: ColorScheme) -> Color {
        switch measured {
        case true: VehicleControlPalette.active(scheme)
        case false: scheme == .dark ? Color(white: 0.95) : .black
        case nil: .secondary
        }
    }

    public func body(content: Content) -> some View {
        content
            .foregroundStyle(Self.color(measured, scheme: scheme))
            .fontWeight(measured == true ? .bold : .regular)
            .overlay(alignment: .bottomTrailing) {
                if measured == nil {
                    Image(systemName: "questionmark.circle.fill").font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary).offset(x: 4, y: 3)
                }
            }
            .accessibilityHidden(true)
    }
}

/// An active control label carries the same red as its glyph.
private struct VehicleControlText: ViewModifier {
    let on: Bool?
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.foregroundStyle(on == true ? VehicleControlPalette.active(scheme) : Color.primary)
    }
}

public extension View {
    func vehicleControlIcon(_ measured: Bool?) -> some View {
        modifier(VehicleSwitchStyle(measured: measured))
    }

    func vehicleControlText(_ on: Bool?) -> some View {
        modifier(VehicleControlText(on: on))
    }
}

#if os(iOS)
import GWMCore

/// Colour family of one measured state. `safe`/`attention` grade a safety reading,
/// `active`/`neutral` grade an on/off switch, and `unknown` never borrows a real colour.
public enum VehicleStateTone: Sendable, Equatable {
    case safe
    case attention
    case active
    case neutral
    case unknown

    public func color(_ scheme: ColorScheme) -> Color {
        switch self {
        case .safe:
            scheme == .dark ? Color(red: 0.40, green: 0.90, blue: 0.60)
                : Color(red: 0.03, green: 0.44, blue: 0.23)
        case .attention:
            scheme == .dark ? Color(red: 1.00, green: 0.67, blue: 0.30)
                : Color(red: 0.68, green: 0.32, blue: 0.00)
        case .active:
            scheme == .dark ? Color(red: 0.45, green: 0.90, blue: 0.86)
                : Color(red: 0.02, green: 0.38, blue: 0.36)
        case .neutral, .unknown:
            Color(uiColor: .secondaryLabel)
        }
    }
}

/// Glyph of one flag: our own line art where the app already draws one, otherwise an
/// SF Symbol the project already ships.
public enum VehicleFlagIcon: Sendable, Equatable {
    case symbol(String)
    case glyph(VehicleGlyph.Kind)
}

/// One measured safety flag, ready to render. The label, the glyph and the tone all
/// change with the state, so colour is never the only cue.
public struct VehicleFlagStyle: Sendable, Equatable {
    public let name: String
    public let label: String
    public let state: VehicleFlagState
    public let icon: VehicleFlagIcon
    public let tone: VehicleStateTone

    /// "车锁已闭锁". Screen readers get the whole sentence, not a bare colour.
    public var accessibilityLabel: String { name + label }

    public static func lock(_ locked: Bool?) -> Self {
        let state = VehicleFlagState(safeWhenTrue: locked)
        return Self(
            name: "车锁",
            label: word(state, safe: "已闭锁", attention: "已解锁"),
            state: state,
            icon: .symbol(symbol(state, safe: "lock.fill", attention: "lock.open.fill")),
            tone: toneOf(state, safe: .safe, attention: .attention)
        )
    }

    public static func trunk(_ open: Bool?) -> Self {
        let state = VehicleFlagState(attentionWhenTrue: open)
        return Self(
            name: "后备箱",
            label: word(state, safe: "已关闭", attention: "已开启"),
            state: state,
            icon: .symbol(symbol(state, safe: "car.side.fill", attention: "car.side.rear.open.fill")),
            tone: toneOf(state, safe: .safe, attention: .attention)
        )
    }

    /// One active or attention-needing control from the vehicle page strip. The label
    /// is self-contained because a dynamic chip has no fixed position to explain it.
    public static func active(_ control: VehicleActiveControl) -> Self {
        switch control.kind {
        case .lock:
            return flagged("车锁已解锁", state: .attention, icon: .symbol("lock.open.fill"), tone: .attention)
        case .windows:
            return flagged("车窗未关严", state: .attention, icon: .glyph(.window), tone: .attention)
        case .trunk:
            return flagged("后备箱已开启", state: .attention,
                           icon: .symbol("car.side.rear.open.fill"), tone: .attention)
        case .engine:
            return flagged("远程启动中", state: .safe, icon: .symbol("power"), tone: .active)
        case .sentinel:
            return flagged("哨兵已开启", state: .safe, icon: .glyph(.sentinel), tone: .active)
        case let .climate(feature):
            let look = climateLook(feature)
            return flagged(look.text, state: .safe, icon: .symbol(look.symbol), tone: .active)
        case .steeringHeat:
            return flagged("方向盘加热已开启", state: .safe,
                           icon: .symbol("steeringwheel.and.heat.waves"), tone: .active)
        case let .seat(corner, mode):
            let name = seatRole(corner) + (mode == .heat ? "加热" : "通风")
            let text = control.level.map { "\(name) \($0.rawValue) 档" } ?? name
            return flagged(text, state: .safe,
                           icon: .glyph(mode == .heat ? .heatedSeat : .ventilatedSeat), tone: .active)
        case let .windowVent(corner):
            return flagged(cornerName(corner) + "车窗通风", state: .attention,
                           icon: .glyph(.window), tone: .attention)
        }
    }

    private static func flagged(_ text: String, state: VehicleFlagState,
                                icon: VehicleFlagIcon, tone: VehicleStateTone) -> Self {
        Self(name: "", label: text, state: state, icon: icon, tone: tone)
    }

    private static func climateLook(_ feature: ClimateSwitch) -> (text: String, symbol: String) {
        switch feature {
        case .airConditioner: return (text: "空调已开启", symbol: "snowflake")
        case .automatic: return (text: "自动空调已开启", symbol: "a.circle")
        case .cabinClean: return (text: "座舱清洁已开启", symbol: "sparkles")
        case .purifier: return (text: "空气净化已开启", symbol: "leaf")
        case .steeringHeat: return (text: "方向盘加热已开启", symbol: "steeringwheel.and.heat.waves")
        case .frontDefrost: return (text: "前除霜已开启", symbol: "windshield.front.and.heat.waves")
        case .rearDefrost: return (text: "后除霜已开启", symbol: "windshield.rear.and.heat.waves")
        }
    }

    private static func seatRole(_ corner: VehicleCorner) -> String {
        switch corner {
        case .leftFront: "主驾"
        case .rightFront: "副驾"
        case .leftBack: "左后"
        case .rightBack: "右后"
        }
    }

    private static func cornerName(_ corner: VehicleCorner) -> String {
        switch corner {
        case .leftFront: "左前"
        case .rightFront: "右前"
        case .leftBack: "左后"
        case .rightBack: "右后"
        }
    }

    private static func word(_ state: VehicleFlagState, safe: String, attention: String) -> String {
        switch state {
        case .safe: safe
        case .attention: attention
        case .unknown: "未知"
        }
    }

    private static func symbol(_ state: VehicleFlagState, safe: String, attention: String) -> String {
        switch state {
        case .safe: safe
        case .attention: attention
        case .unknown: "questionmark.circle"
        }
    }

    private static func toneOf(_ state: VehicleFlagState, safe: VehicleStateTone,
                             attention: VehicleStateTone) -> VehicleStateTone {
        switch state {
        case .safe: safe
        case .attention: attention
        case .unknown: .unknown
        }
    }
}

/// Vehicle and location status chips retain their safety colors.
public struct VehicleStateChip: View {
    public enum Size: Sendable {
        case regular
        case compact
    }

    private let style: VehicleFlagStyle
    private let size: Size
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate

    public init(_ style: VehicleFlagStyle, size: Size = .regular) {
        self.style = style
        self.size = size
    }

    public var body: some View {
        let tint = style.tone.color(scheme)
        let unknown = style.state == .unknown
        HStack(spacing: 4) {
            icon
            Text(style.label)
                .font(size == .regular ? .caption2.weight(.semibold) : .system(size: 10, weight: .semibold))
                .underline(differentiate && style.tone == .attention)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, size == .regular ? 9 : 7)
        .padding(.vertical, size == .regular ? 5 : 3)
        .background(tint.opacity(unknown ? 0.05 : 0.12), in: Capsule())
        .overlay {
            Capsule().strokeBorder(tint.opacity(unknown ? 0.45 : 0.20),
                                   style: StrokeStyle(lineWidth: 1, dash: unknown ? [3, 3] : []))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(style.accessibilityLabel)
    }

    @ViewBuilder private var icon: some View {
        switch style.icon {
        case let .symbol(name):
            Image(systemName: name).font(.system(size: size == .regular ? 11 : 9, weight: .semibold))
        case let .glyph(kind):
            VehicleGlyph(kind, size: size == .regular ? 13 : 11)
        }
    }
}
#endif
