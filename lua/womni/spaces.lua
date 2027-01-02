local config = require("womni.config")
local providers = require("womni.providers")
local splash = require("womni.splash")
local store = require("womni.store")
local util = require("womni.util")

local M = {}

local sidebar_win_fn = nil
local sidebar_sync_fn = nil
local placeholder_resume_fn = nil
local placeholder_forget_fn = nil
local placeholder_ns = vim.api.nvim_create_namespace("womni_placeholder")
local win_closed_guard = false
local partial_layout = {}
local zoom_state = {}

function M.is_zoomed(space)
  return space ~= nil and zoom_state[space.id] ~= nil
end

local function restore_zoom_bufhidden(saved)
  if not saved or not saved.bufhidden_restore then
    return
  end
  for bnr, prev_bh in pairs(saved.bufhidden_restore) do
    if vim.api.nvim_buf_is_valid(bnr) then
      pcall(function()
        vim.bo[bnr].bufhidden = prev_bh
      end)
    end
  end
  saved.bufhidden_restore = nil
end

function M.clear_zoom(space)
  if space and zoom_state[space.id] then
    local saved = zoom_state[space.id]
    zoom_state[space.id] = nil
    restore_zoom_bufhidden(saved)
  end
end

function M.set_sidebar_callbacks(opts)
  sidebar_win_fn = opts.is_sidebar_win
  sidebar_sync_fn = opts.sync_tab
end

function M.set_placeholder_resume_fn(fn)
  placeholder_resume_fn = fn
end

function M.set_placeholder_forget_fn(fn)
  placeholder_forget_fn = fn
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

local function is_dashboard_ft(ft)
  return ft == "snacks_dashboard" or ft == "alpha" or ft == "dashboard" or ft == "ministarter"
end

