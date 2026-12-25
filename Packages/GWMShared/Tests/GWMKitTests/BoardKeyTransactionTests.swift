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
        XCTAssertEqual(BoardCloudReconciler.evaluateClear(status: clearStatus, metadata: clearMeta), .cleared(cloudRev: 8))

        var stillProvisioned = clearStatus
        stillProvisioned.cloudProvisioned = true
        if case .pendingVerification = BoardCloudReconciler.evaluateClear(status: stillProvisioned, metadata: clearMeta) {} else {
            XCTFail("cloudProvisioned 仍为 true 时不得报清除成功")
        }
        var wrongResult = clearStatus
        wrongResult.lastCommit = BoardLastCommit(batchId: "clear-1", result: .committed, rev: 8)
        if case .pendingVerification = BoardCloudReconciler.evaluateClear(status: wrongResult, metadata: clearMeta) {} else {
            XCTFail("lastCommit 非 cleared 时不得报清除成功")
        }
        var degradedClear = clearStatus
        degradedClear.storageState = .degraded
        if case .pendingVerification = BoardCloudReconciler.evaluateClear(status: degradedClear, metadata: clearMeta) {} else {
            XCTFail("storageState=degraded 时不得报清除成功")
        }
    }

    func testLegacyBoardAndPreflightAndSessionGuardRefusals() async throws {
        // caps < 2 (and missing caps) -> zero unreliable writes or clear.
        for capsValue in [1, NSNull()] as [Any] {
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
            (boardId, 4, "calibration", "ok"),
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
