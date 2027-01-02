local config = require("womni.config")
local journal = require("womni.journal")
local providers = require("womni.providers")
local spaces = require("womni.spaces")
local status = require("womni.status")
local store = require("womni.store")
local tmux = require("womni.tmux")
local util = require("womni.util")

local M = {}

local jobstart_fn = nil
local jobpid_fn = nil

function M.set_jobstart(fn)
  jobstart_fn = fn
end

function M.set_jobpid(fn)
  jobpid_fn = fn
end

local function default_jobstart(cmd, opts)
  return vim.fn.jobstart(cmd, opts)
end

local function get_jobpid(job_id)
  if not job_id or job_id <= 0 then
    return nil
  end
  if jobpid_fn then
    return jobpid_fn(job_id)
  end
  local ok, pid = pcall(vim.fn.jobpid, job_id)
  if ok and type(pid) == "number" and pid > 0 then
    return pid
  end
  return nil
end

function M.is_our_sole_client(sess, tmux_name, attached_count, clients_override)
  if (attached_count or 0) ~= 1 then
    return false, nil
  end
  if not sess or not sess.bufnr or not vim.api.nvim_buf_is_valid(sess.bufnr) or not sess.job_id then
    return false, nil
  end
  local my_pid = get_jobpid(sess.job_id)
  if not my_pid then
    return false, nil
  end
  local clients = clients_override
  if clients == nil then
    clients = tmux.list_clients(tmux_name or sess.tmux_session)
  end
  if not clients or #clients ~= 1 then
    return false, nil
  end
  if clients[1].pid == my_pid and clients[1].name and clients[1].name ~= "" then
    return true, clients[1].name
  end
  return false, nil
end

function M.verify_live_ownership(sess, _opts)
  if not sess then
    return false, "session not found"
  end
  local live, err = tmux.inspect_session(sess.tmux_session)
  if not live then
    return false, err or "failed to inspect tmux session"
  end
  if not live.exists then
    sess.attached_elsewhere = false
    sess.uncertain_owner = false
    return true, nil, { exists = false }
  end
  if live.owner ~= "1"
    or (sess.run_id and live.run_id ~= sess.run_id)
    or (live.session_id ~= "" and live.session_id ~= sess.id)
  then
    sess.uncertain_owner = true
    store.notify()
    return false, "session ownership or run identity changed"
  end
  local attached = tonumber(live.attached) or 0
  if attached == 0 then
    sess.attached_elsewhere = false
    sess.uncertain_owner = false
    return true, nil, { exists = true, live = live, attached = 0, client = nil }
  end
  if attached == 1 then
    local sole, client_name = M.is_our_sole_client(sess, sess.tmux_session, attached)
    if sole then
      sess.attached_elsewhere = false
      sess.uncertain_owner = false
      return true, nil, { exists = true, live = live, attached = 1, client = client_name }
    end
  end
  sess.attached_elsewhere = true
  store.notify()
  return false, "session is attached in another client"
end

local function replace_dead_session_buf(sess, old_buf)
  if not old_buf or not vim.api.nvim_buf_is_valid(old_buf) then
    return
  end
  local placeholder = nil
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == old_buf then
      if not placeholder then
        placeholder = spaces.get_or_create_placeholder(sess)
      end
      pcall(vim.api.nvim_win_set_buf, win, placeholder)
    end
  end
  pcall(vim.api.nvim_buf_delete, old_buf, { force = true })
end

local function parse_osc_title(seq)
  if type(seq) ~= "string" then
    return nil
  end
  -- Match OSC 0 or OSC 2: ESC ] 0|2 ; <title> (BEL or ST), allowing empty title resets
  local title = seq:match("^\27%][02];(.-)\7$")
    or seq:match("^\27%][02];(.-)\27\\$")
    or seq:match("^\27%][02];(.*)$")
  if title ~= nil then
    return title
  end
  return nil
end

