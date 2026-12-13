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

    static func decimal(_ number: Double?) -> String {
        guard let number, number.isFinite else { return "—" }
        return number.formatted(.number.precision(.fractionLength(0...1)))
    }

    static func state(_ flag: Bool?, yes: String, no: String) -> String {
        flag.map { $0 ? yes : no } ?? "—"
    }
}

extension View {
    func vehiclePanel() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 22))
    }
}

struct VehicleHeading: View {
    let screen: VehicleScreen
    let error: String?
    var showMileage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(VehicleText.value(screen.summary?.modelName))
                .font(.title2.bold()).accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { identifiers }
                VStack(alignment: .leading, spacing: 6) { identifiers }
            }
            .font(.subheadline.weight(.medium))
            Label("采样 \(VehicleText.time(screen.snapshot?.capturedAtMs ?? screen.projection?.sampleAtMs))",
                  systemImage: "clock")
                .foregroundStyle(.secondary).font(.caption).monospacedDigit()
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

    @ViewBuilder private var identifiers: some View {
        Text(VehicleText.value(screen.summary?.licenseNumber)).privacySensitive()
        if showMileage {
            Text("总里程 \(screen.snapshot?.mileageKm?.formatted() ?? "—") km")
                .foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

struct VehicleMetrics: View {
    let snapshot: VehicleSnapshot?
    @Environment(\.dynamicTypeSize) private var size

    private var columns: [GridItem] {
        let count = size.isAccessibilitySize ? 1 : (size >= .xLarge ? 2 : 4)
        return Array(repeating: GridItem(.flexible(), spacing: 6), count: count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            LazyVGrid(columns: columns, spacing: 18) {
                metric("纯电续航", snapshot?.evRangeKm?.formatted() ?? "—", "km", "bolt.car.fill")
                metric("动力电量", snapshot?.batteryPercent?.formatted() ?? "—", "%", "battery.75percent")
                metric("油量", VehicleText.decimal(snapshot?.fuelLiters), "L", "fuelpump.fill")
                metric("车内温度", VehicleText.decimal(snapshot?.cabinTemperatureC), "°C", "thermometer.medium")
            }
            Divider()
            Text("胎压与胎温").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            let tires = snapshot?.tires
            LazyVGrid(columns: columns, spacing: 15) {
                wheel("左前", tires?.leftFrontKPa, tires?.leftFrontC)
                wheel("右前", tires?.rightFrontKPa, tires?.rightFrontC)
                wheel("左后", tires?.leftRearKPa, tires?.leftRearC)
                wheel("右后", tires?.rightRearKPa, tires?.rightRearC)
            }
        }
        .vehiclePanel()
    }

    private func metric(_ title: String, _ value: String, _ unit: String, _ symbol: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title).font(.caption).fixedSize(horizontal: false, vertical: true)
            Text(value).font(.title2.bold()).monospacedDigit().minimumScaleFactor(0.72)
            Text(unit).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func wheel(_ title: String, _ kPa: Int?, _ degrees: Double?) -> some View {
        VStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            Text("\(kPa?.formatted() ?? "—") kPa").fontWeight(.semibold)
            Text("\(VehicleText.decimal(degrees)) °C")
        }
        .font(.caption).monospacedDigit().accessibilityElement(children: .combine)
    }
}

#Preview("合成车况") {
    ScrollView {
        VehicleMetrics(snapshot: VehicleSnapshot(
            evRangeKm: 262, fuelLiters: 11, batteryPercent: 70, cabinTemperatureC: 17,
            tires: TireReadings(leftFrontKPa: 242, rightFrontKPa: 240, leftRearKPa: 245, rightRearKPa: 244,
                               leftFrontC: 23, rightFrontC: 22, leftRearC: 21, rightRearC: 22)
        )).padding()
    }
    .background(Color(uiColor: .systemGroupedBackground))
}
