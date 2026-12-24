local config = require("womni.config")
local util = require("womni.util")

local M = {}

local SCHEMA_VERSION = 1

local listeners = {}

local function empty_state()
  local opts = config.get()
  return {
    version = SCHEMA_VERSION,
    spaces = {},
    sessions = {},
    unmatched = {},
    active_space_id = nil,
    sidebar_view = opts.default_view or "agents",
    sidebar_width = opts.sidebar_width or 36,
    collapsed_groups = {},
    unmatched_collapsed = false,
    audit_stale = false,
    audit_error = nil,
    audit_done = false,
    last_audit_ts = nil,
  }
end

M.state = empty_state()
local baseline = nil

function M.reset()
  M.state = empty_state()
  baseline = nil
  M.notify()
end

function M.on_change(cb)
  if type(cb) == "function" then
    table.insert(listeners, cb)
  end
end

function M.clear_listeners()
  listeners = {}
end

function M.notify()
  for _, cb in ipairs(listeners) do
    pcall(cb, M.state)
  end
end

local function serialize_space(space)
  return {
    id = space.id,
    name = space.name,
    dir = space.dir,
    layout = space.layout,
    last_focused = space.last_focused,
    collapsed = space.collapsed == true,
    created_at = space.created_at,
  }
end

local function serialize_session(sess)
  return {
    id = sess.id,
    run_id = sess.run_id,
    space_id = sess.space_id,
    provider = sess.provider,
    custom_cmd = sess.custom_cmd,
    label = sess.label,
    term_title = sess.term_title,
    cwd = sess.cwd,
    native_id = sess.native_id,
    tmux_session = sess.tmux_session,
    status = sess.status,
    needs_you_since = sess.needs_you_since,
    needs_you_reason = sess.needs_you_reason,
    needs_you_source = sess.needs_you_source,
    pre_title_status = sess.pre_title_status,
    working_since = sess.working_since,
    done_since = sess.done_since,
    last_exit_code = sess.last_exit_code,
    last_error = sess.last_error,
    created_at = sess.created_at,
    updated_at = sess.updated_at,
    last_turn_id = sess.last_turn_id,
    active_request_id = sess.active_request_id,
    journal_offset = tonumber(sess.journal_offset) or 0,
  }
end

function M.serialize()
  local spaces = {}
  for _, sp in ipairs(M.state.spaces) do
    table.insert(spaces, serialize_space(sp))
  end
  local sessions = {}
  for id, sess in pairs(M.state.sessions) do
    sessions[id] = serialize_session(sess)
  end
  return {
    version = SCHEMA_VERSION,
    spaces = spaces,
    sessions = sessions,
    active_space_id = M.state.active_space_id,
    sidebar_view = M.state.sidebar_view,
    sidebar_width = M.state.sidebar_width,
    collapsed_groups = M.state.collapsed_groups,
    unmatched_collapsed = M.state.unmatched_collapsed == true,
  }
end

local function index_spaces_by_id(list)
  local map = {}
  for _, sp in ipairs(list or {}) do
    if type(sp) == "table" and sp.id then
      map[sp.id] = sp
    end
  end
  return map
end

local function merge_fields(disk_rec, base_rec, cur_rec)
  local out = vim.deepcopy(disk_rec or {})
  for k, bv in pairs(base_rec or {}) do
    if cur_rec[k] == nil then
      out[k] = nil
    elseif not vim.deep_equal(cur_rec[k], bv) then
      out[k] = vim.deepcopy(cur_rec[k])
    end
  end
  for k, cv in pairs(cur_rec or {}) do
    if base_rec == nil or not vim.deep_equal(cv, base_rec[k]) then
      out[k] = vim.deepcopy(cv)
    end
  end
  return out
end

local function acquire_lock(lock_path)
  local pid = tostring(vim.uv.os_getpid())
  for _ = 1, 20 do
    local ok = vim.uv.fs_symlink(pid, lock_path)
    if ok then
      return true, nil
    end
    local owner = vim.uv.fs_readlink(lock_path)
    local owner_pid = tonumber(owner)
    if owner_pid then
      local _, _, code = vim.uv.kill(owner_pid, 0)
      if code == "ESRCH" and vim.uv.fs_readlink(lock_path) == owner then
        pcall(vim.uv.fs_unlink, lock_path)
      end
    end
    vim.uv.sleep(5)
  end
  return false, "could not acquire state lock: " .. lock_path
