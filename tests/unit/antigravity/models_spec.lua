-- luacheck: globals expect
require("tests.busted_setup")

describe("Antigravity models", function()
  local agy, models

  before_each(function()
    for _, name in ipairs({
      "claude_agents.antigravity",
      "claude_agents.antigravity.models",
    }) do
      package.loaded[name] = nil
    end
    vim.trim = vim.trim or function(s)
      return s:match("^%s*(.-)%s*$")
    end
    agy = require("claude_agents.antigravity")
    agy.setup({ antigravity = { cmd = "agy", model_timeout_ms = 5000 } })
    models = require("claude_agents.antigravity.models")
  end)

  describe("parse", function()
    it("parses tab-separated id and display name lines and deduplicates", function()
      local out = table.concat({
        "gemini-2.5-pro\tGemini 2.5 Pro",
        "claude-sonnet-4-5\tClaude Sonnet 4.5",
        "",
        "gemini-2.5-pro\tGemini 2.5 Pro",
        "\27[32mgemini-2.5-flash\27[0m\tGemini 2.5 Flash",
      }, "\n")
      local parsed = models.parse(out)
      expect(#parsed).to_be(3)
      expect(parsed[1].id).to_be("gemini-2.5-pro")
      expect(parsed[1].name).to_be("Gemini 2.5 Pro")
      expect(parsed[2].id).to_be("claude-sonnet-4-5")
      expect(parsed[3].id).to_be("gemini-2.5-flash")
      expect(parsed[3].name).to_be("Gemini 2.5 Flash")
    end)

    it("accepts bare single-token model ids and skips multi-word noise", function()
      local parsed = models.parse("Fetching models...\ngemini-3-pro\n")
      expect(#parsed).to_be(1)
      expect(parsed[1].id).to_be("gemini-3-pro")
      expect(parsed[1].name).to_be("gemini-3-pro")
    end)
  end)

  describe("list", function()
    it("runs agy models with configured timeout and returns parsed models", function()
      vim.fn.executable = function(exe)
        return exe == "agy" and 1 or 0
      end
      local seen_argv, seen_timeout
      models._run_async = function(argv, timeout_ms, cb)
        seen_argv = argv
        seen_timeout = timeout_ms
        cb(0, "gemini-2.5-pro\tGemini 2.5 Pro\ngemini-2.5-flash\tGemini 2.5 Flash\n", "")
      end

      local got_err, got_models
      models.list(function(err, list)
        got_err = err
        got_models = list
      end)

      expect(got_err).to_be_nil()
      assert.are.same({ "agy", "models" }, seen_argv)
      expect(seen_timeout).to_be(5000)
      expect(#got_models).to_be(2)
      expect(got_models[1].id).to_be("gemini-2.5-pro")
    end)

    it("returns an error when agy is unavailable or exits non-zero", function()
      vim.fn.executable = function()
        return 0
      end
      local got_err
      models.list(function(err)
        got_err = err
      end)
      assert_contains(got_err, "not found")

      vim.fn.executable = function()
        return 1
      end
      models._run_async = function(_, _, cb)
        cb(1, "", "auth required\n")
      end
      models.list(function(err)
        got_err = err
      end)
      assert_contains(got_err, "auth required")
    end)

    it("restarts a running Antigravity tab via terminal.restart_with instead of terminal.close", function()
      local CID = "11111111-1111-4111-8111-111111111111"
      local closed, restarted_args, restarted_opts = false, nil, nil
      vim.fn.executable = function(exe)
        return exe == "agy" and 1 or 0
      end
      models._run_async = function(_, _, cb)
        cb(0, "gemini-3.1-pro\tGemini 3.1 Pro\n", "")
      end
      local real_select = vim.ui and vim.ui.select
      vim.ui = vim.ui or {}
      vim.ui.select = function(items, _, on_choice)
        on_choice(items[1])
      end
      local real_tab_valid = vim.api.nvim_tabpage_is_valid
      local real_set_tab = vim.api.nvim_set_current_tabpage
      vim.api.nvim_tabpage_is_valid = function()
        return true
      end
      vim.api.nvim_set_current_tabpage = function() end

      package.loaded["claude_agents.terminal"] = {
        is_running = function()
          return true
        end,
        close = function()
          closed = true
        end,
        restart_with = function(args, opts)
          restarted_args = args
          restarted_opts = opts
        end,
        open = function() end,
      }
      package.loaded["claude_agents.antigravity.launch"] = {
        tab_session = function()
          return CID
        end,
      }
      package.loaded["claude_agents.profiles"] = {
        of_tab = function()
          return "Antigravity"
        end,
      }
      package.loaded["claude_agents"] = nil
      local main = require("claude_agents")
      main._open_antigravity_with_model(nil)

      vim.ui.select = real_select
      vim.api.nvim_tabpage_is_valid = real_tab_valid
      vim.api.nvim_set_current_tabpage = real_set_tab
      package.loaded["claude_agents.terminal"] = nil
      package.loaded["claude_agents.antigravity.launch"] = nil
      package.loaded["claude_agents.profiles"] = nil
      package.loaded["claude_agents"] = nil

      assert.is_false(closed)
      expect(restarted_args).to_be("--conversation " .. CID)
      expect(restarted_opts.model).to_be("gemini-3.1-pro")
      expect(restarted_opts.profile).to_be("Antigravity")
      assert.is_true(restarted_opts.keep_session)
    end)
  end)
end)
