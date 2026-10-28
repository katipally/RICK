---
name: folder-notes
description: Summarize or search the text files in a folder through a filesystem MCP server.
mcp: [filesystem/list_directory, filesystem/read_text_file, filesystem/search_files]
---
Example skill. It assumes an MCP server named "filesystem" in ~/.rick/mcp.json that exposes list_directory, read_text_file and search_files, such as the reference filesystem server. Rename the server or tools in the mcp line above to match what you have installed.

Work from the folder the user names. List it first, then read only the files the request needs. Quote file names exactly.
Summaries stay short and mention which files they came from. Never write or change files; this skill only reads.
If the filesystem tools are not available, say so and ask the user to add the server in Settings.
