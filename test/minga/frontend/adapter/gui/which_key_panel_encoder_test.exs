defmodule Minga.Frontend.Adapter.GUI.WhichKeyPanelEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.WhichKeyPanelEncoder
  alias Minga.RenderModel.UI
  alias Minga.RenderModel.UI.WhichKey

  @opcode Minga.Protocol.Opcodes.gui_which_key_panel()

  defp visible_model do
    %WhichKey{
      visible: true,
      path: "SPC a",
      breadcrumb: [
        %{key: "SPC", label: "", path: "SPC"},
        %{key: "a", label: "Agent", path: "SPC a"}
      ],
      count: %{text: "· 1 needs you", tone: :needs_you},
      hints: [%{key: "⌫", label: "back"}],
      entries: [
        %{
          key: "s",
          codepoint: ?s,
          modifiers: 0,
          label: "Stop",
          kind: :command,
          section: "Tasks",
          count: %{text: "", tone: :muted},
          platform_key: "⌘.",
          icon: "stop"
        },
        %{
          key: "q",
          codepoint: ?q,
          modifiers: 0,
          label: "Queue ›",
          kind: :group,
          section: "",
          count: %{text: "· 2 errors", tone: :error},
          platform_key: "",
          icon: "queue"
        }
      ]
    }
  end

  test "the GUI sends only the panel when which-key opens, changes or hides" do
    model = visible_model()
    ui = %UI{which_key: model}
    assert {[<<@opcode, _::32, 1, _::binary>>], caches} = GUI.encode_ui(ui, Caches.new())
    assert {[], ^caches} = GUI.encode_ui(ui, caches)

    changed = %{model | count: %{text: "· 2 needs you", tone: :needs_you}}

    assert {[<<@opcode, _::32, 1, _::binary>>], caches} =
             GUI.encode_ui(%{ui | which_key: changed}, caches)

    hidden = %UI{which_key: %WhichKey{visible: false}}
    assert {[<<@opcode, 1::32, 0>>], caches} = GUI.encode_ui(hidden, caches)
    assert {[], ^caches} = GUI.encode_ui(hidden, caches)
  end

  test "a visible panel encodes len32 payload with path, breadcrumb, count, hints, and entry icons" do
    {<<@opcode, payload_len::32, payload::binary>>, _caches} =
      WhichKeyPanelEncoder.encode(visible_model(), Caches.new())

    assert byte_size(payload) == payload_len

    count = "· 1 needs you"
    back = "⌫"
    cmd_dot = "⌘."
    two = "· 2 errors"

    assert payload ==
             <<1::8, 5::16, "SPC a", 2::8, 3::8, "SPC", 0::16, 3::16, "SPC", 1::8, "a", 5::16,
               "Agent", 5::16, "SPC a", byte_size(count)::16, count::binary, 1::8, 1::8,
               byte_size(back)::8, back::binary, 4::16, "back", 2::16, 0::8, 1::8, "s", ?s::32,
               0::8, 4::16, "Stop", 5::16, "Tasks", 0::16, 0::8, byte_size(cmd_dot)::8,
               cmd_dot::binary, 4::8, "stop", 1::8, 1::8, "q", ?q::32, 0::8,
               byte_size("Queue ›")::16, "Queue ›", 0::16, byte_size(two)::16, two::binary, 2::8,
               0::8, 5::8, "queue">>
  end
end
