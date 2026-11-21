---Translate notifications from the owned Codex server into shared hook events.
local logger = require("claude_agents.logger")
local tools = require("claude_agents.codex.tools")
local M = {}
M._server = function()
  return require("claude_agents.codex.server")
end
M._dispatch = function(event, tab, agent_key)
  require("claude_agents.live_cursor").dispatch(event, tab, agent_key)
end
local tracked, unsubscribe, sequence = {}, nil, 0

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
    local event = {
      session_id = owner.root,
      cwd = owner.cwd,
      codex = true,
      transcript_path = "codex://" .. owner.root .. ".jsonl",
      agent_id = id ~= owner.root and id or nil,
    }
    for key, value in pairs(fields) do
      event[key] = value
    end
    local ok, err = pcall(M._dispatch, event, owner.tab, owner.agent_key)
    if not ok then
      logger.debug("codex", "dispatch failed:", tostring(err))
    end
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

local function subscribe(id)
  local entry = tracked[id]
  M._server().request("thread/resume", { threadId = id, excludeTurns = true }, function(err, result)
    if tracked[id] ~= entry then
      return
    end
    if err then
      logger.debug("codex", "could not follow thread", id, err)
    elseif type(result) == "table" and type(result.thread) == "table" then
      M.handle("thread/status/changed", { threadId = id, status = result.thread.status })
    end
  end)
end

local function child(parent, id)
  if type(id) ~= "string" or id == parent then
    return
  end
  local existing = tracked[id]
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
  if entry.kind ~= "tab" or type(markdown) ~= "string" or markdown == "" then
    return
  end
  local view = require("claude_agents.plan_view")
  if view.is_enabled == nil or view.is_enabled() then
    view.show(markdown, entry.tab)
  end
end

function M.handle(method, params)
  params = params or {}
  if method == "claude_agents/connected" then
    for id in pairs(tracked) do
      subscribe(id)
    end
    return
  elseif method == "claude_agents/closed" then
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
    local calls = tools.calls(item, M.get(id).cwd)
    if type(item.id) == "string" and calls[1] then
      -- What an approval request for this item is about: it names only the
      -- item, while the item's calls are reported as `<item id>[:<n>]`.
      entry.items = entry.items or {}
      entry.items[item.id] = calls[1]
    end
    for _, call in ipairs(calls) do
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
    entry.items = nil
    local status = (params.turn or {}).status
    each_owner(id, function(owner)
      if id ~= owner.root then
        dispatch(id, { hook_event_name = "SubagentStop" }, owner)
      elseif status == "interrupted" then
        if owner.kind == "tab" then
          require("claude_agents.status").note_interrupt(owner.tab)
        end
        if package.loaded["claude_agents.agents.model"] then
          require("claude_agents.agents.model").note_interrupt(owner.root)
        end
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
  local owner = {
    root = id,
    tab = info.tab,
    agent_key = info.agent_key,
    cwd = info.cwd,
    kind = info.kind,
    instance = info.instance,
    sequence = sequence,
  }
  local key = info.agent_key and ("agent:" .. info.agent_key) or ("tab:" .. tostring(info.tab))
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
      if owner.root == id and matches then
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
  tracked, sequence = {}, 0
  if unsubscribe then
    unsubscribe()
    unsubscribe = nil
  end
end

return M