end

function M.save(path)
  local target = path or config.store_path()
  local cur_ser = M.serialize()
  local parent = vim.fs.dirname(target)
  local ok_dir, dir_err = util.ensure_dir(parent)
  if not ok_dir then
    return false, dir_err
  end

  local lock_path = target .. ".lock"
  local locked, lock_err = acquire_lock(lock_path)
  if not locked then
    return false, lock_err
  end

  local ok_all, write_ok, write_err = pcall(function()
    local disk = util.read_json(target)
    local merged = cur_ser
    if type(disk) == "table" and baseline ~= nil then
      -- 3-way merge spaces
      local disk_spaces = index_spaces_by_id(disk.spaces)
      local base_spaces = index_spaces_by_id(baseline.spaces)
      local cur_spaces = index_spaces_by_id(cur_ser.spaces)
      local merged_space_map = {}
      local order = {}
      local seen_sp = {}
      for _, sp in ipairs(disk.spaces or {}) do
        if sp.id and not seen_sp[sp.id] then
          seen_sp[sp.id] = true
          table.insert(order, sp.id)
        end
      end
      for _, sp in ipairs(cur_ser.spaces or {}) do
        if sp.id and not seen_sp[sp.id] then
          seen_sp[sp.id] = true
          table.insert(order, sp.id)
        end
      end
      for _, id in ipairs(order) do
        local dsp = disk_spaces[id]
        local bsp = base_spaces[id]
        local csp = cur_spaces[id]
        if csp == nil and bsp ~= nil then
          -- deleted locally
          merged_space_map[id] = nil
        elseif csp ~= nil and dsp ~= nil then
          merged_space_map[id] = merge_fields(dsp, bsp, csp)
        elseif csp ~= nil then
          merged_space_map[id] = vim.deepcopy(csp)
        elseif dsp ~= nil and bsp == nil then
          -- added by another instance
          merged_space_map[id] = vim.deepcopy(dsp)
        end
      end
      local out_spaces = {}
      for _, id in ipairs(order) do
        if merged_space_map[id] then
          table.insert(out_spaces, merged_space_map[id])
        end
      end

      -- 3-way merge sessions
      local disk_sessions = type(disk.sessions) == "table" and disk.sessions or {}
      local base_sessions = type(baseline.sessions) == "table" and baseline.sessions or {}
      local cur_sessions = cur_ser.sessions or {}
      local out_sessions = {}
      for id, ds in pairs(disk_sessions) do
        if cur_sessions[id] == nil and base_sessions[id] ~= nil then
          -- deleted locally (unless another instance started a new run)
          if ds.run_id ~= base_sessions[id].run_id then
            out_sessions[id] = vim.deepcopy(ds)
          end
        elseif cur_sessions[id] == nil then
          out_sessions[id] = vim.deepcopy(ds)
        end
      end
      for id, cs in pairs(cur_sessions) do
        local ds = disk_sessions[id]
        local bs = base_sessions[id]
        if ds ~= nil and bs ~= nil and ds.run_id ~= bs.run_id and cs.run_id == bs.run_id then
          -- another instance superseded the run_id; keep disk run
          out_sessions[id] = vim.deepcopy(ds)
        elseif ds ~= nil then
          out_sessions[id] = merge_fields(ds, bs, cs)
        else
          out_sessions[id] = vim.deepcopy(cs)
        end
      end

      merged = {
        version = SCHEMA_VERSION,
        spaces = out_spaces,
        sessions = out_sessions,
        active_space_id = not vim.deep_equal(cur_ser.active_space_id, baseline.active_space_id)
          and cur_ser.active_space_id or disk.active_space_id,
        sidebar_view = not vim.deep_equal(cur_ser.sidebar_view, baseline.sidebar_view)
          and cur_ser.sidebar_view or disk.sidebar_view,
        sidebar_width = not vim.deep_equal(cur_ser.sidebar_width, baseline.sidebar_width)
          and cur_ser.sidebar_width or disk.sidebar_width,
        collapsed_groups = merge_fields(disk.collapsed_groups, baseline.collapsed_groups, cur_ser.collapsed_groups),
        unmatched_collapsed = (cur_ser.unmatched_collapsed ~= baseline.unmatched_collapsed)
          and cur_ser.unmatched_collapsed or (disk.unmatched_collapsed == true),
      }
    end
    local ok, err = util.atomic_write_json(target, merged)
    if ok then
      -- Only advance baseline for what this instance actually holds in memory;
      -- external entries merged onto disk will be adopted on the next refresh().
      baseline = vim.deepcopy(cur_ser)
    end
    return ok, err
  end)

  pcall(vim.uv.fs_unlink, lock_path)

  if not ok_all then
    return false, tostring(write_ok)
  end
  if not write_ok then
    return false, write_err
  end
  return true, nil
