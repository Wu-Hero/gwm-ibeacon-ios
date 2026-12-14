import Foundation

/// One vehicle row from `query-vehicle-list`. Only the fields the app displays
/// or sends are kept; unknown fields are ignored.
public struct VehicleSummary: Codable, Sendable, Equatable {
    public var vin: String
    public var isDefault: Bool
    public var licenseNumber: String?
    public var modelName: String?
    public var bleMacAddress: String?
    public var belongPlatform: String?
    public var vehicleNetworkType: Int?

    public init(
        vin: String,
        isDefault: Bool,
        licenseNumber: String? = nil,
        modelName: String? = nil,
        bleMacAddress: String? = nil,
        belongPlatform: String? = nil,
        vehicleNetworkType: Int? = nil
    ) {
        self.vin = vin
        self.isDefault = isDefault
        self.licenseNumber = licenseNumber
        self.modelName = modelName
        self.bleMacAddress = bleMacAddress
        self.belongPlatform = belongPlatform
        self.vehicleNetworkType = vehicleNetworkType
    }

    private enum CodingKeys: String, CodingKey {
        case vin, defaultVehicle, licenseNumber, commonModelName, bleMacAddress
        case belongPlatform, vehicleNetworkType
    }

    /// The gateway returns `vin` with trailing whitespace; it is trimmed here so
    /// later requests do not carry it.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        vin = (try container.decodeIfPresent(String.self, forKey: .vin) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        isDefault = try container.decodeIfPresent(Bool.self, forKey: .defaultVehicle) ?? false
        licenseNumber = try container.decodeIfPresent(String.self, forKey: .licenseNumber)
        modelName = try container.decodeIfPresent(String.self, forKey: .commonModelName)
        bleMacAddress = try container.decodeIfPresent(String.self, forKey: .bleMacAddress)
        belongPlatform = try container.decodeIfPresent(String.self, forKey: .belongPlatform)
        vehicleNetworkType = try container.decodeIfPresent(Int.self, forKey: .vehicleNetworkType)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(vin, forKey: .vin)
        try container.encode(isDefault, forKey: .defaultVehicle)
        try container.encodeIfPresent(licenseNumber, forKey: .licenseNumber)
        try container.encodeIfPresent(modelName, forKey: .commonModelName)
        try container.encodeIfPresent(bleMacAddress, forKey: .bleMacAddress)
        try container.encodeIfPresent(belongPlatform, forKey: .belongPlatform)
        try container.encodeIfPresent(vehicleNetworkType, forKey: .vehicleNetworkType)
    }
}
