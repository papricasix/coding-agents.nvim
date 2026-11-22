---@brief [[
--- What every other CLI's store (Codex, Antigravity, and the parts that fit
--- OpenCode's) does the same way: present that CLI's conversations as Claude
--- transcripts at `<scheme>://<id>.jsonl`, their subagents at
--- `<scheme>://<root>/subagents/agent-<id>.jsonl` beside an
--- `agent-<id>.meta.json` descriptor, all answered from memory through
--- `transcript._io`.
---
--- A store keeps its own tables (`stores` by id: `{ parts, content, st, gen,
--- path, cwd }`; `locations` by id: `{ cwd, parent, st, mtime, workspaces }`;
--- `children[root][id]`: descriptors) and hands `install` an accessor for them,
--- so a store that replaces a table (a scan, a reset) needs to tell nobody.
--- What it reads from disk, and how, stays the store's: specs replace its
--- `_io` wholesale.
---@brief ]]
---@module 'claude_agents.agents.store_base'

local M = {}

---A string as a Lua pattern that matches it literally.
---@param text string
---@return string
local function literal(text)
  return (text:gsub("%p", "%%%0"))
end

--- How long a scan of a CLI's conversations is believed (seconds).
M.SCAN_INTERVAL = 3

---Whether a scan last made at `last` is due again at `now`.
---@param last number|nil
---@param now number
---@param force boolean|nil
---@return boolean
function M.due(last, now, force)
  return force or not last or now - last >= M.SCAN_INTERVAL
end

