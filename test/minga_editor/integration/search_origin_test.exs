defmodule MingaEditor.Integration.SearchOriginTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer

  test "failed confirmation and cancellation restore the active pane's origin; a match commits" do
    path = Path.join(Minga.Test.TempDir.create!(), "search.txt")
    File.write!(path, "éclair\nmatching prefix")
    ctx = start_editor("first\nlast", width: 120, height: 40)
    send_keys_sync(ctx, "G0")
    origin_pane = active_window_id(ctx)
    send_keys_sync(ctx, "<Space>wv<Space>wl")
    search_pane = active_window_id(ctx)
    refute search_pane == origin_pane
    send_keys_sync(ctx, ":e #{path}<CR>")
    search_buffer = own_opened_buffer(ctx)
    assert active_window_id(ctx) == search_pane
    refute search_buffer == ctx.buffer

    for {query, finish, expected_cursor} <- [
          {"/matchingZ", "<CR>", {0, 2}},
          {"/matchingZ", "<Esc>", {0, 2}},
          {"/matching", "<C-g>", {0, 2}},
          {"/matching", "<CR>", {1, 0}}
        ] do
      send_keys_sync(ctx, "gg0l" <> query)
      focus(ctx, search_pane)
      assert editor_mode(ctx) == :search
      assert Buffer.cursor(search_buffer) == {1, 0}
      send_keys_sync(ctx, finish)
      assert Buffer.cursor(search_buffer) == expected_cursor
      assert editor_mode(ctx) == :normal
      assert active_window_buffer(ctx) == search_buffer
      assert active_window_id(ctx) == search_pane
      assert Buffer.cursor(ctx.buffer) == {1, 0}
    end

    send_keys_sync(ctx, "dd")
    assert Buffer.content(search_buffer) == "éclair"
    assert buffer_content(ctx) == "first\nlast"
  end

  for ownership <- [:same_buffer, :different_buffer] do
    test "switching panes during search cancels its preview (#{ownership})" do
      content = "éclair\nmatching prefix\nother"
      ctx = start_editor(content, width: 120, height: 40)
      send_keys_sync(ctx, "G02l")
      destination = active_window_id(ctx)
      send_keys_sync(ctx, "<Space>wv<Space>wl")
      source = active_window_id(ctx)
      refute destination == source

      source_buffer =
        if unquote(ownership) == :different_buffer do
          path = Path.join(Minga.Test.TempDir.create!(), "search.txt")
          File.write!(path, content)
          send_keys_sync(ctx, ":e #{path}<CR>")
          own_opened_buffer(ctx)
        else
          active_window_buffer(ctx)
        end

      send_keys_sync(ctx, "gg0l/matchingZ")
      assert editor_mode(ctx) == :search
      assert Buffer.cursor(source_buffer) == {1, 0}

      focus(ctx, destination)
      assert active_window_id(ctx) == destination
      assert active_window_buffer(ctx) == ctx.buffer
      assert editor_mode(ctx) == :normal
      assert buffer_cursor(ctx) == {2, 2}

      if unquote(ownership) == :different_buffer do
        assert Buffer.cursor(source_buffer) == {0, 2}
      end

      send_keys_sync(ctx, "<CR>x")
      assert buffer_content(ctx) == "éclair\nmatching prefix\noter"

      focus(ctx, source)
      assert active_window_id(ctx) == source
      assert active_window_buffer(ctx) == source_buffer
      assert Buffer.cursor(source_buffer) == {0, 2}

      send_keys_sync(ctx, "i")
      focus(ctx, destination)
      assert editor_mode(ctx) == :insert
      send_keys_sync(ctx, "<Esc>")
    end
  end

  defp own_opened_buffer(ctx) do
    buffer = active_window_buffer(ctx)

    on_exit({:opened_buffer, buffer}, fn ->
      DynamicSupervisor.terminate_child(Buffer.Supervisor, buffer)
    end)

    buffer
  end

  defp focus(ctx, id) do
    pane = editor_state(ctx).workspace.windows.map[id]
    send_gui_action_sync(ctx, {:focus_window, id, pane.accessibility_generation})
  end
end
