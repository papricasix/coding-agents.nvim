-- Real-Neovim check for the Antigravity backend (no mocks):
--   1. `backend.of` is pure and safe inside a libuv fast-event callback (no E5560, zero fs_stat).
--   2. `scripts/antigravity_title.lua` prints a readable fallback window title on stdout and
--      delivers `emitted_us` over Neovim RPC into `antigravity.bridge`.
--   3. `agents/antigravity_store.lua` reads a real WAL-mode SQLite `conversation_summaries.db`,
--      computes real `vim.diff` overwrite counts, sets `last_reply_ts`, cascades child deletion,
--      and leaves SQLite `PRAGMA integrity_check` == "ok".
--   4. A recorded TUI run (tests/fixtures/antigravity/tui-prompts.json) drives the real per-tab
--      status through the bridge on real timers: `waiting` at each prompt, `idle` after a cancel.
--
-- Run:
--   mise exec -- nvim --headless -u NONE -l tests/nvim/antigravity_check.lua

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

local tmp_base = vim.fn.tempname()
local agy_home = tmp_base .. "/antigravity-cli"
local workspace = tmp_base .. "/ws"
vim.fn.mkdir(agy_home .. "/conversations", "p")
vim.fn.mkdir(workspace, "p")
agy_home = assert(uv.fs_realpath(agy_home))
workspace = assert(uv.fs_realpath(workspace))

local function cleanup()
  vim.env.CODING_AGENTS_ANTIGRAVITY_HOME = nil
  pcall(vim.fn.delete, tmp_base, "rf")
end

local function die(msg)
  cleanup()
  fail(msg)
end

vim.env.CODING_AGENTS_ANTIGRAVITY_HOME = agy_home

local antigravity = require("coding_agents.antigravity")
local backend = require("coding_agents.backend")
local bridge = require("coding_agents.antigravity.bridge")
local store = require("coding_agents.agents.antigravity_store")
local transcript = require("coding_agents.agents.transcript")

-- 1. Fast-context purity check for `backend.of` inside a real libuv timer callback.
local fast_done = false
local fast_err = nil
local fast_result = nil
local stat_calls = 0
local orig_exists = antigravity._exists
antigravity._exists = function(path)
  stat_calls = stat_calls + 1
  return orig_exists(path)
end

local timer = uv.new_timer()
timer:start(5, 0, function()
  local ok, res = pcall(backend.of, "8009fbf1-b1e9-4835-9e73-6cc99071363a")
  if not ok then
    fast_err = tostring(res)
  else
    fast_result = res
  end
  fast_done = true
  timer:stop()
  timer:close()
end)
assert_ok(
  vim.wait(2000, function()
    return fast_done
  end, 10),
  "fast-event timer did not fire"
)
antigravity._exists = orig_exists
if fast_err then
  die("backend.of raised in fast context: " .. fast_err)
end
if fast_result ~= "claude" or stat_calls ~= 0 then
  die(("expected claude with 0 fs_stat calls, got %s (%d stats)"):format(tostring(fast_result), stat_calls))
end
io.stdout:write("  [ok] backend.of is pure and safe inside a libuv fast-event callback (0 fs_stat)\n")

-- 2. Title script fallback stdout + live RPC with emitted_us.
local rpc_addr = vim.fn.serverstart()
assert_ok(type(rpc_addr) == "string" and rpc_addr ~= "", "serverstart failed")

