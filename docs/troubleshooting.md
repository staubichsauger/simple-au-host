# Troubleshooting

Start by checking **Show > Status** and any amber warnings. If audio is glitching, switch **Show > Diagnostics > Live** on and reproduce the problem at a safe volume.

---

## Opening & Starting

### macOS says the app cannot be opened or verified
SimpleAUHost is not yet notarized with Apple. Only bypass this warning if you trust your download.

1. Try opening SimpleAUHost once.
2. Open **System Settings > Privacy & Security**, scroll to **Security**, and click **Open Anyway**.

Or, via Terminal:

```bash
xattr -dr com.apple.quarantine /Applications/SimpleAUHost.app
```

### The audio engine won't start
When startup fails, SimpleAUHost lists every problem at once. Double-check:

- **Microphone permission** is enabled for SimpleAUHost in **System Settings > Privacy & Security > Microphone**.
- Your selected **audio interface** is connected and powered on.
- At least **one track is enabled**.
- Every enabled track's **input and output channels** exist on the selected interface.
- No two enabled tracks share the **same output channel**.
- **Buffered** and **Broadcast/Post** internal buffer sizes are whole multiples of the hardware buffer.
- The interface accepts the chosen hardware buffer size. Another app that uses the interface, or the interface's own control panel, may hold it at a different size.
- All loaded **Audio Units** are installed and support the track's mono/stereo layout.

### "Audio Device Unavailable" when loading a show
Shows identify interfaces by Core Audio UID. Plug in or power on the original interface, wait a few seconds for macOS to see it, and click **Retry**.

To switch to a different interface instead:

1. Click **Cancel** on the alert.
2. Pick the new interface in **Setup**.
3. Verify every track's input/output channels in **Rack**.
4. Use **Save As** (`⇧⌘S`) if you want to keep the original show untouched.

---

## Audio & Routing

### My interface is missing or shows the wrong channel count
- Click the **Rescan** button next to **Setup > Interface**.
- Open macOS **Audio MIDI Setup** to verify the interface's channel layout and sample rate.
- Quit other apps that may be holding or reconfiguring the interface.
- Reconnect or power-cycle the interface, then rescan again.

### No sound
Check **Perform** first. If **IN** moves but **OUT** stays silent, check **MUTE** and the plugin chain. If both meters move, check the selected hardware output and interface mixer.

To isolate a routing problem:

1. Stop the engine.
2. Enable **one track only** and set its inserts to **None** (or remove them).
3. Verify the **In** and **Out** channels match your interface.
4. Start the engine and test at a low level.

Once clean audio passes, add plugins back one by one. Also check plugin bypass states, interface mixer routing, macOS volume levels, and cables.

### No LUFS reading

Only **Broadcast/Post** tracks show LUFS in **Perform**. Start the engine and check that **OUT** has signal and **MUTE** is off. Allow at least 400 ms for the first reading. A dash during silence is normal.

### Feedback or unexpectedly loud audio
**Stop the engine immediately** and turn down your physical outputs. Check for:

- Speakers feeding into open microphones
- Output channels patched back into selected inputs
- Interface direct monitoring doubled with SimpleAUHost output
- High makeup gain or output trim inside a plugin

---

## Plugins & Presets

