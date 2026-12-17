defmodule MingaEditor.Commands.MatchBracketCommandTest do
  @moduledoc "A successful bracket jump, but not a miss, commits authoritative scroll."

  use Minga.Test.EditorCase, async: true

  alias Minga.Test.ParserQueryFixture

  test "a parser match clears the frontend's local scroll offset" do
    ctx = editor_with_reply({0, 2})
    assert buffer_cursor(ctx) == {0, 2}

    assert authoritative_seq(editor_state(ctx)) ==
             Minga.RenderModel.Window.ScrollAuthority.pack(1, 0)
  end

  test "a parser miss leaves the frontend's local scroll offset in place" do
    ctx = editor_with_reply(nil)
    assert buffer_cursor(ctx) == {0, 0}
    assert authoritative_seq(editor_state(ctx)) == 0
  end

  defp editor_with_reply(result) do
    parser = start_supervised!({ParserQueryFixture, self()})

    ctx =
      start_editor("(x)",
        parser_manager: parser,
        parser_query_timeout: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
      )

    send_keys_sync(ctx, "%")
    assert_receive {:parser_query, from, _buffer, _, {:match_item, {0, 0}}, _}
    GenServer.reply(from, {:ok, result})
    await_input(ctx)
    ctx
  end

  defp authoritative_seq(state) do
    win_id = state.workspace.windows.active
    MingaEditor.Window.authoritative_scroll_seq(state.workspace.windows.map[win_id])
  end
end
