import Foundation
import GWMCore
import XCTest
@testable import GWMKit

extension Fixture {
    /// Decode the original wire format rather than manufacturing a live sender.
    static func storedDoor(_ command: VehicleCommand, source: String = "beacon") throws -> CommandLedgerEntry {
        let stamp = now.gwmMilliseconds
        let data = Data("""
        {"id":"\(UUID().uuidString)","source":"\(source)","resource":"locked","command":"\(command.rawValue)",
         "phase":"pending","target":{"locked":\(command == .lock)},"createdAtMs":\(stamp),"deadlineMs":\(stamp + 60_000)}
        """.utf8)
        var entry = try JSONDecoder().decode(CommandLedgerEntry.self, from: data)
        entry.identity = session().vehicleIdentity
        return entry
    }
}

final class OperationHistoryTests: ServiceTestCase {
    private let now = Fixture.now.gwmMilliseconds

    override func setUpWithError() throws {
        try super.setUpWithError()
        try store.seed(Fixture.session())
    }

    private func runtime() async throws -> VehicleRuntime {
        let config = try RuntimeConfiguration([
            "GWMGroupID": "fixture", "GWMBusinessKey": "test", "GWMBusinessSecret": "test"
        ])
        return try await AppBootstrap.prepare(.app, config: config, db: store.db, transport: MockTransport { _ in
            XCTFail("History must stay local")
            throw CancellationError()
        }, clock: { Fixture.now })
    }

    private func entry(_ id: String, owner: ProjectionIdentity?, age: Int64 = 0) -> CommandLedgerEntry {
        var entry = CommandLedgerEntry(id: id, resource: .stateless, command: VehicleCommand.find.rawValue,
                                       phase: .accepted, createdAtMs: now - age, settledAtMs: now - age)
        entry.identity = owner
        entry.source = .app
        entry.deadlineMs = entry.createdAtMs + 60_000
        return entry
    }

    func testOnlyUnsentRetiredDoorReservationsAreReleasedEarly() throws {
        XCTAssertNil(CommandLedgerEntry.Source(rawValue: "beacon"))
        XCTAssertThrowsError(try Fixture.storedDoor(.lock, source: "invalid"))
        var missing = try Fixture.storedDoor(.unlock)
        missing.source = nil
        var sent = try Fixture.storedDoor(.lock)
        sent.sentAtMs = now
        var received = try Fixture.storedDoor(.unlock)
        received.receiptAtMs = now
        var unrelated = try Fixture.storedDoor(.lock)
        unrelated.resource = .trunkOpen
        let unchanged = [try Fixture.storedDoor(.lock, source: "app"), try Fixture.storedDoor(.unlock, source: "widget"),
                         missing, sent, received, unrelated]
        var state = CommandLedger(identity: missing.identity, lastStartMs: now)
        state.entries = [try Fixture.storedDoor(.lock), try Fixture.storedDoor(.unlock)] + unchanged
        try store.db.save(state, to: CommandLedgerStore.fileName)
        var loaded = try ledger.load()
        XCTAssertEqual(loaded, state)
        CommandReconciler.advance(&loaded, nowMs: now + 500)
        XCTAssertEqual(loaded.lastStartMs, now)
        for entry in loaded.entries.prefix(2) {
            XCTAssertEqual(entry.phase, .cancelled)
            XCTAssertEqual(entry.settledAtMs, now + 500)
            XCTAssertNil(entry.confirmDueAtMs)
            XCTAssertNil(entry.source)
        }
        XCTAssertEqual(Array(loaded.entries.dropFirst(2)), unchanged)
    }

