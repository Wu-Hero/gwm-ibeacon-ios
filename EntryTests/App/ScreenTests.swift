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

private actor CheckinScreenTransport: HTTPTransporting {
    private var calls = 0

    func count() -> Int { calls }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        calls += 1
        let body: String
        switch request.url?.lastPathComponent {
        case "info": body = #"{"code":0,"data":{"todayIsSuccessSign":0}}"#
        case "sureNew": body = #"{"code":0,"data":{"signId":"screen-sign"}}"#
        default: throw CancellationError()
        }
        let url = request.url ?? URL(string: "https://example.invalid")!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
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
    private func makeScreenCheckin() async throws -> (CheckinController, CheckinScreenTransport) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("screen-checkin-\(UUID().uuidString)", isDirectory: true)
        let layout = StorageLayout(root: root, isStandalone: true)
        try layout.ensureDirectory(root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let session = SessionFile(status: .active, ssoId: "screen-checkin", accessToken: "at",
                                  gToken: "gt", deviceId: "dev",
                                  updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000))
        try AtomicJSONStore(layout: layout).save(session, to: SessionStore.fileName)
        let transport = CheckinScreenTransport()
        let controller = CheckinController(service: CheckinService(layout: layout, transport: transport))
        await controller.signNow()
        return (controller, transport)
    }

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
        let beforeSelection = await transport.requests
        XCTAssertFalse(beforeSelection.contains("parkingInfoV2"))
        let car = try XCTUnwrap(list.vehicles.first)
        model.choose(car, from: list)
        try await waitForScreen { model.available && model.screen?.snapshot?.batteryPercent == 71 }
        let owner = try XCTUnwrap(model.identity)
        XCTAssertEqual(owner.vin, car.vin)
        XCTAssertEqual(model.screen?.summary, car)
        XCTAssertEqual(model.tab, .vehicle)
        XCTAssertEqual(model.screen?.projection?.locked, true)
        try await capture(RootView(model: model), "vehicle-numbered", ready: { model.parking.title == "B1-32" })
        try await waitForScreen { model.parking.title == "B1-32" }
        let beforeParking = await transport.requests
        XCTAssertEqual(beforeParking.filter { $0 == "parkingInfoV2" }.count, 1)
        try await capture(ParkingPhotosView(model: model, identity: owner), "parking")
        model.selectTab(.settings)
        let (checkin, checkinTransport) = try await makeScreenCheckin()
        try await capture(RootView(model: model, checkin: checkin), "settings-connected")
        let beforeCheckinRender = await checkinTransport.count()
        try await capture(NavigationStack { CheckinSettingsView(checkin: checkin) }, "checkin-settings")
        let afterCheckinRender = await checkinTransport.count()
        XCTAssertEqual(beforeCheckinRender, afterCheckinRender)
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
    func testParkingRefreshSharesWorkAndClearsAnOldNumber() async throws {
        let stub = EntryStub()
        let owner = stub.owner
        var now = Date(timeIntervalSince1970: 1_760_000_000)
        stub.clock = { now }
        var calls = 0
        stub.parkingQuery = { identity in
            XCTAssertEqual(identity, owner)
            calls += 1
            if calls == 3 { throw URLError(.notConnectedToInternet) }
            let lot: JSONValue = calls == 2 ? .null : .string(" A-0150 ")
            return try ParkingService.parse(.object(["parkingLot": lot]), vin: XCTUnwrap(identity.vin))
        }
        let model = stub.launch()
        defer { model.setForeground(false) }
        await waitForEntry { model.available && !stub.handlers.isEmpty }
        XCTAssertEqual(model.parking.title, "停车照片")
        model.loadParking(for: owner)
        model.loadParking(for: owner, force: true)
        await waitForEntry { !model.parking.loading }
        XCTAssertEqual(model.parking.title, "A-0150")
        for n in 2...6 { stub.handlers.first?(.updated(stub.screen(revision: n))) }
        now.addTimeInterval(179)
        model.loadParking(for: owner)
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(model.parking.loading)
        model.loadParking(for: owner, force: true)
        await waitForEntry { !model.parking.loading }
        XCTAssertEqual(model.parking.title, "停车照片")
        now.addTimeInterval(180)
        model.loadParking(for: owner)
        await waitForEntry { model.parking.failed }
        XCTAssertNil(model.refreshError)
        now.addTimeInterval(59)
        model.loadParking(for: owner)
        XCTAssertFalse(model.parking.loading)
        now.addTimeInterval(1)
        model.loadParking(for: owner)
        await waitForEntry { model.parking.title == "A-0150" }
        XCTAssertEqual(calls, 4)
        XCTAssertEqual(stub.commands, 0)
        model.signOut()
        await waitForEntry { model.available }
        XCTAssertEqual(model.parking.title, "停车照片")
    }

    @MainActor
    func testParkingButtonAlwaysOpensThePhotoSheet() async throws {
        let stub = EntryStub()
        let model = stub.launch()
        defer { model.setForeground(false) }
        await waitForEntry { model.available }
        var panel: VehicleView.Panel?
        let button = VehicleParkingButton(parking: model.parking, panel: Binding(get: { panel }, set: { panel = $0 }))
        for (lot, expected) in [("车位 A-0150", "车位 A-0150"), ("--", "停车照片")] {
            stub.parkingQuery = { owner in
                try ParkingService.parse(.object(["parkingLot": .string(lot)]), vin: XCTUnwrap(owner.vin))
            }
            model.loadParking(for: stub.owner, force: true)
            await waitForEntry { !model.parking.loading }
            XCTAssertEqual(model.parking.title, expected)
            XCTAssertEqual(model.parking.info?.parkingLabel, lot == "--" ? nil : expected)
            panel = nil
            button.open()
            XCTAssertEqual(panel, .parking)
        }
        XCTAssertEqual(stub.photoDownloads, 0)
    }

    @MainActor
    func testLateParkingResponseCannotCrossIdentity() async throws {
        let stub = EntryStub()
        let first = stub.owner
        var resume: CheckedContinuation<Void, Never>?
        var returned = false
        stub.parkingQuery = { identity in
            await withCheckedContinuation { resume = $0 }
            returned = true
            return try ParkingService.parse(.object(["parkingLot": .string("old")]), vin: XCTUnwrap(identity.vin))
        }
        let model = stub.launch()
        defer { model.setForeground(false) }
        await waitForEntry { model.available }
        model.loadParking(for: first)
        await waitForEntry { resume != nil }
        stub.owner.identityEpoch = "next"
        stub.local = stub.screen()
        model.restore()
        await waitForEntry { model.available && model.identity == stub.owner }
        resume?.resume()
        await waitForEntry { returned }
        XCTAssertEqual(model.parking.title, "停车照片")
        XCTAssertNil(model.parking.info)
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
                         allNormal: true), latitude: 25, longitude: 40, fuelRangeKm: 136, fuelMileageKm: 6484)
        var card = WidgetProjection(version: 1, sampleAtMs: stamp, generatedAtMs: stamp, identity: owner,
            rangeKm: 262, evRangeKm: 126, fuelLiters: 11, batteryPercent: 70, tireNormal: true, windowsClosed: true,
            address: "示例公园 · 地下停车场", locked: true, trunkOpen: false, sentinelOn: false, fuelRangeKm: 136)
        card.addressLocale = WidgetProjection.addressMarker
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
        stub.parkingQuery = { current in
            let attrs: JSONValue = .object(["images": .array([.string("https://example.invalid/parking")])])
            return try ParkingService.parse(attrs, vin: XCTUnwrap(current.vin))
        }
        stub.local = screen
        model.restore()
        await waitForEntry { model.available && model.identity == owner }
        var canvas: VehicleMapViewport?
        let vehicle = RootView(model: model, mapLayer: { _, viewport, _ in
            canvas = viewport
            return AnyView(ZStack {
                Color.teal.opacity(0.23)
                Image(systemName: "car.fill").font(.title).foregroundStyle(.white)
                    .padding(12).background(.blue, in: Circle())
                    .position(x: viewport.size.width / 2, y: viewport.focusY)
            })
        })
        try await capture(vehicle, "vehicle", ready: { model.parking.info != nil && canvas != nil })
        let full = try XCTUnwrap(canvas)
        XCTAssertEqual(full.size.width, 393, accuracy: 1)
        XCTAssertEqual(full.size.height, 852, accuracy: 1, "The tab bar must overlay the map")
        XCTAssertGreaterThan(full.focusY, 100)
        XCTAssertLessThan(full.focusY, full.size.height - 100)
        XCTAssertEqual(model.parking.title, "停车照片")
        XCTAssertEqual(stub.photoDownloads, 0)
        try await capture(ParkingPhotosView(model: model, identity: owner), "parking-no-number",
                          ready: { stub.photoDownloads > 0 })
        XCTAssertEqual(stub.photoDownloads, 1)
        var alert = sample
        alert.locked = false
        alert.windowsClosed = false
        alert.trunkOpen = true
        alert.sentinelOn = true
        alert.tires?.allNormal = false
        let alertControls = VehicleActiveControls.resolve(
            locked: alert.locked, windowsClosed: alert.windowsClosed, trunkOpen: alert.trunkOpen,
            engineRunning: nil, sentinelOn: alert.sentinelOn, comfort: nil)
        XCTAssertEqual(alertControls, [.init(kind: .lock), .init(kind: .windows),
                                       .init(kind: .trunk), .init(kind: .sentinel)])
        try await capture(ScrollView {
            VehicleMetrics(snapshot: alert, activeControls: alertControls)
                .padding(.horizontal, 14).padding(.vertical, 8)
        }, "vehicle-alert", height: 430)
        let normalControls = VehicleActiveControls.resolve(
            locked: sample.locked, windowsClosed: sample.windowsClosed, trunkOpen: sample.trunkOpen,
            engineRunning: false, sentinelOn: sample.sentinelOn, comfort: nil)
        XCTAssertTrue(normalControls.isEmpty)
        try await capture(ScrollView {
            VehicleMetrics(snapshot: sample, activeControls: normalControls)
                .padding(.horizontal, 14).padding(.vertical, 8)
        }, "vehicle-normal", height: 430)
        var busy = VehicleComfort()
        busy[.airConditioner] = true
        busy[.cabinClean] = true
        busy[.purifier] = true
        busy[.frontDefrost] = true
        busy[.rearDefrost] = true
        busy[.steeringHeat] = true
        for corner in VehicleCorner.allCases {
            busy[corner, .heat] = .high
            busy[corner, .ventilate] = .low
            busy[windowOpen: corner] = true
        }
        let busyControls = VehicleActiveControls.resolve(
            locked: false, windowsClosed: false, trunkOpen: true, engineRunning: true,
            sentinelOn: true, comfort: busy)
        XCTAssertEqual(busyControls.count, 5 + 5 + 1 + 8 + 4)
        try await capture(ScrollView {
            VehicleMetrics(snapshot: alert, activeControls: busyControls)
                .padding(.horizontal, 14).padding(.vertical, 8)
        }, "vehicle-active-many", height: 520)
        try await capture(ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 4), spacing: 7) {
                TireCard(title: "左前", kPa: 242, degrees: -4.5, normal: true)
                TireCard(title: "右前", kPa: 240, degrees: 23.5, normal: true)
                TireCard(title: "左后", kPa: nil, degrees: nil, normal: nil)
                TireCard(title: "右后", kPa: 260, degrees: 22, normal: false)
            }
            .padding(.horizontal, 14)
        }, "tire-compact", height: 104)
        try await capture(
            ZStack {
                WidgetGlassBackground(reduceTransparency: true)
                CarKeyWidgetView(entry: .preview(at: .now)).cardContent
            },
            "widget-opaque", width: 348, height: 166, widget: true
        )
        model.selectTab(.control)
        try await capture(RootView(model: model), "control")
        try await capture(RootView(model: model), "control-dark", dark: true)
        try await capture(NavigationStack {
            ControlView(model: model, screen: screen, identity: owner, expanded: true)
        }, "surround", height: 1480, dark: true)
        model.selectTab(.settings)
        let (checkin, _) = try await makeScreenCheckin()
        try await capture(RootView(model: model, checkin: checkin), "settings", dark: true)
        try await capture(NavigationStack {
            WidgetSettingsView(model: model, screen: screen, identity: owner)
        }, "widget-settings")
        try await capture(CarKeyWidgetView(entry: .preview(at: .now)), "widget", width: 348, height: 166, widget: true)
        XCTAssertEqual(stub.commands, 0)
        XCTAssertEqual(stub.sms, 0)
    }

    @MainActor
    func testRetainedVehicleControlAndWidgetScreensWithoutCommands() async throws {
        let stub = EntryStub()
        let owner = stub.owner
        let now = Date()
        stub.clock = { now }
        let stamp = Int64(now.timeIntervalSince1970 * 1_000)
        let parked = stamp - 86_400_000
        let summary = VehicleSummary(vin: try XCTUnwrap(owner.vin), isDefault: true,
                                     licenseNumber: "示例 · 2026", modelName: "WEY 蓝山")
        var ledger = CommandLedger(identity: owner)
        let model = stub.launch()
        defer { model.setForeground(false) }
        try await waitForScreen { model.available && model.identity == owner }

        let explicit: [VehicleCommand] = [.unlock, .lock, .find]
        let all = explicit + [.closeTrunk, .disableSentinel]
        @MainActor
        func render(_ name: String, expected: [VehicleCommand], dark: Bool = false,
                    large: Bool = false) async throws {
            ledger.version += 1
            let projection = ProjectionBuilder.build(ledger, nowMs: stamp)
            let screen = VehicleScreen(session: .ready(owner), summary: summary, snapshot: ledger.snapshot,
                                       projection: projection, revision: ledger.version)
            stub.local = screen
            model.selectTab(.vehicle)
            model.restore()
            try await waitForScreen { model.available && model.screen == screen }
            let fetched = VehicleText.fetchLabel(screen)
            if let sample = projection?.sampleAtMs {
                XCTAssertGreaterThan(sample, 0)
                XCTAssertEqual(fetched != "—" && fetched != "暂无车况", projection?.lastFetchAtMs != nil)
                XCTAssertFalse(fetched.contains("上报"))
            } else {
                XCTAssertEqual(fetched, "暂无车况")
            }
            XCTAssertEqual(VehicleText.refreshIssue(screen, error: nil) != nil, name == "failed")
            let size: DynamicTypeSize = large ? .xxLarge : .large
            let root = RootView(model: model, mapLayer: { _, _, _ in AnyView(Color.clear) }).dynamicTypeSize(size)
            try await capture(root, "vehicle-" + name, height: large ? 1280 : 900, dark: dark)
            model.selectTab(.control)
            try await capture(root, "control-" + name, height: large ? 1680 : 1080, dark: dark)

            // Use inert bindings and the real display policy. Never invoke a provider or an intent.
            let preview = WidgetSnapshot.preview(screen, for: owner, artwork: nil, at: now)
            XCTAssertTrue(preview.actions.isEmpty)
            let card = try XCTUnwrap(preview.projection)
            let actions = VehicleActionPolicy.widgetCommands.filter {
                VehicleActionPolicy.allowed($0, in: card, at: now, source: .widget)
            }.map { WidgetAction(command: $0, binding: "screen-fixture", id: UUID()) }
            let snapshot = WidgetSnapshot(state: preview.state, projection: card, actions: actions)
            let entry = CarKeyEntry(snapshot: snapshot, at: now)
            guard case let .vehicle(vehicle) = entry.content else { return XCTFail("Missing card for \(name)") }
            XCTAssertEqual(vehicle.controls.count, 5)
            XCTAssertEqual(vehicle.status, preview.statusText)
            XCTAssertEqual(vehicle.fetchLabel, card.fetchLabel)
            XCTAssertEqual(vehicle.controls.compactMap { $0.action?.command }, expected, name)
            try await capture(CarKeyWidgetView(entry: entry).dynamicTypeSize(size), "widget-" + name,
                              width: 348, height: 166, dark: dark, widget: true)
        }

        try await render("first", expected: explicit)
        ProjectionBuilder.merge(.init(capturedAtMs: parked - 1_000, batteryPercent: 71),
                                into: &ledger, identity: owner, nowMs: stamp)
        try await render("unknown", expected: explicit, dark: true)

        var comfort = VehicleComfort()
        comfort[.airConditioner] = true
        comfort[.cabinClean] = false
        comfort[.purifier] = true
        comfort[.steeringHeat] = false
        comfort[.frontDefrost] = false
        comfort[.rearDefrost] = true
        comfort[.leftFront, .heat] = .medium
        comfort[.leftFront, .ventilate] = .off
        comfort[windowOpen: .leftFront] = true
        comfort[windowOpen: .rightBack] = false
        let sample = VehicleSnapshot(capturedAtMs: parked, mileageKm: 36900, evRangeKm: 126,
            fuelLiters: 11, batteryPercent: 70, cabinTemperatureC: 17, locked: true,
            trunkOpen: true, sentinelOn: true, windowsClosed: false,
            tires: .init(leftFrontKPa: 242, rightFrontKPa: 240, leftRearKPa: 244, rightRearKPa: 246,
                         allNormal: true), comfort: comfort, fuelRangeKm: 136, engineRunning: false)
        ProjectionBuilder.merge(sample, into: &ledger, identity: owner, nowMs: stamp)
        try await render("parked", expected: all, dark: true, large: true)
        ledger.refreshFailed = true
        try await render("failed", expected: all)
        XCTAssertEqual(model.screen?.projection?.refreshFailed, true)
        ProjectionBuilder.merge(sample, into: &ledger, identity: owner, nowMs: stamp)
        try await render("recovered", expected: all)
        XCTAssertNotEqual(model.screen?.projection?.refreshFailed, true)
        XCTAssertEqual(model.screen?.projection?.sampleAtMs, parked)
        XCTAssertEqual(model.screen?.projection?.stale, true)

        ProjectionBuilder.merge(.init(capturedAtMs: stamp, batteryPercent: 69),
                                into: &ledger, identity: owner, nowMs: stamp)
        try await render("partial", expected: all, large: true)
        let partial = try XCTUnwrap(model.screen)
        XCTAssertEqual(partial.projection?.hasRetainedMetrics, true)
        XCTAssertEqual(partial.projection?.hasRetainedControls, true)
        let fetched = VehicleText.fetchLabel(partial)
        XCTAssertNotNil(fetched.range(of: #"^\d{2}/\d{2} \d{2}:\d{2}$"#, options: .regularExpression))
        XCTAssertFalse(fetched.contains("上报"))
        XCTAssertEqual(VehicleText.fetchLabel(partial), fetched)

        var target = CommandLedgerEntry(id: "fixture", resource: .sentinelOn,
            command: VehicleCommand.disableSentinel.rawValue, phase: .accepted,
            target: .init(sentinelOn: false), createdAtMs: stamp)
        target.identity = owner
        target.source = .app
        target.sentAtMs = stamp
        target.receiptAtMs = stamp
        target.deadlineMs = stamp + 60_000
        ledger.entries = [target]
        try await render("target", expected: explicit + [.closeTrunk, .enableSentinel], dark: true)
        XCTAssertEqual(model.screen?.projection?.sentinelControl?.optimisticValue, false)
        XCTAssertEqual(stub.commands, 0)
        XCTAssertEqual(stub.manualReads, 0)
    }

    @MainActor
    private func capture<V: View>(_ view: V, _ name: String, width: CGFloat = 393, height: CGFloat = 852,
                                  dark: Bool = false, widget: Bool = false,
                                  ready: (@MainActor () -> Bool)? = nil) async throws {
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
        if let ready { try await waitForScreen(ready) }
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
