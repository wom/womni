local H = require("tests.helpers")
local actions = require("womni.actions")
local config = require("womni.config")
local hooks = require("womni.hooks")
local journal = require("womni.journal")
local copilot_adapter = require("womni.providers.copilot")
local spaces = require("womni.spaces")
local status = require("womni.status")
local store = require("womni.store")
local terminal = require("womni.terminal")
local util = require("womni.util")

local env = H.new_temp_env()
local ctx = H.setup_fresh_womni(env)

local function run_reporter(args, stdin_json, extra_env)
  local rpath = config.get().reporter_path
  local cmd = { rpath }
  for _, a in ipairs(args or {}) do
    table.insert(cmd, a)
  end
  local res = vim.system(cmd, {
    text = true,
    stdin = stdin_json,
    env = extra_env,
    clear_env = false,
  }):wait()
  return res
end

H.test("womni-report unmanaged run prints {} and exits 0", function()
  local res = run_reporter({ "--provider", "codex" }, '{"hook_event_name":"Stop"}', {
    WOMNI_RUN_ID = "",
    WOMNI_JOURNAL_DIR = "",
  })
  H.assert_eq(res.code, 0, "exit 0")
  H.assert_eq(vim.trim(res.stdout), "{}", "strict protojson empty object")
end)

H.test("womni-report enforces Codex subagent guard and strips prompt/tool content", function()
  local run_id = "r_guard_test"
  -- Different CODEX_THREAD_ID should be ignored
  local r1 = run_reporter({ "--provider", "codex" }, vim.json.encode({
    hook_event_name = "SessionStart",
    session_id = "child-thread",
    transcript_path = "/tmp/t.jsonl",
  }), {
    WOMNI_RUN_ID = run_id,
    WOMNI_JOURNAL_DIR = env.journal_dir,
    CODEX_THREAD_ID = "parent-thread",
  })
  H.assert_eq(r1.code, 0)
  H.assert_eq(vim.trim(r1.stdout), "{}")
  H.assert_false(util.file_exists(journal.journal_path(run_id)), "subagent ignored")

  -- SessionStart missing transcript_path ignored
  local r2 = run_reporter({ "--provider", "codex" }, vim.json.encode({
    hook_event_name = "SessionStart",
    session_id = "parent-thread",
  }), {
    WOMNI_RUN_ID = run_id,
    WOMNI_JOURNAL_DIR = env.journal_dir,
    CODEX_THREAD_ID = "parent-thread",
  })
  H.assert_eq(r2.code, 0)
  H.assert_false(util.file_exists(journal.journal_path(run_id)), "empty transcript_path ignored")

  -- Invalid path-traversal WOMNI_RUN_ID rejected safely (still prints {} and exits 0)
  local r_trav = run_reporter({ "--provider", "codex" }, vim.json.encode({
    hook_event_name = "Stop",
    session_id = "parent-thread",
    transcript_path = "/tmp/t.jsonl",
  }), {
    WOMNI_RUN_ID = "../escape",
    WOMNI_JOURNAL_DIR = env.journal_dir,
  })
  H.assert_eq(r_trav.code, 0)
  H.assert_eq(vim.trim(r_trav.stdout), "{}")
  H.assert_false(util.file_exists(vim.fs.joinpath(env.base, "escape.jsonl")), "path traversal blocked")

  -- Non-SessionStart Codex event without transcript_path rejected
  local r_no_tp = run_reporter({ "--provider", "codex" }, vim.json.encode({
    hook_event_name = "PermissionRequest",
    session_id = "subagent-id",
  }), {
    WOMNI_RUN_ID = "r_no_tp",
    WOMNI_JOURNAL_DIR = env.journal_dir,
  })
  H.assert_eq(r_no_tp.code, 0)
  H.assert_false(util.file_exists(journal.journal_path("r_no_tp")), "non-SessionStart without transcript_path rejected")

  -- Valid PermissionRequest writes metadata without prompt or tool_input
  local r3 = run_reporter({ "--provider", "codex" }, vim.json.encode({
    hook_event_name = "PermissionRequest",
    session_id = "parent-thread",
    transcript_path = "/tmp/t.jsonl",
    tool_name = "shell",
    tool_input = { command = "SECRET_CMD" },
    prompt = "SECRET_PROMPT",
  }), {
    WOMNI_RUN_ID = run_id,
    WOMNI_JOURNAL_DIR = env.journal_dir,
    CODEX_THREAD_ID = "parent-thread",
  })
  H.assert_eq(r3.code, 0)
  H.assert_eq(vim.trim(r3.stdout), "{}")
  local raw = util.read_file(journal.journal_path(run_id))
  H.assert_contains(raw, "PermissionRequest")
  H.assert_contains(raw, "parent-thread")
  H.assert_not_contains(raw, "SECRET_CMD", "no tool content persisted")
  H.assert_not_contains(raw, "SECRET_PROMPT", "no prompt content persisted")
end)

