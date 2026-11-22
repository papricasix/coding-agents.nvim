---@brief [[
--- Which CLI a launch runs: Claude Code, OpenCode, Codex or Antigravity — and,
--- per CLI, what the rest of the plugin needs to know about it (`DESCRIPTORS`).
---
--- Code outside a CLI's own modules asks the descriptor rather than naming the
--- CLI: `get(name)`, `others()` (every CLI but Claude, in a fixed order) and
--- `is_other(name)`. A CLI's modules follow one layout under its name:
--- `coding_agents.<name>` (config and id facts), `.launch`, `.bridge`, and
--- `coding_agents.agents.<name>_store` for the agents view.
---
--- Which CLI a launch runs is, in order, the first that says:
---   1. the launch profile asked for (`ga`/`gi`, `:ClaudeCodeProfile`,
---      `:ClaudeCodeAgentNew <profile>`) — its `backend`;
---   2. the conversation the launch resumes — a command line naming one, or the
---      id an agent is launched with — since a conversation only continues in
---      the CLI that holds it (`of`);
---   3. for a tab's own terminal, the conversation session persistence has for
---      that tab;
---   4. `profiles.default`, when set;
---   5. the `backend` option.
---@brief ]]
---@module 'coding_agents.backend'

local utils = require("coding_agents.utils")

local M = {}

---@alias ClaudeCodeBackend "claude"|"opencode"|"codex"|"antigravity"

---A module of a CLI's own, by the layout every CLI follows.
---@param name string
---@param part string|nil `launch`, `bridge`, …; nil for the CLI's main module.
---@return table
local function mod(name, part)
  return require("coding_agents." .. name .. (part and ("." .. part) or ""))
end

---@param id any
---@return boolean
local function uuid_shaped(id)
  return type(id) == "string" and id:match("^%x+%-%x+%-%x+%-%x+%-%x+$") ~= nil
end

---@param value any
---@return boolean
local function non_empty(value)
  return type(value) == "string" and value ~= ""
end

---A profile field that takes any non-empty string.
---@param name string
---@return ClaudeCodeProfileField
local function text_field(name)
  return { name = name, check = non_empty, message = "must be a non-empty string" }
end

---A profile field that takes one of a CLI's own words.
---@param name string
---@param words fun(): table<string, boolean> Read when checked, from the CLI's module.
---@param message string
---@return ClaudeCodeProfileField
local function word_field(name, words, message)
  return {
    name = name,
    check = function(value)
      return type(value) == "string" and words()[value] == true
    end,
    message = message,
  }
end

---@class ClaudeCodeProfileField
---@field name string The profile key (`model`, `effort`, …).
---@field check fun(value: any): boolean
---@field message string What the value must be, after `profiles.list[i].<name> `.
---@field value? fun(text: string): any|nil What `launch_parts` hands on; the text itself when absent.

