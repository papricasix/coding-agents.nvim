---@brief [[
--- Contributes the shared Streamable HTTP `open_files` MCP endpoint credentials
--- into every Antigravity launch's environment so the optional bundled
--- Antigravity plugin's stdio MCP shim routes calls back to this Neovim.
---@brief ]]
---@module 'coding_agents.antigravity.mcp'

local M = {}

local registered = false

---Return env vars pointing the bundled stdio MCP shim at this Neovim's shared
---HTTP `/mcp` server when `open_files` is enabled.
---@return table<string, string>|nil
function M.contribution()
  local endpoint = require("coding_agents.mcp_http")
  if not endpoint.enabled() or not endpoint.start() then
    return nil
  end
  local cfg = endpoint.service_config()
  local nvim_bin = (vim.v and vim.v.progpath) or "nvim"
  return {
    CODING_AGENTS_ANTIGRAVITY_MCP_URL = cfg.url,
    CODING_AGENTS_ANTIGRAVITY_MCP_TOKEN = cfg.headers[endpoint.TOKEN_HEADER],
    CODING_AGENTS_NVIM_BIN = nvim_bin,
  }
end

function M.setup()
  if registered then
    return
  end
  registered = true
  require("coding_agents.antigravity.launch").contribute(M.contribution)
end

---Test/reload helper.
function M._reset()
  registered = false
end

return M