end

function M.refresh(path)
  local target = path or config.store_path()
  if not util.file_exists(target) then
    return true, nil
  end
  local disk, err = util.read_json(target)
  if type(disk) ~= "table" then
    return false, err or "invalid store JSON"
  end
  if baseline == nil then
    return M.load(target)
  end
  local cur_ser = M.serialize()
  local changed = false

  -- Merge new/updated spaces from disk into live state in-place
  local base_spaces = index_spaces_by_id(baseline.spaces)
  local disk_spaces = index_spaces_by_id(disk.spaces)
  for _, dsp in ipairs(disk.spaces or {}) do
    if dsp.id then
      local local_sp = M.get_space(dsp.id)
      local bsp = base_spaces[dsp.id]
      if not local_sp and not bsp then
        table.insert(M.state.spaces, {
          id = dsp.id,
          name = dsp.name or dsp.id,
          dir = dsp.dir or vim.fn.getcwd(),
          layout = dsp.layout,
          last_focused = dsp.last_focused,
          collapsed = dsp.collapsed == true,
          created_at = dsp.created_at or util.now(),
          tabpage = nil,
          last_win = nil,
        })
        changed = true
      elseif local_sp and bsp then
        for _, field in ipairs({ "name", "dir", "collapsed" }) do
          if vim.deep_equal(local_sp[field], bsp[field]) and not vim.deep_equal(dsp[field], bsp[field]) then
            local_sp[field] = vim.deepcopy(dsp[field])
            changed = true
          end
        end
      end
    end
  end
  for i = #M.state.spaces, 1, -1 do
    local sp = M.state.spaces[i]
    local bsp = base_spaces[sp.id]
    if bsp and not disk_spaces[sp.id] and vim.deep_equal(serialize_space(sp), bsp) then
      table.remove(M.state.spaces, i)
      changed = true
    end
  end

  -- Merge new/updated sessions from disk into live state in-place
  local base_sessions = type(baseline.sessions) == "table" and baseline.sessions or {}
  local disk_sessions = type(disk.sessions) == "table" and disk.sessions or {}
  for id, ds in pairs(disk_sessions) do
    local ls = M.state.sessions[id]
    local bs = base_sessions[id]
    if not ls and not bs then
      M.state.sessions[id] = {
        id = ds.id or id,
        run_id = ds.run_id,
        space_id = ds.space_id,
        provider = ds.provider or "shell",
        custom_cmd = ds.custom_cmd,
        label = ds.label,
        term_title = ds.term_title,
        cwd = ds.cwd or vim.fn.getcwd(),
        native_id = ds.native_id,
        tmux_session = ds.tmux_session or ("womni-" .. (ds.id or id)),
        status = ds.status or "stopped",
        needs_you_since = ds.needs_you_since,
        needs_you_reason = ds.needs_you_reason,
        needs_you_source = ds.needs_you_source,
        pre_title_status = ds.pre_title_status,
        working_since = ds.working_since,
        done_since = ds.done_since,
        last_exit_code = ds.last_exit_code,
        last_error = ds.last_error,
        created_at = ds.created_at or util.now(),
        updated_at = ds.updated_at or util.now(),
        last_turn_id = ds.last_turn_id,
        active_request_id = ds.active_request_id,
        bufnr = nil,
        job_id = nil,
        placeholder_bufnr = nil,
        attached_elsewhere = false,
        uncertain_owner = false,
        seen_event_ids = {},
        journal_offset = tonumber(ds.journal_offset) or 0,
      }
      changed = true
    elseif ls and bs then
      if ds.run_id ~= bs.run_id and ls.run_id == bs.run_id then
        -- Superseded run: adopt run metadata together
        for k, v in pairs(ds) do
          ls[k] = vim.deepcopy(v)
        end
        ls.seen_event_ids = {}
        ls.journal_offset = tonumber(ds.journal_offset) or 0
        changed = true
      else
        local cs = cur_ser.sessions[id] or {}
        for k, dv in pairs(ds) do
          if vim.deep_equal(cs[k], bs[k]) and not vim.deep_equal(dv, bs[k]) then
            ls[k] = vim.deepcopy(dv)
            changed = true
          end
        end
      end
    end
  end
  for id, bs in pairs(base_sessions) do
    local ls = M.state.sessions[id]
    if ls and not disk_sessions[id] and vim.deep_equal(serialize_session(ls), bs) then
      M.state.sessions[id] = nil
      changed = true
    end
  end

  baseline = vim.deepcopy(disk)
  if changed then
    M.notify()
  end
  return true, nil
