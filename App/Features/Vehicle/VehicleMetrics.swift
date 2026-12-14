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

    static func reportTime(_ milliseconds: Int64?) -> String {
        guard let milliseconds, milliseconds > 0 else { return "—" }
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        return date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .numeric, time: .shortened)
    }

    static func decimal(_ number: Double?) -> String {
        guard let number, number.isFinite else { return "—" }
        return number.formatted(.number.precision(.fractionLength(0...1)))
    }

    static func state(_ flag: Bool?, yes: String, no: String) -> String {
        flag.map { $0 ? yes : no } ?? "—"
    }
}

extension View {
    func vehicleGlass(radius: CGFloat) -> some View {
        modifier(VehicleGlass(radius: radius))
    }

    func vehiclePanel() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 22))
    }
}

private struct VehicleGlass: ViewModifier {
    let radius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: radius))
        } else {
            content.glassEffect(.regular, in: .rect(cornerRadius: radius))
        }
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
                Label("采样 \(VehicleText.time(screen.snapshot?.capturedAtMs ?? screen.projection?.sampleAtMs))",
                      systemImage: "clock")
                    .foregroundStyle(.secondary).font(.caption).monospacedDigit()
            }
            if screen.snapshot == nil {
                VehicleBadge("尚无车况", symbol: "car", active: false)
            } else if screen.projection?.stale == true {
                VehicleBadge("车况已过期", symbol: "clock.badge.exclamationmark", active: true)
            }
            if let error {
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
    @Environment(\.dynamicTypeSize) private var size

    private var columns: [GridItem] {
        let count = size.isAccessibilitySize ? 1 : (size >= .xxLarge ? 2 : 4)
        return Array(repeating: GridItem(.flexible(), spacing: 7), count: count)
    }

    var body: some View {
        VStack(spacing: 8) {
            LazyVGrid(columns: columns, spacing: 8) {
                let electric = snapshot?.evRangeKm.map { String($0) } ?? "—"
                let fuel = snapshot?.fuelRangeKm.map { String($0) } ?? "—"
                metric("可续航", snapshot?.totalRangeKm?.formatted() ?? "—", "km", "电\(electric)·油\(fuel)", .blue)
                metric("电量", snapshot?.batteryPercent?.formatted() ?? "—", "%", "电 \(electric) km", .green)
                metric("油量", VehicleText.decimal(snapshot?.fuelLiters), "L", "续航 \(fuel) km", .orange)
                metric("车辆温度", VehicleText.decimal(snapshot?.cabinTemperatureC), "℃", "车内", .cyan)
            }
            let tires = snapshot?.tires
            LazyVGrid(columns: columns, spacing: 10) {
                wheel("左前", tires?.leftFrontKPa, tires?.leftFrontC)
                wheel("右前", tires?.rightFrontKPa, tires?.rightFrontC)
                wheel("左后", tires?.leftRearKPa, tires?.leftRearC)
                wheel("右后", tires?.rightRearKPa, tires?.rightRearC)
            }
            .padding(.horizontal, 6).padding(.vertical, 8).vehicleGlass(radius: 15)
            if tires?.allNormal == false {
                Label("胎压异常，请检查轮胎", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.bold()).padding(8).vehicleGlass(radius: 14)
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
        .padding(8).vehicleGlass(radius: 16)
        .accessibilityElement(children: .combine)
    }

    private func wheel(_ title: String, _ kPa: Int?, _ degrees: Double?) -> some View {
        let pressure = kPa?.formatted() ?? "—"
        let temperature = VehicleText.decimal(degrees)
        return VStack(spacing: 3) {
            Text(title + "轮").foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text("\(pressure) kPa").fontWeight(.semibold)
                Text("\(temperature)°C").foregroundStyle(.secondary)
            }
            .lineLimit(1).minimumScaleFactor(0.72)
        }
        .font(.caption2).monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)轮，胎压 \(pressure) 千帕，胎温 \(temperature) 摄氏度")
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
