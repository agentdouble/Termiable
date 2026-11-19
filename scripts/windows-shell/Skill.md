---
name: mimpli
description: Organize Mimpli spaces and projects, open sessions or worktrees, and operate its terminals through the local CLI.
---

# Mimpli

Use the local CLI while Mimpli is open. On Windows run `scripts/mimpli.ps1`
from this skill directory. In WSL run `sh scripts/mimpli`. Mimpli terminals
also provide the `mimpli` command.

1. Run `state` to discover exact IDs.
2. Run `tools ACTION` for one action's accepted arguments.
3. Run `call ACTION '{"argument":"value"}'` and verify the result.

`state spaces`, `state projects [SPACE_ID]`, `state sessions [PROJECT_ID]`,
and `state panes SESSION_ID` focus the output. `state --full` includes the
workspace layout. Actions accept the short name or the `mimpli_` prefix.
`project_attach` attaches an existing folder. Provide `distribution` for a WSL
project and pass its Linux path. Choose `connection_id` for an existing SSH machine.

`session_create` with `isolated:true` creates a committed Git worktree.
`terminal_send` sends text to a running pane. `submit:true` appends Return.
Read the terminal afterwards to verify the outcome.
`tab_move` arranges tabs within a session using `tab_id`, `target_tab_id`
and `position`. Browser content tools are available in that agent's scoped
browser connection. Use the user's authorized scope for terminal and browser actions.
