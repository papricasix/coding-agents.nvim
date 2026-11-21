---@brief [[
--- OpenCode's tools in the words the rest of the plugin speaks.
---
--- Every consumer of agent activity — status, the live cursor, the agents
--- view's panes — was written against Claude Code's tool names and input
--- fields. OpenCode's differ (`read`/`edit`/`write`/`shell`/`subagent`, with
--- `path`, `oldString`, `newString`, paths relative to the session's
--- directory), so its calls are renamed here once, rather than every consumer
--- learning a second vocabulary.
---@brief ]]
---@module 'claude_agents.opencode.tools'

local M = {}

--- OpenCode tool -> the Claude Code tool that does the same job.
M.NAMES = {
  read = "Read",
  edit = "Edit",
  write = "Write",
  patch = "Patch",
  apply_patch = "Patch",
  shell = "Bash",
  glob = "Glob",
  grep = "Grep",
  subagent = "Task",
  question = "AskUserQuestion",
  webfetch = "WebFetch",
  websearch = "WebSearch",
  todowrite = "TodoWrite",
  skill = "Skill",
}

---The Claude Code name for an OpenCode tool; unknown tools keep their own.
---@param name string|nil
---@return string|nil
function M.name(name)
  if type(name) ~= "string" then
    return nil
  end
  return M.NAMES[name] or name
end

local hunks = require("claude_agents.hunks")

-- Neutral helpers every CLI's tools use (see `claude_agents.hunks`), under the
-- names OpenCode's modules and specs know them by.
M.absolute = hunks.absolute
M.parse_patch = hunks.parse_patch
M.apply_hunks = hunks.apply_hunks
M.first_hunks = hunks.first_hunks

---An OpenCode call's input with Claude Code's field names, file paths made
---absolute against the session's directory. Fields with no counterpart are
---kept as they are.
---@param name string|nil OpenCode's tool name.
---@param input table|nil
---@param cwd string|nil
---@return table
function M.input(name, input, cwd)
  local out = {}
  for key, value in pairs(type(input) == "table" and input or {}) do
    out[key] = value
  end
  local path = out.path or out.filePath or out.file_path
  if name == "read" or name == "edit" or name == "write" then
    out.file_path = M.absolute(path, cwd)
  elseif name == "glob" or name == "grep" then
    out.path = M.absolute(out.path, cwd)
  end
  if name == "edit" then
    out.old_string = out.oldString or out.old_string
    out.new_string = out.newString or out.new_string
  elseif name == "subagent" then
    out.subagent_type = out.agent or out.subagent_type
  end
  return out
end

---The unified patch a finished edit's metadata carries: per file in V2
---(`files[] = { file, patch, … }`, as its permission request), as `diff` or
---`filediff.patch` in V1.
---@param metadata table|nil
---@return string|nil
function M.metadata_patch(metadata)
  if type(metadata) ~= "table" then
    return nil
  end
  local files = type(metadata.files) == "table" and metadata.files or nil
  if files and type(files[1]) == "table" and type(files[1].patch) == "string" then
    return files[1].patch
  end
  local filediff = type(metadata.filediff) == "table" and metadata.filediff or nil
  local patch = (filediff and filediff.patch) or metadata.diff
  return type(patch) == "string" and patch or nil
end

return M
