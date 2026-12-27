local config = require("womni.config")
local status = require("womni.status")
local store = require("womni.store")
local util = require("womni.util")

local M = {}

M.name = "copilot"
M.is_agent = true

local watches = {} -- session_id -> { handle, path, native_id, offset }
local retry_timers = {} -- session_id -> timer handle
local list_runner_fn = nil

function M.set_list_runner(fn)
  list_runner_fn = fn
end

local function has_session_flag(cmd)
  for _, arg in ipairs(cmd) do
    if type(arg) == "string" then
      if arg == "--session-id" or arg == "--resume" or arg == "--continue"
        or vim.startswith(arg, "--session-id=")
        or vim.startswith(arg, "--resume=")
      then
        return true
      end
    end
  end
  return false
end

function M.launch_cmd(opts)
  if opts and opts.resume and opts.native_id and opts.native_id ~= "" then
    return M.resume_cmd(opts.native_id, opts)
  end
  local base = (opts and opts.cmd) or { "copilot" }
  local cmd = vim.deepcopy(base)
  if opts and opts.native_id and opts.native_id ~= "" and not has_session_flag(cmd) then
    table.insert(cmd, "--session-id=" .. tostring(opts.native_id))
  end
  return cmd
end

function M.resume_cmd(native_id, opts)
  if not native_id or native_id == "" then
    return nil, "no native conversation ID saved"
  end
  local base = (opts and opts.cmd) or { "copilot" }
  local cmd = vim.deepcopy(base)
  table.insert(cmd, "--resume=" .. tostring(native_id))
  return cmd, nil
end

function M.events_path(native_id)
  return vim.fs.joinpath(config.get().copilot_state_dir, tostring(native_id), "events.jsonl")
end

function M.clean_title(title)
  if type(title) ~= "string" then
    return nil
  end
  local trimmed = vim.trim(title)
  trimmed = vim.trim(trimmed:gsub("%s+%-%s+GitHub Copilot$", ""))
  if trimmed == "" or trimmed == "GitHub Copilot" then
    return nil
  end
  return trimmed
end

local function extract_permission_reason(data)
  if type(data) ~= "table" then
    return "permission required"
  end
  local pr = (type(data.permissionRequest) == "table" and data.permissionRequest)
    or (type(data.promptRequest) == "table" and data.promptRequest)
    or nil
  local kind = pr and type(pr.kind) == "string" and pr.kind ~= "" and pr.kind or nil
  local intention = pr and type(pr.intention) == "string" and pr.intention ~= "" and pr.intention or nil
  local tool_name = type(data.toolName) == "string" and data.toolName ~= "" and data.toolName or nil
  if kind and intention then
    return "approve " .. kind .. ": " .. intention
  elseif intention then
    return "approve: " .. intention
  elseif kind then
    return "approve " .. kind
  elseif tool_name then
    return "approve " .. tool_name
  end
  return "permission required"
end

