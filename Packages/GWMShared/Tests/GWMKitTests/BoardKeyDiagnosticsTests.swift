import Foundation
import GWMCore
import XCTest
@testable import GWMKit

final class BoardKeyDiagnosticsTests: XCTestCase {
    private func logItem(
        _ seq: UInt64, kind: String, result: String, deviceId: String? = nil,
        atMs: Int64? = nil, detail: String? = nil
    ) -> BoardLogItem {
        BoardLogItem(
            seq: seq, atMs: atMs ?? Int64(seq * 1_000), kind: kind, result: result,
            bytes: 0, flowTodayBytes: 0, detail: detail, deviceId: deviceId
        )
    }

    private func makeRound(start: UInt64 = 10) -> BoardFieldVerification {
        BoardFieldVerification(
            boardId: "B-1", bootId: "boot-1", targetDeviceId: "phone-A",
            startSeqExclusive: start, startedAtPhoneMs: 1_700_000_000_000
        )
    }

    // MARK: D1 Field three-step ordered same-board/boot/phone verification

    func testFieldVerificationIgnoresHistoryAndOtherPhonesAndKeepsOrder() {
        var round = makeRound(start: 10)

        // Pre-start history (seq <= startSeqExclusive) must never light up green checks.
        round.ingest(
            items: [
                logItem(8, kind: "prox", result: "inside", deviceId: "phone-A"),
                logItem(9, kind: "cloud", result: "lockSent", deviceId: "phone-A"),
                logItem(10, kind: "cloud", result: "unlockSent", deviceId: "phone-A"),
            ],
            pageGap: false, pageBootId: "boot-1", currentBoardId: "B-1", currentBootId: "boot-1"
        )
        XCTAssertFalse(round.step1Done)
        XCTAssertFalse(round.step2Done)
        XCTAssertFalse(round.step3Done)

        // Contiguous seqs 11..20:
        // - cross-phone events (11, 13, 15) never advance target steps but DO count for seq continuity.
        // - seq 14 unlockSent arrives before target lockSent -> cannot jump straight to step 3.
        // - seq 16 cloud/accepted is not lockSent; seq 17 lockSent is step 2; seq 18 lockSent repeat doesn't count as step 3.
        round.ingest(
            items: [
                logItem(11, kind: "ble", result: "ready", deviceId: "phone-B"),
                logItem(12, kind: "ble", result: "ready", deviceId: "phone-A"),
                logItem(13, kind: "cloud", result: "lockSent", deviceId: "phone-B"),
                logItem(14, kind: "cloud", result: "unlockSent", deviceId: "phone-A"),
                logItem(15, kind: "prox", result: "inside", deviceId: nil),
                logItem(16, kind: "cloud", result: "accepted", deviceId: "phone-A"),
                logItem(17, kind: "cloud", result: "lockSent", deviceId: "phone-A"),
                logItem(18, kind: "cloud", result: "lockSent", deviceId: "phone-A"),
            ],
            pageGap: false, pageBootId: "boot-1", currentBoardId: "B-1", currentBootId: "boot-1"
        )
        XCTAssertEqual(round.step1Seq, 12)
        XCTAssertEqual(round.step2Seq, 17)
        XCTAssertTrue(round.step1Done)
        XCTAssertTrue(round.step2Done)
        XCTAssertFalse(round.step3Done, "重复的 lockSent 或乱序 unlockSent 不能完成第 3 步")

        round.ingest(
            items: [logItem(19, kind: "cloud", result: "unlockSent", deviceId: "phone-A")],
            pageGap: false, pageBootId: "boot-1", currentBoardId: "B-1", currentBootId: "boot-1"
        )
        XCTAssertTrue(round.step3Done)
        XCTAssertEqual(round.step3Seq, 19)
        XCTAssertTrue(round.progressText.contains("3/3"))

        // Reboot after completion immediately clears all computed green checks.
        round.ingest(
            items: [logItem(20, kind: "sys", result: "boot", deviceId: nil)],
            pageGap: false, pageBootId: "boot-1", currentBoardId: "B-1", currentBootId: "boot-2"
        )
        XCTAssertNotNil(round.interruptedReason)
        XCTAssertFalse(round.step1Done)
        XCTAssertFalse(round.step2Done)
        XCTAssertFalse(round.step3Done)
        XCTAssertTrue(round.progressText.contains("中断"))
    }

