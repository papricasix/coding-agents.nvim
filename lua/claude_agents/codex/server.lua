---@brief [[
--- The plugin's own Codex app-server: one per Neovim, started when something
--- first needs it, and the one connection the plugin keeps to it.
---
--- Every Codex TUI the plugin launches runs against this server
--- (`codex resume <id> --remote unix://<socket>`), so the plugin is a client of
--- the same server as the TUIs it starts: it creates their threads, hears every
--- turn and item, and reads what it needs. A server of our own rather than
--- Codex's shared daemon, because the daemon refuses a TUI any per-launch
--- setting: one `-c` and the TUI runs an embedded server nobody can watch.
--- Threads still live under the user's `CODEX_HOME`, which the server inherits
--- with the rest of Neovim's environment.
---
--- `ensure` starts it and waits for the connection; `request` sends one JSON-RPC
--- request (starting it first when needed); `listen` hears every notification
--- and server request, plus two of the plugin's own: `claude_agents/connected`
--- after each (re)connection and `claude_agents/closed` when it goes.
---@brief ]]
---@module 'claude_agents.codex.server'

local logger = require("claude_agents.logger")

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

local function uv()
  return vim.uv or vim.loop
end

local function codex()
  return require("claude_agents.codex")
end

--- What the plugin's connection is told it need not hear: streamed text and
--- output, a frame per token. The plugin reads whole items.
M.OPT_OUT = {
  "item/agentMessage/delta",
  "item/plan/delta",
  "item/reasoning/summaryTextDelta",
  "item/reasoning/summaryPartAdded",
  "item/reasoning/textDelta",
  "item/fileChange/outputDelta",
  "item/fileChange/patchUpdated",
  "command/exec/outputDelta",
  "process/outputDelta",
  "fuzzyFileSearch/sessionUpdated",
  "fuzzyFileSearch/sessionCompleted",
  "thread/realtime/transcript/delta",
  "thread/realtime/item/transcript/delta",
  "thread/realtime/outputAudio/delta",
}

--- Synthetic notifications for listeners.
M.CONNECTED = "claude_agents/connected"
M.CLOSED = "claude_agents/closed"

--- How often the socket is looked for while the server starts (ms).
local POLL_MS = 50

---@class ClaudeCodeCodexServerState
---@field status "stopped"|"starting"|"ready"
---@field job integer|nil
---@field rpc ClaudeCodeCodexRpc|nil
---@field sock ClaudeCodeCodexSocket|nil
---@field waiters fun(err: string|nil, rpc: ClaudeCodeCodexRpc|nil)[]
---@field err string|nil Why the last start failed.
---@field stderr string[] The server's last lines on stderr.
---@field generation integer Bumped by every start, so a stale callback can tell.
---@field stop_startup fun()|nil Cancels the connection/initialization deadline.

---@type ClaudeCodeCodexServerState
local state = { status = "stopped", waiters = {}, stderr = {}, generation = 0 }
local shutting_down = false

---@type table<integer, fun(method: string, params: table, request_id: any)>
local listeners = {}
local next_listener = 1

--- Extra `-c` overrides and environment for the server, from the features that
--- need it there (the open-files MCP server): `fn() -> { args = string[], env = table }`.
---@type fun(): { args: string[]|nil, env: table<string, string>|nil }|nil[]
local contributions = {}

--------------------------------------------------------------------------------
-- Seams
--------------------------------------------------------------------------------

M._spawn = function(argv, opts)
  return vim.fn.jobstart(argv, opts)
end

M._now = function()
  return uv().now()
end

M._stop_job = function(job)
  pcall(vim.fn.jobstop, job)
end

M._wait_job = function(job)
  -- Keep the event loop alive for jobstop's SIGTERM -> SIGKILL escalation.
  -- jobwait also drains on_exit; it returns immediately for an exited job.
  pcall(vim.fn.jobwait, { job }, 3000)
end

M._exists = function(path)
  -- Follows the symlink Codex puts at the path (into a short /tmp path).
  return uv().fs_stat(path) ~= nil
end

M._remove = function(path)
  pcall(os.remove, path)
end

---Call `fn` every `ms` on the main loop until the returned function is called.
---@param ms integer
---@param fn fun()
---@return fun() stop
M._every = function(ms, fn)
  local timer = uv().new_timer()
  local stopped = false
  local function stop()
    if stopped then
      return
    end
    stopped = true
    pcall(function()
      timer:stop()
      timer:close()
    end)
  end
  timer:start(ms, ms, function()
    vim.schedule(function()
      if not stopped then
        fn()
      end
    end)
  end)
  return stop
end

M._ws = function()
  return require("claude_agents.codex.ws")
end

M._rpc = function()
  return require("claude_agents.codex.rpc")
end

M._version = function()
  local ok, version = pcall(function()
    return require("claude_agents").version:string()
  end)
  return ok and type(version) == "string" and version or "0"
end

--------------------------------------------------------------------------------
-- Pure parts
--------------------------------------------------------------------------------

