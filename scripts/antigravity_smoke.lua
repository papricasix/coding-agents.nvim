-- End-to-end check of the Antigravity backend against the real `agy` binary:
-- an isolated temporary HOME and a local endpoint standing in for the model
-- (no credits spent, the real `~/.gemini/` untouched).
--
--   1. Print mode with the bundled plugin: its hooks, the `open_files` MCP
--      shim, a subagent reporting under the launch, the agents view's store,
--      and deleting the conversation with its subagent.
--   2. The TUI in a pty without the plugin — what every launch gets: the title
--      reports and the transcript drive the tab's status through a permission
--      prompt, its answer, a turn cancelled while its command runs, and /fork.
--
-- Run:
--   mise exec -- nvim --headless -u NONE -l scripts/antigravity_smoke.lua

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

local function step(msg)
  io.stdout:write("  [ok] " .. msg .. "\n")
end

-- Put repo lua/ on package.path and runtimepath.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local repo_root = uv.fs_realpath(vim.fn.fnamemodify(script_path, ":p:h:h"))
assert_ok(repo_root and repo_root ~= "", "could not resolve repo root")
vim.opt.runtimepath:prepend(repo_root)
package.path = repo_root .. "/lua/?.lua;" .. repo_root .. "/lua/?/init.lua;" .. package.path

if vim.fn.executable("agy") ~= 1 then
  io.stdout:write("SKIP: agy not on PATH\n")
  os.exit(0)
end

local tmp_base = vim.fn.tempname()
local fake_home = tmp_base .. "/home"
local workspace = tmp_base .. "/workspace"
vim.fn.mkdir(fake_home .. "/.gemini/antigravity-cli", "p")
vim.fn.mkdir(fake_home .. "/.gemini/config", "p")
vim.fn.mkdir(workspace, "p")
fake_home = assert(uv.fs_realpath(fake_home))
workspace = assert(uv.fs_realpath(workspace))

local fake_server
local saved_home = vim.env.HOME
local tui_job

local function cleanup()
  pcall(function()
    if tui_job then
      vim.fn.jobstop(tui_job)
    end
  end)
  pcall(function()
    if fake_server and not fake_server:is_closing() then
      fake_server:close()
    end
  end)
  pcall(function()
    require("coding_agents.mcp_http").stop()
  end)
  pcall(function()
    require("coding_agents.antigravity.launch").cleanup()
  end)
  vim.env.HOME = saved_home
  vim.env.CODING_AGENTS_ANTIGRAVITY_HOME = nil
  pcall(vim.fn.delete, tmp_base, "rf")
end

local function die(msg)
  cleanup()
  fail(msg)
end

-- The model: an HTTP/1.1 + SSE endpoint inside this Neovim's loop. A request
-- is told apart by the marker its conversation's first prompt carries.
local target_file = workspace .. "/hello.lua"
local tui_file = workspace .. "/tui.lua"
local turns = { print = 0, child = 0, tui = 0 }
local reply_delay_ms = 20