local function apply_state_event(sess, ev, opts)
  local ev_type = tostring(ev.type or ev.event or "")
  local ts = util.parse_iso_ts(ev.timestamp) or tonumber(ev.ts) or util.now()
  local data = type(ev.data) == "table" and ev.data or {}
  local has_pending = type(sess.pending_requests) == "table" and next(sess.pending_requests) ~= nil
  local silent = opts and opts.silent == true
  local changed = false

  if ev_type == "permission.requested" then
    local reason = extract_permission_reason(data)
    local req_id = data.requestId or ev.request_id or "_default"
    sess.pending_requests = sess.pending_requests or {}
    sess.pending_requests[req_id] = ts
    local oldest_ts = ts
    for _, p_ts in pairs(sess.pending_requests) do
      if p_ts < oldest_ts then
        oldest_ts = p_ts
      end
    end
    sess.active_request_id = data.requestId or ev.request_id
    status.transition(sess, "needs_you", { ts = oldest_ts, reason = reason, source = "copilot_events", silent = silent })
    sess.needs_you_since = oldest_ts
    changed = true
  elseif ev_type == "permission.completed" then
    local req_id = data.requestId or ev.request_id
    if sess.pending_requests then
      if req_id then
        sess.pending_requests[req_id] = nil
      else
        sess.pending_requests = {}
      end
      local oldest_ts = nil
      for _, p_ts in pairs(sess.pending_requests) do
        if not oldest_ts or p_ts < oldest_ts then
          oldest_ts = p_ts
        end
      end
      if oldest_ts then
        -- Another permission request is still pending; stay Needs you at its timestamp
        sess.needs_you_since = oldest_ts
        changed = true
      else
        sess.pending_requests = nil
        sess.active_request_id = nil
        if sess.status == "needs_you" then
          status.transition(sess, "working", { ts = ts, silent = silent })
          changed = true
        end
      end
    else
      sess.active_request_id = nil
      if sess.status == "needs_you" then
        status.transition(sess, "working", { ts = ts, silent = silent })
        changed = true
      end
    end
  elseif ev_type == "session.start" then
    if sess.status == "initial" or sess.status == "unknown" or sess.status == "stopped" then
      status.transition(sess, "idle", { ts = ts, silent = silent })
      changed = true
    end
  elseif ev_type == "user.message" then
    if not data.parentAgentTaskId then
      sess.pending_requests = nil
      sess.active_request_id = nil
      status.transition(sess, "working", { ts = ts, silent = silent })
      changed = true
    end
  elseif ev_type == "assistant.turn_start" then
    if not has_pending then
      sess.active_request_id = nil
      status.transition(sess, "working", { ts = ts, silent = silent })
      changed = true
    end
  elseif ev_type == "abort" then
    sess.pending_requests = nil
    sess.active_request_id = nil
    status.transition(sess, "idle", { ts = ts, silent = silent })
    changed = true
  elseif ev_type == "session.task_complete" then
    sess.pending_requests = nil
    sess.active_request_id = nil
    status.transition(sess, "done", { ts = ts, silent = silent })
    changed = true
  elseif ev_type == "session.shutdown" then
    sess.pending_requests = nil
    sess.active_request_id = nil
    if sess.provider == "shell" and sess.active_provider == "copilot" then
      sess.active_provider = nil
      sess.native_id = nil
      sess.copilot_events_offset = nil
      M.stop_watch(sess.id)
    end
    status.transition(sess, "idle", { ts = ts, silent = silent })
    changed = true
  end

  if changed then
    sess.updated_at = ts
    store.notify()
  end
  return changed
end

