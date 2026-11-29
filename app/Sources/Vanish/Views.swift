import SwiftUI
import MapKit
import CoreLocation
import AppKit

// MARK: - Main layout

struct ContentView: View {
    @Bindable private var state = AppState.shared

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                Picker("Section", selection: $state.sidebarTab) {
                    Text("Teleport").tag(0)
                    Text("Route").tag(1)
                    Text("Joystick").tag(2)
                    Text("Favorites").tag(3)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(12)

                switch state.sidebarTab {
                case 0: TeleportView()
                case 1: RouteView()
                case 2: JoystickView()
                default: FavoritesView()
                }

                Spacer(minLength: 0)
                StatusPanel()
            }
            .frame(width: 340)

            Divider()

            ZStack(alignment: .top) {
                VanishMapView(
                    pin: $state.pin,
                    fake: state.fakeCoord,
                    preview: state.routePreview,
                    follow: state.followFake
                ) { coordinate in
                    state.pin = coordinate
                    state.pinName = nil
                }

                MapOverlays()
            }
        }
        .frame(minWidth: 980, minHeight: 640)
        .task {
            if SnapshotMode.active {
                // Only the first window drives the snapshot; the offscreen
                // ContentViews rendered inside it must not touch state.
                if let dir = SnapshotMode.directory, !SnapshotMode.didRun {
                    SnapshotMode.didRun = true
                    await state.refreshStatus()
                    await SnapshotMode.run(dir: dir)
                }
            } else {
                await state.boot()
                state.startPolling()
            }
        }
        .onChange(of: state.errorMessage) { _, message in
            // Errors come back-to-back (every joystick tap can fail); instead of
            // stacking dialogs they show as a banner that clears itself.
            if message != nil {
                Task {
                    try? await Task.sleep(nanoseconds: 6_000_000_000)
                    if state.errorMessage == message { state.errorMessage = nil }
                }
            }
        }
    }
}

// MARK: - Teleport

struct TeleportView: View {
    @Bindable private var state = AppState.shared
    @State private var favoriteName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SearchField { coordinate, name in
                state.pin = coordinate
                state.pinName = name.isEmpty ? nil : name
            }

            if let pin = state.pin {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Text(state.pinName ?? "Dropped pin")
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Spacer()
                        Text(String(format: "%.5f, %.5f", pin.latitude, pin.longitude))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(
                                String(format: "%.5f, %.5f", pin.latitude, pin.longitude),
                                forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .help("Copy coordinates")
                    }

                    Button {
                        Task { await state.spoof(to: pin, name: state.pinName) }
                    } label: {
                        Label("Teleport Here", systemImage: "location.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    HStack {
                        TextField("Save as favorite…", text: $favoriteName)
                            .textFieldStyle(.roundedBorder)
                        Button {
                            state.savePinAsFavorite(named: favoriteName)
                            favoriteName = ""
                        } label: {
                            Image(systemName: "star")
                        }
                        .help("Save pin to favorites")
                    }
                }
            } else {
                Text("Click the map or search to choose a spot.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
    }
}

// MARK: - Search

struct SearchField: View {
    var onPick: (CLLocationCoordinate2D, String) -> Void

    @StateObject private var completer = SearchCompleter()
    @State private var query = ""
    @State private var directHits: [DirectHit] = []
    @State private var busy = false
    @State private var debounceTask: Task<Void, Never>?
    @State private var hoveredResult: String?

    struct DirectHit: Identifiable {
        let id = UUID()
        let name: String
        let subtitle: String
        let coordinate: CLLocationCoordinate2D
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search a place or paste coordinates…", text: $query)
                    .textFieldStyle(.plain)
                    .onSubmit { Task { await directSearch() } }
                    .onChange(of: query) { _, newValue in
                        // A pasted "lat, lon" drops the pin immediately —
                        // anything else is a place search as before.
                        if let coordinate = CoordinateParser.parse(newValue) {
                            onPick(coordinate, "")
                            return
                        }
                        completer.update(query: newValue)
                        debounceTask?.cancel()
                        directHits = []
                        let q = newValue.trimmingCharacters(in: .whitespaces)
                        guard q.count >= 3 else { return }
                        debounceTask = Task {
                            try? await Task.sleep(nanoseconds: 600_000_000)
                            guard !Task.isCancelled else { return }
                            await directSearch()
                        }
                    }
                if busy {
                    ProgressView().controlSize(.small)
                } else if !query.isEmpty {
                    Button {
                        query = ""
                        completer.results = []
                        directHits = []
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))

