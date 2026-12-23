import CoreLocation
import Foundation
import GWMCore
#if os(iOS)
@preconcurrency import MapKit
#endif

/// Raw vehicle coordinates. Map conversion is deliberately outside the distance check.
struct VehiclePoint: Codable, Equatable, Sendable {
    let latitude: Double
    let longitude: Double

    init?(_ sample: VehicleSnapshot?) {
        guard sample?.gpsEnabled != false, let latitude = sample?.latitude, let longitude = sample?.longitude else { return nil }
        self.init(latitude: latitude, longitude: longitude)
    }

    init?(latitude: Double, longitude: Double) {
        guard CLLocationCoordinate2DIsValid(.init(latitude: latitude, longitude: longitude)),
              latitude != 0 || longitude != 0 else { return nil }
        self.latitude = latitude
        self.longitude = longitude
    }

    func covers(_ other: Self) -> Bool {
        if self == other { return true }
        let origin = CLLocation(latitude: latitude, longitude: longitude)
        return origin.distance(from: CLLocation(latitude: other.latitude, longitude: other.longitude)) <= 30
    }
}

struct AddressAnchor: Codable, Equatable, Sendable {
    let id: UUID
    let point: VehiclePoint

    init(_ point: VehiclePoint) {
        self.id = UUID()
        self.point = point
    }
}

public struct VehiclePlace: Equatable, Sendable {
    public let identity: ProjectionIdentity
    let point: VehiclePoint
    public var latitude: Double { point.latitude }
    public var longitude: Double { point.longitude }
    public let locale = WidgetProjection.addressLanguage

    init(identity: ProjectionIdentity, point: VehiclePoint) {
        self.identity = identity
        self.point = point
    }

    public init?(_ screen: VehicleScreen) {
        guard case let .ready(identity) = screen.session, identity.matches(identity),
              screen.projection?.identity.matches(identity) != false,
              let point = VehiclePoint(screen.snapshot) else { return nil }
        self.init(identity: identity, point: point)
    }

    public func covers(_ other: Self) -> Bool {
        identity == other.identity && point.covers(other.point)
    }

    /// Apple's China map data, vehicle snapshots, annotations and reverse geocoder all use GCJ-02.
    public var mapCoordinate: CLLocationCoordinate2D {
        let shifted = ChinaCoordinate.gcj02(latitude: latitude, longitude: longitude)
        return CLLocationCoordinate2D(latitude: shifted.latitude, longitude: shifted.longitude)
    }
}

#if os(iOS)
@available(iOS 26.0, *)
extension VehiclePlace {
    @MainActor
    func reverseGeocode() async throws -> String? {
        let location = CLLocation(latitude: mapCoordinate.latitude, longitude: mapCoordinate.longitude)
        guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
        request.preferredLocale = Locale(identifier: locale)
        let items = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await request.mapItems
        } onCancel: {
            Task { @MainActor in request.cancel() }
        }
        try Task.checkCancellation()
        let addresses = items.compactMap { $0.address?.fullAddress }.filter { !$0.isEmpty }
        return addresses.first { text in
            text.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
        } ?? addresses.first
    }
}
#endif
