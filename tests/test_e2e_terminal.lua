local H = require("tests.helpers")
local config = require("womni.config")
local hooks = require("womni.hooks")
local journal = require("womni.journal")
local copilot = require("womni.providers.copilot")
local agy = require("womni.providers.agy")
local review = require("womni.review")
local sidebar = require("womni.sidebar")
local spaces = require("womni.spaces")
local store = require("womni.store")
local terminal = require("womni.terminal")
local tmux = require("womni.tmux")
local util = require("womni.util")

local env = H.new_temp_env()
local ctx = H.setup_fresh_womni(env)

H.test("real term=true terminal buffers work across Space switching and hidden reuse", function()
  -- Use real vim.fn.jobstart running a simple shell instead of mock_jobstart
  terminal.set_jobstart(function(_cmd, opts)
    return vim.fn.jobstart({ "sh", "-c", "printf 'READY\\n'; sleep 5" }, opts)
  end)
  local sp1 = spaces.create_space("real1", env.space_a)
  local sp2 = spaces.create_space("real2", env.space_b)
  local s1 = terminal.start_session({ space = sp1, provider = "shell" })
  local orig_buf = s1.bufnr
  H.assert_true(vim.bo[orig_buf].buftype == "terminal", "real terminal buffer created")
  H.assert_true(terminal.send_scroll_seq(orig_buf, "\27[5~"), "send_scroll_seq succeeds on real terminal buffer")
  local scratch_buf = vim.api.nvim_create_buf(false, true)
  H.assert_false(terminal.send_scroll_seq(scratch_buf, "\27[5~"), "send_scroll_seq returns false on non-terminal buffer")
  pcall(vim.api.nvim_buf_delete, scratch_buf, { force = true })

  spaces.switch_space(sp2.id)
  H.assert_true(vim.api.nvim_buf_is_valid(orig_buf), "background terminal buffer stays alive")

  -- Hide split in sp1, then reopen
  spaces.switch_space(sp1.id)
  local w = spaces.find_win_with_buf(sp1.tabpage, orig_buf)
  vim.api.nvim_win_close(w, true)
  local reopened = terminal.attach_session(s1)
  H.assert_eq(reopened, orig_buf, "original real terminal buffer reused")

  -- Cleanup job and restore mock jobstart
  if s1.job_id then
    pcall(vim.fn.jobstop, s1.job_id)
  end
  local mock_jobs, jfn = H.new_mock_jobstart()
  ctx.mock_jobs = mock_jobs
  terminal.set_jobstart(jfn)
end)

H.test("single-click sidebar activation handles sessions, Spaces, fold arrow, and non-sidebar pass-through", function()
  local sp1 = store.get_space_by_name("real1")
  local sp2 = store.get_space_by_name("real2")
  local s2 = terminal.start_session({ space = sp2, provider = "codex" })
  s2.status = "idle"
  s2.label = "click-target"

  store.state.sidebar_view = "spaces"
  sidebar.open()
  sidebar.render()
  local sb_win = sidebar.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  local meta = sidebar.row_meta_snapshot()

  -- Find sp1 and s2 rows
  local sp1_row, s2_row, header_row
  for idx, item in ipairs(meta) do
    if item.kind == "header" then header_row = idx end
    if item.kind == "space" and item.id == sp1.id then sp1_row = idx end
    if item.kind == "session" and item.id == s2.id then s2_row = idx end
  end
  H.assert_true(header_row ~= nil and sp1_row ~= nil and s2_row ~= nil, "rows found")
  H.assert_false(sidebar.has_clickable_row(header_row), "header not clickable")
  H.assert_true(sidebar.has_clickable_row(s2_row), "session row clickable")

  -- Clicking fold arrow (col 1) on sp1 toggles collapsed instead of switching space
  local before_collapsed = sp1.collapsed
  sidebar.activate_line(sb_win, sp1_row, 1)
  H.assert_eq(sp1.collapsed, not before_collapsed, "arrow click toggles Space fold")

  -- Clicking Space name (col 5) switches to sp1
  sidebar.activate_line(sb_win, sp1_row, 5)
  H.assert_eq(store.state.active_space_id, sp1.id, "name click switches Space")

  -- Re-read s2_row after sp1 collapsed (row index shifts when a group folds)
  for idx, item in ipairs(sidebar.row_meta_snapshot()) do
    if item.kind == "session" and item.id == s2.id then s2_row = idx end
  end
  -- Clicking session row opens that session in sp2
  sidebar.activate_line(sb_win, s2_row, 5)
  H.assert_eq(store.state.active_space_id, sp2.id, "session click switches to owning Space")
  H.assert_eq(vim.api.nvim_get_current_buf(), s2.bufnr, "session click focuses session buffer")
end)

