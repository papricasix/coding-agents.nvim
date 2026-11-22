---@brief [[
--- Google Antigravity CLI (`agy`) as the agent behind a launch, next to Claude
--- Code, OpenCode and Codex.
---
--- Antigravity runs as a standalone TUI per terminal. Unlike OpenCode (`ses_…`)
--- and Codex (UUIDv7), its conversation ids are version 4 UUIDs — the same shape
--- as Claude Code's — so `is_conversation_id` recognises them from live tracked
--- launches, pending pre-prompt agent ids (`agy_…`), and Antigravity's on-disk
--- state under `~/.gemini/antigravity-cli/`.
---
--- This module holds the configuration and the id/path facts every other part
--- needs.
---@brief ]]
---@module 'coding_agents.antigravity'

local M = {}

M.DEFAULTS = {
  cmd = "agy",
  model_timeout_ms = 15000,
}

M.EFFORTS = {
  low = true,
  medium = true,
  high = true,
  xhigh = true,
  max = true,
}

M.MODES = {
  ["accept-edits"] = true,
  auto = true,
  plan = true,
}

--- The mark an Antigravity conversation's row carries in the agents view,
--- unless a launch profile gives it its own.
M.MARK = "✦"

--- Name of the optional bundled Antigravity plugin (`agy plugin install`).
M.PLUGIN_NAME = "coding-agents"

--- Conversation ids known to belong to Antigravity in this Neovim (live
--- launches, title/hook updates, and store listings).
---@type table<string, boolean>
local known_ids = {}

-- `setup`, `config` (the `antigravity` block), `cmd_argv`, `available`, `_reset`.
require("coding_agents.backend.cli").install(M, {
  key = "antigravity",
  defaults = M.DEFAULTS,
  on_reset = function()
    known_ids = {}
  end,
})

--- Filesystem presence check seam for specs.
--- Uses only `uv.fs_stat` and must never fall back to `vim.fn.isdirectory`:
--- unit specs such as `tests/unit/session_state_spec.lua` stub
--- `vim.fn.isdirectory` to 1 globally, which would make every Claude UUIDv4
--- read as an Antigravity conversation.
---@param path string
---@return boolean
M._exists = function(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local uv = vim.uv or vim.loop
  if type(uv) == "table" and type(uv.fs_stat) == "function" then
    local ok, st = pcall(uv.fs_stat, path)
    return ok and st ~= nil
  end
  return false
end

---Where Antigravity CLI keeps its state: `~/.gemini/antigravity-cli` (1.5.13
---reads no variable that moves it). `$CODING_AGENTS_ANTIGRAVITY_HOME` is this
---plugin's own override, for checks that run against a scratch directory.
---Pure Lua when that, `HOME` or `USERPROFILE` is set, so it is safe in a fast
---event context (no `vim.fn.expand`).
---@return string
function M.home()
  local env = os.getenv("CODING_AGENTS_ANTIGRAVITY_HOME")
  if type(env) == "string" and env ~= "" then
    return (env:gsub("[/\\]+$", ""))
  end
  local home_dir = os.getenv("HOME") or os.getenv("USERPROFILE")
  if type(home_dir) == "string" and home_dir ~= "" then
    return (home_dir:gsub("[/\\]+$", "")) .. "/.gemini/antigravity-cli"
  end
  return (vim.fn.expand("~/.gemini/antigravity-cli"):gsub("[/\\]+$", ""))
end

---Whether `id` is a placeholder assigned to an Antigravity agent before its
---first prompt mints a UUID.
---@param id any
---@return boolean
function M.is_pending_id(id)
  return type(id) == "string" and id:match("^agy_[%w_%-]+$") ~= nil
end

---Whether `id` is a UUID of Antigravity's shape (non-v7 UUID; v7 belongs to
---Codex).
---@param id any
---@return boolean
function M.is_uuid(id)
  if type(id) ~= "string" then
    return false
  end
  if id:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-7%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") then
    return false
  end
  return id:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
end

---Record `id` as an Antigravity conversation in this Neovim.
---@param id string|nil
function M.remember_id(id)
  if type(id) == "string" and id ~= "" then
    known_ids[id] = true
  end
end

---Stop remembering `id` (e.g. after deletion).
---@param id string|nil
function M.forget_id(id)
  if type(id) == "string" then
    known_ids[id] = nil
  end
end

---Whether `id` has been recorded as Antigravity's in this Neovim.
---@param id any
---@return boolean
function M.is_known_id(id)
  return type(id) == "string" and known_ids[id] == true
end

---Path to a conversation's SQLite database.
---@param id string
---@return string
function M.db_path(id)
  return M.home() .. "/conversations/" .. id .. ".db"
end

---Path to a conversation's brain directory.
---@param id string
---@return string
function M.brain_dir(id)
  return M.home() .. "/brain/" .. id
end

---Path to the conversation summaries SQLite database.
---@return string
function M.summaries_db_path()
  return M.home() .. "/conversation_summaries.db"
end

---Best transcript path on disk for `id`: prefers `transcript_full.jsonl`
---(untruncated, unescaped tool args) and falls back to `transcript.jsonl`.
---@param id string
---@return string|nil
function M.transcript_path(id)
  if not M.is_uuid(id) then
    return nil
  end
  local logs = M.brain_dir(id) .. "/.system_generated/logs"
  local full = logs .. "/transcript_full.jsonl"
  if M._exists(full) then
    return full
  end
  local compact = logs .. "/transcript.jsonl"
  if M._exists(compact) then
    return compact
  end
  return nil
end

---Whether `id` has Antigravity state on disk (`conversations/<id>.db` or
---`brain/<id>`). Caches positive hits in `known_ids`.
---@param id any
---@return boolean
function M.conversation_exists(id)
  if not M.is_uuid(id) then
    return false
  end
  if M._exists(M.db_path(id)) or M._exists(M.brain_dir(id)) then
    known_ids[id] = true
    return true
  end
  return false
end

---Pure O(1) check (no filesystem I/O, no `vim.fn`, fast-context safe):
---whether `id` is a pending Antigravity placeholder or already known in this
---Neovim. Used by `backend.of(id)`.
---@param id any
---@return boolean
function M.is_known_or_pending(id)
  if type(id) ~= "string" or id == "" then
    return false
  end
  return M.is_pending_id(id) or known_ids[id] == true
end

---Whether `id` belongs to Antigravity: a pending placeholder, a tracked id, or
---a UUID present in Antigravity's local store.
---@param id any
---@return boolean
function M.is_conversation_id(id)
  if type(id) ~= "string" or id == "" then
    return false
  end
  return M.is_pending_id(id) or known_ids[id] == true or M.conversation_exists(id)
end

return M
