# Rick: local-only computer-use roadmap

The selected constraint is on-device inference only: Apple’s `SystemLanguageModel`, or an open MLX model running through Foundation Models. Visual desktop tasks still use Apple’s model. Keep inference local. Model capability and context limits remain real constraints; adding tools does not establish parity with Codex. Evaluate completed tasks rather than counting tools.

## Capability comparison

The Codex session used for this review exposes terminal/file tools, browser/native computer control, web retrieval, connected service tools, and task-specific skills. Those tools and credentials belong to that host environment; Rick does not inherit them. Public documentation describes an agent harness and computer-tool integration patterns, but does not establish that this particular desktop host's browser/native automation bridge can be embedded in a third-party Mac app.

| Capability | Rick now | Next local implementation |
| --- | --- | --- |
| Tool execution | Native tool calling for accessibility; bounded local visual-agent loop | Unified tool registry, capability discovery, and common result/error envelopes |
| Native app observation | Accessibility trees, window IDs, app-filtered screenshots, local OCR | Accessibility pagination/search, app-state assertions, richer visual targeting |
| Native actions | App launch, press/text replacement, mouse movement/clicks/drag/scroll, Unicode typing and shortcuts | Wider app-specific validation and recovery |
| Browser automation | Visual control and accessibility | Local browser extension with tab identity, DOM targets, and host permissions |
| Visual control | ScreenCaptureKit, cyan Rick cursor, foreground driver, local image observer and typed planner | More robust grounding, preview UI, broad app evaluation |
| Files and code | Attached text files only | User-selected workspace roots, bounded reads/search, reviewable patches, sandboxed subprocesses |
| Long tasks | Up to 40 decisions per turn; latest screen plus ten action summaries; cancellation and takeover | Persistent task state and resumable checkpoints |
| Skills | Imported SKILL.md workflows and text references; composer selection and read-on-demand tool; computer use is optional | Script execution policies and declared tool dependencies |
| Approvals | Per-change accessibility approval; per-app visual approval for the current turn | Persistent app policy controls and action previews for consequential changes |
| Evidence | Live activity, mandatory post-action screenshots, fixture state assertions | Persistent call/result records and general task-level outcome assertions |

## Build order

1. **Strengthen task completion checks.** The driver now requires screen evidence before input, invalidates it before dispatch, and captures afterward. The planner uses a fresh local session per decision, separate image perception, and local OCR. Model-directed interpretation can still be wrong. Add task-specific assertions and independent verification before accepting completion for important work.
2. **Improve accessibility coverage.** Add window selection, element search, and pagination before expanding the action set. Fixed tree truncation can miss the control a task needs. Keep UI text out of instruction channels and avoid exposing secure field descendants.
3. **Persist tool evidence and task state.** Save tool calls/results separately from assistant prose, with parent turn IDs and timestamps. Redact sensitive values. Resume by observing current state; never replay stored actions automatically. Keep recent observations in the small local context and retain the full audit locally.
4. **Add a local browser extension.** DOM targeting should precede coordinate clicking for browser tasks. Maintain tab identity and reject stale document/element IDs. Test navigation, rerenders, browser restart, and prompt injection from page content.
5. **Expand visual validation.** Screen capture and foreground input now exist, including negative-origin/scaled-coordinate tests and a native fixture. Test real multi-display layouts, complex menus/dialogs, drag destinations, custom-rendered controls, and permission revocation. Public CGEvent injection shares the foreground desktop; the Rick cursor is an identifying overlay, not an isolated background session.
6. **Add workspace tools and skills.** Start with selected-root file search/read and patch previews. Use a constrained process runner with timeouts, bounded output, and cancellation if shell execution is added. Start skills with common Mac tasks; load only relevant instructions and tool schemas into context.
7. **Evaluate autonomy across tasks.** Measure completion rate, incorrect actions, tool calls, latency, context failures, and user interventions. Keep fixture-state assertions rather than accepting a model's success claim. Include malicious UI instructions, stale controls, wrong-window selection, and failed writes. Publish results for the actual installed Apple model. Per-app consent currently covers one visual turn; it is not permanent authorization.

## Manual acceptance task for the current slice

1. Launch the new build and keep computer use off. Chat should behave as before without requesting Accessibility access.
2. Enable computer use, grant Accessibility to that build, and open a disposable TextEdit document.
3. Ask Rick to inspect TextEdit. Confirm the activity row names the app and the model reports only observed information.
4. Ask Rick to replace document text with a harmless sentence. Verify the approval identifies TextEdit, the target, and exact text. Cancel: no change should occur and the turn should stop using the computer tool.
5. Repeat and approve once. Inspect the document yourself and confirm Rick reinspects before reporting completion. Unsupported TextEdit accessibility behavior should produce a failure rather than simulated success.
6. Leave an approval pending longer than 30 seconds; approving should require a fresh observation. Test Stop while approval is pending, disabling computer use between turns, and revoking Accessibility.

For visual mode, enable the additional switch and grant Screen Recording. Test the floating Stop panel, human mouse/keyboard takeover, screenshot cropping, full-display menu view, and approval when switching apps. Native input tests use only `scripts/desktop-fixture.swift`; see README for opt-in commands. The ordinary local lookup-tool probe proves adapter integration only. The screenshot probe measures local perception/planning; native event-delivery and complete task tests are separate so failures cannot be hidden behind a model's prose.

## References

- [OpenAI computer-use guide](https://developers.openai.com/api/docs/guides/tools-computer-use): observation/action loop and environment integration. Use as architecture reference; Rick does not use the OpenAI API.
- [October 2026 Computer Use documentation](https://learn.chatgpt.com/docs/computer-use): supported desktop permissions and behavior. Codex's macOS background isolation is beyond Rick's current foreground driver.
- [Codex app-server](https://learn.chatgpt.com/docs/app-server): public harness integration surface. Evaluated as an alternative, not implemented because Rick remains Apple-only.
- [Apple Foundation Models tool calling](https://developer.apple.com/documentation/foundationmodels/expanding-generation-with-tool-calling): native local tool execution and transcripts.
- [Apple accessibility attribute access](https://developer.apple.com/documentation/applicationservices/1462085-axuielementcopyattributevalue): native UI observation API.
