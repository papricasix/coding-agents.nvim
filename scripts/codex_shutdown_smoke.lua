-- Quit a real Neovim while Codex tab and agent terminals are still open.
-- The outer Neovim checks process exit, rather than trusting socket removal.
-- Idle, active (local fake model), and stalled-server cases, and two ways of
-- leaving by closing windows: the tab terminal's window first, then `:qa!`;
-- every window down to the last, then `:q!` on it. Isolated CODEX_HOME, no
-- authentication or model credits.
--   nvim --headless -u NONE -l scripts/codex_shutdown_smoke.lua
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local uv = vim.uv or vim.loop

local function run_child()
  vim.opt.rtp:prepend(root)
  vim.o.swapfile = false
  local home = vim.fn.tempname() .. "-codex-home"
  local project = vim.fn.tempname() .. "-project"
  vim.fn.mkdir(home, "p")
  vim.fn.mkdir(project, "p")
  vim.env.CODEX_HOME = home
  vim.fn.writefile({
    'model = "gpt-6-luna"',
    'model_provider = "fake"',
    'approval_policy = "never"',
    "check_for_update_on_startup = false",
    "[analytics]",
    "enabled = false",
    "[model_providers.fake]",
    'name = "fake"',
    'wire_api = "responses"',
    'base_url = "http://127.0.0.1:' .. vim.env.CODEX_SHUTDOWN_PORT .. '/v1"',
    "[tui]",
    "screen_reader_detection_done = true",
  }, home .. "/config.toml")
  vim.cmd.cd(project)
  require("coding_agents").setup({
    backend = "codex",
    auto_start = false,
    terminal = { provider = "native" },
    agents = { enabled = true },
    open_files = { enabled = false },
  })
  local terminal = require("coding_agents.terminal")
  terminal.open()
  local tab_buf = terminal.get_active_terminal_bufnr()
  local tab_job = vim.b[tab_buf].terminal_job_id
  vim.cmd("tabnew")
  local err, id = require("coding_agents.codex.launch").new_agent_thread({ cwd = project, name = "shutdown probe" })
  assert(id, err)
  local term, launch_err = require("coding_agents.agents.registry").launch(id, {
    cwd = project,
    win = vim.api.nvim_get_current_win(),
    tab = vim.api.nvim_get_current_tabpage(),
  })
  assert(term, launch_err)
  local server = require("coding_agents.codex.server")
  vim.wait(1000, function()
    return false
  end)
  if vim.env.CODEX_SHUTDOWN_BUSY == "1" then
    local turn_err = server.request_sync("turn/start", {
      threadId = id,
      input = { { type = "text", text = "shutdown probe", text_elements = {} } },
    })
    assert(not turn_err, turn_err)
    assert(
      vim.wait(10000, function()
        return uv.fs_stat(vim.env.CODEX_SHUTDOWN_REPORT .. "-busy") ~= nil
      end, 50),
      "model request did not start"
    )
  end
  for _, status in ipairs(vim.fn.jobwait({ server.status().job, tab_job, term.jobid }, 0)) do
    assert(status == -1, "a test process exited before Neovim quit")
  end
  vim.fn.writefile({
    vim.json.encode({
      socket = server.socket_path(),
      processes = {
        server = vim.fn.jobpid(server.status().job),
        tab = vim.fn.jobpid(tab_job),
        agent = vim.fn.jobpid(term.jobid),
      },
    }),
  }, vim.env.CODEX_SHUTDOWN_REPORT)
  if vim.env.CODEX_SHUTDOWN_STALLED == "1" then
    -- An unresponsive owned server cannot handle SIGTERM. The editor must
    -- allow jobstop's SIGKILL escalation to finish before it leaves.
    assert(uv.kill(vim.fn.jobpid(server.status().job), "sigstop") == 0)
  end
  local close = vim.env.CODEX_SHUTDOWN_CLOSE
  if close == "window" or close == "last" then
    -- The tab's Codex terminal keeps running in a buffer no window shows.
    vim.cmd("tabfirst")
    for _, win in ipairs(vim.fn.win_findbuf(tab_buf)) do
      vim.api.nvim_win_close(win, true)
    end
    assert(vim.fn.jobwait({ tab_job }, 0)[1] == -1, "closing the window ended the tab's Codex")
  end
  if close == "last" then
    vim.cmd("tabonly!")
    vim.cmd("only!")
    return "quit!"
  end
  return "qa!"
