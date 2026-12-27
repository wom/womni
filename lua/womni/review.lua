local config = require("womni.config")
local journal = require("womni.journal")
local providers = require("womni.providers")
local spaces = require("womni.spaces")
local status = require("womni.status")
local store = require("womni.store")
local terminal = require("womni.terminal")
local tmux = require("womni.tmux")
local util = require("womni.util")

local M = {}

local confirm_fn = nil
local space_picker_fn = nil
local current_win = nil
local current_buf = nil
local review_rows = {}
local last_audit_entries = {}
local pending_actions = {} -- "<tmux_name>\0<run_id>" -> action
local stale_notice = nil
local stdin_read = false
local audit_epoch = 0
local poll_timer = nil
local poll_interval_ms = nil
local poll_in_flight = false
local poll_backoff_until = 0

function M.mark_stdin_read()
  stdin_read = true
end

function M.is_stdin_read()
  return stdin_read
end

function M.is_poll_running()
  return poll_timer ~= nil
end

local STATE_LABELS = {
  needs_you = "Needs you",
  working = "Working",
  done = "Done",
  idle = "Idle",
  initial = "Initial",
  unknown = "Unknown",
  stopped = "Stopped",
}

local ACTION_LABELS = {
  reconnect = "Reconnect",
  leave = "Leave running",
  reap = "Reap",
  readonly = "Read-only",
}

function M.set_confirm_fn(fn)
  confirm_fn = fn
end

function M.set_space_picker_fn(fn)
  space_picker_fn = fn
end

local function default_confirm(prompt)
  local choice = vim.fn.confirm(prompt, "&Yes\n&No", 2)
  return choice == 1
end

local function default_space_picker(item, cb)
  local opts = {}
  for _, sp in ipairs(store.state.spaces) do
    table.insert(opts, { kind = "existing", space = sp, label = sp.name .. " (" .. util.short_dir(sp.dir) .. ")" })
  end
  local base_name = vim.fs.basename(item.cwd ~= "" and item.cwd or vim.fn.getcwd())
  table.insert(opts, { kind = "new", name = base_name, dir = item.cwd, label = "+ New space: " .. base_name })
  if #opts == 1 then
    local sp = spaces.create_space(opts[1].name, opts[1].dir)
    cb(sp)
    return
  end
  vim.ui.select(opts, {
    prompt = "Reconnect unmatched session to Space:",
    format_item = function(o) return o.label end,
  }, function(choice)
    if not choice then
      cb(nil)
      return
    end
    if choice.kind == "existing" then
      cb(choice.space)
    else
      local sp = spaces.create_space(choice.name, choice.dir)
      cb(sp)
    end
  end)
end

local function infer_state_from_journal(run_id, provider, pane_title)
  local inferred = (provider == "shell") and "idle" or "unknown"
  local fake_sess = {
    id = "__audit__",
    run_id = run_id,
    provider = provider,
    status = inferred,
    bufnr = nil,
    seen_event_ids = {},
    journal_offset = 0,
  }
  if run_id and run_id ~= "" then
    local path = journal.journal_path(run_id)
    local raw = util.read_file(path)
    if raw and raw ~= "" then
      for _, line in ipairs(vim.split(raw, "\n", { plain = true })) do
        if line ~= "" then
          local ok, ev = pcall(vim.json.decode, line)
          if ok and type(ev) == "table" and ev.run_id == run_id then
            providers.apply_event(fake_sess, ev, { dry_run = true, silent = true })
          end
        end
      end
    end
  end
  if pane_title and pane_title ~= "" then
    providers.apply_title(fake_sess, pane_title, { dry_run = true, silent = true })
  end
  return fake_sess.status
end

