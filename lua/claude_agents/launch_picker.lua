---@brief [[
--- Combined searchable model list and effort bar dialog for `ga` ("Start agent as").
---
--- Opened by pressing `<Tab>` on a profile in `profile_menu`. Mirrors the
--- stacked two-window layout of `agents/search.lua`: a 1-line search input on
--- top (opened in insert mode so typing filters immediately) over a
--- non-focusable list + effort bar window below.
---
--- Models are viewport-sliced inside the bottom window so the segmented effort
--- bar and footer stay pinned at the bottom regardless of list length.
---
--- Keys:
---   * Insert mode: type to filter; `<Up>`/`<Down>`/`<C-p>`/`<C-n>`/`<C-k>`/`<C-j>`
---     move models; `<Left>`/`<Right>` adjust effort; `<CR>` launches immediately;
---     `<S-Tab>` returns to the profile menu; `<Esc>` drops to normal mode.
---   * Normal mode: `j`/`k`/`<Up>`/`<Down>` move models; `h`/`l`/`<Left>`/`<Right>`
---     adjust effort; `i`/`a`/`/` enter insert mode; `<CR>` launches immediately;
---     `<S-Tab>` returns to the profile menu; `q`/`<Esc>` cancels.
---@brief ]]
---@module 'claude_agents.launch_picker'

local model_catalog = require("claude_agents.model_catalog")
local utils = require("claude_agents.utils")

local M = {}

local CURRENT_MARK = "❯"
local BAR_FILL = "███"
local BAR_EMPTY = "░░░"
local PLACEHOLDER = "search models…"
local INPUT_NS = vim.api.nvim_create_namespace("claudecode_launch_picker_input")
local LIST_NS = vim.api.nvim_create_namespace("claudecode_launch_picker")

local GROUPS = {
  ClaudeCodePickerBorder = "FloatBorder",
  ClaudeCodePickerMatch = "Title",
  ClaudeCodePickerSelected = "CursorLine",
  ClaudeCodePickerDim = "Comment",
  ClaudeCodePickerEffortFill = "Special",
  ClaudeCodePickerEffortArrow = "Identifier",
  ClaudeCodePickerWarn = "DiagnosticWarn",
}

local function define_groups()
  for group, link in pairs(GROUPS) do
    pcall(vim.api.nvim_set_hl, 0, group, { link = link, default = true })
  end
end

---@type table|nil
local shown = nil

---@param profile ClaudeCodeProfile
---@return string
local function profile_label(profile)
  if type(profile.label) == "string" and profile.label ~= "" then
    return profile.label
  end
  return profile.name
end

