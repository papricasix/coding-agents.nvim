---@brief [[
--- A WebSocket client on `vim.loop`, for the plugin's own Codex app-server.
---
--- The app-server listens on a unix socket and speaks WebSocket over it: an HTTP
--- upgrade on `/`, then one JSON-RPC message per text frame (Codex 0.169.0).
--- `codex app-server proxy` relays raw bytes without removing the WebSocket
--- layer (a JSONL write into it breaks the pipe), so the client speaks masked
--- frames itself, reusing the server side's (`server/frame.lua`). Pure Lua for
--- the reason the rest of the plugin's networking is: nothing to install.
---
--- Callbacks run on the main loop.
---@brief ]]
---@module 'claude_agents.codex.ws'

local frame = require("claude_agents.server.frame")
local utils = require("claude_agents.server.utils")

local M = {}

local function uv()
  return vim.uv or vim.loop
end

--- Bytes of an upgrade response worth waiting for before calling it broken.
local MAX_HEAD = 16 * 1024

--------------------------------------------------------------------------------
-- Pure helpers (no I/O)
--------------------------------------------------------------------------------

---The upgrade request a client opens with.
---@param key string The base64 `Sec-WebSocket-Key`.
---@return string
function M.handshake_request(key)
  return table.concat({
    "GET / HTTP/1.1",
    "Host: localhost",
    "Upgrade: websocket",
    "Connection: Upgrade",
    "Sec-WebSocket-Key: " .. key,
    "Sec-WebSocket-Version: 13",
    "",
    "",
  }, "\r\n")
end

---Whether an upgrade response accepts the request made with `key`.
---@param head string The response up to (not including) the blank line.
---@param key string
---@return boolean ok
---@return string|nil err
function M.check_handshake(head, key)
  local status = head:match("^HTTP/1%.1 (%d%d%d)")
  if status ~= "101" then
    return false, "the server refused the upgrade: " .. (head:match("^[^\r\n]*") or "?")
  end
  local headers = utils.parse_http_headers(head)
  local accept = headers["sec-websocket-accept"]
  if accept ~= utils.generate_accept_key(key) then
    return false, "the server's Sec-WebSocket-Accept does not match"
  end
  return true, nil
end

