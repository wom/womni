local H = require("tests.helpers")
local journal = require("womni.journal")
local review = require("womni.review")
local sidebar = require("womni.sidebar")
local spaces = require("womni.spaces")
local store = require("womni.store")
local terminal = require("womni.terminal")
local util = require("womni.util")

local env = H.new_temp_env()
local ctx = H.setup_fresh_womni(env)

H.test("casual nvim <file> launch does not trigger auto audit", function()
  H.assert_false(review.should_auto_audit(), "auto_open_on_empty defaults to false")
end)

H.test("weekend detach/reconnect preserves process, unread Done, pending Needs you, and scrollback", function()
  local sp = spaces.create_space("work", env.space_a)
  local s_done = terminal.start_session({ space = sp, provider = "codex", cwd = env.space_a })
  local s_need = terminal.start_session({ space = sp, provider = "agy", cwd = env.space_a })

  -- Simulate weekend passing: client detached, Neovim closed/reopened
  ctx.mock_server.sessions[s_done.tmux_session].scrollback = "weekend output line\n"
  ctx.mock_server.sessions[s_need.tmux_session].pane_title = "1 needs you · approve edit"
  util.atomic_write_file(
    journal.journal_path(s_done.run_id),
    vim.json.encode({ event_id = "wk1", provider = "codex", run_id = s_done.run_id, event = "Stop", ts = ctx.mock_server.sessions[s_done.tmux_session].created + 3600 }) .. "\n"
  )
  ctx.advance_clock(3 * 86400) -- 3 days later (Monday)
  store.save()

  -- Simulate fresh Neovim restart loading saved state while tmux server kept running
  local saved_server = ctx.mock_server
  local sep = require("womni.tmux").field_separator()
  ctx = H.setup_fresh_womni(env)
  ctx.mock_server = saved_server
  require("womni.tmux").set_runner(function(argv)
    local function flag_val(flag)
      for idx = 1, #argv - 1 do
        if argv[idx] == flag then
          return argv[idx + 1]
        end
      end
      return nil
    end
    local function strip_eq(t)
      if type(t) ~= "string" then return t end
      if t:sub(1, 1) == "=" then t = t:sub(2) end
      if t:sub(-1) == ":" then t = t:sub(1, -2) end
      return t
    end
    for _, a in ipairs(argv) do
      if a == "list-sessions" then
        local lines = {}
        for _, s in pairs(saved_server.sessions) do
          table.insert(lines, table.concat({
            s.name, tostring(s.created), tostring(s.attached),
            s.pane_dead and "1" or "0", s.pane_dead and tostring(s.pane_dead_status) or "",
            s.opts["@womni_owner"] or "", s.opts["@womni_session_id"] or "",
            s.opts["@womni_space_id"] or "", s.opts["@womni_run_id"] or "",
            s.opts["@womni_provider"] or "", s.opts["@womni_cwd"] or "",
            s.pane_current_path, ((s.pane_title or ""):gsub("\t", " ")),
          }, sep))
        end
        return { code = 0, stdout = table.concat(lines, "\n") .. "\n", stderr = "" }
      elseif a == "capture-pane" then
        local target = strip_eq(flag_val("-t"))
        local s = saved_server.sessions[target]
        return { code = 0, stdout = s and s.scrollback or "", stderr = "" }
      end
    end
    return { code = 0, stdout = "", stderr = "" }
  end)

  local res, err = review.audit()
  H.assert_true(res ~= nil, err)
  H.assert_eq(res.matched_count, 2, "both sessions matched on Monday")
  H.assert_true(journal.is_running(), "journal watcher started on audit with live sessions")
  local reloaded_done = store.get_session(s_done.id)
  local reloaded_need = store.get_session(s_need.id)
  H.assert_eq(reloaded_done.status, "done", "unread Done preserved across weekend")
  H.assert_eq(reloaded_need.status, "needs_you", "agy title Needs you preserved across detach")

  local sb_buf = terminal.open_scrollback(reloaded_done)
  H.assert_contains(table.concat(vim.api.nvim_buf_get_lines(sb_buf, 0, -1, false), "\n"), "weekend output line")
end)

