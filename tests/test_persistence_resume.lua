local H = require("tests.helpers")
local sidebar = require("womni.sidebar")
local spaces = require("womni.spaces")
local store = require("womni.store")
local terminal = require("womni.terminal")
local util = require("womni.util")

local env = H.new_temp_env()
local ctx = H.setup_fresh_womni(env)

H.test("atomic save/load persists Spaces, sidebar view, and excludes runtime fields", function()
  local sp1 = spaces.create_space("alpha", env.space_a)
  local s1 = terminal.start_session({ space = sp1, provider = "codex", cwd = env.space_a })
  local s2 = terminal.start_session({ space = sp1, provider = "copilot", cwd = env.space_a, force_split = true })
  s1.native_id = "codex-conv-A"
  s2.native_id = "copilot-conv-B"
  s1.status = "needs_you"
  s2.status = "idle"
  store.state.sidebar_view = "spaces"
  sidebar.open()
  spaces.snapshot_layout(sp1)
  local ok, err = store.save()
  H.assert_true(ok, err)

  -- Verify no runtime bufnr/job_id leaked into JSON
  local raw = util.read_json(require("womni.config").store_path())
  H.assert_eq(raw.version, 1)
  H.assert_eq(raw.sidebar_view, "spaces")
  H.assert_eq(raw.sessions[s1.id].bufnr, nil, "bufnr excluded")
  H.assert_eq(raw.sessions[s1.id].job_id, nil, "job_id excluded")

  -- Simulate layout snapshot excludes sidebar
  local layout_json = vim.json.encode(raw.spaces[1].layout)
  H.assert_contains(layout_json, s1.id)
  H.assert_contains(layout_json, s2.id)
  H.assert_not_contains(layout_json, "womni_sidebar")
end)

