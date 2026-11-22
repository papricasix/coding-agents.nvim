-- luacheck: globals expect
require("tests.busted_setup")

-- A Codex launch: which thread it opens (named, forked, the tab's, or a new one
-- made on the plugin's server first), the command and environment, and how the
-- launch is followed once its process runs.
describe("launching Codex", function()
  local launch, threads, bridge, profiles, codex, session_state
  local created, forked, closed
  local server_ready, server_error
  local model_requests

  local THREAD = "01a1da5a-a624-7512-81aa-170b29a20124"
  local NEW = "01a1da79-8890-7bd1-9b27-ef0bde9f6e0c"
  local SOCKET = "/run/nvim/claude_agents-codex-123.sock"

  local function ctx(overrides)
    local out = { instance = { id = "i" }, for_tab = false, cwd = "/proj", user_env = { FROM_CONFIG = "1" } }
    for key, value in pairs(overrides or {}) do
      out[key] = value
    end
    return out
  end

  before_each(function()
    for _, name in ipairs({
      "claude_agents.codex",
      "claude_agents.codex.launch",
      "claude_agents.codex.threads",
      "claude_agents.codex.bridge",
      "claude_agents.codex.server",
      "claude_agents.profiles",
      "claude_agents.session_state",
      "claude_agents.backend",
    }) do
      package.loaded[name] = nil
    end
    codex = require("claude_agents.codex")
    codex.setup({})
    server_ready, server_error, model_requests = false, nil, {}
    package.loaded["claude_agents.codex.server"] = {
      ensure_sync = function()
        if server_error then
          return server_error
        end
        server_ready = true
        return nil, {}
      end,
      listen = function()
        return function() end
      end,
      request = function() end,
      request_sync = function(method, params)
        model_requests[#model_requests + 1] = { method = method, params = params }
      end,
      socket_path = function()
        return SOCKET
      end,
    }
    created, forked, closed = {}, {}, {}
    threads = require("claude_agents.codex.threads")
    threads.create_sync = function(opts)
      created[#created + 1] = opts
      return nil, NEW
    end
    threads.fork_sync = function(id)
      forked[#forked + 1] = id
      return nil, "01a1da5f-3fd4-74b1-b8de-80e3868cf7a3"
    end
    threads.closed = function(id)
      closed[#closed + 1] = id
    end
    profiles = require("claude_agents.profiles")
    profiles._io = {
      read = function() end,
      write = function()
        return true
      end,
      stat = function() end,
    }
    profiles._executable = function()
      return true
    end
    profiles.setup({
      profiles = {
        list = {
          { name = "subscription", key = "s", auth = "subscription", model = "opus" },
          {
            name = "Codex · luna",
            key = "l",
            backend = "codex",
            model = "gpt-6-luna",
            args = "--search",
            env = { P = "2" },
          },
          {
            name = "Codex · careful",
            key = "c",
            backend = "codex",
            model = "gpt-6-luna",
            effort = "low",
            approval = "on-request",
            sandbox = "read-only",
          },
        },
      },
    })
    session_state = require("claude_agents.session_state")
    session_state.reset()
    session_state.setup({ session_persistence = "off" })
    bridge = require("claude_agents.codex.bridge")
    launch = require("claude_agents.codex.launch")
    launch._threads = threads
  end)

  describe("reading a command line", function()
    it("takes Claude's words for a conversation and a fork, and Codex's own", function()
      local args = launch.parse_args({ "--resume", THREAD, "--search" })
      expect(args.target).to_be(THREAD)
      assert.is_false(args.fork)
      expect(table.concat(args.rest, " ")).to_be("--search")
      expect(launch.parse_args({ "-r", THREAD, "--fork-session" }).fork).to_be_true()
      expect(launch.parse_args({ "--session-id=" .. THREAD }).target).to_be(THREAD)
      local own = launch.parse_args({ "fork", THREAD, "-m", "gpt-6-luna" })
      expect(own.target).to_be(THREAD)
      assert.is_true(own.fork)
      expect(table.concat(own.rest, " ")).to_be("-m gpt-6-luna")
      -- A prompt that starts with "resume" is a prompt.
      expect(launch.parse_args({ "resume", "the", "work" }).target).to_be_nil()
    end)
  end)

  describe("an agent", function()
    it("waits for the owned server before handing an existing thread to the TUI", function()
      local cmd = launch.build("--resume " .. THREAD, ctx())
      assert.is_true(server_ready)
      assert_contains(cmd, "resume " .. THREAD .. " --remote")
      assert.equals(0, #created)
    end)

    it("reports a server startup failure before spawning a resume terminal", function()
      server_error = "socket failed to open"
      assert.has_error(function()
        launch.build("--resume " .. THREAD, ctx())
      end, "Codex: socket failed to open")
      assert.is_nil(bridge.get(THREAD))
    end)

    it("makes a new thread on the plugin's server and opens it there", function()
      launch._title_items = function()
        return nil
      end
      local cmd, env = launch.build("", ctx({ name = "plan-2" }))
      expect(cmd).to_be(
        "codex resume "
          .. NEW
          .. " --remote unix://"
          .. SOCKET
          .. " -c "
          .. require("claude_agents.utils").shell_word('tui.terminal_title=["thread-name","project-name","thread-id"]')
      )
      expect(created[1].cwd).to_be("/proj")
      expect(created[1].name).to_be("plan-2")
      expect(env.FROM_CONFIG).to_be("1")
    end)

    it("puts the thread id last in the TUI's title, keeping the user's own items", function()
      -- How a terminal is followed onto another thread (`/new`, `/resume`, …).
      local utils = require("claude_agents.utils")
      launch._title_items = function()
        return { "project-name", "git-branch" }
      end
      assert_contains(
        launch.build("", ctx()),
        "-c " .. utils.shell_word('tui.terminal_title=["project-name","git-branch","thread-id"]')
      )
      launch._title_items = function()
        return { "thread-id", "project-name" }
      end
      assert_contains(
        launch.build("", ctx()),
        "-c " .. utils.shell_word('tui.terminal_title=["thread-id","project-name"]')
      )
      -- A title the command line sets itself is the user's to keep.
      local own = launch.build("-c tui.terminal_title=[] --search", ctx())
      local _, count = own:gsub("tui%.terminal_title", "")
      expect(count).to_be(1)
    end)

    it("reads the user's own title items from Codex's config", function()
      expect(table.concat(launch._title_items_from('[tui]\nterminal_title = ["project-name", "run-state"]\n'), ",")).to_be(
        "project-name,run-state"
      )
      expect(table.concat(launch._title_items_from('tui.terminal_title = [ "spinner" ]\n'), ",")).to_be("spinner")
      expect(table.concat(launch._title_items_from("[tui]\nterminal_title = []\n"), ",")).to_be("")
      -- Another table's key of the same name is not the title.
      expect(launch._title_items_from('[tui]\ntheme = "x"\n[other]\nterminal_title = ["a"]\n')).to_be_nil()
      expect(launch._title_items_from("")).to_be_nil()
    end)

    it("opens the thread a command names, forked when asked", function()
      local cmd = launch.build("--resume " .. THREAD, ctx())
      assert_contains(cmd, "resume " .. THREAD .. " --remote")
      expect(#created).to_be(0)
      cmd = launch.build("--resume " .. THREAD .. " --fork-session", ctx())
      expect(forked[1]).to_be(THREAD)
      assert_contains(cmd, "resume 01a1da5f-3fd4-74b1-b8de-80e3868cf7a3 --remote")
    end)

    it("runs under a Codex profile: its model on the new thread, its arguments and environment on the TUI", function()
      local cmd, env, profile = launch.build("", ctx({ profile = "Codex · luna" }))
      expect(profile).to_be("Codex · luna")
      expect(created[1].model).to_be("gpt-6-luna")
      expect(cmd:sub(-9)).to_be(" --search")
      expect(env.P).to_be("2")
    end)

    it("takes the model picker's model over the profile's", function()
      launch.build("", ctx({ profile = "Codex · luna", model = "gpt-6-sol" }))
      expect(created[1].model).to_be("gpt-6-sol")
    end)

    it("applies a profile model when resuming an existing thread", function()
      launch.build("--resume " .. THREAD, ctx({ profile = "Codex · luna" }))
      assert.equals("thread/resume", model_requests[1] and model_requests[1].method)
      assert.equals("gpt-6-luna", model_requests[1].params.model)
      assert.equals(THREAD, model_requests[1].params.threadId)
      assert.equals(0, #created)
    end)

    it("leaves the model of a thread a TUI already runs alone (a toggle rebuilds the command)", function()
      bridge.track(THREAD, { tab = 1, kind = "tab", cwd = "/proj" })
      launch.build("--resume " .. THREAD, ctx({ profile = "Codex · luna" }))
      launch.build("--resume " .. THREAD, ctx({ profile = "Codex · careful" }))
      for _, request in ipairs(model_requests) do
        assert.are_not.equals("thread/resume", request.method)
      end
      bridge._reset()
    end)

    describe("a profile's effort, approval and sandbox", function()
      local utils = require("claude_agents.utils")
      local EFFORT = "-c " .. utils.shell_word('model_reasoning_effort="low"')

      it("go on the new thread; the effort also on the TUI, for the threads it makes itself", function()
        local cmd = launch.build("", ctx({ profile = "Codex · careful" }))
        expect(created[1].model).to_be("gpt-6-luna")
        expect(created[1].effort).to_be("low")
        expect(created[1].approval).to_be("on-request")
        expect(created[1].sandbox).to_be("read-only")
        -- A freshly created thread already got its settings on `thread/start`.
        expect(#model_requests).to_be(0)
        assert_contains(cmd, EFFORT)
        -- A TUI resuming over --remote refuses approval and sandbox overrides,
        -- and a model override puts the thread back on the config's model.
        assert_not_contains(cmd, "approval_policy")
        assert_not_contains(cmd, "sandbox_mode")
        assert_not_contains(cmd, "model=")
        assert_not_contains(cmd, "gpt-6-luna")
      end)

      it("go on a resumed thread no TUI runs", function()
        launch.build("--resume " .. THREAD, ctx({ profile = "Codex · careful" }))
        local resume = model_requests[1]
        assert.equals("thread/resume", resume and resume.method)
        assert.equals(THREAD, resume.params.threadId)
        assert.equals("gpt-6-luna", resume.params.model)
        assert.equals("low", resume.params.config.model_reasoning_effort)
        assert.equals("on-request", resume.params.approvalPolicy)
        assert.equals("read-only", resume.params.sandbox)
      end)

      it("leave an effort the command line sets itself to it", function()
        local cmd = launch.build("-c 'model_reasoning_effort=\"high\"'", ctx({ profile = "Codex · careful" }))
        assert_not_contains(cmd, EFFORT)
        cmd = launch.build("--config=model_reasoning_effort=high", ctx({ profile = "Codex · careful" }))
        assert_not_contains(cmd, EFFORT)
        -- Another key, a dotted subtable key, or a non-config word is not the top-level setting.
        cmd = launch.build("-c my_model_reasoning_effort=high", ctx({ profile = "Codex · careful" }))
        assert_contains(cmd, EFFORT)
        cmd = launch.build("-c profiles.fast.model_reasoning_effort=high", ctx({ profile = "Codex · careful" }))
        assert_contains(cmd, EFFORT)
        cmd = launch.build("model_reasoning_effort=high", ctx({ profile = "Codex · careful" }))
        assert_contains(cmd, EFFORT)
      end)

      it("are none of a profile that sets none", function()
        local cmd = launch.build("", ctx({ profile = "Codex · luna" }))
        expect(created[1].effort).to_be_nil()
        assert_not_contains(cmd, "model_reasoning_effort")
        assert_not_contains(cmd, "approval_policy")
        assert_not_contains(cmd, "sandbox_mode")
      end)

      it("go on a new agent's thread", function()
        local err, id = launch.new_agent_thread({ cwd = "/proj", name = "plan", profile = "Codex · careful" })
        expect(err).to_be_nil()
        expect(id).to_be(NEW)
        expect(created[1].name).to_be("plan")
        expect(created[1].effort).to_be("low")
        expect(created[1].approval).to_be("on-request")
        expect(created[1].sandbox).to_be("read-only")
      end)

      it("lets one-shot model and effort overrides win over the profile's on build and new_agent_thread", function()
        local cmd = launch.build("", ctx({ profile = "Codex · careful", model = "gpt-6-astra", effort = "high" }))
        expect(created[1].model).to_be("gpt-6-astra")
        expect(created[1].effort).to_be("high")
        expect(created[1].approval).to_be("on-request")
        assert_contains(cmd, "-c " .. utils.shell_word('model_reasoning_effort="high"'))
        assert_not_contains(cmd, EFFORT)

        local err, id = launch.new_agent_thread({
          cwd = "/proj",
          name = "override",
          profile = "Codex · careful",
          model = "gpt-6-astra",
          effort = "xhigh",
        })
        expect(err).to_be_nil()
        expect(id).to_be(NEW)
        expect(created[2].model).to_be("gpt-6-astra")
        expect(created[2].effort).to_be("xhigh")
        expect(created[2].sandbox).to_be("read-only")
      end)
    end)

    it("ignores another CLI's profile", function()
      local cmd, _, profile = launch.build("", ctx({ profile = "subscription" }))
      expect(profile).to_be_nil()
      expect(created[1].model).to_be_nil()
      assert_not_contains(cmd, "opus")
    end)

    it("says why when no thread can be made", function()
      threads.create_sync = function()
        return "could not start a Codex thread: the Codex server exited (1)", nil
      end
      local ok, err = pcall(launch.build, "", ctx())
      assert.is_false(ok)
      assert_contains(err, "Codex: could not start a Codex thread")
    end)

    it("is followed once its process runs, under its launch key and profile", function()
      local remembered
      profiles.remember = function(id, name)
        remembered = { id, name }
      end
      launch.build("", ctx({ profile = "Codex · luna" }))
      expect(bridge.get(NEW)).to_be_nil()
      launch.started(NEW, { agent_key = "3:" .. NEW })
      local entry = bridge.get(NEW)
      expect(entry.kind).to_be("agent")
      expect(entry.agent_key).to_be("3:" .. NEW)
      expect(entry.cwd).to_be("/proj")
      expect(remembered[1]).to_be(NEW)
      expect(remembered[2]).to_be("Codex · luna")
    end)

    it("stops being followed when it ends, and an unused thread goes unless it is relaunched", function()
      launch.build("", ctx())
      launch.started(NEW, {})
      launch.ended(NEW, { keep = true })
      expect(#closed).to_be(0)
      expect(bridge.get(NEW)).to_be_nil()
      launch.ended(NEW, {})
      expect(closed[1]).to_be(NEW)
    end)

    it("does not delete a thread until its last terminal closes", function()
      launch.build("", ctx({ for_tab = true }))
      local tab = vim.api.nvim_get_current_tabpage()
      launch.tab_started(tab, vim.api.nvim_create_buf(false, true))
      launch.build("--resume " .. NEW, ctx())
      launch.started(NEW, { agent_key = "second" })
      launch.ended(NEW, { tab = tab })
      assert.equals(0, #closed)
      assert.equals("second", bridge.get(NEW).agent_key)
      launch.ended(NEW, { agent_key = "second" })
      assert.same({ NEW }, closed)
      assert.is_nil(bridge.get(NEW))
    end)
  end)

  describe("a tab", function()
    it("does not stamp another backend after a toggle and profile switch", function()
      local tab = vim.api.nvim_get_current_tabpage()
      launch.build("", ctx({ for_tab = true }))
      launch.tab_started(tab, vim.api.nvim_create_buf(false, true))
      launch.build("", ctx({ for_tab = true })) -- toggle: no process starts
      launch.ended(NEW, { tab = tab, keep = true })
      assert.is_nil(launch.tab_session(tab))
      local other_buf = vim.api.nvim_create_buf(false, true)
      launch.tab_started(tab, other_buf)
      assert.is_nil(vim.b[other_buf].claudecode_backend)
      assert.is_nil(bridge.get(NEW))
      -- A deliberate Codex relaunch still stamps and follows the thread.
      launch.build("--resume " .. NEW, ctx({ for_tab = true }))
      launch.tab_started(tab, other_buf)
      assert.equals("codex", vim.b[other_buf].claudecode_backend)
      assert.is_truthy(bridge.get(NEW))
    end)
    it("keeps its thread across toggles, and stamps its terminal when it starts", function()
      local first = launch.build("", ctx({ for_tab = true }))
      local second = launch.build("", ctx({ for_tab = true }))
      expect(second).to_be(first)
      expect(#created).to_be(1)
      local tab = vim.api.nvim_get_current_tabpage()
      expect(launch.tab_session(tab)).to_be(NEW)
      local buf = vim.api.nvim_create_buf(false, true)
      launch.tab_started(tab, buf)
      expect(vim.b[buf].claudecode_backend).to_be("codex")
      expect(vim.b[buf].claudecode_launch_id).to_be(NEW)
      expect(bridge.get(NEW).kind).to_be("tab")
      launch.ended(NEW, { tab = tab })
      expect(launch.tab_session(tab)).to_be_nil()
    end)

    it("hands a Codex terminal's title to the bridge under the launch it started as", function()
      local seen = {}
      bridge.title = function(launch_id, title)
        seen[#seen + 1] = { launch_id = launch_id, title = title }
      end
      -- A tab's terminal: its stamp.
      local tab_buf = vim.api.nvim_create_buf(false, true)
      vim.b[tab_buf].claudecode_backend = "codex"
      vim.b[tab_buf].claudecode_launch_id = THREAD
      launch._on_term_request(tab_buf, { sequence = "\27]0;0-proj | 01a200a1-70e7-7ec2-945d-57224...\7" })
      expect(seen[1].launch_id).to_be(THREAD)
      expect(seen[1].title).to_be("0-proj | 01a200a1-70e7-7ec2-945d-57224...")
      -- An agent's terminal: the registry's record of it (0.10 hands the sequence alone).
      local agent_buf = vim.api.nvim_create_buf(false, true)
      vim.b[agent_buf].claudecode_backend = "codex"
      package.loaded["claude_agents.agents.registry"] = {
        session_for_buf = function(buf)
          return buf == agent_buf and NEW or nil
        end,
        get = function(id)
          return id == NEW and { session_id = NEW } or nil
        end,
      }
      launch._on_term_request(agent_buf, "\27]2;0-proj | 01a1da79-8890-7bd1-9b27-ef0bd...")
      package.loaded["claude_agents.agents.registry"] = nil
      expect(seen[2].launch_id).to_be(NEW)
      -- Another CLI's terminal, or a sequence that is no title: nothing.
      local other = vim.api.nvim_create_buf(false, true)
      vim.b[other].claudecode_backend = "antigravity"
      launch._on_term_request(other, { sequence = "\27]0;x" })
      launch._on_term_request(tab_buf, { sequence = "\27]8;;file:///a\7" })
      expect(#seen).to_be(2)
    end)

    it("reopens the thread its TUI moved to, after a toggle", function()
      local tab = vim.api.nvim_get_current_tabpage()
      launch.build("", ctx({ for_tab = true }))
      launch.tab_started(tab, vim.api.nvim_create_buf(false, true))
      -- `/new` in the TUI: the bridge followed it there.
      launch.note_tab_thread(tab, THREAD)
      expect(launch.tab_session(tab)).to_be(THREAD)
      assert_contains(launch.build("", ctx({ for_tab = true })), "resume " .. THREAD .. " --remote")
      expect(#created).to_be(1)
    end)

    it("goes back to the thread session persistence has for it, while Codex still has it", function()
      session_state.setup({ session_persistence = "external" })
      codex.rollout_path = function(id)
        return id == THREAD and "/cx/rollout.jsonl" or nil
      end
      local tab = vim.api.nvim_get_current_tabpage()
      session_state.note_session_id(tab, THREAD, "/proj")
      local cmd = launch.build("", ctx({ for_tab = true }))
      assert_contains(cmd, "resume " .. THREAD .. " ")
      expect(#created).to_be(0)
    end)

    it("makes a new one when the tab's was Claude's, and keeps that to fall back to", function()
      session_state.setup({ session_persistence = "external" })
      codex.rollout_path = function()
        return nil
      end
      local tab = vim.api.nvim_get_current_tabpage()
      session_state.note_session_id(tab, "8009fbf1-b1e9-4835-9e73-6cc99071363a", "/proj")
      local cmd = launch.build("", ctx({ for_tab = true }))
      assert_contains(cmd, "resume " .. NEW .. " ")
      expect(session_state.get(tab).session_id).to_be(NEW)
      expect(session_state.get(tab).fallback).to_be("8009fbf1-b1e9-4835-9e73-6cc99071363a")
    end)
  end)

  describe("threads", function()
    local requests, server

    before_each(function()
      package.loaded["claude_agents.codex.threads"] = nil
      threads = require("claude_agents.codex.threads")
      requests = {}
      server = {
        answers = {},
        request_sync = function(method, params)
          requests[#requests + 1] = { method = method, params = params }
          local answer = server.answers[method]
          if type(answer) == "function" then
            return answer(params)
          end
          return nil, answer or {}
        end,
        request = function(method, params, cb)
          requests[#requests + 1] = { method = method, params = params }
          local answer = server.answers[method]
          cb(nil, type(answer) == "function" and answer(params) or answer or {})
        end,
        is_ready = function()
          return true
        end,
      }
      threads._server = function()
        return server
      end
      server.answers["thread/start"] = { thread = { id = NEW } }
    end)

    it("starts a thread and saves it unnamed, so Codex titles it", function()
      local err, id = threads.create_sync({ cwd = "/proj", model = "gpt-6-luna" })
      expect(err).to_be_nil()
      expect(id).to_be(NEW)
      expect(requests[1].method).to_be("thread/start")
      expect(requests[1].params.model).to_be("gpt-6-luna")
      expect(requests[2].method).to_be("thread/section/move")
      expect(requests[2].params.threadId).to_be(NEW)
      assert.is_true(threads.created_here(NEW))
    end)

    it("starts it with a launch's effort, approval and sandbox", function()
      threads.create_sync({ cwd = "/proj", effort = "low", approval = "never", sandbox = "workspace-write" })
      local params = requests[1].params
      expect(params.config.model_reasoning_effort).to_be("low")
      expect(params.approvalPolicy).to_be("never")
      expect(params.sandbox).to_be("workspace-write")
      expect(params.model).to_be_nil()
      requests = {}
      threads.create_sync({ cwd = "/proj" })
      expect(requests[1].params.config).to_be_nil()
      expect(requests[1].params.approvalPolicy).to_be_nil()
      expect(requests[1].params.sandbox).to_be_nil()
    end)

    it("saves a named one by naming it", function()
      threads.create_sync({ cwd = "/proj", name = "plan-2" })
      expect(requests[2].method).to_be("thread/name/set")
      expect(requests[2].params.name).to_be("plan-2")
    end)

    it("reports a server that would not start it, or not save it", function()
      server.answers["thread/start"] = function()
        return "the Codex server exited (1)", nil
      end
      local err = threads.create_sync({ cwd = "/proj" })
      assert_contains(err, "could not start a Codex thread: the Codex server exited (1)")
      server.answers["thread/start"] = { thread = { id = NEW } }
      server.answers["thread/section/move"] = function()
        return "nope (-32600)", nil
      end
      err = threads.create_sync({ cwd = "/proj" })
      assert_contains(err, "could not save the new Codex thread")
    end)

    it("deletes a thread it made that nothing was said in, and keeps any other", function()
      threads.create_sync({ cwd = "/proj" })
      server.answers["thread/read"] = { thread = { id = NEW, preview = "" } }
      threads.closed(NEW)
      expect(requests[#requests].method).to_be("thread/delete")
      requests = {}
      threads.closed(THREAD)
      expect(#requests).to_be(0)
      threads.create_sync({ cwd = "/proj" })
      server.answers["thread/read"] = { thread = { id = NEW, preview = "fix the parser" } }
      requests = {}
      threads.closed(NEW)
      expect(requests[#requests].method).to_be("thread/read")
    end)

    it("forks a thread into a new one", function()
      server.answers["thread/fork"] = { thread = { id = "01a1da5f-3fd4-74b1-b8de-80e3868cf7a3" } }
      local err, id = threads.fork_sync(THREAD)
      expect(err).to_be_nil()
      expect(id).to_be("01a1da5f-3fd4-74b1-b8de-80e3868cf7a3")
      expect(requests[1].params.threadId).to_be(THREAD)
    end)
  end)
end)
