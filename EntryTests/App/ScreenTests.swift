import GWMCore
import GWMKit
import SwiftUI
import UIKit
import XCTest
@testable import GwmIbeacon

final class ScreenTests: XCTestCase {
    @MainActor
    func testLocalScreensRenderWithoutCommands() async throws {
        let stub = EntryStub()
        let owner = stub.owner
        let stamp = Int64(Date().timeIntervalSince1970 * 1_000)
        let summary = VehicleSummary(vin: try XCTUnwrap(owner.vin), isDefault: true,
                                     licenseNumber: "示例 · 2026", modelName: "WEY 蓝山")
        let sample = VehicleSnapshot(capturedAtMs: stamp, mileageKm: 36900, evRangeKm: 126,
            fuelLiters: 11, batteryPercent: 70, cabinTemperatureC: 17, locked: true,
            trunkOpen: false, sentinelOn: false, windowsClosed: true,
            tires: .init(leftFrontKPa: 242, rightFrontKPa: 240, leftRearKPa: 244,
                         rightRearKPa: 246, leftFrontC: 24, rightFrontC: 24, leftRearC: 23, rightRearC: 22,
                         allNormal: true))
        var card = WidgetProjection(version: 1, sampleAtMs: stamp, generatedAtMs: stamp, identity: owner,
            evRangeKm: 126, fuelLiters: 11, batteryPercent: 70, tireNormal: true, windowsClosed: true,
            address: "示例公园 · 地下停车场", locked: true, trunkOpen: false, sentinelOn: false)
        card.trunkSampleAtMs = stamp
        card.sentinelSampleAtMs = stamp
        let screen = VehicleScreen(session: .ready(owner), phone: "138****00", summary: summary,
                                   snapshot: sample, projection: card)
        stub.local = .init(session: .signedOut)
        let model = stub.launch()
        defer { model.setForeground(false) }
        await waitForEntry { model.available }
        XCTAssertEqual(model.session, .signedOut)
        try await capture(RootView(model: model), "login")
        try await capture(RootView(model: model).dynamicTypeSize(.xxLarge), "login-small", width: 320, height: 640)
        stub.local = screen
        model.restore()
        await waitForEntry { model.available && model.identity == owner }
        try await capture(RootView(model: model), "vehicle")
        model.selectTab(.control)
        try await capture(RootView(model: model), "control")
        try await capture(NavigationStack {
            ControlView(model: model, screen: screen, identity: owner, frontOnly: true, expanded: false)
        }, "front-seats", height: 1120)
        try await capture(NavigationStack {
            ControlView(model: model, screen: screen, identity: owner, frontOnly: false, expanded: true)
        }, "surround", height: 1480, dark: true)
        model.selectTab(.settings)
        try await capture(RootView(model: model), "settings", dark: true)
        try await capture(NavigationStack {
            WidgetSettingsView(model: model, screen: screen, identity: owner)
        }, "widget-settings")
        try await capture(CarKeyWidgetView(entry: .preview(at: .now)), "widget", width: 348, height: 166)
        XCTAssertEqual(stub.commands, 0)
        XCTAssertEqual(stub.sms, 0)
    }

    @MainActor
    private func capture<V: View>(_ view: V, _ name: String, width: CGFloat = 393, height: CGFloat = 852,
                                  dark: Bool = false) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        let host = UIHostingController(rootView: view.environment(\.locale, Locale(identifier: "zh_CN"))
            .environment(\.colorScheme, dark ? .dark : .light).frame(width: width, height: height))
        let container = UIViewController()
        window.rootViewController = container
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        container.addChild(host)
        container.view.addSubview(host.view)
        host.view.frame = frame
        host.didMove(toParent: container)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(260))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: frame, format: format).image { _ in
            host.view.drawHierarchy(in: frame, afterScreenUpdates: true)
        }
        let data = try XCTUnwrap(image.pngData())
        XCTAssertGreaterThan(data.count, 1_000, name)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = "screen-" + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
