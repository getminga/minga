defmodule Minga.Test.ProtocolGolden.Messages.Input do
  @moduledoc """
  Message golden fixtures for every frontend-to-BEAM opcode except `gui_action`, which `Minga.Test.ProtocolGolden.Messages.GuiActions` covers.

  Each fixture's bytes come from the layout in `docs/PROTOCOL.md`, and the BEAM's real decoder, `MingaEditor.Frontend.Protocol.decode_event/1`, must read them as the term the fixture states. Field names follow the docs; operation_native_result, which the docs do not lay out, uses the decoder's binary pattern names.
  """

  import Minga.Test.ProtocolGolden.Wire

  alias Minga.Test.ProtocolGolden.Messages
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Frontend.Protocol.ScrollBatch
  alias MingaEditor.Frontend.ResourcePolicy
  alias MingaEditor.Frontend.TerminalReport
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.NativeIPC.NativePresentationObservation
  alias MingaEditor.NativeIPC.OperationNativeResult
  alias MingaEditor.NativeIPC.OperationReceipt.Evidence

  @invalid_utf8 <<"bad ", 0xFF, 0xFE, " text ", 0xC0>>
  @multibyte "Café λ 日本語 🚀"

  @spec fixtures() :: [Messages.fixture()]
  def fixtures do
    Enum.concat([
      key_press(),
      resize(),
      ready(),
      mouse_event(),
      capabilities_updated(),
      paste_event(),
      frame_status(),
      application_quit(),
      native_ipc(),
      editor_text_event(),
      text_presentation_state(),
      sidebar_capacity(),
      scrolling(),
      input_barrier(),
      log_message(),
      terminal_report(),
      frontend_foreground()
    ])
  end

  defp fixture(message, case_name, body, beam),
    do: Messages.outbound(message, case_name, body, &Protocol.decode_event/1, {:ok, beam})

  defp sidebar_capacity do
    for {name, slots} <- [{"no_room", 0}, {"both_edges", 2}] do
      fixture(
        "sidebar_capacity",
        name,
        record(
          window_token: u64(0x1_0000_0001),
          layout_epoch: u64(3),
          sample_seq: u64(7),
          slots: u8(slots)
        ),
        {:sidebar_capacity, 0x1_0000_0001, 3, 7, slots}
      )
    end
  end

  defp key_press do
    [
      fixture(
        "key_press",
        "no_offer",
        record(codepoint: u32(?a), modifiers: u8(0), seq: u32(1)),
        {:key_press, ?a, 0, 1}
      ),
      fixture(
        "key_press",
        "every_modifier",
        record(codepoint: u32(0x1F680), modifiers: u8(0x0F), seq: u32(0xFFFF_FFFF)),
        {:key_press, 0x1F680, 0x0F, 0xFFFF_FFFF}
      ),
      fixture(
        "key_press",
        "with_offer",
        record(
          codepoint: u32(13),
          modifiers: u8(0),
          seq: u32(7),
          offer: u64(0xFFFF_FFFF_FFFF_FFFF)
        ),
        {:key_press, 13, 0, 7, 0xFFFF_FFFF_FFFF_FFFF}
      )
    ]
  end

  defp resize do
    [
      fixture("resize", "typical", record(width: u16(120), height: u16(40)), {:resize, 120, 40}),
      fixture(
        "resize",
        "max",
        record(width: u16(0xFFFF), height: u16(0xFFFF)),
        {:resize, 0xFFFF, 0xFFFF}
      ),
      # protocol_version 105: the columns each editor pane's text stops short of its edge.
      fixture(
        "resize",
        "text_inset",
        record(width: u16(120), height: u16(40), text_inset: u8(3)),
        {:resize, 120, 40, 3}
      )
    ]
  end

  # Capability format 2: a terminal. Format 2 leaves the platform to the frontend type, so a terminal keeps it host-independent.
  defp caps_v2 do
    record(
      frontend_type: u8(0),
      color_depth: u8(1),
      unicode_width: u8(1),
      image_support: u8(1),
      float_support: u8(0),
      text_rendering: u8(0),
      semantic_ui: u8(1),
      resource_policy_version: u8(1),
      max_frame_bytes: u32(67_108_864),
      max_frame_commands: u32(0),
      max_window_rows: u32(0)
    )
  end

  defp caps_v2_term do
    %Capabilities{
      frontend_type: :tui,
      color_depth: :color_256,
      unicode_width: :unicode_15,
      image_support: :kitty,
      float_support: :emulated,
      text_rendering: :monospace,
      semantic_ui: true,
      resource_policy: ResourcePolicy.new(1, 67_108_864, 0, 0),
      platform: :tui,
      presentation_boundary: :none,
      focus_evidence: :none
    }
  end

  # Capability format 3 adds the platform, presentation boundary and focus evidence.
  defp caps_v3 do
    record(
      frontend_type: u8(1),
      color_depth: u8(2),
      unicode_width: u8(0),
      image_support: u8(3),
      float_support: u8(1),
      text_rendering: u8(1),
      semantic_ui: u8(1),
      resource_policy_version: u8(1),
      max_frame_bytes: u32(0xFFFF_FFFF),
      max_frame_commands: u32(1),
      max_window_rows: u32(2),
      platform: u8(2),
      presentation_boundary: u8(2),
      focus_evidence: u8(1)
    )
  end

  defp caps_v3_term do
    %Capabilities{
      frontend_type: :native_gui,
      color_depth: :rgb,
      unicode_width: :wcwidth,
      image_support: :native,
      float_support: :native,
      text_rendering: :proportional,
      semantic_ui: true,
      resource_policy: ResourcePolicy.new(1, 0xFFFF_FFFF, 1, 2),
      platform: :gtk4,
      presentation_boundary: :metal_drawable_completed,
      focus_evidence: :native_app_focus
    }
  end

  # Capability format 4 adds chrome_flags (bit 0 = 0x01 has_header_bar).
  defp caps_v4(chrome_flags) do
    record(
      frontend_type: u8(1),
      color_depth: u8(2),
      unicode_width: u8(0),
      image_support: u8(3),
      float_support: u8(1),
      text_rendering: u8(1),
      semantic_ui: u8(1),
      resource_policy_version: u8(1),
      max_frame_bytes: u32(0xFFFF_FFFF),
      max_frame_commands: u32(1),
      max_window_rows: u32(2),
      platform: u8(1),
      presentation_boundary: u8(2),
      focus_evidence: u8(1),
      chrome_flags: u8(chrome_flags)
    )
  end

  defp caps_v4_term(has_header_bar?) do
    %Capabilities{
      frontend_type: :native_gui,
      color_depth: :rgb,
      unicode_width: :wcwidth,
      image_support: :native,
      float_support: :native,
      text_rendering: :proportional,
      semantic_ui: true,
      resource_policy: ResourcePolicy.new(1, 0xFFFF_FFFF, 1, 2),
      platform: :macos,
      presentation_boundary: :metal_drawable_completed,
      focus_evidence: :native_app_focus,
      has_header_bar: has_header_bar?
    }
  end

  defp caps(version, node), do: [caps_version: u8(version), capabilities: sized(8, node)]

  defp ready do
    [
      fixture(
        "ready",
        "caps_v2_versioned",
        record(
          [width: u16(80), height: u16(24)] ++ caps(2, caps_v2()) ++ [protocol_version: u16(98)]
        ),
        {:ready, 80, 24, caps_v2_term(), 98}
      ),
      fixture(
        "ready",
        "caps_v2_text_inset",
        record(
          [width: u16(80), height: u16(24)] ++
            caps(2, caps_v2()) ++ [protocol_version: u16(105), text_inset: u8(3)]
        ),
        {:ready, 80, 24, caps_v2_term(), 105, 3}
      ),
      fixture(
        "ready",
        "caps_v3_versioned",
        record(
          [width: u16(0xFFFF), height: u16(1)] ++
            caps(3, caps_v3()) ++ [protocol_version: u16(0xFFFF)]
        ),
        {:ready, 0xFFFF, 1, caps_v3_term(), 0xFFFF}
      ),
      fixture(
        "ready",
        "caps_v3_conn_epoch",
        record(
          [width: u16(80), height: u16(24)] ++
            caps(3, caps_v3()) ++
            [protocol_version: u16(105), text_inset: u8(2), conn_epoch: u32(77)]
        ),
        {:ready, 80, 24, caps_v3_term(), 105, 2, 77}
      ),
      fixture(
        "ready",
        "caps_v4_header_bar",
        record(
          [width: u16(120), height: u16(40)] ++
            caps(4, caps_v4(0x01)) ++ [protocol_version: u16(160)]
        ),
        {:ready, 120, 40, caps_v4_term(true), 160}
      ),
      fixture(
        "ready",
        "caps_v4_no_header_bar",
        record(
          [width: u16(120), height: u16(40)] ++
            caps(4, caps_v4(0x00)) ++
            [protocol_version: u16(160), text_inset: u8(2), conn_epoch: u32(9)]
        ),
        {:ready, 120, 40, caps_v4_term(false), 160, 2, 9}
      ),
      fixture(
        "ready",
        "caps_unversioned",
        record([width: u16(80), height: u16(24)] ++ caps(2, caps_v2())),
        {:ready, 80, 24, caps_v2_term(), 0}
      ),
      fixture(
        "ready",
        "short_unversioned",
        record(width: u16(80), height: u16(24)),
        {:ready, 80, 24, Capabilities.default(), 0}
      )
    ]
  end

  defp capabilities_updated do
    [
      fixture(
        "capabilities_updated",
        "caps_v2",
        record(caps(2, caps_v2())),
        {:capabilities_updated, caps_v2_term()}
      ),
      fixture(
        "capabilities_updated",
        "caps_v3",
        record(caps(3, caps_v3())),
        {:capabilities_updated, caps_v3_term()}
      ),
      fixture(
        "capabilities_updated",
        "caps_v4_header_bar",
        record(caps(4, caps_v4(0x01))),
        {:capabilities_updated, caps_v4_term(true)}
      )
    ]
  end

  @buttons [
    left: 0x00,
    middle: 0x01,
    right: 0x02,
    none: 0x03,
    wheel_up: 0x40,
    wheel_down: 0x41,
    wheel_right: 0x42,
    wheel_left: 0x43
  ]
  @event_types [press: 0, release: 1, motion: 2, drag: 3]

  defp mouse(row, col, button, mods, event_type, clicks),
    do:
      record(
        row: i16(row),
        col: i16(col),
        button: u8(button),
        modifiers: u8(mods),
        event_type: u8(event_type),
        click_count: u8(clicks)
      )

  defp mouse_event do
    buttons =
      for {{name, byte}, i} <- Enum.with_index(@buttons) do
        {type_name, type_byte} = Enum.at(@event_types, rem(i, 4))

        fixture(
          "mouse_event",
          "#{name}_#{type_name}",
          mouse(i, i * 2, byte, 0, type_byte, 1),
          {:mouse_event, i, i * 2, name, 0, type_name, 1}
        )
      end

    buttons ++
      [
        fixture(
          "mouse_event",
          "outside_window_hover_clear",
          mouse(-1, -1, 0x03, 0, 2, 0),
          {:mouse_event, -1, -1, :none, 0, :motion, 0}
        ),
        fixture(
          "mouse_event",
          "extremes_triple_click",
          mouse(-32_768, 32_767, 0x00, 0x0F, 0, 3),
          {:mouse_event, -32_768, 32_767, :left, 0x0F, :press, 3}
        ),
        fixture(
          "mouse_event",
          "unknown_button_and_type",
          mouse(0, 0, 0x99, 0, 0x07, 1),
          {:mouse_event, 0, 0, {:unknown, 0x99}, 0, {:unknown, 0x07}, 1}
        )
      ]
  end

  defp paste_event do
    for {label, text} <- [
          {"empty", ""},
          {"multibyte", @multibyte},
          {"invalid_utf8", @invalid_utf8},
          {"large", String.duplicate("p", 65_535)}
        ] do
      fixture("paste_event", label, record(text: str16(text)), {:paste_event, text})
    end
  end

  @reasons [
    {1, :truncation},
    {2, :commit_sequence_mismatch},
    {3, :frame_sequence_not_increasing},
    {4, :base_sequence_mismatch},
    {5, :missing_theme},
    {6, :incomplete_theme},
    {7, :missing_window_reference},
    {8, :window_epoch_mismatch},
    {9, :invalid_retained_rows},
    {10, :missing_font_resource},
    {11, :transcript_desync},
    {12, :decode_failure},
    {13, :out_of_transaction_command},
    {14, :invalid_row_splice},
    {15, :resource_policy},
    {255, :unknown}
  ]
  @dispositions [
    {1, :retryable_recovery},
    {2, :targeted_replacement},
    {3, :adapted_retry},
    {4, :terminal_frontend_failure}
  ]

  defp frame_status do
    rejected =
      for {{byte, reason}, i} <- Enum.with_index(@reasons) do
        {disposition_byte, disposition} = Enum.at(@dispositions, rem(i, 4))

        fixture(
          "frame_rejected",
          Atom.to_string(reason),
          record(
            generation: u32(3),
            frame_seq: u32(10 + i),
            last_applied_frame_seq: u32(9),
            reason: u8(byte),
            disposition: u8(disposition_byte)
          ),
          {:frame_rejected, 3, 10 + i, 9, reason, disposition}
        )
      end

    [
      fixture(
        "request_keyframe",
        "no_good_frame",
        record(last_good_frame_seq: u32(0), failed_generation: u32(1)),
        {:request_keyframe, 0, 1}
      ),
      fixture(
        "request_keyframe",
        "max",
        record(last_good_frame_seq: u32(0xFFFF_FFFF), failed_generation: u32(0xFFFF_FFFF)),
        {:request_keyframe, 0xFFFF_FFFF, 0xFFFF_FFFF}
      ),
      fixture(
        "frame_applied",
        "typical",
        record(generation: u32(2), frame_seq: u32(41)),
        {:frame_applied, 2, 41}
      ),
      fixture(
        "frame_rejected",
        "unknown_disposition",
        record(
          generation: u32(1),
          frame_seq: u32(2),
          last_applied_frame_seq: u32(1),
          reason: u8(200),
          disposition: u8(0)
        ),
        {:frame_rejected, 1, 2, 1, :unknown, :terminal_frontend_failure}
      ),
      fixture(
        "window_ref_miss",
        "typical",
        record(
          generation: u32(4),
          frame_seq: u32(12),
          last_applied_frame_seq: u32(11),
          window_id: u16(0xFFFF)
        ),
        {:window_ref_miss, 4, 12, 11, 0xFFFF}
      )
    ] ++ rejected
  end

  defp application_quit do
    decisions =
      for {byte, decision} <- [{0, :save}, {1, :discard}, {2, :cancel}] do
        fixture(
          "application_quit_decision",
          Atom.to_string(decision),
          record(request_id: u32(5), decision: u8(byte)),
          {:application_quit_decision, 5, decision}
        )
      end

    [
      fixture(
        "application_quit_request",
        "typical",
        record(request_id: u32(0xFFFF_FFFF)),
        {:application_quit_request, 0xFFFF_FFFF}
      )
      | decisions
    ]
  end

  defp native_result(outcome_byte, boundary_byte, focus_byte, last_token, last_focus_byte) do
    record(
      operation_id: u64(0xFFFF_FFFF_FFFF_FFFF),
      target_token: u64(7),
      generation: u32(3),
      frame_seq: u32(20),
      window_id: u16(4),
      outcome: u8(outcome_byte),
      focus_ready: u8(focus_byte),
      boundary: u8(boundary_byte),
      application_revision: u32(9),
      last_token: u64(last_token),
      last_generation: u32(2),
      last_frame_seq: u32(19),
      last_window_id: u16(4),
      last_focus_ready: u8(last_focus_byte),
      last_application_revision: u32(8)
    )
  end

  defp native_term(outcome, boundary, focus, last_visible) do
    {:operation_native_result,
     %OperationNativeResult{
       operation_id: 0xFFFF_FFFF_FFFF_FFFF,
       target_token: 7,
       outcome: outcome,
       evidence: %Evidence{
         target_token: 7,
         application_revision: 9,
         boundary: boundary,
         generation: 3,
         frame_seq: 20,
         window_id: 4,
         focus_ready: focus
       },
       last_visible: last_visible
     }}
  end

  defp native_ipc do
    last = %Evidence{
      target_token: 6,
      application_revision: 8,
      boundary: :metal_drawable_completed,
      generation: 2,
      frame_seq: 19,
      window_id: 4,
      focus_ready: true
    }

    outcomes =
      for {byte, outcome} <- [
            {0, :ready},
            {1, :presentation_failed},
            {2, :hidden},
            {3, :unavailable},
            {4, :superseded}
          ] do
        boundary = if outcome == :ready, do: {1, :metal_drawable_completed}, else: {0, :none}
        last_visible = if outcome == :superseded, do: {6, last}, else: {0, nil}

        fixture(
          "operation_native_result",
          Atom.to_string(outcome),
          native_result(
            byte,
            elem(boundary, 0),
            bool(outcome == :ready),
            elem(last_visible, 0),
            1
          ),
          native_term(outcome, elem(boundary, 1), outcome == :ready, elem(last_visible, 1))
        )
      end

    observations =
      for {label, focus} <- [{"focus_ready", true}, {"not_focused", false}] do
        fixture(
          "native_presentation_observation",
          label,
          record(
            target_token: u64(11),
            application_revision: u32(2),
            generation: u32(5),
            frame_seq: u32(30),
            window_id: u16(1),
            focus_ready: u8(bool(focus))
          ),
          {:native_presentation_observation,
           %NativePresentationObservation{
             target_token: 11,
             application_revision: 2,
             generation: 5,
             frame_seq: 30,
             window_id: 1,
             focus_ready: focus
           }}
        )
      end

    outcomes ++ observations
  end

  defp bool(true), do: 1
  defp bool(false), do: 0

  defp text_event(f) do
    record(
      window_id: u16(f.window_id),
      presentation_id: u64(f.presentation_id),
      row_index: u32(f.row_index),
      row_id: u64(f.row_id),
      utf16_offset: u32(f.utf16_offset),
      button: u8(f.button),
      modifiers: u8(f.mods),
      event_type: u8(f.event_type),
      click_count: u8(f.click_count),
      scroll_x: i8(f.scroll_x),
      scroll_y: i8(f.scroll_y),
      anchor_row: u16(f.anchor_row),
      anchor_col: u16(f.anchor_col),
      terminal_caret_row: u16(f.terminal_caret_row)
    )
  end

  defp editor_text_event do
    base = %{
      window_id: 3,
      presentation_id: 9,
      row_index: 100,
      row_id: 0xFFFF_FFFF_FFFF_FFFF,
      utf16_offset: 4,
      button: 0,
      mods: 0,
      event_type: 0,
      click_count: 1,
      scroll_x: 0,
      scroll_y: 0,
      anchor_row: 0,
      anchor_col: 0,
      terminal_caret_row: 65_535
    }

    term = fn f, attrs ->
      TextEvent.new(
        Map.merge(
          %{
            window_id: f.window_id,
            presentation_id: f.presentation_id,
            row_index: f.row_index,
            row_id: f.row_id,
            utf16_offset: f.utf16_offset,
            mods: f.mods,
            click_count: f.click_count,
            scroll_x: f.scroll_x,
            scroll_y: f.scroll_y
          },
          attrs
        )
      )
    end

    drag = %{base | event_type: 3, scroll_x: -1, scroll_y: 1, click_count: 2, mods: 0x01}

    hover = %{
      base
      | event_type: 2,
        button: 3,
        anchor_row: 12,
        anchor_col: 40,
        terminal_caret_row: 11
    }

    hover_native = %{hover | terminal_caret_row: 65_535}

    release = %{
      base
      | event_type: 1,
        presentation_id: 0,
        row_id: 0,
        row_index: 0,
        utf16_offset: 0
    }

    [
      {"left_press", base, %{button: :left, event_type: :press}},
      {"drag_edge_scroll", drag, %{button: :left, event_type: :drag}},
      {"motion_popover_anchor", hover,
       %{button: :none, event_type: :motion, anchor: {12, 40}, terminal_caret_row: 11}},
      {"motion_native_caret", hover_native,
       %{button: :none, event_type: :motion, anchor: {12, 40}}},
      {"targetless_release", release, %{button: :left, event_type: :release}}
    ]
    |> Enum.map(fn {label, f, attrs} ->
      fixture("editor_text_event", label, text_event(f), {:editor_text_event, term.(f, attrs)})
    end)
  end

  defp text_presentation_state do
    for {byte, state} <- [{1, :active}, {0, :discarded}] do
      fixture(
        "text_presentation_state",
        Atom.to_string(state),
        record(window_id: u16(3), presentation_id: u64(0xFFFF_FFFF_FFFF_FFFF), state: u8(byte)),
        {:text_presentation_state, 3, 0xFFFF_FFFF_FFFF_FFFF, state}
      )
    end
  end

  defp scrolling do
    [
      fixture(
        "scroll_batch",
        "anchored_down",
        record(
          window_id: u16(1),
          flags: u8(1),
          delta_rows: i16(3),
          direction: u8(0),
          seq: u32(7),
          anchor_line: u32(120),
          anchor_offset: u16(2),
          buffer_sequence: u64(42),
          authoritative_scroll_seq: u64(3),
          fold_generation: u32(5),
          content_epoch: u32(9)
        ),
        {:scroll_batch,
         %ScrollBatch{
           window_id: 1,
           anchored?: true,
           delta_rows: 3,
           direction: :down,
           seq: 7,
           anchor_line: 120,
           anchor_offset: 2,
           buffer_sequence: 42,
           authoritative_scroll_seq: 3,
           fold_generation: 5,
           content_epoch: 9
         }}
      ),
      fixture(
        "scroll_batch",
        "unanchored_up_negative_delta",
        record(
          window_id: u16(0xFFFF),
          flags: u8(0),
          delta_rows: i16(-32_768),
          direction: u8(1),
          seq: u32(99),
          anchor_line: u32(0),
          anchor_offset: u16(0),
          buffer_sequence: u64(0),
          authoritative_scroll_seq: u64(0),
          fold_generation: u32(0),
          content_epoch: u32(0)
        ),
        {:scroll_batch,
         %ScrollBatch{
           window_id: 0xFFFF,
           anchored?: false,
           delta_rows: -32_768,
           direction: :up,
           seq: 99,
           anchor_line: 0,
           anchor_offset: 0,
           buffer_sequence: 0,
           authoritative_scroll_seq: 0,
           fold_generation: 0,
           content_epoch: 0
         }}
      ),
      fixture(
        "scroll_batch",
        "anchored_token_above_u32",
        record(
          window_id: u16(2),
          flags: u8(1),
          delta_rows: i16(-1),
          direction: u8(1),
          seq: u32(0xFFFF_FFFF),
          anchor_line: u32(4),
          anchor_offset: u16(0),
          buffer_sequence: u64(0xFFFF_FFFF_FFFF_FFFF),
          authoritative_scroll_seq: u64(0x0000_0001_0000_0002),
          fold_generation: u32(0xFFFF_FFFF),
          content_epoch: u32(1)
        ),
        {:scroll_batch,
         %ScrollBatch{
           window_id: 2,
           anchored?: true,
           delta_rows: -1,
           direction: :up,
           seq: 0xFFFF_FFFF,
           anchor_line: 4,
           anchor_offset: 0,
           buffer_sequence: 0xFFFF_FFFF_FFFF_FFFF,
           authoritative_scroll_seq: 0x0000_0001_0000_0002,
           fold_generation: 0xFFFF_FFFF,
           content_epoch: 1
         }}
      ),
      fixture(
        "horizontal_pan",
        "left",
        record(window_id: u16(1), delta_columns: i16(-4), input_seq: u32(1)),
        {:horizontal_pan, 1, -4, 1}
      ),
      fixture(
        "horizontal_pan",
        "right_max",
        record(window_id: u16(0xFFFF), delta_columns: i16(32_767), input_seq: u32(0xFFFF_FFFF)),
        {:horizontal_pan, 0xFFFF, 32_767, 0xFFFF_FFFF}
      )
    ]
  end

  defp input_barrier,
    do: [fixture("input_barrier", "typical", record(input_seq: u32(42)), {:input_barrier, 42})]

  defp log_message do
    for {byte, level, text} <- [
          {0, "ERR", "boom"},
          {1, "WARN", ""},
          {2, "INFO", @multibyte},
          {3, "DEBUG", @invalid_utf8},
          {9, "UNKNOWN", "?"}
        ] do
      fixture(
        "log_message",
        String.downcase(level),
        record(level: u8(byte), msg: str16(text)),
        {:log_message, level, text}
      )
    end
  end

  defp terminal_report do
    features = Enum.with_index(TerminalReport.features(), 1)
    statuses = [:unknown, :pending, :detected, :missing, :fallback]
    sources = [:unsettled, :answered, :known_terminal, :timeout, :user]

    every =
      for {feature, byte} <- features do
        {feature, byte, rem(byte, 5), rem(byte + 2, 5)}
      end

    entry = fn byte, status, source ->
      record(feature: u8(byte), status: u8(status), source: u8(source))
    end

    [
      fixture(
        "terminal_report",
        "empty",
        record(features: list(8, [])),
        {:terminal_report, TerminalReport.new([])}
      ),
      fixture(
        "terminal_report",
        "every_feature",
        record(features: list(8, for({_f, b, st, so} <- every, do: entry.(b, st, so)))),
        {:terminal_report,
         TerminalReport.new(
           for {f, _b, st, so} <- every, do: {f, Enum.at(statuses, st), Enum.at(sources, so)}
         )}
      ),
      fixture(
        "terminal_report",
        "unknown_values_skipped_or_defaulted",
        record(features: list(8, [entry.(99, 2, 1), entry.(1, 77, 88)])),
        {:terminal_report, TerminalReport.new([{:true_color, :unknown, :unsettled}])}
      )
    ]
  end

  defp frontend_foreground do
    [
      fixture(
        "frontend_foreground",
        "foreground",
        record(foreground: u8(1)),
        {:frontend_foreground, :foreground}
      ),
      fixture(
        "frontend_foreground",
        "background",
        record(foreground: u8(0)),
        {:frontend_foreground, :background}
      )
    ]
  end
end
