import Foundation
import GWMCore

extension CommandLedgerEntry {
    func hasNewEvidence(at captured: Int64?) -> Bool {
        guard let captured, let sentAtMs else { return false }
        return captured > sentAtMs && captured > (baselineAtMs ?? 0)
    }
}

struct CommandReconciler: Sendable {
    static let delayMs: Int64 = 3_000
    static let requestTimeoutMs: Int64 = 8_000
    let ledger: CommandLedgerStore
    let gateway: GatewayClient
    let clock: @Sendable () -> Date

    /// Called in the ledger transaction before admitting a command or processing
    /// a late response. Terminal records cannot be re-opened by another process.
    static func advance(_ ledger: inout CommandLedger, nowMs: Int64) {
        for index in ledger.entries.indices {
            var entry = ledger.entries[index]
            guard entry.isOpen, let deadline = entry.deadlineMs else { continue }
            if nowMs >= deadline {
                if entry.sentAtMs == nil { entry.phase = .cancelled }
                else { entry.phase = entry.target == nil ? .unknown : .unconfirmed }
                entry.settledAtMs = deadline
                entry.confirmDueAtMs = nil
            } else if entry.phase == .sending, let sent = entry.sentAtMs, sent <= nowMs - requestTimeoutMs {
                // Transport may have completed before process death or receipt write failure.
                entry.phase = .unknown
                if entry.resource == .stateless { entry.settledAtMs = nowMs }
            }
            ledger.entries[index] = entry
        }
    }

    func observe(_ sample: VehicleSnapshot, identity: ProjectionIdentity, lease: StatusReadLease? = nil) throws -> WidgetProjection {
        let now = clock().gwmMilliseconds
        let (_, projection) = try ledger.updateAndProject(identity: identity, nowMs: now) { state, _ in
            if let lease {
                guard state.lastRead == lease, now <= lease.expiresAtMs else { throw SessionIdentityFailure.stale }
                state.lastRead = nil
            }
            ProjectionBuilder.merge(sample, into: &state, identity: identity, nowMs: now)
            guard let measured = state.observed, !measured.stale,
                  let captured = sample.capturedAtMs, captured <= now, captured == measured.sampleAtMs else { return }
            for index in state.entries.indices {
                var entry = state.entries[index]
                guard entry.isOpen, let target = entry.target else { continue }
                switch entry.resource {
                case .locked:
                    guard let locked = sample.locked, locked == target.locked, locked == measured.locked,
                          sample.capturedAtMs == measured.lockSampleAtMs,
                          entry.hasNewEvidence(at: measured.lockSampleAtMs) else { continue }
                case .trunkOpen:
                    guard let open = sample.trunkOpen, open == target.trunkOpen, open == measured.trunkOpen,
                          sample.capturedAtMs == measured.trunkSampleAtMs,
                          entry.hasNewEvidence(at: measured.trunkSampleAtMs) else { continue }
                case .sentinelOn:
                    guard let on = sample.sentinelOn, on == target.sentinelOn, on == measured.sentinelOn,
                          sample.capturedAtMs == measured.sentinelSampleAtMs,
                          entry.hasNewEvidence(at: measured.sentinelSampleAtMs) else { continue }
                case .stateless: continue
                case .airConditioner, .cabinClean, .purifier, .steeringHeat, .defrost,
                     .leftFrontSeat, .rightFrontSeat, .leftBackSeat, .rightBackSeat,
                     .leftFrontWindow, .rightFrontWindow, .leftBackWindow, .rightBackWindow, .windowPair:
                    guard entry.hasNewEvidence(at: captured), let expected = target.comfort,
                          expected.matches(sample.comfort, measured: measured.comfort, captured: captured)
                    else { continue }
                }
                entry.phase = .confirmed
                entry.settledAtMs = now
                entry.confirmDueAtMs = nil
                state.entries[index] = entry
            }
        }
        guard let projection else { throw VehicleServiceFailure.invalidStatus }
        return projection
    }

    private struct Readback {
        let lease: StatusReadLease
        let headers: SessionHeaders
        let vin: String
        let entries: [CommandLedgerEntry]
        let timeout: TimeInterval
        let previousSample: Int64?
        let platform: StatusDiagnostics.Platform
    }

    private enum Admission {
        case cached
        case join(StatusReadLease)
        case owner(Readback)
    }

    /// Normal refresh and due confirmations share one in-flight GET across both processes.
    func read(identity: ProjectionIdentity, foreground: Bool = false) async throws -> WidgetProjection? {
        let result = try await readStatus(identity: identity, trigger: foreground ? .manual : nil)
        if foreground, let failure = result.failure { throw failure }
        return result.projection
    }

