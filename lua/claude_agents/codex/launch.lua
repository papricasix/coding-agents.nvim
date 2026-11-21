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

local utils = require("claude_agents.utils")

local M = {}

M._threads = require("claude_agents.codex.threads")

local function codex()
  return require("claude_agents.codex")
end

--- The id of the thread a tab's Codex runs, while its process lives: [tabpage]
--- = id. A toggle rebuilds the command and must not create another.
local tab_ids = {}

--- Launches built but not started yet, by thread id.
---@type table<string, table>
local pending = {}

--- Flags naming the conversation the Claude way: they take an id.
local RESUME_FLAGS = { ["--resume"] = true, ["-r"] = true, ["--session-id"] = true }

---@class ClaudeCodeCodexLaunchArgs
---@field target string|nil The thread the command names.
---@field fork boolean A fork of it was asked for.
---@field rest string[] Every other word, passed on to the TUI.

---Read which thread a command line names, in Claude's words or Codex's.
---@param words string[] The arguments (no executable).
---@return ClaudeCodeCodexLaunchArgs
function M.parse_args(words)
  local out = { target = nil, fork = false, rest = {} }
  local i = 1
  while i <= #words do
    local word = words[i]
    local flag, inline = word:match("^(%-%-?[%w-]+)=(.*)$")
    flag = flag or word
    if RESUME_FLAGS[flag] then
      out.target = inline or words[i + 1]
      i = i + (inline and 1 or 2)
    elseif word == "--fork-session" then
      out.fork = true
      i = i + 1
    elseif (word == "resume" or word == "fork") and i == 1 and codex().is_thread_id(words[i + 1]) then
      out.target = words[i + 1]
      out.fork = word == "fork"
      i = i + 2
    else
      out.rest[#out.rest + 1] = word
      i = i + 1
    end
  end
  return out
end

---Forget a tab's thread (its terminal closed).
---@param tab integer
function M.forget_tab(tab)
  tab_ids[tab] = nil
end

---@param tab integer
---@return string|nil
function M.tab_session(tab)
  return tab_ids[tab]
end

---@class ClaudeCodeCodexLaunchContext
---@field instance table The launch's server instance.
---@field for_tab boolean A tab's own terminal, rather than an agent.
---@field cwd string The directory the TUI starts in.
---@field user_env table<string, string> The config's `env`.
---@field profile string|table|nil The launch profile asked for.
---@field name string|nil A name for a new conversation (agents' names).
---@field model string|table|nil A model asked for at launch (`:ClaudeCodeSelectModel`); wins over the profile's.

---Quote a word only when the shell would need it, so a command reads as typed.
---@param word string
---@return string
local function shell_word(word)
  return word:match("^[%w%-%._/:=@,+%%]+$") and word or utils.shell_quote(word)
end

---The thread a launch runs: the one it names (forked when asked), the tab's
---own, or a new one.
---@param args ClaudeCodeCodexLaunchArgs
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
  local profiles = require("claude_agents.profiles")
  local words = (type(cmd_args) == "string" and cmd_args ~= "") and utils.shell_split(cmd_args) or {}
  local args = M.parse_args(words)
  local tab = vim.api.nvim_get_current_tabpage()

  -- The conversation it resumes decides its profile, as for Claude.
  local profile = profiles.resolve(ctx.profile, args.target and { "codex", "resume", args.target } or {})
  if profile and profiles.backend(profile) ~= "codex" then
    -- A profile remembered for, or set as the default of, another CLI's launch
    -- says nothing about this one.
    profile = nil
  end
  local parts = profiles.launch_parts(profile, words)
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
  for _, word in ipairs(args.rest) do
    cmd[#cmd + 1] = shell_word(word)
  end
  if parts and parts.args ~= "" then
    cmd[#cmd + 1] = parts.args
  end

  local env = {}
  for key, value in pairs(ctx.user_env or {}) do
    env[key] = value
  end
  for key, value in pairs(parts and parts.env or {}) do
    env[key] = value
  end

  local profile_name = profile and profile.name or nil
  pending[thread_id] = {
    tab = tab,
    for_tab = ctx.for_tab,
    instance = ctx.instance,
    cwd = ctx.cwd,
    profile = profile_name,
  }
  if ctx.for_tab then
    profiles.set_pending_tab_launch(tab, profile_name, thread_id)
  end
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

---A built launch's process started: follow its thread.
---@param thread_id string|nil
---@param opts { agent_key: string|nil }|nil
function M.started(thread_id, opts)
  local launch = thread_id and pending[thread_id]
  if not launch then
    return
  end
  pending[thread_id] = nil
  opts = opts or {}
  require("claude_agents.codex.bridge").track(thread_id, {
    tab = launch.tab,
    agent_key = opts.agent_key,
    cwd = launch.cwd,
    kind = launch.for_tab and "tab" or "agent",
    instance = launch.instance,
  })
  if launch.profile then
    pcall(function()
      require("claude_agents.profiles").remember(thread_id, launch.profile)
    end)
  end
end

---A tab's terminal opened a new buffer: the launch built for that tab started.
---@param tab integer
---@param bufnr integer|nil
function M.tab_started(tab, bufnr)
  local thread_id = tab_ids[tab]
  if thread_id and pending[thread_id] then
    if bufnr then
      pcall(function()
        vim.b[bufnr].claudecode_backend = "codex"
        vim.b[bufnr].claudecode_codex_thread = thread_id
      end)
    end
    M.started(thread_id)
  end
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
  tab_ids, pending = {}, {}
end

return M
