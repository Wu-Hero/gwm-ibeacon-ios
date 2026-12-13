import GWMCore
@testable import GWMKit
import SwiftUI
import UIKit
import XCTest
@testable import GwmIbeacon

private struct OfflineScreenTransport: HTTPTransporting {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        XCTFail("Unconfigured startup must not use the network")
        throw CancellationError()
    }
}

/// Only the transport is replaced. The app still restores, logs in, selects a vehicle and polls normally.
private actor FirstLaunchTransport: HTTPTransporting {
    private(set) var requests: [String] = []

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let route = url.lastPathComponent
        requests.append(route)
        let body: String
        switch route {
        case "send":
            body = #"{"code":0}"#
        case "sms-login":
            let account = #"{"userId":"screen-test","ssoToken":"fixture","beanId":"sample","gToken":"sample"}"#
            let response = try GAEnvelope.encrypt(account, password: "fixture", salt: Data(repeating: 1, count: 8))
            body = #"{"code":0,"data":"\#(response)"}"#
        case "loginSSOAccount":
            body = #"{"code":0,"data":{"accessToken":"fixture-access"}}"#
        case "query-vehicle-list":
            body = """
            {"code":0,"data":{"acquireVehiclesList":[
              {"vin":"ABC12345678901234","commonModelName":"WEY 蓝山","licenseNumber":"示例 · 2026"},
              {"vin":"XYZ12345678905678","commonModelName":"WEY 高山","licenseNumber":"示例 · 2025"}]}}
            """
        case "getLastStatus":
            let stamp = Int64(Date().timeIntervalSince1970 * 1_000)
            body = #"{"code":0,"data":{"acquisitionTime":\#(stamp),"powerBatteryPercent":71,"mainDrveDoorLockSts":0}}"#
        case "parkingInfoV2":
            body = #"{"code":0,"data":{"parkingLot":"B1-32","images":[]}}"#
        default:
            XCTFail("Unexpected request during read-only screen tests")
            throw CancellationError()
        }
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (Data(body.utf8), response)
    }
}

final class ScreenTests: XCTestCase {
    @MainActor
    func testUnconfiguredLoginUsesApplicationBootstrap() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let layout = StorageLayout(root: root, isStandalone: true)
        try layout.ensureDirectory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = try RuntimeConfiguration(["GWMGroupID": "group.test"])
        let access = try await AppBootstrap.application(config: config, db: AtomicJSONStore(layout: layout),
                                                        transport: OfflineScreenTransport())
        let model = AppModel(bootstrap: { AppServices.connected(access) },
                             widgets: WidgetUpdates { XCTFail("Standalone startup must not reload widgets") })
        model.setForeground(true)
        defer { model.setForeground(false) }
        await waitForEntry { model.available }
        XCTAssertEqual(model.session, .signedOut)
        XCTAssertTrue(model.isStandalone)
        XCTAssertFalse(model.canRequestCode)
        XCTAssertFalse(model.canLogin)
        XCTAssertNotNil(model.loginIssue)
        try await capture(RootView(model: model), "login-unconfigured")
    }

    @MainActor
    func testFirstLoginSelectRefreshAndSignOutWithIsolatedServices() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let layout = StorageLayout(root: root, isStandalone: true)
        try layout.ensureDirectory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = FirstLaunchTransport()
        let config = try RuntimeConfiguration([
            "GWMGroupID": "group.test", "GWMBusinessKey": "fixture", "GWMBusinessSecret": "fixture",
            "GWMAccountSecret32": String(repeating: "a", count: 32),
            "GWMAccountSecret36": String(repeating: "b", count: 36), "GWMAccountPassword": "fixture",
            "GWMDeviceToken": "fixture", "GWMControlCredential": "fixture"
        ])
        let access = try await AppBootstrap.application(config: config, db: AtomicJSONStore(layout: layout),
                                                        transport: transport)
        let model = AppModel(bootstrap: { AppServices.connected(access) },
                             widgets: WidgetUpdates { XCTFail("Standalone mode must not reload widgets") })
        model.setForeground(true)
        defer { model.setForeground(false) }
        try await waitForScreen { model.available }
        XCTAssertEqual(model.session, .signedOut)
        XCTAssertTrue(model.canRequestCode && model.canLogin && model.canControl)
        XCTAssertNil(model.loginIssue)
        let initialRequests = await transport.requests
        XCTAssertTrue(initialRequests.isEmpty)
        model.requestCode(phone: "13800000000")
        try await waitForScreen { model.available }
        XCTAssertNil(model.accountError)
        model.login(phone: "13800000000", code: "123456")
        try await waitForScreen { model.available }
        XCTAssertNil(model.accountError)
        XCTAssertEqual(model.session, .needsVehicle)
        let list = try XCTUnwrap(model.choices)
        XCTAssertEqual(list.vehicles.count, 2)
        XCTAssertNil(list.selected)
        try await capture(RootView(model: model), "vehicle-picker")
        let car = try XCTUnwrap(list.vehicles.first)
        model.choose(car, from: list)
        try await waitForScreen { model.available && model.screen?.snapshot?.batteryPercent == 71 }
        let owner = try XCTUnwrap(model.identity)
        XCTAssertEqual(owner.vin, car.vin)
        XCTAssertEqual(model.screen?.summary, car)
        XCTAssertEqual(model.tab, .vehicle)
        XCTAssertEqual(model.screen?.projection?.locked, true)
        let beforeParking = await transport.requests
        XCTAssertFalse(beforeParking.contains("parkingInfoV2"))
        try await capture(ParkingPhotosView(model: model, identity: owner), "parking")
        model.selectTab(.settings)
        try await capture(RootView(model: model), "settings-connected")
        try await capture(NavigationStack { ArtworkSettingsView(model: model, identity: owner) }, "artwork")
        try await capture(NavigationStack { HistoryView(model: model, identity: owner) }, "history")
        try await capture(NavigationStack { DiagnosticsView(model: model, identity: owner) }, "diagnostics")
        model.signOut()
        try await waitForScreen { model.available }
        XCTAssertEqual(model.session, .signedOut)
        XCTAssertNil(model.screen)
        XCTAssertNil(model.choices)
        let restored = try await access.observations.current()
        XCTAssertEqual(restored.session, .signedOut)
        let requests = await transport.requests
        for route in ["send", "sms-login", "loginSSOAccount", "query-vehicle-list", "parkingInfoV2"] {
            XCTAssertEqual(requests.filter { $0 == route }.count, 1, route)
        }
        XCTAssertTrue(requests.contains("getLastStatus"))
    }

    @MainActor
    private func waitForScreen(_ ready: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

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
        var positioned = sample
        positioned.latitude = 25
        positioned.longitude = 40
        positioned.sampleTimesMs = ["position": stamp - 60_000]
        let located = VehicleScreen(session: .ready(owner), summary: summary, snapshot: positioned, projection: card)
        try await capture(VehicleLocationDetailsView(screen: located, identity: owner), "location", height: 530)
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
        try await capture(CarKeyWidgetView(entry: .preview(at: .now)), "widget", width: 348, height: 166, widget: true)
        XCTAssertEqual(stub.commands, 0)
        XCTAssertEqual(stub.sms, 0)
    }

    @MainActor
    private func capture<V: View>(_ view: V, _ name: String, width: CGFloat = 393, height: CGFloat = 852,
                                  dark: Bool = false, widget: Bool = false) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        let host = UIHostingController(rootView: view.environment(\.locale, Locale(identifier: "zh_CN"))
            .environment(\.colorScheme, dark ? .dark : .light))
        if widget { host.safeAreaRegions = [] }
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
