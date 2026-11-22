-- luacheck: globals expect
require("tests.busted_setup")

describe("model_catalog", function()
  local catalog_mod
  local saved
  local modules = {
    "claude_agents",
    "claude_agents.model_catalog",
    "claude_agents.opencode.api",
    "claude_agents.codex.server",
    "claude_agents.antigravity.models",
  }

  before_each(function()
    saved = {}
    for _, name in ipairs(modules) do
      saved[name] = package.loaded[name]
      package.loaded[name] = nil
    end
    catalog_mod = require("claude_agents.model_catalog")
  end)

  after_each(function()
    for _, name in ipairs(modules) do
      package.loaded[name] = saved[name]
    end
  end)

  describe("Claude", function()
    it("reads models from plugin config and exposes Claude effort levels", function()
      package.loaded["claude_agents"] = {
        state = {
          config = {
            models = {
              { name = "Claude Opus", value = "opus" },
              { name = "Claude Sonnet", value = "sonnet" },
            },
          },
        },
      }
      local got_err, got_cat
      catalog_mod.list("claude", {}, function(err, cat)
        got_err, got_cat = err, cat
      end)
      expect(got_err).to_be_nil()
      expect(got_cat.backend).to_be("claude")
      expect(#got_cat.models).to_be(2)
      expect(got_cat.models[1].id).to_be("opus")
      expect(got_cat.models[1].name).to_be("Claude Opus")
      expect(got_cat.models[1].value).to_be("opus")
      expect(#got_cat.efforts).to_be(5)
      expect(got_cat.efforts[1].value).to_be("low")
      expect(got_cat.efforts[5].value).to_be("max")
      expect(#catalog_mod.static_efforts("claude")).to_be(5)
    end)
  end)

  describe("OpenCode", function()
    it("filters disabled models, sorts by provider/id, and extracts model variants", function()
      package.loaded["claude_agents.opencode.api"] = {
        models = function(_, cb)
          cb(nil, {
            { providerID = "openai", id = "gpt-5", name = "GPT 5", enabled = true },
            {
              providerID = "anthropic",
              id = "claude-sonnet",
              name = "Sonnet",
              enabled = true,
              variants = { { id = "low" }, { id = "high" } },
            },
            { providerID = "anthropic", id = "disabled", enabled = false },
          })
        end,
      }
      local got_err, got_cat
      catalog_mod.list("opencode", { cwd = "/proj" }, function(err, cat)
        got_err, got_cat = err, cat
      end)
      expect(got_err).to_be_nil()
      expect(#got_cat.models).to_be(2)
      expect(got_cat.models[1].id).to_be("anthropic/claude-sonnet")
      expect(got_cat.models[1].name).to_be("Sonnet")
      expect(got_cat.models[1].value.providerID).to_be("anthropic")
      expect(got_cat.models[1].value.id).to_be("claude-sonnet")
      expect(#got_cat.models[1].efforts).to_be(2)
      expect(got_cat.models[1].efforts[2].value).to_be("high")
      expect(got_cat.models[2].id).to_be("openai/gpt-5")
      expect(got_cat.models[2].efforts).to_be_nil()
      expect(got_cat.efforts).to_be_nil()
    end)

    it("cancels an in-flight OpenCode fetch before its callback lands", function()
      local pending_cb
      package.loaded["claude_agents.opencode.api"] = {
        models = function(_, cb)
          pending_cb = cb
        end,
      }
      local called = false
      local cancel = catalog_mod.list("opencode", {}, function()
        called = true
      end)
      cancel()
      pending_cb(nil, { { providerID = "anthropic", id = "sonnet" } })
      expect(called).to_be_false()
    end)
  end)

  describe("Codex", function()
    it("paginates model/list, skips hidden models, and extracts per-model efforts", function()
      local requests = {}
      package.loaded["claude_agents.codex.server"] = {
        request = function(method, params, cb)
          requests[#requests + 1] = { method = method, params = params }
          if not params.cursor then
            cb(nil, {
              data = {
                { model = "hidden-1", hidden = true },
                {
                  model = "gpt-6-luna",
                  displayName = "GPT-6-Luna",
                  description = "Fast model",
                  isDefault = false,
                  defaultReasoningEffort = "medium",
                  supportedReasoningEfforts = {
                    { reasoningEffort = "low", description = "Fast" },
                    { reasoningEffort = "medium", description = "Balanced" },
                  },
                },
              },
              nextCursor = "p2",
            })
          else
            cb(nil, {
              data = {
                {
                  model = "gpt-6.1-sol",
                  displayName = "GPT-6.1-Sol",
                  isDefault = true,
                  defaultReasoningEffort = "low",
                  supportedReasoningEfforts = {
                    { reasoningEffort = "low", description = "Light" },
                    { reasoningEffort = "high", description = "Deep" },
                    { reasoningEffort = "ultra", description = "Max delegation" },
                  },
                },
              },
            })
          end
        end,
      }
      local got_err, got_cat
      catalog_mod.list("codex", {}, function(err, cat)
        got_err, got_cat = err, cat
      end)
      expect(got_err).to_be_nil()
      expect(#requests).to_be(2)
      expect(requests[2].params.cursor).to_be("p2")
      expect(#got_cat.models).to_be(2)
      expect(got_cat.models[1].id).to_be("gpt-6-luna")
      expect(#got_cat.models[1].efforts).to_be(2)
      expect(got_cat.models[1].efforts[2].value).to_be("medium")
      expect(got_cat.models[1].efforts[2].description).to_be("Balanced")
      expect(got_cat.models[2].is_default).to_be_true()
      -- Catalog-level efforts (for the default model row) come from the default model.
      expect(#got_cat.efforts).to_be(3)
      expect(got_cat.efforts[3].value).to_be("ultra")
      -- efforts_for switches dynamically per model and falls back to catalog efforts for nil.
      expect(#catalog_mod.efforts_for(got_cat, got_cat.models[1])).to_be(2)
      expect(#catalog_mod.efforts_for(got_cat, nil)).to_be(3)
    end)
  end)

  describe("Antigravity", function()
    it("exposes static efforts immediately and lists models via antigravity.models", function()
      local static = catalog_mod.static_efforts("antigravity")
      expect(#static).to_be(5)
      expect(static[1].value).to_be("low")
      expect(static[5].value).to_be("max")

      package.loaded["claude_agents.antigravity.models"] = {
        list = function(cb)
          cb(nil, {
            { id = "gemini-4-neon-high", name = "Gemini 4 Neon (High)" },
            { id = "gemini-4-neon-low", name = "Gemini 4 Neon (Low)" },
            { id = "gemini-4-neon-xhigh", name = "Gemini 4 Neon (XHigh)" },
            { id = "gemini-pro-orchestrator-neon", name = "Orchestrator (Neon)" },
          })
        end,
      }
      local got_err, got_cat
      catalog_mod.list("antigravity", {}, function(err, cat)
        got_err, got_cat = err, cat
      end)
      expect(got_err).to_be_nil()
      expect(#got_cat.models).to_be(2)
      expect(got_cat.models[1].id).to_be("gemini-4-neon")
      expect(got_cat.models[1].name).to_be("Gemini 4 Neon")
      expect(#got_cat.models[1].efforts).to_be(3)
      expect(got_cat.models[1].efforts[1].value).to_be("low")
      expect(got_cat.models[1].efforts[2].value).to_be("high")
      expect(got_cat.models[1].efforts[3].value).to_be("xhigh")
      expect(got_cat.models[1].variants.xhigh).to_be("gemini-4-neon-xhigh")
      expect(got_cat.models[2].id).to_be("gemini-pro-orchestrator-neon")
      expect(got_cat.models[2].efforts).to_be_nil()
      expect(#got_cat.efforts).to_be(5)
    end)

    it("preserves Antigravity efforts even when model listing errors", function()
      package.loaded["claude_agents.antigravity.models"] = {
        list = function(cb)
          cb("timed out", nil)
        end,
      }
      local got_err, got_cat
      catalog_mod.list("antigravity", {}, function(err, cat)
        got_err, got_cat = err, cat
      end)
      expect(got_err).to_be("timed out")
      expect(#got_cat.models).to_be(0)
      expect(#got_cat.efforts).to_be(5)
    end)
  end)
end)
