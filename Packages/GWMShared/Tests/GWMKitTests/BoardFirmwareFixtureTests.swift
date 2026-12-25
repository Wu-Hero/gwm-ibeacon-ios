import Foundation
import GWMCore
import XCTest

/// Produced by the firmware host suite (BOARD_FIXTURE_PATH) after a staged
/// replacement, a missing commit response and a simulated power cycle.
final class BoardFirmwareFixtureTests: XCTestCase {
    func testProductionStatusFixtureAfterReplacement() throws {
        let payload = #"{"caps":2,"boardId":"0000000000000002","bootId":"0000000000000004","uptimeMs":0,"storageState":"ok","maintenance":"normal","fwVersion":"fixture","runningProject":"gwmkey_c3","runningBuildId":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","otaState":"VALID","lastOta":null,"cloudRev":2,"cloudProvisioned":true,"controlReady":true,"lastCommit":{"batchId":"second","result":"committed","rev":2},"vehicleHint":"1234","targetMatch":"match","slotDeviceId":null,"blockedDevices":[],"logSeq":0,"pairRemainingMs":0,"calRemainingMs":0,"configRev":1,"effectiveRev":1,"effectiveThresholds":{"enterRssi":-65,"exitRssi":-71},"thresholdSource":"global","hidMode":1,"activeHidMode":1,"pendingRestart":false,"tokens":{},"flow":{"today":0,"todayTx":0,"todayRx":0,"windowTotal":0,"windowTx":0,"windowRx":0,"soft":62914560,"hard":83886080,"sinceAck":0,"tripped":false,"softExceeded":false}}"#
        let object = try JSONSerialization.jsonObject(with: Data(payload.utf8))
        let status = try XCTUnwrap(BoardJSON.status(object))
        XCTAssertEqual(status.firmwareVersion, "fixture")
        XCTAssertTrue(status.cloudProvisioned)
        XCTAssertEqual(status.flow?.hardBytes, 80 * 1024 * 1024)
        XCTAssertNil(status.slotDeviceId)
        XCTAssertEqual(status.caps, 2)
        XCTAssertEqual(status.lastCommit?.batchId, "second")
        XCTAssertEqual(status.lastCommit?.result, .committed)
        XCTAssertEqual(status.lastCommit?.rev, status.cloudRev)
        XCTAssertEqual(status.storageState, .ok)
        XCTAssertEqual(status.controlReady, true)
        XCTAssertEqual(status.targetMatch, .match)
        XCTAssertEqual(status.otaState, .VALID)
        XCTAssertEqual(status.runningProject, "gwmkey_c3")
        XCTAssertEqual(status.runningBuildId?.count, 64)
        XCTAssertEqual(status.logSeq, 0)
        let fields = try XCTUnwrap(BoardJSON.dict(object))
        let receipt = try XCTUnwrap(BoardJSON.dict(fields["lastCommit"]))
        XCTAssertEqual(BoardJSON.int(receipt["rev"]), BoardJSON.int(fields["cloudRev"]))
        XCTAssertEqual(BoardJSON.string(receipt["batchId"]), "second")
        XCTAssertEqual(BoardJSON.string(fields["targetMatch"]), "match")
        XCTAssertNil(fields["vin"])
        XCTAssertNil(fields["ssoId"])
    }
}
