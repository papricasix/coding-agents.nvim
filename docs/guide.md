# coding-agents.nvim guide

Everything the [README](../README.md) leaves out except the agents view, which has [its own guide](agents.md). Every option and its default is in [`lua/coding_agents/config.lua`](../lua/coding_agents/config.lua), and the terminal's in [`lua/coding_agents/terminal.lua`](../lua/coding_agents/terminal.lua); this page names the ones worth knowing.

## Commands

```vim
:Agent [args]                   " toggle the agent terminal; args go to the CLI (--resume, --continue, ...)
:AgentFocus                     " jump to the terminal, or hide it when you are in it
:AgentOpen [args] / :AgentClose
:AgentSelectModel               " pick a model, then open the CLI with it (OpenCode/Codex/Antigravity list their own)
:AgentProfile [name]            " start this tab's agent on a profile (subscription, API key, OpenCode, Codex, Antigravity), or switch it
:AgentAntigravityInstall        " install the optional bundled Antigravity plugin (open_files MCP + lifecycle hooks)
:AgentAntigravityUninstall      " uninstall the bundled Antigravity plugin
:'<,'>AgentSend                 " send the selection to the agent
:AgentAdd {file} [from] [to]    " add a file, or some of its lines; % is the current buffer
:AgentTreeAdd                   " add the file(s) under the cursor in nvim-tree, neo-tree, oil, mini.files or netrw
:AgentDiffAccept / :AgentDiffDeny
:AgentCloseAllDiffs             " close pending diffs; accepted ones are kept
:AgentDiffToggleProvider        " native <-> unified, from the next diff on
:AgentLiveCursor [preview|open|off]
:AgentPlanView [on|off]
:AgentSessionRestore[!]         " with !, reopen every restored tab's agent now
:AgentStatus                    " this tab's server and port; with those features on, conversation id and status
:AgentStart / :AgentStop        " the integration for the current tab
:AgentToggleFileTracking        " stop or resume sending your file and selection
:checkhealth coding_agents      " prerequisites, and every running instance's port and clients
```

The agents commands (`:Agents`, `:AgentNew`, `:AgentFollowUp`, `:AgentsCheckpoint`, `:AgentsFlag`, `:AgentOpencodeStart`) are in the [agents guide](agents.md). The plugin binds `<leader>aF` to `:AgentToggleFileTracking` itself, and `<leader>aA` / `<leader>aR` when the agents view or session persistence are on.

Legacy `:ClaudeCode*` aliases (`:ClaudeCode`, `:ClaudeCodeSend`, `:ClaudeCodeAgents`, `:ClaudeCodeProfile`, and so on) stay enabled by default (`legacy_commands = true`). Set `legacy_commands = false` to register only `:Agent*` / `:Agents*`. A legacy name another plugin already uses is left to it.

## Setup

```lua
opts = {
  backend = "claude",        -- default backend: "claude" | "opencode" | "codex" | "antigravity"
  claude = {
    cmd = nil,               -- the claude binary when not on PATH ("~/.claude/local/claude"); top-level terminal_cmd still works
    -- models = { ... },     -- override the Claude model list (top-level models still works)
    -- bash_changes = true,  -- override top-level bash_changes
  },
  git_repo_cwd = false,      -- start the agent in the git root of the current file
  focus_after_send = false,  -- jump to the terminal after :AgentSend
  log_level = "info",        -- "debug" when something misbehaves
}
```

For a fixed directory, `terminal.cwd = "~/src/app"`; to compute one, `terminal.cwd_provider = function(ctx) ... end`, handed `{ file, file_dir, cwd }`.

## Subscription or API key

Each Claude Code launch can run on your Claude subscription or on an API key, chosen per launch by a launch profile. Plain launches (`:Agent`, `a` in the agents view) are left as they are: Claude Code decides, which means your subscription unless an API key is in your environment.

`:AgentProfile` opens a menu of profiles for this tab's agent (`:AgentProfile API key` picks one directly). It starts the agent under that profile, or switches a running one by restarting it with its conversation carried on, asking first when it is busy. In the agents view, `ga` starts a new agent under a profile (press `<Tab>` on a profile in `ga` to pick a one-shot model and, for Antigravity and Codex, reasoning effort before launching) and `gi` resumes or switches a session. A conversation goes back to the profile it last ran under whenever it is resumed. The plugin binds no key for it; `{ "<leader>ap", "<cmd>AgentProfile<cr>" }` is one.

