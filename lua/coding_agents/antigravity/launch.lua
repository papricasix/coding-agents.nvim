---@brief [[
--- The command and environment an Antigravity (`agy`) launch needs: the
--- Antigravity half of `terminal.lua`'s launch seam, shared by every terminal
--- provider and agents mode.
---
---   * Antigravity mints its own UUIDv4 on the first prompt; resuming an
---     existing conversation uses `--conversation <id>`.
---   * Callers that only know Claude's words (`--resume`/`-r`/`--session-id`)
---     are translated to `--conversation`, while pending pre-prompt agent ids
---     (`agy_…`) launch fresh without `--conversation`.
---   * Session-only `--settings <tmpfile>` attaches a lightweight `title`
---     reporter (chaining any existing user `title.command` from
---     `~/.gemini/antigravity-cli/settings.json`), never mutating global config.
---
--- A launch is committed — followed — only once a process actually starts
--- (`started`), because a tab's command is rebuilt on every toggle.
---@brief ]]
---@module 'coding_agents.antigravity.launch'

local base = require("coding_agents.backend.launch")
local launch_settings = require("coding_agents.launch_settings")
local utils = require("coding_agents.utils")

local M = {}

local function antigravity()
  return require("coding_agents.antigravity")
end

-- `forget_tab`, `tab_session`, `tab_started`, `started`. A launch is keyed by
-- its own launch id (the conversation id is minted on the first prompt);
-- `tab_ids[tab]` is a tab's conversation once known, `pending_tab[tab]` the
-- launch last built for its terminal.
local state = base.install(M, { name = "antigravity" })
local tab_ids, pending_tab, pending = state.tab_ids, state.pending_tab, state.pending

--- Temp `--settings` files written by this module, removed on `ended`/`cleanup`.
---@type table<string, string>
local settings_files = {}

--- The launch built for a tab's terminal, until its process ends. A terminal
--- toggle rebuilds the command while that process runs; the rebuild names the
--- same launch and its settings file rather than minting another of each.
---@type table<integer, string>
local tab_launch = {}

local forget_tab = M.forget_tab
---@param tab integer
function M.forget_tab(tab)
  tab_launch[tab] = nil
  forget_tab(tab)
end

