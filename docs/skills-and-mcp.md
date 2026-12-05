# Skills and MCP

Rick is a general assistant with normal chat as its default. Computer use is built in and does not replace chat with desktop automation. AI inference runs on this Mac with Apple's on-device model by default. It leaves the Mac only if you turn on Private Cloud Compute or add your own key for Anthropic, Google, OpenAI, MiniMax, OpenRouter or a custom server. External MCP tools may run local programs or contact remote services.

## Use a skill

Rick ships with built-in workflows: using-the-computer, enter-text, rewrite-on-screen and move-items for the desktop, general guides for choosing-the-right-tool and multi-step-goals, and guides for calendar and time, mail and messages, files and shell, web and browser, recall, tasks and watching, voice and brief, and about Rick. Both chat and delegated desktop workers can read enabled workflows when relevant; a $ invocation is optional. The core of choosing-the-right-tool and multi-step-goals is in Rick's system prompt, and a turn about the desktop reads using-the-computer once per chat in its context, so none of them needs a read_skill call. These built-ins are versioned with the app, can be disabled and cannot be overwritten by an import.

Open Connections → Skills → Import and choose a folder containing SKILL.md, or select that file. Enable the skill, then begin a message with $skill-name. Retry retains that turn's skill. The model can also read relevant enabled skill instructions using read_skill.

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

When the skill is active, Rick connects its servers at once, in parallel with loading the model, and gives the model those tools as direct tools named `mcp_<server>_<tool>`. A direct tool has the real argument fields (strings, numbers, integers, booleans, enums, arrays, nested objects, required versus optional) instead of a JSON string, which small local models fill in far more reliably. Schema parts Rick cannot express (free-form objects, `oneOf`, mixed types, nesting deeper than 6 levels, objects over 24 fields, enums over 32 values) become a text field the model fills with JSON, which Rick parses back before sending. At most 8 direct tools are offered per turn, taken in the order the skill lists them. Every other tool and server is reachable through `find`, which loads matching tools as direct tools for the next round.

Direct tools have these safeguards: arguments are checked against the server's schema, every call shows the server, tool and arguments for an approval (Always allow remembers the server as `mcp.call#system@<server>`, and Auto mode never asks), the turn shares the 16-operation budget, and each call appears as a step. Server tool and field descriptions are flattened to one line of at most 200 characters and are untrusted. A tool whose top-level fields cannot be listed this way, or whose name contains control characters, is not offered. Arguments over 8 KB are refused before approval.

"Active" means you started the message with `$skill-name`. If the model instead loads a skill with `read_skill`, its servers connect and the model is pointed to `find`, which loads their tools as direct tools for the next round.

If a declared server is not in mcp.json, is disabled, or does not connect within 15 seconds, the turn continues and the model is told in one line which servers are unavailable, so it does not invent their tools. Connections → Skills lists each dependency with its state: configured (in mcp.json, not connected yet), connected, missing, disabled, or error with the reason.

## Computer use is built in

Computer use is not a skill and has no switch. The driver's app tools, `desktop_worker` and `board` (text panels you can Copy or Insert, and images) are built in; Rick uses them only when a request needs an app or the screen. Settings → Privacy shows the Accessibility and Screen Recording grants. See the README for operations, approvals and limits.

Computer use runs on a driver compiled into Rick and running inside its own process with no child process, so Rick.app itself needs Accessibility and Screen Recording. The driver works in the background by default, through accessibility actions and per-process input, and brings an app forward only when an action cannot work otherwise. Stop and the approval gate remain in effect.

Explicit “read-only”, “draft only”, “show the draft”, or “do not change/edit/type” requests restrict that chat turn to screen/AX observation and enabled skill text. No input, clipboard, filesystem, MCP or delegation tools are registered. The observation wrapper rejects action operations even if the model calls them. This conservative phrase restriction can only remove capabilities; it does not understand every possible paraphrase or grant authorization. Worker budgets also block input for recognized explicit read-only goals.

`type` inserts at the caret of the focused or named field; a real newline in the text presses Return. `set_value` refuses a text area that already holds text, so existing text is replaced only by selecting it first. Secure and credential-like fields are refused.

Worker skill reads share the tool ceiling and serial ownership. They cannot unlock observation-first checkpoint recovery, create completion evidence, start MCP servers, run scripts or expand the worker’s tool set.

## Built-in connectors

