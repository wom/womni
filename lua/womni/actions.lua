local config = require("womni.config")
local git = require("womni.git")
local hooks = require("womni.hooks")
local providers = require("womni.providers")
local review = require("womni.review")
local sidebar = require("womni.sidebar")
local spaces = require("womni.spaces")
local splash = require("womni.splash")
local status = require("womni.status")
local store = require("womni.store")
local terminal = require("womni.terminal")
local util = require("womni.util")

local M = {}

local warned_hook_providers = {}

local function resolve_space(space_id)
  if space_id ~= nil then
    return store.get_space(space_id)
  end
  return store.get_active_space()
end

local function resolve_session(session_id)
  if session_id ~= nil then
    return store.get_session(session_id)
  end
  return store.get_session_by_bufnr(vim.api.nvim_get_current_buf())
end

function M.reset_hook_warnings()
  warned_hook_providers = {}
end

local function in_terminal_mode()
  local m = vim.api.nvim_get_mode().mode
  return type(m) == "string" and m:sub(1, 1) == "t"
end

local function run_out_of_terminal(fn)
  if not in_terminal_mode() then
    return fn(nil)
  end
  local pre = {
    win = vim.api.nvim_get_current_win(),
    buf = vim.api.nvim_get_current_buf(),
    mode = "t",
  }
  pcall(vim.cmd, "stopinsert")
  vim.schedule(function()
    fn(pre)
  end)
  return true
end

local function restore_terminal_if_origin(pre)
  if pre
    and pre.mode == "t"
    and pre.buf
    and vim.api.nvim_buf_is_valid(pre.buf)
    and vim.api.nvim_get_current_buf() == pre.buf
    and vim.bo[pre.buf].buftype == "terminal"
  then
    pcall(vim.cmd, "startinsert")
  end
end

local function jump_to_agent(target, opts)
  opts = opts or {}
  if not target then
    return nil
  end
  if target.status ~= "stopped" then
    local ok_own, own_err = terminal.verify_live_ownership(target)
    if not ok_own then
      vim.notify("womni: " .. tostring(own_err), vim.log.levels.WARN)
      return nil
    end
  end
  status.capture_origin_if_needed(target.id, { origin_override = opts.origin_override })
  local sp = store.get_space(target.space_id)
  local buf, err = status.with_ack_suppressed(function()
    if sp then
      spaces.switch_space(sp.id, { focus_last = false })
    end
    return terminal.attach_session(target, { enter_insert = opts.enter_insert == true })
  end)
  if not buf then
    vim.notify("womni: " .. tostring(err), vim.log.levels.WARN)
    return nil
  end
  return target
end

function M.next_input(opts)
  opts = opts or {}
  local target = status.next_needs_you()
  if not target then
    vim.notify("womni: no agents waiting for input", vim.log.levels.INFO)
    return nil
  end
  if not opts.origin_override and in_terminal_mode() then
    return run_out_of_terminal(function(pre)
      if not M.next_input(vim.tbl_extend("force", opts, { origin_override = pre })) then
        restore_terminal_if_origin(pre)
      end
    end)
  end
  return jump_to_agent(target, {
    enter_insert = true,
    origin_override = opts.origin_override,
  })
end

function M.next_done(opts)
  opts = opts or {}
  local target = status.next_done()
  if not target then
    vim.notify("womni: no unread completions", vim.log.levels.INFO)
    return nil
  end
  if not opts.origin_override and in_terminal_mode() then
    return run_out_of_terminal(function(pre)
      if not M.next_done(vim.tbl_extend("force", opts, { origin_override = pre })) then
        restore_terminal_if_origin(pre)
      end
    end)
  end
  local res = jump_to_agent(target, {
    enter_insert = false,
    origin_override = opts.origin_override,
  })
  if res then
    status.acknowledge_viewed()
  end
  return res
end

function M.back()
  if not status.get_triage_origin() then
    vim.notify("womni: no previous triage origin", vim.log.levels.INFO)
    return false
  end
  if in_terminal_mode() then
    return run_out_of_terminal(function(pre)
      if not M.back() then
        restore_terminal_if_origin(pre)
      end
    end)
  end
  local origin = status.clear_triage()
  if not origin then
    vim.notify("womni: no previous triage origin", vim.log.levels.INFO)
    return false
  end
  local sp = origin.space_id and store.get_space(origin.space_id) or nil
  if sp then
    spaces.switch_space(sp.id, { focus_last = false })
  elseif origin.tabpage and vim.api.nvim_tabpage_is_valid(origin.tabpage) then
    vim.api.nvim_set_current_tabpage(origin.tabpage)
  end
  local target_win = nil
  if origin.win_id and vim.api.nvim_win_is_valid(origin.win_id) and not spaces.is_sidebar_win(origin.win_id) then
    target_win = origin.win_id
  elseif sp then
    local mains = spaces.main_windows(sp.tabpage)
    target_win = mains[1]
  elseif origin.tabpage and vim.api.nvim_tabpage_is_valid(origin.tabpage) then
    local mains = spaces.main_windows(origin.tabpage)
    target_win = mains[1]
  end
  if not target_win or not vim.api.nvim_win_is_valid(target_win) then
    return false
  end
  if origin.bufnr and vim.api.nvim_buf_is_valid(origin.bufnr) then
    local cur_tab = vim.api.nvim_get_current_tabpage()
    local existing = spaces.find_win_with_buf(cur_tab, origin.bufnr)
    if existing and vim.api.nvim_win_is_valid(existing) then
      target_win = existing
    else
      local cur_buf = vim.api.nvim_win_get_buf(target_win)
      if cur_buf ~= origin.bufnr
        and (vim.bo[cur_buf].filetype == "womni_placeholder" or store.get_session_by_bufnr(cur_buf) ~= nil)
      then
        vim.api.nvim_win_set_buf(target_win, origin.bufnr)
      end
    end
  end
  vim.api.nvim_set_current_win(target_win)
  if sp then
    sp.last_win = target_win
  end
  local focused_buf = vim.api.nvim_win_get_buf(target_win)
  if origin.is_terminal and origin.was_insert and vim.bo[focused_buf].buftype == "terminal" then
    pcall(vim.cmd, "startinsert")
  else
    pcall(vim.cmd, "stopinsert")
  end
  return true
end

