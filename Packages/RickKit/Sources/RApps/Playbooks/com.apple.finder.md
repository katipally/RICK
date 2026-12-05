---
app: Finder
bundle: com.apple.finder
words: finder, folder, folders, desktop, trash
---
Routes, in order: the files tool (search, list, read, move, trash, reveal), then the Finder app CLI via the app tool (app com.apple.finder), then the automation tool, then the driver tools with Finder's menus and keys.
App CLI commands: reveal-item, select-item, get-selection, list-folder, hfs-path, new-folder, move-to-folder, rename, trash.
Goals:
- Find a file: files search with query words and an optional folder in path. Search before browsing folders.
- Show a file in Finder: app run reveal-item with path. done_when file with the path.
- What is selected: app run get-selection (POSIX paths, one per line).
- Make a folder: app run new-folder with parent and name. done_when file with the new folder path.
- Move into a folder: app run move-to-folder with path and folder; it fails if the name already exists there. done_when file with the destination path.
- Rename: app run rename with path and name; it returns the new path and fails if the name already exists there.
- Delete: files trash, or app run trash with path. Both move to the Trash and never delete for good.
- Empty Trash: script `empty trash`. It is permanent, so do it only when the user asked for it.
- Desktop or Home: use ~/Desktop or ~ in files paths; Finder scripts also know `home`, `trash`, `desktop` and `selection`.
Pitfalls:
- Paths with ~ or relative parts start at home. Finder AppleScript wants HFS or `POSIX file` aliases; hfs-path converts one.
- A move with a name clash fails rather than overwriting. Rename or ask.
- Folders outside Desktop, Documents and Downloads may need a Files and Folders grant; a denied read is a prompt for the user, not a bug to retry.
- Use the move commands, not a drag, to move files.
- Spotlight misses unindexed volumes; fall back to files list on the folder.
- automation_not_granted: Rick shows the user a card to allow it; tell them, or use the driver tools.