H.test("right-click opens context popup with Rename option for Spaces and sessions", function()
  local menu = require("womni.menu")
  local sp = store.get_space_by_name("real1")
  store.state.sidebar_view = "spaces"
  sidebar.open()
  sidebar.render()
  local sb_win = sidebar.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  local header_row, sp_row, sess_row
  for idx, item in ipairs(sidebar.row_meta_snapshot()) do
    if item.kind == "header" then header_row = idx end
    if item.kind == "space" and item.id == sp.id then sp_row = idx end
    if item.kind == "session" then sess_row = idx end
  end
  H.assert_true(sidebar.has_right_clickable_row(header_row), "header opens sidebar menu on right-click")
  H.assert_true(sidebar.has_right_clickable_row(sp_row), "space row right-clickable")
  H.assert_true(sidebar.has_right_clickable_row(sess_row), "session row right-clickable")

  -- Right-clicking Space opens floating context menu with metadata + Rename/Dir + Start options
  local ok = sidebar.right_click_line(sb_win, sp_row, { screenrow = sp_row, screencol = 4 })
  H.assert_true(ok, "right_click_line opened space context menu")
  H.assert_true(menu.is_open(), "context menu popup is open")
  local ctx_buf = vim.api.nvim_get_current_buf()
  local ctx_txt = table.concat(vim.api.nvim_buf_get_lines(ctx_buf, 0, -1, false), "\n")
  H.assert_contains(ctx_txt, "Dir:", "context menu shows Space directory metadata")
  H.assert_contains(ctx_txt, "Info:", "context menu shows Space info metadata")
  H.assert_contains(ctx_txt, "[r] Rename space", "context menu includes Rename space")
  H.assert_contains(ctx_txt, "[d] Change directory", "context menu includes Change directory")
  H.assert_contains(ctx_txt, "[c] Start Codex", "context menu includes Start Codex")

  -- Initial cursor lands on first actionable line ([r] Rename space), not metadata header
  local init_line = vim.api.nvim_get_current_line()
  H.assert_contains(init_line, "[r] Rename space", "cursor starts on first action")

  -- Execute the Rename option from the context menu via <CR>
  local orig_input = vim.ui.input
  vim.ui.input = function(opts, cb)
    H.assert_eq(opts.default, "real1", "default prompt value is current Space name")
    cb("renamed-space")
  end
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
  vim.ui.input = orig_input
  H.assert_false(menu.is_open(), "context menu closed after selecting Rename")
  H.assert_eq(sp.name, "renamed-space", "space renamed in store")
  local txt = table.concat(vim.api.nvim_buf_get_lines(sidebar.get_bufnr(), 0, -1, false), "\n")
  H.assert_contains(txt, "renamed-space", "sidebar displays renamed Space")
  local saved = util.read_json(config.store_path())
  local found = false
  for _, rsp in ipairs(saved.spaces or {}) do
    if rsp.id == sp.id and rsp.name == "renamed-space" then
      found = true
    end
  end
  H.assert_true(found, "renamed Space persisted to disk")

  -- Edit Space directory via set_space_dir (valid updates dir + :tcd + disk; invalid rejected)
  local actions = require("womni.actions")
  local bad_ok = actions.set_space_dir(sp.id, vim.fs.joinpath(env.base, "no-such-dir"))
  H.assert_false(bad_ok, "nonexistent dir rejected")
  H.assert_eq(sp.dir, env.space_a, "dir unchanged on error")
  local good_ok = actions.set_space_dir(sp.id, env.space_b)
  H.assert_true(good_ok, "valid dir accepted")
  H.assert_eq(sp.dir, env.space_b, "dir updated in store")
  local saved_dir = util.read_json(config.store_path())
  local dir_persisted = false
  for _, rsp in ipairs(saved_dir.spaces or {}) do
    if rsp.id == sp.id and rsp.dir == env.space_b then
      dir_persisted = true
    end
  end
  H.assert_true(dir_persisted, "updated Space dir persisted to disk")
  actions.set_space_dir(sp.id, env.space_a)

  -- Right-clicking a session row opens session context menu with metadata + Rename session
  sidebar.right_click_line(sb_win, sess_row, { screenrow = sess_row, screencol = 4 })
  H.assert_true(menu.is_open(), "session context menu opened")
  local sctx_txt = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
  H.assert_contains(sctx_txt, "Dir:", "session context menu shows Dir metadata")
  H.assert_contains(sctx_txt, "Status:", "session context menu shows Status metadata")
  H.assert_contains(sctx_txt, "[r] Rename session", "session context menu includes Rename session")
  menu.close()

  -- Main menu also includes [R] Rename space and [D] Change dir
  local _, m_buf = menu.open()
  local m_txt = table.concat(vim.api.nvim_buf_get_lines(m_buf, 0, -1, false), "\n")
  H.assert_contains(m_txt, "[R] Rename space", "main menu includes Rename space")
  H.assert_contains(m_txt, "[D] Change dir", "main menu includes Change dir")
  menu.close()

  -- Restore name for subsequent tests
  actions.rename_space(sp.id, "real1")
end)

