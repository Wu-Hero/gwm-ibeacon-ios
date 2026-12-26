import Foundation
import GWMCore
import GWMKit

extension BoardKeyController {
    // MARK: Ring log paging (D5)

    func loadLogs() async {
        await perform(.logs) { service in await readLogs(using: service) }
    }

    func loadOlderLogs() async {
        guard !logPager.isLegacy, logPager.hasMore, let before = logPager.nextBeforeSeq else { return }
        await perform(.logs) { service in await readLogs(using: service, before: before) }
    }

    /// A failed page must not erase existing records or fail the rest of a connection refresh.
    func readLogs(using service: BoardKeyService, before: UInt64? = nil) async {
        let epoch = connectionEpoch
        do {
            let page: BoardLogPage
            if let before {
                page = try await service.logPage(beforeSeq: before, snapshotSeq: logPager.snapshotSeq,
                                                 bootId: logPager.bootId, limit: 50)
            } else if status?.isModernBoard == true {
                page = try await service.logPage(limit: 50)
            } else {
                page = try await service.logs(sinceSeq: 0, limit: 50)
            }
            guard epoch == connectionEpoch else { return }
            if let before {
                if !page.items.isEmpty, page.items.allSatisfy({ $0.seq >= before }) {
                    logPager.hasMore = false
                    logPager.gap = true
                    logPager.lastError = "无法读取更早的记录，请刷新后重试。"
                    return
                }
                logPager.applyOlder(page)
            } else if page.isLegacy {
                logPager.applyLegacy(page)
            } else {
                logPager.applyFirst(page)
            }
        } catch {
            if epoch == connectionEpoch { logPager.lastError = message(error) }
        }
    }

    // MARK: RSSI curve (D2: subscribe + prox.trace 1000, healthy after first sample, stop on leave)

    func startRssiCurve() async {
        guard !isUiBusy, connected, hasPolicyProtocol, let service,
              rssiCurveState == .idle || rssiCurveState == .stopped else { return }
        let epoch = connectionEpoch
        activeOperation = .curve
        defer { if epoch == connectionEpoch, activeOperation == .curve { activeOperation = nil } }
        // Publish the pending state first so leaving the page can cancel startup, too.
        rssiCurveState = .waiting
        rssiSamples = []
        lastRssiSampleAtPhoneMs = nil
        curveNotice = nil
        do {
            try await BoardKeyController.subscribeEventsWithRetry(service)
            guard epoch == connectionEpoch, rssiCurveState == .waiting else { return }
            try await service.setProxTrace(perMs: 1000)
            guard epoch == connectionEpoch, rssiCurveState == .waiting else { return }
            curveNotice = "已开启采集，等待设备发送信号。"
        } catch {
            guard epoch == connectionEpoch, rssiCurveState == .waiting else { return }
            rssiCurveState = .idle
            curveNotice = "开启采集失败：\(message(error))"
        }
    }

    func stopRssiCurve() async {
        guard rssiCurveState == .live || rssiCurveState == .waiting else {
            if rssiCurveState != .stopped { rssiCurveState = .idle }
            return
        }
        rssiCurveState = .stopped
        lastRssiSampleAtPhoneMs = nil
        guard connected, let service else {
            curveNotice = "连接已断开，曲线停止。"
            return
        }
        let epoch = connectionEpoch
        do {
            try await service.setProxTrace(perMs: 0)
            guard epoch == connectionEpoch, rssiCurveState == .stopped else { return }
            curveNotice = "已停止采集。"
        } catch {
            guard epoch == connectionEpoch, rssiCurveState == .stopped else { return }
            curveNotice = "未能确认停止采集：\(message(error))。断开连接后设备会自动停止。"
        }
    }
}