---@param text string
---@return string[]
local function query_tokens(text)
  local tokens = {}
  for token in tostring(text or ""):lower():gmatch("%S+") do
    tokens[#tokens + 1] = token
  end
  return tokens
end

---@param haystack string
---@param tokens string[]
---@return boolean
local function matches_tokens(haystack, tokens)
  local lower = haystack:lower()
  for _, token in ipairs(tokens) do
    if not lower:find(token, 1, true) then
      return false
    end
  end
  return true
end

---Build the filtered row list for the current catalog and search query.
---Row 1 is `(default)` (or `(profile default: <model>)`) when the query is empty
---or matches "default", so the user can override effort alone.
---@param profile ClaudeCodeProfile
---@param models ClaudeCodeModelItem[]
---@param query string
---@return table[] rows Each `{ kind = "default"|"model", label, detail, item }`
function M.filter_rows(profile, models, query)
  local tokens = query_tokens(query)
  local rows = {}

  local default_label = "(default)"
  local default_detail = nil
  if type(profile.model) == "string" and profile.model ~= "" then
    default_label = "(profile default)"
    default_detail = profile.model
  end
  if #tokens == 0 or matches_tokens(default_label .. " " .. (default_detail or ""), tokens) then
    rows[#rows + 1] = {
      kind = "default",
      label = default_label,
      detail = default_detail,
      item = nil,
    }
  end

  for _, item in ipairs(models or {}) do
    local hay = item.id .. " " .. (item.name or "") .. " " .. (item.description or "")
    if #tokens == 0 or matches_tokens(hay, tokens) then
      rows[#rows + 1] = {
        kind = "model",
        label = item.id,
        detail = (item.name and item.name ~= item.id) and item.name or item.description,
        item = item,
      }
    end
  end
  return rows
end

---Effective effort options for the highlighted row.
---@param state table
---@return ClaudeCodeEffortOption[]|nil
local function current_efforts(state)
  local row = state.rows[state.selected_idx]
  local item = row and row.item or nil
  if row and row.kind == "model" and (state.backend == "antigravity" or state.backend == "opencode") then
    return (item and item.efforts and #item.efforts > 0) and item.efforts or nil
  end
  local efforts = model_catalog.efforts_for(state.catalog, item)
  if efforts then
    return efforts
  end
  return state.static_efforts
end

---Whether the effort bar needs a leading `default` slot (index 0).
---Omitted when the profile already configures an effort that appears in the
---active options list (so every slot is an explicit, unambiguous level).
---@param profile ClaudeCodeProfile
---@param efforts ClaudeCodeEffortOption[]
---@return boolean
local function has_default_effort_slot(profile, efforts)
  if type(profile.effort) ~= "string" or profile.effort == "" then
    return true
  end
  for _, opt in ipairs(efforts) do
    if opt.value == profile.effort then
      return false
    end
  end
  return true
end

---Find the 1-based index of `value` in `efforts`, or nil.
---@param efforts ClaudeCodeEffortOption[]|nil
---@param value string|nil
---@return integer|nil
local function find_effort_index(efforts, value)
  if not efforts or type(value) ~= "string" or value == "" then
    return nil
  end
  for i, opt in ipairs(efforts) do
    if opt.value == value then
      return i
    end
  end
  return nil
end

---Ensure `state.effort` stays valid for the highlighted model's effort list.
---When a Codex model supports fewer levels than the previous model, clamp to
---the highest level it supports rather than sending an unsupported value.
---@param state table
local function sync_effort_for_selection(state)
  local efforts = current_efforts(state)
  if not efforts or #efforts == 0 then
    return
  end
  if not state.effort_initialized then
    state.effort_initialized = true
    if type(state.profile.effort) == "string" and state.profile.effort ~= "" then
      if find_effort_index(efforts, state.profile.effort) then
        state.effort = state.profile.effort
      else
        state.effort = nil
      end
    else
      state.effort = nil
    end
    return
  end
  if state.effort == nil then
    if not has_default_effort_slot(state.profile, efforts) then
      state.effort = state.profile.effort
    end
    return
  end
  if not find_effort_index(efforts, state.effort) then
    -- Preserve relative position if possible, else clamp to the highest level.
    local idx = math.min(state.last_effort_idx or #efforts, #efforts)
    idx = math.max(1, idx)
    state.effort = efforts[idx].value
    state.last_effort_idx = idx
  else
    state.last_effort_idx = find_effort_index(efforts, state.effort)
  end
end

---Render the two-line effort bar (bar + caption) and its extmarks.
---@param efforts ClaudeCodeEffortOption[]
---@param active_value string|nil nil = default slot
---@param profile ClaudeCodeProfile
---@param model_item ClaudeCodeModelItem|nil
---@param base_row integer 0-based row of the bar line
---@param width integer inner window width
---@return string[] lines
---@return table[] marks
function M.build_effort_bar(efforts, active_value, profile, model_item, base_row, width)
  local active_idx = find_effort_index(efforts, active_value) or 0
  local has_default = has_default_effort_slot(profile, efforts)
  local can_left = has_default and active_idx > 0 or active_idx > 1
  local can_right = active_idx < #efforts

  local marks = {}
  local prefix = "  Effort  "
  local left_arrow = "◀"
  local right_arrow = "▶"

  local line = prefix
  local left_col = #line
  line = line .. left_arrow .. "  "
  marks[#marks + 1] = {
    row = base_row,
    col = left_col,
    end_col = left_col + #left_arrow,
    hl = can_left and "ClaudeCodePickerEffortArrow" or "ClaudeCodePickerDim",
  }

  local bar_start_display = vim.fn.strdisplaywidth(line)
  for i = 1, #efforts do
    local seg = (i <= active_idx) and BAR_FILL or BAR_EMPTY
    local seg_col = #line
    line = line .. seg
    marks[#marks + 1] = {
      row = base_row,
      col = seg_col,
      end_col = seg_col + #seg,
      hl = (i <= active_idx) and "ClaudeCodePickerEffortFill" or "ClaudeCodePickerDim",
    }
    if i < #efforts then
      line = line .. " "
    end
  end

  line = line .. "  "
  local right_col = #line
  line = line .. right_arrow .. "  "
  marks[#marks + 1] = {
    row = base_row,
    col = right_col,
    end_col = right_col + #right_arrow,
    hl = can_right and "ClaudeCodePickerEffortArrow" or "ClaudeCodePickerDim",
  }

  local label
  local label_hl
  if active_idx == 0 then
    if type(profile.effort) == "string" and profile.effort ~= "" then
      label = "profile (" .. profile.effort .. ")"
    elseif model_item and type(model_item.default_effort) == "string" then
      label = "default (" .. model_item.default_effort .. ")"
    else
      label = "default"
    end
    label_hl = "ClaudeCodePickerDim"
  else
    label = efforts[active_idx].label or efforts[active_idx].value
    if active_value == profile.effort then
      label = label .. " (profile)"
    end
    label_hl = "ClaudeCodePickerEffortFill"
  end

  local label_col = #line
  line = line .. label
  marks[#marks + 1] = {
    row = base_row,
    col = label_col,
    end_col = #line,
    hl = label_hl,
  }

  -- Caption line aligned under the bar: active Codex description if available,
  -- otherwise the level names with the active level highlighted.
  local indent = string.rep(" ", bar_start_display)
  local avail = math.max(10, width - bar_start_display - 1)
  local caption_row = base_row + 1
  local active_desc = active_idx > 0 and efforts[active_idx].description or nil
  local caption_line
  if type(active_desc) == "string" and active_desc ~= "" then
    caption_line = indent .. utils.truncate(active_desc, avail)
    marks[#marks + 1] = {
      row = caption_row,
      col = 0,
      end_col = #caption_line,
      hl = "ClaudeCodePickerDim",
    }
  else
    caption_line = indent
    for i, opt in ipairs(efforts) do
      if i > 1 then
        local sep_col = #caption_line
        caption_line = caption_line .. " · "
        marks[#marks + 1] = {
          row = caption_row,
          col = sep_col,
          end_col = #caption_line,
          hl = "ClaudeCodePickerDim",
        }
      end
      local word = opt.label or opt.value
      local word_col = #caption_line
      caption_line = caption_line .. word
      marks[#marks + 1] = {
        row = caption_row,
        col = word_col,
        end_col = #caption_line,
        hl = (i == active_idx) and "ClaudeCodePickerEffortFill" or "ClaudeCodePickerDim",
      }
    end
  end

  return { line, caption_line }, marks
end

---Render the bottom list + effort bar + footer buffer.
---@param state table
---@param width integer inner width
---@param height integer inner height
---@return string[] lines
---@return table[] marks
---@return string title Right-aligned status title for the bottom border.
function M.render(state, width, height)
  local efforts = current_efforts(state)
  local has_efforts = efforts ~= nil and #efforts > 0
  -- Chrome: effort section (blank + rule + bar + caption = 4) + footer (blank + line = 2).
  local chrome_lines = (has_efforts and 4 or 0) + 2
  local list_height = math.max(1, height - chrome_lines)

  local rows = state.rows or {}
  local count = #rows
  local selected = state.selected_idx or 1
  if count == 0 then
    selected = 0
  else
    selected = math.max(1, math.min(selected, count))
    state.selected_idx = selected
  end

  local scroll = state.scroll_top or 1
  if count <= list_height then
    scroll = 1
  else
    if selected > 0 and selected < scroll then
      scroll = selected
    elseif selected >= scroll + list_height then
      scroll = selected - list_height + 1
    end
    scroll = math.max(1, math.min(scroll, count - list_height + 1))
  end
  state.scroll_top = scroll

  local lines = {}
  local marks = {}

  -- Measure label column across visible rows for clean alignment.
  local last_visible = math.min(count, scroll + list_height - 1)
  local max_label_w = 0
  local label_cap = math.max(16, math.floor(width * 0.45))
  for i = scroll, last_visible do
    local w = vim.fn.strdisplaywidth(rows[i].label)
    if w > max_label_w then
      max_label_w = math.min(w, label_cap)
    end
  end

  if count == 0 then
    local msg = state.query ~= "" and ('  No models match "' .. state.query .. '"') or "  No models available"
    lines[#lines + 1] = utils.truncate(msg, width)
    marks[#marks + 1] = { row = 0, col = 0, end_col = #lines[1], hl = "ClaudeCodePickerDim" }
  else
    for i = scroll, last_visible do
      local row = rows[i]
      local is_sel = i == selected
      local line_row = #lines
      local gutter = is_sel and (" " .. CURRENT_MARK .. " ") or "   "
      local label = utils.truncate(row.label, label_cap)
      local label_col = #gutter
      local line = gutter .. label
      local label_end = #line

      if is_sel then
        marks[#marks + 1] = {
          row = line_row,
          col = 1,
          end_col = 1 + #CURRENT_MARK,
          hl = "ClaudeCodePickerMatch",
        }
      end
      marks[#marks + 1] = {
        row = line_row,
        col = label_col,
        end_col = label_end,
        hl = is_sel and "ClaudeCodePickerMatch" or (row.kind == "default" and "ClaudeCodePickerDim" or "Normal"),
      }

      if type(row.detail) == "string" and row.detail ~= "" then
        local pad = math.max(2, max_label_w - vim.fn.strdisplaywidth(label) + 2)
        local remaining = width - vim.fn.strdisplaywidth(line) - pad - 1
        if remaining >= 4 then
          local detail = utils.truncate(row.detail, remaining)
          local detail_col = #line + pad
          line = line .. string.rep(" ", pad) .. detail
          marks[#marks + 1] = {
            row = line_row,
            col = detail_col,
            end_col = #line,
            hl = "ClaudeCodePickerDim",
          }
        end
      end

      if is_sel then
        marks[#marks + 1] = {
          row = line_row,
          col = 0,
          line_hl_group = "ClaudeCodePickerSelected",
        }
      end
      lines[#lines + 1] = line
    end
  end

  -- Status line right below rows when loading or when model fetch failed.
  if #lines < list_height and state.loading then
    local line_row = #lines
    local msg = "   Loading " .. state.backend_label .. " models…"
    lines[#lines + 1] = utils.truncate(msg, width)
    marks[#marks + 1] = { row = line_row, col = 0, end_col = #lines[#lines], hl = "ClaudeCodePickerDim" }
  elseif #lines < list_height and state.load_err then
    local line_row = #lines
    local first_line = vim.split(tostring(state.load_err), "\n", { plain = true })[1] or ""
    local msg = "   Could not list models: " .. first_line
    lines[#lines + 1] = utils.truncate(msg, width)
    marks[#marks + 1] = { row = line_row, col = 0, end_col = #lines[#lines], hl = "ClaudeCodePickerWarn" }
  end

  -- Pad remaining list viewport rows so the effort bar and footer stay pinned.
  while #lines < list_height do
    lines[#lines + 1] = ""
  end

  if has_efforts then
    lines[#lines + 1] = ""
    local rule_row = #lines
    lines[#lines + 1] = "  " .. string.rep("─", math.max(10, width - 4))
    marks[#marks + 1] = { row = rule_row, col = 0, end_col = #lines[#lines], hl = "ClaudeCodePickerDim" }

    local sel_row = rows[selected]
    local bar_lines, bar_marks =
      M.build_effort_bar(efforts, state.effort, state.profile, sel_row and sel_row.item or nil, #lines, width)
    for _, bar_line in ipairs(bar_lines) do
      lines[#lines + 1] = bar_line
    end
    for _, mark in ipairs(bar_marks) do
      marks[#marks + 1] = mark
    end
  end

  lines[#lines + 1] = ""
  local footer_row = #lines
  local footer = has_efforts and "  <CR> launch · ←/→ effort · <S-Tab> back · q cancel"
    or "  <CR> launch · <S-Tab> back · q cancel"
  lines[#lines + 1] = utils.truncate(footer, width)
  marks[#marks + 1] = { row = footer_row, col = 0, end_col = #lines[#lines], hl = "ClaudeCodePickerDim" }

  local title
  if state.loading then
    title = " Loading… "
  elseif state.load_err then
    title = " Models unavailable "
  else
    local total = #(state.catalog and state.catalog.models or {})
    if state.query ~= "" then
      title = string.format(" %d / %d ", count, total)
    else
      title = string.format(" %d %s ", total, total == 1 and "model" or "models")
    end
  end

  return lines, marks, title
end

---@param state table
local function paint_placeholder(state)
  if not state.input_buf or not vim.api.nvim_buf_is_valid(state.input_buf) then
    return
  end
  local ns = INPUT_NS
  pcall(vim.api.nvim_buf_clear_namespace, state.input_buf, ns, 0, -1)
  if (state.query or "") == "" then
    pcall(vim.api.nvim_buf_set_extmark, state.input_buf, ns, 0, 0, {
      virt_text = { { PLACEHOLDER, "ClaudeCodePickerDim" } },
      virt_text_pos = "overlay",
    })
  end
end

---@param state table
local function repaint(state)
  if not state or not state.list_buf or not vim.api.nvim_buf_is_valid(state.list_buf) then
    return
  end
  sync_effort_for_selection(state)
  local lines, marks, title = M.render(state, state.width, state.list_height)
  local ns = LIST_NS
  pcall(vim.api.nvim_set_option_value, "modifiable", true, { buf = state.list_buf })
  vim.api.nvim_buf_set_lines(state.list_buf, 0, -1, false, lines)
  pcall(vim.api.nvim_set_option_value, "modifiable", false, { buf = state.list_buf })
  pcall(vim.api.nvim_buf_clear_namespace, state.list_buf, ns, 0, -1)
  for _, mark in ipairs(marks) do
    local ext_opts = {}
    if mark.end_col then
      ext_opts.end_col = mark.end_col
    end
    if mark.hl then
      ext_opts.hl_group = mark.hl
    end
    if mark.line_hl_group then
      ext_opts.line_hl_group = mark.line_hl_group
    end
    pcall(vim.api.nvim_buf_set_extmark, state.list_buf, ns, mark.row, mark.col, ext_opts)
  end
  if state.list_win and vim.api.nvim_win_is_valid(state.list_win) and state.list_config then
    state.list_config.title = title
    pcall(vim.api.nvim_win_set_config, state.list_win, state.list_config)
  end
  paint_placeholder(state)
end

---Leave insert mode if still active in a non-terminal buffer (same guard as
---`agents/search.lua` and `agents/input.lua`).
---@return boolean left
function M._leave_insert()
  if not tostring(vim.fn.mode()):find("^i") then
    return false
  end
  local ok, buftype = pcall(vim.api.nvim_get_option_value, "buftype", { buf = 0 })
  if ok and buftype == "terminal" then
    return false
  end
  pcall(vim.cmd, "stopinsert")
  return true
end

---Move the highlighted model row by `delta` (+1 down, -1 up).
---@param delta integer
function M.move(delta)
  local state = shown
  if not state or #state.rows == 0 then
    return
  end
  local next_idx = state.selected_idx + delta
  if next_idx < 1 then
    next_idx = #state.rows
  elseif next_idx > #state.rows then
    next_idx = 1
  end
  state.selected_idx = next_idx
  repaint(state)
end

---Move the effort bar by `delta` (+1 higher, -1 lower).
---@param delta integer
function M.step_effort(delta)
  local state = shown
  if not state then
    return
  end
  local efforts = current_efforts(state)
  if not efforts or #efforts == 0 then
    return
  end
  sync_effort_for_selection(state)
  local min_idx = has_default_effort_slot(state.profile, efforts) and 0 or 1
  local cur_idx = find_effort_index(efforts, state.effort) or 0
  local next_idx = math.max(min_idx, math.min(#efforts, cur_idx + delta))
  if next_idx == 0 then
    state.effort = nil
    state.last_effort_idx = nil
  else
    state.effort = efforts[next_idx].value
    state.last_effort_idx = next_idx
  end
  repaint(state)
end

---Update the search query, re-filter the model list, and repaint.
---@param query string
function M.set_query(query)
  local state = shown
  if not state then
    return
  end
  state.query = query or ""
  state.rows = M.filter_rows(state.profile, state.catalog and state.catalog.models or {}, state.query)
  state.selected_idx = #state.rows > 0 and 1 or 0
  state.scroll_top = 1
  repaint(state)
end

---Close the picker.
---@param committed boolean|nil
function M.close(committed)
  local state = shown
  shown = nil
  if not state then
    return
  end
  if state.cancel_fetch then
    pcall(state.cancel_fetch)
    state.cancel_fetch = nil
  end
  M._leave_insert()
  for _, win in ipairs({ state.input_win, state.list_win }) do
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end
  for _, buf in ipairs({ state.input_buf, state.list_buf }) do
    if buf and vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end
  if not committed and state.opts.on_cancel then
    pcall(state.opts.on_cancel)
  end
end

---@return boolean
function M.is_open()
  return shown ~= nil and shown.input_win ~= nil and vim.api.nvim_win_is_valid(shown.input_win)
end

---Launch immediately with the highlighted model and effort.
function M.accept()
  local state = shown
  if not state then
    return
  end
  local row = state.rows[state.selected_idx]
  if not row then
    return
  end
  local model_val = row.kind == "model" and row.item and row.item.value or nil
  local efforts = current_efforts(state)
  local effort_val = nil
  if row.kind == "model" and row.item and type(row.item.variants) == "table" then
    if type(state.effort) == "string" and row.item.variants[state.effort] then
      model_val = row.item.variants[state.effort]
    end
    -- Effort is encoded in the chosen variant's model id, so no separate --effort flag is needed.
    effort_val = nil
  elseif efforts and #efforts > 0 and type(state.effort) == "string" and state.effort ~= "" then
    -- Only pass an effort override if it differs from the profile's own effort
    -- (or is explicitly chosen); passing the profile's own value is harmless too,
    -- and keeping nil when matching profile.effort avoids redundant overrides.
    if state.effort ~= state.profile.effort then
      effort_val = state.effort
    end
  end
  local on_accept = state.opts.on_accept
  M.close(true)
  if on_accept then
    vim.schedule(function()
      pcall(on_accept, { model = model_val, effort = effort_val })
    end)
  end
end

---Return to the `ga` profile menu (`<S-Tab>`).
function M.back()
  local state = shown
  if not state then
    return
  end
  local on_back = state.opts.on_back
  M.close(true)
  if on_back then
    vim.schedule(function()
      pcall(on_back)
    end)
  end
end

---@param state table
---@return boolean ok
local function open_windows(state)
  local columns = vim.o.columns or 80
  local rows = vim.o.lines or 24
  local width = math.max(54, math.min(76, columns - 6))
  local list_height = math.max(10, math.min(18, math.floor(rows * 0.55)))
  local total = 3 + list_height + 2
  local row = math.max(0, math.floor((rows - total) / 2))
  local col = math.max(0, math.floor((columns - width) / 2))

  state.width = width
  state.list_height = list_height

  state.input_buf = vim.api.nvim_create_buf(false, true)
  state.list_buf = vim.api.nvim_create_buf(false, true)
  if not state.input_buf or state.input_buf == 0 or not state.list_buf or state.list_buf == 0 then
    return false
  end
  pcall(vim.api.nvim_set_option_value, "buftype", "nofile", { buf = state.input_buf })
  pcall(vim.api.nvim_set_option_value, "buftype", "nofile", { buf = state.list_buf })
  pcall(vim.api.nvim_set_option_value, "filetype", "claudecode-launch-picker", { buf = state.input_buf })
  pcall(vim.api.nvim_set_option_value, "filetype", "claudecode-launch-picker", { buf = state.list_buf })
  pcall(vim.api.nvim_buf_set_lines, state.input_buf, 0, -1, false, { "" })

  state.list_config = {
    relative = "editor",
    width = width,
    height = list_height,
    row = row + 3,
    col = col,
    style = "minimal",
    border = "rounded",
    title = "",
    title_pos = "right",
    zindex = 60,
    focusable = false,
  }
  local ok_list, list_win = pcall(vim.api.nvim_open_win, state.list_buf, false, state.list_config)
  if not ok_list or not list_win then
    return false
  end
  state.list_win = list_win
  utils.set_win_option(list_win, "wrap", false)
  utils.set_win_option(list_win, "winhighlight", "FloatBorder:ClaudeCodePickerBorder")

  local title = " Start agent · " .. profile_label(state.profile) .. " "
  local ok_input, input_win = pcall(vim.api.nvim_open_win, state.input_buf, true, {
    relative = "editor",
    width = width,
    height = 1,
    row = row,
    col = col,
    style = "minimal",
    border = "rounded",
    title = title,
    title_pos = "center",
    zindex = 61,
  })
  if not ok_input or not input_win then
    return false
  end
  state.input_win = input_win
  utils.set_win_option(input_win, "wrap", false)
  utils.set_win_option(input_win, "winhighlight", "FloatBorder:ClaudeCodePickerBorder")
  return true
end

---@param state table
local function bind_keys(state)
  local buf = state.input_buf
  local function map(modes, lhs, fn, desc)
    local list = type(modes) == "table" and modes or { modes }
    for _, mode in ipairs(list) do
      pcall(vim.keymap.set, mode, lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
    end
  end

  for _, lhs in ipairs({ "<Down>", "<C-n>", "<C-j>" }) do
    map({ "i", "n" }, lhs, function()
      M.move(1)
    end, "Claude: next model")
  end
  for _, lhs in ipairs({ "<Up>", "<C-p>", "<C-k>" }) do
    map({ "i", "n" }, lhs, function()
      M.move(-1)
    end, "Claude: previous model")
  end
  map("n", "j", function()
    M.move(1)
  end, "Claude: next model")
  map("n", "k", function()
    M.move(-1)
  end, "Claude: previous model")

  map({ "i", "n" }, "<Right>", function()
    M.step_effort(1)
  end, "Claude: increase effort")
  map({ "i", "n" }, "<Left>", function()
    M.step_effort(-1)
  end, "Claude: decrease effort")
  map("n", "l", function()
    M.step_effort(1)
  end, "Claude: increase effort")
  map("n", "h", function()
    M.step_effort(-1)
  end, "Claude: decrease effort")

  map("n", "/", function()
    pcall(vim.cmd, "startinsert!")
  end, "Claude: focus model search")

  map({ "i", "n" }, "<CR>", function()
    M.accept()
  end, "Claude: launch agent with selected model and effort")
  map({ "i", "n" }, "<S-Tab>", function()
    M.back()
  end, "Claude: return to launch profiles")
  map({ "i", "n" }, "<C-c>", function()
    M.close(false)
  end, "Claude: cancel launch")
  for _, lhs in ipairs({ "q", "<Esc>" }) do
    map("n", lhs, function()
      M.close(false)
    end, "Claude: cancel launch")
  end
end

---@param state table
local function bind_autocmds(state)
  local group = vim.api.nvim_create_augroup("ClaudeCodeLaunchPicker", { clear = true })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
    group = group,
    buffer = state.input_buf,
    callback = function()
      if shown ~= state or not vim.api.nvim_buf_is_valid(state.input_buf) then
        return
      end
      local line = (vim.api.nvim_buf_get_lines(state.input_buf, 0, 1, false) or {})[1] or ""
      if line ~= state.query then
        M.set_query(line)
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, {
    group = group,
    buffer = state.input_buf,
    callback = function()
      vim.schedule(function()
        if shown == state and vim.api.nvim_get_current_win() ~= state.input_win then
          M.close(false)
        end
      end)
    end,
  })
end

---Open the combined model + effort dialog for `opts.profile`.
---@param opts { profile: ClaudeCodeProfile, cwd: string|nil, on_accept: fun(choice: { model: any, effort: string|nil }), on_back: fun()|nil, on_cancel: fun()|nil }
---@return boolean shown
function M.open(opts)
  if M.is_open() then
    M.close(false)
  end
  if type(opts) ~= "table" or type(opts.profile) ~= "table" then
    return false
  end
  define_groups()

  local backend_name = opts.profile.backend or "claude"
  local backend_label = require("claude_agents.backend").label(backend_name)
  local static_efforts = model_catalog.static_efforts(backend_name)
  local state = {
    opts = opts,
    profile = opts.profile,
    backend = backend_name,
    backend_label = backend_label,
    static_efforts = static_efforts,
    catalog = { backend = backend_name, models = {}, efforts = static_efforts },
    loading = true,
    load_err = nil,
    query = "",
    rows = M.filter_rows(opts.profile, {}, ""),
    selected_idx = 1,
    scroll_top = 1,
    effort = nil,
    effort_initialized = false,
    last_effort_idx = nil,
  }

  shown = state
  if not open_windows(state) then
    M.close(true)
    return false
  end
  bind_keys(state)
  bind_autocmds(state)
  repaint(state)

  -- Start in insert mode in the search bar so typing filters models at once.
  pcall(vim.cmd, "startinsert!")

  state.cancel_fetch = model_catalog.list(backend_name, { cwd = opts.cwd }, function(err, catalog)
    if shown ~= state then
      return
    end
    state.loading = false
    state.load_err = err
    if catalog then
      state.catalog = catalog
    end
    local prev_row = state.rows[state.selected_idx]
    local prev_id = prev_row and prev_row.kind == "model" and prev_row.label or nil
    state.rows = M.filter_rows(state.profile, state.catalog.models or {}, state.query)
    if prev_id then
      for i, row in ipairs(state.rows) do
        if row.kind == "model" and row.label == prev_id then
          state.selected_idx = i
          break
        end
      end
    end
    if state.selected_idx > #state.rows then
      state.selected_idx = #state.rows > 0 and 1 or 0
    end
    repaint(state)
  end)

  return true
end

---Expose current state for specs.
---@return table|nil
function M._state()
  return shown
end

return M