H.test("persisted journal_offset keeps acknowledged Idle session from resurrecting as Done on restart", function()
  local env_i = H.new_temp_env()
  local ctx_i = H.setup_fresh_womni(env_i)
  local sp = spaces.create_space("idlespace", env_i.space_a)
  local sess = terminal.start_session({ space = sp, provider = "codex", cwd = env_i.space_a })
  local jpath = journal.journal_path(sess.run_id)
  util.atomic_write_file(
    jpath,
    vim.json.encode({ event_id = "stop1", provider = "codex", run_id = sess.run_id, event = "Stop", native_id = "cid-idle", ts = 1700000010 }) .. "\n"
  )
  journal.replay_run(sess.run_id)
  H.assert_eq(sess.native_id, "cid-idle", "native_id captured")
  H.assert_eq(sess.status, "idle", "viewed Stop went straight to idle")
  H.assert_true((sess.journal_offset or 0) > 0, "journal_offset advanced and saved")

  -- Simulate restart with same surviving tmux server
  local saved_srv = ctx_i.mock_server
  local sep = require("womni.tmux").field_separator()
  H.setup_fresh_womni(env_i)
  require("womni.tmux").set_runner(function(argv)
    for _, a in ipairs(argv) do
      if a == "list-sessions" then
        local lines = {}
        for _, s in pairs(saved_srv.sessions) do
          table.insert(lines, table.concat({
            s.name, tostring(s.created), "0", "0", "",
            s.opts["@womni_owner"], s.opts["@womni_session_id"],
            s.opts["@womni_space_id"], s.opts["@womni_run_id"],
            s.opts["@womni_provider"], s.opts["@womni_cwd"],
            s.pane_current_path, "",
          }, sep))
        end
        return { code = 0, stdout = table.concat(lines, "\n") .. "\n", stderr = "" }
      end
    end
    return { code = 0, stdout = "", stderr = "" }
  end)
  review.audit()
  local reloaded = store.get_session(sess.id)
  H.assert_eq(reloaded.status, "idle", "idle session did NOT resurrect as unread Done")
  H.assert_eq(reloaded.native_id, "cid-idle", "native_id survived restart")
end)

H.test("missing tmux (code 127) and permission error return error instead of wiping live sessions", function()
  local env_e = H.new_temp_env()
  H.setup_fresh_womni(env_e)
  local sp = spaces.create_space("safe", env_e.space_a)
  local sess = terminal.start_session({ space = sp, provider = "codex", cwd = env_e.space_a })
  local jpath = journal.journal_path(sess.run_id)
  util.atomic_write_file(jpath, vim.json.encode({ event_id = "e1", run_id = sess.run_id, event = "UserPromptSubmit" }) .. "\n")

  require("womni.tmux").set_runner(function()
    return { code = 127, stdout = "", stderr = "ENOENT: no such file or directory" }
  end)
  local list, lerr = require("womni.tmux").list_sessions()
  H.assert_true(list == nil and lerr ~= nil, "ENOENT returns error, not empty list")
  review.audit()
  H.assert_true(store.state.audit_stale, "audit marked stale on ENOENT")
  H.assert_true(sess.status ~= "stopped", "running session NOT marked stopped on ENOENT")
  H.assert_true(util.file_exists(jpath), "journal NOT deleted on ENOENT")
end)

H.test("detached pane_dead crashed session is cleaned up by review.audit()", function()
  local env_d = H.new_temp_env()
  local ctx_d = H.setup_fresh_womni(env_d)
  local sp = spaces.create_space("deadspace", env_d.space_a)
  local sess = terminal.start_session({ space = sp, provider = "codex", cwd = env_d.space_a })
  local ts = ctx_d.mock_server.sessions[sess.tmux_session]
  ts.pane_dead = true
  ts.pane_dead_status = 7
  ts.scrollback = "fatal crash while detached\n"
  -- Write unread native_id before audit cleans up & prunes journal
  util.atomic_write_file(
    journal.journal_path(sess.run_id),
    vim.json.encode({ event_id = "nid1", provider = "codex", run_id = sess.run_id, event = "SessionStart", native_id = "cid-dead" }) .. "\n"
  )
  review.audit()
  H.assert_eq(sess.status, "stopped", "dead detached session marked stopped")
  H.assert_eq(sess.last_exit_code, 7, "dead exit code captured")
  H.assert_contains(sess.last_error, "fatal crash while detached")
  H.assert_eq(sess.native_id, "cid-dead", "unread native_id replayed before prune")
  H.assert_eq(ctx_d.mock_server.sessions[sess.tmux_session], nil, "dead tmux session killed")
end)

