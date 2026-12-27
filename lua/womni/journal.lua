local config = require("womni.config")
local store = require("womni.store")
local util = require("womni.util")

local M = {}

local watcher = nil
local watched_dir = nil
local event_handler = nil

function M.set_handler(fn)
  event_handler = fn
end

function M.journal_path(run_id)
  return vim.fs.joinpath(config.journal_dir(), tostring(run_id) .. ".jsonl")
end

local function read_from_offset(path, offset)
  local fd = vim.uv.fs_open(path, "r", tonumber("600", 8))
  if not fd then
    return nil, offset
  end
  local stat = vim.uv.fs_fstat(fd)
  local size = stat and stat.size or 0
  if size < offset then
    -- File truncated/replaced; restart from beginning
    offset = 0
  end
  if size == offset then
    vim.uv.fs_close(fd)
    return "", offset
  end
  local data = vim.uv.fs_read(fd, size - offset, offset)
  vim.uv.fs_close(fd)
  if not data then
    return nil, offset
  end
  -- Only advance through the last complete newline so partial writes wait
  local last_nl = data:match(".*()\n")
  if not last_nl then
    return "", offset
  end
  return data:sub(1, last_nl), offset + last_nl
end

function M.replay_run(run_id, handler_or_opts)
  if not run_id or run_id == "" then
    return 0
  end
  local handler, skip_save, silent, dry_run, stopping
  if type(handler_or_opts) == "table" then
    handler = handler_or_opts.handler
    skip_save = handler_or_opts.skip_save == true
    silent = handler_or_opts.silent == true
    dry_run = handler_or_opts.dry_run == true
    stopping = handler_or_opts.stopping == true
  else
    handler = handler_or_opts
    skip_save = false
    silent = false
    dry_run = false
    stopping = false
  end
  local sess = store.get_session_by_run_id(run_id)
  if not sess then
    return 0
  end
  sess.seen_event_ids = sess.seen_event_ids or {}
  sess.journal_offset = tonumber(sess.journal_offset) or 0
  local prev_offset = sess.journal_offset

  local path = M.journal_path(run_id)
  local chunk, new_offset = read_from_offset(path, sess.journal_offset)
  if chunk == nil then
    return 0
  end
  sess.journal_offset = new_offset
  if chunk == "" then
    if not skip_save and new_offset ~= prev_offset then
      store.save()
    end
    return 0
  end

  local batch = {}
  for _, line in ipairs(vim.split(chunk, "\n", { plain = true })) do
    if line ~= "" then
      local ok, ev = pcall(vim.json.decode, line)
      if ok and type(ev) == "table" and ev.run_id == sess.run_id then
        local eid = ev.event_id
        local dup = eid and sess.seen_event_ids[eid]
        if not dup then
          if eid then
            sess.seen_event_ids[eid] = true
          end
          table.insert(batch, ev)
        end
      end
    end
  end

  local fn = handler or event_handler
  local applied = 0
  local initial_status = sess.status
  local coalesce = (not silent) and (#batch > 1)
  local ev_opts = {
    silent = silent or coalesce,
    dry_run = dry_run,
    stopping = stopping,
  }
  for _, ev in ipairs(batch) do
    if fn then
      local ok_h = pcall(fn, sess, ev, ev_opts)
      if ok_h then
        applied = applied + 1
      end
    end
  end
  if coalesce and applied > 0 and sess.status ~= initial_status and (sess.status == "needs_you" or sess.status == "done") then
    require("womni.status").emit_transition(sess, initial_status, sess.status, { ts = sess.updated_at })
  end
  if not skip_save and (applied > 0 or new_offset ~= prev_offset) then
    store.save()
  end
  return applied
end

function M.replay_all(handler)
  local total = 0
  for _, sess in ipairs(store.all_sessions()) do
    if sess.run_id and sess.status ~= "stopped" then
      total = total + M.replay_run(sess.run_id, handler)
    end
  end
  return total
end

function M.prune_run(run_id)
  if not run_id or run_id == "" then
    return false
  end
  local path = M.journal_path(run_id)
  if util.file_exists(path) then
    return vim.uv.fs_unlink(path) == true
  end
  return false
end

function M.start()
  local dir = config.journal_dir()
  if watcher and watched_dir == dir then
    return true
  end
  M.stop()
  local ok_dir = util.ensure_dir(dir)
  if not ok_dir then
    return false
  end
  local handle = vim.uv.new_fs_event()
  if not handle then
    return false
  end
  watched_dir = dir
  watcher = handle
  local ok, started = pcall(handle.start, handle, dir, {}, function(err, filename)
    if err then
      return
    end
    if type(filename) == "string" and filename:sub(-6) == ".jsonl" then
      local run_id = filename:sub(1, -7)
      vim.schedule(function()
        if watcher ~= handle then
          return
        end
        M.replay_run(run_id)
      end)
    else
      vim.schedule(function()
        if watcher ~= handle then
          return
        end
        M.replay_all()
      end)
    end
  end)
  if not ok or not started then
    M.stop()
    return false
  end
  return true
end

function M.stop()
  if watcher then
    pcall(function()
      watcher:stop()
      watcher:close()
    end)
    watcher = nil
    watched_dir = nil
  end
end

function M.is_running()
  return watcher ~= nil
end

return M
