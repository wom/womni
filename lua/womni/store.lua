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
    sidebar_view = opts.default_view or "spaces",
    sidebar_width = opts.sidebar_width or 36,
    sidebar_compact = false,
    collapsed_groups = {},
    unmatched_collapsed = false,
    agents_section_collapsed = false,
    audit_stale = false,
    audit_error = nil,
    audit_done = false,
    last_audit_ts = nil,
  }
end

M.state = empty_state()
local baseline = nil
local loaded_path = nil
local state_unreadable = false
local load_error = nil

local function is_json_object(tbl)
  return type(tbl) == "table" and not (vim.islist(tbl) and #tbl > 0)
end

function M.is_unreadable()
  return state_unreadable
end

function M.load_error()
  return load_error
end

function M.is_dirty()
  if baseline == nil then
    local cur = M.serialize()
    return #cur.spaces > 0 or next(cur.sessions) ~= nil or cur.active_space_id ~= nil
  end
  return not vim.deep_equal(M.serialize(), baseline)
end

function M.reset()
  M.state = empty_state()
  baseline = nil
  loaded_path = nil
  state_unreadable = false
  load_error = nil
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
    parent_space_id = space.parent_space_id,
    is_worktree = space.is_worktree == true or nil,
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
    active_provider = sess.active_provider,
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
    copilot_events_offset = type(sess.copilot_events_offset) == "number" and sess.copilot_events_offset or nil,
    pending_requests = type(sess.pending_requests) == "table" and next(sess.pending_requests) ~= nil and vim.deepcopy(sess.pending_requests) or nil,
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
    sidebar_compact = M.state.sidebar_compact == true,
    collapsed_groups = M.state.collapsed_groups,
    unmatched_collapsed = M.state.unmatched_collapsed == true,
    agents_section_collapsed = M.state.agents_section_collapsed == true,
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
    local ok, err, code = vim.uv.fs_symlink(pid, lock_path)
    if ok then
      return true, nil
    end
    local is_exists = (code == "EEXIST") or (type(err) == "string" and err:find("EEXIST", 1, true) ~= nil)
    if not is_exists then
      return false, "could not acquire state lock: " .. lock_path .. " (" .. tostring(err) .. ")"
    end
    local owner = vim.uv.fs_readlink(lock_path)
    local owner_pid = tonumber(owner)
    if owner_pid then
      local _, _, kcode = vim.uv.kill(owner_pid, 0)
      if kcode == "ESRCH" and vim.uv.fs_readlink(lock_path) == owner then
        pcall(vim.uv.fs_unlink, lock_path)
      end
    end
    vim.uv.sleep(5)
  end
  return false, "could not acquire state lock: " .. lock_path
end

function M.save(path, opts)
  opts = opts or {}
  if state_unreadable and not opts.force then
    return false, "refusing to overwrite unreadable state file: " .. tostring(load_error)
  end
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
    local disk = nil
    if util.file_exists(target) then
      local parsed, rerr = util.read_json(target)
      if not is_json_object(parsed)
        or (parsed.spaces ~= nil and type(parsed.spaces) ~= "table")
        or (parsed.sessions ~= nil and type(parsed.sessions) ~= "table")
      then
        if not opts.force then
          return false, "refusing to overwrite unreadable state file: " .. tostring(rerr or "invalid store JSON")
        end
        disk = nil
      else
        disk = parsed
      end
    end
    local merged = cur_ser
    if type(disk) == "table" then
      local base = baseline or { spaces = {}, sessions = {}, collapsed_groups = {} }
      -- 3-way merge spaces
      local disk_spaces = index_spaces_by_id(disk.spaces)
      local base_spaces = index_spaces_by_id(base.spaces)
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
        elseif dsp == nil and bsp ~= nil then
          -- deleted remotely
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
      local out_space_ids = {}
      for _, id in ipairs(order) do
        if merged_space_map[id] then
          table.insert(out_spaces, merged_space_map[id])
          out_space_ids[id] = true
        end
      end

      -- 3-way merge sessions
      local disk_sessions = type(disk.sessions) == "table" and disk.sessions or {}
      local base_sessions = type(base.sessions) == "table" and base.sessions or {}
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
        if ds == nil and bs ~= nil then
          -- deleted remotely (keep only if this instance started a new run)
          if cs.run_id ~= bs.run_id then
            out_sessions[id] = vim.deepcopy(cs)
          end
        elseif ds ~= nil and bs ~= nil and ds.run_id ~= bs.run_id and cs.run_id == bs.run_id then
          -- another instance superseded the run_id; keep disk run
          out_sessions[id] = vim.deepcopy(ds)
        elseif ds ~= nil then
          out_sessions[id] = merge_fields(ds, bs, cs)
        else
          out_sessions[id] = vim.deepcopy(cs)
        end
      end

      -- Referential integrity under lock: ensure every surviving session has an existing Space
      for _, sess in pairs(out_sessions) do
        local sid = sess.space_id
        if sid and not out_space_ids[sid] then
          local restored = cur_spaces[sid] or disk_spaces[sid] or base_spaces[sid]
          if restored then
            restored = vim.deepcopy(restored)
          else
            local cwd = sess.cwd or vim.fn.getcwd()
            restored = {
              id = sid,
              name = vim.fs.basename(cwd),
              dir = cwd,
              collapsed = false,
              created_at = sess.created_at or util.now(),
            }
          end
          table.insert(out_spaces, restored)
          out_space_ids[sid] = true
        end
      end

      local active_id
      if baseline ~= nil and not vim.deep_equal(cur_ser.active_space_id, base.active_space_id) then
        active_id = cur_ser.active_space_id
      elseif disk.active_space_id ~= nil then
        active_id = disk.active_space_id
      else
        active_id = cur_ser.active_space_id
      end
      if active_id and not out_space_ids[active_id] then
        active_id = out_spaces[1] and out_spaces[1].id or nil
      end

      local next_unmatched_collapsed
      if baseline ~= nil and cur_ser.unmatched_collapsed ~= base.unmatched_collapsed then
        next_unmatched_collapsed = cur_ser.unmatched_collapsed == true
      else
        next_unmatched_collapsed = disk.unmatched_collapsed == true
      end

      local next_agents_section_collapsed
      if baseline ~= nil and cur_ser.agents_section_collapsed ~= base.agents_section_collapsed then
        next_agents_section_collapsed = cur_ser.agents_section_collapsed == true
      else
        next_agents_section_collapsed = disk.agents_section_collapsed == true
      end

      local next_sidebar_compact
      if baseline ~= nil and cur_ser.sidebar_compact ~= base.sidebar_compact then
        next_sidebar_compact = cur_ser.sidebar_compact == true
      else
        next_sidebar_compact = disk.sidebar_compact == true
      end

      merged = {
        version = SCHEMA_VERSION,
        spaces = out_spaces,
        sessions = out_sessions,
        active_space_id = active_id,
        sidebar_view = (baseline ~= nil and not vim.deep_equal(cur_ser.sidebar_view, base.sidebar_view))
          and cur_ser.sidebar_view or (disk.sidebar_view or cur_ser.sidebar_view),
        sidebar_width = (baseline ~= nil and not vim.deep_equal(cur_ser.sidebar_width, base.sidebar_width))
          and cur_ser.sidebar_width or (disk.sidebar_width or cur_ser.sidebar_width),
        sidebar_compact = next_sidebar_compact,
        collapsed_groups = merge_fields(disk.collapsed_groups, base.collapsed_groups, cur_ser.collapsed_groups),
        unmatched_collapsed = next_unmatched_collapsed,
        agents_section_collapsed = next_agents_section_collapsed,
      }
    end
    local ok, err = util.atomic_write_json(target, merged)
    if ok then
      -- Only advance baseline for what this instance actually holds in memory;
      -- external entries merged onto disk will be adopted on the next refresh().
      baseline = vim.deepcopy(cur_ser)
      loaded_path = target
      state_unreadable = false
      load_error = nil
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
  if not is_json_object(disk)
    or (disk.spaces ~= nil and type(disk.spaces) ~= "table")
    or (disk.sessions ~= nil and type(disk.sessions) ~= "table")
  then
    state_unreadable = true
    load_error = tostring(err or "invalid store JSON")
    return false, load_error
  end
  state_unreadable = false
  load_error = nil
  if baseline == nil then
    if #M.state.spaces == 0 and next(M.state.sessions) == nil then
      return M.load(target)
    end
    return true, nil
  end
  local cur_ser = M.serialize()
  local changed = false
  local next_baseline = vim.deepcopy(disk)
  local retained_deleted_spaces = {}
  local retained_deleted_sessions = {}

  -- Merge new/updated spaces from disk into live state in-place
  local base_spaces = index_spaces_by_id(baseline.spaces)
  local disk_spaces = index_spaces_by_id(disk.spaces)
  for _, dsp in ipairs(disk.spaces or {}) do
    if type(dsp) == "table" and dsp.id then
      local local_sp = M.get_space(dsp.id)
      local bsp = base_spaces[dsp.id]
      if not local_sp and not bsp then
        table.insert(M.state.spaces, {
          id = dsp.id,
          name = dsp.name or dsp.id,
          dir = dsp.dir or vim.fn.getcwd(),
          layout = dsp.layout,
          last_focused = dsp.last_focused,
          parent_space_id = dsp.parent_space_id,
          is_worktree = dsp.is_worktree == true,
          collapsed = dsp.collapsed == true,
          created_at = dsp.created_at or util.now(),
          tabpage = nil,
          last_win = nil,
        })
        changed = true
      elseif local_sp and bsp then
        for _, field in ipairs({ "name", "dir", "layout", "last_focused", "parent_space_id", "is_worktree", "collapsed" }) do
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
    if bsp and not disk_spaces[sp.id] then
      if vim.deep_equal(serialize_space(sp), bsp) then
        table.remove(M.state.spaces, i)
        if M.state.active_space_id == sp.id then
          M.state.active_space_id = M.state.spaces[1] and M.state.spaces[1].id or nil
        end
        changed = true
      else
        retained_deleted_spaces[sp.id] = vim.deepcopy(bsp)
      end
    end
  end

  -- Merge new/updated sessions from disk into live state in-place
  local base_sessions = type(baseline.sessions) == "table" and baseline.sessions or {}
  local disk_sessions = type(disk.sessions) == "table" and disk.sessions or {}
  for id, ds in pairs(disk_sessions) do
    if type(ds) == "table" then
      local ls = M.state.sessions[id]
      local bs = base_sessions[id]
      if not ls and not bs then
        M.state.sessions[id] = {
          id = ds.id or id,
          run_id = ds.run_id,
          space_id = ds.space_id,
          provider = ds.provider or "shell",
          active_provider = ds.active_provider,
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
          copilot_events_offset = type(ds.copilot_events_offset) == "number" and ds.copilot_events_offset or nil,
          pending_requests = type(ds.pending_requests) == "table" and vim.deepcopy(ds.pending_requests) or nil,
        }
        changed = true
      elseif ls and bs then
        if ds.run_id ~= bs.run_id and ls.run_id == bs.run_id then
          -- Superseded run: adopt run metadata together and detach stale runtime handles
          for k, _ in pairs(bs) do
            if ds[k] == nil then
              ls[k] = nil
            end
          end
          for k, v in pairs(ds) do
            ls[k] = vim.deepcopy(v)
          end
          ls.bufnr = nil
          ls.job_id = nil
          ls.attached_elsewhere = false
          ls.uncertain_owner = false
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
          -- Clear fields removed on disk when unchanged locally
          for k, bv in pairs(bs) do
            if ds[k] == nil and vim.deep_equal(cs[k], bv) then
              ls[k] = nil
              changed = true
            end
          end
        end
      end
    end
  end
  for id, bs in pairs(base_sessions) do
    local ls = M.state.sessions[id]
    if ls and not disk_sessions[id] then
      if vim.deep_equal(serialize_session(ls), bs) then
        M.state.sessions[id] = nil
        changed = true
      else
        retained_deleted_sessions[id] = vim.deepcopy(bs)
      end
    end
  end

  -- Merge top-level UI/selection fields when unchanged locally
  if vim.deep_equal(cur_ser.sidebar_view, baseline.sidebar_view) and not vim.deep_equal(disk.sidebar_view, baseline.sidebar_view) and disk.sidebar_view ~= nil then
    M.state.sidebar_view = disk.sidebar_view
    changed = true
  end
  if vim.deep_equal(cur_ser.sidebar_width, baseline.sidebar_width) and not vim.deep_equal(disk.sidebar_width, baseline.sidebar_width) and disk.sidebar_width ~= nil then
    M.state.sidebar_width = disk.sidebar_width
    changed = true
  end
  if cur_ser.sidebar_compact == (baseline.sidebar_compact == true) and (disk.sidebar_compact == true) ~= (baseline.sidebar_compact == true) then
    M.state.sidebar_compact = disk.sidebar_compact == true
    changed = true
  end
  if cur_ser.unmatched_collapsed == (baseline.unmatched_collapsed == true) and (disk.unmatched_collapsed == true) ~= (baseline.unmatched_collapsed == true) then
    M.state.unmatched_collapsed = disk.unmatched_collapsed == true
    changed = true
  end
  if cur_ser.agents_section_collapsed == (baseline.agents_section_collapsed == true) and (disk.agents_section_collapsed == true) ~= (baseline.agents_section_collapsed == true) then
    M.state.agents_section_collapsed = disk.agents_section_collapsed == true
    changed = true
  end
  if cur_ser.active_space_id == baseline.active_space_id and disk.active_space_id ~= baseline.active_space_id then
    if disk.active_space_id == nil or M.get_space(disk.active_space_id) then
      M.state.active_space_id = disk.active_space_id
      changed = true
    end
  end
  if type(disk.collapsed_groups) == "table" then
    local base_cg = type(baseline.collapsed_groups) == "table" and baseline.collapsed_groups or {}
    local cur_cg = type(cur_ser.collapsed_groups) == "table" and cur_ser.collapsed_groups or {}
    M.state.collapsed_groups = M.state.collapsed_groups or {}
    for k, dv in pairs(disk.collapsed_groups) do
      if vim.deep_equal(cur_cg[k], base_cg[k]) and not vim.deep_equal(dv, base_cg[k]) then
        M.state.collapsed_groups[k] = vim.deepcopy(dv)
        changed = true
      end
    end
    for k, bv in pairs(base_cg) do
      if disk.collapsed_groups[k] == nil and vim.deep_equal(cur_cg[k], bv) then
        M.state.collapsed_groups[k] = nil
        changed = true
      end
    end
  end

  if next(retained_deleted_spaces) ~= nil then
    next_baseline.spaces = type(next_baseline.spaces) == "table" and next_baseline.spaces or {}
    for _, bsp in pairs(retained_deleted_spaces) do
      table.insert(next_baseline.spaces, bsp)
    end
  end
  if next(retained_deleted_sessions) ~= nil then
    next_baseline.sessions = type(next_baseline.sessions) == "table" and next_baseline.sessions or {}
    for id, bs in pairs(retained_deleted_sessions) do
      next_baseline.sessions[id] = bs
    end
  end
  baseline = next_baseline
  loaded_path = target
  if changed then
    M.notify()
  end
  return true, nil
end

function M.load(path)
  local target = path or config.store_path()
  local stat, stat_err, stat_code = vim.uv.fs_stat(target)
  if not stat then
    if stat_code == "ENOENT" or (type(stat_err) == "string" and stat_err:find("ENOENT", 1, true)) then
      if loaded_path ~= nil and loaded_path ~= target then
        M.state = empty_state()
        baseline = nil
      end
      loaded_path = target
      state_unreadable = false
      load_error = nil
      return false, stat_err
    end
    state_unreadable = true
    load_error = tostring(stat_err or "stat failed")
    return false, load_error
  end
  local data, err = util.read_json(target)
  if not data then
    state_unreadable = true
    load_error = tostring(err or "json decode failed")
    return false, load_error
  end
  if not is_json_object(data) then
    state_unreadable = true
    load_error = "invalid store data"
    return false, load_error
  end
  loaded_path = target
  state_unreadable = false
  load_error = nil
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
          parent_space_id = sp.parent_space_id,
          is_worktree = sp.is_worktree == true,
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
          active_provider = sess.active_provider,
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
          copilot_events_offset = type(sess.copilot_events_offset) == "number" and sess.copilot_events_offset or nil,
          pending_requests = type(sess.pending_requests) == "table" and vim.deepcopy(sess.pending_requests) or nil,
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
  if type(data.sidebar_compact) == "boolean" then
    fresh.sidebar_compact = data.sidebar_compact
  end
  if type(data.collapsed_groups) == "table" then
    fresh.collapsed_groups = data.collapsed_groups
  end
  if type(data.unmatched_collapsed) == "boolean" then
    fresh.unmatched_collapsed = data.unmatched_collapsed
  end
  if type(data.agents_section_collapsed) == "boolean" then
    fresh.agents_section_collapsed = data.agents_section_collapsed
  end
  fresh.active_space_id = data.active_space_id
  M.state = fresh
  state_unreadable = false
  load_error = nil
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
    parent_space_id = space.parent_space_id,
    is_worktree = space.is_worktree == true,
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
    active_provider = sess.active_provider,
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
    copilot_events_offset = sess.copilot_events_offset,
    pending_requests = sess.pending_requests,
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
