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

function M.set_jobstart(fn)
  jobstart_fn = fn
end

local function default_jobstart(cmd, opts)
  return vim.fn.jobstart(cmd, opts)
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

function M.handle_term_request(bufnr, seq)
  local sess = store.get_session_by_bufnr(bufnr)
  if not sess then
    return false
  end
  local title = parse_osc_title(seq)
  if title == nil then
    return false
  end
  if title == "" or util.is_hostname_title(title) then
    sess.term_title = nil
    providers.apply_title(sess, "")
  else
    sess.term_title = title
    providers.apply_title(sess, title)
  end
  sess.updated_at = util.now()
  store.notify()
  return true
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
    local norm = (t ~= "" and not util.is_hostname_title(t)) and t or nil
    if norm ~= sess.term_title then
      sess.term_title = norm
      sess.updated_at = util.now()
      providers.apply_title(sess, norm or "")
      store.notify()
      return true
    end
  end
  return false
end

local function mark_stopped(sess, opts)
  opts = opts or {}
  local old_run_id = sess.run_id
  -- Replay any unread journal events BEFORE stopping and pruning (preserves native_id!)
  if old_run_id then
    journal.replay_run(old_run_id, { skip_save = true })
  end
  providers.on_session_stopped(sess)
  sess.bufnr = nil
  sess.job_id = nil
  sess.attached_elsewhere = false
  sess.uncertain_owner = false
  sess.last_exit_code = opts.exit_code
  sess.last_error = opts.error
  status.transition(sess, "stopped", { ts = util.now() })
  store.save()
  if old_run_id then
    journal.prune_run(old_run_id)
  end
  if sess.placeholder_bufnr and vim.api.nvim_buf_is_valid(sess.placeholder_bufnr) then
    spaces.render_placeholder(sess)
  end
  store.notify()
end

function M.handle_client_exit(session_id, _exit_code)
  local sess = store.get_session(session_id)
  if not sess then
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
    mark_stopped(sess, { exit_code = 0, error = nil })
    return
  end

  if info.pane_dead then
    -- Non-zero exit kept alive by remain-on-exit failed
    local captured = tmux.capture_pane(sess.tmux_session, { start = "-50" }) or ""
    local trimmed = vim.trim(captured)
    if trimmed == "" then
      trimmed = string.format("exited with status %s", tostring(info.pane_dead_status or "?"))
    end
    tmux.kill_session(sess.tmux_session)
    mark_stopped(sess, { exit_code = info.pane_dead_status, error = trimmed })
    vim.notify(
      string.format("womni: %s exited with code %s", sess.label or sess.provider, tostring(info.pane_dead_status or "?")),
      vim.log.levels.ERROR
    )
    return
  end

  -- Session is still alive (client detached)
  sess.bufnr = nil
  sess.job_id = nil
  if info.pane_title and info.pane_title ~= "" and not util.is_hostname_title(info.pane_title) then
    sess.term_title = info.pane_title
    providers.apply_title(sess, info.pane_title)
  end
  store.save()
  store.notify()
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
  })

  local cmd = tmux.attach_cmd(sess.tmux_session)
  local launch = jobstart_fn or default_jobstart
  -- vim.fn.jobstart stringifies vim.NIL as "v:null"; build a clean env with clear_env = true
  local child_env = vim.fn.environ()
  child_env.TMUX = nil
  child_env.TMUX_PANE = nil
  local job_id = launch(cmd, {
    term = true,
    clear_env = true,
    env = child_env,
    on_exit = function(_, code)
      vim.schedule(function()
        M.handle_client_exit(sess.id, code)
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
  local launch_cmd = opts.cmd or providers.launch_cmd(provider)

  local sess = store.add_session({
    id = session_id,
    run_id = run_id,
    space_id = sp.id,
    provider = provider,
    custom_cmd = opts.cmd,
    label = opts.label,
    cwd = cwd,
    tmux_session = tmux_name,
    status = (provider == "shell") and "idle" or "unknown",
  })
  store.save()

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

  journal.start()

  local _, attach_err = attach_into_buffer(sess, {
    force_split = opts.force_split,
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
  if sess.bufnr and vim.api.nvim_buf_is_valid(sess.bufnr) then
    spaces.open_in_main_area(sp, sess.bufnr, opts)
    if opts and opts.enter_insert then
      pcall(vim.cmd, "startinsert")
    end
    return sess.bufnr, nil
  end
  journal.start()
  providers.on_session_live(sess, { seek_eof = true })
  return attach_into_buffer(sess, opts)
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
    cmd = providers.launch_cmd(sess.provider, { cmd = sess.custom_cmd })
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
  sess.last_error = nil
  sess.last_exit_code = nil
  sess.status = (sess.provider == "shell") and "idle" or "unknown"
  sess.updated_at = util.now()
  store.save()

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

  journal.start()
  providers.on_session_live(sess, { seek_eof = true })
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
  local ok, err = tmux.kill_session(sess.tmux_session)
  if not ok then
    return false, err
  end
  if sess.bufnr and vim.api.nvim_buf_is_valid(sess.bufnr) then
    pcall(vim.api.nvim_buf_delete, sess.bufnr, { force = true })
  end
  mark_stopped(sess, { exit_code = 0, error = nil })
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
  if sess.placeholder_bufnr and vim.api.nvim_buf_is_valid(sess.placeholder_bufnr) then
    pcall(vim.api.nvim_buf_delete, sess.placeholder_bufnr, { force = true })
  end
  local sp = store.get_space(sess.space_id)
  if sp then
    spaces.remove_session_from_layout(sp, sess.id)
  end
  store.remove_session(sess.id)
  store.save()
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
  if sp then
    spaces.open_in_main_area(sp, buf, { force_split = true })
  else
    vim.cmd("split")
    vim.api.nvim_win_set_buf(vim.api.nvim_get_current_win(), buf)
  end
  return buf, nil
end

return M
