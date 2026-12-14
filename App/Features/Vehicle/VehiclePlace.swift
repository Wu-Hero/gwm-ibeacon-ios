import CoreLocation
import Foundation
import GWMCore
import GWMKit
@preconcurrency import MapKit

struct VehiclePlace: Equatable, Sendable {
    let identity: ProjectionIdentity
    let latitude: Double
    let longitude: Double
    let locale = WidgetProjection.addressLanguage

    /// Apple's China map data, vehicle snapshots, annotations and reverse geocoder all use GCJ-02.
    var mapCoordinate: CLLocationCoordinate2D {
        let shifted = ChinaCoordinate.gcj02(latitude: latitude, longitude: longitude)
        return CLLocationCoordinate2D(latitude: shifted.latitude, longitude: shifted.longitude)
    }

    init?(_ screen: VehicleScreen) {
        guard case let .ready(identity) = screen.session,
              identity.matches(identity), screen.projection?.identity.matches(identity) != false,
              screen.snapshot?.gpsEnabled != false,
              let latitude = screen.snapshot?.latitude, let longitude = screen.snapshot?.longitude,
              CLLocationCoordinate2DIsValid(.init(latitude: latitude, longitude: longitude)),
              latitude != 0 || longitude != 0 else { return nil }
        self.identity = identity
        self.latitude = latitude
        self.longitude = longitude
    }

    /// Keep the location timestamp independent of more recent energy and lock readings.
    static func sampleTime(in screen: VehicleScreen) -> Int64? {
        screen.snapshot?.sampleTimesMs?["position"] ?? screen.snapshot?.capturedAtMs
    }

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

@MainActor
final class VehicleAddresses {
    private struct Entry {
        let place: VehiclePlace
        let text: String
        let expires: Date
    }

    private var cache: [Entry] = []
    private var requested: VehiclePlace?
    private var retryAfter: Date?
    private var task: Task<Void, Never>?

    func stop(clearCache: Bool = false) {
        task?.cancel()
        task = nil
        requested = nil
        retryAfter = nil
        if clearCache { cache.removeAll() }
    }

    func resolve(
        _ screen: VehicleScreen, services: AppServices, now: Date,
        saved: @escaping @MainActor () -> Void
    ) {
        guard let place = VehiclePlace(screen) else { stop(); return }
        if requested != place { stop() }
        if screen.projection?.addressLocale == WidgetProjection.addressMarker,
           let address = screen.projection?.address, !address.isEmpty {
            stop()
            return
        }
        guard requested != place || retryAfter.map({ $0 <= now }) == true else { return }
        requested = place
        retryAfter = nil
        cache.removeAll { $0.expires <= now || $0.place.identity != place.identity }
        let cached = cache.first { $0.place == place }?.text
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let address: String?
                if let cached { address = cached } else { address = try await services.geocode(place) }
                try Task.checkCancellation()
                guard let self, requested == place else { return }
                guard let text = address?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                    retryAfter = now.addingTimeInterval(60)
                    return
                }
                if cached == nil {
                    if cache.count >= 12 { cache.removeFirst() }
                    cache.append(.init(place: place, text: text, expires: now.addingTimeInterval(86_400)))
                }
                // Storage rechecks the identity and both coordinates under its own lock.
                try await services.saveAddress(text, place)
                guard !Task.isCancelled, requested == place else { return }
                saved()
            } catch {
                guard !Task.isCancelled, self?.requested == place else { return }
                self?.retryAfter = now.addingTimeInterval(60)
            }
        }
    }
}
