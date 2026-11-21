#!/bin/zsh
# Regenerates Packages/RickKit/Sources/RComputer/Resources/driver-tools.json, the driver tool schemas Rick sends the model, from the linked driver library.
# Keeps the tools Rick exposes (RChat/DriverToolNames.swift) plus the session and cursor tools the host calls itself. Run it after every change to a driver tool.
set -euo pipefail
root=${0:A:h:h}
names=$root/Packages/RickKit/Sources/RChat/DriverToolNames.swift
out=$root/Packages/RickKit/Sources/RComputer/Resources/driver-tools.json
cd "$root/Driver"
# A bare environment, so Xcode's variables never make cargo rebuild everything the next time it runs in a terminal.
dump=$(env -i HOME="$HOME" PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin" MACOSX_DEPLOYMENT_TARGET=27.0 cargo run --locked --quiet --profile rick-dev -p rick-computer --example dump-tools)
print -r -- $dump | python3 -I -c '
import json, re, sys
source = open(sys.argv[1]).read()
exposed = set()
for block in ("observation", "acting"):
    body = re.search(r"static let " + block + r": Set<String> = \[(.*?)\n    \]", source, re.S).group(1)
    exposed |= set(re.findall(r"\"([a-z_]+)\"", body))
# Not exposed to the model; the host calls them for sessions and the agent cursor.
host = {"start_session", "end_session", "list_sessions", "get_session", "get_agent_cursor_state", "set_agent_cursor_enabled", "set_agent_cursor_motion", "set_agent_cursor_theme"}
snapshot = json.load(sys.stdin)
have = {tool["name"] for tool in snapshot["tools"]}
# replay_demo is Rick own tool, not the driver.
missing = exposed - have - {"replay_demo"}
if missing:
    sys.exit("the driver has no tool named " + ", ".join(sorted(missing)))
snapshot["tools"] = sorted(({key: tool[key] for key in ("name", "description", "inputSchema")} for tool in snapshot["tools"] if tool["name"] in exposed | host), key=lambda tool: tool["name"])
with open(sys.argv[2], "w", encoding="utf-8") as file:
    file.write(json.dumps(snapshot, indent=1, sort_keys=True, ensure_ascii=False) + "\n")
' "$names" "$out"
print "wrote $out"
