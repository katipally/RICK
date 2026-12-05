---
app: Spotify
bundle: com.spotify.client
words: spotify, song, songs, playlist, podcast
---
Route: the driver tools work in Spotify like a person. Fast paths when the exact action exists: the automation tool on com.spotify.client for playback. Search and library browsing are not in the dictionary, so use the driver tools for those.
Goals:
- Play or pause: script `playpause`, or `play` and `pause`. done_when none; read `get player state` after.
- Skip: script `next track` or `previous track`.
- Now playing: script `get {name, artist, album} of current track`.
- Volume: script `set sound volume to 40`.
- Shuffle or repeat: script `set shuffling to true`, `set repeating to true`.
- Play a specific track or playlist: script `play track "spotify:track:ID"`; the uri comes from the user or a spotify url. The spotify URL scheme is registered but the apps tool opens only web, mail, phone and maps links.
- Search and play by name: invoke_menu on Search, type the name, then click the result.
Scriptable terms (sdef): commands next track, previous track, playpause, pause, play, play track. Application properties: current track, sound volume, player state, player position, repeating, shuffling. Track properties: name, artist, album, duration, spotify url, popularity.
Pitfalls:
- player state is a word (playing, paused, stopped).
- Spotify must be running and signed in; open it first and wait.
- Do not change the user's library or playlists unasked.
- Ads and Connect devices can change what is playing; read current track back to verify.
- automation_not_granted means per-app control is off: Rick shows the user a card to allow it; meanwhile use the driver tools (Space toggles playback).
