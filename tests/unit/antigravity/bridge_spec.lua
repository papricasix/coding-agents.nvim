-- luacheck: globals expect
require("tests.busted_setup")

-- The bridge against what `agy` 1.5.13 sent in real runs
-- (`tests/fixtures/antigravity/`): title reports, hook payloads and the
-- transcript as far as it was written when each report arrived.
describe("Antigravity live event bridge", function()
  local bridge, antigravity
  local dispatched, plans, interrupts, timers
  local files, clock

  local LAUNCH = "agy_tab_1_1"

  local function fixture(name)
    local file = assert(io.open("tests/fixtures/antigravity/" .. name .. ".json"))
    local data = _G.json_decode(file:read("*a"))
    file:close()
    return data
  end

  local function transcript_file(cid)
    return antigravity.brain_dir(cid) .. "/.system_generated/logs/transcript_full.jsonl"
  end

  ---The transcript of `cid` as far as its first `count` steps.
  local function serve(cid, steps, count)
    local lines = {}
    for index = 1, math.min(count, #steps) do
      lines[#lines + 1] = _G.json_encode(steps[index])
    end
    files[transcript_file(cid)] = #lines > 0 and (table.concat(lines, "\n") .. "\n") or nil
  end

  ---Run the timers due by `now` (all of them without it), oldest first.
  local function run_timers(now)
    while true do
      local due
      for index, timer in ipairs(timers) do
        if (not now or timer.at <= now) and (not due or timer.at < timers[due].at) then
          due = index
        end
      end
      if not due then
        return
      end
      local timer = table.remove(timers, due)
      clock = math.max(clock, timer.at)
      timer.fn()
    end
  end

  ---Feed a recorded run to the bridge at its own pace.
  local function replay(data)
    for _, item in ipairs(data.reports or data.hooks) do
      run_timers(item.at_ms)
      clock = item.at_ms
      if item.kind == "title" then
        local cid = item.payload.conversation_id
        if cid and cid ~= "" and data.transcripts[cid] then
          serve(cid, data.transcripts[cid], item.lines)
        end
        bridge.ingest_title(_G.json_encode(item.payload), 1, "", LAUNCH, item.at_ms * 1000)
      else
        bridge.ingest_hook(_G.json_encode(item.payload), 1, "", LAUNCH, item.emitted)
      end
    end
    run_timers()
  end

  local function events(name)
    local out = {}
    for _, item in ipairs(dispatched) do
      if not name or item.event.hook_event_name == name then
        out[#out + 1] = item.event
      end
    end
    return out
  end

  ---What went out, as `Name(Tool id)` words.
  local function trace()
    local out = {}
    for _, item in ipairs(dispatched) do
      local event = item.event
      local word = event.hook_event_name
      if event.tool_name then
        word = word .. "(" .. event.tool_name .. " " .. tostring(event.tool_use_id) .. ")"
      end
      out[#out + 1] = word
    end
    return out
  end

  local function lines_of(patch, sign)
    local count = 0
    for _, hunk in ipairs(patch or {}) do
      for _, line in ipairs(hunk.lines) do
        if line:sub(1, 1) == sign then
          count = count + 1
        end
      end
    end
    return count
  end

  before_each(function()
    vim.json.encode = _G.json_encode
    vim.json.decode = _G.json_decode
    for _, name in ipairs({
      "coding_agents.antigravity",
      "coding_agents.antigravity.bridge",
      "coding_agents.antigravity.launch",
      "coding_agents.antigravity.tools",
    }) do
      package.loaded[name] = nil
    end
    antigravity = require("coding_agents.antigravity")
    antigravity.setup({})
    files, clock = {}, 0
    antigravity._exists = function(path)
      return files[path] ~= nil
    end
    bridge = require("coding_agents.antigravity.bridge")
    dispatched, plans, interrupts, timers = {}, {}, {}, {}
    bridge._dispatch = function(event, tab, agent_key)
      dispatched[#dispatched + 1] = { event = event, tab = tab, agent_key = agent_key }
    end
    bridge._show_plan = function(md, tab)
      plans[#plans + 1] = { md = md, tab = tab }
    end
    bridge._note_interrupt = function(tab, root)
      interrupts[#interrupts + 1] = { tab = tab, root = root }
      return true
    end
    bridge._defer = function(fn, ms)
      timers[#timers + 1] = { at = clock + ms, fn = fn }
    end
    bridge._io = {
      stat = function(path)
        return files[path] and { size = #files[path] } or nil
      end,
      read = function(path, offset)
        local text = files[path]
        return text and text:sub((offset or 0) + 1) or nil
      end,
    }
    bridge.track(LAUNCH, { tab = 1, cwd = "/work/project", kind = "tab" })
  end)

  describe("from the title reports and the transcript alone", function()
    it("follows a turn, a fork with a prompt of its own, and a new conversation", function()
      local data = fixture("tui-turn")
      replay(data)

      local starts = events("SessionStart")
      expect(#starts).to_be(3)
      expect(starts[1].source).to_be("startup")
      expect(starts[2].source).to_be("clear")
      expect(starts[3].source).to_be("clear")
      local first, fork = starts[1].session_id, starts[2].session_id
      expect(first ~= fork).to_be_true()
      expect(bridge.get(LAUNCH).conversation_id).to_be(starts[3].session_id)

      -- The first conversation's turn: a new file, the same file replaced, a
      -- command; then the fork's turn, which makes no call.
      local words = table.concat(trace(), " ")
      assert_contains(
        words,
        "SessionStart UserPromptSubmit "
          .. "PreToolUse(Write step-2) PostToolUse(Write step-2) "
          .. "PreToolUse(Write step-4) PostToolUse(Write step-4) "
          .. "PreToolUse(Bash step-7) PostToolUse(Bash step-7) "
          .. "Stop SessionStart UserPromptSubmit Stop SessionStart"
      )
      -- The fork's transcript starts at its own prompt: nothing of the first
      -- conversation is reported again.
      expect(#events("PreToolUse")).to_be(3)
      expect(#interrupts).to_be(0)

      local pre, post = events("PreToolUse"), events("PostToolUse")
      expect(pre[1].session_id).to_be(first)
      expect(pre[1].antigravity).to_be_true()
      expect(pre[1].transcript_path).to_be("antigravity://" .. first .. ".jsonl")
      -- A created file is shown against nothing, a replaced one against what
      -- the conversation wrote there before.
      expect(pre[1].write_before).to_be("")
      expect(pre[2].write_before).to_be("local x = 1\nreturn x\n")
      expect(post[1].tool_response.type).to_be("create")
      expect(post[2].tool_response.type).to_be("update")
      expect(lines_of(post[2].tool_response.structuredPatch, "+")).to_be(2)
      expect(lines_of(post[2].tool_response.structuredPatch, "-")).to_be(1)
      assert_contains(post[3].tool_response.stdout, "ok")
    end)

    it("reports a prompt as the call it is about, and its answer", function()
      replay(fixture("tui-prompts"))

      local asked = events("PermissionRequest")
      expect(#asked).to_be(4)
      expect(asked[1].tool_name).to_be("Write")
      expect(asked[1].tool_use_id).to_be("step-2")
      expect(asked[1].tool_input.file_path).to_be("/work/project/hello.lua")
      expect(asked[2].tool_name .. " " .. asked[2].tool_use_id).to_be("Bash step-5")
      expect(asked[3].tool_name .. " " .. asked[3].tool_use_id).to_be("AskUserQuestion step-8")
      expect(asked[4].tool_name .. " " .. asked[4].tool_use_id).to_be("Bash step-10")

      -- "No" at the first prompt: the call fails as refused, and the turn it
      -- ends is the user's doing, as is the last one, cancelled while its
      -- command ran.
      local post = events("PostToolUse")
      expect(post[1].tool_use_id).to_be("step-2")
      expect(post[1].tool_response.success).to_be_false()
      assert_contains(post[1].tool_response.error, "user denied permission")
      expect(#interrupts).to_be(2)
      expect(interrupts[1].tab).to_be(1)
      expect(#events("Stop")).to_be(0)

      -- The last prompt was answered "yes" and its command ran on: working
      -- again, before any result.
      local words = table.concat(trace(), " ")
      assert_contains(words, "PermissionRequest(Bash step-10) UserPromptSubmit")
      expect(bridge.get(LAUNCH).busy).to_be_false()
    end)

    it("takes an artifact that asks for feedback as waiting for the user, after the turn", function()
      replay(fixture("tui-review"))

      local post = events("PostToolUse")
      -- A file that exists is not created over.
      expect(post[1].tool_response.success).to_be_false()
      expect(post[2].tool_response.type).to_be("create")
      local notes = events("Notification")
      expect(#notes).to_be(1)
      assert_contains(notes[1].message, "review")
      expect(#events("PermissionRequest")).to_be(0)
      expect(#plans).to_be(1)
      assert_contains(plans[1].md, "# Plan")
      expect(bridge.get(LAUNCH).busy).to_be_false()
    end)

    it("reads a resumed conversation from its end", function()
      local data = fixture("tui-turn")
      local cid, steps
      for id, list in pairs(data.transcripts) do
        if list[1].step_index == 0 then
          cid, steps = id, list
        end
      end
      bridge._reset()
      serve(cid, steps, #steps)
      bridge.track(LAUNCH, { tab = 1, cwd = "/work/project", kind = "tab", conversation_id = cid })
      bridge.ingest_title(_G.json_encode({ conversation_id = cid, agent_state = "idle" }), 1, "", LAUNCH, 1)
      expect(#dispatched).to_be(0)

      local more = vim.deepcopy(steps)
      more[#more + 1] = { step_index = 9, type = "USER_INPUT", status = "DONE", content = "again" }
      more[#more + 1] = {
        step_index = 10,
        type = "PLANNER_RESPONSE",
        status = "DONE",
        tool_calls = { { name = "read_file", args = { Path = "/work/project/hello.lua" } } },
      }
      serve(cid, more, #more)
      bridge.ingest_title(_G.json_encode({ conversation_id = cid, agent_state = "working" }), 1, "", LAUNCH, 2)
      expect(table.concat(trace(), " ")).to_be("UserPromptSubmit PreToolUse(Read step-11)")
    end)

    it("drops a report sent before the last one it folded", function()
      local cid = "11111111-1111-4111-8111-111111111111"
      bridge.ingest_title(_G.json_encode({ conversation_id = cid, agent_state = "working" }), 1, "", LAUNCH, 100)
      bridge.ingest_title(_G.json_encode({ conversation_id = cid, agent_state = "idle" }), 1, "", LAUNCH, 300)
      run_timers()
      bridge.ingest_title(_G.json_encode({ conversation_id = cid, agent_state = "working" }), 1, "", LAUNCH, 200)
      expect(table.concat(trace(), " ")).to_be("SessionStart UserPromptSubmit Stop")
      expect(bridge.get(LAUNCH).busy).to_be_false()
    end)

    it("drops a report from a launch that is over instead of giving it to the tab's next one", function()
      local cid = "11111111-1111-4111-8111-111111111111"
      -- The tab's terminal was replaced: `agy_tab_1_0` ended, LAUNCH runs there now.
      bridge.ingest_title(_G.json_encode({ conversation_id = cid, agent_state = "working" }), 1, "", "agy_tab_1_0", 1)
      bridge.ingest_hook(_G.json_encode({ conversationId = cid, hookEventName = "SessionStart" }), 1, "", "agy_tab_1_0")
      expect(#dispatched).to_be(0)
      expect(bridge.get(LAUNCH).conversation_id).to_be_nil()
    end)

    it("ends a turn that failed", function()
      local cid = "11111111-1111-4111-8111-111111111111"
      bridge.ingest_title(_G.json_encode({ conversation_id = cid, agent_state = "working" }), 1, "", LAUNCH, 1)
      bridge.ingest_title(_G.json_encode({ conversation_id = cid, agent_state = "error" }), 1, "", LAUNCH, 2)
      expect(table.concat(trace(), " ")).to_be("SessionStart UserPromptSubmit StopFailure")
    end)
  end)

  describe("what the audit runs recorded (tui-audit)", function()
    local function audit(marker)
      local data = fixture("tui-audit")
      for cid, steps in pairs(data.transcripts) do
        if steps[1].content:find(marker, 1, true) then
          return cid, steps
        end
      end
    end

    local function title(cid, state, at)
      bridge.ingest_title(_G.json_encode({ conversation_id = cid, agent_state = state }), 1, "", LAUNCH, at)
    end

    it("reports a command that exited non-zero with its output", function()
      local cid, steps = audit("PARENT_A")
      serve(cid, steps, 10)
      title(cid, "working", 1)
      local post = events("PostToolUse")
      local failed = post[#post]
      expect(failed.tool_use_id).to_be("step-9")
      assert_contains(failed.tool_response.stdout, "out")
    end)

    it("reports a command that went to the background as launched there", function()
      local cid, steps = audit("PARENT_A")
      serve(cid, steps, 13)
      title(cid, "working", 1)
      local post = events("PostToolUse")
      local launched = post[#post]
      expect(launched.tool_use_id).to_be("step-12")
      expect(launched.tool_response.backgroundTaskId).to_be("task-12")
    end)

    it("reports the calls of the turn after a /rewind, against the files as the rewind left them", function()
      local cid, steps = audit("PARENT_R1")
      -- Both turns as they ran (steps 0-10), then the rewind to before the
      -- second: its prompt again at step 4, and this time a call at step 6 —
      -- the number the retracted turn's write to r2.lua had.
      serve(cid, steps, 4)
      title(cid, "working", 1)
      title(cid, "idle", 2)
      run_timers()
      serve(cid, steps, 11)
      title(cid, "working", 3)
      title(cid, "idle", 4)
      run_timers()
      local again = vim.deepcopy(steps)
      again[13] = {
        step_index = 5,
        type = "PLANNER_RESPONSE",
        status = "DONE",
        created_at = "2026-11-21T23:33:40Z",
        tool_calls = {
          { name = "write_file", args = { Path = "/work/project/r1.lua", Content = "uno\n", Overwrite = true } },
        },
      }
      serve(cid, again, 13)
      title(cid, "working", 5)

      local writes = {}
      for _, event in ipairs(events("PreToolUse")) do
        if event.tool_use_id == "step-6" then
          writes[#writes + 1] = event
        end
      end
      expect(#writes).to_be(2)
      -- r1.lua holds what the first turn wrote: the rewind undid the edit to "ONE".
      expect(writes[2].tool_input.file_path).to_be("/work/project/r1.lua")
      expect(writes[2].write_before).to_be("one\n")
    end)

    it("reports a subagent's permission prompt as the subagent's, and its end", function()
      local cid, steps = audit("PARENT_B")
      local child, child_steps = audit("CHILD_B")
      -- What the subagent's own database says each poll: its write waits at
      -- step 2 (status 9), then no longer does.
      local waiting = { 2, nil }
      local polls = 0
      bridge._io.waiting_step = function(id, cb)
        expect(id).to_be(child)
        polls = polls + 1
        cb(waiting[polls])
      end
      files[transcript_file(child)] = _G.json_encode(child_steps[1]) .. "\n" .. _G.json_encode(child_steps[2]) .. "\n"

      -- The parent starts the subagent and ends its turn (steps 0-6).
      serve(cid, steps, 7)
      title(cid, "working", 1)
      title(cid, "idle", 2)
      run_timers(clock + bridge.SETTLE_MS)
      local ended = trace()
      expect(ended[#ended]).to_be("Stop")

      -- First poll: the subagent waits at its write.
      run_timers(clock + bridge.POLL_MS)
      local asked = events("PermissionRequest")
      expect(#asked).to_be(1)
      expect(asked[1].agent_id).to_be(child)
      expect(asked[1].session_id).to_be(cid)
      expect(asked[1].tool_name).to_be("Write")
      expect(asked[1].tool_use_id).to_be(child .. "/step-2")
      expect(asked[1].tool_input.file_path).to_be("/work/project/child.lua")

      -- Second poll: answered (or timed out): the call has moved on.
      run_timers(clock + bridge.POLL_MS)
      local post = events("PostToolUse")
      expect(post[#post].agent_id).to_be(child)
      expect(post[#post].tool_use_id).to_be(child .. "/step-2")

      -- The parent hears the subagent went idle: polling stops, and the work
      -- the subagent did after the turn's end is over.
      serve(cid, steps, 8)
      run_timers(clock + bridge.POLL_MS)
      local before = polls
      run_timers(clock + 10 * bridge.POLL_MS)
      expect(polls).to_be(before)
      local words = trace()
      expect(words[#words]).to_be("Stop")
    end)

    it("shows a plan that asks for feedback when it is written and when it is edited, and nothing else", function()
      local cid = "33333333-3333-4333-8333-333333333333"
      local plan_path = "/home/dev/.gemini/antigravity-cli/brain/" .. cid .. "/implementation_plan.md"
      local feedback = { RequestFeedback = true, UserFacing = true, Summary = "Plan" }
      local steps = {
        { step_index = 0, type = "USER_INPUT", status = "DONE", content = "plan it" },
        {
          step_index = 1,
          type = "PLANNER_RESPONSE",
          status = "DONE",
          tool_calls = {
            {
              name = "write_file",
              args = { Path = plan_path, Content = "# Plan\n\n1. First step\n", ArtifactMetadata = feedback },
            },
          },
        },
        { step_index = 2, type = "GENERIC", status = "DONE", content = "Created file." },
        {
          step_index = 3,
          type = "PLANNER_RESPONSE",
          status = "DONE",
          tool_calls = {
            {
              name = "edit_file",
              args = {
                Path = plan_path,
                Target = "1. First step",
                Replacement = "1. First step, revised",
                ArtifactMetadata = feedback,
              },
            },
          },
        },
        {
          step_index = 4,
          type = "GENERIC",
          status = "DONE",
          content = "Made 1 replacement in " .. plan_path .. " starting at line 3 (+1/-1 lines).",
        },
        {
          step_index = 5,
          type = "PLANNER_RESPONSE",
          status = "DONE",
          tool_calls = {
            {
              name = "write_file",
              args = {
                Path = "/home/dev/.gemini/antigravity-cli/brain/" .. cid .. "/walkthrough.md",
                Content = "# Walkthrough\n",
                ArtifactMetadata = { RequestFeedback = false, UserFacing = true, Summary = "Done" },
              },
            },
          },
        },
        { step_index = 6, type = "GENERIC", status = "DONE", content = "Created file." },
      }
      serve(cid, steps, #steps)
      title(cid, "working", 1)
      expect(#plans).to_be(2)
      assert_contains(plans[1].md, "1. First step\n")
      assert_contains(plans[2].md, "1. First step, revised")
    end)
  end)

  describe("with the bundled plugin's hooks", function()
    it("reports each call once, from the hooks, and still names the prompt's call", function()
      replay(fixture("tui-prompts-hooks"))

      local seen = {}
      for _, event in ipairs(events("PreToolUse")) do
        seen[#seen + 1] = event.tool_use_id
      end
      expect(table.concat(seen, " ")).to_be("step-2 step-5 step-8 step-10")
      local asked = {}
      for _, event in ipairs(events("PermissionRequest")) do
        asked[#asked + 1] = tostring(event.tool_use_id)
      end
      expect(table.concat(asked, " ")).to_be("step-2 step-5 step-8 step-10")
      -- No hook says a refused call or a cancelled turn ended; the title's
      -- `idle` does.
      expect(#interrupts).to_be(2)
      expect(bridge.get(LAUNCH).busy).to_be_false()
      expect(bridge.get(LAUNCH).hooks).to_be_true()
    end)

    it("keeps a launch on its own conversation while a subagent and a nested agy report under it", function()
      local data = fixture("hooks-subagent")
      local parent = data.hooks[1].payload.conversationId
      replay(data)

      expect(bridge.get(LAUNCH).conversation_id).to_be(parent)
      local starts = events("SessionStart")
      expect(#starts).to_be(1)
      expect(starts[1].session_id).to_be(parent)

      local threads = {}
      for _, item in ipairs(dispatched) do
        local event = item.event
        expect(event.session_id).to_be(parent)
        if event.agent_id then
          threads[event.agent_id] = (threads[event.agent_id] or "") .. event.hook_event_name .. " "
          expect(event.agent_id ~= parent).to_be_true()
        end
      end
      -- The subagent read a file; the nested agy made no call. Both ended.
      local child, nested
      for id, words in pairs(threads) do
        if words:find("PreToolUse", 1, true) then
          child = { id = id, words = words }
        else
          nested = { id = id, words = words }
        end
      end
      expect(child.words).to_be("PreToolUse PostToolUse SubagentStop ")
      expect(nested.words).to_be("SubagentStop ")
      -- A thread's calls are named apart from the conversation's own steps.
      for _, event in ipairs(events("PreToolUse")) do
        if event.agent_id then
          expect(event.tool_use_id).to_be(child.id .. "/step-2")
        end
      end

      local own = {}
      for _, item in ipairs(dispatched) do
        if not item.event.agent_id then
          own[#own + 1] = item.event.hook_event_name
        end
      end
      expect(own[#own]).to_be("Stop")
      expect(#interrupts).to_be(0)
    end)

    it("folds reports in the order they were sent, whatever order they arrive in", function()
      local cid = "11111111-1111-4111-8111-111111111111"
      local function hook(name, extra, emitted)
        local payload = { conversationId = cid, hookEventName = name }
        for key, value in pairs(extra or {}) do
          payload[key] = value
        end
        bridge.ingest_hook(_G.json_encode(payload), 1, "", LAUNCH, emitted)
      end
      local call = { id = "x", name = "run_command", args = { CommandLine = "true" } }
      hook("PostToolUse", { stepIdx = 2, toolCall = call, error = "" }, 30)
      hook("PreToolUse", { stepIdx = 2, toolCall = call }, 20)
      hook("PreInvocation", nil, 10)
      expect(#dispatched).to_be(0)
      run_timers()
      expect(table.concat(trace(), " ")).to_be(
        "SessionStart UserPromptSubmit PreToolUse(Bash step-2) PostToolUse(Bash step-2)"
      )
    end)

    it("ends a turn on its Stop, as failed when it says so", function()
      local cid = "11111111-1111-4111-8111-111111111111"
      local function hook(payload)
        payload.conversationId = cid
        bridge.ingest_hook(_G.json_encode(payload), 1, "", LAUNCH)
      end
      hook({ hookEventName = "PreInvocation" })
      hook({ hookEventName = "Stop", terminationReason = "ERROR", error = "boom" })
      hook({ hookEventName = "PreInvocation" })
      hook({ hookEventName = "Stop", terminationReason = "USER_CANCELED", error = "" })
      hook({ hookEventName = "PreInvocation" })
      hook({ hookEventName = "Stop", terminationReason = "NO_TOOL_CALL", error = "" })
      expect(table.concat(trace(), " ")).to_be(
        "SessionStart UserPromptSubmit StopFailure UserPromptSubmit UserPromptSubmit Stop"
      )
      expect(#interrupts).to_be(1)
    end)
  end)

  describe("typing what the CLI takes no flag for", function()
    local typed
    local CID = "11111111-1111-4111-8111-111111111111"
    local FORKED = "22222222-2222-4222-8222-222222222222"
    local function title(launch, cid, state)
      bridge.ingest_title(_G.json_encode({ conversation_id = cid, agent_state = state }), 1, "k1", launch)
    end
    before_each(function()
      typed = {}
      bridge._send_keys = function(entry, text)
        typed[#typed + 1] = { launch = entry.launch_id, text = text, at = clock }
        return true
      end
    end)

    it("names a new agent with /rename once its first turn has made the conversation", function()
      bridge.track("agy_pending_1", { agent_key = "k1", kind = "agent", rename = "plan-ag" })
      title("agy_pending_1", "", "idle")
      expect(#typed).to_be(0)
      title("agy_pending_1", CID, "working")
      expect(#typed).to_be(0)
      title("agy_pending_1", CID, "idle")
      expect(#typed).to_be(1)
      expect(typed[1].text).to_be("/rename plan-ag")
      run_timers()
      expect(typed[2].text).to_be("\r")
      expect(typed[2].at).to_be(bridge.RENAME_ENTER_MS)
      -- Once per launch.
      title("agy_pending_1", CID, "working")
      title("agy_pending_1", CID, "idle")
      run_timers()
      expect(#typed).to_be(2)
    end)

    it("forks a resumed conversation once idle in it, and follows the copy", function()
      bridge.track(CID, { agent_key = "k1", kind = "agent", conversation_id = CID, fork_from = CID })
      title(CID, CID, "idle")
      expect(typed[1].text).to_be("/fork")
      run_timers()
      expect(typed[2].text).to_be("\r")
      expect(typed[2].at).to_be(bridge.FORK_ENTER_MS)
      title(CID, FORKED, "idle")
      expect(bridge.get(CID).conversation_id).to_be(FORKED)
      local starts = events("SessionStart")
      expect(starts[#starts].source).to_be("clear")
      expect(starts[#starts].session_id).to_be(FORKED)
      expect(#typed).to_be(2)
    end)

    it("types nothing for a launch that asked for neither", function()
      bridge.track(CID, { agent_key = "k1", kind = "agent", conversation_id = CID })
      title(CID, CID, "idle")
      run_timers()
      expect(#typed).to_be(0)
    end)

    it("ignores a stale empty-cid idle title after SessionStart hook and renames on reviewing too", function()
      local store = require("coding_agents.agents.antigravity_store")
      local noted, cleared_ids = {}, {}
      local orig_note = store.note_pending_name
      local orig_clear = store.clear_pending_name
      store.note_pending_name = function(id, name)
        noted[id] = name
      end
      store.clear_pending_name = function(id)
        cleared_ids[#cleared_ids + 1] = id
      end
      local ok, err = pcall(function()
        bridge.track("agy_pending_2", { agent_key = "k1", kind = "agent", rename = "Work-2" })
        -- Hook binds the conversation while the first turn starts.
        bridge.ingest_hook(
          _G.json_encode({ hookEventName = "SessionStart", conversationId = CID }),
          1,
          "k1",
          "agy_pending_2"
        )
        expect(noted[CID]).to_be("Work-2")
        -- A late pre-prompt idle report with empty cid must NOT type /rename mid-turn.
        title("agy_pending_2", "", "idle")
        expect(#typed).to_be(0)
        -- A first turn ending in `reviewing` (prompt free) still types /rename.
        title("agy_pending_2", CID, "reviewing")
        expect(#typed).to_be(1)
        expect(typed[1].text).to_be("/rename Work-2")
        run_timers()
        expect(typed[2].text).to_be("\r")
        bridge.untrack("agy_pending_2")
        expect(cleared_ids[1]).to_be(CID)
      end)
      store.note_pending_name = orig_note
      store.clear_pending_name = orig_clear
      assert(ok, err)
    end)
  end)
end)
