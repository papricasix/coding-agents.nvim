---Codex TurnItems in the vocabulary shared by status, cursors and transcripts.
local common = require("claude_agents.opencode.tools")
local utils = require("claude_agents.utils")
local M = {}

local SHELLS = { sh = true, bash = true, zsh = true, dash = true, ksh = true, fish = true }

---The script a shell was handed, when the command is nothing but that: Codex
---runs every command as `<login shell> -lc <script>` (an argv in rollouts, the
---same joined into one string in live items), and the wrapper says nothing
---about what ran.
---@param argv string[]
---@return string|nil
local function shell_script(argv)
  if #argv ~= 3 or type(argv[3]) ~= "string" then
    return nil
  end
  local shell = (tostring(argv[1]):match("([^/\\]+)$") or ""):gsub("%.exe$", "")
  if SHELLS[shell] and tostring(argv[2]):match("^%-l?c$") then
    return argv[3]
  end
  return nil
end

---Rollout items use PascalCase and snake_case; the app-server uses camelCase.
function M.normalize(item)
  local out = {}
  for key, value in pairs(item or {}) do
    out[key:gsub("_([a-z])", string.upper)] = value
  end
  out.type = (out.type or ""):gsub("^%u", string.lower)
  out.summary = out.summary or out.summaryText
  if out.type == "fileChange" and type(out.changes) == "table" and not out.changes[1] then
    local paths, changes = {}, {}
    for path in pairs(out.changes) do
      paths[#paths + 1] = path
    end
    table.sort(paths)
    for _, path in ipairs(paths) do
      local change = out.changes[path]
      local diff = change.unified_diff or ""
      if change.type == "add" or change.type == "delete" then
        local lines = {}
        local content = change.content or ""
        if content ~= "" and content:sub(-1) ~= "\n" then
          content = content .. "\n"
        end
        for line in content:gmatch("(.-)\n") do
          lines[#lines + 1] = (change.type == "add" and "+" or "-") .. line
        end
        local header = change.type == "add" and ("@@ -0,0 +1," .. #lines .. " @@\n")
          or ("@@ -1," .. #lines .. " +0,0 @@\n")
        diff = header .. table.concat(lines, "\n")
      end
      changes[#changes + 1] = { path = path, kind = { type = change.type, move_path = change.move_path }, diff = diff }
    end
    out.changes = changes
  end
  if type(out.command) == "table" then
    local script = shell_script(out.command)
    if script then
      out.command = script
    else
      local argv = {}
      for _, arg in ipairs(out.command) do
        argv[#argv + 1] = vim.fn.shellescape(arg)
      end
      out.command = table.concat(argv, " ")
    end
  elseif type(out.command) == "string" then
    out.command = shell_script(utils.shell_split(out.command)) or out.command
  end
  if out.type == "agentMessage" and not out.text then
    local lines = {}
    for _, part in ipairs(out.content or {}) do
      if type(part.text) == "string" then
        lines[#lines + 1] = part.text
      end
    end
    out.text = table.concat(lines, "\n")
  end
  return out
end

---The text a hunk replaces and the text it puts there, context included: what
---an `Edit` call names as `old_string`/`new_string`, which the live cursor
---needs to draw the change inline.
---@param hunk table|nil A structured-patch hunk (`lines` prefixed ` `, `-`, `+`).
---@return string|nil old_string
---@return string|nil new_string
local function edit_texts(hunk)
  if type(hunk) ~= "table" or type(hunk.lines) ~= "table" then
    return nil, nil
  end
  local old, new = {}, {}
  for _, line in ipairs(hunk.lines) do
    local mark, text = line:sub(1, 1), line:sub(2)
    if mark == " " or mark == "-" then
      old[#old + 1] = text
    end
    if mark == " " or mark == "+" then
      new[#new + 1] = text
    end
  end
  return table.concat(old, "\n"), table.concat(new, "\n")
end

---One tool per changed file. Stable ids pair starts with results.
---
---A call's result is what Claude Code would record for it. A command that exits
---non-zero is `failed` in Codex's words and keeps its output, as Claude's shell
---results do; only a call the user turned down is replaced by the CLI's refusal
---text (`denied`), and a patch that did not apply records no change.
---@return table[] calls Each has id, name, input, result, `failed` and `denied`.
function M.calls(raw, cwd)
  local item = M.normalize(raw)
  local calls = {}
  local function add(name, input, result, suffix)
    calls[#calls + 1] = { id = (item.id or "") .. (suffix or ""), name = name, input = input, result = result }
  end
  if item.type == "fileChange" then
    for index, change in ipairs(item.changes or {}) do
      local destination = type(change.kind) == "table" and change.kind.move_path or nil
      local path = common.absolute(type(destination) == "string" and destination or change.path, cwd)
      local kind = type(change.kind) == "table" and change.kind.type or change.kind
      local hunks = common.first_hunks("+++ " .. (path or "file") .. "\n" .. (change.diff or "")) or {}
      local input = { file_path = path }
      if kind ~= "add" and kind ~= "delete" then
        input.old_string, input.new_string = edit_texts(hunks[1])
      end
      local result = { filePath = path, structuredPatch = hunks }
      if kind == "add" then
        local lines = {}
        for _, hunk in ipairs(hunks) do
          for _, line in ipairs(hunk.lines) do
            if line:sub(1, 1) == "+" then
              lines[#lines + 1] = line:sub(2)
            end
          end
        end
        input.content = table.concat(lines, "\n") .. (#lines > 0 and "\n" or "")
        result.content, result.type = input.content, "create"
      end
      add(kind == "add" and "Write" or "Edit", input, result, ":" .. index)
    end
  elseif item.type == "commandExecution" then
    add("Bash", { command = item.command }, { stdout = item.aggregatedOutput or "", stderr = "", interrupted = false })
  elseif item.type == "mcpToolCall" then
    add(
      "mcp__" .. (item.server or "") .. "__" .. (item.tool or ""),
      type(item.arguments) == "table" and item.arguments or {},
      item.result
    )
  elseif item.type == "webSearch" then
    add("WebSearch", { query = item.query }, item.action)
  elseif item.type == "imageView" then
    add("Read", { file_path = common.absolute(item.path, cwd) }, "")
  elseif item.type == "subAgentActivity" and item.kind == "started" then
    add("Task", { description = item.agentPath, subagent_type = "Codex" }, {
      isAsync = true,
      status = "async_launched",
      agentId = item.agentThreadId,
      description = item.agentPath,
    })
  elseif item.type == "collabAgentToolCall" then
    add("Task", { description = item.tool, prompt = item.prompt, subagent_type = "Codex" }, {
      isAsync = true,
      status = "async_launched",
      agentId = (item.receiverThreadIds or {})[1],
    })
  end
  for _, call in ipairs(calls) do
    call.failed = item.status == "failed" or item.status == "declined"
    call.denied = item.status == "declined"
    if call.denied then
      call.result = require("claude_agents.agents.transcript").REJECTION_MARKER .. "."
    elseif call.failed and item.type == "fileChange" then
      call.result = "Error: Codex could not apply the patch"
    end
  end
  return calls
end

return M
