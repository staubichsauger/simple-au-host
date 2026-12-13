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

- **Realtime** — Runs directly on the hardware buffer for minimal latency (live tuning, monitors).
- **Buffered** — Runs on a background worker in larger blocks for heavier inserts.
- **Broadcast/Post** — Uses large blocks plus configurable safety preroll for resilient stream or mastering chains.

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

Set SimpleAUHost to open directly into **Perform**, load your show automatically, and even start the audio engine on launch.

Turn on **Open as template** for a trusted master show: operators get the exact routing and plugins every week, update the setlist, and save a separate dated copy—without ever overwriting the original.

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

SimpleAUHost (including its Companion module) is free software licensed under the [GNU General Public License v3.0](LICENSE) or later. Commercial use is permitted; if you distribute the software or a modified version, you must share the corresponding source under the same license.

*Waves and Waves Tune Real-Time are trademarks of Waves Audio Ltd. SimpleAUHost is an independent project and is not affiliated with, sponsored by, or endorsed by Waves Audio Ltd.*
