require("tests.busted_setup")

-- The Antigravity backend's parts the mocked `vim` cannot judge — a fast-event
-- context, the title reporter's RPC, a WAL-mode SQLite index, real timers and
-- the real tab status: this runs tests/nvim/antigravity_check.lua in a real
-- headless Neovim. No `agy` is needed.
describe("the Antigravity backend in a real Neovim", function()
  local nvim = os.getenv("NVIM_BIN") or "nvim"

  local function runnable()
    local probe = io.popen(nvim .. " --version 2>/dev/null")
    if not probe then
      return false
    end
    local out = probe:read("*a") or ""
    probe:close()
    return out:find("NVIM v0%.1[0-9]") ~= nil or out:find("NVIM v[1-9]") ~= nil
  end

  it("keeps backend.of pure, reports titles, reads the index and drives the tab status", function()
    if not runnable() then
      pending("needs Neovim 0.10+ on PATH (or NVIM_BIN)")
      return
    end
    local pipe =
      assert(io.popen(nvim .. ' --headless -u NONE -l tests/nvim/antigravity_check.lua 2>&1; echo "exit=$?"'))
    local out = pipe:read("*a") or ""
    pipe:close()
    assert.is_truthy(out:find("exit=0", 1, true), out)
    assert.is_truthy(out:find("PASS: tests/nvim/antigravity_check.lua", 1, true), out)
    -- The index step needs the `sqlite3` binary and is left out without it.
    assert.is_truthy(out:find("a recorded TUI run drives the tab status", 1, true), out)
  end)
end)
