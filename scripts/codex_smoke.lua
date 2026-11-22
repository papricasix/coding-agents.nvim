-- Live end-to-end check of the Codex backend against the real Codex CLI.
--
--   nvim --headless -u NONE -l scripts/codex_smoke.lua [fake|real] [model]
--
-- fake (the default) costs nothing: Codex runs in a throwaway CODEX_HOME whose
-- model provider is a scripted fake of the Responses API this script serves.
-- real copies authentication into an isolated home, on `model` (default gpt-6-luna),
-- in a throwaway project, and spends a few short turns.
--
-- What it drives, through the plugin as a user would: a tab terminal launching
-- Codex against the plugin's own Codex server on a thread made for it, a turn
-- that edits a file and runs a command, toggles that keep the thread, an agent
-- launched on a named thread, an unused thread deleted when its agent stops,
-- and the server going with Neovim.
--
-- Every check runs in a Neovim with a UI, which this script starts in a terminal
-- of its own (headless Neovim is unreliable beside a running TUI). Prints
-- PASS/FAIL per check and exits non-zero on any failure.
--
-- Harness traps:
--   * the native provider names the buffer after the executable only — read
--     `nvim_get_chan_info(job).argv` for the full command;
--   * `registry.stop` may close the agent's tab, so guard any later `tabclose`;
--   * an uncaught error during `-c luafile` leaves the inner Neovim waiting at
--     "Press ENTER" until the 600 s timeout (looks like a hang);
--   * a first-start model-availability announcement swallows input unless the
--     home's `config.toml` sets `[tui.model_availability_nux] "<model>" = 3`;
--   * raw rollout text can contain `task_complete` before the turn ends — await
--     the bridge's `Stop`/`StopFailure` instead.

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local script = root .. "/scripts/codex_smoke.lua"
local uv = vim.uv or vim.loop

--------------------------------------------------------------------------------
-- Outer: run the checks in a Neovim with a UI, relay what it printed.
--------------------------------------------------------------------------------

if not vim.env.CODEX_SMOKE_LOG then
  local mode = (arg and arg[1]) or "fake"
  local log = vim.fn.tempname()
  local done, code = false, nil
  vim.o.columns, vim.o.lines = 200, 60
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_buf_call(buf, function()
    vim.fn.termopen({ vim.v.progpath, "-u", "NONE", "-i", "NONE", "-c", "luafile " .. vim.fn.fnameescape(script) }, {
      env = {
        CODEX_SMOKE_LOG = log,
        CODEX_SMOKE_MODE = mode,
        CODEX_SMOKE_MODEL = arg and arg[2] or "",
        CODEX_SMOKE_CAPTURE = arg and arg[3] and vim.fn.fnamemodify(arg[3], ":p") or "",
      },
      on_exit = function(_, c)
        done, code = true, c
      end,
    })
  end)
  vim.wait(600000, function()
    return done
  end, 200)
  local ok, lines = pcall(vim.fn.readfile, log)
  io.write(table.concat(ok and lines or { "FAIL: no output" }, "\n"), "\n")
  vim.fn.delete(log)
  io.write(code == 0 and "ALL PASSED\n" or "SOME FAILED\n")
  vim.cmd(code == 0 and "qa!" or "cq!")
  return
end

--------------------------------------------------------------------------------
-- Inner: the checks.
--------------------------------------------------------------------------------

vim.opt.rtp:prepend(root)
vim.o.swapfile = false
local out = assert(io.open(vim.env.CODEX_SMOKE_LOG, "w"))
local mode = vim.env.CODEX_SMOKE_MODE
local failures = 0
local function say(line)
  out:write(line, "\n")
  out:flush()
end
local function check(name, ok, detail)
  say((ok and "PASS " or "FAIL ") .. name .. (detail and ("  (" .. tostring(detail) .. ")") or ""))
  if not ok then
    failures = failures + 1
  end
  return ok
end
local function wait(ms, cond)
  return vim.wait(ms, cond, 50)
end

local project = vim.fn.resolve(vim.fn.tempname() .. "-codex-smoke")
vim.fn.mkdir(project, "p")
project = uv.fs_realpath(project) or project
vim.fn.writefile({ "hello" }, project .. "/a.txt")
vim.fn.system({ "git", "-C", project, "init", "-q" })
vim.cmd.cd(project)

--------------------------------------------------------------------------------
-- A fake of the Responses API (fake mode): each request takes the first unused
-- step whose `match` is in its body; with none left, a short "ok" reply.
--------------------------------------------------------------------------------

local function sse(event, data)
  return "event: " .. event .. "\ndata: " .. vim.json.encode(data) .. "\n\n"
end

