require("tests.busted_setup")

describe("Codex MCP credentials", function()
  it("passes the endpoint token only in the server environment", function()
    local saved = package.loaded["coding_agents.mcp_http"]
    package.loaded["coding_agents.mcp_http"] = {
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
    local contribution = require("coding_agents.codex.mcp").contribution()
    package.loaded["coding_agents.mcp_http"] = saved
    assert_not_contains(table.concat(contribution.args, " "), "secret-review-token")
    assert_contains(table.concat(contribution.args, " "), "env_http_headers")
    assert.equals("secret-review-token", contribution.env.CODING_AGENTS_CODEX_MCP_TOKEN)
  end)
end)
