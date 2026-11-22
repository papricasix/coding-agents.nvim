---@brief [[
--- The command and environment an OpenCode launch needs: the OpenCode half of
--- `terminal.lua`'s launch seam, which every provider and agents mode share.
---
---   * The TUI is told the editor's port in `OPENCODE_EDITOR_SSE_PORT` (and
---     `CLAUDE_CODE_SSE_PORT`, which OpenCode reads first, so an inherited one
---     cannot point it elsewhere). It then connects without a token — it sends
---     the lock file's token only when it found the editor by scanning lock
---     files — so the instance's server is armed to accept that one client.
---   * The conversation is named with `--session <id>`, minted the way OpenCode
---     mints ids, and made ready through the API before the TUI starts
---     (`sessions.ensure`).
---   * Profiles add arguments and environment; their model and agent go on the
---     session, since the TUI has no flag for either.
---
--- The launch is committed — tracked by the event bridge, its server armed —
--- only once a process actually starts (`started`), because a tab's command is
--- rebuilt on every toggle, most of which start nothing.
---@brief ]]
---@module 'coding_agents.opencode.launch'

local base = require("coding_agents.backend.launch")
local logger = require("coding_agents.logger")
local utils = require("coding_agents.utils")

local M = {}

M._sessions = require("coding_agents.opencode.sessions")

local function opencode()
  return require("coding_agents.opencode")
end

--- Flags with which the command already picks the conversation itself.
local SESSION_FLAGS = { ["--session"] = true, ["-s"] = true, ["--continue"] = true, ["-c"] = true }

-- `forget_tab`, `tab_session`, `tab_started`, `started`. A launch is keyed by
-- its session id; `tab_ids[tab]` keeps a tab's session while its process
-- lives, so a toggle (which rebuilds the command) does not mint another.
local state = base.install(M, {
  name = "opencode",
  on_started = function(launch)
    -- Where OpenCode ran is what the agents view reads while the service is
    -- down; the instance's server lets the TUI's tokenless editor connection in.
    pcall(function()
      require("coding_agents.opencode.dirs").mark(launch.cwd)
    end)
    local server = launch.instance and launch.instance.server
    if server and type(server.arm_tokenless) == "function" then
      server.arm_tokenless(true)
    end
  end,
})
local tab_ids = state.tab_ids

---@param argv string[]
---@return boolean decides
---@return string|nil session_id
function M.session_in_argv(argv)
  for i, word in ipairs(argv) do
    local flag, inline = word:match("^(%-%-?[%w-]+)=(.*)$")
    flag = flag or word
    if SESSION_FLAGS[flag] then
      local value = inline or argv[i + 1]
      if (flag == "--session" or flag == "-s") and opencode().is_session_id(value) then
        return true, value
      end
      return true, nil
    end
  end
  return false, nil
end

