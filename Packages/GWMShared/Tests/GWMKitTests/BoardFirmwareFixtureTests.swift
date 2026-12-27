import Foundation
import GWMCore
import GWMKit
import XCTest

final class BoardFirmwareFixtureTests: XCTestCase {
    func testFirmwareReadbacksSeparateAuthorizationFromEditablePolicy() throws {
        XCTAssertEqual(SimulatedBoardLink.firmwareStatuses.map { $0.id }, [46, 47, 48, 60, 85])
        for (id, payload) in SimulatedBoardLink.firmwareStatuses {
            let object = try JSONSerialization.jsonObject(with: Data(payload.utf8))
            var fields = try XCTUnwrap(BoardJSON.dict(object))
            XCTAssertNil(fields["trialState"])
            XCTAssertNil(fields["trialStartedAtMs"])
            let s = try XCTUnwrap(BoardJSON.status(fields))
            XCTAssertTrue(s.hasCompletePolicy && s.hasUpgradeBaseline)
            XCTAssertEqual(s.caps, 3)
            XCTAssertEqual(s.controlReady, true)
            XCTAssertEqual(s.pdpOnline, true)
            XCTAssertEqual(s.currentDevice?.autoEnabled, true)
            XCTAssertEqual(s.savedConfig, BoardConfig())
            XCTAssertEqual(s.effectiveConfig, s.savedConfig)
            XCTAssertEqual(s.configRev, s.effectiveRev)
            XCTAssertEqual(s.hasCurrentAuthorizations, [46, 60, 85].contains(id))
            XCTAssertEqual(s.accessTokenDays, id == 46 ? 2335 : id >= 60 ? 0 : nil)
            XCTAssertEqual(s.securityTokenDays, id == 48 ? nil : id == 60 ? 0 : 2335)
            fields.removeValue(forKey: "effectiveRev")
            XCTAssertFalse(try XCTUnwrap(BoardJSON.status(fields)).hasCompletePolicy)
        }
    }

