local config = require("womni.config")
local util = require("womni.util")

local M = {}

local MARKER = "womni-report"

local CODEX_EVENTS = {
  "SessionStart",
  "UserPromptSubmit",
  "PreToolUse",
  "PermissionRequest",
  "PostToolUse",
  "PostToolUseFailure",
  "Interrupt",
  "Stop",
  "SessionEnd",
}

local COPILOT_EVENTS = {
  "SessionStart",
  "UserPromptSubmit",
  "PreToolUse",
  "PostToolUse",
  "PostToolUseFailure",
  "PermissionRequest",
  "Notification",
  "ErrorOccurred",
  "Stop",
  "SessionEnd",
}

local CLAUDE_EVENTS = {
  "SessionStart",
  "UserPromptSubmit",
  "PreToolUse",
  "PermissionRequest",
  "PostToolUse",
  "PostToolUseFailure",
  "Notification",
  "Stop",
  "SessionEnd",
}

local AGY_EVENTS = {
  { event = "SessionStart", grouped = false },
  { event = "PreInvocation", grouped = false },
  { event = "PreToolUse", grouped = true, matcher = "ask_question" },
  { event = "PostToolUse", grouped = true, matcher = "ask_question" },
  { event = "PostInvocation", grouped = false },
  { event = "Stop", grouped = false },
}

local registrations = {
  codex = { key = "hooks", events = CODEX_EVENTS, grouped = true },
  copilot = { key = "hooks", events = COPILOT_EVENTS, grouped = false },
  claude = { key = "hooks", events = CLAUDE_EVENTS, grouped = true, matcher = "" },
  agy = { key = "womni", specs = AGY_EVENTS },
}

local function posix_shell_quote(path)
  return "'" .. tostring(path):gsub("'", "'\\''") .. "'"
end

local function reporter_prefix()
  return posix_shell_quote(config.get().reporter_path or "womni-report") .. " --provider "
end

local function reporter_cmd(provider, event_name)
  return reporter_prefix() .. provider .. " --event " .. event_name
end