    func readStatus(identity: ProjectionIdentity, trigger: StatusTrigger?,
                    previous: StatusReport? = nil) async throws -> StatusReadResult {
        let foreground = trigger != nil
        try Task.checkCancellation()
        let instant = clock()
        let now = instant.gwmMilliseconds
        let (claim, cached) = try ledger.updateAndProject(identity: identity, nowMs: now) { state, session -> Admission in
            guard let vin = identity.vin, (session.accessTokenRemaining(now: instant) ?? 0) > 0 else {
                if foreground { throw VehicleServiceFailure.credentialUnavailable }
                return .cached
            }
            if let other = state.lastRead, other.expiresAtMs > now,
               other.expiresAtMs <= now + Self.requestTimeoutMs {
                return foreground ? .join(other) : .cached
            }
            var due: [CommandLedgerEntry] = []
            var budget = Self.requestTimeoutMs
            for index in state.entries.indices {
                let entry = state.entries[index]
                guard entry.isOpen, entry.target != nil, entry.sentAtMs != nil,
                      let when = entry.confirmDueAtMs, when <= now,
                      let deadline = entry.deadlineMs, deadline > now else { continue }
                state.entries[index].confirmDueAtMs = nil
                due.append(entry)
                budget = min(budget, deadline - now)
            }
            guard foreground || !due.isEmpty else { return .cached }
            let lease = StatusReadLease(id: UUID(), expiresAtMs: now + budget)
            state.lastRead = lease
            return .owner(Readback(lease: lease, headers: SessionHeaders(accessToken: session.accessToken, vin: vin),
                                   vin: vin, entries: due, timeout: TimeInterval(budget) / 1000,
                                   previousSample: state.observed?.sampleAtMs, platform: .init(state.summary)))
        }
        switch claim {
        case .cached: return .init(projection: cached)
        case let .join(lease): return .init(projection: try await joinedResult(for: lease, identity: identity))
        case let .owner(read):
            for entry in read.entries { ledger.log(entry, event: .readStarted, nowMs: now) }
            let service = VehicleStatusService(gateway: gateway, policy: .init(maxAttempts: 1))
            let sample: VehicleSnapshot?
            let report: StatusReport
            let failure: (any Error)?
            do {
                let result = try await service.fetchStatus(vin: read.vin, session: read.headers, timeout: read.timeout)
                sample = result.snapshot
                report = StatusReport(result, previous: read.previousSample, platform: read.platform,
                                      nowMs: clock().gwmMilliseconds)
                failure = nil
            } catch {
                sample = nil
                report = StatusReport(error: error, platform: read.platform)
                failure = error
            }
            guard let sample, !report.details.outcome.isFailure else {
                let end = clock().gwmMilliseconds
                let (owned, fallback) = try ledger.updateAndProject(identity: identity, nowMs: end) { state, _ in
                    guard state.lastRead == read.lease else { return false }
                    state.lastRead = nil
                    if !Task.isCancelled { state.refreshFailed = true }
                    return true
                }
                // Due confirmations already have one event per operation. Do not add a second event for them.
                for entry in read.entries {
                    ledger.log(entry, event: .readFailed, nowMs: end, status: foreground ? nil : report)
                }
                try Task.checkCancellation()
                if owned, let trigger { ledger.log(report, trigger: trigger, nowMs: end) }
                return .init(projection: fallback, report: report, failure: failure ?? VehicleServiceFailure.invalidStatus)
            }
            for entry in read.entries {
                ledger.log(entry, event: .readReturned, nowMs: clock().gwmMilliseconds, status: foreground ? nil : report)
            }
            // Persist returned evidence even if the system cancelled the extension meanwhile.
            let projection = try observe(sample, identity: identity, lease: read.lease)
            if let trigger, report.shouldRecord(trigger: trigger, previous: previous) {
                ledger.log(report, trigger: trigger, nowMs: clock().gwmMilliseconds)
            }
            try Task.checkCancellation()
            return .init(projection: projection, report: report)
        }
    }

    private func joinedResult(for lease: StatusReadLease, identity: ProjectionIdentity) async throws -> WidgetProjection? {
        let limit = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < limit && clock().gwmMilliseconds < lease.expiresAtMs {
            try Task.checkCancellation()
            let state = try ledger.load()
            guard state.identity == identity else { throw SessionIdentityFailure.stale }
            if state.lastRead != lease {
                guard state.refreshFailed != true else { throw VehicleServiceFailure.invalidStatus }
                return ProjectionBuilder.build(state, nowMs: clock().gwmMilliseconds)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw VehicleServiceFailure.invalidStatus
    }
}

struct StatusReadLease: Codable, Equatable, Sendable {
    let id: UUID
    let expiresAtMs: Int64
}
