defmodule MingaEditor.Input.ExtensionsDrawer do
  @moduledoc """
  Claims single-letter navigation and action keys while the Extensions bottom drawer has the keyboard.

  `SPC` (the leader), `:` (the command line), and modified chords pass through; any other unbound single key is swallowed so typing never edits the buffer above the drawer.
  """

  @behaviour MingaEditor.Input.Handler

  alias Minga.Editing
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
      dispatch(state, cp, mods, mode)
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

  @spec dispatch(State.t(), non_neg_integer(), non_neg_integer(), atom()) ::
          Input.Handler.result()
  defp dispatch(state, cp, 0, _mode) when cp in [?j, 57_353, 0xF701],
    do: {:handled, Drawer.move(state, :next)}

  defp dispatch(state, cp, 0, _mode) when cp in [?k, 57_352, 0xF700],
    do: {:handled, Drawer.move(state, :previous)}

  defp dispatch(state, cp, @ctrl, _mode) when cp in [?j, ?n],
    do: {:handled, Drawer.move(state, :next)}

  defp dispatch(state, cp, @ctrl, _mode) when cp in [?k, ?p],
    do: {:handled, Drawer.move(state, :previous)}

  defp dispatch(state, 13, 0, _mode), do: {:handled, Drawer.activate(state)}
  defp dispatch(state, ?o, 0, _mode), do: {:handled, Drawer.open_output(state)}
  defp dispatch(state, ?r, 0, _mode), do: {:handled, Drawer.retry(state)}
  defp dispatch(state, ?u, 0, _mode), do: {:handled, Drawer.update_extension(state)}
  defp dispatch(state, ?e, 0, _mode), do: {:handled, Drawer.open_config(state)}

  defp dispatch(state, cp, 0, _mode) when cp in [?1, ?a],
    do: {:handled, Drawer.set_filter(state, :all)}

  defp dispatch(state, cp, 0, _mode) when cp in [?2, ?i],
    do: {:handled, Drawer.set_filter(state, :installing)}

  defp dispatch(state, cp, 0, _mode) when cp in [?3, ?f],
    do: {:handled, Drawer.set_filter(state, :failed)}

  defp dispatch(state, 9, 0, _mode), do: {:handled, Drawer.cycle_filter(state)}
  defp dispatch(state, cp, 0, _mode) when cp in [?q, 27], do: {:handled, Drawer.close(state)}

  defp dispatch(state, ?:, 0, :normal), do: {:passthrough, state}

  defp dispatch(state, _cp, _mods, mode) when mode not in [:normal, :cua],
    do: {:handled, state}

  defp dispatch(state, cp, 0, _mode) when cp != ?\s, do: {:handled, state}
  defp dispatch(state, _cp, _mods, _mode), do: {:passthrough, state}
end
