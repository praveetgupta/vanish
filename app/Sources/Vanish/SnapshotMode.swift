import SwiftUI
import AppKit
import MapKit
import CoreLocation

/// `--snapshot <dir>` renders the window content to PNGs and exits — the only
/// way to see the UI on a headless run. It NEVER launches the engine; it just
/// reads status once from whatever is already on :8799 (a --mock daemon in
/// practice), so the real iPhone is never touched.
enum SnapshotMode {
    static var directory: String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static var active: Bool { directory != nil }

    /// The offscreen ContentView rendered inside `save` fires its own `.task`;
    /// this keeps it from re-entering `run` recursively.
    static var didRun = false

    /// The window's default content size — keep in sync with `.defaultSize`.
    static let size = NSSize(width: 1080, height: 680)

    @MainActor
    static func run(dir: String) async {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let state = AppState.shared
        await state.refreshStatus()

        if state.engineOnline {
            // Seed in-memory state only — favorites.json and UserDefaults are
            // never written, so the user's real data is untouched.
            state.favorites = [
                Favorite(id: UUID(), name: "Eiffel Tower", lat: 48.8584, lon: 2.2945),
                Favorite(id: UUID(), name: "Shibuya Crossing", lat: 35.6595, lon: 139.7005),
            ]
            state.sidebarTab = 0
            state.pin = nil
            state.pinName = nil
            state.routePreview = []
            await save(name: "teleport-empty", dir: dir)

            state.pin = CLLocationCoordinate2D(latitude: 48.8584, longitude: 2.2945)
            state.pinName = "Eiffel Tower"
            for (tab, name) in [(0, "teleport"), (2, "joystick"), (3, "favorites")] {
                state.sidebarTab = tab
                await save(name: name, dir: dir)
            }

            // Route last: seed a preview polyline in memory so the map draws
            // the path while the daemon reports its own live route progress.
            state.sidebarTab = 1
            state.routePreview = [
                CLLocationCoordinate2D(latitude: 48.8584, longitude: 2.2945),
                CLLocationCoordinate2D(latitude: 48.862, longitude: 2.3),
                CLLocationCoordinate2D(latitude: 48.866, longitude: 2.305),
            ]
            await save(name: "route", dir: dir)
        } else {
            state.sidebarTab = 0
            await save(name: "offline", dir: dir)
        }
        NSApp.terminate(nil)
    }

    /// The map occupies everything right of the 340pt sidebar (+1pt divider).
    private static var mapRect: NSRect {
        NSRect(x: 341, y: 0, width: size.width - 341, height: size.height)
    }

    private static func render<V: View>(_ content: V, frame: NSRect,
                                        fillBackground: Bool = true) -> NSBitmapImageRep? {
        let view = NSHostingView(rootView: content)
        // No window, so the default appearance is light — pin dark like the
        // system (and like the app's actual look) for honest captures.
        view.appearance = NSAppearance(named: .darkAqua)
        view.frame = frame
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        // The rep starts transparent and cacheDisplay only paints what the
        // view draws — fill it with the window background (resolved under the
        // pinned dark appearance) so the PNG looks like the real window. The
        // map-overlay render must stay transparent or it would hide the tiles
        // composited underneath.
        if fillBackground, let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            if let appearance = NSAppearance(named: .darkAqua) {
                appearance.performAsCurrentDrawingAppearance {
                    NSColor.windowBackgroundColor.setFill()
                    NSRect(origin: .zero, size: rep.size).fill()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// MKMapView draws into a Metal layer that offscreen cacheDisplay can't
    /// capture, so tiles are fetched separately and composited underneath the
    /// banner/capsule overlays. The MKMapSnapshot is kept (not just its image)
    /// because `point(for:)` is how pin, puck and route land in the right spot.
    @MainActor
    private static func mapSnapshot() async -> MKMapSnapshotter.Snapshot? {
        let state = AppState.shared
        let center = state.fakeCoord ?? state.pin
            ?? CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194)
        let options = MKMapSnapshotter.Options()
        options.region = MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: 0.06, longitudeDelta: 0.06))
        options.size = mapRect.size
        return await withCheckedContinuation { cont in
            MKMapSnapshotter(options: options).start { snapshot, error in
                if let error { FileHandle.standardError.write(
                    "snapshot: \(error.localizedDescription)\n".data(using: .utf8) ?? Data()) }
                cont.resume(returning: snapshot)
            }
        }
    }

