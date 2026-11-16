-- The subagent float's per-tick rewrite, checked in a real Neovim: where a
-- window's view lands after its folds are rebuilt is not something the unit
-- suite's mocked `vim` can say.
--
--   nvim --headless -u NONE -l tests/nvim/subagent_view_check.lua
--
-- Exits non-zero on the first failure. Driven by tests/integration/subagent_view_nvim_spec.lua.

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
vim.o.columns = 120
vim.o.lines = 50
vim.o.swapfile = false

local subagent_view = require("claude_agents.agents.subagent_view")

local checks = 0
local function check(cond, what)
  checks = checks + 1
  if not cond then
    error("FAILED: " .. what, 2)
  end
end

-- A transcript whose last screen holds reasoning blocks: folded away, they are
-- short; open, they are far taller than the window.
local LINES = 160
local FOLDS = { { 10, 30 }, { 100, 125 }, { 130, 150 } }

local function setup(scrolloff, open)
  vim.cmd("silent! only!")
  local buf = vim.api.nvim_create_buf(false, true)
  local lines = {}
  for i = 1, LINES do
    lines[i] = "line " .. i
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = 1,
    col = 1,
    width = 80,
    height = 20,
    style = "minimal",
    border = "rounded",
  })
  vim.wo[win].scrolloff = scrolloff
  subagent_view._restore_folds(win, FOLDS, open or {})
  return buf, win
end

local function view(win)
  return vim.api.nvim_win_call(win, function()
    local v = vim.fn.winsaveview()
    return { topline = v.topline, topfill = v.topfill, row = vim.fn.winline(), lnum = v.lnum }
  end)
end

local function same(a, b)
  return a.topline == b.topline and a.topfill == b.topfill and a.row == b.row and a.lnum == b.lnum
end

local function show(v)
  return ("topline=%d row=%d lnum=%d"):format(v.topline, v.row, v.lnum)
end

for _, scrolloff in ipairs({ 0, 8 }) do
  -- A reader following the end: cursor on the last line, at the bottom row.
  local _, win = setup(scrolloff)
  vim.api.nvim_win_call(win, function()
    vim.cmd("normal! G")
  end)
  local before = view(win)
  check(before.row == 20, ("scrolloff=%d: G puts the last line at the bottom (%s)"):format(scrolloff, show(before)))
  for tick = 1, 5 do
    subagent_view._restore_folds(win, FOLDS, {})
    local after = view(win)
    check(
      same(before, after),
      ("scrolloff=%d: tick %d leaves a reader at the end where it was (%s -> %s)"):format(
        scrolloff,
        tick,
        show(before),
        show(after)
      )
    )
  end

  -- A reader parked mid-transcript, under a block they opened.
  local _, win2 = setup(scrolloff, { [2] = true })
  vim.api.nvim_win_call(win2, function()
    vim.cmd("normal! 128Gzt")
  end)
  local parked = view(win2)
  for tick = 1, 5 do
    subagent_view._restore_folds(win2, FOLDS, { [2] = true })
    local after = view(win2)
    check(
      same(parked, after),
      ("scrolloff=%d: tick %d leaves a parked reader where it was (%s -> %s)"):format(
        scrolloff,
        tick,
        show(parked),
        show(after)
      )
    )
  end
  -- The open block stays open, the others closed.
  check(
    vim.api.nvim_win_call(win2, function()
      return vim.fn.foldclosed(100) == -1 and vim.fn.foldclosed(130) == 130
    end),
    ("scrolloff=%d: blocks keep their open/closed state"):format(scrolloff)
  )
end

io.write(("ok %d checks\n"):format(checks))
vim.cmd("qa!")