---A decoder for the server's side of a connection: feed it bytes as they
---arrive; it calls `on_text` with each whole text message (fragments joined),
---`on_ping` with a ping's payload, and `on_close` once, with the status code
---and reason, for a close frame or a protocol error.
---@param on_text fun(text: string)
---@param on_ping fun(payload: string)
---@param on_close fun(code: integer|nil, reason: string|nil)
---@return fun(chunk: string)
function M.decoder(on_text, on_ping, on_close)
  local buffer = ""
  local parts = nil
  local closed = false
  return function(chunk)
    if closed then
      return
    end
    buffer = buffer .. chunk
    while not closed do
      local parsed, used, err_code = frame.parse_frame(buffer)
      if not parsed then
        if err_code then
          closed = true
          on_close(err_code, "protocol error")
        end
        return
      end
      buffer = buffer:sub(used + 1)
      local op = parsed.opcode
      if op == frame.OPCODE.TEXT or op == frame.OPCODE.BINARY then
        if parsed.fin then
          on_text(parsed.payload)
        else
          parts = { parsed.payload }
        end
      elseif op == frame.OPCODE.CONTINUATION then
        if parts then
          parts[#parts + 1] = parsed.payload
          if parsed.fin then
            local text = table.concat(parts)
            parts = nil
            on_text(text)
          end
        end
      elseif op == frame.OPCODE.PING then
        on_ping(parsed.payload)
      elseif op == frame.OPCODE.CLOSE then
        closed = true
        local code = #parsed.payload >= 2 and utils.bytes_to_uint16(parsed.payload:sub(1, 2)) or nil
        on_close(code, #parsed.payload > 2 and parsed.payload:sub(3) or nil)
      end
    end
  end
end

--------------------------------------------------------------------------------
-- The connection
--------------------------------------------------------------------------------

---Open a stream to a unix socket. A seam for specs.
---@param path string
---@param cb fun(err: string|nil, pipe: table|nil)
M._connect = function(path, cb)
  local pipe = uv().new_pipe(false)
  pipe:connect(path, function(err)
    if err then
      pcall(function()
        pipe:close()
      end)
      cb(tostring(err), nil)
      return
    end
    cb(nil, pipe)
  end)
end

---@class ClaudeCodeCodexSocket
---@field send fun(text: string): boolean
---@field close fun()
---@field is_open fun(): boolean

---@class ClaudeCodeCodexSocketHandlers
---@field on_open fun(sock: ClaudeCodeCodexSocket)|nil
---@field on_message fun(text: string)
---@field on_close fun(reason: string)

---Connect to a WebSocket served on a unix socket.
---@param path string
---@param handlers ClaudeCodeCodexSocketHandlers
function M.connect(path, handlers)
  local pipe = nil
  local open = false
  local finished = false
  local key = utils.generate_websocket_key()

  local function finish(reason)
    if finished then
      return
    end
    finished = true
    open = false
    if pipe then
      pcall(function()
        pipe:read_stop()
      end)
      pcall(function()
        if not pipe:is_closing() then
          pipe:close()
        end
      end)
    end
    vim.schedule(function()
      handlers.on_close(reason)
    end)
  end

  local function write(data)
    if not pipe or finished then
      return false
    end
    local ok = pcall(function()
      pipe:write(data)
    end)
    return ok
  end

  ---@type ClaudeCodeCodexSocket
  local sock = {
    send = function(text)
      if not open then
        return false
      end
      return write(frame.create_frame(frame.OPCODE.TEXT, text, true, true))
    end,
    close = function()
      if open then
        write(frame.create_frame(frame.OPCODE.CLOSE, utils.uint16_to_bytes(1000), true, true))
      end
      finish("closed")
    end,
    is_open = function()
      return open
    end,
  }

  local decode = M.decoder(function(text)
    vim.schedule(function()
      if not finished then
        handlers.on_message(text)
      end
    end)
  end, function(payload)
    write(frame.create_frame(frame.OPCODE.PONG, payload, true, true))
  end, function(code, reason)
    if code and code ~= 1002 and code ~= 1007 and code ~= 1009 then
      write(frame.create_frame(frame.OPCODE.CLOSE, utils.uint16_to_bytes(code), true, true))
    end
    finish(
      "the server closed the connection"
        .. (code and (" (" .. code .. (reason and (", " .. reason) or "") .. ")") or "")
    )
  end)

  M._connect(path, function(err, stream)
    if finished then
      if stream then
        pcall(function()
          stream:close()
        end)
      end
      return
    end
    if err or not stream then
      finish("could not connect to " .. path .. ": " .. tostring(err))
      return
    end
    pipe = stream
    local head = ""
    stream:read_start(function(read_err, chunk)
      if read_err then
        finish("read failed: " .. tostring(read_err))
        return
      end
      if chunk == nil then
        finish("the server closed the connection")
        return
      end
      if open then
        decode(chunk)
        return
      end
      head = head .. chunk
      local stop = head:find("\r\n\r\n", 1, true)
      if not stop then
        if #head > MAX_HEAD then
          finish("no upgrade response")
        end
        return
      end
      local ok, why = M.check_handshake(head:sub(1, stop - 1), key)
      if not ok then
        finish(why)
        return
      end
      open = true
      local rest = head:sub(stop + 4)
      head = ""
      if handlers.on_open then
        vim.schedule(function()
          if not finished then
            handlers.on_open(sock)
          end
        end)
      end
      if rest ~= "" then
        decode(rest)
      end
    end)
    write(M.handshake_request(key))
  end)

  return sock
end

return M
