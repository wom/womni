local store = require("womni.store")
local util = require("womni.util")

local M = {}

local ui_focused = true
local sidebar_win_fn = nil
local triage_origin = nil
local triage_active_target = nil
local ack_suppressed = 0
local transition_listener = nil

function M.set_transition_listener(fn)
  transition_listener = fn
end

function M.set_sidebar_win_fn(fn)
  sidebar_win_fn = fn
end

function M.set_ui_focused(focused)
  ui_focused = focused == true
end

function M.is_ui_focused()
  return ui_focused
end

function M.with_ack_suppressed(fn)
  ack_suppressed = ack_suppressed + 1
  local ok, a, b, c = pcall(fn)
  ack_suppressed = math.max(0, ack_suppressed - 1)
  if not ok then
    error(a, 0)
  end
  return a, b, c
end

function M.reset()
  ui_focused = true
  triage_origin = nil
  triage_active_target = nil
  ack_suppressed = 0
end

local function is_sidebar_win(win)
  if sidebar_win_fn and sidebar_win_fn(win) then
    return true
  end
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  return vim.bo[buf].filetype == "womni_sidebar"
end

function M.is_session_actively_viewed(sess)
  if not sess or not ui_focused then
    return false
  end
  if not sess.bufnr or not vim.api.nvim_buf_is_valid(sess.bufnr) then
    return false
  end
  local win = vim.api.nvim_get_current_win()
  if not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local win_cfg = vim.api.nvim_win_get_config(win)
  if win_cfg and win_cfg.relative and win_cfg.relative ~= "" then
    return false
  end
  if is_sidebar_win(win) then
    return false
  end
  return vim.api.nvim_win_get_buf(win) == sess.bufnr
end

function M.emit_transition(sess, prev, target, opts)
  if prev ~= target and not (opts and opts.silent) and transition_listener then
    pcall(transition_listener, sess, prev, target, opts)
  end
end

function M.transition(sess, new_status, opts)
  if not sess then
    return false
  end
  opts = opts or {}
  local ts = opts.ts or util.now()
  local target = new_status

  if target == "done" then
    if M.is_session_actively_viewed(sess) then
      target = "idle"
    end
  end

  local prev = sess.status
  sess.status = target
  sess.updated_at = ts

  if target == "needs_you" then
    if prev ~= "needs_you" or not sess.needs_you_since then
      sess.needs_you_since = ts
    end
    if opts.reason then
      sess.needs_you_reason = opts.reason
    end
    if opts.source then
      sess.needs_you_source = opts.source
    end
    sess.done_since = nil
    sess.working_since = nil
  elseif target == "working" then
    if prev ~= "working" or not sess.working_since then
      sess.working_since = ts
    end
    sess.needs_you_since = nil
    sess.needs_you_reason = nil
    sess.needs_you_source = nil
    sess.pre_title_status = nil
    sess.done_since = nil
  elseif target == "done" then
    if prev ~= "done" or not sess.done_since then
      sess.done_since = ts
    end
    sess.needs_you_since = nil
    sess.needs_you_reason = nil
    sess.needs_you_source = nil
    sess.pre_title_status = nil
    sess.working_since = nil
  else
    sess.needs_you_since = nil
    sess.needs_you_reason = nil
    sess.needs_you_source = nil
    sess.pre_title_status = nil
    sess.working_since = nil
    sess.done_since = nil
  end

  M.emit_transition(sess, prev, target, opts)

  return prev ~= target
end

-- Acknowledge ONLY the completion displayed in the active non-floating, non-sidebar window.
-- NEVER clears `needs_you`!
function M.acknowledge_viewed()
  if not ui_focused or ack_suppressed > 0 then
    return nil
  end
  local win = vim.api.nvim_get_current_win()
  if not vim.api.nvim_win_is_valid(win) then
    return nil
  end
  local win_cfg = vim.api.nvim_win_get_config(win)
  if win_cfg and win_cfg.relative and win_cfg.relative ~= "" then
    return nil
  end
  if is_sidebar_win(win) then
    return nil
  end
  local buf = vim.api.nvim_win_get_buf(win)
  local sess = store.get_session_by_bufnr(buf)
  if sess and sess.bufnr == buf and sess.status == "done" then
    M.transition(sess, "idle", { ts = util.now() })
    store.save()
    store.notify()
    return sess
  end
  return nil