Connections → MCP → Browse connectors lists servers Rick can add without JSON. Pick one, fill in what it asks for, and Connect: Rick saves the entry to ~/.rick/mcp.json under the connector's id, then tests it, which opens sign-in when the server needs it. A connector with the same id as an existing server is only replaced after you confirm. The list is `Packages/RickKit/Sources/RMCP/Resources/connectors.json`.

- **Sign in** (Notion, Linear, Todoist, Stripe, Atlassian): no setup. Rick registers itself and opens the service's sign-in sheet.
- **API key** (GitHub): paste a token. It is saved to the Keychain as `<id>.<name>` and mcp.json holds only `Bearer ${keychain:github.token}`. Create a fine-grained token at github.com/settings/personal-access-tokens.
- **Your own OAuth client** (Gmail, Google Calendar, Google Drive, Slack): the service does not let Rick register itself, so you create a client and paste its ID. The ID goes to `clientId` and an optional secret to the Keychain as `<id>.clientSecret`, referenced by `clientSecret`.

Google (guide: developers.google.com/workspace/guides/configure-mcp-servers):

1. In Google Cloud, create an OAuth client of type "Desktop app" and tick "Use this client for an AI-powered agent" if shown. Google accepts the loopback redirect for Desktop clients without registering it.
2. Enable the product API and its MCP service in the same project (for example `gmail` and `gmailmcp`).
3. Add the scopes listed in the connector's sheet under Data Access on the consent screen.
4. Paste the client ID, and the secret if Google gave one.

Slack (docs.slack.dev/ai/mcp-server): create or reuse a Slack app, then paste its client ID and client secret. Slack's server does not support dynamic client registration and needs the secret.

A pre-registered client always signs in through a loopback `http://127.0.0.1` listener. Google Desktop clients accept that automatically. For Slack, add `http://127.0.0.1` as a redirect URL in the app settings.

## Add an MCP server

Open Connections → MCP → MCP connections → Add. Paste a common mcpServers JSON configuration; Rick saves it to ~/.rick/mcp.json. You can also edit that file directly: changes apply while Rick runs, and an invalid edit is reported in Settings while the last good configuration stays in use. Each entry needs exactly one command or URL. Importing saves an enabled connection; it starts only when tested or used. Test lists its tools and displays the result. Disable/remove closes the connection and stops its child process if applicable.

