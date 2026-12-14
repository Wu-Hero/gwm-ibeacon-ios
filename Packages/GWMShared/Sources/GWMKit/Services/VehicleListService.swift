import Foundation
import GWMCore

public enum VehicleListFailure: Error, Sendable, Equatable {
    case rejected(code: String?, message: String?)
    case signRetriesExhausted
    case invalidResponse
    case account(AccountGatewayFailure)
}

/// `query-vehicle-list`: plain JSON body signed with the **account** algorithm,
/// which is what the reference client sends (doc §7.5 方案 A). Signing is
/// retried a bounded number of times on `4001` / `serverSign` because the
/// gateway has multiple nodes with slightly different clocks.
public struct VehicleListService: Sendable {
    public static let path = "/gcar/v1/app/android/vehicle/query-vehicle-list"
    private static let requestBody = Data(#"{"vehicleVersion":13}"#.utf8)

    private let client: AccountGatewayClient
    private let maxAttempts: Int
    private let retryDelay: TimeInterval
    private let sleep: @Sendable (TimeInterval) async -> Void

    public init(
        client: AccountGatewayClient,
        maxAttempts: Int = 5,
        retryDelay: TimeInterval = 0.15,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            guard seconds > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    ) {
        self.client = client
        self.maxAttempts = maxAttempts
        self.retryDelay = retryDelay
        self.sleep = sleep
    }

    public func fetch(context: AccountRequestContext) async throws -> [VehicleSummary] {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            attempt += 1
            let response: AccountRawResponse
            do {
                response = try await client.sendRaw(
                    path: Self.path,
                    json: Self.requestBody,
                    context: context,
                    bodyEncryption: .plaintext
                )
            } catch let failure as AccountGatewayFailure {
                throw VehicleListFailure.account(failure)
            }

            if response.isAccepted {
                return try Self.decodeList(response.data)
            }
            let message = response.message ?? ""
            let signGlitch = response.code == "4001" || message.contains("serverSign")
            guard signGlitch else {
                throw VehicleListFailure.rejected(code: response.code, message: response.message)
            }
            guard attempt < maxAttempts else {
                throw VehicleListFailure.signRetriesExhausted
            }
            await sleep(retryDelay)
        }
    }

    /// A missing `acquireVehiclesList` is never treated as "no vehicles".
    static func decodeList(_ data: JSONValue?) throws -> [VehicleSummary] {
        guard let object = data?.decodedJSONValue?.objectValue,
              let array = object["acquireVehiclesList"]?.arrayValue else {
            throw VehicleListFailure.invalidResponse
        }
        var vehicles: [VehicleSummary] = []
        for element in array {
            guard let row = element.objectValue,
                  let raw = row["vin"]?.stringValue,
                  let vin = VehicleIdentity.normalizedVIN(raw) else { continue }
            var isDefault = false
            if case let .bool(flag) = row["defaultVehicle"] {
                isDefault = flag
            }
            func text(_ key: String) -> String? {
                guard let name = row[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty, name.lowercased() != "null" else { return nil }
                return name
            }
            let name = text("commonModelName") ?? text("appShowSeriesName") ?? text("modelName")
            let platform = text("belongPlatform")?.lowercased()
            let network = row["vehicleNetworkType"]?.numberValue.flatMap { Int(exactly: $0) }
                ?? text("vehicleNetworkType").flatMap { Int($0) }
            if let index = vehicles.firstIndex(where: { $0.vin == vin }) {
                vehicles[index].isDefault = vehicles[index].isDefault || isDefault
                if vehicles[index].modelName == nil { vehicles[index].modelName = name }
                if vehicles[index].belongPlatform == nil { vehicles[index].belongPlatform = platform }
                if vehicles[index].vehicleNetworkType == nil { vehicles[index].vehicleNetworkType = network }
                continue
            }
            vehicles.append(VehicleSummary(
                vin: vin,
                isDefault: isDefault,
                licenseNumber: row["licenseNumber"]?.stringValue,
                modelName: name,
                bleMacAddress: row["bleMacAddress"]?.stringValue,
                belongPlatform: platform, vehicleNetworkType: network
            ))
        }
        guard array.isEmpty || !vehicles.isEmpty else { throw VehicleListFailure.invalidResponse }
        return vehicles
    }
}
