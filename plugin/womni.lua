if vim.g.loaded_womni or require("womni").is_initialized() then
  return
end
vim.g.loaded_womni = true

-- Quiet bootstrap: registers commands/keymaps/autocmds without opening windows,
-- running audits, or mutating any hook configs.
require("womni").setup()