H.test("hostname title filtering falls back to provider label", function()
  local host = vim.uv.os_gethostname()
  local sp = store.get_space_by_name("real2")
  local sess = terminal.start_session({ space = sp, provider = "agy" })
  terminal.handle_term_request(sess.bufnr, "\27]2;" .. host .. "\7")
  H.assert_eq(sess.term_title, nil, "hostname title stripped")
  H.assert_eq(sidebar.row_title(sess), "agy", "falls back to provider label")
end)

H.test("symlink-safe hook writes keep symlinks intact", function()
  local real_path = vim.fs.joinpath(env.hooks_dir, "real_codex.json")
  local link_path = vim.fs.joinpath(env.hooks_dir, "link_codex.json")
  util.atomic_write_json(real_path, { hooks = {} })
  vim.uv.fs_symlink(real_path, link_path)
  local ok, err = hooks.setup_codex(link_path)
  H.assert_true(ok, err)
  local st = vim.uv.fs_lstat(link_path)
  H.assert_eq(st.type, "link", "symlink preserved after setup_codex")
  local real_data = util.read_json(real_path)
  H.assert_true(real_data.hooks.Stop ~= nil, "real target updated")
end)

H.test("multi-instance store 3-way merge preserves concurrent session updates and removes lock", function()
  local sp = store.get_space_by_name("real1")
  store.save()
  local path = config.store_path()
  -- Simulate another Neovim instance adding a session on disk
  local disk = util.read_json(path)
  disk.sessions["other_inst_s"] = {
    id = "other_inst_s",
    run_id = "r_other",
    space_id = sp.id,
    provider = "copilot",
    cwd = env.space_a,
    tmux_session = "womni-other_inst_s",
    status = "working",
    created_at = 1700000005,
    updated_at = 1700000005,
  }
  util.atomic_write_json(path, disk)

  -- Local instance makes an unrelated change and saves
  sp.collapsed = not sp.collapsed
  local ok, err = store.save()
  H.assert_true(ok, err)
  H.assert_false(util.file_exists(path .. ".lock"), "lockfile cleaned up")

  local merged = util.read_json(path)
  H.assert_true(merged.sessions["other_inst_s"] ~= nil, "other instance session preserved on save")

  -- Refresh pulls the external session into live state
  local rok, rerr = store.refresh()
  H.assert_true(rok, rerr)
  H.assert_true(store.get_session("other_inst_s") ~= nil, "external session loaded via refresh")
end)