local function parse_osc_progress(seq)
  if type(seq) ~= "string" then
    return nil, nil
  end
  -- Match OSC 9;4;<state>[;<progress>] (BEL or ST)
  local body = seq:match("^\27%]9;4;(.-)\7$")
    or seq:match("^\27%]9;4;(.-)\27\\$")
    or seq:match("^\27%]9;4;(.*)$")
  if not body then
    return nil, nil
  end
  local st, prog = body:match("^(%d+);?(%d*)$")
  if not st then
    return nil, nil
  end
  return tonumber(st), (prog ~= "" and tonumber(prog) or nil)
end

function M.handle_term_request(bufnr, seq)
  local sess = store.get_session_by_bufnr(bufnr)
  if not sess then
    return false
  end
  local title = parse_osc_title(seq)
  if title ~= nil then
    if title == "" or util.is_hostname_title(title) then
      sess.term_title = nil
      providers.apply_title(sess, "")
    else
      local clean = providers.normalize_title(sess, title)
      sess.term_title = clean
      providers.apply_title(sess, title)
    end
    sess.updated_at = util.now()
    store.notify()
    return true
  end
  local pstate, pprog = parse_osc_progress(seq)
  if pstate ~= nil then
    return providers.apply_progress(sess, pstate, pprog)
  end
  return false
end