    func testFieldVerificationStep1VariantAndAllInterruptionCauses() {
        // Step 1 also accepts prox/inside; ble/connected is NOT enough.
        var proxRound = makeRound()
        proxRound.ingest(
            items: [
                logItem(11, kind: "ble", result: "connected", deviceId: "phone-A"),
                logItem(12, kind: "prox", result: "inside", deviceId: "phone-A"),
            ],
            pageGap: false, pageBootId: "boot-1", currentBoardId: "B-1", currentBootId: "boot-1"
        )
        XCTAssertEqual(proxRound.step1Seq, 12)
        XCTAssertTrue(proxRound.step1Done)

        // Step 2 cannot be satisfied before step 1 even if lockSent is for target phone.
        var noStep1 = makeRound()
        noStep1.ingest(
            items: [
                logItem(11, kind: "cloud", result: "lockSent", deviceId: "phone-A"),
                logItem(12, kind: "cloud", result: "unlockSent", deviceId: "phone-A"),
            ],
            pageGap: false, pageBootId: "boot-1", currentBoardId: "B-1", currentBootId: "boot-1"
        )
        XCTAssertFalse(noStep1.step1Done)
        XCTAssertFalse(noStep1.step2Done)
        XCTAssertFalse(noStep1.step3Done)

        // Step 3 and board switch clears green checks.
        var switchBoard = proxRound
        switchBoard.ingest(
            items: [
                logItem(13, kind: "cloud", result: "lockSent", deviceId: "phone-A"),
                logItem(14, kind: "cloud", result: "unlockSent", deviceId: "phone-A"),
            ],
            pageGap: false, pageBootId: "boot-1", currentBoardId: "B-1", currentBootId: "boot-1"
        )
        XCTAssertTrue(switchBoard.step3Done)
        switchBoard.ingest(
            items: [], pageGap: false, pageBootId: "boot-1", currentBoardId: "B-OTHER", currentBootId: "boot-1"
        )
        XCTAssertFalse(switchBoard.step3Done)
        XCTAssertFalse(switchBoard.step1Done)

        // Gap flag from page -> interrupt.
        var gapRound = proxRound
        gapRound.ingest(
            items: [logItem(13, kind: "cloud", result: "lockSent", deviceId: "phone-A")],
            pageGap: true, pageBootId: "boot-1", currentBoardId: "B-1", currentBootId: "boot-1"
        )
        XCTAssertNotNil(gapRound.interruptedReason)
        XCTAssertFalse(gapRound.step1Done)

        // Missing coverage between lastSeenSeq and first fetched seq -> interrupt.
        var holeRound = proxRound // lastSeenSeq == 12
        holeRound.ingest(
            items: [logItem(16, kind: "cloud", result: "lockSent", deviceId: "phone-A")],
            pageGap: false, pageBootId: "boot-1", currentBoardId: "B-1", currentBootId: "boot-1"
        )
        XCTAssertNotNil(holeRound.interruptedReason)
        XCTAssertFalse(holeRound.step2Done)

        // Internal hole inside batch -> interrupt.
        var innerHole = makeRound()
        innerHole.ingest(
            items: [
                logItem(11, kind: "ble", result: "ready", deviceId: "phone-A"),
                logItem(13, kind: "cloud", result: "lockSent", deviceId: "phone-A"),
            ],
            pageGap: false, pageBootId: "boot-1", currentBoardId: "B-1", currentBootId: "boot-1"
        )
        XCTAssertNotNil(innerHole.interruptedReason)

        // Page bootId missing or mismatched while round locks a bootId -> interrupt.
        var pageBootNil = makeRound()
        pageBootNil.ingest(
            items: [logItem(11, kind: "ble", result: "ready", deviceId: "phone-A")],
            pageGap: false, pageBootId: nil, currentBoardId: "B-1", currentBootId: "boot-1"
        )
        XCTAssertNotNil(pageBootNil.interruptedReason)

        // Empty items do not advance cursor or falsely fail; explicit target interrupt API works.
        var explicitInterrupt = makeRound()
        explicitInterrupt.ingest(
            items: [], pageGap: false, pageBootId: "boot-1", currentBoardId: "B-1", currentBootId: "boot-1"
        )
        XCTAssertNil(explicitInterrupt.interruptedReason)
        XCTAssertEqual(explicitInterrupt.lastSeenSeq, 10)
        explicitInterrupt.interrupt("用户更换了目标手机")
        XCTAssertNotNil(explicitInterrupt.interruptedReason)
        XCTAssertTrue(BoardFieldVerification.evidenceNotice.contains("不等于车门"))
    }

    // MARK: D2 RSSI curve health state machine

    func testRssiCurveWaitingLiveSimulatedStalledTransitions() {
        let waiting = BoardRssiCurveEvaluator.evaluate(
            state: .waiting, lastSampleAtPhoneMs: nil, nowMs: 100_000, samples: []
        )
        XCTAssertFalse(waiting.isHealthy)
        XCTAssertFalse(waiting.isSimulated)

        // Even in .waiting with stale old samples, not healthy.
        let idle = BoardRssiCurveEvaluator.evaluate(
            state: .idle, lastSampleAtPhoneMs: 99_000, nowMs: 100_000,
            samples: [BoardRssiSample(atMs: 99_000, med: -60)]
        )
        XCTAssertFalse(idle.isHealthy)

        let live = BoardRssiCurveEvaluator.evaluate(
            state: .live, lastSampleAtPhoneMs: 100_000, nowMs: 102_000,
            samples: [BoardRssiSample(atMs: 100_000, med: -62, simulated: false)]
        )
        XCTAssertTrue(live.isHealthy)
        XCTAssertFalse(live.isSimulated)

        // Boundary at exactly 3.5s is still within stall threshold; 3.6s is stalled.
        let boundary = BoardRssiCurveEvaluator.evaluate(
            state: .live, lastSampleAtPhoneMs: 100_000, nowMs: 103_500,
            samples: [BoardRssiSample(atMs: 103_000, med: -62)]
        )
        XCTAssertTrue(boundary.isHealthy)
        let stalled = BoardRssiCurveEvaluator.evaluate(
            state: .live, lastSampleAtPhoneMs: 100_000, nowMs: 103_600,
            samples: [BoardRssiSample(atMs: 103_000, med: -62)]
        )
        XCTAssertFalse(stalled.isHealthy)
        XCTAssertNotEqual(stalled.label, live.label)

        // Simulated samples flag sim notice (never silently treated as real RF).
        let simLive = BoardRssiCurveEvaluator.evaluate(
            state: .live, lastSampleAtPhoneMs: 100_000, nowMs: 101_000,
            samples: [BoardRssiSample(atMs: 100_500, med: -40, simulated: true)]
        )
        XCTAssertTrue(simLive.isHealthy)
        XCTAssertTrue(simLive.isSimulated)

        let nilLast = BoardRssiCurveEvaluator.evaluate(
            state: .live, lastSampleAtPhoneMs: nil, nowMs: 100_000, samples: []
        )
        XCTAssertFalse(nilLast.isHealthy)
        let stopped = BoardRssiCurveEvaluator.evaluate(
            state: .stopped, lastSampleAtPhoneMs: 100_000, nowMs: 100_500, samples: []
        )
        XCTAssertFalse(stopped.isHealthy)
    }

