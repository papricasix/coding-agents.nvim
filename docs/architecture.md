# Architecture

The map of the plugin, for reading the code. The repository is coding-agents.nvim and the Lua module `coding_agents` (its former names, `claudecode` and `claude_agents`, still load through aliases in `compat.lua`); every path below is under `lua/coding_agents/` unless it says otherwise. [subsystems.md](subsystems.md) has the reasoning and the measurements behind each piece.

## Three channels

Claude Code reaches Neovim three ways, and every feature rides one or more of them.

```text
claude (CLI)
 ├── WebSocket + MCP ─────▶ server/ ─▶ tools/ ─▶ diff.lua, open_file, ...
 │   ◀── selection_changed, at_mentioned
 ├── hooks ───────────────▶ scripts/live_cursor_hook.lua ── RPC ──▶ live_cursor.dispatch
 └── transcripts (.jsonl) ◀── agents/transcript.lua ──▶ agents_view
```

- **The IDE protocol**: the WebSocket and MCP protocol the VS Code extension speaks. Claude calls tools in Neovim, and Neovim tells Claude what you have selected. This is the core the fork inherited from upstream.
- **Hooks**: the protocol carries editor actions only, never what Claude is doing. Features that need to know inject Claude Code hooks when they launch Claude.
- **Transcripts**: what a conversation did, including one that ran outside Neovim, is read from the CLI's own store on disk.

## The core

- **Server** (`server/`): a WebSocket server in pure `vim.loop`, RFC 6455. `tcp.lua` listens on 127.0.0.1 only, `handshake.lua` upgrades the connection and checks the token in `x-claude-code-ide-authorization`, `frame.lua` parses frames, `client.lua` tracks connections, and `utils.lua` has SHA-1 and base64 in Lua. `server/init.lua` dispatches JSON-RPC to the tools.
- **Lock files** (`claude/lockfile.lua`): each server writes `~/.claude/ide/<port>.lock` (`$CLAUDE_CONFIG_DIR/ide/` when set) with its token and workspace folders. A Claude the plugin launches is told the port through `CLAUDE_CODE_SSE_PORT` and reads the token from the lock; one started elsewhere finds Neovim through it with `/ide`. Locks left by a crashed Neovim are swept at setup.
- **MCP tools** (`tools/`): one file per tool, registered in `tools/init.lua`. A tool without a schema (`close_tab`) is internal and never offered to Claude. Each answers `{ content = { { type = "text", text = <JSON> } } }`.
- **Selection** (`selection.lua`): sends `selection_changed`, debounced, as you move. `:AgentSend`, `:AgentAdd` and `:AgentTreeAdd` (legacy `:ClaudeCode*` aliases still work) send `at_mentioned`; `integrations.lua` reads the files under the cursor in a file explorer.
- **Diffs** (`diff.lua`): `openDiff` holds the tool call open (its handler runs in a coroutine) until you write the proposal (`FILE_SAVED`) or close it (`DIFF_REJECTED`). The native provider is a vimdiff across two windows, the unified provider one buffer with inline marks from unified.nvim; `diff_opts.provider = "auto"` picks unified when it loads.
- **Terminal** (`terminal.lua`, `terminal/`): builds the `claude` command and its environment (the port, the hook settings, the session flags), or OpenCode's (see [OpenCode](#opencode)), and hands it to a provider: `snacks.lua`, `native.lua`, `external.lua` or `none.lua`. A provider holds one terminal per tabpage.

`init.lua` holds setup, the commands and the instance registry, and `config.lua` every default and the validation of your options.

## Instances

Every Claude gets a server of its own, with its own port, token and lock file. A tab's own Claude is registered as `tab:<tabpage>`; in agents mode each agent is `agent:<session id>` (`start_agent_instance`). `require("coding_agents").instances` holds them by id, and `tab_instance` points from a tabpage to its own one.

Before the server dispatches a message it records who sent it in `request_context.lua`, and tool handlers read that (`request_context.tab()`, `.session_id()`) to decide where a diff or a file belongs. That is how one agent's `closeAllDiffTabs` leaves a sibling's pending diff alone. The value is per message, so a handler that yields reads it first.

## The hook side channel

`live_cursor.build_launch_injection` writes a settings file and adds `--settings <file>` to the launch command, leaving your own settings untouched. It registers only the events the enabled features need.