function M.should_auto_audit()
  if not config.get().auto_open_on_empty then
    return false
  end
  if stdin_read then
    return false
  end
  if vim.fn.argc() > 0 then
    return false
  end
  local buf = vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(buf)
  if name and name ~= "" then
    return false
  end
  local ft = vim.bo[buf].filetype
  if ft == "gitcommit" or ft == "gitrebase" then
    return false
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, 2, false)
  if #lines > 1 or (#lines == 1 and lines[1] ~= "") then
    return false
  end
  return true
end

local function entry_action_key(entry)
  return tostring(entry.name or "") .. "\0" .. tostring(entry.run_id or "")
end

local render_review

local function reconcile_pending_actions(entries)
  if next(pending_actions) == nil then
    return
  end
  local by_key = {}
  local changed_count = 0
  for _, entry in ipairs(entries) do
    local k = entry_action_key(entry)
    by_key[k] = entry
    local chosen = pending_actions[k]
    if chosen then
      if entry.readonly or (chosen == "reconnect" and entry.pane_dead) then
        pending_actions[k] = nil
        changed_count = changed_count + 1
      else
        entry.action = chosen
      end
    end
  end
  for k, _ in pairs(pending_actions) do
    if not by_key[k] then
      pending_actions[k] = nil
      changed_count = changed_count + 1
    end
  end
  if changed_count > 0 then
    stale_notice = string.format("%d marked session(s) changed or disappeared; please re-select actions.", changed_count)
  end
end
local function snapshot_known_runs()
  local snap = {}
  for _, sess in ipairs(store.all_sessions()) do
    if sess.status ~= "stopped" and sess.run_id then
      snap[sess.id] = sess.run_id
    end
  end
  return snap
end

