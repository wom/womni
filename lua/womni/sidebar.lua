local config = require("womni.config")
local git = require("womni.git")
local providers = require("womni.providers")
local store = require("womni.store")
local util = require("womni.util")

local M = {}

local ns = vim.api.nvim_create_namespace("womni_sidebar")

local sidebar_buf = nil
local is_open = false
local row_meta = {} -- 1-indexed line -> { kind, key, id, tmux_name, ... }
local selected_key = nil
local spinner_idx = 1
local timer = nil
local timer_interval_ms = nil
local sync_guard = false
local closing_guard = false
local callbacks = {}

local STATUS_GROUPS = {
  { key = "needs_you", label = "Needs you", hl = "WomniNeedsYou" },
  { key = "working", label = "Working", hl = "WomniWorking" },
  { key = "done", label = "Done", hl = "WomniDone" },
  { key = "idle", label = "Idle", hl = "WomniIdle" },
  { key = "unknown", label = "Unknown", hl = "WomniUnknown" },
}

local STATE_LABELS = {
  needs_you = "Needs you",
  working = "Working",
  done = "Done",
  idle = "Idle",
  unknown = "Unknown",
  stopped = "Stopped",
}

function M.set_callbacks(cbs)
  callbacks = cbs or {}
end

function M.get_bufnr()
  return sidebar_buf
end

function M.is_open()
  return is_open
end

function M.is_timer_running()
  return timer ~= nil
end