The hook command is Neovim's own binary (`vim.v.progpath`) running `scripts/live_cursor_hook.lua` with `--headless -u NONE -l`, so no shell tools are involved and Windows behaves like everything else. The script reads the event JSON from stdin, connects to the running Neovim's RPC socket (`CODING_AGENTS_NVIM_SERVER`, set at launch) and calls `live_cursor.ingest`, stamped with the tab Claude was launched in (`CODING_AGENTS_NVIM_TAB`) and, for an agent, its launch (`CODING_AGENTS_AGENT_ID`). `live_cursor.dispatch` then hands the event to each consumer:

| Module              | Feature             | What it takes from the hooks                                                                                    |
| ------------------- | ------------------- | --------------------------------------------------------------------------------------------------------------- |
| `status.lua`        | Per-tab status      | Every lifecycle event, folded into busy, waiting, done, idle                                                    |
| `agents_view.lua`   | Agents              | Live state when `agents.source` resolves to hooks; `SessionStart` always, since `/clear` swaps the conversation |
| `session_state.lua` | Session persistence | The conversation id each event carries, correcting the `--session-id` it launched with                          |
| `plan_view.lua`     | Plan view           | `ExitPlanMode`                                                                                                  |
| `live_cursor.lua`   | Live cursor         | `PreToolUse` for the file tools                                                                                 |

The plan view and the live cursor open windows, so they stand down for an event from an agent. Every hook event starts a headless Neovim, which is why these features are opt-in, and they only work for a Claude the plugin launched. An interrupted turn fires no hook at all, so `claude/interrupt_watch.lua` tails the transcript for the CLI's interrupt marker instead.

## The agents view

`agents_view.lua` owns the tab: the layout, the keys and the redraw loop. Its source of truth is the CLI's transcript store, `~/.claude/projects/<slug>/<id>.jsonl`, where the slug is the project directory with every non-alphanumeric character turned into `-` (long paths are cut and hashed). Counts, titles, activity and subagents all come from there, which is why conversations from other editors show up and nothing is lost on a restart. Live updates come from polling each transcript's mtime (`agents.poll_ms`) or from the hooks above.

Agents run in `agents/registry.lua`, not in the terminal providers: one terminal buffer per agent, hidden rather than closed, so switching is a buffer swap and the agent you leave keeps working.

| `agents/`                                                            | What it does                                                                    |
| -------------------------------------------------------------------- | ------------------------------------------------------------------------------- |
| `transcript.lua`                                                     | Finds and folds transcripts, reading only what was appended since the last fold |
| `model.lua`                                                          | The view-model: rows, selection, order, per-conversation state, no window API   |
| `render.lua`, `fade.lua`                                             | Painting the panes, and the colours derived from your theme                     |
| `registry.lua`                                                       | The agents' terminals, keyed by conversation                                    |
| `subagents.lua`                                                      | The Tasks pane: subagents, background shells, monitors, workflow runs           |
| `file_view.lua`, `patch.lua`                                         | A file as the session left it, rebuilt from the transcript's hunks              |
| `tool_view.lua`, `tools.lua`, `ansi.lua`                             | A tool call and its output, per-tool labels, terminal colours as extmarks       |
| `subagent_view.lua`, `shell_view.lua`, `workflow_view.lua`           | Floats for a subagent's transcript, a shell's output, a workflow run            |
| `git.lua`                                                            | Status letters, and the `HEAD` (svn `BASE`) baseline for `.`                    |
| `search.lua`                                                         | The `gf` search over conversations                                              |
| `checkpoints.lua`, `flags.lua`                                       | Checkpoints and flags, stored under `stdpath("cache")`                          |
| `float.lua`, `confirm.lua`, `input.lua`, `help.lua`, `sort_menu.lua` | The small windows                                                               |

## Floats and window routing

Every "where does this file go" question is answered by `diff.resolve_target_window`: the editor window closest to the Claude terminal, else the main editor window. A tab can declare `t:claudecode_layout_owner` to forbid splits; the agents tab does, so a diff or a file from an agent lands in a float.

A window that is not for editing (the live cursor's preview, the plan view's host, every agents pane, every float) carries the window variable `claudecode_live_preview` and is never picked as a target.

`float.lua` draws the cascading floats: newest on top, titled with the path, one stack shared by agent floats and `diff_opts.layout = "float"`. `agents/float.lua` wraps it with the agents geometry and the agent's name.

## OpenCode

