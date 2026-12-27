local config = require("womni.config")
local providers = require("womni.providers")
local status = require("womni.status")
local store = require("womni.store")

local M = {}

local notify_fn = nil
local ui_send_fn = nil
local last_title = nil
local title_captured = false
local orig_title = nil
local orig_titlestring = nil

function M.set_notify_fn(fn)
  notify_fn = fn
end

function M.set_ui_send_fn(fn)
  ui_send_fn = fn
end

local function restore_window_title()
  if title_captured then
    pcall(function()
      vim.o.title = orig_title
      vim.o.titlestring = orig_titlestring
    end)
    title_captured = false
    orig_title = nil
    orig_titlestring = nil
  end
  last_title = nil
end

function M.reset()
  restore_window_title()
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
      local osc = "\27]9;" .. sanitize_osc(msg) .. "\7"
      if type(vim.env.TMUX) == "string" and vim.env.TMUX ~= "" then
        osc = "\27Ptmux;\27" .. osc .. "\27\\"
      end
      send(osc)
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
    restore_window_title()
    return nil
  end
  if #store.state.spaces == 0 then
    restore_window_title()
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
      if not title_captured then
        orig_title = vim.o.title
        orig_titlestring = vim.o.titlestring
        title_captured = true
      end
      vim.o.title = true
      vim.o.titlestring = title:gsub("%%", "%%%%")
    end)
  end
  return title
end

return M