function M.is_sidebar_win(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  return (sidebar_buf ~= nil and buf == sidebar_buf) or vim.bo[buf].filetype == "womni_sidebar"
end

function M.find_win_in_tab(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return nil
  end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if M.is_sidebar_win(w) then
      return w
    end
  end
  return nil
end

function M.row_title(sess)
  if sess.label and sess.label ~= "" then
    return sess.label
  end
  if sess.term_title and sess.term_title ~= "" then
    return sess.term_title
  end
  return providers.provider_meta(providers.effective_provider(sess)).label
end

local function status_glyph(st)
  local icons = config.get().icons
  if st == "needs_you" then
    return icons.needs_you or "!", "WomniNeedsYou"
  elseif st == "working" then
    local frames = icons.spinner or { "⠋" }
    return frames[((spinner_idx - 1) % #frames) + 1], "WomniWorking"
  elseif st == "done" then
    return icons.done or "✓", "WomniDone"
  elseif st == "idle" then
    return icons.idle or "○", "WomniIdle"
  elseif st == "stopped" then
    return icons.stopped or "■", "WomniStopped"
  else
    return icons.unknown or "?", "WomniUnknown"
  end
end

local function unmatched_state_glyph(item)
  local st = item.last_state or "unknown"
  return status_glyph(st)
end

local function has_working_agent()
  for _, sess in pairs(store.state.sessions) do
    if providers.is_session_agent(sess) and sess.status == "working" then
      return true
    end
  end
  return false
end

local function stop_timer()
  if timer then
    pcall(function()
      timer:stop()
      timer:close()
    end)
    timer = nil
    timer_interval_ms = nil
  end
end

local function ensure_timer()
  local win = M.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  if not is_open or not win then
    stop_timer()
    return
  end
  local desired_ms = has_working_agent() and 150 or 30000
  if timer and timer_interval_ms == desired_ms then
    return
  end
  stop_timer()
  local handle = vim.uv.new_timer()
  if not handle then
    return
  end
  timer = handle
  timer_interval_ms = desired_ms
  handle:start(desired_ms, desired_ms, vim.schedule_wrap(function()
    local cur_win = M.find_win_in_tab(vim.api.nvim_get_current_tabpage())
    if not is_open or not cur_win then
      stop_timer()
      return
    end
    if has_working_agent() then
      local frames = config.get().icons.spinner or { "⠋" }
      spinner_idx = (spinner_idx % #frames) + 1
    end
    M.render()
    ensure_timer()
  end))
end

local function visible_session_map()
  local map = {}
  local cur_tab = vim.api.nvim_get_current_tabpage()
  if not vim.api.nvim_tabpage_is_valid(cur_tab) then
    return map
  end
  local cur_win = vim.api.nvim_get_current_win()
  local active_main = nil
  local function is_floating(w)
    local cfg = vim.api.nvim_win_get_config(w)
    return cfg and cfg.relative and cfg.relative ~= ""
  end
  if vim.api.nvim_win_is_valid(cur_win) and not M.is_sidebar_win(cur_win) and not is_floating(cur_win) then
    active_main = cur_win
  else
    local sp = store.get_space_by_tabpage(cur_tab)
    if sp and sp.last_win and vim.api.nvim_win_is_valid(sp.last_win)
      and vim.api.nvim_win_get_tabpage(sp.last_win) == cur_tab
      and not M.is_sidebar_win(sp.last_win) and not is_floating(sp.last_win)
    then
      active_main = sp.last_win
    end
  end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(cur_tab)) do
    if vim.api.nvim_win_is_valid(w) and not M.is_sidebar_win(w) and not is_floating(w) then
      local buf = vim.api.nvim_win_get_buf(w)
      local sess = store.get_session_by_bufnr(buf)
      if sess then
        if w == active_main then
          map[sess.id] = "focused"
        elseif map[sess.id] ~= "focused" then
          map[sess.id] = "visible"
        end
      end
    end
  end
  return map
end

local function build_agents_lines(width, now_ts)
  local icons = config.get().icons
  local vis = visible_session_map()
  local lines = {}
  local meta = {}
  local extmarks = {}
  local highlights = {}

  local matched_agents = {}
  for _, sess in pairs(store.state.sessions) do
    if providers.is_session_agent(sess) and sess.status ~= "stopped" then
      table.insert(matched_agents, sess)
    end
  end

  local unmatched = store.state.unmatched or {}
  local warn_parts = {}
  if #unmatched > 0 then
    table.insert(warn_parts, string.format("%s %d unmatched", icons.warn or "⚠", #unmatched))
  end
  if store.state.audit_stale then
    table.insert(warn_parts, string.format("%s stale", icons.warn or "⚠"))
  end

  local header_prefix = string.format("Agents %d", #matched_agents)
  local header = header_prefix .. " [+]"
  local btn_start = vim.fn.strdisplaywidth(header_prefix) + 2
  local btn_end = btn_start + 2
  table.insert(lines, header)
  table.insert(meta, { kind = "header", key = "header:agents", add_cols = { btn_start, btn_end } })
  table.insert(highlights, { line = #lines - 1, col = 0, end_col = #header_prefix, hl = "WomniHeader" })
  table.insert(highlights, { line = #lines - 1, col = #header_prefix + 1, end_col = #header, hl = "WomniAction" })
  if #warn_parts > 0 then
    table.insert(extmarks, {
      line = #lines - 1,
      virt_text = { { table.concat(warn_parts, " · "), "WomniUnmatchedWarn" } },
      virt_text_pos = "right_align",
    })
  end

  -- Pinned Unmatched group
  if #unmatched > 0 then
    table.insert(lines, "")
    table.insert(meta, { kind = "spacer", key = "spacer:unmatched" })
    local collapsed = store.state.unmatched_collapsed == true
    local arrow = collapsed and (icons.collapsed or "▸") or (icons.expanded or "▾")
    local gline = string.format("%s Unmatched %d", arrow, #unmatched)
    table.insert(lines, gline)
    table.insert(meta, { kind = "unmatched_group", key = "group:unmatched" })
    table.insert(highlights, { line = #lines - 1, col = 0, end_col = #gline, hl = "WomniUnmatchedWarn" })

    if not collapsed then
      local sorted = vim.deepcopy(unmatched)
      table.sort(sorted, function(a, b)
        local an = (a.last_state == "needs_you") and 0 or 1
        local bn = (b.last_state == "needs_you") and 0 or 1
        if an ~= bn then
          return an < bn
        end
        return (a.created or 0) < (b.created or 0)
      end)
      for _, item in ipairs(sorted) do
        local pmeta = providers.provider_meta(item.provider)
        local state_lbl = STATE_LABELS[item.last_state or "unknown"] or "Unknown"
        local age = util.format_age(item.created, now_ts)
        local glyph, ghl = unmatched_state_glyph(item)
        local right_txt = string.format("%s %s", age, glyph)
        local max_left = math.max(8, width - vim.fn.strdisplaywidth(right_txt) - 4)
        local left_raw = string.format("%s · %s · %s", pmeta.label, util.short_dir(item.cwd), state_lbl)
        if item.pane_title and item.pane_title ~= "" then
          left_raw = left_raw .. " · " .. item.pane_title
        end
        local left = "  " .. util.truncate_display(left_raw, max_left)
        table.insert(lines, left)
        table.insert(meta, { kind = "unmatched_item", key = "unmatched:" .. tostring(item.name), tmux_name = item.name, item = item })
        table.insert(extmarks, {
          line = #lines - 1,
          virt_text = { { right_txt, ghl } },
          virt_text_pos = "right_align",
        })
      end
    end
  end

  -- Status groups
  for _, grp in ipairs(STATUS_GROUPS) do
    local items = {}
    for _, sess in ipairs(matched_agents) do
      if sess.status == grp.key then
        table.insert(items, sess)
      end
    end
    if grp.key == "needs_you" then
      table.sort(items, function(a, b)
        local ta = a.needs_you_since or a.updated_at or a.created_at or 0
        local tb = b.needs_you_since or b.updated_at or b.created_at or 0
        if ta ~= tb then return ta < tb end
        return a.id < b.id
      end)
    elseif grp.key == "done" then
      table.sort(items, function(a, b)
        local ta = a.done_since or a.updated_at or a.created_at or 0
        local tb = b.done_since or b.updated_at or b.created_at or 0
        if ta ~= tb then return ta < tb end
        return a.id < b.id
      end)
    elseif grp.key == "working" then
      table.sort(items, function(a, b)
        local ta = a.working_since or a.created_at or 0
        local tb = b.working_since or b.created_at or 0
        if ta ~= tb then return ta < tb end
        return a.id < b.id
      end)
    else
      table.sort(items, function(a, b)
        local ta = a.created_at or 0
        local tb = b.created_at or 0
        if ta ~= tb then return ta < tb end
        return a.id < b.id
      end)
    end

    if #items > 0 then
      table.insert(lines, "")
      table.insert(meta, { kind = "spacer", key = "spacer:" .. grp.key })
      local collapsed = store.state.collapsed_groups[grp.key] == true
      local arrow = collapsed and (icons.collapsed or "▸") or (icons.expanded or "▾")
      local gline = string.format("%s %s %d", arrow, grp.label, #items)
      table.insert(lines, gline)
      table.insert(meta, { kind = "status_group", key = "group:" .. grp.key, group = grp.key })
      table.insert(highlights, { line = #lines - 1, col = 0, end_col = #gline, hl = grp.hl })

      if not collapsed then
        for _, sess in ipairs(items) do
          local pmeta = providers.provider_meta(providers.effective_provider(sess))
          local sp = store.get_space(sess.space_id)
          local sp_name = sp and sp.name or "?"
          local ref_ts = sess.needs_you_since or sess.done_since or sess.updated_at or sess.created_at
          local age = util.format_age(ref_ts, now_ts)
          local glyph, ghl = status_glyph(sess.status)
          local right_txt = string.format("%s %s", age, glyph)
          local max_left = math.max(8, width - vim.fn.strdisplaywidth(right_txt) - 6)
          local title = M.row_title(sess)
          local vstate = vis[sess.id]
          local prefix = (vstate == "focused") and "▸ " or ((vstate == "visible") and "· " or "  ")
          local left_raw = string.format("%s %s · %s", pmeta.icon, sp_name, title)
          local left = prefix .. util.truncate_display(left_raw, max_left)
          table.insert(lines, left)
          table.insert(meta, { kind = "session", key = "session:" .. sess.id, id = sess.id })
          if vstate then
            table.insert(highlights, { line = #lines - 1, col = 0, end_col = #prefix, hl = "WomniVisible" })
          end
          table.insert(extmarks, {
            line = #lines - 1,
            virt_text = { { right_txt, ghl } },
            virt_text_pos = "right_align",
          })
        end
      end
    end
  end

  if #matched_agents == 0 and #unmatched == 0 then
    table.insert(lines, "")
    table.insert(meta, { kind = "spacer", key = "spacer:empty" })
    local empty = "  No active agents"
    table.insert(lines, empty)
    table.insert(meta, { kind = "empty", key = "empty" })
    table.insert(highlights, { line = #lines - 1, col = 0, end_col = #empty, hl = "WomniDim" })
  end

  return lines, meta, extmarks, highlights
end

function M.space_counts(space_id)
  local counts = { needs_you = 0, working = 0, done = 0, idle = 0, unknown = 0, stopped = 0 }
  for _, sess in ipairs(store.sessions_in_space(space_id)) do
    if providers.is_session_agent(sess) then
      local st = sess.status or "unknown"
      if counts[st] ~= nil then
        counts[st] = counts[st] + 1
      end
    end
  end
  return counts
end

local function format_space_summary(counts)
  local parts = {}
  if counts.needs_you > 0 then
    table.insert(parts, string.format("%d needs you", counts.needs_you))
  end
  if counts.working > 0 then
    table.insert(parts, string.format("%d working", counts.working))
  end
  if counts.done > 0 then
    table.insert(parts, string.format("%d done", counts.done))
  end
  if counts.unknown > 0 then
    table.insert(parts, string.format("%d unknown", counts.unknown))
  end
  return table.concat(parts, " · ")
end

local function build_spaces_lines(width, now_ts)
  local icons = config.get().icons
  local vis = visible_session_map()
  local lines = {}
  local meta = {}
  local extmarks = {}
  local highlights = {}

  local unmatched = store.state.unmatched or {}
  local header_prefix = "Spaces"
  local header = header_prefix .. " [+]"
  table.insert(lines, header)
  table.insert(meta, { kind = "header", key = "header:spaces", add_cols = { 8, 10 } })
  table.insert(highlights, { line = #lines - 1, col = 0, end_col = #header_prefix, hl = "WomniHeader" })
  table.insert(highlights, { line = #lines - 1, col = #header_prefix + 1, end_col = #header, hl = "WomniAction" })

  local warn_parts = {}
  if #unmatched > 0 then
    table.insert(warn_parts, string.format("%s %d unmatched", icons.warn or "⚠", #unmatched))
  end
  if store.state.audit_stale then
    table.insert(warn_parts, string.format("%s stale", icons.warn or "⚠"))
  end
  if #warn_parts > 0 then
    table.insert(extmarks, {
      line = #lines - 1,
      virt_text = { { table.concat(warn_parts, " · "), "WomniUnmatchedWarn" } },
      virt_text_pos = "right_align",
    })
  end

  if #store.state.spaces == 0 then
    table.insert(lines, "")
    table.insert(meta, { kind = "spacer", key = "spacer:no_spaces" })
    local empty = "  [+] New space"
    table.insert(lines, empty)
    table.insert(meta, { kind = "new_space_action", key = "action:new_space" })
    table.insert(highlights, { line = #lines - 1, col = 0, end_col = #empty, hl = "WomniAction" })
    return lines, meta, extmarks, highlights
  end

  local ordered = {}
  local children_by_parent = {}
  local space_ids = {}
  for _, sp in ipairs(store.state.spaces) do
    space_ids[sp.id] = true
  end
  for _, sp in ipairs(store.state.spaces) do
    if sp.parent_space_id and space_ids[sp.parent_space_id] and sp.parent_space_id ~= sp.id then
      children_by_parent[sp.parent_space_id] = children_by_parent[sp.parent_space_id] or {}
      table.insert(children_by_parent[sp.parent_space_id], sp)
    end
  end
  for _, sp in ipairs(store.state.spaces) do
    if not (sp.parent_space_id and space_ids[sp.parent_space_id] and sp.parent_space_id ~= sp.id) then
      table.insert(ordered, { space = sp, is_child = false })
      for _, child in ipairs(children_by_parent[sp.id] or {}) do
        table.insert(ordered, { space = child, is_child = true })
      end
    end
  end

  git.refresh_spaces(function()
    if is_open then
      M.render()
    end
  end)

  for _, entry in ipairs(ordered) do
    local sp = entry.space
    local is_child = entry.is_child
    local indent = is_child and "  └ " or ""
    local arrow = sp.collapsed and (icons.collapsed or "▸") or (icons.expanded or "▾")
    local counts = M.space_counts(sp.id)
    local summary = format_space_summary(counts)
    local git_badge = git.format_badge(git.get_status(sp.dir))
    local line_raw = string.format("%s%s %s", indent, arrow, sp.name)
    if git_badge ~= "" then
      line_raw = line_raw .. " " .. git_badge
    end
    if summary ~= "" then
      line_raw = line_raw .. " · " .. summary
    end
    local max_sp_width = math.max(8, width - 5)
    local line = util.truncate_display(line_raw, max_sp_width)
    local hl = "WomniSpaceName"
    if counts.needs_you > 0 then
      hl = "WomniNeedsYou"
    end
    local add_start = math.max(4, width - 2)
    local arrow_end_col = is_child and 6 or 2
    table.insert(lines, line)
    table.insert(meta, { kind = "space", key = "space:" .. sp.id, id = sp.id, add_cols = { add_start, width }, arrow_end_col = arrow_end_col })
    table.insert(highlights, { line = #lines - 1, col = 0, end_col = #line, hl = hl })
    table.insert(extmarks, {
      line = #lines - 1,
      virt_text = { { "[+]", "WomniAction" } },
      virt_text_pos = "right_align",
    })

    if not sp.collapsed then
      local sessions = store.sessions_in_space(sp.id)
      for _, sess in ipairs(sessions) do
        local pmeta = providers.provider_meta(providers.effective_provider(sess))
        local glyph, ghl = status_glyph(sess.status)
        if not providers.is_session_agent(sess) then
          glyph = sess.status == "stopped" and (icons.stopped or "■") or "○"
          ghl = "WomniIdle"
        end
        local title = M.row_title(sess)
        local suffix = ""
        if sess.status == "stopped" then
          if sess.native_id and sess.native_id ~= "" then
            suffix = " (resumable)"
          else
            suffix = " (stopped)"
          end
        end
        local age = util.format_age(sess.updated_at or sess.created_at, now_ts)
        local right_txt = string.format("%s %s", age, glyph)
        local max_left = math.max(8, width - vim.fn.strdisplaywidth(right_txt) - 6 - (is_child and 2 or 0))
        local vstate = vis[sess.id]
        local base_pad = is_child and "    " or "  "
        local prefix = (vstate == "focused") and (base_pad .. "▸ ") or ((vstate == "visible") and (base_pad .. "· ") or (base_pad .. "  "))
        local left_raw = string.format("%s %s%s", pmeta.icon, title, suffix)
        local left = prefix .. util.truncate_display(left_raw, max_left)
        table.insert(lines, left)
        table.insert(meta, { kind = "session", key = "session:" .. sess.id, id = sess.id })
        if vstate then
          table.insert(highlights, { line = #lines - 1, col = 0, end_col = #prefix, hl = "WomniVisible" })
        end
        table.insert(extmarks, {
          line = #lines - 1,
          virt_text = { { right_txt, ghl } },
          virt_text_pos = "right_align",
        })
      end
    end
  end

  return lines, meta, extmarks, highlights
end

function M.has_clickable_row(line, col)
  local item = row_meta[line]
  if not item then
    return false
  end
  if item.kind == "header" then
    if not col or not item.add_cols then
      return false
    end
    return col >= item.add_cols[1] and col <= item.add_cols[2]
  end
  return item.kind == "session"
    or item.kind == "space"
    or item.kind == "new_space_action"
    or item.kind == "unmatched_item"
    or item.kind == "unmatched_group"
    or item.kind == "status_group"
end

function M.has_right_clickable_row(line)
  local item = row_meta[line]
  if not item then
    return false
  end
  return item.kind == "space" or item.kind == "session"
end

function M.right_click_line(win, line, opts)
  local item = row_meta[line]
  if not item then
    return false
  end
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_set_cursor, win, { line, 0 })
  end
  if item.key then
    selected_key = item.key
  end
  if callbacks.open_context then
    callbacks.open_context(item, {
      win = win,
      line = line,
      screenrow = opts and opts.screenrow,
      screencol = opts and opts.screencol,
    })
    return true
  end
  return false
end

function M.activate_line(win, line, col, opts)
  local item = row_meta[line]
  if not item then
    return false
  end
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_set_cursor, win, { line, 0 })
  end
  if item.key then
    selected_key = item.key
  end
  if item.kind == "header" then
    if item.add_cols and (not col or (col >= item.add_cols[1] and col <= item.add_cols[2])) then
      if item.key == "header:spaces" and callbacks.new_space then
        callbacks.new_space()
        return true
      elseif item.key == "header:agents" and callbacks.open_new_session then
        local picker_opts = vim.tbl_extend("force", opts or {}, { include_new_space = true })
        callbacks.open_new_session(nil, picker_opts)
        return true
      end
    end
    return false
  elseif item.kind == "new_space_action" and callbacks.new_space then
    callbacks.new_space()
    return true
  elseif item.kind == "session" and callbacks.open_session then
    callbacks.open_session(item.id)
    return true
  elseif item.kind == "space" then
    if col and col <= (item.arrow_end_col or 2) then
      local sp = store.get_space(item.id)
      if sp then
        sp.collapsed = not sp.collapsed
        store.save()
        M.render()
        return true
      end
    elseif col and item.add_cols and col >= item.add_cols[1] and callbacks.open_new_session then
      callbacks.open_new_session(item.id, opts)
      return true
    elseif callbacks.switch_space then
      callbacks.switch_space(item.id)
      return true
    end
  elseif item.kind == "unmatched_item" and callbacks.open_review then
    callbacks.open_review({ select_tmux = item.tmux_name })
    return true
  elseif item.kind == "unmatched_group" then
    store.state.unmatched_collapsed = not store.state.unmatched_collapsed
    store.save()
    M.render()
    return true
  elseif item.kind == "status_group" then
    store.state.collapsed_groups[item.group] = not store.state.collapsed_groups[item.group]
    store.save()
    M.render()
    return true
  end
  return false
end

local function setup_keymaps(buf)
  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
  end

  map("<CR>", function()
    local win = M.find_win_in_tab(vim.api.nvim_get_current_tabpage())
    if not win then
      return
    end
    local row = vim.api.nvim_win_get_cursor(win)[1]
    M.activate_line(win, row, nil)
  end, "Open selected item")

  map("v", function()
    local item = M.current_item()
    if item and item.kind == "session" and callbacks.open_session then
      callbacks.open_session(item.id, { force_split = true, split_cmd = "rightbelow vsplit" })
    end
  end, "Open session in vertical split")

  map("s", function()
    local item = M.current_item()
    if item and item.kind == "session" and callbacks.open_session then
      callbacks.open_session(item.id, { force_split = true, split_cmd = "rightbelow split" })
    end
  end, "Open session in horizontal split")

  local function toggle_fold()
    local item = M.current_item()
    if not item then
      return
    end
    if item.kind == "space" then
      local sp = store.get_space(item.id)
      if sp then
        sp.collapsed = not sp.collapsed
        store.save()
        M.render()
      end
    elseif item.kind == "unmatched_group" then
      store.state.unmatched_collapsed = not store.state.unmatched_collapsed
      store.save()
      M.render()
    elseif item.kind == "status_group" then
      store.state.collapsed_groups[item.group] = not store.state.collapsed_groups[item.group]
      store.save()
      M.render()
    end
  end

  map("<Space>", toggle_fold, "Toggle group fold")
  map("za", toggle_fold, "Toggle group fold")

  map("<Tab>", function()
    if callbacks.toggle_view then
      callbacks.toggle_view()
    end
  end, "Toggle Agents / Spaces view")

  map("q", function()
    M.close()
  end, "Close sidebar")

  map("N", function()
    if callbacks.new_space then
      callbacks.new_space()
    end
  end, "New Space")

  local function open_add()
    local item = M.current_item()
    if item and item.kind == "space" then
      if callbacks.open_new_session then
        callbacks.open_new_session(item.id)
      end
    elseif item and item.kind == "session" then
      local sess = store.get_session(item.id)
      if sess and callbacks.open_new_session then
        callbacks.open_new_session(sess.space_id)
      end
    elseif item and (item.key == "header:spaces" or item.kind == "new_space_action") then
      if callbacks.new_space then
        callbacks.new_space()
      end
    elseif callbacks.open_new_session then
      callbacks.open_new_session(nil, { include_new_space = true })
    end
  end

  map("+", open_add, "New session or Space")
  map("a", open_add, "New session or Space")

  map("m", function()
    if callbacks.open_menu then
      callbacks.open_menu()
    end
  end, "Open womni menu")

  map("g", function()
    if callbacks.open_goto then
      callbacks.open_goto()
    end
  end, "Goto Space or session")

  map("r", function()
    if callbacks.open_review then
      callbacks.open_review()
    end
  end, "Review background sessions")

  map("R", function()
    local item = M.current_item()
    if not item then
      return
    end
    if item.kind == "space" and callbacks.rename_space then
      callbacks.rename_space(item.id)
    elseif item.kind == "session" and callbacks.rename_session then
      callbacks.rename_session(item.id)
    end
  end, "Rename Space or session")

  map("x", function()
    local item = M.current_item()
    if item and item.kind == "session" and callbacks.stop_session then
      callbacks.stop_session(item.id)
    end
  end, "Stop session")

  map("X", function()
    local item = M.current_item()
    if item and item.kind == "space" and callbacks.delete_space then
      callbacks.delete_space(item.id)
    end
  end, "Delete Space")

  map("f", function()
    local item = M.current_item()
    if item and item.kind == "session" and callbacks.forget_session then
      callbacks.forget_session(item.id)
    end
  end, "Forget stopped session")
end

local sb_augroup = vim.api.nvim_create_augroup("womni_sidebar", { clear = true })

local function ensure_buf()
  if sidebar_buf and vim.api.nvim_buf_is_valid(sidebar_buf) then
    return sidebar_buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  vim.bo[buf].filetype = "womni_sidebar"
  vim.bo[buf].modifiable = false
  pcall(vim.api.nvim_buf_set_name, buf, "womni://sidebar")
  setup_keymaps(buf)

  vim.api.nvim_clear_autocmds({ group = sb_augroup })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = sb_augroup,
    buffer = buf,
    callback = function()
      M.capture_cursor()
    end,
  })

  vim.api.nvim_create_autocmd("WinClosed", {
    group = sb_augroup,
    callback = function(ev)
      if closing_guard or sync_guard or not is_open then
        return
      end
      local closed = tonumber(ev.match)
      if not closed or not vim.api.nvim_win_is_valid(closed) then
        return
      end
      if vim.api.nvim_win_get_buf(closed) == buf then
        local closed_tab = vim.api.nvim_win_get_tabpage(closed)
        is_open = false
        stop_timer()
        vim.schedule(function()
          if closing_guard or sync_guard or is_open then
            return
          end
          if not vim.api.nvim_tabpage_is_valid(closed_tab) then
            -- Whole tab closed via :tabclose; keep sidebar alive in remaining tabs
            local any_other = false
            for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
              if M.find_win_in_tab(tab) then
                any_other = true
                break
              end
            end
            if any_other then
              is_open = true
              M.sync_tab(vim.api.nvim_get_current_tabpage())
              ensure_timer()
            end
          else
            -- User manually closed sidebar (:q / <C-w>c); close mirrored sidebars elsewhere too
            closing_guard = true
            for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
              local win = M.find_win_in_tab(tab)
              if win and vim.api.nvim_win_is_valid(win) and #vim.api.nvim_tabpage_list_wins(tab) > 1 then
                pcall(vim.api.nvim_win_close, win, true)
              end
            end
            closing_guard = false
          end
        end)
      end
    end,
  })

  sidebar_buf = buf
  return buf
end

function M.on_win_resized()
  if not is_open or sync_guard then
    return
  end
  local win = M.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  if win and vim.api.nvim_win_is_valid(win) then
    local w = vim.api.nvim_win_get_width(win)
    if w >= 16 and w ~= store.state.sidebar_width then
      store.state.sidebar_width = w
      for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
        local other = M.find_win_in_tab(tab)
        if other and other ~= win and vim.api.nvim_win_is_valid(other) then
          pcall(vim.api.nvim_win_set_width, other, w)
        end
      end
      store.save()
    end
  end
end

function M.current_item()
  local win = M.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  if not win then
    return nil
  end
  local row = vim.api.nvim_win_get_cursor(win)[1]
  return row_meta[row]
end

function M.capture_cursor()
  local win = M.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  if win and vim.api.nvim_win_is_valid(win) then
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local item = row_meta[row]
    if item and item.key then
      selected_key = item.key
    end
  end
end

function M.render()
  local buf = ensure_buf()
  local cur_win = M.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  if cur_win and vim.api.nvim_get_current_win() == cur_win then
    local row = vim.api.nvim_win_get_cursor(cur_win)[1]
    if row_meta[row] and row_meta[row].key then
      selected_key = row_meta[row].key
    end
  end

  local width = (cur_win and vim.api.nvim_win_is_valid(cur_win))
    and vim.api.nvim_win_get_width(cur_win)
    or (store.state.sidebar_width or config.get().sidebar_width or 36)

  local now_ts = util.now()
  local lines, meta, extmarks, highlights
  if store.state.sidebar_view == "spaces" then
    lines, meta, extmarks, highlights = build_spaces_lines(width, now_ts)
  else
    lines, meta, extmarks, highlights = build_agents_lines(width, now_ts)
  end

  row_meta = meta
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(highlights) do
    pcall(vim.api.nvim_buf_add_highlight, buf, ns, h.hl, h.line, h.col, h.end_col)
  end
  for _, em in ipairs(extmarks) do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, em.line, 0, {
      virt_text = em.virt_text,
      virt_text_pos = em.virt_text_pos,
    })
  end

  -- Restore selected row by stable key WITHOUT stealing keyboard focus
  if selected_key and cur_win and vim.api.nvim_win_is_valid(cur_win) then
    for idx, item in ipairs(meta) do
      if item.key == selected_key then
        pcall(vim.api.nvim_win_set_cursor, cur_win, { idx, 0 })
        break
      end
    end
  end

  ensure_timer()
end

function M.sync_tab(tabpage)
  if sync_guard then
    return
  end
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local tab = tabpage or cur_tab
  if not vim.api.nvim_tabpage_is_valid(tab) or tab ~= cur_tab then
    return
  end
  if not is_open then
    stop_timer()
    return
  end

  sync_guard = true
  local ok, err = pcall(function()
    local existing = M.find_win_in_tab(tab)
    if existing then
      local buf = ensure_buf()
      if vim.api.nvim_win_get_buf(existing) ~= buf then
        vim.api.nvim_win_set_buf(existing, buf)
      end
      pcall(vim.api.nvim_win_set_width, existing, store.state.sidebar_width or config.get().sidebar_width)
      M.render()
      return
    end
    local prev_win = vim.api.nvim_get_current_win()
    local buf = ensure_buf()
    local width = store.state.sidebar_width or config.get().sidebar_width or 36
    local safe_width = math.min(width, math.max(12, vim.o.columns - 15))
    local ok_open, sb_win = pcall(vim.api.nvim_open_win, buf, false, {
      split = "left",
      win = -1,
      width = safe_width,
    })
    if not ok_open or not sb_win then
      return
    end
    vim.wo[sb_win].number = false
    vim.wo[sb_win].relativenumber = false
    vim.wo[sb_win].signcolumn = "no"
    vim.wo[sb_win].foldcolumn = "0"
    vim.wo[sb_win].statuscolumn = ""
    vim.wo[sb_win].winfixwidth = true
    vim.wo[sb_win].wrap = false
    vim.wo[sb_win].cursorline = true
    vim.wo[sb_win].spell = false
    vim.wo[sb_win].list = false
    M.render()
    if prev_win and vim.api.nvim_win_is_valid(prev_win) then
      vim.api.nvim_set_current_win(prev_win)
    end
  end)
  sync_guard = false
  if not ok then
    vim.notify("womni sidebar sync error: " .. tostring(err), vim.log.levels.WARN)
  end
end

function M.open(opts)
  opts = opts or {}
  is_open = true
  M.sync_tab(vim.api.nvim_get_current_tabpage())
  M.render()
  if opts.focus then
    local win = M.find_win_in_tab(vim.api.nvim_get_current_tabpage())
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_set_current_win(win)
    end
  end
end

function M.with_closing_guard(fn)
  local prev = closing_guard
  closing_guard = true
  local ok, res = pcall(fn)
  closing_guard = prev
  if not ok then
    error(res, 0)
  end
  return res
end

function M.close()
  M.capture_cursor()
  is_open = false
  stop_timer()
  closing_guard = true
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    local win = M.find_win_in_tab(tab)
    if win and vim.api.nvim_win_is_valid(win) then
      local wins_in_tab = vim.api.nvim_tabpage_list_wins(tab)
      if #wins_in_tab > 1 then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
  end
  closing_guard = false
end

function M.toggle()
  if is_open then
    M.close()
  else
    M.open()
  end
end

function M.toggle_view()
  if store.state.sidebar_view == "agents" then
    store.state.sidebar_view = "spaces"
  else
    store.state.sidebar_view = "agents"
  end
  store.save()
  M.render()
end

function M.selected_key()
  return selected_key
end

function M.select_row_by_key(key)
  selected_key = key
  local win = M.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  if not win then
    return false
  end
  for idx, item in ipairs(row_meta) do
    if item.key == key then
      pcall(vim.api.nvim_win_set_cursor, win, { idx, 0 })
      return true
    end
  end
  return false
end

function M.row_meta_snapshot()
  return vim.deepcopy(row_meta)
end

function M.reset()
  stop_timer()
  vim.api.nvim_clear_autocmds({ group = sb_augroup })
  is_open = false
  row_meta = {}
  selected_key = nil
  spinner_idx = 1
  if sidebar_buf and vim.api.nvim_buf_is_valid(sidebar_buf) then
    pcall(vim.api.nvim_buf_delete, sidebar_buf, { force = true })
  end
  sidebar_buf = nil
end

return M
