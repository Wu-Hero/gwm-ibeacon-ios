import GWMCore
import GWMKit
import MapKit
import UIKit
import XCTest
@testable import GwmIbeacon

final class VehicleMapTests: XCTestCase {
    private let owner = ProjectionIdentity(vin: "ABC12345678901234", ssoId: "example", identityEpoch: "first")

    private func viewport(_ identity: ProjectionIdentity, lat: Double = 25, lon: Double = 40) throws -> VehicleMapViewport {
        let sample = VehicleSnapshot(latitude: lat, longitude: lon)
        let place = try XCTUnwrap(VehiclePlace(.init(session: .ready(identity), snapshot: sample)))
        return .init(place: place, size: CGSize(width: 320, height: 700), focusY: 400, dark: false)
    }

    @MainActor
    func testSnapshotRequiresSameAccountVehicleEpochExactPositionAndFreshTime() throws {
        let view = try viewport(owner)
        let date = Date(timeIntervalSince1970: 1_760_000_000)
        let image = UIGraphicsImageRenderer(size: view.size).image { context in
            context.fill(CGRect(origin: .zero, size: view.size))
        }
        let cached = VehicleMapSnapshot(viewport: view, image: image, point: CGPoint(x: 160, y: 400), created: date)
        XCTAssertTrue(cached.valid(for: view, at: date.addingTimeInterval(299)))
        XCTAssertFalse(cached.valid(for: view, at: date.addingTimeInterval(300)))
        XCTAssertFalse(cached.valid(for: view, at: date.addingTimeInterval(-1)))
        XCTAssertFalse(cached.valid(for: try viewport(owner, lat: 25.000001), at: date))
        XCTAssertFalse(cached.valid(for: try viewport(owner, lon: 40.000001), at: date))
        var other = owner
        other.identityEpoch = "second"
        XCTAssertFalse(cached.valid(for: try viewport(other), at: date))
        other = owner
        other.ssoId = "different"
        XCTAssertFalse(cached.valid(for: try viewport(other), at: date))
        other = owner
        other.vin = "XYZ12345678901234"
        XCTAssertFalse(cached.valid(for: try viewport(other), at: date))
    }

    func testVisibleMapFocusClampsOverscrollAndMatchesTheCardGap() {
        let stage = CGRect(x: 16, y: 300, width: 358, height: 220)
        XCTAssertEqual(VehicleMapViewport.focus(stage: stage, height: 852), 410)
        XCTAssertEqual(VehicleMapViewport.focus(stage: stage.offsetBy(dx: 0, dy: -500), height: 852), 56)
        XCTAssertEqual(VehicleMapViewport.focus(stage: stage.offsetBy(dx: 0, dy: 500), height: 852), 796)
    }

    func testMapCentersOnGapAndKeepsOriginalPositionSample() throws {
        let view = try viewport(owner)
        let point = MKMapPoint(view.place.mapCoordinate)
        XCTAssertEqual((point.y - view.rect.origin.y) / view.rect.height * view.size.height, view.focusY, accuracy: 0.001)
        var sample = VehicleSnapshot(capturedAtMs: 500, latitude: 25, longitude: 40)
        sample.sampleTimesMs = ["position": 200]
        let screen = VehicleScreen(session: .ready(owner), snapshot: sample)
        XCTAssertEqual(screen.snapshot?.sampleTimesMs?["position"], 200)
        XCTAssertNotNil(VehiclePlace(screen))
        XCTAssertNil(VehiclePlace(.init(session: .signedOut, snapshot: sample)))
        for (lat, lon) in [(0.0, 0.0), (91, 10), (10, -181), (.nan, 30)] {
            let bad = VehicleSnapshot(latitude: lat, longitude: lon)
            XCTAssertNil(VehiclePlace(.init(session: .ready(owner), snapshot: bad)))
        }
    }

