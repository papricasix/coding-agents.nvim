---@brief [[
--- The command and environment a Codex launch needs: the Codex half of
--- `terminal.lua`'s launch seam, which every provider and agents mode share.
---
---   * Every Codex TUI the plugin starts runs against the plugin's own Codex
---     server (`--remote unix://<socket>`, `codex/server.lua`).
---   * Codex picks thread ids itself, so the launch's thread exists before the
---     TUI does: a new one is created and persisted on that server while the
---     command is built (`codex/threads.lua`), a fork made there, and the TUI
---     always opens one by id: `codex resume <id>`.
---   * Callers that only know Claude's words name a conversation with
---     `--resume`/`-r`/`--session-id <id>` and a fork with `--fork-session`;
---     they are translated, as are Codex's own `resume <id>` / `fork <id>`.
---
--- A launch is committed — followed — only once a process actually starts
--- (`started`), because a tab's command is rebuilt on every toggle, most of
--- which start nothing.
---@brief ]]
---@module 'claude_agents.codex.launch'

local base = require("claude_agents.backend.launch")
local utils = require("claude_agents.utils")

local M = {}

M._threads = require("claude_agents.codex.threads")

local function codex()
  return require("claude_agents.codex")
end

-- `forget_tab`, `tab_session`, `tab_started`, `started`. A launch is keyed by
-- its thread id; `tab_ids[tab]` keeps a tab's thread while its process lives,
-- so a toggle (which rebuilds the command) does not create another.
local state = base.install(M, {
  name = "codex",
  on_started = function()
    M.watch_titles()
  end,
})
local tab_ids, pending = state.tab_ids, state.pending

--- Codex's own `tui.terminal_title` when the user set none (0.171: the thread's
--- name, then the project's).
M.DEFAULT_TITLE = { "thread-name", "project-name" }

