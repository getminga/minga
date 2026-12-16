defmodule Minga.Test.ProtocolGolden.Messages.Lifecycle do
  @moduledoc """
  Message golden fixtures for the frame transaction markers and the out-of-band lifecycle, font, clipboard and native-effect commands.
  """

  import Minga.Test.ProtocolGolden.Wire

  alias Minga.Test.ProtocolGolden.Messages
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
  alias MingaEditor.NativeIPC.OperationReceipt
  alias MingaEditor.PresentationTarget

  # Bytes that are not valid UTF-8: a lone continuation byte and an overlong lead.
  @invalid_utf8 <<"bad ", 0xFF, 0xFE, " text ", 0xC0>>
  @multibyte "Café λ 日本語 🚀"

  @spec fixtures() :: [Messages.fixture()]
  def fixtures do
    frame_fixtures() ++
      title_and_error_fixtures() ++
      cursor_fixtures() ++
      quit_fixtures() ++
      presentation_fixtures() ++
      font_fixtures() ++
      notification_fixtures() ++
      request_fixtures() ++
      clipboard_fixtures() ++
      extension_runtime_fixtures() ++
      file_location_fixtures() ++
      drop_result_fixtures()
  end

  defp frame_fixtures do
    [
      Messages.inbound(
        "begin_frame",
        "keyframe",
        Protocol.encode_begin_frame(1, 0, 1),
        record(frame_seq: u32(1), base_frame_seq: u32(0), generation: u32(1))
      ),
      Messages.inbound(
        "begin_frame",
        "delta",
        Protocol.encode_begin_frame(70_000, 69_999, 3),
        record(frame_seq: u32(70_000), base_frame_seq: u32(69_999), generation: u32(3))
      ),
      # The encoder masks a frame_seq past u32 to its low 32 bits.
      Messages.inbound(
        "begin_frame",
        "max_and_masked",
        Protocol.encode_begin_frame(0x1_0000_0005, 0xFFFF_FFFF, 0xFFFF_FFFF),
        record(frame_seq: u32(5), base_frame_seq: u32(0xFFFF_FFFF), generation: u32(0xFFFF_FFFF))
      ),
      Messages.inbound(
        "commit_frame",
        "no_input",
        Protocol.encode_commit_frame(1),
        record(frame_seq: u32(1), input_seq: u32(0))
      ),
      Messages.inbound(
        "commit_frame",
        "with_input",
        Protocol.encode_commit_frame(42, 17),
        record(frame_seq: u32(42), input_seq: u32(17))
      ),
      Messages.inbound(
        "commit_frame",
        "max",
        Protocol.encode_commit_frame(0xFFFF_FFFF, 0xFFFF_FFFF),
        record(frame_seq: u32(0xFFFF_FFFF), input_seq: u32(0xFFFF_FFFF))
      ),
      Messages.inbound(
        "renderer_shutdown",
        "basic",
        Protocol.encode_renderer_shutdown(),
        record([])
      ),
      Messages.inbound(
        "reset_probe",
        "basic",
        Protocol.encode_reset_probe(1),
        record(epoch: u32(1))
      ),
      Messages.inbound(
        "reset_probe",
        "max",
        Protocol.encode_reset_probe(0xFFFF_FFFF),
        record(epoch: u32(0xFFFF_FFFF))
      )
    ]
  end

  defp title_and_error_fixtures do
    for {label, text} <- [
          {"empty", ""},
          {"ascii", "main.ex - minga"},
          {"multibyte", @multibyte},
          {"invalid_utf8", @invalid_utf8}
        ],
        {message, encode} <- [
          {"set_title", &Protocol.encode_set_title/1},
          {"protocol_error", &Protocol.encode_protocol_error/1}
        ] do
      Messages.inbound(message, label, encode.(text), record(message_field(message, text)))
    end
  end

  defp message_field("set_title", text), do: [title: rest_str(text)]
  defp message_field("protocol_error", text), do: [message: rest_str(text)]

  defp cursor_fixtures do
    # set_cursor_shape has no encoder in lib/: the cursor shape travels in the gui_window_content header. These fixtures follow docs/PROTOCOL.md.
    shapes =
      for {label, shape} <- [{"block", 0}, {"beam", 1}, {"underline", 2}] do
        body = record(shape: u8(shape))

        Messages.inbound(
          "set_cursor_shape",
          label,
          bytes(record([{nil, u8(0x15)}, {nil, body}])),
          body,
          "protocol_docs"
        )
      end

    bg =
      for {label, rgb} <- [{"black", 0x000000}, {"theme", 0x1E2127}, {"white", 0xFFFFFF}] do
        Messages.inbound(
          "set_window_bg",
          label,
          Protocol.encode_set_window_bg(rgb),
          record(
            r: u8(Bitwise.bsr(rgb, 16)),
            g: u8(Bitwise.band(Bitwise.bsr(rgb, 8), 0xFF)),
            b: u8(Bitwise.band(rgb, 0xFF))
          )
        )
      end

    link =
      for {label, active, byte} <- [{"active", true, 1}, {"inactive", false, 0}] do
        Messages.inbound(
          "set_link_cursor",
          label,
          Protocol.encode_set_link_cursor(active),
          record(active: u8(byte))
        )
      end

    shapes ++ bg ++ link
  end

  defp quit_fixtures do
    long = String.duplicate("é", 16_001)
    # 32,002 bytes; the encoder keeps at most 32,000 at a character boundary.
    truncated = String.duplicate("é", 16_000)

    for {label, args, expected} <- [
          {"needs_decision", [7, :needs_decision, 3], [7, 0, 3, "", ""]},
          {"proceeding", [8, :proceeding, 0], [8, 1, 0, "", ""]},
          {"cancelled", [0xFFFF_FFFF, :cancelled, 0], [0xFFFF_FFFF, 2, 0, "", ""]},
          {"save_failed", [9, :save_failed, 1, "notes λ.md", "permission denied"],
           [9, 3, 1, "notes λ.md", "permission denied"]},
          {"dirty_count_clamped", [10, :needs_decision, 70_000], [10, 0, 0xFFFF, "", ""]},
          {"invalid_utf8_name", [11, :save_failed, 1, @invalid_utf8, ""],
           [11, 3, 1, @invalid_utf8, ""]},
          {"truncated_detail", [12, :save_failed, 1, "a", long], [12, 3, 1, "a", truncated]}
        ] do
      [request_id, outcome, dirty_count, buffer_name, detail] = expected

      Messages.inbound(
        "application_quit_response",
        label,
        apply(Protocol, :encode_application_quit_response, args),
        record(
          request_id: u32(request_id),
          outcome: u8(outcome),
          dirty_count: u16(dirty_count),
          buffer_name: str16(buffer_name),
          detail: str16(detail)
        )
      )
    end
  end

  defp presentation_fixtures do
    targets =
      for {label, token, window, revision, focus} <- [
            {"focus_required", 1, 3, 9, true},
            {"no_focus", 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF, 0xFFFF_FFFF, false}
          ] do
        target = %PresentationTarget{token: token, window_id: window, focus_required: focus}

        Messages.inbound(
          "presentation_target",
          label,
          Protocol.encode_presentation_target(target, revision),
          record(
            token: u64(token),
            window_id: u16(window),
            revision: u32(revision),
            focus_required: u8(if(focus, do: 1, else: 0))
          )
        )
      end

    operations =
      for {label, operation_id, token, window, revision} <- [
            {"editor_visible_focused", 5, 77, 2, 4},
            {"max", 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF, 0xFFFF_FFFF}
          ] do
        receipt = %OperationReceipt{
          app_instance_id: "app",
          core_instance_id: "core",
          operation_id: operation_id,
          kind: :open,
          target: %OperationReceipt.Target{
            token: token,
            kind: :open,
            path: "/tmp/a",
            window_id: window
          },
          postcondition: :editor_visible_focused,
          phase: :applied,
          application_revision: revision,
          admitted_at_ms: 0
        }

        Messages.inbound(
          "presentation_operation",
          label,
          Protocol.encode_presentation_operation(receipt),
          record(
            operation_id: u64(operation_id),
            target_token: u64(token),
            window_id: u16(window),
            application_revision: u32(revision),
            postcondition: u8(1)
          )
        )
      end

    targets ++ operations
  end

  defp font_fixtures do
    weights = [:thin, :light, :regular, :medium, :semibold, :bold, :heavy, :black]

    fonts =
      for {weight, byte} <- Enum.with_index(weights) do
        family = if weight == :regular, do: "JetBrains Mono", else: "Fira Code"
        ligatures = rem(byte, 2) == 0

        Messages.inbound(
          "set_font",
          "weight_#{weight}",
          Protocol.encode_set_font(family, 13 + byte, ligatures, weight),
          record(
            size: u16(13 + byte),
            weight: u8(byte),
            ligatures: u8(if(ligatures, do: 1, else: 0)),
            name: str16(family)
          )
        )
      end ++
        [
          Messages.inbound(
            "set_font",
            "multibyte_name_max_size",
            Protocol.encode_set_font("源ノ角ゴシック Code", 0xFFFF, true, :bold),
            record(
              size: u16(0xFFFF),
              weight: u8(5),
              ligatures: u8(1),
              name: str16("源ノ角ゴシック Code")
            )
          ),
          # An unknown weight falls back to regular.
          Messages.inbound(
            "set_font",
            "unknown_weight",
            Protocol.encode_set_font("Menlo", 12, false, :ultra),
            record(size: u16(12), weight: u8(2), ligatures: u8(0), name: str16("Menlo"))
          )
        ]

    many = for n <- 1..255, do: "Font #{n}"

    fallbacks =
      for {label, families} <- [
            {"empty", []},
            {"typical", ["Symbols Nerd Font", "Noto Color Emoji", "Apple Symbols λ"]},
            {"max_count", many},
            {"invalid_utf8", [@invalid_utf8]}
          ] do
        Messages.inbound(
          "set_font_fallback",
          label,
          Protocol.encode_set_font_fallback(families),
          record(families: list(8, Enum.map(families, &str16/1)))
        )
      end

    registered =
      for {label, id, family} <- [
            {"primary", 0, "Menlo"},
            {"secondary_max", 255, "Noto Sans 日本"},
            {"empty_name", 1, ""}
          ] do
        Messages.inbound(
          "register_font",
          label,
          Protocol.encode_register_font(id, family),
          record(font_id: u8(id), name: str16(family))
        )
      end

    fonts ++ fallbacks ++ registered
  end

  defp notification_fixtures do
    identity = Base.decode16!("00112233445566778899AABBCCDDEEFF")

    for {kind, byte} <- [needs_you: 1, withdrawn: 2, bell: 3, desktop: 4, bell_and_desktop: 5] do
      Messages.inbound(
        "agent_desktop_notification",
        Atom.to_string(kind),
        Protocol.encode_agent_desktop_notification(kind, identity),
        record(kind: u8(byte), identity: fixed(identity))
      )
    end
  end

  defp request_fixtures do
    for {label, id, type, byte, path} <- [
          {"open", 1, :open, 0, ""},
          {"save_as", 0xFFFF_FFFF, :save_as, 1, "/home/me/notes λ.md"},
          {"save_as_invalid_utf8", 2, :save_as, 1, @invalid_utf8}
        ] do
      Messages.inbound(
        "gui_request",
        label,
        Protocol.encode_gui_request(id, type, path),
        record(request_id: u32(id), request_type: u8(byte), suggested_path: str16(path))
      )
    end
  end

  defp clipboard_fixtures do
    for {label, text, target, byte} <- [
          {"general_empty", "", :general, 0},
          {"general", "line one\nline two", :general, 0},
          {"find_multibyte", @multibyte, :find, 1},
          {"general_invalid_utf8", @invalid_utf8, :general, 0}
        ] do
      Messages.inbound(
        "clipboard_write",
        label,
        ProtocolGUI.encode_clipboard_write(text, target),
        record(target: u8(byte), text: str32(text))
      )
    end
  end

  defp extension_runtime_fixtures do
    for {label, id, channel, payload} <- [
          {"empty_payload", "minga_tasks", "tasks", ""},
          {"binary_payload", "minga_tasks", "tasks", <<0, 1, 2, 255, 254>>},
          {"multibyte_names", "ext.λ", "κανάλι", "{\"ok\":true}"}
        ] do
      Messages.inbound(
        "gui_extension_runtime",
        label,
        ProtocolGUI.encode_gui_extension_runtime(id, channel, payload),
        record(extension_id: str16(id), channel: str16(channel), payload: fixed(payload))
      )
    end
  end

  defp file_location_fixtures do
    for {label, kind, byte, path} <- [
          {"reveal", :reveal, 0, "/Users/me/src/minga/lib/minga.ex"},
          {"terminal", :terminal, 1, "/Users/me/src/日本"},
          {"reveal_invalid_utf8", :reveal, 0, "/tmp/" <> @invalid_utf8}
        ] do
      Messages.inbound(
        "gui_file_location_action",
        label,
        Protocol.encode_file_location_action(kind, path),
        record(kind: u8(byte), path: str16(path))
      )
    end
  end

  defp drop_result_fixtures do
    for {label, id, outcome, byte, text} <- [
          {"attached", 1, :attached, 0, "Attached 2 images"},
          {"refused", 0xFFFF_FFFF, :refused, 1, ""},
          {"opened", 7, :opened, 2, "Opened café.md"}
        ] do
      Messages.inbound(
        "gui_drop_result",
        label,
        Protocol.encode_drop_result(id, outcome, text),
        record(drop_id: u32(id), outcome: u8(byte), announcement: str16(text))
      )
    end
  end
end
