---@brief [[
--- What every other CLI's bridge (OpenCode, Codex, Antigravity) does the same
--- way once it has turned one of that CLI's reports into a Claude hook event:
--- build the event, hand it to the consumers Claude's own hooks reach, show a
--- plan, note an interrupt. How each CLI is heard, and which conversations it
--- follows, stays in its own bridge.
---@brief ]]
---@module 'coding_agents.backend.bridge'

local M = {}

---Hand a hook event to everything Claude's own hooks reach (status, agents
---view, live cursor, plan view), as `live_cursor.dispatch` routes it. Each
---bridge points its `_dispatch` here; specs replace that field.
---@param event table
---@param tab integer|nil
---@param agent_key string|nil
function M.dispatch(event, tab, agent_key)
  require("coding_agents.live_cursor").dispatch(event, tab, agent_key)
end

---A hook event of another CLI's conversation: `session_id` the launched
---conversation, `agent_id` a subagent's own when the report is about one,
---`transcript_path` where its store serves it, `<name> = true` (the launch
---reports every state change; see `agents_view.note`), then `fields`.
---@param name string The CLI.
---@param root string The launched conversation.
---@param cwd string|nil
---@param agent_id string|nil
---@param fields table
---@return table
function M.event(name, root, cwd, agent_id, fields)
  local desc = require("coding_agents.backend").get(name)
  local event = {
    session_id = root,
    cwd = cwd,
    transcript_path = require(desc.store).path(root),
    agent_id = agent_id,
  }
  event[name] = true
  for key, value in pairs(fields) do
    event[key] = value
  end
  return event
end

---Hand an event to a bridge's `_dispatch`, logging (not raising) a failure:
---one consumer's error must not stop the bridge hearing the next report.
---@param bridge table The bridge module.
---@param name string The CLI, for the log.
---@param event table
---@param tab integer|nil
---@param agent_key string|nil
function M.send(bridge, name, event, tab, agent_key)
  local ok, err = pcall(bridge._dispatch, event, tab, agent_key)
  if not ok then
    require("coding_agents.logger").debug(name, "dispatch failed:", tostring(err))
  end
end

---Show a plan in the plan view, the way Claude's plan-mode plan is shown,
---unless the plan view is off. Only a tab's own launch has a window for it.
---@param markdown any
---@param tab integer|nil
function M.show_plan(markdown, tab)
  if type(markdown) ~= "string" or markdown == "" then
    return
  end
  pcall(function()
    local view = require("coding_agents.plan_view")
    if view.is_enabled == nil or view.is_enabled() then
      view.show(markdown, tab)
    end
  end)
end

---A turn was cancelled, which no hook reports: the tab's status (for a tab's
---own launch) and the agents view (when loaded) end it as an interrupt.
---@param tab integer|nil A tab's own launch: its tab; nil for an agent.
---@param root string|nil The launched conversation.
---@return boolean noted Whether anything took it as the end of the turn.
function M.note_interrupt(tab, root)
  local noted = false
  if tab then
    pcall(function()
      if require("coding_agents.status").note_interrupt(tab) then
        noted = true
      end
    end)
  end
  if root and package.loaded["coding_agents.agents.model"] then
    pcall(function()
      if require("coding_agents.agents.model").note_interrupt(root) then
        noted = true
      end
    end)
  end
  return noted
end

return M
