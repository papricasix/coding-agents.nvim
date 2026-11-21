---@brief [[
--- What every other CLI's launch module (OpenCode, Codex, Antigravity) does the
--- same way: keep the tab's conversation while its process lives, hold a built
--- launch until a process starts (`started`), and follow it from then on.
---
--- A launch is keyed by its launch id: the conversation id for OpenCode and
--- Codex, which know it before the TUI starts; Antigravity's own id for a
--- launch whose conversation is minted on the first prompt.
---
--- `install` writes `forget_tab`, `tab_session`, `tab_started` and `started`
--- onto the launch module and returns the state it keeps. Each reads the module
--- through that table on every call, so a spec that replaces `started` on the
--- module also changes what `tab_started` calls. `ended` stays the CLI's own:
--- what a launch leaves behind differs per CLI.
---@brief ]]
---@module 'claude_agents.backend.launch'

local M = {}

---@class ClaudeCodeLaunchRecord
---@field tab integer
---@field for_tab boolean
---@field instance table|nil
---@field cwd string
---@field profile string|nil The profile's name.
---@field conversation_id string|nil The conversation the profile is remembered for; nil when not known yet.
---@field track table|nil Extra fields handed to the bridge's `track`.

---@class ClaudeCodeLaunchState
---@field tab_ids table<integer, string> The conversation a tab's CLI runs, while its process lives.
---@field pending table<string, ClaudeCodeLaunchRecord> Launches built but not started yet, by launch id.
---@field pending_tab table<integer, string> The launch id last built for a tab's terminal.
---@field record fun(launch_id: string, record: ClaudeCodeLaunchRecord) A launch was built.
---@field reset fun() Empties every table in place.

---@class ClaudeCodeLaunchSpec
---@field name string The CLI (`opencode`, `codex`, `antigravity`); stamped on its tab terminals.
---@field on_started fun(launch: ClaudeCodeLaunchRecord, launch_id: string)|nil Runs before the bridge follows the launch.

---@param t table
local function clear(t)
  for key in pairs(t) do
    t[key] = nil
  end
end

---@param mod table The CLI's launch module.
---@param spec ClaudeCodeLaunchSpec
---@return ClaudeCodeLaunchState
function M.install(mod, spec)
  local state = { tab_ids = {}, pending = {}, pending_tab = {} }
  local bridge = "claude_agents." .. spec.name .. ".bridge"

  function state.record(launch_id, record)
    state.pending[launch_id] = record
    if record.for_tab then
      state.pending_tab[record.tab] = launch_id
      require("claude_agents.profiles").set_pending_tab_launch(record.tab, record.profile, record.conversation_id)
    end
  end

  function state.reset()
    clear(state.tab_ids)
    clear(state.pending)
    clear(state.pending_tab)
  end

  ---Forget a tab's conversation (its terminal closed).
  ---@param tab integer
  function mod.forget_tab(tab)
    state.tab_ids[tab] = nil
    state.pending_tab[tab] = nil
  end

  ---@param tab integer
  ---@return string|nil
  function mod.tab_session(tab)
    return state.tab_ids[tab]
  end

  ---A built launch's process started: follow it.
  ---@param launch_id string|nil
  ---@param opts { agent_key: string|nil }|nil
  function mod.started(launch_id, opts)
    local launch = launch_id and state.pending[launch_id]
    if not launch then
      return
    end
    state.pending[launch_id] = nil
    opts = opts or {}
    if spec.on_started then
      spec.on_started(launch, launch_id)
    end
    local track = {
      tab = launch.tab,
      agent_key = opts.agent_key,
      cwd = launch.cwd,
      kind = launch.for_tab and "tab" or "agent",
      instance = launch.instance,
    }
    for key, value in pairs(launch.track or {}) do
      track[key] = value
    end
    require(bridge).track(launch_id, track)
    if launch.profile and launch.conversation_id then
      pcall(function()
        require("claude_agents.profiles").remember(launch.conversation_id, launch.profile)
      end)
    end
  end

  ---A tab's terminal opened a new buffer: the launch built for that tab
  ---started. Its buffer is stamped with the CLI and the launch id, which the
  ---TermClose watcher reads to wind it down.
  ---@param tab integer
  ---@param bufnr integer|nil
  function mod.tab_started(tab, bufnr)
    local launch_id = state.pending_tab[tab]
    if launch_id and state.pending[launch_id] then
      if bufnr then
        pcall(function()
          vim.b[bufnr].claudecode_backend = spec.name
          vim.b[bufnr].claudecode_launch_id = launch_id
        end)
      end
      mod.started(launch_id)
    end
  end

  return state
end

---The profile a launch of `name` runs under — asked for, else the one the
---conversation it names last ran under, else the default — and what it adds.
---A profile of another CLI (remembered for, or set as the default of, a
---launch that runs this one) says nothing about it.
---@param name string
---@param explicit string|table|nil
---@param argv string[] Words naming the conversation, as `profiles.resolve` reads them.
---@return ClaudeCodeProfile|nil profile
---@return table|nil parts `profiles.launch_parts`.
function M.profile(name, explicit, argv)
  local profiles = require("claude_agents.profiles")
  local profile = profiles.resolve(explicit, argv)
  if profile and profiles.backend(profile) ~= name then
    profile = nil
  end
  return profile, profiles.launch_parts(profile, argv)
end

---Environment tables merged in order, later ones winning; nil ones skipped.
---@param ... table|nil
---@return table<string, string>
function M.env(...)
  local env = {}
  for i = 1, select("#", ...) do
    for key, value in pairs(select(i, ...) or {}) do
      env[key] = value
    end
  end
  return env
end

--- Claude's words for naming a conversation, which callers that know only
--- them (a profile restart, `:ClaudeCode --resume <id>`) pass to every CLI.
M.CLAUDE_FLAGS = { "--resume", "-r", "--session-id" }

---@class ClaudeCodeLaunchArgs
---@field target string|nil The conversation the command names.
---@field fork boolean A fork of it was asked for (`--fork-session`, or a `fork` subcommand).
---@field rest string[] Every other word, passed on to the CLI.

---Read which conversation a command line names: Claude's flags, the CLI's own
---`flags`, `--fork-session`, and — as the first word only — a subcommand
---(`resume <id>`, `fork <id>`) whose argument `subcommand_id` accepts.
---@param words string[] The arguments (no executable).
---@param opts { flags: string[]|nil, subcommand_id: (fun(id: any): boolean)|nil }|nil
---@return ClaudeCodeLaunchArgs
function M.parse_args(words, opts)
  opts = opts or {}
  local flags = {}
  for _, flag in ipairs(M.CLAUDE_FLAGS) do
    flags[flag] = true
  end
  for _, flag in ipairs(opts.flags or {}) do
    flags[flag] = true
  end
  local out = { target = nil, fork = false, rest = {} }
  local i = 1
  while i <= #words do
    local word = words[i]
    local flag, inline = word:match("^(%-%-?[%w-]+)=(.*)$")
    flag = flag or word
    if flags[flag] then
      out.target = inline or words[i + 1]
      i = i + (inline and 1 or 2)
    elseif word == "--fork-session" then
      out.fork = true
      i = i + 1
    elseif
      (word == "resume" or word == "fork")
      and i == 1
      and opts.subcommand_id
      and opts.subcommand_id(words[i + 1])
    then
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

return M
