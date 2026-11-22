---Translate notifications from the owned Codex server into shared hook events.
local logger = require("coding_agents.logger")
local tools = require("coding_agents.codex.tools")
local M = {}
M._server = function()
  return require("coding_agents.codex.server")
end
local shared = require("coding_agents.backend.bridge")

M._dispatch = shared.dispatch
local tracked, unsubscribe, sequence = {}, nil, 0

--- Threads the TUIs made lately (`thread/started` reaches every connection for
--- `/new`, `/clear` and `/fork`; 0.171), newest last: what a title's id prefix
--- is resolved against first.
local recent = {}
local RECENT_KEPT = 32

---The thread whose id starts with `prefix` among those on disk (a `/resume`
---announces nothing). Seam for specs.
---@param prefix string
---@return string|nil
M._find_thread = function(prefix)
  local codex = require("coding_agents.codex")
  local ok, id = pcall(require("coding_agents.codex.rollouts").find_prefix, codex.home(), prefix)
  return ok and id or nil
end

---An item as the rollout store names it: within its turn (`<turn id>:<item
---id>`), since an item id repeats across turns. A call reported live then
---carries the id its transcript line will, which is what lets the agents view
---let go of an edit it counted from the live report (`transcript.provisional`)
---and fill in a running call's result.
---@param item table A normalized item.
---@param turn_id string|nil
---@return table
function M.within_turn(item, turn_id)
  if type(item.id) ~= "string" or type(turn_id) ~= "string" or turn_id == "" then
    return item
  end
  local named = {}
  for key, value in pairs(item) do
    named[key] = value
  end
  named.id = turn_id .. ":" .. item.id
  return named
end

local function each_owner(id, fn)
  local entry = tracked[id]
  for _, owner in pairs(entry and entry.owners or {}) do
    fn(owner)
  end
end

local function dispatch(id, fields, only)
  each_owner(id, function(owner)
    if only and owner ~= only then
      return
    end
    local event = shared.event("codex", owner.root, owner.cwd, id ~= owner.root and id or nil, fields)
    shared.send(M, "codex", event, owner.tab, owner.agent_key)
  end)
end

local function add_owner(id, key, owner)
  if tracked[id].owners[key] == owner then
    return
  end
  tracked[id].owners[key] = owner
  for child_id, entry in pairs(tracked) do
    if entry.parent == id then
      add_owner(child_id, key, owner)
    end
  end
end

-- A connection hears a thread's `turn/*`/`item/*` only after `thread/resume` on
-- that connection (only `thread/started` and `thread/status/changed` broadcast
-- to every connection). Subscriptions must be redone after every reconnect
-- (`coding_agents/connected`); pending approvals replay to a newly subscribed
-- connection and the first reply to a server request wins.
local function subscribe(id)
  local entry = tracked[id]
  entry.unsubscribed = false
  M._server().request("thread/resume", { threadId = id, excludeTurns = true }, function(err, result)
    if tracked[id] ~= entry then
      return
    end
    if err then
      -- A thread the TUI made with `/new` is written to disk with its first
      -- turn ("no rollout found" until then); its status changes reach every
      -- connection, and the next one tries again.
      entry.unsubscribed = true
      logger.debug("codex", "could not follow thread", id, err)
    elseif type(result) == "table" and type(result.thread) == "table" then
      M.handle("thread/status/changed", { threadId = id, status = result.thread.status })
    end
  end)
end

-- A child's `thread/started` is not broadcast to other connections (only its
-- `thread/status/changed` is), so the plugin learns of children from the
-- parent's `subAgentActivity` / `collabAgentToolCall` and subscribes once
-- active.
local function child(parent, id)
  if type(id) ~= "string" or id == parent then
    return
  end
  local existing = tracked[id]
  -- A child's `collabAgentToolCall` addressing its independently tracked parent
  -- must not reparent it or change its MCP owner.
  if existing and existing.parent ~= parent then
    return
  end
  tracked[id] = existing or { parent = parent, owners = {} }
  for key, owner in pairs(tracked[parent].owners) do
    add_owner(id, key, owner)
  end
  if not existing then
    subscribe(id)
  end
