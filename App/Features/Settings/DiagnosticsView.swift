import Foundation
import GWMCore
import GWMKit
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticsView: View {
    let model: AppModel
    let identity: ProjectionIdentity

    var body: some View {
        Group {
            if model.identity == identity, let runtime = model.runtime {
                DiagnosticsList(model: model, identity: identity, runtime: runtime)
                    .id(identity.identityEpoch)
            } else {
                ContentUnavailableView("无法读取诊断记录", systemImage: "waveform.path.ecg",
                                       description: Text("请返回设置，确认当前车辆后重试。"))
            }
        }
        .navigationTitle("诊断")
    }
}

private struct DiagnosticsList: View {
    let model: AppModel
    let identity: ProjectionIdentity
    let runtime: VehicleRuntime
    @State private var report: DiagnosticsReport?
    @State private var failure: String?
    @State private var loading = false
    @State private var preparing = false
    @State private var document: DiagnosticsDocument?
    @State private var exporting = false

    var body: some View {
        List {
            if let failure {
                Section {
                    Text(failure).foregroundStyle(.secondary)
                    Button("重新加载") { Task { await load() } }
                }
            }
            if let report {
                summary(report)
                if let event = report.latestStatus, let status = event.status {
                    statusSummary(event, status)
                }
                Section {
                    if preparing {
                        ProgressView("正在生成脱敏文件…")
                    } else {
                        Button { Task { await export() } } label: {
                            Label("导出脱敏日志", systemImage: "square.and.arrow.up")
                        }
                        .disabled(report.eventCount == 0 || loading || !model.available)
                    }
                } footer: {
                    Text("本机最多保留 24 小时、20 MB 的诊断记录。导出文件每行一条 JSON，不含账号、车辆标识、位置、车位、链接、凭证、流水号或原始报文。")
                }
                Section {
                    if report.recent.isEmpty {
                        Text("暂无诊断记录").foregroundStyle(.secondary)
                    }
                    ForEach(Array(report.recent.enumerated()), id: \.offset) { _, event in
                        VStack(alignment: .leading, spacing: 6) {
                            LabeledContent(event.label, value: event.resultText)
                            Text(VehicleText.time(event.ts)).font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("最近 24 小时 · 共 \(report.eventCount) 条")
                } footer: {
                    if report.eventCount > report.recent.count { Text("仅预览最新的 \(report.recent.count) 条，导出可查看全部。") }
                }
            } else if loading {
                ProgressView("正在读取诊断记录…")
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .fileExporter(isPresented: $exporting, document: document, contentType: .plainText,
                      defaultFilename: "GWM-Diagnostics.txt") { result in
            document = nil
            if case .failure = result { failure = "无法保存文件，请检查可用空间后重试。" }
        }
        .onChange(of: exporting) { _, presented in
            if !presented { document = nil }
        }
    }

    private func summary(_ report: DiagnosticsReport) -> some View {
        Section {
            LabeledContent("网络请求", value: "\(report.attempts) 次")
            LabeledContent("失败", value: "\(report.failures) 次")
            LabeledContent("其中限流（HTTP 429）", value: "\(report.rateLimited) 次")
            LabeledContent("平均耗时", value: latency(report.averageLatencyMs))
            LabeledContent("第 95 百分位耗时", value: latency(report.p95LatencyMs))
            LabeledContent("统计时间", value: VehicleText.time(report.generatedAtMs))
        } header: {
            Text("最近 1 小时")
        } footer: {
            Text("按实际请求统计，每次重试单独计数。网络异常和非 2xx 响应计为失败。业务拒绝和采样问题另见车况记录。")
        }
    }

    private func statusSummary(_ event: DiagnosticEvent, _ status: StatusDiagnostics) -> some View {
        Section {
            LabeledContent("记录时间", value: VehicleText.time(event.ts))
            LabeledContent("查询来源", value: event.label)
            if let started = event.requestedAtMs {
                LabeledContent("请求时间", value: VehicleText.time(started))
            }
            LabeledContent("接口", value: event.interface == .statusAuthorization ? "车况鉴权" : "车况查询 · getLastStatus")
            LabeledContent("结果", value: status.resultLabel)
            if let http = event.http { LabeledContent("HTTP 状态码", value: String(http)) }
            if let code = event.code { LabeledContent("业务码", value: code) }
            LabeledContent("平台", value: status.platform == .unknown ? "未知" : status.platform.rawValue)
            if let fields = status.present {
                LabeledContent("查询时的采样年龄", value: status.ageLabel)
                let missing = StatusDiagnostics.Field.allCases.filter { !fields.contains($0) }
                if !fields.isEmpty { LabeledContent("已上报", value: fields.map(\.label).joined(separator: "、")) }
                if !missing.isEmpty { LabeledContent("未获取到", value: missing.map(\.label).joined(separator: "、")) }
            }
        } header: {
            Text("本机最近一条车况记录")
        } footer: {
            Text("记录 App 查询变化、手动刷新、小组件补查与车控确认。重复采样表示车辆上报时间未变化。字段只反映当次响应。")
        }
    }

    private func latency(_ value: Int?) -> String { value.map { "\($0) 毫秒" } ?? "—" }

    private func load() async {
        guard !loading, !preparing else { return }
        loading = true
        failure = nil
        defer { loading = false }
        do {
            let updated = try await runtime.diagnostics(for: identity)
            guard !Task.isCancelled, model.identity == identity else { return }
            report = updated
        } catch {
            guard !Task.isCancelled else { return }
            report = nil
            failure = "无法读取诊断记录，请稍后重试。"
        }
    }

    private func export() async {
        guard !preparing, !loading, model.identity == identity, model.available else { return }
        preparing = true
        failure = nil
        defer { preparing = false }
        do {
            let data = try await runtime.exportDiagnostics(for: identity)
            guard !Task.isCancelled, model.identity == identity, model.available else { return }
            guard !data.isEmpty else { failure = "当前没有可导出的记录。"; return }
            document = DiagnosticsDocument(data: data)
            exporting = true
        } catch {
            if !Task.isCancelled { failure = "无法生成诊断文件，请稍后重试。" }
        }
    }
}

private extension StatusDiagnostics {
    var resultLabel: String {
        switch outcome {
        case .ok: "收到新采样"
        case .partial: "部分信息缺失"
        case .repeated: "采样时间未变化"
        case .older: "早于上次采样，已保留原数据"
        case .stale: "收到历史采样"
        case .missingStatus: "未收到车况"
        case .missingTime: "缺少有效上报时间"
        case .future: "上报时间晚于当前时间"
        case .invalidResponse: "车况响应无效"
        case .transportError: "网络传输失败"
        case .httpError: "HTTP 请求失败"
        case .rateLimited: "请求被限流"
        case .sessionExpired: "登录会话失效"
        case .authorizationFailed: "车况鉴权失败"
        case .businessRefused: "服务端拒绝查询"
        case .unavailable: "暂时无法读取"
        }
    }

    var ageLabel: String {
        switch age {
        case .missing: "未知"
        case .future: "时间异常"
        case .underOneMinute: "不足 1 分钟"
        case .oneToFiveMinutes: "1 至不足 5 分钟"
        case .fiveToSixtyMinutes: "5 至不足 60 分钟"
        case .hourOrMore: "1 小时及以上"
        }
    }
}

private extension StatusDiagnostics.Field {
    var label: String {
        switch self {
        case .mileage: "里程"
        case .electricRange: "纯电续航"
        case .fuelRange: "燃油续航"
        case .battery: "动力电量"
        case .fuelLevel: "油量"
        case .cabinTemperature: "车内温度"
        case .lock: "车锁"
        case .trunk: "尾门"
        case .sentinel: "哨兵"
        case .engine: "发动机"
        case .airConditioner: "空调"
        case .frontDefrost: "前除霜"
        case .rearDefrost: "后除霜"
        }
    }
}

private extension DiagnosticEvent {
    var label: String {
        switch kind {
        case "network": interface == .getLastStatus ? "车况网络请求" : "网络请求"
        case "loginSign": "登录签名校验"
        case "signKeys": "登录密钥指纹"
        case "loginFormat": "登录响应解析"
        case "beacon": "信标自动解闭锁"
        case "admitted": "操作排队"
        case "dispatch": "操作发送"
        case "receipt": "操作回执"
        case "receiptUnavailable": "回执不可用"
        case "cancelWriteFailed": "取消记录失败"
        case "readStarted": "开始核对车况"
        case "readFailed", "readReturned": "车控确认查询"
        case "finished": "操作结束"
        case "status_poll" where source == "widgetTimeline": "小组件常规查询"
        case "status_poll" where source == "manual": "App 手动刷新"
        case "status_poll" where source == "initial": "App 首次查询"
        case "status_poll", "read": "App 车况查询"
        default: "其他事件"
        }
    }

    var resultText: String {
        if let status {
            return [status.resultLabel, status.present == nil ? nil : status.ageLabel, code]
                .compactMap { $0 }.joined(separator: " · ")
        }
        if kind == "network" {
            let status = http.map { "HTTP \($0)" } ?? "传输失败"
            return status + (latencyMs.map { " · \($0) 毫秒" } ?? "")
        }
        if kind == "loginSign" {
            switch outcome {
            case "signGlitch": return "签名被拒绝，正在重签" + skewText
            case "signExhausted": return "重签 \(version ?? 0) 次仍被拒绝" + skewText
            case "ok": return "签名通过"
            default: return "—"
            }
        }
        if kind == "signKeys" {
            switch outcome {
            case "secret32": return "SECRET32 " + (source ?? "")
            case "secret36": return "SECRET36 " + (source ?? "")
            case "password": return "AES 密钥 " + (source ?? "")
            default: return "—"
            }
        }
        if kind == "loginFormat" {
            let key = version.map { " · keyId \($0)" } ?? ""
            switch outcome {
            case "ok": return "已解密登录数据" + key
            case "nonEnvelope": return "响应不是可用对象" + key
            case "decryptFailed": return "响应解密失败" + key
            case "missingUserId": return "响应缺少 userId" + key
            case "missingSsoToken": return "响应缺少 ssoToken" + key
            default: return "—"
            }
        }
        if kind == "beacon" {
            switch outcome {
            case "accepted": return "已受理"
            case "rejected": return "未获受理"
            case "unknown": return "结果未知"
            case "busy": return "资源占用，未发送"
            case "cancelled": return "未发送"
            case "noSession": return "登录状态不可用"
            case "identityChanged": return "账号或车辆已变化"
            case "protectedData": return "设备数据受保护"
            case "unlockBrake": return "自动解锁已限频"
            case "lockPending": return "闭锁待补发"
            case "unlockPending": return "解锁待补发"
            case "lockDeferredRead": return "核对在途操作"
            case "lockDeferredResolved": return "补发闭锁完成"
            case "lockDeferredDropped": return "补发动作已放弃"
            case "pendingReplayed": return "补发待执行动作"
            case "pendingExpired": return "待执行动作已过期"
            case "pendingDropped": return "待执行动作已放弃"
            case "confirmRead": return "已核对车况"
            case "confirmReadFailed": return "车况确认失败"
            case "confirmSkipped": return "跳过车况确认"
            case "flap": return "边界抖动已忽略"
            case "streamAdopted": return "已校准边界基线"
            case "accessProbeOK": return "锁屏下存储可读"
            case "accessProbeDenied": return "锁屏下存储不可读"
            case "deadline": return "已到后台截止时间"
            case "osExpired": return "系统收回后台时间"
            case "budgetUnavailable": return "后台预算不可用"
            case "corrupted": return "配置损坏已重置"
            case "monitorFailed": return "监控事件流中断"
            case "duplicate": return "重复事件已忽略"
            default: return outcome
            }
        }
        if outcome == "ok" { return "成功" }
        return WidgetProjection.Phase(rawValue: outcome)?.statusText ?? "—"
    }

    private var skewText: String {
        latencyMs.map { " · 时钟偏差 \($0) 秒" } ?? ""
    }
}

private struct DiagnosticsDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = bytes
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
