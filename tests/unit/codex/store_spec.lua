require("tests.busted_setup")

describe("Codex rollout store", function()
  local store, transcript, decode, files, now
  local root = "01a1da57-0f6e-75a3-a0af-ac1df41a8799"
  local parent = "01a1da5c-3ebc-7ef2-9f22-1e2324c66701"
  local kid = "01a1da5c-5d0e-7640-a744-bdbedb08fb3f"
  local function fixture(name)
    local file = assert(io.open("tests/fixtures/codex/" .. name .. ".json"))
    local data = _G.json_decode(file:read("*a"))
    file:close()
    local lines = {}
    for _, row in ipairs(data) do
      lines[#lines + 1] = vim.json.encode(row)
    end
    return table.concat(lines, "\n") .. "\n"
  end
  local function summary(id)
    local result
    transcript.summary(store.path(id), function(value)
      result = value
    end)
    return result
  end
  before_each(function()
    decode = vim.json.decode
    vim.json.decode = _G.json_decode
    package.loaded["claude_agents.agents.codex_store"] = nil
    package.loaded["claude_agents.agents.transcript"] = nil
    store = require("claude_agents.agents.codex_store")
    transcript = require("claude_agents.agents.transcript")
    files, now = {}, 100
    for _, name in ipairs({
      "rollout-2026-11-14T14-55-01-" .. root,
      "rollout-2026-11-14T15-00-40-" .. parent,
      "rollout-2026-11-14T15-00-48-" .. kid,
    }) do
      files[name .. ".jsonl"] = fixture(name)
    end
    store._io = {
      files = function()
        local out = {}
        for path in pairs(files) do
          out[#out + 1] = path
        end
        return out
      end,
      stat = function(path)
        return files[path] and { size = #files[path], mtime = 100, ino = 1 }
      end,
      read = function(path, offset)
        return files[path] and files[path]:sub((offset or 0) + 1)
      end,
      head = function(path)
        return files[path] and files[path]:match("^[^\n]+")
      end,
      now = function()
        return now
      end,
    }
  end)
  after_each(function()
    vim.json.decode = decode
    package.loaded["claude_agents.agents.codex_store"] = nil
    package.loaded["claude_agents.agents.transcript"] = nil
  end)
  it("lists roots and folds actual rollout edits through the shared parser", function()
    assert.equals(2, #store.list("/proj"))
    local sum = summary(root)
    assert.equals(1, sum.added)
    assert.equals(1, sum.removed)
    assert_contains(store.content(store.path(root)), "Done with probe one.")
    assert.equals("/proj", store.cwd_of(store.path(root)))
  end)
  it("folds a compressed rollout (.jsonl.zst) read through zstd", function()
    local status = os.execute("command -v zstd >/dev/null 2>&1")
    if not (status == 0 or status == true) then
      pending("zstd is not installed")
      return
    end
    local rollouts = require("claude_agents.codex.rollouts")
    rollouts._reset()
    local dir = os.tmpname()
    os.remove(dir)
    assert(os.execute("mkdir -p '" .. dir .. "'"))
    local plain = dir .. "/rollout-2026-11-14T14-55-01-" .. root .. ".jsonl"
    local file = assert(io.open(plain, "wb"))
    file:write(fixture("rollout-2026-11-14T14-55-01-" .. root))
    file:close()
    os.execute("zstd -q --rm -f '" .. plain .. "' -o '" .. plain .. ".zst'")
    local zst = plain .. ".zst"
    local function exists(path)
      local f = io.open(path, "rb")
      if f then
        f:close()
      end
      return f ~= nil
    end
    store._io.files = function()
      return { zst }
    end
    store._io.stat = function(path)
      local f = io.open(path, "rb")
      if not f then
        return nil
      end
      local size = f:seek("end")
      f:close()
      return { size = size, mtime = 100, ino = 1 }
    end
    local saved_stamp, saved_has = rollouts._io.stamp, rollouts._io.has_zstd
    rollouts._io.stamp = function(path)
      return exists(path) and "1" or nil
    end
    rollouts._io.has_zstd = function()
      return true
    end
    local listed = store.list("/proj")
    local sum = summary(root)
    rollouts._io.stamp, rollouts._io.has_zstd = saved_stamp, saved_has
    rollouts._reset()
    os.remove(zst)
    os.remove(dir)
    assert.equals(1, #listed)
    assert.equals(1, sum.added)
    assert.equals(1, sum.removed)
  end)
  it("leaves compressed rollouts out without zstd", function()
    local rollouts = require("claude_agents.codex.rollouts")
    local saved = rollouts._io.has_zstd
    rollouts._io.has_zstd = function()
      return false
    end
    store._io.files = function()
      return { "/nowhere/rollout-2026-11-14T14-55-01-" .. root .. ".jsonl.zst" }
    end
    local listed = store.list("/proj")
    rollouts._io.has_zstd = saved
    assert.equals(0, #listed)
  end)
  it("records the user's prompts as theirs, so a flag waiting for a reply settles", function()
    assert_contains(store.content(store.path(root)), '"origin":{"kind":"human"}')
    assert.is_true(summary(root).last_reply_ts > 0)
  end)
  it("keeps a failed command's output and records a declined call as refused", function()
    local path = "rollout-2026-11-14T14-55-01-" .. root .. ".jsonl"
    local function record(item)
      return vim.json.encode({
        type = "event_msg",
        timestamp = "2026-11-14T14:59:00Z",
        payload = { type = "item_completed", turn_id = "late", item = item },
      }) .. "\n"
    end
    files[path] = files[path]
      .. record({
        type = "CommandExecution",
        id = "cmd_fail",
        status = "failed",
        command = { "/bin/zsh", "-lc", "false" },
        aggregated_output = "boom\n",
        exit_code = 1,
      })
      .. record({
        type = "CommandExecution",
        id = "cmd_no",
        status = "declined",
        command = { "/bin/zsh", "-lc", "rm x" },
      })
    local content = store.content(store.path(root))
    assert_contains(content, "boom")
    assert_contains(content, '"toolDenialKind":"user-rejected"')
    local status = {}
    for _, event in ipairs(summary(root).events) do
      if event.tool_id then
        status[event.tool_id] = event.status
      end
    end
    assert.equals("error", status["late:cmd_fail"])
    assert.equals("rejected", status["late:cmd_no"])
  end)
  it("names a live call as its rollout record does, so an edit reported live is counted once", function()
    package.loaded["claude_agents.codex.bridge"] = nil
    local bridge = require("claude_agents.codex.bridge")
    local edit
    bridge._server = function()
      return {
        listen = function()
          return function() end
        end,
        request = function() end,
      }
    end
    bridge._dispatch = function(event)
      if event.hook_event_name == "PostToolUse" and event.tool_name == "Edit" then
        edit = event
      end
    end
    bridge.track(root, { tab = 3, kind = "tab", cwd = "/proj" })
    local file = assert(io.open("tests/fixtures/codex/turn-named-edit-command.json"))
    for _, event in ipairs(_G.json_decode(file:read("*a"))) do
      bridge.handle(event.method, event.params)
    end
    file:close()
    bridge._reset()
    package.loaded["claude_agents.codex.bridge"] = nil
    local path = store.path(root)
    -- Reported live before the rollout was read: held until the rollout has it.
    assert.is_true(transcript.provisional(path, edit))
    local sum = summary(root)
    assert.is_false(transcript.has_provisional(path))
    assert.equals(1, sum.added)
  end)
  it("shows a call the live bridge heard start as running until its rollout record lands", function()
    local path = store.path(root)
    summary(root)
    store.note_started(root, { id = "t9:cmd_run", name = "Bash", input = { command = "sleep 5" } }, 1794664900000)
    assert.is_true(transcript.stale(path))
    local function calls(sum)
      local found = {}
      for _, event in ipairs(sum.events) do
        if event.tool_id == "t9:cmd_run" then
          found[#found + 1] = event
        end
      end
      return found
    end
    local running = calls(summary(root))
    assert.equals(1, #running)
    assert.equals("running", running[1].status)
    assert.is_false(transcript.stale(path))
    local rollout = "rollout-2026-11-14T14-55-01-" .. root .. ".jsonl"
    files[rollout] = files[rollout]
      .. vim.json.encode({
        type = "event_msg",
        timestamp = "2026-11-14T15:01:45Z",
        payload = {
          type = "item_completed",
          turn_id = "t9",
          item = {
            type = "CommandExecution",
            id = "cmd_run",
            status = "completed",
            command = { "/bin/zsh", "-lc", "sleep 5" },
            aggregated_output = "slept\n",
            exit_code = 0,
          },
        },
      })
      .. "\n"
    local done = calls(summary(root))
    assert.equals(1, #done)
    assert.equals("done", done[1].status)
    local _, uses = store.content(path):gsub('"id":%s*"t9:cmd_run"', "")
    assert.equals(1, uses)
  end)
  it("drops a running call whose turn ended before it was written", function()
    local path = store.path(root)
    summary(root)
    store.note_started(root, { id = "t9:cmd_gone", name = "Bash", input = { command = "x" } }, 1794664900000)
    store.note_turn_ended(root)
    assert.is_false(transcript.stale(path))
    assert.is_nil(store.content(path):find("t9:cmd_gone", 1, true))
  end)
  describe("delete", function()
    local requests, followed, saved
    local stubbed = { "claude_agents.codex.server", "claude_agents.codex.bridge", "claude_agents.agents.registry" }
    before_each(function()
      requests, followed, saved = {}, {}, {}
      for _, name in ipairs(stubbed) do
        saved[name] = package.loaded[name]
      end
      package.loaded["claude_agents.codex.server"] = {
        pid = function()
          return 999
        end,
        request_sync = function(method, params)
          requests[#requests + 1] = { method, params }
        end,
      }
      package.loaded["claude_agents.codex.bridge"] = {
        get = function(id)
          return followed[id]
        end,
      }
      package.loaded["claude_agents.agents.registry"] = {
        is_live = function()
          return false
        end,
      }
      store._io.parent = function(pid)
        return ({ [5001] = 999, [999] = 1, [4242] = 1 })[pid]
      end
    end)
    after_each(function()
      for _, name in ipairs(stubbed) do
        package.loaded[name] = saved[name]
      end
    end)

    it("refuses a thread followed in this Neovim", function()
      followed[root] = { root = root }
      local ok, err = store.delete(store.path(root))
      assert.is_false(ok)
      assert_contains(err, "active Codex thread")
      assert.equals(0, #requests)
    end)

    it("refuses a thread whose rollout a Codex outside this Neovim holds open", function()
      store._io.holders = function()
        return { 4242 }
      end
      local ok, err = store.delete(store.path(root))
      assert.is_false(ok)
      assert_contains(err, "open in a running Codex")
      assert.equals(0, #requests)
    end)

    it("deletes a thread only this Neovim's Codex server (or a process under it) holds", function()
      store._io.holders = function()
        return { 999, 5001 }
      end
      assert.is_true(store.delete(store.path(root)))
      assert.equals("thread/delete", requests[1][1])
      assert.equals(root, requests[1][2].threadId)
    end)
  end)
  it("shows persisted Codex names instead of the first prompt", function()
    local index = require("claude_agents.codex").home() .. "/session_index.jsonl"
    files[index] = vim.json.encode({ id = root, thread_name = "Renamed conversation" }) .. "\n"
    assert.equals("Renamed conversation", summary(root).title)
  end)
  it("refreshes a rename without another conversation turn", function()
    local path = store.path(root)
    local before = summary(root)
    local added, removed = before.added, before.removed
    local index = require("claude_agents.codex").home() .. "/session_index.jsonl"
    files[index] = vim.json.encode({ id = root, thread_name = "First name" }) .. "\n"
    now = now + 3
    assert.is_true(transcript.stale(path))
    assert.equals("First name", summary(root).title)
    files[index] = files[index] .. vim.json.encode({ id = root, thread_name = "Next name" }) .. "\n"
    now = now + 3
    assert.is_true(transcript.stale(path))
    local renamed = summary(root)
    assert.equals("Next name", renamed.title)
    assert.equals(added, renamed.added)
    assert.equals(removed, renamed.removed)
    assert.is_false(transcript.stale(path))
  end)
  it("exposes child transcripts and descriptors for Tasks", function()
    summary(parent)
    local names = store.scandir("codex://" .. parent .. "/subagents")
    assert.equals(2, #names)
    local meta =
      vim.json.decode(store.read_sync("codex://" .. parent .. "/subagents/agent-" .. kid .. ".meta.json", 10000))
    assert.equals("Codex", meta.agentType)
    assert.equals("background", meta.requestShape)
    local sum = summary(parent)
    assert.equals("completed", sum.task_notes[kid].status)
    assert_contains(store.content(store.child_path(parent, kid)), "ok")
  end)
  it("consumes complete lines once and resets on truncation", function()
    local path = "rollout-2026-11-14T14-55-01-" .. root .. ".jsonl"
    summary(root)
    local before = store.content(store.path(root))
    local line = vim.json.encode({
      type = "event_msg",
      timestamp = "2026-11-14T14:00:00Z",
      payload = {
        type = "item_completed",
        item = { type = "AgentMessage", id = "later", content = { { type = "Text", text = "later text" } } },
      },
    })
    files[path] = files[path] .. line
    assert.equals(before, store.content(store.path(root)))
    files[path] = files[path] .. "\n"
    local after = store.content(store.path(root))
    assert_contains(after, "later text")
    assert.equals(after, store.content(store.path(root)))
    files[path] = files[path]:match("^[^\n]+") .. "\n"
    assert.equals("", store.content(store.path(root)))
  end)

  describe("Tasks", function()
    local tasks
    local start = 1794664848
    local function iso(epoch)
      return os.date("!%Y-%m-%dT%H:%M:%S", math.floor(epoch))
        .. string.format(".%03dZ", math.floor((epoch % 1) * 1000 + 0.5))
    end
    local function append(id, payload, at)
      local path = "rollout-" .. id .. ".jsonl"
      files[path] = files[path]
        .. vim.json.encode({ type = "event_msg", timestamp = iso(at), payload = payload })
        .. "\n"
    end
    local function rollout(id, meta)
      meta.id, meta.cwd = id, "/proj"
      files["rollout-" .. id .. ".jsonl"] = vim.json.encode({
        type = "session_meta",
        timestamp = meta.timestamp,
        payload = meta,
      }) .. "\n"
    end
    local function child()
      rollout(kid, {
        parent_thread_id = root,
        thread_source = "subagent",
        history_mode = "paginated",
        timestamp = iso(start),
        source = {
          subagent = {
            thread_spawn = {
              parent_thread_id = root,
              agent_path = "/root/reviewer",
              agent_nickname = "Maxwell",
            },
          },
        },
      })
    end
    local function rows(at)
      tasks.refresh(store.path(root))
      return tasks.rows(store.path(root), { live = true, now = at })
    end
    before_each(function()
      files = {}
      package.loaded["claude_agents.agents.subagents"] = nil
      tasks = require("claude_agents.agents.subagents")
      rollout(root, { timestamp = iso(start), history_mode = "paginated", thread_source = "user" })
    end)
    after_each(function()
      package.loaded["claude_agents.agents.subagents"] = nil
    end)

    it("excludes internal approval reviews from Tasks and Sessions", function()
      rollout(kid, {
        parent_thread_id = root,
        thread_source = "guardian_review",
        timestamp = iso(start),
        source = { subagent = { other = "guardian" } },
      })
      rollout(parent, { thread_source = "guardian_review", timestamp = iso(start) })
      assert.equals(1, #store.list("/proj"))
      assert.same({}, rows(start + 90000))
    end)

    it("counts a running child's tokens from its newest request", function()
      child()
      append(kid, { type = "task_started", turn_id = "first", started_at = start }, start)
      local function usage(input, cached, output)
        return {
          type = "token_count",
          info = {
            last_token_usage = {
              input_tokens = input,
              cached_input_tokens = cached,
              cache_write_input_tokens = 0,
              output_tokens = output,
              reasoning_output_tokens = 2,
              total_tokens = input + output,
            },
          },
        }
      end
      append(kid, usage(100, 40, 7), start + 1)
      assert.equals(107, rows(start + 2)[1].tokens)
      append(kid, usage(900, 600, 30), start + 3)
      assert.equals(930, rows(start + 4)[1].tokens)
    end)

    it("uses the task name and creation time before the child writes any messages", function()
      child()
      local row = rows(start + 5)[1]
      assert.equals("/root/reviewer", row.description)
      assert.equals(5, row.runtime_s)
      assert.equals("running", row.state)
    end)

    it("reads the child's own end and times a resumed turn from its new start", function()
      child()
      append(kid, { type = "task_started", turn_id = "first", started_at = start }, start)
      append(kid, { type = "task_complete", turn_id = "first", duration_ms = 2345 }, start + 3)
      append(root, {
        type = "item_completed",
        item = {
          type = "SubAgentActivity",
          kind = "completed",
          id = "forwarded-end",
          agent_thread_id = kid,
        },
      }, start + 4)
      local row = rows(start + 100)[1]
      assert.equals("done", row.state)
      assert.equals(2.345, row.runtime_s)
      assert.equals(2.345, rows(start + 10000)[1].runtime_s)
      append(kid, { type = "task_started", turn_id = "second", started_at = start + 3600 }, start + 3600)
      row = rows(start + 3603)[1]
      assert.equals("running", row.state)
      assert.equals(3, row.runtime_s)
      append(kid, { type = "task_complete", turn_id = "second", duration_ms = 4200 }, start + 3605)
      row = rows(start + 7200)[1]
      assert.equals("done", row.state)
      assert.equals(4.2, row.runtime_s)
    end)

    it("stops an interrupted child's timer even while its parent is live", function()
      child()
      append(kid, { type = "task_started", turn_id = "first", started_at = start }, start)
      append(kid, { type = "turn_aborted", turn_id = "first" }, start + 7)
      local row = rows(start + 100)[1]
      assert.equals("stopped", row.state)
      assert.equals(7, row.runtime_s)
    end)

    it("leaves the runtime unknown when the child has no timestamps", function()
      rollout(kid, { parent_thread_id = root, thread_source = "subagent", history_mode = "paginated" })
      local row = rows(start + 100)[1]
      assert.is_nil(row.runtime_s)
      assert.equals("·", tasks.format_runtime(row.runtime_s))
    end)

    it("recognizes a resumed turn within the same second as the previous completion", function()
      child()
      append(kid, { type = "task_started", turn_id = "first" }, start)
      append(kid, { type = "task_complete", turn_id = "first", duration_ms = 100 }, start + 0.1)
      assert.equals("done", rows(start + 0.2)[1].state)
      append(kid, { type = "task_started", turn_id = "second" }, start + 0.3)
      local row = rows(start + 3.3)[1]
      assert.equals("running", row.state)
      assert.near(3, row.runtime_s, 0.001)
      append(kid, { type = "task_complete", turn_id = "second", duration_ms = 4000 }, start + 4.3)
      assert.equals("done", rows(start + 30)[1].state)
      assert.equals(4, rows(start + 30)[1].runtime_s)
    end)
  end)

  describe("legacy history", function()
    local path
    local function append(kind, payload)
      files[path] = files[path]
        .. vim.json.encode({ type = kind, payload = payload, timestamp = "2026-11-14T14:00:00Z" })
        .. "\n"
    end
    local function messages(role)
      local rows = {}
      for line in store.content(store.path(root)):gmatch("([^\n]+)\n") do
        local record = vim.json.decode(line)
        if record.type == role and record.message.content[1].type == "text" then
          rows[#rows + 1] = record.message.content[1].text
        end
      end
      return rows
    end
    before_each(function()
      files = {}
      path = "rollout-2026-11-14T14-00-00-" .. root .. ".jsonl"
      files[path] = ""
      append("session_meta", { id = root, cwd = "/proj", history_mode = "legacy" })
      append("event_msg", { type = "task_started", turn_id = "one" })
    end)

    it("shows paired messages once, including across tail reads and repeated turns", function()
      append("event_msg", { type = "user_message", message = "find the legacy needle" })
      assert.same({ "find the legacy needle" }, messages("user"))
      append("response_item", {
        type = "message",
        role = "user",
        content = { { type = "input_text", text = "find the legacy needle" } },
      })
      append("response_item", {
        type = "message",
        role = "assistant",
        content = { { type = "output_text", text = "found it" } },
      })
      assert.same({ "found it" }, messages("assistant"))
      append("event_msg", { type = "agent_message", message = "found it" })
      assert.same({ "found it" }, messages("assistant"))
      assert.same({ "find the legacy needle" }, messages("user"))
      assert.equals("find the legacy needle", summary(root).first_prompt)
      local hits
      transcript.search(store.path(root), transcript.compile_query("legacy needle"), {}, function(matches)
        hits = matches
      end)
      assert.equals(1, #hits)
      append("event_msg", { type = "task_started", turn_id = "two" })
      append("event_msg", { type = "user_message", message = "find the legacy needle" })
      assert.same({ "find the legacy needle", "find the legacy needle" }, messages("user"))
    end)

    it("recovers legacy patches, commands and MCP results for the shared parser", function()
      append("event_msg", { type = "user_message", message = "rename the file" })
      append("response_item", {
        type = "function_call",
        name = "exec_command",
        call_id = "cmd",
        arguments = '{"cmd":"cat new.txt"}',
      })
      store.content(store.path(root)) -- retain the pending call across tail reads
      append("response_item", { type = "function_call_output", call_id = "cmd", output = "legacy command output" })
      append("event_msg", {
        type = "patch_apply_end",
        call_id = "patch",
        success = true,
        changes = {
          ["old.txt"] = {
            type = "update",
            move_path = "new.txt",
            unified_diff = "@@ -1 +1 @@\n-old\n+new\n",
          },
        },
      })
      append("event_msg", {
        type = "patch_apply_end",
        call_id = "failed",
        success = false,
        changes = { ["bad.txt"] = { type = "add", content = "not written\n" } },
      })
      append("event_msg", {
        type = "mcp_tool_call_end",
        call_id = "mcp",
        invocation = { server = "editor", tool = "open_files", arguments = { path = "new.txt" } },
        result = { Ok = { content = { { type = "text", text = "opened" } } } },
      })
      local sum = summary(root)
      assert.equals(1, sum.added)
      assert.equals(1, sum.removed)
      local content = store.content(store.path(root))
      assert_contains(content, "/proj/new.txt")
      assert_contains(content, "legacy command output")
      assert_contains(content, "mcp__editor__open_files")
      assert_contains(content, "opened")
    end)

    it("reads response-item-only histories and ignores paginated response duplicates", function()
      append("response_item", {
        type = "message",
        role = "user",
        content = { { type = "input_text", text = "older prompt" } },
      })
      append("response_item", {
        type = "message",
        role = "assistant",
        content = { { type = "output_text", text = "older answer" } },
      })
      assert.same({ "older prompt" }, messages("user"))
      assert.same({ "older answer" }, messages("assistant"))
      files[path] = files[path]:gsub('"legacy"', '"paginated"')
      store._reset()
      append("event_msg", {
        type = "item_completed",
        item = {
          type = "UserMessage",
          id = "u",
          content = { { type = "text", text = "older prompt" } },
        },
      })
      append("event_msg", {
        type = "item_completed",
        item = {
          type = "AgentMessage",
          id = "a",
          text = "older answer",
        },
      })
      assert.same({ "older prompt" }, messages("user"))
      assert.same({ "older answer" }, messages("assistant"))
    end)

    it("supports older metadata without history_mode and paired web-search records", function()
      files[path] = ""
      append("session_meta", { id = root, cwd = "/proj" })
      append("event_msg", { type = "user_message", message = "old format prompt" })
      append("response_item", {
        type = "web_search_call",
        id = "web",
        action = { type = "search", query = "old format query" },
      })
      append("event_msg", {
        type = "web_search_end",
        call_id = "web",
        query = "old format query",
        action = { type = "search", query = "old format query" },
      })
      assert.equals("old format prompt", summary(root).first_prompt)
      local _, uses = store.content(store.path(root)):gsub('"type":"tool_use"', "")
      assert.equals(1, uses)
      assert_contains(store.content(store.path(root)), "WebSearch")
    end)
  end)
end)