H.test("layout snapshot preserves container dimensions and leaf cursor", function()
  local file_path = vim.fs.joinpath(env.space_a, "cursor_test.txt")
  util.atomic_write_file(file_path, "l1\nl2\nl3\nl4\n")
  local sp = spaces.create_space("layout_prop", env.space_a)
  spaces.switch_space(sp.id)
  local w1 = spaces.main_windows(sp.tabpage)[1]
  local b1 = vim.fn.bufadd(file_path)
  vim.fn.bufload(b1)
  vim.api.nvim_win_set_buf(w1, b1)
  vim.api.nvim_win_set_cursor(w1, { 3, 0 })
  local layout = spaces.snapshot_layout(sp)
  H.assert_true(layout.width ~= nil and layout.height ~= nil, "dimensions captured")
  H.assert_eq(layout.cursor[1], 3, "cursor row captured")
  spaces.restore_layout(sp)
  local rw = spaces.main_windows(sp.tabpage)[1]
  H.assert_eq(vim.api.nvim_win_get_cursor(rw)[1], 3, "cursor row restored")
end)

H.test("Copilot multi-request pending_requests stays Needs you until all complete", function()
  local sp = store.get_space_by_name("real2")
  local sess = terminal.start_session({ space = sp, provider = "copilot" })
  sess.native_id = "conv-multi"
  local dir = vim.fs.joinpath(env.copilot_dir, "conv-multi")
  vim.fn.mkdir(dir, "p")
  local p = vim.fs.joinpath(dir, "events.jsonl")
  util.atomic_write_file(p, table.concat({
    vim.json.encode({ type = "permission.requested", ts = 100, data = { requestId = "req-1", toolName = "bash" } }),
    vim.json.encode({ type = "permission.requested", ts = 200, data = { requestId = "req-2", toolName = "edit" } }),
    vim.json.encode({ type = "permission.completed", ts = 250, data = { requestId = "req-1" } }),
  }, "\n") .. "\n")
  copilot.poll_events(sess)
  H.assert_eq(sess.status, "needs_you", "stays needs_you while req-2 still pending")
  H.assert_eq(sess.needs_you_since, 200, "needs_you_since advanced to oldest remaining request")

  local cur = util.read_file(p)
  util.atomic_write_file(p, cur .. vim.json.encode({ type = "permission.completed", ts = 300, data = { requestId = "req-2" } }) .. "\n")
  copilot.poll_events(sess)
  H.assert_eq(sess.status, "working", "moves to working once all pending requests complete")

  -- Intermediate assistant.turn_end must NOT prematurely mark session done
  local status = require("womni.status")
  status.set_ui_focused(false)
  cur = util.read_file(p)
  util.atomic_write_file(p, cur .. vim.json.encode({ type = "assistant.turn_end", ts = 310 }) .. "\n")
  copilot.poll_events(sess)
  H.assert_eq(sess.status, "working", "assistant.turn_end does not prematurely mark done")

  -- session.task_complete marks done
  cur = util.read_file(p)
  util.atomic_write_file(p, cur .. vim.json.encode({ type = "session.task_complete", ts = 320 }) .. "\n")
  copilot.poll_events(sess)
  H.assert_eq(sess.status, "done", "session.task_complete marks done")
  -- Stop hook also marks done from working
  sess.status = "working"
  require("womni.providers").apply_event(sess, { event = "Stop", run_id = sess.run_id, ts = 330 })
  H.assert_eq(sess.status, "done", "Stop hook marks done")
  status.set_ui_focused(true)
end)

H.test("agy USER_CANCELED Stop transitions to idle instead of done", function()
  local sp = store.get_space_by_name("real2")
  local sess = terminal.start_session({ space = sp, provider = "agy" })
  agy.apply_event(sess, { event = "Stop", run_id = sess.run_id, termination_reason = "USER_CANCELED", ts = 500 })
  H.assert_eq(sess.status, "idle", "USER_CANCELED -> idle")
end)