local function reconcile(live, err, known_runs, clients_map)
  if not live then
    store.state.audit_stale = true
    store.state.audit_error = err or "discovery failed"
    store.state.audit_done = true
    store.notify()
    return nil, err
  end

  store.state.audit_stale = false
  store.state.audit_error = nil
  store.state.audit_done = true
  store.state.last_audit_ts = util.now()

  local matched_session_ids = {}
  local unmatched = {}
  local entries = {}
  local runs_to_prune = {}

  for _, tsess in ipairs(live) do
    local owned = tsess.owner == "1"
    local saved = (tsess.session_id ~= "" and store.get_session(tsess.session_id))
      or store.get_session_by_tmux(tsess.name)
    local is_match = owned and saved ~= nil and saved.status ~= "stopped" and tsess.run_id ~= "" and saved.run_id == tsess.run_id

    if not owned then
      -- Uncertain ownership: always treat as read-only
      local last_state = infer_state_from_journal(tsess.run_id, tsess.provider ~= "" and tsess.provider or "generic", tsess.pane_title)
      local item = {
        kind = "unmatched",
        name = tsess.name,
        session_id = tsess.session_id,
        space_id = tsess.space_id,
        run_id = tsess.run_id,
        provider = tsess.provider ~= "" and tsess.provider or "generic",
        cwd = tsess.cwd,
        pane_title = tsess.pane_title,
        created = tsess.created,
        attached = tsess.attached,
        owner = tsess.owner,
        last_state = last_state,
        uncertain_owner = true,
        readonly = true,
        action = "readonly",
      }
      table.insert(unmatched, item)
      table.insert(entries, item)
    elseif tsess.pane_dead then
      -- Detached or attached crashed pane kept alive by remain-on-exit failed
      if is_match then
        matched_session_ids[saved.id] = true
        local attached = tonumber(tsess.attached) or 0
        local can_kill = (attached == 0)
        local client_name = nil
        if attached == 1 then
          local sole, cname = terminal.is_our_sole_client(saved, tsess.name, attached, clients_map and clients_map[tsess.name] or nil)
          if sole then
            can_kill = true
            client_name = cname
          end
        end
        if can_kill then
          local old_run = saved.run_id
          if old_run then
            journal.replay_run(old_run, { skip_save = true })
          end
          local captured = tmux.capture_pane(tsess.name, { start = "-50" }) or ""
          local trimmed = vim.trim(captured)
          if trimmed == "" then
            trimmed = string.format("exited with status %s", tostring(tsess.pane_dead_status or "?"))
          end
          local killed = tmux.kill_session_guarded({
            name = tsess.name,
            run_id = tsess.run_id or "",
            session_id = tsess.session_id or "",
            space_id = tsess.space_id or "",
            attached = attached,
            client = client_name,
            pane_dead = true,
          })
          if killed then
            terminal.finalize_stopped(saved, {
              exit_code = tsess.pane_dead_status,
              error = trimmed,
              skip_save = true,
              replay = false,
            })
            if old_run then
              table.insert(runs_to_prune, old_run)
            end
          end
        else
          saved.attached_elsewhere = true
        end
      else
        local prov = tsess.provider ~= "" and tsess.provider or "generic"
        local captured = tmux.capture_pane(tsess.name, { start = "-50" }) or ""
        local trimmed = vim.trim(captured)
        local item = {
          kind = "unmatched",
          name = tsess.name,
          session_id = tsess.session_id,
          space_id = tsess.space_id,
          run_id = tsess.run_id,
          provider = prov,
          cwd = tsess.cwd,
          pane_title = (trimmed ~= "") and trimmed or tsess.pane_title,
          created = tsess.created,
          attached = tsess.attached,
          owner = tsess.owner,
          last_state = "stopped",
          pane_dead = true,
          pane_dead_status = tsess.pane_dead_status,
          attached_elsewhere = (tsess.attached or 0) > 0,
          uncertain_owner = false,
          readonly = (tsess.attached or 0) > 0,
          action = ((tsess.attached or 0) > 0) and "readonly" or "leave",
        }
        table.insert(unmatched, item)
        table.insert(entries, item)
      end
    elseif is_match then
      matched_session_ids[saved.id] = true
      local local_attached = saved.bufnr ~= nil and vim.api.nvim_buf_is_valid(saved.bufnr)
      saved.uncertain_owner = false
      local attached_count = tonumber(tsess.attached) or 0
      if attached_count == 0 then
        saved.attached_elsewhere = false
      elseif attached_count == 1 and local_attached then
        saved.attached_elsewhere = not terminal.is_our_sole_client(saved, tsess.name, attached_count, clients_map and clients_map[tsess.name] or nil)
      else
        saved.attached_elsewhere = true
      end
      if tsess.pane_title and tsess.pane_title ~= "" and not util.is_hostname_title(tsess.pane_title) then
        saved.term_title = providers.normalize_title(saved, tsess.pane_title)
        providers.apply_title(saved, tsess.pane_title)
      end
      if saved.run_id then
        journal.replay_run(saved.run_id, { skip_save = true })
      end
      providers.on_session_live(saved, { seek_eof = true })
      if not local_attached then
        local sp = store.get_space(saved.space_id)
        local readonly = saved.attached_elsewhere
        table.insert(entries, {
          kind = "matched",
          name = tsess.name,
          session_id = saved.id,
          space_id = saved.space_id,
          space_name = sp and sp.name or "?",
          run_id = saved.run_id,
          provider = saved.provider,
          cwd = saved.cwd,
          label = saved.label,
          pane_title = tsess.pane_title,
          created = tsess.created,
          attached = tsess.attached,
          owner = tsess.owner,
          last_state = saved.status,
          attached_elsewhere = saved.attached_elsewhere,
          readonly = readonly,
          action = readonly and "readonly" or "reconnect",
        })
      end
    else
      -- Plugin-owned session without a matching saved record
      local prov = tsess.provider ~= "" and tsess.provider or "generic"
      local last_state = infer_state_from_journal(tsess.run_id, prov, tsess.pane_title)
      local readonly = tsess.attached > 0
      local item = {
        kind = "unmatched",
        name = tsess.name,
        session_id = tsess.session_id,
        space_id = tsess.space_id,
        run_id = tsess.run_id,
        provider = prov,
        cwd = tsess.cwd,
        pane_title = tsess.pane_title,
        created = tsess.created,
        attached = tsess.attached,
        attached_list = tsess.attached_list,
        owner = tsess.owner,
        last_state = last_state,
        attached_elsewhere = readonly,
        uncertain_owner = false,
        readonly = readonly,
        action = readonly and "readonly" or "leave",
      }
      table.insert(unmatched, item)
      table.insert(entries, item)
    end
  end

  -- Start journal watcher if any matched live session survived
  if vim.tbl_count(matched_session_ids) > 0 then
    journal.start()
  end

  -- Saved entries with no surviving tmux process after a successful audit -> Stopped
  -- (Only for runs that already existed when discovery began!)
  for _, sess in ipairs(store.all_sessions()) do
    local existed_before_discovery = (known_runs == nil) or (known_runs[sess.id] == sess.run_id)
    if existed_before_discovery and not matched_session_ids[sess.id] and sess.status ~= "stopped" then
      local old_run = sess.run_id
      terminal.finalize_stopped(sess, {
        exit_code = sess.last_exit_code,
        error = sess.last_error,
        skip_save = true,
        replay = true,
      })
      if old_run then
        table.insert(runs_to_prune, old_run)
      end
    end
  end

  store.state.unmatched = unmatched
  if M.is_open() then
    reconcile_pending_actions(entries)
  end
  last_audit_entries = entries
  local should_save = store.is_dirty() or #runs_to_prune > 0
  local saved_ok = true
  if should_save then
    saved_ok = store.save()
  end
  if saved_ok then
    for _, run_id in ipairs(runs_to_prune) do
      journal.prune_run(run_id)
    end
  end
  store.notify()
  if M.is_open() and render_review then
    render_review()
  end

  return {
    entries = entries,
    matched_count = vim.tbl_count(matched_session_ids),
    unmatched_count = #unmatched,
    stale = false,
  }, nil
