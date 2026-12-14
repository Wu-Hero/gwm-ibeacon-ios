#if os(iOS)
import SwiftUI
import UIKit

/// Shared by the home-screen extension and its read-only preview in Settings.
public struct VehicleWidgetCard<Controls: View>: View {
    private let rangeKm: Int?
    private let evRangeKm: Int?
    private let fuelRangeKm: Int?
    private let batteryPercent: Int?
    private let fuelLiters: Double?
    private let tireNormal: Bool?
    private let windowsClosed: Bool?
    private let address: String?
    private let sampledAt: Date?
    private let modelName: String?
    private let status: String?
    private let artwork: Data?
    private let controls: Controls
    @Environment(\.colorScheme) private var scheme
    @Environment(\.redactionReasons) private var redaction

    public init(rangeKm: Int?, evRangeKm: Int?, fuelRangeKm: Int?, batteryPercent: Int?, fuelLiters: Double?,
                tireNormal: Bool?, windowsClosed: Bool?, address: String?, sampledAt: Date?,
                modelName: String?, status: String?, artwork: Data?, @ViewBuilder controls: () -> Controls) {
        self.rangeKm = rangeKm
        self.evRangeKm = evRangeKm
        self.fuelRangeKm = fuelRangeKm
        self.batteryPercent = batteryPercent
        self.fuelLiters = fuelLiters
        self.tireNormal = tireNormal
        self.windowsClosed = windowsClosed
        self.address = address
        self.sampledAt = sampledAt
        self.modelName = modelName
        self.status = status
        self.artwork = artwork
        self.controls = controls()
    }

    private var accent: Color {
        scheme == .dark ? Color(red: 0.49, green: 0.91, blue: 0.82) : Color(red: 0.04, green: 0.39, blue: 0.32)
    }

    public var body: some View {
        if redaction.contains(.privacy) {
            Label("解锁后查看车况", systemImage: "lock.fill").foregroundStyle(.secondary)
        } else {
            VStack(spacing: 2) {
                GeometryReader { bounds in
                    HStack(spacing: 6) {
                        metrics(height: bounds.size.height)
                        VStack(spacing: 2) {
                            VehicleWidgetArtwork(data: artwork)
                            if let caption = status ?? modelName {
                                Text(caption).font(.caption2.weight(.semibold))
                                    .foregroundStyle(status == nil ? Color.secondary : accent)
                            }
                        }
                        .frame(width: bounds.size.width * 0.38)
                    }
                    .frame(height: bounds.size.height)
                }
                location
                Divider()
                HStack(spacing: 3) { controls }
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
        let fuel = fuelLiters.map { $0.formatted(.number.precision(.fractionLength(0...1))) + " L" } ?? "—"
        let battery = batteryPercent.map { "\($0)%" } ?? "—"
        return VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(distance).font(.system(size: min(40, max(24, height * 0.44)), weight: .bold, design: .rounded))
                Text("\(title) km").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title) \(distance) 公里")
            HStack(spacing: 7) {
                Text("电 \(evRangeKm.map { String($0) } ?? "—") km · \(battery)")
                Text("油 \(fuelRangeKm.map { String($0) } ?? "—") km · \(fuel)")
            }
            .font(.caption2.weight(.medium)).minimumScaleFactor(0.67)
            .accessibilityElement(children: .combine)
            HStack(spacing: 5) {
                badge(tireNormal.map { $0 ? "胎压 正常" : "胎压 异常" } ?? "胎压 —", state: tireNormal)
                badge(windowsClosed.map { $0 ? "车窗 已关" : "车窗 未关" } ?? "车窗 —", state: windowsClosed)
            }
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func badge(_ text: String, state: Bool?) -> some View {
        let color: Color = state == nil ? .secondary : (state == true ? accent : .red)
        return Text(text).font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.11), in: Capsule())
    }

    private var location: some View {
        let sampled = sampledAt?.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute()) ?? "—"
        return HStack(spacing: 4) {
            Image(systemName: "location.fill").accessibilityHidden(true)
            Text(address ?? "—").accessibilityLabel("位置 \(address ?? "未知")")
            Spacer(minLength: 1)
            Label(sampled, systemImage: "clock")
                .monospacedDigit().layoutPriority(1)
                .foregroundStyle(scheme == .dark ? Color.orange : Color(red: 0.61, green: 0.30, blue: 0.02))
                .accessibilityLabel("采集时间 \(sampled)")
        }
        .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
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
                    .clipShape(.rect(cornerRadius: 9))
            } else {
                Image(systemName: "suv.side.fill")
                    .resizable().scaledToFit()
                    .foregroundStyle(LinearGradient(
                        colors: scheme == .dark ? [.white, .gray] : [.gray, .black.opacity(0.8)],
                        startPoint: .top, endPoint: .bottom
                    ))
                    .padding(.horizontal, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
        .privacySensitive()
    }
}
#endif