---`--resume <ses_…>` and `--session-id <ses_…>` are Claude's words for what
---OpenCode calls `--session`; callers that only know the Claude flags (a
---profile restart, `:ClaudeCode --resume <id>`) get theirs translated.
---@param cmd_args string|nil
---@return string
function M.translate_args(cmd_args)
  if type(cmd_args) ~= "string" or cmd_args == "" then
    return ""
  end
  local words = utils.shell_split(cmd_args)
  local out = {}
  local i = 1
  while i <= #words do
    local word = words[i]
    if (word == "--resume" or word == "-r" or word == "--session-id") and opencode().is_session_id(words[i + 1]) then
      out[#out + 1] = "--session"
      out[#out + 1] = words[i + 1]
      i = i + 2
    else
      -- Quoted only when the word needs it, so a command reads as it was typed.
      out[#out + 1] = utils.shell_word(word)
      i = i + 1
    end
  end
  return table.concat(out, " ")
end

---@class ClaudeCodeOpencodeLaunchContext
---@field instance table The server instance the TUI connects to.
---@field for_tab boolean A tab's own terminal, rather than an agent.
---@field cwd string The directory the TUI starts in.
---@field user_env table<string, string> The config's `env`.
---@field no_proxy fun(...): string Builds a no_proxy value that keeps loopback out of the proxy.
---@field profile string|table|nil The launch profile asked for.
---@field name string|nil A name for a new conversation (agents' `--name`).
---@field model { providerID: string, id: string }|nil A model asked for at launch (`:ClaudeCodeSelectModel`); wins over the profile's.

---@param value any
---@return { providerID: string, id: string }|nil
local function normalize_model(value)
  if type(value) == "table" and type(value.providerID) == "string" and type(value.id) == "string" then
    return value
  end
  if type(value) == "string" then
    local provider, id = value:match("^([^/%s]+)/(.+)$")
    if provider and id ~= "" then
      return { providerID = provider, id = id }
    end
  end
  return nil
end

---Build an OpenCode launch.
---@param cmd_args string|nil Arguments for the TUI.
---@param ctx ClaudeCodeOpencodeLaunchContext
---@return string cmd_string
---@return table env_table
---@return string|nil profile_name
function M.build(cmd_args, ctx)
  local exe = opencode().config().cmd
  local args = M.translate_args(cmd_args)
  local cmd_string = (args ~= "") and (exe .. " " .. args) or exe

  local tab = vim.api.nvim_get_current_tabpage()
  local decides, session_id = M.session_in_argv(utils.shell_split(cmd_string))
  if not decides then
    if ctx.for_tab then
      local ok_ss, session_state = pcall(require, "coding_agents.session_state")
      if ok_ss then
        session_id = session_state.opencode_session(tab, ctx.cwd)
      end
      session_id = session_id or tab_ids[tab] or require("coding_agents.opencode.ids").new_session_id()
    else
      session_id = require("coding_agents.opencode.ids").new_session_id()
    end
    cmd_string = cmd_string .. " --session " .. session_id
  end
  if ctx.for_tab and session_id then
    tab_ids[tab] = session_id
  end

  local profile, parts = base.profile("opencode", ctx.profile, utils.shell_split(cmd_string))

  local port = ctx.instance and ctx.instance.port
  local port_env = nil
  if port then
    port_env = { OPENCODE_EDITOR_SSE_PORT = tostring(port), CLAUDE_CODE_SSE_PORT = tostring(port) }
  else
    logger.error(
      "terminal",
      "No editor server for this OpenCode launch: selections and @ mentions will not reach it. Run :ClaudeCodeStart."
    )
  end
  local env = base.env(ctx.user_env, port_env, parts and parts.env)
  if parts and parts.args ~= "" then
    cmd_string = cmd_string .. " " .. parts.args
  end
  local combined = ctx.no_proxy(os.getenv("no_proxy"), os.getenv("NO_PROXY"), env.no_proxy, env.NO_PROXY)
  env.no_proxy = combined
  env.NO_PROXY = combined

  -- An agent's terminal sits in the agents view, which has its own
  -- session-switching keys and its own list of sessions: the OpenCode keybinds
  -- those keys would shadow move, and OpenCode's session tabs go, for this TUI
  -- only (`opencode.agent_cli_config`); the variable is read by the TUI itself.
  if not ctx.for_tab then
    local overrides = opencode().agent_cli_config()
    if overrides then
      local existing = env.OPENCODE_CLI_CONFIG_CONTENT or os.getenv("OPENCODE_CLI_CONFIG_CONTENT")
      env.OPENCODE_CLI_CONFIG_CONTENT = opencode().cli_config_content(existing, overrides)
    end
  end

  if session_id then
    -- `open_files` for this directory, added while the session is prepared: the
    -- model's tool list is read per turn, so it is there by the first prompt.
    pcall(function()
      require("coding_agents.opencode.mcp").register(opencode().canonical(ctx.cwd))
    end)
    local model = normalize_model(ctx.model) or (parts and parts.model) or nil
    if type(ctx.effort) == "string" and ctx.effort ~= "" and type(model) == "table" then
      model = { providerID = model.providerID, id = model.id, variant = ctx.effort }
    end
    local err = M._sessions.ensure_sync(session_id, {
      directory = opencode().canonical(ctx.cwd),
      title = ctx.name,
      model = model,
      agent = parts and parts.agent or nil,
      launch = { kind = ctx.for_tab and "tab" or "agent" },
    })
    if err then
      logger.warn(
        "opencode",
        "could not prepare the OpenCode session (" .. tostring(err) .. "); it starts without edit review"
      )
    end
  end

  local profile_name = profile and profile.name or nil
  if session_id then
    state.record(session_id, {
      tab = tab,
      for_tab = ctx.for_tab,
      instance = ctx.instance,
      cwd = ctx.cwd,
      profile = profile_name,
      conversation_id = session_id,
    })
  elseif ctx.for_tab then
    require("coding_agents.profiles").set_pending_tab_launch(tab, profile_name, nil)
  end
  return cmd_string, env, profile_name
end

---A launch's process ended.
---@param session_id string|nil
---@param opts { tab: integer|nil, instance: table|nil, keep: boolean|nil }|nil
---       `keep`: it is about to be launched again (a restart), so an unused
---       session is not deleted from under the relaunch.
function M.ended(session_id, opts)
  opts = opts or {}
  if opts.tab and not opts.keep then
    tab_ids[opts.tab] = nil
  end
  local server = opts.instance and opts.instance.server
  if server and type(server.arm_tokenless) == "function" then
    server.arm_tokenless(false)
  end
  if session_id then
    local bridge = require("coding_agents.opencode.bridge")
    local entry = bridge.get(session_id)
    bridge.untrack(session_id)
    if entry and not opts.keep then
      pcall(function()
        require("coding_agents.opencode.mcp").released(entry.cwd)
      end)
    end
    if opts.keep then
      M._sessions.relaunching(session_id)
    else
      M._sessions.closed(session_id)
    end
  end
end

---Test/reload helper.
function M._reset()
  state.reset()
end

return M
