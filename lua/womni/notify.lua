local config = require("womni.config")
local providers = require("womni.providers")
local status = require("womni.status")
local store = require("womni.store")

local M = {}

local notify_fn = nil
local ui_send_fn = nil
local last_title = nil

function M.set_notify_fn(fn)
  notify_fn = fn
end

function M.set_ui_send_fn(fn)
  ui_send_fn = fn
end

function M.reset()
  last_title = nil
end

local function default_ui_send(seq)
  if #vim.api.nvim_list_uis() > 0 and vim.api.nvim_ui_send then
    pcall(vim.api.nvim_ui_send, seq)
  end
end

local function session_display_title(sess)
  if sess.label and sess.label ~= "" then
    return sess.label
  end
  if sess.term_title and sess.term_title ~= "" then
    return sess.term_title
  end
  return providers.provider_meta(providers.effective_provider(sess)).label
end

local function sanitize_osc(str)
  return (tostring(str or ""):gsub("[%c]", " "))
end

function M.on_transition(sess, prev_status, new_status, _opts)
  local cfg = config.get().notifications or {}
  if cfg.enabled == false then
    return false
  end
  if not sess or prev_status == new_status then
    return false
  end
  if sess.id == "__audit__" or store.get_session(sess.id) ~= sess then
    return false
  end
  if new_status ~= "needs_you" and new_status ~= "done" then
    return false
  end
  if new_status == "needs_you" and status.is_session_actively_viewed(sess) then
    return false
  end

  local sp = store.get_space(sess.space_id)
  local sp_name = sp and sp.name or "?"
  local title = session_display_title(sess)
  local msg
  if new_status == "needs_you" then
    local reason = (sess.needs_you_reason and sess.needs_you_reason ~= "")
      and (" (" .. sess.needs_you_reason .. ")")
      or ""
    msg = string.format("womni: %s · %s needs you%s", sp_name, title, reason)
  else
    msg = string.format("womni: %s · %s done", sp_name, title)
  end

  local send = ui_send_fn or default_ui_send
  if status.is_ui_focused() then
    if (cfg.when_focused or "notify") == "notify" then
      local emit = notify_fn or vim.notify
      local level = (new_status == "needs_you") and vim.log.levels.WARN or vim.log.levels.INFO
      emit(msg, level)
      return true
    end
  else
    local sent = false
    if (cfg.when_unfocused or "osc9") == "osc9" then
      send("\27]9;" .. sanitize_osc(msg) .. "\7")
      sent = true
    end
    if cfg.bell == true then
      send("\7")
      sent = true
    end
    return sent
  end
  return false
end

function M.update_window_title()
  if config.get().window_title == false then
    return nil
  end
  if #store.state.spaces == 0 then
    return nil
  end
  local needs_you, done, working = 0, 0, 0
  for _, sess in ipairs(store.all_sessions()) do
    if providers.is_session_agent(sess) and sess.status ~= "stopped" then
      if sess.status == "needs_you" then
        needs_you = needs_you + 1
      elseif sess.status == "done" then
        done = done + 1
      elseif sess.status == "working" then
        working = working + 1
      end
    end
  end
  local sp = store.get_active_space()
  local sp_name = sp and sp.name or "womni"
  local title
  if needs_you > 0 then
    title = string.format("! %d needs you · womni", needs_you)
  elseif done > 0 then
    title = string.format("✓ %d done · womni", done)
  elseif working > 0 then
    title = string.format("womni · %s (%d working)", sp_name, working)
  else
    title = string.format("womni · %s", sp_name)
  end
  if title ~= last_title then
    last_title = title
    pcall(function()
      vim.o.title = true
      vim.o.titlestring = title
    end)
  end
  return title
end

return M
