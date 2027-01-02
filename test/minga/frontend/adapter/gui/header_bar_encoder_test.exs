defmodule Minga.Frontend.Adapter.GUI.HeaderBarEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.{Caches, HeaderBarEncoder, StructuredListEncoder}
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.HeaderBar
  alias Minga.RenderModel.UI.HeaderBar.AgentItem
  alias Minga.RenderModel.UI.StructuredList
  alias MingaEditor.Frontend.Protocol

  @op_gui_header_bar Opcodes.gui_header_bar()
  @op_gui_structured_list Opcodes.gui_structured_list()
  @op_gui_action_surface_action Opcodes.gui_action_surface_action()

  describe "encode/2" do
    test "emits a framed 0xC7 command and suppresses duplicate frames" do
      model = %HeaderBar{
        offer: 42,
        project_kind: :project,
        project_label: "minga",
        agent_items: [
          %AgentItem{
            item_id: 1,
            state: :needs_you,
            label: "1 needs you",
            compact_label: "1",
            count: 1,
            target: "SPC a l"
          }
        ],
        connected_count: 2,
        degraded_severity: :warning,
        has_configured_hosts?: true,
        pane_toggle_flags: HeaderBar.pane_toggle_flags([:left_sidebar, :agent_split])
      }

      {cmd1, caches} = HeaderBarEncoder.encode(model, Caches.new())
      assert <<@op_gui_header_bar, len::32, payload::binary-size(len)>> = cmd1
      assert <<42::64, 0::8, 1::8, 5::16, "minga", 1::8, _rest::binary>> = payload
      assert :binary.last(payload) == 0x05

      {cmd2, caches} = HeaderBarEncoder.encode(model, caches)
      assert cmd2 == nil

      {cmd3, _caches} =
        HeaderBarEncoder.encode(%{model | hide_interactive_controls?: true}, caches)

      assert <<@op_gui_header_bar, _len::32, 42::64, 1::8, _rest::binary>> = cmd3
    end
  end

  describe "structured list chrome_anchor metadata caching" do
    test "emits a metadata-only update (replace_rows = 0) when chrome_anchor changes" do
      list = %StructuredList{
        surface_id: :remote_nodes_popover,
        placement: :popover,
        offer: 7,
        title: "Connected Nodes",
        chrome_anchor: :header_nodes,
        rows: [%StructuredList.Row{id: 1, title: "node-1"}]
      }

      {cmd1, caches} = StructuredListEncoder.encode([list], Caches.new())
      assert [<<@op_gui_structured_list, len1::32, payload1::binary-size(len1)>>] = cmd1
      assert <<9::8, 0::64, 4::8, _rest::binary>> = payload1
      assert :binary.last(payload1) == 2

      {cmd2, _caches} =
        StructuredListEncoder.encode([%{list | chrome_anchor: :modeline_nodes}], caches)

      assert [<<@op_gui_structured_list, len2::32, payload2::binary-size(len2)>>] = cmd2
      assert :binary.last(payload2) == 3
    end
  end

  describe "surface_action decoding for header_bar (200), mcp_status (132), and remote_nodes_popover (9)" do
    test "validates row_id and offer invariants" do
      encode = fn surface_id, offer, action_id, row_id ->
        <<Opcodes.gui_action(), @op_gui_action_surface_action, surface_id::8, offer::64,
          byte_size(action_id)::8, action_id::binary, row_id::64>>
      end

      assert Protocol.decode_event(encode.(200, 10, "toggle_which_key", 0)) ==
               {:ok, {:gui_action, {:surface_action, 200, 10, "toggle_which_key", 0}}}

      assert Protocol.decode_event(encode.(200, 10, "open_agents", 1)) ==
               {:ok, {:gui_action, {:surface_action, 200, 10, "open_agents", 1}}}

      assert Protocol.decode_event(encode.(200, 10, "open_agents", 0)) ==
               {:ok, {:gui_action, {:surface_action, 200, 10, "open_agents", 0}}}

      assert Protocol.decode_event(encode.(200, 10, "toggle_which_key", 1)) ==
               {:error, :malformed}

      assert Protocol.decode_event(encode.(200, 0, "toggle_which_key", 0)) ==
               {:error, :malformed}

      assert Protocol.decode_event(encode.(132, 88, "mcp_stop", 0)) ==
               {:ok, {:gui_action, {:surface_action, 132, 88, "mcp_stop", 0}}}

      assert Protocol.decode_event(encode.(132, 88, "mcp_stop", 1)) == {:error, :malformed}

      assert Protocol.decode_event(encode.(9, 55, "open_file", 3)) ==
               {:ok, {:gui_action, {:surface_action, 9, 55, "open_file", 3}}}

      assert Protocol.decode_event(encode.(9, 55, "manage_all_hosts", 0)) ==
               {:ok, {:gui_action, {:surface_action, 9, 55, "manage_all_hosts", 0}}}

      assert Protocol.decode_event(encode.(9, 55, "open_file", 0)) == {:error, :malformed}
      assert Protocol.decode_event(encode.(9, 55, "manage_all_hosts", 1)) == {:error, :malformed}
    end
  end
end
