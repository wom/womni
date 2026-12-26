# womni

Standalone Neovim Lua plugin for managing concurrent **Codex**, **Copilot**, and **`agy`** CLI agent sessions (plus ordinary shells) in Neovim terminals backed by a dedicated tmux server.

## Requirements

- Neovim >= 0.11
- `tmux` >= 3.3
- `python3` (for `bin/womni-report`)

## Setup

```lua
require("womni").setup({
  default_view = "agents",      -- "agents" | "spaces"
  open_mode = "reuse",          -- "reuse" | "vsplit"
  pane_right_click = true,      -- right-click main panes for split/zoom/close menu
  sidebar_width = 36,
  menu_key = "<M-a>",           -- global chord in Normal & Terminal mode
  tmux_socket = "womni",        -- private tmux server socket name
  auto_open_on_empty = false,   -- opt-in startup audit on empty `nvim`
})
```

Run `:WomniSetupHooks` once to idempotently install `womni` hook entries alongside existing hooks for Codex (`~/.codex/hooks.json`), Copilot (`~/.copilot/hooks/womni.json`), and `agy` (`~/.gemini/config/hooks.json` under `"womni"`). Run `:checkhealth womni` to verify dependencies and hook registration.

## Commands

| Command | Action |
| --- | --- |
| `:Womni` | Open or focus the global sidebar |
| `:WomniStart <provider> [cwd]` | Start `codex`, `copilot`, `agy`, or `shell` in the active Space |
| `:WomniToggleView` | Switch sidebar between **Agents** and **Spaces** views |
| `:WomniMenu` | Open the floating popup menu (also `<M-a>`) |
| `:WomniNextInput` | Jump to the oldest `Needs you` agent across all Spaces |
| `:WomniNextDone` | Jump to the oldest unread `Done` agent across all Spaces |
| `:WomniBack` | Return to the pre-triage Space and exact pane |
| `:WomniScrollback` | Open the active tmux session's scrollback in a scratch buffer |
| `:WomniZoom` | Toggle zoom on the active pane in the current Space |
| `:WomniSplash` | Show the womni splash screen in the active pane |
| `:WomniCopilotResume` | Browse and resume a saved GitHub Copilot CLI session |
| `:WomniReview` | Audit and review detached background sessions (on-demand) |
| `:WomniSetupHooks` | Idempotently install/update hook entries |
| `:WomniSpace [name] [dir]` | Create or switch to a Space |
| `:WomniDeleteSpace[!] [name]` | Delete a Space (stops its sessions after confirmation; `!` skips prompt) |
| `:WomniStop` | Stop the active session (retains saved entry) |
| `:WomniForget` | Forget a stopped session entry |
| `:WomniRename [label]` | Set a manual label on the active session |

## Tests

```sh
bash tests/run.sh
```
