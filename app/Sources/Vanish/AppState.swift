import Foundation
import CoreLocation
import Observation

@MainActor
@Observable
final class AppState {
    static let shared = AppState()

    var status: EngineStatus?
    var engineOnline = false
    var booting = true
    var pin: CLLocationCoordinate2D?                 // map pin / pending target
    var pinName: String?
    var favorites: [Favorite] = FavoriteStore.load()
    var routePreview: [CLLocationCoordinate2D] = []
    var routeNotice: String?
    var errorMessage: String?
    /// Why the engine is not answering — a plain sentence shown in the sidebar.
    var engineProblem: String?
    var followFake = true
    var lastStoppedAt: Date?
    /// Which sidebar tab is showing — in AppState so snapshot mode can pick one.
    var sidebarTab = 0

    var fakeCoord: CLLocationCoordinate2D? {
        guard let s = status?.session else { return nil }
        return CLLocationCoordinate2D(latitude: s.lat, longitude: s.lon)
    }

    var isSpoofing: Bool { status?.session != nil }
    var isRouteRunning: Bool { status?.route?.running == true }

    /// Line 1 of the status panel: the device name, or why there is none.
    var statusHeadline: String {
        if !engineOnline { return "Engine offline" }
        if let device = status?.device { return device.name }
        return "No iPhone detected"
    }

    /// Line 2: what the engine is doing right now.
    var statusDetail: String? {
        guard engineOnline else { return engineProblem }
        if let session = status?.session {
            let kind = session.kind.map { " (\($0))" } ?? ""
            return String(format: "Spoofing%@ at %.5f, %.5f · layer %@",
                          kind, session.lat, session.lon, session.layer ?? "-")
        }
        if let device = status?.device {
            return "iOS \(device.ios) · \(device.connection) · idle"
        }
        return status?.mode == "mock" ? "Mock engine · idle" : nil
    }

    var statusText: String {
        guard let status else { return engineOnline ? "Engine starting…" : "Engine offline" }
        if let session = status.session {
            let kind = session.kind.map { " (\($0))" } ?? ""
            return "Spoofing\(kind) · \(status.mode)"
        }
        if let device = status.device {
            return "\(device.name) · iOS \(device.ios) · idle"
        }
        return status.mode == "mock" ? "Mock mode · idle" : "No iPhone detected"
    }

    // MARK: Actions

    func boot() async {
        booting = true
        let result = await EngineLauncher.ensureRunning()
        engineProblem = Self.describe(result)
        await refreshStatus()
        booting = false
    }

    static func describe(_ result: EngineLauncher.LaunchResult) -> String? {
        switch result {
        case .online:
            return nil
        case .engineNotFound:
            return "The engine isn't bundled with this copy of Vanish. Build the app with scripts/make_app.sh."
        case .pythonMissing:
            return "The engine's Python environment is missing. Run scripts/make_app.sh again."
        case .failedToStart(let detail):
            return "The engine failed to start: \(detail)"
        case .timedOut:
            return "The engine started but isn't answering on port 8799. Something else may be using that port."
        case .launchDisabled:
            return "Engine launch is disabled for this run."
        }
    }

    /// The status loop lives here, not in a view: closing the main window must
    /// not stop the menu-bar panel from seeing fresh state.
    private var pollingTask: Task<Void, Never>?

    func startPolling() {
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                await self?.refreshStatus()
            }
        }
    }

    func refreshStatus() async {
        do {
            status = try await EngineAPI.status()
            engineOnline = true
        } catch {
            engineOnline = false
        }
    }

    func rescan() async {
        do {
            try await EngineAPI.refresh()
            await refreshStatus()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func spoof(to coordinate: CLLocationCoordinate2D, name: String? = nil) async {
        do {
            try await EngineAPI.spoof(lat: coordinate.latitude, lon: coordinate.longitude)
            pin = coordinate
            pinName = name
            routePreview = []
            routeNotice = nil
            await refreshStatus()
        } catch {
            errorMessage = error.localizedDescription
            await refreshStatus()
        }
    }

    func stop() async {
        do {
            try await EngineAPI.stop()
            routePreview = []
            routeNotice = nil
            lastStoppedAt = Date()
        } catch {
            errorMessage = error.localizedDescription
        }
        await refreshStatus()
    }

    func startRoute(to destination: CLLocationCoordinate2D, from origin: CLLocationCoordinate2D?, mode: TravelMode) async {
        guard let source = origin ?? fakeCoord ?? pin else {
            errorMessage = "Pick a starting point first — teleport somewhere or drop a map pin."
            return
        }
        do {
            let plan = await RoutePlanner.plan(from: source, to: destination, mode: mode)
            routePreview = plan.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
            routeNotice = plan.count < 2 ? "Route too short to simulate." : nil
            guard plan.count >= 2 else { return }
            try await EngineAPI.route(points: plan, loop: false)
            await refreshStatus()
        } catch {
            errorMessage = "Route failed: \(error.localizedDescription)"
            await refreshStatus()
        }
    }

    func nudge(dxMeters: Double, dyMeters: Double) async {
        guard let current = fakeCoord ?? pin else {
            errorMessage = "Teleport somewhere first — the joystick moves the spoofed position."
            return
        }
        await move(to: Geo.offset(from: current, dxMeters: dxMeters, dyMeters: dyMeters))
    }

    func move(to coordinate: CLLocationCoordinate2D) async {
        do {
            try await EngineAPI.move(lat: coordinate.latitude, lon: coordinate.longitude)
            await refreshStatus()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Remote (control from the iPhone over Wi-Fi)

    var lanMode = UserDefaults.standard.bool(forKey: "lanMode")

    func setLanMode(_ enabled: Bool) {
        lanMode = enabled
        UserDefaults.standard.set(enabled, forKey: "lanMode")
        Task { await restartEngine() }
    }

    func restartEngine() async {
        await EngineAPI.shutdown()
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        let result = await EngineLauncher.ensureRunning()
        engineProblem = Self.describe(result)
        await refreshStatus()
    }

    // MARK: Favorites

    func savePinAsFavorite(named name: String) {
        guard let pin else { return }
        let favorite = Favorite(id: UUID(), name: name.isEmpty ? pinLabel() : name,
                                lat: pin.latitude, lon: pin.longitude)
        favorites.append(favorite)
        FavoriteStore.save(favorites)
    }

    func removeFavorite(_ favorite: Favorite) {
        favorites.removeAll { $0.id == favorite.id }
        FavoriteStore.save(favorites)
    }

    func pinLabel() -> String {
        if let pinName { return pinName }
        guard let pin else { return "Unnamed" }
        return String(format: "%.4f, %.4f", pin.latitude, pin.longitude)
    }
}
