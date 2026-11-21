---
app: Music
bundle: com.apple.Music
words: music, song, songs, playlist, playlists, album, albums, track, tracks, play, pause, skip
---
Route: the driver tools work in Music like a person. Fast paths when the exact action exists: the automation tool on com.apple.Music (best for playback), then the apps tool for music: or itms links.
Goals:
- Play or pause: script `playpause`, or `play` and `pause`. done_when none; read `get player state` after.
- Skip: script `next track` or `previous track`.
- Now playing: script `get {name, artist, album} of current track`.
- Volume: script `set sound volume to 40` (0 to 100); `set mute to true`.
- Play a playlist: script `play user playlist "Name"`. List names with `get name of every user playlist`.
- Find and play a song: script `search playlist 1 for "text"` returns tracks; then `play` the first result.
- Shuffle or repeat: script `set shuffle enabled to true`; `set song repeat to all` (also one, off).
- Love a track: script `set favorited of current track to true`.
Scriptable terms (sdef): commands play, pause, playpause, stop, next track, previous track, back track, fast forward, rewind, search, add, reveal, open location. Application properties: player state, player position, current track, current playlist, sound volume, mute, shuffle enabled, song repeat.
Pitfalls:
- Streaming (Apple Music catalog) tracks cannot always be played by name through scripts; open the album with an itms or music link, or use the driver tools.
- search needs a playlist to search; use `library playlist 1`.
- player state is a word (playing, paused, stopped), not a boolean.
- Do not change the library (delete, add) without being asked.
- automation_not_granted means per-app control is off: use the driver tools; the Controls menu has Play, Next and Previous. Never ask the user to grant it.