local function sse(parts)
  local payload = vim.json.encode({
    candidates = { { content = { role = "model", parts = parts }, finishReason = "STOP" } },
    usageMetadata = { promptTokenCount = 12, candidatesTokenCount = 8, totalTokenCount = 20 },
  })
  local body = "data: " .. payload .. "\r\n\r\n"
  return table.concat({
    "HTTP/1.1 200 OK",
    "Content-Type: text/event-stream",
    "Cache-Control: no-cache",
    "Content-Length: " .. tostring(#body),
    "Connection: close",
    "",
    "",
  }, "\r\n") .. body
end

local function call(name, args)
  return sse({ { functionCall = { name = name, args = args } } })
end

local function model_reply(raw_body)
  local ok_dec, req = pcall(vim.json.decode, raw_body)
  if not ok_dec or type(req) ~= "table" then
    return sse({ { text = "ok" } })
  end
  if type(req.tools) ~= "table" or #req.tools == 0 then
    return sse({ { text = "Smoke test title" } })
  end
  local who = raw_body:find("SMOKE_PRINT", 1, true) and "print"
    or raw_body:find("SMOKE_CHILD", 1, true) and "child"
    or "tui"
  turns[who] = turns[who] + 1
  local n = turns[who]
  if who == "print" then
    if n == 1 then
      return call("write_file", { Path = target_file, Content = "local x = 1\nreturn x\n" })
    elseif n == 2 then
      return call("edit_file", { Path = target_file, Target = "local x = 1", Replacement = "local x = 2\nlocal y = 3" })
    elseif n == 3 then
      -- agy names a plugin's MCP server `<plugin name>_<mcpServers key>`, so
      -- the bundled plugin (`claude-agents`) exposes its `nvim` server here.
      return call("call_mcp_tool", {
        ServerName = "claude-agents_nvim",
        ToolName = "open_files",
        Arguments = {
          files = {
            { path = target_file, line = 1, notes = { { line = 1, text = "Smoke note from Antigravity" } } },
          },
        },
      })
    elseif n == 4 then
      return call(
        "invoke_subagent",
        { TypeName = "research", Role = "Smoke child", Prompt = "SMOKE_CHILD read hello.lua" }
      )
    elseif n == 5 then
      -- Time for the subagent to run under the launch.
      return call("run_command", { CommandLine = "sleep 2", WaitMsBeforeAsync = 10000, toolSummary = "Wait" })
    end
    return sse({ { text = "All smoke actions finished." } })
  elseif who == "child" then
    if n == 1 then
      return call("read_file", { Path = target_file })
    end
    return sse({ { text = "Child done." } })
  end
  if n == 1 then
    return call("write_file", { Path = tui_file, Content = "return 1\n" })
  elseif n == 2 then
    return call("run_command", { CommandLine = "sleep 1", WaitMsBeforeAsync = 200, toolSummary = "Bg sleep" })
  elseif n == 3 then
    return call("run_command", { CommandLine = "sleep 30", WaitMsBeforeAsync = 60000, toolSummary = "Long sleep" })
  end
  return sse({ { text = "Done." } })
end

fake_server = uv.new_tcp()
assert_ok(fake_server:bind("127.0.0.1", 0), "bind the model endpoint")
local fake_port = fake_server:getsockname().port

fake_server:listen(32, function(listen_err)
  if listen_err then
    return
  end
  local client = uv.new_tcp()
  fake_server:accept(client)
  local buf = ""
  local handled = false
  client:read_start(function(read_err, chunk)
    if read_err or not chunk then
      if not client:is_closing() then
        client:close()
      end
      return
    end
    buf = buf .. chunk
    if handled then
      return
    end
    local header_end = buf:find("\r\n\r\n", 1, true)
    if not header_end then
      return
    end
    local header_block = buf:sub(1, header_end - 1)
    local content_len = tonumber(header_block:match("[Cc]ontent%-[Ll]ength:%s*(%d+)")) or 0
    local body = buf:sub(header_end + 4)
    if #body < content_len then
      return
    end
    handled = true
    local raw_body = body:sub(1, content_len)
    vim.defer_fn(function()
      local resp = model_reply(raw_body)
      client:write(resp, function()
        if not client:is_closing() then
          client:close()
        end
      end)
    end, reply_delay_ms)
  end)
end)

-- Isolate HOME and point the CLI at the endpoint, so the real ~/.gemini/ is
-- never touched.
vim.env.HOME = fake_home
vim.env.CODING_AGENTS_ANTIGRAVITY_HOME = fake_home .. "/.gemini/antigravity-cli"
vim.env.GEMINI_API_KEY = "smoke-fake-key-123"
vim.env.GOOGLE_GEMINI_BASE_URL = "http://127.0.0.1:" .. tostring(fake_port)

local settings_path = fake_home .. "/.gemini/antigravity-cli/settings.json"
-- Pre-trust the workspace's realpath so a fresh HOME skips agy's workspace
-- trust prompt.
vim.fn.writefile({
  vim.json.encode({
    colorScheme = "terminal",
    modelProvider = "gemini",
    model = "gemini-3.1-pro-preview",
    trustedWorkspaces = { workspace },
  }),
}, settings_path)

-- The address the hooks and the title reporter call back on.
local rpc_addr = vim.fn.serverstart(tmp_base .. "/nvim.sock")
assert_ok(type(rpc_addr) == "string" and rpc_addr ~= "", "serverstart failed")

local coding_agents = require("coding_agents")
coding_agents.setup({
  backend = "antigravity",
  auto_start = false,
  status = { enabled = true },
  live_cursor = { enabled = false },
  plan = { enabled = false },
  open_files = { enabled = true },
  agents = { enabled = true },
})

local agy = require("coding_agents.antigravity")
local agy_bridge = require("coding_agents.antigravity.bridge")
local agy_launch = require("coding_agents.antigravity.launch")
local agy_plugin = require("coding_agents.antigravity.plugin")
local agy_store = require("coding_agents.agents.antigravity_store")
local status = require("coding_agents.status")
local transcript = require("coding_agents.agents.transcript")

-- Everything the bridge reports, and every interrupt it notes.
local events, interrupts = {}, 0
local orig_dispatch = agy_bridge._dispatch
agy_bridge._dispatch = function(event, tab, agent_key)
  events[#events + 1] = event
  return orig_dispatch(event, tab, agent_key)
end
local orig_interrupt = agy_bridge._note_interrupt
agy_bridge._note_interrupt = function(tab, root)
  interrupts = interrupts + 1
  return orig_interrupt(tab, root)
end

local tab = vim.api.nvim_get_current_tabpage()
local base_env = {
  PATH = vim.env.PATH,
  HOME = fake_home,
  USER = vim.env.USER,
  TERM = "xterm-256color",
  TMPDIR = vim.env.TMPDIR,
  LANG = vim.env.LANG or "en_US.UTF-8",
  GEMINI_API_KEY = "smoke-fake-key-123",
  GOOGLE_GEMINI_BASE_URL = "http://127.0.0.1:" .. tostring(fake_port),
  AGY_CLI_DISABLE_AUTO_UPDATE = "true",
}

local function fold(vpath)
  local summary = nil
  transcript.summary(vpath, function(folded)
    summary = folded
  end)
  vim.wait(3000, function()
    return summary ~= nil
  end, 20)
  return summary
end

--------------------------------------------------------------------------------
-- 1. Print mode with the bundled plugin
--------------------------------------------------------------------------------

local inst_ok, inst_msg = agy_plugin.install()
if not inst_ok then
  die("plugin.install failed: " .. tostring(inst_msg))
end
local plugin_state = agy_plugin.status()
if not (plugin_state.installed and plugin_state.enabled) then
  die("plugin.status did not report installed+enabled")
end
step("Bundled plugin installed & validated in isolated HOME")

local cmd, launch_env = agy_launch.build('--dangerously-skip-permissions -p "SMOKE_PRINT run smoke test"', {
  for_tab = true,
  cwd = workspace,
  instance = { id = "tab:" .. tostring(tab) },
})
local launch_id = launch_env.CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID
assert_ok(type(launch_id) == "string" and launch_id ~= "", "missing CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID")
assert_ok(
  type(launch_env.CODING_AGENTS_ANTIGRAVITY_MCP_URL) == "string" and launch_env.CODING_AGENTS_ANTIGRAVITY_MCP_URL ~= "",
  "missing CODING_AGENTS_ANTIGRAVITY_MCP_URL"
)
agy_launch.tab_started(tab, nil)
step("Launch builder produced session-only --settings and MCP env credentials")

local job_done, job_code, job_out = false, nil, {}
local job_id = vim.fn.jobstart({ "sh", "-c", cmd }, {
  cwd = workspace,
  env = vim.tbl_extend("force", base_env, launch_env),
  clear_env = true,
  stdout_buffered = true,
  stderr_buffered = true,
  on_stdout = function(_, data)
    for _, line in ipairs(data or {}) do
      if line ~= "" then
        job_out[#job_out + 1] = line
      end
    end
  end,
  on_stderr = function(_, data)
    for _, line in ipairs(data or {}) do
      if line ~= "" then
        job_out[#job_out + 1] = "[stderr] " .. line
      end
    end
  end,
  on_exit = function(_, code)
    job_code = code
    job_done = true
  end,
})
assert_ok(job_id > 0, "failed to start agy job")

if not vim.wait(60000, function()
  return job_done
end, 50) then
  pcall(vim.fn.jobstop, job_id)
  die("agy timed out after 60s; output:\n" .. table.concat(job_out, "\n"))
end
if job_code ~= 0 then
  die("agy exited with code " .. tostring(job_code) .. "; output:\n" .. table.concat(job_out, "\n"))
end
step("Real agy turn completed (write_file, edit_file, open_files over MCP, a subagent)")

-- The hooks are delivered after the CLI has moved on; the last is the turn's Stop.
vim.wait(5000, function()
  for _, ev in ipairs(events) do
    if ev.hook_event_name == "Stop" then
      return true
    end
  end
  return false
end, 50)

local entry = agy_bridge.get(launch_id)
if not entry or not agy.is_uuid(entry.conversation_id) then
  die("bridge did not bind launch to a real UUIDv4 conversation_id")
end
local cid = entry.conversation_id

local seen_hooks, seen_tools, starts, child_id, child_words = {}, {}, {}, nil, {}
for _, ev in ipairs(events) do
  seen_hooks[ev.hook_event_name] = true
  if ev.tool_name and not ev.agent_id then
    seen_tools[ev.tool_name] = true
  end
  if ev.hook_event_name == "SessionStart" then
    starts[#starts + 1] = ev.session_id
  end
  if ev.session_id ~= cid then
    die("an event was reported for another conversation than the launch's: " .. vim.json.encode(ev))
  end
  if ev.agent_id then
    child_id = child_id or ev.agent_id
    child_words[#child_words + 1] = ev.hook_event_name .. (ev.tool_name and ("(" .. ev.tool_name .. ")") or "")
  end
end
if not seen_hooks.SessionStart or not seen_hooks.PreToolUse or not seen_hooks.PostToolUse or not seen_hooks.Stop then
  die("missing expected hook events; saw: " .. vim.json.encode(seen_hooks))
end
if not seen_tools.Write or not seen_tools.Edit or not seen_tools.Task then
  die("missing normalized Write/Edit/Task tool events; saw: " .. vim.json.encode(seen_tools))
end
step("Bundled hooks delivered SessionStart/PreToolUse/PostToolUse/Stop and bound " .. cid)

-- The subagent is a conversation of its own whose hooks arrive under this
-- launch: the launch stays where it is, and they are reported as its thread.
if #starts ~= 1 or starts[1] ~= cid then
  die("the launch was moved off its conversation; SessionStart for: " .. vim.json.encode(starts))
end
if table.concat(child_words, " ") ~= "PreToolUse(Read) PostToolUse(Read) SubagentStop" then
  die("the subagent's calls were not reported as a thread: " .. table.concat(child_words, " "))
end
step("A subagent's hooks were reported as a thread of the launch's conversation (" .. tostring(child_id) .. ")")

-- Check that open_files actually opened hello.lua in this Neovim.
local opened_buf = false
local real_target = uv.fs_realpath(target_file) or target_file
for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name ~= "" and (uv.fs_realpath(name) or name) == real_target then
    opened_buf = true
    break
  end
end
if not opened_buf then
  die("open_files MCP call did not open " .. target_file .. " in Neovim")
end
step("Bundled stdio MCP shim forwarded open_files (with inline note) into Neovim")

-- The agents view's store: listing, folding, the subagent, deleting.
local function listed_row(id)
  for _, row in ipairs(agy_store.list(workspace)) do
    if row.id == id then
      return row
    end
  end
  return nil
end
local found_row = listed_row(cid)
if not found_row then
  die("antigravity_store.list did not return conversation " .. cid .. " (home=" .. agy.home() .. ")")
end
local summary = fold(found_row.path)
local file_stats = summary and summary.files and (summary.files[target_file] or summary.files[real_target]) or nil
if not summary or not file_stats or file_stats.added ~= 4 or file_stats.removed ~= 1 then
  die("the fold did not count the write and the edit as +4 -1: " .. vim.json.encode(file_stats or {}))
end
local subagent_files = table.concat(agy_store.scandir("antigravity://" .. cid .. "/subagents") or {}, " ")
if not child_id or not subagent_files:find("agent-" .. child_id .. ".jsonl", 1, true) then
  die("the subagent is not listed under its conversation: " .. subagent_files)
end
if listed_row(child_id) then
  die("the subagent was listed as a conversation of its own")
end
local subagents = require("coding_agents.agents.subagents")
local child_summary = fold(agy_store.child_path(cid, child_id))
if not child_summary then
  die("child subagent transcript did not fold")
end
local later = os.time() + 13 * 3600
local task_rows = subagents.rows(found_row.path, { live = true, now = later })
local task_rows_2 = subagents.rows(found_row.path, { live = true, now = later + 3600 })
if
  #task_rows ~= 1
  or task_rows[1].id ~= child_id
  or task_rows[1].description ~= "Smoke child"
  or task_rows[1].state ~= "done"
  or type(task_rows[1].runtime_s) ~= "number"
  or task_rows[1].runtime_s >= 60
  or task_rows[1].runtime_s ~= task_rows_2[1].runtime_s
then
  die(
    "finished subagent did not settle with a frozen runtime while parent is live: "
      .. vim.json.encode({ first = task_rows, later = task_rows_2 })
  )
end
step("antigravity_store listed & folded the conversation (+4 -1 on hello.lua) with its finished subagent")

local vpath = agy_store.path(cid)
local del_active_ok, del_active_err = agy_store.delete(vpath)
if del_active_ok or not tostring(del_active_err):find("active", 1, true) then
  die("expected active delete refusal, got: " .. tostring(del_active_ok) .. " / " .. tostring(del_active_err))
end
agy_launch.ended(launch_id, { tab = tab })
local del_ok, del_err = agy_store.delete(vpath)
if not del_ok then
  die("delete after the launch ended failed: " .. tostring(del_err))
end
if listed_row(cid) or uv.fs_stat(agy.brain_dir(cid)) or uv.fs_stat(agy.brain_dir(child_id)) then
  die("the deleted conversation or its subagent is still there")
end
local integrity = vim.trim(vim.fn.system({ "sqlite3", agy.summaries_db_path(), "PRAGMA integrity_check;" }))
if integrity ~= "ok" then
  die("SQLite integrity_check failed after delete: " .. integrity)
end
step("Delete refused the active conversation, then removed it and its subagent (integrity_check=ok)")

local uninst_ok, uninst_msg = agy_plugin.uninstall()
if not uninst_ok then
  die("plugin.uninstall failed: " .. tostring(uninst_msg))
end
if agy_plugin.status().installed then
  die("plugin still reported installed after uninstall")
end
step("Bundled plugin uninstalled cleanly")

--------------------------------------------------------------------------------
-- 2. The TUI without the plugin: title reports and the transcript
--------------------------------------------------------------------------------

events, interrupts = {}, 0
reply_delay_ms = 400
-- `open_files` left its file's tab current; the launch is built for that one.
tab = vim.api.nvim_get_current_tabpage()

local extra_settings = tmp_base .. "/extra-settings.json"
vim.fn.writefile({ vim.json.encode({ altScreenMode = "never" }) }, extra_settings)
local tui_cmd, tui_env = agy_launch.build("--settings " .. extra_settings, {
  for_tab = true,
  cwd = workspace,
  instance = { id = "tab:" .. tostring(tab) },
})
local tui_launch = tui_env.CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID
agy_launch.tab_started(tab, nil)

local title_reports = 0
local orig_title = agy_bridge.ingest_title
agy_bridge.ingest_title = function(...)
  title_reports = title_reports + 1
  return orig_title(...)
end

local screen, tui_exited = {}, false
tui_job = vim.fn.jobstart({ "sh", "-c", tui_cmd }, {
  cwd = workspace,
  env = vim.tbl_extend("force", base_env, tui_env),
  clear_env = true,
  pty = true,
  width = 110,
  height = 34,
  on_stdout = function(_, data)
    screen[#screen + 1] = table.concat(data, "\n")
  end,
  on_exit = function()
    tui_exited = true
  end,
})
assert_ok(tui_job > 0, "failed to start the agy TUI")

local function screen_text()
  local text = table.concat(screen)
  return (text:gsub("\27%[[0-9;?]*[A-Za-z]", ""):gsub("\27%][^\7\27]*\7", ""):gsub("\r", ""))
end
local function pause(ms)
  vim.wait(ms, function()
    return tui_exited
  end, 30)
end
local function keys(text)
  vim.fn.chansend(tui_job, text)
end
local function tui_state()
  local tracked = agy_bridge.get(tui_launch)
  return tracked and tracked.state or nil
end
local function tab_status()
  local tab_entry = status.get(tab)
  return tab_entry and tab_entry.state or "none"
end
local function wait_for(what, cond, timeout)
  if not vim.wait(timeout or 20000, function()
    return tui_exited or cond()
  end, 30) or tui_exited then
    die(
      ("the TUI did not reach: %s (agent_state=%s, tab status=%s, title reports=%d)\n%s\n%s"):format(
        what,
        tostring(tui_state()),
        tab_status(),
        title_reports,
        tui_cmd,
        screen_text():sub(-600)
      )
    )
  end
end

-- A fresh HOME starts in the first-run wizard: a colour scheme page, then terms.
wait_for("its first screen", function()
  return screen_text():find("[Next]", 1, true) ~= nil or tui_state() == "idle"
end)
if tui_state() ~= "idle" then
  pause(600)
  keys("\r")
  pause(800)
  keys("\27[B")
  pause(300)
  keys("\27[C")
  pause(300)
  keys("\r")
end
wait_for("an idle prompt", function()
  return tui_state() == "idle"
end)
pause(1000)
step("The TUI started under the launch's --settings and reported idle")

keys("SMOKE_TUI go")
pause(400)
keys("\r")

-- A write needs permission: the prompt is `tool_use`, and the tab waits on that call.
wait_for("waiting at the write's permission prompt", function()
  return tab_status() == "waiting"
end)
local first_cid = agy_bridge.get(tui_launch).conversation_id
local asked = nil
for _, ev in ipairs(events) do
  if ev.hook_event_name == "PermissionRequest" then
    asked = ev
  end
end
if not asked or asked.tool_name ~= "Write" or asked.tool_use_id ~= "step-2" then
  die("the prompt was not reported as the write it is about: " .. vim.json.encode(asked or {}))
end
if uv.fs_stat(tui_file) then
  die("the file was written before the prompt was answered")
end
step("A permission prompt was reported as waiting on its call (Write step-2)")

pause(500)
keys("\r")
wait_for("the write, once allowed", function()
  return uv.fs_stat(tui_file) ~= nil
end)

-- The background command asks too; allowed, it backgrounds and the next command asks.
wait_for("waiting at the background command's prompt", function()
  local last = events[#events]
  return tab_status() == "waiting" and last.hook_event_name == "PermissionRequest" and last.tool_name == "Bash"
end)
local bg_tool_id = events[#events] and events[#events].tool_use_id
pause(500)
keys("\r")

-- The long command asks too; allowed, it runs on and the tab is busy again.
wait_for("waiting at the command's prompt", function()
  local last = events[#events]
  return tab_status() == "waiting"
    and last.hook_event_name == "PermissionRequest"
    and last.tool_name == "Bash"
    and last.tool_use_id ~= bg_tool_id
end)
pause(500)
keys("\r")
wait_for("busy while the allowed command runs", function()
  return tab_status() == "busy" and tui_state() == "working"
end)
step("Answering a prompt put the tab back to busy while its command ran")

-- Cancelled while it runs: no result is written and no hook would fire. The
-- title's idle ends the turn, as an interrupt.
pause(1500)
keys("\27")
wait_for("idle after the turn was cancelled", function()
  return tab_status() == "idle" and tui_state() == "idle"
end, 10000)
if interrupts ~= 1 then
  die("a cancelled turn was not noted as one interrupt: " .. tostring(interrupts))
end
step("A turn cancelled while its command ran ended as an interrupt (tab idle)")

keys("/fork")
pause(400)
keys("\r")
wait_for("the fork's conversation", function()
  local tracked = agy_bridge.get(tui_launch)
  return tracked and tracked.conversation_id ~= first_cid
end)
step("/fork moved the launch onto " .. agy_bridge.get(tui_launch).conversation_id)

pcall(vim.fn.jobstop, tui_job)
vim.wait(5000, function()
  return tui_exited
end, 30)
agy_launch.ended(tui_launch, { tab = tab })

-- What the store shows of that conversation: the write counted, and the
-- cancelled command closed rather than running for ever.
local tui_row = listed_row(first_cid)
if not tui_row then
  die("the TUI's conversation is not listed")
end
local tui_summary = fold(tui_row.path)
local tui_stats = tui_summary.files[tui_file] or tui_summary.files[uv.fs_realpath(tui_file) or tui_file]
local cancelled = nil
for _, ev in ipairs(tui_summary.events) do
  if ev.tool == "Bash" then
    cancelled = ev
  end
end
if not tui_stats or tui_stats.added ~= 1 or not cancelled or cancelled.status ~= "interrupted" then
  die(
    "the store's view of the TUI conversation is off: file="
      .. vim.json.encode(tui_stats or {})
      .. " command="
      .. vim.json.encode(cancelled and { status = cancelled.status } or {})
  )
end
local bg_rows = subagents.rows(tui_row.path, { live = false })
local bg_row = nil
for _, row in ipairs(bg_rows) do
  if row.kind == "shell" then
    bg_row = row
    break
  end
end
if not bg_row or not bg_row.output_path or not uv.fs_stat(bg_row.output_path) then
  die("the store's Tasks pane did not record the background command with its log: " .. vim.json.encode(bg_rows))
end
step(
  "The store counted the write, shows the cancelled command as interrupted, and recorded the background command in Tasks ("
    .. bg_row.state
    .. ")"
)

--------------------------------------------------------------------------------
-- 3. An agent's name and fork mode, typed into its TUI by the bridge
--------------------------------------------------------------------------------

-- The bridge types through the registry, which knows only agents it launched;
-- these TUIs are started here, so their keys go to their jobs directly.
local agent_jobs = {}
agy_bridge._send_keys = function(entry, text)
  local job = agent_jobs[entry.launch_id]
  return job ~= nil and vim.fn.chansend(job, text) > 0
end

local function clean(chunks)
  local text = table.concat(chunks)
  return (text:gsub("\27%[[0-9;?]*[A-Za-z]", ""):gsub("\27%][^\7\27]*\7", ""):gsub("\r", ""))
end

local function index_title(cid)
  local out = vim.fn.system({
    "sqlite3",
    "-cmd",
    ".timeout 3000",
    "-cmd",
    "PRAGMA query_only = ON;",
    agy.summaries_db_path(),
    "SELECT title FROM conversation_summaries WHERE conversation_id = '" .. cid .. "';",
  })
  return vim.trim(out or "")
end

local function agent_tui(args, extra, key)
  local ctx = { for_tab = false, cwd = workspace, instance = { id = "agent:" .. key } }
  for field, value in pairs(extra) do
    ctx[field] = value
  end
  local cmd, env = agy_launch.build(args, ctx)
  local t = { lid = env.CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID, screen = {}, exited = false }
  agy_launch.started(t.lid, { agent_key = key })
  t.job = vim.fn.jobstart({ "sh", "-c", cmd }, {
    cwd = workspace,
    env = vim.tbl_extend("force", base_env, env),
    clear_env = true,
    pty = true,
    width = 110,
    height = 34,
    on_stdout = function(_, data)
      t.screen[#t.screen + 1] = table.concat(data, "\n")
    end,
    on_exit = function()
      t.exited = true
    end,
  })
  assert_ok(t.job > 0, "failed to start an agent's agy TUI")
  agent_jobs[t.lid] = t.job
  function t.entry()
    return agy_bridge.get(t.lid)
  end
  function t.wait(what, cond, timeout)
    if not vim.wait(timeout or 20000, function()
      return t.exited or cond()
    end, 30) or t.exited then
      die(("an agent's TUI did not reach: %s\n%s"):format(what, clean(t.screen):sub(-600)))
    end
  end
  function t.stop()
    pcall(vim.fn.jobstop, t.job)
    vim.wait(5000, function()
      return t.exited
    end, 30)
    agy_launch.ended(t.lid, { agent_key = key })
  end
  return t
end

local named = agent_tui("", { name = "smoke-named" }, "smoke-agent-1")
named.wait("an idle prompt", function()
  local entry = named.entry()
  return entry and entry.state == "idle"
end)
pause(800)
vim.fn.chansend(named.job, "SMOKE_AGENT hello")
pause(400)
vim.fn.chansend(named.job, "\r")
named.wait("its conversation", function()
  local entry = named.entry()
  return entry and entry.conversation_id ~= nil
end)
local named_cid = named.entry().conversation_id
named.wait("its name in the index", function()
  return index_title(named_cid) == "smoke-named"
end)
named.wait("its name in the title reports", function()
  return named.entry().title == "smoke-named"
end)
named.stop()
step("A new agent's name was typed as /rename after its first turn (index and title: smoke-named)")

local forking = agent_tui("--conversation " .. named_cid, { session_id = named_cid, fork = true }, "smoke-agent-2")
forking.wait("the copy /fork made", function()
  local entry = forking.entry()
  return entry and entry.conversation_id ~= nil and entry.conversation_id ~= named_cid
end)
local fork_cid = forking.entry().conversation_id
forking.stop()
step("Fork mode typed /fork once the resumed conversation was idle; the agent moved onto " .. fork_cid)

cleanup()
io.stdout:write("PASS: Antigravity end-to-end smoke test succeeded\n")
os.exit(0)