end

if vim.env.CODEX_SHUTDOWN_REPORT then
  local ok, quit = xpcall(run_child, debug.traceback)
  if not ok then
    vim.fn.writefile({ vim.json.encode({ error = quit }) }, vim.env.CODEX_SHUTDOWN_REPORT)
  end
  -- Exercise VimLeavePre even on setup failure; do not manually stop the jobs.
  vim.cmd(ok and quit or "cq!")
  return
end

vim.o.columns, vim.o.lines = 160, 50
local failures = 0
for _, scenario in ipairs({ "idle", "active", "stalled", "window", "last" }) do
  local report = vim.fn.tempname()
  -- Keep the fake model request open even after the child editor exits, to
  -- exercise termination during a turn instead of letting EOF finish it.
  local clients = {}
  local model = uv.new_tcp()
  model:bind("127.0.0.1", 0)
  model:listen(16, function()
    local client = uv.new_tcp()
    model:accept(client)
    clients[#clients + 1] = client
    local request, marked = "", false
    client:read_start(function(_, chunk)
      if not chunk then
        client:close()
        return
      end
      request = request .. chunk
      if not marked and request:match("^POST ") then
        marked = true
        vim.schedule(function()
          vim.fn.writefile({ "active" }, report .. "-busy")
        end)
      end
    end)
  end)
  local done, code = false, nil
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(0, buf)
  local job = vim.fn.termopen({
    vim.v.progpath,
    "-u",
    "NONE",
    "-i",
    "NONE",
    "-c",
    "luafile " .. vim.fn.fnameescape(root .. "/scripts/codex_shutdown_smoke.lua"),
  }, {
    env = {
      CODEX_SHUTDOWN_REPORT = report,
      CODEX_SHUTDOWN_PORT = tostring(model:getsockname().port),
      CODEX_SHUTDOWN_BUSY = (scenario == "active" or scenario == "stalled") and "1" or "0",
      CODEX_SHUTDOWN_STALLED = scenario == "stalled" and "1" or "0",
      CODEX_SHUTDOWN_CLOSE = (scenario == "window" or scenario == "last") and scenario or "",
    },
    on_exit = function(_, value)
      done, code = true, value
    end,
  })
  vim.wait(20000, function()
    return done
  end, 50)
  if not done then
    vim.fn.jobstop(job)
    vim.fn.jobwait({ job }, 3000)
    failures = failures + 1
    print("FAIL child Neovim did not exit")
  end
  local ok, lines = pcall(vim.fn.readfile, report)
  local data = ok and vim.json.decode(table.concat(lines, "\n")) or nil
  if not data or data.error or code ~= 0 then
    failures = failures + 1
    print(
      "FAIL "
        .. scenario
        .. " setup: "
        .. ((data and data.error) or table.concat(vim.api.nvim_buf_get_lines(buf, -21, -1, false), "\n"))
    )
  end
  if data and data.processes then
    for label, pid in pairs(data.processes) do
      local gone = vim.wait(3000, function()
        return uv.kill(pid, 0) == nil
      end, 50)
      print((gone and "PASS " or "FAIL ") .. scenario .. " exit: " .. label .. " process " .. pid .. " stopped")
      if not gone then
        failures = failures + 1
        -- Only the PIDs created by this isolated test. Leave no test orphans.
        uv.kill(pid, "sigkill")
      end
    end
    local gone = uv.fs_lstat(data.socket) == nil
    print((gone and "PASS " or "FAIL ") .. scenario .. " exit: owned socket removed")
    if not gone then
      failures = failures + 1
    end
  end
  vim.fn.delete(report)
  vim.fn.delete(report .. "-busy")
  for _, client in ipairs(clients) do
    if not client:is_closing() then
      client:close()
    end
  end
  model:close()
end
vim.cmd(failures == 0 and "qa!" or "cq!")
