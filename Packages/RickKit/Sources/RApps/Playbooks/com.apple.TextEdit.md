---
app: TextEdit
bundle: com.apple.TextEdit
words: textedit, plaintext, rtf, txt
---
Routes, in order: the files tool to write a plain file directly, then the automation tool on com.apple.TextEdit, then TextEdit's menus and keys with computer.
Goals:
- New document with text: script `make new document with properties {text:"..."}`. done_when value on the app with the text, or file once saved.
- Read the front document: script `get text of document 1`.
- Append text: script `set text of document 1 to (text of document 1) & "..."`.
- Save to a path: script `save document 1 in POSIX file "/path/name.txt"`. done_when file with the path.
- Open a file: apps open with the path, or script `open POSIX file "..."`.
- Plain text mode or fonts: computer menu, then look; format menus are not in the dictionary.
- Close without saving: script `close document 1 saving no`.
Scriptable terms (sdef): application element document; document property text (rich text). Standard commands: open, close, save, print, quit, make, count, exists, get, set, delete, duplicate, move.
Pitfalls:
- A new untitled document closed with saving yes prompts for a name; always give a path.
- Rich text saves as .rtf by default; use a .txt path for plain text.
- Typing with computer into a stale window can hit the wrong document; prefer set text.
- Check document count before get text; document 1 fails when none is open.
