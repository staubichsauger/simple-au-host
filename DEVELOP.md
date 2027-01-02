# Develop

This document is for people building or modifying SimpleAUHost. If you only want to use the app, start with `README.md`.

## Repository layout

- `SimpleAUHost/` - the macOS SwiftUI app and audio engine
- `SimpleAUHostTests/` - unit tests
- `companion/simple-au-host/` - Bitfocus Companion module for the local control API
- `project.yml` - XcodeGen project definition
- `SimpleAUHost.xcodeproj/` - Xcode project
- `Makefile` - build, bundle, package, and run helpers
- `AGENTS.md` - repository-specific guidance for coding agents

## Requirements

- macOS 14 or newer
- Xcode with the macOS SDK
- SwiftLint, if you want to run local lint checks
- Microphone permission granted at runtime for live audio testing

## Build

Preferred commands:

- `make build` - build the release app into `build/DerivedData/Build/Products/Release/SimpleAUHost.app`
- `make run` - build and launch the app bundle
- `make bundle` - stage the built app into `dist/SimpleAUHost.app`
- `make package` - create `dist/SimpleAUHost-Release.zip`
- `make test` - run the unit tests and the engine verification
- `make soak` - verify the engine in real time
- `make loopback` - verify the engine on a real audio device
- `make lint` - run SwiftLint with `.swiftlint.yml`
- `make clean` - remove build and distribution artifacts

Direct Xcode builds:

```bash
xcodebuild -project SimpleAUHost.xcodeproj -scheme SimpleAUHost -configuration Debug build
xcodebuild -project SimpleAUHost.xcodeproj -scheme SimpleAUHost -configuration Release build
```

To inspect project schemes and configurations:

```bash
xcodebuild -list -project SimpleAUHost.xcodeproj
```

## Validation

SwiftLint is configured in `.swiftlint.yml` for `SimpleAUHost/` and `SimpleAUHostTests/`.

Run SwiftLint, a debug build, and the unit tests:

```bash
make lint
xcodebuild -project SimpleAUHost.xcodeproj -scheme SimpleAUHost -configuration Debug build
xcodebuild test -project SimpleAUHost.xcodeproj -scheme SimpleAUHost -destination 'platform=macOS'
```

To keep build outputs local to the repo during review work:

```bash
xcodebuild -project SimpleAUHost.xcodeproj -scheme SimpleAUHost -configuration Debug -derivedDataPath build/ReviewDerivedData build
xcodebuild test -project SimpleAUHost.xcodeproj -scheme SimpleAUHost -destination 'platform=macOS' -derivedDataPath build/ReviewDerivedData
```

Single test example:

```bash
xcodebuild test -project SimpleAUHost.xcodeproj -scheme SimpleAUHost -destination 'platform=macOS' -only-testing:SimpleAUHostTests/SessionStoreTests/testManagedSessionsOnlyListsSessionFiles
```

To validate the Companion module:

```bash
cd companion/simple-au-host
npm install
npm run build
```

## Engine verification

`make test` proves what the app claims about buffers and delay, without audio hardware. `SimpleAUHostTests/Engine/` runs the shipping engine on a simulated interface whose input samples carry their own capture time. Every output sample therefore shows its exact delay, and every gap is visible.

- `EngineDelayTests`: The measured delay equals the setting and the readout for every supported buffer combination. It stays the same under overload, missed callbacks, and restarts, and no plugin plays look-ahead audio from before a gap. Late audio is a counted gap. An interface that runs with another buffer size than the set one is refused. The recommended buffer really removes the gaps.
- `EngineFaultTests`, `DeviceRecoveryTests`, `CrashRecoveryTests`: hung plugins, invalid audio, lost devices, and crashes.
- `ParallelRealtimeTests`: Rendering on several cores gives the same samples as on one.
- `make soak SOAK_SECONDS=600`: Repeats the delay checks in real time with a Release build.
- `make loopback LOOPBACK_DEVICE=BlackHole`: Repeats them on a real Core Audio device that returns its output to its input. The test app needs microphone access. Close other apps that use the device. `LOOPBACK_CLICKS=240` measures for a minute per setup.

Run `make test` after every change below `SimpleAUHost/Audio/` or to `TrackLatencyPlan.swift`, and `make soak` before a release.

Rules the harness enforces:

- `TrackLatencyPlan` is the only place that decides a delay. Engine and UI both read it.
- Output is read at exactly input position minus delay. Never wait, skip, or queue to hide late audio.
- A delay never depends on measured render times. Measurements only lead to recommendations.
- Input and output advance with the hardware's sample time. A missed callback is a gap of its own length and moves nothing else.

## Architecture

`SimpleAUHostApp.swift` starts the SwiftUI app and opens `MultiTrackView`.

The main UI/view-model split is centered on multi-track mode:

- `MultiTrackView.swift` and `MultiTrackViewModel.swift` drive the app UI and session workflow.
- `AppCloseCoordinator.swift` owns the macOS window and app close confirmation flow for unsaved multi-track sessions.
- `ManagedSessionStore.swift` manages app-owned storage directories under `~/Music/SAH`.
- `CompanionControl.swift` implements the local HTTP control server used by the multi-track tune workflow.

The realtime engine lives under `SimpleAUHost/Audio/`:

