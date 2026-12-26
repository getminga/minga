defmodule Minga.Test.ProtocolGolden.Messages.Panels do
  @moduledoc """
  Message golden fixtures for the schema-generated `beam_to_frontend` opcodes whose schema entry describes only the start of the payload (#5508): notifications, the edit timeline, extension overlays and extension panels.

  Each fixture is a whole command in its populated form, as the production encoder writes it, described with the field names `docs/GUI_PROTOCOL.md` and the encoder use. `gui_notifications` pins its first payload byte as the payload version (2), which the schema calls `visible`.
  """

  import Minga.Test.ProtocolGolden.Wire

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.ExtensionOverlayEncoder
  alias Minga.Frontend.Adapter.GUI.NotificationsEncoder
  alias Minga.RenderModel.UI.ExtensionOverlay
  alias Minga.RenderModel.UI.ExtensionOverlay.Entry, as: OverlayEntry
  alias Minga.RenderModel.UI.Notifications
  alias Minga.Test.ProtocolGolden.Messages

  @invalid_utf8 <<"bad ", 0xFF, 0xFE, " text ", 0xC0>>

  @spec fixtures() :: [Messages.fixture()]
  def fixtures do
    notification_fixtures() ++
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
