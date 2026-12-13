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
                if entry.target == nil { entry.settledAtMs = nowMs }
            }
            ledger.entries[index] = entry
        }
    }

    func observe(_ sample: VehicleSnapshot, identity: ProjectionIdentity) throws -> WidgetProjection {
        let now = clock().gwmMilliseconds
        let (_, projection) = try ledger.updateAndProject(identity: identity, nowMs: now) { state, _ in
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
                case .stateless, .sentinelOn: continue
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
        let headers: SessionHeaders
        let vin: String
        let entries: [CommandLedgerEntry]
        let timeout: TimeInterval
    }

    /// Consume all due markers in one commit before doing one bounded GET. If
    /// interrupted, subsequent normal status reads can still settle the records.
    func read(identity: ProjectionIdentity) async throws -> WidgetProjection? {
        try Task.checkCancellation()
        let instant = clock()
        let now = instant.gwmMilliseconds
        let (claim, cached) = try ledger.updateAndProject(identity: identity, nowMs: now) { state, session -> Readback? in
            guard let vin = identity.vin, (session.accessTokenRemaining(now: instant) ?? 0) > 0 else { return nil }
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
            guard !due.isEmpty else { return nil }
            return Readback(
                headers: SessionHeaders(accessToken: session.accessToken, vin: vin), vin: vin,
                entries: due, timeout: TimeInterval(budget) / 1000
            )
        }
        guard let claim else { return cached }
        for entry in claim.entries { ledger.log(entry, event: .readStarted, nowMs: now) }
        let service = VehicleStatusService(gateway: gateway, policy: .init(maxAttempts: 1))
        let sample: VehicleSnapshot?
        do {
            let result = try await service.fetchStatus(vin: claim.vin, session: claim.headers, timeout: claim.timeout)
            sample = result.snapshot
        } catch is VehicleStatusFailure {
            sample = nil
        }
        for entry in claim.entries {
            ledger.log(entry, event: sample == nil ? .readFailed : .readReturned, nowMs: clock().gwmMilliseconds)
        }
        // Preserve evidence that arrived during cancellation, even if this caller goes away.
        if let sample {
            let projection = try observe(sample, identity: identity)
            try Task.checkCancellation()
            return projection
        }
        try Task.checkCancellation()
        return try ledger.projection(identity: identity, nowMs: clock().gwmMilliseconds)
    }
}
