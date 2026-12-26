local M = {}

local function copilot_home_dir()
  local env_home = vim.env.COPILOT_HOME
  if type(env_home) == "string" and env_home ~= "" then
    return env_home
  end
  return vim.fs.joinpath(vim.env.HOME or "", ".copilot")
end

local function default_hooks()
  local home = vim.env.HOME or ""
  return {
    codex_path = vim.fs.joinpath(home, ".codex", "hooks.json"),
    copilot_path = vim.fs.joinpath(copilot_home_dir(), "hooks", "womni.json"),
    agy_path = vim.fs.joinpath(home, ".gemini", "config", "hooks.json"),
  }
end

function M.defaults()
  local state_dir = vim.fs.joinpath(vim.fn.stdpath("state"), "womni")
  return {
    default_view = "agents",
    open_mode = "reuse",
    pane_right_click = true,
    sidebar_width = 36,
    click_to_open = true,
    poll_ms = 2000,
    menu_key = "<M-a>",
    tmux_bin = "tmux",
    tmux_socket = "womni",
    auto_open_on_empty = false,
    worktree_dir = vim.fs.joinpath(vim.fn.stdpath("data"), "womni", "worktrees"),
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
      agy = { cmd = { "agy" }, icon = "󱚥", label = "agy" },
      shell = { cmd = nil, icon = "", label = "Shell" },
    },
    icons = {
      needs_you = "!",
      done = "✓",
      idle = "○",
      unknown = "?",
      stopped = "■",
      warn = "⚠",
      expanded = "▾",
      collapsed = "▸",
      spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" },
    },
  }
end

M.options = M.defaults()

local function resolve_paths(opts)
  if not opts.journal_dir or opts.journal_dir == "" then
    opts.journal_dir = vim.fs.joinpath(opts.state_dir, "journal")
  end
  if not opts.reporter_path or opts.reporter_path == "" then
    local src = debug.getinfo(1, "S").source
    if type(src) == "string" and src:sub(1, 1) == "@" then
      local root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(src:sub(2))))
      opts.reporter_path = vim.fs.joinpath(root, "bin", "womni-report")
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
  return M.get().journal_dir
end

function M.setup_highlights()
  local set = vim.api.nvim_set_hl
  set(0, "WomniHeader", { default = true, bold = true, link = "Title" })
  set(0, "WomniNeedsYou", { default = true, bold = true, link = "WarningMsg" })
  set(0, "WomniWorking", { default = true, bold = true, link = "DiagnosticInfo" })
  set(0, "WomniDone", { default = true, bold = true, link = "DiagnosticOk" })
  set(0, "WomniIdle", { default = true, link = "Comment" })
  set(0, "WomniUnknown", { default = true, link = "Comment" })
  set(0, "WomniStopped", { default = true, link = "Comment" })
  set(0, "WomniUnmatchedWarn", { default = true, bold = true, link = "WarningMsg" })
  set(0, "WomniSpaceName", { default = true, bold = true, link = "Title" })
  set(0, "WomniAction", { default = true, bold = true, link = "Special" })
  set(0, "WomniVisible", { default = true, bold = true, link = "Special" })
  set(0, "WomniDim", { default = true, link = "NonText" })
  set(0, "WomniSplash1", { default = true, bold = true, link = "Keyword" })
  set(0, "WomniSplash2", { default = true, bold = true, link = "Title" })
  set(0, "WomniSplash3", { default = true, bold = true, link = "Function" })
  set(0, "WomniSplash4", { default = true, bold = true, link = "DiagnosticInfo" })
  set(0, "WomniSplash5", { default = true, bold = true, link = "DiagnosticOk" })
  set(0, "WomniSplash6", { default = true, bold = true, link = "Special" })
  set(0, "WomniSplashShadow", { default = true, link = "NonText" })
  set(0, "WomniSplashSub", { default = true, italic = true, link = "Comment" })
  set(0, "WomniSplashKey", { default = true, bold = true, link = "Special" })
  set(0, "WomniSplashOrnament", { default = true, link = "Special" })
end

return M
