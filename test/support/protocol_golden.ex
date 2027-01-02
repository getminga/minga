defmodule Minga.Test.ProtocolGolden do
  @moduledoc """
  Cross-language golden fixtures for the generated protocol decoders.

  Each fixture encodes a piece of fixture editor state with the production GUI
  adapter encoders (the same code path the BEAM uses to talk to frontends),
  strips the on-wire framing down to the payload unit a generated decoder
  consumes, and records the field values the decoder must produce.

  A wire contract that lands before its encoder can also supply documented
  payload units directly from the schema.

  The companion Go test `go/internal/protocol/golden_cross_lang_test.go`
  decodes each payload with the schema-generated Go decoder and compares the
  result field-by-field against the expected values here. Because both the
  payload bytes and the expected values come from the same Elixir model, any
  drift between the hand-written encoders and the generated decoders fails CI:
  exactly the structural guarantee ticket #2225 is after.

  The expected map for a fixture is keyed by schema field names. `manifest/0`
  normalizes those into the Go struct's PascalCase field names using the
  generated `Minga.Protocol.GoldenFields` metadata, so the manifest the Go test
  reads speaks the same field names the generated structs marshal to.

  Boundary coverage per family: empty payloads, typical payloads, and boundary
  payloads (max-length strings, unicode, zero-item and populated lists).
  """

  alias Minga.Frontend.Adapter.GUI.ActMenuEncoder
  alias Minga.Frontend.Adapter.GUI.AgentQueueEncoder
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.CompletionEncoder
  alias Minga.Frontend.Adapter.GUI.FocusOwnerEncoder
  alias Minga.Frontend.Adapter.GUI.PickerEncoder
  alias Minga.Frontend.Adapter.GUI.SearchStateEncoder
  alias Minga.Protocol.Encode
  alias Minga.Protocol.GoldenFields
  alias Minga.RenderModel.UI.ActMenu
  alias Minga.RenderModel.UI.ActMenu.Row, as: ActMenuRow
  alias Minga.RenderModel.UI.Completion
  alias Minga.RenderModel.UI.FocusOwner
  alias Minga.RenderModel.UI.EmptyList
  alias Minga.RenderModel.UI.EmptyList.Action
  alias Minga.RenderModel.UI.Queue
  alias Minga.RenderModel.UI.Picker
  alias Minga.RenderModel.UI.SearchState
  alias Minga.Test.ProtocolGolden.BlameColumn
  alias Minga.Test.ProtocolGolden.Messages.Surfaces

  @picker_opcode Minga.Protocol.Opcodes.gui_picker()

  @typedoc """
  One golden fixture: a human name, the generated decoder unit name (matches a
  `case` in the generated `GoldenDecode`), the payload bytes a frontend decodes,
  and the expected decoded fields keyed by schema field name.
  """
  @type fixture :: %{
          name: String.t(),
          decoder: String.t(),
          payload: binary(),
          expected: map() | [map()]
        }

  @doc """
  All golden fixtures across the covered opcode families.
  """
  @spec fixtures() :: [fixture()]
  def fixtures do
    completion_fixtures() ++
      picker_header_fixtures() ++
      picker_item_fixtures() ++
      act_menu_fixtures() ++
      picker_load_status_fixtures() ++
      picker_key_fixtures() ++
      picker_hint_fixtures() ++
      picker_query_fixtures() ++
      search_state_fixtures() ++
      focus_owner_fixtures() ++
      [Surfaces.snapshot_drawer_focus_owner_wire_fixture()] ++
      BlameColumn.unit_fixtures() ++
      queue_fixtures() ++
      surface_layout_fixtures() ++
      theme_fixtures() ++
      working_folder_fixtures() ++
      send_error_recovery_fixtures() ++
      stopping_fixtures() ++
      model_routing_fixtures() ++
      draft_attachment_items_fixtures()
  end

  @doc """
  Build the manifest the Go golden test consumes: a list of maps with the
  decoder name, base64-encoded payload, and expected fields normalized to the
  generated Go struct's PascalCase field names.
  """
  @spec manifest() :: [map()]
  def manifest do
    Enum.map(fixtures(), fn fixture ->
      %{
        "name" => fixture.name,
        "decoder" => fixture.decoder,
        "payload" => Base.encode64(fixture.payload),
        "expected" => normalize_expected(fixture.decoder, fixture.expected)
      }
    end)
  end

  # ── Expected-value normalization (schema names -> Go PascalCase) ──────────

  @spec normalize_expected(String.t(), map() | [map()]) :: map() | [map()]
  defp normalize_expected(decoder, expected) when is_list(expected) do
    # Counted-array sections decode to a bare slice; the unit metadata holds a
    # single {array} field describing the element. Normalize each element.
    [{_schema, _go, {:array, element_shape}}] = GoldenFields.fields(decoder)
    Enum.map(expected, &normalize_value(element_shape, &1))
  end

  defp normalize_expected(decoder, expected) when is_map(expected) do
    decoder
    |> GoldenFields.fields()
    |> normalize_fields(expected)
  end

  @spec normalize_fields([tuple()], map()) :: map()
  defp normalize_fields(fields, source) do
    Enum.reduce(fields, %{}, fn {schema_name, go_name, shape}, acc ->
      value = Map.fetch!(source, String.to_atom(schema_name))
      Map.put(acc, go_name, normalize_value(shape, value))
    end)
  end

  @spec normalize_value(term(), term()) :: term()
  defp normalize_value(:scalar, value), do: value
  defp normalize_value(:string, value), do: value

  defp normalize_value({:struct, fields}, value) when is_map(value),
    do: normalize_fields(fields, value)

  defp normalize_value({:array, element_shape}, values) when is_list(values),
    do: Enum.map(values, &normalize_value(element_shape, &1))

  # ── Payload extraction helpers ───────────────────────────────────────────

  # gui_completion is a custom-framed command: opcode(1) then the
  # GuiCompletionFields payload. Strip the opcode byte.
  @spec completion_payload(Completion.t()) :: binary()
  defp completion_payload(model) do
    <<_op::8, payload::binary>> = CompletionEncoder.encode_command(model)
    payload
  end

  # Extract a generated section body from its production command envelope.
  # The picker uses u32 section lengths; the other commands here use u16.
  @spec section_body(binary(), non_neg_integer()) :: binary()
  defp section_body(<<opcode::8, count::8, sections::binary>>, target_id) do
    length_bits = if opcode == @picker_opcode, do: 32, else: 16
    find_section(sections, count, target_id, length_bits)
  end

  @spec find_section(binary(), non_neg_integer(), non_neg_integer(), 16 | 32) :: binary()
  defp find_section(_data, 0, target_id, _length_bits),
    do: raise("section #{target_id} not found in encoded command")

  defp find_section(data, remaining, target_id, length_bits) do
    <<id::8, len::size(^length_bits), body::binary-size(len), rest::binary>> = data

    if id == target_id do
      body
    else
      find_section(rest, remaining - 1, target_id, length_bits)
    end
  end

  @spec picker_command(Picker.t()) :: binary()
  defp picker_command(model), do: PickerEncoder.encode_command(model)

  @spec focus_owner_fixtures() :: [fixture()]
  defp focus_owner_fixtures do
    for {name, surface, responder, surface_byte, responder_byte} <- [
          {"picker", :picker, :picker_query, 8, 1},
          {"hover", :hover_popup, :editor_view, 12, 0},
          {"empty_state", :empty_state, :editor_view, 13, 0},
          {"queue", :queue, :editor_view, 15, 0},
          {"output", :output, :editor_view, 18, 0}
        ] do
      owner = %FocusOwner{
        responder: responder,
        surface: surface,
        window_id: 70_000,
        generation: 4_294_967_295
      }

      {<<0xAA, 10::16, payload::binary-size(10)>>, _caches} =
        FocusOwnerEncoder.encode(owner, Caches.new())

      %{
        name: "focus_owner_#{name}",
        decoder: "GuiFocusOwnerFields",
        payload: payload,
        expected: %{
          responder: responder_byte,
          surface: surface_byte,
          window_id: 70_000,
          generation: 4_294_967_295
        }
      }
    end
  end

  @spec queue_fixtures() :: [fixture()]
  defp queue_fixtures do
    blank = %{glyph: "", title: "", why: "", selected: 0, actions: []}

    hidden = %{
      visible: 0,
      focused: 0,
      workspace_id: 0,
      record_id: "",
      title: "",
      summary: "",
      removed_note: "",
      selected_id: 0,
      hints: [],
      pending: [],
      removed: [],
      empty: blank
    }

    scope = %Queue{
      visible?: true,
      focused?: true,
      workspace_id: 70_000,
      record_id: "conversation",
      title: "*minga-queue*"
    }

    shown = %{
      hidden
      | visible: 1,
        focused: 1,
        workspace_id: 70_000,
        record_id: "conversation",
        title: "*minga-queue*"
    }

    row = %{
      id: 0x1_0000_0000,
      revision: 3,
      kind: :follow_up,
      label: "1",
      preview: "Review café λ\n  then λ",
      more_lines: 300,
      attachments: ["lib/retry.ex", "Image"],
      attachment_count: 2,
      send_now?: true
    }

    removed = %{
      row
      | id: 7,
        kind: :steering,
        preview: "Removed message",
        more_lines: 0,
        attachments: [],
        attachment_count: 0,
        send_now?: false
    }

    wire_row = fn row, kind ->
      row
      |> Map.drop([:send_now?])
      |> Map.merge(%{
        kind: kind,
        send_now: if(row.send_now?, do: 1, else: 0),
        attachments: Enum.map(row.attachments, &%{label: &1})
      })
    end

    next = %Action{id: "queue_return_to_composer", key: "↩", label: "Back to the composer"}

    empty = %EmptyList{
      glyph: "",
      title: "Nothing queued.",
      why: "Queued messages wait here.",
      actions: [next],
      selected: 0
    }

    close = {"q", "close", :close}
    hints = [%{key: "q", label: "close", action: 5}]

    for {name, queue, expected} <- [
          {"hidden", %Queue{}, hidden},
          {"empty", %{scope | summary: "Queue", hints: [close], empty: empty},
           %{
             shown
             | summary: "Queue",
               hints: hints,
               empty: %{
                 blank
                 | title: empty.title,
                   why: empty.why,
                   actions: [Map.from_struct(next)]
               }
           }},
          {"messages",
           %{
             scope
             | summary: "1 queued",
               removed_note: "Not sent.",
               selected_id: row.id,
               pending: [row],
               removed: [removed]
           },
           %{
             shown
             | summary: "1 queued",
               removed_note: "Not sent.",
               selected_id: row.id,
               pending: [wire_row.(row, 1)],
               removed: [wire_row.(removed, 0)]
           }}
        ] do
      <<0xAE, length::32, payload::binary-size(length)>> = AgentQueueEncoder.encode_command(queue)

      %{
        name: "agent_queue_#{name}",
        decoder: "GuiAgentQueueFields",
        payload: payload,
        expected: expected
      }
    end
  end

  # ── Fixtures: gui_completion (GuiCompletionFields) ───────────────────────

  @spec completion_fixtures() :: [fixture()]
  defp completion_fixtures do
    hidden = %Completion{visible?: false}

    typical = %Completion{
      visible?: true,
      generation: 7,
      cursor_row: 3,
      cursor_col: 7,
      selected_offset: 1,
      selected_item_id: "baz-id",
      items: [
        %Completion.Item{
          id: "foo-id",
          source: "alpha",
          kind: :function,
          label: "foo",
          detail: "bar",
          match_ranges: [%{start: 0, length: 2}]
        },
        %Completion.Item{id: "baz-id", source: "beta", kind: :module, label: "Baz", detail: ""}
      ],
      total_count: 12,
      matched_count: 4,
      incomplete?: true
    }

    unicode = %Completion{
      visible?: true,
      generation: 8,
      cursor_row: 0,
      cursor_col: 0,
      selected_offset: 0,
      items: [%Completion.Item{kind: :variable, label: "café→λ", detail: "ünïcödé"}]
    }

    empty_items = %Completion{
      visible?: true,
      generation: 9,
      cursor_row: 1,
      cursor_col: 2,
      items: []
    }

    [
      %{
        name: "completion_hidden",
        decoder: "GuiCompletionFields",
        payload: completion_payload(hidden),
        expected: %{
          visible: 0,
          cursor_row: 0,
          cursor_col: 0,
          selected_offset: 0,
          items: [],
          selected_item_id: "",
          total_count: 0,
          matched_count: 0,
          incomplete: 0,
          generation: 0
        }
      },
      %{
        name: "completion_typical",
        decoder: "GuiCompletionFields",
        payload: completion_payload(typical),
        expected: %{
          visible: 1,
          cursor_row: 3,
          cursor_col: 7,
          selected_offset: 1,
          items: [
            %{
              kind: 1,
              label: "foo",
              detail: "bar",
              id: "foo-id",
              source: "alpha",
              match_ranges: [%{start: 0, length: 2}]
            },
            %{kind: 5, label: "Baz", detail: "", id: "baz-id", source: "beta", match_ranges: []}
          ],
          selected_item_id: "baz-id",
          total_count: 12,
          matched_count: 4,
          incomplete: 1,
          generation: 7
        }
      },
      %{
        name: "completion_unicode",
        decoder: "GuiCompletionFields",
        payload: completion_payload(unicode),
        expected: %{
          visible: 1,
          cursor_row: 0,
          cursor_col: 0,
          selected_offset: 0,
          items: [
            %{kind: 3, label: "café→λ", detail: "ünïcödé", id: "", source: "", match_ranges: []}
          ],
          selected_item_id: "",
          total_count: 0,
          matched_count: 0,
          incomplete: 0,
          generation: 8
        }
      },
      %{
        name: "completion_empty_items",
        decoder: "GuiCompletionFields",
        payload: completion_payload(empty_items),
        expected: %{
          visible: 1,
          cursor_row: 1,
          cursor_col: 2,
          selected_offset: 0,
          items: [],
          selected_item_id: "",
          total_count: 0,
          matched_count: 0,
          incomplete: 0,
          generation: 9
        }
      }
    ]
  end

  # ── Fixtures: gui_picker header (GuiPickerHeader) ─────────────────────────

  @spec picker_model([Picker.item()]) :: Picker.t()
  defp picker_model(items) do
    %Picker{
      visible?: true,
      title: "Files",
      query: "rc",
      selected_index: 2,
      filtered_count: 10,
      total_count: 100,
      has_preview?: true,
      items: items,
      mode_prefix: "",
      load_status: :ready
    }
  end

  @spec picker_header_fixtures() :: [fixture()]
  defp picker_header_fixtures do
    model = %{picker_model([]) | list_revision: 42}

    [
      %{
        name: "picker_header_typical",
        decoder: "GuiPickerHeader",
        payload: section_body(picker_command(model), 0x01),
        expected: %{
          visible: 1,
          selected_index: 2,
          filtered_count: 10,
          total_count: 100,
          has_preview: 1,
          title: "Files",
          activation_generation: 0,
          list_revision: 42,
          presentation: 0
        }
      },
      %{
        name: "picker_header_empty_title",
        decoder: "GuiPickerHeader",
        payload: section_body(picker_command(%{model | title: "", has_preview?: false}), 0x01),
        expected: %{
          visible: 1,
          selected_index: 2,
          filtered_count: 10,
          total_count: 100,
          has_preview: 0,
          title: "",
          activation_generation: 0,
          list_revision: 42,
          presentation: 0
        }
      },
      %{
        name: "picker_header_switcher",
        decoder: "GuiPickerHeader",
        payload:
          section_body(
            picker_command(%{model | presentation: :switcher, has_preview?: false}),
            0x01
          ),
        expected: %{
          visible: 1,
          selected_index: 2,
          filtered_count: 10,
          total_count: 100,
          has_preview: 0,
          title: "Files",
          activation_generation: 0,
          list_revision: 42,
          presentation: 1
        }
      },
      %{
        name: "picker_header_short_no_presentation",
        decoder: "GuiPickerHeader",
        payload: <<1, 0, 2, 0, 10, 0, 100, 1, 0, 5, "Files", 0::32, 42::32>>,
        expected: %{
          visible: 1,
          selected_index: 2,
          filtered_count: 10,
          total_count: 100,
          has_preview: 1,
          title: "Files",
          activation_generation: 0,
          list_revision: 42,
          presentation: 0
        }
      },
      # A generated decoder must not read an absent optional field past its section window.
      %{
        name: "picker_header_short_no_identity",
        decoder: "GuiPickerHeader",
        # visible(1) selected(2) filtered(2) total(2) has_preview(1) title("Files")
        # The window ends before the activation generation and list revision.
        payload: <<1, 0, 2, 0, 10, 0, 100, 1, 0, 5, "Files">>,
        expected: %{
          visible: 1,
          selected_index: 2,
          filtered_count: 10,
          total_count: 100,
          has_preview: 1,
          title: "Files",
          activation_generation: 0,
          list_revision: 0,
          presentation: 0
        }
      },
      %{
        name: "picker_header_short_no_title",
        decoder: "GuiPickerHeader",
        # The window ends before the title and identity fields.
        payload: <<1, 0, 2, 0, 10, 0, 100, 1>>,
        expected: %{
          visible: 1,
          selected_index: 2,
          filtered_count: 10,
          total_count: 100,
          has_preview: 1,
          title: "",
          activation_generation: 0,
          list_revision: 0,
          presentation: 0
        }
      }
    ]
  end

  @spec picker_query_fixtures() :: [fixture()]
  defp picker_query_fixtures do
    [
      %{
        name: "picker_query_unicode",
        decoder: "GuiPickerQuery",
        payload:
          section_body(
            picker_command(%{
              picker_model([])
              | query: "λ-query",
                query_generation: 7,
                acknowledged_query_edit_seq: 11
            }),
            0x02
          ),
        expected: %{text: "λ-query", generation: 7, acknowledged_edit_seq: 11}
      },
      %{
        name: "picker_query_empty",
        decoder: "GuiPickerQuery",
        payload: section_body(picker_command(%{picker_model([]) | query: ""}), 0x02),
        expected: %{text: "", generation: 0, acknowledged_edit_seq: 0}
      }
    ]
  end

  # ── Fixtures: gui_picker items (PickerItem) ───────────────────────────────

  @spec picker_item_fixtures() :: [fixture()]
  defp picker_item_fixtures do
    # Items are the wire-shaped maps the Layer 2 builder produces (flags packed,
    # nil-vs-empty defaulted, match_positions clamped). The shell passes these
    # straight to the generated encode_picker_item/1.
    items = [
      %{
        icon_color: 0x00AABBCC,
        flags: 0,
        label: "file.ex",
        description: "desc",
        annotation: "ann",
        match_positions: [1, 4],
        activation_id: 23,
        status: "",
        status_tone: :none,
        group: "",
        subgroup: ""
      },
      %{
        # marked sets bit 1, active sets bit 3 => 0b1010 = 10; a warn status chip and a group
        icon_color: 0,
        flags: 10,
        label: "x",
        description: "",
        annotation: "★ favorite",
        match_positions: [],
        activation_id: 0,
        status: "Ready · 82%",
        status_tone: :warn,
        group: "ChatGPT",
        subgroup: ""
      }
    ]

    # Boundary fixture at the wire maximum: a full 255-entry match_positions
    # list (the value the builder produces at and above its clamp). This proves
    # the generated encode_picker_item/1 lays out a max-count u8 list correctly.
    # The 256 -> 255 clamp itself is a builder-layer concern, covered by
    # MingaEditor.RenderModel.UI.PickerBuilderTest.
    boundary_max = %{
      icon_color: 0,
      flags: 0,
      label: "bmax",
      description: "",
      annotation: "",
      match_positions: Enum.to_list(0..254),
      activation_id: 0xFFFF_FFFF,
      status: "",
      status_tone: :none,
      group: "",
      subgroup: ""
    }

    payload = section_body(picker_command(picker_model(items)), 0x03)

    [
      %{
        name: "picker_items_list",
        decoder: "GuiPickerItems",
        payload: payload,
        expected: Enum.map(items, &picker_item_expected/1)
      },
      %{
        name: "picker_items_empty",
        decoder: "GuiPickerItems",
        payload: section_body(picker_command(picker_model([])), 0x03),
        expected: []
      },
      %{
        name: "picker_items_match_positions_max",
        decoder: "GuiPickerItems",
        payload: section_body(picker_command(picker_model([boundary_max])), 0x03),
        expected: [picker_item_expected(boundary_max)]
      }
    ]
  end

  # Decoders surface the status tone as its wire byte (none 0, ready 1, warn 2, error 3, checking 4,
  # neutral 5), so the expectation carries the byte rather than the encoder's atom.
  @spec picker_item_expected(map()) :: map()
  defp picker_item_expected(item) do
    tone =
      Map.fetch!(
        %{none: 0, ready: 1, warn: 2, error: 3, checking: 4, neutral: 5},
        item.status_tone
      )

    %{item | status_tone: tone}
  end

  @spec act_menu_fixtures() :: [fixture()]
  defp act_menu_fixtures do
    keep = %ActMenuRow{
      id: 1,
      label: "Keep",
      key: "y",
      hint: "y",
      detail: "Review the whole change",
      section: "This change",
      destructive?: false
    }

    reject = %ActMenuRow{
      id: 2,
      label: "Reject",
      key: "n",
      hint: "n",
      detail: "Revert the change",
      section: "This change",
      destructive?: true
    }

    menu = %ActMenu{
      id: 4_294_967_301,
      title: "Minga's change",
      role: :minga,
      anchor: {4, 17},
      selected: keep.id,
      lead: [keep, reject],
      rows: [],
      query: ""
    }

    {<<0xB1, _shown_size::32, shown::binary>>, caches} = ActMenuEncoder.encode(menu, Caches.new())
    {<<0xB1, _hidden_size::32, hidden::binary>>, _caches} = ActMenuEncoder.encode(:hidden, caches)

    [
      %{
        name: "act_menu_review_decision",
        decoder: "GuiActMenuFields",
        payload: shown,
        expected: %{
          visible: 1,
          offer_id: menu.id,
          role: 1,
          bound_keys: 0,
          anchor_row: 4,
          anchor_column: 17,
          selected: keep.id,
          title: menu.title,
          query: "",
          rows: [],
          lead: [
            %{
              id: 1,
              key: "y",
              label: "Keep",
              hint: "y",
              detail: keep.detail,
              section: keep.section,
              destructive: 0
            },
            %{
              id: 2,
              key: "n",
              label: "Reject",
              hint: "n",
              detail: reject.detail,
              section: reject.section,
              destructive: 1
            }
          ]
        }
      },
      %{
        name: "act_menu_hidden",
        decoder: "GuiActMenuFields",
        payload: hidden,
        expected: %{
          visible: 0,
          offer_id: 0,
          role: 0,
          bound_keys: 0,
          anchor_row: 0,
          anchor_column: 0,
          selected: 0,
          title: "",
          query: "",
          lead: [],
          rows: []
        }
      }
    ]
  end

  # ── Fixtures: gui_picker load status (GuiPickerLoadStatus) ────────────────

  @spec picker_load_status_fixtures() :: [fixture()]
  defp picker_load_status_fixtures do
    [
      %{
        name: "load_status_ready",
        decoder: "GuiPickerLoadStatus",
        payload: section_body(picker_command(%{picker_model([]) | load_status: :ready}), 0x06),
        expected: %{status: 0, message: ""}
      },
      %{
        name: "load_status_loading",
        decoder: "GuiPickerLoadStatus",
        payload: section_body(picker_command(%{picker_model([]) | load_status: :loading}), 0x06),
        expected: %{status: 1, message: ""}
      },
      %{
        name: "load_status_error",
        decoder: "GuiPickerLoadStatus",
        payload:
          section_body(
            picker_command(%{picker_model([]) | load_status: {:error, "boom"}}),
            0x06
          ),
        expected: %{status: 2, message: "boom"}
      }
    ]
  end

  # ── Fixtures: gui_picker keys (GuiPickerKeys) ────────────────────────────

  @spec picker_key_fixtures() :: [fixture()]
  defp picker_key_fixtures do
    keys = [
      %{codepoint: ?j, modifiers: 0x02, preview: :next},
      %{codepoint: 57_353, modifiers: 0, preview: :next},
      %{codepoint: ?k, modifiers: 0x02, preview: :previous},
      %{codepoint: 0xF700, modifiers: 0, preview: :previous},
      %{codepoint: 27, modifiers: 0, preview: :none}
    ]

    expected =
      Enum.map(keys, fn key ->
        %{key | preview: Map.fetch!(%{none: 0, next: 1, previous: 2}, key.preview)}
      end)

    [
      %{
        name: "picker_keys_list",
        decoder: "GuiPickerKeys",
        payload: section_body(picker_command(%{picker_model([]) | keys: keys}), 0x08),
        expected: expected
      },
      %{
        name: "picker_keys_empty",
        decoder: "GuiPickerKeys",
        payload: section_body(picker_command(picker_model([])), 0x08),
        expected: []
      }
    ]
  end

  @spec picker_hint_fixtures() :: [fixture()]
  defp picker_hint_fixtures do
    hints = [{"↩", "open"}, {"⌃V", "split"}, {"⌃T", "pin"}, {"⌃J ⌃K", "move"}, {"esc", "close"}]

    [
      %{
        name: "picker_switcher_hints",
        decoder: "GuiPickerHints",
        payload:
          section_body(
            picker_command(%{picker_model([]) | presentation: :switcher, hints: hints}),
            0x0A
          ),
        expected: Enum.map(hints, fn {keys, word} -> %{keys: keys, word: word} end)
      }
    ]
  end

  # ── Fixtures: gui_search_state (GuiSearchStateFields) ─────────────────────

  @spec search_state_payload(SearchState.t()) :: binary()
  defp search_state_payload(model) do
    # gui_search_state is len16-framed: opcode(1) + payload_len(u16) + payload.
    {cmd, _caches} = SearchStateEncoder.encode(model, Caches.new())
    <<_op::8, len::16, payload::binary-size(len)>> = cmd
    payload
  end

  @spec search_state_fixtures() :: [fixture()]
  defp search_state_fixtures do
    inactive = %SearchState{active: false}

    active = %SearchState{
      active: true,
      match_count: 12,
      current_index: 3,
      query: "café λ",
      session_id: 7,
      acknowledged_edit_seq: 4,
      case_sensitive: true,
      whole_word: false,
      regex: true
    }

    [
      %{
        name: "search_state_inactive",
        decoder: "GuiSearchStateFields",
        payload: search_state_payload(inactive),
        expected: search_state_expected(inactive)
      },
      %{
        name: "search_state_active",
        decoder: "GuiSearchStateFields",
        payload: search_state_payload(active),
        expected: search_state_expected(active)
      }
    ]
  end

  # Re-derive expected fields by decoding the encoder's own bytes so the fixture
  # stays correct even if the search_state flag bit layout changes; the golden
  # test still proves the Go decoder agrees with these bytes.
  @spec search_state_expected(SearchState.t()) :: map()
  defp search_state_expected(model) do
    <<active::8, match_count::32, current_index::32, flags::8, query_len::16,
      query::binary-size(query_len), session_id::32, acknowledged_edit_seq::32, status::8>> =
      search_state_payload(model)

    %{
      active: active,
      match_count: match_count,
      current_index: current_index,
      flags: flags,
      query: query,
      session_id: session_id,
      acknowledged_edit_seq: acknowledged_edit_seq,
      status: status
    }
  end

  # ── Fixtures: gui_surface_layout placements (GuiSurfaceLayoutPlacements) ───

  # gui_surface_layout (#2219 child A) has no hand-written production encoder yet
  # (the BEAM does not emit it until child E). Its placements section is a generated
  # counted_array, so the fixture builds the section body with the generated
  # `Minga.Protocol.Encode.encode_gui_surface_layout_placements/1` — the exact
  # inverse of the generated Go/Swift placement decoder. The golden test still
  # proves cross-language agreement: the generated Elixir encoder and the generated
  # Go decoder must produce identical field values for the same bytes.
  @spec surface_layout_payload([map()]) :: binary()
  defp surface_layout_payload(placements) do
    placements
    |> Encode.encode_gui_surface_layout_placements()
    |> IO.iodata_to_binary()
  end

  @spec placement(
          non_neg_integer(),
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()},
          non_neg_integer(),
          non_neg_integer()
        ) :: map()
  defp placement(surface_id, {row, col, width, height}, z, hit_kind) do
    %{
      surface_id: surface_id,
      rect: %{row: row, col: col, width: width, height: height},
      z: z,
      hit_kind: hit_kind
    }
  end

  @spec surface_layout_fixtures() :: [fixture()]
  defp surface_layout_fixtures do
    typical = [
      placement(1, {0, 0, 80, 24}, 0, 1),
      placement(7, {2, 4, 40, 10}, 5, 2)
    ]

    # Boundary fixture at the u16 ceilings for every numeric field, proving the
    # generated decoder reads full-width values without truncation.
    boundary = [
      placement(65_535, {65_535, 65_535, 65_535, 65_535}, 65_535, 255)
    ]

    [
      %{
        name: "surface_layout_empty",
        decoder: "GuiSurfaceLayoutPlacements",
        payload: surface_layout_payload([]),
        expected: []
      },
      %{
        name: "surface_layout_typical",
        decoder: "GuiSurfaceLayoutPlacements",
        payload: surface_layout_payload(typical),
        expected: typical
      },
      %{
        name: "surface_layout_boundary_max",
        decoder: "GuiSurfaceLayoutPlacements",
        payload: surface_layout_payload(boundary),
        expected: boundary
      }
    ]
  end

  # ── Fixtures: gui_agent_chat working_folder (GuiAgentChatWorkingFolder) ────

  @spec working_folder_fixtures() :: [fixture()]
  defp working_folder_fixtures do
    scratch = %{
      kind: :scratch,
      label: "Scratch",
      path: "/Users/example/.local/share/minga/scratch/chat-42",
      detail: "Isolated scratch folder for this chat.",
      can_move: 1,
      remote_host: "",
      remote_status: :local
    }

    remote_project = %{
      kind: :project,
      label: "Project · minga",
      path: "/srv/minga",
      detail: "",
      can_move: 0,
      remote_host: "devbox",
      remote_status: :reconnecting
    }

    [
      %{
        name: "gui_agent_chat_working_folder.scratch",
        decoder: "GuiAgentChatWorkingFolder",
        payload: working_folder_payload(scratch),
        expected: %{
          kind: Encode.encode_agent_working_folder_kind(scratch.kind),
          label: scratch.label,
          path: scratch.path,
          detail: scratch.detail,
          can_move: scratch.can_move,
          remote_host: scratch.remote_host,
          remote_status: Encode.encode_agent_remote_connection_status(scratch.remote_status)
        }
      },
      %{
        name: "gui_agent_chat_working_folder.remote_project",
        decoder: "GuiAgentChatWorkingFolder",
        payload: working_folder_payload(remote_project),
        expected: %{
          kind: Encode.encode_agent_working_folder_kind(remote_project.kind),
          label: remote_project.label,
          path: remote_project.path,
          detail: remote_project.detail,
          can_move: remote_project.can_move,
          remote_host: remote_project.remote_host,
          remote_status:
            Encode.encode_agent_remote_connection_status(remote_project.remote_status)
        }
      }
    ]
  end

  @spec working_folder_payload(map()) :: binary()
  defp working_folder_payload(model) do
    model
    |> Encode.encode_gui_agent_chat_working_folder()
    |> IO.iodata_to_binary()
  end

  # ── Fixtures: gui_agent_chat send_error_recovery (GuiAgentChatSendErrorRecovery) ────

  @spec send_error_recovery_fixtures() :: [fixture()]
  defp send_error_recovery_fixtures do
    retry_idle = %{
      message_id: 42,
      offer: 0x0000_0001_0000_002A,
      kind: :retry,
      action_label: "Retry",
      pending: 0
    }

    retry_pending = %{
      message_id: 42,
      offer: 0x0000_0001_0000_002B,
      kind: :retry,
      action_label: "Retrying…",
      pending: 1
    }

    [
      %{
        name: "gui_agent_chat_send_error_recovery.retry_idle",
        decoder: "GuiAgentChatSendErrorRecovery",
        payload: send_error_recovery_payload(retry_idle),
        expected: %{
          message_id: retry_idle.message_id,
          offer: retry_idle.offer,
          kind: Encode.encode_agent_send_error_recovery_kind(retry_idle.kind),
          action_label: retry_idle.action_label,
          pending: retry_idle.pending
        }
      },
      %{
        name: "gui_agent_chat_send_error_recovery.retry_pending",
        decoder: "GuiAgentChatSendErrorRecovery",
        payload: send_error_recovery_payload(retry_pending),
        expected: %{
          message_id: retry_pending.message_id,
          offer: retry_pending.offer,
          kind: Encode.encode_agent_send_error_recovery_kind(retry_pending.kind),
          action_label: retry_pending.action_label,
          pending: retry_pending.pending
        }
      }
    ]
  end

  @spec send_error_recovery_payload(map()) :: binary()
  defp send_error_recovery_payload(model) do
    model
    |> Encode.encode_gui_agent_chat_send_error_recovery()
    |> IO.iodata_to_binary()
  end

  # ── Fixtures: gui_agent_chat stopping (GuiAgentChatStopping) ─────────

  @spec stopping_fixtures() :: [fixture()]
  defp stopping_fixtures do
    [
      %{
        name: "gui_agent_chat_stopping.idle",
        decoder: "GuiAgentChatStopping",
        payload: stopping_payload(%{pending: 0}),
        expected: %{pending: 0}
      },
      %{
        name: "gui_agent_chat_stopping.pending",
        decoder: "GuiAgentChatStopping",
        payload: stopping_payload(%{pending: 1}),
        expected: %{pending: 1}
      }
    ]
  end

  @spec stopping_payload(map()) :: binary()
  defp stopping_payload(model) do
    model
    |> Encode.encode_gui_agent_chat_stopping()
    |> IO.iodata_to_binary()
  end

  # ── Fixtures: gui_agent_chat model_routing (GuiAgentChatModelRouting) ──

  @spec model_routing_fixtures() :: [fixture()]
  defp model_routing_fixtures do
    [
      %{
        name: "gui_agent_chat_model_routing.typical",
        decoder: "GuiAgentChatModelRouting",
        payload:
          model_routing_payload(%{
            route_label: "Anthropic Messages · api.anthropic.com",
            credential_profile: "anthropic · API key (env)",
            capabilities_label: "Tools · Vision/Images · Streaming",
            context_pressure_percent: 42,
            context_pressure_high: 0,
            session_details_hint: "SPC m u"
          }),
        expected: %{
          route_label: "Anthropic Messages · api.anthropic.com",
          credential_profile: "anthropic · API key (env)",
          capabilities_label: "Tools · Vision/Images · Streaming",
          context_pressure_percent: 42,
          context_pressure_high: 0,
          session_details_hint: "SPC m u"
        }
      },
      %{
        name: "gui_agent_chat_model_routing.high_pressure",
        decoder: "GuiAgentChatModelRouting",
        payload:
          model_routing_payload(%{
            route_label: "OpenAI Codex Responses · chatgpt.com",
            credential_profile: "OAuth · openai-codex (acct_demo)",
            capabilities_label: "Tools · No images · Streaming",
            context_pressure_percent: 82,
            context_pressure_high: 1,
            session_details_hint: "SPC m u"
          }),
        expected: %{
          route_label: "OpenAI Codex Responses · chatgpt.com",
          credential_profile: "OAuth · openai-codex (acct_demo)",
          capabilities_label: "Tools · No images · Streaming",
          context_pressure_percent: 82,
          context_pressure_high: 1,
          session_details_hint: "SPC m u"
        }
      },
      %{
        name: "gui_agent_chat_model_routing.unknown_limit",
        decoder: "GuiAgentChatModelRouting",
        payload:
          model_routing_payload(%{
            route_label: "Apple Foundation Models · In-process",
            credential_profile: "Local (no credentials)",
            capabilities_label: "No tools · No images",
            context_pressure_percent: 255,
            context_pressure_high: 0,
            session_details_hint: ""
          }),
        expected: %{
          route_label: "Apple Foundation Models · In-process",
          credential_profile: "Local (no credentials)",
          capabilities_label: "No tools · No images",
          context_pressure_percent: 255,
          context_pressure_high: 0,
          session_details_hint: ""
        }
      }
    ]
  end

  @spec model_routing_payload(map()) :: binary()
  defp model_routing_payload(model) do
    model
    |> Encode.encode_gui_agent_chat_model_routing()
    |> IO.iodata_to_binary()
  end

  # ── Fixtures: gui_agent_chat draft_attachment_items (GuiAgentChatDraftAttachmentItems) ──

  @spec draft_attachment_items_fixtures() :: [fixture()]
  defp draft_attachment_items_fixtures do
    [
      %{
        name: "gui_agent_chat_draft_attachment_items.empty",
        decoder: "GuiAgentChatDraftAttachmentItems",
        payload: draft_attachment_items_payload(%{items: []}),
        expected: %{items: []}
      },
      %{
        name: "gui_agent_chat_draft_attachment_items.populated",
        decoder: "GuiAgentChatDraftAttachmentItems",
        payload:
          draft_attachment_items_payload(%{
            items: [
              %{row_id: 1, kind: :file, label: "notes.md", byte_size: 420},
              %{row_id: 2, kind: :selection, label: "lib/app.ex:1-12", byte_size: 312}
            ]
          }),
        expected: %{
          items: [
            %{row_id: 1, kind: 2, label: "notes.md", byte_size: 420},
            %{row_id: 2, kind: 0, label: "lib/app.ex:1-12", byte_size: 312}
          ]
        }
      }
    ]
  end

  @spec draft_attachment_items_payload(map()) :: binary()
  defp draft_attachment_items_payload(model) do
    model
    |> Encode.encode_gui_agent_chat_draft_attachment_items()
    |> IO.iodata_to_binary()
  end

  # gui_theme is a header-only command_fields unit (only color_count is modeled
  # in the schema), so there is no top-level golden decoder for the color list;
  # canonical adapter tests cover BEAM theme bytes and frontend decoder tests
  # cover cross-language decoding. No cross-language fixture is emitted here.
  @spec theme_fixtures() :: [fixture()]
  defp theme_fixtures, do: []
end
