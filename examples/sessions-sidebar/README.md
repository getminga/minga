# Project Sessions sidebar

Load [config.exs](config.exs) in a trusted Minga profile. It registers Project Sessions and selects it for the Sessions slot. Open it with `SPC a l`, `SPC a a`, `/sessions`, or the sidebar picker. Click a project or press Enter on it to collapse or expand it. Move with `j` and `k`, use `p` for an inline preview, and press Enter or click a saved conversation from the current project to reopen it.

When you open a task notification, the sidebar reveals the exact task and selects its row. A **Review** link opens Minga's approval review for the request displayed on that row. Browsing a different project's saved rows keeps your active conversation in place. Use `r` to refresh and `q` or Escape to close.

To wrap a single action on either implementation, use `advise :around, {:sidebar, "sessions", "view_diff"}, callback`. The callback receives the default operation, the editor state, and action context. Remove the slot selection and reload your config to go back to the built-in sidebar.
