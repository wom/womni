local status = require("womni.status")
local store = require("womni.store")
local util = require("womni.util")

local M = {}

M.name = "agy"
M.is_agent = true

function M.launch_cmd(opts)
  local base = (opts and opts.cmd) or { "agy" }
  return vim.deepcopy(base)
end

function M.resume_cmd(native_id, opts)
  if not native_id or native_id == "" then
    return nil, "no native conversation ID saved"
  end
  local base = (opts and opts.cmd) or { "agy" }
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
  local title_needs_you = (sess.status == "needs_you" and sess.needs_you_source == "title")

  if ev.native_id and ev.native_id ~= "" and sess.native_id ~= ev.native_id then
    sess.native_id = ev.native_id
    changed = true
  end

  if ev_name == "SessionStart" then
    if sess.status == "initial" or sess.status == "unknown" or sess.status == "stopped" then
      status.transition(sess, "idle", { ts = ts, silent = silent })
      changed = true
    end
  elseif ev_name == "PreInvocation" then
    if title_needs_you then
      sess.pre_title_status = "working"
    else
      status.transition(sess, "working", { ts = ts, silent = silent })
      changed = true
    end
  elseif ev_name == "PreToolUse" then
    if ev.tool_name == "ask_question" then
      sess.active_request_id = ev.request_id
      status.transition(sess, "needs_you", { ts = ts, reason = "ask_question", source = "hook", silent = silent })
      changed = true
    elseif title_needs_you then
      sess.pre_title_status = "working"
    else
      status.transition(sess, "working", { ts = ts, silent = silent })
      changed = true
    end
  elseif ev_name == "PostToolUse" then
    if sess.status == "needs_you" and sess.needs_you_source ~= "title" then
      sess.active_request_id = nil
      status.transition(sess, "working", { ts = ts, silent = silent })
      changed = true
    end
  elseif ev_name == "PostInvocation" then
    -- Invocation step finished; wait for Stop to mark Done unless idle
  elseif ev_name == "Stop" then
    if ev.termination_reason == "USER_CANCELED" then
      sess.active_request_id = nil
      status.transition(sess, "idle", { ts = ts, silent = silent })
      changed = true
    elseif ev.fully_idle == false then
      -- Background tasks still running; keep Working (or preserve title-based needs_you)
      if title_needs_you then
        sess.pre_title_status = "working"
      else
        status.transition(sess, "working", { ts = ts, silent = silent })
        changed = true
      end
    else
      sess.active_request_id = nil
      status.transition(sess, "done", { ts = ts, silent = silent })
      changed = true
    end
  end

  if changed then
    sess.updated_at = ts
    if not dry_run then
      store.notify()
    end
  end
  return changed
end

function M.parse_needs_you_title(title)
  if type(title) ~= "string" or title == "" then
    return nil
  end
  local count = title:match("(%d+)%s+needs%s+you")
  if count and tonumber(count) and tonumber(count) > 0 then
    return tonumber(count)
  end
  return nil
end

function M.apply_title(sess, title, opts)
  if not sess or sess.status == "stopped" then
    return false
  end
  local dry_run = opts and opts.dry_run
  local count = M.parse_needs_you_title(title)
  if count then
    local reason = tostring(count) .. " needs you"
    if sess.status ~= "needs_you" then
      sess.pre_title_status = (sess.status == "working" or sess.status == "done") and sess.status or "idle"
      status.transition(sess, "needs_you", {
        ts = util.now(),
        reason = reason,
        source = "title",
        silent = opts and opts.silent == true,
      })
      sess.updated_at = util.now()
      if not dry_run then
        store.notify()
      end
      return true
    elseif sess.needs_you_source == "title" and sess.needs_you_reason ~= reason then
      sess.needs_you_reason = reason
      sess.updated_at = util.now()
      if not dry_run then
        store.notify()
      end
      return true
    end
    return false
  elseif sess.status == "needs_you" and sess.needs_you_source == "title" then
    -- Title resolved away from "N needs you": restore pre-title state (default idle)
    local restore = sess.pre_title_status or "idle"
    sess.pre_title_status = nil
    status.transition(sess, restore, { ts = util.now(), silent = opts and opts.silent == true })
    sess.updated_at = util.now()
    if not dry_run then
      store.notify()
    end
    return true
  end
  return false
end

return M