Two Claude profiles exist out of the box, `subscription` (displayed as `Claude Code (subscription)`) and `API key` (`Claude Code (API key)`). The key lives in your OS keychain, not in your config or Neovim's environment, and the plugin never reads it: Claude Code fetches it itself through a helper the plugin hands it, so the commands Claude runs cannot read it either. Store it once, in a terminal; each tool asks for it with hidden input (keys previously stored under `claudecode.nvim` are still read as a fallback):

- macOS: `security add-generic-password -U -s coding-agents.nvim -a default -w`
- Linux: `secret-tool store --label='coding-agents.nvim API key (default)' service coding-agents.nvim account default`
- Windows: `cmdkey /generic:coding-agents.nvim/default /user:coding-agents.nvim /pass` (not yet tested on Windows)

`:checkhealth coding_agents` says whether it is there. Create the key in a Console workspace with a monthly spend limit, so a leaked key costs at most that. A key that belongs to the whole organisation rather than one workspace needs `workspace = "wrkspc_…"` on its profile.

```lua
profiles = {
  default = nil, -- what plain launches use: nil leaves them alone, or a profile name
  list = {
    { name = "subscription", key = "s", auth = "subscription" },
    { name = "API key", key = "a", auth = "api", keychain = "default" },
    { name = "API · Opus", key = "o", auth = "api", model = "opus",
      api_key_cmd = "op read op://Private/Anthropic/credential" },
  },
}
```

`keychain` names the entry (the `default` in the commands above). `api_key_cmd` is any command that prints the key. A profile can also carry `args` and `env`. Sessions run on an API key are marked `$` in the agents view, and `require("coding_agents.profiles").of_tab()` names the current tab's profile for a tabline. While a Claude runs on an API key, Claude Code switches off your claude.ai connectors.

## Codex

**Beta** — tested with `codex-cli 0.171` (initial integration with `0.169.0`). Codex can run beside Claude Code, OpenCode and Antigravity. With Codex on PATH, pick the built-in `Codex` profile (`:AgentProfile Codex`, or `ga` in the agents view). To make it the default:

```lua
require("coding_agents").setup({
  backend = "codex",
  codex = {
    cmd = "codex",
    server_timeout_ms = 15000,
    request_timeout_ms = 15000,
  },
  profiles = {
    list = {
      { name = "Codex", key = "c", backend = "codex" },
      { name = "Codex custom", backend = "codex", model = "your-model-id" },
      { name = "Codex careful", backend = "codex", effort = "high", approval = "on-request", sandbox = "read-only" },
    },
  },
})
```

Sign in through the Codex CLI and trust the project in `codex` once beforehand: because the plugin resumes a pre-created thread over `--remote`, Codex does not show its trust prompt. The integration needs `app-server --listen unix://…` and the TUI's `--remote` support. The plugin starts one app-server per Neovim and attaches its Codex terminals to it. The server uses `CODEX_HOME` (default `~/.codex`) and the account and configuration there. On exit, Neovim stops its server and waits up to three seconds for termination. Conversations remain available to `codex resume` elsewhere.

Profiles support `model`, `effort`, `approval`, `sandbox`, `args`, `env`, and `mark`, in Codex's own words: `effort` is a reasoning effort your model offers (`low`, `high`, …), `approval` is `untrusted`, `on-request` or `never`, `sandbox` is `read-only`, `workspace-write` or `danger-full-access`. Each one left out comes from your Codex config. They apply to the threads the plugin starts and resumes. A thread you make inside the TUI (`/new`, `/clear`) takes only the profile's effort; its model, approval and sandbox come from your Codex config, because Codex does not let a launch set them for such threads. Profile environment variables apply to the TUI; authentication and server configuration are shared by all Codex launches in this Neovim. Set server environment before starting Neovim. Per-profile API keys and separate Codex homes are not supported.

Per-tab status, interruptions, the live cursor, plans, session persistence, and agents-view activity use app-server notifications. `status.codex_icons` overrides Codex's status icons. `:AgentSelectModel` lists models from Codex and applies the chosen model to the current thread or a new launch. Threads launched by the plugin and their subagents are followed, and so is a terminal that moves to another thread with `/new`, `/clear`, `/fork` or `/resume`.