---@class ClaudeCodeBackendDescriptor
---@field name ClaudeCodeBackend
---@field label string What it is called in messages.
---@field article "a"|"an" For "a Codex conversation", "an OpenCode conversation".
---@field other? boolean Every CLI but Claude (set from `name`).
---@field beta? boolean Still maturing; shown as "beta" after its rows in the profile menu.
---@field install? string How to install it, for `:checkhealth`. Every CLI but Claude.
---@field module string|nil `coding_agents.<name>`.
---@field launch string|nil `coding_agents.<name>.launch`: `build`, `started`, `tab_started`, `ended`, `forget_tab`, `tab_session`.
---@field bridge string|nil `coding_agents.<name>.bridge`: `get`, `track`, `untrack`.
---@field store string|nil `coding_agents.agents.<name>_store`: its conversations as transcripts.
---@field icons_key string|nil The `status` option drawing its conversations (`<name>_icons`).
---@field newline string|nil What its prompt takes as a newline (sent as typed keys); nil for Claude's `\` + Enter.
---@field term_patterns string[] Lua patterns of its executable in a terminal buffer's name.
---@field scratch string|nil Lua pattern of a file in the scratch directory it gives a conversation (drawn like Claude's scratchpad).
---@field profile { fields: ClaudeCodeProfileField[], unset: string|nil } The profile fields it takes, in display order; `unset`: what a profile setting none of them runs on.
---@field argv { flags: string[]|nil, subcommands: string[]|nil, id: (fun(value: any): boolean)|nil }|nil How a command line names its conversation: a flag's value or a subcommand's argument, accepted when `id` (default `owns`) says so.
---@field owns? fun(id: any): boolean Pure: no I/O, no `vim.fn`, fast-context safe. Every CLI but Claude.
---@field owns_on_disk (fun(id: any): boolean)|nil For ids shaped like another CLI's: asks the CLI's state.
---@field resumable (fun(id: string): boolean|nil)|nil Whether a launch can open the conversation again.
---@field new_agent_id (fun(opts: { cwd: string, name: string|nil, profile: string|nil, model: any, effort: string|nil }): (string|nil, string|nil))|nil `err, id` for a new agents-view conversation.
---@field agent_args (fun(session_id: string, opts: { resume: boolean, fork: boolean }): (string|nil, string|nil, string|nil, string|nil))|nil `err, flag, target_id, launch_id` for an agent's launch: the arguments naming its conversation, the conversation it opens (a fork's copy), and the id its launch is wound down by when that is not the conversation.
---@field names_at_launch boolean|nil A new agent's name goes to the launch (`build`'s `name`).
---@field forks_in_tui boolean|nil Fork mode is the launch's to carry out (`build`'s `fork`): the CLI forks a resumed conversation inside its TUI, not through `agent_args`.
---@field mcp_session (fun(meta: table): (string|nil, string|nil))|nil From a `tools/call`'s `_meta` on the shared HTTP endpoint: the session it came from, and a second id to look up when the first is not followed.
---@field setup_parts string[]|nil Modules whose `setup()` runs at plugin setup, after the main module's.
---@field exit_first { [1]: string, [2]: string }[]|nil `{ part, function }` run first on `VimLeavePre`, when loaded.
---@field exit_last { [1]: string, [2]: string }[]|nil `{ part, function }` run last on `VimLeavePre`, when loaded.

