# womni

Standalone Neovim Lua plugin for managing concurrent **Codex**, **GitHub Copilot**, **Claude Code**, and **`agy`** CLI agent sessions (plus ordinary shells) in Neovim terminals backed by a dedicated private tmux server.

## Typical Workflow

1. **Organize by Space:** Create a Space per repo (`N` or `[+]`), or right-click a git Space to spin up a grouped child worktree for parallel branches.
2. **Launch & switch in place:** Start Codex, Copilot, Claude Code, `agy`, or a Shell inside a Space (`a` / `[+]`). Clicking sessions in the sidebar swaps them in place while protecting open code buffers — use `v`/`s` or right-click when you want side-by-side splits.
3. **Run in parallel, triage from anywhere:** Keep coding while agents work in the background. Live status rolls up in the bottom **Agents** drawer (and your terminal tab title), with focus-aware notifications only when an agent needs input or finishes.
4. **Jump & return:** Press `<M-a> n` (`:WomniNextInput`) or `<M-a> d` (`:WomniNextDone`) from Normal or Terminal mode to jump straight to the next agent needing attention, then `<M-a> b` (`:WomniBack`) to snap back to your exact previous pane.
5. **Close Neovim fearlessly:** Sessions stay alive on the private `-L womni` tmux server and reconnect cleanly the next time you run `:Womni`.

## Features

- **Spaces & Git Worktrees:** Neovim tabpages with per-Space `:tcd`, async git branch/status badges (`branch ↑N ↓M *`), and grouped child git worktree Spaces (`:WomniWorktree`).
- **Persistent Private tmux Backend:** Sessions run on a dedicated `-L womni` tmux server — survive Neovim restarts without touching your personal tmux sessions.
- **Spaces & Agents Sidebar:** Default combined sidebar with repo-grouped **Spaces** at the top and a collapsible **Agents** triage drawer anchored at the bottom (`<Tab>` or the header link switches to the full-height **Agents** view). Swap-in-place pane switching (`open_mode = "reuse"`) protects open code buffers, with explicit vertical/horizontal splits (`v`/`s` or right-click) when you want them.
- **Fast Triage & Notifications:** `<M-a>` popup menu (Normal & Terminal mode), `:WomniNextInput` / `:WomniNextDone` / `:WomniBack`, `:WomniGoto` fuzzy jumper, live terminal tab/window title attention counts, and focus-aware notifications (`vim.notify` when focused, `OSC 9` + optional bell when unfocused) only on terminal-until-user-interaction transitions (`Needs you` when not actively viewed, and `Done`).
- **Native Terminal Ergonomics:** Mouse wheel and `PageUp`/`PageDown` scrolling via tmux copy-mode, `:WomniScrollback` scratch buffer, and a right-click pane context menu (Split / Zoom / Paste / Scrollback / Close + per-pane right-click passthrough toggle).
- **First-Class Agent Tracking:** Hooks and native tracking for **Codex**, **GitHub Copilot CLI** (`--session-id`, live `events.jsonl` tailing even with hooks disabled, `:WomniCopilotResume`, `$COPILOT_HOME`), **Claude Code** (`$CLAUDE_CONFIG_DIR/settings.json`), and **`agy`**, plus automatic promotion and tracking when launching an agent inside an ordinary `Shell` pane.

## Requirements

**Required**
- Neovim >= 0.11
- `tmux` >= 3.3
- `python3` (for the bundled `bin/womni-report` hook reporter)

**Optional**
- `git` (for Space branch/status badges and worktrees)
- A Nerd Font (for default icons; customizable via `providers.<name>.icon` and `icons`)
- Any agent CLIs you use (`codex`, `copilot`, `claude`, `agy`) — plain shells work out of the box

> **Outer tmux tip:** If you run Neovim inside an outer tmux session, add `set -g focus-events on` to your outer tmux config so unfocused notifications and `Done` clearing work reliably (`:checkhealth womni` checks this).

## Installation