    func testMixedLedgerAndIndependentHistoryKeepResultsWithoutAttributingRetiredActionsToUsers() async throws {
        let owner = try XCTUnwrap(store.load()?.vehicleIdentity)
        let manual = entry("manual", owner: owner)
        var widget = entry("widget", owner: owner)
        widget.source = .widget
        var past = try Fixture.storedDoor(.lock)
        past.createdAtMs = now - 10_000
        past.deadlineMs = past.createdAtMs + 60_000
        past.sentAtMs = now - 9_000
        past.receiptAtMs = now - 8_000
        past.settledAtMs = now - 5_000
        past.phase = .confirmed
        let queued = try Fixture.storedDoor(.unlock)
        var state = CommandLedger(identity: owner)
        state.entries = [manual, widget, past, queued]
        try store.db.save(state, to: CommandLedgerStore.fileName)
        let app = try await runtime()
        let screen = try await app.observations.current()
        XCTAssertEqual(screen.recent.map(\.source), [.widget, .app])
        XCTAssertEqual(screen.projection?.doorControl?.phase, .cancelled)
        XCTAssertNil(screen.projection?.displayLocked())

        // The history archive must remain readable even after the live ledger is gone.
        try store.db.remove(CommandLedgerStore.fileName)
        let page = try await app.history(for: owner)
        XCTAssertEqual(page.records.count, 4)
        let completed = try XCTUnwrap(page.records.first { $0.id == past.id })
        XCTAssertNil(completed.source)
        XCTAssertEqual(completed.command, .lock)
        XCTAssertEqual(completed.phase, .confirmed)
        XCTAssertEqual(completed.sentAtMs, past.sentAtMs)
        XCTAssertEqual(completed.receiptAtMs, past.receiptAtMs)
        XCTAssertEqual(completed.settledAtMs, past.settledAtMs)
        let cancelled = try XCTUnwrap(page.records.first { $0.id == queued.id })
        XCTAssertNil(cancelled.source)
        XCTAssertEqual(cancelled.phase, .cancelled)
        let appOnly = try await app.history(for: owner, source: .app)
        let widgetOnly = try await app.history(for: owner, source: .widget)
        XCTAssertEqual(appOnly.records.map(\.id), [manual.id])
        XCTAssertEqual(widgetOnly.records.map(\.id), [widget.id])
    }

    func testLedgerChangesReplaceOneIDAndOlderCommitCannotRegressResult() async throws {
        let app = try await runtime()
        let owner = try XCTUnwrap(store.load()?.vehicleIdentity)
        let id = UUID().uuidString
        var saved = entry(id, owner: owner)
        saved.phase = .pending
        saved.settledAtMs = nil
        try ledger.update(identity: owner, nowMs: now) { state, _ in state.entries.append(saved) }
        let older = try ledger.load()
        let initial = try await app.history(for: owner)
        XCTAssertEqual(initial.records.first?.phase, .pending)
        try ledger.update(identity: owner, nowMs: now) { state, _ in
            state.entries[0].phase = .rejected
            state.entries[0].sentAtMs = now
            state.entries[0].receiptAtMs = now
            state.entries[0].settledAtMs = now
        }
        try OperationHistoryStore(layout: layout, identity: owner).record(older)
        try store.db.remove(CommandLedgerStore.fileName)
        let result = try await app.history(for: owner)
        XCTAssertEqual(result.records.map(\.id), [id])
        XCTAssertEqual(result.records.first?.phase, .rejected)
        XCTAssertEqual(result.records.first?.receiptAtMs, now)
    }

