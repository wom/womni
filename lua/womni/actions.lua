local hooks = require("womni.hooks")
local providers = require("womni.providers")
local review = require("womni.review")
local sidebar = require("womni.sidebar")
local spaces = require("womni.spaces")
local status = require("womni.status")
local store = require("womni.store")
local terminal = require("womni.terminal")
local util = require("womni.util")

local M = {}

local function jump_to_agent(target, opts)
  opts = opts or {}
  if not target then
    return nil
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
  if target_win and vim.api.nvim_win_is_valid(target_win) then
    vim.api.nvim_set_current_win(target_win)
    if origin.bufnr and vim.api.nvim_buf_is_valid(origin.bufnr) then
      local cur_buf = vim.api.nvim_win_get_buf(target_win)
      if cur_buf ~= origin.bufnr and vim.bo[cur_buf].filetype == "womni_placeholder" then
        vim.api.nvim_win_set_buf(target_win, origin.bufnr)
      end
    end
  end
  if origin.is_terminal and origin.was_insert then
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

function M.new_space(name, dir)
  if name and name ~= "" then
    return spaces.create_space(name, dir or vim.fn.getcwd())
  end
  vim.ui.input({ prompt = "Space name: " }, function(input_name)
    if not input_name or input_name == "" then
      return
    end
    vim.ui.input({ prompt = "Directory: ", default = dir or vim.fn.getcwd(), completion = "dir" }, function(input_dir)
      if not input_dir or input_dir == "" then
        return
      end
      spaces.create_space(input_name, input_dir)
    end)
  end)
end

function M.start_provider(provider, cwd)
  local sp = store.get_active_space()
  if not sp then
    sp = spaces.create_space(vim.fs.basename(cwd or vim.fn.getcwd()), cwd or vim.fn.getcwd())
  end
  local sess, err = terminal.start_session({
    space = sp,
    provider = provider,
    cwd = cwd,
  })
  if not sess and err then
    vim.notify("womni: " .. tostring(err), vim.log.levels.ERROR)
  end
  return sess, err
end

function M.open_session(session_id)
  local sess = store.get_session(session_id)
  if not sess then
    return false
  end
  local ok, err = terminal.open_session(sess)
  if not ok and err then
    vim.notify("womni: " .. tostring(err), vim.log.levels.WARN)
  end
  return ok
end

function M.stop_current(session_id)
  local sess = session_id and store.get_session(session_id)
    or store.get_session_by_bufnr(vim.api.nvim_get_current_buf())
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
  local sess = session_id and store.get_session(session_id)
    or store.get_session_by_bufnr(vim.api.nvim_get_current_buf())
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
  local sp = (space_id and store.get_space(space_id)) or store.get_active_space()
  if not sp then
    vim.notify("womni: no space selected", vim.log.levels.INFO)
    return false
  end
  local function apply(val)
    if val == nil then
      return
    end
    local trimmed = vim.trim(val)
    if trimmed == "" then
      return
    end
    sp.name = trimmed
    store.save()
    store.notify()
  end
  if new_name ~= nil then
    apply(new_name)
    return true
  end
  vim.ui.input({ prompt = "Space name: ", default = sp.name or "" }, apply)
  return true
end

function M.set_space_dir(space_id, new_dir)
  local sp = (space_id and store.get_space(space_id)) or store.get_active_space()
  if not sp then
    vim.notify("womni: no space selected", vim.log.levels.INFO)
    return false
  end
  local function apply(val)
    if val == nil or vim.trim(val) == "" then
      return false
    end
    local clean_dir = util.normalize_dir(vim.trim(val))
    if not util.dir_exists(clean_dir) then
      vim.notify("womni: directory does not exist: " .. clean_dir, vim.log.levels.ERROR)
      return false
    end
    sp.dir = clean_dir
    if sp.tabpage and vim.api.nvim_tabpage_is_valid(sp.tabpage) then
      spaces.set_tab_tcd(sp.tabpage, clean_dir)
    end
    store.save()
    store.notify()
    return true
  end
  if new_dir ~= nil then
    return apply(new_dir)
  end
  vim.ui.input({ prompt = "Space directory: ", default = sp.dir or vim.fn.getcwd(), completion = "dir" }, apply)
  return true
end

