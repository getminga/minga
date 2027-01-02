defmodule Minga.Test.ProtocolGolden.Messages.Surfaces do
  @moduledoc """
  Message golden fixtures for the schema-generated `beam_to_frontend` opcodes whose schema entry describes the whole payload (#5508): completion, the picker, the gutter and its separator, Git status, search state, surface layout, focus owner, the drawers, the agent queue, subagent peek, the act menu and Review.

  `Minga.Test.ProtocolGolden` covers these opcodes as payload units with the framing stripped. These fixtures are the whole commands, in their populated form, as the production encoder writes them, described with the schema through `Minga.Test.ProtocolGolden.Schema`, so the expected values use the names a generated decoder reads.
  """

  import Minga.Test.ProtocolGolden.Wire

  alias Minga.Frontend.Adapter.GUI.ActMenuEncoder
  alias Minga.Frontend.Adapter.GUI.AgentQueueEncoder
  alias Minga.Frontend.Adapter.GUI.AssetEncoder
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.CompletionEncoder
  alias Minga.Frontend.Adapter.GUI.FocusOwnerEncoder
  alias Minga.Frontend.Adapter.GUI.GutterSeparatorEncoder
  alias Minga.Frontend.Adapter.GUI.PickerEncoder
  alias Minga.Frontend.Adapter.GUI.SearchStateEncoder
  alias Minga.Frontend.Adapter.GUI.SubagentPeekEncoder
  alias Minga.Frontend.Adapter.GUI.SurfaceLayoutEncoder
  alias Minga.Frontend.Adapter.GUI.TaskReviewEncoder
  alias Minga.Frontend.Adapter.GUI.TasksDrawerEncoder
  alias Minga.Frontend.Adapter.GUI.WindowEncoder
  alias Minga.RenderModel.UI.ActMenu
  alias Minga.RenderModel.UI.ActMenu.Row, as: ActMenuRow
  alias Minga.RenderModel.UI.Completion
  alias Minga.RenderModel.UI.EmptyList
  alias Minga.RenderModel.UI.EmptyList.Action
  alias Minga.RenderModel.UI.FocusOwner
  alias Minga.RenderModel.UI.GutterSeparator
  alias Minga.RenderModel.UI.Picker
  alias Minga.RenderModel.UI.Queue
  alias Minga.RenderModel.UI.SearchState
  alias Minga.RenderModel.UI.SubagentPeek
  alias Minga.RenderModel.UI.TaskReview
  alias Minga.RenderModel.UI.TasksDrawer
  alias Minga.RenderModel.Window, as: RenderWindow
  alias Minga.RenderModel.Window.Gutter
  alias Minga.RenderModel.Window.GutterEntry
  alias Minga.Test.ProtocolGolden.Messages
  alias Minga.Test.ProtocolGolden.Schema

  @invalid_utf8 <<"bad ", 0xFF, 0xFE, " text ", 0xC0>>

  # Design-token state bytes (`Minga.Design.Tokens.state_wire/1`).
  @working 1
  @needs_you 2
  @failed 5
  @done 6

  @spec fixtures() :: [Messages.fixture()]
  def fixtures do
    completion_fixtures() ++
      picker_fixtures() ++
      gutter_separator_fixtures() ++
      gutter_fixtures() ++
      search_state_fixtures() ++
      surface_layout_fixtures() ++
      sidebar_layout_context_fixtures() ++
      focus_owner_fixtures() ++
      tasks_drawer_fixtures() ++
      agent_queue_fixtures() ++
      subagent_peek_fixtures() ++
      act_menu_fixtures() ++
      structured_list_fixtures() ++
      popover_card_fixtures() ++
      header_bar_fixtures() ++
      new_project_modal_fixtures() ++
      onboarding_fixtures() ++
      task_review_fixtures() ++
      asset_channel_fixtures()
  end

  # ── asset_put / asset_release / gui_inline_object_assets / preview ────────

  defp asset_channel_fixtures do
    sha = String.duplicate("a", 64)
    sample_bytes = <<137, 80, 78, 71, 13, 10, 26, 10>>

    entry = %{
      object_id: 1,
      sha256: sha,
      media_type: "image/png",
      byte_size: 412_000,
      filename: "shot.png"
    }

    [
      Messages.inbound(
        "asset_put",
        "chunk",
        AssetEncoder.encode_asset_put(sha, 16, 0, "image/png", sample_bytes),
        Schema.command_fields("asset_put", %{
          sha256: sha,
          total_bytes: 16,
          offset: 0,
          media_type: "image/png",
          data: sample_bytes
        })
      ),
      Messages.inbound(
        "asset_release",
        "sha",
        AssetEncoder.encode_asset_release(sha),
        Schema.command_fields("asset_release", %{sha256: sha})
      ),
      Messages.inbound(
        "gui_inline_object_assets",
        "populated",
        AssetEncoder.encode_inline_object_assets(65_534, [entry]),
        Schema.command_fields("gui_inline_object_assets", %{
          window_id: 65_534,
          entries: [entry]
        })
      ),
      Messages.inbound(
        "gui_inline_object_preview",
        "open",
        AssetEncoder.encode_inline_object_preview(65_534, 1),
        Schema.command_fields("gui_inline_object_preview", %{
          window_id: 65_534,
          object_id: 1
        })
      ),
      Messages.inbound(
        "gui_inline_object_preview",
        "dismiss",
        AssetEncoder.encode_inline_object_preview(65_534, 0),
        Schema.command_fields("gui_inline_object_preview", %{
          window_id: 65_534,
          object_id: 0
        })
      ),
      Messages.inbound(
        "gui_message_images",
        "transcript_populated",
        AssetEncoder.encode_message_images(0, [
          %{
            message_id: 42,
            images: [
              %{
                start_byte: 12,
                end_byte: 21,
                label: "[Image 1]",
                filename: "before.png",
                media_type: "image/png",
                byte_size: 4096,
                sha256: String.duplicate("a", 64),
                available: 1
              },
              %{
                start_byte: 26,
                end_byte: 35,
                label: "[Image 2]",
                filename: "after.png",
                media_type: "image/png",
                byte_size: 2048,
                sha256: "",
                available: 0
              }
            ]
          }
        ]),
        Schema.command_fields("gui_message_images", %{
          surface: 0,
          entries: [
            %{
              message_id: 42,
              images: [
                %{
                  start_byte: 12,
                  end_byte: 21,
                  label: "[Image 1]",
                  filename: "before.png",
                  media_type: "image/png",
                  byte_size: 4096,
                  sha256: String.duplicate("a", 64),
                  available: 1
                },
                %{
                  start_byte: 26,
                  end_byte: 35,
                  label: "[Image 2]",
                  filename: "after.png",
                  media_type: "image/png",
                  byte_size: 2048,
                  sha256: "",
                  available: 0
                }
              ]
            }
          ]
        })
      ),
      Messages.inbound(
        "gui_message_images",
        "queue_empty",
        AssetEncoder.encode_message_images(1, []),
        Schema.command_fields("gui_message_images", %{
          surface: 1,
          entries: []
        })
      )
    ]
  end

  @spec encoded({binary() | nil, Caches.t()}) :: binary()
  defp encoded({bytes, _caches}) when is_binary(bytes), do: bytes

  defp blank_empty, do: %{glyph: "", title: "", why: "", selected: 0, actions: []}

  defp next_action,
    do: %Action{id: "open_file", key: "SPC f f", label: "Open a file"}

  defp empty_list do
    %EmptyList{
      glyph: "○",
      title: "Nothing here.",
      why: "Nothing matched “λ”.",
      actions: [next_action()],
      selected: 0
    }
  end

  defp empty_value(%EmptyList{} = e) do
    %{
      glyph: e.glyph,
      title: e.title,
      why: e.why,
      selected: e.selected,
      actions: for(a <- e.actions, do: %{id: a.id, key: a.key, label: a.label})
    }
  end

  # ── gui_completion ────────────────────────────────────────────────────────

  @completion_kinds %{function: 1, variable: 3, module: 5}

  defp completion_fixtures do
    items = [
      %Completion.Item{
        id: "foo-id",
        source: "lsp",
        kind: :function,
        label: "foo",
        detail: "foo(arg)",
        match_ranges: [%{start: 0, length: 2}, %{start: 3, length: 1}]
      },
      %Completion.Item{
        id: "café-λ",
        source: "buffer",
        kind: :variable,
        label: "café→λ",
        detail: @invalid_utf8
      },
      %Completion.Item{id: "", source: "", kind: :module, label: "Baz", detail: ""}
    ]

    cases = [
      {"hidden", %Completion{visible?: false}},
      {"typical",
       %Completion{
         visible?: true,
         generation: 0xFFFF_FFFF,
         cursor_row: 0xFFFF,
         cursor_col: 7,
         selected_offset: 1,
         selected_item_id: "café-λ",
         items: items,
         total_count: 0xFFFF_FFFF,
         matched_count: 3,
         incomplete?: true
       }},
      {"empty_items", %Completion{visible?: true, generation: 9, cursor_row: 1, cursor_col: 2}}
    ]

    for {label, model} <- cases do
      value =
        case model.visible? do
          false ->
            %{visible: 0}

          true ->
            %{
              visible: 1,
              cursor_row: model.cursor_row,
              cursor_col: model.cursor_col,
              selected_offset: model.selected_offset,
              items:
                for i <- model.items do
                  %{
                    kind: Map.fetch!(@completion_kinds, i.kind),
                    label: i.label,
                    detail: i.detail,
                    id: i.id,
                    source: i.source,
                    match_ranges: i.match_ranges
                  }
                end,
              selected_item_id: model.selected_item_id,
              total_count: model.total_count,
              matched_count: model.matched_count,
              incomplete: if(model.incomplete?, do: 1, else: 0),
              generation: model.generation
            }
        end

      Messages.inbound(
        "gui_completion",
        label,
        CompletionEncoder.encode_command(model),
        Schema.command_fields("gui_completion", value)
      )
    end
  end

  # ── gui_picker ────────────────────────────────────────────────────────────

  defp picker_fixtures do
    items = [
      %{
        icon_color: 0xAABBCC,
        flags: 10,
        label: "file.ex",
        description: "lib",
        annotation: "★ favorite",
        match_positions: [1, 4],
        activation_id: 23,
        status: "Ready · 82%",
        status_tone: :warn,
        group: "ChatGPT",
        subgroup: "λ"
      },
      %{
        icon_color: 0,
        flags: 0,
        label: @invalid_utf8,
        description: "",
        annotation: "",
        match_positions: Enum.to_list(0..254),
        activation_id: 0xFFFF_FFFF,
        status: "",
        status_tone: :none,
        group: "",
        subgroup: ""
      }
    ]

    keys = [
      %{codepoint: ?j, modifiers: 0x02, preview: :next},
      %{codepoint: ?k, modifiers: 0x02, preview: :previous},
      %{codepoint: 27, modifiers: 0, preview: :none}
    ]

    base = %Picker{
      visible?: true,
      title: "Files",
      query: "λ-query",
      query_generation: 7,
      acknowledged_query_edit_seq: 11,
      selected_index: 1,
      filtered_count: 2,
      total_count: 100,
      has_preview?: true,
      activation_generation: 5,
      list_revision: 42,
      items: items,
      keys: keys,
      mode_prefix: ">",
      load_status: :ready,
      enter_selects?: true
    }

    cases = [
      {"hidden", %Picker{visible?: false}},
      {"typical", base},
      {"empty_state_and_error",
       %{
         base
         | items: [],
           keys: [],
           load_status: {:error, "boom λ"},
           empty: empty_list(),
           list_keys?: true,
           hints: [{"↩", "open"}],
           enter_selects?: false
       }},
      {"switcher_hints",
       %{
         base
         | presentation: :switcher,
           has_preview?: false,
           load_status: :loading,
           hints: [{"↩", "open"}, {"⌃J ⌃K", "move"}, {"esc", "close"}]
       }},
      {"presentation",
       %{
         base
         | row_layout: :aligned_rail,
           label_style: :monospaced,
           placeholder: "Search commands…"
       }}
    ]

    encoded_cases =
      for {label, model} <- cases do
        Messages.inbound(
          "gui_picker",
          label,
          picker_bytes(model),
          sections(32, picker_sections(model))
        )
      end

    encoded_cases ++ [picker_columns_and_group_notices_fixture(base)]
  end

  # encode_command/1 ends with the picker's gui_picker_preview command; the fixture is the picker alone. With no preview lines that command is `0x7D, 0`.
  defp picker_bytes(%Picker{} = model) do
    full = PickerEncoder.encode_command(%{model | preview_lines: nil})
    size = byte_size(full) - 2
    <<picker::binary-size(^size), 0x7D, 0>> = full
    picker
  end

  @tones %{none: 0, ready: 1, warn: 2, error: 3, checking: 4, neutral: 5}
  @previews %{none: 0, next: 1, previous: 2}
  @row_layouts %{inline: 0, aligned_rail: 1, aligned_value_rail: 2}
  @label_styles %{proportional: 0, monospaced: 1}

  defp picker_columns_and_group_notices_fixture(%Picker{} = base) do
    grouped_items = [
      %{
        icon_color: 0,
        flags: 0,
        label: "Default (recommended)",
        description: "",
        annotation: "",
        match_positions: [],
        activation_id: 0,
        status: "",
        status_tone: :none,
        group: "Subscription",
        subgroup: ""
      },
      %{
        icon_color: 0,
        flags: 0,
        label: "Fast",
        description: "",
        annotation: "",
        match_positions: [],
        activation_id: 0,
        status: "",
        status_tone: :none,
        group: "Subscription",
        subgroup: ""
      },
      %{
        icon_color: 0x33AA77,
        flags: 8,
        label: "Standard",
        description: "Provider",
        annotation: "★ favorite",
        match_positions: [0, 1],
        activation_id: 42,
        status: "Ready",
        status_tone: :ready,
        group: "API Key",
        subgroup: ""
      }
    ]

    model = %{
      base
      | title: "Models and connections",
        query: "",
        selected_index: 2,
        filtered_count: 3,
        total_count: 3,
        has_preview?: false,
        items: grouped_items,
        mode_prefix: ""
    }

    item_columns = [
      %{item_index: 0, primary: "", secondary: "200K", tertiary: "Low–High"},
      %{item_index: 1, primary: "$1 / $5", secondary: "", tertiary: "Low"},
      %{item_index: 2, primary: "$3 / $15", secondary: "1M", tertiary: "Low–Max"}
    ]

    group_notices = [
      %{
        group: "Subscription",
        status: "Unavailable",
        status_tone: Map.fetch!(@tones, :warn),
        message: "Sign in to restore access"
      }
    ]

    body =
      sections(
        32,
        picker_sections(model) ++
          [
            Schema.section_entry("gui_picker", "item_columns", item_columns),
            Schema.section_entry("gui_picker", "group_notices", group_notices)
          ]
      )

    Messages.documented_inbound("gui_picker", "columns_and_group_notices", body)
  end

  defp picker_sections(%Picker{visible?: false}), do: []

  defp picker_sections(%Picker{} = m) do
    switcher_hints? = m.presentation == :switcher and m.empty == nil

    presentation? =
      m.row_layout != :inline or m.label_style != :proportional or m.placeholder != "Filter…"

    hints = for {keys, word} <- m.hints, do: %{keys: keys, word: word}

    load_status =
      case m.load_status do
        :ready -> %{status: 0}
        :loading -> %{status: 1}
        {:error, message} -> %{status: 2, message: message}
      end

    [
      Schema.section_entry("gui_picker", "header", %{
        visible: 1,
        selected_index: m.selected_index,
        filtered_count: m.filtered_count,
        total_count: m.total_count,
        has_preview: if(m.has_preview?, do: 1, else: 0),
        title: m.title,
        activation_generation: m.activation_generation,
        list_revision: m.list_revision,
        presentation: if(m.presentation == :switcher, do: 1, else: 0)
      }),
      Schema.section_entry("gui_picker", "query", %{
        text: m.query,
        generation: m.query_generation,
        acknowledged_edit_seq: m.acknowledged_query_edit_seq
      }),
      Schema.section_entry(
        "gui_picker",
        "items",
        for(i <- m.items, do: %{i | status_tone: Map.fetch!(@tones, i.status_tone)})
      ),
      Schema.section_entry("gui_picker", "mode_prefix", %{text: m.mode_prefix}),
      Schema.section_entry("gui_picker", "load_status", load_status)
    ] ++
      if(m.empty,
        do: [
          Schema.section_entry("gui_picker", "empty", %{
            empty: empty_value(m.empty),
            list_keys: if(m.list_keys?, do: 1, else: 0),
            hints: hints
          })
        ],
        else: []
      ) ++
      [
        Schema.section_entry(
          "gui_picker",
          "keys",
          for(k <- m.keys, do: %{k | preview: Map.fetch!(@previews, k.preview)})
        ),
        Schema.section_entry("gui_picker", "enter_selection", %{
          selects: if(m.enter_selects?, do: 1, else: 0)
        })
      ] ++
      if(switcher_hints?, do: [Schema.section_entry("gui_picker", "hints", hints)], else: []) ++
      if(presentation?,
        do: [
          Schema.section_entry("gui_picker", "picker_presentation", %{
            row_layout: Map.fetch!(@row_layouts, m.row_layout),
            label_style: Map.fetch!(@label_styles, m.label_style),
            placeholder: m.placeholder
          })
        ],
        else: []
      )
  end

  # ── gui_gutter_sep ────────────────────────────────────────────────────────

  defp gutter_separator_fixtures do
    for {label, col, color} <- [{"typical", 6, 0x3E4451}, {"max", 0xFFFF, 0xFFFFFF}] do
      Messages.inbound(
        "gui_gutter_sep",
        label,
        encoded(
          GutterSeparatorEncoder.encode(
            %GutterSeparator{col: col, color_rgb: color},
            Caches.new()
          )
        ),
        Schema.command_fields("gui_gutter_sep", %{col: col, bg: color})
      )
    end
  end

  # ── gui_gutter ────────────────────────────────────────────────────────────

  @display_types %{normal: 0, fold_start: 1, fold_continuation: 2, wrap_continuation: 3}
  @sign_types %{none: 0, git_added: 1, git_modified: 2, git_deleted: 3, annotation: 8}

  defp gutter_fixtures do
    entries = [
      %GutterEntry{buf_line: 0, display_type: :normal, sign_type: :git_added},
      %GutterEntry{
        buf_line: 1,
        display_type: :fold_start,
        sign_type: :git_modified,
        fold_end_line: 9
      },
      %GutterEntry{buf_line: 9, display_type: :fold_continuation, sign_type: :git_deleted},
      %GutterEntry{buf_line: 10, display_type: :wrap_continuation, sign_type: :none},
      %GutterEntry{
        buf_line: 0xFFFF_FFFE,
        display_type: :normal,
        sign_type: :annotation,
        sign_fg: 0xE06C75,
        sign_text: "λ"
      }
    ]

    gutter = %Gutter{
      window_id: 3,
      content_row: 2,
      content_col: 0,
      content_height: 24,
      is_active: true,
      content_width: 6,
      cursor_line: 7,
      line_number_style: :relative,
      line_number_width: 4,
      sign_col_width: 2,
      entries: entries,
      cursor_diagnostic: "undefined function café/0",
      diagnostic_overview: {9, [{0, :error}, {5, :warning}, {7, :info}, {12, :hint}]},
      review_marks: %{10 => :removed, 0xFFFF_FFFF_FFFF_FFFF => :added}
    }

    regions = [
      {:text, 4, {1, 0}, 3},
      {:gap, 4, {5, 2}},
      {:kept, {6, 0}, 6},
      {:you, {7, 1}, 8},
      {:shared, {9, 0}, 9}
    ]

    resident = %{
      gutter
      | entries: %Gutter.ResidentRows{
          content_epoch: 0xFFFF_FFFF,
          line_count: 1200,
          overrides: Enum.take(entries, 2)
        },
        cursor_diagnostic: nil,
        review_marks: %{}
    }

    cases = [
      {"windowed_snapshot", gutter, {:snapshot, 3, regions, %{4 => "Task λ", 2 => "Task 2"}},
       {:snapshot, 9, elem(gutter.diagnostic_overview, 1)}},
      {"resident_patch", resident,
       {:patch, 3, 4, [{:text, 5, {2, 0}, 2}], [{:gap, 4, {5, 2}}], {:replace, %{}}},
       {:retain, 9}},
      {"resident_retain", %{resident | diagnostic_overview: nil}, {:retain, 4}, :absent}
    ]

    for {label, g, authorship, overview} <- cases do
      window = %RenderWindow{
        window_id: 3,
        content_kind: :buffer,
        rect: {2, 0, 80, 24},
        rows: [],
        cursor_row: 0,
        cursor_col: 0,
        cursor_shape: :block,
        gutter: g
      }

      {commands, _metrics} =
        WindowEncoder.encode_frame_metadata_with_metrics(window, false, authorship, overview)

      [command] = Enum.filter(commands, &match?(<<0x7B, _::binary>>, &1))

      Messages.inbound(
        "gui_gutter",
        label,
        command,
        sections(16, gutter_sections(g, authorship, overview))
      )
    end
  end

  defp gutter_sections(%Gutter{} = g, authorship, overview) do
    [
      Schema.section_entry("gui_gutter", "window", %{
        window_id: g.window_id,
        content_row: g.content_row,
        content_col: g.content_col,
        content_height: g.content_height,
        is_active: if(g.is_active, do: 1, else: 0),
        content_width: g.content_width
      }),
      Schema.section_entry("gui_gutter", "config", %{
        cursor_line: g.cursor_line,
        line_number_style:
          Map.fetch!(%{hybrid: 0, absolute: 1, relative: 2, none: 3}, g.line_number_style),
        line_number_width: g.line_number_width,
        sign_col_width: g.sign_col_width
      })
    ] ++
      gutter_entry_sections(g.entries) ++
      authorship_sections(authorship) ++
      if(g.cursor_diagnostic,
        do: [
          Schema.section_entry("gui_gutter", "cursor_diagnostic", %{message: g.cursor_diagnostic})
        ],
        else: []
      ) ++
      overview_sections(overview) ++
      if(map_size(g.review_marks) > 0,
        do: [
          Schema.section_entry(
            "gui_gutter",
            "review_marks",
            for(
              {id, kind} <- Enum.sort(g.review_marks),
              do: %{row_id: id, kind: if(kind == :removed, do: 1, else: 2)}
            )
          )
        ],
        else: []
      )
  end

  defp gutter_entry_sections(%Gutter.ResidentRows{} = rows) do
    [
      Schema.section_entry("gui_gutter", "resident", %{
        content_epoch: rows.content_epoch,
        line_count: rows.line_count,
        retain_overrides: 0
      }),
      Schema.section_entry(
        "gui_gutter",
        "resident_overrides",
        Enum.map(rows.overrides, &gutter_entry/1)
      )
    ]
  end

  defp gutter_entry_sections(entries),
    do: [Schema.section_entry("gui_gutter", "entries", Enum.map(entries, &gutter_entry/1))]

  defp gutter_entry(%GutterEntry{} = e) do
    base = %{
      buf_line: e.buf_line,
      display_type: Map.fetch!(@display_types, e.display_type),
      sign_type: Map.fetch!(@sign_types, e.sign_type),
      fold_end_line: e.fold_end_line
    }

    case e.sign_type do
      :annotation -> Map.merge(base, %{sign_fg: e.sign_fg, sign_text: e.sign_text})
      _ -> base
    end
  end

  defp authorship_sections(:absent), do: []

  defp authorship_sections({:snapshot, revision, regions, labels}) do
    [
      Schema.section_entry("gui_gutter", "authorship", %{
        kind: 0,
        base_revision: 0,
        revision: revision
      }),
      Schema.section_entry("gui_gutter", "authorship_added", Enum.map(regions, &region/1))
    ] ++ label_sections(labels)
  end

  defp authorship_sections({:retain, revision}),
    do: [
      Schema.section_entry("gui_gutter", "authorship", %{
        kind: 1,
        base_revision: revision,
        revision: revision
      })
    ]

  defp authorship_sections({:patch, base, revision, added, removed, {:replace, labels}}) do
    [
      Schema.section_entry("gui_gutter", "authorship", %{
        kind: 2,
        base_revision: base,
        revision: revision
      }),
      Schema.section_entry("gui_gutter", "authorship_added", Enum.map(added, &region/1)),
      Schema.section_entry("gui_gutter", "authorship_removed", Enum.map(removed, &region/1)),
      Schema.section_entry("gui_gutter", "authorship_labels", label_values(labels))
    ]
  end

  defp label_sections(labels) when map_size(labels) == 0, do: []

  defp label_sections(labels),
    do: [Schema.section_entry("gui_gutter", "authorship_labels", label_values(labels))]

  defp label_values(labels),
    do: for({unit, label} <- Enum.sort(labels), do: %{unit: unit, label: label})

  defp region({:text, unit, {line, column}, last}), do: region(0, unit, line, column, last)
  defp region({:gap, unit, {line, column}}), do: region(1, unit, line, column, line)
  defp region({:kept, {line, column}, last}), do: region(2, 0, line, column, last)
  defp region({:you, {line, column}, last}), do: region(3, 0, line, column, last)
  defp region({:shared, {line, column}, last}), do: region(4, 0, line, column, last)

  defp region(role, unit, line, column, last),
    do: %{role: role, unit: unit, first_line: line, first_column: column, last_line: last}

  defp overview_sections(:absent), do: []

  defp overview_sections({:retain, revision}),
    do: [
      Schema.section_entry("gui_gutter", "diagnostic_overview", %{revision: revision, retain: 1})
    ]

  defp overview_sections({:snapshot, revision, marks}) do
    severities = %{error: 0, warning: 1, info: 2, hint: 3}

    [
      Schema.section_entry("gui_gutter", "diagnostic_overview", %{revision: revision, retain: 0}),
      Schema.section_entry(
        "gui_gutter",
        "diagnostic_overview_marks",
        for(
          {line, severity} <- marks,
          do: %{line: line, severity: Map.fetch!(severities, severity)}
        )
      )
    ]
  end

  # ── gui_search_state ──────────────────────────────────────────────────────

  defp search_state_fixtures do
    active = %SearchState{
      active: true,
      match_count: 0xFFFF_FFFF,
      current_index: 3,
      query: "café λ",
      session_id: 7,
      acknowledged_edit_seq: 4,
      replace_mode: true,
      case_sensitive: true,
      whole_word: true,
      regex: true,
      status: :rebuilding
    }

    for {label, model, value} <- [
          {"inactive", %SearchState{active: false},
           %{
             active: 0,
             match_count: 0,
             current_index: 0,
             # Searches are case-sensitive by default.
             flags: 0x02,
             query: "",
             session_id: 0,
             acknowledged_edit_seq: 0,
             status: 0
           }},
          {"every_flag", active,
           %{
             active: 1,
             match_count: 0xFFFF_FFFF,
             current_index: 3,
             flags: 0x0F,
             query: "café λ",
             session_id: 7,
             acknowledged_edit_seq: 4,
             status: 2
           }}
        ] do
      Messages.inbound(
        "gui_search_state",
        label,
        encoded(SearchStateEncoder.encode(model, Caches.new())),
        Schema.command_fields("gui_search_state", value)
      )
    end
  end

  # ── gui_surface_layout ────────────────────────────────────────────────────

  defp surface_layout_fixtures do
    placement = fn surface_id, {row, col, width, height}, z, hit_kind ->
      %{
        surface_id: surface_id,
        rect: %{row: row, col: col, width: width, height: height},
        z: z,
        hit_kind: hit_kind
      }
    end

    for {label, placements} <- [
          {"empty", []},
          {"typical",
           [
             placement.(1, {0, 0, 80, 24}, 0, 1),
             placement.(7, {2, 4, 40, 10}, 5, 2),
             placement.(0xFFFF, {0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF}, 0xFFFF, 255)
           ]}
        ] do
      Messages.inbound(
        "gui_surface_layout",
        label,
        SurfaceLayoutEncoder.encode_command(placements),
        sections(16, [Schema.section_entry("gui_surface_layout", "placements", placements)])
      )
    end
  end

  defp sidebar_layout_context_fixtures do
    [
      Messages.documented_inbound(
        "gui_sidebar_layout_context",
        "pre_sidebar_fit",
        Schema.command_fields("gui_sidebar_layout_context", %{
          window_token: 0x1_0000_0001,
          layout_epoch: 3
        })
      )
    ]
  end

  # ── gui_focus_owner ───────────────────────────────────────────────────────

  defp focus_owner_fixtures do
    for {label, surface, responder, surface_byte, responder_byte} <- [
          {"picker_query", :picker, :picker_query, 8, 1},
          {"quickfix", :quickfix, :editor_view, 19, 0}
        ] do
      owner = %FocusOwner{
        responder: responder,
        surface: surface,
        window_id: 70_000,
        generation: 0xFFFF_FFFF
      }

      Messages.inbound(
        "gui_focus_owner",
        label,
        encoded(FocusOwnerEncoder.encode(owner, Caches.new())),
        Schema.command_fields("gui_focus_owner", %{
          responder: responder_byte,
          surface: surface_byte,
          window_id: 70_000,
          generation: 0xFFFF_FFFF
        })
      )
    end ++
      [
        # Surface 20, the install output drawer, with the editor-view responder (docs/GUI_PROTOCOL.md, 0xBA). From the docs: the BEAM does not name this surface yet.
        Messages.documented_inbound(
          "gui_focus_owner",
          "install_output",
          Schema.command_fields("gui_focus_owner", %{
            responder: 0,
            surface: 20,
            window_id: 70_000,
            generation: 0
          })
        )
      ]
  end

  @doc "The reserved snapshot drawer focus owner for the generated wire codec, not committed chrome."
  @spec snapshot_drawer_focus_owner_wire_fixture() :: Minga.Test.ProtocolGolden.fixture()
  def snapshot_drawer_focus_owner_wire_fixture do
    fields = %{responder: 0, surface: 21, window_id: 70_000, generation: 0}

    fixture =
      Messages.documented_inbound(
        "gui_focus_owner",
        "snapshot_drawer",
        Schema.command_fields("gui_focus_owner", fields)
      )

    <<0xAA, 10::16, payload::binary-size(10)>> = fixture.payload
    %{name: fixture.name, decoder: "GuiFocusOwnerFields", payload: payload, expected: fields}
  end

  # ── gui_tasks_drawer ──────────────────────────────────────────────────────

  defp tasks_drawer_fixtures do
    rows = [
      %TasksDrawer.Row{
        id: "t-1",
        title: "Refactor λ parser",
        depth: 0,
        state: :needs_you,
        words: "needs you",
        age: "2m",
        detail: ["Create lib/a.ex?", "café"],
        actions: [{"y", "Approve once"}, {"n", "Reject"}],
        approval_offer: 0xFFFF_FFFF_FFFF_FFFF,
        selected?: true
      },
      %TasksDrawer.Row{
        id: "t-2",
        title: @invalid_utf8,
        depth: 1,
        last?: true,
        state: :working,
        words: "working",
        age: "10s"
      },
      %TasksDrawer.Row{id: "t-3", title: "Stateless", depth: 2}
    ]

    shown = %TasksDrawer{
      visible?: true,
      focused?: true,
      note: "Messages hidden · q returns",
      counts: [{:working, 1}, {:needs_you, 1}, {:failed, 0xFFFF}, {:done, 2}],
      rows: rows,
      hints: [{"↩", "open"}, {"q", "close"}],
      view: :diff,
      view_title: "lib/a.ex",
      view_lines: ["+defmodule A do", "+end"],
      view_numbers: [1, 2],
      view_offset: 1,
      key_offer: 77,
      prompt: "Create lib/a.ex?"
    }

    cases = [
      {"hidden", TasksDrawer.hidden(),
       %{
         visible: 0,
         focused: 0,
         name: "",
         title: "",
         note: "",
         counts: [],
         hints: [],
         rows: [],
         view: 0,
         view_title: "",
         view_lines: [],
         view_offset: 0,
         prompt: "",
         has_empty: 0,
         empty: blank_empty(),
         key_offer: 0
       }},
      {"rows_and_diff", shown,
       %{
         visible: 1,
         focused: 1,
         name: shown.name,
         title: shown.title,
         note: shown.note,
         counts: [
           %{state: @working, count: 1},
           %{state: @needs_you, count: 1},
           %{state: @failed, count: 0xFFFF},
           %{state: @done, count: 2}
         ],
         hints: [%{key: "↩", label: "open"}, %{key: "q", label: "close"}],
         rows: [
           %{
             id: "t-1",
             depth: 0,
             flags: 0x02,
             state: @needs_you,
             title: "Refactor λ parser",
             words: "needs you",
             age: "2m",
             detail: [%{text: "Create lib/a.ex?", number: 0}, %{text: "café", number: 0}],
             actions: [%{key: "y", label: "Approve once"}, %{key: "n", label: "Reject"}],
             approval_offer: 0xFFFF_FFFF_FFFF_FFFF
           },
           %{
             id: "t-2",
             depth: 1,
             flags: 0x01,
             state: @working,
             title: @invalid_utf8,
             words: "working",
             age: "10s",
             detail: [],
             actions: [],
             approval_offer: 0
           },
           %{
             id: "t-3",
             depth: 2,
             flags: 0,
             state: 0,
             title: "Stateless",
             words: "",
             age: "",
             detail: [],
             actions: [],
             approval_offer: 0
           }
         ],
         view: 1,
         view_title: "lib/a.ex",
         view_lines: [%{text: "+defmodule A do", number: 1}, %{text: "+end", number: 2}],
         view_offset: 1,
         prompt: "Create lib/a.ex?",
         has_empty: 0,
         empty: blank_empty(),
         key_offer: 77
       }},
      {"empty_state",
       %{
         shown
         | rows: [],
           counts: [],
           view: :list,
           view_lines: [],
           view_numbers: [],
           empty: empty_list()
       },
       %{
         visible: 1,
         focused: 1,
         name: shown.name,
         title: shown.title,
         note: shown.note,
         counts: [],
         hints: [%{key: "↩", label: "open"}, %{key: "q", label: "close"}],
         rows: [],
         view: 0,
         view_title: "lib/a.ex",
         view_lines: [],
         view_offset: 1,
         prompt: "Create lib/a.ex?",
         has_empty: 1,
         empty: empty_value(empty_list()),
         key_offer: 77
       }}
    ]

    for {label, model, value} <- cases do
      Messages.inbound(
        "gui_tasks_drawer",
        label,
        TasksDrawerEncoder.encode_command(model),
        Schema.command_fields("gui_tasks_drawer", value)
      )
    end
  end

  # ── gui_agent_queue ───────────────────────────────────────────────────────

  defp agent_queue_fixtures do
    row = %{
      id: 0x1_0000_0000,
      revision: 3,
      kind: :follow_up,
      label: "1",
      preview: "Review café λ\n  then λ",
      attachment_count: 12,
      more_lines: 300,
      attachments: ["lib/retry.ex", "Image"],
      send_now?: true
    }

    removed = %{row | id: 7, kind: :steering, preview: @invalid_utf8, send_now?: false}

    wire_row = fn row, kind ->
      row
      |> Map.drop([:send_now?])
      |> Map.merge(%{
        kind: kind,
        send_now: if(row.send_now?, do: 1, else: 0),
        attachments: Enum.map(row.attachments, &%{label: &1})
      })
    end

    scope = %Queue{
      visible?: true,
      focused?: true,
      workspace_id: 70_000,
      record_id: "conversation",
      title: "*minga-queue*"
    }

    shown = %{
      visible: 1,
      focused: 1,
      workspace_id: 70_000,
      record_id: "conversation",
      title: "*minga-queue*",
      summary: "",
      removed_note: "",
      selected_id: 0,
      hints: [],
      pending: [],
      removed: [],
      empty: blank_empty()
    }

    cases = [
      {"hidden", %Queue{}, %{visible: 0}},
      {"empty_state",
       %{scope | summary: "Queue", hints: [{"q", "close", :close}], empty: empty_list()},
       %{
         shown
         | summary: "Queue",
           hints: [%{key: "q", label: "close", action: 5}],
           empty: empty_value(empty_list())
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
    ]

    for {label, queue, value} <- cases do
      Messages.inbound(
        "gui_agent_queue",
        label,
        AgentQueueEncoder.encode_command(queue),
        Schema.command_fields("gui_agent_queue", value)
      )
    end
  end

  # ── gui_subagent_peek ─────────────────────────────────────────────────────

  defp subagent_peek_fixtures do
    pane = %{
      window_id: 9,
      token: "sa-1",
      parent: "Main λ",
      title: "Explore the parser",
      state: :failed,
      elapsed: "1m 2s",
      siblings: [{"sa-1", "Explore", :working}, {"sa-2", "Café", :done}],
      index: 1,
      brief: "Read the parser and report.",
      brief_open?: true,
      result: "Found 3 call sites.",
      prompt: @invalid_utf8,
      cursor: {2, 5},
      focused?: true,
      editing?: true,
      sending?: true,
      notice: "Sent."
    }

    model = %SubagentPeek{
      parent_window_id: 4,
      steps: [{1, "sa-1", "Started", "Explore the parser"}, {0xFFFF_FFFF, "sa-2", "λ", ""}],
      pane: pane,
      parent_rect: {1, 0, 80, 20},
      peek_rect: {3, 2, 76, 16}
    }

    rect = fn {row, col, width, height} -> %{row: row, col: col, width: width, height: height} end

    cases = [
      {"steps_only", %{model | pane: nil, parent_rect: nil, peek_rect: nil},
       %{
         parent_window_id: 4,
         steps: [
           %{entry_id: 1, token: "sa-1", label: "Started", report: "Explore the parser"},
           %{entry_id: 0xFFFF_FFFF, token: "sa-2", label: "λ", report: ""}
         ],
         panes: []
       }},
      {"open_pane", model,
       %{
         parent_window_id: 4,
         steps: [
           %{entry_id: 1, token: "sa-1", label: "Started", report: "Explore the parser"},
           %{entry_id: 0xFFFF_FFFF, token: "sa-2", label: "λ", report: ""}
         ],
         panes: [
           %{
             window_id: 9,
             parent_rect: rect.({1, 0, 80, 20}),
             peek_rect: rect.({3, 2, 76, 16}),
             token: "sa-1",
             parent: "Main λ",
             title: "Explore the parser",
             state: @failed,
             elapsed: "1m 2s",
             index: 1,
             siblings: [
               %{token: "sa-1", title: "Explore", state: @working},
               %{token: "sa-2", title: "Café", state: @done}
             ],
             brief: "Read the parser and report.",
             result: "Found 3 call sites.",
             prompt: @invalid_utf8,
             cursor_row: 2,
             cursor_column: 5,
             flags: 0x1F,
             notice: "Sent."
           }
         ]
       }}
    ]

    for {label, peek, value} <- cases do
      Messages.inbound(
        "gui_subagent_peek",
        label,
        SubagentPeekEncoder.encode_command(peek),
        Schema.command_fields("gui_subagent_peek", value)
      )
    end
  end

  # ── gui_act_menu ──────────────────────────────────────────────────────────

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
      label: "Reject λ",
      key: "n",
      hint: "n",
      detail: @invalid_utf8,
      section: "This change",
      destructive?: true
    }

    menu = %ActMenu{
      id: 4_294_967_301,
      title: "Minga's change",
      role: :minga,
      anchor: {4, 17},
      bound_keys?: true,
      selected: keep.id,
      lead: [keep],
      rows: [reject],
      query: "re"
    }

    {shown, caches} = ActMenuEncoder.encode(menu, Caches.new())
    {hidden, _caches} = ActMenuEncoder.encode(:hidden, caches)

    row_value = fn r ->
      %{
        id: r.id,
        key: r.key,
        label: r.label,
        hint: r.hint,
        detail: r.detail,
        section: r.section,
        destructive: if(r.destructive?, do: 1, else: 0)
      }
    end

    [
      Messages.inbound(
        "gui_act_menu",
        "lead_and_rows",
        shown,
        Schema.command_fields("gui_act_menu", %{
          visible: 1,
          offer_id: menu.id,
          role: 1,
          bound_keys: 1,
          anchor_row: 4,
          anchor_column: 17,
          selected: keep.id,
          title: menu.title,
          query: "re",
          lead: [row_value.(keep)],
          rows: [row_value.(reject)]
        })
      ),
      Messages.inbound(
        "gui_act_menu",
        "hidden",
        hidden,
        Schema.command_fields("gui_act_menu", %{visible: 0})
      )
    ]
  end

  # ── gui_structured_list ───────────────────────────────────────────────────

  defp structured_list_fixtures do
    diagnostics_hints = [
      %{key: "j/k", label: "move", action_id: "", accessibility_label: ""},
      %{key: "↩", label: "open", action_id: "", accessibility_label: ""},
      %{key: "q", label: "close", action_id: "close", accessibility_label: "Close Diagnostics"}
    ]

    quickfix_hints = [
      %{key: "↩", label: "jump", action_id: "", accessibility_label: ""},
      %{key: "]q [q", label: "next / prev", action_id: "", accessibility_label: ""},
      %{key: "q", label: "close", action_id: "close", accessibility_label: "Close Quickfix"}
    ]

    blank_banner = %{id: 0, tone: 0, message: "", action_id: "", action_label: ""}

    default_row = %{
      parent_id: 0,
      depth: 0,
      icon: "",
      samples: [],
      actions: []
    }

    default_list = %{
      instance_id: 0,
      status: 0,
      status_label: "",
      height_percent: 0,
      marked_id: 0,
      anchor_id: 0,
      resume_generation: 0,
      scroll_sequence: 0,
      subtitle: "",
      footer_caption: "",
      controls: [],
      banner: blank_banner,
      first_retained_id: 0,
      chrome_anchor: 0
    }

    diagnostic_rows = [
      Map.merge(default_row, %{
        id: 1,
        glyph: 1,
        tone: 2,
        flags: 0x0C,
        title: "undefined function café/0",
        subtitle: "",
        badge: "elixir",
        meta: "1:5"
      }),
      Map.merge(default_row, %{
        id: 2,
        glyph: 2,
        tone: 3,
        flags: 0x0C,
        title: @invalid_utf8,
        subtitle: "",
        badge: "",
        meta: "10:1"
      }),
      Map.merge(default_row, %{
        id: 3,
        glyph: 3,
        tone: 4,
        flags: 0x00,
        title: "info",
        subtitle: "",
        badge: "credo",
        meta: "11:2"
      }),
      Map.merge(default_row, %{
        id: 0xFFFF_FFFF_FFFF_FFFF,
        glyph: 4,
        tone: 5,
        flags: 0x00,
        title: "hint λ",
        subtitle: "",
        badge: "",
        meta: "65536:65535"
      })
    ]

    quickfix_rows = [
      Map.merge(default_row, %{
        id: 1,
        glyph: 0,
        tone: 1,
        flags: 0x03,
        title: "lib/foo.ex:12:4",
        subtitle: "def run(arg), do: arg",
        badge: "",
        meta: ""
      }),
      Map.merge(default_row, %{
        id: 2,
        glyph: 0,
        tone: 1,
        flags: 0x03,
        title: "lib/λ.ex:99:1",
        subtitle: "café match",
        badge: "",
        meta: ""
      })
    ]

    output_append_controls = [
      %{
        kind: 1,
        key: "",
        label: "Level",
        value: "Warnings and errors",
        action_id: "open_levels",
        accessibility_label: "Filter log level",
        tone: 3,
        flags: 0x01
      },
      %{
        kind: 0,
        key: "r",
        label: "Reset",
        value: "",
        action_id: "reset_filters",
        accessibility_label: "Reset filters",
        tone: 0,
        flags: 0x00
      }
    ]

    output_append_rows = [
      Map.merge(default_row, %{
        id: 42,
        parent_id: 0,
        depth: 0,
        glyph: 2,
        tone: 3,
        flags: 0x10,
        icon: "warning",
        title: "Parser retry λ",
        subtitle: "lib/parser.ex",
        badge: "parser",
        meta: "12:34:56",
        samples: [%{value: 120}, %{value: 4096}, %{value: 65_535}],
        actions: [
          %{
            kind: 3,
            key: "↩",
            label: "Visit",
            value: "",
            action_id: "visit",
            accessibility_label: "Visit source location",
            tone: 1,
            flags: 0x00
          }
        ]
      })
    ]

    for {label, value} <- [
          {"hidden",
           Map.merge(default_list, %{
             surface_id: 0,
             placement: 0,
             offer: 0,
             focused: 0,
             flags: 0,
             selected_id: 0,
             current_id: 0,
             title: "",
             hints: [],
             empty: blank_empty(),
             replace_rows: 1,
             rows: []
           })},
          {"diagnostics_rows",
           Map.merge(default_list, %{
             surface_id: 0,
             placement: 0,
             offer: 0x1_0000_0001,
             focused: 1,
             flags: 0x01,
             selected_id: 2,
             current_id: 0,
             title: "Diagnostics",
             hints: diagnostics_hints,
             empty: blank_empty(),
             replace_rows: 1,
             rows: diagnostic_rows
           })},
          {"diagnostics_empty",
           Map.merge(default_list, %{
             surface_id: 0,
             placement: 0,
             offer: 7,
             focused: 1,
             flags: 0x01,
             selected_id: 0,
             current_id: 0,
             title: "Diagnostics",
             hints: diagnostics_hints,
             empty: empty_value(empty_list()),
             replace_rows: 1,
             rows: []
           })},
          {"quickfix_rows",
           Map.merge(default_list, %{
             surface_id: 1,
             placement: 0,
             offer: 42,
             focused: 0,
             flags: 0x06,
             selected_id: 2,
             current_id: 1,
             title: "Quickfix 2 · from grep",
             hints: quickfix_hints,
             empty: blank_empty(),
             replace_rows: 1,
             rows: quickfix_rows
           })},
          {"metadata_update",
           Map.merge(default_list, %{
             surface_id: 1,
             placement: 0,
             offer: 42,
             focused: 1,
             flags: 0x06,
             selected_id: 2,
             current_id: 2,
             title: "Quickfix 2 · from grep",
             hints: quickfix_hints,
             empty: blank_empty(),
             replace_rows: 0,
             rows: []
           })},
          {"output_append",
           %{
             surface_id: 2,
             instance_id: 7,
             placement: 0,
             offer: 0x1_0000_0009,
             focused: 1,
             # filters_changed (0x80) | selectable_text (0x40) | resizable (0x10)
             flags: 0xD0,
             status: 5,
             status_label: "Working",
             height_percent: 30,
             selected_id: 42,
             current_id: 0,
             marked_id: 42,
             anchor_id: 40,
             resume_generation: 3,
             scroll_sequence: 5,
             title: "Warnings",
             subtitle: "filtered",
             footer_caption: "output",
             hints: [
               %{
                 key: "q",
                 label: "close",
                 action_id: "close",
                 accessibility_label: "Close Output"
               }
             ],
             controls: output_append_controls,
             banner: %{
               id: 9,
               tone: 3,
               message: "Showing filtered rows",
               action_id: "reset_filters",
               action_label: "Reset"
             },
             empty: blank_empty(),
             replace_rows: 2,
             first_retained_id: 40,
             rows: output_append_rows,
             chrome_anchor: 0
           }}
          | snapshot_drawer_cases(default_list, default_row) ++
              sidebar_pair_cases(default_list, default_row) ++
              remote_nodes_popover_cases(default_list, default_row)
        ] do
      Messages.documented_inbound(
        "gui_structured_list",
        label,
        Schema.command_fields("gui_structured_list", value)
      )
    end
  end

  defp sidebar_pair_cases(default_list, default_row) do
    for {name, instance_id, placement, offer, title, focused} <- [
          {"sidebar_pair_left", 92, 1, 501, "Sessions", 0},
          {"sidebar_pair_right", 11, 3, 502, "Notebook", 1}
        ] do
      row =
        Map.merge(default_row, %{
          id: 1,
          glyph: 0,
          tone: 0,
          flags: 0,
          title: title,
          subtitle: "",
          badge: "",
          meta: ""
        })

      {name,
       Map.merge(default_list, %{
         surface_id: 7,
         instance_id: instance_id,
         placement: placement,
         offer: offer,
         focused: focused,
         flags: 1,
         selected_id: 1,
         current_id: 0,
         title: title,
         hints: [],
         empty: blank_empty(),
         replace_rows: 1,
         rows: [row]
       })}
    end
  end

  defp snapshot_drawer_cases(default_list, default_row) do
    control = %{
      kind: 0,
      key: "",
      label: "Group",
      value: "All",
      action_id: "set_group",
      accessibility_label: "",
      tone: 0,
      flags: 0
    }

    inspect = %{control | kind: 3, label: "Inspect", value: "", action_id: "inspect"}
    copy = %{inspect | label: "Copy version", action_id: "copy_field"}
    filter = %{control | kind: 1, label: "Filter", value: "", action_id: "set_query"}

    # The two presentations use distinct offers even when all visible fields match.
    filter_offer = %{
      filter
      | label: "",
        action_id: "filter_offer",
        value: "18446744073709551614",
        flags: 0x02
    }

    fresh_filter_offer = %{filter_offer | value: "18446744073709551615"}

    row = Map.merge(default_row, %{glyph: 0, tone: 0, subtitle: "", badge: "", meta: ""})
    header = Map.merge(row, %{id: 1, flags: 0x80, title: "Available"})
    first = Map.merge(row, %{id: 2, flags: 0x10, title: "Elixir", actions: [inspect]})
    second = %{first | id: 4, title: "Erlang", actions: [inspect, copy]}

    hidden =
      Map.merge(default_list, %{
        surface_id: 8,
        placement: 0,
        offer: 0,
        focused: 0,
        flags: 0,
        selected_id: 0,
        current_id: 0,
        title: "",
        hints: [],
        empty: blank_empty(),
        replace_rows: 1,
        rows: []
      })

    open = %{
      hidden
      | offer: 0x1_0000_002A,
        focused: 1,
        selected_id: 2,
        title: "Packages",
        hints: [%{key: "q", label: "close", action_id: "close", accessibility_label: ""}],
        controls: [control, filter, filter_offer],
        rows: [header, first, second]
    }

    [
      {"snapshot_drawer_grouped", open},
      {"snapshot_drawer_open_empty",
       %{
         open
         | offer: 0x1_0000_0029,
           selected_id: 0,
           status: 2,
           empty: %{blank_empty() | title: "No matching packages."},
           rows: []
       }},
      {"snapshot_drawer_metadata",
       %{
         open
         | focused: 0,
           controls: [control, filter],
           selected_id: 4,
           replace_rows: 0,
           rows: []
       }},
      {"snapshot_drawer_changed_rows", %{open | rows: [header, first, %{second | meta: "28.1"}]}},
      {"snapshot_drawer_row_refresh",
       %{
         open
         | offer: 0x1_0000_002B,
           controls: [control, %{filter | value: "x", flags: 0x01}, filter_offer],
           rows: [header, first, %{second | meta: "28.1"}]
       }},
      {"snapshot_drawer_hidden", hidden},
      {"snapshot_drawer_fresh_offer",
       %{open | offer: 0x1_0000_002C, controls: [control, filter, fresh_filter_offer]}}
    ]
  end

  defp remote_nodes_popover_cases(default_list, default_row) do
    connected_row =
      Map.merge(default_row, %{
        id: 1,
        glyph: 8,
        tone: 6,
        flags: 0x10,
        icon: "server",
        title: "prod-beam-01",
        subtitle: "12 ms",
        badge: "Connected",
        meta: "ssh://prod-beam-01",
        actions: [
          %{
            kind: 3,
            key: "",
            label: "Open file",
            value: "",
            action_id: "open_file",
            accessibility_label: "Open file on prod-beam-01",
            tone: 1,
            flags: 0
          },
          %{
            kind: 3,
            key: "",
            label: "New agent",
            value: "",
            action_id: "new_agent",
            accessibility_label: "New agent on prod-beam-01",
            tone: 0,
            flags: 0
          }
        ]
      })

    failed_row =
      Map.merge(default_row, %{
        id: 2,
        glyph: 9,
        tone: 2,
        flags: 0x1C,
        icon: "server",
        title: "staging-02",
        subtitle: "unreachable",
        badge: "Failed",
        meta: "ssh://staging-02",
        actions: [
          %{
            kind: 3,
            key: "",
            label: "Retry",
            value: "",
            action_id: "retry_host",
            accessibility_label: "Retry staging-02",
            tone: 2,
            flags: 0
          }
        ]
      })

    [
      {"remote_nodes_popover",
       Map.merge(default_list, %{
         surface_id: 9,
         placement: 4,
         offer: 0x1_0000_0091,
         focused: 1,
         flags: 0x00,
         selected_id: 1,
         current_id: 0,
         title: "Connected Nodes",
         subtitle: "1 connected",
         footer_caption: "SPC a h",
         hints: [
           %{
             key: "esc",
             label: "dismiss",
             action_id: "dismiss",
             accessibility_label: "Dismiss Connected Nodes"
           }
         ],
         controls: [
           %{
             kind: 2,
             key: "SPC a h",
             label: "Manage all hosts…",
             value: "",
             action_id: "manage_all_hosts",
             accessibility_label: "Manage all hosts",
             tone: 0,
             flags: 0
           }
         ],
         empty: blank_empty(),
         replace_rows: 1,
         rows: [connected_row, failed_row],
         chrome_anchor: 2
       })}
    ]
  end

  # ── gui_popover_card ──────────────────────────────────────────────────────

  defp popover_card_fixtures do
    hover_actions = [
      %{
        action_id: "open",
        label: "Open",
        key: "gd",
        accessibility_label: "Open definition",
        tone: 1
      },
      %{
        action_id: "actions",
        label: "Actions",
        key: "SPC c a",
        accessibility_label: "",
        tone: 0
      },
      %{
        action_id: "copy",
        label: "Copy",
        key: "y",
        accessibility_label: "Copy documentation",
        tone: 2
      },
      %{
        action_id: "close",
        label: "Close",
        key: "q",
        accessibility_label: "Close hover",
        tone: 2
      }
    ]

    for {label, value} <- [
          {"hidden",
           %{
             surface_id: 128,
             card_id: 0,
             offer: 0,
             placement: 0,
             size_hint: 1,
             extent_kind: 0,
             extent_value: 0,
             anchor_row: 0,
             anchor_col: 0,
             focused: 0,
             flags: 0,
             scroll_offset: 0,
             title: "",
             subtitle: "",
             badge: "",
             actions: [],
             blocks: [],
             chrome_anchor: 0
           }},
          {"hover_rich_links",
           %{
             surface_id: 128,
             card_id: 0,
             offer: 17,
             placement: 0,
             size_hint: 1,
             extent_kind: 0,
             extent_value: 0,
             anchor_row: 12,
             anchor_col: 8,
             focused: 1,
             # no_shadow (0x10) | protect_caret (0x02) | selectable_text (0x01)
             flags: 0x13,
             scroll_offset: 3,
             title: "Enum.map/2",
             subtitle: "elixir · Elixir.Enum",
             badge: "",
             actions: hover_actions,
             blocks: [
               %{
                 kind: 3,
                 tone: 2,
                 flags: 0,
                 level: 0,
                 value: 0,
                 id: 0,
                 label: "elixir",
                 text: "spec",
                 spans: [],
                 cells: []
               },
               %{
                 kind: 2,
                 tone: 0,
                 flags: 0,
                 level: 0,
                 value: 0,
                 id: 0,
                 label: "",
                 text: "",
                 spans: [
                   %{tone: 16, flags: 0x05, link_id: 0, text: "@spec "},
                   %{tone: 17, flags: 0x04, link_id: 0, text: "map"},
                   %{tone: 25, flags: 0x04, link_id: 0, text: "("},
                   %{tone: 18, flags: 0x1C, link_id: 42, text: "Enumerable.t()"},
                   %{tone: 25, flags: 0x04, link_id: 0, text: ", "},
                   %{tone: 24, flags: 0x02, link_id: 0, text: "fun"},
                   %{tone: 25, flags: 0x04, link_id: 0, text: ") :: "},
                   %{tone: 18, flags: 0x04, link_id: 0, text: "list()"}
                 ],
                 cells: []
               },
               %{
                 kind: 0,
                 tone: 0,
                 flags: 0,
                 level: 0,
                 value: 0,
                 id: 0,
                 label: "",
                 text: "",
                 spans: [
                   %{
                     tone: 0,
                     flags: 0,
                     link_id: 0,
                     text: "Returns a list where each element is the result of invoking "
                   },
                   %{tone: 1, flags: 0x01, link_id: 0, text: "fun"},
                   %{tone: 0, flags: 0x08, link_id: 7, text: "café λ"}
                 ],
                 cells: []
               }
             ],
             chrome_anchor: 0
           }},
          {"signature_help",
           %{
             surface_id: 129,
             card_id: 0,
             offer: 23,
             placement: 1,
             size_hint: 0,
             extent_kind: 0,
             extent_value: 0,
             anchor_row: 14,
             anchor_col: 18,
             focused: 0,
             # occlude_pointer (0x08)
             flags: 0x08,
             scroll_offset: 0,
             title: "Map.put(map, key, value)",
             subtitle: "",
             badge: "1/3",
             actions: [],
             blocks: [
               %{
                 kind: 0,
                 tone: 2,
                 # compact_hide (0x08)
                 flags: 0x08,
                 level: 0,
                 value: 0,
                 id: 0,
                 label: "",
                 text: "Puts the given value under key in map.",
                 spans: [],
                 cells: []
               }
             ],
             chrome_anchor: 0
           }},
          {"float_popup",
           %{
             surface_id: 130,
             card_id: 0,
             offer: 31,
             placement: 2,
             size_hint: 2,
             extent_kind: 2,
             extent_value: 18,
             anchor_row: 4,
             anchor_col: 10,
             focused: 1,
             # dismiss_on_outside_click (0x04) | selectable_text (0x01)
             flags: 0x05,
             scroll_offset: 0,
             title: "Help",
             subtitle: "Keys",
             badge: "λ",
             actions: [
               %{
                 action_id: "close",
                 label: "Close",
                 key: "Esc",
                 accessibility_label: "Close popup",
                 tone: 2
               }
             ],
             blocks: [
               %{
                 kind: 1,
                 tone: 8,
                 flags: 0,
                 level: 2,
                 value: 0,
                 id: 0,
                 label: "",
                 text: "Navigation",
                 spans: [],
                 cells: []
               },
               %{
                 kind: 4,
                 tone: 5,
                 flags: 0,
                 level: 0,
                 value: 0,
                 id: 0,
                 label: "",
                 text: "Press Esc to close.",
                 spans: [],
                 cells: []
               },
               %{
                 kind: 5,
                 tone: 0,
                 flags: 0,
                 level: 1,
                 value: 0,
                 id: 0,
                 label: "•",
                 text: "j / k scroll",
                 spans: [],
                 cells: []
               }
             ],
             chrome_anchor: 0
           }},
          {"extension_panel_blocks",
           %{
             surface_id: 131,
             card_id: 0xFFFF_FFFF_FFFF_FFFF,
             offer: 0xFFFF_FFFF_FFFF_FFFF,
             placement: 3,
             size_hint: 2,
             extent_kind: 1,
             extent_value: 0xFFFF,
             anchor_row: 0xFFFF,
             anchor_col: 0xFFFF,
             focused: 1,
             flags: 0x1F,
             scroll_offset: 0xFFFF,
             title: "Extension Status",
             subtitle: @invalid_utf8,
             badge: "done",
             actions: [
               %{
                 action_id: "refresh",
                 label: "Refresh",
                 key: "r",
                 accessibility_label: "Refresh panel",
                 tone: 7
               }
             ],
             blocks: [
               %{
                 kind: 8,
                 tone: 2,
                 flags: 0,
                 level: 0,
                 value: 0,
                 id: 1,
                 label: "",
                 text: "",
                 spans: [],
                 cells: [%{text: "Service"}, %{text: "State"}, %{text: "Latency"}]
               },
               %{
                 kind: 9,
                 tone: 3,
                 # selected (0x01)
                 flags: 0x01,
                 level: 0,
                 value: 0,
                 id: 2,
                 label: "",
                 text: "",
                 spans: [],
                 cells: [%{text: "indexer"}, %{text: "error"}, %{text: "12ms"}]
               },
               %{
                 kind: 7,
                 tone: 4,
                 flags: 0,
                 level: 0,
                 value: 0,
                 id: 3,
                 label: "Warning",
                 text: @invalid_utf8,
                 spans: [],
                 cells: []
               },
               %{
                 kind: 10,
                 tone: 6,
                 flags: 0,
                 level: 0,
                 value: 0xFFFF,
                 id: 4,
                 label: "Indexing",
                 text: "75%",
                 spans: [],
                 cells: []
               },
               %{
                 kind: 11,
                 tone: 1,
                 # expanded (0x04) | expandable (0x02)
                 flags: 0x06,
                 level: 2,
                 value: 0,
                 id: 0xFFFF_FFFF_FFFF_FFFF,
                 label: "lib/",
                 text: "2 files",
                 spans: [],
                 cells: []
               },
               %{
                 kind: 6,
                 tone: 2,
                 flags: 0,
                 level: 0,
                 value: 0,
                 id: 0,
                 label: "",
                 text: "",
                 spans: [],
                 cells: []
               },
               %{
                 kind: 12,
                 tone: 0,
                 flags: 0,
                 level: 0,
                 value: 0,
                 id: 0,
                 label: "No issues",
                 text: "Everything is up to date.",
                 spans: [],
                 cells: []
               }
             ],
             chrome_anchor: 0
           }},
          {"mcp_status",
           %{
             surface_id: 132,
             card_id: 0,
             offer: 88,
             placement: 5,
             size_hint: 0,
             extent_kind: 0,
             extent_value: 0,
             anchor_row: 0,
             anchor_col: 0,
             focused: 1,
             # no_shadow (0x10) | dismiss_on_outside_click (0x04)
             flags: 0x14,
             scroll_offset: 0,
             title: "MCP Server",
             subtitle: "1 client connected",
             badge: "MCP control",
             actions: [
               %{
                 action_id: "mcp_setup",
                 label: "MCP Setup…",
                 key: "",
                 accessibility_label: "Open MCP Setup",
                 tone: 0
               },
               %{
                 action_id: "mcp_stop",
                 label: "Stop MCP",
                 key: ":mcp-stop",
                 accessibility_label: "Stop MCP server",
                 tone: 4
               },
               %{
                 action_id: "dismiss",
                 label: "Dismiss",
                 key: "esc",
                 accessibility_label: "Dismiss MCP popover",
                 tone: 2
               }
             ],
             blocks: [
               %{
                 kind: 0,
                 tone: 4,
                 flags: 0,
                 level: 0,
                 value: 0,
                 id: 0,
                 label: "",
                 text: "An outside tool can run commands in Minga.",
                 spans: [],
                 cells: []
               }
             ],
             chrome_anchor: 1
           }}
        ] do
      Messages.documented_inbound(
        "gui_popover_card",
        label,
        Schema.command_fields("gui_popover_card", value)
      )
    end
  end

  # ── gui_header_bar ────────────────────────────────────────────────────────

  defp header_bar_fixtures do
    for {label, value} <- [
          {"populated",
           %{
             offer: 0x1_0000_00C7,
             hide_interactive_controls: 0,
             project_kind: 1,
             project_label: "minga",
             agent_items: [
               %{
                 item_id: 1,
                 state: 0,
                 label: "1 needs you",
                 compact_label: "1",
                 count: 1,
                 command: "SPC a l"
               },
               %{
                 item_id: 2,
                 state: 1,
                 label: "2 working",
                 compact_label: "2",
                 count: 2,
                 command: "SPC a l"
               }
             ],
             connected_count: 2,
             degraded_severity: 1,
             has_configured_hosts: 1,
             # left_sidebar (0x01) | agent_split (0x04)
             pane_toggle_flags: 0x05
           }},
          {"onboarding_hidden_controls",
           %{
             offer: 2,
             hide_interactive_controls: 1,
             project_kind: 0,
             project_label: "",
             agent_items: [],
             connected_count: 0,
             degraded_severity: 0,
             has_configured_hosts: 0,
             pane_toggle_flags: 0
           }},
          {"folder_idle",
           %{
             offer: 3,
             hide_interactive_controls: 0,
             project_kind: 2,
             project_label: "scratch",
             agent_items: [
               %{
                 item_id: 10,
                 state: 4,
                 label: "3 to review",
                 compact_label: "3",
                 count: 3,
                 command: "SPC a l"
               }
             ],
             connected_count: 0,
             degraded_severity: 0,
             has_configured_hosts: 1,
             # bottom_drawer (0x02)
             pane_toggle_flags: 0x02
           }}
        ] do
      Messages.documented_inbound(
        "gui_header_bar",
        label,
        Schema.command_fields("gui_header_bar", value)
      )
    end
  end

  # ── gui_new_project_modal ─────────────────────────────────────────────────

  defp new_project_modal_fixtures do
    steps = [
      %{label: "1. mkdir -p"},
      %{label: "2. git init"},
      %{label: "3. Register and open Home"}
    ]

    for {label, value} <- [
          {"hidden",
           %{
             visible: 0,
             is_existing_git: 0,
             submitting: 0,
             can_submit: 0,
             title: "",
             path_text: "",
             resolved_path: "",
             error: "",
             status_text: "",
             create_hint: "",
             submit_label: "",
             submit_key: "",
             cancel_label: "",
             cancel_key: "",
             steps: [],
             generation: 0,
             acknowledged_edit_seq: 0
           }},
          {"valid_path",
           %{
             visible: 1,
             is_existing_git: 0,
             submitting: 0,
             can_submit: 1,
             title: "New project",
             path_text: "~/code/pulse-cli",
             resolved_path: "~/code/pulse-cli",
             error: "",
             status_text: "Creates ~/code/pulse-cli",
             create_hint: "",
             submit_label: "Create project",
             submit_key: "↩",
             cancel_label: "Cancel",
             cancel_key: "esc",
             steps: steps,
             generation: 0,
             acknowledged_edit_seq: 0
           }},
          {"valid_path_with_edit_seq",
           %{
             visible: 1,
             is_existing_git: 0,
             submitting: 0,
             can_submit: 1,
             title: "New project",
             path_text: "~/code/pulse-cli",
             resolved_path: "~/code/pulse-cli",
             error: "",
             status_text: "Creates ~/code/pulse-cli",
             create_hint: "",
             submit_label: "Create project",
             submit_key: "↩",
             cancel_label: "Cancel",
             cancel_key: "esc",
             steps: steps,
             generation: 2,
             acknowledged_edit_seq: 5
           }},
          {"existing_git",
           %{
             visible: 1,
             is_existing_git: 1,
             submitting: 0,
             can_submit: 1,
             title: "New project",
             path_text: "~/code/existing-app",
             resolved_path: "~/code/existing-app",
             error: "",
             status_text: "Existing git repository found at ~/code/existing-app.",
             create_hint:
               "Will register this folder and open Project Home without re-running git init.",
             submit_label: "Open project",
             submit_key: "↩",
             cancel_label: "Cancel",
             cancel_key: "esc",
             steps: [],
             generation: 0,
             acknowledged_edit_seq: 0
           }},
          {"submitting",
           %{
             visible: 1,
             is_existing_git: 0,
             submitting: 1,
             can_submit: 0,
             title: "New project",
             path_text: "~/code/pulse-cli",
             resolved_path: "~/code/pulse-cli",
             error: "",
             status_text: "Creating directory and initializing git repository…",
             create_hint: "Reduce Motion renders a static orbit ring.",
             submit_label: "Creating…",
             submit_key: "",
             cancel_label: "Cancel",
             cancel_key: "esc",
             steps: [],
             generation: 0,
             acknowledged_edit_seq: 0
           }},
          {"error",
           %{
             visible: 1,
             is_existing_git: 0,
             submitting: 0,
             can_submit: 0,
             title: "New project",
             path_text: "~",
             resolved_path: "",
             error: "Pick a dedicated subfolder instead of ~.",
             status_text: "",
             create_hint: "",
             submit_label: "Create project",
             submit_key: "↩",
             cancel_label: "Cancel",
             cancel_key: "esc",
             steps: [],
             generation: 0,
             acknowledged_edit_seq: 0
           }},
          {"error_after_submit",
           %{
             visible: 1,
             is_existing_git: 0,
             submitting: 0,
             can_submit: 0,
             title: "New project",
             path_text: "~/code/pulse-cli",
             resolved_path: "",
             error: "Could not create ~/code/pulse-cli.",
             status_text: "",
             create_hint: "",
             submit_label: "Create project",
             submit_key: "↩",
             cancel_label: "Cancel",
             cancel_key: "esc",
             steps: [],
             generation: 3,
             acknowledged_edit_seq: 5
           }}
        ] do
      Messages.documented_inbound(
        "gui_new_project_modal",
        label,
        Schema.command_fields("gui_new_project_modal", value)
      )
    end
  end

  # ── gui_onboarding ────────────────────────────────────────────────────────

  defp onboarding_fixtures do
    steps_step1_vim = [
      %{id: "keys", label: "Keys", subtitle: "Vim · SPC", completed: 0},
      %{id: "appearance", label: "Appearance", subtitle: "Up next", completed: 0}
    ]

    steps_step2_done = [
      %{id: "keys", label: "Keys", subtitle: "Vim · SPC", completed: 1},
      %{id: "appearance", label: "Appearance", subtitle: "Frappé · JetBrains 14", completed: 0}
    ]

    vim_options = [
      %{
        id: 0,
        title: "Vim and Doom leader",
        badge: "Recommended",
        description:
          "Modal editing in buffers, SPC as a discoverable mnemonic leader, and single-letter actions in review and agent lists.",
        selected: 1,
        hints: [
          %{key: "SPC", label: "leader", tone: 1},
          %{key: "i", label: "compose", tone: 1},
          %{key: "j/k", label: "navigate", tone: 1},
          %{key: "g.", label: "act menu", tone: 1}
        ]
      },
      %{
        id: 1,
        title: "CUA (standard desktop)",
        badge: "No modes",
        description:
          "Type directly anywhere with native macOS shortcuts. Home focuses the prompt composer immediately on launch.",
        selected: 0,
        hints: [
          %{key: "⌘P", label: "files", tone: 0},
          %{key: "⇧⌘P", label: "palette", tone: 0},
          %{key: "⇧⌘N", label: "new project", tone: 0},
          %{key: "⌘↩", label: "keep edit", tone: 0}
        ]
      }
    ]

    cua_linux_options = [
      %{
        id: 0,
        title: "Vim and Doom leader",
        badge: "Recommended",
        description:
          "Modal editing in buffers, SPC as a discoverable mnemonic leader, and single-letter actions in review and agent lists.",
        selected: 0,
        hints: [
          %{key: "SPC", label: "leader", tone: 0},
          %{key: "i", label: "compose", tone: 0},
          %{key: "j/k", label: "navigate", tone: 0},
          %{key: "g.", label: "act menu", tone: 0}
        ]
      },
      %{
        id: 1,
        title: "CUA (standard desktop)",
        badge: "No modes",
        description:
          "Type directly anywhere with native Linux shortcuts. Home focuses the prompt composer immediately on launch.",
        selected: 1,
        hints: [
          %{key: "⌃P", label: "files", tone: 1},
          %{key: "⌃⇧P", label: "palette", tone: 1},
          %{key: "⌃⇧N", label: "new project", tone: 1},
          %{key: "⌃↩", label: "keep edit", tone: 1}
        ]
      }
    ]

    themes_frappe = [
      %{
        id: "catppuccin_frappe",
        label: "Catppuccin Frappé",
        description: "Balanced low-glare dark (default)",
        selected: 1
      },
      %{
        id: "catppuccin_latte",
        label: "Catppuccin Latte",
        description: "Warm daylight theme tuned for light contrast",
        selected: 0
      },
      %{
        id: "astrodark",
        label: "AstroDark",
        description: "High-contrast deep charcoal canvas",
        selected: 0
      }
    ]

    themes_none_selected =
      Enum.map(themes_frappe, &Map.put(&1, :selected, 0))

    fonts = [
      %{name: "JetBrains Mono", bundled: 1, installed: 1, selected: 1},
      %{name: "SF Mono", bundled: 0, installed: 1, selected: 0},
      %{name: "DejaVu Sans Mono", bundled: 0, installed: 0, selected: 0}
    ]

    config_lines = [
      %{
        line_number: 1,
        is_active_step: 0,
        twist_kind: 0,
        tokens: [
          %{text: "use", tone: 16},
          %{text: " Minga.Config", tone: 27}
        ]
      },
      %{
        line_number: 2,
        is_active_step: 1,
        twist_kind: 1,
        tokens: [
          %{text: "set", tone: 16},
          %{text: " :theme", tone: 23},
          %{text: ", ", tone: 25},
          %{text: ":catppuccin_frappe", tone: 23}
        ]
      }
    ]

    sample_lines = [
      %{
        line_number: 41,
        is_active_step: 1,
        twist_kind: 0,
        tokens: [
          %{text: "def ", tone: 16},
          %{text: "classify", tone: 17},
          %{text: "(status, headers)", tone: 24}
        ]
      },
      %{
        line_number: 42,
        is_active_step: 1,
        twist_kind: 2,
        tokens: [
          %{text: "  headers |> retry_after_ms()", tone: 22}
        ]
      },
      %{
        line_number: 43,
        is_active_step: 1,
        twist_kind: 3,
        tokens: [
          %{text: "  {:ok, ms} when ms != 0 -> {:retry_in, ms}", tone: 19}
        ]
      },
      %{
        line_number: 44,
        is_active_step: 1,
        twist_kind: 4,
        tokens: [
          %{text: "  :none -> {:backoff, jitter()}", tone: 23}
        ]
      }
    ]

    inactive_ai = %{
      plugins: [],
      apple_intelligence: %{
        visible: 0,
        status: 0,
        reason: "",
        selected: 0,
        can_toggle: 0,
        source_label: "",
        label: ""
      },
      oauth: %{
        status: 0,
        error: "",
        status_label: "",
        action_label: ""
      },
      api_key_providers: [],
      saved_api_keys: [],
      gateway: %{
        expanded: 0,
        has_existing: 0,
        existing_guidance: "",
        name: "",
        base_url: "",
        has_token: 0,
        verify_status: 0,
        verify_error: "",
        validation_error: "",
        discovered_models: [],
        manual_models: [],
        can_verify: 0,
        has_draft: 0
      },
      credentials_note: "",
      config_preview_footnote: ""
    }

    inactive_finish = %{
      phase: 0,
      apply_outcome: 0,
      status_text: "",
      recovery_text: "",
      restart_summary: "",
      can_retry: 0,
      can_open_home: 0,
      can_continue_to_home: 0
    }

    inactive_integrations = %{
      mcp_mode: 0,
      mcp_summary: "",
      harnesses: [],
      remote_hosts: [],
      remote_draft: "",
      can_add_remote: 0,
      remote_error: ""
    }

    inactive_extras = %{
      install_cli: 0,
      cli_already_installed: 0,
      cli_status_note: "",
      approval_mode: 0,
      sandbox_enabled: 0,
      sandbox_available: 0,
      sandbox_status_note: "",
      sandbox_tooltip: "",
      extension_source: 0,
      extensions: [],
      finish_tasks: []
    }

    hidden = %{
      visible: 0,
      step_index: 0,
      steps: [],
      header: %{
        header_subtitle: "",
        config_path_display: "",
        save_error: "",
        status_label: ""
      },
      keys: %{
        editing_model: 0,
        options: [],
        preview_title: "",
        preview_badge: "",
        preview_rows: [],
        palette_title: "",
        palette_crumb: "",
        palette_items: []
      },
      appearance: %{
        theme: "",
        theme_options: [],
        font_family: "",
        font_options: [],
        custom_font_selected: 0,
        custom_font_text: "",
        custom_font_focused: 0,
        custom_font_status: 0,
        custom_font_status_text: "",
        font_size: 0,
        font_ligatures: 0,
        font_zoom_hint: "",
        ligature_sample: "",
        sample_lines: []
      },
      config_preview_lines: [],
      nav: %{
        can_back: 0,
        can_next: 0,
        next_label: "",
        next_key: "",
        back_label: "",
        back_key: "",
        skip_label: "",
        skip_key: "",
        footer_move_key: "",
        footer_move_label: "",
        footer_next_key: "",
        footer_next_label: ""
      },
      ai: inactive_ai,
      finish: inactive_finish,
      font_selection_seq: 0,
      integrations: inactive_integrations,
      extras: inactive_extras
    }

    keys_vim_macos = %{
      visible: 1,
      step_index: 0,
      steps: steps_step1_vim,
      header: %{
        header_subtitle: "Set up once, edit anytime in ~/.config/minga/config.exs.",
        config_path_display: "~/.config/minga/config.exs",
        save_error: "",
        status_label: "1 of 2"
      },
      keys: %{
        editing_model: 0,
        options: vim_options,
        preview_title: "Live workflow preview",
        preview_badge: "NORMAL · VIM",
        preview_rows: [
          %{description: "Pause to open which-key with live counts", key: "SPC"},
          %{description: "Focus Home composer or enter Insert in a file", key: "i"},
          %{description: "Create a new project with git init", key: "SPC p n"},
          %{description: "Open Minga review beside your code", key: "SPC a r"}
        ],
        palette_title: "Docked which-key (SPC)",
        palette_crumb: "a agent ›",
        palette_items: [
          %{label: "Agent ›", key: "a", muted: 1},
          %{label: "Project ›", key: "p", muted: 1},
          %{label: "New project", key: "p n", muted: 0},
          %{label: "Review", key: "a r", muted: 0}
        ]
      },
      appearance: %{
        theme: "catppuccin_frappe",
        theme_options: themes_frappe,
        font_family: "JetBrains Mono",
        font_options: fonts,
        custom_font_selected: 0,
        custom_font_text: "",
        custom_font_focused: 0,
        custom_font_status: 0,
        custom_font_status_text: "",
        font_size: 14,
        font_ligatures: 1,
        font_zoom_hint: "⌘+ and ⌘- zoom live anytime",
        ligature_sample: "|> -> != <= >= =>",
        sample_lines: []
      },
      config_preview_lines: config_lines,
      nav: %{
        can_back: 0,
        can_next: 1,
        next_label: "Next: Appearance",
        next_key: "↩",
        back_label: "",
        back_key: "",
        skip_label: "Skip with defaults",
        skip_key: "esc",
        footer_move_key: "j/k",
        footer_move_label: "move",
        footer_next_key: "↩",
        footer_next_label: "next"
      },
      ai: inactive_ai,
      finish: inactive_finish,
      font_selection_seq: 0,
      integrations: inactive_integrations,
      extras: inactive_extras
    }

    keys_cua_linux = %{
      keys_vim_macos
      | steps: [
          %{id: "keys", label: "Keys", subtitle: "CUA", completed: 0},
          %{id: "appearance", label: "Appearance", subtitle: "Up next", completed: 0}
        ],
        keys: %{
          editing_model: 1,
          options: cua_linux_options,
          preview_title: "Live workflow preview",
          preview_badge: "CUA · MODELESS",
          preview_rows: [
            %{description: "Find any file across the project", key: "⌃P"},
            %{description: "Open command palette", key: "⌃⇧P"},
            %{description: "Create a new project with git init", key: "⌃⇧N"},
            %{description: "Keep or reject Minga's edit at cursor", key: "⌃↩ / ⌃⌫"}
          ],
          palette_title: "Command palette (⌃⇧P)",
          palette_crumb: "Agent actions ›",
          palette_items: [
            %{label: "Find a file", key: "⌃P", muted: 0},
            %{label: "New project", key: "⌃⇧N", muted: 0},
            %{label: "Review edits", key: "⌃⇧R", muted: 0},
            %{label: "File tree", key: "⌃B", muted: 0}
          ]
        },
        appearance: %{keys_vim_macos.appearance | font_zoom_hint: ""},
        nav: %{keys_vim_macos.nav | footer_move_key: "↑↓"}
    }

    appearance_macos = %{
      keys_vim_macos
      | step_index: 1,
        steps: steps_step2_done,
        header: %{keys_vim_macos.header | status_label: "2 of 2"},
        appearance: %{keys_vim_macos.appearance | sample_lines: sample_lines},
        nav: %{
          keys_vim_macos.nav
          | can_back: 1,
            next_label: "Finish",
            back_label: "Back",
            back_key: "⌫",
            footer_next_label: "finish"
        }
    }

    vim_linux_options = [
      %{
        id: 0,
        title: "Vim and Doom leader",
        badge: "Recommended",
        description:
          "Modal editing in buffers, SPC as a discoverable mnemonic leader, and single-letter actions in review and agent lists.",
        selected: 1,
        hints: [
          %{key: "SPC", label: "leader", tone: 1},
          %{key: "i", label: "compose", tone: 1},
          %{key: "j/k", label: "navigate", tone: 1},
          %{key: "g.", label: "act menu", tone: 1}
        ]
      },
      %{
        id: 1,
        title: "CUA (standard desktop)",
        badge: "No modes",
        description:
          "Type directly anywhere with native Linux shortcuts. Home focuses the prompt composer immediately on launch.",
        selected: 0,
        hints: [
          %{key: "⌃P", label: "files", tone: 0},
          %{key: "⌃⇧P", label: "palette", tone: 0},
          %{key: "⌃⇧N", label: "new project", tone: 0},
          %{key: "⌃↩", label: "keep edit", tone: 0}
        ]
      }
    ]

    appearance_linux_custom_font = %{
      appearance_macos
      | keys: %{appearance_macos.keys | options: vim_linux_options},
        appearance: %{
          appearance_macos.appearance
          | font_family: "JetBrains Mono",
            font_options: Enum.map(fonts, &Map.put(&1, :selected, 0)),
            custom_font_selected: 1,
            custom_font_text: "Input Mono",
            custom_font_focused: 1,
            custom_font_status: 2,
            custom_font_status_text: "Font not found on this machine; previewing fallback",
            font_size: 16,
            font_ligatures: 0,
            font_zoom_hint: ""
        }
    }

    custom_theme_config_lines = [
      %{
        line_number: 1,
        is_active_step: 0,
        twist_kind: 0,
        tokens: [
          %{text: "use", tone: 16},
          %{text: " Minga.Config", tone: 27}
        ]
      },
      %{
        line_number: 2,
        is_active_step: 1,
        twist_kind: 1,
        tokens: [
          %{text: "set", tone: 16},
          %{text: " :theme", tone: 23},
          %{text: ", ", tone: 25},
          %{text: ":my_custom_theme", tone: 23}
        ]
      }
    ]

    save_error_custom_theme = %{
      appearance_macos
      | header: %{
          appearance_macos.header
          | save_error: "Could not write ~/.config/minga/config.exs: permission denied"
        },
        appearance: %{
          appearance_macos.appearance
          | theme: "my_custom_theme",
            theme_options: themes_none_selected,
            custom_font_selected: 1,
            custom_font_text: "SF Mono",
            custom_font_focused: 0,
            custom_font_status: 1,
            custom_font_status_text: "Found on this machine"
        },
        config_preview_lines: custom_theme_config_lines
    }

    steps_three_ai = [
      %{id: "keys", label: "Keys", subtitle: "Vim · SPC", completed: 1},
      %{id: "appearance", label: "Appearance", subtitle: "Frappé · JetBrains 14", completed: 1},
      %{id: "ai", label: "AI and models", subtitle: "Claude · Apple", completed: 0}
    ]

    api_key_providers = [
      %{id: "anthropic", label: "Anthropic", placeholder: "Anthropic API key"},
      %{id: "openai", label: "OpenAI", placeholder: "OpenAI API key"},
      %{id: "google", label: "Google", placeholder: "Google API key"}
    ]

    ai_restart_pending = %{
      appearance_macos
      | step_index: 2,
        steps: steps_three_ai,
        header: %{appearance_macos.header | status_label: "3 of 3"},
        ai: %{
          plugins: [
            %{
              id: "claude_bridge",
              name: "Claude Code",
              description: "Use your Claude subscription through the official bridge.",
              cli_name: "claude",
              cli_status: 1,
              cli_status_text: "claude detected",
              install_guidance: "",
              selected: 1,
              restart_hint: "Saved for next launch"
            },
            %{
              id: "minga_antigravity",
              name: "Antigravity",
              description: "Use Antigravity through the official extension.",
              cli_name: "agy",
              cli_status: 2,
              cli_status_text: "agy not found",
              install_guidance: "Install agy CLI to connect.",
              selected: 0,
              restart_hint: ""
            }
          ],
          apple_intelligence: %{
            visible: 1,
            status: 1,
            reason: "",
            selected: 1,
            can_toggle: 1,
            source_label: "",
            label: "Use Apple Intelligence as default"
          },
          oauth: %{
            status: 2,
            error: "",
            status_label: "Signed in",
            action_label: "Sign out"
          },
          api_key_providers: api_key_providers,
          saved_api_keys: [
            %{
              provider_id: "anthropic",
              provider_label: "Anthropic",
              masked_value: "demo••••4f2a"
            }
          ],
          gateway: %{
            expanded: 1,
            has_existing: 1,
            existing_guidance:
              "Edit or remove existing gateways in config.exs. Rotate tokens or reconnect in /model.",
            name: "acme",
            base_url: "https://llm.acme.internal/v1",
            has_token: 1,
            verify_status: 2,
            verify_error: "",
            validation_error: "",
            discovered_models: [
              %{
                id: "llama-3.3-70b",
                selected: 1,
                tools: 1,
                context_window: 0,
                max_output: 0
              }
            ],
            manual_models: [
              %{
                id: "acme-coder-32b",
                selected: 1,
                tools: 1,
                context_window: 131_072,
                max_output: 16_384
              }
            ],
            can_verify: 1,
            has_draft: 1
          },
          credentials_note: "Saved API keys and completed OAuth sign-ins survive Cancel.",
          config_preview_footnote:
            "API keys and gateway tokens live in credentials.json. OAuth lives in oauth.json. Immediate saves survive Cancel."
        },
        finish: %{
          phase: 2,
          apply_outcome: 4,
          status_text: "Saved for next launch",
          recovery_text:
            "Your config.exs changes were saved. Restart Minga to activate new extensions.",
          restart_summary:
            "Restart Minga to activate Claude Code before starting a chat from Home.",
          can_retry: 0,
          can_open_home: 1,
          can_continue_to_home: 0
        }
    }

    ai_save_failed_home_disabled = %{
      ai_restart_pending
      | keys: %{ai_restart_pending.keys | options: vim_linux_options},
        header: %{
          ai_restart_pending.header
          | save_error: "Could not write ~/.config/minga/config.exs: permission denied"
        },
        appearance: %{ai_restart_pending.appearance | font_zoom_hint: ""},
        ai: %{
          ai_restart_pending.ai
          | apple_intelligence: %{
              visible: 0,
              status: 2,
              reason: "Unavailable on Linux",
              selected: 0,
              can_toggle: 0,
              source_label: "",
              label: ""
            },
            oauth: %{
              status: 3,
              error: "Could not open browser for sign-in.",
              status_label: "Sign-in failed",
              action_label: "Retry sign-in"
            },
            gateway: %{
              expanded: 0,
              has_existing: 0,
              existing_guidance: "",
              name: "acme",
              base_url: "http://insecure.example/v1",
              has_token: 0,
              verify_status: 3,
              verify_error: "Unauthorized (401)",
              validation_error: "Gateway URL must use https://",
              discovered_models: [],
              manual_models: [],
              can_verify: 0,
              has_draft: 1
            }
        },
        nav: %{ai_restart_pending.nav | can_next: 0},
        finish: %{
          phase: 3,
          apply_outcome: 0,
          status_text: "Could not save configuration",
          recovery_text:
            "Your previous config.exs and gui_settings.exs were preserved. Fix permissions and retry, or cancel.",
          restart_summary: "",
          can_retry: 1,
          can_open_home: 0,
          can_continue_to_home: 0
        }
    }

    steps_four_integrations = [
      %{id: "keys", label: "Keys", subtitle: "Vim · SPC", completed: 1},
      %{id: "appearance", label: "Appearance", subtitle: "Frappé · JetBrains 14", completed: 1},
      %{id: "ai", label: "AI and models", subtitle: "Claude · Apple", completed: 1},
      %{id: "integrations", label: "Integrations", subtitle: "MCP · Remote", completed: 0}
    ]

    integrations_step4_typical = %{
      ai_restart_pending
      | step_index: 3,
        steps: steps_four_integrations,
        header: %{ai_restart_pending.header | status_label: "4 of 4"},
        integrations: %{
          mcp_mode: 2,
          mcp_summary: "Agents can read open buffers and manage editor sessions over MCP.",
          harnesses: [
            %{
              id: "claude_code",
              label: "Claude Code",
              detected: 1,
              selectable: 1,
              selected: 1,
              install_hint: "",
              result: 1,
              result_detail: "Updated ~/.claude.json"
            },
            %{
              id: "cursor_mcp",
              label: "Cursor",
              detected: 0,
              selectable: 1,
              selected: 1,
              install_hint: "",
              result: 0,
              result_detail: ""
            },
            %{
              id: "missing_cli",
              label: "Example CLI",
              detected: 0,
              selectable: 0,
              selected: 0,
              install_hint: "Install example-cli to enable automatic MCP setup.",
              result: 3,
              result_detail: "CLI not detected"
            },
            %{
              id: "broken_harness",
              label: "Broken Harness",
              detected: 1,
              selectable: 1,
              selected: 1,
              install_hint: "",
              result: 2,
              result_detail: "Permission denied writing harness config"
            }
          ],
          remote_hosts: [
            %{
              id: "dev@box",
              display: "dev@box",
              host: "box",
              user: "dev",
              has_port: 0,
              port: 0
            },
            %{
              id: "dev@box:22",
              display: "dev@box:22",
              host: "box",
              user: "dev",
              has_port: 1,
              port: 22
            },
            %{
              id: "dev@box:2222",
              display: "dev@box:2222",
              host: "box",
              user: "dev",
              has_port: 1,
              port: 2222
            }
          ],
          remote_draft: "ops@staging:2222",
          can_add_remote: 1,
          remote_error: ""
        },
        finish: %{
          phase: 2,
          apply_outcome: 4,
          status_text: "Configured 1 of 3 harnesses",
          recovery_text: "Retry failed harnesses or continue to Home.",
          restart_summary: "Restart Minga to activate MCP session access.",
          can_retry: 1,
          can_open_home: 1,
          can_continue_to_home: 0
        }
    }

    integrations_step4_invalid_remote = %{
      integrations_step4_typical
      | integrations: %{
          integrations_step4_typical.integrations
          | mcp_mode: 1,
            mcp_summary: "Agents can inspect buffers in read-only mode.",
            remote_draft: "dev@box:99999",
            can_add_remote: 0,
            remote_error: "Port must be between 1 and 65535."
        }
    }

    steps_five_extras =
      steps_four_integrations
      |> List.replace_at(3, %{
        id: "integrations",
        label: "Integrations",
        subtitle: "MCP · Remote",
        completed: 1
      })
      |> Kernel.++([
        %{id: "extras", label: "Extras", subtitle: "CLI · Sandbox", completed: 0}
      ])

    extras_step5_running_and_background = %{
      integrations_step4_typical
      | step_index: 4,
        steps: steps_five_extras,
        header: %{integrations_step4_typical.header | status_label: "5 of 5"},
        extras: %{
          install_cli: 0,
          cli_already_installed: 1,
          cli_status_note: "Already installed via Homebrew at /opt/homebrew/bin/minga.",
          approval_mode: 2,
          sandbox_enabled: 1,
          sandbox_available: 0,
          sandbox_status_note:
            "Seatbelt/bwrap unavailable; shell commands fall back to approved unconfined runs.",
          sandbox_tooltip:
            "When Seatbelt (macOS) or bubblewrap (Linux) is unavailable, Minga asks before running unconfined shell commands instead of silently bypassing confinement.",
          extension_source: 0,
          extensions: [
            %{
              id: "git_extended",
              label: "GitExtended",
              recommended: 1,
              selected: 1,
              supports_hex: 1,
              supported_sources_note: "Available from Hex and Git."
            },
            %{
              id: "org_mode",
              label: "Org Mode",
              recommended: 0,
              selected: 0,
              supports_hex: 0,
              supported_sources_note: "Git only until the next Hex release."
            }
          ],
          finish_tasks: [
            %{
              id: "write_config",
              label: "Save config.exs",
              status: 0,
              detail: "Waiting to write"
            },
            %{
              id: "register_mcp",
              label: "Register MCP harnesses",
              status: 1,
              detail: "Updating ~/.claude.json"
            },
            %{
              id: "cli_launcher",
              label: "Install minga CLI",
              status: 2,
              detail: "Already installed via Homebrew"
            },
            %{
              id: "ssh_bootstrap",
              label: "Bootstrap remote host",
              status: 3,
              detail: "Continuing in background"
            },
            %{
              id: "ai_plugins",
              label: "Activate AI plugins",
              status: 4,
              detail: "Saved for next launch"
            },
            %{
              id: "hex_ext",
              label: "Install Org Mode",
              status: 5,
              detail: "Switch source to Git to install"
            },
            %{
              id: "broken_hook",
              label: "Verify extra hook",
              status: 6,
              detail: "Permission denied"
            }
          ]
        },
        finish: %{
          phase: 1,
          apply_outcome: 0,
          status_text: "Applying setup…",
          recovery_text: "",
          restart_summary: "Restart Minga to activate selected extensions.",
          can_retry: 0,
          can_open_home: 0,
          can_continue_to_home: 0
        }
    }

    extras_step5_git_failed_retry = %{
      extras_step5_running_and_background
      | extras: %{
          extras_step5_running_and_background.extras
          | install_cli: 1,
            cli_already_installed: 0,
            cli_status_note: "Symlinks minga into ~/.local/bin/minga.",
            approval_mode: 1,
            sandbox_enabled: 1,
            sandbox_available: 1,
            sandbox_status_note: "Commands run confined with Seatbelt or bwrap.",
            sandbox_tooltip:
              "Sandbox restricts file writes and network access unless you approve an unconfined run.",
            extension_source: 1
        },
        finish: %{
          phase: 3,
          apply_outcome: 3,
          status_text: "1 setup step failed",
          recovery_text: "Retry failed steps or continue to Home.",
          restart_summary: "Restart Minga to activate saved extensions.",
          can_retry: 1,
          can_open_home: 0,
          can_continue_to_home: 1
        }
    }

    for {label, value} <- [
          {"hidden", hidden},
          {"keys_vim_macos", keys_vim_macos},
          {"keys_cua_linux", keys_cua_linux},
          {"appearance_macos", appearance_macos},
          {"appearance_linux_custom_font", appearance_linux_custom_font},
          {"save_error_custom_theme", save_error_custom_theme},
          {"ai_restart_pending", ai_restart_pending},
          {"ai_save_failed_home_disabled", ai_save_failed_home_disabled},
          {"integrations_step4_typical", integrations_step4_typical},
          {"integrations_step4_invalid_remote", integrations_step4_invalid_remote},
          {"extras_step5_running_and_background", extras_step5_running_and_background},
          {"extras_step5_git_failed_retry", extras_step5_git_failed_retry}
        ] do
      Messages.documented_inbound(
        "gui_onboarding",
        label,
        Schema.command_fields("gui_onboarding", value)
      )
    end
  end

  # ── gui_task_review ───────────────────────────────────────────────────────

  defp task_review_fixtures do
    header_id = {:header, 1}
    file_id = {:file, "lib/λ.ex"}

    nodes = [
      %{
        id: header_id,
        parent: nil,
        kind: :header,
        line: 0,
        data: %{},
        fields: [
          %{text: "Review", role: :title, range: {0, 6}, action: nil, requires_current?: false},
          %{
            text: "working",
            role: {:state, :working},
            range: {7, 14},
            action: {:select, 1},
            requires_current?: false
          }
        ]
      },
      %{
        id: file_id,
        parent: header_id,
        kind: :file,
        line: 2,
        data: %{new_file: true},
        fields: [
          %{
            text: "lib/λ.ex",
            role: :file,
            range: {0, 9},
            action: {:disclose, 2},
            requires_current?: false
          },
          %{
            text: "k",
            role: :keep_key,
            range: {10, 11},
            action: {:command, :keep},
            requires_current?: false
          },
          %{
            text: "r",
            role: :reject_key,
            range: {12, 13},
            action: {:command, :reject},
            requires_current?: true
          }
        ]
      }
    ]

    model = %TaskReview{
      window_id: 5,
      generation: 0xFFFF_FFFF_FFFF_FFFF,
      offer: 12,
      selected_line: 2,
      closed_groups: [4, 9],
      expandable_groups: %{file_id => true},
      nodes: nodes
    }

    identity = fn id ->
      Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(id)), case: :lower)
    end

    node_values = [
      %{
        id: identity.(header_id),
        parent_id: "",
        kind: 0,
        line: 0,
        flags: 0,
        fields: [
          %{role: 1, state: 0, action: 0, first_byte: 0, last_byte: 6, text: "Review"},
          %{role: 21, state: @working, action: 1, first_byte: 7, last_byte: 14, text: "working"}
        ]
      },
      %{
        id: identity.(file_id),
        parent_id: identity.(header_id),
        kind: 5,
        line: 2,
        flags: 3,
        fields: [
          %{role: 4, state: 0, action: 2, first_byte: 0, last_byte: 9, text: "lib/λ.ex"},
          %{
            role: 9,
            state: 0,
            action: 3,
            first_byte: 10,
            last_byte: 11,
            text: "k"
          },
          %{role: 10, state: 0, action: 4, first_byte: 12, last_byte: 13, text: "r"}
        ]
      }
    ]

    Messages.inbound(
      "gui_task_review",
      "nodes",
      encoded(TaskReviewEncoder.encode(model, Caches.new())),
      Schema.command_fields("gui_task_review", %{
        window_id: 5,
        generation: 0xFFFF_FFFF_FFFF_FFFF,
        offer: 12,
        selected_line: 2,
        closed_groups: [%{line: 4}, %{line: 9}],
        replace_nodes: 1,
        nodes: node_values
      })
    )
    |> List.wrap()
  end
end
