---Register the shared authenticated HTTP endpoint on the owned Codex server.
local M = {}
local registered = false

function M.contribution()
  local endpoint = require("claude_agents.opencode.mcp")
  if not endpoint.enabled() or not endpoint.start() then
    return nil
  end
  local config = endpoint.service_config()
  -- Codex -c splits keys on dots, retaining quote characters literally. The
  -- server name is already restricted to letters, digits, underscores and '-'.
  local prefix = "mcp_servers." .. endpoint.server_name()
  local token_env = "CLAUDE_AGENTS_CODEX_MCP_TOKEN"
  return {
    args = {
      "-c",
      prefix .. ".url=" .. vim.json.encode(config.url),
      "-c",
      prefix
        .. ".env_http_headers={ "
        .. vim.json.encode(endpoint.TOKEN_HEADER)
        .. " = "
        .. vim.json.encode(token_env)
        .. " }",
    },
    env = { [token_env] = config.headers[endpoint.TOKEN_HEADER] },
  }
end

function M.setup()
  if registered then
    return
  end
  registered = true
  require("claude_agents.codex.server").contribute(M.contribution)
end
return M
