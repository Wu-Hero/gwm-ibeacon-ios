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
                VStack(spacing: 12) {
                    VehicleRefreshButton(model: model, screen: screen)
                        .frame(maxWidth: .infinity, alignment: .trailing)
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
                        VStack(spacing: 12) {
                            scenes
                            ClimatePanel(controls: controls, draft: $draft)
                            SeatPanel(controls: controls, duration: draft.duration, frontOnly: $frontOnly, date: now)
                            WindowPanel(controls: controls)
                        }
                    }
                    surround.id("surround")
                }
                .font(.footnote)
                .frame(maxWidth: 740)
                .padding(.horizontal, 12).padding(.top, 2).padding(.bottom, 14)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.automatic)
            .onChange(of: expanded) { _, open in
                if open { proxy.scrollTo("surround", anchor: .bottom) }
            }
            .onKeyPress(.escape) {
                guard expanded else { return .ignored }
                expanded = false
                return .handled
            }
            .accessibilityAction(.escape) { expanded = false }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !showQuick { ControlFailureNotice(model: model) }
        }
        .navigationTitle(screen.summary?.licenseNumber.map { "车控 · \($0)" } ?? "车控")
        .navigationBarTitleDisplayMode(.inline)
        .background(Color(uiColor: .systemGroupedBackground))
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("快捷操作", systemImage: "lock.open", action: { showQuick = true })
                    .labelStyle(.titleAndIcon)
            }
        }
        .sheet(isPresented: $showQuick) {
            ScrollView {
                VehicleHeading(screen: screen, error: model.refreshError)
                VehicleStatusCard(snapshot: screen.snapshot, projection: screen.projection)
                QuickControls(model: model, screen: screen, identity: identity, controlPalette: true)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { ControlFailureNotice(model: model) }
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
        let layout = size >= .xxLarge ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            scene(engine, title: engine == .stopEngine ? "远程熄火" : "远程启动",
                  measured: model.engineMeasured, engine: true)
            scene(sentinel, title: sentinel?.title ?? "刷新哨兵",
                  measured: sentinel == nil ? nil : projection?.sentinelOn, engine: false)
        }
    }

    private func scene(_ command: VehicleCommand?, title: String, measured: Bool?, engine: Bool) -> some View {
        let request = command.map { ControlRequest(command: $0, identity: identity) }
        let progress = command.map { model.progress(for: $0) } ?? (model.checkingDirection == .sentinel ? .sending : .idle)
        let value = measured.map { on in
            engine ? (on ? "运行中" : "已熄火") : (on ? "已开启" : "已关闭")
        } ?? "状态未知"
        return Button {
            if let request { model.request(request) }
            else { model.refreshDirection(.sentinel, for: identity) }
        } label: {
            HStack(spacing: 8) {
                Group {
                    if engine { Image(systemName: "power").font(.title3) }
                    else { VehicleGlyph(.sentinel, size: 21) }
                }
                .vehicleControlIcon(measured).frame(width: 28, height: 28)
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .gwmGlass(radius: 16)
        }
        .buttonStyle(ControlPressStyle())
        .disabled(!(request.map { model.allowed($0) } ?? model.canRefreshDirection))
        .accessibilityIdentifier(engine ? "engine.toggle" : "sentinel.toggle")
        .accessibilityLabel(title)
        .controlFeedback(progress, value: value)
        .accessibilityHint(engine ? "需要再次确认" : (command == nil ? "仅刷新哨兵状态，操作需再次点按" : ""))
    }
}
