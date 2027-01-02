local M = {}

local id_counter = 0
local clock_fn = nil

function M.set_clock(fn)
  clock_fn = fn
end

function M.now()
  if clock_fn then
    return clock_fn()
  end
  return os.time()
end

function M.new_id(prefix)
  id_counter = id_counter + 1
  local rand_hex
  local bytes = vim.uv.random(4)
  if type(bytes) == "string" and #bytes == 4 then
    local b1, b2, b3, b4 = bytes:byte(1, 4)
    rand_hex = string.format("%02x%02x%02x%02x", b1, b2, b3, b4)
  else
    rand_hex = string.format("%08x", tonumber(vim.uv.hrtime() % 0x100000000) or id_counter)
  end
  local base = string.format("%x-%x-%s", M.now(), id_counter, rand_hex)
  if prefix and prefix ~= "" then
    return prefix .. "_" .. base
  end
  return base
end

function M.new_uuid()
  local bytes = vim.uv.random(16)
  local b = {}
  if type(bytes) == "string" and #bytes == 16 then
    for i = 1, 16 do
      b[i] = bytes:byte(i)
    end
  else
    for i = 1, 16 do
      b[i] = math.random(0, 255)
    end
  end
  -- RFC 4122 version 4 and variant 1
  b[7] = bit.bor(bit.band(b[7], 0x0f), 0x40)
  b[9] = bit.bor(bit.band(b[9], 0x3f), 0x80)
  return string.format(
    "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
    b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8],
    b[9], b[10], b[11], b[12], b[13], b[14], b[15], b[16]
  )
end

