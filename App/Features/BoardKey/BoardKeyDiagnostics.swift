import Foundation
import GWMCore
import GWMKit

// MARK: - Diagnostics: self-check, field three-step, ring log paging, RSSI curve (D1–D5)

extension BoardKeyController {
    // MARK: Self-check (read-only; preserves draft)

    func runSelfCheck() async {
        guard !isUiBusy else { return }
        guard connected else {
            selfCheckReport = BoardSelfCheckReport(items: [
                BoardSelfCheckItem(
                    id: 0, code: "btAuth", title: "蓝牙连接", level: .fail,
                    detail: "请先连接车载板。自检不会续期或发出车控指令。"
                ),
            ])
            return
        }
        await perform(.selfCheck) { service in
            let target = sessionContext.target
            let output = await service.runReadOnlySelfCheck(
                expectedVin: target?.vin,
                expectedAccountId: target?.accountId,
                targetDeviceId: status?.slotDeviceId
            )
            selfCheckReport = output.report
            if let s = output.status { applyStatusSnapshot(s) }
            if let c = output.config {
                savedConfig = c
                if !draftDirty { applySavedConfigToDraft(c) }
            }
            if let list = output.devices {
                devices = list
                reconcileCalibrationTargetAfterListChange()
            }
        }
    }

    // MARK: Field three-step verification (same board/boot/phone, ordered from status.logSeq)

    func resolvedFieldTargetDeviceId() -> String? {
        if let explicit = fieldTargetDeviceId, !explicit.isEmpty,
           devices.contains(where: { $0.id == explicit }) {
            return explicit
        }
        if let slot = status?.slotDeviceId, devices.contains(where: { $0.id == slot }) {
            return slot
        }
        return nil
    }

    func setFieldTargetDevice(_ id: String?) {
        fieldTargetDeviceId = (id?.isEmpty == false) ? id : nil
        if fieldVerify != nil, fieldVerify?.targetDeviceId != fieldTargetDeviceId {
            fieldVerify?.interrupt("验证手机已更换，请重新开始。")
        }
    }

    func startFieldVerification() async {
        guard !isUiBusy, let service else { return }
        guard connected else {
            fieldVerifyNotice = "请先连接板子再开始现场验证。"
            return
        }
        guard status?.isModernBoard == true else {
            fieldVerifyNotice = "旧固件无法区分验证轮次，仅可查看最近 50 条记录。"
            return
        }
        guard let targetID = resolvedFieldTargetDeviceId() else {
            fieldVerifyNotice = "请先选择要验证的手机。"
            return
        }
        activeOperation = .fieldVerify
        defer {
            if activeOperation == .fieldVerify { activeOperation = nil }
        }
        do {
            // Status snapshot is authoritative round anchor: logSeq and bootId.
            let s = try await service.status()
            applyStatusSnapshot(s)
            guard let bootID = s.bootId, !bootID.isEmpty else {
                fieldVerifyNotice = "无法确认设备是否重启，请重新连接后再试。"
                return
            }
            let page = try await service.logPage(bootId: bootID, limit: 50)
            if let pageBoot = page.bootId, pageBoot != bootID {
                fieldVerifyNotice = "设备已重启，请重新开始验证。"
                return
            }
            // logSeq is the last assigned board sequence at status.get time: only seq > logSeq belongs to this round.
            // Never clamp upward to page max (which could skip events that arrived between status.get and log.list).
            let exclusiveStart = s.logSeq ?? (page.items.map(\.seq).max() ?? 0)
            fieldVerify = BoardFieldVerification(
                boardId: s.boardId, bootId: bootID, targetDeviceId: targetID,
                startSeqExclusive: exclusiveStart, startedAtPhoneMs: clock()
            )
            fieldVerifyNotice = "请按以上顺序走动。若蓝牙断开，重新连接后点“刷新验证进度”。"
        } catch {
            fieldVerifyNotice = "开始现场验证失败：\(message(error))"
        }
    }

    func refreshFieldVerification() async {
        guard !isUiBusy, connected, let service, var round = fieldVerify else { return }
        activeOperation = .fieldVerify
        defer {
            if activeOperation == .fieldVerify { activeOperation = nil }
        }
        do {
            let s = try await service.status()
            applyStatusSnapshot(s)

            var collected: [BoardLogItem] = []
            var anyGap = false
            var bootMismatch = false
            var firstPageBoot: String?
            var before: UInt64?
            var snapshot: UInt64?
            var completedContiguously = false
            var cappedWithMore = false

            for pageIndex in 0..<4 {
                let page = try await service.logPage(
                    beforeSeq: before, snapshotSeq: snapshot,
                    bootId: round.bootId, limit: 50
                )
                if pageIndex == 0 {
                    firstPageBoot = page.bootId
                    snapshot = page.snapshotSeq
                } else if page.bootId != firstPageBoot {
                    bootMismatch = true
                    break
                }
                collected.append(contentsOf: page.items)
                anyGap = anyGap || page.gap

                let minCollected = collected.map(\.seq).min() ?? UInt64.max
                if minCollected <= round.lastSeenSeq + 1 {
                    completedContiguously = true
                    break
                }
                if page.items.isEmpty || !page.hasMore {
                    // Reached ring start: ingest() detects any overwritten seqs above lastSeenSeq+1.
                    completedContiguously = true
                    break
                }
                guard let pageMin = page.items.map(\.seq).min() else { break }
                if let prevBefore = before, pageMin >= prevBefore {
                    // Non-advancing cursor from board: stop safely instead of looping.
                    anyGap = true
                    break
                }
                before = pageMin
                if pageIndex == 3 { cappedWithMore = true }
            }

            let passGap = anyGap || !completedContiguously || cappedWithMore
            round.ingest(
                items: collected, pageGap: passGap, pageBootId: firstPageBoot,
                currentBoardId: s.boardId, currentBootId: s.bootId
            )
            fieldVerify = round
            fieldVerifyNotice = round.progressText
        } catch {
            fieldVerifyNotice = "读取本轮记录失败：\(message(error))。请在连接恢复后刷新验证进度。"
        }
    }

    func cancelFieldVerification() {
        fieldVerify = nil
        fieldVerifyNotice = "已结束本轮现场验证。"
    }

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
        guard !isUiBusy, connected, let service else { return }
        activeOperation = .curve
        defer {
            if activeOperation == .curve { activeOperation = nil }
        }
        rssiSamples = []
        lastRssiSampleAtPhoneMs = nil
        curveNotice = nil
        do {
            try await service.subscribeEvents(true)
            try await service.setProxTrace(perMs: 1000)
            rssiCurveState = .waiting
            curveNotice = "已开启采集，等待设备发送信号。"
        } catch {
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
        do {
            try await service.setProxTrace(perMs: 0)
            curveNotice = "已停止采集。"
        } catch {
            curveNotice = "未能确认停止采集：\(message(error))。断开连接后设备会自动停止。"
        }
    }
}
