-- luacheck: globals expect
require("tests.busted_setup")

-- Choosing Antigravity: the config that asks for it, the profiles that carry
-- it, how its UUIDv4 conversations are told apart from Claude Code's, and how
-- a launch decides which of the four CLIs it runs.
describe("choosing Antigravity", function()
  local config, profiles, backend, antigravity

  local CLAUDE_ID = "8009fbf1-b1e9-4835-9e73-6cc99071363a"
  local CODEX_ID = "01a1da5a-a624-7512-81aa-170b29a20124"
  local OPENCODE_ID = "ses_e2609e37dffeGplWP0Fp7RkXDW"
  local AGY_ID = "11111111-1111-4111-8111-111111111111"
  local AGY_PENDING = "agy_pending_1"

  before_each(function()
    for _, name in ipairs({
      "coding_agents.config",
      "coding_agents.profiles",
      "coding_agents.profile_menu",
      "coding_agents.backend",
      "coding_agents.opencode",
      "coding_agents.codex",
      "coding_agents.antigravity",
      "coding_agents.session_state",
      "coding_agents.status",
    }) do
      package.loaded[name] = nil
    end
    config = require("coding_agents.config")
    profiles = require("coding_agents.profiles")
    backend = require("coding_agents.backend")
    antigravity = require("coding_agents.antigravity")
    antigravity._exists = function()
      return false
    end
    profiles._io = {
      read = function() end,
      write = function()
        return true
      end,
      stat = function() end,
    }
  end)

  describe("config", function()
    local function valid(overrides)
      local cfg = vim.deepcopy(config.defaults)
      cfg.terminal = { split_side = "right", split_width_percentage = 0.3, provider = "auto" }
      for key, value in pairs(overrides) do
        cfg[key] = value
      end
      return pcall(config.validate, cfg)
    end

    it("accepts Antigravity as the backend, with a command of its own", function()
      expect(config.defaults.antigravity.cmd).to_be("agy")
      expect(config.defaults.antigravity.model_timeout_ms).to_be(15000)
      assert.is_true(valid({ backend = "antigravity" }))
      assert.is_true(valid({ antigravity = { cmd = "/opt/homebrew/bin/agy", model_timeout_ms = 5000 } }))
      assert.is_false(valid({ antigravity = { cmd = "" } }))
      assert.is_false(valid({ antigravity = { model_timeout_ms = 0 } }))
      assert.is_false(valid({ antigravity = "agy" }))
      assert.is_false(valid({ backend = "gemini" }))
    end)

    it("checks Antigravity's status icons like Claude's", function()
      assert.is_true(valid({ status = { antigravity_icons = { busy = { "a", "b" }, idle = "·" } } }))
      assert.is_false(valid({ status = { antigravity_icons = { busy = {} } } }))
      assert.is_false(valid({ status = { antigravity_icons = { spinning = "x" } } }))
    end)

    it("holds an Antigravity profile to Antigravity's fields", function()
      assert.is_true(pcall(config.validate_profiles, {
        list = {
          {
            name = "neon",
            backend = "antigravity",
            model = "gemini-4-neon-high",
            effort = "xhigh",
            mode = "plan",
            agent = "default",
            args = "--sandbox",
            env = { A = "1" },
            mark = "✦",
          },
        },
      }))
      assert.is_false(
        pcall(config.validate_profiles, { list = { { name = "ag", backend = "antigravity", auth = "api" } } })
      )
      assert.is_false(
        pcall(config.validate_profiles, { list = { { name = "ag", backend = "antigravity", keychain = "default" } } })
      )
      assert.is_false(
        pcall(config.validate_profiles, { list = { { name = "ag", backend = "antigravity", effort = "turbo" } } })
      )
      assert.is_false(
        pcall(config.validate_profiles, { list = { { name = "ag", backend = "antigravity", mode = "yolo" } } })
      )
      assert.is_false(
        pcall(config.validate_profiles, { list = { { name = "ag", backend = "antigravity", model = "" } } })
      )
      assert.is_false(
        pcall(config.validate_profiles, { list = { { name = "ag", backend = "antigravity", agent = "" } } })
      )
      -- Effort and mode are rejected on other backends.
      assert.is_false(
        pcall(config.validate_profiles, { list = { { name = "cl", auth = "subscription", effort = "high" } } })
      )
      assert.is_false(pcall(config.validate_profiles, { list = { { name = "cx", backend = "codex", mode = "plan" } } }))
      assert.is_false(
        pcall(config.validate_profiles, { list = { { name = "oc", backend = "opencode", effort = "low" } } })
      )
    end)
  end)

  describe("ids and disambiguation", function()
    it("keeps backend.of pure (zero fs_stat calls) while backend.resolve checks disk on cold resume", function()
      local stat_calls = 0
      antigravity._exists = function(path)
        stat_calls = stat_calls + 1
        return path:find(AGY_ID, 1, true) ~= nil and path:sub(-3) == ".db"
      end

      -- backend.of is pure O(1): never touches disk for unknown UUIDv4s.
      expect(backend.of(CLAUDE_ID)).to_be("claude")
      expect(backend.of(AGY_ID)).to_be("claude")
      expect(backend.of(CODEX_ID)).to_be("codex")
      expect(backend.of(OPENCODE_ID)).to_be("opencode")
      expect(stat_calls).to_be(0)

      -- Pending pre-prompt placeholder is always Antigravity without disk I/O.
      expect(backend.of(AGY_PENDING)).to_be("antigravity")
      assert.is_true(antigravity.is_pending_id(AGY_PENDING))
      assert.is_false(antigravity.is_pending_id(AGY_ID))
      expect(stat_calls).to_be(0)

      -- Remembered live UUIDv4 classifies as Antigravity without touching disk.
      antigravity.remember_id(AGY_ID)
      expect(backend.of(AGY_ID)).to_be("antigravity")
      expect(backend.of(CLAUDE_ID)).to_be("claude")
      expect(stat_calls).to_be(0)
      antigravity.forget_id(AGY_ID)
      expect(backend.of(AGY_ID)).to_be("claude")

      -- Cold-start backend.resolve checks disk via is_conversation_id and caches the hit.
      expect(backend.resolve({ cmd_args = "--resume " .. AGY_ID })).to_be("antigravity")
      assert.is_true(stat_calls > 0)
      expect(backend.of(AGY_ID)).to_be("antigravity")
      expect(backend.of(CLAUDE_ID)).to_be("claude")
      -- UUIDv7 stays Codex even if _exists were true.
      assert.is_false(antigravity.is_uuid(CODEX_ID))
      expect(backend.of(CODEX_ID)).to_be("codex")
    end)

    it("resolves home purely from HOME/USERPROFILE without calling vim.fn.expand", function()
      local real_getenv = os.getenv
      local real_expand = vim.fn.expand
      local expand_called = false
      vim.fn.expand = function()
        expand_called = true
        return "/should-not-run"
      end
      os.getenv = function(name) -- luacheck: ignore 122
        if name == "CODING_AGENTS_ANTIGRAVITY_HOME" then
          return nil
        end
        if name == "HOME" then
          return "/pure-home/"
        end
        return real_getenv(name)
      end
      local ok, home_path = pcall(antigravity.home)
      os.getenv = real_getenv -- luacheck: ignore 122
      vim.fn.expand = real_expand
      assert.is_true(ok)
      expect(home_path).to_be("/pure-home/.gemini/antigravity-cli")
      assert.is_false(expand_called)
    end)

    it("names Antigravity in messages and carries its mark", function()
      expect(backend.label("antigravity")).to_be("Antigravity")
      expect(antigravity.MARK).to_be("✦")
    end)

    it("prefers transcript_full.jsonl over transcript.jsonl under Antigravity's home", function()
      local real_getenv = os.getenv
      os.getenv = function(name) -- luacheck: ignore 122
        if name == "CODING_AGENTS_ANTIGRAVITY_HOME" then
          return "/ag-home/"
        end
        return real_getenv(name)
      end
      local full = "/ag-home/brain/" .. AGY_ID .. "/.system_generated/logs/transcript_full.jsonl"
      local compact = "/ag-home/brain/" .. AGY_ID .. "/.system_generated/logs/transcript.jsonl"
      antigravity._exists = function(p)
        return p == full or p == compact
      end
      expect(antigravity.transcript_path(AGY_ID)).to_be(full)

      antigravity._exists = function(p)
        return p == compact
      end
      expect(antigravity.transcript_path(AGY_ID)).to_be(compact)

      antigravity._exists = function()
        return false
      end
      expect(antigravity.transcript_path(AGY_ID)).to_be_nil()
      expect(antigravity.transcript_path(CODEX_ID)).to_be_nil()
      os.getenv = real_getenv -- luacheck: ignore 122
    end)
  end)

  describe("profiles", function()
    it("offers Antigravity among the built-ins when agy is installed, on key g", function()
      profiles._executable = function()
        return true
      end
      local names = {}
      for _, entry in ipairs(profiles.builtin_list({})) do
        names[#names + 1] = entry.name .. "=" .. (entry.key or "")
      end
      expect(table.concat(names, ",")).to_be("subscription=s,API key=a,OpenCode=o,Codex=c,Antigravity=g")
    end)

    it("offers it when it is the backend, and leaves Claude's out when only agy is installed", function()
      profiles._executable = function(exe)
        return exe == "agy"
      end
      local list = profiles.builtin_list({ backend = "antigravity" })
      expect(#list).to_be(1)
      expect(list[1].backend).to_be("antigravity")
      expect(list[1].key).to_be("g")
      local claude_list = profiles.builtin_list({})
      expect(claude_list[1].name).to_be("subscription")
      expect(claude_list[#claude_list].backend).to_be("antigravity")
    end)

    it("tells the backend of an Antigravity profile", function()
      expect(profiles.backend({ name = "ag", backend = "antigravity" })).to_be("antigravity")
    end)

    it("finds an Antigravity conversation from --conversation or --resume", function()
      local id, explicit = profiles.session_of_argv({ "agy", "--conversation", AGY_ID })
      expect(id).to_be(AGY_ID)
      expect(explicit).to_be("antigravity")

      local id2, explicit2 = profiles.session_of_argv({ "--conversation=" .. AGY_ID })
      expect(id2).to_be(AGY_ID)
      expect(explicit2).to_be("antigravity")

      local id3, explicit3 = profiles.session_of_argv({ "--resume", AGY_ID })
      expect(id3).to_be(AGY_ID)
      expect(explicit3).to_be_nil()
    end)

    it(
      "gives an Antigravity launch its model, effort, mode, agent, args and env without blanking Claude keys",
      function()
        local parts = profiles.launch_parts({
          name = "neon",
          backend = "antigravity",
          model = "gemini-4-neon-high",
          effort = "xhigh",
          mode = "plan",
          agent = "architect",
          args = "--sandbox",
          env = { FOO = "bar" },
        }, {})
        expect(parts.model).to_be("gemini-4-neon-high")
        expect(parts.effort).to_be("xhigh")
        expect(parts.mode).to_be("plan")
        expect(parts.agent).to_be("architect")
        expect(parts.args).to_be("--sandbox")
        expect(parts.env.FOO).to_be("bar")
        expect(parts.env.ANTHROPIC_API_KEY).to_be_nil()
        expect(parts.settings).to_be_nil()
      end
    )

    it("renders Antigravity profile details in the profile menu trailer", function()
      local menu = require("coding_agents.profile_menu")
      local lines = menu.render({
        {
          name = "Neon Plan",
          key = "n",
          backend = "antigravity",
          model = "gemini-4-neon-high",
          effort = "xhigh",
          mode = "plan",
        },
      }, {})
      assert_contains(table.concat(lines, "\n"), "Antigravity · gemini-4-neon-high · xhigh · plan")
    end)
  end)

  describe("backend.resolve", function()
    before_each(function()
      profiles._executable = function()
        return true
      end
      profiles.setup({})
      backend.setup({})
    end)

    it("follows the backend option and profile override", function()
      backend.setup({ backend = "antigravity" })
      expect(backend.default()).to_be("antigravity")
      expect(backend.resolve({})).to_be("antigravity")
      expect(backend.resolve({ profile = "subscription" })).to_be("claude")
      backend.setup({ backend = "claude" })
      expect(backend.resolve({ profile = "Antigravity" })).to_be("antigravity")
    end)

    it("routes --conversation and known Antigravity ids to Antigravity", function()
      expect(backend.resolve({ cmd_args = "--conversation " .. AGY_ID })).to_be("antigravity")
      antigravity.remember_id(AGY_ID)
      expect(backend.resolve({ session_id = AGY_ID })).to_be("antigravity")
      expect(backend.resolve({ cmd_args = "--resume " .. AGY_ID })).to_be("antigravity")
      backend.setup({ backend = "antigravity" })
      expect(backend.resolve({ cmd_args = "--resume " .. CLAUDE_ID })).to_be("claude")
      expect(backend.resolve({ session_id = CODEX_ID })).to_be("codex")
      expect(backend.resolve({ session_id = OPENCODE_ID })).to_be("opencode")
    end)

    it("lets a default profile pick Antigravity", function()
      profiles.setup({ profiles = { default = "Antigravity" } })
      expect(backend.resolve({})).to_be("antigravity")
    end)
  end)

  describe("session persistence", function()
    local session_state

    before_each(function()
      session_state = require("coding_agents.session_state")
      session_state.reset()
      session_state.setup({ session_persistence = "external" })
      antigravity._exists = function(path)
        return path:find(AGY_ID, 1, true) ~= nil
      end
    end)

    it("starts a fresh Claude conversation when a tab that held Antigravity launches Claude", function()
      local tab = vim.api.nvim_get_current_tabpage()
      session_state.note_session_id(tab, AGY_ID, "/proj")
      local args = session_state.launch_args("claude", "/proj")
      assert_contains(args, "--session-id ")
      assert_not_contains(args, AGY_ID)
      expect(session_state.get(tab).fallback).to_be(AGY_ID)
    end)

    it("returns a resumable Antigravity id for the tab and nil for another CLI or missing db", function()
      local tab = vim.api.nvim_get_current_tabpage()
      session_state.note_session_id(tab, AGY_ID, "/proj")
      expect(session_state.antigravity_session(tab, "/proj")).to_be(AGY_ID)

      session_state.note_session_id(tab, CLAUDE_ID, "/proj")
      expect(session_state.antigravity_session(tab, "/proj")).to_be_nil()

      session_state.note_session_id(tab, AGY_PENDING, "/proj")
      expect(session_state.antigravity_session(tab, "/proj")).to_be_nil()
    end)
  end)

  describe("status icons", function()
    it("draws a busy Antigravity conversation with Antigravity's spinner and honors antigravity_icons", function()
      local status = require("coding_agents.status")
      antigravity.remember_id(AGY_ID)
      status.setup({ status = { icons = { busy = "●" } } })
      expect(status.icon_for_state("busy", CLAUDE_ID)).to_be("●")
      local is_frame = false
      local icon = status.icon_for_state("busy", AGY_ID)
      for _, frame in ipairs(status.ANTIGRAVITY_SPINNER) do
        is_frame = is_frame or frame == icon
      end
      assert.is_true(is_frame)
      assert.is_true(status.is_animated("busy", AGY_ID))
      expect(status.icon_for_state("idle", AGY_ID)).to_be(status.icon_for_state("idle", nil))

      status.setup({ status = { antigravity_icons = { busy = "✦" } } })
      expect(status.icon_for_state("busy", AGY_ID)).to_be("✦")
      -- Other backends' icon overrides do not affect Antigravity.
      status.setup({ status = { codex_icons = { busy = "⬡" }, opencode_icons = { busy = "◇" } } })
      assert.are_not.equal("⬡", status.icon_for_state("busy", AGY_ID))
      assert.are_not.equal("◇", status.icon_for_state("busy", AGY_ID))
    end)
  end)
end)
