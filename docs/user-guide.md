# Complete user guide

This guide covers the complete SimpleAUHost app workflow. It is written for both the person who prepares the audio system and the person who runs a show.

## Core concepts

### Shows

A show is the complete saved working state:

- selected audio interface and hardware buffer;
- buffered and broadcast processing sizes;
- mono/stereo tracks and enabled state;
- input and output routing;
- latency class per track;
- ordered Audio Unit chains and saved plugin state;
- tune enabled state, applied/staged key, setlist, song notes, and per-track tune strength.

Show files use `.sahsession`. Managed shows live in `~/Music/SAH/Sessions`.

### Tracks and exclusive outputs

Each enabled track reads one mono channel or two consecutive stereo channels. It writes to one mono output or a consecutive stereo pair.

Enabled tracks may share input channels, but they may not share output channels. SimpleAUHost validates exclusive outputs before starting because it does not sum tracks at the final hardware output.

A new track is given the first output channel(s) no other track uses. If every placement would collide with an enabled track, the new track's output stays empty (**—**) and the track starts switched off, so the rest of the show can still run. Free an output on another track, then pick one in the new track's **Out** menu.

### The top bar

The top bar is always visible:

- **Left:** the show name, a dot when there are unsaved changes, and icons for **New** (⌘N), **Open** (⌘O), **Save** (⌘S), and **Save As** (⇧⌘S). Hover any icon for its name.
- **Center:** the Perform, Rack, Show, and Setup workspaces.
- **Right:** an engine status light (grey stopped, green running, amber after dropouts) with the latest status text, the inspector toggle while Rack is open, and the play/stop button.

### Engine state

The top-right play/stop button starts and stops the shared audio engine. Device selection, routing, track structure, insert selection, latency sizes, and similar structural changes are locked while running. Live plugin parameters, tuning controls, setlist selection, and saving remain available.

If startup validation fails, the app presents the complete list of problems to correct.

## Perform

![Perform workspace with tuner tracks, saved shows, global key controls, and an editable setlist](images/perform.jpg)

Perform is the normal operator workspace. The left side lists tuner tracks and saved shows; the right side holds the global tune, key, and setlist controls.

### Tuner tracks

A row appears for every track containing a recognized Waves Tune Real-Time or Simple Live Tune insert. A green dot means the track is enabled; a grey dot and dimmed name mean it is switched off.

Each row has these strength choices:

| Choice | Behavior |
| --- | --- |
| **Fast** | Stronger/faster correction using a predefined speed and transition pair. |
| **Standard** | General-purpose predefined correction. |
| **Slow** | More gradual predefined correction. |
| **Custom** | Leaves the tuner's current speed and transition values unchanged. |

When the engine is running, Fast/Standard/Slow are applied directly to supported tuner instances on that track. When stopped, the choice is saved and applied at the next start. If live parameter values do not match a preset, the app reports Custom.

### Global tune control

The header shows how many recognized tuner inserts run on enabled tracks, or a warning when there are none. The power button beside **Tune** bypasses or enables all recognized running tuner instances; it is highlighted while tuning is active. The state is also stored with the show.

Below the header, the large key readout shows the applied key. When a different key is staged, the readout shows both, for example **C Major → D Major**, and **Apply** becomes available.

### Build and edit a setlist

Choose **+** in the Setlist header (or **Add the first song** in an empty setlist). A new row is appended directly in the list:

- its title field is focused, so you can type the name right away (an empty title displays as "Song N");
- it takes the key currently set on the key controls;
- its key editor opens inline below the row.

Adding a song does not select it or change the applied key, so the setlist can be extended during a show without affecting live correction.

Each song row supports:

- select and apply with the song number (the current song shows ▶ and an accent bar);
- edit the title and free-form notes directly in the row;
- click the key on the right to open or close the inline key editor;
- on hover, or with a right-click: move up or down, duplicate directly after the source song, and remove.

Editing the key of a song that is not current only changes the stored key. Editing the current song's key stages the new key, so the readout shows the pending change until you choose **Apply**.

