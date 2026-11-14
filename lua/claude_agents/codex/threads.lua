---@brief [[
--- Codex threads the plugin creates, forks and cleans up, on its own server.
---
--- Codex picks a thread's id itself, so a launch creates its thread before the
--- TUI starts and hands the TUI that id (`codex resume <id>`). A thread is only
--- resumable once it is on disk, and `thread/start` alone writes nothing (the
--- TUI's resume then fails with "no rollout found"), so a new thread is
--- persisted at once:
---   * a named one (an agent the user named) with `thread/name/set`, which also
---     names it;
---   * an unnamed one with `thread/section/move { sectionId = null }`, which
---     changes nothing about it and leaves Codex to title it after the first
---     prompt, as it titles any thread.
--- The server decides the rest as for any new thread in that directory: the
--- user's config, and the project's trust (workspace-write when trusted,
--- read-only when not).
---@brief ]]
---@module 'claude_agents.codex.threads'

local logger = require("claude_agents.logger")

local M = {}

M._server = function()
  return require("claude_agents.codex.server")
end

--- JSON `null` (`vim.NIL`): a key sent with no value.
local function null()
  return vim.NIL
end

--- Threads this Neovim created, by id. One closed before anything was said in it
--- is deleted again.
---@type table<string, boolean>
local created = {}

---@class ClaudeCodeCodexNewThread
---@field cwd string
---@field name string|nil Names the thread (an agent the user named).
---@field model string|nil The model it runs, from a launch profile or the model picker.

---Create a thread and persist it, waiting for the server. Main loop only.
---@param opts ClaudeCodeCodexNewThread
---@return string|nil err
---@return string|nil id
function M.create_sync(opts)
  local server = M._server()
  local params = { cwd = require("claude_agents.utils").realpath(opts.cwd) }
  if type(opts.model) == "string" and opts.model ~= "" then
    params.model = opts.model
  end
  local err, result = server.request_sync("thread/start", params)
  local id = type(result) == "table" and type(result.thread) == "table" and result.thread.id or nil
  if err or type(id) ~= "string" then
    return "could not start a Codex thread: " .. tostring(err or "no thread in the answer"), nil
  end
  local persist_err
  if type(opts.name) == "string" and opts.name ~= "" then
    persist_err = server.request_sync("thread/name/set", { threadId = id, name = opts.name })
  else
    persist_err = server.request_sync("thread/section/move", { threadId = id, sectionId = null() })
  end
  if persist_err then
    return "could not save the new Codex thread: " .. tostring(persist_err), nil
  end
  created[id] = true
  return nil, id
end

---Fork a thread into a new one (the agents view's fork mode), waiting.
---@param id string
---@return string|nil err
---@return string|nil new_id
function M.fork_sync(id)
  local err, result = M._server().request_sync("thread/fork", { threadId = id, excludeTurns = true })
  local new_id = type(result) == "table" and type(result.thread) == "table" and result.thread.id or nil
  if err or type(new_id) ~= "string" then
    return "could not fork the Codex thread: " .. tostring(err or "no thread in the answer"), nil
  end
  return nil, new_id
end

---Whether a thread can be resumed: Codex wrote its rollout file.
---@param id string
---@return boolean
function M.exists(id)
  return require("claude_agents.codex").rollout_path(id) ~= nil
end

---A launched thread's terminal closed: if this Neovim created it and nothing
---was ever said in it, it goes.
---@param id string
function M.closed(id)
  if not created[id] then
    return
  end
  local server = M._server()
  if not server.is_ready() then
    return
  end
  server.request("thread/read", { threadId = id }, function(err, result)
    local thread = type(result) == "table" and result.thread or nil
    if err or type(thread) ~= "table" then
      return
    end
    if type(thread.preview) == "string" and thread.preview ~= "" then
      created[id] = nil
      return
    end
    server.request("thread/delete", { threadId = id }, function(del_err)
      if not del_err then
        created[id] = nil
        logger.debug("codex", "deleted unused thread", id)
      end
    end)
  end)
end

---@param id string
---@return boolean
function M.created_here(id)
  return created[id] == true
end

---Test/reload helper.
function M._reset()
  created = {}
end

return M