--- Extra env contributors (e.g. Phase 6's `antigravity/mcp.lua`).
---@type (fun(ctx: table): table<string, string>|nil)[]
local contributors = {}

local seq = 0

---Read which conversation a command line names, in Claude's words or
---Antigravity's own `--conversation <id>`.
---@param words string[]
---@return ClaudeCodeLaunchArgs
function M.parse_args(words)
  return base.parse_args(words, { flags = { "--conversation" } })
end

---Mint a placeholder id for a new Antigravity agent in the agents view before
---the CLI creates a real UUIDv4 on the first prompt.
---@return string
function M.new_agent_id()
  seq = seq + 1
  local id = "agy_pending_" .. seq
  antigravity().remember_id(id)
  return id
end

---Register a contributor returning extra env variables for every launch.
---@param fn fun(ctx: table): table<string, string>|nil
function M.contribute(fn)
  if type(fn) == "function" then
    contributors[#contributors + 1] = fn
  end
end

---Update a tab's tracked conversation id once `agy` reports or switches it.
---@param tab integer
---@param conversation_id string|nil
function M.note_tab_conversation(tab, conversation_id)
  if type(tab) == "number" and type(conversation_id) == "string" and conversation_id ~= "" then
    tab_ids[tab] = conversation_id
    antigravity().remember_id(conversation_id)
  end
end

local shell_word, has_flag = utils.shell_word, utils.has_flag

---Resolve the plugin's `scripts/antigravity_title.lua` path.
---@return string
function M.title_script_path()
  local src = debug.getinfo(1, "S").source or ""
  local file = src:gsub("^@", "")
  local root = file:gsub("[/\\]lua[/\\]coding_agents[/\\]antigravity[/\\]launch%.lua$", "")
  return root .. "/scripts/antigravity_title.lua"
end

---Read `~/.gemini/antigravity-cli/settings.json` (read-only) to preserve any
---user-configured `title.command`. Seam for specs.
---@return table|nil
M._read_user_settings = function()
  local path = antigravity().home() .. "/settings.json"
  local file = io.open(path, "r")
  if not file then
    return nil
  end
  local text = file:read("*a") or ""
  file:close()
  local ok, decoded = pcall(vim.json.decode, text)
  return ok and type(decoded) == "table" and decoded or nil
end

---Resolve Neovim's RPC server address (starting one if needed). Seam for specs.
---@return string|nil
M._server_addr = function()
  local addr = (vim.v and vim.v.servername) or ""
  if addr ~= "" then
    return addr
  end
  local ok, started = pcall(vim.fn.serverstart)
  if ok and type(started) == "string" and started ~= "" then
    return started
  end
  return nil
end

---Write a temp JSON settings file for `--settings`. Seam for specs.
---@param settings table
---@return string|nil path
M._write_settings = function(settings)
  local ok_enc, encoded = pcall(vim.json.encode, settings)
  if not ok_enc or type(encoded) ~= "string" then
    return nil
  end
  local path = vim.fn.tempname() .. "-agy-settings.json"
  local file = io.open(path, "w")
  if not file then
    return nil
  end
  file:write(encoded)
  file:close()
  return path
end

---Extract any user `title.command` that should be chained by our title script.
---@param user_settings table|nil
---@param global_settings table|nil
---@return string|nil
local function user_title_command(user_settings, global_settings)
  for _, tbl in ipairs({ user_settings, global_settings }) do
    if type(tbl) == "table" and type(tbl.title) == "table" then
      if tbl.title.enabled == false then
        return nil
      end
      if type(tbl.title.command) == "string" and tbl.title.command ~= "" then
        return tbl.title.command
      end
    end
  end
  return nil
end

---@class ClaudeCodeAntigravityLaunchContext
---@field instance table|nil
---@field for_tab boolean
---@field cwd string
---@field user_env table<string, string>|nil
---@field profile string|table|nil
---@field session_id string|nil
---@field name string|nil
---@field model string|nil
---@field fork boolean|nil An agent in fork mode: leave the resumed conversation for a copy.

---Build an Antigravity launch command and environment.
---@param cmd_args string|nil
---@param ctx ClaudeCodeAntigravityLaunchContext
---@return string cmd_string
---@return table env_table
---@return string|nil profile_name
function M.build(cmd_args, ctx)
  local words = (type(cmd_args) == "string" and cmd_args ~= "") and utils.shell_split(cmd_args) or {}
  local args = M.parse_args(words)
  local tab = vim.api.nvim_get_current_tabpage()

  local resume_id = nil
  local launch_id = nil
  local toggled = false
  if args.target then
    if antigravity().is_pending_id(args.target) then
      launch_id = args.target
    elseif antigravity().is_uuid(args.target) then
      resume_id = args.target
      launch_id = args.target
      antigravity().remember_id(args.target)
    else
      error("Antigravity: not an Antigravity conversation id: " .. tostring(args.target), 0)
    end
  elseif ctx.for_tab then
    local existing = tab_ids[tab]
    if tab_launch[tab] then
      -- The tab's process still runs (a toggle): the same launch.
      launch_id, toggled = tab_launch[tab], true
      resume_id = existing and antigravity().is_uuid(existing) and existing or nil
    elseif existing and antigravity().is_uuid(existing) then
      resume_id = existing
      launch_id = existing
    else
      local ok_ss, session_state = pcall(require, "coding_agents.session_state")
      local persisted = ok_ss and session_state.is_enabled() and session_state.antigravity_session(tab, ctx.cwd) or nil
      if persisted and antigravity().is_uuid(persisted) then
        resume_id = persisted
        launch_id = persisted
        antigravity().remember_id(persisted)
      else
        seq = seq + 1
        launch_id = "agy_tab_" .. tab .. "_" .. seq
      end
    end
  else
    launch_id = ctx.session_id or M.new_agent_id()
    if antigravity().is_uuid(launch_id) then
      resume_id = launch_id
      antigravity().remember_id(launch_id)
    end
  end

  local profile, parts =
    base.profile("antigravity", ctx.profile, resume_id and { "agy", "--conversation", resume_id } or {})

  local rest, user_settings_sources = launch_settings.extract(args.rest)
  local profile_words = (parts and parts.args ~= "") and utils.shell_split(parts.args) or {}
  local profile_rest, profile_settings_sources = launch_settings.extract(profile_words)
  for _, src in ipairs(profile_settings_sources) do
    user_settings_sources[#user_settings_sources + 1] = src
  end

  local combined_flags = {}
  for _, w in ipairs(rest) do
    combined_flags[#combined_flags + 1] = w
  end
  for _, w in ipairs(profile_rest) do
    combined_flags[#combined_flags + 1] = w
  end

  local cmd = { antigravity().config().cmd }
  if resume_id then
    cmd[#cmd + 1] = "--conversation"
    cmd[#cmd + 1] = resume_id
  end

  local model = type(ctx.model) == "string" and ctx.model ~= "" and ctx.model or (parts and parts.model) or nil
  if model and not has_flag(combined_flags, "--model") then
    cmd[#cmd + 1] = "--model"
    cmd[#cmd + 1] = shell_word(model)
  end
  local effort = type(ctx.effort) == "string" and ctx.effort ~= "" and ctx.effort or (parts and parts.effort) or nil
  if effort and not has_flag(combined_flags, "--effort") then
    cmd[#cmd + 1] = "--effort"
    cmd[#cmd + 1] = shell_word(effort)
  end
  if parts and parts.mode and not has_flag(combined_flags, "--mode") then
    cmd[#cmd + 1] = "--mode"
    cmd[#cmd + 1] = shell_word(parts.mode)
  end
  if parts and parts.agent and not has_flag(combined_flags, "--agent") then
    cmd[#cmd + 1] = "--agent"
    cmd[#cmd + 1] = shell_word(parts.agent)
  end

  for _, word in ipairs(rest) do
    cmd[#cmd + 1] = shell_word(word)
  end
  for _, word in ipairs(profile_rest) do
    cmd[#cmd + 1] = shell_word(word)
  end

  local env = base.env(ctx.user_env, parts and parts.env)

  local server_addr = M._server_addr()
  if server_addr then
    local user_settings = nil
    if #user_settings_sources > 0 then
      local loaded = launch_settings.load(user_settings_sources[#user_settings_sources], ctx.cwd)
      if loaded then
        user_settings = loaded
      end
    end
    local merged = vim.deepcopy(type(user_settings) == "table" and user_settings or {})
    local global_settings = M._read_user_settings()
    local chained_title = user_title_command(user_settings, global_settings)

    local quote = utils.quote_for_cli_shell
    local nvim_bin = (vim.v and vim.v.progpath) or "nvim"
    merged.title = {
      type = "command",
      command = quote(nvim_bin) .. " --headless -u NONE -l " .. quote(M.title_script_path()),
    }
    local settings_path = toggled and settings_files[launch_id] or M._write_settings(merged)
    if settings_path then
      cmd[#cmd + 1] = "--settings"
      cmd[#cmd + 1] = shell_word(settings_path)
      settings_files[launch_id] = settings_path
    end

    env.CODING_AGENTS_NVIM_SERVER = server_addr
    env.CODING_AGENTS_NVIM_TAB = tostring(tab)
    env.CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID = launch_id
    if chained_title then
      env.CODING_AGENTS_ANTIGRAVITY_USER_TITLE_CMD = chained_title
    end
    pcall(function()
      require("coding_agents.agents.live_output").antigravity_launch_env(env)
    end)
  elseif #user_settings_sources > 0 then
    cmd[#cmd + 1] = "--settings"
    cmd[#cmd + 1] = shell_word(user_settings_sources[#user_settings_sources])
  end

  for _, fn in ipairs(contributors) do
    local ok_c, extra = pcall(fn, ctx)
    if ok_c and type(extra) == "table" then
      for key, value in pairs(extra) do
        env[key] = value
      end
    end
  end

  local profile_name = profile and profile.name or nil
  if ctx.for_tab and resume_id then
    tab_ids[tab] = resume_id
  end
  if ctx.for_tab then
    tab_launch[tab] = launch_id
  end
  state.record(launch_id, {
    tab = tab,
    for_tab = ctx.for_tab,
    instance = ctx.instance,
    cwd = ctx.cwd,
    profile = profile_name,
    conversation_id = resume_id,
    -- The bridge binds a launch to its conversation once it is reported; a
    -- resumed one is known now. A new agent's name and a fork are typed into
    -- the TUI by the bridge (the CLI has no flag for either).
    track = {
      conversation_id = resume_id,
      profile = profile_name,
      rename = not resume_id and ctx.name or nil,
      fork_from = ctx.fork and resume_id or nil,
    },
  })

  return table.concat(cmd, " "), env, profile_name
end

---A launch's process ended.
---@param launch_id string|nil
---@param opts { tab: integer|nil, agent_key: string|nil, instance: table|nil, keep: boolean|nil }|nil
function M.ended(launch_id, opts)
  opts = opts or {}
  if opts.tab then
    tab_ids[opts.tab] = nil
    pending_tab[opts.tab] = nil
    tab_launch[opts.tab] = nil
  end
  if launch_id then
    pending[launch_id] = nil
    if not opts.keep and settings_files[launch_id] then
      pcall(os.remove, settings_files[launch_id])
      settings_files[launch_id] = nil
    end
    require("coding_agents.antigravity.bridge").untrack(launch_id, opts)
  end
end

---Remove any temporary `--settings` files written by this session.
function M.cleanup()
  for id, path in pairs(settings_files) do
    pcall(os.remove, path)
    settings_files[id] = nil
  end
end

---Test/reload helper.
function M._reset()
  M.cleanup()
  state.reset()
  settings_files, contributors, seq, tab_launch = {}, {}, 0, {}
end

return M
