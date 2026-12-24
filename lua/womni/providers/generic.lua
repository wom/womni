local M = {}

M.name = "generic"
M.is_agent = true

function M.launch_cmd(opts)
  if opts and opts.cmd and #opts.cmd > 0 then
    return vim.deepcopy(opts.cmd)
  end
  local shell = vim.o.shell
  if type(shell) ~= "string" or shell == "" then
    shell = vim.env.SHELL or "/bin/sh"
  end
  return { shell }
end

function M.resume_cmd(_native_id, _opts)
  return nil, "provider does not support native resume"
end

function M.apply_event(_sess, _ev)
  return false
end

function M.apply_title(_sess, _title)
  return false
end

return M