end

function M.load(path)
  local target = path or config.store_path()
  local data, err = util.read_json(target)
  if not data then
    return false, err
  end
  if type(data) ~= "table" then
    return false, "invalid store data"
  end
  local fresh = empty_state()
  fresh.version = data.version or SCHEMA_VERSION
  if type(data.spaces) == "table" then
    for _, sp in ipairs(data.spaces) do
      if type(sp) == "table" and sp.id then
        table.insert(fresh.spaces, {
          id = sp.id,
          name = sp.name or sp.id,
          dir = sp.dir or vim.fn.getcwd(),
          layout = sp.layout,
          last_focused = sp.last_focused,
          collapsed = sp.collapsed == true,
          created_at = sp.created_at or util.now(),
          tabpage = nil,
          last_win = nil,
        })
      end
    end
  end
  if type(data.sessions) == "table" then
    for id, sess in pairs(data.sessions) do
      if type(sess) == "table" then
        local sid = sess.id or id
        fresh.sessions[sid] = {
          id = sid,
          run_id = sess.run_id,
          space_id = sess.space_id,
          provider = sess.provider or "shell",
          custom_cmd = sess.custom_cmd,
          label = sess.label,
          term_title = sess.term_title,
          cwd = sess.cwd or vim.fn.getcwd(),
          native_id = sess.native_id,
          tmux_session = sess.tmux_session or ("womni-" .. sid),
          status = sess.status or "stopped",
          needs_you_since = sess.needs_you_since,
          needs_you_reason = sess.needs_you_reason,
          needs_you_source = sess.needs_you_source,
          pre_title_status = sess.pre_title_status,
          working_since = sess.working_since,
          done_since = sess.done_since,
          last_exit_code = sess.last_exit_code,
          last_error = sess.last_error,
          created_at = sess.created_at or util.now(),
          updated_at = sess.updated_at or util.now(),
          last_turn_id = sess.last_turn_id,
          active_request_id = sess.active_request_id,
          -- runtime-only fields
          bufnr = nil,
          job_id = nil,
          placeholder_bufnr = nil,
          attached_elsewhere = false,
          uncertain_owner = false,
          seen_event_ids = {},
          journal_offset = tonumber(sess.journal_offset) or 0,
        }
      end
    end
  end
  if type(data.sidebar_view) == "string" and (data.sidebar_view == "agents" or data.sidebar_view == "spaces") then
    fresh.sidebar_view = data.sidebar_view
  end
  if type(data.sidebar_width) == "number" and data.sidebar_width >= 16 then
    fresh.sidebar_width = data.sidebar_width
  end
  if type(data.collapsed_groups) == "table" then
    fresh.collapsed_groups = data.collapsed_groups
  end
  if type(data.unmatched_collapsed) == "boolean" then
    fresh.unmatched_collapsed = data.unmatched_collapsed
  end
  fresh.active_space_id = data.active_space_id
  M.state = fresh
  baseline = vim.deepcopy(M.serialize())
  M.notify()
  return true, nil
end

function M.add_space(space)
  local sp = {
    id = space.id or util.new_id("sp"),
    name = space.name,
    dir = util.normalize_dir(space.dir),
    layout = space.layout,
    last_focused = space.last_focused,
    collapsed = space.collapsed == true,
    created_at = space.created_at or util.now(),
    tabpage = space.tabpage,
    last_win = space.last_win,
  }
  table.insert(M.state.spaces, sp)
  if not M.state.active_space_id then
    M.state.active_space_id = sp.id
  end
  M.notify()
  return sp
end

function M.get_space(space_id)
  if not space_id then
    return nil
  end
  for _, sp in ipairs(M.state.spaces) do
    if sp.id == space_id then
      return sp
    end
  end
  return nil
end

