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
end)
