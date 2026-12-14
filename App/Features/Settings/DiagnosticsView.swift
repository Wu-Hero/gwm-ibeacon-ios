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
                    Text("本机最多保留 24 小时、20 MB 的诊断记录。导出文件每行一条 JSON，不含账号、车辆标识、位置、凭证或请求正文。")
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
            Text("按本机实际请求统计，每次重试单独计数。网络异常和非 2xx 响应计为失败。下拉可刷新。")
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

private extension DiagnosticEvent {
    var label: String {
        switch kind {
        case "network": "网络请求"
        case "loginSign": "登录签名校验"
        case "signKeys": "登录密钥指纹"
        case "loginFormat": "登录响应解析"
        case "admitted": "操作排队"
        case "dispatch": "操作发送"
        case "receipt": "操作回执"
        case "receiptUnavailable": "回执不可用"
        case "cancelWriteFailed": "取消记录失败"
        case "readStarted": "开始核对车况"
        case "readFailed": "核对车况失败"
        case "readReturned": "已读取车况"
        case "finished": "操作结束"
        case "status_poll", "read": "车况查询"
        default: "其他事件"
        }
    }

    var resultText: String {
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
