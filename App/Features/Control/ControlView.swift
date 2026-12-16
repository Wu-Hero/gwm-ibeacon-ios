import GWMCore
import GWMDesign
import GWMKit
import SwiftUI
import UIKit

struct ControlView: View {
    let model: AppModel
    let screen: VehicleScreen
    let identity: ProjectionIdentity
    let expanded: Bool

    init(model: AppModel, screen: VehicleScreen, identity: ProjectionIdentity,
         expanded: Bool = false) {
        self.model = model
        self.screen = screen
        self.identity = identity
        self.expanded = expanded
    }

    var body: some View {
        if screen.session == .ready(identity), screen.projection.map({ identity.matches($0.identity) }) != false,
           model.identity == identity {
            ControlPage(model: model, screen: screen, identity: identity, expanded: expanded)
                .id([identity.identityEpoch, identity.ssoId, identity.vin])
        }
    }
}

private struct ControlPage: View {
    let model: AppModel
    let screen: VehicleScreen
    let identity: ProjectionIdentity
    @State private var expanded: Bool
    @State private var draft = ClimateDraft()
    @State private var background: Data?
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.colorScheme) private var scheme

    init(model: AppModel, screen: VehicleScreen, identity: ProjectionIdentity, expanded: Bool) {
        self.model = model
        self.screen = screen
        self.identity = identity
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        ZStack {
            backgroundLayer
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 12) {
                        if !model.canControl {
                            Text("当前缺少控制配置，仅可查看车况。")
                        }
                        if let issue = VehicleText.refreshIssue(screen, error: model.refreshError) {
                            Label(issue, systemImage: "exclamationmark.triangle")
                        }
                        TimelineView(.periodic(from: .now, by: 5)) { _ in
                            let now = Date.now
                            let projection = model.presented(screen.projection)
                            let measured = VehicleActionPolicy.measuredComfort(in: screen.projection, at: now)
                            let controls = ComfortControls(
                                model: model, identity: identity,
                                measured: projection?.presentedComfort(measured: measured) ?? measured
                            )
                            VStack(spacing: 12) {
                                scenes(projection)
                                ClimatePanel(controls: controls, draft: $draft)
                                SeatPanel(controls: controls, duration: draft.duration)
                                WindowPanel(controls: controls)
                            }
                        }
                        surround.id("surround")
                    }
                    .font(.footnote)
                    .frame(maxWidth: 740)
                    .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 14)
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
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { ControlFailureNotice(model: model) }
        .toolbar(.hidden, for: .navigationBar)
        .task(id: model.imageRevision) {
            background = await model.artwork(.controlBackground, for: identity)
        }
    }

    /// The glass cards show whatever sits behind them. Mirror the vehicle page: the
    /// full-bleed image or the default canvas carries the same coloured wash, so the
    /// material keeps its depth instead of flattening into a milky panel. Only a dark
    /// scheme keeps a light scrim to hold text contrast on a bright photo.
    private var backgroundLayer: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground)
            if let background, let image = UIImage(data: background) {
                GeometryReader { bounds in
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: bounds.size.width, height: bounds.size.height)
                        .clipped()
                        .overlay(scheme == .dark ? Color.black.opacity(0.15) : Color.clear)
                }
                .allowsHitTesting(false).privacySensitive()
            }
            LinearGradient(colors: [.blue.opacity(0.12), .clear, .teal.opacity(0.12)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .ignoresSafeArea()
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

    private func scenes(_ projection: WidgetProjection?) -> some View {
        let engine = model.engineCommand
        let sentinel = model.direction(ControlRequest.sentinel(projection))
        let shownSentinel = projection?.displaySentinelOn()
        let layout = size >= .xxLarge ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            scene(engine, title: engine == .stopEngine ? "远程熄火" : "远程启动",
                  measured: projection?.displayEngineRunning(measured: model.engineMeasured) ?? model.engineMeasured,
                  engine: true)
            scene(sentinel, title: sentinel == nil ? "刷新哨兵" : (shownSentinel == true ? "关闭哨兵" : "开启哨兵"),
                  measured: sentinel == nil ? nil : shownSentinel, engine: false)
        }
    }

    private func scene(_ command: VehicleCommand?, title: String, measured: Bool?, engine: Bool) -> some View {
        let request = command.map { ControlRequest(command: $0, identity: identity) }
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
                Text(title).font(.subheadline.weight(.semibold)).vehicleControlText(measured)
                    .multilineTextAlignment(.leading)
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .gwmGlass(radius: 16)
        }
        .buttonStyle(ControlPressStyle())
        .disabled(!(request.map { model.enabled($0) } ?? model.canRefreshDirection))
        .accessibilityIdentifier(engine ? "engine.toggle" : "sentinel.toggle")
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .accessibilityHint(request == nil ? "仅刷新哨兵状态，操作需再次点按" : "")
    }
}
