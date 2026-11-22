-- luacheck: globals expect
require("tests.busted_setup")

-- Where Codex's rollouts are: found by walking its sessions tree, a day's
-- directory read again only when it changed.
describe("Codex rollouts", function()
  local rollouts, tree, stamps, listed_dirs

  local A = "01a1da57-0f6e-75a3-a0af-ac1df41a8799"
  local B = "01a1da5c-3ebc-7ef2-9f22-1e2324c66701"
  local C = "01a1da5c-5d0e-7640-a744-bdbedb08fb3f"

  local function dir(...)
    local out = {}
    for _, name in ipairs({ ... }) do
      out[#out + 1] = { name = name, type = name:match("%.") and "file" or "directory" }
    end
    return out
  end

  before_each(function()
    package.loaded["coding_agents.codex.rollouts"] = nil
    rollouts = require("coding_agents.codex.rollouts")
    tree = {
      ["/h/sessions"] = dir("2026"),
      ["/h/sessions/2026"] = dir("11"),
      ["/h/sessions/2026/11"] = dir("14", "15"),
      ["/h/sessions/2026/11/14"] = dir("rollout-2026-11-14T10-00-00-" .. A .. ".jsonl", "notes.txt"),
      ["/h/sessions/2026/11/15"] = dir("rollout-2026-11-15T10-00-00-" .. B .. ".jsonl.zst"),
      ["/h/archived_sessions"] = dir("rollout-2026-10-01T10-00-00-" .. C .. ".jsonl"),
    }
    stamps = {}
    listed_dirs = {}
    rollouts._io.scandir = function(path)
      listed_dirs[#listed_dirs + 1] = path
      return tree[path]
    end
    rollouts._io.stamp = function(path)
      if tree[path] then
        return stamps[path] or "1"
      end
      for _, entries in pairs(tree) do
        for _, entry in ipairs(entries) do
          if path:sub(-#entry.name) == entry.name then
            return "1"
          end
        end
      end
      return nil
    end
  end)

  after_each(function()
    package.loaded["coding_agents.codex.rollouts"] = nil
  end)

  it("lists plain and compressed rollouts of every day, then the archive", function()
    local paths = rollouts.paths("/h")
    expect(#paths).to_be(3)
    expect(paths[1]).to_be("/h/sessions/2026/11/14/rollout-2026-11-14T10-00-00-" .. A .. ".jsonl")
    expect(paths[2]).to_be("/h/sessions/2026/11/15/rollout-2026-11-15T10-00-00-" .. B .. ".jsonl.zst")
    expect(paths[3]).to_be("/h/archived_sessions/rollout-2026-10-01T10-00-00-" .. C .. ".jsonl")
    expect(rollouts.is_compressed(paths[2])).to_be_true()
    expect(rollouts.find("/h", C)).to_be(paths[3])
  end)

  it("reads a day's directory again only when it changed", function()
    rollouts.paths("/h")
    listed_dirs = {}
    rollouts.paths("/h")
    for _, path in ipairs(listed_dirs) do
      expect(path:match("/1[45]$")).to_be_nil()
    end
    table.insert(
      tree["/h/sessions/2026/11/14"],
      { name = "rollout-2026-11-14T11-00-00-" .. C .. ".jsonl", type = "file" }
    )
    stamps["/h/sessions/2026/11/14"] = "2"
    listed_dirs = {}
    local paths = rollouts.paths("/h")
    expect(#paths).to_be(4)
    expect(table.concat(listed_dirs, ","):find("/h/sessions/2026/11/14", 1, true) ~= nil).to_be_true()
    -- A thread in the sessions tree wins over its archived copy.
    expect(rollouts.find("/h", C):match("^/h/sessions/") ~= nil).to_be_true()
  end)

  it("walks again for a thread it does not know, or whose file is gone", function()
    rollouts.paths("/h")
    expect(rollouts.find("/h", "01a1da5e-7768-7650-939c-dcfdcd0c92c9")).to_be_nil()
    tree["/h/sessions/2026/11/14"] = dir()
    stamps["/h/sessions/2026/11/14"] = "3"
    expect(rollouts.find("/h", A)).to_be_nil()
  end)

  it("names a rollout's thread only for rollout files", function()
    expect(rollouts.id_of_name("rollout-2026-11-14T10-00-00-" .. A .. ".jsonl")).to_be(A)
    expect(rollouts.id_of_name("rollout-2026-11-14T10-00-00-" .. A .. "_01a1.jsonl")).to_be(A)
    expect(rollouts.id_of_name("rollout-2026-11-14T10-00-00-" .. A .. ".jsonl.zst")).to_be(A)
    expect(rollouts.id_of_name("notes-" .. A .. ".jsonl")).to_be_nil()
    expect(rollouts.id_of_name("rollout-2026-11-14T10-00-00-" .. A .. ".json")).to_be_nil()
  end)

  it("decompresses once per change of the file", function()
    local runs = 0
    rollouts._io.decompress = function()
      runs = runs + 1
      return "line\n"
    end
    local path = "/h/sessions/2026/11/15/rollout-2026-11-15T10-00-00-" .. B .. ".jsonl.zst"
    expect(rollouts.text(path)).to_be("line\n")
    expect(rollouts.text(path)).to_be("line\n")
    expect(runs).to_be(1)
  end)
end)