---Where this Neovim's server listens. Codex makes the path a symlink into a
---short directory of its own, so the path itself may be long.
---@return string
function M.socket_path()
  local dir
  local ok, run = pcall(vim.fn.stdpath, "run")
  if ok and type(run) == "string" and run ~= "" then
    dir = run
  else
    dir = vim.fn.fnamemodify(vim.fn.tempname(), ":h")
  end
  return ("%s/claude_agents-codex-%d.sock"):format(dir, vim.fn.getpid())
end

---Add `-c` overrides and environment the server needs for a feature. Applies
---from the next start.
---@param fn fun(): { args: string[]|nil, env: table<string, string>|nil }|nil
function M.contribute(fn)
  contributions[#contributions + 1] = fn
end

---@param into any[]
---@param items any[]|nil
local function append(into, items)
  for _, item in ipairs(items or {}) do
    into[#into + 1] = item
  end
end

---The command that starts the server, and its extra environment.
---@param path string The socket.
---@return string[] argv
---@return table<string, string> env
function M.command(path)
  local argv = vim.deepcopy(codex().cmd_argv())
  append(argv, { "app-server", "--listen", "unix://" .. path })
  local env = {}
  for _, fn in ipairs(contributions) do
    local ok, part = pcall(fn)
    if ok and type(part) == "table" then
      append(argv, part.args)
      for key, value in pairs(part.env or {}) do
        env[key] = value
      end
    end
  end
  return argv, env
end

---The `initialize` request's params.
---@return table
function M.initialize_params()
  return {
    clientInfo = { name = "claude_agents", title = "claude-agents.nvim", version = M._version() },
    capabilities = { experimentalApi = true, optOutNotificationMethods = M.OPT_OUT },
  }
end

--------------------------------------------------------------------------------
-- Lifecycle
--------------------------------------------------------------------------------

local function emit(method, params, request_id)
  local keys = sorted_keys(listeners)
  for _, key in ipairs(keys) do
    local fn = listeners[key]
    if fn then
      local ok, err = pcall(fn, method, params or {}, request_id)
      if not ok then
        logger.debug("codex", "a listener failed on " .. tostring(method) .. ": " .. tostring(err))
      end
    end
  end
end

local function settle(err)
  local waiters = state.waiters
  state.waiters = {}
  for _, cb in ipairs(waiters) do
    pcall(cb, err, not err and state.rpc or nil)
  end
end

local function stop_startup()
  if state.stop_startup then
    state.stop_startup()
    state.stop_startup = nil
  end
end

---Everything about the running server goes; waiters and requests fail.
---@param reason string
---@param stop_job boolean
local function teardown(reason, stop_job)
  local was = state.status
  local job, sock, rpc = state.job, state.sock, state.rpc
  state.status = "stopped"
  state.job, state.sock, state.rpc = nil, nil, nil
  state.generation = state.generation + 1
  stop_startup()
  if sock then
    pcall(sock.close)
  end
  if stop_job and job then
    M._stop_job(job)
  end
  if rpc then
    rpc:fail_all(reason)
  end
  if was == "starting" then
    state.err = reason
    settle(reason)
  elseif was == "ready" then
    logger.debug("codex", "the Codex server went: " .. reason)
    emit(M.CLOSED, { reason = reason })
  end
end

local function last_stderr()
  local lines = {}
  for i = math.max(1, #state.stderr - 2), #state.stderr do
    lines[#lines + 1] = state.stderr[i]
  end
  return table.concat(lines, " | ")
end

---Connect to a server whose socket exists, and introduce ourselves.
---@param path string
---@param generation integer
local function connect(path, generation)
  local rpc_mod = M._rpc()
  local rpc
  local sock = M._ws().connect(path, {
    on_open = function(sock)
      if generation ~= state.generation then
        sock.close()
        return
      end
      rpc:request("initialize", M.initialize_params(), function(err)
        if generation ~= state.generation then
          return
        end
        if err then
          teardown("the Codex server refused to start a session: " .. err, true)
          return
        end
        rpc:notify("initialized")
        stop_startup()
        state.status = "ready"
        state.err = nil
        settle(nil)
        emit(M.CONNECTED, {})
      end, codex().config().server_timeout_ms)
    end,
    on_message = function(text)
      if generation == state.generation and rpc then
        rpc:receive(text)
      end
    end,
    on_close = function(reason)
      if generation == state.generation then
        teardown(reason, true)
      end
    end,
  })
  rpc = rpc_mod.new(function(text)
    return sock.send(text)
  end)
  rpc:listen(function(method, params, request_id)
    emit(method, params, request_id)
  end)
  state.sock, state.rpc = sock, rpc
end

---Start the server: spawn it, wait for its socket, connect.
local function start()
  state.status = "starting"
  state.err = nil
  state.stderr = {}
  state.generation = state.generation + 1
  local generation = state.generation
  local path = M.socket_path()
  M._remove(path)
  local argv, env = M.command(path)
  local ok, job = pcall(M._spawn, argv, {
    env = next(env) and env or nil,
    on_stderr = function(_, data)
      for _, line in ipairs(data or {}) do
        if line ~= "" then
          state.stderr[#state.stderr + 1] = line
          if #state.stderr > 20 then
            table.remove(state.stderr, 1)
          end
        end
      end
    end,
    on_exit = function(_, code)
      vim.schedule(function()
        if generation == state.generation then
          local tail = last_stderr()
          teardown(
            ("the Codex server exited (%s)%s"):format(tostring(code), tail ~= "" and (": " .. tail) or ""),
            false
          )
        end
      end)
    end,
  })
  if not ok or type(job) ~= "number" or job <= 0 then
    teardown("could not start `" .. table.concat(argv, " ") .. "`: " .. tostring(ok and job or job), false)
    return
  end
  state.job = job

  local timeout = codex().config().server_timeout_ms
  local started, connecting = M._now(), false
  state.stop_startup = M._every(POLL_MS, function()
    if generation ~= state.generation or state.status ~= "starting" then
      stop_startup()
    elseif M._now() - started >= timeout then
      teardown("the Codex server did not finish starting within " .. timeout .. " ms", true)
    elseif not connecting and M._exists(path) then
      connecting = true
      connect(path, generation)
    end
  end)
end

---Start the server if needed and call back with its connection once it is ready.
---@param cb fun(err: string|nil, rpc: ClaudeCodeCodexRpc|nil)
function M.ensure(cb)
  if shutting_down then
    cb("Neovim is exiting", nil)
    return
  end
  if state.status == "ready" and state.rpc then
    cb(nil, state.rpc)
    return
  end
  state.waiters[#state.waiters + 1] = cb
  if state.status == "stopped" then
    start()
  end
end

---`ensure`, waiting for the answer. Main loop only.
---@param timeout_ms integer|nil
---@return string|nil err
---@return ClaudeCodeCodexRpc|nil rpc
function M.ensure_sync(timeout_ms)
  local done, err, rpc = false, nil, nil
  M.ensure(function(e, r)
    done, err, rpc = true, e, r
  end)
  if not done then
    vim.wait(timeout_ms or (codex().config().server_timeout_ms + 1000), function()
      return done
    end, 10)
  end
  if not done then
    return "the Codex server did not answer in time", nil
  end
  return err, rpc
end

---Send one request, starting the server first if it is not running.
---@param method string
---@param params table|nil
---@param cb fun(err: string|nil, result: any)
---@param timeout_ms integer|nil
function M.request(method, params, cb, timeout_ms)
  M.ensure(function(err, rpc)
    if err or not rpc then
      cb(err or "the Codex server is not running", nil)
      return
    end
    rpc:request(method, params, cb, timeout_ms or codex().config().request_timeout_ms)
  end)
end

---`request`, waiting for the answer. Main loop only.
---@param method string
---@param params table|nil
---@param timeout_ms integer|nil
---@return string|nil err
---@return any result
function M.request_sync(method, params, timeout_ms)
  local done, err, result = false, nil, nil
  timeout_ms = timeout_ms or codex().config().request_timeout_ms
  M.request(method, params, function(e, r)
    done, err, result = true, e, r
  end, timeout_ms)
  if not done then
    vim.wait(timeout_ms + codex().config().server_timeout_ms, function()
      return done
    end, 10)
  end
  if not done then
    return method .. " got no answer", nil
  end
  return err, result
end

---Hear every notification and server request (`request_id` set for one), and
---the plugin's own `claude_agents/connected` and `claude_agents/closed`.
---@param fn fun(method: string, params: table, request_id: any)
---@return fun() stop
function M.listen(fn)
  local key = next_listener
  next_listener = key + 1
  listeners[key] = fn
  return function()
    listeners[key] = nil
  end
end

---Answer a server request (left unanswered unless something claims it).
---@param request_id any
---@param result any
function M.respond(request_id, result)
  if state.rpc then
    state.rpc:respond(request_id, result)
  end
end

---@return { status: string, socket: string, err: string|nil, job: integer|nil }
function M.status()
  return { status = state.status, socket = M.socket_path(), err = state.err, job = state.job }
end

---The server process's id, while it runs.
---@return integer|nil
function M.pid()
  if not state.job then
    return nil
  end
  local ok, pid = pcall(vim.fn.jobpid, state.job)
  return ok and type(pid) == "number" and pid > 0 and pid or nil
end

---Whether the server is up and connected.
---@return boolean
function M.is_ready()
  return state.status == "ready" and state.rpc ~= nil
end

---Stop the server. TUIs attached to it lose it; a later request can restart it.
function M.stop()
  if state.status == "stopped" then
    return
  end
  teardown("the Codex server stopped", true)
  M._remove(M.socket_path())
end

---Stop the owned server on editor exit and wait for its process to terminate.
---No callback drained here may restart it, including failed request callbacks.
function M.shutdown()
  shutting_down = true
  local job = state.job
  M.stop()
  if job then
    M._wait_job(job)
  end
end

---Test/reload helper.
function M._reset()
  stop_startup()
  if state.job then
    M._stop_job(state.job)
  end
  state = { status = "stopped", waiters = {}, stderr = {}, generation = 0 }
  shutting_down = false
  listeners, next_listener, contributions = {}, 1, {}
end

return M
