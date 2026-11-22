# coding-agents.nvim

Coding agents in Neovim: run Claude Code, OpenCode, Codex, and Antigravity from one terminal beside your code to a whole team of agents in one tab.

![The agents view: two agents at work beside the project's earlier conversations, with the selected one's changes, activity and tasks](https://raw.githubusercontent.com/papricasix/coding-agents.nvim/assets/hero.gif)

`<leader>aA` opens the agents view: several agents on one project at once, which of them is working, which one is waiting on you, what each has changed, and the subagents, shells and monitors they run, live as they work. Beside your code, your agent connects to Neovim the way it connects to VS Code: it sees what you have selected, opens files in your editor with notes, and proposes edits as diffs you accept with `:w`.

## What you get

- **The agents view.** Every conversation this project has had, read from each CLI's own store: what each one changed, file by file and edit by edit, shell commands' changes included, the commands it ran, the subagents and background jobs it started, followed live while they run. Start, resume, search, flag and stop them from one tab.
- **Multiple backends side by side.** Claude Code out of the box, plus **beta** support for [OpenCode](https://opencode.ai) (`◇`), Codex (`⬡`), and Google Antigravity CLI (`✦`). Set a default with `backend` or mix them per launch from the profile menu (`ga` / `:AgentProfile`), with `<Tab>` on any profile in `ga` to pick a one-shot model and reasoning effort before launching.
- **A live cursor** that follows your agent through your files as it reads and edits them, and plan mode's plan opened as a document in the editor.
- **The IDE integration.** Claude Code and OpenCode see your file and selection, open files, and show each edit as a diff (`:w` accepts, `:q` rejects, and you can edit the proposal first). Claude Code also reads your Neovim diagnostics.
- **Files opened for you, with notes.** Ask an agent to show you some code and it opens the files here, side by side, in a split or a float, with notes above the lines its answer is about.
- **Inline diffs** right in the file, if you have [unified.nvim](https://github.com/papricasix/unified.nvim), instead of two windows side by side.
- **Per-tab status** for your tabline: which tab's agent is working, which one needs you, and which answer you have not read yet.
- **Clickable paths.** File paths in Claude Code's terminal open in Neovim, not in your file manager.
- **Conversations that come back.** Restore a Neovim session and each tab's agent resumes where it left off.
- **Launch profiles (subscription, API key, or any backend).** Start a Claude Code session on your subscription or an OS-keychain API key (out of your config and out of reach of the commands it runs), or launch OpenCode, Codex, or Antigravity with per-profile model, effort, mode, or sandbox settings.
- **Codex (beta).** Run Codex with `backend = "codex"` or the built-in `Codex` profile: terminals, live status, plans, `open_files`, profile `effort`/`approval`/`sandbox`, and conversations in the agents view marked `⬡`. No Neovim diff review or editor selection yet: see the [Codex guide](docs/guide.md#codex) for setup and known gaps.
- **Antigravity (beta).** Run Google Antigravity CLI (`agy`) with `backend = "antigravity"` or the built-in `Antigravity` profile (shortcut `g`): live status with nothing to set up, live cursor, plan view, and conversations in the agents view marked `✦`, plus an optional Antigravity plugin (`:AgentAntigravityInstall`) for `open_files`. No Neovim diff review or editor selection yet: see the [Antigravity guide](docs/guide.md#antigravity) for setup and known gaps.
- **OpenCode (beta).** Run [OpenCode](https://opencode.ai) instead of Claude Code (`backend = "opencode"`), or next to it under a launch profile: the same terminal, selection, status, edit diffs and agents view, with every backend's conversations in one list. See the [OpenCode guide](docs/guide.md#opencode) for setup and known gaps.

## In the agents view

A tab of its own, for several coding agents at once. Diffs and files an agent opens appear there as floats.

**Follow the work as it happens**: the subagents, shells and monitors an agent starts appear in Tasks while they run. Open one to watch what it is doing.

![The agents view: an agent's release check starts a monitor and three subagents; a running subagent is opened and its calls appear live, then its background build's output streams in](https://raw.githubusercontent.com/papricasix/coding-agents.nvim/assets/tasks.gif)

**Read what a session did**: open an edit, a changed file or a subagent's work, then flag the session to come back to.

![The agents view: opening an Activity edit, a Changes file and a subagent, then flagging a session](https://raw.githubusercontent.com/papricasix/coding-agents.nvim/assets/agents-switch.gif)

**See what its shell commands did**: files a command such as `sed` changed are listed under it, each opening as that change. When an agent filters a long build through `grep`, its row and its float show what the build printed before the filter, as it prints it.

![The agents view: an agent renames a function with sed, and the two files it changed are listed under the command; then its check, piped through grep, is opened while it runs and streams the build's output, ending in cargo's report above grep's result; then the sed change opens as an inline diff](https://raw.githubusercontent.com/papricasix/coding-agents.nvim/assets/shells.gif)

**Run Claude Code, OpenCode, Codex and Antigravity side by side**: `ga` starts an agent under any profile (press `<Tab>` on a profile to pick a one-shot model or effort level). They work at once in the same list, OpenCode's marked `◇`, Codex's `⬡`, and Antigravity's `✦`.

![The agents view: a Claude agent, an OpenCode agent and a Codex agent at work at once, marked ◇ and ⬡ in the list; then each one's finished edit](https://raw.githubusercontent.com/papricasix/coding-agents.nvim/assets/mixed.gif)

## In your editor

With one agent beside your code, as `:Agent` opens it. **The live cursor** follows it through the files it reads, and **its edit** opens as an inline diff in your editor that you accept with `:w`.

![A preview split following Claude through the files it reads, then its edit as an inline diff, accepted with :w](https://raw.githubusercontent.com/papricasix/coding-agents.nvim/assets/editor.gif)

**Ask it to show you something** and the files open here, with notes on the lines its answer is about. `]n` steps through them.

![Claude, asked how a cart's total is computed, opens cart.rs and pricing.rs side by side in a new tab, each with notes above the lines that matter; ]n steps from note to note](https://raw.githubusercontent.com/papricasix/coding-agents.nvim/assets/notes.gif)

## Install

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "papricasix/coding-agents.nvim",
  dependencies = { "folke/snacks.nvim" }, -- optional: a nicer terminal window
  opts = {
    -- backend = "claude", -- "claude" | "opencode" | "codex" | "antigravity"
    agents = {
      enabled = true,
      -- tab_name = "agents", -- name the view's tab in your tabline
    },
    -- live_cursor = { enabled = true, mode = "preview" }, -- follow the agent through files
    -- session_persistence = "global", -- resume each tab's agent with a saved session
    -- plan = { enabled = false }, -- on by default: plan mode's plan in the editor
    -- status = { enabled = false }, -- on by default: busy / waiting / done per tab
  },
  keys = {
    { "<leader>ac", "<cmd>Agent<cr>", desc = "Agent: toggle terminal" },
    { "<leader>as", "<cmd>AgentSend<cr>", mode = "v", desc = "Agent: send selection" },
    { "<leader>aA", "<cmd>Agents<cr>", desc = "Agent: agents view" },
    { "<leader>ap", "<cmd>AgentProfile<cr>", desc = "Agent: choose launch profile" },
  },
}
```

Coming from [coder/claudecode.nvim](https://github.com/coder/claudecode.nvim) or `claude-agents.nvim`? Change the repo line and keep everything else: `:ClaudeCode*` commands remain available as compatibility aliases (`legacy_commands = true` by default), top-level `terminal_cmd`/`models`/`bash_changes` still work alongside the peer `claude = {}` table, `User ClaudeCodeStatusChanged` still fires alongside `User CodingAgentsStatusChanged`, and existing cache files, `g:CLAUDECODE_SESSION`, and `claudecode.nvim` keychain entries are read as fallbacks. The Lua module is now `coding_agents`; `require("claudecode…")` and `require("claude_agents…")` still work with a one-time reminder to rename them.

You need Neovim 0.11 or newer and at least one supported CLI: [Claude Code](https://docs.anthropic.com/en/docs/claude-code) (default backend), or any of the three **beta** backends (each backend's section in the [guide](docs/guide.md) lists its known gaps): [OpenCode](https://opencode.ai) 2.0 or newer (tested with 2.0.30 and 2.3.0) with `backend = "opencode"`, a signed-in Codex CLI (tested with 0.171) with `backend = "codex"`, or a signed-in Antigravity CLI (`agy`, tested with 1.5.13) with `backend = "antigravity"`. [unified.nvim](https://github.com/papricasix/unified.nvim) is optional, and gives you inline diffs. `:checkhealth coding_agents` tells you what is missing.

## Good to know

The plan view and per-tab status are on; the live cursor and session persistence are off until you turn them on. For Claude Code, all four hear from the CLI through hooks the plugin adds at launch (`claude --settings`; your own settings are left alone, and a `--settings` of your own in `claude.cmd` or `terminal_cmd` is merged in), so they only work for a Claude started from Neovim, and a change applies to the next launch. Per-tab status runs a short hook on every tool call; switch it off if you never look at it. OpenCode and Codex report through their own event/RPC streams with no per-tool hooks, and Antigravity reports via a session-scoped `title` command (plus optional hooks via `:AgentAntigravityInstall`).

The [guide](docs/guide.md) has every command, the configuration, diffs, terminal providers and each of those features. The [agents guide](docs/agents.md) walks through the agents view.

## Credits

coding-agents.nvim is a fork of [claudecode.nvim](https://github.com/coder/claudecode.nvim) by Coder and its contributors, who reverse-engineered the IDE protocol and built the WebSocket server, terminal and diff integration everything here stands on. Used under the MIT license; Coder's copyright notice is retained in [LICENSE](LICENSE). Bugs in this fork belong here, not upstream.
