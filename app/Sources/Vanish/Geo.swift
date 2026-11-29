import Foundation
import CoreLocation

/// Coordinate helpers with no state, so they are directly testable.
enum Geo {
    /// Move a coordinate by metres, same formula the joystick has always used:
    /// latitude scales directly, longitude shrinks by cos(lat) and is clamped
    /// near the poles so the result stays finite.
    static func offset(from coordinate: CLLocationCoordinate2D,
                       dxMeters: Double, dyMeters: Double) -> CLLocationCoordinate2D {
        let dLat = dyMeters / 111_320.0
        let dLon = dxMeters / (111_320.0 * max(cos(coordinate.latitude * .pi / 180), 0.01))
        return CLLocationCoordinate2D(latitude: coordinate.latitude + dLat,
                                      longitude: coordinate.longitude + dLon)
    }
}

/// Turns pasted text like "48.8584, 2.2945" straight into a pin: two decimal
/// numbers separated by a comma and/or whitespace, in legal ranges. Anything
/// else is nil and the text is treated as a normal place search.
enum CoordinateParser {
    static func parse(_ text: String) -> CLLocationCoordinate2D? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: " ")
        let parts = cleaned.split(whereSeparator: \.isWhitespace)
        guard parts.count == 2,
              let lat = Double(parts[0]), let lon = Double(parts[1]),
              (-90...90).contains(lat), (-180...180).contains(lon) else {
            return nil
        }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
}
