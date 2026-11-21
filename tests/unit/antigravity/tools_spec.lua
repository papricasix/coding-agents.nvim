-- luacheck: globals expect
require("tests.busted_setup")

describe("Antigravity tool normalization", function()
  local tools

  before_each(function()
    vim.json.encode = _G.json_encode
    vim.json.decode = _G.json_decode
    package.loaded["claude_agents.antigravity.tools"] = nil
    tools = require("claude_agents.antigravity.tools")
  end)

  it("maps core Antigravity tools into Claude's names and input fields", function()
    local read = tools.call("read_file", { Path = "lua/a.lua", StartLine = 10, EndLine = 25 }, "/proj")
    expect(read.name).to_be("Read")
    expect(read.input.file_path).to_be("/proj/lua/a.lua")
    expect(read.input.offset).to_be(10)
    expect(read.input.limit).to_be(16)

    local edit = tools.call("edit_file", { Path = "/proj/a.lua", Target = "old", Replacement = "new1\nnew2" }, "/proj")
    expect(edit.name).to_be("Edit")
    expect(edit.input.file_path).to_be("/proj/a.lua")
    expect(edit.input.old_string).to_be("old")
    expect(edit.input.new_string).to_be("new1\nnew2")

    local write = tools.call("write_file", { Path = "/proj/new.txt", Content = "a\nb\n" }, "/proj")
    expect(write.name).to_be("Write")
    expect(write.input.file_path).to_be("/proj/new.txt")
    expect(write.input.content).to_be("a\nb\n")
    assert.is_false(write.is_plan)

    local bash = tools.call("run_command", { CommandLine = "echo hi", toolSummary = "Echo greeting" }, "/proj")
    expect(bash.name).to_be("Bash")
    expect(bash.input.command).to_be("echo hi")
    expect(bash.input.description).to_be("Echo greeting")

    local sub = tools.call("invoke_subagent", { TypeName = "research", Role = "Code Researcher", Prompt = "scan" })
    expect(sub.name).to_be("Task")
    expect(sub.input.subagent_type).to_be("research")
    expect(sub.input.description).to_be("Code Researcher")
    expect(sub.input.prompt).to_be("scan")
  end)

  it("unwraps call_mcp_tool into mcp__<server>__<tool> so open_files is recognized", function()
    local call = tools.call("call_mcp_tool", {
      ServerName = "claude-agents_nvim",
      ToolName = "open_files",
      Arguments = { files = { "/proj/a.lua" } },
    }, "/proj")
    expect(call.name).to_be("mcp__claude-agents_nvim__open_files")
    expect(call.input.files[1]).to_be("/proj/a.lua")

    local label = require("claude_agents.agents.tools").label(call.name, call.input)
    assert_contains(label, "a.lua")
  end)

  it("decodes double-encoded compact transcript.jsonl arguments", function()
    local edit = tools.call("edit_file", {
      Path = '"/proj/skills.json"',
      Target = '"old"',
      Replacement = '"new"',
    }, "/proj", { compact = true })
    expect(edit.input.file_path).to_be("/proj/skills.json")
    expect(edit.input.old_string).to_be("old")
    expect(edit.input.new_string).to_be("new")

    local read = tools.call("read_file", { Path = '"/proj/a.lua"', StartLine = "5", EndLine = "10" }, "/proj", {
      compact = true,
    })
    expect(read.input.offset).to_be(5)
    expect(read.input.limit).to_be(6)
  end)

  it("detects user-facing Markdown artifacts as plans", function()
    local plan = tools.call("write_file", {
      Path = "/brain/id/implementation_plan.md",
      Content = "# Plan\n",
      ArtifactMetadata = { UserFacing = true, RequestFeedback = true, Summary = "Plan" },
    }, "/proj")
    assert.is_true(plan.is_plan)

    local hidden = tools.call("write_file", {
      Path = "/brain/id/internal.md",
      Content = "# Note\n",
      ArtifactMetadata = { UserFacing = false, RequestFeedback = false, Summary = "Note" },
    }, "/proj")
    assert.is_false(hidden.is_plan)
  end)

  it("builds structured patches and parses subagent results and user envelopes", function()
    local edit = tools.call("edit_file", { Path = "/proj/hello.txt", Target = "beta", Replacement = "gamma\ndelta" })
    local res, _, is_err = tools.result(edit, {
      status = "DONE",
      content = "Created At: 2026-11-21T00:51:22+01:00\nCompleted At: 2026-11-21T00:51:22+01:00\n"
        .. "Made 1 replacement in /proj/hello.txt starting at line 2 (+2/-1 lines).",
    })
    assert.is_false(is_err)
    expect(res.filePath).to_be("/proj/hello.txt")
    expect(res.structuredPatch[1].oldStart).to_be(2)
    expect(res.structuredPatch[1].oldLines).to_be(1)
    expect(res.structuredPatch[1].newLines).to_be(2)

    local sub = tools.parse_subagent_result(
      'Created the following subagent:\n{\n  "conversationId": "d23a284d-0947-4432-9bc9-21ce9ffce383",\n'
        .. '  "logAbsoluteUri": "file:///home/.gemini/antigravity-cli/brain/d23a284d-0947-4432-9bc9-21ce9ffce383/.system_generated/logs/transcript.jsonl"\n}'
    )
    expect(sub.conversation_id).to_be("d23a284d-0947-4432-9bc9-21ce9ffce383")
    assert_contains(sub.transcript_path, "/brain/d23a284d-0947-4432-9bc9-21ce9ffce383/")

    local prompt = tools.strip_user_request(
      "<USER_REQUEST>\nedit hello\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\ntime\n</ADDITIONAL_METADATA>"
    )
    expect(prompt).to_be("edit hello")
  end)

  it("folds write_file with Overwrite as an update diff instead of a created file", function()
    local write_over = tools.call("write_file", {
      Path = "/proj/a.lua",
      Content = "line1\nline2-edited\nline3\nline4\n",
      Overwrite = true,
    }, "/proj")
    assert.is_true(write_over.overwrite)

    local res, _, is_err =
      tools.result(write_over, { status = "DONE", content = "Created file." }, "line1\nline2\nline3\n")
    assert.is_false(is_err)
    expect(res.type).to_be("update")
    expect(res.originalFile).to_be("line1\nline2\nline3\n")
    -- line1 and line3 are unchanged; only line2 (-1) -> line2-edited (+1) and line4 (+1) changed
    local added, removed = 0, 0
    for _, h in ipairs(res.structuredPatch) do
      for _, line in ipairs(h.lines) do
        if line:sub(1, 1) == "+" then
          added = added + 1
        elseif line:sub(1, 1) == "-" then
          removed = removed + 1
        end
      end
    end
    expect(added).to_be(2)
    expect(removed).to_be(1)

    -- Without prior content, Overwrite still marks type = "update" (not "create"):
    -- the result says "Created file." for both.
    local res_no_prev = tools.result(write_over, { status = "DONE", content = "Created file." })
    expect(res_no_prev.type).to_be("update")
    local created = tools.call("write_file", { Path = "/proj/new.lua", Content = "x\n" }, "/proj")
    expect(tools.result(created, { status = "DONE", content = "Created file." }).type).to_be("create")
  end)

  it("names only tools the CLI declares, and reads each one's own arguments", function()
    local file = assert(io.open("tests/fixtures/antigravity/tools.json"))
    local declared = _G.json_decode(file:read("*a"))
    file:close()
    local known = {}
    for name, parameters in pairs(declared) do
      known[name] = {}
      for _, param in ipairs(parameters) do
        known[name][param] = true
      end
    end
    for name in pairs(tools.NAMES) do
      expect(known[name] ~= nil).to_be_true()
    end
    -- Every argument a mapping reads is one the tool takes.
    local read = {
      read_file = { "Path", "StartLine", "EndLine" },
      edit_file = { "Path", "Target", "Replacement" },
      write_file = { "Path", "Content", "Overwrite", "Append", "ArtifactMetadata" },
      run_command = { "CommandLine", "toolSummary" },
      invoke_subagent = { "TypeName", "Role", "Prompt" },
      ask_question = { "questions" },
      search_web = { "query" },
      call_mcp_tool = { "ServerName", "ToolName", "Arguments" },
    }
    for name, params in pairs(read) do
      for _, param in ipairs(params) do
        expect(known[name][param]).to_be_true()
      end
    end
    -- A tool with no counterpart keeps its name and arguments.
    local task = tools.call("manage_task", { Action = "status", TaskId = "t1" }, "/proj")
    expect(task.name).to_be("manage_task")
    expect(task.input.TaskId).to_be("t1")
  end)

  it("diffs an edit by lines when the file's text is known, every occurrence replaced", function()
    local before = "local a = old()\nlocal b = 2\nreturn old()\n"
    local edit = tools.call("edit_file", { Path = "/proj/a.lua", Target = "old()", Replacement = "new()" }, "/proj")
    expect(tools.apply_edit(before, "old()", "new()")).to_be("local a = new()\nlocal b = 2\nreturn new()\n")
    expect(tools.apply_edit(before, "missing", "x")).to_be_nil()

    local res = tools.result(edit, {
      status = "DONE",
      content = "Made 2 replacements in /proj/a.lua starting at line 1 (+2/-2 lines).",
    }, before)
    expect(res.originalFile).to_be(before)
    expect(#res.structuredPatch).to_be(2)
    -- Whole lines, as the file has them: the target was part of a line.
    expect(res.structuredPatch[1].lines[1]).to_be("-local a = old()")
    expect(res.structuredPatch[1].lines[2]).to_be("+local a = new()")
    expect(res.structuredPatch[2].oldStart).to_be(3)

    -- Unknown text: one hunk of target and replacement at the line the result names.
    local blind = tools.result(edit, {
      status = "DONE",
      content = "Made 1 replacement in /proj/a.lua starting at line 7 (+1/-1 lines).",
    })
    expect(blind.originalFile).to_be_nil()
    expect(blind.structuredPatch[1].oldStart).to_be(7)
    expect(blind.structuredPatch[1].lines[1]).to_be("-old()")

    expect(tools.after_content(edit, before, "")).to_be("local a = new()\nlocal b = 2\nreturn new()\n")
    expect(tools.after_content(edit, nil, "")).to_be_nil()
  end)

  it("tells a refusal from a failure, and whose it was", function()
    expect(
      tools.denial_kind(
        'permission check failed for write_file "/proj/a.lua": user denied permission for write_file(/proj/a.lua)'
      )
    ).to_be("user-rejected")
    expect(
      tools.denial_kind(
        'permission check failed for read_file "/x": Permission denied for read_file(/x). Matches hardcoded system protection boundary rule.'
      )
    ).to_be("permission-rule")
    expect(tools.denial_kind("file does not exist")).to_be_nil()
    expect(tools.denial_kind(nil)).to_be_nil()
  end)

  it("extracts whole-file content from read_file results and ignores partial reads", function()
    local whole = tools.extract_read_content("Showing lines 1-2 of 2\n1: local a = 1\n2: return a")
    expect(whole).to_be("local a = 1\nreturn a\n")
    expect(tools.extract_read_content("Partial read (lines 1-2 of 10)\n1: a\n2: b")).to_be_nil()
    expect(tools.extract_read_content("Showing lines 2-3 of 5\n2: a\n3: b")).to_be_nil()
  end)
end)