function M.get_space_by_name(name)
  if not name then
    return nil
  end
  for _, sp in ipairs(M.state.spaces) do
    if sp.name == name then
      return sp
    end
  end
  return nil
end

function M.get_space_by_tabpage(tabpage)
  if not tabpage then
    return nil
  end
  for _, sp in ipairs(M.state.spaces) do
    if sp.tabpage == tabpage then
      return sp
    end
  end
  return nil
end

function M.remove_space(space_id)
  if not space_id then
    return nil
  end
  for i, sp in ipairs(M.state.spaces) do
    if sp.id == space_id then
      table.remove(M.state.spaces, i)
      if M.state.active_space_id == space_id then
        M.state.active_space_id = M.state.spaces[1] and M.state.spaces[1].id or nil
      end
      M.notify()
      return sp
    end
  end
  return nil
end

function M.get_active_space()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local by_tab = M.get_space_by_tabpage(cur_tab)
  if by_tab then
    return by_tab
  end
  return M.get_space(M.state.active_space_id)
end

function M.add_session(sess)
  local sid = sess.id or util.new_id("s")
  local record = {
    id = sid,
    run_id = sess.run_id or util.new_id("r"),
    space_id = sess.space_id,
    provider = sess.provider or "shell",
    custom_cmd = sess.custom_cmd,
    label = sess.label,
    term_title = sess.term_title,
    cwd = util.normalize_dir(sess.cwd),
    native_id = sess.native_id,
    tmux_session = sess.tmux_session or ("womni-" .. sid),
    status = sess.status or (sess.provider == "shell" and "idle" or "unknown"),
    needs_you_since = sess.needs_you_since,
    needs_you_reason = sess.needs_you_reason,
    needs_you_source = sess.needs_you_source,
    pre_title_status = sess.pre_title_status,
    working_since = sess.working_since,
    done_since = sess.done_since,
    last_exit_code = sess.last_exit_code,
    last_error = sess.last_error,
    created_at = sess.created_at or util.now(),
    updated_at = sess.updated_at or util.now(),
    last_turn_id = sess.last_turn_id,
    active_request_id = sess.active_request_id,
    bufnr = sess.bufnr,
    job_id = sess.job_id,
    placeholder_bufnr = sess.placeholder_bufnr,
    attached_elsewhere = sess.attached_elsewhere == true,
    uncertain_owner = sess.uncertain_owner == true,
    seen_event_ids = sess.seen_event_ids or {},
    journal_offset = sess.journal_offset or 0,
  }
  M.state.sessions[sid] = record
  M.notify()
  return record
end

function M.get_session(session_id)
  if not session_id then
    return nil
  end
  return M.state.sessions[session_id]
end

function M.remove_session(session_id)
  local removed = M.state.sessions[session_id]
  M.state.sessions[session_id] = nil
  if removed then
    M.notify()
  end
  return removed
end

function M.get_session_by_run_id(run_id)
  if not run_id or run_id == "" then
    return nil
  end
  for _, sess in pairs(M.state.sessions) do
    if sess.run_id == run_id then
      return sess
    end
  end
  return nil
end

function M.get_session_by_bufnr(bufnr)
  if not bufnr then
    return nil
  end
  for _, sess in pairs(M.state.sessions) do
    if sess.bufnr == bufnr or sess.placeholder_bufnr == bufnr then
      return sess
    end
  end
  return nil
end

function M.get_session_by_tmux(tmux_name)
  if not tmux_name or tmux_name == "" then
    return nil
  end
  for _, sess in pairs(M.state.sessions) do
    if sess.tmux_session == tmux_name then
      return sess
    end
  end
  return nil
end

function M.sessions_in_space(space_id)
  local out = {}
  for _, sess in pairs(M.state.sessions) do
    if sess.space_id == space_id then
      table.insert(out, sess)
    end
  end
  table.sort(out, function(a, b)
    if (a.created_at or 0) ~= (b.created_at or 0) then
      return (a.created_at or 0) < (b.created_at or 0)
    end
    return a.id < b.id
  end)
  return out
end

function M.all_sessions()
  local out = {}
  for _, sess in pairs(M.state.sessions) do
    table.insert(out, sess)
  end
  table.sort(out, function(a, b)
    if (a.created_at or 0) ~= (b.created_at or 0) then
      return (a.created_at or 0) < (b.created_at or 0)
    end
    return a.id < b.id
  end)
  return out
end

return M
