---Codex rollouts exposed as Claude-shaped transcripts at codex://<id>.jsonl.
---Only complete JSONL records are consumed; subsequent reads fold the new tail.
local legacy = require("claude_agents.codex.legacy")
local tools = require("claude_agents.codex.tools")
local M = { PREFIX = "codex://" }
local stores, locations, children, titles = {}, {}, {}, {}
local scanned_at, index_stamp = nil, nil

M._io = {
  files = function()
    return vim.fn.glob(require("claude_agents.codex").home() .. "/sessions/*/*/*/rollout-*.jsonl", true, true)
  end,
  stat = function(path)
    local st = (vim.uv or vim.loop).fs_stat(path)
    return st and { size = st.size, mtime = st.mtime.sec, nsec = st.mtime.nsec, ino = st.ino } or nil
  end,
  read = function(path, offset)
    local file = io.open(path, "rb")
    if not file then
      return nil
    end
    file:seek("set", offset or 0)
    local text = file:read("*a")
    file:close()
    return text
  end,
  head = function(path)
    local file = io.open(path, "rb")
    if not file then
      return nil
    end
    local line = file:read("*l")
    file:close()
    return line
  end,
  now = os.time,
}

local function decode(text)
  if type(text) ~= "string" then
    return nil
  end
  local ok, value = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  return ok and type(value) == "table" and value or nil
end

