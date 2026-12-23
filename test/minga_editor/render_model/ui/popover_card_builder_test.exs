defmodule MingaEditor.RenderModel.UI.PopoverCardBuilderTest do
  use ExUnit.Case, async: true

  alias Minga.Core.Face
  alias Minga.RenderModel.UI.PopoverCard
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.HoverPopup
  alias MingaEditor.Observatory.Inspection
  alias MingaEditor.RenderModel.UI.PopoverCardBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.SignatureHelp
  alias MingaEditor.RenderPipeline.TestHelpers

  describe "syntax_face_tone/1" do
    test "maps diagnostic, muted, and tree-sitter/LSP capture names to semantic popover tones" do
      assert PopoverCardBuilder.syntax_face_tone("diagnostic.error") == :error
      assert PopoverCardBuilder.syntax_face_tone("diagnostic.warning") == :warning
      assert PopoverCardBuilder.syntax_face_tone("diagnostic.info") == :info
      assert PopoverCardBuilder.syntax_face_tone("diagnostic.hint") == :hint
      assert PopoverCardBuilder.syntax_face_tone("muted") == :muted

      assert PopoverCardBuilder.syntax_face_tone("keyword.function") == :syntax_keyword
      assert PopoverCardBuilder.syntax_face_tone("keyword.operator") == :syntax_operator
      assert PopoverCardBuilder.syntax_face_tone("function.call") == :syntax_function
      assert PopoverCardBuilder.syntax_face_tone("@lsp.type.type") == :syntax_type
      assert PopoverCardBuilder.syntax_face_tone("string.escape") == :syntax_operator
      assert PopoverCardBuilder.syntax_face_tone("string.special.symbol") == :syntax_constant
      assert PopoverCardBuilder.syntax_face_tone("number.float") == :syntax_number
      assert PopoverCardBuilder.syntax_face_tone("comment.doc") == :syntax_comment
      assert PopoverCardBuilder.syntax_face_tone("variable.parameter") == :syntax_variable
      assert PopoverCardBuilder.syntax_face_tone("variable.builtin") == :error
      assert PopoverCardBuilder.syntax_face_tone("punctuation.delimiter") == :syntax_punctuation
      assert PopoverCardBuilder.syntax_face_tone("attribute") == :syntax_attribute
      assert PopoverCardBuilder.syntax_face_tone("module") == :syntax_module
      assert PopoverCardBuilder.syntax_face_tone("unknown.face") == :none
    end
  end

  describe "extension_panel_card_id/2" do
    test "produces deterministic non-zero IDs that differentiate panels" do
      id_a = PopoverCard.extension_panel_card_id(:ext_a, :main)
      id_b = PopoverCard.extension_panel_card_id(:ext_b, :main)
      id_c = PopoverCard.extension_panel_card_id(:ext_a, :other)

      assert id_a > 0
      assert id_a == PopoverCard.extension_panel_card_id("ext_a", "main")
      assert id_a != id_b
      assert id_a != id_c
    end
  end

  describe "build/1" do
    test "builds hover card with semantic diagnostic tone, link span, and footer action" do
      popup = %HoverPopup{
        offer_id: 42,
        anchor_row: 3,
        anchor_col: 7,
        focused: true,
        open_action: {:goto_location, "file:///lib/foo.ex", 12, 0, :utf16},
        links: {"https://example.com"},
        content_lines: [
          {[
             {"▌ Warning", {:syntax, Face.from_style("diagnostic.warning", bold: true)}},
             {" · Expert", {:syntax, Face.from_style("muted", [])}}
           ], :text},
          {[{"See docs", {:link, "https://example.com"}}], :text}
        ]
      }

      ctx = context_with_shell(%TraditionalState{hover_popup: popup})
      hover = card_for(PopoverCardBuilder.build(ctx), :hover)

      assert hover.card_id == 0
      assert hover.offer == 42
      assert hover.placement == :anchored_above
      assert hover.focused? == true
      assert hover.anchor_row == 3
      assert hover.anchor_col == 7
      assert Enum.any?(hover.actions, &(&1.action_id == "open"))

      tones = for block <- hover.blocks, span <- block.spans, do: span.tone
      assert :warning in tones
      assert :muted in tones
      assert Enum.any?(hover.blocks, fn b -> Enum.any?(b.spans, &(&1.link_id == 2)) end)
    end

    test "builds signature help card with active parameter subtitle, overload badge, and compact-hide doc" do
      sh = %SignatureHelp{
        offer_id: 19,
        anchor_row: 5,
        anchor_col: 10,
        active_signature: 1,
        active_parameter: 0,
        signatures: [
          %{label: "put(a)", documentation: "", parameters: []},
          %{
            label: "put(map, key, val)",
            documentation: "Inserts key into map.",
            parameters: [%{label: "map", documentation: "Target map."}]
          }
        ]
      }

      ctx = context_with_shell(%TraditionalState{signature_help: sh})
      sig = card_for(PopoverCardBuilder.build(ctx), :signature_help)

      assert sig.card_id == 0
      assert sig.offer == 19
      assert sig.title == "put(map, key, val)"
      assert sig.subtitle == "Argument 1 · map"
      assert sig.badge == "2/2"
      assert Enum.any?(sig.blocks, &(&1.text == "Inserts key into map." and &1.flags != 0))
    end

    test "builds float popup card from observatory inspection with lines extent" do
      inspection = %Inspection{
        visible: true,
        offer_id: 88,
        title: "Process #PID<0.1.0>",
        lines: ["memory: 1024", "reductions: 42"],
        width: 60,
        height: 12
      }

      shell_state = TraditionalState.inspect_observatory(%TraditionalState{}, inspection)
      ctx = context_with_shell(shell_state)
      float = card_for(PopoverCardBuilder.build(ctx), :float_popup)

      assert float.card_id == 0
      assert float.offer == 88
      assert float.placement == :floating
      assert float.extent_kind == :lines
      assert float.extent_value == 12
      assert float.title == "Process #PID<0.1.0>"
      assert Enum.map(float.blocks, & &1.text) == ["memory: 1024", "reductions: 42"]
    end

    test "emits hidden singleton cards when nothing is active" do
      cards = PopoverCardBuilder.build(context_with_shell(%TraditionalState{}))

      assert card_for(cards, :hover).offer == 0
      assert card_for(cards, :signature_help).offer == 0
      assert card_for(cards, :float_popup).offer == 0
    end
  end

  defp context_with_shell(shell_state) do
    state = TestHelpers.base_state(port_manager: nil)
    runtime = Runtime.new(Runtime.default_entry(), shell_state)
    Context.from_editor_state(%{state | shell_runtime: runtime})
  end

  defp card_for(cards, surface_id) do
    Enum.find(cards, &(&1.surface_id == surface_id))
  end
end
