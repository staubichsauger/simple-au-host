# AGENTS.md

This file provides guidance to WARP (warp.dev) when working with code in this repository.

## Commands
- `make build` — builds the app into `build/DerivedData/Build/Products/Release/SimpleAUHost.app`.
- `make run` — builds and launches the app bundle.
- `make bundle` — stages the built `.app` into `dist/SimpleAUHost.app`.
- `make package` — zips the staged app into `dist/SimpleAUHost-Release.zip`.
- `make test` — runs the unit tests and the engine verification.
- `make soak` — verifies the engine in real time with a Release build (`SOAK_SECONDS`, default 20).
- `make loopback` — verifies the engine on a real audio device (`LOOPBACK_DEVICE`, default BlackHole). Needs microphone access for the test app.
- `make lint` — runs SwiftLint with `.swiftlint.yml` when SwiftLint is installed.
- `make clean` — removes `build/` and `dist/`.
- `xcodebuild -project SimpleAUHost.xcodeproj -scheme SimpleAUHost -configuration Debug build` — local debug build without using the Makefile.
- `xcodebuild -project SimpleAUHost.xcodeproj -scheme SimpleAUHost -configuration Release build` — release build equivalent to `make build`.
- `xcodebuild -list -project SimpleAUHost.xcodeproj` — shows the single app target/scheme and available configurations.

## Release packaging
- Every GitHub release must attach both the macOS app and the Bitfocus Companion module.
- Use the release version from `CFBundleShortVersionString` in these exact attachment names:
  - `SimpleAUHost-macOS-App-<version>.zip`
  - `SimpleAUHost-Bitfocus-Companion-Module-<version>.tgz`
- Build `dist/SimpleAUHost-Release.zip` with `make clean package`, then copy it to the versioned macOS attachment name above.
- In `companion/simple-au-host/`, keep `package.json`, `package-lock.json`, and `companion/manifest.json` on the same release version. Run `npm run package`, then copy `simple-au-host-<version>.tgz` to the versioned Companion attachment name above.
- Upload only the two versioned attachment names to the GitHub release; `SimpleAUHost-Release.zip` and `simple-au-host-<version>.tgz` are intermediate artifacts.

## Tests and linting
- `SimpleAUHostTests` is the unit test target in `SimpleAUHost.xcodeproj`.
- SwiftLint is configured in `.swiftlint.yml`; run `make lint` when SwiftLint is installed. The config includes `SimpleAUHost/` and `SimpleAUHostTests/` and excludes build artifacts.
- For validation, run SwiftLint, a debug build, and the unit tests:
  - `make lint`
  - `xcodebuild -project SimpleAUHost.xcodeproj -scheme SimpleAUHost -configuration Debug build`
  - `xcodebuild test -project SimpleAUHost.xcodeproj -scheme SimpleAUHost -destination 'platform=macOS'`
- To keep build outputs local to the repo during agent work, prefer:
  - `xcodebuild -project SimpleAUHost.xcodeproj -scheme SimpleAUHost -configuration Debug -derivedDataPath build/ReviewDerivedData build`
  - `xcodebuild test -project SimpleAUHost.xcodeproj -scheme SimpleAUHost -destination 'platform=macOS' -derivedDataPath build/ReviewDerivedData`
- Single test example:
  - `xcodebuild test -project SimpleAUHost.xcodeproj -scheme SimpleAUHost -destination 'platform=macOS' -only-testing:SimpleAUHostTests/SessionStoreTests/testManagedSessionsOnlyListsSessionFiles`
- `SimpleAUHostTests/Engine/` verifies what the app claims about buffers and delay by running the shipping engine on simulated hardware. See "Engine verification" in `DEVELOP.md`. Run it after every change to `SimpleAUHost/Audio/` or `TrackLatencyPlan.swift`, and extend it with every new claim.

## Project structure
- `SimpleAUHostApp.swift` starts the SwiftUI app and opens `MultiTrackView`.
- The UI/view-model split is centered on multi-track mode:
  - `MultiTrackView.swift` + `MultiTrackViewModel.swift` drive the app UI and session workflow.
- `AppCloseCoordinator.swift` owns the macOS window/app close confirmation flow for unsaved multi-track sessions.
- `ManagedSessionStore.swift` manages the app-owned storage directories under the user Music folder:
  - `~/Music/SAH/Sessions`
  - `~/Music/SAH/Chain Presets`
  - `~/Music/SAH/Parameter Presets`