end

local function show_plan(entry, markdown)
  if entry.kind == "tab" then
    shared.show_plan(markdown, entry.tab)
  end
end

---The terminal a launch started, wherever its TUI has taken it since: the owner
---whose launch it was, or whose thread it now is.
---@param launch_id string
---@return table|nil owner
local function owner_of_launch(launch_id)
  for thread, entry in pairs(tracked) do
    for _, owner in pairs(entry.owners) do
      if owner.root == thread and (owner.launch_id == launch_id or owner.root == launch_id) then
        return owner
      end
    end
  end
  return nil
end

---The thread a title's id prefix names: one a TUI made lately, one followed
---here, else one on disk.
---@param prefix string
---@return string|nil
local function resolve(prefix)
  for index = #recent, 1, -1 do
    if recent[index]:sub(1, #prefix) == prefix then
      return recent[index]
    end
  end
  for id in pairs(tracked) do
    if id:sub(1, #prefix) == prefix then
      return id
    end
  end
  return M._find_thread(prefix)
end

---Move a terminal onto the thread its TUI switched to, as Claude reports a
---`/clear`: `SessionStart` with `source = "clear"`, which the status, the agents
---view (`registry.rekey`) and session persistence follow.
---@param owner table
---@param id string
local function switch(owner, id)
  local old, key = owner.root, owner.key
  for thread, entry in pairs(tracked) do
    if entry.owners[key] == owner then
      entry.owners[key] = nil
      if next(entry.owners) == nil then
        tracked[thread] = nil
      end
    end
  end
  owner.root, owner.pending = id, nil
  local existing = tracked[id]
  tracked[id] = existing or { owners = {} }
  add_owner(id, key, owner)
  if not existing then
    subscribe(id)
  end
  if owner.kind == "tab" and owner.tab then
    pcall(function()
      require("coding_agents.codex.launch").note_tab_thread(owner.tab, id)
    end)
  end
  dispatch(id, { hook_event_name = "SessionStart", source = "clear" }, owner)
  if not M.get(old) then
    -- One this Neovim made and nothing was said in goes, as on a close.
    pcall(function()
      require("coding_agents.codex.threads").closed(old)
    end)
  end
end

---What a Codex terminal's title says (`tui.terminal_title` ends in
---`thread-id`, which the TUI cuts to the id's first 29 characters and `...`;
---0.171): the thread its TUI is in. A different one is followed.
---@param launch_id string The launch the terminal started as.
---@param title string
function M.title(launch_id, title)
  local owner = type(launch_id) == "string" and owner_of_launch(launch_id) or nil
  if not owner or type(title) ~= "string" then
    return
  end
  local last = (title:match(".*|%s*(.-)%s*$") or title):gsub("^%s+", "")
  local prefix = last:match("^(%x%x%x%x%x%x%x%x%-[%x%-]*)%.%.%.$")
    or last:match("^(%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x)$")
  if not prefix then
    return
  end
  if owner.root:sub(1, #prefix) == prefix then
    owner.pending = nil
    return
  end
  local id = resolve(prefix)
  if id then
    switch(owner, id)
  else
    -- The announcement may come after the title: held until it does.
    owner.pending = prefix
  end
end

---A TUI made a thread: remember it, and move a terminal whose title named it
---before the announcement arrived.
---@param thread table|nil
local function thread_started(thread)
  if type(thread) ~= "table" or type(thread.id) ~= "string" or thread.ephemeral then
    return
  end
  recent[#recent + 1] = thread.id
  if #recent > RECENT_KEPT then
    table.remove(recent, 1)
  end
  for _, entry in pairs(tracked) do
    for _, owner in pairs(entry.owners) do
      if owner.pending and thread.id:sub(1, #owner.pending) == owner.pending then
        switch(owner, thread.id)
        return
      end
    end
  end
end

function M.handle(method, params)
  params = params or {}
  if method == "thread/started" then
    thread_started(params.thread)
    return
  elseif method == "coding_agents/connected" then
    for id in pairs(tracked) do
      subscribe(id)
    end
    return
  elseif method == "coding_agents/closed" then
    for id in pairs(tracked) do
      each_owner(id, function(owner)
        if id == owner.root then
          dispatch(id, { hook_event_name = "StopFailure" }, owner)
        end
      end)
    end
    return
  end
  local id = params.threadId
  local entry = tracked[id]
  if not entry then
    return
  end
  if method == "turn/started" then
    entry.waiting = false
    entry.active = true
    each_owner(id, function(owner)
      if id == owner.root then
        dispatch(id, { hook_event_name = "UserPromptSubmit" }, owner)
      end
    end)
  elseif method == "item/started" or method == "item/completed" then
    local item = tools.normalize(params.item)
    if item.type == "subAgentActivity" then
      if item.kind == "started" then
        child(id, item.agentThreadId)
      elseif item.kind == "completed" then
        dispatch(item.agentThreadId, { hook_event_name = "SubagentStop" })
      end
    elseif item.type == "collabAgentToolCall" then
      for _, child_id in ipairs(item.receiverThreadIds or {}) do
        child(id, child_id)
      end
    end
    local calls = tools.calls(M.within_turn(item, params.turnId), M.get(id).cwd)
    if type(item.id) == "string" and calls[1] then
      -- What an approval request for this item is about: it names only the
      -- item, while the item's calls are reported as `<item id>[:<n>]`.
      entry.items = entry.items or {}
      entry.items[item.id] = calls[1]
    end
    local ok_store, store = pcall(require, "coding_agents.agents.codex_store")
    for _, call in ipairs(calls) do
      -- A rollout records an item only once it completes; the store shows the
      -- call running from here until it does.
      if ok_store and method == "item/started" then
        store.note_started(id, call, item.startedAtMs or params.startedAtMs)
      elseif ok_store then
        store.note_finished(id, call.id)
      end
      dispatch(id, {
        hook_event_name = method == "item/started" and "PreToolUse" or "PostToolUse",
        tool_name = call.name,
        tool_use_id = call.id,
        tool_input = call.input,
        tool_response = call.result,
      })
    end
    if item.type == "plan" and method == "item/completed" then
      each_owner(id, function(owner)
        show_plan(owner, item.text)
      end)
    end
  elseif method == "thread/status/changed" then
    local status = type(params.status) == "table" and params.status or {}
    if entry.unsubscribed then
      subscribe(id)
    end
    -- A turn this connection heard no `turn/started` for (it followed the
    -- thread after the turn began) is a turn all the same.
    if status.type == "active" and not entry.active then
      entry.active = true
      each_owner(id, function(owner)
        if id == owner.root then
          dispatch(id, { hook_event_name = "UserPromptSubmit" }, owner)
        end
      end)
    elseif status.type ~= nil and status.type ~= "active" then
      entry.active = false
    end
    local waiting = false
    for _, flag in ipairs(status.activeFlags or {}) do
      waiting = waiting or flag == "waitingOnApproval" or flag == "waitingOnUserInput"
    end
    if waiting then
      -- The request itself names the call; this flag says only that something
      -- is asked, so it reports a prompt only when no request has yet.
      if not entry.waiting then
        entry.waiting = true
        dispatch(id, { hook_event_name = "PermissionRequest" })
      end
    elseif entry.waiting and status.type == "active" then
      entry.waiting = false
      dispatch(id, { hook_event_name = "PreToolUse" })
    end
  elseif
    method:match("/requestApproval$")
    or method == "mcpServer/elicitation/request"
    or method == "item/tool/requestUserInput"
  then
    entry.waiting = true
    local call = (entry.items or {})[params.itemId]
    local question = method == "item/tool/requestUserInput"
    dispatch(id, {
      hook_event_name = "PermissionRequest",
      -- The call the prompt is about, as its `PostToolUse` will name it, so the
      -- prompt ends with that call's result however fast it was answered.
      tool_use_id = call and call.id or params.itemId,
      tool_name = question and "AskUserQuestion" or (call and call.name) or nil,
      tool_input = question and { questions = params.questions } or (call and call.input) or {},
    })
    -- The TUI owns the answer. Never respond to approval requests here.
  elseif method == "serverRequest/resolved" then
    if entry.waiting then
      entry.waiting = false
      dispatch(id, { hook_event_name = "PreToolUse" })
    end
  elseif method == "turn/completed" then
    entry.waiting = false
    entry.active = false
    entry.items = nil
    pcall(function()
      require("coding_agents.agents.codex_store").note_turn_ended(id)
    end)
    local status = (params.turn or {}).status
    each_owner(id, function(owner)
      if id ~= owner.root then
        dispatch(id, { hook_event_name = "SubagentStop" }, owner)
      elseif status == "interrupted" then
        shared.note_interrupt(owner.kind == "tab" and owner.tab or nil, owner.root)
      else
        dispatch(id, { hook_event_name = status == "failed" and "StopFailure" or "Stop" }, owner)
      end
    end)
  elseif method == "thread/deleted" or method == "thread/closed" then
    each_owner(id, function(owner)
      if id == owner.root then
        dispatch(id, { hook_event_name = "SessionEnd" }, owner)
      end
    end)
    M.untrack(id)
  end
end

function M.track(id, info)
  local existing = tracked[id]
  tracked[id] = existing or { owners = {} }
  sequence = sequence + 1
  local key = info.agent_key and ("agent:" .. info.agent_key) or ("tab:" .. tostring(info.tab))
  local owner = {
    root = id,
    -- The thread the launch opened: what its terminal is wound down by, after
    -- its TUI moved to another (`root`).
    launch_id = id,
    key = key,
    tab = info.tab,
    agent_key = info.agent_key,
    cwd = info.cwd,
    kind = info.kind,
    instance = info.instance,
    sequence = sequence,
  }
  add_owner(id, key, owner)
  if not unsubscribe then
    unsubscribe = M._server().listen(M.handle)
  end
  dispatch(id, { hook_event_name = "SessionStart", source = "startup" }, owner)
  if not existing then
    subscribe(id)
  end
end

function M.untrack(id, opts)
  if not opts then
    -- A server-side close removes the thread and its descendants.
    tracked[id] = nil
    for thread, entry in pairs(tracked) do
      if entry.parent == id then
        M.untrack(thread)
      end
    end
  end
  for thread, entry in pairs(tracked) do
    for key, owner in pairs(entry.owners) do
      local matches = true
      if opts and opts.agent_key then
        matches = owner.agent_key == opts.agent_key
      elseif opts and opts.tab then
        matches = owner.tab == opts.tab and not owner.agent_key
      elseif opts and opts.instance then
        matches = owner.instance == opts.instance
      end
      if (owner.root == id or owner.launch_id == id) and matches then
        entry.owners[key] = nil
      end
    end
    if next(entry.owners) == nil then
      tracked[thread] = nil
    end
  end
  if next(tracked) == nil and unsubscribe then
    unsubscribe()
    unsubscribe = nil
  end
end

function M.get(id)
  -- MCP requests identify only a thread: prefer its most recent surviving
  -- attachment. Live events are delivered to every attachment.
  local latest
  each_owner(id, function(owner)
    if not latest or owner.sequence > latest.sequence then
      latest = owner
    end
  end)
  return latest
end

function M._reset()
  tracked, sequence, recent = {}, 0, {}
  if unsubscribe then
    unsubscribe()
    unsubscribe = nil
  end
end

return M
