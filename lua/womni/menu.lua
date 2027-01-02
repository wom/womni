local actions = require("womni.actions")
local git = require("womni.git")
local providers = require("womni.providers")
local sidebar = require("womni.sidebar")
local spaces = require("womni.spaces")
local status = require("womni.status")
local store = require("womni.store")
local util = require("womni.util")

local M = {}

local ctx_ns = vim.api.nvim_create_namespace("womni_context_menu")

local current_win = nil
local last_pre_menu = nil

function M.close(opts)
  opts = opts or {}
  local pre = last_pre_menu
  local win = current_win
  last_pre_menu = nil
  current_win = nil
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_close, win, true)
  end
  if opts.restore_mode and pre and pre.win and vim.api.nvim_win_is_valid(pre.win) then
    if pre.mode == "t" then
      pcall(vim.api.nvim_set_current_win, pre.win)
      pcall(vim.cmd, "startinsert")
    end
  end
end

function M.is_open()
  return current_win ~= nil and vim.api.nvim_win_is_valid(current_win)
end

local function clamp_dims(desired_w, desired_h)
  local max_vw = math.max(1, vim.o.columns - 2)
  local max_vh = math.max(1, vim.o.lines - 3)
  return math.min(desired_w, max_vw), math.min(desired_h, max_vh)
end

