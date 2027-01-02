defmodule MingaEditor.UI.Picker.AgentBranchTurnSourceTest do
  use Minga.Test.SessionCase, async: true

  alias MingaAgent.Branch
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget, Outcome}
  alias MingaAgent.Session.Transcript.Entry
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.PickerUI
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Windows}
  alias MingaEditor.UI.Picker.{AgentBranchTurnSource, BranchSummarySource}
  alias MingaEditor.Window
  alias ReqLLM.Context

  setup do
    options = start_supervised!({Minga.Config.Options, name: nil})
    %{options: options}
  end

  test "bare /branch opens the turn picker with turn numbers, snippets, timestamps, and history-only notice" do
    t1 = ~U[2026-12-20 16:12:00Z]
    t2 = ~U[2026-12-20 16:18:00Z]

    entries = [
      entry(1, 0, {:user, "First   prompt\nwith extra whitespace"}, t1),
      entry(2, 1, {:assistant, "Done first"}, t1),
      entry(3, 2, {:user, "Queued while busy", [], :sent_now}, t1),
      entry(4, 3, {:tool_call, %{name: "read_file", result: "ok"}}, t1),
      entry(5, 4, {:user, "Second prompt"}, t2),
      entry(6, 5, {:assistant, "Done second"}, nil)
    ]

    state = editor_with_entries("sess-branch-list", self(), entries)

    assert {:ok, opened} = SlashCommand.execute(state, "/branch")

    assert {:picker, %{picker_ui: picker_ui}} = opened.shell_runtime.state.modal
    assert picker_ui.source == AgentBranchTurnSource
    assert picker_ui.picker.title == "Branch at turn"
    assert AgentBranchTurnSource.placeholder() == "Filter turns…"
    assert [notice] = picker_ui.picker.group_notices
    assert notice.status == "History only"
    assert notice.status_tone == :warn
    assert notice.message =~ "Rewinds conversation history only"
    assert notice.message =~ "SPC a r"
    assert notice.message =~ "SPC a u"

    items = picker_ui.picker.items
    assert [first, second] = items
    assert first.label == "Turn 1"
    assert first.description == "First prompt with extra whitespace"
    assert is_binary(first.annotation) and first.annotation != ""
    assert first.meta.entry_index == 0
    assert first.meta.turn_number == 1

    assert second.label == "Turn 2"
    assert second.description == "Second prompt"
    assert second.meta.entry_index == 4
    assert second.meta.turn_number == 2
  end

  test "empty conversation publishes notice instead of opening picker" do
    state = editor_with_entries("sess-empty", self(), [])

    assert {:ok, unchanged} = SlashCommand.execute(state, "/branch")
    assert unchanged.shell_runtime.state.modal == :none
    assert unchanged.shell_runtime.state.notice.message =~ "No user turns"
  end

  test "multi-turn selection resolves to the exact 0-based active transcript index and warns history-only",
       ctx do
    session = start_session(ctx)
    run_turn(session, "Turn one prompt", "Reply one", tool: {"call-1", "read_file"})
    run_turn(session, "Turn two prompt", "Reply two")
    run_turn(session, "Turn three prompt", "Reply three")

    entries = session_entries(session)

    expected_turn_two_index =
      Enum.find_index(entries, &match?(%Entry{message: {:user, "Turn two prompt"}}, &1))

    expected_turn_two_boundary =
      Enum.find_index(entries, &match?(%Entry{message: {:assistant, "Reply two"}}, &1))

    assert expected_turn_two_index > 1
    assert expected_turn_two_boundary > expected_turn_two_index

    state = editor_with_entries("sess-live", session, entries)
    assert {:ok, opened} = SlashCommand.execute(state, "/branch")
    assert {:picker, %{picker_ui: %{picker: %{items: items}}}} = opened.shell_runtime.state.modal

    turn_two_item = Enum.find(items, &(&1.label == "Turn 2"))
    assert turn_two_item.meta.entry_index == expected_turn_two_index

    # Selecting Turn 2 when later turns exist opens BranchSummarySource for Turn 2's completed boundary index.
    offered = PickerUI.close(opened)
    offered = AgentBranchTurnSource.on_select(turn_two_item, offered)

    assert {:picker, %{picker_ui: %{source: BranchSummarySource, context: summary_ctx}}} =
             offered.shell_runtime.state.modal

    assert summary_ctx.target == {:turn, expected_turn_two_boundary}

    # Immediate branch on the last entry includes the history-only notice in Session's branch notice.
    last_index = length(entries) - 1
    assert {:ok, reply} = Session.branch_at(session, last_index)
    assert reply =~ "Branched at turn #{last_index}."
    assert reply =~ Branch.history_only_notice()
    assert reply =~ "SPC a r"
    assert reply =~ "SPC a u"

    # Reopening and branching to Turn 2 via AgentBranchTurnSource resolves cleanly and drops Turn 3.
    fresh_entries = session_entries(session)
    fresh_state = editor_with_entries("sess-live-2", session, fresh_entries)

    turn_two_fresh =
      Enum.find(fresh_entries, &match?(%Entry{message: {:user, "Turn two prompt"}}, &1))

    assert {:ok, offered_again} =
             SlashCommand.offer_turn_branch(
               fresh_state,
               turn_two_fresh.ordinal,
               turn_two_fresh.id
             )

    assert {:picker, %{picker_ui: %{source: BranchSummarySource, context: %{target: target}}}} =
             offered_again.shell_runtime.state.modal

    assert {:ok, branch_reply} = Session.branch_at(session, elem(target, 1))
    assert branch_reply =~ Branch.history_only_notice()
    refute Enum.any?(Session.messages(session), &match?({:user, "Turn three prompt"}, &1))
    assert Enum.any?(Session.messages(session), &match?({:assistant, "Reply two"}, &1))
  end

  test "stale conversation guard rejects selection after transcript or session changes" do
    t1 = ~U[2026-12-20 16:12:00Z]
    entries = [entry(1, 0, {:user, "Original"}, t1), entry(2, 1, {:assistant, "Answer"}, t1)]
    state = editor_with_entries("sess-stale", self(), entries)

    assert {:ok, opened} = SlashCommand.execute(state, "/branch")
    assert {:picker, %{picker_ui: %{picker: %{items: [item]}}}} = opened.shell_runtime.state.modal

    # Simulate a new message arriving while the picker was open.
    changed_entries = Enum.concat(entries, [entry(3, 2, {:user, "Follow-up"}, t1)])
    changed_state = editor_with_entries("sess-stale", self(), changed_entries)

    rejected = AgentBranchTurnSource.on_select(item, changed_state)

    assert Enum.any?(
             rejected.feedback.notifications.items,
             &(&1.message =~ "This conversation changed. Reopen /branch to pick a turn.")
           )

    assert rejected.shell_runtime.state.modal == :none

    # Switching to a different conversation dismisses the picker when dismiss_if_stale/1 runs.
    other_state = editor_with_entries("sess-other", self(), entries)

    other_with_modal =
      MingaEditor.Shell.Traditional.ModalWorkflow.open(
        other_state,
        opened.shell_runtime.state.modal
      )

    assert AgentBranchTurnSource.dismiss_if_stale(other_with_modal).shell_runtime.state.modal ==
             :none
  end

  test "cancelling with Esc closes the picker and preserves the composer draft" do
    t1 = ~U[2026-12-20 16:12:00Z]
    entries = [entry(1, 0, {:user, "First"}, t1)]
    state = editor_with_entries("sess-cancel", self(), entries)

    state = update_in(state.workspace.agent_ui, &PromptBuffer.insert_char(&1, "keep this draft"))

    opened = AgentBranchTurnSource.open(state)

    assert {:picker, %{picker_ui: %{source: AgentBranchTurnSource}}} =
             opened.shell_runtime.state.modal

    cancelled = PickerUI.close(opened)
    assert cancelled.shell_runtime.state.modal == :none
    assert PromptBuffer.input_text(cancelled.workspace.agent_ui) == "keep this draft"
  end

  test "explicit /branch 3 keeps 0-based message index semantics unchanged" do
    parent = self()

    session =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:branch_leaving, {:turn, 3}}} ->
            send(parent, {:leaving, 3})
            GenServer.reply(from, {:ok, 0})
        end

        receive do
          {:"$gen_call", from, {:branch_at, 3, []}} ->
            send(parent, {:branched, 3})
            GenServer.reply(from, {:ok, "Branched at turn 3. #{Branch.history_only_notice()}"})
        end
      end)

    state = editor_with_entries("sess-explicit", session, [entry(1, 0, {:user, "One"}, nil)])
    assert {:ok, _} = SlashCommand.execute(state, "/branch 3")
    assert_received {:leaving, 3}
    assert_received {:branched, 3}
  end

  test "summary confirmation rejects a session that advanced while open and reports the display turn number",
       ctx do
    session = start_session(ctx)
    run_turn(session, "Turn one prompt", "Reply one", tool: {"call-1", "read_file"})
    run_turn(session, "Turn two prompt", "Reply two")

    entries = session_entries(session)
    state = editor_with_entries("sess-summary-guard", session, entries)

    # Open bare /branch and press Enter on Turn 1.
    assert {:ok, opened} = SlashCommand.execute(state, "/branch")
    summary_open = PickerUI.handle_key(opened, ?\r, 0)

    assert {:picker, %{picker_ui: %{source: BranchSummarySource, picker: %{items: [sum, skip]}}}} =
             summary_open.shell_runtime.state.modal

    assert sum.label == "Summarize and branch at turn 1"
    assert skip.label == "Branch at turn 1 without a summary"

    # Complete an unseen turn in the same session while the summary picker is open.
    run_turn(session, "Unseen turn three", "Reply three")

    # Move selection to "without a summary" and press Enter via the real picker key path.
    on_skip = PickerUI.handle_key(summary_open, ?j, 0x02)

    on_skip =
      if match?(
           %{
             shell_runtime: %{state: %{modal: {:picker, %{picker_ui: %{picker: %{selected: 1}}}}}}
           },
           on_skip
         ), do: on_skip, else: PickerUI.handle_key(summary_open, 0xF701, 0)

    rejected = PickerUI.handle_key(on_skip, ?\r, 0)

    assert rejected.shell_runtime.state.modal == :none

    assert Enum.any?(
             rejected.feedback.notifications.items,
             &(&1.message == Branch.stale_notice())
           )

    assert Enum.any?(Session.messages(session), &match?({:user, "Unseen turn three"}, &1))

    # Reopen on the current snapshot, pick Turn 1, confirm "without a summary", and verify display turn 1.
    fresh_state = editor_with_entries("sess-summary-guard", session, session_entries(session))
    assert {:ok, reopened} = SlashCommand.execute(fresh_state, "/branch")
    reopened_summary = PickerUI.handle_key(reopened, ?\r, 0)

    on_reopened_skip = PickerUI.handle_key(reopened_summary, 0xF701, 0)
    branched = PickerUI.handle_key(on_reopened_skip, ?\r, 0)

    assert branched.shell_runtime.state.modal == :none
    assert branched.shell_runtime.state.notice.message =~ "Branched at turn 1."
    refute Enum.any?(Session.messages(session), &match?({:user, "Unseen turn three"}, &1))
    refute Enum.any?(Session.messages(session), &match?({:user, "Turn two prompt"}, &1))
    assert Enum.any?(Session.messages(session), &match?({:assistant, "Reply one"}, &1))
  end

  test "empty/1 preserves the history-only warning when filtering matches no turns" do
    empty = AgentBranchTurnSource.empty(%{query: "zzz", total: 2, context: %{}})
    assert empty.title == "No matching turns"
    assert empty.why == Branch.history_only_notice()
    assert empty.rows == []
  end

  defp start_session(ctx) do
    session =
      start_test_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        hooks_enabled?: false,
        options_server: ctx.options
      )

    :ok = Session.subscribe(session)
    session
  end

  defp run_turn(session, prompt, answer, opts \\ []) do
    assert :ok = Session.send_prompt(session, prompt)
    assert_receive {:continuation_request, request}
    send_provider_event(session, %Event.AgentStart{})

    case Keyword.get(opts, :tool) do
      {tool_id, tool_name} ->
        send_provider_event(session, %Event.ToolStart{
          tool_call_id: tool_id,
          name: tool_name,
          args: %{"path" => "lib/example.ex"}
        })

        send_provider_event(session, %Event.ToolEnd{
          tool_call_id: tool_id,
          name: tool_name,
          outcome: :complete,
          result: "contents"
        })

      nil ->
        :ok
    end

    send_provider_event(session, %Event.TextDelta{delta: answer})
    outcome = Outcome.new(request, Enum.concat(request.messages, [Context.assistant(answer)]))
    send_provider_event(session, %Event.AgentEnd{outcome: outcome})
    await_turn_complete()
  end

  defp entry(id, ordinal, message, occurred_at) do
    %Entry{
      id: id,
      ordinal: ordinal,
      message: message,
      occurred_at: occurred_at,
      created_revision: 1,
      content_revision: 1,
      change_revision: 1
    }
  end

  defp session_entries(session) do
    session
    |> Session.messages_with_ids()
    |> Enum.with_index()
    |> Enum.map(fn {{id, message}, ordinal} -> entry(id, ordinal, message, nil) end)
  end

  defp editor_with_entries(id, session, entries) do
    target = %ConnectionTarget{session: session, session_id: id, epoch: make_ref()}

    connection = %ConnectionSnapshot{
      target: target,
      credential_readiness: :ready,
      model_selection: nil,
      provider_phase: :ready,
      operation: :idle,
      problem: nil
    }

    projection =
      TranscriptProjection.replace(
        TranscriptProjection.new(),
        entries,
        MapSet.new(),
        {1, length(entries)},
        {nil, %{}, fn _msg, _id, _opts -> nil end}
      )

    ui = %UIState{connection: connection}
    ui = put_in(ui.panel.transcript, projection)

    conv = %Conversation{id: id, session: session, ui: ui}

    %EditorState{
      workspace: %MingaEditor.Session.State{
        buffers: %MingaEditor.State.Buffers{},
        agent_ui: ui,
        windows: %Windows{
          tree: {:leaf, 1},
          active: 1,
          next_id: 2,
          map: %{1 => Window.new_agent_chat(1, id, MingaEditor.Viewport.new(24, 80), nil)}
        }
      },
      conversations: %{id => conv},
      last_conversation: id
    }
  end
end
