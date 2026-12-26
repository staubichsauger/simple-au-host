# Bitfocus Companion & Stream Deck

Use a Stream Deck to mute outputs, adjust input trim, clear clip indicators, control tuning, and step through the setlist. The **Bitfocus Companion** module connects to SimpleAUHost’s local API. Track controls work with or without a tuner.

## What you need

- **SimpleAUHost** running on the same Mac as Companion, or on a Mac that Companion can [reach over the network](#companion-on-another-computer)
- **Bitfocus Companion 4.x** (with module package import)
- The matching **`SimpleAUHost-Bitfocus-Companion-Module-<version>.tgz`** from the same GitHub release as your app
- At least one enabled track with a recognized tuner plugin (**Waves Tune Real-Time** or **Simple Live Tune**) for live tuning actions only

---

## 1. Install the module

1. Download `SimpleAUHost-Bitfocus-Companion-Module-<version>.tgz` from the **[GitHub release matching your app](https://github.com/staubichsauger/simple-au-host/releases)**. *(Keep it as a `.tgz` file—do not unzip it.)*
2. In Companion, open the **Modules** page and click **Import module package**. *(See the [Companion module docs](https://companion.free/user-guide/v4.2/config/modules/) if your version places this control elsewhere.)*
3. Select the downloaded `.tgz` file.
4. Add a new **SimpleAUHost** connection with:
   - **Host:** `127.0.0.1`
   - **Port:** `52719`
   - **Access Token:** leave empty when Companion runs on the same Mac
5. Open SimpleAUHost and check that the connection turns **OK** in Companion.

In SimpleAUHost, **Setup > Companion** should display `http://127.0.0.1:52719` with a green **Listening** status.

### Companion on another computer

1. In SimpleAUHost, turn on **Setup > Companion > Allow access from other computers**. It is off by default. If macOS asks whether SimpleAUHost may accept incoming connections, choose **Allow**.
2. Under **Available on**, select the networks Companion may use. Each entry shows its name and IP address. Leave a dedicated audio network such as Dante unselected unless Companion is connected there. If the Mac has only one network, it is selected for you.
3. In the Companion connection, set **Host** to the IP address of a selected network. Give the Mac a fixed IP address so this keeps working.
4. Keep **Port** at `52719` and paste the **Access token** from SimpleAUHost.

Use the Companion module from the same release as the app; older modules have no token field. **Reset…** creates a new token and locks out every computer using the old one.

> [!WARNING]
> The connection is plain HTTP, so anyone able to capture traffic on the network can read the token. Use a trusted production network, never guest Wi-Fi, and don't forward the port to the internet.

---

## 2. Suggested Stream Deck layout

Here is a clean, six-button operator layout to get started:

| Button | Action | Suggested label / feedback |
| --- | --- | --- |
| **Tune** | Toggle Tune On/Off | Highlight with `Tune enabled` feedback |
| **Prev** | Previous Song | Show `$(simpleauhost:previous_song_key_title)` |
| **Current** | *(None, or Apply Staged Key)* | Show `$(simpleauhost:selected_song_title)`, `$(simpleauhost:active_key_title)`, and `$(simpleauhost:song_position)/$(simpleauhost:song_count)` |
| **Next** | Next Song | Show `$(simpleauhost:next_song_key_title)` |
| **Panic** | Key Panic | Fixed red button for instant Chromatic fallback |
| **Apply** | Apply Staged Key | Highlight with `Staged key differs from applied key` feedback |

> [!TIP]
> Want direct key entry on your Stream Deck? Add buttons for **Set Note Letter**, **Set Accidental**, and **Set Scale Mode**, paired with a separate **Apply Staged Key** button. That way you can dial in a key safely before sending it live.

---

## 3. Running a show with Stream Deck

1. Load your prepared show in SimpleAUHost and finalize the setlist in **Perform**.
2. Start the audio engine (**Play**).
3. Glance at your Stream Deck to confirm the show name, song position, active key, and engine status match.
4. Step to the first song and use **Next** / **Previous** during the event.
5. Use **Tune** or **Panic** only when needed.

Companion changes stay in sync with the app—press `⌘S` in SimpleAUHost if you want to save any updated state to the show file.

---

## Reference: Actions, Feedbacks & Variables

### Actions

Track numbers follow the order in **Perform**, starting at 1. Check your button assignments after loading a different show. For example, assign **Toggle Track Mute** and **Track Muted** feedback to the same track so the button lights when its output is muted.

| Action | What it does |
| --- | --- |
| **Set Track Mute** | Choose Mute, Unmute, or Toggle for the selected output. |
| **Toggle Track Mute** | Switch the selected output between muted and unmuted. |
| **Nudge Track Input Trim** | Add a signed amount in dB. Use two buttons with −0.5 and +0.5 for fine adjustment. Trim stays within ±12 dB. |
| **Clear Track Clip Indicator** | Clear one track’s latched warning. Choose 0 to clear all tracks. |
| **Start Recording** | Starts one MP3 per armed, enabled track while the engine is running. |
| **Stop Recording** | Ends the take and keeps the engine running. |
| **Set Tune On/Off** | Enables or bypasses all recognized tuning plugins. |
| **Toggle Tune On/Off** | Flips the current global tune state. |
| **Set Staged Key** | Stages a full root + scale without applying it yet. |
| **Set Note Letter** | Changes only the staged note letter (`C`–`B`). |
| **Set Accidental** | Changes only the staged accidental (when valid for that note). |
| **Set Scale Mode** | Changes only the staged scale (`Chromatic`, `Major`, or `Minor`). |
| **Apply Staged Key** | Sends the staged key live to all active tuners. |
| **Key Panic** | Immediately switches all active tuners to Chromatic. |
| **Next Song** | Selects the next song in the setlist and applies its key. *(Does not wrap.)* |
| **Previous Song** | Selects the previous song in the setlist and applies its key. *(Does not wrap.)* |

### Feedbacks

Use feedbacks to style buttons from SimpleAUHost's real state instead of guessing:

- **Track Signal Present** lights when the input or output peak exceeds −50 dBFS.
- **Track Clipping** stays active until the clip indicator is cleared.
- **Track Muted** follows the output mute switch.
- **Tune enabled**
- **Engine running**
- **Recording Active** / **Recording Error**
- **Staged key differs from applied key**
- **Staged note letter** / **Staged accidental** / **Staged scale mode**
- **Active key**
- **Previous song key** / **Next song key**

### Variables

Replace `1` in the track examples with the track number. The level variables report peaks in dBFS. Momentary LUFS is available only in [Perform](user-guide.md#broadcast-loudness).

| Variable | Value |
| --- | --- |
| `$(simpleauhost:track_count)` | Number of tracks in the show |
| `$(simpleauhost:track_1_name)` | Track name |
| `$(simpleauhost:track_1_input_db)` / `$(simpleauhost:track_1_output_db)` | Input and output peaks in dBFS |
| `$(simpleauhost:track_1_trim_db)` | Input trim in dB |
| `$(simpleauhost:track_1_muted)` / `$(simpleauhost:track_1_clipped)` / `$(simpleauhost:track_1_signal)` | Mute, latched clip, and signal flags (`true` or `false`) |
| `$(simpleauhost:session_name)` | Current show name (includes the unsaved marker if modified) |
| `$(simpleauhost:status_message)` | Latest app status message |
| `$(simpleauhost:recording_active)` | Whether audio is being captured |
| `$(simpleauhost:recording_duration)` | Elapsed time in HH:MM:SS |
| `$(simpleauhost:recording_error)` | Failure message, empty on success |
| `$(simpleauhost:engine_running)` | Whether the audio engine is running |
| `$(simpleauhost:tune_enabled)` | Global tune on/off state |
| `$(simpleauhost:active_key_title)` | Currently active key |
| `$(simpleauhost:applied_key_title)` | Applied key |
| `$(simpleauhost:staged_key_title)` | Staged (pending) key |
| `$(simpleauhost:staged_note_letter)` | Staged note letter |
| `$(simpleauhost:staged_accidental)` | Staged accidental |
| `$(simpleauhost:staged_scale_mode)` | Staged scale mode |
| `$(simpleauhost:selected_song_title)` | Title of the current setlist song |
| `$(simpleauhost:previous_song_key_title)` | Previous song's key |
| `$(simpleauhost:next_song_key_title)` | Next song's key |
| `$(simpleauhost:song_position)` | Current song number (1-based) |
| `$(simpleauhost:song_count)` | Total songs in the setlist |

---

## HTTP API (Advanced)

Custom scripts and other control surfaces on the same Mac can talk directly to `http://127.0.0.1:52719`. No token is needed there.

From another computer, [allow network access](#companion-on-another-computer) and send `Authorization: Bearer <token>` with every request, including health checks. Without a valid token the API answers `401`.

### Read endpoints

| Method | Path | Returns |
| --- | --- | --- |
| `GET` | `/health` | Basic health check |
| `GET` | `/api/v1/health` | Versioned health check |
| `GET` | `/api/v1/state` | Engine, tuning, setlist, and `tracks` with IDs, trim, mute, per-channel peaks, signal and clip flags |

The state includes `recording.active`, `recording.duration` and an optional `recording.error`. Starting a take is asynchronous. Wait for active feedback to confirm the files have opened.

### Action endpoints

All `POST` requests must include `Content-Type: application/json`, even when the body is `{}`.

| Method | Path | JSON body |
| --- | --- | --- |
| `POST` | `/api/v1/actions/track/mute` | `{"trackIndex":1,"muted":true}` or `{"trackIndex":1,"toggle":true}` |
| `POST` | `/api/v1/actions/track/trim` | `{"trackIndex":1,"trimDB":-3}` sets gain. `{"trackIndex":1,"deltaDB":0.5}` increases it by 0.5 dB. |
| `POST` | `/api/v1/actions/track/clear-clip` | `{"trackIndex":1}` for one track or `{}` for all tracks |
| `POST` | `/api/v1/actions/recording/start` | `{}` |
| `POST` | `/api/v1/actions/recording/stop` | `{}` |
| `POST` | `/api/v1/actions/tune/enabled` | `{"enabled":true}` |
| `POST` | `/api/v1/actions/tune/toggle-enabled` | `{}` |
| `POST` | `/api/v1/actions/tune/staged-key` | `{"root":"c#","scaleMode":"major"}` |
| `POST` | `/api/v1/actions/tune/scale-mode` | `{"scaleMode":"minor"}` |
| `POST` | `/api/v1/actions/tune/note-letter` | `{"noteLetter":"d"}` |
| `POST` | `/api/v1/actions/tune/accidental` | `{"accidental":"flat"}` |
| `POST` | `/api/v1/actions/tune/apply` | `{}` |
| `POST` | `/api/v1/actions/tune/panic` | `{}` |
| `POST` | `/api/v1/actions/tune/step-song` | `{"direction":1}` or `{"direction":-1}` |

For track actions, use a 1-based `trackIndex`, a unique `trackName`, or a `trackId` copied from the track’s `id` in the state response.

- **Valid roots:** `c`, `c#`, `db`, `d`, `d#`, `eb`, `e`, `f`, `f#`, `gb`, `g`, `g#`, `ab`, `a`, `a#`, `bb`, `b`
- **Valid scale modes:** `chromatic`, `major`, `minor`

**Examples:**

```bash
# Read current state
curl -s http://127.0.0.1:52719/api/v1/state

# Advance to the next song
curl -s -H 'Content-Type: application/json' \
  -d '{"direction":1}' \
  http://127.0.0.1:52719/api/v1/actions/tune/step-song

# Read state from another computer
curl -s -H 'Authorization: Bearer <token>' http://<mac-ip>:52719/api/v1/state
```

> [!NOTE]
> The API binds only to `127.0.0.1` unless you allow network access. With network access on, it also listens on the IPv4 addresses of the networks you select.

---

## Quick Troubleshooting

- **Connection refused:** Make sure SimpleAUHost is open and **Setup > Companion** shows **Listening**.
- **Port 52719 already in use:** Quit whatever process is holding port `52719` (`lsof -nP -iTCP:52719 -sTCP:LISTEN`), then reopen SimpleAUHost.
- **Connected, but plugins don't change:** Confirm the track is enabled, has Waves Tune Real-Time or Simple Live Tune loaded, and the audio engine is running.
- **Module doesn't appear after import:** Make sure you imported the `.tgz` archive directly (not an extracted folder) and that your Companion version is 4.x.
- **Companion is on a different computer:** Turn on **Allow access from other computers**, select the network, and enter the Mac’s IP address and access token. See [Companion on another computer](#companion-on-another-computer).
- **Authentication failure:** Copy the access token from **Setup > Companion** into the Companion connection again.