H.test("womni-report extra subagent guards block Codex subagents, Copilot agentId, agy rootConversationId", function()
  local rpath = config.get().reporter_path
  local run_id = "r_sub_extra"
  local function emit(provider, tbl)
    return vim.system({ rpath, "--provider", provider }, {
      text = true,
      stdin = vim.json.encode(tbl),
      env = { WOMNI_RUN_ID = run_id, WOMNI_JOURNAL_DIR = env.journal_dir },
      clear_env = false,
    }):wait()
  end
  H.assert_eq(emit("codex", { hook_event_name = "Stop", session_id = "s1", transcript_path = "/tmp/sessions/subagents/rollout.jsonl" }).code, 0)
  H.assert_eq(emit("copilot", { hook_event_name = "Stop", sessionId = "s2", agentId = "sub-1" }).code, 0)
  H.assert_eq(emit("agy", { hook_event_name = "Stop", conversationId = "child-1", rootConversationId = "parent-1" }).code, 0)
  H.assert_false(util.file_exists(journal.journal_path(run_id)), "all subagent events blocked")
end)

H.test("guarded tmux kill and claim reject mutated identity", function()
  local sp = store.get_space_by_name("real1")
  local sess = terminal.start_session({ space = sp, provider = "codex" })
  local ok_bad_kill, err_kill = tmux.kill_session_guarded({
    name = sess.tmux_session,
    run_id = "wrong-run-id",
    session_id = sess.id,
    space_id = sp.id,
    attached = 0,
  })
  H.assert_false(ok_bad_kill, "guarded kill rejects mismatched run_id")
  H.assert_contains(err_kill, "changed")
  H.assert_true(ctx.mock_server.sessions[sess.tmux_session] ~= nil, "session preserved")

  local ok_good_kill = tmux.kill_session_guarded({
    name = sess.tmux_session,
    run_id = sess.run_id,
    session_id = sess.id,
    space_id = sp.id,
    attached = 0,
  })
  H.assert_true(ok_good_kill, "guarded kill succeeds when identity matches")
  H.assert_eq(ctx.mock_server.sessions[sess.tmux_session], nil, "session removed")

  -- Verify env -u CODEX_THREAD_ID -- was passed in new-session raw_cmd
  local s2 = terminal.start_session({ space = sp, provider = "codex" })
  local raw = table.concat(ctx.mock_server.sessions[s2.tmux_session].raw_cmd, " ")
  H.assert_contains(raw, "env -u CODEX_THREAD_ID", "CODEX_THREAD_ID stripped on launch")
end)

H.test("StdinReadPre disables should_auto_audit and audit_async reconciles", function()
  config.get().auto_open_on_empty = true
  review.mark_stdin_read()
  H.assert_false(review.should_auto_audit(), "stdin read blocks auto audit")

  local done = false
  local async_res = nil
  review.audit_async(function(res)
    async_res = res
    done = true
  end)
  H.assert_true(vim.wait(1000, function() return done end, 10), "audit_async completed")
  H.assert_true(async_res ~= nil and async_res.stale == false, "audit_async reconciled cleanly")
end)

