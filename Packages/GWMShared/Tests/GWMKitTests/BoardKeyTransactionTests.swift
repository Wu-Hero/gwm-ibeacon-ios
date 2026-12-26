import Foundation
import GWMCore
import XCTest
@testable import GWMKit

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() -> Int {
        lock.lock()
        count += 1
        let current = count
        lock.unlock()
        return current
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

extension SimulatedBoardLink {
    func setDropClearReceipt(_ value: Bool) async {
        lock.withLock { dropClearReceipt = value }
    }
    func setStorageState(_ raw: String) async {
        lock.withLock { statusFields["storageState"] = raw }
    }
    func setOtaMaxChunk(_ value: Int) async {
        lock.withLock { otaBeginMaxChunk = value }
    }
    func commitAppliedSnapshot() async -> Int {
        lock.withLock { commitAppliedCount }
    }
}

final class BoardKeyTransactionTests: XCTestCase {
    private let boardId = "BOARD-SIM-0001"
    private let vin = "VIN12345678901234"
    private let account = "sso-user-1"

    private func target(epoch: String = "epoch-1", vin: String? = nil, account: String? = nil) -> BoardCloudTargetIdentity {
        BoardCloudTargetIdentity(vin: vin ?? self.vin, accountId: account ?? self.account, identityEpoch: epoch)
    }

    private func provision(for vin: String? = nil) throws -> BoardCloudProvision {
        try BoardCloudProvision.make(session: syntheticSession(vin: vin ?? self.vin), controlCredential: "ENC'PWD").get()
    }

    private func baseModernStatus() -> BoardStatus {
        BoardStatus(
            firmwareVersion: "2.0.0", uptimeMs: 50_000, hidMode: 1, slotDeviceId: "phone-aaaa1111",
            blockedCount: 0, cloudProvisioned: true, accessTokenDays: 5, securityTokenDays: 20,
            flow: nil, lastEvent: nil, lastCommand: nil,
            caps: 2, boardId: boardId, bootId: "boot-new", maintenance: .normal, storageState: .ok,
            configRev: 3, effectiveRev: 3, cloudRev: 6,
            lastCommit: BoardLastCommit(batchId: "batch-fixed", result: .committed, rev: 6),
            vehicleHint: "1234", targetMatch: .match, controlReady: false
        )
    }

    private func pendingCommitOp(
        batchId: String = "batch-fixed", baseRev: Int = 5, commitSent: Bool = true,
        targetDigest: String? = nil, previousProvisioned: Bool = true
    ) -> BoardPendingCloudOp {
        BoardPendingCloudOp(
            batchId: batchId, baseRev: baseRev, kind: .commit, boardId: boardId,
            targetDigest: targetDigest ?? target().digest, previousProvisioned: previousProvisioned,
            commitSent: commitSent, createdAtMs: 1_700_000_000_000
        )
    }

    private func makeHooks(
        sessionGuard: @escaping @Sendable () async -> Bool = { true },
        currentTarget: @escaping @Sendable () async -> BoardCloudTargetIdentity? = { nil },
        reconnect: @escaping @Sendable () async throws -> Void = {},
        saveMetadata: @escaping @Sendable (BoardPendingCloudOp?) async throws -> Void = { _ in }
    ) -> BoardCloudHooks {
        BoardCloudHooks(
            sessionGuard: sessionGuard, reconnect: reconnect,
            currentTarget: currentTarget, saveMetadata: saveMetadata
        )
    }

    // MARK: Commit verification and lost-receipt reconciliation

    func testCloudJournalSaveFailureDoesNotSendOrReportFinished() async throws {
        let selected = target()
        for kind in [BoardCloudOperationKind.commit, .clear] {
            let link = SimulatedBoardLink(), service = BoardKeyService(link: link)
            let failing = makeHooks(currentTarget: { selected }, saveMetadata: { _ in throw BoardKeyError(code: .busy) })
            do {
                if kind == .commit {
                    _ = try await service.provisionVerified(provision: provision(), target: selected, hooks: failing)
                } else {
                    _ = try await service.clearCloudVerified(hooks: failing)
                }
                XCTFail("写前持久化失败必须终止")
            } catch let error as BoardKeyError { XCTAssertEqual(error.code, .busy) }
            var op = pendingCommitOp(batchId: UUID().uuidString, baseRev: 4, commitSent: true, previousProvisioned: true)
            op.kind = kind
            link.setProvisionedState(vin: selected.vin, account: selected.accountId, provisioned: kind == .commit, cloudRev: 5)
            link.setStatus("lastCommit", ["batchId": op.batchId, "result": kind == .commit ? "committed" : "cleared", "rev": 5])
            let result = await service.reconcileCloud(metadata: op, hooks: failing)
            guard case .pendingVerification = result else { return XCTFail("收尾失败不得报成功") }
            for cmd in ["cloud.begin", "cloud.commit", "cloud.clear"] { XCTAssertEqual(link.commandCount(cmd), 0) }
        }
    }

    func testCommitLostReceiptReconcilesViaStatusOnlyNeverResends() async throws {
        let link = SimulatedBoardLink()
        link.setStatus("cloudRev", 5)
        link.setDropCommitReceipt(true)
        let service = BoardKeyService(link: link)
        let target = target()
        let batchId = UUID().uuidString
        let history = MetadataHistoryBox()

        let outcome = try await service.provisionVerified(
            provision: try provision(), target: target, batchId: batchId,
            expectedBoardId: boardId, expectedBaseRev: 5,
            hooks: BoardCloudHooks(
                sessionGuard: { true },
                reconnect: { try await link.open() },
                currentTarget: { target },
                saveMetadata: { meta in history.append(meta) }
            )
        )
        XCTAssertEqual(outcome, .committed(cloudRev: 6, controlReady: true))
        let commitCount = link.commandCount("cloud.commit")
        let applied = await link.commitAppliedSnapshot()
        let beginCount = link.commandCount("cloud.begin")
        XCTAssertEqual(commitCount, 1, "回执丢失绝不能重发 cloud.commit")
        XCTAssertEqual(applied, 1, "板端实际只提交了一次")
        XCTAssertEqual(beginCount, 1)

        let commands = link.commandList()
        let firstCommitIdx = try XCTUnwrap(commands.firstIndex(of: "cloud.commit"))
        let afterCommit = Array(commands.dropFirst(firstCommitIdx + 1))
        XCTAssertFalse(afterCommit.isEmpty, "回执丢失后必须读取 status.get 对账")
        XCTAssertTrue(afterCommit.allSatisfy { $0 == "status.get" }, "commit 后只允许 status.get，实际: \(afterCommit)")
        // Reconciliation query passed expectedVin/expectedAccountId so board could verify match locally.
        let sentVin = link.stringParam("status.get", "expectedVin")
        XCTAssertEqual(sentVin, vin)
        XCTAssertNil(history.items.last ?? nil, "确认成功后清除本地非凭据元数据")
    }

    func testRestartReadOnlyReconcileAcrossServiceInstances() async throws {
        let link = SimulatedBoardLink()
        link.setStatus("cloudRev", 5)
        link.setDropCommitReceipt(true)
        let persistBox = MetadataHistoryBox()
        let target = target()
        // Arm 2 status failures right before cloud.commit is sent so first reconcile's both reads fail.
        let trigger = FailureTrigger()
        let hooks = BoardCloudHooks(
            sessionGuard: { true },
            reconnect: { await trigger.reconnect(link) },
            currentTarget: { target },
            saveMetadata: { meta in
                persistBox.append(meta)
                if meta?.commitSent == true {
                    await trigger.armStatusFailures(link, count: 2)
                }
            }
        )

        let service1 = BoardKeyService(link: link)
        let firstBatch = UUID().uuidString
        let outcome1 = try await service1.provisionVerified(
            provision: try provision(), target: target, batchId: firstBatch,
            expectedBoardId: boardId, expectedBaseRev: 5, hooks: hooks
        )
        guard case .pendingVerification = outcome1 else {
            return XCTFail("首次两次 status 读取失败时应为结果待核对，实际 \(outcome1)")
        }
        let persisted = persistBox.items.compactMap { $0 }.last
        let metadata = try XCTUnwrap(persisted)
        XCTAssertEqual(metadata.batchId, firstBatch)
        XCTAssertTrue(metadata.commitSent)
        let commitCountAfterFirst = link.commandCount("cloud.commit")
        XCTAssertEqual(commitCountAfterFirst, 1)

        // Simulate App restart: fresh BoardKeyService, board is reachable and committed config is on board.
        let beforeRestartCommands = link.commandList()
        let service2 = BoardKeyService(link: link)
        let outcome2 = await service2.reconcileCloud(metadata: metadata, explicitlyRejected: false, hooks: BoardCloudHooks(
            sessionGuard: { true },
            reconnect: { try await link.open() },
            currentTarget: { target },
            saveMetadata: { meta in persistBox.append(meta) }
        ))
        XCTAssertEqual(outcome2, .committed(cloudRev: 6, controlReady: true))
        let allCommands = link.commandList()
        let restartCommands = Array(allCommands.dropFirst(beforeRestartCommands.count))
        XCTAssertFalse(restartCommands.isEmpty)
        XCTAssertTrue(restartCommands.allSatisfy { $0 == "status.get" }, "重启后只读对账只能发 status.get: \(restartCommands)")
        let totalCommits = link.commandCount("cloud.commit")
        XCTAssertEqual(totalCommits, 1, "跨启动对账绝不补发第二次 commit")
        guard case .some(.none) = persistBox.items.last else {
            return XCTFail("确认成功后最后一次持久化必须清空待核对记录")
        }
    }
    func testSameLastFourDifferentVinAndLocalTargetChangeRejected() async throws {
        // Same last-4 vehicleHint ("1234") but full targetMatch == mismatch -> never accepted as committed.
        var status = baseModernStatus()
        status.vehicleHint = "1234"
        status.targetMatch = .mismatch
        let outcomeMismatch = BoardCloudReconciler.evaluateCommit(
            status: status, metadata: pendingCommitOp(), currentTarget: target()
        )
        guard case .targetMismatch = outcomeMismatch else {
            return XCTFail("尾号相同但完整目标 mismatch 必须判目标不一致")
        }
        XCTAssertFalse(outcomeMismatch.isConfirmedSuccess)
        XCTAssertTrue(outcomeMismatch.summaryText.contains("目标不一致"))

        // Local App session switched vehicle/account/epoch -> targetDigest mismatch even if lastCommit matches batch.
        var statusMatch = baseModernStatus()
        statusMatch.targetMatch = .match
        let switchedTarget = target(epoch: "epoch-2")
        let outcomeLocalSwitch = BoardCloudReconciler.evaluateCommit(
            status: statusMatch, metadata: pendingCommitOp(), currentTarget: switchedTarget
        )
        if case .targetMismatch = outcomeLocalSwitch {} else {
            XCTFail("本地会话目标已变化时不能沿用旧提交绿勾")
        }

        // Service reconcile with changed local target must NOT send expectedVin/expectedAccountId of stale target blindly.
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: vin, account: account, provisioned: true, cloudRev: 6)
        link.setStatus("lastCommit", ["batchId": "batch-fixed", "result": "committed", "rev": 6])
        let service = BoardKeyService(link: link)
        let outcomeService = await service.reconcileCloud(
            metadata: pendingCommitOp(), explicitlyRejected: false,
            hooks: makeHooks(currentTarget: { switchedTarget })
        )
        if case .targetMismatch = outcomeService {} else {
            XCTFail("本地目标已切换应返回 targetMismatch")
        }
        let ordinaryHasVin = link.hasParam("status.get", "expectedVin")
        XCTAssertFalse(ordinaryHasVin, "本地目标不匹配时不向板端发送旧 expectedVin 参数")

        // Also exercise SimulatedBoardLink real targetMatch computation with same last-4 wrong VIN.
        link.setProvisionedState(vin: "VINZZZZZZZZZZ1234", account: account, provisioned: true)
        let targetStatus = try await service.status(expectedVin: vin, expectedAccountId: account)
        XCTAssertEqual(targetStatus.vehicleHint, "1234")
        XCTAssertEqual(targetStatus.targetMatch, .mismatch, "尾号同为 1234 但完整 VIN 不同必须为 mismatch")
    }

    func testConnectReadForAnotherVehicleCannotConfirmThisCommit() async throws {
        let selected = target()
        let other = target(vin: "VINZZZZZZZZZZ1234")
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: other.vin, account: account, cloudRev: 6)
        link.setStatus("lastCommit", ["batchId": "batch-fixed", "result": "committed", "rev": 6])
        let service = BoardKeyService(link: link)
        let first = try await service.status(expectedVin: other.vin, expectedAccountId: other.accountId)
        XCTAssertEqual(first.targetMatch, .match)
        let outcome = await service.reconcileCloud(
            metadata: pendingCommitOp(), hooks: makeHooks(currentTarget: { selected }),
            initialRead: (status: first, comparedTo: other)
        )
        guard case .targetMismatch = outcome else { return XCTFail("不同车辆的匹配结果不能复用") }
        XCTAssertEqual(link.commandList(), ["status.get", "status.get"])
        XCTAssertEqual(link.stringParam("status.get", "expectedVin"), selected.vin)
    }

    func testReconcileLocalTargetSwitchKeepsPendingMetadata() async throws {
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: vin, account: account, provisioned: true, cloudRev: 6)
        link.setStatus("lastCommit", ["batchId": "batch-fixed", "result": "committed", "rev": 6])
        let history = MetadataHistoryBox()
        let service = BoardKeyService(link: link)
        let switched = target(epoch: "epoch-2")
        let outcome = await service.reconcileCloud(
            metadata: pendingCommitOp(), explicitlyRejected: false,
            hooks: makeHooks(currentTarget: { switched }, saveMetadata: { meta in history.append(meta) })
        )
        guard case .targetMismatch = outcome else {
            return XCTFail("本地目标已切换应返回 targetMismatch，实际 \(outcome)")
        }
        XCTAssertTrue(history.items.isEmpty, "目标不一致未确证结果时不得清除或覆盖待核对记录")
    }

    func testCommitStrictCriteriaMatrix() {
        let meta = pendingCommitOp(baseRev: 5, commitSent: true)
        let base = baseModernStatus() // cloudRev = 6 == baseRev + 1, lastCommit.rev = 6, match, storage ok

        XCTAssertEqual(
            BoardCloudReconciler.evaluateCommit(status: base, metadata: meta, currentTarget: target()),
            .committed(cloudRev: 6, controlReady: false)
        )
        // Successful configuration does not imply automatic control is available.
        let notReadyOutcome = BoardCloudReconciler.evaluateCommit(status: base, metadata: meta, currentTarget: target())
        XCTAssertNotEqual(notReadyOutcome.summaryText, BoardCloudWriteOutcome.committed(cloudRev: 6, controlReady: true).summaryText)
        XCTAssertTrue(notReadyOutcome.isConfirmedSuccess)

        var missingLast = base
        missingLast.lastCommit = nil
        assertPending(BoardCloudReconciler.evaluateCommit(status: missingLast, metadata: meta, currentTarget: target()))

        var wrongBatch = base
        wrongBatch.lastCommit = BoardLastCommit(batchId: "other-batch", result: .committed, rev: 6)
        assertPending(BoardCloudReconciler.evaluateCommit(status: wrongBatch, metadata: meta, currentTarget: target()))

        var clearedInstead = base
        clearedInstead.lastCommit = BoardLastCommit(batchId: "batch-fixed", result: .cleared, rev: 6)
        assertPending(BoardCloudReconciler.evaluateCommit(status: clearedInstead, metadata: meta, currentTarget: target()))

        var revMismatch = base
        revMismatch.lastCommit = BoardLastCommit(batchId: "batch-fixed", result: .committed, rev: 5)
        assertPending(BoardCloudReconciler.evaluateCommit(status: revMismatch, metadata: meta, currentTarget: target()))

        var jumpedRev = base
        jumpedRev.cloudRev = 7
        assertPending(BoardCloudReconciler.evaluateCommit(status: jumpedRev, metadata: meta, currentTarget: target()))

        var unknownTarget = base
        unknownTarget.targetMatch = .unknown
        assertPending(BoardCloudReconciler.evaluateCommit(status: unknownTarget, metadata: meta, currentTarget: target()))

        var nilTarget = base
        nilTarget.targetMatch = nil
        assertPending(BoardCloudReconciler.evaluateCommit(status: nilTarget, metadata: meta, currentTarget: target()))

        var degraded = base
        degraded.storageState = .degraded
        assertPending(BoardCloudReconciler.evaluateCommit(status: degraded, metadata: meta, currentTarget: target()))

        var wrongBoard = base
        wrongBoard.boardId = "OTHER-BOARD"
        assertPending(BoardCloudReconciler.evaluateCommit(status: wrongBoard, metadata: meta, currentTarget: target()))

        var legacyCaps = base
        legacyCaps.caps = 1
        assertPending(BoardCloudReconciler.evaluateCommit(status: legacyCaps, metadata: meta, currentTarget: target()))

        // Explicit board rejection + clean readback at baseRev -> old config retained.
        var baseRevStatus = base
        baseRevStatus.cloudRev = 5
        baseRevStatus.lastCommit = nil
        baseRevStatus.cloudProvisioned = false
        let rejectedOutcome = BoardCloudReconciler.evaluateCommit(
            status: baseRevStatus, metadata: pendingCommitOp(baseRev: 5, commitSent: false, previousProvisioned: false),
            currentTarget: target(), explicitlyRejected: true
        )
        if case .oldConfigRetained = rejectedOutcome {} else {
            XCTFail("明确未提交且回读代次未变、原配置保留应报旧配置保留")
        }

        // commitSent=true (receipt lost) + cloudRev still baseRev is NOT enough to claim oldConfigRetained -> pendingVerification.
        let uncertain = BoardCloudReconciler.evaluateCommit(
            status: baseRevStatus, metadata: pendingCommitOp(baseRev: 5, commitSent: true, previousProvisioned: false),
            currentTarget: target(), explicitlyRejected: false
        )
        assertPending(uncertain)
        XCTAssertTrue(uncertain.summaryText.contains("请勿依赖自动解闭锁"))
    }

    func testExplicitRejectionWithBoardStillOldTargetReturnsOldConfigRetained() {
        var status = baseModernStatus()
        status.caps = 3
        status.cloudRev = 5
        status.lastCommit = BoardLastCommit(batchId: "batch-old", result: .committed, rev: 5)
        status.targetMatch = .mismatch
        status.cloudProvisioned = true
        status.storageState = .ok
        status.maintenance = .normal
        let meta = pendingCommitOp(batchId: "batch-new", baseRev: 5, commitSent: true, previousProvisioned: true)

        let outcome = BoardCloudReconciler.evaluateCommit(
            status: status, metadata: meta, currentTarget: target(), explicitlyRejected: true
        )
        guard case .oldConfigRetained = outcome else {
            return XCTFail("明确被拒且原配置保留时不得被 targetMismatch 抢先阻断，实际 \(outcome)")
        }
        XCTAssertFalse(outcome.isConfirmedSuccess)
        XCTAssertTrue(outcome.summaryText.contains("原车辆"))
        XCTAssertTrue(outcome.summaryText.contains("权限"))
    }

    func testLostReceiptWithOldTargetMismatchRemainsPendingVerification() {
        var status = baseModernStatus()
        status.caps = 3
        status.cloudRev = 5
        status.lastCommit = BoardLastCommit(batchId: "batch-old", result: .committed, rev: 5)
        status.targetMatch = .mismatch
        status.cloudProvisioned = true
        status.storageState = .ok
        status.maintenance = .normal
        let meta = pendingCommitOp(batchId: "batch-new", baseRev: 5, commitSent: true, previousProvisioned: true)

        let outcome = BoardCloudReconciler.evaluateCommit(
            status: status, metadata: meta, currentTarget: target(), explicitlyRejected: false
        )
        guard case .pendingVerification = outcome else {
            return XCTFail("commitSent=true 且无明确拒绝、回执丢失时必须保持 pendingVerification，实际 \(outcome)")
        }
        XCTAssertFalse(outcome.isConfirmedSuccess)
    }

    func testOldConfigRetainedRequiresCompleteUnchangedEvidenceAndLocalTarget() {
        var status = baseModernStatus()
        status.caps = 3
        status.cloudRev = 5
        status.lastCommit = BoardLastCommit(batchId: "batch-old", result: .committed, rev: 5)
        status.targetMatch = .mismatch
        status.cloudProvisioned = true
        status.storageState = .ok
        status.maintenance = .normal
        let meta = pendingCommitOp(batchId: "batch-new", baseRev: 5, commitSent: true, previousProvisioned: true)

        func assertNotOld(_ outcome: BoardCloudWriteOutcome, _ reason: String) {
            if case .oldConfigRetained = outcome { XCTFail(reason) }
            XCTAssertFalse(outcome.isConfirmedSuccess, reason)
        }

        var active = status
        active.maintenance = .provision
        assertNotOld(BoardCloudReconciler.evaluateCommit(
            status: active, metadata: meta, currentTarget: target(), explicitlyRejected: true
        ), "维护/活跃写入未定时不得清除待核对")

        var degraded = status
        degraded.storageState = .degraded
        assertNotOld(BoardCloudReconciler.evaluateCommit(
            status: degraded, metadata: meta, currentTarget: target(), explicitlyRejected: true
        ), "存储异常不得判原配置保留")

        var changedProvision = status
        changedProvision.cloudProvisioned = false
        assertNotOld(BoardCloudReconciler.evaluateCommit(
            status: changedProvision, metadata: meta, currentTarget: target(), explicitlyRejected: true
        ), "cloudProvisioned 与写前不一致不得判原配置保留")

        var changedRev = status
        changedRev.cloudRev = 6
        assertNotOld(BoardCloudReconciler.evaluateCommit(
            status: changedRev, metadata: meta, currentTarget: target(), explicitlyRejected: true
        ), "cloudRev 变化不得判原配置保留")

        var sameBatch = status
        sameBatch.lastCommit = BoardLastCommit(batchId: "batch-new", result: .committed, rev: 5)
        assertNotOld(BoardCloudReconciler.evaluateCommit(
            status: sameBatch, metadata: meta, currentTarget: target(), explicitlyRejected: true
        ), "lastCommit 为本次批次时不得判原配置保留")

        var otherBoard = status
        otherBoard.boardId = "OTHER-BOARD"
        assertNotOld(BoardCloudReconciler.evaluateCommit(
            status: otherBoard, metadata: meta, currentTarget: target(), explicitlyRejected: true
        ), "跨板不得判原配置保留")

        assertNotOld(BoardCloudReconciler.evaluateCommit(
            status: status, metadata: meta, currentTarget: target(epoch: "epoch-2"), explicitlyRejected: true
        ), "本地目标不再匹配写前确认时不得判原配置保留")
    }

    func testRejectedVehicleSwitchServiceReconcileClearsMetadataWithoutRewriting() async throws {
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: "VINOLD0000000000", account: account, provisioned: true, cloudRev: 6)
        link.setStatus("lastCommit", ["batchId": "batch-old", "result": "committed", "rev": 6])
        let service = BoardKeyService(link: link)
        let meta = pendingCommitOp(batchId: UUID().uuidString, baseRev: 6, commitSent: true, previousProvisioned: true)
        let selected = target()
        let history = MetadataHistoryBox()

        let outcome = await service.reconcileCloud(
            metadata: meta, explicitlyRejected: true,
            hooks: makeHooks(currentTarget: { selected }, saveMetadata: { meta in history.append(meta) })
        )
        guard case .oldConfigRetained = outcome else {
            return XCTFail("明确拒绝后的只读核对应确认原配置保留，实际 \(outcome)")
        }
        XCTAssertEqual(history.items.count, 1)
        XCTAssertNil(history.items.last ?? nil, "确认原配置保留后必须清除待核对元数据")
        XCTAssertEqual(link.commandCount("cloud.commit"), 0)
        XCTAssertEqual(link.commandCount("cloud.begin"), 0)
        XCTAssertTrue(link.commandList().allSatisfy { $0 == "status.get" })
    }

    func testLostReceiptMismatchServiceReconcileKeepsMetadataAndNeverResends() async throws {
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: "VINOLD0000000000", account: account, provisioned: true, cloudRev: 6)
        link.setStatus("lastCommit", ["batchId": "batch-old", "result": "committed", "rev": 6])
        let service = BoardKeyService(link: link)
        let meta = pendingCommitOp(batchId: UUID().uuidString, baseRev: 6, commitSent: true, previousProvisioned: true)
        let selected = target()
        let history = MetadataHistoryBox()

        let outcome = await service.reconcileCloud(
            metadata: meta, explicitlyRejected: false,
            hooks: makeHooks(currentTarget: { selected }, saveMetadata: { meta in history.append(meta) })
        )
        guard case .pendingVerification = outcome else {
            return XCTFail("commitSent=true 且无明确拒绝时必须保持待核对，实际 \(outcome)")
        }
        XCTAssertTrue(history.items.isEmpty, "结果未定时不得清除或覆盖待核对元数据")
        XCTAssertEqual(link.commandCount("cloud.commit"), 0)
        XCTAssertEqual(link.commandCount("cloud.begin"), 0)
        XCTAssertTrue(link.commandList().allSatisfy { $0 == "status.get" })
    }

    // MARK: Factory reset evidence-based reconciliation

    private func resetCapableStatus() -> BoardStatus {
        var status = baseModernStatus()
        status.caps = 3
        status.initGeneration = 4
        status.initComplete = true
        status.slotDeviceId = "phone-aaaa1111"
        status.currentDevice = BoardBoundDevice(
            id: "phone-aaaa1111", label: "测试手机A", connected: true,
            blocked: false, enabled: true, autoEnabled: true, deviceRev: 1, permissionsKnown: true
        )
        status.savedConfig = BoardConfig()
        status.effectiveConfig = BoardConfig()
        status.trialState = .unverified
        status.trialStartedAtMs = 0
        status.pdpOnline = false
        status.flow = BoardFlowStatus(
            todayBytes: 100, windowBytes: 2_000,
            softBytes: 60 * 1024 * 1024, hardBytes: 80 * 1024 * 1024, tripped: false
        )
        status.cloudStateKnown = true
        return status
    }

    private func resetBaseline(from status: BoardStatus) -> BoardPendingResetBaseline {
        BoardPendingResetBaseline(
            boardId: status.boardId ?? "", bootId: status.bootId ?? "",
            initGeneration: status.initGeneration ?? 0,
            cloudRev: status.cloudRev ?? 0, cloudProvisioned: status.cloudProvisioned,
            lastCommit: status.lastCommit,
            configRev: status.configRev ?? 0, effectiveRev: status.effectiveRev ?? 0,
            savedConfig: status.savedConfig ?? BoardConfig(),
            effectiveConfig: status.effectiveConfig ?? BoardConfig(),
            phoneId: status.currentDevice?.id ?? "",
            autoEnabled: status.currentDevice?.autoEnabled ?? false
        )
    }

    private func assertResetPending(
        _ outcome: BoardResetRecoveryOutcome, _ reason: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard case .pendingVerification(let detail) = outcome else {
            return XCTFail("\(reason)，实际 \(outcome)", file: file, line: line)
        }
        XCTAssertFalse(detail.isEmpty, file: file, line: line)
    }

    func testResetRecoveryOnlyWhenFullUnchangedEvidenceProvesNotStarted() {
        let status = resetCapableStatus()
        let baseline = resetBaseline(from: status)

        let outcome = BoardResetReconciler.evaluate(
            status: status, baseline: baseline, expectedBoardId: boardId, authenticatedWithStoredKey: true
        )
        guard case .notStarted(let detail) = outcome else {
            return XCTFail("同板、认证通过且状态完全未变时应退出本次待核对，实际 \(outcome)")
        }
        XCTAssertTrue(detail.contains("原车辆配置"))
        XCTAssertTrue(detail.contains("权限"))
        XCTAssertTrue(detail.contains("不会自动"))

        // App 登录/目标变化会令 board targetMatch=mismatch，但重置判定只认板端未开始证据。
        var targetChanged = status
        targetChanged.targetMatch = .mismatch
        if case .notStarted = BoardResetReconciler.evaluate(
            status: targetChanged, baseline: baseline, expectedBoardId: boardId, authenticatedWithStoredKey: true
        ) {} else {
            XCTFail("本地目标变化不应被当成重置已开始的证据")
        }

        // Not using the stored admin key, missing baseline, or another board must remain pending.
        assertResetPending(BoardResetReconciler.evaluate(
            status: status, baseline: baseline, expectedBoardId: boardId, authenticatedWithStoredKey: false
        ), "未确认原管理密钥认证必须保留待核对")
        assertResetPending(BoardResetReconciler.evaluate(
            status: status, baseline: nil, expectedBoardId: boardId, authenticatedWithStoredKey: true
        ), "缺少重置前基线必须保留待核对")
        assertResetPending(BoardResetReconciler.evaluate(
            status: status, baseline: baseline, expectedBoardId: "OTHER-BOARD", authenticatedWithStoredKey: true
        ), "预期板标识不一致必须保留待核对")

        let mutations: [(String, (inout BoardStatus) -> Void)] = [
            ("换板", { $0.boardId = "OTHER-BOARD" }),
            ("启动标识变化", { $0.bootId = "boot-other" }),
            ("初始化代次变化", { $0.initGeneration = 5 }),
            ("存储降级", { $0.storageState = .degraded }),
            ("维护中", { $0.maintenance = .reset }),
            ("维护中 boot", { $0.maintenance = .boot }),
            ("未初始化完成", { $0.initComplete = false }),
            ("cloudRev 变化", { $0.cloudRev = 7 }),
            ("cloudProvisioned 变化", { $0.cloudProvisioned = false }),
            ("云端状态未知", { $0.cloudStateKnown = false }),
            ("lastCommit 变化", { $0.lastCommit = BoardLastCommit(batchId: "other", result: .committed, rev: 6) }),
            ("configRev 变化", { $0.configRev = 4 }),
            ("effectiveRev 变化", { $0.effectiveRev = 4 }),
            ("savedConfig 变化", { $0.savedConfig = BoardConfig(unlockDistance: .near, lockDistance: .standard) }),
            ("effectiveConfig 变化", { $0.effectiveConfig = BoardConfig(unlockDistance: .near, lockDistance: .standard) }),
            ("手机标识变化", { $0.currentDevice = BoardBoundDevice(
                id: "phone-bbbb2222", label: "另一台", connected: true,
                blocked: false, enabled: true, autoEnabled: true, deviceRev: 1, permissionsKnown: true
            ) }),
            ("自动权限变化", { status in
                guard var device = status.currentDevice else { return }
                device.autoEnabled = false
                status.currentDevice = device
            }),
        ]
        for (name, mutate) in mutations {
            var altered = status
            mutate(&altered)
            assertResetPending(BoardResetReconciler.evaluate(
                status: altered, baseline: baseline, expectedBoardId: boardId, authenticatedWithStoredKey: true
            ), "\(name)时不得确认重置未开始")
        }
    }

    func testLegacyPendingResetRecoveryRequiresSnapshotAndSameIdentifiers() {
        let status = resetCapableStatus()
        let snapshot = BoardHomeSnapshot(status: status, receivedAtMs: 1)
        XCTAssertNotNil(snapshot)
        guard let snapshot else { return }
        let outcome = BoardResetReconciler.evaluate(
            status: status, baseline: nil, expectedBoardId: boardId,
            authenticatedWithStoredKey: true,
            legacyBootId: status.bootId, legacyGeneration: status.initGeneration,
            legacySnapshot: snapshot
        )
        if case .notStarted = outcome {} else {
            XCTFail("旧版记录同板同 boot/代次且快照一致时应可恢复，实际 \(outcome)")
        }
        assertResetPending(BoardResetReconciler.evaluate(
            status: status, baseline: nil, expectedBoardId: boardId,
            authenticatedWithStoredKey: true,
            legacyBootId: "boot-other", legacyGeneration: status.initGeneration,
            legacySnapshot: snapshot
        ), "旧版记录 bootId 不一致不得恢复")
        assertResetPending(BoardResetReconciler.evaluate(
            status: status, baseline: nil, expectedBoardId: boardId,
            authenticatedWithStoredKey: true,
            legacyBootId: status.bootId, legacyGeneration: 9,
            legacySnapshot: snapshot
        ), "旧版记录初始化代次不一致不得恢复")
        assertResetPending(BoardResetReconciler.evaluate(
            status: status, baseline: nil, expectedBoardId: boardId,
            authenticatedWithStoredKey: true,
            legacyBootId: status.bootId, legacyGeneration: status.initGeneration,
            legacySnapshot: nil
        ), "旧版记录缺少已核对快照时不得恢复")

        var changed = status
        changed.slotDeviceId = "phone-bbbb2222"
        changed.currentDevice = BoardBoundDevice(
            id: "phone-bbbb2222", label: "另一台", connected: true,
            blocked: false, enabled: true, autoEnabled: true, deviceRev: 1, permissionsKnown: true
        )
        assertResetPending(BoardResetReconciler.evaluate(
            status: changed, baseline: nil, expectedBoardId: boardId,
            authenticatedWithStoredKey: true,
            legacyBootId: status.bootId, legacyGeneration: status.initGeneration,
            legacySnapshot: snapshot
        ), "旧版记录手机权限快照不一致不得恢复")
    }

    private func assertPending(_ outcome: BoardCloudWriteOutcome, file: StaticString = #filePath, line: UInt = #line) {
        if case .pendingVerification = outcome {
            return
        }
        XCTFail("期望 pendingVerification，实际为 \(outcome)", file: file, line: line)
    }

    func testClearVerifiedAndLostReceiptAndCriteria() async throws {
        // Normal clear verified.
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: vin, account: account, provisioned: true, cloudRev: 6)
        let service = BoardKeyService(link: link)
        let batch = UUID().uuidString
        let selected = target()
        let clearOutcome = try await service.clearCloudVerified(
            batchId: batch, expectedBoardId: boardId, expectedBaseRev: 6,
            hooks: makeHooks(currentTarget: { selected })
        )
        XCTAssertEqual(clearOutcome, .cleared(cloudRev: 7))
        let clearCount = link.commandCount("cloud.clear")
        XCTAssertEqual(clearCount, 1)
        let clearBatchSent = link.stringParam("cloud.clear", "batchId")
        let clearBaseSent = link.intParam("cloud.clear", "baseRev")
        XCTAssertEqual(clearBatchSent, batch)
        XCTAssertEqual(clearBaseSent, 6)

        // Lost clear receipt -> status readback only, never re-clear.
        let link2 = SimulatedBoardLink()
        link2.setProvisionedState(vin: vin, account: account, provisioned: true, cloudRev: 10)
        await link2.setDropClearReceipt(true)
        let service2 = BoardKeyService(link: link2)
        let batch2 = UUID().uuidString
        let outcome2 = try await service2.clearCloudVerified(
            batchId: batch2, expectedBoardId: boardId, expectedBaseRev: 10,
            hooks: makeHooks(currentTarget: { selected })
        )
        XCTAssertEqual(outcome2, .cleared(cloudRev: 11))
        let clearCount2 = link2.commandCount("cloud.clear")
        XCTAssertEqual(clearCount2, 1, "清除回执丢失绝不自动重发 cloud.clear")

        // Pure clear criteria matrix.
        var clearStatus = baseModernStatus()
        clearStatus.cloudRev = 8
        clearStatus.cloudProvisioned = false
        clearStatus.lastCommit = BoardLastCommit(batchId: "clear-1", result: .cleared, rev: 8)
        let clearMeta = BoardPendingCloudOp(
            batchId: "clear-1", baseRev: 7, kind: .clear, boardId: boardId,
            targetDigest: target().digest, previousProvisioned: true, commitSent: true, createdAtMs: 1
        )
        XCTAssertEqual(BoardCloudReconciler.evaluateClear(status: clearStatus, metadata: clearMeta, currentTarget: target()), .cleared(cloudRev: 8))

        var stillProvisioned = clearStatus
        stillProvisioned.cloudProvisioned = true
        if case .pendingVerification = BoardCloudReconciler.evaluateClear(status: stillProvisioned, metadata: clearMeta, currentTarget: target()) {} else {
            XCTFail("cloudProvisioned 仍为 true 时不得报清除成功")
        }
        var wrongResult = clearStatus
        wrongResult.lastCommit = BoardLastCommit(batchId: "clear-1", result: .committed, rev: 8)
        if case .pendingVerification = BoardCloudReconciler.evaluateClear(status: wrongResult, metadata: clearMeta, currentTarget: target()) {} else {
            XCTFail("lastCommit 非 cleared 时不得报清除成功")
        }
        var degradedClear = clearStatus
        degradedClear.storageState = .degraded
        if case .pendingVerification = BoardCloudReconciler.evaluateClear(status: degradedClear, metadata: clearMeta, currentTarget: target()) {} else {
            XCTFail("storageState=degraded 时不得报清除成功")
        }
    }


    func testClearReconcileRequiresCurrentTargetExceptLegacyMarker() async throws {
        var status = baseModernStatus()
        status.cloudRev = 8
        status.cloudProvisioned = false
        status.cloudStateKnown = true
        status.lastCommit = BoardLastCommit(batchId: "clear-target", result: .cleared, rev: 8)
        let selected = target()
        let metadata = BoardPendingCloudOp(
            batchId: "clear-target", baseRev: 7, kind: .clear, boardId: boardId,
            targetDigest: selected.digest, previousProvisioned: true, commitSent: true, createdAtMs: 1
        )

        XCTAssertEqual(
            BoardCloudReconciler.evaluateClear(status: status, metadata: metadata, currentTarget: selected),
            .cleared(cloudRev: 8)
        )
        if case .targetMismatch = BoardCloudReconciler.evaluateClear(
            status: status, metadata: metadata, currentTarget: target(epoch: "epoch-2")
        ) {} else {
            XCTFail("清除记录不得复用跨身份 epoch 的当前目标")
        }
        if case .targetMismatch = BoardCloudReconciler.evaluateClear(
            status: status, metadata: metadata, currentTarget: nil
        ) {} else {
            XCTFail("正常清除记录缺少当前目标时必须保持待核对")
        }

        var legacy = metadata
        legacy.targetDigest = "clear"
        XCTAssertEqual(
            BoardCloudReconciler.evaluateClear(status: status, metadata: legacy, currentTarget: nil),
            .cleared(cloudRev: 8)
        )
    }

    func testClearReconcileDoesNotUseStaleLocalTarget() async throws {
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: vin, account: account, provisioned: false, cloudRev: 7)
        link.setStatus("lastCommit", ["batchId": "clear-stale", "result": "cleared", "rev": 7])
        let selected = target()
        let switchedTarget = target(epoch: "epoch-2")
        let metadata = BoardPendingCloudOp(
            batchId: "clear-stale", baseRev: 6, kind: .clear, boardId: boardId,
            targetDigest: selected.digest, previousProvisioned: true, commitSent: true, createdAtMs: 1
        )
        let history = MetadataHistoryBox()
        let outcome = await BoardKeyService(link: link).reconcileCloud(
            metadata: metadata,
            hooks: makeHooks(
                currentTarget: { switchedTarget },
                saveMetadata: { item in history.append(item) }
            )
        )
        guard case .targetMismatch = outcome else {
            return XCTFail("自动 clear 对账必须拒绝跨身份目标，实际 \(outcome)")
        }
        XCTAssertTrue(history.items.isEmpty)
        XCTAssertTrue(link.commandList().isEmpty, "目标不一致时不应读取或重发 clear")
    }

    func testClearSendThenFinalizeSaveFailureKeepsPendingAndDoesNotReplay() async throws {
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: vin, account: account, provisioned: true, cloudRev: 6)
        let selected = target()
        let history = MetadataHistoryBox()
        let outcome = try await BoardKeyService(link: link).clearCloudVerified(
            batchId: UUID().uuidString, expectedBoardId: boardId, expectedBaseRev: 6,
            hooks: makeHooks(currentTarget: { selected }, saveMetadata: { item in
                history.append(item)
                if item == nil { throw BoardKeyError(code: .busy) }
            })
        )
        guard case .pendingVerification = outcome else {
            return XCTFail("cloud.clear 已发送但收尾保存失败必须保持待核对，实际 \(outcome)")
        }
        XCTAssertEqual(link.commandCount("cloud.clear"), 1)
        let metadata = try XCTUnwrap(history.items.compactMap { $0 }.last)

        let second = await BoardKeyService(link: link).reconcileCloud(
            metadata: metadata,
            hooks: makeHooks(currentTarget: { selected }, saveMetadata: { _ in
                throw BoardKeyError(code: .busy)
            })
        )
        if case .pendingVerification = second {} else {
            XCTFail("收尾仍失败时不得清除待核对记录，实际 \(second)")
        }
        XCTAssertEqual(link.commandCount("cloud.clear"), 1, "只读重核不得重发 cloud.clear")
    }
    func testLegacyBoardAndPreflightAndSessionGuardRefusals() async throws {
        // Only caps 3 supports credential changes, even if caps 2 supports OTA.
        for capsValue in [1, 2, 4, NSNull()] as [Any] {
            let link = SimulatedBoardLink()
            link.setStatus("caps", capsValue)
            let service = BoardKeyService(link: link)
            do {
                _ = try await service.provisionVerified(
                    provision: try provision(), target: target(), expectedBoardId: boardId, hooks: makeHooks()
                )
                XCTFail("旧固件必须拒绝凭据写入")
            } catch let error as BoardKeyError {
                XCTAssertEqual(error.code, .unsupported)
            }
            do {
                _ = try await service.clearCloudVerified(expectedBoardId: boardId, hooks: makeHooks())
                XCTFail("旧固件必须拒绝凭据清除")
            } catch let error as BoardKeyError {
                XCTAssertEqual(error.code, .unsupported)
            }
            let beginCount = link.commandCount("cloud.begin")
            let commitCount = link.commandCount("cloud.commit")
            let clearCount = link.commandCount("cloud.clear")
            XCTAssertEqual(beginCount, 0)
            XCTAssertEqual(commitCount, 0)
            XCTAssertEqual(clearCount, 0)
        }

        // expectedBoardId mismatch / expectedBaseRev mismatch / maintenance != normal / storage degraded.
        let cases: [(String, Int, String?, String?)] = [
            ("OTHER-BOARD", 4, "normal", "ok"),
            (boardId, 99, "normal", "ok"),

            (boardId, 4, "boot", "ok"),
            (boardId, 4, "ota", "ok"),
            (boardId, 4, "normal", "degraded"),
        ]
        for (expectedB, expectedRev, maint, storage) in cases {
            let link = SimulatedBoardLink()
            link.setStatus("cloudRev", 4)
            link.setStatus("maintenance", maint)
            link.setStatus("storageState", storage)
            let service = BoardKeyService(link: link)
            do {
                _ = try await service.provisionVerified(
                    provision: try provision(), target: target(),
                    expectedBoardId: expectedB, expectedBaseRev: expectedRev, hooks: makeHooks()
                )
                XCTFail("前置条件不满足时不得进入分片写入: \(expectedB) rev=\(expectedRev)")
            } catch let error as BoardKeyError {
                XCTAssertTrue(error.isBoardErrorReply == false, "前置校验错误在本地/状态读取阶段抛出")
            }
            let beginCount = link.commandCount("cloud.begin")
            let commitCount = link.commandCount("cloud.commit")
            XCTAssertEqual(beginCount, 0)
            XCTAssertEqual(commitCount, 0)
        }

        // Non-UUID batchId rejected locally.
        do {
            _ = try await BoardKeyService(link: SimulatedBoardLink()).provisionVerified(
                provision: try provision(), target: target(), batchId: "not-a-uuid", hooks: makeHooks()
            )
            XCTFail("非 UUID batchId 必须拒绝")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .invalid)
        }

        // Pre-commit session guard flips false -> cloud.abort executed, zero cloud.commit, .abortedBeforeCommit.
        let linkSwitch = SimulatedBoardLink()
        linkSwitch.setStatus("cloudRev", 4)
        let guardCalls = CallCounter()
        let target = target()
        let outcomeAbort = try await BoardKeyService(link: linkSwitch).provisionVerified(
            provision: try provision(), target: target, batchId: UUID().uuidString,
            expectedBoardId: boardId, expectedBaseRev: 4,
            hooks: BoardCloudHooks(
                sessionGuard: {
                    // Call 1 is preflight (true), call 2 is pre-commit identity check (false).
                    let index = guardCalls.increment()
                    return index == 1
                },
                reconnect: {},
                currentTarget: { target },
                saveMetadata: { _ in }
            )
        )
        guard case .abortedBeforeCommit = outcomeAbort else {
            return XCTFail("提交前会话版本变化必须中止在 cloud.commit 之前")
        }
        let switchCommands = linkSwitch.commandList()
        XCTAssertTrue(switchCommands.contains("cloud.abort"))
        XCTAssertFalse(switchCommands.contains("cloud.commit"))
        XCTAssertTrue(switchCommands.contains("cloud.fieldBegin"), "应在完成分片暂存后的提交前门禁中止")

        // sessionGuard false from very start -> throws cancelled before any board status or write.
        let linkStart = SimulatedBoardLink()
        do {
            _ = try await BoardKeyService(link: linkStart).provisionVerified(
                provision: try provision(), target: target, hooks: makeHooks(sessionGuard: { false })
            )
            XCTFail("会话未通过初始核对不得开始")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .cancelled)
        }
        let startCommands = linkStart.commandList()
        XCTAssertTrue(startCommands.isEmpty)
    }

    // MARK: OTA verifier & OTA service flow

    private func otaMetadata(
        beforeBuild: String? = String(repeating: "a", count: 64),
        targetBuild: String = String(repeating: "b", count: 64)
    ) -> BoardPendingOta {
        BoardPendingOta(
            attemptId: "attempt-current", boardId: boardId, preBootId: "boot-before",
            beforeBuildId: beforeBuild, targetBuildId: targetBuild,
            targetProject: "gwmkey_c3", targetVersion: "5.0.0",
            otaEndSent: true, createdAtMs: 100
        )
    }

    private func otaStatus(
        build: String = String(repeating: "b", count: 64),
        lastResult: BoardLastOtaResult? = .confirmed,
        otaState: BoardOtaState? = .VALID,
        attemptId: String = "attempt-current",
        targetBuildId: String = String(repeating: "b", count: 64)
    ) -> BoardStatus {
        BoardStatus(
            firmwareVersion: "5.0.0", uptimeMs: 20_000, hidMode: 1, slotDeviceId: nil,
            blockedCount: 0, cloudProvisioned: true, accessTokenDays: nil, securityTokenDays: nil,
            flow: nil, lastEvent: nil, lastCommand: nil,
            caps: 2, boardId: boardId, bootId: "boot-after", maintenance: .normal, storageState: .ok,
            cloudRev: 4, runningProject: "gwmkey_c3", runningBuildId: build,
            otaState: otaState,
            lastOta: lastResult.map { BoardLastOta(attemptId: attemptId, targetBuildId: targetBuildId, result: $0) }
        )
    }

    func testFirstInstallRequiresItsOwnProofAndNewInitializationNotLastOta() {
        var meta = otaMetadata()
        meta.firstInstall = true
        var s = otaStatus()
        s.caps = 3
        s.initGeneration = 1
        s.initComplete = true
        let success = BoardOtaCheckResult.confirmed(version: "5.0.0")
        XCTAssertNotEqual(BoardOtaVerifier.evaluate(status: s, metadata: meta), success)
        s.lastOta = nil
        s.installProof = BoardInstallProof(attemptId: meta.attemptId, targetBuildId: meta.targetBuildId)
        XCTAssertEqual(BoardOtaVerifier.evaluate(status: s, metadata: meta), success)
        let corruptions: [(inout BoardStatus) -> Void] = [
            { $0.boardId = "other" }, { $0.bootId = meta.preBootId }, { $0.initGeneration = 0 },
            { $0.initComplete = false }, { $0.storageState = .degraded }, { $0.maintenance = .reset },
            { $0.runningProject = "other" }, { $0.runningBuildId = meta.beforeBuildId },
            { $0.otaState = .PENDING_VERIFY }, { $0.caps = 2 },
            { $0.installProof = BoardInstallProof(attemptId: "old", targetBuildId: meta.targetBuildId) },
        ]
        for corrupt in corruptions {
            var altered = s
            corrupt(&altered)
            XCTAssertNotEqual(BoardOtaVerifier.evaluate(status: altered, metadata: meta), success)
        }
        meta.firstInstall = false
        XCTAssertNotEqual(BoardOtaVerifier.evaluate(status: s, metadata: meta), success)
    }

    func testOtaVerifierSuccessAndRollbackStrictMatrix() {
        let meta = otaMetadata()
        let good = otaStatus()
        XCTAssertEqual(BoardOtaVerifier.evaluate(status: good, metadata: meta), .confirmed(version: "5.0.0"))

        // Every required success condition must hold.
        var noReboot = good
        noReboot.bootId = "boot-before"
        if case .pendingVerification(let reason) = BoardOtaVerifier.evaluate(status: noReboot, metadata: meta) {
            XCTAssertFalse(reason.isEmpty)
        } else {
            XCTFail("bootId 未变化不得判升级成功")
        }

        var wrongBoard = good
        wrongBoard.boardId = "OTHER"
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: wrongBoard, metadata: meta) {} else {
            XCTFail("跨板状态不得判成功")
        }

        var wrongBuild = good
        wrongBuild.runningBuildId = String(repeating: "c", count: 64)
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: wrongBuild, metadata: meta) {} else {
            XCTFail("runningBuildId != targetBuildId 不得判成功")
        }

        var wrongProject = good
        wrongProject.runningProject = "other_project"
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: wrongProject, metadata: meta) {} else {
            XCTFail("runningProject 不一致不得判成功")
        }

        var pendingState = good
        pendingState.otaState = .PENDING_VERIFY
        if case .stillStarting = BoardOtaVerifier.evaluate(status: pendingState, metadata: meta) {} else {
            XCTFail("otaState=PENDING_VERIFY 只能进入待确认重查，不得直接报成功")
        }

        var unknownState = good
        unknownState.otaState = .UNKNOWN
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: unknownState, metadata: meta) {} else {
            XCTFail("otaState=UNKNOWN 不得判成功")
        }

        var degraded = good
        degraded.storageState = .degraded
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: degraded, metadata: meta) {} else {
            XCTFail("存储降级不得判成功")
        }

        var maintOta = good
        maintOta.maintenance = .ota
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: maintOta, metadata: meta) {} else {
            XCTFail("maintenance=ota 未恢复 normal 不得判成功")
        }

        // Old attempt's confirmed record never confirms this round's upload.
        let oldAttempt = otaStatus(attemptId: "attempt-old")
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: oldAttempt, metadata: meta) {} else {
            XCTFail("旧 attemptId 的 confirmed 记录不得点亮本次成功")
        }
        // Missing lastOta.
        let noLast = otaStatus(lastResult: nil)
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: noLast, metadata: meta) {} else {
            XCTFail("缺少 lastOta 不得判成功")
        }

        // Rollback: ONLY same attemptId/targetBuildId, new bootId, result=rolledBack and running back on beforeBuildId.
        let rolled = otaStatus(
            build: String(repeating: "a", count: 64), lastResult: .rolledBack
        )
        if case .rolledBack = BoardOtaVerifier.evaluate(status: rolled, metadata: meta) {} else {
            XCTFail("满足同轮 rolledBack 全部证据时应报告回滚")
        }

        // failed result is NOT rolledBack even when old build is running.
        let failedOldBuild = otaStatus(
            build: String(repeating: "a", count: 64), lastResult: .failed, otaState: .UNKNOWN
        )
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: failedOldBuild, metadata: meta) {} else {
            XCTFail("result=failed 不得称为 rolledBack")
        }

        // Old attempt's rolledBack record is NOT this round's rollback.
        let oldRollback = otaStatus(
            build: String(repeating: "a", count: 64), lastResult: .rolledBack, attemptId: "attempt-old"
        )
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: oldRollback, metadata: meta) {} else {
            XCTFail("旧 attemptId 的 rolledBack 不得算本轮回滚")
        }

        // rolledBack without boot change -> not confirmed rollback.
        var rollbackSameBoot = rolled
        rollbackSameBoot.bootId = "boot-before"
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: rollbackSameBoot, metadata: meta) {} else {
            XCTFail("bootId 未变化不得确认回滚已发生")
        }

        // rolledBack while running target build -> pendingVerification.
        var rollbackRunningTarget = rolled
        rollbackRunningTarget.runningBuildId = meta.targetBuildId
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: rollbackRunningTarget, metadata: meta) {} else {
            XCTFail("运行构建仍是目标构建不得报告已回滚")
        }

        // Missing pre-upgrade baseline -> manualVerification.
        let missingBaseline = otaMetadata(beforeBuild: nil)
        if case .manualVerification = BoardOtaVerifier.evaluate(status: good, metadata: missingBaseline) {} else {
            XCTFail("缺少升级前基线必须转人工核对，不猜成功或回滚")
        }

        XCTAssertEqual(BoardOtaVerifier.phase(for: .confirmed(version: "5.0.0")), .done("5.0.0"))
        if case .pendingVerification = BoardOtaVerifier.phase(for: .stillStarting("等待中")) {} else {
            XCTFail("stillStarting 映射为 pendingVerification")
        }
    }

    func testOtaFailedTerminalRequiresCompleteOrdinaryProof() {
        var metadata = otaMetadata()
        metadata.firstInstall = false
        metadata.previousGeneration = 7
        let originalBuild = String(repeating: "a", count: 64)
        var status = otaStatus(build: originalBuild, lastResult: .failed)
        status.caps = 3
        status.initGeneration = 7
        status.initComplete = true

        let terminal = BoardOtaCheckResult.failed(detail: "本次升级失败，仍运行原固件")
        XCTAssertEqual(BoardOtaVerifier.evaluate(status: status, metadata: metadata), terminal)
        XCTAssertEqual(BoardOtaVerifier.phase(for: terminal), .failed("本次升级失败，仍运行原固件"))

        let corruptions: [(String, (inout BoardStatus) -> Void)] = [
            ("错板", { $0.boardId = "OTHER" }),
            ("同一启动", { $0.bootId = metadata.preBootId }),
            ("首次换代协议", { $0.caps = 2 }),
            ("初始化未完成", { $0.initComplete = false }),
            ("初始化代次变化", { $0.initGeneration = 8 }),
            ("原工程不符", { $0.runningProject = "other_project" }),
            ("目标仍在运行", { $0.runningBuildId = metadata.targetBuildId }),
            ("镜像状态未知", { $0.otaState = .UNKNOWN }),
            ("存储异常", { $0.storageState = .degraded }),
            ("仍在维护", { $0.maintenance = .ota }),
            ("旧尝试", { $0.lastOta = BoardLastOta(attemptId: "attempt-old", targetBuildId: metadata.targetBuildId, result: .failed) }),
        ]
        for (label, corrupt) in corruptions {
            var altered = status
            corrupt(&altered)
            if case .pendingVerification = BoardOtaVerifier.evaluate(status: altered, metadata: metadata) {
                continue
            }
            XCTFail("\(label) 证据不完整时不得解除普通 OTA 冻结")
        }

        var noEnd = metadata
        noEnd.otaEndSent = false
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: status, metadata: noEnd) {} else {
            XCTFail("未记录 ota.end 提交不得判明确失败")
        }
        var noGeneration = metadata
        noGeneration.previousGeneration = nil
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: status, metadata: noGeneration) {} else {
            XCTFail("缺少初始化代次不得判明确失败")
        }
        var firstInstall = metadata
        firstInstall.firstInstall = true
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: status, metadata: firstInstall) {} else {
            XCTFail("首次换代不得套用普通 OTA 失败收尾")
        }
        var sameBuild = metadata
        sameBuild.targetBuildId = originalBuild
        status.lastOta = BoardLastOta(attemptId: sameBuild.attemptId, targetBuildId: originalBuild, result: .failed)
        if case .pendingVerification = BoardOtaVerifier.evaluate(status: status, metadata: sameBuild) {} else {
            XCTFail("目标构建与原运行构建相同不得解除冻结")
        }
        status.lastOta = BoardLastOta(attemptId: metadata.attemptId, targetBuildId: metadata.targetBuildId, result: .failed)
        var pending = status
        pending.otaState = .PENDING_VERIFY
        if case .stillStarting = BoardOtaVerifier.evaluate(status: pending, metadata: metadata) {} else {
            XCTFail("PENDING_VERIFY 仍需等待，不得判明确失败")
        }
    }

    func testOtaUploadChunkBoundsAndEndAbortSemantics() async throws {
        // Chunk limit respects min(180, maxWrite-10, boardMaxChunk).
        let link = SimulatedBoardLink(maxWriteLength: 120)
        await link.setOtaMaxChunk(160)
        let service = BoardKeyService(link: link)
        let image = try BoardFirmwareOta.validate(data: makeSyntheticFirmwareBin(size: 500)).get()
        _ = try await service.uploadFirmware(image: image) { _ in }
        let frames = link.otaFramesSnapshot()
        // Payloads: 110, 110, 110, 110, 60 -> 5 frames, all frame.count <= maxWrite 120.
        XCTAssertEqual(frames.count, 5)
        XCTAssertEqual(frames.map(\.count), [120, 120, 120, 120, 70])
        XCTAssertTrue(frames.allSatisfy { $0.count <= 120 })

        // Board maxChunk smaller than BLE capacity wins.
        let link2 = SimulatedBoardLink(maxWriteLength: 244)
        await link2.setOtaMaxChunk(80)
        let service2 = BoardKeyService(link: link2)
        _ = try await service2.uploadFirmware(image: image) { _ in }
        let frames2 = link2.otaFramesSnapshot()
        XCTAssertEqual(frames2.count, 7) // ceil(500/80) = 7
        XCTAssertTrue(frames2.allSatisfy { $0.count <= 10 + 80 })

        // Too-small MTU rejects before any chunk write.
        let linkTiny = SimulatedBoardLink(maxWriteLength: 10)
        do {
            _ = try await BoardKeyService(link: linkTiny).uploadFirmware(image: image) { _ in }
            XCTFail("maxWrite-10 < 1 时必须在写入前拒绝")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .transport)
        }
        let tinyFrames = linkTiny.otaFramesSnapshot()
        XCTAssertTrue(tinyFrames.isEmpty)

        // Non-UUID attemptId rejected by ota.begin.
        do {
            _ = try await service2.beginOta(image: image, attemptId: "bad-attempt")
            XCTFail("非 UUID attemptId 必须拒绝")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .invalid)
        }

        // Explicit board rejection of ota.end -> safe to abort & throw (switch not committed).
        let linkReject = SimulatedBoardLink()
        linkReject.setOtaEndMode("reject")
        do {
            _ = try await BoardKeyService(link: linkReject).uploadFirmware(image: image) { _ in }
            XCTFail("ota.end 被板端明确拒绝必须抛错")
        } catch let error as BoardKeyError {
            XCTAssertEqual(error.code, .otaBadImage)
            XCTAssertTrue(error.isBoardErrorReply)
        }
        let rejectCmds = linkReject.commandList()
        XCTAssertTrue(rejectCmds.contains("ota.end"))
        let endIdx = try XCTUnwrap(rejectCmds.firstIndex(of: "ota.end"))
        let abortAfterEnd = rejectCmds.dropFirst(endIdx).contains("ota.abort")
        XCTAssertTrue(abortAfterEnd, "板端明确未切换 ota.end 后可清理中止")

        // Transport loss on ota.end -> endReceiptUncertain, NEVER sends ota.abort, max progress waitingRestart.
        let linkDrop = SimulatedBoardLink()
        linkDrop.setOtaEndMode("dropTransport")
        let progressBox = ProgressRecorder()
        let dropResult = try await BoardKeyService(link: linkDrop).uploadFirmware(
            image: image,
            progress: { progressBox.record($0) }
        )
        XCTAssertEqual(dropResult, .endReceiptUncertain)
        let dropCmds = linkDrop.commandList()
        XCTAssertTrue(dropCmds.contains("ota.end"))
        XCTAssertFalse(dropCmds.contains("ota.abort"), "ota.end 后链路丢失说明切换可能已提交，严禁再发 ota.abort 中止")
        XCTAssertEqual(progressBox.all.last?.phase, .waitingRestart)
        XCTAssertFalse(progressBox.all.contains { if case .done = $0.phase { return true }; return false })
    }

    func testVerifyOtaAfterRestartReconnectsAndNeverReuploads() async throws {
        let link = SimulatedBoardLink()
        // Start with board still on old boot -> verifyOtaAfterRestart sees preBootId first.
        link.setStatus("bootId", "boot-before")
        link.setStatus("runningBuildId", String(repeating: "a", count: 64))
        link.setStatus("lastOta", NSNull())

        let meta = otaMetadata()
        let targetBuild = meta.targetBuildId
        let reconnects = CallCounter()
        let sleeps = CallCounter()
        let statusReads = CallCounter()

        let result = await BoardKeyService(link: link).verifyOtaAfterRestart(
            metadata: meta,
            reconnect: {
                _ = reconnects.increment()
                try await link.open()
            },
            onStatus: { _ in
                let readNumber = statusReads.increment()
                if readNumber == 1 {
                    // Board reboots into new slot (PENDING_VERIFY) and next status.get link read drops once.
                    link.setStatus("bootId", "boot-after")
                    link.setStatus("otaState", "PENDING_VERIFY")
                    link.setStatus("lastOta", [
                        "attemptId": "attempt-current",
                        "targetBuildId": targetBuild,
                        "result": "pending",
                    ])
                    link.setStatusFailures(1)
                } else if readNumber == 3 {
                    // First-boot health check finishes; next fetched snapshot will reflect confirmation.
                    link.setStatus("otaState", "VALID")
                    link.setStatus("maintenance", "normal")
                    link.setStatus("runningBuildId", targetBuild)
                    link.setStatus("lastOta", [
                        "attemptId": "attempt-current",
                        "targetBuildId": targetBuild,
                        "result": "confirmed",
                    ])
                }
            },
            maxAttempts: 8,
            intervalNanoseconds: 1,
            sleep: { _ in
                _ = sleeps.increment()
            }
        )
        XCTAssertEqual(result, .confirmed(version: "1.2.3"))
        XCTAssertEqual(reconnects.value, 1, "重启核对中断链后通过 reconnect 恢复")
        XCTAssertGreaterThan(sleeps.value, 0)
        let beginCount = link.commandCount("ota.begin")
        XCTAssertEqual(beginCount, 0, "重启后核对绝不重新上传固件")
    }
}

private final class FailureTrigger: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func armStatusFailures(_ link: SimulatedBoardLink, count: Int) async {
        let already = lock.withLock {
            defer { fired = true }
            return fired
        }
        if !already {
            link.setStatusFailures(count)
        }
    }

    func reconnect(_ link: SimulatedBoardLink) async {
        _ = try? await link.open()
    }
}
