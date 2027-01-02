# Features

A concise feature inventory for SimpleAUHost. For step-by-step workflows, see the [User Guide](docs/user-guide.md).

## Multi-track audio rack

- Multiple independent mono or stereo tracks
- Per-track hardware input and output routing (exclusive outputs, shared inputs allowed)
- Ordered Audio Unit insert chains per track
- Live embedded and pop-out plugin editors
- Per-track latency classes:
  - **Realtime** — runs directly on the hardware audio callback and adds no latency
  - **Buffered** — runs on a background worker with a fixed added latency of exactly the set buffer, all of it time to render
  - **Broadcast/Post** — runs on a background worker in large blocks, with a fixed added latency of the set buffer × preroll (`1×`–`3×`)
- Live diagnostics for dropouts, exact added latency, and render time, with a recommended buffer size when audio was late
- Event log of late audio, device problems, restarts, and plugin failures

## Audio engine

- Direct Core Audio device hosting via AUHAL (one shared I/O device)
- Automatic discovery of installed macOS Audio Unit effects
- Hardware buffer size selection (preset or custom) within the device's supported range
- Lock-free worker-thread processing for non-realtime tracks
- Optional rendering of Realtime tracks on several cores without extra delay
- Automatic restart if the interface is unplugged or reconfigured
- Plugins that hang or produce invalid audio only affect their own track, except when they block the audio thread

## Shows, presets & startup automation

All managed files are stored under `~/Music/SAH`:

- **Shows (`.sahsession`):** `~/Music/SAH/Sessions`
- **Chain presets (`.sahchain`):** `~/Music/SAH/Chain Presets`
- **Parameter presets (`.sahparams`):** `~/Music/SAH/Parameter Presets`

Workflow support:

- Save, Save As, and one-click loading from the managed Shows list
- Copy and paste full track effect chains in memory
- Reusable full-chain presets and live-loadable parameter-only presets
- Unsaved-change tracking and close/quit protection
- Startup automation: open last saved or a specific show, protect a startup show as a template, launch directly into **Perform**, and auto-start the engine
- Automatic relaunch after a crash, restoring unsaved changes, restarting the engine, and continuing any active recording

## Perform track controls

- Mono and stereo input/output meters with peak hold and click-to-clear **CLIP** indicators
- Pre-plugin input trim from −12 to +12 dB by vertical drag or text entry, plus independent output mute. Both settings are saved with the show.
- Tune speed and transition values beside the track name for supported tuning presets
- Momentary output loudness in LUFS over 400 ms for **Broadcast/Post** tracks
- [Track controls and meter guide](docs/user-guide.md#track-controls-and-meters)

## Live tuning & Bitfocus Companion

- Centralized **Perform** workspace for live tuning without opening plugin windows
- Direct parameter-level integration with **Waves Tune Real-Time** and **Simple Live Tune**
- Global tune on/off, **Key Panic** (instant Chromatic fallback), and per-track strength presets (**Fast**, **Standard**, **Slow**, **Custom**)
- Ordered show setlist with song titles, notes, keys, direct selection, and next/previous stepping
- Optional **ChurchTools** integration to import service setlists and refresh agenda updates live (with macOS Keychain token storage, arrangement/note key parsing, and preservation of local soundcheck edits)
- Optional **auto record** that starts and stops multitrack recording from ChurchTools service times, with adjustable buffers
- Staged key editing with one-click **Apply** (`⌘↩`)
- Local HTTP control API on `http://127.0.0.1:52719`, with optional token-protected access from other computers
- Dedicated Bitfocus Companion module (`companion/simple-au-host/`) with track mute, trim nudges, clip reset, signal and clip feedback, and per-track peak variables — see [docs/companion.md](docs/companion.md)

## Requirements & constraints

- macOS 14 Sonoma or newer
- Microphone permission required before starting audio
- Input and output channels must come from the same selected Core Audio device
- No built-in sample-rate conversion
