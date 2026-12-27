local store = require("womni.store")
local util = require("womni.util")

local M = {}

local cache = {} -- normalized dir -> { is_repo, branch, ahead, behind, dirty, fetched_at }
local in_flight = {} -- normalized dir -> true
local pending_force = {} -- normalized dir -> cb|true
local reset_epoch = 0
local dir_epochs = {} -- normalized dir -> integer
local runner_fn = nil
local CACHE_TTL_SEC = 10

function M.canonical_dir(dir)
  local norm = util.normalize_dir(dir)
  local real = vim.uv.fs_realpath(norm)
  if real and real ~= "" then
    return vim.fs.normalize(real)
  end
  return norm
end

function M.set_runner(fn)
  runner_fn = fn
end

function M.reset()
  reset_epoch = reset_epoch + 1
  cache = {}
  in_flight = {}
  pending_force = {}
  dir_epochs = {}
end

function M.invalidate(dir)
  if dir and dir ~= "" then
    local norm = util.normalize_dir(dir)
    dir_epochs[norm] = (dir_epochs[norm] or 0) + 1
    cache[norm] = nil
  end
end

local function run_sync(argv, timeout_ms)
  if runner_fn then
    return runner_fn(argv)
  end
  local ok, res = pcall(function()
    return vim.system(argv, { text = true, timeout = timeout_ms or 3000 }):wait()
  end)
  if not ok or not res then
    return { code = 1, stdout = "", stderr = tostring(res or "git failed") }
  end
  return {
    code = res.code or 1,
    stdout = res.stdout or "",
    stderr = res.stderr or "",
  }
end

local function run_async(argv, cb)
  if runner_fn then
    local res = runner_fn(argv)
    vim.schedule(function()
      cb(res)
    end)
    return
  end
  local ok, err = pcall(vim.system, argv, { text = true, timeout = 3000 }, vim.schedule_wrap(function(res)
    cb({
      code = (res and res.code) or 1,
      stdout = (res and res.stdout) or "",
      stderr = (res and res.stderr) or "",
    })
  end))
  if not ok then
    vim.schedule(function()
      cb({ code = 1, stdout = "", stderr = tostring(err) })
    end)
  end
end