### A plugin doesn't appear in the list
- Confirm it is installed as a macOS **Audio Unit** (`.component`), not only VST/VST3/AAX.
- Restart SimpleAUHost after installing or removing plugins.
- On Apple silicon Macs, confirm the plugin supports your architecture (or run validation via your vendor's installer).

### The plugin editor won't show up
Embedded editors attach to the live Audio Unit instance, so make sure:

- The **engine is running**;
- A **non-empty insert** is selected in **Rack**;
- The right-hand **Inspector** is visible and switched to **Plugin** (dial icon), not Tune Control.

If a plugin has no custom UI or fails to embed, try its **pop-out editor** button and check the status bar for errors.

### A chain preset won't load
- Stop the engine first (chain presets replace the track's insert chain).
- Match the track layout: mono chain presets load onto mono tracks; stereo chain presets load onto stereo tracks.

### A parameter preset won't load
- The track must already have the **exact same plugins in the exact same order**. (Load a chain preset first if you need to rebuild the chain.)
- If a plugin rejects live parameter restoration while running, stop the engine and load the parameter preset again.

---

## Tuning & Setlist

### Perform says "No tuner plugins loaded" (or shows 0 tuners)
Only recognized tuners on **enabled** tracks are counted. Confirm:

- **Waves Tune Real-Time** or **Simple Live Tune** is loaded on a track in **Rack**;
- That track's **power button is on**;
- The plugin is installed and valid in macOS Audio Units.

*(Other pitch-correction plugins still run normally in Rack, but are not controlled by Perform.)*

### Apply is disabled for a staged key
**Apply** is only active when the staged key differs from the applied key (shown as **Applied → Staged**). Pick a different note, accidental, or scale first.

If the key updates in the app but the plugin doesn't change, make sure the engine is **running**—offline changes are saved and applied as soon as you press **Play**.

### Next / Previous song buttons do nothing
Setlist stepping does not wrap around:

- **Previous** is disabled on the first song.
- **Next** is disabled on the last song.
- If no song is selected yet, **Next** selects the first song.

---

## ChurchTools

### macOS keeps asking for my Keychain password
SimpleAUHost stores your ChurchTools login token in **macOS Keychain** so it stays out of `.sahsession` show files.

- When macOS asks to allow SimpleAUHost to access the Keychain item, enter your Mac login password and click **Always Allow** (clicking **Allow** grants access only once).
- Because SimpleAUHost is not yet notarized with Apple, installing a new build changes its code signature, so macOS may prompt once again after an update—click **Always Allow** for the updated app.

### ChurchTools test fails or no events appear
- Confirm **Setup > ChurchTools > Server URL** uses `https://` and has no extra query string.
- Click **Test** in **Setup > ChurchTools** to verify your login token is accepted by `/api/whoami`.
- Confirm the ChurchTools user has permission to view the service calendars (`churchcal`) and event agendas (`churchservice: view` and `view agenda`).
- Check **Setup > ChurchTools > Filter**—a typo or overly strict filter will hide matching events. Clear it to list all upcoming events.

---

## Performance & Dropouts

### Audio clicks, pops, or dropouts
1. Open **Show > Diagnostics**, switch **Live** on, and click **Reset Counters**.
2. Run a realistic test and watch **Dropouts** and the **buffer recommendation**. It names the class that was late and a buffer size that would have been enough. Past events are listed under **Show > Events**.
3. Adjust **one thing at a time**:
   - Increase the **hardware buffer size** in **Setup**.
   - Move non-monitoring tracks (like livestream or recording paths) from **Realtime** to **Buffered** or **Broadcast/Post**.
   - Set the recommended **Buffered** or **Broadcast/Post** buffer size.
   - Raise **Broadcast preroll** (`2×` or `3×`). Like a larger buffer, this adds latency to **Broadcast/Post** tracks.
   - Bypass heavy or look-ahead plugins to find the culprit.
   - Close other CPU-heavy apps.

> [!WARNING]
> Don't move live vocal monitoring tracks into **Buffered** or **Broadcast/Post** just to hide CPU overload—those modes intentionally add latency.

### More dropouts on Buffered or Broadcast/Post after an update
Older versions could hide late plugins by silently adding delay, up to about 90 ms. The delay is now exactly what **Setup** shows, so a buffer that is too small becomes audible. Set the size recommended in **Show > Diagnostics**. Then check any audio/video offset in your streaming software, because the delay of these tracks may have changed.

### The engine shows "Waiting for…" or "Cannot restart yet"
The show's interface is missing or refuses to start. Reconnect it, or click **Stop** and choose another interface in **Setup**. SimpleAUHost keeps trying until then.

---

## Bitfocus Companion

### Companion won't connect
1. Check **Setup > Companion** in SimpleAUHost—it should show `http://127.0.0.1:52719` and **Listening**.
2. On the **same Mac**, Companion must point at host `127.0.0.1` and port `52719`. For **another computer**, turn on network access, select the right network, and enter the Mac’s IP address and token as described in the [Companion guide](companion.md#companion-on-another-computer). Also check that the macOS firewall allows incoming connections for SimpleAUHost.
3. Test the endpoint in Terminal:
   ```bash
   curl -s http://127.0.0.1:52719/api/v1/health
   ```
4. If port `52719` is taken by another app, find it with:
   ```bash
   lsof -nP -iTCP:52719 -sTCP:LISTEN
   ```
   Quit the conflicting process, then reopen SimpleAUHost.

---

## Saving & Templates

### Pressing Save opens "Save As" instead of overwriting
That show was likely opened with **Setup > On Launch > Open as template** enabled. Template mode protects your master file so operators save an event-specific copy instead of overwriting it.

If you *want* to overwrite the source file directly, open it manually with **Open** (`⌘O`) or turn off **Open as template** in **Setup**.

---

## Reporting a bug

When opening an issue, include:

- macOS version, Mac model/chip, and SimpleAUHost version
- Audio interface, sample rate, and hardware buffer size
- Track layouts, latency classes, and internal buffer sizes
- Audio Unit plugin names and versions
- Exact steps to reproduce, the latest **Show > Status** message/warnings, and a screenshot of **Show > Diagnostics**
- Whether the problem still happens with one empty track (no plugins)
