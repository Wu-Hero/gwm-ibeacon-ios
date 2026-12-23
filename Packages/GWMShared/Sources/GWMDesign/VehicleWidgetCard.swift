#if os(iOS)
import SwiftUI
import UIKit

/// Shared by the home-screen extension and its read-only preview in Settings.
///
/// The card carries the numbers a glance needs and gives the rest to the vehicle image:
/// no model name, no charge percentage, no fuel litres and no divider.
public struct VehicleWidgetCard<Controls: View>: View {
    private let rangeKm: Int?
    private let evRangeKm: Int?
    private let fuelRangeKm: Int?
    private let tireNormal: Bool?
    private let windowsClosed: Bool?
    private let address: String?
    private let fetchLabel: String
    private let status: String?
    private let artwork: Data?
    private let addressScroll: Double
    private let controls: Controls
    @Environment(\.colorScheme) private var scheme
    @Environment(\.redactionReasons) private var redaction

    public init(rangeKm: Int?, evRangeKm: Int?, fuelRangeKm: Int?, tireNormal: Bool?,
                windowsClosed: Bool?, address: String?, fetchLabel: String, status: String?,
                artwork: Data?, addressScroll: Double = 0, @ViewBuilder controls: () -> Controls) {
        self.rangeKm = rangeKm
        self.evRangeKm = evRangeKm
        self.fuelRangeKm = fuelRangeKm
        self.tireNormal = tireNormal
        self.windowsClosed = windowsClosed
        self.address = address
        self.fetchLabel = fetchLabel
        self.status = status
        self.artwork = artwork
        self.addressScroll = addressScroll
        self.controls = controls()
    }

    private var accent: Color {
        scheme == .dark ? Color(red: 0.49, green: 0.91, blue: 0.82) : Color(red: 0.04, green: 0.39, blue: 0.32)
    }

    public var body: some View {
        if redaction.contains(.privacy) {
            Label("解锁后查看车况", systemImage: "lock.fill").foregroundStyle(.secondary)
        } else {
            VStack(spacing: 4) {
                GeometryReader { bounds in
                    HStack(spacing: 8) {
                        metrics(height: bounds.size.height)
                        VehicleWidgetArtwork(data: artwork)
                            .frame(width: bounds.size.width * 0.50)
                    }
                    .frame(height: bounds.size.height)
                }
                location
                HStack(spacing: 4) { controls }
                    .buttonStyle(.plain)
                    .frame(height: 44)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.78)
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .padding(.horizontal, 13).padding(.vertical, 6)
            .privacySensitive()
        }
    }

    private func metrics(height: CGFloat) -> some View {
        let distance = (rangeKm ?? evRangeKm ?? fuelRangeKm).map { String($0) } ?? "—"
        let title = rangeKm != nil ? "可续航" : (evRangeKm != nil ? "纯电续航" : (fuelRangeKm != nil ? "燃油续航" : "可续航"))
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(distance).font(.system(size: min(32, max(21, height * 0.38)), weight: .bold, design: .rounded))
                Text("\(title) km").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title) \(distance) 公里")
            HStack(spacing: 4) {
                energy("电", evRangeKm)
                Text("·").foregroundStyle(.tertiary)
                energy("油", fuelRangeKm)
            }
            .font(.caption2.weight(.medium)).minimumScaleFactor(0.62)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("电 \(evRangeKm.map { String($0) } ?? "未知") 公里，油 \(fuelRangeKm.map { String($0) } ?? "未知") 公里")
            HStack(spacing: 4) {
                badge(tireNormal.map { $0 ? "胎压 正常" : "胎压 异常" } ?? "胎压 —", state: tireNormal)
                badge(windowsClosed.map { $0 ? "车窗 已关" : "车窗 未关" } ?? "车窗 —", state: windowsClosed)
            }
            if let status { notice(status) }
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func energy(_ name: String, _ km: Int?) -> some View {
        HStack(spacing: 2) {
            Text(name).foregroundStyle(.secondary)
            Text(km.map(String.init) ?? "—")
            Text("km").font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
        }
    }

    private func badge(_ text: String, state: Bool?) -> some View {
        let color: Color = state == nil ? .secondary : (state == true ? accent : .red)
        return Text(text).font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 1.5)
            .background(color.opacity(0.11), in: Capsule())
            .minimumScaleFactor(0.8)
    }

    /// The notice describes the readings separately from individual button availability.
    private func notice(_ text: String) -> some View {
        let color = VehicleStateTone.attention.color(scheme)
        return Label(text, systemImage: "info.circle")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 1.5)
            .background(color.opacity(0.11), in: Capsule())
            .minimumScaleFactor(0.8)
            .accessibilityLabel("车况提示 \(text)")
    }

    private var location: some View {
        HStack(spacing: 4) {
            if let address {
                Image(systemName: "location.fill").accessibilityHidden(true)
                MarqueeLine(address, font: UIFont.systemFont(ofSize: 11, weight: .medium),
                            progress: addressScroll, height: 15)
            } else {
                Spacer(minLength: 0)
            }
            Text(fetchLabel).monospacedDigit().layoutPriority(1).foregroundStyle(.secondary)
        }
        .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(address.map { "位置 " + $0 + "，" + fetchLabel } ?? fetchLabel))
    }
}

public struct VehicleWidgetArtwork: View {
    private let data: Data?
    @Environment(\.redactionReasons) private var redaction
    @Environment(\.colorScheme) private var scheme

    public init(data: Data?) { self.data = data }

    public var body: some View {
        Group {
            if redaction.isEmpty, let data, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFit()
                    .clipShape(.rect(cornerRadius: 11))
            } else {
                Image(systemName: "suv.side.fill")
                    .resizable().scaledToFit()
                    .foregroundStyle(LinearGradient(
                        colors: scheme == .dark ? [.white, .gray] : [.gray, .black.opacity(0.8)],
                        startPoint: .top, endPoint: .bottom
                    ))
                    .padding(.horizontal, 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
        .privacySensitive()
    }
}
#endif