function M.parse_status_v2(stdout)
  local info = {
    is_repo = true,
    branch = nil,
    ahead = 0,
    behind = 0,
    dirty = false,
  }
  for _, line in ipairs(vim.split(stdout or "", "\n", { plain = true })) do
    if line ~= "" then
      if vim.startswith(line, "# branch.head ") then
        local head = vim.trim(line:sub(#"# branch.head " + 1))
        if head ~= "" then
          info.branch = head
        end
      elseif vim.startswith(line, "# branch.ab ") then
        local ab = line:sub(#"# branch.ab " + 1)
        local a, b = ab:match("%+(%d+)%s+%-(%d+)")
        if a then info.ahead = tonumber(a) or 0 end
        if b then info.behind = tonumber(b) or 0 end
      elseif not vim.startswith(line, "# ") then
        info.dirty = true
      end
    end
  end
  return info
end

function M.get_status(dir)
  if not dir or dir == "" then
    return nil
  end
  return cache[util.normalize_dir(dir)]
end

function M.format_badge(info)
  if not info or not info.is_repo then
    return ""
  end
  local parts = {}
  if info.branch and info.branch ~= "" then
    table.insert(parts, info.branch)
  end
  if (info.ahead or 0) > 0 then
    table.insert(parts, "↑" .. tostring(info.ahead))
  end
  if (info.behind or 0) > 0 then
    table.insert(parts, "↓" .. tostring(info.behind))
  end
  if info.dirty then
    table.insert(parts, "*")
  end
  if #parts == 0 then
    return ""
  end
  return "(" .. table.concat(parts, " ") .. ")"
end

local function status_equal(a, b)
  if a == nil and b == nil then
    return true
  end
  if a == nil or b == nil then
    return false
  end
  return a.is_repo == b.is_repo
    and a.branch == b.branch
    and (a.ahead or 0) == (b.ahead or 0)
    and (a.behind or 0) == (b.behind or 0)
    and (a.dirty == true) == (b.dirty == true)
end

function M.refresh_async(dir, opts, on_update)
  if type(opts) == "function" then
    on_update = opts
    opts = {}
  end
  opts = opts or {}
  if not dir or dir == "" then
    return
  end
  local norm = util.normalize_dir(dir)
  if not util.dir_exists(norm) then
    if cache[norm] ~= nil then
      cache[norm] = nil
      if on_update then
        pcall(on_update, nil, norm)
      end
    end
    return
  end
  local existing = cache[norm]
  local now = util.now()
  if not opts.force and existing and existing.fetched_at and (now - existing.fetched_at) < CACHE_TTL_SEC then
    return
  end
  if in_flight[norm] then
    if opts.force then
      pending_force[norm] = on_update or true
    end
    return
  end
  local my_reset = reset_epoch
  local my_dir_epoch = dir_epochs[norm] or 0
  in_flight[norm] = true
  run_async({ "git", "-C", norm, "status", "--porcelain=v2", "--branch" }, function(res)
    if my_reset ~= reset_epoch or my_dir_epoch ~= (dir_epochs[norm] or 0) then
      if my_reset == reset_epoch then
        in_flight[norm] = nil
      end
      return
    end
    in_flight[norm] = nil
    local next_info = nil
    if res and res.code == 0 then
      next_info = M.parse_status_v2(res.stdout)
      next_info.fetched_at = util.now()
    else
      local stderr = tostring((res and res.stderr) or ""):lower()
      if stderr:find("not a git repository", 1, true) then
        next_info = { is_repo = false, branch = nil, ahead = 0, behind = 0, dirty = false, fetched_at = util.now() }
      end
    end
    if next_info then
      local changed = not status_equal(existing, next_info)
      cache[norm] = next_info
      if changed and on_update then
        pcall(on_update, next_info, norm)
      end
    end
    local pf = pending_force[norm]
    if pf then
      pending_force[norm] = nil
      local pf_cb = type(pf) == "function" and pf or on_update
      M.refresh_async(norm, { force = true }, pf_cb)
    end
  end)
end

function M.refresh_spaces(opts, on_update)
  if type(opts) == "function" then
    on_update = opts
    opts = {}
  end
  for _, sp in ipairs(store.state.spaces) do
    if sp.dir and sp.dir ~= "" then
      M.refresh_async(sp.dir, opts, on_update)
    end
  end
end

function M.is_git_repo_fast(dir)
  if not dir or dir == "" then
    return false
  end
  local norm = util.normalize_dir(dir)
  if not util.dir_exists(norm) then
    cache[norm] = nil
    return false
  end
  local cached = cache[norm]
  if cached and cached.fetched_at and (util.now() - cached.fetched_at) < CACHE_TTL_SEC then
    return cached.is_repo == true
  end
  M.refresh_async(norm)
  local found = vim.fs.find(".git", { path = norm, upward = true })
  return found ~= nil and #found > 0
end

function M.is_git_repo(dir)
  if not dir or dir == "" then
    return false
  end
  local norm = util.normalize_dir(dir)
  if not util.dir_exists(norm) then
    cache[norm] = nil
    return false
  end
  local cached = cache[norm]
  if cached and cached.fetched_at and (util.now() - cached.fetched_at) < CACHE_TTL_SEC then
    return cached.is_repo == true
  end
  local res = run_sync({ "git", "-C", norm, "rev-parse", "--is-inside-work-tree" })
  local ok = res and res.code == 0 and vim.trim(res.stdout or "") == "true"
  if ok then
    if cached and cached.is_repo then
      cached.fetched_at = util.now()
    else
      cache[norm] = { is_repo = true, fetched_at = util.now() }
    end
  else
    local stderr = tostring((res and res.stderr) or ""):lower()
    if stderr:find("not a git repository", 1, true) then
      cache[norm] = { is_repo = false, fetched_at = util.now() }
    end
  end
  return ok
end

function M.branch_slug(branch)
  if type(branch) ~= "string" then
    return nil
  end
  local slug = vim.trim(branch):gsub("[^%w._-]+", "-"):gsub("%-+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  if slug == "" or slug == "." or slug == ".." then
    return nil
  end
  return slug
end

function M.repo_name(dir)
  local norm = util.normalize_dir(dir)
  local res = run_sync({ "git", "-C", norm, "rev-parse", "--git-common-dir" })
  if res and res.code == 0 then
    local gdir = vim.trim(res.stdout or "")
    if gdir ~= "" then
      if not vim.startswith(gdir, "/") then
        gdir = util.normalize_dir(vim.fs.joinpath(norm, gdir))
      else
        gdir = util.normalize_dir(gdir)
      end
      if vim.fs.basename(gdir) == ".git" then
        return vim.fs.basename(vim.fs.dirname(gdir))
      end
      return vim.fs.basename(gdir):gsub("%.git$", "")
    end
  end
  return vim.fs.basename(norm)
end

function M.list_worktrees(dir)
  local norm = util.normalize_dir(dir)
  local res = run_sync({ "git", "-C", norm, "worktree", "list", "--porcelain" })
  if not res or res.code ~= 0 then
    return nil, (res and res.stderr and vim.trim(res.stderr) ~= "" and vim.trim(res.stderr)) or "git worktree list failed"
  end
  local out = {}
  local cur = nil
  for _, line in ipairs(vim.split(res.stdout or "", "\n", { plain = true })) do
    if line == "" then
      if cur and cur.path then
        table.insert(out, cur)
      end
      cur = nil
    elseif vim.startswith(line, "worktree ") then
      cur = { path = util.normalize_dir(line:sub(#"worktree " + 1)), bare = false, detached = false }
    elseif cur then
      if vim.startswith(line, "HEAD ") then
        cur.head = vim.trim(line:sub(#"HEAD " + 1))
      elseif vim.startswith(line, "branch ") then
        local ref = vim.trim(line:sub(#"branch " + 1))
        cur.branch = ref:gsub("^refs/heads/", "")
      elseif line == "bare" then
        cur.bare = true
      elseif line == "detached" then
        cur.detached = true
      end
    end
  end
  if cur and cur.path then
    table.insert(out, cur)
  end
  return out, nil
end

function M.branch_exists(dir, branch)
  local norm = util.normalize_dir(dir)
  local res = run_sync({ "git", "-C", norm, "show-ref", "--verify", "--quiet", "refs/heads/" .. branch })
  return res ~= nil and res.code == 0
end

function M.create_worktree(dir, branch, worktree_root)
  local norm = util.normalize_dir(dir)
  local clean_branch = vim.trim(tostring(branch or ""))
  if clean_branch == "" or clean_branch:sub(1, 1) == "-" then
    return nil, "invalid branch name"
  end
  local slug = M.branch_slug(clean_branch)
  if not slug then
    return nil, "invalid branch name"
  end
  if not worktree_root or worktree_root == "" then
    return nil, "worktree_dir not configured"
  end
  local repo = M.repo_name(norm)
  local wt_parent = vim.fs.joinpath(util.normalize_dir(worktree_root), repo)
  local ok_dir, dir_err = util.ensure_dir(wt_parent)
  if not ok_dir then
    return nil, dir_err
  end
  local wt_path = vim.fs.joinpath(wt_parent, slug)
  if util.dir_exists(wt_path) then
    return nil, "worktree path already exists: " .. wt_path
  end

  local argv
  if M.branch_exists(norm, clean_branch) then
    argv = { "git", "-C", norm, "worktree", "add", "--", wt_path, clean_branch }
  else
    argv = { "git", "-C", norm, "worktree", "add", "-b", clean_branch, "--", wt_path }
  end
  local res = run_sync(argv, 15000)
  if not res or res.code ~= 0 then
    local msg = (res and res.stderr and vim.trim(res.stderr) ~= "" and vim.trim(res.stderr))
      or "git worktree add failed"
    return nil, msg
  end
  M.invalidate(wt_path)
  return util.normalize_dir(wt_path), nil
end

function M.remove_worktree(repo_dir, wt_path, opts)
  opts = opts or {}
  local norm_repo = util.normalize_dir(repo_dir)
  local norm_wt = util.normalize_dir(wt_path)
  local argv = { "git", "-C", norm_repo, "worktree", "remove" }
  if opts.force then
    table.insert(argv, "--force")
  end
  table.insert(argv, "--")
  table.insert(argv, norm_wt)
  local res = run_sync(argv, 15000)
  if not res or res.code ~= 0 then
    local err = (res and res.stderr and vim.trim(res.stderr) ~= "" and vim.trim(res.stderr))
      or "git worktree remove failed"
    local lower = err:lower()
    local needs_force = (not opts.force) and (
      lower:find("modified or untracked", 1, true) ~= nil
      or lower:find("use --force", 1, true) ~= nil
      or lower:find("dirty", 1, true) ~= nil
    )
    return false, err, needs_force
  end
  M.invalidate(norm_wt)
  return true, nil, false
end

return M
