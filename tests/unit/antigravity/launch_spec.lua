-- luacheck: globals expect
require("tests.busted_setup")

-- An Antigravity launch: parsing conversation flags, building CLI args from
-- profiles and `:ClaudeCodeSelectModel`, injecting the session-only `--settings`
-- title reporter while chaining any user title script, and tracking lifecycle.
describe("launching Antigravity", function()
  local launch, bridge, profiles, antigravity, session_state
  local written_settings, user_settings, server_addr

  local AGY_ID = "11111111-1111-4111-8111-111111111111"
  local AGY_ID_2 = "15ad2f12-e511-4d3d-a505-5e40ff55f7dd"

  local function ctx(overrides)
    local out = { instance = { id = "i" }, for_tab = false, cwd = "/proj", user_env = { FROM_CONFIG = "1" } }
    for key, value in pairs(overrides or {}) do
      out[key] = value
    end
    return out
  end

  before_each(function()
    vim.json.encode = _G.json_encode
    vim.json.decode = _G.json_decode
    for _, name in ipairs({
      "coding_agents.antigravity",
      "coding_agents.antigravity.launch",
      "coding_agents.antigravity.bridge",
      "coding_agents.profiles",
      "coding_agents.session_state",
      "coding_agents.backend",
    }) do
      package.loaded[name] = nil
    end
    antigravity = require("coding_agents.antigravity")
    antigravity.setup({})
    antigravity._exists = function()
      return false
    end

    profiles = require("coding_agents.profiles")
    profiles._io = {
      read = function() end,
      write = function()
        return true
      end,
      stat = function() end,
    }
    profiles._executable = function()
      return true
    end
    profiles.setup({
      profiles = {
        list = {
          { name = "subscription", key = "s", auth = "subscription", model = "opus" },
          {
            name = "Neon Plan",
            key = "n",
            backend = "antigravity",
            model = "gemini-4-neon-high",
            effort = "xhigh",
            mode = "plan",
            agent = "architect",
            args = "--sandbox",
            env = { P = "2" },
          },
        },
      },
    })

    session_state = require("coding_agents.session_state")
    session_state.reset()
    session_state.setup({ session_persistence = "off" })

    bridge = require("coding_agents.antigravity.bridge")
    launch = require("coding_agents.antigravity.launch")

    written_settings, user_settings, server_addr = {}, nil, "/tmp/nvim-test.sock"
    launch._server_addr = function()
      return server_addr
    end
    launch._read_user_settings = function()
      return user_settings
    end
    launch._write_settings = function(settings)
      local path = "/tmp/agy-test-settings-" .. (#written_settings + 1) .. ".json"
      written_settings[#written_settings + 1] = { path = path, settings = settings }
      return path
    end
  end)

  describe("reading a command line", function()
    it("translates Claude's conversation flags and reads Antigravity's --conversation", function()
      local a1 = launch.parse_args({ "--resume", AGY_ID, "--sandbox" })
      expect(a1.target).to_be(AGY_ID)
      assert.is_false(a1.fork)
      expect(table.concat(a1.rest, " ")).to_be("--sandbox")

      local a2 = launch.parse_args({ "--conversation=" .. AGY_ID, "--effort", "high" })
      expect(a2.target).to_be(AGY_ID)
      expect(table.concat(a2.rest, " ")).to_be("--effort high")

      local a3 = launch.parse_args({ "-r", AGY_ID, "--fork-session" })
      expect(a3.target).to_be(AGY_ID)
      assert.is_true(a3.fork)
    end)
  end)

  describe("building commands and settings", function()
    it("starts a fresh agent without --conversation and injects the title reporter", function()
      local pending_id = launch.new_agent_id()
      local cmd, env, pname = launch.build("", ctx({ session_id = pending_id, profile = "Neon Plan" }))
      expect(pname).to_be("Neon Plan")
      assert_contains(cmd, "agy ")
      assert_not_contains(cmd, "--conversation")
      assert_contains(cmd, "--model gemini-4-neon-high")
      assert_contains(cmd, "--effort xhigh")
      assert_contains(cmd, "--mode plan")
      assert_contains(cmd, "--agent architect")
      assert_contains(cmd, "--sandbox")
      assert_contains(cmd, "--settings /tmp/agy-test-settings-1.json")

      expect(env.FROM_CONFIG).to_be("1")
      expect(env.P).to_be("2")
      expect(env.CODING_AGENTS_NVIM_SERVER).to_be("/tmp/nvim-test.sock")
      expect(env.CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID).to_be(pending_id)
      expect(env.CODING_AGENTS_ANTIGRAVITY_USER_TITLE_CMD).to_be_nil()

      expect(#written_settings).to_be(1)
      expect(written_settings[1].settings.title.type).to_be("command")
      assert_contains(written_settings[1].settings.title.command, "antigravity_title.lua")
    end)

    it("resumes an existing conversation via --conversation and lets explicit flags & picker model win", function()
      local cmd = launch.build(
        "--resume " .. AGY_ID .. " --effort low",
        ctx({ profile = "Neon Plan", model = "gemini-3.8-flash-high" })
      )
      assert_contains(cmd, "--conversation " .. AGY_ID)
      assert_contains(cmd, "--model gemini-3.8-flash-high")
      assert_not_contains(cmd, "gemini-4-neon-high")
      assert_contains(cmd, "--effort low")
      assert_not_contains(cmd, "--effort xhigh")
      assert_contains(cmd, "--mode plan")
    end)

    it("lets a launch effort override win over the profile's effort, while explicit --effort still wins", function()
      local cmd = launch.build("", ctx({ session_id = "agy_pending_eff", profile = "Neon Plan", effort = "max" }))
      assert_contains(cmd, "--effort max")
      assert_not_contains(cmd, "--effort xhigh")

      local explicit =
        launch.build("--effort low", ctx({ session_id = "agy_pending_eff2", profile = "Neon Plan", effort = "max" }))
      assert_contains(explicit, "--effort low")
      assert_not_contains(explicit, "--effort max")
    end)

    it("merges user inline --settings and chains any configured title.command", function()
      user_settings = { title = { type = "command", command = "~/.gemini/my-title.sh" } }
      local cmd, env = launch.build('--settings \'{"colorScheme":"dark"}\'', ctx({ session_id = "agy_pending_2" }))
      assert_contains(cmd, "--settings /tmp/agy-test-settings-1.json")
      expect(written_settings[1].settings.colorScheme).to_be("dark")
      expect(written_settings[1].settings.title.type).to_be("command")
      expect(env.CODING_AGENTS_ANTIGRAVITY_USER_TITLE_CMD).to_be("~/.gemini/my-title.sh")
    end)

    it("prefers inline --settings title.command over global settings.json title.command", function()
      user_settings = { title = { type = "command", command = "global-title.sh" } }
      local _, env = launch.build(
        '--settings \'{"title":{"type":"command","command":"inline-title.sh"}}\'',
        ctx({ session_id = "agy_pending_3" })
      )
      expect(env.CODING_AGENTS_ANTIGRAVITY_USER_TITLE_CMD).to_be("inline-title.sh")
    end)

    it("ignores a non-Antigravity profile", function()
      local cmd, _, pname = launch.build("", ctx({ session_id = "agy_pending_4", profile = "subscription" }))
      expect(pname).to_be_nil()
      assert_not_contains(cmd, "--model opus")
    end)

    it("rejects an invalid non-UUID target id", function()
      assert.has_error(function()
        launch.build("--resume not-a-uuid", ctx())
      end, "Antigravity: not an Antigravity conversation id: not-a-uuid")
    end)

    it("applies registered env contributors", function()
      launch.contribute(function()
        return { CODING_AGENTS_ANTIGRAVITY_MCP_URL = "http://127.0.0.1:9999/mcp" }
      end)
      local _, env = launch.build("", ctx({ session_id = "agy_pending_5" }))
      expect(env.CODING_AGENTS_ANTIGRAVITY_MCP_URL).to_be("http://127.0.0.1:9999/mcp")
    end)
  end)

  describe("tab and agent lifecycle", function()
    it("stamps the tab buffer on tab_started, tracks conversation switches, and reuses id on toggle", function()
      local tab = vim.api.nvim_get_current_tabpage()
      local buf = vim.api.nvim_create_buf(false, true)
      local cmd1, env1 = launch.build("", ctx({ for_tab = true }))
      assert_not_contains(cmd1, "--conversation")
      launch.tab_started(tab, buf)
      expect(vim.b[buf].claudecode_backend).to_be("antigravity")
      expect(vim.b[buf].claudecode_launch_id).to_be(env1.CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID)

      -- Once the title reporter reports a real conversation id, toggles reuse it.
      bridge.ingest_title(
        vim.json.encode({ conversation_id = AGY_ID, agent_state = "working" }),
        tab,
        "",
        env1.CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID
      )
      expect(launch.tab_session(tab)).to_be(AGY_ID)
      expect(bridge.get(AGY_ID).tab).to_be(tab)

      local cmd2 = launch.build("", ctx({ for_tab = true }))
      assert_contains(cmd2, "--conversation " .. AGY_ID)

      -- Closing the terminal clears tracking.
      launch.ended(env1.CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID, { tab = tab })
      expect(launch.tab_session(tab)).to_be_nil()
      expect(bridge.get(AGY_ID)).to_be_nil()
    end)

    it("hands a new agent's name and a fork to the bridge, which types them into the TUI", function()
      local _, env = launch.build("", ctx({ name = "plan-ag" }))
      local fresh = env.CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID
      launch.started(fresh, { agent_key = "k1" })
      expect(bridge.get(fresh).rename).to_be("plan-ag")
      expect(bridge.get(fresh).fork_from).to_be_nil()

      launch.build("--conversation " .. AGY_ID, ctx({ session_id = AGY_ID, fork = true, name = "not-for-a-resume" }))
      launch.started(AGY_ID, { agent_key = "k2" })
      expect(bridge.get(AGY_ID).fork_from).to_be(AGY_ID)
      expect(bridge.get(AGY_ID).rename).to_be_nil()
    end)

    it("names the running launch and its settings file again on a toggle, until the terminal closes", function()
      local tab = vim.api.nvim_get_current_tabpage()
      local buf = vim.api.nvim_create_buf(false, true)
      local _, env1 = launch.build("", ctx({ for_tab = true }))
      local first = env1.CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID
      launch.tab_started(tab, buf)

      -- Before the first prompt: the placeholder launch, not another one.
      local cmd2, env2 = launch.build("", ctx({ for_tab = true }))
      expect(env2.CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID).to_be(first)
      expect(#written_settings).to_be(1)
      assert_contains(cmd2, written_settings[1].path)

      -- After it: still that launch (its process runs), now naming the conversation.
      bridge.ingest_title(vim.json.encode({ conversation_id = AGY_ID, agent_state = "idle" }), tab, "", first)
      local cmd3, env3 = launch.build("", ctx({ for_tab = true }))
      expect(env3.CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID).to_be(first)
      expect(#written_settings).to_be(1)
      assert_contains(cmd3, "--conversation " .. AGY_ID)

      -- The terminal closed: the next build is a launch of its own.
      launch.ended(first, { tab = tab })
      local _, env4 = launch.build("", ctx({ for_tab = true }))
      assert.are_not.equal(first, env4.CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID)
      expect(#written_settings).to_be(2)
    end)

    it("resumes a persisted tab conversation from session_state when present on disk", function()
      local tab = vim.api.nvim_get_current_tabpage()
      session_state.setup({ session_persistence = "external" })
      antigravity._exists = function(path)
        return path:find(AGY_ID_2, 1, true) ~= nil
      end
      session_state.note_session_id(tab, AGY_ID_2, "/proj")

      local cmd = launch.build("", ctx({ for_tab = true }))
      assert_contains(cmd, "--conversation " .. AGY_ID_2)
    end)
  end)
end)
