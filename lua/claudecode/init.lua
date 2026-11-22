-- Former module name (`claudecode`). Modules now live under `coding_agents`;
-- this file keeps `require("claudecode")` working (warning once), and
-- `coding_agents.compat` does the same for `require("claudecode.<mod>")`.
local compat = require("coding_agents.compat")
compat.install()
return compat.load("claudecode")