H.test("Copilot first-class: --session-id UUID, real events.jsonl schema, OSC 9;4, title cleanup, ErrorOccurred, and resume picker", function()
  local env_c = H.new_temp_env()
  local ctx_c = H.setup_fresh_womni(env_c)
  local actions = require("womni.actions")
  local status = require("womni.status")
  local sp = spaces.create_space("cop-fc", env_c.space_a)

  -- UUIDv4 and exact UTC ISO-8601 parsing
  local uuid = util.new_uuid()
  H.assert_true(uuid:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-4%x%x%x%-[89ab]%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil, "RFC 4122 UUIDv4")
  H.assert_eq(util.parse_iso_ts("1970-01-01T00:00:00Z"), 0, "epoch parses to 0")
  H.assert_eq(util.parse_iso_ts("2026-05-10T03:07:23.408Z"), 1778382443, "exact UTC timestamp")

  -- ErrorOccurred hook installed by setup_copilot
  H.assert_true(hooks.setup_copilot(env_c.copilot_hooks))
  local hdata = util.read_json(env_c.copilot_hooks)
  H.assert_true(hdata.hooks.ErrorOccurred ~= nil, "ErrorOccurred hook registered")

  -- Deterministic --session-id=<uuid> launch
  local sess = terminal.start_session({ space = sp, provider = "copilot" })
  H.assert_true(sess.native_id ~= nil and sess.native_id:match("%-4%x%x%x%-") ~= nil, "native_id pre-allocated as UUIDv4")
  local launched_cmd = table.concat(ctx_c.mock_server.sessions[sess.tmux_session].cmd, " ")
  H.assert_eq(launched_cmd, "copilot --session-id=" .. sess.native_id, "launched with deterministic --session-id")

  -- Clean redundant " - GitHub Copilot" suffix from titles
  terminal.handle_term_request(sess.bufnr, "\27]2;Fix parser - GitHub Copilot\7")
  H.assert_eq(sess.term_title, "Fix parser", "stripped redundant GitHub Copilot suffix")

  -- OSC 9;4;3 moves idle/unknown -> working without clobbering needs_you
  sess.status = "idle"
  terminal.handle_term_request(sess.bufnr, "\27]9;4;3;0\7")
  H.assert_eq(sess.status, "working", "OSC 9;4;3 transitions idle -> working")
  status.transition(sess, "needs_you", { ts = 100, reason = "approve" })
  terminal.handle_term_request(sess.bufnr, "\27]9;4;3;0\7")
  H.assert_eq(sess.status, "needs_you", "OSC 9;4;3 does not clobber needs_you")

  -- Real Copilot events.jsonl schema (session.start, user.message, subagent user.message, nested permissionRequest, abort)
  local dir = vim.fs.joinpath(env_c.copilot_dir, sess.native_id)
  vim.fn.mkdir(dir, "p")
  local ev_path = vim.fs.joinpath(dir, "events.jsonl")
  sess.status = "unknown"
  util.atomic_write_file(ev_path, table.concat({
    vim.json.encode({ type = "session.start", timestamp = "2026-05-10T03:07:20.000Z", data = { sessionId = sess.native_id } }),
  }, "\n") .. "\n")
  copilot.poll_events(sess)
  H.assert_eq(sess.status, "idle", "session.start -> idle")

  local cur = util.read_file(ev_path)
  util.atomic_write_file(ev_path, cur .. vim.json.encode({
    type = "user.message",
    timestamp = "2026-05-10T03:07:21.000Z",
    data = { content = "run lint" },
  }) .. "\n")
  copilot.poll_events(sess)
  H.assert_eq(sess.status, "working", "top-level user.message -> working")

  -- Nested permissionRequest with ISO-8601 timestamp
  cur = util.read_file(ev_path)
  util.atomic_write_file(ev_path, cur .. vim.json.encode({
    type = "permission.requested",
    timestamp = "2026-05-10T03:07:23.408Z",
    data = {
      requestId = "req-real-1",
      permissionRequest = { kind = "shell", intention = "Run lint checks" },
    },
  }) .. "\n")
  copilot.poll_events(sess)
  H.assert_eq(sess.status, "needs_you", "nested permissionRequest -> needs_you")
  H.assert_eq(sess.needs_you_reason, "approve shell: Run lint checks", "rich permission reason extracted")
  H.assert_eq(sess.needs_you_since, 1778382443, "ISO-8601 timestamp preserved")

  -- Subagent user.message with parentAgentTaskId must NOT clear needs_you
  cur = util.read_file(ev_path)
  util.atomic_write_file(ev_path, cur .. vim.json.encode({
    type = "user.message",
    timestamp = "2026-05-10T03:07:24.000Z",
    data = { parentAgentTaskId = "parent-task-1", content = "subagent" },
  }) .. "\n")
  copilot.poll_events(sess)
  H.assert_eq(sess.status, "needs_you", "subagent user.message ignored")

  -- abort clears to idle
  cur = util.read_file(ev_path)
  util.atomic_write_file(ev_path, cur .. vim.json.encode({
    type = "abort",
    timestamp = "2026-05-10T03:07:25.000Z",
    data = { reason = "user initiated" },
  }) .. "\n")
  copilot.poll_events(sess)
  H.assert_eq(sess.status, "idle", "abort -> idle")

  -- ErrorOccurred hook clears working -> idle
  sess.status = "working"
  require("womni.providers").apply_event(sess, { event = "ErrorOccurred", run_id = sess.run_id, ts = 1778382450 })
  H.assert_eq(sess.status, "idle", "ErrorOccurred hook -> idle")

  -- :WomniCopilotResume picker launches --resume=<id> and reuses existing row on second pick
  local saved_id = "11111111-2222-4333-8444-555555555555"
  copilot.set_list_runner(function()
    return {
      code = 0,
      stdout = vim.json.encode({
        sessions = {
          {
            resumeId = saved_id,
            name = "Fix auth bug",
            branch = "main",
            cwd = env_c.space_a,
            modifiedAt = "2026-05-10T03:00:00Z",
          },
        },
      }),
      stderr = "",
    }
  end)
  local orig_select = vim.ui.select
  vim.ui.select = function(items, _opts, cb) cb(items[1]) end
  actions.resume_copilot_session(sp.id)
  local count_after_first = #store.sessions_in_space(sp.id)
  local picked_sess = nil
  for _, s in ipairs(store.sessions_in_space(sp.id)) do
    if s.native_id == saved_id then picked_sess = s end
  end
  H.assert_true(picked_sess ~= nil, "picked Copilot session created")
  H.assert_eq(picked_sess.label, "Fix auth bug", "session label populated")
  H.assert_eq(
    table.concat(ctx_c.mock_server.sessions[picked_sess.tmux_session].cmd, " "),
    "copilot --resume=" .. saved_id,
    "launched with exact --resume=<id>"
  )
  -- Picking again focuses existing row instead of duplicating
  actions.resume_copilot_session(sp.id)
  H.assert_eq(#store.sessions_in_space(sp.id), count_after_first, "re-picking reuses existing womni row")
  vim.ui.select = orig_select
  copilot.set_list_runner(nil)
end)

if vim.fn.executable("tmux") == 1 then
  H.test("real tmux lifecycle: create, list, claim_guarded, capture, kill_guarded", function()
    local sock = "womni-test-" .. tostring(vim.fn.getpid())
    local prev_sock = config.get().tmux_socket
    config.get().tmux_socket = sock
    tmux.set_runner(nil)

    local ok_all, err_all = pcall(function()
      local tname = "womni-live-probe"
      local ok_new, new_err = tmux.create_session({
        session_id = "live-s1",
        space_id = "live-sp1",
        run_id = "live-r1",
        provider = "shell",
        tmux_session = tname,
        cwd = env.space_a,
        cmd = { "sh", "-c", "printf 'LIVE_TMUX_OK\\n'; sleep 10" },
        env = { WOMNI_RUN_ID = "live-r1", WOMNI_JOURNAL_DIR = env.journal_dir },
      })
      H.assert_true(ok_new, "real tmux create_session failed: " .. tostring(new_err))

      local list, lerr = tmux.list_sessions()
      H.assert_true(list ~= nil, "real tmux list_sessions failed: " .. tostring(lerr))
      local found = nil
      for _, s in ipairs(list) do
        if s.name == tname then found = s end
      end
      H.assert_true(found ~= nil, "created session returned by list_sessions")
      H.assert_eq(found.owner, "1", "owner tag persisted")
      H.assert_eq(found.run_id, "live-r1", "run_id tag persisted")

      local claimed, cerr = tmux.claim_session_guarded({
        name = tname,
        run_id = "live-r1",
        old_session_id = "live-s1",
        old_space_id = "live-sp1",
        new_session_id = "live-s2",
        new_space_id = "live-sp2",
      })
      H.assert_true(claimed, "real tmux claim_session_guarded failed: " .. tostring(cerr))

      vim.wait(300, function() return false end, 50)
      local cap, cap_err = tmux.capture_pane(tname, { start = "-" })
      H.assert_true(cap ~= nil, "real tmux capture_pane failed: " .. tostring(cap_err))
      H.assert_contains(cap, "LIVE_TMUX_OK", "captured output from live tmux pane")

      local killed, kerr = tmux.kill_session_guarded({
        name = tname,
        run_id = "live-r1",
        session_id = "live-s2",
        space_id = "live-sp2",
        attached = 0,
      })
      H.assert_true(killed, "real tmux kill_session_guarded failed: " .. tostring(kerr))
    end)

    pcall(function()
      vim.system({ config.get().tmux_bin or "tmux", "-L", sock, "kill-server" }):wait()
    end)
    config.get().tmux_socket = prev_sock
    local _, r = H.new_mock_tmux(util)
    tmux.set_runner(r)
    if not ok_all then
      error(err_all, 0)
    end
  end)
end

H.test("wave 3 async list_all_clients resolves sole client ownership in audit_async", function()
  local env_w3 = H.new_temp_env()
  local ctx_w3 = H.setup_fresh_womni(env_w3)
  local sp = spaces.create_space("async-cl", env_w3.space_a)
  local s1 = terminal.start_session({ space = sp, provider = "codex" })
  terminal.set_jobpid(function() return 4242 end)
  ctx_w3.mock_server.sessions[s1.tmux_session].attached = 1
  ctx_w3.mock_server.sessions[s1.tmux_session].clients = { { pid = 4242, name = "/dev/pts/7" } }

  local cmap_out = nil
  tmux.list_all_clients(function(cmap)
    cmap_out = cmap
  end)
  H.assert_true(vim.wait(1000, function() return cmap_out ~= nil end, 10), "list_all_clients callback fired")
  H.assert_true(cmap_out[s1.tmux_session] ~= nil and cmap_out[s1.tmux_session][1].pid == 4242, "global client map populated")

  local done = false
  review.audit_async(function() done = true end)
  H.assert_true(vim.wait(1000, function() return done end, 10), "audit_async completed with clients_map")
  H.assert_false(s1.attached_elsewhere, "own sole client recognized asynchronously")

  ctx_w3.mock_server.sessions[s1.tmux_session].clients = { { pid = 9999, name = "/dev/pts/9" } }
  done = false
  review.audit_async(function() done = true end)
  H.assert_true(vim.wait(1000, function() return done end, 10), "second audit_async completed")
  H.assert_true(s1.attached_elsewhere, "foreign client marked attached_elsewhere asynchronously")
end)

H.test("Copilot initial transitions and delayed events.jsonl directory watch retry", function()
  local env_i = H.new_temp_env()
  H.setup_fresh_womni(env_i)
  local sp = spaces.create_space("cop-init", env_i.space_a)
  local copilot = require("womni.providers.copilot")
  local providers = require("womni.providers")
  local util = require("womni.util")

  local sess = terminal.start_session({ space = sp, provider = "copilot" })
  H.assert_eq(sess.status, "initial", "fresh Copilot starts in initial")

  -- OSC 9;4;3 moves initial -> working
  terminal.handle_term_request(sess.bufnr, "\27]9;4;3;0\7")
  H.assert_eq(sess.status, "working", "OSC 9;4;3 transitions initial -> working")

  -- SessionStart hook transitions initial -> idle
  sess.status = "initial"
  providers.apply_event(sess, { event = "SessionStart", run_id = sess.run_id, ts = 1778382500 })
  H.assert_eq(sess.status, "idle", "Copilot SessionStart hook transitions initial -> idle")

  -- Delayed directory creation still gets picked up by watch_session retry timer
  copilot.stop_watch(sess.id)
  sess.status = "initial"
  sess.copilot_events_offset = nil
  local started_watch = copilot.watch_session(sess, { retry_until_created = true })
  H.assert_false(started_watch, "watch initially waits while directory missing")

  local dir = vim.fs.joinpath(env_i.copilot_dir, sess.native_id)
  local ev_path = vim.fs.joinpath(dir, "events.jsonl")
  local timer = vim.uv.new_timer()
  timer:start(450, 0, vim.schedule_wrap(function()
    vim.fn.mkdir(dir, "p")
    util.atomic_write_file(ev_path, vim.json.encode({
      type = "session.start",
      timestamp = "2026-05-10T03:07:20.000Z",
      data = { sessionId = sess.native_id },
    }) .. "\n")
    pcall(function() timer:stop(); timer:close() end)
  end))

  H.assert_true(vim.wait(3000, function()
    return sess.status == "idle"
  end, 25), "delayed session.start picked up via retry watcher")
  copilot.stop_watch(sess.id)
end)

H.summary("test_e2e_terminal")
