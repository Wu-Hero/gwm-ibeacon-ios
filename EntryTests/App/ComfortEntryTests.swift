import Foundation
import GWMCore
import GWMKit
import XCTest
@testable import GwmIbeacon

final class ComfortEntryTests: XCTestCase {
    func testTemperaturePreviewDefaultsAndBlockedReleaseNeverReplay() {
        var draft = ClimateDraft()
        var measured = VehicleComfort()
        XCTAssertEqual(draft.duration, .fifteen)
        XCTAssertEqual(draft.temperature, .c22)
        for value in [17, 20, 23, 28] {
            draft.preview = ClimateTemperature.nearest(to: Double(value))
            XCTAssertEqual(draft.temperature, .c22)
        }
        XCTAssertEqual(draft.displayed, .c28)
        XCTAssertNil(draft.finish(measured: measured) { _ in XCTFail("AC unknown"); return true })
        draft.duration = .thirty
        XCTAssertEqual(draft.power(measured: measured), .airConditioner(.start, temperature: .c28, duration: .thirty))
        measured[.airConditioner] = false
        draft.preview = .c18
        XCTAssertNil(draft.finish(measured: measured) { _ in true })
        measured[.airConditioner] = true
        XCTAssertNil(draft.finish(measured: measured) { _ in true })
        XCTAssertEqual(draft.temperature, .c18)
        draft.preview = .c24
        XCTAssertNil(draft.finish(measured: measured) { _ in false })
        XCTAssertNil(draft.finish(measured: measured) { _ in true })
        XCTAssertEqual(draft.temperature, .c24)
        XCTAssertEqual(draft.power(measured: measured), .airConditioner(.stop, temperature: .c24, duration: .thirty))
    }

    func testDefrostPreservesMeasuredSideAndEngineRetainsConfirmation() {
        var measured = VehicleComfort()
        let draft = ClimateDraft()
        XCTAssertNil(draft.defrost(.front, measured: measured))
        measured[.rearDefrost] = true
        measured[.frontDefrost] = false
        XCTAssertEqual(draft.defrost(.front, measured: measured), .defrost(.front, on: true, otherOn: true, duration: .fifteen))
        XCTAssertEqual(draft.defrost(.rear, measured: measured), .defrost(.rear, on: false, otherOn: false, duration: .fifteen))
        let owner = ProjectionIdentity(vin: String(repeating: "A", count: 17), ssoId: "fixture", identityEpoch: "first")
        for command in VehicleCommand.allCases {
            let request = ControlRequest(command: command, identity: owner)
            XCTAssertEqual(request.needsConfirmation, command == .startEngine || command == .stopEngine)
            XCTAssertTrue(request.message(for: .accepted).contains("尚不能确认"))
            XCTAssertTrue(request.message(for: .unknown).contains("不会自动重发"))
        }
    }

    @MainActor
    func testAppEntryOnlySendsOneAllowedReleaseAndDropsPreviousOwner() async throws {
        let stub = EntryStub()
        let owner = stub.owner
        let stamp = Int64(Date.now.timeIntervalSince1970 * 1000)
        var measured = VehicleComfort()
        measured[.airConditioner] = true
        measured[.rightBack, .ventilate] = .high
        let card = WidgetProjection(version: 1, sampleAtMs: stamp, generatedAtMs: stamp, identity: owner, comfort: measured)
        stub.local = VehicleScreen(session: .ready(owner), projection: card, revision: 1)
        let model = stub.launch()
        defer { model.setForeground(false) }
        await waitForEntry { model.available && model.identity == owner }
        model.selectTab(.control)
        let controls = ComfortControls(model: model, identity: owner, measured: VehicleActionPolicy.measuredComfort(in: card))
        var draft = ClimateDraft()
        for duration in ClimateDuration.allCases { draft.duration = duration }
        for value in 16...28 { draft.preview = ClimateTemperature.nearest(to: Double(value)) }
        XCTAssertEqual(SeatPanel.corners(frontOnly: true), [.leftFront, .rightFront])
        XCTAssertEqual(SeatPanel.corners(frontOnly: false), VehicleCorner.allCases)
        XCTAssertEqual(controls.measured[.rightBack, .ventilate], .high)
        XCTAssertEqual(stub.commands, 0)
        let commit = try XCTUnwrap(draft.finish(measured: controls.measured) { controls.allowed($0) })
        XCTAssertEqual(commit, .airConditioner(.adjust, temperature: .c28, duration: .thirty))
        controls.send(commit)
        controls.send(commit)
        draft.preview = .c18
        XCTAssertNil(draft.finish(measured: controls.measured) { controls.allowed($0) })
        await waitForEntry { model.sending == nil && model.receipt != nil }
        XCTAssertNil(draft.finish(measured: controls.measured) { controls.allowed($0) })
        XCTAssertEqual(stub.commands, 1)
        stub.owner.identityEpoch = "second"
        stub.local = stub.screen(revision: 2)
        model.restore()
        await waitForEntry { model.available && model.identity == stub.owner }
        model.selectTab(.control)
        XCTAssertFalse(controls.allowed(commit))
        controls.send(commit)
        XCTAssertNil(model.sending)
        XCTAssertNil(model.receipt)
        XCTAssertEqual(stub.commands, 1)
        XCTAssertEqual(stub.sms, 0)
    }
}
