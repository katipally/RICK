---
app: Shortcuts
bundle: com.apple.shortcuts
words: shortcuts, shortcut, automation, workflow, workflows
---
Routes, in order: the shortcuts tool (list, run), then the automation tool on com.apple.shortcuts, then the driver tools. The shortcuts:// and workflow:// URL schemes exist but the shortcuts tool is the supported route.
Goals:
- See what exists: shortcuts list, with name as a filter. Names are exact and case sensitive.
- Run one: shortcuts run with the exact name, and input for text. The reply is its text output; a shortcut with no output returns nothing.
- Run from a script: `run shortcut "Name" with input "text"`.
- Folders: script `get name of every shortcut of folder "X"`.
- Check what a shortcut accepts: script `get accepts input of shortcut "Name"` and `get action count`.
- Edit or build a shortcut: the dictionary cannot; use the driver tools in the editor only when asked, and say it is slow.
Scriptable terms (sdef): command run; classes shortcut (name, subtitle, id, folder, color, icon, accepts input, action count) and folder (name, id).
Pitfalls:
- A shortcut can do anything the user built, including sending messages or deleting files; run only one the user named or that plainly does what they asked.
- Run output may be a file path; check it exists before reporting success.
- A shortcut that needs a prompt or a window waits; use a timeout and report it as pending.
- A name typed from memory often misses; list first and use the exact name.
- automation_not_granted means per-app control is off: Rick shows the user a card to allow it; meanwhile run shortcuts with the shortcuts tool, or use the driver tools.
