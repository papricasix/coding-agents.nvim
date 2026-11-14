require("tests.busted_setup")
local tools = require("claude_agents.codex.tools")
describe("Codex tool normalization", function()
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
    assert.equals("The user doesn't want to proceed with this tool use.", calls[1].result)
  end)
end)
