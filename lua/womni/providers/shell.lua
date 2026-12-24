local M = {}

M.name = "shell"
M.is_agent = false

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

function M.resume_cmd(_native_id, opts)
  return M.launch_cmd(opts), nil
end

function M.apply_event(_sess, _ev)
  return false
end

function M.apply_title(_sess, _title)
  return false
end

return M