end

function M.audit(_opts)
  audit_epoch = audit_epoch + 1
  pcall(store.refresh)
  local known_runs = snapshot_known_runs()
  local live, err = tmux.list_sessions()
  return reconcile(live, err, known_runs)
end

local function needs_client_map(live)
  if type(live) ~= "table" then
    return false
  end
  for _, tsess in ipairs(live) do
    if (tonumber(tsess.attached) or 0) == 1 then
      return true
    end
  end
  return false
end

function M.audit_async(cb)
  audit_epoch = audit_epoch + 1
  local my_epoch = audit_epoch
  pcall(store.refresh)
  local known_runs = snapshot_known_runs()
  tmux.list_sessions(function(live, err)
    if my_epoch ~= audit_epoch then
      if cb then cb(nil, "superseded") end
      return
    end
    if needs_client_map(live) then
      tmux.list_all_clients(function(cmap)
        if my_epoch ~= audit_epoch then
          if cb then cb(nil, "superseded") end
          return
        end
        local res, rerr = reconcile(live, err, known_runs, cmap)
        if cb then cb(res, rerr) end
      end)
      return
    end
    local res, rerr = reconcile(live, err, known_runs)
    if cb then cb(res, rerr) end
  end)
end

function M.stop_poll_timer()
  audit_epoch = audit_epoch + 1
  if poll_timer then
    pcall(function()
      poll_timer:stop()
      poll_timer:close()
    end)
    poll_timer = nil
  end
  poll_interval_ms = nil
  poll_in_flight = false
  poll_backoff_until = 0
end

