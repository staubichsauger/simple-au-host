# SimpleAUHost Companion module

This module adds Stream Deck control for SimpleAUHost's tuning and setlist workflow.

For module installation, an operator workflow, suggested button layout, API reference, and troubleshooting, see the repository's [Bitfocus Companion and Stream Deck guide](../../docs/companion.md).

An engineer can prepare the audio system while operators update the setlist and run the show. Each song stores its key. Companion can step through the list and display the current song, adjacent keys, and position without creating a scene or snapshot for every key.

The module connects to SimpleAUHost's local HTTP API. Its actions update the same tuning state, setlist, and supported plugin instances shown in the Perform view. It does not communicate with Audio Units directly.

SimpleAUHost currently maps that state to installed Waves Tune Real-Time instances. Equivalent integration for the forthcoming Simple Live Tune plugin is already implemented, although Simple Live Tune has not yet been released.

## Supported actions

- Tune on/off
- Tune toggle
- set note letter
- set accidental
- set scale mode
- stage key root + scale
- apply staged key
- key panic
- next song
- previous song

## Supported feedbacks

- Tune enabled
- engine running
- staged key differs from applied key
- staged note letter is
- staged accidental is
- staged scale mode is
- active key is
- previous song key is
- next song key is

## Variables

- `$(simpleauhost:session_name)`
- `$(simpleauhost:status_message)`
- `$(simpleauhost:engine_running)`
- `$(simpleauhost:tune_enabled)`
- `$(simpleauhost:active_key_title)`
- `$(simpleauhost:staged_key_title)`
- `$(simpleauhost:applied_key_title)`
- `$(simpleauhost:staged_note_letter)`
- `$(simpleauhost:staged_scale_mode)`
- `$(simpleauhost:staged_accidental)`
- `$(simpleauhost:selected_song_title)`
- `$(simpleauhost:previous_song_key_title)`
- `$(simpleauhost:next_song_key_title)`
- `$(simpleauhost:song_position)`
- `$(simpleauhost:song_count)`

## Local development

```bash
cd companion/simple-au-host
npm install
npm run build
```

Waves and Waves Tune Real-Time are trademarks of Waves Audio Ltd. SimpleAUHost and this Companion module are independent projects and are not affiliated with, sponsored by, or endorsed by Waves Audio Ltd.
