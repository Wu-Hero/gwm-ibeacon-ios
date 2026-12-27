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

        let status = BoardStatus(
            firmwareVersion: secretVin, uptimeMs: 65_000, hidMode: 1, slotDeviceId: sentinelA,
            blockedCount: 0, cloudProvisioned: true, accessTokenDays: 4, securityTokenDays: 20,
            flow: BoardFlowStatus(todayBytes: 100, windowBytes: 200, softBytes: 1000, hardBytes: 2000, tripped: false, sinceAckBytes: 150, softExceeded: false),
            lastEvent: secretDetail, lastCommand: secretToken,
            caps: 3, boardId: "SENTINEL-BOARD-ID-RAW", bootId: "SENTINEL-BOOT-ID-RAW", maintenance: .normal, storageState: .ok,
            configRev: 2, effectiveRev: 2, cloudRev: 3,
            lastCommit: BoardLastCommit(batchId: "SENTINEL-BATCH-ID-RAW", result: .committed, rev: 3),
            vehicleHint: secretHint, targetMatch: .match, controlReady: true,
            runningProject: "gwmkey_c3", runningBuildId: String(repeating: "b", count: 64),
            otaState: .VALID,
            lastOta: BoardLastOta(attemptId: "SENTINEL-OTA-ATTEMPT-RAW", targetBuildId: String(repeating: "b", count: 64), result: .confirmed),
            savedConfig: BoardConfig(unlockDistance: .near, lockDistance: .far), effectiveConfig: BoardConfig(),
            currentDevice: BoardBoundDevice(id: sentinelA, label: secretLabel, connected: true, deviceRev: 4, permissionsKnown: true),
            networkMode: .resident, pdpOnline: true, lastAction: .lockSent
        )

        let devices = [
            BoardBoundDevice(id: sentinelA, label: secretLabel, lastSeenMs: 123, connected: true, autoEnabled: true, deviceRev: 4, permissionsKnown: true),
            BoardBoundDevice(id: sentinelB, label: "SENTINEL-LABEL-B", lastSeenMs: 456, connected: false, permissionsKnown: false),
        ]

        let logs = [
            logItem(2, kind: "ble", result: "ready", deviceId: sentinelA, atMs: 2_000, detail: secretDetail),
            logItem(3, kind: "cloud", result: "lockSent", deviceId: sentinelA, atMs: 3_000, detail: secretToken),
            logItem(4, kind: "SENTINEL_KIND_SECRET", result: "SENTINEL_RESULT_SECRET", deviceId: sentinelB, atMs: 4_000),
            logItem(5, kind: "cloud", result: "unlockSent", deviceId: nil, atMs: 5_000),
        ]

        let input = BoardDiagnosticExportInput(
            appVersion: secretVin, status: status, devices: devices,
            samples: [BoardRssiSample(atMs: 1_000, med: -61)], curveHealthy: true, logs: logs
        )
        let json = BoardDiagnosticExport.makeJSON(input: input)

        // Every sentinel string must be absent from the serialized export.
        let forbidden = [
            sentinelA, sentinelB, secretVin, secretToken, secretLabel, secretDetail, secretHint,
            "SENTINEL", "RAW", "PRIVATE", "13800000000",
            "vehicleHint", "lastCommit", "lastOta", "boardId", "bootId", "slotDeviceId",
        ]
        for needle in forbidden {
            XCTAssertFalse(json.contains(needle), "诊断导出泄漏了禁止字段/哨兵: \(needle)")
        }

        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        // Keys whitelist check at top level and nested levels.
        let allowedTopKeys: Set<String> = ["schemaVersion", "appVersion", "exportInfo", "status", "flowEstimate", "devices", "samples", "logs"]
        XCTAssertTrue(Set(object.keys).isSubset(of: allowedTopKeys))
        let exportInfo = try XCTUnwrap(object["exportInfo"] as? [String: Any])
        XCTAssertEqual(exportInfo["completeCoverage"] as? Bool, false)
        XCTAssertEqual(exportInfo["hasMore"] as? Bool, true)
        XCTAssertEqual(exportInfo["gap"] as? Bool, false)
        XCTAssertEqual(object["appVersion"] as? String, "unknown")

        let statusObj = try XCTUnwrap(object["status"] as? [String: Any])
        XCTAssertEqual(statusObj["firmwareVersion"] as? String, "unknown")
        XCTAssertEqual(statusObj["targetMatch"] as? String, "match")
        XCTAssertEqual(statusObj["unlockDistance"] as? String, "near")
        XCTAssertEqual(statusObj["lockDistance"] as? String, "far")
        XCTAssertEqual(statusObj["effectiveUnlockDistance"] as? String, "standard")
        XCTAssertEqual(statusObj["effectiveLockDistance"] as? String, "standard")
        XCTAssertNil(statusObj["currentDevice"])
        XCTAssertEqual(BoardJSON.int(BoardJSON.dict(object["samples"])?["medianRssi"]), -61)

        let devicesObj = try XCTUnwrap(object["devices"] as? [String: Any])
        let deviceRows = try XCTUnwrap(devicesObj["items"] as? [[String: Any]])
        XCTAssertEqual(deviceRows.count, 2)
        let alias1 = try XCTUnwrap(deviceRows.first?["alias"] as? String)
        let alias2 = try XCTUnwrap(deviceRows.last?["alias"] as? String)
        XCTAssertNotEqual(alias1, alias2)
        XCTAssertTrue(alias1.hasPrefix("P"))
        XCTAssertEqual(Set(deviceRows[0].keys), ["alias", "connected", "enabled", "autoEnabled"])
        XCTAssertEqual(BoardJSON.strictBool(deviceRows[0]["autoEnabled"]), true)
        XCTAssertNil(deviceRows[1]["enabled"])
        XCTAssertNil(deviceRows[1]["autoEnabled"], "权限未知的设备不导出假定的开关")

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
        XCTAssertEqual(statusObj["lastAction"] as? String, "lockSent")
        XCTAssertEqual(statusObj["networkMode"] as? String, "resident")
        XCTAssertEqual(statusObj["pdpOnline"] as? Bool, true)
    }

    func testOnlyStructuredAnonymousTimingIsExported() throws {
        let items = [
            logItem(1, kind: "prox", result: "departure", detail: "disconnect +5010"),
            logItem(2, kind: "net", result: "wait", detail: "7 L +15 spacing"),
            logItem(3, kind: "net", result: "submitted", detail: "7 L +314 uart"),
            logItem(4, kind: "net", result: "finished", detail: "7 L +517 SENTINEL"),
            logItem(5, kind: "net", result: "intent", detail: "13800000000 U +0 ready"),
        ]
        let input = BoardDiagnosticExportInput(appVersion: "1.0", status: nil, devices: [], samples: [],
                                               curveHealthy: false, logs: items)
        let rows = try XCTUnwrap(BoardDiagnosticExport.makeJSONObject(input: input)["logs"] as? [[String: Any]])
        XCTAssertEqual(rows[0]["evidenceMs"] as? Int, 5010)
        XCTAssertEqual(rows[1]["reason"] as? String, "spacing")
        XCTAssertEqual(rows[2]["elapsedMs"] as? Int, 314)
        XCTAssertEqual(rows[2]["round"] as? Int, 7)
        XCTAssertNil(rows[3]["reason"])
        XCTAssertNil(rows[4]["round"])
        XCTAssertFalse(BoardDiagnosticExport.makeJSON(input: input).contains("SENTINEL"))
    }

    func testBoardWaitAndReceiptReasonsStayStructured() throws {
        let waits = ["signal", "linkLost", "nearLost", "sampleAge", "gapPending"]
        let failures = ["noStatus", "readReply", "renewUnknown", "noCode", "httpStatus", "authExpired"]
        let reasons = waits + failures
        let logs = reasons.enumerated().map { index, reason in
            logItem(UInt64(index + 1), kind: "net", result: waits.contains(reason) ? "wait" : "finished",
                    detail: "2 U +300 \(reason)")
        }
        let input = BoardDiagnosticExportInput(appVersion: "1.0", status: nil, devices: [], samples: [],
                                               curveHealthy: false, logs: logs)
        let rows = try XCTUnwrap(BoardDiagnosticExport.makeJSONObject(input: input)["logs"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["reason"] as? String }, reasons)
        for row in rows {
            XCTAssertEqual(row["direction"] as? String, "unlock")
            XCTAssertEqual(row["elapsedMs"] as? Int, 300)
            XCTAssertNil(row["detail"])
        }
    }

    func testConnectionAndRenewalLogsOnlyExportExactFailureReasons() throws {
        let results = ["authInitFail", "authTimeout", "bondDeleteFail", "clockCheck", "clockJump", "clockSynced",
                       "clockWait", "authReady", "accessFail", "securityFail", "accessFail"]
        let reasons = ["renewUnknown", "notSent", "rejected"]
        var logs = results.enumerated().map { index, result in
            logItem(UInt64(index), kind: index < 3 ? "ble" : "net", result: result,
                    detail: index < 8 ? "SENTINEL" : reasons[index - 8])
        }
        logs += [logItem(11, kind: "net", result: "accessFail", detail: "notSent "),
                 logItem(12, kind: "net", result: "securityFail", detail: "rejected SENTINEL"),
                 logItem(13, kind: "net", result: "accessFail", detail: "2 U +1 rejected"),
                 logItem(14, kind: "ble", result: "securityFail", detail: "renewUnknown")]
        let input = BoardDiagnosticExportInput(appVersion: "1.0", status: nil, devices: [], samples: [],
                                               curveHealthy: false, logs: logs)
        let rows = try XCTUnwrap(BoardDiagnosticExport.makeJSONObject(input: input)["logs"] as? [[String: Any]])
        XCTAssertEqual(rows.prefix(results.count).compactMap { $0["result"] as? String }, results)
        XCTAssertEqual(rows.compactMap { $0["reason"] as? String }, reasons)
        XCTAssertTrue(rows.allSatisfy { $0["detail"] == nil && $0["round"] == nil })
        XCTAssertFalse(BoardDiagnosticExport.makeJSON(input: input).contains("SENTINEL"))
    }

    // MARK: D7 Flow sinceAck JSON & label byte limits

    func testLabelByteBoundariesAndFlowSinceAck() {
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
