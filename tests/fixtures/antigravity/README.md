# Antigravity CLI fixtures

What `agy` 1.5.13 sent and wrote in real runs: an isolated `HOME`, a local endpoint in place of the model. Paths are rewritten (`/work/project` is the workspace, `/home/dev` the home); ids are the runs' own.

A `tui-*.json` file is one TUI session: `reports` are the title command's payloads in arrival order (`at_ms` since the start, `lines` = how many steps the conversation's `transcript_full.jsonl` held when the report arrived; repeats that changed nothing are left out) and `transcripts` are those files as they ended, per conversation. Hook payloads appear in `reports` with `kind = "hook"` and `emitted`, the time the hook ran.

- `tui-turn.json` — one turn with permissions skipped (a file created, the same file replaced, a command), then `/fork` with a prompt of its own, then `/new`. No plugin. `compact` holds the same conversations' `transcript.jsonl`.
- `tui-prompts.json` — permission prompts answered "No" (a write), "Yes" (a command), a question answered, and a long command allowed and then cancelled with `<Esc>` while it ran. No plugin.
- `tui-prompts-hooks.json` — the same session with the bundled plugin's hooks.
- `tui-review.json` — a write refused because the file exists, then an artifact written with `RequestFeedback`: the session ends in `reviewing`.
- `hooks-subagent.json` — print mode with the plugin: the conversation starts a subagent and runs a nested `agy` in its shell. `hooks` are all three conversations' payloads as they arrived under the one launch; `index` is `conversation_summaries` afterwards.
- `mcp.json` — what the CLI sends the plugin's stdio MCP server: `server/discover`, `initialize`, `tools/list`, and a `tools/call` with its `_meta`.
- `tools.json` — the tools the CLI declares to the model, each with its parameter names (with an MCP server configured; without one the three MCP tools are absent).