    // MARK: D3 CEREG parser & read-only self-check

    func testCEREGStrictHomeRoamingAndMalformedTimeoutParsing() {
        XCTAssertEqual(BoardModemParser.parseCEREG("+CEREG: 1"), .home)
        XCTAssertEqual(BoardModemParser.parseCEREG("+CEREG: 0,1"), .home)
        XCTAssertEqual(BoardModemParser.parseCEREG("+CEREG: 5"), .roaming)
        XCTAssertEqual(BoardModemParser.parseCEREG("+CEREG: 0,5"), .roaming)
        XCTAssertEqual(BoardModemParser.parseCEREG("AT+CEREG? => OK\r\n+CEREG: 2,5,\"019A\",\"00AB\",7\r\nOK"), .roaming)
        XCTAssertEqual(BoardModemParser.parseCEREG("+CEREG: 2,3"), .notRegistered(3))
        XCTAssertEqual(BoardModemParser.parseCEREG("+CEREG: 0,0"), .notRegistered(0))
        XCTAssertEqual(BoardModemParser.parseCEREG("+CEREG: 2"), .notRegistered(2))
        XCTAssertEqual(BoardModemParser.parseCEREG("+CEREG: 4"), .unknown)
        XCTAssertEqual(BoardModemParser.parseCEREG("+CEREG: abc"), .unknown)
        XCTAssertEqual(BoardModemParser.parseCEREG("+CEREG: -1"), .unknown)
        XCTAssertEqual(BoardModemParser.parseCEREG("+CEREG: 99"), .unknown)
        XCTAssertEqual(BoardModemParser.parseCEREG("plain output without CEREG"), .unknown)
        XCTAssertEqual(BoardModemParser.parseCEREG("AT+CEREG? => TIMEOUT"), .atTimeout)
        XCTAssertEqual(BoardModemParser.parseCEREG("查询模组超时"), .atTimeout)

        // Last CEREG line wins (firmware may echo unsolicited CEREG before query result).
        XCTAssertEqual(BoardModemParser.parseCEREG("+CEREG: 1\r\n+CEREG: 0,5"), .roaming)
        XCTAssertEqual(BoardModemParser.parseCEREG("+CEREG: 5\r\n+CEREG: 1"), .home)

        XCTAssertTrue(BoardModemParser.isSIMReady("AT+CPIN? => +CPIN: READY\r\nOK"))
        XCTAssertTrue(BoardModemParser.isSIMReady("+CPIN:READY"))
        XCTAssertFalse(BoardModemParser.isSIMReady("+CPIN: SIM PIN"))
        XCTAssertTrue(BoardModemParser.hasModemModel("AT+CGMM => ml307c"))
        XCTAssertFalse(BoardModemParser.hasModemModel("AT+CGMM => unknown"))
    }

