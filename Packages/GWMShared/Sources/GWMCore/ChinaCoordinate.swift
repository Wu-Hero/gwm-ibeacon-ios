import Foundation

/// The vehicle reports WGS-84, while Apple's China map data, snapshots, annotations and reverse
/// geocoder use GCJ-02. Convert only at that boundary: stored samples and identities keep the
/// reported value, so cache keys, timestamps and equality never depend on the shift.
public enum ChinaCoordinate {
    public struct Point: Sendable, Equatable {
        public let latitude: Double
        public let longitude: Double

        public init(latitude: Double, longitude: Double) {
            self.latitude = latitude
            self.longitude = longitude
        }
    }

    /// Krasovsky 1940 ellipsoid constants used by the GCJ-02 obfuscation.
    private static let semiMajorAxis = 6_378_245.0
    private static let eccentricity = 0.006_693_421_622_965_943_23

    public static func gcj02(latitude: Double, longitude: Double) -> Point {
        let unshifted = Point(latitude: latitude, longitude: longitude)
        guard latitude.isFinite, longitude.isFinite, abs(latitude) <= 90, abs(longitude) <= 180,
              !isOutsideMainland(latitude: latitude, longitude: longitude) else { return unshifted }
        let longitudeOffset = longitude - 105
        let latitudeOffset = latitude - 35
        let deltaLatitude = transformLatitude(longitudeOffset, latitudeOffset)
        let deltaLongitude = transformLongitude(longitudeOffset, latitudeOffset)
        let radians = latitude / 180 * .pi
        let sine = sin(radians)
        let magic = 1 - eccentricity * sine * sine
        let root = magic.squareRoot()
        return Point(
            latitude: latitude + (deltaLatitude * 180) / ((semiMajorAxis * (1 - eccentricity)) / (magic * root) * .pi),
            longitude: longitude + (deltaLongitude * 180) / (semiMajorAxis / root * cos(radians) * .pi)
        )
    }

    /// The documented mainland bounding box. Everything outside it is returned unchanged.
    private static func isOutsideMainland(latitude: Double, longitude: Double) -> Bool {
        longitude < 72.004 || longitude > 137.8347 || latitude < 0.8293 || latitude > 55.8271
    }

    private static func transformLatitude(_ x: Double, _ y: Double) -> Double {
        var value = -100 + 2 * x + 3 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * x.magnitude.squareRoot()
        value += (20 * sin(6 * x * .pi) + 20 * sin(2 * x * .pi)) * 2 / 3
        value += (20 * sin(y * .pi) + 40 * sin(y / 3 * .pi)) * 2 / 3
        value += (160 * sin(y / 12 * .pi) + 320 * sin(y * .pi / 30)) * 2 / 3
        return value
    }

    private static func transformLongitude(_ x: Double, _ y: Double) -> Double {
        var value = 300 + x + 2 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * x.magnitude.squareRoot()
        value += (20 * sin(6 * x * .pi) + 20 * sin(2 * x * .pi)) * 2 / 3
        value += (20 * sin(x * .pi) + 40 * sin(x / 3 * .pi)) * 2 / 3
        value += (150 * sin(x / 12 * .pi) + 300 * sin(x / 30 * .pi)) * 2 / 3
        return value
    }
}
