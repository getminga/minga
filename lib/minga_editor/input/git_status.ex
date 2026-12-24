defmodule MingaEditor.Input.GitStatus do
  @moduledoc "Routes focused Git status keys to cached navigation or the shared status actions."
  @behaviour MingaEditor.Input.Handler

  alias Minga.Editing
  alias Minga.Keymap
  alias MingaEditor.Commands
  alias MingaEditor.GitStatus.CleanTree
  alias MingaEditor.GitStatus.Panel
  alias MingaEditor.GitStatus.TUIState
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input
  alias MingaEditor.Shell.Traditional.GitToastWorkflow
  alias MingaEditor.UI.Prompt.GitDiscardConfirm
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.State, as: EditorState

  @impl true
  @spec handle_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(%{workspace: %{keymap_scope: :git_status}} = state, cp, mods) do
    if Input.key_sequence_pending?(state) do
      {:passthrough, state}
    else
      tui = tui_state(state)
      key = {cp, mods}
      apply_binding(state, tui, resolve_binding(state, tui.pending_prefix, key))
    end
  end

  def handle_key(state, _cp, _mods), do: {:passthrough, state}

  @spec resolve_binding(EditorState.t(), Keymap.Bindings.node_t() | nil, {integer(), integer()}) ::
          {:prefix, Keymap.Bindings.node_t()} | {:command, atom()} | :not_found
  defp resolve_binding(state, nil, key) do
    Keymap.resolve_scoped_key(:git_status, Editing.binding_state(state), key,
      keymap_server: state.interaction.keymap_server,
      command_registry: state.interaction.command_registry
    )
  end

  defp resolve_binding(state, prefix, key) do
    case Keymap.Bindings.lookup(prefix, key) do
      :not_found -> resolve_binding(state, nil, key)
      matched -> matched
    end
  end

  @spec apply_binding(
          EditorState.t(),
          TUIState.t(),
          {:prefix, Keymap.Bindings.node_t()} | {:command, atom()} | :not_found
        ) :: MingaEditor.Input.Handler.result()
  defp apply_binding(state, tui, {:prefix, node}) do
    {:handled, SidebarWorkflow.replace_git_status_tui(state, TUIState.set_prefix(tui, node))}
  end

  defp apply_binding(state, tui, binding) do
    state =
      if tui.pending_prefix do
        SidebarWorkflow.replace_git_status_tui(state, TUIState.set_prefix(tui, nil))
      else
        state
      end

    case binding do
      {:command, command} -> {:handled, execute(state, command)}
      :not_found -> {:passthrough, state}
    end
  end

  @spec execute(EditorState.t(), atom()) :: EditorState.t()
  defp execute(state, command)
       when command in [:git_status_next, :move_down, :git_status_prev, :move_up] do
    case SidebarWorkflow.clean_tree_facts(state) do
      nil ->
        navigate(state, row_motion(command))

      facts ->
        tui = tui_state(state)
        from = CleanTree.selected_index(facts, tui.cursor_index)
        count = length(CleanTree.commands(facts))

        SidebarWorkflow.replace_git_status_tui(
          state,
          TUIState.move_within(tui, from, step_delta(command), count)
        )
    end
  end

  # ↩ opens the selected file, or on a clean tree runs the selected next step; `o` only ever opens a file.
  defp execute(state, :git_status_activate) do
    case SidebarWorkflow.clean_tree_facts(state) do
      nil ->
        file_action(state, :git_status_open_file)

      facts ->
        Commands.GitStatus.run_step(
          state,
          CleanTree.command_at(facts, tui_state(state).cursor_index)
        )
    end
  end

  defp execute(state, :git_status_next_section), do: navigate(state, &TUIState.next_section/2)
  defp execute(state, :git_status_prev_section), do: navigate(state, &TUIState.prev_section/2)

  defp execute(state, :git_status_toggle_section),
    do: navigate(state, &TUIState.toggle_current_section/2)

  defp execute(state, :git_status_close), do: SidebarWorkflow.close_git_status(state)

  defp execute(state, :git_status_stage_all),
    do: Commands.GitStatus.panel_action(state, :git_stage_all)

  defp execute(state, :git_status_unstage_all),
    do: Commands.GitStatus.panel_action(state, :git_unstage_all)

  defp execute(state, command)
       when command in [
              :git_status_push,
              :git_status_pull,
              :git_status_fetch,
              :git_log,
              :git_blame_line,
              :open_config
            ],
       do: Commands.GitStatus.run_step(state, command)

  defp execute(state, :git_status_retry), do: GitToastWorkflow.retry_current(state)
  defp execute(state, :git_commit_open), do: Commands.execute(state, :git_commit_open)

  defp execute(state, :git_generate_commit_message),
    do: Commands.execute(state, :git_generate_commit_message)

  defp execute(state, command)
       when command in [
              :project_find_file,
              :command_palette,
              :new_buffer,
              :project_new,
              :toggle_file_tree,
              :task_review
            ],
       do: Commands.execute(state, command)

  defp execute(state, operation), do: file_action(state, operation)

  @spec file_action(EditorState.t(), atom()) :: EditorState.t()
  defp file_action(state, operation) do
    case SidebarWorkflow.git_status_panel(state) do
      %Panel{id: panel_id, entries: entries, git_root: root} when is_binary(root) ->
        case TUIState.selected_file(tui_state(state), entries) do
          nil -> state
          entry -> perform_file_action(state, operation, panel_id, entry)
        end

      _missing ->
        state
    end
  end

  @spec row_motion(atom()) :: (TUIState.t(), list() -> TUIState.t())
  defp row_motion(command) when command in [:git_status_next, :move_down], do: &TUIState.next/2
  defp row_motion(_previous), do: fn tui, _entries -> TUIState.prev(tui) end

  @spec step_delta(atom()) :: -1 | 1
  defp step_delta(command) when command in [:git_status_next, :move_down], do: 1
  defp step_delta(_previous), do: -1

  @spec perform_file_action(EditorState.t(), atom(), Panel.id(), Minga.Git.StatusEntry.t()) ::
          EditorState.t()
  defp perform_file_action(state, :git_status_open_file, panel_id, entry) do
    GuiActionHandler.dispatch(state, {:git_open_file, panel_id, entry.path, Panel.section(entry)})
  end

  defp perform_file_action(state, :git_status_open_diff, panel_id, entry) do
    GuiActionHandler.dispatch(state, {:git_open_diff, panel_id, entry.path, Panel.section(entry)})
  end

  defp perform_file_action(state, :git_status_stage, panel_id, %{staged: staged?} = entry) do
    action = if staged?, do: :git_unstage_file, else: :git_stage_file
    GuiActionHandler.dispatch(state, {action, panel_id, entry.path, Panel.section(entry)})
  end

  defp perform_file_action(state, :git_status_unstage, panel_id, entry) do
    GuiActionHandler.dispatch(
      state,
      {:git_unstage_file, panel_id, entry.path, Panel.section(entry)}
    )
  end

  defp perform_file_action(state, :git_status_discard, panel_id, %{staged: false} = entry) do
    GitDiscardConfirm.open(state, panel_id, entry.path, Panel.section(entry))
  end

  defp perform_file_action(state, _operation, _panel_id, _entry), do: state

  @spec navigate(EditorState.t(), (TUIState.t(), [Minga.Git.StatusEntry.t()] -> TUIState.t())) ::
          EditorState.t()
  defp navigate(state, move) do
    case SidebarWorkflow.git_status_panel(state) do
      %{entries: entries} ->
        next = state |> tui_state() |> move.(entries) |> TUIState.clamp_cursor(entries)
        SidebarWorkflow.replace_git_status_tui(state, next)

      nil ->
        state
    end
  end

  @spec tui_state(EditorState.t()) :: TUIState.t()
  defp tui_state(state), do: SidebarWorkflow.git_status_tui_state(state) || TUIState.new()
end
