local config = require("womni.config")
local codex = require("womni.providers.codex")
local copilot = require("womni.providers.copilot")
local agy = require("womni.providers.agy")
local shell = require("womni.providers.shell")
local generic = require("womni.providers.generic")

local M = {}

local ADAPTERS = {
  codex = codex,
  copilot = copilot,
  agy = agy,
  shell = shell,
  generic = generic,
}

function M.get(provider_name)
  local key = tostring(provider_name or "generic"):lower()
  return ADAPTERS[key] or generic
end

function M.is_agent(provider_name)
  local adapter = M.get(provider_name)
  return adapter.is_agent ~= false
end

function M.provider_meta(provider_name)
  local key = tostring(provider_name or "generic"):lower()
  local cfg = config.get().providers[key]
  if cfg then
    return {
      key = key,
      cmd = cfg.cmd,
      icon = cfg.icon or "?",
      label = cfg.label or key,
    }
  end
  return {
    key = key,
    cmd = nil,
    icon = "",
    label = key ~= "" and key or "CLI",
  }
end

function M.launch_cmd(provider_name, opts)
  local adapter = M.get(provider_name)
  local meta = M.provider_meta(provider_name)
  local merged = vim.tbl_extend("keep", opts or {}, { cmd = meta.cmd })
  return adapter.launch_cmd(merged)
end

function M.resume_cmd(provider_name, native_id, opts)
  local adapter = M.get(provider_name)
  local meta = M.provider_meta(provider_name)
  local merged = vim.tbl_extend("keep", opts or {}, { cmd = meta.cmd })
  return adapter.resume_cmd(native_id, merged)
end

function M.apply_event(sess, ev, opts)
  if not sess or not ev then
    return false
  end
  if sess.run_id and ev.run_id and ev.run_id ~= sess.run_id then
    return false
  end
  if sess.status == "stopped" then
    return false
  end
  local adapter = M.get(sess.provider)
  return adapter.apply_event(sess, ev, opts)
end

function M.apply_title(sess, title, opts)
  if not sess then
    return false
  end
  local adapter = M.get(sess.provider)
  return adapter.apply_title(sess, title, opts)
end

function M.on_session_live(sess, opts)
  if not sess then
    return false
  end
  if sess.provider == "copilot" and sess.native_id and sess.native_id ~= "" then
    return copilot.watch_session(sess, opts)
  end
  return false
end

function M.on_session_stopped(sess)
  if not sess then
    return
  end
  if sess.provider == "copilot" then
    copilot.stop_watch(sess.id)
  end
end

function M.stop_all_watches()
  copilot.stop_all_watches()
end

return M
