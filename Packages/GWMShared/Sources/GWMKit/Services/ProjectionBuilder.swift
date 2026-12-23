import Foundation
import GWMCore

/// Only measured values go into the observation. Targets are rebuilt from the ledger.
enum ProjectionBuilder {
    static let freshnessMs: Int64 = 300_000

    static func valid(_ stamp: Int64?, at now: Int64) -> Bool {
        guard let stamp else { return false }
        return stamp > 0 && stamp <= now
    }

    static func fresh(_ stamp: Int64?, at now: Int64) -> Bool {
        guard let stamp, valid(stamp, at: now) else { return false }
        return now - stamp < freshnessMs
    }

    static func merge(
        _ sample: VehicleSnapshot, into ledger: inout CommandLedger, identity: ProjectionIdentity, nowMs: Int64
    ) {
        var value = ledger.observed ?? WidgetProjection(
            version: 0, generatedAtMs: nowMs, identity: identity, stale: true
        )
        guard let captured = sample.capturedAtMs, captured > 0, captured <= nowMs,
              captured >= (value.sampleAtMs ?? 0),
              sample != VehicleSnapshot(capturedAtMs: captured) else {
            ledger.observed = value
            return
        }
        // A repeated valid sample is a successful fetch. Discarded samples must not advance this clock.
        value.lastFetchAtMs = max(value.lastFetchAtMs ?? 0, nowMs)
        var full = ledger.snapshot ?? VehicleSnapshot(
            capturedAtMs: value.sampleAtMs, evRangeKm: value.evRangeKm, fuelLiters: value.fuelLiters,
            batteryPercent: value.batteryPercent, locked: value.locked, trunkOpen: value.trunkOpen,
            sentinelOn: value.sentinelOn, windowsClosed: value.windowsClosed, comfort: value.comfort,
            fuelRangeKm: value.fuelRangeKm
        )
        var times = full.sampleTimesMs ?? [:]
        func mergeReading<T>(_ key: String, _ path: WritableKeyPath<VehicleSnapshot, T?>) {
            guard let reading = sample[keyPath: path], captured > (times[key] ?? 0) else { return }
            full[keyPath: path] = reading
            times[key] = captured
        }
        mergeReading("mileage", \.mileageKm)
        mergeReading("range", \.evRangeKm)
        mergeReading("fuelRange", \.fuelRangeKm)
        mergeReading("fuelMileage", \.fuelMileageKm)
        if let running = sample.engineRunning, captured > (times["engine"] ?? 0), running != full.engineRunning {
            times["engineChange"] = captured
        }
        mergeReading("engine", \.engineRunning)
        mergeReading("fuel", \.fuelLiters)
        mergeReading("charge", \.batteryPercent)
        mergeReading("cabin", \.cabinTemperatureC)
        mergeReading("speed", \.speedKmh)
        mergeReading("windows", \.windowsClosed)
        if let sampleComfort = sample.comfort {
            var comfort = full.comfort ?? VehicleComfort()
            comfort.merge(sampleComfort, captured: captured)
            full.comfort = comfort
            value.comfort = comfort
            // A partial update must not leave an older all-closed badge on an open window.
            if sample.windowsClosed == nil, captured > (times["windows"] ?? 0),
               VehicleCorner.allCases.contains(where: { sampleComfort[windowOpen: $0] != nil }) {
                full.windowsClosed = nil
                times["windows"] = nil
            }
        }
        if let tires = sample.tires {
            var readings = full.tires ?? TireReadings()
            func mergeWheel<T>(_ key: String, _ path: WritableKeyPath<TireReadings, T?>) {
                guard let reading = tires[keyPath: path], captured > (times[key] ?? 0) else { return }
                readings[keyPath: path] = reading
                times[key] = captured
            }
            mergeWheel("lfKPa", \.leftFrontKPa)
            mergeWheel("rfKPa", \.rightFrontKPa)
            mergeWheel("lrKPa", \.leftRearKPa)
            mergeWheel("rrKPa", \.rightRearKPa)
            mergeWheel("lfC", \.leftFrontC)
            mergeWheel("rfC", \.rightFrontC)
            mergeWheel("lrC", \.leftRearC)
            mergeWheel("rrC", \.rightRearC)
            if let normal = tires.allNormal, captured > (times["tireStatus"] ?? 0) {
                readings.allNormal = normal
                times["tireStatus"] = captured
            } else if captured > (times["tireStatus"] ?? 0),
                      [tires.leftFrontKPa, tires.rightFrontKPa, tires.leftRearKPa, tires.rightRearKPa].contains(where: { $0 != nil }) {
                // Partial pressure data cannot substantiate an old all-clear. Temperature alone leaves it intact.
                readings.allNormal = nil
                times["tireStatus"] = nil
            }
            full.tires = readings
            value.tireNormal = readings.allNormal
        }
        if sample.gpsEnabled == false, captured >= (times["position"] ?? 0) {
            full.latitude = nil
            full.longitude = nil
            full.gpsEnabled = false
            times["position"] = captured
            value.address = nil
            value.addressLocale = nil
            ledger.addressAnchor = nil
        } else if let point = VehiclePoint(sample), captured > (times["position"] ?? 0) {
            // Before anchors existed, any movement invalidated a saved address. Only a
            // current-datum result can therefore inherit the PREVIOUS fix on upgrade.
            if ledger.addressAnchor == nil, value.resolvedAddress != nil, let old = VehiclePoint(full) {
                ledger.addressAnchor = AddressAnchor(old)
            }
            let moved = ledger.addressAnchor?.point.covers(point) != true
            if moved { ledger.addressAnchor = AddressAnchor(point) }
            if moved || value.resolvedAddress == nil {
                value.address = nil
                value.addressLocale = nil
            }
            full.gpsEnabled = sample.gpsEnabled
            full.latitude = point.latitude
            full.longitude = point.longitude
            times["position"] = captured
        }
        if let locked = sample.locked, captured > (value.lockSampleAtMs ?? 0) {
            value.locked = locked
            value.lockSampleAtMs = captured
        }
        if let open = sample.trunkOpen, captured > (value.trunkSampleAtMs ?? 0) {
            if open != value.trunkOpen { times["trunkChange"] = captured }
            value.trunkOpen = open
            value.trunkSampleAtMs = captured
        }
        if let on = sample.sentinelOn, captured > (value.sentinelSampleAtMs ?? 0) {
            if on != value.sentinelOn { times["sentinelChange"] = captured }
            value.sentinelOn = on
            value.sentinelSampleAtMs = captured
        }
        full.capturedAtMs = captured
        full.locked = value.locked
        full.trunkOpen = value.trunkOpen
        full.sentinelOn = value.sentinelOn
        full.sampleTimesMs = times
        ledger.snapshot = full
        value.sampleAtMs = captured
        value.stale = false
        value.evRangeKm = full.evRangeKm
        value.fuelRangeKm = full.fuelRangeKm
        value.rangeKm = full.totalRangeKm
        value.fuelLiters = full.fuelLiters
        value.batteryPercent = full.batteryPercent
        value.windowsClosed = full.windowsClosed
        ledger.observed = value
        ledger.refreshFailed = nil
    }