H.test("womni-report normalizes Copilot camelCase and agy protojson", function()
  local run_id = "r_norm_test"
  local r1 = run_reporter({ "--provider", "copilot" }, vim.json.encode({
    hookEventName = "Notification",
    sessionId = "cop-123",
    notificationType = "permission_prompt",
  }), {
    WOMNI_RUN_ID = run_id,
    WOMNI_JOURNAL_DIR = env.journal_dir,
  })
  H.assert_eq(r1.code, 0)
  H.assert_eq(vim.trim(r1.stdout), "{}")

  local r2 = run_reporter({ "--provider", "agy" }, vim.json.encode({
    hook_event_name = "Stop",
    conversationId = "agy-456",
    fullyIdle = false,
  }), {
    WOMNI_RUN_ID = run_id,
    WOMNI_JOURNAL_DIR = env.journal_dir,
  })
  H.assert_eq(r2.code, 0)
  H.assert_eq(vim.trim(r2.stdout), "{}")

  local raw = util.read_file(journal.journal_path(run_id))
  H.assert_contains(raw, '"native_id":"cop-123"')
  H.assert_contains(raw, '"notification_type":"permission_prompt"')
  H.assert_contains(raw, '"native_id":"agy-456"')
  H.assert_contains(raw, '"fully_idle":false')
end)

H.test("journal replay deduplicates event_ids and ignores stale run_ids", function()
  local sp = spaces.create_space("proj", env.space_a)
  local sess = terminal.start_session({ space = sp, provider = "codex" })
  local jpath = journal.journal_path(sess.run_id)
  local lines = {
    vim.json.encode({ event_id = "e1", provider = "codex", run_id = sess.run_id, event = "UserPromptSubmit", ts = 100 }),
    vim.json.encode({ event_id = "e1", provider = "codex", run_id = sess.run_id, event = "Stop", ts = 101 }), -- duplicate event_id!
    vim.json.encode({ event_id = "e2", provider = "codex", run_id = "old_run_id", event = "PermissionRequest", ts = 102 }), -- stale run_id!
  }
  util.atomic_write_file(jpath, table.concat(lines, "\n") .. "\n")
  local applied = journal.replay_run(sess.run_id)
  H.assert_eq(applied, 1, "only unique matching-run event applied")
  H.assert_eq(sess.status, "working", "status stayed working")
end)

H.test("Copilot events.jsonl clears Needs you and switches watcher on new native_id", function()
  local sp = store.get_space_by_name("proj")
  local sess = terminal.start_session({ space = sp, provider = "copilot" })
  local ev_dir_1 = vim.fs.joinpath(env.copilot_dir, "conv-1")
  vim.fn.mkdir(ev_dir_1, "p")
  sess.native_id = "conv-1"
  copilot_adapter.watch_session(sess)
  H.assert_eq(copilot_adapter.watched_native_id(sess.id), "conv-1")

  local p1 = vim.fs.joinpath(ev_dir_1, "events.jsonl")
  util.atomic_write_file(p1, vim.json.encode({ type = "permission.requested", data = { toolName = "bash" } }) .. "\n")
  copilot_adapter.poll_events(sess)
  H.assert_eq(sess.status, "needs_you", "permission.requested -> needs_you")

  -- Append permission.completed
  local cur = util.read_file(p1)
  util.atomic_write_file(p1, cur .. vim.json.encode({ type = "permission.completed" }) .. "\n")
  copilot_adapter.poll_events(sess)
  H.assert_eq(sess.status, "working", "permission.completed cleared needs_you")

  -- Conversation switch via hook event switches watcher
  local ev_dir_2 = vim.fs.joinpath(env.copilot_dir, "conv-2")
  vim.fn.mkdir(ev_dir_2, "p")
  require("womni.providers").apply_event(sess, {
    event = "UserPromptSubmit",
    run_id = sess.run_id,
    native_id = "conv-2",
    ts = 200,
  })
  H.assert_eq(sess.native_id, "conv-2", "native_id updated")
  H.assert_eq(copilot_adapter.watched_native_id(sess.id), "conv-2", "watcher switched")
end)

