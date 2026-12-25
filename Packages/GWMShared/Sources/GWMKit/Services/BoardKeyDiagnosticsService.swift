import Foundation
import GWMCore

public struct BoardSelfCheckOutput: Sendable {
    public var report: BoardSelfCheckReport
    public var status: BoardStatus?
    public var config: BoardConfig?
    public var devices: [BoardBoundDevice]?

    public init(
        report: BoardSelfCheckReport, status: BoardStatus?,
        config: BoardConfig?, devices: [BoardBoundDevice]?
    ) {
        self.report = report
        self.status = status
        self.config = config
        self.devices = devices
    }
}

public extension BoardKeyService {
    /// Read-only self check (D3): only status.get / config.get / devices.list / log.list / modem.status.
    /// Never sends cloud.* (no renew, no testSend, no business PDP traffic), never writes config, never turns on trace.
    func runReadOnlySelfCheck(
        expectedVin: String? = nil,
        expectedAccountId: String? = nil,
        targetDeviceId: String? = nil
    ) async -> BoardSelfCheckOutput {
        var items: [BoardSelfCheckItem] = []
        func add(_ id: Int, _ code: String, _ title: String, _ level: BoardSelfCheckLevel, _ detail: String) {
            items.append(BoardSelfCheckItem(id: id, code: code, title: title, level: level, detail: detail))
        }

        add(0, "btAuth", "蓝牙连接", .pass, "已连接并验证设备")

        var statusValue: BoardStatus?
        do {
            let s = try await status(expectedVin: expectedVin, expectedAccountId: expectedAccountId)
            statusValue = s
            var level: BoardSelfCheckLevel = .pass
            var notes: [String] = []
            if s.maintenance != .normal {
                level = .warn
                notes.append("\(s.maintenance?.title ?? "状态未知")，自动控制暂停")
            }
            if s.storageState == .degraded {
                level = .fail
                notes.append("设备存储异常")
            }
            if s.pendingRestart == true {
                if level == .pass { level = .warn }
                notes.append("部分设置将在重启后生效")
            }
            notes.append("固件 \(s.firmwareVersion) · 已运行 \(Int(max(0, s.uptimeMs) / 1000)) 秒")
            add(1, "status", "设备状态", level, notes.joined(separator: " · "))
        } catch {
            add(1, "status", "设备状态", .fail, (error as? BoardKeyError)?.message ?? "状态读取失败")
        }

        // Target & credentials.
        if let s = statusValue {
            if !s.cloudProvisioned {
                add(2, "target", "凭据与目标核对", .fail, "尚未写入车辆配置。")
            } else if s.isModernBoard {
                var level: BoardSelfCheckLevel
                var text: String
                switch s.targetMatch {
                case .match:
                    level = .pass
                    text = "设备上的账号和车辆与 App 一致"
                case .mismatch:
                    level = .fail
                    text = "设备上的账号或车辆与 App 不一致"
                case .unknown, .none:
                    level = .warn
                    text = "暂时无法确认是否为当前车辆"
                }
                if s.controlReady == false {
                    if level == .pass { level = .warn }
                    text += "；当前无法自动控制车辆"
                }
                add(2, "target", "凭据与目标核对", level, text)
            } else {
                add(
                    2, "target", "凭据与目标核对", .warn,
                    "旧固件已保存车辆配置，但无法核对是否为当前车辆。"
                )
            }
        } else {
            add(2, "target", "凭据与目标核对", .fail, "状态查询失败，无法核对目标与凭据。")
        }

        // Policy config & effective source.
        var configValue: BoardConfig?
        do {
            let c = try await config()
            configValue = c
            var level: BoardSelfCheckLevel = .pass
            var detail = "已保存：进入 \(c.enterRssi) / 离开 \(c.exitRssi) dBm，上限 \(c.unlockWindowMax) 次/10 分钟"
            if c.unlockWindowMax > 4 || c.unlockWindowMax < 1 {
                level = .warn
                detail += "；解锁次数上限 \(c.unlockWindowMax) 超出当前支持 1–4，保存策略时将迁移到 4"
            } else if c.validationError() != nil {
                level = .fail
                detail += "；配置校验未通过（\(c.validationError() ?? "")）"
            }
            if let eff = statusValue?.effectiveThresholds {
                detail += "；当前生效 \(eff.enterRssi)/\(eff.exitRssi) dBm（\(statusValue?.thresholdSource?.title ?? "来源未报告")）"
            } else if statusValue?.isModernBoard == true {
                if level == .pass { level = .warn }
                detail += "；无法读取当前生效的设置"
            }
            add(3, "config", "策略与生效阈值", level, detail)
        } catch {
            add(3, "config", "策略与生效阈值", .fail, (error as? BoardKeyError)?.message ?? "策略读取失败")
        }

        // Bound phones & permissions (unknown is never shown as allowed).
        var devicesValue: [BoardBoundDevice]?
        do {
            let list = try await devices()
            devicesValue = list
            if list.isEmpty {
                add(4, "devices", "绑定手机与权限", .warn, "尚未绑定手机。")
            } else {
                let focus = targetDeviceId.flatMap { id in list.first(where: { $0.id == id }) }
                    ?? list.first(where: { $0.connected })
                if let focus {
                    if !focus.permissionsKnown {
                        add(4, "devices", "绑定手机与权限", .warn, "共 \(list.count) 台绑定；当前手机权限待确认。")
                    } else if !focus.enabled || !focus.allowUnlock || !focus.allowLock {
                        add(
                            4, "devices", "绑定手机与权限", .warn,
                            "当前手机：\(focus.permissionSummary)"
                        )
                    } else {
                        add(4, "devices", "绑定手机与权限", .pass, "共 \(list.count) 台绑定；当前手机已启用且解锁/闭锁权限允许。")
                    }
                } else {
                    add(4, "devices", "绑定手机与权限", .warn, "共 \(list.count) 台绑定；未能确定当前连接的手机。")
                }
            }
        } catch {
            add(4, "devices", "绑定手机与权限", .fail, (error as? BoardKeyError)?.message ?? "设备列表读取失败")
        }

        // Flow & quota (estimate only).
        if let flow = statusValue?.flow {
            let level: BoardSelfCheckLevel = flow.tripped ? .fail : (flow.softExceeded ? .warn : .pass)
            add(5, "flow", "4G 流量限额（估算）", level, "\(flow.summary) · \(flow.stateText)")
        } else {
            add(5, "flow", "4G 流量限额（估算）", .warn, "未读取到流量统计，无法确认是否达到停用值。")
        }

        // Modem & CEREG (pure string parser, no regex engine).
        var registrationCode: String?
        var simReadyValue: Bool?
        do {
            let out = try await modemStatus()
            let hasModel = BoardModemParser.hasModemModel(out)
            let simReady = BoardModemParser.isSIMReady(out)
            let reg = BoardModemParser.parseCEREG(out)
            registrationCode = reg.code
            simReadyValue = simReady
            var level: BoardSelfCheckLevel
            switch reg {
            case .home: level = .pass
            case .roaming, .unknown: level = .warn
            case .notRegistered, .atTimeout: level = .fail
            }
            if !simReady {
                level = .fail
            } else if !hasModel && level == .pass {
                level = .warn
            }
            let modelText = hasModel ? "ML307 模组在位" : "未识别 ML307 模组标识"
            let simText = simReady ? "SIM 就绪" : "SIM 未就绪"
            add(6, "modem", "4G 网络", level, "\(modelText) · \(simText) · \(reg.title)（模块在线不等于车控可用）")
        } catch {
            let code = (error as? BoardKeyError)?.code
            let isTimeout = code == .timeout
            registrationCode = isTimeout ? BoardRegistrationState.atTimeout.code : BoardRegistrationState.unknown.code
            add(
                6, "modem", "4G 网络", .fail,
                isTimeout ? "查询移动网络超时" : "网络状态读取失败：\((error as? BoardKeyError)?.message ?? "通信失败")"
            )
        }

        // Log channel (never claims legacy 50 as full ring).
        do {
            if statusValue?.isModernBoard == true {
                _ = try await logPage(limit: 1)
                add(7, "logs", "设备记录", .pass, "可正常读取记录。")
            } else {
                _ = try await logs(sinceSeq: 0, limit: 1)
                add(7, "logs", "设备记录", .warn, "旧固件仅提供最近 50 条记录。")
            }
        } catch {
            add(7, "logs", "设备记录", .fail, (error as? BoardKeyError)?.message ?? "日志读取失败")
        }

        let report = BoardSelfCheckReport(items: items, registrationCode: registrationCode, simReady: simReadyValue)
        return BoardSelfCheckOutput(report: report, status: statusValue, config: configValue, devices: devicesValue)
    }
}
