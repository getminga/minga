defmodule MingaEditor.RenderModel.UI.PopoverCardBuilderTest do
  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI.PopoverCard
  alias MingaEditor.RenderModel.UI.PopoverCardBuilder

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
end
