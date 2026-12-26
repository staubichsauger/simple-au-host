# SimpleAUHost Companion Module

Stream Deck and Bitfocus Companion control for SimpleAUHost's track controls, live tuning, and setlist.

For installation, a suggested Stream Deck layout, operating workflow, HTTP API reference, and troubleshooting, see the **[Bitfocus Companion & Stream Deck Guide](../../docs/companion.md)**.

## How it works

The module connects to SimpleAUHost's local HTTP API (`http://127.0.0.1:52719`) on the same Mac, or to a Mac on the network using the access token from **Setup > Companion**. Track controls work without a tuning plugin. Live tuning actions control **Waves Tune Real-Time** and **Simple Live Tune** through the app.

## Track controls

Track numbers start at 1 in **Perform** order. Pair **Toggle Track Mute** with **Track Muted** feedback, use **Nudge Track Input Trim** to adjust gain, and use **Clear Track Clip Indicator** to clear one track or all tracks (0). **Set Track Mute** also supports explicit mute and unmute. **Track Signal Present** and **Track Clipping** provide level warnings.

Use `track_count` and per-track variables such as `track_1_name`, `track_1_input_db`, `track_1_output_db`, `track_1_trim_db`, `track_1_muted`, `track_1_clipped`, and `track_1_signal`. Peak levels are in dBFS. Broadcast LUFS appears only in Perform.

## Tuning and setlist controls

**Start Recording** and **Stop Recording** control the tracks armed in Rack. Use **Recording Active** and **Recording Error** for feedback and `recording_active`, `recording_duration`, and `recording_error` for button text.

- **Actions:** Tune on/off, tune toggle, set note letter, set accidental, set scale mode, stage root + scale, apply staged key, key panic, next song, previous song.
- **Feedbacks:** Tune enabled, engine running, staged key differs from applied key, staged note letter / accidental / scale mode, active key, previous song key, next song key.
- **Variables:** `session_name`, `status_message`, `engine_running`, `tune_enabled`, `active_key_title`, `applied_key_title`, `staged_key_title`, `staged_note_letter`, `staged_accidental`, `staged_scale_mode`, `selected_song_title`, `previous_song_key_title`, `next_song_key_title`, `song_position`, `song_count` (all under the `simpleauhost:` prefix).

## Local development

```bash
cd companion/simple-au-host
npm install
npm run build
npm test  # Uses Node 22.3+ experimental module mocks
```

*Waves and Waves Tune Real-Time are trademarks of Waves Audio Ltd. SimpleAUHost and this Companion module are independent projects and are not affiliated with, sponsored by, or endorsed by Waves Audio Ltd.*
