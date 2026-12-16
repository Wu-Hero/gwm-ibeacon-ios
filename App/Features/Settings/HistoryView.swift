import Foundation
import GWMCore
import GWMKit
import SwiftUI

struct HistoryView: View {
    let model: AppModel
    let identity: ProjectionIdentity

    var body: some View {
        Group {
            if model.identity == identity, let runtime = model.runtime {
                HistoryList(model: model, identity: identity, runtime: runtime)
                    .id(identity.identityEpoch)
            } else {
                ContentUnavailableView("无法读取使用记录", systemImage: "clock.badge.exclamationmark",
                                       description: Text("请返回设置，确认当前车辆后重试。"))
            }
        }
        .navigationTitle("使用记录")
        .privacySensitive()
    }
}

private struct HistoryList: View {
    let model: AppModel
    let identity: ProjectionIdentity
    let runtime: VehicleRuntime

    private struct Filter: Equatable {
        var source: CommandLedgerEntry.Source?
        var phase: WidgetProjection.Phase?
    }

    @State private var filter = Filter()
    @State private var records: [OperationHistoryRecord] = []
    @State private var hasMore = false
    @State private var loading = false
    @State private var failure: String?
    @State private var confirming = false
    @State private var request = UUID()

    var body: some View {
        List {
            Section {
                Picker("操作来源", selection: $filter.source) {
                    Text("全部").tag(nil as CommandLedgerEntry.Source?)
                    Text("主 App").tag(CommandLedgerEntry.Source.app)
                    Text("小组件").tag(CommandLedgerEntry.Source.widget)
                    Text("自动信标").tag(CommandLedgerEntry.Source.beacon)
                }
                Picker("操作结果", selection: $filter.phase) {
                    Text("全部").tag(nil as WidgetProjection.Phase?)
                    ForEach(phases, id: \.rawValue) { phase in
                        Text(phase.statusText).tag(phase)
                    }
                }
            } footer: {
                Text("仅显示本机当前账号和车辆的操作。网关受理后，仍需查看实测车况。")
            }
            .disabled(loading)

            Section {
                ForEach(records) { record in
                    NavigationLink {
                        HistoryDetail(model: model, identity: identity, record: record)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            LabeledContent(record.command?.title ?? "历史操作", value: record.phase.statusText)
                            Text("\(record.origin) · \(VehicleText.time(record.createdAtMs))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                if loading {
                    ProgressView("正在读取记录…")
                } else if let failure {
                    Text(failure).foregroundStyle(.secondary)
                    Button("重新加载") { Task { await load() } }
                } else if records.isEmpty {
                    ContentUnavailableView("暂无符合条件的记录", systemImage: "clock.arrow.circlepath")
                } else if hasMore {
                    Button("加载更多记录") { Task { await load(more: true) } }
                }
            }
            if !records.isEmpty {
                Section {
                    Button("清空本车使用记录", role: .destructive) { confirming = true }
                        .disabled(loading || !model.available)
                        .confirmationDialog("清空本车使用记录？", isPresented: $confirming, titleVisibility: .visible) {
                            Button("清空全部记录", role: .destructive) { Task { await clear() } }
                            Button("取消", role: .cancel) { confirming = false }
                        } message: {
                            Text("将清空当前账号下本车的所有本机记录，包括未显示的记录。正在进行的操作不受影响。")
                        }
                }
            }
        }
        .task(id: filter) { await load() }
        .refreshable { await refresh() }
    }

    private var phases: [WidgetProjection.Phase] {
        [.pending, .sending, .accepted, .confirmed, .unconfirmed, .unknown, .rejected, .cancelled]
    }

    private func refresh() async {
        guard !loading else { return }
        await load()
    }

    private func load(more: Bool = false) async {
        let ticket = UUID()
        request = ticket
        loading = true
        failure = nil
        if !more { records.removeAll() }
        defer { if request == ticket { loading = false } }
        do {
            let page = try await runtime.history(for: identity, source: filter.source, phase: filter.phase,
                                                 before: more ? records.last : nil)
            guard !Task.isCancelled, request == ticket, model.identity == identity else { return }
            records.append(contentsOf: page.records)
            hasMore = page.hasMore
        } catch {
            guard !Task.isCancelled, request == ticket, model.identity == identity else { return }
            failure = "无法读取使用记录，请稍后重试。"
        }
    }

    private func clear() async {
        guard model.identity == identity, model.available, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            try await runtime.clearHistory(for: identity)
            records.removeAll()
            hasMore = false
            failure = nil
        } catch {
            failure = "无法清空使用记录，请稍后重试。"
        }
    }
}

enum OperationOriginLabel {
    static func text(_ source: CommandLedgerEntry.Source?) -> String {
        switch source {
        case .app: return "主 App"
        case .widget: return "小组件"
        case .beacon: return "自动信标"
        case nil: return "来源未知"
        }
    }
}

extension OperationHistoryRecord {
    var origin: String { OperationOriginLabel.text(source) }
}

private struct HistoryDetail: View {
    let model: AppModel
    let identity: ProjectionIdentity
    let record: OperationHistoryRecord

    var body: some View {
        List {
            if model.identity == identity {
                Section("操作详情") {
                    LabeledContent("操作", value: record.command?.title ?? "历史操作")
                    LabeledContent("来源", value: record.origin)
                    LabeledContent("结果", value: record.phase.statusText)
                }
                Section("时间") {
                    LabeledContent("创建", value: VehicleText.time(record.createdAtMs))
                    LabeledContent("发送", value: VehicleText.time(record.sentAtMs))
                    LabeledContent("回执记录", value: VehicleText.time(record.receiptAtMs))
                    LabeledContent("结束", value: VehicleText.time(record.settledAtMs))
                }
                Section("操作 ID") {
                    Text(record.id).font(.footnote.monospaced()).textSelection(.enabled)
                }
            } else {
                Text("当前车辆已变更，请返回设置。")
            }
        }
        .navigationTitle("操作详情")
        .privacySensitive()
    }
}

/// History rows describe a past operation; this text never drives a control.
extension WidgetProjection.Phase {
    var statusText: String {
        switch self {
        case .none: "—"
        case .pending: "等待发送"
        case .sending: "正在发送"
        case .accepted: "网关已受理"
        case .unknown: "结果未知"
        case .rejected: "网关已拒绝"
        case .cancelled: "已取消"
        case .confirmed: "车况已确认"
        case .unconfirmed: "车况未确认"
        }
    }
}
