# SimpleAUHost Documentation

Welcome to the SimpleAUHost documentation. Whether you are setting up a live audio rig for the first time or stepping up to run a show, pick the guide that fits what you need.

## Choose your guide

| If you want to… | Read this |
| --- | --- |
| Install the app and test your first audio route | **[Getting Started](getting-started.md)** |
| Learn every tab, preset type, template workflow, and shortcut | **[User Guide](user-guide.md)** |
| Control tuning and setlists from a Stream Deck | **[Bitfocus Companion & Stream Deck](companion.md)** |
| Fix an issue with audio, plugins, tuning, or Companion | **[Troubleshooting](troubleshooting.md)** |

Looking for a quick list of capabilities? See [FEATURES.md](../FEATURES.md). Building or contributing to the app? See [DEVELOP.md](../DEVELOP.md).

---

## The four workspaces

SimpleAUHost is organized into four tabs across the top bar:

| Tab | What it's for |
| --- | --- |
| **Perform** | **Run the show.** [Monitor levels, trim inputs and mute outputs](user-guide.md#track-controls-and-meters), adjust tuning strength, stage and apply keys, step through the setlist, and switch saved shows. |
| **Rack** | **Build the audio rig.** Add mono/stereo tracks, route inputs and outputs, pick latency classes, build plugin chains, and open live plugin editors. |
| **Show** | **Check show health.** Load saved shows, review routing warnings, and monitor live dropout and performance diagnostics. |
| **Setup** | **Configure hardware and startup.** Pick your audio interface, set buffer sizes, configure launch automation and templates, and check Companion status. |

The **Play / Stop** button stays pinned in the top-right corner across all four tabs. While the engine is running, structural settings (devices, routing, plugins) are locked to prevent accidental changes—while live controls (tuning, setlist, plugin editors, saving) remain active.

---

## Two-role workflow

SimpleAUHost works cleanly for one person, or split between two roles:

- **Audio engineer (setup):** Picks the interface and buffer sizes, builds and tests the rack, configures tuning plugins, saves a master template, and sets up the Stream Deck layout.
- **Show operator (live):** Opens the prepared show or template, updates the setlist and song keys, starts the engine, and runs the event from **Perform** or a Stream Deck.

> [!WARNING]
> **Protect your ears and speakers.** Live audio routing can cause loud feedback if an output feeds back into an open mic or input. Before starting a new or edited show, turn down your monitoring level, double-check your input and output channels, and test one track at a time.
