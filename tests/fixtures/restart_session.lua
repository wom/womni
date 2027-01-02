local phase, test_dir, socket = unpack(arg)
local fixture_dir = vim.fs.dirname(arg[0])
vim.opt.rtp:prepend(vim.fs.normalize(vim.fs.joinpath(fixture_dir, "../..")))

local actions = require("womni.actions")
local store = require("womni.store")
local tmux = require("womni.tmux")

-- A new shell would still be waiting for "before", so it cannot answer "after".
local shell_script = [[
IFS= read -r input && [ "$input" = before ] || exit 1
printf '%s\n' WOMNI_BEFORE_RESTART
IFS= read -r input && [ "$input" = after ] || exit 1
printf '%s\n' WOMNI_AFTER_RESTART
sleep 30
]]

require("womni").setup({
  state_dir = vim.fs.joinpath(test_dir, "restart-state"),
  tmux_socket = socket,
  poll_ms = 0,
  providers = { shell = { cmd = { "sh", "-c", shell_script } } },
})

local function get_session()
  local sessions = store.all_sessions()
  assert(#sessions == 1, "expected exactly one saved session")
  return sessions[1]
end

local function wait_for_output(sess, marker)
  assert(vim.wait(5000, function()
    local text = tmux.capture_pane(sess.tmux_session, { start = "-" })
    return text and text:find(marker, 1, true) ~= nil
  end, 50), "missing shell output: " .. marker)
end

if phase == "start" then
  vim.cmd.WomniSpace({ args = { "restart", test_dir } })
  vim.cmd.WomniStart("shell")
else
  assert(phase == "reconnect", "unexpected restart phase: " .. tostring(phase))
  local sess = get_session()
  assert(sess.status ~= "stopped", "shell should still be running after Neovim exits")
  assert(actions.open_session(sess.id), "could not reconnect to saved shell")
end

local sess = get_session()
assert(sess.bufnr and vim.bo[sess.bufnr].buftype == "terminal", "expected an attached terminal buffer")
assert(vim.wait(5000, function()
  local clients = tmux.list_clients(sess.tmux_session)
  return clients and #clients == 1
end, 50), "tmux client did not attach")

if phase == "start" then
  vim.api.nvim_chan_send(sess.job_id, "before\r")
else
  vim.api.nvim_chan_send(sess.job_id, "after\r")
  wait_for_output(sess, "WOMNI_AFTER_RESTART")
end
wait_for_output(sess, "WOMNI_BEFORE_RESTART")
vim.cmd("qa!")