local function open_action_menu(spec)
  local title = spec.title or " Actions "
  local meta_lines = spec.meta_lines or {}
  local entries = spec.entries or {}
  local opts = spec.opts or {}
  local restore_on_esc = spec.restore_on_esc == true

  local lines = {}
  local row_actions = {}
  local bindings = {}
  local max_w = math.max(spec.min_w or 24, vim.fn.strdisplaywidth(title) + 2)
  local first_action_row = 1
  local meta_end = 0
  if #meta_lines > 0 then
    for _, ml in ipairs(meta_lines) do
      table.insert(lines, ml)
      local w = vim.fn.strdisplaywidth(ml) + 2
      if w > max_w then
        max_w = w
      end
    end
    meta_end = #lines
    table.insert(lines, "")
    first_action_row = #lines + 1
  end
  for _, e in ipairs(entries) do
    if e.sep then
      table.insert(lines, "")
    else
      local line = string.format(" [%s] %s", e.key, e.label)
      table.insert(lines, line)
      row_actions[#lines] = e.fn
      bindings[e.key] = e.fn
      local w = vim.fn.strdisplaywidth(line) + 2
      if w > max_w then
        max_w = w
      end
    end
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "womni_menu"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  if meta_end > 0 then
    vim.api.nvim_buf_clear_namespace(buf, ctx_ns, 0, -1)
    for i = 0, meta_end - 1 do
      pcall(vim.api.nvim_buf_add_highlight, buf, ctx_ns, "WomniDim", i, 0, -1)
    end
  end

  local width, height = clamp_dims(max_w, #lines)
  local anchor_row = (opts.screenrow and opts.screenrow > 0) and opts.screenrow or math.floor((vim.o.lines - height) / 2)
  local anchor_col = (opts.screencol and opts.screencol > 0) and opts.screencol or math.floor((vim.o.columns - width) / 2)
  local row = math.max(0, math.min(anchor_row, math.max(0, vim.o.lines - height - 2)))
  local col = math.max(0, math.min(anchor_col, math.max(0, vim.o.columns - width - 2)))

  local ok_win, win = pcall(vim.api.nvim_open_win, buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = "rounded",
    title = title,
    title_pos = "left",
  })
  if not ok_win or not win then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    return nil, nil
  end
  vim.wo[win][0].cursorline = true
  pcall(vim.api.nvim_win_set_cursor, win, { first_action_row, 0 })

  current_win = win
  local fired = false

  local function run_fn(fn)
    if fired or current_win ~= win or not fn then
      return
    end
    fired = true
    M.close()
    fn()
  end

  for key, fn in pairs(bindings) do
    vim.keymap.set("n", key, function()
      run_fn(fn)
    end, { buffer = buf, silent = true, nowait = true })
  end

  vim.keymap.set("n", "<CR>", function()
    if current_win ~= win or not vim.api.nvim_win_is_valid(win) then
      return
    end
    local r = vim.api.nvim_win_get_cursor(win)[1]
    run_fn(row_actions[r])
  end, { buffer = buf, silent = true, nowait = true })

  vim.keymap.set("n", "<LeftMouse>", function()
    local pos = vim.fn.getmousepos()
    if pos and pos.winid == win and pos.line and row_actions[pos.line] then
      local line_nr = pos.line
      vim.schedule(function()
        run_fn(row_actions[line_nr])
      end)
      return ""
    end
    return "<LeftMouse>"
  end, { buffer = buf, expr = true, silent = true, nowait = true })

  local close_opts = restore_on_esc and { restore_mode = true } or nil
  vim.keymap.set("n", "<Esc>", function() M.close(close_opts) end, { buffer = buf, silent = true, nowait = true })
  vim.keymap.set("n", "q", function() M.close(close_opts) end, { buffer = buf, silent = true, nowait = true })

  vim.api.nvim_create_autocmd("BufLeave", {
    buffer = buf,
    once = true,
    callback = function()
      if current_win == win then
        M.close()
      end
    end,
  })

  return win, buf
end

local function format_space_counts(space_id)
  local c = sidebar.space_counts(space_id)
  local parts = {}
  if c.needs_you > 0 then table.insert(parts, string.format("%d needs you", c.needs_you)) end
  if c.working > 0 then table.insert(parts, string.format("%d working", c.working)) end
  if c.done > 0 then table.insert(parts, string.format("%d done", c.done)) end
  if c.initial > 0 then table.insert(parts, string.format("%d initial", c.initial)) end
  if c.unknown > 0 then table.insert(parts, string.format("%d unknown", c.unknown)) end
  return table.concat(parts, " · ")
end

function M.open(pre_menu_override)
  if M.is_open() then
    M.close({ restore_mode = true })
    return nil, nil
  end

  local pre_menu = pre_menu_override or {
    win = vim.api.nvim_get_current_win(),
    buf = vim.api.nvim_get_current_buf(),
    mode = vim.api.nvim_get_mode().mode,
  }
  if pre_menu.mode == "t" or pre_menu.mode == "i" then
    pcall(vim.cmd, "stopinsert")
  end
  last_pre_menu = pre_menu

  local next_in = status.next_needs_you()
  local next_dn = status.next_done()
  local origin = status.get_triage_origin()
  local active_sp = store.get_active_space()
  local origin_preview = "none"
  if origin and origin.space_id then
    local osp = store.get_space(origin.space_id)
    origin_preview = osp and osp.name or origin.space_id
  end

  local lines = {}
  local bindings = {}

  table.insert(lines, "Attention")
  table.insert(lines, string.format("  [n] Next needing you   %s", next_in and actions.session_preview(next_in) or "(none)"))
  bindings["n"] = function() actions.next_input({ origin_override = pre_menu }) end
  table.insert(lines, string.format("  [d] Next done          %s", next_dn and actions.session_preview(next_dn) or "(none)"))
  bindings["d"] = function() actions.next_done({ origin_override = pre_menu }) end
  table.insert(lines, string.format("  [b] Back               %s", origin_preview))
  bindings["b"] = function() actions.back() end
  table.insert(lines, "  [g] Goto Space / session")
  bindings["g"] = function() actions.goto_picker() end

  table.insert(lines, "")
  table.insert(lines, "Spaces")
  for idx, sp in ipairs(store.state.spaces) do
    if idx <= 9 then
      local key = tostring(idx)
      local summary = format_space_counts(sp.id)
      table.insert(lines, string.format("  [%s] %-16s %s", key, util.truncate_display(sp.name, 16), summary))
      local sid = sp.id
      bindings[key] = function() actions.select_space(sid) end
    end
  end
  table.insert(lines, "  [N] New space")
  bindings["N"] = function() actions.new_space() end

  table.insert(lines, "")
  local cur_name = active_sp and (active_sp.name .. " · " .. util.short_dir(active_sp.dir)) or "none"
  table.insert(lines, string.format("Current Space (%s)", cur_name))
  table.insert(lines, "  [c] Start Codex   [p] Start Copilot   [l] Start Claude")
  table.insert(lines, "  [a] Start agy     [t] Start Shell     [C] Resume Copilot")
  table.insert(lines, "  [x] Stop session  [f] Forget          [R] Rename space")
  table.insert(lines, "  [D] Change dir    [X] Delete space")
  bindings["c"] = function() actions.start_provider("codex") end
  bindings["p"] = function() actions.start_provider("copilot") end
  bindings["l"] = function() actions.start_provider("claude") end
  bindings["C"] = function() actions.resume_copilot_session() end
  bindings["a"] = function() actions.start_provider("agy") end
  bindings["t"] = function() actions.start_provider("shell") end
  bindings["R"] = function() actions.rename_space() end
  bindings["D"] = function() actions.set_space_dir() end
  bindings["X"] = function() actions.delete_space() end

  local cur_sid = nil
  local cur_buf = nil
  if pre_menu.win and sidebar.is_sidebar_win(pre_menu.win) then
    local item = sidebar.current_item()
    if item and item.kind == "session" then
      cur_sid = item.id
    end
    if active_sp and active_sp.last_win and vim.api.nvim_win_is_valid(active_sp.last_win) then
      cur_buf = vim.api.nvim_win_get_buf(active_sp.last_win)
    end
  elseif pre_menu.buf and vim.api.nvim_buf_is_valid(pre_menu.buf) then
    cur_buf = pre_menu.buf
  end

  local zoom_lbl = (active_sp and spaces.is_zoomed(active_sp)) and "Unzoom pane" or "Zoom pane"
  local compact_lbl = (store.state.sidebar_compact == true) and "Expand sidebar" or "Minify sidebar"
  local pt_on = cur_buf and vim.api.nvim_buf_is_valid(cur_buf) and vim.b[cur_buf].womni_right_click_passthrough == true
  local pt_lbl = pt_on and "Intercept right-clicks" or "Right-click passthrough"

  table.insert(lines, "")
  table.insert(lines, "UI / Host")
  table.insert(lines, string.format("  [s] Toggle sidebar   [v] Switch view (%s)   [r] Review sessions", store.state.sidebar_view))
  table.insert(lines, string.format("  [M] %-16s [z] %-16s [P] %s", compact_lbl, zoom_lbl, pt_lbl))
  table.insert(lines, "  [L] Scrollback       [q/<Esc>] Close")
  bindings["x"] = function() actions.stop_current(cur_sid) end
  bindings["f"] = function() actions.forget_stopped(cur_sid) end
  bindings["s"] = function() actions.toggle_sidebar() end
  bindings["M"] = function() actions.toggle_compact() end
  bindings["v"] = function() actions.toggle_view() end
  bindings["r"] = function() actions.open_review() end
  bindings["z"] = function() actions.toggle_zoom() end
  bindings["P"] = function() actions.toggle_right_click_passthrough(cur_buf) end
  bindings["L"] = function() actions.scrollback(cur_sid) end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "womni_menu"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  local max_w = 56
  for _, l in ipairs(lines) do
    local w = vim.fn.strdisplaywidth(l) + 2
    if w > max_w then
      max_w = w
    end
  end
  local width, height = clamp_dims(max_w, #lines)
  local row = math.max(0, math.floor((vim.o.lines - height) / 2))
  local col = math.max(0, math.floor((vim.o.columns - width) / 2))

  local ok_win, win = pcall(vim.api.nvim_open_win, buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = "rounded",
    title = " Womni ",
    title_pos = "center",
  })
  if not ok_win or not win then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    return nil, nil
  end

  current_win = win
  local fired = false

  for key, fn in pairs(bindings) do
    vim.keymap.set("n", key, function()
      if fired or current_win ~= win then
        return
      end
      fired = true
      M.close()
      fn()
    end, { buffer = buf, silent = true, nowait = true })
  end

  vim.keymap.set("n", "<Esc>", function() M.close({ restore_mode = true }) end, { buffer = buf, silent = true, nowait = true })
  vim.keymap.set("n", "q", function() M.close({ restore_mode = true }) end, { buffer = buf, silent = true, nowait = true })

  vim.api.nvim_create_autocmd("BufLeave", {
    buffer = buf,
    once = true,
    callback = function()
      if current_win == win then
        M.close()
      end
    end,
  })

  return win, buf
end

function M.open_context(item, opts)
  opts = opts or {}
  if not item then
    return nil, nil
  end
  M.close()

  local entries = {}
  local meta_lines = {}
  local title = " Actions "
  if item.kind == "space" then
    local sp = store.get_space(item.id)
    if not sp then
      return nil, nil
    end
    title = " " .. util.truncate_display(sp.name, 24) .. " "
    local dir_display = util.short_dir(sp.dir)
    if not util.dir_exists(sp.dir) then
      dir_display = dir_display .. " (missing)"
    end
    local sess_count = #store.sessions_in_space(sp.id)
    local age = util.format_age(sp.created_at)
    meta_lines = {
      string.format(" Dir:  %s", util.truncate_display(dir_display, 42)),
      string.format(" Info: %d session(s) · created %s ago", sess_count, age),
    }
    local fold_label = sp.collapsed and "Expand" or "Collapse"
    entries = {
      { key = "r", label = "Rename space", fn = function() actions.rename_space(sp.id) end },
      { key = "d", label = "Change directory", fn = function() actions.set_space_dir(sp.id) end },
      { key = "o", label = "Switch to space", fn = function() actions.select_space(sp.id) end },
      { key = "z", label = fold_label, fn = function()
        sp.collapsed = not sp.collapsed
        store.save()
        sidebar.render()
      end },
      { sep = true },
      { key = "c", label = "Start Codex", fn = function()
        actions.select_space(sp.id)
        actions.start_provider("codex")
      end },
      { key = "p", label = "Start Copilot", fn = function()
        actions.select_space(sp.id)
        actions.start_provider("copilot")
      end },
      { key = "C", label = "Resume Copilot...", fn = function()
        actions.resume_copilot_session(sp.id)
      end },
      { key = "l", label = "Start Claude", fn = function()
        actions.select_space(sp.id)
        actions.start_provider("claude")
      end },
      { key = "a", label = "Start agy", fn = function()
        actions.select_space(sp.id)
        actions.start_provider("agy")
      end },
      { key = "t", label = "Start Shell", fn = function()
        actions.select_space(sp.id)
        actions.start_provider("shell")
      end },
    }
    if git.is_git_repo_fast(sp.dir) then
      table.insert(entries, { sep = true })
      table.insert(entries, { key = "w", label = "New worktree...", fn = function() actions.new_worktree(sp.id) end })
      table.insert(entries, { key = "W", label = "Open worktree...", fn = function() actions.open_worktree(sp.id) end })
    end
    table.insert(entries, { sep = true })
    table.insert(entries, { key = "X", label = "Delete space", fn = function() actions.delete_space(sp.id) end })
    if sp.is_worktree then
      table.insert(entries, { key = "K", label = "Delete worktree checkout...", fn = function() actions.delete_worktree_checkout(sp.id) end })
    end
    table.insert(entries, { key = "m", label = "Main menu", fn = function() M.open() end })
  elseif item.kind == "session" then
    local sess = store.get_session(item.id)
    if not sess then
      return nil, nil
    end
    title = " " .. util.truncate_display(sidebar.row_title(sess), 24) .. " "
    local pmeta = providers.provider_meta(providers.effective_provider(sess))
    local dir_display = util.short_dir(sess.cwd)
    if not util.dir_exists(sess.cwd) then
      dir_display = dir_display .. " (missing)"
    end
    meta_lines = {
      string.format(" Dir:    %s", util.truncate_display(dir_display, 40)),
      string.format(" Status: %s · %s", tostring(sess.status or "unknown"), pmeta.label),
    }
    if sess.native_id and sess.native_id ~= "" then
      table.insert(meta_lines, string.format(" Conv:   %s", util.truncate_display(sess.native_id, 40)))
    end
    local open_label = (sess.status == "stopped") and "Resume session" or "Open session"
    entries = {
      { key = "o", label = open_label, fn = function() actions.open_session(sess.id) end },
      { key = "v", label = "Open in vertical split", fn = function()
        actions.open_session(sess.id, { force_split = true, split_cmd = "rightbelow vsplit" })
      end },
      { key = "s", label = "Open in horizontal split", fn = function()
        actions.open_session(sess.id, { force_split = true, split_cmd = "rightbelow split" })
      end },
      { key = "r", label = "Rename session", fn = function() actions.rename_session(sess.id) end },
    }
    if sess.bufnr and vim.api.nvim_buf_is_valid(sess.bufnr) and vim.b[sess.bufnr].womni_right_click_passthrough == true then
      table.insert(entries, { key = "m", label = "Intercept right-clicks", fn = function()
        actions.toggle_right_click_passthrough(sess.bufnr)
      end })
    end
    if sess.status == "stopped" then
      table.insert(entries, { key = "f", label = "Forget stopped", fn = function() actions.forget_stopped(sess.id) end })
    else
      table.insert(entries, { key = "L", label = "Scrollback", fn = function() actions.scrollback(sess.id) end })
      table.insert(entries, { key = "x", label = "Stop session", fn = function() actions.stop_current(sess.id) end })
    end
    table.insert(entries, { sep = true })
    table.insert(entries, { key = "m", label = "Main menu", fn = function() M.open() end })
  else
    title = " Sidebar "
    if item.kind == "status_group" and item.group then
      local collapsed = store.state.collapsed_groups[item.group] == true
      table.insert(entries, {
        key = "z",
        label = collapsed and "Expand group" or "Collapse group",
        fn = function()
          store.state.collapsed_groups[item.group] = not collapsed
          store.save()
          sidebar.render()
        end,
      })
      table.insert(entries, { sep = true })
    elseif item.kind == "agents_section" and item.has_agents ~= false then
      local collapsed = store.state.agents_section_collapsed == true
      table.insert(entries, {
        key = "z",
        label = collapsed and "Expand Agents section" or "Collapse Agents section",
        fn = function()
          store.state.agents_section_collapsed = not collapsed
          store.save()
          sidebar.render()
        end,
      })
      table.insert(entries, { sep = true })
    elseif item.kind == "unmatched_group" then
      local collapsed = store.state.unmatched_collapsed == true
      table.insert(entries, {
        key = "z",
        label = collapsed and "Expand unmatched" or "Collapse unmatched",
        fn = function()
          store.state.unmatched_collapsed = not collapsed
          store.save()
          sidebar.render()
        end,
      })
      table.insert(entries, { sep = true })
    end
    table.insert(entries, {
      key = "v",
      label = (store.state.sidebar_view == "spaces") and "Switch to Agents view" or "Switch to Spaces view",
      fn = function() actions.toggle_view() end,
    })
    table.insert(entries, {
      key = "c",
      label = (store.state.sidebar_compact == true) and "Expand sidebar" or "Minify sidebar (rail)",
      fn = function() actions.toggle_compact() end,
    })
    table.insert(entries, { key = "N", label = "New space", fn = function() actions.new_space() end })
    table.insert(entries, {
      key = "a",
      label = "New session...",
      fn = function()
        M.open_new_session(nil, { include_new_space = true, screenrow = opts.screenrow, screencol = opts.screencol })
      end,
    })
    table.insert(entries, { key = "r", label = "Review sessions", fn = function() actions.open_review() end })
    table.insert(entries, { sep = true })
    table.insert(entries, { key = "m", label = "Main menu", fn = function() M.open() end })
  end

  return open_action_menu({
    title = title,
    meta_lines = meta_lines,
    entries = entries,
    opts = opts,
    min_w = 24,
  })
end

function M.open_new_session(space_id, opts)
  opts = opts or {}
  local sp = (space_id ~= nil) and store.get_space(space_id) or store.get_active_space()
  M.close()

  local function start_in_space(provider)
    if sp and store.state.active_space_id ~= sp.id then
      actions.select_space(sp.id)
    end
    actions.start_provider(provider)
  end

  local title = sp and (" New session (" .. util.truncate_display(sp.name, 20) .. ") ") or " New session "
  local entries = {
    { key = "c", label = "Start Codex", fn = function() start_in_space("codex") end },
    { key = "p", label = "Start Copilot", fn = function() start_in_space("copilot") end },
    { key = "C", label = "Resume Copilot...", fn = function() actions.resume_copilot_session(sp and sp.id or nil) end },
    { key = "l", label = "Start Claude", fn = function() start_in_space("claude") end },
    { key = "a", label = "Start agy", fn = function() start_in_space("agy") end },
    { key = "t", label = "Start Shell", fn = function() start_in_space("shell") end },
  }
  if opts.include_new_space or not sp then
    table.insert(entries, { sep = true })
    table.insert(entries, { key = "N", label = "New space", fn = function() actions.new_space() end })
  end

  return open_action_menu({
    title = title,
    entries = entries,
    opts = opts,
    min_w = 24,
  })
end

function M.open_split_picker(space_id, opts)
  opts = opts or {}
  local sp = (space_id ~= nil) and store.get_space(space_id) or store.get_active_space()
  local split_cmd = opts.split_cmd or "rightbelow vsplit"
  local target_win = opts.target_win
  local saved_pre = opts.pre_menu
  M.close()
  if saved_pre then
    last_pre_menu = saved_pre
  end

  local title = (split_cmd == "rightbelow split") and " Split down " or " Split right "
  local entries = {}

  if sp then
    local hidden = {}
    for _, sess in ipairs(store.sessions_in_space(sp.id)) do
      local visible = false
      if sp.tabpage and vim.api.nvim_tabpage_is_valid(sp.tabpage) and sess.bufnr and vim.api.nvim_buf_is_valid(sess.bufnr) then
        visible = spaces.find_win_with_buf(sp.tabpage, sess.bufnr) ~= nil
      end
      if not visible then
        table.insert(hidden, sess)
      end
    end
    for idx, sess in ipairs(hidden) do
      if idx > 9 then
        break
      end
      local pmeta = providers.provider_meta(providers.effective_provider(sess))
      local st_suffix = (sess.status == "stopped") and " (stopped)" or ""
      local label = string.format("%s %s%s", pmeta.icon, sidebar.row_title(sess), st_suffix)
      local sid = sess.id
      table.insert(entries, {
        key = tostring(idx),
        label = label,
        fn = function()
          actions.open_session(sid, {
            force_split = true,
            split_cmd = split_cmd,
            target_win = target_win,
          })
        end,
      })
    end
    if #entries > 0 then
      table.insert(entries, { sep = true })
    end
  end

  local function start_split(provider)
    actions.start_provider(provider, nil, {
      space = sp,
      force_split = true,
      split_cmd = split_cmd,
      target_win = target_win,
    })
  end

  table.insert(entries, { key = "c", label = "New Codex", fn = function() start_split("codex") end })
  table.insert(entries, { key = "p", label = "New Copilot", fn = function() start_split("copilot") end })
  table.insert(entries, { key = "C", label = "Resume Copilot...", fn = function()
    actions.resume_copilot_session(sp and sp.id or nil, {
      force_split = true,
      split_cmd = split_cmd,
      target_win = target_win,
    })
  end })
  table.insert(entries, { key = "l", label = "New Claude", fn = function() start_split("claude") end })
  table.insert(entries, { key = "a", label = "New agy", fn = function() start_split("agy") end })
  table.insert(entries, { key = "t", label = "New Shell", fn = function() start_split("shell") end })

  return open_action_menu({
    title = title,
    entries = entries,
    opts = opts,
    min_w = 26,
    restore_on_esc = true,
  })
end

function M.open_pane_context(win, opts)
  opts = opts or {}
  if not win or not vim.api.nvim_win_is_valid(win) then
    return nil, nil
  end
  M.close()
  if opts.pre_menu then
    last_pre_menu = opts.pre_menu
  end

  local buf = vim.api.nvim_win_get_buf(win)
  local tab = vim.api.nvim_win_get_tabpage(win)
  local sp = store.get_space_by_tabpage(tab) or store.get_active_space()
  local sess = store.get_session_by_bufnr(buf)
  local mains = spaces.main_windows(tab)
  local is_zoomed = sp and spaces.is_zoomed(sp) or false
  local passthrough = vim.b[buf].womni_right_click_passthrough == true

  local title = sess and (" " .. util.truncate_display(sidebar.row_title(sess), 24) .. " ") or " Pane "
  local meta_lines = {}
  if sess then
    local pmeta = providers.provider_meta(providers.effective_provider(sess))
    table.insert(meta_lines, string.format(" %s · %s", pmeta.label, tostring(sess.status or "unknown")))
  end

  local entries = {}
  if sess then
    table.insert(entries, { key = "r", label = "Rename", fn = function() actions.rename_session(sess.id) end })
  end
  table.insert(entries, { key = "v", label = "Split right", fn = function()
    M.open_split_picker(sp and sp.id or nil, {
      target_win = win,
      split_cmd = "rightbelow vsplit",
      screenrow = opts.screenrow,
      screencol = opts.screencol,
      pre_menu = opts.pre_menu,
    })
  end })
  table.insert(entries, { key = "s", label = "Split down", fn = function()
    M.open_split_picker(sp and sp.id or nil, {
      target_win = win,
      split_cmd = "rightbelow split",
      screenrow = opts.screenrow,
      screencol = opts.screencol,
      pre_menu = opts.pre_menu,
    })
  end })
  if #mains > 1 or is_zoomed then
    table.insert(entries, { key = "z", label = is_zoomed and "Unzoom" or "Zoom", fn = function()
      actions.toggle_zoom(win)
    end })
  end
  table.insert(entries, { sep = true })
  table.insert(entries, { key = "p", label = "Paste", fn = function() actions.paste_to_pane(win) end })
  if sess and sess.status ~= "stopped" then
    table.insert(entries, { key = "L", label = "Scrollback", fn = function() actions.scrollback(sess.id) end })
  end
  table.insert(entries, {
    key = "m",
    label = passthrough and "Intercept right-clicks" or "Send right-clicks to pane",
    fn = function() actions.toggle_right_click_passthrough(buf) end,
  })
  table.insert(entries, { sep = true })
  table.insert(entries, { key = "c", label = "Close pane", fn = function() actions.close_pane(win) end })
  if sess and sess.status ~= "stopped" then
    table.insert(entries, { key = "x", label = "Stop session", fn = function() actions.stop_current(sess.id) end })
  elseif sess and sess.status == "stopped" then
    table.insert(entries, { key = "f", label = "Forget stopped", fn = function() actions.forget_stopped(sess.id) end })
  end

  return open_action_menu({
    title = title,
    meta_lines = meta_lines,
    entries = entries,
    opts = opts,
    min_w = 28,
    restore_on_esc = true,
  })
end

return M
