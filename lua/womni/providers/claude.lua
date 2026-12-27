local status = require("womni.status")
local store = require("womni.store")
local util = require("womni.util")

local M = {}

M.name = "claude"
M.is_agent = true

function M.launch_cmd(opts)
  local base = (opts and opts.cmd) or { "claude" }
  return vim.deepcopy(base)
end

function M.resume_cmd(native_id, opts)
  if not native_id or native_id == "" then
    return nil, "no native conversation ID saved"
  end
  local base = (opts and opts.cmd) or { "claude" }
  local cmd = vim.deepcopy(base)
  table.insert(cmd, "--resume")
  table.insert(cmd, tostring(native_id))
  return cmd, nil
end

function M.apply_event(sess, ev, opts)
  local ev_name = tostring(ev.event or "")
  local ts = tonumber(ev.ts) or util.now()
  local changed = false
  local dry_run = opts and opts.dry_run
  local silent = opts and opts.silent == true
  local has_pending = type(sess.pending_requests) == "table" and next(sess.pending_requests) ~= nil

  if ev.native_id and ev.native_id ~= "" then
    if not sess.native_id or sess.native_id == "" or ev_name == "SessionStart" then
      if sess.native_id ~= ev.native_id then
        sess.native_id = ev.native_id
        changed = true
      end
    end
  end

  if ev_name == "SessionStart" then
    if sess.status == "initial" or sess.status == "unknown" or sess.status == "stopped" then
      status.transition(sess, "idle", { ts = ts, silent = silent })
      changed = true
    end
  elseif ev_name == "UserPromptSubmit" then
    sess.pending_requests = nil
    sess.active_request_id = nil
    status.transition(sess, "working", { ts = ts, silent = silent })
    changed = true
  elseif ev_name == "PreToolUse" then
    if not has_pending then
      sess.active_request_id = nil
      status.transition(sess, "working", { ts = ts, silent = silent })
      changed = true
    end
  elseif ev_name == "PermissionRequest" then
    local req_id = (ev.request_id and ev.request_id ~= "") and ev.request_id or "__claude__"
    sess.pending_requests = sess.pending_requests or {}
    sess.pending_requests[req_id] = ts
    sess.active_request_id = ev.request_id
    local reason = ev.tool_name and ("approve " .. ev.tool_name) or "permission required"
    status.transition(sess, "needs_you", { ts = ts, reason = reason, source = "hook", silent = silent })
    changed = true
  elseif ev_name == "Notification" then
    local ntype = tostring(ev.notification_type or ""):lower()
    if ntype == "permission_prompt" or ntype == "elicitation_dialog" then
      local reason = (ntype == "elicitation_dialog") and "input needed" or "permission required"
      status.transition(sess, "needs_you", { ts = ts, reason = reason, source = "hook", silent = silent })
      changed = true
    end
  elseif ev_name == "PostToolUse" or ev_name == "PostToolUseFailure" then
    if sess.pending_requests then
      local req_id = (ev.request_id and ev.request_id ~= "") and ev.request_id or nil
      if req_id and sess.pending_requests[req_id] ~= nil then
        sess.pending_requests[req_id] = nil
      elseif sess.pending_requests["__claude__"] ~= nil then
        sess.pending_requests["__claude__"] = nil
      end
      if next(sess.pending_requests) == nil then
        sess.pending_requests = nil
      end
    end
    local still_pending = type(sess.pending_requests) == "table" and next(sess.pending_requests) ~= nil
    if sess.status == "needs_you" and not still_pending then
      sess.active_request_id = nil
      status.transition(sess, "working", { ts = ts, silent = silent })
      changed = true
    end
  elseif ev_name == "Stop" then
    sess.pending_requests = nil
    sess.active_request_id = nil
    status.transition(sess, "done", { ts = ts, silent = silent })
    changed = true
  elseif ev_name == "SessionEnd" then
    sess.pending_requests = nil
    sess.active_request_id = nil
    status.transition(sess, "idle", { ts = ts, silent = silent })
    changed = true
  end

  if changed then
    sess.updated_at = ts
    if not dry_run then
      store.notify()
    end
  end
  return changed
end

function M.apply_title(_sess, _title, _opts)
  return false
end

return M
