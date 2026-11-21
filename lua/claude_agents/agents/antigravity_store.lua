---@brief [[
--- Antigravity conversations exposed as Claude-shaped virtual transcripts at
--- `antigravity://<id>.jsonl` (and subagents at
--- `antigravity://<root>/subagents/agent-<child>.jsonl`).
---
--- Metadata (title, workspace URIs, parent links, mtime) is read read-only from
--- `~/.gemini/antigravity-cli/conversation_summaries.db`; step history is folded
--- incrementally from `brain/<id>/.system_generated/logs/transcript_full.jsonl`
--- (falling back to compact `transcript.jsonl`).
---@brief ]]
---@module 'claude_agents.agents.antigravity_store'

local tools = require("claude_agents.antigravity.tools")

local M = { PREFIX = "antigravity://" }

local stores, locations, children = {}, {}, {}
local scanned_at = nil

local function decode(text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local ok, value = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  return ok and type(value) == "table" and value or nil
end

local function percent_decode(str)
  return (str:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

---Convert a `file://` URI into a local filesystem path (handling both Unix
---`file:///path` and Windows `file:///C:/path` URIs).
---@param uri string|nil
---@return string|nil
local function uri_to_path(uri)
  if type(uri) ~= "string" or uri == "" then
    return nil
  end
  local path = uri:gsub("^file:///([A-Za-z]:)", "%1"):gsub("^file://", "")
  return percent_decode(path)
end

---Parse `workspace_uris` JSON array column into filesystem paths.
---@param raw string|nil
---@return string[]
local function parse_workspaces(raw)
  local list = decode(raw)
  if type(list) ~= "table" then
    return {}
  end
  local out = {}
  for _, uri in ipairs(list) do
    local p = uri_to_path(uri)
    if p and p ~= "" then
      out[#out + 1] = p
    end
  end
  return out
end

---Parse SQLite timestamp `"2026-11-20 23:29:42.77232+00:00"` or ISO-8601 into
---a Unix epoch integer (0 for Go zero time `"0001-01-01..."`).
---@param raw string|nil
---@return integer
local function parse_time(raw)
  if type(raw) ~= "string" or raw == "" or raw:sub(1, 4) == "0001" then
    return 0
  end
  local iso = raw:gsub(" ", "T", 1):gsub("%+00:00$", "Z")
  local ok, ts = pcall(function()
    return require("claude_agents.agents.transcript")._iso_to_epoch_precise(iso)
  end)
  return (ok and type(ts) == "number" and ts > 0) and math.floor(ts) or 0
end

local function epoch(timestamp)
  local ok, ts = pcall(function()
    return require("claude_agents.agents.transcript")._iso_to_epoch_precise(timestamp)
  end)
  return (ok and type(ts) == "number") and ts or 0
end

--- Injectable I/O seam for specs.
M._io = {
  query_summaries = function(db_path)
    if type(db_path) ~= "string" or db_path == "" then
      return {}
    end
    local uv = vim.uv or vim.loop
    if type(uv) ~= "table" or type(uv.fs_stat) ~= "function" or not uv.fs_stat(db_path) then
      return {}
    end
    local sql = "SELECT conversation_id, title, preview, step_count, last_modified_time, "
      .. "workspace_uris, status, agent_name, parent_conversation_id, nesting_depth, "
      .. "last_user_input_time FROM conversation_summaries;"
    local ok, out = pcall(vim.fn.system, {
      "sqlite3",
      "-cmd",
      ".timeout 3000",
      "-cmd",
      "PRAGMA query_only = ON;",
      "-json",
      db_path,
      sql,
    })
    if not ok or vim.v.shell_error ~= 0 or type(out) ~= "string" or out == "" then
      return {}
    end
    return decode(out) or {}
  end,
  delete_db_rows = function(db_path, id)
    local uv = vim.uv or vim.loop
    if type(uv) ~= "table" or type(uv.fs_stat) ~= "function" or not uv.fs_stat(db_path) then
      return true, nil
    end
    local tables_ok, tables_out = pcall(vim.fn.system, {
      "sqlite3",
      "-cmd",
      ".timeout 3000",
      "-cmd",
      "PRAGMA query_only = ON;",
      "-json",
      db_path,
      "SELECT name FROM sqlite_master WHERE type='table' AND name IN "
        .. "('conversation_summaries','conversations_fts','conversation_parents');",
    })
    local present = {}
    if tables_ok and vim.v.shell_error == 0 then
      for _, row in ipairs(decode(tables_out) or {}) do
        if type(row) == "table" and type(row.name) == "string" then
          present[row.name] = true
        end
      end
    else
      present.conversation_summaries = true
    end
    -- Caller validates `id` as a strict hex-and-dash UUID before reaching here.
    local stmts = { "BEGIN IMMEDIATE;" }
    if present.conversation_summaries then
      stmts[#stmts + 1] = "DELETE FROM conversation_summaries WHERE conversation_id = '" .. id .. "';"
    end
    if present.conversations_fts then
      stmts[#stmts + 1] = "DELETE FROM conversations_fts WHERE conversation_id = '" .. id .. "';"
    end
    if present.conversation_parents then
      stmts[#stmts + 1] = "DELETE FROM conversation_parents WHERE conversation_id = '"
        .. id
        .. "' OR parent_id = '"
        .. id
        .. "';"
    end
    stmts[#stmts + 1] = "COMMIT;"
    if #stmts == 2 then
      return true, nil
    end
    local ok, out = pcall(vim.fn.system, {
      "sqlite3",
      "-cmd",
      ".timeout 3000",
      db_path,
      table.concat(stmts, " "),
    })
    if not ok or vim.v.shell_error ~= 0 then
      return false, vim.trim(tostring(out or "sqlite3 delete failed"))
    end
    return true, nil
  end,
  stat = function(path)
    if type(path) ~= "string" or path == "" then
      return nil
    end
    local uv = vim.uv or vim.loop
    if type(uv) ~= "table" or type(uv.fs_stat) ~= "function" then
      return nil
    end
    local ok, st = pcall(uv.fs_stat, path)
    if not ok or not st then
      return nil
    end
    return {
      size = st.size,
      mtime = type(st.mtime) == "table" and st.mtime.sec or st.mtime,
      nsec = type(st.mtime) == "table" and st.mtime.nsec or 0,
      ino = st.ino,
    }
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
  remove = function(path)
    return vim.fn.delete(path, "rf") == 0
  end,
  -- Whether a process has `path` open. The CLI keeps a conversation's
  -- `presence/<id>.lock` open for as long as it has the conversation loaded and
  -- leaves the file behind when it exits (1.5.13), so the file alone says
  -- nothing. Asked of `lsof`; without it nothing is known and the answer is no.
  held_open = function(path)
    local uv = vim.uv or vim.loop
    if vim.fn.executable("lsof") ~= 1 or not uv.fs_stat(path) then
      return false
    end
    local ok, out = pcall(vim.fn.system, { "lsof", "-t", "--", path })
    return ok and vim.v.shell_error == 0 and vim.trim(out or "") ~= ""
  end,
  now = os.time,
}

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
  return path:match("/subagents/agent%-([%w_%-]+)%.jsonl$") or path:match("^antigravity://([%w_%-]+)%.jsonl$")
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

---Resolve the transcript file on disk for `id` using `M._io.stat`.
---@param id string
---@return string|nil path
---@return table|nil st
---@return boolean compact
local function resolve_transcript(id)
  local agy = require("claude_agents.antigravity")
  local logs = agy.brain_dir(id) .. "/.system_generated/logs"
  local full = logs .. "/transcript_full.jsonl"
  local st_full = M._io.stat(full)
  if st_full then
    return full, st_full, false
  end
  local compact = logs .. "/transcript.jsonl"
  local st_compact = M._io.stat(compact)
  if st_compact then
    return compact, st_compact, true
  end
  return nil, nil, false
end

local function scan(force)
  local now = M._io.now()
  if not force and scanned_at and now - scanned_at < 3 then
    return
  end
  scanned_at = now
  local agy = require("claude_agents.antigravity")
  local rows = M._io.query_summaries(agy.summaries_db_path()) or {}
  local found = {}
  for _, row in ipairs(rows) do
    local id = row.conversation_id
    if type(id) == "string" and agy.is_uuid(id) then
      local workspaces = parse_workspaces(row.workspace_uris)
      local parent = (type(row.parent_conversation_id) == "string" and row.parent_conversation_id ~= "")
          and row.parent_conversation_id
        or nil
      local tf_path, tf_st, compact = resolve_transcript(id)
      local mtime = parse_time(row.last_modified_time)
      if mtime == 0 then
        mtime = parse_time(row.last_user_input_time)
      end
      if mtime == 0 and tf_st then
        mtime = tf_st.mtime or 0
      end
      found[id] = {
        id = id,
        path = tf_path,
        compact = compact,
        st = tf_st,
        cwd = workspaces[1],
        workspaces = workspaces,
        title = (type(row.title) == "string" and row.title ~= "") and row.title or nil,
        preview = (type(row.preview) == "string" and row.preview ~= "") and row.preview or nil,
        status = row.status,
        agent_name = (type(row.agent_name) == "string" and row.agent_name ~= "") and row.agent_name or nil,
        parent = parent,
        step_count = tonumber(row.step_count) or 0,
        mtime = mtime,
      }
      agy.remember_id(id)
    end
  end
  locations = found
end

local function write_rec(store, record)
  record.cwd = store.cwd
  store.parts[#store.parts + 1] = vim.json.encode(record) .. "\n"
  store.content = nil
end

local function emit_message(store, role, content, ts, extra)
  local record = { type = role, timestamp = ts, message = { role = role, content = content } }
  for key, value in pairs(extra or {}) do
    record[key] = value
  end
  write_rec(store, record)
end

local function emit_task_notification(store, task_id, status, timestamp, duration_ms)
  write_rec(store, {
    type = "queue-operation",
    operation = "enqueue",
    timestamp = timestamp,
    content = "<task-notification><task-id>"
      .. task_id
      .. "</task-id><status>"
      .. status
      .. "</status><summary>Antigravity subagent "
      .. status
      .. "</summary>"
      .. (duration_ms and ("<usage><duration_ms>" .. math.floor(duration_ms) .. "</duration_ms></usage>") or "")
      .. "</task-notification>",
  })
end

local function is_known_child(id)
  for _, group in pairs(children) do
    if group[id] ~= nil then
      return true
    end
  end
  return false
end

local function note_ts(store, ts)
  local value = epoch(ts)
  if value > 0 and value >= (store.last_ts or 0) then
    store.last_ts = value
    store.last_ts_iso = ts
  end
  return value
end

---Parse an Antigravity `[Message]` envelope inside a `SYSTEM_MESSAGE` step.
---@param content string|nil
---@return { timestamp: string|nil, sender: string, content: string }|nil
local function parse_system_message(content)
  if type(content) ~= "string" then
    return nil
  end
  local body = content:match("<SYSTEM_MESSAGE>%s*\n(.-)\n?</SYSTEM_MESSAGE>%s*$")
  if not body then
    return nil
  end
  local msg_ts, sender, text =
    body:match("^%[Message%]%s+timestamp=(%S+)%s+sender=(%S+)%s+priority=%S+%s+content=(.*)$")
  if not sender then
    sender = body:match("^%[Message%][^\n]-sender=(%S+)")
    msg_ts = body:match("^%[Message%][^\n]-timestamp=(%S+)")
    text = body:match("^%[Message%][^\n]-content=(.*)$")
  end
  if not sender then
    return nil
  end
  return { timestamp = msg_ts, sender = sender, content = text or "" }
end

local function note_child(store, child_id, call_id, input, timestamp)
  if type(child_id) ~= "string" or child_id == "" then
    return
  end
  local root = root_of(store.id)
  children[root] = children[root] or {}
  local meta = children[root][child_id] or { requestShape = "background" }
  children[root][child_id] = meta
  meta.agentType = input.subagent_type or meta.agentType or "Antigravity"
  meta.description = input.description or meta.description or ("Antigravity " .. child_id:sub(1, 8))
  meta.toolUseId = meta.toolUseId or call_id
  meta.parentAgentId = store.id ~= root and store.id or nil
  local started = epoch(timestamp)
  if started > 0 and (not meta.started or meta.started <= 0) then
    meta.started = started
  end
  require("claude_agents.antigravity").remember_id(child_id)
end

---Close the calls that will get no result: the turn they belong to is over.
---
---A call cancelled at its permission prompt or while it ran leaves no result
---step, and the CLI writes nothing else about it (1.5.13). The fold closes a
---conversation's outstanding calls at Claude's interrupt marker, so one is
---written in its place.
---It carries the time of the newest call it closes: the turn it ends is the one
---that made the call, never one begun since.
---@param store table
local function close_pending(store)
  local newest, at
  for step_index, pending in pairs(store.pending_by_step) do
    if not newest or step_index > newest then
      newest, at = step_index, pending.ts
    end
  end
  if not newest then
    return
  end
  store.pending_by_step = {}
  local marker = require("claude_agents.agents.transcript").INTERRUPT_MARKER .. "]"
  emit_message(store, "user", { { type = "text", text = marker } }, at)
end

local function fold(store, step)
  local ts = step.created_at
  local idx = tonumber(step.step_index) or store.records
  store.records = store.records + 1

  if idx > (store.last_step or -1) then
    store.last_step = idx
  end

  if step.type == "USER_INPUT" then
    close_pending(store)
    local prompt = tools.strip_user_request(step.content)
    local key = "user-" .. tostring(idx)
    emit_message(store, "user", { { type = "text", text = prompt } }, ts, {
      uuid = key,
      parentUuid = store.parent,
      origin = { kind = "human" },
    })
    store.parent = key
    local t = note_ts(store, ts)
    if t > 0 then
      store.turn_started = t
      store.started_ts = store.started_ts or t
    end
    store.turn_has_response = false
    store.last_has_tools = false
    store.last_error = false
  elseif step.type == "SYSTEM_MESSAGE" then
    local msg = parse_system_message(step.content)
    if not msg then
      return
    end
    if msg.sender == "system" then
      local idle_child = msg.content:match("^Subagent ([%x%-]+) has gone idle")
      if idle_child then
        local note_iso = (epoch(ts) >= epoch(msg.timestamp)) and ts or msg.timestamp
        emit_task_notification(store, idle_child, "completed", note_iso, nil)
      end
    elseif store.is_child then
      close_pending(store)
      emit_message(store, "user", { { type = "text", text = msg.content } }, ts, {
        origin = { kind = "coordinator" },
      })
      local t = note_ts(store, ts)
      if t > 0 then
        store.turn_started = t
        store.started_ts = store.started_ts or t
      end
      store.turn_has_response = false
      store.last_has_tools = false
      store.last_error = false
    end
  elseif step.type == "PLANNER_RESPONSE" then
    local blocks = {}
    if type(step.thinking) == "string" and step.thinking ~= "" then
      blocks[#blocks + 1] = { type = "thinking", thinking = step.thinking }
    end
    if type(step.content) == "string" and step.content ~= "" then
      blocks[#blocks + 1] = { type = "text", text = step.content }
    end
    local tcs = type(step.tool_calls) == "table" and step.tool_calls or {}
    for tc_idx, tc in ipairs(tcs) do
      local call_step_idx = idx + tc_idx
      local call_id = "step-" .. tostring(call_step_idx)
      local norm = tools.call(tc.name, tc.args, store.cwd, { compact = store.compact })
      blocks[#blocks + 1] = { type = "tool_use", id = call_id, name = norm.name, input = norm.input }
      store.pending_by_step[call_step_idx] = { id = call_id, norm = norm, ts = ts }
    end
    if #blocks > 0 then
      emit_message(store, "assistant", blocks, ts, {
        message = {
          role = "assistant",
          model = step.model,
          content = blocks,
          usage = (step.input_tokens or step.output_tokens) and {
            input_tokens = step.input_tokens or 0,
            cache_read_input_tokens = step.cache_read_tokens or 0,
            output_tokens = step.output_tokens or 0,
          } or nil,
        },
      })
    end
    local t = note_ts(store, ts)
    if t > 0 then
      store.started_ts = store.started_ts or t
      store.turn_started = store.turn_started or t
    end
    store.turn_has_response = true
    store.last_has_tools = #tcs > 0
    store.last_error = step.status == "ERROR" or (type(step.error) == "string" and step.error ~= "")
  elseif step.type == "GENERIC" then
    -- A call's result is the step numbered after its planner step, counted by
    -- the call's place in it. A call the user cancelled leaves that step out.
    local pending = store.pending_by_step[idx]
    if not pending then
      return
    end
    store.pending_by_step[idx] = nil
    local norm = pending.norm
    local path = norm.input and norm.input.file_path
    local prev = type(path) == "string" and store.file_contents[path] or nil
    local tool_res, content_text, is_err = tools.result(norm, step, prev)
    if not is_err and type(path) == "string" then
      store.file_contents[path] = tools.after_content(norm, prev, content_text)
    end
    if norm.name == "Task" and type(tool_res) == "table" and type(tool_res.agentId) == "string" then
      note_child(store, tool_res.agentId, pending.id, norm.input, pending.ts or ts)
    end
    emit_message(
      store,
      "user",
      {
        {
          type = "tool_result",
          tool_use_id = pending.id,
          content = content_text,
          is_error = is_err,
        },
      },
      ts,
      {
        toolUseResult = tool_res,
        -- A refusal is told from a failure by this field, as in Claude's own
        -- transcripts.
        toolDenialKind = is_err and tools.denial_kind(step.error) or nil,
      }
    )
    local t = note_ts(store, ts)
    if t > 0 then
      store.started_ts = store.started_ts or t
      store.turn_started = store.turn_started or t
    end
  end
end

function M.refresh(id, cb)
  scan()
  local loc = locations[id]
  local tf_path, st, compact
  if loc and loc.path then
    tf_path = loc.path
    compact = loc.compact
    st = M._io.stat(tf_path)
  else
    tf_path, st, compact = resolve_transcript(id)
    if tf_path then
      loc = loc or { id = id, cwd = nil, mtime = st and st.mtime or 0 }
      loc.path = tf_path
      loc.compact = compact
      loc.st = st
      locations[id] = loc
    end
  end

  local is_child = (loc ~= nil and loc.parent ~= nil) or is_known_child(id)
  local store = stores[id]
  local reset_needed = not store
    or store.path ~= tf_path
    or (not store.is_child and is_child)
    or (st and (st.size < store.offset or store.ino ~= st.ino))
  if reset_needed then
    store = {
      id = id,
      cwd = loc and loc.cwd or nil,
      is_child = is_child,
      path = tf_path,
      compact = compact == true,
      offset = 0,
      parts = {},
      pending_by_step = {},
      file_contents = {},
      records = 0,
      gen = store and store.gen + 1 or 1,
      ino = st and st.ino or 0,
      child_finished_step = nil,
    }
    stores[id] = store
    children[id] = nil
  elseif loc and loc.cwd and not store.cwd then
    store.cwd = loc.cwd
  end

  if tf_path and st and st.size > store.offset then
    local text = M._io.read(tf_path, store.offset) or ""
    local complete = text:match("^(.*\n)") or ""
    for line in complete:gmatch("([^\n]+)\n") do
      local step = decode(line)
      if step then
        fold(store, step)
      end
    end
    store.offset = store.offset + #complete
  end

  -- The last turn's cancelled calls: the index says the conversation is idle
  -- and counts every step read here, so no result is still to come. (While a
  -- call waits at its prompt or runs, the index says RUNNING.)
  local idle_caught_up = loc ~= nil
    and loc.status == "CASCADE_RUN_STATUS_IDLE"
    and (loc.step_count or 0) > (store.last_step or -1)
  local closed_pending = false
  if idle_caught_up and next(store.pending_by_step) ~= nil then
    close_pending(store)
    closed_pending = true
  end

  if loc and loc.title and loc.title ~= store.title then
    store.title = loc.title
    write_rec(store, { type = "ai-title", aiTitle = store.title, sessionId = id })
  end

  if store.is_child and idle_caught_up and store.records > 0 and store.child_finished_step ~= store.last_step then
    store.child_finished_step = store.last_step
    local start_ts = store.turn_started or store.started_ts
    local duration = (start_ts and store.last_ts and store.last_ts >= start_ts)
        and math.floor((store.last_ts - start_ts) * 1000)
      or nil
    local finish_iso = store.last_ts_iso
      or (loc and (loc.mtime or 0) > 0 and os.date("!%Y-%m-%dT%H:%M:%SZ", loc.mtime))
      or nil
    local finish_status
    if closed_pending or store.last_has_tools or not store.turn_has_response then
      finish_status = "cancelled"
    elseif store.last_error then
      finish_status = "failed"
    else
      finish_status = "completed"
    end
    emit_task_notification(store, id, finish_status, finish_iso, duration)
  end

  store.loc_status = loc and loc.status or nil
  store.loc_step_count = loc and loc.step_count or nil
  store.st = st or { size = 0, mtime = loc and loc.mtime or 0, ino = 0 }
  if cb then
    cb()
  end
end

local function meta_at(path)
  local root, id = path:match("^antigravity://([%w_%-]+)/subagents/agent%-([%w_%-]+)%.meta%.json$")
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
  local id = M.id_of(path)
  if not id then
    return nil
  end
  M.refresh(id)
  local store = stores[id]
  local loc = locations[id]
  if not store or (not loc and not store.path) then
    return nil
  end
  local content = M.content(path)
  local mtime = (store.st and store.st.mtime and store.st.mtime > 0) and store.st.mtime or (loc and loc.mtime or 0)
  return { size = #content, mtime = mtime, ino = store.gen or 1 }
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
  local store = id and stores[id]
  if not store then
    return true
  end
  if not store.path then
    local tf_path = resolve_transcript(id)
    return tf_path ~= nil
  end
  if stamp(store.st) ~= stamp(M._io.stat(store.path)) then
    return true
  end
  if (store.is_child and store.child_finished_step ~= store.last_step) or next(store.pending_by_step) ~= nil then
    scan()
    local loc = locations[id]
    if loc and (loc.status ~= store.loc_status or (loc.step_count or 0) ~= (store.loc_step_count or 0)) then
      return true
    end
  end
  return false
end

function M.cwd_of(path)
  scan()
  local loc = locations[M.id_of(path)]
  return loc and loc.cwd or nil
end

function M.scandir(dir)
  local root = dir:match("^antigravity://([%w_%-]+)/subagents$")
  if not root then
    return nil
  end
  M.refresh(root)
  children[root] = children[root] or {}
  for id, loc in pairs(locations) do
    if loc.parent and root_of(id) == root then
      local meta = children[root][id] or { requestShape = "background" }
      children[root][id] = meta
      meta.agentType = meta.agentType or loc.agent_name or "Antigravity"
      meta.description = meta.description or loc.title or loc.agent_name or ("Antigravity " .. id:sub(1, 8))
      meta.parentAgentId = loc.parent ~= root and loc.parent or nil
      if not meta.started or meta.started <= 0 then
        meta.started = loc.mtime or 0
      end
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

local function matches_cwd(loc, canonical_cwd, canonical)
  if not canonical_cwd then
    return true
  end
  for _, ws in ipairs(loc.workspaces or {}) do
    if canonical(ws) == canonical_cwd then
      return true
    end
  end
  return loc.cwd ~= nil and canonical(loc.cwd) == canonical_cwd
end

function M.list(cwd)
  scan()
  local rows = {}
  local canonical = require("claude_agents.utils").realpath
  local target = cwd and canonical(cwd) or nil
  for id, loc in pairs(locations) do
    if not loc.parent and matches_cwd(loc, target, canonical) then
      -- Skip empty zero-step shells that have no transcript yet.
      if loc.path or (loc.step_count and loc.step_count > 0) then
        local known = stores[id]
        local size = known and #table.concat(known.parts) or (loc.st and loc.st.size or 0)
        rows[#rows + 1] = {
          id = id,
          path = M.path(id),
          size = size,
          mtime = loc.mtime or (loc.st and loc.st.mtime or 0),
          dir = loc.cwd,
        }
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

---Collect `id` plus all descendant conversation ids whose parent chain leads to `id`.
---@param root_id string
---@return string[]
local function collect_subtree(root_id)
  scan(true)
  local queue = { root_id }
  local seen = { [root_id] = true }
  local head = 1
  while head <= #queue do
    local current = queue[head]
    head = head + 1
    for cid, loc in pairs(locations) do
      if loc.parent == current and not seen[cid] then
        seen[cid] = true
        queue[#queue + 1] = cid
      end
    end
    for cid in pairs(children[current] or {}) do
      if not seen[cid] then
        seen[cid] = true
        queue[#queue + 1] = cid
      end
    end
  end
  return queue
end

---Safely delete an Antigravity conversation (and any child subagent
---conversations) from local storage. Refuses while the conversation or any of
---its children is live in this Neovim.
---@param path string
---@return boolean ok
---@return string|nil err
function M.delete(path)
  local id = M.id_of(path)
  local agy = require("claude_agents.antigravity")
  if not id or not agy.is_uuid(id) then
    return false, "not an Antigravity conversation"
  end
  scan(true)
  local targets = collect_subtree(id)
  local ok_bridge, bridge = pcall(require, "claude_agents.antigravity.bridge")
  local ok_reg, registry = pcall(require, "claude_agents.agents.registry")
  for _, target_id in ipairs(targets) do
    if ok_bridge and bridge.get(target_id) then
      return false, "cannot delete an active Antigravity conversation; close it first"
    end
    if ok_reg and registry.is_live(target_id) then
      return false, "cannot delete an active Antigravity conversation; close it first"
    end
    -- One open in an Antigravity this Neovim did not start: in a turn (the
    -- index says so), or at rest in a CLI that still has it loaded.
    local loc = locations[target_id]
    if loc and type(loc.status) == "string" and loc.status ~= "" and loc.status ~= "CASCADE_RUN_STATUS_IDLE" then
      return false, "cannot delete an Antigravity conversation while it is running"
    end
    if M._io.held_open(agy.home() .. "/presence/" .. target_id .. ".lock") then
      return false, "cannot delete an Antigravity conversation that is open in a running Antigravity; close it first"
    end
  end

  local summaries_db = agy.summaries_db_path()
  for _, target_id in ipairs(targets) do
    if agy.is_uuid(target_id) then
      local ok_db, db_err = M._io.delete_db_rows(summaries_db, target_id)
      if not ok_db then
        return false, "could not remove Antigravity summary index entry: " .. tostring(db_err)
      end

      local db = agy.db_path(target_id)
      for _, suffix in ipairs({ "", "-wal", "-shm" }) do
        M._io.remove(db .. suffix)
      end
      M._io.remove(agy.brain_dir(target_id))

      agy.forget_id(target_id)
      stores[target_id], locations[target_id], children[target_id] = nil, nil, nil
    end
  end
  scanned_at = nil
  return true, nil
end

function M._reset()
  stores, locations, children = {}, {}, {}
  scanned_at = nil
end

return M
