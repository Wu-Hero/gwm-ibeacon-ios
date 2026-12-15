import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class StorageTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func layout() -> StorageLayout { StorageLayout(root: root) }

    func testSessionRoundTripAndClear() throws {
        let store = SessionStore(layout: layout())
        let session = SessionFile(
            ssoId: "sso",
            accessToken: "access",
            accessTokenExpiresAt: 1_800_000_000,
            securityToken: "security",
            securityTokenExpiresAt: 1_900_000_000,
            ssoToken: "ssoToken",
            ptToken: "ptToken",
            deviceToken: "device",
            deviceId: "device-id",
            vin: "VIN123",
            updatedAtMs: 1_700_000_000_000
        )
        try store.seed(session)
        XCTAssertEqual(try store.load(), session)
        try store.db.remove(SessionStore.fileName)
        XCTAssertNil(try store.load())
    }

    func testProjectionRejectsStaleVersionAndWrongIdentity() throws {
        let store = ProjectionStore(layout: layout())
        let session = Fixture.session()
        try SessionStore(layout: layout()).seed(session)
        let identity = try XCTUnwrap(session.vehicleIdentity)
        let ledger = CommandLedgerStore(layout: layout())
        let now = Fixture.now.gwmMilliseconds
        try ledger.update(identity: identity, nowMs: now) { state, _ in
            state.observed = WidgetProjection(version: 0, generatedAtMs: now, identity: identity, locked: true)
        }
        let first = try XCTUnwrap(store.load(now: Fixture.now))
        try ledger.update(identity: identity, nowMs: now + 1) { state, _ in state.observed?.locked = false }
        let next = try XCTUnwrap(store.load(now: Fixture.now))
        XCTAssertGreaterThan(next.version, first.version)
        try store.db.save(first, to: ProjectionStore.fileName)
        XCTAssertEqual(try store.load(now: Fixture.now)?.locked, false)
        let repaired = try store.db.load(WidgetProjection.self, from: ProjectionStore.fileName)
        XCTAssertEqual(repaired?.version, next.version)
        let other = ProjectionIdentity(vin: Fixture.vin, ssoId: "OTHER", identityEpoch: session.identityEpoch)
        XCTAssertThrowsError(try ledger.update(identity: other, nowMs: now) { state, _ in state.observed = first })
        XCTAssertEqual(try store.load(now: Fixture.now)?.locked, false)
    }

    func testCommandLedgerKeepsNewestFifty() throws {
        let store = CommandLedgerStore(layout: layout())
        let session = Fixture.session()
        try SessionStore(layout: layout()).seed(session)
        let entries = (0..<60).map { index in
            var entry = CommandLedgerEntry(
                id: "id-\(index)",
                resource: .locked,
                command: "unlock",
                phase: .accepted,
                createdAtMs: Int64(index), settledAtMs: Int64(index)
            )
            entry.identity = session.vehicleIdentity
            entry.deadlineMs = Int64(index) + 60_000
            return entry
        }
        let identity = try XCTUnwrap(session.vehicleIdentity)
        try store.update(identity: identity, nowMs: Fixture.now.gwmMilliseconds) { ledger, _ in
            ledger.entries = entries
        }
        let loaded = try store.load()
        XCTAssertEqual(loaded.entries.count, 50)
        XCTAssertEqual(loaded.entries.first?.id, "id-10")
        XCTAssertEqual(loaded.entries.last?.id, "id-59")
    }

    func testHistoryTrimmingKeepsOpenOperationsAndRecentReplayMarkers() throws {
        let owner = try XCTUnwrap(Fixture.session().vehicleIdentity)
        let now = Fixture.now.gwmMilliseconds
        var history = CommandLedger(identity: owner)
        var open = CommandLedgerEntry(
            id: "pending", resource: .locked, command: "lock", phase: .accepted,
            target: .init(locked: true), createdAtMs: now - 1_000
        )
        open.identity = owner
        open.sentAtMs = now - 1_000
        open.deadlineMs = now + 59_000
        var recent = open
        recent.id = "already-rejected"
        recent.phase = .rejected
        recent.settledAtMs = now
        history.entries = [open, recent]
        for index in 0..<55 {
            var record = recent
            record.id = "history-\(index)"
            record.deadlineMs = now - 1
            history.entries.append(record)
        }
        history.trim(nowMs: now)
        XCTAssertEqual(history.entries.count, 52)
        XCTAssertEqual(history.active(resource: .locked, nowMs: now)?.id, open.id)
        XCTAssertTrue(history.entries.contains { $0.id == recent.id })
        CommandReconciler.advance(&history, nowMs: now + 60_000)
        history.trim(nowMs: now + 60_000)
        XCTAssertEqual(history.entries.count, 50)
        XCTAssertNil(history.active(resource: .locked, nowMs: now + 60_000))
    }

    func testExistingV3StateWithoutQueryMetadataKeepsParkedReadings() throws {
        let previous = #"""
        {"schemaVersion":3,"version":7,"entries":[],
         "identity":{"vin":"ABC12345678901234","ssoId":"user","identityEpoch":"first"},
         "observed":{"schemaVersion":2,"version":6,"generatedAtMs":1760000000000,
                     "sampleAtMs":1759996400000,"trunkOpen":false,"trunkSampleAtMs":1759996400000,
                     "identity":{"vin":"ABC12345678901234","ssoId":"user","identityEpoch":"first"},
                     "stale":false,"phase":"none"}}
        """#
        let state = try JSONDecoder().decode(CommandLedger.self, from: Data(previous.utf8))
        XCTAssertNil(state.lastStatusAttemptAtMs)
        XCTAssertNil(state.lastStatusOutcome)
        XCTAssertNil(state.lastStatusResultID)
        let display = try XCTUnwrap(ProjectionBuilder.build(state, nowMs: Fixture.now.gwmMilliseconds))
        XCTAssertTrue(display.stale)
        XCTAssertEqual(display.trunkOpen, false)
        XCTAssertTrue(VehicleActionPolicy.allowed(.openTrunk, in: display, at: Fixture.now, source: .widget))
        XCTAssertEqual(try JSONDecoder().decode(CommandLedger.self, from: JSONEncoder().encode(state)), state)
    }

    func testLegacyLedgerCannotBlockOrRestoreAnotherOwner() throws {
        let session = Fixture.session()
        let shared = SessionStore(layout: layout())
        try shared.seed(session)
        let old = #"{"schemaVersion":1,"entries":[{"id":"old","resource":"locked","command":"lock","phase":"pending","createdAtMs":1760000000000}]}"#
        try Data(old.utf8).write(to: layout().url(CommandLedgerStore.fileName))
        let ledger = CommandLedgerStore(layout: layout())
        XCTAssertTrue(try ledger.load().entries.isEmpty)
        XCTAssertNil(try ProjectionStore(layout: layout()).load(now: Fixture.now))
        let action = VehicleOperation(
            command: .lock, identity: try XCTUnwrap(session.vehicleIdentity), source: .widget, createdAt: Fixture.now
        )
        XCTAssertNil(try CommandGate().reserve(action, in: ledger, clock: { Fixture.now }))
        XCTAssertEqual(try ledger.load().entries.map(\.id), [action.id.uuidString])
    }

    func testDiagnosticsAppendsAndPrunesOlderThanOneDay() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let log = DiagnosticsLog(layout: layout(), now: { fixedNow })
        let event = DiagnosticEvent(ts: 1, kind: "status_poll", outcome: "ok")
        try log.append(event)

        let file = log.fileURL(for: fixedNow)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let content = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(content.contains("status_poll"))

        let old = fixedNow.addingTimeInterval(-2 * 24 * 3600)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        try log.prune()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testDiagnosticsRedaction() {
        XCTAssertEqual(DiagnosticsRedaction.vin("ABCDEFGHJKLMN1234"), "******MN1234")
        XCTAssertEqual(DiagnosticsRedaction.phone("13800138000"), "138****00")
        XCTAssertNil(DiagnosticsRedaction.vin(nil))
    }

    func testParallelDiagnosticWritersAndPrunerKeepWholeRecords() async throws {
        let a = DiagnosticsLog(layout: layout(), now: { Fixture.now })
        let b = DiagnosticsLog(layout: layout(), now: { Fixture.now })
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<40 {
                group.addTask {
                    let writer = index.isMultiple(of: 2) ? a : b
                    try writer.append(DiagnosticEvent(ts: Int64(index), kind: "read", outcome: "ok"))
                    if index.isMultiple(of: 5) { try writer.prune() }
                }
            }
            try await group.waitForAll()
        }
        let data = try Data(contentsOf: a.fileURL(for: Fixture.now))
        let events = try diagnosticEvents(data)
        XCTAssertEqual(events.map(\.ts).sorted(), (0..<40).map { Int64($0) })
    }
}