    func testLocationDetailsRespectIdentityAndIgnoreUnrelatedRetrievalTime() {
        let now: Int64 = 1_760_000_000_000
        var snapshot = VehicleSnapshot(capturedAtMs: now, latitude: 25, longitude: 40)
        snapshot.sampleTimesMs = ["position": now - 299_999]
        var card = WidgetProjection(version: 1, generatedAtMs: now, identity: owner, address: " 示例公园 ")
        card.addressLocale = WidgetProjection.addressMarker
        let screen = VehicleScreen(session: .ready(owner), snapshot: snapshot, projection: card)
        XCTAssertEqual(VehicleText.address(screen, identity: owner), "示例公园")
        XCTAssertEqual(VehicleText.fetchLabel(screen), "—")
        var mismatch = owner
        mismatch.identityEpoch = "other"
        XCTAssertEqual(VehicleText.address(screen, identity: mismatch), "暂无车辆位置")
        var disabled = snapshot
        disabled.gpsEnabled = false
        let hidden = VehicleScreen(session: .ready(owner), snapshot: disabled, projection: card)
        XCTAssertEqual(VehicleText.address(hidden, identity: owner), "暂无车辆位置")
        let absent = VehicleScreen(session: .ready(owner), snapshot: VehicleSnapshot(capturedAtMs: now), projection: card)
        XCTAssertEqual(VehicleText.address(absent, identity: owner), "暂无车辆位置")
    }