- `AudioHostController.swift` provides shared device and Audio Unit catalog helpers used by the app.
- `MultiTrackAudioHostController.swift` starts and stops the engine and gives the app access to the running one.
- `EngineRuntime.swift` handles the hardware callbacks of one run. `BufferedTrackWorkerShard.swift` and `RealtimeRenderPool.swift` render on other threads. `AudioTimeline.swift` passes audio between them by input position.
- `EngineMonitor.swift` watches a run from outside for lost devices, hung plugins and late audio, and writes `EngineEventLog`.
- `AudioHardwareIO.swift` separates the engine from Core Audio, so the verification harness can replace the hardware.

`MultiTrackViewModel+Recovery.swift` restarts the engine after device problems. `MultiTrackViewModel+CrashRecovery.swift`, `SessionRecoveryStore.swift`, `CrashRelauncher.swift` and `CrashMarker.c` reopen the show after a crash.

`MultiTrackModels.swift` defines the persistent/configuration model for tracks, layouts, latency classes, and tune state.

`SimpleAUHost/Support/FloatRingBuffer.{h,c}` provides the lock-free C ring buffer and atomic counters used by the recorder and the engine. Swift accesses it through `SimpleAUHost/Support/SimpleAUHost-Bridging-Header.h`.

## Audio design notes

SimpleAUHost hosts one Core Audio I/O device directly through AUHAL input/output units, not through `AVAudioEngine`.

The engine enumerates devices and installed Audio Unit effects through `AudioHostController` helpers, then applies routing and buffer size changes to the selected Core Audio device before starting I/O.

The app uses one selected device for both input and output. There is no aggregate-device management or sample-rate conversion path.

Some plugins (Defeedback, for example) render on threads of their own that they leave at the default priority. `raisePluginHelperThreads()` lifts all threads with exactly this priority to a fixed one above normal apps, whatever plugin or framework they belong to. The engine monitor repeats it while the engine runs, and raised threads keep their priority afterwards. Otherwise any activity on the Mac delays the audio.

Microphone permission gating happens in the view model before the controller is started.

The project links `Network.framework`; the local Companion control surface is an in-process HTTP server, not a separate helper app or daemon.

## Multi-track mode

`MultiTrackViewModel` builds a `MultiTrackHostConfiguration` from global device settings plus a dynamic list of enabled tracks. It is responsible for track sanitization, per-track routing validation, validation of buffered/broadcast internal buffer sizes, and managed session/preset persistence.

`MultiTrackAudioHostController` runs one shared hardware input/output pair and fans audio out to per-track runtimes.

Each enabled track becomes a private `TrackRuntime` instance that owns:

- Its own plugin chain instances
- A `TrackLatencyPlan` with its delay and block size
- An output timeline, unless it is a Realtime track
- Scratch buffers
- Dropout counters

Track latency class changes execution strategy:

- `realtime` processes within the hardware callback. Helper threads share the work when one core would get tight. The callback waits for them, so this adds no delay.
- `buffered` processes on shared background workers in blocks of the hardware buffer. All of its delay is time to render.
- `broadcast` processes on shared background workers in large blocks, which save CPU. Part of its delay goes into collecting them.

`TrackLatencyPlan` derives these values when the engine starts. They depend on settings only and stay fixed while it runs. The delay is added latency: it comes on top of the hardware round trip, which Realtime tracks have too.

| Class | Added delay | Block | Time to render a block |
| --- | --- | --- | --- |
| `realtime` | 0 | Hardware buffer | Less than one hardware buffer, shared by all Realtime tracks |
| `buffered` | Buffer | Hardware buffer | The delay |
| `broadcast`, preroll 1 | Buffer | Half the buffer, rounded down | Delay − block + hardware buffer |
| `broadcast`, preroll 2 or 3 | Buffer × preroll | Buffer | Delay − block + hardware buffer |

Blocks are whole multiples of the hardware buffer and never smaller than it. The hardware buffer counts as time to render because the first part of a block is already collected by the input callback that Realtime tracks wait for, too.

The multi-track input callback captures all hardware input channels into per-channel buffers, then each track runtime reads only the configured channel span.

Enabled tracks must use exclusive output channels. The view model validates output routing before the engine starts, so each track writes only to its configured hardware output span and no final-stage track summing is expected.

Stereo support in multi-track mode is per-track. Plugin compatibility for mono versus stereo tracks is checked when each track runtime creates its Audio Unit instance.

Multi-track sessions can be saved, loaded, and tracked for unsaved changes. Closing the main window or quitting the app routes through `AppCloseCoordinator` so the user can save or discard changes.

The multi-track flow also exposes a local Companion control API at `http://127.0.0.1:52719` for tune key staging and apply actions. It binds to loopback unless network access is enabled in Setup; non-loopback clients then need a bearer token.

## Working on the project

Prefer changing view models when adjusting validation, persistence, session state, Companion control behavior, or UI-derived configuration.

Prefer changing controllers only for realtime audio behavior, device routing, or Audio Unit hosting.

Be careful with allocations, locks, and blocking work inside Core Audio callbacks. The existing design pushes buffered/non-realtime work onto worker threads and uses `AudioTimeline` to cross thread boundaries.

For session and preset persistence work, prefer `ManagedSessionStore.swift` and the related `MultiTrackViewModel` entry points rather than adding ad hoc filesystem access in views.

The Xcode project is generated from `project.yml`. If you need to modify project structure or build settings, update `project.yml` first and regenerate `SimpleAUHost.xcodeproj`.
