# Skills and MCP

Rick is a general assistant with normal chat as its default. Enabling computer use makes a skill available; it does not replace chat with desktop automation. All AI inference stays on this Mac, in Apple's on-device model or a downloaded open model. External MCP tools may run local programs or contact remote services.

## Use a skill

Open Settings → Skills → Import and choose a folder containing SKILL.md, or select that file. Enable the skill, then choose it from the sparkles menu beside the composer or begin a message with $skill-name. Selection applies to one message; Retry retains that turn's selection. The model can also read relevant enabled skill instructions using read_skill.

Example SKILL.md:

    ---
    name: concise-writing
    description: Make writing clearer while preserving the author's meaning.
    ---
    Edit the user's text for clarity. Prefer plain words.
    Consult references/style.txt when more guidance is needed.

The parser supports flat name/description frontmatter, quoted scalars, and folded/literal multiline descriptions. It is not a general YAML engine. Names use lowercase letters, numbers, and single hyphens, up to 64 characters. The body is required. Definition/reference files must be UTF-8 text up to 32 KB. Imports copy up to 100 files and 2 MB, reject symbolic links, and cannot overwrite an installed skill. Supporting text paths must remain inside the installed folder. Scripts/assets can be stored but are not executed or interpreted automatically.

Installed skills live in ~/.rick/skills/<name>/SKILL.md. Use Open skills folder and Refresh after manual edits. Disable a skill without deleting it. Remove imports through Settings; keep the original folder to reimport later. The built-in computer-use skill cannot be overwritten or removed.

Only a bounded metadata catalog and explicitly selected instructions enter the initial model context. Other instructions/references load through read_skill. The local context window still limits large skills. Skills guide workflows and never create tools or grant OS permissions.

## Computer use is one optional skill

Enable computer-use in Skills and expand Computer-use skill permissions to configure accessibility/visual control. Select it explicitly or request a task in apps. Ordinary conversation uses the regular chat model. The computer_use tool creates a desktop session only when called, and can run once per turn to avoid silently replaying desktop work. Explicit skill selection invokes it directly.

Visual mode has a gradient indigo pointer, white outline, click feedback, and a Rick badge. Its hotspot stays aligned to the actual input coordinate. It is a click-through overlay on the shared foreground desktop, not an independent background pointer. Stop/user-takeover behavior and mandatory screenshot boundaries remain in effect.

## Add an MCP server

Open Settings → MCP connections → Add. Paste a common mcpServers JSON configuration; Rick saves it to ~/.rick/mcp.json. You can also edit that file directly: changes apply while Rick runs, and an invalid edit is reported in Settings while the last good configuration stays in use. Each entry needs exactly one command or URL. Importing saves an enabled connection; it starts only when tested or used. Test lists its tools and displays the result. Disable/remove closes the connection and stops its child process if applicable.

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

The chat model discovers tools and their JSON schemas through find_mcp_tools, then calls call_mcp_tool. Every call shows the server, exact tool, and argument JSON for approval. Catalog discovery itself may launch the configured server. Tools can send their arguments to external services. The model is instructed to treat server descriptions/results as untrusted content.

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
    RICK_RUN_LOCAL_MODEL_TESTS=1 swift test --package-path Packages/RickKit

Native desktop fixtures remain separate; see README.

References: [Agent skills](https://learn.chatgpt.com/docs/build-skills), [MCP stdio](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio), [Streamable HTTP](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http), [2025 lifecycle](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle).
