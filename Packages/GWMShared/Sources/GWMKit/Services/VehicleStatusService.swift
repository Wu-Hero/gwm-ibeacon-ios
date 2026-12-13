import Foundation
import GWMCore

public enum VehicleStatusFailure: Error, Sendable, Equatable {
    case invalidVIN
    case upstream(GatewayFailure)
}

/// Reads the last known vehicle status. GET is retryable per §7.4 with bounded
/// exponential backoff; a business rejection is returned as-is and never retried.
public struct VehicleStatusService: Sendable {
    public struct RetryPolicy: Sendable, Equatable {
        public var maxAttempts: Int
        public var initialDelay: TimeInterval
        public var multiplier: Double
        public var maxDelay: TimeInterval

        public init(
            maxAttempts: Int = 3,
            initialDelay: TimeInterval = 0.5,
            multiplier: Double = 2,
            maxDelay: TimeInterval = 4
        ) {
            self.maxAttempts = maxAttempts
            self.initialDelay = initialDelay
            self.multiplier = multiplier
            self.maxDelay = maxDelay
        }
    }

    private static let path = "/mabdm/app-bff-vehicle/app-api/api/v2.0/vehicle/getLastStatus"

    private let gateway: GatewayClient
    private let policy: RetryPolicy
    private let sleep: @Sendable (TimeInterval) async -> Void

    public init(
        gateway: GatewayClient,
        policy: RetryPolicy = RetryPolicy(),
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            guard seconds > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    ) {
        self.gateway = gateway
        self.policy = policy
        self.sleep = sleep
    }

    public func fetchStatus(
        vin rawVIN: String,
        session: SessionHeaders,
        timeout: TimeInterval? = nil
    ) async throws -> VehicleStatusParseResult {
        guard let vin = VehicleIdentity.normalizedVIN(rawVIN) else {
            throw VehicleStatusFailure.invalidVIN
        }
        let request = GatewayRequest(
            host: .vehicleTSP,
            method: "GET",
            path: Self.path,
            rawQuery: "vin=" + vin,
            gateway: .vehicle
        )

        var delay = policy.initialDelay
        var lastFailure: GatewayFailure?
        for attempt in 1...max(policy.maxAttempts, 1) {
            try Task.checkCancellation()
            do {
                let response = try await gateway.send(request, session: session, timeout: timeout)
                return VehicleStatusParser.parse(payload: response.data, code: response.code, expectedVIN: vin)
            } catch let failure as GatewayFailure {
                lastFailure = failure
                guard Self.isRetryable(failure), attempt < policy.maxAttempts else {
                    throw VehicleStatusFailure.upstream(failure)
                }
                await sleep(delay)
                delay = min(delay * policy.multiplier, policy.maxDelay)
            }
        }
        throw VehicleStatusFailure.upstream(lastFailure ?? .invalidEnvelope)
    }

    /// Only transport and HTTP-level failures are retried. A business code means
    /// the gateway answered, so repeating the call cannot help.
    static func isRetryable(_ failure: GatewayFailure) -> Bool {
        switch failure {
        case .transport(.cancelled): return false
        case .transport, .httpStatus: return true
        case .business, .invalidEnvelope, .invalidURL, .invalidBodyEncoding: return false
        }
    }
}
