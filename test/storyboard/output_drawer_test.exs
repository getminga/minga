defmodule Minga.Storyboard.OutputDrawerTest do
  use ExUnit.Case, async: true

  import Minga.Test.Storyboard.Assertions

  alias Minga.Buffer
  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Explorer
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session

  @moduletag :storyboard

  for id <- ["files.messages", "files.warnings"] do
    @id id
    @tag scenario: id
    test "#{id} closes from the keyboard and pointer without moving the file cursor" do
      entry = Registry.fetch!(@id)

      Explorer.with_session(fn -> Session.start(entry.start) end, fn session ->
        session = Session.press(session, "j w")
        buffer = EditorCase.active_window_buffer(session.ctx)
        cursor = Buffer.cursor(buffer)
        window = Session.window_id(session)
        refute_surface(Session.model(session), :output_drawer)

        session = Session.press(session, entry.reach)
        assert Registry.classify(Session.model(session)) == @id
        session = Session.press(session, "q")
        assert_returned_to_file(session, window, buffer, cursor)

        session = Enum.reduce(entry.click_reach, session, &Session.click(&2, &1))
        model = Session.model(session)
        assert Registry.classify(model) == @id
        assert_focus(model, :output)
        %{offer: offer} = Minga.Test.Storyboard.Model.output_drawer(model)

        session =
          Session.click(session, {:gui_action, {:surface_action, 2, offer, "close", 0}})

        assert_returned_to_file(session, window, buffer, cursor)
      end)
    end
  end

  @tag scenario: "files.warnings"
  test ":warnings enters the same focused warnings view" do
    entry = Registry.fetch!("files.warnings")

    Explorer.with_session(fn -> Session.start(entry.start) end, fn session ->
      model = session |> Session.press(":") |> Session.press("warnings ↩") |> Session.model()
      assert Registry.classify(model) == entry.id
      assert_focus(model, :output)
      list = Minga.Test.Storyboard.Model.output_drawer(model)
      {:output, source} = list.rows
      assert {12, _sub_mask, _query} = source.filter
      assert list.selected_id == 0
    end)
  end

  @spec assert_returned_to_file(Session.t(), pos_integer(), pid(), Buffer.position()) :: :ok
  defp assert_returned_to_file(session, window, buffer, cursor) do
    session
    |> Session.model()
    |> refute_surface(:output_drawer)
    |> assert_focus(:editor, window: window)

    assert EditorCase.active_window_buffer(session.ctx) == buffer
    assert Buffer.cursor(buffer) == cursor
    :ok
  end
end