    func testObservationBackfillsAttributableEntriesBeforeSwitchAndRelogin() async throws {
        let app = try await runtime()
        let owner = try XCTUnwrap(store.load()?.vehicleIdentity)
        var other = owner
        other.ssoId = "different-account"
        var retained = CommandLedger(identity: owner)
        var legacy = entry("retained", owner: owner)
        legacy.source = nil
        legacy.deadlineMs = nil
        retained.entries = [legacy, entry("unowned", owner: nil), entry("other", owner: other)]
        try store.db.save(retained, to: CommandLedgerStore.fileName)
        let screen = try await app.observations.current()
        XCTAssertTrue(screen.recent.isEmpty)
        try store.db.remove(CommandLedgerStore.fileName)
        try store.seed(Fixture.session(epoch: "switched", vin: Fixture.otherVIN))
        let switched = try XCTUnwrap(store.load()?.vehicleIdentity)
        let otherCar = try await app.history(for: switched)
        XCTAssertTrue(otherCar.records.isEmpty)
        var account = Fixture.session(epoch: "second-account")
        account.ssoId = other.ssoId
        try store.seed(account)
        let otherAccount = try await app.history(for: XCTUnwrap(account.vehicleIdentity))
        XCTAssertTrue(otherAccount.records.isEmpty)
        try store.seed(Fixture.session(epoch: "reopened"))
        do {
            _ = try await app.history(for: owner)
            XCTFail("An old session must not read a new login")
        } catch SessionIdentityFailure.stale {}
        do {
            try await app.clearHistory(for: owner)
            XCTFail("An old session must not clear a new login")
        } catch SessionIdentityFailure.stale {}
        let restored = try await app.history(for: XCTUnwrap(store.load()?.vehicleIdentity))
        XCTAssertEqual(restored.records.map(\.id), [legacy.id])
        XCTAssertNil(restored.records.first?.source)
        XCTAssertEqual(restored.records.first?.command, .find)
        let directory = layout.directory("history")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "json" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for field in [Fixture.vin, "ssoId", "identityEpoch", "accessToken"] {
                XCTAssertFalse(text.contains(field))
                XCTAssertFalse(file.lastPathComponent.contains(field))
            }
        }
    }

    func testFirstWritePreservesOwnedLegacyRecordOutsideTheSendWindow() async throws {
        let app = try await runtime()
        let owner = try XCTUnwrap(store.load()?.vehicleIdentity)
        var retained = CommandLedger(identity: owner)
        var legacy = entry("owned-legacy", owner: owner)
        legacy.deadlineMs = nil
        retained.entries = [legacy]
        try store.db.save(retained, to: CommandLedgerStore.fileName)
        try ledger.update(identity: owner, nowMs: now) { state, _ in
            XCTAssertTrue(state.entries.isEmpty)
            state.refreshFailed = true
        }
        XCTAssertTrue(try ledger.load().entries.isEmpty)
        let page = try await app.history(for: owner)
        XCTAssertEqual(page.records.map(\.id), [legacy.id])
    }

    func testHistoryOutlivesLedgerTrimAndSupportsStableCursorAndFilters() async throws {
        let app = try await runtime()
        let owner = try XCTUnwrap(store.load()?.vehicleIdentity)
        let records = (0..<56).map { index in
            var record = entry("operation-\(index)", owner: owner, age: 90_000)
            if index.isMultiple(of: 2) { record.source = .widget }
            if index.isMultiple(of: 3) { record.phase = .rejected }
            return record
        }
        try ledger.update(identity: owner, nowMs: now) { state, _ in state.entries = records }
        XCTAssertEqual(try ledger.load().entries.count, 50)
        let first = try await app.history(for: owner, limit: 20)
        XCTAssertTrue(first.hasMore)
        XCTAssertEqual(first.records.count, 20)
        try ledger.update(identity: owner, nowMs: now) { state, _ in state.entries.append(entry("newer", owner: owner)) }
        let second = try await app.history(for: owner, before: first.records.last, limit: 50)
        XCTAssertFalse(second.hasMore)
        XCTAssertEqual((first.records + second.records).map(\.id), records.map(\.id).sorted(by: >))
        let subset = try await app.history(for: owner, source: .widget, phase: .rejected)
        XCTAssertEqual(subset.records.count, 10)
        XCTAssertTrue(subset.records.allSatisfy { $0.source == .widget && $0.phase == .rejected })
        try await app.clearHistory(for: owner)
        var delayed = CommandLedger(identity: owner)
        delayed.entries = records
        delayed.version = 1
        try OperationHistoryStore(layout: layout, identity: owner).record(delayed)
        let cleared = try await app.history(for: owner)
        XCTAssertTrue(cleared.records.isEmpty)
    }

    func testQueryAndClearNeverTouchLedgerOrReimportClearedIDs() async throws {
        let app = try await runtime()
        let owner = try XCTUnwrap(store.load()?.vehicleIdentity)
        var past = entry("past", owner: owner, age: 61_000)
        past.settledAtMs = nil
        past.phase = .pending
        var retained = CommandLedger(identity: owner, lastStartMs: now)
        retained.entries = [past, entry("old", owner: owner)]
        try store.db.save(retained, to: CommandLedgerStore.fileName)
        let before = try Data(contentsOf: layout.url(CommandLedgerStore.fileName))
        let expired = try await app.history(for: owner, phase: .cancelled)
        XCTAssertEqual(expired.records.map(\.id), [past.id])
        try await app.clearHistory(for: owner)
        let cleared = try await app.history(for: owner)
        XCTAssertTrue(cleared.records.isEmpty)
        XCTAssertEqual(try Data(contentsOf: layout.url(CommandLedgerStore.fileName)), before)
        try ledger.update(identity: owner, nowMs: now) { state, _ in state.entries.append(entry("fresh", owner: owner)) }
        let latest = try await app.history(for: owner)
        XCTAssertEqual(latest.records.map(\.id), ["fresh"])
        XCTAssertEqual(try ledger.load().lastStartMs, now)
    }

    func testUnavailableHistoryDoesNotChangeDispatchAndLaterQueryRepairsIt() async throws {
        let app = try await runtime()
        let action = try operation(.find)
        let mock = MockTransport { _ in (200, #"{"code":0}"#) }
        try Data("unavailable".utf8).write(to: layout.url("history"))
        let result = try await makeExecutor(mock).execute(action)
        XCTAssertEqual(result.status, .accepted)
        XCTAssertEqual(try ledger.load().entries.first?.phase, .accepted)
        let count = await mock.count()
        XCTAssertEqual(count, 1)
        try FileManager.default.removeItem(at: layout.url("history"))
        let restored = try await app.history(for: action.identity)
        XCTAssertEqual(restored.records.map(\.id), [action.id.uuidString])
    }
}
