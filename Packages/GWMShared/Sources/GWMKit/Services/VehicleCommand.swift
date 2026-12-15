import CryptoKit
import Foundation
import GWMCore

/// The commands this app sends. Instruction payloads follow §8.3 verbatim.
public enum VehicleCommand: RawRepresentable, Codable, Sendable, Hashable, CaseIterable {
    case unlock
    case lock
    case openTrunk
    case closeTrunk
    case find
    case startEngine
    case stopEngine
    case enableSentinel
    case disableSentinel
    case comfort(ComfortCommand)

    public static let allCases: [Self] = [
        .unlock, .lock, .openTrunk, .closeTrunk, .find, .startEngine, .stopEngine, .enableSentinel, .disableSentinel
    ] + ComfortCommand.allCases.map { Self.comfort($0) }

    /// Keep the original single-string encoding for operations, history and legacy Widget buttons.
    public var rawValue: String {
        switch self {
        case .unlock: "unlock"
        case .lock: "lock"
        case .openTrunk: "openTrunk"
        case .closeTrunk: "closeTrunk"
        case .find: "find"
        case .startEngine: "startEngine"
        case .stopEngine: "stopEngine"
        case .enableSentinel: "enableSentinel"
        case .disableSentinel: "disableSentinel"
        case let .comfort(action): "comfort.\(action.key)"
        }
    }

    private static let byKey: [String: Self] = Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue, $0) })

    public init?(rawValue: String) {
        guard let command = Self.byKey[rawValue] else { return nil }
        self = command
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let command = Self(rawValue: try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown vehicle command")
        }
        self = command
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// Every command is recorded for send evidence; only stateful resources are
    /// de-duplicated while unsettled.
    public var ledgerResource: CommandLedgerEntry.Resource {
        switch self {
        case .unlock, .lock: .locked
        case .openTrunk, .closeTrunk: .trunkOpen
        case .enableSentinel, .disableSentinel: .sentinelOn
        case let .comfort(action): action.resource
        case .find, .startEngine, .stopEngine: .stateless
        }
    }

    public var deduplicatesWhilePending: Bool {
        ledgerResource != .stateless
    }

    var blockingResources: [CommandLedgerEntry.Resource] {
        switch self {
        case let .comfort(action): action.blockingResources
        default: deduplicatesWhilePending ? [ledgerResource] : []
        }
    }

    public var expectsObservation: Bool { observedTarget != nil }

    var observedTarget: WidgetProjection.Target? {
        switch self {
        case .lock, .unlock: .init(locked: self == .lock)
        case .openTrunk, .closeTrunk: .init(trunkOpen: self == .openTrunk)
        case .enableSentinel, .disableSentinel: .init(sentinelOn: self == .enableSentinel)
        case let .comfort(action): action.target.map { .init(comfort: $0) }
        case .find, .startEngine, .stopEngine: nil
        }
    }

    var instructions: JSONValue {
        switch self {
        case let .comfort(action): action.instructions
        case .unlock:
            .object(["0x05": .object(["doorLatch": .object(["operationTime": .string("0"), "switchOrder": .string("1")])])])
        case .lock:
            .object(["0x05": .object(["doorLatch": .object(["operationTime": .string("0"), "switchOrder": .string("2")])])])
        case .openTrunk:
            .object(["0x09": .object(["trunk": .object(["operationTime": .string("0"), "switchOrder": .string("1")])])])
        case .closeTrunk:
            .object(["0x09": .object(["trunk": .object(["operationTime": .string("0"), "switchOrder": .string("2")])])])
        case .enableSentinel, .disableSentinel:
            .object(["0x20": .object(["sentinelMode": .object([
                "operationType": .string(self == .enableSentinel ? "1" : "2")
            ])])])
        case .find:
            .object(["0x06": .object(["search": .object(["flashing": .string("1"), "whistle": .string("1")])])])
        case .startEngine:
            .object(["0x03": .object(["startEngine": .object([
                "operationTime": .string("0"),
                "switchOrder": .string("1"),
                "runtime": .number(30),
            ])])])
        case .stopEngine:
            .object(["0x03": .object(["startEngine": .object([
                "operationTime": .string("0"),
                "switchOrder": .string("2"),
            ])])])
        }
    }
}

enum CommandEndpoint {
    private struct SendCmdBody: Encodable {
        let deviceType: Int
        let instructions: JSONValue
        let seqNo: String
        let vin: String
    }

    static func sendCmd(
        vin: String,
        command: VehicleCommand,
        seqNo: String
    ) throws -> GatewayRequest {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = try encoder.encode(
            SendCmdBody(deviceType: 1, instructions: command.instructions, seqNo: seqNo, vin: vin)
        )
        return GatewayRequest(
            host: .vehicleTSP,
            method: "POST",
            path: "/mabdm/app-bff-vehicle/app-api/api/v1.0/vehicle/T5/sendCmd",
            body: body,
            gateway: .vehicle,
            requiresSecurityToken: true
        )
    }
}

/// `seqNo` = 32 lowercase MD5 hex + 4 digits (§8.3). The source of randomness
/// is injected so tests can pin it.
public enum CommandSequence {
    public static func make(seed: String, digits: Int) -> String {
        let digest = Insecure.MD5.hash(data: Data(seed.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let suffix = String(digits % 10_000)
        return hex + String(repeating: "0", count: max(0, 4 - suffix.count)) + suffix
    }
}

/// One immutable user action. Queueing or redelivery must preserve the original
/// identity, UUID and creation time. No credentials are included.
public struct VehicleOperation: Codable, Sendable, Equatable {
    static let lifetimeMs: Int64 = 60_000
    public let id: UUID
    public let command: VehicleCommand
    public let identity: ProjectionIdentity
    public let source: CommandLedgerEntry.Source
    public let createdAtMs: Int64
    let observationBinding: String?
    var deadlineMs: Int64 { createdAtMs + Self.lifetimeMs }

    init(command: VehicleCommand, identity: ProjectionIdentity, source: CommandLedgerEntry.Source,
         createdAt: Date, id: UUID = UUID(), observationBinding: String? = nil) {
        self.id = id
        self.observationBinding = observationBinding
        self.command = command
        self.identity = identity
        self.source = source
        self.createdAtMs = createdAt.gwmMilliseconds
    }

    func isCurrent(at time: Date) -> Bool {
        let now = time.gwmMilliseconds
        return createdAtMs <= now && createdAtMs > now - Self.lifetimeMs
    }
}
