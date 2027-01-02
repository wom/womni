local config = require("womni.config")
local hooks = require("womni.hooks")
local providers = require("womni.providers")
local store = require("womni.store")
local util = require("womni.util")

local M = {}

local ns = vim.api.nvim_create_namespace("womni_splash")
local callbacks = {}
local popup_win = nil
local popup_buf = nil
local welcome_shown = false
local hooks_cache = nil
local hooks_cache_at = 0
local HOOKS_CACHE_TTL_SEC = 5

function M.invalidate_hooks_cache()
  hooks_cache = nil
  hooks_cache_at = 0
end

local function get_outdated_hooks(opts)
  if opts and opts.outdated ~= nil then
    return opts.outdated
  end
  local now = util.now()
  if (not (opts and opts.force_hooks)) and hooks_cache ~= nil and (now - hooks_cache_at) < HOOKS_CACHE_TTL_SEC then
    return hooks_cache
  end
  hooks_cache = hooks.outdated_installed()
  hooks_cache_at = now
  return hooks_cache
end

local LOGO = {
  "██╗    ██╗  ██████╗  ███╗   ███╗ ███╗   ██╗ ██╗",
  "██║    ██║ ██╔═══██╗ ████╗ ████║ ████╗  ██║ ██║",
  "██║ █╗ ██║ ██║   ██║ ██╔████╔██║ ██╔██╗ ██║ ██║",
  "██║███╗██║ ██║   ██║ ██║╚██╔╝██║ ██║╚██╗██║ ██║",
  "╚███╔███╔╝ ╚██████╔╝ ██║ ╚═╝ ██║ ██║ ╚████║ ██║",
  " ╚══╝╚══╝   ╚═════╝  ╚═╝     ╚═╝ ╚═╝  ╚═══╝ ╚═╝",
}

local ORNAMENT = "◆  ·  ─────────────────────────  ·  ◆"
local SUBTITLE = "o m n i   a g e n t   d e c k"

local SHADOW_CHARS = {
  ["╗"] = true,
  ["╝"] = true,
  ["═"] = true,
  ["║"] = true,
  ["╚"] = true,
  ["╔"] = true,
}

function M.set_callbacks(cbs)
  callbacks = cbs or {}
end

function M.is_popup_open()
  return popup_win ~= nil and vim.api.nvim_win_is_valid(popup_win)
end

function M.close_popup()
  local win = popup_win
  popup_win = nil
  popup_buf = nil
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_close, win, true)
  end
end

function M.reset()
  M.close_popup()
  welcome_shown = false
  M.invalidate_hooks_cache()
end

function M.is_splash_buf(buf)
  return buf ~= nil and vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == "womni_splash"
end

function M.apply_win_opts(win)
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

function M.restore_win_opts(win)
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

local function setup_keymaps(buf)
  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
  end
  map("c", function()
    if callbacks.start_provider then callbacks.start_provider("codex") end
  end, "Start Codex")
  map("p", function()
    if callbacks.start_provider then callbacks.start_provider("copilot") end
  end, "Start Copilot")
  map("l", function()
    if callbacks.start_provider then callbacks.start_provider("claude") end
  end, "Start Claude")
  map("a", function()
    if callbacks.start_provider then callbacks.start_provider("agy") end
  end, "Start agy")
  map("t", function()
    if callbacks.start_provider then callbacks.start_provider("shell") end
  end, "Start Shell")
  map("n", function()
    if callbacks.next_input then callbacks.next_input() end
  end, "Next agent needing input")
  map("d", function()
    if callbacks.next_done then callbacks.next_done() end
  end, "Next done agent")
  map("r", function()
    if callbacks.open_review then callbacks.open_review() end
  end, "Review background sessions")
  map("N", function()
    if callbacks.new_space then callbacks.new_space() end
  end, "New Space")
  map("m", function()
    if callbacks.open_menu then callbacks.open_menu() end
  end, "Open womni menu")
  map("H", function()
    if callbacks.setup_hooks then callbacks.setup_hooks() end
  end, "Setup/update womni hooks")
  map("g", function()
    if callbacks.open_goto then callbacks.open_goto() end
  end, "Goto Space or session")
end

function M.create_buf()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  vim.bo[buf].filetype = "womni_splash"
  vim.bo[buf].modifiable = false
  setup_keymaps(buf)

  vim.api.nvim_create_autocmd("BufWinLeave", {
    buffer = buf,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
        M.restore_win_opts(win)
      end
    end,
  })

  return buf
end

