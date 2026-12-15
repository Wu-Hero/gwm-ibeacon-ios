import GWMCore
import GWMKit
import XCTest
@testable import GwmIbeacon

final class ArtworkRefreshTests: XCTestCase {
    @MainActor
    func testClimateReadingAloneDoesNotReloadWidget() {
        let owner = EntryStub().owner
        var sample = WidgetProjection(version: 1, generatedAtMs: 1, identity: owner, locked: true)
        let before = WidgetContent(VehicleScreen(session: .ready(owner), projection: sample))
        var climate = VehicleComfort()
        climate[.airConditioner] = true
        sample.comfort = climate
        XCTAssertEqual(WidgetContent(VehicleScreen(session: .ready(owner), projection: sample)), before)
        sample.locked = false
        XCTAssertNotEqual(WidgetContent(VehicleScreen(session: .ready(owner), projection: sample)), before)
    }

    @MainActor
    func testWidgetReloadTracksDisplayedMinutesAvailabilityAndFailures() {
        let owner = EntryStub().owner
        var value = WidgetProjection(version: 1, sampleAtMs: 120_001, generatedAtMs: 120_010,
                                     identity: owner, trunkOpen: false)
        value.trunkSampleAtMs = 120_001
        func card(_ sample: WidgetProjection) -> WidgetContent {
            WidgetContent(VehicleScreen(session: .ready(owner), projection: sample))
        }
        let legacy = card(value)
        value.lastFetchAtMs = 120_100
        let before = card(value)
        XCTAssertNotEqual(legacy, before)
        value.version += 1
        value.generatedAtMs = 179_998
        value.lastFetchAtMs = 179_998
        value.sampleAtMs = 120_200
        value.stale = true
        XCTAssertEqual(before, card(value))
        value.lastFetchAtMs = 180_000
        let next = card(value)
        XCTAssertNotEqual(before, next)
        value.trunkSampleAtMs = nil
        XCTAssertNotEqual(next, card(value))
        value.trunkSampleAtMs = 120_001
        value.refreshFailed = true
        XCTAssertNotEqual(next, card(value))
        value.refreshFailed = nil
        XCTAssertEqual(next, card(value))
    }

    @MainActor
    func testArtworkRefreshIsLocalInStandaloneModeAndCoalescedWithSharing() async {
        for standalone in [false, true] {
            let stub = EntryStub()
            let model = stub.launch(standalone: standalone)
            await waitForEntry { model.available }
            model.selectTab(.settings)
            let start = model.imageRevision
            model.artworkChanged()
            model.artworkChanged()
            XCTAssertEqual(model.imageRevision, start + 2)
            model.setForeground(false)
            XCTAssertEqual(stub.reloads, standalone ? 0 : 1)
            XCTAssertEqual(stub.commands, 0)
            XCTAssertEqual(stub.sms, 0)
        }
    }
}