Codex conversations appear in the agents view with `⬡`, including conversations started outside Neovim. History is read from legacy and paginated rollout files without starting a server; compressed rollouts (`.jsonl.zst`) are read when `zstd` is on PATH (`:checkhealth` reports if any are skipped without it). Names set with Codex's `/rename` appear in Sessions on refresh, even without another message. Changes, Activity, search, file and tool views, checkpoints, flags, resume, fork, delete, and subagents in Tasks use the same view as Claude. A call shows as running while a Codex in this Neovim runs it (Codex records a call in its history only once it is done), and `dd` refuses a thread that is running here or that a Codex outside Neovim has open (found with `lsof`). `open_files` can open files and leave notes signed `⬡ Codex`. Line counts come from Codex file-change records; arbitrary shell writes have no patch metadata to count. Subagent availability follows your Codex model and feature settings.

Several terminals in the same Neovim can attach to one owned thread. Each receives its live events, and closing one leaves the others tracked. Since `open_files` requests identify the thread, they target its most recently attached terminal that is still open. Model changes apply to the shared thread.

Tasks lists spawned subagents using their task paths or names. Internal Codex approval-review threads are excluded. The right-hand columns show tokens and elapsed time (`·` means unknown); completed times stay fixed, and a resumed subagent starts timing its next turn.

A conversation already open in another Codex process may be read-only when resumed here: Codex allows only one writer. Close the original session before resuming it in Neovim, or use `agents = { resume_mode = "fork" }` to continue a separate copy. Restarting Neovim does not stop the original Codex process.

**Known gaps:** approvals are answered in the Codex TUI, and edits follow Codex's sandbox and approval configuration or the profile's `sandbox` and `approval`. Neovim diff review, live editor selection, `:AgentSend` / `Add` / `TreeAdd`, per-profile API keys / separate `CODEX_HOME`, clickable file paths in the terminal (Codex emits OSC 8 links only for URLs and a few artifacts), shell-command file-change tracking (`bashEditDiff`), and live output before a pipe are not implemented. A thread created inside a running TUI (`/new`, `/clear`) takes only the profile's `effort` (model, approval and sandbox come from your Codex config), and calls show as running only for threads followed in this Neovim. Codex has not been tested under this plugin on native Windows. `:checkhealth coding_agents` reports the executable, owned server, `zstd`, and history location.

## Antigravity

**Beta** — tested with Google Antigravity CLI (`agy`) `1.5.13`. Antigravity can run beside Claude Code, OpenCode, and Codex. With `agy` on PATH, pick the built-in `Antigravity` profile (`:AgentProfile Antigravity` or key `g`, and `ga` in the agents view). To make it the default:

```lua
require("coding_agents").setup({
  backend = "antigravity",
  antigravity = {
    cmd = "agy",
    model_timeout_ms = 15000,
  },
  profiles = {
    list = {
      { name = "Antigravity", key = "g", backend = "antigravity" },
      { name = "Antigravity · Plan", key = "P", backend = "antigravity", mode = "plan", effort = "high" },
    },
  },
})
```

Profiles support `model`, `effort` (`low`, `medium`, `high`, `xhigh`, `max`), `mode` (`accept-edits`, `auto`, `plan`), `agent`, `args`, `env`, and `mark`.

The plugin writes nothing to `~/.gemini/`. Each launch gets a settings file of its own (`--settings`, for that session only) that adds a `title` command to your settings, and through it Antigravity tells Neovim which conversation the terminal is in and what it is doing. So the tab's status follows it: busy during a turn, **waiting while a permission prompt or a question is up** or an artifact asks for your review, idle when a turn ends or you cancel it. `/new`, `/fork` and `/resume` inside the TUI are followed. The command still sets your terminal's title: to the conversation's title, or to whatever the `title.command` in your own settings prints. The live cursor and the plan view follow the conversation's transcript. `status.antigravity_icons` sets its status icons apart. `:AgentSelectModel` lists `agy models` and restarts the tab's Antigravity on the one you pick, in the same conversation.

