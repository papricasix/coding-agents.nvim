---@brief [[
--- OpenAI Codex as the agent behind a launch, next to Claude Code and OpenCode.
---
--- Codex's TUI is a client of an app-server: a JSON-RPC service over WebSocket
--- that owns threads (conversations), runs turns and tools, and announces every
--- step to each connected client. The plugin runs an app-server of its own, one
--- per Neovim, and launches every Codex TUI against it (`--remote`), so it is a
--- client of the same server as the TUIs it starts:
---   * a launch creates its thread on that server before the TUI starts, and the
---     TUI resumes it — Codex picks thread ids itself, so this is how a launch
---     knows its conversation;
---   * the server's notifications are translated into the hook events every
---     consumer already reads;
---   * the agents view reads finished conversations from Codex's rollout files.
---
--- This module holds the configuration and the facts about ids every other part
--- needs.
---@brief ]]
---@module 'claude_agents.codex'

local M = {}

M.DEFAULTS = {
  cmd = "codex",
  server_timeout_ms = 15000,
  request_timeout_ms = 15000,
}

-- `setup`, `config` (the `codex` block), `cmd_argv`, `available`, `_reset`.
require("claude_agents.backend.cli").install(M, { key = "codex", defaults = M.DEFAULTS })

---Whether a conversation id is Codex's: a UUID of version 7, which is how Codex
---mints thread ids (the version digit is the first of the third group). Claude
---Code's ids, and the ones the plugin mints for Claude, are version 4.
---@param id any
---@return boolean
function M.is_thread_id(id)
  return type(id) == "string"
    and id:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-7%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
end

---Where Codex keeps its state: `$CODEX_HOME`, else `~/.codex`.
---@return string
function M.home()
  local env = os.getenv("CODEX_HOME")
  if type(env) == "string" and env ~= "" then
    return (env:gsub("/+$", ""))
  end
  return vim.fn.expand("~/.codex")
end

---The rollout file a thread's history is written to, if it has one:
---`<home>/sessions/YYYY/MM/DD/rollout-<local time>-<id>.jsonl` (a reverted
---thread's file adds `_<rollout id>` after the id; archived ones move to
---`<home>/archived_sessions/`). A glob, so callers keep it off hot paths.
---@param id string
---@return string|nil
function M.rollout_path(id)
  if not M.is_thread_id(id) then
    return nil
  end
  local home = M.home()
  for _, pattern in ipairs({
    home .. "/sessions/*/*/*/rollout-*-" .. id .. ".jsonl",
    home .. "/sessions/*/*/*/rollout-*-" .. id .. "_*.jsonl",
    home .. "/archived_sessions/rollout-*-" .. id .. ".jsonl",
  }) do
    local ok, hits = pcall(vim.fn.glob, pattern, true, true)
    if ok and type(hits) == "table" and #hits > 0 then
      table.sort(hits)
      return hits[#hits]
    end
  end
  return nil
end

--- The mark a Codex conversation's row carries in the agents view, unless a
--- launch profile gives it its own.
M.MARK = "⬡"

return M
