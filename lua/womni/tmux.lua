local config = require("womni.config")
local util = require("womni.util")

local M = {}

local runner_fn = nil

local TMUX_CONF_CONTENT = table.concat({
  "set -g status off",
  "unbind-key -a",
  "unbind-key -a -T root",
  "set -g prefix None",
  "set -g mouse on",
  "bind-key -n MouseDown1Pane if-shell -F -t = \"#{mouse_any_flag}\" \"send-keys -M\"",
  "bind-key -n MouseDrag1Pane if-shell -F -t = \"#{mouse_any_flag}\" \"send-keys -M\"",
  "bind-key -n MouseDown3Pane if-shell -F -t = \"#{mouse_any_flag}\" \"send-keys -M\"",
  "bind-key -n WheelUpPane if-shell -F -t = \"#{||:#{pane_in_mode},#{||:#{mouse_any_flag},#{alternate_on}}}\" \"send-keys -M\" \"copy-mode -e ; send-keys -M\"",
  "bind-key -n WheelDownPane if-shell -F -t = \"#{||:#{pane_in_mode},#{||:#{mouse_any_flag},#{alternate_on}}}\" \"send-keys -M\"",
  "bind-key -n PPage if-shell -F -t = \"#{pane_in_mode}\" \"send-keys -X page-up\" \"if-shell -F -t = '#{alternate_on}' 'send-keys PPage' 'copy-mode -e -u'\"",
  "bind-key -n S-PPage if-shell -F -t = \"#{pane_in_mode}\" \"send-keys -X page-up\" \"if-shell -F -t = '#{alternate_on}' 'send-keys S-PPage' 'copy-mode -e -u'\"",
  "bind-key -T copy-mode WheelUpPane send-keys -X -N 3 scroll-up",
  "bind-key -T copy-mode WheelDownPane send-keys -X -N 3 scroll-down",
  "bind-key -T copy-mode PPage send-keys -X page-up",
  "bind-key -T copy-mode NPage send-keys -X page-down",
  "bind-key -T copy-mode S-PPage send-keys -X page-up",
  "bind-key -T copy-mode S-NPage send-keys -X page-down",
  "bind-key -T copy-mode Escape send-keys -X cancel",
  "bind-key -T copy-mode-vi WheelUpPane send-keys -X -N 3 scroll-up",
  "bind-key -T copy-mode-vi WheelDownPane send-keys -X -N 3 scroll-down",
  "bind-key -T copy-mode-vi PPage send-keys -X page-up",
  "bind-key -T copy-mode-vi NPage send-keys -X page-down",
  "bind-key -T copy-mode-vi S-PPage send-keys -X page-up",
  "bind-key -T copy-mode-vi S-NPage send-keys -X page-down",
  "bind-key -T copy-mode-vi Escape send-keys -X cancel",
  "set -g pane-border-status off",
  "set -g set-titles on",
  "set -g set-titles-string '#{pane_title}'",
  "set -gq allow-passthrough on",
  'set -g default-terminal "tmux-256color"',
  'set -as terminal-features ",*:RGB"',
  "set -g history-limit 50000",
  "set -g remain-on-exit failed",
  "",
}, "\n")

-- Printable ASCII sentinel (avoids tmux control-char escaping and non-UTF-8 locale mangling);
-- controlled fields come first and pane_title last so any literal occurrence is rejoined intact.
local FIELD_SEP = "<|womni|>"

local LIST_FIELDS = {
  "#{session_name}",
  "#{session_created}",
  "#{session_attached}",
  "#{pane_dead}",
  "#{pane_dead_status}",
  "#{@womni_owner}",
  "#{@womni_session_id}",
  "#{@womni_space_id}",
  "#{@womni_run_id}",
  "#{@womni_provider}",
  "#{@womni_cwd}",
  "#{pane_current_path}",
  "#{session_id}",
  "#{session_attached_list}",
  "#{pane_title}",
}

