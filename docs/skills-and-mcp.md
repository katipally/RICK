# Skills and MCP

Rick is a general assistant with normal chat as its default. Computer use is built in and does not replace chat with desktop automation. AI inference runs on this Mac with Apple's on-device model by default. It leaves the Mac only if you turn on Private Cloud Compute or add your own key for Anthropic, Google, OpenAI, MiniMax, OpenRouter or a custom server. External MCP tools may run local programs or contact remote services.

## Use a skill

Rick ships with enter-text, rewrite-on-screen and move-items workflows. Both chat and delegated desktop workers can read enabled workflows when relevant; a $ invocation is optional. These built-ins are versioned with the app, can be disabled and cannot be overwritten by an import.

Open Settings → Extensions → Skills → Import and choose a folder containing SKILL.md, or select that file. Enable the skill, then begin a message with $skill-name. Retry retains that turn's skill. The model can also read relevant enabled skill instructions using read_skill.

Example SKILL.md:

    ---
    name: concise-writing
    description: Make writing clearer while preserving the author's meaning.
    ---
    Edit the user's text for clarity. Prefer plain words.
    Consult references/style.txt when more guidance is needed.

The parser supports flat name/description/mcp frontmatter, quoted scalars, and folded/literal multiline descriptions. It is not a general YAML engine. Names use lowercase letters, numbers, and single hyphens, up to 64 characters. The body is required. Definition/reference files must be UTF-8 text up to 32 KB. Imports copy up to 100 files and 2 MB, reject symbolic links, and cannot overwrite an installed skill. Supporting text paths must remain inside the installed folder. Scripts/assets can be stored but are not executed or interpreted automatically.

Installed skills live in ~/.rick/skills/<name>/SKILL.md. Use Open skills folder and Refresh after manual edits. Disable a skill without deleting it. Remove imports through Settings; keep the original folder to reimport later.

Only a bounded metadata catalog and explicitly selected instructions enter the initial model context. Other instructions/references load through read_skill. The local context window still limits large skills: with the Apple model the selected instructions are cut to about 2,000 tokens with a note to use read_skill for the rest. Skills guide workflows and never create tools or grant OS permissions. A skill's `mcp:` line only chooses which already-configured MCP tools to offer.

## Skills that use MCP tools

A skill can name the MCP servers it depends on with one optional frontmatter line:

    ---
    name: folder-notes
    description: Summarize or search the text files in a folder.
    mcp: [filesystem/list_directory, filesystem/read_text_file]
    ---

`mcp:` takes an inline list (`[a, b]`) or a comma-separated value (`a, b`). Each entry is a server name from mcp.json (letters, numbers, `_`, `-`), or `server/tool` to narrow that server to specific tools. A bare server name beats `server/tool` entries for the same server. Up to 16 servers. A multiline `- item` list is not supported, and an invalid entry makes Settings report the skill as invalid. Other unknown keys are still ignored. `examples/skills/folder-notes` is a working example; it assumes a server named "filesystem" and its tool names, which depend on the server you installed, so adjust them.

When the skill is active, Rick connects its servers at once, in parallel with loading the model, and gives the model those tools as direct tools named `mcp_<server>_<tool>`. A direct tool has the real argument fields (strings, numbers, integers, booleans, enums, arrays, nested objects, required versus optional) instead of a JSON string, which small local models fill in far more reliably. Schema parts Rick cannot express (free-form objects, `oneOf`, mixed types, nesting deeper than 6 levels, objects over 24 fields, enums over 32 values) become a text field the model fills with JSON, which Rick parses back before sending. At most 8 direct tools are offered per turn, taken in the order the skill lists them. `find_mcp_tools` and `call_mcp_tool` stay available for every other tool and server.

Direct tools use the same safeguards as `call_mcp_tool`: arguments are checked against the server's schema, every call shows the server, tool and arguments for an approval (Always allow remembers the server as `mcp.call#system@<server>`, and Auto mode never asks), the turn shares the 16-operation budget, and each call appears as a step. Server tool and field descriptions are flattened to one line of at most 200 characters and are untrusted. A tool whose top-level fields cannot be listed this way, or whose name contains control characters, stays on `call_mcp_tool`. Arguments over 8 KB are refused before approval.

"Active" means you started the message with `$skill-name`. If the model instead loads a skill with `read_skill`, its servers connect and the model is pointed to `find_mcp_tools`; direct tools cannot be added once a reply has started.

If a declared server is not in mcp.json, is disabled, or does not connect within 15 seconds, the turn continues and the model is told in one line which servers are unavailable, so it does not invent their tools. Settings → Extensions → Skills lists each dependency with its state: configured (in mcp.json, not connected yet), connected, missing, disabled, or error with the reason.

`call_mcp_tool` keeps `argumentsJSON` as a string. A free-form `arguments` object is not possible there: a runtime schema can only describe known fields, and the tool is the same for every server.

## Computer use is built in

Computer use is not a skill and has no switch. The `computer` tool, `screen_context`, `desktop_worker`, `board_draw` (ink annotations for pointing and guiding, text panels you can Copy or Insert, and images; a Clear pill removes the ink) and `board_clear` are built in; Rick uses them only when a request needs an app or the screen. Settings → Privacy shows the Accessibility and Screen Recording grants. See the README for operations, approvals and limits.

