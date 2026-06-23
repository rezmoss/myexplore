import CoreLocation
import CoreMotion

/// Owns location tracking and turns each GPS fix into explored hexagons.
///
/// Battery strategy (no accuracy lost while moving):
///   • The motion coprocessor (Core Motion) tells us, at almost zero power
///     cost, whether you are stationary / walking / cycling / driving.
///   • GPS runs at FULL accuracy whenever any motion is detected — walk OR drive.
///   • GPS only drops to low power after you have been genuinely stopped for a
///     few minutes (so red lights and pauses during a slow neighbourhood drive
///     do NOT idle it). The instant you move again, full accuracy is restored.
///   • Between fixes we fill in every hexagon along the path, so fast or slow
///     driving never skips a tile.
@MainActor
final class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let motion = CMMotionActivityManager()
    private let db = Database.shared

    @Published var visited: Set<Hex> = []
    @Published var current: CLLocationCoordinate2D?
    @Published var authorizedAlways = false

    private var lastCoord: CLLocationCoordinate2D?
    private var idleTimer: Timer?

    // Tuning knobs
    private let idleAfterStationary: TimeInterval = 180   // stay full-power 3 min after stopping
    private let maxInterpolationMeters = 600.0            // don't bridge gaps bigger than this

    override init() {
        super.init()
        visited = Set(db.allVisited())

        manager.delegate = self
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false   // we manage power ourselves
        manager.showsBackgroundLocationIndicator = true
        manager.activityType = .otherNavigation
        enterActiveMode()
    }

    func start() {
        manager.requestAlwaysAuthorization()
        manager.startUpdatingLocation()
        startMotionUpdates()
    }

    /// Reloads the explored set from the database (e.g. after importing a backup).
    func reloadVisited() {
        visited = Set(db.allVisited())
    }

    // MARK: - GPS power modes

    /// Full accuracy — used whenever you are moving.
    private func enterActiveMode() {
        idleTimer?.invalidate(); idleTimer = nil
        lastCoord = nil   // don't interpolate across the idle gap
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 12
    }

    /// Low power — only after a sustained stop. Keeps the session alive (app
    /// stays running, blue indicator on) but lets the GPS chip rest.
    private func enterIdleMode() {
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 120
    }

    private var isActive: Bool { manager.desiredAccuracy == kCLLocationAccuracyBest }

    // MARK: - Motion: instantly restore GPS the moment you move

    private func startMotionUpdates() {
        guard CMMotionActivityManager.isActivityAvailable() else { return }
        motion.startActivityUpdates(to: .main) { [weak self] activity in
            MainActor.assumeIsolated {
                guard let self, let activity else { return }
                let moving = activity.walking || activity.running
                    || activity.cycling || activity.automotive

                if moving {
                    self.idleTimer?.invalidate(); self.idleTimer = nil
                    if !self.isActive { self.enterActiveMode() }
                } else if activity.stationary {
                    // Rest GPS only after a sustained stop, not at a traffic light.
                    if self.isActive, self.idleTimer == nil {
                        self.idleTimer = Timer.scheduledTimer(
                            withTimeInterval: self.idleAfterStationary, repeats: false) { _ in
                            MainActor.assumeIsolated { self.enterIdleMode() }
                        }
                    }
                }
                // .unknown → leave the current mode unchanged.
            }
        }
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            let status = manager.authorizationStatus
            authorizedAlways = status == .authorizedAlways
            if status == .authorizedAlways || status == .authorizedWhenInUse {
                manager.startUpdatingLocation()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            for loc in locations {
                // Drop fixes with missing or poor accuracy (also filters out the
                // coarse fixes produced while the GPS chip is resting).
                guard loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 50 else { continue }

                let coord = loc.coordinate
                let ts = loc.timestamp.timeIntervalSince1970
                current = coord

                db.recordTrack(lat: coord.latitude, lon: coord.longitude,
                               accuracy: loc.horizontalAccuracy, speed: loc.speed, ts: ts)
                recordPath(to: coord, at: ts)
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didFailWithError error: Error) {
        print("Location error: \(error.localizedDescription)")
    }

    /// Marks every hexagon between the previous fix and this one.
    private func recordPath(to coord: CLLocationCoordinate2D, at ts: Double) {
        let hexes: [Hex]
        if let last = lastCoord {
            hexes = HexGrid.hexesAlong(from: last, to: coord, maxMeters: maxInterpolationMeters)
        } else {
            hexes = [HexGrid.hex(for: coord)]
        }
        lastCoord = coord
        for h in hexes {
            visited.insert(h)
            db.recordVisit(h, at: ts)
        }
    }
}