function M.select_space(space_id)
  local sp, err = spaces.switch_space(space_id)
  if not sp then
    vim.notify("womni: " .. tostring(err), vim.log.levels.WARN)
  end
  return sp
end

local SKIP_DIR_NAMES = {
  node_modules = true,
  target = true,
  dist = true,
  build = true,
  vendor = true,
  venv = true,
  [".venv"] = true,
  __pycache__ = true,
  [".git"] = true,
  [".cache"] = true,
  [".next"] = true,
  [".nuxt"] = true,
  out = true,
}

local COMMON_DEV_ROOTS = {
  "src",
  "code",
  "projects",
  "dev",
  "work",
  "repos",
  "workspace",
  "git",
}

local MAX_DISCOVER_DIRS = 500
local MAX_DISCOVER_DEPTH = 2

local function has_git_marker(dir)
  return vim.uv.fs_stat(vim.fs.joinpath(dir, ".git")) ~= nil
end

function M.discover_space_dirs(opts)
  opts = opts or {}
  local default_raw = opts.default_dir or vim.fn.getcwd()
  local default_dir = (type(default_raw) == "string" and default_raw ~= "") and util.normalize_dir(default_raw) or nil
  local home = vim.env.HOME or vim.uv.os_homedir() or ""
  local norm_home = (home ~= "") and util.normalize_dir(home) or ""

  local roots = {}
  local seen_roots = {}
  local function add_root(r, allow_home)
    if type(r) ~= "string" or r == "" then
      return
    end
    local nr = util.normalize_dir(r)
    if nr == "" or nr == "/" or (not allow_home and norm_home ~= "" and nr == norm_home) then
      return
    end
    if not seen_roots[nr] and util.dir_exists(nr) then
      seen_roots[nr] = true
      table.insert(roots, nr)
    end
  end

  local cfg_roots = config.get().space_roots
  local has_cfg_roots = type(cfg_roots) == "table" and #cfg_roots > 0
  if has_cfg_roots then
    for _, r in ipairs(cfg_roots) do
      add_root(r, true)
    end
  else
    for _, sp in ipairs(store.state.spaces) do
      if type(sp.dir) == "string" and sp.dir ~= "" then
        add_root(vim.fs.dirname(util.normalize_dir(sp.dir)), false)
      end
    end
    if default_dir then
      add_root(vim.fs.dirname(default_dir), false)
    end
    if norm_home ~= "" then
      for _, sub in ipairs(COMMON_DEV_ROOTS) do
        add_root(vim.fs.joinpath(norm_home, sub), false)
      end
    end
  end

  local existing_exact = {}
  local existing_real = {}
  for _, sp in ipairs(store.state.spaces) do
    if type(sp.dir) == "string" and sp.dir ~= "" then
      local nd = util.normalize_dir(sp.dir)
      existing_exact[nd] = existing_exact[nd] or sp.name
      local real = vim.uv.fs_realpath(nd)
      if real then
        existing_real[real] = existing_real[real] or sp.name
      end
    end
  end

  local candidates = {}
  local seen_dirs = {}
  local function add_candidate(dir_path, is_git, is_default)
    if #candidates >= MAX_DISCOVER_DIRS then
      return
    end
    local nd = util.normalize_dir(dir_path)
    if nd == "" or seen_dirs[nd] then
      return
    end
    local real = vim.uv.fs_realpath(nd)
    local key = real or nd
    if seen_dirs[key] then
      return
    end
    seen_dirs[nd] = true
    seen_dirs[key] = true
    table.insert(candidates, {
      path = nd,
      short = util.short_dir(nd),
      is_git = is_git == true,
      existing_space = existing_exact[nd] or existing_real[key],
      is_default = is_default == true,
    })
  end

  if default_dir and util.dir_exists(default_dir) then
    add_candidate(default_dir, has_git_marker(default_dir), true)
  end

  local function scan(dir, depth)
    if #candidates >= MAX_DISCOVER_DIRS or depth > MAX_DISCOVER_DEPTH then
      return
    end
    local req = vim.uv.fs_scandir(dir)
    if not req then
      return
    end
    while #candidates < MAX_DISCOVER_DIRS do
      local name, ftype = vim.uv.fs_scandir_next(req)
      if not name then
        break
      end
      if name:sub(1, 1) ~= "." and not SKIP_DIR_NAMES[name] then
        local full = vim.fs.joinpath(dir, name)
        local is_dir = (ftype == "directory")
        if not is_dir and (ftype == "link" or ftype == nil) then
          local st = vim.uv.fs_stat(full)
          is_dir = st ~= nil and st.type == "directory"
        end
        if is_dir then
          local is_git = has_git_marker(full)
          add_candidate(full, is_git, false)
          if depth < MAX_DISCOVER_DEPTH and not is_git then
            scan(full, depth + 1)
          end
        end
      end
    end
  end

  for _, root in ipairs(roots) do
    if has_cfg_roots and has_git_marker(root) then
      add_candidate(root, true, false)
    else
      scan(root, 1)
    end
    if #candidates >= MAX_DISCOVER_DIRS then
      break
    end
  end

  table.sort(candidates, function(a, b)
    if a.is_default ~= b.is_default then
      return a.is_default
    end
    local function rank(c)
      if not c.existing_space and c.is_git then
        return 1
      elseif not c.existing_space then
        return 2
      end
      return 3
    end
    local ra, rb = rank(a), rank(b)
    if ra ~= rb then
      return ra < rb
    end
    return a.short:lower() < b.short:lower()
  end)

  return candidates
end

local function pick_directory(opts, cb)
  opts = opts or {}
  local items = M.discover_space_dirs(opts)
  table.insert(items, { custom = true, label = "[Type custom path...]" })
  vim.ui.select(items, {
    prompt = opts.prompt or "Select directory",
    format_item = function(item)
      if item.custom then
        return item.label
      end
      local label = item.short
      if item.is_git then
        label = label .. " (git)"
      end
      if item.existing_space then
        label = label .. " [space: " .. item.existing_space .. "]"
      end
      return label
    end,
  }, function(choice)
    if not choice then
      return
    end
    if choice.custom then
      vim.ui.input({
        prompt = opts.input_prompt or "Directory: ",
        default = opts.default_dir or vim.fn.getcwd(),
        completion = "dir",
      }, function(input_dir)
        local trimmed_dir = input_dir and vim.trim(input_dir) or ""
        if trimmed_dir == "" then
          return
        end
        cb(trimmed_dir, { from_picker = false })
      end)
    else
      cb(choice.path, { from_picker = true })
    end
  end)
