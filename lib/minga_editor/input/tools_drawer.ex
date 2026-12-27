defmodule MingaEditor.Input.ToolsDrawer do
  @moduledoc """
  Claims navigation, filter, and tool action keys while the Tools bottom drawer has the keyboard.

  `SPC` (the leader), `:` (the command line), and modified chords pass through; any other unbound single key is swallowed so typing never edits the buffer above the drawer.
  """

  @behaviour MingaEditor.Input.Handler

  alias Minga.Editing
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input
  alias MingaEditor.Shell.Traditional.ToolsDrawer
  alias MingaEditor.Shell.Traditional.ToolsDrawerWorkflow, as: Drawer
  alias MingaEditor.State

  @ctrl 0x02

  @impl true
  @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) :: Input.Handler.result()
  def handle_key(state, cp, mods) do
    if Drawer.focused?(state) and FocusOwner.derive(state).surface == :install_output and
         not Input.key_sequence_pending?(state) do
      case Drawer.shown(state) do
        %ToolsDrawer{query_active?: true} ->
          dispatch_query(state, cp, mods)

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
        %ToolsDrawer{query_active?: true, query: query} ->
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
      %ToolsDrawer{query: ""} ->
        {:handled, state}

      %ToolsDrawer{query: query} ->
        trimmed = query |> String.graphemes() |> Enum.drop(-1) |> Enum.join()
        {:handled, Drawer.set_query(state, trimmed)}

      nil ->
        {:handled, state}
    end
  end

  defp dispatch_query(state, cp, 0) when cp >= 32 and cp < 0xF700 do
    case Drawer.shown(state) do
      %ToolsDrawer{query: query} ->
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
  defp dispatch(state, ?o, 0, _mode), do: {:handled, Drawer.show_output(state)}
  defp dispatch(state, ?r, 0, _mode), do: {:handled, Drawer.retry_tool(state)}
  defp dispatch(state, ?i, 0, _mode), do: {:handled, Drawer.install_tool(state)}
  defp dispatch(state, ?U, 0, _mode), do: {:handled, Drawer.update_tool(state)}
  defp dispatch(state, ?x, 0, _mode), do: {:handled, Drawer.uninstall_tool(state)}
  defp dispatch(state, ?u, 0, _mode), do: {:handled, Drawer.check_updates(state)}
  defp dispatch(state, ?/, 0, _mode), do: {:handled, Drawer.focus_query(state)}

  defp dispatch(state, cp, 0, _mode) when cp in [?1, ?a],
    do: {:handled, Drawer.set_filter(state, :all)}

  defp dispatch(state, ?2, 0, _mode), do: {:handled, Drawer.set_filter(state, :installing)}
  defp dispatch(state, ?3, 0, _mode), do: {:handled, Drawer.set_filter(state, :updates)}
  defp dispatch(state, ?4, 0, _mode), do: {:handled, Drawer.set_filter(state, :installed)}
  defp dispatch(state, 9, 0, _mode), do: {:handled, Drawer.cycle_filter(state)}
  defp dispatch(state, cp, 0, _mode) when cp in [?q, 27], do: {:handled, Drawer.close(state)}

  defp dispatch(state, ?:, 0, :normal), do: {:passthrough, state}

  defp dispatch(state, _cp, _mods, mode) when mode not in [:normal, :cua],
    do: {:handled, state}

  defp dispatch(state, cp, 0, _mode) when cp != ?\s, do: {:handled, state}
  defp dispatch(state, _cp, _mods, _mode), do: {:passthrough, state}
end