function M.poll_events(sess)
  if not sess or not sess.native_id or sess.native_id == "" then
    return 0
  end
  local path = M.events_path(sess.native_id)
  local w = watches[sess.id]
  if not w or w.path ~= path then
    if w and w.handle then
      pcall(function()
        w.handle:stop()
        w.handle:close()
      end)
    end
    local start_offset = (type(sess.copilot_events_offset) == "number") and sess.copilot_events_offset or 0
    w = {
      handle = nil,
      path = path,
      native_id = sess.native_id,
      offset = start_offset,
    }
    watches[sess.id] = w
  end

  local fd = vim.uv.fs_open(path, "r", tonumber("600", 8))
  if not fd then
    return 0
  end
  local stat = vim.uv.fs_fstat(fd)
  local size = stat and stat.size or 0
  local prev_offset = w.offset
  if size < w.offset then
    w.offset = 0
  end
  if size == w.offset then
    vim.uv.fs_close(fd)
    if w.offset ~= prev_offset then
      sess.copilot_events_offset = w.offset
      store.save()
    end
    return 0
  end
  local data = vim.uv.fs_read(fd, size - w.offset, w.offset)
  vim.uv.fs_close(fd)
  if not data then
    return 0
  end
  local last_nl = data:match(".*()\n")
  if not last_nl then
    if w.offset ~= prev_offset then
      sess.copilot_events_offset = w.offset
      store.save()
    end
    return 0
  end
  w.offset = w.offset + last_nl
  sess.copilot_events_offset = w.offset
  local chunk = data:sub(1, last_nl)

  local batch = {}
  for _, line in ipairs(vim.split(chunk, "\n", { plain = true })) do
    if line ~= "" then
      local ok, ev = pcall(vim.json.decode, line)
      if ok and type(ev) == "table" then
        table.insert(batch, ev)
      end
    end
  end

  local applied = 0
  local initial_status = sess.status
  local coalesce = (#batch > 1)
  local ev_opts = coalesce and { silent = true } or nil
  for _, ev in ipairs(batch) do
    if apply_state_event(sess, ev, ev_opts) then
      applied = applied + 1
    end
  end
  if coalesce and applied > 0 and sess.status ~= initial_status and (sess.status == "needs_you" or sess.status == "done") then
    status.emit_transition(sess, initial_status, sess.status, { ts = sess.updated_at })
  end
  if applied > 0 or w.offset ~= prev_offset then
    store.save()
  end
  return applied
end

local function cancel_retry_timer(session_id)
  local t = retry_timers[session_id]
  if t then
    retry_timers[session_id] = nil
    pcall(function()
      t:stop()
      t:close()
    end)
  end
end

function M.stop_watch(session_id)
  cancel_retry_timer(session_id)
  local w = watches[session_id]
  if not w then
    return
  end
  if w.handle then
    pcall(function()
      w.handle:stop()
      w.handle:close()
    end)
  end
  watches[session_id] = nil
end

function M.stop_all_watches()
  local ids = {}
  for sid in pairs(watches) do
    ids[sid] = true
  end
  for sid in pairs(retry_timers) do
    ids[sid] = true
  end
  for sid in pairs(ids) do
    M.stop_watch(sid)
  end
end

local function schedule_watch_retry(sess, opts)
  cancel_retry_timer(sess.id)
  local target_native_id = sess.native_id
  local target_dir = vim.fs.dirname(M.events_path(target_native_id))
  local attempts = 0
  local handle = vim.uv.new_timer()
  if not handle then
    return
  end
  retry_timers[sess.id] = handle
  local backed_off = false
  local ok_start, started = pcall(handle.start, handle, 300, 300, vim.schedule_wrap(function()
    if retry_timers[sess.id] ~= handle then
      return
    end
    attempts = attempts + 1
    local current = store.get_session(sess.id)
    if not current or current.status == "stopped" or current.native_id ~= target_native_id then
      cancel_retry_timer(sess.id)
      return
    end
    if util.dir_exists(target_dir) then
      cancel_retry_timer(sess.id)
      M.watch_session(current, opts)
      return
    end
    if not backed_off and attempts >= 10 then
      backed_off = true
      pcall(handle.set_repeat, handle, 2000)
    elseif attempts >= 300 then
      cancel_retry_timer(sess.id)
    end
  end))
  if not ok_start or not started then
    cancel_retry_timer(sess.id)
  end
end

function M.watch_session(sess, opts)
  opts = opts or {}
  if not sess or not sess.native_id or sess.native_id == "" then
    return false
  end
  local path = M.events_path(sess.native_id)
  local existing = watches[sess.id]
  if existing and existing.path == path and existing.handle then
    return true
  end
  local dir = vim.fs.dirname(path)
  if not util.dir_exists(dir) then
    if opts.retry_until_created then
      schedule_watch_retry(sess, opts)
    end
    return false
  end
  M.stop_watch(sess.id)

  local initial_offset = 0
  local has_saved_offset = (not opts.reset_offset) and (type(sess.copilot_events_offset) == "number")
  if has_saved_offset then
    initial_offset = sess.copilot_events_offset
  elseif opts.seek_eof then
    local stat = vim.uv.fs_stat(path)
    if stat and stat.size then
      initial_offset = stat.size
    end
    sess.copilot_events_offset = initial_offset
  end

  local handle = vim.uv.new_fs_event()
  if not handle then
    return false
  end
  local entry = { handle = handle, path = path, native_id = sess.native_id, offset = initial_offset }
  watches[sess.id] = entry

  local ok, started = pcall(handle.start, handle, dir, {}, function(err, filename)
    if err then
      return
    end
    if not filename or filename == "events.jsonl" then
      vim.schedule(function()
        if watches[sess.id] ~= entry then
          return
        end
        local current = store.get_session(sess.id)
        if current and current.status ~= "stopped" and current.native_id == entry.native_id then
          M.poll_events(current)
        end
      end)
    end
  end)
  if not ok or not started then
    M.stop_watch(sess.id)
    return false
  end
  if has_saved_offset or not opts.seek_eof then
    M.poll_events(sess)
  end
  return true
end

function M.watched_native_id(session_id)
  local w = watches[session_id]
  return w and w.native_id or nil
end

function M.apply_event(sess, ev, opts)
  local ev_name = tostring(ev.event or "")
  local ts = tonumber(ev.ts) or util.now()
  local changed = false
  local dry_run = opts and opts.dry_run
  local silent = opts and opts.silent == true
  local stopping = opts and opts.stopping == true
  local has_pending = type(sess.pending_requests) == "table" and next(sess.pending_requests) ~= nil

  local lower = ev_name:lower()
  if ev.native_id and ev.native_id ~= "" and sess.native_id ~= ev.native_id then
    sess.native_id = ev.native_id
    sess.copilot_events_offset = nil
    sess.pending_requests = nil
    has_pending = false
    changed = true
    -- Switch events.jsonl watcher when Copilot switches conversations (seek EOF on SessionStart)
    if not dry_run and not stopping and lower ~= "sessionend" then
      M.watch_session(sess, { seek_eof = (lower == "sessionstart"), reset_offset = true, retry_until_created = true })
    end
  elseif not dry_run and not stopping and lower ~= "sessionend" and sess.native_id and (not watches[sess.id] or not watches[sess.id].handle) then
    M.watch_session(sess, { seek_eof = (lower == "sessionstart"), retry_until_created = true })
  end
  if lower == "sessionstart" then
    if sess.status == "initial" or sess.status == "unknown" or sess.status == "stopped" then
      status.transition(sess, "idle", { ts = ts, silent = silent })
      changed = true
    end
  elseif lower == "userpromptsubmit" then
    sess.pending_requests = nil
    sess.active_request_id = nil
    status.transition(sess, "working", { ts = ts, silent = silent })
    changed = true
  elseif lower == "pretooluse" then
    if not has_pending then
      sess.active_request_id = nil
      status.transition(sess, "working", { ts = ts, silent = silent })
      changed = true
    end
  elseif lower == "posttooluse" or lower == "posttoolusefailure" then
    if sess.status == "needs_you" and not has_pending then
      sess.active_request_id = nil
      status.transition(sess, "working", { ts = ts, silent = silent })
      changed = true
    end
  elseif lower == "permissionrequest" then
    -- Copilot PermissionRequest fires before auto-approval decisions; wait for
    -- Notification (permission_prompt/elicitation_dialog) or events.jsonl permission.requested.
  elseif lower == "notification" then
    local ntype = tostring(ev.notification_type or ""):lower()
    if ntype == "permission_prompt" or ntype == "elicitation_dialog" then
      local reason = ntype == "elicitation_dialog" and "input needed" or "permission required"
      status.transition(sess, "needs_you", { ts = ts, reason = reason, source = "hook", silent = silent })
      changed = true
    end
  elseif lower == "erroroccurred" then
    sess.pending_requests = nil
    sess.active_request_id = nil
    status.transition(sess, "idle", { ts = ts, silent = silent })
    changed = true
  elseif lower == "stop" or lower == "agentstop" then
    sess.pending_requests = nil
    sess.active_request_id = nil
    status.transition(sess, "done", { ts = ts, silent = silent })
    changed = true
  elseif lower == "sessionend" then
    sess.pending_requests = nil
    sess.active_request_id = nil
    status.transition(sess, "idle", { ts = ts, silent = silent })
    changed = true
  end

  if changed then
    sess.updated_at = ts
    if not dry_run then
      store.notify()
    end
  end
  return changed
end

function M.apply_progress(sess, state, _progress)
  if not sess or sess.status == "stopped" then
    return false
  end
  local st = tonumber(state)
  if st == 3 or st == 1 then
    if sess.status == "initial" or sess.status == "unknown" or sess.status == "idle" then
      status.transition(sess, "working", { ts = util.now() })
      sess.updated_at = util.now()
      store.notify()
      return true
    end
  elseif st == 2 then
    if sess.status == "working" then
      status.transition(sess, "idle", { ts = util.now() })
      sess.updated_at = util.now()
      store.notify()
      return true
    end
  end
  return false
end

function M.apply_title(_sess, _title, _opts)
  return false
end

function M.list_saved_sessions(opts, cb)
  opts = opts or {}
  local pcfg = config.get().providers and config.get().providers.copilot or {}
  local base = (pcfg.cmd and #pcfg.cmd > 0) and pcfg.cmd or { "copilot" }
  local cmd = vim.deepcopy(base)
  table.insert(cmd, "sessions")
  table.insert(cmd, "list")
  table.insert(cmd, "--json")
  if opts.cwd and opts.cwd ~= "" and not opts.all then
    table.insert(cmd, "--cwd")
    table.insert(cmd, util.normalize_dir(opts.cwd))
  end

  local function handle_result(res)
    if not res or res.code ~= 0 then
      local err = (res and res.stderr and vim.trim(res.stderr) ~= "" and vim.trim(res.stderr))
        or "copilot sessions list failed"
      cb(nil, err)
      return
    end
    local ok, parsed = pcall(vim.json.decode, res.stdout or "")
    if not ok or type(parsed) ~= "table" then
      cb(nil, "failed to parse copilot sessions JSON")
      return
    end
    local list = type(parsed.sessions) == "table" and parsed.sessions or {}
    cb(list, nil)
  end

  if list_runner_fn then
    local res = list_runner_fn(cmd, opts)
    handle_result(res)
    return
  end

  local ok_sys, err_sys = pcall(vim.system, cmd, { text = true, timeout = 5000 }, vim.schedule_wrap(function(res)
    handle_result(res)
  end))
  if not ok_sys then
    cb(nil, tostring(err_sys))
  end
end

return M
