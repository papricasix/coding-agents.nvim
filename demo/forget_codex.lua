-- Delete the demo project's Codex threads, as render.sh removes its Claude
-- transcripts and forget_opencode.lua its OpenCode sessions: the agents view
-- lists every Codex thread of a directory, so an earlier run's would show, and
-- nothing of the demo stays in the Codex history of whoever records it.
-- Quiet when Codex is not installed. Starts Codex's app-server only when there
-- is a thread to delete (deletion goes through it, which keeps Codex's own
-- index in step), and stops it again.
--
-- Usage: nvim --headless -u NONE -l demo/forget_codex.lua <project-dir>

local repo = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(repo)

local project = arg[1]
-- Like render.sh's forget_transcripts: refuses anything that is not the demo
-- project, so a wrong argument can never widen into someone's own threads.
if type(project) ~= "string" or not project:match("/acme%-shop/?$") then
  io.stderr:write("forget_codex.lua: refusing to forget threads of '" .. tostring(project) .. "'\n")
  os.exit(1)
end

local codex = require("claude_agents.codex")
if not codex.available() then
  return
end

-- A rollout names its thread and directory on its first line. Subagents' threads
-- are asked for too: one the deletion of its root took along answers with an
-- error, which counts for nothing.
local ids = {}
for _, path in ipairs(vim.fn.glob(codex.home() .. "/sessions/*/*/*/rollout-*.jsonl", true, true)) do
  local handle = io.open(path, "r")
  local line = handle and handle:read("*l")
  if handle then
    handle:close()
  end
  local ok, record = pcall(vim.json.decode, line or "", { luanil = { object = true, array = true } })
  local meta = ok and type(record) == "table" and record.type == "session_meta" and record.payload or nil
  if
    type(meta) == "table"
    and type(meta.id) == "string"
    and type(meta.cwd) == "string"
    and meta.cwd:match("/acme%-shop/?$")
  then
    ids[#ids + 1] = meta.id
  end
end
if #ids == 0 then
  return
end

local server = require("claude_agents.codex.server")
local err = server.ensure_sync()
if err then
  io.stderr:write("forget_codex.lua: " .. err .. "\n")
  os.exit(1)
end
local forgotten = 0
for _, id in ipairs(ids) do
  if not server.request_sync("thread/delete", { threadId = id }) then
    forgotten = forgotten + 1
  end
end
server.shutdown()
print("forgot " .. forgotten .. " Codex thread(s) of " .. project)