-- Exact civil-date UTC epoch conversion (Howard Hinnant's days_from_civil), TZ/DST-independent
function M.parse_iso_ts(str)
  if type(str) ~= "string" then
    return nil
  end
  local y, m, d, H, Min, S, rest = str:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(.*)$")
  if not y then
    return nil
  end
  y, m, d, H, Min, S = tonumber(y), tonumber(m), tonumber(d), tonumber(H), tonumber(Min), tonumber(S)
  if m <= 2 then
    y = y - 1
  end
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local mp = (m > 2) and (m - 3) or (m + 9)
  local doy = math.floor((153 * mp + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  local days = era * 146097 + doe - 719468
  local ts = days * 86400 + H * 3600 + Min * 60 + S
  if type(rest) == "string" and rest ~= "" then
    local tz = rest:match("^%.?%d*(.*)$") or ""
    local sign, tzh, tzm = tz:match("^([+-])(%d%d):?(%d%d)")
    if sign then
      local offset = (tonumber(tzh) * 3600 + tonumber(tzm) * 60)
      if sign == "+" then
        ts = ts - offset
      else
        ts = ts + offset
      end
    end
  end
  return ts
end

function M.format_age(ts, now_ts)
  if type(ts) ~= "number" or ts <= 0 then
    return "?"
  end
  local ref = now_ts or M.now()
  local diff = math.max(0, math.floor(ref - ts))
  if diff < 60 then
    return "<1m"
  elseif diff < 3600 then
    return tostring(math.floor(diff / 60)) .. "m"
  elseif diff < 86400 then
    return tostring(math.floor(diff / 3600)) .. "h"
  else
    return tostring(math.floor(diff / 86400)) .. "d"
  end
end

function M.normalize_dir(path)
  if type(path) ~= "string" or path == "" then
    return vim.fs.normalize(vim.fn.getcwd())
  end
  local normalized = vim.fs.normalize(path)
  if not vim.startswith(normalized, "/") then
    normalized = vim.fs.normalize(vim.fs.abspath(normalized))
  end
  if #normalized > 1 and normalized:sub(-1) == "/" then
    normalized = normalized:sub(1, -2)
  end
  return normalized
end

function M.short_dir(path)
  if type(path) ~= "string" or path == "" then
    return ""
  end
  local normalized = M.normalize_dir(path)
  local home = vim.env.HOME
  if type(home) == "string" and home ~= "" then
    local norm_home = vim.fs.normalize(home)
    if normalized == norm_home then
      return "~"
    elseif vim.startswith(normalized, norm_home .. "/") then
      return "~" .. normalized:sub(#norm_home + 1)
    end
  end
  return normalized
end

function M.truncate_display(str, max_width)
  local s = tostring(str or ""):gsub("[\r\n]+", " ")
  if not max_width or max_width <= 0 then
    return ""
  end
  if vim.fn.strdisplaywidth(s) <= max_width then
    return s
  end
  if max_width == 1 then
    return "…"
  end
  local target = max_width - 1
  local nchars = vim.fn.strchars(s)
  local out = ""
  local width = 0
  for i = 0, nchars - 1 do
    local ch = vim.fn.strcharpart(s, i, 1)
    local cw = vim.fn.strdisplaywidth(ch)
    if width + cw > target then
      break
    end
    out = out .. ch
    width = width + cw
  end
  return out .. "…"
end

function M.ensure_dir(dir, mode)
  if type(dir) ~= "string" or dir == "" then
    return false, "invalid directory"
  end
  local st = vim.uv.fs_stat(dir)
  if st then
    if st.type == "directory" then
      return true, nil
    end
    return false, "path exists and is not a directory: " .. dir
  end
  local ok_call, res
  if mode ~= nil then
    ok_call, res = pcall(vim.fn.mkdir, dir, "p", mode)
  else
    ok_call, res = pcall(vim.fn.mkdir, dir, "p")
  end
  if not ok_call then
    return false, "failed to create directory: " .. dir .. " (" .. tostring(res) .. ")"
  end
  if res ~= 1 and vim.fn.isdirectory(dir) ~= 1 then
    return false, "failed to create directory: " .. dir
  end
  return true, nil
end

function M.atomic_write_file(path, content)
  local parent = vim.fs.dirname(path)
  local ok_dir, dir_err = M.ensure_dir(parent)
  if not ok_dir then
    return false, dir_err
  end
  local stat = vim.uv.fs_stat(path)
  local mode = (stat and stat.mode and bit.band(stat.mode, 511)) or tonumber("600", 8)
  local tmp = string.format("%s.tmp.%d.%s", path, vim.fn.getpid(), M.new_id("w"))
  local fd, open_err = vim.uv.fs_open(tmp, "wx", mode)
  if not fd then
    return false, "fs_open failed: " .. tostring(open_err)
  end
  local written, write_err = vim.uv.fs_write(fd, content, 0)
  vim.uv.fs_fsync(fd)
  local close_ok, close_err = vim.uv.fs_close(fd)
  if not written or written ~= #content then
    pcall(vim.uv.fs_unlink, tmp)
    return false, "fs_write failed: " .. tostring(write_err or "short write")
  end
  if not close_ok then
    pcall(vim.uv.fs_unlink, tmp)
    return false, "fs_close failed: " .. tostring(close_err)
  end
  local rename_ok, rename_err = vim.uv.fs_rename(tmp, path)
  if not rename_ok then
    pcall(vim.uv.fs_unlink, tmp)
    return false, "fs_rename failed: " .. tostring(rename_err)
  end
  return true, nil
end

function M.atomic_write_json(path, tbl)
  local ok_enc, encoded = pcall(vim.json.encode, tbl)
  if not ok_enc then
    return false, "json encode failed: " .. tostring(encoded)
  end
  return M.atomic_write_file(path, encoded .. "\n")
end

function M.read_file(path)
  if type(path) ~= "string" or path == "" then
    return nil, "invalid path"
  end
  local fd, open_err = vim.uv.fs_open(path, "r", tonumber("600", 8))
  if not fd then
    return nil, open_err
  end
  local stat = vim.uv.fs_fstat(fd)
  local size = stat and stat.size or 0
  local data, read_err = vim.uv.fs_read(fd, size, 0)
  vim.uv.fs_close(fd)
  if data == nil then
    return nil, read_err
  end
  return data, nil
end

function M.read_json(path)
  local raw, read_err = M.read_file(path)
  if not raw then
    return nil, read_err
  end
  local ok_dec, decoded = pcall(vim.json.decode, raw)
  if not ok_dec then
    return nil, "json decode failed: " .. tostring(decoded)
  end
  return decoded, nil
end

function M.dir_exists(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local stat = vim.uv.fs_stat(path)
  return stat ~= nil and stat.type == "directory"
end

function M.file_exists(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local stat = vim.uv.fs_stat(path)
  return stat ~= nil and stat.type == "file"
end

function M.is_executable(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  return vim.fn.executable(path) == 1
end

function M.is_hostname_title(title)
  if type(title) ~= "string" or title == "" then
    return false
  end
  local host = vim.uv.os_gethostname()
  if type(host) ~= "string" or host == "" then
    return false
  end
  local lower_t = vim.trim(title):lower()
  local lower_h = host:lower()
  local short_h = lower_h:match("^([^.]+)") or lower_h
  return lower_t == lower_h or lower_t == short_h
end

return M