Selecting a song immediately copies its saved key to both Staged and Applied. If the engine is running, the key is sent to all recognized tuner instances. The previous/next buttons stop at the beginning and end of the list; they do not wrap.

Song and setlist edits are show changes. Save the show to retain them.

### Stage and apply a key

The key controls let you prepare a change without applying it:

1. Choose Chromatic, Major, or Minor.
2. Choose a note letter and a valid flat/natural/sharp spelling.
3. Confirm the staged key shown to the right of the arrow in the key readout.
4. Choose **Apply** (⌘↩) to make it active on all supported tuners.

The store icon next to **Apply** replaces the selected song's key with the staged value. Storing a song key also selects and applies that song.

Chromatic ignores the displayed root operationally. Unsupported spellings such as C-flat, E-sharp, F-flat, and B-sharp are not selectable.

### Key Panic

**Panic** in the top-right corner of the tune controls immediately changes the active scale to Chromatic while preserving the currently applied root internally. Use it when a wrong diatonic key is causing obviously incorrect correction. It does not bypass tuning.

### Show actions and saved shows

Show-file actions live in the top bar and work from every workspace:

- **New** (⌘N) resets to a new untitled show.
- **Open** (⌘O) loads a `.sahsession` from any accessible location.
- **Save** (⌘S) updates the current file, or opens Save As for a new/template show.
- **Save As** (⇧⌘S) writes a new show file.

The **Shows** list on Perform and Show contains every file in `~/Music/SAH/Sessions`, newest first. Click a row to load that show; the current show is highlighted.

New, Open, and loading from the list are disabled while the engine is running. Unsaved changes require confirmation before replacement.

## Rack

![Rack workspace with mono tracks, routing, insert chains, and a live embedded plugin editor](images/rack.jpg)

Rack is where the technical show configuration is built.

### Add and configure tracks

