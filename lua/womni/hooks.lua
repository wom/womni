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

local AGY_EVENTS = {
  { event = "SessionStart", grouped = false },
  { event = "PreInvocation", grouped = false },
  { event = "PreToolUse", grouped = true, matcher = "ask_question" },
  { event = "PostToolUse", grouped = true, matcher = "ask_question" },
  { event = "PostInvocation", grouped = false },
  { event = "Stop", grouped = false },
}

local function reporter_cmd(provider, event_name)
  local rpath = config.get().reporter_path or "womni-report"
  local escaped = vim.fn.shellescape(rpath)
  if event_name then
    return string.format("%s --provider %s --event %s", escaped, provider, event_name)
  end
  return string.format("%s --provider %s", escaped, provider)
end

local function is_womni_entry(entry)
  if type(entry) ~= "table" then
    return false
  end
  if type(entry.command) == "string" and entry.command:find(MARKER, 1, true) then
    return true
  end
  if type(entry.bash) == "string" and entry.bash:find(MARKER, 1, true) then
    return true
  end
  if type(entry.hooks) == "table" then
    for _, h in ipairs(entry.hooks) do
      if type(h) == "table" then
        if type(h.command) == "string" and h.command:find(MARKER, 1, true) then
          return true
        end
        if type(h.bash) == "string" and h.bash:find(MARKER, 1, true) then
          return true
        end
      end
    end
  end
  return false
end

local function filter_non_womni(list)
  local out = {}
  if type(list) ~= "table" then
    return out
  end
  for _, entry in ipairs(list) do
    if not is_womni_entry(entry) then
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
    if type(parsed) ~= "table" then
      return false, "refusing to overwrite unreadable/malformed codex hooks: " .. tostring(rerr or "expected JSON object")
    end
    existing = parsed
  end
  if type(existing.hooks) ~= "table" then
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
  return util.atomic_write_json(vim.uv.fs_realpath(target) or target, existing)
end

function M.setup_copilot(path)
  local target = path or config.get().hooks.copilot_path
  local existing = {}
  if util.file_exists(target) then
    local parsed, rerr = util.read_json(target)
    if type(parsed) ~= "table" then
      return false, "refusing to overwrite unreadable/malformed copilot hooks: " .. tostring(rerr or "expected JSON object")
    end
    existing = parsed
  end
  if existing.version == nil then
    existing.version = 1
  end
  if type(existing.hooks) ~= "table" then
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
  return util.atomic_write_json(vim.uv.fs_realpath(target) or target, existing)
end

function M.setup_agy(path)
  local target = path or config.get().hooks.agy_path
  local existing = {}
  if util.file_exists(target) then
    local parsed, rerr = util.read_json(target)
    if type(parsed) ~= "table" then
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
  return util.atomic_write_json(vim.uv.fs_realpath(target) or target, existing)
end

function M.setup_all(opts)
  opts = opts or {}
  local h = config.get().hooks
  local results = {}
  local ok1, e1 = M.setup_codex(opts.codex_path or h.codex_path)
  results.codex = { ok = ok1, err = e1, path = opts.codex_path or h.codex_path }
  local ok2, e2 = M.setup_copilot(opts.copilot_path or h.copilot_path)
  results.copilot = { ok = ok2, err = e2, path = opts.copilot_path or h.copilot_path }
  local ok3, e3 = M.setup_agy(opts.agy_path or h.agy_path)
  results.agy = { ok = ok3, err = e3, path = opts.agy_path or h.agy_path }
  return results
end

local function list_has_womni(list)
  if type(list) ~= "table" then
    return false
  end
  for _, entry in ipairs(list) do
    if is_womni_entry(entry) then
      return true
    end
  end
  return false
end

local function has_womni_in_codex(path)
  local data = util.read_json(path)
  if type(data) ~= "table" or type(data.hooks) ~= "table" then
    return false
  end
  for _, ev in ipairs(CODEX_EVENTS) do
    if not list_has_womni(data.hooks[ev]) then
      return false
    end
  end
  return true
end

local function has_womni_in_copilot(path)
  local data = util.read_json(path)
  if type(data) ~= "table" or type(data.hooks) ~= "table" then
    return false
  end
  for _, ev in ipairs(COPILOT_EVENTS) do
    if not list_has_womni(data.hooks[ev]) then
      return false
    end
  end
  return true
end

local function has_womni_in_agy(path)
  local data = util.read_json(path)
  if type(data) ~= "table" or type(data.womni) ~= "table" then
    return false
  end
  for _, spec in ipairs(AGY_EVENTS) do
    if not list_has_womni(data.womni[spec.event]) then
      return false
    end
  end
  return true
end

function M.check_hooks()
  local h = config.get().hooks
  return {
    codex = { path = h.codex_path, installed = has_womni_in_codex(h.codex_path) },
    copilot = { path = h.copilot_path, installed = has_womni_in_copilot(h.copilot_path) },
    agy = { path = h.agy_path, installed = has_womni_in_agy(h.agy_path) },
  }
end

function M.outdated_installed()
  local opts = config.get()
  local status = M.check_hooks()
  local missing = {}
  for _, name in ipairs({ "codex", "copilot", "agy" }) do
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
  if provider ~= "codex" and provider ~= "copilot" and provider ~= "agy" then
    return true
  end
  local status = M.check_hooks()
  return status[provider] ~= nil and status[provider].installed == true
end

return M
