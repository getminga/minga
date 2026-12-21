defmodule MingaEditor.RenderModel.UI.HoverPopupBuilderTest do
  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI.HoverPopup
  alias Minga.RenderModel.UI.HoverPopup.Line
  alias Minga.RenderModel.UI.HoverPopup.Segment
  alias MingaEditor.RenderModel.UI.HoverPopupBuilder

  import MingaEditor.RenderPipeline.TestHelpers

  describe "build/1" do
    test "builds hidden hover popup when shell_state has no hover_popup" do
      ctx = build_minimal_context(%{})

      model = HoverPopupBuilder.build(ctx)

      assert %HoverPopup{} = model
      refute model.visible?
      assert model.content_lines == []
      assert model.offer_id == nil
    end

    test "builds hidden hover popup when hover_popup key is absent" do
      ctx = build_minimal_context(%{some_other_key: true})

      model = HoverPopupBuilder.build(ctx)

      refute model.visible?
      assert model.content_lines == []
    end

    test "projects an exact hover offer and its footer label without the internal command" do
      lines = for text <- ["first", "second", "third", "hello"], do: {[{text, :plain}], :text}

      popup =
        lines
        |> MingaEditor.HoverPopup.from_parsed_lines(5, 10)
        |> MingaEditor.HoverPopup.with_open_action({:open_session, "task", "step"})
        |> MingaEditor.HoverPopup.focus()
        |> MingaEditor.HoverPopup.scroll_down()

      ctx = build_minimal_context(%{hover_popup: popup})

      model = HoverPopupBuilder.build(ctx)

      assert %HoverPopup{} = model
      assert model.visible?
      assert model.anchor_row == 5
      assert model.anchor_col == 10
      assert model.focused?
      assert model.scroll_offset == 1
      assert model.offer_id == popup.offer_id
      assert model.open_label == "Open agent"
      assert model.open_key == "↩"

      assert [
               _,
               _,
               _,
               %Line{segments: [%Segment{text: "hello", style: :plain}], line_type: :text}
             ] =
               model.content_lines
    end

    test "normalizes code block languages to semantic strings and nil" do
      popup = %MingaEditor.HoverPopup{
        content_lines: [
          {
            [
              {"header", :code_block},
              {"body", {:code_content, :elixir}},
              {"fallback", {:code_content, %{bad: true}}}
            ],
            {:code_header, 123}
          }
        ],
        anchor_row: 5,
        anchor_col: 10,
        focused: true,
        scroll_offset: 3,
        open_action: :open_docs
      }

      ctx = build_minimal_context(%{hover_popup: popup})

      model = HoverPopupBuilder.build(ctx)

      assert [%Line{line_type: {:code_header, "123"}, segments: segments}] = model.content_lines

      assert [
               %Segment{text: "header", style: :code_block},
               %Segment{text: "body", style: {:code_content, "elixir"}},
               %Segment{text: "fallback", style: {:code_content, nil}}
             ] = segments
    end

    test "empty hover content builds hidden model" do
      popup = %MingaEditor.HoverPopup{content_lines: [], anchor_row: 5, anchor_col: 10}
      ctx = build_minimal_context(%{hover_popup: popup})

      model = HoverPopupBuilder.build(ctx)

      refute model.visible?
    end

    test "preserves bold and code fallback styles in lines/1 and clickable links in build/1" do
      parsed =
        MingaAgent.Markdown.parse("""
        ## [Guide](https://example.com/guide)
        **[API](https://example.com/api)** and [`Enum.map/2`](https://example.com/enum)
        """)

      unindexed_lines = HoverPopupBuilder.lines(parsed)

      assert [
               %Line{segments: [%Segment{text: "Guide", style: :bold}], line_type: :header},
               %Line{
                 segments: [
                   %Segment{text: "API", style: :bold},
                   %Segment{text: " and ", style: :plain},
                   %Segment{text: "Enum.map/2", style: :code}
                 ],
                 line_type: :text
               }
               | _rest
             ] = unindexed_lines

      popup =
        "initial"
        |> MingaEditor.HoverPopup.Builder.new(5, 10)
        |> MingaEditor.HoverPopup.resolve_code(parsed)

      model = HoverPopupBuilder.build(build_minimal_context(%{hover_popup: popup}))

      assert [
               %Line{segments: [%Segment{text: "Guide", style: {:link, 2, false}}]},
               %Line{
                 segments: [
                   %Segment{text: "API", style: {:link, 3, false}},
                   %Segment{text: " and ", style: :plain},
                   %Segment{text: "Enum.map/2", style: {:link, 4, false}}
                 ]
               }
               | _rest
             ] = model.content_lines
    end
  end

  defp build_minimal_context(shell_state) do
    state = gui_state()
    ctx = MingaEditor.Frontend.Emit.Context.from_editor_state(state)
    frame = %{ctx.intent.frame | shell_state: shell_state}
    %{ctx | intent: %{ctx.intent | frame: frame}}
  end
end