end

local function list_with_status(target_status, ts_field)
  local candidates = {}
  for _, sess in ipairs(store.all_sessions()) do
    local eff = (sess.provider == "shell" and type(sess.active_provider) == "string" and sess.active_provider ~= "")
      and sess.active_provider
      or sess.provider
    if eff ~= "shell" and sess.status == target_status and not sess.attached_elsewhere and not sess.uncertain_owner then
      table.insert(candidates, sess)
    end
  end
  table.sort(candidates, function(a, b)
    local ta = a[ts_field] or a.updated_at or a.created_at or 0
    local tb = b[ts_field] or b.updated_at or b.created_at or 0
    if ta ~= tb then
      return ta < tb
    end
    return a.id < b.id
  end)
  return candidates
end

local function oldest_with_status(target_status, ts_field)
  return list_with_status(target_status, ts_field)[1]
end

function M.next_needs_you()
  local candidates = list_with_status("needs_you", "needs_you_since")
  if #candidates <= 1 then
    return candidates[1]
  end
  for i, sess in ipairs(candidates) do
    if M.is_session_actively_viewed(sess) then
      return candidates[(i % #candidates) + 1]
    end
  end
  return candidates[1]
end

function M.next_done()
  return oldest_with_status("done", "done_since")
end

function M.get_triage_origin()
  return triage_origin
end

function M.capture_origin_if_needed(target_session_id, opts)
  opts = opts or {}
  local ov = opts.origin_override
  local win = (ov and ov.win and vim.api.nvim_win_is_valid(ov.win)) and ov.win or vim.api.nvim_get_current_win()
  local buf = (ov and ov.buf and vim.api.nvim_buf_is_valid(ov.buf)) and ov.buf or vim.api.nvim_win_get_buf(win)
  local mode = (ov and ov.mode) or vim.api.nvim_get_mode().mode
  local cur_tab = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) or vim.api.nvim_get_current_tabpage()
  local by_tab = store.get_space_by_tabpage(cur_tab)
  local cur_sess = store.get_session_by_bufnr(buf)

  if triage_origin and triage_active_target then
    local target_sess = store.get_session(triage_active_target)
    local in_target = cur_sess and cur_sess.id == triage_active_target
    local in_sidebar = is_sidebar_win(win)
    local in_scrollback = vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == "womni_scrollback"
    local in_triaged_space = target_sess and by_tab and by_tab.id == target_sess.space_id
    if in_target or ((in_sidebar or in_scrollback) and in_triaged_space) then
      -- Chained triage jump: preserve original origin
      triage_active_target = target_session_id
      return triage_origin
    end
  end

  -- If invoked from the sidebar, resolve origin to the Space's last real pane when available
  if is_sidebar_win(win) and by_tab and by_tab.last_win and vim.api.nvim_win_is_valid(by_tab.last_win) and not is_sidebar_win(by_tab.last_win) then
    win = by_tab.last_win
    buf = vim.api.nvim_win_get_buf(win)
    cur_sess = store.get_session_by_bufnr(buf)
    mode = "n"
  end

  local is_term = vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype == "terminal"
  triage_origin = {
    tabpage = cur_tab,
    space_id = by_tab and by_tab.id or nil,
    win_id = win,
    bufnr = buf,
    session_id = cur_sess and cur_sess.id or nil,
    is_terminal = is_term,
    was_insert = is_term and (mode == "t" or mode == "i"),
  }
  triage_active_target = target_session_id
  return triage_origin
end

function M.clear_triage()
  local origin = triage_origin
  triage_origin = nil
  triage_active_target = nil
  return origin
end

return M
