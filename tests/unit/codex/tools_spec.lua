require("tests.busted_setup")
local tools = require("coding_agents.codex.tools")
describe("Codex tool normalization", function()
  it("attributes live and persisted moves to the destination", function()
    for _, changes in ipairs({
      { ["old.txt"] = { type = "update", move_path = "new.txt", unified_diff = "@@ -1 +1 @@\n-a\n+b\n" } },
      { { path = "old.txt", kind = { type = "update", move_path = "new.txt" }, diff = "@@ -1 +1 @@\n-a\n+b\n" } },
    }) do
      local item = { type = "FileChange", id = "move", status = "completed", changes = changes }
      local call = tools.calls(tools.normalize(item), "/proj")[1]
      assert.equals("/proj/new.txt", call.input.file_path)
      assert.equals("/proj/new.txt", call.result.filePath)
      assert.equals(1, call.result.structuredPatch[1].newLines)
    end
  end)
  it("preserves added and deleted content without inventing a trailing blank line", function()
    local calls = tools.calls({
      type = "FileChange",
      id = "p",
      status = "completed",
      changes = {
        ["new.txt"] = { type = "add", content = "one\ntwo\n" },
        ["old.txt"] = { type = "delete", content = "gone\n" },
      },
    }, "/proj")
    assert.equals("Write", calls[1].name)
    assert.equals("one\ntwo\n", calls[1].input.content)
    assert.equals(2, calls[1].result.structuredPatch[1].newLines)
    assert.equals("/proj/new.txt", calls[1].input.file_path)
    assert.equals(1, calls[2].result.structuredPatch[1].oldLines)
    assert.equals(0, calls[2].result.structuredPatch[1].newLines)
  end)
  it("names a command by the script its login shell ran", function()
    for _, command in ipairs({
      { "/bin/zsh", "-lc", "sed -n '1,200p' src/pricing.rs" },
      [[/bin/zsh -lc 'sed -n '\''1,200p'\'' src/pricing.rs']],
      { "bash", "-c", "sed -n '1,200p' src/pricing.rs" },
    }) do
      local call =
        tools.calls({ type = "commandExecution", id = "c", status = "completed", command = command }, "/p")[1]
      assert.equals("Bash", call.name)
      assert.equals("sed -n '1,200p' src/pricing.rs", call.input.command)
    end
  end)
  it("leaves a command that is not a shell's script as it ran", function()
    local function command_of(command)
      return tools.calls({ type = "commandExecution", id = "c", status = "completed", command = command }, "/p")[1].input.command
    end
    assert.equals("git status", command_of("git status"))
    assert.equals("/bin/zsh -lc 'echo a' extra", command_of("/bin/zsh -lc 'echo a' extra"))
    assert.equals("/usr/bin/python3 -c 'print(1)'", command_of("/usr/bin/python3 -c 'print(1)'"))
  end)
  it("does not count a declined edit as an applied patch", function()
    local calls = tools.calls({
      type = "fileChange",
      id = "p",
      status = "declined",
      changes = {
        { path = "/proj/a", kind = { type = "update" }, diff = "@@ -1 +1 @@\n-a\n+b\n" },
      },
    }, "/proj")
    assert.is_true(calls[1].failed)
    assert.is_true(calls[1].denied)
    assert.equals("The user doesn't want to proceed with this tool use.", calls[1].result)
  end)
  it("keeps a failed command's output: Codex calls every non-zero exit failed", function()
    local call = tools.calls({
      type = "commandExecution",
      id = "c",
      status = "failed",
      command = "/bin/zsh -lc 'cargo test'",
      aggregatedOutput = "test a ... FAILED\n",
      exitCode = 101,
    }, "/p")[1]
    assert.is_true(call.failed)
    assert.is_falsy(call.denied)
    assert.equals("test a ... FAILED\n", call.result.stdout)
  end)
  it("records nothing applied for a patch that failed", function()
    local call = tools.calls({
      type = "fileChange",
      id = "p",
      status = "failed",
      changes = { { path = "/proj/a", kind = { type = "update" }, diff = "@@ -1 +1 @@\n-a\n+b\n" } },
    }, "/proj")[1]
    assert.is_true(call.failed)
    assert.equals("string", type(call.result))
  end)
  it("names an edit's old and new text, context included, for the live preview", function()
    local call = tools.calls({
      type = "fileChange",
      id = "p",
      status = "inProgress",
      changes = {
        {
          path = "/proj/a.lua",
          kind = { type = "update" },
          diff = "@@ -1,3 +1,3 @@\n local x = 1\n-local y = 2\n+local y = 3\n return x\n",
        },
      },
    }, "/proj")[1]
    assert.equals("Edit", call.name)
    assert.equals("local x = 1\nlocal y = 2\nreturn x", call.input.old_string)
    assert.equals("local x = 1\nlocal y = 3\nreturn x", call.input.new_string)
  end)
end)