    static func build(_ ledger: CommandLedger, nowMs: Int64) -> WidgetProjection? {
        guard let identity = ledger.identity else { return nil }
        let door = ledger.entries.last { $0.resource == .locked }
        let trunk = ledger.entries.last { $0.resource == .trunkOpen }
        let sentinel = ledger.entries.last { $0.resource == .sentinelOn }
        let engine = ledger.acceptedEngine
        guard ledger.observed != nil || ledger.refreshFailed == true || door != nil || trunk != nil || sentinel != nil || engine != nil
                || ledger.entries.contains(where: { $0.isOpen && $0.resource != .stateless }) else { return nil }
        var value = ledger.observed ?? WidgetProjection(
            version: 0, generatedAtMs: nowMs, identity: identity, stale: true
        )
        value.version = ledger.version
        value.generatedAtMs = nowMs
        value.refreshFailed = ledger.refreshFailed
        value.hasPosition = VehiclePoint(ledger.snapshot) != nil
        let times = ledger.snapshot?.sampleTimesMs ?? [:]
        value.windowsSampleAtMs = times["windows"]
        if let latest = value.sampleAtMs {
            // A change timestamp can be much older even for a complete, recent reading.
            value.retainedMetrics = times.contains { key, stamp in
                !key.hasSuffix("Change") && key != "engine" && key != "windows" && stamp < latest
            }
        }
        value.engineRunning = ledger.snapshot?.engineRunning
        value.engineSampleAtMs = ledger.snapshot?.sampleTimesMs?["engine"]
        value.engineTarget = nil
        value.engineStartAcceptedAtMs = engine?.command == VehicleCommand.startEngine.rawValue ? engine?.receiptAtMs : nil
        if let engine, let target = engine.engineTarget(at: nowMs),
           (value.engineSampleAtMs ?? 0) <= max(target.acceptedAtMs, engine.baselineAtMs ?? 0) {
            value.engineTarget = target
        }
        value.stale = value.stale || ledger.refreshFailed == true || !fresh(value.sampleAtMs, at: nowMs)
        value.nextConfirmationAtMs = ledger.entries.filter(\.isOpen).compactMap(\.confirmDueAtMs).min()
        value.doorControl = control(door, target: door?.target?.locked, observationMs: value.lockSampleAtMs)
        value.trunkControl = control(trunk, target: trunk?.target?.trunkOpen, observationMs: value.trunkSampleAtMs)
        value.sentinelControl = control(sentinel, target: sentinel?.target?.sentinelOn, observationMs: value.sentinelSampleAtMs)
        var active: [CommandLedgerEntry.Resource: WidgetProjection.Control] = [:]
        for entry in ledger.entries where entry.isOpen && (entry.deadlineMs ?? 0) > nowMs {
            guard let command = VehicleCommand(rawValue: entry.command), case .comfort = command,
                  let deadline = entry.deadlineMs else { continue }
            active[entry.resource] = WidgetProjection.Control(
                id: entry.id, phase: entry.phase, deadlineMs: deadline, optimisticValue: nil,
                optimisticComfort: showsTarget(entry, nil) ? entry.target?.comfort : nil
            )
        }
        value.comfortControls = active.isEmpty ? nil : active
        return value
    }

    private static func control(
        _ entry: CommandLedgerEntry?, target: Bool?, observationMs: Int64?
    ) -> WidgetProjection.Control? {
        guard let entry, let deadline = entry.deadlineMs else { return nil }
        return .init(id: entry.id, phase: entry.phase, deadlineMs: deadline,
                     optimisticValue: showsTarget(entry, observationMs) ? target : nil)
    }

    /// A pending target drives the button before the gateway answers. Every rejected,
    /// cancelled, unanswered or expired phase falls back to the measured value.
    private static func showsTarget(_ entry: CommandLedgerEntry, _ observationMs: Int64?) -> Bool {
        guard entry.isOpen else { return false }
        switch entry.phase {
        case .pending, .sending, .accepted: return !entry.hasNewEvidence(at: observationMs)
        default: return false
        }
    }
}
