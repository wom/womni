local actions = require("womni.actions")
local git = require("womni.git")
local providers = require("womni.providers")
local sidebar = require("womni.sidebar")
local spaces = require("womni.spaces")
local status = require("womni.status")
local store = require("womni.store")
local terminal = require("womni.terminal")
local util = require("womni.util")

local M = {}

local ctx_ns = vim.api.nvim_create_namespace("womni_context_menu")

local current_win = nil
local current_buf = nil
local last_pre_menu = nil

function M.close(opts)
  opts = opts or {}
  local pre = last_pre_menu
  last_pre_menu = nil
  if current_win and vim.api.nvim_win_is_valid(current_win) then
    pcall(vim.api.nvim_win_close, current_win, true)
  end
  current_win = nil
  current_buf = nil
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

local function format_space_counts(space_id)
  local c = sidebar.space_counts(space_id)
  local parts = {}
  if c.needs_you > 0 then table.insert(parts, string.format("%d needs you", c.needs_you)) end
  if c.working > 0 then table.insert(parts, string.format("%d working", c.working)) end
  if c.done > 0 then table.insert(parts, string.format("%d done", c.done)) end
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
  table.insert(lines, "  [c] Start Codex   [p] Start Copilot   [a] Start agy")
  table.insert(lines, "  [t] Start Shell   [C] Resume Copilot  [x] Stop session")
  table.insert(lines, "  [f] Forget        [R] Rename space    [D] Change dir")
  table.insert(lines, "  [X] Delete space")
  bindings["c"] = function() actions.start_provider("codex") end
  bindings["p"] = function() actions.start_provider("copilot") end
  bindings["C"] = function() actions.resume_copilot_session() end
  bindings["a"] = function() actions.start_provider("agy") end
  bindings["t"] = function() actions.start_provider("shell") end
  bindings["x"] = function() actions.stop_current() end
  bindings["f"] = function() actions.forget_stopped() end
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
  local pt_on = cur_buf and vim.api.nvim_buf_is_valid(cur_buf) and vim.b[cur_buf].womni_right_click_passthrough == true
  local pt_lbl = pt_on and "Intercept right-clicks" or "Right-click passthrough"

  table.insert(lines, "")
  table.insert(lines, "UI / Host")
  table.insert(lines, string.format("  [s] Toggle sidebar   [v] Switch view (%s)   [r] Review sessions", store.state.sidebar_view))
  table.insert(lines, string.format("  [z] %-16s [P] %s", zoom_lbl, pt_lbl))
  table.insert(lines, "  [L] Scrollback       [q/<Esc>] Close")
  bindings["x"] = function() actions.stop_current(cur_sid) end
  bindings["f"] = function() actions.forget_stopped(cur_sid) end
  bindings["s"] = function() actions.toggle_sidebar() end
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
  local width = math.min(max_w, math.max(40, vim.o.columns - 4))
  local height = math.min(#lines, math.max(6, vim.o.lines - 4))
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
    title = " Womni ",
    title_pos = "center",
  })

  current_win = win
  current_buf = buf

  for key, fn in pairs(bindings) do
    vim.keymap.set("n", key, function()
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
      M.close()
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
      { key = "a", label = "Start agy", fn = function()
        actions.select_space(sp.id)
        actions.start_provider("agy")
      end },
      { key = "t", label = "Start Shell", fn = function()
        actions.select_space(sp.id)
        actions.start_provider("shell")
      end },
    }
    if git.is_git_repo(sp.dir) then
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
  else
    return nil, nil
  end

  local lines = {}
  local row_actions = {}
  local bindings = {}
  local max_w = 28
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

  vim.api.nvim_buf_clear_namespace(buf, ctx_ns, 0, -1)
  for i = 0, meta_end - 1 do
    pcall(vim.api.nvim_buf_add_highlight, buf, ctx_ns, "WomniDim", i, 0, -1)
  end

  local width = math.min(max_w, math.max(24, vim.o.columns - 4))
  local height = math.min(#lines, math.max(2, vim.o.lines - 4))
  local anchor_row = (opts.screenrow and opts.screenrow > 0) and opts.screenrow or math.floor((vim.o.lines - height) / 2)
  local anchor_col = (opts.screencol and opts.screencol > 0) and opts.screencol or math.floor((vim.o.columns - width) / 2)
  local row = math.max(0, math.min(anchor_row, math.max(0, vim.o.lines - height - 2)))
  local col = math.max(0, math.min(anchor_col, math.max(0, vim.o.columns - width - 2)))

  local win = vim.api.nvim_open_win(buf, true, {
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
  vim.wo[win].cursorline = true
  pcall(vim.api.nvim_win_set_cursor, win, { first_action_row, 0 })

  current_win = win
  current_buf = buf

  local function run_fn(fn)
    if not fn then
      return
    end
    M.close()
    fn()
  end

  for key, fn in pairs(bindings) do
    vim.keymap.set("n", key, function()
      run_fn(fn)
    end, { buffer = buf, silent = true, nowait = true })
  end

  vim.keymap.set("n", "<CR>", function()
    if not current_win or not vim.api.nvim_win_is_valid(current_win) then
      return
    end
    local r = vim.api.nvim_win_get_cursor(current_win)[1]
    run_fn(row_actions[r])
  end, { buffer = buf, silent = true, nowait = true })

  vim.keymap.set("n", "<LeftMouse>", function()
    local pos = vim.fn.getmousepos()
    if pos and pos.winid == win and pos.line and row_actions[pos.line] then
      vim.schedule(function()
        run_fn(row_actions[pos.line])
      end)
      return ""
    end
    return "<LeftMouse>"
  end, { buffer = buf, expr = true, silent = true, nowait = true })

  vim.keymap.set("n", "<Esc>", function() M.close() end, { buffer = buf, silent = true, nowait = true })
  vim.keymap.set("n", "q", function() M.close() end, { buffer = buf, silent = true, nowait = true })

  vim.api.nvim_create_autocmd("BufLeave", {
    buffer = buf,
    once = true,
    callback = function()
      M.close()
    end,
  })

  return win, buf
end

function M.open_new_session(space_id, opts)
  opts = opts or {}
  local sp = (space_id and store.get_space(space_id)) or store.get_active_space()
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
    { key = "a", label = "Start agy", fn = function() start_in_space("agy") end },
    { key = "t", label = "Start Shell", fn = function() start_in_space("shell") end },
  }
  if opts.include_new_space or not sp then
    table.insert(entries, { sep = true })
    table.insert(entries, { key = "N", label = "New space", fn = function() actions.new_space() end })
  end

  local lines = {}
  local row_actions = {}
  local bindings = {}
  local max_w = math.max(24, vim.fn.strdisplaywidth(title) + 2)
  local first_action_row = 1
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

  local width = math.min(max_w, math.max(24, vim.o.columns - 4))
  local height = math.min(#lines, math.max(2, vim.o.lines - 4))
  local anchor_row = (opts.screenrow and opts.screenrow > 0) and opts.screenrow or math.floor((vim.o.lines - height) / 2)
  local anchor_col = (opts.screencol and opts.screencol > 0) and opts.screencol or math.floor((vim.o.columns - width) / 2)
  local row = math.max(0, math.min(anchor_row, math.max(0, vim.o.lines - height - 2)))
  local col = math.max(0, math.min(anchor_col, math.max(0, vim.o.columns - width - 2)))

  local win = vim.api.nvim_open_win(buf, true, {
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
  vim.wo[win].cursorline = true
  pcall(vim.api.nvim_win_set_cursor, win, { first_action_row, 0 })

  current_win = win
  current_buf = buf

  local function run_fn(fn)
    if not fn then
      return
    end
    M.close()
    fn()
  end

  for key, fn in pairs(bindings) do
    vim.keymap.set("n", key, function()
      run_fn(fn)
    end, { buffer = buf, silent = true, nowait = true })
  end

  vim.keymap.set("n", "<CR>", function()
    if not current_win or not vim.api.nvim_win_is_valid(current_win) then
      return
    end
    local r = vim.api.nvim_win_get_cursor(current_win)[1]
    run_fn(row_actions[r])
  end, { buffer = buf, silent = true, nowait = true })

  vim.keymap.set("n", "<LeftMouse>", function()
    local pos = vim.fn.getmousepos()
    if pos and pos.winid == win and pos.line and row_actions[pos.line] then
      vim.schedule(function()
        run_fn(row_actions[pos.line])
      end)
      return ""
    end
    return "<LeftMouse>"
  end, { buffer = buf, expr = true, silent = true, nowait = true })

  vim.keymap.set("n", "<Esc>", function() M.close() end, { buffer = buf, silent = true, nowait = true })
  vim.keymap.set("n", "q", function() M.close() end, { buffer = buf, silent = true, nowait = true })

  vim.api.nvim_create_autocmd("BufLeave", {
    buffer = buf,
    once = true,
    callback = function()
      M.close()
    end,
  })

  return win, buf
end

function M.open_split_picker(space_id, opts)
  opts = opts or {}
  local sp = (space_id and store.get_space(space_id)) or store.get_active_space()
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
  table.insert(entries, { key = "a", label = "New agy", fn = function() start_split("agy") end })
  table.insert(entries, { key = "t", label = "New Shell", fn = function() start_split("shell") end })

  local lines = {}
  local row_actions = {}
  local bindings = {}
  local max_w = math.max(26, vim.fn.strdisplaywidth(title) + 2)
  local first_action_row = 1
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

  local width = math.min(max_w, math.max(26, vim.o.columns - 4))
  local height = math.min(#lines, math.max(2, vim.o.lines - 4))
  local anchor_row = (opts.screenrow and opts.screenrow > 0) and opts.screenrow or math.floor((vim.o.lines - height) / 2)
  local anchor_col = (opts.screencol and opts.screencol > 0) and opts.screencol or math.floor((vim.o.columns - width) / 2)
  local row = math.max(0, math.min(anchor_row, math.max(0, vim.o.lines - height - 2)))
  local col = math.max(0, math.min(anchor_col, math.max(0, vim.o.columns - width - 2)))

  local win = vim.api.nvim_open_win(buf, true, {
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
  vim.wo[win].cursorline = true
  pcall(vim.api.nvim_win_set_cursor, win, { first_action_row, 0 })

  current_win = win
  current_buf = buf

  local function run_fn(fn)
    if not fn then
      return
    end
    M.close()
    fn()
  end

  for key, fn in pairs(bindings) do
    vim.keymap.set("n", key, function()
      run_fn(fn)
    end, { buffer = buf, silent = true, nowait = true })
  end

  vim.keymap.set("n", "<CR>", function()
    if not current_win or not vim.api.nvim_win_is_valid(current_win) then
      return
    end
    local r = vim.api.nvim_win_get_cursor(current_win)[1]
    run_fn(row_actions[r])
  end, { buffer = buf, silent = true, nowait = true })

  vim.keymap.set("n", "<LeftMouse>", function()
    local pos = vim.fn.getmousepos()
    if pos and pos.winid == win and pos.line and row_actions[pos.line] then
      vim.schedule(function()
        run_fn(row_actions[pos.line])
      end)
      return ""
    end
    return "<LeftMouse>"
  end, { buffer = buf, expr = true, silent = true, nowait = true })

  vim.keymap.set("n", "<Esc>", function() M.close({ restore_mode = true }) end, { buffer = buf, silent = true, nowait = true })
  vim.keymap.set("n", "q", function() M.close({ restore_mode = true }) end, { buffer = buf, silent = true, nowait = true })

  vim.api.nvim_create_autocmd("BufLeave", {
    buffer = buf,
    once = true,
    callback = function()
      M.close()
    end,
  })

  return win, buf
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

  local lines = {}
  local row_actions = {}
  local bindings = {}
  local max_w = math.max(28, vim.fn.strdisplaywidth(title) + 2)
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

  local menu_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[menu_buf].buftype = "nofile"
  vim.bo[menu_buf].bufhidden = "wipe"
  vim.bo[menu_buf].swapfile = false
  vim.bo[menu_buf].filetype = "womni_menu"
  vim.api.nvim_buf_set_lines(menu_buf, 0, -1, false, lines)
  vim.bo[menu_buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(menu_buf, ctx_ns, 0, -1)
  for i = 0, meta_end - 1 do
    pcall(vim.api.nvim_buf_add_highlight, menu_buf, ctx_ns, "WomniDim", i, 0, -1)
  end

  local width = math.min(max_w, math.max(24, vim.o.columns - 4))
  local height = math.min(#lines, math.max(2, vim.o.lines - 4))
  local anchor_row = (opts.screenrow and opts.screenrow > 0) and opts.screenrow or math.floor((vim.o.lines - height) / 2)
  local anchor_col = (opts.screencol and opts.screencol > 0) and opts.screencol or math.floor((vim.o.columns - width) / 2)
  local row = math.max(0, math.min(anchor_row, math.max(0, vim.o.lines - height - 2)))
  local col = math.max(0, math.min(anchor_col, math.max(0, vim.o.columns - width - 2)))

  local menu_win = vim.api.nvim_open_win(menu_buf, true, {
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
  vim.wo[menu_win].cursorline = true
  pcall(vim.api.nvim_win_set_cursor, menu_win, { first_action_row, 0 })

  current_win = menu_win
  current_buf = menu_buf

  local function run_fn(fn)
    if not fn then
      return
    end
    M.close()
    fn()
  end

  for key, fn in pairs(bindings) do
    vim.keymap.set("n", key, function()
      run_fn(fn)
    end, { buffer = menu_buf, silent = true, nowait = true })
  end

  vim.keymap.set("n", "<CR>", function()
    if not current_win or not vim.api.nvim_win_is_valid(current_win) then
      return
    end
    local r = vim.api.nvim_win_get_cursor(current_win)[1]
    run_fn(row_actions[r])
  end, { buffer = menu_buf, silent = true, nowait = true })

  vim.keymap.set("n", "<LeftMouse>", function()
    local pos = vim.fn.getmousepos()
    if pos and pos.winid == menu_win and pos.line and row_actions[pos.line] then
      vim.schedule(function()
        run_fn(row_actions[pos.line])
      end)
      return ""
    end
    return "<LeftMouse>"
  end, { buffer = menu_buf, expr = true, silent = true, nowait = true })

  vim.keymap.set("n", "<Esc>", function() M.close({ restore_mode = true }) end, { buffer = menu_buf, silent = true, nowait = true })
  vim.keymap.set("n", "q", function() M.close({ restore_mode = true }) end, { buffer = menu_buf, silent = true, nowait = true })

  vim.api.nvim_create_autocmd("BufLeave", {
    buffer = menu_buf,
    once = true,
    callback = function()
      M.close()
    end,
  })

  return menu_win, menu_buf
end

return M
