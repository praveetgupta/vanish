# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.1.0] — 2026-11-30

### Added

- **Coordinate pasting** — paste "48.8584, 2.2945" into any search field and the pin drops
  directly, no place search needed (`CoordinateParser`, pure and unit-tested).
- **Pin capsule** — with a pin dropped, a floating pill at the bottom of the map shows its
  coordinates and a one-tap "Teleport Here".
- **Launch diagnostics** — when the engine won't answer, the sidebar now says why
  (not bundled, missing Python env, failed to start, port timeout) with a Retry button.
- **`VANISH_NO_ENGINE_LAUNCH=1`** — env var that makes the app never spawn the daemon
  (safe testing against a --mock engine).
- **`--snapshot <dir>`** — hidden launch flag that renders the window to PNGs per sidebar
  tab (plus the offline state) without ever launching the engine.
- **Engine test suite** (`engine/tests/`) — 23 unittest cases over a real HTTP server;
  **app test suite** (`app/Tests/`) — 14 XCTest cases covering CoordinateParser,
  Geo.offset, RoutePlanner and EngineStatus decoding.

### Changed

- **Status layout** — headline (device name / "No iPhone detected" / "Engine offline" +
  MOCK badge) over a detail line; the destructive **Stop — Restore Real Location** action
  is now a full-width red button instead of a tiny icon.
- **Search** — one rounded field with magnifier, clear button and spinner; results show in
  a hover-highlighted list capped at six rows.
- **Joystick** — larger pad buttons, visibly disabled with an explanation until there is
  a session to move; **Favorites** — the whole row teleports.
- **Errors** — joystick and other failures show as a self-clearing red banner on the map
  instead of stacking modal dialogs; the yellow engine hint sits below it.
- **Menu bar** — icon shows `location.fill` while spoofing; status wording matches the
  window; polling lives in AppState so the panel stays fresh with the window closed.
- **Errors stay visible 10 s** — a route error is no longer swallowed by whichever client
  polls `/api/status` first.
- **Input validation** — all POST bodies must be JSON objects; lat/lon are checked for
  finiteness and range; route `points` is capped at 50 000 entries; bodies over 8 MB
  get a 413.

### Fixed

- `POST /api/spoof?pin=…` 404s — POSTs now route on the parsed path, so the query-string
  PIN works as documented.
- `/api/move` never reported kind "joystick" — it now does unless a route is playing.
- `"device": {}` broke the app's status decode whenever no iPhone was connected —
  the engine now returns `null`, and the app tolerates either form.
- Cross-site requests could hit the engine from any open browser tab.
- The engine could take minutes to start on a Mac with broken reverse DNS, because
  `HTTPServer` looks up the machine's hostname while binding; the lookup is skipped.

### Security

- **CORS removed** — responses no longer carry `Access-Control-Allow-Origin: *`, and
  OPTIONS answers 204 with no access-control headers.
- **Cross-origin refusal** — an `Origin` whose host:port differs from `Host` gets a 403.
- **DNS-rebinding guard** — `Host` must be an IP literal, `localhost`, or `*.local`.
- **PIN lockout** — five wrong PIN guesses inside a minute refuse everything for 60 s
  (429), loopback and non-LAN engines unaffected; PIN compare uses `secrets.compare_digest`.

## [1.0.0] — 2026-09-02

First public release.

### Added

- **Mac app** (SwiftUI, macOS 14+) with a MapKit map: click to drop a pin, search places
  through Apple Maps autocomplete plus a direct-search fallback, and teleport.
- **Route simulation** — Apple Maps directions converted to timed waypoints, played at
  walking, cycling or driving speed with per-tick speed variation and GPS jitter, with
  live waypoint progress and the route drawn on the map.
- **Joystick** — eight-way nudging of the spoofed position at 50 m, 200 m, 1 km or 5 km.
- **Favorites**, saved to `~/Library/Application Support/Vanish/favorites.json` and shared
  with the menu bar and the phone remote.
- **Menu-bar extra** with status, one-click favorite teleports, stop, and a
  *Quit & Stop Spoofing* action that hands the real GPS back on the way out.
- **Local HTTP engine** (`engine/daemon.py`) that owns the device connection and exposes the
  whole feature set as JSON on `127.0.0.1:8799`.
- **Four injection pathways** tried in order — lockdown `com.apple.dt.simulatelocation`,
  DVT Instruments over usbmux, DVT over a native `remotepairingd` tunnel (iOS 17+, no root),
  and DVT over `tunneld` — with the per-layer failure detail surfaced as a hint in the app.
- **Phone remote** — `--lan` serves a mobile web page with status, search, favorites, a nudge
  pad and a stop button, protected by a PIN regenerated at every engine start.
- **CLI** (`engine/cli.py`) — status, devices, teleport by name or coordinate, move, stop.
- **Mock mode** (`--mock`) so the entire app is usable and testable with no iPhone attached.
- **Startup rescue** that clears a simulated location left behind by a force-killed engine,
  so the phone never gets stuck somewhere.
- **App icon**, rendered at build time by `scripts/make_icon.swift`: a navigation arrow
  with a ghost of itself trailing behind, on a navy-to-green gradient tile that picks up
  the same green the map puck uses.
- Clean session teardown: the simulation is cleared, the DTX channel is given time to process
  it, and the native tunnel is torn down so iOS falls back to its real GPS.