    func testSelfCheckSendsOnlyReadOnlyWhitelistCommandsAndHandlesTimeout() async throws {
        let link = SimulatedBoardLink()
        link.setProvisionedState(vin: "VIN12345678901234", account: "sso-user-1", provisioned: true, cloudRev: 3)
        link.setStatus("controlReady", true)
        await link.setModemResult("AT+CGMM => ML307C\r\n+CPIN: READY\r\n+CEREG: 0,5\r\nOK")
        link.setLogItems([BoardLogItem(seq: 1, atMs: 100, kind: "sys", result: "boot")])
        let service = BoardKeyService(link: link)

        let output = await service.runReadOnlySelfCheck(
            expectedVin: "VIN12345678901234", expectedAccountId: "sso-user-1",
            targetDeviceId: "phone-aaaa1111"
        )
        let commands = link.commandList()
        let allowed: Set<String> = ["status.get", "config.get", "devices.list", "log.list", "modem.status"]
        XCTAssertFalse(commands.isEmpty)
        XCTAssertTrue(commands.allSatisfy { allowed.contains($0) }, "自检只允许只读白名单命令，实际: \(commands)")
        XCTAssertFalse(commands.contains { $0.hasPrefix("cloud.") }, "自检严禁发送任何 cloud.*（含续期与写凭据）")
        XCTAssertFalse(commands.contains("prox.trace"))
        XCTAssertFalse(commands.contains("config.set"))
        XCTAssertFalse(commands.contains("flow.ackTrip"))

        XCTAssertEqual(output.report.items.count, 8)
        XCTAssertEqual(output.report.registrationCode, "roaming")
        XCTAssertEqual(output.report.simReady, true)
        let modemItem = output.report.items.first(where: { $0.code == "modem" })
        XCTAssertEqual(modemItem?.level, .warn, "漫游驻网 stat=5 应识别为漫游需注意而非报未注册")
        XCTAssertTrue(modemItem?.detail.contains("漫游驻网") == true)
        XCTAssertEqual(output.report.allPassed, false)
        XCTAssertEqual(output.report.items.filter { $0.level == .pass }.count >= 4, true)

        // stat=1 home + SIM ready + ML307 model -> modem item passes.
        let linkHome = SimulatedBoardLink()
        linkHome.setProvisionedState(vin: "VIN12345678901234", account: "sso-user-1", provisioned: true)
        await linkHome.setModemResult("ML307C +CPIN: READY +CEREG: 1")
        let homeOut = await BoardKeyService(link: linkHome).runReadOnlySelfCheck(expectedVin: "VIN12345678901234", expectedAccountId: "sso-user-1", targetDeviceId: "phone-aaaa1111")
        XCTAssertEqual(homeOut.report.registrationCode, "home")
        XCTAssertEqual(homeOut.report.items.first(where: { $0.code == "modem" })?.level, .pass)
        XCTAssertTrue(homeOut.report.allPassed)

        // CEREG missing + AT timeout text in modem.status -> fail with atTimeout, never report registered.
        let linkTimeout = SimulatedBoardLink()
        await linkTimeout.setModemResult("AT+CEREG? => timeout (模组查询超时)")
        let timeoutOut = await BoardKeyService(link: linkTimeout).runReadOnlySelfCheck()
        let timeoutItem = timeoutOut.report.items.first(where: { $0.code == "modem" })
        XCTAssertEqual(timeoutItem?.level, .fail)
        XCTAssertEqual(timeoutOut.report.registrationCode, "atTimeout")
        XCTAssertTrue(timeoutItem?.title != nil)
        XCTAssertTrue(timeoutOut.report.registrationCode != "home" && timeoutOut.report.registrationCode != "roaming")

        // modem.status RPC timeout error -> fail item mentions AT 超时 and registrationCode atTimeout.
        let linkRpcTimeout = SimulatedBoardLink()
        linkRpcTimeout.setCommandError("modem.status", code: "timeout", message: "timeout")
        let rpcOut = await BoardKeyService(link: linkRpcTimeout).runReadOnlySelfCheck()
        XCTAssertEqual(rpcOut.report.registrationCode, "atTimeout")
        XCTAssertEqual(rpcOut.report.items.first(where: { $0.code == "modem" })?.level, .fail)

        // Incomplete permission fields on focus device -> warn (not pass) and never claims allowed.
        let sparseDevices: [[String: Any]] = [
            ["id": "phone-aaaa1111", "label": "手机", "connected": true, "blocked": false],
        ]
        await linkHome.setDevicesListForTest(sparseDevices)
        let sparseOut = await BoardKeyService(link: linkHome).runReadOnlySelfCheck(targetDeviceId: "phone-aaaa1111")
        let deviceItem = sparseOut.report.items.first(where: { $0.code == "devices" })
        XCTAssertEqual(deviceItem?.level, .warn)
        XCTAssertFalse(deviceItem?.passed == true)

        // status storageState=degraded -> fail item.
        let linkStorage = SimulatedBoardLink()
        linkStorage.setStatus("storageState", "degraded")
        let storageOut = await BoardKeyService(link: linkStorage).runReadOnlySelfCheck()
        XCTAssertEqual(storageOut.report.items.first(where: { $0.code == "status" })?.level, .fail)
    }

    // MARK: D4 Fixed time anchor: never 1970, wrap/stale/reboot safe, non-drifting

    func testTimeAnchorNever1970AndNonDriftingAndWrapSafe() {
        let anchor = BoardTimeAnchor(bootId: "boot-1", boardUptimeMs: 100_000, phoneReceivedAtMs: 1_700_000_000_000)
        let now = Int64(1_700_000_010_000)

        let validText = BoardTimeTracker.timeText(atMs: 95_000, anchor: anchor, nowMs: now, pageBootId: "boot-1")
        XCTAssertFalse(validText.hasPrefix("T+"), "有可信同次开机锚点时显示时钟时间")
        XCTAssertFalse(validText.contains("1970"))

        // No anchor -> T+ relative, never 1970 clock date.
        let noAnchor = BoardTimeTracker.timeText(atMs: 95_000, anchor: nil, nowMs: now, pageBootId: "boot-1")
        XCTAssertEqual(noAnchor, "T+95.0s")

        // Stale anchor beyond 30 minutes -> T+ fallback, never wrong wall time.
        let staleNow = anchor.phoneReceivedAtMs + BoardTimeTracker.maxAnchorAgeMs + 10_000
        let stale = BoardTimeTracker.timeText(atMs: 95_000, anchor: anchor, nowMs: staleNow, pageBootId: "boot-1")
        XCTAssertTrue(stale.hasPrefix("T+"))

        // bootId mismatch or missing pageBootId when anchor has bootId -> T+.
        let wrongBoot = BoardTimeTracker.timeText(atMs: 95_000, anchor: anchor, nowMs: now, pageBootId: "boot-2")
        XCTAssertTrue(wrongBoot.hasPrefix("T+"))
        let nilPageBoot = BoardTimeTracker.timeText(atMs: 95_000, anchor: anchor, nowMs: now, pageBootId: nil)
        XCTAssertTrue(nilPageBoot.hasPrefix("T+"))

        // UInt32 millisecond wrap (~49.7 days) or negative/garbage timestamp must fall back to T+ (never 1970).
        let wrapped = BoardTimeTracker.timeText(atMs: Int64(UInt32.max), anchor: anchor, nowMs: now, pageBootId: "boot-1")
        XCTAssertTrue(wrapped.hasPrefix("T+"))
        XCTAssertFalse(wrapped.contains("1970"))
        let negative = BoardTimeTracker.timeText(atMs: -10, anchor: anchor, nowMs: now, pageBootId: "boot-1")
        XCTAssertFalse(negative.contains("1970"))
        XCTAssertFalse(negative.contains("01/01"))

        // Display line never includes detail or raw deviceId.
        let item = logItem(7, kind: "cloud", result: "unlockSent", deviceId: "RAW-DEVICE-ID", atMs: 95_000, detail: "SECRET_DETAIL")
        let line = item.displayLine(anchor: nil, nowMs: now, pageBootId: "boot-1")
        XCTAssertTrue(line.contains("T+95.0s"))
        XCTAssertFalse(line.contains("SECRET_DETAIL"))
        XCTAssertFalse(line.contains("RAW-DEVICE-ID"))
        XCTAssertFalse(line.contains("1970"))

        // Fixed tracker anchor never drifts on subsequent status refreshes of same bootId.
        var tracker = BoardTimeTracker()
        var s1 = BoardStatus(
            firmwareVersion: "1.0.0", uptimeMs: 100_000, hidMode: 1, slotDeviceId: nil,
            blockedCount: 0, cloudProvisioned: false, accessTokenDays: nil, securityTokenDays: nil,
            flow: nil, lastEvent: nil, lastCommand: nil, bootId: "boot-1"
        )
        tracker.record(status: s1, receivedAtMs: 1_700_000_000_000)
        s1.uptimeMs = 110_000
        tracker.record(status: s1, receivedAtMs: 1_700_000_010_000)
        XCTAssertEqual(tracker.anchor, anchor, "同一次开机重复刷新保持首个固定锚点不漂移")

        // Uptime jump backward far beyond scheduling jitter (timer reset without bootId change) -> re-anchor safely.
        s1.uptimeMs = 5_000
        tracker.record(status: s1, receivedAtMs: 1_700_000_020_000)
        XCTAssertEqual(tracker.anchor?.boardUptimeMs, 5_000)
        XCTAssertEqual(tracker.anchor?.phoneReceivedAtMs, 1_700_000_020_000)
        let summaryAfterReset = tracker.bootSummary(nowMs: 1_700_000_025_000)
        XCTAssertNotNil(summaryAfterReset)
        XCTAssertFalse(summaryAfterReset?.contains("1970") == true)

        // Negative uptime status never corrupts anchor.
        s1.uptimeMs = -1
        tracker.record(status: s1, receivedAtMs: 1_700_000_030_000)
        XCTAssertEqual(tracker.anchor?.boardUptimeMs, 5_000)
    }