Using [`lazy.nvim`](https://github.com/folke/lazy.nvim):

```lua
{
  "wom/womni",
  -- Optional: setup() is only needed to override defaults
  opts = {
    -- default_view = "agents",
    -- menu_key = "<M-a>",
  },
}
```

`plugin/womni.lua` auto-bootstraps quietly with defaults (it opens no windows and mutates no files on startup). Calling `require("womni").setup({ ... })` is only required when customizing options.

## Quick Start

1. Run `:Womni` to open the sidebar (shows a dismissible welcome popup on first open).
2. Run `:WomniSetupHooks` once to idempotently register `womni` hook entries alongside any existing hooks.
3. Run `:checkhealth womni` to verify `tmux`, `python3`, `focus-events`, installed CLIs, and hook registration.
4. Press `a` or `+` in the sidebar (or click `[+]`, or press `<M-a>`) to start an agent or shell.

When starting or resuming an agent, Womni checks that the provider's hooks are registered for the current plugin path and prompts to run `:WomniSetupHooks` if they are missing or point to a different install (such as switching between a GitHub install and a local checkout).

## Keybindings & Mouse

### Global

| Key | Mode | Action |
| --- | --- | --- |
| `<M-a>` | Normal, Terminal | Open the floating Womni popup menu (configurable via `menu_key`) |

### Sidebar

| Key | Action |
| --- | --- |
| `<CR>` | Open, focus, or toggle the selected item |
| `v` | Open session in a vertical split |
| `s` | Open session in a horizontal split |
| `<Tab>` | Toggle between combined **Spaces** and full-height **Agents** views |
| `c` | Toggle compact 4-column sidebar icon rail |
| `<Space>` / `za` | Fold or unfold the selected group |
| `a` / `+` | New session or Space |
| `N` | New Space |
| `g` | Fuzzy-jump to any Space or session |
| `m` | Open the Womni popup menu |
| `r` | Review detached background sessions |
| `R` | Rename the selected Space or session |
| `x` | Stop the selected session |
| `X` | Delete the selected Space |
| `f` | Forget a stopped session entry |
| `q` | Close the sidebar |

### Mouse & Panes

- **Sidebar:** Left-click a row to switch or open (click the top `◈ womni` bar to open the menu, click `«` to minify into a 4-column icon rail or `»` to expand, click an arrow or the bottom `Agents` header to fold, or click `[+]` to add). Right-click anywhere in the sidebar (Space, session, group, or blank area) for a context menu (including git worktree actions on Spaces).
- **Main panes:** Right-click opens the pane context menu (Rename, Split right/down, Zoom/Unzoom, Paste, Scrollback, `Send right-clicks to pane` per-buffer passthrough toggle, Close pane, Stop/Forget). Re-enable right-click interception anytime via `<M-a> P`.
- **Scrolling:** Mouse wheel and `PageUp`/`PageDown` (or `S-PageUp`/`S-PageDown`) scroll tmux history natively in-place. Press `Esc` or scroll back to the bottom to return to live input. `:WomniScrollback` opens full scrollback in a Neovim scratch buffer.

## Providers, Status & Safety

| Icon | Meaning |
| --- | --- |
| `!` | Needs you (waiting for input or permission) |
| `⠋` | Working |
| `✓` | Done (unread completion) |
| `○` | Idle |
| `◌` | Initial (started, awaiting first telemetry) |
| `?` | Unknown (detached or unverified state) |
| `■` | Stopped |

- **Codex:** Hook config at `~/.codex/hooks.json`.
- **Copilot:** Hook config at `$COPILOT_HOME/hooks/womni.json` (or `~/.copilot/hooks/womni.json`). Uses a deterministic `--session-id`, live `events.jsonl` tailing (works even with hooks disabled), and `:WomniCopilotResume` to browse and resume saved sessions.
- **Claude Code:** Hook config merged into `$CLAUDE_CONFIG_DIR/settings.json` (or `~/.claude/settings.json`), preserving existing settings and user hooks; resumes via `claude --resume <id>`.
- **`agy`:** Hook config at `~/.gemini/config/hooks.json` (under `"womni"`).
- **Shell:** Ordinary interactive shell; launching `codex`, `copilot`, `claude`, or `agy` inside it automatically promotes live status tracking and reverts on exit.

### Safety & Privacy

- Uses a dedicated private tmux socket (`-L womni`) and never touches your personal tmux server or sessions.
- Never modifies hook configs on startup — hooks are written only when you run `:WomniSetupHooks` or confirm the hook setup prompt, preserving existing user hook entries.
- `bin/womni-report` only records event names and minimal IDs/tool names — never prompt text or tool payloads.

## Configuration

```lua
require("womni").setup({
  default_view = "spaces",      -- "spaces" | "agents"
  open_mode = "reuse",          -- "reuse" | "vsplit"
  pane_right_click = true,      -- right-click main panes for split/zoom/close menu
  click_to_open = true,         -- left/right-click support in the sidebar
  sidebar_width = 36,
  compact_width = 4,            -- minified icon-rail width (`c` / `«` / `:WomniCompact`)
  menu_key = "<M-a>",           -- global chord in Normal & Terminal mode
  tmux_socket = "womni",        -- private tmux server socket name
  window_title = true,          -- update terminal tab/window title with attention counts
  worktree_dir = vim.fs.joinpath(vim.fn.stdpath("data"), "womni", "worktrees"),
  notifications = {
    enabled = true,
    when_focused = "notify",    -- "notify" | "off"
    when_unfocused = "osc9",    -- "osc9" | "off"
    bell = false,
  },
  auto_open_on_empty = false,   -- on empty `nvim`: audit, open sidebar, and show one-time welcome popup
})
```

### Custom launch commands

Set `providers.<name>.cmd` to use a wrapper or add fixed arguments. This works for `codex`, `copilot`, `claude`, `agy`, and `shell`. Use one Lua string for the executable and one for each argument.

For example, if you use mise to set up your environment, configure Womni to run `mise exec -- copilot`. The `--` marks the start of the command that mise will run. [mise exec documentation](https://mise.jdx.dev/cli/exec.html)

```lua
require("womni").setup({
  providers = {
    copilot = { cmd = { "mise", "exec", "--", "copilot" } },
  },
})
```

Add the `providers` table to your existing Womni setup options. With `lazy.nvim`, put it inside the plugin's `opts` table.

Start the provider as usual from the sidebar or with `:WomniStart <provider>`. Womni uses the configured command for launch and adds the provider's own resume arguments when reopening a saved agent session. For Copilot, Womni also uses the command to list saved sessions. For example, resuming a saved Copilot session runs `mise exec -- copilot --resume=<id>`. If you use a wrapper, make sure it passes those additional arguments through to the underlying CLI.

<details>
<summary>Advanced options (paths, polling, custom providers &amp; icons)</summary>

Defaults from `lua/womni/config.lua`:

```lua
require("womni").setup({
  poll_ms = 2000,
  tmux_bin = "tmux",
  state_dir = vim.fs.joinpath(vim.fn.stdpath("state"), "womni"),
  journal_dir = nil, -- defaults to <state_dir>/journal
  copilot_state_dir = vim.fs.joinpath(copilot_home, "session-state"), -- $COPILOT_HOME or ~/.copilot
  space_roots = nil, -- roots scanned by New Space directory picker (defaults to Space parents + common dev dirs)
  reporter_path = nil, -- defaults to bundled bin/womni-report
  hooks = {
    codex_path = vim.fs.joinpath(vim.env.HOME or "", ".codex", "hooks.json"),
    copilot_path = vim.fs.joinpath(copilot_home, "hooks", "womni.json"),
    claude_path = vim.fs.joinpath(claude_config_dir, "settings.json"), -- $CLAUDE_CONFIG_DIR or ~/.claude
    agy_path = vim.fs.joinpath(vim.env.HOME or "", ".gemini", "config", "hooks.json"),
  },
  providers = {
    codex = { cmd = { "codex" }, icon = "󰧑", label = "Codex" },
    copilot = { cmd = { "copilot" }, icon = "", label = "Copilot" },
    claude = { cmd = { "claude" }, icon = "󰚩", label = "Claude" },
    agy = { cmd = { "agy" }, icon = "󱚥", label = "agy" },
    shell = { cmd = nil, icon = "", label = "Shell" },
  },
  icons = {
    needs_you = "!",
    done = "✓",
    idle = "○",
    initial = "◌",
    unknown = "?",
    stopped = "■",
    warn = "⚠",
    expanded = "▾",
    collapsed = "▸",
    spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" },
  },
})
```

</details>

## Commands

All interactive commands are Terminal-mode-safe and can be mapped directly with `mode = { "n", "t" }` (no `<C-\><C-n>` wrapper needed).

| Command | Action |
| --- | --- |
| `:Womni` | Open or focus the global sidebar |
| `:WomniToggle` | Toggle the global sidebar open or closed |
| `:WomniStart <provider> [cwd]` | Start `codex`, `copilot`, `claude`, `agy`, or `shell` in the active Space |
| `:WomniToggleView` | Switch sidebar between combined **Spaces** and full-height **Agents** views |
| `:WomniCompact` | Toggle compact 4-column icon-rail sidebar |
| `:WomniMenu` | Open the floating popup menu (also `<M-a>`) |
| `:WomniNextInput` | Jump to the oldest `Needs you` agent across all Spaces |
| `:WomniNextDone` | Jump to the oldest unread `Done` agent across all Spaces |
| `:WomniBack` | Return to the pre-triage Space and exact pane |
| `:WomniScrollback` | Open the active tmux session's scrollback in a scratch buffer |
| `:WomniZoom` | Toggle zoom on the active pane in the current Space |
| `:WomniSplash` | Open the dismissible womni welcome popup |
| `:WomniCopilotResume` | Browse and resume a saved GitHub Copilot CLI session |
| `:WomniGoto` | Fuzzy-jump to any Space or session across all Spaces |
| `:WomniWorktree [branch]` | Create and open a git worktree as a child Space |
| `:WomniReview` | Audit and review detached background sessions (on-demand) |
| `:WomniSetupHooks` | Idempotently install/update hook entries |
| `:WomniSpace [name] [dir]` | Create or switch to a Space |
| `:WomniRenameSpace [name]` | Rename the active Space |
| `:WomniSpaceDir [dir]` | Change the active Space's directory |
| `:WomniDeleteSpace[!] [name]` | Delete a Space (stops its sessions after confirmation; `!` skips prompt) |
| `:WomniStop` | Stop the active session (retains saved entry) |
| `:WomniForget` | Forget a stopped session entry |
| `:WomniRename [label]` | Set a manual label on the active session |

## Tests

```sh
bash tests/run.sh
```
