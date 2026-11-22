-- claudecode.nvim Antigravity title reporter (cross-platform).
--
-- Configured per session via `agy --settings <tmpfile>` (`title.command`), so
-- the user's `~/.gemini/antigravity-cli/settings.json` is never modified.
--
-- Antigravity pipes a JSON session-state snapshot to stdin on state changes.
-- This script relays it to the launching Neovim over RPC, and if the user had
-- their own `title.command` configured (handed through
-- `CODING_AGENTS_ANTIGRAVITY_USER_TITLE_CMD`), chains it so their terminal title
-- continues working untouched.

local uv = vim.uv or vim.loop
local emitted_us = nil
if type(uv) == "table" and type(uv.gettimeofday) == "function" then
  local ok_t, sec, usec = pcall(uv.gettimeofday)
  if ok_t and type(sec) == "number" and type(usec) == "number" then
    emitted_us = sec * 1000000 + usec
  end
end

local data = io.read("*a") or ""

local server = os.getenv("CODING_AGENTS_NVIM_SERVER")
if server and server ~= "" and data ~= "" then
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
        local json, source_tab, agent_key, launch_id, ts_us = ...
        vim.schedule(function()
          require("coding_agents.antigravity.bridge").ingest_title(json, source_tab, agent_key, launch_id, ts_us)
        end)
        return true
      ]],
      { data, tab, agent, launch_id, emitted_us }
    )
  end
end

local user_cmd = os.getenv("CODING_AGENTS_ANTIGRAVITY_USER_TITLE_CMD")
if user_cmd and user_cmd ~= "" then
  local ok, out = pcall(vim.fn.system, { "sh", "-c", user_cmd }, data)
  if ok and type(out) == "string" and out ~= "" then
    io.write(out)
    os.exit(0)
  end
end

-- Print a readable fallback window title so agy does not blank the terminal title.
local ok_dec, parsed = pcall(vim.json.decode, data)
local title = (ok_dec and type(parsed) == "table" and type(parsed.conversation_title) == "string")
    and parsed.conversation_title
  or ""
if title ~= "" then
  io.write("✦ " .. title .. "\n")
else
  io.write("✦ Antigravity\n")
end

os.exit(0)