    /// Snapshot points are top-left-origin; the compositing context is
    /// bottom-left-origin — flip y and offset into the map rect.
    private static func markerPoint(_ snapshot: MKMapSnapshotter.Snapshot,
                                    _ coordinate: CLLocationCoordinate2D) -> CGPoint {
        let p = snapshot.point(for: coordinate)
        return CGPoint(x: mapRect.origin.x + p.x,
                       y: mapRect.origin.y + mapRect.height - p.y)
    }

    /// Re-draws what the live MKMapView shows: dashed accent route, green/white
    /// spoofed puck, red pin — matching VanishMapView's styling.
    @MainActor
    private static func drawMapMarkers(_ context: CGContext, _ snapshot: MKMapSnapshotter.Snapshot) {
        let state = AppState.shared
        func point(_ c: CLLocationCoordinate2D) -> CGPoint { markerPoint(snapshot, c) }
        func circle(_ p: CGPoint, _ r: CGFloat) -> CGRect {
            CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
        }

        if state.routePreview.count > 1 {
            context.saveGState()
            context.setStrokeColor(NSColor.controlAccentColor
                .withAlphaComponent(0.85).cgColor)
            context.setLineWidth(3.5)
            context.setLineDash(phase: 0, lengths: [2, 4])
            let path = CGMutablePath()
            path.move(to: point(state.routePreview[0]))
            for coordinate in state.routePreview.dropFirst() {
                path.addLine(to: point(coordinate))
            }
            context.addPath(path)
            context.strokePath()
            context.restoreGState()
        }

        if let fake = state.fakeCoord {
            let p = point(fake)
            context.setFillColor(NSColor.systemGreen.withAlphaComponent(0.22).cgColor)
            context.fillEllipse(in: circle(p, 10.5))
            context.setFillColor(NSColor.systemGreen.withAlphaComponent(0.35).cgColor)
            context.fillEllipse(in: circle(p, 7))
            context.setFillColor(NSColor.white.cgColor)
            context.fillEllipse(in: circle(p, 4.5))
            context.setFillColor(NSColor.systemGreen.cgColor)
            context.fillEllipse(in: circle(p, 3.2))
        }

        if let pin = state.pin {
            let p = point(pin)
            context.setFillColor(NSColor.systemRed.cgColor)
            context.fillEllipse(in: circle(p, 7))
            context.setStrokeColor(NSColor.white.cgColor)
            context.setLineWidth(1.5)
            context.strokeEllipse(in: circle(p, 7))
            context.setFillColor(NSColor.white.cgColor)
            context.fillEllipse(in: circle(p, 2.5))
        }
    }

    @MainActor
    private static func save(name: String, dir: String) async {
        guard let rep = render(ContentView(), frame: NSRect(origin: .zero, size: size))
        else { return }

        let snapshot = await mapSnapshot()
        let overlays = snapshot == nil ? nil
            : render(MapOverlays(), frame: mapRect, fillBackground: false)

        // Composite at the CoreGraphics level — NSImage/NSBitmapImageRep draws
        // through several representation layers that silently no-op here.
        let width = rep.pixelsWide, height = rep.pixelsHigh
        guard let context = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        if let cg = rep.cgImage { context.draw(cg, in: full) }
        if let snapshot,
           let tiff = snapshot.image.tiffRepresentation,
           let tileRep = NSBitmapImageRep(data: tiff),
           let cg = tileRep.cgImage {
            context.draw(cg, in: CGRect(origin: mapRect.origin, size: mapRect.size))
            drawMapMarkers(context, snapshot)
        }
        if let cg = overlays?.cgImage {
            context.draw(cg, in: CGRect(origin: mapRect.origin, size: mapRect.size))
        }
        guard let composed = context.makeImage() else { return }
        if let data = NSBitmapImageRep(cgImage: composed)
            .representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: dir + "/" + name + ".png"))
        }
    }
}