local LIST_FORMAT = table.concat(LIST_FIELDS, FIELD_SEP)

local LIST_CLIENTS_FORMAT = table.concat({
  "#{session_name}",
  "#{client_pid}",
  "#{client_name}",
}, FIELD_SEP)

function M.field_separator()
  return FIELD_SEP
end

function M.set_runner(fn)
  runner_fn = fn
end

local function normalize_res(result)
  return {
    code = result and result.code or 1,
    stdout = result and result.stdout or "",
    stderr = result and result.stderr or "",
  }
end

local function run(argv, opts, cb)
  opts = opts or {}
  if runner_fn then
    local res = normalize_res(runner_fn(argv, opts))
    if cb then
      vim.schedule(function()
        cb(res)
      end)
      return nil
    end
    return res
  end

  if cb then
    local ok, job = pcall(vim.system, argv, {
      text = true,
      timeout = opts.timeout or 5000,
      env = opts.env or nil,
    }, vim.schedule_wrap(function(result)
      cb(normalize_res(result))
    end))
    if not ok then
      vim.schedule(function()
        cb({ code = 127, stdout = "", stderr = tostring(job) })
      end)
      return nil
    end
    return job
  end

  local ok, result = pcall(function()
    local obj = vim.system(argv, {
      text = true,
      timeout = opts.timeout or 5000,
      env = opts.env or nil,
    })
    return obj:wait()
  end)
  if not ok then
    return { code = 127, stdout = "", stderr = tostring(result) }
  end
  return normalize_res(result)
end

local function base_argv()
  local opts = config.get()
  return { opts.tmux_bin or "tmux", "-L", opts.tmux_socket or "womni" }
end

local function is_no_server_error(stderr, code)
  if code == 127 or type(stderr) ~= "string" then
    return false
  end
  local lower = stderr:lower()
  if lower:find("no server running", 1, true) ~= nil then
    return true
  end
  if lower:find("failed to connect to server", 1, true) ~= nil then
    return true
  end
  if lower:find("error connecting to", 1, true) ~= nil then
    return lower:find("(no such file or directory)", 1, true) ~= nil
      or lower:find("(connection refused)", 1, true) ~= nil
  end
  return false
end

local function is_no_session_error(stderr)
  if type(stderr) ~= "string" then
    return false
  end
  local lower = stderr:lower()
  return lower:find("can't find session", 1, true) ~= nil
    or lower:find("session not found", 1, true) ~= nil
end

local function escape_tmux_arg(val)
  return (tostring(val or ""):gsub(";$", "\\;"))
end

function M.conf_content()
  return TMUX_CONF_CONTENT
end

function M.ensure_config()
  local path = config.tmux_conf_path()
  local existing = util.read_file(path)
  if existing == TMUX_CONF_CONTENT then
    return path, nil, false
  end
  local ok, err = util.atomic_write_file(path, TMUX_CONF_CONTENT)
  if not ok then
    return nil, err, false
  end
  return path, nil, true
end

function M.session_name(session_id)
  return "womni-" .. tostring(session_id)
end

function M.version()
  local opts = config.get()
  local res = run({ opts.tmux_bin or "tmux", "-V" })
  if res.code ~= 0 then
    return nil, (res.stderr ~= "" and vim.trim(res.stderr) or "tmux not found")
  end
  return vim.trim(res.stdout), nil
end

function M.parse_version(version_str)
  if type(version_str) ~= "string" then
    return nil, nil
  end
  local major, minor = version_str:match("(%d+)%.(%d+)")
  if not major or not minor then
    return nil, nil
  end
  return tonumber(major), tonumber(minor)
end

function M.source_config(conf_path)
  local argv = base_argv()
  table.insert(argv, "source-file")
  table.insert(argv, conf_path)
  local res = run(argv)
  if res.code ~= 0 and not is_no_server_error(res.stderr, res.code) then
    return false, (res.stderr ~= "" and vim.trim(res.stderr) or "tmux source-file failed")
  end
  return true, nil
