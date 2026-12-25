import Foundation
import GWMCore
import GWMKit

// MARK: - Per-phone calibration coordination (11: explicit target, frozen step/target/link epoch, real remainingMs)

extension BoardKeyController {
    func resetCalibrationMeasurements() {
        calStepIndex = 0
        calStepMedians = [nil, nil, nil, nil]
        calLiveRssi = nil
        calSuggestedEnter = nil
        calSuggestedExit = nil
        calAnomalyWarning = nil
        calPocketNotice = nil
    }

    func resetCalibrationRuntime() {
        calibrationTargetConfirmed = false
        calModeActive = false
        calDeadlineMs = nil
        resetCalibrationMeasurements()
        calNotice = nil
    }

    func resetCalibration() {
        resetCalibrationMeasurements()
        calNotice = "已清空采样结果，仍为同一台手机标定。"
    }

    func reconcileCalibrationTargetAfterListChange() {
        guard let current = calibrationDeviceId else { return }
        if !devices.contains(where: { $0.id == current }) {
            // Never silently fall back to devices.first.
            calibrationDeviceId = nil
            calibrationTargetConfirmed = false
            resetCalibrationMeasurements()
            calNotice = "所选手机已解绑，请重新选择。"
        }
    }

    func selectCalibrationDevice(_ id: String?) {
        let normalized = (id?.isEmpty == false) ? id : nil
        guard calibrationDeviceId != normalized else { return }
        calibrationDeviceId = normalized
        calibrationTargetConfirmed = false
        resetCalibrationMeasurements()
        calNotice = normalized == nil
            ? "已清空标定目标。"
            : "请核对手机名称和尾号，确认是本机后再采样。"
    }

    func setCalibrationTargetConfirmed(_ confirmed: Bool) {
        guard confirmed else {
            calibrationTargetConfirmed = false
            calNotice = "已取消目标确认，采样与保存均已暂停。"
            return
        }
        guard let device = selectedCalibrationDevice else {
            calNotice = "请先选择一台已绑定手机，再确认标定目标。"
            return
        }
        calibrationTargetConfirmed = true
        calNotice = "已选择\(device.label)（尾号 \(device.id.suffix(4))）。请用这台手机采样。"
    }

    func beginCalibration(for device: BoardBoundDevice) async {
        selectCalibrationDevice(device.id)
        await beginCalibration()
    }

    /// Checks cal mode and updates remaining time from board calRemainingMs/remainingMs (never re-estimates 180 s on refresh).
    func beginCalibration() async {
        guard connected, !isUiBusy else {
            if !connected {
                calNotice = "请按上方 BOOT 指引进入标定模式，再连接车载板。"
            }
            return
        }
        guard let service else { return }
        activeOperation = .calibration
        defer { activeOperation = nil }
        do {
            let sample = try await service.calRead()
            applyCalSampleTiming(sample)
            if !sample.active {
                calModeActive = false
                calDeadlineMs = nil
                calNotice = "设备尚未进入标定模式。请按上方 BOOT 指引操作，再重新连接。"
            } else {
                calModeActive = true
                let rssiText = sample.rssi.map { "\($0) dBm" } ?? "暂无（手机未连接或板端未回报）"
                calNotice = "标定已就绪，信号 \(rssiText)，剩余 \(calCountdownText)。请确认手机后采样。"
            }
        } catch {
            fail(error)
            calNotice = "检查标定模式失败：\(message(error))"
        }
    }

    private func applyCalSampleTiming(_ sample: BoardCalSample) {
        if let rssi = sample.rssi { calLiveRssi = rssi }
        if let remaining = sample.remainingMs {
            // Board's authoritative remaining window: recomputing deadline from remainingMs never extends it.
            calDeadlineMs = remaining > 0 ? clock() + Int64(remaining) : clock()
        } else if calDeadlineMs == nil, sample.active {
            // Legacy fallback only when board does not report remainingMs.
            calDeadlineMs = clock() + 180_000
        }
    }

