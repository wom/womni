local M = {}

local function home_dir()
  if type(vim.env.HOME) == "string" and vim.env.HOME ~= "" then
    return vim.env.HOME
  end
  return vim.uv.os_homedir() or ""
end

local function copilot_home_dir()
  local env_home = vim.env.COPILOT_HOME
  if type(env_home) == "string" and env_home ~= "" then
    return vim.fs.normalize(env_home)
  end
  return vim.fs.joinpath(home_dir(), ".copilot")
end

local function claude_config_dir()
  local env_dir = vim.env.CLAUDE_CONFIG_DIR
  if type(env_dir) == "string" and env_dir ~= "" then
    return vim.fs.normalize(env_dir)
  end
  return vim.fs.joinpath(home_dir(), ".claude")
end

local function default_hooks()
  local home = home_dir()
  return {
    codex_path = vim.fs.joinpath(home, ".codex", "hooks.json"),
    copilot_path = vim.fs.joinpath(copilot_home_dir(), "hooks", "womni.json"),
    claude_path = vim.fs.joinpath(claude_config_dir(), "settings.json"),
    agy_path = vim.fs.joinpath(home, ".gemini", "config", "hooks.json"),
  }
end

function M.defaults()
  local state_dir = vim.fs.joinpath(vim.fn.stdpath("state"), "womni")
  return {
    default_view = "spaces",
    open_mode = "reuse",
    pane_right_click = true,
    sidebar_width = 36,
    compact_width = 4,
    click_to_open = true,
    poll_ms = 2000,
    menu_key = "<M-a>",
    tmux_bin = "tmux",
    tmux_socket = "womni",
    auto_open_on_empty = false,
    worktree_dir = vim.fs.joinpath(vim.fn.stdpath("data"), "womni", "worktrees"),
    space_roots = nil,
    window_title = true,
    notifications = {
      enabled = true,
      when_focused = "notify",
      when_unfocused = "osc9",
      bell = false,
    },
    state_dir = state_dir,
    journal_dir = nil,
    copilot_state_dir = vim.fs.joinpath(copilot_home_dir(), "session-state"),
    reporter_path = nil,
    hooks = default_hooks(),
    providers = {
      codex = { cmd = { "codex" }, icon = "󰧑", label = "Codex" },
      copilot = { cmd = { "copilot" }, icon = "", label = "Copilot" },
      claude = { cmd = { "claude" }, icon = "󰚩", label = "Claude" },
      agy = { cmd = { "agy" }, icon = "󱚥", label = "agy" },
      shell = { cmd = nil, icon = "", label = "Shell" },
    },
    icons = {
      needs_you = "!",
      done = "✓",
      idle = "○",
      initial = "◌",
      unknown = "?",
      stopped = "■",
      resumable = "↺",
      warn = "⚠",
      expanded = "▾",
      collapsed = "▸",
      spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" },
    },
  }
end

M.options = M.defaults()

local function normalize_opt_path(p)
  if type(p) == "string" and p ~= "" then
    return vim.fs.normalize(p)
  end
  return p
end

local function resolve_paths(opts)
  opts.state_dir = normalize_opt_path(opts.state_dir)
  opts.worktree_dir = normalize_opt_path(opts.worktree_dir)
  if type(opts.space_roots) == "table" then
    local norm_roots = {}
    for _, r in ipairs(opts.space_roots) do
      if type(r) == "string" and r ~= "" then
        table.insert(norm_roots, normalize_opt_path(r))
      end
    end
    opts.space_roots = norm_roots
  end
  opts.copilot_state_dir = normalize_opt_path(opts.copilot_state_dir)
  if type(opts.hooks) == "table" then
    opts.hooks.codex_path = normalize_opt_path(opts.hooks.codex_path)
    opts.hooks.copilot_path = normalize_opt_path(opts.hooks.copilot_path)
    opts.hooks.claude_path = normalize_opt_path(opts.hooks.claude_path)
    opts.hooks.agy_path = normalize_opt_path(opts.hooks.agy_path)
  end
  if type(opts.reporter_path) == "string" and opts.reporter_path ~= "" then
    opts.reporter_path = vim.fs.normalize(opts.reporter_path)
  else
    local src = debug.getinfo(1, "S").source
    if type(src) == "string" and src:sub(1, 1) == "@" then
      local raw_src = src:sub(2)
      local abs_src = vim.uv.fs_realpath(raw_src) or vim.fn.fnamemodify(raw_src, ":p")
      local root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(abs_src)))
      opts.reporter_path = vim.fs.normalize(vim.fs.joinpath(root, "bin", "womni-report"))
    end
  end
  return opts