A launch runs Claude Code or [OpenCode](https://opencode.ai) (V2). `backend.lua` decides which, for each launch: the profile asked for, then the conversation it resumes (`ses_…` ids are OpenCode's), then the tab's persisted conversation, then `profiles.default`, then the `backend` option. `terminal.lua`'s `get_claude_command_and_env` hands an OpenCode launch to `opencode/launch.lua`; everything above the seam (providers, agents' `registry.launch`) is the same for both.

OpenCode is a terminal client of a background service shared by every OpenCode on the machine, and the three channels map onto it like this:

```text
opencode (TUI) ── WebSocket, no token ──▶ server/ (selection_changed, at_mentioned only)
OpenCode service ── HTTP ──▶ opencode/api.lua (sessions, permission replies, history)
                 ── SSE /api/event ──▶ opencode/events.lua ─▶ bridge.lua ─▶ live_cursor.dispatch
                                                                    └▶ review.lua ─▶ diff.open_review
```

- **Editor context**: OpenCode's TUI has a client for the IDE protocol built in, told the port in `OPENCODE_EDITOR_SSE_PORT`. It sends no token when given the port that way, so the instance's server is armed for one tokenless client per launch (`server/init.lua` `arm_tokenless`; `handshake.validate_upgrade_request` refuses any request with an `Origin` header that way) and serves it no tools. OpenCode never calls the MCP tools.
- **The service** (`opencode/service.lua`): found from `<state>/service.json` (`opencode debug paths state`), HTTP Basic auth. `ensure` starts it (`opencode service start`) unless the user switched it off (`opencode service get disabled`), `find` never does; browsing (the agents view) uses `find`. The view starts it through `ensure` only in a directory the plugin has launched OpenCode in (`opencode/dirs.lua`, a small store shared between Neovims) or when asked (`gO`), and otherwise says on the Sessions pane's top line that it is stopped (`agents/opencode_store.lua` `note`).
- **Sessions** (`opencode/sessions.lua`): a launch names its session with an id minted the way OpenCode does (`opencode/ids.lua`) and creates it before the TUI starts, with the profile's model and agent and the review rules (`opencode/rules.lua`), since the TUI creates an unknown id only when the first prompt runs. One created and never used is deleted when its terminal closes.
- **Events → hooks** (`opencode/bridge.lua`): the service's events for launched sessions and their subagent sessions become Claude-hook-shaped events (`UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PermissionRequest`, `Stop`, …, OpenCode's tool names mapped by `opencode/tools.lua`), so status, the agents model, session persistence and the live cursor read one format. Plan files the plan agent writes go to the plan view.
- **Diffs** (`opencode/review.lua`): an edit's `permission.asked` carries a unified patch per file; it opens as a diff through `diff.open_review`, the callback counterpart of `open_diff_blocking`, and `:w`/`:q` become a `once`/`reject` reply.
- **The agents view** (`agents/opencode_store.lua`): each OpenCode session is written out in memory as the transcript Claude would have written for it and served through `transcript.lua`'s I/O seam at `opencode://<id>.jsonl` (subagents at `opencode://<root>/subagents/agent-<id>.jsonl`, with descriptors), so the fold, search, file and tool views read it unchanged. `transcript.list` lists OpenCode's sessions beside Claude's.

## Everything else

- `terminal_links.lua`: file paths in Claude's terminal open in Neovim, from the OSC 8 links Claude prints (a `TermRequest` autocmd, no hooks).
- `health.lua`: `:checkhealth coding_agents`.
- `utils.lua`, `logger.lua`, `cwd.lua`, `visual_commands.lua`, `types.lua`: helpers and type definitions.
- `plugin/coding_agents.lua`: the version guard and the optional `vim.g.coding_agents_auto_setup` (with fallback to `vim.g.claudecode_auto_setup`); the commands are created by `setup()`.
- `lua/resession/extensions/coding_agents.lua`: the resession.nvim extension for session persistence (`lua/resession/extensions/claudecode.lua` delegates to it).

## Where to look next

- [subsystems.md](subsystems.md): the deep reference, every rule and why it holds.
- [protocol.md](protocol.md): the wire protocol Claude Code speaks to editors.
- [DEVELOPMENT.md](../DEVELOPMENT.md): the toolchain and the tests (`mise run all` before a commit).

## Codex

`backend.lua` also recognizes Codex's UUIDv7 thread IDs. `codex/launch.lua` creates and persists a thread before launching `codex resume <id> --remote unix://<socket>`. `codex/threads.lua` names, forks and removes unused threads. Providers use the same launch contract as OpenCode.