For `open_files` (with notes signed `✦ Antigravity`), run `:AgentAntigravityInstall` once. It installs the small Antigravity plugin that ships in `antigravity-plugin/` (`agy plugin install`); `:AgentAntigravityUninstall` removes it. The plugin also reports each tool call the moment it starts, where the transcript shows a call that needs no permission only once it has run, and it reports a subagent's calls as they happen. In an Antigravity you start outside Neovim it does nothing. Antigravity keeps a copy of the plugin, so after updating this plugin `:checkhealth coding_agents` tells you when to run the install command again.

Antigravity conversations appear in the agents view with `✦`, read from Antigravity's own store under `~/.gemini/antigravity-cli/` (this needs the `sqlite3` command; `:checkhealth` says when it is missing), including the ones you had outside Neovim. Changes, Activity, Tasks (subagents and background commands), search, checkpoints, flags and resume work as for Claude. A call you refused is drawn as declined, and one you cancelled as stopped. `dd` deletes a conversation with its subagents; Antigravity has no command for that, so the plugin removes its files and index entries itself, and refuses while an Antigravity has the conversation open, in this Neovim or outside it (other processes are found with `lsof`). Antigravity takes neither a name nor a fork on its command line, so the plugin types them into the TUI: a new agent's name as `/rename <name>` once its first turn is done, and with `agents = { resume_mode = "fork" }` a resumed conversation's `/fork` as soon as it is up (the centre says "Forking…" until the agent is on the copy, and says so if no copy came). Anything you type at that moment mixes with it. A `/fork` of your own is followed as well.

**Known gaps:** approvals and edit review stay in the Antigravity TUI. Neovim diff review, live editor selection, `:AgentSend` / `Add` / `TreeAdd`, clickable file paths in the terminal (no OSC 8 links), and shell-command file-change tracking (`bashEditDiff`) are not implemented. Live command output streams for piped, file-redirected, and plain foreground `run_command` calls on Unix when `agy` runs without `--sandbox` (or when a command runs with `BypassSandbox`); inside `--sandbox`, macOS Seatbelt blocks the live-output Unix socket, and command floats show a hint explaining how to enable streaming. `open_files` and instant call-start reporting require installing the optional bundled plugin (`:AgentAntigravityInstall`). New agent names (`/rename`) and fork mode (`/fork`) are typed into the TUI and mix with keys typed at that moment. The Antigravity plugin's scripts and chaining your own `title.command` need a POSIX shell, so on native Windows they work only where one is available (Git Bash, WSL); Antigravity itself has not been tested under this plugin on native Windows. `:checkhealth coding_agents` reports the executable, `sqlite3`, where the history is, and the Antigravity plugin's state.

## OpenCode