local profile_model_used = false
local function fake_model(steps)
  local used, count = {}, 0
  local server = uv.new_tcp()
  server:bind("127.0.0.1", 0)
  server:listen(64, function()
    local client = uv.new_tcp()
    server:accept(client)
    local buffer = ""
    client:read_start(function(err, chunk)
      if err or not chunk then
        client:close()
        return
      end
      buffer = buffer .. chunk
      local stop = buffer:find("\r\n\r\n", 1, true)
      if not stop then
        return
      end
      local head = buffer:sub(1, stop - 1)
      local length = tonumber(head:lower():match("content%-length:%s*(%d+)")) or 0
      if #buffer - (stop + 3) < length then
        return
      end
      client:read_stop()
      local body = buffer:sub(stop + 4, stop + 3 + length)
      if head:match("^GET") then
        local json = '{"models":[],"data":[]}'
        client:write(
          "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: "
            .. #json
            .. "\r\nconnection: close\r\n\r\n"
            .. json
        )
        client:shutdown(function()
          client:close()
        end)
        return
      end
      count = count + 1
      if body:find("smoke profile prompt", 1, true) then
        profile_model_used = profile_model_used or vim.json.decode(body).model == "gpt-5.6-luna"
      end
      local items
      for index, step in ipairs(steps) do
        if not used[index] and (not step.match or body:find(step.match, 1, true)) then
          used[index] = true
          items = type(step.items) == "function" and step.items(body) or step.items
          break
        end
      end
      items = items
        or {
          {
            type = "message",
            id = "msg_ok_" .. count,
            role = "assistant",
            status = "completed",
            content = { { type = "output_text", text = "ok", annotations = {} } },
          },
        }
      local stream = sse("response.created", { type = "response.created", response = { id = "resp_" .. count } })
      for _, item in ipairs(items) do
        stream = stream .. sse("response.output_item.done", { type = "response.output_item.done", item = item })
      end
      stream = stream
        .. sse("response.completed", {
          type = "response.completed",
          response = {
            id = "resp_" .. count,
            usage = {
              input_tokens = 100,
              input_tokens_details = { cached_tokens = 40 },
              output_tokens = 7,
              output_tokens_details = { reasoning_tokens = 2 },
              total_tokens = 107,
            },
          },
        })
      client:write("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n" .. stream)
      client:shutdown(function()
        client:close()
      end)
    end)
  end)
  return server:getsockname().port
end

local model = (vim.env.CODEX_SMOKE_MODEL ~= "" and vim.env.CODEX_SMOKE_MODEL) or "gpt-6-luna"
if mode == "fake" then
  local port = fake_model({
    {
      -- An edit on a thread that asks before its edits (read-only, on-request).
      match = "smoke approval prompt",
      items = {
        {
          type = "custom_tool_call",
          id = "ctc_ask",
          status = "completed",
          call_id = "call_patch_ask",
          name = "apply_patch",
          input = "*** Begin Patch\n*** Add File: approved.txt\n+approved\n*** End Patch\n",
        },
      },
    },
    {
      match = "smoke tab prompt",
      items = {
        {
          type = "custom_tool_call",
          id = "ctc_1",
          status = "completed",
          call_id = "call_patch_1",
          name = "apply_patch",
          input = "*** Begin Patch\n*** Update File: a.txt\n@@\n-hello\n+hello codex\n*** End Patch\n",
        },
        {
          type = "function_call",
          id = "fc_1",
          status = "completed",
          call_id = "call_exec_1",
          name = "exec_command",
          arguments = vim.json.encode({ cmd = "cat a.txt", yield_time_ms = 1000 }),
        },
        {
          type = "function_call",
          id = "fc_child",
          status = "completed",
          call_id = "call_spawn_1",
          name = "spawn_agent",
          namespace = "collaboration",
          arguments = vim.json.encode({ task_name = "smoke_child", message = "Reply child done.", fork_turns = "none" }),
        },
      },
    },
    {
      -- The turn's second request carries the command's output. (Codex's title
      -- request also quotes the prompt, so the prompt alone would not do.)
      match = "call_exec_1",
      items = function(body)
        local name = body:match("mcp__[%w_%-]+__open_files")
          or ("mcp__" .. require("claude_agents.opencode.mcp").server_name():gsub("[^%w_]", "_") .. "__open_files")
        return {
          {
            type = "custom_tool_call",
            id = "ctc_open",
            status = "completed",
            call_id = "call_open_1",
            name = "exec",
            input = "const r = await tools." .. name .. "(" .. vim.json.encode({
              files = { { path = project .. "/a.txt" } },
              layout = "split",
              focus = false,
            }) .. "); text(r);",
          },
        }
      end,
    },
    {
      match = "call_open_1",
      items = {
        {
          type = "message",
          id = "msg_tab",
          role = "assistant",
          status = "completed",
          content = { { type = "output_text", text = "tab done", annotations = {} } },
        },
      },
    },
    {
      -- A command that runs a while, to be seen running in the agents view.
      match = "smoke slow prompt",
      items = {
        {
          type = "function_call",
          id = "fc_slow",
          status = "completed",
          call_id = "call_slow_1",
          name = "exec_command",
          arguments = vim.json.encode({ cmd = "sleep 4; echo slept", yield_time_ms = 15000 }),
        },
      },
    },
  })
  local home = vim.fn.tempname() .. "-codex-home"
  vim.fn.mkdir(home, "p")
  vim.fn.writefile({
    'model = "' .. model .. '"',
    'model_provider = "fake"',
    "check_for_update_on_startup = false",
    'approval_policy = "never"',
    "[model_providers.fake]",
    'name = "fake"',
    'base_url = "http://127.0.0.1:' .. port .. '/v1"',
    'wire_api = "responses"',
    "[features]",
    "multi_agent_v2 = true",
    "[agents]",
    "enabled = true",
    "[analytics]",
    "enabled = false",
    '[projects."' .. project .. '"]',
    'trust_level = "trusted"',
    "[tui]",
    "screen_reader_detection_done = true",
    "[tui.model_availability_nux]",
    '"gpt-6-luna" = 3',
    '"gpt-5.6-terra" = 3',
    '"gpt-5.6-luna" = 3',
  }, home .. "/config.toml")
  vim.env.CODEX_HOME = home