Local stdio:

    {
      "mcpServers": {
        "my-local-tools": {
          "command": "/absolute/path/to/server",
          "args": ["--stdio"],
          "env": {}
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

A header or env value can also be `keychain:NAME` (or `${keychain:NAME}` inside a longer value). Rick reads it from the Keychain when it connects. Set the secret under Settings > MCP > Keychain secrets. A server added from Settings, pasted JSON or `rick mcp add` has every header or env value that looks like a credential saved to the Keychain as `<server>.<key>` before mcp.json is written, so the file holds only the `keychain:` reference; if that name is not 1-64 letters, numbers, dots, underscores or hyphens the add fails instead. A literal you type into mcp.json by hand stays unencrypted until you press **Move to Keychain** in Settings, which rewrites it the same way.

To list one service twice, such as Work and Personal, add two entries with different names and an `"account"` label each. The label is shown in approvals and is part of the configuration identity and of the OAuth token key.

### OAuth

A remote server that answers 401 (or 403 with `insufficient_scope`) starts sign-in on the call that hit it, then that call is retried once. Rick follows the MCP authorization spec: Protected Resource Metadata (RFC 9728) from `WWW-Authenticate` or the well-known paths, authorization server metadata (RFC 8414, then OpenID discovery) with the issuer checked, the authorization code flow with PKCE S256, the RFC 8707 `resource` parameter on both requests, and the RFC 9207 `iss` check before the code is used. The client comes from, in order: a pre-registered client, a Client ID Metadata Document, then Dynamic Client Registration. For a pre-registered client add `"clientId"` (and optionally `"clientSecret": "keychain:NAME"`, never the secret itself) to the entry, set them under Settings > MCP > Advanced, or pass `--client-id` and `--client-secret keychain:NAME` to `rick mcp add`; Rick then never registers and signs in through a loopback `http://127.0.0.1` listener, so register that redirect with the service. Otherwise, with a hosted Client ID Metadata Document (below), Rick prefers it whenever the authorization server supports it, and signs in through a loopback `http://127.0.0.1` listener because the document lists only loopback redirects. A `scope` in the challenge is added to the scopes already granted.

To use a Client ID Metadata Document, copy `docs/oauth/client-metadata.json` to a static host such as GitHub Pages and set its `client_id` to the exact URL it is served from (HTTPS, with a path).
Then add the string key `RickMCPClientMetadataURL` with that same URL to the app's Info.plist. Unset, Rick registers dynamically as before.

The app signs in through a system web sheet that returns to `rick://oauth/callback`, except with a pre-registered client or a Client ID Metadata Document, which use the loopback listener. A process with no window, such as the `rick` CLI path, uses a one-shot listener on `127.0.0.1` and the default browser. Tokens and the client registration are kept in the Keychain under `mcp:<server>:<account>` (account `default` when unset), never in mcp.json or logs. Expired access tokens are refreshed with rotation, and concurrent refreshes for one server and account share one request. A token is sent only to the MCP server it was issued for. Discovery URLs must be HTTPS and must not resolve to private or loopback addresses unless the MCP server itself is on localhost. Each sign-in request resolves the name once, vets every address, and connects to one of those addresses with TLS checked against the original host, so DNS rebinding cannot redirect it. Behind a system proxy the request goes through URLSession and the address it connected to is checked afterward. A `headers` entry named Authorization turns Rick's sign-in off for that server. **Sign out** in Settings forgets the saved tokens.

Transport failures and 429/502/503/504 responses are retried twice with backoff, but a tool call is only retried when the server cannot have run it (429, 503). An expired legacy session (404) re-initializes and retries once.
A local server's `command` can be an absolute path or a bare name such as `npx`. A bare name is found through `/usr/bin/env` on the PATH from your login shell, so tools installed by Homebrew or a version manager resolve even when Rick is launched from the Dock. Command and args are passed directly to Process without a shell. Programs a script starts through its shebang must also be on that PATH.

Without a skill, the chat model finds a server's tools through `find`, which loads the matching ones as direct tools (a skill can offer tools directly, see above). On Anthropic, `find` connects the server and adds its tools to the list once, and Anthropic's own tool search finds them. Every call shows the server, exact tool, and argument JSON for approval. Catalog discovery itself may launch the configured server. Tools can send their arguments to external services. The model is instructed to treat server descriptions/results as untrusted content.

## Supported MCP features and boundaries

- stdio and Streamable HTTP, including JSON and request-scoped SSE responses.
- Selected revisions: 2025-03-26, 2025-06-18, 2025-11-25, and 2026-07-28. The version is negotiated automatically (2026-07-28 first, then the initialize handshake) unless an entry sets `protocolVersion`; an entry that sets `"2025-11-25"` is treated as unset.
- Legacy initialize/initialized lifecycle and session headers for selected 2025 revisions; per-request metadata and routing headers without initialization for 2026-07-28.
- tools/list pagination, schema discovery, tools/call, error results, text and structured output. Non-text content is represented by a type marker.
- OAuth sign-in with Keychain-held tokens, `keychain:` secret references, and per-entry account labels, described above.
- Bounded catalogs/results, request timeouts, cancellation, subprocess cleanup, and configuration identity checks across approval.

This is a tools-focused client. Sampling, resources, prompts, subscriptions, asynchronous task extensions, legacy standalone SSE transport, and resuming a dropped stream are not implemented. Elicitation is supported in form mode only (see below); URL mode and other server requests are declined. Servers requiring these features fail explicitly. Protocol negotiation is explicit; Rick does not retry against another version automatically. A timeout/cancellation may follow a partially completed remote action; verify it in the service before retrying.

Elicitation: when a server asks for typed values (`elicitation/create`, flat fields of string, number, integer, boolean or single-select enum), Rick shows a card headed with the server's name, marks the text as the server's, validates the answers against the schema, and sends Send as accept, Decline as decline, Cancel as cancel. It works over stdio on older protocol versions and through the 2026-07-28 multi round trip retry. Servers that ask over a legacy HTTP stream are not answered. Rick declares the capability only where a card can be shown, so the `rick` CLI path never offers it and servers fall back to their own behaviour.

## Verification

Tests use disposable skill folders, fragmented stdio messages, local HTTP JSON/SSE fixtures, pagination, timeouts/cancellation, approval revocation, and native cursor rendering. Opt-in local-model tests verify that normal chat does not invoke computer use and that an actual model request reaches an MCP fixture with the requested arguments.

    swift test --package-path Packages/RickKit
    RICK_RUN_LOCAL_MODEL_TESTS=1 swift test --package-path Packages/RickKit --no-parallel

Native desktop fixtures remain separate; see README.

References: [Agent skills](https://learn.chatgpt.com/docs/build-skills), [MCP stdio](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio), [Streamable HTTP](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http), [2025 lifecycle](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle).
