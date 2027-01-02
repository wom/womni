local config = require("womni.config")
local git = require("womni.git")
local providers = require("womni.providers")
local store = require("womni.store")
local util = require("womni.util")

local M = {}

local ns = vim.api.nvim_create_namespace("womni_sidebar")
local MIN_SIDEBAR_WIDTH = 16

local sidebar_buf = nil
local is_open = false
local row_meta = {} -- 1-indexed line -> { kind, key, id, tmux_name, ... }
local selected_key = nil
local spinner_idx = 1
local timer = nil
local timer_interval_ms = nil
local resize_save_timer = nil
local last_rendered_working = false
local last_rendered_width = nil
local last_rendered_height = nil
local sync_guard = false
local closing_guard = false
local programmatic_resize_until = 0
local mini_anim_restore_timer = nil
local mini_anim_prev = nil
local mini_anim_saved = false
local callbacks = {}

local function stop_mini_anim_timer()
  if mini_anim_restore_timer then
    local t = mini_anim_restore_timer
    mini_anim_restore_timer = nil
    pcall(function()
      t:stop()
      t:close()
    end)
  end
  if mini_anim_saved then
    vim.g.minianimate_disable = mini_anim_prev
    mini_anim_prev = nil
    mini_anim_saved = false
  end
end

local function set_win_widths_quietly(wins, width)
  programmatic_resize_until = vim.uv.hrtime() + 350000000
  if not mini_anim_saved then
    mini_anim_prev = vim.g.minianimate_disable
    mini_anim_saved = true
  end
  vim.g.minianimate_disable = true
  if mini_anim_restore_timer then
    local old = mini_anim_restore_timer
    mini_anim_restore_timer = nil
    pcall(function()
      old:stop()
      old:close()
    end)
  end
  local prev_guard = sync_guard
  sync_guard = true
  for _, win in ipairs(wins or {}) do
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_set_width, win, width)
      pcall(function()
        vim.wo[win][0].winfixwidth = true
      end)
    end
  end
  sync_guard = prev_guard
  local handle = vim.uv.new_timer()
  if handle then
    mini_anim_restore_timer = handle
    handle:start(60, 0, vim.schedule_wrap(function()
      if mini_anim_restore_timer == handle then
        stop_mini_anim_timer()
      end
    end))
  else
    vim.schedule(function()
      if mini_anim_saved then
        vim.g.minianimate_disable = mini_anim_prev
        mini_anim_prev = nil
        mini_anim_saved = false
      end
    end)
  end
end

local function count_non_floating_wins(tab)
  local n = 0
  if not tab or not vim.api.nvim_tabpage_is_valid(tab) then
    return 0
  end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_is_valid(w) then
      local cfg = vim.api.nvim_win_get_config(w)
      if not (cfg and cfg.relative and cfg.relative ~= "") then
        n = n + 1
      end
    end
  end
  return n
end

local function stop_resize_timer()
  if resize_save_timer then
    pcall(function()
      resize_save_timer:stop()
      resize_save_timer:close()
    end)
    resize_save_timer = nil
  end
end

local function schedule_resize_save()
  stop_resize_timer()
  local handle = vim.uv.new_timer()
  if not handle then
    store.save()
    return
  end
  resize_save_timer = handle
  handle:start(350, 0, vim.schedule_wrap(function()
    if resize_save_timer == handle then
      stop_resize_timer()
      store.save()
    end
  end))
end

