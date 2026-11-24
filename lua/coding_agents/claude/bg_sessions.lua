---@brief [[
--- Discovers live Claude Code background sessions (`claude --bg`, `/fork`,
--- `claude agents`).
---
--- Each live Claude process records `<CLAUDE_CONFIG_DIR>/sessions/<pid>.json`
--- with `{ pid, sessionId, kind, jobId, spare, status, cwd }`. Interactive
--- `claude --resume <id>` refuses a conversation held by a live background
--- session (`kind` `"bg"` or `"daemon-worker"`) and exits after telling the
--- user to run `claude attach <jobId>`. Checking this registry before resuming
--- lets agents mode attach straight into the running background session.
---@brief ]]
---@module 'coding_agents.claude.bg_sessions'

local uv = vim.uv or vim.loop

local M = {}

local MAX_RECORD_BYTES = 16 * 1024
local CACHE_TTL_MS = 1000

local cached_list = nil
local cached_at_ms = nil

---Monotonic milliseconds for the short TTL cache. Injectable for unit tests.
---@return number
M._now_ms = function()
  local ok, now = pcall(function()
    return uv and uv.now and uv.now()
  end)
  if ok and type(now) == "number" and now > 0 then
    return now
  end
  return os.time() * 1000
end

---Valid background job id (Claude CLI's `SHORT_RE`: short id without path or
---shell characters).
---@param id any
---@return boolean
local function valid_job_id(id)
  return type(id) == "string" and id ~= "" and id:match("^[A-Za-z0-9_%-]+$") ~= nil
end

---Whether `pid` is still running.
---
---Unlike lockfile cleanup (which errs toward "alive" so it never deletes
---another editor's lock), deciding whether to run `claude attach` errs toward
---"dead" on unexpected errors such as `EINVAL`: only a successful `uv.kill(pid, 0)`
---or `EPERM` (alive, owned by another user) counts as alive.
---@param pid number
---@return boolean
function M._pid_alive(pid)
  if type(pid) ~= "number" or pid <= 1 or pid ~= math.floor(pid) or not uv or not uv.kill then
    return false
  end
  local called, ok, err = pcall(uv.kill, pid, 0)
  if not called then
    return false
  end
  if ok then
    return true
  end
  return tostring(err or ""):find("EPERM", 1, true) ~= nil
end

---Injectable I/O seam for unit tests.
M._io = {
  ---@return string
  config_dir = function()
    return require("coding_agents.utils").claude_config_dir()
  end,

  ---@param dir string
  ---@return string[]|nil
  scandir = function(dir)
    if not uv or not uv.fs_scandir then
      return nil
    end
    local handle = uv.fs_scandir(dir)
    if not handle then
      return nil
    end
    local names = {}
    while true do
      local name = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      names[#names + 1] = name
    end
    return names
  end,

  ---@param path string
  ---@return string|nil
  read_sync = function(path)
    if not uv or not uv.fs_open then
      return nil
    end
    local fd = uv.fs_open(path, "r", 438)
    if not fd then
      return nil
    end
    local data = uv.fs_read(fd, MAX_RECORD_BYTES, 0)
    uv.fs_close(fd)
    return data
  end,

  pid_alive = function(pid)
    return M._pid_alive(pid)
  end,
}

---@class ClaudeCodeBgSession
---@field job_id string Short background job id passed to `claude attach`.
---@field pid integer
---@field kind "bg"|"daemon-worker"
---@field status string|nil
---@field cwd string|nil

---Clear the cached scan result.
function M.reset()
  cached_list = nil
  cached_at_ms = nil
end

---All live non-spare Claude background sessions, indexed by lowercase sessionId.
---@param opts { fresh: boolean? }|nil Pass `fresh = true` to bypass the short TTL cache.
---@return table<string, ClaudeCodeBgSession>
function M.list(opts)
  local fresh = type(opts) == "table" and opts.fresh == true
  local now = M._now_ms()
  if not fresh and cached_list ~= nil and cached_at_ms ~= nil and (now - cached_at_ms) < CACHE_TTL_MS then
    return cached_list
  end

  local dir = M._io.config_dir() .. "/sessions"
  local raw_names = M._io.scandir(dir)
  local out = {}
  if type(raw_names) == "table" then
    -- Copy and sort so duplicate sessionId records resolve deterministically
    -- regardless of filesystem scandir order.
    local names = {}
    for index, name in ipairs(raw_names) do
      names[index] = name
    end
    table.sort(names)

    for _, name in ipairs(names) do
      if name:sub(-5) == ".json" then
        local raw = M._io.read_sync(dir .. "/" .. name)
        if type(raw) == "string" and raw ~= "" then
          local ok, rec = pcall(vim.json.decode, raw)
          if
            ok
            and type(rec) == "table"
            and (rec.kind == "bg" or rec.kind == "daemon-worker")
            and rec.spare ~= true
            and type(rec.sessionId) == "string"
            and rec.sessionId ~= ""
            and valid_job_id(rec.jobId)
            and type(rec.pid) == "number"
            and rec.pid > 1
            and rec.pid == math.floor(rec.pid)
            and M._io.pid_alive(rec.pid)
          then
            out[rec.sessionId:lower()] = {
              job_id = rec.jobId,
              pid = rec.pid,
              kind = rec.kind,
              status = type(rec.status) == "string" and rec.status or nil,
              cwd = type(rec.cwd) == "string" and rec.cwd or nil,
            }
          end
        end
      end
    end
  end

  cached_list = out
  cached_at_ms = now
  return out
end

---The live background session holding `session_id`, if any.
---@param session_id string|nil
---@param opts { fresh: boolean? }|nil
---@return ClaudeCodeBgSession|nil
function M.find(session_id, opts)
  if type(session_id) ~= "string" or session_id == "" then
    return nil
  end
  return M.list(opts)[session_id:lower()]
end

return M
