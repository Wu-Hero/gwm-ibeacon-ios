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
    static let timelineIntervalMs: Int64 = 15 * 60 * 1000
    let ledger: CommandLedgerStore
    let gateway: GatewayClient
    let clock: @Sendable () -> Date

    /// Called in the ledger transaction before admitting a command or processing
    /// a late response. Terminal records cannot be re-opened by another process.
    static func advance(_ ledger: inout CommandLedger, nowMs: Int64) {
        for index in ledger.entries.indices {
            var entry = ledger.entries[index]
            guard entry.isOpen, let deadline = entry.deadlineMs else { continue }
            // Only an unsent reservation from the retired sender can be released early.
            let abandoned = entry.hasRetiredSource && entry.resource == .locked
                && (entry.command == VehicleCommand.lock.rawValue || entry.command == VehicleCommand.unlock.rawValue)
                && entry.phase == .pending && entry.sentAtMs == nil && entry.receiptAtMs == nil
            if nowMs >= deadline || abandoned {
                if entry.sentAtMs == nil { entry.phase = .cancelled }
                else { entry.phase = entry.target == nil ? .unknown : .unconfirmed }
                entry.settledAtMs = min(nowMs, deadline)
                entry.confirmDueAtMs = nil
            } else if entry.phase == .sending, let sent = entry.sentAtMs, sent <= nowMs - requestTimeoutMs {
                // Transport may have completed before process death or receipt write failure.
                entry.phase = .unknown
                if entry.resource == .stateless { entry.settledAtMs = nowMs }
            }
            ledger.entries[index] = entry
        }
    }

    func observe(_ sample: VehicleSnapshot, identity: ProjectionIdentity) throws -> WidgetProjection {
        let now = clock().gwmMilliseconds
        let (_, projection) = try ledger.updateAndProject(identity: identity, nowMs: now) { state, _ in
            Self.merge(sample, into: &state, identity: identity, now: now)
        }
        guard let projection else { throw VehicleServiceFailure.invalidStatus }
        return projection
    }

    private static func merge(_ sample: VehicleSnapshot, into state: inout CommandLedger,
                              identity: ProjectionIdentity, now: Int64) {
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

    private struct Readback {
        let lease: StatusReadLease
        let headers: SessionHeaders
        let vin: String
        let entries: [CommandLedgerEntry]
        let deviceID: String
        let previousAttempt: Int64?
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
                    previous: StatusReport? = nil, deadlineMs: Int64? = nil) async throws -> StatusReadResult {
        let timeline = trigger == .widgetTimeline
        let foreground = trigger != nil && !timeline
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
            var budget = min(now + Self.requestTimeoutMs, deadlineMs ?? .max) - now
            guard budget > 0 else { return .cached }
            for index in state.entries.indices {
                let entry = state.entries[index]
                guard entry.isOpen, entry.target != nil, entry.sentAtMs != nil,
                      let when = entry.confirmDueAtMs, when <= now,
                      let deadline = entry.deadlineMs, deadline > now else { continue }
                state.entries[index].confirmDueAtMs = nil
                due.append(entry)
                budget = min(budget, deadline - now)
            }
            if !foreground && due.isEmpty {
                guard timeline else { return .cached }
                // Do not start a routine GET while a targeted confirmation is about to become due.
                if state.entries.contains(where: { $0.isOpen && $0.confirmDueAtMs != nil }) { return .cached }
                if let last = state.lastStatusAttemptAtMs, last > 0, last <= now,
                   now - last < Self.timelineIntervalMs { return .cached }
            }
            let lease = StatusReadLease(id: UUID(), expiresAtMs: now + budget)
            let previousAttempt = state.lastStatusAttemptAtMs
            state.lastRead = lease
            state.lastStatusAttemptAtMs = now
            return .owner(Readback(lease: lease, headers: SessionHeaders(accessToken: session.accessToken, vin: vin),
                                   vin: vin, entries: due, deviceID: session.deviceId,
                                   previousAttempt: previousAttempt,
                                   previousSample: state.observed?.sampleAtMs, platform: .init(state.summary)))
        }
        switch claim {
        case .cached: return .init(projection: cached)
        case let .join(lease): return .init(projection: try await joinedResult(for: lease, identity: identity))
        case let .owner(read):
            let remaining = read.lease.expiresAtMs - clock().gwmMilliseconds
            guard remaining > 0, !Task.isCancelled else {
                let fallback = try releaseUnused(read, for: identity)
                try Task.checkCancellation()
                if foreground { throw URLError(.timedOut) }
                return .init(projection: fallback)
            }
            let service = VehicleStatusService(gateway: gateway, policy: .init(maxAttempts: 1))
            let sample: VehicleSnapshot?
            let report: StatusReport
            let failure: (any Error)?
            do {
                let result = try await service.fetchStatus(vin: read.vin, session: read.headers,
                                                           timeout: TimeInterval(remaining) / 1000)
                sample = result.snapshot
                report = StatusReport(result, previous: read.previousSample, platform: read.platform,
                                      nowMs: clock().gwmMilliseconds)
                failure = nil
            } catch {
                sample = nil
                report = StatusReport(error: error, platform: read.platform)
                failure = error
            }
            let end = clock().gwmMilliseconds
            let expired = end > read.lease.expiresAtMs
            let finalReport = expired ? StatusReport(error: URLError(.timedOut), platform: read.platform) : report
            for entry in read.entries { ledger.log(entry, event: .readStarted, nowMs: now) }
            let failed = finalReport.details.outcome.isFailure
            // Only one diagnostic carries the GET result, even when it also checks several operations.
            for (index, entry) in read.entries.enumerated() {
                ledger.log(entry, event: failed ? .readFailed : .readReturned, nowMs: end,
                           status: index == 0 ? finalReport : nil, requestedAtMs: now)
            }
            let (owned, projection) = try ledger.updateAndProject(identity: identity, nowMs: end) { state, session in
                guard state.lastRead == read.lease else { return false }
                state.lastRead = nil
                state.lastStatusResultID = read.lease.id
                guard session.accessToken == read.headers.accessToken, session.deviceId == read.deviceID,
                      (session.accessTokenRemaining(now: Date(timeIntervalSince1970: Double(end) / 1000)) ?? 0) > 0 else {
                    state.lastStatusOutcome = .authorizationFailed
                    state.refreshFailed = true
                    return false
                }
                state.lastStatusOutcome = finalReport.details.outcome
                if !failed, let sample {
                    // Persist a valid response even if the extension was cancelled while awaiting it.
                    state.refreshFailed = nil
                    Self.merge(sample, into: &state, identity: identity, now: end)
                } else if !Task.isCancelled {
                    state.refreshFailed = true
                }
                return true
            }
            guard owned else {
                if foreground { throw VehicleServiceFailure.invalidStatus }
                if timeline { VehicleObservationService.notifyChange() }
                return .init(projection: projection)
            }
            if read.entries.isEmpty, let trigger, finalReport.shouldRecord(trigger: trigger, previous: previous) {
                ledger.log(finalReport, trigger: trigger, nowMs: end, requestedAtMs: now)
            }
            if timeline { VehicleObservationService.notifyChange() }
            try Task.checkCancellation()
            if failed {
                return .init(projection: projection, report: finalReport,
                             failure: failure ?? VehicleServiceFailure.invalidStatus)
            }
            return .init(projection: projection, report: finalReport)
        }
    }

    /// Budget exhaustion before transport is neither a query attempt nor a confirmation.
    private func releaseUnused(_ read: Readback, for identity: ProjectionIdentity) throws -> WidgetProjection? {
        let (_, projection) = try ledger.updateAndProject(identity: identity, nowMs: clock().gwmMilliseconds) { state, _ in
            guard state.lastRead == read.lease else { return }
            state.lastRead = nil
            state.lastStatusAttemptAtMs = read.previousAttempt
            for due in read.entries {
                guard let index = state.entries.firstIndex(where: { $0.id == due.id }),
                      state.entries[index].isOpen, state.entries[index].confirmDueAtMs == nil else { continue }
                state.entries[index].confirmDueAtMs = due.confirmDueAtMs
            }
        }
        return projection
    }

    private func joinedResult(for lease: StatusReadLease, identity: ProjectionIdentity) async throws -> WidgetProjection? {
        let limit = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < limit && clock().gwmMilliseconds < lease.expiresAtMs {
            try Task.checkCancellation()
            let state = try ledger.load()
            guard state.identity == identity else { throw SessionIdentityFailure.stale }
            if state.lastRead != lease {
                return try state.joinedProjection(for: lease, nowMs: clock().gwmMilliseconds)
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

extension CommandLedger {
    /// A cached observation is not proof that the request being joined succeeded.
    func joinedProjection(for lease: StatusReadLease, nowMs: Int64) throws -> WidgetProjection? {
        guard lastStatusResultID == lease.id, let outcome = lastStatusOutcome else {
            throw VehicleServiceFailure.invalidStatus
        }
        switch outcome {
        case .rateLimited: throw VehicleStatusFailure.upstream(.httpStatus(429))
        case .authorizationFailed: throw VehicleStatusFailure.upstream(.httpStatus(403))
        case .sessionExpired: throw VehicleStatusFailure.upstream(.httpStatus(401))
        default: if outcome.isFailure { throw VehicleServiceFailure.invalidStatus }
        }
        return ProjectionBuilder.build(self, nowMs: nowMs)
    }
}
