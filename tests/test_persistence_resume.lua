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
  local s2 = terminal.start_session({ space = sp1, provider = "copilot", cwd = env.space_a })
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

H.summary("test_persistence_resume")
