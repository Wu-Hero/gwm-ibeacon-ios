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
        XCTAssertNil(draft.power(measured: measured))
        measured[.airConditioner] = false
        XCTAssertEqual(draft.power(measured: measured), .airConditioner(.start, temperature: .c28, duration: .thirty))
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
        XCTAssertNil(draft.defrost(.front, measured: measured))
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
        let stamp = Int64(Date.now.timeIntervalSince1970 * 1000) - 86_400_000
        var measured = VehicleComfort()
        measured[.airConditioner] = true
        measured[.rightBack, .ventilate] = .high
        var card = WidgetProjection(version: 1, sampleAtMs: stamp, generatedAtMs: stamp, identity: owner,
                                    stale: true, comfort: measured)
        card.refreshFailed = true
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
        XCTAssertTrue(controls.measured.isHistorical(.rightBack, .ventilate, relativeTo: stamp, at: .now))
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

    @MainActor
    func testSingleEngineButtonConfirmationDirectionAndRollback() async throws {
        let stub = EntryStub()
        let owner = stub.owner
        let stamp: Int64 = 1_760_000_000_000
        stub.clock = { Date(timeIntervalSince1970: 1_760_000_000) }
        stub.commandResult = { command in
            guard command == .startEngine else { return .init(status: .rejected, code: "100001", message: "车辆状态不满足") }
            var projection = WidgetProjection(version: 2, generatedAtMs: stamp, identity: owner, stale: true)
            projection.engineTarget = .init(running: true, acceptedAtMs: stamp)
            stub.local = VehicleScreen(session: .ready(owner), projection: projection, revision: 2)
            return .init(status: .accepted)
        }
        let model = stub.launch()
        defer { model.setForeground(false); stub.commandResult = { _ in .init(status: .cancelled) } }
        await waitForEntry { model.available && !stub.handlers.isEmpty }
        model.selectTab(.control)
        let start = ControlRequest(command: .startEngine, identity: owner)
        let stop = ControlRequest(command: .stopEngine, identity: owner)
        XCTAssertEqual(model.engineCommand, .startEngine)
        XCTAssertTrue(model.engineDetail.contains("状态未知"))
        model.request(start)
        model.cancelConfirmation()
        model.confirm(start)
        XCTAssertEqual(stub.commands, 0)
        model.request(start)
        XCTAssertEqual(model.confirmation, start)
        model.confirm(start)
        model.confirm(start)
        await waitForEntry { model.sending == nil && model.engineCommand == .stopEngine }
        XCTAssertEqual(stub.performed, [.startEngine])
        XCTAssertFalse(model.allowed(start))
        model.request(stop)
        model.confirm(stop)
        await waitForEntry { model.sending == nil }
        XCTAssertEqual(model.engineCommand, .stopEngine)
        XCTAssertTrue(model.receipt?.contains("车辆状态不满足") == true)
        model.request(stop)
        stub.handlers.first?(.updated(stub.screen(revision: 3)))
        XCTAssertNil(model.confirmation)
        model.confirm(stop)
        XCTAssertEqual(stub.performed, [.startEngine, .stopEngine])
        XCTAssertEqual(model.engineCommand, .startEngine)
    }

    @MainActor
    func testUnknownDirectionRefreshNeverDispatchesAndManualButtonsStayUsable() async {
        let stub = EntryStub()
        let model = stub.launch()
        defer { model.setForeground(false) }
        await waitForEntry { model.available && !stub.handlers.isEmpty }
        for command in [VehicleCommand.unlock, .lock, .find, .comfort(.windows(.ventPair))] {
            XCTAssertTrue(model.allowed(.init(command: command, identity: stub.owner)))
        }
        XCTAssertFalse(model.allowed(.init(command: .openTrunk, identity: stub.owner)))
        for _ in 0..<5 { model.refreshDirection(for: stub.owner) }
        await waitForEntry { stub.manualReads == 1 }
        stub.handlers.first?(.updated(stub.screen(revision: 2)))
        XCTAssertFalse(model.checkingDirection)
        XCTAssertEqual(stub.commands, 0)
        XCTAssertEqual(stub.manualReads, 1)
    }

    func testRejectionReasonsRequireEvidenceAndDoNotEchoPrivateText() {
        let request = ControlRequest(command: .lock, identity: .init(vin: nil, ssoId: nil))
        let busy = request.message(for: CommandOutcome(status: .rejected, code: "100000", message: "远控正在执行"))
        XCTAssertTrue(busy.contains("其他远程操作"))
        let refused = request.message(for: CommandOutcome(status: .rejected, code: "100000", message: "指令有误"))
        XCTAssertFalse(refused.contains("其他远程操作"))
        XCTAssertTrue(refused.contains("100000"))
        XCTAssertTrue(refused.contains("指令有误"))
        let hidden = request.message(for: CommandOutcome(status: .rejected, code: "private", message: "token=private"))
        XCTAssertFalse(hidden.contains("private"))
    }
}
