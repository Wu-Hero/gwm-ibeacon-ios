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
