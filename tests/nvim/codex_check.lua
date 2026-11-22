-- Real-Neovim check for the Codex backend (no mocks of `vim`):
--   1. A terminal stamped as a Codex launch's that sets its title (OSC 0, as the
--      TUI does with `tui.terminal_title` ending in `thread-id`) reaches the
--      bridge through Neovim's `TermRequest`, and the bridge moves the launch
--      onto the thread the title names, reporting `SessionStart` with
--      `source = "clear"`.
--   2. A title that names the thread the launch is in changes nothing.
-- No `codex` is needed: the terminal runs `sh`, the app-server is a stub.
--
-- Run:
--   mise exec -- nvim --headless -u NONE -l tests/nvim/codex_check.lua

local uv = vim.uv or vim.loop

local function fail(msg)
  io.stderr:write("FAIL: " .. tostring(msg) .. "\n")
  os.exit(1)
end

local function assert_ok(cond, msg)
  if not cond then
    fail(msg)
  end
end

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local repo_root = uv.fs_realpath(vim.fn.fnamemodify(script_path, ":p:h:h:h"))
assert_ok(repo_root and repo_root ~= "", "could not resolve repo root")
vim.opt.runtimepath:prepend(repo_root)
package.path = repo_root .. "/lua/?.lua;" .. repo_root .. "/lua/?/init.lua;" .. package.path

if vim.fn.executable("sh") ~= 1 then
  io.stdout:write("SKIP: tests/nvim/codex_check.lua needs sh\n")
  io.stdout:write("PASS: tests/nvim/codex_check.lua succeeded\n")
  os.exit(0)
end

local LAUNCH = "01a1da57-0f6e-75a3-a0af-ac1df41a8799"
local NEW = "01a200a1-70e7-7ec2-945d-572240000001"

local bridge = require("claude_agents.codex.bridge")
local launch = require("claude_agents.codex.launch")
local requests, events = {}, {}
bridge._server = function()
  return {
    listen = function()
      return function() end
    end,
    request = function(method, params)
      requests[#requests + 1] = { method = method, params = params }
    end,
  }
end
bridge._dispatch = function(event, tab)
  events[#events + 1] = { name = event.hook_event_name, session = event.session_id, source = event.source, tab = tab }
end
bridge._find_thread = function()
  return nil
end

local tab = vim.api.nvim_get_current_tabpage()
bridge.track(LAUNCH, { tab = tab, kind = "tab", cwd = repo_root })
launch.watch_titles()
bridge.handle("thread/started", { thread = { id = NEW, ephemeral = false, cwd = repo_root } })

---Run `sh` in a terminal stamped as the Codex launch's, printing `titles` as
---OSC 0 sequences a moment apart, and wait for it to end.
---@param titles string[]
local function terminal_titles(titles)
  local script = { "sleep 0.3" }
  for _, title in ipairs(titles) do
    script[#script + 1] = "printf '\\033]0;%s\\007' '" .. title .. "'"
    script[#script + 1] = "sleep 0.2"
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(0, buf)
  vim.b[buf].claudecode_backend = "codex"
  vim.b[buf].claudecode_launch_id = LAUNCH
  local done = false
  vim.api.nvim_buf_call(buf, function()
    local argv = { "sh", "-c", table.concat(script, "; ") }
    local function on_exit()
      done = true
    end
    if vim.fn.has("nvim-0.11") == 1 then
      vim.fn.jobstart(argv, { term = true, on_exit = on_exit })
    else
      vim.fn.termopen(argv, { on_exit = on_exit })
    end
  end)
  vim.wait(5000, function()
    return done
  end, 20)
  -- `TermRequest` is delivered on the main loop after the bytes are parsed.
  vim.wait(300, function()
    return false
  end, 20)
end

-- 1. The launch's own thread, then `/new`'s.
terminal_titles({
  "0-proj | " .. LAUNCH:sub(1, 29) .. "...",
  "0-proj | " .. NEW:sub(1, 29) .. "...",
})
local switched
for _, event in ipairs(events) do
  if event.name == "SessionStart" and event.session == NEW then
    switched = event
  end
end
assert_ok(switched ~= nil, "no switch reported; events: " .. vim.inspect(events))
assert_ok(switched.source == "clear", "the switch should read as /clear: " .. vim.inspect(switched))
assert_ok(switched.tab == tab, "the switch should be the tab's: " .. vim.inspect(switched))
assert_ok(bridge.get(NEW) and bridge.get(NEW).tab == tab, "the tab is not followed on the new thread")
assert_ok(bridge.get(LAUNCH) == nil, "the old thread is still followed")
assert_ok(
  launch.tab_session(tab) == NEW,
  "a toggle would not reopen the new thread: " .. tostring(launch.tab_session(tab))
)
local resumed = false
for _, req in ipairs(requests) do
  resumed = resumed or (req.method == "thread/resume" and req.params.threadId == NEW)
end
assert_ok(resumed, "the new thread was not subscribed to")
io.stdout:write("  [ok] a Codex terminal's title moves its launch onto the thread it names\n")

-- 2. The same thread again: nothing.
local before = #events
terminal_titles({ "0-proj | " .. NEW:sub(1, 29) .. "..." })
assert_ok(#events == before, "a title naming the current thread reported something: " .. vim.inspect(events))
io.stdout:write("  [ok] a title naming the thread the launch is in changes nothing\n")

bridge._reset()
io.stdout:write("PASS: tests/nvim/codex_check.lua succeeded\n")
os.exit(0)
