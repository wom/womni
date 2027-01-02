local actions = require("womni.actions")
local config = require("womni.config")
local git = require("womni.git")
local journal = require("womni.journal")
local menu = require("womni.menu")
local notify = require("womni.notify")
local providers = require("womni.providers")
local review = require("womni.review")
local sidebar = require("womni.sidebar")
local spaces = require("womni.spaces")
local splash = require("womni.splash")
local status = require("womni.status")
local store = require("womni.store")
local terminal = require("womni.terminal")

local M = {}

local augroup = vim.api.nvim_create_augroup("womni", { clear = true })
local initialized = false
local loaded_store_path = nil
local activated = false
local mapped_menu_key = nil
local mapped_left_mouse = false
local mapped_right_mouse = false
local mapped_scroll = false

local function is_womni_active()
  if activated or sidebar.is_open() or store.state.audit_done then
    return true
  end
  for _, sp in ipairs(store.state.spaces) do
    if sp.tabpage and vim.api.nvim_tabpage_is_valid(sp.tabpage) then
      return true
    end
  end
  for _, sess in ipairs(store.all_sessions()) do
    if sess.bufnr and vim.api.nvim_buf_is_valid(sess.bufnr) then
      return true
    end
  end
  return false
end

function M.mark_activated()
  activated = true
end

function M.is_activated()
  return is_womni_active()
end

function M.reset_activated()
  activated = false
end

local function wire_callbacks()
  status.set_sidebar_win_fn(sidebar.is_sidebar_win)
  status.set_transition_listener(notify.on_transition)
  spaces.set_sidebar_callbacks({
    is_sidebar_win = sidebar.is_sidebar_win,
    sync_tab = sidebar.sync_tab,
  })
  spaces.set_placeholder_resume_fn(function(sess)
    actions.open_session(sess.id)
  end)
  spaces.set_placeholder_forget_fn(function(sess)
    actions.forget_stopped(sess.id)
  end)
  sidebar.set_callbacks({
    open_session = function(sid, opts) actions.open_session(sid, opts) end,
    switch_space = function(spid) actions.select_space(spid) end,
    open_review = function(opts) actions.open_review(opts) end,
    toggle_view = function() actions.toggle_view() end,
    toggle_compact = function() actions.toggle_compact() end,
    next_input = function() actions.next_input() end,
    next_done = function() actions.next_done() end,
    open_menu = function() menu.open() end,
    rename_session = function(sid) actions.rename_session(sid) end,
    rename_space = function(spid) actions.rename_space(spid) end,
    open_context = function(item, ctx_opts) menu.open_context(item, ctx_opts) end,
    new_space = function() actions.new_space() end,
    delete_space = function(spid) actions.delete_space(spid) end,
    open_new_session = function(spid, ctx_opts) menu.open_new_session(spid, ctx_opts) end,
    stop_session = function(sid) actions.stop_current(sid) end,
    forget_session = function(sid) actions.forget_stopped(sid) end,
    open_goto = function() actions.goto_picker() end,
  })
  splash.set_callbacks({
    start_provider = function(prov) actions.start_provider(prov) end,
    next_input = function() actions.next_input() end,
    next_done = function() actions.next_done() end,
    open_review = function(opts) actions.open_review(opts) end,
    new_space = function() actions.new_space() end,
    open_menu = function() menu.open() end,
    setup_hooks = function() actions.setup_hooks() end,
    open_goto = function() actions.goto_picker() end,
  })
  journal.set_handler(function(sess, ev, opts)
    providers.apply_event(sess, ev, opts)
  end)
  store.clear_listeners()
  store.on_change(function()
    if sidebar.is_open() then
      sidebar.render()
    end
    splash.render_all()
    spaces.render_all_placeholders()
    if is_womni_active() then
      notify.update_window_title()
    end
  end)
end