    // MARK: D5 200-entry ring pagination, short pages, holes, boot switch, legacy 50

    func testRingPagination200AcrossFourPagesNoDuplicatesOrGaps() async throws {
        let link = SimulatedBoardLink()
        let allItems = (1 ... 200).map { i in
            logItem(UInt64(i), kind: "cloud", result: i % 2 == 0 ? "lockSent" : "unlockSent", deviceId: "dev-\(i % 3)")
        }
        link.setLogItems(allItems)
        let service = BoardKeyService(link: link)

        var pager = BoardLogPager()
        let firstPage = try await service.logPage(limit: 50)
        XCTAssertFalse(firstPage.isLegacy)
        XCTAssertTrue(firstPage.hasMore)
        XCTAssertEqual(firstPage.items.map(\.seq), (151 ... 200).map { UInt64($0) })
        pager.applyFirst(firstPage)
        XCTAssertEqual(pager.nextBeforeSeq, 151)
        XCTAssertEqual(pager.snapshotSeq, 200)

        var pageCount = 1
        while pager.hasMore {
            let before = try XCTUnwrap(pager.nextBeforeSeq)
            let page = try await service.logPage(
                beforeSeq: before, snapshotSeq: pager.snapshotSeq, bootId: pager.bootId, limit: 50
            )
            pager.applyOlder(page)
            pageCount += 1
            XCTAssertLessThanOrEqual(pageCount, 10, "分页必须有界终止")
        }

        XCTAssertEqual(pageCount, 4)
        XCTAssertEqual(pager.items.count, 200)
        XCTAssertEqual(pager.items.map(\.seq), (1 ... 200).map { UInt64($0) })
        XCTAssertEqual(Set(pager.items.map(\.seq)).count, 200, "四页合并后无重复序号")
        XCTAssertFalse(pager.gap)
        XCTAssertFalse(pager.isLegacy)
        XCTAssertTrue(pager.summaryText.contains("200 条"))

        // Verify beforeSeq was exclusive (page 2 starts at 150 and ends at 101, i.e. excludes 151).
        let lastBeforeParam = link.intParam("log.list", "beforeSeq")
        XCTAssertEqual(lastBeforeParam, 51)
    }

