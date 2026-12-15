import GWMCore
import GWMDesign
import GWMKit
import SwiftUI

struct ControlView: View {
    let model: AppModel
    let screen: VehicleScreen
    let identity: ProjectionIdentity
    let frontOnly: Bool
    let expanded: Bool

    init(model: AppModel, screen: VehicleScreen, identity: ProjectionIdentity,
         frontOnly: Bool = false, expanded: Bool = false) {
        self.model = model
        self.screen = screen
        self.identity = identity
        self.frontOnly = frontOnly
        self.expanded = expanded
    }

    var body: some View {
        if screen.session == .ready(identity), screen.projection.map({ identity.matches($0.identity) }) != false,
           model.identity == identity {
            ControlPage(model: model, screen: screen, identity: identity, frontOnly: frontOnly, expanded: expanded)
                .id([identity.identityEpoch, identity.ssoId, identity.vin])
        }
    }
}

private struct ControlPage: View {
    let model: AppModel
    let screen: VehicleScreen
    let identity: ProjectionIdentity
    @State private var frontOnly: Bool
    @State private var expanded: Bool
    @State private var draft = ClimateDraft()
    @State private var showQuick = false
    @Environment(\.dynamicTypeSize) private var size

    init(model: AppModel, screen: VehicleScreen, identity: ProjectionIdentity, frontOnly: Bool, expanded: Bool) {
        self.model = model
        self.screen = screen
        self.identity = identity
        _frontOnly = State(initialValue: frontOnly)
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 5) {
                    surround.id("surround")
                    if !model.canControl {
                        Text("当前缺少控制配置，仅可查看车况。")
                    }
                    if let issue = VehicleText.refreshIssue(screen, error: model.refreshError) {
                        Label(issue, systemImage: "exclamationmark.triangle")
                    }
                    TimelineView(.periodic(from: .now, by: 5)) { _ in
                        let now = Date.now
                        let readings = VehicleActionPolicy.measuredComfort(in: screen.projection, at: now)
                        let controls = ComfortControls(model: model, identity: identity, measured: readings)
                        VStack(spacing: 5) {
                            Label(VehicleText.report(screen, at: now), systemImage: "clock")
                                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            scenes
                            VehiclePendingTarget(control: screen.projection?.sentinelControl,
                                                 on: .enableSentinel, off: .disableSentinel)
                            if screen.projection?.hasRetainedComfort == true {
                                Label("空调、座椅或车窗的部分状态来自更早的上报", systemImage: "clock.arrow.circlepath")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            ClimatePanel(controls: controls, draft: $draft)
                            SeatPanel(controls: controls, duration: draft.duration, frontOnly: $frontOnly, date: now)
                            WindowPanel(controls: controls)
                        }
                    }
                }
                .font(.footnote)
                .frame(maxWidth: 740)
                .padding(.horizontal, 12).padding(.top, 2).padding(.bottom, 14)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.automatic)
            .onChange(of: expanded) { _, _ in proxy.scrollTo("surround", anchor: .top) }
            .onKeyPress(.escape) {
                guard expanded else { return .ignored }
                expanded = false
                return .handled
            }
            .accessibilityAction(.escape) { expanded = false }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { feedback }
        .navigationTitle(screen.summary?.licenseNumber.map { "车控 · \($0)" } ?? "车控")
        .navigationBarTitleDisplayMode(.inline)
        .background(Color(uiColor: .systemGroupedBackground))
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("快捷操作", systemImage: "lock.open", action: { showQuick = true })
                    .labelStyle(.titleAndIcon)
            }
            RefreshButton(model: model)
        }
        .sheet(isPresented: $showQuick) {
            ScrollView {
                VehicleHeading(screen: screen, error: model.refreshError)
                VehicleStatusCard(snapshot: screen.snapshot, projection: screen.projection)
                QuickControls(model: model, screen: screen, identity: identity)
                Text("寻车仅反馈网关结果，请核对车辆实际状态。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding().presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .alert("确认远程操作？", isPresented: Binding(
            get: { model.confirmation != nil },
            set: { if !$0 { model.cancelConfirmation() } }
        ), presenting: model.confirmation) { request in
            Button(request.command.title, role: .destructive) { model.confirm(request) }
            Button("取消", role: .cancel) { model.cancelConfirmation() }
        } message: { request in
            let car = VehicleText.value(screen.summary?.licenseNumber)
            if request.command == .startEngine {
                Text("即将为 \(car) 启动发动机 30 分钟。请确认车辆已安全停放，周围通风良好。网关受理后请核对车辆状态。")
            } else {
                Text("即将对 \(car) 执行发动机熄火。请确认车辆已安全停稳。网关受理后请核对车辆状态。")
            }
        }
    }

    private var surround: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(spacing: 8) {
                Image(systemName: "video.slash").font(.largeTitle).accessibilityHidden(true)
                Text("暂不支持实时环视").font(.headline)
                Text("停车照片可在车辆页查看。")
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 150)
            .background(.quaternary, in: .rect(cornerRadius: 12))
        } label: {
            HStack {
                Label("环视监控", systemImage: "video").fontWeight(.semibold)
                Spacer()
                Text("能力未接入").foregroundStyle(.secondary)
            }
            .frame(minHeight: 32)
        }
        .padding(.horizontal, 12).padding(.vertical, 2)
        .gwmGlass(radius: 16)
        .accessibilityIdentifier("control.surround")
    }

    private var scenes: some View {
        let projection = screen.projection
        let engine = model.engineCommand
        let sentinel = model.direction(ControlRequest.sentinel(projection))
        let layout = size >= .xxLarge ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            scene(engine, title: engine == .stopEngine ? "远程熄火" : "远程启动",
                  detail: model.engineDetail, active: engine == .stopEngine, engine: true)
            scene(sentinel, title: sentinel?.title ?? "哨兵模式",
                  detail: sentinel == nil ? (model.checkingDirection ? "刷新中…" : "状态未知 · 点按只刷新")
                      : VehicleText.reading(.sentinel(projection?.sentinelOn), at: projection?.sentinelSampleAtMs),
                  active: sentinel == .disableSentinel, engine: false)
        }
    }

    private func scene(_ command: VehicleCommand?, title: String, detail: String,
                       active: Bool, engine: Bool) -> some View {
        let request = command.map { ControlRequest(command: $0, identity: identity) }
        let tint = engine ? Color.orange : Color.teal
        return Button {
            if let request { model.request(request) }
            else { model.refreshDirection(for: identity) }
        } label: {
            HStack(spacing: 8) {
                Group {
                    if engine { Image(systemName: "power").font(.body.bold()) }
                    else { VehicleGlyph(.sentinel, size: 21) }
                }
                .foregroundStyle(active ? Color.white : tint).frame(width: 34, height: 34)
                .background(active ? tint : tint.opacity(0.13), in: Circle()).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold))
                    Text(detail).font(.caption2).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .gwmGlass(radius: 17)
        }
        .buttonStyle(.plain)
        .disabled(!(request.map { model.allowed($0) } ?? model.canRefreshDirection))
        .accessibilityIdentifier(engine ? "engine.toggle" : "sentinel.toggle")
        .accessibilityLabel(title)
        .accessibilityValue(detail)
        .accessibilityHint(engine ? "需要再次确认" : (command == nil ? "仅刷新哨兵状态，操作需再次点按" : ""))
    }

    @ViewBuilder private var feedback: some View {
        if model.sending != nil || model.receipt != nil {
            HStack {
                if let sending = model.sending {
                    ProgressView("正在提交\(sending.title)…")
                } else if let receipt = model.receipt {
                    Text(receipt).frame(maxWidth: .infinity, alignment: .leading)
                    Button("关闭提示", systemImage: "xmark.circle", action: model.dismissReceipt)
                        .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                }
            }
            .font(.footnote).padding(.horizontal).frame(maxWidth: .infinity, minHeight: 48)
            .background(.regularMaterial)
        }
    }
}
