import Foundation
import GWMCore
@testable import GWMKit
import XCTest
@testable import GwmIbeacon

private final class ClockBox: @unchecked Sendable {
    var now: Int64
    init(_ value: Int64) { now = value }
}

@MainActor
final class BoardKeyControllerTests: XCTestCase {
    private let sessionVin = "VIN12345678901234"
    private let sessionAccount = "sso-mock-1"

    private func makeLayout() throws -> StorageLayout {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("boardkey-ctrl-\(UUID().uuidString)", isDirectory: true)
        let layout = StorageLayout(root: root, isStandalone: true)
        try layout.ensureDirectory(root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return layout
    }

    private func saveSession(_ layout: StorageLayout, vin: String? = nil, revision: Int = 1, epoch: String = "epoch-1", status: SessionStatus = .active) throws {
        let session = SessionFile(
            identityEpoch: epoch, sessionRevision: revision, status: status, ssoId: sessionAccount,
            phone: "13800000000", accessToken: "at-fixture", accessTokenExpiresAt: 1_800_000_000,
            securityToken: "st-fixture", securityTokenExpiresAt: 1_850_000_000,
            ssoToken: "sso-token-fixture", deviceToken: "dev-token", deviceId: "device-fixture",
            vin: vin ?? sessionVin, updatedAtMs: 1_700_000_000_000
        )
        try AtomicJSONStore(layout: layout).save(session, to: SessionStore.fileName)
    }

    @discardableResult
    private func makeController(
        layout: StorageLayout, link: SimulatedBoardLink, clockBox: ClockBox? = nil,
        preBindRecord: Bool = true, saveSessionFirst: Bool = true
    ) throws -> BoardKeyController {
        if saveSessionFirst { try saveSession(layout) }
        if preBindRecord {
            try BoardKeyStore(layout: layout).save(
                BoardKeyRecord(adminKeyHex: String(repeating: "1", count: 64), updatedAtMs: 1_000)
            )
        }
        let box = clockBox ?? ClockBox(1_700_000_000_000)
        return BoardKeyController(
            layout: layout,
            makeLink: { link },
            clock: { box.now },
            controlCredential: "fixture-control-credential"
        )
    }

    // MARK: Lifecycle & navigation

    func testConnectBindAndRootNavigationLifecycle() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let controller = try makeController(layout: layout, link: link)

        await controller.connect()
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertTrue(controller.connected)
        XCTAssertNotNil(controller.status)
        XCTAssertNotNil(controller.savedConfig)
        XCTAssertEqual(controller.devices.count, 2)
        XCTAssertNil(controller.calibrationDeviceId, "绝不默认选第一台手机作为标定目标")

        // Initial status also verifies which vehicle is configured on the board.
        XCTAssertEqual(link.stringParam("status.get", "expectedVin"), sessionVin)
        XCTAssertEqual(link.stringParam("status.get", "expectedAccountId"), sessionAccount)

        // Child push must NOT disconnect.
        let closedBeforePush = link.closeCount()
        controller.rootNavigationEvent(leftRoot: false)
        XCTAssertTrue(controller.connected)
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertEqual(link.closeCount(), closedBeforePush)

        // Leaving root disconnects and drains service.
        controller.rootNavigationEvent(leftRoot: true)
        XCTAssertFalse(controller.connected)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.service)
        XCTAssertNotNil(controller.lastSnapshotAtMs, "离开根页面保留快照时间戳供快照横幅提示")

        // Reconnect works again (connection recovery never deletes binding record).
        await controller.connect()
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertTrue(controller.connected)

        // Auth rejection on reconnect keeps stored binding record intact.
        link.setRejectAuth(true)
        await controller.disconnect()
        await controller.connect()
        XCTAssertEqual(controller.phase, .needsBinding)
        XCTAssertNotNil(try BoardKeyStore(layout: layout).load(), "鉴权失败绝不自动删除本机绑定记录")

        // Explicit disconnect releases single slot without deleting binding.
        link.setRejectAuth(false)
        controller.phase = .idle
        await controller.connect()
        XCTAssertEqual(controller.phase, .ready)
        await controller.disconnect()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertFalse(controller.connected)
        XCTAssertNotNil(try BoardKeyStore(layout: layout).load())

