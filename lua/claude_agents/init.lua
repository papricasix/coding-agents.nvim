-- Former module name (`claude_agents`). Modules now live under `coding_agents`;
-- this file keeps `require("claude_agents")` working (warning once), and
-- `coding_agents.compat` does the same for `require("claude_agents.<mod>")`.
local compat = require("coding_agents.compat")
compat.install()
return compat.load("claude_agents")