function M.start_poll_timer()
  local ms = tonumber(config.get().poll_ms) or 0
  if ms <= 0 then
    M.stop_poll_timer()
    return false
  end
  if poll_timer and poll_interval_ms == ms then
    return true
  end
  if poll_timer then
    M.stop_poll_timer()
  end
  local handle = vim.uv.new_timer()
  if not handle then
    return false
  end
  poll_timer = handle
  poll_interval_ms = ms
  handle:start(ms, ms, vim.schedule_wrap(function()
    if poll_timer ~= handle or poll_in_flight or vim.uv.now() < poll_backoff_until then
      return
    end
    poll_in_flight = true
    local my_epoch = audit_epoch + 1
    audit_epoch = my_epoch
    pcall(store.refresh)
    local known_runs = snapshot_known_runs()
    tmux.list_sessions(function(live, err)
      if poll_timer ~= handle then
        return
      end
      if my_epoch ~= audit_epoch then
        poll_in_flight = false
        return
      end
      if live then
        poll_backoff_until = 0
      else
        poll_backoff_until = vim.uv.now() + (ms * 4)
      end
      if needs_client_map(live) then
        tmux.list_all_clients(function(cmap)
          if poll_timer ~= handle then
            return
          end
          poll_in_flight = false
          if my_epoch ~= audit_epoch then
            return
          end
          reconcile(live, err, known_runs, cmap)
        end)
        return
      end
      poll_in_flight = false
      reconcile(live, err, known_runs)
    end)
  end))
  return true
end

function M.reconfigure_poll_timer()
  if poll_timer then
    M.start_poll_timer()
  end
end

function M.reset()
  M.stop_poll_timer()
  M.close()
  confirm_fn = nil
  space_picker_fn = nil
  last_audit_entries = {}
  stdin_read = false
end

function M.last_entries()
  return last_audit_entries
end

function M.close()
  if current_win and vim.api.nvim_win_is_valid(current_win) then
    pcall(vim.api.nvim_win_close, current_win, true)
  end
  current_win = nil
  current_buf = nil
  pending_actions = {}
  stale_notice = nil
end

function M.is_open()
  return current_win ~= nil and vim.api.nvim_win_is_valid(current_win)
end

