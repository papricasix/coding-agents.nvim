-- Relays one Antigravity hook payload to the Neovim that launched the CLI.
--
-- Run by `hook.sh` after the hook itself has returned, with the payload in a
-- file. The file was written while the CLI waited, so its modification time
-- orders the hooks as they were sent; it goes along so the receiver can put
-- reports that arrive out of order back in place.

local server = os.getenv("CODING_AGENTS_NVIM_SERVER")
if not server or server == "" then
  os.exit(0)
end

local uv = vim.uv or vim.loop
local data, emitted = nil, nil
local payload_file = arg and arg[1]
if type(payload_file) == "string" and payload_file ~= "" then
  local st = uv.fs_stat(payload_file)
  if st and type(st.mtime) == "table" then
    -- Microseconds: whole numbers a double holds exactly.
    emitted = st.mtime.sec * 1000000 + math.floor((st.mtime.nsec or 0) / 1000)
  end
  local file = io.open(payload_file, "rb")
  if file then
    data = file:read("*a")
    file:close()
  end
else
  data = io.read("*a")
end
if not data or data == "" then
  os.exit(0)
end

local tab = tonumber((os.getenv("CODING_AGENTS_NVIM_TAB") or ""):match("%d+") or "0") or 0
local agent = os.getenv("CODING_AGENTS_AGENT_ID") or ""
local launch_id = os.getenv("CODING_AGENTS_ANTIGRAVITY_LAUNCH_ID") or ""
local kind = server:match("^%d[%d%.]*:%d+$") and "tcp" or "pipe"

local ok, chan = pcall(vim.fn.sockconnect, kind, server, { rpc = true })
if ok and type(chan) == "number" and chan > 0 then
  pcall(
    vim.rpcrequest,
    chan,
    "nvim_exec_lua",
    [[
      local json, source_tab, agent_key, launch_id, emitted = ...
      vim.schedule(function()
        require("coding_agents.antigravity.bridge").ingest_hook(json, source_tab, agent_key, launch_id, emitted)
      end)
      return true
    ]],
    { data, tab, agent, launch_id, emitted }
  )
end

os.exit(0)