    /// Adapted from the caps=3 host fixture to exercise the resident firmware contract.
    func testResidentSingleSwitchFixture() throws {
        let payload = #"""
        {"caps":3,"boardId":"0000000000000002","bootId":"0000000000000004","uptimeMs":0,"storageState":"ok",
         "maintenance":"normal","fwVersion":"2.0.3","runningProject":"gwmkey_c3",
         "runningBuildId":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","otaState":"VALID",
         "lastOta":null,"cloudRev":2,"cloudProvisioned":true,"controlReady":true,
         "lastCommit":{"batchId":"second","result":"committed","rev":2},"vehicleHint":"1234","targetMatch":"match",
         "slotDeviceId":"fixture-phone","blockedDevices":[],"logSeq":0,"pairRemainingMs":0,
         "configRev":1,"unlockDistance":"standard","lockDistance":"standard","effectiveRev":1,
         "effectiveUnlockDistance":"standard","effectiveLockDistance":"standard",
         "currentDevice":{"id":"fixture-phone","label":"手机","connected":true,"blocked":false,"enabled":true,"autoEnabled":false,"deviceRev":1},
         "hidMode":1,"activeHidMode":1,"pendingRestart":false,"initGeneration":1,"initComplete":true,
         "networkMode":"resident","pdpOnline":false,"tokens":{},
         "flow":{"today":0,"todayTx":0,"todayRx":0,"windowTotal":0,"windowTx":0,"windowRx":0,
                 "soft":62914560,"hard":83886080,"sinceAck":0,"tripped":false,"softExceeded":false}}
        """#
        let object = try JSONSerialization.jsonObject(with: Data(payload.utf8))
        let status = try XCTUnwrap(BoardJSON.status(object))
        XCTAssertEqual(status.caps, 3)
        XCTAssertEqual(status.firmwareVersion, "2.0.3")
        XCTAssertEqual(status.currentDevice?.id, status.slotDeviceId)
        XCTAssertTrue(status.hasCompletePolicy)
        XCTAssertTrue(status.hasUpgradeBaseline)
        XCTAssertEqual(status.pdpOnline, false)
        XCTAssertEqual(status.networkMode, .resident)
        XCTAssertEqual(status.flow?.hardBytes, 80 * 1_048_576)
        XCTAssertEqual(status.currentDevice?.permissionsKnown, true)
        XCTAssertEqual(status.currentDevice?.enabled, true)
        XCTAssertEqual(status.currentDevice?.autoEnabled, false)
        XCTAssertEqual(status.currentDevice?.deviceRev, 1)
        XCTAssertEqual(status.savedConfig, BoardConfig())
        XCTAssertEqual(status.effectiveConfig, status.savedConfig)
        XCTAssertEqual(status.configRev, status.effectiveRev)
        XCTAssertEqual(status.lastCommit?.rev, status.cloudRev)
        XCTAssertEqual(status.targetMatch, .match)
        XCTAssertEqual(status.flow?.tripped, false)
        XCTAssertNil(status.lastOta)
    }

    /// Exact BOARD_LOG_FIXTURE_PATH output: a restored result has no timestamp in this boot.
    func testProductionLogFixtureKeepsHistorySeparateFromCurrentTimings() throws {
        let payload = #"{"items":[{"seq":1,"kind":"history","result":"lockSent","bytes":0,"flowToday":83886330},{"seq":2,"atMs":287000,"kind":"prox","result":"departure","bytes":0,"flowToday":83886330,"detail":"disconnect +5010"},{"seq":3,"atMs":287000,"kind":"net","result":"submitted","bytes":0,"flowToday":83886330,"detail":"7 L +314 uart"}],"bootId":"000000000000000f","nextSeq":3,"snapshotSeq":3,"oldestSeq":1,"hasMore":false,"gap":false}"#
        let object = try JSONSerialization.jsonObject(with: Data(payload.utf8))
        let page = try XCTUnwrap(BoardJSON.logs(object))
        let restored = try XCTUnwrap(page.items.first)
        XCTAssertEqual(restored.displayCategory, .cloud)
        XCTAssertTrue(restored.displayLine(anchor: nil, nowMs: 0).contains("历史摘要"))
        XCTAssertFalse(restored.exportLine.contains("T+"))
        let input = BoardDiagnosticExportInput(appVersion: "1.0", status: nil, devices: [], samples: [],
                                               curveHealthy: false, logs: page.items)
        let rows = try XCTUnwrap(BoardDiagnosticExport.makeJSONObject(input: input)["logs"] as? [[String: Any]])
        guard rows.count == 3 else { return XCTFail("日志缺项") }
        XCTAssertEqual(rows[0]["kind"] as? String, "history")
        XCTAssertNil(rows[0]["tPlusSeconds"])
        XCTAssertEqual(rows[1]["evidenceMs"] as? Int, 5010)
        XCTAssertEqual(rows[2]["elapsedMs"] as? Int, 314)
        XCTAssertEqual(rows[2]["round"] as? Int, 7)
        XCTAssertNil(rows[2]["detail"])
    }

    /// Synthetic v1 contract sample: saved and effective settings can differ until the next sample.
    func testCapsThreeStatusAndWriteReceipts() throws {
        let statusReply = #"""
        {"id":15,"cmd":"status.get","ok":true,"data":{
          "caps":3,"boardId":"0000000000000002","bootId":"0000000000000004","maintenance":"normal","storageState":"ok",
          "cloudRev":2,"cloudProvisioned":true,"controlReady":true,"targetMatch":"match","slotDeviceId":"ab12",
          "currentDevice":{"id":"ab12","label":"手机","connected":true,"enabled":true,"blocked":false,"autoEnabled":false,"deviceRev":4},
          "configRev":2,"unlockDistance":"near","lockDistance":"far",
          "effectiveRev":1,"effectiveUnlockDistance":"standard","effectiveLockDistance":"standard",
          "flow":{"soft":62914560,"hard":83886080,"sinceAck":0,"tripped":false}}}
        """#
        let configReply = #"{"id":14,"cmd":"config.set","ok":true,"data":{"unlockDistance":"near","lockDistance":"far","configRev":2}}"#
        let deviceReply = #"""
        {"id":13,"cmd":"devices.update","ok":true,"data":{"id":"ab12","label":"手机","connected":true,"enabled":true,"blocked":false,"autoEnabled":false,"deviceRev":4}}
        """#
        let statusData = try BoardReplyEnvelope(Data(statusReply.utf8)).validatedData(expectedId: 15, expectedCmd: "status.get")
        let configData = try BoardReplyEnvelope(Data(configReply.utf8)).validatedData(expectedId: 14, expectedCmd: "config.set")
        let deviceData = try BoardReplyEnvelope(Data(deviceReply.utf8)).validatedData(expectedId: 13, expectedCmd: "devices.update")
        let status = try XCTUnwrap(BoardJSON.status(statusData))
        XCTAssertEqual(status.currentDevice, BoardJSON.device(deviceData))
        XCTAssertEqual(status.currentDevice?.permissionsKnown, true)
        XCTAssertEqual(status.currentDevice?.deviceRev, 4)
        XCTAssertEqual(status.savedConfig, BoardJSON.config(configData))
        XCTAssertEqual(status.savedConfig, BoardConfig(unlockDistance: .near, lockDistance: .far))
        XCTAssertEqual(status.effectiveConfig, BoardConfig())
        XCTAssertEqual(status.configRev, 2)
        XCTAssertEqual(status.effectiveRev, 1)
    }

    /// Unmodified caps=2 fixture produced by the firmware host suite (BOARD_FIXTURE_PATH)
    /// after a staged replacement, a missing commit response and a simulated power cycle.
    func testProductionStatusFixtureAfterReplacement() throws {
        let payload = #"{"caps":2,"boardId":"0000000000000002","bootId":"0000000000000004","uptimeMs":0,"storageState":"ok","maintenance":"normal","fwVersion":"fixture","runningProject":"gwmkey_c3","runningBuildId":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","otaState":"VALID","lastOta":null,"cloudRev":2,"cloudProvisioned":true,"controlReady":true,"lastCommit":{"batchId":"second","result":"committed","rev":2},"vehicleHint":"1234","targetMatch":"match","slotDeviceId":null,"blockedDevices":[],"logSeq":0,"pairRemainingMs":0,"calRemainingMs":0,"configRev":1,"effectiveRev":1,"effectiveThresholds":{"enterRssi":-65,"exitRssi":-71},"thresholdSource":"global","hidMode":1,"activeHidMode":1,"pendingRestart":false,"tokens":{},"flow":{"today":0,"todayTx":0,"todayRx":0,"windowTotal":0,"windowTx":0,"windowRx":0,"soft":62914560,"hard":83886080,"sinceAck":0,"tripped":false,"softExceeded":false}}"#
        let object = try JSONSerialization.jsonObject(with: Data(payload.utf8))
        let status = try XCTUnwrap(BoardJSON.status(object))
        XCTAssertEqual(status.firmwareVersion, "fixture")
        XCTAssertTrue(status.cloudProvisioned)
        XCTAssertEqual(status.flow?.hardBytes, 80 * 1024 * 1024)
        XCTAssertNil(status.slotDeviceId)
        XCTAssertEqual(status.caps, 2)
        XCTAssertFalse(status.hasCompletePolicy)
        XCTAssertTrue(status.hasUpgradeBaseline)
        XCTAssertTrue(status.isModernBoard)
        XCTAssertNil(status.currentDevice)
        XCTAssertNil(status.savedConfig)
        XCTAssertNil(status.effectiveConfig)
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
