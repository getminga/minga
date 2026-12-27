defmodule MingaEditor.Input.ExtensionsDrawer do
  @moduledoc """
  Claims navigation and action keys while the Extensions bottom drawer has the keyboard.

  Keys resolve through the `:extensions` keymap scope (`Minga.Keymap.Scope.Extensions`), including the two-key `g.` Act Menu binding. `SPC` (the leader), `:` (the command line), and modified chords pass through; any other unbound single key is swallowed so typing never edits the buffer above the drawer.
  """

  @behaviour MingaEditor.Input.Handler

  alias Minga.{Editing, Keymap}
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input
  alias MingaEditor.Shell.Traditional.ExtensionsDrawerWorkflow, as: Drawer
  alias MingaEditor.State

  @ctrl 0x02

  @impl true
  @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) :: Input.Handler.result()
  def handle_key(state, cp, mods) do
    if Drawer.focused?(state) and FocusOwner.derive(state).surface == :install_output and
         not Input.key_sequence_pending?(state) do
      mode = Editing.binding_state(state)
      prefix = Drawer.awaited_key(state)
      state = if prefix, do: Drawer.await_key(state, nil), else: state
      route(state, prefix, cp, mods, mode)
    else
      {:passthrough, state}
    end
  end

  @impl true
  @spec handle_paste(State.t(), String.t()) :: Input.Handler.result()
  def handle_paste(state, _text) do
    if Drawer.focused?(state) and FocusOwner.derive(state).surface == :install_output,
      do: {:handled, state},
      else: {:passthrough, state}
  end

  @spec route(
          State.t(),
          Keymap.Bindings.node_t() | nil,
          non_neg_integer(),
          non_neg_integer(),
          atom()
        ) :: Input.Handler.result()
  defp route(state, nil, cp, @ctrl, _mode) when cp in [?j, ?n],
    do: {:handled, Drawer.move(state, :next)}

  defp route(state, nil, cp, @ctrl, _mode) when cp in [?k, ?p],
    do: {:handled, Drawer.move(state, :previous)}

  defp route(state, prefix, cp, mods, mode),
    do: state |> resolve(prefix, mode, {cp, mods}) |> dispatch(state, cp, mods, mode)

  @spec resolve(
          State.t(),
          Keymap.Bindings.node_t() | nil,
          atom(),
          {non_neg_integer(), non_neg_integer()}
        ) :: {:prefix, Keymap.Bindings.node_t()} | {:command, atom()} | :not_found
  defp resolve(state, nil, mode, key) do
    binding_mode = if mode == :cua, do: :cua, else: :normal

    Keymap.resolve_scoped_key(:extensions, binding_mode, key,
      keymap_server: state.interaction.keymap_server
    )
  end

  defp resolve(_state, prefix, _mode, key), do: Keymap.Bindings.lookup(prefix, key)

  @spec dispatch(term(), State.t(), non_neg_integer(), non_neg_integer(), atom()) ::
          Input.Handler.result()
  defp dispatch({:prefix, node}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.await_key(state, node)}

  defp dispatch({:command, :extensions_next}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.move(state, :next)}

  defp dispatch({:command, :extensions_previous}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.move(state, :previous)}

  defp dispatch({:command, :extensions_activate}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.activate(state)}

  defp dispatch({:command, :extensions_output}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.open_output(state)}

  defp dispatch({:command, :extensions_retry}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.retry(state)}

  defp dispatch({:command, :extensions_update}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.update_extension(state)}

  defp dispatch({:command, :extensions_config}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.open_config(state)}

  defp dispatch({:command, :extensions_filter_all}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.set_filter(state, :all)}

  defp dispatch({:command, :extensions_filter_installing}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.set_filter(state, :installing)}

  defp dispatch({:command, :extensions_filter_failed}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.set_filter(state, :failed)}

  defp dispatch({:command, :extensions_cycle_filter}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.cycle_filter(state)}

  defp dispatch({:command, :extensions_act_menu}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.open_act_menu(state, :selected)}

  defp dispatch({:command, :extensions_close}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.close(state)}

  defp dispatch({:command, command}, state, _cp, _mods, _mode),
    do: {:handled, MingaEditor.Commands.execute(state, command)}

  defp dispatch(_unbound, state, ?:, 0, :normal), do: {:passthrough, state}

  defp dispatch(_unbound, state, _cp, _mods, mode) when mode not in [:normal, :cua],
    do: {:handled, state}

  defp dispatch(_unbound, state, cp, 0, _mode) when cp != ?\s, do: {:handled, state}
  defp dispatch(_unbound, state, _cp, _mods, _mode), do: {:passthrough, state}
end
