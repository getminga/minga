defmodule Minga.Frontend.Adapter.GUI.AgentChatEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.AgentChatEncoder
  alias Minga.Frontend.Adapter.GUI.AgentChatMessageCodec
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.EncodingError
  alias Minga.RenderModel.UI.AgentChat
  alias Minga.RenderModel.UI.AgentChat.ApprovalView
  alias Minga.RenderModel.UI.AgentChat.PromptCompletion

  @op_gui_agent_chat Minga.Protocol.Opcodes.gui_agent_chat()

  defp encode(model) do
    {binary, _caches} = AgentChatEncoder.encode(model, Caches.new())
    binary
  end

  # Extracts a section payload by ID from the sectioned binary.
  defp section!(<<@op_gui_agent_chat, count::8, sections::binary>>, target_id) do
    find_section(sections, count, target_id)
  end

  defp find_section(
         <<target_id::8, len::16, payload::binary-size(len), _rest::binary>>,
         _remaining,
         target_id
       ),
       do: payload

  defp find_section(
         <<_id::8, len::16, _payload::binary-size(len), rest::binary>>,
         remaining,
         target_id
       )
       when remaining > 0,
       do: find_section(rest, remaining - 1, target_id)

  defp find_section(<<>>, _remaining, _target_id), do: nil

  describe "cache behaviour" do
    test "encodes hidden agent chat as two bytes" do
      assert encode(%AgentChat{visible?: false}) == <<@op_gui_agent_chat, 0::8>>
    end

    test "returns nil on second call with the same model" do
      model = %AgentChat{visible?: true, model_name: "claude"}
      caches = Caches.new()

      {cmd1, caches} = AgentChatEncoder.encode(model, caches)
      assert cmd1 != nil

      {cmd2, _caches} = AgentChatEncoder.encode(model, caches)
      assert cmd2 == nil
    end

    test "resident transcript fields do not affect the chrome fingerprint" do
      base = %AgentChat{visible?: true, model_name: "claude"}
      {_, caches} = AgentChatEncoder.encode(base, Caches.new())

      ignored_mutations = [
        %{resident_messages: [{1, {:user, "hi"}}]},
        %{resident_truncated?: true},
        %{transcript_epoch: 99}
      ]

      for attrs <- ignored_mutations do
        assert {nil, ^caches} = AgentChatEncoder.encode(struct(base, attrs), caches)
      end

      assert {cmd, _} = AgentChatEncoder.encode(%{base | status: :thinking}, caches)
      assert section!(cmd, 0x01) == <<1, 1>>
    end

    test "re-encodes when the model changes" do
      hidden = %AgentChat{visible?: false}
      visible = %AgentChat{visible?: true, model_name: "claude"}

      caches = Caches.new()
      {_, caches} = AgentChatEncoder.encode(hidden, caches)
      {cmd, _caches} = AgentChatEncoder.encode(visible, caches)

      assert section!(cmd, 0x02) == <<6::16, "claude">>
    end

    test "transitions from visible back to hidden" do
      visible = %AgentChat{visible?: true, model_name: "claude"}
      hidden = %AgentChat{visible?: false}

      caches = Caches.new()
      {_, caches} = AgentChatEncoder.encode(visible, caches)
      {cmd, _caches} = AgentChatEncoder.encode(hidden, caches)

      assert cmd == <<@op_gui_agent_chat, 0::8>>
    end
  end

  describe "header, model, prompt, thinking sections" do
    test "visible chat omits independent Help and retired messages sections" do
      binary = encode(%AgentChat{visible?: true, resident_messages: [{1, {:user, "hi"}}]})
      assert <<@op_gui_agent_chat, 7::8, _::binary>> = binary
      assert section!(binary, 0x05) == nil
      assert section!(binary, 0x06) == nil
    end

    test "input_focused section carries the composer focus flag (#2654)" do
      assert <<1::8>> = section!(encode(%AgentChat{visible?: true, input_focused: true}), 0x09)
      assert <<0::8>> = section!(encode(%AgentChat{visible?: true, input_focused: false}), 0x09)
    end

    test "composer hints section carries the BEAM's keys and actions, and is omitted when empty" do
      hints = [{"⌥↩", "queue"}, {"esc", "normal"}]

      assert <<2, 6::16, "⌥↩", 5::16, "queue", 3::16, "esc", 6::16, "normal">> =
               section!(encode(%AgentChat{visible?: true, composer_hints: hints}), 0x10)

      assert section!(encode(%AgentChat{visible?: true}), 0x10) == nil
    end

    test "context usage section carries the BEAM's label and detail, and is omitted before any context" do
      usage = {"62k / 200k context · 31%", "58,000 reported by the provider + 4,000 estimated"}

      payload = section!(encode(%AgentChat{visible?: true, context_usage: usage}), 0x13)
      {label, detail} = usage

      assert payload ==
               <<byte_size(label)::16, label::binary, byte_size(detail)::16, detail::binary>>

      assert section!(encode(%AgentChat{visible?: true}), 0x13) == nil
    end

    test "pending model change section carries the BEAM's label, and is omitted while nothing waits" do
      label = "Next request: Sonnet 4.5 · thinking high"

      assert section!(encode(%AgentChat{visible?: true, pending_model_change: label}), 0x14) ==
               <<byte_size(label)::16, label::binary>>

      assert section!(encode(%AgentChat{visible?: true}), 0x14) == nil
    end

    test "thinking options section lists each level and its name, and is omitted when there are none" do
      options = [{"high", "High"}, {"xhigh", "XHigh"}]

      assert section!(encode(%AgentChat{visible?: true, thinking_options: options}), 0x15) ==
               <<2, 4::16, "high", 4::16, "High", 5::16, "xhigh", 5::16, "XHigh">>

      assert section!(encode(%AgentChat{visible?: true}), 0x15) == nil
    end

    test "pane label section says whether the conversation is focused, and is omitted while it fills the window" do
      assert section!(encode(%AgentChat{visible?: true, pane_label: :focused}), 0x16) == <<1>>
      assert section!(encode(%AgentChat{visible?: true, pane_label: :unfocused}), 0x16) == <<0>>
      assert section!(encode(%AgentChat{visible?: true}), 0x16) == nil
    end

    test "model pill section carries the label as authored, and is omitted when empty" do
      assert section!(encode(%AgentChat{visible?: true, model_pill: "Sonnet 5 · Low"}), 0x17) ==
               <<byte_size("Sonnet 5 · Low")::16, "Sonnet 5 · Low">>

      assert section!(encode(%AgentChat{visible?: true}), 0x17) == nil
    end

    test "question card encodes the whole option and removes the offer when resolved" do
      option = %{
        label: "Choose λ",
        description: "A long description\nwith a second line.",
        recommended: true,
        checked: true
      }

      card = %Minga.RenderModel.UI.QuestionCard{
        offer: 90_000_000_001,
        focused: true,
        steps: [{"Where", true}, {"When", false}],
        prompt: "Where?",
        multi_select: true,
        options: [option],
        highlight: 1,
        typed: "é",
        editing: true,
        cursor: 1,
        submit_label: "Submit"
      }

      model = %AgentChat{visible?: true, pending_question: card, prompt: "draft"}

      assert <<90_000_000_001::64, 1, 0, 2, 5::16, "Where", 1, 4::16, "When", 0, 6::16, "Where?",
               1, 1, 9::16, "Choose λ", 38::16, "A long description\nwith a second line.", 1, 1,
               1, 2::16, "é", 1, 1::16, 6::16, "Submit", 0::16>> =
               section!(encode(model), 0x0B)

      {_, caches} = AgentChatEncoder.encode(model, Caches.new())
      {resolved, _} = AgentChatEncoder.encode(%{model | pending_question: nil}, caches)
      assert section!(resolved, 0x0B) == nil
    end

    test "lifecycle section carries the kind, reason, remedy and notice copy, and is omitted for a live conversation" do
      alias Minga.RenderModel.UI.AgentChat.StartRemedy

      retry = %StartRemedy{kind: :retry, label: "Retry", key_hint: "r"}

      new_session = %StartRemedy{
        kind: :retry,
        label: "Start new session",
        key_hint: "r"
      }

      setup = %StartRemedy{kind: :set_up_provider, label: "Set up provider", key_hint: "s"}
      headline = "Agent héadline"
      note = "Your draft is saved. SPC a n starts a new session."

      for {lifecycle, kind, reason, remedy, action, key} <- [
            {:starting, 1, "", 0, "", ""},
            {{:failed, "Could not connect to café.", retry}, 2, "Could not connect to café.", 1,
             "Retry", "r"},
            {{:failed, "The Agent session stopped unexpectedly.", new_session}, 2,
             "The Agent session stopped unexpectedly.", 1, "Start new session", "r"},
            {{:failed, "No Agent provider is set up yet.", setup}, 2,
             "No Agent provider is set up yet.", 2, "Set up provider", "s"},
            {{:failed, "The composer is unavailable.", nil}, 2, "The composer is unavailable.", 0,
             "", ""},
            {:unavailable, 3, "", 0, "", ""}
          ] do
        model = %AgentChat{
          visible?: true,
          prompt: "unfinished",
          lifecycle: lifecycle,
          lifecycle_headline: headline,
          draft_note: note
        }

        expected =
          <<kind, byte_size(reason)::16, reason::binary, remedy, byte_size(action)::16,
            action::binary, byte_size(key)::16, key::binary, byte_size(headline)::16,
            headline::binary, byte_size(note)::16, note::binary>>

        assert section!(encode(model), 0x0F) == expected

        assert <<10::16, "unfinished", _::binary>> = section!(encode(model), 0x03)
      end

      live = %AgentChat{visible?: true, lifecycle: :conversation, lifecycle_headline: headline}
      assert section!(encode(live), 0x0F) == nil
    end

    test "conversation title section carries the title, and is omitted without one" do
      chat = %AgentChat{visible?: true, model_name: "Human brain", title: "Investigate cache"}
      assert section!(encode(chat), 0x12) == <<17::16, "Investigate cache">>
      assert section!(encode(chat), 0x02) == <<11::16, "Human brain">>
      assert section!(encode(%{chat | title: nil}), 0x12) == nil
      assert section!(encode(%{chat | title: ""}), 0x12) == nil
    end

    test "stop and continue sections each name the displayed turn, and are omitted without one" do
      working = %AgentChat{
        visible?: true,
        status: :thinking,
        stop_target: {"session-a", "turn-b"}
      }

      stopped = %AgentChat{visible?: true, continue_target: {"session-a", "turn-b"}}
      target = <<9::16, "session-a", 6::16, "turn-b">>

      assert section!(encode(working), 0x0C) == target
      assert section!(encode(working), 0x11) == nil
      assert section!(encode(stopped), 0x11) == target
      assert section!(encode(stopped), 0x0C) == nil
    end

    test "the stop key hint section carries the key, and is omitted without one" do
      working = %AgentChat{
        visible?: true,
        status: :thinking,
        stop_target: {"session-a", "turn-b"}
      }

      assert section!(encode(%{working | stop_key_hint: "⌘."}), 0x1A) ==
               <<byte_size("⌘.")::16, "⌘.">>

      assert section!(encode(working), 0x1A) == nil
    end

    test "model routing section (0x1F) encodes route, credentials, capabilities, pressure, and hint, and invalidates cache" do
      base = %AgentChat{
        visible?: true,
        model_routing: %{
          route_label: "Anthropic Direct",
          credential_profile: "Personal OAuth",
          capabilities_label: "Tools · Vision",
          context_pressure_percent: 82,
          context_pressure_high?: true,
          session_details_hint: "SPC m u"
        }
      }

      {bin, caches} = AgentChatEncoder.encode(base, Caches.new())
      section = section!(bin, 0x1F)
      assert is_binary(section)

      assert <<16::16, "Anthropic Direct", 14::16, "Personal OAuth", 15::16, "Tools · Vision", 82,
               1, 7::16, "SPC m u">> = section

      assert {nil, ^caches} = AgentChatEncoder.encode(base, caches)

      unknown_pressure = %{
        base
        | model_routing: %{
            base.model_routing
            | context_pressure_percent: nil,
              context_pressure_high?: false
          }
      }

      {bin2, _caches2} = AgentChatEncoder.encode(unknown_pressure, caches)

      assert <<16::16, "Anthropic Direct", 14::16, "Personal OAuth", 15::16, "Tools · Vision",
               255, 0, 7::16, "SPC m u">> = section!(bin2, 0x1F)

      assert section!(encode(%AgentChat{visible?: true, model_routing: nil}), 0x1F) == nil
    end

    test "the transcript focus section encodes focus target, rail toggle, and scroll command, and omits when empty" do
      code_block_focus = %{
        focused_entry_id: 42,
        focused_block_index: 1,
        rail_toggle_entry_id: 17,
        rail_toggle_gen: 3,
        scroll_cmd: :page_up,
        scroll_gen: 5
      }

      assert section!(
               encode(%AgentChat{visible?: true, transcript_focus: code_block_focus}),
               0x1B
             ) ==
               <<42::32, 1::32, 17::32, 3::32, 2::8, 5::32>>

      entry_focus = %{
        focused_entry_id: 7,
        focused_block_index: -1,
        rail_toggle_entry_id: 0,
        rail_toggle_gen: 0,
        scroll_cmd: :none,
        scroll_gen: 0
      }

      assert section!(encode(%AgentChat{visible?: true, transcript_focus: entry_focus}), 0x1B) ==
               <<7::32, 0xFFFF_FFFF::32, 0::32, 0::32, 0::8, 0::32>>

      rail_toggle_only = %{
        focused_entry_id: 0,
        focused_block_index: -1,
        rail_toggle_entry_id: 17,
        rail_toggle_gen: 2,
        scroll_cmd: :none,
        scroll_gen: 0
      }

      assert section!(
               encode(%AgentChat{visible?: true, transcript_focus: rail_toggle_only}),
               0x1B
             ) ==
               <<0::32, 0xFFFF_FFFF::32, 17::32, 2::32, 0::8, 0::32>>

      for {cmd, byte} <- [page_down: 1, page_up: 2, bottom: 3, top: 4] do
        scroll_only = %{
          focused_entry_id: 0,
          focused_block_index: -1,
          rail_toggle_entry_id: 0,
          rail_toggle_gen: 0,
          scroll_cmd: cmd,
          scroll_gen: 9
        }

        assert section!(
                 encode(%AgentChat{visible?: true, transcript_focus: scroll_only}),
                 0x1B
               ) ==
                 <<0::32, 0xFFFF_FFFF::32, 0::32, 0::32, byte::8, 9::32>>
      end

      empty_focus = %{
        focused_entry_id: 0,
        focused_block_index: -1,
        rail_toggle_entry_id: 0,
        rail_toggle_gen: 0,
        scroll_cmd: :none,
        scroll_gen: 0
      }

      assert section!(encode(%AgentChat{visible?: true, transcript_focus: empty_focus}), 0x1B) ==
               nil

      assert section!(encode(%AgentChat{visible?: true}), 0x1B) == nil
    end

    test "the reply chrome section carries the clock anchor and the review key, and is omitted with neither" do
      chat = %AgentChat{visible?: true, status: :thinking}

      assert section!(
               encode(%{
                 chat
                 | session_started_at_unix_ms: 1_800_000_000_000,
                   reply_review_key: "SPC c r"
               }),
               0x19
             ) == <<1_800_000_000_000::64, byte_size("SPC c r")::16, "SPC c r">>

      assert section!(encode(%{chat | reply_review_key: "SPC c r"}), 0x19) ==
               <<0::64, byte_size("SPC c r")::16, "SPC c r">>

      assert section!(encode(chat), 0x19) == nil
    end

    test "the working folder section encodes kind, label, path, detail, can_move, and remote attribution, and omits when nil" do
      chat = %AgentChat{visible?: true, status: :idle}
      assert section!(encode(chat), 0x1C) == nil

      recovery = %Minga.RenderModel.UI.AgentChat.SendErrorRecovery{
        message_id: 7,
        offer: 42,
        kind: :retry,
        action_label: "Retry",
        pending?: false
      }

      assert section!(encode(chat), 0x1D) == nil

      assert section!(encode(%{chat | send_error_recovery: recovery}), 0x1D) ==
               IO.iodata_to_binary(
                 Minga.Protocol.Encode.encode_gui_agent_chat_send_error_recovery(%{
                   message_id: 7,
                   offer: 42,
                   kind: :retry,
                   action_label: "Retry",
                   pending: 0
                 })
               )

      pending = Minga.RenderModel.UI.AgentChat.SendErrorRecovery.mark_pending(recovery)

      assert section!(encode(%{chat | send_error_recovery: pending}), 0x1D) ==
               IO.iodata_to_binary(
                 Minga.Protocol.Encode.encode_gui_agent_chat_send_error_recovery(%{
                   message_id: 7,
                   offer: 42,
                   kind: :retry,
                   action_label: "Retrying…",
                   pending: 1
                 })
               )

      assert section!(encode(chat), 0x1E) == nil
      assert section!(encode(%{chat | stopping?: true}), 0x1E) == <<1>>

      items = [
        %{row_id: 1, kind: :file, label: "notes.md", byte_size: 420},
        %{row_id: 2, kind: :selection, label: "lib/app.ex:1-12", byte_size: 312}
      ]

      assert section!(encode(chat), 0x20) == nil

      assert section!(encode(%{chat | draft_attachment_items: items}), 0x20) ==
               IO.iodata_to_binary(
                 Minga.Protocol.Encode.encode_gui_agent_chat_draft_attachment_items(%{
                   items: [
                     %{row_id: 1, kind: :file, label: "notes.md", byte_size: 420},
                     %{row_id: 2, kind: :selection, label: "lib/app.ex:1-12", byte_size: 312}
                   ]
                 })
               )

      {cmd1, caches} = AgentChatEncoder.encode(chat, Caches.new())
      assert cmd1 != nil
      assert {nil, ^caches} = AgentChatEncoder.encode(chat, caches)
      {cmd2, caches2} = AgentChatEncoder.encode(%{chat | stopping?: true}, caches)
      assert section!(cmd2, 0x1E) == <<1>>
      {cmd3, caches3} = AgentChatEncoder.encode(%{chat | draft_attachment_items: items}, caches2)
      assert section!(cmd3, 0x20) != nil
      {cmd4, _} = AgentChatEncoder.encode(chat, caches3)
      assert section!(cmd4, 0x1E) == nil
      assert section!(cmd4, 0x20) == nil

      # Bound section 0x20 within u16 (65,535 bytes) even when row count fits in u8.
      deep_label = String.duplicate("deeply/nested/", 280) <> "file.txt"

      large_batch =
        for row_id <- 1..30 do
          %{row_id: row_id, kind: :file, label: deep_label, byte_size: 128}
        end

      bounded_payload = section!(encode(%{chat | draft_attachment_items: large_batch}), 0x20)
      assert is_binary(bounded_payload)
      assert byte_size(bounded_payload) <= 65_535
      <<kept_count::8, _rest::binary>> = bounded_payload
      assert kept_count > 0
      assert kept_count < 30
      expected_item_bytes = 15 + byte_size(deep_label)
      assert byte_size(bounded_payload) == 1 + kept_count * expected_item_bytes
      assert 1 + (kept_count + 1) * expected_item_bytes > 65_535

      # An item whose single label exceeds u16 is omitted cleanly without crashing.
      oversized_item = [
        %{row_id: 1, kind: :file, label: String.duplicate("a", 70_000), byte_size: 70_000}
      ]

      assert section!(encode(%{chat | draft_attachment_items: oversized_item}), 0x20) == nil

      scratch = %{
        kind: :scratch,
        label: "Scratch",
        path: "/home/me/.local/share/minga/scratch/s1",
        detail: "Isolated scratch folder.",
        can_move?: true,
        remote_host: "",
        remote_status: :local
      }

      encoded_scratch = section!(encode(%{chat | working_folder: scratch}), 0x1C)

      assert encoded_scratch ==
               IO.iodata_to_binary(
                 Minga.Protocol.Encode.encode_gui_agent_chat_working_folder(%{
                   kind: :scratch,
                   label: scratch.label,
                   path: scratch.path,
                   detail: scratch.detail,
                   can_move: 1,
                   remote_host: "",
                   remote_status: :local
                 })
               )

      remote = %{
        kind: :project,
        label: "Project · minga",
        path: "/srv/minga",
        detail: "",
        can_move?: false,
        remote_host: "devbox",
        remote_status: :reconnecting
      }

      encoded_remote = section!(encode(%{chat | working_folder: remote}), 0x1C)

      assert encoded_remote ==
               IO.iodata_to_binary(
                 Minga.Protocol.Encode.encode_gui_agent_chat_working_folder(%{
                   kind: :project,
                   label: remote.label,
                   path: remote.path,
                   detail: "",
                   can_move: 0,
                   remote_host: "devbox",
                   remote_status: :reconnecting
                 })
               )
    end

    test "draft attachment section carries the count and offer, and is omitted with neither" do
      for {count, offer} <- [{2, 90_000_000_000}, {0, 90_000_000_001}] do
        chat = %AgentChat{
          visible?: true,
          draft_attachment_count: count,
          draft_attachment_offer: offer
        }

        assert section!(encode(chat), 0x0A) == <<count, offer::64>>
      end

      assert section!(encode(%AgentChat{visible?: true, draft_attachment_count: 0}), 0x0A) ==
               nil
    end

    test "header carries the status byte" do
      for {status, byte} <- [
            {:idle, 0},
            {:thinking, 1},
            {:tool_executing, 2},
            {:error, 3},
            {:needs_you, 6},
            {:bogus, 0}
          ] do
        binary = encode(%AgentChat{visible?: true, status: status})
        assert <<1::8, ^byte::8>> = section!(binary, 0x01)
      end
    end

    test "model section carries the model name" do
      binary = encode(%AgentChat{visible?: true, model_name: "claude 🚀"})
      assert <<len::16, name::binary-size(len)>> = section!(binary, 0x02)
      assert name == "claude 🚀"
    end

    test "prompt section carries text and cell-grid metadata" do
      binary =
        encode(%AgentChat{
          visible?: true,
          prompt: "café",
          prompt_line_count: 3,
          prompt_cursor_line: 1,
          prompt_cursor_col: 2,
          prompt_vim_mode: :insert,
          prompt_visible_rows: 5
        })

      assert <<len::16, prompt::binary-size(len), line_count::8, cursor_line::16, cursor_col::16,
               vim_mode::8, visible_rows::8>> = section!(binary, 0x03)

      assert prompt == "café"
      assert line_count == 3
      assert cursor_line == 1
      assert cursor_col == 2
      assert vim_mode == 1
      assert visible_rows == 5
    end

    test "vim mode byte mapping" do
      for {mode, byte} <- [
            {:normal, 0},
            {:insert, 1},
            {:visual, 2},
            {:visual_line, 2},
            {:command, 3},
            {:operator_pending, 4},
            {:search, 5},
            {:search_prompt, 5},
            {:replace, 6},
            {nil, 0},
            {:weird, 0}
          ] do
        binary = encode(%AgentChat{visible?: true, prompt_vim_mode: mode})

        <<_len::16, _prompt::binary-size(0), _lc::8, _cl::16, _cc::16, vim_mode::8, _vr::8>> =
          section!(binary, 0x03)

        assert vim_mode == byte
      end
    end

    test "thinking section carries the thinking level" do
      binary = encode(%AgentChat{visible?: true, thinking_level: "high"})
      assert <<4::16, "high">> = section!(binary, 0x08)
    end

    test "nil model and prompt encode as empty strings" do
      binary =
        encode(%AgentChat{visible?: true, model_name: nil, prompt: nil, thinking_level: nil})

      assert <<0::16>> = section!(binary, 0x02)
      assert <<0::16, _meta::binary>> = section!(binary, 0x03)
      assert <<0::16>> = section!(binary, 0x08)
    end
  end

  describe "prompt completion section" do
    test "encodes each candidate's name, detail, id, tag, group and matches, then the note" do
      candidates = [
        %PromptCompletion.Candidate{
          id: "macos/Sources/Views/Agent/AgentPromptView.swift",
          name: "AgentPromptView.swift",
          detail: "macos/Sources/Views/Agent",
          tag: "open",
          matches: [0, 5]
        },
        %PromptCompletion.Candidate{
          id: "help",
          name: "help",
          detail: "Show help",
          group: "Account"
        }
      ]

      binary =
        encode(%AgentChat{
          visible?: true,
          prompt_completion: %PromptCompletion{
            type: :slash,
            candidates: candidates,
            selected: 1,
            anchor_line: 1,
            anchor_col: 2,
            note: "+40 more"
          }
        })

      <<1::8, 1::8, 1::8, 1::16, 2::16, 2::8, rows::binary>> = section!(binary, 0x07)

      assert decode_rows(rows, 2) == {
               [
                 {"AgentPromptView.swift", "macos/Sources/Views/Agent",
                  "macos/Sources/Views/Agent/AgentPromptView.swift", "open", "", [0, 5]},
                 {"help", "Show help", "help", "", "Account", []}
               ],
               "+40 more"
             }
    end

    test "a bare @ with nothing likely is visible with only its note" do
      binary =
        encode(%AgentChat{
          visible?: true,
          prompt_completion: %PromptCompletion{type: :mention, note: "Type to search files"}
        })

      assert section!(binary, 0x07) ==
               <<1, 0, 0, 0::16, 0::16, 0, 20::16, "Type to search files">>
    end

    test "empty candidates encode as not visible" do
      binary =
        encode(%AgentChat{
          visible?: true,
          prompt_completion: %PromptCompletion{type: :mention, candidates: []}
        })

      assert section!(binary, 0x07) == <<0::8>>
    end

    test "nil completion encodes as not visible" do
      assert section!(encode(%AgentChat{visible?: true}), 0x07) == <<0::8>>
    end
  end

  defp decode_rows(<<len::16, note::binary-size(len)>>, 0), do: {[], note}

  defp decode_rows(
         <<nlen::16, name::binary-size(nlen), dlen::16, detail::binary-size(dlen), ilen::16,
           id::binary-size(ilen), tlen::16, tag::binary-size(tlen), glen::16,
           group::binary-size(glen), mcount::8, matches::binary-size(mcount * 2), rest::binary>>,
         count
       ) do
    {rows, note} = decode_rows(rest, count - 1)
    positions = for <<position::16 <- matches>>, do: position
    {[{name, detail, id, tag, group, positions} | rows], note}
  end

  describe "pending approval section" do
    test "always encodes as not visible" do
      assert section!(encode(%AgentChat{visible?: true}), 0x04) == <<0::8>>
    end

    test "resident approval controls do not revive the retired chrome approval payload" do
      approval = %ApprovalView{
        session_id: "session-A",
        request_id: "request-B",
        tool_call_id: "tc-7"
      }

      base = %AgentChat{visible?: true}
      {chrome, caches} = AgentChatEncoder.encode(base, Caches.new())
      with_approval = %{base | resident_messages: [{7, {:approval_tool_call, approval}}]}

      assert encode(with_approval) == chrome
      assert section!(chrome, 0x04) == <<0>>
      assert {nil, ^caches} = AgentChatEncoder.encode(with_approval, caches)
    end
  end

  describe "version 32 resident approval message body" do
    test "encodes every preview kind after the complete immutable identity" do
      for {kind, byte} <- [args: 0, diff: 1, command: 2, target: 3] do
        approval = %ApprovalView{
          name: "edit_file",
          summary: "app.ex",
          tool_call_id: "tc-7",
          session_id: "session-A",
          request_id: "request-B",
          preview_kind: kind,
          preview_lines: ["-old", "+new"]
        }

        body = AgentChatMessageCodec.encode_message_body({:approval_tool_call, approval})

        assert <<0x09, 0, 9::16, "edit_file", 6::16, "app.ex", 4::16, "tc-7", 9::16, "session-A",
                 9::16, "request-B", ^byte::8, 2::16, 4::16, "-old", 4::16, "+new", 0::16, 0::16,
                 0, 0::16, 0::16>> = body

        assert AgentChatMessageCodec.resident_entry_size({7, {:approval_tool_call, approval}}) ==
                 8 + byte_size(body)
      end
    end

    test "carries the access lines, the rule text and the card's actions after the preview" do
      approval = %ApprovalView{
        name: "shell",
        summary: "Run `gh pr view 1`?",
        tool_call_id: "tc-7",
        session_id: "session-A",
        request_id: "request-B",
        preview_kind: :command,
        preview_lines: ["$ gh pr view 1"],
        access_lines: ["Network access", "Why: read the PR"],
        rule_text: "`gh pr view` with network",
        actions: [
          %{key: "y", decision: :approve, label: "Allow once"},
          %{key: "l", decision: :approve_rule_session, label: "Trust it"},
          %{key: "a", decision: :approve_rule_project, label: "Always for this project"},
          %{key: "n", decision: :reject, label: "Deny"},
          %{key: "s", decision: :approve_session, label: "Session"},
          %{key: "t", decision: :approve_turn, label: "Turn"}
        ]
      }

      body = AgentChatMessageCodec.encode_message_body({:approval_tool_call, approval})

      assert <<0x09, 0, 5::16, "shell", 19::16, "Run `gh pr view 1`?", 4::16, "tc-7", 9::16,
               "session-A", 9::16, "request-B", 2, 1::16, 14::16, "$ gh pr view 1", 2::16, 14::16,
               "Network access", 16::16, "Why: read the PR", 25::16, "`gh pr view` with network",
               6, 1, "y", 1, 10::16, "Allow once", 1, "l", 5, 8::16, "Trust it", 1, "a", 6,
               23::16, "Always for this project", 1, "n", 4, 4::16, "Deny", 1, "s", 2, 7::16,
               "Session", 1, "t", 3, 4::16, "Turn", 0::16, 0::16>> = body
    end

    test "ends with the key hint the card shows while the composer holds its keys" do
      approval = %ApprovalView{
        tool_call_id: "tc-7",
        session_id: "session-A",
        request_id: "request-B",
        actions: [%{key: "y", decision: :approve, label: "Allow once"}],
        key_hint: {"esc esc", "answer with keys"}
      }

      body = AgentChatMessageCodec.encode_message_body({:approval_tool_call, approval})

      assert :binary.part(body, byte_size(body), -27) ==
               <<7::16, "esc esc", 16::16, "answer with keys">>

      assert AgentChatMessageCodec.resident_entry_size({7, {:approval_tool_call, approval}}) ==
               8 + byte_size(body)
    end

    test "rejects each overflowing identity instead of truncating a control target" do
      approval = %ApprovalView{
        session_id: "session-A",
        request_id: "request-B",
        tool_call_id: "tc-7"
      }

      oversized = String.duplicate("é", 32_768)

      for field <- [:tool_call_id, :session_id, :request_id] do
        invalid = struct!(approval, [{field, oversized}])

        assert_raise EncodingError, fn ->
          AgentChatMessageCodec.encode_message_body({:approval_tool_call, invalid})
        end
      end
    end
  end
end
