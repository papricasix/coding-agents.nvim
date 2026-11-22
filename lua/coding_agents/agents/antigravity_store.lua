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
---@module 'coding_agents.agents.antigravity_store'

local base = require("coding_agents.agents.store_base")
local tools = require("coding_agents.antigravity.tools")

local M = { PREFIX = "antigravity://" }

local stores, locations, children = {}, {}, {}
-- Launch-assigned names awaiting `/rename` in the TUI, and live titles reported
-- by the title command ahead of SQLite's next scan. Kept outside `stores` so a
-- rebuild preserves them.
local pending_names, live_titles = {}, {}
local scanned_at = nil

local decode, stamp = base.decode, base.stamp
local write_rec, emit_message = base.write, base.message

local function root_of(id)
  return base.root_of(locations, id)
end

local uri_to_path = tools.uri_to_path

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
    return require("coding_agents.agents.transcript")._iso_to_epoch_precise(iso)
  end)
  return (ok and type(ts) == "number" and ts > 0) and math.floor(ts) or 0
end

local function epoch(timestamp)
  local ok, ts = pcall(function()
    return require("coding_agents.agents.transcript")._iso_to_epoch_precise(timestamp)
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
    -- `.timeout 3000` is passed as a dot-command rather than `PRAGMA
    -- busy_timeout`: under `-json` the pragma prints its own `[{"timeout":3000}]`
    -- array ahead of the query's result.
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

---Resolve the transcript file on disk for `id` using `M._io.stat`.
---@param id string
---@return string|nil path
---@return table|nil st
---@return boolean compact
local function resolve_transcript(id)
  local agy = require("coding_agents.antigravity")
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
  if not base.due(scanned_at, now, force) then
    return
  end
  scanned_at = now
  local agy = require("coding_agents.antigravity")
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
      local title = (type(row.title) == "string" and row.title ~= "") and row.title or nil
      if locations[id] and locations[id].title ~= title then
        live_titles[id] = nil
      end
      found[id] = {
        id = id,
        path = tf_path,
        compact = compact,
        st = tf_st,
        cwd = workspaces[1],
        workspaces = workspaces,
        title = title,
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

local function emit_task_notification(store, task_id, status, timestamp, duration_ms)
  base.task_notification(store, task_id, status, timestamp, "Antigravity", duration_ms)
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

local parse_system_message = tools.system_message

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
  require("coding_agents.antigravity").remember_id(child_id)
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
  local marker = require("coding_agents.agents.transcript").INTERRUPT_MARKER .. "]"
  emit_message(store, "user", { { type = "text", text = marker } }, at)
end

---What a prompt continues from, and what the conversation knew of its files
---before it: a `/rewind` to before that prompt goes back to both.
---@param store table
---@param idx integer
---@param rewound boolean The prompt repeats a step number already seen.
---@return string parent
local function prompt_parent(store, idx, rewound)
  local earlier = rewound and store.prompts[idx] or nil
  if not earlier then
    -- The first prompt names a parent too: a rewind to it is recognised by a
    -- later prompt naming the same one (`transcript` ignores a prompt with none).
    return store.parent or ("start-" .. store.id)
  end
  -- `/rewind` (1.5.13) keeps every line and appends the prompt again under the
  -- step number it had. Claude Code's transcripts record a rewind the same way
  -- — the retracted lines stay, and the next prompt continues from where the
  -- retracted one did — so naming that prompt's parent is what lets the fold
  -- leave the retracted turn out. Calls still out in it get no result.
  store.pending_by_step = {}
  store.file_contents = vim.deepcopy(earlier.contents)
  for step_index in pairs(store.prompts) do
    if step_index > idx then
      store.prompts[step_index] = nil
    end
  end
  return earlier.parent
end

local function fold(store, step)
  local ts = step.created_at
  local idx = tonumber(step.step_index) or store.records
  store.records = store.records + 1
  local rewound = idx <= (store.last_step or -1)

  if idx > (store.last_step or -1) then
    store.last_step = idx
  end

  if step.type == "USER_INPUT" then
    close_pending(store)
    local prompt = tools.strip_user_request(step.content)
    local parent = prompt_parent(store, idx, rewound)
    local key = "user-" .. tostring(idx) .. "-" .. tostring(store.records)
    store.prompts[idx] = { parent = parent, contents = vim.deepcopy(store.file_contents) }
    emit_message(store, "user", { { type = "text", text = prompt } }, ts, {
      uuid = key,
      parentUuid = parent,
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
    local ended = tools.task_end(msg.sender, msg.content)
    if ended then
      -- A background command ended (or was killed): Claude Code's notification,
      -- naming the call and the log the Tasks pane tails.
      local task = store.bg_tasks[ended.id] or {}
      base.shell_notification(store, {
        task_id = ended.id,
        tool_use_id = task.tool_id,
        output_file = task.path,
        status = ended.status,
        exit_code = ended.exit_code,
        description = task.description,
      }, ts)
      note_ts(store, ts)
    elseif msg.sender == "system" then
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
    -- Dated by when it came back, as Claude Code dates a result: an answer to a
    -- question is the user's reply at that moment.
    ts = tools.completed_at(step) or ts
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
    if type(tool_res) == "table" and type(tool_res.backgroundTaskId) == "string" then
      local task = tools.background_task(tools.strip_result_timestamps(step.content)) or {}
      store.bg_tasks[tool_res.backgroundTaskId] =
        { tool_id = pending.id, path = task.path, description = norm.input and norm.input.description }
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
      prompts = {},
      -- Background commands by task id: the call, log and description their end names.
      bg_tasks = {},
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

  if loc and loc.title then
    if pending_names[id] == loc.title then
      pending_names[id] = nil
    end
    if live_titles[id] == loc.title then
      live_titles[id] = nil
    end
  end
  local effective_title = pending_names[id] or live_titles[id] or (loc and loc.title) or nil
  if effective_title and effective_title ~= store.title then
    store.title = effective_title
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

-- `is_path`, `path`, `child_path`, `id_of`, `content`, `stat`, the reads,
-- `cwd_of`, `scandir`, `list`, `list_all`.
base.install(M, {
  id_class = "[%w_%-]",
  state = function()
    return stores, locations, children
  end,
  scan = scan,
  describe_child = function(meta, id, loc)
    meta.agentType = meta.agentType or loc.agent_name or "Antigravity"
    meta.description = meta.description or loc.title or loc.agent_name or ("Antigravity " .. id:sub(1, 8))
    if not meta.started or meta.started <= 0 then
      meta.started = loc.mtime or 0
    end
  end,
  -- An empty zero-step shell with no transcript yet is not listed.
  listed = function(loc)
    return loc.path ~= nil or (loc.step_count ~= nil and loc.step_count > 0)
  end,
  unread_size = function(loc)
    return loc.st and loc.st.size or 0
  end,
})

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
  scan()
  local loc = locations[id]
  local effective_title = pending_names[id] or live_titles[id] or (loc and loc.title) or nil
  if effective_title and effective_title ~= store.title then
    return true
  end
  if (store.is_child and store.child_finished_step ~= store.last_step) or next(store.pending_by_step) ~= nil then
    if loc and (loc.status ~= store.loc_status or (loc.step_count or 0) ~= (store.loc_step_count or 0)) then
      return true
    end
  end
  return false
end

---Hold a launch's intended name (e.g. Shift-A follow-up) over the first prompt
---and interim AI title until `/rename` lands in the index.
---@param id string
---@param name string|nil
function M.note_pending_name(id, name)
  if type(id) == "string" and id ~= "" and type(name) == "string" and name ~= "" then
    pending_names[id] = name
  end
end

---Drop any pending launch name for `id` (launch ended or switched away).
---@param id string|nil
function M.clear_pending_name(id)
  if type(id) == "string" and id ~= "" then
    pending_names[id] = nil
  end
end

---Record a live title reported by the title command ahead of SQLite's next scan.
---@param id string
---@param title string|nil
function M.note_title(id, title)
  if type(id) ~= "string" or id == "" or type(title) ~= "string" or title == "" then
    return
  end
  if pending_names[id] == title then
    pending_names[id] = nil
  end
  live_titles[id] = title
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
  local agy = require("coding_agents.antigravity")
  if not id or not agy.is_uuid(id) then
    return false, "not an Antigravity conversation"
  end
  scan(true)
  local targets = collect_subtree(id)
  local ok_bridge, bridge = pcall(require, "coding_agents.antigravity.bridge")
  local ok_reg, registry = pcall(require, "coding_agents.agents.registry")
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
      pending_names[target_id], live_titles[target_id] = nil, nil
    end
  end
  scanned_at = nil
  return true, nil
end

function M._reset()
  stores, locations, children = {}, {}, {}
  pending_names, live_titles = {}, {}
  scanned_at = nil
end

return M
