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

H.test("hooks detect exact reporter paths, stale duplicates, Copilot bash keys, and custom filenames", function()
  local switch_env = H.new_temp_env()
  local orig_reporter = config.get().reporter_path
  local orig_hooks = config.get().hooks
  local ok, err = pcall(function()
    local quoted_dir = vim.fs.joinpath(switch_env.base, "dir with 'quote'")
    local quoted_reporter = vim.fs.joinpath(quoted_dir, "womni-report")
    local other_reporter = vim.fs.joinpath(switch_env.base, "other-checkout", "bin", "womni-report")
    local custom_reporter = vim.fs.joinpath(switch_env.base, "custom", "my-hook-helper")
    local missing_reporter = vim.fs.joinpath(switch_env.base, "does-not-exist", "womni-report")
    local nonexec_reporter = vim.fs.joinpath(switch_env.base, "nonexec", "womni-report")
    local content = assert(util.read_file(orig_reporter))
    H.assert_true(util.atomic_write_file(quoted_reporter, content))
    assert(vim.uv.fs_chmod(quoted_reporter, tonumber("700", 8)))
    H.assert_true(util.atomic_write_file(other_reporter, content))
    assert(vim.uv.fs_chmod(other_reporter, tonumber("700", 8)))
    local strict_wrapper = "#!/bin/sh\n"
      .. "[ \"$#\" -eq 4 ] && [ \"$1\" = \"--provider\" ] && [ \"$3\" = \"--event\" ] || exit 99\n"
      .. "printf '{}\\n'\n"
    H.assert_true(util.atomic_write_file(custom_reporter, strict_wrapper))
    assert(vim.uv.fs_chmod(custom_reporter, tonumber("700", 8)))
    H.assert_true(util.atomic_write_file(nonexec_reporter, content))
    assert(vim.uv.fs_chmod(nonexec_reporter, tonumber("600", 8)))

    config.get().hooks = {
      codex_path = switch_env.codex_hooks,
      copilot_path = switch_env.copilot_hooks,
      claude_path = switch_env.claude_hooks,
      agy_path = switch_env.agy_hooks,
    }

    -- Missing or non-executable reporter blocks hook setup without writing files
    config.get().reporter_path = missing_reporter
    for name, result in pairs(hooks.setup_all()) do
      H.assert_false(result.ok, name .. " refused missing reporter")
      H.assert_contains(result.err, "missing or not executable")
    end
    H.assert_false(util.file_exists(switch_env.codex_hooks), "missing reporter did not write codex hooks")
    config.get().reporter_path = nonexec_reporter
    for name, result in pairs(hooks.setup_all()) do
      H.assert_false(result.ok, name .. " refused non-executable reporter")
      H.assert_contains(result.err, "missing or not executable")
    end
    H.assert_false(util.file_exists(switch_env.codex_hooks), "non-executable reporter did not write codex hooks")

    -- Seed non-womni user hooks (including --provider/--event and mentions of womni-report) to confirm preservation
    util.atomic_write_json(switch_env.codex_hooks, {
      hooks = {
        Stop = {
          { hooks = { { type = "command", command = "my-user-hook" } } },
          { hooks = { { type = "command", command = "/usr/local/bin/other-tool --provider codex --event Stop" } } },
          { hooks = { { type = "command", command = "echo \"check womni-report\"" } } },
        },
        CustomEvent = {
          { hooks = { { type = "command", command = "echo \"check womni-report\"" } } },
        },
        UserLegacy = {
          { hooks = { { type = "command", command = "keep-this-user-event" } } },
        },
      },
    })

    -- Install with spaces & apostrophe in reporter path and verify POSIX /bin/sh execution
    config.get().reporter_path = quoted_reporter
    for _, result in pairs(hooks.setup_all()) do
      H.assert_true(result.ok, result.err)
    end
    for name, reg in pairs(hooks.check_hooks()) do
      H.assert_true(reg.installed, name .. " installed for quoted path")
      H.assert_false(reg.stale, name .. " not stale for quoted path")
    end
    local codex_after = util.read_json(switch_env.codex_hooks)
    H.assert_eq(#codex_after.hooks.Stop, 4, "all 3 user hooks + womni hook preserved")
    H.assert_eq(codex_after.hooks.Stop[2].hooks[1].command, "/usr/local/bin/other-tool --provider codex --event Stop", "third-party --provider/--event hook preserved")
    H.assert_eq(codex_after.hooks.Stop[3].hooks[1].command, "echo \"check womni-report\"", "user hook mentioning womni-report on managed event preserved")
    H.assert_eq(codex_after.hooks.CustomEvent[1].hooks[1].command, "echo \"check womni-report\"", "unrelated unmanaged event mentioning womni-report preserved")
    H.assert_eq(codex_after.hooks.UserLegacy[1].hooks[1].command, "keep-this-user-event", "unlisted user event preserved")
    local cmd = codex_after.hooks.Stop[4].hooks[1].command
    local res = vim.system({ "/bin/sh", "-c", cmd }, {
      env = { WOMNI_RUN_ID = "", WOMNI_JOURNAL_DIR = "" },
      text = true,
    }):wait()
    H.assert_eq(res.code, 0, res.stderr)
    H.assert_eq(vim.trim(res.stdout), "{}")

    -- Switching reporter_path marks all providers stale & not installed (including mixed-case lookup)
    config.get().reporter_path = other_reporter
    for name, reg in pairs(hooks.check_hooks()) do
      H.assert_false(reg.installed, name .. " not installed after path switch")
      H.assert_true(reg.stale, name .. " stale after path switch")
    end
    local mixed = hooks.provider_status("Codex")
    H.assert_false(mixed.installed, "mixed-case Codex not installed after path switch")
    H.assert_true(mixed.stale, "mixed-case Codex stale after path switch")

    -- Coexisting stale + current entry is flagged stale & not installed
    config.get().reporter_path = quoted_reporter
    local codex_json = util.read_json(switch_env.codex_hooks)
    table.insert(codex_json.hooks.Stop, {
      hooks = { { type = "command", command = "'" .. other_reporter .. "' --provider codex --event Stop" } },
    })
    util.atomic_write_json(switch_env.codex_hooks, codex_json)
    local dup_status = hooks.provider_status("codex")
    H.assert_false(dup_status.installed, "coexisting stale+current is not installed")
    H.assert_true(dup_status.stale, "coexisting stale+current is stale")

    -- Hybrid entry { command = stale, hooks = {} } is detected as stale
    local clean_codex = util.read_json(switch_env.codex_hooks)
    table.remove(clean_codex.hooks.Stop)
    table.insert(clean_codex.hooks.Stop, {
      command = "'" .. other_reporter .. "' --provider codex --event Stop",
      hooks = {},
    })
    util.atomic_write_json(switch_env.codex_hooks, clean_codex)
    local hybrid_chk = hooks.provider_status("codex")
    H.assert_false(hybrid_chk.installed, "hybrid stale entry marks codex not installed")
    H.assert_true(hybrid_chk.stale, "hybrid stale entry marks codex stale")

    -- Missing type = "command" is rejected
    clean_codex = util.read_json(switch_env.codex_hooks)
    table.remove(clean_codex.hooks.Stop)
    clean_codex.hooks.Stop[4].hooks[1].type = nil
    util.atomic_write_json(switch_env.codex_hooks, clean_codex)
    local no_type_chk = hooks.provider_status("codex")
    H.assert_false(no_type_chk.installed, "missing type=command marks codex not installed")
    H.assert_true(no_type_chk.stale, "missing type=command marks codex stale")

    -- Copilot hook with current command but stale bash key is flagged stale & not installed
    local cop_json = util.read_json(switch_env.copilot_hooks)
    cop_json.hooks.Stop[1].bash = "'" .. other_reporter .. "' --provider copilot --event Stop"
    util.atomic_write_json(switch_env.copilot_hooks, cop_json)
    local cop_status = hooks.provider_status("copilot")
    H.assert_false(cop_status.installed, "copilot stale bash is not installed")
    H.assert_true(cop_status.stale, "copilot stale bash is stale")

    -- Structural validation for agy: grouped SessionStart and wrong PreToolUse matcher
    local agy_json = util.read_json(switch_env.agy_hooks)
    local orig_ss = agy_json.womni.SessionStart
    agy_json.womni.SessionStart = { { hooks = orig_ss } }
    util.atomic_write_json(switch_env.agy_hooks, agy_json)
    local agy_bad_nest = hooks.provider_status("agy")
    H.assert_false(agy_bad_nest.installed, "grouped agy SessionStart is not installed")
    H.assert_true(agy_bad_nest.stale, "grouped agy SessionStart is stale")

    agy_json.womni.SessionStart = orig_ss
    agy_json.womni.PreToolUse[1].matcher = "wrong_matcher"
    util.atomic_write_json(switch_env.agy_hooks, agy_json)
    local agy_bad_matcher = hooks.provider_status("agy")
    H.assert_false(agy_bad_matcher.installed, "wrong agy PreToolUse matcher is not installed")
    H.assert_true(agy_bad_matcher.stale, "wrong agy PreToolUse matcher is stale")

    -- Strict custom reporter wrapper without 'womni-report' receives only --provider/--event (no --womni)
    config.get().reporter_path = custom_reporter
    for _, result in pairs(hooks.setup_all()) do
      H.assert_true(result.ok, result.err)
    end
    -- Repeat setup_all() must be idempotent (no duplicate custom wrapper entries)
    for _, result in pairs(hooks.setup_all()) do
      H.assert_true(result.ok, result.err)
    end
    local custom_codex = util.read_json(switch_env.codex_hooks)
    H.assert_eq(#custom_codex.hooks.Stop, 4, "all 3 user hooks preserved + single custom womni hook")
    local custom_cmd = custom_codex.hooks.Stop[4].hooks[1].command
    H.assert_true(custom_cmd:find("--womni", 1, true) == nil, "strict custom wrapper does not receive --womni")
    local wrap_res = vim.system({ "/bin/sh", "-c", custom_cmd }, { text = true }):wait()
    H.assert_eq(wrap_res.code, 0, "strict custom wrapper executed with exact args: " .. tostring(wrap_res.stderr))
    H.assert_eq(vim.trim(wrap_res.stdout), "{}")
    local custom_chk = hooks.provider_status("codex")
    H.assert_true(custom_chk.installed, "custom wrapper reported installed")
    H.assert_false(custom_chk.stale, "custom wrapper not stale")
    H.assert_eq(custom_codex.hooks.Stop[1].hooks[1].command, "my-user-hook", "user hook kept")
    H.assert_eq(custom_codex.hooks.Stop[2].hooks[1].command, "/usr/local/bin/other-tool --provider codex --event Stop", "third-party hook kept")
    H.assert_eq(custom_codex.hooks.Stop[3].hooks[1].command, "echo \"check womni-report\"", "womni-report mention kept")
    H.assert_eq(custom_codex.hooks.CustomEvent[1].hooks[1].command, "echo \"check womni-report\"", "unmanaged event kept")

    -- Nil / empty hook path does not throw
    local saved_codex_path = config.get().hooks.codex_path
    config.get().hooks.codex_path = nil
    local nil_chk = hooks.provider_status("codex")
    H.assert_false(nil_chk.installed, "nil hook path returns not installed")
    H.assert_false(nil_chk.stale, "nil hook path returns not stale")
    config.get().hooks.codex_path = ""
    local empty_chk = hooks.provider_status("codex")
    H.assert_false(empty_chk.installed, "empty hook path returns not installed")
    H.assert_false(empty_chk.stale, "empty hook path returns not stale")
    config.get().hooks.codex_path = saved_codex_path
  end)
  config.get().reporter_path = orig_reporter
  config.get().hooks = orig_hooks
  if not ok then
    error(err, 0)
  end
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

H.test("tmux format strings use printable ASCII sentinel and parse edge-case output", function()
  local tmux = require("womni.tmux")
  local env_f = H.new_temp_env()
  H.setup_fresh_womni(env_f)

  local sep = tmux.field_separator()
  H.assert_true(type(sep) == "string" and sep:match("^[\33-\126]+$") ~= nil, "field_separator is non-empty printable non-whitespace ASCII")

  local seen_sessions_fmt = nil
  local seen_clients_fmt = nil
  local tricky_title = "title " .. sep .. " \\037\tend"
  tmux.set_runner(function(argv)
    local fmt = nil
    for i = 1, #argv - 1 do
      if argv[i] == "-F" then
        fmt = argv[i + 1]
      end
    end
    for _, a in ipairs(argv) do
      if a == "list-sessions" then
        seen_sessions_fmt = fmt
        local row = table.concat({
          "womni-s1", "1700000000", "0", "0", "",
          "1", "s1", "sp1", "r1", "shell", env_f.space_a, env_f.space_a,
          "$1", "", tricky_title,
        }, sep)
        return { code = 0, stdout = row .. "\n", stderr = "" }
      elseif a == "list-clients" then
        seen_clients_fmt = fmt
        local lines = {
          table.concat({ "womni-s1", "1234", "/dev/pts/1" }, sep),
          "womni-s2\t5678\t/dev/pts/2",
        }
        return { code = 0, stdout = table.concat(lines, "\n") .. "\n", stderr = "" }
      end
    end
    return { code = 1, stdout = "", stderr = "unexpected command" }
  end)

  local list, lerr = tmux.list_sessions()
  H.assert_true(list ~= nil, "list_sessions failed: " .. tostring(lerr))
  H.assert_true(seen_sessions_fmt ~= nil and seen_sessions_fmt:match("^[\32-\126]+$") ~= nil, "list-sessions -F is printable ASCII only")
  H.assert_eq(#list, 1, "one session parsed")
  H.assert_eq(list[1].pane_title, "title " .. sep .. " \\037 end", "pane_title preserves sentinel and \\037 while normalizing tab")

  local cmap, cerr = tmux.list_all_clients()
  H.assert_true(cmap ~= nil, "list_all_clients failed: " .. tostring(cerr))
  H.assert_true(seen_clients_fmt ~= nil and seen_clients_fmt:match("^[\32-\126]+$") ~= nil, "list-clients -F is printable ASCII only")
  H.assert_eq(cmap["womni-s1"][1].pid, 1234, "sentinel-delimited client pid parsed")
  H.assert_eq(cmap["womni-s1"][1].name, "/dev/pts/1", "sentinel-delimited client name parsed")
  H.assert_eq(cmap["womni-s2"][1].pid, 5678, "legacy tab-delimited client pid parsed")
  H.assert_eq(cmap["womni-s2"][1].name, "/dev/pts/2", "legacy tab-delimited client name parsed")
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

H.test("wave 1 security: util safety, titlestring escaping/restore/DCS, womni-report, and hooks hardening", function()
  local config = require("womni.config")
  local notify = require("womni.notify")
  local env_w1 = H.new_temp_env()
  H.setup_fresh_womni(env_w1)

  -- 1. util.normalize_dir does not evaluate backticks or expand globs
  local backtick_path = "/tmp/`echo PWNED`"
  H.assert_eq(util.normalize_dir(backtick_path), backtick_path, "normalize_dir does not execute backticks")
  local glob_path = env_w1.base .. "/*"
  H.assert_eq(util.normalize_dir(glob_path), glob_path, "normalize_dir does not expand globs")

  -- 2. util.ensure_dir returns (false, err) instead of throwing on a blocking regular file
  local blocker = vim.fs.joinpath(env_w1.base, "blocker-file")
  util.atomic_write_file(blocker, "hi")
  local ok_ed, err_ed = util.ensure_dir(blocker)
  H.assert_false(ok_ed, "ensure_dir fails cleanly on regular file")
  H.assert_true(type(err_ed) == "string" and err_ed ~= "", "ensure_dir returns error message")

  -- 3. util.parse_iso_ts respects non-UTC timezone offsets
  local ts_utc = util.parse_iso_ts("2026-01-01T12:00:00Z")
  local ts_plus = util.parse_iso_ts("2026-01-01T14:00:00+02:00")
  local ts_minus = util.parse_iso_ts("2026-01-01T07:00:00-0500")
  H.assert_eq(ts_plus, ts_utc, "+02:00 offset converted to UTC")
  H.assert_eq(ts_minus, ts_utc, "-0500 offset converted to UTC")

  -- 4. notify.update_window_title escapes %, restores original on empty spaces, and wraps OSC 9 in tmux DCS
  local prev_title = vim.o.title
  local prev_titlestring = vim.o.titlestring
  vim.o.title = false
  vim.o.titlestring = "orig-title"
  notify.reset()
  config.get().window_title = true
  local sp_pct = spaces.create_space("foo%{1+1}", env_w1.space_a)
  notify.update_window_title()
  H.assert_eq(vim.o.titlestring, "womni · foo%%{1+1}", "titlestring escapes %")
  store.remove_space(sp_pct.id)
  notify.update_window_title()
  H.assert_eq(vim.o.title, false, "title option restored when last Space removed")
  H.assert_eq(vim.o.titlestring, "orig-title", "titlestring restored when last Space removed")
  vim.o.title = prev_title
  vim.o.titlestring = prev_titlestring

  local osc_out = {}
  notify.set_ui_send_fn(function(seq) table.insert(osc_out, seq) end)
  local prev_tmux = vim.env.TMUX
  vim.env.TMUX = "/tmp/tmux-test,123,0"
  local sp_t = spaces.create_space("dcs-sp", env_w1.space_a)
  local st = terminal.start_session({ space = sp_t, provider = "codex" })
  status.set_ui_focused(false)
  status.transition(st, "working", { ts = 100 })
  status.transition(st, "done", { ts = 101 })
  vim.env.TMUX = prev_tmux
  notify.set_ui_send_fn(nil)
  H.assert_eq(#osc_out, 1, "OSC 9 sent under outer tmux")
  H.assert_true(vim.startswith(osc_out[1], "\27Ptmux;\27\27]9;"), "OSC 9 wrapped in tmux DCS passthrough")
  H.assert_true(vim.endswith(osc_out[1], "\7\27\\"), "DCS passthrough terminated cleanly")

  -- 5. bin/womni-report rejects symlink journal target and drops non-scalar fields
  local report_bin = config.get().reporter_path
  local target_file = vim.fs.joinpath(env_w1.base, "victim.txt")
  util.atomic_write_file(target_file, "SAFE")
  local link_run = "symtest1"
  local jdir = config.journal_dir()
  util.ensure_dir(jdir)
  vim.uv.fs_symlink(target_file, vim.fs.joinpath(jdir, link_run .. ".jsonl"))
  local sym_res = vim.system({ report_bin, "--provider", "codex", "--event", "Stop" }, {
    stdin = vim.json.encode({ session_id = "s1", tool_name = { nested = "secret" } }),
    env = {
      WOMNI_RUN_ID = link_run,
      WOMNI_JOURNAL_DIR = jdir,
      WOMNI_PROVIDER = "codex",
      PATH = vim.env.PATH,
    },
    text = true,
  }):wait()
  H.assert_eq(sym_res.code, 0, "womni-report still exits 0 on symlink refusal")
  H.assert_eq(vim.trim(sym_res.stdout or ""), "{}", "womni-report prints {} on symlink refusal")
  H.assert_eq(util.read_file(target_file), "SAFE", "victim file untouched (O_NOFOLLOW)")

  local ok_run = "scalartest1"
  local ok_res = vim.system({ report_bin, "--provider", "copilot", "--event", "PreToolUse" }, {
    stdin = vim.json.encode({ sessionId = "s2", toolName = { nested = "secret" }, cwd = env_w1.space_a }),
    env = {
      WOMNI_RUN_ID = ok_run,
      WOMNI_JOURNAL_DIR = jdir,
      WOMNI_PROVIDER = "copilot",
      PATH = vim.env.PATH,
    },
    text = true,
  }):wait()
  H.assert_eq(ok_res.code, 0, "womni-report exits 0 on scalar test")
  local jline = vim.trim(util.read_file(vim.fs.joinpath(jdir, ok_run .. ".jsonl")) or "")
  local jrec = vim.json.decode(jline)
  H.assert_eq(jrec.native_id, "s2", "scalar native_id preserved")
  H.assert_eq(jrec.tool_name, nil, "dict tool_name dropped")

  -- 6. hooks hardening: reject arrays, preserve dangling symlinks, preserve co-located user hooks, detect stale reporter_path
  local arr_path = vim.fs.joinpath(env_w1.base, "arr-hooks.json")
  util.atomic_write_file(arr_path, "[1, 2, 3]")
  local ok_arr = hooks.setup_codex(arr_path)
  H.assert_false(ok_arr, "setup_codex refuses JSON array")
  H.assert_eq(util.read_file(arr_path), "[1, 2, 3]", "JSON array left untouched")

  local dangle_target = vim.fs.joinpath(env_w1.base, "dotfiles", "codex-hooks.json")
  local dangle_link = vim.fs.joinpath(env_w1.base, "codex-link.json")
  vim.uv.fs_symlink(dangle_target, dangle_link)
  local ok_dl = hooks.setup_codex(dangle_link)
  H.assert_true(ok_dl, "setup_codex writes through dangling symlink")
  local lst = vim.uv.fs_lstat(dangle_link)
  H.assert_eq(lst and lst.type, "link", "dangling symlink preserved as link")
  H.assert_true(util.file_exists(dangle_target), "target file created at symlink destination")

  local shared_path = vim.fs.joinpath(env_w1.base, "shared-codex.json")
  util.atomic_write_json(shared_path, {
    hooks = {
      Stop = {
        {
          matcher = "*",
          hooks = {
            { type = "command", command = "my-user-hook" },
            { type = "command", command = "'/old/path/womni-report' --provider codex --event Stop" },
          },
        },
      },
    },
  })
  H.assert_true(hooks.setup_codex(shared_path), "setup_codex updates shared group")
  local shared_data = util.read_json(shared_path)
  local found_user = false
  for _, grp in ipairs(shared_data.hooks.Stop) do
    for _, h in ipairs(grp.hooks or {}) do
      if h.command == "my-user-hook" then
        found_user = true
      end
    end
  end
  H.assert_true(found_user, "co-located user hook preserved inside shared group")

  config.get().hooks.codex_path = shared_path
  local orig_rp = config.get().reporter_path
  config.get().reporter_path = "/moved/elsewhere/womni-report"
  H.assert_false(hooks.is_provider_installed("codex"), "stale reporter_path flagged as not installed")
  config.get().reporter_path = orig_rp
  H.assert_true(hooks.is_provider_installed("codex"), "matching reporter_path recognized as installed")
end)

H.test("wave 2 providers & runtime: codex parallel perms, shell revert/mismatch, term:// title, batch coalesce, read-only triage skip", function()
  local config = require("womni.config")
  local notify = require("womni.notify")
  local journal = require("womni.journal")
  local providers = require("womni.providers")
  local env_w2 = H.new_temp_env()
  H.setup_fresh_womni(env_w2)
  local sp = spaces.create_space("w2-rt", env_w2.space_a)

  -- 1. Codex parallel PermissionRequest isn't cleared by unrelated PreToolUse or other PostToolUse
  local s_cx = terminal.start_session({ space = sp, provider = "codex" })
  providers.apply_event(s_cx, { run_id = s_cx.run_id, event = "PermissionRequest", request_id = "reqA", tool_name = "bash", ts = 10 })
  providers.apply_event(s_cx, { run_id = s_cx.run_id, event = "PreToolUse", request_id = "reqB", ts = 11 })
  H.assert_eq(s_cx.status, "needs_you", "unrelated PreToolUse does not clear Codex needs_you")
  providers.apply_event(s_cx, { run_id = s_cx.run_id, event = "PostToolUse", request_id = "reqB", ts = 12 })
  H.assert_eq(s_cx.status, "needs_you", "unrelated PostToolUse does not clear Codex needs_you")
  providers.apply_event(s_cx, { run_id = s_cx.run_id, event = "PostToolUse", request_id = "reqA", ts = 13 })
  H.assert_eq(s_cx.status, "working", "matching PostToolUse clears Codex needs_you")

  -- 2. Shell-hosted agent ignores mismatched-provider SessionEnd, resets status on re-promotion, reverts to idle
  local s_sh = terminal.start_session({ space = sp, provider = "shell" })
  providers.apply_event(s_sh, { run_id = s_sh.run_id, provider = "agy", event = "PreToolUse", tool_name = "ask_question", ts = 20 })
  H.assert_eq(s_sh.active_provider, "agy", "shell promoted to agy")
  H.assert_eq(s_sh.status, "needs_you", "shell agy needs_you")
  providers.apply_event(s_sh, { run_id = s_sh.run_id, provider = "copilot", event = "SessionEnd", ts = 21 })
  H.assert_eq(s_sh.active_provider, "agy", "mismatched SessionEnd ignored")
  H.assert_eq(s_sh.status, "needs_you", "status preserved on mismatched SessionEnd")
  providers.apply_event(s_sh, { run_id = s_sh.run_id, provider = "codex", event = "SessionStart", ts = 22 })
  H.assert_eq(s_sh.active_provider, "codex", "re-promoted to codex")
  H.assert_eq(s_sh.status, "idle", "stale needs_you cleared on re-promotion")
  providers.apply_event(s_sh, { run_id = s_sh.run_id, provider = "codex", event = "SessionEnd", ts = 23 })
  H.assert_eq(s_sh.active_provider, nil, "SessionEnd demotes shell")
  H.assert_eq(s_sh.status, "idle", "shell reverts to idle on SessionEnd")

  -- 3. sync_buf_title ignores default term:// URI
  s_cx.term_title = "Codex Real Title"
  vim.b[s_cx.bufnr].term_title = "term:///tmp//123:tmux"
  H.assert_false(terminal.sync_buf_title(s_cx.bufnr), "sync_buf_title ignores term:// URI")
  H.assert_eq(s_cx.term_title, "Codex Real Title", "term_title unchanged")

  -- 4. Multi-event journal batch resolving needs_you within same batch does not emit stale notification
  local alerts = {}
  notify.set_notify_fn(function(msg) table.insert(alerts, msg) end)
  status.set_ui_focused(true)
  local jpath = journal.journal_path(s_cx.run_id)
  util.atomic_write_file(jpath, table.concat({
    vim.json.encode({ event_id = "bc1", provider = "codex", run_id = s_cx.run_id, event = "PermissionRequest", request_id = "bx", ts = 30 }),
    vim.json.encode({ event_id = "bc2", provider = "codex", run_id = s_cx.run_id, event = "PostToolUse", request_id = "bx", ts = 31 }),
  }, "\n") .. "\n")
  journal.replay_run(s_cx.run_id)
  notify.set_notify_fn(nil)
  H.assert_eq(#alerts, 0, "resolved mid-batch permission request emits no stale alert")
  H.assert_eq(s_cx.status, "working", "final batch status is working")

  -- 5. next_needs_you skips attached_elsewhere read-only sessions
  local s_ro = terminal.start_session({ space = sp, provider = "copilot" })
  s_ro.status = "needs_you"
  s_ro.needs_you_since = 1
  s_ro.attached_elsewhere = true
  s_cx.status = "needs_you"
  s_cx.needs_you_since = 50
  s_cx.attached_elsewhere = false
  local picked = status.next_needs_you()
  H.assert_eq(picked and picked.id, s_cx.id, "triage skips attached_elsewhere session")
end)

H.test("Claude Code: womni-report subagent guards, lifecycle, shell promotion, and settings.json hooks", function()
  local env_cl = H.new_temp_env()
  H.setup_fresh_womni(env_cl)
  local providers = require("womni.providers")
  local sp = spaces.create_space("claude-sp", env_cl.space_a)

  -- 1. womni-report records Claude fields and filters subagents
  local run_id = "r_claude_rep"
  local rep_env = { WOMNI_RUN_ID = run_id, WOMNI_JOURNAL_DIR = env_cl.journal_dir }
  local r_ok = run_reporter({ "--provider", "claude", "--event", "PreToolUse" }, vim.json.encode({
    session_id = "cl-sess-1",
    tool_use_id = "toolu_123",
    tool_name = "Bash",
    notification_type = "permission_prompt",
    transcript_path = "/tmp/claude/main.jsonl",
  }), rep_env)
  H.assert_eq(r_ok.code, 0, "claude reporter exit 0")
  H.assert_eq(vim.trim(r_ok.stdout), "{}", "claude reporter prints {}")

  -- Subagent via agent_id must be filtered
  run_reporter({ "--provider", "claude", "--event", "Stop" }, vim.json.encode({
    session_id = "cl-sess-1",
    agent_id = "sub-agent-9",
    transcript_path = "/tmp/claude/main.jsonl",
  }), rep_env)
  -- Subagent via transcript_path containing /subagents/ must be filtered
  run_reporter({ "--provider", "claude", "--event", "Stop" }, vim.json.encode({
    session_id = "cl-sess-1",
    transcript_path = "/tmp/claude/projects/x/subagents/agent-1.jsonl",
  }), rep_env)

  local jlines = vim.split(util.read_file(vim.fs.joinpath(env_cl.journal_dir, run_id .. ".jsonl")) or "", "\n", { trimempty = true })
  H.assert_eq(#jlines, 1, "both Claude subagent events filtered")
  local rec = vim.json.decode(jlines[1])
  H.assert_eq(rec.provider, "claude", "provider recorded")
  H.assert_eq(rec.native_id, "cl-sess-1", "session_id -> native_id")
  H.assert_eq(rec.request_id, "toolu_123", "tool_use_id -> request_id")
  H.assert_eq(rec.tool_name, "Bash", "tool_name recorded")
  H.assert_eq(rec.notification_type, "permission_prompt", "notification_type recorded")

  -- 2. Lifecycle transitions + parallel PermissionRequest handling
  status.set_ui_focused(false)
  local s_cl = terminal.start_session({ space = sp, provider = "claude" })
  H.assert_eq(s_cl.status, "initial", "fresh Claude starts in initial")
  providers.apply_event(s_cl, { event = "SessionStart", run_id = s_cl.run_id, native_id = "cl-1", ts = 10 })
  H.assert_eq(s_cl.status, "idle", "SessionStart -> idle")
  H.assert_eq(s_cl.native_id, "cl-1", "native_id captured")
  providers.apply_event(s_cl, { event = "UserPromptSubmit", run_id = s_cl.run_id, ts = 11 })
  H.assert_eq(s_cl.status, "working", "UserPromptSubmit -> working")
  providers.apply_event(s_cl, { event = "PermissionRequest", run_id = s_cl.run_id, request_id = "p1", tool_name = "Edit", ts = 12 })
  H.assert_eq(s_cl.status, "needs_you", "PermissionRequest -> needs_you")
  H.assert_eq(s_cl.needs_you_reason, "approve Edit", "tool reason captured")
  providers.apply_event(s_cl, { event = "PermissionRequest", run_id = s_cl.run_id, request_id = "p2", tool_name = "Bash", ts = 13 })
  providers.apply_event(s_cl, { event = "PostToolUseFailure", run_id = s_cl.run_id, request_id = "p1", ts = 14 })
  H.assert_eq(s_cl.status, "needs_you", "stays needs_you while p2 pending")
  providers.apply_event(s_cl, { event = "PostToolUse", run_id = s_cl.run_id, request_id = "p2", ts = 15 })
  H.assert_eq(s_cl.status, "working", "moves to working once all pending cleared")
  providers.apply_event(s_cl, { event = "Notification", run_id = s_cl.run_id, notification_type = "elicitation_dialog", ts = 16 })
  H.assert_eq(s_cl.status, "needs_you", "elicitation_dialog -> needs_you")
  H.assert_eq(s_cl.needs_you_reason, "input needed", "elicitation reason captured")
  providers.apply_event(s_cl, { event = "Stop", run_id = s_cl.run_id, ts = 17 })
  H.assert_eq(s_cl.status, "done", "Stop -> done")
  providers.apply_event(s_cl, { event = "Notification", run_id = s_cl.run_id, notification_type = "idle_prompt", ts = 18 })
  H.assert_eq(s_cl.status, "done", "idle_prompt ignored")
  providers.apply_event(s_cl, { event = "SessionEnd", run_id = s_cl.run_id, ts = 19 })
  H.assert_eq(s_cl.status, "idle", "SessionEnd -> idle")

  -- 3. Shell-hosted Claude auto-promotion and revert on SessionEnd
  local s_sh = terminal.start_session({ space = sp, provider = "shell" })
  providers.apply_event(s_sh, { provider = "claude", event = "UserPromptSubmit", run_id = s_sh.run_id, ts = 20 })
  H.assert_eq(s_sh.active_provider, "claude", "shell promoted to claude")
  H.assert_eq(s_sh.status, "working", "shell-hosted claude working")
  providers.apply_event(s_sh, { provider = "claude", event = "SessionEnd", run_id = s_sh.run_id, ts = 21 })
  H.assert_eq(s_sh.active_provider, nil, "shell reverted after claude SessionEnd")
  H.assert_eq(s_sh.status, "idle", "shell back to idle")
  status.set_ui_focused(true)

  -- 4. hooks.setup_claude preserves settings.json keys & user hooks, is idempotent, refuses malformed JSON
  local cpath = env_cl.claude_hooks
  util.atomic_write_json(cpath, {
    model = "claude-sonnet-4-6",
    permissions = { allow = { "Bash(git:*)" } },
    hooks = {
      Stop = {
        { matcher = "", hooks = { { type = "command", command = "echo user-hook" } } },
      },
    },
  })
  local ok1, err1 = hooks.setup_claude(cpath)
  H.assert_true(ok1, err1)
  local ok2, err2 = hooks.setup_claude(cpath)
  H.assert_true(ok2, err2)
  H.assert_true(hooks.is_provider_installed("claude"), "claude hooks reported installed")
  local parsed = util.read_json(cpath)
  H.assert_eq(parsed.model, "claude-sonnet-4-6", "model setting preserved")
  H.assert_eq(parsed.permissions.allow[1], "Bash(git:*)", "permissions preserved")
  H.assert_eq(#parsed.hooks.Stop, 2, "user hook preserved and womni hook idempotent")
  H.assert_eq(parsed.hooks.Stop[1].hooks[1].command, "echo user-hook", "user Stop hook intact")

  local bad_path = vim.fs.joinpath(env_cl.hooks_dir, "bad_claude_settings.json")
  util.atomic_write_file(bad_path, "{broken json")
  local ok_bad = hooks.setup_claude(bad_path)
  H.assert_false(ok_bad, "refuses malformed claude settings.json")
  H.assert_eq(util.read_file(bad_path), "{broken json", "malformed file untouched")
end)

H.test("Terminal-mode-safe commands and :WomniToggle work cleanly without wrappers", function()
  local env_tm = H.new_temp_env()
  local ctx_tm = H.setup_fresh_womni(env_tm)
  local sidebar = require("womni.sidebar")
  local sp1 = spaces.create_space("tm-one", env_tm.space_a)
  local sp2 = spaces.create_space("tm-two", env_tm.space_b)
  terminal.set_jobstart(function(_cmd, opts)
    return vim.fn.jobstart({ "sh", "-c", "sleep 5" }, opts)
  end)
  local s1 = terminal.start_session({ space = sp1, provider = "codex" })
  local s2 = terminal.start_session({ space = sp2, provider = "claude" })
  local s_done = terminal.start_session({ space = sp2, provider = "agy" })
  terminal.set_jobstart(function(cmd, opts)
    local id = ctx_tm.mock_jobs.next_id
    ctx_tm.mock_jobs.next_id = ctx_tm.mock_jobs.next_id + 1
    table.insert(ctx_tm.mock_jobs.launched, { id = id, cmd = cmd, opts = opts })
    return id
  end)
  s2.status = "needs_you"
  s2.needs_you_since = 10
  s_done.status = "done"
  s_done.done_since = 20

  -- 1. :WomniToggle exists and toggles sidebar open/closed
  H.assert_true(vim.fn.exists(":WomniToggle") == 2, ":WomniToggle command registered")
  vim.cmd("WomniToggle")
  H.assert_true(sidebar.is_open(), ":WomniToggle opened sidebar")
  vim.cmd("WomniToggle")
  H.assert_false(sidebar.is_open(), ":WomniToggle closed sidebar")

  -- 2. Simulate Terminal mode via nvim_get_mode override
  local orig_get_mode = vim.api.nvim_get_mode
  local orig_select = vim.ui.select
  local orig_cmd = vim.cmd
  local fake_mode = "t"
  local cmds = {}
  local ok_tm, err_tm = pcall(function()
    vim.api.nvim_get_mode = function()
      return { mode = fake_mode, blocking = false }
    end
    vim.cmd = function(c)
      if c == "stopinsert" then
        fake_mode = "n"
        table.insert(cmds, c)
        return
      elseif c == "startinsert" then
        fake_mode = "t"
        table.insert(cmds, c)
        return
      end
      return orig_cmd(c)
    end

    -- Empty triage commands must stay in Terminal mode (do not call stopinsert)
    local saved_s2_status, saved_done_status = s2.status, s_done.status
    s2.status = "idle"
    s_done.status = "idle"
    status.clear_triage()
    spaces.switch_space(sp1.id)
    actions.open_session(s1.id)
    fake_mode = "t"
    cmds = {}
    H.assert_eq(actions.next_input(), nil, "empty next_input returns nil")
    H.assert_eq(actions.next_done(), nil, "empty next_done returns nil")
    H.assert_false(actions.back(), "empty back returns false")
    H.assert_eq(#cmds, 0, "empty triage commands do not call stopinsert")
    H.assert_eq(fake_mode, "t", "empty triage commands stay in terminal mode")
    s2.status = saved_s2_status
    s_done.status = saved_done_status

    -- next_input from Terminal mode captures origin with was_insert = true and jumps
    spaces.switch_space(sp1.id)
    actions.open_session(s1.id)
    fake_mode = "t"
    cmds = {}
    actions.next_input()
    H.assert_eq(cmds[1], "stopinsert", "next_input stopped insert from terminal mode")
    H.assert_true(vim.wait(500, function()
      return store.state.active_space_id == sp2.id and vim.api.nvim_get_current_buf() == s2.bufnr
    end, 10), "next_input scheduled jump to s2")
    local origin = status.get_triage_origin()
    H.assert_true(origin ~= nil and origin.space_id == sp1.id and origin.was_insert == true, "origin preserved was_insert=true")

    -- back() returns cleanly to s1
    fake_mode = "t"
    actions.back()
    H.assert_true(vim.wait(500, function()
      return store.state.active_space_id == sp1.id and vim.api.nvim_get_current_buf() == s1.bufnr
    end, 10), "back scheduled return to s1")

    -- next_done from Terminal mode jumps and acknowledges
    fake_mode = "t"
    actions.next_done()
    H.assert_true(vim.wait(500, function()
      return store.state.active_space_id == sp2.id and vim.api.nvim_get_current_buf() == s_done.bufnr
    end, 10), "next_done scheduled jump to s_done")

    -- focus_sidebar from Terminal mode opens/focuses sidebar (first call may show one-time splash popup)
    local splash = require("womni.splash")
    fake_mode = "t"
    actions.focus_sidebar()
    H.assert_true(vim.wait(500, function()
      return sidebar.is_open() and (sidebar.is_sidebar_win(vim.api.nvim_get_current_win()) or splash.is_popup_open())
    end, 10), "focus_sidebar scheduled open from terminal mode")
    splash.close_popup()
    fake_mode = "t"
    actions.focus_sidebar()
    H.assert_true(vim.wait(500, function()
      return sidebar.is_open() and sidebar.is_sidebar_win(vim.api.nvim_get_current_win())
    end, 10), "focus_sidebar scheduled focus from terminal mode")
    sidebar.close()

    -- goto_picker from Terminal mode opens picker
    local picker_opened = false
    vim.ui.select = function(_items, _opts, cb)
      picker_opened = true
      cb(nil)
    end
    fake_mode = "t"
    actions.goto_picker()
    H.assert_true(vim.wait(500, function() return picker_opened end, 10), "goto_picker scheduled from terminal mode")

    -- toggle_zoom from Terminal mode zooms & unzooms right-hand split and restores Terminal mode
    spaces.switch_space(sp2.id)
    actions.open_session(s2.id)
    actions.open_session(s_done.id, { force_split = true, split_cmd = "rightbelow vsplit" })
    H.assert_eq(vim.api.nvim_get_current_buf(), s_done.bufnr, "right-hand split focused on s_done")
    fake_mode = "t"
    cmds = {}
    actions.toggle_zoom()
    H.assert_true(vim.wait(500, function() return spaces.is_zoomed(sp2) end, 10), "toggle_zoom zoomed from terminal mode")
    H.assert_eq(vim.api.nvim_get_current_buf(), s_done.bufnr, "zoom keeps s_done buffer focused")
    H.assert_eq(cmds[#cmds], "startinsert", "zoom restores terminal insert mode")
    fake_mode = "t"
    cmds = {}
    actions.toggle_zoom()
    H.assert_true(vim.wait(500, function() return not spaces.is_zoomed(sp2) end, 10), "toggle_zoom unzoomed from terminal mode")
    H.assert_eq(vim.api.nvim_get_current_buf(), s_done.bufnr, "unzoom restores s_done buffer focus")
    H.assert_eq(cmds[#cmds], "startinsert", "unzoom restores terminal insert mode even if win id changed")
    H.assert_eq(fake_mode, "t", "unzoom leaves terminal back in insert mode")

    -- Rejected triage jumps (live ownership refused) restore Terminal mode on origin pane
    local orig_verify = terminal.verify_live_ownership
    terminal.verify_live_ownership = function()
      return false, "session attached elsewhere"
    end
    local ok_rj, err_rj = pcall(function()
      spaces.switch_space(sp1.id)
      actions.open_session(s1.id)
      s2.status = "needs_you"
      s_done.status = "done"

      fake_mode = "t"
      cmds = {}
      actions.next_input()
      H.assert_true(vim.wait(500, function() return cmds[#cmds] == "startinsert" end, 10), "rejected next_input restored startinsert")
      H.assert_eq(vim.api.nvim_get_current_buf(), s1.bufnr, "rejected next_input kept origin buffer focused")
      H.assert_eq(fake_mode, "t", "rejected next_input stayed in terminal mode")

      fake_mode = "t"
      cmds = {}
      actions.next_done()
      H.assert_true(vim.wait(500, function() return cmds[#cmds] == "startinsert" end, 10), "rejected next_done restored startinsert")
      H.assert_eq(vim.api.nvim_get_current_buf(), s1.bufnr, "rejected next_done kept origin buffer focused")
      H.assert_eq(fake_mode, "t", "rejected next_done stayed in terminal mode")
    end)
    terminal.verify_live_ownership = orig_verify
    if not ok_rj then
      error(err_rj, 0)
    end
  end)
  vim.api.nvim_get_mode = orig_get_mode
  vim.ui.select = orig_select
  vim.cmd = orig_cmd
  for _, sess in ipairs({ s1, s2, s_done }) do
    if sess.job_id and sess.job_id > 0 then
      pcall(vim.fn.jobstop, sess.job_id)
    end
  end
  if not ok_tm then
    error(err_tm, 0)
  end
end)

H.test("pre-launch and pre-resume hook prompts and health stale reporting", function()
  local env_hp = H.new_temp_env()
  H.setup_fresh_womni(env_hp)
  local copilot = require("womni.providers.copilot")
  local orig_select = vim.ui.select
  local orig_notify = vim.notify
  local orig_health_warn = vim.health.warn
  local orig_health_ok = vim.health.ok
  local orig_health_error = vim.health.error
  local orig_get_mode = vim.api.nvim_get_mode
  local orig_list_uis = vim.api.nvim_list_uis
  local orig_cmd = vim.cmd
  local orig_reporter = config.get().reporter_path

  local ok_hp, err_hp = pcall(function()
    local sp = spaces.create_space("hp_proj", env_hp.space_a)
    local notes = {}
    local select_calls = {}
    local next_choice = nil

    vim.notify = function(msg, level)
      table.insert(notes, { msg = tostring(msg), level = level })
    end
    vim.ui.select = function(items, sopts, cb)
      table.insert(select_calls, { items = items, opts = sopts })
      if next_choice == nil then
        cb(nil)
        return
      end
      for _, it in ipairs(items) do
        if it.id == next_choice then
          cb(it)
          return
        end
      end
      cb(nil)
    end

    -- 1. Missing hooks: Cancel aborts launch and leaves hooks missing
    actions.reset_hook_warnings()
    next_choice = "cancel"
    local c_sess = actions.start_provider("codex", env_hp.space_a, { space = sp, prompt_hooks = true })
    H.assert_eq(c_sess, nil, "cancel returned nil session")
    H.assert_eq(#select_calls, 1, "prompted for missing hooks")
    H.assert_contains(select_calls[1].opts.prompt, "not set up")
    H.assert_eq(#store.sessions_in_space(sp.id), 0, "cancel did not create session")
    H.assert_false(hooks.provider_status("codex").installed, "cancel left hooks missing")

    -- 2. Missing hooks: Run :WomniSetupHooks & start installs hooks, notifies, returns (sess, nil)
    notes = {}
    select_calls = {}
    next_choice = "setup"
    local started_sess, started_err = actions.start_provider("codex", env_hp.space_a, { space = sp, prompt_hooks = true })
    H.assert_true(started_sess ~= nil, "sync setup returned created session")
    H.assert_eq(started_err, nil, "sync setup returned nil err")
    H.assert_eq(#select_calls, 1, "prompted again before setup")
    H.assert_true(hooks.provider_status("codex").installed, "setup installed codex hooks")
    local notified_setup = false
    for _, n in ipairs(notes) do
      if n.msg:find("womni hooks:", 1, true) then notified_setup = true end
    end
    H.assert_true(notified_setup, "user notified after hook setup")
    local live_sessions = store.sessions_in_space(sp.id)
    H.assert_eq(#live_sessions, 1, "session started after hook setup")
    local s1 = live_sessions[1]

    -- 3. Live open_session does NOT prompt even when reporter_path becomes stale
    local other_reporter = vim.fs.joinpath(env_hp.base, "other", "womni-report")
    local orig_content = assert(util.read_file(orig_reporter))
    H.assert_true(util.atomic_write_file(other_reporter, orig_content))
    assert(vim.uv.fs_chmod(other_reporter, tonumber("700", 8)))
    config.get().reporter_path = other_reporter
    actions.reset_hook_warnings()
    select_calls = {}
    actions.open_session(s1.id, { prompt_hooks = true })
    H.assert_eq(#select_calls, 0, "live session attach did not prompt for hooks")

    -- 4. Stopped open_session prompts for stale hooks; Run :WomniSetupHooks & resume returns true
    s1.status = "stopped"
    notes = {}
    select_calls = {}
    next_choice = "setup"
    local resumed_ok = actions.open_session(s1.id, { prompt_hooks = true })
    H.assert_true(resumed_ok, "sync resume returned true")
    H.assert_eq(#select_calls, 1, "stopped session resume prompted for stale hooks")
    H.assert_contains(select_calls[1].opts.prompt, "different womni path")
    H.assert_true(hooks.provider_status("codex").installed, "resume prompt updated hooks to current path")
    H.assert_false(hooks.provider_status("codex").stale, "hooks no longer stale after resume prompt")
    H.assert_true(s1.status ~= "stopped", "stopped session resumed after hook update")

    -- 5. Start without updating hooks launches and suppresses repeat prompt for that provider
    config.get().reporter_path = orig_reporter
    actions.reset_hook_warnings()
    select_calls = {}
    next_choice = "skip"
    actions.start_provider("codex", env_hp.space_a, { space = sp, prompt_hooks = true })
    H.assert_eq(#select_calls, 1, "prompted before skip")
    H.assert_true(hooks.provider_status("codex").stale, "skip left hooks stale")
    H.assert_eq(#store.sessions_in_space(sp.id), 2, "skip still started session")
    select_calls = {}
    actions.start_provider("codex", env_hp.space_a, { space = sp, prompt_hooks = true })
    H.assert_eq(#select_calls, 0, "skip suppressed repeat prompt for codex")

    -- 6. Non-interactive mode warns via vim.notify with provider label without calling vim.ui.select
    actions.reset_hook_warnings()
    notes = {}
    select_calls = {}
    actions.start_provider("codex", env_hp.space_a, { space = sp, prompt_hooks = false })
    H.assert_eq(#select_calls, 0, "non-interactive did not call vim.ui.select")
    local warned_ni = false
    for _, n in ipairs(notes) do
      if n.msg:find("Codex hooks", 1, true)
        and n.msg:find("different reporter path", 1, true)
        and n.level == vim.log.levels.WARN
      then
        warned_ni = true
      end
    end
    H.assert_true(warned_ni, "non-interactive warned about stale reporter path with label")

    -- 7. health.check() warns on stale hooks and reports ok after setup_all()
    local health_warns = {}
    local health_oks = {}
    local health_errs = {}
    vim.health.warn = function(msg) table.insert(health_warns, tostring(msg)) end
    vim.health.ok = function(msg) table.insert(health_oks, tostring(msg)) end
    vim.health.error = function(msg) table.insert(health_errs, tostring(msg)) end
    require("womni.health").check()
    local saw_stale_warn = false
    for _, w in ipairs(health_warns) do
      if w:find("different reporter path", 1, true) then saw_stale_warn = true end
    end
    H.assert_true(saw_stale_warn, "health.check warned about stale reporter path")

    hooks.setup_all()
    health_warns = {}
    health_oks = {}
    require("womni.health").check()
    local saw_codex_ok = false
    for _, o in ipairs(health_oks) do
      if o:find("codex hooks registered", 1, true) then saw_codex_ok = true end
    end
    H.assert_true(saw_codex_ok, "health.check reported codex hooks ok after setup_all")

    -- 8. Malformed JSON hooks file: status.error set, health.error emitted, setup omitted from prompt
    util.atomic_write_file(env_hp.codex_hooks, "{ broken json")
    local bad_status = hooks.provider_status("codex")
    H.assert_false(bad_status.installed, "malformed json not installed")
    H.assert_true(type(bad_status.error) == "string" and bad_status.error ~= "", "malformed json sets error")
    health_errs = {}
    require("womni.health").check()
    local saw_malformed_err = false
    for _, e in ipairs(health_errs) do
      if e:find("codex hooks file unreadable/malformed", 1, true) then saw_malformed_err = true end
    end
    H.assert_true(saw_malformed_err, "health.check reported malformed codex hooks error")
    actions.reset_hook_warnings()
    select_calls = {}
    next_choice = "cancel"
    actions.start_provider("codex", env_hp.space_a, { space = sp, prompt_hooks = true })
    H.assert_eq(#select_calls, 1, "prompted on malformed json")
    local has_setup_choice = false
    for _, it in ipairs(select_calls[1].items) do
      if it.id == "setup" then has_setup_choice = true end
    end
    H.assert_false(has_setup_choice, "malformed json prompt omits setup choice")

    -- 9. Terminal-mode deferral returns nil, nil, runs stopinsert, and restores startinsert on cancel
    -- Also test failed setup race restoring startinsert and warning
    assert(vim.uv.fs_unlink(env_hp.codex_hooks))
    local t_buf = vim.api.nvim_create_buf(false, true)
    local t_job = vim.api.nvim_buf_call(t_buf, function()
      return vim.fn.jobstart({ "sh", "-c", "sleep 5" }, { term = true })
    end)
    vim.api.nvim_set_current_buf(t_buf)
    local fake_mode = "t"
    local cmds = {}
    vim.api.nvim_get_mode = function() return { mode = fake_mode } end
    vim.cmd = function(c)
      table.insert(cmds, c)
      if c == "stopinsert" then fake_mode = "n" end
      if c == "startinsert" then fake_mode = "t" end
    end
    actions.reset_hook_warnings()
    select_calls = {}
    next_choice = "cancel"
    local t_r1, t_r2 = actions.start_provider("codex", env_hp.space_a, { space = sp, prompt_hooks = true })
    H.assert_eq(t_r1, nil, "terminal deferral did not return true")
    H.assert_eq(t_r2, nil, "terminal deferral returned nil err")
    H.assert_true(vim.wait(500, function() return #select_calls == 1 and cmds[#cmds] == "startinsert" end, 10),
      "terminal-mode cancel ran prompt and restored startinsert")

    -- Race: file becomes malformed between status check and setup callback
    fake_mode = "t"
    cmds = {}
    notes = {}
    select_calls = {}
    vim.ui.select = function(items, sopts, cb)
      table.insert(select_calls, { items = items, opts = sopts })
      util.atomic_write_file(env_hp.codex_hooks, "{ corrupted during prompt")
      for _, it in ipairs(items) do
        if it.id == "setup" then cb(it); return end
      end
      cb(nil)
    end
    local count_before_race = #store.sessions_in_space(sp.id)
    actions.reset_hook_warnings()
    actions.start_provider("codex", env_hp.space_a, { space = sp, prompt_hooks = true })
    H.assert_true(vim.wait(500, function() return #select_calls == 1 and cmds[#cmds] == "startinsert" end, 10),
      "failed setup in terminal mode restored startinsert")
    H.assert_eq(#store.sessions_in_space(sp.id), count_before_race, "failed setup aborted launch")
    local saw_warn_setup = false
    for _, n in ipairs(notes) do
      if n.msg:find("womni hooks:", 1, true) and n.level == vim.log.levels.WARN then
        saw_warn_setup = true
      end
    end
    H.assert_true(saw_warn_setup, "setup_hooks notified WARN on malformed file")

    -- Restore terminal mocks and clean malformed file
    vim.api.nvim_get_mode = orig_get_mode
    vim.cmd = orig_cmd
    if t_job and t_job > 0 then pcall(vim.fn.jobstop, t_job) end
    if vim.api.nvim_buf_is_valid(t_buf) then pcall(vim.api.nvim_buf_delete, t_buf, { force = true }) end
    assert(vim.uv.fs_unlink(env_hp.codex_hooks))

    -- 10. Async vim.ui.select: deleting explicit opts.space before callback aborts cleanly
    local bg_sp = spaces.create_space("bg_ephemeral", env_hp.space_b)
    local async_cb = nil
    vim.ui.select = function(items, sopts, cb)
      async_cb = function()
        for _, it in ipairs(items) do
          if it.id == "skip" then cb(it); return end
        end
        cb(nil)
      end
    end
    notes = {}
    actions.reset_hook_warnings()
    local a_r1, a_r2 = actions.start_provider("codex", env_hp.space_b, { space = bg_sp, prompt_hooks = true })
    H.assert_eq(a_r1, nil, "async start_provider returned nil session")
    H.assert_eq(a_r2, nil, "async start_provider returned nil err")
    actions.delete_space(bg_sp.id, { force = true })
    async_cb()
    H.assert_eq(#store.sessions_in_space(bg_sp.id), 0, "deleted space did not spawn orphan session")
    local saw_missing_sp = false
    for _, n in ipairs(notes) do
      if n.msg:find("target space no longer exists", 1, true) then saw_missing_sp = true end
    end
    H.assert_true(saw_missing_sp, "warned when explicit target space was deleted during prompt")

    -- 11. resume_copilot_session chains session pick -> hook prompt
    hooks.setup_all()
    config.get().reporter_path = vim.fs.joinpath(env_hp.base, "other", "womni-report")
    copilot.set_list_runner(function()
      return {
        code = 0,
        stdout = vim.json.encode({
          sessions = {
            {
              resumeId = "cop-hook-prompt-id",
              name = "Prompted Copilot",
              cwd = env_hp.space_a,
              modifiedAt = "2026-05-10T03:00:00Z",
            },
          },
        }),
        stderr = "",
      }
    end)
    local cop_selects = {}
    vim.ui.select = function(items, sopts, cb)
      table.insert(cop_selects, sopts.prompt)
      if sopts.prompt:find("Resume Copilot session", 1, true) then
        cb(items[1])
      else
        for _, it in ipairs(items) do
          if it.id == "cancel" then cb(it); return end
        end
        cb(nil)
      end
    end
    actions.reset_hook_warnings()
    actions.resume_copilot_session(sp.id, { prompt_hooks = true })
    H.assert_eq(#cop_selects, 2, "resume_copilot_session chained session pick -> hook prompt")
    H.assert_contains(cop_selects[2], "Copilot hooks")
    copilot.set_list_runner(nil)

    -- 12. Placeholder <CR> resume triggers hook prompt when UI list is non-empty
    config.get().reporter_path = orig_reporter
    hooks.setup_all()
    config.get().reporter_path = vim.fs.joinpath(env_hp.base, "other", "womni-report")
    s1.status = "stopped"
    s1.bufnr = nil
    local pbuf = spaces.get_or_create_placeholder(s1)
    vim.api.nvim_list_uis = function() return { { width = 80, height = 24 } } end
    local ph_selects = {}
    vim.ui.select = function(items, sopts, cb)
      table.insert(ph_selects, sopts.prompt)
      for _, it in ipairs(items) do
        if it.id == "cancel" then cb(it); return end
      end
      cb(nil)
    end
    actions.reset_hook_warnings()
    local cr_map = nil
    for _, km in ipairs(vim.api.nvim_buf_get_keymap(pbuf, "n")) do
      if km.lhs == "<CR>" then cr_map = km end
    end
    H.assert_true(cr_map ~= nil and cr_map.callback ~= nil, "placeholder buffer has <CR> keymap")
    cr_map.callback()
    H.assert_eq(#ph_selects, 1, "placeholder <CR> triggered hook prompt")
    H.assert_eq(s1.status, "stopped", "cancelling placeholder hook prompt kept session stopped")

    -- 13. Implicit original Space deleted during async prompt aborts; relative "." cwd captured pre-prompt
    vim.api.nvim_list_uis = orig_list_uis
    config.get().reporter_path = orig_reporter
    hooks.setup_all()
    local sp_orig = spaces.create_space("sp_orig", env_hp.space_a)
    local sp_other = spaces.create_space("sp_other", env_hp.space_b)
    local orig_cwd_dir = vim.fn.getcwd()
    local ok_cwd, err_cwd = pcall(function()
      -- Part A: switch away & delete implicit original Space while prompt is pending
      spaces.switch_space(sp_orig.id, { focus_last = false })
      vim.fn.chdir(env_hp.space_a)
      config.get().reporter_path = other_reporter
      local pending_cb = nil
      vim.ui.select = function(items, _sopts, cb)
        pending_cb = function()
          for _, it in ipairs(items) do
            if it.id == "skip" then cb(it); return end
          end
          cb(nil)
        end
      end
      notes = {}
      actions.reset_hook_warnings()
      actions.start_provider("codex", ".", { prompt_hooks = true })
      spaces.switch_space(sp_other.id, { focus_last = false })
      vim.fn.chdir(env_hp.space_b)
      actions.delete_space(sp_orig.id, { force = true })
      local other_count_before = #store.sessions_in_space(sp_other.id)
      pending_cb()
      H.assert_eq(#store.sessions_in_space(sp_other.id), other_count_before, "deleted implicit original Space did not redirect into active Space")
      local saw_orig_missing = false
      for _, n in ipairs(notes) do
        if n.msg:find("target space no longer exists", 1, true) then saw_orig_missing = true end
      end
      H.assert_true(saw_orig_missing, "warned when implicit original Space disappeared during prompt")

      -- Part B: relative "." cwd resolves against pre-prompt directory even after switching tabs/cwd
      local sp_keep = spaces.create_space("sp_keep", env_hp.space_a)
      spaces.switch_space(sp_keep.id, { focus_last = false })
      vim.fn.chdir(env_hp.space_a)
      pending_cb = nil
      actions.reset_hook_warnings()
      actions.start_provider("codex", ".", { prompt_hooks = true })
      spaces.switch_space(sp_other.id, { focus_last = false })
      vim.fn.chdir(env_hp.space_b)
      pending_cb()
      local keep_sessions = store.sessions_in_space(sp_keep.id)
      H.assert_eq(#keep_sessions, 1, "session launched in original Space")
      H.assert_eq(keep_sessions[1].cwd, util.normalize_dir(env_hp.space_a), "relative '.' cwd resolved before Space switch")
    end)
    vim.fn.chdir(orig_cwd_dir)
    if not ok_cwd then
      error(err_cwd, 0)
    end

    -- 14. Two pending Copilot resume prompts for the same resumeId create only one session
    config.get().reporter_path = orig_reporter
    hooks.setup_all()
    config.get().reporter_path = other_reporter
    copilot.set_list_runner(function()
      return {
        code = 0,
        stdout = vim.json.encode({
          sessions = {
            {
              resumeId = "cop-dedup-id",
              name = "Dedup Copilot",
              cwd = env_hp.space_a,
              modifiedAt = "2026-05-10T03:00:00Z",
            },
          },
        }),
        stderr = "",
      }
    end)
    local queued_confirm = {}
    vim.ui.select = function(items, sopts, cb)
      if sopts.prompt:find("Resume Copilot session", 1, true) then
        cb(items[1])
      else
        table.insert(queued_confirm, function()
          for _, it in ipairs(items) do
            if it.id == "skip" then cb(it); return end
          end
          cb(nil)
        end)
      end
    end
    actions.reset_hook_warnings()
    actions.resume_copilot_session(sp.id, { prompt_hooks = true })
    actions.resume_copilot_session(sp.id, { prompt_hooks = true })
    H.assert_eq(#queued_confirm, 2, "two Copilot hook prompts queued")
    queued_confirm[1]()
    queued_confirm[2]()
    local dedup_count = 0
    for _, s in ipairs(store.all_sessions()) do
      if s.native_id == "cop-dedup-id" then dedup_count = dedup_count + 1 end
    end
    H.assert_eq(dedup_count, 1, "confirming both pending Copilot resumes created only one session")
    copilot.set_list_runner(nil)

    -- 15. Missing reporter executable blocks setup & launch when choosing setup
    local missing_rep = vim.fs.joinpath(env_hp.base, "no-such-dir", "womni-report")
    assert(vim.uv.fs_unlink(env_hp.codex_hooks))
    config.get().reporter_path = missing_rep
    vim.ui.select = function(items, _sopts, cb)
      for _, it in ipairs(items) do
        if it.id == "setup" then cb(it); return end
      end
      cb(nil)
    end
    notes = {}
    actions.reset_hook_warnings()
    local before_miss = #store.sessions_in_space(sp.id)
    local m_r1, m_r2 = actions.start_provider("codex", env_hp.space_a, { space = sp, prompt_hooks = true })
    H.assert_eq(m_r1, nil, "missing reporter setup did not start session")
    H.assert_eq(m_r2, nil, "missing reporter setup returned nil err")
    H.assert_eq(#store.sessions_in_space(sp.id), before_miss, "missing reporter did not add session")
    H.assert_false(util.file_exists(env_hp.codex_hooks), "missing reporter did not write codex hooks")
    local saw_miss_warn = false
    for _, n in ipairs(notes) do
      if n.msg:find("missing or not executable", 1, true) and n.level == vim.log.levels.WARN then
        saw_miss_warn = true
      end
    end
    H.assert_true(saw_miss_warn, "setup warned about missing reporter executable")
  end)

  copilot.set_list_runner(nil)
  vim.ui.select = orig_select
  vim.notify = orig_notify
  vim.health.warn = orig_health_warn
  vim.health.ok = orig_health_ok
  vim.health.error = orig_health_error
  vim.api.nvim_get_mode = orig_get_mode
  vim.api.nvim_list_uis = orig_list_uis
  vim.cmd = orig_cmd
  config.get().reporter_path = orig_reporter
  actions.reset_hook_warnings()
  if not ok_hp then
    error(err_hp, 0)
  end
end)

H.summary("test_status_triage")
