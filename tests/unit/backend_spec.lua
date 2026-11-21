-- luacheck: globals expect
require("tests.busted_setup")

-- The backend descriptor table: what shared code asks instead of naming a CLI.
describe("backend descriptors", function()
  local backend, config

  local CLAUDE_ID = "8009fbf1-b1e9-4835-9e73-6cc99071363a"
  local CODEX_ID = "01a1da5a-a624-7512-81aa-170b29a20124"
  local OPENCODE_ID = "ses_e2609e37dffeGplWP0Fp7RkXDW"

  before_each(function()
    for _, name in ipairs({
      "claude_agents.backend",
      "claude_agents.config",
      "claude_agents.opencode",
      "claude_agents.codex",
      "claude_agents.antigravity",
    }) do
      package.loaded[name] = nil
    end
    backend = require("claude_agents.backend")
    config = require("claude_agents.config")
    require("claude_agents.antigravity")._exists = function()
      return false
    end
  end)

  it("lists every CLI once, Claude first, and only the others as others", function()
    expect(table.concat(backend.names(), ",")).to_be("claude,opencode,codex,antigravity")
    local others = {}
    for _, desc in ipairs(backend.others()) do
      others[#others + 1] = desc.name
      expect(desc.module).to_be("claude_agents." .. desc.name)
      expect(desc.launch).to_be("claude_agents." .. desc.name .. ".launch")
      expect(desc.icons_key).to_be(desc.name .. "_icons")
    end
    expect(table.concat(others, ",")).to_be("opencode,codex,antigravity")
    expect(backend.is_other("codex")).to_be_true()
    expect(backend.is_other("claude")).to_be_false()
    expect(backend.is_other(nil)).to_be_false()
    expect(backend.is_other("gemini")).to_be_false()
    expect(backend.launch("claude")).to_be_nil()
  end)

  it("tells ids apart, asking the disk only through of_disk", function()
    expect(backend.of(CLAUDE_ID)).to_be("claude")
    expect(backend.of(CODEX_ID)).to_be("codex")
    expect(backend.of(OPENCODE_ID)).to_be("opencode")
    expect(backend.of("agy_pending_3")).to_be("antigravity")
    local agy = require("claude_agents.antigravity")
    agy._exists = function(path)
      return path:find(CLAUDE_ID, 1, true) ~= nil
    end
    expect(backend.of(CLAUDE_ID)).to_be("claude")
    expect(backend.of_disk(CLAUDE_ID)).to_be("antigravity")
  end)

  it("knows each CLI's terminal by its buffer name", function()
    expect(backend.names_cli("term://~/p//123:claude --resume x")).to_be_true()
    expect(backend.names_cli("term://~/p//123:opencode --session ses_a")).to_be_true()
    expect(backend.names_cli("term://~/p//123:codex --remote unix:///s")).to_be_true()
    expect(backend.names_cli("term://~/p//123:/opt/bin/agy --settings f")).to_be_true()
    expect(backend.names_cli("term://~/p//123:agyle")).to_be_false()
    expect(backend.names_cli("term://~/p//123:zsh")).to_be_false()
  end)

  it("says which CLI a translated event came from", function()
    expect(backend.of_event({ codex = true })).to_be("codex")
    expect(backend.of_event({ antigravity = true, session_id = "x" })).to_be("antigravity")
    expect(backend.of_event({ hook_event_name = "Stop" })).to_be_nil()
    expect(backend.of_event(nil)).to_be_nil()
  end)

  it("runs exit steps only for modules already loaded", function()
    local saved = package.loaded["claude_agents.codex.server"]
    package.loaded["claude_agents.codex.server"] = nil
    backend.exit("first")
    expect(package.loaded["claude_agents.codex.server"]).to_be_nil()
    local stopped = 0
    package.loaded["claude_agents.codex.server"] = {
      shutdown = function()
        stopped = stopped + 1
        error("stop failed")
      end,
    }
    backend.exit("first")
    backend.exit("last")
    expect(stopped).to_be(1)
    package.loaded["claude_agents.codex.server"] = saved
  end)

  it("gives every CLI module the same config base", function()
    for _, desc in ipairs(backend.others()) do
      local cli = require(desc.module)
      cli.setup({ [desc.name] = { cmd = "/opt/" .. desc.name .. " --flag" } })
      expect(cli.config().cmd).to_be("/opt/" .. desc.name .. " --flag")
      expect(cli.cmd_argv()[1]).to_be("/opt/" .. desc.name)
      cli._reset()
      expect(cli.config().cmd).to_be(cli.DEFAULTS.cmd)
    end
  end)

  it("holds a profile to its CLI's fields, naming the CLIs that take a refused one", function()
    local function err(profile)
      local ok, message = pcall(config.validate_profiles, { list = { profile } })
      expect(ok).to_be_false()
      return tostring(message)
    end
    expect(err({ name = "cx", backend = "codex", agent = "plan" })).to_match("agent is for OpenCode or Antigravity")
    expect(err({ name = "cl", auth = "subscription", mode = "plan" })).to_match("mode is for Antigravity profiles")
    expect(err({ name = "oc", backend = "opencode", model = "sonnet" })).to_match('"provider/model"')
    expect(err({ name = "oc", backend = "opencode", auth = "api" })).to_match("not OpenCode ones")
    expect(err({ name = "x", backend = "gemini" })).to_match('"claude", "opencode", "codex" or "antigravity"')
    -- Claude's own model may be any string, as before.
    expect(pcall(config.validate_profiles, { list = { { name = "cl", auth = "subscription", model = "" } } })).to_be_true()
  end)

  it("hands a profile's fields on in its CLI's form", function()
    local profiles = require("claude_agents.profiles")
    local parts = profiles.launch_parts(
      { name = "oc", backend = "opencode", model = "anthropic/haiku", agent = "build" },
      {}
    )
    expect(parts.model.providerID).to_be("anthropic")
    expect(parts.model.id).to_be("haiku")
    expect(parts.agent).to_be("build")
    local agy = profiles.launch_parts({ name = "ag", backend = "antigravity", effort = "high", mode = "" }, {})
    expect(agy.effort).to_be("high")
    expect(agy.mode).to_be_nil()
    expect(agy.settings).to_be_nil()
  end)
end)