H.test("agy respects fullyIdle:false and detects OSC 0/2 N needs you title", function()
  local sp = store.get_space_by_name("proj")
  local sess = terminal.start_session({ space = sp, provider = "agy" })
  require("womni.providers").apply_event(sess, {
    event = "Stop",
    run_id = sess.run_id,
    native_id = "agy-conv-1",
    fully_idle = false,
    ts = 210,
  })
  H.assert_eq(sess.status, "working", "fullyIdle:false keeps working")

  -- OSC 2 title sequence with "1 needs you"
  terminal.handle_term_request(sess.bufnr, "\27]2;1 needs you · approve\7")
  H.assert_eq(sess.status, "needs_you", "OSC 2 triggers needs_you")
  H.assert_eq(sess.needs_you_source, "title")

  -- Title resolving away restores pre-title status ("working" here because fullyIdle:false set it)
  terminal.handle_term_request(sess.bufnr, "\27]2;agy · working\7")
  H.assert_eq(sess.status, "working", "resolved title restores pre-title working status")

  -- When starting from idle, empty OSC 2 reset clears term_title and restores idle
  sess.status = "idle"
  terminal.handle_term_request(sess.bufnr, "\27]2;1 needs you · approve\7")
  H.assert_eq(sess.status, "needs_you")
  terminal.handle_term_request(sess.bufnr, "\27]2;2 needs you · approve\7")
  H.assert_eq(sess.needs_you_reason, "2 needs you", "updated needs_you count reason")
  terminal.handle_term_request(sess.bufnr, "\27]2;\7")
  H.assert_eq(sess.term_title, nil, "empty OSC 2 clears term_title")
  H.assert_eq(sess.status, "idle", "empty OSC 2 clears title-triggered needs_you back to idle")
end)

H.test("Codex does not overwrite established native_id from non-SessionStart events", function()
  local sp = store.get_space_by_name("proj")
  local sess = terminal.start_session({ space = sp, provider = "codex" })
  require("womni.providers").apply_event(sess, {
    event = "SessionStart",
    run_id = sess.run_id,
    native_id = "parent-conv",
    ts = 220,
  })
  H.assert_eq(sess.native_id, "parent-conv")
  require("womni.providers").apply_event(sess, {
    event = "PreToolUse",
    run_id = sess.run_id,
    native_id = "subagent-conv",
    ts = 221,
  })
  H.assert_eq(sess.native_id, "parent-conv", "established native_id preserved")
end)

H.test("jumping to Agent B in Space 2 does not acknowledge unread Done on sibling Agent A", function()
  local sp1 = store.get_space_by_name("proj")
  local sp2 = spaces.create_space("sibling_test", env.space_b)
  spaces.switch_space(sp2.id)
  local a_done = terminal.start_session({ space = sp2, provider = "codex" })
  local b_need = terminal.start_session({ space = sp2, provider = "copilot", force_split = true })
  a_done.status = "done"
  a_done.done_since = 100
  b_need.status = "needs_you"
  b_need.needs_you_since = 100
  -- Mark a_done's window as sp2.last_win
  sp2.last_win = spaces.find_win_with_buf(sp2.tabpage, a_done.bufnr)
  spaces.switch_space(sp1.id)
  -- Jump to b_need from sp1; a_done must stay unread Done!
  actions.next_input()
  H.assert_eq(a_done.status, "done", "sibling unread Done NOT falsely acknowledged")
  -- Restore clean focus
  actions.back()
end)

H.test("TermRequest accepts Neovim 0.10 string payload", function()
  local sp = store.get_space_by_name("proj")
  local sess = terminal.start_session({ space = sp, provider = "agy" })
  vim.api.nvim_exec_autocmds("TermRequest", {
    group = "womni",
    buffer = sess.bufnr,
    data = "\27]2;1 needs you · v10\7",
  })
  H.assert_eq(sess.status, "needs_you", "string TermRequest handled")
end)

