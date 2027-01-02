defmodule Minga.Test.Storyboard.Scenarios.Minga do
  @moduledoc "Registry entries for the `minga` journey: tasks, review, conversation, approvals and the act menu."

  import ExUnit.Assertions
  import Minga.Test.Storyboard.Assertions

  alias MingaAgent.ArtifactStore
  alias MingaAgent.ArtifactStore.CaptureSpec
  alias MingaAgent.ArtifactStores
  alias MingaAgent.Session.JobLedger.Record, as: JobRecord
  alias MingaAgent.Session.JobNotice
  alias Minga.Buffer.EditSource
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.QuestionProvider
  alias Minga.Test.Storyboard.Scenarios.Edit
  alias Minga.Test.Storyboard.Session

  @peek_conversation [
    open?: true,
    peek?: true,
    turn: :working,
    prompt: "Review the marketing site for unfair claims and unnecessary jargon."
  ]

  @provider_overload_response "Our servers are currently overloaded. Please try again later."
  @provider_overload_message "The model provider is overloaded. Try again shortly."
  @provider_overload_draft "Compare the layout with yesterday's build."

  # The queue scene starts with finished history. The working and stopped
  # conversation scenes deliver tool events to the actual active request below.
  # A notice longer than any transcript width: its last words say what to do, so
  # every frontend shows it whole, wrapped, never clipped.
  @long_notice "Saved the retry notes to lib/native/usage_limit/notes.md; open that file to review the plan, window and reset time."
  @queue_rows [
    "Then run the session tests and fix what fails.",
    "Update docs/CONFIGURATION.md with the new limit message."
  ]

  # Minga's three pending changes sit on consecutive lines of the map `parse_rg_json_line/1` builds.
  @review_file Session.default_file()
  @review_prompt "Reject all 3 changes in 2 files from “Clarify the plan limit message”? Your edits stay."
  @review_task [id: "plan-limit", title: "Clarify the plan limit message"]
  @keep_prompt "Keep all 3 changes in 2 files? Kept changes stay marked until your next commit."

  @spec conversation(:working) :: keyword()
  defp conversation(:working) do
    [
      messages: finished_steps(),
      notices: [{@long_notice, :info}],
      prompt: "Also show the reset time in the modeline.",
      turn: :working,
      queue: ["Then run the session tests and fix what fails."]
    ]
  end

  @spec turn_scene(:working | :stopping | :stopped) :: keyword()
  @long_mix_test_command "cd \"/Users/example/minga\" && mix test test/minga_agent/session/turn_execution_test.exs test/minga_agent/session/provider_retry_test.exs test/minga_agent/session/tool_approval_test.exs test/minga_agent/session/working_folder_test.exs test/minga_agent/session/queued_input_test.exs test/minga_agent/session/model_switch_test.exs test/minga_agent/session/context_usage_test.exs test/minga_agent/session/transcript_nav_test.exs"

  defp turn_scene(turn) do
    alias MingaAgent.Event.{ToolEnd, ToolStart}

    [
      notices: [{@long_notice, :info}],
      prompt: "Show the plan limit and when it resets instead of \"rate limited\".",
      draft: "Also show the reset time in the modeline.",
      open?: true,
      turn: turn,
      queue: ["Then run the session tests and fix what fails."],
      review_edits: &review_edits/1,
      turn_events: [
        %ToolStart{tool_call_id: "t1", name: "read_file", args: %{"path" => "lib/native.ex"}},
        %ToolEnd{tool_call_id: "t1", name: "read_file", outcome: :complete, result: "ok"},
        %ToolStart{tool_call_id: "t5", name: "grep", args: %{"pattern" => "429"}},
        %ToolEnd{tool_call_id: "t5", name: "grep", outcome: :complete, result: "ok"},
        %ToolStart{tool_call_id: "t2", name: "edit_file", args: %{"path" => "lib/retry.ex"}},
        %ToolEnd{tool_call_id: "t2", name: "edit_file", outcome: :complete, result: "ok"},
        %ToolStart{tool_call_id: "t4", name: "find", args: %{"pattern" => "lib/other.ex"}}
      ]
    ]
  end

  @spec model_completion_scene() :: keyword()
  defp model_completion_scene do
    [
      messages: finished_steps(),
      notices: [{@long_notice, :info}],
      draft: "Also show the reset time in the modeline.",
      open?: true,
      turn: :idle,
      native_models?: true
    ]
  end

  @spec skill_completion_scene() :: keyword()
  defp skill_completion_scene do
    [
      messages: finished_steps(),
      notices: [{@long_notice, :info}],
      draft: "Also show the reset time in the modeline.",
      open?: true,
      turn: :idle,
      native_models?: true,
      skills: [
        {"minga-elixir-review", "Review Elixir pull requests for clarity and OTP ownership."},
        {"minga-ticket-runner", "Build one Minga ticket end to end in its own worktree."},
        {"minga-ux", "Run evidence-backed UX reviews and visual verification."}
      ]
    ]
  end

  @spec finished_steps() :: [MingaAgent.Message.t()]
  defp finished_steps do
    [
      {:user, "Show the plan limit and when it resets instead of \"rate limited\"."},
      {:thinking, "Checking where 429 usage_limit_reached is handled.", true, 4_200},
      {:assistant,
       "A 429 with usage_limit_reached is its own case. I'll carry the plan, window and reset time on the error."},
      {:tool_call, tool_call("t1", "read_file", %{"path" => "lib/native.ex"}, :complete)},
      {:tool_call,
       %{
         tool_call("t2", "edit_file", %{"path" => "lib/retry.ex"}, :complete)
         | diff_counts: {1, 1}
       }},
      {:tool_call,
       %{
         tool_call("t3", "shell", %{"command" => "mix test test/retry_test.exs"}, :error)
         | failure_summary: "1 failure"
       }}
    ]
  end

  @spec tool_call(String.t(), String.t(), map(), :complete | :error) :: MingaAgent.ToolCall.t()
  defp tool_call(id, name, args, status) do
    %MingaAgent.ToolCall{
      id: id,
      name: name,
      args: args,
      status: status,
      is_error: status != :complete,
      result: tool_result(status)
    }
  end

  @spec tool_result(:complete | :error) :: String.t()
  defp tool_result(:complete), do: "ok"
  defp tool_result(:error), do: "1 failure"

  @spec background_job_scene() :: keyword()
  defp background_job_scene do
    now = ~U[2026-11-24 12:00:00Z]

    store_artifact = fn session, key_suffix, bytes ->
      %{artifact_runtime: runtime, session_id: session_id} = :sys.get_state(session)
      {:ok, store} = ArtifactStores.ensure_record(session_id, runtime)

      {:ok, spec} =
        CaptureSpec.new(
          media_type: "text/plain",
          mode: :bytes,
          owner_pid: session,
          delivery_key: {:delivery, session_id, key_suffix}
        )

      {:ok, capture} = ArtifactStore.begin(store, spec)
      {:ok, _progress} = ArtifactStore.append(store, capture, bytes)
      {:ok, %{reference: ref}} = ArtifactStore.finish(store, capture, :complete)
      ref
    end

    messages_fn = fn session ->
      passed_bytes = "0 issues found\n"

      failed_bytes =
        "1) test updates originating row\n  Assertion failed at line 151\n"

      passed_ref = store_artifact.(session, "job-1", passed_bytes)
      failed_ref = store_artifact.(session, "job-2", failed_bytes)

      passed_job =
        "job-1"
        |> JobRecord.admit(
          1,
          %{command: "mix credo --strict", cwd: "/tmp", background?: true, timeout_secs: 60},
          now
        )
        |> JobRecord.settle(
          :completed,
          0,
          %{reference: passed_ref, preview: "0 issues found"},
          now
        )
        |> JobNotice.tool_call()

      failed_job =
        "job-2"
        |> JobRecord.admit(
          1,
          %{
            command: "mix test test/minga_agent/session_job_notice_test.exs",
            cwd: "/tmp",
            background?: true,
            timeout_secs: 60
          },
          now
        )
        |> JobRecord.settle(
          :failed,
          1,
          %{
            reference: failed_ref,
            preview: "1) test updates originating row\n  Assertion failed at line 151"
          },
          now
        )
        |> JobNotice.tool_call()

      [
        {:user, "Run the session tests and credo checks in the background."},
        {:assistant,
         "Both background jobs are running; I'll pick up their results when they finish."},
        {:tool_call, passed_job},
        {:tool_call, failed_job},
        {:assistant, "Credo passed, and the session job notice test failed with exit 1."}
      ]
    end

    [
      messages: messages_fn,
      open?: true,
      turn: :idle
    ]
  end

  @spec session_details_open?(Model.t()) :: boolean()
  defp session_details_open?(%Model{ui: %{popover_cards: cards}}) do
    Enum.any?(cards, fn card ->
      card.surface_id == :float_popup and card.offer > 0 and card.blocks != [] and
        card.title == "Session Details"
    end)
  end

  defp session_details_open?(%Model{}), do: false

  @spec conversation?(Model.t(), :working | :stopping | :stopped) :: boolean()
  # Routing into an idle or not-yet-connected composer also reaches this scene.
  # Direct captures of the seeded conversation wait for its turn in Registry.drive/2.
  defp conversation?(
         %Model{ui: %{agent_chat: %{stopping?: stopping?}}, conversation: %{status: status}} =
           model,
         turn
       ) do
    base =
      Model.open?(model, :agent_chat) and not match?(%{surface: :queue}, model.focus) and
        not Model.open?(model, :subagent_peek) and not session_details_open?(model) and
        not model_change_waiting?(model)

    case turn do
      :stopped -> base and status == :stopped
      :stopping -> base and status != :stopped and stopping?
      :working -> base and status != :stopped and not stopping?
    end
  end

  defp conversation?(%Model{}, _turn), do: false

  @spec model_change_waiting?(Model.t()) :: boolean()
  defp model_change_waiting?(%Model{ui: %{agent_chat: %{pending_model_change: label}}}),
    do: is_binary(label) and label != ""

  defp model_change_waiting?(%Model{}), do: false

  @spec conversation_with_model_change?(Model.t()) :: boolean()
  defp conversation_with_model_change?(%Model{conversation: %{status: status}} = model) do
    Model.open?(model, :agent_chat) and not match?(%{surface: :queue}, model.focus) and
      status != :stopped and model_change_waiting?(model)
  end

  defp conversation_with_model_change?(%Model{}), do: false

  @spec mention_open?(Model.t()) :: boolean()
  defp mention_open?(%Model{ui: %{agent_chat: %{prompt_completion: %{type: :mention}}}}), do: true
  defp mention_open?(%Model{}), do: false

  @spec model_levels_open?(Model.t()) :: boolean()
  defp model_levels_open?(%Model{
         ui: %{
           agent_chat: %{
             prompt_completion: %{type: :slash, candidates: [%{group: "Thinking · " <> _} | _]}
           }
         }
       }),
       do: true

  defp model_levels_open?(%Model{}), do: false

  @spec model_completion_open?(Model.t()) :: boolean()
  defp model_completion_open?(%Model{
         ui: %{
           agent_chat: %{
             prompt_completion: %{type: :slash, candidates: [%{id: "model " <> _} | _]}
           }
         }
       }),
       do: true

  defp model_completion_open?(%Model{}), do: false

  @spec skill_completion_open?(Model.t()) :: boolean()
  defp skill_completion_open?(%Model{
         ui: %{
           agent_chat: %{
             prompt_completion: %{type: :slash, candidates: [%{id: "skill:" <> _} | _]}
           }
         }
       }),
       do: true

  defp skill_completion_open?(%Model{}), do: false

  @spec slash_open?(Model.t()) :: boolean()
  defp slash_open?(%Model{ui: %{agent_chat: %{prompt_completion: %{type: :slash}}}} = model) do
    not model_completion_open?(model) and not model_levels_open?(model) and
      not skill_completion_open?(model)
  end

  defp slash_open?(%Model{}), do: false

  @spec whole_window_conversation?(Model.t()) :: boolean()
  defp whole_window_conversation?(
         %Model{ui: %{split_separators: %{verticals: [], horizontals: []}}} = model
       ),
       do: Model.open?(model, :agent_chat) and not Model.open?(model, :subagent_peek)

  defp whole_window_conversation?(%Model{}), do: false

  @spec question_focused?(Model.t()) :: boolean()
  defp question_focused?(%Model{
         focus: %{surface: :agent},
         ui: %{agent_chat: %{visible?: true, pending_question: %{focused: true}}}
       }),
       do: true

  defp question_focused?(%Model{}), do: false

  @paste_trace Enum.join(
                 [
                   "12:04:11.002 [error] GenServer MingaEditor.Frontend.Manager terminating",
                   "** (MatchError) no match of right hand side value: {:error, :closed}",
                   "    (minga 0.1.0) lib/minga_editor/frontend/manager.ex:412: handle_info/2",
                   "    (stdlib 6.2) gen_server.erl:2345: :gen_server.try_handle_info/3",
                   "    (stdlib 6.2) gen_server.erl:2433: :gen_server.handle_msg/6",
                   "    (stdlib 6.2) proc_lib.erl:329: :proc_lib.init_p_do_apply/3",
                   "Last message: {:port_exit, 1}",
                   "State: %{backend: :gui, capabilities: %{semantic_ui: true}}",
                   "12:04:11.018 [warning] Reconnecting frontend after exit status 1",
                   "12:04:11.095 [info] Restoring active composer draft with 1 paste block",
                   "12:04:11.114 [info] Replayed 24 visible rows on window 65534",
                   "12:04:11.120 [info] Ready for input"
                 ],
                 "\n"
               )

  @paste_draft [
    "Compare ",
    {:image, "before.png"},
    "with this trace:",
    {:paste, @paste_trace}
  ]

  @image_draft ["Compare ", {:image, "before.png"}, "with ", {:image, "after.png"}]
  # Image 1 is removed after the others are pasted: its number is not reused.
  @renumbered_draft [
    {:image, "draft.png"},
    "The bug ",
    {:image, "bug.png"},
    "and the fix ",
    {:image, "fix.png"},
    "<Esc>0xx"
  ]

  @spec image_conversation([Minga.Test.Storyboard.Session.draft_piece()]) :: keyword()
  defp image_conversation(draft) do
    [
      messages: [
        {:user, "The settings screen crashes when I open it."},
        {:assistant, "Send me a screenshot of the crash and of how it should look."}
      ],
      open?: true,
      turn: :idle,
      images?: true,
      draft: draft
    ]
  end

  @spec image_labels(Model.t()) :: [pos_integer()]
  defp image_labels(%Model{ui: %{agent_chat: %{prompt: prompt}}}) when is_binary(prompt) do
    for [_, number] <- Regex.scan(~r/\[Image (\d+)\]/, prompt), do: String.to_integer(number)
  end

  defp image_labels(%Model{}), do: []

  @spec paste_composer?(Model.t(), :insert | :normal | :visual) :: boolean()
  defp paste_composer?(%Model{ui: %{agent_chat: %{prompt: prompt}}} = model, mode)
       when is_binary(prompt) do
    Model.open?(model, :agent_chat) and not Model.open?(model, :picker) and
      String.contains?(prompt, "\0PASTE:") and model.mode == mode
  end

  defp paste_composer?(%Model{}, _mode), do: false

  # The draft scenarios differ by mode and by what the draft holds: the two-image
  # sentence, a gap in the numbers, or the one pasted path.
  @spec image_composer?(
          Model.t(),
          :insert | :normal | :visual | :any,
          :plain | :renumbered | :pasted
        ) ::
          boolean()
  defp image_composer?(model, mode, draft) do
    labels = image_labels(model)

    # The notice after an attach ("Attached …") is part of these states; a refusal is not.
    Model.open?(model, :agent_chat) and not Model.open?(model, :picker) and labels != [] and
      not String.starts_with?(model.echo || "", "Not ") and
      (mode == :any or model.mode == mode) and
      case draft do
        :renumbered -> hd(labels) != 1
        :pasted -> labels == [1] and String.starts_with?(model.ui.agent_chat.prompt, "Why")
        :plain -> hd(labels) == 1 and length(labels) > 1
      end
  end

  @spec image_notice?(Model.t(), String.t()) :: boolean()
  defp image_notice?(%Model{echo: echo} = model, prefix) when is_binary(echo),
    do: Model.open?(model, :agent_chat) and String.starts_with?(echo, prefix)

  defp image_notice?(%Model{}, _prefix), do: false

  @spec image_sent?(Model.t()) :: boolean()
  defp image_sent?(model) do
    # Sent means both halves have landed: the message in the transcript and an empty composer.
    Model.open?(model, :agent_chat) and model.ui.agent_chat.prompt == "" and
      Enum.any?(user_messages(model), &match?({:user, _text, [_ | _]}, &1))
  end

  @spec image_queue?(Model.t()) :: boolean()
  defp image_queue?(%Model{
         ui: %{
           agent_queue: %{
             visible?: true,
             focused?: true,
             pending: [_ | _],
             removed: [_ | _],
             message_images: [{_, [_ | _]} | _]
           }
         }
       }),
       do: true

  defp image_queue?(%Model{}), do: false

  @doc "Transcript before and after the editor's published note is withdrawn."
  @spec transcript_enrichment_entries() :: [Entry.t()]
  def transcript_enrichment_entries do
    for {id, variant} <- [
          {"minga.conversation.enrichment", :published},
          {"minga.conversation.enrichment_withdrawn", :withdrawn}
        ] do
      Entry.built(id,
        start: [
          conversation: [
            messages: [
              {:user, "Can we ship this package?"},
              {:assistant, "The package is ready for review."}
            ],
            open?: true
          ],
          transcript_enrichment: variant
        ],
        reach: "",
        recognize: fn %Model{ui: %{agent_chat: chat}} ->
          chat.visible? and
            Enum.any?(
              chat.resident_messages,
              &(transcript_body(&1) == {:user, "Can we ship this package?"})
            ) and
            Enum.any?(
              chat.resident_messages,
              &(transcript_body(&1) == {:system, "Release checks passed", :info})
            ) ==
              (variant == :published)
        end
      )
    end
  end

  @spec user_messages(Model.t()) :: [tuple()]
  defp user_messages(%Model{ui: %{agent_chat: %{resident_messages: messages}}}) do
    for message <- messages,
        body = transcript_body(message),
        is_tuple(body) and elem(body, 0) == :user,
        do: body
  end

  defp user_messages(%Model{}), do: []

  @spec transcript_body(Minga.RenderModel.UI.AgentChat.message()) :: tuple()
  defp transcript_body({id, body}) when is_integer(id), do: body
  defp transcript_body({id, body, _presentation}) when is_integer(id), do: body
  defp transcript_body(body), do: body

  @spec queue_scene([String.t()], [Check.t()], keyword()) :: keyword()
  defp queue_scene(rows, checks, opts \\ []) do
    turn = if rows == [], do: :idle, else: :working
    removed? = Keyword.get(opts, :removed, false)

    conversation =
      Keyword.merge(conversation(:working),
        turn: turn,
        queue: rows,
        open?: true,
        draft: "Include a note about retries."
      )

    open = {:gui_action, {:execute_command, "agent_queued_inputs"}}

    {reach, click_reach} =
      if removed? do
        {"esc esc SPC m q j d d", [open, {:queue_row, List.last(rows)}, {:queue_hint, :remove}]}
      else
        {"esc esc SPC m q", [open]}
      end

    [
      start: [conversation: conversation],
      reach: reach,
      click_reach: click_reach,
      recognize: &queue_ready?(&1, rows, removed?),
      checks: [
        Check.new("the queue owns focus and names itself in the modeline", &queue_focus/1)
        | checks
      ]
    ]
  end

  @spec queue_ready?(Model.t(), [String.t()], boolean()) :: boolean()
  defp queue_ready?(%Model{ui: %{agent_queue: %{focused?: true, empty: empty}}}, [], _removed?),
    do: not is_nil(empty)

  defp queue_ready?(
         %Model{ui: %{agent_queue: %{focused?: true, pending: [_ | _], removed: removed}}},
         [_ | _],
         removed?
       ),
       do: match?([_ | _], removed) == removed?

  defp queue_ready?(%Model{}, _rows, _removed?), do: false

  @spec queue_focus(Model.t()) :: Model.t()
  defp queue_focus(%Model{} = model) do
    assert Model.open?(model, :agent_queue) and Model.open?(model, :agent_chat)

    assert [%{id: :mode}, %{id: :filename, text: "*minga-queue*", drop: 0} | _] =
             Model.modeline_segments(model)

    assert model.ui.status_bar.data.file.name == "*minga-queue*"
    refute model.ui.agent_chat.input_focused
    model |> assert_focus(:queue) |> assert_mode(:normal)
  end

  @spec queued_rows(Model.t()) :: Model.t()
  defp queued_rows(%Model{ui: %{agent_queue: queue}} = model) do
    assert queue.summary == "2 queued"
    assert Enum.map(queue.pending, & &1.preview) == @queue_rows
    assert [%{id: first}, %{id: second}] = queue.pending
    assert first != second and queue.selected_id == first

    # Nothing has been removed, so nothing can be put back and no paste is promised.
    assert queue.removed == [] and queue.removed_note == ""

    assert queue.hints == [
             {"s", "send now", :send_now},
             {"dd", "remove", :remove},
             {"↩", "edit", :edit},
             {"q", "close", :close}
           ]

    model
  end

  @spec removed_row(Model.t()) :: Model.t()
  defp removed_row(%Model{ui: %{agent_queue: queue}} = model) do
    [waiting, removed] = @queue_rows
    assert queue.summary == "1 queued"
    assert [%{id: selected, preview: ^waiting}] = queue.pending
    assert queue.selected_id == selected
    assert [%{preview: ^removed, attachment_count: 0}] = queue.removed
    assert queue.removed_note == "Removed, not sent. Up to eight, until you close Minga."

    assert queue.hints == [
             {"s", "send now", :send_now},
             {"dd", "remove", :remove},
             {"p", "put back after", :paste_after},
             {"P", "put back before", :paste_before},
             {"↩", "edit", :edit},
             {"q", "close", :close}
           ]

    model
  end

  @spec conversation_checks(:working | :stopping | :stopped, [{String.t(), String.t()}]) ::
          [Check.t()]
  defp conversation_checks(turn, hints) do
    [
      Check.new("the composer has the keyboard and a retained draft", fn model ->
        assert model.ui.agent_chat.prompt == "Also show the reset time in the modeline."
        assert model.ui.agent_queue.summary =~ "1 queued"
        assert model.ui.agent_chat.input_focused

        model
        |> assert_focus(:agent)
        |> assert_mode(if(turn == :stopped, do: :normal, else: :insert))
      end),
      Check.new("the action names this exact live or stopped request", fn model ->
        chat = model.ui.agent_chat

        if turn == :stopped do
          assert {record, request} = chat.continue_target
          assert is_binary(record) and is_binary(request)
          refute chat.stop_target
        else
          assert {record, request} = chat.stop_target
          assert is_binary(record) and is_binary(request)
          refute chat.continue_target
        end

        model
      end),
      Check.new("the focused conversation does not show a missing-file placeholder", fn model ->
        refute Enum.any?(Model.modeline_segments(model), &(&1.text == "[no file]"))
        model
      end),
      Check.new("messages carry their speaker: You, then Minga", fn model ->
        blocks = model.conversation.blocks
        assert Enum.take(Enum.filter(blocks, &(&1 in [:you, :minga])), 2) == [:you, :minga]
        model
      end),
      Check.new("each tool step is one sentence in a shared state", fn model ->
        steps = for {:step, state, text} <- model.conversation.blocks, do: {state, text}
        assert steps == expected_steps(turn)
        model
      end),
      Check.new("a long notice reaches the transcript whole", fn model ->
        assert {:notice, :info, @long_notice} in model.conversation.blocks
        model
      end),
      Check.new("the composer's hints name the keys that work here", fn model ->
        assert model.conversation.hints == hints
        model
      end),
      Check.new(
        if(turn == :stopped,
          do: "the modeline stays quiet when stopped and names the focused conversation",
          else: "the modeline says Minga is working"
        ),
        fn model ->
          if turn == :stopped do
            assert %{icon: nil} = Enum.find(Model.modeline_segments(model), &(&1.id == :filename))
            refute Enum.any?(Model.modeline_segments(model), &(&1.id == :minga))
            model
          else
            assert_state(model, :modeline, :working)
          end
        end
      )
    ] ++ stop_checks(turn)
  end

  @spec expected_steps(:working | :stopping | :stopped) :: [{atom(), String.t()}]
  defp expected_steps(:working) do
    [
      {:done, "Read lib/native.ex"},
      {:done, "Searched for 429"},
      {:done, "Edited lib/retry.ex"},
      {:done,
       Minga.RenderModel.UI.AgentChat.ToolStep.sentence(
         "shell",
         %{"command" => @long_mix_test_command},
         :complete
       )},
      {:working, "Finding lib/other.ex"}
    ]
  end

  defp expected_steps(:stopping) do
    [
      {:done, "Read lib/native.ex"},
      {:done, "Searched for 429"},
      {:done, "Edited lib/retry.ex"},
      {:working, "Finding lib/other.ex"}
    ]
  end

  defp expected_steps(:stopped) do
    [
      {:done, "Read 1 file and searched for 1 pattern"},
      {:done, "Edited lib/retry.ex"},
      {:stopped, "Stopped while finding lib/other.ex"}
    ]
  end

  # A deliberate stop reads as a stop: the step it interrupted is stopped, the
  # only notice is "Stopped", and no reconciliation wording or failure appears.
  @spec stop_checks(:working | :stopping | :stopped) :: [Check.t()]
  defp stop_checks(turn) when turn in [:working, :stopping], do: []

  defp stop_checks(:stopped) do
    [
      Check.new("Stop leaves one plain notice and nothing red", fn model ->
        notices = for {:notice, level, text} <- model.conversation.blocks, do: {level, text}
        assert {:info, "Stopped"} in notices
        refute Enum.any?(notices, fn {level, _text} -> level == :error end)

        refute Enum.any?(notices, fn {_level, text} ->
                 text =~ ~r/reconcil|indeterminate|admitted|unadmitted/i
               end)

        model
      end)
    ]
  end

  # Oldest first: a done task, a failed test run, a rate-limited task and a stopped task.
  @waiting_goal "Refactor the picker sources so every source owns its own fetch"
  @settled_tasks [
    {"Update the agent docs for the Spine", :done},
    {"Run the session test suite", :failed},
    {@waiting_goal, :waiting},
    {"Rename the queue buffer", :stopped}
  ]

  @sessions_click [
    {:gui_action, {:execute_command, "which_key_open"}},
    {:gui_action, {:which_key_press, "SPC", ?a, 0}},
    {:gui_action, {:which_key_press, "SPC a", ?a, 0}}
  ]

  # Preview and Open need a conversation attached to the selected failed task.
  @sidebar_tasks Enum.map(@settled_tasks, fn
                   {title, :failed} -> {title, :failed_output}
                   task -> task
                 end)

  @new_task_start [tasks: @settled_tasks, new_task?: true]
  @new_task_reach "1 v l l SPC a t f i x"

  # The settled tasks, non-approval needs-you tasks (question, save-wait), and one fanned out into subagents.
  @asking_tasks @settled_tasks ++
                  [
                    {"Clarify session scope rule", :question},
                    {"Keep ledger save guardrails", :waiting_for_save},
                    {"Show the plan limit instead of \"rate limited\"",
                     {:working,
                      subagents: ["Fact-check the reset times", "Read the usage-limit fixtures"]}},
                    {"Add tests for the usage-limit classifier", :needs_you}
                  ]

  @activity_goal "Clarify the retry classifier and keep the reset time visible in the modeline"
  @activity_conversation [tasks_approval?: true, prompt: @activity_goal]

  @doc "Every `minga` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    remote_entries() ++ paste_entries() ++ image_entries() ++ other_entries()
  end

  defp remote_entries do
    sessions =
      for {phase, text} <- [
            pending: "checking…",
            ready: "no active sessions",
            unavailable: "unavailable",
            stale: "last known sessions"
          ] do
        message = "studio: " <> text

        Entry.built("minga.remote_sessions.#{phase}",
          start: [tasks: @sidebar_tasks, remote_scene: {:sessions, phase}],
          reach: "1 SPC a l",
          click_reach: [{:gui_action, {:empty_state_activate, "recent-1"}} | @sessions_click],
          recognize: fn model ->
            match?(%{banner: %{message: ^message}}, Model.sessions_sidebar(model))
          end,
          checks: [
            Check.new(
              "Sessions keeps the local work visible and identifies the remote result",
              fn model ->
                sidebar = Model.sessions_sidebar(model)
                assert sidebar.focused?
                assert sidebar.banner.message == message
                assert Enum.any?(sidebar.rows, &(&1.title == @waiting_goal))

                remote = Enum.find(sidebar.rows, &(&1.title == "Review search indexing"))

                if phase == :stale do
                  assert %{glyph: :agent_session, subtitle: "on studio", meta: "Last known"} =
                           remote
                else
                  assert is_nil(remote)
                end

                model
              end
            )
          ]
        )
      end

    files =
      for {phase, empty} <- [
            pending: "Checking studio…",
            ready: "No files on studio",
            unavailable: "studio is unavailable",
            stale: nil
          ] do
        Entry.built("minga.remote_files.#{phase}",
          start: [remote_scene: {:files, phase}],
          reach: "1 SPC f o",
          recognize: fn model ->
            model.picker_title == "Remote files" and Model.picker_empty_title(model) == empty
          end,
          checks: [
            Check.new(
              "Remote files distinguishes last known paths from a completed empty search",
              fn model ->
                assert model.picker_title == "Remote files"

                if phase == :stale do
                  assert [
                           %{status: "Last known", status_tone: :neutral},
                           %{status: "Last known", status_tone: :neutral}
                         ] = model.ui.picker.items
                else
                  assert Model.picker_empty_title(model) == empty
                end

                model
              end
            )
          ]
        )
      end

    hosts =
      for {phase, status, subtitle} <- [
            {:pending, :loading, "Reading remote hosts"},
            {:unavailable, :error, ""},
            {:refreshing, :working, "Refreshing · Last known hosts"},
            {:stale, :error, "Unavailable · Last known hosts"}
          ] do
        retained? = phase in [:refreshing, :stale]

        Entry.built("minga.hosts.#{phase}",
          start: [remote_hosts: {:hosts, phase}],
          reach: if(retained?, do: "1 SPC a h R", else: "1 SPC a h"),
          recognize:
            &match?(
              %{title: "Remote Hosts", status: ^status, subtitle: ^subtitle},
              Model.snapshot_drawer(&1)
            ),
          checks: [
            Check.new("The registry state is explicit and old rows cannot connect", fn model ->
              drawer = Model.snapshot_drawer(model)
              assert drawer.focused?
              assert drawer.subtitle == subtitle

              if retained? do
                assert [%{title: "studio", actions: []}] = drawer.rows
              else
                assert drawer.rows == []
              end

              if phase == :unavailable,
                do: assert(drawer.empty.title == "Cannot list remote hosts")

              model
            end)
          ]
        )
      end

    sessions ++ files ++ hosts
  end

  @spec mention_states_composer?(Model.t()) :: boolean()
  defp mention_states_composer?(%Model{ui: %{agent_chat: %{prompt: prompt}}} = model)
       when is_binary(prompt) do
    Model.open?(model, :agent_chat) and not Model.open?(model, :picker) and
      String.contains?(prompt, "@lib/minga/buffer/author.ex") and
      String.contains?(prompt, "`foo @lib/minga/author.ex bar`")
  end

  defp mention_states_composer?(%Model{}), do: false

  # Collapsed paste drafts can sit alongside an image marker, so recognize them before image_entries/0.
  @spec paste_entries() :: [Entry.t()]
  defp paste_entries do
    [
      Entry.built("minga.composer.mention.states",
        start: [
          conversation: image_conversation([]),
          file_picker_inventory: ["lib/minga/buffer/author.ex"]
        ],
        reach:
          "Compare SPC @lib/minga/buffer/author.ex SPC with SPC @lib/minga/author.ex SPC and SPC `foo SPC @lib/minga/author.ex SPC bar`",
        recognize: &mention_states_composer?/1,
        checks: [
          Check.new(
            "locked file pill expands to @path, unresolved path reports not found, and backtick code stays literal",
            fn model ->
              assert model.ui.agent_chat.prompt ==
                       "Compare @lib/minga/buffer/author.ex with @lib/minga/author.ex and `foo @lib/minga/author.ex bar`"

              assert {"@lib/minga/author.ex", "not in catalog, checked on send"} in model.ui.agent_chat.composer_hints,
                     "got hints=#{inspect(model.ui.agent_chat.composer_hints)} completion=#{inspect(model.ui.agent_chat.prompt_completion)}"

              assert_mode(model, :insert)
            end
          )
        ]
      ),
      Entry.built("minga.composer.paste.draft",
        start: [
          conversation:
            Keyword.merge(image_conversation(@paste_draft),
              messages: [],
              prompt: "The settings screen crashes when I open it.",
              reply: "Send me a screenshot of the crash and of how it should look.",
              send_from_composer?: true,
              turn: :completed
            )
        ],
        reach: "↑ ↑ ↓",
        recognize: &paste_composer?(&1, :insert),
        checks: [
          Check.new(
            "returning from history restores the collapsed paste beside the image marker",
            fn model ->
              assert model.ui.agent_chat.prompt ==
                       "Compare [Image 1] with this trace:\n\0PASTE:0"

              assert_mode(model, :insert)
            end
          )
        ]
      ),
      Entry.built("minga.composer.paste.cursor",
        start: [conversation: image_conversation(@paste_draft)],
        reach: "esc",
        recognize: &paste_composer?(&1, :normal),
        checks: [
          Check.new("Normal-mode cursor sits on the collapsed paste line", fn model ->
            assert model.ui.agent_chat.prompt_cursor_line == 1
            assert_mode(model, :normal)
          end)
        ]
      ),
      Entry.built("minga.composer.paste.visual",
        start: [conversation: image_conversation(@paste_draft)],
        reach: "esc v k",
        recognize: &paste_composer?(&1, :visual),
        checks: [
          Check.new(
            "Visual selection spans from line 0 across both the image marker and collapsed paste",
            fn model ->
              assert model.ui.agent_chat.prompt_cursor_line == 0
              assert_mode(model, :visual)
            end
          )
        ]
      )
    ]
  end

  # Image markers come first: their frames are also open conversations, and a frame
  # classifies as the first scenario that recognizes it.
  @spec image_entries() :: [Entry.t()]
  defp image_entries do
    [
      Entry.built("minga.composer.image.draft",
        start: [conversation: image_conversation(@image_draft)],
        reach: "",
        recognize: &image_composer?(&1, :insert, :plain),
        checks: [
          Check.new("each image shows as its number where it was pasted", fn model ->
            assert model.ui.agent_chat.prompt ==
                     "Compare [Image 1] with [Image 2] "

            assert_mode(model, :insert)
          end)
        ]
      ),
      Entry.built("minga.composer.image.cursor",
        start: [conversation: image_conversation(@image_draft)],
        reach: "esc 0 w",
        recognize: &image_composer?(&1, :normal, :plain),
        checks: [
          Check.new("the cursor sits at the start of the marker's label", fn model ->
            # The cursor fields count the source text, where the marker is one character.
            assert model.ui.agent_chat.prompt_cursor_col == byte_size("Compare ")
            assert_mode(model, :normal)
          end)
        ]
      ),
      Entry.built("minga.composer.image.visual",
        start: [conversation: image_conversation(@image_draft)],
        reach: "esc 0 w v",
        recognize: &image_composer?(&1, :visual, :plain),
        checks: [
          Check.new("the selection starts on the marker in Visual mode", fn model ->
            assert model.ui.agent_chat.prompt_cursor_col == byte_size("Compare ")
            assert_mode(model, :visual)
          end)
        ]
      ),
      Entry.built("minga.composer.image.renumbered",
        start: [conversation: image_conversation(@renumbered_draft)],
        reach: "",
        recognize: &image_composer?(&1, :any, :renumbered),
        checks: [
          Check.new("Image 2 keeps its number and the next image is Image 3", fn model ->
            prompt = model.ui.agent_chat.prompt
            assert prompt == "The bug [Image 2] and the fix [Image 3] ", inspect(prompt)

            model
          end)
        ]
      ),
      Entry.built("minga.composer.image.paste_path",
        start: [
          conversation: image_conversation(["Why does this crash? ", {:image, "crash.png"}])
        ],
        reach: "",
        recognize: &image_composer?(&1, :insert, :pasted),
        checks: [
          Check.new("the pasted path became one marker with a trailing space", fn model ->
            assert model.ui.agent_chat.prompt == "Why does this crash? [Image 1] "
            model
          end)
        ]
      ),
      Entry.built("minga.composer.image.rejected.too_large",
        start: [
          conversation:
            image_conversation(["See ", {:image, "a.png"}, {:image, "shot.png", :too_large}])
        ],
        reach: "",
        recognize: &image_notice?(&1, "Not attached: shot.png is"),
        checks: [
          Check.new(
            "the notice names the file and both sizes, and nothing is inserted",
            fn model ->
              assert model.echo == "Not attached: shot.png is 26 MB, the limit is 25 MB"
              assert model.ui.agent_chat.prompt == "See [Image 1] "
              model
            end
          )
        ]
      ),
      Entry.built("minga.composer.image.rejected.unsupported",
        start: [
          conversation:
            image_conversation(["See ", {:image, "a.png"}, {:image, "notes.bmp", :unsupported}])
        ],
        reach: "",
        recognize: &image_notice?(&1, "Not attached: notes.bmp"),
        checks: [
          Check.new("the notice names the formats Minga can send", fn model ->
            assert model.echo == "Not attached: notes.bmp isn't a PNG, JPEG, GIF or WebP image"
            assert model.ui.agent_chat.prompt == "See [Image 1] "
            model
          end)
        ]
      ),
      Entry.built("minga.composer.image.rejected.no_vision",
        start: [
          conversation:
            Keyword.put(image_conversation(["See ", {:image, "a.png"}]), :images?, false)
        ],
        reach: "↩",
        recognize: &image_notice?(&1, "Not sent: this model doesn't accept images"),
        checks: [
          Check.new("the send is refused with the fix, and the draft stays", fn model ->
            assert model.echo ==
                     "Not sent: this model doesn't accept images (1 attached) · SPC a m to change model"

            assert model.ui.agent_chat.prompt == "See [Image 1] "
            model
          end)
        ]
      ),
      Entry.built("minga.composer.image.sent",
        start: [
          conversation: Keyword.put(image_conversation(@image_draft), :turn_after_reach, :working)
        ],
        reach: "↩",
        recognize: &image_sent?/1,
        checks: [
          Check.new(
            "the transcript shows the labels, never paths, and the composer is empty",
            fn model ->
              assert {:user, "Compare [Image 1] with [Image 2] ", [_, _]} =
                       List.last(user_messages(model))

              assert model.ui.agent_chat.prompt == ""
              model
            end
          )
        ]
      ),
      # A drag over the conversation is drawn by the macOS frontend alone, over the draft's frame.
      Entry.frontend("minga.composer.image.drag.transcript", "minga.composer.image.draft"),
      Entry.frontend("minga.composer.image.drag.composer", "minga.composer.image.draft"),
      Entry.frontend("minga.composer.image.drag.refused", "minga.composer.image.draft"),
      Entry.frontend("minga.composer.image.drag.mixed", "minga.composer.image.draft"),
      Entry.frontend("minga.composer.attach_files", "minga.composer.image.draft"),
      Entry.frontend("minga.composer.image.thumbnail", "minga.composer.image.draft"),
      Entry.frontend("minga.composer.image.preview.hover", "minga.composer.image.draft"),
      Entry.frontend("minga.composer.image.preview.keyboard", "minga.composer.image.cursor"),
      Entry.frontend("minga.conversation.image.sent", "minga.composer.image.sent"),
      Entry.built("minga.queue.image",
        start: [
          conversation:
            image_conversation(@image_draft)
            |> Keyword.put(:turn, :working)
            |> Keyword.put(:queue, ["Check the tab bar padding too."])
        ],
        reach: "↩ esc esc SPC m q d d",
        recognize: &image_queue?/1,
        checks: [
          Check.new(
            "the queued message keeps its image spans, row number, and removal note",
            fn model ->
              queue = model.ui.agent_queue
              assert queue.visible?
              assert queue.focused?
              assert [pending_row] = queue.pending
              assert pending_row.label == "1"
              assert pending_row.preview =~ "[Image 1]"
              assert pending_row.preview =~ "[Image 2]"
              assert [_removed_row] = queue.removed
              assert queue.removed_note != ""
              assert [{row_id, [img1, img2]}] = queue.message_images
              assert row_id == pending_row.id
              assert img1.label == "[Image 1]"
              assert img2.label == "[Image 2]"
              model
            end
          )
        ]
      ),
      Entry.built("minga.composer.image.attachments_list",
        start: [conversation: image_conversation(@image_draft)],
        reach: "esc SPC a x l",
        recognize: &image_attachments_list?/1,
        checks: [
          Check.new(
            "draft attachments picker lists each attached image with its number",
            fn model ->
              assert model.picker_title == "Draft attachments"
              assert_focus(model, :picker)
              labels = Enum.map(model.ui.picker.items, & &1.label)
              assert Enum.any?(labels, &(&1 =~ "Image 1" and &1 =~ "before.png"))
              assert Enum.any?(labels, &(&1 =~ "Image 2" and &1 =~ "after.png"))
            end
          )
        ]
      )
    ]
  end

  @spec other_entries() :: [Entry.t()]
  defp other_entries do
    [
      Entry.built("minga.whichkey",
        reach: "SPC a (pause)",
        # Mode pill, then the Minga row.
        click_reach: [
          {:gui_action, {:execute_command, "which_key_open"}},
          {:gui_action, {:which_key_press, "SPC", ?a, 0}}
        ],
        # Minga waits on you in the session, so the modeline carries Minga's state and the Tasks row its live
        # needs-you count while which-key is open.
        start:
          Keyword.merge(review_start(),
            minga: :needs_you,
            save_review_edits?: true,
            remote_hosts: ["studio"]
          ),
        recognize: &Edit.which_key?(&1, "SPC a"),
        explore: :which_key,
        checks: [
          Check.new("which-key is open on SPC a", &assert_which_key(&1, "SPC a")),
          Check.new(
            "the editor keeps the keyboard while which-key is open",
            &assert_focus(&1, :editor)
          ),
          Check.new("agents is shown", &assert_keys_shown(&1, ["l"])),
          Check.new("agent split, review and inspect fit on one panel", fn model ->
            model
            |> assert_keys_shown(["v", "r", "i", "W", "A"])
            |> assert_leaf("i", "Inspect subagent")
          end),
          Check.new("Context › is the only group under SPC a", fn model ->
            model
            |> assert_group("x", "Context")
            |> assert_keys_shown(["a"])
          end),
          Check.new(
            "Agents shows a live needs-you count",
            &assert_count(&1, "l", "1 needs you", :needs_you)
          ),
          Check.new(
            "entries read in the designed sections",
            &assert_sections(&1, ["Agents", "Agent", "Changes", "More"])
          ),
          Check.new(
            "the modeline says Minga needs you, in the needs-you role",
            &assert_state(&1, :modeline, :needs_you)
          )
        ]
      ),
      Entry.built("minga.session_resume",
        start: [
          rendering: :enabled,
          conversation: [
            prompt: "Audit Storyboard spacing on narrow splits",
            open?: false,
            turn: :completed,
            reply:
              "Audit summary:\n\n| Issue | Status |\n| :--- | ---: |\n#123 | **ready** with `inline code`\n"
          ]
        ],
        reach: "SPC a a o",
        click_reach:
          @sessions_click ++ [{:sessions_row, "Audit Storyboard spacing on narrow splits"}],
        recognize: &sessions_sidebar_previewing?/1,
        checks: [
          Check.new(
            "the Sessions sidebar opens beside a live read-only chat preview with formatted markdown tables",
            fn model ->
              sidebar = Model.sessions_sidebar(model)
              assert sidebar != nil
              assert sidebar.focused?
              assert sidebar.surface_id == :extension_sidebar
              assert sidebar.placement == :sidebar
              assert model.ui.agent_chat != nil
              assert model.ui.agent_chat.visible?
              assert model.ui.agent_chat.lifecycle == :conversation
              assert Enum.any?(sidebar.rows, &(&1.title =~ "Audit Storyboard spacing"))

              assert Enum.any?(model.ui.agent_chat.resident_messages, fn
                       {_id, {:assistant_markdown, blocks}} ->
                         Enum.any?(blocks, &(&1.kind == :table))

                       {_id, {:assistant_markdown, blocks}, _pres} ->
                         Enum.any?(blocks, &(&1.kind == :table))

                       _ ->
                         false
                     end)

              model
            end
          )
        ]
      ),
      Entry.built("minga.sessions_sidebar",
        start: [tasks: @sidebar_tasks],
        reach: "1 SPC a l",
        click_reach: [{:gui_action, {:empty_state_activate, "recent-1"}} | @sessions_click],
        recognize: &sessions_sidebar_list?/1,
        checks: [
          Check.new("the Sessions sidebar is open, focused, and uses StructuredList", fn model ->
            sidebar = Model.sessions_sidebar(model)
            assert sidebar != nil
            assert sidebar.focused?
            assert sidebar.surface_id == :extension_sidebar
            assert sidebar.placement == :sidebar
            assert sidebar.subtitle == "· Sessions"
            today_idx = Enum.find_index(sidebar.rows, &(&1.title == "Today"))
            wait_idx = Enum.find_index(sidebar.rows, &(&1.title == @waiting_goal))
            assert wait_idx != nil and (today_idx == nil or wait_idx < today_idx)
            wait_row = Enum.at(sidebar.rows, wait_idx)
            assert wait_row.glyph == :waiting
            assert wait_row.tone == :muted
            assert wait_row.subtitle =~ "Waiting · retry in "
            model
          end)
        ]
      ),
      Entry.built("minga.sessions_sidebar_needs_you",
        start: [tasks: Enum.drop(@asking_tasks, -1), conversation: @activity_conversation],
        reach: "SPC a l",
        recognize: &sessions_sidebar_needs_you?/1,
        checks: [
          Check.new(
            "the selected Needs you row expands its command and BEAM-authored approval actions, while question, save-wait, and waiting rows show honest reasons",
            fn model ->
              sidebar = Model.sessions_sidebar(model)
              assert sidebar != nil and sidebar.focused?
              selected = Enum.find(sidebar.rows, &(&1.id == sidebar.selected_id))
              assert selected != nil
              assert selected.glyph == :waiting
              assert selected.tone == :warning
              assert selected.badge != ""

              assert Enum.map(selected.actions, &{&1.label, &1.key, &1.tone}) == [
                       {"Allow once", "y", :success},
                       {"Always", "a", :none},
                       {"This turn", "t", :none},
                       {"Diff", "=", :none},
                       {"Deny", "n", :error}
                     ]

              question_row = Enum.find(sidebar.rows, &(&1.title == "Clarify session scope rule"))
              assert question_row != nil
              assert question_row.glyph == :waiting
              assert question_row.tone == :warning
              assert question_row.subtitle =~ "Should the countdown stay visible"
              assert question_row.actions == []

              save_row = Enum.find(sidebar.rows, &(&1.title == "Keep ledger save guardrails"))
              assert save_row != nil
              assert save_row.glyph == :waiting
              assert save_row.tone == :warning
              assert save_row.subtitle =~ "Waiting for you to save lib/ledger.ex"
              assert save_row.actions == []

              wait_row = Enum.find(sidebar.rows, &(&1.title == @waiting_goal))
              assert wait_row != nil
              assert wait_row.glyph == :waiting
              assert wait_row.tone == :muted
              assert wait_row.subtitle =~ "Waiting · retry in "

              model
            end
          ),
          Check.new(
            "the modeline shows 3 agents need you in the needs-you role",
            fn model ->
              seg = Enum.find(Model.modeline_segments(model), &(&1.state == :needs_you))
              assert seg != nil
              assert seg.label == "3 agents need you"
              model
            end
          )
        ]
      ),
      Entry.built("minga.sessions_sidebar_no_project",
        start: [place: :outside, restored: true, home_fixture: :outside],
        reach: "SPC a l",
        click_reach: @sessions_click,
        recognize: &sessions_sidebar_no_project?/1,
        checks: [
          Check.new("no active project renders Sessions without a fake project name", fn model ->
            sidebar = Model.sessions_sidebar(model)
            assert sidebar != nil
            assert sidebar.focused?
            assert sidebar.title == "Sessions"
            assert sidebar.subtitle == ""
            model
          end)
        ]
      ),
      Entry.built("minga.sessions_sidebar_all_projects",
        start: [tasks: @settled_tasks],
        reach: "1 SPC a l F",
        recognize: &sessions_sidebar_all_projects?/1,
        checks: [
          Check.new(
            "All projects mode shows the All projects title and active toggle",
            fn model ->
              sidebar = Model.sessions_sidebar(model)
              assert sidebar != nil and sidebar.focused?
              assert sidebar.title == "All projects"

              assert Enum.any?(sidebar.controls, fn c ->
                       c.action_id == "toggle_projects" and
                         Bitwise.band(
                           c.flags,
                           Minga.RenderModel.UI.StructuredList.control_active()
                         ) !=
                           0
                     end)

              model
            end
          )
        ]
      ),
      Entry.built("minga.task.new.context",
        start: @new_task_start,
        reach: @new_task_reach <> " @",
        recognize: &new_task_context?/1,
        checks: [
          Check.new("the chooser has the captured selection and context actions", fn model ->
            assert Enum.map(model.ui.picker.items, & &1.label) == [
                     "Selection snapshot: project_search.ex",
                     "Attach project file…",
                     "Attach current buffer",
                     "Attach current diagnostics"
                   ]

            assert_focus(model, :picker)
          end)
        ]
      ),
      Entry.built("minga.task.new",
        start: @new_task_start,
        reach: @new_task_reach,
        recognize: &new_task_with_context?/1,
        checks: [
          Check.new(
            "the prompt says New background agent ›",
            &assert(&1.minibuffer_prompt =~ "New background agent ›")
          ),
          Check.new("the captured selection is one chip with its exact text", fn model ->
            assert model.ui.minibuffer.context == ~s(@project_search.ex selection "nor")

            assert Enum.map(model.ui.minibuffer.candidates, & &1.id) == [
                     "Start",
                     "Cancel",
                     "Context"
                   ]

            model
          end),
          Check.new("the goal owns the keyboard and the modeline", &assert_new_task_focus/1)
        ]
      ),
      Entry.built("minga.task.new.empty",
        start: @new_task_start,
        reach: "1 SPC a t f i x",
        recognize: &new_task_without_context?/1,
        checks: [
          Check.new("the goal says no context is attached", fn model ->
            assert model.ui.minibuffer.context == "No context attached"
            assert model.ui.minibuffer.input == "fix"

            assert Enum.map(model.ui.minibuffer.candidates, & &1.id) == [
                     "Start",
                     "Cancel",
                     "Context"
                   ]

            model
          end),
          Check.new("the goal owns the keyboard and the modeline", &assert_new_task_focus/1)
        ]
      ),
      Entry.built("minga.question",
        start: [rendering: :enabled, conversation: QuestionProvider.conversation(:single)],
        reach: "esc esc",
        click_reach: [
          {:gui_action, {:execute_command, "agent_tasks"}},
          {:sessions_row, MingaAgent.SessionMetadata.default_title(QuestionProvider.prompt())}
        ],
        recognize: &question_focused?/1,
        checks: [
          Check.new("the question, not the composer or a picker, owns the keys", fn model ->
            refute model.ui.agent_chat.input_focused
            refute Model.open?(model, :picker)
            model |> assert_focus(:agent) |> assert_mode(:normal)
          end),
          Check.new("the full question and every option description reach the card", fn model ->
            card = model.ui.agent_chat.pending_question
            [question] = QuestionProvider.questions(:single)
            assert card.prompt == question["prompt"]

            expected =
              for index <- [1, 0, 2],
                  option = Enum.at(question["options"], index),
                  do: {option["label"], option["description"]}

            assert Enum.map(card.options, &{&1.label, &1.description}) == expected

            model
          end),
          Check.new(
            "the recommended answer is first and highlighted, not yet answered",
            fn model ->
              card = model.ui.agent_chat.pending_question
              assert card.step == 0
              assert card.steps == [{"Reset time", false}]
              assert card.highlight == 0

              assert Enum.map(card.options, &{&1.recommended, &1.checked}) ==
                       [{true, false}, {false, false}, {false, false}]

              assert card.typed == "" and not card.editing
              model
            end
          ),
          Check.new("the modeline says Needs you", &assert_state(&1, :modeline, :needs_you))
        ]
      ),
      Entry.built("minga.hosts.list",
        start: [remote_hosts: ["studio", "build", "notebook"]],
        reach: "1 SPC a h",
        recognize: &match?(%{title: "Remote Hosts", status: :ready}, Model.snapshot_drawer(&1)),
        checks: [
          Check.new("each destination offers Connect, not a live connection", fn model ->
            drawer = Model.snapshot_drawer(model)
            assert drawer.focused?
            assert Enum.map(drawer.rows, & &1.title) == ["build", "notebook", "studio"]
            assert [%{key: "j/k"}, %{key: "c", label: "Connect"}] = drawer.hints

            for row <- drawer.rows do
              assert row.subtitle == "minga@#{row.title}.example"
              assert row.meta == "Offline"
              assert [%{key: "c", label: "Connect"}] = row.actions
            end
          end)
        ]
      ),
      Entry.built("minga.hosts.empty",
        start: [remote_hosts: []],
        reach: "1 SPC a h",
        recognize: &match?(%{title: "Remote Hosts", status: :empty}, Model.snapshot_drawer(&1)),
        checks: [
          Check.new("setup guidance and retry are visible", fn model ->
            drawer = Model.snapshot_drawer(model)
            assert drawer.subtitle == "0 hosts"
            assert drawer.empty.why =~ "minga remote setup"
            assert drawer.empty.selected == 0
            assert [%{key: "r", label: "Retry"}] = drawer.empty.actions
          end)
        ]
      ),
      Entry.built("minga.conversation.disconnected",
        start: [restored: :remote, remote_hosts: ["studio"]],
        reach: "",
        recognize: &match?(%{lifecycle: {:disconnected, _, _}}, &1.ui.agent_chat),
        checks: [
          Check.new("only the saved endpoint and session are offered", fn model ->
            assert %{lifecycle: {:disconnected, detail, "Connect"}, prompt_visible_rows: 0} =
                     model.ui.agent_chat

            assert detail =~ "minga@studio.example"
            assert detail =~ "plan-limit"
          end)
        ]
      ),
      Entry.pending("minga.hosts.remote_tasks", 5329, "tasks routed to a remote host"),
      Entry.pending(
        "minga.notification",
        4045,
        "the background notification when Minga needs you"
      ),
      Entry.built("minga.review.buffer",
        start:
          [
            review_created:
              {"lib/ledger/workspace/usage_limit.ex", "# Plan limit\n",
               EditSource.minga(@review_task[:id], "create")},
            review_keep: [
              {@review_file, @review_task[:id], 259},
              {"lib/ledger/workspace/root.ex", @review_task[:id], 0}
            ]
          ] ++
            review_start(),
        reach: "SPC a r",
        recognize: fn model ->
          model.minibuffer_prompt == nil and is_binary(model.review_text) and
            match?(%{selected_line: line} when is_integer(line), model.ui.task_review) and
            if(tour_review?(model),
              do: inline_review_diff?(model),
              else: not inline_review_diff?(model)
            )
        end,
        checks: [
          Check.new(
            "the review presents its task title, position, and pending changes",
            &check_task_review/1
          )
        ]
      ),
      Entry.built("minga.review.keep_all.confirm",
        start: review_start(true),
        reach: "Y",
        recognize: &keep_all_prompt?/1,
        checks: [
          Check.new("Keep all can be confirmed or canceled", fn model ->
            assert model.minibuffer_prompt == @keep_prompt
            assert Enum.map(model.ui.minibuffer.candidates, & &1.id) == ["Yes", "No"]
            model
          end)
        ]
      ),
      Entry.built("minga.review.all_decided",
        start: [
          conversation: [
            prompt: @review_task[:title],
            turn: :completed,
            review_edits: &review_edits/1,
            # Minga's edits are on disk, as they always are (ADR-0012), so Reject restores the file without asking to save.
            save_review_edits?: true
          ]
        ],
        reach: "SPC a r n Y y",
        recognize: fn model ->
          not review_text_has?(model, "Unreviewed") and
            (review_text_has?(model, "Nothing left to decide.") or
               review_text_has?(model, "Passt."))
        end,
        checks: [
          Check.new("the completed task shows both decisions and says Passt. once", fn model ->
            assert review_text_has?(model, @review_task[:title])

            assert length(:binary.matches(model.review_text, "Passt.")) == 1

            assert review_text_has?(model, "1 file · +3 −3")
            assert review_text_has?(model, Path.basename(@review_file))

            assert (review_text_has?(model, "Kept 2 · Rejected 1") and
                      review_text_has?(model, "2 kept/1 rejected")) or
                     (review_text_has?(model, "Kept · 2 changes") and
                        review_text_has?(model, "Rejected · 1 change"))

            model
          end)
        ]
      ),
      Entry.built("minga.review.empty",
        start: [review_task: @review_task, rendering: :enabled],
        reach: "SPC a r",
        recognize: fn model ->
          match?(%{surface: :editor}, model.focus) and
            review_text_has?(model, "Nothing to review.")
        end,
        checks: [
          Check.new(
            "the first recovery action is selected and both commands are authored",
            fn model ->
              assert review_text_has?(model, "Nothing to review.")

              assert review_text_has?(
                       model,
                       "Minga’s changes appear here when an agent finishes or asks you to look."
                     )

              assert %{nodes: nodes, selected_line: nil} = model.ui.task_review
              assert [show, new] = Enum.filter(nodes, &(&1.kind == :empty_action))
              assert Enum.any?(show.fields, &(&1.text == "SPC a l"))
              assert Enum.any?(new.fields, &(&1.text == "SPC a t"))

              assert Enum.any?(
                       show.fields,
                       &(&1.text == " Show agents" and &1.action == {:command, :agent_tasks})
                     )

              assert Enum.any?(
                       new.fields,
                       &(&1.text == " New background agent" and
                           &1.action == {:command, :agent_new_task})
                     )

              assert %{cursor: {line, 0}} = model.window
              assert line == show.line
              assert new.line == show.line + 1

              assert Enum.any?(nodes, fn node ->
                       Enum.any?(node.fields, &(&1.action == {:command, :task_review_close}))
                     end)

              model
            end
          )
        ]
      ),
      Entry.built("minga.review.diff_inline",
        start: review_start(true),
        reach: "] h y =",
        recognize: fn model ->
          if tour_review?(model) do
            model.minibuffer_prompt == nil and is_binary(model.review_text) and
              match?(%{selected_line: line} when is_integer(line), model.ui.task_review) and
              not inline_review_diff?(model)
          else
            inline_review_diff?(model)
          end
        end,
        checks: [
          Check.new("the inline diff includes original and changed text", fn model ->
            assert review_text_has?(model, "\n   - ")
            assert review_text_has?(model, "\n   + ")
            assert review_text_has?(model, "Unreviewed · 2 changes / 2 files")
            assert review_text_has?(model, "Kept · 1 change")
            assert %{nodes: nodes} = model.ui.task_review
            diff = Enum.filter(nodes, &(&1.kind == :diff))
            assert Enum.any?(diff, fn node -> Enum.any?(node.fields, &(&1.role == :added)) end)
            assert Enum.any?(diff, fn node -> Enum.any?(node.fields, &(&1.role == :removed)) end)

            model
          end)
        ]
      ),
      Entry.built("minga.review.in_file",
        start: [
          minga: {:thinking, :in_file},
          review_edits: review_edits(),
          save_review_edits?: true
        ],
        reach: "g g ] h",
        recognize: &in_file_review?/1,
        checks: [
          Check.new("the editor owns the keyboard inside Minga's first change", fn model ->
            assert Enum.any?(Model.modeline_segments(model), fn segment ->
                     segment.id == :change and segment.text == "Minga's edit 1 of 1"
                   end)

            facts = Map.new(Model.modeline_segments(model), &{&1.id, &1})
            assert %{key: "]h", label: label} = facts.change
            assert label =~ "Inspect modeline for actions"
            refute Map.has_key?(facts, :review_keep)
            refute Map.has_key?(facts, :review_reject)

            model |> assert_focus(:editor) |> assert_mode(:normal)
          end)
        ]
      ),
      Entry.built("minga.reject_all.confirm",
        start: reject_all_start(),
        reach: "SPC a u",
        click_reach: [
          {:gui_action, {:execute_command, "which_key_open"}},
          {:gui_action, {:which_key_press, "SPC", ?a, 0}},
          {:gui_action, {:which_key_press, "SPC a", ?u, 0}}
        ],
        recognize: &reject_task_prompt?/1,
        checks: [
          Check.new("the named task and count leave your edits untouched", fn model ->
            assert model.minibuffer_prompt == @review_prompt
            model
          end),
          Check.new("both confirmation choices are present", fn model ->
            choices = Enum.map(model.ui.minibuffer.candidates, &{&1.id, &1.annotation})
            assert choices == [{"Yes", "y"}, {"No", "n / Esc"}]
            model
          end)
        ]
      ),
      Entry.built("minga.conversation.source_link",
        start: [
          conversation: [
            verified_source?: true,
            prompt: "Do not retry when the plan limit is reached.",
            turn: :completed
          ]
        ],
        reach: "SPC a v esc esc",
        # The source file is open beside the conversation; the same transcript filling the window is minga.conversation.whole_window.
        recognize: fn
          %Model{
            focus: %{surface: :agent},
            mode: :normal,
            conversation: %{blocks: blocks},
            ui: %{agent_chat: %{input_focused: false}, split_separators: %{verticals: [_ | _]}}
          } = model ->
            conversation?(model, :working) and {:source_link, "Edited", "retry.ex"} in blocks

          %Model{} ->
            false
        end,
        checks: [
          Check.new(
            "the verified edit offers its filename once, and the read does not",
            fn model ->
              assert [{:source_link, "Edited", "retry.ex"}] =
                       Enum.filter(model.conversation.blocks, &match?({:source_link, _, _}, &1))

              assert {:notice, :info, "Modified lib/retry.ex"} in model.conversation.blocks
              assert model.ui.agent_chat.session_started_at_unix_ms > 0
              assert model.ui.agent_chat.reply_review_key == "SPC a r"

              assert Enum.any?(model.ui.agent_chat.resident_messages, fn
                       {_id, body, %{timestamp: time}}
                       when elem(body, 0) == :user and is_binary(time) ->
                         true

                       _other ->
                         false
                     end)

              assert Enum.any?(model.ui.agent_chat.resident_messages, fn
                       {_id, _body, %{footer: {:changed, "1 file changed", duration}}} ->
                         duration != ""

                       _other ->
                         false
                     end)

              assert_mode(model, :normal)
            end
          )
        ]
      ),
      Entry.built("minga.conversation.edit_approval",
        start: [
          conversation: [
            verified_source?: true,
            prompt: "Do not retry when the plan limit is reached.",
            turn: :working,
            open?: true
          ]
        ],
        reach: "",
        recognize: fn model ->
          Model.open?(model, :agent_chat) and
            Enum.any?(model.ui.agent_chat.resident_messages, fn
              {_id, {:approval_tool_call, %{filename: "retry.ex"}}, %{footer: nil}} ->
                true

              {_id, {:approval_tool_call, %{filename: "retry.ex"}}} ->
                true

              _other ->
                false
            end)
        end,
        checks: [
          Check.new("the pending edit names its file and exact counts", fn model ->
            assert Enum.any?(model.ui.agent_chat.resident_messages, fn
                     {_id, {:approval_tool_call, %{filename: "retry.ex", diff_counts: {1, 1}}},
                      %{footer: nil}} ->
                       true

                     {_id, {:approval_tool_call, %{filename: "retry.ex", diff_counts: {1, 1}}}} ->
                       true

                     _other ->
                       false
                   end)

            model
          end)
        ]
      ),
      Entry.built("minga.conversation.background_job",
        start: [conversation: background_job_scene()],
        reach: "esc esc",
        recognize: fn
          %Model{
            focus: %{surface: :agent},
            mode: :normal,
            conversation: %{blocks: blocks}
          } = model ->
            not Model.open?(model, :picker) and
              {:step, :done, "Checks passed"} in blocks and
              {:step, :failed, "Tests failed · exit 1"} in blocks

          %Model{} ->
            false
        end,
        checks: [
          Check.new(
            "failed background job shows compact outcome, full command in details, View output offer, and zero tool metadata",
            fn model ->
              cards =
                for entry <- model.ui.agent_chat.resident_messages,
                    view =
                      (case entry do
                         {_id, {:tool_call, %{name: "background_job"} = v}} ->
                           v

                         {_id, {:tool_call, %{name: "background_job"} = v}, _pres} ->
                           v

                         {_id, {:styled_tool_call, %{name: "background_job"} = v, _lines}} ->
                           v

                         {_id, {:styled_tool_call, %{name: "background_job"} = v, _lines}, _pres} ->
                           v

                         _other ->
                           nil
                       end),
                    view != nil do
                  view
                end

              assert [
                       %{
                         step: "Checks passed",
                         collapsed: true,
                         retained_output_offer: <<_::128>>
                       },
                       %{
                         step: "Tests failed · exit 1",
                         summary: "",
                         collapsed: false,
                         state: :failed,
                         preview_lines: [
                           "$ mix test test/minga_agent/session_job_notice_test.exs"
                         ],
                         retained_output_offer: <<_::128>>,
                         result: failed_result
                       }
                     ] = cards

              refute String.contains?(failed_result, "fetch_output")
              refute String.contains?(failed_result, "job_output")
              assert_mode(model, :normal)
            end
          )
        ]
      ),
      Entry.built("minga.conversation.background_job.output_picker",
        start: [conversation: background_job_scene()],
        reach: "esc esc go",
        recognize: fn model ->
          Model.open?(model, :picker) and
            model.picker_title == "View output from completed step"
        end,
        checks: [
          Check.new(
            "the retained output picker lists each finished background job with its command details",
            fn model ->
              assert model.picker_title == "View output from completed step"
              assert Model.open?(model, :picker)
              model
            end
          )
        ]
      ),
      # Before minga.conversation: the same conversation with the @ popup open.
      Entry.built("minga.conversation.mention",
        start: [conversation: turn_scene(:working), project_inventory: true],
        reach: "esc A SPC @",
        recognize: &(mention_open?(&1) and conversation?(&1, :working)),
        checks: [
          Check.new(
            "a bare @ offers the open file and this conversation's files, at most eight, each saying why",
            fn model ->
              completion = model.ui.agent_chat.prompt_completion
              assert completion.type == :mention
              assert completion.candidates != []
              assert Enum.count(completion.candidates) <= 8
              assert hd(completion.candidates).tag == "open"
              assert Enum.all?(completion.candidates, &(&1.tag in ["open", "edited", "M"]))
              assert Enum.all?(completion.candidates, &(&1.name == Path.basename(&1.id)))
              model
            end
          ),
          Check.new("the popup leaves the composer as it was", fn model ->
            assert model.ui.agent_chat.prompt_visible_rows == 1
            assert model.ui.agent_chat.input_focused
            assert_mode(model, :insert)
          end)
        ]
      ),
      # Before minga.conversation: the same conversation with the slash command list open.
      Entry.built("minga.conversation.slash",
        start: [conversation: turn_scene(:working)],
        reach: "esc cc /",
        recognize: &(slash_open?(&1) and conversation?(&1, :working)),
        checks: [
          Check.new(
            "typing / lists commands by purpose, one line each, with no slash or icon to read past",
            fn model ->
              completion = model.ui.agent_chat.prompt_completion
              assert completion.type == :slash
              assert Enum.count(completion.candidates) == 8
              assert hd(completion.candidates).name == "clear"
              assert hd(completion.candidates).group == "Conversation"
              assert Enum.all?(completion.candidates, &(&1.group != "" and &1.matches == []))

              for candidate <- completion.candidates do
                refute candidate.name =~ "/"
                refute candidate.detail =~ "/"
              end

              model
            end
          ),
          Check.new(
            "the composer's border names the list's keys, Tab first among the choices",
            fn model ->
              assert model.ui.agent_chat.composer_hints == [
                       {"↑↓", "move"},
                       {"⇥", "select"},
                       {"esc", "close"}
                     ]

              assert_mode(model, :insert)
            end
          )
        ]
      ),
      Entry.built("minga.conversation.model_completion",
        start: [conversation: model_completion_scene()],
        reach: "esc cc /model SPC",
        recognize: &model_completion_open?/1,
        checks: [
          Check.new(
            "/model lists models grouped contiguously by provider with active model marked current",
            fn model ->
              completion = model.ui.agent_chat.prompt_completion
              assert completion.type == :slash
              groups = Enum.map(completion.candidates, & &1.group)

              assert groups == ["Anthropic API", "Anthropic API", "OpenAI API", "OpenAI API"],
                     "got groups=#{inspect(groups)} candidates=#{inspect(completion.candidates)}"

              [sonnet, opus, gpt4o, gpt4o_mini] = completion.candidates

              assert {sonnet.name, sonnet.tag} == {"Claude Sonnet 4.5", "current · Low ›"},
                     "sonnet was #{inspect(sonnet)}"

              assert {opus.name, opus.tag} == {"Claude Opus 4", "Low ›"},
                     "opus was #{inspect(opus)}"

              assert {gpt4o.name, gpt4o.tag} == {"GPT-4o", "Low ›"},
                     "gpt4o was #{inspect(gpt4o)}"

              assert {gpt4o_mini.name, gpt4o_mini.tag} == {"GPT-4o mini", "Off"},
                     "gpt4o_mini was #{inspect(gpt4o_mini)}"

              model
            end
          ),
          Check.new(
            "the composer border shows → thinking alongside ↑↓ move, ↩ switch, and esc close",
            fn model ->
              assert model.ui.agent_chat.composer_hints == [
                       {"↑↓", "move"},
                       {"→", "thinking"},
                       {"↩", "switch"},
                       {"esc", "close"}
                     ],
                     "got composer_hints=#{inspect(model.ui.agent_chat.composer_hints)}"

              assert_mode(model, :insert)
            end
          )
        ]
      ),
      Entry.built("minga.conversation.skill_completion",
        start: [conversation: skill_completion_scene()],
        reach: "esc cc /skill:",
        recognize: &skill_completion_open?/1,
        checks: [
          Check.new(
            "/skill: lists discovered skills under Skills with descriptions and source tags",
            fn model ->
              completion = model.ui.agent_chat.prompt_completion
              assert completion.type == :slash

              assert Enum.map(completion.candidates, & &1.name) == [
                       "minga-elixir-review",
                       "minga-ticket-runner",
                       "minga-ux"
                     ]

              assert Enum.all?(completion.candidates, &(&1.group == "Skills"))
              assert Enum.all?(completion.candidates, &(&1.tag == "project"))
              assert Enum.all?(completion.candidates, &(&1.detail != ""))

              model
            end
          ),
          Check.new(
            "the composer border names the popup keys and keeps Insert mode",
            fn model ->
              assert model.ui.agent_chat.composer_hints == [
                       {"↑↓", "move"},
                       {"⇥", "select"},
                       {"esc", "close"}
                     ]

              assert_mode(model, :insert)
            end
          )
        ]
      ),
      Entry.built("minga.conversation.model_levels",
        start: [conversation: model_completion_scene()],
        reach: "esc cc /model SPC →",
        recognize: &model_levels_open?/1,
        checks: [
          Check.new(
            "→ drills into the highlighted model's thinking levels under Thinking · Model on Provider with current marked",
            fn model ->
              completion = model.ui.agent_chat.prompt_completion
              assert completion.type == :slash

              assert Enum.all?(
                       completion.candidates,
                       &(&1.group == "Thinking · Claude Sonnet 4.5 on Anthropic API")
                     ),
                     "got level candidates=#{inspect(completion.candidates)}"

              actual = Enum.map(completion.candidates, &{&1.name, &1.tag})

              assert actual == [
                       {"Default", ""},
                       {"Off", ""},
                       {"Low", "current"},
                       {"Medium", ""},
                       {"High", ""}
                     ],
                     "got levels=#{inspect(actual)}"

              assert model.ui.agent_chat.composer_hints == [
                       {"↑↓", "move"},
                       {"←", "back"},
                       {"↩", "switch"},
                       {"esc", "close"}
                     ],
                     "got level hints=#{inspect(model.ui.agent_chat.composer_hints)}"

              assert_mode(model, :insert)
            end
          )
        ]
      ),
      Entry.built("minga.conversation.review_from_whole_window",
        start: [
          conversation: [
            whole_window?: true,
            verified_source?: true,
            prompt: "Do not retry when the plan limit is reached.",
            turn: :completed,
            open?: true
          ]
        ],
        reach: "esc esc SPC a r",
        click_reach: [:talk_review],
        recognize: fn model ->
          Model.open?(model, :agent_chat) and review_text_has?(model, "retry.ex")
        end,
        checks: [
          Check.new(
            "Review names the changed file without opening a source pane first",
            fn model ->
              assert model.ui.split_separators.verticals != []
              assert review_text_has?(model, "retry.ex")
              assert Model.open?(model, :agent_chat)
              model
            end
          )
        ]
      ),
      Entry.built("minga.conversation.provider_overloaded",
        start: [
          conversation: [
            open?: true,
            whole_window?: true,
            notices: [{"The previous request failed.", :error}],
            prompt: "Explain the layout of this page.",
            draft: @provider_overload_draft,
            turn: {:provider_failure, @provider_overload_response}
          ]
        ],
        reach: "",
        recognize: &match?(%{send_error_recovery: %{kind: :retry}}, &1.ui.agent_chat),
        checks: [
          Check.new(
            "Retry belongs to the overload row and the newer draft is visible",
            fn model ->
              chat = model.ui.agent_chat

              assert %{kind: :retry, action_label: "Retry", message_id: id, pending?: false} =
                       chat.send_error_recovery

              assert Enum.any?(chat.resident_messages, fn message ->
                       elem(message, 0) == id and
                         transcript_body(message) == {:system, @provider_overload_message, :error}
                     end)

              assert chat.prompt == @provider_overload_draft
            end
          )
        ]
      ),
      Entry.built("minga.conversation.whole_window",
        start: [agent_provider_module: Minga.Test.SessionSlowMockProvider],
        reach: "SPC a n",
        # Mode pill, then Agent › New conversation.
        click_reach: [
          {:gui_action, {:execute_command, "which_key_open"}},
          {:gui_action, {:which_key_press, "SPC", ?a, 0}},
          {:gui_action, {:which_key_press, "SPC a", ?n, 0}}
        ],
        recognize: &whole_window_conversation?/1,
        checks: [
          Check.new("the conversation fills the window, with no empty pane beside it", fn model ->
            assert model.ui.agent_chat.visible?
            assert model.ui.split_separators.verticals == []
            refute Model.open?(model, :empty_state)
            model
          end),
          Check.new("the composer has the keyboard", fn model ->
            assert model.ui.agent_chat.input_focused

            model
            |> assert_focus(:agent)
            |> assert_mode(:insert)
          end),
          Check.new("the modeline shows no missing-file placeholder", fn model ->
            refute Enum.any?(Model.modeline_segments(model), &(&1.text == "[no file]"))
            model
          end)
        ]
      ),
      Entry.built("minga.conversation",
        start: [
          conversation:
            turn_scene(:working)
            |> Keyword.update!(:turn_events, fn events ->
              alias MingaAgent.Event.{ToolEnd, ToolStart}
              {leading, [last]} = Enum.split(events, -1)

              leading ++
                [
                  %ToolStart{
                    tool_call_id: "t3",
                    name: "shell",
                    args: %{"command" => @long_mix_test_command}
                  },
                  %ToolEnd{
                    tool_call_id: "t3",
                    name: "shell",
                    outcome: :complete,
                    result: "8 tests, 0 failures"
                  },
                  last
                ]
            end)
        ],
        reach: "esc i",
        recognize: &conversation?(&1, :working),
        checks:
          conversation_checks(:working, [
            {"⌃C", "stop"},
            {"↩", "queue"},
            {"⌃X ⌃S", "send now"},
            {"⌥↩", "new line"},
            {"esc", "normal"}
          ]) ++
            [
              Check.new(
                "a shell command above the preview cap keeps its full text in summary",
                fn model ->
                  assert String.length(@long_mix_test_command) > 300

                  preview =
                    MingaAgent.ToolApproval.build_transcript_preview("shell", %{
                      "command" => @long_mix_test_command
                    })

                  assert [preview_line] = preview.lines
                  assert String.length(preview_line) == 300

                  step =
                    Minga.RenderModel.UI.AgentChat.ToolStep.sentence(
                      "shell",
                      %{"command" => @long_mix_test_command},
                      :complete
                    )

                  assert String.ends_with?(step, "…`")
                  assert String.contains?(step, "~/minga")

                  assert Minga.RenderModel.UI.AgentChat.ToolArgSummary.raw_command("shell", %{
                           "command" => @long_mix_test_command
                         }) == @long_mix_test_command

                  assert String.contains?(
                           Minga.RenderModel.UI.AgentChat.ToolArgSummary.raw_command("shell", %{
                             "command" => @long_mix_test_command
                           }),
                           "/Users/example/minga"
                         )

                  model
                end
              )
            ]
      ),
      Entry.frontend("minga.conversation.working_folder", "minga.conversation"),
      Entry.frontend("minga.conversation.working_folder.narrow", "minga.subagent.peek"),
      Entry.built("minga.conversation.stopping",
        start: [conversation: turn_scene(:stopping)],
        reach: "esc i",
        recognize: &conversation?(&1, :stopping),
        checks:
          conversation_checks(:stopping, [
            {"⌃C", "stop"},
            {"↩", "queue"},
            {"⌃X ⌃S", "send now"},
            {"⌥↩", "new line"},
            {"esc", "normal"}
          ]) ++
            [
              Check.new("in-flight stop sets stopping? and keeps stop_target", fn model ->
                chat = model.ui.agent_chat
                assert chat.stopping?
                assert {record, request} = chat.stop_target
                assert is_binary(record) and is_binary(request)
                model
              end)
            ]
      ),
      Entry.built("minga.conversation.session_details",
        start: [conversation: turn_scene(:working)],
        reach: "esc esc SPC m u",
        recognize: &session_details_open?/1,
        checks: [
          Check.new(
            "Session Details opens as a float_popup PopoverCard with routing, usage provenance, and pre-send context budget",
            fn model ->
              card =
                Enum.find(model.ui.popover_cards, fn card ->
                  card.surface_id == :float_popup and card.offer > 0 and card.blocks != []
                end)

              assert card != nil
              assert card.title == "Session Details"
              assert Enum.any?(card.actions, &(&1.action_id == "close"))

              labels = Enum.map(card.blocks, & &1.label)
              assert "Session" in labels
              assert "Turns" in labels
              assert "Route" in labels
              assert "Tokens" in labels
              assert "Cost" in labels
              assert "System instructions" in labels
              assert "Remaining headroom" in labels
              model
            end
          )
        ]
      ),
      Entry.built("minga.conversation.stopped",
        start: [conversation: turn_scene(:stopped)],
        reach: "esc",
        recognize: &conversation?(&1, :stopped),
        checks:
          conversation_checks(:stopped, [
            {"↩", "continue"},
            {"i", "insert"}
          ])
      ),
      Entry.built("minga.conversation.model_change",
        start: [
          conversation: [
            prompt: "Show the plan limit and when it resets instead of \"rate limited\".",
            open?: true,
            thinking_change: "high"
          ]
        ],
        reach: "esc i",
        recognize: &conversation_with_model_change?/1,
        checks: [
          Check.new(
            "the header keeps the model in use and names the next request's change",
            fn model ->
              chat = model.ui.agent_chat
              assert chat.status in [:thinking, :tool_executing]
              header = {chat.model_name, chat.thinking_level, chat.pending_model_change}
              expected = {"openai:Test Model", "default", "Next request: thinking high"}
              assert header == expected, "header was #{inspect(header)}"
              model
            end
          )
        ]
      ),
      Entry.built(
        "minga.queue",
        queue_scene(@queue_rows, [
          Check.new("two messages wait in order and the first is selected", &queued_rows/1)
        ])
      ),
      Entry.built(
        "minga.queue.removed",
        queue_scene(
          @queue_rows,
          [
            Check.new(
              "the removed message is struck out below and can go back beside the selection",
              &removed_row/1
            )
          ],
          removed: true
        )
      ),
      Entry.built(
        "minga.queue.empty",
        queue_scene([], [
          Check.new(
            "the empty queue renders a slim empty state with close and no Back to composer bar",
            fn model ->
              queue = model.ui.agent_queue
              assert queue.visible?
              assert queue.focused?
              assert queue.pending == []
              assert queue.removed == []
              assert queue.hints == [{"q", "close", :close}]
              assert queue.empty.title == "Nothing queued"
              assert queue.empty.actions == []
              model
            end
          )
        ])
      ),
      Entry.built("minga.subagent.peek",
        start: [conversation: @peek_conversation],
        reach: "esc esc SPC a i",
        click_reach: [{:subagent_started, "4 subagents"}],
        recognize: &Model.open?(&1, :subagent_peek),
        checks: [
          Check.new("the report stays beside its parent with the brief folded", fn model ->
            peek = model.ui.subagent_peek
            assert peek.pane.focused?
            assert model.focus.window_id == peek.pane.window_id
            assert peek.pane.index == 1
            assert length(peek.pane.siblings) == 4
            assert peek.pane.title == "Editorial and Jargon Roaster"
            assert peek.pane.state == :done

            assert peek.pane.result ==
                     "Lead with what the editor does for the reader. Replace unsupported comparisons with measured startup numbers."

            assert Enum.map(peek.pane.siblings, fn {_, title, _} -> title end) == [
                     "Editorial and Jargon Roaster",
                     "Fact-Check Auditor",
                     "Competitive Fairness Critic",
                     "Technical Change Skeptic"
                   ]

            refute peek.pane.brief_open?
            assert Model.open?(model, :agent_chat)

            assert [
                     {_, _, "Review the remote-host indicator at a narrow chat width.",
                      "Working"},
                     {_, _, "4 subagents", "Working · 1 of 4 reports in"}
                   ] = peek.steps

            model
          end)
        ]
      ),
      Entry.built("minga.hover.attribution",
        start: review_start(),
        reach: "g g ] h K",
        recognize: &attribution_hover?/1,
        checks: [
          Check.new(
            "hover names the writer, exact offered units and written extent, review state and age",
            fn model ->
              card = Model.popover_card(model, :hover)
              assert %{key: "g."} = Model.popover_action(card, "actions")
              assert %{label: "Open agent", key: "↩"} = Model.popover_action(card, "open")

              assert ["Minga · Clarify the plan limit message", status, facts, hints] =
                       hover_text(model)

              assert hints == "SPC a y keep · SPC a d reject · ]h next · . repeat"
              assert facts == "Changes 1, 2 of 2 in file · 2 lines written"
              assert status =~ "Unreviewed · just now"
              model
            end
          )
        ]
      ),
      Entry.built("minga.act_menu",
        start: act_menu_start(1),
        reach: "g g ] h g .",
        recognize: &match?(%Model{mode: :normal, ui: %{act_menu: %{query: ""}}}, &1),
        checks: [
          Check.new("Keep is safe by default, and preview has its own group", fn model ->
            assert %{
                     lead: [
                       %{id: keep, label: "Keep change", detail: "Accept replacement on 1 line"},
                       %{label: "Reject change", detail: "Remove Minga text; restore 8 bytes"}
                     ],
                     selected: keep
                   } =
                     model.ui.act_menu

            assert Enum.any?(
                     model.ui.act_menu.rows,
                     &(&1.label == "Show diff" and &1.section == "This change")
                   )

            model |> assert_focus(:act_menu) |> assert_mode(:normal)
          end)
        ]
      ),
      Entry.built("minga.act_menu.filtered",
        start: act_menu_start(1),
        reach: "g g ] h g . /op",
        recognize: &match?(%Model{ui: %{act_menu: %{query: <<_, _::binary>>}}}, &1),
        checks: [
          Check.new(
            "Filtering retains multiple matching actions and the captured change",
            fn model ->
              assert %{
                       title: "○ Minga’s change · 1 line · unreviewed",
                       lead: [],
                       rows: rows,
                       selected: action,
                       query: "op"
                     } =
                       model.ui.act_menu

              assert [
                       %{label: "Open agent", key: "o", hint: "", id: ^action},
                       %{label: "Copy file:line link"}
                     ] = rows

              assert_focus(model, :act_menu)
            end
          )
        ]
      ),
      Entry.built("minga.act_menu.selection",
        start: act_menu_start(2),
        reach: "g g ] h V j j g .",
        recognize: &match?(%Model{mode: :visual, ui: %{act_menu: %{query: ""}}}, &1),
        checks: [
          Check.new("Two separate edits are offered together without leaving Visual", fn model ->
            assert %{
                     title: "○ Selection · 3 lines · 2 whole Minga changes · 1 of your lines",
                     lead: [
                       %{
                         id: keep,
                         label: "Keep 2 changes",
                         detail: "Accept Minga text on 2 lines; leave removals"
                       },
                       %{
                         label: "Reject 2 changes",
                         detail: "Remove Minga text; restore 8 bytes; your edits stay"
                       }
                     ],
                     selected: keep
                   } = model.ui.act_menu

            assert %{selection: %{mode: :lines, size: 3}, cursor: %{line: 261}} =
                     model.ui.status_bar.data

            for label <- ["Rewrite selection", "Comment", "Format selection", "Copy selection"] do
              assert Enum.any?(
                       model.ui.act_menu.rows,
                       &(&1.label == label and &1.section == "This selection")
                     )
            end

            model |> assert_focus(:act_menu) |> assert_mode(:visual)
          end)
        ]
      )
    ]
  end

  defp sessions_sidebar_list?(%Model{} = model) do
    case Model.sessions_sidebar(model) do
      %{offer: offer, focused?: true} when offer > 0 ->
        not sessions_sidebar_previewing?(model) and
          not sessions_sidebar_needs_you?(model) and
          not sessions_sidebar_all_projects?(model) and
          not sessions_sidebar_no_project?(model)

      _ ->
        false
    end
  end

  defp sessions_sidebar_no_project?(%Model{} = model) do
    case Model.sessions_sidebar(model) do
      %{offer: offer, focused?: true, title: "Sessions", subtitle: ""} when offer > 0 -> true
      _ -> false
    end
  end

  defp sessions_sidebar_previewing?(%Model{ui: %{agent_chat: %{visible?: true}}} = model) do
    case Model.sessions_sidebar(model) do
      %{offer: offer, focused?: true} when offer > 0 -> true
      _ -> false
    end
  end

  defp sessions_sidebar_previewing?(%Model{}), do: false

  defp sessions_sidebar_needs_you?(%Model{} = model) do
    case Model.sessions_sidebar(model) do
      %{offer: offer, focused?: true, selected_id: sel, rows: rows, title: title}
      when offer > 0 and title != "All projects" ->
        Enum.any?(rows, fn row ->
          row.id == sel and row.glyph == :waiting and row.tone == :warning and
            Enum.any?(row.actions, &(&1.action_id == "approve_once"))
        end)

      _ ->
        false
    end
  end

  defp sessions_sidebar_all_projects?(%Model{} = model) do
    case Model.sessions_sidebar(model) do
      %{offer: offer, focused?: true, title: "All projects"} when offer > 0 -> true
      _ -> false
    end
  end

  @spec act_menu_start(1 | 2) :: keyword()
  defp act_menu_start(1),
    do: [
      review_edits: [act_menu_replacement()],
      review_task: @review_task,
      save_review_edits?: true
    ]

  defp act_menu_start(2) do
    [_first, middle, last] = review_edits()

    [
      review_edits: [act_menu_replacement(), put_elem(middle, 3, EditSource.user()), last],
      review_task: @review_task
    ]
  end

  @spec act_menu_replacement() ::
          {Minga.Buffer.Document.position(), non_neg_integer(), binary(), EditSource.t()}
  defp act_menu_replacement do
    Session.fixture_edit(
      @review_file,
      259,
      "line: line_num,",
      "line: 1,",
      EditSource.minga(@review_task[:id], "line")
    )
  end

  @spec review_start(boolean()) :: keyword()
  defp review_start(open? \\ false) do
    neighbor = "lib/ledger/workspace/root.ex"

    [
      review_edits: Enum.take(review_edits(), 2),
      review_neighbor:
        {neighbor,
         [
           Session.fixture_edit(
             neighbor,
             0,
             "Root",
             "RootKind",
             EditSource.minga(@review_task[:id], "root")
           )
         ]},
      review_task: [open?: open?, completed?: true] ++ @review_task
    ]
  end

  @spec reject_all_start() :: keyword()
  defp reject_all_start do
    # Reject all fences the task ID across every file, even in another editor. A rejection
    # must not stop a concurrent journey that happens to use the same example edits.
    task = "reject-#{System.unique_integer([:positive])}"
    [first, second, human] = review_edits(task)

    [
      review_edits: [first, second, put_elem(human, 3, EditSource.user())],
      review_created:
        {"lib/ledger/workspace/usage_limit.ex", "# Plan limit\n",
         EditSource.minga(task, "create")},
      save_review_edits?: true,
      review_task: [id: task, title: @review_task[:title], completed?: true]
    ]
  end

  @spec attribution_hover?(Model.t()) :: boolean()
  defp attribution_hover?(model) do
    match?(["Minga · " <> _, "Unreviewed · " <> _, "Change" <> _ | _], hover_text(model))
  end

  @spec hover_text(Model.t()) :: [String.t()]
  defp hover_text(%Model{} = model) do
    case Model.popover_card(model, :hover) do
      %{offer: offer, blocks: blocks} when offer > 0 ->
        Enum.map(blocks, &Model.popover_block_text/1)

      _ ->
        []
    end
  end

  @spec tour_review?(Model.t()) :: boolean()
  defp tour_review?(%Model{ui: %{task_review: %{nodes: nodes}}}) when is_list(nodes) do
    Enum.any?(nodes, fn
      %{kind: :summary, fields: fields} ->
        Enum.any?(fields, &String.starts_with?(&1.text, "Stop "))

      _other ->
        false
    end)
  end

  defp tour_review?(%Model{}), do: false

  @spec inline_review_diff?(Model.t()) :: boolean()
  defp inline_review_diff?(%Model{} = model) do
    case Model.popover_card(model, :hover) do
      %{offer: offer, focused?: true, blocks: blocks} when offer > 0 ->
        Enum.any?(blocks, &match?(%{kind: :code_header, label: "diff"}, &1))

      _ ->
        inline_review_diff_fallback?(model)
    end
  end

  defp inline_review_diff_fallback?(%Model{
         review_text: text,
         ui: %{task_review: %{nodes: nodes}}
       })
       when is_binary(text),
       do: Enum.any?(nodes, &(&1.kind == :diff))

  defp inline_review_diff_fallback?(%Model{}), do: false

  @spec review_text_has?(Model.t(), String.t()) :: boolean()
  defp review_text_has?(%Model{review_text: text}, expected) when is_binary(text),
    do: String.contains?(text, expected)

  defp review_text_has?(%Model{}, _expected), do: false

  @spec check_task_review(Model.t()) :: Model.t()
  defp check_task_review(model) do
    assert review_text_has?(model, "Clarify the plan limit message")
    assert review_text_has?(model, "Unreviewed · 2 changes / 2 files")
    assert review_text_has?(model, "Kept · 2 changes")
    assert review_text_has?(model, Path.basename(@review_file))
    assert review_text_has?(model, "root.ex")
    assert review_text_has?(model, "L261:")
    assert review_text_has?(model, "replaced 1 line with 1")
    assert %{selected_line: line, nodes: nodes} = model.ui.task_review
    assert is_integer(line)
    assert Enum.any?(nodes, &(&1.kind == :change and &1.line == line))
    assert review_text_has?(model, "usage_limit.ex  new · 1")
    assert review_text_has?(model, "Done just now · 3 files · +4 −3")
    assert review_text_has?(model, "2 of 4 changes kept")
    refute review_text_has?(model, "In a file:")
    segments = Model.modeline_segments(model)

    case Enum.find(segments, &(&1.id == :filename)) do
      %{text: "*minga-review*"} ->
        refute Enum.any?(segments, &(&1.id == :change))

      %{text: filename} ->
        assert filename =~ Path.basename(@review_file)

        assert %{
                 text: "Minga's edit 1 of 2",
                 target: {:task_review_selection, :task_review_next, _},
                 key: "]h"
               } =
                 Enum.find(segments, &(&1.id == :change))
    end

    model |> assert_focus(:editor) |> assert_mode(:normal)
  end

  @spec review_edits(String.t()) :: [
          {Minga.Buffer.Document.position(), non_neg_integer(), binary(), EditSource.t()}
        ]
  defp review_edits(task \\ @review_task[:id]) do
    [
      Session.fixture_edit(
        @review_file,
        259,
        "line: line_num,",
        "line: max(line_num, 1),",
        EditSource.minga(task, "line")
      ),
      Session.fixture_edit(
        @review_file,
        260,
        "col: col,",
        "col: min(col, byte_size(text)),",
        EditSource.minga(task, "col")
      ),
      Session.fixture_edit(
        @review_file,
        261,
        ~S'text: String.trim_trailing(text, "\n")',
        ~S'text: String.trim_trailing(text, "\n") |> String.trim_trailing("\r")',
        EditSource.minga(task, "text")
      )
    ]
  end

  @spec in_file_review?(Model.t()) :: boolean()
  defp in_file_review?(%Model{} = model) do
    Edit.home?(model) and
      Enum.any?(Model.modeline_segments(model), &(&1.id == :change))
  end

  @spec keep_all_prompt?(Model.t()) :: boolean()
  defp keep_all_prompt?(
         %Model{ui: %{minibuffer: %{mode: :review_confirm}}, minibuffer_prompt: prompt} = model
       )
       when is_binary(prompt) do
    Regex.match?(
      ~r/\AKeep all \d+ changes? in \d+ files?\? Kept changes stay marked until your next commit\.\z/,
      prompt
    ) and
      (review_text_has?(model, "Unreviewed") or tour_review?(model))
  end

  defp keep_all_prompt?(%Model{}), do: false

  @spec reject_task_prompt?(Model.t()) :: boolean()
  defp reject_task_prompt?(%Model{
         ui: %{minibuffer: %{mode: :review_confirm}},
         minibuffer_prompt: prompt
       })
       when is_binary(prompt) do
    # `N` in a mounted Review rejects what is still pending there.
    prompt == @review_prompt or
      Regex.match?(
        ~r/\ASave \d+ files?, then reject \d+ changes? in \d+ files? from .+\? Your edits stay\.\z/,
        prompt
      ) or
      Regex.match?(
        ~r/\AReject remaining \d+ changes? in \d+ files?\? Your edits stay\.\z/,
        prompt
      )
  end

  defp reject_task_prompt?(%Model{}), do: false

  @doc "True when the tasks drawer's list is open with a selected row in `state`."
  @spec tasks_selected?(Model.t(), atom()) :: boolean()
  def tasks_selected?(
        %Model{ui: %{tasks_drawer: %{visible?: true, view: :list} = drawer}} = model,
        state
      ) do
    not filter_prompt?(model) and not filtered_tasks?(model) and not new_task_prompt?(model) and
      selected_state?(drawer, state)
  end

  def tasks_selected?(%Model{}, _state), do: false

  @spec selected_state?(Minga.RenderModel.UI.TasksDrawer.t(), atom()) :: boolean()
  defp selected_state?(drawer, state) do
    case Minga.RenderModel.UI.TasksDrawer.selected(drawer) do
      %{state: ^state} -> true
      _other -> false
    end
  end

  @doc "True when the tasks drawer's selected task needs you because an edit waits for you to save a file."
  @spec tasks_waiting_for_save?(Model.t()) :: boolean()
  def tasks_waiting_for_save?(%Model{} = model) do
    tasks_selected?(model, :needs_you) and
      Minga.RenderModel.UI.TasksDrawer.selected(model.ui.tasks_drawer).words =~
        "Waiting for you to save"
  end

  @doc "True when the drawer lists at least one task, none needs you, and the selected one is not working."
  @spec tasks_list?(Model.t()) :: boolean()
  def tasks_list?(
        %Model{
          ui: %{tasks_drawer: %{visible?: true, view: :list, rows: [_ | _] = rows} = drawer}
        } =
          model
      ) do
    not filter_prompt?(model) and not filtered_tasks?(model) and not new_task_prompt?(model) and
      not Enum.any?(rows, &(&1.state == :needs_you)) and
      not selected_state?(drawer, :working)
  end

  def tasks_list?(%Model{}), do: false

  @doc "True when the tasks drawer is open with no tasks, showing its empty state."
  @spec tasks_empty?(Model.t()) :: boolean()
  def tasks_empty?(
        %Model{ui: %{tasks_drawer: %{visible?: true, view: :list, rows: [], empty: %{}}}} = model
      ),
      do: not filter_empty?(model) and not filter_prompt?(model) and not new_task_prompt?(model)

  def tasks_empty?(%Model{}), do: false

  @doc "True when the tasks drawer shows one task's `:diff` or `:output`."
  @spec tasks_view?(Model.t(), :diff | :output) :: boolean()
  def tasks_view?(%Model{ui: %{tasks_drawer: %{visible?: true, view: view}}} = model, view),
    do: not new_task_prompt?(model)

  def tasks_view?(%Model{}, _view), do: false

  @doc "True when the New background agent › prompt is open."
  @spec new_task_prompt?(Model.t()) :: boolean()
  def new_task_prompt?(%Model{minibuffer_prompt: prompt}) when is_binary(prompt),
    do: String.contains?(prompt, "New background agent")

  def new_task_prompt?(%Model{}), do: false

  @spec new_task_with_context?(Model.t()) :: boolean()
  defp new_task_with_context?(model),
    do: new_task_prompt?(model) and not new_task_without_context?(model)

  @spec new_task_without_context?(Model.t()) :: boolean()
  defp new_task_without_context?(
         %Model{ui: %{minibuffer: %{context: "No context attached"}}} = model
       ),
       do: new_task_prompt?(model)

  defp new_task_without_context?(%Model{}), do: false

  # The prompt has the keyboard; the modeline names it rather than the covered source.
  @spec assert_new_task_focus(Model.t()) :: Model.t()
  defp assert_new_task_focus(model) do
    assert_focus(model, :prompt)
    assert %{mode: :insert, file: %{name: "New background agent"}} = model.ui.status_bar.data
    refute Enum.any?(Model.modeline_segments(model), &(&1.id == :filetype))
    model
  end

  @spec image_attachments_list?(Model.t()) :: boolean()
  defp image_attachments_list?(
         %Model{
           picker_title: "Draft attachments",
           focus: %{surface: :picker}
         } = model
       ),
       do: Model.open?(model, :agent_chat)

  defp image_attachments_list?(%Model{}), do: false

  @spec new_task_context?(Model.t()) :: boolean()
  defp new_task_context?(
         %Model{
           picker_title: "Draft attachments",
           focus: %{surface: :picker}
         } = model
       ),
       do: not Model.open?(model, :agent_chat)

  defp new_task_context?(%Model{}), do: false

  @spec filter_prompt?(Model.t()) :: boolean()
  defp filter_prompt?(%Model{minibuffer_prompt: prompt}) when is_binary(prompt),
    do: String.starts_with?(prompt, "Filter agents")

  defp filter_prompt?(_model), do: false

  @spec filtered_tasks?(Model.t()) :: boolean()
  defp filtered_tasks?(
         %Model{
           ui: %{
             tasks_drawer: %{visible?: true, view: :list, note: "Filter: " <> _, rows: [_ | _]}
           }
         } = model
       ),
       do: not filter_prompt?(model) and not new_task_prompt?(model)

  defp filtered_tasks?(_model), do: false

  @spec filter_empty?(Model.t()) :: boolean()
  defp filter_empty?(
         %Model{
           ui: %{tasks_drawer: %{visible?: true, view: :list, note: "Filter: " <> _, rows: []}}
         } = model
       ),
       do: not filter_prompt?(model) and not new_task_prompt?(model)

  defp filter_empty?(_model), do: false
end
