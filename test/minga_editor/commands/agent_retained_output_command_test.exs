defmodule MingaEditor.Commands.AgentRetainedOutputCommandTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaAgent.{ArtifactStore, ArtifactStores, ArtifactSupervisor, TurnUsage}
  alias MingaAgent.ArtifactStore.CaptureSpec
  alias MingaAgent.Session
  alias MingaAgent.Session.Continuation
  alias MingaAgent.SessionStore
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Range
  alias MingaAgent.ToolCall
  alias MingaEditor.Agent.{TranscriptNav, UIState}
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Effect.{Outcome, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.PickerUI
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations, Windows}

  alias MingaEditor.UI.Picker.{
    AgentRetainedOutputListSource,
    AgentRetainedOutputSource,
    FetchEffect
  }

  alias MingaEditor.Window

  @tag :tmp_dir
  test "keyboard command opens single retained tool output directly and lists multiple inside focused rail",
       %{tmp_dir: dir} do
    suffix = System.unique_integer([:positive])

    opts = [
      name: Module.concat(__MODULE__, "Artifacts#{suffix}"),
      root: Path.join(dir, "artifacts"),
      quota: Module.concat(__MODULE__, "Quota#{suffix}"),
      registry: Module.concat(__MODULE__, "Registry#{suffix}"),
      store_supervisor: Module.concat(__MODULE__, "Stores#{suffix}")
    ]

    start_supervised!({ArtifactSupervisor, opts})
    {:ok, runtime} = ArtifactSupervisor.runtime(opts)
    record = "keyboard-retained-output"
    {:ok, store} = ArtifactStores.ensure_record(record, runtime)

    ref_a = store_output!(store, record, "call-a", "retained alpha output")
    ref_b = store_output!(store, record, "call-b", "retained beta output")
    ref_c = store_output!(store, record, "call-c", "retained gamma output")

    tc_a = retained_call("call-a", "shell", %{"command" => "echo alpha"}, ref_a, "alpha")
    tc_b = retained_call("call-b", "shell", %{"command" => "echo beta"}, ref_b, "beta")

    tc_plain =
      ToolCall.new("call-plain", "read_file", %{"path" => "lib/a.ex"}) |> ToolCall.complete("ok")

    tc_c = retained_call("call-c", "shell", %{"command" => "echo gamma"}, ref_c, "gamma")

    # Rail 1 (ids 2, 3): two retained tool calls (tc_a, tc_b).
    # Assistant reply (id 4) separates Rail 1 from Rail 2.
    # Rail 2 (id 5): one plain tool call without retained output (tc_plain).
    # Assistant reply (id 6) separates Rail 2 from Rail 3.
    # Rail 3 (ids 7, 8): a thinking entry followed by one retained tool call (tc_c).
    :ok =
      SessionStore.save(
        %{
          id: record,
          timestamp: DateTime.to_iso8601(DateTime.utc_now()),
          model_name: "test-model",
          messages: [
            {:user, "run commands"},
            {:tool_call, tc_a},
            {:tool_call, tc_b},
            {:assistant, "first reply"},
            {:tool_call, tc_plain},
            {:assistant, "second reply"},
            {:thinking, "checking gamma", true, nil},
            {:tool_call, tc_c}
          ],
          message_ids: [1, 2, 3, 4, 5, 6, 7, 8],
          continuation: Continuation.new(),
          usage: TurnUsage.new()
        },
        dir,
        artifact_runtime: runtime
      )

    session =
      Minga.Test.SessionCase.start_test_session(
        provider: Minga.Test.SessionMockProvider,
        session_store_dir: dir,
        artifact_runtime: runtime
      )

    assert :ok = Session.load_session(session, record)
    %{connection: connection} = Session.editor_snapshot(session)
    state = state_with_loaded_session(connection, session)

    assert [{2, %{id: "call-a"}}, {3, %{id: "call-b"}}] =
             elem(
               TranscriptNav.retained_outputs(state.workspace.agent_ui.panel.transcript, {2, -1}),
               1
             )

    assert [] ==
             elem(
               TranscriptNav.retained_outputs(state.workspace.agent_ui.panel.transcript, {5, -1}),
               1
             )

    assert [{8, %{id: "call-c"}}] =
             elem(
               TranscriptNav.retained_outputs(state.workspace.agent_ui.panel.transcript, {7, -1}),
               1
             )

    # 1. Focused on Rail 3 anchor (thinking entry before a single retained output) opens AgentRetainedOutputSource directly.
    rail3_state = focus_item(state, {7, -1})
    opened_direct = AgentCommands.scope_open_retained_output(rail3_state)

    assert {:picker,
            %{
              picker_ui: %{
                source: AgentRetainedOutputSource,
                context: %{message_id: 8, reference: ^ref_c}
              }
            }} = opened_direct.shell_runtime.state.modal

    fetched_direct = apply_retained_fetch(opened_direct)

    assert {:picker, %{picker_ui: %{picker: %{items: [copy_item | _]}}}} =
             fetched_direct.shell_runtime.state.modal

    assert copy_item.meta.copy == "retained gamma output"

    # 2. Focused on Rail 2 (no retained output) publishes an accurate notice.
    rail2_state = focus_item(state, {5, -1})
    no_output = AgentCommands.scope_open_retained_output(rail2_state)
    assert no_output.shell_runtime.state.modal == :none

    assert no_output.shell_runtime.state.notice.message ==
             "No retained tool output in the focused activity rail."

    # 3. Focused on Rail 1 (two retained outputs) opens a picker listing only Rail 1's steps.
    rail1_state = focus_item(state, {2, -1})
    # Note: id 2 itself has retained output, so focusing id 2 opens it directly.
    direct_item2 = AgentCommands.scope_open_retained_output(rail1_state)

    assert {:picker,
            %{
              picker_ui: %{
                source: AgentRetainedOutputSource,
                context: %{message_id: 2, reference: ^ref_a}
              }
            }} = direct_item2.shell_runtime.state.modal

    # Calling open_for_focus/2 on Rail 1's anchor lists only Rail 1's two retained outputs.
    list_picker = AgentRetainedOutputListSource.open_for_focus(rail1_state, 2)

    assert {:picker,
            %{
              picker_ui: %{
                source: AgentRetainedOutputListSource,
                picker: %{items: [item_a, item_b]}
              }
            }} = list_picker.shell_runtime.state.modal

    assert item_a.id.message_id == 2
    assert item_b.id.message_id == 3

    # Selecting the second item via Ctrl+J + Enter opens its AgentRetainedOutputSource.
    chosen =
      list_picker
      |> PickerUI.handle_key(?j, 0x02)
      |> PickerUI.handle_key(13, 0)

    assert {:picker,
            %{
              picker_ui: %{
                source: AgentRetainedOutputSource,
                context: %{message_id: 3, reference: ^ref_b}
              }
            }} = chosen.shell_runtime.state.modal

    # 4. Unfocused or focused on a non-rail reply falls back to listing all retained outputs in the transcript.
    reply_state = focus_item(state, {6, -1})
    all_picker = AgentCommands.scope_open_retained_output(reply_state)

    assert {:picker,
            %{
              picker_ui: %{
                source: AgentRetainedOutputListSource,
                picker: %{items: [_, _, _]}
              }
            }} = all_picker.shell_runtime.state.modal
  end

  defp store_output!(store, record, call_id, text) do
    {:ok, spec} =
      CaptureSpec.new(
        media_type: "text/plain",
        mode: :bytes,
        owner_pid: self(),
        delivery_key: {:delivery, record, call_id}
      )

    {:ok, capture} = ArtifactStore.begin(store, spec)
    {:ok, _progress} = ArtifactStore.append(store, capture, text)
    {:ok, %{reference: reference}} = ArtifactStore.finish(store, capture, :complete)
    reference
  end

  defp retained_call(id, name, args, reference, preview) do
    {:ok, range} = Range.new(:full, :bytes, 0, reference.bytes, reference.bytes)
    {:ok, output} = Output.new(preview, :complete, range, reference: reference)
    ToolCall.new(id, name, args) |> ToolCall.complete(output.view, output)
  end

  defp state_with_loaded_session(
         %{target: %{session: session, session_id: id}} = connection,
         session
       ) do
    source = Window.new_empty_state(1, 24, 80)
    windows = Windows.new(MingaEditor.WindowTree.new(1), 1, 2, %{1 => source})
    {:ok, prompt} = BufferProcess.start_link(content: "")

    ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(prompt)
      |> UIState.project_connection(connection)

    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())

    state =
      %EditorState{
        effect_scheduler: scheduler,
        frontend: %MingaEditor.State.Frontend{rendering: :disabled},
        workspace: %MingaEditor.Session.State{windows: windows, agent_ui: ui}
      }
      |> Conversations.open(Conversation.attach(Conversation.new(id, ui), session))
      |> Conversations.remember(id)
      |> Conversations.open_in_split(id)

    state
    |> MingaEditor.AgentLifecycle.rebuild_agent_from_session(session)
    |> MingaEditor.AgentLifecycle.install_transcript_reply(
      Session.editor_transcript(session, :snapshot)
    )
  end

  defp focus_item(state, target) do
    MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
      state,
      UIState.focus_transcript_item(state.workspace.agent_ui, target)
    )
  end

  defp apply_retained_fetch(state) do
    scheduler = state.effect_scheduler

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{
                      request: %Request{resource: {:picker_fetch, AgentRetainedOutputSource}}
                    } = outcome}

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    {next, finished} = FetchEffect.apply(state, outcome)
    assert :ok = EffectScheduler.finalize(scheduler, finished)
    next
  end
end
