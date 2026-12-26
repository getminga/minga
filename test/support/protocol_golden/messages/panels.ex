defmodule Minga.Test.ProtocolGolden.Messages.Panels do
  @moduledoc """
  Message golden fixtures for the schema-generated `beam_to_frontend` opcodes whose schema entry describes only the start of the payload (#5508): notifications, the edit timeline, extension overlays and extension panels.

  Each fixture is a whole command in its populated form, as the production encoder writes it, described with the field names `docs/GUI_PROTOCOL.md` and the encoder use. `gui_notifications` pins its first payload byte as the payload version (2), which the schema calls `visible`.
  """

  import Minga.Test.ProtocolGolden.Wire

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.EditTimelineEncoder
  alias Minga.Frontend.Adapter.GUI.ExtensionOverlayEncoder
  alias Minga.Frontend.Adapter.GUI.NotificationsEncoder
  alias Minga.RenderModel.UI.EditTimeline
  alias Minga.RenderModel.UI.EditTimeline.Entry, as: TimelineEntry
  alias Minga.RenderModel.UI.EditTimeline.FileEntry
  alias Minga.RenderModel.UI.ExtensionOverlay
  alias Minga.RenderModel.UI.ExtensionOverlay.Entry, as: OverlayEntry
  alias Minga.RenderModel.UI.Notifications
  alias Minga.Test.ProtocolGolden.Messages

  @invalid_utf8 <<"bad ", 0xFF, 0xFE, " text ", 0xC0>>

  @spec fixtures() :: [Messages.fixture()]
  def fixtures do
    notification_fixtures() ++
      edit_timeline_fixtures() ++
      extension_overlay_fixtures()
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
end