function M.sync_buf_title(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  local sess = store.get_session_by_bufnr(bufnr)
  if not sess then
    return false
  end
  local t = vim.b[bufnr].term_title
  if type(t) == "string" then
    local buf_name = vim.api.nvim_buf_get_name(bufnr)
    if vim.startswith(t, "term://") or (buf_name ~= "" and t == buf_name) then
      return false
    end
    local norm = nil
    if t ~= "" and not util.is_hostname_title(t) then
      norm = providers.normalize_title(sess, t)
    end
    if norm ~= sess.term_title then
      sess.term_title = norm
      sess.updated_at = util.now()
      providers.apply_title(sess, (t ~= "" and not util.is_hostname_title(t)) and t or "")
      store.notify()
      return true
    end
  end
  return false
end

function M.finalize_stopped(sess, opts)
  opts = opts or {}
  local old_buf = opts.old_buf or sess.bufnr
  local old_run_id = sess.run_id
  -- Replay any unread journal events BEFORE stopping and pruning (preserves native_id!)
  if old_run_id and opts.replay ~= false then
    journal.replay_run(old_run_id, { skip_save = true, silent = true, stopping = true })
  end
  providers.on_session_stopped(sess)
  sess.active_provider = nil
  sess.bufnr = nil
  sess.job_id = nil
  sess.attached_elsewhere = false
  sess.uncertain_owner = false
  sess.last_exit_code = opts.exit_code
  sess.last_error = opts.error
  status.transition(sess, "stopped", { ts = util.now(), silent = true })
  if not opts.skip_replace_buf then
    replace_dead_session_buf(sess, old_buf)
  end
  local saved_ok, save_err = true, nil
  if not opts.skip_save then
    saved_ok, save_err = store.save()
    if saved_ok and old_run_id then
      journal.prune_run(old_run_id)
    end
  end
  if sess.placeholder_bufnr and vim.api.nvim_buf_is_valid(sess.placeholder_bufnr) then
    spaces.render_placeholder(sess)
  end
  if not opts.skip_save then
    store.notify()
  end
  return saved_ok, save_err
end

local function mark_stopped(sess, opts)
  return M.finalize_stopped(sess, opts)
end

function M.handle_client_exit(session_id, _exit_code, opts)
  opts = opts or {}
  local sess = store.get_session(session_id)
  if not sess then
    return
  end
  if opts.run_id and sess.run_id ~= opts.run_id then
    return
  end
  if opts.job_id and sess.job_id and sess.job_id ~= opts.job_id then
    return
  end
  if sess.status == "stopped" then
    -- Already handled (e.g., crash cleanup in reconcile() or stop_session);
    -- never overwrite captured last_exit_code / last_error with 0 / nil.
    return
  end
  local info, err = tmux.inspect_session(sess.tmux_session)
  if not info then
    -- Audit/inspect failed; detach client buffer without falsely marking stopped
    sess.bufnr = nil
    sess.job_id = nil
    store.state.audit_stale = true
    store.state.audit_error = err
    store.notify()
    return
  end

  if not info.exists then
    -- Clean exit (remain-on-exit failed destroyed the session immediately)
    local ok_save, save_err = mark_stopped(sess, { exit_code = 0, error = nil })
    if not ok_save then
      vim.notify("womni: failed to save stopped session state: " .. tostring(save_err), vim.log.levels.ERROR)
    end
    return
  end

  if info.pane_dead then
    -- Non-zero exit kept alive by remain-on-exit failed
    local attached = tonumber(info.attached) or 0
    local client_name = nil
    if attached > 0 then
      local sole, cname = M.is_our_sole_client(sess, sess.tmux_session, attached)
      if not sole then
        sess.attached_elsewhere = true
        sess.bufnr = nil
        sess.job_id = nil
        store.notify()
        return
      end
      client_name = cname
    end
    local captured = tmux.capture_pane(sess.tmux_session, { start = "-50" }) or ""
    local trimmed = vim.trim(captured)
    if trimmed == "" then
      trimmed = string.format("exited with status %s", tostring(info.pane_dead_status or "?"))
    end
    local killed, kerr = tmux.kill_session_guarded({
      name = sess.tmux_session,
      run_id = info.run_id or "",
      session_id = info.session_id or "",
      space_id = info.space_id or "",
      attached = attached,
      client = client_name,
      pane_dead = true,
    })
    if not killed then
      sess.bufnr = nil
      sess.job_id = nil
      store.notify()
      vim.notify("womni: failed to clean up crashed session: " .. tostring(kerr), vim.log.levels.WARN)
      return
    end
    local ok_save, save_err = M.finalize_stopped(sess, { exit_code = info.pane_dead_status, error = trimmed })
    if not ok_save then
      vim.notify("womni: failed to save crashed session state: " .. tostring(save_err), vim.log.levels.ERROR)
    end
    vim.notify(
      string.format("womni: %s exited with code %s", sess.label or sess.provider, tostring(info.pane_dead_status or "?")),
      vim.log.levels.ERROR
    )
    return
  end

  -- Session is still alive (client detached)
  local old_buf = sess.bufnr
  sess.bufnr = nil
  sess.job_id = nil
  if old_buf and vim.api.nvim_buf_is_valid(old_buf) then
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == old_buf then
        pcall(vim.api.nvim_win_set_buf, win, require("womni.splash").create_buf())
      end
    end
    pcall(vim.api.nvim_buf_delete, old_buf, { force = true })
  end
  if info.pane_title and info.pane_title ~= "" and not util.is_hostname_title(info.pane_title) then
    sess.term_title = providers.normalize_title(sess, info.pane_title)
    providers.apply_title(sess, info.pane_title)
  end
  local ok_save, save_err = store.save()
  if not ok_save then
    vim.notify("womni: failed to save detached session state: " .. tostring(save_err), vim.log.levels.ERROR)
  end
  store.notify()
end

function M.send_scroll_seq(bufnr, seq)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  if vim.bo[bufnr].buftype ~= "terminal" then
    return false
  end
  local chan = vim.bo[bufnr].channel
  if chan and chan > 0 then
    local ok = pcall(vim.api.nvim_chan_send, chan, seq)
    return ok
  end
  return false
end

local function attach_into_buffer(sess, opts)
  opts = opts or {}
  local sp = store.get_space(sess.space_id) or store.get_active_space()
  if not sp then
    return nil, "no space available for session"
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.b[buf].womni_session_id = sess.id

  local old_placeholder = sess.placeholder_bufnr
  local win = spaces.open_in_main_area(sp, buf, {
    reuse_placeholder_bufnr = old_placeholder,
    force_split = opts.force_split,
    split_cmd = opts.split_cmd,
    target_win = opts.target_win,
  })

  tmux.sync_config()
  local cmd = tmux.attach_cmd(sess.tmux_session)
  local launch = jobstart_fn or default_jobstart
  -- vim.fn.jobstart stringifies vim.NIL as "v:null"; build a clean env with clear_env = true
  local child_env = vim.fn.environ()
  child_env.TMUX = nil
  child_env.TMUX_PANE = nil
  if not child_env.TERM or child_env.TERM == "" or child_env.TERM == "dumb" then
    child_env.TERM = "xterm-256color"
  end
  local expected_run_id = sess.run_id
  local job_id = launch(cmd, {
    term = true,
    clear_env = true,
    env = child_env,
    on_exit = function(jid, code)
      vim.schedule(function()
        M.handle_client_exit(sess.id, code, { run_id = expected_run_id, job_id = jid })
      end)
    end,
  })

  if not job_id or job_id <= 0 then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    return nil, "failed to attach tmux client"
  end

  sess.bufnr = buf
  sess.job_id = job_id
  sess.placeholder_bufnr = nil
  vim.keymap.set("n", "<PageUp>", function() M.send_scroll_seq(buf, "\27[5~") end, { buffer = buf, silent = true, nowait = true, desc = "Scroll tmux pane up" })
  vim.keymap.set("n", "<PageDown>", function() M.send_scroll_seq(buf, "\27[6~") end, { buffer = buf, silent = true, nowait = true, desc = "Scroll tmux pane down" })
  vim.keymap.set("n", "<S-PageUp>", function() M.send_scroll_seq(buf, "\27[5;2~") end, { buffer = buf, silent = true, nowait = true, desc = "Scroll tmux pane up" })
  vim.keymap.set("n", "<S-PageDown>", function() M.send_scroll_seq(buf, "\27[6;2~") end, { buffer = buf, silent = true, nowait = true, desc = "Scroll tmux pane down" })
  if old_placeholder and vim.api.nvim_buf_is_valid(old_placeholder) then
    pcall(vim.api.nvim_buf_delete, old_placeholder, { force = true })
  end

  if opts.enter_insert then
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.cmd, "startinsert")
    end
  end

  store.notify()
  return buf, nil
