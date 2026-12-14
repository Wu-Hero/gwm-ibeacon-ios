import GWMCore
import GWMKit
import SwiftUI

typealias VehicleMapLayer = @MainActor (AppModel, VehicleMapViewport, Int) -> AnyView

struct VehicleView: View {
    let model: AppModel
    let screen: VehicleScreen
    let identity: ProjectionIdentity
    let mapLayer: VehicleMapLayer
    enum Panel: String, Identifiable {
        case location, parking
        var id: String { rawValue }
    }
    @State private var panel: Panel?
    @State private var retry = 0
    @ScaledMetric(relativeTo: .body) private var stageHeight = 128.0
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { window in
            ScrollView {
                VStack(spacing: 8) {
                    header
                    VehicleMetrics(snapshot: screen.snapshot)
                    lockIndicator
                    ZStack {
                        Color.clear
                        if VehiclePlace(screen) == nil {
                            Label("暂无车辆坐标", systemImage: "location.slash")
                                .font(.callout).foregroundStyle(.secondary).padding(14).vehicleGlass(radius: 18)
                        }
                    }
                    .frame(minHeight: stageHeight, maxHeight: .infinity)
                    .anchorPreference(key: VehicleStage.self, value: .bounds) { $0 }
                    VehicleParkingButton(parking: model.parking, panel: $panel)
                        .disabled(!model.available)
                    QuickControls(model: model, screen: screen, identity: identity, showsLock: false)
                }
                .frame(maxWidth: 680, minHeight: max(0, window.size.height - 18))
                .padding(.top, 6).padding(.bottom, 12)
                .padding(.horizontal, 14).frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize).scrollIndicators(.hidden)
            .backgroundPreferenceValue(VehicleStage.self) { anchor in
                // Only the fixed map canvas extends behind the status bar and native tabs.
                GeometryReader { canvas in
                    if let anchor, let place = VehiclePlace(screen), place.identity.matches(identity),
                       canvas.size.width > 0, canvas.size.height > 0 {
                        let focus = VehicleMapViewport.focus(stage: canvas[anchor], height: canvas.size.height)
                        let viewport = VehicleMapViewport(place: place, size: canvas.size, focusY: focus, dark: scheme == .dark)
                        mapLayer(model, viewport, retry)
                            .frame(width: canvas.size.width, height: canvas.size.height)
                            .allowsHitTesting(false).privacySensitive()
                    }
                }
                .ignoresSafeArea(.container)
            }
        }
        .background(LinearGradient(colors: [.blue.opacity(0.12), .clear, .teal.opacity(0.12)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea())
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .task(id: model.available && model.tab == .vehicle && !model.choosingVehicle) {
            model.loadParking(for: identity)
        }
        .sheet(item: $panel) { selected in
            if model.foreground, model.tab == .vehicle, model.identity == identity {
                switch selected {
                case .parking:
                    ParkingPhotosView(model: model, identity: identity)
                        .presentationDragIndicator(.visible)
                case .location:
                    VehicleLocationDetailsView(screen: screen, identity: identity)
                }
            }
        }
        .onChange(of: model.foreground) { _, active in if !active { panel = nil } }
        .onChange(of: model.tab) { _, tab in if tab != .vehicle { panel = nil } }
        .onChange(of: identity) { panel = nil }
    }

    private var lockIndicator: some View {
        let locked = screen.projection?.locked ?? screen.snapshot?.locked
        return Label(VehicleText.state(locked, yes: "已闭锁", no: "已解锁"),
                     systemImage: locked.map { $0 ? "lock.fill" : "lock.open.fill" } ?? "questionmark.circle")
            .font(.caption.weight(.semibold))
            .foregroundStyle(locked == nil ? Color.secondary : (locked == true ? Color.primary : Color.orange))
            .padding(.horizontal, 13).padding(.vertical, 6).vehicleGlass(radius: 18)
            .accessibilityLabel(VehicleText.state(locked, yes: "车辆已闭锁", no: "车辆已解锁"))
            .accessibilityValue(locked == nil ? "车锁状态未知" : "")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button { panel = .location } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "mappin.and.ellipse").foregroundStyle(.blue)
                        Text(VehicleLocationDetailsView.address(screen, identity: identity))
                            .font(.caption.weight(.semibold)).lineLimit(2)
                        Image(systemName: "chevron.right").font(.caption2.bold()).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).privacySensitive().disabled(!model.available)
                .accessibilityHint("查看车辆位置、上报时间与车锁状态")
                .accessibilityIdentifier("vehicle.location")
                Button {
                    retry += 1
                    model.refresh()
                } label: {
                    HStack(spacing: 5) {
                        let captured = screen.snapshot?.capturedAtMs ?? screen.projection?.sampleAtMs
                        Text("上报 \(VehicleText.reportTime(captured))")
                            .font(.caption2).monospacedDigit().lineLimit(2)
                        Image(systemName: "arrow.clockwise").font(.subheadline.weight(.semibold))
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .disabled(!model.available).accessibilityLabel("刷新车况、停车信息和地图")
                .accessibilityValue(VehicleText.time(screen.snapshot?.capturedAtMs ?? screen.projection?.sampleAtMs))
            }
            VehicleHeading(screen: screen, error: model.refreshError, showMileage: true)
        }
        .padding(.horizontal, 13).padding(.bottom, 11).vehicleGlass(radius: 22)
    }
}

struct VehicleParkingButton: View {
    let parking: VehicleParking
    @Binding var panel: VehicleView.Panel?

    func open() { panel = .parking }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Image(systemName: "parkingsign.square.fill").font(.title3).foregroundStyle(.blue)
                Text(parking.title).font(.subheadline.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).frame(minHeight: 44).vehicleGlass(radius: 24)
        }
        .buttonStyle(.plain).privacySensitive()
        .accessibilityLabel(parking.info?.parkingLabel.map { "\($0)，查看停车照片" } ?? "查看停车照片")
        .accessibilityIdentifier("vehicle.parking")
    }
}

private struct VehicleStage: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct RefreshButton: ToolbarContent {
    let model: AppModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button("刷新车况", systemImage: "arrow.clockwise", action: model.refresh)
                .disabled(!model.available)
        }
    }
}