render_review = function()
  if not current_buf or not vim.api.nvim_buf_is_valid(current_buf) then
    return
  end
  local lines = {}
  local header = string.format("Background sessions%s%d", string.rep(" ", 30), #last_audit_entries)
  if store.state.audit_stale then
    header = header .. "  [STALE]"
  end
  table.insert(lines, header)
  if store.state.audit_stale and store.state.audit_error then
    table.insert(lines, "Audit failed: " .. tostring(store.state.audit_error) .. " (showing last known list)")
  end
  if stale_notice then
    table.insert(lines, "Notice: " .. stale_notice)
  end
  table.insert(lines, string.format("%-11s %-22s %-10s %-5s %s", "Space", "Terminal", "Last state", "Age", "Action"))
  review_rows = {}
  if #last_audit_entries == 0 then
    table.insert(lines, "  (No detached background sessions)")
  else
    local now_ts = util.now()
    for _, entry in ipairs(last_audit_entries) do
      local sp_label = entry.kind == "matched" and (entry.space_name or "?") or "Unmatched"
      local pmeta = providers.provider_meta(entry.provider)
      local detail = entry.label or entry.pane_title or util.short_dir(entry.cwd)
      local term_col = (detail and detail ~= "") and (pmeta.label .. " · " .. detail) or pmeta.label
      local state_lbl = STATE_LABELS[entry.last_state or "unknown"] or "Unknown"
      local age = util.format_age(entry.created, now_ts)
      local act_lbl = ACTION_LABELS[entry.action] or entry.action
      if entry.uncertain_owner then
        act_lbl = "Read-only (owner?)"
      elseif entry.attached_elsewhere then
        act_lbl = "Read-only (in use)"
      end
      table.insert(lines, string.format(
        "%-11s %-22s %-10s %-5s %s",
        util.truncate_display(sp_label, 11),
        util.truncate_display(term_col, 22),
        util.truncate_display(state_lbl, 10),
        age,
        act_lbl
      ))
      review_rows[#lines] = entry
    end
  end
  table.insert(lines, "")
  if store.state.audit_stale then
    table.insert(lines, "[R] Retry audit   [Esc] Close")
  else
    table.insert(lines, "[r] Reconnect   [l] Leave running   [x] Reap")
    table.insert(lines, "[Enter] Apply   [R] Retry           [Esc] Decide later")
  end

  local prev_cursor_key = nil
  if current_win and vim.api.nvim_win_is_valid(current_win) then
    local cur_row = vim.api.nvim_win_get_cursor(current_win)[1]
    if review_rows[cur_row] then
      prev_cursor_key = entry_action_key(review_rows[cur_row])
    end
  end

  vim.bo[current_buf].modifiable = true
  vim.api.nvim_buf_set_lines(current_buf, 0, -1, false, lines)
  vim.bo[current_buf].modifiable = false

  if current_win and vim.api.nvim_win_is_valid(current_win) then
    local target_h = math.min(math.max(#lines, 6), math.max(8, vim.o.lines - 6))
    pcall(vim.api.nvim_win_set_height, current_win, target_h)
    if prev_cursor_key then
      for r, entry in pairs(review_rows) do
        if entry_action_key(entry) == prev_cursor_key then
          pcall(vim.api.nvim_win_set_cursor, current_win, { r, 0 })
          break
        end
      end
    end
  end
end

local function reconnect_unmatched(entry, target_space)
  if not target_space then
    return false
  end
  local sid = (entry.session_id and entry.session_id ~= "") and entry.session_id or util.new_id("s")
  if store.get_session(sid) ~= nil then
    sid = util.new_id("s")
  end
  local needs_new_run_id = (not entry.run_id or entry.run_id == "")
  local run_id = needs_new_run_id and util.new_id("r") or entry.run_id
  -- Atomically claim ownership tags on tmux server before mutating local state
  local claimed, claim_err = tmux.claim_session_guarded({
    name = entry.name,
    run_id = entry.run_id or "",
    old_session_id = entry.session_id or "",
    old_space_id = entry.space_id or "",
    new_session_id = sid,
    new_space_id = target_space.id,
    new_run_id = needs_new_run_id and run_id or nil,
  })
  if not claimed then
    vim.notify("womni: cannot reconnect " .. tostring(entry.name) .. ": " .. tostring(claim_err), vim.log.levels.WARN)
    return false
  end
  local sess = store.add_session({
    id = sid,
    run_id = run_id,
    space_id = target_space.id,
    provider = entry.provider,
    cwd = entry.cwd,
    tmux_session = entry.name,
    term_title = nil,
    status = (entry.provider == "shell") and "idle" or "unknown",
  })
  if entry.pane_title and entry.pane_title ~= "" and not util.is_hostname_title(entry.pane_title) then
    sess.term_title = providers.normalize_title(sess, entry.pane_title)
  end
  if entry.last_state and entry.last_state ~= "unknown" then
    status.transition(sess, entry.last_state, { ts = entry.created or util.now(), silent = true })
  end
  if entry.pane_title and entry.pane_title ~= "" and not util.is_hostname_title(entry.pane_title) then
    providers.apply_title(sess, entry.pane_title, { silent = true })
  end
  -- Remove from unmatched list
  local remaining = {}
  for _, u in ipairs(store.state.unmatched) do
    if u.name ~= entry.name then
      table.insert(remaining, u)
    end
  end
  store.state.unmatched = remaining
  store.save()
  if sess.run_id then
    journal.replay_run(sess.run_id, { skip_save = true, silent = true })
  end
  providers.on_session_live(sess, { seek_eof = true })
  local buf, aerr = terminal.attach_session(sess)
  if not buf and aerr then
    vim.notify("womni: failed to attach reconnected session " .. tostring(entry.name) .. ": " .. tostring(aerr), vim.log.levels.WARN)
  end
  store.save()
  store.notify()
  return true
end

function M.reap_targets(targets)
  local to_reap = {}
  for _, t in ipairs(targets) do
    if not t.readonly and not t.uncertain_owner and not t.attached_elsewhere then
      table.insert(to_reap, t)
    end
  end
  if #to_reap == 0 then
    return { reaped = {}, skipped = {} }
  end

  local lines = { "Confirm reap of live session(s):" }
  for _, t in ipairs(to_reap) do
    local pmeta = providers.provider_meta(t.provider)
    local where = t.space_name or ("Unmatched · " .. util.short_dir(t.cwd))
    table.insert(lines, string.format("- %s (%s) [%s]", pmeta.label, where, t.name))
  end
  local confirm = confirm_fn or default_confirm
  if not confirm(table.concat(lines, "\n"), to_reap) then
    return { reaped = {}, skipped = {}, cancelled = true }
  end

  local reaped = {}
  local skipped = {}

  for _, t in ipairs(to_reap) do
    -- Re-verify ownership, run_id, and attachment immediately before stopping each session
    local live, err = tmux.inspect_session(t.name)
    if not live then
      table.insert(skipped, { target = t, reason = err or "inspect failed" })
    elseif not live.exists then
      table.insert(skipped, { target = t, reason = "already exited" })
    elseif live.owner ~= "1" then
      table.insert(skipped, { target = t, reason = "ownership changed" })
    elseif (t.run_id or "") ~= (live.run_id or "") then
      table.insert(skipped, { target = t, reason = "run_id changed" })
    elseif (t.session_id or "") ~= (live.session_id or "") or (t.space_id or "") ~= (live.space_id or "") then
      table.insert(skipped, { target = t, reason = "session identity changed" })
    elseif (live.attached or 0) > 0 then
      table.insert(skipped, { target = t, reason = "attached elsewhere" })
    else
      local ok, kerr = tmux.kill_session_guarded({
        name = t.name,
        run_id = t.run_id or "",
        session_id = t.session_id or "",
        space_id = t.space_id or "",
        attached = live.attached or 0,
        client = live.attached_list,
        pane_dead = live.pane_dead,
      })
      if ok then
        local saved = (t.session_id and t.session_id ~= "") and store.get_session(t.session_id) or nil
        if saved then
          terminal.finalize_stopped(saved, { exit_code = 0, error = nil })
        elseif t.run_id and t.run_id ~= "" then
          journal.prune_run(t.run_id)
        end
        table.insert(reaped, t)
      else
        table.insert(skipped, { target = t, reason = kerr or "kill failed" })
      end
    end
  end

  M.audit()
  return { reaped = reaped, skipped = skipped }
end

function M.apply_actions(entries)
  local list = vim.deepcopy(entries or last_audit_entries)
  local reaps = {}
  local matched_reconnects = {}
  local unmatched_reconnects = {}
  for _, entry in ipairs(list) do
    if entry.action == "reap" and not entry.readonly then
      table.insert(reaps, entry)
    elseif entry.action == "reconnect" and not entry.readonly and not entry.pane_dead then
      if entry.kind == "matched" then
        table.insert(matched_reconnects, entry)
      elseif entry.kind == "unmatched" then
        table.insert(unmatched_reconnects, entry)
      end
    end
  end

  local result = { reaped = {}, skipped = {}, reconnected = {} }
  if #reaps > 0 then
    local r = M.reap_targets(reaps)
    result.reaped = r.reaped
    result.skipped = r.skipped
    result.cancelled = r.cancelled
    if r.cancelled then
      return result
    end
  end

  -- Close Review float before opening/attaching sessions or launching Space picker
  M.close()

  for _, entry in ipairs(matched_reconnects) do
    local sess = store.get_session(entry.session_id)
    if sess then
      local ok_open, open_err = terminal.open_session(sess)
      if ok_open then
        table.insert(result.reconnected, entry)
      else
        table.insert(result.skipped, { target = entry, reason = open_err or "cannot attach" })
        vim.notify("womni: cannot reconnect " .. tostring(entry.name) .. ": " .. tostring(open_err), vim.log.levels.WARN)
      end
    end
  end

  local function finish()
    if not store.state.audit_stale then
      M.audit()
    end
  end

  if #unmatched_reconnects == 0 then
    finish()
    return result
  end

  local picker = space_picker_fn or default_space_picker
  local function process_next(idx)
    if idx > #unmatched_reconnects then
      finish()
      return
    end
    local entry = unmatched_reconnects[idx]
    picker(entry, function(target_sp)
      if target_sp and reconnect_unmatched(entry, target_sp) then
        table.insert(result.reconnected, entry)
      end
      process_next(idx + 1)
    end)
  end

  process_next(1)
  return result
end

function M.set_entry_action(tmux_name, action)
  for _, entry in ipairs(last_audit_entries) do
    if entry.name == tmux_name then
      if entry.readonly or (action == "reconnect" and entry.pane_dead) then
        return false
      end
      entry.action = action
      pending_actions[entry_action_key(entry)] = action
      stale_notice = nil
      render_review()
      return true
    end
  end
  return false
end

function M.open(opts)
  opts = opts or {}
  M.close()
  if not opts.skip_audit then
    M.audit()
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "womni_review"
  current_buf = buf

  render_review()

  local width = math.min(68, math.max(52, vim.o.columns - 6))
  local line_count = vim.api.nvim_buf_line_count(buf)
  local height = math.min(math.max(line_count, 6), math.max(8, vim.o.lines - 6))
  local row = math.max(0, math.floor((vim.o.lines - height) / 2))
  local col = math.max(0, math.floor((vim.o.columns - width) / 2))

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = "rounded",
    title = " Review Sessions ",
    title_pos = "center",
  })
  current_win = win
  vim.wo[win][0].cursorline = true

  -- Pre-select target row if requested
  local initial_row = nil
  if opts.select_tmux then
    for r, entry in pairs(review_rows) do
      if entry.name == opts.select_tmux then
        initial_row = r
        break
      end
    end
  end
  if not initial_row then
    for r = 1, line_count do
      if review_rows[r] then
        initial_row = r
        break
      end
    end
  end
  if initial_row then
    pcall(vim.api.nvim_win_set_cursor, win, { initial_row, 0 })
  end

  local function cur_entry()
    if not current_win or not vim.api.nvim_win_is_valid(current_win) then
      return nil
    end
    local r = vim.api.nvim_win_get_cursor(current_win)[1]
    return review_rows[r]
  end

  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
  end

  map("r", function()
    if store.state.audit_stale then
      return
    end
    local e = cur_entry()
    if e and not e.readonly and not e.pane_dead then
      e.action = "reconnect"
      pending_actions[entry_action_key(e)] = "reconnect"
      stale_notice = nil
      render_review()
    end
  end, "Mark Reconnect")

  map("l", function()
    if store.state.audit_stale then
      return
    end
    local e = cur_entry()
    if e and not e.readonly then
      e.action = "leave"
      pending_actions[entry_action_key(e)] = "leave"
      stale_notice = nil
      render_review()
    end
  end, "Mark Leave running")

  map("x", function()
    if store.state.audit_stale then
      return
    end
    local e = cur_entry()
    if e and not e.readonly then
      e.action = "reap"
      pending_actions[entry_action_key(e)] = "reap"
      stale_notice = nil
      render_review()
    end
  end, "Mark Reap")

  map("R", function()
    M.audit()
    render_review()
  end, "Retry audit")

  map("<CR>", function()
    if store.state.audit_stale then
      return
    end
    M.apply_actions(last_audit_entries)
  end, "Apply actions")

  map("<Esc>", function()
    M.close()
  end, "Decide later")

  map("q", function()
    M.close()
  end, "Decide later")

  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      current_win = nil
      current_buf = nil
      pending_actions = {}
      stale_notice = nil
    end,
  })

  return win, buf
end

return M