end

function M.setup(opts)
  local base = M.defaults()
  M.options = resolve_paths(vim.tbl_deep_extend("force", base, opts or {}))
  M.setup_highlights()
  return M.options
end

function M.get()
  return resolve_paths(M.options)
end

function M.store_path()
  return vim.fs.joinpath(M.get().state_dir, "state.json")
end

function M.tmux_conf_path()
  return vim.fs.joinpath(M.get().state_dir, "tmux.conf")
end

function M.journal_dir()
  local opts = M.get()
  if type(opts.journal_dir) == "string" and opts.journal_dir ~= "" then
    return vim.fs.normalize(opts.journal_dir)
  end
  return vim.fs.joinpath(opts.state_dir, "journal")
end

function M.setup_highlights()
  local set = vim.api.nvim_set_hl
  local function set_non_italic_hl(name, source, fallback_link, extra)
    local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = source, link = false })
    if ok and type(hl) == "table" and (hl.fg ~= nil or hl.ctermfg ~= nil) then
      local spec = vim.tbl_extend("force", {
        default = true,
        fg = hl.fg,
        ctermfg = hl.ctermfg,
        italic = false,
      }, extra or {})
      set(0, name, spec)
    else
      set(0, name, { default = true, link = fallback_link })
    end
  end

  set(0, "WomniHeader", { default = true, link = "Title" })
  set(0, "WomniNeedsYou", { default = true, link = "WarningMsg" })
  set(0, "WomniWorking", { default = true, link = "DiagnosticInfo" })
  set(0, "WomniDone", { default = true, link = "DiagnosticOk" })
  set_non_italic_hl("WomniIdle", "Comment", "NonText")
  set_non_italic_hl("WomniInitial", "Comment", "NonText")
  set_non_italic_hl("WomniUnknown", "Comment", "NonText")
  set_non_italic_hl("WomniStopped", "Comment", "NonText")
  set(0, "WomniUnmatchedWarn", { default = true, link = "WarningMsg" })
  set(0, "WomniSpaceName", { default = true, link = "Title" })
  set_non_italic_hl("WomniSpaceInactive", "Comment", "NonText")
  set(0, "WomniFocusedRow", { default = true, link = "CursorLine" })
  set(0, "WomniAction", { default = true, link = "Special" })
  set(0, "WomniVisible", { default = true, link = "Special" })
  set(0, "WomniDim", { default = true, link = "NonText" })
  set(0, "WomniSplash1", { default = true, link = "Keyword" })
  set(0, "WomniSplash2", { default = true, link = "Title" })
  set(0, "WomniSplash3", { default = true, link = "Function" })
  set(0, "WomniSplash4", { default = true, link = "DiagnosticInfo" })
  set(0, "WomniSplash5", { default = true, link = "DiagnosticOk" })
  set(0, "WomniSplash6", { default = true, link = "Special" })
  set(0, "WomniSplashShadow", { default = true, link = "NonText" })
  set_non_italic_hl("WomniSplashSub", "Comment", "NonText")
  set_non_italic_hl("WomniSplashKey", "Special", "Special", { bold = true })
  set_non_italic_hl("WomniSplashText", "Normal", "Normal")
  set(0, "WomniSplashOrnament", { default = true, link = "Special" })
end

return M
