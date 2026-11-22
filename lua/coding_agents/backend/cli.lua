---@brief [[
--- What every other CLI's module (OpenCode, Codex, Antigravity) needs from its
--- configuration block: `setup`, `config`, `cmd_argv`, `available`, `_reset`.
---
--- `install` writes them onto the backend's module table. Each reads the module
--- through that table on every call, so a spec that replaces `cmd_argv` on the
--- module also changes what `available` asks about.
---@brief ]]
---@module 'coding_agents.backend.cli'

local M = {}

---@class ClaudeCodeBackendCliSpec
---@field key string The config block's name (`opencode`, `codex`, `antigravity`).
---@field defaults table The block's defaults; `defaults.cmd` is also the command when none is configured.
---@field on_setup fun(full_config: table|nil)|nil Runs after the block is read.
---@field on_reset fun()|nil Runs after the block is reset.

---@param mod table The backend's module.
---@param spec ClaudeCodeBackendCliSpec
---@return table mod
function M.install(mod, spec)
  local config = vim.deepcopy(spec.defaults)

  ---@param full_config table|nil The full plugin config.
  function mod.setup(full_config)
    local opts = type(full_config) == "table" and full_config[spec.key] or nil
    config = vim.tbl_deep_extend("force", vim.deepcopy(spec.defaults), type(opts) == "table" and opts or {})
    if spec.on_setup then
      spec.on_setup(full_config)
    end
  end

  ---The backend's config block.
  ---@return table
  function mod.config()
    return config
  end

  ---The command as an argv prefix.
  ---@return string[]
  function mod.cmd_argv()
    local cmd = type(config.cmd) == "string" and config.cmd ~= "" and config.cmd or spec.defaults.cmd
    local ok, argv = pcall(function()
      return require("coding_agents.utils").parse_command(cmd)
    end)
    if ok and type(argv) == "table" and #argv > 0 then
      return argv
    end
    return { cmd }
  end

  ---Whether the executable is on PATH.
  ---@return boolean
  function mod.available()
    local exe = mod.cmd_argv()[1]
    local ok, result = pcall(function()
      return vim.fn.executable(exe)
    end)
    return ok and result == 1
  end

  ---Test/reload helper.
  function mod._reset()
    config = vim.deepcopy(spec.defaults)
    if spec.on_reset then
      spec.on_reset()
    end
  end

  return mod
end

return M
