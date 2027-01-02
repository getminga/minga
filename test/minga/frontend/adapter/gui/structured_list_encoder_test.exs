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
             0::64, 0::32, 0::8>> =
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
    assert Protocol.decode_event(encode.(127, 9, "close", 0)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(0, 0, "close", 0)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(0, 9, "", 0)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(0, 9, "close", 1)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(0, 9, "lsp_restart", 1)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(0, 9, "lsp_info", 1)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(0, 9, "tool_manage", 1)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(0, 9, "visit", 0)) == {:error, :malformed}

    # Output (2) and Install Output (3) surface_action validation.
    assert Protocol.decode_event(encode.(2, 9, "close", 0)) ==
             {:ok, {:gui_action, {:surface_action, 2, 9, "close", 0}}}

    assert Protocol.decode_event(encode.(2, 9, "select", 4)) ==
             {:ok, {:gui_action, {:surface_action, 2, 9, "select", 4}}}

    assert Protocol.decode_event(encode.(2, 9, "resize", 40)) ==
             {:ok, {:gui_action, {:surface_action, 2, 9, "resize", 40}}}

    assert Protocol.decode_event(encode.(2, 9, "resize", 9)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(2, 9, "resize", 61)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(2, 9, "select", 0)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(2, 9, "toggle_level", 4)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(2, 9, "toggle_subsystem", 8)) == {:error, :malformed}

    assert Protocol.decode_event(encode.(3, 9, "retry", 0)) ==
             {:ok, {:gui_action, {:surface_action, 3, 9, "retry", 0}}}

    assert Protocol.decode_event(encode.(3, 9, "select", 2)) ==
             {:ok, {:gui_action, {:surface_action, 3, 9, "select", 2}}}

    assert Protocol.decode_event(encode.(3, 9, "retry", 1)) == {:error, :malformed}

    assert Protocol.decode_event(encode.(3, 9, "retry_extension", 2)) == {:error, :malformed}

    assert Protocol.decode_event(encode.(8, 9, "retry_extension", 2)) ==
             {:ok, {:gui_action, {:surface_action, 8, 9, "retry_extension", 2}}}

    assert Protocol.decode_event(encode.(3, 9, "select", 0)) == {:error, :malformed}

    # surface_action_payload (0x8A) validation.
    payload_op = Opcodes.gui_action_surface_action_payload()

    encode_payload = fn surface_id, offer, action_id, row_id, aux_id, payload ->
      <<gui_action, payload_op, surface_id::8, offer::64, byte_size(action_id)::8,
        action_id::binary, row_id::64, aux_id::64, byte_size(payload)::16, payload::binary>>
    end

    assert Protocol.decode_event(encode_payload.(2, 9, "set_query", 0, 0, "error λ")) ==
             {:ok, {:gui_action, {:surface_action_payload, 2, 9, "set_query", 0, 0, "error λ"}}}

    assert Protocol.decode_event(encode_payload.(3, 9, "set_query", 0, 0, "λ")) ==
             {:error, :malformed}

    assert Protocol.decode_event(encode_payload.(2, 9, "scroll_away", 42, 5, "")) ==
             {:ok, {:gui_action, {:surface_action_payload, 2, 9, "scroll_away", 42, 5, ""}}}

    assert Protocol.decode_event(encode_payload.(2, 9, "observe_viewport", 42, 0, "")) ==
             {:ok, {:gui_action, {:surface_action_payload, 2, 9, "observe_viewport", 42, 0, ""}}}

    assert Protocol.decode_event(encode_payload.(2, 9, "set_query", 1, 0, "x")) ==
             {:error, :malformed}

    assert Protocol.decode_event(encode_payload.(2, 9, "scroll_away", 42, 0, "")) ==
             {:error, :malformed}

    assert Protocol.decode_event(encode_payload.(2, 9, "scroll_away", 42, 5, "x")) ==
             {:error, :malformed}

    assert Protocol.decode_event(encode_payload.(2, 0, "set_query", 0, 0, "")) ==
             {:error, :malformed}

    # Retired structured_list_surface id 6 (git_status) is rejected on both intents.
    assert Protocol.decode_event(encode.(6, 9, "close", 0)) == {:error, :malformed}

    assert Protocol.decode_event(encode_payload.(6, 9, "commit", 0, 0, "x")) ==
             {:error, :malformed}

    for action <- ["close", "finish_filter", "clear_filter"] do
      assert Protocol.decode_event(encode.(8, 9, action, 2)) == {:error, :malformed}
    end

    # Unallocated structured_list_surface id 10 is rejected on both intents (9 is remote_nodes_popover).
    for {surface, offer, action} <- [{8, 0, "close"}, {8, 9, ""}, {10, 9, "close"}] do
      assert Protocol.decode_event(encode.(surface, offer, action, 0)) == {:error, :malformed}
    end

    for {surface, offer, action, row, aux, query} <- [
          {8, 0, "set_query", 0, 0, ""},
          {8, 9, "", 0, 0, ""},
          {8, 9, "set_query", 2, 0, "x"},
          {8, 9, "set_query", 0, 1, "x"},
          {8, 9, "set_query", 0, 0, <<0xFF>>},
          {9, 9, "set_query", 0, 0, ""}
        ] do
      assert Protocol.decode_event(encode_payload.(surface, offer, action, row, aux, query)) ==
               {:error, :malformed}
    end

    # Singleton surfaces: Home Hub (192), New Project Modal (193), and Servus. Onboarding (194).
    assert Protocol.decode_event(encode.(192, 1, "composer_focus", 0)) ==
             {:ok, {:gui_action, {:surface_action, 192, 1, "composer_focus", 0}}}

    assert Protocol.decode_event(encode.(192, 1, "composer_focus", 1)) ==
             {:ok, {:gui_action, {:surface_action, 192, 1, "composer_focus", 1}}}

    assert Protocol.decode_event(encode.(192, 1, "composer_submit", 0)) ==
             {:ok, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}

    assert Protocol.decode_event(encode.(192, 1, "composer_insert_newline", 0)) ==
             {:ok, {:gui_action, {:surface_action, 192, 1, "composer_insert_newline", 0}}}

    assert Protocol.decode_event(encode.(192, 1, "pick_model", 0)) ==
             {:ok, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}}

    assert Protocol.decode_event(encode.(192, 1, "review", 0)) ==
             {:ok, {:gui_action, {:surface_action, 192, 1, "review", 0}}}

    assert Protocol.decode_event(encode_payload.(192, 1, "composer_change", 0, 0, "Plan λ")) ==
             {:ok,
              {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Plan λ"}}}

    assert Protocol.decode_event(encode.(192, 0, "composer_submit", 0)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(192, 1, "composer_focus", 2)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(192, 1, "composer_submit", 1)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(192, 1, "pick_model", 1)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(192, 1, "review", 1)) == {:error, :malformed}

    assert Protocol.decode_event(encode_payload.(192, 0, "composer_change", 0, 0, "")) ==
             {:error, :malformed}

    assert Protocol.decode_event(encode_payload.(192, 1, "composer_change", 1, 0, "")) ==
             {:error, :malformed}

    assert Protocol.decode_event(encode_payload.(192, 1, "composer_change", 0, 1, "a")) ==
             {:ok, {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 1, "a"}}}

    assert Protocol.decode_event(encode_payload.(192, 1, "composer_change", 0, 0x1_0000_0000, "")) ==
             {:error, :malformed}

    assert Protocol.decode_event(encode.(193, 1, "submit", 0)) ==
             {:ok, {:gui_action, {:surface_action, 193, 1, "submit", 0}}}

    assert Protocol.decode_event(encode.(193, 1, "cancel", 0)) ==
             {:ok, {:gui_action, {:surface_action, 193, 1, "cancel", 0}}}

    assert Protocol.decode_event(encode_payload.(193, 1, "change", 0, 0, "~/code/app")) ==
             {:ok, {:gui_action, {:surface_action_payload, 193, 1, "change", 0, 0, "~/code/app"}}}

    assert Protocol.decode_event(encode.(193, 0, "submit", 0)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(193, 1, "submit", 1)) == {:error, :malformed}
    assert Protocol.decode_event(encode.(193, 1, "cancel", 1)) == {:error, :malformed}

    assert Protocol.decode_event(encode_payload.(193, 1, "change", 1, 0, "")) ==
             {:error, :malformed}

    assert Protocol.decode_event(encode_payload.(193, 1, "change", 0, 1, "~/a")) ==
             {:ok, {:gui_action, {:surface_action_payload, 193, 1, "change", 0, 1, "~/a"}}}

    assert Protocol.decode_event(encode_payload.(193, 1, "change", 0, 0x1_0000_0000, "")) ==
             {:error, :malformed}

    for verb <- ["next", "back", "finish", "skip", "cancel", "copy_config_preview"] do
      assert Protocol.decode_event(encode.(194, 1, verb, 0)) ==
               {:ok, {:gui_action, {:surface_action, 194, 1, verb, 0}}}

      assert Protocol.decode_event(encode.(194, 1, verb, 1)) == {:error, :malformed}
    end

    for verb <- ["set_editing_model", "custom_font_focus", "set_font_ligatures"] do
      assert Protocol.decode_event(encode.(194, 1, verb, 0)) ==
               {:ok, {:gui_action, {:surface_action, 194, 1, verb, 0}}}

      assert Protocol.decode_event(encode.(194, 1, verb, 1)) ==
               {:ok, {:gui_action, {:surface_action, 194, 1, verb, 1}}}

      assert Protocol.decode_event(encode.(194, 1, verb, 2)) == {:error, :malformed}
    end

    assert Protocol.decode_event(encode.(194, 1, "set_font_size", 0)) ==
             {:ok, {:gui_action, {:surface_action, 194, 1, "set_font_size", 0}}}

    assert Protocol.decode_event(encode.(194, 1, "set_font_size", 255)) ==
             {:ok, {:gui_action, {:surface_action, 194, 1, "set_font_size", 255}}}

    assert Protocol.decode_event(encode.(194, 1, "set_font_size", 256)) == {:error, :malformed}

    assert Protocol.decode_event(encode_payload.(194, 1, "select_step", 0, 0, "keys")) ==
             {:ok, {:gui_action, {:surface_action_payload, 194, 1, "select_step", 0, 0, "keys"}}}

    assert Protocol.decode_event(encode_payload.(194, 1, "select_step", 0, 0, "")) ==
             {:error, :malformed}

    assert Protocol.decode_event(
             encode_payload.(194, 1, "select_step", 0, 0, String.duplicate("a", 256))
           ) ==
             {:error, :malformed}

    for verb <- ["set_theme", "custom_font_change", "set_available_fonts"] do
      assert Protocol.decode_event(encode_payload.(194, 1, verb, 0, 0, "val")) ==
               {:ok, {:gui_action, {:surface_action_payload, 194, 1, verb, 0, 0, "val"}}}

      assert Protocol.decode_event(encode_payload.(194, 1, verb, 1, 0, "val")) ==
               {:error, :malformed}

      assert Protocol.decode_event(encode_payload.(194, 1, verb, 0, 1, "val")) ==
               {:error, :malformed}
    end

    for seq <- [0, 1, 0xFFFF_FFFF] do
      assert Protocol.decode_event(
               encode_payload.(194, 1, "set_font_family", 0, seq, "Fira Code")
             ) ==
               {:ok,
                {:gui_action,
                 {:surface_action_payload, 194, 1, "set_font_family", 0, seq, "Fira Code"}}}
    end

    assert Protocol.decode_event(encode_payload.(194, 1, "set_font_family", 1, 0, "Fira Code")) ==
             {:error, :malformed}

    assert Protocol.decode_event(
             encode_payload.(194, 1, "set_font_family", 0, 0x1_0000_0000, "Fira Code")
           ) ==
             {:error, :malformed}

    for offer <- [0, 2] do
      assert Protocol.decode_event(encode.(192, offer, "composer_submit", 0)) ==
               {:error, :malformed}

      assert Protocol.decode_event(encode_payload.(192, offer, "composer_change", 0, 0, "x")) ==
               {:error, :malformed}

      assert Protocol.decode_event(encode.(193, offer, "submit", 0)) == {:error, :malformed}

      assert Protocol.decode_event(encode_payload.(193, offer, "change", 0, 0, "x")) ==
               {:error, :malformed}

      assert Protocol.decode_event(encode.(194, offer, "next", 0)) == {:error, :malformed}

      assert Protocol.decode_event(encode_payload.(194, offer, "select_step", 0, 0, "keys")) ==
               {:error, :malformed}
    end

    assert Protocol.decode_event(encode.(195, 1, "next", 0)) == {:error, :malformed}

    assert Protocol.decode_event(encode_payload.(195, 1, "select_step", 0, 0, "keys")) ==
             {:error, :malformed}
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

  test "emits hide command and removes cache entry when an extension_sidebar disappears" do
    id_a = StructuredList.extension_sidebar_instance_id("ext_a")
    id_b = StructuredList.extension_sidebar_instance_id("ext_b")

    ext_a = %StructuredList{
      surface_id: :extension_sidebar,
      instance_id: id_a,
      placement: :sidebar,
      offer: 101,
      title: "Ext A",
      rows: [%Row{id: 1, title: "row a"}]
    }

    ext_b = %StructuredList{
      surface_id: :extension_sidebar,
      instance_id: id_b,
      placement: :sidebar,
      offer: 102,
      title: "Ext B",
      rows: [%Row{id: 1, title: "row b"}]
    }

    {[_, _], caches} = StructuredListEncoder.encode([ext_a, ext_b], Caches.new())
    assert Map.has_key?(caches.last_structured_lists, {:extension_sidebar, id_a})
    assert Map.has_key?(caches.last_structured_lists, {:extension_sidebar, id_b})

    {[hide_cmd], next_caches} = StructuredListEncoder.encode([ext_b], caches)
    assert <<7, ^id_a::64, 1, 0::64, _rest::binary>> = decode_envelope(hide_cmd)
    refute Map.has_key?(next_caches.last_structured_lists, {:extension_sidebar, id_a})
    assert Map.has_key?(next_caches.last_structured_lists, {:extension_sidebar, id_b})
  end

  test "edit_timeline selection change emits replace_rows = 0 with updated current_id" do
    timeline = %StructuredList{
      surface_id: :edit_timeline,
      instance_id: 0,
      placement: :strip,
      offer: 12,
      current_id: 1,
      title: "Edit Timeline",
      rows: [
        %Row{id: 1, tone: :muted, title: "lib/a.ex"},
        %Row{id: 2, tone: :muted, title: "lib/b.ex"}
      ]
    }

    {[initial_cmd], caches} = StructuredListEncoder.encode([timeline], Caches.new())

    assert <<5, 0::64, 2, 12::64, 0, 0, 0, 0::16, 0, 0::64, 1::64, _rest::binary>> =
             decode_envelope(initial_cmd)

    {[meta_cmd], _caches} =
      StructuredListEncoder.encode([%{timeline | current_id: 2}], caches)

    assert <<5, 0::64, 2, 12::64, 0, 0, 0, 0::16, 0, 0::64, 2::64, 0::64, 0::64, 0::32, 0::32,
             13::16, "Edit Timeline", 0::16, 0::16, 0, 0, 0::64, 0, 0::16, 0, 0::16, 0, 0::16,
             0::16, 0, 0, 0, 0::64, 0::32, 0::8>> = decode_envelope(meta_cmd)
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
             0::64, 0::32, 0::8>> =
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

  test "encodes Output append, no-op non-matching append, filter replace, and Install Output contiguous append" do
    raw_row = fn id, level, text ->
      %{id: id, level: level, subsystem: 0, ts_secs: 3600 + id, has_source: false, text: text}
    end

    tree = :gb_trees.insert(1, raw_row.(1, 2, "warn 1"), :gb_trees.empty())

    out_model = fn tree_in, filter_key, last_id, first_id, level_mask, selected_id ->
      %StructuredList{
        surface_id: :output,
        offer: 9,
        focused?: true,
        flags: 0x58,
        height_percent: 40,
        selected_id: selected_id,
        title: "Messages",
        first_retained_id: first_id,
        rows:
          {:output,
           %{
             rows: tree_in,
             filter: {level_mask, 255, ""},
             filter_key: filter_key,
             first_retained_id: first_id,
             last_id: last_id
           }}
      }
    end

    # Initial frame emits replace_rows = 1.
    {[cmd1], caches} =
      StructuredListEncoder.encode(
        [out_model.(tree, {9, 1, 14, 255, ""}, 1, 1, 14, 1)],
        Caches.new()
      )

    assert <<2, _::binary>> = p1 = decode_envelope(cmd1)
    assert byte_size(p1) > 0

    # Non-matching debug row (level 0) emits nothing, yet advances the cached cursor.
    tree2 = :gb_trees.insert(2, raw_row.(2, 0, "debug 2"), tree)

    {nil, caches} =
      StructuredListEncoder.encode(
        [out_model.(tree2, {9, 1, 14, 255, ""}, 2, 1, 14, 1)],
        caches
      )

    assert {:output, {9, 1, 14, 255, ""}, _meta, 2, 1} =
             caches.last_structured_lists[{:output, 0}]

    # A repeat frame at last_id 2 hits the O(1) :noop branch without scanning rows.
    assert {nil, ^caches} =
             StructuredListEncoder.encode(
               [out_model.(:not_scanned, {9, 1, 14, 255, ""}, 2, 1, 14, 1)],
               caches
             )

    # Matching row emits replace_rows = 2 with only row 3.
    tree3 = :gb_trees.insert(3, raw_row.(3, 3, "err 3\n  trace"), tree2)

    {[cmd3], caches} =
      StructuredListEncoder.encode([out_model.(tree3, {9, 1, 14, 255, ""}, 3, 1, 14, 3)], caches)

    assert replace_rows_byte(decode_envelope(cmd3)) == 2

    # Filter change within same offer emits replace_rows = 1.
    {[cmd4], caches} =
      StructuredListEncoder.encode([out_model.(tree3, {9, 1, 12, 255, ""}, 3, 1, 12, 3)], caches)

    assert replace_rows_byte(decode_envelope(cmd4)) == 1

    # Install Output contiguous append and prune overrun fallback to replace_rows = 1.
    install_model = fn first_id, lines_list, selected_id ->
      %StructuredList{
        surface_id: :install_output,
        offer: 5,
        focused?: true,
        flags: 0x2A,
        status: :working,
        status_label: "Compiling",
        selected_id: selected_id,
        title: "demo",
        footer_caption: "install output",
        first_retained_id: first_id,
        rows:
          {:install_output,
           %{first_id: first_id, count: length(lines_list), lines: :queue.from_list(lines_list)}}
      }
    end

    {[ic1], caches} = StructuredListEncoder.encode([install_model.(1, ["a", "b"], 0)], caches)
    assert replace_rows_byte(decode_envelope(ic1)) == 1

    {[ic2], caches} =
      StructuredListEncoder.encode([install_model.(1, ["a", "b", "c"], 0)], caches)

    assert replace_rows_byte(decode_envelope(ic2)) == 2

    {[ic3], caches} =
      StructuredListEncoder.encode([install_model.(1, ["a", "b", "c"], 2)], caches)

    assert replace_rows_byte(decode_envelope(ic3)) == 0

    # Pruning overrun (sent=3, first_id=6) falls back to replace_rows = 1.
    {[ic4], _caches} = StructuredListEncoder.encode([install_model.(6, ["f"], 6)], caches)
    assert replace_rows_byte(decode_envelope(ic4)) == 1
  end

  test "snapshot metadata keeps rows but same-offer content changes and empty keyframes replace them" do
    row = %Row{id: 2, title: "Original name"}
    first = %{StructuredList.hidden(:snapshot_drawer) | offer: 12, title: "First", rows: [row]}
    {seed, cache} = StructuredListEncoder.encode(first, Caches.new())
    assert <<8, 0::64, 0, 12::64, _rest::binary>> = decode_envelope(seed)
    assert replace_rows_byte(decode_envelope(seed)) == 1
    assert {nil, ^cache} = StructuredListEncoder.encode(first, cache)

    focused = %{first | focused?: true, selected_id: 2}
    {metadata, cache} = StructuredListEncoder.encode(focused, cache)
    assert replace_rows_byte(decode_envelope(metadata)) == 0

    renamed = %{focused | rows: [%{row | title: "Revised name"}]}
    {content, cache} = StructuredListEncoder.encode(renamed, cache)
    assert <<8, 0::64, 0, 12::64, _rest::binary>> = decode_envelope(content)
    assert replace_rows_byte(decode_envelope(content)) == 1

    empty = %{renamed | offer: 13, title: "Second", rows: [], selected_id: 0}
    {replacement, _cache} = StructuredListEncoder.encode(empty, cache)
    assert replace_rows_byte(decode_envelope(replacement)) == 1
    {keyframe, _cache} = StructuredListEncoder.encode(empty, Caches.new())
    assert keyframe == replacement
  end

  test "a closed snapshot drawer only sends a hide when the previous frame showed it" do
    closed = StructuredList.hidden(:snapshot_drawer)
    fresh = Caches.new()
    assert {nil, ^fresh} = StructuredListEncoder.encode([closed], fresh)

    open = %{closed | offer: 12, title: "No matching tools"}
    {[snapshot], resident} = StructuredListEncoder.encode([open], fresh)
    assert <<8, 0::64, 0, 12::64, _rest::binary>> = decode_envelope(snapshot)
    assert replace_rows_byte(decode_envelope(snapshot)) == 1

    {[hide], retired} = StructuredListEncoder.encode([closed], resident)
    assert <<8, 0::64, 0, 0::64, _rest::binary>> = decode_envelope(hide)
    assert replace_rows_byte(decode_envelope(hide)) == 1
    assert {nil, ^retired} = StructuredListEncoder.encode([closed], retired)
  end

  defp replace_rows_byte(
         <<_sid::8, _inst::64, _place::8, _offer::64, _foc::8, _flags::8, _status::8, sl::16,
           _::binary-size(sl), _hp::8, _sel::64, _cur::64, _mark::64, _anc::64, _rg::32, _ss::32,
           tl::16, _::binary-size(tl), subl::16, _::binary-size(subl), fl::16, _::binary-size(fl),
           0::8, 0::8, _bid::64, _bt::8, bl::16, _::binary-size(bl), bal::8, _::binary-size(bal),
           ball::16, _::binary-size(ball), eg::8, _::binary-size(eg), et::16, _::binary-size(et),
           ew::16, _::binary-size(ew), _es::8, _ea::8, replace_rows::8, _::binary>>
       ),
       do: replace_rows

  defp decode_rows(<<0::8>>), do: []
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