            // One combined list, capped at six rows: completions first, then
            // whatever direct hits still fit underneath.
            let completions = Array(completer.results.prefix(6))
            let hits = Array(directHits.prefix(max(0, 6 - completions.count)))
            if !completions.isEmpty || !hits.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(completions, id: \.self) { completion in
                        resultRow(
                            key: completion.title + "|" + completion.subtitle,
                            title: completion.title,
                            subtitle: completion.subtitle,
                            action: {
                                query = completion.title
                                completer.results = []
                                busy = true
                                Task {
                                    if let hit = await Self.resolve(completion) {
                                        onPick(hit.coordinate, hit.name)
                                    }
                                    busy = false
                                }
                            })
                    }
                    ForEach(hits) { hit in
                        resultRow(
                            key: hit.name + "|" + hit.subtitle,
                            title: hit.name,
                            subtitle: hit.subtitle,
                            action: {
                                query = hit.name
                                onPick(hit.coordinate, hit.name)
                                directHits = []
                            })
                    }
                }
                .padding(4)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    /// `key` is a stable string (title|subtitle) — a fresh UUID per body pass
    /// meant the hover highlight could never match its row.
    private func resultRow(key: String, title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "mappin")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.callout).lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(hoveredResult == key ? Color.accentColor.opacity(0.12) : .clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hoveredResult = $0 ? key : nil }
    }

    /// Direct Apple Maps search — the reliable fallback when the autocomplete
    /// service returns nothing (it also runs automatically while you type).
    private func directSearch() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard q.count >= 3 else { return }
        busy = true
        defer { busy = false }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = q
        if let response = try? await MKLocalSearch(request: request).start() {
            directHits = response.mapItems.prefix(6).map { item in
                DirectHit(
                    name: item.name ?? item.placemark.title ?? "Unnamed",
                    subtitle: item.placemark.title ?? "",
                    coordinate: item.placemark.coordinate
                )
            }
        }
    }

    private static func resolve(_ completion: MKLocalSearchCompletion) async -> (coordinate: CLLocationCoordinate2D, name: String)? {
        let request = MKLocalSearch.Request(completion: completion)
        guard let response = try? await MKLocalSearch(request: request).start(),
              let item = response.mapItems.first else { return nil }
        return (item.placemark.coordinate, item.name ?? completion.title)
    }
}

final class SearchCompleter: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var results: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest, .query]
    }

    func update(query: String) {
        if query.isEmpty {
            results = []
        }
        completer.queryFragment = query
    }

    func completer(_ completer: MKLocalSearchCompleter, didUpdate results: [MKLocalSearchCompletion]) {
        DispatchQueue.main.async { self.results = results }
    }

    func completer(_ completer: MKLocalSearchCompleter, didFail error: Error) {
        DispatchQueue.main.async { self.results = [] }
    }
}

// MARK: - Route

private enum RouteOrigin: String, CaseIterable, Identifiable {
    case spoofed = "Current spoofed position"
    case pin = "Map pin"
    var id: String { rawValue }
}

