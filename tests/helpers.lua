local M = {}

local pass_count = 0
local fail_count = 0
local failures = {}

function M.test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    pass_count = pass_count + 1
    io.write("  PASS  " .. name .. "\n")
  else
    fail_count = fail_count + 1
    table.insert(failures, { name = name, err = tostring(err) })
    io.write("  FAIL  " .. name .. "\n    " .. tostring(err) .. "\n")
  end
end

function M.assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(string.format("%s: expected %s, got %s", msg or "assert_eq", vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

function M.assert_true(val, msg)
  if not val then
    error(msg or "expected truthy value", 2)
  end
end

function M.assert_false(val, msg)
  if val then
    error(msg or "expected falsy value", 2)
  end
end

function M.assert_contains(haystack, needle, msg)
  local s = tostring(haystack or "")
  if s:find(tostring(needle), 1, true) == nil then
    error(string.format("%s: expected %q to contain %q", msg or "assert_contains", s, tostring(needle)), 2)
  end
end

function M.assert_not_contains(haystack, needle, msg)
  local s = tostring(haystack or "")
  if s:find(tostring(needle), 1, true) ~= nil then
    error(string.format("%s: expected %q NOT to contain %q", msg or "assert_not_contains", s, tostring(needle)), 2)
  end
end

function M.summary(suite_name)
  io.write(string.format("[%s] %d passed, %d failed\n", suite_name, pass_count, fail_count))
  if fail_count > 0 then
    vim.cmd("cquit 1")
  end
end

function M.new_temp_env()
  local base = vim.fn.tempname()
  vim.fn.mkdir(base, "p")
  local state_dir = vim.fs.joinpath(base, "state")
  local journal_dir = vim.fs.joinpath(base, "journal")
  local copilot_dir = vim.fs.joinpath(base, "copilot-state")
  local hooks_dir = vim.fs.joinpath(base, "hooks")
  local space_a = vim.fs.joinpath(base, "repo-a")
  local space_b = vim.fs.joinpath(base, "repo-b")
  local override_dir = vim.fs.joinpath(base, "override-dir")
  for _, d in ipairs({ state_dir, journal_dir, copilot_dir, hooks_dir, space_a, space_b, override_dir }) do
    vim.fn.mkdir(d, "p")
  end
  return {
    base = base,
    state_dir = state_dir,
    journal_dir = journal_dir,
    copilot_dir = copilot_dir,
    hooks_dir = hooks_dir,
    codex_hooks = vim.fs.joinpath(hooks_dir, "codex_hooks.json"),
    copilot_hooks = vim.fs.joinpath(hooks_dir, "copilot_womni.json"),
    claude_hooks = vim.fs.joinpath(hooks_dir, "claude_settings.json"),
    agy_hooks = vim.fs.joinpath(hooks_dir, "agy_hooks.json"),
    space_a = space_a,
    space_b = space_b,
    override_dir = override_dir,
  }
end

function M.new_mock_tmux(util)
  local server = {
    sessions = {},
    list_error = nil,
    inspect_hook = nil,
    commands = {},
    version = "tmux 3.4",
  }

  local function strip_exact(target)
    if type(target) ~= "string" then
      return target
    end
    local s = target
    if s:sub(1, 1) == "=" then
      s = s:sub(2)
    end
    if s:sub(-1) == ":" then
      s = s:sub(1, -2)
    end
    return s
  end

  local function parse_flag(argv, flag)
    for i = 1, #argv - 1 do
      if argv[i] == flag then
        return argv[i + 1], i
      end
    end
    return nil, nil
  end

  local function exec_single(argv)
    local cmd_idx = nil
    for i, a in ipairs(argv) do
      if a == "new-session" or a == "set-option" or a == "list-sessions" or a == "capture-pane" or a == "kill-session" or a == "source-file" or a == "list-clients" or a == "if-shell" then
        cmd_idx = i
        break
      end
    end
    if not cmd_idx then
      return { code = 1, stdout = "", stderr = "unknown tmux command" }
    end
    local sub = argv[cmd_idx]

    if sub == "source-file" then
      return { code = 0, stdout = "", stderr = "" }

    elseif sub == "list-clients" then
      local raw_t = parse_flag(argv, "-t")
      if not raw_t then
        local fmt = parse_flag(argv, "-F") or ""
        local include_session = fmt:find("#{session_name}", 1, true) ~= nil
        local client_sep = fmt:match("^#{session_name}(.-)#{client_pid}") or "\t"
        local out = {}
        for _, s in pairs(server.sessions) do
          if type(s.clients) == "table" and #s.clients > 0 then
            for _, c in ipairs(s.clients) do
              if include_session then
                table.insert(out, s.name .. client_sep .. tostring(c.pid) .. client_sep .. tostring(c.name or "/dev/pts/1"))
              else
                table.insert(out, tostring(c.pid) .. " " .. tostring(c.name or "/dev/pts/1"))
              end
            end
          elseif s.attached and s.attached > 0 and s.client_pid then
            if include_session then
              table.insert(out, s.name .. client_sep .. tostring(s.client_pid) .. client_sep .. (s.attached_list or "/dev/pts/1"))
            else
              table.insert(out, tostring(s.client_pid) .. " " .. (s.attached_list or "/dev/pts/1"))
            end
          end
        end
        return { code = 0, stdout = (#out > 0 and (table.concat(out, "\n") .. "\n") or ""), stderr = "" }
      end
      local target = strip_exact(raw_t)
      local s = server.sessions[target]
      if not s then
        return { code = 1, stdout = "", stderr = "can't find session: " .. tostring(target) }
      end
      if type(s.clients) == "table" and #s.clients > 0 then
        local out = {}
        for _, c in ipairs(s.clients) do
          table.insert(out, tostring(c.pid) .. " " .. tostring(c.name or "/dev/pts/1"))
        end
        return { code = 0, stdout = table.concat(out, "\n") .. "\n", stderr = "" }
      end
      if s.attached and s.attached > 0 and s.client_pid then
        return { code = 0, stdout = tostring(s.client_pid) .. " " .. (s.attached_list or "/dev/pts/1") .. "\n", stderr = "" }
      end
      return { code = 0, stdout = "", stderr = "" }

    elseif sub == "if-shell" then
      -- Evaluate simplified tmux #{==:#{...},...} condition for guarded kill/claim
      local cond_idx = nil
      for i = cmd_idx + 1, #argv do
        if argv[i] == "-F" then
          -- skip flag
        elseif argv[i] == "-t" then
          -- next arg is target
        elseif argv[i - 1] == "-t" then
          -- skip target value
        else
          cond_idx = i
          break
        end
      end
      local raw_target = parse_flag(argv, "-t")
      if type(raw_target) == "string" and raw_target:sub(1, 1) == "=" and raw_target:sub(-1) ~= ":" then
        return { code = 1, stdout = "", stderr = "no such session: " .. raw_target }
      end
      local target = strip_exact(raw_target)
      local cond = cond_idx and argv[cond_idx] or ""
      local true_cmd = cond_idx and argv[cond_idx + 1] or ""
      local s = server.sessions[target]
      if not s then
        return { code = 1, stdout = "", stderr = "can't find session: " .. tostring(target) }
      end
      local function eval_var(var)
        if var == "@womni_owner" then return s.opts["@womni_owner"] or "" end
        if var == "@womni_run_id" then return s.opts["@womni_run_id"] or "" end
        if var == "@womni_session_id" then return s.opts["@womni_session_id"] or "" end
        if var == "@womni_space_id" then return s.opts["@womni_space_id"] or "" end
        if var == "session_attached" then
          if type(s.clients) == "table" and #s.clients > 0 then
            return tostring(#s.clients)
          end
          return tostring(s.attached or 0)
        end
        if var == "session_attached_list" then
          if s.attached_list and s.attached_list ~= "" then
            return s.attached_list
          end
          if type(s.clients) == "table" and #s.clients > 0 then
            local names = {}
            for _, c in ipairs(s.clients) do
              table.insert(names, tostring(c.name or "/dev/pts/1"))
            end
            return table.concat(names, ",")
          end
          return ""
        end
        if var == "pane_dead" then return s.pane_dead and "1" or "0" end
        return ""
      end
      local matched = true
      for var, val in cond:gmatch("#{==:#{([^}]+)},([^}]*)}") do
        if eval_var(var) ~= val then
          matched = false
          break
        end
      end
      if matched then
        for var, val in cond:gmatch("#{!=:#{([^}]+)},([^}]*)}") do
          if eval_var(var) == val then
            matched = false
            break
          end
        end
      end
      if not matched then
        return { code = 0, stdout = "Session identity or attachment changed\n", stderr = "" }
      end
      if true_cmd:find("kill%-session") then
        server.sessions[target] = nil
        return { code = 0, stdout = "", stderr = "" }
      end
      if true_cmd:find("set%-option") then
        for key, val in true_cmd:gmatch("(@womni_[%w_]+)%s+([^%s;]+)") do
          s.opts[key] = val
        end
        return { code = 0, stdout = "", stderr = "" }
      end
      return { code = 0, stdout = "", stderr = "" }

    elseif sub == "new-session" then
      local name = parse_flag(argv, "-s")
      local cwd = parse_flag(argv, "-c") or ""
      local env = {}
      local raw_cmd = {}
      local cmd_parts = {}
      local after_double_dash = false
      local i = cmd_idx + 1
      while i <= #argv do
        local a = argv[i]
        if after_double_dash then
          table.insert(raw_cmd, a)
          table.insert(cmd_parts, a)
          i = i + 1
        elseif a == "--" then
          after_double_dash = true
          i = i + 1
        elseif a == "-d" then
          i = i + 1
        elseif a == "-s" or a == "-c" or a == "-x" or a == "-y" then
          i = i + 2
        elseif a == "-e" then
          local kv = argv[i + 1] or ""
          local k, v = kv:match("^([^=]+)=(.*)$")
          if k then env[k] = v end
          i = i + 2
        else
          table.insert(raw_cmd, a)
          i = i + 1
        end
      end
      if #cmd_parts == 0 then
        cmd_parts = vim.deepcopy(raw_cmd)
      end
      server.sessions[name] = {
        name = name,
        session_uid = "$" .. tostring((util.now() % 1000) + vim.tbl_count(server.sessions) + 1),
        created = util.now(),
        attached = 0,
        attached_list = "",
        pane_current_path = cwd,
        pane_title = "",
        pane_dead = false,
        pane_dead_status = 0,
        scrollback = "",
        env = env,
        raw_cmd = raw_cmd,
        cmd = cmd_parts,
        opts = {},
      }
      return { code = 0, stdout = "", stderr = "" }

    elseif sub == "set-option" then
      local raw_target, tidx = parse_flag(argv, "-t")
      if type(raw_target) == "string" and raw_target:sub(1, 1) == "=" and raw_target:sub(-1) ~= ":" then
        return { code = 1, stdout = "", stderr = "no such session: " .. raw_target }
      end
      local target = strip_exact(raw_target)
      local s = server.sessions[target]
      if not s then
        return { code = 1, stdout = "", stderr = "can't find session: " .. tostring(target) }
      end
      local key = argv[tidx + 2]
      local val = argv[tidx + 3] or ""
      s.opts[key] = val
      return { code = 0, stdout = "", stderr = "" }

    elseif sub == "list-sessions" then
      if server.list_error then
        return { code = 1, stdout = "", stderr = server.list_error }
      end
      if server.inspect_hook then
        server.inspect_hook(server)
      end
      local fmt = parse_flag(argv, "-F") or ""
      local sep = fmt:match("^#{session_name}(.-)#{session_created}") or require("womni.tmux").field_separator()
      local lines = {}
      for _, s in pairs(server.sessions) do
        local safe_title = (s.pane_title or ""):gsub("\t", " ")
        local attached_list = s.attached_list
        if (not attached_list or attached_list == "") and type(s.clients) == "table" and #s.clients > 0 then
          local names = {}
          for _, c in ipairs(s.clients) do
            table.insert(names, tostring(c.name or "/dev/pts/1"))
          end
          attached_list = table.concat(names, ",")
        end
        local attached_count = s.attached or 0
        if attached_count == 0 and type(s.clients) == "table" and #s.clients > 0 then
          attached_count = #s.clients
        end
        local row = {
          s.name,
          tostring(s.created or 0),
          tostring(attached_count),
          s.pane_dead and "1" or "0",
          s.pane_dead and tostring(s.pane_dead_status or 1) or "",
          s.opts["@womni_owner"] or "",
          s.opts["@womni_session_id"] or "",
          s.opts["@womni_space_id"] or "",
          s.opts["@womni_run_id"] or "",
          s.opts["@womni_provider"] or "",
          s.opts["@womni_cwd"] or "",
          s.pane_current_path or "",
          s.session_uid or "$1",
          attached_list or "",
          safe_title,
        }
        table.insert(lines, table.concat(row, sep))
      end
      if #lines == 0 then
        return { code = 1, stdout = "", stderr = "no server running on /tmp/tmux-womni" }
      end
      return { code = 0, stdout = table.concat(lines, "\n") .. "\n", stderr = "" }

    elseif sub == "capture-pane" then
      local target = strip_exact(parse_flag(argv, "-t"))
      local s = server.sessions[target]
      if not s then
        return { code = 1, stdout = "", stderr = "can't find session: " .. tostring(target) }
      end
      return { code = 0, stdout = s.scrollback or "", stderr = "" }

    elseif sub == "kill-session" then
      local target = strip_exact(parse_flag(argv, "-t"))
      if not server.sessions[target] then
        return { code = 1, stdout = "", stderr = "can't find session: " .. tostring(target) }
      end
      server.sessions[target] = nil
      return { code = 0, stdout = "", stderr = "" }
    end

    return { code = 1, stdout = "", stderr = "unhandled subcommand" }
  end

  local function runner(argv)
    table.insert(server.commands, vim.deepcopy(argv))
    for _, a in ipairs(argv) do
      if a == "-V" then
        return { code = 0, stdout = server.version .. "\n", stderr = "" }
      end
    end
    -- Support chained commands separated by ";"
    local current = {}
    for _, a in ipairs(argv) do
      if a == ";" then
        local r = exec_single(current)
        if r.code ~= 0 then
          return r
        end
        current = {}
      else
        table.insert(current, a)
      end
    end
    if #current > 0 then
      return exec_single(current)
    end
    return { code = 0, stdout = "", stderr = "" }
  end

  return server, runner
end

function M.new_mock_jobstart()
  local jobs = {
    next_id = 100,
    launched = {},
  }
  local function fn(cmd, opts)
    local id = jobs.next_id
    jobs.next_id = jobs.next_id + 1
    table.insert(jobs.launched, { id = id, cmd = cmd, opts = opts })
    return id
  end
  return jobs, fn
end

function M.setup_fresh_womni(env)
  local womni = require("womni")
  local journal = require("womni.journal")
  local providers = require("womni.providers")
  local review = require("womni.review")
  local sidebar = require("womni.sidebar")
  local status = require("womni.status")
  local store = require("womni.store")
  local terminal = require("womni.terminal")
  local tmux = require("womni.tmux")
  local util = require("womni.util")

  review.reset()
  journal.stop()
  providers.stop_all_watches()
  require("womni.providers.copilot").set_list_runner(nil)
  require("womni.actions").reset_hook_warnings()
  require("womni.menu").close()
  sidebar.reset()
  require("womni.splash").reset()
  require("womni.git").reset()
  require("womni.notify").reset()
  status.reset()
  terminal.set_jobpid(nil)
  store.reset()
  womni.reset_activated()

  -- Reset tabs back to a single clean empty buffer
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  local fresh_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_win_set_buf(vim.api.nvim_get_current_win(), fresh_buf)

  local clock = 1700000000
  util.set_clock(function() return clock end)

  womni.setup({
    state_dir = env.state_dir,
    journal_dir = env.journal_dir,
    copilot_state_dir = env.copilot_dir,
    hooks = {
      codex_path = env.codex_hooks,
      copilot_path = env.copilot_hooks,
      claude_path = env.claude_hooks,
      agy_path = env.agy_hooks,
    },
    auto_open_on_empty = false,
    window_title = false,
    worktree_dir = vim.fs.joinpath(env.base, "worktrees"),
    poll_ms = 0,
  })

  local mock_server, runner = M.new_mock_tmux(util)
  tmux.set_runner(runner)
  local mock_jobs, jfn = M.new_mock_jobstart()
  terminal.set_jobstart(jfn)

  return {
    womni = womni,
    mock_server = mock_server,
    mock_jobs = mock_jobs,
    set_clock = function(ts) clock = ts end,
    advance_clock = function(sec) clock = clock + sec end,
  }
end

return M