H.test("focus rules: viewed turn->Idle, bg turns->Done, viewing 1 leaves other Done, focusing Needs you never clears it", function()
  local sp1 = store.get_space_by_name("proj")
  local sp2 = spaces.create_space("other", env.space_b)
  spaces.switch_space(sp1.id)
  local s1 = terminal.start_session({ space = sp1, provider = "codex" })
  local s2 = terminal.start_session({ space = sp2, provider = "codex" })

  -- s2 is actively viewed right now: finishing goes straight to Idle
  status.set_ui_focused(true)
  status.transition(s2, "done", { ts = 300 })
  H.assert_eq(s2.status, "idle", "actively viewed turn goes straight to idle")

  -- UI loses focus (working in another app): both s1 and s2 go to Done
  status.set_ui_focused(false)
  status.transition(s1, "done", { ts = 301 })
  status.transition(s2, "done", { ts = 302 })
  H.assert_eq(s1.status, "done", "bg turn 1 stays done")
  H.assert_eq(s2.status, "done", "bg turn 2 stays done")

  -- UI regains focus while looking at s2: ONLY s2 moves to Idle
  status.set_ui_focused(true)
  status.acknowledge_viewed()
  H.assert_eq(s2.status, "idle", "viewed s2 acknowledged")
  H.assert_eq(s1.status, "done", "unviewed s1 remains done")

  -- Focusing a needs_you session does NOT clear needs_you
  status.transition(s2, "needs_you", { ts = 303, reason = "approve" })
  status.acknowledge_viewed()
  H.assert_eq(s2.status, "needs_you", "focusing never clears needs_you")
end)

H.test("chained NextInput and Back return to exact origin pane and Normal mode", function()
  -- Reset statuses
  for _, s in ipairs(store.all_sessions()) do
    s.status = "idle"
    s.needs_you_since = nil
  end
  local sp1 = store.get_space_by_name("proj")
  local sp2 = store.get_space_by_name("other")
  spaces.switch_space(sp1.id)
  vim.cmd("rightbelow vsplit")
  local editor_buf = vim.api.nvim_create_buf(true, false)
  local editor_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(editor_win, editor_buf)
  sp1.last_win = editor_win

  local a1 = terminal.start_session({ space = sp2, provider = "codex" })
  local a2 = terminal.start_session({ space = sp2, provider = "copilot" })
  a1.status = "needs_you"
  a1.needs_you_since = 100
  a2.status = "needs_you"
  a2.needs_you_since = 200

  -- Start from editor pane in sp1
  spaces.switch_space(sp1.id)
  vim.api.nvim_set_current_win(editor_win)
  vim.cmd("stopinsert")

  -- Jump to oldest (a1)
  local t1 = actions.next_input()
  H.assert_eq(t1.id, a1.id, "oldest needs_you jumped first")
  -- Resolve a1, chain to a2
  a1.status = "working"
  local t2 = actions.next_input()
  H.assert_eq(t2.id, a2.id, "chained jump to second needs_you")

  -- Back returns to original editor pane in sp1 (NOT a1!)
  local ok_back = actions.back()
  H.assert_true(ok_back, "back succeeded")
  H.assert_eq(vim.api.nvim_get_current_win(), editor_win, "returned to original editor pane")
  H.assert_eq(vim.api.nvim_get_current_tabpage(), sp1.tabpage, "returned to original space")
end)