---@type ClaudeCodeBackendDescriptor[]
M.DESCRIPTORS = {
  {
    name = "claude",
    label = "Claude",
    article = "a",
    term_patterns = { "claude" },
    profile = {
      fields = {
        {
          name = "model",
          check = function(value)
            return type(value) == "string"
          end,
          message = "must be a string",
        },
      },
    },
  },
  {
    name = "opencode",
    label = "OpenCode",
    article = "an",
    beta = true,
    install = "Install OpenCode: https://opencode.ai",
    term_patterns = { "opencode" },
    argv = { flags = { "--session", "-s" } },
    profile = {
      fields = {
        {
          name = "model",
          check = function(value)
            return type(value) == "string" and value:match("^[^/%s]+/%S+$") ~= nil
          end,
          message = 'must be "provider/model" for an OpenCode profile',
          value = function(text)
            local provider, model = text:match("^([^/]+)/(.+)$")
            return provider and { providerID = provider, id = model } or nil
          end,
        },
        text_field("agent"),
      },
      unset = "OpenCode's own model and agent",
    },
    owns = function(id)
      return mod("opencode").is_session_id(id)
    end,
    resumable = function(id)
      return mod("opencode", "sessions").resumable(id)
    end,
    new_agent_id = function()
      return nil, mod("opencode", "ids").new_session_id()
    end,
    agent_args = function(session_id, opts)
      local target = session_id
      if opts.resume and opts.fork then
        local err, forked =
          mod("opencode", "api").call_sync("POST", "/api/session/" .. session_id .. "/fork", { body = {} }, 10000)
        if err or type(forked) ~= "table" or type(forked.id) ~= "string" then
          return "could not fork the OpenCode session: " .. tostring(err)
        end
        target = forked.id
      end
      -- OpenCode names its conversation the same way whether it exists or not;
      -- a new one's name becomes its title (see `opencode.launch`).
      return nil, "--session " .. target, target
    end,
    names_at_launch = true,
    mcp_session = function(meta)
      local id = meta[mod("opencode", "mcp").SESSION_META]
      return non_empty(id) and id or nil
    end,
    exit_last = { { "mcp", "shutdown" }, { "events", "stop" } },
  },
  {
    name = "codex",
    label = "Codex",
    article = "a",
    beta = true,
    install = "Install the Codex CLI (`codex`)",
    term_patterns = { "codex" },
    argv = { subcommands = { "resume", "fork" } },
    profile = {
      fields = {
        text_field("model"),
        text_field("effort"),
        word_field("approval", function()
          return mod("codex").APPROVALS
        end, 'must be "untrusted", "on-request" or "never"'),
        word_field("sandbox", function()
          return mod("codex").SANDBOXES
        end, 'must be "read-only", "workspace-write" or "danger-full-access"'),
      },
      unset = "Codex's own settings",
    },
    owns = function(id)
      return mod("codex").is_thread_id(id)
    end,
    -- Once Codex has written its rollout file.
    resumable = function(id)
      return mod("codex").rollout_path(id) ~= nil
    end,
    -- Codex picks its own ids: the thread is made first, named if it has one.
    new_agent_id = function(opts)
      return mod("codex", "launch").new_agent_thread(opts)
    end,
    -- The thread exists already: the agents view created it, or it is the one
    -- being resumed. Its name was set when it was created.
    agent_args = function(session_id, opts)
      local target = session_id
      if opts.resume and opts.fork then
        local err, forked = mod("codex", "threads").fork_sync(session_id)
        if err or not forked then
          return tostring(err)
        end
        target = forked
      end
      return nil, "--resume " .. target, target
    end,
    mcp_session = function(meta)
      return non_empty(meta.threadId) and meta.threadId or nil
    end,
    setup_parts = { "mcp" },
    -- Before other cleanup can fail or drain callbacks that might start it
    -- again. Only this Neovim's owned app-server is stopped.
    exit_first = { { "server", "shutdown" } },
  },
  {
    name = "antigravity",
    label = "Antigravity",
    article = "an",
    beta = true,
    install = "Install the Antigravity CLI (`agy`)",
    term_patterns = { "antigravity", "[:/%s]agy%f[%W]" },
    -- Each conversation gets `brain/<id>/scratch/` (1.5.13); the artifacts
    -- beside it (plans, walkthroughs) are for the user to read.
    scratch = "[/\\]antigravity%-cli[/\\]brain[/\\]%x+%-%x+%-%x+%-%x+%-%x+[/\\]scratch[/\\][^/\\]",
    -- Its ids are shaped like Claude's, so the flag alone says whose they are.
    argv = { flags = { "--conversation" }, id = uuid_shaped },
    profile = {
      fields = {
        text_field("model"),
        word_field("effort", function()
          return mod("antigravity").EFFORTS
        end, 'must be "low", "medium", "high", "xhigh" or "max"'),
        word_field("mode", function()
          return mod("antigravity").MODES
        end, 'must be "accept-edits", "auto" or "plan"'),
        text_field("agent"),
      },
      unset = "Antigravity's own defaults",
    },
    owns = function(id)
      return mod("antigravity").is_known_or_pending(id)
    end,
    owns_on_disk = function(id)
      return mod("antigravity").is_conversation_id(id)
    end,
    -- Once Antigravity has written its conversation database or brain
    -- directory; a placeholder from before the first prompt never is.
    resumable = function(id)
      local antigravity = mod("antigravity")
      if antigravity.is_pending_id(id) then
        return false
      end
      return antigravity.conversation_exists(id)
    end,
    new_agent_id = function()
      return nil, mod("antigravity", "launch").new_agent_id()
    end,
    -- A launch is followed by its own id: the conversation id is not known
    -- before the first prompt and changes under `/new`, `/fork`, `/resume`.
    agent_args = function(session_id, opts)
      if not opts.resume or mod("antigravity").is_pending_id(session_id) then
        return nil, "", session_id, session_id
      end
      return nil, "--conversation " .. session_id, session_id, session_id
    end,
    -- Neither has a flag: a name is typed as `/rename` after the first turn,
    -- a fork as `/fork` once the resumed conversation is idle (the bridge).
    names_at_launch = true,
    forks_in_tui = true,
    mcp_session = function(meta)
      local launch = meta["coding_agents/launch_id"]
      local id = meta["antigravity.google/root_conversation_id"] or meta["antigravity.google/conversation_id"] or launch
      return non_empty(id) and id or nil, non_empty(launch) and launch or nil
    end,
    setup_parts = { "mcp" },
    exit_last = { { "launch", "cleanup" } },
  },
}

