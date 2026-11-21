---@brief [[
--- Lists available models from the Antigravity CLI (`agy models`).
---
--- When piped to stdout, `agy models` writes tab-separated `<id>\t<Display Name>`
--- lines (its spinner goes to stderr). This module parses that output and
--- provides an asynchronous runner honoring `antigravity.model_timeout_ms`.
---@brief ]]
---@module 'claude_agents.antigravity.models'

local M = {}

---@param text string
---@return string
local function strip_ansi(text)
  return (text:gsub("\27%[[0-9;]*[A-Za-z]", ""))
end

---Parse stdout of `agy models` into `{ { id = string, name = string }, ... }`.
---@param output string|nil
---@return { id: string, name: string }[]
function M.parse(output)
  if type(output) ~= "string" or output == "" then
    return {}
  end
  local models = {}
  local seen = {}
  for raw in output:gmatch("[^\r\n]+") do
    local line = vim.trim(strip_ansi(raw))
    if line ~= "" then
      local id, name = line:match("^([^\t]+)\t+(.+)$")
      if id then
        id = vim.trim(id)
        name = vim.trim(name)
      else
        id = line:match("^(%S+)$")
        name = id
      end
      if id and id ~= "" and not seen[id] then
        seen[id] = true
        models[#models + 1] = {
          id = id,
          name = (name and name ~= "") and name or id,
        }
      end
    end
  end
  return models
end

--- Async execution seam for specs: `fn(argv, timeout_ms, cb)` where `cb(code, stdout, stderr)`.
M._run_async = function(argv, timeout_ms, cb)
  if type(vim.system) == "function" then
    local ok, err = pcall(vim.system, argv, { text = true, timeout = timeout_ms }, function(result)
      vim.schedule(function()
        cb(result.code or 1, result.stdout or "", result.stderr or "")
      end)
    end)
    if not ok then
      vim.schedule(function()
        cb(1, "", tostring(err))
      end)
    end
    return
  end

  local stdout_chunks = {}
  local stderr_chunks = {}
  local done = false
  local timer = nil
  local job_id

  local function finish(code, stderr_override)
    if done then
      return
    end
    done = true
    if timer then
      pcall(function()
        timer:stop()
        timer:close()
      end)
      timer = nil
    end
    vim.schedule(function()
      cb(code, table.concat(stdout_chunks, "\n"), stderr_override or table.concat(stderr_chunks, "\n"))
    end)
  end

  job_id = vim.fn.jobstart(argv, {
    stdout_buffered = true,
    stderr_buffered = true,
    on_stdout = function(_, data)
      if type(data) == "table" then
        for _, line in ipairs(data) do
          if line ~= "" then
            stdout_chunks[#stdout_chunks + 1] = line
          end
        end
      end
    end,
    on_stderr = function(_, data)
      if type(data) == "table" then
        for _, line in ipairs(data) do
          if line ~= "" then
            stderr_chunks[#stderr_chunks + 1] = line
          end
        end
      end
    end,
    on_exit = function(_, code)
      finish(code or 1)
    end,
  })
  if type(job_id) ~= "number" or job_id <= 0 then
    finish(1, "failed to start Antigravity CLI")
    return
  end

  local uv = vim.uv or vim.loop
  if type(uv) == "table" and type(uv.new_timer) == "function" and type(timeout_ms) == "number" and timeout_ms > 0 then
    timer = uv.new_timer()
    timer:start(timeout_ms, 0, function()
      pcall(vim.fn.jobstop, job_id)
      finish(124, "timed out listing Antigravity models")
    end)
  end
end

---Fetch available models asynchronously from `agy models`.
---@param cb fun(err: string|nil, models: { id: string, name: string }[]|nil)
function M.list(cb)
  local agy = require("claude_agents.antigravity")
  if not agy.available() then
    cb("Antigravity CLI not found on PATH", nil)
    return
  end
  local argv = vim.deepcopy(agy.cmd_argv())
  argv[#argv + 1] = "models"
  local timeout_ms = agy.config().model_timeout_ms or 15000
  M._run_async(argv, timeout_ms, function(code, stdout, stderr)
    if code ~= 0 then
      local detail = vim.trim(stderr ~= "" and stderr or stdout)
      cb(detail ~= "" and detail or ("agy models exited with status " .. tostring(code)), nil)
      return
    end
    local models = M.parse(stdout)
    if #models == 0 then
      cb("Antigravity returned no models", nil)
      return
    end
    cb(nil, models)
  end)
end

return M
