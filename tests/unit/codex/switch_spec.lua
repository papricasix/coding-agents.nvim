-- luacheck: globals expect
require("tests.busted_setup")

-- Choosing Codex: the config that asks for it, the profiles that carry it, how
-- its conversations are told from Claude's and OpenCode's, and how a launch
-- decides which of the three CLIs it runs.
describe("choosing Codex", function()
  local config, profiles, backend, codex

  -- Ids as each CLI mints them: Claude's (and the plugin's for Claude) are
  -- version 4 UUIDs, Codex's version 7, OpenCode's `ses_…`.
  local CLAUDE_ID = "8009fbf1-b1e9-4835-9e73-6cc99071363a"
  local CODEX_ID = "01a1da5a-a624-7512-81aa-170b29a20124"
  local OPENCODE_ID = "ses_e2609e37dffeGplWP0Fp7RkXDW"

  before_each(function()
    for _, name in ipairs({
      "claude_agents.config",
      "claude_agents.profiles",
      "claude_agents.backend",
      "claude_agents.opencode",
      "claude_agents.codex",
      "claude_agents.session_state",
      "claude_agents.status",
    }) do
      package.loaded[name] = nil
    end
    config = require("claude_agents.config")
    profiles = require("claude_agents.profiles")
    backend = require("claude_agents.backend")
    codex = require("claude_agents.codex")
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

    it("accepts Codex as the backend, with a command of its own", function()
      expect(config.defaults.codex.cmd).to_be("codex")
      assert.is_true(valid({ backend = "codex" }))
      assert.is_true(valid({ codex = { cmd = "/opt/bin/codex" } }))
      assert.is_false(valid({ codex = { cmd = "" } }))
      assert.is_false(valid({ codex = "codex" }))
      assert.is_false(valid({ backend = "openai" }))
    end)

    it("checks Codex's status icons like Claude's", function()
      assert.is_true(valid({ status = { codex_icons = { busy = { "a", "b" }, idle = "·" } } }))
      assert.is_false(valid({ status = { codex_icons = { busy = {} } } }))
      assert.is_false(valid({ status = { codex_icons = { spinning = "x" } } }))
    end)

    it("holds a Codex profile to Codex's fields", function()
      assert.is_true(pcall(config.validate_profiles, {
        list = { { name = "cx", backend = "codex", model = "gpt-6-luna", args = "--search", env = { A = "1" } } },
      }))
      assert.is_false(pcall(config.validate_profiles, { list = { { name = "cx", backend = "codex", auth = "api" } } }))
      assert.is_false(
        pcall(config.validate_profiles, { list = { { name = "cx", backend = "codex", keychain = "default" } } })
      )
      assert.is_false(
        pcall(config.validate_profiles, { list = { { name = "cx", backend = "codex", agent = "plan" } } })
      )
      assert.is_false(pcall(config.validate_profiles, { list = { { name = "cx", backend = "codex", model = "" } } }))
    end)

    it("takes Codex's effort, approval and sandbox in Codex's own words", function()
      local function codex_profile(fields)
        local profile = { name = "cx", backend = "codex" }
        for key, value in pairs(fields) do
          profile[key] = value
        end
        return pcall(config.validate_profiles, { list = { profile } })
      end
      -- Effort is whatever the model advertises, so any word goes.
      assert.is_true(codex_profile({ effort = "minimal" }))
      assert.is_true(codex_profile({ effort = "xhigh" }))
      assert.is_false(codex_profile({ effort = "" }))
      for _, approval in ipairs({ "untrusted", "on-request", "never" }) do
        assert.is_true(codex_profile({ approval = approval }))
      end
      for _, sandbox in ipairs({ "read-only", "workspace-write", "danger-full-access" }) do
        assert.is_true(codex_profile({ sandbox = sandbox }))
      end
      local ok, err = codex_profile({ approval = "on-failure" })
      assert.is_false(ok)
      assert_contains(tostring(err), 'approval must be "untrusted", "on-request" or "never"')
      ok, err = codex_profile({ sandbox = "full" })
      assert.is_false(ok)
      assert_contains(tostring(err), 'sandbox must be "read-only", "workspace-write" or "danger-full-access"')
    end)

    it("keeps Antigravity's effort to its words, and Codex's approval and sandbox to Codex", function()
      local function valid_profile(profile)
        return pcall(config.validate_profiles, { list = { profile } })
      end
      assert.is_true(valid_profile({ name = "ag", backend = "antigravity", effort = "max" }))
      assert.is_false(valid_profile({ name = "ag", backend = "antigravity", effort = "minimal" }))
      local ok, err = valid_profile({ name = "ag", backend = "antigravity", sandbox = "read-only" })
      assert.is_false(ok)
      assert_contains(tostring(err), "sandbox is for Codex profiles")
      ok, err = valid_profile({ name = "c", auth = "subscription", approval = "never" })
      assert.is_false(ok)
      assert_contains(tostring(err), "approval is for Codex profiles")
      ok, err = valid_profile({ name = "c", auth = "subscription", effort = "low" })
      assert.is_false(ok)
      assert_contains(tostring(err), "effort is for Codex or Antigravity profiles")
    end)
  end)

  describe("ids", function()
    it("tells each CLI's conversations apart", function()
      expect(backend.of(CLAUDE_ID)).to_be("claude")
      expect(backend.of(CODEX_ID)).to_be("codex")
      expect(backend.of(OPENCODE_ID)).to_be("opencode")
      expect(backend.of("not-an-id")).to_be_nil()
      expect(backend.of(nil)).to_be_nil()
      assert.is_true(codex.is_thread_id(CODEX_ID))
      assert.is_false(codex.is_thread_id(CLAUDE_ID))
      assert.is_false(codex.is_thread_id(CODEX_ID .. "0"))
    end)

    it("names each backend in messages", function()
      expect(backend.label("claude")).to_be("Claude")
      expect(backend.label("opencode")).to_be("OpenCode")
      expect(backend.label("codex")).to_be("Codex")
      expect(backend.label(nil)).to_be("Claude")
    end)

    it("finds a thread's rollout under Codex's home", function()
      package.loaded["claude_agents.codex.rollouts"] = nil
      local rollouts = require("claude_agents.codex.rollouts")
      local tree = {
        ["/cx/sessions"] = { { name = "2026", type = "directory" } },
        ["/cx/sessions/2026"] = { { name = "11", type = "directory" } },
        ["/cx/sessions/2026/11"] = { { name = "14", type = "directory" } },
        ["/cx/sessions/2026/11/14"] = {
          { name = "rollout-2026-11-14T14-58-56-" .. CODEX_ID .. ".jsonl", type = "file" },
        },
      }
      rollouts._io.scandir = function(dir)
        return tree[dir]
      end
      rollouts._io.stamp = function(path)
        return (tree[path] or path:match("%.jsonl$")) and "1" or nil
      end
      local real_getenv = os.getenv
      os.getenv = function(name) -- luacheck: ignore 122
        if name == "CODEX_HOME" then
          return "/cx/"
        end
        return real_getenv(name)
      end
      local path = codex.rollout_path(CODEX_ID)
      local none = codex.rollout_path(CLAUDE_ID)
      os.getenv = real_getenv -- luacheck: ignore 122
      package.loaded["claude_agents.codex.rollouts"] = nil
      expect(path).to_be("/cx/sessions/2026/11/14/rollout-2026-11-14T14-58-56-" .. CODEX_ID .. ".jsonl")
      expect(none).to_be_nil()
    end)
  end)

  describe("profiles", function()
    it("offers Codex among the built-ins when it is installed, beside the others", function()
      profiles._executable = function()
        return true
      end
      local names = {}
      for _, entry in ipairs(profiles.builtin_list({})) do
        names[#names + 1] = entry.name .. "=" .. (entry.key or "")
      end
      expect(table.concat(names, ",")).to_be("subscription=s,API key=a,OpenCode=o,Codex=c,Antigravity=g")
    end)

    it("offers it when it is the backend, and leaves Claude's out when only Codex is there", function()
      profiles._executable = function(exe)
        return exe == "codex"
      end
      local list = profiles.builtin_list({ backend = "codex" })
      expect(#list).to_be(1)
      expect(list[1].backend).to_be("codex")
      -- Claude as the backend keeps its own profiles, installed or not.
      local claude_list = profiles.builtin_list({})
      expect(claude_list[1].name).to_be("subscription")
      expect(claude_list[#claude_list].backend).to_be("codex")
    end)

    it("tells the backend of a profile", function()
      expect(profiles.backend({ name = "x", backend = "codex" })).to_be("codex")
      expect(profiles.backend({ name = "y", backend = "opencode" })).to_be("opencode")
      expect(profiles.backend({ name = "z", auth = "api" })).to_be("claude")
    end)

    it("finds a Codex conversation on a command line, as Claude's flag or Codex's subcommand", function()
      expect(profiles.session_of_argv({ "codex", "resume", CODEX_ID })).to_be(CODEX_ID)
      expect(profiles.session_of_argv({ "codex", "fork", CODEX_ID, "--remote", "unix:///x" })).to_be(CODEX_ID)
      expect(profiles.session_of_argv({ "--resume", CODEX_ID })).to_be(CODEX_ID)
      -- A prompt that happens to start with "resume" names no conversation.
      expect(profiles.session_of_argv({ "claude", "resume", CLAUDE_ID })).to_be_nil()
    end)

    it("gives a Codex launch its model, arguments and environment, and blanks nothing", function()
      local parts = profiles.launch_parts(
        { name = "cx", backend = "codex", model = "gpt-6-luna", args = "--search", env = { A = "1" } },
        {}
      )
      expect(parts.model).to_be("gpt-6-luna")
      expect(parts.args).to_be("--search")
      expect(parts.env.A).to_be("1")
      expect(parts.env.ANTHROPIC_API_KEY).to_be_nil()
      expect(parts.settings).to_be_nil()
      expect(profiles.launch_parts({ name = "cx", backend = "codex" }, {}).model).to_be_nil()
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

    it("follows the backend option", function()
      backend.setup({ backend = "codex" })
      expect(backend.default()).to_be("codex")
      expect(backend.resolve({})).to_be("codex")
      backend.setup({ backend = "something else" })
      expect(backend.resolve({})).to_be("claude")
    end)

    it("lets a profile pick Codex, or another CLI over it", function()
      expect(backend.resolve({ profile = "Codex" })).to_be("codex")
      backend.setup({ backend = "codex" })
      expect(backend.resolve({ profile = "subscription" })).to_be("claude")
      expect(backend.resolve({ profile = "OpenCode" })).to_be("opencode")
    end)

    it("continues a conversation in the CLI that holds it", function()
      expect(backend.resolve({ session_id = CODEX_ID })).to_be("codex")
      expect(backend.resolve({ cmd_args = "--resume " .. CODEX_ID })).to_be("codex")
      backend.setup({ backend = "codex" })
      expect(backend.resolve({ cmd_args = "--resume " .. CLAUDE_ID })).to_be("claude")
      expect(backend.resolve({ session_id = OPENCODE_ID })).to_be("opencode")
    end)

    it("lets a default profile decide plain launches", function()
      profiles.setup({ profiles = { default = "Codex" } })
      expect(backend.resolve({})).to_be("codex")
    end)
  end)

  describe("session persistence", function()
    local session_state

    before_each(function()
      session_state = require("claude_agents.session_state")
      session_state.reset()
      session_state.setup({ session_persistence = "external" })
      codex.rollout_path = function(id)
        return id == CODEX_ID and ("/cx/rollout-" .. id .. ".jsonl") or nil
      end
    end)

    it("starts a Claude conversation when a tab that had Codex's launches Claude", function()
      local tab = vim.api.nvim_get_current_tabpage()
      session_state.note_session_id(tab, CODEX_ID, "/proj")
      local args = session_state.launch_args("claude", "/proj")
      assert_contains(args, "--session-id ")
      assert_not_contains(args, CODEX_ID)
      expect(session_state.get(tab).fallback).to_be(CODEX_ID)
    end)
  end)

  describe("status icons", function()
    it("draws a busy Codex conversation with Codex's own spinner", function()
      local status = require("claude_agents.status")
      status.setup({ status = { icons = { busy = "●" } } })
      expect(status.icon_for_state("busy", CLAUDE_ID)).to_be("●")
      local is_frame = false
      local icon = status.icon_for_state("busy", CODEX_ID)
      for _, frame in ipairs(status.CODEX_SPINNER) do
        is_frame = is_frame or frame == icon
      end
      assert.is_true(is_frame)
      assert.is_true(status.is_animated("busy", CODEX_ID))
      expect(status.icon_for_state("idle", CODEX_ID)).to_be(status.icon_for_state("idle", nil))
      status.setup({ status = { codex_icons = { busy = "⬡" } } })
      expect(status.icon_for_state("busy", CODEX_ID)).to_be("⬡")
      -- OpenCode's own setting does not reach Codex's conversations.
      status.setup({ status = { opencode_icons = { busy = "◇" } } })
      assert.are_not.equal("◇", status.icon_for_state("busy", CODEX_ID))
    end)
  end)
end)