Choose the **+** column to the right of the last track strip, or press ⌘T. The new track appears in that position, is selected, and uses the same mono/stereo layout as the last track; its output is assigned as described in [Tracks and exclusive outputs](#tracks-and-exclusive-outputs).

Every track strip provides:

- editable track name;
- a power button that enables or disables the track (a disabled strip is dimmed);
- a **Mono / Stereo** layout switch;
- **In.** Starting hardware input channel.
- **Out.** Starting hardware output channel.
- **Mode.** Realtime, Buffered, or Broadcast/Post, with the calculated latency below it.

Stereo selections consume the displayed start channel and the following channel, shown as for example `3–4`. An invalid route turns amber and shows a warning icon; hover the icon for the reason. Changing layout may cause channel selections to be clamped to valid ranges.

The **…** button on each strip, also available by right-clicking the strip, holds the track actions: copy and paste effects, chain and parameter presets, and **Remove Track**. A new show always retains at least one track.

### Build an insert chain

1. Choose **+ Insert** below the track's inserts.
2. Click the insert's name (an empty insert reads *Empty*).
3. Type to search the discovered Audio Unit list, then click a plugin or press Return to take the first match. **None** clears the insert.
4. Repeat to build the chain in signal-flow order.

Click an insert to select it; the selected insert has an accent bar and its editor shows in the inspector. Hovering an insert, or right-clicking it, reveals:

- up/down arrows to change processing order;
- a button to open a loaded plugin's editor in its own window;
- remove.

Track structure and insert choices can be changed only while stopped.

### Embedded and pop-out editors

Select a track and insert, start the engine, and leave the inspector in plugin mode to embed the live Audio Unit editor. The editor is unavailable while stopped because no live instance exists; the inspector offers a **Start** button instead. For a track without inserts or an empty insert, it offers **Add Insert** or **Choose Plugin…**.

The inspector header lets you:

- switch between the plugin editor (dial icon) and compact Tune Control (tuning-fork icon);
- open the current plugin editor or Tune Control in a separate window.

The sidebar icon in the top bar shows or hides the inspector.

Plugin parameters changed through the live editor are captured when the show or a preset is saved.

### Copy and paste processing

**Copy Effects** in the track's **…** menu stores the source track's complete insert list and plugin states in memory. **Paste Effects** replaces the destination track's processing with a fresh copy of that list.

Paste is available only while stopped. The copied processing is temporary and exists only in the running app; use a chain preset for reusable storage.

### Chain presets

**Save Chain Preset…** and **Load Chain Preset…** in the track's **…** menu save and load `.sahchain` files in:

```text
~/Music/SAH/Chain Presets
```

A chain preset contains the track layout requirement, complete insert order, plugin identities, and saved plugin state. Loading replaces the destination track's entire chain. Mono presets require a mono destination and stereo presets require stereo.

### Parameter presets

**Save Parameter Preset…** and **Load Parameter Preset…** in the track's **…** menu save and load `.sahparams` files in:

```text
~/Music/SAH/Parameter Presets
```

A parameter preset stores plugin state without replacing the chain. The destination must have the exact same non-empty plugins in the exact same order. This makes parameter presets suitable for alternate settings of one established chain.

Parameter state can be saved and loaded while running. The app reports plugins that reject live state restoration.

### Tuning inspector

Switch the Rack inspector to Tune Control for the same global tune and editable setlist controls used in Perform. The separate-window button opens Tune Control in a floating utility window, useful when adjusting plugins and tuning side by side.

## Show

![Show workspace with session management, status, warnings, and live diagnostics](images/show.jpg)

Show combines the saved-show list with a technical health view.

### Saved shows

The left column lists all managed shows, newest first. See [Show actions and saved shows](#show-actions-and-saved-shows) for their behavior.

### Status

The Status section shows whether the engine is running, the latest status message (including live errors such as a plugin rejecting a preset), and how many tracks are enabled out of the total.

### Warnings

Below the status, Show lists current session warnings, including invalid input/output spans and overlapping output ownership. Treat warnings as blockers for a reliable show even when they concern a currently disabled path that may later be enabled.

### Diagnostics

Turn on **Live** in the Diagnostics header to publish and display live telemetry:

| Metric | Meaning |
| --- | --- |
| **Dropouts** | Engine underrun/overrun events detected by the host. |
| **Dropped Frames** | Frames lost during those events. |
| **Callbacks** | Observed input/output hardware callback frame sizes. |
| **Ring** | Peak input/output ring-buffer occupancy. |
| **Workers** | Background worker shard count, render time, utilization, and wakeups. |
| **Realtime** | Realtime track count and render average/peak. |
| **Buffered** | Buffered track/shard load and timing. |
| **Broadcast** | Broadcast/Post track/shard load and timing. |

The reset icon next to **Live** clears accumulated dropout and dropped-frame counters.

Diagnostics publishing is active only while Show is selected, diagnostics are visible, and the engine is running. This avoids unnecessary UI telemetry work during normal Perform operation.

## Setup

![Setup workspace with the shared interface, hardware and internal buffers, startup settings, and Companion status](images/latency-setup.jpg)

### I/O setup

All tracks share one **Interface**. The picker shows the interface sample rate. Use the rescan icon next to it after connecting, disconnecting, or reconfiguring hardware.

Choose a supported **Buffer size** from the menu, or type a custom frame count within the displayed allowed range and press Return. Smaller buffers reduce latency but leave less processing time; larger buffers increase stability and latency.

Device and buffer changes require the engine to be stopped.

### Latency classes and internal buffers

Each track uses one execution strategy:

| Class | Processing behavior | Typical use |
| --- | --- | --- |
| **Realtime** | Runs on the hardware callback cadence. | Live pitch correction, monitoring, latency-sensitive effects. |
| **Buffered** | Runs on a background worker in larger blocks. | Heavier effects where some added latency is acceptable. |
| **Broadcast/Post** | Uses a larger worker block plus configurable safety preroll. | Stream, record, mastering, or post paths that favor resilience over immediacy. |

Realtime block size always equals the hardware buffer. Buffered and Broadcast/Post sizes must be whole multiples of the hardware buffer. Their values must also be at least one hardware buffer. Type a value and press Return to apply it; a confirm button appears next to a field while its typed value differs from the applied one.

**Broadcast preroll** chooses 1x, 2x, or 3x of the Broadcast/Post internal block. More preroll adds safety and latency.

The latency readout in Rack includes the selected buffering strategy and reported plugin latency. Always validate timing in the real signal path; plugin look-ahead can add latency beyond the host buffers.

### Choosing buffer values

A practical starting point is:

- Hardware: 32 to 64 frames for live monitoring, or 96 to 192 when stability matters more.
- Buffered: 2x to 4x the hardware buffer.
- Broadcast: 4x to 16x the hardware buffer.
- broadcast preroll: 1x, increasing only if that path needs more protection.

These are starting points, not guarantees. Plugin cost, channel count, interface drivers, and the Mac determine stable values. Use Show diagnostics during a realistic rehearsal.

## Startup and template workflows

Setup can automate recurring events.

### Start with a new show

In **On Launch**, leave **Open a show** off. The app starts with an untitled show.

### Open the last saved show

1. Enable **Open a show**.
2. Choose **Last Saved**.

The most recently saved show path is remembered. If that file moves or is deleted, Setup shows its name in amber with a warning icon.

### Open a specific show

1. Enable **Open a show**.
2. Choose **Specific**.
3. Choose **Choose…** and select a `.sahsession`.

Use the **×** button next to it to clear the saved path.

### Protect a prepared show as a template

Enable **Open as template** for a specific startup show. At launch, its complete configuration loads, but it has no current save target. Therefore **Save** opens Save As and cannot overwrite the source template accidentally.

A good recurring-event workflow is:

1. The administrator maintains `Venue Template.sahsession`.
2. The operator launches into that template.
3. The operator updates the event setlist.
4. The operator saves a dated copy such as `Sunday 2026-08-02.sahsession`.

### Open Perform and start automatically

- **Start in Perform** skips directly to the operator workspace.
- **Engine: Start automatically** attempts to start after the startup show has loaded.

Automatic start still performs normal permission, device, routing, buffer, and plugin validation. For unattended operation, thoroughly rehearse the exact saved show and hardware state first.

## Saving, loading, and unsaved changes

A dot next to the show name in the top bar means the in-memory show differs from the saved file.

- Loading another show or creating a new one asks before discarding unsaved work.
- Closing the main window or quitting asks whether to save or discard unsaved work.
- Saving while running captures current live plugin states first.
- Loading, New Show, structural edits, and most setup changes require the engine to be stopped.

If a loaded show references an unavailable audio-device UID, SimpleAUHost reports the missing interface and offers Retry after the device is connected.

## Supported centralized tuning plugins

### Waves Tune Real-Time

Waves Tune Real-Time is a separately installed and licensed commercial Audio Unit. SimpleAUHost recognizes it and controls:

- bypass;
- Scale Root;
- Scale Type;
- Tune Speed;
- Note Transition.

The centralized controls modify parameters directly; they do not depend on plugin scenes or snapshots.

### Simple Live Tune

Equivalent bypass, key, scale, retune-speed, and note-transition mapping exists for [Simple Live Tune](https://github.com/staubichsauger/simple-live-tune), a free pitch-correction plugin. Download it from its [GitHub releases](https://github.com/staubichsauger/simple-live-tune/releases) and copy `Simple Live Tune.component` to `~/Library/Audio/Plug-Ins/Components/`.

Other Audio Units can be hosted normally in Rack but do not appear as centralized tuning instances.

Waves and Waves Tune Real-Time are trademarks of Waves Audio Ltd. SimpleAUHost is independent and is not affiliated with, sponsored by, or endorsed by Waves Audio Ltd.

## File locations and extensions

| Content | Default folder | Extension |
| --- | --- | --- |
| Shows | `~/Music/SAH/Sessions` | `.sahsession` |
| Chain presets | `~/Music/SAH/Chain Presets` | `.sahchain` |
| Parameter presets | `~/Music/SAH/Parameter Presets` | `.sahparams` |

The files are human-readable, versioned JSON, but normal editing should be done in the app. Back up the entire `~/Music/SAH` folder to preserve shows and presets.

## Companion

The local API starts with the app and listens at `http://127.0.0.1:52719`. It is intended for Companion running on the same Mac. See [Bitfocus Companion and Stream Deck](companion.md) for module installation, actions, feedbacks, variables, and API details.