local function build_status_line(sp)
  local counts = { needs_you = 0, working = 0, done = 0, idle = 0, initial = 0, unknown = 0 }
  local sessions = sp and store.sessions_in_space(sp.id) or store.all_sessions()
  local agent_total = 0
  for _, sess in ipairs(sessions) do
    if providers.is_session_agent(sess) and sess.status ~= "stopped" then
      agent_total = agent_total + 1
      local st = sess.status or "unknown"
      if counts[st] ~= nil then
        counts[st] = counts[st] + 1
      end
    end
  end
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
  if counts.idle > 0 then
    table.insert(parts, string.format("%d idle", counts.idle))
  end
  if counts.initial > 0 then
    table.insert(parts, string.format("%d initial", counts.initial))
  end
  if counts.unknown > 0 then
    table.insert(parts, string.format("%d unknown", counts.unknown))
  end
  if sp then
    local label = sp.name .. "  ·  " .. util.short_dir(sp.dir)
    if #parts > 0 then
      return label .. "  ·  " .. table.concat(parts, " · "), (counts.needs_you > 0) and "WomniNeedsYou" or "WomniHeader"
    elseif agent_total == 0 then
      return label .. "  ·  no active agents", "WomniHeader"
    end
    return label, "WomniHeader"
  end
  if #parts > 0 then
    return table.concat(parts, " · "), (counts.needs_you > 0) and "WomniNeedsYou" or "WomniHeader"
  end
  return "no space selected  ·  press [N] to create one", "WomniSplashSub"
end

local function highlight_logo_line(buf, row_idx, line, logo_hl)
  local col = 0
  local nbytes = #line
  local pos = 1
  while pos <= nbytes do
    local b = line:byte(pos)
    local char_len = 1
    if b >= 240 then
      char_len = 4
    elseif b >= 224 then
      char_len = 3
    elseif b >= 192 then
      char_len = 2
    end
    local ch = line:sub(pos, pos + char_len - 1)
    if ch == "█" then
      local run_start = pos - 1
      local run_end = pos + char_len - 1
      pos = pos + char_len
      while pos <= nbytes and line:sub(pos, pos + 2) == "█" do
        run_end = pos + 2
        pos = pos + 3
      end
      pcall(vim.api.nvim_buf_add_highlight, buf, ns, logo_hl, row_idx, run_start, run_end)
    elseif SHADOW_CHARS[ch] then
      local run_start = pos - 1
      local run_end = pos + char_len - 1
      pos = pos + char_len
      while pos <= nbytes do
        local nb = line:byte(pos)
        local nlen = (nb >= 240 and 4) or (nb >= 224 and 3) or (nb >= 192 and 2) or 1
        local nch = line:sub(pos, pos + nlen - 1)
        if not SHADOW_CHARS[nch] then
          break
        end
        run_end = pos + nlen - 1
        pos = pos + nlen
      end
      pcall(vim.api.nvim_buf_add_highlight, buf, ns, "WomniSplashShadow", row_idx, run_start, run_end)
    else
      pos = pos + char_len
    end
    col = col + 1
  end
  return col
end

local function highlight_key_tokens(buf, row_idx, line)
  local init = 1
  while true do
    local s, e = line:find("%[[^%]]+%]", init)
    if not s then
      break
    end
    pcall(vim.api.nvim_buf_add_highlight, buf, ns, "WomniSplashKey", row_idx, s - 1, e)
    init = e + 1
  end
end

