---@brief [[
--- Which CLI a launch runs: Claude Code, OpenCode or Codex.
---
--- In order, the first that says:
---   1. the launch profile asked for (`ga`/`gi`, `:ClaudeCodeProfile`,
---      `:ClaudeCodeAgentNew <profile>`) — its `backend`;
---   2. the conversation the launch resumes — a command line naming one, or the
---      id an agent is launched with — since a conversation only continues in
---      the CLI that holds it (`of`);
---   3. for a tab's own terminal, the conversation session persistence has for
---      that tab;
---   4. `profiles.default`, when set;
---   5. the `backend` option.
---@brief ]]
---@module 'claude_agents.backend'

local utils = require("claude_agents.utils")

local M = {}

---@alias ClaudeCodeBackend "claude"|"opencode"|"codex"|"antigravity"

--- Every backend, and what it is called in messages.
M.LABELS = { claude = "Claude", opencode = "OpenCode", codex = "Codex", antigravity = "Antigravity" }

---@type ClaudeCodeBackend
local default_backend = "claude"

---@param full_config table|nil The full plugin config.
function M.setup(full_config)
  local wanted = type(full_config) == "table" and full_config.backend or nil
  default_backend = M.LABELS[wanted] and wanted or "claude"
end

---The backend plain launches use (the `backend` option).
---@return ClaudeCodeBackend
function M.default()
  return default_backend
end

---The backend a conversation id belongs to: `ses_…` is OpenCode's, a version 7
---UUID Codex's, a pending or already-known Antigravity id Antigravity's, any
---other UUID Claude's. Pure (no filesystem I/O, no `vim.fn`, fast-context safe).
---@param id string|nil
---@return ClaudeCodeBackend|nil
function M.of(id)
  if type(id) ~= "string" then
    return nil
  end
  if require("claude_agents.opencode").is_session_id(id) then
    return "opencode"
  end
  if require("claude_agents.codex").is_thread_id(id) then
    return "codex"
  end
  if require("claude_agents.antigravity").is_known_or_pending(id) then
    return "antigravity"
  end
  if id:match("^%x+%-%x+%-%x+%-%x+%-%x+$") then
    return "claude"
  end
  return nil
end

---@class ClaudeCodeBackendQuery
---@field profile string|table|nil
---@field cmd_args string|nil
---@field session_id string|nil
---@field tab integer|nil A tab's own launch: the tab.
---@field cwd string|nil

---@param query ClaudeCodeBackendQuery
---@return ClaudeCodeBackend
function M.resolve(query)
  query = query or {}
  local profiles = require("claude_agents.profiles")

  if query.profile ~= nil then
    local profile = profiles.get(query.profile)
    if profile then
      return profiles.backend(profile)
    end
  end

  local session_id = query.session_id
  local argv_backend = nil
  if not session_id and type(query.cmd_args) == "string" and query.cmd_args ~= "" then
    local words = utils.shell_split(query.cmd_args)
    session_id, argv_backend = profiles.session_of_argv(words)
  end
  local named = argv_backend or M.of(session_id)
  if named == "claude" and session_id and require("claude_agents.antigravity").is_conversation_id(session_id) then
    named = "antigravity"
  end
  if named then
    return named
  end

  if query.tab then
    local ok, session_state = pcall(require, "claude_agents.session_state")
    if ok and session_state.is_enabled() and not session_state.is_disowned(query.tab) then
      local record = session_state.get(query.tab)
      local recorded = record and M.of(record.session_id)
      if
        recorded == "claude"
        and record
        and record.session_id
        and require("claude_agents.antigravity").is_conversation_id(record.session_id)
      then
        recorded = "antigravity"
      end
      if recorded then
        return recorded
      end
    end
  end

  local default = profiles.default()
  if default then
    return profiles.backend(default)
  end
  return default_backend
end

---The name a backend goes by in messages.
---@param backend string|nil
---@return string
function M.label(backend)
  return M.LABELS[backend] or M.LABELS.claude
end

---Test/reload helper.
function M._reset()
  default_backend = "claude"
end

return M