local function is_existing_file(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local st = vim.uv.fs_stat(path)
  return st ~= nil and st.type == "file"
end

function M.is_aux_win(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  local ft = vim.bo[buf].filetype
  if ft == "womni_sidebar" or ft == "womni_splash" or ft == "womni_placeholder" then
    return false
  end
  if vim.b[buf].womni_session_id ~= nil or store.get_session_by_bufnr(buf) ~= nil then
    return false
  end
  if is_dashboard_ft(ft) then
    return false
  end
  local bt = vim.bo[buf].buftype
  if bt == "quickfix" or bt == "help" or bt == "prompt" then
    return true
  end
  if bt == "nofile" or bt == "nowrite" then
    local ok_fb, fb = pcall(function() return vim.wo[win].winfixbuf end)
    if ok_fb and fb then
      return true
    end
    if ft ~= "" then
      local ok_fw, fw = pcall(function() return vim.wo[win].winfixwidth end)
      local ok_fh, fh = pcall(function() return vim.wo[win].winfixheight end)
      if (ok_fw and fw) or (ok_fh and fh) then
        return true
      end
    end
  end
  return false
end

function M.main_windows(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return {}
  end
  local wins = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if not M.is_floating_win(win) and not M.is_sidebar_win(win) and not M.is_aux_win(win) then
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

local function apply_placeholder_win_opts(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  vim.wo[win][0].number = false
  vim.wo[win][0].relativenumber = false
  vim.wo[win][0].signcolumn = "no"
  vim.wo[win][0].foldcolumn = "0"
  vim.wo[win][0].statuscolumn = ""
  vim.wo[win][0].cursorline = false
  vim.wo[win][0].list = false
  vim.wo[win][0].wrap = false
  vim.wo[win][0].spell = false
  vim.wo[win][0].winfixwidth = false
  pcall(function() vim.wo[win][0].fillchars = "eob: " end)
  pcall(function() vim.wo[win][0].statusline = " " end)
  pcall(function() vim.wo[win][0].winbar = "" end)
end

local function reset_main_win_opts(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  vim.wo[win][0].number = vim.go.number
  vim.wo[win][0].relativenumber = vim.go.relativenumber
  vim.wo[win][0].signcolumn = vim.go.signcolumn
  vim.wo[win][0].foldcolumn = vim.go.foldcolumn
  vim.wo[win][0].statuscolumn = vim.go.statuscolumn
  vim.wo[win][0].wrap = vim.go.wrap
  vim.wo[win][0].cursorline = vim.go.cursorline
  vim.wo[win][0].spell = vim.go.spell
  vim.wo[win][0].list = vim.go.list
  vim.wo[win][0].winfixwidth = false
  pcall(function() vim.wo[win][0].fillchars = vim.go.fillchars end)
  pcall(function() vim.wo[win][0].statusline = "" end)
  pcall(function() vim.wo[win][0].winbar = "" end)
end

M.reset_win_opts = reset_main_win_opts

local function unlist_if_empty_unnamed(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if not vim.bo[buf].buflisted or vim.bo[buf].buftype ~= "" then
    return
  end
  if vim.api.nvim_buf_get_name(buf) ~= "" or vim.bo[buf].modified then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, 2, false)
  if not (#lines == 0 or (#lines == 1 and lines[1] == "")) then
    return
  end
  if #vim.fn.win_findbuf(buf) > 0 then
    return
  end
  pcall(function() vim.bo[buf].buflisted = false end)
end

local function highlight_placeholder_key_tokens(buf, row_idx, line)
  local init = 1
  while true do
    local s, e = line:find("%[[^%]]+%]", init)
    if not s then
      break
    end
    pcall(vim.api.nvim_buf_add_highlight, buf, placeholder_ns, "WomniSplashKey", row_idx, s - 1, e)
    init = e + 1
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
  vim.bo[buf].buflisted = false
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
  vim.keymap.set("n", "f", function()
    if placeholder_forget_fn then
      local current = store.get_session(sess.id)
      if current and current.status == "stopped" then
        placeholder_forget_fn(current)
      end
    end
  end, { buffer = buf, silent = true, desc = "Forget stopped womni session" })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    buffer = buf,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
        apply_placeholder_win_opts(win)
        local current = store.get_session(sess.id)
        if current then
          M.render_placeholder(current, win)
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWinLeave", {
    buffer = buf,
    callback = function()
      local cur_win = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_is_valid(cur_win) and vim.api.nvim_win_get_buf(cur_win) == buf then
        reset_main_win_opts(cur_win)
      else
        local wins = vim.fn.win_findbuf(buf)
        if #wins == 1 then
          if vim.api.nvim_win_is_valid(wins[1]) then
            reset_main_win_opts(wins[1])
          end
        elseif #wins > 1 then
          vim.schedule(function()
            for _, w in ipairs(wins) do
              if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) ~= buf then
                reset_main_win_opts(w)
              end
            end
          end)
        end
      end
    end,
  })
  M.render_placeholder(sess)
  return buf
end

function M.render_placeholder(sess, win)
  local buf = sess.placeholder_bufnr
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local target_win = win
  if not target_win or not vim.api.nvim_win_is_valid(target_win) then
    local wid = vim.fn.bufwinid(buf)
    if wid and wid > 0 and vim.api.nvim_win_is_valid(wid) then
      target_win = wid
    end
  end
  local width = (target_win and vim.api.nvim_win_is_valid(target_win)) and vim.api.nvim_win_get_width(target_win) or 80
  local height = (target_win and vim.api.nvim_win_is_valid(target_win)) and vim.api.nvim_win_get_height(target_win) or 24

  local meta = providers.provider_meta(sess.provider)
  local title = sess.label or sess.term_title or meta.label
  local is_live = (sess.status ~= nil and sess.status ~= "stopped")
  local subtitle, subtitle_hl, action_line
  if is_live then
    local status_labels = {
      needs_you = "needs you",
      working = "working",
      done = "done",
      idle = "idle",
      initial = "initial",
    }
    local status_hls = {
      needs_you = "WomniNeedsYou",
      working = "WomniWorking",
      done = "WomniDone",
    }
    local status_lbl = status_labels[sess.status] or "running"
    subtitle = "detached · " .. status_lbl
    subtitle_hl = status_hls[sess.status] or "WomniSplashSub"
    action_line = "[Enter] Attach"
  elseif sess.provider == "shell" then
    subtitle = "stopped"
    subtitle_hl = "WomniSplashSub"
    action_line = "[Enter] Relaunch   [f] Forget"
  elseif sess.native_id and sess.native_id ~= "" then
    subtitle = "stopped · resumable"
    subtitle_hl = "WomniSplashSub"
    action_line = "[Enter] Resume   [f] Forget"
  else
    subtitle = "stopped · new session"
    subtitle_hl = "WomniSplashSub"
    action_line = "[Enter] Start new   [f] Forget"
  end

  local blocks = {
    { text = string.format("%s  %s", meta.icon, title), hl = "WomniHeader" },
    { text = subtitle, hl = subtitle_hl },
    { text = "", hl = nil },
    { text = util.short_dir(sess.cwd), hl = "WomniDim" },
  }
  if sess.last_exit_code and sess.last_exit_code ~= 0 then
    local warn_icon = config.get().icons.warn or "⚠"
    table.insert(blocks, {
      text = string.format("%s exited with code %d", warn_icon, sess.last_exit_code),
      hl = "WomniUnmatchedWarn",
    })
  end
  if sess.last_error and sess.last_error ~= "" then
    for _, eline in ipairs(vim.split(sess.last_error, "\n", { plain = true })) do
      table.insert(blocks, { text = eline, hl = "WomniSplashSub" })
    end
  end
  table.insert(blocks, { text = "", hl = nil })
  table.insert(blocks, { text = action_line, hl = "WomniSplashText", keys = true })

  local top_pad = math.max(0, math.floor((height - #blocks) / 2))
  local out_lines = {}
  for _ = 1, top_pad do
    table.insert(out_lines, "")
  end
  for _, blk in ipairs(blocks) do
    if blk.text == "" then
      table.insert(out_lines, "")
    else
      local dw = vim.fn.strdisplaywidth(blk.text)
      local left_pad = math.max(0, math.floor((width - dw) / 2))
      table.insert(out_lines, string.rep(" ", left_pad) .. blk.text)
    end
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, out_lines)
  vim.bo[buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(buf, placeholder_ns, 0, -1)
  for idx, blk in ipairs(blocks) do
    local row_idx = top_pad + idx - 1
    local line = out_lines[row_idx + 1] or ""
    if blk.hl and line ~= "" then
      pcall(vim.api.nvim_buf_add_highlight, buf, placeholder_ns, blk.hl, row_idx, 0, #line)
    end
    if blk.keys and line ~= "" then
      highlight_placeholder_key_tokens(buf, row_idx, line)
    end
  end
end

function M.render_all_placeholders()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  if not vim.api.nvim_tabpage_is_valid(cur_tab) then
    return
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(cur_tab)) do
    if vim.api.nvim_win_is_valid(win) then
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.bo[buf].filetype == "womni_placeholder" then
        local sid = vim.b[buf].womni_session_id
        local sess = sid and store.get_session(sid) or nil
        if sess then
          M.render_placeholder(sess, win)
        end
      end
    end
  end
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
  if name and name ~= "" and vim.bo[buf].buftype == "" and is_existing_file(name) then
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
    if M.is_sidebar_win(win) or M.is_floating_win(win) or M.is_aux_win(win) then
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
          total_w = total_w + cw
          total_h = math.max(total_h, chh)
        else
          total_w = math.max(total_w, cw)
          total_h = total_h + chh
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
  if space.last_win and vim.api.nvim_win_is_valid(space.last_win) and not M.is_sidebar_win(space.last_win) and not M.is_aux_win(space.last_win) then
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

local function buf_for_pane_desc(pane, live_buf)
  if live_buf and vim.api.nvim_buf_is_valid(live_buf) and not splash.is_splash_buf(live_buf) then
    return live_buf
  end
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
  elseif pane.kind == "file" and is_existing_file(pane.path) then
    local buf = vim.fn.bufadd(pane.path)
    pcall(vim.fn.bufload, buf)
    if vim.api.nvim_buf_is_valid(buf) then
      vim.bo[buf].buflisted = true
    end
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

local function apply_layout_node(node, target_win, last_focused, state_out, path_key)
  if not node then
    return true
  end
  path_key = path_key or "root"
  if node.type == "leaf" then
    local live_buf = state_out.live_bufs and state_out.live_bufs[path_key] or nil
    local buf = buf_for_pane_desc(node.pane, live_buf)
    if vim.api.nvim_win_is_valid(target_win) then
      local prev_buf = vim.api.nvim_win_get_buf(target_win)
      vim.api.nvim_win_set_buf(target_win, buf)
      unlist_if_empty_unnamed(prev_buf)
      if splash.is_splash_buf(buf) then
        splash.apply_win_opts(target_win)
        splash.render(buf, target_win)
      elseif vim.bo[buf].filetype == "womni_placeholder" then
        apply_placeholder_win_opts(target_win)
        local sid = vim.b[buf].womni_session_id
        local sess = sid and store.get_session(sid) or nil
        if sess then
          M.render_placeholder(sess, target_win)
        end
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
    if not apply_layout_node(child, w, last_focused, state_out, path_key .. "." .. tostring(i)) then
      complete = false
    end
  end
  return complete
end

function M.restore_layout(space, opts)
  opts = opts or {}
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
  local state_out = { focus_win = nil, live_bufs = opts.live_bufs }
  local complete = apply_layout_node(space.layout, root_win, space.last_focused, state_out, "root")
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

local function layout_has_active_content(node)
  if type(node) ~= "table" then
    return false
  end
  if node.type == "leaf" then
    local pane = node.pane
    if not pane then
      return false
    end
    if pane.kind == "file" and is_existing_file(pane.path) then
      return true
    end
    if pane.kind == "session" and pane.session_id then
      local sess = store.get_session(pane.session_id)
      if sess and (sess.status ~= "stopped" or (sess.bufnr ~= nil and vim.api.nvim_buf_is_valid(sess.bufnr))) then
        return true
      end
    end
    return false
  elseif node.type == "row" or node.type == "col" then
    for _, ch in ipairs(node.children or {}) do
      if layout_has_active_content(ch) then
        return true
      end
    end
    return false
  end
  return false
end

local function prune_stale_layout(node)
  if type(node) ~= "table" then
    return nil
  end
  if node.type == "leaf" then
    local pane = node.pane
    if not pane or pane.kind == "empty" then
      return nil
    end
    if pane.kind == "file" and not is_existing_file(pane.path) then
      return nil
    end
    if pane.kind == "session" and (not pane.session_id or store.get_session(pane.session_id) == nil) then
      return nil
    end
    return node
  elseif node.type == "row" or node.type == "col" then
    local kept = {}
    for _, ch in ipairs(node.children or {}) do
      local c = prune_stale_layout(ch)
      if c then
        table.insert(kept, c)
      end
    end
    if #kept == 0 then
      return nil
    elseif #kept == 1 then
      return kept[1]
    else
      local copy = vim.tbl_extend("force", {}, node)
      copy.children = kept
      return copy
    end
  end
  return nil
end

function M.ensure_inline_splash(tabpage)
  local tab = tabpage or vim.api.nvim_get_current_tabpage()
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return nil
  end
  local mains = M.main_windows(tab)
  if #mains == 1 and vim.api.nvim_win_is_valid(mains[1]) then
    local b = vim.api.nvim_win_get_buf(mains[1])
    if not splash.is_splash_buf(b) and vim.bo[b].filetype ~= "womni_placeholder" and is_replaceable_buf(b) then
      return splash.show_in_win(mains[1])
    end
  end
  return nil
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
  if space.layout and layout_has_active_content(space.layout) then
    local pruned = prune_stale_layout(space.layout)
    if pruned then
      space.layout = pruned
      M.restore_layout(space)
    else
      M.ensure_inline_splash(tab)
    end
  else
    M.ensure_inline_splash(tab)
  end
  local mains = M.main_windows(tab)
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
    if space.last_win and vim.api.nvim_win_is_valid(space.last_win) and not M.is_sidebar_win(space.last_win) and not M.is_aux_win(space.last_win) then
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
    local sb_win = nil
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      if M.is_sidebar_win(w) then
        sb_win = w
        break
      end
    end
    local opened_win = nil
    if sb_win and vim.api.nvim_win_is_valid(sb_win) then
      local ok_o, w = pcall(vim.api.nvim_open_win, bufnr, true, { split = "right", win = sb_win })
      if ok_o and w then
        opened_win = w
        local safe_w = require("womni.sidebar").desired_width()
        pcall(vim.api.nvim_win_set_width, sb_win, safe_w)
      end
    end
    if not opened_win then
      local ok_sp = pcall(vim.cmd, "rightbelow vsplit")
      opened_win = vim.api.nvim_get_current_win()
      if ok_sp and vim.api.nvim_win_is_valid(opened_win) then
        vim.api.nvim_win_set_buf(opened_win, bufnr)
      end
    end
    if opened_win and vim.api.nvim_win_is_valid(opened_win) then
      reset_main_win_opts(opened_win)
      space.last_win = opened_win
    end
    return opened_win
  end

  local anchor = mains[1]
  if opts.target_win
    and vim.api.nvim_win_is_valid(opts.target_win)
    and vim.api.nvim_win_get_tabpage(opts.target_win) == tab
    and not M.is_sidebar_win(opts.target_win)
    and not M.is_floating_win(opts.target_win)
    and not M.is_aux_win(opts.target_win)
  then
    anchor = opts.target_win
  elseif space.last_win
    and vim.api.nvim_win_is_valid(space.last_win)
    and vim.api.nvim_win_get_tabpage(space.last_win) == tab
    and not M.is_sidebar_win(space.last_win)
    and not M.is_floating_win(space.last_win)
    and not M.is_aux_win(space.last_win)
  then
    anchor = space.last_win
  end

  local explicit_split = opts.force_split == true or (opts.split_cmd ~= nil and opts.split_cmd ~= "")
  if opts.reuse_placeholder_bufnr and not explicit_split then
    local pw = M.find_win_with_buf(tab, opts.reuse_placeholder_bufnr)
    if pw then
      local prev_buf = vim.api.nvim_win_get_buf(pw)
      local was_ui = splash.is_splash_buf(prev_buf) or vim.bo[prev_buf].filetype == "womni_placeholder"
      vim.api.nvim_win_set_buf(pw, bufnr)
      if was_ui then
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
    M.clear_zoom(space)
    local prev_buf = vim.api.nvim_win_get_buf(target_win)
    local was_ui = splash.is_splash_buf(prev_buf) or vim.bo[prev_buf].filetype == "womni_placeholder"
    vim.api.nvim_win_set_buf(target_win, bufnr)
    if was_ui then
      reset_main_win_opts(target_win)
    end
    vim.api.nvim_set_current_win(target_win)
    space.last_win = target_win
    return target_win
  end

  M.clear_zoom(space)
  partial_layout[space.id] = nil
  vim.api.nvim_set_current_win(anchor)
  local ok_sp = pcall(vim.cmd, opts.split_cmd or "rightbelow vsplit")
  if not ok_sp then
    local prev_buf = vim.api.nvim_win_get_buf(anchor)
    local was_ui = splash.is_splash_buf(prev_buf) or vim.bo[prev_buf].filetype == "womni_placeholder"
    vim.api.nvim_win_set_buf(anchor, bufnr)
    if was_ui then
      reset_main_win_opts(anchor)
    end
    vim.api.nvim_set_current_win(anchor)
    space.last_win = anchor
    return anchor
  end
  local new_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(new_win, bufnr)
  reset_main_win_opts(new_win)
  space.last_win = new_win
  return new_win
end

local function collect_live_bufs(raw_node, out_map, path_key)
  if type(raw_node) ~= "table" then
    return nil
  end
  path_key = path_key or "root"
  local kind = raw_node[1]
  if kind == "leaf" then
    local win = raw_node[2]
    if not win or not vim.api.nvim_win_is_valid(win) or M.is_sidebar_win(win) or M.is_floating_win(win) or M.is_aux_win(win) then
      return nil
    end
    out_map[path_key] = vim.api.nvim_win_get_buf(win)
    return true
  elseif kind == "row" or kind == "col" then
    local kept_idx = 0
    local single_buf = nil
    for _, ch in ipairs(raw_node[2] or {}) do
      local sub_map = {}
      local ok_ch = collect_live_bufs(ch, sub_map, path_key .. "." .. tostring(kept_idx + 1))
      if ok_ch then
        kept_idx = kept_idx + 1
        for k, v in pairs(sub_map) do
          out_map[k] = v
          single_buf = v
        end
      end
    end
    if kept_idx == 0 then
      return nil
    elseif kept_idx == 1 then
      local to_del = {}
      for k in pairs(out_map) do
        if vim.startswith(k, path_key .. ".") then
          table.insert(to_del, k)
        end
      end
      for _, k in ipairs(to_del) do
        out_map[k] = nil
      end
      out_map[path_key] = single_buf
    end
    return true
  end
  return nil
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
    M.restore_layout(space, { live_bufs = saved.live_bufs })
    restore_zoom_bufhidden(saved)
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
    and not M.is_aux_win(target_win)
  then
    win = target_win
  elseif space.last_win
    and vim.api.nvim_win_is_valid(space.last_win)
    and vim.api.nvim_win_get_tabpage(space.last_win) == space.tabpage
    and not M.is_sidebar_win(space.last_win)
    and not M.is_floating_win(space.last_win)
    and not M.is_aux_win(space.last_win)
  then
    win = space.last_win
  end
  local snap = M.snapshot_layout(space)
  local tabnr = vim.api.nvim_tabpage_get_number(space.tabpage)
  local live_bufs = {}
  collect_live_bufs(vim.fn.winlayout(tabnr), live_bufs, "root")
  local bufhidden_restore = {}
  for _, bnr in pairs(live_bufs) do
    if bnr and vim.api.nvim_buf_is_valid(bnr) and vim.bo[bnr].bufhidden == "wipe" and not splash.is_splash_buf(bnr) then
      bufhidden_restore[bnr] = "wipe"
      pcall(function()
        vim.bo[bnr].bufhidden = "hide"
      end)
    end
  end
  zoom_state[space.id] = {
    layout = vim.deepcopy(snap),
    last_focused = describe_win(win),
    live_bufs = live_bufs,
    bufhidden_restore = bufhidden_restore,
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
    and not M.is_aux_win(target_win)
  then
    win = target_win
  elseif space and space.last_win
    and vim.api.nvim_win_is_valid(space.last_win)
    and vim.api.nvim_win_get_tabpage(space.last_win) == tab
    and not M.is_sidebar_win(space.last_win)
    and not M.is_floating_win(space.last_win)
    and not M.is_aux_win(space.last_win)
  then
    win = space.last_win
  end
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false, "no pane to close"
  end
  if space then
    M.clear_zoom(space)
    partial_layout[space.id] = nil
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
  if M.is_floating_win(win) or M.is_sidebar_win(win) or M.is_aux_win(win) then
    return
  end
  local sp = store.get_space_by_tabpage(vim.api.nvim_get_current_tabpage())
  if sp then
    if zoom_state[sp.id] and #M.main_windows(vim.api.nvim_get_current_tabpage()) > 1 then
      M.clear_zoom(sp)
    end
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
      local width = require("womni.sidebar").desired_width()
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
  M.clear_zoom(sp)
  partial_layout[sp.id] = nil
end

return M
