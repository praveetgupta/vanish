import XCTest
import CoreLocation
import MapKit
@testable import Vanish

final class CoordinateParserTests: XCTestCase {
    func testValidForms() {
        let expected = CLLocationCoordinate2D(latitude: 48.8584, longitude: 2.2945)
        for text in ["48.8584, 2.2945", "48.8584,2.2945", "48.8584 2.2945",
                     "  48.8584 ,  2.2945  ", "48.8584\t2.2945"] {
            let parsed = CoordinateParser.parse(text)
            XCTAssertNotNil(parsed, text)
            XCTAssertEqual(parsed?.latitude ?? 0, expected.latitude, accuracy: 1e-9, text)
            XCTAssertEqual(parsed?.longitude ?? 0, expected.longitude, accuracy: 1e-9, text)
        }
    }

    func testNegativeAndZero() {
        let parsed = CoordinateParser.parse("-33.8688, -151.2093")
        XCTAssertEqual(parsed?.latitude ?? 0, -33.8688, accuracy: 1e-9)
        XCTAssertEqual(parsed?.longitude ?? 0, -151.2093, accuracy: 1e-9)
        XCTAssertNotNil(CoordinateParser.parse("0, 0"))
    }

    func testOutOfRangeIsNil() {
        for text in ["91, 0", "-91, 0", "0, 181", "0, -181"] {
            XCTAssertNil(CoordinateParser.parse(text), text)
        }
        // Edge values themselves are legal.
        XCTAssertNotNil(CoordinateParser.parse("90, 180"))
        XCTAssertNotNil(CoordinateParser.parse("-90, -180"))
    }

    func testJunkIsNil() {
        for text in ["", "eiffel tower", "48.85", "48.85, 2.29, 12",
                     "48.85N 2.29E", "abc, def", "48.85,,2.29,,3"] {
            XCTAssertNil(CoordinateParser.parse(text), text)
        }
    }
}

final class GeoOffsetTests: XCTestCase {
    private let paris = CLLocationCoordinate2D(latitude: 48.85, longitude: 2.29)

    func testOneDegreeOfLatitudeIs111320Metres() {
        let moved = Geo.offset(from: paris, dxMeters: 0, dyMeters: 111_320)
        XCTAssertEqual(moved.latitude, paris.latitude + 1, accuracy: 1e-9)
        XCTAssertEqual(moved.longitude, paris.longitude, accuracy: 1e-9)
    }

    func testEastMovesTwiceAsFarAtSixtyDegrees() {
        let atEquator = Geo.offset(from: CLLocationCoordinate2D(latitude: 0, longitude: 0),
                                   dxMeters: 1000, dyMeters: 0)
        let at60N = Geo.offset(from: CLLocationCoordinate2D(latitude: 60, longitude: 0),
                               dxMeters: 1000, dyMeters: 0)
        // cos(60°) = 0.5 → longitude changes twice as much as at the equator.
        XCTAssertEqual(at60N.longitudeDelta / atEquator.longitudeDelta, 2, accuracy: 0.01)
    }

    func testNearPoleStaysFinite() {
        for lat in [89.99, 90.0, -89.99, -90.0, 95.0] {
            let moved = Geo.offset(from: CLLocationCoordinate2D(latitude: lat, longitude: 0),
                                   dxMeters: 1000, dyMeters: 1000)
            XCTAssertTrue(moved.latitude.isFinite, "lat \(lat)")
            XCTAssertTrue(moved.longitude.isFinite, "lat \(lat)")
        }
    }
}

private extension CLLocationCoordinate2D {
    var longitudeDelta: Double { longitude - 0 }
}

final class RoutePlannerTests: XCTestCase {
    func testParisToLondonIsAbout344km() {
        let paris = CLLocationCoordinate2D(latitude: 48.8566, longitude: 2.3522)
        let london = CLLocationCoordinate2D(latitude: 51.5074, longitude: -0.1278)
        let distance = RoutePlanner.haversine(paris, london)
        XCTAssertEqual(distance / 1000, 344, accuracy: 344 * 0.01)
    }

    func testInterpolateOnAKilometreStraightLine() {
        // ~1 km north-south line: 0.009 degrees of latitude ≈ 1002 m.
        let a = CLLocationCoordinate2D(latitude: 48.0, longitude: 2.0)
        let b = CLLocationCoordinate2D(latitude: 48.009, longitude: 2.0)
        let points = RoutePlanner.interpolate(
            polyline: MKPolyline(coordinates: [a, b], count: 2), speed: 10)
        XCTAssertEqual(points.first?.delayMs ?? -1, 0)
        XCTAssertGreaterThanOrEqual(points.count, 80, "\(points.count) points")
        XCTAssertLessThanOrEqual(points.count, 125, "\(points.count) points")
        for point in points.dropFirst() {
            XCTAssertGreaterThanOrEqual(point.delayMs, 900)
            XCTAssertLessThanOrEqual(point.delayMs, 1150)
        }
    }
}

final class EngineStatusDecodingTests: XCTestCase {
    private func decode(_ json: String) throws -> EngineStatus {
        try JSONDecoder().decode(EngineStatus.self, from: Data(json.utf8))
    }

    func testFullPayload() throws {
        let status = try decode("""
        {"engine":"ok","mode":"mock",
         "device":{"udid":"MOCK-1","name":"iPhone (Mock)","ios":"17.5","connection":"mock"},
         "session":{"lat":48.85,"lon":2.29,"kind":"teleport","layer":"mock"},
         "route":{"running":true,"index":3,"total":10},
         "remote":{"url":"http://192.168.1.9:8799","pin":"123456"},
         "hint":"something"}
        """)
        XCTAssertEqual(status.device?.name, "iPhone (Mock)")
        XCTAssertEqual(status.session?.kind, "teleport")
        XCTAssertEqual(status.route?.total, 10)
        XCTAssertEqual(status.remote?.pin, "123456")
        XCTAssertEqual(status.hint, "something")
    }

    func testNullDevice() throws {
        let status = try decode("""
        {"engine":"ok","mode":"real","device":null,"session":null,"route":null,
         "remote":null,"hint":null}
        """)
        XCTAssertNil(status.device)
    }

    /// B2: with no iPhone connected the engine used to answer "device": {} —
    /// against the old strict Codable that threw keyNotFound and the app
    /// showed a bare "Engine offline" instead of "No iPhone detected".
    func testEmptyDeviceObject() throws {
        let status = try decode("""
        {"engine":"ok","mode":"real","device":{},"session":null,"route":null,
         "remote":null,"hint":null}
        """)
        XCTAssertNil(status.device)
    }

    /// Proof of the pre-fix bug: the naive synthesized decode — still the
    /// shape an older app build would use — throws on the same payload.
    func testStrictDecodeFailsOnEmptyDevice() {
        struct StrictStatus: Codable {
            var engine: String
            var mode: String
            var device: DeviceInfo?
        }
        XCTAssertThrowsError(try JSONDecoder().decode(StrictStatus.self, from: Data("""
            {"engine":"ok","mode":"real","device":{}}
            """.utf8)))
    }

    func testRemotePresent() throws {
        let status = try decode("""
        {"engine":"ok","mode":"real","device":null,"session":null,"route":null,
         "remote":{"url":"http://10.0.0.2:8799","pin":"654321"},"hint":null}
        """)
        XCTAssertEqual(status.remote?.url, "http://10.0.0.2:8799")
        XCTAssertEqual(status.remote?.pin, "654321")
    }
}
