defmodule Minga.Test.ProtocolGolden.Messages.Agent do
  @moduledoc """
  Message golden fixtures for the agent surfaces: the chat chrome, the resident transcript and its subagent twin, and Agent Help.

  The transcript fixtures cover every message body type (0x01 to 0x10), every markdown block kind, every preview kind, tool status, auto-approval scope and approval decision, styled runs with and without a link, a run longer than 65,535 bytes that the encoder splits, and the full-replace and append modes with eviction.
  """

  import Bitwise
  import Minga.Test.ProtocolGolden.Wire

  alias Minga.Frontend.Adapter.GUI.AgentChatEncoder
  alias Minga.Frontend.Adapter.GUI.AgentHelpEncoder
  alias Minga.Frontend.Adapter.GUI.AgentTranscriptEncoder
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.SubagentPeekTranscriptEncoder
  alias Minga.RenderModel.UI.AgentChat
  alias Minga.RenderModel.UI.AgentChat.ApprovalView
  alias Minga.RenderModel.UI.AgentChat.MarkdownBlock
  alias Minga.RenderModel.UI.AgentChat.PromptCompletion
  alias Minga.RenderModel.UI.AgentChat.StartRemedy
  alias Minga.RenderModel.UI.AgentChat.ToolCallView
  alias Minga.RenderModel.UI.AgentChat.Usage
  alias Minga.RenderModel.UI.AgentHelp
  alias Minga.RenderModel.UI.QuestionCard
  alias Minga.RenderModel.UI.SubagentPeek
  alias Minga.Test.ProtocolGolden.Messages
  alias Minga.Test.ProtocolGolden.Schema

  @invalid_utf8 <<"bad ", 0xFF, 0xFE, " text ", 0xC0>>
  @offer_a Base.decode16!("0102030405060708090A0B0C0D0E0F10")
  @offer_b Base.decode16!("F0E0D0C0B0A090807060504030201000")

  @spec fixtures() :: [Messages.fixture()]
  def fixtures,
    do:
      chat_fixtures() ++
        transcript_fixtures() ++
        transcript_detail_fixtures() ++
        subagent_fixtures() ++ subagent_detail_fixtures() ++ help_fixtures()

  @spec encoded({binary() | nil, Caches.t()}) :: binary()
  defp encoded({bytes, _caches}) when is_binary(bytes), do: bytes

  # ── gui_agent_chat ────────────────────────────────────────────────────────

  @agent_statuses %{
    idle: 0,
    thinking: 1,
    tool_executing: 2,
    error: 3,
    plan: 4,
    approval_waiting: 5,
    needs_you: 6,
    stopped: 7,
    needs_review: 8,
    done: 9
  }
  @vim_modes %{
    nil => 0,
    normal: 0,
    insert: 1,
    visual: 2,
    command: 3,
    operator_pending: 4,
    search: 5,
    replace: 6
  }

  defp chat_fixtures do
    card = %QuestionCard{
      offer: 0xFFFF_FFFF_FFFF_FFFF,
      focused: true,
      step: 1,
      steps: [{"Scope", true}, {"Tests λ", false}],
      prompt: "Which tests should run?",
      multi_select: true,
      options: [
        %{label: "Unit", description: "Fast", recommended: true, checked: true},
        %{label: "Integration", description: "", recommended: false, checked: false}
      ],
      highlight: 2,
      typed: "only café",
      editing: true,
      cursor: 4,
      submit_label: "Submit",
      queue_note: "Queued after this turn"
    }

    completion = %PromptCompletion{
      type: :slash,
      selected: 1,
      anchor_line: 2,
      anchor_col: 0xFFFF,
      note: "+3 more",
      candidates: [
        %PromptCompletion.Candidate{
          id: "/clear",
          name: "clear",
          detail: "Clear the conversation",
          tag: "",
          group: "Conversation",
          matches: [0, 1]
        },
        %PromptCompletion.Candidate{
          id: "lib/café.ex",
          name: "café.ex",
          detail: "lib",
          tag: "open",
          matches: [2, 3, 4]
        }
      ]
    }

    everything = %AgentChat{
      visible?: true,
      title: "Fix the λ parser",
      pane_label: :focused,
      pane_target: {2, 7},
      context_usage: {"62k / 200k context · 31%", "60k reported, 2k estimated"},
      lifecycle:
        {:failed, "The provider rejected the key.",
         %StartRemedy{kind: :set_up_provider, label: "Set up provider", key_hint: "SPC a p"}},
      lifecycle_headline: "Agent could not start",
      draft_note: "Your draft is saved.",
      status: :approval_waiting,
      model_name: "claude-λ",
      model_pill: "Sonnet 5 · High",
      thinking_level: "high",
      thinking_options: [{"off", "Off"}, {"low", "Low"}, {"high", "High"}],
      pending_model_change: "Next request: Sonnet 4.5 · thinking high",
      prompt: "line one\nline two",
      prompt_line_count: 2,
      prompt_cursor_line: 1,
      prompt_cursor_col: 3,
      prompt_vim_mode: :insert,
      prompt_visible_rows: 4,
      prompt_presentation: 0xFFFF_FFFF_FFFF_FFFF,
      draft_attachment_count: 2,
      draft_attachment_offer: 77,
      queue_target: {"session-1", "request-1", 9},
      pending_question: card,
      stop_target: {"session-1", "request-1"},
      stop_key_hint: "⌘.",
      transcript_focus: %{
        focused_entry_id: 42,
        focused_block_index: 1,
        rail_toggle_entry_id: 17,
        rail_toggle_gen: 3,
        scroll_cmd: :page_up,
        scroll_gen: 5
      },
      continue_target: {"session-1", "request-0"},
      session_started_at_unix_ms: 1_765_432_100_123,
      reply_review_key: "SPC a r",
      prompt_completion: completion,
      input_focused: true,
      composer_hints: [{"⌥↩", "queue"}, {"esc ↩", "send"}]
    }

    cases = [
      {"hidden", %AgentChat{visible?: false}},
      {"minimal_visible", %AgentChat{visible?: true}},
      {"every_section", everything},
      {"empty_attachment_offer",
       %AgentChat{
         visible?: true,
         draft_attachment_count: 0,
         draft_attachment_offer: 5,
         prompt_completion: %{
           completion
           | candidates: [],
             note: "Type to search files",
             type: :mention
         }
       }},
      {"lifecycle_starting",
       %AgentChat{visible?: true, lifecycle: :starting, lifecycle_headline: "Starting Agent"}},
      {"lifecycle_failed_retry",
       %AgentChat{
         visible?: true,
         lifecycle:
           {:failed, "Timed out.", %StartRemedy{kind: :retry, label: "Retry", key_hint: "r"}},
         lifecycle_headline: "Agent could not start"
       }},
      {"lifecycle_failed_no_remedy",
       %AgentChat{
         visible?: true,
         lifecycle: {:failed, "Crashed.", nil},
         lifecycle_headline: "Agent session stopped"
       }},
      {"lifecycle_unavailable",
       %AgentChat{
         visible?: true,
         lifecycle: :unavailable,
         lifecycle_headline: "Agent unavailable",
         draft_note: ""
       }}
    ]

    for {label, model} <- cases do
      Messages.inbound(
        "gui_agent_chat",
        label,
        encoded(AgentChatEncoder.encode(model, Caches.new())),
        chat_body(model)
      )
    end
  end

  defp chat_body(%AgentChat{visible?: false}), do: sections(16, [])

  defp chat_body(%AgentChat{} = m) do
    s = &Schema.section_entry("gui_agent_chat", &1, &2)

    base = [
      s.("header", %{visible: 1, status: Map.fetch!(@agent_statuses, m.status)}),
      {0x02, "model", record(model: str16(m.model_name || ""))},
      {0x03, "prompt",
       record(
         prompt: str16(m.prompt || ""),
         line_count: u8(m.prompt_line_count || 1),
         cursor_line: u16(m.prompt_cursor_line || 0),
         cursor_col: u16(m.prompt_cursor_col || 0),
         vim_mode: u8(Map.fetch!(@vim_modes, m.prompt_vim_mode)),
         visible_rows: u8(m.prompt_visible_rows || 1)
       )},
      {0x07, "completion", completion_node(m.prompt_completion)},
      {0x04, "pending", record(pending: u8(0))},
      {0x08, "thinking", record(level: str16(m.thinking_level || ""))},
      {0x09, "input_focused", record(input_focused: u8(bool(m.input_focused)))}
    ]

    prepended =
      []
      |> maybe(m.draft_attachment_count != 0 or m.draft_attachment_offer != nil, fn ->
        s.("draft_attachments", %{
          count: m.draft_attachment_count,
          offer: m.draft_attachment_offer || 0
        })
      end)
      |> maybe(m.pending_question != nil, fn ->
        {0x0B, "pending_question", question_node(m.pending_question)}
      end)
      |> maybe(m.stop_target != nil, fn -> {0x0C, "stop_target", turn_target(m.stop_target)} end)
      |> maybe(m.stop_key_hint != nil, fn -> s.("stop_key_hint", %{key: m.stop_key_hint}) end)
      |> maybe(
        m.transcript_focus != nil and
          (m.transcript_focus.focused_entry_id > 0 or m.transcript_focus.rail_toggle_gen > 0 or
             m.transcript_focus.scroll_gen > 0),
        fn ->
          tf = m.transcript_focus

          scroll_cmd =
            case tf.scroll_cmd do
              :none -> 0
              :page_down -> 1
              :page_up -> 2
              :bottom -> 3
              :top -> 4
            end

          s.("transcript_focus", %{
            focused_entry_id: tf.focused_entry_id,
            focused_block_index: band(tf.focused_block_index, 0xFFFF_FFFF),
            rail_toggle_entry_id: tf.rail_toggle_entry_id,
            rail_toggle_gen: tf.rail_toggle_gen,
            scroll_cmd: scroll_cmd,
            scroll_gen: tf.scroll_gen
          })
        end
      )
      |> maybe(m.continue_target != nil, fn ->
        {session, request} = m.continue_target
        s.("continue_target", %{session_id: session, request_id: request})
      end)
      |> maybe(m.queue_target != nil, fn ->
        {session, request, sequence} = m.queue_target
        s.("queue_target", %{session_id: session, request_id: request, sequence: sequence})
      end)
      |> maybe(m.lifecycle != :conversation, fn -> s.("lifecycle", lifecycle_value(m)) end)
      |> maybe(m.composer_hints != [], fn ->
        s.("composer_hints", %{
          hints: Enum.map(m.composer_hints, fn {k, a} -> %{keys: k, action: a} end)
        })
      end)
      |> maybe(m.title not in [nil, ""], fn -> s.("conversation_title", %{title: m.title}) end)
      |> maybe(m.context_usage != nil, fn ->
        {label, detail} = m.context_usage
        s.("context_usage", %{label: label, detail: detail})
      end)
      |> maybe(m.pending_model_change not in [nil, ""], fn ->
        s.("pending_model_change", %{label: m.pending_model_change})
      end)
      |> maybe(m.thinking_options != [], fn ->
        s.("thinking_options", %{
          options:
            Enum.map(m.thinking_options, fn {level, label} -> %{level: level, label: label} end)
        })
      end)
      |> maybe(m.pane_label in [:focused, :unfocused], fn ->
        s.("pane_label", %{focused: bool(m.pane_label == :focused)})
      end)
      |> maybe(m.pane_target != nil, fn ->
        {window_id, generation} = m.pane_target
        s.("pane_target", %{window_id: window_id, generation: generation})
      end)
      |> maybe(m.model_pill not in [nil, ""], fn ->
        s.("model_pill", %{label: m.model_pill})
      end)
      |> maybe(m.session_started_at_unix_ms != nil or m.reply_review_key != nil, fn ->
        s.("reply_chrome", %{
          session_started_at_unix_ms: m.session_started_at_unix_ms || 0,
          review_key: m.reply_review_key || ""
        })
      end)
      |> maybe(m.prompt_presentation != nil, fn ->
        s.("prompt_presentation", %{generation: m.prompt_presentation})
      end)

    sections(16, prepended ++ base)
  end

  # The encoder prepends each optional section in turn, so the last one added comes first.
  defp maybe(acc, true, fun), do: [fun.() | acc]
  defp maybe(acc, false, _fun), do: acc

  defp turn_target({session, request}),
    do: record(session_id: str16(session), request_id: str16(request))

  defp lifecycle_value(%AgentChat{lifecycle: lifecycle} = m) do
    {kind, reason, remedy} =
      case lifecycle do
        :starting -> {1, "", nil}
        {:failed, reason, remedy} -> {2, reason, remedy}
        :unavailable -> {3, "", nil}
      end

    {remedy_byte, label, hint} =
      case remedy do
        nil -> {0, "", ""}
        %StartRemedy{kind: :retry} = r -> {1, r.label, r.key_hint}
        %StartRemedy{kind: :set_up_provider} = r -> {2, r.label, r.key_hint}
      end

    %{
      kind: kind,
      reason: reason,
      remedy: remedy_byte,
      action_label: label,
      key_hint: hint,
      headline: m.lifecycle_headline,
      note: m.draft_note
    }
  end

  defp completion_node(%PromptCompletion{candidates: candidates, note: note} = c)
       when candidates != [] or note != "" do
    record(
      visible: u8(1),
      type: u8(if(c.type == :slash, do: 1, else: 0)),
      selected: u8(c.selected),
      anchor_line: u16(c.anchor_line || 0),
      anchor_col: u16(c.anchor_col || 0),
      candidates:
        list(
          8,
          for cand <- candidates do
            record(
              name: str16(cand.name),
              detail: str16(cand.detail),
              id: str16(cand.id),
              tag: str16(cand.tag),
              group: str16(cand.group),
              matches: list(8, Enum.map(cand.matches, &u16/1))
            )
          end
        ),
      note: str16(note)
    )
  end

  defp completion_node(_completion), do: record(visible: u8(0))

  defp question_node(%QuestionCard{} = c) do
    record(
      offer: u64(c.offer),
      focused: u8(bool(c.focused)),
      step: u8(c.step),
      steps:
        list(
          8,
          for(
            {header, answered} <- c.steps,
            do: record(header: str16(header), answered: u8(bool(answered)))
          )
        ),
      prompt: str16(c.prompt),
      multi_select: u8(bool(c.multi_select)),
      options:
        list(
          8,
          for o <- c.options do
            record(
              label: str16(o.label),
              description: str16(o.description),
              recommended: u8(bool(o.recommended)),
              checked: u8(bool(o.checked))
            )
          end
        ),
      highlight: u8(c.highlight),
      typed: str16(c.typed),
      editing: u8(bool(c.editing)),
      cursor: u16(c.cursor),
      submit_label: str16(c.submit_label),
      queue_note: str16(c.queue_note)
    )
  end

  defp bool(true), do: 1
  defp bool(_), do: 0

  # ── gui_agent_transcript ──────────────────────────────────────────────────

  defp transcript_fixtures do
    messages = every_message_body()

    full =
      for {label, model} <- [
            {"full_replace_empty",
             %AgentChat{visible?: true, transcript_epoch: 0, resident_messages: []}},
            {"full_replace_every_body",
             %AgentChat{
               visible?: true,
               transcript_epoch: 0xFFFF_FFFF,
               resident_messages: messages,
               resident_truncated?: true
             }},
            {"full_replace_long_run_split",
             %AgentChat{
               visible?: true,
               transcript_epoch: 3,
               resident_messages: [{1, {:styled_assistant, [[long_run()]]}}]
             }},
            {"full_replace_invalid_utf8",
             %AgentChat{
               visible?: true,
               transcript_epoch: 4,
               resident_messages: [{1, {:user, @invalid_utf8}}, {2, {:assistant, ""}}]
             }}
          ] do
        Messages.inbound(
          "gui_agent_transcript",
          label,
          encoded(AgentTranscriptEncoder.encode(model, Caches.new())),
          transcript_full(
            model.transcript_epoch,
            model.resident_truncated?,
            model.resident_messages
          )
        )
      end

    # Appends are deltas against what the encoder sent before, so each starts from a full replace of `before`.
    before = [{1, {:user, "Hi"}}, {2, {:assistant, "Hel"}}, {3, {:system, "note", :info}}]

    appends = [
      {"append_streaming_patch", before,
       [{1, {:user, "Hi"}}, {2, {:assistant, "Hel"}}, {3, {:system, "note λ", :info}}], false,
       {0, 2}},
      {"append_new_message", before, before ++ [{4, {:assistant, "Next"}}], false, {0, 3}},
      {"append_trim_front", before,
       [{2, {:assistant, "Hel"}}, {3, {:system, "note", :info}}, {4, {:user, "More"}}], false,
       {1, 2}},
      {"append_truncation_only", before, before, true, {0, 3}}
    ]

    deltas =
      for {label, first, second, truncated, {trim_front, base_count}} <- appends do
        base = %AgentChat{visible?: true, transcript_epoch: 5, resident_messages: first}
        {_seed, caches} = AgentTranscriptEncoder.encode(base, Caches.new())
        next = %{base | resident_messages: second, resident_truncated?: truncated}

        Messages.inbound(
          "gui_agent_transcript",
          label,
          encoded(AgentTranscriptEncoder.encode(next, caches)),
          transcript_append(5, truncated, trim_front, base_count, Enum.drop(second, base_count))
        )
      end

    full ++ deltas ++ markdown_table_fixtures()
  end

  defp markdown_table_fixtures do
    # Raw protocol_docs fixture for protocol v150 markdown block kind 0x08 (table) before the BEAM encoder lands (#6513).
    table_6513 =
      table_block_node(
        1,
        0,
        [0, 0],
        [
          [{"Situation", 0, 0, 0x01}],
          [{"What to show", 0, 0, 0x01}]
        ],
        [
          [
            [{"Local", 0, 0, 0}],
            [
              {"Show ", 0, 0, 0},
              {"bold", 0, 0, 0x01},
              {" and ", 0, 0, 0},
              {"inline code", 0, 0, 0x10},
              {".", 0, 0, 0}
            ]
          ],
          [
            [{"Remote", 0, 0, 0}],
            [{"Show the host.", 0, 0, 0}]
          ]
        ]
      )

    header_only_aligned =
      table_block_node(
        2,
        0,
        [0, 1, 2, 3],
        [
          [{"Default", 0, 0, 0x01}],
          [{"Left", 0, 0, 0x01}],
          [{"Center", 0, 0, 0x01}],
          [{"Docs", 0x61AFEF, 0, 0x01 ||| 0x04, "https://example.com/λ"}]
        ],
        []
      )

    body =
      record(
        version: u8(1),
        mode: u8(0),
        epoch: u32(10),
        truncated: u8(0),
        messages:
          list(32, [
            record(
              id: u32(1),
              body:
                sized(
                  32,
                  record(
                    type: u8(0x0A),
                    blocks: list(16, [table_6513, header_only_aligned])
                  )
                )
            )
          ])
      )

    [Messages.documented_inbound("gui_agent_transcript", "full_replace_markdown_table", body)]
  end

  defp transcript_detail_fixtures do
    model = %AgentChat{
      visible?: true,
      transcript_epoch: 9,
      resident_messages: [
        {1, {:tool_call, %ToolCallView{diff_counts: {3, 1}, status: :complete}}},
        {2, {:tool_call, %ToolCallView{started_at_unix_ms: 1_800_000_000_000, stop_key: "⌘."}}},
        {3,
         {:approval_tool_call,
          %ApprovalView{
            tool_call_id: "tc",
            session_id: "s",
            request_id: "r",
            filename: "λ.ex",
            diff_counts: {0, 2}
          }},
         %{
           timestamp: nil,
           occurred_at_unix_ms: nil,
           footer: {:waiting, "Waiting for you"},
           turn_number: nil
         }},
        {4, {:user, "Retry read"},
         %{
           timestamp: "8:55 PM",
           occurred_at_unix_ms: 1_800_000_000_000,
           footer: nil,
           turn_number: 2
         }},
        {5, {:assistant, "Retry updated"},
         %{
           timestamp: "8:56 PM",
           occurred_at_unix_ms: 1_800_000_060_000,
           footer: {:changed, "1 file changed", "12 s"},
           turn_number: nil
         }}
      ]
    }

    <<_opcode, size::32, _payload::binary-size(size), _transcript::binary>> =
      wire = encoded(AgentTranscriptEncoder.encode(model, Caches.new()))

    [
      Messages.inbound(
        "gui_agent_transcript_details",
        "tool_and_approval",
        binary_part(wire, 0, 5 + size),
        Schema.command_fields("gui_agent_transcript_details", %{
          epoch: 9,
          entries: [
            %{
              id: 1,
              has_diff: 1,
              lines_added: 3,
              lines_removed: 1,
              edit_filename: "",
              started_at_unix_ms: 0,
              stop_key: "",
              timestamp: "",
              footer_kind: 0,
              footer_label: "",
              footer_duration: "",
              occurred_at_unix_ms: 0,
              turn_number: 0
            },
            %{
              id: 2,
              has_diff: 0,
              lines_added: 0,
              lines_removed: 0,
              edit_filename: "",
              started_at_unix_ms: 1_800_000_000_000,
              stop_key: "⌘.",
              timestamp: "",
              footer_kind: 0,
              footer_label: "",
              footer_duration: "",
              occurred_at_unix_ms: 0,
              turn_number: 0
            },
            %{
              id: 3,
              has_diff: 1,
              lines_added: 0,
              lines_removed: 2,
              edit_filename: "λ.ex",
              started_at_unix_ms: 0,
              stop_key: "",
              timestamp: "",
              footer_kind: 1,
              footer_label: "Waiting for you",
              footer_duration: "",
              occurred_at_unix_ms: 0,
              turn_number: 0
            },
            %{
              id: 4,
              has_diff: 0,
              lines_added: 0,
              lines_removed: 0,
              edit_filename: "",
              started_at_unix_ms: 0,
              stop_key: "",
              timestamp: "8:55 PM",
              footer_kind: 0,
              footer_label: "",
              footer_duration: "",
              occurred_at_unix_ms: 1_800_000_000_000,
              turn_number: 2
            },
            %{
              id: 5,
              has_diff: 0,
              lines_added: 0,
              lines_removed: 0,
              edit_filename: "",
              started_at_unix_ms: 0,
              stop_key: "",
              timestamp: "8:56 PM",
              footer_kind: 2,
              footer_label: "1 file changed",
              footer_duration: "12 s",
              occurred_at_unix_ms: 1_800_000_060_000,
              turn_number: 0
            }
          ]
        })
      )
    ]
  end

  defp transcript_full(epoch, truncated, messages) do
    record(
      version: u8(1),
      mode: u8(0),
      epoch: u32(epoch),
      truncated: u8(bool(truncated)),
      messages: list(32, Enum.map(messages, &transcript_message/1))
    )
  end

  defp transcript_append(epoch, truncated, trim_front, base_count, messages) do
    record(
      version: u8(1),
      mode: u8(1),
      epoch: u32(epoch),
      truncated: u8(bool(truncated)),
      trim_front: u32(trim_front),
      base_count: u32(base_count),
      messages: list(32, Enum.map(messages, &transcript_message/1))
    )
  end

  defp transcript_message({id, body}), do: record(id: u32(id), body: sized(32, body_node(body)))

  # 70,000 ASCII bytes: the encoder splits it into a 65,535-byte run and a 4,465-byte run.
  defp long_run, do: {String.duplicate("x", 70_000), 0xABB2BF, 0x282C34, 0x10}

  defp every_message_body do
    tool = %ToolCallView{
      name: "bash",
      step: "Running `mix test`",
      state: :working,
      summary: "mix test",
      result: "",
      status: :running,
      is_error: false,
      collapsed: false,
      duration_ms: nil,
      auto_approved_scope: nil,
      preview_kind: :command,
      preview_lines: ["$ mix test", "cwd: ~/src/λ"]
    }

    done = %{
      tool
      | status: :complete,
        state: :done,
        step: "Ran `mix test`",
        result: "12 tests, 0 failures",
        duration_ms: 1234,
        auto_approved_scope: :session,
        preview_kind: :args,
        preview_lines: []
    }

    styled = [
      [{"plain ", 0xABB2BF, 0x282C34, 0}, {"bold", 0xFFFFFF, 0, 0x01 ||| 0x02 ||| 0x04 ||| 0x10}],
      [],
      [{"a link", 0x61AFEF, 0, 0, "https://example.com/λ"}, {"flag cleared", 0, 0, 0x08}]
    ]

    markdown = [
      MarkdownBlock.paragraph(1, [[{"Para ", 0, 0, 0}]]),
      MarkdownBlock.heading(2, 3, [[{"Heading", 0, 0, 0x01}]]),
      %MarkdownBlock{
        id: 3,
        kind: :list_item,
        indent: 2,
        ordered: true,
        ordinal: 0xFFFF_FFFF,
        lines: [[{"item", 0, 0, 0}]]
      },
      %MarkdownBlock{id: 4, kind: :blockquote, lines: []},
      %MarkdownBlock{id: 5, kind: :rule},
      %MarkdownBlock{id: 6, kind: :spacer, height: 255},
      %MarkdownBlock{
        id: 7,
        kind: :code_block,
        flags: 0x01,
        language: "elixir",
        label: "lib/café.ex",
        target_path: "/src/lib/café.ex",
        capability_flags: 0x07,
        lines: [[{"defmodule A do", 0xC678DD, 0, 0x10}], [{"end", 0xC678DD, 0, 0x10}]]
      }
    ]

    approval = %ApprovalView{
      name: "write",
      tool_call_id: "call-1",
      session_id: "session-1",
      request_id: "request-1",
      summary: "Write notes λ.txt?",
      preview_kind: :diff,
      preview_lines: ["+ added", "- removed"],
      access_lines: ["Write ~/Downloads", "Why: saves the notes"],
      rule_text: "`gh pr view` with network",
      actions: [
        %{key: "y", decision: :approve, label: "Approve once"},
        %{key: "a", decision: :approve_session, label: "Always for this session"},
        %{key: "t", decision: :approve_turn, label: "This turn"},
        %{key: "n", decision: :reject, label: "Deny"},
        %{key: "l", decision: :approve_rule_session, label: "Trust rule"},
        %{key: "p", decision: :approve_rule_project, label: "Always for this project"}
      ],
      key_hint: {"esc esc", "answer with keys"}
    }

    [
      {1, {:user, "Hello λ"}},
      {2, {:user, "with attachments", [:ignored]}},
      {3, {:assistant, "Hi there"}},
      {4, {:thinking, "Considering…", true, 4_200}},
      {5, {:tool_call, tool}},
      {6,
       {:tool_call,
        %{
          done
          | status: :error,
            is_error: true,
            state: :failed,
            auto_approved_scope: :turn,
            preview_kind: :target,
            preview_lines: ["lib/a.ex"]
        }}},
      {7, {:tool_call, %{done | status: :denied, state: :stopped, duration_ms: 0}}},
      {8, {:tool_call, %{done | status: :cancelled, state: :stopped}}},
      {9, {:tool_call, %{done | status: :approval_expired, state: :failed, preview_kind: :diff}}},
      {10, {:system, "Saved", :info}},
      {11, {:system, "Failed λ", :error}},
      {12,
       {:usage,
        %Usage{input: 1000, output: 2000, cache_read: 3, cache_write: 0xFFFF_FFFF, cost: 0.012345}}},
      {13, {:styled_assistant, styled}},
      {14, {:styled_tool_call, done, styled}},
      {15, {:approval_tool_call, approval}},
      {16,
       {:approval_tool_call,
        %{
          approval
          | key_hint: nil,
            actions: [],
            access_lines: [],
            rule_text: "",
            preview_kind: :args,
            summary: nil
        }}},
      {17, {:assistant_markdown, markdown}},
      {18, {:tool_call, %{done | retained_output_offer: @offer_a}}},
      {19, {:styled_tool_call, %{done | retained_output_offer: @offer_a}, []}},
      {20,
       {:tool_call,
        %{
          done
          | folder_recovery: {@offer_b, "Allow folder", "SPC a f"},
            state: :stopped,
            step: "Stopped: no access to ~/x"
        }}},
      {21, {:tool_call, %{done | source_link: {@offer_a, "café.ex"}}}},
      {22,
       {:tool_call, %{done | source_link: {@offer_a, "a.ex"}, retained_output_offer: @offer_b}}},
      {23, {:styled_tool_call, %{done | source_link: {@offer_b, "b.ex"}}, styled}},
      {24,
       {:styled_tool_call,
        %{done | source_link: {@offer_b, "b.ex"}, retained_output_offer: @offer_a}, []}},
      # The action count is a u8, so 255 actions is the most one approval carries.
      {25,
       {:approval_tool_call,
        %{
          approval
          | actions:
              for(
                n <- 1..255,
                do: %{key: "k#{n}", decision: :approve, label: "Action #{n}"}
              )
        }}},
      {26, {:user, "Steer now λ", [], :sent_now}}
    ]
  end

  @states %{working: 1, needs_you: 2, waiting: 3, stopped: 4, failed: 5, done: 6}
  @statuses %{running: 0, complete: 1, error: 2, denied: 3, cancelled: 4, approval_expired: 5}
  @preview_kinds %{args: 0, diff: 1, command: 2, target: 3}
  @scopes %{nil => 0, session: 1, turn: 2}
  @decisions %{
    approve: 1,
    approve_session: 2,
    approve_turn: 3,
    reject: 4,
    approve_rule_session: 5,
    approve_rule_project: 6
  }

  defp body_node({:user, text}), do: record(type: u8(0x01), text: str32(text))
  defp body_node({:user, text, _attachments}), do: body_node({:user, text})

  defp body_node({:user, text, _attachments, :sent_now}),
    do: record(type: u8(0x10), text: str32(text))

  defp body_node({:assistant, text}), do: record(type: u8(0x02), text: str32(text))

  defp body_node({:thinking, text, collapsed, duration_ms}),
    do:
      record(
        type: u8(0x03),
        collapsed: u8(bool(collapsed)),
        text: str32(text),
        duration_ms: u32(duration_ms || 0)
      )

  defp body_node({:system, text, level}),
    do: record(type: u8(0x05), level: u8(if(level == :error, do: 1, else: 0)), text: str32(text))

  defp body_node({:usage, %Usage{} = u}) do
    record(
      type: u8(0x06),
      input: u32(u.input),
      output: u32(u.output),
      cache_read: u32(u.cache_read),
      cache_write: u32(u.cache_write),
      cost_micros: u32(round(u.cost * 1_000_000))
    )
  end

  defp body_node({:styled_assistant, lines}),
    do: record(type: u8(0x07), lines: styled_lines(lines))

  defp body_node({:assistant_markdown, blocks}),
    do: record(type: u8(0x0A), blocks: list(16, Enum.map(blocks, &block_node/1)))

  defp body_node({:tool_call, %ToolCallView{} = tc}),
    do:
      record(
        tool_header(tc, :plain) ++ tool_fields(tc) ++ [result: str32(tc.result)] ++ tool_tail(tc)
      )

  defp body_node({:styled_tool_call, %ToolCallView{} = tc, lines}),
    do:
      record(
        tool_header(tc, :styled) ++
          tool_fields(tc) ++ [lines: styled_lines(lines)] ++ tool_tail(tc)
      )

  defp body_node({:approval_tool_call, %ApprovalView{} = a}) do
    {hint_keys, hint_action} = a.key_hint || {"", ""}

    record(
      type: u8(0x09),
      status: u8(0),
      name: str16(a.name),
      summary: str16(a.summary || ""),
      tool_call_id: str16(a.tool_call_id),
      session_id: str16(a.session_id),
      request_id: str16(a.request_id),
      preview_kind: u8(Map.fetch!(@preview_kinds, a.preview_kind)),
      preview_lines: list(16, Enum.map(a.preview_lines, &str16/1)),
      access_lines: list(16, Enum.map(a.access_lines, &str16/1)),
      rule_text: str16(a.rule_text),
      actions:
        list(
          8,
          for(
            act <- a.actions,
            do:
              record(
                key: str8(act.key),
                decision: u8(Map.fetch!(@decisions, act.decision)),
                label: str16(act.label)
              )
          )
        ),
      key_hint_keys: str16(hint_keys),
      key_hint_action: str16(hint_action)
    )
  end

  defp tool_header(%ToolCallView{folder_recovery: {offer, label, hint}}, :plain),
    do: [
      type: u8(0x0D),
      folder_recovery_offer: fixed(offer),
      action_label: str16(label),
      key_hint: str16(hint)
    ]

  defp tool_header(
         %ToolCallView{source_link: {offer, label}, retained_output_offer: retained},
         kind
       ) do
    type = if kind == :plain, do: 0x0E, else: 0x0F

    [
      type: u8(type),
      source_offer: fixed(offer),
      source_label: str16(label),
      retained_output_present: u8(if(retained, do: 1, else: 0))
    ] ++
      if(retained, do: [retained_output_offer: fixed(retained)], else: [])
  end

  defp tool_header(%ToolCallView{retained_output_offer: nil}, :plain), do: [type: u8(0x04)]
  defp tool_header(%ToolCallView{retained_output_offer: nil}, :styled), do: [type: u8(0x08)]

  defp tool_header(%ToolCallView{retained_output_offer: offer}, :plain),
    do: [type: u8(0x0B), retained_output_offer: fixed(offer)]

  defp tool_header(%ToolCallView{retained_output_offer: offer}, :styled),
    do: [type: u8(0x0C), retained_output_offer: fixed(offer)]

  defp tool_fields(%ToolCallView{} = tc) do
    [
      status: u8(Map.fetch!(@statuses, tc.status)),
      error: u8(bool(tc.is_error)),
      collapsed: u8(bool(tc.collapsed)),
      duration_ms: u32(tc.duration_ms || 0),
      name: str16(tc.name),
      summary: str16(tc.summary),
      state: u8(Map.fetch!(@states, tc.state)),
      step: str16(tc.step)
    ]
  end

  defp tool_tail(%ToolCallView{} = tc) do
    [
      auto_approved: u8(Map.fetch!(@scopes, tc.auto_approved_scope)),
      preview_kind: u8(Map.fetch!(@preview_kinds, tc.preview_kind)),
      preview_lines: list(16, Enum.map(tc.preview_lines, &str16/1))
    ]
  end

  defp styled_lines(lines), do: list(16, Enum.map(lines, &styled_line/1))

  defp styled_line(runs), do: record(runs: list(16, Enum.flat_map(runs, &run_nodes/1)))

  defp run_nodes(run) do
    case elem(run, 0) do
      <<head::binary-size(65_535), tail::binary>> when tail != "" ->
        run_nodes(put_elem(run, 0, head)) ++ run_nodes(put_elem(run, 0, tail))

      _text ->
        [run_node(run)]
    end
  end

  defp run_node({text, fg, bg, flags, url}),
    do:
      record(
        text: str16(text),
        fg: rgb(fg),
        bg: rgb(bg),
        flags: u8(flags ||| 0x08),
        url: str16(url)
      )

  defp run_node({text, fg, bg, flags}),
    do: record(text: str16(text), fg: rgb(fg), bg: rgb(bg), flags: u8(flags &&& bnot(0x08)))

  defp block_node(%MarkdownBlock{} = b) do
    kinds = %{
      paragraph: 1,
      heading: 2,
      list_item: 3,
      blockquote: 4,
      rule: 5,
      spacer: 6,
      code_block: 7
    }

    head = [block_id: u32(b.id), kind: u8(Map.fetch!(kinds, b.kind)), flags: u8(b.flags)]

    rest =
      case b.kind do
        k when k in [:paragraph, :blockquote] ->
          [lines: styled_lines(b.lines)]

        :heading ->
          [level: u8(b.level), lines: styled_lines(b.lines)]

        :list_item ->
          [
            indent: u8(b.indent),
            ordered: u8(bool(b.ordered)),
            ordinal: u32(b.ordinal),
            lines: styled_lines(b.lines)
          ]

        :rule ->
          []

        :spacer ->
          [height: u8(b.height)]

        :code_block ->
          [
            language: str16(b.language),
            label: str16(b.label),
            target_path: str16(b.target_path),
            capability_flags: u8(b.capability_flags),
            lines: styled_lines(b.lines)
          ]
      end

    record(head ++ rest)
  end

  defp table_block_node(id, flags, alignments, header_cells, rows) do
    column_count = length(alignments)

    if length(header_cells) != column_count or
         Enum.any?(rows, fn row -> length(row) != column_count end) do
      raise ArgumentError, "table block rows and header_cells must match column_count"
    end

    record(
      block_id: u32(id),
      kind: u8(8),
      flags: u8(flags),
      column_count: u8(column_count),
      alignments: list(nil, Enum.map(alignments, &u8/1)),
      header_cells: list(nil, Enum.map(header_cells, &styled_line/1)),
      row_count: u16(length(rows)),
      rows: list(nil, Enum.map(rows, fn row -> list(nil, Enum.map(row, &styled_line/1)) end))
    )
  end

  # ── gui_subagent_peek_transcript ──────────────────────────────────────────

  defp subagent_fixtures do
    pane = %{token: "child-1", title: "Child", state: :working}

    messages = [
      {1, {:user, "Child task λ"}},
      {2, {:thinking, "Considering…", true, 4_200}},
      {3, {:assistant, "On it"}}
    ]

    peek = %SubagentPeek{pane: pane, transcript: {9, messages, false}}
    {_seed, caches} = SubagentPeekTranscriptEncoder.encode(peek, Caches.new())
    added = [{4, {:thinking, "Checking child steps", true, 4_200}}, {5, {:system, "done", :info}}]

    [
      Messages.inbound(
        "gui_subagent_peek_transcript",
        "full_replace",
        encoded(SubagentPeekTranscriptEncoder.encode(peek, Caches.new())),
        transcript_full(9, false, messages)
      ),
      Messages.inbound(
        "gui_subagent_peek_transcript",
        "append",
        encoded(
          SubagentPeekTranscriptEncoder.encode(
            %{peek | transcript: {9, messages ++ added, true}},
            caches
          )
        ),
        transcript_append(9, true, 0, 3, added)
      ),
      Messages.inbound(
        "gui_subagent_peek_transcript",
        "empty",
        encoded(
          SubagentPeekTranscriptEncoder.encode(%{peek | transcript: {0, [], false}}, Caches.new())
        ),
        transcript_full(0, false, [])
      )
    ]
  end

  # ── gui_subagent_peek_details ─────────────────────────────────────────────

  defp subagent_detail_fixtures do
    empty_run = fn text, fg, bg, flags, url ->
      %{text: text, fg: fg, bg: bg, flags: flags, url: url}
    end

    heading_block = %{
      block_id: 1,
      kind: 2,
      level: 2,
      flags: 0,
      number: 0,
      language: "",
      code: "",
      runs: [empty_run.("Audit subagent peek details", 0xECEFF4, 0x000000, 1, "")],
      lines: [],
      header_cells: [],
      rows: []
    }

    paragraph_block = %{
      block_id: 2,
      kind: 1,
      level: 0,
      flags: 0,
      number: 0,
      language: "",
      code: "",
      runs: [
        empty_run.("Check ", 0xD8DEE9, 0x000000, 0, ""),
        empty_run.("docs/protocol_schema.toml", 0x88C0D0, 0x000000, 0x10, "")
      ],
      lines: [],
      header_cells: [],
      rows: []
    }

    list_block = %{
      block_id: 3,
      kind: 3,
      level: 0,
      flags: 1,
      number: 1,
      language: "",
      code: "",
      runs: [empty_run.("Verify token matching", 0xD8DEE9, 0x000000, 0, "")],
      lines: [],
      header_cells: [],
      rows: []
    }

    code_block = %{
      block_id: 4,
      kind: 7,
      level: 0,
      flags: 1,
      number: 0,
      language: "elixir",
      code: "IO.inspect(:ok)",
      runs: [],
      lines: [
        %{runs: [empty_run.("IO.inspect(:ok)", 0xA3BE8C, 0x2E3440, 0x10, "")]}
      ],
      header_cells: [],
      rows: []
    }

    table_block = %{
      block_id: 5,
      kind: 8,
      level: 0,
      flags: 0,
      number: 0,
      language: "",
      code: "",
      runs: [],
      lines: [],
      header_cells: [
        %{alignment: 1, runs: [empty_run.("Field", 0xECEFF4, 0x000000, 1, "")]},
        %{alignment: 3, runs: [empty_run.("Source", 0xECEFF4, 0x000000, 1, "")]}
      ],
      rows: [
        %{
          cells: [
            %{runs: [empty_run.("model", 0xD8DEE9, 0x000000, 0, "")]},
            %{runs: [empty_run.("explicit", 0xA3BE8C, 0x000000, 0, "")]}
          ]
        }
      ]
    }

    [
      Messages.documented_inbound(
        "gui_subagent_peek_details",
        "populated",
        Schema.command_fields("gui_subagent_peek_details", %{
          window_id: 7,
          token: "child-42",
          assignment: "Audit subagent peek details",
          model: "claude-sonnet-4",
          model_source: 3,
          thinking_level: "high",
          thinking_source: 3,
          brief_blocks: [heading_block, paragraph_block, list_block, code_block, table_block]
        })
      )
    ]
  end

  # ── gui_agent_help ────────────────────────────────────────────────────────

  defp help_fixtures do
    groups = [
      {"Conversation", [{"SPC a n", "New session"}, {"⌥↩", "Queue λ"}]},
      {"Empty group", []}
    ]

    max_groups =
      [{"Many", for(n <- 1..255, do: {"k#{n}", "Binding #{n}"})}] ++
        for(n <- 2..255, do: {"G#{n}", []})

    for {label, model, body} <- [
          {"hidden", %AgentHelp{visible?: false}, record(version: u8(1), visible: u8(0))},
          {"visible_no_groups", %AgentHelp{visible?: true, groups: []}, help_body([])},
          {"visible_groups", %AgentHelp{visible?: true, groups: groups}, help_body(groups)},
          # Group and binding counts are u8, so 255 of each is the most one message carries.
          {"max_groups_and_bindings", %AgentHelp{visible?: true, groups: max_groups},
           help_body(max_groups)}
        ] do
      Messages.inbound(
        "gui_agent_help",
        label,
        encoded(AgentHelpEncoder.encode(model, Caches.new())),
        body
      )
    end
  end

  defp help_body(groups) do
    record(
      version: u8(1),
      visible: u8(1),
      groups:
        list(
          8,
          for {title, bindings} <- groups do
            record(
              title: str16(title),
              bindings:
                list(8, for({k, d} <- bindings, do: record(key: str8(k), description: str16(d))))
            )
          end
        )
    )
  end
end
