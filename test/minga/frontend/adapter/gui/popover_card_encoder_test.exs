defmodule Minga.Frontend.Adapter.GUI.PopoverCardEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.{Caches, PopoverCardEncoder}
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.PopoverCard
  alias Minga.RenderModel.UI.PopoverCard.{Action, Block, Span}
  alias MingaEditor.Frontend.Protocol

  @op_gui_popover_card Opcodes.gui_popover_card()
  @op_gui_action_surface_action Opcodes.gui_action_surface_action()

  describe "encode/2" do
    test "emits a framed 0xBC command and suppresses duplicate frames" do
      card = %PopoverCard{
        surface_id: :hover,
        card_id: 0,
        offer: 7,
        placement: :anchored_above,
        size_hint: :medium,
        anchor_row: 3,
        anchor_col: 5,
        focused?: true,
        flags: PopoverCard.surface_flags([:selectable_text, :protect_caret, :no_shadow]),
        title: "Docs",
        actions: [%Action{action_id: "copy", label: "Copy", key: "y", tone: :accent}],
        blocks: [
          %Block{
            kind: :paragraph,
            spans: [
              %Span{
                tone: :syntax_keyword,
                flags: PopoverCard.span_flags([:bold]),
                text: "def "
              },
              %Span{
                tone: :accent,
                flags: PopoverCard.span_flags([:underline, :selected_link]),
                link_id: 4,
                text: "open"
              }
            ]
          }
        ]
      }

      {cmd1, caches} = PopoverCardEncoder.encode([card], Caches.new())
      assert [<<@op_gui_popover_card, len::32, payload::binary-size(len)>>] = cmd1
      assert byte_size(payload) > 0

      {cmd2, _caches} = PopoverCardEncoder.encode([card], caches)
      assert cmd2 == nil
    end

    test "emits offer 0 hide when an extension panel disappears without hiding siblings" do
      panel_a = %PopoverCard{surface_id: :extension_panel, card_id: 10, offer: 10, title: "A"}
      panel_b = %PopoverCard{surface_id: :extension_panel, card_id: 20, offer: 20, title: "B"}

      {cmds1, caches} = PopoverCardEncoder.encode([panel_a, panel_b], Caches.new())
      assert [_, _] = cmds1

      {cmds2, caches} = PopoverCardEncoder.encode([panel_b], caches)
      assert [<<@op_gui_popover_card, _len::32, 131::8, 10::64, 0::64, _rest::binary>>] = cmds2
      assert Map.has_key?(caches.last_popover_cards, {:extension_panel, 20})
      refute Map.has_key?(caches.last_popover_cards, {:extension_panel, 10})
    end
  end

  describe "surface_action decoding for popover card surfaces (128..131)" do
    test "accepts valid popover actions and rejects mismatched row_id or zero offer" do
      encode = fn surface_id, offer, action_id, row_id ->
        <<Opcodes.gui_action(), @op_gui_action_surface_action, surface_id::8, offer::64,
          byte_size(action_id)::8, action_id::binary, row_id::64>>
      end

      assert Protocol.decode_event(encode.(128, 5, "close", 0)) ==
               {:ok, {:gui_action, {:surface_action, 128, 5, "close", 0}}}

      assert Protocol.decode_event(encode.(128, 5, "link", 3)) ==
               {:ok, {:gui_action, {:surface_action, 128, 5, "link", 3}}}

      assert Protocol.decode_event(encode.(131, 42, "custom_verb", 9)) ==
               {:ok, {:gui_action, {:surface_action, 131, 42, "custom_verb", 9}}}

      assert Protocol.decode_event(encode.(128, 5, "close", 1)) == {:error, :malformed}
      assert Protocol.decode_event(encode.(128, 5, "link", 0)) == {:error, :malformed}
      assert Protocol.decode_event(encode.(130, 0, "close", 0)) == {:error, :malformed}
      assert Protocol.decode_event(encode.(127, 5, "close", 0)) == {:error, :malformed}
    end

    test "encodes mcp_status with anchored_chrome placement and modeline_mcp anchor" do
      card = %PopoverCard{
        surface_id: :mcp_status,
        card_id: 0,
        offer: 88,
        placement: :anchored_chrome,
        chrome_anchor: :modeline_mcp,
        title: "MCP Server"
      }

      {cmds, _caches} = PopoverCardEncoder.encode([card], Caches.new())
      assert [<<@op_gui_popover_card, len::32, payload::binary-size(len)>>] = cmds
      assert <<132::8, 0::64, 88::64, 5::8, _rest::binary>> = payload
      assert :binary.last(payload) == 1
    end
  end
end
