local H = require("tests.helpers")
local actions = require("womni.actions")
local menu = require("womni.menu")
local sidebar = require("womni.sidebar")
local spaces = require("womni.spaces")
local store = require("womni.store")
local terminal = require("womni.terminal")
local tmux = require("womni.tmux")

local env = H.new_temp_env()
local ctx = H.setup_fresh_womni(env)

H.test("two Spaces use tab-local :tcd without mutating global :cd", function()
  local orig_global = vim.fn.getcwd(-1, -1)
  local sp1 = spaces.create_space("neovim", env.space_a)
  local sp2 = spaces.create_space("dotfiles", env.space_b)

  spaces.switch_space(sp1.id)
  H.assert_eq(vim.fn.getcwd(-1, 0), env.space_a, "sp1 tab-local cwd")
  spaces.switch_space(sp2.id)
  H.assert_eq(vim.fn.getcwd(-1, 0), env.space_b, "sp2 tab-local cwd")
  H.assert_eq(vim.fn.getcwd(-1, -1), orig_global, "global cwd untouched")
end)

H.test("terminal launch passes explicit cwd and leaves :tcd untouched", function()
  local sp = store.get_space_by_name("neovim")
  spaces.switch_space(sp.id)
  local sess, err = terminal.start_session({ space = sp, provider = "codex", cwd = env.override_dir })
  H.assert_true(sess ~= nil, err)
  H.assert_eq(vim.fn.getcwd(-1, 0), env.space_a, "space :tcd unchanged after override launch")
  local ts = ctx.mock_server.sessions[sess.tmux_session]
  H.assert_true(ts ~= nil, "tmux session created")
  H.assert_eq(ts.pane_current_path, env.override_dir, "tmux cwd uses override")
  H.assert_eq(ts.opts["@womni_owner"], "1", "owner tag set")
  H.assert_eq(ts.opts["@womni_session_id"], sess.id, "session_id tag set")
  H.assert_eq(ts.opts["@womni_space_id"], sp.id, "space_id tag set")
  H.assert_eq(ts.opts["@womni_run_id"], sess.run_id, "run_id tag set")
  H.assert_eq(ts.opts["@womni_provider"], "codex", "provider tag set")
  -- Verify $TMUX / $TMUX_PANE are truly cleared (not vim.NIL -> "v:null") with clear_env = true
  local last_job = ctx.mock_jobs.launched[#ctx.mock_jobs.launched]
  H.assert_true(last_job.opts.clear_env == true, "clear_env enabled on attach")
  H.assert_eq(last_job.opts.env.TMUX, nil, "TMUX absent on attach")
  H.assert_eq(last_job.opts.env.TMUX_PANE, nil, "TMUX_PANE absent on attach")
  -- Verify isolated tmux conf includes required settings
  local conf = tmux.conf_content()
  H.assert_contains(conf, "set-titles on")
  H.assert_contains(conf, "allow-passthrough on")
  H.assert_contains(conf, "history-limit 50000")
  H.assert_contains(conf, "remain-on-exit failed")
  H.assert_contains(conf, 'terminal-features ",*:RGB"')
  H.assert_contains(conf, "set -g mouse on")
  H.assert_contains(conf, "unbind-key -a -T root")
  H.assert_contains(conf, "WheelUpPane")
  H.assert_contains(conf, "WheelDownPane")
  H.assert_contains(conf, "PPage")
  H.assert_contains(conf, "S-PPage")
  H.assert_contains(conf, "copy-mode -e")
  -- Verify exact-target "=" prefix on attach/kill/capture commands
  local acmd = tmux.attach_cmd(sess.tmux_session)
  H.assert_eq(acmd[#acmd], "=" .. sess.tmux_session, "attach uses exact target prefix")
end)

H.test("real vim.fn.jobstart with clear_env unsets TMUX (not v:null)", function()
  local env_map = vim.fn.environ()
  env_map.TMUX = nil
  env_map.TMUX_PANE = nil
  local out = {}
  local j = vim.fn.jobstart({ "sh", "-c", 'printf "TMUX=%s PANE=%s" "${TMUX-UNSET}" "${TMUX_PANE-UNSET}"' }, {
    clear_env = true,
    env = env_map,
    on_stdout = function(_, d) table.insert(out, table.concat(d)) end,
  })
  vim.fn.jobwait({ j }, 2000)
  H.assert_eq(table.concat(out), "TMUX=UNSET PANE=UNSET", "child sees TMUX truly unset")
end)

H.test("plugin/womni.lua does not clobber user womni.setup({...}) options", function()
  local config = require("womni.config")
  local womni = require("womni")
  local env_p = H.new_temp_env()
  local prev_opts = vim.deepcopy(config.get())
  local prev_loaded = vim.g.loaded_womni
  vim.g.loaded_womni = nil
  womni.setup({
    state_dir = env_p.state_dir,
    journal_dir = env_p.journal_dir,
    sidebar_width = 44,
    menu_key = "<leader>wm",
  })
  local plugin_path = vim.fs.joinpath(vim.fn.getcwd(), "plugin", "womni.lua")
  if vim.uv.fs_stat(plugin_path) then
    dofile(plugin_path)
  end
  H.assert_eq(config.get().sidebar_width, 44, "user sidebar_width preserved")
  H.assert_eq(config.get().menu_key, "<leader>wm", "user menu_key preserved")
  -- Restore original options and re-wire mock runner/jobstart without altering saved spaces
  womni.setup(prev_opts)
  vim.g.loaded_womni = prev_loaded
  tmux.set_runner(function(argv)
    local _, r = H.new_mock_tmux(require("womni.util"))
    return r(argv)
  end)
  ctx = H.setup_fresh_womni(env)
  local sp1 = store.get_space_by_name("neovim")
  local sp2 = store.get_space_by_name("dotfiles")
  spaces.ensure_tabpage(sp1, { reuse_current = true })
  spaces.ensure_tabpage(sp2)
  local s_existing = store.sessions_in_space(sp1.id)[1]
  if s_existing then
    s_existing.status = "unknown"
    terminal.resume_session(s_existing)
  end
end)

H.test("shared sidebar mirrors across TabEnter and preserves width", function()
  local sp1 = store.get_space_by_name("neovim")
  local sp2 = store.get_space_by_name("dotfiles")
  spaces.switch_space(sp1.id)
  sidebar.open()
  local sb1 = sidebar.find_win_in_tab(sp1.tabpage)
  H.assert_true(sb1 ~= nil, "sidebar open in sp1")
  H.assert_true(sidebar.is_timer_running(), "timer active while sidebar visible")

  spaces.switch_space(sp2.id)
  local sb2 = sidebar.find_win_in_tab(sp2.tabpage)
  H.assert_true(sb2 ~= nil, "sidebar mirrored in sp2 on TabEnter")
  H.assert_eq(vim.api.nvim_win_get_buf(sb1), vim.api.nvim_win_get_buf(sb2), "same shared scratch buffer")
end)

H.test("WinClosed guard prevents trapping focus in sidebar and resets main pane options", function()
  local sp2 = store.get_space_by_name("dotfiles")
  spaces.switch_space(sp2.id)
  local mains = spaces.main_windows(sp2.tabpage)
  H.assert_eq(#mains, 1, "one main pane initially")
  local closed = mains[1]
  spaces.on_win_closed(tostring(closed))
  pcall(vim.api.nvim_win_close, closed, true)
  local after_mains = spaces.main_windows(sp2.tabpage)
  H.assert_true(#after_mains >= 1, "guard opened replacement main pane")
  H.assert_false(vim.wo[after_mains[1]].winfixwidth, "replacement pane does not inherit winfixwidth")
  H.assert_true(sidebar.find_win_in_tab(sp2.tabpage) ~= nil, "sidebar still present")
end)

H.test("manual sidebar :q close updates is_open and CursorMoved updates selected_key", function()
  local sp1 = store.get_space_by_name("neovim")
  spaces.switch_space(sp1.id)
  sidebar.open({ focus = true })
  H.assert_true(sidebar.is_open())
  local sb_win = sidebar.find_win_in_tab(sp1.tabpage)
  local buf = sidebar.get_bufnr()
  local nlines = vim.api.nvim_buf_line_count(buf)
  if nlines >= 1 then
    vim.api.nvim_win_set_cursor(sb_win, { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
    H.assert_true(sidebar.selected_key() ~= nil, "selected_key updated on CursorMoved")
  end
  vim.api.nvim_win_close(sb_win, true)
  H.assert_false(sidebar.is_open(), "manual close resets is_open")
  sidebar.open()
  H.assert_true(sidebar.is_open(), "reopens in a single call")
end)

H.test("Agents vs Spaces view toggle, extmarks, and title precedence", function()
  local sp1 = store.get_space_by_name("neovim")
  local sp2 = store.get_space_by_name("dotfiles")
  local s_shell = terminal.start_session({ space = sp1, provider = "shell" })
  local s_cop = terminal.start_session({ space = sp2, provider = "copilot" })
  s_cop.status = "needs_you"
  s_cop.needs_you_since = 1700000001
  s_cop.term_title = "live-term-title"
  H.assert_eq(sidebar.row_title(s_cop), "live-term-title", "term_title over provider fallback")
  s_cop.label = "manual-label"
  H.assert_eq(sidebar.row_title(s_cop), "manual-label", "manual label over term_title")

  store.state.sidebar_view = "agents"
  sidebar.render()
  local buf = sidebar.get_bufnr()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local joined = table.concat(lines, "\n")
  H.assert_contains(joined, "Agents 2", "matched agent count excludes shell")
  H.assert_contains(joined, "Needs you 1", "needs you group header")
  H.assert_contains(joined, "manual-label", "manual label rendered")
  H.assert_not_contains(joined, "Shell", "plain shell excluded from Agents view")

  local ns = vim.api.nvim_create_namespace("womni_sidebar")
  local ems = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
  local has_right_align = false
  for _, em in ipairs(ems) do
    if em[4] and em[4].virt_text_pos == "right_align" then
      has_right_align = true
      break
    end
  end
  H.assert_true(has_right_align, "right_align extmark present")

  -- Toggle to Spaces view via action
  actions.toggle_view()
  H.assert_eq(store.state.sidebar_view, "spaces", "toggled to spaces view")
  local sp_lines = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  H.assert_contains(sp_lines, "Spaces", "spaces header")
  H.assert_contains(sp_lines, "neovim", "space 1 shown")
  H.assert_contains(sp_lines, "dotfiles · 1 needs you", "space 2 shows agent count")
  H.assert_contains(sp_lines, "Shell", "shell shown in spaces view")
  H.assert_true(s_shell ~= nil, "shell session exists")
end)

H.test("sidebar timer stops when closed", function()
  sidebar.close()
  H.assert_false(sidebar.is_timer_running(), "timer stopped when sidebar hidden")
end)

H.test("popup menu opens with live previews and closes cleanly", function()
  local win, buf = menu.open()
  H.assert_true(vim.api.nvim_win_is_valid(win), "menu window valid")
  local txt = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  H.assert_contains(txt, "[n] Next needing you")
  H.assert_contains(txt, "dotfiles · Copilot")
  H.assert_contains(txt, "[v] Switch view")
  H.assert_contains(txt, "[L] Scrollback")
  menu.close()
  H.assert_false(menu.is_open(), "menu closed")
end)

H.test("scrollback captures tmux history into read-only scratch buffer", function()
  local sp1 = store.get_space_by_name("neovim")
  local sess = store.sessions_in_space(sp1.id)[1]
  ctx.mock_server.sessions[sess.tmux_session].scrollback = "line-one\nline-two\n"
  local buf, err = terminal.open_scrollback(sess)
  H.assert_true(buf ~= nil, err)
  H.assert_eq(vim.bo[buf].modifiable, false, "scrollback read-only")
  local txt = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  H.assert_contains(txt, "line-one")
  H.assert_contains(txt, "line-two")
  H.assert_eq(vim.api.nvim_get_current_line(), "line-two", "scrollback cursor jumps to last non-empty line")
end)

H.test("reopening a hidden split opens in main area without replacing sidebar", function()
  local sp1 = store.get_space_by_name("neovim")
  spaces.switch_space(sp1.id)
  sidebar.open()
  local sb_win = sidebar.find_win_in_tab(sp1.tabpage)
  local sess = store.sessions_in_space(sp1.id)[1]
  local orig_buf = sess.bufnr
  -- Close split showing sess.bufnr (hiding it)
  local w = spaces.find_win_with_buf(sp1.tabpage, orig_buf)
  if w then
    vim.api.nvim_win_close(w, true)
  end
  local reopened_buf = terminal.attach_session(sess)
  H.assert_eq(reopened_buf, orig_buf, "reuses existing terminal buffer")
  local new_w = spaces.find_win_with_buf(sp1.tabpage, orig_buf)
  H.assert_true(new_w ~= nil and new_w ~= sb_win, "reopened in main area, not sidebar")
end)

H.test("sidebar [+] buttons create Space and open new-session picker", function()
  local sp1 = store.get_space_by_name("neovim")
  local sp2 = store.get_space_by_name("dotfiles")
  spaces.switch_space(sp1.id)
  store.state.sidebar_view = "spaces"
  sidebar.open()
  sidebar.render()
  local sb_win = sidebar.find_win_in_tab(sp1.tabpage)
  local meta = sidebar.row_meta_snapshot()

  local header_row, sp2_row, sp2_item
  for idx, item in ipairs(meta) do
    if item.kind == "header" then header_row = idx end
    if item.kind == "space" and item.id == sp2.id then
      sp2_row = idx
      sp2_item = item
    end
  end
  H.assert_true(header_row ~= nil and sp2_row ~= nil, "spaces header and sp2 row found")

  -- Header hit-testing: col == nil and title text are not clickable; [+] is clickable
  H.assert_false(sidebar.has_clickable_row(header_row), "header not clickable without col")
  H.assert_false(sidebar.has_clickable_row(header_row, 2), "Spaces title text not clickable")
  H.assert_true(sidebar.has_clickable_row(header_row, 8), "Spaces [+] is clickable")

  -- Activating Spaces [+] triggers new_space callback
  local new_space_called = 0
  local orig_new_space = actions.new_space
  actions.new_space = function() new_space_called = new_space_called + 1 end
  sidebar.activate_line(sb_win, header_row, 8)
  actions.new_space = orig_new_space
  H.assert_eq(new_space_called, 1, "Spaces [+] invoked new_space")

  -- Clicking per-Space [+] right-edge opens new-session picker for that Space
  local orig_collapsed = sp2.collapsed
  sidebar.activate_line(sb_win, sp2_row, sp2_item.add_cols[1], { screenrow = sp2_row, screencol = sp2_item.add_cols[1] })
  H.assert_true(menu.is_open(), "per-Space [+] opened new-session picker")
  local picker_buf = vim.api.nvim_get_current_buf()
  local picker_txt = table.concat(vim.api.nvim_buf_get_lines(picker_buf, 0, -1, false), "\n")
  H.assert_contains(picker_txt, "[c] Start Codex")
  H.assert_contains(picker_txt, "[p] Start Copilot")
  H.assert_contains(picker_txt, "[l] Start Claude")
  H.assert_contains(picker_txt, "[a] Start agy")
  H.assert_contains(picker_txt, "[t] Start Shell")
  H.assert_eq(sp2.collapsed, orig_collapsed, "per-Space [+] did not fold Space")
  menu.close()

  -- Clicking col 1 still folds, col 5 still switches Space
  sidebar.activate_line(sb_win, sp2_row, 1)
  H.assert_eq(sp2.collapsed, not orig_collapsed, "col 1 still toggles Space fold")
  sidebar.activate_line(sb_win, sp2_row, 5)
  H.assert_eq(store.state.active_space_id, sp2.id, "col 5 still switches Space")

  -- Agents view header [+] opens new-session picker including [N] New space
  store.state.sidebar_view = "agents"
  sidebar.render()
  local agents_meta = sidebar.row_meta_snapshot()
  local a_header_row, a_header_item
  for idx, item in ipairs(agents_meta) do
    if item.kind == "header" then
      a_header_row = idx
      a_header_item = item
    end
  end
  H.assert_true(a_header_row ~= nil and a_header_item.add_cols ~= nil, "agents header has add_cols")
  H.assert_false(sidebar.has_clickable_row(a_header_row, 2), "Agents title text not clickable")
  H.assert_true(sidebar.has_clickable_row(a_header_row, a_header_item.add_cols[1]), "Agents [+] is clickable")
  sidebar.activate_line(sb_win, a_header_row, a_header_item.add_cols[1])
  H.assert_true(menu.is_open(), "Agents [+] opened picker")
  local ap_txt = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
  H.assert_contains(ap_txt, "[N] New space", "Agents [+] picker includes New space")
  menu.close()

  -- Empty Spaces view renders clickable [+] New space row
  local saved_spaces = store.state.spaces
  store.state.spaces = {}
  store.state.sidebar_view = "spaces"
  sidebar.render()
  local empty_lines = table.concat(vim.api.nvim_buf_get_lines(sidebar.get_bufnr(), 0, -1, false), "\n")
  H.assert_contains(empty_lines, "[+] New space", "empty Spaces view shows [+] New space")
  local empty_meta = sidebar.row_meta_snapshot()
  local action_row
  for idx, item in ipairs(empty_meta) do
    if item.kind == "new_space_action" then action_row = idx end
  end
  H.assert_true(action_row ~= nil and sidebar.has_clickable_row(action_row), "empty [+] New space row clickable")
  store.state.spaces = saved_spaces
  sidebar.render()
end)

H.test("delete_space stops live sessions, closes tab, keeps sidebar open, and protects attached_elsewhere", function()
  local sp1 = store.get_space_by_name("neovim")
  local sp2 = store.get_space_by_name("dotfiles")
  spaces.switch_space(sp1.id)
  store.state.sidebar_view = "spaces"
  sidebar.open()
  sidebar.render()

  -- Create a Space with one live session and verify right-click menu exposes [X] Delete space
  local sp_del = spaces.create_space("temp-del", env.space_a)
  local s_live = terminal.start_session({ space = sp_del, provider = "shell" })
  local s_stop = terminal.start_session({ space = sp_del, provider = "codex" })
  terminal.stop_session(s_stop)
  local live_tmux = s_live.tmux_session
  local del_tab = sp_del.tabpage

  sidebar.render()
  local sb_win = sidebar.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  local del_row
  for idx, item in ipairs(sidebar.row_meta_snapshot()) do
    if item.kind == "space" and item.id == sp_del.id then del_row = idx end
  end
  H.assert_true(del_row ~= nil, "temp-del row found")
  sidebar.right_click_line(sb_win, del_row, { screenrow = del_row, screencol = 4 })
  H.assert_true(menu.is_open(), "context menu opened")
  local ctx_txt = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
  H.assert_contains(ctx_txt, "[X] Delete space", "context menu exposes Delete space")
  menu.close()

  -- Guard: attached_elsewhere refuses deletion and leaves Space + session intact
  s_live.attached_elsewhere = true
  ctx.mock_server.sessions[live_tmux].attached = 1
  local refused = actions.delete_space(sp_del.id, { force = true })
  H.assert_false(refused, "refuses to delete Space with attached_elsewhere session")
  H.assert_true(store.get_space(sp_del.id) ~= nil, "Space preserved after refusal")
  H.assert_true(store.get_session(s_live.id) ~= nil, "session preserved after refusal")
  s_live.attached_elsewhere = false
  ctx.mock_server.sessions[live_tmux].attached = 0

  -- Force delete stops live tmux session, forgets all sessions, removes Space, closes tab, keeps sidebar open
  local deleted = actions.delete_space(sp_del.id, { force = true })
  H.assert_true(deleted, "delete_space succeeded")
  H.assert_eq(store.get_space(sp_del.id), nil, "Space removed from store")
  H.assert_eq(store.get_session(s_live.id), nil, "live session removed")
  H.assert_eq(store.get_session(s_stop.id), nil, "stopped session removed")
  H.assert_eq(ctx.mock_server.sessions[live_tmux], nil, "tmux session killed")
  H.assert_false(vim.api.nvim_tabpage_is_valid(del_tab), "deleted Space tabpage closed")
  H.assert_true(sidebar.is_open(), "global sidebar remained open")
  H.assert_true(sidebar.find_win_in_tab(vim.api.nvim_get_current_tabpage()) ~= nil, "sidebar mirrored in remaining tab")

  -- Reloading store confirms deletion persisted to disk
  store.load()
  H.assert_eq(store.get_space(sp_del.id), nil, "Space deletion persisted")
  H.assert_true(store.get_space(sp1.id) ~= nil and store.get_space(sp2.id) ~= nil, "other Spaces untouched")

  -- Deleting last remaining Space succeeds cleanly without closing Neovim
  spaces.ensure_tabpage(store.get_space(sp1.id), { reuse_current = true })
  spaces.ensure_tabpage(store.get_space(sp2.id))
  H.assert_true(actions.delete_space(sp1.id, { force = true }), "delete sp1 ok")
  H.assert_true(actions.delete_space(sp2.id, { force = true }), "delete last remaining Space ok")
  H.assert_eq(store.get_space(sp2.id), nil, "last Space deleted")
  H.assert_eq(#store.state.spaces, 0, "no Spaces remain")
  H.assert_eq(store.state.active_space_id, nil, "active_space_id cleared")
end)

H.test("delete_space live client guard, partial failure retention, inactive focus, and Space validation", function()
  local env2 = H.new_temp_env()
  local ctx2 = H.setup_fresh_womni(env2)
  local sp1 = spaces.create_space("sp-one", env2.space_a)
  local sp2 = spaces.create_space("sp-two", env2.space_b)
  local sp3 = spaces.create_space("sp-three", env2.override_dir)

  -- Validation: missing dir and duplicate name rejected
  local bad_dir, bad_dir_err = spaces.create_space("bad-dir", vim.fs.joinpath(env2.base, "missing-dir"))
  H.assert_eq(bad_dir, nil, "missing dir rejected")
  H.assert_contains(bad_dir_err, "does not exist")
  local dup, dup_err = spaces.create_space("sp-one", env2.space_a)
  H.assert_eq(dup, nil, "duplicate name rejected")
  H.assert_contains(dup_err, "already exists")

  -- Two clients attached between audit and delete_space! -> refused
  terminal.set_jobpid(function(jid) return jid + 5000 end)
  local s_live = terminal.start_session({ space = sp1, provider = "shell" })
  local ts = ctx2.mock_server.sessions[s_live.tmux_session]
  ts.clients = {
    { pid = 5000 + s_live.job_id, name = "/dev/pts/10" },
    { pid = 9999, name = "/dev/pts/11" },
  }
  H.assert_false(terminal.stop_session(s_live), "stop_session refuses when second client attached")
  H.assert_false(actions.delete_space(sp1.id, { force = true }), "delete_space! refuses when second client attached")
  H.assert_true(ctx2.mock_server.sessions[s_live.tmux_session] ~= nil, "tmux session survived")

  -- Sole local client stop succeeds
  ts.clients = { { pid = 5000 + s_live.job_id, name = "/dev/pts/10" } }
  s_live.attached_elsewhere = false
  local ok_stop, stop_err = terminal.stop_session(s_live)
  H.assert_true(ok_stop, "sole local client stop succeeded: " .. tostring(stop_err))
  H.assert_eq(s_live.status, "stopped")

  -- Partial bulk-stop failure keeps Space and saved rows
  local s_a = terminal.start_session({ space = sp1, provider = "shell" })
  local s_b = terminal.start_session({ space = sp1, provider = "codex" })
  local orig_stop = terminal.stop_session
  local call_n = 0
  terminal.stop_session = function(s)
    call_n = call_n + 1
    if call_n == 2 then
      return false, "simulated stop failure"
    end
    return orig_stop(s)
  end
  local partial_ok = actions.delete_space(sp1.id, { force = true })
  terminal.stop_session = orig_stop
  H.assert_false(partial_ok, "partial bulk-stop fails safely")
  H.assert_true(store.get_space(sp1.id) ~= nil, "Space retained on partial failure")
  H.assert_true(store.get_session(s_a.id) ~= nil and store.get_session(s_b.id) ~= nil, "rows retained")

  -- Deleting an inactive Space keeps focus on sp2
  spaces.switch_space(sp2.id)
  local win_in_sp2 = vim.api.nvim_get_current_win()
  H.assert_true(actions.delete_space(sp3.id, { force = true }), "delete inactive sp3 ok")
  H.assert_eq(vim.api.nvim_get_current_tabpage(), sp2.tabpage, "kept focus on sp2 tab")
  H.assert_eq(vim.api.nvim_get_current_win(), win_in_sp2, "kept focus on sp2 pane")
  H.assert_eq(store.state.active_space_id, sp2.id, "active_space_id remained sp2")

  -- Deleting last Space clears womni_space_id on surviving tab
  actions.delete_space(sp1.id, { force = true })
  actions.delete_space(sp2.id, { force = true })
  H.assert_eq(vim.t[vim.api.nvim_get_current_tabpage()].womni_space_id, nil, "cleared womni_space_id on last tab")
end)

H.test("menu from sidebar acts on selected session, toggle_sidebar bootstraps audit/poll, tabclose keeps sidebar alive", function()
  local env3 = H.new_temp_env()
  local ctx3 = H.setup_fresh_womni(env3)
  require("womni.config").get().poll_ms = 5000
  local sp1 = spaces.create_space("m-one", env3.space_a)
  local sp2 = spaces.create_space("m-two", env3.space_b)
  local s1 = terminal.start_session({ space = sp1, provider = "codex" })
  ctx3.mock_server.sessions[s1.tmux_session].scrollback = "SIDEBAR_MENU_SB\n"

  H.assert_false(store.state.audit_done)
  actions.toggle_sidebar()
  H.assert_true(store.state.audit_done, "toggle_sidebar ran initial audit")
  H.assert_true(require("womni.review").is_poll_running(), "toggle_sidebar started poll timer")
  require("womni.review").stop_poll_timer()

  -- Focus sidebar on s1 and invoke menu -> [L] Scrollback targets s1
  store.state.sidebar_view = "spaces"
  sidebar.open({ focus = true })
  sidebar.render()
  local sb_win = sidebar.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  local s1_row
  for idx, item in ipairs(sidebar.row_meta_snapshot()) do
    if item.kind == "session" and item.id == s1.id then s1_row = idx end
  end
  H.assert_true(s1_row ~= nil)
  vim.api.nvim_win_set_cursor(sb_win, { s1_row, 0 })
  local _, m_buf = menu.open()
  vim.api.nvim_feedkeys("L", "x", false)
  H.assert_contains(table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n"), "SIDEBAR_MENU_SB")
  menu.close()

  -- :tabclose on sp2 keeps sidebar open in sp1
  spaces.switch_space(sp2.id)
  sidebar.sync_tab(sp2.tabpage)
  vim.cmd("tabclose")
  vim.wait(100, function() return false end, 10)
  H.assert_true(sidebar.is_open(), "sidebar remained open after :tabclose")
  H.assert_true(sidebar.find_win_in_tab(sp1.tabpage) ~= nil, "sp1 sidebar window survived")
end)

H.test("open_mode reuse swaps in place, protects code files, supports explicit splits and vsplit mode", function()
  local env4 = H.new_temp_env()
  H.setup_fresh_womni(env4)
  local config = require("womni.config")
  local sp = spaces.create_space("swap-sp", env4.space_a)
  spaces.switch_space(sp.id)
  sidebar.open()

  -- Default open_mode = "reuse": starting two sessions reuses the single main pane
  local s1 = terminal.start_session({ space = sp, provider = "codex" })
  local s2 = terminal.start_session({ space = sp, provider = "copilot" })
  H.assert_eq(#spaces.main_windows(sp.tabpage), 1, "two sessions share one main pane")
  H.assert_eq(vim.api.nvim_get_current_buf(), s2.bufnr, "s2 is active in main pane")
  H.assert_true(vim.api.nvim_buf_is_valid(s1.bufnr), "hidden s1 buffer kept alive")

  -- Sidebar shows visibility rails for active Space, focused pane (┃ + row tint), split sibling (│), and background Space splits (┆)
  store.state.sidebar_view = "spaces"
  sidebar.render()
  local sbuf = sidebar.get_bufnr()
  local sb_txt = table.concat(vim.api.nvim_buf_get_lines(sbuf, 0, -1, false), "\n")
  H.assert_contains(sb_txt, "┃", "focused session has ┃ rail")
  H.assert_contains(sb_txt, "▌", "active Space has ▌ left bar")
  local s1_row, s2_row, sp_row
  for idx, item in ipairs(sidebar.row_meta_snapshot()) do
    if item.kind == "space" and item.id == sp.id then sp_row = idx end
    if item.kind == "session" and item.id == s1.id then s1_row = idx end
    if item.kind == "session" and item.id == s2.id then s2_row = idx end
  end
  local sp_line = vim.api.nvim_buf_get_lines(sbuf, sp_row - 1, sp_row, false)[1]
  local s1_line = vim.api.nvim_buf_get_lines(sbuf, s1_row - 1, s1_row, false)[1]
  local s2_line = vim.api.nvim_buf_get_lines(sbuf, s2_row - 1, s2_row, false)[1]
  H.assert_contains(sp_line, "▌", "active Space header marked with ▌")
  H.assert_not_contains(s1_line, "┃", "hidden s1 does not have ┃")
  H.assert_not_contains(s1_line, "│", "hidden s1 does not have │")
  H.assert_contains(s2_line, "┃", "focused s2 has ┃")

  local sb_ns = vim.api.nvim_create_namespace("womni_sidebar")
  local s2_ems = vim.api.nvim_buf_get_extmarks(sbuf, sb_ns, { s2_row - 1, 0 }, { s2_row - 1, -1 }, { details = true })
  local has_focus_hl = false
  for _, em in ipairs(s2_ems) do
    if em[4] and em[4].line_hl_group == "WomniFocusedRow" then
      has_focus_hl = true
      break
    end
  end
  H.assert_true(has_focus_hl, "focused row has WomniFocusedRow line_hl_group")

  -- Switching back to s1 swaps in place without splitting
  actions.open_session(s1.id)
  H.assert_eq(#spaces.main_windows(sp.tabpage), 1, "switching back swaps in place")
  H.assert_eq(vim.api.nvim_get_current_buf(), s1.bufnr, "s1 now active")

  -- Explicit vertical split and horizontal split
  actions.open_session(s2.id, { force_split = true, split_cmd = "rightbelow vsplit" })
  H.assert_eq(#spaces.main_windows(sp.tabpage), 2, "explicit vsplit created 2nd pane")
  sidebar.render()
  local s1_split_line = vim.api.nvim_buf_get_lines(sbuf, s1_row - 1, s1_row, false)[1]
  local s2_split_line = vim.api.nvim_buf_get_lines(sbuf, s2_row - 1, s2_row, false)[1]
  H.assert_contains(s1_split_line, "│", "visible split sibling s1 has solid │ rail")
  H.assert_contains(s2_split_line, "┃", "focused split pane s2 has thick ┃ rail")

  -- Switching to a second Space shows background Space's open splits with dashed ┆ rail
  local sp_other = spaces.create_space("other-sp", env4.space_b)
  local s_other = terminal.start_session({ space = sp_other, provider = "agy" })
  spaces.switch_space(sp_other.id)
  sidebar.render()
  local sp_bg_row, sp_act_row, s1_bg_row, s2_bg_row, so_row
  for idx, item in ipairs(sidebar.row_meta_snapshot()) do
    if item.kind == "space" and item.id == sp.id then sp_bg_row = idx end
    if item.kind == "space" and item.id == sp_other.id then sp_act_row = idx end
    if item.kind == "session" and item.id == s1.id then s1_bg_row = idx end
    if item.kind == "session" and item.id == s2.id then s2_bg_row = idx end
    if item.kind == "session" and item.id == s_other.id then so_row = idx end
  end
  local bg_lines = vim.api.nvim_buf_get_lines(sbuf, 0, -1, false)
  H.assert_not_contains(bg_lines[sp_bg_row], "▌", "inactive Space header has no ▌ bar")
  H.assert_contains(bg_lines[sp_act_row], "▌", "active other Space header has ▌ bar")
  H.assert_contains(bg_lines[s1_bg_row], "┆", "background Space split s1 shows dashed ┆")
  H.assert_contains(bg_lines[s2_bg_row], "┆", "background Space split s2 shows dashed ┆")
  H.assert_contains(bg_lines[so_row], "┃", "active other Space focused session shows ┃")
  spaces.switch_space(sp.id)
  sidebar.render()
  local so_back_row
  for idx, item in ipairs(sidebar.row_meta_snapshot()) do
    if item.kind == "session" and item.id == s_other.id then so_back_row = idx end
  end
  local so_back_line = vim.api.nvim_buf_get_lines(sbuf, so_back_row - 1, so_back_row, false)[1]
  H.assert_not_contains(so_back_line, "┆", "single-pane background Space does not show dashed ┆")
  actions.open_session(s2.id)
  local w_s2 = spaces.find_win_with_buf(sp.tabpage, s2.bufnr)
  local w_s1 = spaces.find_win_with_buf(sp.tabpage, s1.bufnr)
  H.assert_true(w_s1 ~= nil and w_s2 ~= nil, "both sessions visible")
  local s3 = terminal.start_session({ space = sp, provider = "shell", force_split = true, split_cmd = "rightbelow split" })
  H.assert_eq(#spaces.main_windows(sp.tabpage), 3, "explicit hsplit created 3rd pane")
  H.assert_true(spaces.find_win_with_buf(sp.tabpage, s3.bufnr) ~= nil, "shell visible in split")

  -- Protect code files: opening a session while focused on a named file splits once, then reuses session pane
  local sp_code = spaces.create_space("code-sp", env4.space_b)
  spaces.switch_space(sp_code.id)
  local fpath = vim.fs.joinpath(env4.space_b, "main.lua")
  require("womni.util").atomic_write_file(fpath, "return 1\n")
  local code_buf = vim.fn.bufadd(fpath)
  vim.fn.bufload(code_buf)
  local code_win = spaces.main_windows(sp_code.tabpage)[1]
  vim.api.nvim_win_set_buf(code_win, code_buf)
  sp_code.last_win = code_win
  local c1 = terminal.start_session({ space = sp_code, provider = "codex" })
  H.assert_eq(#spaces.main_windows(sp_code.tabpage), 2, "split once next to code file")
  H.assert_eq(vim.api.nvim_win_get_buf(code_win), code_buf, "code buffer protected")
  -- Refocus code buffer and start another session -> reuses c1's session pane instead of splitting again
  vim.api.nvim_set_current_win(code_win)
  sp_code.last_win = code_win
  local c2 = terminal.start_session({ space = sp_code, provider = "copilot" })
  H.assert_eq(#spaces.main_windows(sp_code.tabpage), 2, "reused existing session pane next to code file")
  H.assert_eq(vim.api.nvim_win_get_buf(code_win), code_buf, "code buffer still intact")
  H.assert_true(spaces.find_win_with_buf(sp_code.tabpage, c2.bufnr) ~= nil, "c2 shown in session pane")
  H.assert_true(vim.api.nvim_buf_is_valid(c1.bufnr), "c1 kept alive in background")

  -- open_mode = "vsplit" preserves legacy split-on-open behavior
  config.get().open_mode = "vsplit"
  local sp_v = spaces.create_space("vsplit-sp", env4.override_dir)
  spaces.switch_space(sp_v.id)
  terminal.start_session({ space = sp_v, provider = "codex" })
  terminal.start_session({ space = sp_v, provider = "copilot" })
  H.assert_eq(#spaces.main_windows(sp_v.tabpage), 2, "open_mode=vsplit splits on 2nd session")
  config.get().open_mode = "reuse"
end)

H.test("pane context menu, split picker, zoom/unzoom, close pane, and right-click passthrough", function()
  local env5 = H.new_temp_env()
  H.setup_fresh_womni(env5)
  local sp = spaces.create_space("pane-sp", env5.space_a)
  spaces.switch_space(sp.id)
  sidebar.open()

  local s1 = terminal.start_session({ space = sp, provider = "codex" })
  local s2 = terminal.start_session({ space = sp, provider = "copilot" })
  actions.open_session(s1.id)
  local main_win = spaces.main_windows(sp.tabpage)[1]

  -- Open pane context menu on s1
  local mwin, mbuf = menu.open_pane_context(main_win, { screenrow = 5, screencol = 10 })
  H.assert_true(mwin ~= nil and vim.api.nvim_win_is_valid(mwin), "pane context menu opened")
  local mtxt = table.concat(vim.api.nvim_buf_get_lines(mbuf, 0, -1, false), "\n")
  H.assert_contains(mtxt, "[r] Rename")
  H.assert_contains(mtxt, "[v] Split right")
  H.assert_contains(mtxt, "[s] Split down")
  H.assert_contains(mtxt, "[p] Paste")
  H.assert_contains(mtxt, "[L] Scrollback")
  H.assert_contains(mtxt, "[m] Send right-clicks to pane")
  H.assert_contains(mtxt, "[c] Close pane")
  H.assert_contains(mtxt, "[x] Stop session")
  menu.close()

  -- Open split picker via Split right: shows hidden session s2 + new providers
  local pwin, pbuf = menu.open_split_picker(sp.id, { target_win = main_win, split_cmd = "rightbelow vsplit" })
  H.assert_true(pwin ~= nil and vim.api.nvim_win_is_valid(pwin), "split picker opened")
  local ptxt = table.concat(vim.api.nvim_buf_get_lines(pbuf, 0, -1, false), "\n")
  H.assert_contains(ptxt, "[1]", "hidden session listed as [1]")
  H.assert_contains(ptxt, "Copilot", "hidden Copilot session listed")
  H.assert_contains(ptxt, "[t] New Shell", "new shell option listed")
  -- Press 1 to open hidden s2 in vertical split
  vim.api.nvim_feedkeys("1", "x", false)
  H.assert_eq(#spaces.main_windows(sp.tabpage), 2, "split picker opened s2 in vertical split")
  H.assert_true(spaces.find_win_with_buf(sp.tabpage, s1.bufnr) ~= nil, "s1 still visible")
  H.assert_true(spaces.find_win_with_buf(sp.tabpage, s2.bufnr) ~= nil, "s2 visible in new split")

  -- Zoom / Unzoom preserves layout across snapshot_layout while zoomed
  local w_s1 = spaces.find_win_with_buf(sp.tabpage, s1.bufnr)
  H.assert_true(actions.toggle_zoom(w_s1), "zoom succeeded")
  H.assert_true(spaces.is_zoomed(sp), "space marked zoomed")
  H.assert_eq(#spaces.main_windows(sp.tabpage), 1, "only zoomed pane visible")
  local snap = spaces.snapshot_layout(sp)
  H.assert_eq(snap.type, "row", "snapshot_layout while zoomed preserved pre-zoom row layout")
  H.assert_true(actions.toggle_zoom(w_s1), "unzoom succeeded")
  H.assert_false(spaces.is_zoomed(sp), "space no longer zoomed")
  H.assert_eq(#spaces.main_windows(sp.tabpage), 2, "unzoom restored both splits")

  -- Close extra pane keeps session alive in background
  local w_s2 = spaces.find_win_with_buf(sp.tabpage, s2.bufnr)
  H.assert_true(actions.close_pane(w_s2), "close extra pane succeeded")
  H.assert_eq(#spaces.main_windows(sp.tabpage), 1, "one pane remains")
  H.assert_true(vim.api.nvim_buf_is_valid(s2.bufnr) and s2.status ~= "stopped", "closed pane session stayed alive")

  -- Closing lone pane hides session with scratch buffer while keeping sidebar intact
  local lone_win = spaces.main_windows(sp.tabpage)[1]
  H.assert_true(actions.close_pane(lone_win), "close lone pane succeeded")
  H.assert_eq(#spaces.main_windows(sp.tabpage), 1, "main pane kept open")
  H.assert_true(sidebar.find_win_in_tab(sp.tabpage) ~= nil, "sidebar remained open")
  H.assert_true(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(lone_win)) == "", "replaced with empty scratch")
  H.assert_true(vim.api.nvim_buf_is_valid(s1.bufnr) and s1.status ~= "stopped", "s1 stayed alive")

  -- Toggle right-click passthrough and verify sidebar session context menu exposes Intercept right-clicks
  H.assert_true(actions.toggle_right_click_passthrough(s1.bufnr), "passthrough enabled")
  H.assert_true(vim.b[s1.bufnr].womni_right_click_passthrough, "buffer flag set")
  menu.open_context({ kind = "session", id = s1.id })
  local ctx_txt = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
  H.assert_contains(ctx_txt, "[v] Open in vertical split", "sidebar context menu has vsplit")
  H.assert_contains(ctx_txt, "[s] Open in horizontal split", "sidebar context menu has hsplit")
  H.assert_contains(ctx_txt, "[m] Intercept right-clicks", "sidebar context menu can turn passthrough back off")
  menu.close()
  H.assert_false(actions.toggle_right_click_passthrough(s1.bufnr), "passthrough disabled")
end)

H.test("session buffer maps Normal-mode paging keys and tmux.sync_config reloads on change", function()
  local env6 = H.new_temp_env()
  local ctx6 = H.setup_fresh_womni(env6)
  local sp = spaces.create_space("scroll-sp", env6.space_a)
  local sess = terminal.start_session({ space = sp, provider = "shell" })
  local maps = vim.api.nvim_buf_get_keymap(sess.bufnr, "n")
  local seen = {}
  for _, m in ipairs(maps) do
    seen[m.lhs] = true
  end
  H.assert_true(seen["<PageUp>"], "PageUp mapped in Normal mode")
  H.assert_true(seen["<PageDown>"], "PageDown mapped in Normal mode")
  H.assert_true(seen["<S-PageUp>"], "S-PageUp mapped in Normal mode")
  H.assert_true(seen["<S-PageDown>"], "S-PageDown mapped in Normal mode")

  -- Mutate tmux.conf on disk and verify sync_config triggers source-file
  local conf_path = require("womni.config").tmux_conf_path()
  require("womni.util").atomic_write_file(conf_path, "# stale conf\n")
  local before_cmds = #ctx6.mock_server.commands
  local ok_path, sync_err = tmux.sync_config()
  H.assert_true(ok_path ~= nil, sync_err)
  local saw_source = false
  for i = before_cmds + 1, #ctx6.mock_server.commands do
    for _, a in ipairs(ctx6.mock_server.commands[i]) do
      if a == "source-file" then
        saw_source = true
        break
      end
    end
  end
  H.assert_true(saw_source, "sync_config issued source-file after tmux.conf changed")
end)

H.test("splash screen shows in empty Spaces, yields to sessions, returns on close_pane, and focus_sidebar skips auto-review", function()
  local env7 = H.new_temp_env()
  local ctx7 = H.setup_fresh_womni(env7)
  local review = require("womni.review")
  local sp = spaces.create_space("splash-sp", env7.space_a)
  local mains = spaces.main_windows(sp.tabpage)
  H.assert_eq(#mains, 1, "one main pane")
  local sbuf = vim.api.nvim_win_get_buf(mains[1])
  H.assert_eq(vim.bo[sbuf].filetype, "womni_splash", "empty Space displays splash buffer")
  local txt = table.concat(vim.api.nvim_buf_get_lines(sbuf, 0, -1, false), "\n")
  H.assert_contains(txt, "██╗", "ASCII art logo rendered")
  H.assert_contains(txt, "splash-sp", "active Space name shown")
  H.assert_contains(txt, "[c] Codex", "Codex shortcut shown")
  H.assert_contains(txt, "[p] Copilot", "Copilot shortcut shown")
  H.assert_contains(txt, "[a] agy", "agy shortcut shown")
  H.assert_contains(txt, "[t] Shell", "Shell shortcut shown")

  -- Starting a session replaces splash in place without extra split and restores normal window opts
  local sess = terminal.start_session({ space = sp, provider = "shell" })
  H.assert_eq(#spaces.main_windows(sp.tabpage), 1, "session replaced splash without splitting")
  H.assert_eq(vim.api.nvim_get_current_buf(), sess.bufnr, "session buffer active")
  H.assert_false(vim.wo[mains[1]].winfixwidth, "winfixwidth false after replacing splash")

  -- Closing lone main pane shows splash again while keeping session alive
  actions.close_pane(mains[1])
  local after_buf = vim.api.nvim_win_get_buf(mains[1])
  H.assert_eq(vim.bo[after_buf].filetype, "womni_splash", "closing lone pane restores splash")
  H.assert_true(vim.api.nvim_buf_is_valid(sess.bufnr) and sess.status ~= "stopped", "session stayed alive")

  -- focus_sidebar skips auto-review and does NOT open the floating welcome popup
  local env8 = H.new_temp_env()
  local ctx8 = H.setup_fresh_womni(env8)
  local splash = require("womni.splash")
  local sp_r = spaces.create_space("rev-sp", env8.space_a)
  local detached = terminal.start_session({ space = sp_r, provider = "shell" })
  detached.bufnr = nil
  detached.job_id = nil
  store.state.audit_done = false
  H.assert_true(ctx8.mock_server.sessions[detached.tmux_session] ~= nil, "detached session live in tmux")
  actions.focus_sidebar()
  H.assert_true(sidebar.is_open(), "sidebar opened")
  H.assert_false(review.is_open(), "Review Sessions popup did NOT auto-open")
  H.assert_false(splash.is_popup_open(), "focus_sidebar does not auto-open welcome popup")
  H.assert_true(sidebar.is_sidebar_win(vim.api.nvim_get_current_win()), "focus stays on sidebar")
  -- :WomniSplash / open_splash opens popup on demand anytime
  actions.open_splash()
  H.assert_true(splash.is_popup_open(), "open_splash shows popup on demand")
  local ptxt = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
  H.assert_contains(ptxt, "██╗", "welcome popup contains WOMNI ASCII art")
  H.assert_contains(ptxt, "Dismiss", "welcome popup shows dismiss hint")
  -- Press <Esc> to dismiss immediately
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
  H.assert_false(splash.is_popup_open(), "Esc dismissed welcome popup")
  -- Space also dismisses on-demand popup
  actions.open_splash()
  H.assert_true(splash.is_popup_open(), "open_splash shows popup again on demand")
  vim.api.nvim_feedkeys(" ", "x", false)
  H.assert_false(splash.is_popup_open(), "Space dismissed welcome popup")
end)

H.test("hook-status check surfaces [H] Setup hooks on splash/popup only for installed outdated CLIs and clears after setup", function()
  local env9 = H.new_temp_env()
  H.setup_fresh_womni(env9)
  local hooks = require("womni.hooks")
  local splash = require("womni.splash")
  local util = require("womni.util")

  local orig_exec = util.is_executable
  util.is_executable = function(bin)
    return bin == "copilot"
  end

  local ok_test, err_test = pcall(function()
    H.assert_false(hooks.is_provider_installed("copilot"), "copilot hooks initially missing")
    H.assert_eq(table.concat(hooks.outdated_installed(), ","), "copilot", "only installed outdated CLI reported")

    -- Inline splash shows warning banner
    local sp = spaces.create_space("hook-sp", env9.space_a)
    local mains = spaces.main_windows(sp.tabpage)
    local sbuf = vim.api.nvim_win_get_buf(mains[1])
    local inline_txt = table.concat(vim.api.nvim_buf_get_lines(sbuf, 0, -1, false), "\n")
    H.assert_contains(inline_txt, "Hooks need setup (copilot)", "inline splash warns about copilot")
    H.assert_contains(inline_txt, "[H] Setup hooks", "inline splash shows [H] shortcut")

    -- Welcome popup shows warning banner and [H] installs hooks and clears warning
    actions.open_splash()
    local ptxt = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
    H.assert_contains(ptxt, "Hooks need setup (copilot)", "popup warns about copilot")
    vim.api.nvim_feedkeys("H", "x", false)
    H.assert_true(hooks.is_provider_installed("copilot"), "[H] installed copilot hooks")
    H.assert_eq(#hooks.outdated_installed(), 0, "no outdated installed CLIs remain")

    local after_txt = table.concat(vim.api.nvim_buf_get_lines(sbuf, 0, -1, false), "\n")
    H.assert_not_contains(after_txt, "Hooks need setup", "warning cleared after setup")
  end)

  util.is_executable = orig_exec
  if not ok_test then
    error(err_test, 0)
  end
end)

H.test("git branch/status badge, worktree create/group/open/delete, and fuzzy Goto picker", function()
  local env10 = H.new_temp_env()
  H.setup_fresh_womni(env10)
  local git = require("womni.git")
  local util = require("womni.util")

  -- Initialize a real temporary git repository in env10.space_a
  local function g(cmd)
    local r = vim.system(cmd, { text = true }):wait()
    H.assert_eq(r.code, 0, table.concat(cmd, " ") .. " failed: " .. tostring(r.stderr))
    return r
  end
  g({ "git", "-C", env10.space_a, "init", "-b", "main" })
  g({ "git", "-C", env10.space_a, "config", "user.name", "Test" })
  g({ "git", "-C", env10.space_a, "config", "user.email", "test@example.com" })
  util.atomic_write_file(vim.fs.joinpath(env10.space_a, "README.md"), "hello\n")
  g({ "git", "-C", env10.space_a, "add", "README.md" })
  g({ "git", "-C", env10.space_a, "commit", "-m", "init" })

  -- Mark dirty and verify parse_status_v2 + format_badge + async refresh
  local parsed = git.parse_status_v2("# branch.head feat/test\n# branch.ab +2 -1\n1 .M N... 100644 100644 100644 a b file.lua\n")
  H.assert_eq(git.format_badge(parsed), "(feat/test ↑2 ↓1 *)", "formatted git badge with ahead/behind/dirty")

  util.atomic_write_file(vim.fs.joinpath(env10.space_a, "dirty.txt"), "x\n")
  local sp = spaces.create_space("repo", env10.space_a)
  local refreshed = false
  git.refresh_async(sp.dir, { force = true }, function() refreshed = true end)
  H.assert_true(vim.wait(3000, function() return refreshed end, 20), "async git status completed")
  local st = git.get_status(sp.dir)
  H.assert_true(st ~= nil and st.is_repo and st.branch == "main" and st.dirty, "dirty main branch detected")

  -- Create real git worktree as a grouped child Space
  local wt_sp, wt_err = actions.new_worktree(sp.id, "feat/wt")
  H.assert_true(wt_sp ~= nil, "new_worktree succeeded: " .. tostring(wt_err))
  H.assert_true(wt_sp.is_worktree and wt_sp.parent_space_id == sp.id, "child worktree metadata set")
  H.assert_true(git.branch_exists(sp.dir, "feat/wt"), "git branch created")

  -- Sidebar Spaces view shows git badge on parent and grouped child row with └
  store.state.sidebar_view = "spaces"
  sidebar.open()
  sidebar.render()
  local sb_txt = table.concat(vim.api.nvim_buf_get_lines(sidebar.get_bufnr(), 0, -1, false), "\n")
  H.assert_contains(sb_txt, "repo (main *)", "parent Space shows git branch + dirty badge")
  H.assert_contains(sb_txt, "└ ▾ feat-wt", "child worktree grouped under parent with └")

  -- Space right-click context menu exposes worktree options on git Spaces
  menu.open_context({ kind = "space", id = wt_sp.id })
  local wctx = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
  H.assert_contains(wctx, "[w] New worktree...", "git Space menu shows New worktree")
  H.assert_contains(wctx, "[W] Open worktree...", "git Space menu shows Open worktree")
  H.assert_contains(wctx, "[K] Delete worktree checkout...", "worktree Space menu shows Delete worktree checkout")
  menu.close()

  -- Fuzzy Goto picker orders needs_you first and jumps to chosen session/Space
  local s_idle = terminal.start_session({ space = sp, provider = "codex" })
  local s_need = terminal.start_session({ space = wt_sp, provider = "copilot" })
  s_idle.status = "idle"
  s_need.status = "needs_you"
  s_need.needs_you_reason = "approve bash"
  local seen_items = nil
  local orig_select = vim.ui.select
  vim.ui.select = function(items, _opts, cb)
    seen_items = items
    cb(items[1])
  end
  H.assert_true(actions.goto_picker(), "goto_picker opened")
  vim.ui.select = orig_select
  H.assert_true(seen_items ~= nil and #seen_items >= 4, "goto listed sessions and Spaces")
  H.assert_eq(seen_items[1].kind, "session", "first goto item is a session")
  H.assert_eq(seen_items[1].id, s_need.id, "needs_you session sorted first")
  H.assert_eq(vim.api.nvim_get_current_buf(), s_need.bufnr, "goto jumped to selected session")

  -- Deleting worktree checkout removes directory and Space while preserving git branch
  local wt_dir = wt_sp.dir
  H.assert_true(actions.delete_worktree_checkout(wt_sp.id, { force = true }), "delete_worktree_checkout succeeded")
  H.assert_eq(store.get_space(wt_sp.id), nil, "worktree Space removed")
  H.assert_false(util.dir_exists(wt_dir), "worktree directory removed")
  H.assert_true(git.branch_exists(sp.dir, "feat/wt"), "git branch preserved after deleting checkout")
end)

H.test("wave 1 windowing: vim.wo[win][0] preserves global options, splash restores sync, and lazy activation gates casual nvim", function()
  local env_w1 = H.new_temp_env()
  local womni = require("womni")
  local splash = require("womni.splash")
  H.setup_fresh_womni(env_w1)
  womni.reset_activated()

  -- Global options must remain untouched after opening sidebar and splash
  vim.go.number = true
  vim.go.relativenumber = true
  vim.go.signcolumn = "yes"
  vim.go.foldcolumn = "1"
  vim.go.statuscolumn = "%l "
  vim.go.winfixwidth = false
  local orig_fillchars = vim.go.fillchars
  local orig_statusline = vim.go.statusline
  local orig_winbar = vim.go.winbar
  sidebar.open()
  local sb_win = sidebar.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  H.assert_eq(vim.wo[sb_win][0].fillchars, "eob: ", "sidebar hides eob tildes")
  H.assert_eq(vim.wo[sb_win][0].statusline, " ", "sidebar uses blank statusline")
  H.assert_eq(vim.wo[sb_win][0].winbar, "", "sidebar clears winbar")
  local sbuf = splash.create_buf()
  local sp_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(sp_win, sbuf)
  splash.apply_win_opts(sp_win)
  H.assert_eq(vim.go.number, true, "global number preserved")
  H.assert_eq(vim.go.relativenumber, true, "global relativenumber preserved")
  H.assert_eq(vim.go.signcolumn, "yes", "global signcolumn preserved")
  H.assert_eq(vim.go.foldcolumn, "1", "global foldcolumn preserved")
  H.assert_eq(vim.go.statuscolumn, "%l ", "global statuscolumn preserved")
  H.assert_eq(vim.go.winfixwidth, false, "global winfixwidth preserved")
  H.assert_eq(vim.go.fillchars, orig_fillchars, "global fillchars preserved")
  H.assert_eq(vim.go.statusline, orig_statusline, "global statusline preserved")
  H.assert_eq(vim.go.winbar, orig_winbar, "global winbar preserved")
  H.assert_eq(vim.wo[sp_win][0].number, false, "splash window local number is false")
  H.assert_eq(vim.wo[sp_win][0].fillchars, "eob: ", "splash window hides eob tildes")
  H.assert_eq(vim.wo[sp_win][0].statusline, " ", "splash window uses blank statusline")
  H.assert_eq(vim.wo[sp_win][0].winbar, "", "splash window clears winbar")

  -- Leaving splash restores local opts synchronously (before next BufWinEnter/TermOpen)
  local new_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(sp_win, new_buf)
  H.assert_eq(vim.wo[sp_win][0].number, true, "splash restored local number synchronously")
  H.assert_eq(vim.wo[sp_win][0].signcolumn, "yes", "splash restored local signcolumn synchronously")
  H.assert_eq(vim.wo[sp_win][0].statuscolumn, "%l ", "splash restored local statuscolumn synchronously")
  H.assert_eq(vim.wo[sp_win][0].fillchars, orig_fillchars, "splash restored local fillchars synchronously")
  H.assert_eq(vim.wo[sp_win].statusline, orig_statusline, "splash restored effective statusline synchronously")
  H.assert_eq(vim.wo[sp_win].winbar, orig_winbar, "splash restored effective winbar synchronously")
  sidebar.close()

  -- Casual nvim (unactivated) does not create/write state.json on VimLeavePre or hijack titlestring
  local env_casual = H.new_temp_env()
  H.setup_fresh_womni(env_casual)
  womni.reset_activated()
  local state_path = require("womni.config").store_path()
  local orig_ts = vim.o.titlestring
  vim.api.nvim_exec_autocmds("FocusGained", { group = "womni" })
  vim.api.nvim_exec_autocmds("VimLeavePre", { group = "womni" })
  H.assert_false(require("womni.util").file_exists(state_path), "casual VimLeavePre does not create state.json")
  H.assert_eq(vim.o.titlestring, orig_ts, "casual FocusGained does not overwrite titlestring")
end)

H.test("wave 3 UI & perf: worktree cycles, working_since age, zoom preserves scratch buffer, dashboard splash, resize hitboxes", function()
  local env_w3 = H.new_temp_env()
  local ctx_w3 = H.setup_fresh_womni(env_w3)

  -- 1. Dashboard tab reused for new Space is replaced with splash
  local dash_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[dash_buf].buftype = "nofile"
  vim.bo[dash_buf].filetype = "snacks_dashboard"
  vim.api.nvim_win_set_buf(vim.api.nvim_get_current_win(), dash_buf)
  local sp_dash = spaces.create_space("dash-sp", env_w3.space_a)
  local mains_d = spaces.main_windows(sp_dash.tabpage)
  H.assert_eq(vim.bo[vim.api.nvim_win_get_buf(mains_d[1])].filetype, "womni_splash", "dashboard replaced with womni splash")

  -- 2. Worktree depth-2 & parent cycle Spaces are all rendered without dropping
  local sp_c1 = spaces.create_space("wt-d1", env_w3.space_a, { parent_space_id = sp_dash.id, is_worktree = true })
  local sp_c2 = spaces.create_space("wt-d2", env_w3.space_b, { parent_space_id = sp_c1.id, is_worktree = true })
  local cyc_a = spaces.create_space("cyc-a", env_w3.space_a)
  local cyc_b = spaces.create_space("cyc-b", env_w3.space_b, { parent_space_id = cyc_a.id })
  cyc_a.parent_space_id = cyc_b.id
  store.state.sidebar_view = "spaces"
  sidebar.open()
  sidebar.render()
  local sb_txt = table.concat(vim.api.nvim_buf_get_lines(sidebar.get_bufnr(), 0, -1, false), "\n")
  H.assert_contains(sb_txt, "wt-d2", "depth-2 worktree rendered")
  H.assert_contains(sb_txt, "cyc-a", "cyclic Space A rendered")
  H.assert_contains(sb_txt, "cyc-b", "cyclic Space B rendered")
  cyc_a.parent_space_id = nil

  -- 3. Agents view displays working_since age instead of constantly updated_at (<1m)
  local s_wrk = terminal.start_session({ space = sp_dash, provider = "codex" })
  s_wrk.status = "working"
  s_wrk.working_since = 1700000000 - 300 -- 5m ago
  s_wrk.updated_at = 1700000000 - 5 -- 5s ago
  store.state.sidebar_view = "agents"
  sidebar.render()
  local sbuf = sidebar.get_bufnr()
  local exts = vim.api.nvim_buf_get_extmarks(sbuf, -1, 0, -1, { details = true })
  local found_5m = false
  for _, e in ipairs(exts) do
    local vt = e[4] and e[4].virt_text and e[4].virt_text[1] and e[4].virt_text[1][1] or ""
    if vt:find("5m", 1, true) then
      found_5m = true
      break
    end
  end
  H.assert_true(found_5m, "working agent displays working_since age (5m)")

  -- 4. on_win_resized updates row_meta add_cols hitboxes
  local sb_win = sidebar.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  store.state.sidebar_view = "spaces"
  sidebar.render()
  vim.api.nvim_win_set_width(sb_win, 44)
  sidebar.on_win_resized()
  local snap = sidebar.row_meta_snapshot()
  local sp_row = nil
  for _, m in ipairs(snap) do
    if m.kind == "space" and m.id == sp_dash.id then
      sp_row = m
      break
    end
  end
  H.assert_true(sp_row ~= nil and sp_row.add_cols[2] == 44, "on_win_resized re-rendered add_cols for new width")

  -- 5. Zoom/unzoom preserves sibling non-file [No Name] buffer without destroying it
  spaces.switch_space(sp_dash.id)
  vim.cmd("rightbelow vsplit")
  local sib_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(sib_buf, 0, -1, false, { "KEEP ME SAFE" })
  local sib_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(sib_win, sib_buf)
  local ok_z = spaces.toggle_zoom(sp_dash, sib_win)
  H.assert_true(ok_z, "zoom succeeded")
  local ok_u = spaces.toggle_zoom(sp_dash)
  H.assert_true(ok_u, "unzoom succeeded")
  H.assert_true(vim.api.nvim_buf_is_valid(sib_buf), "sibling scratch buffer survived unzoom")
  H.assert_eq(vim.api.nvim_buf_get_lines(sib_buf, 0, 1, false)[1], "KEEP ME SAFE", "sibling scratch content preserved")
  sidebar.close()

  -- 6. Restored file pane has buflisted == true
  local test_file = vim.fs.joinpath(env_w3.space_a, "listed.txt")
  require("womni.util").atomic_write_file(test_file, "hello\n")
  sp_c2.layout = { type = "leaf", pane = { kind = "file", path = test_file } }
  spaces.ensure_tabpage(sp_c2)
  spaces.restore_layout(sp_c2)
  local m2 = spaces.main_windows(sp_c2.tabpage)
  H.assert_true(vim.bo[vim.api.nvim_win_get_buf(m2[1])].buflisted, "restored file pane is buflisted")

  -- 7. Narrow terminal clamps floating menu dimensions safely
  local orig_cols = vim.o.columns
  vim.o.columns = 20
  local mwin = menu.open_new_session(sp_dash.id)
  H.assert_true(mwin ~= nil and vim.api.nvim_win_get_width(mwin) <= 18, "narrow terminal clamps action menu width")
  menu.close()
  vim.o.columns = orig_cols
  local _ = ctx_w3
end)

H.test("sidebar defaults to Spaces, persists view over default_view, toggles via header click, and handles all right-clicks", function()
  local config = require("womni.config")
  local womni = require("womni")
  H.assert_eq(config.defaults().default_view, "spaces", "default_view defaults to spaces")

  local env_sv = H.new_temp_env()
  H.setup_fresh_womni(env_sv)
  local sp = spaces.create_space("my-repo", env_sv.space_a)
  local s1 = terminal.start_session({ space = sp, provider = "agy" })
  s1.status = "unknown"
  store.state.sidebar_view = "spaces"
  H.assert_true(store.save())

  -- Re-loading persisted state with default_view = "agents" must keep saved "spaces"
  store.reset()
  womni.setup({ state_dir = env_sv.state_dir, default_view = "agents" })
  H.assert_eq(store.state.sidebar_view, "spaces", "persisted sidebar_view wins over default_view")

  sidebar.open()
  sidebar.render()
  local sb_win = sidebar.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  local buf = sidebar.get_bufnr()
  local snap = sidebar.row_meta_snapshot()
  H.assert_eq(snap[1].kind, "brand", "row 1 is brand header")
  H.assert_eq(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1], "◈ womni", "brand text rendered")
  H.assert_eq(snap[2].kind, "divider", "row 2 is brand divider")
  local hdr_row, hdr
  for idx, m in ipairs(snap) do
    if m.kind == "header" then
      hdr_row, hdr = idx, m
      break
    end
  end
  H.assert_true(hdr ~= nil and hdr_row == 3, "row 3 is Spaces header")
  H.assert_true(hdr.switch_cols ~= nil, "Spaces header exposes switch_cols")
  H.assert_true(sidebar.has_clickable_row(hdr_row, hdr.switch_cols[1]), "header view toggle is clickable")

  -- Clicking brand row opens main menu; right-side shows only « when quiet (no <M-a> clutter)
  local ns = vim.api.nvim_create_namespace("womni_sidebar")
  local function first_virt_text(row0)
    local ems = vim.api.nvim_buf_get_extmarks(buf, ns, { row0, 0 }, { row0, -1 }, { details = true })
    for _, em in ipairs(ems) do
      if em[4] and em[4].virt_text and em[4].virt_text[1] then
        return em[4].virt_text[1]
      end
    end
    return nil
  end
  local brand_vt = first_virt_text(0)
  H.assert_true(brand_vt ~= nil and brand_vt[1] == "«", "brand row shows only « when quiet")
  H.assert_true(sidebar.has_clickable_row(1), "brand row is clickable")
  H.assert_true(sidebar.activate_line(sb_win, 1), "clicked brand row")
  H.assert_true(menu.is_open(), "brand row opened main menu")
  menu.close()

  -- When an agent needs attention, brand row flips to attention badge
  local reloaded_s1 = store.get_session(s1.id)
  H.assert_true(reloaded_s1 ~= nil, "reloaded session exists")
  reloaded_s1.status = "needs_you"
  sidebar.render()
  local brand_vt_ny = first_virt_text(0)
  H.assert_true(brand_vt_ny ~= nil and brand_vt_ny[1]:find("! 1", 1, true) ~= nil, "brand row shows ! 1 when needs_you")
  H.assert_eq(brand_vt_ny[2], "WomniNeedsYou", "brand badge highlighted WomniNeedsYou")
  reloaded_s1.status = "unknown"
  sidebar.render()

  -- Clicking "Agents" in header toggles to Agents view (brand bar still present)
  H.assert_true(sidebar.activate_line(sb_win, hdr_row, hdr.switch_cols[1]), "clicked header toggle")
  H.assert_eq(store.state.sidebar_view, "agents", "switched to agents view")
  H.assert_eq(sidebar.row_meta_snapshot()[1].kind, "brand", "brand bar present in agents view")

  -- Right-clicking status group row (e.g. Unknown 1) opens Womni Sidebar menu instead of leaking
  local grp_row = nil
  for idx, m in ipairs(sidebar.row_meta_snapshot()) do
    if m.kind == "status_group" then
      grp_row = idx
      break
    end
  end
  H.assert_true(grp_row ~= nil, "status_group row present in agents view")
  H.assert_true(sidebar.has_right_clickable_row(grp_row), "status_group is right-clickable")
  H.assert_true(sidebar.right_click_line(sb_win, grp_row), "right_click_line handled status_group")
  local mtxt = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
  H.assert_contains(mtxt, "Switch to Spaces view", "sidebar menu offers view switch")
  H.assert_contains(mtxt, "New space", "sidebar menu offers new space")
  H.assert_contains(mtxt, "Collapse group", "group right-click offers collapse")
  menu.close()

  -- Right-clicking blank line below rows also opens Sidebar menu
  H.assert_true(sidebar.right_click_line(sb_win, 99), "blank area right-click handled")
  local btxt = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
  H.assert_contains(btxt, "Switch to Spaces view", "blank right-click opens sidebar menu")
  menu.close()

  -- Clicking "Spaces" in Agents header switches back to Spaces
  local hdr_a_row, hdr_a
  for idx, m in ipairs(sidebar.row_meta_snapshot()) do
    if m.kind == "header" then
      hdr_a_row, hdr_a = idx, m
      break
    end
  end
  H.assert_true(hdr_a ~= nil, "Agents header found")
  H.assert_true(sidebar.activate_line(sb_win, hdr_a_row, hdr_a.switch_cols[1]), "clicked Agents->Spaces toggle")
  H.assert_eq(store.state.sidebar_view, "spaces", "switched back to spaces view")
  sidebar.close()
end)

H.test("combined Spaces-top and bottom-anchored Agents sidebar layout, collapse, persistence, and activation", function()
  local womni = require("womni")
  local env_cb = H.new_temp_env()
  H.setup_fresh_womni(env_cb)
  store.state.sidebar_view = "spaces"
  sidebar.open()
  sidebar.render()

  -- 1. Empty state (0 Spaces, 0 Agents) auto-collapses bottom Agents 0 to a single footer line
  local sb_win = sidebar.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  local buf = sidebar.get_bufnr()
  local empty_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local empty_txt = table.concat(empty_lines, "\n")
  H.assert_contains(empty_txt, "[+] New space", "0-space prompt rendered")
  H.assert_contains(empty_txt, "▸ Agents 0", "bottom Agents 0 auto-collapsed to 1-line footer")
  H.assert_not_contains(empty_txt, "No active agents", "empty agents slab omitted when auto-collapsed")
  H.assert_contains(empty_lines[#empty_lines], "▸ Agents 0", "collapsed empty Agents footer pinned at very bottom")

  -- 2. Spaces at top, horizontal divider, live Agents at bottom (excluding Shell)
  local sp = spaces.create_space("my-repo", env_cb.space_a)
  local s_shell = terminal.start_session({ space = sp, provider = "shell" })
  local s_agy = terminal.start_session({ space = sp, provider = "agy" })
  s_agy.status = "needs_you"
  s_agy.needs_you_since = 1700000001
  sidebar.render()

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local snap = sidebar.row_meta_snapshot()
  local sp_row, div_row, sec_row, top_sess_row, bot_sess_row
  for idx, m in ipairs(snap) do
    if m.kind == "space" and m.id == sp.id then sp_row = idx end
    if m.kind == "divider" then div_row = idx end
    if m.kind == "agents_section" then sec_row = idx end
    if m.kind == "session" and m.id == s_agy.id then
      if m.key == "session:" .. s_agy.id then
        top_sess_row = idx
      elseif m.key == "agent_pane:session:" .. s_agy.id then
        bot_sess_row = idx
      end
    end
  end
  H.assert_true(sp_row ~= nil and div_row ~= nil and sec_row ~= nil, "space, divider, and agents_section rows exist")
  H.assert_true(sp_row < div_row and div_row < sec_row, "Spaces above divider, Agents below divider")
  H.assert_contains(lines[div_row], "────", "horizontal divider line rendered")
  H.assert_contains(lines[sec_row], "Agents 1", "Agents count excludes Shell")
  H.assert_true(top_sess_row ~= nil and bot_sess_row ~= nil, "distinct keys for top Space and bottom Agent rows")
  H.assert_true(top_sess_row < div_row and bot_sess_row > sec_row, "agent row positioned below agents_section")
  H.assert_true(s_shell ~= nil, "shell session exists")

  -- 3. Bottom Agents section is in lower portion of window and responds to height changes
  local win_h = vim.api.nvim_win_get_height(sb_win)
  H.assert_true(sec_row >= math.floor(win_h * 0.5), "Agents section anchored in lower portion of sidebar")
  if win_h >= 20 then
    vim.api.nvim_win_set_height(sb_win, win_h - 4)
    sidebar.on_win_resized()
    local sec_row_short
    for idx, m in ipairs(sidebar.row_meta_snapshot()) do
      if m.kind == "agents_section" then sec_row_short = idx end
    end
    H.assert_true(sec_row_short ~= nil and sec_row_short <= sec_row, "on_win_resized re-anchors bottom section on height change")
    vim.api.nvim_win_set_height(sb_win, win_h)
    sidebar.on_win_resized()
  end

  -- 4. Clicking an agent row in the bottom Agents section preserves its own selected_key
  H.assert_true(sidebar.activate_line(sb_win, bot_sess_row), "clicked bottom agent row")
  H.assert_eq(sidebar.selected_key(), "agent_pane:session:" .. s_agy.id, "selected_key uses agent_pane prefix")
  H.assert_eq(vim.api.nvim_win_get_cursor(sb_win)[1], bot_sess_row, "cursor stays on bottom agent row without colliding with top Space row")

  -- 5. Right-clicking agents_section opens Sidebar menu with Collapse option
  H.assert_true(sidebar.right_click_line(sb_win, sec_row), "right_click_line handled agents_section")
  local mtxt = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
  H.assert_contains(mtxt, "Collapse Agents section", "menu offers collapsing Agents section")
  menu.close()

  -- 6. Clicking agents_section collapses/expands it, pins collapsed header to bottom, and persists
  H.assert_true(sidebar.has_clickable_row(sec_row), "agents_section is clickable")
  H.assert_true(sidebar.activate_line(sb_win, sec_row), "collapsed agents_section via click")
  H.assert_true(store.state.agents_section_collapsed == true, "agents_section_collapsed set")
  local collapsed_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local collapsed_snap = sidebar.row_meta_snapshot()
  local collapsed_sec_row
  local any_bot_agent = false
  for idx, m in ipairs(collapsed_snap) do
    if m.kind == "agents_section" then collapsed_sec_row = idx end
    if m.key == "agent_pane:session:" .. s_agy.id then any_bot_agent = true end
  end
  H.assert_false(any_bot_agent, "agent rows hidden while agents_section collapsed")
  H.assert_true(collapsed_sec_row ~= nil and collapsed_sec_row == #collapsed_lines, "collapsed Agents header pinned at very bottom")
  H.assert_contains(collapsed_lines[collapsed_sec_row], "▸ Agents 1", "collapsed arrow shown")

  H.assert_true(sidebar.right_click_line(sb_win, collapsed_sec_row), "right-click collapsed agents_section")
  local mtxt2 = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
  H.assert_contains(mtxt2, "Expand Agents section", "menu offers expanding Agents section")
  menu.close()

  -- Verify persistence across store.save() / reload
  H.assert_true(store.save())
  store.reset()
  womni.setup({ state_dir = env_cb.state_dir })
  H.assert_true(store.state.agents_section_collapsed == true, "agents_section_collapsed persisted across reload")

  -- Re-open and expand
  sidebar.open()
  sidebar.render()
  sb_win = sidebar.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  local reloaded_sec_row
  for idx, m in ipairs(sidebar.row_meta_snapshot()) do
    if m.kind == "agents_section" then reloaded_sec_row = idx end
  end
  H.assert_true(reloaded_sec_row ~= nil, "agents_section present after reload")
  H.assert_true(sidebar.activate_line(sb_win, reloaded_sec_row), "expanded agents_section via click")
  H.assert_false(store.state.agents_section_collapsed, "agents_section_collapsed cleared")
  sidebar.close()
end)

H.test("fresh agents start in Initial (◌) separately from unverified Unknown (?)", function()
  local env_init = H.new_temp_env()
  H.setup_fresh_womni(env_init)
  local sp = spaces.create_space("app", env_init.space_a)

  local s_shell = terminal.start_session({ space = sp, provider = "shell" })
  local s_agy = terminal.start_session({ space = sp, provider = "agy" })
  local s_codex = terminal.start_session({ space = sp, provider = "codex" })
  local s_unk = terminal.start_session({ space = sp, provider = "codex" })
  s_unk.status = "unknown"

  H.assert_eq(s_shell.status, "idle", "shell still starts in idle")
  H.assert_eq(s_agy.status, "initial", "fresh agy starts in initial")
  H.assert_eq(s_codex.status, "initial", "fresh codex starts in initial")

  local counts = sidebar.space_counts(sp.id)
  H.assert_eq(counts.initial, 2, "space_counts tracks initial")
  H.assert_eq(counts.unknown, 1, "space_counts tracks unknown")

  store.state.sidebar_view = "spaces"
  sidebar.open()
  sidebar.render()
  local buf = sidebar.get_bufnr()
  local joined = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  H.assert_contains(joined, "2 initial", "space summary shows initial count")
  H.assert_contains(joined, "1 unknown", "space summary shows unknown count")
  H.assert_contains(joined, "Initial 2", "Initial group rendered")
  H.assert_contains(joined, "Unknown 1", "Unknown group rendered separately")

  local ns = vim.api.nvim_create_namespace("womni_sidebar")
  local ems = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
  local saw_initial_glyph, saw_unknown_glyph = false, false
  for _, em in ipairs(ems) do
    local vt = em[4] and em[4].virt_text and em[4].virt_text[1] and em[4].virt_text[1][1] or ""
    if vt:find("◌", 1, true) then saw_initial_glyph = true end
    if vt:find("?", 1, true) then saw_unknown_glyph = true end
  end
  H.assert_true(saw_initial_glyph, "Initial glyph ◌ rendered")
  H.assert_true(saw_unknown_glyph, "Unknown glyph ? rendered")

  -- First telemetry transitions initial -> idle / working cleanly
  local providers = require("womni.providers")
  providers.apply_event(s_codex, { event = "SessionStart", run_id = s_codex.run_id, ts = 1700000010 })
  H.assert_eq(s_codex.status, "idle", "Codex SessionStart transitions initial -> idle")
  providers.apply_event(s_agy, { event = "PreInvocation", run_id = s_agy.run_id, ts = 1700000011 })
  H.assert_eq(s_agy.status, "working", "agy PreInvocation transitions initial -> working")

  -- Resume returns agent to initial until telemetry arrives
  terminal.finalize_stopped(s_codex, { exit_code = 0, skip_save = true })
  H.assert_eq(s_codex.status, "stopped", "stopped before resume")
  s_codex.native_id = "codex-resume-id"
  local resumed_ok = terminal.resume_session(s_codex)
  H.assert_true(resumed_ok, "resume succeeded")
  H.assert_eq(s_codex.status, "initial", "resumed agent starts in initial")
  sidebar.close()
end)

H.test("crushed sidebar auto-recovers saved width on resize and after closing temporary split", function()
  local env_cw = H.new_temp_env()
  H.setup_fresh_womni(env_cw)
  local sp = spaces.create_space("cw-repo", env_cw.space_a)
  store.state.sidebar_width = 36
  sidebar.open()
  local sb_win = sidebar.find_win_in_tab(sp.tabpage)
  local expected = math.min(36, math.max(12, vim.o.columns - 15))
  H.assert_eq(vim.api.nvim_win_get_width(sb_win), expected, "initial sidebar width matches saved width")

  -- 1. Intentional user resize (>= 16) updates store.state.sidebar_width
  vim.api.nvim_win_set_width(sb_win, 42)
  sidebar.on_win_resized()
  H.assert_eq(store.state.sidebar_width, 42, "intentional resize updates saved width")
  store.state.sidebar_width = 36
  vim.api.nvim_win_set_width(sb_win, expected)

  -- 2. Crushing sidebar to 1 column and firing on_win_resized restores width without clobbering saved width
  vim.api.nvim_win_set_width(sb_win, 1)
  H.assert_eq(vim.api.nvim_win_get_width(sb_win), 1, "sidebar crushed to 1 col")
  sidebar.on_win_resized()
  H.assert_eq(vim.api.nvim_win_get_width(sb_win), expected, "sidebar auto-recovered from 1 col")
  H.assert_eq(store.state.sidebar_width, 36, "saved sidebar_width not overwritten by crushed width")
  H.assert_true(vim.wo[sb_win][0].winfixwidth, "winfixwidth re-asserted")

  -- 3. Opening a temporary split (e.g. git commit), crushing sidebar, and closing split restores width
  local main_win = spaces.main_windows(sp.tabpage)[1]
  vim.api.nvim_set_current_win(main_win)
  vim.cmd("rightbelow vsplit")
  local tmp_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_width(sb_win, 2)
  vim.api.nvim_win_close(tmp_win, true)
  H.assert_true(vim.wait(500, function()
    return vim.api.nvim_win_is_valid(sb_win) and vim.api.nvim_win_get_width(sb_win) == expected
  end, 10), "WinClosed scheduled recovery restored sidebar width")
  sidebar.close()
end)

H.test("compact 4-column icon rail toggles via brand «/», shows Spaces+Agents+alert pill, recovers width, and persists", function()
  local womni = require("womni")
  local env_cr = H.new_temp_env()
  H.setup_fresh_womni(env_cr)
  local sp1 = spaces.create_space("alpha", env_cr.space_a)
  local sp2 = spaces.create_space("beta", env_cr.space_b)
  local s_need = terminal.start_session({ space = sp1, provider = "agy" })
  local s_idle = terminal.start_session({ space = sp2, provider = "claude" })
  s_need.status = "needs_you"
  s_need.needs_you_since = 1700000001
  s_idle.status = "idle"
  store.state.sidebar_width = 36
  store.state.sidebar_compact = false
  spaces.switch_space(sp2.id)
  sidebar.open()
  sidebar.render()

  local sb_win = sidebar.find_win_in_tab(sp2.tabpage)
  local buf = sidebar.get_bufnr()
  local brand_meta = sidebar.row_meta_snapshot()[1]
  H.assert_true(brand_meta.kind == "brand" and brand_meta.compact_cols ~= nil, "brand exposes compact_cols")

  -- Clicking col 1 on expanded brand bar still opens main menu
  H.assert_true(sidebar.activate_line(sb_win, 1, 1), "clicked expanded brand col 1")
  H.assert_true(menu.is_open(), "col 1 opened main menu")
  menu.close()

  -- Clicking « on brand bar minifies to 4-column compact rail
  H.assert_true(sidebar.activate_line(sb_win, 1, brand_meta.compact_cols[1]), "clicked « to minify")
  H.assert_true(store.state.sidebar_compact == true, "sidebar_compact enabled")
  H.assert_eq(vim.api.nvim_win_get_width(sb_win), 4, "compact rail width is 4")

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local snap = sidebar.row_meta_snapshot()
  H.assert_eq(lines[1], "◈ »", "expand toggle » pinned at top row matching «")
  H.assert_eq(snap[1].kind, "compact_toggle", "row 1 is compact_toggle")
  H.assert_eq(snap[2].kind, "divider", "row 2 is top divider")
  H.assert_eq(lines[3], "1 !", "Space 1 shows number and needs_you glyph")
  H.assert_eq(lines[4], "2 ○", "Space 2 shows number and idle glyph")

  local alert_row, agent_row
  for idx, m in ipairs(snap) do
    if m.kind == "compact_alert" then alert_row = idx end
    if m.kind == "session" and m.id == s_need.id then agent_row = idx end
  end
  H.assert_true(alert_row ~= nil and lines[alert_row] == "!1", "compact alert pill shows !1")
  H.assert_true(agent_row ~= nil and lines[agent_row]:find("!", 1, true) ~= nil, "agent row shows needs_you glyph")

  -- Clicking compact Space 1 row switches Spaces even on col 1
  H.assert_true(sidebar.activate_line(sb_win, 3, 1), "clicked compact Space 1")
  H.assert_eq(store.state.active_space_id, sp1.id, "switched to Space 1")

  -- Clicking !1 alert pill jumps to needs_you session via next_input
  spaces.switch_space(sp2.id)
  sidebar.render()
  local cur_alert_row
  for idx, m in ipairs(sidebar.row_meta_snapshot()) do
    if m.kind == "compact_alert" then cur_alert_row = idx end
  end
  H.assert_true(sidebar.activate_line(sidebar.find_win_in_tab(sp2.tabpage), cur_alert_row), "clicked !1 alert pill")
  H.assert_eq(store.state.active_space_id, sp1.id, "!1 alert pill jumped to Space 1 needing input")

  -- Clicking agent row opens that session
  local active_sb = sidebar.find_win_in_tab(sp1.tabpage)
  local ag_row
  for idx, m in ipairs(sidebar.row_meta_snapshot()) do
    if m.kind == "session" and m.id == s_idle.id then ag_row = idx end
  end
  H.assert_true(ag_row ~= nil and sidebar.activate_line(active_sb, ag_row), "clicked compact agent row")
  H.assert_eq(store.state.active_space_id, sp2.id, "compact agent row switched to owning Space")

  -- Crushing compact rail to 1 col recovers back to 4 cols
  active_sb = sidebar.find_win_in_tab(sp2.tabpage)
  vim.api.nvim_win_set_width(active_sb, 1)
  sidebar.on_win_resized()
  H.assert_eq(vim.api.nvim_win_get_width(active_sb), 4, "crushed compact rail recovered to 4 cols")
  H.assert_true(store.state.sidebar_compact == true, "still in compact mode after recovery")

  -- Persistence across save / reload
  H.assert_true(store.save())
  store.reset()
  womni.setup({ state_dir = env_cr.state_dir })
  H.assert_true(store.state.sidebar_compact == true, "sidebar_compact persisted across reload")
  H.assert_eq(store.state.sidebar_width, 36, "expanded sidebar_width preserved separately")

  -- Re-open in compact mode and expand back via top » button
  sidebar.open()
  active_sb = sidebar.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  H.assert_eq(vim.api.nvim_win_get_width(active_sb), 4, "reopened directly in 4-col compact rail")
  H.assert_eq(sidebar.row_meta_snapshot()[1].kind, "compact_toggle", "top row is compact_toggle after reload")
  H.assert_true(sidebar.activate_line(active_sb, 1), "clicked top » to expand")
  H.assert_false(store.state.sidebar_compact, "sidebar_compact disabled")
  local expected_full = math.min(36, math.max(12, vim.o.columns - 15))
  H.assert_eq(vim.api.nvim_win_get_width(active_sb), expected_full, "expanded back to saved full width")

  -- Simulated mini.animate intermediate frames must NOT abort compact mode or clobber sidebar_width
  local orig_ma = vim.g.minianimate_disable
  vim.g.minianimate_disable = nil
  sidebar.toggle_compact()
  H.assert_true(store.state.sidebar_compact == true, "re-entered compact mode")
  H.assert_true(vim.g.minianimate_disable == true, "mini.animate suppressed during programmatic compact resize")
  vim.api.nvim_win_set_width(active_sb, 16)
  sidebar.on_win_resized()
  H.assert_true(store.state.sidebar_compact == true, "intermediate w=16 frame did not cancel compact mode")
  H.assert_eq(store.state.sidebar_width, 36, "intermediate w=16 frame did not overwrite sidebar_width")
  vim.api.nvim_win_set_width(active_sb, 24)
  sidebar.on_win_resized()
  H.assert_true(store.state.sidebar_compact == true, "intermediate w=24 frame did not cancel compact mode")
  H.assert_eq(store.state.sidebar_width, 36, "intermediate w=24 frame did not overwrite sidebar_width")
  H.assert_true(vim.wait(300, function() return vim.g.minianimate_disable == nil end, 15), "mini.animate_disable restored to nil")

  -- Expanding back ignores intermediate frames and preserves existing minianimate_disable = true
  vim.g.minianimate_disable = true
  sidebar.toggle_compact()
  H.assert_false(store.state.sidebar_compact, "expanded back from compact mode")
  vim.api.nvim_win_set_width(active_sb, 16)
  sidebar.on_win_resized()
  H.assert_eq(store.state.sidebar_width, 36, "expand intermediate w=16 frame did not overwrite sidebar_width")
  H.assert_true(vim.wait(300, function() return vim.g.minianimate_disable == true end, 15), "prior minianimate_disable=true preserved")
  vim.g.minianimate_disable = orig_ma
  sidebar.close()
end)

H.test("new_space and set_space_dir use fast git-aware directory picker with custom-path fallback", function()
  local config = require("womni.config")
  local env_dp = H.new_temp_env()
  H.setup_fresh_womni(env_dp)
  local root = vim.fs.joinpath(env_dp.base, "devroot")
  local repo_a = vim.fs.joinpath(root, "repo-a")
  local repo_a_src = vim.fs.joinpath(repo_a, "src", "deep")
  local group_dir = vim.fs.joinpath(root, "group")
  local repo_b = vim.fs.joinpath(group_dir, "repo-b")
  local node_pkg = vim.fs.joinpath(root, "node_modules", "pkg")
  local hidden_dir = vim.fs.joinpath(root, ".hidden")
  local custom_dir = vim.fs.joinpath(env_dp.base, "custom-proj")
  for _, d in ipairs({ repo_a_src, vim.fs.joinpath(repo_a, ".git"), vim.fs.joinpath(repo_b, ".git"), node_pkg, hidden_dir, custom_dir }) do
    vim.fn.mkdir(d, "p")
  end

  config.setup(vim.tbl_deep_extend("force", config.get(), { space_roots = { root } }))
  local found = actions.discover_space_dirs({ default_dir = env_dp.space_a })
  local by_path = {}
  for _, item in ipairs(found) do
    by_path[item.path] = item
  end
  H.assert_true(by_path[repo_a] ~= nil and by_path[repo_a].is_git, "repo-a discovered as git repo")
  H.assert_true(by_path[repo_b] ~= nil and by_path[repo_b].is_git, "nested group/repo-b discovered as git repo")
  H.assert_true(by_path[vim.fs.joinpath(repo_a, "src")] == nil, "stopped descending inside git repo-a")
  H.assert_true(by_path[repo_a_src] == nil, "deep dir inside git repo excluded")
  H.assert_true(by_path[node_pkg] == nil, "node_modules skipped")
  H.assert_true(by_path[hidden_dir] == nil, "hidden dotdir skipped")

  local orig_select = vim.ui.select
  local orig_input = vim.ui.input
  local ok_t, err_t = pcall(function()
    -- 1. Interactive new_space picks repo-a and pre-fills basename "repo-a"
    local seen_default = nil
    vim.ui.select = function(items, _opts, cb)
      for _, it in ipairs(items) do
        if it.path == repo_a then
          cb(it)
          return
        end
      end
      cb(nil)
    end
    vim.ui.input = function(opts, cb)
      seen_default = opts.default
      cb(opts.default)
    end
    actions.new_space()
    H.assert_eq(seen_default, "repo-a", "Space name pre-filled with basename")
    local sp_a = store.get_space_by_name("repo-a")
    H.assert_true(sp_a ~= nil and sp_a.dir == repo_a, "Space created at picked git repo")

    -- 2. Selecting [Type custom path...] falls back to vim.ui.input
    local input_calls = 0
    vim.ui.select = function(items, _opts, cb)
      cb(items[#items])
    end
    vim.ui.input = function(_opts, cb)
      input_calls = input_calls + 1
      if input_calls == 1 then
        cb(custom_dir)
      else
        cb("my-custom")
      end
    end
    actions.new_space()
    local sp_c = store.get_space_by_name("my-custom")
    H.assert_true(sp_c ~= nil and sp_c.dir == custom_dir, "custom path fallback created Space")

    -- 3. Interactive set_space_dir picks repo-b via vim.ui.select
    vim.ui.select = function(items, _opts, cb)
      for _, it in ipairs(items) do
        if it.path == repo_b then
          cb(it)
          return
        end
      end
      cb(nil)
    end
    actions.set_space_dir(sp_c.id)
    H.assert_eq(sp_c.dir, repo_b, "set_space_dir updated Space directory via picker")
  end)
  vim.ui.select = orig_select
  vim.ui.input = orig_input
  if not ok_t then
    error(err_t, 0)
  end
end)

H.test("review fixes: picker trailing spaces, configured git root, symlink Space labels, and single active Space", function()
  local config = require("womni.config")
  local env_rf = H.new_temp_env()
  H.setup_fresh_womni(env_rf)

  local root = vim.fs.joinpath(env_rf.base, "rfroot")
  local foo = vim.fs.joinpath(root, "foo")
  local foo_space = vim.fs.joinpath(root, "foo ")
  local real_repo = vim.fs.joinpath(root, "zzz-real")
  local alias_repo = vim.fs.joinpath(root, "aaa-alias")
  local git_root = vim.fs.joinpath(env_rf.base, "single-git-root")
  local git_root_sub = vim.fs.joinpath(git_root, "sub")
  for _, d in ipairs({ foo, foo_space, vim.fs.joinpath(real_repo, ".git"), git_root_sub, vim.fs.joinpath(git_root, ".git") }) do
    vim.fn.mkdir(d, "p")
  end
  local ok_link, link_err = vim.uv.fs_symlink(real_repo, alias_repo, { dir = true })
  H.assert_true(ok_link == true, "created symlink alias: " .. tostring(link_err))

  -- 1. Configured Git root is listed itself without descending into subdirs
  config.setup(vim.tbl_deep_extend("force", config.get(), { space_roots = { git_root } }))
  local root_found = actions.discover_space_dirs({ default_dir = env_rf.space_a })
  local root_by_path = {}
  for _, it in ipairs(root_found) do
    root_by_path[it.path] = it
  end
  H.assert_true(root_by_path[git_root] ~= nil and root_by_path[git_root].is_git, "configured git root included as git candidate")
  H.assert_true(root_by_path[git_root_sub] == nil, "did not descend into configured git root")

  -- 2. Symlink alias preserves existing Space label regardless of which path is discovered first
  config.setup(vim.tbl_deep_extend("force", config.get(), { space_roots = { root } }))
  local sp_real = spaces.create_space("real-space", real_repo)
  local found_alias = actions.discover_space_dirs({ default_dir = env_rf.space_a })
  local real_entry = nil
  for _, it in ipairs(found_alias) do
    if it.path == alias_repo or it.path == real_repo then
      real_entry = it
      break
    end
  end
  H.assert_true(real_entry ~= nil, "repo discovered via real path or alias")
  H.assert_eq(real_entry.existing_space, "real-space", "existing Space label preserved across symlink alias")

  -- Reverse case: Space saved under symlink alias, real path matched by realpath
  sp_real.dir = alias_repo
  local found_rev = actions.discover_space_dirs({ default_dir = env_rf.space_a })
  local rev_entry = nil
  for _, it in ipairs(found_rev) do
    if it.path == alias_repo or it.path == real_repo then
      rev_entry = it
      break
    end
  end
  H.assert_true(rev_entry ~= nil, "repo discovered in reverse symlink case")
  H.assert_eq(rev_entry.existing_space, "real-space", "existing Space label preserved when saved path is symlink")

  -- Both symlink and real path saved as separate Spaces: exact path match wins over realpath
  spaces.create_space("exact-real-space", real_repo)
  local found_both = actions.discover_space_dirs({ default_dir = real_repo })
  local exact_entry = nil
  for _, it in ipairs(found_both) do
    if it.path == real_repo then
      exact_entry = it
      break
    end
  end
  H.assert_true(exact_entry ~= nil, "real_repo discovered when default_dir is real_repo")
  H.assert_eq(exact_entry.existing_space, "exact-real-space", "exact path Space name wins over symlink Space name")

  -- 3. Sibling dirs "foo" and "foo ": picker preserves trailing space verbatim
  local orig_select = vim.ui.select
  local orig_input = vim.ui.input
  local ok_p, err_p = pcall(function()
    vim.ui.select = function(items, _opts, cb)
      for _, it in ipairs(items) do
        if it.path == foo_space then
          cb(it)
          return
        end
      end
      cb(nil)
    end
    vim.ui.input = function(_opts, cb)
      cb("foo-trailing")
    end
    actions.new_space()
    local sp_trail = store.get_space_by_name("foo-trailing")
    H.assert_true(sp_trail ~= nil, "new_space created foo-trailing")
    H.assert_eq(sp_trail.dir, foo_space, "new_space preserved trailing space from picker")

    local sp_other = spaces.create_space("other-sp", foo)
    actions.set_space_dir(sp_other.id)
    H.assert_eq(sp_other.dir, foo_space, "set_space_dir preserved trailing space from picker")
  end)
  vim.ui.select = orig_select
  vim.ui.input = orig_input
  if not ok_p then
    error(err_p, 0)
  end

  -- 4. Single active Space marker even when store.state.active_space_id points elsewhere
  local sp1 = spaces.create_space("act-one", env_rf.space_a)
  local sp2 = spaces.create_space("act-two", env_rf.space_b)
  spaces.switch_space(sp1.id)
  store.state.active_space_id = sp2.id
  store.state.sidebar_view = "spaces"
  store.state.sidebar_compact = false
  sidebar.open()
  sidebar.render()
  local buf = sidebar.get_bufnr()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local active_rows = {}
  for _, line in ipairs(lines) do
    if vim.startswith(line, "▌") then
      table.insert(active_rows, line)
    end
  end
  H.assert_eq(#active_rows, 1, "exactly one Space row has ▌ active marker")
  H.assert_contains(active_rows[1], "act-one", "current tab Space gets the single ▌ active marker")

  -- Compact view also highlights only the single locally-active Space
  store.state.sidebar_compact = true
  sidebar.render()
  local ns = vim.api.nvim_create_namespace("womni_sidebar")
  local snap = sidebar.row_meta_snapshot()
  local compact_active = {}
  for idx, m in ipairs(snap) do
    if m.kind == "space" then
      local ems = vim.api.nvim_buf_get_extmarks(buf, ns, { idx - 1, 0 }, { idx - 1, -1 }, { details = true })
      for _, em in ipairs(ems) do
        if em[4] and em[4].hl_group == "WomniVisible" then
          table.insert(compact_active, m.id)
        end
      end
    end
  end
  -- Fallback: check buffer highlights via inspect_pos if extmarks not used
  if #compact_active == 0 then
    local vis_id = vim.api.nvim_get_hl_id_by_name("WomniVisible")
    for idx, m in ipairs(snap) do
      if m.kind == "space" then
        local info = vim.inspect_pos(buf, idx - 1, 0)
        for _, ex in ipairs(info.extmarks or {}) do
          if ex.hl_group == "WomniVisible" or ex.hl_group_link == "WomniVisible" or ex.hl_id == vis_id then
            table.insert(compact_active, m.id)
            break
          end
        end
      end
    end
  end
  H.assert_eq(#compact_active, 1, "compact view highlights exactly one active Space")
  H.assert_eq(compact_active[1], sp1.id, "compact view highlights current tab Space")
  sidebar.close()
end)

H.test("stopped sidebar rows omit text suffixes, use resumable glyph, and disambiguate duplicate untitled sessions", function()
  local env_st = H.new_temp_env()
  H.setup_fresh_womni(env_st)
  local sp = spaces.create_space("dup-sp", env_st.space_a)
  local s1 = store.add_session({
    space_id = sp.id,
    provider = "agy",
    cwd = env_st.space_a,
    native_id = "conv-aaaa1111",
    status = "stopped",
  })
  local s2 = store.add_session({
    space_id = sp.id,
    provider = "agy",
    cwd = env_st.space_a,
    native_id = "conv-bbbb2222",
    status = "stopped",
  })
  local s3 = store.add_session({
    space_id = sp.id,
    provider = "shell",
    cwd = env_st.space_a,
    status = "stopped",
  })

  store.state.sidebar_view = "spaces"
  store.state.sidebar_compact = false
  sidebar.open()
  sidebar.render()

  local buf = sidebar.get_bufnr()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local txt = table.concat(lines, "\n")
  H.assert_not_contains(txt, "(resumable)", "resumable text suffix removed")
  H.assert_not_contains(txt, "(stopped)", "stopped text suffix removed")
  H.assert_contains(txt, "agy · 1111", "first duplicate untitled session disambiguated by native_id suffix")
  H.assert_contains(txt, "agy · 2222", "second duplicate untitled session disambiguated by native_id suffix")

  local ns = vim.api.nvim_create_namespace("womni_sidebar")
  local snap = sidebar.row_meta_snapshot()
  local got_s1_glyph, got_s3_glyph = nil, nil
  for idx, m in ipairs(snap) do
    if m.kind == "session" and (m.id == s1.id or m.id == s3.id) then
      local ems = vim.api.nvim_buf_get_extmarks(buf, ns, { idx - 1, 0 }, { idx - 1, -1 }, { details = true })
      for _, em in ipairs(ems) do
        local vt = em[4] and em[4].virt_text
        if vt and vt[1] and vt[1][1] then
          if m.id == s1.id then got_s1_glyph = vt[1][1] end
          if m.id == s3.id then got_s3_glyph = vt[1][1] end
        end
      end
    end
  end
  H.assert_true(got_s1_glyph ~= nil and got_s1_glyph:find("↺", 1, true) ~= nil, "resumable stopped row shows ↺ glyph")
  H.assert_true(got_s3_glyph ~= nil and got_s3_glyph:find("■", 1, true) ~= nil, "non-resumable stopped row shows ■ glyph")
  H.assert_true(s2 ~= nil, "second stopped session present")
  sidebar.close()
end)

H.test("splash key grid aligns both columns straight and aux sidebars like neo-tree are excluded from main_windows/layout", function()
  local env_reg = H.new_temp_env()
  H.setup_fresh_womni(env_reg)
  local sp = spaces.create_space("align-sp", env_reg.space_a)
  local mains = spaces.main_windows(sp.tabpage)
  local sbuf = vim.api.nvim_win_get_buf(mains[1])
  local slines = vim.api.nvim_buf_get_lines(sbuf, 0, -1, false)
  local left_cols = {}
  local right_cols = {}
  local markers = {
    { "[c] Codex", "[n] Next input" },
    { "[p] Copilot", "[r] Review" },
    { "[l] Claude", "[g] Goto" },
    { "[a] agy", "[N] New space" },
    { "[t] Shell", "[m] Menu" },
  }
  for _, pair in ipairs(markers) do
    local found_row = nil
    for _, line in ipairs(slines) do
      if line:find(pair[1], 1, true) and line:find(pair[2], 1, true) then
        found_row = line
        break
      end
    end
    H.assert_true(found_row ~= nil, "found splash key row for " .. pair[1])
    table.insert(left_cols, found_row:find(pair[1], 1, true))
    table.insert(right_cols, found_row:find(pair[2], 1, true))
  end
  for i = 2, #left_cols do
    H.assert_eq(left_cols[i], left_cols[1], "left splash column aligned across rows")
    H.assert_eq(right_cols[i], right_cols[1], "right splash column aligned across rows")
  end

  -- neo-tree auxiliary sidebar must be ignored by main_windows() and snapshot_layout()
  local real_file = vim.fs.joinpath(env_reg.space_a, "real.lua")
  require("womni.util").atomic_write_file(real_file, "return {}\n")
  local fbuf = vim.fn.bufadd(real_file)
  vim.fn.bufload(fbuf)
  vim.api.nvim_win_set_buf(mains[1], fbuf)

  vim.cmd("topleft vsplit")
  local nt_win = vim.api.nvim_get_current_win()
  local nt_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[nt_buf].buftype = "nofile"
  vim.bo[nt_buf].filetype = "neo-tree"
  vim.api.nvim_win_set_buf(nt_win, nt_buf)
  vim.wo[nt_win][0].winfixwidth = true

  H.assert_true(spaces.is_aux_win(nt_win), "neo-tree window classified as aux")
  local after_mains = spaces.main_windows(sp.tabpage)
  H.assert_eq(#after_mains, 1, "neo-tree excluded from main_windows")
  local snap = spaces.snapshot_layout(sp)
  H.assert_eq(snap.type, "leaf", "neo-tree excluded from snapshot_layout")
  H.assert_eq(snap.pane.kind, "file", "real file leaf preserved in snapshot_layout")

  -- toggle_zoom and close_pane must ignore aux windows (neo-tree stays intact)
  local zoomed_ok, zoomed_err = spaces.toggle_zoom(sp, nt_win)
  H.assert_false(zoomed_ok, "toggle_zoom ignores aux window when only one real main pane exists: " .. tostring(zoomed_err))
  H.assert_true(vim.api.nvim_win_is_valid(nt_win), "neo-tree window survived toggle_zoom")
  local close_ok = spaces.close_pane(sp, nt_win)
  H.assert_true(close_ok, "close_pane acted on real main pane")
  H.assert_true(vim.api.nvim_win_is_valid(nt_win), "neo-tree window survived close_pane")
  H.assert_eq(vim.bo[vim.api.nvim_win_get_buf(nt_win)].filetype, "neo-tree", "neo-tree not replaced with splash")
  H.assert_eq(vim.bo[vim.api.nvim_win_get_buf(after_mains[1])].filetype, "womni_splash", "real main pane switched to splash")
  pcall(vim.api.nvim_win_close, nt_win, true)

  -- oil buffer must NOT be classified as aux even when winfixwidth is set
  local oil_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[oil_buf].buftype = "acwrite"
  vim.bo[oil_buf].filetype = "oil"
  vim.api.nvim_win_set_buf(after_mains[1], oil_buf)
  vim.wo[after_mains[1]][0].winfixwidth = true
  H.assert_false(spaces.is_aux_win(after_mains[1]), "oil (acwrite) with winfixwidth not classified as aux")
  H.assert_eq(#spaces.main_windows(sp.tabpage), 1, "single-pane oil window stays in main_windows")
  vim.wo[after_mains[1]][0].winfixwidth = false

  -- non-womni terminal split with winfixheight must NOT be classified as aux
  vim.cmd("rightbelow split")
  local term_win = vim.api.nvim_get_current_win()
  local fake_term = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(term_win, fake_term)
  vim.api.nvim_open_term(fake_term, {})
  vim.wo[term_win][0].winfixheight = true
  H.assert_eq(vim.bo[fake_term].buftype, "terminal", "created real non-womni terminal buffer")
  H.assert_false(spaces.is_aux_win(term_win), "terminal split with winfixheight not classified as aux")
  pcall(vim.api.nvim_win_close, term_win, true)
  pcall(vim.api.nvim_buf_delete, fake_term, { force = true })

  -- anonymous nofile scratch buffer (ft == "") with winfixwidth must NOT be classified as aux
  vim.cmd("rightbelow vsplit")
  local scr_win = vim.api.nvim_get_current_win()
  local scr_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[scr_buf].buftype = "nofile"
  vim.api.nvim_win_set_buf(scr_win, scr_buf)
  vim.wo[scr_win][0].winfixwidth = true
  H.assert_false(spaces.is_aux_win(scr_win), "anonymous nofile scratch with winfixwidth not classified as aux")
  pcall(vim.api.nvim_win_close, scr_win, true)

  -- nofile panel with winfixbuf IS classified as aux even without winfixwidth/winfixheight
  if vim.fn.exists("+winfixbuf") == 1 then
    vim.cmd("topleft vsplit")
    local fb_win = vim.api.nvim_get_current_win()
    local fb_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[fb_buf].buftype = "nofile"
    vim.api.nvim_win_set_buf(fb_win, fb_buf)
    vim.wo[fb_win][0].winfixbuf = true
    H.assert_true(spaces.is_aux_win(fb_win), "nofile panel with winfixbuf classified as aux")
    pcall(vim.api.nvim_win_close, fb_win, true)
  end

  -- empty Agents 0 header must not be clickable, right-click toggleable, or flip persisted collapsed state
  store.state.agents_section_collapsed = false
  sidebar.open()
  sidebar.render()
  local sb_win = sidebar.find_win_in_tab(sp.tabpage)
  local sb_meta = sidebar.row_meta_snapshot()
  local empty_sec_row = nil
  for idx, m in ipairs(sb_meta) do
    if m.kind == "agents_section" then
      empty_sec_row = idx
      break
    end
  end
  H.assert_true(empty_sec_row ~= nil, "empty agents_section row exists")
  H.assert_false(sidebar.has_clickable_row(empty_sec_row), "empty agents_section is not clickable")
  H.assert_false(sidebar.activate_line(sb_win, empty_sec_row), "clicking empty agents_section is a no-op")
  H.assert_false(store.state.agents_section_collapsed, "empty agents_section click did not flip collapsed state")
  H.assert_true(sidebar.right_click_line(sb_win, empty_sec_row), "right_click_line opens menu on empty agents_section")
  local empty_mtxt = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
  H.assert_not_contains(empty_mtxt, "Collapse Agents section", "empty agents_section menu omits Collapse")
  H.assert_not_contains(empty_mtxt, "Expand Agents section", "empty agents_section menu omits Expand")
  menu.close()
end)

H.summary("test_spaces_sidebar")
