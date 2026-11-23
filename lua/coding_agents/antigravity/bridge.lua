---@brief [[
--- What a running Antigravity launch is doing, as the Claude hook events the
--- rest of the plugin folds (`live_cursor.dispatch`, marked `antigravity = true`).
---
--- A launch is tracked under its launch id (a placeholder until the CLI names
--- its conversation, or the id of the conversation it resumes) and found again
--- by the conversation it is having.
---
--- Three things report on it (1.5.13):
---
---   * The session's `title` command (`scripts/antigravity_title.lua`, set for
---     the launch alone with `--settings`; the TUI runs it, print mode does
---     not). It is handed the conversation id and `agent_state` on every change
---     and about every 300 ms while a turn runs. It alone says which
---     conversation the terminal is in — `/new`, `/fork` and `/resume` change
---     it — that a prompt is up (`tool_use`: a permission prompt or a question;
---     while a call runs the state is `working`), that a finished turn left an
---     artifact to review (`reviewing`), and that a turn is over when the user
---     cancelled it, which no hook reports.
---   * The conversation's `transcript_full.jsonl`, read as it grows on each
---     title report: the calls a turn makes and their results. A planner step
---     is written before its calls run, so a call waiting at its prompt is
---     known; one that needs no answer has usually run by the next report.
---   * The bundled plugin's hooks, when it is installed: the same calls as they
---     start and end, a turn's start, and its `Stop` when it ends by itself.
---     With them the transcript is still read, for what only it holds (what a
---     file held before a call, whether the last turn ended), but the calls are
---     reported from the hooks.
---
--- Every process under the launch inherits its environment, so hooks arrive for
--- conversations that are not the launch's own: a subagent's (it is a
--- conversation of its own, and its payloads name no parent) and those of an
--- `agy` the agent ran from its shell. A hook therefore never moves a launch
--- that has a conversation onto another one; their calls are reported as a
--- thread of the launch's conversation (`agent_id`).
---@brief ]]
---@module 'coding_agents.antigravity.bridge'

local tools = require("coding_agents.antigravity.tools")

local M = {}

--- How long a hook report waits for ones sent before it. A hook is a process
--- of its own that the CLI does not wait for, so two sent a few milliseconds
--- apart can arrive in either order; they are put back in the order they were
--- sent (`emitted`) before they are folded.
M.HOOK_HOLD_MS = 40

--- How long after `idle` an unfinished turn is looked at again before it is
--- called cancelled: its last steps are written about when the state changes.
M.SETTLE_MS = 400

--- How often a running subagent's database is asked whether a call of its
--- waits at a permission prompt. Nothing the CLI reports says so: the title
--- command speaks for the launch's own conversation, which stays `idle`.
M.POLL_MS = 1000

--- A step's status while it waits for the user (`CORTEX_STEP_STATUS_WAITING`
--- in the `steps` table of `conversations/<id>.db`; measured on 1.5.13, where a
--- finished step is 3).
M.WAITING_STATUS = 9

--- Dispatch seam for specs.
local shared = require("coding_agents.backend.bridge")

M._dispatch = shared.dispatch

--- Timer seam for specs.
M._defer = function(fn, ms)
  vim.defer_fn(fn, ms)
end

--- Plan-view seam for specs.
M._show_plan = shared.show_plan

--- Type into a launch's terminal, as the user would: `(entry, text) → sent`.
--- Agents only (an agent's terminal is the registry's). Seam for specs.
M._send_keys = function(entry, text)
  if not entry.agent_key then
    return false
  end
  local ok, registry = pcall(require, "coding_agents.agents.registry")
  return ok and registry.send_keys(entry.agent_key, text) or false
end

--- How long a typed command sits before its Enter (measured, 1.5.13): sooner,
--- `/rename <name>` + Enter opened the name prompt instead of renaming, and
--- `/fork` + Enter 400 ms apart forked.
M.RENAME_ENTER_MS = 500
M.FORK_ENTER_MS = 400

--- Interrupt notification seam for specs: `(tab, root) → noted`, whether
--- anything took it as the end of the turn.
M._note_interrupt = shared.note_interrupt