end

local function session_env(sess)
  return {
    WOMNI_RUN_ID = sess.run_id,
    WOMNI_JOURNAL_DIR = config.journal_dir(),
    WOMNI_SESSION_ID = sess.id,
    WOMNI_PROVIDER = sess.provider,
  }
end

function M.start_session(opts)
  opts = opts or {}
  local sp = opts.space or store.get_active_space()
  if not sp then
    return nil, "no active space — create a space first"
  end
  local provider = tostring(opts.provider or "shell"):lower()
  local cwd = util.normalize_dir(opts.cwd or sp.dir)
  if not util.dir_exists(cwd) then
    return nil, "directory does not exist: " .. cwd
  end

  local session_id = opts.session_id or util.new_id("s")
  local run_id = util.new_id("r")
  local tmux_name = tmux.session_name(session_id)
  local native_id = opts.native_id
  if provider == "copilot" and (not native_id or native_id == "") and not opts.cmd then
    native_id = util.new_uuid()
  end
  local launch_cmd = opts.cmd or providers.launch_cmd(provider, {
    native_id = native_id,
    resume = opts.resume,
  })

  local sess = store.add_session({
    id = session_id,
    run_id = run_id,
    space_id = sp.id,
    provider = provider,
    native_id = native_id,
    custom_cmd = opts.cmd,
    label = opts.label,
    cwd = cwd,
    tmux_session = tmux_name,
    status = (provider == "shell") and "idle" or "initial",
  })
  store.save()

  journal.start()

  local ok, err = tmux.create_session({
    session_id = session_id,
    space_id = sp.id,
    run_id = run_id,
    provider = provider,
    tmux_session = tmux_name,
    cwd = cwd,
    cmd = launch_cmd,
    env = session_env(sess),
  })
  if not ok then
    mark_stopped(sess, { exit_code = 1, error = err })
    return nil, err
  end

  journal.replay_run(sess.run_id)
  providers.on_session_live(sess, { seek_eof = (opts.resume == true), retry_until_created = true })

  local _, attach_err = attach_into_buffer(sess, {
    force_split = opts.force_split,
    split_cmd = opts.split_cmd,
    target_win = opts.target_win,
    enter_insert = opts.enter_insert,
  })
  if attach_err then
    return sess, attach_err
  end
  return sess, nil
