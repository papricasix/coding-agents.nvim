-- luacheck: globals expect
require("tests.busted_setup")

describe("Antigravity MCP credentials and attribution", function()
  local agy_mcp, oc_mcp, bridge, launch

  local CID = "11111111-1111-4111-8111-111111111111"

  before_each(function()
    vim.json.encode = _G.json_encode
    vim.json.decode = _G.json_decode
    for _, name in ipairs({
      "coding_agents.antigravity",
      "coding_agents.antigravity.mcp",
      "coding_agents.antigravity.launch",
      "coding_agents.antigravity.bridge",
      "coding_agents.mcp_http",
      "coding_agents.request_context",
      "coding_agents.tools",
      "coding_agents.tools.init",
    }) do
      package.loaded[name] = nil
    end
    oc_mcp = require("coding_agents.mcp_http")
    agy_mcp = require("coding_agents.antigravity.mcp")
    bridge = require("coding_agents.antigravity.bridge")
    launch = require("coding_agents.antigravity.launch")
  end)

  it("contributes loopback URL and token env vars when open_files endpoint is enabled", function()
    oc_mcp.enabled = function()
      return true
    end
    oc_mcp.start = function()
      return true
    end
    oc_mcp.service_config = function()
      return {
        url = "http://127.0.0.1:43210/mcp",
        headers = { [oc_mcp.TOKEN_HEADER] = "secret-hex-token" },
      }
    end
    local env = agy_mcp.contribution()
    expect(env.CODING_AGENTS_ANTIGRAVITY_MCP_URL).to_be("http://127.0.0.1:43210/mcp")
    expect(env.CODING_AGENTS_ANTIGRAVITY_MCP_TOKEN).to_be("secret-hex-token")
    assert.is_truthy(env.CODING_AGENTS_NVIM_BIN)

    -- Wires into launch.build via setup() contributor.
    launch._server_addr = function()
      return nil
    end
    agy_mcp.setup()
    local _, built_env = launch.build("", { for_tab = false, cwd = "/proj", session_id = "agy_pending_1" })
    expect(built_env.CODING_AGENTS_ANTIGRAVITY_MCP_URL).to_be("http://127.0.0.1:43210/mcp")
  end)

  it("attributes tools/call using antigravity.google/root_conversation_id and launch_id fallback", function()
    local seen_ctx = nil
    package.loaded["coding_agents.tools.init"] = {
      tools = { open_files = {} },
      model_tools = { open_files = {} },
      register_all = function() end,
      handle_invoke = function(_, call)
        seen_ctx = require("coding_agents.request_context").get()
        return { result = { content = { { type = "text", text = "opened " .. call.name } } } }
      end,
    }

    bridge.track("agy_pending_7", {
      tab = 3,
      cwd = "/proj",
      kind = "agent",
      agent_key = "1:agy_pending_7",
      instance = { id = "agent:agy_pending_7" },
    })
    bridge.rekey("agy_pending_7", CID)

    local reply = oc_mcp.handle_message({
      jsonrpc = "2.0",
      id = 4,
      method = "tools/call",
      params = {
        name = "open_files",
        arguments = { files = { "/proj/a.lua" } },
        _meta = {
          ["antigravity.google/root_conversation_id"] = CID,
          ["antigravity.google/conversation_id"] = "subagent-child-id",
        },
      },
    })
    expect(reply.result.isError).to_be_nil()
    expect(seen_ctx.backend).to_be("antigravity")
    expect(seen_ctx.tab).to_be(3)
    expect(seen_ctx.session_id).to_be(CID)
    expect(seen_ctx.kind).to_be("agent")

    -- Refuses an untracked Antigravity session.
    local refused = oc_mcp.handle_message({
      jsonrpc = "2.0",
      id = 5,
      method = "tools/call",
      params = {
        name = "open_files",
        arguments = { files = { "/proj/a.lua" } },
        _meta = { ["antigravity.google/root_conversation_id"] = "99999999-9999-4999-8999-999999999999" },
      },
    })
    assert.is_true(refused.result.isError)
    assert_contains(refused.result.content[1].text, "Antigravity session was not started from this Neovim")
  end)

  it("places a call as the CLI sends it (tests/fixtures/antigravity/mcp.json)", function()
    local file = assert(io.open("tests/fixtures/antigravity/mcp.json"))
    local recorded = _G.json_decode(file:read("*a"))
    file:close()
    local call
    for _, message in ipairs(recorded) do
      if message.method == "tools/call" then
        call = message
        break
      end
    end
    local root = call.params._meta["antigravity.google/root_conversation_id"]

    local seen_ctx, seen_name = nil, nil
    package.loaded["coding_agents.tools.init"] = {
      tools = { open_files = {} },
      model_tools = { open_files = {} },
      register_all = function() end,
      handle_invoke = function(_, invoked)
        seen_ctx, seen_name = require("coding_agents.request_context").get(), invoked.name
        return { result = { content = { { type = "text", text = "ok" } } } }
      end,
    }
    bridge.track("agy_tab_2_1", { tab = 2, cwd = "/tmp/agy-probe/ws", kind = "tab" })
    bridge.rekey("agy_tab_2_1", root)

    local reply = oc_mcp.handle_message(call)
    expect(reply.result.isError).to_be_nil()
    expect(seen_name).to_be("open_files")
    expect(seen_ctx.backend).to_be("antigravity")
    expect(seen_ctx.kind).to_be("tab")
    expect(seen_ctx.tab).to_be(2)
  end)
end)