    func testPagerHandlesShortPagesHolesBootSwitchDuplicatesAndLegacyLabel() {
        // Short pages (< limit) with hasMore=true must keep paging.
        var pager = BoardLogPager()
        let page1Items = (61 ... 100).map { logItem(UInt64($0), kind: "mgmt", result: "ok") }
        pager.applyFirst(BoardLogPage(items: page1Items, nextSeq: 101, snapshotSeq: 100, bootId: "b1", hasMore: true))
        XCTAssertTrue(pager.hasMore, "少于 limit 但 hasMore=true 的短页不能误判为已到最早")

        let page2Items = (31 ... 60).map { logItem(UInt64($0), kind: "mgmt", result: "ok") }
        pager.applyOlder(BoardLogPage(items: page2Items, nextSeq: 101, oldestSeq: 1, snapshotSeq: 100, bootId: "b1", hasMore: true))
        XCTAssertEqual(pager.nextBeforeSeq, 31)
        XCTAssertTrue(pager.hasMore)

        // Overlapping duplicate items across pages are deduplicated cleanly without false hole.
        let page3Items = (1 ... 31).map { logItem(UInt64($0), kind: "mgmt", result: "ok") }
        pager.applyOlder(BoardLogPage(items: page3Items, nextSeq: 101, snapshotSeq: 100, bootId: "b1", hasMore: false))
        XCTAssertEqual(pager.items.count, 100)
        XCTAssertEqual(pager.items.map(\.seq), (1 ... 100).map { UInt64($0) })
        XCTAssertFalse(pager.gap)
        XCTAssertFalse(pager.hasMore)

        // Hole between loaded pages -> gap=true.
        var holePager = BoardLogPager()
        holePager.applyFirst(BoardLogPage(items: (101 ... 150).map { logItem(UInt64($0), kind: "sys", result: "ok") }, nextSeq: 151, bootId: "b1", hasMore: true))
        holePager.applyOlder(BoardLogPage(items: (1 ... 40).map { logItem(UInt64($0), kind: "sys", result: "ok") }, nextSeq: 151, bootId: "b1", hasMore: false))
        XCTAssertTrue(holePager.gap)
        XCTAssertNotEqual(holePager.summaryText, pager.summaryText)

        // Boot change mid-pagination stops mixing new boot entries.
        var bootPager = BoardLogPager()
        bootPager.applyFirst(BoardLogPage(items: (101 ... 150).map { logItem(UInt64($0), kind: "sys", result: "ok") }, nextSeq: 151, bootId: "b1", hasMore: true))
        bootPager.applyOlder(BoardLogPage(items: (1 ... 50).map { logItem(UInt64($0), kind: "sys", result: "boot") }, nextSeq: 51, bootId: "b2", hasMore: true))
        XCTAssertEqual(bootPager.items.count, 50, "重启后的分页数据不得混入上一轮 bootId 列表")
        XCTAssertTrue(bootPager.bootChangedNotice)
        XCTAssertTrue(bootPager.gap)
        XCTAssertFalse(bootPager.hasMore)

        // Board explicitly reports gap -> gap preserved.
        var flaggedPager = BoardLogPager()
        flaggedPager.applyFirst(BoardLogPage(items: (1 ... 5).map { logItem(UInt64($0), kind: "sys", result: "ok") }, nextSeq: 6, bootId: "b1", hasMore: true, gap: true))
        XCTAssertTrue(flaggedPager.gap)

        // BoardJSON.logs deduplicates within one page and flags parse anomaly as gap; missing seq sets anomaly too.
        let dupJSON = #"{"items":[{"seq":2,"kind":"sys","result":"ok"},{"seq":2,"kind":"sys","result":"ok"},{"seq":1,"kind":"sys","result":"ok"},{"bad":true}],"nextSeq":3}"#
        let parsed = BoardJSON.logs(try? JSONSerialization.jsonObject(with: Data(dupJSON.utf8)))
        XCTAssertEqual(parsed?.items.map(\.seq), [1, 2])
        XCTAssertEqual(parsed?.gap, true)

    }

    func testLegacyLogOnly50LabelThroughServiceAndPager() async throws {
        let link = SimulatedBoardLink()
        link.setLegacyLogsOnly(true)
        link.setLogItems((1 ... 120).map { logItem(UInt64($0), kind: "cloud", result: "accepted") })
        let service = BoardKeyService(link: link)
        let legacyPage = try await service.logs(sinceSeq: 0, limit: 50)
        XCTAssertTrue(legacyPage.isLegacy)
        XCTAssertEqual(legacyPage.items.count, 50)
        var pager = BoardLogPager()
        pager.applyLegacy(legacyPage)
        XCTAssertTrue(pager.isLegacy)
        XCTAssertFalse(pager.hasMore)
        XCTAssertTrue(pager.summaryText.contains("仅提供最近 50 条"))
        XCTAssertEqual(pager.items.map(\.seq), legacyPage.items.map(\.seq))

        // Applying another page after legacy mode never pretends full ring paging works.
        pager.applyOlder(BoardLogPage(items: [logItem(5, kind: "sys", result: "x")], nextSeq: 6, hasMore: true, isLegacy: true))
        XCTAssertFalse(pager.hasMore)
        XCTAssertTrue(pager.isLegacy)
    }

    // MARK: D6 Diagnostic export whitelist sentinel injection

