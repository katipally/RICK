import RMCP

/// What the isolated desktop worker reads, and the built-in desktop skills. A chat turn about the desktop reads `methodNote` once in its context; the driver's tool schemas and results carry the rest.
public enum DesktopWorkflows {
    /// The worker has the driver's tools and read_skill only: no app, browser or file tool.
    public static let workerGuidance = """
    Computer use method. Find the app with list_apps or launch_app and its window with list_windows, read it narrowly with get_window_state (query, max_elements), and act on an element_token from that read: tokens die on any UI change. Act through run_steps with observe so each act returns what changed. \
    Handle a reported dialog first; never click a system permission prompt, stop and ask. Only a confirmed effect is proven; after unverifiable or suspected_noop, read the window before anything else and never resend. A refusal carries a hint: follow it silently. \
    Pixels only for a canvas the tree does not show. Never repeat a send, submit, purchase or delete. Never replace text the user did not ask to change; new means File > New (Cmd-N), never a restored or foreign window. \
    Call read_skill using-the-computer before your first act. Verify at checkpoints with verify_state: unknown is not success. Report the result first; name what is unverified or left only if there is any.
    """

    public static let usingTheComputer = RickSkill(name: "using-the-computer", description: "Use when driving a Mac app or window: find, read, act in batches, verify.", instructions: """
        Read, act, verify.
        1. list_apps or launch_app gives the pid, list_windows the window_id; never take the first window without checking it, and never pass window_id 0. Read with get_window_state: query, max_elements and max_depth narrow it; since:"latest" returns only changes. Never claim an app's state without a fresh read.
        2. Per step: name the postcondition, act by element_token (x, y only for a canvas), and check the result. A success means delivered, not done. A token dies when its window is read again or changes.
        3. Act through run_steps with observe, even for one step, batching every action you know. Shape: {"pid":123,"window_id":45,"steps":[{"tool":"click","args":{"element_token":"s0000002a:11"}},{"tool":"type_text","args":{"text":"hi"}}],"observe":{}}. A step is click, double_click, right_click, set_value, type_text, press_key, hotkey, scroll, drag or move_cursor, with only its arguments in args. invoke_menu, launch_app, set_window_frame and reads are separate calls. Steps stop at the first failure: read the window first. A wait_for or expect names something the tree shows. Fill a form by focusing each field by element_token, never by a Tab chain through an unread form.
        4. press_key, hotkey and type_text always carry the app's pid, or the batch's. A real newline in type_text presses Return; a backslash-n is typed literally; plain multi-line text goes in one type_text call. set_value replaces a value; type_text inserts.
        5. Menus and shortcuts first. Make something new with File > New (cmd+n); never adopt a window the app restored or you did not create, and never edit or save over the user's documents unless asked. Saving to a folder: in the Save sheet set the name, press cmd+shift+g, type the folder path, Return, then Save; then confirm the file exists.
        6. set_window_frame takes points; its "Set and verified" is true: trust it, not a screenshot size. The menu bar takes the top 30 points: ask y at that height for a full-height frame. Never drag a title bar or press close, minimize, zoom or full screen: use set_window_frame, cmd+w, or invoke_menu on the Window menu. min_size_enforced or max_size_enforced is a success: lay out around the held size. window_on_other_space: bring_to_front first. window_frame_not_settable: use another window. Retry a frame at most twice.
        7. Apps take 20 to 30 s to load: a splash, 0 windows or 0 elements means wait (wait_for or re-read).
        8. Background delivery first; foreground moves the real cursor, takes focus and keeps the target in front until the task ends: only when background is refused, and say so. Rick raises a covered window and retries a refused background act once; an act's result ends with a Settled line, and nothing changed means read before resending.
        9. A covered Electron or web window may stop repainting: after an act, confirm with a title change in list_windows or since:"latest"; otherwise re-read or go foreground.
        10. Blockers first: "Dialog open:" in a read names a sheet or panel (window_id, off the screenshot): act on it, same pid (default button: Return, or Escape). Never click a system permission prompt; stop and ask.
        11. Verdicts: confirmed is proven, even with an ax_error note. unverifiable: read the window first and never resend; electron_web_content_not_diffable: the tree cannot show a web press, so read pixels. suspected_noop or a refusal: follow its hint; target_not_frontmost or background_drag_unsupported sent nothing, so use a menu or shortcut. verify_state unknown is not success.
        12. Failure ladder: after a failed act, read the window, then switch mechanism: element_token, invoke_menu or a shortcut, then pixels. Pixels need image input: with none, say so and work from rows, menus and keys. The same failure twice: change approach. Every route failed: report what is done and what is left.
        13. Block and rich editors: never bulk-type markdown shortcuts. Each Return makes a new block, so a multi-line type lands in the title: type the title, press Return or Down, and read to confirm the caret is in the first block. Then add one block at a time, by the editor's shortcut as real keys or its Format menu. Read the window after each block. When the user wants it done in an app, do it in that app. Write a file directly only when the user only needs the file; then check it renders, including accented text.
        14. After opening browser tabs, read the real tab order; never assume insertion order.
        15. Long goals: update_plan first, one step per part with done_when; trust the pinned progress ledger. Read the content at the end and report what it actually shows; never call it done unread.

        Do not resend a send, submit, purchase or delete, or replace text the user did not ask to change.
        """, directory: nil, mcp: [])

