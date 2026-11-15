require("tests.busted_setup")

describe("Codex MCP credentials", function()
  it("passes the endpoint token only in the server environment", function()
    local saved = package.loaded["claude_agents.opencode.mcp"]
    package.loaded["claude_agents.opencode.mcp"] = {
      enabled = function()
        return true
      end,
      start = function()
        return true
      end,
      server_name = function()
        return "nvim_test"
      end,
      TOKEN_HEADER = "x-auth",
      service_config = function()
        return { url = "http://localhost:123/mcp", headers = { ["x-auth"] = "secret-review-token" } }
      end,
    }
    local contribution = require("claude_agents.codex.mcp").contribution()
    package.loaded["claude_agents.opencode.mcp"] = saved
    assert_not_contains(table.concat(contribution.args, " "), "secret-review-token")
    assert_contains(table.concat(contribution.args, " "), "env_http_headers")
    assert.equals("secret-review-token", contribution.env.CLAUDE_AGENTS_CODEX_MCP_TOKEN)
  end)
end)
