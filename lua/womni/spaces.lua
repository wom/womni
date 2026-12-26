local config = require("womni.config")
local providers = require("womni.providers")
local splash = require("womni.splash")
local store = require("womni.store")
local util = require("womni.util")

local M = {}

local sidebar_win_fn = nil
local sidebar_sync_fn = nil
local placeholder_resume_fn = nil
local win_closed_guard = false
local partial_layout = {}
local zoom_state = {}

function M.is_zoomed(space)
  return space ~= nil and zoom_state[space.id] ~= nil
end

function M.clear_zoom(space)
  if space then
    zoom_state[space.id] = nil
  end
end

function M.set_sidebar_callbacks(opts)
  sidebar_win_fn = opts.is_sidebar_win
  sidebar_sync_fn = opts.sync_tab
end

function M.set_placeholder_resume_fn(fn)
  placeholder_resume_fn = fn
end

function M.is_sidebar_win(win)
  if sidebar_win_fn and sidebar_win_fn(win) then
    return true
  end
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  return vim.bo[buf].filetype == "womni_sidebar"
end

function M.is_floating_win(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local cfg = vim.api.nvim_win_get_config(win)
  return cfg and cfg.relative and cfg.relative ~= ""
end

function M.main_windows(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return {}
  end
  local wins = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if not M.is_floating_win(win) and not M.is_sidebar_win(win) then
      table.insert(wins, win)
    end
  end
  return wins
end

function M.set_tab_tcd(tabpage, dir)
  if not dir or dir == "" or not util.dir_exists(dir) then
    return
  end
  local target_tab = tabpage or vim.api.nvim_get_current_tabpage()
  if not vim.api.nvim_tabpage_is_valid(target_tab) then
    return
  end
  local wins = vim.api.nvim_tabpage_list_wins(target_tab)
  local win = nil
  for _, w in ipairs(wins) do
    if vim.api.nvim_win_is_valid(w) and not M.is_floating_win(w) then
      win = w
      break
    end
  end
  if win then
    vim.api.nvim_win_call(win, function()
      pcall(vim.cmd, "tcd " .. vim.fn.fnameescape(dir))
    end)
  end
end

function M.get_or_create_placeholder(sess)
  if sess.placeholder_bufnr and vim.api.nvim_buf_is_valid(sess.placeholder_bufnr) then
    M.render_placeholder(sess)
    return sess.placeholder_bufnr
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "womni_placeholder"
  vim.b[buf].womni_session_id = sess.id
  sess.placeholder_bufnr = buf
  vim.keymap.set("n", "<CR>", function()
    if placeholder_resume_fn then
      local current = store.get_session(sess.id)
      if current then
        placeholder_resume_fn(current)
      end
    end
  end, { buffer = buf, silent = true, desc = "Resume/reopen womni session" })
  M.render_placeholder(sess)
  return buf
end

function M.render_placeholder(sess)
  local buf = sess.placeholder_bufnr
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local meta = providers.provider_meta(sess.provider)
  local title = sess.label or sess.term_title or meta.label
  local lines = {
    "",
    string.format("  %s %s  (Stopped)", meta.icon, title),
    string.format("  Provider: %s", meta.label),
    string.format("  Directory: %s", util.short_dir(sess.cwd)),
  }
  if sess.provider == "shell" then
    table.insert(lines, "  Action: Press <CR> to launch a fresh shell")
  elseif sess.native_id and sess.native_id ~= "" then
    table.insert(lines, string.format("  Resumable: yes (%s)", sess.native_id))
    table.insert(lines, "  Action: Press <CR> to resume conversation")
  else
    table.insert(lines, "  Resumable: no native conversation ID saved")
    table.insert(lines, "  Action: Press <CR> to start a new session")
  end
  if sess.last_exit_code and sess.last_exit_code ~= 0 then
    table.insert(lines, "")
    table.insert(lines, string.format("  Last exit code: %d", sess.last_exit_code))
  end
  if sess.last_error and sess.last_error ~= "" then
    table.insert(lines, "  Last error:")
    for _, eline in ipairs(vim.split(sess.last_error, "\n", { plain = true })) do
      table.insert(lines, "    " .. eline)
    end
  end
  table.insert(lines, "")
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
end

local function reset_main_win_opts(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  vim.wo[win].number = vim.go.number
  vim.wo[win].relativenumber = vim.go.relativenumber
  vim.wo[win].signcolumn = vim.go.signcolumn
  vim.wo[win].wrap = vim.go.wrap
  vim.wo[win].cursorline = vim.go.cursorline
  vim.wo[win].spell = vim.go.spell
  vim.wo[win].list = vim.go.list
  vim.wo[win].winfixwidth = false
end

local function make_empty_scratch()
  return splash.create_buf()
end

local function describe_win(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return { kind = "empty" }
  end
  local buf = vim.api.nvim_win_get_buf(win)
  local sid = vim.b[buf].womni_session_id
  if not sid then
    local sess = store.get_session_by_bufnr(buf)
    sid = sess and sess.id or nil
  end
  if sid then
    return { kind = "session", session_id = sid }
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name and name ~= "" and vim.bo[buf].buftype == "" then
    return { kind = "file", path = name }
  end
  return { kind = "empty" }
end

local function strip_sidebar_from_layout(node)
  if type(node) ~= "table" then
    return nil
  end
  local kind = node[1]
  if kind == "leaf" then
    local win = node[2]
    if not win or not vim.api.nvim_win_is_valid(win) then
      return nil
    end
    if M.is_sidebar_win(win) or M.is_floating_win(win) then
      return nil
    end
    local desc = describe_win(win)
    local ok_cur, cursor = pcall(vim.api.nvim_win_get_cursor, win)
    return {
      type = "leaf",
      pane = desc,
      width = vim.api.nvim_win_get_width(win),
      height = vim.api.nvim_win_get_height(win),
      cursor = ok_cur and cursor or nil,
    }
  elseif kind == "row" or kind == "col" then
    local children = {}
    for _, child in ipairs(node[2] or {}) do
      local stripped = strip_sidebar_from_layout(child)
      if stripped then
        table.insert(children, stripped)
      end
    end
    if #children == 0 then
      return nil
    elseif #children == 1 then
      return children[1]
    else
      local total_w, total_h = 0, 0
      for _, ch in ipairs(children) do
        local cw = ch.width or 0
        local chh = ch.height or 0
        if kind == "row" then
          total_w = total_w + cw + 1
          total_h = math.max(total_h, chh)
        else
          total_w = math.max(total_w, cw)
          total_h = total_h + chh + 1
        end
      end
      return {
        type = kind,
        children = children,
        width = total_w,
        height = total_h,
      }
    end
  end
  return nil
end

function M.snapshot_layout(space)
  if not space or not space.tabpage or not vim.api.nvim_tabpage_is_valid(space.tabpage) then
    return space and space.layout or nil
  end
  if zoom_state[space.id] then
    -- Preserve pre-zoom split layout so TabLeave/VimLeavePre while zoomed doesn't clobber it
    space.layout = zoom_state[space.id].layout
    return space.layout
  end
  if partial_layout[space.id] then
    -- Preserve full saved layout when the window was too small to restore every split
    return space.layout
  end
  local tabnr = vim.api.nvim_tabpage_get_number(space.tabpage)
  local raw = vim.fn.winlayout(tabnr)
  local clean = strip_sidebar_from_layout(raw)
  space.layout = clean
  if space.last_win and vim.api.nvim_win_is_valid(space.last_win) and not M.is_sidebar_win(space.last_win) then
    space.last_focused = describe_win(space.last_win)
  end
  return clean
end

function M.snapshot_all()
  for _, sp in ipairs(store.state.spaces) do
    if sp.tabpage and vim.api.nvim_tabpage_is_valid(sp.tabpage) then
      M.snapshot_layout(sp)
    end
  end
end

local function buf_for_pane_desc(pane)
  if not pane or pane.kind == "empty" then
    return make_empty_scratch()
  elseif pane.kind == "session" then
    local sess = store.get_session(pane.session_id)
    if sess then
      if sess.bufnr and vim.api.nvim_buf_is_valid(sess.bufnr) then
        return sess.bufnr
      end
      return M.get_or_create_placeholder(sess)
    end
    return make_empty_scratch()
  elseif pane.kind == "file" and pane.path and pane.path ~= "" then
    local buf = vim.fn.bufadd(pane.path)
    pcall(vim.fn.bufload, buf)
    return buf
  end
  return make_empty_scratch()
end

local function matches_desc(pane, target)
  if not pane or not target or pane.kind ~= target.kind then
    return false
  end
  if pane.kind == "session" then
    return pane.session_id == target.session_id
  elseif pane.kind == "file" then
    return pane.path == target.path
  end
  return false
end

local function apply_layout_node(node, target_win, last_focused, state_out)
  if not node then
    return true
  end
  if node.type == "leaf" then
    local buf = buf_for_pane_desc(node.pane)
    if vim.api.nvim_win_is_valid(target_win) then
      vim.api.nvim_win_set_buf(target_win, buf)
      if splash.is_splash_buf(buf) then
        splash.apply_win_opts(target_win)
        splash.render(buf, target_win)
      elseif node.cursor and type(node.cursor) == "table" and node.cursor[1] then
        local max_row = math.max(1, vim.api.nvim_buf_line_count(buf))
        local row = math.min(node.cursor[1], max_row)
        local col = node.cursor[2] or 0
        pcall(vim.api.nvim_win_set_cursor, target_win, { row, col })
      end
      if matches_desc(node.pane, last_focused) then
        state_out.focus_win = target_win
      end
    end
    return true
  end
  local children = node.children or {}
  if #children == 0 then
    return true
  end
  local is_row = (node.type == "row")
  local split_dir = is_row and "right" or "below"
  local wins = { target_win }
  for i = 2, #children do
    local placeholder_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[placeholder_buf].bufhidden = "wipe"
    vim.bo[placeholder_buf].swapfile = false
    local ok, new_win = pcall(vim.api.nvim_open_win, placeholder_buf, false, {
      split = split_dir,
      win = wins[i - 1],
    })
    if not ok or not new_win then
      if vim.api.nvim_buf_is_valid(placeholder_buf) then
        pcall(vim.api.nvim_buf_delete, placeholder_buf, { force = true })
      end
      break
    end
    reset_main_win_opts(new_win)
    table.insert(wins, new_win)
  end
  local complete = (#wins == #children)
  local get_dim = is_row and vim.api.nvim_win_get_width or vim.api.nvim_win_get_height
  local set_dim = is_row and vim.api.nvim_win_set_width or vim.api.nvim_win_set_height
  local dim_key = is_row and "width" or "height"
  local total = 0
  for _, w in ipairs(wins) do
    if vim.api.nvim_win_is_valid(w) then
      total = total + get_dim(w)
    end
  end
  local saved_total = node[dim_key]
  for i, w in ipairs(wins) do
    local child = children[i]
    if i < #wins and saved_total and saved_total > 0 and child[dim_key] and child[dim_key] > 0 then
      local target_sz = math.max(1, math.floor(total * child[dim_key] / saved_total))
      pcall(set_dim, w, target_sz)
    end
    if not apply_layout_node(child, w, last_focused, state_out) then
      complete = false
    end
  end
  return complete
end

function M.restore_layout(space)
  if not space or not space.tabpage or not vim.api.nvim_tabpage_is_valid(space.tabpage) then
    return
  end
  if not space.layout then
    partial_layout[space.id] = nil
    return
  end
  local mains = M.main_windows(space.tabpage)
  if #mains == 0 then
    return
  end
  local root_win = mains[1]
  -- Close extra main windows before recreating layout
  for i = 2, #mains do
    if vim.api.nvim_win_is_valid(mains[i]) then
      pcall(vim.api.nvim_win_close, mains[i], true)
    end
  end
  local state_out = { focus_win = nil }
  local complete = apply_layout_node(space.layout, root_win, space.last_focused, state_out)
  partial_layout[space.id] = (not complete) or nil
  if not complete then
    vim.notify("womni: some panes in " .. space.name .. " need a larger window; full layout preserved", vim.log.levels.WARN)
  end
  if state_out.focus_win and vim.api.nvim_win_is_valid(state_out.focus_win) then
    vim.api.nvim_set_current_win(state_out.focus_win)
    space.last_win = state_out.focus_win
  else
    local after = M.main_windows(space.tabpage)
    if after[1] and vim.api.nvim_win_is_valid(after[1]) then
      vim.api.nvim_set_current_win(after[1])
      space.last_win = after[1]
    end
  end
end

local function strip_session_node(node, session_id)
  if type(node) ~= "table" then
    return nil
  end
  if node.type == "leaf" then
    if node.pane and node.pane.kind == "session" and node.pane.session_id == session_id then
      return nil
    end
    return node
  elseif node.type == "row" or node.type == "col" then
    local kept = {}
    for _, ch in ipairs(node.children or {}) do
      local c = strip_session_node(ch, session_id)
      if c then
        table.insert(kept, c)
      end
    end
    if #kept == 0 then
      return nil
    elseif #kept == 1 then
      return kept[1]
    else
      return { type = node.type, children = kept }
    end
  end
  return node
end

function M.remove_session_from_layout(space, session_id)
  if not space or not session_id then
    return
  end
  if space.layout then
    space.layout = strip_session_node(space.layout, session_id)
  end
  if space.last_focused and space.last_focused.kind == "session" and space.last_focused.session_id == session_id then
    space.last_focused = nil
  end
end

local function is_dashboard_ft(ft)
  return ft == "snacks_dashboard" or ft == "alpha" or ft == "dashboard" or ft == "ministarter"
end

local function can_reuse_current_empty_tab()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  if store.get_space_by_tabpage(cur_tab) ~= nil then
    return false
  end
  if #vim.api.nvim_list_tabpages() ~= 1 then
    return false
  end
  local mains = M.main_windows(cur_tab)
  if #mains ~= 1 then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(mains[1])
  if splash.is_splash_buf(buf) or is_dashboard_ft(vim.bo[buf].filetype) then
    return true
  end
  local name = vim.api.nvim_buf_get_name(buf)
  local modified = vim.bo[buf].modified
  local lines = vim.api.nvim_buf_get_lines(buf, 0, 2, false)
  local empty_content = (#lines == 0) or (#lines == 1 and lines[1] == "")
  return name == "" and not modified and empty_content and vim.bo[buf].buftype == ""
end

function M.ensure_tabpage(space, opts)
  opts = opts or {}
  if space.tabpage and vim.api.nvim_tabpage_is_valid(space.tabpage) then
    return space.tabpage, false
  end
  local created = false
  local tab
  if opts.reuse_current then
    tab = vim.api.nvim_get_current_tabpage()
  else
    vim.cmd("tabnew")
    tab = vim.api.nvim_get_current_tabpage()
    created = true
  end
  space.tabpage = tab
  vim.t[tab].womni_space_id = space.id
  M.set_tab_tcd(tab, space.dir)
  if space.layout then
    M.restore_layout(space)
  end
  local mains = M.main_windows(tab)
  if not space.layout and #mains == 1 and vim.api.nvim_win_is_valid(mains[1]) then
    local b = vim.api.nvim_win_get_buf(mains[1])
    if not splash.is_splash_buf(b) and vim.bo[b].filetype ~= "womni_placeholder" then
      local name = vim.api.nvim_buf_get_name(b)
      local modified = vim.bo[b].modified
      local lines = vim.api.nvim_buf_get_lines(b, 0, 2, false)
      local empty_content = (#lines == 0) or (#lines == 1 and lines[1] == "")
      if name == "" and not modified and empty_content and vim.bo[b].buftype == "" then
        splash.show_in_win(mains[1])
      end
    end
  end
  if mains[1] and (not space.last_win or not vim.api.nvim_win_is_valid(space.last_win)) then
    space.last_win = mains[1]
  end
  if sidebar_sync_fn then
    sidebar_sync_fn(tab)
  end
  return tab, created
end

function M.create_space(name, dir, opts)
  opts = opts or {}
  local clean_dir = util.normalize_dir(dir)
  if not util.dir_exists(clean_dir) then
    local msg = "directory does not exist: " .. clean_dir
    vim.notify("womni: " .. msg, vim.log.levels.ERROR)
    return nil, msg
  end
  local final_name = (name and name ~= "") and name or vim.fs.basename(clean_dir)
  if store.get_space_by_name(final_name) then
    local msg = "Space already exists: " .. final_name
    vim.notify("womni: " .. msg, vim.log.levels.WARN)
    return nil, msg
  end
  local reuse = can_reuse_current_empty_tab()
  local space = store.add_space({
    name = final_name,
    dir = clean_dir,
    parent_space_id = opts.parent_space_id,
    is_worktree = opts.is_worktree == true,
  })
  M.ensure_tabpage(space, { reuse_current = reuse })
  store.state.active_space_id = space.id
  local ok_save, save_err = store.save()
  if not ok_save then
    vim.notify("womni: failed to save Space '" .. final_name .. "': " .. tostring(save_err), vim.log.levels.ERROR)
  end
  store.notify()
  return space, nil
end

function M.switch_space(space_id, opts)
  opts = opts or {}
  local space = store.get_space(space_id)
  if not space then
    return nil, "space not found"
  end
  local prev = store.get_active_space()
  if prev and prev.id ~= space.id then
    M.snapshot_layout(prev)
  end
  local reuse = (not space.tabpage or not vim.api.nvim_tabpage_is_valid(space.tabpage)) and can_reuse_current_empty_tab()
  local tab = M.ensure_tabpage(space, { reuse_current = reuse })
  vim.api.nvim_set_current_tabpage(tab)
  store.state.active_space_id = space.id
  if sidebar_sync_fn then
    sidebar_sync_fn(tab)
  end
  if opts.focus_last ~= false then
    if space.last_win and vim.api.nvim_win_is_valid(space.last_win) and not M.is_sidebar_win(space.last_win) then
      vim.api.nvim_set_current_win(space.last_win)
    else
      local mains = M.main_windows(tab)
      if mains[1] and vim.api.nvim_win_is_valid(mains[1]) then
        vim.api.nvim_set_current_win(mains[1])
        space.last_win = mains[1]
      end
    end
  end
  store.save()
  store.notify()
  return space, nil
end

function M.find_win_with_buf(tabpage, bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  for _, win in ipairs(M.main_windows(tabpage)) do
    if vim.api.nvim_win_get_buf(win) == bufnr then
      return win
    end
  end
  return nil
end

local function is_replaceable_buf(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  local ft = vim.bo[buf].filetype
  if ft == "womni_placeholder" or ft == "womni_splash" or is_dashboard_ft(ft) then
    return true
  end
  local name = vim.api.nvim_buf_get_name(buf)
  local modified = vim.bo[buf].modified
  local lines = vim.api.nvim_buf_get_lines(buf, 0, 2, false)
  local empty_content = (#lines == 0) or (#lines == 1 and lines[1] == "")
  return name == "" and not modified and empty_content and vim.bo[buf].buftype == ""
end

local function is_womni_pane_buf(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  if vim.b[buf].womni_session_id ~= nil then
    return true
  end
  if store.get_session_by_bufnr(buf) ~= nil then
    return true
  end
  if vim.bo[buf].filetype == "womni_placeholder" then
    return true
  end
  return is_replaceable_buf(buf)
end

local function find_reusable_session_win(mains)
  for _, w in ipairs(mains) do
    if vim.api.nvim_win_is_valid(w) and is_womni_pane_buf(vim.api.nvim_win_get_buf(w)) then
      return w
    end
  end
  return nil
end

-- Guarantees buffer opens/focuses in the Space's main area, NEVER replacing the sidebar.
function M.open_in_main_area(space, bufnr, opts)
  opts = opts or {}
  local tab = M.ensure_tabpage(space)
  if vim.api.nvim_get_current_tabpage() ~= tab then
    vim.api.nvim_set_current_tabpage(tab)
  end
  if sidebar_sync_fn then
    sidebar_sync_fn(tab)
  end

  local existing = M.find_win_with_buf(tab, bufnr)
  if existing then
    vim.api.nvim_set_current_win(existing)
    space.last_win = existing
    return existing
  end

  local mains = M.main_windows(tab)
  if #mains == 0 then
    vim.cmd("rightbelow vsplit")
    local w = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(w, bufnr)
    reset_main_win_opts(w)
    space.last_win = w
    return w
  end

  local anchor = mains[1]
  if opts.target_win
    and vim.api.nvim_win_is_valid(opts.target_win)
    and vim.api.nvim_win_get_tabpage(opts.target_win) == tab
    and not M.is_sidebar_win(opts.target_win)
    and not M.is_floating_win(opts.target_win)
  then
    anchor = opts.target_win
  elseif space.last_win
    and vim.api.nvim_win_is_valid(space.last_win)
    and vim.api.nvim_win_get_tabpage(space.last_win) == tab
    and not M.is_sidebar_win(space.last_win)
    and not M.is_floating_win(space.last_win)
  then
    anchor = space.last_win
  end

  local explicit_split = opts.force_split == true or (opts.split_cmd ~= nil and opts.split_cmd ~= "")
  if opts.reuse_placeholder_bufnr and not explicit_split then
    local pw = M.find_win_with_buf(tab, opts.reuse_placeholder_bufnr)
    if pw then
      local was_splash = splash.is_splash_buf(vim.api.nvim_win_get_buf(pw))
      vim.api.nvim_win_set_buf(pw, bufnr)
      if was_splash then
        reset_main_win_opts(pw)
      end
      vim.api.nvim_set_current_win(pw)
      space.last_win = pw
      return pw
    end
  end

  local mode = opts.open_mode or config.get().open_mode or "reuse"
  local want_split = false
  local target_win = anchor

  if explicit_split then
    want_split = true
  elseif mode == "vsplit" then
    if not is_replaceable_buf(vim.api.nvim_win_get_buf(anchor)) then
      want_split = true
    end
  else
    if is_womni_pane_buf(vim.api.nvim_win_get_buf(anchor)) then
      want_split = false
      target_win = anchor
    else
      local reusable = find_reusable_session_win(mains)
      if reusable then
        want_split = false
        target_win = reusable
      else
        want_split = true
      end
    end
  end

  if not want_split then
    local was_splash = splash.is_splash_buf(vim.api.nvim_win_get_buf(target_win))
    vim.api.nvim_win_set_buf(target_win, bufnr)
    if was_splash then
      reset_main_win_opts(target_win)
    end
    vim.api.nvim_set_current_win(target_win)
    space.last_win = target_win
    return target_win
  end

  M.clear_zoom(space)
  vim.api.nvim_set_current_win(anchor)
  vim.cmd(opts.split_cmd or "rightbelow vsplit")
  local new_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(new_win, bufnr)
  reset_main_win_opts(new_win)
  space.last_win = new_win
  return new_win
end

function M.toggle_zoom(space, target_win)
  if not space or not space.tabpage or not vim.api.nvim_tabpage_is_valid(space.tabpage) then
    return false, "no active space"
  end
  if zoom_state[space.id] then
    local saved = zoom_state[space.id]
    zoom_state[space.id] = nil
    space.layout = saved.layout
    space.last_focused = saved.last_focused
    M.restore_layout(space)
    return true, "unzoomed"
  end
  local mains = M.main_windows(space.tabpage)
  if #mains <= 1 then
    return false, "only one pane open"
  end
  local win = mains[1]
  if target_win
    and vim.api.nvim_win_is_valid(target_win)
    and vim.api.nvim_win_get_tabpage(target_win) == space.tabpage
    and not M.is_sidebar_win(target_win)
    and not M.is_floating_win(target_win)
  then
    win = target_win
  elseif space.last_win
    and vim.api.nvim_win_is_valid(space.last_win)
    and vim.api.nvim_win_get_tabpage(space.last_win) == space.tabpage
    and not M.is_sidebar_win(space.last_win)
    and not M.is_floating_win(space.last_win)
  then
    win = space.last_win
  end
  local snap = M.snapshot_layout(space)
  zoom_state[space.id] = {
    layout = vim.deepcopy(snap),
    last_focused = describe_win(win),
  }
  for _, w in ipairs(mains) do
    if w ~= win and vim.api.nvim_win_is_valid(w) then
      pcall(vim.api.nvim_win_close, w, true)
    end
  end
  if vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_set_current_win(win)
    space.last_win = win
  end
  return true, "zoomed"
end

function M.close_pane(space, target_win)
  local tab = (space and space.tabpage and vim.api.nvim_tabpage_is_valid(space.tabpage))
    and space.tabpage
    or vim.api.nvim_get_current_tabpage()
  local mains = M.main_windows(tab)
  local win = mains[1]
  if target_win
    and vim.api.nvim_win_is_valid(target_win)
    and not M.is_sidebar_win(target_win)
    and not M.is_floating_win(target_win)
  then
    win = target_win
  elseif space and space.last_win
    and vim.api.nvim_win_is_valid(space.last_win)
    and vim.api.nvim_win_get_tabpage(space.last_win) == tab
    and not M.is_sidebar_win(space.last_win)
    and not M.is_floating_win(space.last_win)
  then
    win = space.last_win
  end
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false, "no pane to close"
  end
  if space then
    M.clear_zoom(space)
  end
  mains = M.main_windows(tab)
  if #mains > 1 then
    pcall(vim.api.nvim_win_close, win, true)
    local after = M.main_windows(tab)
    if after[1] and vim.api.nvim_win_is_valid(after[1]) then
      vim.api.nvim_set_current_win(after[1])
      if space then
        space.last_win = after[1]
      end
    end
    return true, "closed"
  end
  splash.show_in_win(win)
  vim.api.nvim_set_current_win(win)
  if space then
    space.last_win = win
  end
  return true, "hidden"
end

function M.on_win_enter()
  local win = vim.api.nvim_get_current_win()
  if M.is_floating_win(win) or M.is_sidebar_win(win) then
    return
  end
  local sp = store.get_space_by_tabpage(vim.api.nvim_get_current_tabpage())
  if sp then
    sp.last_win = win
    sp.last_focused = describe_win(win)
  end
end

function M.on_win_closed(closed_win_str)
  if win_closed_guard then
    return
  end
  local closed_win = tonumber(closed_win_str)
  if not closed_win then
    return
  end
  local tab = vim.api.nvim_win_is_valid(closed_win)
    and vim.api.nvim_win_get_tabpage(closed_win)
    or vim.api.nvim_get_current_tabpage()
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return
  end
  local remaining = {}
  local has_sidebar = false
  local sb_win = nil
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if w ~= closed_win and not M.is_floating_win(w) then
      if M.is_sidebar_win(w) then
        has_sidebar = true
        sb_win = sb_win or w
      else
        table.insert(remaining, w)
      end
    end
  end
  if has_sidebar and #remaining == 0 then
    win_closed_guard = true
    local ok, err = pcall(function()
      if not sb_win or not vim.api.nvim_win_is_valid(sb_win) then
        return
      end
      -- During :tabclose the window/tab is already tearing down; skip split silently
      local set_ok = pcall(vim.api.nvim_set_current_win, sb_win)
      if not set_ok then
        return
      end
      vim.cmd("rightbelow vsplit")
      local new_win = vim.api.nvim_get_current_win()
      splash.show_in_win(new_win)
      local width = store.state.sidebar_width or config.get().sidebar_width
      if vim.api.nvim_win_is_valid(sb_win) then
        pcall(vim.api.nvim_win_set_width, sb_win, width)
      end
      local sp = store.get_space_by_tabpage(tab)
      if sp then
        sp.last_win = new_win
      end
    end)
    win_closed_guard = false
    if not ok then
      local msg = tostring(err)
      if not msg:find("Invalid window id", 1, true) and not msg:find("E242", 1, true) then
        vim.notify("womni WinClosed guard error: " .. msg, vim.log.levels.WARN)
      end
    end
  end
end

function M.close_space_tabpage(sp, opts)
  opts = opts or {}
  if not sp then
    return
  end
  local tab = sp.tabpage
  if tab and vim.api.nvim_tabpage_is_valid(tab) and #vim.api.nvim_list_tabpages() > 1 then
    local function do_close()
      if opts.switch_to_space_id then
        local target_sp = store.get_space(opts.switch_to_space_id)
        if target_sp and target_sp.tabpage and target_sp.tabpage ~= tab and vim.api.nvim_tabpage_is_valid(target_sp.tabpage) then
          pcall(vim.api.nvim_set_current_tabpage, target_sp.tabpage)
        end
      end
      if vim.api.nvim_get_current_tabpage() == tab then
        for _, other_tab in ipairs(vim.api.nvim_list_tabpages()) do
          if other_tab ~= tab then
            pcall(vim.api.nvim_set_current_tabpage, other_tab)
            break
          end
        end
      end
      if vim.api.nvim_tabpage_is_valid(tab) then
        local tabnr = vim.api.nvim_tabpage_get_number(tab)
        pcall(vim.cmd, tabnr .. "tabclose")
      end
    end
    local prev_guard = win_closed_guard
    win_closed_guard = true
    local ok, err = pcall(function()
      if opts.with_closing_guard then
        opts.with_closing_guard(do_close)
      else
        do_close()
      end
    end)
    win_closed_guard = prev_guard
    if not ok then
      vim.notify("womni: failed to close Space tab: " .. tostring(err), vim.log.levels.WARN)
    end
  elseif tab and vim.api.nvim_tabpage_is_valid(tab) then
    pcall(function()
      vim.t[tab].womni_space_id = nil
    end)
  end
  sp.tabpage = nil
  sp.last_win = nil
  zoom_state[sp.id] = nil
end

return M