H.test("restore recreates row/col split layout with placeholders and zero autostart", function()
  -- Re-setup fresh Neovim session loading saved store
  ctx = H.setup_fresh_womni(env)
  local sp1 = store.get_space_by_name("alpha")
  H.assert_true(sp1 ~= nil, "space restored")
  H.assert_eq(store.state.sidebar_view, "spaces", "sidebar view restored")

  local job_count_after_load = #ctx.mock_jobs.launched
  -- Opening space tabpage must start zero agents
  spaces.ensure_tabpage(sp1, { reuse_current = true })
  local mains = spaces.main_windows(sp1.tabpage)
  H.assert_true(#mains >= 2, "row layout recreated with >=2 panes")
  local has_placeholder = false
  for _, w in ipairs(mains) do
    local b = vim.api.nvim_win_get_buf(w)
    if vim.bo[b].filetype == "womni_placeholder" then
      has_placeholder = true
    end
  end
  H.assert_true(has_placeholder, "stopped slots shown as placeholders")
  H.assert_eq(job_count_after_load, 0, "zero jobs started on restore")
  H.assert_eq(#ctx.mock_jobs.launched, 0, "zero jobs started when opening restored space")
end)

H.test("exact-ID resume commands for two conversations in same directory + agy", function()
  local sp1 = store.get_space_by_name("alpha")
  local sessions = store.sessions_in_space(sp1.id)
  local s_codex, s_copilot
  for _, s in ipairs(sessions) do
    if s.provider == "codex" then s_codex = s end
    if s.provider == "copilot" then s_copilot = s end
    s.status = "stopped"
  end
  H.assert_true(s_codex ~= nil and s_copilot ~= nil)

  local ok1 = terminal.resume_session(s_codex)
  H.assert_true(ok1)
  local ok2 = terminal.resume_session(s_copilot)
  H.assert_true(ok2)

  -- Check exact resume args passed to tmux new-session
  local cmd_codex = ctx.mock_server.sessions[s_codex.tmux_session].cmd
  local cmd_copilot = ctx.mock_server.sessions[s_copilot.tmux_session].cmd
  H.assert_eq(table.concat(cmd_codex, " "), "codex resume codex-conv-A", "exact codex resume")
  H.assert_eq(table.concat(cmd_copilot, " "), "copilot --resume=copilot-conv-B", "exact copilot resume")

  local s_agy = store.add_session({
    space_id = sp1.id,
    provider = "agy",
    cwd = env.space_a,
    native_id = "agy-conv-C",
    status = "stopped",
  })
  local ok3 = terminal.resume_session(s_agy)
  H.assert_true(ok3)
  local cmd_agy = ctx.mock_server.sessions[s_agy.tmux_session].cmd
  H.assert_eq(table.concat(cmd_agy, " "), "agy --resume agy-conv-C", "exact agy resume")

  local providers = require("womni.providers")
  local claude_rcmd = providers.resume_cmd("claude", "claude-conv-1")
  H.assert_eq(table.concat(claude_rcmd, " "), "claude --resume claude-conv-1", "exact claude resume")
end)

H.test("moved directory keeps saved row and displays error", function()
  local sp1 = store.get_space_by_name("alpha")
  local s_moved = store.add_session({
    space_id = sp1.id,
    provider = "codex",
    cwd = vim.fs.joinpath(env.base, "does-not-exist"),
    native_id = "codex-moved",
    status = "stopped",
  })
  local ok, err = terminal.resume_session(s_moved)
  H.assert_false(ok, "resume should fail for moved dir")
  H.assert_contains(err, "directory not found")
  H.assert_true(store.get_session(s_moved.id) ~= nil, "saved row preserved")
  H.assert_contains(s_moved.last_error, "directory not found")
end)

H.test("rejected CLI resume preserves saved row and error", function()
  local sp1 = store.get_space_by_name("alpha")
  local s_fail = store.add_session({
    space_id = sp1.id,
    provider = "codex",
    cwd = env.space_a,
    native_id = "bad-id",
    status = "stopped",
  })
  local orig_runner = require("womni.tmux").set_runner
  local fail_runner = function(argv)
    for _, a in ipairs(argv) do
      if a == "new-session" then
        return { code = 1, stdout = "", stderr = "conversation not found: bad-id" }
      end
    end
    return { code = 0, stdout = "", stderr = "" }
  end
  orig_runner(fail_runner)
  local ok, err = terminal.resume_session(s_fail)
  H.assert_false(ok)
  H.assert_contains(err, "conversation not found")
  H.assert_true(store.get_session(s_fail.id) ~= nil, "row kept on rejected resume")
  H.assert_eq(s_fail.status, "stopped", "status stays stopped")
end)

H.test("malformed state.json survives open and quit untouched", function()
  local env_m = H.new_temp_env()
  local sp_path = vim.fs.joinpath(env_m.state_dir, "state.json")
  util.atomic_write_file(sp_path, "{ not valid json")
  H.setup_fresh_womni(env_m)
  H.assert_true(store.is_unreadable(), "store marked unreadable")
  local ok_save, save_err = store.save()
  H.assert_false(ok_save, "save refused on unreadable state")
  H.assert_contains(save_err, "unreadable")
  vim.api.nvim_exec_autocmds("VimLeavePre", { group = "womni" })
  H.assert_eq(util.read_file(sp_path), "{ not valid json", "original malformed bytes preserved")
end)

H.test("held lock surfaces error on delete_space and preserves journal on failed stop save", function()
  local env_l = H.new_temp_env()
  H.setup_fresh_womni(env_l)
  local sp = spaces.create_space("locked-sp", env_l.space_a)
  local sess = terminal.start_session({ space = sp, provider = "codex" })
  local jpath = require("womni.journal").journal_path(sess.run_id)
  util.atomic_write_file(
    jpath,
    vim.json.encode({ event_id = "lk1", provider = "codex", run_id = sess.run_id, event = "SessionStart", native_id = "cid-keep" }) .. "\n"
  )

  -- Hold state lock using current live PID so acquire_lock won't steal it
  local lock_path = require("womni.config").store_path() .. ".lock"
  vim.uv.fs_symlink(tostring(vim.uv.os_getpid()), lock_path)

  local del_ok = require("womni.actions").delete_space(sp.id, { force = true })
  H.assert_false(del_ok, "delete_space failed when lock held")
  H.assert_true(store.get_space(sp.id) ~= nil, "Space restored in memory on failed commit")
  H.assert_true(util.file_exists(jpath), "journal preserved when stop save failed")

  vim.uv.fs_unlink(lock_path)
  -- Retrying save now commits recovered native_id
  H.assert_eq(sess.native_id, "cid-keep", "native_id recovered before stop")
end)

H.test("concurrent delete + unrelated edit + session add + refresh field clears + baseline nil merge", function()
  local env_c = H.new_temp_env()
  H.setup_fresh_womni(env_c)
  local sp_del = spaces.create_space("del-me", env_c.space_a)
  local sp_keep = spaces.create_space("keep-me", env_c.space_b)
  local s_keep = terminal.start_session({ space = sp_keep, provider = "codex" })
  s_keep.status = "needs_you"
  s_keep.needs_you_since = 100
  s_keep.needs_you_reason = "approve"
  s_keep.label = "old-label"
  store.save()

  local path = require("womni.config").store_path()
  local disk = util.read_json(path)
  -- Simulate Editor B deleting sp_del, clearing fields on s_keep, and adding a new session in sp_del
  local new_spaces = {}
  for _, rsp in ipairs(disk.spaces) do
    if rsp.id ~= sp_del.id then table.insert(new_spaces, rsp) end
  end
  disk.spaces = new_spaces
  disk.sessions[s_keep.id].status = "idle"
  disk.sessions[s_keep.id].needs_you_since = nil
  disk.sessions[s_keep.id].needs_you_reason = nil
  disk.sessions[s_keep.id].label = nil
  disk.sessions["new_in_del"] = {
    id = "new_in_del",
    run_id = "r_new_del",
    space_id = sp_del.id,
    provider = "copilot",
    cwd = env_c.space_a,
    tmux_session = "womni-new_in_del",
    status = "working",
    created_at = 200,
    updated_at = 200,
  }
  util.atomic_write_json(path, disk)

  -- Local stale Editor A makes an unrelated edit and saves
  sp_keep.collapsed = true
  H.assert_true(store.save())
  local merged = util.read_json(path)
  local sp_ids = {}
  for _, rsp in ipairs(merged.spaces) do sp_ids[rsp.id] = true end
  -- Surviving session new_in_del must have an existing Space
  H.assert_true(merged.sessions["new_in_del"] ~= nil, "concurrent session preserved")
  H.assert_true(sp_ids[merged.sessions["new_in_del"].space_id], "every surviving session has an existing Space")

  -- Simulate Editor B deleting sp_del cleanly (with no session in it)
  local d2 = util.read_json(path)
  d2.sessions["new_in_del"] = nil
  local keep_only = {}
  for _, rsp in ipairs(d2.spaces) do
    if rsp.id ~= sp_del.id then table.insert(keep_only, rsp) end
  end
  d2.spaces = keep_only
  util.atomic_write_json(path, d2)
  sp_keep.collapsed = false
  H.assert_true(store.save())
  local m2 = util.read_json(path)
  for _, rsp in ipairs(m2.spaces) do
    H.assert_true(rsp.id ~= sp_del.id, "deleted Space NOT resurrected by stale editor")
  end

  -- Refresh clears fields deleted on disk
  local d3 = util.read_json(path)
  d3.sessions[s_keep.id].status = "idle"
  d3.sessions[s_keep.id].needs_you_since = nil
  d3.sessions[s_keep.id].needs_you_reason = nil
  d3.sessions[s_keep.id].label = nil
  util.atomic_write_json(path, d3)
  -- Re-load baseline first with those fields set, then clear on disk
  store.load(path)
  s_keep = store.get_session(s_keep.id)
  s_keep.needs_you_since = 100
  s_keep.needs_you_reason = "approve"
  s_keep.label = "old-label"
  store.save(path)
  local d4 = util.read_json(path)
  d4.sessions[s_keep.id].needs_you_since = nil
  d4.sessions[s_keep.id].needs_you_reason = nil
  d4.sessions[s_keep.id].label = nil
  util.atomic_write_json(path, d4)
  H.assert_true(store.refresh(path))
  H.assert_eq(s_keep.needs_you_since, nil, "needs_you_since cleared by refresh")
  H.assert_eq(s_keep.needs_you_reason, nil, "needs_you_reason cleared by refresh")
  H.assert_eq(s_keep.label, nil, "label cleared by refresh")

  -- baseline == nil merges conservatively instead of overwriting disk
  store.reset()
  store.add_space({ id = "fresh_sp", name = "fresh", dir = env_c.space_a })
  H.assert_true(store.save(path))
  local m3 = util.read_json(path)
  local seen = {}
  for _, rsp in ipairs(m3.spaces) do seen[rsp.id] = true end
  H.assert_true(seen[sp_keep.id] and seen["fresh_sp"], "baseline==nil save merged both Spaces")
end)

H.test("apply_layout_node does not leak listed [No Name] buffers", function()
  local env_b = H.new_temp_env()
  H.setup_fresh_womni(env_b)
  local sp = spaces.create_space("noleak", env_b.space_a)
  terminal.start_session({ space = sp, provider = "codex" })
  terminal.start_session({ space = sp, provider = "shell", force_split = true })
  spaces.snapshot_layout(sp)
  local function listed_unnamed_count()
    local c = 0
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(b) and vim.bo[b].buflisted and vim.api.nvim_buf_get_name(b) == "" and vim.bo[b].buftype == "" then
        c = c + 1
      end
    end
    return c
  end
  local before = listed_unnamed_count()
  spaces.restore_layout(sp)
  local after = listed_unnamed_count()
  H.assert_eq(after, before, "layout restore did not leak listed [No Name] buffers")
end)

H.test("wave 2 persistence & tmux: unmatched_collapsed false, force save recovery, refresh full merge, tmux guards", function()
  local env_w2 = H.new_temp_env()
  H.setup_fresh_womni(env_w2)
  local sp = spaces.create_space("w2-sp", env_w2.space_a)
  store.state.unmatched_collapsed = true
  H.assert_true(store.save())
  local path = require("womni.config").store_path()
  H.assert_eq(util.read_json(path).unmatched_collapsed, true, "unmatched_collapsed persisted true")

  store.state.unmatched_collapsed = false
  H.assert_true(store.save())
  H.assert_eq(util.read_json(path).unmatched_collapsed, false, "unmatched_collapsed persisted false")

  -- refresh adopts Space layout and top-level sidebar_width
  local disk = util.read_json(path)
  disk.sidebar_width = 48
  disk.spaces[1].layout = { kind = "leaf", pane = { kind = "empty" } }
  util.atomic_write_json(path, disk)
  H.assert_true(store.refresh(path))
  H.assert_eq(store.state.sidebar_width, 48, "refresh adopted sidebar_width")
  H.assert_eq(store.get_space(sp.id).layout.kind, "leaf", "refresh adopted Space layout")
  sp.collapsed = true
  H.assert_true(store.save())
  H.assert_eq(util.read_json(path).sidebar_width, 48, "save did not clobber refreshed sidebar_width")

  -- force save overwrites corrupt JSON and clears state_unreadable
  util.atomic_write_file(path, "{bad json")
  H.assert_false(store.load(path))
  H.assert_true(store.is_unreadable())
  H.assert_true(store.save(path, { force = true }), "force save succeeds on corrupt JSON")
  H.assert_false(store.is_unreadable(), "state_unreadable cleared after force save")

  -- tmux create_session empty cmd fallback & guarded validations
  local tmux = require("womni.tmux")
  local captured_argv = nil
  tmux.set_runner(function(argv)
    captured_argv = argv
    return { code = 0, stdout = "", stderr = "" }
  end)
  H.assert_true(tmux.create_session({ session_id = "s_empty", space_id = "sp1", run_id = "r1", provider = "shell", cwd = env_w2.space_a, cmd = nil }))
  local dash_idx = nil
  for i, a in ipairs(captured_argv) do
    if a == "--" then dash_idx = i break end
  end
  H.assert_true(dash_idx ~= nil and captured_argv[dash_idx + 1] ~= ";", "create_session provides shell cmd when opts.cmd is nil")
  local ok_e = tmux.kill_session_guarded({ name = "", run_id = "r1", session_id = "s1", space_id = "sp1", attached = 0 })
  H.assert_false(ok_e, "kill_session_guarded rejects empty name")
  local ok_m = tmux.kill_session_guarded({ name = "womni-r1", run_id = "r1", session_id = "s1", space_id = "sp1", attached = 2 })
  H.assert_false(ok_m, "kill_session_guarded rejects attached > 1")
  local ok_c = tmux.claim_session_guarded({
    name = "womni-r1",
    run_id = "",
    old_session_id = "",
    old_space_id = "",
    new_session_id = "s_new",
    new_space_id = "sp_new",
    new_run_id = "r_new",
  })
  H.assert_true(ok_c, "claim_session_guarded accepts new_run_id")
  local joined = table.concat(captured_argv, " ")
  H.assert_contains(joined, "@womni_run_id r_new", "claim_session_guarded tags @womni_run_id")

  -- git rejects option-like branch names and clears deleted-dir cache
  local git = require("womni.git")
  local wt_bad, wt_err = git.create_worktree(env_w2.space_a, "--detach", env_w2.base)
  H.assert_eq(wt_bad, nil, "git.create_worktree rejects leading-dash branch")
  H.assert_contains(tostring(wt_err), "invalid", "error mentions invalid branch")
  git.set_runner(function()
    return { code = 124, stdout = "", stderr = "timeout" }
  end)
  H.assert_false(git.is_git_repo(env_w2.space_a), "timeout returns false")
  git.set_runner(function()
    return { code = 0, stdout = "true\n", stderr = "" }
  end)
  H.assert_true(git.is_git_repo(env_w2.space_a), "timeout did not poison is_git_repo cache")
  git.set_runner(nil)
end)

H.summary("test_persistence_resume")
