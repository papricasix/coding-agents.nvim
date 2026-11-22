require("tests.busted_setup")

describe("Codex model picker", function()
  local main, saved, old_select, requests, opened, session, choices
  local modules =
    { "coding_agents", "coding_agents.codex.server", "coding_agents.codex.launch", "coding_agents.terminal" }
  before_each(function()
    saved = {}
    for _, name in ipairs(modules) do
      saved[name] = package.loaded[name]
      package.loaded[name] = nil
    end
    main = require("coding_agents")
    requests, opened, choices = {}, {}, nil
    session = nil
    package.loaded["coding_agents.codex.server"] = {
      request = function(method, params, cb)
        requests[#requests + 1] = { method = method, params = params }
        if method == "model/list" then
          if params.cursor then
            cb(nil, { data = { { model = "second", displayName = "Second" } } })
          else
            cb(nil, {
              data = { { model = "hidden", hidden = true }, { model = "first", displayName = "First" } },
              nextCursor = "page2",
            })
          end
        else
          cb(nil, {})
        end
      end,
    }
    package.loaded["coding_agents.codex.launch"] = {
      tab_session = function()
        return session
      end,
    }
    package.loaded["coding_agents.terminal"] = {
      open = function(_, args, opts)
        opened[#opened + 1] = { args = args, opts = opts }
      end,
    }
    vim.ui = vim.ui or {}
    old_select = vim.ui.select
    vim.ui.select = function(models, _, cb)
      choices = models
      cb(models[1])
    end
  end)
  after_each(function()
    vim.ui.select = old_select
    for _, name in ipairs(modules) do
      package.loaded[name] = saved[name]
    end
  end)
  it("paginates, hides hidden models and starts a new terminal on the selected model", function()
    main._open_codex_with_model("--search")
    assert.equals(2, #choices)
    assert.equals("page2", requests[2].params.cursor)
    assert.equals("first", opened[1].opts.model)
    assert.equals("--search", opened[1].args)
  end)
  it("updates an existing thread before showing its terminal", function()
    session = "01a1da57-0f6e-75a3-a0af-ac1df41a8799"
    main._open_codex_with_model()
    assert.equals("thread/resume", requests[3].method)
    assert.equals(session, requests[3].params.threadId)
    assert.equals("first", requests[3].params.model)
    assert.equals(1, #opened)
  end)
end)