    private func sampleContextStillValid(_ epoch: UUID, _ target: String, _ step: Int) -> Bool {
        connectionEpoch == epoch
            && calibrationDeviceId == target
            && calStepIndex == step
            && calibrationTargetConfirmed
            && !isExitingFeature
            && !Task.isCancelled
    }

    func sampleCalibrationStep() async {
        guard connected, !isUiBusy, let service else { return }
        guard let targetAtStart = calibrationDeviceId, selectedCalibrationDevice != nil else {
            calNotice = "请先选择要标定的手机。"
            return
        }
        guard calibrationTargetConfirmed else {
            calNotice = "请核对名称和尾号，确认是本机后再采样。"
            return
        }
        let epoch = connectionEpoch
        let stepAtStart = calStepIndex
        activeOperation = .calSampling
        defer {
            if activeOperation == .calSampling { activeOperation = nil }
        }

        calNotice = "正在采样「\(currentCalibrationStepTitle)」…请保持手机位置不动约 4 秒。"
        var values: [Int] = []
        var missed = 0
        for index in 0..<16 {
            guard sampleContextStillValid(epoch, targetAtStart, stepAtStart) else {
                calNotice = "手机、采样位置或连接已改变，本次采样未保存。"
                return
            }
            do {
                let sample = try await service.calRead()
                guard sampleContextStillValid(epoch, targetAtStart, stepAtStart) else {
                    calNotice = "手机、采样位置或连接已改变，本次采样未保存。"
                    return
                }
                applyCalSampleTiming(sample)
                if !sample.active || sample.remainingMs == 0 {
                    calModeActive = false
                    calDeadlineMs = nil
                    calNotice = "板子已退出标定模式或 180 秒窗口已到期；本次采样未保存，请重新开始标定。"
                    return
                }
                if let rssi = sample.rssi {
                    calLiveRssi = rssi
                    values.append(rssi)
                }
            } catch {
                missed += 1
                if missed > 4 {
                    fail(error)
                    calNotice = "采样中断（连接异常或读取失败）：已采 \(values.count) 个样本全部未保存，请重采本档。"
                    return
                }
            }
            if index < 15 {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }

        guard sampleContextStillValid(epoch, targetAtStart, stepAtStart) else {
            calNotice = "手机、采样位置或连接已改变，本次采样未保存。"
            return
        }
        guard values.count >= 8, let median = BoardCalibrationMath.median(values) else {
            calNotice = "有效样本不足（\(values.count)/16，丢失 \(missed)）：请靠近板子后重采本档。"
            return
        }
        if calStepMedians.indices.contains(stepAtStart) {
            calStepMedians[stepAtStart] = median
        }
        recomputeCalibrationSuggestion()
        let stepTitle = Self.calibrationStepTitles[stepAtStart]
        if stepAtStart == 3 {
            calNotice = "\(stepTitle)：\(median) dBm，仅供验证。\(calPocketNotice ?? "")"
        } else if calAnomalyWarning != nil {
            calNotice = "\(stepTitle)：\(median) dBm，信号变化异常，请重新采样。"
        } else {
            calNotice = "\(stepTitle)：\(median) dBm。可继续采样或保存标定结果。"
        }
    }

    func nextCalibrationStep() {
        guard !isUiBusy, calStepIndex + 1 < Self.calibrationStepTitles.count else { return }
        calStepIndex += 1
        calNotice = "请移动到“\(currentCalibrationStepTitle)”，保持手机不动再采样。"
    }

    func previousCalibrationStep() {
        guard !isUiBusy, calStepIndex > 0 else { return }
        calStepIndex -= 1
        calNotice = "已回到「\(currentCalibrationStepTitle)」，可重新采样覆盖本档中位数。"
    }

    private func recomputeCalibrationSuggestion() {
        guard calStepMedians.count >= 4,
              let m1 = calStepMedians[0], let m3 = calStepMedians[1], let m5 = calStepMedians[2] else {
            calSuggestedEnter = nil
            calSuggestedExit = nil
            calAnomalyWarning = nil
            calPocketNotice = calStepMedians.count >= 4 ? BoardCalibrationMath.pocketNotice(pocket: calStepMedians[3], m1: calStepMedians[0]) : nil
            return
        }
        let suggestion = BoardCalibrationMath.suggestion(m1: m1, m3: m3, m5: m5)
        calSuggestedEnter = suggestion.enter
        calSuggestedExit = suggestion.exit
        calAnomalyWarning = BoardCalibrationMath.anomalyWarning(m1: m1, m3: m3, m5: m5)
        calPocketNotice = BoardCalibrationMath.pocketNotice(pocket: calStepMedians[3], m1: m1)
    }

    func saveCalibration() async {
        guard canEditBoard, calModeActive, let end = calDeadlineMs, clock() < end else {
            calNotice = "标定窗口已结束或无法确认，请重新检查。"
            return
        }
        guard !isUiBusy, connected, let service else { return }
        guard let id = calibrationDeviceId, selectedCalibrationDevice != nil else {
            calNotice = "请先选择要标定的手机。"
            return
        }
        guard calibrationTargetConfirmed else {
            calNotice = "请先确认所选手机是本机。"
            return
        }
        guard let enter = calSuggestedEnter, let exit = calSuggestedExit else {
            calNotice = "请先完成 1 米、3 米和 5 米采样。"
            return
        }
        guard calAnomalyWarning == nil else {
            calNotice = "保存已暂停：信号次序反常，请重采对应档位。\(calAnomalyWarning ?? "")"
            return
        }
        guard enter > exit else {
            calNotice = "靠近时的信号应强于离开时，请重新采样。"
            return
        }

        let epoch = connectionEpoch
        activeOperation = .calibration
        defer {
            if activeOperation == .calibration { activeOperation = nil }
        }
        do {
            _ = try await service.calSet(id: id, enterRssi: enter, exitRssi: exit)
            // Read back full device list to confirm persistence rather than trusting RAM reply alone.
            let list = try await service.devices()
            devices = list
            guard connectionEpoch == epoch, !isExitingFeature else {
                calNotice = "连接已断开，请重新连接并确认标定是否已保存。"
                return
            }
            guard let confirmed = list.first(where: { $0.id == id }),
                  confirmed.calibrated, confirmed.enterRssi == enter, confirmed.exitRssi == exit else {
                errorMessage = "未能确认标定已保存，请刷新后核对。"
                calNotice = errorMessage
                return
            }
            let statusOpt = try? await service.status()
            if let s = statusOpt {
                applyStatusSnapshot(s)
            }
            calNotice = "已确认保存：靠近 \(enter) dBm，离开 \(exit) dBm。请点“结束标定并恢复钥匙”。"
            notice = "这台手机将优先使用单独标定的距离设置。"
        } catch {
            fail(error)
            calNotice = "标定保存失败：\(message(error))"
        }
    }

    /// Ends board calibration (cal.end). Works even when the bound device list is empty.
    func endCalibration() async {
        guard !isUiBusy else { return }
        guard connected, let service else {
            calNotice = "尚未连接。可在板上再按一次 BOOT 退出标定，或等待 180 秒自动退出。"
            return
        }
        activeOperation = .calEnd
        defer {
            if activeOperation == .calEnd { activeOperation = nil }
        }
        do {
            try await service.calEnd()
            resetCalibrationRuntime()
            expectedDisconnectNote = "标定已结束，设备正在恢复钥匙功能，蓝牙可能短暂断开。"
            calNotice = "已结束标定，正在恢复钥匙功能。"
            notice = expectedDisconnectNote
        } catch {
            fail(error)
            calNotice = "结束标定失败：\(message(error))"
        }
    }

    func clearCalibration(for device: BoardBoundDevice) async {
        guard canEditBoard, let service else { return }
        activeOperation = .calibration
        defer {
            if activeOperation == .calibration { activeOperation = nil }
        }
        do {
            try await service.calClear(id: device.id)
            devices = try await service.devices()
            let statusOpt = try? await service.status()
            if let s = statusOpt {
                applyStatusSnapshot(s)
            }
            calNotice = "已清除这台手机的标定，恢复使用通用距离设置。"
        } catch {
            fail(error)
            calNotice = "清除标定失败：\(message(error))"
        }
    }
}
