-- luacheck: globals expect
require("tests.busted_setup")

-- The hunks every CLI's edits are shown as, and the launch base's reading of
-- a command line.
describe("shared hunks and launch arguments", function()
  local hunks, base

  before_each(function()
    package.loaded["coding_agents.hunks"] = nil
    package.loaded["coding_agents.backend.launch"] = nil
    hunks = require("coding_agents.hunks")
    base = require("coding_agents.backend.launch")
  end)

  it("reads a created file back from the diff written for it", function()
    local diff = hunks.whole_file_diff("add", "a\nb")
    local parsed = hunks.first_hunks("+++ new.txt\n" .. diff)
    expect(parsed[1].newLines).to_be(2)
    expect(hunks.added_text(parsed)).to_be("a\nb\n")
    local gone = hunks.first_hunks("+++ old.txt\n" .. hunks.whole_file_diff("delete", "x\n"))
    expect(gone[1].oldLines).to_be(1)
    expect(gone[1].lines[1]).to_be("-x")
  end)

  it("names an edit's before and after with its context", function()
    local old, new = hunks.edit_texts({ lines = { " keep", "-was", "+now" } })
    expect(old).to_be("keep\nwas")
    expect(new).to_be("keep\nnow")
    expect(hunks.edit_texts(nil)).to_be_nil()
  end)

  it("diffs two texts line by line without counting unchanged lines", function()
    local patch = hunks.diff_patch("a\nb\nc\n", "a\nB\nc\n")
    expect(#patch).to_be(1)
    expect(patch[1].oldStart).to_be(2)
    expect(table.concat(patch[1].lines, ",")).to_be("-b,+B")
    expect(#hunks.diff_patch("same\n", "same\n")).to_be(0)
  end)

  it("makes a path absolute against a directory unless it already is", function()
    expect(hunks.absolute("./x.lua", "/proj/")).to_be("/proj/x.lua")
    expect(hunks.absolute("/abs/x.lua", "/proj")).to_be("/abs/x.lua")
    expect(hunks.absolute("D:\\x.lua", "/proj")).to_be("D:\\x.lua")
    expect(hunks.absolute("", "/proj")).to_be_nil()
  end)

  it("reads Claude's words, a CLI's own flags and subcommands", function()
    local args = base.parse_args({ "--resume=abc", "--fork-session", "--model", "m" })
    expect(args.target).to_be("abc")
    expect(args.fork).to_be_true()
    expect(table.concat(args.rest, " ")).to_be("--model m")
    local own = base.parse_args({ "--conversation", "id1", "-x" }, { flags = { "--conversation" } })
    expect(own.target).to_be("id1")
    local sub = base.parse_args({ "fork", "T1", "--x" }, {
      subcommand_id = function(id)
        return id == "T1"
      end,
    })
    expect(sub.target).to_be("T1")
    expect(sub.fork).to_be_true()
    -- A subcommand counts only as the first word, and only for an id it accepts.
    local later = base.parse_args({ "--x", "resume", "T1" }, {
      subcommand_id = function()
        return true
      end,
    })
    expect(later.target).to_be_nil()
  end)

  it("merges launch environments in order, skipping missing ones", function()
    local env = base.env({ A = "1", B = "1" }, nil, { B = "2" })
    expect(env.A).to_be("1")
    expect(env.B).to_be("2")
  end)
end)
