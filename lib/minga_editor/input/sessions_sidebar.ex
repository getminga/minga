defmodule MingaEditor.Input.SessionsSidebar do
  @moduledoc """
  Routes keys to the left Sessions sidebar while it holds keyboard focus.

  Keys resolve through the `:sessions_sidebar` keymap scope (`Minga.Keymap.Scope.SessionsSidebar`). `SPC` yields to the global leader in Vim Normal mode so `SPC a l` toggles cleanly; unbound bare letters are dropped so they never edit the file behind the sidebar.
  """

  @behaviour MingaEditor.Input.Handler

  alias Minga.Editing
  alias Minga.Keymap
  alias MingaEditor.Extension.Sidebar.Dispatch
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.State, as: EditorState

  @passthrough_keys [?\s]
  @mod_shift 0x01

  @impl true
  @spec handle_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          Input.Handler.result()
  def handle_key(%EditorState{} = state, cp, mods) do
    if SessionsSidebarWorkflow.focused?(state) do
      cleared = MingaEditor.Extension.Sidebar.clear_file_tree_focus_if_superseded(state)

      if SessionsSidebarWorkflow.focused?(cleared) do
        dispatch_key(cleared, cp, mods)
      else
        {:passthrough, cleared}
      end
    else
      {:passthrough, state}
    end
  end

  @spec dispatch_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          Input.Handler.result()
  defp dispatch_key(state, cp, mods) do
    cond do
      SessionsSidebarWorkflow.filter_open?(state) ->
        handle_filter_key(state, cp, mods)

      not Input.key_sequence_pending?(state) and
          Editing.binding_state(state) in [:normal, :cua] ->
        prefix = SessionsSidebarWorkflow.awaited_key(state)
        state = if prefix, do: SessionsSidebarWorkflow.await_key(state, nil), else: state
        state |> resolve(prefix, {cp, mods}) |> apply_binding(state, cp, mods)

      true ->
        {:passthrough, state}
    end
  end

  @arrow_up 57_352
  @arrow_down 57_353
  @arrow_up_mac 0xF700
  @arrow_down_mac 0xF701

  @spec handle_filter_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          Input.Handler.result()
  defp handle_filter_key(state, 27, 0),
    do: {:handled, filter_action(state, "clear_filter", &SessionsSidebarWorkflow.clear_filter/1)}

  defp handle_filter_key(state, 13, 0),
    do:
      {:handled, filter_action(state, "finish_filter", &SessionsSidebarWorkflow.finish_filter/1)}

  defp handle_filter_key(state, cp, 0) when cp in [@arrow_down, @arrow_down_mac, 10, 14],
    do:
      {:handled,
       filter_action(state, "select_next", &SessionsSidebarWorkflow.move_while_filtering(&1, 1))}

  defp handle_filter_key(state, cp, 0) when cp in [@arrow_up, @arrow_up_mac, 11, 16],
    do:
      {:handled,
       filter_action(state, "select_prev", &SessionsSidebarWorkflow.move_while_filtering(&1, -1))}

  defp handle_filter_key(state, cp, mods) when cp in [?j, ?n] do
    if mods == Input.mod_ctrl(),
      do:
        {:handled,
         filter_action(state, "select_next", &SessionsSidebarWorkflow.move_while_filtering(&1, 1))},
      else: handle_printable_filter_key(state, cp, mods)
  end

  defp handle_filter_key(state, cp, mods) when cp in [?k, ?p] do
    if mods == Input.mod_ctrl(),
      do:
        {:handled,
         filter_action(
           state,
           "select_prev",
           &SessionsSidebarWorkflow.move_while_filtering(&1, -1)
         )},
      else: handle_printable_filter_key(state, cp, mods)
  end

  defp handle_filter_key(state, cp, 0) when cp in [127, 8],
    do:
      {:handled,
       filter_action(state, "backspace_filter", &SessionsSidebarWorkflow.backspace_filter/1)}

  defp handle_filter_key(state, 21, 0),
    do:
      {:handled,
       filter_action(state, "clear_filter_query", &SessionsSidebarWorkflow.clear_filter_query/1)}

  defp handle_filter_key(state, 23, 0),
    do:
      {:handled,
       filter_action(state, "delete_filter_word", &SessionsSidebarWorkflow.delete_filter_word/1)}

  defp handle_filter_key(state, ?w, mods) do
    if mods == Input.mod_ctrl(),
      do:
        {:handled,
         filter_action(state, "delete_filter_word", &SessionsSidebarWorkflow.delete_filter_word/1)},
      else: handle_printable_filter_key(state, ?w, mods)
  end

  defp handle_filter_key(state, ?., mods) do
    if mods == Input.mod_ctrl(),
      do:
        {:handled,
         filter_action(state, "act_menu", &SessionsSidebarWorkflow.open_act_menu(&1, :selected))},
      else: handle_printable_filter_key(state, ?., mods)
  end

  defp handle_filter_key(state, ?u, mods) do
    if mods == Input.mod_ctrl(),
      do:
        {:handled,
         filter_action(state, "clear_filter_query", &SessionsSidebarWorkflow.clear_filter_query/1)},
      else: handle_printable_filter_key(state, ?u, mods)
  end

  defp handle_filter_key(state, cp, mods), do: handle_printable_filter_key(state, cp, mods)

  @spec handle_printable_filter_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          Input.Handler.result()
  defp handle_printable_filter_key(state, cp, mods) do
    non_shift_mods = Bitwise.band(mods, Bitwise.bnot(@mod_shift))

    if cp >= 32 and cp != 127 and non_shift_mods == 0 do
      {:handled,
       filter_action(
         state,
         "insert_filter",
         &SessionsSidebarWorkflow.append_filter_char(&1, <<cp::utf8>>)
       )}
    else
      {:handled, state}
    end
  end

  @spec filter_action(EditorState.t(), String.t(), (EditorState.t() -> EditorState.t())) ::
          EditorState.t()
  defp filter_action(state, action, execute),
    do: Dispatch.run(state, "sessions", action, %{origin: :keyboard}, execute)

  @impl true
  @spec handle_paste(EditorState.t(), String.t()) :: Input.Handler.result()
  def handle_paste(state, _text) do
    if not Editing.minibuffer_mode?(state) and
         FocusOwner.derive(state).surface == :sessions_sidebar,
       do: {:handled, state},
       else: {:passthrough, state}
  end

  @spec resolve(
          EditorState.t(),
          Keymap.Bindings.node_t() | nil,
          {non_neg_integer(), non_neg_integer()}
        ) ::
          {:prefix, Keymap.Bindings.node_t()} | {:command, atom()} | :not_found
  defp resolve(state, nil, key) do
    Keymap.resolve_scoped_key(:sessions_sidebar, Editing.binding_state(state), key,
      keymap_server: state.interaction.keymap_server
    )
  end

  defp resolve(_state, prefix, key), do: Keymap.Bindings.lookup(prefix, key)

  @spec apply_binding(term(), EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          Input.Handler.result()
  defp apply_binding({:command, command}, state, _cp, _mods),
    do: {:handled, execute(state, command)}

  defp apply_binding({:prefix, node}, state, _cp, _mods),
    do: {:handled, SessionsSidebarWorkflow.await_key(state, node)}

  defp apply_binding(_unbound, state, ?:, 0) do
    if Editing.binding_state(state) == :normal, do: {:passthrough, state}, else: {:handled, state}
  end

  defp apply_binding(_unbound, state, cp, 0) when cp not in @passthrough_keys,
    do: {:handled, state}

  defp apply_binding(_unbound, state, _cp, _mods), do: {:passthrough, state}

  @spec execute(EditorState.t(), atom()) :: EditorState.t()
  defp execute(state, command) do
    case Atom.to_string(command) do
      "sessions_" <> _rest -> SessionsSidebarWorkflow.run(state, command)
      _other -> MingaEditor.Commands.execute(state, command)
    end
  end
end
