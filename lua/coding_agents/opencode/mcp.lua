---@brief [[
--- `open_files` for OpenCode: the model's way to open files in this Neovim.
---
--- A Claude launch is handed its tool server on the command line
--- (`open_files.mcp_config`). OpenCode's MCP servers belong to its shared
--- service instead, configured per directory, and nothing a launched TUI carries
--- reaches it. What does (2.0.30, read from the binary):
---
---   * `PUT /api/experimental/mcp/<name>?location[directory]=<dir>` with
---     `{ config }` adds a server to that directory's set at runtime, replacing
---     one of the same name. It is kept in memory only: a service restart, an
---     `opencode reload` and the location's eviction (an hour without activity)
---     drop it, so it is added again when the event stream reconnects, when a
---     location shuts down, and checked at every prompt.
---   * Remote servers speak Streamable HTTP only, so this is a small HTTP
---     endpoint of its own (`POST /mcp`, JSON answers, no SSE), not the
---     WebSocket server a Claude launch uses.
---   * Every `tools/call` names the session that made it in
---     `params._meta["ai.opencode/sessionID"]` — a subagent's own session for a
---     subagent — which the event bridge maps to the tab or agent it belongs to.
---     A call from a session this Neovim did not launch is refused.
---   * MCP tools sit behind OpenCode's "code mode" `execute` tool unless the
---     server says `codemode = false`.
---
--- Every session in the directory sees a server added there, so each Neovim
--- registers under a name of its own (`<server_name>-<8 hex>`), and the plugin's
--- sessions carry rules hiding every other Neovim's (`rules.for_tool`).
---@brief ]]
---@module 'coding_agents.opencode.mcp'

local logger = require("coding_agents.logger")

local mcp_http = require("coding_agents.mcp_http")

local M = {}

M.PATH = mcp_http.PATH
M.SESSION_META = mcp_http.SESSION_META
M.TOKEN_HEADER = mcp_http.TOKEN_HEADER
M.MAX_BODY = mcp_http.MAX_BODY

M._api = require("coding_agents.opencode.api")

local state = {
  --- [directory] = true once added there.
  registered = {},
}

function M.enabled()
  return mcp_http.enabled()
end

function M.server_name()
  return mcp_http.server_name()
end

---The permission action of this Neovim's tool (OpenCode names an MCP tool
---`<server>_<tool>`), and a pattern for every Neovim's.
---@return string own
---@return string any
function M.actions()
  local prefix = require("coding_agents.open_files").opts().server_name
  return M.server_name() .. "_open_files", prefix .. "-????????_open_files"
end

function M.handle_message(message)
  return mcp_http.handle_message(message)
end

function M.handle_http(req)
  return mcp_http.handle_http(req)
end

function M.start()
  return mcp_http.start()
end

function M.stop()
  return mcp_http.stop()
end

function M.service_config()
  return mcp_http.service_config()
end

---@param name string
---@return string
local function route(name)
  return "/api/experimental/mcp/" .. require("coding_agents.opencode.http").urlencode(name)
end

---Add this Neovim's server to a directory's set (replacing an older copy).
---@param dir string Canonical directory.
---@param cb fun(err: string|nil)|nil
function M.register(dir, cb)
  cb = cb or function() end
  if not M.enabled() or type(dir) ~= "string" or dir == "" then
    cb(nil)
    return
  end
  if not M.start() then
    cb("no endpoint")
    return
  end
  M._api.call("PUT", route(M.server_name()), {
    query = { ["location[directory]"] = dir },
    body = { config = M.service_config() },
  }, function(err)
    if err then
      logger.debug("opencode", "could not add the open_files server for " .. dir .. ":", err)
    else
      state.registered[dir] = true
    end
    cb(err)
  end)
end

