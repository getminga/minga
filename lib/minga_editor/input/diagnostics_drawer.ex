defmodule MingaEditor.Input.DiagnosticsDrawer do
  @moduledoc "Claims list keys while the Diagnostics drawer has focus."

  @behaviour MingaEditor.Input.Handler

  alias Minga.{Editing, Keymap}
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input
  alias MingaEditor.Shell.Traditional.DiagnosticsDrawerWorkflow, as: Drawer
  alias MingaEditor.State

  @impl true
  @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) :: Input.Handler.result()
  def handle_key(state, cp, mods) do
    if FocusOwner.derive(state).surface == :diagnostics and not Input.key_sequence_pending?(state) do
      mode = Editing.binding_state(state)
      prefix = Drawer.awaited_key(state)
      state = if prefix, do: Drawer.await_key(state, nil), else: state
      state |> resolve(prefix, mode, {cp, mods}) |> dispatch(state, cp, mods, mode)
    else
      {:passthrough, state}
    end
  end

  @impl true
  @spec handle_paste(State.t(), String.t()) :: Input.Handler.result()
  def handle_paste(state, _text) do
    if FocusOwner.derive(state).surface == :diagnostics,
      do: {:handled, state},
      else: {:passthrough, state}
  end

  @spec resolve(
          State.t(),
          Keymap.Bindings.node_t() | nil,
          atom(),
          {non_neg_integer(), non_neg_integer()}
        ) :: {:prefix, Keymap.Bindings.node_t()} | {:command, atom()} | :not_found
  defp resolve(state, nil, mode, key) do
    binding_mode = if mode == :cua, do: :cua, else: :normal

    Keymap.resolve_scoped_key(:diagnostics, binding_mode, key,
      keymap_server: state.interaction.keymap_server
    )
  end

  defp resolve(_state, prefix, _mode, key), do: Keymap.Bindings.lookup(prefix, key)

  @spec dispatch(term(), State.t(), non_neg_integer(), non_neg_integer(), atom()) ::
          Input.Handler.result()
  defp dispatch({:prefix, node}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.await_key(state, node)}

  defp dispatch({:command, :diagnostics_next}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.move(state, :next)}

  defp dispatch({:command, :diagnostics_previous}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.move(state, :previous)}

  defp dispatch({:command, :diagnostics_visit}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.activate_selected(state)}

  defp dispatch({:command, :diagnostics_first_remedy}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.restart_server(state)}

  defp dispatch({:command, :diagnostics_act_menu}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.open_act_menu(state, :selected)}

  defp dispatch({:command, :diagnostics_close}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.close(state)}

  defp dispatch({:command, command}, state, _cp, _mods, _mode),
    do: {:handled, MingaEditor.Commands.execute(state, command)}

  defp dispatch(_unbound, state, ?:, 0, :normal), do: {:passthrough, state}

  defp dispatch(_unbound, state, _cp, _mods, mode) when mode not in [:normal, :cua],
    do: {:handled, state}

  defp dispatch(_unbound, state, cp, 0, _mode) when cp != ?\s, do: {:handled, state}
  defp dispatch(_unbound, state, _cp, _mods, _mode), do: {:passthrough, state}
end
