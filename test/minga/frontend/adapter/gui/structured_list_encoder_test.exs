defmodule Minga.Frontend.Adapter.GUI.StructuredListEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.{Caches, StructuredListEncoder}
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.StructuredList
  alias Minga.RenderModel.UI.StructuredList.{Hint, Row}
  alias MingaEditor.Frontend.Protocol

  defp decode_envelope(cmd) do
    opcode = Opcodes.gui_structured_list()
    <<^opcode, len::32, payload::binary-size(len)>> = cmd
    payload
  end

  test "encodes resident rows once per offer and elides identical frames" do
    list = %StructuredList{
      surface_id: :diagnostics,
      placement: :drawer,
      offer: 11,
      focused?: true,
      flags: 0x01,
      selected_id: 1,
      current_id: 0,
      title: "Diagnostics",
      hints: [
        %Hint{
          key: "q",
          label: "close",
          action_id: "close",
          accessibility_label: "Close Diagnostics"
        }
      ],
      empty: nil,
      rows: [
        %Row{
          id: 1,
          glyph: :error,
          tone: :error,
          flags: 0x0C,
          title: "boom",
          subtitle: "",
          badge: "elixir",
          meta: "1:1"
        }
      ]
    }

    {first, caches} = StructuredListEncoder.encode([list], Caches.new())
    assert [cmd1] = first
    payload1 = decode_envelope(cmd1)
    assert byte_size(payload1) > 0

    # Same metadata and offer emits nothing.
    assert {nil, ^caches} = StructuredListEncoder.encode([list], caches)

    # Metadata-only change within the same offer sets replace_rows = 0 and omits rows.
    updated = %{list | focused?: false, selected_id: 0}
    {[cmd2], caches} = StructuredListEncoder.encode([updated], caches)
    payload2 = decode_envelope(cmd2)
    assert byte_size(payload2) < byte_size(payload1)

    # Independent surface id does not evict diagnostics cache.
    qf = %StructuredList{
      surface_id: :quickfix,
      offer: 5,
      focused?: true,
      flags: 0x06,
      selected_id: 1,
      current_id: 1,
      title: "Quickfix 1",
      rows: [%Row{id: 1, tone: :accent, flags: 0x03, title: "a.ex:1", subtitle: "hit"}]
    }

    {[_qf_cmd], caches} = StructuredListEncoder.encode([qf], caches)
    assert {nil, ^caches} = StructuredListEncoder.encode([updated], caches)

    # Hiding sends replace_rows = 1 with zeroed fields and empty rows.
    {[hide_cmd], _caches} =
      StructuredListEncoder.encode([StructuredList.hidden(:diagnostics)], caches)

    assert <<0, 0::64, 0, 0::64, 0, 0, 0, 0::16, 0, 0::64, 0::64, 0::64, 0::64, 0::32, 0::32,
             0::16, 0::16, 0::16, 0, 0, 0::64, 0, 0::16, 0, 0::16, 0, 0::16, 0::16, 0, 0, 1,
             0::64, 0::32>> =
             decode_envelope(hide_cmd)
  end

  test "decodes valid surface_action payloads and rejects malformed ones" do
    gui_action = Opcodes.gui_action()
    surface_action = Opcodes.gui_action_surface_action()

    encode = fn surface_id, offer, action_id, row_id ->
      <<gui_action, surface_action, surface_id::8, offer::64, byte_size(action_id)::8,
        action_id::binary, row_id::64>>
    end

    assert Protocol.decode_event(encode.(0, 9, "close", 0)) ==
             {:ok, {:gui_action, {:surface_action, 0, 9, "close", 0}}}

    assert Protocol.decode_event(encode.(0, 9, "visit", 42)) ==
             {:ok, {:gui_action, {:surface_action, 0, 9, "visit", 42}}}

    assert Protocol.decode_event(encode.(0, 9, "lsp_restart", 0)) ==
             {:ok, {:gui_action, {:surface_action, 0, 9, "lsp_restart", 0}}}

    assert Protocol.decode_event(encode.(1, 9, "visit", 3)) ==
             {:ok, {:gui_action, {:surface_action, 1, 9, "visit", 3}}}

    # Unknown non-empty action ids (including invalid UTF-8) decode cleanly for handler drop.
    assert Protocol.decode_event(encode.(0, 9, <<0xFF, 0xFE>>, 7)) ==
             {:ok, {:gui_action, {:surface_action, 0, 9, <<0xFF, 0xFE>>, 7}}}

    # Malformed shapes return {:error, :malformed}.
    assert Protocol.decode_event(encode.(2, 9, "close", 0)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(0, 0, "close", 0)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(0, 9, "", 0)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(0, 9, "close", 1)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(0, 9, "lsp_restart", 1)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(0, 9, "lsp_info", 1)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(0, 9, "tool_manage", 1)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(0, 9, "visit", 0)) == {:error, :malformed}
  end

  test "encodes surface_id, placement, glyph, and tone enum atoms to their wire bytes" do
    diag = %StructuredList{
      surface_id: :diagnostics,
      placement: :drawer,
      offer: 3,
      focused?: true,
      flags: 0x01,
      selected_id: 1,
      current_id: 0,
      title: "",
      hints: [],
      empty: nil,
      rows: [
        %Row{id: 1, glyph: :error, tone: :error, flags: 0x0C, title: "e"},
        %Row{id: 2, glyph: :warning, tone: :warning, flags: 0x0C, title: "w"},
        %Row{id: 3, glyph: :info, tone: :info, flags: 0x00, title: "i"},
        %Row{id: 4, glyph: :hint, tone: :hint, flags: 0x00, title: "h"}
      ]
    }

    {[diag_cmd], _caches} = StructuredListEncoder.encode([diag], Caches.new())

    assert <<0, 0::64, 0, 3::64, 1, 0x01, 0, 0::16, 0, 1::64, 0::64, 0::64, 0::64, 0::32, 0::32,
             0::16, 0::16, 0::16, 0, 0, 0::64, 0, 0::16, 0, 0::16, 0, 0::16, 0::16, 0, 0, 1,
             0::64, 4::32, diag_rows::binary>> = decode_envelope(diag_cmd)

    assert decode_rows(diag_rows) == [
             {1, 1, 2, 0x0C, "e"},
             {2, 2, 3, 0x0C, "w"},
             {3, 3, 4, 0x00, "i"},
             {4, 4, 5, 0x00, "h"}
           ]

    qf = %StructuredList{
      surface_id: :quickfix,
      placement: :drawer,
      offer: 5,
      focused?: true,
      flags: 0x06,
      selected_id: 1,
      current_id: 1,
      title: "",
      hints: [],
      empty: nil,
      rows: [%Row{id: 1, glyph: :none, tone: :accent, flags: 0x03, title: "a.ex:1"}]
    }

    {[qf_cmd], _caches} = StructuredListEncoder.encode([qf], Caches.new())

    assert <<1, 0::64, 0, 5::64, 1, 0x06, 0, 0::16, 0, 1::64, 1::64, 0::64, 0::64, 0::32, 0::32,
             0::16, 0::16, 0::16, 0, 0, 0::64, 0, 0::16, 0, 0::16, 0, 0::16, 0::16, 0, 0, 1,
             0::64, 1::32, qf_rows::binary>> = decode_envelope(qf_cmd)

    assert decode_rows(qf_rows) == [{1, 0, 1, 0x03, "a.ex:1"}]
  end

  test "materializes resident tuple sources only when replace_rows is set" do
    diag_tuple = {
      {1, {0, 4}, :error, "boom", "expert"},
      {2, {3, 1}, :warning, "unused", nil}
    }

    diag = %StructuredList{
      surface_id: :diagnostics,
      placement: :drawer,
      offer: 4,
      focused?: true,
      flags: 0x01,
      selected_id: 1,
      current_id: 0,
      title: "",
      hints: [],
      empty: nil,
      rows: {:diagnostics, diag_tuple}
    }

    {[diag_cmd], caches} = StructuredListEncoder.encode([diag], Caches.new())

    assert <<0, 0::64, 0, 4::64, 1, 0x01, 0, 0::16, 0, 1::64, 0::64, 0::64, 0::64, 0::32, 0::32,
             0::16, 0::16, 0::16, 0, 0, 0::64, 0, 0::16, 0, 0::16, 0, 0::16, 0::16, 0, 0, 1,
             0::64, 2::32, diag_rows::binary>> = decode_envelope(diag_cmd)

    assert decode_rows(diag_rows) == [
             {1, 1, 2, 0x0C, "boom"},
             {2, 2, 3, 0x0C, "unused"}
           ]

    # Metadata-only update emits replace_rows = 0 with empty rows payload.
    {[meta_cmd], caches} =
      StructuredListEncoder.encode([%{diag | selected_id: 2}], caches)

    assert <<0, 0::64, 0, 4::64, 1, 0x01, 0, 0::16, 0, 2::64, 0::64, 0::64, 0::64, 0::32, 0::32,
             0::16, 0::16, 0::16, 0, 0, 0::64, 0, 0::16, 0, 0::16, 0, 0::16, 0::16, 0, 0, 0,
             0::64, 0::32>> =
             decode_envelope(meta_cmd)

    qf = %StructuredList{
      surface_id: :quickfix,
      placement: :drawer,
      offer: 6,
      focused?: true,
      flags: 0x06,
      selected_id: 1,
      current_id: 1,
      title: "",
      hints: [],
      empty: nil,
      rows: {:quickfix, {{"lib/a.ex:1", "first"}, {"lib/b.ex:2", "second"}}}
    }

    {[qf_cmd], _caches} = StructuredListEncoder.encode([qf], caches)

    assert <<1, 0::64, 0, 6::64, 1, 0x06, 0, 0::16, 0, 1::64, 1::64, 0::64, 0::64, 0::32, 0::32,
             0::16, 0::16, 0::16, 0, 0, 0::64, 0, 0::16, 0, 0::16, 0, 0::16, 0::16, 0, 0, 1,
             0::64, 2::32, qf_rows::binary>> = decode_envelope(qf_cmd)

    assert decode_rows(qf_rows) == [
             {1, 0, 1, 0x03, "lib/a.ex:1"},
             {2, 0, 1, 0x03, "lib/b.ex:2"}
           ]
  end

  defp decode_rows(<<>>), do: []

  defp decode_rows(
         <<id::64, 0::64, 0::8, glyph::8, tone::8, flags::8, icon_len::8,
           _icon::binary-size(icon_len), tlen::32, title::binary-size(tlen), slen::32,
           _sub::binary-size(slen), blen::32, _badge::binary-size(blen), mlen::16,
           _meta::binary-size(mlen), 0::8, 0::8, rest::binary>>
       ) do
    [{id, glyph, tone, flags, title} | decode_rows(rest)]
  end
end