end

function M.attach_session(sess, opts)
  if not sess then
    return nil, "session not found"
  end
  local sp = store.get_space(sess.space_id)
  if not sp then
    return nil, "owning space not found"
  end
  local ok_own, own_err, own_info = M.verify_live_ownership(sess)
  if not ok_own then
    return nil, own_err
  end
  if own_info and not own_info.exists then
    mark_stopped(sess, { exit_code = 0, error = nil })
    return nil, "tmux session no longer exists"
  end
  if sess.bufnr and vim.api.nvim_buf_is_valid(sess.bufnr) then
    spaces.open_in_main_area(sp, sess.bufnr, opts)
    if opts and opts.enter_insert then
      pcall(vim.cmd, "startinsert")
    end
    return sess.bufnr, nil
  end
  journal.start()
  providers.on_session_live(sess)
  local buf, aerr = attach_into_buffer(sess, opts)
  if buf and sess.run_id then
    journal.replay_run(sess.run_id)
  end
  return buf, aerr
end

function M.resume_session(sess, opts)
  opts = opts or {}
  if not sess then
    return false, "session not found"
  end
  if not util.dir_exists(sess.cwd) then
    local msg = "directory not found: " .. tostring(sess.cwd)
    sess.last_error = msg
    store.save()
    if sess.placeholder_bufnr and vim.api.nvim_buf_is_valid(sess.placeholder_bufnr) then
      spaces.render_placeholder(sess)
    end
    store.notify()
    vim.notify("womni: " .. msg, vim.log.levels.ERROR)
    return false, msg
  end

  local cmd, cmd_err
  if sess.provider == "shell" then
    cmd, cmd_err = providers.launch_cmd("shell", { cmd = sess.custom_cmd })
  elseif sess.native_id and sess.native_id ~= "" then
    cmd, cmd_err = providers.resume_cmd(sess.provider, sess.native_id, { cmd = sess.custom_cmd })
  else
    if sess.provider == "copilot" and not sess.custom_cmd then
      sess.native_id = util.new_uuid()
    end
    cmd = providers.launch_cmd(sess.provider, { cmd = sess.custom_cmd, session_id = sess.native_id })
  end
  if not cmd then
    sess.last_error = cmd_err or "unable to build resume command"
    store.save()
    if sess.placeholder_bufnr and vim.api.nvim_buf_is_valid(sess.placeholder_bufnr) then
      spaces.render_placeholder(sess)
    end
    store.notify()
    vim.notify("womni: " .. sess.last_error, vim.log.levels.ERROR)
    return false, sess.last_error
  end

  local new_run_id = util.new_id("r")
  local new_tmux_name = tmux.session_name(new_run_id)
  sess.run_id = new_run_id
  sess.tmux_session = new_tmux_name
  sess.seen_event_ids = {}
  sess.journal_offset = 0
  sess.pending_requests = nil
  sess.active_request_id = nil
  sess.active_provider = nil
  sess.copilot_events_offset = nil
  sess.last_error = nil
  sess.last_exit_code = nil
  sess.status = (sess.provider == "shell") and "idle" or "initial"
  sess.updated_at = util.now()
  store.save()

  journal.start()

  local ok, err = tmux.create_session({
    session_id = sess.id,
    space_id = sess.space_id,
    run_id = new_run_id,
    provider = sess.provider,
    tmux_session = new_tmux_name,
    cwd = sess.cwd,
    cmd = cmd,
    env = session_env(sess),
  })
  if not ok then
    mark_stopped(sess, { exit_code = 1, error = err })
    vim.notify("womni: resume failed: " .. tostring(err), vim.log.levels.ERROR)
    return false, err
  end

  journal.replay_run(sess.run_id)
  providers.on_session_live(sess, { seek_eof = true, reset_offset = true, retry_until_created = true })
  local _, attach_err = attach_into_buffer(sess, opts)
  if attach_err then
    return false, attach_err
  end
  return true, nil
end

