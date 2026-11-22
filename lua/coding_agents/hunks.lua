---@brief [[
--- Claude Code's `structuredPatch` hunks, built and read for every CLI whose
--- edits are shown as Claude's: `{ oldStart, oldLines, newStart, newLines,
--- lines }`, each line keeping its ` `, `+` or `-` prefix, as Claude's do.
---
--- OpenCode and Codex hand over unified diffs (`parse_patch`, `first_hunks`);
--- Antigravity hands over before/after text (`structured_patch`,
--- `diff_patch`); a Codex edit's hunk is also what its live preview needs as
--- `old_string`/`new_string` (`edit_texts`).
---@brief ]]
---@module 'coding_agents.hunks'

local M = {}

---A path made absolute against a conversation's directory; one that already
---is (or starts at `~`) is kept.
---@param path string|nil
---@param cwd string|nil
---@return string|nil
function M.absolute(path, cwd)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  if path:sub(1, 1) == "/" or path:match("^%a:[/\\]") or path:sub(1, 1) == "~" then
    return path
  end
  if type(cwd) ~= "string" or cwd == "" then
    return path
  end
  return (cwd:gsub("/+$", "")) .. "/" .. path:gsub("^%./", "")
end

---Parse a unified diff into hunks, one list per file named in it:
---`{ [path] = { { oldStart, oldLines, newStart, newLines, lines } } }`.
---@param patch string|nil
---@return table<string, table[]> files
---@return string[] order Paths in the order they appear.
function M.parse_patch(patch)
  local files, order = {}, {}
  if type(patch) ~= "string" or patch == "" then
    return files, order
  end
  local current, hunk = nil, nil
  for line in (patch .. "\n"):gmatch("(.-)\r?\n") do
    local plus = line:match("^%+%+%+ (.+)$")
    local index = line:match("^Index: (.+)$")
    if index then
      current = vim.trim(index)
      hunk = nil
    elseif plus then
      local path = vim.trim((plus:gsub("^b/", ""):gsub("\t.*$", "")))
      if path ~= "/dev/null" then
        current = path
      end
      hunk = nil
    elseif line:match("^%-%-%- ") or line:match("^=+$") then
      hunk = nil
    else
      local os_, ol, ns, nl = line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
      if os_ and current then
        hunk = {
          oldStart = tonumber(os_),
          oldLines = ol ~= "" and tonumber(ol) or 1,
          newStart = tonumber(ns),
          newLines = nl ~= "" and tonumber(nl) or 1,
          lines = {},
        }
        if not files[current] then
          files[current] = {}
          order[#order + 1] = current
        end
        table.insert(files[current], hunk)
      elseif hunk and (line:sub(1, 1) == " " or line:sub(1, 1) == "+" or line:sub(1, 1) == "-") then
        table.insert(hunk.lines, line)
      end
    end
  end
  return files, order
end

---The hunks of a patch's first file — the file, for a patch of one; nil when it
---names none.
---@param patch string|nil
---@return table[]|nil
function M.first_hunks(patch)
  local files, order = M.parse_patch(patch)
  return order[1] and files[order[1]] or nil
end

---Apply a file's hunks to its text, for the proposal a review diff shows.
---Hunks are applied by position (`oldStart`), checked against the context; a
---hunk whose context does not match is reported rather than guessed at.
---@param text string The file as it is now ("" for a new file).
---@param hunks table[]
---@return string|nil result
---@return string|nil error
function M.apply_hunks(text, hunks)
  local lines = {}
  local had_trailing_newline = text:sub(-1) == "\n"
  for line in (text .. (had_trailing_newline and "" or "\n")):gmatch("(.-)\n") do
    lines[#lines + 1] = line
  end
  if text == "" then
    lines = {}
  end
  local out = {}
  local cursor = 1
  for _, hunk in ipairs(hunks or {}) do
    local start = hunk.oldStart
    if hunk.oldLines == 0 then
      -- A pure insertion names the line after which it goes.
      start = start + 1
    end
    while cursor < start and cursor <= #lines do
      out[#out + 1] = lines[cursor]
      cursor = cursor + 1
    end
    for _, hline in ipairs(hunk.lines) do
      local mark, body = hline:sub(1, 1), hline:sub(2)
      if mark == " " or mark == "-" then
        if lines[cursor] ~= body then
          return nil, string.format("the file changed: line %d no longer reads as the proposal expects", cursor)
        end
        if mark == " " then
          out[#out + 1] = body
        end
        cursor = cursor + 1
      elseif mark == "+" then
        out[#out + 1] = body
      end
    end
  end
  while cursor <= #lines do
    out[#out + 1] = lines[cursor]
    cursor = cursor + 1
  end
  local result = table.concat(out, "\n")
  if #out > 0 and (had_trailing_newline or text == "") then
    result = result .. "\n"
  end
  return result, nil
end

---A text's lines: CRLF read as LF, a final newline not a line of its own.
---@param text string|nil
---@return string[]
function M.split_lines(text)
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

---One hunk replacing `old_text` with `new_text` at `start_line`, unchanged
---lines included: what is known of an edit when the file around it is not.
---@param old_text string|nil
---@param new_text string|nil
---@param start_line integer|nil 1-based line number where the edit starts.
---@return table[]
function M.structured_patch(old_text, new_text, start_line)
  local old_lines = M.split_lines(old_text)
  local new_lines = M.split_lines(new_text)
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

---A line-by-line diff of two whole texts as hunks: Neovim's diff when there
---is one (`utils.line_hunks`), else a common prefix and suffix trimmed and the
---rest diffed by a bounded LCS, so unchanged lines are never counted as added
---or removed (specs run without Neovim's diff).
---@param old_text string
---@param new_text string
---@return table[]
function M.diff_patch(old_text, new_text)
  local old_lines = M.split_lines(old_text)
  local new_lines = M.split_lines(new_text)
  local indices = require("coding_agents.utils").line_hunks(old_lines, new_lines)
  if type(indices) == "table" then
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

---The unified diff of a whole file being created (`add`) or deleted
---(`delete`), for a CLI that records only the content.
---@param kind "add"|"delete"
---@param content string|nil
---@return string
function M.whole_file_diff(kind, content)
  local lines = {}
  content = content or ""
  if content ~= "" and content:sub(-1) ~= "\n" then
    content = content .. "\n"
  end
  for line in content:gmatch("(.-)\n") do
    lines[#lines + 1] = (kind == "add" and "+" or "-") .. line
  end
  local header = kind == "add" and ("@@ -0,0 +1," .. #lines .. " @@\n") or ("@@ -1," .. #lines .. " +0,0 @@\n")
  return header .. table.concat(lines, "\n")
end

---What a hunk replaces and what with, as an `Edit` call names them
---(`old_string`/`new_string`, context lines on both sides): the live cursor
---draws the change inline from them.
---@param hunk table|nil
---@return string|nil old_string
---@return string|nil new_string
function M.edit_texts(hunk)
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

---The text the added lines of some hunks make up, one per line with a final
---newline: a created file's content.
---@param hunks table[]
---@return string
function M.added_text(hunks)
  local lines = {}
  for _, hunk in ipairs(hunks or {}) do
    for _, line in ipairs(hunk.lines) do
      if line:sub(1, 1) == "+" then
        lines[#lines + 1] = line:sub(2)
      end
    end
  end
  return table.concat(lines, "\n") .. (#lines > 0 and "\n" or "")
end

return M