--- Transcript file read seam for specs.
M._io = {
  stat = function(path)
    local uv = vim.uv or vim.loop
    if type(uv) ~= "table" or type(uv.fs_stat) ~= "function" then
      return nil
    end
    local ok, st = pcall(uv.fs_stat, path)
    if not ok or not st then
      return nil
    end
    return { size = st.size }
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
  -- The first step of a conversation waiting for the user, from its own
  -- database (`sqlite3`, read-only; the database is in WAL mode, which
  -- `-readonly` cannot open). `cb(step_index|nil)` on the main loop.
  waiting_step = function(conversation_id, cb)
    local db = require("coding_agents.antigravity").db_path(conversation_id)
    local uv = vim.uv or vim.loop
    if not (uv and uv.fs_stat and uv.fs_stat(db)) then
      cb(nil)
      return
    end
    local cmd = {
      "sqlite3",
      "-cmd",
      ".timeout 1000",
      "-cmd",
      "PRAGMA query_only = ON;",
      db,
      "SELECT idx FROM steps WHERE status = " .. M.WAITING_STATUS .. " ORDER BY idx LIMIT 1;",
    }
    if type(vim.system) == "function" then
      local ok = pcall(vim.system, cmd, { text = true }, function(res)
        vim.schedule(function()
          cb(res.code == 0 and tonumber(vim.trim(res.stdout or "")) or nil)
        end)
      end)
      if not ok then
        cb(nil)
      end
      return
    end
    local ok, out = pcall(vim.fn.system, cmd)
    cb((ok and vim.v.shell_error == 0) and tonumber(vim.trim(out or "")) or nil)
  end,
}

--- Active launches by `launch_id`.
---@type table<string, table>
local by_launch = {}

--- Active launches by the conversation they are having.
---@type table<string, table>
local by_conversation = {}

local function decode_json(text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, text)
  return ok and type(decoded) == "table" and decoded or nil
end

local function nonempty(value)
  return type(value) == "string" and value ~= "" and value or nil
end

---@param entry table
---@param fields table
local function dispatch(entry, fields)
  local root = entry.conversation_id or entry.launch_id
  shared.send(M, "antigravity", shared.event("antigravity", root, entry.cwd, nil, fields), entry.tab, entry.agent_key)
end

---Show a plan that asks for feedback (Claude Code's `ExitPlanMode`
---counterpart): a write's content when the call is reported, an edit's result
---once it is folded (`markdown`).
---@param entry table
---@param norm table A normalized call.
---@param markdown string|nil The plan's text; a write's content when nil.
local function maybe_show_plan(entry, norm, markdown)
  markdown = norm.is_plan and (markdown or norm.input.content) or nil
  if entry.kind ~= "tab" or type(markdown) ~= "string" or markdown == "" then
    return
  end
  pcall(M._show_plan, markdown, entry.tab)
end

---Forget what was known of the conversation a launch was in.
---@param entry table
local function reset_conversation(entry)
  entry.tail_path = nil
  entry.tail_offset = 0
  entry.tail_from_turn = false
  entry.calls = {}
  entry.contents = {}
  -- What `contents` held at each prompt, by its step number: a `/rewind` to
  -- before that prompt puts the files back as they were then.
  entry.snapshots = {}
  -- The highest step number folded from the transcript.
  entry.last_step = -1
  -- Subagents this conversation started, by conversation id: `children` the
  -- ones running (each with the step it waits at, if any), `known` every one,
  -- so a message sent to one that went idle sets it running again.
  entry.children = {}
  entry.known_children = {}
  -- A subagent reported something since the launch's own turn ended.
  entry.child_activity = false
  entry.turn_open = false
  entry.question = nil
  entry.hook_queue = {}
  entry.generation = (entry.generation or 0) + 1
end

---Bind a launch to the conversation it is in, or move it onto another.
---
---Where its transcript is read from depends on what the terminal is doing. In
---a turn (`in_turn`): from that turn's prompt, the last one in the file, so
---none of its calls are missed. At rest: from the end, since whatever the file
---holds was done before — a resumed conversation's history is not activity.
---A fork's file starts with its first own prompt and holds no history.
---@param launch_id string
---@param conversation_id string
---@param in_turn boolean|nil
---@return table|nil entry
function M.rekey(launch_id, conversation_id, in_turn)
  local entry = by_launch[launch_id]
  if not entry or type(conversation_id) ~= "string" or conversation_id == "" then
    return nil
  end
  if entry.conversation_id and by_conversation[entry.conversation_id] == entry then
    by_conversation[entry.conversation_id] = nil
  end
  entry.conversation_id = conversation_id
  entry.root = conversation_id
  reset_conversation(entry)
  by_conversation[conversation_id] = entry
  local agy = require("coding_agents.antigravity")
  agy.remember_id(conversation_id)
  if in_turn then
    entry.tail_from_turn = true
  else
    local path = agy.transcript_path(conversation_id)
    local st = path and M._io.stat(path) or nil
    if path and st then
      entry.tail_path = path
      entry.tail_offset = st.size
    end
  end
  return entry
end

