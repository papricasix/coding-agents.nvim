---@brief [[
--- Normalized model and reasoning-effort catalog across all supported backends.
---
--- Each backend exposes its available models differently:
---   * Claude Code: static `config.models`
---   * OpenCode: `GET /api/model`
---   * Codex: paginated `model/list` JSON-RPC (with per-model `supportedReasoningEfforts`)
---   * Antigravity: `agy models` (with fixed effort levels `low`..`max`)
---
--- This module presents one asynchronous shape to launch UIs (`ga` model and
--- effort picker) while keeping cancellation safe when a float closes mid-fetch.
---@brief ]]
---@module 'coding_agents.model_catalog'

local M = {}

---@class ClaudeCodeEffortOption
---@field value string Value sent to the CLI or API.
---@field label string Display label for the effort bar.
---@field description string|nil Optional explanation (Codex advertises one per level).

---@class ClaudeCodeModelItem
---@field id string Canonical model identifier (also used for search matching).
---@field name string Human-readable display name.
---@field value any Value passed as a launch `model` override.
---@field description string|nil Optional short description.
---@field is_default boolean|nil True when the backend marks this model as default.
---@field efforts ClaudeCodeEffortOption[]|nil Per-model effort options (Codex, OpenCode, grouped Antigravity).
---@field variants table<string, string>|nil Map of effort value -> underlying model id (Antigravity).
---@field default_effort string|nil Backend default effort for this model (Codex).

---@class ClaudeCodeModelCatalog
---@field backend ClaudeCodeBackend
---@field models ClaudeCodeModelItem[]
---@field efforts ClaudeCodeEffortOption[]|nil Backend-wide (or default-model) effort options.

--- Ordered effort levels for Claude Code and Antigravity.
local EFFORT_ORDER = { "low", "medium", "high", "xhigh", "max" }

