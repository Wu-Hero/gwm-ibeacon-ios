import GWMCore
import XCTest

final class ChinaCoordinateTests: XCTestCase {
    private struct Vector {
        let name: String
        let wgs: (latitude: Double, longitude: Double)
        let gcj: (latitude: Double, longitude: Double)
    }

    private let vectors = [
        Vector(name: "beijing", wgs: (39.908692, 116.397477), gcj: (39.91009549393981, 116.40372056710368)),
        Vector(name: "tianjin", wgs: (39.084158, 117.200983), gcj: (39.085163792469494, 117.20728071308088)),
        Vector(name: "guangzhou", wgs: (23.129163, 113.264435), gcj: (23.126486384462016, 113.26976461974616)),
        Vector(name: "shenzhen", wgs: (22.542859, 114.059563), gcj: (22.540144671130477, 114.06467886616984)),
        Vector(name: "shanghai", wgs: (31.230416, 121.473701), gcj: (31.22847374224698, 121.47822405739267)),
        Vector(name: "urumqi", wgs: (43.825592, 87.616848), gcj: (43.826797436147594, 87.61969799823531))
    ]

    private func meters(_ from: (Double, Double), _ to: (Double, Double)) -> Double {
        let meanLatitude = (from.0 + to.0) / 2 / 180 * .pi
        let north = (to.0 - from.0) * 111_320
        let east = (to.1 - from.1) * 111_320 * cos(meanLatitude)
        return (north * north + east * east).squareRoot()
    }

    func testMainlandWgs84IsShiftedToTheDocumentedGcj02Value() {
        for vector in vectors {
            let point = ChinaCoordinate.gcj02(latitude: vector.wgs.latitude, longitude: vector.wgs.longitude)
            XCTAssertEqual(point.latitude, vector.gcj.latitude, accuracy: 1e-6, vector.name)
            XCTAssertEqual(point.longitude, vector.gcj.longitude, accuracy: 1e-6, vector.name)
            XCTAssertNotEqual(point, ChinaCoordinate.Point(latitude: vector.wgs.latitude,
                                                           longitude: vector.wgs.longitude), vector.name)
        }
    }

    func testShiftMagnitudeMatchesTheKnownHundredsOfMeters() {
        let beijing = ChinaCoordinate.gcj02(latitude: 39.908692, longitude: 116.397477)
        XCTAssertEqual(meters((39.908692, 116.397477), (beijing.latitude, beijing.longitude)),
                       710, accuracy: 12)
        let urumqi = ChinaCoordinate.gcj02(latitude: 43.825592, longitude: 87.616848)
        XCTAssertEqual(meters((43.825592, 87.616848), (urumqi.latitude, urumqi.longitude)),
                       344, accuracy: 12)
    }

    func testOutsideMainlandIsReturnedUnchanged() {
        for (latitude, longitude) in [(35.681236, 139.767125), (51.507351, -0.127758),
                                      (-33.8688, 151.2093), (0.0, 0.0), (64.1466, -21.9426)] {
            let point = ChinaCoordinate.gcj02(latitude: latitude, longitude: longitude)
            XCTAssertEqual(point.latitude, latitude)
            XCTAssertEqual(point.longitude, longitude)
        }
    }

    func testInvalidAndOutOfRangeValuesAreReturnedUnchanged() {
        for (latitude, longitude) in [(91.0, 10.0), (10.0, 181.0), (-91.0, -181.0), (-90.0, 180.0)] {
            let point = ChinaCoordinate.gcj02(latitude: latitude, longitude: longitude)
            XCTAssertEqual(point.latitude, latitude)
            XCTAssertEqual(point.longitude, longitude)
        }
        let nan = ChinaCoordinate.gcj02(latitude: .nan, longitude: 30)
        XCTAssertTrue(nan.latitude.isNaN)
        XCTAssertEqual(nan.longitude, 30)
        let infinite = ChinaCoordinate.gcj02(latitude: 30, longitude: .infinity)
        XCTAssertEqual(infinite.latitude, 30)
        XCTAssertEqual(infinite.longitude, .infinity)
    }

    func testSameInputAlwaysProducesTheSameShift() {
        let first = ChinaCoordinate.gcj02(latitude: 30.659462, longitude: 104.065735)
        let second = ChinaCoordinate.gcj02(latitude: 30.659462, longitude: 104.065735)
        XCTAssertEqual(first, second)
        XCTAssertLessThan(abs(first.latitude - 30.659462), 0.01)
        XCTAssertLessThan(abs(first.longitude - 104.065735), 0.01)
    }
}