---The items of a `tui.terminal_title` set in a Codex `config.toml`'s text: in
---its `[tui]` table or as a dotted key at the top. nil when it sets none.
---@param text string
---@return string[]|nil
function M._title_items_from(text)
  if type(text) ~= "string" then
    return nil
  end
  local table_name, at = nil, nil
  local offset = 1
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local header = line:match("^%s*%[%s*([^%[%]]-)%s*%]%s*$")
    if header then
      table_name = header
    elseif
      (table_name == "tui" and line:match("^%s*terminal_title%s*="))
      or (table_name == nil and line:match("^%s*tui%.terminal_title%s*="))
    then
      at = offset + #line:match("^[^=]*=")
      break
    end
    offset = offset + #line + 1
  end
  local array = at and text:sub(at):match("^%s*(%b[])") or nil
  if not array then
    return nil
  end
  local items = {}
  for _, item in ipairs(vim.split(array:sub(2, -2), ",", { plain = true })) do
    local word = item:match('^%s*"([^"]*)"%s*$') or item:match("^%s*'([^']*)'%s*$")
    if word then
      items[#items + 1] = word
    end
  end
  return items
end

---The title items the user's Codex config sets (`<CODEX_HOME>/config.toml`),
---or nil. Seam for specs.
---@return string[]|nil
M._title_items = function()
  local file = io.open(codex().home() .. "/config.toml", "r")
  if not file then
    return nil
  end
  local text = file:read("*a")
  file:close()
  return M._title_items_from(text)
end

---The `-c` override that puts the thread id last in the TUI's title — what
---tells which thread a terminal moved to with `/new`, `/clear`, `/fork` or
---`/resume` (`bridge.title`). The user's own items stay; a command line that
---sets the title itself is left alone.
---@param words string[] The command's own arguments.
---@param profile_args string|nil
---@return string|nil
local function title_override(words, profile_args)
  for _, word in ipairs(words) do
    if word:find("tui.terminal_title", 1, true) then
      return nil
    end
  end
  if type(profile_args) == "string" and profile_args:find("tui.terminal_title", 1, true) then
    return nil
  end
  local quoted, has_id = {}, false
  for _, item in ipairs(M._title_items() or M.DEFAULT_TITLE) do
    quoted[#quoted + 1] = '"' .. item .. '"'
    has_id = has_id or item == "thread-id"
  end
  if not has_id then
    quoted[#quoted + 1] = '"thread-id"'
  end
  return "tui.terminal_title=[" .. table.concat(quoted, ",") .. "]"
end

---The launch a terminal buffer started as: a tab's stamp, or an agent's in the
---registry (its conversation, which follows its TUI).
---@param buf integer
---@return string|nil
local function launch_of(buf)
  local id = vim.b[buf].claudecode_launch_id
  if type(id) == "string" and id ~= "" then
    return id
  end
  local registry = package.loaded["claude_agents.agents.registry"]
  local session = registry and registry.session_for_buf(buf)
  local term = session and registry.get(session)
  return term and (term.launch_id or term.target_id or term.session_id) or nil
end

---A terminal's title changed (`TermRequest`, OSC 0 or 2): a Codex terminal's
---names the thread its TUI is in.
---@param buf integer
---@param data any `TermRequest`'s data: `{ sequence }` (0.11), the sequence itself before.
function M._on_term_request(buf, data)
  if vim.b[buf].claudecode_backend ~= "codex" then
    return
  end
  local seq = type(data) == "table" and data.sequence or data
  local title = type(seq) == "string" and seq:match("^\27%][02];(.*)$") or nil
  if not title then
    return
  end
  title = title:gsub("\7$", ""):gsub("\27\\$", "")
  local launch_id = launch_of(buf)
  if launch_id then
    require("claude_agents.codex.bridge").title(launch_id, title)
  end
end

local watching = false

---Hear Codex terminals' titles, once a Codex process has started.
function M.watch_titles()
  if watching then
    return
  end
  watching = pcall(function()
    local group = vim.api.nvim_create_augroup("ClaudeCodeCodexTitles", { clear = true })
    vim.api.nvim_create_autocmd("TermRequest", {
      group = group,
      callback = function(ev)
        M._on_term_request(ev.buf, ev.data)
      end,
    })
  end)
end

---A tab's TUI moved to another thread: a toggle reopens that one.
---@param tab integer
---@param id string
function M.note_tab_thread(tab, id)
  if type(tab) == "number" and codex().is_thread_id(id) then
    tab_ids[tab] = id
  end
end

---Read which thread a command line names, in Claude's words or Codex's own
---`resume <id>` / `fork <id>`.
---@param words string[] The arguments (no executable).
---@return ClaudeCodeLaunchArgs
function M.parse_args(words)
  return base.parse_args(words, {
    subcommand_id = function(id)
      return codex().is_thread_id(id)
    end,
  })
end

---@class ClaudeCodeCodexLaunchContext
---@field instance table The launch's server instance.
---@field for_tab boolean A tab's own terminal, rather than an agent.
---@field cwd string The directory the TUI starts in.
---@field user_env table<string, string> The config's `env`.
---@field profile string|table|nil The launch profile asked for.
---@field name string|nil A name for a new conversation (agents' names).
---@field model string|table|nil A model asked for at launch (`:ClaudeCodeSelectModel`); wins over the profile's.

local shell_word = utils.shell_word

---The thread a launch runs: the one it names (forked when asked), the tab's
---own, or a new one.
---@param args ClaudeCodeLaunchArgs
---@param ctx ClaudeCodeCodexLaunchContext
---@param tab integer
---@param model string|nil
---@return string|nil err
---@return string|nil id
local function thread_for(args, ctx, tab, model)
  local threads = M._threads
  if args.target then
    if not codex().is_thread_id(args.target) then
      return "not a Codex thread id: " .. tostring(args.target), nil
    end
    if args.fork then
      return threads.fork_sync(args.target)
    end
    return nil, args.target
  end
  local function create()
    return threads.create_sync({ cwd = ctx.cwd, name = ctx.name, model = model })
  end
  if not ctx.for_tab then
    return create()
  end
  -- A toggle of a tab whose Codex runs: the same thread.
  if tab_ids[tab] then
    return nil, tab_ids[tab]
  end
  local ok_ss, session_state = pcall(require, "claude_agents.session_state")
  if ok_ss and session_state.is_enabled() then
    local err, id = session_state.codex_session(tab, ctx.cwd, create)
    if id or err then
      return err, id
    end
  end
  return create()
end

---Build a Codex launch.
---@param cmd_args string|nil Arguments for the TUI.
---@param ctx ClaudeCodeCodexLaunchContext
---@return string cmd_string
---@return table env_table
---@return string|nil profile_name
function M.build(cmd_args, ctx)
  local words = (type(cmd_args) == "string" and cmd_args ~= "") and utils.shell_split(cmd_args) or {}
  local args = M.parse_args(words)
  local tab = vim.api.nvim_get_current_tabpage()

  -- The conversation it resumes decides its profile, as for Claude.
  local profile, parts = base.profile("codex", ctx.profile, args.target and { "codex", "resume", args.target } or {})
  local model = type(ctx.model) == "string" and ctx.model or (parts and parts.model) or nil

  local err, thread_id = thread_for(args, ctx, tab, model)
  if err or not thread_id then
    error("Codex: " .. tostring(err or "no thread to open"), 0)
  end
  -- New threads start the server while being created. Resuming an existing
  -- thread does not, and the TUI must not race the bridge to its socket.
  local server = require("claude_agents.codex.server")
  local server_err = server.ensure_sync()
  if server_err then
    error("Codex: " .. server_err, 0)
  end
  -- The resolved profile/picker model also applies to resumed and restored
  -- threads, which thread_for does not create with the selected model. Not to a
  -- thread a TUI already runs: a tab's toggle rebuilds this command without
  -- starting anything, and the running TUI's own model choice stands.
  if type(model) == "string" and not require("claude_agents.codex.bridge").get(thread_id) then
    local model_err = server.request_sync("thread/resume", { threadId = thread_id, model = model, excludeTurns = true })
    if model_err then
      error("Codex: " .. model_err, 0)
    end
  end
  if ctx.for_tab then
    tab_ids[tab] = thread_id
  end

  local socket = server.socket_path()
  local cmd = { codex().config().cmd, "resume", thread_id, "--remote", shell_word("unix://" .. socket) }
  local title = title_override(args.rest, parts and parts.args)
  if title then
    cmd[#cmd + 1] = "-c"
    cmd[#cmd + 1] = shell_word(title)
  end
  for _, word in ipairs(args.rest) do
    cmd[#cmd + 1] = shell_word(word)
  end
  if parts and parts.args ~= "" then
    cmd[#cmd + 1] = parts.args
  end

  local env = base.env(ctx.user_env, parts and parts.env)

  local profile_name = profile and profile.name or nil
  state.record(thread_id, {
    tab = tab,
    for_tab = ctx.for_tab,
    instance = ctx.instance,
    cwd = ctx.cwd,
    profile = profile_name,
    conversation_id = thread_id,
  })
  return table.concat(cmd, " "), env, profile_name
end

---Create the thread a new agent of the agents view runs, before it launches:
---the view keys its agents by conversation id, and Codex picks the id.
---@param opts { cwd: string, name: string|nil, profile: string|nil }
---@return string|nil err
---@return string|nil id
function M.new_agent_thread(opts)
  local profiles = require("claude_agents.profiles")
  local profile = profiles.resolve(opts.profile, {})
  local parts = profile and profiles.backend(profile) == "codex" and profiles.launch_parts(profile, {}) or nil
  return M._threads.create_sync({ cwd = opts.cwd, name = opts.name, model = parts and parts.model or nil })
end

---A launch's process ended.
---@param thread_id string|nil
---@param opts { tab: integer|nil, agent_key: string|nil, instance: table|nil, keep: boolean|nil }|nil
---       `keep`: it is about to be launched again (a restart), so an unused
---       thread is not deleted from under the relaunch.
function M.ended(thread_id, opts)
  opts = opts or {}
  if opts.tab then
    tab_ids[opts.tab] = nil
  end
  if thread_id then
    -- Toggles rebuild commands without starting a process. That pending build
    -- cannot be applied to the next terminal, which may run another backend.
    pending[thread_id] = nil
    local bridge = require("claude_agents.codex.bridge")
    bridge.untrack(thread_id, opts)
    if not opts.keep and not bridge.get(thread_id) then
      M._threads.closed(thread_id)
    end
  end
end

---Test/reload helper.
function M._reset()
  state.reset()
end

return M
