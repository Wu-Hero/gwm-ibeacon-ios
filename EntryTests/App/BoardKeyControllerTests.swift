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

    private func saveSession(_ layout: StorageLayout, vin: String? = nil, revision: Int = 1, epoch: String = "epoch-1", status: SessionStatus = .active, account: String? = nil) throws {
        let session = SessionFile(
            identityEpoch: epoch, sessionRevision: revision, status: status, ssoId: account ?? sessionAccount,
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

    func testBondedFirstConnectReinstallAndStaleCandidateNeverWriteAKey() async throws {
        let layout = try makeLayout(), link = SimulatedBoardLink()
        let store = BoardKeyStore(layout: layout)
        link.setReplyData("hello", ["managementMode": "bonded"])
        let c = try makeController(layout: layout, link: link, preBindRecord: false)
        await c.connect()
        XCTAssertEqual(link.commandList(), ["hello", "status.get", "event.subscribe"])
        XCTAssertTrue(c.connected)
        let saved = try XCTUnwrap(try store.load())
        XCTAssertNil(saved.adminKeyHex)
        XCTAssertNil(saved.stagedAdminKeyHex)
        XCTAssertEqual(saved.boardId, link.boardId)
        XCTAssertEqual(saved.phoneId, "phone-aaaa1111")
        XCTAssertTrue(c.handoverText.contains("5 秒"))
        await c.disconnect()
        try store.remove()
        await c.connect()
        XCTAssertTrue(c.connected)
        await c.disconnect()
        let old = String(repeating: "1", count: 64), candidate = String(repeating: "2", count: 64)
        try store.update { $0.adminKeyHex = old; $0.stagedAdminKeyHex = candidate }
        await c.connect()
        XCTAssertTrue(c.canEditBoard)
        XCTAssertEqual(try store.load()?.adminKeyHex, old)
        XCTAssertEqual(try store.load()?.stagedAdminKeyHex, candidate)
        XCTAssertEqual(link.commandCount("hello"), 3)
        XCTAssertEqual(link.commandCount("auth"), 0)
        XCTAssertTrue(link.adminKeyList().isEmpty)
    }

    func testBondedWrongBoardOrPhoneAndConcurrentFirstSavePreserveDisk() async throws {
        let layout = try makeLayout(), link = SimulatedBoardLink()
        let store = BoardKeyStore(layout: layout)
        let other = BoardKeyRecord(updatedAtMs: 17, boardId: "other-board")
        link.setReplyData("hello", ["managementMode": "bonded"])
        let c = try makeController(layout: layout, link: link, preBindRecord: false)
        link.setAfterStatus { try? store.save(other) }
        await c.connect()
        XCTAssertFalse(c.connected)
        link.setAfterStatus(nil)
        await c.connect()
        XCTAssertFalse(c.connected)
        XCTAssertEqual(try store.load(), other)
        try store.update { $0.boardId = link.boardId; $0.phoneId = "other-phone" }
        await c.connect()
        XCTAssertFalse(c.connected)
        XCTAssertEqual(try store.load()?.phoneId, "other-phone")
        XCTAssertEqual(link.commandCount("event.subscribe"), 0)
        XCTAssertTrue(link.adminKeyList().isEmpty)
    }

    func testBondedResetUsesNewGenerationOrUnchangedBaselineWithoutWritingAKey() async throws {
        for mode in ["dropBeforeBoard", "dropReply"] {
            let layout = try makeLayout(), link = SimulatedBoardLink()
            link.setReplyData("hello", ["managementMode": "bonded"])
            link.setFactoryResetMode(mode)
            let c = try makeController(layout: layout, link: link, preBindRecord: false)
            await c.connect()
            let before = try XCTUnwrap(c.status?.initGeneration)
            await c.factoryReset()
            XCTAssertTrue(c.resetPendingVerification)
            await c.connect()
            XCTAssertTrue(c.connected)
            XCTAssertFalse(c.resetPendingVerification)
            XCTAssertEqual(c.status?.initGeneration, mode == "dropReply" ? before + 1 : before)
            XCTAssertEqual(link.commandCount("factoryReset"), 1)
            XCTAssertEqual(link.commandCount("auth"), 0)
            XCTAssertTrue(link.adminKeyList().isEmpty)
        }
    }

    func testBondedFirstInstallSavesProofBeforeAckWithoutManagementBinding() async throws {
        let layout = try makeLayout(), link = SimulatedBoardLink()
        link.setStatus("caps", 2)
        link.setOtaEndMode("firstInstall")
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        XCTAssertNil(c.prepareFirmware(BoardFirmwareOta.validate(data: makeSyntheticFirmwareBin())))
        await c.startFirmwareUpdate(confirmedFirstInstall: true)
        link.setReplyData("hello", ["managementMode": "bonded"])
        link.setCommandError("install.ack", code: "busy")
        await c.connect()
        let saved = try XCTUnwrap(try BoardKeyStore(layout: layout).load())
        XCTAssertNil(saved.pendingOta)
        XCTAssertNotNil(saved.pendingInstallAck)
        XCTAssertEqual(link.commandCount("install.ack"), 1)
        XCTAssertEqual(link.commandCount("auth"), 1)
        XCTAssertTrue(link.adminKeyList().isEmpty)
    }

    func testBondedManualOtaExitRequiresDisconnectedReadAndRetainsUnprovenAttempt() async throws {
        for disconnected in [false, true] {
            let layout = try makeLayout(), link = SimulatedBoardLink()
            link.setReplyData("hello", ["managementMode": "bonded"])
            link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
            let c = try makeController(layout: layout, link: link, preBindRecord: false)
            await c.connect()
            let pending = BoardPendingOta(
                attemptId: UUID().uuidString, boardId: link.boardId, preBootId: "boot-1",
                beforeBuildId: String(repeating: "a", count: 64), targetBuildId: String(repeating: "b", count: 64),
                targetProject: "gwmkey_c3", targetVersion: "9.9.9", otaEndSent: true, createdAtMs: 1,
                firstInstall: false, previousGeneration: 1
            )
            let store = BoardKeyStore(layout: layout)
            try store.update { $0.pendingOta = pending }
            c.record = try store.load()
            link.setDisconnectConfirmed(disconnected)
            XCTAssertTrue(c.canPrepareManualExit)
            let before = link.commandList().count
            let prompt = await c.prepareManualExit()
            XCTAssertNil(prompt)
            let sent = Array(link.commandList().dropFirst(before))
            XCTAssertEqual(sent, disconnected ? ["hello", "status.get", "event.subscribe"] : [])
            XCTAssertEqual(try store.load()?.pendingOta, pending)
        }
    }

    func testConnectBindAndRootNavigationLifecycle() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let controller = try makeController(layout: layout, link: link)

        await controller.connect()
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertTrue(controller.connected)
        XCTAssertNotNil(controller.status)
        XCTAssertEqual(controller.status?.savedConfig, BoardConfig())
        XCTAssertEqual(controller.currentPhone?.id, "phone-aaaa1111")
        XCTAssertTrue(controller.devices.isEmpty)
        for command in ["config.get", "devices.list", "log.list", "modem.status", "cloud.renewNow"] {
            XCTAssertEqual(link.commandCount(command), 0, "首页不应请求 \(command)")
        }
        await controller.loadPhones()
        XCTAssertEqual(controller.devices.count, 2)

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
        XCTAssertNotNil(controller.offlineSnapshot)
        XCTAssertNil(controller.status)
        XCTAssertTrue(controller.devices.isEmpty)

        // Reconnect works again (connection recovery never deletes binding record).
        controller.rootAppeared()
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

        // A handover is not an ordinary pairing window, and must not immediately query the releasing slot.
        link.setOpenFails(false)
        await controller.connect()
        XCTAssertEqual(controller.phase, .ready)
        await controller.addPhone()
        let clockNow = controller.nowMs
        XCTAssertEqual(link.commandList().last, "pair.add")
        XCTAssertEqual(link.commandCount("devices.list"), 0)
        controller.handleLinkDropped()
        XCTAssertNotNil(controller.pairWindowNote)
        await controller.connect()
        if let deadline = controller.pairExpiresAtMs {
            XCTAssertEqual(deadline - clockNow, 90_000, accuracy: 5_000)
        } else {
            XCTFail("pairExpiresAtMs 应根据板端 remainingMs 设置")
        }
        await controller.closePairWindow()
        XCTAssertNil(controller.pairExpiresAtMs)
        XCTAssertEqual(link.commandCount("pair.stop"), 1)
    }

    // MARK: Policy, mutual exclusion and readback

    func testBusyMutexBlocksConcurrentWritesAndRefresh() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let controller = try makeController(layout: layout, link: link)
        link.setFlowTripped(true)
        await controller.connect()
        XCTAssertTrue(controller.connected)

        for op in [
            BoardKeyController.Operation.refresh, .ackQuota, .config, .provision, .clearCloud,
            .ota, .device, .pair, .reset,
        ] {
            controller.activeOperation = op
            XCTAssertTrue(controller.isUiBusy)
            let commandsBefore = link.commandList().count

            await controller.refresh()
            await controller.acknowledgeQuota()
            await controller.selectDistance(.near, for: .unlock)
            await controller.setAutomatic(false)
            await controller.addPhone()
            await controller.closePairWindow()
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
        await controller.loadPhones()
        await controller.loadLogs()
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

    func testCannotRemoveCurrentManagementConnection() async throws {
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount)
        let c = try makeController(layout: makeLayout(), link: link)
        await c.connect()
        await c.loadPhones()
        let me = try XCTUnwrap(c.currentPhone)
        XCTAssertTrue(c.canManage(me))
        XCTAssertFalse(c.canRemoveAccess(me))
        await c.update(me, enabled: false)
        await c.forget(me)
        XCTAssertEqual(link.commandCount("devices.update"), 0)
        XCTAssertEqual(link.commandCount("devices.forget"), 0)
        await c.setAutomatic(false)
        XCTAssertEqual(link.commandCount("devices.update"), 1)
        XCTAssertEqual(c.currentPhone?.enabled, true)
    }

    func testSingleSwitchUsesCurrentPhoneAndReadsBackWithoutPullingList() async throws {
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, cloudRev: 4)
        let c = try makeController(layout: makeLayout(), link: link)
        await c.connect()
        let original = try XCTUnwrap(c.currentPhone)
        XCTAssertTrue(original.autoEnabled)
        await c.setAutomatic(false)
        XCTAssertEqual(c.currentPhone?.autoEnabled, false)
        XCTAssertEqual(link.stringParam("devices.update", "id"), original.id)
        XCTAssertEqual(link.intParam("devices.update", "expectedDeviceRev"), original.deviceRev)
        XCTAssertEqual(link.intParam("devices.update", "expectedCloudRev"), 4)
        XCTAssertEqual(link.commandCount("devices.list"), 0)
        await c.setAutomatic(true)
        XCTAssertEqual(c.currentPhone?.autoEnabled, true)
        XCTAssertEqual(link.stringParam("devices.update", "expectedVin"), sessionVin)
        XCTAssertEqual(link.stringParam("devices.update", "expectedAccountId"), sessionAccount)
        XCTAssertEqual(link.commandCount("devices.update"), 2)
        XCTAssertNil(c.errorMessage)
        await c.loadPhones()
        let other = try XCTUnwrap(c.devices.first { $0.id != original.id })
        await c.update(other, autoEnabled: !other.autoEnabled)
        XCTAssertEqual(c.devices.first { $0.id == other.id }?.autoEnabled, !other.autoEnabled)
        XCTAssertEqual(c.currentPhone?.autoEnabled, true)
        let beforeDisable = try XCTUnwrap(c.devices.first { $0.id == other.id })
        await c.update(beforeDisable, enabled: false)
        let disabled = try XCTUnwrap(c.devices.first { $0.id == other.id })
        XCTAssertFalse(disabled.enabled)
        await c.update(disabled, enabled: true)
        XCTAssertTrue(c.devices.first { $0.id == other.id }?.enabled == true)
        XCTAssertEqual(c.devices.first { $0.id == other.id }?.autoEnabled, false)
        XCTAssertEqual(link.stringParam("devices.update", "expectedVin"), sessionVin)
        XCTAssertEqual(link.stringParam("devices.update", "expectedAccountId"), sessionAccount)
        let sent = link.commandCount("devices.update")
        await c.update(other, autoEnabled: !other.autoEnabled)
        XCTAssertEqual(link.commandCount("devices.update"), sent, "拒绝旧版本的名单记录")
    }

    func testOffRemainsAvailableWhenVehicleChangesButEnablingRequiresFreshMatch() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        await c.setAutomatic(false)
        try saveSession(layout, vin: "VIN99999999999999", revision: 2, epoch: "epoch-2")
        await c.setAutomatic(true)
        XCTAssertEqual(link.commandCount("devices.update"), 1)
        XCTAssertEqual(c.currentPhone?.autoEnabled, false)
        XCTAssertNotEqual(c.status?.targetMatch, .match)
        try saveSession(layout)
        await c.refresh()
        await c.setAutomatic(true)
        link.setProvisionedState(vin: "VIN99999999999999", account: sessionAccount)
        await c.refresh()
        XCTAssertEqual(c.status?.targetMatch, .mismatch)
        await c.setAutomatic(false)
        XCTAssertEqual(c.currentPhone?.autoEnabled, false)
        XCTAssertEqual(link.commandCount("devices.update"), 3)
    }

    func testOfflineSnapshotUsesReceiptTimeAndBothIdentities() async throws {
        let box = ClockBox(1_700_000_000_000)
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let c = try makeController(layout: layout, link: link, clockBox: box)
        await c.connect()
        box.now += 60_000
        c.handleLinkDropped()
        XCTAssertEqual(c.offlineSnapshot?.receivedAtMs, box.now - 60_000)
        XCTAssertFalse(c.canEditBoard)
        let saved = try XCTUnwrap(try BoardKeyStore(layout: layout).load())
        c.record?.phoneId = "another"
        XCTAssertNil(c.offlineSnapshot)
        c.record = saved
        c.record?.boardId = "another"
        XCTAssertNil(c.offlineSnapshot)
        link.setRejectAuth(true)
        await c.connect()
        XCTAssertNil(c.offlineSnapshot)
    }

    func testEveryDirectedDistanceTransitionUsesAtMostTwoWrites() async throws {
        let pairs = BoardDistance.allCases.flatMap { unlock in
            BoardDistance.allCases.map { BoardConfig(unlockDistance: unlock, lockDistance: $0) }.filter(\.isValid)
        }
        var checked = 0
        for from in pairs {
            for to in pairs where to != from {
                let link = SimulatedBoardLink()
                link.updateStatus {
                    $0["unlockDistance"] = from.unlockDistance.rawValue
                    $0["lockDistance"] = from.lockDistance.rawValue
                    $0["effectiveUnlockDistance"] = from.unlockDistance.rawValue
                    $0["effectiveLockDistance"] = from.lockDistance.rawValue
                }
                let c = try makeController(layout: makeLayout(), link: link)
                await c.connect()
                if to.unlockDistance > from.lockDistance { await c.selectDistance(to.lockDistance, for: .lock) }
                await c.selectDistance(to.unlockDistance, for: .unlock)
                await c.selectDistance(to.lockDistance, for: .lock)
                XCTAssertEqual(c.confirmedDistances, to)
                XCTAssertLessThanOrEqual(link.commandCount("config.set"), 2)
                checked += 1
            }
        }
        XCTAssertEqual(checked, 30)
    }

    func testProvisionedBoardCanBeManagedAndSyncedWithoutForcedRenewal() async throws {
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount)
        link.setStatus("tokens", ["accessDays": 0, "securityDays": 0])
        link.setStatus("controlReady", false)
        link.setCommandError("cloud.renewNow", code: "cloudOffline")
        let c = try makeController(layout: makeLayout(), link: link)
        await c.connect()
        XCTAssertEqual(c.phase, .ready)
        XCTAssertTrue(c.canEditBoard)
        XCTAssertTrue(c.canProvisionCloud)
        XCTAssertFalse(c.autoControlAllowed)
        await c.provisionCloud()
        XCTAssertEqual(c.lastCloudOutcome?.isConfirmedSuccess, true)
        XCTAssertEqual(link.commandCount("cloud.commit"), 1)
        await c.disconnect()
        await c.connect()
        XCTAssertTrue(c.connected)
        XCTAssertEqual(link.commandCount("cloud.renewNow"), 0)
    }

    func testForgetUsesBothRevisionsAndNeverReusesAnOldRow() async throws {
        let link = SimulatedBoardLink()
        let c = try makeController(layout: makeLayout(), link: link)
        await c.connect()
        await c.loadPhones()
        let other = try XCTUnwrap(c.devices.last)
        await c.forget(other)
        await c.forget(other)
        XCTAssertEqual(link.commandCount("devices.forget"), 1)
        XCTAssertEqual(link.intParam("devices.forget", "expectedDeviceRev"), other.deviceRev)
        XCTAssertEqual(link.intParam("devices.forget", "expectedCloudRev"), c.status?.cloudRev)
        XCTAssertEqual(c.devices.count, 1)
    }

    func testDistanceButtonsRejectBothIllegalDirectionsAndSaveAPair() async throws {
        let link = SimulatedBoardLink()
        let c = try makeController(layout: makeLayout(), link: link)
        await c.connect()
        await c.setAutomatic(false)
        XCTAssertFalse(c.canSelectDistance(.near, for: .lock))
        XCTAssertFalse(c.canSelectDistance(.far, for: .unlock))
        await c.selectDistance(.near, for: .lock)
        await c.selectDistance(.far, for: .unlock)
        XCTAssertEqual(link.commandCount("config.set"), 0)
        let rev = try XCTUnwrap(c.status?.configRev)
        await c.selectDistance(.far, for: .lock)
        XCTAssertEqual(link.intParam("config.set", "expectedRev"), rev)
        XCTAssertEqual(link.stringParam("config.set", "unlockDistance"), "standard")
        XCTAssertEqual(link.stringParam("config.set", "lockDistance"), "far")
        XCTAssertEqual(c.status?.savedConfig, BoardConfig(unlockDistance: .standard, lockDistance: .far))
        await c.selectDistance(.far, for: .unlock)
        XCTAssertEqual(c.status?.effectiveConfig, BoardConfig(unlockDistance: .far, lockDistance: .far))
        XCTAssertEqual(c.currentPhone?.autoEnabled, false)
        XCTAssertEqual(link.commandCount("config.set"), 2)
        XCTAssertEqual(link.commandCount("config.get"), 0)
        XCTAssertNil(c.errorMessage)
    }

    func testPolicyJournalSurvivesRelaunchAndOnlyFreshEvidenceCanSettleIt() async throws {
        for command in ["config.set", "devices.update", "flow.ackTrip"] {
            let layout = try makeLayout(), link = SimulatedBoardLink()
            link.setProvisionedState(vin: sessionVin, account: sessionAccount)
            if command == "flow.ackTrip" { link.setFlowTripped(true) }
            let app = try makeController(layout: layout, link: link)
            await app.connect()
            let store = BoardKeyStore(layout: layout)
            XCTAssertNotNil(try store.load()?.snapshot)
            link.setStatusFailures(1)
            switch command {
            case "config.set": await app.selectDistance(.near, for: .unlock)
            case "devices.update": await app.setAutomatic(false)
            default: await app.acknowledgeQuota()
            }
            XCTAssertEqual(link.commandCount(command), 1)
            let pending = try XCTUnwrap(try store.load()?.pendingPolicy)
            XCTAssertNil(try store.load()?.snapshot)
            await app.disconnect()
            let other = try makeController(layout: layout, link: link, preBindRecord: false)
            link.setStatus("initGeneration", 2)
            await other.connect()
            XCTAssertTrue(other.policyNeedsVerification)
            XCTAssertFalse(other.canEditBoard)
            await other.disconnect()
            XCTAssertNil(other.offlineSnapshot)
            link.setStatus("initGeneration", 1)
            link.setStatus("slotDeviceId", "unrelated")
            await other.connect()
            XCTAssertEqual(try store.load()?.pendingPolicy, pending)
            await other.disconnect()
            link.setStatus("slotDeviceId", pending.phoneId)
            await other.connect()
            XCTAssertNil(try store.load()?.pendingPolicy)
            XCTAssertFalse(other.policyNeedsVerification)
            await other.disconnect()
            XCTAssertNotNil(other.offlineSnapshot)
            XCTAssertEqual(link.commandCount(command), 1)
        }
    }

    func testRosterAndForgetNeedCompleteListAfterRelaunch() async throws {
        for forget in [false, true] {
            let layout = try makeLayout(), link = SimulatedBoardLink()
            let app = try makeController(layout: layout, link: link)
            await app.connect()
            await app.loadPhones()
            let phone = try XCTUnwrap(app.devices.last)
            let store = BoardKeyStore(layout: layout)
            link.setCommandError("devices.list", code: "busy")
            if forget { await app.forget(phone) } else { await app.renameDevice(phone, to: "fixture") }
            await app.disconnect()
            let other = try makeController(layout: layout, link: link, preBindRecord: false)
            await other.connect()
            await other.refresh()
            XCTAssertEqual(other.unverifiedDeviceID, phone.id)
            XCTAssertNil(try store.load()?.snapshot)
            link.setCommandError("devices.list", code: nil)
            link.setRosterIncomplete(true)
            await other.loadPhones()
            XCTAssertEqual(other.unverifiedDeviceID, phone.id)
            link.setRosterIncomplete(false)
            await other.loadPhones()
            XCTAssertNil(try store.load()?.pendingPolicy)
            XCTAssertNil(other.unverifiedDeviceID)
            XCTAssertEqual(other.devices.contains { $0.id == phone.id }, !forget)
            XCTAssertEqual(link.commandCount(forget ? "devices.forget" : "devices.update"), 1)
        }
    }

    func testPolicyWriteNeedsAtomicJournalAndInterruptedBeforeSendNeverReplays() async throws {
        let layout = try makeLayout(), link = SimulatedBoardLink()
        let app = try makeController(layout: layout, link: link)
        await app.connect()
        let store = BoardKeyStore(layout: layout)
        let saved = try XCTUnwrap(try store.load())
        try store.update { $0.label = "concurrent" }
        await app.setAutomatic(false)
        XCTAssertEqual(link.commandCount("devices.update"), 0)
        XCTAssertEqual(try store.load()?.label, "concurrent")
        try store.save(saved)
        let before = try XCTUnwrap(app.status)
        try app.beginPolicyWrite(.phone, before: before, revision: before.currentDevice?.deviceRev)
        await app.disconnect()
        let next = try makeController(layout: layout, link: link, preBindRecord: false)
        await next.connect()
        XCTAssertTrue(next.currentPhone?.autoEnabled == true)
        XCTAssertNil(try store.load()?.pendingPolicy)
        XCTAssertEqual(link.commandCount("devices.update"), 0)
    }

    func testPolicyLateReadAndFailedSnapshotCommitKeepTheFence() async throws {
        for conflict in [false, true] {
            let layout = try makeLayout(), link = SimulatedBoardLink()
            let app = try makeController(layout: layout, link: link)
            await app.connect()
            let store = BoardKeyStore(layout: layout)
            let read = try XCTUnwrap(app.status)
            let old = try app.beginPolicyWrite(.distance, before: read, revision: read.configRev)
            let original = try XCTUnwrap(try store.load())
            let replacement = try XCTUnwrap(BoardPendingPolicy(scope: .quota, before: read, deviceId: nil, revision: nil))
            let path = layout.url(BoardKeyStore.fileName)
            if conflict { try store.update { $0.pendingPolicy = replacement } }
            else {
                try FileManager.default.removeItem(at: path)
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            }
            await app.refresh()
            XCTAssertTrue(app.policyNeedsVerification)
            XCTAssertFalse(app.canEditBoard)
            XCTAssertNil(app.notice)
            XCTAssertEqual(app.record?.pendingPolicy, old)
            if !conflict {
                try FileManager.default.removeItem(at: path)
                try store.save(original)
            }
            XCTAssertEqual(try store.load()?.pendingPolicy, conflict ? replacement : old)
            await app.disconnect()
            XCTAssertNil(app.offlineSnapshot)
            let other = try makeController(layout: layout, link: link, preBindRecord: false)
            await other.connect()
            XCTAssertNil(try store.load()?.pendingPolicy)
            XCTAssertEqual(link.commandCount("config.set"), 0)
            XCTAssertEqual(link.commandCount("flow.ackTrip"), 0)
        }
    }

    func testDistanceConflictRefreshesWithoutRetryAndReadFailureNeedsVerification() async throws {
        let link = SimulatedBoardLink()
        let c = try makeController(layout: makeLayout(), link: link)
        await c.connect()
        let rev = try XCTUnwrap(c.status?.configRev)
        link.updateStatus { $0["configRev"] = rev + 1; $0["effectiveRev"] = rev + 1 }
        link.setCommandError("config.set", code: "invalid")
        await c.selectDistance(.near, for: .unlock)
        XCTAssertNotNil(c.errorMessage)
        XCTAssertEqual(c.status?.configRev, rev + 1)
        XCTAssertEqual(c.status?.savedConfig, BoardConfig())
        XCTAssertEqual(link.commandCount("config.set"), 1)
        link.setCommandError("config.set", code: nil)
        link.setCommandError("status.get", code: "busy")
        await c.selectDistance(.near, for: .unlock)
        XCTAssertTrue(c.policyNeedsVerification)
        XCTAssertFalse(c.canSelectDistance(.far, for: .lock))
        XCTAssertNil(c.notice)
        link.setCommandError("status.get", code: nil)
        await c.refresh()
        XCTAssertFalse(c.policyNeedsVerification)
        XCTAssertEqual(link.commandCount("config.set"), 2)
    }

    func testRenameOver31BytesRejectedLocallyAnd31ByteAccepted() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        await controller.loadPhones()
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

    func testLegacyUpgradeIsIndependentOfEditingAndUnknownCapsStayReadOnly() async throws {
        for caps in [1, 2, 99] {
            let link = SimulatedBoardLink()
            link.updateStatus { $0["caps"] = caps }
            let c = try makeController(layout: makeLayout(), link: link)
            await c.connect()
            XCTAssertNil(c.prepareFirmware(BoardFirmwareOta.validate(data: makeSyntheticFirmwareBin())))
            XCTAssertEqual(c.canUpgradeNow, caps == 2)
            XCTAssertFalse(c.canEditBoard)
            await c.selectDistance(.near, for: .unlock)
            await c.setAutomatic(false)
            XCTAssertEqual(link.commandCount("devices.update"), 0)
            XCTAssertEqual(link.commandCount("config.set"), 0)
            XCTAssertEqual(link.commandCount("config.get"), 0)
        }
    }

    func testIncompleteAndMismatchedSnapshotsNeverBecomeEditable() async throws {
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, cloudRev: 4)
        link.setStatus("pdpOnline", true)
        let c = try makeController(layout: makeLayout(), link: link)
        await c.connect()
        let initial = try XCTUnwrap(c.status)
        XCTAssertTrue(c.autoControlAllowed)

        c.status?.slotDeviceId = "different-phone"
        XCTAssertNil(c.currentPhone)
        XCTAssertFalse(c.canSelectDistance(.near, for: .unlock))
        XCTAssertFalse(c.autoControlAllowed)

        c.status = initial
        c.status?.currentDevice?.permissionsKnown = false
        XCTAssertNil(c.currentPhone)
        XCTAssertFalse(c.autoControlAllowed)

        c.status = initial
        c.status?.effectiveRev = (initial.configRev ?? 1) - 1
        XCTAssertTrue(c.distancePendingActivation)
        XCTAssertFalse(c.canSelectDistance(.near, for: .unlock))
        XCTAssertFalse(c.autoControlAllowed)

        c.status = initial
        c.status?.savedConfig = nil
        XCTAssertFalse(c.canSelectDistance(.near, for: .unlock))
        XCTAssertFalse(c.autoControlAllowed)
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

        await controller.handleObservedSessionChange()
        XCTAssertEqual(controller.sessionContext.vinTail, "9999")
        XCTAssertEqual(controller.sessionContext.sessionRevision, 2)
        XCTAssertEqual(controller.sessionContext.identityEpoch, "epoch-2")
        XCTAssertNotEqual(controller.status?.targetMatch, .match)

        // Signed-out session disables provisioning capability cleanly.
        try saveSession(layout, revision: 3, epoch: "epoch-3", status: .signedOut)
        await controller.refreshSessionContext()
        XCTAssertFalse(controller.canProvisionCloud)
        XCTAssertFalse(controller.sessionContext.canProvisionCredentials)
        XCTAssertNotNil(controller.provisionBlockReason)
    }

    // MARK: Cloud transactions with fresh on-disk guard

    func testInterruptedCloudManualCloseRequiresFreshEvidenceAndNeverResends() async throws {
        for bonded in [false, true] {
            try await exerciseCloudManualClose(bonded: bonded)
        }
    }

    private func exerciseCloudManualClose(bonded: Bool) async throws {
        for kind in [BoardCloudOperationKind.commit, .clear] {
            let layout = try makeLayout(), link = SimulatedBoardLink()
            if bonded { link.setReplyData("hello", ["managementMode": "bonded"]) }
            link.setProvisionedState(vin: "OLD", account: "other", cloudRev: 4)
            link.updateCurrentDevice { $0["autoEnabled"] = true }
            let first = try makeController(layout: layout, link: link, preBindRecord: !bonded)
            await first.connect()
            let target = try XCTUnwrap(first.sessionContext.target)
            let board = try XCTUnwrap(first.status?.boardId)
            await first.disconnect()
            let store = BoardKeyStore(layout: layout)
            let op = BoardPendingCloudOp(batchId: UUID().uuidString, baseRev: 4, kind: kind,
                boardId: board, targetDigest: kind == .clear ? "clear" : target.digest,
                previousProvisioned: true, commitSent: true, createdAtMs: 1)
            try store.update { $0.pendingCloudOp = op }
            let app = try makeController(layout: layout, link: link, preBindRecord: false, saveSessionFirst: false)
            await app.connect()
            XCTAssertEqual(app.record?.pendingCloudOp, op)
            await app.setAutomatic(false)
            await app.setAutomatic(true)
            XCTAssertEqual(link.commandCount("devices.update"), 1)
            XCTAssertEqual(app.currentPhone?.autoEnabled, false)
            XCTAssertEqual(try store.load()?.pendingCloudOp, op)
            let closes = link.closeCount()
            let prepared = await app.checkCloudEnd()
            let prompt = try XCTUnwrap(prepared)
            XCTAssertEqual(link.closeCount(), closes + 1)
            XCTAssertEqual(link.commandCount("auth"), bonded ? 0 : 3)
            XCTAssertEqual(link.commandCount("hello"), 3)
            XCTAssertTrue(link.adminKeyList().isEmpty)
            XCTAssertEqual(try store.load()?.pendingCloudOp, op, "取消确认不删记录")
            link.setStatus("cloudRev", 7)
            _ = await app.checkCloudEnd(confirming: prompt)
            XCTAssertEqual(try store.load()?.pendingCloudOp, op)
            link.setStatus("cloudRev", 4)
            let again = await app.checkCloudEnd()
            let valid = try XCTUnwrap(again)
            var newer = op
            newer.batchId = UUID().uuidString
            try store.update { $0.pendingCloudOp = newer }
            _ = await app.checkCloudEnd(confirming: valid)
            XCTAssertEqual(try store.load()?.pendingCloudOp, newer)
            try store.update { $0.pendingCloudOp = op }
            link.setStatusFailures(1)
            _ = await app.checkCloudEnd(confirming: valid)
            XCTAssertEqual(try store.load()?.pendingCloudOp, op)
            _ = await app.checkCloudEnd(confirming: valid)
            XCTAssertNil(try store.load()?.pendingCloudOp)
            XCTAssertNil(app.lastCloudOutcome)
            await app.disconnect()
            let next = try makeController(layout: layout, link: link, preBindRecord: false, saveSessionFirst: false)
            await next.connect()
            XCTAssertNil(next.record?.pendingCloudOp)
            for cmd in ["cloud.begin", "cloud.commit", "cloud.clear"] { XCTAssertEqual(link.commandCount(cmd), 0) }
        }
    }

    func testManualCloudEndRefusesDisconnectTimeoutAndMissingPhoneProof() async throws {
        for kind in [BoardCloudOperationKind.commit, .clear] {
            let layout = try makeLayout(), link = SimulatedBoardLink()
            let app = try makeController(layout: layout, link: link)
            await app.connect()
            let target = try XCTUnwrap(app.sessionContext.target)
            let op = BoardPendingCloudOp(batchId: "unconfirmed", baseRev: 4, kind: kind,
                boardId: link.boardId, targetDigest: kind == .clear ? "clear" : target.digest,
                previousProvisioned: false, commitSent: true, createdAtMs: 1)
            await app.disconnect()
            let store = BoardKeyStore(layout: layout)
            try store.update { $0.pendingCloudOp = op }
            await app.connect()
            let auth = link.commandCount("auth")
            link.setDisconnectConfirmed(false)
            let prompt = await app.checkCloudEnd()
            XCTAssertNil(prompt)
            XCTAssertEqual(link.commandCount("auth"), auth)
            XCTAssertEqual(try store.load()?.pendingCloudOp, op)
            link.setDisconnectConfirmed(true)
            await app.disconnect()
            await app.connect()
            link.setStatus("slotDeviceId", "different-phone")
            let missing = await app.checkCloudEnd()
            XCTAssertNil(missing)
            XCTAssertEqual(try store.load()?.pendingCloudOp, op)
            XCTAssertFalse(link.commandList().contains { ["cloud.begin", "cloud.commit", "cloud.clear"].contains($0) })
        }
    }

    func testInterruptedCloudLateReceiptWinsAtConfirmation() async throws {
        for kind in [BoardCloudOperationKind.commit, .clear] {
            let layout = try makeLayout(), link = SimulatedBoardLink()
            link.setProvisionedState(vin: "old-fixture", account: "other", cloudRev: 4)
            let app = try makeController(layout: layout, link: link)
            await app.connect()
            let target = try XCTUnwrap(app.sessionContext.target)
            let op = BoardPendingCloudOp(batchId: UUID().uuidString, baseRev: 4, kind: kind,
                boardId: try XCTUnwrap(app.status?.boardId), targetDigest: target.digest,
                previousProvisioned: true, commitSent: true, createdAtMs: 1)
            await app.disconnect()
            try BoardKeyStore(layout: layout).update { $0.pendingCloudOp = op }
            await app.connect()
            let candidate = await app.checkCloudEnd()
            let checked = try XCTUnwrap(candidate)
            link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: kind == .commit, cloudRev: 5)
            link.setStatus("lastCommit", ["batchId": op.batchId, "result": kind == .commit ? "committed" : "cleared", "rev": 5])
            _ = await app.checkCloudEnd(confirming: checked)
            XCTAssertEqual(app.lastCloudOutcome?.isConfirmedSuccess, true)
            XCTAssertNil(try BoardKeyStore(layout: layout).load()?.pendingCloudOp)
            for cmd in ["cloud.begin", "cloud.commit", "cloud.clear"] { XCTAssertEqual(link.commandCount(cmd), 0) }
        }
    }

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

    func testLegacyBoardBlocksCloudClearQuotaResetAndProvisionInController() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.updateStatus {
            $0["caps"] = 1
            $0["cloudProvisioned"] = true
        }
        link.setFlowTripped(true)
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertEqual(controller.status?.isModernBoard, false)

        await controller.provisionCloud()
        await controller.clearCloud()
        await controller.acknowledgeQuota()
        await controller.factoryReset()
        XCTAssertEqual(link.commandCount("cloud.begin"), 0)
        XCTAssertEqual(link.commandCount("cloud.clear"), 0)
        XCTAssertEqual(link.commandCount("flow.ackTrip"), 0)
        XCTAssertEqual(link.commandCount("factoryReset"), 0)
        XCTAssertFalse(controller.canProvisionCloud)
        XCTAssertFalse(controller.canClearCloud)
        XCTAssertFalse(controller.canFactoryReset)
        XCTAssertFalse(controller.autoControlAllowed)
    }

    // MARK: OTA controller phases & rollback honesty

    func testRelaunchOnlyDiscardsUnsubmittedUploadOnVerifiedOriginalFirmware() async throws {
        let original = String(repeating: "a", count: 64)
        for firstInstall in [true, false] {
            for (endSent, matches) in [(false, true), (false, false), (true, true)] {
                let layout = try makeLayout()
                let link = SimulatedBoardLink()
                link.updateStatus {
                    $0["caps"] = firstInstall ? 2 : 3
                    $0["bootId"] = "boot-original"
                    $0["runningBuildId"] = matches ? original : String(repeating: "c", count: 64)
                    $0["initGeneration"] = 3
                }
                let pending = BoardPendingOta(
                    attemptId: UUID().uuidString, boardId: link.boardId, preBootId: "boot-original",
                    beforeBuildId: original, targetBuildId: String(repeating: "b", count: 64),
                    targetProject: "gwmkey_c3", targetVersion: "9.9.9", otaEndSent: endSent, createdAtMs: 1,
                    firstInstall: firstInstall, previousGeneration: firstInstall ? nil : 3
                )
                let store = BoardKeyStore(layout: layout)
                var record = BoardKeyRecord(adminKeyHex: String(repeating: "1", count: 64), updatedAtMs: 1)
                record.boardId = link.boardId
                record.pendingOta = pending
                try store.save(record)
                let c = try makeController(layout: layout, link: link, preBindRecord: false)
                await c.connect()
                let cleared = !endSent && matches
                XCTAssertEqual(try store.load()?.pendingOta, cleared ? nil : pending)
                XCTAssertEqual(c.requiresRePairing, firstInstall && endSent)
                XCTAssertEqual(c.canBeginMaintenance, cleared)
                XCTAssertEqual(link.commandCount("status.get"), 1)
                XCTAssertFalse(link.commandList().contains { $0.hasPrefix("ota.") || $0 == "setAdminKey" })
                XCTAssertTrue(link.otaFramesSnapshot().isEmpty)
            }
        }
    }

    func testOrdinaryOtaReidentifiesBondedFirmwareAndLegacyRollback() async throws {
        for rollback in [false, true] {
            let layout = try makeLayout(), link = SimulatedBoardLink()
            let c = try makeController(layout: layout, link: link)
            await c.connect()
            XCTAssertEqual(c.managementMode, .legacy)
            let original = try XCTUnwrap(c.record?.adminKeyHex)
            let bin = makeSyntheticFirmwareBin(size: 450, version: "2.0.6", buildByte: 0x42)
            XCTAssertNil(c.prepareFirmware(BoardFirmwareOta.validate(data: bin)))
            c.otaVerifyMaxAttempts = 4
            c.otaVerifyIntervalNs = 1_000_000
            link.setOtaEndMode(rollback ? "pendingVerify" : "confirmed")
            link.setStatusFailures(1)
            link.setReplyData("hello", ["managementMode": "bonded"])
            if rollback {
                // Return the new image's pending first boot once, then drop the link to the old image.
                link.setAfterStatus {
                    link.setAfterStatus(nil)
                    link.setStatusFailures(1)
                    link.setReplyData("hello", nil)
                    link.updateStatus { fields in
                        var last = fields["lastOta"] as? [String: Any] ?? [:]
                        last["result"] = "rolledBack"
                        fields["lastOta"] = last
                        fields["bootId"] = "rollback-boot"
                        fields["runningBuildId"] = String(repeating: "a", count: 64)
                        fields["fwVersion"] = "2.0.3"
                        fields["otaState"] = "VALID"
                        fields["maintenance"] = "normal"
                    }
                }
            }
            await c.startFirmwareUpdate()
            let commands = link.commandList()
            let end = try XCTUnwrap(commands.firstIndex(of: "ota.end"))
            var expected = ["status.get", "hello", "status.get", "event.subscribe"]
            if rollback {
                expected += ["status.get", "hello", "auth", "status.get", "event.subscribe"]
                guard case .rolledBack = c.otaProgress.phase else { return XCTFail("缺少本次回滚核对结果") }
            } else {
                XCTAssertEqual(c.otaProgress.phase, .done("2.0.6"))
            }
            XCTAssertEqual(Array(commands.dropFirst(end + 1)), expected)
            XCTAssertEqual(c.managementMode, rollback ? .legacy : .bonded)
            XCTAssertEqual(link.commandCount("ota.begin"), 1)
            XCTAssertEqual(link.commandCount("ota.end"), 1)
            XCTAssertTrue(link.adminKeyList().isEmpty)
            let saved = try XCTUnwrap(try BoardKeyStore(layout: layout).load())
            XCTAssertNil(saved.pendingOta)
            XCTAssertEqual(saved.adminKeyHex, original)
        }
    }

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

        // 4. A busy maintenance state blocks OTA.
        let layoutCal = try makeLayout()
        let linkCal = SimulatedBoardLink()
        let controllerCal = try makeController(layout: layoutCal, link: linkCal)
        await controllerCal.connect()
        XCTAssertNil(controllerCal.prepareFirmware(BoardFirmwareOta.validate(data: makeSyntheticFirmwareBin(size: 300, version: "2.1.0", buildByte: 0x79))))
        linkCal.updateStatus { $0["maintenance"] = "provision" }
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

    func testFailedOtaManualAndReconnectSettleExactlyOnce() async throws {
        for manual in [false, true] {
            let layout = try makeLayout(), link = SimulatedBoardLink()
            let app = try makeController(layout: layout, link: link)
            let store = BoardKeyStore(layout: layout)
            let pending = BoardPendingOta(attemptId: "ordinary", boardId: link.boardId, preBootId: "boot-1",
                beforeBuildId: String(repeating: "a", count: 64), targetBuildId: String(repeating: "b", count: 64),
                targetProject: "gwmkey_c3", targetVersion: "2.2.0", otaEndSent: true, createdAtMs: 1,
                firstInstall: false, previousGeneration: 1)
            try store.update { $0.boardId = link.boardId; $0.pendingOta = pending }
            await app.connect()
            XCTAssertEqual(try store.load()?.pendingOta, pending)
            link.setStatus("bootId", "boot-2")
            link.setStatus("lastOta", ["attemptId": pending.attemptId, "targetBuildId": pending.targetBuildId, "result": "failed"])
            if manual { await app.verifyPendingOta() }
            else { await app.disconnect(); await app.connect() }
            XCTAssertEqual(app.otaProgress.phase, .failed("本次升级失败，仍运行原固件"))
            XCTAssertNil(try store.load()?.pendingOta)
            await app.disconnect()
            await app.connect()
            XCTAssertTrue(app.canEditBoard)
            XCTAssertFalse(link.commandList().contains { $0.hasPrefix("ota.") })
            XCTAssertTrue(link.otaFramesSnapshot().isEmpty)
        }
    }

    func testOrdinaryFailedOtaClearsFreezeAndRelaunchStaysReadOnly() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setOtaEndMode("failed")
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        controller.otaVerifyIntervalNs = 1_000_000
        XCTAssertNil(controller.prepareFirmware(BoardFirmwareOta.validate(data: makeSyntheticFirmwareBin(size: 320, version: "2.2.0", buildByte: 0x7B))))

        await controller.startFirmwareUpdate()

        XCTAssertEqual(controller.otaProgress.phase, .failed("本次升级失败，仍运行原固件"))
        XCTAssertTrue(controller.otaNotice?.contains("仍运行原固件") == true)
        XCTAssertNil(try BoardKeyStore(layout: layout).load()?.pendingOta, "完整失败证据落盘成功后才解除本笔冻结")
        XCTAssertEqual(link.commandCount("ota.begin"), 1)
        XCTAssertEqual(link.commandCount("ota.end"), 1)
        XCTAssertEqual(link.commandCount("ota.abort"), 0)

        await controller.disconnect()
        let beforeRelaunchOtaWrites = link.commandList().filter { $0.hasPrefix("ota.") }.count
        let relaunched = try makeController(layout: layout, link: link, preBindRecord: false)
        await relaunched.connect()
        XCTAssertNil(relaunched.record?.pendingOta)
        XCTAssertEqual(link.commandList().filter { $0.hasPrefix("ota.") }.count, beforeRelaunchOtaWrites,
                       "重开 App 只读恢复不得重新上传 OTA")
    }

    func testFailedOtaStorageFailureKeepsFreezeAndNeverReportsCleared() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let metadata = BoardPendingOta(
            attemptId: UUID().uuidString, boardId: link.boardId, preBootId: "boot-1",
            beforeBuildId: String(repeating: "a", count: 64), targetBuildId: String(repeating: "b", count: 64),
            targetProject: "gwmkey_c3", targetVersion: "2.2.0", otaEndSent: true, createdAtMs: 1,
            firstInstall: false, previousGeneration: 1
        )
        let persisted = BoardKeyRecord(adminKeyHex: String(repeating: "1", count: 64), updatedAtMs: 1,
                                       boardId: link.boardId, pendingOta: metadata)
        let store = BoardKeyStore(layout: layout)
        try store.save(persisted)
        let controller = try makeController(layout: layout, link: link, preBindRecord: false)
        await controller.connect()

        link.updateStatus {
            $0["bootId"] = "boot-failed"
            $0["runningBuildId"] = metadata.beforeBuildId
            $0["lastOta"] = ["attemptId": metadata.attemptId, "targetBuildId": metadata.targetBuildId, "result": "failed"]
            $0["otaState"] = "VALID"
            $0["maintenance"] = "normal"
        }
        let failedStatus = try XCTUnwrap(BoardJSON.status(link.statusSnapshot()))
        let path = layout.url(BoardKeyStore.fileName)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        await controller.reconcilePersistedMetadataIfNeeded((status: failedStatus, comparedTo: nil))

        XCTAssertEqual(controller.otaProgress.phase, .failed("本次升级失败，仍运行原固件"))
        XCTAssertNotNil(controller.errorMessage, "收尾存储失败不得报告已解除")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
        XCTAssertTrue(link.commandList().filter { $0.hasPrefix("ota.") }.isEmpty, "只读失败收尾不得发送 OTA")

        try FileManager.default.removeItem(at: path)
        try store.save(persisted)
        XCTAssertEqual(try store.load()?.pendingOta, metadata)
    }

    func testLateFailedOtaResultCannotClearNewerPendingAttempt() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let old = BoardPendingOta(
            attemptId: UUID().uuidString, boardId: link.boardId, preBootId: "boot-1",
            beforeBuildId: String(repeating: "a", count: 64), targetBuildId: String(repeating: "b", count: 64),
            targetProject: "gwmkey_c3", targetVersion: "2.2.0", otaEndSent: true, createdAtMs: 1,
            firstInstall: false, previousGeneration: 1
        )
        let newer = BoardPendingOta(
            attemptId: UUID().uuidString, boardId: link.boardId, preBootId: "boot-failed",
            beforeBuildId: String(repeating: "a", count: 64), targetBuildId: String(repeating: "c", count: 64),
            targetProject: "gwmkey_c3", targetVersion: "2.3.0", otaEndSent: true, createdAtMs: 2,
            firstInstall: false, previousGeneration: 1
        )
        let store = BoardKeyStore(layout: layout)
        try store.save(BoardKeyRecord(adminKeyHex: String(repeating: "1", count: 64), updatedAtMs: 1,
                                      boardId: link.boardId, pendingOta: old))
        let controller = try makeController(layout: layout, link: link, preBindRecord: false)
        await controller.connect()
        try store.update { $0.pendingOta = newer }
        link.updateStatus {
            $0["bootId"] = "boot-failed"
            $0["runningBuildId"] = old.beforeBuildId
            $0["lastOta"] = ["attemptId": old.attemptId, "targetBuildId": old.targetBuildId, "result": "failed"]
            $0["otaState"] = "VALID"
            $0["maintenance"] = "normal"
        }
        let oldResult = try XCTUnwrap(BoardJSON.status(link.statusSnapshot()))
        await controller.reconcilePersistedMetadataIfNeeded((status: oldResult, comparedTo: nil))

        XCTAssertNotNil(controller.errorMessage, "迟到结果命中新记录时不得清除")
        XCTAssertEqual(try store.load()?.pendingOta, newer)
        XCTAssertTrue(link.commandList().filter { $0.hasPrefix("ota.") }.isEmpty, "迟到结果只读核对不得发送 OTA")
    }

    func testFirstInstallNeedsRebindAndProofBeforeReplacingRecordThenRetriesOnlyAck() async throws {
        let layout = try makeLayout()
        let store = BoardKeyStore(layout: layout)
        let link = SimulatedBoardLink()
        link.setStatus("caps", 2)
        link.setOtaEndMode("firstInstall")
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        let old = try XCTUnwrap(c.record)
        XCTAssertNil(c.prepareFirmware(BoardFirmwareOta.validate(data: makeSyntheticFirmwareBin())))
        await c.startFirmwareUpdate()
        XCTAssertEqual(link.commandCount("ota.begin"), 0)
        await c.startFirmwareUpdate(confirmedFirstInstall: true)
        let pending = try XCTUnwrap(try store.load()?.pendingOta)
        XCTAssertEqual(pending.firstInstall, true)
        XCTAssertTrue(pending.otaEndSent)
        await c.connect()
        XCTAssertEqual(c.phase, .needsBinding)
        link.setStatus("installProof", nil)
        await c.bindNewBoard()
        XCTAssertEqual(try store.load()?.adminKeyHex, old.adminKeyHex)
        XCTAssertEqual(try store.load()?.pendingOta, pending)
        XCTAssertNotNil(try store.load()?.stagedAdminKeyHex)
        XCTAssertEqual(link.commandCount("install.ack"), 0)
        link.setStatus("installProof", ["attemptId": pending.attemptId, "targetBuildId": pending.targetBuildId])
        link.setCommandError("install.ack", code: "busy")
        let next = try makeController(layout: layout, link: link, preBindRecord: false)
        await next.connect()
        XCTAssertEqual(next.otaProgress.phase, .done(pending.targetVersion))
        XCTAssertNotEqual(try store.load()?.adminKeyHex, old.adminKeyHex)
        XCTAssertNil(try store.load()?.pendingOta)
        XCTAssertNotNil(try store.load()?.pendingInstallAck)
        link.setCommandError("install.ack", code: nil)
        await next.disconnect()
        await next.connect()
        XCTAssertEqual(link.commandCount("install.ack"), 2)
        XCTAssertEqual(link.stringParam("install.ack", "attemptId"), pending.attemptId)
        XCTAssertEqual(link.intParam("install.ack", "initGeneration"), next.status?.initGeneration)
        XCTAssertNil(try store.load()?.pendingInstallAck)
        XCTAssertEqual(link.commandCount("setAdminKey"), 1)
        XCTAssertEqual(link.commandCount("ota.begin"), 1)
    }

    // MARK: Factory reset progress & verification

    func testFactoryResetPartialLostReplyOldKeyAndVerifiedPaths() async throws {
        // Partial erasure is indeterminate, never proof of failure or a safe retry.
        let layout1 = try makeLayout()
        let link1 = SimulatedBoardLink()
        link1.setFactoryResetMode("partial")
        let c1 = try makeController(layout: layout1, link: link1)
        await c1.connect()
        await c1.factoryReset()
        XCTAssertNotNil(try BoardKeyStore(layout: layout1).load(), "部分失败绝不能删本机管理密钥")
        XCTAssertEqual(try BoardKeyStore(layout: layout1).load()?.pendingFactoryReset, true)
        XCTAssertNotNil(c1.errorMessage)
        XCTAssertTrue(c1.resetPendingVerification)

        // Storage failure reply -> pending retained, local record kept.
        let layoutE = try makeLayout()
        let linkE = SimulatedBoardLink()
        linkE.setFactoryResetMode("storageFailure")
        let cE = try makeController(layout: layoutE, link: linkE)
        await cE.connect()
        await cE.factoryReset()
        XCTAssertNotNil(try BoardKeyStore(layout: layoutE).load())
        XCTAssertEqual(try BoardKeyStore(layout: layoutE).load()?.pendingFactoryReset, true)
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

        // Old key still accepted: no proof of reset and no second automatic erase.
        let layout3 = try makeLayout()
        let link3 = SimulatedBoardLink()
        link3.setFactoryResetMode("keepOldKey")
        let c3 = try makeController(layout: layout3, link: link3)
        await c3.connect()
        await c3.factoryReset()
        await c3.connect()
        XCTAssertTrue(c3.resetPendingVerification)
        XCTAssertFalse(c3.canFactoryReset)
        XCTAssertEqual(link3.commandCount("factoryReset"), 1)

        // Auth rejection alone cannot settle a reset, even on the same peripheral.
        let layout4 = try makeLayout()
        let link4 = SimulatedBoardLink()
        link4.setFactoryResetMode("ok")
        let c4 = try makeController(layout: layout4, link: link4)
        await c4.connect()
        let oldKey = c4.record?.adminKeyHex
        await c4.factoryReset()
        await c4.connect()
        XCTAssertEqual(c4.phase, .needsBinding)
        XCTAssertEqual(c4.record?.adminKeyHex, oldKey)
        link4.setStatus("initGeneration", 1)
        await c4.bindNewBoard()
        XCTAssertEqual(c4.record?.adminKeyHex, oldKey)
        XCTAssertTrue(c4.resetPendingVerification)
        link4.setStatus("initGeneration", 2)
        await c4.disconnect()
        await c4.connect()
        XCTAssertFalse(c4.resetPendingVerification)
        XCTAssertNotEqual(try BoardKeyStore(layout: layout4).load()?.adminKeyHex, oldKey)
        XCTAssertEqual(c4.currentPhone?.autoEnabled, false)
        XCTAssertEqual(link4.commandCount("factoryReset"), 1)
    }


    func testFactoryResetNotReachedRecoversOnReconnectAndCanEditAgain() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setFactoryResetMode("dropBeforeBoard")
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        XCTAssertTrue(controller.canFactoryReset)
        let baselineGeneration = controller.status?.initGeneration
        let baselineBoot = controller.status?.bootId
        let oldKey = try XCTUnwrap(controller.record?.adminKeyHex)

        await controller.factoryReset()
        let store = BoardKeyStore(layout: layout)
        let pending = try XCTUnwrap(try store.load())
        XCTAssertTrue(pending.pendingFactoryReset)
        XCTAssertNotNil(pending.pendingResetBaseline)
        XCTAssertEqual(pending.resetGeneration, baselineGeneration)
        XCTAssertEqual(pending.resetBootId, baselineBoot)
        XCTAssertNotNil(controller.errorMessage)
        XCTAssertEqual(link.commandCount("factoryReset"), 1)

        // Simulate App relaunch; the transport error left the board untouched.
        let reopened = try makeController(layout: layout, link: link, preBindRecord: false)
        await reopened.connect()
        XCTAssertEqual(reopened.phase, .ready)
        XCTAssertFalse(reopened.resetPendingVerification)
        XCTAssertFalse(reopened.requiresRePairing)
        let cleared = try XCTUnwrap(try store.load())
        XCTAssertEqual(cleared.adminKeyHex, oldKey)
        XCTAssertFalse(cleared.pendingFactoryReset)
        XCTAssertNil(cleared.pendingResetBaseline)
        XCTAssertNil(cleared.resetGeneration)
        XCTAssertNil(cleared.resetBootId)
        XCTAssertTrue(reopened.canEditBoard)
        XCTAssertTrue(reopened.canFactoryReset)
        let notice = try XCTUnwrap(reopened.notice)
        XCTAssertTrue(notice.contains("原车辆配置"))
        XCTAssertTrue(notice.contains("权限"))
        XCTAssertNil(reopened.errorMessage)
        XCTAssertEqual(link.commandCount("factoryReset"), 1, "恢复不得自动重发重置")
    }

    func testFactoryResetStorageFailureKeepsPendingAndBlocksUntilEvidence() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setFactoryResetMode("storageFailure")
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        XCTAssertTrue(controller.canFactoryReset)
        await controller.factoryReset()

        let store = BoardKeyStore(layout: layout)
        let pending = try XCTUnwrap(try store.load())
        XCTAssertTrue(pending.pendingFactoryReset)
        XCTAssertNotNil(pending.pendingResetBaseline)
        XCTAssertNotNil(pending.resetGeneration)
        XCTAssertNotNil(pending.resetBootId)
        XCTAssertNotNil(controller.errorMessage)
        XCTAssertEqual(link.commandCount("factoryReset"), 1)

        let reopened = try makeController(layout: layout, link: link, preBindRecord: false)
        await reopened.connect()
        XCTAssertEqual(reopened.phase, .ready)
        XCTAssertEqual(reopened.status?.storageState, .degraded)
        XCTAssertTrue(reopened.resetPendingVerification)
        XCTAssertFalse(reopened.canEditBoard)
        XCTAssertFalse(reopened.canFactoryReset)
        let notice = try XCTUnwrap(reopened.notice)
        XCTAssertTrue(notice.contains("不会自动"))
        let kept = try XCTUnwrap(try store.load())
        XCTAssertTrue(kept.pendingFactoryReset)
        XCTAssertNotNil(kept.pendingResetBaseline)
        XCTAssertEqual(link.commandCount("factoryReset"), 1, "storage 异常不得自动重发重置")
    }

    func testFactoryResetStorageReplyAloneKeepsPendingUntilReconnectReadback() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setCommandError("factoryReset", code: "storage", message: "NVS erase failed")
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        XCTAssertTrue(controller.canFactoryReset)
        await controller.factoryReset()

        let store = BoardKeyStore(layout: layout)
        let pending = try XCTUnwrap(try store.load())
        XCTAssertTrue(pending.pendingFactoryReset, "storage 回复不能直接清除待核对")
        XCTAssertNotNil(pending.pendingResetBaseline)
        XCTAssertNotNil(controller.errorMessage)
        XCTAssertEqual(link.commandCount("factoryReset"), 1)
        XCTAssertNil(controller.service)

        // Board state actually stayed unchanged and storage is normal; only reconnect readback proves it.
        link.setCommandError("factoryReset", code: nil)
        let reopened = try makeController(layout: layout, link: link, preBindRecord: false)
        await reopened.connect()
        XCTAssertFalse(reopened.resetPendingVerification)
        XCTAssertTrue(reopened.canEditBoard)
        XCTAssertTrue(reopened.canFactoryReset)
        let cleared = try XCTUnwrap(try store.load())
        XCTAssertFalse(cleared.pendingFactoryReset)
        XCTAssertNil(cleared.pendingResetBaseline)
        XCTAssertTrue((reopened.notice ?? "").contains("原车辆配置"))
        XCTAssertEqual(link.commandCount("factoryReset"), 1)
    }

    func testFactoryResetPreResetRejectionsClearPendingAndRequireManualRetry() async throws {
        for code in ["busy", "invalid", "unsupported"] {
            let layout = try makeLayout()
            let link = SimulatedBoardLink()
            link.setFactoryResetMode(code)
            let controller = try makeController(layout: layout, link: link)
            await controller.connect()
            await controller.factoryReset()

            let store = BoardKeyStore(layout: layout)
            let saved = try XCTUnwrap(try store.load())
            XCTAssertFalse(saved.pendingFactoryReset, "\(code) 在重置开始前拒绝应清除待核对")
            XCTAssertNil(saved.pendingResetBaseline)
            XCTAssertNil(saved.resetGeneration)
            XCTAssertNil(saved.resetBootId)
            XCTAssertNotNil(controller.errorMessage)
            XCTAssertEqual(controller.phase, .ready)
            XCTAssertEqual(link.commandCount("factoryReset"), 1)
            XCTAssertTrue(controller.canFactoryReset)

            // No automatic resend: only a new explicit user confirmation sends again.
            link.setFactoryResetMode("dropBeforeBoard")
            await controller.factoryReset()
            XCTAssertEqual(link.commandCount("factoryReset"), 2, "\(code) 拒绝后只能由用户重新确认再次发送")
            XCTAssertTrue(try XCTUnwrap(try store.load()).pendingFactoryReset)
        }
    }

    func testFactoryResetPartialEraseKeepsPendingWithNextStep() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setFactoryResetMode("partial")
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        await controller.factoryReset()

        let store = BoardKeyStore(layout: layout)
        XCTAssertTrue(try XCTUnwrap(try store.load()).pendingFactoryReset)
        let reopened = try makeController(layout: layout, link: link, preBindRecord: false)
        await reopened.connect()
        XCTAssertTrue(reopened.resetPendingVerification)
        XCTAssertFalse(reopened.canEditBoard)
        XCTAssertFalse(reopened.canFactoryReset)
        let notice = try XCTUnwrap(reopened.notice)
        XCTAssertTrue(notice.contains("不会自动"))
        XCTAssertEqual(link.commandCount("factoryReset"), 1)
    }

    func testLegacyPendingResetRecordRecoversWithSnapshotEvidence() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        let store = BoardKeyStore(layout: layout)
        try store.update { record in
            XCTAssertNotNil(record.snapshot)
            record.pendingFactoryReset = true
            record.resetGeneration = 1
            record.resetBootId = "boot-1"
            record.pendingResetBaseline = nil
        }
        let reopened = try makeController(layout: layout, link: link, preBindRecord: false)
        await reopened.connect()
        XCTAssertFalse(reopened.resetPendingVerification)
        XCTAssertTrue(reopened.canEditBoard)
        let recovered = try XCTUnwrap(try store.load())
        XCTAssertFalse(recovered.pendingFactoryReset)
        XCTAssertNil(recovered.resetGeneration)
        XCTAssertNil(recovered.resetBootId)
        XCTAssertNotNil(recovered.snapshot)
        XCTAssertEqual(link.commandCount("factoryReset"), 0, "旧记录恢复不得自动发送重置")
    }

    func testFactoryResetLostReplyAfterDeliveryStaysPendingUntilRebind() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        link.setFactoryResetMode("dropReply")
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        let oldKey = try XCTUnwrap(controller.record?.adminKeyHex)
        await controller.factoryReset()

        let store = BoardKeyStore(layout: layout)
        XCTAssertTrue(try XCTUnwrap(try store.load()).pendingFactoryReset)
        // Login/target changed while the reset reply was lost: still must verify via new binding.
        try saveSession(layout, vin: "VIN99999999999999", revision: 2, epoch: "epoch-2")
        let reopened = try makeController(layout: layout, link: link, preBindRecord: false, saveSessionFirst: false)
        await reopened.connect()
        XCTAssertEqual(reopened.phase, .needsBinding)
        XCTAssertTrue(reopened.resetPendingVerification)
        XCTAssertFalse(reopened.canEditBoard)
        XCTAssertFalse(reopened.canFactoryReset)

        await reopened.bindNewBoard()
        XCTAssertEqual(reopened.phase, .ready)
        XCTAssertFalse(reopened.resetPendingVerification)
        let rec = try XCTUnwrap(try store.load())
        XCTAssertFalse(rec.pendingFactoryReset)
        XCTAssertNil(rec.pendingResetBaseline)
        XCTAssertNil(rec.resetGeneration)
        XCTAssertNil(rec.resetBootId)
        XCTAssertNotEqual(rec.adminKeyHex, oldKey)
        XCTAssertEqual(link.commandCount("factoryReset"), 1)
        XCTAssertEqual(link.commandCount("setAdminKey"), 1)
        XCTAssertEqual(link.commandCount("install.ack"), 0)
    }

    func testResetPendingStaysWhenCloudStateChangedOrStatusUnreadable() async throws {
        // State field mismatch after initial not-reached status: cannot confirm reset never started.
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setFactoryResetMode("dropBeforeBoard")
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        await controller.factoryReset()
        link.setStatus("cloudRev", 5)
        let store = BoardKeyStore(layout: layout)
        let reopened = try makeController(layout: layout, link: link, preBindRecord: false)
        await reopened.connect()
        XCTAssertTrue(reopened.resetPendingVerification)
        XCTAssertFalse(reopened.canEditBoard)
        XCTAssertFalse(reopened.canFactoryReset)
        let notice = try XCTUnwrap(reopened.notice)
        XCTAssertTrue(notice.contains("不会自动"))
        XCTAssertTrue(try XCTUnwrap(try store.load()).pendingFactoryReset)
        XCTAssertEqual(link.commandCount("factoryReset"), 1)

        // Unknown status read: connection fails, pending reset record remains.
        let layout2 = try makeLayout()
        let link2 = SimulatedBoardLink()
        link2.setFactoryResetMode("dropBeforeBoard")
        let first = try makeController(layout: layout2, link: link2)
        await first.connect()
        await first.factoryReset()
        link2.setStatusFailures(1)
        let reopened2 = try makeController(layout: layout2, link: link2, preBindRecord: false)
        await reopened2.connect()
        XCTAssertTrue(reopened2.resetPendingVerification)
        XCTAssertTrue(try XCTUnwrap(try BoardKeyStore(layout: layout2).load()).pendingFactoryReset)
        XCTAssertEqual(link2.commandCount("factoryReset"), 1)
    }

    func testResetPendingRecoveryWithChangedLoginTargetDoesNotResend() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        link.setFactoryResetMode("dropBeforeBoard")
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        await controller.factoryReset()

        try saveSession(layout, vin: "VIN99999999999999", revision: 2, epoch: "epoch-2")
        let reopened = try makeController(layout: layout, link: link, preBindRecord: false, saveSessionFirst: false)
        await reopened.connect()
        XCTAssertEqual(reopened.phase, .ready)
        XCTAssertEqual(reopened.status?.targetMatch, .mismatch)
        XCTAssertFalse(reopened.resetPendingVerification)
        let rec = try XCTUnwrap(try BoardKeyStore(layout: layout).load())
        XCTAssertFalse(rec.pendingFactoryReset)
        XCTAssertNil(rec.pendingResetBaseline)
        XCTAssertTrue(reopened.canFactoryReset)
        let notice = try XCTUnwrap(reopened.notice)
        XCTAssertTrue(notice.contains("原车辆配置"))
        XCTAssertEqual(link.commandCount("factoryReset"), 1)
    }

    func testRejectedVehicleSwitchClearsPendingAndAllowsManualRetry() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        let oldVin = "VINOLD0000000000"
        link.setProvisionedState(vin: oldVin, account: sessionAccount, provisioned: true, cloudRev: 6)
        link.setStatus("lastCommit", ["batchId": "batch-old", "result": "committed", "rev": 6])
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        XCTAssertEqual(controller.phase, .ready)
        XCTAssertEqual(controller.status?.targetMatch, .mismatch)
        XCTAssertTrue(controller.canProvisionCloud)
        link.setCommandError("cloud.commit", code: "busy")

        await controller.provisionCloud()
        guard case .oldConfigRetained? = controller.lastCloudOutcome else {
            return XCTFail("明确拒绝后应返回旧配置保留，实际 \(String(describing: controller.lastCloudOutcome))")
        }
        let store = BoardKeyStore(layout: layout)
        XCTAssertNil(controller.record?.pendingCloudOp)
        XCTAssertNil(try store.load()?.pendingCloudOp)
        XCTAssertNil(controller.errorMessage)
        let notice = try XCTUnwrap(controller.notice)
        XCTAssertTrue(notice.contains("原车辆"))
        XCTAssertTrue(notice.contains("权限"))
        XCTAssertEqual(link.commandCount("cloud.commit"), 1, "清除待核对不得自动重写")
        XCTAssertEqual(link.commandCount("cloud.begin"), 1)
        XCTAssertEqual(controller.status?.cloudRev, 6)
        XCTAssertEqual(controller.status?.cloudProvisioned, true)
        XCTAssertTrue(controller.canProvisionCloud, "解除未决操作后应可重新准备写入")

        link.setCommandError("cloud.commit", code: nil)
        await controller.provisionCloud()
        guard case .committed(let rev, _)? = controller.lastCloudOutcome else {
            return XCTFail("重新确认后应可正常写入，实际 \(String(describing: controller.lastCloudOutcome))")
        }
        XCTAssertEqual(rev, 7)
        XCTAssertEqual(link.commandCount("cloud.commit"), 2)
        XCTAssertNil(try store.load()?.pendingCloudOp)
    }
    // MARK: Flow ack readback & pair / device behaviors

    func testNetworkVisitsAndManualRefreshOnlyReadStatusAndDiscardLateResults() async throws {
        let layout = try makeLayout(), link = SimulatedBoardLink()
        let app = try makeController(layout: layout, link: link)
        let offline = UUID()
        await app.enterNetworkPage(offline)
        XCTAssertTrue(link.commandList().isEmpty)
        app.leaveNetworkPage(offline)
        await app.connect()
        let baseline = link.commandList().count
        let busy = UUID(), visit = UUID()
        app.activeOperation = .ackQuota
        app.notice = "原操作提示"
        await app.enterNetworkPage(busy)
        XCTAssertFalse(app.networkPageCurrent)
        XCTAssertEqual(link.commandList().count, baseline)
        app.activeOperation = nil
        app.leaveNetworkPage(busy)
        link.setStatus("pdpOnline", true)
        await app.enterNetworkPage(visit)
        await app.enterNetworkPage(visit)
        XCTAssertTrue(app.networkPageCurrent)
        XCTAssertEqual(app.networkModeSummary, "常驻")
        XCTAssertEqual(app.networkStatusSummary, "数据连接在线")
        XCTAssertEqual(link.commandList().count, baseline + 1)
        link.setStatusFailures(1)
        await app.refreshNetworkPage(visit)
        XCTAssertFalse(app.networkPageCurrent)
        XCTAssertNil(app.networkModeSummary)
        XCTAssertFalse(app.networkStatusSummary.contains("在线"))
        link.setStatus("pdpOnline", nil)
        await app.refreshNetworkPage(visit)
        XCTAssertFalse(app.networkPageCurrent)
        link.setStatus("pdpOnline", false)
        link.setFlowTripped(true)
        await app.refreshNetworkPage(visit)
        XCTAssertTrue(app.networkPageCurrent)
        XCTAssertEqual(app.networkModeSummary, "常驻")
        XCTAssertEqual(app.networkStatusSummary, "数据连接离线 · 已触发流量保护")
        XCTAssertTrue(app.status?.flow?.tripped == true)
        XCTAssertEqual(app.status?.pdpOnline, false)
        link.setFlowTripped(false)
        link.setStatus("pdpOnline", true)
        link.setAfterStatus { @MainActor in app.leaveNetworkPage(visit) }
        await app.refreshNetworkPage(visit)
        XCTAssertEqual(app.status?.pdpOnline, false)
        link.setAfterStatus(nil)
        let next = UUID()
        await app.enterNetworkPage(next)
        XCTAssertEqual(app.networkStatusSummary, "数据连接在线")
        XCTAssertEqual(app.notice, "原操作提示")
        XCTAssertEqual(Array(link.commandList().dropFirst(baseline)), Array(repeating: "status.get", count: 6))
        await app.disconnect()
        await app.refreshNetworkPage(next)
        XCTAssertFalse(app.networkPageCurrent)
        XCTAssertEqual(link.commandList().count, baseline + 6)
    }

    func testQuotaReadFailureOnlyReconcilesWithNetworkStatus() async throws {
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount)
        link.setFlowTripped(true)
        let c = try makeController(layout: makeLayout(), link: link)
        await c.connect()
        link.setStatusFailures(1)
        await c.acknowledgeQuota()
        XCTAssertTrue(c.policyNeedsVerification)
        XCTAssertNil(c.notice)
        await c.acknowledgeQuota()
        XCTAssertEqual(link.commandCount("flow.ackTrip"), 1)
        let before = link.commandList().count
        await c.enterNetworkPage(UUID())
        XCTAssertEqual(Array(link.commandList().dropFirst(before)), ["status.get"])
        XCTAssertEqual(c.status?.flow?.tripped, false)
        XCTAssertFalse(c.policyNeedsVerification)
        XCTAssertTrue(c.networkPageCurrent)
    }

    func testMissingNetworkModeShowsActualConnectivityAndAllowsManagement() async throws {
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount)
        link.updateStatus { $0["networkMode"] = nil }
        let c = try makeController(layout: makeLayout(), link: link)
        await c.connect()
        let visit = UUID()
        await c.enterNetworkPage(visit)
        XCTAssertEqual(c.networkModeSummary, "未报告联网模式，请升级固件")
        XCTAssertEqual(c.networkStatusSummary, "数据连接离线，请检查信号和套餐")
        XCTAssertTrue(c.canEditBoard)
        XCTAssertTrue(c.canProvisionCloud)
        XCTAssertTrue(c.canFactoryReset)
        link.setStatus("pdpOnline", true)
        await c.refreshNetworkPage(visit)
        XCTAssertEqual(c.networkModeSummary, "未报告联网模式，请升级固件")
        XCTAssertEqual(c.networkStatusSummary, "数据连接在线")
        XCTAssertEqual(c.status?.flow?.windowBytes, 2_000)
        XCTAssertEqual(link.commandCount("cloud.renewNow"), 0)
    }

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
        await controller.refresh()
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
        link.setStatus("flow", ["tripped": true, "sinceAck": 100, "today": 100, "windowTotal": 100,
                                "soft": 60 * 1024 * 1024, "hard": 80 * 1024 * 1024])
        await controller.refresh()
        // A degraded readback cannot confirm success even when the bit changed.
        link.setStatus("storageState", "degraded")
        await controller.acknowledgeQuota()
        XCTAssertEqual(controller.status?.flow?.tripped, false)
        XCTAssertNotNil(controller.errorMessage, "存储状态异常时不能报告成功")
        XCTAssertNil(controller.notice)
        link.setFlowTripped(true)
        await controller.refresh()
        let writes = link.commandCount("flow.ackTrip")
        await controller.acknowledgeQuota()
        XCTAssertEqual(link.commandCount("flow.ackTrip"), writes, "已知存储异常不能发起解除")
        XCTAssertEqual(controller.status?.flow?.tripped, true)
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

        await controller.selectDistance(.near, for: .unlock)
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
        XCTAssertEqual(saved2.pendingOta, pendingOther)
        XCTAssertEqual(saved2.boardId, oldOther.boardId)
        XCTAssertEqual(saved2.adminKeyHex, oldOther.adminKeyHex)
        XCTAssertFalse(c2.canEditBoard)
    }

    // MARK: Offline snapshot & stale action summary (P1-03 / P2-01)

    func testConfirmedSwitchPersistsDisabledSnapshotAndClearsOldAction() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        XCTAssertEqual(c.status?.targetMatch, .match)
        XCTAssertEqual(c.record?.snapshot?.autoEnabled, true)
        XCTAssertEqual(c.record?.snapshot?.lastAction, .lockSent)
        XCTAssertEqual(c.record?.snapshot?.receivedAtMs, 1_700_000_000_000)

        // App changes the viewed vehicle; the board is still bound to the old target.
        try saveSession(layout, vin: "VIN99999999999999", revision: 2, epoch: "epoch-2")
        await c.handleObservedSessionChange()
        XCTAssertNotEqual(c.status?.targetMatch, .match)
        XCTAssertNil(c.status?.lastAction)
        XCTAssertNil(c.record?.snapshot?.lastAction)
        XCTAssertEqual(c.record?.snapshot?.autoEnabled, true, "仅切换查看目标不改板端开关")

        c.lastEventText = "旧车闭锁请求已受理"
        c.status?.lastAction = .lockSent
        await c.provisionCloud()
        guard case .committed(let rev, _)? = c.lastCloudOutcome else {
            return XCTFail("切换车辆提交应确认成功，实际: \(String(describing: c.lastCloudOutcome))")
        }
        XCTAssertEqual(rev, 5)
        XCTAssertNil(c.errorMessage)
        XCTAssertNil(c.lastEventText)
        XCTAssertNil(c.status?.lastAction)
        XCTAssertEqual(c.status?.targetMatch, .match)
        XCTAssertEqual(c.record?.snapshot?.boardId, link.boardId)
        XCTAssertEqual(c.record?.snapshot?.phoneId, "phone-aaaa1111")
        XCTAssertEqual(c.record?.snapshot?.autoEnabled, false)
        XCTAssertNil(c.record?.snapshot?.lastAction)

        let saved = try XCTUnwrap(try BoardKeyStore(layout: layout).load())
        XCTAssertEqual(saved.snapshot?.autoEnabled, false)
        XCTAssertNil(saved.snapshot?.lastAction)
        let raw = try String(contentsOf: layout.url(BoardKeyStore.fileName), encoding: .utf8)
        XCTAssertFalse(raw.contains(sessionVin) || raw.contains("VIN99999999999999"), "离线快照不保存原始车辆标识")

        await c.disconnect()
        XCTAssertNil(c.status)
        let offline = try XCTUnwrap(c.offlineSnapshot)
        XCTAssertEqual(offline.receivedAtMs, 1_700_000_000_000)
        XCTAssertFalse(offline.autoEnabled, "换车提交后立即断链离线应显示关")
        XCTAssertNil(offline.lastAction, "旧目标 lastAction 不残留")
    }

    func testConfirmedClearPersistsDisabledSnapshotAndClearsOldAction() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        link.dropClearReceipt = true
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        XCTAssertEqual(c.record?.snapshot?.autoEnabled, true)
        XCTAssertEqual(c.record?.snapshot?.lastAction, .lockSent)
        c.lastEventText = "旧车解锁请求已受理"

        await c.clearCloud()
        guard case .cleared(let rev)? = c.lastCloudOutcome else {
            return XCTFail("清除回执丢失后经只读核对应确认清除，实际: \(String(describing: c.lastCloudOutcome))")
        }
        XCTAssertEqual(rev, 5)
        XCTAssertNil(c.errorMessage)
        XCTAssertNil(c.lastEventText)
        XCTAssertNil(c.status?.lastAction)
        XCTAssertEqual(c.status?.cloudProvisioned, false)
        XCTAssertNotEqual(c.status?.targetMatch, .match)
        XCTAssertEqual(c.record?.snapshot?.autoEnabled, false)
        XCTAssertNil(c.record?.snapshot?.lastAction)

        let saved = try XCTUnwrap(try BoardKeyStore(layout: layout).load())
        XCTAssertEqual(saved.snapshot?.autoEnabled, false)
        XCTAssertNil(saved.snapshot?.lastAction)
        await c.disconnect()
        let offline = try XCTUnwrap(c.offlineSnapshot)
        XCTAssertFalse(offline.autoEnabled, "清除后离线显示停用，不显示旧开关")
        XCTAssertNil(offline.lastAction)
    }

    func testSameTargetProvisionAndOrdinaryReconnectKeepValidAction() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        XCTAssertEqual(c.status?.lastAction, .lockSent)
        XCTAssertEqual(c.record?.snapshot?.lastAction, .lockSent)
        c.lastEventText = "当前车辆闭锁请求已受理"

        await c.provisionCloud()
        guard case .committed(let rev, _)? = c.lastCloudOutcome else {
            return XCTFail("同目标配置提交应确认成功，实际: \(String(describing: c.lastCloudOutcome))")
        }
        XCTAssertEqual(rev, 5)
        XCTAssertEqual(c.lastEventText, "当前车辆闭锁请求已受理")
        XCTAssertEqual(c.status?.lastAction, .lockSent)
        XCTAssertEqual(c.status?.targetMatch, .match)
        XCTAssertEqual(c.record?.snapshot?.autoEnabled, true)
        XCTAssertEqual(c.record?.snapshot?.lastAction, .lockSent)

        await c.disconnect()
        XCTAssertEqual(c.offlineSnapshot?.lastAction, .lockSent)
        await c.connect()
        XCTAssertEqual(c.status?.lastAction, .lockSent)
        XCTAssertEqual(c.record?.snapshot?.lastAction, .lockSent)
        await c.disconnect()
        XCTAssertEqual(c.offlineSnapshot?.lastAction, .lockSent)
    }

    func testTargetlessProximityOnlyRefreshesMatchedActionAndNeverCommandsVehicle() async throws {
        let layout = try makeLayout(), link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount)
        let app = try makeController(layout: layout, link: link)
        await app.connect()
        let events = try ["accepted", "rejected", "busy", "unknown"].map { value in
            try XCTUnwrap(BoardJSON.event(["event": "proximity", "type": "unlock", "result": value]))
        }
        let before = link.commandCount("status.get")
        for event in events { app.handleBoardEvent(event) }
        await app.actionRefreshTask?.value
        XCTAssertEqual(link.commandCount("status.get"), before + 1)
        XCTAssertEqual(app.liveActionSummary, BoardLastAction.lockSent.summary)
        XCTAssertTrue(app.liveActionSummary?.contains("车门状态未核实") == true)
        let oldEpoch = app.connectionEpoch
        for account in [false, true] {
            try saveSession(layout, vin: account ? sessionVin : "VIN00000000001234", revision: 2,
                            account: account ? "different-account" : sessionAccount)
            await app.handleObservedSessionChange()
            for event in events { app.handleBoardEvent(event) }
            await app.actionRefreshTask?.value
            await app.refresh()
            XCTAssertNil(app.liveActionSummary)
            XCTAssertNil(app.status?.lastAction)
            XCTAssertNil(app.record?.snapshot?.lastAction)
            XCTAssertNotNil(app.confirmedDistances)
            try saveSession(layout)
            await app.handleObservedSessionChange()
            XCTAssertNil(app.liveActionSummary)
            await app.refresh()
            XCTAssertEqual(app.liveActionSummary, BoardLastAction.lockSent.summary)
        }
        await app.disconnect()
        let relaunched = try makeController(layout: layout, link: link, preBindRecord: false, saveSessionFirst: false)
        relaunched.record = try BoardKeyStore(layout: layout).load()
        XCTAssertNotNil(relaunched.offlineSnapshot)
        XCTAssertNil(relaunched.offlineSnapshot?.lastAction)
        await app.connect()
        let reads = link.commandCount("status.get")
        app.handleBoardEvent(events[0], epoch: oldEpoch)
        XCTAssertEqual(link.commandCount("status.get"), reads)
        link.setProvisionedState(vin: "VIN99999999991234", account: sessionAccount, cloudRev: 5)
        link.setStatus("lastAction", nil)
        try saveSession(layout, vin: "VIN99999999991234", revision: 3)
        await app.handleObservedSessionChange()
        await app.refresh()
        for event in events { app.handleBoardEvent(event) }
        await app.actionRefreshTask?.value
        XCTAssertNil(app.liveActionSummary, "旧车的迟到事件不是新车的动作证据")
        link.setStatus("lastAction", "unlockFailed")
        app.handleBoardEvent(events[1])
        await app.actionRefreshTask?.value
        XCTAssertEqual(app.liveActionSummary, BoardLastAction.unlockFailed.summary)
        try FileManager.default.removeItem(at: layout.url(SessionStore.fileName))
        await app.handleObservedSessionChange()
        app.handleBoardEvent(events[0])
        XCTAssertNil(app.liveActionSummary)
        app.handleBoardEvent(try XCTUnwrap(BoardJSON.event(["event": "quota", "tripped": true])))
        XCTAssertTrue(app.status?.flow?.tripped == true)
        XCTAssertFalse(link.commandList().contains { $0.hasPrefix("cloud.") || $0 == "devices.update" })
    }

    func testSwitchingViewedTargetSuppressesOldActionWithoutTouchingBoard() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        c.lastEventText = "旧车闭锁结果"
        let before = link.commandList().count

        try saveSession(layout, vin: "VIN99999999999999", revision: 2, epoch: "epoch-2")
        await c.handleObservedSessionChange()
        XCTAssertEqual(c.status?.targetMatch, .unknown)
        XCTAssertNil(c.status?.lastAction)
        XCTAssertNil(c.lastEventText)
        XCTAssertNil(c.record?.snapshot?.lastAction)
        XCTAssertEqual(c.record?.snapshot?.autoEnabled, true)
        XCTAssertEqual(Array(link.commandList().dropFirst(before)), [], "切换查看目标不得写板或改开关")
        XCTAssertEqual(link.commandCount("devices.update"), 0)
        XCTAssertEqual(link.commandCount("cloud.commit"), 0)
        XCTAssertEqual(link.commandCount("cloud.clear"), 0)

        // A mismatch/unknown status read also suppresses the old action and immediate event.
        c.lastEventText = "旧提示"
        var mismatch = try XCTUnwrap(c.status)
        mismatch.targetMatch = .mismatch
        mismatch.lastAction = .lockSent
        c.applyStatusSnapshot(mismatch)
        XCTAssertNil(c.lastEventText)
        XCTAssertNil(c.status?.lastAction)

        await c.disconnect()
        let offline = try XCTUnwrap(c.offlineSnapshot)
        XCTAssertNil(offline.lastAction)
        XCTAssertTrue(offline.autoEnabled)
    }

    func testSnapshotSaveConflictPreservesReplacementBinding() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let controller = try makeController(layout: layout, link: link)
        await controller.connect()
        let status = try XCTUnwrap(controller.status)
        let store = BoardKeyStore(layout: layout)
        var replacement = try XCTUnwrap(try store.load())
        replacement.adminKeyHex = String(repeating: "2", count: 64)
        replacement.snapshot = try XCTUnwrap(replacement.snapshot).clearingLastAction()
        try store.save(replacement)

        XCTAssertFalse(controller.persistVerifiedSnapshot(status))
        XCTAssertTrue(controller.bindingSavePending)
        XCTAssertFalse(controller.snapshotTrusted)
        XCTAssertNotNil(controller.errorMessage)
        XCTAssertNil(controller.record?.snapshot)
        await controller.disconnect()
        XCTAssertNil(controller.offlineSnapshot)
        XCTAssertEqual(try store.load(), replacement, "旧控制器不得清理另一份绑定的快照")
    }

    func testSnapshotSaveFailureNeverDisplaysOldTrustedOfflineValue() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        XCTAssertEqual(c.record?.snapshot?.autoEnabled, true)
        XCTAssertEqual(c.record?.snapshot?.lastAction, .lockSent)

        // The failed write still belongs to this binding, so its old snapshot can be scrubbed.
        let store = BoardKeyStore(layout: layout)
        var expected = try XCTUnwrap(try store.load())
        XCTAssertNotNil(expected.snapshot)
        expected.snapshot = nil
        c.invalidateSnapshotAfterSaveFailure(boardId: link.boardId)
        XCTAssertTrue(c.bindingSavePending)
        XCTAssertFalse(c.snapshotTrusted)
        XCTAssertNotNil(c.errorMessage)
        XCTAssertNil(c.record?.snapshot)
        await c.disconnect()
        XCTAssertNil(c.offlineSnapshot, "写盘失败后不得继续展示旧可信快照")
        XCTAssertEqual(try store.load(), expected, "同一绑定写盘失败时只应清除旧快照")

        // A failed preflight write must prevent the clear without invalidating the existing snapshot.
        let layout2 = try makeLayout()
        let link2 = SimulatedBoardLink()
        link2.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c2 = try makeController(layout: layout2, link: link2)
        await c2.connect()
        XCTAssertEqual(c2.record?.snapshot?.lastAction, .lockSent)
        c2.record?.adminKeyHex = String(repeating: "2", count: 64)
        await c2.clearCloud()
        XCTAssertNotNil(c2.errorMessage)
        XCTAssertNil(c2.notice)
        XCTAssertNil(c2.lastCloudOutcome)
        XCTAssertFalse(c2.bindingSavePending, "写前保存失败不应进入已发送后的冻结状态")
        XCTAssertTrue(c2.snapshotTrusted)
        XCTAssertNotNil(c2.record?.snapshot, "未发送清除时不应擦除既有可信快照")
        XCTAssertEqual(link2.commandCount("cloud.clear"), 0, "写前元数据保存失败不得发送 cloud.clear")
        await c2.disconnect()
        XCTAssertNotNil(c2.offlineSnapshot)
        XCTAssertNotNil(try BoardKeyStore(layout: layout2).load()?.snapshot)
    }

    func testRosterTargetDisappearsAfterInterruptedRenameSettlesAsUnknown() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        await c.loadPhones()
        let targetPhone = try XCTUnwrap(c.devices.first { $0.id == "phone-bbbb2222" })

        link.setCommandError("devices.list", code: "busy")
        await c.renameDevice(targetPhone, to: "A 修改 B")
        XCTAssertEqual(link.commandCount("devices.update"), 1)
        let pending = try XCTUnwrap(try BoardKeyStore(layout: layout).load()?.pendingPolicy)
        XCTAssertEqual(pending.scope, .roster)
        XCTAssertEqual(pending.deviceId, targetPhone.id)

        // C removes B while A's post-write roster read is unavailable.
        link.setCommandError("devices.list", code: nil)
        let current = try XCTUnwrap(link.devicesList.first { ($0["id"] as? String) == "phone-aaaa1111" })
        link.setDevices([current])
        await c.loadPhones()

        XCTAssertNil(try BoardKeyStore(layout: layout).load()?.pendingPolicy)
        XCTAssertEqual(c.devices.map(\.id), ["phone-aaaa1111"])
        XCTAssertTrue(c.notice?.contains("结果无法确认") == true)
        XCTAssertTrue(c.notice?.contains("未重发") == true)
        XCTAssertFalse(c.notice?.contains("名称已保存") == true)
        XCTAssertEqual(link.commandCount("devices.update"), 1, "目标消失收尾不得重发修改")
    }

    func testWrongBoardCannotOverwritePersistedSnapshot() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        let original = try XCTUnwrap(c.record?.snapshot)
        XCTAssertTrue(original.autoEnabled)
        XCTAssertEqual(original.lastAction, .lockSent)

        var otherBoard = try XCTUnwrap(c.status)
        otherBoard.boardId = "OTHER-BOARD"
        if var phone = otherBoard.currentDevice {
            phone.autoEnabled = false
            otherBoard.currentDevice = phone
        }
        otherBoard.lastAction = nil
        XCTAssertFalse(c.persistVerifiedSnapshot(otherBoard), "错板状态不得写入本机快照")
        XCTAssertEqual(c.record?.snapshot, original)

        await c.disconnect()
        XCTAssertEqual(c.offlineSnapshot, original)
        let saved = try XCTUnwrap(try BoardKeyStore(layout: layout).load())
        XCTAssertEqual(saved.boardId, link.boardId)
        XCTAssertEqual(saved.snapshot, original)
    }

    // MARK: P2-02 handover result reconciliation

    func testBondedHandoverReconnectReadsOneFreshRosterWithoutResending() async throws {
        let layout = try makeLayout(), link = SimulatedBoardLink()
        link.setReplyData("hello", ["managementMode": "bonded"])
        let c = try makeController(layout: layout, link: link, preBindRecord: false)
        await c.connect()
        await c.loadPhones()
        await c.addPhone()
        XCTAssertEqual(c.pairWindowNote, BoardKeyCopy.bondedHandover)
        c.handleLinkDropped()
        link.finishHandover(addDeviceId: "new-device", label: "新增手机")
        let start = link.commandList().count
        await c.connect()
        XCTAssertEqual(Array(link.commandList().dropFirst(start)),
                       ["hello", "status.get", "event.subscribe", "devices.list"])
        XCTAssertEqual(c.pairWindowNote, "已配对“新增手机”，配对窗口已关闭。")
        XCTAssertEqual(link.commandCount("pair.add"), 1)
    }

    func testBondedHandoverNeedsFreshStatusAndRosterNotCachedDevices() async throws {
        let layout = try makeLayout(), link = SimulatedBoardLink()
        link.setReplyData("hello", ["managementMode": "bonded"])
        let c = try makeController(layout: layout, link: link, preBindRecord: false)
        await c.connect()
        await c.loadPhones()
        await c.addPhone()
        c.handleLinkDropped()
        link.setStatus("pairRemainingMs", 0)
        let start = link.commandList().count
        await c.connect()
        XCTAssertEqual(Array(link.commandList().dropFirst(start)), ["hello", "status.get"])
        XCTAssertTrue(c.pairPendingReadback)
        c.devices.append(BoardBoundDevice(id: "cached-only", label: "旧缓存"))
        link.finishHandover(addDeviceId: "fresh-id", label: "本次新增")
        link.setStatusFailures(1)
        await c.loadPhones()
        XCTAssertEqual(link.commandList().last, "status.get")
        XCTAssertTrue(c.pairPendingReadback)
        link.setCommandError("devices.list", code: "busy")
        await c.loadPhones()
        XCTAssertEqual(Array(link.commandList().suffix(3)), ["status.get", "event.subscribe", "devices.list"])
        XCTAssertTrue(c.pairPendingReadback)
        XCTAssertFalse(c.pairWindowNote?.contains("已配对") == true)
        link.setCommandError("devices.list", code: nil)
        await c.loadPhones()
        XCTAssertEqual(Array(link.commandList().suffix(2)), ["status.get", "devices.list"])
        XCTAssertEqual(link.commandCount("event.subscribe"), 2, "初次连接和维护结束各订阅一次")
        XCTAssertEqual(c.pairWindowNote, "已配对“本次新增”，配对窗口已关闭。")
        XCTAssertEqual(link.commandCount("pair.add"), 1)
    }

    func testAddPhoneReportsAddedDeviceAfterReconnectRosterRead() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        await c.loadPhones()
        XCTAssertEqual(c.devices.map(\.id).sorted(), ["phone-aaaa1111", "phone-bbbb2222"])
        let adminBefore = link.adminKeyList()
        let commandsBefore = link.commandList().count

        await c.addPhone()
        XCTAssertEqual(Array(link.commandList().dropFirst(commandsBefore)), ["pair.add"],
                       "发起交接后不得立即读取名单或发出其他命令")
        XCTAssertTrue(c.connected)
        XCTAssertEqual(c.pairHandoverStage, .windowOpen(deadlineMs: c.nowMs + 90_000))
        XCTAssertEqual(c.pairExpiresAtMs, c.nowMs + 90_000)
        XCTAssertEqual(c.pairWindowNote, BoardKeyCopy.handover)
        XCTAssertTrue(c.pairWindowTrackingActive)
        XCTAssertFalse(c.pairPendingReadback)
        XCTAssertFalse(c.autoControlAllowed, "交接窗口开放期间不得自动控制")
        XCTAssertFalse(c.canEditBoard)
        XCTAssertTrue(c.canCancelPair)

        c.handleLinkDropped()
        XCTAssertFalse(c.connected)
        XCTAssertTrue(c.pairWindowTrackingActive)
        XCTAssertEqual(c.pairExpiresAtMs, c.nowMs + 90_000)
        XCTAssertTrue(c.devices.isEmpty)

        link.finishHandover(addDeviceId: "phone-new3333", label: "新加入手机")
        let beforeReconnect = link.commandList().count
        await c.connect()
        XCTAssertTrue(c.connected)
        XCTAssertEqual(c.pairHandoverStage, .idle)
        XCTAssertNil(c.pairExpiresAtMs)
        XCTAssertFalse(c.pairWindowTrackingActive)
        XCTAssertFalse(c.pairPendingReadback)
        XCTAssertEqual(c.pairWindowNote, "已配对“新加入手机”，配对窗口已关闭。")
        XCTAssertEqual(c.devices.map(\.id).sorted(), ["phone-aaaa1111", "phone-bbbb2222", "phone-new3333"])
        let added = try XCTUnwrap(c.devices.first { $0.id == "phone-new3333" })
        XCTAssertTrue(added.enabled)
        XCTAssertFalse(added.autoEnabled, "新增手机不得被自动授权")
        XCTAssertEqual(c.currentPhone?.id, "phone-aaaa1111")
        let reconnectCommands = Array(link.commandList().dropFirst(beforeReconnect))
        XCTAssertTrue(reconnectCommands.contains("devices.list"))
        for forbidden in ["devices.update", "pair.stop", "setAdminKey", "cloud.commit", "cloud.clear",
                          "config.set", "cloud.renewNow", "prox.trace"] {
            XCTAssertFalse(reconnectCommands.contains(forbidden), "回连核对不得发出 \(forbidden)")
        }
        XCTAssertEqual(link.adminKeyList(), adminBefore, "添加手机不得更换管理密钥")
        XCTAssertEqual(link.commandCount("devices.update"), 0)
        XCTAssertEqual(link.commandCount("cloud.commit"), 0)
        XCTAssertEqual(link.commandCount("config.set"), 0)
    }

    func testPendingHandoverSurvivesRosterFailureAndResolvesOnRead() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        await c.loadPhones()
        await c.addPhone()
        c.handleLinkDropped()
        link.finishHandover(addDeviceId: "phone-new4444", label: "测试手机A")
        link.setCommandError("devices.list", code: "busy")

        await c.connect()
        XCTAssertTrue(c.connected)
        XCTAssertEqual(c.pairHandoverStage, .awaitingReadback)
        XCTAssertTrue(c.pairWindowTrackingActive)
        XCTAssertTrue(c.pairPendingReadback)
        XCTAssertNil(c.pairExpiresAtMs)
        XCTAssertEqual(c.status?.pairRemainingMs, 0)
        XCTAssertTrue(c.pairWindowNote?.contains("待核对") == true)
        XCTAssertTrue(c.devices.isEmpty)
        XCTAssertFalse(c.autoControlAllowed, "待回读名单期间不得自动控制")
        XCTAssertFalse(c.canEditBoard)

        link.setCommandError("devices.list", code: nil)
        await c.loadPhones()
        XCTAssertEqual(c.pairHandoverStage, .idle)
        XCTAssertEqual(c.pairWindowNote, "已配对“测试手机A”，配对窗口已关闭。")
        let added = try XCTUnwrap(c.devices.first { $0.id == "phone-new4444" })
        XCTAssertFalse(added.autoEnabled, "仅比较设备 ID，不因同名误授权")
        XCTAssertEqual(c.devices.count, 3)
    }

    func testHandoverWithoutNewDeviceReportsUnconfirmedEvenIfRosterReordered() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        await c.loadPhones()
        await c.addPhone()
        c.handleLinkDropped()
        var renamed = link.devicesList
        for index in renamed.indices { renamed[index]["label"] = "改名旧手机\(index)" }
        link.setDevices(Array(renamed.reversed()))
        link.finishHandover()

        await c.connect()
        XCTAssertEqual(c.pairHandoverStage, .idle)
        XCTAssertFalse(c.pairWindowTrackingActive)
        XCTAssertNil(c.pairExpiresAtMs)
        XCTAssertTrue(c.pairWindowNote?.contains("未确认新增") == true)
        XCTAssertFalse(c.pairWindowNote?.contains("已配对") == true)
        XCTAssertEqual(c.devices.map(\.id).sorted(), ["phone-aaaa1111", "phone-bbbb2222"])
        XCTAssertEqual(link.commandCount("devices.list"), 2)
        XCTAssertEqual(link.commandCount("devices.update"), 0)
        XCTAssertEqual(link.commandCount("cloud.commit"), 0)
    }

    func testHandoverExplicitRejectionSettlesWithoutFalseSuccess() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        await c.loadPhones()
        link.setCommandError("pair.add", code: "busy")

        await c.addPhone()
        XCTAssertFalse(c.pairWindowTrackingActive)
        XCTAssertEqual(c.pairHandoverStage, .idle)
        XCTAssertNil(c.pairExpiresAtMs)
        XCTAssertTrue(c.pairWindowNote?.contains("未确认新增") == true)
        XCTAssertTrue(c.pairWindowNote?.contains("拒绝") == true)
        XCTAssertFalse(c.pairWindowNote?.contains("已配对") == true)
        XCTAssertNotNil(c.errorMessage)
        XCTAssertTrue(c.canEditBoard)
        XCTAssertEqual(link.commandCount("pair.stop"), 0)

        link.setCommandError("pair.add", code: nil)
        await c.addPhone()
        XCTAssertEqual(c.pairHandoverStage, .windowOpen(deadlineMs: c.nowMs + 90_000))
        XCTAssertEqual(c.pairWindowNote, BoardKeyCopy.handover)
    }

    func testCancelPairWindowSettlesTruthfully() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        await c.loadPhones()
        await c.addPhone()
        XCTAssertTrue(c.canCancelPair)

        await c.closePairWindow()
        XCTAssertEqual(c.pairHandoverStage, .idle)
        XCTAssertFalse(c.pairWindowTrackingActive)
        XCTAssertNil(c.pairExpiresAtMs)
        XCTAssertTrue(c.pairWindowNote?.contains("未确认新增") == true)
        XCTAssertTrue(c.pairWindowNote?.contains("取消") == true)
        XCTAssertFalse(c.pairWindowNote?.contains("已配对") == true)
        XCTAssertEqual(link.commandCount("pair.stop"), 1)
        XCTAssertEqual(c.status?.maintenance, .normal)
        XCTAssertEqual(c.status?.pairRemainingMs, 0)
        XCTAssertEqual(link.commandCount("devices.update"), 0)
        XCTAssertEqual(link.commandCount("cloud.commit"), 0)
    }

    func testCancelAfterNewPhoneSavedReportsAdded() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        await c.loadPhones()
        await c.addPhone()
        link.finishHandover(addDeviceId: "phone-new5555", label: "取消前已保存手机")

        await c.closePairWindow()
        XCTAssertEqual(c.pairHandoverStage, .idle)
        XCTAssertEqual(c.pairWindowNote, "已配对“取消前已保存手机”，配对窗口已关闭。")
        let added = try XCTUnwrap(c.devices.first { $0.id == "phone-new5555" })
        XCTAssertFalse(added.autoEnabled)
        XCTAssertEqual(link.commandCount("pair.stop"), 1)
    }

    func testHandoverReconnectFailureSettlesUnconfirmed() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        await c.loadPhones()
        await c.addPhone()
        c.handleLinkDropped()
        link.finishHandover(addDeviceId: "phone-new6666", label: "回连失败手机")
        link.setOpenFails(true)

        await c.connect()
        XCTAssertFalse(c.connected)
        XCTAssertEqual(c.pairHandoverStage, .idle)
        XCTAssertFalse(c.pairWindowTrackingActive)
        XCTAssertNil(c.pairExpiresAtMs)
        XCTAssertTrue(c.pairWindowNote?.contains("未确认新增") == true)
        XCTAssertFalse(c.pairWindowNote?.contains("已配对") == true)
        XCTAssertNotNil(c.errorMessage)
        XCTAssertTrue(c.devices.isEmpty)

        link.setOpenFails(false)
        await c.connect()
        XCTAssertTrue(c.connected)
        XCTAssertEqual(c.pairHandoverStage, .idle)
        XCTAssertTrue(c.devices.isEmpty, "普通重连不自动读取名单")
    }

    func testChildPushKeepsHandoverButLeavingFeatureClearsTracking() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        await c.loadPhones()
        await c.addPhone()
        c.handleLinkDropped()

        c.rootNavigationEvent(leftRoot: false)
        XCTAssertTrue(c.pairWindowTrackingActive)
        c.rootNavigationEvent(leftRoot: true)
        XCTAssertFalse(c.pairWindowTrackingActive)
        XCTAssertEqual(c.pairHandoverStage, .idle)
        XCTAssertNil(c.pairExpiresAtMs)
        XCTAssertNil(c.pairWindowNote)
    }

    func testAutomaticControlFromProductionFirmwareReadbacks() async throws {
        let link = SimulatedBoardLink()
        let c = try makeController(layout: makeLayout(), link: link)
        for (id, payload) in SimulatedBoardLink.firmwareStatuses {
            let fields = try JSONSerialization.jsonObject(with: Data(payload.utf8))
            link.setReplyData("status.get", fields)
            if id == 46 { await c.connect() } else { await c.refresh() }
            let available = [46, 60, 85].contains(id)
            XCTAssertEqual(c.autoControlAllowed, available, "replay \(id)")
            XCTAssertEqual(c.nextStepText, available ? "靠近解锁，离开闭锁" : "自动功能已开启，板端授权待核对")
            XCTAssertEqual(c.currentPhone?.autoEnabled, true)
            XCTAssertTrue(c.canEditBoard && c.canSelectDistance(.near, for: .unlock))
            XCTAssertFalse(c.distancePendingActivation)
        }
        for cmd in ["cloud.renewNow", "cloud.commit", "config.set", "devices.update", "flow.ackTrip"] {
            XCTAssertEqual(link.commandCount(cmd), 0)
        }
    }

    func testOnlyCurrentDualAuthorizationCanAdvertiseAutomaticControl() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        link.setStatus("pdpOnline", true)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        XCTAssertTrue(c.autoControlAllowed)
        for tokens: [String: Any] in [["accessDays": 0], ["securityDays": 0], [:],
                                     ["accessDays": true, "securityDays": 5], ["securityDays": "1", "accessDays": 0]] {
            link.setStatus("tokens", tokens)
            await c.refresh()
            XCTAssertFalse(c.autoControlAllowed)
            XCTAssertEqual(c.autoControlSummary, "自动功能已开启，板端授权待核对")
            XCTAssertTrue(c.canEditBoard)
            XCTAssertEqual(c.currentPhone?.autoEnabled, true)
            XCTAssertNotNil(c.confirmedDistances)
        }
        link.setStatus("tokens", ["accessDays": 0, "securityDays": 0])
        await c.refresh()
        XCTAssertTrue(c.autoControlAllowed)
        c.handleLinkDropped()
        XCTAssertFalse(c.autoControlAllowed)
        link.setStatus("tokens", nil)
        await c.connect()
        XCTAssertFalse(c.autoControlAllowed)
        XCTAssertEqual(c.autoControlSummary, "自动功能已开启，板端授权待核对")
    }

    func testResidentModeSeparatesPDPConnectivityFromPermissionsAndQuota() async throws {
        let layout = try makeLayout()
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: sessionVin, account: sessionAccount, provisioned: true, cloudRev: 4)
        let c = try makeController(layout: layout, link: link)
        await c.connect()
        XCTAssertEqual(c.status?.networkMode, .resident)
        XCTAssertFalse(c.autoControlAllowed)
        XCTAssertEqual(c.currentPhone?.autoEnabled, true)
        XCTAssertEqual(c.autoControlSummary, "4G 当前离线，请检查信号和套餐。")
        XCTAssertEqual(c.networkStatusSummary, "数据连接离线，请检查信号和套餐")

        link.setStatus("pdpOnline", true)
        link.setFlowTripped(true)
        await c.refresh()
        XCTAssertFalse(c.autoControlAllowed)
        XCTAssertEqual(c.networkStatusSummary, "数据连接在线 · 已触发流量保护")
        link.setFlowTripped(false)
        await c.refresh()
        XCTAssertTrue(c.autoControlAllowed)
        XCTAssertEqual(c.autoControlSummary, "靠近解锁，离开闭锁")

        link.setStatus("pdpOnline", false)
        link.updateCurrentDevice { $0["autoEnabled"] = false }
        await c.refresh()
        XCTAssertEqual(c.autoControlSummary, "本机自动解闭锁已关闭")
        XCTAssertFalse(c.autoControlAllowed)
        link.updateCurrentDevice { $0["autoEnabled"] = true; $0["enabled"] = false }
        await c.refresh()
        XCTAssertEqual(c.autoControlSummary, "当前手机已停用")
        XCTAssertFalse(c.autoControlAllowed)
        link.updateCurrentDevice { $0["enabled"] = true }
        link.setStatus("maintenance", "pair")
        await c.refresh()
        XCTAssertEqual(c.autoControlSummary, "维护中，自动控制暂停")
        XCTAssertFalse(c.autoControlAllowed)
        link.setStatus("maintenance", "normal")
        link.setFlowTripped(true)
        await c.refresh()
        XCTAssertEqual(c.autoControlSummary, "流量保护已暂停自动解闭锁，请立即确认车门。核对运营商余量后再解除。")
        XCTAssertFalse(c.autoControlAllowed)
        link.setFlowTripped(false)
        await c.refresh()
        XCTAssertEqual(c.autoControlSummary, "4G 当前离线，请检查信号和套餐。")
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
