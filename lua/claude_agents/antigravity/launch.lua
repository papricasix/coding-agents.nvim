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
---@module 'claude_agents.antigravity.launch'

local launch_settings = require("claude_agents.launch_settings")
local utils = require("claude_agents.utils")

local M = {}

local function antigravity()
  return require("claude_agents.antigravity")
end

--- Conversation id (UUIDv4) of a tab's running Antigravity once known: [tab] = id.
local tab_ids = {}

--- Most recently built `launch_id` waiting for a tab's terminal buffer to appear.
local pending_tab = {}

--- Built launches awaiting `started`, keyed by `launch_id`.
---@type table<string, table>
local pending = {}

--- Temp `--settings` files written by this module, removed on `ended`/`cleanup`.
---@type table<string, string>
local settings_files = {}

--- Extra env contributors (e.g. Phase 6's `antigravity/mcp.lua`).
---@type (fun(ctx: table): table<string, string>|nil)[]
local contributors = {}

local seq = 0

--- Flags naming a conversation: Claude's words plus Antigravity's own.
local CONVERSATION_FLAGS = {
  ["--conversation"] = true,
  ["--resume"] = true,
  ["-r"] = true,
  ["--session-id"] = true,
}

---@class ClaudeCodeAntigravityLaunchArgs
---@field target string|nil The conversation id named in the command.
---@field fork boolean Whether `--fork-session` was passed.
---@field rest string[] Remaining arguments forwarded to `agy`.

---Read which conversation a command line names, in Claude's words or
---Antigravity's own.
---@param words string[]
---@return ClaudeCodeAntigravityLaunchArgs
function M.parse_args(words)
  local out = { target = nil, fork = false, rest = {} }
  local i = 1
  while i <= #words do
    local word = words[i]
    local flag, inline = word:match("^(%-%-?[%w-]+)=(.*)$")
    flag = flag or word
    if CONVERSATION_FLAGS[flag] then
      out.target = inline or words[i + 1]
      i = i + (inline and 1 or 2)
    elseif word == "--fork-session" then
      out.fork = true
      i = i + 1
    else
      out.rest[#out.rest + 1] = word
      i = i + 1
    end
  end
  return out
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

---Forget a tab's tracked conversation (its terminal closed).
---@param tab integer
function M.forget_tab(tab)
  tab_ids[tab] = nil
  pending_tab[tab] = nil
end

---@param tab integer
---@return string|nil
function M.tab_session(tab)
  return tab_ids[tab]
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

---@param word string
---@return string
local function shell_word(word)
  return word:match("^[%w%-%._/:=@,+%%]+$") and word or utils.shell_quote(word)
end

---@param words string[]
---@param flag string
---@return boolean
local function has_flag(words, flag)
  for _, word in ipairs(words) do
    if word == flag or word:sub(1, #flag + 1) == flag .. "=" then
      return true
    end
  end
  return false
end

---Resolve the plugin's `scripts/antigravity_title.lua` path.
---@return string
function M.title_script_path()
  local src = debug.getinfo(1, "S").source or ""
  local file = src:gsub("^@", "")
  local root = file:gsub("[/\\]lua[/\\]claude_agents[/\\]antigravity[/\\]launch%.lua$", "")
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

---Build an Antigravity launch command and environment.
---@param cmd_args string|nil
---@param ctx ClaudeCodeAntigravityLaunchContext
---@return string cmd_string
---@return table env_table
---@return string|nil profile_name
function M.build(cmd_args, ctx)
  local profiles = require("claude_agents.profiles")
  local words = (type(cmd_args) == "string" and cmd_args ~= "") and utils.shell_split(cmd_args) or {}
  local args = M.parse_args(words)
  local tab = vim.api.nvim_get_current_tabpage()

  local resume_id = nil
  local launch_id = nil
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
    if existing and antigravity().is_uuid(existing) then
      resume_id = existing
      launch_id = existing
    else
      local ok_ss, session_state = pcall(require, "claude_agents.session_state")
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

  local profile = profiles.resolve(ctx.profile, resume_id and { "agy", "--conversation", resume_id } or {})
  if profile and profiles.backend(profile) ~= "antigravity" then
    profile = nil
  end
  local parts = profiles.launch_parts(profile, words)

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
  if parts and parts.effort and not has_flag(combined_flags, "--effort") then
    cmd[#cmd + 1] = "--effort"
    cmd[#cmd + 1] = shell_word(parts.effort)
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

  local env = {}
  for key, value in pairs(ctx.user_env or {}) do
    env[key] = value
  end
  for key, value in pairs(parts and parts.env or {}) do
    env[key] = value
  end

  local server_addr = M._server_addr()
  local settings_path = nil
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
    settings_path = M._write_settings(merged)
    if settings_path then
      cmd[#cmd + 1] = "--settings"
      cmd[#cmd + 1] = shell_word(settings_path)
      settings_files[launch_id] = settings_path
    end

    env.CLAUDECODE_NVIM_SERVER = server_addr
    env.CLAUDECODE_NVIM_TAB = tostring(tab)
    env.CLAUDECODE_ANTIGRAVITY_LAUNCH_ID = launch_id
    if chained_title then
      env.CLAUDECODE_ANTIGRAVITY_USER_TITLE_CMD = chained_title
    end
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
  pending[launch_id] = {
    tab = tab,
    for_tab = ctx.for_tab,
    instance = ctx.instance,
    cwd = ctx.cwd,
    profile = profile_name,
    conversation_id = resume_id,
    settings_path = settings_path,
  }
  if ctx.for_tab then
    pending_tab[tab] = launch_id
    if resume_id then
      tab_ids[tab] = resume_id
    end
    profiles.set_pending_tab_launch(tab, profile_name, resume_id)
  end

  return table.concat(cmd, " "), env, profile_name
end

---A built launch's process started: begin tracking it in the bridge.
---@param launch_id string|nil
---@param opts { agent_key: string|nil }|nil
function M.started(launch_id, opts)
  local launch = launch_id and pending[launch_id]
  if not launch then
    return
  end
  pending[launch_id] = nil
  opts = opts or {}
  require("claude_agents.antigravity.bridge").track(launch_id, {
    tab = launch.tab,
    agent_key = opts.agent_key,
    cwd = launch.cwd,
    kind = launch.for_tab and "tab" or "agent",
    instance = launch.instance,
    conversation_id = launch.conversation_id,
    profile = launch.profile,
  })
  if launch.profile and launch.conversation_id then
    pcall(function()
      require("claude_agents.profiles").remember(launch.conversation_id, launch.profile)
    end)
  end
end

---A tab's terminal opened a new buffer: stamp it and start tracking.
---@param tab integer
---@param bufnr integer|nil
function M.tab_started(tab, bufnr)
  local launch_id = pending_tab[tab]
  if launch_id and pending[launch_id] then
    if bufnr then
      pcall(function()
        vim.b[bufnr].claudecode_backend = "antigravity"
        vim.b[bufnr].claudecode_antigravity_launch = launch_id
      end)
    end
    M.started(launch_id)
  end
end

---A launch's process ended.
---@param launch_id string|nil
---@param opts { tab: integer|nil, agent_key: string|nil, instance: table|nil, keep: boolean|nil }|nil
function M.ended(launch_id, opts)
  opts = opts or {}
  if opts.tab then
    tab_ids[opts.tab] = nil
    pending_tab[opts.tab] = nil
  end
  if launch_id then
    pending[launch_id] = nil
    if not opts.keep and settings_files[launch_id] then
      pcall(os.remove, settings_files[launch_id])
      settings_files[launch_id] = nil
    end
    require("claude_agents.antigravity.bridge").untrack(launch_id, opts)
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
  tab_ids, pending_tab, pending, settings_files, contributors, seq = {}, {}, {}, {}, {}, 0
end

return M
