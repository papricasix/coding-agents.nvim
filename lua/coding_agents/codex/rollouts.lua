---@brief [[
--- Where Codex's rollout files are: `<home>/sessions/YYYY/MM/DD/rollout-<local
--- time>-<id>.jsonl` (a reverted thread's adds `_<rollout id>` after the id),
--- archived ones in `<home>/archived_sessions/`, each possibly compressed
--- (`.jsonl.zst`, `features.local_thread_store_compression`).
---
--- Found by walking those directories rather than globbing the tree: a day's
--- directory is read again only when its modification time moved (a rollout
--- created or removed there), so a rescan of a long history costs one `stat`
--- per day plus the year and month listings. Measured on 3000 rollouts: the
--- glob this replaces took ~44 ms per rescan, the walk ~4 ms cold and well
--- under 1 ms per unchanged day after.
---@brief ]]
---@module 'coding_agents.codex.rollouts'

local M = {}

--- Filesystem seam for specs: `scandir(dir)` → `{ { name, type } }` or nil,
--- `stamp(dir)` → a string that changes when the directory's contents do.
M._io = {
  scandir = function(dir)
    local uv = vim.uv or vim.loop
    local handle = uv.fs_scandir(dir)
    if not handle then
      return nil
    end
    local out = {}
    while true do
      local name, kind = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      out[#out + 1] = { name = name, type = kind }
    end
    return out
  end,
  stamp = function(dir)
    local uv = vim.uv or vim.loop
    local st = uv.fs_stat(dir)
    if not st then
      return nil
    end
    local mtime = type(st.mtime) == "table" and (st.mtime.sec .. "." .. (st.mtime.nsec or 0)) or tostring(st.mtime)
    return mtime .. ":" .. tostring(st.ino or 0) .. ":" .. tostring(st.size or 0)
  end,
  has_zstd = function()
    return vim.fn.executable("zstd") == 1
  end,
  ---A compressed file's text (`zstd -dc`, which also reads concatenated frames).
  ---@return string|nil text
  ---@return string|nil err
  decompress = function(path)
    if type(vim.system) == "function" then
      local ok, result = pcall(function()
        return vim.system({ "zstd", "-dcq", "--", path }, { text = false }):wait()
      end)
      if not ok then
        return nil, tostring(result)
      end
      if result.code ~= 0 then
        return nil, vim.trim(result.stderr or "") ~= "" and vim.trim(result.stderr) or ("zstd exited " .. result.code)
      end
      return result.stdout or ""
    end
    local pipe = io.popen("zstd -dcq -- " .. require("coding_agents.utils").shell_quote(path) .. " 2>/dev/null")
    if not pipe then
      return nil, "zstd could not be started"
    end
    local text = pipe:read("*a")
    local ok = pipe:close()
    if not ok then
      return nil, "zstd failed on " .. path
    end
    return text
  end,
}

--- Decompressed rollouts while their file is unchanged: [path] = { stamp, text }.
local unpacked = {}

---Whether a rollout is compressed (`.jsonl.zst`).
---@param path string
---@return boolean
function M.is_compressed(path)
  return type(path) == "string" and path:sub(-4) == ".zst"
end

---Whether compressed rollouts can be read (`zstd` on PATH).
---@return boolean
function M.can_decompress()
  local ok, has = pcall(M._io.has_zstd)
  return ok and has == true
end

---A compressed rollout's text, decompressed once per change of the file.
---@param path string
---@return string|nil text
---@return string|nil err
function M.text(path)
  local stamp = M._io.stamp(path)
  if not stamp then
    unpacked[path] = nil
    return nil, "no such file"
  end
  local known = unpacked[path]
  if known and known.stamp == stamp then
    return known.text
  end
  local text, err = M._io.decompress(path)
  if not text then
    return nil, err
  end
  unpacked[path] = { stamp = stamp, text = text }
  return text
end

--- A day's (or the archive's) rollout file names, kept while its stamp holds:
--- [dir] = { stamp, names }.
local listed = {}

--- The rollout of each thread: [id] = path. Rebuilt by every `paths`.
local index = {}

--- The thread id a rollout file is named after; nil for anything else.
---@param name string
---@return string|nil
function M.id_of_name(name)
  if not name:match("^rollout%-") or not (name:match("%.jsonl$") or name:match("%.jsonl%.zst$")) then
    return nil
  end
  return name:match("%-(%x+%-%x+%-7%x+%-%x+%-%x+)[_.]")
end

---@param dir string
---@param want "directory"|"file"
---@return string[] names Sorted.
local function entries(dir, want)
  local out = {}
  for _, entry in ipairs(M._io.scandir(dir) or {}) do
    -- Some filesystems report no type: such an entry is tried as either (a
    -- file read as a directory lists nothing, a directory is no rollout name).
    if entry.type == want or entry.type == nil then
      out[#out + 1] = entry.name
    end
  end
  table.sort(out)
  return out
end

---A directory's rollout names, from memory while it is unchanged.
---@param dir string
---@param seen table<string, table> The directories this walk visited.
---@return string[]
local function rollouts_in(dir, seen)
  local stamp = M._io.stamp(dir)
  local known = listed[dir]
  if not known or not stamp or known.stamp ~= stamp then
    local names = {}
    for _, name in ipairs(entries(dir, "file")) do
      if M.id_of_name(name) then
        names[#names + 1] = name
      end
    end
    known = { stamp = stamp, names = names }
  end
  seen[dir] = known
  return known.names
end

---Every rollout file under `home`, sessions first (by day, then name), then
---the archive; and the index of each thread's rollout rebuilt from them (a
---thread's newest-named file; the archive only for a thread with none in
---`sessions`).
---@param home string
---@return string[]
function M.paths(home)
  local out, seen, found = {}, {}, {}
  local sessions = home .. "/sessions"
  for _, year in ipairs(entries(sessions, "directory")) do
    for _, month in ipairs(entries(sessions .. "/" .. year, "directory")) do
      for _, day in ipairs(entries(sessions .. "/" .. year .. "/" .. month, "directory")) do
        local dir = sessions .. "/" .. year .. "/" .. month .. "/" .. day
        for _, name in ipairs(rollouts_in(dir, seen)) do
          local path = dir .. "/" .. name
          out[#out + 1] = path
          found[M.id_of_name(name)] = path
        end
      end
    end
  end
  local archive = home .. "/archived_sessions"
  for _, name in ipairs(rollouts_in(archive, seen)) do
    local path = archive .. "/" .. name
    out[#out + 1] = path
    local id = M.id_of_name(name)
    found[id] = found[id] or path
  end
  listed, index = seen, found
  return out
end

---The rollout file of thread `id`, if Codex has written one: from the index
---the last walk built while that file is still there, else from a new walk (a
---thread created, archived or deleted since).
---@param home string
---@param id string
---@return string|nil
function M.find(home, id)
  if not index[id] or not M._io.stamp(index[id]) then
    M.paths(home)
  end
  return index[id]
end

---The thread whose id begins with `prefix`, from a fresh walk: the TUI's title
---names a thread by its first 29 characters (`tui.terminal_title`'s
---`thread-id`, 0.171), and a thread resumed with `/resume` is announced by
---nothing else. nil when none, or more than one, matches.
---@param home string
---@param prefix string
---@return string|nil
function M.find_prefix(home, prefix)
  M.paths(home)
  local found
  for id in pairs(index) do
    if id:sub(1, #prefix) == prefix then
      if found then
        return nil
      end
      found = id
    end
  end
  return found
end

---Test/reload helper.
function M._reset()
  listed, index, unpacked = {}, {}, {}
end

return M
