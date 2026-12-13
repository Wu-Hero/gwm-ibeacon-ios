import GWMCore
import GWMKit
import SwiftUI

struct VehicleView: View {
    let model: AppModel
    let screen: VehicleScreen
    let identity: ProjectionIdentity
    @State private var showingParking = false
    @State private var retry = 0
    @ScaledMetric(relativeTo: .body) private var stageHeight = 168.0
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { window in
            ScrollView {
                VStack(spacing: 10) {
                    header
                    VehicleMetrics(snapshot: screen.snapshot)
                    Color.clear
                        .frame(minHeight: stageHeight, maxHeight: .infinity)
                        .anchorPreference(key: VehicleStage.self, value: .bounds) { $0 }
                    Button { showingParking = true } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "parkingsign.square.fill").font(.title3).foregroundStyle(.blue)
                            Text("停车照片").font(.subheadline.weight(.semibold))
                            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 16).frame(minHeight: 44).vehicleGlass(radius: 24)
                    }
                    .buttonStyle(.plain).disabled(!model.available)
                    QuickControls(model: model, screen: screen, identity: identity)
                }
                .frame(maxWidth: 680, minHeight: window.size.height + window.safeAreaInsets.top - topPad(window) - footer)
                .padding(.top, topPad(window)).padding(.bottom, footer)
                .padding(.horizontal, 14).frame(maxWidth: .infinity)
                .backgroundPreferenceValue(VehicleStage.self) { anchor in
                    GeometryReader { canvas in
                        if let anchor {
                            let stage = canvas[anchor]
                            if let place = VehiclePlace(screen), place.identity.matches(identity) {
                                let viewport = VehicleMapViewport(place: place, size: canvas.size,
                                                                  focusY: stage.midY, dark: scheme == .dark)
                                VehicleMapSurface(model: model, viewport: viewport, retry: retry)
                            } else {
                                Label("暂无车辆坐标", systemImage: "location.slash")
                                    .font(.callout).foregroundStyle(.secondary).padding(14).vehicleGlass(radius: 18)
                                    .frame(width: stage.width, height: stage.height)
                                    .position(x: stage.midX, y: stage.midY)
                            }
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize).scrollIndicators(.hidden)
            .ignoresSafeArea(.container, edges: .top)
        }
        .background(LinearGradient(colors: [.blue.opacity(0.12), .clear, .teal.opacity(0.12)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea())
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showingParking) {
            ParkingPhotosView(model: model, identity: identity)
                .presentationDragIndicator(.visible)
        }
        .onChange(of: identity) { showingParking = false }
    }

    // The scrollable content ends above the tab bar. Reserve the entire native attribution strip.
    private var footer: CGFloat { VehiclePlace(screen) == nil ? 12 : 40 }
    private func topPad(_ window: GeometryProxy) -> CGFloat { window.safeAreaInsets.top + 8 }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Label(VehicleText.value(screen.projection?.address), systemImage: "mappin.and.ellipse")
                        .font(.subheadline.weight(.semibold)).privacySensitive()
                        .accessibilityLabel("车辆地址 \(VehicleText.value(screen.projection?.address))")
                        .fixedSize(horizontal: false, vertical: true)
                    let captured = screen.snapshot?.capturedAtMs ?? screen.projection?.sampleAtMs
                    Text("采样 \(VehicleText.time(captured))")
                    if let position = VehiclePlace.sampleTime(in: screen), position != captured {
                        Text("位置 \(VehicleText.time(position))")
                    }
                }
                .font(.caption).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    retry += 1
                    model.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise").font(.body.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44).background(.blue.opacity(0.12), in: Circle())
                }
                .disabled(!model.available).accessibilityLabel("刷新车况和地图")
            }
            Divider()
            VehicleHeading(screen: screen, error: model.refreshError, showMileage: true)
        }
        .padding(14).vehicleGlass(radius: 24)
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
