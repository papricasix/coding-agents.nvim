-- Neovim config the README's demo media is recorded with (`demo/render.sh`).
-- Not meant as a user config: no plugin manager, everything from fixed paths.
--
-- Environment, all set by render.sh:
--   DEMO_UNIFIED, DEMO_SNACKS, DEMO_COLORSCHEME_DIR  plugin checkouts to load
--   DEMO_COLORSCHEME                                 colorscheme name
--   DEMO_PERMISSION                                  claude --permission-mode for this shot
--   DEMO_TOOLS, DEMO_ALLOWED                         claude --tools / --allowedTools for this shot
--   DEMO_OPENCODE                                    "1": `ga` offers OpenCode (a free model) beside Claude
--   DEMO_CODEX                                       "1": `ga` offers Codex (a small model) too

local repo = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(repo)

for _, var in ipairs({ "DEMO_UNIFIED", "DEMO_SNACKS", "DEMO_COLORSCHEME_DIR" }) do
  local dir = vim.env[var]
  if dir and dir ~= "" then
    vim.opt.rtp:prepend(dir)
  end
end

vim.g.mapleader = " "
vim.o.termguicolors = true
vim.o.number = true
vim.o.signcolumn = "yes"
vim.o.laststatus = 3
vim.o.showmode = false
vim.o.cmdheight = 1
vim.o.swapfile = false
vim.o.shadafile = "NONE"
vim.o.mouse = ""
vim.o.splitright = true
vim.o.fillchars = "eob: "
vim.o.wrap = false
vim.o.showtabline = 0

-- Claude writes files behind Neovim's back; show its edits in the open window.
vim.o.autoread = true
vim.fn.timer_start(500, function()
  pcall(vim.cmd.checktime)
end, { ["repeat"] = -1 })

-- A terminal buffer is named after the binary it runs (`term://…//<pid>:<path to
-- claude>`), a path from the recording machine. The status line never shows it.
function _G.DemoStatusline()
  if vim.bo.buftype == "terminal" then
    local names = { opencode = " OpenCode", codex = " Codex" }
    return names[vim.b.claudecode_backend] or " Claude Code"
  end
  -- The agents view's panes and floats are named `claudecode://…` after what
  -- they show, the project's absolute path included.
  if vim.api.nvim_buf_get_name(0):match("^claudecode://") or vim.w.claudecode_agents then
    return " Claude agents"
  end
  local name = vim.fn.expand("%:.")
  return " " .. (name ~= "" and name or "[No Name]") .. "%m%=%l:%c "
end
vim.o.statusline = "%!v:lua.DemoStatusline()"

pcall(vim.cmd.colorscheme, vim.env.DEMO_COLORSCHEME or "habamax")