struct RouteView: View {
    @Bindable private var state = AppState.shared
    @State private var destination: CLLocationCoordinate2D?
    @State private var destinationName: String?
    @State private var origin: RouteOrigin = .spoofed
    @State private var mode: TravelMode = .drive

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Origin").font(.callout).bold()
            Picker("Origin", selection: $origin) {
                ForEach(RouteOrigin.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()

            Text("Destination").font(.callout).bold()
            SearchField { coordinate, name in
                destination = coordinate
                destinationName = name.isEmpty ? nil : name
            }
            if let destination {
                Text(destinationName ?? String(format: "%.4f, %.4f", destination.latitude, destination.longitude))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Picker("Mode", selection: $mode) {
                ForEach(TravelMode.allCases) { mode in
                    Label(mode.rawValue, systemImage: mode.symbol).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if state.isRouteRunning, let progress = state.status?.route {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: Double(progress.index), total: Double(max(progress.total, 1)))
                    Text("Waypoint \(progress.index) of \(progress.total)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button {
                        Task { await state.stop() }
                    } label: {
                        Label("Stop Route", systemImage: "stop.fill")
                    }
                }
            } else {
                Button {
                    Task { await start() }
                } label: {
                    Label("Start Route", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(destination == nil)
            }

            if state.routePreview.count > 1 {
                Text("\(state.routePreview.count) waypoints planned (shown on map)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
    }

    private func start() async {
        guard let destination else { return }
        let source: CLLocationCoordinate2D?
        switch origin {
        case .spoofed: source = state.fakeCoord ?? state.pin
        case .pin: source = state.pin
        }
        await state.startRoute(to: destination, from: source, mode: mode)
    }
}

extension TravelMode {
    var symbol: String {
        switch self {
        case .drive: return "car"
        case .walk: return "figure.walk"
        case .cycle: return "bicycle"
        }
    }
}

// MARK: - Joystick

struct JoystickView: View {
    @Bindable private var state = AppState.shared
    @State private var step: Double = 200
    private let steps: [Double] = [50, 200, 1000, 5000]

    private var canMove: Bool { state.isSpoofing }

    var body: some View {
        VStack(spacing: 14) {
            Picker("Step", selection: $step) {
                ForEach(steps, id: \.self) { Text(label($0)).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    padButton("arrow.up.left", dx: -step * 0.707, dy: step * 0.707)
                    padButton("arrow.up", dx: 0, dy: step)
                    padButton("arrow.up.right", dx: step * 0.707, dy: step * 0.707)
                }
                HStack(spacing: 8) {
                    padButton("arrow.left", dx: -step, dy: 0)
                    padButton("", dx: 0, dy: 0, inert: true)
                    padButton("arrow.right", dx: step, dy: 0)
                }
                HStack(spacing: 8) {
                    padButton("arrow.down.left", dx: -step * 0.707, dy: -step * 0.707)
                    padButton("arrow.down", dx: 0, dy: -step)
                    padButton("arrow.down.right", dx: step * 0.707, dy: -step * 0.707)
                }
            }
            .frame(maxWidth: .infinity)
            .disabled(!canMove)
            .opacity(canMove ? 1 : 0.45)

            Text(canMove
                 ? "Nudges the spoofed position by ~\(label(step))."
                 : "Teleport somewhere first — the joystick moves the spoofed position.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
    }

    private func label(_ meters: Double) -> String {
        meters >= 1000 ? String(format: "%.0f km", meters / 1000) : String(format: "%.0f m", meters)
    }

    @ViewBuilder
    private func padButton(_ symbol: String, dx: Double, dy: Double, inert: Bool = false) -> some View {
        if inert {
            Image(systemName: "scope")
                .font(.title3)
                .foregroundStyle(.tertiary)
                .frame(width: 56, height: 48)
        } else {
            Button {
                Task { await state.nudge(dxMeters: dx, dyMeters: dy) }
            } label: {
                Image(systemName: symbol)
                    .frame(width: 56, height: 48)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
    }
}

// MARK: - Favorites

struct FavoritesView: View {
    @Bindable private var state = AppState.shared
    @State private var hovered: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if state.favorites.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "star")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("No favorites yet — drop a pin on the map and star it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
            } else {
                VStack(spacing: 0) {
                    ForEach(state.favorites) { favorite in
                        HStack(spacing: 8) {
                            Button {
                                Task { await state.spoof(to: favorite.coordinate, name: favorite.name) }
                            } label: {
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(favorite.name).font(.callout).lineLimit(1)
                                        Text(String(format: "%.4f, %.4f", favorite.lat, favorite.lon))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Button {
                                state.removeFavorite(favorite)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(hovered == favorite.id ? Color.accentColor.opacity(0.12) : .clear)
                        )
                        .contentShape(Rectangle())
                        .onHover { hovered = $0 ? favorite.id : nil }
                    }
                }
                .padding(.horizontal, 4)
            }
        }
    }
}

// MARK: - Status panel & banners

struct StatusPanel: View {
    @Bindable private var state = AppState.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack(spacing: 6) {
                Circle()
                    .fill(state.engineOnline ? Color.green : Color.red)
                    .frame(width: 9, height: 9)
                Text(state.statusHeadline)
                    .font(.callout)
                    .lineLimit(1)
                if state.status?.mode == "mock" {
                    Text("MOCK")
                        .font(.caption2)
                        .bold()
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.25), in: RoundedRectangle(cornerRadius: 3))
                }
                Spacer()
                Button {
                    Task { await state.rescan() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Rescan for iPhone")
            }

            if let detail = state.statusDetail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !state.engineOnline {
                Button {
                    Task { await state.boot() }
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                }
            }

            if state.isSpoofing {
                Button {
                    Task { await state.stop() }
                } label: {
                    Label("Stop — Restore Real Location", systemImage: "stop.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
            }

            if state.status?.session == nil, let stopped = state.lastStoppedAt,
               Date().timeIntervalSince(stopped) < 120 {
                Text("Real GPS restored — the simulated feed is cut instantly, and your phone shows its true location on its next fix. Open Apple Maps on the iPhone for an instant fix; Find My can lag a few minutes when stationary.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            if let remote = state.status?.remote {
                HStack(spacing: 4) {
                    Image(systemName: "wifi")
                    Text("\(remote.url) · PIN \(remote.pin)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("\(remote.url) PIN \(remote.pin)", forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("Copy remote URL and PIN")
                }
            }

            Toggle("Control from iPhone over Wi-Fi", isOn: Binding(
                get: { state.lanMode },
                set: { state.setLanMode($0) }
            ))
            .font(.caption)

            Toggle("Follow spoofed position on map", isOn: $state.followFake)
                .font(.caption)
        }
        .padding(12)
    }
}

/// Floating pill over the bottom of the map: where the pin is, and the
/// one-tap way to actually jump there.
struct PinCapsule: View {
    var pin: CLLocationCoordinate2D
    @Bindable private var state = AppState.shared

    /// No point offering "Teleport Here" when the phone is already there.
    private var alreadyThere: Bool {
        guard let fake = state.fakeCoord else { return false }
        return abs(fake.latitude - pin.latitude) < 1e-5
            && abs(fake.longitude - pin.longitude) < 1e-5
    }

    var body: some View {
        if alreadyThere {
            EmptyView()
        } else {
            capsule
        }
    }

    private var capsule: some View {
        HStack(spacing: 10) {
            Image(systemName: "mappin")
            Text(String(format: "%.5f, %.5f", pin.latitude, pin.longitude))
                .font(.callout.monospacedDigit())
            Button {
                Task { await state.spoof(to: pin, name: state.pinName) }
            } label: {
                Text("Teleport Here")
                    .font(.callout.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .shadow(radius: 4, y: 2)
    }
}

/// Transient error strip — replaces the modal alert, clears itself after 6 s
/// (the timer lives in ContentView).
struct ErrorBanner: View {
    var text: String
    var dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
            Text(text)
                .font(.callout)
                .multilineTextAlignment(.leading)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.red.opacity(0.6)))
        .padding(.horizontal, 30)
    }
}

struct HintBanner: View {
    var text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
            Text(text)
                .font(.callout)
                .multilineTextAlignment(.leading)
        }
        .padding(10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 60)
    }
}

// MARK: - Overlays drawn on top of the map

/// Banners and the pin capsule live on top of the map; pulled into one view so
/// snapshot mode can re-draw them on the composited MKMapSnapshotter image.
struct MapOverlays: View {
    @Bindable private var state = AppState.shared

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 8) {
                if let message = state.errorMessage {
                    ErrorBanner(text: message) { state.errorMessage = nil }
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if let hint = state.status?.hint {
                    HintBanner(text: hint)
                }
            }
            .padding(.top, 10)

            if let pin = state.pin {
                VStack {
                    Spacer()
                    PinCapsule(pin: pin)
                        .padding(.bottom, 14)
                }
            }
        }
    }
}
