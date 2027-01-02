# User Guide

This guide covers every workspace, control, and workflow in SimpleAUHost—from building an audio rack to running a live show with templates and setlists.

## Contents

- [Core concepts](#core-concepts)
- [Perform (Operator workspace)](#perform)
- [Rack (Audio rig workspace)](#rack)
- [Show (Health & diagnostics)](#show)
- [Setup (Hardware, buffers & automation)](#setup)
- [Startup & template workflows](#startup-and-template-workflows)
- [Supported tuning plugins](#supported-tuning-plugins)
- [Files & backups](#files-and-backups)

---

## Core concepts

### Shows

A **show** (`.sahsession`) saves your complete setup in one file:

- Selected audio interface, hardware buffer size, and internal buffer sizes
- All tracks (mono/stereo, enabled state, input/output channels, latency class)
- Every plugin chain and its saved plugin settings
- Global tune state, applied/staged key, per-track tune strength, and your full setlist (song names, notes, and keys)

Managed shows live in `~/Music/SAH/Sessions`.

### Tracks and exclusive outputs

Each track reads one mono channel or a consecutive stereo pair (like `3–4`) and writes to one mono output or consecutive stereo pair.

- **Inputs can be shared:** Multiple tracks can listen to the same input channel.
- **Outputs must be exclusive:** No two enabled tracks can target the same output channel, because SimpleAUHost routes tracks directly to hardware outputs without summing them.

When you add a new track, SimpleAUHost automatically picks the first unused output channel(s). If all outputs are already taken, the new track starts disabled with an empty output (**—**) so your show keeps working until you free a channel and assign one in its **Out** menu.

### The top bar

The top bar stays visible across every workspace:

- **Left:** Current show name (with a dot when there are unsaved changes), plus **New** (`⌘N`), **Open** (`⌘O`), **Save** (`⌘S`), and **Save As** (`⇧⌘S`).
- **Center:** Workspace tabs — **Perform**, **Rack**, **Show**, and **Setup**.
- **Right:** Engine status dot (grey = stopped, green = running, amber = dropouts detected) with the latest status message, the **Inspector** toggle (when in **Rack**), and the **Play / Stop** button.

### Engine lock

While the audio engine is **running**, structural controls are intentionally locked so nothing can break mid-show:

- **Locked while running:** Device selection, buffer sizes, adding/removing/routing tracks, changing plugins, loading shows, and creating a new show.
- **Always available:** Live plugin editors, tuning controls, setlist editing and stepping, parameter presets, and saving the show.

If validation fails when you press **Play**, SimpleAUHost shows the full list of issues to fix at once.

### Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘N` | New show *(while stopped)* |
| `⌘O` | Open show… *(while stopped)* |
| `⌘S` | Save show |
| `⇧⌘S` | Save show as… |
| `⌘T` | Add track *(in Rack, while stopped)* |
| `⌥⌘I` | Show or hide the inspector *(in Rack)* |
| `⌘↩` | Apply staged key |

---

## Perform

![Perform showing inline tune settings, trim fields, input and output meters, and two broadcast LUFS readings](images/perform.png)

*Example layout with simulated tracks and meter readings.*

The left pane lists all tracks and saved shows. The right pane contains global tuning, key selection, and the setlist.

### Track controls and meters

A green dot marks an enabled track, red marks a muted track, and grey marks a disabled track. You can adjust trim and mute while audio is running. Save the show with `⌘S` to keep those settings. Older shows open with 0 dB trim and mute off.

| Control | How to use it |
| --- | --- |
| **TRIM** | Drag up to raise input gain or down to lower it in 0.5 dB steps. Click to type a value from −12 to +12 dB and press Return. Escape cancels the edit. Right-click to reset to 0 dB. |
| **IN** | Check the signal after trim, before plugins. Stereo tracks show two bars. The peak marker briefly holds the highest level. |
| **OUT** | Compare the output after plugins and mute with the input. If only OUT clips, check gain inside the plugin chain. |
| **MUTE** | Silence the track output. The input meter stays active, so you can check a source before unmuting. |
| **CLIP** | Lights when either meter reaches 0 dBFS. Reduce the gain, then click **CLIP** to clear the warning and check whether it returns. |

### Broadcast loudness

Choose **Broadcast/Post** in **Rack** to see momentary **LUFS** in the track header. The reading covers the last 400 ms of output after plugins and mute. Use it to compare short passages. It does not measure integrated loudness for the whole show. A dash appears before the first full window and when the output falls silent.

### Tuning presets

Tracks with **Waves Tune Real-Time** or **Simple Live Tune** show a preset selector in the header. The speed and transition values appear beside the track name when available. In a narrow pane, use the preset menu.

| Preset | What it does |
| --- | --- |
| **Fast** | Tighter, faster pitch correction. |
| **Standard** | Balanced, general-purpose correction. |
| **Slow** | Gentler, more natural correction. |
| **Custom** | Keeps whatever speed and transition values are currently set in the plugin. |

When the engine is running, **Fast**, **Standard**, and **Slow** update the plugin immediately. When stopped, your choice is saved and applied the next time you press **Play**. If you tweak speed or transition manually in the plugin editor so it no longer matches a preset, the track displays **Custom**.

### Global tune & Key Panic

- **Tune power button:** Enables or bypasses all recognized tuning plugins at once. The header below shows how many active tuners are connected (or a warning if none are loaded on enabled tracks).
- **Panic button:** Immediately switches all active tuners to **Chromatic** mode (while keeping your previous root note internally). Use **Panic** anytime a wrong key causes unwanted pitch pulling—it stays tuned chromatically rather than bypassing tuning completely.

### Stage and apply a key

You can queue up the next key without affecting live audio until you are ready:

1. Pick **Chromatic**, **Major**, or **Minor**.
2. Pick a note letter and accidental (flat, natural, or sharp). *(Unsupported spellings like C♭, E♯, F♭, and B♯ are disabled automatically. In Chromatic mode, the root note is ignored.)*
3. Check the large key readout—when your staged key differs from the live key, it displays both (for example, **C Major → D Major**).
4. Click **Apply** (or press `⌘↩`) to push the staged key live to all active tuners.

Click the **Store** icon next to **Apply** to save the staged key into the currently selected song (this also selects and applies that song).

### Build and run a setlist

Click **+** in the **Setlist** header (or **Add the first song** when empty) to append a new song:

- The title field focuses automatically so you can type right away (blank titles show as *Song N*).
- It inherits the key currently shown in the key controls and opens its inline key editor below the row.
- Adding a song never changes the live key, so you can safely add or edit songs mid-show.

On each song row, you can:

- **Click the song number** to select the song and apply its key immediately (the active song shows `▶` and an accent bar).
- **Edit the title and notes** directly inline.
- **Click the key on the right** to open or close that song's inline key editor.
- **Hover or right-click** to move up/down, duplicate right after the song, or remove it.

> [!NOTE]
> Editing an unselected song's key only updates that song. Editing the *active* song's key stages the change so you can verify it before clicking **Apply**.

Use the **Previous** (`‹`) and **Next** (`›`) buttons in the Setlist header to step through songs. Selecting a song immediately applies its key to all running tuners. Stepping stops at the first and last song (it does not wrap).

Remember to press `⌘S` to save setlist edits to your show file.

### Import and refresh a setlist from ChurchTools

If your team plans services in **ChurchTools**, you can pull your ordered song list and keys straight into **Perform** (configure your server and login token once under [Setup > ChurchTools](#churchtools)):

1. Click the **Import from ChurchTools** (calendar) button in the **Setlist** header (or **Import from ChurchTools…** when the setlist is empty).
2. Pick a service from the upcoming events list (`Next 14 days` or `±30 days`) to preview its ordered songs, parsed keys, and notes.
3. Review any key hints:
   - Keys are resolved in order: **ChurchTools song key** → **arrangement name** (supporting patterns like `In D`, `G-Dur`, `B-Dur`, and uppercase Major / lowercase Minor such as `In a` → `A Minor`) → **Chromatic** (marked with an amber warning icon if no key is found).
   - If an agenda item's note specifies a *different* key (for example `in G#`), an inline checkbox lets you choose whether to use the note override or keep the arrangement key.
   - Standalone key-only lines in ChurchTools notes (like `in D` or `in Bm (Hm)`) are stripped from the Notes field automatically, and multi-line notes are flattened cleanly.
4. Click **Import Setlist** (or **Replace Setlist** if songs already exist). While the engine is stopped, Song 1 is armed automatically; while running, your live key stays untouched until you select or step to a song.

Once imported, a linked-event bar appears at the top of the setlist with a one-click **Refresh** button:

- **Refresh** pulls last-minute song additions, removals, reordering, and key/note updates from ChurchTools without touching the live applied key.
- Any keys, titles, or notes you edited locally during soundcheck—as well as manually added songs—are preserved across refreshes.
- Click **×** on the linked-event bar to unlink the setlist from ChurchTools.

### Loading saved shows

The **Shows** list (in both **Perform** and **Show**) displays every `.sahsession` file in `~/Music/SAH/Sessions`, newest first. Click any show to load it (the engine must be stopped). If you have unsaved changes, SimpleAUHost asks before replacing them.

---

## Rack

![Rack workspace with mono tracks, routing, insert chains, and a live embedded plugin editor](images/rack.jpg)

**Rack** is where you build and wire your audio setup.

### Add and configure tracks

Click the **+** column to the right of the last track (or press `⌘T`) to add a track. It inherits the previous track's mono/stereo layout and automatically claims the next available output channel(s).

Each track strip contains:

- **Track name** — Click to rename.
- **Power button** — Enable or disable the track (disabled tracks are dimmed).
- **Mono / Stereo** — Switch channel layout. Stereo tracks use two consecutive channels (e.g., `3–4`). Changing layout clamps channel numbers to valid ranges if needed.
- **In / Out** — Hardware input and output channels. Invalid or conflicting routes turn amber with a warning icon (hover the icon for details).
- **Mode** — Choose **Realtime**, **Buffered**, or **Broadcast/Post**. The calculated track latency appears right below.
- **Track menu (`…` or right-click)** — Copy/paste effects, save/load chain and parameter presets, or **Remove Track**. *(A show always keeps at least one track.)*

### Build an insert chain

1. Stop the engine.
2. Click **+ Insert** at the bottom of a track.
3. Click the new *Empty* slot, type to search your installed Audio Units, and click a plugin (or press `Return` to pick the first match). Pick **None** to clear a slot.
4. Repeat to build your signal chain from top to bottom.

Click an insert to select it and view it in the inspector. Hover or right-click any insert to **move it up/down**, **pop out its editor window**, or **remove it**.

### Live plugin editors & inspector

With the engine running, click any loaded insert to open its live editor in the right-hand inspector. (While stopped, no live plugin instance exists, so the inspector shows a **Start** button instead.)

From the inspector header, you can:

- Switch between the **Plugin Editor** (dial icon) and compact **Tune Control** (tuning-fork icon).
- Pop out either the plugin editor or Tune Control into its own floating window.
- Hide the inspector to give the rack the full window width.

Use the sidebar button in the top bar (or press `⌥⌘I`) to show or hide the inspector. The app remembers your choice the next time it opens. Any parameter tweaks you make in a live editor are automatically captured when you save the show or a preset.

### Copy, paste, and presets

SimpleAUHost gives you three ways to reuse track processing (all found in a track's **…** menu):

| Tool | What it saves | Works while running? | Requirements |
| --- | --- | --- | --- |
| **Copy / Paste Effects** | Full plugin chain + settings (in memory only) | Copy: Yes · Paste: No | Temporary until you quit the app |
| **Chain Preset (`.sahchain`)** | Track layout, plugin list & order, and all settings | Save: Yes · Load: No | Destination track must match Mono/Stereo |
| **Parameter Preset (`.sahparams`)** | Plugin settings only (keeps existing chain) | Save: Yes · Load: Yes | Destination must have the exact same plugins in the exact same order |

> [!TIP]
> Use **Chain Presets** to build a reusable library of vocal or mastering chains. Use **Parameter Presets** to swap settings live on an existing chain. If a plugin rejects live parameter loading, SimpleAUHost reports it in the status bar—stop the engine and load it again.

---

## Show

![Show workspace with session management, status, warnings, and live diagnostics](images/show.jpg)

**Show** pairs your saved-shows list with a live health dashboard.

- **Shows (left):** Same managed show list as Perform—click any show while stopped to load it.
- **Status:** Shows whether the engine is running, the latest status or error message, and how many tracks are enabled.
- **Warnings:** Lists every active configuration warning (such as invalid channels or overlapping outputs). Fix all warnings before a live event—even on disabled tracks you might turn on later.
- **Diagnostics:** Turn on **Live** to monitor real-time engine health while running, and click the reset icon to clear dropout counters.

| Metric | What it tells you |
| --- | --- |
| **Dropouts** | Times audio was not ready and became a short gap. |
| **Dropped frames** | Total audio frames lost during those dropouts. |
| **Callbacks** | Observed hardware input/output callback frame sizes. |
| **Realtime** | Active Realtime tracks, added delay (always 0), and the cores they use. |
| **Buffered** | Buffered tracks and their exact added delay, in frames and milliseconds. |
| **Broadcast/Post** | Broadcast/Post tracks and their exact added delay. |

Each class also shows how much time it needed at most, such as `used 48 of 128 fr`. If a class needs more than it has, its audio drops out and a **buffer recommendation** appears below the metrics. SimpleAUHost never changes a buffer on its own.

- **Events:** Lists late audio with the recommended buffer size, device problems, restarts, and plugins that stopped responding or produced invalid audio. The magnifier button shows the log in Finder (`~/Library/Logs/SimpleAUHost/engine.log`). At 2 MB, which is well over 10,000 events, it becomes `engine.previous.log` and a new one starts. Events are recorded even while **Live** is off.

> [!NOTE]
> Live telemetry only runs while the **Show** tab is open, **Live** is switched on, and the engine is running—so it adds zero overhead while you are in **Perform**.

---

## Setup

![Setup workspace with the shared interface, hardware and internal buffers, startup settings, and Companion status](images/latency-setup.jpg)

### Audio interface & hardware buffer

All tracks share one **Interface** (displayed with its sample rate). Click the refresh icon next to the menu if you plug in, unplug, or reconfigure hardware.

Pick a **Buffer size** from the menu, or type a custom frame count within the supported range and press `Return`. Smaller buffers give lower latency; larger buffers give more stability. Stop the engine to change device or buffer settings. If the interface does not accept the size, the engine does not start and tells you which size the interface is using.

### Latency classes & internal buffers

SimpleAUHost lets low-latency live tracks and heavy broadcast tracks coexist on the same hardware buffer:

| Class | Added latency | Plugins receive blocks of | Best for |
| --- | --- | --- | --- |
| **Realtime** | None | The hardware buffer | Live vocal tuning, stage monitoring, latency-critical paths |
| **Buffered** | The Buffered size | The hardware buffer | Heavy plugins or ones with uneven load, such as de-feedback, where a little extra latency is fine |
| **Broadcast/Post** | The Broadcast/Post size × preroll | Half the Broadcast/Post size at `1×`, the full size from `2×` | Livestream, recording, or mastering chains where latency doesn't matter |

**These sizes are added latency, not total latency.** Every track, including Realtime, has the round trip of your interface: the hardware buffer once at the input and once at the output, plus a fixed amount for the interface and its connection. Buffered and Broadcast/Post come on top of that:

| Hardware buffer `64` | Hardware buffers (in + out) | Added | Total, without the interface's fixed amount |
| --- | --- | --- | --- |
| Realtime | 128 | 0 | 128 frames (2.7 ms at 48 kHz) |
| Buffered `128` | 128 | 128 | 256 frames (5.3 ms) |
| Broadcast/Post `512`, preroll `1×` | 128 | 512 | 640 frames (13.3 ms) |

A smaller hardware buffer therefore lowers the total latency of every track, while the added latency stays the same. Only if a size is no longer a whole multiple of the new hardware buffer does the app adjust it, and **Setup** shows the new value. Plugins with internal look-ahead add their own latency as well.

- **The added latency is exactly what you set.** **Setup** shows it next to each field, and **Rack** shows it for each track (including plugin look-ahead while the engine runs). It is the same after every start and never grows while the engine runs. Audio that is not ready in time becomes a short, counted gap instead of extra delay.
- **Realtime** tracks share one hardware buffer of time. With **Render on several cores** (on by default), separate tracks render at the same time when one core would get tight. This does not change the delay. Plugins within one track always run one after another, so heavy AI/ML plugins such as de-feedback or noise reduction still belong on **Buffered** or **Broadcast/Post**. A Realtime track that is late can interrupt all tracks.
- **Buffered** gives plugins all of the added latency to render a block: `128` means 128 frames of time, whatever the hardware buffer. This absorbs plugins that are quick most of the time but need much longer now and then. It does not lower the CPU load, because the blocks are no larger than in Realtime. If a plugin is late anyway, Realtime tracks are not affected.
- **Broadcast/Post** collects large blocks first, which lowers the CPU load of many plugins. At `1×`, collecting uses up to half of the added latency and the rest is time to render. Each further **Broadcast preroll** step (`2×`, `3×`) adds another full buffer of latency. At `2×`, the blocks also grow to the full Broadcast/Post size, so about half of that extra buffer goes to render time. At `3×`, the block size stays the same, so all of that extra buffer is time to render.
- **Buffered** and **Broadcast/Post** sizes must be whole multiples of the hardware buffer (at least 1×). Broadcast/Post block sizes are rounded down to a multiple of the hardware buffer too. Type a number and press `Return` (or click the confirm button that appears when edited).

**Good starting points:**

- **Hardware buffer:** `32–64` frames for live monitoring, or `96–192` frames if you want extra headroom.
- **Buffered:** `2×` to `4×` the hardware buffer.
- **Broadcast/Post:** `4×` to `16×` the hardware buffer.
- **Broadcast preroll:** Start at `1×` and raise only if needed.

Always test your actual plugins during a rehearsal with **Show > Diagnostics** open.

### Companion status

**Setup > Companion** shows the local control API endpoint (`http://127.0.0.1:52719`) and its status (**Listening** when ready). Turn on **Allow access from other computers** to control the app from Companion on another computer using an access token, and select which networks it is available on. See the [Companion & Stream Deck guide](companion.md) for setup instructions.

### ChurchTools

Under **Setup > ChurchTools**, configure your connection once so operators can import and refresh setlists from **Perform**:

- **Server URL:** Your ChurchTools instance URL using `https://` (for example, `https://yourchurch.church.tools`).
- **Login token:** A ChurchTools person login token with read access to calendars, events, and agendas (`churchcal` + `churchservice` view/agenda permissions). Click **Save** or **Test** to verify the connection and store the token in **macOS Keychain**. The token is never written into `.sahsession` show files.
- **Filter:** Optional comma-separated calendar or event name filter (for example, `10:30, 5pm`). Leave blank to show all events.
- **Exclude:** Comma-separated words to skip placeholder items (defaults to `Platzhalter, Jingle`).

The same connection and filter supply the service times for [automatic recording](../README.md#record-services-automatically).

> [!NOTE]
> **macOS Keychain prompt:** When SimpleAUHost saves or reads your ChurchTools login token from macOS Keychain, macOS may ask for your Mac login password to grant access. Click **Always Allow** so you are not prompted again on every launch. Because SimpleAUHost is not yet notarized with Apple, macOS may ask once more after you install an updated build—click **Always Allow** again for the new version.

---

## Startup and template workflows

Under **Setup > On Launch**, you can automate how SimpleAUHost opens for recurring events:

- **Open a show → Off:** Always start with a blank untitled show.
- **Open a show → Last Saved:** Automatically reopen the most recently saved show. *(If that file was moved or deleted, its name appears in amber with a warning icon.)*
- **Open a show → Specific:** Click **Choose…** to pick a fixed `.sahsession` file (click **×** to clear it).
- **Open as template** *(with Specific selected)*: Loads the chosen show *without* linking it as the save target. When the operator presses **Save**, SimpleAUHost opens **Save As** so the master file can never be overwritten by accident.
- **Start in Perform:** Opens straight into the **Perform** tab.
- **Engine: Start automatically:** Starts the audio engine automatically right after loading the startup show. If the show's interface is not connected yet, SimpleAUHost waits for it. *(Permission and routing checks still run—always rehearse unattended startup first.)*
- **After a crash: Relaunch and continue** *(on by default)*: Opens SimpleAUHost again after a crash, with unsaved changes, and restarts the engine if it was running. It also relaunches when a plugin blocks all audio for 5 seconds. After three crashes within 10 minutes, the show opens but the engine stays off. **Quit** and **Force Quit** never relaunch.

### Recommended weekly / volunteer workflow

1. **Engineer:** Build, test, and save `Venue Template.sahsession`.
2. **Engineer:** In **Setup > On Launch**, select **Specific** → `Venue Template.sahsession`, check **Open as template**, and check **Start in Perform** (and **Start automatically** if desired).
3. **Operator:** Launch SimpleAUHost—the rig loads ready to go in **Perform**.
4. **Operator:** Enter the week's setlist and song keys, then press `⌘S` to save an event copy (for example, `Sunday 2026-08-02.sahsession`). The master template stays untouched.

### When something fails during a show

- **Interface unplugged, or its settings changed:** The engine restarts on its own with the same settings as soon as the interface is back. While waiting, the status bar shows why, and clicking **Stop** cancels the retries. An active recording continues in a new take once audio returns; while waiting, a manually started recording shows **REC waiting…** (click it to stop recording instead). SimpleAUHost never switches to another interface.
- **A plugin stops responding:** Usually only its track goes silent while the other tracks continue, and it comes back if the plugin recovers. If a **Realtime** plugin blocks the main audio thread for 5 seconds, all audio stops and SimpleAUHost relaunches (when **Relaunch and continue** is on).
- **A plugin produces invalid audio:** The signal is muted before it reaches an output, and the plugin is reset.
- **The app ends unexpectedly:** Unsaved changes are written about once a second. If the app did not relaunch itself, it offers to restore them the next time you open it. Changes in an open plugin editor are included once you close the editor.

### Unsaved changes & missing devices

- SimpleAUHost always prompts before discarding unsaved changes when loading a show, creating a new show, or closing/quitting the app.
- Saving while running automatically captures current live plugin states first.
- If a saved show references an audio interface that isn't connected, SimpleAUHost alerts you and offers **Retry** once you plug it back in.

---

## Supported tuning plugins

SimpleAUHost can host any macOS Audio Unit effect in **Rack**, and provides direct centralized tuning controls in **Perform** (and via Companion) for two plugins:

- **[Waves Tune Real-Time](https://www.waves.com/plugins/waves-tune-real-time)** *(commercial Audio Unit, installed and licensed separately)*
- **[Simple Live Tune](https://github.com/staubichsauger/simple-live-tune/releases)** *(free Audio Unit — copy `Simple Live Tune.component` to `~/Library/Audio/Plug-Ins/Components/`)*

For both plugins, SimpleAUHost directly controls **Bypass**, **Scale Root**, **Scale Type**, **Retune / Tune Speed**, and **Note Transition**—no plugin scenes or snapshot hacks required.

*Waves and Waves Tune Real-Time are trademarks of Waves Audio Ltd. SimpleAUHost is an independent project and is not affiliated with, sponsored by, or endorsed by Waves Audio Ltd.*

---

## Files and backups

| Type | Folder | Extension |
| --- | --- | --- |
| **Shows** | `~/Music/SAH/Sessions` | `.sahsession` |
| **Chain presets** | `~/Music/SAH/Chain Presets` | `.sahchain` |
| **Parameter presets** | `~/Music/SAH/Parameter Presets` | `.sahparams` |

All files are versioned, human-readable JSON (edit them in the app rather than by hand). To back up everything, copy the entire `~/Music/SAH` folder.
