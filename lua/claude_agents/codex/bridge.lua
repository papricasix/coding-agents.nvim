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
local tracked, unsubscribe = {}, nil

local function dispatch(id, fields)
  local entry = tracked[id]
  if not entry then
    return
  end
  local event = {
    session_id = entry.root,
    cwd = entry.cwd,
    codex = true,
    transcript_path = "codex://" .. entry.root .. ".jsonl",
    agent_id = id ~= entry.root and id or nil,
  }
  for key, value in pairs(fields) do
    event[key] = value
  end
  local ok, err = pcall(M._dispatch, event, entry.tab, entry.agent_key)
  if not ok then
    logger.debug("codex", "dispatch failed:", tostring(err))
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
  if type(id) ~= "string" or tracked[id] then
    return
  end
  local entry = vim.deepcopy(tracked[parent])
  entry.parent, entry.waiting = parent, nil
  tracked[id] = entry
  subscribe(id)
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
    for id, entry in pairs(tracked) do
      if id == entry.root then
        dispatch(id, { hook_event_name = "StopFailure" })
      end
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
    if id == entry.root then
      dispatch(id, { hook_event_name = "UserPromptSubmit" })
    end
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
    for _, call in ipairs(tools.calls(item, entry.cwd)) do
      dispatch(id, {
        hook_event_name = method == "item/started" and "PreToolUse" or "PostToolUse",
        tool_name = call.name,
        tool_use_id = call.id,
        tool_input = call.input,
        tool_response = call.result,
      })
    end
    if item.type == "plan" and method == "item/completed" then
      show_plan(entry, item.text)
    end
  elseif method == "thread/status/changed" then
    local status = type(params.status) == "table" and params.status or {}
    local waiting = false
    for _, flag in ipairs(status.activeFlags or {}) do
      waiting = waiting or flag == "waitingOnApproval" or flag == "waitingOnUserInput"
    end
    if waiting then
      entry.waiting = true
      dispatch(id, { hook_event_name = "PermissionRequest" })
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
    dispatch(id, {
      hook_event_name = "PermissionRequest",
      tool_use_id = params.itemId,
      tool_name = method == "item/tool/requestUserInput" and "AskUserQuestion" or nil,
      tool_input = { questions = params.questions },
    })
    -- The TUI owns the answer. Never respond to approval requests here.
  elseif method == "serverRequest/resolved" then
    if entry.waiting then
      entry.waiting = false
      dispatch(id, { hook_event_name = "PreToolUse" })
    end
  elseif method == "turn/completed" then
    entry.waiting = false
    local status = (params.turn or {}).status
    if id ~= entry.root then
      dispatch(id, { hook_event_name = "SubagentStop" })
    elseif status == "interrupted" then
      if entry.kind == "tab" then
        require("claude_agents.status").note_interrupt(entry.tab)
      end
      if package.loaded["claude_agents.agents.model"] then
        require("claude_agents.agents.model").note_interrupt(entry.root)
      end
    else
      dispatch(id, { hook_event_name = status == "failed" and "StopFailure" or "Stop" })
    end
  elseif method == "turn/plan/updated" then
    local lines = { type(params.explanation) == "string" and params.explanation or "# Plan" }
    for _, step in ipairs(params.plan or {}) do
      lines[#lines + 1] = (step.status == "completed" and "- [x] " or "- [ ] ") .. step.step
    end
    show_plan(entry, table.concat(lines, "\n"))
  elseif method == "thread/deleted" or method == "thread/closed" then
    if id == entry.root then
      dispatch(id, { hook_event_name = "SessionEnd" })
    end
    M.untrack(id)
  end
end

function M.track(id, info)
  tracked[id] = {
    root = id,
    tab = info.tab,
    agent_key = info.agent_key,
    cwd = info.cwd,
    kind = info.kind,
    instance = info.instance,
  }
  if not unsubscribe then
    unsubscribe = M._server().listen(M.handle)
  end
  dispatch(id, { hook_event_name = "SessionStart", source = "startup" })
  subscribe(id)
end

function M.untrack(id)
  for thread, entry in pairs(tracked) do
    if thread == id or entry.root == id then
      tracked[thread] = nil
    end
  end
  if next(tracked) == nil and unsubscribe then
    unsubscribe()
    unsubscribe = nil
  end
end

function M.get(id)
  return id and tracked[id] or nil
end

function M._reset()
  tracked = {}
  if unsubscribe then
    unsubscribe()
    unsubscribe = nil
  end
end

return M