H.test("tab character in pane_title does not corrupt tmux list-sessions parsing", function()
  local env_t = H.new_temp_env()
  local ctx_t = H.setup_fresh_womni(env_t)
  local sp = spaces.create_space("tabtitle", env_t.space_a)
  local sess = terminal.start_session({ space = sp, provider = "agy", cwd = env_t.space_a })
  ctx_t.mock_server.sessions[sess.tmux_session].pane_title = "1 needs you\twith tab"
  local res = review.audit()
  H.assert_eq(res.matched_count, 1, "owned session still matched despite tab in title")
  H.assert_eq(res.unmatched_count, 0, "no bogus unmatched entry")
  H.assert_eq(sess.status, "needs_you", "agy title still parsed")
end)

H.test("non-zero CLI crash captures pane_dead_status and error tail via remain-on-exit failed", function()
  local env_c = H.new_temp_env()
  local ctx_c = H.setup_fresh_womni(env_c)
  local sp = spaces.create_space("crashspace", env_c.space_a)
  local sess = terminal.start_session({ space = sp, provider = "codex", cwd = env_c.space_a })
  local ts = ctx_c.mock_server.sessions[sess.tmux_session]
  ts.pane_dead = true
  ts.pane_dead_status = 42
  ts.scrollback = "fatal: boom error\n"

  terminal.handle_client_exit(sess.id, 0)
  H.assert_eq(sess.status, "stopped", "marked stopped after dead pane inspection")
  H.assert_eq(sess.last_exit_code, 42, "captured exit code 42")
  H.assert_contains(sess.last_error, "boom error", "captured error tail")
  H.assert_eq(ctx_c.mock_server.sessions[sess.tmux_session], nil, "dead tmux session cleaned up")
end)

