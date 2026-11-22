---@brief [[
--- Manages the optional bundled Antigravity plugin (`antigravity-plugin/`) via
--- `agy plugin install`, `uninstall`, and `list --json`.
---
--- Never runs automatically and never edits `~/.gemini/config/*.json` directly;
--- installed explicitly via `:ClaudeCodeAntigravityInstall` and removed via
--- `:ClaudeCodeAntigravityUninstall`.
---@brief ]]
---@module 'coding_agents.antigravity.plugin'

local M = {}

--- Command execution seam for specs: `fn(argv) -> exit_code, stdout`.
M._run = function(argv)
  local ok, out = pcall(vim.fn.system, argv)
  if not ok then
    return 1, tostring(out)
  end
  return vim.v.shell_error or 0, tostring(out or "")
end

---Absolute path of the bundled `antigravity-plugin/` directory in this repo.
---@return string
function M.source_dir()
  local src = debug.getinfo(1, "S").source or ""
  local file = src:gsub("^@", "")
  local root = file:gsub("[/\\]lua[/\\]coding_agents[/\\]antigravity[/\\]plugin%.lua$", "")
  return root .. "/antigravity-plugin"
end

---@param subargs string[]
---@return string[]
local function agy_argv(subargs)
  local argv = vim.deepcopy(require("coding_agents.antigravity").cmd_argv())
  for _, arg in ipairs(subargs) do
    argv[#argv + 1] = arg
  end
  return argv
end

---The version of the plugin this checkout ships (`antigravity-plugin/plugin.json`).
---@return string|nil
function M.bundled_version()
  local file = io.open(M.source_dir() .. "/plugin.json", "r")
  if not file then
    return nil
  end
  local text = file:read("*a") or ""
  file:close()
  local ok, decoded = pcall(vim.json.decode, text)
  return ok and type(decoded) == "table" and type(decoded.version) == "string" and decoded.version or nil
end

---Inspect whether the bundled `claude-agents` plugin is installed in `agy`.
---
---`agy plugin install` copies the plugin, so an installed one stays as it was
---when this plugin moves on: `stale` says the copy is another version than the
---one shipped here (installing again replaces it).
---@return { installed: boolean, enabled: boolean, version: string|nil, bundled: string|nil, stale: boolean|nil, path: string|nil, err: string|nil }
function M.status()
  local agy = require("coding_agents.antigravity")
  if not agy.available() then
    return { installed = false, enabled = false, err = "Antigravity CLI not found" }
  end
  local code, out = M._run(agy_argv({ "plugin", "list", "--json" }))
  if code ~= 0 then
    return { installed = false, enabled = false, err = vim.trim(out) }
  end
  local ok, decoded = pcall(vim.json.decode, out)
  if not ok or type(decoded) ~= "table" then
    return { installed = false, enabled = false, err = "invalid JSON from agy plugin list" }
  end
  for _, entry in ipairs(decoded) do
    if type(entry) == "table" and entry.name == agy.PLUGIN_NAME then
      local bundled = M.bundled_version()
      return {
        installed = true,
        enabled = entry.enabled ~= false,
        version = entry.version,
        bundled = bundled,
        stale = bundled ~= nil and entry.version ~= bundled,
        path = entry.path,
      }
    end
  end
  return { installed = false, enabled = false }
end

---Install the bundled Antigravity plugin (`agy plugin install <dir>`).
---@return boolean ok
---@return string message
function M.install()
  local agy = require("coding_agents.antigravity")
  if not agy.available() then
    local msg = "Antigravity CLI (`" .. tostring(agy.config().cmd) .. "`) not found on PATH"
    vim.notify("coding-agents: " .. msg, vim.log.levels.ERROR)
    return false, msg
  end
  local dir = M.source_dir()
  local code, out = M._run(agy_argv({ "plugin", "install", dir }))
  if code ~= 0 then
    local msg = "Failed to install Antigravity plugin: " .. vim.trim(out)
    vim.notify("coding-agents: " .. msg, vim.log.levels.ERROR)
    return false, msg
  end
  local msg = "Installed Antigravity plugin `" .. agy.PLUGIN_NAME .. "` (open_files MCP + lifecycle hooks)"
  vim.notify("coding-agents: " .. msg, vim.log.levels.INFO)
  return true, msg
end

---Uninstall the bundled Antigravity plugin (`agy plugin uninstall claude-agents`).
---@return boolean ok
---@return string message
function M.uninstall()
  local agy = require("coding_agents.antigravity")
  if not agy.available() then
    local msg = "Antigravity CLI (`" .. tostring(agy.config().cmd) .. "`) not found on PATH"
    vim.notify("coding-agents: " .. msg, vim.log.levels.ERROR)
    return false, msg
  end
  local code, out = M._run(agy_argv({ "plugin", "uninstall", agy.PLUGIN_NAME }))
  if code ~= 0 then
    local msg = "Failed to uninstall Antigravity plugin: " .. vim.trim(out)
    vim.notify("coding-agents: " .. msg, vim.log.levels.ERROR)
    return false, msg
  end
  local msg = "Uninstalled Antigravity plugin `" .. agy.PLUGIN_NAME .. "`"
  vim.notify("coding-agents: " .. msg, vim.log.levels.INFO)
  return true, msg
end

return M
