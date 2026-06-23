import CoreLocation

/// A single hexagon in the grid, identified by axial coordinates (q, r).
/// These integer coordinates are globally stable, so the same hex always
/// maps to the same (q, r) — that's what we store in the database.
struct Hex: Hashable {
    let q: Int
    let r: Int
}

/// Pointy-top hexagon grid laid over a Web Mercator projection.
///
/// We project lat/lng into Mercator meters, snap to the nearest hexagon
/// (axial coordinates), and can convert a hexagon back into the lat/lng
/// corners needed to draw it on the map.
///
/// `size` is the hexagon circumradius in Mercator meters. Mercator inflates
/// distances by 1/cos(latitude), so the real-world size shrinks toward the
/// poles. size = 75 gives roughly 100 m across at mid latitudes (~lat 40),
/// matching the "~100 m tile" target.
enum HexGrid {
    static let earthRadius = 6_378_137.0 // Web Mercator sphere radius (meters)
    static let size = 75.0

    static func project(_ coord: CLLocationCoordinate2D) -> (x: Double, y: Double) {
        let lon = coord.longitude * .pi / 180
        let lat = coord.latitude * .pi / 180
        let x = earthRadius * lon
        let y = earthRadius * log(tan(.pi / 4 + lat / 2))
        return (x, y)
    }

    static func unproject(_ x: Double, _ y: Double) -> CLLocationCoordinate2D {
        let lon = x / earthRadius
        let lat = 2 * atan(exp(y / earthRadius)) - .pi / 2
        return CLLocationCoordinate2D(latitude: lat * 180 / .pi,
                                      longitude: lon * 180 / .pi)
    }

    /// The hexagon containing a coordinate.
    static func hex(for coord: CLLocationCoordinate2D) -> Hex {
        let (x, y) = project(coord)
        let qf = (sqrt(3.0) / 3.0 * x - 1.0 / 3.0 * y) / size
        let rf = (2.0 / 3.0 * y) / size
        return cubeRound(qf, rf)
    }

    /// Rounds fractional axial coordinates to the nearest hexagon center.
    private static func cubeRound(_ qf: Double, _ rf: Double) -> Hex {
        let xf = qf, zf = rf, yf = -qf - rf
        var rx = xf.rounded(), ry = yf.rounded(), rz = zf.rounded()
        let dx = abs(rx - xf), dy = abs(ry - yf), dz = abs(rz - zf)
        if dx > dy && dx > dz {
            rx = -ry - rz
        } else if dy > dz {
            ry = -rx - rz
        } else {
            rz = -rx - ry
        }
        return Hex(q: Int(rx), r: Int(rz))
    }

    private static func center(of hex: Hex) -> (x: Double, y: Double) {
        let x = size * (sqrt(3.0) * Double(hex.q) + sqrt(3.0) / 2.0 * Double(hex.r))
        let y = size * (3.0 / 2.0 * Double(hex.r))
        return (x, y)
    }

    /// The six lat/lng corners of a hexagon, ready to draw as a polygon.
    static func corners(of hex: Hex) -> [CLLocationCoordinate2D] {
        let c = center(of: hex)
        return (0..<6).map { i in
            let angle = Double.pi / 180 * (60.0 * Double(i) - 30.0)
            return unproject(c.x + size * cos(angle), c.y + size * sin(angle))
        }
    }

    /// The six hexagons adjacent to a hex (axial directions).
    static let neighborDirections = [(1, 0), (1, -1), (0, -1), (-1, 0), (-1, 1), (0, 1)]
    static func neighbors(of h: Hex) -> [Hex] {
        neighborDirections.map { Hex(q: h.q + $0.0, r: h.r + $0.1) }
    }

    /// The "frontier": unexplored hexes that touch an explored one — i.e. the
    /// edges of where you've been, so you can choose where to explore next.
    static func frontier(of visited: Set<Hex>) -> Set<Hex> {
        var out: Set<Hex> = []
        for h in visited {
            for n in neighbors(of: h) where !visited.contains(n) {
                out.insert(n)
            }
        }
        return out
    }

    /// Every hexagon crossed by the straight line between two coordinates,
    /// sampled finely enough never to skip one. This is what stops fast or slow
    /// driving from leaving gaps when GPS fixes land far apart.
    ///
    /// If the two points are farther apart than `maxMeters` (e.g. a GPS jump or
    /// a gap after the chip rested), we return only the destination hex rather
    /// than fabricating a straight path we may not have taken.
    static func hexesAlong(from a: CLLocationCoordinate2D,
                           to b: CLLocationCoordinate2D,
                           maxMeters: Double = 600) -> [Hex] {
        let d = CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
        if d > maxMeters { return [hex(for: b)] }

        let stepMeters = 25.0
        let steps = max(1, Int((d / stepMeters).rounded(.up)))
        var out: [Hex] = []
        var seen = Set<Hex>()
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            let coord = CLLocationCoordinate2D(
                latitude: a.latitude + (b.latitude - a.latitude) * t,
                longitude: a.longitude + (b.longitude - a.longitude) * t)
            let h = hex(for: coord)
            if seen.insert(h).inserted { out.append(h) }
        }
        return out
    }

    /// Approximate real-world area of one hexagon (m²) at a given latitude.
    static func hexAreaSquareMeters(atLatitude lat: Double) -> Double {
        let realSize = size * cos(lat * .pi / 180) // de-inflate Mercator
        return 3.0 * sqrt(3.0) / 2.0 * realSize * realSize
    }
}