    @MainActor
    func testParkingDecoderRejectsGarbageAndBoundsDecodedPixels() async throws {
        let invalid = await ParkingImageDecoder.shared.decode(Data("invalid".utf8))
        XCTAssertNil(invalid)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 2_000, height: 100)
        let data = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            context.fill(CGRect(origin: .zero, size: size))
        }
        let result = await ParkingImageDecoder.shared.decode(data)
        let photo = try XCTUnwrap(result)
        XCTAssertLessThanOrEqual(photo.width, 1_440)
    }

    func testAddressChangeReloadsWidgetAndMatchesLocalPreviewWithoutChangingFetchMinute() {
        let sample = VehicleSnapshot(capturedAtMs: 500, latitude: 30, longitude: 120)
        var value = WidgetProjection(version: 1, sampleAtMs: 500, generatedAtMs: 600, identity: owner)
        value.hasPosition = false
        let absent = WidgetContent(.init(session: .ready(owner), projection: value))
        value.hasPosition = true
        let pending = VehicleScreen(session: .ready(owner), snapshot: sample, projection: value)
        XCTAssertNotEqual(absent, WidgetContent(pending))
        XCTAssertEqual(VehicleText.address(pending, identity: owner), "地址待更新")
        let preview = WidgetSnapshot.preview(pending, for: owner, artwork: nil, at: .now)
        XCTAssertEqual(preview.projection?.widgetAddress, "地址待更新")
        value.address = "停车场"
        value.addressLocale = WidgetProjection.addressMarker
        let ready = VehicleScreen(session: .ready(owner), snapshot: sample, projection: value)
        XCTAssertNotEqual(WidgetContent(pending), WidgetContent(ready))
        XCTAssertEqual(VehicleText.address(ready, identity: owner), value.widgetAddress)
    }

    @MainActor
    func testExistingEnglishAddressGetsOneChineseLookupAtSameCoordinates() async throws {
        let stub = EntryStub()
        let owner = stub.owner
        let sample = VehicleSnapshot(capturedAtMs: 500, latitude: 25, longitude: 40)
        var card = WidgetProjection(version: 1, generatedAtMs: 500, identity: owner, address: "Old street")
        stub.local = .init(session: .ready(owner), snapshot: sample, projection: card, revision: 1)
        var calls = 0
        stub.geocode = { place in
            XCTAssertEqual(place.locale, "zh-CN")
            calls += 1
            return "  示例公园  "
        }
        stub.savePlace = { [weak stub] text, place in
            XCTAssertEqual(place.identity, owner)
            card.address = text
            card.addressLocale = WidgetProjection.addressMarker
            stub?.local = .init(session: .ready(owner), snapshot: sample, projection: card, revision: 2)
        }
        let model = stub.launch()
        defer { model.setForeground(false) }
        await waitForEntry { model.screen?.revision == 2 && !stub.handlers.isEmpty }
        XCTAssertEqual(model.screen?.projection?.address, "示例公园")
        for _ in 0..<4 { stub.handlers.first?(.updated(stub.local)) }
        await Task.yield()
        XCTAssertEqual(calls, 1)
        var disabled = sample
        disabled.gpsEnabled = false
        XCTAssertNil(VehiclePlace(.init(session: .ready(owner), snapshot: disabled, projection: card)))
    }

    /// Apple's China map data, snapshot, annotation and reverse geocoder share one conversion;
    /// the stored sample keeps the reported WGS-84 value.
    func testMapSnapshotAnnotationAndGeocoderUseGcj02WhileTheSampleKeepsWgs84() throws {
        let inside = try XCTUnwrap(VehiclePlace(.init(
            session: .ready(owner), snapshot: VehicleSnapshot(latitude: 39.908692, longitude: 116.397477))))
        XCTAssertEqual(inside.latitude, 39.908692)
        XCTAssertEqual(inside.longitude, 116.397477)
        XCTAssertEqual(inside.mapCoordinate.latitude, 39.91009549393981, accuracy: 1e-6)
        XCTAssertEqual(inside.mapCoordinate.longitude, 116.40372056710368, accuracy: 1e-6)
        let view = VehicleMapViewport(place: inside, size: CGSize(width: 320, height: 700),
                                      focusY: 400, dark: false)
        XCTAssertEqual(Double(view.rect.midX), MKMapPoint(inside.mapCoordinate).x, accuracy: 0.5)
        XCTAssertGreaterThan(abs(Double(view.rect.midX)
            - MKMapPoint(CLLocationCoordinate2D(latitude: 39.908692, longitude: 116.397477)).x), 1_000)
        XCTAssertEqual(view.place, inside)
        let outside = try XCTUnwrap(VehiclePlace(.init(
            session: .ready(owner), snapshot: VehicleSnapshot(latitude: 35.681236, longitude: 139.767125))))
        XCTAssertEqual(outside.mapCoordinate.latitude, outside.latitude)
        XCTAssertEqual(outside.mapCoordinate.longitude, outside.longitude)
    }

    @MainActor
    func testAddressSavedUnderThePreviousMarkerIsRefreshedOnce() async throws {
        let stub = EntryStub()
        let owner = stub.owner
        let sample = VehicleSnapshot(capturedAtMs: 500, latitude: 39.908692, longitude: 116.397477)
        var card = WidgetProjection(version: 1, generatedAtMs: 500, identity: owner, address: "旧偏移地址")
        card.addressLocale = WidgetProjection.addressLanguage
        stub.local = .init(session: .ready(owner), snapshot: sample, projection: card, revision: 1)
        var calls = 0
        stub.geocode = { place in
            calls += 1
            XCTAssertEqual(place.mapCoordinate.latitude, 39.91009549393981, accuracy: 1e-6)
            XCTAssertEqual(place.mapCoordinate.longitude, 116.40372056710368, accuracy: 1e-6)
            return "示例公园"
        }
        stub.savePlace = { [weak stub] text, place in
            XCTAssertEqual(place.identity, owner)
            card.address = text
            card.addressLocale = WidgetProjection.addressMarker
            stub?.local = .init(session: .ready(owner), snapshot: sample, projection: card, revision: 2)
        }
        let model = stub.launch()
        defer { model.setForeground(false) }
        await waitForEntry { model.screen?.revision == 2 && !stub.handlers.isEmpty }
        XCTAssertEqual(model.screen?.projection?.address, "示例公园")
        for _ in 0..<4 { stub.handlers.first?(.updated(stub.local)) }
        await Task.yield()
        XCTAssertEqual(calls, 1)
    }
}
