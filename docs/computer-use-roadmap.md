# Rick: local-only computer-use roadmap

The constraint is on-device inference only: Apple's `SystemLanguageModel`, or an open MLX model (Qwen3.5) running through Foundation Models. Computer use is always on and is a core part of Rick. Model capability and context limits remain real constraints; adding tools does not establish parity with Codex. Evaluate completed tasks rather than counting tools.

## Capability comparison

The Codex session used for this review exposes terminal/file tools, browser/native computer control, web retrieval, connected service tools, and task-specific skills. Those tools and credentials belong to that host environment; Rick does not inherit them. Public documentation describes an agent harness and computer-tool integration patterns, but does not establish that this particular desktop host's browser/native automation bridge can be embedded in a third-party Mac app.

| Capability | Rick now | Next local implementation |
| --- | --- | --- |
| Tool execution | `computer` (accessibility) and `computer_use` (visual) are in every turn; shared per-turn approvals, budgets and trace | Unified registry with capability discovery and common result envelopes |
| Native app observation | Ranked, paged element search over a whole app or one window, stable refs, window lists, menu bar access; per-action app digests | App-state assertions authored per task; web content through a browser extension |
| Native actions | Press, set value, type, focus, scroll, menu by path, shortcut, open, raise, close, all without moving the pointer; visual click/drag/scroll/type for the rest | Wider app-specific validation and recovery |
| Browser automation | Accessibility and visual control | Local browser extension with tab identity, DOM targets, and host permissions |
| Visual control | ScreenCaptureKit at native density, OCR at full resolution, Set-of-Marks boxes from AX and OCR, one planner call with an image attachment on vision models, observer fallback for Apple's model | Drive marks that carry an AX ref through AX press instead of a synthetic click; real multi-display and Spaces evaluation |
| Files and code | `files` (search, list, read, write, move, trash) and `shell` tools in the home folder with approvals, bounded output and timeouts; attached text files | User-selected workspace roots, reviewable patches, sandboxed subprocesses |
| Long tasks | 40 decisions per visual run, one shared 40-call budget for both tools, ten minutes per turn | Persistent task state and resumable checkpoints |
| Skills | Imported SKILL.md workflows and text references; skills declare MCP dependencies that become direct tools; computer use is not a skill | Script execution policies |
| Approvals | First action per app per task; destructive targets and password-like fields always ask with the exact target; secure fields refused | Persistent app policy controls and action previews for consequential changes |
| Evidence | Live act/verify steps saved with each reply (arguments, result, duration), per-action verification, a separate completion check on the visual path, fixture assertions | Redaction of sensitive values and general task-level outcome assertions |

## Build order

1. **Strengthen task completion checks. Done for the visual agent, partial for accessibility.** Every action is followed by an observation and a verdict (value read back, focus, window set, new text, control state, scroll position; visual: OCR text and window list before and after). A failed verdict is shown in the chat and fed into the next decision. The visual agent must pass an independent look at the current screen before it reports success, and says it could not confirm after two rejections. Left: task-specific end-state assertions for important work, and a completion check for tasks the main model finishes with the `computer` tool alone (today it relies on the per-action verdicts).
2. **Improve accessibility coverage. Done.** Find by role and text with ranking and paging, window scoping, stable fingerprinted refs that re-resolve, menu paths, scroll, focus, shortcuts, window raise and close. Secure fields are never read or written. Left: web areas in browsers are searchable but large; consider role-aware pruning. Lazily populated menus can appear empty until opened.
3. **Persist tool evidence and task state. Evidence done, task state not started.** Tool steps are stored as `.tool` blocks inside the assistant reply, so they reload in History, apart from the prose. Left: redact sensitive values, and resume by observing current state; never replay stored actions automatically.
4. **Add a local browser extension. Not started.** DOM targeting should precede coordinate clicking for browser tasks. Maintain tab identity and reject stale document/element IDs. Test navigation, rerenders, browser restart, and prompt injection from page content.
5. **Expand visual validation. Partly done.** Marks, adaptive scaling, negative-origin and Retina mapping are covered by tests, and the capture follows the window's display. Left: test real multi-display layouts and Spaces (a window on another Space is reported as missing), complex menus/dialogs, drag destinations, custom-rendered controls, and permission revocation mid-task. Public CGEvent injection shares the foreground desktop; the Rick cursor is an identifying overlay, not an isolated background session.
6. **Add workspace tools and skills. Partly done.** The `files` and `shell` tools exist, with approvals, bounded output and timeouts for shell, and skills can declare MCP dependencies. Left: selected-root scoping, patch previews, and script execution policies for skills.
7. **Evaluate autonomy across tasks. Not started.** Measure completion rate, incorrect actions, tool calls, latency, context failures, and user interventions on the installed models, including Qwen3.5 through the single-call vision path, which has only been exercised against fakes. Include malicious UI instructions, stale controls, wrong-window selection, and failed writes. Per-app consent covers one turn; it is not permanent authorization.

## Manual acceptance script

Grant Rick Accessibility and Screen Recording in Settings → Permissions first (its status updates live). Use a disposable account or document, and watch the activity rows: `observe`, `act` and `verify` steps stream as they happen.

1. In Notes, create a note titled `Rick test` with the text `Hello from Rick`. Expect one "Allow Rick to control Notes for this task?" prompt and no pointer movement. Check the note yourself.
2. In System Settings, turn on Dark Mode. Expect `find`, a press, and a verified step. Turn it back off afterwards.
3. In Safari, open apple.com and click Support. This uses `computer`; if the page is not reachable that way, Rick should say so and use `computer_use` (Rick cursor, Stop panel, numbered marks).
4. In Finder, make a folder on the Desktop named `Rick Z`. Check for exactly one folder.
5. Destructive check: ask Rick to delete the note from step 1 in Notes. A second prompt must name the exact control (for example `button “Delete”`) even though Notes is already allowed. Deny it: nothing changes and Rick stops using the computer for that turn.
6. Secure fields: ask Rick to type a password into a login sheet. It must refuse; a field merely titled like a password asks with the field name and a character count.
7. Revoke Accessibility in System Settings mid-conversation and repeat step 1. The answer should be one short message pointing at Settings → Permissions, with no hang.
8. Stop and takeover: start a visual task, then move the mouse. It must end. Repeat with Control–Option–Escape and with Stop in the chat.

Opt-in automated checks use only `scripts/desktop-fixture.swift`; see the README for the commands (`RICK_RUN_COMPUTER_TESTS`, `RICK_RUN_DESKTOP_TESTS`, `RICK_RUN_AGENT_DESKTOP_TESTS`). The ordinary local lookup-tool probe proves adapter integration only.

## References

- [OpenAI computer-use guide](https://developers.openai.com/api/docs/guides/tools-computer-use): observation/action loop and environment integration. Use as architecture reference; Rick does not use the OpenAI API.
- [October 2026 Computer Use documentation](https://learn.chatgpt.com/docs/computer-use): supported desktop permissions and behavior. Codex's macOS background isolation is beyond Rick's current foreground driver.
- [Codex app-server](https://learn.chatgpt.com/docs/app-server): public harness integration surface. Evaluated as an alternative, not implemented because Rick remains Apple-only.
- [Apple Foundation Models tool calling](https://developer.apple.com/documentation/foundationmodels/expanding-generation-with-tool-calling): native local tool execution and transcripts.
- [Apple accessibility attribute access](https://developer.apple.com/documentation/applicationservices/1462085-axuielementcopyattributevalue): native UI observation API.
