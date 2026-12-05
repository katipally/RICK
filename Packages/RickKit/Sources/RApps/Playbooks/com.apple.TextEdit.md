---
app: TextEdit
bundle: com.apple.TextEdit
words: textedit, plaintext, rtf, txt
---
Route: the driver tools, like a person. Fast paths when the exact action exists: the files tool for a plain file, the automation tool on com.apple.TextEdit.
Goals:
- New document with text: Cmd-N, then type (set_value fills an empty text area only). Script fallback: `make new document with properties {text:"..."}`. done_when value on the app with the text, or file once saved.
- Read the front document: script `get text of document 1`.
- Append text: click the text, Cmd-End, then type.
- Save to a path: script `save document 1 in POSIX file "/path/name.txt"`. done_when file with the path.
- Save sheet folder: set the name, Cmd-Shift-G, type the folder path, Return, Save; confirm the file exists.
- Save As, a new name or place: File menu "Save As..." (hold Option to see it) or Cmd-Shift-Option-S. Cmd-Shift-S is Duplicate and makes a "copy" document.
- A TextEdit document from text, or any document asked for in TextEdit: do it in TextEdit (Cmd-N, type, Cmd-S, name it), never a hand-written .rtf plus open or osascript. Write an .rtf with the files tool only when the user only needs the file. Never write a .txt and call it a TextEdit document unless plain text was asked.
- Bold a heading: select its whole line (Cmd-Shift-Right from the line start, or Shift-End), Cmd-B, then read back that full line's font before saying it is bold.
- Open a file: apps openURL with the path, or script `open POSIX file "..."`.
- Plain text mode or fonts: invoke_menu, then get_window_state; format menus are not in the dictionary.
- Close without saving: script `close document 1 saving no`.
Scriptable terms (sdef): document element; text property (rich text).
Pitfalls:
- Close with saving yes prompts for a name; give a path.
- Rich text saves as .rtf by default; use a .txt path for plain text.
- Never adopt a restored window (Untitled N) or save over another document; Cmd-N makes a new one.
- document 1 fails when none is open; count first.
- automation_not_granted: Rick's card asks the user; meanwhile use driver tools.