function M.delete_space(space_id, opts)
  opts = opts or {}
  local sp = (space_id and store.get_space(space_id)) or store.get_active_space()
  if not sp then
    vim.notify("womni: no space selected", vim.log.levels.INFO)
    return false
  end

  local function inspect_sessions()
    local sessions = store.sessions_in_space(sp.id)
    local live_count = 0
    local stopped_count = 0
    local blocked = false
    for _, sess in ipairs(sessions) do
      if sess.status == "stopped" then
        stopped_count = stopped_count + 1
      else
        live_count = live_count + 1
        if sess.attached_elsewhere or sess.uncertain_owner then
          blocked = true
        end
      end
    end
    return sessions, live_count, stopped_count, blocked
  end

  local _, live_count, stopped_count, blocked = inspect_sessions()
  if blocked then
    vim.notify(
      string.format("womni: cannot delete Space '%s': contains session(s) attached elsewhere or with uncertain ownership", sp.name),
      vim.log.levels.WARN
    )
    return false
  end

  local function do_delete()
    local sessions, _, _, still_blocked = inspect_sessions()
    if still_blocked then
      vim.notify(
        string.format("womni: cannot delete Space '%s': contains session(s) attached elsewhere or with uncertain ownership", sp.name),
        vim.log.levels.WARN
      )
      return false
    end

    for _, sess in ipairs(sessions) do
      if sess.status ~= "stopped" then
        local ok, err = terminal.stop_session(sess)
        if not ok then
          vim.notify("womni: failed to stop session in Space '" .. sp.name .. "': " .. tostring(err), vim.log.levels.ERROR)
          return false
        end
      end
    end

    for _, sess in ipairs(sessions) do
      terminal.forget_session(sess)
    end

    local origin = status.get_triage_origin()
    if origin and origin.space_id == sp.id then
      status.clear_triage()
    end

    local next_sp = nil
    for _, candidate in ipairs(store.state.spaces) do
      if candidate.id ~= sp.id then
        next_sp = candidate
        break
      end
    end

    local sp_name = sp.name
    store.remove_space(sp.id)
    spaces.close_space_tabpage(sp, {
      with_closing_guard = sidebar.with_closing_guard,
      switch_to_space_id = next_sp and next_sp.id or nil,
    })

    if next_sp then
      spaces.switch_space(next_sp.id)
      if sidebar.is_open() then
        sidebar.sync_tab(vim.api.nvim_get_current_tabpage())
      end
    end

    store.save()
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
  local sess = session_id and store.get_session(session_id)
    or store.get_session_by_bufnr(vim.api.nvim_get_current_buf())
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
    store.save()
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
  sidebar.toggle()
end

function M.focus_sidebar()
  local first_audit = not store.state.audit_done
  local audit_res = nil
  if first_audit then
    audit_res = review.audit()
    if store.state.active_space_id and store.get_space(store.state.active_space_id) then
      spaces.switch_space(store.state.active_space_id)
    end
  end
  sidebar.open({ focus = true })
  review.start_poll_timer()
  if first_audit and audit_res and audit_res.entries and #audit_res.entries > 0 then
    review.open({ skip_audit = true })
  end
end

function M.toggle_view()
  sidebar.toggle_view()
end

function M.open_review(opts)
  return review.open(opts)
end

function M.scrollback()
  local buf, err = terminal.open_scrollback()
  if not buf and err then
    vim.notify("womni: " .. tostring(err), vim.log.levels.WARN)
  end
  return buf, err
end

function M.setup_hooks(opts)
  local res = hooks.setup_all(opts)
  local msgs = {}
  for name, r in pairs(res) do
    if r.ok then
      table.insert(msgs, name .. ": ok")
    else
      table.insert(msgs, name .. ": " .. tostring(r.err))
    end
  end
  table.sort(msgs)
  vim.notify("womni hooks: " .. table.concat(msgs, ", "), vim.log.levels.INFO)
  return res
end

function M.session_preview(sess)
  if not sess then
    return ""
  end
  local sp = store.get_space(sess.space_id)
  local sp_name = sp and sp.name or "?"
  local pmeta = providers.provider_meta(sess.provider)
  local detail = sess.needs_you_reason or sess.label or sess.term_title or ""
  if detail ~= "" then
    return string.format("%s · %s (%s)", sp_name, pmeta.label, detail)
  end
  return string.format("%s · %s", sp_name, pmeta.label)
end

return M
