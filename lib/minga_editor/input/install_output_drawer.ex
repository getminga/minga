defmodule MingaEditor.Input.InstallOutputDrawer do
  @moduledoc """
  Claims reading keys while the Show output drawer has the keyboard.

  Keys resolve through the `:install_output` keymap scope (`Minga.Keymap.Scope.InstallOutput`). `SPC` (the leader), `:` (the command line) and chords pass through; any other single key the drawer does not bind is dropped, so a letter meant for the drawer never edits the file above it.
  """

  @behaviour MingaEditor.Input.Handler

  alias Minga.{Editing, Keymap}
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input
  alias MingaEditor.Shell.Traditional.InstallOutputDrawerWorkflow, as: Drawer
  alias MingaEditor.State

  @impl true
  @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) :: Input.Handler.result()
  def handle_key(state, cp, mods) do
    # The cheap check first: with the drawer closed, a key costs nothing more here.
    if Drawer.focused?(state) and FocusOwner.derive(state).surface == :install_output and
         not Input.key_sequence_pending?(state) do
      mode = Editing.binding_state(state)
      binding_mode = if mode == :cua, do: :cua, else: :normal

      :install_output
      |> Keymap.resolve_scoped_key(binding_mode, {cp, mods},
        keymap_server: state.interaction.keymap_server
      )
      |> dispatch(state, cp, mods, mode)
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

  @spec dispatch(term(), State.t(), non_neg_integer(), non_neg_integer(), atom()) ::
          Input.Handler.result()
  defp dispatch({:command, :install_output_down}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.move(state, :next)}

  defp dispatch({:command, :install_output_up}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.move(state, :previous)}

  defp dispatch({:command, :install_output_retry}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.retry(state)}

  defp dispatch({:command, :install_output_close}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.close(state)}

  defp dispatch({:command, :install_output_copy}, state, _cp, _mods, _mode),
    do: {:handled, Drawer.copy(state)}

  defp dispatch({:command, command}, state, _cp, _mods, _mode),
    do: {:handled, MingaEditor.Commands.execute(state, command)}

  defp dispatch(_unbound, state, ?:, 0, :normal), do: {:passthrough, state}

  defp dispatch(_unbound, state, _cp, _mods, mode) when mode not in [:normal, :cua],
    do: {:handled, state}

  defp dispatch(_unbound, state, cp, 0, _mode) when cp != ?\s, do: {:handled, state}
  defp dispatch(_unbound, state, _cp, _mods, _mode), do: {:passthrough, state}
end
