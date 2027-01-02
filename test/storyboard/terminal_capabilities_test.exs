defmodule Minga.Storyboard.TerminalCapabilitiesTest do
  use ExUnit.Case, async: true

  import Minga.Test.Storyboard.Assertions

  alias Minga.Buffer
  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Explorer
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session

  @moduletag :storyboard
  @moduletag scenario: "terminal.capabilities"

  for {width, height} <- [{120, 40}, {80, 24}] do
    @width width
    @height height
    test "terminal health returns to the exact source pane at #{width}x#{height}" do
      entry = Registry.fetch!("terminal.capabilities")
      opts = entry.start ++ [width: @width, height: @height]

      Explorer.with_session(fn -> Session.start(opts) end, fn session ->
        session = Session.press(session, "1 : vsplit ↩ j w")
        source = EditorCase.active_window_buffer(session.ctx)
        window = Session.window_id(session)
        session = Session.press(session, "SPC b m")
        state = EditorCase.editor_state(session.ctx)
        generation = state.workspace.windows.map[window].accessibility_generation
        session = Session.click(session, {:gui_action, {:focus_window, window, generation}})

        assert %{focused?: false, title: "Messages", offer: offer} =
                 Model.output_drawer(Session.model(session))

        assert offer > 0
        drawer = drawer_state(session)

        cursor = Buffer.cursor(source)
        panes = EditorCase.window_count(session.ctx)
        assert panes == 2
        assert cursor != {0, 0}

        [_open_file, mode_pill, commands, query, health_row] = entry.click_reach

        assert Enum.any?(
                 Model.modeline_segments(Session.model(session)),
                 &(&1.id == :mode and &1.target == :which_key_open)
               )

        session = Session.click(session, mode_pill)
        assert %{path: "SPC", entries: entries} = Session.model(session).ui.which_key
        assert Enum.any?(entries, &(&1.codepoint == ?: and &1.label == "Execute command"))
        session = Session.click(session, commands)
        assert Session.model(session).picker_title == "Commands"
        session = Session.click(session, query)
        session = Session.click(session, health_row)
        help = assert_report(session, entry, source, panes)
        session = Session.press(session, "G")

        session =
          session
          |> Session.click(mode_pill)
          |> Session.click({:gui_action, {:which_key_press, "SPC", ?b, 0}})

        assert %{path: "SPC b", entries: entries} = Session.model(session).ui.which_key
        assert Enum.any?(entries, &(&1.codepoint == ?d and &1.label == "Kill buffer"))
        session = Session.click(session, {:gui_action, {:which_key_press, "SPC b", ?d, 0}})
        assert_returned(session, window, source, cursor, panes)
        assert drawer_state(session) == drawer

        session = Session.press(session, "SPC : checkhealth_terminal ↩")
        assert assert_report(session, entry, source, panes) == help
        session = Session.press(session, "q")
        assert_returned(session, window, source, cursor, panes)
        assert drawer_state(session) == drawer

        session = session |> Session.press(":") |> Session.press("checkhealth SPC terminal ↩")
        assert assert_report(session, entry, source, panes) == help
        session = Session.press(session, "esc")
        assert_returned(session, window, source, cursor, panes)
        assert drawer_state(session) == drawer
      end)
    end
  end

  @spec drawer_state(Session.t()) :: map()
  defp drawer_state(session) do
    list = Model.output_drawer(Session.model(session))
    {:output, source} = list.rows

    %{
      title: list.title,
      filter_key: source.filter_key,
      selected_id: list.selected_id,
      flags: list.flags,
      focused?: list.focused?
    }
  end

  @spec assert_report(Session.t(), Entry.t(), pid(), non_neg_integer()) :: pid()
  defp assert_report(session, entry, source, panes) do
    model = Session.model(session)
    assert entry.recognize.(model)
    for check <- entry.checks, do: assert(:ok = Check.run(check, model))

    help = EditorCase.active_window_buffer(session.ctx)
    assert help != source
    assert EditorCase.window_count(session.ctx) == panes + 1
    assert Buffer.cursor(help) == {0, 0}
    help
  end

  @spec assert_returned(Session.t(), pos_integer(), pid(), Buffer.position(), non_neg_integer()) ::
          :ok
  defp assert_returned(session, window, source, cursor, panes) do
    assert_focus(Session.model(session), :editor, window: window)
    assert Session.window_id(session) == window
    assert EditorCase.active_window_buffer(session.ctx) == source
    assert Buffer.cursor(source) == cursor
    assert EditorCase.window_count(session.ctx) == panes
    :ok
  end
end