H.test("WomniSetupHooks is idempotent and preserves existing user and herdr hooks", function()
  util.atomic_write_json(env.codex_hooks, {
    hooks = {
      Stop = { { hooks = { { type = "command", command = "my-user-hook" } } } },
    },
  })
  util.atomic_write_json(env.agy_hooks, {
    herdr = { Stop = { { hooks = { { type = "command", command = "herdr-stop" } } } } },
  })

  hooks.setup_all()
  hooks.setup_all() -- second run must be idempotent

  local codex = util.read_json(env.codex_hooks)
  H.assert_eq(#codex.hooks.Stop, 2, "1 user hook + 1 womni hook (no duplicates)")
  H.assert_eq(codex.hooks.Stop[1].hooks[1].command, "my-user-hook")

  local copilot = util.read_json(env.copilot_hooks)
  H.assert_true(copilot.hooks.Stop[1].bash ~= nil, "Copilot hook includes POSIX bash key")

  local agy = util.read_json(env.agy_hooks)
  H.assert_true(agy.herdr ~= nil, "herdr bucket preserved")
  H.assert_true(agy.womni ~= nil, "womni bucket added")
  H.assert_eq(agy.womni.PreToolUse[1].matcher, "ask_question", "ask_question matcher set")
  H.assert_eq(agy.womni.PostToolUse[1].matcher, "ask_question", "PostToolUse matcher set")
  H.assert_eq(agy.womni.SessionStart[1].type, "command", "SessionStart uses flat handler array")
  H.assert_eq(agy.womni.PreInvocation[1].type, "command", "PreInvocation uses flat handler array")
  H.assert_eq(agy.womni.PostInvocation[1].type, "command", "PostInvocation uses flat handler array")
  H.assert_eq(agy.womni.Stop[1].type, "command", "Stop uses flat handler array")
  H.assert_true(codex.hooks.PostToolUseFailure ~= nil, "Codex PostToolUseFailure registered")

  local status_chk = hooks.check_hooks()
  H.assert_true(status_chk.codex.installed)
  H.assert_true(status_chk.copilot.installed)
  H.assert_true(status_chk.agy.installed)
end)

H.test("WomniSetupHooks refuses to overwrite malformed existing JSON hooks", function()
  local bad_codex = vim.fs.joinpath(env.hooks_dir, "bad_codex.json")
  local bad_agy = vim.fs.joinpath(env.hooks_dir, "bad_agy.json")
  util.atomic_write_file(bad_codex, "{ invalid json")
  util.atomic_write_file(bad_agy, "{ herdr: broken }")
  local ok1, err1 = hooks.setup_codex(bad_codex)
  H.assert_false(ok1)
  H.assert_contains(err1, "refusing to overwrite")
  H.assert_eq(util.read_file(bad_codex), "{ invalid json", "original codex file preserved")
  local ok2, err2 = hooks.setup_agy(bad_agy)
  H.assert_false(ok2)
  H.assert_contains(err2, "refusing to overwrite")
  H.assert_eq(util.read_file(bad_agy), "{ herdr: broken }", "original agy file preserved")
end)

H.test("checkhealth womni runs cleanly without errors", function()
  local ok, err = pcall(function()
    require("womni.health").check()
  end)
  H.assert_true(ok, "health check failed: " .. tostring(err))
end)

H.test("agy toolCall ask_question via womni-report and title needs_you precedence", function()
  local run_id = "r_agy_toolcall"
  local r1 = run_reporter({ "--provider", "agy", "--event", "PreToolUse" }, vim.json.encode({
    hookEventName = "PreToolUse",
    conversationId = "agy-tc-1",
    toolCall = { id = "call_99", name = "ask_question", args = { question = "hi?" } },
  }), {
    WOMNI_RUN_ID = run_id,
    WOMNI_JOURNAL_DIR = env.journal_dir,
  })
  H.assert_eq(r1.code, 0)
  local raw = util.read_file(journal.journal_path(run_id))
  H.assert_contains(raw, '"tool_name":"ask_question"')
  H.assert_contains(raw, '"request_id":"call_99"')

  local sp = store.get_space_by_name("proj")
  local sess = terminal.start_session({ space = sp, provider = "agy" })
  local ev = vim.json.decode(vim.trim(raw))
  ev.run_id = sess.run_id
  require("womni.providers").apply_event(sess, ev)
  H.assert_eq(sess.status, "needs_you", "nested toolCall ask_question enters needs_you")
  H.assert_eq(sess.active_request_id, "call_99")
  require("womni.providers").apply_event(sess, { event = "PostToolUse", run_id = sess.run_id, tool_name = "ask_question", ts = 300 })
  H.assert_eq(sess.status, "working", "PostToolUse clears hook needs_you")

  -- Title-triggered needs_you survives PreInvocation, other PreToolUse, and Stop(fullyIdle=false)
  terminal.handle_term_request(sess.bufnr, "\27]2;1 needs you · waiting\7")
  H.assert_eq(sess.status, "needs_you")
  H.assert_eq(sess.needs_you_source, "title")
  require("womni.providers").apply_event(sess, { event = "PreInvocation", run_id = sess.run_id, ts = 301 })
  H.assert_eq(sess.status, "needs_you", "PreInvocation did not clobber title needs_you")
  require("womni.providers").apply_event(sess, { event = "PreToolUse", run_id = sess.run_id, tool_name = "read_file", ts = 302 })
  H.assert_eq(sess.status, "needs_you", "non-ask_question PreToolUse did not clobber title needs_you")
  require("womni.providers").apply_event(sess, { event = "Stop", run_id = sess.run_id, fully_idle = false, ts = 303 })
  H.assert_eq(sess.status, "needs_you", "Stop(fullyIdle=false) did not clobber title needs_you")
  terminal.handle_term_request(sess.bufnr, "\27]2;agy · done\7")
  H.assert_eq(sess.status, "working", "pre_title_status preserved as working")
end)

H.test("Copilot setup merges custom hooks, refuses malformed JSON, skips raw PermissionRequest, and Codex PostToolUseFailure", function()
  local custom_cop = vim.fs.joinpath(env.hooks_dir, "custom_copilot.json")
  util.atomic_write_json(custom_cop, {
    version = 1,
    hooks = {
      Stop = { { type = "command", bash = "my-custom-copilot-hook", command = "my-custom-copilot-hook" } },
    },
  })
  H.assert_true(hooks.setup_copilot(custom_cop))
  H.assert_true(hooks.setup_copilot(custom_cop))
  local parsed = util.read_json(custom_cop)
  H.assert_eq(#parsed.hooks.Stop, 2, "custom hook + 1 womni hook (idempotent)")
  H.assert_eq(parsed.hooks.Stop[1].bash, "my-custom-copilot-hook")

  local bad_cop = vim.fs.joinpath(env.hooks_dir, "bad_copilot.json")
  util.atomic_write_file(bad_cop, "{ broken")
  local ok_bad, err_bad = hooks.setup_copilot(bad_cop)
  H.assert_false(ok_bad)
  H.assert_contains(err_bad, "refusing to overwrite")
  H.assert_eq(util.read_file(bad_cop), "{ broken")

  local sp = store.get_space_by_name("proj")
  local s_cop = terminal.start_session({ space = sp, provider = "copilot" })
  s_cop.status = "working"
  require("womni.providers").apply_event(s_cop, { event = "PermissionRequest", run_id = s_cop.run_id, tool_name = "bash", ts = 400 })
  H.assert_eq(s_cop.status, "working", "raw PermissionRequest does not prematurely set needs_you")
  s_cop.pending_requests = { ["r1"] = 401 }
  s_cop.status = "needs_you"
  require("womni.providers").apply_event(s_cop, { event = "PreToolUse", run_id = s_cop.run_id, ts = 402 })
  require("womni.providers").apply_event(s_cop, { event = "PostToolUse", run_id = s_cop.run_id, ts = 403 })
  H.assert_eq(s_cop.status, "needs_you", "Pre/PostToolUse respect pending_requests")
  require("womni.providers").apply_event(s_cop, { event = "Notification", notification_type = "permission_prompt", run_id = s_cop.run_id, ts = 404 })
  H.assert_eq(s_cop.status, "needs_you", "Notification permission_prompt sets needs_you")

  local s_codex = terminal.start_session({ space = sp, provider = "codex" })
  require("womni.providers").apply_event(s_codex, { event = "PermissionRequest", run_id = s_codex.run_id, tool_name = "bash", ts = 410 })
  H.assert_eq(s_codex.status, "needs_you")
  require("womni.providers").apply_event(s_codex, { event = "PostToolUseFailure", run_id = s_codex.run_id, ts = 411 })
  H.assert_eq(s_codex.status, "working", "Codex PostToolUseFailure clears needs_you")
end)

H.test("next_needs_you cycles and set_tab_tcd does not acknowledge background Done", function()
  for _, s in ipairs(store.all_sessions()) do
    s.status = "idle"
    s.needs_you_since = nil
  end
  local sp1 = store.get_space_by_name("proj")
  local sp2 = store.get_space_by_name("other")
  spaces.switch_space(sp2.id)
  local bg_done = terminal.start_session({ space = sp2, provider = "codex" })
  bg_done.status = "done"
  bg_done.done_since = 100
  spaces.switch_space(sp1.id)
  spaces.set_tab_tcd(sp2.tabpage, env.space_b)
  H.assert_eq(bg_done.status, "done", "set_tab_tcd did not trigger TabEnter/acknowledge Done")

  local n1 = terminal.start_session({ space = sp1, provider = "codex" })
  local n2 = terminal.start_session({ space = sp1, provider = "copilot", force_split = true })
  n1.status = "needs_you"; n1.needs_you_since = 10
  n2.status = "needs_you"; n2.needs_you_since = 20
  local w1 = spaces.find_win_with_buf(sp1.tabpage, n1.bufnr)
  vim.api.nvim_set_current_win(w1)
  status.set_ui_focused(true)
  local cycled = status.next_needs_you()
  H.assert_eq(cycled.id, n2.id, "next_needs_you cycled to n2 when n1 is viewed")
end)

H.test("same-Space triage next_input and back restore reused session buffer", function()
  for _, s in ipairs(store.all_sessions()) do
    s.status = "idle"
    s.needs_you_since = nil
  end
  local sp = spaces.create_space("reuse_triage", env.space_a)
  spaces.switch_space(sp.id)
  local s1 = terminal.start_session({ space = sp, provider = "codex" })
  local s2 = terminal.start_session({ space = sp, provider = "copilot" })
  -- Switch back to s1 in the single reused pane
  actions.open_session(s1.id)
  H.assert_eq(vim.api.nvim_get_current_buf(), s1.bufnr, "s1 focused in single pane")
  H.assert_eq(#spaces.main_windows(sp.tabpage), 1, "still single main pane")

  s2.status = "needs_you"
  s2.needs_you_since = 100
  local jumped = actions.next_input()
  H.assert_eq(jumped.id, s2.id, "jumped to s2")
  H.assert_eq(vim.api.nvim_get_current_buf(), s2.bufnr, "s2 swapped into reused pane")
  H.assert_eq(#spaces.main_windows(sp.tabpage), 1, "jump reused pane without splitting")

  H.assert_true(actions.back(), "back succeeded")
  H.assert_eq(vim.api.nvim_get_current_buf(), s1.bufnr, "back restored s1 into reused pane")
end)

H.test("shell-hosted agent promotes active_provider, tracks triage/sidebar, reverts on SessionEnd, and preserves 't' in pane_title", function()
  local sidebar = require("womni.sidebar")
  local tmux = require("womni.tmux")
  for _, s in ipairs(store.all_sessions()) do
    s.status = "idle"
    s.needs_you_since = nil
    s.active_provider = nil
  end
  local sp = spaces.create_space("sh_ag", env.space_a)
  spaces.switch_space(sp.id)
  local sess = terminal.start_session({ space = sp, provider = "shell" })
  H.assert_eq(sess.provider, "shell")
  H.assert_eq(sess.active_provider, nil)

  -- Replay Copilot hook events onto the shell session's run_id
  local jpath = journal.journal_path(sess.run_id)
  status.set_ui_focused(false)
  local events = {
    { event_id = "sa1", provider = "copilot", run_id = sess.run_id, event = "SessionStart", native_id = "cop-in-shell", ts = 100 },
    { event_id = "sa2", provider = "copilot", run_id = sess.run_id, event = "UserPromptSubmit", native_id = "cop-in-shell", ts = 101 },
  }
  local lines = {}
  for _, ev in ipairs(events) do table.insert(lines, vim.json.encode(ev)) end
  util.atomic_write_file(jpath, table.concat(lines, "\n") .. "\n")
  journal.replay_run(sess.run_id)
  H.assert_eq(sess.provider, "shell", "base provider remains shell")
  H.assert_eq(sess.active_provider, "copilot", "active_provider promoted to copilot")
  H.assert_eq(sess.native_id, "cop-in-shell", "native_id captured")
  H.assert_eq(sess.status, "working", "working status tracked")

  -- Needs you notification shows up in triage and Agents sidebar view
  local cur = util.read_file(jpath)
  util.atomic_write_file(jpath, cur .. vim.json.encode({
    event_id = "sa3", provider = "copilot", run_id = sess.run_id,
    event = "Notification", notification_type = "permission_prompt", native_id = "cop-in-shell", ts = 102,
  }) .. "\n")
  journal.replay_run(sess.run_id)
  H.assert_eq(sess.status, "needs_you", "needs_you tracked inside shell")
  H.assert_eq(status.next_needs_you().id, sess.id, "triage finds shell-hosted agent")

  store.state.sidebar_view = "agents"
  sidebar.open()
  sidebar.render()
  local agents_txt = table.concat(vim.api.nvim_buf_get_lines(sidebar.get_bufnr(), 0, -1, false), "\n")
  H.assert_contains(agents_txt, "sh_ag · Copilot", "Agents view displays shell-hosted Copilot")

  -- Stop -> done (since UI unfocused)
  cur = util.read_file(jpath)
  util.atomic_write_file(jpath, cur .. vim.json.encode({
    event_id = "sa4", provider = "copilot", run_id = sess.run_id,
    event = "Stop", native_id = "cop-in-shell", ts = 103,
  }) .. "\n")
  journal.replay_run(sess.run_id)
  H.assert_eq(sess.status, "done", "Stop marks shell-hosted agent done")

  -- SessionEnd reverts session back to plain Shell
  cur = util.read_file(jpath)
  util.atomic_write_file(jpath, cur .. vim.json.encode({
    event_id = "sa5", provider = "copilot", run_id = sess.run_id,
    event = "SessionEnd", native_id = "cop-in-shell", ts = 104,
  }) .. "\n")
  journal.replay_run(sess.run_id)
  H.assert_eq(sess.active_provider, nil, "SessionEnd cleared active_provider")
  H.assert_eq(sess.native_id, nil, "SessionEnd cleared native_id")
  H.assert_eq(sess.status, "idle", "SessionEnd reverted status to idle")
  status.set_ui_focused(true)

  sidebar.render()
  local agents_after = table.concat(vim.api.nvim_buf_get_lines(sidebar.get_bufnr(), 0, -1, false), "\n")
  H.assert_not_contains(agents_after, "sh_ag", "reverted Shell excluded from Agents view")

  -- Verify tmux list-sessions format preserves literal 't' and Lua normalizes tabs
  local seen_fmt = nil
  local sep = tmux.field_separator()
  tmux.set_runner(function(argv)
    for i = 1, #argv - 1 do
      if argv[i] == "-F" then
        seen_fmt = argv[i + 1]
      end
    end
    local row = table.concat({
      sess.tmux_session, "1700000000", "0", "0", "",
      "1", sess.id, sp.id, sess.run_id, "shell", env.space_a, env.space_a,
      "$1", "", "Implement 30s Wait\t- GitHub Copilot",
    }, sep)
    return { code = 0, stdout = row .. "\n", stderr = "" }
  end)
  local list = tmux.list_sessions()
  H.assert_true(seen_fmt ~= nil and seen_fmt:find("s/\\t/ /", 1, true) == nil, "LIST_FORMAT does not strip literal 't'")
  H.assert_eq(list[1].pane_title, "Implement 30s Wait - GitHub Copilot", "pane_title preserves 't' and replaces tab")
end)

H.test("notifications fire on needs_you/done transitions and window title follows attention priority", function()
  local config = require("womni.config")
  local notify = require("womni.notify")
  local env_n = H.new_temp_env()
  H.setup_fresh_womni(env_n)
  config.get().window_title = true
  config.get().notifications = {
    enabled = true,
    when_focused = "notify",
    when_unfocused = "osc9",
    bell = false,
  }

  local toasts = {}
  local oscs = {}
  notify.set_notify_fn(function(msg, level)
    table.insert(toasts, { msg = msg, level = level })
  end)
  notify.set_ui_send_fn(function(seq)
    table.insert(oscs, seq)
  end)

  local sp1 = spaces.create_space("sp-alpha", env_n.space_a)
  local sp2 = spaces.create_space("sp-beta", env_n.space_b)
  local s1 = terminal.start_session({ space = sp1, provider = "codex" })
  local s2 = terminal.start_session({ space = sp2, provider = "copilot" })
  spaces.switch_space(sp1.id)
  vim.api.nvim_set_current_win(spaces.find_win_with_buf(sp1.tabpage, s1.bufnr))

  -- Idle/working transitions must NOT notify
  status.set_ui_focused(true)
  status.transition(s2, "working", { ts = 10 })
  H.assert_eq(#toasts, 0, "no toast on working")
  H.assert_eq(#oscs, 0, "no osc9 on working")
  H.assert_eq(notify.update_window_title(), "womni · sp-alpha (1 working)", "working window title")

  -- Actively viewed needs_you pane does NOT emit notification
  status.transition(s1, "needs_you", { ts = 11, reason = "approve" })
  H.assert_eq(#toasts, 0, "no toast when user is actively viewing needs_you pane")
  status.transition(s1, "idle", { ts = 12 })

  -- Background needs_you while focused emits vim.notify toast
  status.transition(s2, "needs_you", { ts = 13, reason = "approve shell" })
  H.assert_eq(#toasts, 1, "toast emitted for background needs_you")
  H.assert_contains(toasts[1].msg, "sp-beta")
  H.assert_contains(toasts[1].msg, "needs you")
  H.assert_eq(notify.update_window_title(), "! 1 needs you · womni", "needs_you takes top title priority")

  -- Unfocused done emits OSC 9 sequence
  status.set_ui_focused(false)
  status.transition(s2, "working", { ts = 14 })
  status.transition(s2, "done", { ts = 15 })
  H.assert_eq(#oscs, 1, "OSC 9 emitted when unfocused and turn finishes")
  H.assert_contains(oscs[1], "\27]9;")
  H.assert_contains(oscs[1], "done")
  H.assert_eq(notify.update_window_title(), "✓ 1 done · womni", "done title priority when no needs_you")

  -- Clear back to idle -> plain space title
  status.transition(s2, "idle", { ts = 16 })
  H.assert_eq(notify.update_window_title(), "womni · sp-alpha", "plain active space title when all idle")

  notify.set_notify_fn(nil)
  notify.set_ui_send_fn(nil)
end)

H.summary("test_status_triage")
