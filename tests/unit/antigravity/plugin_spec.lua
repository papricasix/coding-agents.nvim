-- luacheck: globals expect
require("tests.busted_setup")

describe("Antigravity bundled plugin manager", function()
  local plugin, antigravity, ran, notifications

  before_each(function()
    vim.json.encode = _G.json_encode
    vim.json.decode = _G.json_decode
    for _, name in ipairs({ "coding_agents.antigravity", "coding_agents.antigravity.plugin" }) do
      package.loaded[name] = nil
    end
    antigravity = require("coding_agents.antigravity")
    antigravity.setup({})
    antigravity.available = function()
      return true
    end
    plugin = require("coding_agents.antigravity.plugin")
    ran, notifications = {}, {}
    plugin._run = function(argv)
      ran[#ran + 1] = argv
      return 0, "[]"
    end
    vim.notify = function(msg, level)
      notifications[#notifications + 1] = { msg = msg, level = level }
    end
  end)

  it("reports status from agy plugin list --json", function()
    plugin._run = function(argv)
      ran[#ran + 1] = argv
      return 0,
        vim.json.encode({
          {
            name = "coding-agents",
            enabled = true,
            version = "1.0.0",
            path = "/home/.gemini/config/plugins/coding-agents",
          },
        })
    end
    local st = plugin.status()
    assert.is_true(st.installed)
    assert.is_true(st.enabled)
    expect(st.version).to_be("1.0.0")
    expect(table.concat(ran[1], " ")).to_be("agy plugin list --json")
  end)

  it("says when the installed copy is not the version shipped here", function()
    local shipped = plugin.bundled_version()
    expect(type(shipped)).to_be("string")
    local installed = "0.0.1"
    plugin._run = function()
      return 0, vim.json.encode({ { name = "coding-agents", enabled = true, version = installed } })
    end
    local st = plugin.status()
    expect(st.bundled).to_be(shipped)
    assert.is_true(st.stale)

    installed = shipped
    assert.is_false(plugin.status().stale)
  end)

  it("installs the bundled plugin directory and uninstalls by plugin name", function()
    local ok_in = plugin.install()
    assert.is_true(ok_in)
    expect(ran[1][1]).to_be("agy")
    expect(ran[1][2]).to_be("plugin")
    expect(ran[1][3]).to_be("install")
    assert_contains(ran[1][4], "antigravity-plugin")

    local ok_un = plugin.uninstall()
    assert.is_true(ok_un)
    expect(table.concat(ran[2], " ")).to_be("agy plugin uninstall coding-agents")
  end)

  it("reports an error cleanly when agy is missing or the command fails", function()
    antigravity.available = function()
      return false
    end
    local ok_missing, err_missing = plugin.install()
    assert.is_false(ok_missing)
    assert_contains(err_missing, "not found")

    antigravity.available = function()
      return true
    end
    plugin._run = function()
      return 1, "boom"
    end
    local ok_fail, err_fail = plugin.uninstall()
    assert.is_false(ok_fail)
    assert_contains(err_fail, "boom")
  end)
end)
