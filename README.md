# SimpleAUHost

**A lightweight macOS Audio Unit host for live vocal tuning and parallel broadcast processing.**

SimpleAUHost is built for recurring live events—like church services, livestreams, and concerts—where one person prepares the audio rig and another runs the show.

- **Audio engineers** configure the interface, routing, plugin chains, per-track latency, and Stream Deck layout once.
- **Show operators** open a prepared show (or protected template), build the setlist, and run live tuning—without touching routing or opening a single plugin window.

![Perform with four vocal tracks and two stereo broadcast tracks](docs/images/perform.png)

*Example layout with simulated meter readings.*

---

## Documentation

| Guide | Best for |
| --- | --- |
| **[Getting Started](docs/getting-started.md)** | Installing the app, granting permissions, and building a safe first show in 5 minutes. |
| **[User Guide](docs/user-guide.md)** | Every workspace, control, preset type, template workflow, and keyboard shortcut. |
| **[Bitfocus Companion & Stream Deck](docs/companion.md)** | Installing the Companion module, building a button layout, and using the local HTTP API. |
| **[Troubleshooting](docs/troubleshooting.md)** | Quick fixes for startup, routing, plugins, tuning, dropouts, and Companion. |
| **[Documentation Hub](docs/README.md)** | Overview of all guides, workspaces, and operator roles. |

---

## Download & Install

