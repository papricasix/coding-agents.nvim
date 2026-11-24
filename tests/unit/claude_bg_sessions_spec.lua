-- luacheck: globals expect
require("tests.busted_setup")

describe("claude.bg_sessions", function()
  local bg_sessions
  local files
  local alive
  local real_decode
  local scandir_calls
  local scandir_order
  local now_ms
  local orig_uv_kill

  before_each(function()
    if vim and vim._mock and vim._mock.reset then
      vim._mock.reset()
    end
    real_decode = vim.json.decode
    vim.json.decode = _G.json_decode
    local uv = vim.uv or vim.loop
    orig_uv_kill = uv and uv.kill or nil
    package.loaded["coding_agents.claude.bg_sessions"] = nil
    bg_sessions = require("coding_agents.claude.bg_sessions")
    files = {}
    alive = {}
    scandir_calls = 0
    scandir_order = nil
    now_ms = 10000
    bg_sessions._now_ms = function()
      return now_ms
    end
    bg_sessions._io = {
      config_dir = function()
        return "/cfg"
      end,
      scandir = function(dir)
        scandir_calls = scandir_calls + 1
        if dir ~= "/cfg/sessions" then
          return nil
        end
        if scandir_order ~= nil then
          return scandir_order
        end
        local names = {}
        for name in pairs(files) do
          names[#names + 1] = name
        end
        table.sort(names)
        return names
      end,
      read_sync = function(path)
        local name = path:match("([^/\\]+)$")
        return name and files[name] or nil
      end,
      pid_alive = function(pid)
        return alive[pid] == true
      end,
    }
  end)

  after_each(function()
    local uv = vim.uv or vim.loop
    if uv then
      uv.kill = orig_uv_kill
    end
    vim.json.decode = real_decode
    package.loaded["coding_agents.claude.bg_sessions"] = nil
  end)

  it("finds a live background session by sessionId (case-insensitive)", function()
    alive[2001] = true
    files["2001.json"] = vim.json.encode({
      pid = 2001,
      sessionId = "4F17A547-2521-41C7-89BD-57299CFDAE68",
      kind = "bg",
      jobId = "4f17a547",
      status = "idle",
      cwd = "/proj",
    })

    local found = bg_sessions.find("4f17a547-2521-41c7-89bd-57299cfdae68")
    expect(found).not_to_be_nil()
    expect(found.job_id).to_be("4f17a547")
    expect(found.pid).to_be(2001)
    expect(found.kind).to_be("bg")
    expect(found.status).to_be("idle")
  end)

  it("ignores interactive sessions, daemons, spares, dead pids, and invalid job ids", function()
    alive[1001] = true
    alive[1002] = true
    alive[1003] = true
    alive[1004] = false
    alive[1005] = true
    files["1001.json"] =
      vim.json.encode({ pid = 1001, sessionId = "s-interactive", kind = "interactive", jobId = "aaaa1111" })
    files["1002.json"] = vim.json.encode({ pid = 1002, sessionId = "s-daemon", kind = "daemon", jobId = "bbbb2222" })
    files["1003.json"] =
      vim.json.encode({ pid = 1003, sessionId = "s-spare", kind = "bg", jobId = "cccc3333", spare = true })
    files["1004.json"] = vim.json.encode({ pid = 1004, sessionId = "s-dead", kind = "bg", jobId = "dddd4444" })
    files["1005.json"] = vim.json.encode({ pid = 1005, sessionId = "s-bad-id", kind = "bg", jobId = "../evil" })

    expect(bg_sessions.find("s-interactive")).to_be_nil()
    expect(bg_sessions.find("s-daemon")).to_be_nil()
    expect(bg_sessions.find("s-spare")).to_be_nil()
    expect(bg_sessions.find("s-dead")).to_be_nil()
    expect(bg_sessions.find("s-bad-id")).to_be_nil()
  end)

  it("accepts daemon-worker sessions and lists all live background sessions", function()
    alive[3001] = true
    files["3001.json"] = vim.json.encode({
      pid = 3001,
      sessionId = "worker-sess",
      kind = "daemon-worker",
      jobId = "w3001",
      status = "busy",
    })
    files["not-json.txt"] = "ignored"

    local all = bg_sessions.list()
    expect(all["worker-sess"]).not_to_be_nil()
    expect(all["worker-sess"].job_id).to_be("w3001")
    expect(bg_sessions.find("worker-sess").job_id).to_be("w3001")
  end)

  it("handles malformed JSON, missing sessions directory, and empty session ids", function()
    alive[4001] = true
    files["4001.json"] = "{not valid json"
    files["4002.json"] = ""
    expect(bg_sessions.find(nil)).to_be_nil()
    expect(bg_sessions.find("")).to_be_nil()
    expect(next(bg_sessions.list({ fresh = true }))).to_be_nil()

    bg_sessions._io.scandir = function()
      return nil
    end
    expect(next(bg_sessions.list({ fresh = true }))).to_be_nil()
  end)

  it("caches scans for 1000ms unless fresh = true or reset() is called", function()
    alive[5001] = true
    files["5001.json"] = vim.json.encode({ pid = 5001, sessionId = "s-cache", kind = "bg", jobId = "j5001" })

    expect(bg_sessions.find("s-cache").job_id).to_be("j5001")
    expect(scandir_calls).to_be(1)

    -- Within TTL: reuses cached scan.
    now_ms = 10500
    expect(bg_sessions.find("s-cache").job_id).to_be("j5001")
    expect(scandir_calls).to_be(1)

    -- Explicit fresh bypasses cache.
    expect(bg_sessions.find("s-cache", { fresh = true }).job_id).to_be("j5001")
    expect(scandir_calls).to_be(2)

    -- After TTL expires, rescans automatically.
    now_ms = 11500
    expect(bg_sessions.find("s-cache").job_id).to_be("j5001")
    expect(scandir_calls).to_be(3)

    -- reset() invalidates immediately.
    bg_sessions.reset()
    expect(bg_sessions.find("s-cache").job_id).to_be("j5001")
    expect(scandir_calls).to_be(4)
  end)

  it("resolves duplicate sessionId records deterministically by sorted filename", function()
    alive[2000] = true
    alive[9999] = true
    files["2000.json"] = vim.json.encode({ pid = 2000, sessionId = "dup-sess", kind = "bg", jobId = "oldjob" })
    files["9999.json"] = vim.json.encode({ pid = 9999, sessionId = "dup-sess", kind = "bg", jobId = "newjob" })

    scandir_order = { "9999.json", "2000.json" }
    expect(bg_sessions.find("dup-sess", { fresh = true }).job_id).to_be("newjob")

    scandir_order = { "2000.json", "9999.json" }
    expect(bg_sessions.find("dup-sess", { fresh = true }).job_id).to_be("newjob")
  end)

  describe("_pid_alive", function()
    local uv

    before_each(function()
      uv = vim.uv or vim.loop
      assert.is_table(uv)
    end)

    it("treats truthy uv.kill and EPERM as alive, and rejects ESRCH, EINVAL, and invalid pids", function()
      uv.kill = function()
        return 0
      end
      expect(bg_sessions._pid_alive(2001)).to_be_true()
      expect(bg_sessions._pid_alive(0)).to_be_false()
      expect(bg_sessions._pid_alive(-5)).to_be_false()
      expect(bg_sessions._pid_alive(1)).to_be_false()
      expect(bg_sessions._pid_alive(12.5)).to_be_false()
      expect(bg_sessions._pid_alive("2001")).to_be_false()

      uv.kill = function()
        return nil, "EPERM: operation not permitted"
      end
      expect(bg_sessions._pid_alive(2001)).to_be_true()

      uv.kill = function()
        return nil, "ESRCH: no such process"
      end
      expect(bg_sessions._pid_alive(2001)).to_be_false()

      uv.kill = function()
        return nil, "EINVAL: invalid argument"
      end
      expect(bg_sessions._pid_alive(2001)).to_be_false()
    end)
  end)
end)
