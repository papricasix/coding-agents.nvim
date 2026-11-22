---@brief [[
--- Antigravity's tools and transcript records in the shared Claude-shaped
--- vocabulary used by live_cursor, status, and the agents view.
---
--- Antigravity uses snake_case tool names (`read_file`, `edit_file`,
--- `write_file`, `run_command`, `invoke_subagent`, `ask_question`,
--- `call_mcp_tool`, …) with PascalCase argument keys (`Path`, `Target`,
--- `Replacement`, `Content`, `CommandLine`, …). Compact `transcript.jsonl` also
--- double-encodes argument values as JSON strings, whereas
--- `transcript_full.jsonl` stores native JSON values.
---@brief ]]
---@module 'claude_agents.antigravity.tools'

local hunks = require("claude_agents.hunks")

local M = {}

--- Antigravity tool name -> Claude Code tool name, for the tools that have a
--- counterpart (1.5.13). The CLI's others (`manage_task`, `send_message`,
--- `schedule`, `define_subagent`, `manage_subagents`, `run_workflow`, `swarm`,
--- `list_resources`, `read_resource`) keep their own names and arguments.
M.NAMES = {
  read_file = "Read",
  edit_file = "Edit",
  write_file = "Write",
  run_command = "Bash",
  invoke_subagent = "Task",
  ask_question = "AskUserQuestion",
  search_web = "WebSearch",
}

--- A result's `error` when the user answered a permission prompt with "No"
--- (`permission check failed for <tool> "<arg>": user denied permission …`), and
--- what every refused call's error starts with, a rule's refusal included.
local USER_DENIED = "user denied permission"
local REFUSED = "permission check failed"

--- An `Edit`'s `originalFile` is kept up to this size, as Claude Code keeps it.
local ORIGINAL_FILE_MAX = 10 * 1024

---Unwrap compact `transcript.jsonl` argument values when they are double-encoded
---JSON strings (e.g. `"\"/path\""`, `"10"`, `"true"`). Leaves normal
---`transcript_full.jsonl` values untouched.
---@param value any
---@param compact boolean|nil
---@return any
function M.unwrap_arg(value, compact)
  if not compact or type(value) ~= "string" then
    return value
  end
  local trimmed = value:match("^%s*(.-)%s*$")
  if trimmed == "" then
    return value
  end
  local first = trimmed:sub(1, 1)
  if
    first == '"'
    or first == "{"
    or first == "["
    or trimmed == "true"
    or trimmed == "false"
    or trimmed:match("^%-?%d+%.?%d*$")
  then
    local ok, decoded = pcall(vim.json.decode, trimmed)
    if ok and decoded ~= nil then
      return decoded
    end
  end
  return value
end

---Decode an Antigravity `tool_calls[*].args` map.
---@param args table|nil
---@param compact boolean|nil True when reading compact `transcript.jsonl`.
---@return table
function M.decode_args(args, compact)
  local out = {}
  if type(args) ~= "table" then
    return out
  end
  for key, value in pairs(args) do
    out[key] = M.unwrap_arg(value, compact)
  end
  return out
end

-- Hunks from before/after text, in the module's own names (see `claude_agents.hunks`):
-- an edit known only as target and replacement at a line, a write whose prior
-- content is known diffed line by line.
M.structured_patch = hunks.structured_patch
M.diff_patch = hunks.diff_patch

