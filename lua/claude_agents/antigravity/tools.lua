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

local common = require("claude_agents.opencode.tools")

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

---@param text string|nil
---@return string[]
local function split_lines(text)
  if type(text) ~= "string" or text == "" then
    return {}
  end
  local normalized = text:gsub("\r\n", "\n")
  if normalized:sub(-1) == "\n" then
    normalized = normalized:sub(1, -2)
  end
  local out = {}
  for line in (normalized .. "\n"):gmatch("(.-)\n") do
    out[#out + 1] = line
  end
  return out
end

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

---Build a Claude-shaped `structuredPatch` hunk list from before/after strings.
---@param old_text string|nil
---@param new_text string|nil
---@param start_line integer|nil 1-based line number where the edit starts.
---@return table[]
function M.structured_patch(old_text, new_text, start_line)
  local old_lines = split_lines(old_text)
  local new_lines = split_lines(new_text)
  if #old_lines == 0 and #new_lines == 0 then
    return {}
  end
  local lines = {}
  for _, line in ipairs(old_lines) do
    lines[#lines + 1] = "-" .. line
  end
  for _, line in ipairs(new_lines) do
    lines[#lines + 1] = "+" .. line
  end
  local line_no = tonumber(start_line) or 1
  return {
    {
      oldStart = #old_lines > 0 and line_no or 0,
      oldLines = #old_lines,
      newStart = #new_lines > 0 and line_no or 0,
      newLines = #new_lines,
      lines = lines,
    },
  }
end

---Compute a real line-by-line `structuredPatch` between two full-file strings
---(used when `write_file` overwrites a file whose prior content is known).
---Uses `vim.diff` when running inside Neovim and a clean prefix/suffix fallback
---in pure-Lua test runners.
---@param old_text string
---@param new_text string
---@return table[]
function M.diff_patch(old_text, new_text)
  local old_lines = split_lines(old_text)
  local new_lines = split_lines(new_text)
  if type(vim.diff) == "function" then
    local norm_old = table.concat(old_lines, "\n") .. (#old_lines > 0 and "\n" or "")
    local norm_new = table.concat(new_lines, "\n") .. (#new_lines > 0 and "\n" or "")
    local ok, indices = pcall(vim.diff, norm_old, norm_new, { result_type = "indices" })
    if ok and type(indices) == "table" then
      local hunks = {}
      for _, h in ipairs(indices) do
        local old_start, old_count, new_start, new_count = h[1], h[2], h[3], h[4]
        local lines = {}
        for i = old_start, old_start + old_count - 1 do
          lines[#lines + 1] = "-" .. (old_lines[i] or "")
        end
        for i = new_start, new_start + new_count - 1 do
          lines[#lines + 1] = "+" .. (new_lines[i] or "")
        end
        hunks[#hunks + 1] = {
          oldStart = old_start,
          oldLines = old_count,
          newStart = new_start,
          newLines = new_count,
          lines = lines,
        }
      end
      return hunks
    end
  end

  -- Pure-Lua fallback: trim common prefix and suffix so unchanged lines are
  -- never counted as added/removed.
  local prefix = 0
  while prefix < #old_lines and prefix < #new_lines and old_lines[prefix + 1] == new_lines[prefix + 1] do
    prefix = prefix + 1
  end
  local suffix = 0
  while
    suffix < (#old_lines - prefix)
    and suffix < (#new_lines - prefix)
    and old_lines[#old_lines - suffix] == new_lines[#new_lines - suffix]
  do
    suffix = suffix + 1
  end
  local old_count = #old_lines - prefix - suffix
  local new_count = #new_lines - prefix - suffix
  if old_count == 0 and new_count == 0 then
    return {}
  end

  -- Bounded LCS diff in pure Lua so test runners without `vim.diff` produce
  -- accurate line-level hunks rather than counting unchanged interior lines.
  if old_count * new_count <= 100000 then
    local dp = {}
    for i = 0, old_count do
      dp[i] = {}
      dp[i][0] = 0
    end
    for j = 1, new_count do
      dp[0][j] = 0
    end
    for i = 1, old_count do
      local oi = old_lines[prefix + i]
      for j = 1, new_count do
        if oi == new_lines[prefix + j] then
          dp[i][j] = dp[i - 1][j - 1] + 1
        elseif dp[i - 1][j] >= dp[i][j - 1] then
          dp[i][j] = dp[i - 1][j]
        else
          dp[i][j] = dp[i][j - 1]
        end
      end
    end
    local ops = {}
    local i, j = old_count, new_count
    while i > 0 or j > 0 do
      if i > 0 and j > 0 and old_lines[prefix + i] == new_lines[prefix + j] then
        ops[#ops + 1] = { kind = "eq", old_i = prefix + i, new_j = prefix + j }
        i = i - 1
        j = j - 1
      elseif j > 0 and (i == 0 or dp[i][j - 1] >= dp[i - 1][j]) then
        ops[#ops + 1] = { kind = "add", text = new_lines[prefix + j], old_i = prefix + i, new_j = prefix + j }
        j = j - 1
      else
        ops[#ops + 1] = { kind = "del", text = old_lines[prefix + i], old_i = prefix + i, new_j = prefix + j }
        i = i - 1
      end
    end
    local hunks = {}
    local cur = nil
    for k = #ops, 1, -1 do
      local op = ops[k]
      if op.kind == "eq" then
        if cur then
          hunks[#hunks + 1] = cur
          cur = nil
        end
      else
        if not cur then
          cur = {
            oldStart = op.old_i,
            oldLines = 0,
            newStart = op.new_j,
            newLines = 0,
            lines = {},
          }
        end
        if op.kind == "del" then
          cur.oldLines = cur.oldLines + 1
          cur.lines[#cur.lines + 1] = "-" .. op.text
        else
          cur.newLines = cur.newLines + 1
          cur.lines[#cur.lines + 1] = "+" .. op.text
        end
      end
    end
    if cur then
      hunks[#hunks + 1] = cur
    end
    return hunks
  end

  local lines = {}
  for i = prefix + 1, #old_lines - suffix do
    lines[#lines + 1] = "-" .. old_lines[i]
  end
  for i = prefix + 1, #new_lines - suffix do
    lines[#lines + 1] = "+" .. new_lines[i]
  end
  return {
    {
      oldStart = old_count > 0 and (prefix + 1) or prefix,
      oldLines = old_count,
      newStart = new_count > 0 and (prefix + 1) or prefix,
      newLines = new_count,
      lines = lines,
    },
  }
end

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

---Whether a `write_file` call creates a user-facing Markdown artifact (e.g. a
---plan or report).
---@param raw_name string|nil
---@param args table
---@return boolean
function M.is_plan_artifact(raw_name, args)
  if raw_name ~= "write_file" or type(args) ~= "table" then
    return false
  end
  local meta = args.ArtifactMetadata
  if type(meta) ~= "table" or meta.UserFacing == false then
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
    input.file_path = common.absolute(args.Path, cwd)
    local start_line = tonumber(args.StartLine)
    local end_line = tonumber(args.EndLine)
    if start_line then
      input.offset = start_line
      if end_line and end_line >= start_line then
        input.limit = end_line - start_line + 1
      end
    end
  elseif mapped == "Edit" then
    input.file_path = common.absolute(args.Path, cwd)
    input.old_string = args.Target
    input.new_string = args.Replacement
  elseif mapped == "Write" then
    input.file_path = common.absolute(args.Path, cwd)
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
  elseif normalized.name == "Bash" then
    local output = text:match("Command output:\n(.*)$") or text
    return {
      stdout = output,
      stderr = "",
      interrupted = false,
    }, text, false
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