local function is_json_object(tbl)
  return type(tbl) == "table" and not (vim.islist(tbl) and #tbl > 0)
end

local function resolve_write_target(target)
  local real = vim.uv.fs_realpath(target)
  if real then
    return real
  end
  local lstat = vim.uv.fs_lstat(target)
  if lstat and lstat.type == "link" then
    local link_to = vim.uv.fs_readlink(target)
    if type(link_to) == "string" and link_to ~= "" then
      if vim.startswith(link_to, "/") then
        return vim.fs.normalize(link_to)
      end
      return vim.fs.normalize(vim.fs.joinpath(vim.fs.dirname(target), link_to))
    end
  end
  return target
end

local function validate_reporter_executable()
  local rpath = config.get().reporter_path
  if type(rpath) ~= "string" or rpath == "" or not util.file_exists(rpath) or vim.uv.fs_access(rpath, "X") ~= true then
    return false, "womni-report missing or not executable: " .. tostring(rpath)
  end
  return true, nil
end

local function write_hooks(target, data)
  local ok_rep, rep_err = validate_reporter_executable()
  if not ok_rep then
    return false, rep_err
  end
  return util.atomic_write_json(resolve_write_target(target), data)
end

local function parse_leading_token(cmd)
  if type(cmd) ~= "string" then
    return nil, nil
  end
  local s = cmd:match("^%s*(.*)$")
  if s == "" then
    return nil, nil
  end
  if s:sub(1, 1) == "'" then
    local buf = {}
    local i = 2
    local len = #s
    while i <= len do
      local ch = s:sub(i, i)
      if ch == "'" then
        if s:sub(i + 1, i + 3) == "\\''" then
          table.insert(buf, "'")
          i = i + 4
        else
          local rest = s:sub(i + 1)
          if rest == "" or rest:match("^%s") then
            return table.concat(buf), rest:match("^%s*(.*)$")
          end
          return nil, nil
        end
      else
        table.insert(buf, ch)
        i = i + 1
      end
    end
    return nil, nil
  end
  local exe, rest = s:match("^(%S+)%s*(.*)$")
  return exe, rest
end

local function is_womni_command(cmd)
  local exe, rest = parse_leading_token(cmd)
  if not exe or not rest then
    return false
  end
  local prov = rest:match("^%-%-provider%s+(%a+)%s*$")
    or rest:match("^%-%-provider%s+(%a+)%s+%-%-event%s+[A-Za-z0-9_%-]+%s*$")
  if not prov or not registrations[prov] then
    return false
  end
  local cur_rpath = config.get().reporter_path
  return exe:find(MARKER, 1, true) ~= nil
    or (type(cur_rpath) == "string" and cur_rpath ~= "" and exe == cur_rpath)
end

local function is_any_womni_leaf(h)
  if type(h) ~= "table" then
    return false
  end
  return is_womni_command(h.command) or is_womni_command(h.bash)
end

local function is_current_leaf(h, provider, expected_cmd)
  if type(h) ~= "table" or h.type ~= "command" then
    return false
  end
  if provider == "copilot" then
    return h.bash == expected_cmd and h.command == expected_cmd
  end
  return h.command == expected_cmd
end

local function filter_non_womni(list)
  local out = {}
  if type(list) ~= "table" then
    return out
  end
  local function is_reporter(hook)
    return is_any_womni_leaf(hook)
  end
  for _, entry in ipairs(list) do
    if type(entry) == "table" and not is_reporter(entry) and type(entry.hooks) == "table" then
      local kept_hooks = {}
      local removed = false
      for _, h in ipairs(entry.hooks) do
        if is_reporter(h) then
          removed = true
        else
          table.insert(kept_hooks, h)
        end
      end
      if #kept_hooks > 0 then
        if removed then
          local copy = vim.deepcopy(entry)
          copy.hooks = kept_hooks
          table.insert(out, copy)
        else
          table.insert(out, entry)
        end
      end
    elseif not is_reporter(entry) then
      table.insert(out, entry)
    end
  end
  return out
end

function M.setup_codex(path)
  local target = path or config.get().hooks.codex_path
  local existing = {}
  if util.file_exists(target) then
    local parsed, rerr = util.read_json(target)
    if not is_json_object(parsed) then
      return false, "refusing to overwrite unreadable/malformed codex hooks: " .. tostring(rerr or "expected JSON object")
    end
    existing = parsed
  end
  if not is_json_object(existing.hooks) then
    existing.hooks = {}
  end
  for _, ev in ipairs(CODEX_EVENTS) do
    local entries = filter_non_womni(existing.hooks[ev])
    table.insert(entries, {
      hooks = {
        {
          type = "command",
          command = reporter_cmd("codex", ev),
        },
      },
    })
    existing.hooks[ev] = entries
  end
  return write_hooks(target, existing)
end

function M.setup_copilot(path)
  local target = path or config.get().hooks.copilot_path
  local existing = {}
  if util.file_exists(target) then
    local parsed, rerr = util.read_json(target)
    if not is_json_object(parsed) then
      return false, "refusing to overwrite unreadable/malformed copilot hooks: " .. tostring(rerr or "expected JSON object")
    end
    existing = parsed
  end
  if existing.version == nil then
    existing.version = 1
  end
  if not is_json_object(existing.hooks) then
    existing.hooks = {}
  end
  for _, ev in ipairs(COPILOT_EVENTS) do
    local entries = filter_non_womni(existing.hooks[ev])
    local cmd = reporter_cmd("copilot", ev)
    table.insert(entries, {
      type = "command",
      bash = cmd,
      command = cmd,
    })
    existing.hooks[ev] = entries
  end
  return write_hooks(target, existing)
end

function M.setup_claude(path)
  local target = path or config.get().hooks.claude_path
  local existing = {}
  if util.file_exists(target) then
    local parsed, rerr = util.read_json(target)
    if not is_json_object(parsed) then
      return false, "refusing to overwrite unreadable/malformed claude hooks: " .. tostring(rerr or "expected JSON object")
    end
    existing = parsed
  end
  if not is_json_object(existing.hooks) then
    existing.hooks = {}
  end
  for _, ev in ipairs(CLAUDE_EVENTS) do
    local entries = filter_non_womni(existing.hooks[ev])
    table.insert(entries, {
      matcher = "",
      hooks = {
        {
          type = "command",
          command = reporter_cmd("claude", ev),
        },
      },
    })
    existing.hooks[ev] = entries
  end
  return write_hooks(target, existing)
end

function M.setup_agy(path)
  local target = path or config.get().hooks.agy_path
  local existing = {}
  if util.file_exists(target) then
    local parsed, rerr = util.read_json(target)
    if not is_json_object(parsed) then
      return false, "refusing to overwrite unreadable/malformed agy hooks: " .. tostring(rerr or "expected JSON object")
    end
    existing = parsed
  end
  local bucket = {}
  for _, spec in ipairs(AGY_EVENTS) do
    local entry = {
      type = "command",
      command = reporter_cmd("agy", spec.event),
    }
    if spec.grouped then
      bucket[spec.event] = {
        {
          matcher = spec.matcher,
          hooks = { entry },
        },
      }
    else
      bucket[spec.event] = { entry }
    end
  end
  existing.womni = bucket
  return write_hooks(target, existing)
end

function M.setup_all(opts)
  opts = opts or {}
  local h = config.get().hooks
  local results = {}
  local ok1, e1 = M.setup_codex(opts.codex_path or h.codex_path)
  results.codex = { ok = ok1, err = e1, path = opts.codex_path or h.codex_path }
  local ok2, e2 = M.setup_copilot(opts.copilot_path or h.copilot_path)
  results.copilot = { ok = ok2, err = e2, path = opts.copilot_path or h.copilot_path }
  local ok_cl, e_cl = M.setup_claude(opts.claude_path or h.claude_path)
  results.claude = { ok = ok_cl, err = e_cl, path = opts.claude_path or h.claude_path }
  local ok3, e3 = M.setup_agy(opts.agy_path or h.agy_path)
  results.agy = { ok = ok3, err = e3, path = opts.agy_path or h.agy_path }
  return results
end

local function inspect_event_list(list, provider, expected_cmd, spec)
  local has_current = false
  local has_stale = false
  if type(list) ~= "table" then
    return has_current, has_stale
  end
  for _, entry in ipairs(list) do
    if type(entry) == "table" then
      if is_any_womni_leaf(entry) then
        if not spec.grouped and expected_cmd ~= nil and is_current_leaf(entry, provider, expected_cmd) then
          has_current = true
        else
          has_stale = true
        end
      end
      if type(entry.hooks) == "table" then
        local matcher_ok = (spec.matcher == nil) or (entry.matcher == spec.matcher)
        for _, leaf in ipairs(entry.hooks) do
          if is_any_womni_leaf(leaf) then
            if spec.grouped and matcher_ok and expected_cmd ~= nil and is_current_leaf(leaf, provider, expected_cmd) then
              has_current = true
            else
              has_stale = true
            end
          end
        end
      end
    end
  end
  return has_current, has_stale
end

function M.provider_status(provider)
  local key = type(provider) == "string" and provider:lower() or ""
  local registration = registrations[key]
  if not registration then
    return { installed = true, stale = false }
  end
  local hooks_cfg = config.get().hooks
  local path = type(hooks_cfg) == "table" and hooks_cfg[key .. "_path"] or nil
  if type(path) ~= "string" or path == "" then
    return { path = path, installed = false, stale = false }
  end
  if not util.file_exists(path) then
    return { path = path, installed = false, stale = false }
  end
  local data, rerr = util.read_json(path)
  if not is_json_object(data) then
    return { path = path, installed = false, stale = false, error = tostring(rerr or "expected JSON object") }
  end
  local entries = data[registration.key]
  if not is_json_object(entries) then
    return { path = path, installed = false, stale = false }
  end
  local status = { path = path, installed = true, stale = false }
  local event_specs = {}
  if registration.specs then
    for _, spec in ipairs(registration.specs) do
      table.insert(event_specs, spec)
    end
  else
    for _, ev in ipairs(registration.events) do
      table.insert(event_specs, { event = ev, grouped = registration.grouped, matcher = registration.matcher })
    end
  end
  for _, spec in ipairs(event_specs) do
    local expected = reporter_cmd(key, spec.event)
    local has_current, has_stale = inspect_event_list(entries[spec.event], key, expected, spec)
    if has_stale then
      status.stale = true
      status.installed = false
    end
    if not has_current then
      status.installed = false
    end
  end
  if status.installed then
    local ok_rep, rep_err = validate_reporter_executable()
    if not ok_rep then
      status.installed = false
      status.error = rep_err
    end
  end
  return status
end

function M.check_hooks()
  local status = {}
  for provider in pairs(registrations) do
    status[provider] = M.provider_status(provider)
  end
  return status
end

function M.outdated_installed()
  local opts = config.get()
  local status = M.check_hooks()
  local missing = {}
  for _, name in ipairs({ "codex", "copilot", "claude", "agy" }) do
    local pcfg = opts.providers and opts.providers[name]
    local bin = (pcfg and pcfg.cmd and pcfg.cmd[1]) or name
    if util.is_executable(bin) and (not status[name] or not status[name].installed) then
      table.insert(missing, name)
    end
  end
  table.sort(missing)
  return missing
end

function M.is_provider_installed(provider)
  return M.provider_status(provider).installed
end

return M