---A JSON object, or nil for anything else (`null` read as nil).
---@param text any
---@return table|nil
function M.decode(text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local ok, value = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  return ok and type(value) == "table" and value or nil
end

---What a file's stat says, as one comparable string.
---@param st table|nil
---@return string
function M.stamp(st)
  return st and table.concat({ st.size, st.mtime, st.nsec or 0, st.ino or 0 }, ":") or ""
end

---The conversation at the top of `id`'s parent chain.
---@param locations table<string, { parent: string|nil }>
---@param id string
---@return string
function M.root_of(locations, id)
  local seen = {}
  while locations[id] and locations[id].parent and not seen[id] do
    seen[id] = true
    id = locations[id].parent
  end
  return id
end

---Append one transcript line, stamped with the conversation's directory.
---@param store table
---@param record table
function M.write(store, record)
  record.cwd = store.cwd
  store.parts[#store.parts + 1] = vim.json.encode(record) .. "\n"
  store.content = nil
end

---Append a `user`/`assistant` entry.
---Every virtual store's human prompt lines must pass
---`origin = { kind = "human" }` in `extra` or bare flags (`m`) never settle
---(see `transcript.lua` `HUMAN_KIND`).
---@param store table
---@param role "user"|"assistant"
---@param content any
---@param ts string|nil
---@param extra table|nil Fields beside `message` (`uuid`, `origin`, `toolUseResult`, …).
function M.message(store, role, content, ts, extra)
  local record = { type = role, timestamp = ts, message = { role = role, content = content } }
  for key, value in pairs(extra or {}) do
    record[key] = value
  end
  M.write(store, record)
end

---Append the `<task-notification>` Claude's launcher writes when a background
---subagent ends (a queued `queue-operation`, never a prompt).
---@param store table
---@param task_id string The subagent.
---@param status string `completed`, `failed`, `cancelled`, …
---@param ts string|nil
---@param label string Who it was (`Codex`, `Antigravity`): the summary reads "<label> subagent <status>".
---@param duration_ms number|nil
function M.task_notification(store, task_id, status, ts, label, duration_ms)
  M.write(store, {
    type = "queue-operation",
    operation = "enqueue",
    timestamp = ts,
    content = "<task-notification><task-id>"
      .. task_id
      .. "</task-id><status>"
      .. status
      .. "</status><summary>"
      .. label
      .. " subagent "
      .. status
      .. "</summary>"
      .. (duration_ms and ("<usage><duration_ms>" .. math.floor(duration_ms) .. "</duration_ms></usage>") or "")
      .. "</task-notification>",
  })
end

---Append the `<task-notification>` Claude Code writes when a background command
---ends: the task, the call that started it, its output file, its status
---(`completed`, `failed`, `killed`) and the summary that carries the exit code.
---@param store table
---@param fields { task_id: string, tool_use_id: string|nil, output_file: string|nil, status: string, exit_code: integer|nil, description: string|nil }
---@param ts string|nil
function M.shell_notification(store, fields, ts)
  local what = 'Background command "' .. (fields.description or fields.task_id) .. '"'
  local summary
  if fields.status == "killed" then
    summary = what .. " was stopped"
  elseif fields.status == "failed" then
    summary = what .. " failed with exit code " .. tostring(fields.exit_code or 1)
  else
    summary = what .. " completed" .. (fields.exit_code and (" (exit code " .. fields.exit_code .. ")") or "")
  end
  M.write(store, {
    type = "queue-operation",
    operation = "enqueue",
    timestamp = ts,
    content = "<task-notification><task-id>"
      .. fields.task_id
      .. "</task-id>"
      .. (fields.tool_use_id and ("<tool-use-id>" .. fields.tool_use_id .. "</tool-use-id>") or "")
      .. (fields.output_file and ("<output-file>" .. fields.output_file .. "</output-file>") or "")
      .. "<status>"
      .. fields.status
      .. "</status><summary>"
      .. summary
      .. "</summary></task-notification>",
  })
end

---`is_path`, `path`, `child_path` for a store's scheme, and `id_of` when its
---ids fit one character class (OpenCode's does not and keeps its own).
---@param mod table The store, with `PREFIX`.
---@param id_class string|nil A Lua character class (`[%x%-]`).
function M.paths(mod, id_class)
  function mod.is_path(path)
    return type(path) == "string" and path:sub(1, #mod.PREFIX) == mod.PREFIX
  end

  function mod.path(id)
    return mod.PREFIX .. id .. ".jsonl"
  end

  function mod.child_path(root, id)
    return mod.PREFIX .. root .. "/subagents/agent-" .. id .. ".jsonl"
  end

  if id_class then
    local own = "/subagents/agent%-(" .. id_class .. "+)%.jsonl$"
    local root = "^" .. literal(mod.PREFIX) .. "(" .. id_class .. "+)%.jsonl$"
    function mod.id_of(path)
      if not mod.is_path(path) then
        return nil
      end
      return path:match(own) or path:match(root)
    end
  end
end

---`read`, `read_sync`, `read_tail_sync` over the store's `content`.
---@param mod table
function M.reads(mod)
  function mod.read(path, offset, len, cb)
    cb(mod.content(path):sub(offset + 1, offset + len), nil)
  end

  function mod.read_sync(path, len)
    return mod.content(path):sub(1, len)
  end

  function mod.read_tail_sync(path, len)
    local text = mod.content(path)
    return text:sub(math.max(1, #text - len + 1))
  end
end

---@class ClaudeCodeStoreSpec
---@field id_class string The ids' Lua character class.
---@field state fun(): table, table, table `stores`, `locations`, `children`, as they are now.
---@field scan fun(force: boolean|nil) Refreshes `locations` (throttled by the store).
---@field describe_child fun(meta: table, id: string, loc: table) Fills a subagent's `agentType`, `description`, `started` from what the store knows.
---@field listed (fun(loc: table): boolean)|nil Whether a top-level conversation is listed at all.
---@field unread_size (fun(loc: table): integer)|nil A listed row's size before its transcript was ever written.

---`content`, `stat`, the reads, `cwd_of`, `scandir`, `list`, `list_all`, and
---`paths`, written onto a store whose `refresh(id)` folds a conversation into
---`stores[id]`. Call once the store's `refresh` exists.
---@param mod table
---@param spec ClaudeCodeStoreSpec
function M.install(mod, spec)
  M.paths(mod, spec.id_class)
  M.reads(mod)
  local meta_pattern = "^"
    .. literal(mod.PREFIX)
    .. "("
    .. spec.id_class
    .. "+)/subagents/agent%-("
    .. spec.id_class
    .. "+)%.meta%.json$"
  local dir_pattern = "^" .. literal(mod.PREFIX) .. "(" .. spec.id_class .. "+)/subagents$"

  ---A subagent's descriptor, as `agent-<id>.meta.json` would hold it.
  ---@param path string
  ---@return string|nil json
  ---@return table|nil meta
  local function meta_at(path)
    local _, _, children = spec.state()
    local root, id = path:match(meta_pattern)
    local meta = root and children[root] and children[root][id]
    return meta and vim.json.encode(meta) or nil, meta
  end

  function mod.content(path)
    local meta = meta_at(path)
    if meta then
      return meta
    end
    local id = mod.id_of(path)
    if not id then
      return ""
    end
    mod.refresh(id)
    local stores = spec.state()
    local store = stores[id]
    if not store then
      return ""
    end
    store.content = store.content or table.concat(store.parts)
    return store.content
  end

  function mod.stat(path)
    local json, meta = meta_at(path)
    if meta then
      return { size = #json, mtime = meta.started or 0, ino = 1 }
    end
    local id = mod.id_of(path)
    if not id then
      return nil
    end
    local content = mod.content(path)
    local stores, locations = spec.state()
    local store, loc = stores[id], locations[id]
    if not store or (not loc and not store.path) then
      return nil
    end
    local mtime = (store.st and store.st.mtime and store.st.mtime > 0) and store.st.mtime or (loc and loc.mtime or 0)
    return { size = #content, mtime = mtime, ino = store.gen or 1 }
  end

  function mod.cwd_of(path)
    spec.scan()
    local _, locations = spec.state()
    local loc = locations[mod.id_of(path)]
    return loc and loc.cwd or nil
  end

  ---The `_io.scandir` of a conversation's `subagents/` directory: a descriptor
  ---and a transcript per subagent under it, at any depth.
  function mod.scandir(dir)
    local root = dir:match(dir_pattern)
    if not root then
      return nil
    end
    mod.refresh(root)
    local _, locations, children = spec.state()
    children[root] = children[root] or {}
    for id, loc in pairs(locations) do
      if loc.parent and M.root_of(locations, id) == root then
        local meta = children[root][id] or { requestShape = "background" }
        children[root][id] = meta
        spec.describe_child(meta, id, loc)
        meta.parentAgentId = loc.parent ~= root and loc.parent or nil
      end
    end
    local names = {}
    for id in pairs(children[root]) do
      names[#names + 1] = "agent-" .. id .. ".jsonl"
      names[#names + 1] = "agent-" .. id .. ".meta.json"
    end
    table.sort(names)
    return names
  end

  ---Whether a conversation ran in `target` (a canonical directory): its
  ---directory, or any of its workspaces.
  local function ran_in(loc, target, canonical)
    if not target then
      return true
    end
    for _, ws in ipairs(loc.workspaces or {}) do
      if canonical(ws) == target then
        return true
      end
    end
    return loc.cwd ~= nil and canonical(loc.cwd) == target
  end

  ---The top-level conversations that ran in `cwd` (every one for nil), newest
  ---first, as `transcript.list` rows.
  function mod.list(cwd)
    spec.scan()
    local stores, locations = spec.state()
    local canonical = require("claude_agents.utils").realpath
    local target = cwd and canonical(cwd) or nil
    local rows = {}
    for id, loc in pairs(locations) do
      if not loc.parent and ran_in(loc, target, canonical) and (not spec.listed or spec.listed(loc)) then
        local known = stores[id]
        local size = known and #table.concat(known.parts) or (spec.unread_size and spec.unread_size(loc) or 0)
        rows[#rows + 1] = {
          id = id,
          path = mod.path(id),
          size = size,
          mtime = loc.mtime or (loc.st and loc.st.mtime or 0),
          dir = loc.cwd,
        }
      end
    end
    table.sort(rows, function(a, b)
      return a.mtime > b.mtime
    end)
    return rows
  end

  function mod.list_all()
    return mod.list(nil)
  end
end

return M
