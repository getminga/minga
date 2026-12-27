defmodule MingaEditor.Input.OutputDrawer do
  @moduledoc "Routes list keys while output owns the keyboard; global chords and the leader pass through."

  @behaviour MingaEditor.Input.Handler

  alias Minga.{Editing, Keymap}
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input
  alias MingaEditor.Input.CUA.TUISpaceLeader
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow, as: Drawer
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State

  @impl true
  @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) :: Input.Handler.result()
  def handle_key(state, cp, mods) do
    if focused?(state) and not Input.key_sequence_pending?(state) do
      dispatch_with_space_leader(state, cp, mods, Editing.binding_state(state))
    else
      {:passthrough, state}
    end
  end

  @impl true
  @spec handle_paste(State.t(), String.t()) :: Input.Handler.result()
  def handle_paste(state, _text) do
    if focused?(state),
      do: {:handled, state},
      else: {:passthrough, state}
  end

  @spec focused?(State.t()) :: boolean()
  defp focused?(%State{shell_runtime: %{state: %ShellState{drawers: drawers}}} = state),
    do: Drawers.focused?(drawers, :output) and FocusOwner.derive(state).surface == :output

  defp focused?(%State{}), do: false

  @spec dispatch_with_space_leader(State.t(), non_neg_integer(), non_neg_integer(), atom()) ::
          Input.Handler.result()
  defp dispatch_with_space_leader(state, cp, mods, :cua) do
    if (cp == ?\s and mods == 0) or TUISpaceLeader.pending?(state) do
      case TUISpaceLeader.handle_key(state, cp, mods) do
        {:handled, _state} = handled -> handled
        {:passthrough, next} when cp == ?\s and mods == 0 -> {:handled, next}
        {:passthrough, next} -> route(next, cp, mods, :cua)
      end
    else
      route(state, cp, mods, :cua)
    end
  end

  defp dispatch_with_space_leader(state, cp, mods, mode), do: route(state, cp, mods, mode)

  @spec route(State.t(), non_neg_integer(), non_neg_integer(), atom()) :: Input.Handler.result()
  defp route(state, cp, mods, mode) do
    prefix = Drawer.awaited_key(state)
    state = if prefix, do: Drawer.await_key(state, nil), else: state
    state |> resolve(prefix, mode, {cp, mods}) |> dispatch(state, cp, mods, mode)
  end

  @spec resolve(
          State.t(),
          Keymap.Bindings.node_t() | nil,
          atom(),
          {non_neg_integer(), non_neg_integer()}
        ) :: {:prefix, Keymap.Bindings.node_t()} | {:command, atom()} | :not_found
  defp resolve(state, nil, mode, key) do
    binding_mode = if mode == :cua, do: :cua, else: :normal

    Keymap.resolve_scoped_key(:output, binding_mode, key,
      keymap_server: state.interaction.keymap_server
    )
  end

  defp resolve(_state, prefix, _mode, key), do: Keymap.Bindings.lookup(prefix, key)

  @spec dispatch(term(), State.t(), non_neg_integer(), non_neg_integer(), atom()) ::
          Input.Handler.result()
  defp dispatch({:prefix, node}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.await_key(state, node)}

  defp dispatch({:command, :output_close}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.key(state, :close)}

  defp dispatch({:command, :output_next}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.key(state, {:move, :next})}

  defp dispatch({:command, :output_previous}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.key(state, {:move, :previous})}

  defp dispatch({:command, :output_visit}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.key(state, :visit)}

  defp dispatch({:command, :output_latest}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.key(state, :latest)}

  defp dispatch({:command, :output_hold}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.key(state, :hold)}

  defp dispatch({:command, :output_reset_filters}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.key(state, :reset_filters)}

  defp dispatch({:command, :output_grow}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.key(state, {:resize_by, 5})}

  defp dispatch({:command, :output_shrink}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.key(state, {:resize_by, -5})}

  defp dispatch({:command, :output_query}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.key(state, :open_query)}

  defp dispatch({:command, :output_levels}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.key(state, :open_levels)}

  defp dispatch({:command, :output_subsystems}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.key(state, :open_subsystems)}

  defp dispatch({:command, :output_act_menu}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.key(state, :act_menu)}

  defp dispatch({:command, command}, state, _cp, _mods, _mode),
    do: {:handled, MingaEditor.Commands.execute(state, command)}

  defp dispatch(_unbound, state, ?:, 0, :normal), do: {:passthrough, state}
  defp dispatch(_unbound, state, ?\s, 0, :normal), do: {:passthrough, state}
  defp dispatch(_unbound, state, _cp, 0, _mode), do: {:handled, state}
  defp dispatch(_unbound, state, _cp, _mods, _mode), do: {:passthrough, state}
end
