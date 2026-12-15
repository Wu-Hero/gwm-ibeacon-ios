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

    static func report(_ screen: VehicleScreen, at date: Date = .now) -> String {
        let now = Int64(date.timeIntervalSince1970 * 1_000)
        guard let stamp = screen.projection?.sampleAtMs ?? screen.snapshot?.capturedAtMs,
              stamp > 0, stamp <= now else { return "暂无车况" }
        let historical = screen.projection?.stale == true || now - stamp >= 300_000
        return (historical ? "上次上报 " : "上报 ") + time(stamp)
    }

    static func reading(_ style: VehicleFlagStyle, at stamp: Int64?) -> String {
        guard style.state != .unknown else { return style.accessibilityLabel }
        let state = "上次上报" + style.accessibilityLabel
        guard let stamp, stamp > 0 else { return state }
        return state + " · " + time(stamp)
    }

    static func refreshIssue(_ screen: VehicleScreen, error: String?) -> String? {
        guard screen.projection?.refreshFailed == true else { return error }
        return screen.projection?.sampleAtMs == nil ? "刷新失败，暂无车况" : "刷新失败，显示上次车况"
    }

    static func decimal(_ number: Double?) -> String {
        guard let number, number.isFinite else { return "—" }
        return number.formatted(.number.precision(.fractionLength(0...1)))
    }
}

struct VehicleHeading: View {
    let screen: VehicleScreen
    let error: String?
    var showMileage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if showMileage {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { vehicle; Spacer(minLength: 0); mileage }
                    VStack(alignment: .leading, spacing: 6) { vehicle; mileage }
                }
            } else {
                vehicle
                Label(VehicleText.report(screen), systemImage: "clock")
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
        VStack(alignment: .leading, spacing: 2) {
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
    @Environment(\.dynamicTypeSize) private var size

    init(snapshot: VehicleSnapshot?, projection: WidgetProjection? = nil) {
        self.snapshot = snapshot
        self.projection = projection
    }

    private var columns: [GridItem] {
        let count = size.isAccessibilitySize ? 1 : (size >= .xxLarge ? 2 : 4)
        return Array(repeating: GridItem(.flexible(), spacing: 7), count: count)
    }

    var body: some View {
        VStack(spacing: 8) {
            if projection?.hasRetainedMetrics == true {
                Label("部分仪表数据来自更早的上报", systemImage: "clock.arrow.circlepath")
                    .font(.caption).padding(7).gwmGlass(radius: 14)
            }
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
            VehicleStatusCard(snapshot: snapshot, projection: projection)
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

    /// One card per wheel, in the same language as the range cards above. The dot grades
    /// the reading only when the vehicle reports a tyre status.
    private func tire(_ title: String, _ kPa: Int?, _ degrees: Double?) -> some View {
        let pressure = kPa?.formatted() ?? "—"
        let temperature = VehicleText.decimal(degrees)
        return metric(title + "轮", pressure, "kPa", "胎温 \(temperature)℃", tireTone(kPa))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title)轮，胎压 \(pressure) 千帕，胎温 \(temperature) 摄氏度")
    }

    private func tireTone(_ kPa: Int?) -> Color {
        guard kPa != nil, let normal = snapshot?.tires?.allNormal ?? projection?.tireNormal else { return .secondary }
        return normal ? .green : .orange
    }
}

#Preview("合成车况") {
    ScrollView {
        VehicleMetrics(snapshot: VehicleSnapshot(
            capturedAtMs: 1_760_000_000_000, evRangeKm: 126, fuelLiters: 11, batteryPercent: 70, cabinTemperatureC: 17,
            tires: TireReadings(leftFrontKPa: 242, rightFrontKPa: 240, leftRearKPa: 245, rightRearKPa: 244,
                               leftFrontC: 23, rightFrontC: 22, leftRearC: 21, rightRearC: 22), fuelRangeKm: 136
        )).padding()
    }
    .background(Color(uiColor: .systemGroupedBackground))
}