local function build_blocks(sp, opts)
  opts = opts or {}
  local status_line, status_hl = build_status_line(sp)
  local menu_key = config.get().menu_key or "<M-a>"

  local blocks = {} -- { text = ..., kind = ..., hl = ... }
  table.insert(blocks, { text = ORNAMENT, kind = "ornament" })
  table.insert(blocks, { text = "", kind = "blank" })
  for idx, row in ipairs(LOGO) do
    table.insert(blocks, { text = row, kind = "logo", hl = "WomniSplash" .. tostring(idx) })
  end
  table.insert(blocks, { text = "", kind = "blank" })
  table.insert(blocks, { text = SUBTITLE, kind = "subtitle" })
  table.insert(blocks, { text = "", kind = "blank" })
  table.insert(blocks, { text = status_line, kind = "status", hl = status_hl })

  local unmatched = store.state.unmatched or {}
  if #unmatched > 0 then
    local icons = config.get().icons
    table.insert(blocks, {
      text = string.format("%s %d unmatched — [r] Review", icons.warn or "⚠", #unmatched),
      kind = "warn",
    })
  end

  local outdated = get_outdated_hooks(opts)
  if #outdated > 0 then
    local icons = config.get().icons
    table.insert(blocks, {
      text = string.format("%s Hooks need setup (%s) — [H] Setup hooks", icons.warn or "⚠", table.concat(outdated, ", ")),
      kind = "warn",
    })
  end

  local width = opts.width or 80
  local rule_w = math.min(47, math.max(12, width - 4))
  local col_w = (width >= 50) and 22 or 16
  local key_rows = {
    { "[c] Codex", "[n] Next input" },
    { "[p] Copilot", "[r] Review" },
    { "[l] Claude", "[g] Goto" },
    { "[a] agy", "[N] New space" },
    { "[t] Shell", string.format("[m] Menu (%s)", menu_key) },
  }

  local max_right = 0
  for _, pair in ipairs(key_rows) do
    local rw = vim.fn.strdisplaywidth(pair[2])
    if rw > max_right then
      max_right = rw
    end
  end

  table.insert(blocks, { text = "", kind = "blank" })
  table.insert(blocks, { text = string.rep("─", rule_w), kind = "rule" })
  table.insert(blocks, { text = "", kind = "blank" })
  for _, pair in ipairs(key_rows) do
    local left, right = pair[1], pair[2]
    local lpad = math.max(2, col_w - vim.fn.strdisplaywidth(left))
    local rpad = math.max(0, max_right - vim.fn.strdisplaywidth(right))
    table.insert(blocks, { text = left .. string.rep(" ", lpad) .. right .. string.rep(" ", rpad), kind = "keys" })
  end
  if opts.is_popup then
    table.insert(blocks, { text = "", kind = "blank" })
    table.insert(blocks, { text = "[Esc / Space / Enter / Click] Dismiss", kind = "dismiss" })
  end
  return blocks
end

local function apply_block_highlights(buf, blocks, out_lines, top_pad)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for idx, blk in ipairs(blocks) do
    local row_idx = top_pad + idx - 1
    local line = out_lines[row_idx + 1] or ""
    if blk.kind == "logo" then
      highlight_logo_line(buf, row_idx, line, blk.hl)
    elseif blk.kind == "ornament" then
      pcall(vim.api.nvim_buf_add_highlight, buf, ns, "WomniSplashOrnament", row_idx, 0, #line)
    elseif blk.kind == "subtitle" then
      pcall(vim.api.nvim_buf_add_highlight, buf, ns, "WomniSplashSub", row_idx, 0, #line)
    elseif blk.kind == "status" then
      pcall(vim.api.nvim_buf_add_highlight, buf, ns, blk.hl or "WomniHeader", row_idx, 0, #line)
    elseif blk.kind == "rule" then
      pcall(vim.api.nvim_buf_add_highlight, buf, ns, "WomniDim", row_idx, 0, #line)
    elseif blk.kind == "warn" then
      pcall(vim.api.nvim_buf_add_highlight, buf, ns, "WomniUnmatchedWarn", row_idx, 0, #line)
      highlight_key_tokens(buf, row_idx, line)
    elseif blk.kind == "keys" then
      pcall(vim.api.nvim_buf_add_highlight, buf, ns, "WomniSplashText", row_idx, 0, #line)
      highlight_key_tokens(buf, row_idx, line)
    elseif blk.kind == "dismiss" then
      pcall(vim.api.nvim_buf_add_highlight, buf, ns, "WomniSplashSub", row_idx, 0, #line)
      highlight_key_tokens(buf, row_idx, line)
    end
  end
end

function M.render(buf, win, opts)
  if not M.is_splash_buf(buf) then
    return
  end
  local width = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_width(win) or 80
  local height = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_height(win) or 24

  local sp = nil
  if win and vim.api.nvim_win_is_valid(win) then
    sp = store.get_space_by_tabpage(vim.api.nvim_win_get_tabpage(win))
  end
  sp = sp or store.get_active_space()

  local render_opts = vim.tbl_extend("force", opts or {}, { width = width })
  local blocks = build_blocks(sp, render_opts)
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

  apply_block_highlights(buf, blocks, out_lines, top_pad)
end

function M.open_popup(opts)
  opts = opts or {}
  if opts.once and welcome_shown then
    return nil, nil
  end
  M.close_popup()

  local sp = store.get_active_space()
  local blocks = build_blocks(sp, {
    is_popup = true,
    force_hooks = true,
    width = math.max(50, math.min(60, vim.o.columns - 8)),
  })
  local max_w = 0
  for _, blk in ipairs(blocks) do
    local dw = vim.fn.strdisplaywidth(blk.text)
    if dw > max_w then
      max_w = dw
    end
  end

  local max_vw = math.max(1, vim.o.columns - 2)
  local max_vh = math.max(1, vim.o.lines - 3)
  local width = math.min(max_w + 6, max_vw)
  local top_pad = 1
  local out_lines = { "" }
  for _, blk in ipairs(blocks) do
    if blk.text == "" then
      table.insert(out_lines, "")
    else
      local dw = vim.fn.strdisplaywidth(blk.text)
      local left_pad = math.max(0, math.floor((width - dw) / 2))
      table.insert(out_lines, string.rep(" ", left_pad) .. blk.text)
    end
  end
  table.insert(out_lines, "")

  local height = math.min(#out_lines, max_vh)
  local row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1)
  local col = math.max(0, math.floor((vim.o.columns - width) / 2))

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  vim.bo[buf].filetype = "womni_splash"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, out_lines)
  vim.bo[buf].modifiable = false

  apply_block_highlights(buf, blocks, out_lines, top_pad)

  local ok_win, win = pcall(vim.api.nvim_open_win, buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = "rounded",
    zindex = 60,
  })
  if not ok_win or not win then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    return nil, nil
  end
  M.apply_win_opts(win)

  for idx, blk in ipairs(blocks) do
    if blk.kind == "keys" then
      local cur_row = top_pad + idx
      local cur_line = out_lines[cur_row] or ""
      local first_non_space = cur_line:find("%S")
      local cur_col = first_non_space and (first_non_space - 1) or 0
      pcall(vim.api.nvim_win_set_cursor, win, { cur_row, cur_col })
      break
    end
  end

  popup_win = win
  popup_buf = buf
  welcome_shown = true

  local function bind_dismiss(lhs)
    vim.keymap.set("n", lhs, function()
      M.close_popup()
    end, { buffer = buf, silent = true, nowait = true, desc = "Dismiss womni welcome popup" })
  end
  bind_dismiss("<Esc>")
  bind_dismiss("q")
  bind_dismiss("<CR>")
  bind_dismiss("<Space>")

  vim.keymap.set("n", "<LeftMouse>", function()
    local pos = vim.fn.getmousepos()
    if pos and pos.winid == win then
      vim.schedule(function()
        M.close_popup()
      end)
      return ""
    end
    return "<LeftMouse>"
  end, { buffer = buf, expr = true, silent = true, nowait = true, desc = "Click to dismiss womni popup" })

  local function bind_action(lhs, fn, desc)
    vim.keymap.set("n", lhs, function()
      M.close_popup()
      if fn then
        fn()
      end
    end, { buffer = buf, silent = true, nowait = true, desc = desc })
  end
  bind_action("c", function() if callbacks.start_provider then callbacks.start_provider("codex") end end, "Start Codex")
  bind_action("p", function() if callbacks.start_provider then callbacks.start_provider("copilot") end end, "Start Copilot")
  bind_action("l", function() if callbacks.start_provider then callbacks.start_provider("claude") end end, "Start Claude")
  bind_action("a", function() if callbacks.start_provider then callbacks.start_provider("agy") end end, "Start agy")
  bind_action("t", function() if callbacks.start_provider then callbacks.start_provider("shell") end end, "Start Shell")
  bind_action("n", function() if callbacks.next_input then callbacks.next_input() end end, "Next agent needing input")
  bind_action("d", function() if callbacks.next_done then callbacks.next_done() end end, "Next done agent")
  bind_action("r", function() if callbacks.open_review then callbacks.open_review() end end, "Review background sessions")
  bind_action("N", function() if callbacks.new_space then callbacks.new_space() end end, "New Space")
  bind_action("m", function() if callbacks.open_menu then callbacks.open_menu() end end, "Open womni menu")
  bind_action("H", function() if callbacks.setup_hooks then callbacks.setup_hooks() end end, "Setup/update womni hooks")
  bind_action("g", function() if callbacks.open_goto then callbacks.open_goto() end end, "Goto Space or session")

  vim.api.nvim_create_autocmd("BufLeave", {
    buffer = buf,
    once = true,
    callback = function()
      M.close_popup()
    end,
  })

  return win, buf
end

function M.render_all()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  if not vim.api.nvim_tabpage_is_valid(cur_tab) then
    return
  end
  local outdated = nil
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(cur_tab)) do
    if vim.api.nvim_win_is_valid(win) then
      local buf = vim.api.nvim_win_get_buf(win)
      if buf ~= popup_buf and M.is_splash_buf(buf) then
        if outdated == nil then
          outdated = get_outdated_hooks()
        end
        M.render(buf, win, { outdated = outdated })
      end
    end
  end
end

function M.show_in_win(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return nil
  end
  local prev_buf = vim.api.nvim_win_get_buf(win)
  local buf = M.create_buf()
  vim.api.nvim_win_set_buf(win, buf)
  unlist_if_empty_unnamed(prev_buf)
  M.apply_win_opts(win)
  M.render(buf, win)
  return buf
end

return M
