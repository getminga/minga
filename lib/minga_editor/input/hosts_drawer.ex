defmodule MingaEditor.Input.HostsDrawer do
  @moduledoc """
  Claims navigation, filter, and host action keys while the Hosts bottom drawer has the keyboard.

  `SPC` (the leader), `:` (the command line), and modified chords pass through; any other unbound single key is swallowed so typing never edits the buffer above the drawer.
  """

  @behaviour MingaEditor.Input.Handler

  alias Minga.Editing
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input
  alias MingaEditor.Shell.Traditional.HostsDrawer
  alias MingaEditor.Shell.Traditional.HostsDrawerWorkflow, as: Drawer
  alias MingaEditor.State

  @ctrl 0x02

  @impl true
  @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) :: Input.Handler.result()
  def handle_key(state, cp, mods) do
    if Drawer.focused?(state) and FocusOwner.derive(state).surface == :install_output and
         not Input.key_sequence_pending?(state) do
      case Drawer.shown(state) do
        %HostsDrawer{query_active?: true} ->
          dispatch_query(state, cp, mods)

        %HostsDrawer{query: query} when query != "" and cp == 27 and mods == 0 ->
          {:handled, Drawer.clear_filter(state)}

        _drawer ->
          mode = Editing.binding_state(state)
          dispatch(state, cp, mods, mode)
      end
    else
      {:passthrough, state}
    end
  end

  @impl true
  @spec handle_paste(State.t(), String.t()) :: Input.Handler.result()
  def handle_paste(state, text) do
    if Drawer.focused?(state) and FocusOwner.derive(state).surface == :install_output do
      case Drawer.shown(state) do
        %HostsDrawer{query_active?: true, query: query} ->
          {:handled, Drawer.set_query(state, query <> text)}

        _drawer ->
          {:handled, state}
      end
    else
      {:passthrough, state}
    end
  end

  @spec dispatch_query(State.t(), non_neg_integer(), non_neg_integer()) :: Input.Handler.result()
  defp dispatch_query(state, 27, 0), do: {:handled, Drawer.clear_filter(state)}
  defp dispatch_query(state, 13, 0), do: {:handled, Drawer.finish_filter(state)}

  defp dispatch_query(state, cp, 0) when cp in [8, 127] do
    case Drawer.shown(state) do
      %HostsDrawer{query: ""} ->
        {:handled, state}

      %HostsDrawer{query: query} ->
        trimmed = query |> String.graphemes() |> Enum.drop(-1) |> Enum.join()
        {:handled, Drawer.set_query(state, trimmed)}

      nil ->
        {:handled, state}
    end
  end

  defp dispatch_query(state, cp, 0) when cp >= 32 and cp < 0xF700 do
    case Drawer.shown(state) do
      %HostsDrawer{query: query} ->
        {:handled, Drawer.set_query(state, query <> <<cp::utf8>>)}

      nil ->
        {:handled, state}
    end
  end

  defp dispatch_query(state, _cp, _mods), do: {:handled, state}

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
  defp dispatch(state, ?u, 0, _mode), do: {:handled, Drawer.upgrade_host(state)}
  defp dispatch(state, ?m, 0, _mode), do: {:handled, Drawer.open_messages(state)}
  defp dispatch(state, ?s, 0, _mode), do: {:handled, Drawer.start_agent(state)}
  defp dispatch(state, ?R, 0, _mode), do: {:handled, Drawer.refresh(state)}

  defp dispatch(state, cp, 0, _mode) when cp in [?c, ?p, ?r, ?d],
    do: {:handled, Drawer.connection_key(state, cp)}

  defp dispatch(state, ?/, 0, _mode), do: {:handled, Drawer.focus_query(state)}

  defp dispatch(state, cp, 0, _mode) when cp in [?1, ?a],
    do: {:handled, Drawer.set_filter(state, :all)}

  defp dispatch(state, ?2, 0, _mode),
    do: {:handled, Drawer.set_filter(state, :upgrade_required)}

  defp dispatch(state, ?3, 0, _mode),
    do: {:handled, Drawer.set_filter(state, :connected)}

  defp dispatch(state, 9, 0, _mode), do: {:handled, Drawer.cycle_filter(state)}
  defp dispatch(state, cp, 0, _mode) when cp in [?q, 27], do: {:handled, Drawer.close(state)}

  defp dispatch(state, ?:, 0, :normal), do: {:passthrough, state}

  defp dispatch(state, _cp, _mods, mode) when mode not in [:normal, :cua],
    do: {:handled, state}

  defp dispatch(state, cp, 0, _mode) when cp != ?\s, do: {:handled, state}
  defp dispatch(state, _cp, _mods, _mode), do: {:passthrough, state}
end