        // Unbound first-time flow enters needsBinding then bindNewBoard binds and saves.
        let layout2 = try makeLayout()
        let link2 = SimulatedBoardLink()
        let controller2 = try makeController(layout: layout2, link: link2, preBindRecord: false)
        await controller2.connect()
        XCTAssertEqual(controller2.phase, .needsBinding)
        await controller2.bindNewBoard()
        XCTAssertEqual(controller2.phase, .ready)
        let saved = try BoardKeyStore(layout: layout2).load()
        XCTAssertNotNil(saved)
        XCTAssertEqual(link2.adminKeyList().count, 1)
    }

    func testConnectFailurePreservesRecordAndReportsNextStep() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setOpenFails(true)
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        if case .failed = controller.phase {} else {
            XCTFail("打开链路失败应进入 failed 状态")
        }
        XCTAssertFalse(controller.connected)
        XCTAssertNotNil(controller.errorMessage)
        XCTAssertFalse(controller.nextStepText.isEmpty)
        XCTAssertNotNil(try BoardKeyStore(layout: layout).load())

        // Pair window uses board remainingMs and closes on pair window 0 or new bonded phone.
        link.setOpenFails(false)
        await controller.connect()
        XCTAssertEqual(controller.phase, .ready)
        await controller.openPairWindow(seconds: 120)
        let clockNow = controller.nowMs
        let remainingMs = link.intParam("pair.open", "sec")
        XCTAssertEqual(remainingMs, 120)
        if let deadline = controller.pairExpiresAtMs {
            XCTAssertEqual(deadline - clockNow, 90_000, accuracy: 5_000)
        } else {
            XCTFail("pairExpiresAtMs 应根据板端 remainingMs 设置")
        }
        await controller.closePairWindow()
        XCTAssertNil(controller.pairExpiresAtMs)
        XCTAssertEqual(link.commandCount("pair.stop"), 1)
    }

    // MARK: Mutex, draft & migration & save verification

    func testBusyMutexBlocksConcurrentWritesAndRefresh() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        XCTAssertTrue(controller.connected)

        for op in [
            BoardKeyController.Operation.refresh, .selfCheck, .config, .provision, .clearCloud,
            .calibration, .calSampling, .ota, .device, .pair, .reset,
        ] {
            controller.activeOperation = op
            XCTAssertTrue(controller.isUiBusy)
            let commandsBefore = link.commandList().count

            await controller.refresh()
            await controller.runSelfCheck()
            await controller.saveConfig()
            await controller.openPairWindow()
            await controller.closePairWindow()
            await controller.beginCalibration()
            await controller.endCalibration()
            await controller.startFirmwareUpdate()
            controller.activeOperation = op
            await controller.provisionCloud()
            await controller.clearCloud()

            let newCommands = link.commandList().count
            XCTAssertEqual(newCommands, commandsBefore, "activeOperation=\(op) 期间互斥操作不得发出任何新命令")
            XCTAssertEqual(controller.activeOperation, op)
        }
        controller.activeOperation = nil
        XCTAssertFalse(controller.isUiBusy)
    }

    func testOrdinaryActionReleasesBusyOnFailureAndPreservesLogs() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setLogItems([BoardLogItem(seq: 1, atMs: 100, kind: "ble", result: "ready")])
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        let phone = try XCTUnwrap(controller.devices.first)
        link.setCommandError("devices.update", code: "busy")
        await controller.renameDevice(phone, to: "新名称")
        XCTAssertFalse(controller.isUiBusy)
        XCTAssertNotNil(controller.errorMessage)
        XCTAssertEqual(controller.devices.first?.label, phone.label)
        link.setCommandError("devices.update", code: nil)
        await controller.renameDevice(phone, to: "新名称")
        XCTAssertFalse(controller.isUiBusy)
        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(controller.devices.first?.label, "新名称")

        link.setCommandError("log.list", code: "busy")
        await controller.loadLogs()
        XCTAssertFalse(controller.isUiBusy)
        XCTAssertNotNil(controller.logPager.lastError)
        XCTAssertEqual(controller.logPager.items.map(\.seq), [1])
        link.setCommandError("log.list", code: nil)
        await controller.loadLogs()
        XCTAssertNil(controller.logPager.lastError)
    }

    func testDraftPreservedOnRefreshAndSelfCheckAndWindowMigration() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.updateConfig { $0["unlockWindowMax"] = 8 }
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        XCTAssertTrue(controller.connected)

        // Legacy 8 -> migrated draft to 4 with explicit notice & dirty flag; savedConfig keeps readback 8.
        XCTAssertEqual(controller.savedConfig?.unlockWindowMax, 8)
        XCTAssertEqual(controller.draftConfig.unlockWindowMax, 4)
        XCTAssertTrue(controller.draftDirty)
        XCTAssertNotNil(controller.policyMigrationNotice)

        // User draft edit must survive refresh and self-check.
        controller.updateDraft { cfg in
            cfg.enterRssi = -58
            cfg.exitRssi = -66
        }
        XCTAssertEqual(controller.draftConfig.enterRssi, -58)
        link.updateConfig { $0["enterHoldS"] = 4 }

        await controller.refresh()
        XCTAssertEqual(controller.draftConfig.enterRssi, -58, "刷新不得覆盖未保存草稿")
        XCTAssertTrue(controller.draftDirty)
        XCTAssertEqual(controller.savedConfig?.enterHoldS, 4, "savedConfig 反映板端回读")

        let beforeSelfCheck = link.commandList()
        await controller.runSelfCheck()
        XCTAssertEqual(controller.draftConfig.enterRssi, -58)
        XCTAssertTrue(controller.draftDirty)
        XCTAssertNotNil(controller.selfCheckReport)
        let selfCheckCmds = Array(link.commandList().dropFirst(beforeSelfCheck.count))
        let allowed: Set<String> = ["status.get", "config.get", "devices.list", "log.list", "modem.status"]
        XCTAssertTrue(selfCheckCmds.allSatisfy { allowed.contains($0) }, "控制器自检只读白名单: \(selfCheckCmds)")
        XCTAssertFalse(selfCheckCmds.contains { $0.hasPrefix("cloud.") })

        // Save config sends expectedRev and reads back via config.get, clears dirty on match.
        link.updateStatus { $0["configRev"] = 6 }
        let statusSnap = BoardJSON.status(link.statusSnapshot()) ?? BoardStatus(
            firmwareVersion: "4.0.20", uptimeMs: 1, hidMode: 1, slotDeviceId: nil,
            blockedCount: 0, cloudProvisioned: false, accessTokenDays: nil, securityTokenDays: nil,
            flow: nil, lastEvent: nil, lastCommand: nil
        )
        controller.applyStatusSnapshot(statusSnap)
        let beforeSaveCount = link.commandCount("config.set")
        await controller.saveConfig()
        XCTAssertEqual(link.commandCount("config.set"), beforeSaveCount + 1)
        XCTAssertEqual(link.intParam("config.set", "expectedRev"), 6)
        XCTAssertEqual(controller.draftConfig.enterRssi, -58)
        XCTAssertFalse(controller.draftDirty)
        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(controller.savedConfig?.enterRssi, -58)
    }

    // MARK: Rename byte limit

    func testRenameOver31BytesRejectedLocallyAnd31ByteAccepted() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        guard let device = controller.devices.first else { return XCTFail("expected device") }

        let over = String(repeating: "车", count: 11) // 33 bytes
        await controller.renameDevice(device, to: over)
        XCTAssertEqual(link.commandCount("devices.update"), 0, "超过 31 UTF-8 字节本地拒绝，绝不发送 devices.update")
        XCTAssertTrue(controller.errorMessage?.contains("33") == true)

        let exact31 = String(repeating: "车", count: 10) + "a" // 31 bytes
        XCTAssertEqual(exact31.utf8.count, 31)
        await controller.renameDevice(device, to: exact31)
        XCTAssertEqual(link.commandCount("devices.update"), 1)
        XCTAssertEqual(link.stringParam("devices.update", "label"), exact31)
        XCTAssertEqual(controller.devices.first(where: { $0.id == device.id })?.label, exact31)
        XCTAssertNil(controller.errorMessage)
    }

    // MARK: Calibration (11)

    func testCalibrationExplicitTargetConfirmationLateDiscardAndRemainingMs() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setCalFallback(["active": true, "rssi": -60, "remainingMs": 45_000, "atMs": 1000])
        let clockBox = ClockBox(1_700_000_000_000)
        let controller = try makeController(layout: layout, link: link, clockBox: clockBox)
        await controller.connect()
        XCTAssertTrue(controller.connected)

        // No default target; sampling without selection/confirmation sends zero cal.read.
        XCTAssertNil(controller.calibrationDeviceId)
        XCTAssertFalse(controller.canSampleCalibration)
        await controller.sampleCalibrationStep()
        XCTAssertEqual(link.commandCount("cal.read"), 0)
        XCTAssertNotNil(controller.calNotice)

        guard let first = controller.devices.first, let second = controller.devices.dropFirst().first else {
            return XCTFail("expected two devices")
        }
        controller.selectCalibrationDevice(first.id)
        XCTAssertFalse(controller.calibrationTargetConfirmed)
        controller.calModeActive = true
        await controller.sampleCalibrationStep()
        XCTAssertEqual(link.commandCount("cal.read"), 0, "未确认本机目标时采样拒绝且不发 cal.read")

        // Check cal mode -> remainingMs from board anchors deadline (45s, never re-estimated 180s).
        await controller.beginCalibration()
        XCTAssertTrue(controller.calModeActive)
        XCTAssertEqual(controller.calDeadlineMs, clockBox.now + 45_000)
        XCTAssertEqual(controller.calCountdownText, "0:45")
        clockBox.now += 5_000
        XCTAssertEqual(controller.calCountdownText, "0:40")

        // Save before 3-step medians -> refused, zero cal.set.
        controller.setCalibrationTargetConfirmed(true)
        XCTAssertTrue(controller.calibrationTargetConfirmed)
        XCTAssertFalse(controller.canSaveCalibration)
        await controller.saveCalibration()
        XCTAssertEqual(link.commandCount("cal.set"), 0)

        // Mid-sampling target switch discards late sampling results.
        link.setCalFallback(["active": true, "rssi": -58, "remainingMs": 40_000, "atMs": 2000])
        let calReadsBefore = link.commandCount("cal.read")
        let samplingTask = Task { await controller.sampleCalibrationStep() }
        // Allow sampling loop to finish at least one new cal.read and enter its 250ms sleep before switching target.
        for _ in 0 ..< 100 where link.commandCount("cal.read") < calReadsBefore + 1 {
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertGreaterThanOrEqual(link.commandCount("cal.read"), calReadsBefore + 1)
        controller.selectCalibrationDevice(second.id)
        XCTAssertEqual(controller.calibrationDeviceId, second.id)
        XCTAssertFalse(controller.calibrationTargetConfirmed)
        await samplingTask.value
        XCTAssertNil(controller.calStepMedians[0], "切换目标后的迟到采样结果必须丢弃，不写入原档位")
        XCTAssertFalse(controller.calSampling)
        XCTAssertFalse(controller.canSampleCalibration, "切换目标后确认状态复位，不能继续采样")

        // Save refuses when readback devices.list doesn't confirm persisted values (tested in saveCalibration).
        controller.calSuggestedEnter = -62
        controller.calSuggestedExit = -70
        controller.setCalibrationTargetConfirmed(true)
        await controller.saveCalibration()
        XCTAssertEqual(link.commandCount("cal.set"), 1)
        XCTAssertNil(controller.errorMessage)
        let savedTarget = controller.devices.first(where: { $0.id == second.id })
        XCTAssertEqual(savedTarget?.enterRssi, -62)
        XCTAssertEqual(savedTarget?.exitRssi, -70)
    }

    func testCalibrationEmptyDeviceListCanEndCalibrationAndTargetDisappearsClears() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        XCTAssertTrue(controller.connected)

        // Target removed from devices list -> target cleared, never falls back to devices.first.
        controller.selectCalibrationDevice("phone-bbbb2222")
        controller.setCalibrationTargetConfirmed(true)
        link.setDevices([])
        await controller.refresh()
        XCTAssertNil(controller.calibrationDeviceId, "目标不在列表中时清空目标而不回退第一台")
        XCTAssertFalse(controller.calibrationTargetConfirmed)
        XCTAssertTrue(controller.devices.isEmpty)

        // Empty list still sends cal.end and restores mode flags.
        controller.calModeActive = true
        await controller.endCalibration()
        XCTAssertEqual(link.commandCount("cal.end"), 1)
        XCTAssertFalse(controller.calModeActive)
        XCTAssertNil(controller.calDeadlineMs)
        XCTAssertNotNil(controller.calNotice)

        // Disconnected endCalibration explains BOOT exit instead of crashing or claiming sent.
        await controller.disconnect()
        await controller.endCalibration()
        XCTAssertEqual(link.commandCount("cal.end"), 1, "未连接时不能再发 cal.end")
        XCTAssertTrue(controller.calNotice?.contains("BOOT") == true)
    }

    func testCloudConfirmationCannotFollowAChangedSession() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        let seen = try XCTUnwrap(controller.cloudConfirmation)
        try saveSession(layout, vin: "TESTCAR0000001234", revision: 2, epoch: "epoch-2")
        await controller.provisionCloud(confirmed: seen)
        await controller.clearCloud(confirmed: seen)
        XCTAssertEqual(link.commandCount("cloud.begin"), 0)
        XCTAssertEqual(link.commandCount("cloud.clear"), 0)
        XCTAssertNil(controller.activeOperation)
    }

    func testPendingResetOnOtherPeripheralKeepsLocalBinding() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let controller = try makeController(layout: layout, link: link)
        let store = BoardKeyStore(layout: layout)
        try store.update { record in
            record.peripheralId = "different-peripheral"
            record.pendingFactoryReset = true
        }
        link.setRejectAuth(true)
        await controller.connect()
        XCTAssertNotNil(try store.load())
        XCTAssertEqual(controller.phase, .needsBinding)
    }

    // MARK: Session context caching

    func testSessionContextCacheRefreshAndCanProvisionCapability() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let controller = try makeController(layout: layout, link: link)
        await controller.refreshSessionContext()
        XCTAssertTrue(controller.sessionContext.isActive)
        XCTAssertTrue(controller.sessionContext.canProvisionCredentials)
        XCTAssertEqual(controller.sessionContext.vinTail, String(sessionVin.suffix(4)))
        XCTAssertFalse(controller.sessionContext.maskedSummary.contains(sessionVin), "摘要只显示脱敏尾号，不显示完整 VIN")

        await controller.connect()
        XCTAssertTrue(controller.canProvisionCloud)
        XCTAssertNil(controller.provisionBlockReason)

        // Change session on disk: cached context is NOT synchronously reloaded by reading properties.
        try saveSession(layout, vin: "VIN99999999999999", revision: 2, epoch: "epoch-2")
        XCTAssertEqual(controller.sessionContext.vinTail, String(sessionVin.suffix(4)), "读取计算属性绝不同步重读 SessionStore")

        // Active field verification gets interrupted on session identity change.
        controller.fieldVerify = BoardFieldVerification(
            boardId: link.boardId, bootId: "boot-1", targetDeviceId: "phone-aaaa1111",
            startSeqExclusive: 0, startedAtPhoneMs: controller.nowMs
        )
        await controller.handleObservedSessionChange()
        XCTAssertEqual(controller.sessionContext.vinTail, "9999")
        XCTAssertEqual(controller.sessionContext.sessionRevision, 2)
        XCTAssertEqual(controller.sessionContext.identityEpoch, "epoch-2")
        XCTAssertNotNil(controller.fieldVerify?.interruptedReason, "会话车辆/代次变化后现场验证轮次作废")

        // Signed-out session disables provisioning capability cleanly.
        try saveSession(layout, revision: 3, epoch: "epoch-3", status: .signedOut)
        await controller.refreshSessionContext()
        XCTAssertFalse(controller.canProvisionCloud)
        XCTAssertFalse(controller.sessionContext.canProvisionCredentials)
        XCTAssertNotNil(controller.provisionBlockReason)
    }

    // MARK: Cloud transactions with fresh on-disk guard

    func testControllerProvisionCloudLostReceiptAndCrossInstanceAutoReconcile() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: "OLD-VIN-00001111", account: "old-account", provisioned: true, cloudRev: 4)
        link.setDropCommitReceipt(true)
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        XCTAssertTrue(controller.connected)

        await controller.provisionCloud()
        guard case .committed(let rev, _)? = controller.lastCloudOutcome else {
            return XCTFail("丢失 commit 回执后经 status.get 对账应确认成功，实际: \(String(describing: controller.lastCloudOutcome))")
        }
        XCTAssertEqual(rev, 5)
        XCTAssertEqual(link.commandCount("cloud.commit"), 1, "commit 回执丢失绝不重发 commit")
        XCTAssertNil(controller.record?.pendingCloudOp, "确认后清理本地非凭据元数据")
        XCTAssertTrue(controller.errorMessage == nil)
        let persisted = try BoardKeyStore(layout: layout).load()
        XCTAssertNil(persisted?.pendingCloudOp)
        let raw = try String(contentsOf: layout.url(BoardKeyStore.fileName), encoding: .utf8)
        XCTAssertFalse(raw.contains(sessionVin), "board-key.json 不存原始 VIN")

        // Cross-instance auto reconcile on connect: fresh link + store record with commitSent=true metadata,
        // board already has lastCommit committed and cloudRev=baseRev+1. Connect must only read status.get.
        let target = BoardCloudTargetIdentity(vin: sessionVin, accountId: sessionAccount, identityEpoch: "epoch-1")
        let batch = UUID().uuidString
        let freshLink = SimulatedBoardLink()
        freshLink.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 6)
        freshLink.updateStatus {
            $0["lastCommit"] = ["batchId": batch, "result": "committed", "rev": 6]
        }
        let layout2 = try makeLayout()
        try saveSession(layout2)
        try BoardKeyStore(layout: layout2).save(BoardKeyRecord(
            adminKeyHex: String(repeating: "1", count: 64), updatedAtMs: 1,
            pendingCloudOp: BoardPendingCloudOp(
                batchId: batch, baseRev: 5, kind: .commit, boardId: freshLink.boardId,
                targetDigest: target.digest, previousProvisioned: true, commitSent: true, createdAtMs: 2
            )
        ))
        let controller2 = try makeController(layout: layout2, link: freshLink, preBindRecord: false)
        await controller2.connect()
        XCTAssertEqual(controller2.phase, .ready)
        guard case .committed? = controller2.lastCloudOutcome else {
            return XCTFail("重连后自动只读核对持久化元数据应确认 committed，实际 \(String(describing: controller2.lastCloudOutcome))")
        }
        XCTAssertEqual(freshLink.commandCount("status.get"), 1, "本次连接已按当前目标读取的状态可直接核对")
        XCTAssertEqual(freshLink.commandCount("cloud.commit"), 0, "重连自动对账绝不重写")
        XCTAssertEqual(freshLink.commandCount("cloud.begin"), 0)
        XCTAssertNil(try BoardKeyStore(layout: layout2).load()?.pendingCloudOp)
    }

    func testProvisionFreshSessionGuardAbortsBeforeCommitWhenSessionChangesMidStage() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setDropCommitReceipt(false)
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        XCTAssertTrue(controller.connected)

        // During field frame staging, bump sessionRevision on disk (another actor committed token/identity change).
        let storageBox = SessionMutationBox(layout: layout, vin: sessionVin)
        link.setOnWriteFrame { context in
            if case .cloudField = context { storageBox.mutateOnce() }
        }

        await controller.provisionCloud()
        link.setOnWriteFrame(nil)
        guard case .abortedBeforeCommit? = controller.lastCloudOutcome else {
            return XCTFail("暂存期间 sessionRevision 变化必须在 cloud.commit 前中止，实际 \(String(describing: controller.lastCloudOutcome))")
        }
        XCTAssertEqual(link.commandCount("cloud.commit"), 0, "身份版本变化后绝不能发送 cloud.commit")
        XCTAssertGreaterThanOrEqual(link.commandCount("cloud.abort"), 1)
        XCTAssertNil(try BoardKeyStore(layout: layout).load()?.pendingCloudOp)
    }

    func testLegacyBoardBlocksCloudClearRenewResetAndProvisionInController() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.updateStatus {
            $0["caps"] = 1
            $0["cloudProvisioned"] = true
        }
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertEqual(controller.status?.isModernBoard, false)

        await controller.provisionCloud()
        await controller.clearCloud()
        await controller.renewNow()
        await controller.factoryReset()
        XCTAssertEqual(link.commandCount("cloud.begin"), 0)
        XCTAssertEqual(link.commandCount("cloud.clear"), 0)
        XCTAssertEqual(link.commandCount("cloud.renewNow"), 0)
        XCTAssertEqual(link.commandCount("factoryReset"), 0)
        XCTAssertFalse(controller.canProvisionCloud)
        XCTAssertFalse(controller.canClearCloud)
        XCTAssertFalse(controller.canFactoryReset)
        XCTAssertFalse(controller.autoControlAllowed)
    }

    // MARK: OTA controller phases & rollback honesty

    func testOtaReconnectAndManualVerificationShareTheSameReadOnlyResult() async throws {
        for manual in [false, true] {
            let layout = try makeLayout()
            let link = SimulatedBoardLink()
            let controller = try makeController(layout: layout, link: link)
            let pending = BoardPendingOta(
                attemptId: UUID().uuidString, boardId: link.boardId, preBootId: "boot-1",
                beforeBuildId: String(repeating: "a", count: 64), targetBuildId: String(repeating: "b", count: 64),
                targetProject: "gwmkey_c3", targetVersion: "9.9.9", otaEndSent: true, createdAtMs: 1
            )
            let store = BoardKeyStore(layout: layout)
            try store.update { $0.pendingOta = pending }
            func finishRestart() {
                link.updateStatus {
                    $0["bootId"] = "boot-2"
                    $0["runningBuildId"] = pending.targetBuildId
                    $0["fwVersion"] = pending.targetVersion
                    $0["lastOta"] = ["attemptId": pending.attemptId, "targetBuildId": pending.targetBuildId,
                                     "result": "confirmed"]
                }
            }
            if !manual { finishRestart() }
            await controller.connect()
            XCTAssertEqual(link.commandCount("status.get"), 1)
            if manual {
                guard case .pendingVerification = controller.otaProgress.phase else {
                    return XCTFail("重启前不得确认升级完成")
                }
                XCTAssertEqual(try store.load()?.pendingOta, pending)
                finishRestart()
                controller.otaVerifyMaxAttempts = 1
                await controller.verifyPendingOta()
                XCTAssertEqual(link.commandCount("status.get"), 2)
            }
            XCTAssertEqual(controller.otaProgress.phase, .done(pending.targetVersion))
            XCTAssertNil(try store.load()?.pendingOta)
            XCTAssertFalse(link.commandList().contains { $0.hasPrefix("ota.") })
            XCTAssertTrue(link.otaFramesSnapshot().isEmpty)
            XCTAssertFalse(controller.isUiBusy)
        }
    }

    func testControllerOtaConfirmedRollbackPendingAndLegacyGates() async throws {
        // 1. Confirmed only after same board, new boot, runningBuild==targetBuild, VALID, confirmed.
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setOtaEndMode("confirmed")
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        let bin = makeSyntheticFirmwareBin(size: 450, version: "9.9.9", buildByte: 0x42)
        XCTAssertNil(controller.prepareFirmware(BoardFirmwareOta.validate(data: bin)))
        XCTAssertNotNil(controller.firmwareImage)
        controller.otaVerifyIntervalNs = 1_000_000
        controller.otaVerifyMaxAttempts = 5

        await controller.startFirmwareUpdate()
        guard case .done(let version) = controller.otaProgress.phase else {
            return XCTFail("满足全部回读条件应 .done，实际 \(controller.otaProgress.phase)")
        }
        let imageVersion = try XCTUnwrap(controller.firmwareImage?.version)
        XCTAssertEqual(version, "9.9.9")
        XCTAssertEqual(version, imageVersion)
        XCTAssertEqual(link.commandCount("ota.begin"), 1)
        XCTAssertEqual(link.commandCount("ota.end"), 1)
        XCTAssertEqual(link.commandCount("ota.abort"), 0)
        XCTAssertNil(try BoardKeyStore(layout: layout).load()?.pendingOta, "确认后清理 pendingOta 元数据")

        // Project mismatch rejected on import.
        let wrongProjBin = makeSyntheticFirmwareBin(size: 450, version: "9.9.9", project: "other_project", buildByte: 0x43)
        XCTAssertNotNil(controller.prepareFirmware(BoardFirmwareOta.validate(data: wrongProjBin)))
        XCTAssertNil(controller.firmwareImage)

        // 2. Rolled back only same round rolledBack + beforeBuild + new boot.
        let layoutRb = try makeLayout()
        let linkRb = SimulatedBoardLink()
        linkRb.setOtaEndMode("rolledBack")
        let controllerRb = try makeController(layout: layoutRb, link: linkRb)
        await controllerRb.connect()
        controllerRb.otaVerifyIntervalNs = 1_000_000
        XCTAssertNil(controllerRb.prepareFirmware(BoardFirmwareOta.validate(data: makeSyntheticFirmwareBin(size: 300, version: "2.0.0", buildByte: 0x77))))
        await controllerRb.startFirmwareUpdate()
        if case .rolledBack = controllerRb.otaProgress.phase {} else {
            XCTFail("同轮 rolledBack 且运行回旧构建应报告回滚，实际 \(controllerRb.otaProgress.phase)")
        }
        XCTAssertNil(try BoardKeyStore(layout: layoutRb).load()?.pendingOta)

        // 3. PENDING_VERIFY + maintenance=boot -> pendingVerification, never .done, metadata kept, single upload.
        let layoutPv = try makeLayout()
        let linkPv = SimulatedBoardLink()
        linkPv.setOtaEndMode("pendingVerify")
        let controllerPv = try makeController(layout: layoutPv, link: linkPv)
        await controllerPv.connect()
        controllerPv.otaVerifyIntervalNs = 1_000_000
        controllerPv.otaVerifyMaxAttempts = 3
        XCTAssertNil(controllerPv.prepareFirmware(BoardFirmwareOta.validate(data: makeSyntheticFirmwareBin(size: 300, version: "2.1.0", buildByte: 0x78))))
        await controllerPv.startFirmwareUpdate()
        if case .pendingVerification = controllerPv.otaProgress.phase {} else {
            XCTFail("PENDING_VERIFY 首启自检未完成只能报待核对，实际 \(controllerPv.otaProgress.phase)")
        }
        XCTAssertEqual(linkPv.commandCount("ota.begin"), 1, "自检未完成绝不自动重传")
        XCTAssertNotNil(try BoardKeyStore(layout: layoutPv).load()?.pendingOta, "待核对升级保留本地元数据供稍后只读核对")

        // 4. Maintenance=calibration blocks OTA on normal management connection gate.
        let layoutCal = try makeLayout()
        let linkCal = SimulatedBoardLink()
        let controllerCal = try makeController(layout: layoutCal, link: linkCal)
        await controllerCal.connect()
        XCTAssertNil(controllerCal.prepareFirmware(BoardFirmwareOta.validate(data: makeSyntheticFirmwareBin(size: 300, version: "2.1.0", buildByte: 0x79))))
        linkCal.updateStatus { $0["maintenance"] = "calibration" }
        await controllerCal.refresh()
        XCTAssertFalse(controllerCal.canUpgradeNow)
        await controllerCal.startFirmwareUpdate()
        XCTAssertEqual(linkCal.commandCount("ota.begin"), 0)
        XCTAssertNotNil(controllerCal.errorMessage)

        // 5. ota.end explicit rejection -> failure & no pendingOta retained as unverified switch; ota.abort allowed pre-switch.
        let layoutRej = try makeLayout()
        let linkRej = SimulatedBoardLink()
        linkRej.setOtaEndMode("reject")
        let controllerRej = try makeController(layout: layoutRej, link: linkRej)
        await controllerRej.connect()
        controllerRej.otaVerifyIntervalNs = 1_000_000
        XCTAssertNil(controllerRej.prepareFirmware(BoardFirmwareOta.validate(data: makeSyntheticFirmwareBin(size: 300, version: "2.2.0", buildByte: 0x7A))))
        await controllerRej.startFirmwareUpdate()
        if case .failed = controllerRej.otaProgress.phase {} else {
            XCTFail("ota.end 被板端明确拒绝应 .failed，实际 \(controllerRej.otaProgress.phase)")
        }
        XCTAssertNil(try BoardKeyStore(layout: layoutRej).load()?.pendingOta)
    }

    // MARK: Factory reset progress & verification

    func testFactoryResetPartialLostReplyOldKeyAndVerifiedPaths() async throws {
        // Partial failure -> local record kept, pendingFactoryReset flag cleared, errorMessage set, still connected.
        let layout1 = try makeLayout()
        let link1 = SimulatedBoardLink()
        link1.setFactoryResetMode("partial")
        let c1 = try makeController(layout: layout1, link: link1)
        await c1.connect()
        await c1.factoryReset()
        XCTAssertNotNil(try BoardKeyStore(layout: layout1).load(), "部分失败绝不能删本机管理密钥")
        XCTAssertEqual(try BoardKeyStore(layout: layout1).load()?.pendingFactoryReset, false)
        XCTAssertNotNil(c1.errorMessage)
        XCTAssertFalse(c1.resetPendingVerification)

        // Explicit board error -> also local record kept.
        let layoutE = try makeLayout()
        let linkE = SimulatedBoardLink()
        linkE.setFactoryResetMode("explicitError")
        let cE = try makeController(layout: layoutE, link: linkE)
        await cE.connect()
        await cE.factoryReset()
        XCTAssertNotNil(try BoardKeyStore(layout: layoutE).load())
        XCTAssertNotNil(cE.errorMessage)

        // Lost reply -> pendingFactoryReset stays true, local record kept, service closed, snapshot kept.
        let layout2 = try makeLayout()
        let link2 = SimulatedBoardLink()
        link2.setFactoryResetMode("dropReply")
        let c2 = try makeController(layout: layout2, link: link2)
        await c2.connect()
        await c2.factoryReset()
        XCTAssertNil(c2.service)
        XCTAssertEqual(c2.phase, .idle)
        let rec2 = try BoardKeyStore(layout: layout2).load()
        XCTAssertNotNil(rec2)
        XCTAssertEqual(rec2?.pendingFactoryReset, true)
        XCTAssertTrue(c2.resetPendingVerification)

        // Accepted reset, but old admin key still accepted after reboot -> keep record, clear pending flag, errorMessage.
        let layout3 = try makeLayout()
        let link3 = SimulatedBoardLink()
        link3.setFactoryResetMode("keepOldKey")
        let c3 = try makeController(layout: layout3, link: link3)
        await c3.connect()
        await c3.factoryReset()
        XCTAssertNotNil(try BoardKeyStore(layout: layout3).load())
        XCTAssertEqual(try BoardKeyStore(layout: layout3).load()?.pendingFactoryReset, false)
        XCTAssertNotNil(c3.errorMessage)
        XCTAssertFalse(c3.resetPendingVerification)

        // Accepted reset, old admin key positively rejected (authRequired) after reboot -> delete local record.
        let layout4 = try makeLayout()
        let link4 = SimulatedBoardLink()
        link4.setFactoryResetMode("ok")
        let c4 = try makeController(layout: layout4, link: link4)
        await c4.connect()
        await c4.factoryReset()
        XCTAssertNil(try BoardKeyStore(layout: layout4).load(), "核对板端已清空旧管理密钥后才删除本机记录")
        XCTAssertNil(c4.record)
        XCTAssertEqual(c4.phase, .needsBinding)
        XCTAssertFalse(c4.resetPendingVerification)
    }

    // MARK: Flow ack readback & pair / device behaviors

    func testControllerAcknowledgeQuotaRequiresReadbackTrippedFalse() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        link.setFlowTripped(true)
        await controller.refresh()
        XCTAssertTrue(controller.status?.flow?.tripped == true)

        let before = link.commandList().count
        await controller.acknowledgeQuota()
        XCTAssertEqual(Array(link.commandList().dropFirst(before)), ["flow.ackTrip", "status.get"])
        XCTAssertEqual(controller.status?.flow?.tripped, false)
        XCTAssertNotNil(controller.notice)
        XCTAssertNil(controller.errorMessage)

        link.setFlowTripped(true)
        link.setAckTripLeavesTripped(true)
        let retry = link.commandList().count
        await controller.acknowledgeQuota()
        XCTAssertEqual(Array(link.commandList().dropFirst(retry)), ["flow.ackTrip", "status.get"])
        XCTAssertEqual(controller.status?.flow?.tripped, true)
        XCTAssertNotNil(controller.errorMessage)
        XCTAssertNil(controller.notice)

        link.setStatus("flow", ["sinceAck": 0])
        await controller.acknowledgeQuota()
        XCTAssertNil(controller.status?.flow, "缺少明确的停用标志不能视为已解除")
        XCTAssertNotNil(controller.errorMessage)
        XCTAssertNil(controller.notice)

        link.setAckTripLeavesTripped(false)
        link.setStatus("storageState", "degraded")
        await controller.acknowledgeQuota()
        XCTAssertEqual(controller.status?.flow?.tripped, false)
        XCTAssertNotNil(controller.errorMessage, "存储状态异常时不能报告成功")
        XCTAssertNil(controller.notice)
    }

    func testStatusReadbackKeepsTargetMatchAndCheckQuotaTargeted() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        XCTAssertEqual(controller.status?.targetMatch, .match)

        link.setFlowTripped(true)
        await controller.refresh()
        XCTAssertEqual(controller.status?.targetMatch, .match)

        await controller.acknowledgeQuota()
        XCTAssertEqual(controller.status?.flow?.tripped, false)
        XCTAssertEqual(controller.status?.targetMatch, .match, "解除流量限制后的回读必须保留目标核对")
        XCTAssertEqual(link.stringParam("status.get", "expectedVin"), sessionVin)
        XCTAssertEqual(link.stringParam("status.get", "expectedAccountId"), sessionAccount)

        controller.updateDraft { $0.enterRssi = -66; $0.exitRssi = -72 }
        await controller.saveConfig()
        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(controller.status?.targetMatch, .match, "保存设置后的回读必须保留目标核对")
        XCTAssertEqual(link.intParam("config.set", "expectedRev"), 3)

        // 无目标参数的板端状态不应抹掉同板同代次已核对的目标结果。
        var unfiltered = try XCTUnwrap(controller.status)
        unfiltered.targetMatch = .unknown
        controller.applyStatusSnapshot(unfiltered)
        XCTAssertEqual(controller.status?.targetMatch, .match, "同板同配置代次的无目标回读不得降级已知 targetMatch")

        // 板端配置代次变化后不再沿用旧结论。
        var changedRev = unfiltered
        changedRev.cloudRev = (unfiltered.cloudRev ?? 0) + 1
        controller.applyStatusSnapshot(changedRev)
        XCTAssertEqual(controller.status?.targetMatch, .unknown, "cloudRev 变化后不得保留旧的 match 结论")
    }

    func testRebindPreservesPendingMetadataOnlyForSameBoard() async throws {
        let layout1 = try makeLayout()
        let link1 = SimulatedBoardLink()
        let c1 = try makeController(layout: layout1, link: link1, preBindRecord: false)
        await c1.connect()
        XCTAssertEqual(c1.phase, .needsBinding)
        let pending = BoardPendingOta(
            attemptId: "attempt-old", boardId: link1.boardId, preBootId: "boot-1",
            beforeBuildId: String(repeating: "a", count: 64), targetBuildId: String(repeating: "b", count: 64),
            targetProject: "gwmkey_c3", targetVersion: "2.0.0", otaEndSent: true, createdAtMs: 1
        )
        let old = BoardKeyRecord(
            adminKeyHex: String(repeating: "1", count: 64), peripheralId: "old-peripheral", label: "旧钥匙",
            updatedAtMs: 1, boardId: link1.boardId, pendingOta: pending
        )
        try BoardKeyStore(layout: layout1).save(old)
        c1.record = old
        await c1.bindNewBoard()
        let saved = try XCTUnwrap(try BoardKeyStore(layout: layout1).load())
        XCTAssertNotEqual(saved.adminKeyHex, old.adminKeyHex)
        XCTAssertEqual(saved.pendingOta?.attemptId, "attempt-old", "同一台板重新绑定不得丢失未完成核对记录")
        XCTAssertEqual(saved.boardId, link1.boardId)
        XCTAssertEqual(saved.label, "旧钥匙")
        XCTAssertFalse(c1.bindingSavePending)

        let layout2 = try makeLayout()
        let link2 = SimulatedBoardLink()
        let c2 = try makeController(layout: layout2, link: link2, preBindRecord: false)
        await c2.connect()
        let pendingOther = BoardPendingOta(
            attemptId: "attempt-other", boardId: "OTHER-BOARD", preBootId: "boot-old",
            beforeBuildId: String(repeating: "a", count: 64), targetBuildId: String(repeating: "b", count: 64),
            targetProject: "gwmkey_c3", targetVersion: "2.0.0", otaEndSent: true, createdAtMs: 1
        )
        let oldOther = BoardKeyRecord(
            adminKeyHex: String(repeating: "2", count: 64), updatedAtMs: 1,
            boardId: "OTHER-BOARD", pendingOta: pendingOther
        )
        try BoardKeyStore(layout: layout2).save(oldOther)
        c2.record = oldOther
        await c2.bindNewBoard()
        let saved2 = try XCTUnwrap(try BoardKeyStore(layout: layout2).load())
        XCTAssertNil(saved2.pendingOta, "不同板子的旧待核对记录必须清除")
        XCTAssertEqual(saved2.boardId, link2.boardId)
        XCTAssertTrue(c2.notice?.contains("已绑定新设备") == true)
    }

    // MARK: CoreBluetooth pure helpers (no radio touched)

    func testCoreBluetoothStaticHelpersAndFraming() {
        let firstJSON = #"{"id":1,"ok":true}"#
        let two = Data((firstJSON + firstJSON).utf8)
        XCTAssertEqual(CoreBluetoothBoardConnection.firstJSONObjectLength(in: two), firstJSON.utf8.count)

        var partial = Data(#"{"cmd":"sta"#.utf8)
        XCTAssertNil(CoreBluetoothBoardConnection.firstJSONObjectLength(in: partial))
        partial.append(Data(#"tus.get","params":{"s":"a}{\"q\"}"}}"#.utf8))
        let len = CoreBluetoothBoardConnection.firstJSONObjectLength(in: partial)
        XCTAssertEqual(len, partial.count)
        if let len {
            let firstObj = try? JSONSerialization.jsonObject(with: partial.subdata(in: 0 ..< len))
            XCTAssertNotNil(firstObj as? [String: Any])
        }

        XCTAssertNil(CoreBluetoothBoardConnection.firstJSONObjectLength(in: Data("[1,2,3]".utf8)))
        XCTAssertNil(CoreBluetoothBoardConnection.firstJSONObjectLength(in: Data("".utf8)))

        XCTAssertEqual(CoreBluetoothBoardConnection.normalizedAdvertisedName("GWM-Key C3\0\0"), "GWM-Key C3")
        XCTAssertEqual(CoreBluetoothBoardConnection.normalizedAdvertisedName(nil), "")
        XCTAssertTrue(CoreBluetoothBoardConnection.isBoardAdvertisement(name: "GWM-Key C3\0", serviceUUIDs: nil))
        XCTAssertFalse(CoreBluetoothBoardConnection.isBoardAdvertisement(name: "OtherDevice", serviceUUIDs: nil))
        XCTAssertEqual(CoreBluetoothBoardConnection.timeoutSeconds(for: "cloud.renewNow"), 60)
        XCTAssertEqual(CoreBluetoothBoardConnection.timeoutSeconds(for: "modem.status"), 45)
        XCTAssertEqual(CoreBluetoothBoardConnection.timeoutSeconds(for: "ota.end"), 30)
        XCTAssertEqual(CoreBluetoothBoardConnection.timeoutSeconds(for: "status.get"), 15)
    }
}

private final class SessionMutationBox: @unchecked Sendable {
    private let lock = NSLock()
    private let layout: StorageLayout
    private let vin: String
    private var mutated = false

    init(layout: StorageLayout, vin: String) {
        self.layout = layout
        self.vin = vin
    }

    func mutateOnce() {
        lock.lock()
        if mutated {
            lock.unlock()
            return
        }
        mutated = true
        lock.unlock()

        let current = try? SessionStore(layout: layout).load()
        guard var session = current else { return }
        session.sessionRevision += 1
        session.updatedAtMs += 1
        session.vin = vin
        try? AtomicJSONStore(layout: layout).save(session, to: SessionStore.fileName)
    }
}