--- Every backend, and what it is called in messages.
M.LABELS = {}

---@type table<string, ClaudeCodeBackendDescriptor>
local by_name = {}

---@type ClaudeCodeBackendDescriptor[]
local others = {}

for _, desc in ipairs(M.DESCRIPTORS) do
  desc.other = desc.name ~= "claude"
  if desc.other then
    desc.module = "coding_agents." .. desc.name
    desc.launch = desc.module .. ".launch"
    desc.bridge = desc.module .. ".bridge"
    desc.store = "coding_agents.agents." .. desc.name .. "_store"
    desc.icons_key = desc.name .. "_icons"
    -- Ctrl+J: these prompts read a backslash as text.
    desc.newline = "\n"
    others[#others + 1] = desc
  end
  by_name[desc.name] = desc
  M.LABELS[desc.name] = desc.label
end

---A backend's descriptor.
---@param name any
---@return ClaudeCodeBackendDescriptor|nil
function M.get(name)
  return type(name) == "string" and by_name[name] or nil
end

---Every backend but Claude, in a fixed order (the order ids are told apart in).
---@return ClaudeCodeBackendDescriptor[]
function M.others()
  return others
end

---Whether `name` is a backend other than Claude. False for nil and unknown names.
---@param name any
---@return boolean
function M.is_other(name)
  local desc = M.get(name)
  return desc ~= nil and desc.other == true
end

---Every backend's name, Claude first.
---@return string[]
function M.names()
  local names = {}
  for _, desc in ipairs(M.DESCRIPTORS) do
    names[#names + 1] = desc.name
  end
  return names
end

---A backend's own module (`part` nil) or one of its parts, loaded.
---@param name string
---@param part string|nil
---@return table|nil
function M.module(name, part)
  if not M.is_other(name) then
    return nil
  end
  return mod(name, part)
end

---A backend's launch module, loaded; nil for Claude.
---@param name any
---@return table|nil
function M.launch(name)
  local desc = M.get(name)
  return desc and desc.launch and require(desc.launch) or nil
end

---Whether a terminal buffer's name names one of the CLIs (`term://…claude…`).
---@param buf_name string
---@return boolean
function M.names_cli(buf_name)
  if type(buf_name) ~= "string" then
    return false
  end
  for _, desc in ipairs(M.DESCRIPTORS) do
    for _, pattern in ipairs(desc.term_patterns) do
      if buf_name:match(pattern) then
        return true
      end
    end
  end
  return false
end

---Which CLI a hook-shaped event was translated from (`event.<name> = true`);
---nil for one Claude's own hook sent.
---@param event any
---@return ClaudeCodeBackend|nil
function M.of_event(event)
  if type(event) ~= "table" then
    return nil
  end
  for _, desc in ipairs(others) do
    if event[desc.name] == true then
      return desc.name
    end
  end
  return nil
end

---@type ClaudeCodeBackend
local default_backend = "claude"

---@param full_config table|nil The full plugin config.
function M.setup(full_config)
  local wanted = type(full_config) == "table" and full_config.backend or nil
  default_backend = M.LABELS[wanted] and wanted or "claude"
end

---Every other CLI's `setup`: its main module with the full config, then its
---`setup_parts`.
---@param full_config table|nil
function M.setup_clis(full_config)
  for _, desc in ipairs(others) do
    require(desc.module).setup(full_config)
    for _, part in ipairs(desc.setup_parts or {}) do
      mod(desc.name, part).setup()
    end
  end
end

---Neovim is exiting: run each CLI's `exit_first` or `exit_last` steps whose
---module is loaded (nothing is loaded just to stop it), each in a `pcall`.
---@param phase "first"|"last"
function M.exit(phase)
  for _, desc in ipairs(others) do
    for _, step in ipairs(desc["exit_" .. phase] or {}) do
      local loaded = package.loaded[desc.module .. "." .. step[1]]
      if type(loaded) == "table" and type(loaded[step[2]]) == "function" then
        pcall(loaded[step[2]])
      end
    end
  end
end

---The backend plain launches use (the `backend` option).
---@return ClaudeCodeBackend
function M.default()
  return default_backend
end

---The backend a conversation id belongs to: `ses_…` is OpenCode's, a version 7
---UUID Codex's, a pending or already-known Antigravity id Antigravity's, any
---other UUID Claude's. Pure (no filesystem I/O, no `vim.fn`, fast-context safe).
---@param id string|nil
---@return ClaudeCodeBackend|nil
function M.of(id)
  if type(id) ~= "string" then
    return nil
  end
  -- In order: Codex's version 7 UUIDs before Antigravity's, which match any.
  for _, desc in ipairs(others) do
    if desc.owns(id) then
      return desc.name
    end
  end
  if uuid_shaped(id) then
    return "claude"
  end
  return nil
end

---`of`, asking a CLI's state where ids of one shape belong to two CLIs: a UUID
---`of` calls Claude's is another CLI's when that CLI has it on disk. Not for
---fast contexts or per-row paints.
---@param id string|nil
---@return ClaudeCodeBackend|nil
function M.of_disk(id)
  local named = M.of(id)
  if named ~= "claude" then
    return named
  end
  for _, desc in ipairs(others) do
    if desc.owns_on_disk and desc.owns_on_disk(id) then
      return desc.name
    end
  end
  return named
end

---@class ClaudeCodeBackendQuery
---@field profile string|table|nil
---@field cmd_args string|nil
---@field session_id string|nil
---@field tab integer|nil A tab's own launch: the tab.
---@field cwd string|nil

---@param query ClaudeCodeBackendQuery
---@return ClaudeCodeBackend
function M.resolve(query)
  query = query or {}
  local profiles = require("coding_agents.profiles")

  if query.profile ~= nil then
    local profile = profiles.get(query.profile)
    if profile then
      return profiles.backend(profile)
    end
  end

  local session_id = query.session_id
  local argv_backend = nil
  if not session_id and type(query.cmd_args) == "string" and query.cmd_args ~= "" then
    local words = utils.shell_split(query.cmd_args)
    session_id, argv_backend = profiles.session_of_argv(words)
  end
  local named = argv_backend or M.of_disk(session_id)
  if named then
    return named
  end

  if query.tab then
    local ok, session_state = pcall(require, "coding_agents.session_state")
    if ok and session_state.is_enabled() and not session_state.is_disowned(query.tab) then
      local record = session_state.get(query.tab)
      local recorded = record and M.of_disk(record.session_id)
      if recorded then
        return recorded
      end
    end
  end

  local default = profiles.default()
  if default then
    return profiles.backend(default)
  end
  return default_backend
end

---The name a backend goes by in messages.
---@param backend string|nil
---@return string
function M.label(backend)
  return M.LABELS[backend] or M.LABELS.claude
end

---Test/reload helper.
function M._reset()
  default_backend = "claude"
end

return M
