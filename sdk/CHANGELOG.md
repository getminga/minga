# Changelog

All notable changes to `minga_sdk` are documented here. The SDK is versioned separately from Minga; see the compatibility table for which Minga builds each release supports.

## Compatibility

| minga_sdk | Minga |
|-----------|-------|
| 0.3.0 | First rolling Minga build with [focused extension shortcuts](https://github.com/getminga/minga/issues/6460) |
| 0.2.2 | First rolling Minga build after [#6415](https://github.com/getminga/minga/pull/6415), which adds session-scoped access to installed Help for registered providers |
| 0.2.1 | First rolling Minga build after [#5357](https://github.com/getminga/minga/pull/5357), which adds provider model lists and conversation forking |
| 0.2.0 | First rolling Minga build after [#5353](https://github.com/getminga/minga/pull/5353), which adds extension agent providers |
| 0.1.2 | First rolling Minga build after [#3819](https://github.com/getminga/minga/pull/3819), which adds the source-owned picker, prompt, and Git workflow APIs |
| 0.1.1 | Minga builds with the extension notice API and optional extension support (#3764) |
| 0.1.0 | `main` from getminga/minga#3756 (model routes with setup rows and plan usage) onward; the first rolling build after that merge and later |

## 0.3.0

- Declare a focused sidebar's Normal keys with `keybind {{:sidebar, id}, :normal}, key, command, description, sidebar_action: action`. The displayed action must be enabled. The same bindings appear in which-key and key help and respect user overrides.
- Focused ordinary and semantic panels use `{:panel, id}` and `{:semantic_panel, id}` respectively, with `panel_action: action`. Each invokes only the enabled plain action on that panel's displayed offer.
- The new host no longer forwards raw sidebar `"key"` actions. Migrate raw close and refresh handlers to scoped bindings before updating. Close is a host action; use `notify_on_close?: true` for cleanup after the sidebar hides.
- An actionable sidebar from an extension with no SDK requirement or one that still accepts 0.2.2 needs a scoped binding for its own ID or `pointer_only?: true`. Minga reports both remedies if the extension fails to load.

## 0.2.2

- Registered agent providers can offer installed Minga Help through their own transport. Use `MingaAgent.Provider.Help.list_for_session/2` with the startup `:subscriber` and private `:help_binding` to list the permitted lookup. Call `MingaAgent.Provider.Help.call_for_session/5` from a transport worker with the active Minga request ID. Minga applies the conversation's tool and approval policy.

## 0.2.1

- Agent providers can list their models. Call `Minga.Extension.Providers.report_models/3` with the reporter from `register/2`, and `/model` shows one row per model. Each entry has an `:id`, a `:name`, and an optional `:description`. Reporting `[]` goes back to a single row for the provider. An invalid list returns `{:error, :invalid_models}`.
- Choosing one of those models passes its id to the provider as the `:model` start option, or calls `set_model/2` with it when the provider is already running.
- `MingaAgent.Provider` adds the optional `fork_session/1` callback. Minga calls it when the user branches a conversation, so the provider can fork its remote state. The callback does not say where the branch starts, so Minga allows branching an external provider only from its latest answer.
- Minga passes the conversation's `:session_id` in the provider start options, so a provider can resume its own state when a conversation is reopened. Read it at every start: Minga restarts a running provider with the new id when the user starts a new conversation with `/new`.

## 0.2.0

This release removes API that 0.1.x declared (the `:ghost_cursor_removed` topic and the picker's `shortcut_action/3` callback). Check the entries below before upgrading.

- Extensions can add their own agent providers. Implement the `MingaAgent.Provider` behaviour, register it from `init/1` with `Minga.Extension.Providers.register/2`, and report readiness with `report_status/3`. The SDK adds the `MingaAgent.Event`, `MingaAgent.TurnUsage`, `MingaAgent.WorkingFolder`, `MingaAgent.Provider.Reporter`, and `MingaAgent.Provider.Status` types and stubs that providers use.
- `MingaEditor.Extension.GitStatus.register/1` accepts the editor's sidebar table. `register/0` still works.
- The `:ghost_cursor_removed` topic is retired. Minga now owns its live edit cursor; use `:buffer_changed` and `:agent_session_stopped` to observe edits and task lifecycle.
- `MingaEditor.Extension.Picker.Source` drops the `shortcut_action/3` callback and its `shortcut` type. Minga no longer binds ⌃D in pickers and no longer calls `shortcut_action/3`; a source that handled delete there must return it from `actions/2`, which the picker's act menu (⌃.) lists. A source that still declares `@impl true` on `shortcut_action/3` fails to compile with `--warnings-as-errors`, so remove the callback.
- `Minga.Language.register/3` is available as a compile-time stub, so grammar-owning extensions compile against `minga_sdk` with `--warnings-as-errors`. `Minga.Language.TreeSitter` exposes the `register_opt` type.

## 0.1.2

- Open pickers and prompts from extension commands with captured arguments and source-owned callbacks. The editor handles presentation, pagination, dismissal, and unload.
- Use `Minga.Git` for explicit repository operations and versioned tracked-buffer snapshots. Index reads distinguish a missing entry from an empty file or a read failure. Stage one selected change without staging unrelated changes.
- Use `MingaEditor.Extension.GitStatus` and `GitDiff` to present Git workflows in the host. Use `RepositoryJob` for work that must run outside the editor process.
- Resolve conflicts and save or replace buffer text at a specific version.
- `MingaAgent.InferenceRoute.error_kind` adds `:usage_limit_reached` for a request the plan's usage limit refused. Minga does not retry it and offers a model switch. A `:rate_limited` failure while the route reports a `:rejected` plan window reads the same way.
- `MingaAgent.InferenceRoute.Status.plan_usage` is `:unreported` until the route's first usage report, then the reported windows or nil. `/model` shows a ready subscription route's plan usage as being checked until that first report, so a route should report an empty list when its usage check finds no data or fails.
- `MingaEditor.Extension.Picker.Item.two_line` is accepted for compatibility and no longer changes the row layout. Frontends choose it.

## 0.1.1

### Added

- `MingaEditor.Extension.EditorAPI.notice/2` shows a transient editor notice from an extension command.
- `Minga.Config.get_extension_option/2` lets standalone extensions compile against the public extension option reader.

### Fixed

- The compiler no longer infers that runtime editor calls cannot return from the SDK's compile-time guards.

## 0.1.0

First release published to Hex.

### Added

- `Minga.Extension.ModelRoutes` and the `MingaAgent.InferenceRoute` behaviour, with its Minga-owned request, response, event, and status values, so extensions can add model routes that run inside Minga's agent turn.
- Subscription route support: `Minga.Extension.ModelRoutes.report_usage/3` with `MingaAgent.InferenceRoute.PlanWindow` values for plan usage (`Status.plan_usage`), an optional `setup_action` (`MingaAgent.InferenceRoute.SetupAction`) that shows a setup row in `/model`, and an optional `short_name` on the route spec for sentences such as "Claude plan limit reached."
- `MingaEditor.Extension.EditorAPI.active_buffer/1`, matching the editor.
- `Minga.Extension.AgentAPI.list_sessions/1` and `session_info/2` accept the same options as the editor.

### Changed

- The SDK compiles no modules when it is built inside a running Minga editor, so a Hex extension installed by the editor can never replace real editor modules with stubs.
- Declare the dependency as `{:minga_sdk, "~> 0.1", only: [:dev, :test], runtime: false}`.
- Requires Elixir 1.18 or later.

### Removed

- The `set_status/2` stub on `MingaEditor.Extension.EditorAPI`. The editor never provided it, so extensions that called it failed at runtime.
