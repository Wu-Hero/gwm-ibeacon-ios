import Foundation
import GWMCore

public enum DiagnosticInterface: String, Codable, Sendable {
    case getLastStatus, statusAuthorization
}

/// Presence describes this response alone. Retained readings would hide partial reports.
public struct StatusDiagnostics: Codable, Sendable, Equatable {
    public enum Platform: String, Codable, Sendable {
        case gtsp = "GTSP", beanTech = "BeanTech", navInfo = "NavInfo", unknown

        init(_ summary: VehicleSummary?) {
            switch summary?.belongPlatform?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
            case "GTSP": self = .gtsp
            case "BEANTECH": self = .beanTech
            case "NAVINFO": self = .navInfo
            default: self = .unknown
            }
        }
    }

    public enum Age: String, Codable, Sendable {
        case missing, future, underOneMinute, oneToFiveMinutes, fiveToSixtyMinutes, hourOrMore

        init(_ stamp: Int64?, nowMs: Int64) {
            guard let stamp, stamp > 0 else { self = .missing; return }
            guard stamp <= nowMs else { self = .future; return }
            switch nowMs - stamp {
            case ..<60_000: self = .underOneMinute
            case ..<ProjectionBuilder.freshnessMs: self = .oneToFiveMinutes
            case ..<3_600_000: self = .fiveToSixtyMinutes
            default: self = .hourOrMore
            }
        }
    }

    public enum Field: String, CaseIterable, Codable, Sendable {
        case mileage, electricRange, fuelRange, battery, fuelLevel, cabinTemperature
        case lock, trunk, sentinel, engine, airConditioner, frontDefrost, rearDefrost

        static func present(in sample: VehicleSnapshot) -> [Self] {
            allCases.filter { field in
                switch field {
                case .mileage: sample.mileageKm != nil
                case .electricRange: sample.evRangeKm != nil
                case .fuelRange: sample.fuelRangeKm != nil
                case .battery: sample.batteryPercent != nil
                case .fuelLevel: sample.fuelLiters != nil
                case .cabinTemperature: sample.cabinTemperatureC != nil
                case .lock: sample.locked != nil
                case .trunk: sample.trunkOpen != nil
                case .sentinel: sample.sentinelOn != nil
                case .engine: sample.engineRunning != nil
                case .airConditioner: sample.comfort?[.airConditioner] != nil
                case .frontDefrost: sample.comfort?[.frontDefrost] != nil
                case .rearDefrost: sample.comfort?[.rearDefrost] != nil
                }
            }
        }
    }

    public enum Outcome: String, Codable, Sendable {
        case ok, partial, repeated, older, stale
        case missingStatus, missingTime, future, invalidResponse
        case transportError, httpError, rateLimited, sessionExpired, authorizationFailed, businessRefused, unavailable

        var isFailure: Bool {
            switch self {
            case .ok, .partial, .repeated, .older, .stale: false
            default: true
            }
        }
    }

    public let outcome: Outcome
    public let platform: Platform
    public let age: Age
    public let present: [Field]?

    var hasNewSample: Bool { outcome == .ok || outcome == .partial || outcome == .stale }
}

enum StatusTrigger: String, Sendable {
    case initial, manual, automatic, widgetTimeline
}

/// Equality deliberately excludes clock ticks, identities, measurement values and server text.
struct StatusReport: Equatable, Sendable {
    let interface: DiagnosticInterface
    let details: StatusDiagnostics
    let code: String?
    let http: Int?

    init(_ response: VehicleStatusParseResult, previous: Int64?, platform: StatusDiagnostics.Platform, nowMs: Int64) {
        let sample = response.snapshot
        let fields = sample.map { StatusDiagnostics.Field.present(in: $0) }
        let age = StatusDiagnostics.Age(sample?.capturedAtMs, nowMs: nowMs)
        let outcome: StatusDiagnostics.Outcome
        if let sample {
            if let stamp = sample.capturedAtMs, stamp > 0 {
                // A bare timestamp must not advance the last observation. Single-field
                // reports may contain measurements deliberately absent from diagnostics.
                if stamp > nowMs { outcome = .future }
                else if sample == VehicleSnapshot(capturedAtMs: stamp) { outcome = .missingStatus }
                else if let previous, stamp < previous { outcome = .older }
                else if let previous, stamp == previous { outcome = .repeated }
                else if !ProjectionBuilder.fresh(stamp, at: nowMs) { outcome = .stale }
                else { outcome = fields?.count == StatusDiagnostics.Field.allCases.count ? .ok : .partial }
            } else {
                outcome = .missingTime
            }
        } else {
            outcome = response.issue == "vehicle-mismatch" ? .invalidResponse : .missingStatus
        }
        self.interface = .getLastStatus
        self.details = .init(outcome: outcome, platform: platform, age: age, present: fields)
        self.code = Self.validCode(response.code)
        self.http = nil
    }

    init(error: any Error, platform: StatusDiagnostics.Platform = .unknown,
         interface: DiagnosticInterface = .getLastStatus) {
        var code: String?
        var http: Int?
        let outcome: StatusDiagnostics.Outcome
        switch error {
        case let VehicleStatusFailure.upstream(.business(value, _)):
            code = Self.validCode(value)
            outcome = code == "401" || code == "UNAUTHORIZED" ? .sessionExpired : .businessRefused
        case let VehicleStatusFailure.upstream(.httpStatus(status)):
            http = status
            switch status {
            case 401: outcome = .sessionExpired
            case 403: outcome = .authorizationFailed
            case 429: outcome = .rateLimited
            default: outcome = .httpError
            }
        case VehicleStatusFailure.upstream(.transport), is HTTPTransportError, is URLError:
            outcome = .transportError
        case is VehicleStatusFailure, VehicleServiceFailure.invalidStatus:
            outcome = .invalidResponse
        case let SessionRefreshFailure.rejected(value, _):
            code = Self.validCode(value)
            outcome = .sessionExpired
        case SessionIdentityFailure.notSignedIn, SessionRefreshFailure.notSignedIn,
             SessionRefreshFailure.missingCredential, VehicleServiceFailure.credentialUnavailable:
            outcome = .sessionExpired
        case is SessionRefreshFailure, VehicleServiceFailure.renewalBlocked:
            outcome = .authorizationFailed
        default: outcome = .unavailable
        }
        self.interface = interface
        self.details = .init(outcome: outcome, platform: platform, age: .missing, present: nil)
        self.code = code
        self.http = http
    }

    static func validCode(_ value: String?) -> String? {
        guard let value else { return nil }
        if value == "UNAUTHORIZED" { return value }
        guard (1...6).contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return value
    }

    func shouldRecord(trigger: StatusTrigger, previous: Self?) -> Bool {
        trigger != .automatic || details.outcome.isFailure || details.hasNewSample || previous != self
    }
}

/// Joined and cached reads have no new response to log. Keep the original errors for callers.
struct StatusReadResult: Sendable {
    let projection: WidgetProjection?
    let report: StatusReport?
    let failure: (any Error)?

    init(projection: WidgetProjection?, report: StatusReport? = nil, failure: (any Error)? = nil) {
        self.projection = projection
        self.report = report
        self.failure = failure
    }

    func value() throws -> WidgetProjection {
        if let failure { throw failure }
        guard let projection else { throw VehicleServiceFailure.invalidStatus }
        return projection
    }
}
