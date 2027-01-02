defmodule Minga.Frontend.Adapter.GUI.AgentChatEncoder do
  @moduledoc """
  Pure GUI adapter encoder for the agent chat surface (`gui_agent_chat`, 0x78).

  Encodes the `gui_agent_chat` (0x78) chrome fields of a
  `Minga.RenderModel.UI.AgentChat` semantic model into the sectioned wire format
  and gates on a `:erlang.phash2/1` chrome fingerprint stored in
  `Minga.Frontend.Adapter.GUI.Caches`. Depends only on the model, the protocol
  opcodes, and the caches struct; it touches no processes and references no
  product module.

  This encoder owns only the small chrome transport for the agent chat surface.
  Resident transcript entries ride the dedicated `gui_agent_transcript` (0x86)
  stream via `Minga.Frontend.Adapter.GUI.AgentTranscriptEncoder`, which uses
  `Minga.Frontend.Adapter.GUI.AgentChatMessageCodec` for the per-message bodies
  containing `AgentChat.ToolCallView`, `AgentChat.ApprovalView`, and
  `AgentChat.Usage`.
  """

  import Bitwise

  alias Minga.Design.Tokens
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.VimMode
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.AgentChat
  alias Minga.RenderModel.UI.AgentChat.PromptCompletion
  alias Minga.RenderModel.UI.AgentChat.SendErrorRecovery
  alias Minga.RenderModel.UI.AgentChat.StartRemedy
  alias Minga.RenderModel.UI.QuestionCard

  @op_gui_agent_chat Opcodes.gui_agent_chat()

  @command :gui_agent_chat

  # gui_agent_chat sections
  @section_chat_header 0x01
  @section_chat_model 0x02
  @section_chat_prompt 0x03
  @section_chat_pending 0x04
  @section_chat_completion 0x07
  @section_chat_thinking 0x08
  # input_focused: whether the composer captures keys. A frontend that owns the
  # local transcript scroll (#2654) gates j/k on this so a scroll key is not
  # mistaken for composer cursor motion. Unknown sections are skipped by every
  # sectioned decoder, so this is backward/forward compatible.
  @section_chat_input_focused 0x09
  @section_chat_draft_attachment_count 0x0A
  @section_chat_question 0x0B
  @section_chat_stop_target 0x0C
  @section_chat_queue_target 0x0E
  @section_chat_lifecycle 0x0F
  # The focused composer's key hints, as the BEAM authors them; omitted when empty.
  @section_chat_composer_hints 0x10
  @section_chat_continue_target 0x11
  @section_chat_conversation_title 0x12
  @section_chat_context_usage 0x13
  @section_chat_pending_model_change 0x14
  @section_chat_thinking_options 0x15
  @section_chat_pane_label 0x16
  # The model pill's label ("Sonnet 5 · Low"), as the BEAM authors it; omitted when empty.
  @section_chat_model_pill 0x17
  @section_chat_pane_target 0x18
  @section_chat_reply_chrome 0x19
  @section_chat_stop_key_hint 0x1A
  @section_chat_transcript_focus 0x1B
  @section_chat_working_folder 0x1C
  @section_chat_send_error_recovery 0x1D
  @section_chat_stopping 0x1E
  @section_chat_model_routing 0x1F
  @section_chat_draft_attachment_items 0x20

  @spec encode(AgentChat.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(%AgentChat{} = model, %Caches{} = caches) do
    fp = :erlang.phash2(chrome_fingerprint_model(model))

    if fp != caches.last_agent_chat_fp do
      {encode_binary(model), %{caches | last_agent_chat_fp: fp}}
    else
      {nil, caches}
    end
  end

  # The 0x78 chrome frame is independent of the resident transcript stream (0x86),
  # so exclude the resident-only fields from its change-detection fingerprint.
  @spec chrome_fingerprint_model(AgentChat.t()) :: AgentChat.t()
  defp chrome_fingerprint_model(%AgentChat{} = model) do
    %{
      model
      | resident_messages: [],
        resident_truncated?: false,
        resident_version: nil,
        transcript_epoch: 0
    }
  end

  @spec encode_binary(AgentChat.t()) :: binary()
  defp encode_binary(%AgentChat{visible?: false}) do
    <<@op_gui_agent_chat, 0::8>>
  end

  defp encode_binary(%AgentChat{visible?: true} = model) do
    sections = [
      encode_section(
        @section_chat_header,
        Writer.new(@command)
        |> Writer.uint8(:version, 1)
        |> Writer.uint8(:status, Tokens.agent_status_wire(model.status))
        |> Writer.finish()
      ),
      encode_section(
        @section_chat_model,
        Writer.new(@command)
        |> Writer.string16(:model_name, model.model_name || "")
        |> Writer.finish()
      ),
      encode_section(@section_chat_prompt, encode_prompt(model)),
      encode_section(@section_chat_completion, encode_prompt_completion(model.prompt_completion)),
      encode_section(@section_chat_pending, <<0::8>>),
      encode_section(
        @section_chat_thinking,
        Writer.new(@command)
        |> Writer.string16(:thinking_level, model.thinking_level || "")
        |> Writer.finish()
      ),
      encode_section(
        @section_chat_input_focused,
        Writer.new(@command)
        |> Writer.uint8(:input_focused, bool_byte(model.input_focused))
        |> Writer.finish()
      )
    ]

    sections =
      case {model.draft_attachment_count, model.draft_attachment_offer} do
        {0, nil} ->
          sections

        {count, offer} ->
          payload =
            Writer.new(@command)
            |> Writer.uint8(:draft_attachment_count, count)
            |> Writer.uint64(:draft_attachment_offer, offer || 0)
            |> Writer.finish()

          [encode_section(@section_chat_draft_attachment_count, payload) | sections]
      end

    sections =
      sections
      |> add_question_section(model.pending_question)
      |> add_turn_target_section(@section_chat_stop_target, model.stop_target)
      |> add_stop_key_hint_section(model.stop_key_hint)
      |> add_transcript_focus_section(model.transcript_focus)
      |> add_turn_target_section(@section_chat_continue_target, model.continue_target)
      |> add_queue_target_section(model.queue_target)
      |> add_lifecycle_section(model)
      |> add_composer_hints_section(model.composer_hints)
      |> add_conversation_title_section(model.title)
      |> add_context_usage_section(model.context_usage)
      |> add_pending_model_change_section(model.pending_model_change)
      |> add_thinking_options_section(model.thinking_options)
      |> add_pane_label_section(model.pane_label)
      |> add_pane_target_section(model.pane_target)
      |> add_model_pill_section(model.model_pill)
      |> add_reply_chrome_section(model.session_started_at_unix_ms, model.reply_review_key)
      |> add_working_folder_section(model.working_folder)
      |> add_send_error_recovery_section(model.send_error_recovery)
      |> add_stopping_section(model.stopping?)
      |> add_model_routing_section(model.model_routing)
      |> add_draft_attachment_items_section(model.draft_attachment_items)

    sections =
      case model.prompt_presentation do
        nil ->
          sections

        generation ->
          payload =
            Writer.new(@command)
            |> Writer.uint64(:prompt_presentation, generation)
            |> Writer.finish()

          [encode_section(0x0D, payload) | sections]
      end

    Writer.new(@command)
    |> Writer.uint8(:opcode, @op_gui_agent_chat)
    |> Writer.uint8(:section_count, Enum.count(sections))
    |> Writer.append(sections)
    |> Writer.finish()
  end

  @spec add_conversation_title_section([binary()], String.t() | nil) :: [binary()]
  defp add_conversation_title_section(sections, title) when title in [nil, ""], do: sections

  defp add_conversation_title_section(sections, title) do
    payload =
      %{title: title}
      |> Minga.Protocol.Encode.encode_gui_agent_chat_conversation_title()
      |> IO.iodata_to_binary()

    [encode_section(@section_chat_conversation_title, payload) | sections]
  end

  @spec add_context_usage_section([binary()], AgentChat.context_usage() | nil) :: [binary()]
  defp add_context_usage_section(sections, nil), do: sections

  defp add_context_usage_section(sections, {label, detail}) do
    payload =
      %{label: label, detail: detail}
      |> Minga.Protocol.Encode.encode_gui_agent_chat_context_usage()
      |> IO.iodata_to_binary()

    [encode_section(@section_chat_context_usage, payload) | sections]
  end

  @spec add_pending_model_change_section([binary()], String.t() | nil) :: [binary()]
  defp add_pending_model_change_section(sections, label) when label in [nil, ""], do: sections

  defp add_pending_model_change_section(sections, label) do
    payload =
      %{label: label}
      |> Minga.Protocol.Encode.encode_gui_agent_chat_pending_model_change()
      |> IO.iodata_to_binary()

    [encode_section(@section_chat_pending_model_change, payload) | sections]
  end

  @spec add_thinking_options_section([binary()], [AgentChat.thinking_option()]) :: [binary()]
  defp add_thinking_options_section(sections, []), do: sections

  defp add_thinking_options_section(sections, options) do
    payload =
      %{options: Enum.map(options, fn {level, label} -> %{level: level, label: label} end)}
      |> Minga.Protocol.Encode.encode_gui_agent_chat_thinking_options()
      |> :erlang.iolist_to_binary()

    [encode_section(@section_chat_thinking_options, payload) | sections]
  end

  @spec add_pane_label_section([binary()], AgentChat.pane_label()) :: [binary()]
  defp add_pane_label_section(sections, nil), do: sections

  defp add_pane_label_section(sections, label) when label in [:focused, :unfocused] do
    payload =
      %{focused: bool_byte(label == :focused)}
      |> Minga.Protocol.Encode.encode_gui_agent_chat_pane_label()
      |> IO.iodata_to_binary()

    [encode_section(@section_chat_pane_label, payload) | sections]
  end

  @spec add_stop_key_hint_section([binary()], String.t() | nil) :: [binary()]
  defp add_stop_key_hint_section(sections, nil), do: sections

  defp add_stop_key_hint_section(sections, key) do
    payload =
      %{key: key}
      |> Minga.Protocol.Encode.encode_gui_agent_chat_stop_key_hint()
      |> IO.iodata_to_binary()

    [encode_section(@section_chat_stop_key_hint, payload) | sections]
  end

  @spec add_transcript_focus_section([binary()], AgentChat.transcript_focus() | nil) :: [binary()]
  defp add_transcript_focus_section(sections, nil), do: sections

  defp add_transcript_focus_section(
         sections,
         %{focused_entry_id: 0, rail_toggle_gen: 0, scroll_gen: 0}
       ),
       do: sections

  defp add_transcript_focus_section(sections, focus) do
    payload =
      %{
        focused_entry_id: focus.focused_entry_id,
        focused_block_index: band(focus.focused_block_index, 0xFFFF_FFFF),
        rail_toggle_entry_id: focus.rail_toggle_entry_id,
        rail_toggle_gen: focus.rail_toggle_gen,
        scroll_cmd: scroll_cmd_byte(focus.scroll_cmd),
        scroll_gen: focus.scroll_gen
      }
      |> Minga.Protocol.Encode.encode_gui_agent_chat_transcript_focus()
      |> IO.iodata_to_binary()

    [encode_section(@section_chat_transcript_focus, payload) | sections]
  end

  @spec scroll_cmd_byte(AgentChat.scroll_cmd()) :: 0..4
  defp scroll_cmd_byte(:none), do: 0
  defp scroll_cmd_byte(:page_down), do: 1
  defp scroll_cmd_byte(:page_up), do: 2
  defp scroll_cmd_byte(:bottom), do: 3
  defp scroll_cmd_byte(:top), do: 4

  @spec add_pane_target_section([binary()], AgentChat.pane_target()) :: [binary()]
  defp add_pane_target_section(sections, nil), do: sections

  defp add_pane_target_section(sections, {window_id, generation})
       when is_integer(window_id) and window_id > 0 and is_integer(generation) do
    payload =
      %{window_id: window_id, generation: generation}
      |> Minga.Protocol.Encode.encode_gui_agent_chat_pane_target()
      |> IO.iodata_to_binary()

    [encode_section(@section_chat_pane_target, payload) | sections]
  end

  @spec add_reply_chrome_section([binary()], non_neg_integer() | nil, String.t() | nil) :: [
          binary()
        ]
  defp add_reply_chrome_section(sections, nil, nil), do: sections

  defp add_reply_chrome_section(sections, started_at, review_key) do
    payload =
      %{session_started_at_unix_ms: started_at || 0, review_key: review_key || ""}
      |> Minga.Protocol.Encode.encode_gui_agent_chat_reply_chrome()
      |> IO.iodata_to_binary()

    [encode_section(@section_chat_reply_chrome, payload) | sections]
  end

  @spec add_working_folder_section([binary()], AgentChat.working_folder() | nil) :: [binary()]
  defp add_working_folder_section(sections, nil), do: sections

  defp add_working_folder_section(sections, folder) do
    payload =
      %{
        kind: folder.kind,
        label: folder.label,
        path: folder.path,
        detail: folder.detail,
        can_move: bool_byte(folder.can_move?),
        remote_host: folder.remote_host,
        remote_status: folder.remote_status
      }
      |> Minga.Protocol.Encode.encode_gui_agent_chat_working_folder()
      |> IO.iodata_to_binary()

    [encode_section(@section_chat_working_folder, payload) | sections]
  end

  @spec add_send_error_recovery_section([binary()], SendErrorRecovery.t() | nil) :: [binary()]
  defp add_send_error_recovery_section(sections, nil), do: sections

  defp add_send_error_recovery_section(sections, %SendErrorRecovery{} = recovery) do
    payload =
      %{
        message_id: recovery.message_id,
        offer: recovery.offer,
        kind: recovery.kind,
        action_label: recovery.action_label,
        pending: bool_byte(recovery.pending?)
      }
      |> Minga.Protocol.Encode.encode_gui_agent_chat_send_error_recovery()
      |> IO.iodata_to_binary()

    [encode_section(@section_chat_send_error_recovery, payload) | sections]
  end

  @spec add_stopping_section([binary()], boolean()) :: [binary()]
  defp add_stopping_section(sections, true) do
    payload =
      %{pending: 1}
      |> Minga.Protocol.Encode.encode_gui_agent_chat_stopping()
      |> IO.iodata_to_binary()

    [encode_section(@section_chat_stopping, payload) | sections]
  end

  defp add_stopping_section(sections, _stopping), do: sections

  @spec add_model_routing_section([binary()], AgentChat.model_routing() | nil) :: [binary()]
  defp add_model_routing_section(sections, nil), do: sections

  defp add_model_routing_section(sections, routing) do
    pressure_percent =
      case routing.context_pressure_percent do
        pct when is_integer(pct) and pct >= 0 and pct <= 100 -> pct
        _unknown -> 255
      end

    payload =
      %{
        route_label: routing.route_label,
        credential_profile: routing.credential_profile,
        capabilities_label: routing.capabilities_label,
        context_pressure_percent: pressure_percent,
        context_pressure_high: bool_byte(routing.context_pressure_high?),
        session_details_hint: routing.session_details_hint
      }
      |> Minga.Protocol.Encode.encode_gui_agent_chat_model_routing()
      |> IO.iodata_to_binary()

    [encode_section(@section_chat_model_routing, payload) | sections]
  end

  @spec add_model_pill_section([binary()], String.t() | nil) :: [binary()]
  defp add_model_pill_section(sections, label) when label in [nil, ""], do: sections

  defp add_model_pill_section(sections, label) do
    payload =
      %{label: label}
      |> Minga.Protocol.Encode.encode_gui_agent_chat_model_pill()
      |> IO.iodata_to_binary()

    [encode_section(@section_chat_model_pill, payload) | sections]
  end

  @spec add_composer_hints_section([binary()], [AgentChat.composer_hint()]) :: [binary()]
  defp add_composer_hints_section(sections, []), do: sections

  defp add_composer_hints_section(sections, hints) do
    payload =
      %{hints: Enum.map(hints, fn {keys, action} -> %{keys: keys, action: action} end)}
      |> Minga.Protocol.Encode.encode_gui_agent_chat_composer_hints()
      |> :erlang.iolist_to_binary()

    [encode_section(@section_chat_composer_hints, payload) | sections]
  end

  @spec add_lifecycle_section([binary()], AgentChat.t()) :: [binary()]
  defp add_lifecycle_section(sections, %AgentChat{lifecycle: :conversation}), do: sections

  # kind + reason, then the failed start's remedy: remedy kind (0 none, 1
  # retry, 2 set up provider) + action label + key hint. Other lifecycles send
  # no remedy and empty strings. The notice headline and the draft note follow;
  # an empty note means no note line.
  defp add_lifecycle_section(sections, %AgentChat{lifecycle: lifecycle} = model) do
    {kind, reason, action} =
      case lifecycle do
        :starting -> {1, "", nil}
        {:failed, reason, remedy} -> {2, String.byte_slice(reason, 0, 4096), remedy}
        :unavailable -> {3, "", nil}
        {:disconnected, detail, label} -> {4, detail, {:remote, label}}
      end

    {remedy_kind, label, key_hint} =
      case action do
        {:remote, label} -> {0, label, "c"}
        remedy -> encode_start_remedy(remedy)
      end

    payload =
      Writer.new(@command)
      |> Writer.uint8(:lifecycle_kind, kind)
      |> Writer.string16(:lifecycle_reason, reason)
      |> Writer.uint8(:lifecycle_remedy, remedy_kind)
      |> Writer.string16(:lifecycle_action_label, label)
      |> Writer.string16(:lifecycle_key_hint, key_hint)
      |> Writer.string16(:lifecycle_headline, model.lifecycle_headline)
      |> Writer.string16(:lifecycle_note, model.draft_note)
      |> Writer.finish()

    [encode_section(@section_chat_lifecycle, payload) | sections]
  end

  @spec encode_start_remedy(StartRemedy.t() | nil) :: {0..2, String.t(), String.t()}
  defp encode_start_remedy(nil), do: {0, "", ""}

  defp encode_start_remedy(%StartRemedy{kind: kind, label: label, key_hint: key_hint}),
    do: {start_remedy_byte(kind), label, key_hint}

  @spec start_remedy_byte(StartRemedy.kind()) :: 1..2
  defp start_remedy_byte(:retry), do: 1
  defp start_remedy_byte(:set_up_provider), do: 2

  @spec add_queue_target_section([binary()], {String.t(), String.t(), pos_integer()} | nil) ::
          [binary()]
  defp add_queue_target_section(sections, nil), do: sections

  defp add_queue_target_section(sections, {record, request, sequence}) do
    payload =
      Writer.new(@command)
      |> Writer.string16(:queue_record, record)
      |> Writer.string16(:queue_request, request)
      |> Writer.uint64(:queue_sequence, sequence)
      |> Writer.finish()

    [encode_section(@section_chat_queue_target, payload) | sections]
  end

  @spec add_question_section([binary()], QuestionCard.t() | nil) :: [binary()]
  defp add_question_section(sections, nil), do: sections

  defp add_question_section(sections, %QuestionCard{} = card) do
    payload =
      Writer.new(@command)
      |> Writer.uint64(:question_offer, card.offer)
      |> Writer.uint8(:question_focused, bool_byte(card.focused))
      |> Writer.uint8(:question_step, card.step)
      |> Writer.uint8(:question_step_count, length(card.steps))
      |> Writer.append(Enum.map(card.steps, &encode_question_step/1))
      |> Writer.string16(:question_prompt, card.prompt)
      |> Writer.uint8(:question_multi_select, bool_byte(card.multi_select))
      |> Writer.uint8(:question_option_count, length(card.options))
      |> Writer.append(Enum.map(card.options, &encode_question_option/1))
      |> Writer.uint8(:question_highlight, card.highlight)
      |> Writer.string16(:question_typed, card.typed)
      |> Writer.uint8(:question_editing, bool_byte(card.editing))
      |> Writer.uint16(:question_cursor, card.cursor)
      |> Writer.string16(:question_submit_label, card.submit_label)
      |> Writer.string16(:question_queue_note, card.queue_note)
      |> Writer.finish()

    [encode_section(@section_chat_question, payload) | sections]
  end

  @spec encode_question_step({String.t(), boolean()}) :: binary()
  defp encode_question_step({header, answered}) do
    Writer.new(@command)
    |> Writer.string16(:question_step_header, header)
    |> Writer.uint8(:question_step_answered, bool_byte(answered))
    |> Writer.finish()
  end

  @spec encode_question_option(QuestionCard.option()) :: binary()
  defp encode_question_option(option) do
    Writer.new(@command)
    |> Writer.string16(:question_option_label, option.label)
    |> Writer.string16(:question_option_description, option.description)
    |> Writer.uint8(:question_option_recommended, bool_byte(option.recommended))
    |> Writer.uint8(:question_option_checked, bool_byte(option.checked))
    |> Writer.finish()
  end

  @spec add_turn_target_section([binary()], non_neg_integer(), {String.t(), String.t()} | nil) ::
          [binary()]
  defp add_turn_target_section(sections, _section, nil), do: sections

  defp add_turn_target_section(sections, section, {session_id, request_id}) do
    payload =
      Writer.new(@command)
      |> Writer.string16(:turn_session_id, session_id)
      |> Writer.string16(:turn_request_id, request_id)
      |> Writer.finish()

    [encode_section(section, payload) | sections]
  end

  @max_section16_bytes 65_535
  @max_draft_attachment_items 255
  # Each encoded draft_attachment_item has row_id(u64) + kind(u8) + label_len(u16) + byte_size(u32).
  @draft_attachment_item_overhead_bytes 15

  @spec add_draft_attachment_items_section([binary()], [AgentChat.draft_attachment_item()]) ::
          [binary()]
  defp add_draft_attachment_items_section(sections, []), do: sections

  defp add_draft_attachment_items_section(sections, items) when is_list(items) do
    encoded_items = bounded_draft_attachment_items(items)

    case encoded_items do
      [] ->
        sections

      _ ->
        payload =
          %{items: encoded_items}
          |> Minga.Protocol.Encode.encode_gui_agent_chat_draft_attachment_items()
          |> IO.iodata_to_binary()

        [encode_section(@section_chat_draft_attachment_items, payload) | sections]
    end
  end

  @spec bounded_draft_attachment_items([AgentChat.draft_attachment_item()]) :: [map()]
  defp bounded_draft_attachment_items(items) do
    # Start with 1 byte for the array's u8 length prefix.
    take_bounded_draft_attachment_items(items, 1, 0, [])
  end

  @spec take_bounded_draft_attachment_items(
          [AgentChat.draft_attachment_item()],
          non_neg_integer(),
          non_neg_integer(),
          [map()]
        ) :: [map()]
  defp take_bounded_draft_attachment_items([], _used_bytes, _count, acc), do: Enum.reverse(acc)

  defp take_bounded_draft_attachment_items([item | rest], used_bytes, count, acc) do
    label_bytes = byte_size(item.label)
    item_bytes = @draft_attachment_item_overhead_bytes + label_bytes

    if count < @max_draft_attachment_items and label_bytes <= @max_section16_bytes and
         used_bytes + item_bytes <= @max_section16_bytes do
      entry = %{
        row_id: item.row_id,
        kind: item.kind,
        label: item.label,
        byte_size: item.byte_size
      }

      take_bounded_draft_attachment_items(rest, used_bytes + item_bytes, count + 1, [entry | acc])
    else
      Enum.reverse(acc)
    end
  end

  @spec encode_prompt(AgentChat.t()) :: binary()
  defp encode_prompt(%AgentChat{} = model) do
    Writer.new(@command)
    |> Writer.string16(:prompt, model.prompt || "")
    |> Writer.uint8(:prompt_line_count, model.prompt_line_count || 1)
    |> Writer.uint16(:prompt_cursor_line, model.prompt_cursor_line || 0)
    |> Writer.uint16(:prompt_cursor_col, model.prompt_cursor_col || 0)
    |> Writer.uint8(:prompt_vim_mode, VimMode.encode(model.prompt_vim_mode))
    |> Writer.uint8(:prompt_visible_rows, model.prompt_visible_rows || 1)
    |> Writer.finish()
  end

  @spec encode_section(non_neg_integer(), binary()) :: binary()
  defp encode_section(section_id, payload) do
    Writer.new(@command)
    |> Writer.section16(:section_payload, section_id, payload)
    |> Writer.finish()
  end

  # ── Prompt completion ──

  # Wire format: visible(u8) [type(u8) selected(u8) anchor_line(u16) anchor_col(u16)
  #   candidate_count(u8) [name(string16) detail(string16) id(string16) tag(string16) group(string16)
  #   match_count(u8) match(u16)*]* note(string16)]
  # type: 0=mention, 1=slash. At most PromptCompletion.max_rows/0 candidates; a
  # visible completion may have none when its note says why.
  @spec encode_prompt_completion(PromptCompletion.t() | nil) :: binary()
  defp encode_prompt_completion(nil), do: <<0::8>>

  defp encode_prompt_completion(%PromptCompletion{candidates: candidates} = comp)
       when is_list(candidates) and (candidates != [] or comp.note != "") do
    candidate_bins = Enum.map(candidates, &encode_completion_candidate/1)

    Writer.new(@command)
    |> Writer.uint8(:completion_visible, 1)
    |> Writer.uint8(:completion_type, if(comp.type == :slash, do: 1, else: 0))
    |> Writer.uint8(:completion_selected, comp.selected)
    |> Writer.uint16(:completion_anchor_line, comp.anchor_line || 0)
    |> Writer.uint16(:completion_anchor_col, comp.anchor_col || 0)
    |> Writer.uint8(:completion_candidate_count, Enum.count(candidates))
    |> Writer.append(candidate_bins)
    |> Writer.string16(:completion_note, comp.note)
    |> Writer.finish()
  end

  defp encode_prompt_completion(_), do: <<0::8>>

  @spec encode_completion_candidate(PromptCompletion.Candidate.t()) :: binary()
  defp encode_completion_candidate(%PromptCompletion.Candidate{} = candidate) do
    Writer.new(@command)
    |> Writer.string16(:completion_candidate_name, candidate.name)
    |> Writer.string16(:completion_candidate_description, candidate.detail)
    |> Writer.string16(:completion_candidate_id, candidate.id)
    |> Writer.string16(:completion_candidate_tag, candidate.tag)
    |> Writer.string16(:completion_candidate_group, candidate.group)
    |> Writer.uint8(:completion_candidate_match_count, Enum.count(candidate.matches))
    |> then(fn writer ->
      Enum.reduce(candidate.matches, writer, &Writer.uint16(&2, :completion_candidate_match, &1))
    end)
    |> Writer.finish()
  end

  # ── Enum byte helpers ──

  @spec bool_byte(boolean() | nil) :: 0 | 1
  defp bool_byte(true), do: 1
  defp bool_byte(_), do: 0
end
