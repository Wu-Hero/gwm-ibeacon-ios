import Foundation
import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

enum VehicleText {
    static func value(_ raw: String?) -> String {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return "—" }
        return text
    }

    static func time(_ milliseconds: Int64?) -> String {
        guard let milliseconds, milliseconds > 0 else { return "—" }
        return Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
            .formatted(date: .numeric, time: .standard)
    }

    static func fetchLabel(_ screen: VehicleScreen) -> String {
        if let value = screen.projection, (value.sampleAtMs ?? 0) > 0 { return value.fetchLabel }
        return screen.snapshot?.capturedAtMs == nil ? "暂无车况" : "—"
    }

    static func refreshIssue(_ screen: VehicleScreen, error: String?) -> String? {
        screen.projection?.refreshFailed == true ? "刷新失败" : error
    }

    static func decimal(_ number: Double?) -> String {
        guard let number, number.isFinite else { return "—" }
        return number.formatted(.number.precision(.fractionLength(0...1)))
    }

    /// Location string for the vehicle header. A missing coordinate or an empty address
    /// keeps its own short placeholder.
    static func address(_ screen: VehicleScreen, identity: ProjectionIdentity) -> String {
        guard VehiclePlace(screen)?.identity.matches(identity) == true else { return "暂无车辆位置" }
        guard let address = screen.projection?.address?.trimmingCharacters(in: .whitespacesAndNewlines),
              !address.isEmpty else { return "暂无详细地址" }
        return address
    }
}

struct VehicleHeading: View {
    let screen: VehicleScreen
    let error: String?
    var showMileage = false

    /// One spacing between address, model and plate rows, so the header reads as one block.
    static let rowSpacing: CGFloat = 6

    var body: some View {
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            if showMileage {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { vehicle; Spacer(minLength: 0); mileage }
                    VStack(alignment: .leading, spacing: 6) { vehicle; mileage }
                }
            } else {
                vehicle
                Label(VehicleText.fetchLabel(screen), systemImage: "clock")
                    .foregroundStyle(.secondary).font(.caption).monospacedDigit()
            }
            if let error = VehicleText.refreshIssue(screen, error: error) {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var vehicle: some View {
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            Text(VehicleText.value(screen.summary?.modelName))
                .font(.title3.bold()).accessibilityAddTraits(.isHeader)
            Text(VehicleText.value(screen.summary?.licenseNumber))
                .font(.subheadline.weight(.medium)).foregroundStyle(.secondary).privacySensitive()
        }
    }

