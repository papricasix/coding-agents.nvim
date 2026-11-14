---@brief [[
--- JSON-RPC 2.0 as Codex's app-server speaks it: requests with ids, answered
--- by `result` or `error`; notifications (`method`, no id) from the server; and
--- server requests (`method` and an id), which the server waits on.
---
--- Pure: it is handed a `send` function and fed each message the connection
--- receives (`receive`), so the transport stays in `codex/ws.lua` and specs can
--- drive it line by line.
---
--- A server request no handler claims is left unanswered: approvals are the
--- TUI's to answer (the server sends them to every client of the thread, and
--- `serverRequest/resolved` follows whoever answers).
---@brief ]]
---@module 'claude_agents.codex.rpc'

local M = {}

---The keys of a table of listeners, in the order they were added.
---@param tbl table<integer, any>
---@return integer[]
local function sorted_keys(tbl)
  local keys = {}
  for key in pairs(tbl) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  return keys
end

---@class ClaudeCodeCodexRpc
---@field send fun(text: string): boolean
---@field next_id integer
---@field pending table<integer, { cb: fun(err: string|nil, result: any), timer: any }>
---@field listeners table<integer, fun(method: string, params: table, request_id: any)>
---@field next_listener integer
local Rpc = {}
Rpc.__index = Rpc

---@param send fun(text: string): boolean
---@return ClaudeCodeCodexRpc
function M.new(send)
  return setmetatable({ send = send, next_id = 1, pending = {}, listeners = {}, next_listener = 1 }, Rpc)
end

---Stop and close a request's timer, unless it already fired (`vim.defer_fn`
---closes its own once it runs).
---@param timer any
local function cancel(timer)
  if not timer then
    return
  end
  pcall(function()
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
  end)
end

---An empty JSON object (`{}`, where an empty Lua table would encode as `[]`).
---@return table
local function empty_object()
  return vim.empty_dict and vim.empty_dict() or {}
end

local function decode(text)
  local ok, value = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  if ok and type(value) == "table" then
    return value
  end
  return nil
end

---An error object as one line.
---@param err any
---@return string
local function error_text(err)
  if type(err) ~= "table" then
    return tostring(err)
  end
  local message = type(err.message) == "string" and err.message or vim.inspect(err)
  return err.code and (message .. " (" .. tostring(err.code) .. ")") or message
end

---Send a request; `cb(err, result)` runs once, on the answer, on a failed send,
---after `timeout_ms`, or when the connection goes (`fail_all`).
---@param method string
---@param params table|nil
---@param cb fun(err: string|nil, result: any)|nil
---@param timeout_ms integer|nil
---@return integer|nil id
function Rpc:request(method, params, cb, timeout_ms)
  local id = self.next_id
  self.next_id = id + 1
  local entry = { cb = cb or function() end }
  self.pending[id] = entry
  local body =
    vim.json.encode({ id = id, method = method, params = params and next(params) and params or empty_object() })
  if not self.send(body) then
    self.pending[id] = nil
    entry.cb("not connected to the Codex server", nil)
    return nil
  end
  if timeout_ms and timeout_ms > 0 then
    entry.timer = vim.defer_fn(function()
      if self.pending[id] == entry then
        self.pending[id] = nil
        entry.cb(method .. " timed out after " .. timeout_ms .. " ms", nil)
      end
    end, timeout_ms)
  end
  return id
end

---Send a notification (no answer).
---@param method string
---@param params table|nil
---@return boolean sent
function Rpc:notify(method, params)
  local message = { method = method }
  if params ~= nil then
    message.params = next(params) and params or empty_object()
  end
  return self.send(vim.json.encode(message))
end

---Answer a server request.
---@param id any The request's id, as the server sent it.
---@param result any
function Rpc:respond(id, result)
  self.send(vim.json.encode({ id = id, result = result == nil and empty_object() or result }))
end

---Hear every notification and server request: `fn(method, params, request_id)`,
---`request_id` set for a server request. Returns the function that stops it.
---@param fn fun(method: string, params: table, request_id: any)
---@return fun()
function Rpc:listen(fn)
  local key = self.next_listener
  self.next_listener = key + 1
  self.listeners[key] = fn
  return function()
    self.listeners[key] = nil
  end
end

---Handle one message the connection received.
---@param text string
function Rpc:receive(text)
  local message = decode(text)
  if not message then
    return
  end
  if message.method == nil then
    local entry = message.id ~= nil and self.pending[message.id] or nil
    if not entry then
      return
    end
    self.pending[message.id] = nil
    cancel(entry.timer)
    if message.error ~= nil then
      entry.cb(error_text(message.error), nil)
    else
      entry.cb(nil, message.result)
    end
    return
  end
  local params = type(message.params) == "table" and message.params or {}
  local keys = sorted_keys(self.listeners)
  for _, key in ipairs(keys) do
    local fn = self.listeners[key]
    if fn then
      local ok, err = pcall(fn, message.method, params, message.id)
      if not ok then
        require("claude_agents.logger").debug(
          "codex",
          "a listener failed on " .. message.method .. ": " .. tostring(err)
        )
      end
    end
  end
end

---Fail every request still waiting (the connection went).
---@param reason string
function Rpc:fail_all(reason)
  local pending = self.pending
  self.pending = {}
  for _, entry in pairs(pending) do
    cancel(entry.timer)
    pcall(entry.cb, reason, nil)
  end
end

return M