---@param words string[]
---@return ClaudeCodeEffortOption[]
local function effort_options(words)
  local out = {}
  for _, word in ipairs(words) do
    out[#out + 1] = { value = word, label = word }
  end
  return out
end

---Backend effort levels known before any async model fetch completes.
---Returns nil when the backend advertises efforts per model (Codex, OpenCode).
---@param backend string|nil
---@return ClaudeCodeEffortOption[]|nil
function M.static_efforts(backend)
  if backend == "antigravity" or backend == "claude" then
    return effort_options(EFFORT_ORDER)
  end
  return nil
end

---Effective effort options for the currently highlighted model item (or nil for
---the `(default)` row).
---@param catalog ClaudeCodeModelCatalog|nil
---@param model_item ClaudeCodeModelItem|nil
---@return ClaudeCodeEffortOption[]|nil
function M.efforts_for(catalog, model_item)
  if type(model_item) == "table" and type(model_item.efforts) == "table" and #model_item.efforts > 0 then
    return model_item.efforts
  end
  if type(catalog) == "table" and type(catalog.efforts) == "table" and #catalog.efforts > 0 then
    return catalog.efforts
  end
  return nil
end

---@param raw any
---@return ClaudeCodeEffortOption[]|nil
local function normalize_codex_efforts(raw)
  if type(raw) ~= "table" or #raw == 0 then
    return nil
  end
  local out = {}
  local seen = {}
  for _, entry in ipairs(raw) do
    local value, desc
    if type(entry) == "string" then
      value = entry
    elseif type(entry) == "table" and type(entry.reasoningEffort) == "string" then
      value = entry.reasoningEffort
      desc = type(entry.description) == "string" and entry.description ~= "" and entry.description or nil
    end
    if value and value ~= "" and not seen[value] then
      seen[value] = true
      out[#out + 1] = { value = value, label = value, description = desc }
    end
  end
  return #out > 0 and out or nil
end

---@param cb fun(err: string|nil, catalog: ClaudeCodeModelCatalog|nil)
---@return fun() cancel
local function list_claude(cb)
  local ok_main, main = pcall(require, "coding_agents")
  local claude_models = ok_main
    and main.state
    and main.state.config
    and main.state.config.claude
    and main.state.config.claude.models
  local raw = claude_models or (ok_main and main.state and main.state.config and main.state.config.models)
  if type(raw) ~= "table" then
    raw = require("coding_agents.config").defaults.models or {}
  end
  local models = {}
  for _, entry in ipairs(raw) do
    if type(entry) == "table" and type(entry.value) == "string" and entry.value ~= "" then
      models[#models + 1] = {
        id = entry.value,
        name = (type(entry.name) == "string" and entry.name ~= "") and entry.name or entry.value,
        value = entry.value,
      }
    end
  end
  cb(nil, { backend = "claude", models = models, efforts = M.static_efforts("claude") })
  return function() end
end

---@param raw any
---@return ClaudeCodeEffortOption[]|nil
local function normalize_opencode_variants(raw)
  if type(raw) ~= "table" or #raw == 0 then
    return nil
  end
  local out = {}
  local seen = {}
  for _, entry in ipairs(raw) do
    local id = type(entry) == "table" and type(entry.id) == "string" and entry.id or nil
    if id and id ~= "" and not seen[id] then
      seen[id] = true
      out[#out + 1] = { value = id, label = id }
    end
  end
  return #out > 0 and out or nil
end

---@param opts { cwd: string|nil }
---@param cb fun(err: string|nil, catalog: ClaudeCodeModelCatalog|nil)
---@return fun() cancel
local function list_opencode(opts, cb)
  local cancelled = false
  local cwd = (opts and opts.cwd) or vim.fn.getcwd()
  require("coding_agents.opencode.api").models(cwd, function(err, data)
    if cancelled then
      return
    end
    if err or type(data) ~= "table" then
      cb(tostring(err or "could not list OpenCode models"), nil)
      return
    end
    local models = {}
    for _, item in ipairs(data) do
      if
        type(item) == "table"
        and item.enabled ~= false
        and type(item.providerID) == "string"
        and item.providerID ~= ""
        and type(item.id) == "string"
        and item.id ~= ""
      then
        local full_id = item.providerID .. "/" .. item.id
        models[#models + 1] = {
          id = full_id,
          name = (type(item.name) == "string" and item.name ~= "") and item.name or full_id,
          value = { providerID = item.providerID, id = item.id },
          efforts = normalize_opencode_variants(item.variants),
        }
      end
    end
    table.sort(models, function(a, b)
      return a.id < b.id
    end)
    cb(nil, { backend = "opencode", models = models, efforts = nil })
  end)
  return function()
    cancelled = true
  end
end

---@param cb fun(err: string|nil, catalog: ClaudeCodeModelCatalog|nil)
---@return fun() cancel
local function list_codex(cb)
  local cancelled = false
  local server = require("coding_agents.codex.server")
  local models = {}
  local default_efforts = nil
  local first_efforts = nil

  local function page(cursor)
    server.request("model/list", { cursor = cursor }, function(err, result)
      if cancelled then
        return
      end
      if err or type(result) ~= "table" then
        cb(tostring(err or "could not list Codex models"), nil)
        return
      end
      for _, item in ipairs(result.data or {}) do
        if type(item) == "table" and not item.hidden then
          local id = (type(item.model) == "string" and item.model ~= "" and item.model)
            or (type(item.id) == "string" and item.id ~= "" and item.id)
            or nil
          if id then
            local efforts = normalize_codex_efforts(item.supportedReasoningEfforts)
            if efforts then
              if not first_efforts then
                first_efforts = efforts
              end
              if item.isDefault == true and not default_efforts then
                default_efforts = efforts
              end
            end
            models[#models + 1] = {
              id = id,
              name = (type(item.displayName) == "string" and item.displayName ~= "") and item.displayName or id,
              value = id,
              description = type(item.description) == "string" and item.description ~= "" and item.description or nil,
              is_default = item.isDefault == true,
              efforts = efforts,
              default_effort = type(item.defaultReasoningEffort) == "string"
                  and item.defaultReasoningEffort ~= ""
                  and item.defaultReasoningEffort
                or nil,
            }
          end
        end
      end
      if type(result.nextCursor) == "string" and result.nextCursor ~= "" then
        page(result.nextCursor)
        return
      end
      cb(nil, {
        backend = "codex",
        models = models,
        efforts = default_efforts or first_efforts,
      })
    end)
  end

  page(nil)
  return function()
    cancelled = true
  end
end

---@param cb fun(err: string|nil, catalog: ClaudeCodeModelCatalog|nil)
---@return fun() cancel
local function list_antigravity(cb)
  local cancelled = false
  local efforts = M.static_efforts("antigravity")
  local effort_rank = {}
  for i, word in ipairs(EFFORT_ORDER) do
    effort_rank[word] = i
  end

  require("coding_agents.antigravity.models").list(function(err, raw)
    if cancelled then
      return
    end
    if err or type(raw) ~= "table" then
      cb(tostring(err or "could not list Antigravity models"), {
        backend = "antigravity",
        models = {},
        efforts = efforts,
      })
      return
    end

    local models = {}
    local grouped = {}
    for _, item in ipairs(raw) do
      if type(item) == "table" and type(item.id) == "string" and item.id ~= "" then
        local base_id, suffix = item.id:match("^(.+)%-([^%-]+)$")
        if base_id and effort_rank[suffix] then
          local entry = grouped[base_id]
          if not entry then
            local raw_name = (type(item.name) == "string" and item.name ~= "") and item.name or item.id
            local clean_name = raw_name:gsub("%s*%([^()]+%)%s*$", "")
            if clean_name == "" then
              clean_name = base_id
            end
            entry = {
              id = base_id,
              name = clean_name,
              value = item.id,
              efforts = {},
              variants = {},
              _default_rank = effort_rank[suffix],
            }
            grouped[base_id] = entry
            models[#models + 1] = entry
          end
          if not entry.variants[suffix] then
            entry.variants[suffix] = item.id
            entry.efforts[#entry.efforts + 1] = { value = suffix, label = suffix }
          end
          -- Prefer medium/high as the fallback value when no effort is picked.
          if suffix == "medium" or (suffix == "high" and entry._default_rank ~= effort_rank.medium) then
            entry.value = item.id
            entry._default_rank = effort_rank[suffix]
          end
        else
          models[#models + 1] = {
            id = item.id,
            name = (type(item.name) == "string" and item.name ~= "") and item.name or item.id,
            value = item.id,
          }
        end
      end
    end

    for _, entry in ipairs(models) do
      if entry.efforts then
        table.sort(entry.efforts, function(a, b)
          return (effort_rank[a.value] or 99) < (effort_rank[b.value] or 99)
        end)
        entry._default_rank = nil
      end
    end

    cb(nil, { backend = "antigravity", models = models, efforts = efforts })
  end)
  return function()
    cancelled = true
  end
end

---Fetch available models and effort levels for a backend.
---@param backend ClaudeCodeBackend|nil Defaults to `"claude"`.
---@param opts { cwd: string|nil }|nil
---@param cb fun(err: string|nil, catalog: ClaudeCodeModelCatalog|nil)
---@return fun() cancel Stops `cb` from firing if the caller closes first.
function M.list(backend, opts, cb)
  backend = backend or "claude"
  if backend == "opencode" then
    return list_opencode(opts or {}, cb)
  elseif backend == "codex" then
    return list_codex(cb)
  elseif backend == "antigravity" then
    return list_antigravity(cb)
  end
  return list_claude(cb)
end

return M
