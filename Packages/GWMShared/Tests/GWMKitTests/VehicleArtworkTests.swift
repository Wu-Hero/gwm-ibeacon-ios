import CoreGraphics
import Foundation
import GWMCore
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import GWMKit

final class VehicleArtworkTests: ServiceTestCase {
    private var owner: ProjectionIdentity { Fixture.session().vehicleIdentity! }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try store.seed(Fixture.session())
    }

    private func runtime(_ role: AppBootstrap.Role) async throws -> VehicleRuntime {
        let config = try RuntimeConfiguration([
            "GWMGroupID": "fixture", "GWMBusinessKey": Fixture.signing.appKey,
            "GWMBusinessSecret": Fixture.signing.authSecret, "GWMControlCredential": "synthetic"
        ])
        let mock = MockTransport { _ in XCTFail("Artwork never needs network access"); return (500, "") }
        return try await AppBootstrap.prepare(role, config: config, db: store.db, transport: mock, clock: { Fixture.now })
    }

    private func picture(_ type: UTType = .png, red: CGFloat = 1) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1024, height: 512, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: red, green: 0.4, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1024, height: 512))
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
        let metadata: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "TEST-ARTIST"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "TEST-COMMENT"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 20.0, kCGImagePropertyGPSLatitudeRef: "N"]
        ]
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), metadata as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    func testDownsampledPNGStripsOriginalMetadataAndPreservesProportions() async throws {
        let input = try picture(.jpeg)
        XCTAssertNotNil(input.range(of: Data("TEST-ARTIST".utf8)))
        let original = try XCTUnwrap(CGImageSourceCreateWithData(input as CFData, nil))
        let metadata = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(original, 0, nil) as? [CFString: Any])
        let inputExif = try XCTUnwrap(metadata[kCGImagePropertyExifDictionary] as? [CFString: Any])
        XCTAssertNotNil(inputExif[kCGImagePropertyExifUserComment])
        XCTAssertNotNil(metadata[kCGImagePropertyGPSDictionary])
        for kind in [VehicleArtworkKind.vehicle, .marker] {
            let draft = try await VehicleArtwork(input, for: kind)
            XCTAssertNil(draft.data.range(of: Data("TEST-ARTIST".utf8)))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(draft.data as CFData, nil))
            let type = try XCTUnwrap(CGImageSourceGetType(source))
            XCTAssertEqual(type as String, UTType.png.identifier)
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertLessThanOrEqual(image.width, kind == .vehicle ? 512 : 192)
            XCTAssertEqual(image.width, image.height * 2)
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
            XCTAssertNil(draft.data.range(of: Data("TEST-COMMENT".utf8)))
            if let raw = properties[kCGImagePropertyExifDictionary] {
                let exif = try XCTUnwrap(raw as? [CFString: Any])
                let generated: Set<CFString> = [kCGImagePropertyExifColorSpace,
                    kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension]
                XCTAssertTrue(Set(exif.keys).isSubset(of: generated))
            }
        }
    }

    func testRejectsInvalidAndOversizedInputWithoutReplacingSavedImage() async throws {
        let app = try await runtime(.app)
        let input = try picture()
        let draft = try await VehicleArtwork(input, for: .vehicle)
        try await app.saveArtwork(draft, for: owner)
        XCTAssertEqual(VehicleArtwork.byteLimit, 2 * 1024 * 1024)
        let oversized = input + Data(repeating: 0, count: VehicleArtwork.byteLimit + 1 - input.count)
        for bytes in [Data(), Data("<svg/>".utf8), Data(input.prefix(20)), try picture(.tiff), oversized] {
            do {
                _ = try await VehicleArtwork(bytes, for: .vehicle)
                XCTFail("Invalid artwork accepted")
            } catch {
                XCTAssertEqual(error as? VehicleArtworkError, bytes.count > VehicleArtwork.byteLimit ? .tooLarge : .invalidImage)
            }
        }
        let saved = try await app.artwork(.vehicle, for: owner)
        XCTAssertEqual(saved, draft.data)
    }

    func testOwnerFencesAndReturnToTheSameCarAfterRelogin() async throws {
        let app = try await runtime(.app)
        let original = try await VehicleArtwork(picture(), for: .vehicle)
        let replacement = try await VehicleArtwork(picture(red: 0), for: .vehicle)
        try await app.saveArtwork(original, for: owner)
        var otherAccount = Fixture.session(epoch: "other-account")
        otherAccount.ssoId = "other/account"
        for session in [Fixture.session(epoch: "other-car", vin: Fixture.otherVIN), otherAccount] {
            try store.seed(session)
            let other = try XCTUnwrap(session.vehicleIdentity)
            let first = try await app.artwork(.vehicle, for: other)
            XCTAssertNil(first)
            try await app.saveArtwork(replacement, for: other)
        }
        let returned = Fixture.session(epoch: "new-login")
        try store.seed(returned)
        do {
            _ = try await app.artwork(.vehicle, for: owner)
            XCTFail("Old read accepted")
        } catch { XCTAssertEqual(error as? SessionIdentityFailure, .stale) }
        do {
            try await app.saveArtwork(replacement, for: owner)
            XCTFail("Old save accepted")
        } catch { XCTAssertEqual(error as? SessionIdentityFailure, .stale) }
        do {
            try await app.resetArtwork(.vehicle, for: owner)
            XCTFail("Old reset accepted")
        } catch { XCTAssertEqual(error as? SessionIdentityFailure, .stale) }
        let restored = try await app.artwork(.vehicle, for: XCTUnwrap(returned.vehicleIdentity))
        XCTAssertEqual(restored, original.data)
        let names = try FileManager.default.contentsOfDirectory(atPath: layout.directory("artwork").path)
        XCTAssertEqual(names.count, 3)
        XCTAssertTrue(names.allSatisfy { !$0.contains(Fixture.vin) && !$0.contains("user") && !$0.contains("account") })
    }

    func testMarkerAndVehicleReplaceAndResetIndependentlyAcrossRuntimes() async throws {
        let app = try await runtime(.app)
        let marker = try await VehicleArtwork(picture(), for: .marker)
        let first = try await VehicleArtwork(picture(), for: .vehicle)
        let second = try await VehicleArtwork(picture(red: 0), for: .vehicle)
        try await app.saveArtwork(marker, for: owner)
        try await app.saveArtwork(first, for: owner)
        try await app.saveArtwork(second, for: owner)
        let restarted = try await runtime(.app)
        let current = try await restarted.artwork(.vehicle, for: owner)
        XCTAssertNotEqual(current, first.data)
        XCTAssertEqual(current, second.data)
        try await restarted.resetArtwork(.vehicle, for: owner)
        let removed = try await app.artwork(.vehicle, for: owner)
        let retained = try await app.artwork(.marker, for: owner)
        XCTAssertNil(removed)
        XCTAssertEqual(retained, marker.data)
        try await app.resetArtwork(.marker, for: owner)
        let reset = try await restarted.artwork(.marker, for: owner)
        XCTAssertNil(reset)
    }

    func testWidgetReadsOnlyVehicleArtworkAndFallsBackOnDamageOrOwnerChange() async throws {
        let app = try await runtime(.app)
        let widget = try await runtime(.widget)
        let stamp = Fixture.now.gwmMilliseconds
        let sample = VehicleSnapshot(capturedAtMs: stamp, evRangeKm: 0, locked: true, trunkOpen: false, sentinelOn: false)
        try ledger.update(identity: owner, nowMs: stamp) { state, _ in
            ProjectionBuilder.merge(sample, into: &state, identity: owner, nowMs: stamp)
        }
        let marker = try await VehicleArtwork(picture(), for: .marker)
        try await app.saveArtwork(marker, for: owner)
        let before = try await widget.widgetSnapshot(allowDueReadback: false)
        XCTAssertNil(before.artwork)
        let vehicle = try await VehicleArtwork(picture(), for: .vehicle)
        try await app.saveArtwork(vehicle, for: owner)
        do {
            try await widget.resetArtwork(.vehicle, for: owner)
            XCTFail("Extension may not edit artwork")
        } catch { XCTAssertEqual(error as? BootstrapFailure, .configuration) }
        let after = try await widget.widgetSnapshot(allowDueReadback: false)
        XCTAssertEqual(after.artwork, vehicle.data)
        XCTAssertEqual(after.projection, before.projection)
        XCTAssertEqual(after.controls.compactMap(\.action).count, 5)
        let directory = layout.directory("artwork")
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let path = directory.appendingPathComponent(try XCTUnwrap(names.first { $0.hasSuffix("-vehicle.png") }))
        try Data("damaged".utf8).write(to: path, options: .atomic)
        let fallback = try await widget.widgetSnapshot(allowDueReadback: false)
        XCTAssertNil(fallback.artwork)
        XCTAssertEqual(fallback.projection?.evRangeKm, 0)
        XCTAssertEqual(fallback.actions.count, 5)
        try await app.saveArtwork(vehicle, for: owner)
        try store.seed(Fixture.session(epoch: "other", vin: Fixture.otherVIN))
        let switched = try await widget.widgetSnapshot(allowDueReadback: false)
        XCTAssertEqual(switched.state, .noData)
        XCTAssertNil(switched.artwork)
        XCTAssertEqual(switched.actions.map(\.command), [.unlock, .lock, .find])
        XCTAssertNil(switched.projection?.sampleAtMs)
        XCTAssertNil(switched.projection?.locked)
    }

    func testControlBackgroundIsWideJPEGAndNeverLeaksIntoTheWidget() async throws {
        let app = try await runtime(.app)
        let widget = try await runtime(.widget)
        let draft = try await VehicleArtwork(try picture(.jpeg), for: .controlBackground)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(draft.data as CFData, nil))
        let type = try XCTUnwrap(CGImageSourceGetType(source))
        XCTAssertEqual(type as String, UTType.jpeg.identifier)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertLessThanOrEqual(max(image.width, image.height), 1600)
        XCTAssertEqual(image.width, image.height * 2)
        XCTAssertNil(draft.data.range(of: Data("TEST-ARTIST".utf8)))
        XCTAssertLessThanOrEqual(draft.data.count, VehicleArtwork.byteLimit)

        try await app.saveArtwork(draft, for: owner)
        let saved = try await app.artwork(.controlBackground, for: owner)
        XCTAssertEqual(saved, draft.data)
        let names = try FileManager.default.contentsOfDirectory(atPath: layout.directory("artwork").path)
        XCTAssertTrue(names.contains { $0.hasSuffix("-controlBackground.jpg") })
        let beforeVehicleArtwork = try await widget.widgetSnapshot(allowDueReadback: false)
        XCTAssertNil(beforeVehicleArtwork.artwork)

        // The widget card keeps showing only the vehicle artwork.
        let vehicle = try await VehicleArtwork(try picture(), for: .vehicle)
        try await app.saveArtwork(vehicle, for: owner)
        let snapshot = try await widget.widgetSnapshot(allowDueReadback: false)
        XCTAssertEqual(snapshot.artwork, vehicle.data)

        try await app.resetArtwork(.controlBackground, for: owner)
        let reset = try await app.artwork(.controlBackground, for: owner)
        XCTAssertNil(reset)
        let retained = try await app.artwork(.vehicle, for: owner)
        XCTAssertEqual(retained, vehicle.data)
    }

}