end

function M.new_space(name, dir)
  if name and name ~= "" then
    return spaces.create_space(name, dir or vim.fn.getcwd())
  end
  if in_terminal_mode() then
    return run_out_of_terminal(function()
      M.new_space(name, dir)
    end)
  end
  local function prompt_name_and_create(chosen_dir, pick_opts)
    if type(chosen_dir) ~= "string" then
      return
    end
    local raw_dir = (pick_opts and pick_opts.from_picker) and chosen_dir or vim.trim(chosen_dir)
    if raw_dir == "" then
      return
    end
    local clean_dir = util.normalize_dir(raw_dir)
    if clean_dir == "" then
      return
    end
    local default_name = vim.fs.basename(clean_dir)
    vim.ui.input({ prompt = "Space name: ", default = default_name }, function(input_name)
      local trimmed = input_name and vim.trim(input_name) or ""
      if trimmed == "" then
        return
      end
      local sp, err = spaces.create_space(trimmed, clean_dir)
      if not sp and err then
        vim.notify("womni: " .. tostring(err), vim.log.levels.ERROR)
      end
    end)
  end
  if dir and dir ~= "" then
    prompt_name_and_create(dir)
    return
  end
  pick_directory({ prompt = "New Space directory", default_dir = vim.fn.getcwd() }, prompt_name_and_create)
end

local function ensure_audit_and_poll(opts)
  opts = opts or {}
  local first_audit = not store.state.audit_done
  local audit_res = nil
  if first_audit then
    audit_res = review.audit()
    if not opts.skip_switch and store.state.active_space_id and store.get_space(store.state.active_space_id) then
      spaces.switch_space(store.state.active_space_id)
    end
  end
  review.start_poll_timer()
  return first_audit, audit_res
end