local root_id = "11111111-1111-4111-8111-111111111111"
local child_id = "22222222-2222-4222-8222-222222222222"
local seen_events = {}
bridge._dispatch = function(ev)
  seen_events[#seen_events + 1] = ev
end
bridge.track("agy_check_1", { tab = 1, cwd = workspace, kind = "tab" })

local title_done = false
local title_stdout = {}
local title_stderr = {}
local title_job = vim.fn.jobstart({
  vim.v.progpath,
  "--headless",
  "-u",
  "NONE",
  "-l",
  repo_root .. "/scripts/antigravity_title.lua",
}, {
  env = {
    CODING_AGENTS_NVIM_SERVER = rpc_addr,
    CODING_AGENTS_NVIM_TAB = "1",
    CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID = "agy_check_1",
  },
  stdout_buffered = true,
  stderr_buffered = true,
  on_stdout = function(_, data)
    for _, line in ipairs(data or {}) do
      if line ~= "" then
        title_stdout[#title_stdout + 1] = line
      end
    end
  end,
  on_stderr = function(_, data)
    for _, line in ipairs(data or {}) do
      if line ~= "" then
        title_stderr[#title_stderr + 1] = line
      end
    end
  end,
  on_exit = function()
    title_done = true
  end,
})
assert_ok(title_job > 0, "failed to launch antigravity_title.lua")
vim.fn.chansend(
  title_job,
  vim.json.encode({
    conversation_id = root_id,
    conversation_title = "Check Title",
    agent_state = "working",
    cwd = workspace,
  })
)
vim.fn.chanclose(title_job, "stdin")
if not vim.wait(5000, function()
  return title_done and #seen_events >= 2
end, 20) then
  die(
    ("title script did not deliver RPC events (done=%s events=%d out=%s err=%s)"):format(
      tostring(title_done),
      #seen_events,
      vim.json.encode(title_stdout),
      vim.json.encode(title_stderr)
    )
  )
end
local out_line = table.concat(title_stdout, "\n")
if out_line ~= "✦ Check Title" then
  die("unexpected fallback window title stdout: " .. tostring(out_line))
end
local tracked = bridge.get("agy_check_1")
if not tracked or type(tracked.last_title_us) ~= "number" then
  die("title script did not record emitted_us timestamp")
end
bridge.untrack("agy_check_1")
io.stdout:write("  [ok] antigravity_title.lua emits fallback stdout and delivers RPC with timestamp\n")

-- 3. Real WAL-mode SQLite DB + vim.diff overwrite folding + cascade delete.
if vim.fn.executable("sqlite3") == 1 then
  local db = agy_home .. "/conversation_summaries.db"
  local init_sql = table.concat({
    "PRAGMA journal_mode = WAL;",
    "CREATE TABLE conversation_summaries (",
    "  conversation_id TEXT PRIMARY KEY, title TEXT, preview TEXT, step_count INTEGER,",
    "  last_modified_time TEXT, workspace_uris TEXT, status TEXT, agent_name TEXT,",
    "  parent_conversation_id TEXT, nesting_depth INTEGER, last_user_input_time TEXT",
    ");",
    "CREATE TABLE conversation_parents (conversation_id TEXT, parent_id TEXT);",
    string.format(
      "INSERT INTO conversation_summaries VALUES ('%s','Real WAL','hi',4,'2026-11-20 23:51:24+00:00','[\"file://%s\"]','CASCADE_RUN_STATUS_IDLE','','',0,'2026-11-20 23:51:20+00:00');",
      root_id,
      workspace
    ),
    string.format(
      "INSERT INTO conversation_summaries VALUES ('%s','','sub',2,'2026-11-20 23:51:24+00:00','[\"file://%s\"]','CASCADE_RUN_STATUS_IDLE','research','%s',1,'2026-11-20 23:51:21+00:00');",
      child_id,
      workspace,
      root_id
    ),
    string.format("INSERT INTO conversation_parents VALUES ('%s','%s');", child_id, root_id),
  }, " ")
  vim.fn.system({ "sqlite3", db, init_sql })
  if vim.v.shell_error ~= 0 then
    die("failed to create WAL test DB")
  end

  local logs = agy_home .. "/brain/" .. root_id .. "/.system_generated/logs"
  vim.fn.mkdir(logs, "p")
  local tf = logs .. "/transcript_full.jsonl"
  vim.fn.writefile({
    vim.json.encode({
      step_index = 0,
      type = "USER_INPUT",
      created_at = "2026-11-20T23:51:20Z",
      content = "<USER_REQUEST>\nedit\n</USER_REQUEST>",
    }),
    vim.json.encode({
      step_index = 1,
      type = "PLANNER_RESPONSE",
      created_at = "2026-11-20T23:51:21Z",
      tool_calls = { { name = "write_file", args = { Path = workspace .. "/f.lua", Content = "a\nb\nc\n" } } },
    }),
    vim.json.encode({
      step_index = 2,
      type = "GENERIC",
      status = "DONE",
      created_at = "2026-11-20T23:51:22Z",
      content = "Created file.",
    }),
    vim.json.encode({
      step_index = 3,
      type = "PLANNER_RESPONSE",
      created_at = "2026-11-20T23:51:23Z",
      tool_calls = {
        { name = "write_file", args = { Path = workspace .. "/f.lua", Content = "a\nB\nc\n", Overwrite = true } },
      },
    }),
    vim.json.encode({
      step_index = 4,
      type = "GENERIC",
      status = "DONE",
      created_at = "2026-11-20T23:51:24Z",
      content = "Created file.",
    }),
  }, tf)

  local child_logs = agy_home .. "/brain/" .. child_id .. "/.system_generated/logs"
  vim.fn.mkdir(child_logs, "p")
  vim.fn.writefile({
    vim.json.encode({
      step_index = 0,
      type = "SYSTEM_MESSAGE",
      status = "DONE",
      created_at = "2026-11-20T23:51:21Z",
      content = "The following is a <SYSTEM_MESSAGE> not actually sent by the user.\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-11-20T23:51:21Z sender="
        .. root_id
        .. " priority=MESSAGE_PRIORITY_HIGH content=check files\n</SYSTEM_MESSAGE>",
    }),
    vim.json.encode({
      step_index = 1,
      type = "PLANNER_RESPONSE",
      status = "DONE",
      created_at = "2026-11-20T23:51:24Z",
      input_tokens = 12000,
      output_tokens = 300,
      content = "All checked.",
    }),
  }, child_logs .. "/transcript_full.jsonl")

  local rows = store.list(workspace)
  if #rows ~= 1 or rows[1].id ~= root_id then
    die("expected 1 listed row from WAL DB, got " .. tostring(#rows))
  end

  local folded = nil
  transcript.summary(rows[1].path, function(s)
    folded = s
  end)
  assert_ok(
    vim.wait(3000, function()
      return folded ~= nil
    end, 10),
    "transcript.summary did not finish"
  )
  local fstat = folded.files[workspace .. "/f.lua"]
  -- Create (+3) + Overwrite (+1 -1 via real vim.diff) = +4 -1.
  if not fstat or fstat.added ~= 4 or fstat.removed ~= 1 then
    die("expected +4 -1 via real vim.diff, got " .. vim.json.encode(fstat or {}))
  end
  if (folded.last_reply_ts or 0) <= 0 then
    die("expected last_reply_ts > 0")
  end

  -- Completed subagent must show as done with frozen 3s runtime even when the
  -- parent is opened live many hours later.
  local subagents = require("coding_agents.agents.subagents")
  local child_vpath = store.child_path(root_id, child_id)
  local child_folded = nil
  transcript.summary(child_vpath, function(s)
    child_folded = s
  end)
  assert_ok(
    vim.wait(3000, function()
      return child_folded ~= nil
    end, 10),
    "child transcript.summary did not finish"
  )
  local later = transcript._iso_to_epoch("2026-11-20T23:51:24Z") + 13 * 3600
  local task_rows = subagents.rows(rows[1].path, { live = true, now = later })
  if #task_rows ~= 1 or task_rows[1].state ~= "done" or task_rows[1].runtime_s ~= 3 then
    die("expected finished subagent (done, 3s), got " .. vim.json.encode(task_rows))
  end

  local ok_del, del_err = store.delete(rows[1].path)
  if not ok_del then
    die("cascade delete failed: " .. tostring(del_err))
  end
  local remaining = vim.trim(vim.fn.system({ "sqlite3", db, "SELECT COUNT(*) FROM conversation_summaries;" }))
  if remaining ~= "0" then
    die("cascade delete left rows in conversation_summaries: " .. remaining)
  end
  local integrity = vim.trim(vim.fn.system({ "sqlite3", db, "PRAGMA integrity_check;" }))
  if integrity ~= "ok" then
    die("integrity_check failed: " .. integrity)
  end
  io.stdout:write("  [ok] WAL SQLite read, real vim.diff overwrite fold, last_reply_ts, and cascade delete passed\n")
end

-- 4. A recorded TUI run (tests/fixtures/antigravity/tui-prompts.json) through
--    the bridge into the real per-tab status: a prompt is `waiting`, its answer
--    `busy` again, a turn the user cancelled `idle` — on real timers.
do
  require("coding_agents").setup({
    backend = "antigravity",
    auto_start = false,
    status = { enabled = true },
    live_cursor = { enabled = false },
    plan = { enabled = false },
    agents = { enabled = false },
  })
  local status = require("coding_agents.status")
  local data =
    vim.json.decode(table.concat(vim.fn.readfile(repo_root .. "/tests/fixtures/antigravity/tui-prompts.json"), "\n"))
  bridge._dispatch = function(event, tab, agent_key)
    require("coding_agents.live_cursor").dispatch(event, tab, agent_key)
  end
  local tab = vim.api.nvim_get_current_tabpage()
  bridge.track("agy_check_4", { tab = tab, cwd = "/work/project", kind = "tab" })

  local function state()
    local entry = status.get(tab)
    return entry and entry.state or "none"
  end
  local seen = {}
  local function note(word)
    if seen[#seen] ~= word then
      seen[#seen + 1] = word
    end
  end
  for _, report in ipairs(data.reports) do
    local cid = report.payload.conversation_id
    if cid and cid ~= "" then
      local logs = agy_home .. "/brain/" .. cid .. "/.system_generated/logs"
      vim.fn.mkdir(logs, "p")
      local lines = {}
      for index = 1, report.lines do
        lines[#lines + 1] = vim.json.encode(data.transcripts[cid][index])
      end
      vim.fn.writefile(lines, logs .. "/transcript_full.jsonl")
    end
    bridge.ingest_title(vim.json.encode(report.payload), tab, "", "agy_check_4", report.at_ms * 1000)
    if report.payload.agent_state == "idle" and cid and cid ~= "" then
      -- A turn that ended unfinished is looked at once more before it is called cancelled.
      vim.wait(bridge.SETTLE_MS + 200, function()
        return false
      end, 20)
    end
    note(state())
  end
  local got = table.concat(seen, " ")
  -- Refused write, then: command, question and long command each asked and
  -- answered, the last one cancelled while it ran.
  local want = "none busy waiting busy idle busy waiting busy waiting busy waiting busy idle"
  if got ~= want then
    die("tab status over the recorded run:\n  got  " .. got .. "\n  want " .. want)
  end
  bridge.untrack("agy_check_4")
  io.stdout:write("  [ok] a recorded TUI run drives the tab status: waiting at each prompt, idle after a cancel\n")
end

cleanup()
io.stdout:write("PASS: tests/nvim/antigravity_check.lua succeeded\n")
os.exit(0)