function M.is_path(path)
  return type(path) == "string" and path:sub(1, #M.PREFIX) == M.PREFIX
end
function M.path(id)
  return M.PREFIX .. id .. ".jsonl"
end
function M.child_path(root, id)
  return M.PREFIX .. root .. "/subagents/agent-" .. id .. ".jsonl"
end
function M.id_of(path)
  if not M.is_path(path) then
    return nil
  end
  return path:match("/subagents/agent%-([%x%-]+)%.jsonl$") or path:match("^codex://([%x%-]+)%.jsonl$")
end

local function stamp(st)
  return st and table.concat({ st.size, st.mtime, st.nsec or 0, st.ino or 0 }, ":") or ""
end

local function root_of(id)
  local seen = {}
  while locations[id] and locations[id].parent and not seen[id] do
    seen[id] = true
    id = locations[id].parent
  end
  return id
end

local function spawn_meta(meta)
  local source = type(meta.source) == "table" and meta.source or {}
  local subagent = type(source.subagent) == "table" and source.subagent or {}
  return type(subagent.thread_spawn) == "table" and subagent.thread_spawn or {}, subagent
end

local function internal(meta)
  local _, subagent = spawn_meta(meta)
  return meta.thread_source == "thread_title" or meta.thread_source == "guardian_review" or subagent.other == "guardian"
end

local function epoch(timestamp)
  return require("claude_agents.agents.transcript")._iso_to_epoch_precise(timestamp)
end

local function scan(force)
  local now = M._io.now()
  if not force and scanned_at and now - scanned_at < 3 then
    return
  end
  scanned_at = now
  local found = {}
  for _, path in ipairs(M._io.files() or {}) do
    local st = M._io.stat(path)
    if st then
      local id = path:match("%-([%x]+%-%x+%-7%x+%-%x+%-%x+)[_.]")
      local known = id and locations[id]
      local meta = known and known.path == path and known.meta
      if not meta then
        local record = decode(M._io.head(path))
        meta = record and record.type == "session_meta" and record.payload or nil
      end
      if meta and type(meta.id) == "string" and not internal(meta) then
        id = meta.id
        local spawn = spawn_meta(meta)
        local parent = type(meta.parent_thread_id) == "string" and meta.parent_thread_id
          or (type(spawn) == "table" and spawn.parent_thread_id or nil)
        if not found[id] or st.mtime >= found[id].st.mtime then
          found[id] = { path = path, meta = meta, cwd = meta.cwd, parent = parent, st = st }
        end
      end
    end
  end
  locations = found
  local index = require("claude_agents.codex").home() .. "/session_index.jsonl"
  local current = stamp(M._io.stat(index))
  if current ~= index_stamp then
    index_stamp, titles = current, {}
    for line in (M._io.read(index, 0) or ""):gmatch("([^\n]+)\n") do
      local row = decode(line)
      if row and type(row.id) == "string" and type(row.thread_name) == "string" then
        titles[row.id] = row.thread_name
      end
    end
  end
end

local function write(store, record)
  record.cwd = store.cwd
  store.parts[#store.parts + 1] = vim.json.encode(record) .. "\n"
  store.content = nil
end

local function message(store, role, content, ts, extra)
  local record = { type = role, timestamp = ts, message = { role = role, content = content } }
  for key, value in pairs(extra or {}) do
    record[key] = value
  end
  write(store, record)
end

local function note_child(store, item, call_id, timestamp)
  local id = item.agentThreadId or (item.receiverThreadIds or {})[1]
  if type(id) ~= "string" then
    return
  end
  local root = root_of(store.id)
  children[root] = children[root] or {}
  local meta = children[root][id] or { agentType = "Codex", requestShape = "background" }
  children[root][id] = meta
  meta.description = item.agentPath or item.prompt or meta.description
  meta.toolUseId = meta.toolUseId or call_id
  meta.parentAgentId = store.id ~= root and store.id or nil
  meta.started = meta.started or (type(item.startedAtMs) == "number" and item.startedAtMs / 1000) or epoch(timestamp)
end

---A child's own turn end is available even when the parent kept no notification.
local function task_ended(store, payload, timestamp, status)
  local duration = tonumber(payload.duration_ms)
  if not duration and store.turn_started and store.turn_started > 0 then
    local finished = epoch(timestamp)
    if finished > 0 then
      duration = math.max(0, (finished - store.turn_started) * 1000)
    end
  end
  write(store, {
    type = "queue-operation",
    operation = "enqueue",
    timestamp = timestamp,
    content = "<task-notification><task-id>"
      .. store.id
      .. "</task-id><status>"
      .. status
      .. "</status><summary>Codex subagent "
      .. status
      .. "</summary>"
      .. (duration and ("<usage><duration_ms>" .. math.floor(duration) .. "</duration_ms></usage>") or "")
      .. "</task-notification>",
  })
end

local function fold(store, record)
  local payload = record.payload or {}
  store.records = store.records + 1
  if record.type == "session_meta" then
    store.paginated = payload.history_mode == "paginated" or (payload.history_mode == nil and record.ordinal ~= nil)
    return
  end
  if record.type == "event_msg" and payload.type == "turn_aborted" then
    message(store, "user", require("claude_agents.agents.transcript").INTERRUPT_MARKER .. "]", record.timestamp)
    if store.is_child then
      task_ended(store, payload, record.timestamp, "cancelled")
    end
    return
  end
  if store.is_child and record.type == "event_msg" then
    if payload.type == "task_started" or payload.type == "turn_started" then
      store.turn_started = tonumber(payload.started_at) or epoch(record.timestamp)
      -- The shared Tasks fold already uses coordinator timestamps to time a
      -- resumed run. A system marker records the turn without inventing a prompt.
      write(store, {
        type = "system",
        subtype = "task_started",
        timestamp = record.timestamp,
        origin = { kind = "coordinator" },
      })
    elseif payload.type == "task_complete" or payload.type == "turn_complete" then
      task_ended(store, payload, record.timestamp, "completed")
      return
    end
  end
  local raw
  if record.type == "event_msg" and payload.type == "item_completed" then
    raw = payload.item
    store.paginated = true
  elseif not store.paginated then
    raw = legacy.item(record, store.legacy)
  end
  if type(raw) ~= "table" then
    return
  end
  local item = tools.normalize(raw)
  local key = (payload.turn_id or "") .. ":" .. (item.id or ("record-" .. store.records))
  if store.seen[key] then
    return
  end
  store.seen[key] = true
  item.id = key
  local ts = record.timestamp
  if item.type == "userMessage" then
    local content = {}
    for _, part in ipairs(item.content or {}) do
      if type(part.text) == "string" then
        content[#content + 1] = { type = "text", text = part.text }
      end
    end
    -- The user said this: a flag waiting for a reply settles on it, as on any
    -- prompt Claude Code records.
    message(store, "user", content, ts, { uuid = key, parentUuid = store.parent, origin = { kind = "human" } })
    store.parent = key
  elseif item.type == "agentMessage" then
    message(store, "assistant", { { type = "text", text = item.text or "" } }, ts)
  elseif item.type == "reasoning" then
    message(store, "assistant", { { type = "thinking", thinking = table.concat(item.summary or {}, "\n") } }, ts)
  elseif item.type == "subAgentActivity" and item.kind == "completed" then
    local id = item.agentThreadId
    if type(id) == "string" then
      write(store, {
        type = "queue-operation",
        operation = "enqueue",
        timestamp = ts,
        content = "<task-notification><task-id>"
          .. id
          .. "</task-id><status>completed</status><summary>Codex subagent completed</summary></task-notification>",
      })
    end
  else
    for _, call in ipairs(tools.calls(item, store.cwd)) do
      if call.name == "Task" then
        note_child(store, item, call.id, ts)
      end
      message(store, "assistant", { { type = "tool_use", id = call.id, name = call.name, input = call.input } }, ts)
      message(store, "user", {
        {
          type = "tool_result",
          tool_use_id = call.id,
          content = type(call.result) == "string" and call.result or "",
          is_error = call.failed,
        },
      }, ts, { toolUseResult = call.result, toolDenialKind = call.denied and "user-rejected" or nil })
    end
  end
end

function M.refresh(id, cb)
  scan()
  local loc = locations[id]
  if not loc then
    local path = require("claude_agents.codex").rollout_path(id)
    local record = path and decode(M._io.head(path))
    if record and record.payload and not internal(record.payload) then
      local meta = record.payload
      local spawn = spawn_meta(meta)
      loc = { path = path, cwd = meta.cwd, meta = meta, parent = meta.parent_thread_id or spawn.parent_thread_id }
      locations[id] = loc
    end
  end
  local st = loc and M._io.stat(loc.path)
  if not st then
    if cb then
      cb()
    end
    return
  end
  local store = stores[id]
  if not store or store.path ~= loc.path or st.size < store.offset or store.ino ~= st.ino then
    store = {
      id = id,
      cwd = loc.cwd,
      is_child = loc.parent ~= nil,
      path = loc.path,
      offset = 0,
      parts = {},
      seen = {},
      records = 0,
      legacy = {},
      gen = store and store.gen + 1 or 1,
      ino = st.ino,
    }
    stores[id] = store
    children[id] = nil
  end
  if st.size > store.offset then
    local text = M._io.read(loc.path, store.offset) or ""
    local complete = text:match("^(.*\n)") or ""
    for line in complete:gmatch("([^\n]+)\n") do
      local record = decode(line)
      if record then
        fold(store, record)
      end
    end
    store.offset = store.offset + #complete
  end
  if titles[id] and titles[id] ~= store.title then
    store.title = titles[id]
    write(store, { type = "ai-title", aiTitle = store.title, sessionId = id })
  end
  store.st = st
  if cb then
    cb()
  end
end

local function meta_at(path)
  local root, id = path:match("^codex://([%x%-]+)/subagents/agent%-([%x%-]+)%.meta%.json$")
  local meta = root and children[root] and children[root][id]
  return meta and vim.json.encode(meta) or nil, meta
end
function M.content(path)
  local meta = meta_at(path)
  if meta then
    return meta
  end
  local id = M.id_of(path)
  if not id then
    return ""
  end
  M.refresh(id)
  local store = stores[id]
  if not store then
    return ""
  end
  store.content = store.content or table.concat(store.parts)
  return store.content
end
function M.stat(path)
  local json, meta = meta_at(path)
  if meta then
    return { size = #json, mtime = meta.started or 0, ino = 1 }
  end
  local content = M.content(path)
  local store = stores[M.id_of(path)]
  if not store and not meta_at(path) then
    return nil
  end
  return { size = #content, mtime = store and store.st.mtime or 0, ino = store and store.gen or 1 }
end
function M.read(path, offset, len, cb)
  cb(M.content(path):sub(offset + 1, offset + len), nil)
end
function M.read_sync(path, len)
  return M.content(path):sub(1, len)
end
function M.read_tail_sync(path, len)
  local text = M.content(path)
  return text:sub(math.max(1, #text - len + 1))
end
function M.outdated(path)
  local id = M.id_of(path)
  local store, loc = stores[id], locations[id]
  return not store or not loc or stamp(store.st) ~= stamp(M._io.stat(loc.path))
end
function M.cwd_of(path)
  scan()
  local loc = locations[M.id_of(path)]
  return loc and loc.cwd
end
function M.scandir(dir)
  local root = dir:match("^codex://([%x%-]+)/subagents$")
  if not root then
    return nil
  end
  M.refresh(root)
  children[root] = children[root] or {}
  for id, loc in pairs(locations) do
    if loc.parent and root_of(id) == root then
      local spawn = spawn_meta(loc.meta)
      local meta = children[root][id] or { requestShape = "background" }
      children[root][id] = meta
      meta.agentType = spawn.agent_role or loc.meta.agent_role or meta.agentType or "Codex"
      meta.description = meta.description
        or spawn.agent_path
        or loc.meta.agent_path
        or spawn.agent_nickname
        or loc.meta.agent_nickname
        or titles[id]
        or ("Codex " .. id:sub(-8))
      meta.parentAgentId = loc.parent ~= root and loc.parent or nil
      meta.started = meta.started or epoch(loc.meta.timestamp)
    end
  end
  local names = {}
  for id in pairs(children[root]) do
    names[#names + 1] = "agent-" .. id .. ".jsonl"
    names[#names + 1] = "agent-" .. id .. ".meta.json"
  end
  table.sort(names)
  return names
end
function M.list(cwd)
  scan()
  local rows = {}
  local canonical = require("claude_agents.utils").realpath
  for id, loc in pairs(locations) do
    if not loc.parent and (not cwd or canonical(cwd) == canonical(loc.cwd)) then
      local known = stores[id]
      local st = { size = known and #table.concat(known.parts) or 0, mtime = loc.st.mtime }
      if st then
        rows[#rows + 1] = { id = id, path = M.path(id), size = st.size, mtime = st.mtime, dir = loc.cwd }
      end
    end
  end
  table.sort(rows, function(a, b)
    return a.mtime > b.mtime
  end)
  return rows
end
function M.list_all()
  return M.list(nil)
end
function M.delete(path)
  local id = M.id_of(path)
  if not id then
    return false, "not a Codex thread"
  end
  local err = require("claude_agents.codex.server").request_sync("thread/delete", { threadId = id })
  if err then
    return false, err
  end
  stores[id], locations[id], children[id], scanned_at = nil, nil, nil, nil
  return true
end
function M._reset()
  stores, locations, children, titles = {}, {}, {}, {}
  scanned_at, index_stamp = nil, nil
end
return M
