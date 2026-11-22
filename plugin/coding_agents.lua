if vim.fn.has("nvim-0.10.0") ~= 1 then
  vim.api.nvim_err_writeln("coding-agents.nvim requires Neovim >= 0.10.0")
  return
end

if vim.g.loaded_coding_agents or vim.g.loaded_claudecode then
  return
end
vim.g.loaded_coding_agents = 1
vim.g.loaded_claudecode = 1

-- Previous module names (`claudecode`, `claude_agents`) still resolve to
-- `coding_agents` with a one-time warning.
require("coding_agents.compat").install()

local auto_setup = vim.g.coding_agents_auto_setup or vim.g.claudecode_auto_setup
if auto_setup then
  vim.defer_fn(function()
    require("coding_agents").setup(auto_setup)
  end, 0)
end

local main_module_ok, _ = pcall(require, "coding_agents")
if not main_module_ok then
  vim.notify("coding-agents.nvim: Failed to load main module. Plugin may not function correctly.", vim.log.levels.ERROR)
end
