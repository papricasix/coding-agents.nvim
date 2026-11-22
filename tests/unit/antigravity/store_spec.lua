-- luacheck: globals expect
require("tests.busted_setup")

describe("Antigravity virtual transcript store", function()
  local store, transcript, antigravity
  local summaries, files, removed, deleted_rows, held

  local ROOT = "11111111-1111-4111-8111-111111111111"
  local CHILD = "d23a284d-0947-4432-9bc9-21ce9ffce383"
  local OTHER = "15ad2f12-e511-4d3d-a505-5e40ff55f7dd"

  before_each(function()
    vim.json.encode = _G.json_encode
    vim.json.decode = _G.json_decode
    for _, name in ipairs({
      "coding_agents.antigravity",
      "coding_agents.antigravity.bridge",
      "coding_agents.antigravity.tools",
      "coding_agents.agents.antigravity_store",
      "coding_agents.agents.subagents",
      "coding_agents.agents.transcript",
      "coding_agents.agents.registry",
    }) do
      package.loaded[name] = nil
    end
    antigravity = require("coding_agents.antigravity")
    antigravity.setup({})
    summaries, files, removed, deleted_rows, held = {}, {}, {}, {}, {}
    antigravity._exists = function(p)
      return files[p] ~= nil
    end
    store = require("coding_agents.agents.antigravity_store")
    store._io = {
      query_summaries = function()
        return summaries
      end,
      delete_db_rows = function(_, id)
        deleted_rows[#deleted_rows + 1] = id
        return true, nil
      end,
      stat = function(path)
        return files[path] and { size = #files[path], mtime = 1763681400, nsec = 0, ino = 1 } or nil
      end,
      read = function(path, offset)
        local text = files[path]
        return text and text:sub((offset or 0) + 1) or nil
      end,
      remove = function(path)
        removed[#removed + 1] = path
        files[path] = nil
        return true
      end,
      held_open = function(path)
        return held[path] == true
      end,
      now = function()
        return 1763681500
      end,
    }
    transcript = require("coding_agents.agents.transcript")
  end)

  it(
    "lists workspace-scoped root conversations, filters subagents and empty shells, and folds edits/commands/titles",
    function()
      local root_tf = antigravity.brain_dir(ROOT) .. "/.system_generated/logs/transcript_full.jsonl"
      files[root_tf] = table.concat({
        vim.json.encode({
          step_index = 0,
          type = "USER_INPUT",
          status = "DONE",
          created_at = "2026-11-20T23:51:22Z",
          content = "<USER_REQUEST>\nedit hello\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nnow\n</ADDITIONAL_METADATA>",
        }),
        vim.json.encode({
          step_index = 1,
          type = "PLANNER_RESPONSE",
          status = "DONE",
          created_at = "2026-11-20T23:51:22Z",
          model = "gemini-4-neon-high",
          input_tokens = 100,
          output_tokens = 25,
          tool_calls = {
            { name = "write_file", args = { Path = "/proj/hello.txt", Content = "alpha\nbeta\n" } },
          },
        }),
        vim.json.encode({
          step_index = 2,
          type = "GENERIC",
          status = "DONE",
          created_at = "2026-11-20T23:51:22Z",
          content = "Created At: 2026-11-21T00:51:22+01:00\nCompleted At: 2026-11-21T00:51:22+01:00\nCreated file.",
        }),
        vim.json.encode({
          step_index = 3,
          type = "PLANNER_RESPONSE",
          status = "DONE",
          created_at = "2026-11-20T23:51:23Z",
          tool_calls = {
            { name = "edit_file", args = { Path = "/proj/hello.txt", Target = "beta", Replacement = "gamma\ndelta" } },
            {
              name = "run_command",
              args = { CommandLine = "echo hi-from-cmd", toolSummary = "Echo greeting" },
            },
          },
        }),
        vim.json.encode({
          step_index = 4,
          type = "GENERIC",
          status = "DONE",
          created_at = "2026-11-20T23:51:23Z",
          content = "Made 1 replacement in /proj/hello.txt starting at line 2 (+2/-1 lines).",
        }),
        vim.json.encode({
          step_index = 5,
          type = "GENERIC",
          status = "DONE",
          created_at = "2026-11-20T23:51:23Z",
          content = "Command exited with code 0.\n\nCommand output:\nhi-from-cmd\n",
        }),
        vim.json.encode({
          step_index = 6,
          type = "PLANNER_RESPONSE",
          status = "DONE",
          created_at = "2026-11-20T23:51:24Z",
          content = "Done!",
        }),
        "",
      }, "\n")

      summaries = {
        {
          conversation_id = ROOT,
          title = "Hello Edit Session",
          step_count = 7,
          last_modified_time = "2026-11-20 23:51:24+00:00",
          workspace_uris = '["file:///proj"]',
          status = "CASCADE_RUN_STATUS_IDLE",
          agent_name = "",
          parent_conversation_id = "",
          nesting_depth = 0,
        },
        {
          conversation_id = CHILD,
          title = "",
          step_count = 2,
          last_modified_time = "2026-11-20 23:51:23+00:00",
          workspace_uris = '["file:///proj"]',
          status = "CASCADE_RUN_STATUS_IDLE",
          agent_name = "research",
          parent_conversation_id = ROOT,
          nesting_depth = 1,
        },
        {
          conversation_id = OTHER,
          title = "",
          step_count = 0,
          last_modified_time = "0001-01-01 00:00:00+00:00",
          workspace_uris = '["file:///other"]',
          status = "CASCADE_RUN_STATUS_IDLE",
          agent_name = "",
          parent_conversation_id = "",
          nesting_depth = 0,
        },
      }

      local rows = store.list("/proj")
      expect(#rows).to_be(1)
      expect(rows[1].id).to_be(ROOT)
      expect(rows[1].path).to_be("antigravity://" .. ROOT .. ".jsonl")
      expect(store.cwd_of(rows[1].path)).to_be("/proj")

      -- Feed through the real shared transcript parser to verify Changes & title!
      local folded = nil
      transcript.summary(rows[1].path, function(summary)
        folded = summary
      end)
      assert.is_not_nil(folded)
      expect(folded.title).to_be("Hello Edit Session")
      expect(folded.files["/proj/hello.txt"].added).to_be(4)
      expect(folded.files["/proj/hello.txt"].removed).to_be(1)
    end
  )

  it("discovers child subagents via invoke_subagent and SQLite parent links", function()
    local root_tf = antigravity.brain_dir(ROOT) .. "/.system_generated/logs/transcript_full.jsonl"
    local child_tf = antigravity.brain_dir(CHILD) .. "/.system_generated/logs/transcript_full.jsonl"
    files[root_tf] = table.concat({
      vim.json.encode({
        step_index = 1,
        type = "PLANNER_RESPONSE",
        created_at = "2026-11-20T23:51:22Z",
        tool_calls = {
          { name = "invoke_subagent", args = { TypeName = "research", Role = "Registry Researcher", Prompt = "scan" } },
        },
      }),
      vim.json.encode({
        step_index = 2,
        type = "GENERIC",
        status = "DONE",
        created_at = "2026-11-20T23:51:23Z",
        content = 'Created the following subagent:\n{"conversationId": "' .. CHILD .. '"}',
      }),
      "",
    }, "\n")
    files[child_tf] = table.concat({
      vim.json.encode({
        step_index = 0,
        type = "USER_INPUT",
        created_at = "2026-11-20T23:51:23Z",
        content = "<USER_REQUEST>\nscan\n</USER_REQUEST>",
      }),
      vim.json.encode({
        step_index = 1,
        type = "PLANNER_RESPONSE",
        created_at = "2026-11-20T23:51:28Z",
        content = "Found everything.",
      }),
      "",
    }, "\n")
    summaries = {
      {
        conversation_id = ROOT,
        title = "Parent",
        step_count = 2,
        last_modified_time = "2026-11-20 23:51:28+00:00",
        workspace_uris = '["file:///proj"]',
        status = "CASCADE_RUN_STATUS_IDLE",
        parent_conversation_id = "",
      },
      {
        conversation_id = CHILD,
        title = "",
        step_count = 2,
        last_modified_time = "2026-11-20 23:51:28+00:00",
        workspace_uris = '["file:///proj"]',
        status = "CASCADE_RUN_STATUS_IDLE",
        agent_name = "research",
        parent_conversation_id = ROOT,
      },
    }

    local entries = store.scandir("antigravity://" .. ROOT .. "/subagents")
    expect(table.concat(entries, ",")).to_be("agent-" .. CHILD .. ".jsonl,agent-" .. CHILD .. ".meta.json")
    local meta =
      vim.json.decode(store.content("antigravity://" .. ROOT .. "/subagents/agent-" .. CHILD .. ".meta.json"))
    expect(meta.agentType).to_be("research")
    expect(meta.description).to_be("Registry Researcher")

    local child_text = store.content(store.child_path(ROOT, CHILD))
    assert_contains(child_text, "<task-notification>")
    assert_contains(child_text, "<duration_ms>5000</duration_ms>")
  end)

  it("falls back to compact transcript.jsonl and decodes double-encoded args", function()
    local compact_tf = antigravity.brain_dir(ROOT) .. "/.system_generated/logs/transcript.jsonl"
    files[compact_tf] = table.concat({
      vim.json.encode({
        step_index = 1,
        type = "PLANNER_RESPONSE",
        created_at = "2026-11-20T23:51:22Z",
        tool_calls = {
          {
            name = "edit_file",
            args = { Path = '"/proj/a.lua"', Target = '"old"', Replacement = '"new"' },
          },
        },
      }),
      vim.json.encode({
        step_index = 2,
        type = "GENERIC",
        status = "DONE",
        created_at = "2026-11-20T23:51:22Z",
        content = "Made 1 replacement in /proj/a.lua starting at line 1 (+1/-1 lines).",
      }),
      "",
    }, "\n")
    summaries = {
      {
        conversation_id = ROOT,
        title = "Compact",
        step_count = 2,
        last_modified_time = "2026-11-20 23:51:22+00:00",
        workspace_uris = '["file:///proj"]',
        status = "CASCADE_RUN_STATUS_IDLE",
        parent_conversation_id = "",
      },
    }

    local content = store.content(store.path(ROOT))
    assert_contains(content, '"/proj/a.lua"')
    assert_contains(content, '"old_string":"old"')
    assert_contains(content, '"new_string":"new"')
  end)

  it("refuses deleting an active conversation and safely removes an inactive one", function()
    local bridge = require("coding_agents.antigravity.bridge")
    bridge.track(ROOT, { tab = 1, cwd = "/proj", conversation_id = ROOT })
    local ok_active, err_active = store.delete(store.path(ROOT))
    assert.is_false(ok_active)
    assert_contains(err_active, "active Antigravity conversation")
    expect(#deleted_rows).to_be(0)

    bridge.untrack(ROOT)
    local ok_del, err_del = store.delete(store.path(ROOT))
    assert.is_true(ok_del)
    expect(err_del).to_be_nil()
    expect(deleted_rows[1]).to_be(ROOT)
    assert.is_true(#removed >= 4)
  end)

  it("releases provisional hook edits using unified step-<stepIdx> ids without double-counting", function()
    local tf = antigravity.brain_dir(ROOT) .. "/.system_generated/logs/transcript_full.jsonl"
    local vpath = store.path(ROOT)
    summaries = {
      {
        conversation_id = ROOT,
        title = "Dedup",
        step_count = 3,
        last_modified_time = "2026-11-20 23:51:24+00:00",
        workspace_uris = '["file:///proj"]',
        status = "CASCADE_RUN_STATUS_IDLE",
        parent_conversation_id = "",
      },
    }
    -- Hook fires PostToolUse with stepIdx = 2 before transcript folds.
    transcript.provisional(vpath, {
      hook_event_name = "PostToolUse",
      tool_name = "Edit",
      tool_use_id = "step-2",
      tool_input = { file_path = "/proj/hello.txt", old_string = "beta", new_string = "gamma\ndelta" },
      tool_response = {
        filePath = "/proj/hello.txt",
        oldString = "beta",
        newString = "gamma\ndelta",
        structuredPatch = {
          { oldStart = 2, oldLines = 1, newStart = 2, newLines = 2, lines = { "-beta", "+gamma", "+delta" } },
        },
      },
    })
    assert.is_true(transcript.has_provisional(vpath))

    -- Now the transcript records step_index 1 (PLANNER_RESPONSE) + step_index 2 (GENERIC).
    files[tf] = table.concat({
      vim.json.encode({
        step_index = 1,
        type = "PLANNER_RESPONSE",
        created_at = "2026-11-20T23:51:22Z",
        tool_calls = {
          { name = "edit_file", args = { Path = "/proj/hello.txt", Target = "beta", Replacement = "gamma\ndelta" } },
        },
      }),
      vim.json.encode({
        step_index = 2,
        type = "GENERIC",
        status = "DONE",
        created_at = "2026-11-20T23:51:23Z",
        content = "Made 1 replacement in /proj/hello.txt starting at line 2 (+2/-1 lines).",
      }),
      "",
    }, "\n")

    local folded = nil
    transcript.summary(vpath, function(s)
      folded = s
    end)
    assert.is_false(transcript.has_provisional(vpath))
    expect(folded.files["/proj/hello.txt"].added).to_be(2)
    expect(folded.files["/proj/hello.txt"].removed).to_be(1)
  end)

  it("diffs write_file overwrites against prior content, prevents result mispairing, and sets last_reply_ts", function()
    local tf = antigravity.brain_dir(ROOT) .. "/.system_generated/logs/transcript_full.jsonl"
    files[tf] = table.concat({
      vim.json.encode({
        step_index = 0,
        type = "USER_INPUT",
        created_at = "2026-11-20T23:51:20Z",
        content = "<USER_REQUEST>\nupdate file\n</USER_REQUEST>",
      }),
      vim.json.encode({
        step_index = 1,
        type = "PLANNER_RESPONSE",
        created_at = "2026-11-20T23:51:21Z",
        tool_calls = {
          { name = "read_file", args = { Path = "/proj/app.lua" } },
          -- A second call whose GENERIC step is missing must not shift later results.
          { name = "run_command", args = { CommandLine = "true" } },
        },
      }),
      vim.json.encode({
        step_index = 2,
        type = "GENERIC",
        status = "DONE",
        created_at = "2026-11-20T23:51:22Z",
        content = "Showing lines 1-3 of 3\n1: local a = 1\n2: local b = 2\n3: return a + b",
      }),
      vim.json.encode({
        step_index = 4,
        type = "PLANNER_RESPONSE",
        created_at = "2026-11-20T23:51:23Z",
        tool_calls = {
          {
            name = "write_file",
            args = {
              Path = "/proj/app.lua",
              Content = "local a = 1\nlocal b = 99\nreturn a + b\n",
              Overwrite = true,
            },
          },
        },
      }),
      vim.json.encode({
        step_index = 5,
        type = "GENERIC",
        status = "DONE",
        created_at = "2026-11-20T23:51:24Z",
        content = "Created file.",
      }),
      "",
    }, "\n")
    summaries = {
      {
        conversation_id = ROOT,
        title = "Overwrite",
        step_count = 6,
        last_modified_time = "2026-11-20 23:51:24+00:00",
        workspace_uris = '["file:///proj"]',
        status = "CASCADE_RUN_STATUS_IDLE",
        parent_conversation_id = "",
      },
    }

    local folded = nil
    transcript.summary(store.path(ROOT), function(s)
      folded = s
    end)
    assert.is_not_nil(folded)
    -- Only line 2 changed (1 removed, 1 added), NOT +3 -0.
    expect(folded.files["/proj/app.lua"].added).to_be(1)
    expect(folded.files["/proj/app.lua"].removed).to_be(1)
    expect(folded.files["/proj/app.lua"].kind).to_be("edit")
    -- Bare flags settle because USER_INPUT emits origin.kind = "human".
    assert.is_true((folded.last_reply_ts or 0) > 0)
  end)

  it("parses Windows file:///C:/ URIs and cascades delete to child subagent conversations", function()
    summaries = {
      {
        conversation_id = ROOT,
        title = "Win",
        step_count = 1,
        last_modified_time = "2026-11-20 23:51:24+00:00",
        workspace_uris = '["file:///C:/Users/dev/project"]',
        status = "CASCADE_RUN_STATUS_IDLE",
        parent_conversation_id = "",
      },
      {
        conversation_id = CHILD,
        title = "",
        step_count = 1,
        last_modified_time = "2026-11-20 23:51:24+00:00",
        workspace_uris = '["file:///C:/Users/dev/project"]',
        status = "CASCADE_RUN_STATUS_IDLE",
        parent_conversation_id = ROOT,
      },
    }
    local rows = store.list_all()
    expect(#rows).to_be(1)
    expect(rows[1].dir).to_be("C:/Users/dev/project")

    -- Refuse delete when a child conversation is active.
    local bridge = require("coding_agents.antigravity.bridge")
    bridge.track(CHILD, { tab = 1, cwd = "C:/Users/dev/project", conversation_id = CHILD })
    local ok_child_active = store.delete(store.path(ROOT))
    assert.is_false(ok_child_active)

    -- Cascade deletes both parent and child once inactive.
    bridge.untrack(CHILD)
    local ok_del = store.delete(store.path(ROOT))
    assert.is_true(ok_del)
    expect(#deleted_rows).to_be(2)
    expect(deleted_rows[1]).to_be(ROOT)
    expect(deleted_rows[2]).to_be(CHILD)
  end)

  it("leaves a conversation alone that an Antigravity outside this Neovim has open or is running", function()
    local function row(status)
      summaries = {
        {
          conversation_id = OTHER,
          title = "Elsewhere",
          step_count = 3,
          last_modified_time = "2026-11-21 12:36:00+00:00",
          workspace_uris = '["file:///proj"]',
          status = status,
          agent_name = "",
          parent_conversation_id = "",
        },
      }
    end

    -- In a turn there: the index says so.
    row("CASCADE_RUN_STATUS_RUNNING")
    local ok, err = store.delete(store.path(OTHER))
    assert.is_false(ok)
    assert_contains(err, "running")

    -- At rest, but loaded in a CLI that holds its presence lock.
    row("CASCADE_RUN_STATUS_IDLE")
    held[antigravity.home() .. "/presence/" .. OTHER .. ".lock"] = true
    ok, err = store.delete(store.path(OTHER))
    assert.is_false(ok)
    assert_contains(err, "open in a running Antigravity")
    expect(#deleted_rows).to_be(0)

    -- The lock file of a CLI that has exited stays behind; nobody holds it.
    held = {}
    ok = store.delete(store.path(OTHER))
    assert.is_true(ok)
    expect(deleted_rows[1]).to_be(OTHER)
  end)

  -- Transcripts `agy` 1.5.13 wrote in real runs (`tests/fixtures/antigravity/`).
  describe("against recorded conversations", function()
    local function fixture(name)
      local file = assert(io.open("tests/fixtures/antigravity/" .. name .. ".json"))
      local data = _G.json_decode(file:read("*a"))
      file:close()
      return data
    end

    local function serve(cid, steps)
      local lines = {}
      for _, step in ipairs(steps) do
        lines[#lines + 1] = _G.json_encode(step)
      end
      files[antigravity.brain_dir(cid) .. "/.system_generated/logs/transcript_full.jsonl"] = table.concat(lines, "\n")
        .. "\n"
    end

    local function index_row(cid, fields)
      local row = {
        conversation_id = cid,
        title = "",
        step_count = 0,
        last_modified_time = "2026-11-21 12:36:00+00:00",
        workspace_uris = '["file:///work/project"]',
        status = "CASCADE_RUN_STATUS_IDLE",
        agent_name = "",
        parent_conversation_id = "",
      }
      for key, value in pairs(fields or {}) do
        row[key] = value
      end
      summaries[#summaries + 1] = row
    end

    local function fold(cid)
      local got
      transcript.summary(store.path(cid), function(sum)
        got = sum
      end)
      return got
    end

    local function by_tool_id(sum)
      local out = {}
      for _, event in ipairs(sum.events) do
        if event.tool_id then
          out[event.tool_id] = event
        end
      end
      return out
    end

    it("shows a refused call as declined and closes the calls of a cancelled turn", function()
      local data = fixture("tui-prompts")
      local cid, steps = next(data.transcripts)
      serve(cid, steps)
      -- While the turn runs the index says so, and its last call is still out.
      index_row(cid, { status = "CASCADE_RUN_STATUS_RUNNING", step_count = 10 })
      local calls = by_tool_id(fold(cid))
      expect(calls["step-5"].status).to_be("done")
      expect(calls["step-8"].status).to_be("done")
      expect(calls["step-10"].status).to_be("running")
      -- The write the user said no to: marked as refused by them, the way
      -- Claude's transcripts mark it. (A refused file tool leaves no row.)
      local refused
      for line in store.content(store.path(cid)):gmatch("[^\n]+") do
        local record = _G.json_decode(line)
        if record.toolDenialKind then
          refused = record
        end
      end
      expect(refused.toolDenialKind).to_be("user-rejected")
      expect(refused.message.content[1].tool_use_id).to_be("step-2")
      expect(refused.message.content[1].is_error).to_be_true()
      expect(calls["step-2"]).to_be_nil()

      -- Cancelled: the conversation is idle and no result will come.
      store._reset()
      package.loaded["coding_agents.agents.transcript"] = nil
      transcript = require("coding_agents.agents.transcript")
      summaries = {}
      index_row(cid, { status = "CASCADE_RUN_STATUS_IDLE", step_count = 10 })
      calls = by_tool_id(fold(cid))
      expect(calls["step-10"].status).to_be("interrupted")
    end)

    it("draws a refused command as declined, not failed", function()
      local cid = "22222222-2222-4222-8222-222222222222"
      serve(cid, {
        { step_index = 0, type = "USER_INPUT", status = "DONE", created_at = "2026-11-21T12:00:00Z", content = "go" },
        {
          step_index = 1,
          type = "PLANNER_RESPONSE",
          status = "DONE",
          created_at = "2026-11-21T12:00:01Z",
          tool_calls = { { name = "run_command", args = { CommandLine = "rm -rf build", toolSummary = "Clean" } } },
        },
        {
          step_index = 2,
          type = "GENERIC",
          status = "ERROR",
          created_at = "2026-11-21T12:00:02Z",
          error = "permission check failed for run_command: user denied permission to run command: rm -rf build",
          content = "Encountered error in step execution: permission check failed",
        },
      })
      index_row(cid, { step_count = 3 })
      expect(by_tool_id(fold(cid))["step-2"].status).to_be("rejected")
    end)

    it("counts a file's creation and its replacement as they changed it", function()
      local data = fixture("tui-turn")
      local cid, steps
      for id, list in pairs(data.transcripts) do
        if list[1].step_index == 0 then
          cid, steps = id, list
        end
      end
      serve(cid, steps)
      index_row(cid, { step_count = #steps })
      local sum = fold(cid)
      local file = sum.files["/work/project/hello.lua"]
      -- Two lines created, then one replaced by two.
      expect(file.added).to_be(4)
      expect(file.removed).to_be(1)
      expect(sum.last_reply_ts > 0).to_be_true()
    end)

    ---The conversation of `tui-audit.json` whose first prompt carries `marker`.
    local function audit(marker)
      local data = fixture("tui-audit")
      for cid, steps in pairs(data.transcripts) do
        if steps[1].content:find(marker, 1, true) then
          return cid, steps
        end
      end
    end

    it("draws reads as read rows with the lines they covered", function()
      local cid, steps = audit("PARENT_A")
      serve(cid, steps)
      index_row(cid, { step_count = #steps })
      local reads = {}
      for _, event in ipairs(fold(cid).events) do
        if event.kind == "read" then
          reads[#reads + 1] = event
        end
      end
      expect(#reads).to_be(2)
      expect(reads[1].path).to_be("/work/project/a.lua")
      expect(reads[1].start_line).to_be(1)
      expect(reads[1].num_lines).to_be(3)
      expect(reads[2].start_line).to_be(2)
      expect(reads[2].num_lines).to_be(1)

      -- A read of the whole file is the file at that moment: an anchor for
      -- rebuilding what each edit found, as a Claude read is.
      local hist
      transcript.file_history(store.path(cid), "/work/project/a.lua", function(h)
        hist = h
      end)
      expect(hist.read_anchor.content).to_be("l1\nl2\nl3\n")
    end)

    it("draws a command that exited non-zero as failed", function()
      local cid, steps = audit("PARENT_A")
      serve(cid, steps)
      index_row(cid, { step_count = #steps })
      local calls = by_tool_id(fold(cid))
      expect(calls["step-9"].status).to_be("error")
    end)

    it("lists a background command as a Tasks shell, and ends it when it finishes or is killed", function()
      local cid, steps = audit("PARENT_A")
      serve(cid, steps)
      index_row(cid, { step_count = #steps })
      local sum = fold(cid)
      local logs = "/home/dev/.gemini/antigravity-cli/brain/" .. cid .. "/.system_generated/tasks/"
      local finished, killed = sum.tasks["task-12"], sum.tasks["task-14"]
      expect(finished.task_type).to_be("shell")
      expect(finished.tool_id).to_be("step-12")
      expect(finished.output_path).to_be(logs .. "task-12.log")
      expect(finished.description).to_be("Background")
      expect(killed.output_path).to_be(logs .. "task-14.log")
      expect(sum.task_notes["task-12"].status).to_be("completed")
      expect(sum.task_notes["task-12"].exit_code).to_be(0)
      expect(sum.task_notes["task-12"].tool_use_id).to_be("step-12")
      expect(sum.task_notes["task-14"].status).to_be("killed")
      -- The call itself returned at once: done, not running for the task's life.
      expect(by_tool_id(sum)["step-12"].status).to_be("done")
    end)

    it("settles a bare flag when a question is answered, at the moment it was answered", function()
      local cid, steps = audit("PARENT_B")
      serve(cid, steps)
      index_row(cid, { step_count = #steps })
      -- Asked at 23:29:00, answered at 23:29:03 (the prompt was at 23:27:59).
      expect(fold(cid).last_reply_ts).to_be(transcript._iso_to_epoch("2026-11-21T23:29:03Z"))
    end)

    it("leaves out the turn a /rewind took back", function()
      local cid, steps = audit("PARENT_R1")
      serve(cid, steps)
      index_row(cid, { step_count = 6 })
      local sum = fold(cid)
      -- The second turn created r2.lua and edited r1.lua; the rewind took both back.
      expect(sum.files["/work/project/r2.lua"]).to_be_nil()
      expect(sum.files["/work/project/r1.lua"].added).to_be(1)
      expect(sum.files["/work/project/r1.lua"].removed).to_be(0)
      local rule
      for _, event in ipairs(sum.events) do
        if event.kind == "rewind" then
          rule = event
        end
      end
      expect(rule ~= nil).to_be_true()
    end)

    it("lists a subagent under its conversation and a nested agy as a conversation of its own", function()
      local data = fixture("hooks-subagent")
      local parent, child, nested
      for _, row in ipairs(data.index) do
        index_row(row.conversation_id, {
          agent_name = row.agent_name,
          parent_conversation_id = row.parent_conversation_id,
          step_count = row.step_count,
          status = row.status,
        })
        if row.parent_conversation_id ~= "" then
          child, parent = row.conversation_id, row.parent_conversation_id
        end
      end
      for _, row in ipairs(data.index) do
        if row.conversation_id ~= parent and row.conversation_id ~= child then
          nested = row.conversation_id
        end
      end
      for cid, steps in pairs(data.transcripts) do
        serve(cid, steps)
      end

      local listed = {}
      for _, row in ipairs(store.list("/work/project")) do
        listed[row.id] = true
      end
      expect(listed[parent]).to_be_true()
      expect(listed[nested]).to_be_true()
      expect(listed[child]).to_be_nil()

      local names = table.concat(store.scandir("antigravity://" .. parent .. "/subagents"), " ")
      assert_contains(names, "agent-" .. child .. ".jsonl")
      expect(names:find(nested, 1, true)).to_be_nil()
      expect(by_tool_id(fold(parent))["step-2"].tool).to_be("Task")

      -- Opening the completed conversation 13+ hours later as live must show the
      -- finished subagent as done with a frozen runtime, not running for 13 hours.
      local subagents = require("coding_agents.agents.subagents")
      subagents.refresh(store.path(parent))
      local start_ts = transcript._iso_to_epoch("2026-11-21T12:35:49Z")
      local later = start_ts + 13 * 3600 + 39 * 60 + 51
      local rows = subagents.rows(store.path(parent), { live = true, now = later })
      expect(#rows).to_be(1)
      expect(rows[1].id).to_be(child)
      expect(rows[1].state).to_be("done")
      expect(rows[1].runtime_s).to_be(0)
    end)

    it("freezes finished, cancelled, failed and resumed subagent runtimes while the parent is live", function()
      local subagents = require("coding_agents.agents.subagents")
      local now_s = 1763681500
      store._io.now = function()
        return now_s
      end
      local t0 = "2026-11-20T23:51:20Z"
      local t1 = "2026-11-20T23:52:02Z" -- +42s
      local t2 = "2026-11-21T00:01:20Z" -- +10m (resumed)
      local t3 = "2026-11-21T00:01:35Z" -- +15s after resume
      local t0_s = transcript._iso_to_epoch(t0)
      local t2_s = transcript._iso_to_epoch(t2)
      local next_day = t0_s + 13 * 3600 + 39 * 60 + 51

      local function sys_msg(ts, sender, text)
        return "The following is a <SYSTEM_MESSAGE> not actually sent by the user.\n\n<SYSTEM_MESSAGE>\n[Message] timestamp="
          .. ts
          .. " sender="
          .. sender
          .. " priority=MESSAGE_PRIORITY_HIGH content="
          .. text
          .. "\n</SYSTEM_MESSAGE>"
      end

      serve(ROOT, {
        { step_index = 0, type = "USER_INPUT", status = "DONE", created_at = t0, content = "research" },
        {
          step_index = 1,
          type = "PLANNER_RESPONSE",
          status = "DONE",
          created_at = t0,
          tool_calls = {
            {
              name = "invoke_subagent",
              args = { TypeName = "research", Role = "Agent Registry Researcher", Prompt = "scan" },
            },
          },
        },
        {
          step_index = 2,
          type = "GENERIC",
          status = "DONE",
          created_at = t0,
          content = 'Created the following subagent:\n{"conversationId": "' .. CHILD .. '"}',
        },
      })

      local child_steps = {
        {
          step_index = 0,
          type = "SYSTEM_MESSAGE",
          status = "DONE",
          created_at = t0,
          content = sys_msg(t0, ROOT, "scan"),
        },
        {
          step_index = 1,
          type = "PLANNER_RESPONSE",
          status = "DONE",
          created_at = t1,
          input_tokens = 195000,
          output_tokens = 200,
          content = "Finished scan.",
        },
      }
      serve(CHILD, child_steps)

      -- 1. While the child is genuinely running, it ticks from its start.
      summaries = {}
      index_row(ROOT, { status = "CASCADE_RUN_STATUS_IDLE", step_count = 3 })
      index_row(CHILD, {
        parent_conversation_id = ROOT,
        agent_name = "research",
        status = "CASCADE_RUN_STATUS_RUNNING",
        step_count = 2,
      })
      subagents.refresh(store.path(ROOT))
      local rows = subagents.rows(store.path(ROOT), { live = true, now = t0_s + 50 })
      expect(#rows).to_be(1)
      expect(rows[1].state).to_be("running")
      expect(rows[1].runtime_s).to_be(50)

      -- 2. SQLite transitions to IDLE without any new transcript bytes: outdated() notices
      --    and the row settles to done with a frozen 42s runtime even 13+ hours later.
      now_s = now_s + 5
      summaries[2].status = "CASCADE_RUN_STATUS_IDLE"
      assert.is_true(store.outdated(store.child_path(ROOT, CHILD)))
      subagents.refresh(store.path(ROOT))
      rows = subagents.rows(store.path(ROOT), { live = true, now = next_day })
      expect(rows[1].state).to_be("done")
      expect(rows[1].runtime_s).to_be(42)

      -- 3. Parent resumes the child with a follow-up coordinator message: while SQLite
      --    still has the old step_count=2 (stale cache), it must show running from t2.
      child_steps[#child_steps + 1] = {
        step_index = 2,
        type = "SYSTEM_MESSAGE",
        status = "DONE",
        created_at = t2,
        content = sys_msg(t2, ROOT, "check one more file"),
      }
      serve(CHILD, child_steps)
      subagents.refresh(store.path(ROOT))
      rows = subagents.rows(store.path(ROOT), { live = true, now = t2_s + 7 })
      expect(rows[1].state).to_be("running")
      expect(rows[1].runtime_s).to_be(7)

      -- 4. Second turn finishes: settles again with duration 15s (t3 - t2).
      child_steps[#child_steps + 1] = {
        step_index = 3,
        type = "PLANNER_RESPONSE",
        status = "DONE",
        created_at = t3,
        content = "Checked.",
      }
      serve(CHILD, child_steps)
      now_s = now_s + 5
      summaries[2].status = "CASCADE_RUN_STATUS_IDLE"
      summaries[2].step_count = 4
      subagents.refresh(store.path(ROOT))
      rows = subagents.rows(store.path(ROOT), { live = true, now = next_day })
      expect(rows[1].state).to_be("done")
      expect(rows[1].runtime_s).to_be(15)

      -- 5. A child cancelled mid-tool (IDLE with unanswered call) settles as stopped, not running.
      local cancelled_id = "33333333-3333-4333-8333-333333333333"
      serve(cancelled_id, {
        {
          step_index = 0,
          type = "SYSTEM_MESSAGE",
          status = "DONE",
          created_at = t0,
          content = sys_msg(t0, ROOT, "go"),
        },
        {
          step_index = 1,
          type = "PLANNER_RESPONSE",
          status = "DONE",
          created_at = t1,
          tool_calls = { { name = "run_command", args = { CommandLine = "sleep 60", toolSummary = "Wait" } } },
        },
      })
      index_row(cancelled_id, {
        parent_conversation_id = ROOT,
        agent_name = "research",
        status = "CASCADE_RUN_STATUS_IDLE",
        step_count = 2,
      })
      now_s = now_s + 5
      subagents.refresh(store.path(ROOT))
      rows = subagents.rows(store.path(ROOT), { live = true, now = next_day })
      local by_id = {}
      for _, r in ipairs(rows) do
        by_id[r.id] = r
      end
      expect(by_id[cancelled_id].state).to_be("stopped")
      expect(by_id[cancelled_id].runtime_s).to_be(42)

      -- 6. A child whose closing planner step errored settles as failed, not running.
      local failed_id = "44444444-4444-4444-8444-444444444444"
      serve(failed_id, {
        {
          step_index = 0,
          type = "SYSTEM_MESSAGE",
          status = "DONE",
          created_at = t0,
          content = sys_msg(t0, ROOT, "go"),
        },
        {
          step_index = 1,
          type = "PLANNER_RESPONSE",
          status = "ERROR",
          created_at = t1,
          error = "model error",
        },
      })
      index_row(failed_id, {
        parent_conversation_id = ROOT,
        agent_name = "research",
        status = "CASCADE_RUN_STATUS_IDLE",
        step_count = 2,
      })
      now_s = now_s + 5
      subagents.refresh(store.path(ROOT))
      rows = subagents.rows(store.path(ROOT), { live = true, now = next_day })
      by_id = {}
      for _, r in ipairs(rows) do
        by_id[r.id] = r
      end
      expect(by_id[failed_id].state).to_be("failed")
      expect(by_id[failed_id].runtime_s).to_be(42)
    end)

    it("holds a launch's pending name over first prompt and AI title, and outdated() detects renames", function()
      local CID = "55555555-5555-4555-8555-555555555555"
      local t0 = "2026-11-22T15:00:00Z"
      local now_s = 1000
      store._io.now = function()
        return now_s
      end
      serve(CID, {
        {
          step_index = 0,
          type = "USER_INPUT",
          status = "DONE",
          created_at = t0,
          content = "First sentence of my prompt for testing rename",
        },
      })
      summaries = {}
      index_row(CID, { title = "", status = "CASCADE_RUN_STATUS_RUNNING", step_count = 1 })

      -- Launch's pending name beats the first prompt while the first turn runs.
      store.note_pending_name(CID, "My Work Session-2")
      local sum = fold(CID)
      expect(sum.title).to_be("My Work Session-2")

      -- An interim AI-generated title arriving mid-turn must not overwrite the pending name.
      now_s = now_s + 5
      summaries[1].title = "Generated Title From Model"
      sum = fold(CID)
      expect(sum.title).to_be("My Work Session-2")

      -- Once /rename lands in SQLite (matching the pending name), the pending hold clears.
      now_s = now_s + 5
      summaries[1].title = "My Work Session-2"
      sum = fold(CID)
      expect(sum.title).to_be("My Work Session-2")

      -- A later manual /rename updates SQLite without growing the transcript: outdated() notices.
      now_s = now_s + 5
      summaries[1].title = "Manually Renamed"
      assert.is_true(store.outdated(store.path(CID)))
      sum = fold(CID)
      expect(sum.title).to_be("Manually Renamed")
      assert.is_false(store.outdated(store.path(CID)))

      -- A live title report from the bridge updates outdated() immediately without waiting for scan().
      store.note_title(CID, "Renamed Again")
      assert.is_true(store.outdated(store.path(CID)))
      sum = fold(CID)
      expect(sum.title).to_be("Renamed Again")
    end)
  end)
end)
