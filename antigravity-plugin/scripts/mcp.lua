-- Stdio MCP bridge for Antigravity CLI -> claude-agents.nvim Streamable HTTP /mcp.
--
-- When Antigravity is started outside Neovim (`CODING_AGENTS_ANTIGRAVITY_MCP_URL`
-- unset), this server advertises zero tools so standalone sessions stay clean.
-- When started by Neovim, it forwards JSON-RPC requests over loopback HTTP POST
-- with `x-claude-code-ide-authorization` and attaches `coding_agents/launch_id`
-- alongside Antigravity's `_meta["antigravity.google/*"]` attribution keys.

local uv = vim.uv or vim.loop
local mcp_url = os.getenv("CODING_AGENTS_ANTIGRAVITY_MCP_URL") or ""
local mcp_token = os.getenv("CODING_AGENTS_ANTIGRAVITY_MCP_TOKEN") or ""
local launch_id = os.getenv("CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID") or ""

local host, port, path = mcp_url:match("^http://([^:/]+):(%d+)(/.*)$")
port = tonumber(port)

local function send(obj)
  io.write(vim.json.encode(obj) .. "\n")
  io.flush()
end

local function forward_http(payload)
  if not host or not port or not path then
    return nil, "not connected to Neovim"
  end
  local sock = uv.new_tcp()
  local done, response, err_msg = false, "", nil
  sock:connect(host, port, function(conn_err)
    if conn_err then
      err_msg = conn_err
      done = true
      return
    end
    local req = table.concat({
      "POST " .. path .. " HTTP/1.1",
      "Host: " .. host .. ":" .. tostring(port),
      "Content-Type: application/json",
      "Accept: application/json",
      "x-claude-code-ide-authorization: " .. mcp_token,
      "Content-Length: " .. tostring(#payload),
      "Connection: close",
      "",
      payload,
    }, "\r\n")
    sock:write(req, function(write_err)
      if write_err then
        err_msg = write_err
        done = true
        return
      end
      sock:read_start(function(read_err, chunk)
        if read_err then
          err_msg = read_err
          done = true
          return
        end
        if chunk then
          response = response .. chunk
        else
          done = true
        end
      end)
    end)
  end)

  vim.wait(10000, function()
    return done
  end, 10)
  pcall(function()
    if not sock:is_closing() then
      sock:close()
    end
  end)

  if err_msg then
    return nil, err_msg
  end
  local sep = response:find("\r\n\r\n", 1, true)
  if not sep then
    return nil, "invalid HTTP response"
  end
  local body = response:sub(sep + 4)
  if body == "" then
    return nil, nil
  end
  local ok, decoded = pcall(vim.json.decode, body)
  if not ok or type(decoded) ~= "table" then
    return nil, "invalid JSON response"
  end
  return decoded, nil
end

while true do
  local line = io.read("*l")
  if not line then
    break
  end
  local trimmed = line:match("^%s*(.-)%s*$")
  if trimmed ~= "" then
    local ok, msg = pcall(vim.json.decode, trimmed)
    if ok and type(msg) == "table" then
      local id = msg.id
      local method = msg.method
      if method == "server/discover" then
        if id ~= nil then
          send({ jsonrpc = "2.0", id = id, result = {} })
        end
      elseif not host then
        -- Standalone agy outside Neovim: expose zero tools cleanly.
        if method == "initialize" and id ~= nil then
          send({
            jsonrpc = "2.0",
            id = id,
            result = {
              protocolVersion = type(msg.params) == "table" and msg.params.protocolVersion or "2024-11-05",
              capabilities = { tools = { listChanged = false } },
              serverInfo = { name = "claudecode-neovim", version = "1.0.0" },
            },
          })
        elseif method == "tools/list" and id ~= nil then
          send({ jsonrpc = "2.0", id = id, result = { tools = {} } })
        elseif id ~= nil then
          send({ jsonrpc = "2.0", id = id, result = {} })
        end
      else
        if method == "tools/call" and type(msg.params) == "table" and launch_id ~= "" then
          msg.params._meta = type(msg.params._meta) == "table" and msg.params._meta or {}
          msg.params._meta["coding_agents/launch_id"] = launch_id
        end
        local reply, ferr = forward_http(vim.json.encode(msg))
        if id ~= nil then
          if reply then
            reply.id = id
            send(reply)
          elseif ferr then
            send({
              jsonrpc = "2.0",
              id = id,
              error = { code = -32603, message = "Neovim MCP bridge: " .. tostring(ferr) },
            })
          else
            send({ jsonrpc = "2.0", id = id, result = {} })
          end
        end
      end
    end
  end
end
