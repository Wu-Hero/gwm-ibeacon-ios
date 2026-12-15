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
    func testWidgetReloadTracksPartialAndFailedReadButIgnoresRequestClock() {
        let owner = EntryStub().owner
        var value = WidgetProjection(version: 1, sampleAtMs: 120_001, generatedAtMs: 120_010,
                                     identity: owner, trunkOpen: false)
        value.trunkSampleAtMs = 120_001
        func card(_ sample: WidgetProjection) -> WidgetContent {
            WidgetContent(VehicleScreen(session: .ready(owner), projection: sample))
        }
        let before = card(value)
        value.lastFetchAtMs = 120_100
        value.version += 1
        XCTAssertEqual(before, card(value))
        value.sampleAtMs = 120_200
        XCTAssertNotEqual(before, card(value))
        let partial = card(value)
        value.refreshFailed = true
        XCTAssertNotEqual(partial, card(value))
        value.refreshFailed = nil
        XCTAssertEqual(partial, card(value))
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