    func testDiagnosticExportWhitelistNeverLeaksSentinelSecrets() throws {
        let sentinelA = "SENTINEL-RAW-DEVICE-AAAA"
        let sentinelB = "SENTINEL-RAW-DEVICE-BBBB"
        let secretVin = "SENTINELVIN99999999999"
        let secretToken = "SENTINEL-ACCESS-TOKEN-XYZ"
        let secretLabel = "SENTINEL-LABEL-张先生私人手机"
        let secretDetail = "SENTINEL-DETAIL-LOCK-PIN-1234"
        let secretHint = "SENTINEL-HINT-尾号"
        let secretInterrupt = "SENTINEL-INTERRUPT-自由文本含手机号13800000000"

        let status = BoardStatus(
            firmwareVersion: secretVin, uptimeMs: 65_000, hidMode: 1, slotDeviceId: sentinelA,
            blockedCount: 0, cloudProvisioned: true, accessTokenDays: 4, securityTokenDays: 20,
            flow: BoardFlowStatus(todayBytes: 100, windowBytes: 200, softBytes: 1000, hardBytes: 2000, tripped: false, sinceAckBytes: 150, softExceeded: false),
            lastEvent: secretDetail, lastCommand: secretToken,
            caps: 2, boardId: "SENTINEL-BOARD-ID-RAW", bootId: "SENTINEL-BOOT-ID-RAW", maintenance: .normal, storageState: .ok,
            configRev: 2, effectiveRev: 2, cloudRev: 3,
            lastCommit: BoardLastCommit(batchId: "SENTINEL-BATCH-ID-RAW", result: .committed, rev: 3),
            vehicleHint: secretHint, targetMatch: .match, controlReady: true,
            runningProject: "gwmkey_c3", runningBuildId: String(repeating: "b", count: 64),
            otaState: .VALID,
            lastOta: BoardLastOta(attemptId: "SENTINEL-OTA-ATTEMPT-RAW", targetBuildId: String(repeating: "b", count: 64), result: .confirmed)
        )

        let devices = [
            BoardBoundDevice(id: sentinelA, label: secretLabel, lastSeenMs: 123, connected: true, permissionsKnown: true),
            BoardBoundDevice(id: sentinelB, label: "SENTINEL-LABEL-B", lastSeenMs: 456, connected: false, permissionsKnown: false),
        ]

        var round = BoardFieldVerification(boardId: "SENTINEL-BOARD-ID-RAW", bootId: "SENTINEL-BOOT-ID-RAW", targetDeviceId: sentinelA, startSeqExclusive: 1, startedAtPhoneMs: 100)
        round.ingest(
            items: [
                logItem(2, kind: "ble", result: "ready", deviceId: sentinelA),
                logItem(3, kind: "cloud", result: "lockSent", deviceId: sentinelA),
            ],
            pageGap: false, pageBootId: "SENTINEL-BOOT-ID-RAW", currentBoardId: "SENTINEL-BOARD-ID-RAW", currentBootId: "SENTINEL-BOOT-ID-RAW"
        )
        round.interrupt(secretInterrupt)

        let check = BoardSelfCheckReport(
            items: [
                BoardSelfCheckItem(id: 0, code: "btAuth", title: secretLabel, level: .pass, detail: secretDetail),
                BoardSelfCheckItem(id: 6, code: "modem", title: "4G", level: .fail, detail: secretToken),
            ],
            registrationCode: "atTimeout", simReady: false
        )

        let logs = [
            logItem(2, kind: "ble", result: "ready", deviceId: sentinelA, atMs: 2_000, detail: secretDetail),
            logItem(3, kind: "cloud", result: "lockSent", deviceId: sentinelA, atMs: 3_000, detail: secretToken),
            logItem(4, kind: "SENTINEL_KIND_SECRET", result: "SENTINEL_RESULT_SECRET", deviceId: sentinelB, atMs: 4_000),
            logItem(5, kind: "cloud", result: "unlockSent", deviceId: nil, atMs: 5_000),
        ]

        let input = BoardDiagnosticExportInput(
            appVersion: secretVin, status: status, devices: devices,
            fieldVerify: round, samples: [BoardRssiSample(atMs: 1_000, med: -61)],
            curveHealthy: true, selfCheck: check, logs: logs
        )
        let json = BoardDiagnosticExport.makeJSON(input: input)

        // Every sentinel string must be absent from the serialized export.
        let forbidden = [
            sentinelA, sentinelB, secretVin, secretToken, secretLabel, secretDetail, secretHint,
            secretInterrupt, "SENTINEL", "RAW", "PRIVATE", "13800000000",
            "vehicleHint", "lastCommit", "lastOta", "boardId", "bootId", "slotDeviceId",
        ]
        for needle in forbidden {
            XCTAssertFalse(json.contains(needle), "诊断导出泄漏了禁止字段/哨兵: \(needle)")
        }

        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        // Keys whitelist check at top level and nested levels.
        let allowedTopKeys: Set<String> = ["schemaVersion", "appVersion", "status", "flowEstimate", "devices", "round", "samples", "selfCheck", "logs"]
        XCTAssertTrue(Set(object.keys).isSubset(of: allowedTopKeys))
        XCTAssertEqual(object["appVersion"] as? String, "unknown")

        let statusObj = try XCTUnwrap(object["status"] as? [String: Any])
        XCTAssertEqual(statusObj["firmwareVersion"] as? String, "unknown")
        XCTAssertEqual(statusObj["targetMatch"] as? String, "match")

        let devicesObj = try XCTUnwrap(object["devices"] as? [String: Any])
        let deviceRows = try XCTUnwrap(devicesObj["items"] as? [[String: Any]])
        XCTAssertEqual(deviceRows.count, 2)
        let alias1 = try XCTUnwrap(deviceRows.first?["alias"] as? String)
        let alias2 = try XCTUnwrap(deviceRows.last?["alias"] as? String)
        XCTAssertNotEqual(alias1, alias2)
        XCTAssertTrue(alias1.hasPrefix("P"))
        XCTAssertNil(deviceRows[1]["enabled"], "权限未知的设备不导出假定的 enabled/allow 开关")

        // Logs reference deviceAlias only; unknown kind/result mapped to "other"; detail omitted.
        let logRows = try XCTUnwrap(object["logs"] as? [[String: Any]])
        XCTAssertEqual(logRows.count, 4)
        XCTAssertEqual(logRows[0]["deviceAlias"] as? String, alias1)
        XCTAssertEqual(logRows[2]["kind"] as? String, "other")
        XCTAssertEqual(logRows[2]["result"] as? String, "other")
        XCTAssertEqual(logRows[2]["deviceAlias"] as? String, alias2)
        XCTAssertNil(logRows[3]["deviceAlias"])
        for row in logRows {
            XCTAssertNil(row["detail"])
            XCTAssertNil(row["deviceId"])
            let allowedKeys: Set<String> = ["seq", "tPlusSeconds", "kind", "result", "bytes", "deviceAlias"]
            XCTAssertTrue(Set(row.keys).isSubset(of: allowedKeys))
        }

        // Round exports step booleans (cleared by interruption!) and alias, never raw targetDeviceId.
        let roundObj = try XCTUnwrap(object["round"] as? [String: Any])
        XCTAssertEqual(roundObj["targetAlias"] as? String, alias1)
        XCTAssertEqual(roundObj["step1"] as? Bool, false, "中断后导出的 step 绿勾与 computed stepDone 一致为 false")
        XCTAssertEqual(roundObj["interrupted"] as? Bool, true)
        XCTAssertEqual(roundObj["cloudAcceptedOnly"] as? Bool, true)

        // Self-check rows contain only code + level (title and detail never exported).
        let selfCheckObj = try XCTUnwrap(object["selfCheck"] as? [String: Any])
        let checkRows = try XCTUnwrap(selfCheckObj["items"] as? [[String: Any]])
        for row in checkRows {
            XCTAssertEqual(Set(row.keys), ["code", "level"])
        }
    }

