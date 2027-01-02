local config = require("womni.config")
local hooks = require("womni.hooks")
local tmux = require("womni.tmux")
local util = require("womni.util")

local M = {}

local function is_dir_writable(dir)
  if type(dir) ~= "string" or dir == "" then
    return false, "invalid path"
  end
  local probe = dir
  while true do
    local st = vim.uv.fs_stat(probe)
    if st then
      if st.type ~= "directory" then
        return false, "path exists and is not a directory: " .. probe
      end
      break
    end
    local parent = vim.fs.dirname(probe)
    if not parent or parent == probe then
      return false, "no existing ancestor directory"
    end
    probe = parent
  end
  -- Check write+execute permission (POSIX access W_OK | X_OK) without mutating disk
  local ok = vim.uv.fs_access(probe, "WX")
  if ok then
    return true, nil
  end
  return false, "directory not writable: " .. probe
end

function M.check()
  local health = vim.health
  health.start("womni")

  -- 1. Neovim version
  if vim.fn.has("nvim-0.11") == 1 then
    health.ok("Neovim >= 0.11")
  else
    health.error("Neovim >= 0.11 is required (jobstart term option)")
  end

  -- 2. tmux binary & version
  local tver, terr = tmux.version()
  if tver then
    local major, minor = tmux.parse_version(tver)
    if major and minor then
      if major < 3 or (major == 3 and minor < 3) then
        health.error(string.format("tmux >= 3.3 required (found %s)", tver))
      else
        health.ok("tmux available: " .. tver)
      end
    else
      health.warn("tmux available (could not parse version): " .. tver)
    end
  else
    health.error("tmux not available: " .. tostring(terr))
  end

  -- 3. Private tmux config & state/journal directories (read-only check)
  local opts = config.get()
  local ok_state, state_err = is_dir_writable(opts.state_dir)
  if ok_state then
    health.ok("state directory writable: " .. opts.state_dir)
  else
    health.error("state directory not writable: " .. tostring(state_err))
  end

  local jdir = config.journal_dir()
  local ok_j, j_err = is_dir_writable(jdir)
  if ok_j then
    health.ok("journal directory writable: " .. jdir)
  else
    health.error("journal directory not writable: " .. tostring(j_err))
  end

  local conf_path = config.tmux_conf_path()
  if util.file_exists(conf_path) then
    health.ok("private tmux config present: " .. conf_path)
  else
    health.info("private tmux config will be created on first launch: " .. conf_path)
  end

  -- 4. Dedicated tmux server reachability (only if tmux binary is available)
  if tver then
    local sessions, lerr = tmux.list_sessions()
    if sessions ~= nil then
      health.ok(string.format("dedicated tmux server (%s): %d live session(s)", opts.tmux_socket, #sessions))
    else
      health.warn("dedicated tmux server check failed: " .. tostring(lerr))
    end
  end

  -- 5. Focus-event support (FocusGained / FocusLost)
  if vim.env.TMUX and vim.env.TMUX ~= "" then
    local tmux_bin = opts.tmux_bin or "tmux"
    local ok_sys, res = pcall(function()
      return vim.system({ tmux_bin, "show-options", "-qsv", "focus-events" }, { text = true, timeout = 2000 }):wait()
    end)
    local val = (ok_sys and res.code == 0) and vim.trim(res.stdout or "") or ""
    if val == "" then
      local ok_g, res_g = pcall(function()
        return vim.system({ tmux_bin, "show-options", "-qgv", "focus-events" }, { text = true, timeout = 2000 }):wait()
      end)
      if ok_g and res_g.code == 0 then
        val = vim.trim(res_g.stdout or "")
      end
    end
    if val == "on" then
      health.ok("outer tmux has focus-events on")
    else
      health.warn("running inside outer tmux; enable `set -g focus-events on` for accurate FocusGained/FocusLost")
    end
  else
    health.ok("FocusGained/FocusLost autocmds supported (not nested in outer tmux)")
  end

  -- 6. CLI binaries
  for _, name in ipairs({ "codex", "copilot", "claude", "agy" }) do
    local pcfg = opts.providers[name]
    local bin = (pcfg and pcfg.cmd and pcfg.cmd[1]) or name
    if util.is_executable(bin) then
      health.ok(name .. " binary found: " .. bin)
    else
      health.warn(name .. " binary not found on PATH: " .. bin)
    end
  end

  -- 7. Python & reporter script
  if util.is_executable("python3") then
    health.ok("python3 available")
  else
    health.error("python3 is required for womni-report hook reporter")
  end

  local rpath = opts.reporter_path
  if rpath and util.file_exists(rpath) and vim.uv.fs_access(rpath, "X") == true then
    health.ok("womni-report executable: " .. rpath)
  else
    health.error("womni-report missing or not executable: " .. tostring(rpath))
  end

  -- 8. Hook registration
  local hstatus = hooks.check_hooks()
  for _, name in ipairs({ "codex", "copilot", "claude", "agy" }) do
    local info = hstatus[name]
    if info and info.installed then
      health.ok(name .. " hooks registered: " .. info.path)
    elseif info and info.error then
      health.error(name .. " hooks file unreadable/malformed (" .. tostring(info.error) .. "): " .. tostring(info.path))
    elseif info and info.stale then
      health.warn(name .. " hooks in " .. info.path .. " are outdated or point to a different reporter path. Run :WomniSetupHooks to update them.")
    else
      health.warn(name .. " hooks not completely registered (run :WomniSetupHooks): " .. tostring(info and info.path))
    end
  end
end

return M