-- The CLIs print the recording account's own usage once a limit is near:
-- Claude Code in its footer ("You've used 91% of your weekly limit · resets …",
-- the reset in the recorder's time zone), Codex as a warning in its transcript
-- ("Heads up, you have less than 50% of your 5h limit left", wrapped over
-- several lines) and beside its prompt ("⚠ 5h limit: 45% left"). It is about the
-- account, not the plugin, and neither CLI has a switch for it, so a terminal
-- line is drawn blank from where such a notice starts. Done while the line is
-- drawn, so no frame of the GIF ever shows it.
local usage_ns = vim.api.nvim_create_namespace("demo_usage_notice")
local USAGE_NOTICES = {
  "You've used %d+%% of your ",
  "Over %d+%% of your .* used",
  "Approaching .*limit",
  "Heads up, you have less than",
  "%d+%% of your %S+ limit left",
  "Run /status for a breakdown",
  "5h %d+%% left",
  "weekly %d+%% left",
  "%S+ limit: %d+%% left",
}
local WARNING_SIGN = "⚠ "
vim.api.nvim_set_decoration_provider(usage_ns, {
  on_win = function(_, _, buf)
    return vim.bo[buf].buftype == "terminal"
  end,
  on_line = function(_, _, buf, row)
    local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
    local from
    for _, pattern in ipairs(USAGE_NOTICES) do
      local at = line:find(pattern)
      if at and (not from or at < from) then
        from = at
      end
    end
    if not from then
      return
    end
    if line:sub(from - #WARNING_SIGN, from - 1) == WARNING_SIGN then
      from = from - #WARNING_SIGN
    end
    vim.api.nvim_buf_set_extmark(buf, usage_ns, row, from - 1, {
      virt_text = { { string.rep(" ", vim.fn.strdisplaywidth(line:sub(from))), "DemoBlank" } },
      virt_text_pos = "overlay",
      hl_mode = "combine",
      ephemeral = true,
    })
  end,
})
vim.api.nvim_set_hl(0, "DemoBlank", {})

pcall(function()
  require("snacks").setup({})
end)
pcall(function()
  require("unified").setup({})
end)

-- The CLI loads only this project's settings and no MCP servers, so nothing of
-- the recording machine's own Claude setup (hooks, status line, plugins) shows.
-- No Bash unless a shot names its tools: a command that asks for approval would
-- stall a recording, and the model's own look around (grep, git) differs from
-- run to run. A shot that needs shells sets DEMO_TOOLS (the tools offered) and
-- DEMO_ALLOWED (the ones that run without asking); a shot without shells may
-- still allow a tool, such as the plugin's own open_files.
local claude = "claude --model haiku --setting-sources project,local --strict-mcp-config"
local allowed = vim.env.DEMO_ALLOWED ~= "" and vim.env.DEMO_ALLOWED or nil
if vim.env.DEMO_TOOLS and vim.env.DEMO_TOOLS ~= "" then
  claude = claude
    .. " --tools '"
    .. vim.env.DEMO_TOOLS
    .. "' --allowedTools '"
    .. (allowed or vim.env.DEMO_TOOLS)
    .. "'"
else
  claude = claude .. " --disallowedTools Bash"
  if allowed then
    claude = claude .. " --allowedTools '" .. allowed .. "'"
  end
end
if vim.env.DEMO_PERMISSION and vim.env.DEMO_PERMISSION ~= "" then
  claude = claude .. " --permission-mode " .. vim.env.DEMO_PERMISSION
end

local opts = {
  log_level = "warn",
  terminal_cmd = claude,
  -- snacks titles the terminal window with the buffer name until Claude sets a
  -- title of its own; no title bar at all, for the same reason as the status line.
  terminal = { split_width_percentage = 0.45, snacks_win_opts = { wo = { winbar = "" } } },
  diff_opts = { provider = "unified" },
  live_cursor = { enabled = true, mode = "preview" },
  -- Drives the agents view's bullets from hooks, so busy and done are exact. A
  -- working session spins the CLI's own spinner, as Claude Code's prompt does.
  status = {
    enabled = true,
    icons = { busy = require("claude_agents.status").SPINNER, waiting = "‼" },
    spinner_ms = 250,
  },
  -- Wide enough sidebars at 1400px that the seeded session titles fit whole.
  agents = { enabled = true, layout = { left_width = 0.255, right_width = 0.315 } },
}

-- A shot with OpenCode beside Claude: `ga` offers it, on a free model of
-- OpenCode's own (no provider account needed), and its edits go through as
-- Claude's do under acceptEdits. Its TUI draws in the
-- colorscheme's palette rather than its own near-black, and without its
-- animated progress bar, which changes every frame of the GIF (OpenCode 2's
-- inline cli.json). Named, the agent is not switched to on the first prompt,
-- which the TUI otherwise says in the transcript.
local profiles = { { name = "subscription", key = "s", auth = "subscription" } }
if vim.env.DEMO_OPENCODE == "1" then
  opts.opencode = { review_edits = false }
  profiles[#profiles + 1] = {
    name = "OpenCode",
    key = "o",
    backend = "opencode",
    model = "opencode/deepseek-v4.1-flash-free",
    agent = "build",
    env = {
      OPENCODE_CLI_CONFIG_CONTENT = vim.json.encode({
        theme = { name = "tokyonight", mode = "dark" },
        animations = false,
      }),
    },
  }
end
-- And Codex beside them: its fast small model at low effort, whatever the
-- recording machine's own Codex config names, and its edits applied without
-- asking, as the others' are. A TUI resuming a thread on the app-server may not
-- override permissions, so they are the app-server's defaults for every thread
-- it starts (the plugin owns that server; this one lives as long as the shot).
-- Its footer keeps the model and context, not the account's limits.
if vim.env.DEMO_CODEX == "1" then
  profiles[#profiles + 1] = {
    name = "Codex",
    key = "c",
    backend = "codex",
    model = "gpt-6-luna",
    args = [[-c 'tui.status_line=["model-with-reasoning","context-remaining"]']],
  }
  require("claude_agents.codex.server").contribute(function()
    return {
      args = {
        "-c",
        'approval_policy="never"',
        "-c",
        'sandbox_mode="workspace-write"',
        "-c",
        'model_reasoning_effort="low"',
      },
    }
  end)
end
if #profiles > 1 then
  opts.profiles = { list = profiles }
end

require("claude_agents").setup(opts)

vim.keymap.set("n", "<leader>ac", "<cmd>ClaudeCode<cr>")

-- The spinner in Claude's clay orange, the colour the CLI paints its own in.
vim.api.nvim_set_hl(0, "ClaudeCodeStatusBusy", { fg = "#d97757" })

-- Every key a recording presses is shown on screen, with what it does.
dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/keycast.lua").setup()
