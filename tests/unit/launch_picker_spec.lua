-- luacheck: globals expect
require("tests.busted_setup")

describe("launch_picker", function()
  local picker
  local saved
  local modules = {
    "coding_agents.launch_picker",
    "coding_agents.model_catalog",
    "coding_agents.backend",
  }

  local function press(buf, mode, lhs)
    local entry = vim._buf_keymaps[buf] and vim._buf_keymaps[buf][mode] and vim._buf_keymaps[buf][mode][lhs]
    assert(entry, "no " .. mode .. " mapping for " .. lhs)
    entry.rhs()
  end

  before_each(function()
    if vim and vim._mock and vim._mock.reset then
      vim._mock.reset()
    end
    saved = {}
    for _, name in ipairs(modules) do
      saved[name] = package.loaded[name]
      package.loaded[name] = nil
    end
    picker = require("coding_agents.launch_picker")
  end)

  after_each(function()
    if picker and picker.is_open() then
      picker.close(true)
    end
    for _, name in ipairs(modules) do
      package.loaded[name] = saved[name]
    end
  end)

  describe("filter_rows", function()
    local models = {
      { id = "opus", name = "Claude Opus (Latest)", value = "opus" },
      { id = "sonnet[1m]", name = "Claude Sonnet (Latest, 1M context)", value = "sonnet[1m]" },
      { id = "haiku", name = "Claude Haiku (Latest)", value = "haiku" },
    }

    it("prepends (default) when query is empty and shows profile default when configured", function()
      local rows = picker.filter_rows({ name = "sub", auth = "subscription" }, models, "")
      expect(#rows).to_be(4)
      expect(rows[1].kind).to_be("default")
      expect(rows[1].label).to_be("(default)")

      local with_prof = picker.filter_rows({ name = "sub", auth = "subscription", model = "opus" }, models, "")
      expect(with_prof[1].label).to_be("(profile default)")
      expect(with_prof[1].detail).to_be("opus")
    end)

    it("filters by case-insensitive whitespace-separated tokens across id and name", function()
      local rows = picker.filter_rows({ name = "sub", auth = "subscription" }, models, "sonnet 1m")
      expect(#rows).to_be(1)
      expect(rows[1].kind).to_be("model")
      expect(rows[1].label).to_be("sonnet[1m]")
    end)
  end)

  describe("build_effort_bar", function()
    local agy_efforts = {
      { value = "low", label = "low" },
      { value = "medium", label = "medium" },
      { value = "high", label = "high" },
      { value = "xhigh", label = "xhigh" },
      { value = "max", label = "max" },
    }

    it("draws empty segments at default and filled segments up to the active level", function()
      local lines_def = picker.build_effort_bar(agy_efforts, nil, { name = "Antigravity" }, nil, 0, 70)
      expect(lines_def[1]:find("░░░ ░░░ ░░░ ░░░ ░░░", 1, true) ~= nil).to_be_true()
      expect(lines_def[1]:find("default", 1, true) ~= nil).to_be_true()
      expect(lines_def[2]:find("low · medium · high · xhigh · max", 1, true) ~= nil).to_be_true()

      local lines_high = picker.build_effort_bar(agy_efforts, "high", { name = "Antigravity" }, nil, 0, 70)
      expect(lines_high[1]:find("███ ███ ███ ░░░ ░░░", 1, true) ~= nil).to_be_true()
      expect(lines_high[1]:find("▶  high", 1, true) ~= nil).to_be_true()
    end)

    it("shows Codex model default effort hint and active level description", function()
      local codex_efforts = {
        { value = "low", label = "low", description = "Fast responses" },
        { value = "high", label = "high", description = "Greater reasoning depth" },
      }
      local item = { id = "gpt-6.1-sol", default_effort = "low", efforts = codex_efforts }
      local lines_def = picker.build_effort_bar(codex_efforts, nil, { name = "Codex" }, item, 0, 70)
      expect(lines_def[1]:find("default (low)", 1, true) ~= nil).to_be_true()

      local lines_high = picker.build_effort_bar(codex_efforts, "high", { name = "Codex" }, item, 0, 70)
      expect(lines_high[2]:find("Greater reasoning depth", 1, true) ~= nil).to_be_true()
    end)
  end)

  describe("interactive flow", function()
    it("opens for Antigravity, steps effort and model, and launches on <CR>", function()
      local fetch_cb
      local cancelled = false
      package.loaded["coding_agents.model_catalog"] = {
        static_efforts = function()
          return {
            { value = "low", label = "low" },
            { value = "medium", label = "medium" },
            { value = "high", label = "high" },
          }
        end,
        efforts_for = function(cat, item)
          return (item and item.efforts) or (cat and cat.efforts)
        end,
        list = function(_, _, cb)
          fetch_cb = cb
          return function()
            cancelled = true
          end
        end,
      }
      package.loaded["coding_agents.launch_picker"] = nil
      picker = require("coding_agents.launch_picker")

      local accepted
      expect(picker.open({
        profile = { name = "Antigravity", backend = "antigravity" },
        on_accept = function(choice)
          accepted = choice
        end,
      })).to_be_true()

      local st = picker._state()
      expect(picker.is_open()).to_be_true()
      -- Async fetch finishes with models.
      fetch_cb(nil, {
        backend = "antigravity",
        models = {
          {
            id = "gemini-4-neon",
            name = "Gemini 4 Neon",
            value = "gemini-4-neon-medium",
            efforts = {
              { value = "low", label = "low" },
              { value = "medium", label = "medium" },
              { value = "high", label = "high" },
            },
            variants = {
              low = "gemini-4-neon-low",
              medium = "gemini-4-neon-medium",
              high = "gemini-4-neon-high",
            },
          },
          { id = "claude-sonnet-4-5", name = "Claude Sonnet 4.5", value = "claude-sonnet-4-5" },
        },
        efforts = {
          { value = "low", label = "low" },
          { value = "medium", label = "medium" },
          { value = "high", label = "high" },
        },
      })

      -- Move down to gemini-4-neon (in insert mode via <Down>), step effort twice (default -> low -> medium via <Right>).
      press(st.input_buf, "i", "<Down>")
      press(st.input_buf, "i", "<Right>")
      press(st.input_buf, "i", "<Right>")
      -- Also verify normal-mode l / h adjust effort (medium -> high -> medium).
      press(st.input_buf, "n", "l")
      press(st.input_buf, "n", "h")
      press(st.input_buf, "i", "<CR>")
      vim.wait(100, function()
        return accepted ~= nil
      end)

      expect(picker.is_open()).to_be_false()
      expect(cancelled).to_be_true()
      expect(accepted.model).to_be("gemini-4-neon-medium")
      expect(accepted.effort).to_be_nil()
    end)

    it("dynamically syncs and clamps Codex per-model effort when switching models", function()
      package.loaded["coding_agents.model_catalog"] = {
        static_efforts = function()
          return nil
        end,
        efforts_for = function(cat, item)
          return (item and item.efforts) or (cat and cat.efforts)
        end,
        list = function(_, _, cb)
          cb(nil, {
            backend = "codex",
            efforts = {
              { value = "low", label = "low" },
              { value = "high", label = "high" },
              { value = "ultra", label = "ultra" },
            },
            models = {
              {
                id = "gpt-6.1-sol",
                name = "GPT-6.1-Sol",
                value = "gpt-6.1-sol",
                efforts = {
                  { value = "low", label = "low" },
                  { value = "high", label = "high" },
                  { value = "ultra", label = "ultra" },
                },
              },
              {
                id = "gpt-5.5",
                name = "GPT-5.5",
                value = "gpt-5.5",
                efforts = {
                  { value = "low", label = "low" },
                  { value = "high", label = "high" },
                },
              },
            },
          })
          return function() end
        end,
      }
      package.loaded["coding_agents.launch_picker"] = nil
      picker = require("coding_agents.launch_picker")

      local accepted
      picker.open({
        profile = { name = "Codex", backend = "codex" },
        on_accept = function(choice)
          accepted = choice
        end,
      })
      local st = picker._state()
      -- Select gpt-6.1-sol, push effort all the way to "ultra".
      press(st.input_buf, "n", "j")
      press(st.input_buf, "n", "l")
      press(st.input_buf, "n", "l")
      press(st.input_buf, "n", "l")
      expect(st.effort).to_be("ultra")

      -- Move down to gpt-5.5 which only supports low/high: effort clamps to "high".
      press(st.input_buf, "n", "j")
      expect(st.effort).to_be("high")

      press(st.input_buf, "n", "<CR>")
      vim.wait(100, function()
        return accepted ~= nil
      end)
      expect(accepted.model).to_be("gpt-5.5")
      expect(accepted.effort).to_be("high")
    end)

    it("hides the effort bar for backends without effort support and supports <S-Tab> back", function()
      package.loaded["coding_agents.model_catalog"] = {
        static_efforts = function()
          return nil
        end,
        efforts_for = function()
          return nil
        end,
        list = function(_, _, cb)
          cb(nil, {
            backend = "claude",
            models = { { id = "opus", name = "Claude Opus", value = "opus" } },
            efforts = nil,
          })
          return function() end
        end,
      }
      package.loaded["coding_agents.launch_picker"] = nil
      picker = require("coding_agents.launch_picker")

      local backed = false
      picker.open({
        profile = { name = "subscription", label = "Claude Code (subscription)", auth = "subscription" },
        on_accept = function() end,
        on_back = function()
          backed = true
        end,
      })
      local st = picker._state()
      local list_lines = vim.api.nvim_buf_get_lines(st.list_buf, 0, -1, false)
      local joined = table.concat(list_lines, "\n")
      expect(joined:find("Effort", 1, true)).to_be_nil()
      expect(joined:find("←/→ effort", 1, true)).to_be_nil()
      expect(joined:find("<S-Tab> back", 1, true) ~= nil).to_be_true()

      press(st.input_buf, "i", "<S-Tab>")
      vim.wait(100, function()
        return backed
      end)
      expect(backed).to_be_true()
      expect(picker.is_open()).to_be_false()
    end)

    it("allows immediate launch with effort while models are still loading and cancels the fetch", function()
      local cancelled = false
      package.loaded["coding_agents.model_catalog"] = {
        static_efforts = function()
          return {
            { value = "low", label = "low" },
            { value = "max", label = "max" },
          }
        end,
        efforts_for = function(cat)
          return cat and cat.efforts
        end,
        list = function()
          return function()
            cancelled = true
          end
        end,
      }
      package.loaded["coding_agents.launch_picker"] = nil
      picker = require("coding_agents.launch_picker")

      local accepted
      picker.open({
        profile = { name = "Antigravity", backend = "antigravity" },
        on_accept = function(choice)
          accepted = choice
        end,
      })
      local st = picker._state()
      -- Still loading: (default) is row 1 and Antigravity effort bar is already active.
      press(st.input_buf, "i", "<Right>")
      press(st.input_buf, "i", "<Right>")
      press(st.input_buf, "i", "<CR>")
      vim.wait(100, function()
        return accepted ~= nil
      end)
      expect(cancelled).to_be_true()
      expect(accepted.model).to_be_nil()
      expect(accepted.effort).to_be("max")
    end)

    it("pre-selects a profile's configured effort and keeps nil when left unchanged", function()
      package.loaded["coding_agents.model_catalog"] = {
        static_efforts = function()
          return {
            { value = "low", label = "low" },
            { value = "high", label = "high" },
            { value = "max", label = "max" },
          }
        end,
        efforts_for = function(cat)
          return cat and cat.efforts
        end,
        list = function(_, _, cb)
          cb(nil, {
            backend = "antigravity",
            models = { { id = "gemini-4", name = "Gemini 4", value = "gemini-4" } },
            efforts = {
              { value = "low", label = "low" },
              { value = "high", label = "high" },
              { value = "max", label = "max" },
            },
          })
          return function() end
        end,
      }
      package.loaded["coding_agents.launch_picker"] = nil
      picker = require("coding_agents.launch_picker")

      local accepted
      picker.open({
        profile = { name = "Plan", backend = "antigravity", effort = "high" },
        on_accept = function(choice)
          accepted = choice
        end,
      })
      local st = picker._state()
      expect(st.effort).to_be("high")
      -- Sliding left once goes to "low", never below 1 when profile effort is in the list.
      press(st.input_buf, "n", "h")
      press(st.input_buf, "n", "h")
      expect(st.effort).to_be("low")
      press(st.input_buf, "n", "<CR>")
      vim.wait(100, function()
        return accepted ~= nil
      end)
      expect(accepted.effort).to_be("low")
    end)

    it("filters live via set_query, renders load_err, and invokes on_cancel on q", function()
      package.loaded["coding_agents.model_catalog"] = {
        static_efforts = function()
          return nil
        end,
        efforts_for = function()
          return nil
        end,
        list = function(_, _, cb)
          cb("network unreachable", { backend = "opencode", models = {}, efforts = nil })
          return function() end
        end,
      }
      package.loaded["coding_agents.launch_picker"] = nil
      picker = require("coding_agents.launch_picker")

      local cancelled = false
      picker.open({
        profile = { name = "OpenCode", backend = "opencode" },
        on_accept = function() end,
        on_cancel = function()
          cancelled = true
        end,
      })
      local st = picker._state()
      local err_lines = table.concat(vim.api.nvim_buf_get_lines(st.list_buf, 0, -1, false), "\n")
      expect(err_lines:find("Could not list models: network unreachable", 1, true) ~= nil).to_be_true()

      picker.set_query("nonexistent")
      local empty_lines = table.concat(vim.api.nvim_buf_get_lines(st.list_buf, 0, -1, false), "\n")
      expect(empty_lines:find('No models match "nonexistent"', 1, true) ~= nil).to_be_true()

      press(st.input_buf, "n", "q")
      expect(cancelled).to_be_true()
      expect(picker.is_open()).to_be_false()
    end)
  end)
end)