function M.open_session(sess, opts)
  opts = opts or {}
  if not sess then
    return false, "session not found"
  end
  if sess.status ~= "stopped" then
    local ok_own, own_err, own_info = M.verify_live_ownership(sess)
    if not ok_own then
      return false, own_err
    end
    if own_info and not own_info.exists then
      mark_stopped(sess, { exit_code = 0, error = nil })
      return false, "tmux session no longer exists"
    end
  end
  local sp = store.get_space(sess.space_id)
  local ok, err = status.with_ack_suppressed(function()
    if sp then
      spaces.switch_space(sp.id, { focus_last = false })
    end
    if sess.status == "stopped" then
      return M.resume_session(sess, opts)
    end
    local buf, aerr = M.attach_session(sess, opts)
    if not buf then
      return false, aerr
    end
    return true, nil
  end)
  if not ok then
    return false, err
  end
  status.acknowledge_viewed()
  return true, nil
end

function M.stop_session(sess)
  if not sess then
    return false, "session not found"
  end
  local ok_own, own_err, own_info = M.verify_live_ownership(sess)
  if not ok_own then
    return false, own_err
  end
  if own_info and own_info.exists then
    local ok, err = tmux.kill_session_guarded({
      name = sess.tmux_session,
      run_id = own_info.live.run_id or "",
      session_id = own_info.live.session_id or "",
      space_id = own_info.live.space_id or "",
      attached = own_info.attached or 0,
      client = own_info.client,
      pane_dead = own_info.live.pane_dead,
    })
    if not ok then
      return false, err
    end
  end
  local saved_ok, save_err = M.finalize_stopped(sess, { exit_code = 0, error = nil })
  if not saved_ok then
    return false, save_err
  end
  return true, nil
end

function M.forget_session(sess)
  if not sess then
    return false, "session not found"
  end
  if sess.status ~= "stopped" then
    return false, "cannot forget a running session; stop it first"
  end
  providers.on_session_stopped(sess)
  local sp = store.get_space(sess.space_id)
  local ph_buf = sess.placeholder_bufnr
  local ph_wins = (ph_buf and vim.api.nvim_buf_is_valid(ph_buf)) and vim.fn.win_findbuf(ph_buf) or {}
  local had_placeholder_win = false
  if sp and sp.tabpage and vim.api.nvim_tabpage_is_valid(sp.tabpage) then
    for _, w in ipairs(ph_wins) do
      if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_tabpage(w) == sp.tabpage then
        had_placeholder_win = true
        break
      end
    end
  end
  if ph_buf and vim.api.nvim_buf_is_valid(ph_buf) then
    pcall(vim.api.nvim_buf_delete, ph_buf, { force = true })
    for _, w in ipairs(ph_wins) do
      if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) ~= ph_buf then
        spaces.reset_win_opts(w)
      end
    end
  end
  if sp then
    spaces.remove_session_from_layout(sp, sess.id)
    if had_placeholder_win and sp.tabpage and vim.api.nvim_tabpage_is_valid(sp.tabpage) then
      spaces.ensure_inline_splash(sp.tabpage)
    end
  end
  store.remove_session(sess.id)
  local ok_save, save_err = store.save()
  if not ok_save then
    return false, save_err
  end
  return true, nil
end

function M.open_scrollback(sess)
  sess = sess or store.get_session_by_bufnr(vim.api.nvim_get_current_buf())
  if not sess then
    return nil, "no womni session active"
  end
  local text, err = tmux.capture_pane(sess.tmux_session, { start = "-" })
  if not text then
    return nil, err
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "womni_scrollback"
  local lines = vim.split(text, "\n", { plain = true })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.keymap.set("n", "q", function()
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end, { buffer = buf, silent = true, nowait = true })
  local sp = store.get_active_space()
  local win
  if sp then
    win = spaces.open_in_main_area(sp, buf, { force_split = true })
  else
    vim.cmd("split")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
  end
  if win and vim.api.nvim_win_is_valid(win) then
    local target_row = #lines
    for i = #lines, 1, -1 do
      if lines[i] ~= "" then
        target_row = i
        break
      end
    end
    pcall(vim.api.nvim_win_set_cursor, win, { target_row, 0 })
  end
  return buf, nil
end

return M