local function apply_sidebar_win_opts(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  vim.wo[win][0].number = false
  vim.wo[win][0].relativenumber = false
  vim.wo[win][0].signcolumn = "no"
  vim.wo[win][0].foldcolumn = "0"
  vim.wo[win][0].statuscolumn = ""
  vim.wo[win][0].winfixwidth = true
  vim.wo[win][0].wrap = false
  vim.wo[win][0].cursorline = true
  vim.wo[win][0].spell = false
  vim.wo[win][0].list = false
  pcall(function()
    vim.wo[win][0].fillchars = "eob: "
  end)
  pcall(function()
    vim.wo[win][0].statusline = " "
  end)
  pcall(function()
    vim.wo[win][0].winbar = ""
  end)
end

local STATUS_GROUPS = {
  { key = "needs_you", label = "Needs you", hl = "WomniNeedsYou" },
  { key = "working", label = "Working", hl = "WomniWorking" },
  { key = "done", label = "Done", hl = "WomniDone" },
  { key = "idle", label = "Idle", hl = "WomniIdle" },
  { key = "initial", label = "Initial", hl = "WomniInitial" },
  { key = "unknown", label = "Unknown", hl = "WomniUnknown" },
}

local STATE_LABELS = {
  needs_you = "Needs you",
  working = "Working",
  done = "Done",
  idle = "Idle",
  initial = "Initial",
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
  elseif st == "initial" then
    return icons.initial or "◌", "WomniInitial"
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
  local desired_ms = last_rendered_working and 150 or 30000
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
    if last_rendered_working then
      local frames = config.get().icons.spinner or { "⠋" }
      spinner_idx = (spinner_idx % #frames) + 1
    end
    M.render()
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
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    if tab ~= cur_tab and vim.api.nvim_tabpage_is_valid(tab) then
      local tab_sids = {}
      local seen = {}
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if vim.api.nvim_win_is_valid(w) and not M.is_sidebar_win(w) and not is_floating(w) then
          local buf = vim.api.nvim_win_get_buf(w)
          local sess = store.get_session_by_bufnr(buf)
          if sess and not seen[sess.id] then
            seen[sess.id] = true
            table.insert(tab_sids, sess.id)
          end
        end
      end
      if #tab_sids >= 2 then
        for _, sid in ipairs(tab_sids) do
          if map[sid] == nil then
            map[sid] = "bg_visible"
          end
        end
      end
    end
  end
  return map
end

local function visibility_rail(vstate)
  if vstate == "focused" then
    return "┃ ", "WomniVisible", true
  elseif vstate == "visible" then
    return "│ ", "WomniVisible", false
  elseif vstate == "bg_visible" then
    return "┆ ", "WomniDim", false
  end
  return "  ", nil, false
end

local function collect_matched_agents()
  local matched_agents = {}
  for _, sess in pairs(store.state.sessions) do
    if providers.is_session_agent(sess) and sess.status ~= "stopped" then
      table.insert(matched_agents, sess)
    end
  end
  return matched_agents
end

local function compact_width()
  return math.max(4, tonumber(config.get().compact_width) or 4)
end

local function target_width()
  if store.state.sidebar_compact == true then
    return math.min(compact_width(), math.max(4, vim.o.columns - 15))
  end
  local desired = store.state.sidebar_width or config.get().sidebar_width or 36
  return math.min(desired, math.max(12, vim.o.columns - 15))
end

function M.desired_width()
  return target_width()
end

local function ordered_spaces()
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
  local visited = {}
  local function visit(sp, depth)
    if visited[sp.id] then
      return
    end
    visited[sp.id] = true
    table.insert(ordered, { space = sp, is_child = depth > 0, depth = depth })
    for _, child in ipairs(children_by_parent[sp.id] or {}) do
      visit(child, depth + 1)
    end
  end
  for _, sp in ipairs(store.state.spaces) do
    if not (sp.parent_space_id and space_ids[sp.parent_space_id] and sp.parent_space_id ~= sp.id) then
      visit(sp, 0)
    end
  end
  -- Fallback pass breaks any parent cycles so no Space is ever hidden
  for _, sp in ipairs(store.state.spaces) do
    if not visited[sp.id] then
      visit(sp, 0)
    end
  end
  return ordered
end

local function append_brand_header(lines, meta, extmarks, highlights, width, matched_agents, unmatched)
  local icons = config.get().icons
  local brand = "◈ womni"
  local line_idx = #lines
  local show_collapse = width >= 12
  local compact_cols = show_collapse and { math.max(9, width - 2), width } or nil
  table.insert(lines, brand)
  table.insert(meta, { kind = "brand", key = "brand:womni", compact_cols = compact_cols })
  table.insert(highlights, { line = line_idx, col = 0, end_col = 3, hl = "WomniSplash1" })
  table.insert(highlights, { line = line_idx, col = 4, end_col = 5, hl = "WomniSplash1" })
  table.insert(highlights, { line = line_idx, col = 5, end_col = 6, hl = "WomniSplash2" })
  table.insert(highlights, { line = line_idx, col = 6, end_col = 7, hl = "WomniSplash3" })
  table.insert(highlights, { line = line_idx, col = 7, end_col = 8, hl = "WomniSplash4" })
  table.insert(highlights, { line = line_idx, col = 8, end_col = 9, hl = "WomniSplash5" })

  local n_needs, n_done = 0, 0
  for _, sess in ipairs(matched_agents or {}) do
    if sess.status == "needs_you" then
      n_needs = n_needs + 1
    elseif sess.status == "done" then
      n_done = n_done + 1
    end
  end
  local n_unmatched = unmatched and #unmatched or 0
  local right_txt, right_hl
  if n_needs > 0 or n_unmatched > 0 or n_done > 0 then
    local parts = {}
    if n_needs > 0 then
      table.insert(parts, string.format("%s %d", icons.needs_you or "!", n_needs))
    end
    if n_unmatched > 0 then
      table.insert(parts, string.format("%s %d", icons.warn or "⚠", n_unmatched))
    end
    if n_done > 0 then
      table.insert(parts, string.format("%s %d", icons.done or "✓", n_done))
    end
    right_txt = table.concat(parts, " · ")
    if n_needs > 0 then
      right_hl = "WomniNeedsYou"
    elseif n_unmatched > 0 then
      right_hl = "WomniUnmatchedWarn"
    else
      right_hl = "WomniDone"
    end
  end

  local avail = width - vim.fn.strdisplaywidth(brand) - 1 - (show_collapse and 2 or 0)
  local vt = {}
  local has_badge = right_txt ~= nil and avail >= 3
  if has_badge then
    table.insert(vt, { util.truncate_display(right_txt, avail), right_hl })
  end
  if show_collapse then
    table.insert(vt, { has_badge and " «" or "«", "WomniDim" })
  end
  if #vt > 0 then
    table.insert(extmarks, {
      line = line_idx,
      virt_text = vt,
      virt_text_pos = "right_align",
    })
  end

  local divider = string.rep("─", math.max(4, width))
  table.insert(lines, divider)
  table.insert(meta, { kind = "divider", key = "divider:brand" })
  table.insert(highlights, { line = #lines - 1, col = 0, end_col = #divider, hl = "WomniDim" })
end

local function append_agents_body(lines, meta, extmarks, highlights, width, now_ts, vis, matched_agents, unmatched, opts)
  opts = opts or {}
  local icons = config.get().icons
  local key_prefix = opts.key_prefix or ""
  local compact = opts.compact == true

  -- Pinned Unmatched group
  if #unmatched > 0 then
    if not compact then
      table.insert(lines, "")
      table.insert(meta, { kind = "spacer", key = key_prefix .. "spacer:unmatched" })
    end
    local collapsed = store.state.unmatched_collapsed == true
    local arrow = collapsed and (icons.collapsed or "▸") or (icons.expanded or "▾")
    local gline = string.format("%s Unmatched %d", arrow, #unmatched)
    table.insert(lines, gline)
    table.insert(meta, { kind = "unmatched_group", key = key_prefix .. "group:unmatched" })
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
        table.insert(meta, { kind = "unmatched_item", key = key_prefix .. "unmatched:" .. tostring(item.name), tmux_name = item.name, item = item })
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
      if not compact then
        table.insert(lines, "")
        table.insert(meta, { kind = "spacer", key = key_prefix .. "spacer:" .. grp.key })
      end
      local collapsed = store.state.collapsed_groups[grp.key] == true
      local arrow = collapsed and (icons.collapsed or "▸") or (icons.expanded or "▾")
      local gline = string.format("%s %s %d", arrow, grp.label, #items)
      table.insert(lines, gline)
      table.insert(meta, { kind = "status_group", key = key_prefix .. "group:" .. grp.key, group = grp.key })
      table.insert(highlights, { line = #lines - 1, col = 0, end_col = #gline, hl = grp.hl })

      if not collapsed then
        for _, sess in ipairs(items) do
          if sess.status == "working" then
            last_rendered_working = true
          end
          local pmeta = providers.provider_meta(providers.effective_provider(sess))
          local sp = store.get_space(sess.space_id)
          local sp_name = sp and sp.name or "?"
          local ref_ts = sess.needs_you_since or sess.done_since or sess.working_since or sess.updated_at or sess.created_at
          local age = util.format_age(ref_ts, now_ts)
          local glyph, ghl = status_glyph(sess.status)
          local right_txt = string.format("%s %s", age, glyph)
          local max_left = math.max(8, width - vim.fn.strdisplaywidth(right_txt) - 6)
          local title = M.row_title(sess)
          local vstate = vis[sess.id]
          local prefix, rail_hl, is_focused = visibility_rail(vstate)
          local left_raw = string.format("%s %s · %s", pmeta.icon, sp_name, title)
          local left = prefix .. util.truncate_display(left_raw, max_left)
          table.insert(lines, left)
          table.insert(meta, { kind = "session", key = key_prefix .. "session:" .. sess.id, id = sess.id })
          if rail_hl then
            table.insert(highlights, { line = #lines - 1, col = 0, end_col = #prefix, hl = rail_hl })
          end
          table.insert(extmarks, {
            line = #lines - 1,
            virt_text = { { right_txt, ghl } },
            virt_text_pos = "right_align",
            line_hl_group = is_focused and "WomniFocusedRow" or nil,
          })
        end
      end
    end
  end

  if #matched_agents == 0 and #unmatched == 0 then
    if not compact then
      table.insert(lines, "")
      table.insert(meta, { kind = "spacer", key = key_prefix .. "spacer:empty" })
    end
    local empty = "  No active agents"
    table.insert(lines, empty)
    table.insert(meta, { kind = "empty", key = key_prefix .. "empty" })
    table.insert(highlights, { line = #lines - 1, col = 0, end_col = #empty, hl = "WomniDim" })
  end
end

local function build_agents_lines(width, now_ts)
  local icons = config.get().icons
  local vis = visible_session_map()
  local lines = {}
  local meta = {}
  local extmarks = {}
  local highlights = {}

  local matched_agents = collect_matched_agents()
  local unmatched = store.state.unmatched or {}
  append_brand_header(lines, meta, extmarks, highlights, width, matched_agents, unmatched)
  local warn_parts = {}
  if #unmatched > 0 then
    table.insert(warn_parts, string.format("%s %d unmatched", icons.warn or "⚠", #unmatched))
  end
  if store.state.audit_stale then
    table.insert(warn_parts, string.format("%s stale", icons.warn or "⚠"))
  end

  local header_prefix = string.format("Agents %d", #matched_agents)
  local add_btn = "[+]"
  local switch_sep = " · "
  local switch_lbl = "Spaces"
  local header = header_prefix .. " " .. add_btn .. switch_sep .. switch_lbl
  local btn_start = vim.fn.strdisplaywidth(header_prefix) + 2
  local btn_end = btn_start + 2
  local sw_start = vim.fn.strdisplaywidth(header_prefix .. " " .. add_btn .. switch_sep) + 1
  local sw_end = sw_start + vim.fn.strdisplaywidth(switch_lbl) - 1
  local sw_byte_start = #header_prefix + 1 + #add_btn
  table.insert(lines, header)
  table.insert(meta, { kind = "header", key = "header:agents", add_cols = { btn_start, btn_end }, switch_cols = { sw_start, sw_end } })
  table.insert(highlights, { line = #lines - 1, col = 0, end_col = #header_prefix, hl = "WomniHeader" })
  table.insert(highlights, { line = #lines - 1, col = #header_prefix + 1, end_col = sw_byte_start, hl = "WomniAction" })
  table.insert(highlights, { line = #lines - 1, col = sw_byte_start, end_col = #header, hl = "WomniDim" })
  if #warn_parts > 0 then
    local warn_raw = table.concat(warn_parts, " · ")
    local avail_warn = width - vim.fn.strdisplaywidth(header) - 1
    if avail_warn >= 4 then
      table.insert(extmarks, {
        line = #lines - 1,
        virt_text = { { util.truncate_display(warn_raw, avail_warn), "WomniUnmatchedWarn" } },
        virt_text_pos = "right_align",
      })
    end
  end

  append_agents_body(lines, meta, extmarks, highlights, width, now_ts, vis, matched_agents, unmatched, {
    key_prefix = "",
    compact = false,
  })

  return lines, meta, extmarks, highlights
end

function M.space_counts(space_id)
  local counts = { needs_you = 0, working = 0, done = 0, idle = 0, initial = 0, unknown = 0, stopped = 0 }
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
  if counts.initial > 0 then
    table.insert(parts, string.format("%d initial", counts.initial))
  end
  if counts.unknown > 0 then
    table.insert(parts, string.format("%d unknown", counts.unknown))
  end
  return table.concat(parts, " · ")
end

local function build_spaces_lines(width, now_ts, win_height)
  local icons = config.get().icons
  local vis = visible_session_map()
  local lines = {}
  local meta = {}
  local extmarks = {}
  local highlights = {}

  local matched_agents = collect_matched_agents()
  local unmatched = store.state.unmatched or {}
  append_brand_header(lines, meta, extmarks, highlights, width, matched_agents, unmatched)
  local header_prefix = "Spaces"
  local add_btn = "[+]"
  local switch_sep = " · "
  local switch_lbl = "Agents"
  local header = header_prefix .. " " .. add_btn .. switch_sep .. switch_lbl
  local sw_start = vim.fn.strdisplaywidth(header_prefix .. " " .. add_btn .. switch_sep) + 1
  local sw_end = sw_start + vim.fn.strdisplaywidth(switch_lbl) - 1
  local sw_byte_start = #header_prefix + 1 + #add_btn
  table.insert(lines, header)
  table.insert(meta, { kind = "header", key = "header:spaces", add_cols = { 8, 10 }, switch_cols = { sw_start, sw_end } })
  table.insert(highlights, { line = #lines - 1, col = 0, end_col = #header_prefix, hl = "WomniHeader" })
  table.insert(highlights, { line = #lines - 1, col = #header_prefix + 1, end_col = sw_byte_start, hl = "WomniAction" })
  table.insert(highlights, { line = #lines - 1, col = sw_byte_start, end_col = #header, hl = "WomniDim" })

  local warn_parts = {}
  if #unmatched > 0 then
    table.insert(warn_parts, string.format("%s %d unmatched", icons.warn or "⚠", #unmatched))
  end
  if store.state.audit_stale then
    table.insert(warn_parts, string.format("%s stale", icons.warn or "⚠"))
  end
  if #warn_parts > 0 then
    local warn_raw = table.concat(warn_parts, " · ")
    local avail_warn = width - vim.fn.strdisplaywidth(header) - 1
    if avail_warn >= 4 then
      table.insert(extmarks, {
        line = #lines - 1,
        virt_text = { { util.truncate_display(warn_raw, avail_warn), "WomniUnmatchedWarn" } },
        virt_text_pos = "right_align",
      })
    end
  end

  if #store.state.spaces == 0 then
    table.insert(lines, "")
    table.insert(meta, { kind = "spacer", key = "spacer:no_spaces" })
    local empty = "  [+] New space"
    table.insert(lines, empty)
    table.insert(meta, { kind = "new_space_action", key = "action:new_space" })
    table.insert(highlights, { line = #lines - 1, col = 0, end_col = #empty, hl = "WomniAction" })
  else
    local ordered = ordered_spaces()
    local active_sp = store.get_active_space()
    local active_space_id = active_sp and active_sp.id or nil

    for _, entry in ipairs(ordered) do
      local sp = entry.space
      local depth = entry.depth or 0
      local is_child = entry.is_child
      local indent = is_child and (string.rep("  ", depth) .. "└ ") or ""
      local arrow = sp.collapsed and (icons.collapsed or "▸") or (icons.expanded or "▾")
      local counts = M.space_counts(sp.id)
      local summary = format_space_summary(counts)
      local git_badge = git.format_badge(git.get_status(sp.dir))
      local is_active_space = (active_space_id ~= nil and sp.id == active_space_id)
      local sp_marker = is_active_space and "▌" or " "
      local line_raw = string.format("%s%s%s %s", sp_marker, indent, arrow, sp.name)
      if git_badge ~= "" then
        line_raw = line_raw .. " " .. git_badge
      end
      if summary ~= "" then
        line_raw = line_raw .. " · " .. summary
      end
      local max_sp_width = math.max(8, width - 5)
      local line = util.truncate_display(line_raw, max_sp_width)
      local hl = is_active_space and "WomniSpaceName" or "WomniSpaceInactive"
      if counts.needs_you > 0 then
        hl = "WomniNeedsYou"
      end
      local add_start = math.max(4, width - 2)
      local arrow_end_col = vim.fn.strdisplaywidth(sp_marker .. indent .. arrow) + 1
      table.insert(lines, line)
      table.insert(meta, { kind = "space", key = "space:" .. sp.id, id = sp.id, add_cols = { add_start, width }, arrow_end_col = arrow_end_col })
      if is_active_space then
        table.insert(highlights, { line = #lines - 1, col = 0, end_col = #sp_marker, hl = "WomniVisible" })
      end
      table.insert(highlights, { line = #lines - 1, col = #sp_marker, end_col = #line, hl = hl })
      table.insert(extmarks, {
        line = #lines - 1,
        virt_text = { { "[+]", "WomniAction" } },
        virt_text_pos = "right_align",
      })

      if not sp.collapsed then
        local sessions = store.sessions_in_space(sp.id)
        local title_counts = {}
        for _, s in ipairs(sessions) do
          local t = M.row_title(s)
          title_counts[t] = (title_counts[t] or 0) + 1
        end
        for _, sess in ipairs(sessions) do
          if providers.is_session_agent(sess) and sess.status == "working" then
            last_rendered_working = true
          end
          local pmeta = providers.provider_meta(providers.effective_provider(sess))
          local glyph, ghl = status_glyph(sess.status)
          local is_stopped = (sess.status == "stopped")
          if is_stopped then
            if sess.native_id and sess.native_id ~= "" then
              glyph = icons.resumable or "↺"
            else
              glyph = icons.stopped or "■"
            end
            ghl = "WomniStopped"
          elseif not providers.is_session_agent(sess) then
            glyph = "○"
            ghl = "WomniIdle"
          end
          local title = M.row_title(sess)
          local has_custom_title = (sess.label and sess.label ~= "") or (sess.term_title and sess.term_title ~= "")
          if (not has_custom_title) and (title_counts[title] or 0) > 1 then
            local tag
            if sess.cwd and sess.cwd ~= "" and util.normalize_dir(sess.cwd) ~= util.normalize_dir(sp.dir) then
              tag = vim.fs.basename(sess.cwd)
            elseif sess.native_id and sess.native_id ~= "" then
              tag = sess.native_id:sub(-4)
            else
              tag = tostring(sess.id):sub(-4)
            end
            if tag and tag ~= "" then
              title = title .. " · " .. tag
            end
          end
          local age = util.format_age(sess.updated_at or sess.created_at, now_ts)
          local right_txt = string.format("%s %s", age, glyph)
          local max_left = math.max(8, width - vim.fn.strdisplaywidth(right_txt) - 6 - (is_child and 2 or 0))
          local vstate = vis[sess.id]
          local base_pad = is_child and (" " .. string.rep("  ", depth)) or " "
          local rail, rail_hl, is_focused = visibility_rail(vstate)
          local prefix = base_pad .. rail
          local left_raw = string.format("%s %s", pmeta.icon, title)
          local left = prefix .. util.truncate_display(left_raw, max_left)
          table.insert(lines, left)
          table.insert(meta, { kind = "session", key = "session:" .. sess.id, id = sess.id })
          if rail_hl then
            table.insert(highlights, { line = #lines - 1, col = 0, end_col = #prefix, hl = rail_hl })
          end
          if is_stopped and #left > #prefix then
            table.insert(highlights, { line = #lines - 1, col = #prefix, end_col = #left, hl = "WomniStopped" })
          end
          table.insert(extmarks, {
            line = #lines - 1,
            virt_text = { { right_txt, ghl } },
            virt_text_pos = "right_align",
            line_hl_group = is_focused and "WomniFocusedRow" or nil,
          })
        end
      end
    end
  end

  -- Bottom Herdr-style Agents section
  local b_lines = {}
  local b_meta = {}
  local b_extmarks = {}
  local b_highlights = {}

  local collapsed = store.state.agents_section_collapsed == true
  local has_agents = (#matched_agents > 0 or #unmatched > 0)
  local effective_collapsed = collapsed or (not has_agents)
  local arrow = effective_collapsed and (icons.collapsed or "▸") or (icons.expanded or "▾")
  local section_hdr = string.format("%s Agents %d", arrow, #matched_agents)
  table.insert(b_lines, section_hdr)
  table.insert(b_meta, { kind = "agents_section", key = "section:agents", has_agents = has_agents })
  table.insert(b_highlights, { line = 0, col = 0, end_col = #section_hdr, hl = has_agents and "WomniHeader" or "WomniDim" })

  if effective_collapsed then
    local n_needs, n_working, n_done = 0, 0, 0
    for _, sess in ipairs(matched_agents) do
      if sess.status == "needs_you" then
        n_needs = n_needs + 1
      elseif sess.status == "working" then
        n_working = n_working + 1
      elseif sess.status == "done" then
        n_done = n_done + 1
      end
    end
    local badge_parts = {}
    local badge_hl = "WomniDim"
    if n_needs > 0 then
      table.insert(badge_parts, string.format("%s %d", icons.needs_you or "!", n_needs))
      badge_hl = "WomniNeedsYou"
    end
    if #unmatched > 0 then
      table.insert(badge_parts, string.format("%s %d", icons.warn or "⚠", #unmatched))
      if badge_hl == "WomniDim" then
        badge_hl = "WomniUnmatchedWarn"
      end
    end
    if n_working > 0 then
      local frames = icons.spinner or { "⠋" }
      local spin = frames[((spinner_idx - 1) % #frames) + 1]
      table.insert(badge_parts, string.format("%s %d", spin, n_working))
      if badge_hl == "WomniDim" then
        badge_hl = "WomniWorking"
      end
    end
    if n_done > 0 then
      table.insert(badge_parts, string.format("%s %d", icons.done or "✓", n_done))
      if badge_hl == "WomniDim" then
        badge_hl = "WomniDone"
      end
    end
    if #badge_parts > 0 then
      local badge = table.concat(badge_parts, " · ")
      local avail = width - vim.fn.strdisplaywidth(section_hdr) - 1
      if avail >= 3 then
        table.insert(b_extmarks, {
          line = 0,
          virt_text = { { util.truncate_display(badge, avail), badge_hl } },
          virt_text_pos = "right_align",
        })
      end
    end
  else
    append_agents_body(b_lines, b_meta, b_extmarks, b_highlights, width, now_ts, vis, matched_agents, unmatched, {
      key_prefix = "agent_pane:",
      compact = true,
    })
  end

  local top_count = #lines
  local bottom_count = #b_lines
  local wh = math.max(1, win_height or 24)
  local bottom_slot
  if effective_collapsed then
    bottom_slot = bottom_count
  else
    local target_bottom = math.max(bottom_count, math.max(6, math.min(14, math.floor(wh * 0.35))))
    local max_no_overflow = math.max(bottom_count, wh - top_count - 2)
    bottom_slot = math.min(target_bottom, max_no_overflow)
  end
  local gap = math.max(1, wh - top_count - 1 - bottom_slot)

  for i = 1, gap do
    table.insert(lines, "")
    table.insert(meta, { kind = "spacer", key = "spacer:agents_gap:" .. i })
  end

  local divider = string.rep("─", math.max(4, width))
  table.insert(lines, divider)
  table.insert(meta, { kind = "divider", key = "divider:agents" })
  table.insert(highlights, { line = #lines - 1, col = 0, end_col = #divider, hl = "WomniDim" })

  local base_offset = #lines
  for i = 1, #b_lines do
    table.insert(lines, b_lines[i])
    table.insert(meta, b_meta[i])
  end
  for _, h in ipairs(b_highlights) do
    table.insert(highlights, { line = h.line + base_offset, col = h.col, end_col = h.end_col, hl = h.hl })
  end
  for _, em in ipairs(b_extmarks) do
    table.insert(extmarks, {
      line = em.line + base_offset,
      virt_text = em.virt_text,
      virt_text_pos = em.virt_text_pos,
      line_hl_group = em.line_hl_group,
    })
  end

  local tail = math.max(0, bottom_slot - bottom_count)
  for i = 1, tail do
    table.insert(lines, "")
    table.insert(meta, { kind = "spacer", key = "spacer:agents_tail:" .. i })
  end

  return lines, meta, extmarks, highlights
end

local COMPACT_PRIORITY = {
  needs_you = 1,
  working = 2,
  done = 3,
  idle = 4,
  initial = 5,
  unknown = 6,
}

local function space_top_status(counts)
  if counts.needs_you > 0 then
    return status_glyph("needs_you")
  elseif counts.working > 0 then
    last_rendered_working = true
    return status_glyph("working")
  elseif counts.done > 0 then
    return status_glyph("done")
  elseif counts.idle > 0 then
    return status_glyph("idle")
  elseif counts.initial > 0 then
    return status_glyph("initial")
  elseif counts.unknown > 0 then
    return status_glyph("unknown")
  end
  local icons = config.get().icons
  return icons.idle or "○", "WomniDim"
end

local function build_compact_lines(width, _now_ts, win_height)
  local icons = config.get().icons
  local vis = visible_session_map()
  local lines = {}
  local meta = {}
  local extmarks = {}
  local highlights = {}

  -- Top bar: matches expanded "◈ womni ... «" row so « and » stay in the same spot
  local top_bar = "◈ »"
  table.insert(lines, top_bar)
  table.insert(meta, { kind = "compact_toggle", key = "compact:toggle" })
  table.insert(highlights, { line = 0, col = 0, end_col = 3, hl = "WomniSplash1" })
  table.insert(highlights, { line = 0, col = 4, end_col = #top_bar, hl = "WomniDim" })

  local top_div = string.rep("─", math.max(2, width))
  table.insert(lines, top_div)
  table.insert(meta, { kind = "divider", key = "divider:compact_top" })
  table.insert(highlights, { line = 1, col = 0, end_col = #top_div, hl = "WomniDim" })

  -- Top: Spaces (number 1..9 or · + top status glyph)
  local ordered = ordered_spaces()
  if #ordered == 0 then
    local empty = " +"
    local empty_idx = #lines
    table.insert(lines, empty)
    table.insert(meta, { kind = "new_space_action", key = "action:new_space" })
    table.insert(highlights, { line = empty_idx, col = 0, end_col = #empty, hl = "WomniAction" })
  else
    local active_sp = store.get_active_space()
    local active_space_id = active_sp and active_sp.id or nil
    for idx, entry in ipairs(ordered) do
      local sp = entry.space
      local num_lbl = (idx <= 9) and tostring(idx) or "·"
      local counts = M.space_counts(sp.id)
      local glyph, ghl = space_top_status(counts)
      local line = string.format("%s %s", num_lbl, glyph)
      local line_idx = #lines
      local num_hl = "WomniDim"
      if counts.needs_you > 0 then
        num_hl = "WomniNeedsYou"
      elseif active_space_id ~= nil and sp.id == active_space_id then
        num_hl = "WomniVisible"
      end
      table.insert(lines, line)
      table.insert(meta, { kind = "space", key = "space:" .. sp.id, id = sp.id })
      table.insert(highlights, { line = line_idx, col = 0, end_col = #num_lbl, hl = num_hl })
      table.insert(highlights, { line = line_idx, col = #num_lbl + 1, end_col = #line, hl = ghl })
    end
  end

  -- Bottom: optional compact alert pill + live agents + pinned expand button
  local matched_agents = collect_matched_agents()
  local unmatched = store.state.unmatched or {}
  local n_needs, n_done = 0, 0
  for _, sess in ipairs(matched_agents) do
    if sess.status == "needs_you" then
      n_needs = n_needs + 1
    elseif sess.status == "done" then
      n_done = n_done + 1
    end
  end
  local n_unmatched = #unmatched

  local b_lines = {}
  local b_meta = {}
  local b_extmarks = {}
  local b_highlights = {}

  if n_needs > 0 then
    local txt = string.format("%s%d", icons.needs_you or "!", n_needs)
    table.insert(b_lines, txt)
    table.insert(b_meta, { kind = "compact_alert", key = "compact:alert", action = "next_input" })
    table.insert(b_highlights, { line = #b_lines - 1, col = 0, end_col = #txt, hl = "WomniNeedsYou" })
  elseif n_unmatched > 0 then
    local txt = string.format("%s%d", icons.warn or "⚠", n_unmatched)
    table.insert(b_lines, txt)
    table.insert(b_meta, { kind = "compact_alert", key = "compact:alert", action = "review" })
    table.insert(b_highlights, { line = #b_lines - 1, col = 0, end_col = #txt, hl = "WomniUnmatchedWarn" })
  elseif n_done > 0 then
    local txt = string.format("%s%d", icons.done or "✓", n_done)
    table.insert(b_lines, txt)
    table.insert(b_meta, { kind = "compact_alert", key = "compact:alert", action = "next_done" })
    table.insert(b_highlights, { line = #b_lines - 1, col = 0, end_col = #txt, hl = "WomniDone" })
  end

  table.sort(matched_agents, function(a, b)
    local pa = COMPACT_PRIORITY[a.status or "unknown"] or 6
    local pb = COMPACT_PRIORITY[b.status or "unknown"] or 6
    if pa ~= pb then
      return pa < pb
    end
    local ta = a.needs_you_since or a.done_since or a.working_since or a.updated_at or a.created_at or 0
    local tb = b.needs_you_since or b.done_since or b.working_since or b.updated_at or b.created_at or 0
    if ta ~= tb then
      return ta < tb
    end
    return a.id < b.id
  end)

  for _, sess in ipairs(matched_agents) do
    if sess.status == "working" then
      last_rendered_working = true
    end
    local pmeta = providers.provider_meta(providers.effective_provider(sess))
    local glyph, ghl = status_glyph(sess.status)
    local vstate = vis[sess.id]
    local icon_hl = (vstate == "focused") and "WomniVisible" or ((vstate == "visible") and "WomniHeader" or "WomniDim")
    local line = string.format("%s %s", pmeta.icon, glyph)
    local b_idx = #b_lines
    table.insert(b_lines, line)
    table.insert(b_meta, { kind = "session", key = "agent_pane:session:" .. sess.id, id = sess.id })
    table.insert(b_highlights, { line = b_idx, col = 0, end_col = #pmeta.icon, hl = icon_hl })
    table.insert(b_highlights, { line = b_idx, col = #pmeta.icon + 1, end_col = #line, hl = ghl })
    if vstate == "focused" then
      table.insert(b_extmarks, { line = b_idx, line_hl_group = "WomniFocusedRow" })
    end
  end

  local wh = math.max(1, win_height or 24)
  local top_count = #lines
  local bottom_count = #b_lines
  local foot_rows = math.max(1, bottom_count)
  local target_bottom = math.max(foot_rows, math.min(14, math.floor(wh * 0.35)))
  local max_no_overflow = math.max(foot_rows, wh - top_count - 2)
  local bottom_slot = math.min(target_bottom, max_no_overflow)
  local gap = math.max(1, wh - top_count - 1 - bottom_slot)

  for i = 1, gap do
    table.insert(lines, "")
    table.insert(meta, { kind = "spacer", key = "spacer:compact_gap:" .. i })
  end

  local divider = string.rep("─", math.max(2, width))
  table.insert(lines, divider)
  table.insert(meta, { kind = "divider", key = "divider:compact" })
  table.insert(highlights, { line = #lines - 1, col = 0, end_col = #divider, hl = "WomniDim" })

  local base_offset = #lines
  for i = 1, #b_lines do
    table.insert(lines, b_lines[i])
    table.insert(meta, b_meta[i])
  end
  for _, h in ipairs(b_highlights) do
    table.insert(highlights, { line = h.line + base_offset, col = h.col, end_col = h.end_col, hl = h.hl })
  end
  for _, em in ipairs(b_extmarks) do
    table.insert(extmarks, { line = em.line + base_offset, line_hl_group = em.line_hl_group })
  end

  local tail = math.max(0, bottom_slot - bottom_count)
  for i = 1, tail do
    table.insert(lines, "")
    table.insert(meta, { kind = "spacer", key = "spacer:compact_tail:" .. i })
  end

  return lines, meta, extmarks, highlights
end

function M.has_clickable_row(line, col)
  local item = row_meta[line]
  if not item then
    return false
  end
  if item.kind == "header" then
    if not col then
      return false
    end
    if item.add_cols and col >= item.add_cols[1] and col <= item.add_cols[2] then
      return true
    end
    if item.switch_cols and col >= item.switch_cols[1] and col <= item.switch_cols[2] then
      return true
    end
    return false
  end
  return item.kind == "brand"
    or item.kind == "compact_toggle"
    or item.kind == "compact_alert"
    or item.kind == "session"
    or item.kind == "space"
    or item.kind == "new_space_action"
    or (item.kind == "agents_section" and item.has_agents ~= false)
    or item.kind == "unmatched_item"
    or item.kind == "unmatched_group"
    or item.kind == "status_group"
end

function M.has_right_clickable_row(_line)
  return true
end

function M.right_click_line(win, line, opts)
  local item = (line and line >= 1) and row_meta[line] or nil
  if item then
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_set_cursor, win, { line, 0 })
    end
    if item.key then
      selected_key = item.key
    end
  else
    item = { kind = "sidebar" }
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
  if item.kind == "brand" then
    if col and item.compact_cols and col >= item.compact_cols[1] and callbacks.toggle_compact then
      callbacks.toggle_compact()
      return true
    elseif callbacks.open_menu then
      callbacks.open_menu()
      return true
    end
    return false
  elseif item.kind == "compact_toggle" and callbacks.toggle_compact then
    callbacks.toggle_compact()
    return true
  elseif item.kind == "compact_alert" then
    if item.action == "next_input" and callbacks.next_input then
      callbacks.next_input()
      return true
    elseif item.action == "next_done" and callbacks.next_done then
      callbacks.next_done()
      return true
    elseif item.action == "review" and callbacks.open_review then
      callbacks.open_review()
      return true
    end
    return false
  elseif item.kind == "header" then
    if col and item.switch_cols and col >= item.switch_cols[1] and col <= item.switch_cols[2] then
      if callbacks.toggle_view then
        callbacks.toggle_view()
        return true
      end
      return false
    end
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
    if item.arrow_end_col and col and col <= item.arrow_end_col then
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
  elseif item.kind == "agents_section" then
    if item.has_agents == false then
      return false
    end
    store.state.agents_section_collapsed = not store.state.agents_section_collapsed
    store.save()
    M.render()
    return true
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
    elseif item.kind == "agents_section" then
      if item.has_agents ~= false then
        store.state.agents_section_collapsed = not store.state.agents_section_collapsed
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

  map("c", function()
    if callbacks.toggle_compact then
      callbacks.toggle_compact()
    end
  end, "Toggle compact sidebar rail")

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
  vim.b[buf].minianimate_disable = true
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
            if #vim.api.nvim_list_tabpages() >= 1 then
              is_open = true
              M.sync_tab(vim.api.nvim_get_current_tabpage())
              ensure_timer()
            end
          else
            -- User manually closed sidebar (:q / <C-w>c); close mirrored sidebars elsewhere too
            closing_guard = true
            for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
              local win = M.find_win_in_tab(tab)
              if win and vim.api.nvim_win_is_valid(win) and count_non_floating_wins(tab) > 1 then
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

function M.ensure_width(win)
  if not is_open or sync_guard then
    return false
  end
  win = win or M.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local tab = vim.api.nvim_win_get_tabpage(win)
  if count_non_floating_wins(tab) <= 1 then
    return false
  end
  local w = vim.api.nvim_win_get_width(win)
  local safe_width = target_width()
  if store.state.sidebar_compact == true then
    if w >= safe_width then
      return false
    end
  elseif w >= MIN_SIDEBAR_WIDTH then
    return false
  end
  if safe_width <= w then
    return false
  end
  set_win_widths_quietly({ win }, safe_width)
  M.render()
  return true
end

function M.on_win_resized()
  if not is_open or sync_guard then
    return
  end
  local win = M.find_win_in_tab(vim.api.nvim_get_current_tabpage())
  if win and vim.api.nvim_win_is_valid(win) then
    local w = vim.api.nvim_win_get_width(win)
    local h = vim.api.nvim_win_get_height(win)
    if store.state.sidebar_compact == true then
      if w < compact_width() then
        M.ensure_width(win)
        vim.schedule(function()
          M.ensure_width()
        end)
        return
      end
      if vim.uv.hrtime() < programmatic_resize_until then
        if w ~= last_rendered_width or h ~= last_rendered_height then
          M.render()
        end
        return
      end
      if w ~= last_rendered_width or h ~= last_rendered_height then
        M.render()
      end
      return
    end
    if vim.uv.hrtime() < programmatic_resize_until then
      if w ~= last_rendered_width or h ~= last_rendered_height then
        M.render()
      end
      return
    end
    if w < MIN_SIDEBAR_WIDTH then
      M.ensure_width(win)
      vim.schedule(function()
        M.ensure_width()
      end)
      return
    end
    local persisted = false
    if w >= MIN_SIDEBAR_WIDTH and w ~= store.state.sidebar_width then
      store.state.sidebar_width = w
      for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
        local other = M.find_win_in_tab(tab)
        if other and other ~= win and vim.api.nvim_win_is_valid(other) then
          pcall(vim.api.nvim_win_set_width, other, w)
        end
      end
      persisted = true
    end
    if w ~= last_rendered_width or h ~= last_rendered_height then
      M.render()
    end
    if persisted then
      schedule_resize_save()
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
  local win_height = (cur_win and vim.api.nvim_win_is_valid(cur_win))
    and vim.api.nvim_win_get_height(cur_win)
    or math.max(20, vim.o.lines - 4)
  last_rendered_width = width
  last_rendered_height = win_height
  last_rendered_working = false

  local now_ts = util.now()
  local lines, meta, extmarks, highlights
  if store.state.sidebar_compact == true then
    lines, meta, extmarks, highlights = build_compact_lines(width, now_ts, win_height)
  elseif store.state.sidebar_view == "spaces" then
    lines, meta, extmarks, highlights = build_spaces_lines(width, now_ts, win_height)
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
    local em_opts = {}
    if em.virt_text then
      em_opts.virt_text = em.virt_text
      em_opts.virt_text_pos = em.virt_text_pos
    end
    if em.line_hl_group then
      em_opts.line_hl_group = em.line_hl_group
    end
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, em.line, 0, em_opts)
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
    local safe_width = target_width()
    local existing = M.find_win_in_tab(tab)
    if existing then
      local buf = ensure_buf()
      if vim.api.nvim_win_get_buf(existing) ~= buf then
        vim.api.nvim_win_set_buf(existing, buf)
      end
      if vim.api.nvim_win_get_width(existing) ~= safe_width then
        set_win_widths_quietly({ existing }, safe_width)
      end
      apply_sidebar_win_opts(existing)
      M.render()
      return
    end
    local prev_win = vim.api.nvim_get_current_win()
    local buf = ensure_buf()
    local ok_open, sb_win = pcall(vim.api.nvim_open_win, buf, false, {
      split = "left",
      win = -1,
      width = safe_width,
    })
    if not ok_open or not sb_win then
      return
    end
    apply_sidebar_win_opts(sb_win)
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
  if store.state.sidebar_view == "spaces" then
    git.refresh_spaces(function()
      if is_open then
        M.render()
      end
    end)
  end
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
    if win and vim.api.nvim_win_is_valid(win) and count_non_floating_wins(tab) > 1 then
      pcall(vim.api.nvim_win_close, win, true)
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

function M.toggle_compact()
  store.state.sidebar_compact = not (store.state.sidebar_compact == true)
  store.save()
  if is_open then
    local safe_width = target_width()
    local wins = {}
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
      local win = M.find_win_in_tab(tab)
      if win and vim.api.nvim_win_is_valid(win) then
        table.insert(wins, win)
      end
    end
    set_win_widths_quietly(wins, safe_width)
    M.render()
  end
end

function M.toggle_view()
  if store.state.sidebar_view == "agents" then
    store.state.sidebar_view = "spaces"
    git.refresh_spaces(function()
      if is_open then
        M.render()
      end
    end)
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
  stop_resize_timer()
  stop_mini_anim_timer()
  programmatic_resize_until = 0
  vim.api.nvim_clear_autocmds({ group = sb_augroup })
  is_open = false
  row_meta = {}
  selected_key = nil
  spinner_idx = 1
  last_rendered_working = false
  last_rendered_width = nil
  last_rendered_height = nil
  if sidebar_buf and vim.api.nvim_buf_is_valid(sidebar_buf) then
    pcall(vim.api.nvim_buf_delete, sidebar_buf, { force = true })
  end
  sidebar_buf = nil
end

return M