---Start tracking an Antigravity launch.
---
---`rename` is what a new agent is to be called (the CLI takes no name at
---launch: it is typed as `/rename` once the first turn has made the
---conversation); `fork_from` the resumed conversation an agent in fork mode is
---to leave for a copy (the CLI has no flag: `/fork` is typed once the TUI is
---idle in it, and the title's switch follows the copy).
---@param launch_id string
---@param info { tab: integer|nil, agent_key: string|nil, cwd: string|nil, kind: "tab"|"agent"|nil, instance: table|nil, conversation_id: string|nil, profile: string|nil, rename: string|nil, fork_from: string|nil }
function M.track(launch_id, info)
  if type(launch_id) ~= "string" or launch_id == "" then
    return
  end
  info = info or {}
  local entry = {
    launch_id = launch_id,
    root = launch_id,
    conversation_id = nil,
    tab = info.tab,
    agent_key = info.agent_key,
    cwd = info.cwd,
    kind = info.kind or (info.agent_key and "agent" or "tab"),
    instance = info.instance,
    profile = info.profile,
    -- The last `agent_state` reported, and when its report was sent.
    state = nil,
    last_title_us = nil,
    -- A turn is running, as far as events went out for it.
    busy = false,
    -- The call a `PermissionRequest` is out for (its id, or `true` when the
    -- call is not known), nil when no prompt is up.
    question = nil,
    -- The bundled plugin's hooks report for this launch.
    hooks = false,
    hook_flush = false,
    settling = false,
    rename = nonempty(info.rename),
    fork_from = nonempty(info.fork_from),
  }
  reset_conversation(entry)
  by_launch[launch_id] = entry
  if nonempty(info.conversation_id) then
    -- A resumed conversation: what its transcript holds was done before.
    M.rekey(launch_id, info.conversation_id, false)
  end
end

---Look up a tracked Antigravity launch by `conversation_id` or `launch_id`.
---@param id string|nil
---@return table|nil
function M.get(id)
  if type(id) ~= "string" or id == "" then
    return nil
  end
  return by_conversation[id] or by_launch[id]
end

---Stop tracking a launch.
---@param launch_id string|nil
---@param opts { tab: integer|nil, agent_key: string|nil }|nil
function M.untrack(launch_id, opts)
  opts = opts or {}
  local entry = launch_id and (by_launch[launch_id] or by_conversation[launch_id]) or nil
  if not entry then
    return
  end
  if opts.agent_key and entry.agent_key and entry.agent_key ~= opts.agent_key then
    return
  end
  entry.generation = (entry.generation or 0) + 1
  by_launch[entry.launch_id] = nil
  if entry.conversation_id then
    pcall(function()
      require("coding_agents.agents.antigravity_store").clear_pending_name(entry.conversation_id)
    end)
    if by_conversation[entry.conversation_id] == entry then
      by_conversation[entry.conversation_id] = nil
    end
  end
end

---Resolve the tracked entry for an incoming title or hook payload.
---@param launch_id string|nil
---@param cid string|nil
---@param agent_key string|nil
---@param source_tab integer|nil
---@return table|nil
local function find_entry(launch_id, cid, agent_key, source_tab)
  if nonempty(launch_id) then
    -- A report names its launch. One whose launch is over belongs to nothing:
    -- the terminal that replaced it in the tab is another launch.
    return by_launch[launch_id]
  end
  if nonempty(cid) and by_conversation[cid] then
    return by_conversation[cid]
  end
  if nonempty(agent_key) then
    for _, entry in pairs(by_launch) do
      if entry.agent_key == agent_key then
        return entry
      end
    end
  end
  local tab = tonumber(source_tab)
  if tab and tab > 0 then
    for _, entry in pairs(by_launch) do
      if entry.kind == "tab" and entry.tab == tab then
        return entry
      end
    end
  end
  return nil
end

---Bind `entry` to `cid` if it is new or the terminal moved to it, emitting
---`SessionStart`.
---@param entry table
---@param cid string|nil
---@param in_turn boolean
local function ensure_conversation(entry, cid, in_turn)
  if type(cid) ~= "string" or cid == "" or cid == entry.conversation_id then
    return
  end
  local previous = entry.conversation_id
  local had_previous = previous ~= nil
  if had_previous then
    entry.rename = nil
    pcall(function()
      require("coding_agents.agents.antigravity_store").clear_pending_name(previous)
    end)
  elseif entry.rename and not entry.renamed then
    pcall(function()
      require("coding_agents.agents.antigravity_store").note_pending_name(cid, entry.rename)
    end)
  end
  M.rekey(entry.launch_id, cid, in_turn)
  entry.busy = false
  if entry.kind == "tab" and entry.tab then
    pcall(function()
      require("coding_agents.antigravity.launch").note_tab_conversation(entry.tab, cid)
    end)
  end
  dispatch(entry, {
    hook_event_name = "SessionStart",
    source = had_previous and "clear" or "startup",
  })
end

---The call numbered `step_index` in the launch's conversation, known from the
---transcript's planner step or from a hook, whichever said so first.
---@param entry table
---@param step_index integer
---@param norm table
---@return table call
local function announce(entry, step_index, norm)
  local call = entry.calls[step_index]
  if not call then
    call = { id = "step-" .. tostring(step_index), step = step_index, norm = norm }
    entry.calls[step_index] = call
  end
  return call
end

---The earliest call that has neither a result nor a hook saying it ended.
---@param entry table
---@return table|nil call
local function outstanding(entry)
  local first
  for _, call in pairs(entry.calls) do
    if not call.result and not call.ended and (not first or call.step < first.step) then
      first = call
    end
  end
  return first
end

---What a write is shown against in the live preview: nothing for a file it
---creates, what the conversation knows the file held for one it replaces. nil
---leaves the preview to read the disk — where a call that needed no answer has
---usually landed already.
---@param entry table
---@param norm table
---@return string|nil
local function write_before(entry, norm)
  if norm.name ~= "Write" or norm.append then
    return nil
  end
  if not norm.overwrite then
    return ""
  end
  local path = norm.input.file_path
  return type(path) == "string" and entry.contents[path] or nil
end

---Report a call's start, once: the transcript and a hook both know of it.
---@param entry table
---@param call table
local function dispatch_call(entry, call)
  if call.pre_sent then
    return
  end
  call.pre_sent = true
  local norm = call.norm
  entry.last_tool = norm.name
  local sandboxed = norm.name == "Bash" and (type(norm.args) ~= "table" or norm.args.BypassSandbox ~= true) or nil
  dispatch(entry, {
    hook_event_name = "PreToolUse",
    tool_name = norm.name,
    tool_use_id = call.id,
    tool_input = norm.input,
    sandboxed = sandboxed,
    write_before = write_before(entry, norm),
  })
  maybe_show_plan(entry, norm)
end

--- Defined after `tail_transcript`, which a poll reads with.
local watch_child, unwatch_child

---Fold one transcript step.
---@param entry table
---@param step table
---@param compact boolean
local function fold_step(entry, step, compact)
  local idx = tonumber(step.step_index)
  local rewound = idx ~= nil and idx <= entry.last_step
  if idx and idx > entry.last_step then
    entry.last_step = idx
  end
  if step.type == "USER_INPUT" then
    -- A new turn: the calls of earlier ones get no result any more. After a
    -- `/rewind` the prompt comes again under the step number it had (1.5.13),
    -- and the retracted turn's calls, numbered from there, are not this one's.
    for step_index in pairs(entry.calls) do
      if not idx or step_index < idx or rewound then
        entry.calls[step_index] = nil
      end
    end
    if idx then
      if rewound and entry.snapshots[idx] then
        entry.contents = vim.deepcopy(entry.snapshots[idx])
      end
      entry.snapshots[idx] = vim.deepcopy(entry.contents)
    end
    entry.turn_open = true
  elseif step.type == "PLANNER_RESPONSE" then
    local calls = type(step.tool_calls) == "table" and step.tool_calls or {}
    -- A planner step with no call is how a turn ends by itself.
    entry.turn_open = #calls > 0
    for index, tc in ipairs(calls) do
      local call = announce(entry, (idx or 0) + index, tools.call(tc.name, tc.args, entry.cwd, { compact = compact }))
      if not entry.hooks then
        dispatch_call(entry, call)
      end
      -- More work for a subagent that went idle sets it running again.
      local to = tc.name == "send_message" and call.norm.input.Recipient or nil
      if type(to) == "string" and entry.known_children[to] then
        watch_child(entry, to)
      end
    end
  elseif step.type == "SYSTEM_MESSAGE" then
    local msg = tools.system_message(step.content)
    local idle = msg and msg.sender == "system" and msg.content:match("^Subagent ([%x%-]+) has gone idle") or nil
    if idle then
      unwatch_child(entry, idle)
    end
  elseif step.type == "GENERIC" then
    local call = idx and entry.calls[idx] or nil
    if not call or call.result then
      return
    end
    entry.turn_open = true
    local norm = call.norm
    local path = norm.input and norm.input.file_path
    local prev = type(path) == "string" and entry.contents[path] or nil
    local tool_res, text, is_err = tools.result(norm, step, prev)
    call.result, call.prev, call.has_prev = true, prev, true
    if norm.name == "Task" and type(tool_res) == "table" and type(tool_res.agentId) == "string" then
      watch_child(entry, tool_res.agentId)
    end
    if norm.name == "Bash" and type(tool_res) == "table" and type(tool_res.backgroundTaskId) == "string" then
      if package.loaded["coding_agents.agents.live_output"] then
        pcall(function()
          require("coding_agents.agents.live_output").note_call(
            entry.conversation_id,
            call.id,
            norm.input and norm.input.command or nil,
            { background = true }
          )
        end)
      end
    end
    if not is_err and type(path) == "string" then
      entry.contents[path] = tools.after_content(norm, prev, text)
      if norm.is_plan and norm.name == "Edit" then
        -- The plan as the edit left it, from the record or else the file.
        maybe_show_plan(entry, norm, entry.contents[path] or M._io.read(path, 0))
      end
    end
    if entry.question == call.id then
      entry.question = nil
    end
    if not entry.hooks and not call.post_sent then
      call.post_sent = true
      dispatch(entry, {
        hook_event_name = "PostToolUse",
        tool_name = norm.name,
        tool_use_id = call.id,
        tool_input = norm.input,
        -- A failed command keeps its output (a table); a refusal or an error is text.
        tool_response = (is_err and type(tool_res) ~= "table") and { success = false, error = tostring(tool_res) }
          or tool_res,
      })
    end
  end
end

---Read what the conversation's transcript gained and fold it.
---@param entry table
local function tail_transcript(entry)
  if not entry.conversation_id then
    return
  end
  -- The file a conversation is read from stays the one first found for it.
  local path = entry.tail_path or require("coding_agents.antigravity").transcript_path(entry.conversation_id)
  local st = path and M._io.stat(path) or nil
  if not path or not st then
    return
  end
  if entry.tail_path ~= path or st.size < entry.tail_offset then
    entry.tail_path = path
    entry.tail_offset = 0
  end
  if st.size <= entry.tail_offset then
    return
  end
  local text = M._io.read(path, entry.tail_offset)
  local complete = type(text) == "string" and text:match("^(.*\n)") or ""
  if complete == "" then
    return
  end
  entry.tail_offset = entry.tail_offset + #complete
  local compact = path:sub(-21) ~= "transcript_full.jsonl"

  local steps = {}
  for line in complete:gmatch("([^\n]+)\n") do
    steps[#steps + 1] = decode_json(line)
  end
  local first = 1
  if entry.tail_from_turn then
    entry.tail_from_turn = false
    first = #steps + 1
    for index = #steps, 1, -1 do
      if steps[index].type == "USER_INPUT" then
        first = index
        break
      end
    end
  end
  for index = first, #steps do
    fold_step(entry, steps[index], compact)
  end
end

---The call a subagent's step `step_index` is, from the subagent's transcript:
---the planner step whose calls reach that number.
---@param entry table
---@param child_id string
---@param step_index integer
---@return table|nil norm
local function child_call(entry, child_id, step_index)
  local path = require("coding_agents.antigravity").transcript_path(child_id)
  local text = path and M._io.read(path, 0) or nil
  if type(text) ~= "string" then
    return nil
  end
  local compact = path:sub(-21) ~= "transcript_full.jsonl"
  local found
  for line in text:gmatch("([^\n]+)") do
    local step = decode_json(line)
    local idx = step and tonumber(step.step_index)
    local calls = step and step.type == "PLANNER_RESPONSE" and type(step.tool_calls) == "table" and step.tool_calls
    if calls and idx and idx < step_index and calls[step_index - idx] then
      local tc = calls[step_index - idx]
      found = tools.call(tc.name, tc.args, entry.cwd, { compact = compact })
    end
  end
  return found
end

---A subagent's call left its prompt (answered, refused or timed out): the
---call's `PostToolUse` ends the question, as the asking thread's own would.
---@param entry table
---@param child_id string
---@param child table
local function end_child_question(entry, child_id, child)
  local norm = child.norm or {}
  dispatch(entry, {
    hook_event_name = "PostToolUse",
    agent_id = child_id,
    tool_name = norm.name or "Antigravity",
    tool_use_id = child_id .. "/step-" .. tostring(child.waiting),
    tool_input = norm.input or {},
    tool_response = {},
  })
  child.waiting, child.norm = nil, nil
end

---What one poll found for a subagent: the step it waits at, or nil.
---@param entry table
---@param child_id string
---@param step_index integer|nil
local function child_waits(entry, child_id, step_index)
  local child = entry.children[child_id]
  if not child or child.waiting == step_index then
    return
  end
  if child.waiting then
    end_child_question(entry, child_id, child)
  end
  if not step_index then
    return
  end
  local norm = child_call(entry, child_id, step_index)
  child.waiting, child.norm = step_index, norm
  entry.child_activity = true
  -- The subagent's own thread asked (`agent_id`), as in Claude Code, so only
  -- its own call ends it.
  dispatch(entry, {
    hook_event_name = "PermissionRequest",
    agent_id = child_id,
    tool_name = norm and norm.name or "Antigravity",
    tool_use_id = child_id .. "/step-" .. tostring(step_index),
    tool_input = norm and norm.input or {},
  })
end

---No subagent runs any more: what they did after the launch's own turn ended
---is over too.
---@param entry table
local function settle_children(entry)
  if next(entry.children) ~= nil or not entry.child_activity then
    return
  end
  entry.child_activity = false
  if not entry.busy and entry.question == nil and entry.state ~= "working" and entry.state ~= "tool_use" then
    dispatch(entry, { hook_event_name = "Stop" })
  end
end

---Ask every running subagent's database, every `POLL_MS`, for as long as one
---runs. Each tick reads the launch's transcript first: that is where a
---subagent going idle is told, and the title command may be saying nothing.
---@param entry table
local function poll_children(entry)
  if entry.polling or next(entry.children) == nil then
    return
  end
  entry.polling = true
  local generation = entry.generation
  M._defer(function()
    entry.polling = false
    if by_launch[entry.launch_id] ~= entry or entry.generation ~= generation then
      return
    end
    tail_transcript(entry)
    for child_id in pairs(entry.children) do
      M._io.waiting_step(child_id, function(step_index)
        if entry.generation == generation then
          child_waits(entry, child_id, step_index)
        end
      end)
    end
    if next(entry.children) ~= nil then
      poll_children(entry)
    else
      settle_children(entry)
    end
  end, M.POLL_MS)
end

---A subagent the conversation started, or sent more work: poll it.
---@param entry table
---@param child_id string
watch_child = function(entry, child_id)
  entry.known_children[child_id] = true
  entry.children[child_id] = entry.children[child_id] or {}
  require("coding_agents.antigravity").remember_id(child_id)
  poll_children(entry)
end

---A subagent went idle: its prompt, if one was up, is over.
---@param entry table
---@param child_id string
unwatch_child = function(entry, child_id)
  local child = entry.children[child_id]
  if child and child.waiting then
    end_child_question(entry, child_id, child)
  end
  entry.children[child_id] = nil
end

---A prompt is up: say which call it is about.
---@param entry table
local function ask(entry)
  local call = outstanding(entry)
  if not call and next(entry.calls) ~= nil then
    -- Every call of the turn has its result: the state is still the one from
    -- before the last answer (a refusal ends the turn a moment later).
    return
  end
  local id = call and call.id or true
  if entry.question == id then
    return
  end
  entry.question = id
  dispatch(entry, {
    hook_event_name = "PermissionRequest",
    tool_name = call and call.norm.name or entry.last_tool or "Antigravity",
    tool_use_id = call and call.id or nil,
    tool_input = call and call.norm.input or {},
  })
end

---@param entry table
local function begin_turn(entry)
  if entry.busy then
    return
  end
  entry.busy = true
  dispatch(entry, { hook_event_name = "UserPromptSubmit" })
end

---The turn is over and an artifact that asked for feedback waits to be read
---(`reviewing`: "1 artifact · /artifact to review", with the prompt free).
---Nothing blocks, but the conversation is waiting for the user.
---@param entry table
local function review(entry)
  if entry.question == "review" then
    return
  end
  entry.busy = false
  entry.question = "review"
  dispatch(entry, { hook_event_name = "Notification", message = "An artifact is ready for review (/artifact)" })
end

---End the launch's turn, once.
---
---A turn the user cancelled is an interrupt (`status.note_interrupt`,
---`model.note_interrupt`), which lands the conversation in `idle` rather than
---in "finished, unread"; `Stop` is sent only when nothing took it as one.
---@param entry table
---@param interrupted boolean
local function end_turn(entry, interrupted)
  if not entry.busy and entry.question == nil then
    return
  end
  entry.busy = false
  entry.question = nil
  if interrupted and M._note_interrupt(entry.kind == "tab" and entry.tab or nil, entry.root) then
    return
  end
  dispatch(entry, { hook_event_name = "Stop" })
end

---Whether the transcript shows the turn unfinished: a call without a result,
---or no closing planner step. That is all a cancelled turn leaves (1.5.13).
---@param entry table
---@return boolean
local function unfinished(entry)
  return entry.turn_open or outstanding(entry) ~= nil
end

---The terminal went idle: the turn is over.
---@param entry table
local function finish_turn(entry)
  if not entry.busy and entry.question == nil then
    return
  end
  if not unfinished(entry) then
    end_turn(entry, false)
    return
  end
  if entry.settling then
    return
  end
  entry.settling = true
  local generation = entry.generation
  M._defer(function()
    entry.settling = false
    if by_launch[entry.launch_id] ~= entry or entry.generation ~= generation or entry.state ~= "idle" then
      return
    end
    tail_transcript(entry)
    end_turn(entry, unfinished(entry))
  end, M.SETTLE_MS)
end

---Type a slash command and, after `delay` ms, its Enter.
---@param entry table
---@param text string
---@param delay integer
local function type_command(entry, text, delay)
  if not M._send_keys(entry, text) then
    return
  end
  M._defer(function()
    if by_launch[entry.launch_id] == entry then
      M._send_keys(entry, "\r")
    end
  end, delay)
end

---What an agent's launch still has to type once its TUI is idle: `/fork` in
---the conversation it resumed (fork mode), `/rename` once the first turn has
---made a conversation to name. Once each; keys typed meanwhile by the user mix
---with them (accepted).
---@param entry table
local function type_pending(entry)
  if entry.fork_from and not entry.fork_sent and entry.conversation_id == entry.fork_from then
    entry.fork_sent = true
    type_command(entry, "/fork", M.FORK_ENTER_MS)
  elseif entry.rename and not entry.renamed and entry.conversation_id and not entry.fork_from then
    entry.renamed = true
    type_command(entry, "/rename " .. entry.rename, M.RENAME_ENTER_MS)
  end
end

---Receive a JSON state snapshot from `scripts/antigravity_title.lua`.
---@param json_text string
---@param source_tab integer|nil
---@param agent_key string|nil
---@param launch_id string|nil
---@param emitted_us number|nil When the title command ran (microseconds); an older report than the last one is dropped.
function M.ingest_title(json_text, source_tab, agent_key, launch_id, emitted_us)
  local payload = decode_json(json_text)
  if not payload then
    return
  end
  local cid = nonempty(payload.conversation_id)
  local entry = find_entry(launch_id, cid, agent_key, source_tab)
  if not entry then
    return
  end
  if type(emitted_us) == "number" then
    if entry.last_title_us and emitted_us < entry.last_title_us then
      return
    end
    entry.last_title_us = emitted_us
  end
  if nonempty(payload.cwd) and not nonempty(entry.cwd) then
    entry.cwd = payload.cwd
  end
  local title_text = nonempty(payload.conversation_title)
  entry.title = title_text or entry.title
  if cid and title_text then
    pcall(function()
      require("coding_agents.agents.antigravity_store").note_title(cid, title_text)
    end)
  end

  local state = payload.agent_state
  local in_turn = state == "working" or state == "tool_use"
  ensure_conversation(entry, cid, in_turn)
  entry.state = state
  if in_turn and entry.question == nil then
    begin_turn(entry)
  end
  -- What the transcript holds comes before the state: the state is about it.
  tail_transcript(entry)

  if state == "working" then
    if entry.question ~= nil then
      -- The prompt was answered and its call runs on: working again, which the
      -- call's result alone would only say when it is done.
      entry.question = nil
      entry.busy = true
      dispatch(entry, { hook_event_name = "UserPromptSubmit" })
    end
  elseif state == "tool_use" then
    begin_turn(entry)
    ask(entry)
  elseif state == "reviewing" then
    review(entry)
    if cid then
      type_pending(entry)
    end
  elseif state == "idle" then
    finish_turn(entry)
    if cid then
      type_pending(entry)
    end
  elseif state == "error" then
    if entry.busy or entry.question ~= nil then
      entry.busy = false
      entry.question = nil
      dispatch(entry, { hook_event_name = "StopFailure" })
    end
  end
end

---A hook from a conversation that is not the launch's own: a subagent's, or
---that of an `agy` the agent started. Its calls are a thread of the launch's
---conversation.
---@param entry table
---@param cid string
---@param payload table
local function foreign_hook(entry, cid, payload)
  local name = payload.hookEventName
  if name == "PreToolUse" or name == "PostToolUse" then
    local tc = type(payload.toolCall) == "table" and payload.toolCall or {}
    local norm = tools.call(tc.name, tc.args, entry.cwd)
    local step = tonumber(payload.stepIdx)
    local failed = nonempty(payload.error)
    dispatch(entry, {
      hook_event_name = name,
      agent_id = cid,
      tool_name = norm.name,
      -- Step numbers repeat across conversations; the id names the thread too.
      tool_use_id = step and (cid .. "/step-" .. tostring(step)) or tc.id,
      tool_input = norm.input,
      tool_response = name == "PostToolUse" and (failed and { success = false, error = failed } or { success = true })
        or nil,
    })
  elseif name == "Stop" then
    dispatch(entry, { hook_event_name = "SubagentStop", agent_id = cid })
  end
end

---Fold one hook payload of the bundled plugin.
---@param entry table
---@param payload table
local function apply_hook(entry, payload)
  local cid = nonempty(payload.conversationId)
  -- Interactive launches can report an empty `cwd`; the launch's own stands.
  if nonempty(payload.cwd) and not nonempty(entry.cwd) then
    entry.cwd = payload.cwd
  end
  if not entry.conversation_id then
    -- Nothing else runs under a launch before its own first prompt.
    ensure_conversation(entry, cid, true)
  elseif cid and cid ~= entry.conversation_id then
    foreign_hook(entry, cid, payload)
    return
  end
  entry.hooks = true

  local name = payload.hookEventName
  local tc = type(payload.toolCall) == "table" and payload.toolCall or {}
  local step = tonumber(payload.stepIdx)
  if name == "PreInvocation" then
    begin_turn(entry)
  elseif name == "PreToolUse" then
    local norm = tools.call(tc.name, tc.args, entry.cwd)
    local call = step and announce(entry, step, norm) or { id = tc.id, norm = norm }
    begin_turn(entry)
    dispatch_call(entry, call)
  elseif name == "PostToolUse" then
    local call = step and entry.calls[step] or nil
    local norm = call and call.norm or tools.call(tc.name, tc.args, entry.cwd)
    local id = call and call.id or (step and ("step-" .. tostring(step))) or tc.id
    local failed = nonempty(payload.error)
    local response
    if failed then
      response = { success = false, error = failed }
    else
      -- What the file held before: as the transcript's result step found it,
      -- or what is known now when that step has not been read yet.
      local path = norm.input and norm.input.file_path
      local prev
      if call and call.has_prev then
        prev = call.prev
      elseif type(path) == "string" then
        prev = entry.contents[path]
      end
      local result = tools.result(norm, nil, prev)
      response = type(result) == "table" and result or {}
      response.success = true
    end
    if entry.question == id then
      entry.question = nil
    end
    if call then
      call.ended = true
      if call.post_sent then
        return
      end
      call.post_sent = true
    end
    dispatch(entry, {
      hook_event_name = "PostToolUse",
      tool_name = norm.name,
      tool_use_id = id,
      tool_input = norm.input,
      tool_response = response,
    })
  elseif name == "Stop" then
    local failed = nonempty(payload.error)
    if payload.terminationReason == "ERROR" or failed then
      if entry.busy or entry.question ~= nil then
        entry.busy = false
        entry.question = nil
        dispatch(entry, { hook_event_name = "StopFailure", error = failed })
      end
    else
      end_turn(entry, payload.terminationReason == "USER_CANCELED")
    end
  end
end

---Receive a lifecycle hook payload from the optional bundled Antigravity plugin
---(`SessionStart`, `PreInvocation`, `PreToolUse`, `PostToolUse`, `Stop`).
---@param json_text string
---@param source_tab integer|nil
---@param agent_key string|nil
---@param launch_id string|nil
---@param emitted number|nil When the hook ran, in any unit that orders them; reports are folded in this order.
function M.ingest_hook(json_text, source_tab, agent_key, launch_id, emitted)
  local payload = decode_json(json_text)
  if not payload then
    return
  end
  local entry = find_entry(launch_id, nonempty(payload.conversationId), agent_key, source_tab)
  if not entry then
    return
  end
  if type(emitted) ~= "number" then
    apply_hook(entry, payload)
    return
  end
  entry.hook_seq = (entry.hook_seq or 0) + 1
  entry.hook_queue[#entry.hook_queue + 1] = { at = emitted, seq = entry.hook_seq, payload = payload }
  if entry.hook_flush then
    return
  end
  entry.hook_flush = true
  M._defer(function()
    entry.hook_flush = false
    if by_launch[entry.launch_id] ~= entry then
      return
    end
    local queue = entry.hook_queue
    entry.hook_queue = {}
    table.sort(queue, function(a, b)
      if a.at ~= b.at then
        return a.at < b.at
      end
      return a.seq < b.seq
    end)
    for _, item in ipairs(queue) do
      apply_hook(entry, item.payload)
    end
  end, M.HOOK_HOLD_MS)
end

---Test/reload helper.
function M._reset()
  by_launch, by_conversation = {}, {}
end

return M
