# Getting Started

This guide takes you from downloading SimpleAUHost to running a safe, working audio show in about five minutes. For a full reference of every feature, continue with the [User Guide](user-guide.md).

## What you need

- **macOS 14 Sonoma** or newer
- **One audio interface** that provides all the input and output channels you want to use *(SimpleAUHost uses one shared device for both input and output, with no sample-rate conversion)*
- **Audio Unit (`.component`) plugins** installed on your Mac, if you want to host effects
- **Microphone permission** granted to SimpleAUHost

---

## 1. Download and install

1. Open the **[latest GitHub release](https://github.com/staubichsauger/simple-au-host/releases/latest)** and download `SimpleAUHost-macOS-App-<version>.zip`.
2. Unzip the download and drag **SimpleAUHost.app** into **Applications**.
3. Open **SimpleAUHost.app**.

Because SimpleAUHost is not yet notarized with Apple, macOS will block it the first time you open it. Only bypass this warning if you trust the copy you downloaded.

**Option A — System Settings:**

1. Try opening SimpleAUHost once.
2. Open **System Settings > Privacy & Security** and scroll to **Security**.
3. Click **Open Anyway** next to SimpleAUHost, then confirm **Open**.

**Option B — Terminal:**

```bash
xattr -dr com.apple.quarantine /Applications/SimpleAUHost.app
open /Applications/SimpleAUHost.app
```

*(Adjust the path if you placed the app outside `/Applications`.)*

---

## 2. Allow microphone access

When macOS asks for microphone permission, click **Allow**. SimpleAUHost needs this permission to read *any* audio input—even line inputs, Dante/virtual interfaces, or USB mixers.

If you accidentally clicked Don't Allow, enable SimpleAUHost under **System Settings > Privacy & Security > Microphone**, then restart the app.

---

## 3. Build and test your first route

> [!WARNING]
> **Start with low volume.** Live audio routing can produce loud feedback if an output feeds back into an open microphone. Lower your monitors or headphones before starting the engine.

1. Open the **Setup** tab.
2. Pick your **Interface** and start with a safe **Buffer size** (such as `128` or `256` frames).
3. Switch to the **Rack** tab.
4. Use the default track, or click the **+** column on the right (or press `⌘T`) to add a track.
5. Configure the track strip:
   - **Mono / Stereo** — Stereo tracks use two consecutive channels (for example, `3–4`).
   - **In** and **Out** — Pick your input and output channels.
   - **Mode** — Pick **Realtime** for low-latency live paths, or **Buffered** / **Broadcast/Post** for heavier chains. The latency this adds to the track is shown next to it.
   - **Power button** — Make sure it is lit (enabled).
6. Leave the plugin chain empty for your first test.
7. Check for warnings: invalid routes turn amber in **Rack** and are listed in the **Show** tab.
8. Click the **Play** button in the top-right corner to start the engine.
9. Send a quiet test signal and confirm you hear it only on the intended output.
10. Click **Stop** before making routing or plugin changes.

---

## 4. Add a plugin

1. Make sure the engine is **stopped**.
2. On a track in **Rack**, click **+ Insert**.
3. Click the new slot (*Empty*), type to search your installed Audio Units, and click a plugin (or press `Return` to pick the top match).
4. Hover over any insert to reorder it with the up/down arrows, pop out its window, or remove it.
5. Start the engine (**Play**).
6. Click the insert to open its live editor in the right-hand inspector.

> [!TIP]
> Plugin editors appear once the engine is running, because they attach directly to the live Audio Unit instance. Need more space? Click the separate-window button in the inspector header to pop the editor out.

---

### Check levels in Perform

With the engine running, open **Perform** and check **IN** and **OUT** for each track. Drag **TRIM** vertically to set the level feeding the plugins. If **CLIP** lights up, reduce gain and click the indicator to clear it. Check **MUTE** before saving. See [Track controls and meters](user-guide.md#track-controls-and-meters) for details.

## 5. Save your show

Click **Save As** in the top bar (or press `⇧⌘S`). Shows are saved as `.sahsession` files in:

```text
~/Music/SAH/Sessions
```

Once saved, press `⌘S` anytime to update the file. A small dot next to the show name in the top bar reminds you when you have unsaved changes.

---

## 6. Optional: Set up live vocal tuning

Add **Waves Tune Real-Time** or **[Simple Live Tune](https://github.com/staubichsauger/simple-live-tune/releases)** to one or more tracks in **Rack**. SimpleAUHost automatically adds tuning controls to those track headers in **Perform**.

From **Perform**, you can:

- Turn tuning on or off globally (or hit **Panic** for instant Chromatic mode)
- Pick **Fast**, **Standard**, **Slow**, or **Custom** tuning strength per track
- Build an ordered setlist with song titles, notes, and keys
- Step through songs or stage and apply keys live without opening plugin windows

---

## Before going live

Run through this quick check before your first real event:

- [ ] Close and reopen your saved show to verify your audio interface reconnects cleanly.
- [ ] Confirm every enabled track uses unique output channels (no warnings in **Show**).
- [ ] Test your full plugin chain at realistic signal levels.
- [ ] Open **Show > Diagnostics**, enable **Live**, and confirm zero dropouts.
- [ ] Save your show after finalizing the setlist (`⌘S`).
- [ ] *(Optional)* If volunteers run the show, set up **Open as template** and **Start in Perform** in **Setup**—see [Startup & Template Workflows](user-guide.md#startup-and-template-workflows).