`codex/server.lua` owns one lazy app-server per Neovim. `codex/ws.lua` implements the masked WebSocket client over a Unix socket, and `codex/rpc.lua` handles requests, notifications and server requests. Streamed text deltas are opted out. At `VimLeavePre`, `shutdown()` blocks new starts, stops the server before other cleanup, and waits up to three seconds for its job to exit (including Neovim's forced termination if needed). `stop()` remains restartable. `scripts/codex_shutdown_smoke.lua` verifies actual editor exit with idle, active, and stalled servers by checking the server and terminal PIDs from an outer observer.

`codex/bridge.lua` subscribes to launched threads, translates notifications into the shared hook vocabulary, and follows child threads under their launch's root. `codex/tools.lua` translates tool items for both live events and history. Approval requests report waiting state, naming the call they are about so its result ends the wait; only the TUI answers them. A plan-mode plan (a completed `plan` item) goes to `plan_view`; the task checklist (`turn/plan/updated`) does not.

`agents/codex_store.lua` reads complete records incrementally from `$CODEX_HOME/sessions`, normalizes rollout `item_completed` records, and exposes virtual transcripts and subagent descriptors under `codex://`. Both the live bridge and the store read semantic items (`item/*`, rollout `event_msg item_completed`) rather than raw tool calls: with code-mode models (`gpt-6-*`), raw calls are JavaScript (`exec` calling `tools.<name>(…)`, MCP tools as `tools.mcp__<server>__<tool>`, subagents via `collaboration.spawn_agent`), so only semantic items identify what ran (while directly named `apply_patch`/`exec_command` still execute). The common transcript parser handles counts, Activity, search and Tasks. Titles come from `session_index.jsonl`; listing uses filesystem reads without starting a server. A rollout records an item only once it completes, so calls the bridge hears start (`item/started`) are written into the virtual transcript at once and the completed record adds their results; both name a call within its turn. Deletion uses `thread/delete`, refused for a thread followed here or held open by a Codex outside this Neovim.

`codex/mcp.lua` contributes authenticated HTTP MCP configuration to the owned server. The HTTP endpoint in `mcp_http.lua` is shared (`opencode/mcp.lua` delegates to it): Codex calls use `_meta.threadId`, OpenCode calls use their session metadata, and Antigravity calls use its conversation metadata. Each resolves through the respective bridge, rejects unknown launches and preserves the caller's request context. Codex diff review, editor context and per-profile server authentication remain future work.

## Antigravity

Antigravity's conversation ids are version 4 UUIDs, like Claude's. `backend.of` tells them apart by the ids this Neovim has seen (its launches, their reports, the store's listings), and the launch path asks the disk (`~/.gemini/antigravity-cli/{brain,conversations}`) before it resumes an id it has not seen. `antigravity/launch.lua` builds `agy [--conversation <id>] [--model …] [--effort …] [--mode …] [--agent …] --settings <temp-file>`; the settings file holds for that session only and adds a `title` command to the user's own settings.

The TUI runs that command on every state change; `scripts/antigravity_title.lua` passes each report to `antigravity/bridge.lua` over RPC and prints the window title. The report says which conversation the terminal is in (so `/new`, `/fork` and `/resume` are followed) and what it is doing: working, waiting at a prompt, waiting for an artifact to be reviewed, or idle. On each report the bridge also reads what `transcript_full.jsonl` gained, which gives the turn's calls and results for the live cursor, the plan view and the prompt's call. A turn that goes idle with a call unanswered was cancelled and is noted as an interrupt. `antigravity/tools.lua` puts the CLI's tools and results into Claude's shapes for both the live events and the stored transcripts.

`agents/antigravity_store.lua` reads `conversation_summaries.db` through the `sqlite3` binary (query-only) and folds `brain/<id>/.system_generated/logs/transcript_full.jsonl` (falling back to `transcript.jsonl`) incrementally behind the `antigravity://` seam in `agents/transcript.lua`. Subagents are conversations with a parent in the index and are listed under it. A file's edits are diffed by lines wherever the conversation's own reads and writes say what the file held. Deleting removes the conversation's files and index rows, its subagents included, and is refused while any Antigravity has it open.

The opt-in CLI plugin in `antigravity-plugin/` (`:AgentAntigravityInstall`, `antigravity/plugin.lua`) adds hooks and a stdio MCP server. The hooks report each call as it starts and ends, without holding the CLI up: the hook stores its payload and returns, and a detached process delivers it. A subagent is a conversation of its own whose hooks arrive under the same launch; its calls are reported as a thread of the launch's conversation. The MCP server forwards `open_files` to the shared HTTP endpoint in `mcp_http.lua`, placed by `_meta["antigravity.google/root_conversation_id"]`. In an Antigravity this Neovim did not start, the plugin does nothing.

The CLI takes neither a name nor a fork on its command line, so an agent's launch carries them out in the TUI: the bridge types `/rename <name>` once the first turn has made a conversation, and in fork mode `/fork` once the resumed conversation is idle; the title's report of the copy moves the agent onto it, while the agents view holds the centre on a "Forking…" notice. Diff review and editor context remain future work.
