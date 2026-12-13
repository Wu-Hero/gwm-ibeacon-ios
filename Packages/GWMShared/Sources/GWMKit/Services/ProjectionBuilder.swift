import Foundation
import GWMCore

/// Only measured fields live in the ledger's observation. Presentation is derived
/// afresh, so losing a cache write cannot turn a target into vehicle evidence.
enum ProjectionBuilder {
    static func merge(
        _ sample: VehicleSnapshot, into ledger: inout CommandLedger, identity: ProjectionIdentity, nowMs: Int64
    ) {
        var value = ledger.observed ?? WidgetProjection(
            version: 0, generatedAtMs: nowMs, identity: identity, stale: true
        )
        value.lastFetchAtMs = max(value.lastFetchAtMs ?? 0, nowMs)
        guard let captured = sample.capturedAtMs, captured > 0, captured <= nowMs,
              captured >= (value.sampleAtMs ?? 0) else {
            // An invalid or older response cannot invalidate a newer, trusted observation.
            if value.sampleAtMs == nil { value.stale = true }
            ledger.observed = value
            return
        }
        value.sampleAtMs = captured
        value.stale = false
        if let locked = sample.locked, captured > (value.lockSampleAtMs ?? 0) {
            value.locked = locked
            value.lockSampleAtMs = captured
        }
        if let trunkOpen = sample.trunkOpen, captured > (value.trunkSampleAtMs ?? 0) {
            value.trunkOpen = trunkOpen
            value.trunkSampleAtMs = captured
        }
        value.sentinelOn = sample.sentinelOn ?? value.sentinelOn
        value.evRangeKm = sample.evRangeKm ?? value.evRangeKm
        value.fuelLiters = sample.fuelLiters ?? value.fuelLiters
        value.batteryPercent = sample.batteryPercent ?? value.batteryPercent
        value.tireNormal = sample.tires?.allNormal ?? value.tireNormal
        value.windowsClosed = sample.windowsClosed ?? value.windowsClosed
        ledger.observed = value
    }

    static func build(_ ledger: CommandLedger, nowMs: Int64) -> WidgetProjection? {
        guard let identity = ledger.identity else { return nil }
        let door = ledger.entries.last { $0.resource == .locked }
        let trunk = ledger.entries.last { $0.resource == .trunkOpen }
        guard ledger.observed != nil || door != nil || trunk != nil else { return nil }
        var value = ledger.observed ?? WidgetProjection(
            version: 0, generatedAtMs: nowMs, identity: identity, stale: true
        )
        value.version = ledger.version
        value.generatedAtMs = nowMs
        value.nextConfirmationAtMs = ledger.entries.filter(\.isOpen).compactMap(\.confirmDueAtMs).min()
        value.doorControl = control(door, target: door?.target?.locked, observationMs: value.lockSampleAtMs)
        value.trunkControl = control(trunk, target: trunk?.target?.trunkOpen, observationMs: value.trunkSampleAtMs)
        return value
    }

    private static func control(
        _ entry: CommandLedgerEntry?, target: Bool?, observationMs: Int64?
    ) -> WidgetProjection.Control? {
        guard let entry, let deadline = entry.deadlineMs else { return nil }
        let showTarget = entry.isOpen && (entry.phase == .sending || entry.phase == .accepted)
            && !entry.hasNewEvidence(at: observationMs)
        return .init(id: entry.id, phase: entry.phase, deadlineMs: deadline, optimisticValue: showTarget ? target : nil)
    }
}
