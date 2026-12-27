local config = require("womni.config")
local codex = require("womni.providers.codex")
local copilot = require("womni.providers.copilot")
local claude = require("womni.providers.claude")
local agy = require("womni.providers.agy")
local shell = require("womni.providers.shell")
local generic = require("womni.providers.generic")

local M = {}

local ADAPTERS = {
  codex = codex,
  copilot = copilot,
  claude = claude,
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

function M.effective_provider(sess)
  if sess and sess.provider == "shell" and type(sess.active_provider) == "string" and sess.active_provider ~= "" then
    return sess.active_provider
  end
  return (sess and sess.provider) or "generic"
end

function M.is_session_agent(sess)
  return M.is_agent(M.effective_provider(sess))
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
  local dry_run = opts and opts.dry_run
  local ev_lower = tostring(ev.event or ""):lower()
  if sess.provider == "shell" then
    local ev_prov = (type(ev.provider) == "string" and ev.provider ~= "") and ev.provider:lower() or nil
    if ev_lower == "sessionend" then
      if sess.active_provider and ev_prov and ev_prov ~= sess.active_provider then
        return false
      end
    elseif ev_prov and M.is_agent(ev_prov) and sess.active_provider ~= ev_prov then
      if sess.active_provider == "copilot" and not dry_run then
        copilot.stop_watch(sess.id)
      end
      sess.native_id = nil
      sess.copilot_events_offset = nil
      sess.pending_requests = nil
      sess.active_request_id = nil
      sess.needs_you_since = nil
      sess.needs_you_reason = nil
      sess.needs_you_source = nil
      sess.pre_title_status = nil
      sess.last_turn_id = nil
      sess.status = "initial"
      sess.active_provider = ev_prov
    end
  end
  local eff = M.effective_provider(sess)
  local adapter = M.get(eff)
  local changed = adapter.apply_event(sess, ev, opts)
  if sess.provider == "shell" and sess.active_provider and ev_lower == "sessionend" then
    if sess.active_provider == "copilot" and not dry_run then
      copilot.stop_watch(sess.id)
    end
    sess.active_provider = nil
    sess.native_id = nil
    sess.copilot_events_offset = nil
    sess.pending_requests = nil
    sess.active_request_id = nil
    require("womni.status").transition(sess, "idle", {
      ts = tonumber(ev.ts) or require("womni.util").now(),
      silent = opts and opts.silent,
    })
    if not dry_run then
      require("womni.store").notify()
    end
    return true
  end
  return changed
end

function M.apply_title(sess, title, opts)
  if not sess then
    return false
  end
  local adapter = M.get(M.effective_provider(sess))
  return adapter.apply_title(sess, title, opts)
end

function M.normalize_title(sess, title)
  if not sess or type(title) ~= "string" then
    return title
  end
  local adapter = M.get(M.effective_provider(sess))
  if type(adapter.clean_title) == "function" then
    return adapter.clean_title(title)
  end
  return title
end

function M.apply_progress(sess, state, progress)
  if not sess then
    return false
  end
  local adapter = M.get(M.effective_provider(sess))
  if type(adapter.apply_progress) == "function" then
    return adapter.apply_progress(sess, state, progress)
  end
  return false
end

function M.on_session_live(sess, opts)
  if not sess then
    return false
  end
  if M.effective_provider(sess) == "copilot" and sess.native_id and sess.native_id ~= "" then
    return copilot.watch_session(sess, opts)
  end
  return false
end

function M.on_session_stopped(sess)
  if not sess then
    return
  end
  if sess.provider == "copilot" or sess.active_provider == "copilot" then
    copilot.stop_watch(sess.id)
  end
  sess.pending_requests = nil
  sess.active_request_id = nil
  sess.active_provider = nil
end

function M.stop_all_watches()
  copilot.stop_all_watches()
end

return M