local function register_commands()
  vim.api.nvim_create_user_command("Womni", function()
    activated = true
    actions.focus_sidebar()
  end, { desc = "Open or focus the womni global sidebar" })

  vim.api.nvim_create_user_command("WomniToggle", function()
    activated = true
    actions.toggle_sidebar()
  end, { desc = "Toggle the womni global sidebar" })

  vim.api.nvim_create_user_command("WomniStart", function(opts)
    activated = true
    local args = opts.fargs
    local prov = args[1] or "shell"
    local cwd = args[2]
    actions.start_provider(prov, cwd)
  end, {
    nargs = "+",
    complete = function(arglead, cmdline)
      local before = cmdline:gsub("%s+$", "")
      local parts = vim.split(before, "%s+", { trimempty = true })
      local on_second_arg = (#parts >= 2 and cmdline:match("%s$")) or #parts >= 3
      if on_second_arg then
        return vim.fn.getcompletion(arglead, "dir")
      end
      local candidates = { "codex", "copilot", "claude", "agy", "shell" }
      return vim.tbl_filter(function(c)
        return vim.startswith(c, arglead)
      end, candidates)
    end,
    desc = "Start a CLI agent or shell in the active Space",
  })

  vim.api.nvim_create_user_command("WomniToggleView", function()
    actions.toggle_view()
  end, { desc = "Toggle womni sidebar between Agents and Spaces views" })

  vim.api.nvim_create_user_command("WomniCompact", function()
    activated = true
    actions.toggle_compact()
  end, { desc = "Toggle compact 4-column womni sidebar icon rail" })

  vim.api.nvim_create_user_command("WomniMenu", function()
    activated = true
    menu.open()
  end, { desc = "Open the womni floating popup menu" })

  vim.api.nvim_create_user_command("WomniNextInput", function()
    activated = true
    actions.next_input()
  end, { desc = "Jump to the oldest agent needing input across all Spaces" })

  vim.api.nvim_create_user_command("WomniNextDone", function()
    activated = true
    actions.next_done()
  end, { desc = "Jump to the oldest unread completion across all Spaces" })

  vim.api.nvim_create_user_command("WomniBack", function()
    actions.back()
  end, { desc = "Return to the pre-triage Space and exact pane" })

  vim.api.nvim_create_user_command("WomniScrollback", function()
    actions.scrollback()
  end, { desc = "Open active tmux session scrollback in a scratch buffer" })

  vim.api.nvim_create_user_command("WomniZoom", function()
    actions.toggle_zoom()
  end, { desc = "Toggle zoom on the active womni pane" })

  vim.api.nvim_create_user_command("WomniReview", function()
    activated = true
    actions.open_review()
  end, { desc = "Audit and review detached background sessions" })

  vim.api.nvim_create_user_command("WomniSplash", function()
    activated = true
    actions.open_splash()
  end, { desc = "Open the womni welcome popup" })

  vim.api.nvim_create_user_command("WomniCopilotResume", function()
    activated = true
    actions.resume_copilot_session()
  end, { desc = "Browse and resume a saved GitHub Copilot CLI session" })

  vim.api.nvim_create_user_command("WomniGoto", function()
    activated = true
    actions.goto_picker()
  end, { desc = "Fuzzy-jump to any womni Space or session" })

  vim.api.nvim_create_user_command("WomniWorktree", function(opts)
    activated = true
    local branch = opts.args ~= "" and opts.args or nil
    actions.new_worktree(nil, branch)
  end, { nargs = "?", desc = "Create and open a git worktree as a child Space" })

  vim.api.nvim_create_user_command("WomniSetupHooks", function()
    actions.setup_hooks()
  end, { desc = "Idempotently install womni hook entries for Codex, Copilot, Claude Code, and agy" })

  vim.api.nvim_create_user_command("WomniSpace", function(opts)
    activated = true
    local args = opts.fargs
    if #args == 0 then
      actions.new_space()
      return
    end
    local name = args[1]
    local dir = args[2]
    local existing = store.get_space_by_name(name)
    if existing and not dir then
      actions.select_space(existing.id)
    elseif existing and dir then
      vim.notify("womni: Space already exists: " .. name .. " (use :WomniSpaceDir to change its directory)", vim.log.levels.WARN)
    else
      actions.new_space(name, dir)
    end
  end, {
    nargs = "*",
    complete = function(arglead, cmdline)
      local before = cmdline:gsub("%s+$", "")
      local parts = vim.split(before, "%s+", { trimempty = true })
      local on_second_arg = (#parts >= 2 and cmdline:match("%s$")) or #parts >= 3
      if on_second_arg then
        return vim.fn.getcompletion(arglead, "dir")
      end
      local names = {}
      for _, sp in ipairs(store.state.spaces) do
        if vim.startswith(sp.name, arglead) then
          table.insert(names, sp.name)
        end
      end
      return names
    end,
    desc = "Create or switch to a womni Space",
  })

  vim.api.nvim_create_user_command("WomniStop", function()
    actions.stop_current()
  end, { desc = "Stop the active womni session" })

  vim.api.nvim_create_user_command("WomniForget", function()
    actions.forget_stopped()
  end, { desc = "Forget a stopped womni session" })

  vim.api.nvim_create_user_command("WomniRename", function(opts)
    local label = opts.args ~= "" and opts.args or nil
    actions.rename_session(nil, label)
  end, { nargs = "?", desc = "Set manual label on the active womni session" })

  vim.api.nvim_create_user_command("WomniRenameSpace", function(opts)
    local name = opts.args ~= "" and opts.args or nil
    actions.rename_space(nil, name)
  end, { nargs = "?", desc = "Rename the active womni Space" })

  vim.api.nvim_create_user_command("WomniSpaceDir", function(opts)
    local dir = opts.args ~= "" and opts.args or nil
    actions.set_space_dir(nil, dir)
  end, { nargs = "?", complete = "dir", desc = "Change the active womni Space directory" })

  vim.api.nvim_create_user_command("WomniDeleteSpace", function(opts)
    local sp_id = nil
    if opts.args ~= "" then
      local sp = store.get_space_by_name(opts.args)
      if not sp then
        vim.notify("womni: Space not found: " .. opts.args, vim.log.levels.WARN)
        return
      end
      sp_id = sp.id
    end
    actions.delete_space(sp_id, { force = opts.bang })
  end, {
    bang = true,
    nargs = "?",
    complete = function(arglead)
      local names = {}
      for _, sp in ipairs(store.state.spaces) do
        if vim.startswith(sp.name, arglead) then
          table.insert(names, sp.name)
        end
      end
      return names
    end,
    desc = "Delete a womni Space (use ! to skip confirmation)",
  })
end

local function register_keymaps()
  local key = config.get().menu_key
  if mapped_menu_key and mapped_menu_key ~= key then
    pcall(vim.keymap.del, { "n", "t" }, mapped_menu_key)
    mapped_menu_key = nil
  end
  if key and key ~= "" then
    vim.keymap.set("n", key, function()
      menu.open()
    end, { silent = true, desc = "Open womni popup menu" })
    vim.keymap.set("t", key, function()
      local pre = {
        win = vim.api.nvim_get_current_win(),
        buf = vim.api.nvim_get_current_buf(),
        mode = "t",
      }
      pcall(vim.cmd, "stopinsert")
      vim.schedule(function()
        menu.open(pre)
      end)
    end, { silent = true, desc = "Open womni popup menu" })
    mapped_menu_key = key
  end
  if mapped_left_mouse then
    pcall(vim.keymap.del, { "n", "t" }, "<LeftMouse>")
    mapped_left_mouse = false
  end
  if mapped_right_mouse then
    pcall(vim.keymap.del, { "n", "t" }, "<RightMouse>")
    mapped_right_mouse = false
  end
  local map_sidebar_mouse = config.get().click_to_open ~= false
  local map_pane_right = config.get().pane_right_click ~= false
  if map_sidebar_mouse or map_pane_right then
    local function handle_click(in_terminal)
      local pos = vim.fn.getmousepos()
      if pos and pos.winid and pos.winid > 0 and sidebar.is_sidebar_win(pos.winid) then
        if pos.line and pos.line >= 1 and pos.wincol and pos.wincol >= 1 and sidebar.has_clickable_row(pos.line, pos.wincol) then
          local winid, line, wincol, screenrow, screencol = pos.winid, pos.line, pos.wincol, pos.screenrow, pos.screencol
          vim.schedule(function()
            sidebar.activate_line(winid, line, wincol, { screenrow = screenrow, screencol = screencol })
          end)
          return in_terminal and "<C-\\><C-n>" or ""
        end
      end
      return "<LeftMouse>"
    end
    local function handle_right_click(in_terminal)
      local pos = vim.fn.getmousepos()
      if map_sidebar_mouse and pos and pos.winid and pos.winid > 0 and sidebar.is_sidebar_win(pos.winid) then
        local winid, line, screenrow, screencol = pos.winid, pos.line or 0, pos.screenrow, pos.screencol
        vim.schedule(function()
          sidebar.right_click_line(winid, line, { screenrow = screenrow, screencol = screencol })
        end)
        return in_terminal and "<C-\\><C-n>" or ""
      elseif map_pane_right
        and pos and pos.winid and pos.winid > 0
        and vim.api.nvim_win_is_valid(pos.winid)
        and not sidebar.is_sidebar_win(pos.winid)
        and not spaces.is_floating_win(pos.winid)
      then
        local tab = vim.api.nvim_win_get_tabpage(pos.winid)
        local sp = store.get_space_by_tabpage(tab)
        local buf = vim.api.nvim_win_get_buf(pos.winid)
        local sess = store.get_session_by_bufnr(buf)
        if (sp ~= nil or sess ~= nil) and vim.b[buf].womni_right_click_passthrough ~= true then
          local winid, screenrow, screencol = pos.winid, pos.screenrow, pos.screencol
          local cur_win = vim.api.nvim_get_current_win()
          local cur_buf = vim.api.nvim_get_current_buf()
          local pre_menu = {
            win = cur_win,
            buf = cur_buf,
            mode = in_terminal and "t" or vim.api.nvim_get_mode().mode,
          }
          vim.schedule(function()
            menu.open_pane_context(winid, {
              screenrow = screenrow,
              screencol = screencol,
              pre_menu = pre_menu,
            })
          end)
          return in_terminal and "<C-\\><C-n>" or ""
        end
      end
      return "<RightMouse>"
    end
    if map_sidebar_mouse then
      vim.keymap.set("n", "<LeftMouse>", function() return handle_click(false) end, { expr = true, silent = true, desc = "Click womni sidebar row" })
      vim.keymap.set("t", "<LeftMouse>", function() return handle_click(true) end, { expr = true, silent = true, desc = "Click womni sidebar row" })
      mapped_left_mouse = true
    end
    vim.keymap.set("n", "<RightMouse>", function() return handle_right_click(false) end, { expr = true, silent = true, desc = "Right-click womni sidebar or pane menu" })
    vim.keymap.set("t", "<RightMouse>", function() return handle_right_click(true) end, { expr = true, silent = true, desc = "Right-click womni sidebar or pane menu" })
    mapped_right_mouse = true
  end
  if mapped_scroll then
    pcall(vim.keymap.del, "n", "<ScrollWheelUp>")
    pcall(vim.keymap.del, "n", "<ScrollWheelDown>")
    mapped_scroll = false
  end
  local function handle_scroll(is_up)
    local pos = vim.fn.getmousepos()
    if pos and pos.winid and pos.winid > 0
      and vim.api.nvim_win_is_valid(pos.winid)
      and not sidebar.is_sidebar_win(pos.winid)
      and not spaces.is_floating_win(pos.winid)
    then
      local buf = vim.api.nvim_win_get_buf(pos.winid)
      if store.get_session_by_bufnr(buf) ~= nil and vim.bo[buf].buftype == "terminal" then
        local col = math.max(1, pos.wincol or 1)
        local row = math.max(1, pos.winrow or 1)
        local btn = is_up and 64 or 65
        if terminal.send_scroll_seq(buf, string.format("\27[<%d;%d;%dM", btn, col, row)) then
          return ""
        end
      end
    end
    return is_up and "<ScrollWheelUp>" or "<ScrollWheelDown>"
  end
  vim.keymap.set("n", "<ScrollWheelUp>", function() return handle_scroll(true) end, { expr = true, silent = true, desc = "Scroll womni tmux pane up" })
  vim.keymap.set("n", "<ScrollWheelDown>", function() return handle_scroll(false) end, { expr = true, silent = true, desc = "Scroll womni tmux pane down" })
  mapped_scroll = true
end

local function register_autocmds()
  vim.api.nvim_clear_autocmds({ group = augroup })

  vim.api.nvim_create_autocmd("TabLeave", {
    group = augroup,
    callback = function()
      local sp = store.get_space_by_tabpage(vim.api.nvim_get_current_tabpage())
      if sp then
        spaces.snapshot_layout(sp)
      end
    end,
  })

  vim.api.nvim_create_autocmd("TabEnter", {
    group = augroup,
    callback = function()
      sidebar.sync_tab(vim.api.nvim_get_current_tabpage())
      local sp = store.get_space_by_tabpage(vim.api.nvim_get_current_tabpage())
      if sp then
        store.state.active_space_id = sp.id
      end
      status.acknowledge_viewed()
      if is_womni_active() then
        splash.render_all()
        notify.update_window_title()
        git.refresh_spaces(function()
          if sidebar.is_open() then
            sidebar.render()
          end
        end)
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "WinEnter", "BufEnter" }, {
    group = augroup,
    callback = function(ev)
      spaces.on_win_enter()
      if ev.buf and vim.api.nvim_buf_is_valid(ev.buf) then
        terminal.sync_buf_title(ev.buf)
      end
      status.acknowledge_viewed()
      if sidebar.is_open() then
        local cur_win = vim.api.nvim_get_current_win()
        if not sidebar.is_sidebar_win(cur_win) and not spaces.is_floating_win(cur_win) then
          if not sidebar.ensure_width() then
            sidebar.render()
          end
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd("WinClosed", {
    group = augroup,
    callback = function(ev)
      spaces.on_win_closed(ev.match)
      if sidebar.is_open() then
        vim.schedule(function()
          sidebar.ensure_width()
        end)
      end
    end,
  })

  vim.api.nvim_create_autocmd("WinResized", {
    group = augroup,
    callback = function()
      sidebar.on_win_resized()
      splash.render_all()
      spaces.render_all_placeholders()
    end,
  })

  vim.api.nvim_create_autocmd("ColorScheme", {
    group = augroup,
    callback = function()
      config.setup_highlights()
    end,
  })

  vim.api.nvim_create_autocmd("TermRequest", {
    group = augroup,
    callback = function(ev)
      -- Neovim 0.11+ passes ev.data.sequence; Neovim 0.10 passes string ev.data / vim.v.termrequest
      local seq = (type(ev.data) == "table" and ev.data.sequence)
        or (type(ev.data) == "string" and ev.data)
        or vim.v.termrequest
      if seq then
        terminal.handle_term_request(ev.buf, seq)
      end
    end,
  })

  vim.api.nvim_create_autocmd("FocusLost", {
    group = augroup,
    callback = function()
      status.set_ui_focused(false)
    end,
  })

  vim.api.nvim_create_autocmd("FocusGained", {
    group = augroup,
    callback = function()
      status.set_ui_focused(true)
      if is_womni_active() then
        splash.invalidate_hooks_cache()
        journal.replay_all()
      end
      status.acknowledge_viewed()
      if is_womni_active() then
        splash.render_all()
        notify.update_window_title()
        git.refresh_spaces(function()
          if sidebar.is_open() then
            sidebar.render()
          end
        end)
      end
    end,
  })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = augroup,
    callback = function()
      review.stop_poll_timer()
      if is_womni_active() and not store.is_unreadable() then
        spaces.snapshot_all()
        store.save()
      end
      journal.stop()
      providers.stop_all_watches()
    end,
  })

  vim.api.nvim_create_autocmd("StdinReadPre", {
    group = augroup,
    once = true,
    callback = function()
      review.mark_stdin_read()
    end,
  })

  vim.api.nvim_create_autocmd("VimEnter", {
    group = augroup,
    callback = function()
      if review.should_auto_audit() then
        activated = true
        review.audit()
        if store.state.active_space_id and store.get_space(store.state.active_space_id) then
          spaces.switch_space(store.state.active_space_id)
        end
        sidebar.open()
        spaces.ensure_inline_splash()
        review.start_poll_timer()
      end
    end,
  })
end

function M.setup(opts)
  config.setup(opts)
  local target_store = config.store_path()
  local store_empty = (#store.state.spaces == 0 and next(store.state.sessions) == nil)
  if not initialized or loaded_store_path ~= target_store or store_empty then
    if opts and opts.default_view then
      store.state.sidebar_view = opts.default_view
    end
    if opts and opts.sidebar_width then
      store.state.sidebar_width = opts.sidebar_width
    end
    -- Load persisted store quietly if it exists (never creating dirs or mutating files on startup)
    store.load(target_store)
    loaded_store_path = target_store
    if store.is_unreadable() then
      vim.notify(
        "womni: state file unreadable (" .. tostring(store.load_error()) .. "); saves paused to preserve file",
        vim.log.levels.ERROR
      )
    end
  end
  wire_callbacks()
  register_commands()
  register_keymaps()
  register_autocmds()
  if initialized and review.reconfigure_poll_timer then
    review.reconfigure_poll_timer()
  end
  initialized = true
  vim.g.loaded_womni = true
  return M
end

function M.is_initialized()
  return initialized
end

return M