1. Download `SimpleAUHost-macOS-App-<version>.zip` from the **[latest GitHub release](https://github.com/staubichsauger/simple-au-host/releases/latest)**.
2. Unzip the file and drag **SimpleAUHost.app** into your **Applications** folder.
3. Open the app and allow **Microphone** access when macOS asks (required for all audio input, including line inputs and audio interfaces).

> [!NOTE]
> **First-time macOS security prompt:** SimpleAUHost is not yet notarized with Apple, so macOS will block it on first launch. Only bypass this warning if you trust the download.
> - **Via System Settings:** Try opening the app once, then go to **System Settings > Privacy & Security**, scroll to **Security**, and click **Open Anyway**.
> - **Via Terminal:**
>   ```bash
>   xattr -dr com.apple.quarantine /Applications/SimpleAUHost.app
>   open /Applications/SimpleAUHost.app
>   ```

### Requirements

- **macOS 14 Sonoma** or newer
- **One audio interface** providing all input and output channels you need (SimpleAUHost uses a single shared device for I/O with no sample-rate conversion)
- **Audio Unit (`.component`) plugins** installed on your Mac, if you plan to host effects

---

## Why SimpleAUHost?

### Independent latency per track

Live vocal tuning needs ultra-low latency, while a livestream mastering chain needs headroom for heavy plugins. Forcing both onto one buffer size means either sluggish monitoring or broadcast dropouts.

SimpleAUHost lets you pick a latency class for each track:

- **Realtime** — Runs directly on the hardware buffer and adds no latency (live tuning, monitors).
- **Buffered** — Adds its buffer as latency and gives plugins all of it to render (heavy or uneven plugins, such as de-feedback).
- **Broadcast/Post** — Adds its buffer × preroll as latency and uses large blocks that save CPU (stream or mastering chains).

These values are **added latency**: they come on top of your interface's own round trip, which every track has. The added delay is exactly what you set and never drifts. See [how the classes work](docs/user-guide.md#latency-classes--internal-buffers).

If a plugin needs more time, the app recommends a buffer size instead of adding delay on its own.

![SimpleAUHost Setup view showing hardware buffer and per-class internal buffer sizes](docs/images/latency-setup.jpg)

### Live track controls

[Perform](docs/user-guide.md#track-controls-and-meters) shows every track. Drag **TRIM** up or down beside the input meter, or click to type a gain in dB. Compare input and output peaks, clear clip indicators, and mute individual outputs. **Broadcast/Post** tracks also show momentary LUFS in the header alongside the track controls.

### Centralized live tuning & setlists

Manage vocal tuning for every track from one clean **Perform** view—no plugin windows, no scene workarounds:

- Toggle tuning on or off globally, or hit **Panic** to drop immediately to Chromatic.
- Set per-track tuning strength (**Fast**, **Standard**, **Slow**, or **Custom**).
- Build an ordered setlist with song titles, notes, and keys saved right inside the show—or import and refresh it directly from **ChurchTools**.
- Step through songs or stage a new key before applying it live.

Direct parameter-level integration is built in for:

- **[Waves Tune Real-Time](https://www.waves.com/plugins/waves-tune-real-time)** *(commercial plugin, licensed separately)*
- **[Simple Live Tune](https://github.com/staubichsauger/simple-live-tune/releases)** *(free Audio Unit plugin)*

### Protected templates & hands-off startup

Set SimpleAUHost to open directly into **Perform**, load your show automatically, and even start the audio engine on launch. If the interface is unplugged or the app crashes, the audio restarts on its own.

Turn on **Open as template** for a trusted master show: operators get the exact routing and plugins every week, update the setlist, and save a separate dated copy—without ever overwriting the original.

### Record individual tracks

1. In **Rack**, select **Pre-FX** for the raw hardware input (for example, FOH) or **Post-FX** for the processed output (for example, broadcast). Click **R** on each enabled track you want to record. Save the show to remember these choices.
2. Start the engine and click **REC** in the top bar. The red timer stops the take without stopping the engine. Stopping the engine also ends the take.
3. Click the folder icon to open the take. Each track gets its own MP3. Existing processing latency is preserved.

**Setup → Recording** stores preferences on this Mac. The defaults are 320 kbps CBR (about 144 MB per track per hour), algorithm quality 2, joint stereo, automatic sample rate, unity gain and adaptive scheduling. Takes go under `~/Music/SAH/Recordings/` unless you choose another folder. A missing custom folder produces a recording error.

- **CBR** uses a fixed bitrate. **ABR** targets an average bitrate. **VBR** uses a quality target from 0 (highest) to 9 (smallest). Algorithm quality controls encoding effort separately.
- **Rack → MP3** follows Setup by default. Choose a bitrate to override one track. In ABR mode this changes the average target. In VBR mode that track switches to CBR. Overrides are saved with the show.
- Recording gain, filters, channel mode and sample rate affect the MP3 files only. Mono tracks stay mono. Automatic sample rate preserves 32, 44.1 and 48 kHz inputs. It uses 44.1 kHz for 88.2 and 176.4 kHz inputs and 48 kHz for other rates. LAME rounds custom filter cutoffs to its available frequency bands.
- Settings are locked during a take. You can change them between takes while the audio engine runs.

With adaptive scheduling the MP3 encoder uses Background QoS to favor efficiency cores on Apple silicon. macOS chooses the actual cores. If any recording buffer exceeds 50% capacity, the encoder switches to Utility QoS until all buffers are at or below 25%. Live audio priorities stay unchanged.

If the disk cannot keep up for about 20 seconds or a file fails, only that track's file ends. The other tracks continue, and a warning appears next to **REC**. Click it for details. Check the files before relying on an incomplete take. If the audio device fails, the recording continues in a new take once the engine is back.

#### Record services automatically

With [ChurchTools](docs/user-guide.md#churchtools) connected, turn on **Setup → Auto Record** to record each service from its planned start to its planned end. By default recording starts 5 minutes early and stops 15 minutes late. Both buffers are adjustable.

- SimpleAUHost must be open, the audio engine running and at least one track armed. Auto record never starts the engine. If something is missing, the calendar icon next to **REC** turns amber. Hover over it for details. Recording begins as soon as the problem is fixed.
- All services matching the ChurchTools **Filter** are recorded. Services whose buffered times overlap share one take.
- Service times refresh every 5 minutes, including during a take. If ChurchTools is unreachable, the last loaded times are used. After changing the server URL, click **Test** to confirm it before auto record connects.
- Stopping a take yourself skips the rest of that service. Stopping your own soundcheck take before the planned start does not. If you quit and reopen the app during a service, recording resumes. A take you start yourself is never stopped automatically.
- If a take fails, auto record tries again after 30 seconds in a new folder. The warning stays visible.

### Bitfocus Companion & Stream Deck

SimpleAUHost runs a built-in local API (`http://127.0.0.1:52719`) and ships with a dedicated **Bitfocus Companion** module. Adjust input trim, mute tracks, and clear clip indicators. Control tune on/off, key staging, Panic, and next/previous song straight from a Stream Deck, with live feedback and variables mirroring the app.

Download the matching `SimpleAUHost-Bitfocus-Companion-Module-<version>.tgz` from the [releases page](https://github.com/staubichsauger/simple-au-host/releases/latest) and follow the [Companion guide](docs/companion.md).

---

## Where your files live

All shows and presets are stored in your Music folder as human-readable JSON:

- **Shows (`.sahsession`):** `~/Music/SAH/Sessions`
- **Chain Presets (`.sahchain`):** `~/Music/SAH/Chain Presets`
- **Parameter Presets (`.sahparams`):** `~/Music/SAH/Parameter Presets`

---

## More Resources

- [Feature inventory](FEATURES.md)
- [Development & architecture](DEVELOP.md)
- [Companion module source](companion/simple-au-host/README.md)

---

## License & Trademarks

Copyright © 2026 Tim Schweikert.

MP3 encoding uses [LAME](https://lame.sourceforge.io/) 4.1 ([LGPL v2 or later](Vendor/LAME-COPYING.txt)). The encoder source is included in this repository.

SimpleAUHost (including its Companion module) is free software licensed under the [GNU General Public License v3.0](LICENSE) or later. Commercial use is permitted; if you distribute the software or a modified version, you must share the corresponding source under the same license.

*Waves and Waves Tune Real-Time are trademarks of Waves Audio Ltd. SimpleAUHost is an independent project and is not affiliated with, sponsored by, or endorsed by Waves Audio Ltd.*