Computer use runs inside Rick with no helper app, so Rick.app itself needs Accessibility and Screen Recording. Input is background-only window input. Unsupported background routes refuse. The explicit native fixture driver remains a foreground test path. Stop and mandatory screenshot boundaries remain in effect.

Explicit “read-only”, “draft only”, “show the draft”, or “do not change/edit/type” requests restrict that chat turn to screen/AX observation and enabled skill text. No input, clipboard, filesystem, MCP or delegation tools are registered. The observation wrapper rejects action operations even if the model calls them. This conservative phrase restriction can only remove capabilities; it does not understand every possible paraphrase or grant authorization. Worker budgets also block input for recognized explicit read-only goals.

For an exactly labeled editable field, type_text resolves the unique target inside the host, uses normal app consent and revalidates it before single-line insertion. It rejects ambiguous/truncated discovery, disabled or credential-like targets, control characters and newlines, and never dispatches a submit key. It does not replace a whole field or submit a form. computer selection reads at most 4,000 characters of selected text from the exact running app, without clipboard access or input; unreadable, secure, credential-like or changing selections refuse. This supports drafting a rewrite without assuming the entire field is selected. Editing a selected range still depends on the app exposing suitable accessible actions; unavailable scope requires clarification.

Worker skill reads share the tool ceiling and serial ownership. They cannot unlock observation-first checkpoint recovery, create completion evidence, start MCP servers, run scripts or expand the worker’s tool set.

## Add an MCP server

Open Settings → Extensions → MCP connections → Add. Paste a common mcpServers JSON configuration; Rick saves it to ~/.rick/mcp.json. You can also edit that file directly: changes apply while Rick runs, and an invalid edit is reported in Settings while the last good configuration stays in use. Each entry needs exactly one command or URL. Importing saves an enabled connection; it starts only when tested or used. Test lists its tools and displays the result. Disable/remove closes the connection and stops its child process if applicable.

Local stdio:

    {
      "mcpServers": {
        "my-local-tools": {
          "command": "/absolute/path/to/server",
          "args": ["--stdio"],
          "env": {},
          "protocolVersion": "2025-11-25"
        }
      }
    }

Remote Streamable HTTP:

    {
      "mcpServers": {
        "my-remote-tools": {
          "url": "https://example.com/mcp",
          "headers": {
            "Authorization": "Bearer YOUR_TOKEN_OR_ENV_REFERENCE"
          },
          "protocolVersion": "2026-07-28"
        }
      }
    }

For secrets, a header or env value can contain an environment reference in the form dollar sign + {VARIABLE_NAME}. The variable must exist in Rick's launch environment; a GUI-launched app does not automatically inherit shell startup settings.

Configuration values, including literal headers/env, are stored unencrypted in ~/.rick/mcp.json. Rick does not provide OAuth sign-in or Keychain token management. Use an absolute executable path for local servers; command and args are passed directly to Process without a shell. Programs invoked through env or a script's shebang must also be discoverable in the configured PATH.

Without a skill, the chat model discovers tools and their JSON schemas through find_mcp_tools, then calls call_mcp_tool (a skill can offer tools directly, see above). Every call shows the server, exact tool, and argument JSON for approval. Catalog discovery itself may launch the configured server. Tools can send their arguments to external services. The model is instructed to treat server descriptions/results as untrusted content.

## Supported MCP features and boundaries

- stdio and Streamable HTTP, including JSON and request-scoped SSE responses.
- Selected revisions: 2025-03-26, 2025-06-18, 2025-11-25, and 2026-07-28.
- Legacy initialize/initialized lifecycle and session headers for selected 2025 revisions; per-request metadata and routing headers without initialization for 2026-07-28.
- tools/list pagination, schema discovery, tools/call, error results, text and structured output. Non-text content is represented by a type marker.
- Bounded catalogs/results, request timeouts, cancellation, subprocess cleanup, and configuration identity checks across approval.

This is a tools-focused client. OAuth, sampling, resources, prompts, elicitation/MRTR interaction, subscriptions, asynchronous task extensions, legacy standalone SSE transport, and reconnect/resume are not implemented. Servers requiring these features fail explicitly. Protocol negotiation is explicit; Rick does not retry against another version automatically. A timeout/cancellation may follow a partially completed remote action; verify it in the service before retrying.

## Verification

Tests use disposable skill folders, fragmented stdio messages, local HTTP JSON/SSE fixtures, pagination, timeouts/cancellation, approval revocation, and native cursor rendering. Opt-in local-model tests verify that normal chat does not invoke computer use and that an actual model request reaches an MCP fixture with the requested arguments.

    swift test --package-path Packages/RickKit
    RICK_RUN_LOCAL_MODEL_TESTS=1 swift test --package-path Packages/RickKit --no-parallel

Native desktop fixtures remain separate; see README.

References: [Agent skills](https://learn.chatgpt.com/docs/build-skills), [MCP stdio](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio), [Streamable HTTP](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http), [2025 lifecycle](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle).
