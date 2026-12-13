import CryptoKit
import Foundation
import GWMCore

/// The commands this app sends. Instruction payloads follow §8.3 verbatim.
public enum VehicleCommand: String, Codable, Sendable, Equatable, CaseIterable {
    case unlock
    case lock
    case openTrunk
    case closeTrunk
    case find
    case startEngine
    case stopEngine
    case enableSentinel
    case disableSentinel

    /// Every command is recorded for send evidence; only stateful resources are
    /// de-duplicated while unsettled.
    public var ledgerResource: CommandLedgerEntry.Resource {
        switch self {
        case .unlock, .lock: .locked
        case .openTrunk, .closeTrunk: .trunkOpen
        case .enableSentinel, .disableSentinel: .sentinelOn
        case .find, .startEngine, .stopEngine: .stateless
        }
    }

    public var deduplicatesWhilePending: Bool {
        ledgerResource != .stateless
    }

    var observedTarget: WidgetProjection.Target? {
        switch self {
        case .lock, .unlock: .init(locked: self == .lock)
        case .openTrunk, .closeTrunk: .init(trunkOpen: self == .openTrunk)
        case .enableSentinel, .disableSentinel: .init(sentinelOn: self == .enableSentinel)
        case .find, .startEngine, .stopEngine: nil
        }
    }

    var instructions: JSONValue {
        switch self {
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