end
if mode == "real" then
  local original_home = require("claude_agents.codex").home()
  local home = vim.fn.tempname() .. "-codex-real-home"
  vim.fn.mkdir(home, "p", 448)
  for _, name in ipairs({ "auth.json", "models_cache.json" }) do
    local source = original_home .. "/" .. name
    if uv.fs_stat(source) then
      assert(uv.fs_copyfile(source, home .. "/" .. name))
      uv.fs_chmod(home .. "/" .. name, 384)
    end
  end
  vim.fn.writefile({
    'model = "' .. model .. '"',
    'model_reasoning_effort = "low"',
    "[features]",
    "multi_agent_v2 = true",
    "[agents]",
    "enabled = true",
    '[projects."' .. project .. '"]',
    'trust_level = "trusted"',
    "[tui]",
    "screen_reader_detection_done = true",
    "[tui.model_availability_nux]",
    '"gpt-6-luna" = 3',
    '"gpt-5.6-luna" = 3',
    '"gpt-5.6-terra" = 3',
  }, home .. "/config.toml")
  vim.env.CODEX_HOME = home
end
say("mode " .. mode .. ", model " .. model .. ", CODEX_HOME " .. (vim.env.CODEX_HOME or "~/.codex"))

require("claude_agents").setup({
  backend = "codex",
  log_level = "warn",
  session_persistence = "external",
  terminal = { provider = "native" },
  diff_opts = { provider = "native" },
  live_cursor = { enabled = true, mode = "preview" },
  agents = { enabled = true },
  -- Settings that differ from what the home's config and the trusted project
  -- would give (approval never, workspace-write, the model's default effort).
  profiles = {
    list = {
      {
        name = "smoke model",
        backend = "codex",
        model = "gpt-5.6-luna",
        effort = "low",
        approval = "on-request",
        sandbox = "read-only",
      },
    },
  },
})

local opened_by_codex = false
local open_files = require("claude_agents.open_files")
local original_open = open_files.open
open_files.open = function(request, asker)
  if asker and asker.backend == "codex" then
    opened_by_codex = true
  end
  return original_open(request, asker)
end
local live_cursor = require("claude_agents.live_cursor")
local seen_diff_preview = nil
local orig_show_diff = live_cursor.show_diff
live_cursor.show_diff = function(file, new_text, old_text)
  seen_diff_preview = { file = file, new_text = new_text, old_text = old_text }
  return orig_show_diff(file, new_text, old_text)
end
local bridge = require("claude_agents.codex.bridge")
local codex = require("claude_agents.codex")
local cx_launch = require("claude_agents.codex.launch")
local server = require("claude_agents.codex.server")
-- This test explicitly asks to open its fixture. Allow only this test's MCP
-- server, in the isolated home; production approvals remain with the TUI.
server.contribute(function()
  return {
    args = {
      "-c",
      "mcp_servers." .. require("claude_agents.opencode.mcp").server_name() .. '.default_tools_approval_mode="approve"',
    },
  }
end)
local terminal = require("claude_agents.terminal")

---Type a prompt into a Codex terminal: the text, then Enter on its own, as a
---person would (the TUI reads a burst ending in Enter as a paste).
local function type_prompt(bufnr, text)
  local chan = vim.b[bufnr].terminal_job_id
  vim.api.nvim_chan_send(chan, text)
  vim.wait(700)
  vim.api.nvim_chan_send(chan, "\r")
end

local function rollout_text(id)
  local path = codex.rollout_path(id)
  local ok, lines = pcall(vim.fn.readfile, path or "")
  return ok and table.concat(lines, "\n") or ""
end

---What a thread's last turn ran with, from its rollout's `turn_context` — not
---the request body, whose `reasoning.effort` says the default whenever the
---fake serves no model list.
---@return string|nil summary `effort/approval/sandbox`
local function turn_settings(id)
  local last
  for line in rollout_text(id):gmatch("[^\n]+") do
    local ok, record = pcall(vim.json.decode, line)
    if ok and type(record) == "table" and record.type == "turn_context" and type(record.payload) == "table" then
      local p = record.payload
      local sandbox = type(p.sandbox_policy) == "table" and p.sandbox_policy.type or p.sandbox_policy
      last = tostring(p.effort) .. "/" .. tostring(p.approval_policy) .. "/" .. tostring(sandbox)
    end
  end
  return last
end
local PROFILE_SETTINGS = "low/on-request/read-only"

-- An existing conversation must also work as the first Codex launch in a
-- fresh Neovim: no thread/start call is available to start the server for it.
if mode == "fake" then
  local threads = require("claude_agents.codex.threads")
  local create_err, existing = threads.create_sync({ cwd = project, name = "cold resume" })
  assert(existing, create_err)
  local previous_job = server.status().job
  server.stop()
  vim.fn.jobwait({ previous_job }, 5000)
  check("cold resume begins with no owned server", not server.is_ready())
  -- Give a prematurely spawned TUI enough time to expose the missing socket.
  -- Before the fix the bridge only started this server after terminal spawn.
  local start_server = server._spawn
  server._spawn = function(argv, opts)
    vim.wait(1000)
    return start_server(argv, opts)
  end
  local registry = require("claude_agents.agents.registry")
  local spawn = registry._spawn
  local ready_at_spawn = false
  registry._spawn = function(cmd, opts)
    ready_at_spawn = server.is_ready() and uv.fs_stat(server.socket_path()) ~= nil
    return spawn(cmd, opts)
  end
  vim.cmd("tabnew")
  local resume_tab = vim.api.nvim_get_current_tabpage()
  local term, launch_err = registry.launch(existing, {
    win = vim.api.nvim_get_current_win(),
    tab = resume_tab,
    cwd = project,
    resume = true,
    profile = "smoke model",
  })
  registry._spawn = spawn
  server._spawn = start_server
  check("existing-thread TUI starts only after its server is ready", ready_at_spawn, launch_err)
  wait(2500, function()
    return term and term.exited
  end)
  check("first resume keeps its terminal alive", term and not term.exited)
  if term then
    type_prompt(term.bufnr, "smoke profile prompt: reply ok")
    wait(10000, function()
      return profile_model_used
    end)
  end
  local tail
  if not profile_model_used and term and vim.api.nvim_buf_is_valid(term.bufnr) then
    local lines = {}
    for _, line in ipairs(vim.api.nvim_buf_get_lines(term.bufnr, 0, -1, false)) do
      if line:match("%S") then
        lines[#lines + 1] = line
      end
    end
    tail = "\n" .. table.concat(lines, "\n", math.max(1, #lines - 15))
  end
  check("a resumed TUI uses the profile's model for its next turn", profile_model_used, tail)
  local resumed_settings
  wait(5000, function()
    resumed_settings = turn_settings(existing)
    return resumed_settings ~= nil
  end)
  check(
    "a profile's effort, approval and sandbox are what the resumed thread's turn ran with",
    resumed_settings == PROFILE_SETTINGS,
    tostring(resumed_settings)
  )
  -- A thread the TUI makes itself takes the effort from the launch's `-c`
  -- override; approval and sandbox come from the home's config (a `--remote`
  -- TUI refuses overrides of either).
  local made, made_done
  local dispatch = bridge._dispatch
  bridge._dispatch = function(event, ...)
    if event.hook_event_name == "SessionStart" and event.session_id ~= existing then
      made = event.session_id
    elseif
      made
      and event.session_id == made
      and (event.hook_event_name == "Stop" or event.hook_event_name == "StopFailure")
    then
      made_done = true
    end
    return dispatch(event, ...)
  end
  if term then
    type_prompt(term.bufnr, "/new")
    wait(15000, function()
      return made ~= nil
    end)
    if made then
      type_prompt(term.bufnr, "smoke profile new thread prompt: reply ok")
      wait(30000, function()
        return made_done
      end)
    end
  end
  bridge._dispatch = dispatch
  local made_settings
  wait(5000, function()
    made_settings = made and turn_settings(made)
    return made_settings ~= nil
  end)
  check(
    "a thread the TUI makes itself (/new) runs with the profile's effort, the config's approval and sandbox",
    made_settings == "low/never/workspace-write",
    tostring(made_settings)
      .. (
        term and not made_done and ("\n" .. table.concat(vim.api.nvim_buf_get_lines(term.bufnr, 0, -1, false), "\n"))
        or ""
      )
  )
  registry.stop(made or existing)
  wait(5000, function()
    return bridge.get(made or existing) == nil and bridge.get(existing) == nil
  end)
  server.request_sync("thread/delete", { threadId = existing })
  if made then
    server.request_sync("thread/delete", { threadId = made })
  end
  if vim.api.nvim_tabpage_is_valid(resume_tab) and #vim.api.nvim_list_tabpages() > 1 then
    vim.api.nvim_set_current_tabpage(resume_tab)
    vim.cmd("tabclose")
  end

  -- Also verify a fresh tab launched under a profile (`thread/start` path).
  vim.cmd("tabnew")
  local profile_tab = vim.api.nvim_get_current_tabpage()
  terminal.launch_profile("smoke model")
  local pt_thread = cx_launch.tab_session(profile_tab)
  local pt_buf = terminal.get_active_terminal_bufnr()
  check("a fresh tab launched under a profile created a thread", codex.is_thread_id(pt_thread), pt_thread)
  if pt_buf and pt_thread then
    local pt_done = false
    local pt_dispatch = bridge._dispatch
    bridge._dispatch = function(event, ...)
      if
        event.session_id == pt_thread and (event.hook_event_name == "Stop" or event.hook_event_name == "StopFailure")
      then
        pt_done = true
      end
      return pt_dispatch(event, ...)
    end
    wait(8000, function()
      return table.concat(vim.api.nvim_buf_get_lines(pt_buf, 0, -1, false), "\n"):find("Ask Codex", 1, true) ~= nil
    end)
    type_prompt(pt_buf, "smoke profile tab start prompt: reply ok")
    wait(30000, function()
      return pt_done
    end)
    bridge._dispatch = pt_dispatch
    local pt_settings
    wait(5000, function()
      pt_settings = turn_settings(pt_thread)
      return pt_settings ~= nil
    end)
    check(
      "a fresh tab launched under a profile runs with its effort, approval and sandbox",
      pt_settings == PROFILE_SETTINGS,
      tostring(pt_settings)
    )
    pcall(vim.fn.jobstop, vim.b[pt_buf].terminal_job_id)
    wait(5000, function()
      return bridge.get(pt_thread) == nil
    end)
    server.request_sync("thread/delete", { threadId = pt_thread })
  end
  if vim.api.nvim_tabpage_is_valid(profile_tab) and #vim.api.nvim_list_tabpages() > 1 then
    vim.api.nvim_set_current_tabpage(profile_tab)
    vim.cmd("tabclose")
  end
end

-- 1. A tab's Codex, on a thread the launch made.
local tab = vim.api.nvim_get_current_tabpage()
terminal.open()
local thread = cx_launch.tab_session(tab)
check("the tab's launch made a Codex thread", codex.is_thread_id(thread), thread)
check("the thread is on disk before the TUI uses it", codex.rollout_path(thread) ~= nil)
check("the plugin's Codex server is running", server.is_ready(), server.status().err)
local tab_buf = terminal.get_active_terminal_bufnr()
local argv = tab_buf and vim.api.nvim_get_chan_info(vim.b[tab_buf].terminal_job_id).argv or {}
check(
  "the terminal runs codex resume <thread> --remote <the plugin's socket>",
  table.concat(argv, " "):find("resume " .. tostring(thread) .. " --remote unix://" .. server.socket_path(), 1, true),
  table.concat(argv, " ")
)

---What a terminal shows, for a failure's detail.
local function screen(bufnr)
  local lines = {}
  for _, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
    if line:match("%S") then
      lines[#lines + 1] = vim.trim(line)
    end
  end
  return table.concat(lines, " | "):sub(-1500)
end
check("the terminal is stamped as Codex's", tab_buf and vim.b[tab_buf].claudecode_backend == "codex")
local entry = bridge.get(thread)
check("the thread is followed as the tab's", entry and entry.kind == "tab" and entry.tab == tab)
check(
  "session persistence keeps the thread for the tab",
  require("claude_agents.session_state").get(tab).session_id == thread
)

local trail = {}
local dispatch = bridge._dispatch
bridge._dispatch = function(event, source_tab, agent_key)
  if event.session_id == thread then
    trail[event.hook_event_name] = true
  end
  return dispatch(event, source_tab, agent_key)
end

local mcp_err, mcp_status = server.request_sync(
  "mcpServerStatus/list",
  { serverName = require("claude_agents.opencode.mcp").server_name(), threadId = thread }
)
local mcp_ready = not mcp_err
  and mcp_status
  and mcp_status.data
  and mcp_status.data[1]
  and mcp_status.data[1].tools
  and mcp_status.data[1].tools.open_files
check("Codex discovered the open_files MCP tool", mcp_ready ~= nil and mcp_ready ~= false, mcp_err)
local token =
  require("claude_agents.opencode.mcp").service_config().headers[require("claude_agents.opencode.mcp").TOKEN_HEADER]
local process_args = vim.fn.system({ "ps", "-p", tostring(vim.fn.jobpid(server.status().job)), "-o", "command=" })
check(
  "the running app-server's argv contains no MCP token",
  vim.v.shell_error == 0 and process_args:find("app-server", 1, true) and not process_args:find(token, 1, true)
)
-- 2. A turn.
wait(4000, function()
  local lines = vim.api.nvim_buf_get_lines(tab_buf, 0, -1, false)
  return table.concat(lines, "\n"):find("Ask Codex", 1, true) ~= nil
end)
type_prompt(
  tab_buf,
  mode == "fake" and "smoke tab prompt"
    or "Use apply_patch to change hello to hello codex in a.txt (do not edit via shell), then run cat a.txt. Use collaboration.spawn_agent to create one child named smoke_child whose only task is to reply child done. Finally open a.txt in my editor with open_files. Keep replies short."
)
local turned = wait(mode == "fake" and 30000 or 120000, function()
  return trail.Stop == true or trail.StopFailure == true
end)
check(
  "the turn ran to its end",
  turned and not trail.StopFailure,
  (not turned or trail.StopFailure) and screen(tab_buf) or nil
)
check(
  "its edit is on disk",
  table.concat(vim.fn.readfile(project .. "/a.txt"), "\n") == "hello codex",
  failures > 0 and screen(tab_buf) or nil
)

wait(3000, function()
  return trail.Stop
end)
check(
  "the bridge reported busy, tools and completion",
  trail.UserPromptSubmit and trail.PreToolUse and trail.PostToolUse and trail.Stop
)
if mode == "fake" then
  wait(1000, function()
    return seen_diff_preview ~= nil
  end)
  check(
    "live_cursor received old/new text for Codex apply_patch",
    seen_diff_preview ~= nil
      and seen_diff_preview.file == project .. "/a.txt"
      and type(seen_diff_preview.old_text) == "string"
      and vim.trim(seen_diff_preview.old_text) == "hello"
      and type(seen_diff_preview.new_text) == "string"
      and vim.trim(seen_diff_preview.new_text) == "hello codex",
    vim.inspect(seen_diff_preview)
  )
end
local store = require("claude_agents.agents.codex_store")
local listed = store.list(project)
local found = false
for _, row in ipairs(listed) do
  if row.id == thread then
    found = true
  end
end
check("the agents store lists the tab's Codex conversation", found)
local sum
require("claude_agents.agents.transcript").summary(store.path(thread), function(value)
  sum = value
end)
wait(3000, function()
  return sum ~= nil
end)
check(
  "the agents view folds the Codex edit",
  sum and sum.added == 1 and sum.removed == 1,
  sum and vim.inspect({ added = sum.added, removed = sum.removed })
)

if not opened_by_codex then
  for line in rollout_text(thread):gmatch("[^\n]+") do
    local ok, row = pcall(vim.json.decode, line)
    local payload = ok and row.payload or {}
    if payload.call_id == "call_open_1" then
      say("MCP diagnostic: " .. vim.json.encode(payload))
    end
  end
end
check("Codex called open_files with its thread attributed", opened_by_codex)
local child_rows = {}
wait(5000, function()
  store._reset()
  require("claude_agents.agents.transcript").summary(store.path(thread), function() end)
  child_rows = store.scandir("codex://" .. thread .. "/subagents") or {}
  return #child_rows >= 2
end)
check("the agents store exposes the Codex subagent", #child_rows >= 2)
local tasks = require("claude_agents.agents.subagents")
local task_rows = {}
local finished_child = wait(5000, function()
  tasks.refresh(store.path(thread))
  task_rows = tasks.rows(store.path(thread), { live = true })
  return #task_rows == 1 and task_rows[1].state == "done"
end)
check("Tasks marks the actual Codex child finished while its parent stays open", finished_child)
local child_row = task_rows[1]
check("Tasks shows the child's task name", child_row and (child_row.description or ""):find("smoke_child", 1, true))
check(
  "Tasks counts the child's tokens",
  child_row and type(child_row.tokens) == "number" and child_row.tokens > 0,
  child_row and tostring(child_row.tokens)
)
local later = tasks.rows(store.path(thread), { live = true, now = os.time() + 3600 })[1]
check(
  "the completed child's runtime stays bounded and does not keep counting",
  child_row and child_row.runtime_s and child_row.runtime_s < 60 and later and later.runtime_s == child_row.runtime_s
)
if vim.env.CODEX_SMOKE_CAPTURE and vim.env.CODEX_SMOKE_CAPTURE ~= "" then
  local task_buf = vim.api.nvim_create_buf(false, true)
  require("claude_agents.agents.render").subagents(task_buf, task_rows, { width = 70 })
  vim.fn.writefile(vim.api.nvim_buf_get_lines(task_buf, 0, -1, false), vim.env.CODEX_SMOKE_CAPTURE .. ".tasks")
  vim.api.nvim_buf_delete(task_buf, { force = true })
end

-- A TUI rename must reach the shared sessions parser without another turn.
type_prompt(tab_buf, "/rename Codex renamed smoke")
local renamed = wait(6000, function()
  require("claude_agents.agents.transcript").summary(store.path(thread), function(value)
    sum = value
  end)
  return sum and sum.title == "Codex renamed smoke"
end)
check("a TUI rename updates the sessions title without a new turn", renamed)

-- 2b. A command that runs a while: the agents view shows it running, though
-- the rollout records a call only once it has finished.
local function slow_calls()
  local folded
  require("claude_agents.agents.transcript").summary(store.path(thread), function(value)
    folded = value
  end)
  local found = {}
  for _, event in ipairs(folded and folded.events or {}) do
    if event.tool == "Bash" and type(event.label) == "string" and event.label:find("sleep 4", 1, true) then
      found[#found + 1] = event
    end
  end
  return found
end
trail = {}
type_prompt(
  tab_buf,
  mode == "fake" and "smoke slow prompt" or "Run the shell command `sleep 4; echo slept`, then reply done."
)
local running_seen = wait(mode == "fake" and 20000 or 90000, function()
  local calls = slow_calls()
  return (calls[1] and calls[1].status == "running") or trail.Stop == true
end) and slow_calls()[1] and slow_calls()[1].status == "running"
check("a command still running shows as running in the agents view", running_seen, vim.inspect(slow_calls()))
wait(mode == "fake" and 20000 or 90000, function()
  return trail.Stop == true or trail.StopFailure == true
end)
local settled = wait(5000, function()
  local calls = slow_calls()
  return #calls == 1 and calls[1].status == "done"
end)
check("once finished it is one row, done", settled, vim.inspect(slow_calls()))

if vim.env.CODEX_SMOKE_CAPTURE and vim.env.CODEX_SMOKE_CAPTURE ~= "" then
  vim.fn.writefile(vim.api.nvim_buf_get_lines(tab_buf, 0, -1, false), vim.env.CODEX_SMOKE_CAPTURE)
end
vim.api.nvim_set_current_tabpage(tab)
-- 3. Toggles keep the thread.
terminal.simple_toggle()
terminal.simple_toggle()
check("a toggle keeps the tab's thread", cx_launch.tab_session(tab) == thread)

-- 3b. The TUI moves to another thread (`/new`), and back (`/resume <id>`): the
-- tab follows, through the thread id the launch puts in the TUI's title.
local seen, post_state = {}, nil
local status = require("claude_agents.status")
local ask_thread
local before_moves = bridge._dispatch
bridge._dispatch = function(event, source_tab, agent_key)
  local id = event.session_id or "?"
  seen[id] = seen[id] or {}
  seen[id][event.hook_event_name] = true
  local result = before_moves(event, source_tab, agent_key)
  if id == ask_thread and event.hook_event_name == "PostToolUse" and not post_state then
    local now = status.get(source_tab)
    post_state = now and now.state
  end
  return result
end
type_prompt(tab_buf, "/new")
local moved = wait(15000, function()
  local now = cx_launch.tab_session(tab)
  return now ~= nil and now ~= thread
end)
local fresh = cx_launch.tab_session(tab)
check(
  "/new in the TUI moves the tab onto the new thread",
  moved and bridge.get(fresh) and bridge.get(fresh).tab == tab and bridge.get(thread) == nil,
  not moved and screen(tab_buf) or nil
)
check("the tab's status reports the switch", seen[fresh] and seen[fresh].SessionStart)
type_prompt(tab_buf, mode == "fake" and "smoke new thread prompt" or "Reply ok.")
local fresh_turn = wait(mode == "fake" and 30000 or 120000, function()
  return seen[fresh] and (seen[fresh].Stop or seen[fresh].StopFailure)
end)
check(
  "the new thread's first turn is followed",
  fresh_turn and seen[fresh].UserPromptSubmit and seen[fresh].Stop,
  not fresh_turn and screen(tab_buf) or vim.inspect(seen[fresh])
)
check(
  "session persistence keeps the new thread for the tab",
  require("claude_agents.session_state").get(tab).session_id == fresh
)
type_prompt(tab_buf, "/resume " .. thread)
local back = wait(15000, function()
  return cx_launch.tab_session(tab) == thread
end)
check(
  "/resume <thread> moves the tab back",
  back and bridge.get(thread) and bridge.get(thread).tab == tab,
  not back and screen(tab_buf) or nil
)
if mode == "fake" then
  type_prompt(tab_buf, "/clear")
  local cleared = wait(15000, function()
    local now = cx_launch.tab_session(tab)
    return now ~= nil and now ~= thread and now ~= fresh
  end)
  local clear_thread = cx_launch.tab_session(tab)
  check(
    "/clear in the TUI moves the tab onto a new thread",
    cleared and bridge.get(clear_thread) and bridge.get(clear_thread).tab == tab,
    not cleared and screen(tab_buf) or nil
  )
  local back2 = false
  if cleared then
    type_prompt(tab_buf, "/resume " .. thread)
    back2 = wait(15000, function()
      return cx_launch.tab_session(tab) == thread
    end)
  end
  check(
    "/resume <thread> moves the tab back after /clear",
    cleared and back2 and bridge.get(thread) and bridge.get(thread).tab == tab,
    not (cleared and back2) and screen(tab_buf) or nil
  )
end

-- 3c. A thread that asks before its edits: the tab waits at the prompt and is
-- busy again once the approved edit's result is in.
vim.cmd("tabnew")
local ask_tab = vim.api.nvim_get_current_tabpage()
local ask_err, ask_res = server.request_sync("thread/start", {
  cwd = require("claude_agents.utils").realpath(project),
  approvalPolicy = "on-request",
  sandbox = "read-only",
})
ask_thread = type(ask_res) == "table" and type(ask_res.thread) == "table" and ask_res.thread.id or nil
check("a read-only, on-request thread was made", ask_thread ~= nil, ask_err)
server.request_sync("thread/section/move", { threadId = ask_thread, sectionId = vim.NIL })
cx_launch.note_tab_thread(ask_tab, ask_thread)
terminal.open()
local ask_buf = terminal.get_active_terminal_bufnr()
wait(8000, function()
  return ask_buf and table.concat(vim.api.nvim_buf_get_lines(ask_buf, 0, -1, false), "\n"):find("Ask Codex", 1, true)
end)
type_prompt(
  ask_buf,
  mode == "fake" and "smoke approval prompt"
    or "Use apply_patch to create approved.txt containing the word approved. Do nothing else."
)
local asked = wait(mode == "fake" and 30000 or 120000, function()
  local now = status.get(ask_tab)
  return now and now.state == "waiting"
end)
check("an edit waiting for approval shows the tab waiting", asked, not asked and screen(ask_buf) or nil)
-- The request reaches the bridge before the TUI has drawn its prompt; a key
-- sent sooner is lost.
wait(10000, function()
  return screen(ask_buf):find("Press enter to confirm", 1, true) ~= nil
end)
vim.wait(300)
vim.api.nvim_chan_send(vim.b[ask_buf].terminal_job_id, "\r")
local landed = wait(20000, function()
  return post_state ~= nil
end)
check(
  "the approved edit's result shows the tab busy again",
  landed and post_state == "busy",
  (not landed and screen(ask_buf)) or tostring(post_state)
)
check("the approved edit is on disk", vim.fn.filereadable(project .. "/approved.txt") == 1)
wait(15000, function()
  return seen[ask_thread] and seen[ask_thread].Stop
end)
bridge._dispatch = before_moves
vim.fn.jobstop(vim.b[ask_buf].terminal_job_id)
wait(5000, function()
  return bridge.get(ask_thread) == nil
end)
if vim.api.nvim_tabpage_is_valid(ask_tab) and #vim.api.nvim_list_tabpages() > 1 then
  vim.api.nvim_set_current_tabpage(ask_tab)
  pcall(vim.cmd, "tabclose")
end
vim.api.nvim_set_current_tabpage(tab)

-- 4. An agent, on a named thread.
vim.cmd("tabnew")
local agent_tab = vim.api.nvim_get_current_tabpage()
local err, agent_thread = cx_launch.new_agent_thread({ cwd = project, name = "smoke agent" })
check("an agent's thread was made", agent_thread ~= nil, err)
local registry = require("claude_agents.agents.registry")
local term, launch_err =
  registry.launch(agent_thread, { win = vim.api.nvim_get_current_win(), tab = agent_tab, cwd = project })
check("the agent launched", term ~= nil, launch_err)
local agent_entry = bridge.get(agent_thread)
check(
  "the agent is followed as an agent",
  agent_entry and agent_entry.kind == "agent" and agent_entry.agent_key == (term and term.agent_key)
)
local index = table.concat(vim.fn.readfile(codex.home() .. "/session_index.jsonl"), "\n")
check("the agent's thread carries its name", index:find('"thread_name":"smoke agent"', 1, true) ~= nil)
wait(3000, function()
  return false
end)
registry.stop(agent_thread)
local deleted = wait(10000, function()
  return codex.rollout_path(agent_thread) == nil
end)
check("an agent's thread that saw no prompt is deleted when it stops", deleted)

-- 4b. Deleting from the agents view: refused while a TUI here follows the
-- thread, or while a process other than this Neovim's Codex server has its
-- rollout open (a Codex running elsewhere).
local ok_follow, follow_err = store.delete(store.path(thread))
check(
  "deleting a thread a TUI here follows is refused",
  ok_follow == false and tostring(follow_err):find("active", 1, true) ~= nil,
  follow_err
)
local spare_err, spare = require("claude_agents.codex.threads").create_sync({ cwd = project, name = "smoke delete" })
local spare_rollout = spare and codex.rollout_path(spare)
check("a thread to delete was made", spare_rollout ~= nil, spare_err)
local holder = spare_rollout and vim.fn.jobstart({ "tail", "-f", spare_rollout }) or -1
wait(500, function()
  return false
end)
store._reset()
local ok_held, held_err = store.delete(store.path(spare))
check(
  "deleting a thread another process holds open is refused",
  ok_held == false and tostring(held_err):find("running Codex", 1, true) ~= nil,
  held_err
)
pcall(vim.fn.jobstop, holder)
vim.fn.jobwait({ holder }, 2000)
local ok_free, free_err = store.delete(store.path(spare))
check("once nothing else holds it, the thread is deleted", ok_free == true and wait(5000, function()
  return codex.rollout_path(spare) == nil
end), free_err)

-- 5. Attach an agent to the tab's thread, then close each independently.
local attached, attach_err = registry.launch(thread, {
  win = vim.api.nvim_get_current_win(),
  tab = agent_tab,
  cwd = project,
  resume = true,
})
check("a second terminal attaches to the same owned thread", attached ~= nil, attach_err)
wait(2500, function()
  return attached and attached.exited
end)
check("both terminals stay alive", attached and not attached.exited and vim.fn.jobwait({
  vim.b[tab_buf].terminal_job_id,
}, 0)[1] == -1)
vim.fn.jobstop(vim.b[tab_buf].terminal_job_id)
wait(5000, function()
  return cx_launch.tab_session(tab) == nil
end)
local remaining = bridge.get(thread)
check(
  "closing the tab keeps the agent's tracking",
  attached and remaining and remaining.agent_key == attached.agent_key
)
trail = {}
if attached then
  type_prompt(attached.bufnr, "smoke surviving attachment: reply ok")
  wait(15000, function()
    return trail.UserPromptSubmit and trail.Stop
  end)
end
check("the surviving terminal still receives live turn events", trail.UserPromptSubmit and trail.Stop)
registry.stop(thread)
wait(5000, function()
  return bridge.get(thread) == nil
end)
if vim.api.nvim_tabpage_is_valid(agent_tab) and #vim.api.nvim_list_tabpages() > 1 then
  pcall(vim.cmd, "tabclose")
end
vim.api.nvim_set_current_tabpage(tab)
check("the thread is forgotten after its last terminal closes", bridge.get(thread) == nil)
check("a thread that was used is kept", codex.rollout_path(thread) ~= nil)

-- 6. Explicit stop removes the socket. codex_shutdown_smoke.lua separately
-- quits Neovim with running terminals and verifies the owned PIDs disappear.
local socket = server.socket_path()
server.stop()
check("the server's socket is gone", uv.fs_lstat(socket) == nil)

out:close()
vim.cmd(failures == 0 and "qa!" or "cq!")
