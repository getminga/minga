defmodule MingaEditor.RenderPipeline.TextInsetWrapTest do
  @moduledoc """
  A frontend's text inset (#5436): every buffer pane wraps its text that many columns short of its edge, alone or in a split.
  """

  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.Commands.Movement
  alias MingaEditor.Layout
  alias MingaEditor.RenderPipeline
  alias MingaEditor.RenderPipeline.Content
  alias MingaEditor.State, as: EditorState

  import MingaEditor.RenderPipeline.TestHelpers

  @line String.duplicate("word ", 60) <> "END"

  for {label, split?} <- [{"a single pane", false}, {"both panes of a vertical split", true}] do
    test "#{label} wraps each row to the pane's text width less the reported inset" do
      for inset <- [0, 3] do
        state = state(unquote(split?), inset)
        {scrolls, state} = scroll(state)
        {contents, _cursor, _state} = Content.build_content(state, scrolls)

        assert map_size(scrolls) == if(unquote(split?), do: 2, else: 1)

        for scroll <- Map.values(scrolls) do
          {_row, _col, pane_width, _height} = scroll.win_layout.content
          assert scroll.content_w == pane_width - scroll.gutter_w - inset
        end

        for %{models: [model | _]} <- contents do
          {_row, _col, text_width, _height} = model.geometry.text_rect
          widths = Enum.map(model.rows, &String.length(&1.text))

          # The text rect still reaches the pane's edge; only the wrapped text stops short of it.
          assert Enum.max(widths) <= text_width - inset
          assert Enum.max(widths) > text_width - inset - 6
        end
      end
    end
  end

  test "a pane whose fit the frontend measured itself is not reduced again" do
    {scrolls, input} = scroll(state(false, 3))
    [%{window: window, viewport: viewport, gutter_w: gutter_w}] = Map.values(scrolls)

    assert Layout.text_width(input, window, viewport.cols, gutter_w) ==
             viewport.cols - gutter_w - 3

    measured = %{window | content_fit: {viewport.cols, viewport.rows}}
    assert Layout.text_width(input, measured, viewport.cols, gutter_w) == viewport.cols - gutter_w
  end

  defp state(split?, inset) do
    state = gui_state(cols: 100, rows: 20, content: @line)
    assert {:ok, true} = BufferProcess.set_option(state.workspace.buffers.active, :wrap, true)
    state = EditorState.resize_frontend(state, state.frontend.terminal_viewport, inset)
    if split?, do: Movement.execute(state, :split_vertical), else: state
  end

  defp scroll(state) do
    state = MingaEditor.WindowFocus.remember_active_cursor(state)
    state = RenderPipeline.compute_layout(state)
    {scrolls, state} = run_scroll_stage(state, Layout.get(state))
    {scrolls, state}
  end
end
