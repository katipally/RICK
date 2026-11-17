---
app: Spotify
bundle: com.spotify.client
words: spotify, song, songs, playlist, podcast
---
Routes, in order: the automation tool on com.spotify.client for playback, then Spotify's menus and keys with computer. Search and library browsing are not in the dictionary, so use computer for those.
Goals:
- Play or pause: script `playpause`, or `play` and `pause`. done_when none; read `get player state` after.
- Skip: script `next track` or `previous track`.
- Now playing: script `get {name, artist, album} of current track`.
- Volume: script `set sound volume to 40`.
- Shuffle or repeat: script `set shuffling to true`, `set repeating to true`.
- Play a specific track or playlist: script `play track "spotify:track:ID"`; the uri comes from the user or a spotify url. The spotify URL scheme is registered but the apps tool opens only web, mail, phone and maps links.
- Search and play by name: computer menu to find Search, type the name, look, then click the result.
Scriptable terms (sdef): commands next track, previous track, playpause, pause, play, play track. Application properties: current track, sound volume, player state, player position, repeating, shuffling. Track properties: name, artist, album, duration, spotify url, popularity.
Pitfalls:
- player state is a word (playing, paused, stopped).
- Spotify must be running and signed in; open it first and wait.
- Do not change the user's library or playlists unasked.
- Ads and Connect devices can change what is playing; read current track back to verify.
