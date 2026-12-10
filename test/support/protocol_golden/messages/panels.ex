defmodule Minga.Test.ProtocolGolden.Messages.Panels do
  @moduledoc """
  Message golden fixtures for the schema-generated `beam_to_frontend` opcodes whose schema entry describes only the start of the payload (#5508): notifications, the edit timeline, extension overlays and extension panels.

  Each fixture is a whole command in its populated form, as the production encoder writes it, described with the field names `docs/GUI_PROTOCOL.md` and the encoder use. `gui_notifications` pins its first payload byte as the payload version (2), which the schema calls `visible`.
  """

  import Minga.Test.ProtocolGolden.Wire

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.EditTimelineEncoder
  alias Minga.Frontend.Adapter.GUI.ExtensionOverlayEncoder
  alias Minga.Frontend.Adapter.GUI.ExtensionPanelEncoder
  alias Minga.Frontend.Adapter.GUI.NotificationsEncoder
  alias Minga.RenderModel.UI.EditTimeline
  alias Minga.RenderModel.UI.EditTimeline.Entry, as: TimelineEntry
  alias Minga.RenderModel.UI.EditTimeline.FileEntry
  alias Minga.RenderModel.UI.ExtensionOverlay
  alias Minga.RenderModel.UI.ExtensionOverlay.Entry, as: OverlayEntry
  alias Minga.RenderModel.UI.ExtensionPanel
  alias Minga.RenderModel.UI.ExtensionPanel.Content.KeyValue
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Progress
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Separator
  alias Minga.RenderModel.UI.ExtensionPanel.Content.StyledRun
  alias Minga.RenderModel.UI.ExtensionPanel.Content.StyledText
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Table
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Text
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Tree
  alias Minga.RenderModel.UI.ExtensionPanel.Content.TreeNode
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Unknown
  alias Minga.RenderModel.UI.ExtensionPanel.Panel
  alias Minga.RenderModel.UI.Notifications
  alias Minga.Test.ProtocolGolden.Messages

  @invalid_utf8 <<"bad ", 0xFF, 0xFE, " text ", 0xC0>>

  @spec fixtures() :: [Messages.fixture()]
  def fixtures do
    notification_fixtures() ++
      edit_timeline_fixtures() ++
      extension_overlay_fixtures() ++
      extension_panel_fixtures()
  end

  @spec encoded({binary() | nil, Caches.t()}) :: binary()
  defp encoded({bytes, _caches}) when is_binary(bytes), do: bytes

  @spec bool(boolean()) :: 0 | 1
  defp bool(true), do: 1
  defp bool(false), do: 0

  # ── gui_notifications ─────────────────────────────────────────────────────

  @levels %{info: 0, warning: 1, error: 2, success: 3, progress: 4}

  defp notification_fixtures do
    error = %{
      id: "n-1",
      level: :error,
      title: "Build failed",
      body: "mix compile exited with 1",
      source: "build",
      repeat_count: 3,
      actions: [
        %{id: "retry", label: "Retry", key: "SPC b r"},
        %{id: "messages", label: "Messages", key: ""}
      ],
      dismissable: true,
      auto_dismiss_ms: nil,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_042
    }

    every_level =
      for {level, _value} <- Enum.sort_by(@levels, &elem(&1, 1)) do
        %{
          error
          | id: "n-#{level}",
            level: level,
            actions: [],
            dismissable: false,
            auto_dismiss_ms: 4000,
            repeat_count: 1
        }
      end

    cases = [
      {"empty", []},
      {"typical", [error]},
      {"every_level", every_level},
      {"multibyte_and_invalid_utf8",
       [
         %{
           error
           | id: "café-λ",
             title: "Échec λ",
             body: @invalid_utf8,
             source: "ünïcödé",
             actions: [%{id: @invalid_utf8, label: "Réessayer", key: "SPC λ"}],
             auto_dismiss_ms: 0xFFFF_FFFE,
             created_at: 0xFFFF_FFFF_FFFF_FFFF,
             updated_at: 0,
             repeat_count: 0xFFFF
         }
       ]},
      {"max_counts",
       [
         %{error | actions: for(i <- 1..255, do: %{id: "a#{i}", label: "A#{i}", key: "k"})}
         | for(i <- 1..9, do: %{error | id: "n#{i}", actions: []})
       ]}
    ]

    for {label, items} <- cases do
      Messages.inbound(
        "gui_notifications",
        label,
        encoded(NotificationsEncoder.encode(%Notifications{items: items}, Caches.new())),
        record(
          version: u8(2),
          notifications:
            list(
              16,
              for n <- items do
                record(
                  id: str16(n.id),
                  level: u8(Map.fetch!(@levels, n.level)),
                  flags: u8(bool(n.dismissable)),
                  created_at: u64(n.created_at),
                  updated_at: u64(n.updated_at),
                  auto_dismiss_ms: u32(n.auto_dismiss_ms || 0xFFFF_FFFF),
                  title: str16(n.title),
                  body: str16(n.body),
                  source: str16(n.source),
                  repeat_count: u16(n.repeat_count),
                  actions:
                    list(
                      8,
                      for(
                        a <- n.actions,
                        do: record(id: str16(a.id), label: str16(a.label), key: str16(a.key))
                      )
                    )
                )
              end
            )
        )
      )
    end
  end

  # ── gui_edit_timeline ─────────────────────────────────────────────────────

  @review_statuses %{
    pending: 0,
    reviewing: 1,
    counts_unavailable: 2,
    reviewing_counts_unavailable: 3
  }

  defp edit_timeline_fixtures do
    entries = [
      %TimelineEntry{index: 0, tool_name: "edit_file", timestamp_delta: 0, entry_id: "e-0"},
      %TimelineEntry{index: 1, tool_name: "write_file", timestamp_delta: 1200, entry_id: "e-1"}
    ]

    files =
      for {{status, _value}, i} <- Enum.with_index(Enum.sort_by(@review_statuses, &elem(&1, 1))) do
        %FileEntry{
          path: "lib/file_#{i}.ex",
          entry_count: i + 1,
          lines_added: 10 * i,
          lines_removed: i,
          review_status: status
        }
      end

    typical = %EditTimeline{
      visible?: true,
      generation: 7,
      viewing_index: 1,
      entries: entries,
      files: files
    }

    cases = [
      {"hidden", %EditTimeline{visible?: false}},
      {"hidden_with_entries", %{typical | visible?: false}},
      {"typical", typical},
      {"empty_lists", %EditTimeline{visible?: true, generation: 1}},
      {"multibyte_and_invalid_utf8",
       %EditTimeline{
         visible?: true,
         generation: 0xFFFF_FFFF,
         viewing_index: 0xFFFE,
         entries: [
           %TimelineEntry{
             index: 255,
             tool_name: "édit_λ",
             timestamp_delta: 0xFFFF_FFFF,
             entry_id: @invalid_utf8
           }
         ],
         files: [
           %FileEntry{
             path: @invalid_utf8,
             entry_count: 255,
             lines_added: 0xFFFF_FFFF,
             lines_removed: 0xFFFF_FFFF
           }
         ]
       }},
      {"max_counts",
       %EditTimeline{
         visible?: true,
         generation: 3,
         entries:
           for(
             i <- 0..254,
             do: %TimelineEntry{index: i, tool_name: "t", timestamp_delta: i, entry_id: "#{i}"}
           ),
         files: for(i <- 1..255, do: %FileEntry{path: "f#{i}", entry_count: 1})
       }}
    ]

    for {label, model} <- cases do
      Messages.inbound(
        "gui_edit_timeline",
        label,
        encoded(EditTimelineEncoder.encode(model, Caches.new())),
        edit_timeline_body(model)
      )
    end
  end

  defp edit_timeline_body(%EditTimeline{} = m) do
    head = [
      visible: u8(bool(m.visible?)),
      viewing_index: u16(m.viewing_index || 0xFFFF),
      entries:
        list(
          8,
          for(
            e <- m.entries,
            do:
              record(
                index: u8(e.index),
                tool_name: str8(e.tool_name),
                timestamp_delta: u32(e.timestamp_delta)
              )
          )
        ),
      files:
        list(
          8,
          for f <- m.files do
            record(
              path: str16(f.path),
              entry_count: u8(f.entry_count),
              lines_added: u32(f.lines_added),
              lines_removed: u32(f.lines_removed),
              review_status: u8(Map.fetch!(@review_statuses, f.review_status))
            )
          end
        )
    ]

    # A visible timeline appends the activation generation and one id per entry; a hidden one stops after the files.
    tail =
      case m.visible? do
        true ->
          [
            generation: u32(m.generation),
            entry_ids: list(nil, for(e <- m.entries, do: str16(e.entry_id)))
          ]

        false ->
          []
      end

    record(head ++ tail)
  end

  # ── gui_extension_overlay ─────────────────────────────────────────────────

  @shapes %{cursor: 0, cursor_with_label: 1, label: 2, indicator: 3}

  defp extension_overlay_fixtures do
    entry = %OverlayEntry{
      extension: :collab,
      overlay_id: "peer-1",
      window_id: 2,
      row: 10,
      col: 4,
      shape: :cursor_with_label,
      fg: 0x61AFEF,
      opacity: 200,
      content: "alice"
    }

    every_shape =
      for {shape, _} <- Enum.sort_by(@shapes, &elem(&1, 1)), do: %{entry | shape: shape}

    cases = [
      {"empty", []},
      {"typical", [entry]},
      {"every_shape", every_shape},
      {"multibyte_and_invalid_utf8",
       [
         %{
           entry
           | extension: "ëxt",
             overlay_id: "λ",
             content: @invalid_utf8,
             window_id: 0xFFFF,
             row: 0xFFFF,
             col: 0xFFFF,
             fg: 0xFFFFFF,
             opacity: 255
         }
       ]},
      {"max_counts", for(i <- 1..255, do: %{entry | overlay_id: "o#{i}"})}
    ]

    for {label, entries} <- cases do
      Messages.inbound(
        "gui_extension_overlay",
        label,
        ExtensionOverlayEncoder.encode_command(%ExtensionOverlay{entries: entries}),
        record(
          entries:
            list(
              8,
              for e <- entries do
                record(
                  extension: str8(to_string(e.extension)),
                  overlay_id: str8(to_string(e.overlay_id)),
                  window_id: u16(e.window_id),
                  row: u16(e.row),
                  col: u16(e.col),
                  shape: u8(Map.fetch!(@shapes, e.shape)),
                  fg: rgb(e.fg),
                  opacity: u8(e.opacity),
                  content: str16(e.content)
                )
              end
            )
        )
      )
    end
  end

  # ── gui_extension_panel ───────────────────────────────────────────────────

  defp extension_panel_fixtures do
    tree = %Tree{
      nodes: [
        %TreeNode{
          label: "lib",
          expanded?: true,
          children: [
            %TreeNode{label: "minga.ex", expanded?: false, children: []},
            %TreeNode{
              label: "minga",
              expanded?: false,
              children: [%TreeNode{label: "λ.ex", expanded?: false, children: []}]
            }
          ]
        },
        %TreeNode{label: "test", expanded?: false, children: []}
      ]
    }

    every_block = [
      %Text{text: "Plain text"},
      %StyledText{
        runs: [
          %StyledRun{text: "bold", fg: 0xE06C75, attrs: %{bold?: true}},
          %StyledRun{text: "italic", fg: 0x98C379, attrs: %{italic?: true}},
          %StyledRun{text: "both", fg: 0x000000, attrs: %{bold?: true, italic?: true}},
          %StyledRun{text: "none", fg: 0xFFFFFF, attrs: %{}}
        ]
      },
      %Table{
        columns: ["Name", "State"],
        rows: [["build", "ok"], ["test", "failed"]],
        selected: 1
      },
      %Table{columns: ["Only"], rows: [], selected: nil},
      %KeyValue{pairs: [{"Branch", "main"}, {"Ahead", "2"}]},
      %Separator{},
      %Progress{label: "Indexing", percent: 0.42},
      tree,
      %Unknown{}
    ]

    panel = %Panel{
      extension: "tasks",
      panel_id: "runs",
      title: "Runs",
      position: :bottom,
      size: {:percent, 30},
      visible?: true,
      content: [%Text{text: "3 runs"}]
    }

    cases = [
      {"empty", []},
      {"typical", [panel]},
      {"every_block_kind", [%{panel | content: every_block}]},
      {"every_position_and_size",
       [
         panel,
         %{panel | panel_id: "side", position: :right, size: {:lines, 12}, visible?: false},
         %{panel | panel_id: "float", position: :float, size: {:percent, 100}, content: []}
       ]},
      {"multibyte_and_invalid_utf8",
       [
         %{
           panel
           | extension: "ëxt",
             panel_id: "λ",
             title: @invalid_utf8,
             content: [
               %Text{text: "Café λ → ü"},
               %KeyValue{pairs: [{@invalid_utf8, "naïve"}]},
               %Table{columns: [@invalid_utf8], rows: [["λ"]], selected: 0}
             ]
         }
       ]},
      {"max_counts",
       [
         %{
           panel
           | content: [
               %Table{
                 columns: for(i <- 1..255, do: "c#{i}"),
                 rows: for(_ <- 1..2, do: for(_ <- 1..255, do: "")),
                 selected: 65_534
               }
               | for(i <- 1..254, do: %Text{text: "#{i}"})
             ]
         }
         | for(i <- 1..254, do: %{panel | panel_id: "p#{i}", content: []})
       ]}
    ]

    for {label, panels} <- cases do
      Messages.inbound(
        "gui_extension_panel",
        label,
        ExtensionPanelEncoder.encode_command(%ExtensionPanel{panels: panels}),
        record(panels: list(8, Enum.map(panels, &panel/1)))
      )
    end
  end

  @positions %{bottom: 0, right: 1, float: 2}

  defp panel(%Panel{} = p) do
    {size_type, size_value} =
      case p.size do
        {:percent, v} -> {0, v}
        {:lines, v} -> {1, v}
      end

    record(
      extension: str8(p.extension),
      panel_id: str8(p.panel_id),
      title: str8(p.title),
      position: u8(Map.fetch!(@positions, p.position)),
      size_type: u8(size_type),
      size_value: u8(size_value),
      visible: u8(bool(p.visible?)),
      blocks: list(8, Enum.map(p.content, &block/1))
    )
  end

  # Each block starts with its kind byte: 0 text, 1 styled text, 2 table, 3 key-value, 4 separator, 5 progress, 6 tree, 255 unknown.
  defp block(%Text{text: text}), do: record(kind: u8(0), text: str16(text))

  defp block(%StyledText{runs: runs}) do
    record(
      kind: u8(1),
      runs:
        list(
          8,
          for r <- runs do
            record(
              text: str16(r.text),
              fg: rgb(r.fg),
              bold: u8(bool(Map.get(r.attrs, :bold?, false))),
              italic: u8(bool(Map.get(r.attrs, :italic?, false)))
            )
          end
        )
    )
  end

  # The column count and the row count come before `selected`, and the columns and rows after it, so both counts are framing here. Each row carries one cell per column.
  defp block(%Table{} = t) do
    record([
      {:kind, u8(2)},
      {nil, u8(length(t.columns))},
      {nil, u16(length(t.rows))},
      {:selected, u16(t.selected || 0xFFFF)},
      {:columns, list(nil, Enum.map(t.columns, &str16/1))},
      {:rows, list(nil, for(row <- t.rows, do: list(nil, Enum.map(row, &str16/1))))}
    ])
  end

  defp block(%KeyValue{pairs: pairs}) do
    record(
      kind: u8(3),
      pairs: list(8, for({k, v} <- pairs, do: record(key: str16(k), value: str16(v))))
    )
  end

  defp block(%Separator{}), do: record(kind: u8(4))

  defp block(%Progress{label: label, percent: percent}),
    do: record(kind: u8(5), label: str16(label), percent: u16(round(percent * 100)))

  defp block(%Tree{nodes: nodes}), do: record(kind: u8(6), nodes: sized(16, tree_nodes(nodes)))
  defp block(%Unknown{}), do: record(kind: u8(255))

  # A node's child count is written twice: once in the node, then again at the start of its children's own counted list.
  defp tree_nodes(nodes) do
    list(
      8,
      for n <- nodes do
        record([
          {:label, str16(n.label)},
          {:expanded, u8(bool(n.expanded?))},
          {nil, u8(length(n.children))},
          {:children, tree_nodes(n.children)}
        ])
      end
    )
  end
end
