import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class BoardManualExitTests: XCTestCase {
    private let board = "BOARD-MANUAL-1"
    private let phone = "phone-manual-1"
    private let buildBefore = String(repeating: "a", count: 64)
    private let buildTarget = String(repeating: "b", count: 64)
    private func target() -> BoardCloudTargetIdentity {
        BoardCloudTargetIdentity(vin: "VIN12345678901234", accountId: "sso-user-1", identityEpoch: "epoch-1")
    }
    private func device(auto: Bool = true, rev: Int = 2) -> BoardBoundDevice {
        BoardBoundDevice(id: phone, label: "手机", connected: true, blocked: false,
                         enabled: true, autoEnabled: auto, deviceRev: rev, permissionsKnown: true)
    }
    private func goodEvidence() -> BoardMaintenanceEvidence {
        BoardMaintenanceEvidence(version: 1, initComplete: true, storageOk: true, normal: true,
                                 uploadActive: false, rebootPending: false, resetPending: false,
                                 runningBuildValid: true, selectedMatchesRunning: true,
                                 runningBuildId: buildBefore)
    }
    private func status(auto: Bool = true, rev: Int = 2) -> BoardStatus {
        let saved = BoardConfig(unlockDistance: .standard, lockDistance: .far)
        return BoardStatus(
            firmwareVersion: "2.0.3", uptimeMs: 1000, hidMode: 1, slotDeviceId: phone,
            blockedCount: 0, cloudProvisioned: true, accessTokenDays: 5, securityTokenDays: 20,
            flow: nil, lastEvent: nil, lastCommand: nil, caps: 3, boardId: board, bootId: "boot-1",
            maintenance: .normal, storageState: .ok, configRev: 4, effectiveRev: 4, cloudRev: 7,
            pendingRestart: false, lastCommit: BoardLastCommit(batchId: "b1", result: .committed, rev: 7),
            targetMatch: .match, controlReady: true, runningProject: "gwmkey_c3",
            runningBuildId: buildBefore, otaState: .VALID, savedConfig: saved,
            effectiveConfig: saved, currentDevice: device(auto: auto, rev: rev),
            initGeneration: 3, initComplete: true, cloudStateKnown: true,
            maintenanceEvidence: goodEvidence()
        )
    }
    private func pendingOta(complete: Bool = true) -> BoardPendingOta {
        BoardPendingOta(
            attemptId: "attempt-1", boardId: board, preBootId: "boot-1",
            beforeBuildId: buildBefore, targetBuildId: buildTarget,
            targetProject: "gwmkey_c3", targetVersion: "2.1.0",
            otaEndSent: true, createdAtMs: 100, firstInstall: false, previousGeneration: 3,
            phoneId: complete ? phone : nil,
            cloudRev: complete ? 7 : nil, cloudProvisioned: complete ? true : nil,
            configRev: complete ? 4 : nil, effectiveRev: complete ? 4 : nil,
            savedConfig: complete ? BoardConfig(unlockDistance: .standard, lockDistance: .far) : nil,
            effectiveConfig: complete ? BoardConfig(unlockDistance: .standard, lockDistance: .far) : nil,
            phoneEnabled: complete ? true : nil, phoneAutoEnabled: complete ? true : nil,
            phoneDeviceRev: complete ? 2 : nil, targetDigest: complete ? target().digest : nil,
            recordUpdatedAtMs: complete ? 1000 : nil
        )
    }
    private func resetBaseline(auto: Bool = true) -> BoardPendingResetBaseline {
        BoardPendingResetBaseline(
            boardId: board, bootId: "boot-1", initGeneration: 3, cloudRev: 7,
            cloudProvisioned: true, lastCommit: BoardLastCommit(batchId: "b1", result: .committed, rev: 7),
            configRev: 4, effectiveRev: 4,
            savedConfig: BoardConfig(unlockDistance: .standard, lockDistance: .far),
            effectiveConfig: BoardConfig(unlockDistance: .standard, lockDistance: .far),
            phoneId: phone, autoEnabled: auto, phoneEnabled: true, phoneDeviceRev: 2,
            targetDigest: target().digest, recordUpdatedAtMs: 1000, operationId: "reset-op-1"
        )
    }
    private func stopRecord(kind: BoardManualExitKind, tx: String, phase: BoardLocalAutoStopRecord.Phase,
                            after: Int? = 3) -> BoardLocalAutoStopRecord {
        BoardLocalAutoStopRecord(
            kind: kind, transactionId: tx, boardId: board, initGeneration: 3, phoneId: phone,
            cloudRev: 7, cloudProvisioned: true, configRev: 4, effectiveRev: 4,
            savedConfig: BoardConfig(unlockDistance: .standard, lockDistance: .far),
            effectiveConfig: BoardConfig(unlockDistance: .standard, lockDistance: .far),
            targetDigest: target().digest, deviceRevBefore: 2, baselineAutoEnabled: true,
            baselineRecordUpdatedAtMs: 1000, requestedAtMs: 1100,
            phase: phase, deviceRevAfter: after, confirmedAtMs: phase == .confirmed ? 1200 : nil
        )
    }

    func testOtaManualExitRequiresCompleteBaselineAndVersionedEvidence() {
        let base = status()
        let meta = pendingOta()
        guard case .allowed(let prompt) = BoardManualExitEvaluator.evaluateOta(
            status: base, metadata: meta, currentTarget: target(), localStop: nil, currentRecordUpdatedAtMs: 1000
        ) else { return XCTFail("完整基线与证据应允许人工结束普通升级核对") }
        XCTAssertTrue(prompt.summary.contains("历史结果仍未知"))
        XCTAssertTrue(prompt.summary.contains("人工确认车门"))

        if case .allowed = BoardManualExitEvaluator.evaluateOta(
            status: base, metadata: pendingOta(complete: false), currentTarget: target(),
            localStop: nil, currentRecordUpdatedAtMs: 1000
        ) { XCTFail("缺少升级前完整基线必须阻断") }

        var noEvidence = base
        noEvidence.maintenanceEvidence = nil
        if case .allowed = BoardManualExitEvaluator.evaluateOta(
            status: noEvidence, metadata: meta, currentTarget: target(), localStop: nil, currentRecordUpdatedAtMs: 1000
        ) { XCTFail("缺少版本化维护证据必须阻断") }

        var runningChanged = base
        runningChanged.runningBuildId = buildTarget
        if case .allowed = BoardManualExitEvaluator.evaluateOta(
            status: runningChanged, metadata: meta, currentTarget: target(), localStop: nil,
            currentRecordUpdatedAtMs: 1000
        ) { XCTFail("更换运行构建后不适用缺终态人工结束") }

        var configChanged = base
        configChanged.configRev = 5
        if case .allowed = BoardManualExitEvaluator.evaluateOta(
            status: configChanged, metadata: meta, currentTarget: target(), localStop: nil,
            currentRecordUpdatedAtMs: 1000
        ) { XCTFail("板端配置变化必须保持待核对") }

        if case .allowed = BoardManualExitEvaluator.evaluateOta(
            status: base, metadata: meta, currentTarget: nil, localStop: nil, currentRecordUpdatedAtMs: 1000
        ) { XCTFail("缺少原车辆目标必须阻断") }

        if case .allowed = BoardManualExitEvaluator.evaluateOta(
            status: base, metadata: meta, currentTarget: target(), localStop: nil, currentRecordUpdatedAtMs: 1001
        ) { XCTFail("无本机停用证明时记录版本变化必须阻断") }
    }

    func testLocalAutoStopPreconditionAndReadbackNeverAcceptUnconfirmedState() {
        let good = BoardLocalAutoStopEvaluator.precondition(
            status: status(), pendingOta: pendingOta(), pendingFactoryReset: false,
            resetBaseline: nil, currentTarget: target(), currentRecordUpdatedAtMs: 1000
        )
        guard case .success = good else { return XCTFail("普通升级待核对且基线匹配应允许只关闭本机自动") }

        let firstInstall = BoardPendingOta(
            attemptId: "first", boardId: board, preBootId: "boot-1", beforeBuildId: nil,
            targetBuildId: buildTarget, targetProject: "gwmkey_c3", targetVersion: "2.1.0",
            otaEndSent: false, createdAtMs: 100, firstInstall: true, previousGeneration: 1
        )
        if case .success = BoardLocalAutoStopEvaluator.precondition(
            status: status(), pendingOta: firstInstall, pendingFactoryReset: false,
            resetBaseline: nil, currentTarget: target(), currentRecordUpdatedAtMs: 1000
        ) { XCTFail("首次换代不得走普通本机关闭出口") }

        let stop = stopRecord(kind: .ota, tx: "attempt-1", phase: .confirmed)
        let confirmed = BoardLocalAutoStopEvaluator.readback(
            status: status(auto: false, rev: 3), record: stop, currentTarget: target()
        )
        XCTAssertEqual(confirmed, .confirmed(deviceRevAfter: 3))
        XCTAssertEqual(BoardLocalAutoStopEvaluator.readback(
            status: status(auto: true, rev: 2), record: stop, currentTarget: target()
        ), .unchanged)
        if case .conflict = BoardLocalAutoStopEvaluator.readback(
            status: status(auto: false, rev: 3), record: stop, currentTarget: nil
        ) {} else { XCTFail("目标缺失不得确认关闭") }
        if case .conflict = BoardLocalAutoStopEvaluator.readback(
            status: status(auto: false, rev: 4), record: stop, currentTarget: target()
        ) {} else { XCTFail("关闭版本与回执不一致不得确认") }
    }

    func testManualExitAcceptsConfirmedLocalStopButNotPendingOrUncertain() {
        let stoppedStatus = status(auto: false, rev: 3)
        let meta = pendingOta()
        guard case .allowed(let confirmed) = BoardManualExitEvaluator.evaluateOta(
            status: stoppedStatus, metadata: meta, currentTarget: target(),
            localStop: stopRecord(kind: .ota, tx: "attempt-1", phase: .confirmed),
            currentRecordUpdatedAtMs: 1300
        ) else { return XCTFail("已读回确认的本机开→关可作为人工结束补充证据") }
        XCTAssertTrue(confirmed.localAutoStopConfirmed)
        XCTAssertTrue(confirmed.summary.contains("已读回确认本机自动权限"))

        for phase in [BoardLocalAutoStopRecord.Phase.pending, .uncertain] {
            if case .allowed = BoardManualExitEvaluator.evaluateOta(
                status: stoppedStatus, metadata: meta, currentTarget: target(),
                localStop: stopRecord(kind: .ota, tx: "attempt-1", phase: phase),
                currentRecordUpdatedAtMs: 1300
            ) { XCTFail("未确认或不确定的关闭记录不得作为解冻证据") }
        }
        if case .allowed = BoardManualExitEvaluator.evaluateOta(
            status: stoppedStatus, metadata: meta, currentTarget: target(),
            localStop: stopRecord(kind: .ota, tx: "other-attempt", phase: .confirmed),
            currentRecordUpdatedAtMs: 1300
        ) { XCTFail("其他事务的关闭记录不得借用") }
    }

    func testResetManualExitHandlesCrossBootButNotChangedGenerationOrConfirmedNotStarted() {
        let baseline = resetBaseline()
        var rebooted = status()
        rebooted.bootId = "boot-2"
        guard case .allowed(let crossBoot) = BoardManualExitEvaluator.evaluateReset(
            status: rebooted, baseline: baseline, currentTarget: target(),
            localStop: nil, currentRecordUpdatedAtMs: 1000
        ) else { return XCTFail("跨普通重启可按基线人工结束本次核对") }
        XCTAssertFalse(crossBoot.baselineBootMatched)
        XCTAssertTrue(crossBoot.summary.contains("启动标识"))
        XCTAssertTrue(crossBoot.summary.contains("历史结果仍未知"))

        var generationChanged = status()
        generationChanged.initGeneration = 4
        if case .allowed = BoardManualExitEvaluator.evaluateReset(
            status: generationChanged, baseline: baseline, currentTarget: target(),
            localStop: nil, currentRecordUpdatedAtMs: 1000
        ) { XCTFail("初始化代次变化（重置可能已开始）不得人工结束") }

        // Same boot with full unchanged baseline is the normal notStarted path; manual exit must not replace it.
        if case .allowed = BoardManualExitEvaluator.evaluateReset(
            status: status(), baseline: baseline, currentTarget: target(),
            localStop: nil, currentRecordUpdatedAtMs: 1000
        ) {
            // status() has lastCommit/config etc equal and same boot -> reconciler returns notStarted.
            XCTFail("已有重置未开始证据应走正常核对，不应人工结束")
        }
        var missingEvidence = status()
        missingEvidence.maintenanceEvidence = nil
        if case .allowed = BoardManualExitEvaluator.evaluateReset(
            status: missingEvidence, baseline: baseline, currentTarget: target(),
            localStop: nil, currentRecordUpdatedAtMs: 1000
        ) { XCTFail("缺少维护证据必须保持隔离") }
    }

    func testStatusParserReadsVersionedMaintenanceEvidenceStrictly() {
        let payload: [String: Any] = [
            "caps": 3, "initGeneration": 1, "initComplete": true,
            "maintenanceEvidence": [
                "version": 1, "initComplete": true, "storageOk": true, "normal": true,
                "uploadActive": false, "rebootPending": false, "resetPending": false,
                "runningBuildValid": true, "selectedMatchesRunning": true,
                "runningBuildId": buildBefore,
            ],
        ]
        let parsed = BoardJSON.status(payload)
        XCTAssertEqual(parsed?.maintenanceEvidence?.version, 1)
        XCTAssertEqual(parsed?.maintenanceEvidence?.selectedMatchesRunning, true)
        XCTAssertEqual(parsed?.maintenanceEvidence?.runningBuildId, buildBefore)
        var malformed = payload
        malformed["maintenanceEvidence"] = [
            "version": 1, "initComplete": true, "storageOk": true, "normal": true,
            "uploadActive": false, "rebootPending": false, "resetPending": false,
            "runningBuildValid": true,
        ]
        XCTAssertNil(BoardJSON.status(malformed)?.maintenanceEvidence, "缺字段的维护证据必须视为未知")
    }

    func testRecordCodableRetainsTransactionsAndDecodesLegacyRows() throws {
        let legacy = #"{"adminKeyHex":"\#(String(repeating: "1", count: 64))","updatedAtMs":1000}"#
        let decoded = try JSONDecoder().decode(BoardKeyRecord.self, from: Data(legacy.utf8))
        XCTAssertFalse(decoded.pendingFactoryReset)
        XCTAssertNil(decoded.localAutoStop)
        XCTAssertNil(decoded.lastManualExit)

        var record = BoardKeyRecord(adminKeyHex: String(repeating: "2", count: 64), updatedAtMs: 2000)
        let stop = stopRecord(kind: .ota, tx: "attempt-1", phase: .confirmed)
        record.localAutoStop = stop
        record.lastManualExit = BoardManualExitRecord(
            kind: .ota, transactionId: "attempt-1", boardId: board, initGeneration: 3,
            bootIdAtEnd: "boot-1", phoneId: phone, endedAtMs: 3000,
            originalPendingOta: pendingOta(), originalResetBaseline: nil,
            localStop: stop, historicalResultUnknown: true
        )
        let data = try JSONEncoder().encode(record)
        let back = try JSONDecoder().decode(BoardKeyRecord.self, from: data)
        XCTAssertEqual(back.localAutoStop, stop)
        XCTAssertEqual(back.lastManualExit, record.lastManualExit)
        XCTAssertEqual(back.lastManualExit?.originalPendingOta, pendingOta())
        XCTAssertEqual(back.lastManualExit?.historicalResultUnknown, true)
    }
}
