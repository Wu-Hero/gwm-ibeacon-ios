import Foundation
import GWMModels
import XCTest
@testable import GWMStorage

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
        try store.save(session)
        XCTAssertEqual(try store.load(), session)
        try store.clear()
        XCTAssertNil(try store.load())
    }

    func testProjectionRejectsStaleVersionAndWrongIdentity() throws {
        let store = ProjectionStore(layout: layout())
        let identity = ProjectionIdentity(vin: "VIN", ssoId: "SSO")
        let first = WidgetProjection(
            version: 2,
            generatedAtMs: 100,
            identity: identity,
            locked: true
        )
        XCTAssertTrue(try store.save(first, expectedIdentity: identity))

        let stale = WidgetProjection(version: 1, generatedAtMs: 200, identity: identity, locked: false)
        XCTAssertFalse(try store.save(stale, expectedIdentity: identity))
        XCTAssertEqual(try store.load()?.locked, true)

        let otherIdentity = ProjectionIdentity(vin: "VIN", ssoId: "OTHER")
        let wrongOwner = WidgetProjection(version: 3, generatedAtMs: 300, identity: otherIdentity, locked: false)
        XCTAssertFalse(try store.save(wrongOwner, expectedIdentity: identity))

        let next = WidgetProjection(version: 3, generatedAtMs: 300, identity: identity, locked: false)
        XCTAssertTrue(try store.save(next, expectedIdentity: identity))
        XCTAssertEqual(try store.load()?.locked, false)
    }

    func testCommandLedgerKeepsNewestFifty() throws {
        let store = CommandLedgerStore(layout: layout())
        let entries = (0..<60).map {
            CommandLedgerEntry(
                id: "id-\($0)",
                resource: .locked,
                command: "unlock",
                phase: .accepted,
                createdAtMs: Int64($0)
            )
        }
        try store.save(CommandLedger(entries: entries))
        let loaded = try store.load()
        XCTAssertEqual(loaded.entries.count, 50)
        XCTAssertEqual(loaded.entries.first?.id, "id-10")
        XCTAssertEqual(loaded.entries.last?.id, "id-59")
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
}
