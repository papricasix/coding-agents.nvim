-- luacheck: globals expect
require("tests.busted_setup")

-- The plugin's own Codex app-server: the WebSocket it speaks over a unix
-- socket, JSON-RPC on top, and the process's lifecycle.
describe("the Codex server", function()
  local frame = require("claude_agents.server.frame")
  local utils = require("claude_agents.server.utils")
  local real_decode

  before_each(function()
    real_decode = vim.json.decode
    vim.json.decode = _G.json_decode
    for _, name in ipairs({
      "claude_agents.codex",
      "claude_agents.codex.ws",
      "claude_agents.codex.rpc",
      "claude_agents.codex.server",
    }) do
      package.loaded[name] = nil
    end
  end)

  after_each(function()
    vim.json.decode = real_decode
  end)

  ---A frame as the server sends it (unmasked).
  local function server_frame(opcode, payload, fin)
    return frame.create_frame(opcode, payload, fin, false)
  end

  describe("WebSocket", function()
    local ws

    before_each(function()
      ws = require("claude_agents.codex.ws")
    end)

    it("asks for an upgrade on / and checks the server's accept key", function()
      local request = ws.handshake_request("dGhlIHNhbXBsZSBub25jZQ==")
      assert_contains(request, "GET / HTTP/1.1\r\n")
      assert_contains(request, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n")
      assert_contains(request, "Sec-WebSocket-Version: 13\r\n")
      expect(request:sub(-4)).to_be("\r\n\r\n")
      local accept = utils.generate_accept_key("dGhlIHNhbXBsZSBub25jZQ==")
      local head = "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nsec-websocket-accept: " .. accept
      assert.is_true((ws.check_handshake(head, "dGhlIHNhbXBsZSBub25jZQ==")))
      assert.is_false((ws.check_handshake(head, "b3RoZXIga2V5IGVudGlyZWx5")))
      local ok, err = ws.check_handshake("HTTP/1.1 403 Forbidden\r\n", "x")
      assert.is_false(ok)
      assert_contains(err, "403 Forbidden")
    end)

    it("joins fragments, answers pings and reports a close, wherever the bytes split", function()
      local texts, pings, closed = {}, {}, nil
      local feed = ws.decoder(function(text)
        texts[#texts + 1] = text
      end, function(payload)
        pings[#pings + 1] = payload
      end, function(code, reason)
        closed = { code, reason }
      end)
      local stream = server_frame(frame.OPCODE.TEXT, '{"a":1}', true)
        .. server_frame(frame.OPCODE.TEXT, '{"b":', false)
        .. server_frame(frame.OPCODE.PING, "hi", true)
        .. server_frame(frame.OPCODE.CONTINUATION, "2}", true)
        .. server_frame(frame.OPCODE.TEXT, string.rep("x", 70000), true)
        .. server_frame(frame.OPCODE.CLOSE, utils.uint16_to_bytes(1001) .. "bye", true)
      for i = 1, #stream, 7 do
        feed(stream:sub(i, i + 6))
      end
      expect(#texts).to_be(3)
      expect(texts[1]).to_be('{"a":1}')
      expect(texts[2]).to_be('{"b":2}')
      expect(#texts[3]).to_be(70000)
      expect(pings[1]).to_be("hi")
      expect(closed[1]).to_be(1001)
      expect(closed[2]).to_be("bye")
    end)

    it("connects, sends masked frames and hands over what the server sends", function()
      local written, reader = {}, nil
      local pipe = {
        write = function(_, data)
          written[#written + 1] = data
        end,
        read_start = function(_, cb)
          reader = cb
        end,
        read_stop = function() end,
        close = function() end,
        is_closing = function()
          return false
        end,
      }
      ws._connect = function(path, cb)
        expect(path).to_be("/run/x.sock")
        cb(nil, pipe)
      end
      local opened, messages, closed = nil, {}, nil
      local sock = ws.connect("/run/x.sock", {
        on_open = function(s)
          opened = s
        end,
        on_message = function(text)
          messages[#messages + 1] = text
        end,
        on_close = function(reason)
          closed = reason
        end,
      })
      local key = written[1]:match("Sec%-WebSocket%-Key: ([^\r\n]+)")
      assert.is_false(sock.send("too early"))
      reader(
        nil,
        "HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: " .. utils.generate_accept_key(key) .. "\r\n\r\n"
      )
      expect(opened).to_be(sock)
      assert.is_true(sock.send('{"id":1}'))
      local sent = frame.parse_frame(written[#written])
      assert.is_true(sent.masked)
      expect(sent.payload).to_be('{"id":1}')
      reader(nil, server_frame(frame.OPCODE.TEXT, '{"method":"x"}', true))
      expect(messages[1]).to_be('{"method":"x"}')
      reader(nil, nil)
      assert_contains(closed, "closed")
      assert.is_false(sock.is_open())
    end)

    it("gives up on a server that refuses the upgrade", function()
      local reader
      ws._connect = function(_, cb)
        cb(nil, {
          write = function() end,
          read_start = function(_, fn)
            reader = fn
          end,
          read_stop = function() end,
          close = function() end,
          is_closing = function()
            return false
          end,
        })
      end
      local closed
      ws.connect("/x", {
        on_message = function() end,
        on_close = function(reason)
          closed = reason
        end,
      })
      reader(nil, "HTTP/1.1 404 Not Found\r\n\r\n")
      assert_contains(closed, "404")
    end)

    it("closes a connection that arrives after cancellation", function()
      local connected, closed, reading = nil, 0, false
      ws._connect = function(_, cb)
        connected = cb
      end
      local sock = ws.connect("/x", { on_message = function() end, on_close = function() end })
      sock.close()
      connected(nil, {
        close = function()
          closed = closed + 1
        end,
        read_start = function()
          reading = true
        end,
        write = function() end,
      })
      assert.equals(1, closed)
      assert.is_false(reading)
    end)
  end)

  describe("JSON-RPC", function()
    local rpc, sent, client

    before_each(function()
      rpc = require("claude_agents.codex.rpc")
      sent = {}
      client = rpc.new(function(text)
        sent[#sent + 1] = _G.json_decode(text)
        return true
      end)
    end)

    it("answers a request with its result, or its error", function()
      local got, failed
      local id = client:request("thread/list", { limit = 3 }, function(err, result)
        got = { err, result }
      end)
      expect(sent[1].method).to_be("thread/list")
      expect(sent[1].id).to_be(id)
      expect(sent[1].params.limit).to_be(3)
      client:receive('{"id":' .. id .. ',"result":{"data":[1,2]}}')
      expect(got[1]).to_be_nil()
      expect(#got[2].data).to_be(2)
      local id2 = client:request("thread/resume", { threadId = "x" }, function(err)
        failed = err
      end)
      client:receive('{"id":' .. id2 .. ',"error":{"code":-32600,"message":"no rollout found"}}')
      expect(failed).to_be("no rollout found (-32600)")
    end)

    it("hands notifications and server requests to every listener, in order", function()
      local heard = {}
      client:listen(function(method, params, request_id)
        heard[#heard + 1] = { method, params.threadId, request_id }
      end)
      local stop = client:listen(function(method)
        heard[#heard + 1] = { "second " .. method }
      end)
      client:receive('{"method":"thread/started","params":{"threadId":"t1"}}')
      stop()
      client:receive('{"method":"item/fileChange/requestApproval","id":0,"params":{"threadId":"t1"}}')
      expect(#heard).to_be(3)
      expect(heard[1][1]).to_be("thread/started")
      expect(heard[2][1]).to_be("second thread/started")
      expect(heard[3][3]).to_be(0)
    end)

    it("fails what is waiting when the connection goes, and a request it could not send", function()
      local errs = {}
      client:request("a", nil, function(err)
        errs[#errs + 1] = err
      end)
      client:fail_all("gone")
      expect(errs[1]).to_be("gone")
      local offline = rpc.new(function()
        return false
      end)
      offline:request("b", nil, function(err)
        errs[#errs + 1] = err
      end)
      assert_contains(errs[2], "not connected")
    end)

    it("sends notifications and answers server requests", function()
      client:notify("initialized")
      client:respond(0, { decision = "accept" })
      expect(sent[1].method).to_be("initialized")
      expect(sent[1].id).to_be_nil()
      expect(sent[2].id).to_be(0)
      expect(sent[2].result.decision).to_be("accept")
    end)
  end)

  describe("process", function()
    local server, codex, spawned, stopped, removed, handlers, sent, poll
    local real_defer

    before_each(function()
      -- Request timeouts never fire here: the mock's defer_fn would run them at once.
      real_defer = vim.defer_fn
      vim.defer_fn = function()
        return {
          stop = function() end,
          close = function() end,
          is_closing = function()
            return false
          end,
        }
      end
      codex = require("claude_agents.codex")
      codex.setup({ codex = { cmd = "codex --profile x" } })
      server = require("claude_agents.codex.server")
      spawned, stopped, removed, sent = {}, {}, {}, {}
      server._spawn = function(argv, opts)
        spawned[#spawned + 1] = { argv = argv, opts = opts }
        return 42
      end
      server._stop_job = function(job)
        stopped[#stopped + 1] = job
      end
      server._remove = function(path)
        removed[#removed + 1] = path
      end
      server._exists = function()
        return true
      end
      server._version = function()
        return "9.9.9"
      end
      poll = nil
      server._every = function(_, fn)
        poll = fn
        return function()
          poll = nil
        end
      end
      server._ws = function()
        return {
          connect = function(_, h)
            handlers = h
            local sock = {
              send = function(text)
                sent[#sent + 1] = _G.json_decode(text)
                return true
              end,
              close = function() end,
              is_open = function()
                return true
              end,
            }
            return sock
          end,
        }
      end
    end)

    after_each(function()
      server._reset()
      vim.defer_fn = real_defer
    end)

    ---Start it, and play the server: the socket appears, the upgrade succeeds,
    ---`initialize` is answered.
    local function bring_up()
      local result = {}
      server.ensure(function(err, rpc)
        result.err, result.rpc = err, rpc
      end)
      poll()
      handlers.on_open({})
      local init = sent[#sent]
      handlers.on_message('{"id":' .. init.id .. ',"result":{"userAgent":"codex"}}')
      return result, init
    end

    it("runs the Codex command as an app-server on this Neovim's socket, with what features add", function()
      server.contribute(function()
        return { args = { "-c", 'mcp_servers.nvim.url="http://127.0.0.1:1/mcp"' }, env = { NVIM_TOKEN = "t" } }
      end)
      local argv, env = server.command("/run/s.sock")
      expect(table.concat(argv, " ")).to_be(
        'codex --profile x app-server --listen unix:///run/s.sock -c mcp_servers.nvim.url="http://127.0.0.1:1/mcp"'
      )
      expect(env.NVIM_TOKEN).to_be("t")
      assert_contains(server.socket_path(), "claude_agents-codex-")
    end)

    it("starts once for every caller, introduces itself and opts out of streamed text", function()
      local second
      local result, init = bring_up()
      server.ensure(function(err)
        second = err or "ok"
      end)
      expect(#spawned).to_be(1)
      expect(result.err).to_be_nil()
      assert.is_truthy(result.rpc)
      expect(second).to_be("ok")
      expect(init.method).to_be("initialize")
      expect(init.params.clientInfo.name).to_be("claude_agents")
      expect(init.params.clientInfo.version).to_be("9.9.9")
      assert.is_true(init.params.capabilities.experimentalApi)
      local opted = false
      for _, method in ipairs(init.params.capabilities.optOutNotificationMethods) do
        opted = opted or method == "item/agentMessage/delta"
      end
      assert.is_true(opted)
      expect(sent[#sent].method).to_be("initialized")
      assert.is_true(server.is_ready())
      expect(removed[1]).to_be(server.socket_path())
    end)

    it("passes requests on, and every notification to listeners", function()
      local heard = {}
      server.listen(function(method, params)
        heard[#heard + 1] = method .. ":" .. tostring(params.threadId)
      end)
      bring_up()
      local answer
      server.request("thread/list", { limit = 1 }, function(err, result)
        answer = err or result.data[1]
      end)
      local req = sent[#sent]
      expect(req.method).to_be("thread/list")
      handlers.on_message('{"id":' .. req.id .. ',"result":{"data":["t1"]}}')
      expect(answer).to_be("t1")
      handlers.on_message('{"method":"thread/started","params":{"threadId":"t2"}}')
      expect(heard[1]).to_be("claude_agents/connected:nil")
      expect(heard[2]).to_be("thread/started:t2")
    end)

    it("fails waiters when the command cannot start, and starts again next time", function()
      server._spawn = function()
        return -1
      end
      local err
      server.ensure(function(e)
        err = e
      end)
      assert_contains(err, "could not start")
      expect(server.status().status).to_be("stopped")
      server._spawn = function(argv, opts)
        spawned[#spawned + 1] = { argv = argv, opts = opts }
        return 43
      end
      local result = bring_up()
      expect(result.err).to_be_nil()
    end)

    for _, stage in ipairs({ "upgrade", "initialize" }) do
      it("times out a stalled " .. stage .. " and permits retry", function()
        codex.setup({ codex = { server_timeout_ms = 100 } })
        local now, failed = 0, nil
        server._now = function()
          return now
        end
        server.ensure(function(err)
          failed = err
        end)
        poll()
        if stage == "initialize" then
          handlers.on_open({})
        end
        local old_handlers = handlers
        now = 101
        assert.is_function(poll)
        poll()
        assert_contains(failed, "100 ms")
        assert.equals("stopped", server.status().status)
        assert.equals(42, stopped[1])
        assert.is_nil(poll)
        local result = bring_up()
        assert.is_nil(result.err)
        old_handlers.on_close("late callback")
        assert.is_true(server.is_ready())
        assert.equals(2, #spawned)
      end)
    end

    it("says when it went, and fails what was waiting on it", function()
      local heard, failed = {}, nil
      server.listen(function(method, params)
        heard[#heard + 1] = method .. (params.reason and (":" .. params.reason) or "")
      end)
      bring_up()
      server.request("thread/read", { threadId = "t" }, function(err)
        failed = err
      end)
      spawned[1].opts.on_exit(42, 1)
      assert_contains(failed, "exited (1)")
      assert_contains(heard[#heard], "claude_agents/closed:the Codex server exited (1)")
      assert.is_false(server.is_ready())
    end)

    it("stops its process and socket, allowing an explicit restart", function()
      bring_up()
      server.stop()
      expect(stopped[1]).to_be(42)
      expect(removed[#removed]).to_be(server.socket_path())
      expect(server.status().status).to_be("stopped")
      expect(bring_up().err).to_be_nil()
      expect(#spawned).to_be(2)
    end)

    it("waits for process exit and refuses restarts from shutdown callbacks", function()
      bring_up()
      local retry_err, closed_err, waited
      server.request("thread/read", { threadId = "t" }, function()
        server.ensure(function(err)
          retry_err = err
        end)
      end)
      server.listen(function(method)
        if method == server.CLOSED then
          server.ensure(function(err)
            closed_err = err
          end)
        end
      end)
      server._wait_job = function(job)
        waited = job
        expect(stopped[1]).to_be(job)
        expect(server.status().status).to_be("stopped")
      end
      server.shutdown()
      expect(waited).to_be(42)
      expect(retry_err).to_be("Neovim is exiting")
      expect(closed_err).to_be("Neovim is exiting")
      expect(#spawned).to_be(1)
      server.shutdown()
      expect(#stopped).to_be(1)
    end)

    it("shuts down during startup and rejects later requests", function()
      local starting_err, later_err, waited
      server.ensure(function(err)
        starting_err = err
      end)
      server._wait_job = function(job)
        waited = job
      end
      server.shutdown()
      server.request("thread/list", {}, function(err)
        later_err = err
      end)
      assert.is_truthy(starting_err)
      expect(later_err).to_be("Neovim is exiting")
      expect(waited).to_be(42)
      expect(#spawned).to_be(1)
    end)
  end)
end)