---Extract the raw file text from a whole-file `read_file` result (returns nil
---for partial or truncated reads).
---@param text string|nil
---@return string|nil
function M.extract_read_content(text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  if text:find("Partial read", 1, true) then
    return nil
  end
  local s, e, total = text:match("Showing lines (%d+)%-(%d+) of (%d+)")
  if not s or tonumber(s) ~= 1 or tonumber(e) ~= tonumber(total) then
    return nil
  end
  local body = text:match("Showing lines %d+%-%d+ of %d+\n(.*)$")
  if not body then
    return nil
  end
  local out = {}
  for line in (body .. "\n"):gmatch("(.-)\n") do
    local content = line:match("^%d+: ?(.*)$")
    if content ~= nil then
      out[#out + 1] = content
    end
  end
  if #out ~= tonumber(total) then
    return nil
  end
  return table.concat(out, "\n") .. "\n"
end

---A `read_file` result in Claude Code's `Read` shape (`file.startLine`,
---`numLines`, `totalLines`, `content`): what the agents view draws a read row
---from, highlights the read window by, and — for a read of the whole file —
---anchors a reconstruction on. The CLI answers "Showing lines S-E of T" then one
---"N: text" line per line read (1.5.13); a "Partial read" anchors nothing.
---@param text string|nil The result, timestamps stripped.
---@param file_path string|nil
---@return table|nil
function M.read_result(text, file_path)
  if type(text) ~= "string" or type(file_path) ~= "string" then
    return nil
  end
  local s, e, total = text:match("lines (%d+)%-(%d+) of (%d+)")
  if not s then
    return nil
  end
  local lines = {}
  local body = text:match("lines %d+%-%d+ of %d+[^\n]*\n(.*)$") or ""
  for line in (body .. "\n"):gmatch("(.-)\n") do
    local content = line:match("^%d+: ?(.*)$")
    if content ~= nil then
      lines[#lines + 1] = content
    end
  end
  local start_line = tonumber(s)
  return {
    filePath = file_path,
    content = #lines > 0 and (table.concat(lines, "\n") .. "\n") or "",
    startLine = start_line,
    numLines = math.max(tonumber(e) - start_line + 1, 0),
    totalLines = tonumber(total),
    truncatedByTokenCap = text:find("Partial read", 1, true) ~= nil or nil,
  }
end

---Answers to `ask_question` in Claude Code's `AskUserQuestion` shape, which is
---also what makes an answer count as the user's reply (a bare flag settles on
---it). The CLI answers one "A<n>: <answer>" line per question (1.5.13); a
---written-in answer may run over several lines.
---@param questions table|nil The call's questions.
---@param text string|nil The result, timestamps stripped.
---@return table<string, string>|nil answers By question text; nil when none is answered.
function M.question_answers(questions, text)
  if type(questions) ~= "table" or type(text) ~= "string" then
    return nil
  end
  local answers, current, found = {}, nil, false
  for line in (text .. "\n"):gmatch("(.-)\n") do
    local n, answer = line:match("^A(%d+): ?(.*)$")
    local question = n and questions[tonumber(n)]
    if type(question) == "table" and type(question.question) == "string" then
      current = question.question
      answers[current] = answer
      found = true
    elseif n then
      current = nil
    elseif current then
      answers[current] = answers[current] .. "\n" .. line
    end
  end
  if not found then
    return nil
  end
  for key, value in pairs(answers) do
    answers[key] = value:gsub("\n+$", "")
  end
  return answers
end

---When a call's result came back, as UTC ISO-8601: the step's last
---"Completed At:" line (local time with its offset), else its `created_at` —
---which is when the call started (1.5.13), so an answer would date to the
---question. Claude Code dates a result line by when it arrived.
---@param step table A `GENERIC` step.
---@return string|nil
function M.completed_at(step)
  if type(step) ~= "table" then
    return nil
  end
  local content = type(step.content) == "string" and step.content or ""
  local last
  for stamp in content:gmatch("Completed At: (%S+)") do
    last = stamp
  end
  local y, mo, d, h, mi, s, sign, oh, om = (last or ""):match(
    "^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)%.?%d*([%+%-])(%d%d):?(%d%d)$"
  )
  if not y then
    return step.created_at
  end
  local transcript = require("claude_agents.agents.transcript")
  local local_time =
    transcript._civil_to_epoch(tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(s))
  local offset = (tonumber(oh) * 3600 + tonumber(om) * 60) * (sign == "-" and -1 or 1)
  return os.date("!%Y-%m-%dT%H:%M:%SZ", local_time - offset)
end

---The `[Message]` envelope of a `SYSTEM_MESSAGE` step: who sent it (`system`,
---a conversation, a background task `<conversation>/task-<n>`), when, and what.
---@param content string|nil
---@return { timestamp: string|nil, sender: string, content: string }|nil
function M.system_message(content)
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

---A local path from a `file://` URI: Unix `file:///path` and Windows
---`file:///C:/path`, percent-escapes undone.
---@param uri string|nil
---@return string|nil
function M.uri_to_path(uri)
  if type(uri) ~= "string" or uri == "" then
    return nil
  end
  local path = uri:gsub("^file:///([A-Za-z]:)", "%1"):gsub("^file://", "")
  return (path:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

---A command that outlived its `WaitMsBeforeAsync` and runs on in the
---background. Its result step is written once, `status: RUNNING` (1.5.13):
---"Tool is running as a background task with task id: <conversation>/task-<n>",
---"Task logs are available at: file://…/tasks/task-<n>.log", and, when it had
---printed something, "Log output:" with it.
---@param text string|nil The result, timestamps stripped.
---@return { id: string, path: string|nil, output: string }|nil id: `task-<n>`, unique within the conversation.
function M.background_task(text)
  if type(text) ~= "string" then
    return nil
  end
  local full = text:match("running as a background task with task id: (%S+)")
  if not full then
    return nil
  end
  return {
    id = full:match("([^/]+)$"),
    path = M.uri_to_path(text:match("Task logs are available at: (%S+)")),
    output = text:match("\nLog output:\n(.*)$") or "",
  }
end

---How a background task ended, from the message the CLI sends the
---conversation (sender `<conversation>/task-<n>`; 1.5.13): "finished with
---result:" and the command's exit, or "was canceled with result:" when it was
---killed (`manage_task` `kill`).
---@param sender string|nil
---@param content string|nil
---@return { id: string, status: "completed"|"failed"|"killed", exit_code: integer|nil }|nil
function M.task_end(sender, content)
  local id = type(sender) == "string" and sender:match("^[^/]+/(task%-%d+)$") or nil
  if not id or type(content) ~= "string" then
    return nil
  end
  if content:find(" was canceled with result:", 1, true) then
    return { id = id, status = "killed" }
  end
  if not content:find(" finished with result:", 1, true) then
    return nil
  end
  local code = tonumber(content:match("Command exited with code (%-?%d+)"))
  return { id = id, status = (code and code ~= 0) and "failed" or "completed", exit_code = code }
end

---Parse `"starting at line N"` from Antigravity's `edit_file` result text.
---@param content string|nil
---@return integer|nil
function M.edit_start_line(content)
  if type(content) ~= "string" then
    return nil
  end
  return tonumber(content:match("starting at line (%d+)"))
end

---A file's text after `edit_file`: every occurrence of the target is replaced
---(`Made 2 replacements in …`).
---@param text string|nil
---@param old_string string|nil
---@param new_string string|nil
---@return string|nil after nil when the text is unknown or the target is not in it.
function M.apply_edit(text, old_string, new_string)
  if type(text) ~= "string" or type(old_string) ~= "string" or old_string == "" or type(new_string) ~= "string" then
    return nil
  end
  local out, from, found = {}, 1, false
  while true do
    local s, e = text:find(old_string, from, true)
    if not s then
      break
    end
    found = true
    out[#out + 1] = text:sub(from, s - 1)
    out[#out + 1] = new_string
    from = e + 1
  end
  if not found then
    return nil
  end
  out[#out + 1] = text:sub(from)
  return table.concat(out)
end

---What a file holds once a call has succeeded, as far as the conversation's
---own record says: a whole read's text, a write's content, an edit applied to
---text already known. nil when the record does not determine it.
---@param normalized { name: string, input: table, append: boolean|nil }
---@param prev string|nil What the conversation knew the file to hold before.
---@param result_text string|nil The call's result, timestamps stripped.
---@return string|nil
function M.after_content(normalized, prev, result_text)
  local input = normalized.input or {}
  if normalized.name == "Read" then
    return M.extract_read_content(result_text) or prev
  elseif normalized.name == "Write" then
    local written = type(input.content) == "string" and input.content or ""
    if normalized.append then
      return type(prev) == "string" and (prev .. written) or nil
    end
    return written
  elseif normalized.name == "Edit" then
    return type(prev) == "string" and M.apply_edit(prev, input.old_string, input.new_string) or nil
  end
  return prev
end

---How a failed call was refused, in Claude Code's `toolDenialKind` words.
---@param err string|nil The result step's error.
---@return "user-rejected"|"permission-rule"|nil kind nil when it was not a refusal.
function M.denial_kind(err)
  if type(err) ~= "string" then
    return nil
  end
  if err:find(USER_DENIED, 1, true) then
    return "user-rejected"
  elseif err:find(REFUSED, 1, true) then
    return "permission-rule"
  end
  return nil
end

---Strip Antigravity's `<USER_REQUEST>...</USER_REQUEST>` envelope (and trailing
---`<ADDITIONAL_METADATA>` / `<USER_SETTINGS_CHANGE>` blocks) from a `USER_INPUT`
---step's content.
---@param content string|nil
---@return string
function M.strip_user_request(content)
  if type(content) ~= "string" then
    return ""
  end
  local inner = content:match("<USER_REQUEST>%s*(.-)%s*</USER_REQUEST>")
  if inner then
    return inner
  end
  return (content:gsub("<ADDITIONAL_METADATA>.*</ADDITIONAL_METADATA>", ""):match("^%s*(.-)%s*$") or "")
end

---Extract `{ conversation_id, transcript_path }` from an `invoke_subagent`
---`GENERIC` result step's content.
---@param content string|nil
---@return { conversation_id: string, transcript_path: string|nil }|nil
function M.parse_subagent_result(content)
  if type(content) ~= "string" then
    return nil
  end
  local id = content:match('"conversationId"%s*:%s*"([^"]+)"')
  if not id then
    return nil
  end
  local uri = content:match('"logAbsoluteUri"%s*:%s*"([^"]+)"')
  local path = uri and uri:gsub("^file://", "") or nil
  return { conversation_id = id, transcript_path = path }
end

---Strip Antigravity's `"Created At: ...\nCompleted At: ...\n"` prefix from a
---`GENERIC` tool result step.
---@param content string|nil
---@return string
function M.strip_result_timestamps(content)
  if type(content) ~= "string" then
    return ""
  end
  local cleaned = content
  while true do
    local next_text, count = cleaned:gsub("^Created At:[^\n]*\nCompleted At:[^\n]*\n", "", 1)
    if count == 0 then
      break
    end
    cleaned = next_text
  end
  return cleaned
end

---Whether a call writes or edits a Markdown artifact that asks for the user's
---feedback (`ArtifactMetadata.RequestFeedback`): a plan waiting for an answer,
---the counterpart of Claude Code's `ExitPlanMode`. The turn then ends in
---`reviewing`. Artifacts that ask nothing (a walkthrough, a task list) are not
---plans.
---@param raw_name string|nil
---@param args table
---@return boolean
function M.is_plan_artifact(raw_name, args)
  if (raw_name ~= "write_file" and raw_name ~= "edit_file") or type(args) ~= "table" then
    return false
  end
  local meta = args.ArtifactMetadata
  if type(meta) ~= "table" or meta.RequestFeedback ~= true or meta.UserFacing == false then
    return false
  end
  return type(args.Path) == "string" and args.Path:lower():sub(-3) == ".md"
end

---Normalize one Antigravity tool call into `{ name, input, raw_name, args }`.
---@param raw_name string|nil
---@param raw_args table|nil
---@param cwd string|nil
---@param opts { compact: boolean|nil }|nil
---@return { name: string, input: table, raw_name: string, args: table, is_plan: boolean, overwrite: boolean|nil, append: boolean|nil }
function M.call(raw_name, raw_args, cwd, opts)
  local tool = type(raw_name) == "string" and raw_name or "tool"
  local args = M.decode_args(raw_args, opts and opts.compact)

  if tool == "call_mcp_tool" then
    local server = type(args.ServerName) == "string" and args.ServerName or "mcp"
    local mtool = type(args.ToolName) == "string" and args.ToolName or "tool"
    local mcp_args = type(args.Arguments) == "table" and args.Arguments or {}
    return {
      name = "mcp__" .. server .. "__" .. mtool,
      input = mcp_args,
      raw_name = tool,
      args = args,
      is_plan = false,
    }
  end

  local mapped = M.NAMES[tool] or tool
  local input = {}

  if mapped == "Read" then
    input.file_path = hunks.absolute(args.Path, cwd)
    local start_line = tonumber(args.StartLine)
    local end_line = tonumber(args.EndLine)
    if start_line then
      input.offset = start_line
      if end_line and end_line >= start_line then
        input.limit = end_line - start_line + 1
      end
    end
  elseif mapped == "Edit" then
    input.file_path = hunks.absolute(args.Path, cwd)
    input.old_string = args.Target
    input.new_string = args.Replacement
  elseif mapped == "Write" then
    input.file_path = hunks.absolute(args.Path, cwd)
    input.content = args.Content
  elseif mapped == "Bash" then
    input.command = args.CommandLine
    if type(args.toolSummary) == "string" and args.toolSummary ~= "" then
      input.description = args.toolSummary
    end
  elseif mapped == "Task" then
    input.subagent_type = args.TypeName or "Antigravity"
    input.description = args.Role or args.TypeName
    input.prompt = args.Prompt
  elseif mapped == "AskUserQuestion" then
    input.questions = args.questions
  elseif mapped == "WebSearch" then
    input.query = args.query
  else
    for key, value in pairs(args) do
      input[key] = value
    end
  end

  return {
    name = mapped,
    input = input,
    raw_name = tool,
    args = args,
    overwrite = mapped == "Write" and args.Overwrite == true or false,
    append = mapped == "Write" and args.Append == true or false,
    is_plan = M.is_plan_artifact(tool, args),
  }
end

---Build a Claude-shaped `toolUseResult` for a completed tool call.
---
---A file tool's patch is a real line diff when the conversation knows what the
---file held before the call (`prev_content`: an earlier whole read or write of
---it). Without that, an edit is one hunk of its target and replacement at the
---line the result names, and a write over an existing file counts its content
---as added: what the file held before is in no record.
---@param normalized { name: string, input: table, overwrite: boolean|nil, append: boolean|nil }
---@param result_step table|nil The paired `GENERIC` step from `transcript_full.jsonl`.
---@param prev_content string|nil What the file held before the call, when known.
---@return any tool_use_result
---@return string content_text
---@return boolean is_error
function M.result(normalized, result_step, prev_content)
  local raw_content = result_step and result_step.content or ""
  local text = M.strip_result_timestamps(raw_content)
  local step_error = result_step ~= nil and type(result_step.error) == "string" and result_step.error ~= ""
  local is_error = result_step ~= nil and (result_step.status == "ERROR" or step_error)

  if is_error and result_step then
    local err_msg = step_error and result_step.error or text
    return err_msg, err_msg, true
  end

  local input = normalized.input or {}
  if normalized.name == "Edit" then
    local after = M.apply_edit(prev_content, input.old_string, input.new_string)
    local known = type(prev_content) == "string" and after ~= nil
    return {
      filePath = input.file_path,
      oldString = input.old_string,
      newString = input.new_string,
      originalFile = (known and #prev_content <= ORIGINAL_FILE_MAX) and prev_content or nil,
      structuredPatch = known and M.diff_patch(prev_content, after)
        or M.structured_patch(input.old_string, input.new_string, M.edit_start_line(text)),
    },
      text,
      false
  elseif normalized.name == "Write" then
    local content = type(input.content) == "string" and input.content or ""
    local known = type(prev_content) == "string"
    if normalized.append then
      return {
        type = "update",
        filePath = input.file_path,
        content = known and (prev_content .. content) or nil,
        structuredPatch = known and M.diff_patch(prev_content, prev_content .. content)
          or M.structured_patch(nil, content, 1),
      },
        text,
        false
    elseif normalized.overwrite then
      -- `update`, not `create`: the file was there. The result's own words are
      -- "Created file." either way.
      return {
        type = "update",
        filePath = input.file_path,
        originalFile = (known and #prev_content <= ORIGINAL_FILE_MAX) and prev_content or nil,
        content = content,
        structuredPatch = known and M.diff_patch(prev_content, content) or M.structured_patch(nil, content, 1),
      },
        text,
        false
    end
    return {
      type = "create",
      filePath = input.file_path,
      content = content,
      structuredPatch = M.structured_patch(nil, content, 1),
    },
      text,
      false
  elseif normalized.name == "Read" then
    local file = M.read_result(text, input.file_path)
    if file then
      return { type = "text", file = file }, text, false
    end
  elseif normalized.name == "Bash" then
    local task = result_step and result_step.status == "RUNNING" and M.background_task(text) or nil
    if task then
      -- Claude Code's background launch: the task id, and the sentence naming
      -- where its output goes, which is how the agents view finds the file.
      return {
        stdout = task.output,
        stderr = "",
        interrupted = false,
        backgroundTaskId = task.id,
      },
        "Command running in background with ID: "
          .. task.id
          .. "."
          .. (task.path and (" Output is being written to: " .. task.path) or ""),
        false
    end
    local output = text:match("Command output:\n(.*)$")
    if not output then
      output = text:find("No output from the command", 1, true) and "" or text
    end
    -- A command that exits non-zero is a failed call, as in Claude Code's own
    -- transcripts; its output stays (the CLI marks the step `DONE` either way).
    local code = tonumber(text:match("Command exited with code (%-?%d+)"))
    return {
      stdout = output,
      stderr = "",
      interrupted = false,
    }, text, code ~= nil and code ~= 0
  elseif normalized.name == "AskUserQuestion" then
    local answers = M.question_answers(input.questions, text)
    if answers then
      return { questions = input.questions, answers = answers }, text, false
    end
  elseif normalized.name == "Task" then
    local sub = M.parse_subagent_result(raw_content)
    if sub then
      return {
        isAsync = true,
        status = "async_launched",
        agentId = sub.conversation_id,
        description = normalized.input.description,
      },
        text,
        false
    end
  end

  return text, text, false
end

return M