H.test("unmatched agent & shell pinned in sidebar, collapse keeps count, Escape leaves running, reconnect clears warning", function()
  -- Fresh env
  local env2 = H.new_temp_env()
  local ctx2 = H.setup_fresh_womni(env2)
  local sp = spaces.create_space("main", env2.space_a)

  -- Create two plugin-owned tmux sessions with NO saved records
  ctx2.mock_server.sessions["womni-orphan-agent"] = {
    name = "womni-orphan-agent",
    created = 1700000000,
    attached = 0,
    pane_current_path = env2.space_a,
    pane_title = "1 needs you · approve",
    pane_dead = false,
    pane_dead_status = 0,
    opts = {
      ["@womni_owner"] = "1",
      ["@womni_session_id"] = "orphan-a",
      ["@womni_space_id"] = sp.id,
      ["@womni_run_id"] = "r-orphan-a",
      ["@womni_provider"] = "agy",
      ["@womni_cwd"] = env2.space_a,
    },
  }
  ctx2.mock_server.sessions["womni-orphan-shell"] = {
    name = "womni-orphan-shell",
    created = 1700000001,
    attached = 0,
    pane_current_path = env2.space_b,
    pane_title = "",
    pane_dead = false,
    pane_dead_status = 0,
    opts = {
      ["@womni_owner"] = "1",
      ["@womni_session_id"] = "orphan-s",
      ["@womni_space_id"] = sp.id,
      ["@womni_run_id"] = "r-orphan-s",
      ["@womni_provider"] = "shell",
      ["@womni_cwd"] = env2.space_b,
    },
  }

  local res = review.audit()
  H.assert_eq(res.unmatched_count, 2, "both orphan agent and shell detected")
  store.state.sidebar_view = "agents"
  sidebar.open()
  local buf = sidebar.get_bufnr()
  local txt = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  H.assert_contains(txt, "Unmatched 2", "pinned Unmatched group shown")
  H.assert_contains(txt, "agy", "orphan agent shown")
  H.assert_contains(txt, "Shell", "orphan shell shown")

  -- Collapse Unmatched; warning count stays in header extmark
  store.state.unmatched_collapsed = true
  sidebar.render()
  local hdr_row = nil
  for idx, m in ipairs(sidebar.row_meta_snapshot()) do
    if m.kind == "header" then
      hdr_row = idx - 1
      break
    end
  end
  H.assert_true(hdr_row ~= nil, "agents header row found")
  local ems = vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_create_namespace("womni_sidebar"), { hdr_row, 0 }, { hdr_row, -1 }, { details = true })
  local found_warn = false
  for _, em in ipairs(ems) do
    if em[4] and em[4].virt_text and em[4].virt_text[1] and em[4].virt_text[1][1]:find("2 unmatched", 1, true) then
      found_warn = true
      break
    end
  end
  H.assert_true(found_warn, "header warning kept when collapsed")

  -- Open review and press Escape (close) -> unmatched stays visible
  review.open({ skip_audit = true, select_tmux = "womni-orphan-agent" })
  H.assert_true(review.is_open())
  review.close()
  H.assert_eq(#store.state.unmatched, 2, "dismissing review keeps unmatched rows")

  -- Reconnect orphan agent to space `sp`
  review.set_space_picker_fn(function(_entry, cb) cb(sp) end)
  review.set_entry_action("womni-orphan-agent", "reconnect")
  review.apply_actions()
  H.assert_eq(#store.state.unmatched, 1, "only shell remains unmatched")
  local reconnected = store.get_session("orphan-a")
  H.assert_true(reconnected ~= nil and reconnected.space_id == sp.id, "moved into chosen space")

  -- Stop/reap orphan shell with confirmation
  local confirmed_prompt = nil
  review.set_confirm_fn(function(prompt)
    confirmed_prompt = prompt
    return true
  end)
  review.set_entry_action("womni-orphan-shell", "reap")
  review.apply_actions()
  H.assert_true(confirmed_prompt ~= nil and confirmed_prompt:find("Shell", 1, true) ~= nil, "reap confirmed by name")
  H.assert_eq(#store.state.unmatched, 0, "warning cleared when count reaches 0")
end)

H.test("attached elsewhere is read-only and failed audit retains stale state", function()
  local env3 = H.new_temp_env()
  local ctx3 = H.setup_fresh_womni(env3)
  local sp = spaces.create_space("ro", env3.space_a)

  ctx3.mock_server.sessions["womni-attached"] = {
    name = "womni-attached",
    created = 1700000000,
    attached = 1,
    pane_current_path = env3.space_a,
    pane_title = "",
    pane_dead = false,
    pane_dead_status = 0,
    opts = {
      ["@womni_owner"] = "1",
      ["@womni_session_id"] = "att-1",
      ["@womni_space_id"] = sp.id,
      ["@womni_run_id"] = "r-att-1",
      ["@womni_provider"] = "codex",
      ["@womni_cwd"] = env3.space_a,
    },
  }
  review.audit()
  H.assert_eq(#store.state.unmatched, 1)
  H.assert_true(store.state.unmatched[1].readonly, "attached elsewhere marked readonly")
  H.assert_false(review.set_entry_action("womni-attached", "reap"), "cannot mark readonly for reap")

  -- Simulate discovery failure: previous list retained with stale flag
  ctx3.mock_server.list_error = "permission denied"
  local res, err = review.audit()
  H.assert_true(res == nil and err ~= nil)
  H.assert_true(store.state.audit_stale, "audit marked stale")
  H.assert_eq(#store.state.unmatched, 1, "previous unmatched retained")
end)

H.test("reap re-checks ownership, run_id, and attachment right before killing", function()
  local env4 = H.new_temp_env()
  local ctx4 = H.setup_fresh_womni(env4)
  local sp = spaces.create_space("race", env4.space_a)

  ctx4.mock_server.sessions["womni-race"] = {
    name = "womni-race",
    created = 1700000000,
    attached = 0,
    pane_current_path = env4.space_a,
    pane_title = "",
    pane_dead = false,
    pane_dead_status = 0,
    opts = {
      ["@womni_owner"] = "1",
      ["@womni_session_id"] = "race-1",
      ["@womni_space_id"] = sp.id,
      ["@womni_run_id"] = "r-old",
      ["@womni_provider"] = "codex",
      ["@womni_cwd"] = env4.space_a,
    },
  }
  review.audit()
  local target = store.state.unmatched[1]
  review.set_confirm_fn(function() return true end)

  -- Mutate run_id right before reap executes its live re-check
  ctx4.mock_server.inspect_hook = function(srv)
    if srv.sessions["womni-race"] then
      srv.sessions["womni-race"].opts["@womni_run_id"] = "r-new"
    end
  end
  local out = review.reap_targets({ target })
  ctx4.mock_server.inspect_hook = nil
  H.assert_eq(#out.reaped, 0, "changed run_id skipped")
  H.assert_eq(#out.skipped, 1)
  H.assert_true(ctx4.mock_server.sessions["womni-race"] ~= nil, "live session preserved")
end)

H.test("async audit ignores newly launched runs and stale on_exit ignores replacement client", function()
  local env_r = H.new_temp_env()
  local ctx_r = H.setup_fresh_womni(env_r)
  local sp = spaces.create_space("races", env_r.space_a)

  -- Launch session while async list-sessions runs (pre-launch empty snapshot)
  local new_sess = nil
  local done = false
  local orig_runner = require("womni.tmux").set_runner
  local sep = require("womni.tmux").field_separator()
  local _, base_runner = H.new_mock_tmux(util)
  orig_runner(function(argv)
    for _, a in ipairs(argv) do
      if a == "list-sessions" and not new_sess then
        -- Launch new_sess after snapshot was taken before discovery!
        new_sess = terminal.start_session({ space = sp, provider = "codex" })
        return { code = 1, stdout = "", stderr = "no server running on /tmp/tmux-womni" }
      end
    end
    return base_runner(argv)
  end)
  review.audit_async(function() done = true end)
  H.assert_true(vim.wait(1000, function() return done end, 10))
  H.assert_true(new_sess ~= nil)
  H.assert_true(new_sess.status ~= "stopped", "pre-launch discovery did NOT stop newly launched session")

  -- Stale on_exit after resume leaves replacement buffer & job untouched
  local old_run = new_sess.run_id
  local old_job = new_sess.job_id
  orig_runner(base_runner)
  local ok_res = terminal.resume_session(new_sess)
  H.assert_true(ok_res)
  local cur_buf = new_sess.bufnr
  local cur_job = new_sess.job_id
  terminal.handle_client_exit(new_sess.id, 0, { run_id = old_run, job_id = old_job })
  H.assert_eq(new_sess.bufnr, cur_buf, "stale on_exit preserved replacement buffer")
  H.assert_eq(new_sess.job_id, cur_job, "stale on_exit preserved replacement job")
  H.assert_true(new_sess.status ~= "stopped")
end)

H.test("non-zero crash preserves exit code and error tail across reconcile + handle_client_exit", function()
  local env_x = H.new_temp_env()
  local ctx_x = H.setup_fresh_womni(env_x)
  local sp = spaces.create_space("crashrace", env_x.space_a)
  local sess = terminal.start_session({ space = sp, provider = "codex" })
  local old_buf = sess.bufnr
  local old_run = sess.run_id
  local old_job = sess.job_id
  local ts = ctx_x.mock_server.sessions[sess.tmux_session]
  ts.pane_dead = true
  ts.pane_dead_status = 23
  ts.scrollback = "REAL_CRASH_DIAG\n"

  review.audit()
  H.assert_eq(sess.status, "stopped")
  H.assert_eq(sess.last_exit_code, 23, "reconcile captured code 23")
  H.assert_contains(sess.last_error, "REAL_CRASH_DIAG")
  H.assert_false(vim.api.nvim_buf_is_valid(old_buf), "dead terminal buffer cleaned up")

  -- Delayed client exit after reconcile killed the session must NOT wipe crash diagnostics
  terminal.handle_client_exit(sess.id, 0, { run_id = old_run, job_id = old_job })
  H.assert_eq(sess.last_exit_code, 23, "exit code 23 preserved")
  H.assert_contains(sess.last_error, "REAL_CRASH_DIAG", "error tail preserved")
end)

H.test("Review keeps marked actions across polls, notices vanished rows, cancels picker cleanly, and leaks zero Copilot watchers", function()
  local env_v = H.new_temp_env()
  local ctx_v = H.setup_fresh_womni(env_v)
  local sp = spaces.create_space("rev", env_v.space_a)
  local cop_dir = vim.fs.joinpath(env_v.copilot_dir, "orphan-cop-conv")
  vim.fn.mkdir(cop_dir, "p")
  util.atomic_write_file(
    journal.journal_path("r-unm-cop"),
    vim.json.encode({ event_id = "c1", provider = "copilot", run_id = "r-unm-cop", event = "UserPromptSubmit", native_id = "orphan-cop-conv", ts = 10 }) .. "\n"
  )
  ctx_v.mock_server.sessions["womni-unm-cop"] = {
    name = "womni-unm-cop",
    created = 1700000000,
    attached = 0,
    pane_current_path = env_v.space_a,
    pane_title = "",
    pane_dead = false,
    pane_dead_status = 0,
    opts = {
      ["@womni_owner"] = "1",
      ["@womni_session_id"] = "unm-cop",
      ["@womni_space_id"] = sp.id,
      ["@womni_run_id"] = "r-unm-cop",
      ["@womni_provider"] = "copilot",
      ["@womni_cwd"] = env_v.space_a,
    },
  }
  ctx_v.mock_server.sessions["womni-unm-dead"] = {
    name = "womni-unm-dead",
    created = 1700000001,
    attached = 0,
    pane_current_path = env_v.space_a,
    pane_title = "",
    pane_dead = true,
    pane_dead_status = 9,
    opts = {
      ["@womni_owner"] = "1",
      ["@womni_session_id"] = "unm-dead",
      ["@womni_space_id"] = sp.id,
      ["@womni_run_id"] = "r-unm-dead",
      ["@womni_provider"] = "codex",
      ["@womni_cwd"] = env_v.space_a,
    },
  }

  review.open()
  H.assert_eq(require("womni.providers.copilot").watched_native_id("__audit__"), nil, "no leaked __audit__ Copilot watcher")
  H.assert_false(review.set_entry_action("womni-unm-dead", "reconnect"), "pane_dead row cannot be marked reconnect")
  H.assert_true(review.set_entry_action("womni-unm-cop", "reap"))

  -- Poll runs while Review is open: action stays "reap"
  review.audit()
  local entry = nil
  for _, e in ipairs(review.last_entries()) do
    if e.name == "womni-unm-cop" then entry = e end
  end
  H.assert_true(entry ~= nil and entry.action == "reap", "marked reap survived poll")

  -- Idle poll does NOT rewrite state.json when nothing changed
  local st_path = require("womni.config").store_path()
  store.save()
  local before_stat = vim.uv.fs_stat(st_path)
  local before_ino = before_stat and before_stat.ino
  review.audit()
  local after_stat = vim.uv.fs_stat(st_path)
  H.assert_eq(after_stat and after_stat.ino, before_ino, "idle audit did not rewrite state.json")

  -- Disappeared row shows stale notice in popup
  ctx_v.mock_server.sessions["womni-unm-cop"] = nil
  review.audit()
  local rbuf = vim.api.nvim_get_current_buf()
  local rtxt = table.concat(vim.api.nvim_buf_get_lines(rbuf, 0, -1, false), "\n")
  H.assert_contains(rtxt, "Notice:", "vanished row displays notice in Review popup")
  review.close()

  -- Cancelled Space picker closes cleanly without stalling
  ctx_v.mock_server.sessions["womni-unm-cop2"] = {
    name = "womni-unm-cop2",
    created = 1700000002,
    attached = 0,
    pane_current_path = env_v.space_a,
    pane_title = "",
    pane_dead = false,
    pane_dead_status = 0,
    opts = {
      ["@womni_owner"] = "1",
      ["@womni_session_id"] = "unm-cop2",
      ["@womni_space_id"] = sp.id,
      ["@womni_run_id"] = "r-unm-cop2",
      ["@womni_provider"] = "codex",
      ["@womni_cwd"] = env_v.space_a,
    },
  }
  review.open()
  review.set_entry_action("womni-unm-cop2", "reconnect")
  review.set_space_picker_fn(function(_e, cb) cb(nil) end)
  review.apply_actions()
  H.assert_false(review.is_open(), "Review closed cleanly when picker cancelled")
end)

H.test("pre-watcher SessionStart replayed on launch, offline Copilot gap replayed, and read-only attach refused", function()
  local env_p = H.new_temp_env()
  local ctx_p = H.setup_fresh_womni(env_p)
  local sp = spaces.create_space("replay", env_p.space_a)

  -- Write SessionStart inside create_session (before launch returns)
  local srv_p, base_runner = H.new_mock_tmux(util)
  require("womni.tmux").set_runner(function(argv)
    local res = base_runner(argv)
    for _, a in ipairs(argv) do
      if a == "new-session" then
        for i = 1, #argv - 1 do
          if argv[i] == "-e" and vim.startswith(argv[i + 1], "WOMNI_RUN_ID=") then
            local rid = argv[i + 1]:sub(#"WOMNI_RUN_ID=" + 1)
            util.atomic_write_file(
              journal.journal_path(rid),
              vim.json.encode({ event_id = "early1", provider = "codex", run_id = rid, event = "SessionStart", native_id = "cid-early", ts = 100 }) .. "\n"
            )
          end
        end
      end
    end
    return res
  end)
  local s_early = terminal.start_session({ space = sp, provider = "codex" })
  H.assert_eq(s_early.native_id, "cid-early", "SessionStart written before watcher replay appeared immediately")

  -- Offline Copilot 1-of-2 then 2-of-2 permission.completed replay
  local cop_dir = vim.fs.joinpath(env_p.copilot_dir, "cop-offline")
  vim.fn.mkdir(cop_dir, "p")
  local ev_path = vim.fs.joinpath(cop_dir, "events.jsonl")
  local s_cop = terminal.start_session({ space = sp, provider = "copilot" })
  s_cop.native_id = "cop-offline"
  util.atomic_write_file(ev_path, table.concat({
    vim.json.encode({ type = "permission.requested", ts = 10, data = { requestId = "q1", toolName = "bash" } }),
    vim.json.encode({ type = "permission.requested", ts = 20, data = { requestId = "q2", toolName = "edit" } }),
  }, "\n") .. "\n")
  require("womni.providers.copilot").watch_session(s_cop)
  H.assert_eq(s_cop.status, "needs_you")
  store.save()

  -- Simulate detach & offline completion of 1 of 2 requests
  require("womni.providers.copilot").stop_watch(s_cop.id)
  util.atomic_write_file(ev_path, util.read_file(ev_path) .. vim.json.encode({ type = "permission.completed", ts = 30, data = { requestId = "q1" } }) .. "\n")
  require("womni.providers.copilot").watch_session(s_cop)
  H.assert_eq(s_cop.status, "needs_you", "1 of 2 offline completion leaves Needs you")

  -- Detach again & complete 2 of 2 requests
  require("womni.providers.copilot").stop_watch(s_cop.id)
  util.atomic_write_file(ev_path, util.read_file(ev_path) .. vim.json.encode({ type = "permission.completed", ts = 40, data = { requestId = "q2" } }) .. "\n")
  require("womni.providers.copilot").watch_session(s_cop)
  H.assert_eq(s_cop.status, "working", "2 of 2 offline completion clears Needs you")

  -- Read-only session cannot be attached via attach_session, open_session, or triage
  s_cop.attached_elsewhere = true
  srv_p.sessions[s_cop.tmux_session].attached = 1
  local b_att = terminal.attach_session(s_cop)
  H.assert_eq(b_att, nil, "attach_session refused read-only session")
  local ok_open = terminal.open_session(s_cop)
  H.assert_false(ok_open, "open_session refused read-only session")

  -- Once external client detaches, attach & stop recover immediately without waiting for a poll
  srv_p.sessions[s_cop.tmux_session].attached = 0
  local b_att2 = terminal.attach_session(s_cop)
  H.assert_true(b_att2 ~= nil, "attach_session succeeds after external client detaches")
  H.assert_false(s_cop.attached_elsewhere, "stale attached_elsewhere cleared")
  H.assert_true(terminal.stop_session(s_cop), "stop_session succeeds after external client detaches")
end)

H.test("wave 2 recovery & actions: explicit deleted space_id never deletes active, reap guards session/space change, cancelled reap skips reconnect", function()
  local actions = require("womni.actions")
  local env_w2 = H.new_temp_env()
  local ctx_w2 = H.setup_fresh_womni(env_w2)
  local sp_active = spaces.create_space("active-safe", env_w2.space_a)
  spaces.switch_space(sp_active.id)

  -- Explicit nonexistent space_id must NOT fall back to active Space
  H.assert_false(actions.delete_space("nonexistent-sp-id", { force = true }), "delete_space refuses deleted explicit id")
  H.assert_true(store.get_space(sp_active.id) ~= nil, "active Space preserved")

  -- stop_session replaces dead buffer with resume placeholder instead of jumping away
  local s_stop = terminal.start_session({ space = sp_active, provider = "copilot" })
  local stop_win = spaces.find_win_with_buf(sp_active.tabpage, s_stop.bufnr)
  s_stop.pending_requests = { old_req = 123 }
  H.assert_true(terminal.stop_session(s_stop), "stop_session succeeded")
  H.assert_eq(s_stop.pending_requests, nil, "pending_requests cleared on stop")
  H.assert_true(vim.api.nvim_win_is_valid(stop_win) and vim.bo[vim.api.nvim_win_get_buf(stop_win)].filetype == "womni_placeholder", "window shows resume placeholder after stop")

  -- reap_targets skips session whose session_id changed while run_id stayed same
  local s_live = terminal.start_session({ space = sp_active, provider = "codex" })
  local srv_w2 = ctx_w2.mock_server
  srv_w2.sessions[s_live.tmux_session].opts["@womni_session_id"] = "claimed_by_other"
  review.set_confirm_fn(function() return true end)
  local rres = review.reap_targets({ {
    name = s_live.tmux_session,
    run_id = s_live.run_id,
    session_id = s_live.id,
    space_id = sp_active.id,
    provider = "codex",
    cwd = env_w2.space_a,
    action = "reap",
  } })
  H.assert_eq(#rres.reaped, 0, "reap skipped claimed session")
  H.assert_true(srv_w2.sessions[s_live.tmux_session] ~= nil, "claimed tmux session kept alive")

  -- Cancelling reap in apply_actions must NOT execute reconnects
  local s_rec = terminal.start_session({ space = sp_active, provider = "shell" })
  s_rec.bufnr = nil
  s_rec.job_id = nil
  review.set_confirm_fn(function() return false end)
  local ares = review.apply_actions({
    { kind = "matched", name = s_live.tmux_session, run_id = s_live.run_id, session_id = s_live.id, space_id = sp_active.id, provider = "codex", cwd = env_w2.space_a, action = "reap" },
    { kind = "matched", name = s_rec.tmux_session, run_id = s_rec.run_id, session_id = s_rec.id, space_id = sp_active.id, provider = "shell", cwd = env_w2.space_a, action = "reconnect" },
  })
  H.assert_true(ares.cancelled == true, "apply_actions reports cancelled")
  H.assert_eq(#ares.reconnected, 0, "cancelled reap skipped reconnects")
  review.set_confirm_fn(nil)
end)

H.summary("test_recovery_audit")