end

local config_synced = false

local function is_safe_id(val)
  return type(val) == "string" and val:match("^[%w._-]*$") ~= nil
end

local function is_nonempty_safe_id(val)
  return type(val) == "string" and val:match("^[%w._-]+$") ~= nil
end

function M.sync_config()
  local conf_path, conf_err, conf_changed = M.ensure_config()
  if not conf_path then
    return nil, conf_err
  end
  if conf_changed or not config_synced then
    -- Reload config into any already-running dedicated server (no-op if no server exists yet)
    local ok_src = M.source_config(conf_path)
    config_synced = ok_src == true
  end
  return conf_path, nil
end

function M.create_session(opts)
  local conf_path, conf_err = M.sync_config()
  if not conf_path then
    return false, conf_err
  end

  local name = opts.tmux_session or M.session_name(opts.session_id)
  if not is_nonempty_safe_id(name) then
    return false, "invalid tmux session name"
  end
  local argv = base_argv()
  table.insert(argv, "-f")
  table.insert(argv, conf_path)
  table.insert(argv, "new-session")
  table.insert(argv, "-d")
  table.insert(argv, "-s")
  table.insert(argv, name)
  if opts.cwd and opts.cwd ~= "" then
    table.insert(argv, "-c")
    table.insert(argv, escape_tmux_arg(opts.cwd))
  end
  if opts.cols and opts.rows then
    table.insert(argv, "-x")
    table.insert(argv, tostring(opts.cols))
    table.insert(argv, "-y")
    table.insert(argv, tostring(opts.rows))
  end

  local env = opts.env or {}
  for _, key in ipairs({ "WOMNI_RUN_ID", "WOMNI_JOURNAL_DIR", "WOMNI_SESSION_ID", "WOMNI_PROVIDER" }) do
    if env[key] ~= nil and env[key] ~= "" then
      table.insert(argv, "-e")
      table.insert(argv, escape_tmux_arg(key .. "=" .. tostring(env[key])))
    end
  end
  for _, key in ipairs({ "PATH", "SSH_AUTH_SOCK" }) do
    local val = env[key]
    if val == nil then
      val = vim.env[key]
    end
    if type(val) == "string" and val ~= "" then
      table.insert(argv, "-e")
      table.insert(argv, escape_tmux_arg(key .. "=" .. val))
    end
  end

  -- Strip outer CODEX_THREAD_ID so nested Codex sessions don't inherit parent thread identity
  local cmd = (opts.cmd and #opts.cmd > 0) and opts.cmd or { vim.o.shell or vim.env.SHELL or "/bin/sh" }
  table.insert(argv, "env")
  table.insert(argv, "-u")
  table.insert(argv, "CODEX_THREAD_ID")
  table.insert(argv, "--")
  for _, part in ipairs(cmd) do
    table.insert(argv, escape_tmux_arg(part))
  end

  -- Atomically tag session user options in the same tmux invocation
  local user_opts = {
    { "@womni_owner", "1" },
    { "@womni_session_id", opts.session_id or "" },
    { "@womni_space_id", opts.space_id or "" },
    { "@womni_run_id", opts.run_id or "" },
    { "@womni_provider", opts.provider or "" },
    { "@womni_cwd", opts.cwd or "" },
  }
  for _, pair in ipairs(user_opts) do
    table.insert(argv, ";")
    table.insert(argv, "set-option")
    table.insert(argv, "-t")
    table.insert(argv, "=" .. name .. ":")
    table.insert(argv, pair[1])
    table.insert(argv, escape_tmux_arg(pair[2]))
  end

  local res = run(argv)
  if res.code ~= 0 then
    local msg = (res.stderr ~= "" and vim.trim(res.stderr) or ("tmux new-session failed with code " .. tostring(res.code)))
    -- Clean up any half-created untagged session left if a chained set-option failed
    if res.code ~= 127 and res.code ~= 124 and not msg:lower():find("duplicate session", 1, true) then
      M.kill_session(name)
    end
    return false, msg
  end

  return true, nil
end

function M.attach_cmd(tmux_name)
  local argv = base_argv()
  table.insert(argv, "attach-session")
  table.insert(argv, "-t")
  table.insert(argv, "=" .. tmux_name)
  return argv
end

local function parse_session_line(line)
  local parts = vim.split(line, FIELD_SEP, { plain = true })
  if #parts < 12 then
    return nil
  end
  local dead_raw = parts[4] or ""
  local dead_status_raw = parts[5] or ""
  local attached_raw = tonumber(parts[3] or "0") or 0
  local created_raw = tonumber(parts[2] or "0") or 0
  local dead_status = tonumber(dead_status_raw)
  local opt_cwd = parts[11] or ""
  local pane_cwd = parts[12] or ""
  -- Support both 15-field format (with session_id + session_attached_list) and 13-field legacy mocks
  local session_uid, attached_list, pane_title
  if #parts >= 15 then
    session_uid = parts[13] or ""
    attached_list = parts[14] or ""
    pane_title = (#parts > 15) and table.concat(parts, FIELD_SEP, 15) or (parts[15] or "")
  else
    session_uid = ""
    attached_list = ""
    pane_title = (#parts > 13) and table.concat(parts, FIELD_SEP, 13) or (parts[13] or "")
  end
  pane_title = (pane_title or ""):gsub("\t", " ")
  return {
    name = parts[1] or "",
    created = created_raw,
    attached = attached_raw,
    pane_dead = dead_raw == "1",
    pane_dead_status = dead_status,
    owner = parts[6] or "",
    session_id = parts[7] or "",
    space_id = parts[8] or "",
    run_id = parts[9] or "",
    provider = parts[10] or "",
    cwd = (opt_cwd ~= "") and opt_cwd or pane_cwd,
    pane_current_path = pane_cwd,
    session_uid = session_uid,
    attached_list = attached_list,
    pane_title = pane_title,
  }
end

local function decode_list_res(res)
  if res.code ~= 0 then
    if is_no_server_error(res.stderr, res.code) then
      return {}, nil
    end
    return nil, (res.stderr ~= "" and vim.trim(res.stderr) or ("tmux list-sessions failed with code " .. tostring(res.code)))
  end
  local sessions = {}
  for _, line in ipairs(vim.split(res.stdout or "", "\n", { plain = true })) do
    if line ~= "" then
      local parsed = parse_session_line(line)
      if parsed then
        table.insert(sessions, parsed)
      end
    end
  end
  return sessions, nil
end

function M.list_sessions(cb)
  local argv = base_argv()
  table.insert(argv, "list-sessions")
  table.insert(argv, "-F")
  table.insert(argv, LIST_FORMAT)
  if cb then
    return run(argv, {}, function(res)
      cb(decode_list_res(res))
    end)
  end
  return decode_list_res(run(argv))
end

function M.inspect_session(tmux_name)
  local sessions, err = M.list_sessions()
  if not sessions then
    return nil, err
  end
  for _, s in ipairs(sessions) do
    if s.name == tmux_name then
      return {
        exists = true,
        name = s.name,
        created = s.created,
        attached = s.attached,
        pane_current_path = s.pane_current_path,
        pane_title = s.pane_title,
        pane_dead = s.pane_dead,
        pane_dead_status = s.pane_dead_status,
        owner = s.owner,
        session_id = s.session_id,
        space_id = s.space_id,
        run_id = s.run_id,
        provider = s.provider,
        cwd = s.cwd,
        session_uid = s.session_uid,
        attached_list = s.attached_list,
      }, nil
    end
  end
  return { exists = false }, nil
end

function M.list_clients(tmux_name)
  if not tmux_name or tmux_name == "" then
    return {}, nil
  end
  local argv = base_argv()
  table.insert(argv, "list-clients")
  table.insert(argv, "-t")
  table.insert(argv, "=" .. tmux_name)
  table.insert(argv, "-F")
  table.insert(argv, "#{client_pid} #{client_name}")
  local res = run(argv)
  if res.code ~= 0 then
    if is_no_server_error(res.stderr, res.code) or is_no_session_error(res.stderr) then
      return {}, nil
    end
    return nil, (res.stderr ~= "" and vim.trim(res.stderr) or ("tmux list-clients failed with code " .. tostring(res.code)))
  end
  local clients = {}
  for _, line in ipairs(vim.split(res.stdout or "", "\n", { plain = true })) do
    local trimmed = vim.trim(line)
    if trimmed ~= "" then
      local pid_str, name = trimmed:match("^(%d+)%s+(.+)$")
      if pid_str then
        table.insert(clients, { pid = tonumber(pid_str), name = name })
      end
    end
  end
  return clients, nil
end

function M.list_all_clients(cb)
  local argv = base_argv()
  table.insert(argv, "list-clients")
  table.insert(argv, "-F")
  table.insert(argv, LIST_CLIENTS_FORMAT)

  local function parse(res)
    if res.code ~= 0 then
      if is_no_server_error(res.stderr, res.code) then
        return {}, nil
      end
      return nil, (res.stderr ~= "" and vim.trim(res.stderr) or ("tmux list-clients failed with code " .. tostring(res.code)))
    end
    local by_session = {}
    for _, line in ipairs(vim.split(res.stdout or "", "\n", { plain = true })) do
      if line ~= "" then
        local sname, pid_str, cname
        local parts = vim.split(line, FIELD_SEP, { plain = true })
        if #parts >= 3 then
          sname = parts[1]
          pid_str = parts[2]
          cname = table.concat(parts, FIELD_SEP, 3)
        else
          sname, pid_str, cname = line:match("^([^\t]+)\t(%d+)%s*(.*)$")
        end
        if sname and sname ~= "" and pid_str and pid_str:match("^%d+$") then
          by_session[sname] = by_session[sname] or {}
          table.insert(by_session[sname], { pid = tonumber(pid_str), name = cname or "" })
        end
      end
    end
    return by_session, nil
  end

  if cb then
    run(argv, {}, function(res)
      local map, err = parse(res)
      cb(map, err)
    end)
    return nil, nil
  end
  return parse(run(argv))
end

local function build_identity_expr(opts)
  if not (is_safe_id(opts.run_id) and is_safe_id(opts.session_id) and is_safe_id(opts.space_id)) then
    return nil
  end
  local function same(tag, val)
    return "#{==:#{@womni_" .. tag .. "}," .. (val or "") .. "}"
  end
  return "#{&&:#{&&:" .. same("owner", "1") .. "," .. same("run_id", opts.run_id) .. "},"
    .. "#{&&:" .. same("session_id", opts.session_id) .. "," .. same("space_id", opts.space_id) .. "}}"
end

function M.kill_session_guarded(opts)
  if type(opts) ~= "table" or not is_nonempty_safe_id(opts.name) then
    return false, "uncertain session name"
  end
  local identity = build_identity_expr({
    run_id = opts.run_id or "",
    session_id = opts.session_id or "",
    space_id = opts.space_id or "",
  })
  if not identity then
    return false, "uncertain session identity"
  end
  local expected_attached = tonumber(opts.attached) or 0
  if expected_attached ~= 0 and expected_attached ~= 1 then
    return false, "multiple clients attached"
  end
  local cond = "#{&&:" .. identity .. ",#{==:#{session_attached}," .. tostring(expected_attached) .. "}}"
  if opts.pane_dead then
    cond = "#{&&:" .. cond .. ",#{==:#{pane_dead},1}}"
  end
  if expected_attached == 1 then
    if not opts.client or not tostring(opts.client):match("^/dev/[%w/_.-]+$") then
      return false, "uncertain client attachment"
    end
    cond = "#{&&:" .. cond .. ",#{==:#{session_attached_list}," .. tostring(opts.client) .. "}}"
  end
  local argv = base_argv()
  table.insert(argv, "if-shell")
  table.insert(argv, "-F")
  table.insert(argv, "-t")
  table.insert(argv, "=" .. opts.name .. ":")
  table.insert(argv, cond)
  table.insert(argv, "kill-session -t '=" .. opts.name .. "'")
  table.insert(argv, "display-message -p 'Session identity or attachment changed'")
  local res = run(argv)
  if res.code ~= 0 then
    if is_no_server_error(res.stderr, res.code) or is_no_session_error(res.stderr) then
      return true, nil
    end
    return false, (res.stderr ~= "" and vim.trim(res.stderr) or "tmux guarded kill failed")
  end
  local out = vim.trim(res.stdout or "")
  if out ~= "" then
    return false, out
  end
  return true, nil
end

function M.claim_session_guarded(opts)
  if type(opts) ~= "table" or not is_nonempty_safe_id(opts.name) then
    return false, "uncertain session name"
  end
  if not (is_nonempty_safe_id(opts.new_session_id) and is_nonempty_safe_id(opts.new_space_id)) then
    return false, "invalid target session/space id"
  end
  if opts.new_run_id ~= nil and not is_nonempty_safe_id(opts.new_run_id) then
    return false, "invalid target run id"
  end
  local identity = build_identity_expr({
    run_id = opts.run_id or "",
    session_id = opts.old_session_id or "",
    space_id = opts.old_space_id or "",
  })
  if not identity then
    return false, "uncertain session identity"
  end
  local cond = "#{&&:" .. identity .. ",#{&&:#{==:#{session_attached},0},#{!=:#{pane_dead},1}}}"
  local cmd = string.format(
    "set-option -t '=%s:' @womni_space_id %s ; set-option -t '=%s:' @womni_session_id %s",
    opts.name,
    opts.new_space_id,
    opts.name,
    opts.new_session_id
  )
  if opts.new_run_id then
    cmd = cmd .. string.format(" ; set-option -t '=%s:' @womni_run_id %s", opts.name, opts.new_run_id)
  end
  local argv = base_argv()
  table.insert(argv, "if-shell")
  table.insert(argv, "-F")
  table.insert(argv, "-t")
  table.insert(argv, "=" .. opts.name .. ":")
  table.insert(argv, cond)
  table.insert(argv, cmd)
  table.insert(argv, "display-message -p 'Session identity or attachment changed'")
  local res = run(argv)
  if res.code ~= 0 then
    return false, (res.stderr ~= "" and vim.trim(res.stderr) or "tmux guarded claim failed")
  end
  local out = vim.trim(res.stdout or "")
  if out ~= "" then
    return false, out
  end
  return true, nil
end

function M.capture_pane(tmux_name, opts)
  local start = (opts and opts.start) or "-"
  local argv = base_argv()
  table.insert(argv, "capture-pane")
  table.insert(argv, "-p")
  table.insert(argv, "-S")
  table.insert(argv, tostring(start))
  table.insert(argv, "-J")
  table.insert(argv, "-t")
  table.insert(argv, "=" .. tmux_name .. ":")
  local res = run(argv)
  if res.code ~= 0 then
    return nil, (res.stderr ~= "" and vim.trim(res.stderr) or ("tmux capture-pane failed with code " .. tostring(res.code)))
  end
  return res.stdout or "", nil
end

function M.kill_session(tmux_name)
  local argv = base_argv()
  table.insert(argv, "kill-session")
  table.insert(argv, "-t")
  table.insert(argv, "=" .. tmux_name)
  local res = run(argv)
  if res.code ~= 0 then
    if is_no_server_error(res.stderr, res.code) or is_no_session_error(res.stderr) then
      return true, nil
    end
    return false, (res.stderr ~= "" and vim.trim(res.stderr) or ("tmux kill-session failed with code " .. tostring(res.code)))
  end
  return true, nil
end

return M