    // MARK: D7 Calibration math, flow sinceAck JSON & label byte limits

    func testCalibrationMathAndLabelByteBoundariesAndFlowSinceAck() {
        XCTAssertNil(BoardCalibrationMath.median([]))
        XCTAssertEqual(BoardCalibrationMath.median([3, 1, 2]), 2)
        XCTAssertEqual(BoardCalibrationMath.median([4, 1, 2, 3]), 2)

        let normal = BoardCalibrationMath.suggestion(m1: -55, m3: -67, m5: -79)
        XCTAssertEqual(normal.enter, -61)
        XCTAssertEqual(normal.exit, -73)
        XCTAssertNil(BoardCalibrationMath.anomalyWarning(m1: -55, m3: -67, m5: -79))

        let narrow = BoardCalibrationMath.suggestion(m1: -60, m3: -62, m5: -64)
        XCTAssertGreaterThanOrEqual(narrow.enter - narrow.exit, 6, "建议阈值必须保持至少 6dB 滞回")

        XCTAssertNotNil(BoardCalibrationMath.anomalyWarning(m1: -80, m3: -65, m5: -60), "5m 信号强于 1m 为反常次序")
        XCTAssertNotNil(BoardCalibrationMath.anomalyWarning(m1: -50, m3: -45, m5: -60), "3m 明显强于 1m 为反常次序")
        XCTAssertNil(BoardCalibrationMath.anomalyWarning(m1: nil, m3: -67, m5: -79))

        XCTAssertTrue(BoardCalibrationMath.pocketNotice(pocket: -50, m1: -60)?.contains("可选验证异常") == true)
        XCTAssertTrue(BoardCalibrationMath.pocketNotice(pocket: -72, m1: -60)?.contains("口袋/遮挡可选验证已完成") == true)
        XCTAssertNil(BoardCalibrationMath.pocketNotice(pocket: nil, m1: -60))

        // 31-byte UTF-8 boundary (Chinese = 3B, emoji = 4B, ASCII = 1B).
        let tenChinese = String(repeating: "车", count: 10) // 30 bytes
        let elevenChinese = String(repeating: "车", count: 11) // 33 bytes
        XCTAssertEqual(tenChinese.utf8.count, 30)
        XCTAssertNil(BoardDeviceLabel.validationError(for: tenChinese))
        XCTAssertNotNil(BoardDeviceLabel.validationError(for: elevenChinese))
        XCTAssertTrue(BoardDeviceLabel.validationError(for: elevenChinese)?.contains("33") == true)

        let ascii31 = String(repeating: "a", count: 31)
        let ascii32 = String(repeating: "a", count: 32)
        XCTAssertNil(BoardDeviceLabel.validationError(for: ascii31))
        XCTAssertNotNil(BoardDeviceLabel.validationError(for: ascii32))

        let emoji7 = String(repeating: "😀", count: 7) // 28 bytes
        let emoji8 = String(repeating: "😀", count: 8) // 32 bytes
        XCTAssertNil(BoardDeviceLabel.validationError(for: emoji7))
        XCTAssertNotNil(BoardDeviceLabel.validationError(for: emoji8))
        XCTAssertNotNil(BoardDeviceLabel.validationError(for: "   "))
        XCTAssertTrue(BoardDeviceLabel.validationError(for: "   ")?.contains("不能为空") == true)

        // repairedLabel never splits a Character and always yields <= 31 bytes when trimmed non-empty.
        let repaired = BoardDeviceLabel.repairedLabel(elevenChinese + "😀😀", fallbackID: "fallback123")
        XCTAssertLessThanOrEqual(repaired.utf8.count, 31)
        XCTAssertNil(BoardDeviceLabel.validationError(for: repaired))
        XCTAssertTrue(elevenChinese.hasPrefix(repaired) || repaired.hasPrefix(tenChinese))

        // Permissions unknown summary never states allowed.
        let unknownPerm = BoardBoundDevice(id: "x", label: "手机", permissionsKnown: false)
        XCTAssertTrue(unknownPerm.permissionSummary.contains("权限未知"))
        XCTAssertFalse(unknownPerm.permissionSummary.contains("已允许"))

        // Flow JSON parsing: softExceeded explicit or derived from window>=soft; sinceAck parsed.
        let flowJSON = #"{"fwVersion":"1.0","flow":{"today":1,"windowTotal":70000000,"soft":62914560,"hard":83886080,"tripped":false,"sinceAck":12345}}"#
        let status = BoardJSON.status(try? JSONSerialization.jsonObject(with: Data(flowJSON.utf8)))
        XCTAssertEqual(status?.flow?.sinceAckBytes, 12_345)
        XCTAssertEqual(status?.flow?.softExceeded, true, "缺 softExceeded 字段时按 window>=soft 推导提示")
        XCTAssertEqual(status?.flow?.cycleBytes, 12_345)
    }
}
private extension SimulatedBoardLink {
    func setDevicesListForTest(_ list: [[String: Any]]) async {
        lock.withLock { devicesList = list }
    }
}
