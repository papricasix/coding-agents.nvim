---Legacy rollout events/response items translated into the shared TurnItem shape.
local M = {}

local function text_content(parts)
  local texts = {}
  for _, part in ipairs(type(parts) == "table" and parts or {}) do
    if type(part.text) == "string" then
      texts[#texts + 1] = part.text
    end
  end
  return table.concat(texts, "\n")
end

local function decode(text)
  if type(text) == "table" then
    return text
  end
  local ok, value = pcall(vim.json.decode, text or "", { luanil = { object = true, array = true } })
  return ok and type(value) == "table" and value or {}
end

local function message(state, source, kind, text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  -- Each representation can repeat the same text. Pair occurrences across the
  -- two sources, including when their records arrive in separate tail reads.
  local key = kind .. ":" .. text
  local counts = state.messages[key] or {}
  state.messages[key] = counts
  counts[source] = (counts[source] or 0) + 1
  local other = source == "event_msg" and "response_item" or "event_msg"
  if counts[source] <= (counts[other] or 0) then
    return nil
  end
  return { type = kind, text = text, content = { { type = "text", text = text } }, summary = { text } }
end

function M.item(record, state)
  state.messages, state.calls = state.messages or {}, state.calls or {}
  local payload = record.payload or {}
  local kind = payload.type
  if record.type == "event_msg" then
    if kind == "task_started" or kind == "turn_started" then
      state.messages = {}
    elseif kind == "user_message" then
      return message(state, record.type, "userMessage", payload.message)
    elseif kind == "agent_message" then
      return message(state, record.type, "agentMessage", payload.message)
    elseif kind == "agent_reasoning" then
      return message(state, record.type, "reasoning", payload.text)
    elseif kind == "patch_apply_end" then
      return {
        type = "fileChange",
        id = payload.call_id,
        changes = payload.changes,
        status = payload.status or (payload.success == true and "completed" or "failed"),
      }
    elseif kind == "mcp_tool_call_end" then
      local invocation, result = payload.invocation or {}, payload.result or {}
      local value = result.Ok or result.ok
      return {
        type = "mcpToolCall",
        id = payload.call_id,
        server = invocation.server,
        tool = invocation.tool,
        arguments = invocation.arguments,
        result = value,
        status = (not value or value.isError or value.is_error) and "failed" or "completed",
      }
    elseif kind == "web_search_end" then
      return { type = "webSearch", id = payload.call_id, query = payload.query, action = payload.action }
    elseif kind == "sub_agent_activity" then
      local item = vim.deepcopy(payload)
      item.type = "subAgentActivity"
      return item
    end
  elseif record.type == "response_item" then
    if kind == "message" or kind == "agent_message" then
      local role = kind == "agent_message" and "assistant" or payload.role
      if role == "user" or role == "assistant" then
        local text = text_content(payload.content)
        if role == "user" then
          text = text:match("## My request for Codex:%s*(.*)") or text
          -- Model context is also stored as user input, but is not a prompt.
          if text:match("^# AGENTS%.md instructions") or text:match("^<environment_context>") then
            return nil
          end
        end
        return message(state, record.type, role == "user" and "userMessage" or "agentMessage", text)
      end
    elseif kind == "reasoning" then
      return message(state, record.type, "reasoning", text_content(payload.summary))
    elseif kind == "function_call" or kind == "local_shell_call" then
      local name = (payload.name or ""):gsub("^functions%.", "")
      local args = kind == "local_shell_call" and (payload.action or {}) or decode(payload.arguments)
      if kind == "local_shell_call" or name == "exec_command" or name == "shell" or name == "shell_command" then
        local id = payload.call_id or payload.id
        if id then
          state.calls[id] = { type = "commandExecution", id = id, command = args.cmd or args.command }
        end
      end
    elseif kind == "function_call_output" then
      local item = state.calls[payload.call_id]
      if item then
        state.calls[payload.call_id] = nil
        item.aggregatedOutput = type(payload.output) == "string" and payload.output or text_content(payload.output)
        return item
      end
    elseif kind == "web_search_call" then
      local action = payload.action or {}
      return { type = "webSearch", id = payload.call_id or payload.id, query = action.query, action = action }
    end
  end
end

return M