---Add the server to a directory unless it is there and connected.
---@param dir string Canonical directory.
---@param cb fun(err: string|nil)|nil
function M.ensure_registered(dir, cb)
  cb = cb or function() end
  if not M.enabled() or type(dir) ~= "string" or dir == "" then
    cb(nil)
    return
  end
  M._api.call("GET", "/api/mcp", { query = { ["location[directory]"] = dir }, no_start = true }, function(err, data)
    if not err and type(data) == "table" then
      local name = M.server_name()
      for _, server in ipairs(data) do
        -- 2.0.30 answers `status = { status = "connected" }`.
        local status = type(server) == "table" and server.status or nil
        if type(status) == "table" then
          status = status.status
        end
        if type(server) == "table" and server.name == name and status == "connected" then
          state.registered[dir] = true
          cb(nil)
          return
        end
      end
    end
    M.register(dir, cb)
  end)
end

---The directories the plugin's sessions run in now.
---@return table<string, boolean>
local function live_dirs()
  local out = {}
  local bridge = require("coding_agents.opencode.bridge")
  for _, id in ipairs(bridge.roots()) do
    local entry = bridge.get(id)
    if entry and entry.cwd then
      out[require("coding_agents.opencode").canonical(entry.cwd)] = true
    end
  end
  return out
end

---The event stream (re)connected: the service may have restarted, and its
---runtime servers with it.
function M.resync()
  if not M.enabled() then
    return
  end
  for dir in pairs(live_dirs()) do
    M.ensure_registered(dir)
  end
end

---A location shut down (reload, eviction): its runtime servers went with it.
---Added again for a directory a launched session still runs in.
---@param location table|nil `{ directory }`
function M.location_shutdown(location)
  local dir = type(location) == "table" and location.directory or nil
  if type(dir) ~= "string" then
    return
  end
  state.registered[dir] = nil
  if live_dirs()[dir] then
    -- After the shutdown has finished, or the add lands on the dying location.
    vim.defer_fn(function()
      M.ensure_registered(dir)
    end, 1000)
  end
end

---A launched session started a turn: make sure the tool is there to call.
---@param cwd string|nil
function M.turn_started(cwd)
  if type(cwd) == "string" and M.enabled() then
    M.ensure_registered(require("coding_agents.opencode").canonical(cwd))
  end
end

---A launched session ended: when no other session of this Neovim runs in that
---directory, its server is taken off.
---@param cwd string|nil
function M.released(cwd)
  if type(cwd) ~= "string" then
    return
  end
  local dir = require("coding_agents.opencode").canonical(cwd)
  if not state.registered[dir] or live_dirs()[dir] then
    return
  end
  state.registered[dir] = nil
  M._api.call(
    "DELETE",
    route(M.server_name()),
    { query = { ["location[directory]"] = dir }, no_start = true },
    function() end
  )
end

---Neovim is exiting: take every registration off. Waited for briefly, since
---the process is about to end; one left behind only reads `failed` in OpenCode
---until its location is rebuilt.
---@param wait_ms integer|nil
function M.shutdown(wait_ms)
  local pending = 0
  for dir in pairs(state.registered) do
    pending = pending + 1
    local ok = pcall(M._api.call, "DELETE", route(M.server_name()), {
      query = { ["location[directory]"] = dir },
      no_start = true,
      timeout_ms = wait_ms or 300,
    }, function()
      pending = pending - 1
    end)
    if not ok then
      pending = pending - 1
    end
  end
  state.registered = {}
  if pending > 0 then
    vim.wait(wait_ms or 300, function()
      return pending <= 0
    end, 10)
  end
  M.stop()
end

---Registered directories (specs, health).
---@return table<string, boolean>
function M._registered()
  return state.registered
end

---Test helper: the endpoint's token.
---@return string|nil
function M._token()
  return mcp_http._token()
end

--- Specs set a port and token without a socket.
M._state = mcp_http._state

---Test/reload helper.
function M._reset()
  M.stop()
  state.registered = {}
  mcp_http._reset()
end

return M
