import Foundation

public struct TireReadings: Codable, Sendable, Equatable {
    public var leftFrontKPa: Int?
    public var rightFrontKPa: Int?
    public var leftRearKPa: Int?
    public var rightRearKPa: Int?
    public var leftFrontC: Double?
    public var rightFrontC: Double?
    public var leftRearC: Double?
    public var rightRearC: Double?
    public var allNormal: Bool?

    public init(
        leftFrontKPa: Int? = nil,
        rightFrontKPa: Int? = nil,
        leftRearKPa: Int? = nil,
        rightRearKPa: Int? = nil,
        leftFrontC: Double? = nil,
        rightFrontC: Double? = nil,
        leftRearC: Double? = nil,
        rightRearC: Double? = nil,
        allNormal: Bool? = nil
    ) {
        self.leftFrontKPa = leftFrontKPa
        self.rightFrontKPa = rightFrontKPa
        self.leftRearKPa = leftRearKPa
        self.rightRearKPa = rightRearKPa
        self.leftFrontC = leftFrontC
        self.rightFrontC = rightFrontC
        self.leftRearC = leftRearC
        self.rightRearC = rightRearC
        self.allNormal = allNormal
    }
}

/// Parsed, presentation-ready vehicle state. Missing protocol fields stay nil;
/// they are never coerced to zero.
public struct VehicleSnapshot: Codable, Sendable, Equatable {
    public var capturedAtMs: Int64?
    public var mileageKm: Int?
    /// Vehicle sample time for each retained reading, never the HTTP completion time.
    public var sampleTimesMs: [String: Int64]?
    public var evRangeKm: Int?
    public var fuelRangeKm: Int?
    public var fuelMileageKm: Int?
    public var engineRunning: Bool?
    public var gpsEnabled: Bool?

    /// Grouped readings kept from different samples must never be added together.
    public var totalRangeKm: Int? {
        guard let evRangeKm, let fuelRangeKm, (0...10_000).contains(evRangeKm),
              (0...10_000).contains(fuelRangeKm), let capturedAtMs, capturedAtMs > 0 else { return nil }
        if let times = sampleTimesMs {
            guard times["range"] == capturedAtMs, times["fuelRange"] == capturedAtMs else { return nil }
        }
        return evRangeKm + fuelRangeKm
    }
    public var fuelLiters: Double?
    public var batteryPercent: Int?
    public var cabinTemperatureC: Double?
    public var speedKmh: Double?
    public var locked: Bool?
    public var trunkOpen: Bool?
    public var sentinelOn: Bool?
    public var windowsClosed: Bool?
    public var comfort: VehicleComfort?
    public var tires: TireReadings?
    public var latitude: Double?
    public var longitude: Double?

    public init(
        capturedAtMs: Int64? = nil,
        mileageKm: Int? = nil,
        evRangeKm: Int? = nil,
        fuelLiters: Double? = nil,
        batteryPercent: Int? = nil,
        cabinTemperatureC: Double? = nil,
        speedKmh: Double? = nil,
        locked: Bool? = nil,
        trunkOpen: Bool? = nil,
        sentinelOn: Bool? = nil,
        windowsClosed: Bool? = nil,
        tires: TireReadings? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        comfort: VehicleComfort? = nil,
        fuelRangeKm: Int? = nil,
        fuelMileageKm: Int? = nil,
        engineRunning: Bool? = nil,
        gpsEnabled: Bool? = nil
    ) {
        self.capturedAtMs = capturedAtMs
        self.mileageKm = mileageKm
        self.evRangeKm = evRangeKm
        self.fuelRangeKm = fuelRangeKm
        self.fuelMileageKm = fuelMileageKm
        self.engineRunning = engineRunning
        self.gpsEnabled = gpsEnabled
        self.fuelLiters = fuelLiters
        self.batteryPercent = batteryPercent
        self.cabinTemperatureC = cabinTemperatureC
        self.speedKmh = speedKmh
        self.locked = locked
        self.trunkOpen = trunkOpen
        self.sentinelOn = sentinelOn
        self.windowsClosed = windowsClosed
        self.comfort = comfort
        self.tires = tires
        self.latitude = latitude
        self.longitude = longitude
    }
}