    /// Opens the method text a turn adds, and marks it so a later turn of the same chat knows its history already holds it.
    public static let methodHeader = "Method for driving apps with the driver's tools (read_skill using-the-computer has it too):"

    /// What a turn about the desktop reads once per chat, in its context. A constant, so every replay is byte-exact.
    public static let methodNote = methodHeader + "\n" + usingTheComputer.instructions

    public static let skills: [RickSkill] = [
        usingTheComputer,
        RickSkill(name: "rewrite-on-screen", description: "Rewrite selected or identified text in the app on screen; preserve meaning and verify any requested replacement.", instructions: """
        Read the identified field's current text with get_window_state on its window; never invent text hidden from observation. If the selection or replacement scope is unavailable or ambiguous, ask the user to select it or identify the field. For a request to help rewrite, provide the revised text in chat first unless the user requests editing in place; when board is available, put it in a panel at focused instead (see its insert argument) and keep the chat reply short. Preserve facts, tone constraints and meaning. When replacement is requested, read again, check the original still matches, then select exactly that text and type_text the new text over it. Use cmd+a only when the user asked to replace the whole text. set_value replaces the whole value, so use it only when that is the intent. Do not submit, send or save unless requested. Verify the resulting text by reading the window again. A draft is not proof of an app edit.
        """, directory: nil, mcp: []),
        RickSkill(name: "enter-text", description: "Type exact requested text into an identified app field or prompt, without sending or running it unless requested.", instructions: """
        Read the app on screen with get_window_state and find the field. Use type_text on the field's element_token; a multi-line block goes in one type call, where a real newline presses Return and a backslash-n is typed literally. If several fields match, ask for the target. Inspect current text and insert with type at the caret. Replace existing text only when asked: select it, then type_text. Use the exact requested text, preserving spelling; no extra explanation inside the field. Obtain normal app consent through the tool. Secure fields are refused. Never press Return, Send, Submit or Run merely to finish typing. Verify the intended text by reading the window again. Do not blindly retry an uncertain write, since it may already have happened. State the actual blocker if the app refuses input; do not make a blanket claim that Rick cannot type.
        """, directory: nil, mcp: []),
        RickSkill(name: "move-items", description: "Move a clearly identified file or on-screen item to an explicit destination, with identity checks and outcome verification.", instructions: """
        Establish what “move” means: a file, an app item, or a visual object, and identify the exact source and destination. Observe the current app for on-screen references. Prefer files move for known file paths and invoke_menu or element_token clicks for app items; use drag with from and to points only for visual drag targets. If the destination is missing, ambiguous, or could overwrite another item, ask before changing it. Do not interpret moving as trashing or deleting. Inspect both source and destination immediately before acting. Perform the move once, then independently check the destination and source; a click or drag report alone does not prove a move. If verification fails, inspect before retrying and report uncertainty. Do not claim saving, syncing or uploading unless those requested effects were independently confirmed.
        """, directory: nil, mcp: [])
    ]
}