    private var mileage: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text("\(screen.snapshot?.mileageKm?.formatted() ?? "—") km")
                .font(.headline).monospacedDigit()
                .accessibilityLabel("总里程 \(screen.snapshot?.mileageKm?.formatted() ?? "—") 公里")
            Text("燃油 \(screen.snapshot?.fuelMileageKm?.formatted() ?? "—") km")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct VehicleMetrics: View {
    let snapshot: VehicleSnapshot?
    let projection: WidgetProjection?
    let activeControls: [VehicleActiveControl]
    @Environment(\.dynamicTypeSize) private var size

    init(snapshot: VehicleSnapshot?, projection: WidgetProjection? = nil,
         activeControls: [VehicleActiveControl] = []) {
        self.snapshot = snapshot
        self.projection = projection
        self.activeControls = activeControls
    }

    private var columns: [GridItem] {
        let count = size.isAccessibilitySize ? 1 : (size >= .xxLarge ? 2 : 4)
        return Array(repeating: GridItem(.flexible(), spacing: 7), count: count)
    }

    var body: some View {
        VStack(spacing: 8) {
            LazyVGrid(columns: columns, spacing: 8) {
                let electric = (snapshot?.evRangeKm ?? projection?.evRangeKm).map { String($0) } ?? "—"
                let fuel = (snapshot?.fuelRangeKm ?? projection?.fuelRangeKm).map { String($0) } ?? "—"
                let range = snapshot == nil ? projection?.rangeKm : snapshot?.totalRangeKm
                let charge = snapshot?.batteryPercent ?? projection?.batteryPercent
                let liters = snapshot?.fuelLiters ?? projection?.fuelLiters
                metric("可续航", range?.formatted() ?? "—", "km", "电\(electric)·油\(fuel)", .blue)
                metric("电量", charge?.formatted() ?? "—", "%", "电 \(electric) km", .green)
                metric("油量", VehicleText.decimal(liters), "L", "续航 \(fuel) km", .orange)
                metric("车辆温度", VehicleText.decimal(snapshot?.cabinTemperatureC), "℃", "车内", .cyan)
            }
            LazyVGrid(columns: columns, spacing: 8) {
                tire("左前", snapshot?.tires?.leftFrontKPa, snapshot?.tires?.leftFrontC)
                tire("右前", snapshot?.tires?.rightFrontKPa, snapshot?.tires?.rightFrontC)
                tire("左后", snapshot?.tires?.leftRearKPa, snapshot?.tires?.leftRearC)
                tire("右后", snapshot?.tires?.rightRearKPa, snapshot?.tires?.rightRearC)
            }
            VehicleStatusCard(active: activeControls)
            if (snapshot?.tires?.allNormal ?? projection?.tireNormal) == false {
                Label("胎压异常，请检查轮胎", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.bold()).padding(8).gwmGlass(radius: 14)
            }
        }
    }

    private func metric(_ title: String, _ value: String, _ unit: String,
                        _ detail: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 5, height: 5).accessibilityHidden(true)
                Text(title).font(.caption.weight(.medium))
            }
            .lineLimit(1).minimumScaleFactor(0.8)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value).font(.title3.bold()).monospacedDigit()
                Text(unit).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            .lineLimit(1).minimumScaleFactor(0.7)
            Text(detail).font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
        .padding(8).gwmGlass(radius: 16)
        .accessibilityElement(children: .combine)
    }

    private func tire(_ title: String, _ kPa: Int?, _ degrees: Double?) -> some View {
        TireCard(title: title, kPa: kPa, degrees: degrees,
                 normal: snapshot?.tires?.allNormal ?? projection?.tireNormal)
    }
}

struct TireCard: View {
    let title: String
    let kPa: Int?
    let degrees: Double?
    let normal: Bool?
    @ScaledMetric(relativeTo: .caption2) private var unitSize: CGFloat = 10

    private var tone: Color {
        guard kPa != nil, let normal else { return .secondary }
        return normal ? .green : .orange
    }

    var body: some View {
        let pressure = kPa?.formatted() ?? "—"
        let temperature = VehicleText.decimal(degrees)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Circle().fill(tone).frame(width: 5, height: 5)
                Text(title + "轮").font(.caption.weight(.medium))
            }
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(pressure).font(.subheadline.bold())
                unit("kPa")
                if temperature == "—" {
                    Text("—").font(.caption).foregroundStyle(.secondary).padding(.leading, 2)
                } else {
                    Text(temperature).font(.caption).foregroundStyle(.secondary).padding(.leading, 2)
                    unit("℃")
                }
            }
            .lineLimit(1).minimumScaleFactor(0.7)
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        .padding(.horizontal, 5).padding(.vertical, 6).gwmGlass(radius: 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)轮，胎压 \(pressure) 千帕，胎温 \(temperature) 摄氏度")
    }

    private func unit(_ text: String) -> some View {
        Text(text).font(.system(size: unitSize, weight: .medium)).foregroundStyle(.secondary)
    }
}

#Preview("合成车况") {
    ScrollView {
        VehicleMetrics(
            snapshot: VehicleSnapshot(
                capturedAtMs: 1_760_000_000_000, evRangeKm: 126, fuelLiters: 11, batteryPercent: 70,
                cabinTemperatureC: 17,
                tires: TireReadings(leftFrontKPa: 242, rightFrontKPa: 240, leftRearKPa: 245, rightRearKPa: 244,
                                    leftFrontC: 23, rightFrontC: 22, leftRearC: 21, rightRearC: 22),
                fuelRangeKm: 136
            ),
            activeControls: [
                VehicleActiveControl(kind: .lock), VehicleActiveControl(kind: .trunk),
                VehicleActiveControl(kind: .climate(.airConditioner)),
                VehicleActiveControl(kind: .seat(.leftFront, .heat), level: .medium),
                VehicleActiveControl(kind: .windowVent(.leftFront))
            ]
        ).padding()
    }
    .background(Color(uiColor: .systemGroupedBackground))
}
