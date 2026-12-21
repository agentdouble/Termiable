---
name: mimpli
description: Organize Mimpli spaces and projects, open sessions or worktrees, and operate its terminals through the local CLI.
---

# Mimpli

Use the local CLI while Termiable is open. On Windows run `scripts/mimpli.ps1`
from this skill directory. On Linux and in WSL run `sh scripts/mimpli`. Termiable
terminals also provide the `mimpli` and `cta` commands directly. Outside a
Termiable terminal, pass `--dev` for Termiable Dev or `--prod` for Termiable.

1. Run `state` to discover exact UUIDs and active views.
2. Run `tools ACTION` for one action's accepted arguments.
3. Run `call ACTION '{"argument":"value"}'` and verify the result.

`state spaces`, `state projects [SPACE_UUID]`, `state sessions [PROJECT_UUID]`,
`state panes SESSION_UUID`, and `state kanban [PROJECT_UUID]` focus the output.
`state --full` includes the complete workspace layout. Actions accept the short
name or the `mimpli_` prefix.

`project_attach` attaches an existing folder. Provide `distribution` for a WSL
project and pass its Linux path. Choose `connection_id` for an existing SSH machine.
`session_create` with `isolated:true` creates a committed Git worktree.

Kanban tickets live in the JSON file reported by `kanban_file` (`state` and
`state kanban`). Use `kanban_list`, `kanban_create`, `kanban_update`, and
`kanban_delete` to manage tickets (`todo`, `in_progress`, `review`, `merge`, `done`).
Use `chatable_open` (or `cta [--split] [agy|claude|codex] [prompt...]`) to open
a multi-agent Chatable tab in the active session.

`terminal_send` sends text to a running pane (`submit:true` appends Return).
Read the terminal afterwards with `terminal_read` to verify execution.
`tab_move` arranges Terminal, Chatable, Chrome, File Explorer, and Git Diff tabs
within a session using `tab_id`, `target_tab_id`, and `position`. Browser content
tools are available in that agent's scoped browser MCP connection.