local function ensure_provider_hooks(provider, opts, on_continue, pre, deferred)
  local key = type(provider) == "string" and provider:lower() or ""
  if key == "" or key == "shell" or warned_hook_providers[key] then
    return on_continue()
  end
  local registration = hooks.provider_status(key)
  if registration.installed then
    return on_continue()
  end
  local pmeta = providers.provider_meta(key)
  local interactive = (#vim.api.nvim_list_uis() > 0)
  if opts and opts.prompt_hooks ~= nil then
    interactive = opts.prompt_hooks == true
  end
  if not interactive then
    warned_hook_providers[key] = true
    if registration.error then
      vim.notify(
        string.format("womni: %s hooks file is unreadable/malformed (%s).", pmeta.label, tostring(registration.error)),
        vim.log.levels.WARN
      )
    else
      local problem = registration.stale and "are outdated or point to a different reporter path" or "are not set up"
      vim.notify(string.format("womni: %s hooks %s. Run :WomniSetupHooks.", pmeta.label, problem), vim.log.levels.WARN)
    end
    return on_continue()
  end
  if not deferred and in_terminal_mode() then
    run_out_of_terminal(function(origin_pre)
      ensure_provider_hooks(key, opts, on_continue, origin_pre, true)
    end)
    return nil, nil
  end
  local is_resume = (opts and opts.is_resume == true)
  local verb = is_resume and "resume" or "start"
  local verb_ing = is_resume and "resuming" or "starting"
  local verb_cap = is_resume and "Resume" or "Start"
  local prompt
  local choices
  if registration.error then
    prompt = string.format("%s hooks file is malformed (%s) — %s anyway?", pmeta.label, tostring(registration.error), verb)
    choices = {
      { id = "skip", label = verb_cap .. " without updating hooks" },
      { id = "cancel", label = "Cancel" },
    }
  else
    prompt = registration.stale
      and string.format("%s hooks are outdated or point to a different womni path — run :WomniSetupHooks before %s?", pmeta.label, verb_ing)
      or string.format("%s hooks are not set up — run :WomniSetupHooks before %s?", pmeta.label, verb_ing)
    choices = {
      { id = "setup", label = "Run :WomniSetupHooks & " .. verb },
      { id = "skip", label = verb_cap .. " without updating hooks" },
      { id = "cancel", label = "Cancel" },
    }
  end
  local sync_done = false
  local sync_r1, sync_r2 = nil, nil
  vim.ui.select(choices, {
    prompt = prompt,
    format_item = function(item) return item.label end,
  }, function(choice)
    if not choice or choice.id == "cancel" then
      restore_terminal_if_origin(pre)
      return
    end
    if choice.id == "setup" then
      local res = M.setup_hooks()
      if res[key] and not res[key].ok then
        vim.notify(
          string.format("womni: %s hook setup failed; fix %s or retry without updating hooks.", key, tostring(res[key].path)),
          vim.log.levels.WARN
        )
        restore_terminal_if_origin(pre)
        return
      end
      sync_r1, sync_r2 = on_continue()
      sync_done = true
    elseif choice.id == "skip" then
      warned_hook_providers[key] = true
      sync_r1, sync_r2 = on_continue()
      sync_done = true
    end
  end)
  if sync_done then
    return sync_r1, sync_r2
  end
  return nil, nil
end

function M.start_provider(provider, cwd, opts)
  opts = opts or {}
  local resolved_cwd = (type(cwd) == "string" and cwd ~= "") and util.normalize_dir(cwd) or nil
  local fallback_cwd = resolved_cwd or util.normalize_dir(vim.fn.getcwd())
  local explicit_space = (type(opts.space) == "table" and opts.space.id ~= nil)
  local init_sp = opts.space or store.get_active_space()
  local target_sp_id = (type(init_sp) == "table" and init_sp.id) or nil
  return ensure_provider_hooks(provider, opts, function()
    local sp
    if target_sp_id ~= nil then
      sp = store.get_space(target_sp_id)
      if not sp then
        vim.notify("womni: target space no longer exists", vim.log.levels.WARN)
        return nil, "target space no longer exists"
      end
      if explicit_space and store.state.active_space_id ~= sp.id then
        spaces.switch_space(sp.id, { focus_last = false })
      end
    else
      sp = store.get_active_space()
      if not sp then
        sp = spaces.create_space(vim.fs.basename(fallback_cwd), fallback_cwd)
      end
    end
    if not sp then
      return nil, "could not create space"
    end
    local sess, err = terminal.start_session({
      space = sp,
      provider = provider,
      cwd = resolved_cwd,
      force_split = opts.force_split,
      split_cmd = opts.split_cmd,
      target_win = opts.target_win,
      enter_insert = opts.enter_insert,
    })
    if err then
      vim.notify("womni: " .. tostring(err), sess and vim.log.levels.WARN or vim.log.levels.ERROR)
      if not sess then
        return nil, err
      end
    end
    ensure_audit_and_poll({ skip_switch = true })
    return sess, err
  end)
end

function M.open_session(session_id, opts)
  local sess = store.get_session(session_id)
  if not sess then
    return false
  end
  local function proceed()
    local cur = store.get_session(session_id)
    if not cur then
      return false
    end
    local ok, err = terminal.open_session(cur, opts)
    if not ok and err then
      vim.notify("womni: " .. tostring(err), vim.log.levels.WARN)
    end
    return ok
  end
  if sess.status == "stopped" then
    return ensure_provider_hooks(sess.provider, vim.tbl_extend("force", opts or {}, { is_resume = true }), proceed) == true
  end
  return proceed()
end

function M.resume_copilot_session(space_id, opts)
  opts = opts or {}
  if in_terminal_mode() then
    return run_out_of_terminal(function()
      M.resume_copilot_session(space_id, opts)
    end)
  end
  local copilot = require("womni.providers.copilot")
  local sp = resolve_space(space_id)
  local target_sp_id = sp and sp.id or nil
  local cwd = util.normalize_dir((sp and sp.dir) or vim.fn.getcwd())
  copilot.list_saved_sessions({ cwd = cwd, all = opts.all }, function(sessions, err)
    if not sessions then
      vim.notify("womni: " .. tostring(err or "failed to list Copilot sessions"), vim.log.levels.WARN)
      return
    end
    local items = {}
    for _, s in ipairs(sessions) do
      if type(s) == "table" and type(s.resumeId) == "string" and s.resumeId ~= "" then
        table.insert(items, s)
      end
    end
    if #items == 0 then
      vim.notify("womni: no saved Copilot sessions found for this Space", vim.log.levels.INFO)
      return
    end
    vim.ui.select(items, {
      prompt = "Resume Copilot session:",
      format_item = function(item)
        local title = (type(item.name) == "string" and item.name ~= "") and item.name or item.resumeId:sub(1, 8)
        local parts = { title }
        if type(item.branch) == "string" and item.branch ~= "" then
          table.insert(parts, item.branch)
        end
        local ts = util.parse_iso_ts(item.modifiedAt)
        if ts then
          table.insert(parts, util.format_age(ts))
        end
        return table.concat(parts, "  ·  ")
      end,
    }, function(picked)
      if not picked or not picked.resumeId then
        return
      end
      for _, existing in ipairs(store.all_sessions()) do
        if existing.native_id == picked.resumeId then
          M.open_session(existing.id, opts)
          return
        end
      end
      local resolved_picked_cwd = (type(picked.cwd) == "string" and picked.cwd ~= "") and util.normalize_dir(picked.cwd) or nil
      ensure_provider_hooks("copilot", vim.tbl_extend("force", opts or {}, { is_resume = true }), function()
        for _, existing in ipairs(store.all_sessions()) do
          if existing.native_id == picked.resumeId then
            M.open_session(existing.id, opts)
            return
          end
        end
        local target_sp
        if target_sp_id ~= nil then
          target_sp = store.get_space(target_sp_id)
          if not target_sp then
            vim.notify("womni: target space no longer exists", vim.log.levels.WARN)
            return
          end
        else
          target_sp = store.get_active_space()
          if not target_sp then
            target_sp = spaces.create_space(vim.fs.basename(resolved_picked_cwd or cwd), resolved_picked_cwd or cwd)
          end
        end
        if not target_sp then
          return
        end
        local label = (type(picked.name) == "string" and picked.name ~= "") and picked.name or nil
        local sess, serr = terminal.start_session({
          space = target_sp,
          provider = "copilot",
          cwd = resolved_picked_cwd or target_sp.dir,
          native_id = picked.resumeId,
          resume = true,
          label = label,
          force_split = opts.force_split,
          split_cmd = opts.split_cmd,
          target_win = opts.target_win,
          enter_insert = opts.enter_insert,
        })
        if serr then
          vim.notify("womni: " .. tostring(serr), sess and vim.log.levels.WARN or vim.log.levels.ERROR)
          if not sess then
            return
          end
        end
        ensure_audit_and_poll({ skip_switch = true })
      end)
    end)
  end)
end

function M.toggle_zoom(win)
  if in_terminal_mode() then
    local target_w = win or vim.api.nvim_get_current_win()
    local target_buf = (target_w and vim.api.nvim_win_is_valid(target_w))
      and vim.api.nvim_win_get_buf(target_w)
      or nil
    return run_out_of_terminal(function()
      M.toggle_zoom(target_w)
      if target_buf
        and vim.api.nvim_buf_is_valid(target_buf)
        and vim.api.nvim_get_current_buf() == target_buf
        and vim.bo[target_buf].buftype == "terminal"
      then
        pcall(vim.cmd, "startinsert")
      end
    end)
  end
  local sp = nil
  if win and vim.api.nvim_win_is_valid(win) then
    sp = store.get_space_by_tabpage(vim.api.nvim_win_get_tabpage(win))
  end
  sp = sp or store.get_active_space()
  local ok, msg = spaces.toggle_zoom(sp, win)
  if not ok then
    vim.notify("womni: " .. tostring(msg), vim.log.levels.INFO)
    return false
  end
  if sidebar.is_open() then
    sidebar.render()
  end
  return true
end

function M.close_pane(win)
  local sp = nil
  if win and vim.api.nvim_win_is_valid(win) then
    sp = store.get_space_by_tabpage(vim.api.nvim_win_get_tabpage(win))
  end
  sp = sp or store.get_active_space()
  local ok, msg = spaces.close_pane(sp, win)
  if not ok then
    vim.notify("womni: " .. tostring(msg), vim.log.levels.INFO)
    return false
  end
  if sidebar.is_open() then
    sidebar.render()
  end
  return true
end

function M.paste_to_pane(win)
  if win ~= nil then
    if not vim.api.nvim_win_is_valid(win) then
      return false
    end
    pcall(vim.api.nvim_set_current_win, win)
  end
  local cur_win = vim.api.nvim_get_current_win()
  if not vim.api.nvim_win_is_valid(cur_win) then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(cur_win)
  local text = vim.fn.getreg("+")
  if not text or text == "" then
    text = vim.fn.getreg('"')
  end
  if not text or text == "" then
    return false
  end
  if vim.bo[buf].buftype == "terminal" then
    local chan = vim.bo[buf].channel
    if chan and chan > 0 then
      pcall(vim.api.nvim_chan_send, chan, text)
    end
    pcall(vim.cmd, "startinsert")
  else
    pcall(vim.api.nvim_put, vim.split(text, "\n", { plain = true }), "c", true, true)
  end
  return true
end

function M.toggle_right_click_passthrough(buf)
  buf = (buf and vim.api.nvim_buf_is_valid(buf)) and buf or vim.api.nvim_get_current_buf()
  local next_val = not (vim.b[buf].womni_right_click_passthrough == true)
  vim.b[buf].womni_right_click_passthrough = next_val
  if next_val then
    vim.notify("womni: right-clicks sent to pane (toggle back via <M-a> or sidebar)", vim.log.levels.INFO)
  else
    vim.notify("womni: womni pane right-click menu re-enabled", vim.log.levels.INFO)
  end
  return next_val
end

function M.stop_current(session_id)
  local sess = resolve_session(session_id)
  if not sess then
    vim.notify("womni: no active session to stop", vim.log.levels.INFO)
    return false
  end
  local ok, err = terminal.stop_session(sess)
  if not ok then
    vim.notify("womni: " .. tostring(err), vim.log.levels.ERROR)
  end
  return ok
end

function M.forget_stopped(session_id)
  local sess = resolve_session(session_id)
  if not sess then
    vim.notify("womni: no stopped session selected", vim.log.levels.INFO)
    return false
  end
  local ok, err = terminal.forget_session(sess)
  if not ok then
    vim.notify("womni: " .. tostring(err), vim.log.levels.WARN)
  end
  return ok
end

function M.rename_space(space_id, new_name)
  local sp = resolve_space(space_id)
  if not sp then
    vim.notify("womni: no space selected", vim.log.levels.INFO)
    return false
  end
  local function apply(val)
    if val == nil then
      return false
    end
    local trimmed = vim.trim(val)
    if trimmed == "" then
      return false
    end
    local dup = store.get_space_by_name(trimmed)
    if dup and dup.id ~= sp.id then
      vim.notify("womni: Space already exists: " .. trimmed, vim.log.levels.WARN)
      return false
    end
    sp.name = trimmed
    local ok_save, save_err = store.save()
    if not ok_save then
      vim.notify("womni: failed to save renamed Space: " .. tostring(save_err), vim.log.levels.ERROR)
    end
    store.notify()
    return true
  end
  if new_name ~= nil then
    return apply(new_name)
  end
  vim.ui.input({ prompt = "Space name: ", default = sp.name or "" }, apply)
  return true
end

function M.set_space_dir(space_id, new_dir)
  local sp = resolve_space(space_id)
  if not sp then
    vim.notify("womni: no space selected", vim.log.levels.INFO)
    return false
  end
  local function apply(val, pick_opts)
    if type(val) ~= "string" then
      return false
    end
    local raw_dir = (pick_opts and pick_opts.from_picker) and val or vim.trim(val)
    if raw_dir == "" then
      return false
    end
    local clean_dir = util.normalize_dir(raw_dir)
    if not util.dir_exists(clean_dir) then
      vim.notify("womni: directory does not exist: " .. clean_dir, vim.log.levels.ERROR)
      return false
    end
    sp.dir = clean_dir
    if sp.tabpage and vim.api.nvim_tabpage_is_valid(sp.tabpage) then
      spaces.set_tab_tcd(sp.tabpage, clean_dir)
    end
    local ok_save, save_err = store.save()
    if not ok_save then
      vim.notify("womni: failed to save Space directory: " .. tostring(save_err), vim.log.levels.ERROR)
    end
    store.notify()
    return true
  end
  if new_dir ~= nil then
    return apply(new_dir)
  end
  pick_directory({
    prompt = "Space directory (" .. sp.name .. ")",
    default_dir = sp.dir or vim.fn.getcwd(),
    input_prompt = "Space directory: ",
  }, apply)
  return true
end

function M.delete_space(space_id, opts)
  opts = opts or {}
  local sp = resolve_space(space_id)
  if not sp then
    vim.notify("womni: no space selected", vim.log.levels.INFO)
    return false
  end

  local function inspect_sessions()
    local sessions = store.sessions_in_space(sp.id)
    local live_count = 0
    local stopped_count = 0
    local blocked = false
    local blocked_reason = nil
    for _, sess in ipairs(sessions) do
      if sess.status == "stopped" then
        stopped_count = stopped_count + 1
      else
        live_count = live_count + 1
        local ok_own, own_err = terminal.verify_live_ownership(sess)
        if not ok_own then
          blocked = true
          blocked_reason = blocked_reason or own_err
        end
      end
    end
    return sessions, live_count, stopped_count, blocked, blocked_reason
  end

  local _, live_count, stopped_count, blocked, blocked_reason = inspect_sessions()
  if blocked then
    vim.notify(
      string.format("womni: cannot delete Space '%s': %s", sp.name, tostring(blocked_reason or "contains session(s) attached elsewhere or with uncertain ownership")),
      vim.log.levels.WARN
    )
    return false
  end

  local function do_delete()
    if not store.get_space(sp.id) then
      return false
    end
    local sessions, _, _, still_blocked, still_reason = inspect_sessions()
    if still_blocked then
      vim.notify(
        string.format("womni: cannot delete Space '%s': %s", sp.name, tostring(still_reason or "contains session(s) attached elsewhere or with uncertain ownership")),
        vim.log.levels.WARN
      )
      return false
    end

    local stopped_names = {}
    for _, sess in ipairs(sessions) do
      if sess.status ~= "stopped" then
        local ok, err = terminal.stop_session(sess)
        if not ok then
          store.save()
          local detail = ""
          if #stopped_names > 0 then
            detail = " (already stopped: " .. table.concat(stopped_names, ", ") .. ")"
          end
          vim.notify(
            string.format(
              "womni: failed to stop session in Space '%s': %s%s; Space and saved rows retained",
              sp.name,
              tostring(err),
              detail
            ),
            vim.log.levels.ERROR
          )
          return false
        end
        table.insert(stopped_names, sess.label or sess.provider or sess.id)
      end
    end

    local saved_sessions = {}
    local saved_layout = vim.deepcopy(sp.layout)
    local placeholders_to_delete = {}
    for _, sess in ipairs(sessions) do
      table.insert(saved_sessions, sess)
      if sess.placeholder_bufnr and vim.api.nvim_buf_is_valid(sess.placeholder_bufnr) then
        table.insert(placeholders_to_delete, sess.placeholder_bufnr)
      end
      providers.on_session_stopped(sess)
      spaces.remove_session_from_layout(sp, sess.id)
      store.remove_session(sess.id)
    end

    local sp_name = sp.name
    local sp_idx = nil
    for i, candidate in ipairs(store.state.spaces) do
      if candidate.id == sp.id then
        sp_idx = i
        break
      end
    end
    local prev_active = store.state.active_space_id
    store.remove_space(sp.id)
    local ok_save, save_err = store.save()
    if not ok_save then
      -- Restore Space and sessions cleanly in memory without closing its tabpage
      sp.layout = saved_layout
      if sp_idx and sp_idx <= #store.state.spaces + 1 then
        table.insert(store.state.spaces, sp_idx, sp)
      else
        table.insert(store.state.spaces, sp)
      end
      store.state.active_space_id = prev_active
      for _, s_restore in ipairs(saved_sessions) do
        if not store.get_session(s_restore.id) then
          store.state.sessions[s_restore.id] = s_restore
        end
      end
      store.notify()
      vim.notify("womni: failed to commit Space deletion for '" .. sp_name .. "': " .. tostring(save_err), vim.log.levels.ERROR)
      return false
    end

    for _, pbuf in ipairs(placeholders_to_delete) do
      if vim.api.nvim_buf_is_valid(pbuf) then
        pcall(vim.api.nvim_buf_delete, pbuf, { force = true })
      end
    end

    local origin = status.get_triage_origin()
    if origin and origin.space_id == sp.id then
      status.clear_triage()
    end

    local cur_tab = vim.api.nvim_get_current_tabpage()
    local deleting_active = (sp.tabpage ~= nil and sp.tabpage == cur_tab)
      or (prev_active == sp.id and (not sp.tabpage or not vim.api.nvim_tabpage_is_valid(sp.tabpage)))

    local next_sp = nil
    if deleting_active then
      for _, candidate in ipairs(store.state.spaces) do
        if candidate.id ~= sp.id then
          next_sp = candidate
          break
        end
      end
      if next_sp and (not next_sp.tabpage or not vim.api.nvim_tabpage_is_valid(next_sp.tabpage)) and #vim.api.nvim_list_tabpages() == 1 then
        spaces.ensure_tabpage(next_sp)
      end
    end

    spaces.close_space_tabpage(sp, {
      with_closing_guard = sidebar.with_closing_guard,
      switch_to_space_id = next_sp and next_sp.id or nil,
    })

    if deleting_active and next_sp then
      spaces.switch_space(next_sp.id)
      if sidebar.is_open() then
        sidebar.sync_tab(vim.api.nvim_get_current_tabpage())
      end
    elseif not deleting_active then
      -- Restore active_space_id to current tab's Space if it was somehow changed by remove_space
      local cur_sp = store.get_space_by_tabpage(vim.api.nvim_get_current_tabpage())
      if cur_sp then
        store.state.active_space_id = cur_sp.id
      elseif prev_active and prev_active ~= sp.id and store.get_space(prev_active) then
        store.state.active_space_id = prev_active
      end
      if sidebar.is_open() then
        sidebar.sync_tab(vim.api.nvim_get_current_tabpage())
      end
    end

    store.notify()
    if sidebar.is_open() then
      sidebar.render()
    end
    vim.notify("womni: deleted Space '" .. sp_name .. "'", vim.log.levels.INFO)
    return true
  end

  if opts.force then
    return do_delete()
  end

  local prompt
  if live_count > 0 or stopped_count > 0 then
    prompt = string.format(
      "Delete Space '%s' (%d running will be stopped, %d stopped)? [y/N]: ",
      sp.name,
      live_count,
      stopped_count
    )
  else
    prompt = string.format("Delete empty Space '%s'? [y/N]: ", sp.name)
  end

  vim.ui.input({ prompt = prompt }, function(answer)
    if not answer then
      return
    end
    local lowered = vim.trim(answer):lower()
    if lowered == "y" or lowered == "yes" then
      do_delete()
    end
  end)
  return true
end

function M.rename_session(session_id, label)
  local sess = resolve_session(session_id)
  if not sess then
    vim.notify("womni: no session selected", vim.log.levels.INFO)
    return false
  end
  local function apply(new_label)
    if new_label == nil then
      return
    end
    sess.label = (new_label ~= "") and new_label or nil
    sess.updated_at = util.now()
    local ok_save, save_err = store.save()
    if not ok_save then
      vim.notify("womni: failed to save session label: " .. tostring(save_err), vim.log.levels.ERROR)
    end
    store.notify()
  end
  if label ~= nil then
    apply(label)
    return true
  end
  vim.ui.input({ prompt = "Session label: ", default = sess.label or "" }, apply)
  return true
end

function M.toggle_sidebar()
  local was_open = sidebar.is_open()
  sidebar.toggle()
  if not was_open and sidebar.is_open() then
    ensure_audit_and_poll()
  end
end

function M.focus_sidebar()
  if in_terminal_mode() then
    return run_out_of_terminal(function()
      M.focus_sidebar()
    end)
  end
  ensure_audit_and_poll()
  spaces.ensure_inline_splash()
  sidebar.open({ focus = true })
end

function M.open_splash()
  if in_terminal_mode() then
    return run_out_of_terminal(function()
      M.open_splash()
    end)
  end
  local _, buf = splash.open_popup()
  return buf
end

function M.toggle_view()
  sidebar.toggle_view()
end

function M.toggle_compact()
  if not sidebar.is_open() then
    store.state.sidebar_compact = true
    store.save()
    ensure_audit_and_poll()
    sidebar.open()
    return
  end
  sidebar.toggle_compact()
end

function M.open_review(opts)
  if in_terminal_mode() then
    return run_out_of_terminal(function()
      M.open_review(opts)
    end)
  end
  return review.open(opts)
end

local STATUS_PRIORITY = {
  needs_you = 1,
  done = 2,
  working = 3,
  idle = 4,
  initial = 5,
  unknown = 6,
  stopped = 7,
}

function M.goto_picker()
  if in_terminal_mode() then
    return run_out_of_terminal(function()
      M.goto_picker()
    end)
  end
  local sessions = store.all_sessions()
  table.sort(sessions, function(a, b)
    local pa = STATUS_PRIORITY[a.status or "unknown"] or 6
    local pb = STATUS_PRIORITY[b.status or "unknown"] or 6
    if pa ~= pb then
      return pa < pb
    end
    local ta = a.needs_you_since or a.done_since or a.updated_at or a.created_at or 0
    local tb = b.needs_you_since or b.done_since or b.updated_at or b.created_at or 0
    if ta ~= tb then
      return ta < tb
    end
    return a.id < b.id
  end)

  local items = {}
  for _, sess in ipairs(sessions) do
    local sp = store.get_space(sess.space_id)
    local sp_name = sp and sp.name or "?"
    local pmeta = providers.provider_meta(providers.effective_provider(sess))
    local title = sess.label or sess.term_title or pmeta.label
    local st = tostring(sess.status or "unknown")
    local suffix = (sess.needs_you_reason and sess.needs_you_reason ~= "" and sess.status == "needs_you")
      and (" — " .. sess.needs_you_reason)
      or ""
    table.insert(items, {
      kind = "session",
      id = sess.id,
      status = st,
      label = string.format("[%s] %s %s · %s%s", st, pmeta.icon, sp_name, title, suffix),
    })
  end

  for _, sp in ipairs(store.state.spaces) do
    local badge = git.format_badge(git.get_status(sp.dir))
    local btxt = (badge ~= "") and (" " .. badge) or ""
    local prefix = sp.is_worktree and "  └ " or ""
    table.insert(items, {
      kind = "space",
      id = sp.id,
      label = string.format("[space] %s%s%s · %s", prefix, sp.name, btxt, util.short_dir(sp.dir)),
    })
  end

  if #items == 0 then
    vim.notify("womni: no Spaces or sessions yet", vim.log.levels.INFO)
    return false
  end

  vim.ui.select(items, {
    prompt = "Womni Goto:",
    format_item = function(item) return item.label end,
  }, function(choice)
    if not choice then
      return
    end
    if choice.kind == "session" then
      M.open_session(choice.id)
    elseif choice.kind == "space" then
      M.select_space(choice.id)
    end
  end)
  return true
end

local function unique_worktree_space_name(repo_name, branch)
  local base = branch:gsub("/", "-")
  if not store.get_space_by_name(base) then
    return base
  end
  local qualified = repo_name .. "/" .. base
  if not store.get_space_by_name(qualified) then
    return qualified
  end
  local n = 2
  while store.get_space_by_name(qualified .. "-" .. tostring(n)) do
    n = n + 1
  end
  return qualified .. "-" .. tostring(n)
end

function M.new_worktree(space_id, branch_override)
  if in_terminal_mode() then
    return run_out_of_terminal(function()
      M.new_worktree(space_id, branch_override)
    end)
  end
  local sp = resolve_space(space_id)
  if not sp then
    vim.notify("womni: no active Space", vim.log.levels.INFO)
    return nil, "no active Space"
  end
  local parent_id = sp.is_worktree and sp.parent_space_id or sp.id

  local function create(branch)
    if not branch or vim.trim(branch) == "" then
      return nil, "cancelled"
    end
    local clean_branch = vim.trim(branch)
    local wt_path, err = git.create_worktree(sp.dir, clean_branch, config.get().worktree_dir)
    if not wt_path then
      vim.notify("womni: " .. tostring(err), vim.log.levels.ERROR)
      return nil, err
    end
    local sp_name = unique_worktree_space_name(git.repo_name(sp.dir), clean_branch)
    local new_sp, serr = spaces.create_space(sp_name, wt_path, {
      parent_space_id = parent_id,
      is_worktree = true,
    })
    if not new_sp then
      return nil, serr
    end
    spaces.switch_space(new_sp.id)
    git.refresh_async(wt_path, { force = true }, function()
      if sidebar.is_open() then
        sidebar.render()
      end
    end)
    vim.notify("womni: opened worktree '" .. new_sp.name .. "'", vim.log.levels.INFO)
    return new_sp, nil
  end

  if branch_override ~= nil then
    return create(branch_override)
  end
  vim.ui.input({ prompt = "Worktree branch: " }, function(input)
    if input and vim.trim(input) ~= "" then
      create(input)
    end
  end)
  return nil, nil
end

function M.open_worktree(space_id)
  local sp = resolve_space(space_id)
  if not sp then
    vim.notify("womni: no active Space", vim.log.levels.INFO)
    return false
  end
  local list, err = git.list_worktrees(sp.dir)
  if not list then
    vim.notify("womni: " .. tostring(err), vim.log.levels.WARN)
    return false
  end
  local canon_cur = git.canonical_dir(sp.dir)
  local items = {}
  for idx, wt in ipairs(list) do
    local canon_wt = git.canonical_dir(wt.path)
    if not wt.bare and canon_wt ~= canon_cur then
      local label = wt.branch or vim.fs.basename(wt.path)
      local existing = nil
      for _, cand in ipairs(store.state.spaces) do
        if git.canonical_dir(cand.dir) == canon_wt then
          existing = cand
          break
        end
      end
      table.insert(items, {
        path = wt.path,
        is_main = (idx == 1),
        branch = wt.branch or vim.fs.basename(wt.path),
        existing_id = existing and existing.id or nil,
        label = string.format("%s · %s%s", label, util.short_dir(wt.path), existing and " (open)" or ""),
      })
    end
  end
  if #items == 0 then
    vim.notify("womni: no other worktrees found for this repo", vim.log.levels.INFO)
    return false
  end
  local parent_id = sp.is_worktree and sp.parent_space_id or sp.id
  vim.ui.select(items, {
    prompt = "Open worktree:",
    format_item = function(item) return item.label end,
  }, function(choice)
    if not choice then
      return
    end
    if choice.existing_id then
      M.select_space(choice.existing_id)
      return
    end
    local sp_name = unique_worktree_space_name(git.repo_name(sp.dir), choice.branch)
    local new_sp = spaces.create_space(sp_name, choice.path, {
      parent_space_id = (not choice.is_main) and parent_id or nil,
      is_worktree = not choice.is_main,
    })
    if new_sp then
      spaces.switch_space(new_sp.id)
      git.refresh_async(choice.path, { force = true }, function()
        if sidebar.is_open() then
          sidebar.render()
        end
      end)
    end
  end)
  return true
end

function M.delete_worktree_checkout(space_id, opts)
  opts = opts or {}
  local sp = resolve_space(space_id)
  if not sp or not sp.is_worktree then
    vim.notify("womni: selected Space is not a worktree checkout", vim.log.levels.WARN)
    return false
  end
  local sp_id = sp.id
  local wt_dir = sp.dir
  local wt_name = sp.name
  local canon_wt = git.canonical_dir(wt_dir)
  local parent = sp.parent_space_id and store.get_space(sp.parent_space_id) or nil
  local repo_dir = parent and parent.dir or nil
  if not repo_dir then
    local list = git.list_worktrees(wt_dir)
    if list then
      for _, wt in ipairs(list) do
        if git.canonical_dir(wt.path) ~= canon_wt then
          repo_dir = wt.path
          break
        end
      end
    end
  end
  if not repo_dir then
    vim.notify("womni: could not locate parent git repository for worktree", vim.log.levels.ERROR)
    return false
  end

  local function check_and_stop_sessions(cur_sp)
    local sessions = store.sessions_in_space(cur_sp.id)
    for _, sess in ipairs(sessions) do
      if sess.status ~= "stopped" then
        local ok_own, own_err = terminal.verify_live_ownership(sess)
        if not ok_own then
          vim.notify("womni: cannot delete worktree '" .. wt_name .. "': " .. tostring(own_err), vim.log.levels.WARN)
          return false
        end
      end
    end
    for _, sess in ipairs(sessions) do
      if sess.status ~= "stopped" then
        local ok_s, serr = terminal.stop_session(sess)
        if not ok_s then
          vim.notify("womni: failed to stop session in worktree '" .. wt_name .. "': " .. tostring(serr), vim.log.levels.ERROR)
          return false
        end
      end
    end
    return true
  end

  local function perform()
    local cur_sp = store.get_space(sp_id)
    if not cur_sp then
      return false
    end
    if not check_and_stop_sessions(cur_sp) then
      return false
    end
    local ok_rm, rm_err, needs_force = git.remove_worktree(repo_dir, wt_dir, { force = opts.force_git == true })
    if not ok_rm then
      if needs_force and not opts.force_git then
        vim.ui.input({
          prompt = string.format("Worktree '%s' has modified/untracked files. Force remove? [y/N]: ", wt_name),
        }, function(ans)
          if ans and (vim.trim(ans):lower() == "y" or vim.trim(ans):lower() == "yes") then
            local live_sp = store.get_space(sp_id)
            if not live_sp then
              return
            end
            if not check_and_stop_sessions(live_sp) then
              return
            end
            local ok_f, ferr = git.remove_worktree(repo_dir, wt_dir, { force = true })
            if not ok_f then
              vim.notify("womni: failed to remove worktree: " .. tostring(ferr), vim.log.levels.ERROR)
              return
            end
            if M.delete_space(sp_id, { force = true }) then
              vim.notify("womni: deleted worktree checkout '" .. wt_name .. "' (branch kept)", vim.log.levels.INFO)
            end
          end
        end)
        return false
      end
      vim.notify("womni: failed to remove worktree: " .. tostring(rm_err), vim.log.levels.ERROR)
      return false
    end
    local ok_del = M.delete_space(sp_id, { force = true })
    if ok_del then
      vim.notify("womni: deleted worktree checkout '" .. wt_name .. "' (branch kept)", vim.log.levels.INFO)
    end
    return ok_del
  end

  if opts.force then
    return perform()
  end
  vim.ui.input({
    prompt = string.format("Delete worktree checkout '%s' (%s)? Branch will be kept. [y/N]: ", wt_name, util.short_dir(wt_dir)),
  }, function(ans)
    if ans and (vim.trim(ans):lower() == "y" or vim.trim(ans):lower() == "yes") then
      perform()
    end
  end)
  return true
end

function M.scrollback(session_id)
  if in_terminal_mode() then
    local resolved = resolve_session(session_id)
    local resolved_id = resolved and resolved.id or session_id
    return run_out_of_terminal(function()
      M.scrollback(resolved_id)
    end)
  end
  local sess = resolve_session(session_id)
  local buf, err = terminal.open_scrollback(sess)
  if not buf and err then
    vim.notify("womni: " .. tostring(err), vim.log.levels.WARN)
  end
  return buf, err
end

function M.setup_hooks(opts)
  local res = hooks.setup_all(opts)
  warned_hook_providers = {}
  local has_err = false
  local msgs = {}
  for name, r in pairs(res) do
    if r.ok then
      table.insert(msgs, name .. ": ok")
    else
      has_err = true
      table.insert(msgs, name .. ": " .. tostring(r.err))
    end
  end
  table.sort(msgs)
  splash.invalidate_hooks_cache()
  splash.render_all()
  vim.notify("womni hooks: " .. table.concat(msgs, ", "), has_err and vim.log.levels.WARN or vim.log.levels.INFO)
  return res
end

function M.session_preview(sess)
  if not sess then
    return ""
  end
  local sp = store.get_space(sess.space_id)
  local sp_name = sp and sp.name or "?"
  local pmeta = providers.provider_meta(providers.effective_provider(sess))
  local detail = sess.needs_you_reason or sess.label or sess.term_title or ""
  if detail ~= "" then
    return string.format("%s · %s (%s)", sp_name, pmeta.label, detail)
  end
  return string.format("%s · %s", sp_name, pmeta.label)
end

return M
