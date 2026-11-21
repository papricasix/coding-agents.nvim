require("tests.busted_setup")

describe("Codex live events", function()
  local bridge, events, requests
  local root = "01a1da57-0f6e-75a3-a0af-ac1df41a8799"
  before_each(function()
    package.loaded["claude_agents.codex.bridge"] = nil
    bridge = require("claude_agents.codex.bridge")
    events, requests = {}, {}
    bridge._server = function()
      return {
        listen = function()
          return function() end
        end,
        request = function(method, params)
          requests[#requests + 1] = { method, params }
        end,
      }
    end
    bridge._dispatch = function(event, tab, agent_key)
      event.target_tab, event.target_agent = tab, agent_key
      events[#events + 1] = event
    end
    bridge.track(root, { tab = 3, kind = "tab", cwd = "/proj" })
  end)
  after_each(function()
    bridge._reset()
  end)

  local function replay(name)
    local file = assert(io.open("tests/fixtures/codex/" .. name .. ".json"))
    local data = _G.json_decode(file:read("*a"))
    file:close()
    for _, event in ipairs(data) do
      bridge.handle(event.method, event.params, event.id)
    end
  end

  it("subscribes before reporting a turn and translates captured edits and commands", function()
    assert.equals("thread/resume", requests[1][1])
    assert.equals("SessionStart", events[1].hook_event_name)
    replay("turn-named-edit-command")
    local edit, bash, started, stopped
    for _, event in ipairs(events) do
      if event.hook_event_name == "UserPromptSubmit" then
        started = true
      end
      if event.hook_event_name == "Stop" then
        stopped = true
      end
      if event.hook_event_name == "PostToolUse" and event.tool_name == "Edit" then
        edit = event
      end
      if event.hook_event_name == "PostToolUse" and event.tool_name == "Bash" then
        bash = event
      end
    end
    assert.is_true(started)
    assert.is_true(stopped)
    assert.equals("/proj/a.txt", edit.tool_input.file_path)
    assert.equals("+hello codex", edit.tool_response.structuredPatch[1].lines[2])
    assert.equals("hello codex\n", bash.tool_response.stdout)
    assert.is_true(edit.codex)
  end)

  it("leaves approval requests to the TUI and clears waiting on resolution", function()
    bridge.handle("item/tool/requestUserInput", { threadId = root, itemId = "q", questions = {} })
    assert.equals("PermissionRequest", events[#events].hook_event_name)
    assert.equals("AskUserQuestion", events[#events].tool_name)
    bridge.handle("serverRequest/resolved", { threadId = root })
    assert.equals("PreToolUse", events[#events].hook_event_name)
    assert.equals(1, #requests)
  end)

  it("names the call a prompt is about, so its result ends the prompt however fast it was answered", function()
    local thread = "01a1da54-0016-7401-ac61-b9492b21029c"
    bridge.track(thread, { tab = 5, kind = "tab", cwd = "/proj" })
    package.loaded["claude_agents.status"] = nil
    local status = require("claude_agents.status")
    local record, now = nil, 0
    bridge._dispatch = function(event)
      events[#events + 1] = event
      status.identify(event)
      local state, info = status.advance(record, event, { now = now })
      if state then
        record = { state = state, questions = info.questions, tool = info.tool }
      end
    end
    events = {}
    replay("turn-approval-requested")
    assert.equals("waiting", record.state)
    local asked = {}
    for _, event in ipairs(events) do
      if event.hook_event_name == "PermissionRequest" then
        asked[#asked + 1] = event
      end
    end
    assert.equals(2, #asked)
    assert.equals("call_patch_1:1", asked[2].tool_use_id)
    assert.equals("Edit", asked[2].tool_name)
    assert.equals("/proj/a.txt", asked[2].tool_input.file_path)
    -- Answered at once: well inside the window where an unnamed call counts as
    -- one that started with the prompt.
    now = 100
    bridge.handle("serverRequest/resolved", { threadId = thread, requestId = 0 })
    bridge.handle("item/completed", {
      threadId = thread,
      item = {
        type = "fileChange",
        id = "call_patch_1",
        status = "completed",
        changes = { { path = "/proj/a.txt", kind = { type = "update" }, diff = "@@ -1 +1 @@\n-hello\n+hello codex\n" } },
      },
    })
    assert.equals("busy", record.state)
    package.loaded["claude_agents.status"] = nil
  end)

  it("shows a plan-mode plan, never the task checklist", function()
    local shown = {}
    package.loaded["claude_agents.plan_view"] = {
      show = function(markdown)
        shown[#shown + 1] = markdown
      end,
    }
    bridge.handle("turn/plan/updated", { threadId = root, plan = { { step = "edit", status = "pending" } } })
    assert.equals(0, #shown)
    bridge.handle("item/completed", { threadId = root, item = { type = "plan", id = "p", text = "# The plan" } })
    assert.same({ "# The plan" }, shown)
    package.loaded["claude_agents.plan_view"] = nil
  end)

  it("follows children under the root and forgets them with their launch", function()
    local parent = "01a1da5c-3ebc-7ef2-9f22-1e2324c66701"
    local kid = "01a1da5c-5d0e-7640-a744-bdbedb08fb3f"
    bridge.track(parent, { kind = "agent", agent_key = "key", cwd = "/proj" })
    replay("subagent")
    assert.equals(parent, bridge.get(kid).root)
    bridge.handle("item/started", { threadId = kid, item = { type = "commandExecution", id = "c", command = "pwd" } })
    assert.equals(kid, events[#events].agent_id)
    assert.equals(parent, events[#events].session_id)
    bridge.untrack(parent)
    assert.is_nil(bridge.get(kid))
  end)

  it("resubscribes after a server restart and ignores unrelated threads", function()
    bridge.handle("claude_agents/connected", {})
    assert.equals(2, #requests)
    bridge.handle("turn/started", { threadId = "unrelated" })
    assert.equals(1, #events)
    bridge.handle("claude_agents/closed", {})
    assert.equals("StopFailure", events[#events].hook_event_name)
  end)

  it("keeps both attachments and existing children when either terminal closes", function()
    local kid = "child"
    bridge.handle("item/started", {
      threadId = root,
      item = { type = "subAgentActivity", kind = "started", agentThreadId = kid },
    })
    bridge.track(root, { tab = 3, kind = "agent", agent_key = "second", cwd = "/proj" })
    events = {}
    bridge.handle("turn/started", { threadId = root })
    assert.equals(2, #events)
    bridge.handle("item/completed", {
      threadId = kid,
      item = { type = "commandExecution", id = "cmd", command = "pwd" },
    })
    assert.equals(4, #events)
    assert.equals("second", bridge.get(root).agent_key)
    bridge.untrack(root, { agent_key = "second" })
    assert.equals(3, bridge.get(root).tab)
    assert.equals(3, bridge.get(kid).tab)
    events = {}
    bridge.handle("turn/completed", { threadId = root, turn = { status = "completed" } })
    assert.equals(1, #events)
    assert.equals(3, events[1].target_tab)
    assert.equals("Stop", events[1].hook_event_name)
    bridge.track(root, { tab = 4, kind = "tab", cwd = "/proj" })
    bridge.untrack(root, { tab = 3 })
    assert.equals(4, bridge.get(root).tab)
    assert.equals(4, bridge.get(kid).tab)
    bridge.untrack(root, { tab = 4 })
    assert.is_nil(bridge.get(root))
    assert.is_nil(bridge.get(kid))
  end)

  it("retains a child's independent attachment after its parent closes", function()
    bridge.handle("item/started", {
      threadId = root,
      item = { type = "collabAgentToolCall", receiverThreadIds = { "child" } },
    })
    bridge.track("child", { tab = 4, kind = "tab", cwd = "/proj" })
    bridge.untrack(root, { tab = 3 })
    assert.equals("child", bridge.get("child").root)
    events = {}
    bridge.handle("turn/completed", { threadId = "child", turn = { status = "completed" } })
    assert.equals(1, #events)
    assert.equals("Stop", events[1].hook_event_name)
    assert.is_nil(events[1].agent_id)
  end)

  it("does not treat a message back to the parent as a new child relationship", function()
    bridge.handle("item/started", {
      threadId = root,
      item = { type = "collabAgentToolCall", receiverThreadIds = { "child" } },
    })
    bridge.track("child", { tab = 4, kind = "tab", cwd = "/proj" })
    bridge.handle("item/started", {
      threadId = "child",
      item = { type = "collabAgentToolCall", receiverThreadIds = { root } },
    })
    assert.equals(root, bridge.get(root).root)
    assert.equals(3, bridge.get(root).tab)
  end)
end)