**Beta** — tested with [OpenCode](https://opencode.ai) `2.0.30` (background subagent handling verified with `2.3.0`). The plugin can run OpenCode instead of Claude Code, or next to it. `backend = "opencode"` makes every plain launch OpenCode; a profile with `backend = "opencode"` runs OpenCode for the launches you pick it for, whatever the default. When OpenCode is installed, a built-in `OpenCode` profile (key `o`) is in the profile menu, so `:AgentProfile OpenCode`, or `ga` in the agents view, starts one without any setup.

```lua
opts = {
  backend = "opencode",   -- plain launches run OpenCode; "claude" (the default) runs Claude Code
  opencode = {
    cmd = "opencode",     -- the executable, when it is not on your PATH
    start_service = "view", -- "launch": the agents view never starts OpenCode's service
    review_edits = true,  -- review OpenCode's edits as diffs in Neovim
  },
  profiles = {
    list = {
      { name = "subscription", key = "s", auth = "subscription" },
      { name = "OpenCode", key = "o", backend = "opencode" },
      { name = "OpenCode · plan", key = "p", backend = "opencode",
        model = "anthropic/claude-sonnet-4-5", agent = "plan" },
    },
  },
}
```

An OpenCode profile takes a `model` as OpenCode names it (`provider/model`, as `opencode models` lists them), an OpenCode `agent`, and `args` and `env`; `auth` and the key fields are Claude's. A conversation always continues in the CLI that holds it: resuming an OpenCode session runs OpenCode, a Claude one runs Claude, and picking a profile on the other backend for a running conversation starts a new one there instead.

What works the same: the terminal, your selection and `:AgentSend` / `:AgentAdd` / `:AgentTreeAdd` (OpenCode shows the selection under its prompt and sends it with your next message), per-tab status, the live cursor, session persistence, the agents view, and edits as diffs you accept with `:w` and reject with `:q`. `:AgentSelectModel` lists the models OpenCode offers and switches a running OpenCode to the one you pick.

What is different:

- **Edits are reviewed through OpenCode's permissions.** For each session it launches the plugin asks OpenCode to ask before an edit; the request opens as a diff in Neovim, and OpenCode's own prompt shows it too, so either answers it. An agent that may not edit somewhere (the plan agent outside its plan folder, a read-only subagent, a `deny` in your OpenCode config) still may not: only edits that would have gone through unasked are asked about. If you change the proposal before `:w`, your version is written and OpenCode is told so. `opencode.review_edits = false` leaves OpenCode to its own rules.
- **The plan view shows the plan files** OpenCode's plan agent writes (`~/.opencode/plan/`), until its next tool call. There is nothing to accept: OpenCode's plan agent asks nothing.
- **Status comes from OpenCode's event stream**, not from hooks, so nothing extra runs per tool call. A busy OpenCode tab or agent shows OpenCode's own spinner, the braille snake `⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏`; `status.opencode_icons` sets OpenCode's icons as `status.icons` sets Claude's.
- **Only conversations the plugin launched are followed.** A session you start inside OpenCode with `/new` is not tied to the tab.
- **No clickable paths** in its terminal: OpenCode prints none. `<S-CR>` inserts a newline as it does for Claude.
- **In the agents view, OpenCode's command palette is `ctrl+x p`**, not `ctrl+p`: there `<C-n>`/`<C-p>` switch sessions even inside an agent's terminal, so OpenCode would never see `ctrl+p`. Only the OpenCode agents the view launches are changed, and only while `<C-p>` is a session key; its lists keep the arrow keys. `opencode.agent_keybinds` sets other OpenCode keys for those agents (`{ ["command.palette.show"] = "ctrl+y" }`, any id from OpenCode's keybind list), or `false` leaves them all as they are.
- **In the agents view, OpenCode shows no session tabs**: the Sessions pane already lists the conversations, and OpenCode keeps one set of tabs per directory, so every agent of a project would show all the others as its tabs. Only the agents the view launches are changed; `opencode.agent_tabs = true` leaves them to your `cli.json`.
- **Of the plugin's own tools, only [opening files](#opening-files) is offered to OpenCode**; diagnostics are not, OpenCode has its own.
- **Known gaps:** shell-command file-change tracking (`bashEditDiff`) and live output before a pipe are not implemented; reverting a turn may leave that turn's subagent listed in Tasks; OpenCode has not been tested under this plugin on native Windows.

OpenCode runs a background service that every OpenCode client shares; the plugin talks to it too, and the agents view lists OpenCode's conversations only while it runs. An OpenCode launch starts it (`opencode service start`), and so does the agents view when it opens in a directory the plugin has launched OpenCode in, so they are listed after a login too. With `opencode.start_service = "launch"` only a launch does, and the view says `◇ OpenCode stopped · gO starts it` instead; `gO`, or `:AgentOpencodeStart`, starts it anywhere. A service you switched off (`opencode service set disabled true`) is never started: OpenCode's terminals then run on private servers the plugin cannot reach, and the view and `:checkhealth coding_agents` say how to switch it back on.

OpenCode's terminal connects back to Neovim without the token Claude Code sends (it only sends one when it finds the editor by scanning lock files). The plugin lets exactly one such connection in for each OpenCode it launches, on the loopback interface, never from a web page (browsers announce themselves with an `Origin` header), and offers it nothing but your selection and @ mentions.

## Diffs

Claude's proposed edit opens as a diff. Write it (`:w`) to accept, close it (`:q`) to reject, and change it before writing if you want something slightly different. The proposal says so at its top (in a float, in its border), and answering it takes you back to the terminal you were typing in. An agent's diff that opens in another tab is announced with the tab it is in.

`diff_opts.provider` picks how it looks. `"unified"` shows the proposal in one buffer with the changes marked inline, and needs [unified.nvim](https://github.com/papricasix/unified.nvim). `"native"` is a side-by-side vimdiff. `"auto"`, the default, uses unified.nvim when it is installed. `diff_opts.layout` is `"vertical"`, `"horizontal"` or `"float"`; a float needs unified.nvim too, and is sized by the top-level `float` block.

A diff resolved somewhere else, for example from Claude's remote control on your phone, closes when the session that opened it disconnects. While it is still connected, `:AgentCloseAllDiffs` clears the leftovers.

An auto-save plugin will accept every diff the moment it opens. Exclude diff buffers in its condition: they are the ones with `buftype` `acwrite`.

```lua
condition = function(buf)
  return vim.bo[buf].buftype ~= "acwrite"
end
```

Edits Claude makes with shell commands (`sed -i`, a script) never pass through a diff. With `bash_changes` (on by default) every launch asks Claude Code (2.1.300 or newer) to record what each Bash command changed: it shows that diff under the command, and the agents view counts those files in [Changes](agents.md#changes-and-activity). A `bashEditDiffEnabled` of your own in Claude Code's settings is left as it is.

## Terminal

`terminal.provider` decides where Claude runs:

- `"auto"` (default): [snacks.nvim](https://github.com/folke/snacks.nvim) when installed, otherwise `"native"`.
- `"native"`: a plain `:terminal` split, `terminal.split_side` and `terminal.split_width_percentage` wide.
- `"external"`: another terminal application, with `terminal.provider_opts.external_terminal_cmd = "alacritty -e %s"` (or `"... --working-directory %s -e %s"` for cwd and command, or a function that is handed the claude command and returns the whole command line, as a string or a list).
- `"none"`: nothing is opened. Start `claude` yourself and connect it with `/ide`.
- A table of your own functions; [`lua/coding_agents/terminal/native.lua`](../lua/coding_agents/terminal/native.lua) shows what it must provide.

With snacks, `terminal.snacks_win_opts` is handed to `Snacks.terminal.open()`, so a floating Claude is:

```lua
terminal = {
  snacks_win_opts = { position = "float", width = 0.9, height = 0.9 },
}
```

## Live cursor

Follows Claude through your files: each file it reads or edits is shown with the lines it touched highlighted, and with unified.nvim an edit shows as a real inline diff. `mode = "preview"` shows them in one split of their own and leaves your windows alone; `"open"` loads them into your editor window instead. It stays out of the way of a file you are reviewing a diff for, and a Claude in another tab never previews in yours.

```lua
live_cursor = { enabled = true, mode = "preview" }
```

## Plan view

On by default. When Claude finishes a plan in plan mode, the plan opens as a markdown document in the editor window closest to the terminal. Accepting or rejecting it in the terminal puts that window back the way it was. `plan = { enabled = false }` turns it off.

## Terminal links

On by default. Clicking a file path in Claude's terminal opens it in the editor window next to the terminal, at the line it names; `gf` on a path does the same. Clicks anywhere else go to Claude as before. `terminal_links = { enabled = false }` turns it off, and `click = false` keeps only `gf`.

## Opening files

On by default. Ask Claude to open a file — "open the parser", "show me a.lua and b.lua side by side", "open it in a float" — and it opens here: in a new tab after the one Claude runs in, unless you name another place. Several files open together in one tab, side by side, stacked or in a grid (four files: 2×2); `split` and `vsplit` put each beside the editor window next to the terminal, and no other window changes size. A file already on screen is jumped to instead of opened again, unless you asked for a float or a split. A line or range Claude names puts the cursor there, and the range stays highlighted until you move.

```lua
open_files = {
  enabled = true,
  layout = "tab",       -- "tab" | "float" | "split" | "vsplit": where files go unless you say
  focus = true,         -- false: open without moving your cursor (or say "in the background")
  server_name = "nvim", -- Claude calls the tool mcp__nvim__open_files
  notes = {
    enabled = true,
    range_mark = "bar",  -- the lines a note is about: "bar" (sign column) | "background" | "number" | false
    max_lines = 8,       -- longer notes end in "… N more lines" until expanded
    max_width = 100,     -- widest a note is wrapped to
    keymaps = { next = "]n", prev = "[n" }, -- in buffers that have notes; false: none
  },
}
```

Claude asks before each call, like any MCP tool; "don't ask again" allows it for the project. A float takes the cursor whatever `focus` says, and `q` closes it. In the agents view a tab opens next to the view, and a split becomes a tab. OpenCode is offered the same tool (`nvim-<id>_open_files`) and, like its other MCP tools, calls it without asking.

### Notes

When Claude has something to say about a spot in a file it opens — why it matters to your question, what the code does there — it can leave a note above that line ("show me where the parser handles quotes and explain"). A note is a callout in the file: `✻ Claude` and a title, then a few lines of text, indented to the code, with `code` and **bold** rendered. The lines it is about carry a bar in the sign column (`range_mark`). Notes from an agent name it (`✻ plan-2`), OpenCode's say `◇ OpenCode` and Codex's `⬡ Codex`.

Notes stay while you read, scroll and edit, and follow their code when Claude rewrites the file. They go when you clear them, or when the same conversation sends new notes for that file; other conversations' notes stay.

`]n` / `[n` jump between the notes in a buffer. `:AgentNotes` lists every note in the quickfix list; `:AgentNotes clear` removes the buffer's notes (`clear!` everywhere), `toggle` hides and shows them all, and `expand` / `collapse` show a long note whole or cut it again (`!` for every note). Notes are not kept across restarts.

## Per-tab status

On by default. For one agent per tab: each tab is `busy`, `waiting` (for you: a permission prompt, a question, a plan), `done` (finished, not looked at yet), `idle` or `none`, ready for your tabline.

```lua
local status = require("coding_agents.status")
status.get_state(tab) -- "busy" | "waiting" | "done" | "idle" | "none"
status.icon(tab), status.hl_group(tab) -- the glyph and highlight for that state
```

Every change fires `User CodingAgentsStatusChanged` (and still fires `User ClaudeCodeStatusChanged` for compatibility). `icons = { busy = status.SPINNER }` animates a working tab with the CLI's own spinner. For Claude Code, it runs two short hook calls per tool call (before and after); `status = { enabled = false }` saves them. A tab running OpenCode is drawn with `opencode_icons` where it sets a state, and busy with OpenCode's own spinner (`status.OPENCODE_SPINNER`) unless it sets that too.

## Session persistence

Restoring a Neovim session resumes each tab's conversation, the next time you open that tab's agent. `:AgentSessionRestore!` (`<leader>aR`) reopens all of them at once. Conversations you ended yourself stay ended, and a tab whose agent you never spoke to opens a fresh one.

- `session_persistence = "global"` works with `:mksession`, persistence.nvim and mini.sessions, once `vim.opt.sessionoptions:append("globals")` is set (persisted in `g:CODING_AGENTS_SESSION`, with fallback read from `g:CLAUDECODE_SESSION`).
- `session_persistence = "external"` leaves storage to your session manager. For resession.nvim: `require("resession").setup({ extensions = { coding_agents = {} } })` (`claudecode = {}` still works as a shim). For auto-session, return `require("coding_agents.session_state").encode()` from `save_extra_data` and hand it back to `.restore(data)` in `restore_extra_data`.

With the agents view, also call `require("coding_agents.session_state").prepare_save()` from your session manager's pre-save hook (auto-session's `pre_save_cmds`, resession's `pre_save` hook, persistence.nvim's `User PersistenceSavePre`). Otherwise a view still open when you quit is saved with the session, agents' terminals included, and reopening the session starts them again.

## Troubleshooting

- **Claude does not connect:** `:checkhealth coding_agents`, then `:AgentStatus`. The lock file it connects through is in `~/.claude/ide/` (or `$CLAUDE_CONFIG_DIR/ide/`).
- **`claude` not found:** set `claude.cmd` (or top-level `terminal_cmd`) to the path `which claude` prints.
- **OpenCode shows no status or diffs:** `:checkhealth coding_agents` reports its service; `opencode service restart` restarts it. Only an OpenCode the plugin launched is followed.
- **OpenCode's conversations are missing from the agents view:** its service is not running; `gO` in the Sessions pane (or `:AgentOpencodeStart`) starts it. The view starts it by itself only in a directory the plugin has launched OpenCode in.
- **Terminal misbehaves with snacks:** try `terminal.provider = "native"`.
- **Anything else:** `log_level = "debug"` and read `:messages`.

## Development

[DEVELOPMENT.md](../DEVELOPMENT.md) covers the toolchain and the tests (`mise run all` before a commit). The [protocol](protocol.md) page documents the WebSocket protocol Claude Code speaks to editors, and [architecture](architecture.md) how the plugin is put together.
