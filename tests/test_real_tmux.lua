local H = require("tests.helpers")
local actions = require("womni.actions")
local config = require("womni.config")
local spaces = require("womni.spaces")
local store = require("womni.store")
local terminal = require("womni.terminal")
local tmux = require("womni.tmux")

if vim.fn.executable("tmux") ~= 1 then
  io.write("  SKIP  tmux not installed; skipping real tmux integration suite\n")
  H.summary("test_real_tmux")
  return
end

local env = H.new_temp_env()
local sock = "womni-real-test-" .. tostring(vim.fn.getpid())
local restart_socket = sock .. "-restart"
local bin = config.get().tmux_bin or "tmux"

local function kill_test_server(socket)
  pcall(function()
    vim.system({ bin, "-L", socket, "kill-server" }):wait()
  end)
end

local function setup_real()
  H.setup_fresh_womni(env)
  config.get().tmux_socket = sock
  tmux.set_runner(nil)
  terminal.set_jobstart(nil)
  terminal.set_jobpid(nil)
end

local ok_all, err_all = pcall(function()
  setup_real()

  H.test("real tmux: create_session chained tags, list_sessions parsing, claim_guarded, capture_pane, kill_guarded", function()
    local tname = "womni-real-life"
    local ok_new, new_err = tmux.create_session({
      session_id = "rt-s1",
      space_id = "rt-sp1",
      run_id = "rt-r1",
      provider = "shell",
      tmux_session = tname,
      cwd = env.space_a,
      cmd = { "sh", "-c", "printf 'REAL_OK\\n'; sleep 30" },
      env = { WOMNI_RUN_ID = "rt-r1", WOMNI_JOURNAL_DIR = env.journal_dir },
    })
    H.assert_true(ok_new, "create_session failed: " .. tostring(new_err))

    local list, lerr = tmux.list_sessions()
    H.assert_true(list ~= nil, "list_sessions failed: " .. tostring(lerr))
    local found = nil
    for _, s in ipairs(list) do
      if s.name == tname then found = s end
    end
    H.assert_true(found ~= nil, "session found in list_sessions")
    H.assert_eq(found.owner, "1")
    H.assert_eq(found.run_id, "rt-r1")

    local claimed, cerr = tmux.claim_session_guarded({
      name = tname,
      run_id = "rt-r1",
      old_session_id = "rt-s1",
      old_space_id = "rt-sp1",
      new_session_id = "rt-s2",
      new_space_id = "rt-sp2",
    })
    H.assert_true(claimed, "claim_session_guarded failed: " .. tostring(cerr))

    vim.wait(300, function() return false end, 50)
    local cap, cap_err = tmux.capture_pane(tname, { start = "-" })
    H.assert_true(cap ~= nil, "capture_pane failed: " .. tostring(cap_err))
    H.assert_contains(cap, "REAL_OK")

    local killed, kerr = tmux.kill_session_guarded({
      name = tname,
      run_id = "rt-r1",
      session_id = "rt-s2",
      space_id = "rt-sp2",
      attached = 0,
    })
    H.assert_true(killed, "kill_session_guarded failed: " .. tostring(kerr))
  end)

  H.test("real tmux: remain-on-exit failed preserves non-zero crash status", function()
    local tname = "womni-real-crash"
    local ok_new, new_err = tmux.create_session({
      session_id = "rt-c1",
      space_id = "rt-sp1",
      run_id = "rt-cr1",
      provider = "shell",
      tmux_session = tname,
      cwd = env.space_a,
      cmd = { "sh", "-c", "printf 'CRASH_TAIL\\n'; exit 17" },
    })
    H.assert_true(ok_new, "create crash session failed: " .. tostring(new_err))
    local dead = vim.wait(3000, function()
      local info = tmux.inspect_session(tname)
      return info and info.exists and info.pane_dead
    end, 50)
    H.assert_true(dead, "pane stayed dead via remain-on-exit failed")
    local info = tmux.inspect_session(tname)
    H.assert_eq(info.pane_dead_status, 17, "captured exit code 17")
    local cap = tmux.capture_pane(tname, { start = "-20" })
    H.assert_contains(cap, "CRASH_TAIL")
    local killed = tmux.kill_session_guarded({
      name = tname,
      run_id = "rt-cr1",
      session_id = "rt-c1",
      space_id = "rt-sp1",
      attached = 0,
      pane_dead = true,
    })
    H.assert_true(killed, "guarded dead cleanup succeeded")
  end)

  H.test("real tmux: two-client guard refuses stop and delete_space!", function()
    local sp = spaces.create_space("rt-two", env.space_a)
    local sess = terminal.start_session({ space = sp, provider = "shell", cwd = env.space_a })
    H.assert_true(sess ~= nil, "started real tmux-backed session")

    -- Wait for our Neovim client to attach
    local attached_one = vim.wait(3000, function()
      local clients = tmux.list_clients(sess.tmux_session)
      return clients and #clients == 1
    end, 50)
    H.assert_true(attached_one, "first client attached")

    -- Attach a second tmux client using python pty so it stays attached
    local py = vim.fn.jobstart({
      "python3", "-c",
      string.format(
        "import pty, os, time, subprocess; e = os.environ.copy(); e['TERM'] = e.get('TERM') if e.get('TERM') not in (None, '', 'dumb') else 'xterm-256color'; m, s = pty.openpty(); p = subprocess.Popen([%q, '-L', %q, 'attach-session', '-t', %q], stdin=s, stdout=s, stderr=s, env=e); os.close(s); time.sleep(10); p.terminate()",
        bin, sock, "=" .. sess.tmux_session
      ),
    })
    local attached_two = vim.wait(3000, function()
      local clients = tmux.list_clients(sess.tmux_session)
      return clients and #clients >= 2
    end, 50)
    H.assert_true(attached_two, "second client attached")

    local stop_ok = terminal.stop_session(sess)
    H.assert_false(stop_ok, "stop_session refused with second client attached")
    local del_ok = actions.delete_space(sp.id, { force = true })
    H.assert_false(del_ok, "delete_space! refused with second client attached")

    local info = tmux.inspect_session(sess.tmux_session)
    H.assert_true(info and info.exists, "tmux session survived refused stop/delete")

    -- Detach second client and verify local sole-client stop succeeds
    pcall(vim.fn.jobstop, py)
    local back_to_one = vim.wait(3000, function()
      local clients = tmux.list_clients(sess.tmux_session)
      return clients and #clients == 1
    end, 50)
    H.assert_true(back_to_one, "back to single local client")

    local sole_stop_ok, sole_err = terminal.stop_session(sess)
    H.assert_true(sole_stop_ok, "sole local client stop succeeded: " .. tostring(sole_err))
    H.assert_true(store.get_session(sess.id).status == "stopped")
  end)

  H.test("real tmux: a fresh Neovim reconnects to the same running shell", function()
    local test_file = debug.getinfo(1, "S").source:sub(2)
    local fixture = vim.fs.joinpath(vim.fs.dirname(test_file), "fixtures", "restart_session.lua")
    for _, phase in ipairs({ "start", "reconnect" }) do
      local result = vim.system({
        vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-l", fixture,
        phase, env.base, restart_socket,
      }, { text = true, timeout = 20000 }):wait()
      H.assert_eq(result.code, 0, phase .. " subprocess output:\n" .. result.stderr .. result.stdout)
    end
  end)
end)

kill_test_server(sock)
kill_test_server(restart_socket)
if not ok_all then
  error(err_all, 0)
end

H.summary("test_real_tmux")
