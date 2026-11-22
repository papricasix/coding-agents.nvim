---Codex rollouts exposed as Claude-shaped transcripts at codex://<id>.jsonl.
---Only complete JSONL records are consumed; subsequent reads fold the new tail.
local base = require("coding_agents.agents.store_base")
local legacy = require("coding_agents.codex.legacy")
local tools = require("coding_agents.codex.tools")
local M = { PREFIX = "codex://" }
local stores, locations, children, titles = {}, {}, {}, {}
local scanned_at, index_stamp = nil, nil

--- Calls the live bridge heard start that the rollout has not recorded: a
--- rollout writes an item only once it completes. Per thread, oldest first:
--- `{ order = { call id… }, by_id = { [call id] = { id, name, input, ts } } }`.
--- Kept outside the store so a rebuilt store writes them again.
local running = {}

local function rollouts()
  return require("coding_agents.codex.rollouts")
end

M._io = {
  files = function()
    return rollouts().paths(require("coding_agents.codex").home())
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
  -- The processes that have a file open (`lsof -t`); none where it cannot be
  -- asked.
  holders = function(path)
    if vim.fn.executable("lsof") ~= 1 then
      return {}
    end
    local ok, out = pcall(vim.fn.system, { "lsof", "-t", "--", path })
    local pids = {}
    if ok and vim.v.shell_error == 0 then
      for pid in (out or ""):gmatch("%d+") do
        pids[#pids + 1] = tonumber(pid)
      end
    end
    return pids
  end,
  parent = function(pid)
    local ok, out = pcall(vim.fn.system, { "ps", "-o", "ppid=", "-p", tostring(pid) })
    return ok and vim.v.shell_error == 0 and tonumber((out or ""):match("%d+")) or nil
  end,
}

---Whether a process other than this Neovim's Codex server has `path` open: a
---Codex running elsewhere that loaded the thread (the server that loaded a
---thread keeps its rollout open; a TUI never does). The server counts with
---its descendants, since npm's `codex` is a Node wrapper around the binary.
---@param path string
---@return boolean
local function held_elsewhere(path)
  local holders = M._io.holders and M._io.holders(path) or {}
  if #holders == 0 then
    return false
  end
  local ok, server = pcall(require, "coding_agents.codex.server")
  local own = ok and server.pid() or nil
  for _, pid in ipairs(holders) do
    local ours, at, depth = false, pid, 0
    while own and at and at > 1 and depth < 8 do
      if at == own then
        ours = true
        break
      end
      at, depth = M._io.parent and M._io.parent(at) or nil, depth + 1
    end
    if not ours then
      return true
    end
  end
  return false
end

-- A compressed rollout (`.jsonl.zst`) is read as its decompressed text, its
-- size that text's, so the incremental fold below reads it like any other;
-- without `zstd` compressed rollouts are left out of the listing.

---@param path string
---@return table|nil
local function rollout_stat(path)
  local st = M._io.stat(path)
  if st and rollouts().is_compressed(path) then
    local text = rollouts().text(path)
    if not text then
      return nil
    end
    st = { size = #text, mtime = st.mtime, nsec = st.nsec, ino = st.ino }
  end
  return st
end

---@param path string
---@param offset integer|nil
---@return string|nil
local function rollout_read(path, offset)
  if rollouts().is_compressed(path) then
    local text = rollouts().text(path)
    return text and text:sub((offset or 0) + 1)
  end
  return M._io.read(path, offset)
end

---@param path string
---@return string|nil
local function rollout_head(path)
  if rollouts().is_compressed(path) then
    local text = rollouts().text(path)
    return text and text:match("^[^\n]*")
  end
  return M._io.head(path)
end

---Every rollout the store can read.
---@return string[]
local function rollout_files()
  local all = M._io.files() or {}
  if rollouts().can_decompress() then
    return all
  end
  local plain = {}
  for _, path in ipairs(all) do
    if not rollouts().is_compressed(path) then
      plain[#plain + 1] = path
    end
  end
  return plain
end

local decode, stamp = base.decode, base.stamp
local write, message = base.write, base.message

local function root_of(id)
  return base.root_of(locations, id)
end

local function spawn_meta(meta)
  local source = type(meta.source) == "table" and meta.source or {}
  local subagent = type(source.subagent) == "table" and source.subagent or {}
  return type(subagent.thread_spawn) == "table" and subagent.thread_spawn or {}, subagent
end

-- Title-generation (`thread_title`: `ephemeral = true`, announced on
-- `thread/started`, never resumable) and approval-review (`guardian_review`)
-- threads are Codex internals, never shown in the agents view.
local function internal(meta)
  local _, subagent = spawn_meta(meta)
  return meta.thread_source == "thread_title" or meta.thread_source == "guardian_review" or subagent.other == "guardian"
end

local function epoch(timestamp)
  return require("coding_agents.agents.transcript")._iso_to_epoch_precise(timestamp)
end

local function scan(force)
  local now = M._io.now()
  if not base.due(scanned_at, now, force) then
    return
  end
  scanned_at = now
  local found = {}
  for _, path in ipairs(rollout_files()) do
    local st = rollout_stat(path)
    if st then
      local id = path:match("%-([%x]+%-%x+%-7%x+%-%x+%-%x+)[_.]")
      local known = id and locations[id]
      local meta = known and known.path == path and known.meta
      if not meta then
        local record = decode(rollout_head(path))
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
  local index = require("coding_agents.codex").home() .. "/session_index.jsonl"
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
  base.task_notification(store, store.id, status, timestamp, "Codex", duration)
end

---@param thread string
---@param call_id string
local function forget_running(thread, call_id)
  local queue = running[thread]
  if not queue or not queue.by_id[call_id] then
    return
  end
  queue.by_id[call_id] = nil
  for index, id in ipairs(queue.order) do
    if id == call_id then
      table.remove(queue.order, index)
      break
    end
  end
  if #queue.order == 0 then
    running[thread] = nil
  end
end

---Write the calls still running that this store has no line for yet.
---@param store table
local function write_running(store)
  local queue = running[store.id]
  for _, id in ipairs(queue and queue.order or {}) do
    local call = queue.by_id[id]
    if not store.started[id] then
      store.started[id] = true
      message(store, "assistant", { { type = "tool_use", id = id, name = call.name, input = call.input } }, call.ts)
    end
  end
end

local function fold(store, record)
  local payload = record.payload or {}
  store.records = store.records + 1
  if record.type == "session_meta" then
    store.paginated = payload.history_mode == "paginated" or (payload.history_mode == nil and record.ordinal ~= nil)
    return
  end
  if record.type == "event_msg" and payload.type == "turn_aborted" then
    -- The marker closes every call still open, the running ones included.
    running[store.id] = nil
    message(store, "user", require("coding_agents.agents.transcript").INTERRUPT_MARKER .. "]", record.timestamp)
    if store.is_child then
      task_ended(store, payload, record.timestamp, "cancelled")
    end
    return
  end
  if record.type == "event_msg" and payload.type == "token_count" then
    -- What the latest request cost, as Claude's `usage` on an assistant line
    -- of its own: a subagent's running count is its newest turn's. Codex's
    -- `input_tokens` include the cached ones, so they are taken out of it.
    local info = type(payload.info) == "table" and payload.info or {}
    local last = type(info.last_token_usage) == "table" and info.last_token_usage or nil
    if last then
      local cached = tonumber(last.cached_input_tokens) or 0
      local written = tonumber(last.cache_write_input_tokens) or 0
      write(store, {
        type = "assistant",
        timestamp = record.timestamp,
        message = {
          role = "assistant",
          content = {},
          usage = {
            input_tokens = math.max(0, (tonumber(last.input_tokens) or 0) - cached - written),
            cache_read_input_tokens = cached,
            cache_creation_input_tokens = written,
            output_tokens = tonumber(last.output_tokens) or 0,
          },
        },
      })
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
      base.task_notification(store, id, "completed", ts, "Codex")
    end
  else
    for _, call in ipairs(tools.calls(item, store.cwd)) do
      if call.name == "Task" then
        note_child(store, item, call.id, ts)
      end
      forget_running(store.id, call.id)
      -- A call written when it started has its line already; only its result
      -- is new.
      if not store.started[call.id] then
        message(store, "assistant", { { type = "tool_use", id = call.id, name = call.name, input = call.input } }, ts)
      end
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
    local path = require("coding_agents.codex").rollout_path(id)
    local record = path and decode(rollout_head(path))
    if record and record.payload and not internal(record.payload) then
      local meta = record.payload
      local spawn = spawn_meta(meta)
      loc = { path = path, cwd = meta.cwd, meta = meta, parent = meta.parent_thread_id or spawn.parent_thread_id }
      locations[id] = loc
    end
  end
  local st = loc and rollout_stat(loc.path)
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
      started = {},
      records = 0,
      legacy = {},
      gen = store and store.gen + 1 or 1,
      ino = st.ino,
    }
    stores[id] = store
    children[id] = nil
  end
  if st.size > store.offset then
    local text = rollout_read(loc.path, store.offset) or ""
    local complete = text:match("^(.*\n)") or ""
    for line in complete:gmatch("([^\n]+)\n") do
      local record = decode(line)
      if record then
        fold(store, record)
      end
    end
    store.offset = store.offset + #complete
  end
  -- After everything the rollout holds, which completed before these started.
  write_running(store)
  if titles[id] and titles[id] ~= store.title then
    store.title = titles[id]
    write(store, { type = "ai-title", aiTitle = store.title, sessionId = id })
  end
  store.st = st
  if cb then
    cb()
  end
end

-- `is_path`, `path`, `child_path`, `id_of`, `content`, `stat`, the reads,
-- `cwd_of`, `scandir`, `list`, `list_all`.
base.install(M, {
  id_class = "[%x%-]",
  state = function()
    return stores, locations, children
  end,
  scan = scan,
  describe_child = function(meta, id, loc)
    local spawn = spawn_meta(loc.meta)
    meta.agentType = spawn.agent_role or loc.meta.agent_role or meta.agentType or "Codex"
    meta.description = meta.description
      or spawn.agent_path
      or loc.meta.agent_path
      or spawn.agent_nickname
      or loc.meta.agent_nickname
      or titles[id]
      or ("Codex " .. id:sub(-8))
    meta.started = meta.started or epoch(loc.meta.timestamp)
  end,
})

function M.outdated(path)
  local id = M.id_of(path)
  local store, loc = stores[id], locations[id]
  if not store or not loc or stamp(store.st) ~= stamp(rollout_stat(loc.path)) then
    return true
  end
  scan()
  if titles[id] and titles[id] ~= store.title then
    return true
  end
  for _, call_id in ipairs(running[id] and running[id].order or {}) do
    if not store.started[call_id] then
      return true
    end
  end
  return false
end

---A call the live bridge heard start (`item/started`): shown running until the
---rollout records the completed item, which adds only its result.
---@param thread string
---@param call { id: string, name: string, input: table }
---@param started_ms number|nil When it started, epoch milliseconds.
function M.note_started(thread, call, started_ms)
  if type(thread) ~= "string" or type(call) ~= "table" or type(call.id) ~= "string" then
    return
  end
  local queue = running[thread] or { order = {}, by_id = {} }
  if queue.by_id[call.id] then
    return
  end
  local ms = type(started_ms) == "number" and started_ms or (M._io.now() * 1000)
  queue.by_id[call.id] = {
    name = call.name,
    input = call.input,
    ts = os.date("!%Y-%m-%dT%H:%M:%S", math.floor(ms / 1000)) .. string.format(".%03dZ", math.floor(ms % 1000)),
  }
  queue.order[#queue.order + 1] = call.id
  running[thread] = queue
end

---The bridge heard the call complete: the rollout has (or will have) both its
---lines, so it need not be written as started any more.
---@param thread string
---@param call_id string
function M.note_finished(thread, call_id)
  forget_running(thread, call_id)
end

---A turn ended: nothing it started is still running.
---@param thread string
function M.note_turn_ended(thread)
  running[thread] = nil
end
function M.delete(path)
  local id = M.id_of(path)
  if not id then
    return false, "not a Codex thread"
  end
  local ok_bridge, bridge = pcall(require, "coding_agents.codex.bridge")
  local ok_reg, registry = pcall(require, "coding_agents.agents.registry")
  if (ok_bridge and bridge.get(id)) or (ok_reg and registry.is_live(id)) then
    return false, "cannot delete an active Codex thread; close it first"
  end
  scan()
  local loc = locations[id]
  if loc and held_elsewhere(loc.path) then
    return false, "cannot delete a Codex thread that is open in a running Codex; close it first"
  end
  local err = require("coding_agents.codex.server").request_sync("thread/delete", { threadId = id })
  if err then
    return false, err
  end
  stores[id], locations[id], children[id], scanned_at = nil, nil, nil, nil
  return true
end
function M._reset()
  stores, locations, children, titles, running = {}, {}, {}, {}, {}
  scanned_at, index_stamp = nil, nil
end
return M