- `CompanionControl.swift` implements the local HTTP control server used by the multi-track tune workflow.
- The realtime engine lives under `SimpleAUHost/Audio/`:
  - `AudioHostController.swift` provides shared device and Audio Unit catalog helpers used by the app.
  - `MultiTrackAudioHostController.swift` starts, stops and exposes the multi-track engine.
  - `EngineRuntime.swift` handles the hardware callbacks of one run, `BufferedTrackWorkerShard.swift` and `RealtimeRenderPool.swift` render on other threads, and `EngineMonitor.swift` watches from outside.
  - `AudioHardwareIO.swift` is the boundary to Core Audio that tests replace.
- `TrackLatencyPlan.swift` is the only place that decides a track's delay. Engine and UI both read it.
- `MultiTrackViewModel+Engine.swift` starts and stops the engine, `+Recovery.swift` restarts it after device problems, and `+CrashRecovery.swift` reopens the show after a crash.
- `MultiTrackModels.swift` defines the persistent/configuration model for tracks, layouts, and latency classes.
- `SimpleAUHost/Support/FloatRingBuffer.{h,c}` provides the lock-free C ring buffer and atomic counters used by the recorder and the engine; the Swift code accesses it via `SimpleAUHost/Support/SimpleAUHost-Bridging-Header.h`.

## Architecture notes
- This app hosts Core Audio devices directly through **AUHAL** input/output units, not through `AVAudioEngine`.
- Both engines enumerate devices and installed Audio Unit effects through `AudioHostController` helpers, then apply routing and buffer size changes at the Core Audio device level before starting I/O.
- A hard requirement in both modes is that the selected input and output devices already share the same nominal sample rate. There is no sample-rate conversion path.
- Microphone permission gating happens in the view models before either controller is started.
- The project links `Network.framework`; the local Companion control surface is an in-process HTTP server, not a separate helper app or daemon.

## Multi-track mode architecture
- `MultiTrackViewModel` builds a `MultiTrackHostConfiguration` from global device settings plus a dynamic list of enabled tracks. It is responsible for track sanitization, per-track routing validation, validation of the buffered/broadcast internal buffer sizes, and managed session/preset persistence.
- `MultiTrackAudioHostController` runs one shared hardware input/output pair and fans audio out to per-track runtimes.
- Each enabled track becomes a private `TrackRuntime` instance that owns:
  - its own plugin chain instances,
  - a `TrackLatencyPlan` and, unless Realtime, an output timeline,
  - scratch buffers,
  - its own dropout counters.
- Track latency class changes execution strategy:
  - `realtime`: process within the hardware callback, with helper threads when one core would get tight.
  - `buffered`: process on shared background workers in blocks of the hardware buffer. The set buffer is added latency and entirely time to render.
  - `broadcast`: the same in large blocks, which save CPU but take part of the added latency to collect.
- **Delay is fixed and depends on settings only.** Never add a margin, adapt a buffer, or queue late audio. Late audio becomes a counted gap, is logged, and leads to a buffer recommendation for the user.
- The multi-track input callback captures **all** hardware input channels into per-channel buffers, then each track runtime reads only the configured channel span.
- Enabled tracks must use exclusive output channels. The view model validates output routing before the engine starts, so each track writes only to its configured hardware output span and no final-stage track summing is expected.
- Stereo support in multi-track mode is per-track. Plugin compatibility for mono vs stereo tracks is checked when each track runtime creates its Audio Unit instance.
- Multi-track sessions can be saved, loaded, and tracked for unsaved changes; closing the main window or quitting the app routes through `AppCloseCoordinator` so the user can save or discard changes.
- The multi-track flow also exposes a local Companion control API at `http://127.0.0.1:52719` for tune key staging/apply actions. It binds to loopback unless the user enables network access in Setup, which adds one listener per address of the selected interfaces; non-loopback clients then need a bearer token (stored in Keychain).

## Working on the project
- Prefer changing the view models when adjusting validation, persistence, session state, Companion control behavior, or UI-derived configuration; prefer changing the controllers only for realtime audio behavior, device routing, or Audio Unit hosting.
- Be careful with allocations, locks, and blocking work inside Core Audio callbacks. The existing design pushes buffered/non-realtime work onto worker threads and uses `AudioTimeline` to cross thread boundaries.
- For session and preset persistence work, prefer `ManagedSessionStore.swift` and the related `MultiTrackViewModel` entry points rather than adding ad hoc filesystem access in views.
- If you need to modify Xcode project structure or build settings, inspect both `project.yml` and `SimpleAUHost.xcodeproj/project.pbxproj`. The presence of `project.yml` suggests the Xcode project may be generated rather than hand-maintained.
