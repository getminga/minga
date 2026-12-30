defmodule MingaEditor.Journeys.AgentOpenTest do
  @moduledoc """
  Exercises real key dispatch through the committed semantic Agent chat frame.

  The test provider and shared warm model catalog do not exercise the first-open freeze in #3610. The shipping-app journey in #3644 owns that check.

  These journeys assert the first frame a timely Agent tab arrival commits. The production arrival budget (250 ms) is wall-clock time that a loaded CI runner can spend before the destination Session answers; the Editor then correctly commits an Unavailable frame first. `MingaEditor.Agent.ConcurrentSessionsTest` covers that timeout path. The Editors here use a generous budget so "timely" does not depend on runner load.
  """

  use Minga.Test.EditorCase, async: true

  import MingaAgent.ArtifactRuntimeCase, only: [start_session_manager: 0]

  alias Minga.Buffer
  alias Minga.Config.Options
  alias Minga.Distribution.Events.NodeDisconnectedEvent
  alias Minga.Test.Call
  alias Minga.Test.FakeTaskSession
  alias Minga.Test.HeadlessPort
  alias Minga.Test.StubServer
  alias MingaAgent.DraftAttachment
  alias MingaAgent.Session
  alias MingaAgent.Subagent.Handle
  alias MingaAgent.ToolApproval.{Preview, Public, Target}
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.QueueSurface
  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.RenderPipeline.FrameIntent
  alias MingaEditor.Shell.Traditional
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.InlineAsk

  @moduletag :tmp_dir
  @capabilities %Capabilities{frontend_type: :native_gui, semantic_ui: true}

  @arrival_budget_ms 4_000

  defp open_editor(dir, opts \\ []) do
    path = Path.join(dir, "journey.txt")
    contents = "A file open before Agent starts"
    File.write!(path, contents)
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

    start_editor(
      contents,
      Keyword.merge(
        [
          file_path: path,
          project_root: dir,
          shell: :traditional,
          capabilities: @capabilities,
          options_server: options,
          agent_provider_module: Minga.Test.StubProvider,
          agent_session_manager: start_session_manager(),
          agent_arrival_budget_ms: @arrival_budget_ms
        ],
        opts
      )
    )
  end

  test "the final key of SPC a v commits a focused Insert composer", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    refute match?(%{visible?: true}, agent_chat(ctx))

    assert %{
             visible?: true,
             lifecycle: :starting,
             prompt: "",
             prompt_vim_mode: 1,
             input_focused?: true
           } = frame_after_open(ctx, "<SPC>a", "v")

    assert %{visible?: true, lifecycle: :conversation, prompt: "", prompt_vim_mode: 1} =
             await_conversation(ctx, prompt: "")
  end

  test "submitting the New task goal opens the named conversation beside source", %{tmp_dir: dir} do
    ctx = open_editor(dir)

    send_keys_sync(ctx, "<SPC>atRead README")
    submit_new_task(ctx)

    assert %{visible?: true, lifecycle: :conversation, title: "Read README"} =
             await_conversation(ctx, title: "Read README")
  end

  test "blank goals and oversized selections stay editable without admitting a task", %{
    tmp_dir: dir
  } do
    ctx = open_editor(dir)
    send_keys_sync(ctx, "<SPC>at")

    assert MingaEditor.MinibufferData.from_state(editor_state(ctx)).context ==
             "No context attached"

    submit_new_task(ctx)
    assert {:prompt, %{prompt_ui: %{text: ""}}} = editor_state(ctx).shell_runtime.state.modal
    send_keys_sync(ctx, "<Esc>")

    Buffer.insert_text(ctx.buffer, String.duplicate("x", 32_769))
    send_keys_sync(ctx, "0V<SPC>atExplain")
    assert MingaEditor.MinibufferData.from_state(editor_state(ctx)).context =~ "exceeds 32 KiB"
    submit_new_task(ctx)

    assert {:prompt, %{prompt_ui: %{text: "Explain"}}} =
             editor_state(ctx).shell_runtime.state.modal

    assert editor_state(ctx).conversations == %{}
    send_keys_sync(ctx, "<Esc>")
  end

  test "a printable goal edit invalidates the displayed Start and render state contains only a bounded summary",
       %{tmp_dir: dir} do
    ctx = open_editor(dir)
    secret_tail = "private captured tail"
    Buffer.insert_text(ctx.buffer, String.duplicate("x", 600) <> secret_tail)
    send_keys_sync(ctx, "0V<SPC>atExplain")
    {:prompt, %{prompt_ui: before}} = editor_state(ctx).shell_runtime.state.modal
    assert [{_, {_, _, _, captured}}] = before.context.offers
    assert captured =~ secret_tail

    render = MingaEditor.State.Prompt.render_snapshot(before)
    assert %{summary: summary} = render.context
    assert byte_size(summary) <= 512
    refute summary =~ secret_tail
    refute Map.has_key?(render.context, :offers)

    send_keys_sync(ctx, " more")
    edited = editor_state(ctx)
    {:prompt, %{prompt_ui: after_edit}} = edited.shell_runtime.state.modal
    assert after_edit.text == "Explain more"
    assert after_edit.generation != before.generation
    assert MingaEditor.PromptUI.activate(edited, before.generation, "Start") == edited
    assert edited.conversations == %{}
    send_keys_sync(ctx, "@")
    {:picker, payload} = editor_state(ctx).shell_runtime.state.modal
    assert payload.return_prompt.prompt_ui == after_edit

    assert {:picker, %{return_prompt: nil}} =
             MingaEditor.State.ModalOverlay.render_snapshot({:picker, payload})

    send_keys_sync(ctx, "<Esc><Esc>")
  end

  test "New Task captures unsaved Visual text and restores its selection on cancellation", %{
    tmp_dir: dir
  } do
    ctx = open_editor(dir)
    send_keys_sync(ctx, "iUNSAVED<Esc>0vllllll")
    before = editor_state(ctx)
    assert before.workspace.editing.mode == :visual
    assert {:ok, snapshot} = MingaEditor.Agent.SelectionAttachment.capture(before)
    assert elem(snapshot, 3) == "UNSAVED"

    send_keys_sync(ctx, "<SPC>atExplain")
    opened = editor_state(ctx)
    {:prompt, %{prompt_ui: prompt}} = opened.shell_runtime.state.modal
    assert prompt.text == "Explain"
    assert [{_, ^snapshot}] = prompt.context.offers
    offered = MingaEditor.MinibufferData.from_state(opened)
    assert offered.context =~ "UNSAVED"
    assert Enum.map(offered.candidates, & &1.label) == ["Start", "Cancel", "@ Add context"]

    send_keys_sync(ctx, "@")

    assert {:picker, %{return_prompt: %{prompt_ui: ^prompt}}} =
             editor_state(ctx).shell_runtime.state.modal

    send_keys_sync(ctx, "<Esc>")
    assert {:prompt, %{prompt_ui: ^prompt}} = editor_state(ctx).shell_runtime.state.modal
    send_keys_sync(ctx, "<Esc>")
    canceled = editor_state(ctx)
    assert canceled.workspace.windows.active == before.workspace.windows.active
    assert canceled.workspace.editing.mode == before.workspace.editing.mode
    assert canceled.workspace.editing.mode_state == before.workspace.editing.mode_state
    assert canceled.conversations == before.conversations
    assert canceled.agent_connection.tasks == before.agent_connection.tasks
    assert {:ok, ^snapshot} = MingaEditor.Agent.SelectionAttachment.capture(canceled)
  end

  test "New Task inspection uses captured bytes, and removal and old offers cannot change a reopened prompt",
       %{tmp_dir: dir} do
    ctx = open_editor(dir)
    send_keys_sync(ctx, "iUNSAVED<Esc>0vllllll<SPC>atExplain")
    {:prompt, %{prompt_ui: original}} = editor_state(ctx).shell_runtime.state.modal
    [{first, snapshot}] = original.context.offers
    opening = original.context.opening
    Buffer.insert_text(ctx.buffer, "changed")

    send_gui_action(ctx, %MingaEditor.Target{
      surface: :command_completion,
      intent: :accept,
      generation: original.generation,
      item_id: "Context"
    })

    choose_attachment(ctx, &match?({:page, {:new_task, ^opening}, {^first, 0, []}}, &1.id))
    await_picker_fetch(ctx)

    assert Enum.any?(modal_picker!(ctx).picker_ui.activation_offer.items, fn {_, _, item} ->
             match?(%{rows: ["UNSAVED"]}, item.meta)
           end)

    send_keys_sync(ctx, "<Esc>@")
    choose_attachment(ctx, &(&1.label == "Attach current buffer"))
    {:prompt, %{prompt_ui: attached}} = editor_state(ctx).shell_runtime.state.modal
    assert [{^first, ^snapshot}, {second, {:buffer, _, _, updated}}] = attached.context.offers
    assert updated =~ "changed"
    assert attached.text == original.text
    current = editor_state(ctx)
    assert MingaEditor.PromptUI.activate(current, original.generation, "Start") == current

    send_keys_sync(ctx, "@")
    await_picker_fetch(ctx)

    labels =
      Enum.map(modal_picker!(ctx).picker_ui.activation_offer.items, fn {_, _, item} ->
        item.label
      end)

    assert "Selection snapshot: journey.txt" in labels
    assert "Buffer snapshot: journey.txt" in labels
    choose_attachment(ctx, &match?({:page, {:new_task, ^opening}, {^second, 0, []}}, &1.id))
    choose_attachment(ctx, &match?({:confirm_remove, _, ^second}, &1.id))
    choose_attachment(ctx, &match?({:remove, _, ^second}, &1.id))
    {:prompt, %{prompt_ui: removed}} = editor_state(ctx).shell_runtime.state.modal
    assert removed.context.offers == [{first, snapshot}]
    assert removed.generation != attached.generation

    send_keys_sync(ctx, "<Esc><SPC>at")
    reopened = editor_state(ctx)
    assert MingaEditor.UI.Prompt.NewTask.attach(reopened, opening, snapshot) == reopened
    assert MingaEditor.PromptUI.activate(reopened, removed.generation, "Start") == reopened
    send_keys_sync(ctx, "<Esc>")
    assert editor_state(ctx).conversations == %{}
  end

  test "New task shows its snapshot chips and saves only the remaining snapshot if Start cannot send",
       %{tmp_dir: dir} do
    ctx = open_editor(dir)
    send_keys_sync(ctx, "iUNSAVED<Esc>0vllllll<SPC>atExplain@")
    choose_attachment(ctx, &(&1.label == "Attach current buffer"))

    {:prompt, %{prompt_ui: attached}} = editor_state(ctx).shell_runtime.state.modal

    assert [{selection, {:selection, _, _, "UNSAVED"}}, {buffer, {:buffer, _, _, buffer_text}}] =
             attached.context.offers

    shown = MingaEditor.MinibufferData.from_state(editor_state(ctx))

    assert shown.context ==
             ~s(@journey.txt selection "UNSAVED"  @journey.txt buffer #{inspect(String.slice(buffer_text, 0, 32))}…)

    opening = attached.context.opening
    send_keys_sync(ctx, "@")
    await_picker_fetch(ctx)
    choose_attachment(ctx, &match?({:page, {:new_task, ^opening}, {^buffer, 0, []}}, &1.id))
    choose_attachment(ctx, &match?({:confirm_remove, _, ^buffer}, &1.id))
    choose_attachment(ctx, &match?({:remove, _, ^buffer}, &1.id))

    {:prompt, %{prompt_ui: removed}} = editor_state(ctx).shell_runtime.state.modal
    assert removed.text == "Explain"
    assert [{^selection, {:selection, source, label, "UNSAVED"}}] = removed.context.offers

    assert MingaEditor.MinibufferData.from_state(editor_state(ctx)).context ==
             ~s(@journey.txt selection "UNSAVED")

    submit_new_task(ctx)

    # This stub has no selected attachment-capable model, so Start returns the saved draft to the composer.
    assert %{title: "Explain", prompt: "Explain"} =
             await_conversation(ctx, title: "Explain", prompt: "Explain")

    state = editor_state(ctx)
    record = Conversations.focused_id(state)
    session = Conversations.session(state)
    read = make_ref()
    assert :ok = Session.request_composer_draft(session, record, read, :read)

    assert_receive {:composer_draft_result, ^session, ^record, ^read,
                    {:ok, _revision, %{text: "Explain", attachments: [attachment]}}}

    assert {:selection, ^source, ^label, _, _} = attachment

    assert {:ok, ^attachment, "UNSAVED"} =
             Session.read_draft_attachment(session, record, DraftAttachment.identity(attachment))
  end

  test "New Task chooser, file and diagnostic destinations keep captured bytes out of renderer and crash status",
       %{tmp_dir: dir} do
    alias Minga.Diagnostics
    alias Minga.Diagnostics.Diagnostic
    alias Minga.LSP.SyncServer
    alias Minga.Project
    alias Minga.Project.{Root, SlowFileFind}
    alias MingaEditor.RenderPipeline.FrameIntent
    alias MingaEditor.UI.Picker.ProjectFileCandidate

    selection_tail = "PRIVATE_SELECTION_TAIL"
    file_bytes = "file snapshot before destination selection PRIVATE_FILE_TAIL"
    diagnostic_text = "diagnostic snapshot before destination selection PRIVATE_DIAGNOSTIC_TAIL"
    path = Path.join(dir, "other.txt")
    File.write!(path, file_bytes)

    events = :"new_task_files_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: events})
    Minga.Events.subscribe(:project_rebuilt, events)

    project =
      start_supervised!(
        {Project,
         name: nil,
         subscribe: false,
         command_frecency: %{},
         file_find_module: SlowFileFind,
         events_registry: events}
      )

    {:ok, root} = Root.directory(dir)
    assert {:ok, _} = Project.activate(project, root)
    %{rebuild_pid: worker} = Call.state(project)
    :ok = SlowFileFind.complete(worker, {:ok, ["other.txt", "journey.txt"]})
    assert_receive {:minga_event, :project_rebuilt, %{root: ^dir}}
    ctx = open_editor(dir, project_server: project)

    Buffer.insert_text(ctx.buffer, String.duplicate("x", 100) <> selection_tail)
    send_keys_sync(ctx, "0V<SPC>atExplain@")
    await_picker_fetch(ctx)
    state = editor_state(ctx)
    assert {:picker, payload} = state.shell_runtime.state.modal
    assert [{_, {_, _, _, selected}}] = payload.picker_ui.context.attachments
    assert selected =~ selection_tail
    assert_private_picker_projection(ctx, [selection_tail], "Selection snapshot: journey.txt")

    choose_attachment(ctx, &(&1.label == "Attach project file…"))
    await_picker_fetch(ctx)

    assert {:picker, %{picker_ui: file_list}} =
             FrameIntent.from_editor_state(editor_state(ctx)).shell_state.modal

    refute :erlang.term_to_binary(file_list) =~ selection_tail

    assert Enum.any?(file_list.activation_offer.items, fn {_, _, item} ->
             match?(%ProjectFileCandidate{path: "other.txt"}, item.id)
           end)

    choose_attachment(ctx, &match?(%ProjectFileCandidate{path: "other.txt"}, &1.id))
    await_picker_fetch(ctx)

    assert_private_picker_projection(
      ctx,
      [selection_tail, file_bytes],
      "This new background agent"
    )

    # The real destination still carries exactly the captured bytes, even after the file changes.
    assert [{_, _, %{meta: %{source: {:file, ^path, _, ^file_bytes}}}}] =
             modal_picker!(ctx).picker_ui.activation_offer.items

    File.write!(path, "changed after capture")
    choose_attachment(ctx, &(&1.label == "This new background agent"))

    uri = SyncServer.path_to_uri(Path.join(dir, "journey.txt"))

    diagnostic = %Diagnostic{
      range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 1},
      severity: :warning,
      message: diagnostic_text
    }

    :ok = Diagnostics.publish(:new_task_attachment_projection, uri, [diagnostic])
    on_exit(fn -> Diagnostics.clear(:new_task_attachment_projection, uri) end)
    send_keys_sync(ctx, "@")
    choose_attachment(ctx, &(&1.label == "Attach current diagnostics"))
    await_picker_fetch(ctx)

    assert_private_picker_projection(
      ctx,
      [selection_tail, file_bytes, diagnostic_text],
      "This new background agent"
    )

    assert [{_, _, %{meta: %{source: {:diagnostics, _, _, captured_diagnostics}}}}] =
             modal_picker!(ctx).picker_ui.activation_offer.items

    assert captured_diagnostics =~ diagnostic_text

    :ok =
      Diagnostics.publish(:new_task_attachment_projection, uri, [
        %{diagnostic | message: "changed after capture"}
      ])

    choose_attachment(ctx, &(&1.label == "This new background agent"))

    assert {:prompt, %{prompt_ui: %{context: %{offers: offers}}}} =
             editor_state(ctx).shell_runtime.state.modal

    assert Enum.map(offers, fn {_, {_, _, _, bytes}} -> bytes end) == [
             selected,
             file_bytes,
             captured_diagnostics
           ]

    send_keys_sync(ctx, "<Esc>")
    assert editor_state(ctx).conversations == %{}
  end

  test "attachment fetch status is payload-free while scheduler holds a real result and after Cancel",
       %{tmp_dir: dir} do
    alias MingaEditor.EffectScheduler
    alias MingaEditor.Effect.Outcome
    alias MingaEditor.UI.Picker.{Context, FetchEffect}

    ctx = open_editor(dir)
    marker = "PRIVATE_ACTIVE_SCHEDULER_ATTACHMENT_TAIL"
    Buffer.insert_text(ctx.buffer, String.duplicate("x", 100) <> marker)
    send_keys_sync(ctx, "0V<SPC>atExplain@")
    await_picker_fetch(ctx)
    state = editor_state(ctx)
    picker = modal_picker!(ctx).picker_ui

    request =
      FetchEffect.request(
        picker.source,
        picker.callback_source,
        Context.from_editor_state(state),
        make_ref()
      )

    assert :erlang.term_to_binary(request) =~ marker

    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    assert :ok = EffectScheduler.attach(scheduler, self())
    assert {:ok, _, :running} = EffectScheduler.schedule(scheduler, request)
    assert_receive {:effect_result, ^scheduler, %Outcome{} = outcome}
    assert outcome.request == request
    assert EffectScheduler.stats(scheduler).pending == 1
    status = :sys.get_status(scheduler)
    refute :erlang.term_to_binary(status) =~ marker
    assert inspect(status) =~ "pending: 1"
    assert :ok = EffectScheduler.claim(scheduler, outcome)

    send_keys_sync(ctx, "<Esc><Esc>")
    canceled = editor_state(ctx)
    assert canceled.shell_runtime.state.modal == :none

    for message <- [{:effect_result, scheduler, outcome}, {:effect_lifecycle, outcome}] do
      assert :erlang.term_to_binary(message) =~ marker

      status =
        MingaEditor.format_status(%{
          state: canceled,
          message: message,
          reason: message,
          log: [message]
        })

      refute :erlang.term_to_binary(status) =~ marker

      assert status == %{
               state: :redacted,
               message: :attachment_picker,
               reason: :redacted,
               log: :redacted
             }
    end

    assert :ok = EffectScheduler.finalize(scheduler, outcome)
    assert EffectScheduler.stats(scheduler).pending == 0
  end

  defp assert_private_picker_projection(ctx, secrets, label) do
    state = editor_state(ctx)
    {:picker, live} = state.shell_runtime.state.modal

    {:picker, rendered} =
      MingaEditor.RenderPipeline.FrameIntent.from_editor_state(state).shell_state.modal

    assert rendered.return_prompt == nil
    assert rendered.picker_ui.context == nil
    assert rendered.picker_ui.picker.candidates == []

    assert rendered.picker_ui.activation_offer.generation ==
             live.picker_ui.activation_offer.generation

    assert Enum.map(rendered.picker_ui.activation_offer.items, fn {id, index, item} ->
             {id, index, item.label}
           end) ==
             Enum.map(live.picker_ui.activation_offer.items, fn {id, index, item} ->
               {id, index, item.label}
             end)

    assert Enum.any?(rendered.picker_ui.activation_offer.items, fn {_, _, item} ->
             item.label == label
           end)

    assert Enum.all?(rendered.picker_ui.activation_offer.items, fn {_, _, item} ->
             item.id == :display and not Map.has_key?(item.meta, :source)
           end)

    debug_status = :sys.get_status(ctx.editor)
    inspection = inspect(live, limit: :infinity, printable_limit: :infinity)

    # The same fetch can answer after its picker has closed. Crash status must also
    # redact the result's private context and both copies of its destination items.
    alias MingaEditor.Effect.Outcome
    alias MingaEditor.UI.Picker.{Context, FetchEffect}
    picker = live.picker_ui

    request =
      FetchEffect.request(
        picker.source,
        picker.callback_source,
        Context.from_editor_state(state),
        make_ref()
      )

    result = {:ok, picker.picker.items, picker.picker.candidates, %{}}
    outcome = Outcome.completed(request, result)
    message = {:effect_result, self(), outcome}

    stale_status =
      MingaEditor.format_status(%{
        state: :closed,
        message: message,
        reason: message,
        log: [message]
      })

    assert stale_status == %{
             state: :redacted,
             message: :attachment_picker,
             reason: :redacted,
             log: :redacted
           }

    for secret <- secrets do
      refute :erlang.term_to_binary(rendered) =~ secret
      refute :erlang.term_to_binary(debug_status) =~ secret
      refute inspection =~ secret
    end
  end

  defp choose_attachment(ctx, predicate) do
    await_picker_fetch(ctx)
    offer = modal_picker!(ctx).picker_ui.activation_offer
    {id, _, _} = Enum.find(offer.items, fn {_, _, item} -> predicate.(item) end)

    send_gui_action(ctx, %MingaEditor.Target{
      surface: :picker,
      intent: :activate_item,
      generation: offer.generation,
      item_id: <<id::32>>
    })
  end

  test "keys typed before the open edit the file and keys after it fill the starting draft", %{
    tmp_dir: dir
  } do
    ctx = open_editor(dir)
    send_keys_async(ctx, "x<SPC>avearly draft")

    assert %{visible?: true, prompt: "early draft"} =
             await_conversation(ctx, prompt: "early draft")

    assert Buffer.content(ctx.buffer) == " file open before Agent starts"
  end

  test "keyboard and semantic command reopen the existing draft", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    send_keys_async(ctx, "<SPC>avunfinished<Esc>")

    assert %{visible?: true, prompt: "unfinished"} =
             await_conversation(ctx, prompt: "unfinished")

    send_keys_sync(ctx, "<Esc>q")
    refute Conversations.focused_id(editor_state(ctx))

    send_keys_sync(ctx, "<SPC>av")

    assert %{visible?: true, prompt: "unfinished"} =
             await_conversation(ctx, prompt: "unfinished")

    send_keys_sync(ctx, "<Esc><Esc>q")
    refute Conversations.focused_id(editor_state(ctx))

    send_gui_action(ctx, {:execute_command, "toggle_agent_split"})

    assert %{visible?: true, prompt: "unfinished"} =
             await_conversation(ctx, prompt: "unfinished")
  end

  test "Sessions opens the selected live conversation and its exact draft", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    send_keys_sync(ctx, "<SPC>atAlpha goal")
    submit_new_task(ctx)
    await_conversation(ctx, title: "Alpha goal")
    send_keys_sync(ctx, "iarrival draft<Esc>")
    assert %{prompt: "arrival draft"} = await_conversation(ctx, prompt: "arrival draft")
    alpha = editor_state(ctx)
    record = Conversations.focused_id(alpha)
    session = Conversations.session(alpha)

    send_keys_sync(ctx, "<Esc>q<SPC>atBeta goal")
    submit_new_task(ctx)
    await_conversation(ctx, title: "Beta goal")
    send_keys_sync(ctx, "isecond draft<Esc>")

    assert %{visible?: true, lifecycle: :conversation, prompt: "second draft"} =
             await_conversation(ctx, prompt: "second draft")

    send_gui_action(ctx, {:execute_command, "agent_session_switcher"})
    state = editor_state(ctx)
    assert SessionsSidebarWorkflow.focused?(state)

    opened = activate_sidebar_session(ctx, SessionsSidebarWorkflow.state(state), record)
    assert Conversations.focused_id(opened) == record
    assert Conversations.session(opened) == session

    assert %{visible?: true, lifecycle: :conversation, prompt: "arrival draft"} =
             await_conversation(ctx, prompt: "arrival draft")
  end

  test "selecting a background sub-agent opens its conversation", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    handle = announce_background_session(ctx)
    FakeTaskSession.start(ctx.editor, handle.task, :needs_you)
    refute match?(%{visible?: true}, agent_chat(ctx))

    # The sidebar can prefer an attention row with the same title as this child.
    sidebar = ctx |> send_keys_sync("<SPC>al") |> SessionsSidebarWorkflow.state()
    assert is_binary(sidebar.selected_key)
    refute sidebar.selected_key == "session:#{handle.session_id}"

    opened = activate_sidebar_session(ctx, sidebar, handle.session_id)
    assert Conversations.focused_id(opened) == handle.session_id

    assert %{visible?: true, lifecycle: :conversation, prompt: ""} =
             await_conversation(ctx, prompt: "")
  end

  test "selecting a background sub-agent seeds its working folder badge from its snapshot", %{
    tmp_dir: dir
  } do
    scratch_path = Path.join(dir, "child-scratch")
    ctx = open_editor(dir)
    handle = announce_background_session(ctx, working_folder: {:scratch, scratch_path})
    FakeTaskSession.start(ctx.editor, handle.task, :needs_you)
    refute match?(%{visible?: true}, agent_chat(ctx))

    sidebar = ctx |> send_keys_sync("<SPC>al") |> SessionsSidebarWorkflow.state()
    opened = activate_sidebar_session(ctx, sidebar, handle.session_id)
    assert Conversations.focused_id(opened) == handle.session_id

    assert %{visible?: true, lifecycle: :conversation, prompt: ""} =
             await_conversation(ctx, prompt: "")

    state = editor_state(ctx)
    folder = FrameIntent.from_editor_state(state).conversation_working_folder
    assert folder.kind == :scratch
    assert folder.label == "Scratch"
    assert folder.path == scratch_path
  end

  test "an authenticated remote arrival does not revive from queued events after disconnect", %{
    tmp_dir: dir
  } do
    ctx = open_editor(dir)

    assert {:ok, %{session_id: record, pid: session, token: token}} =
             MingaAgent.RemoteAPI.start_session(
               provider: Minga.Test.StubProvider,
               session_store_dir: dir
             )

    on_exit(fn -> MingaAgent.SessionManager.stop_session(record) end)

    connect =
      {:connect_remote_session,
       %{server_name: "Journey host", session_id: record, pid: session, token: token}}

    assert :ok = Call.call(ctx.editor, {:api_execute_command, connect})
    assert %{visible?: true, lifecycle: :conversation} = await_conversation(ctx, [])
    %{pid: endpoint} = SessionClient.driver(editor_state(ctx), session)
    send_keys_sync(ctx, "iRemote draft<Esc>")

    assert %{visible?: true, lifecycle: :conversation, prompt: "Remote draft"} =
             await_conversation(ctx, prompt: "Remote draft")

    send_keys_sync(ctx, "<SPC>mq")
    state = editor_state(ctx)
    assert FocusOwner.derive(state).surface == :queue
    assert QueueSurface.visible?(state.workspace.agent_ui.queue)

    target = Target.new(record, "request-1", "approval-1")
    approval = Public.new(target, "shell", %{}, Preview.new(:command, "Check", ["pwd"]))
    send(ctx.editor, {:remote_agent_event, endpoint, session, {:approval_pending, approval}})
    agent = Traditional.State.agent(editor_state(ctx).shell_runtime.state)
    refute is_nil(agent.pending_approval)

    disconnect = %NodeDisconnectedEvent{
      server_name: "Journey host",
      node: node(),
      reason: :connection_lost,
      disconnected_at: DateTime.utc_now()
    }

    %{connection: connection} = Session.editor_snapshot(session)
    send(ctx.editor, {:minga_event, :node_disconnected, disconnect})
    send(ctx.editor, {:remote_agent_event, endpoint, session, {:connection_changed, connection}})
    send(ctx.editor, {:remote_agent_event, endpoint, session, {:approval_pending, approval}})
    # Focus and append keys cannot reopen the hidden input. Escape or q
    # would return to the file rather than leave an Insert mode here.
    send_keys_async(ctx, "iA")
    send(ctx.editor, {:minga_input, {:paste_event, "pasted"}})
    send_gui_action(ctx, {:text_commit, :ordered, "i字"})

    assert %{
             visible?: true,
             title: "Journey host",
             lifecycle: {:disconnected, detail, "Connect"},
             key_hint: "c",
             input_focused?: false,
             prompt: ""
           } = agent_chat(ctx)

    assert detail =~ record
    state = editor_state(ctx)
    assert PromptBuffer.input_text(state.workspace.agent_ui) == "Remote draft"
    assert is_nil(SessionClient.driver(state, session))
    assert FocusOwner.buffer_edit_target(state) == :none
    refute FocusOwner.derive(state).surface == :queue
    refute QueueSurface.visible?(state.workspace.agent_ui.queue)

    assert is_nil(Traditional.State.agent(state.shell_runtime.state).pending_approval)

    send_gui_action(ctx, {:execute_command, "toggle_file_tree"})
    assert FocusOwner.derive(editor_state(ctx)).surface == :file_tree
    returned = send_keys_sync(ctx, "<SPC>wl")
    assert FocusOwner.derive(returned).surface == :agent
    assert FocusOwner.buffer_edit_target(returned) == :none
    send(ctx.editor, {:minga_input, {:paste_event, "after tree"}})
    assert PromptBuffer.input_text(editor_state(ctx).workspace.agent_ui) == "Remote draft"

    generation = MingaEditor.State.FileTree.presentation_generation(returned.workspace.file_tree)
    send_gui_action(ctx, {:execute_command, "tree_close:#{generation}"})
    source = send_keys_sync(ctx, "qiLocal <Esc>")
    assert FocusOwner.buffer_edit_target(source) == :document
    assert active_content(ctx) == "Local A file open before Agent starts"
  end

  test "promoting an answered Inline Ask opens its Agent composer", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    send_gui_action(ctx, {:execute_command, "inline_ask"})

    Call.replace_state(ctx.editor, fn state ->
      ask =
        Traditional.State.inline_asks(state.shell_runtime.state)
        |> Map.fetch!(ctx.buffer)
        |> InlineAsk.append_input("What is this file?")
        |> InlineAsk.thinking(self())
        |> InlineAsk.append_response("A journey fixture.")
        |> InlineAsk.answered()

      Traditional.Workflow.install_inline_ask(state, ask)
    end)

    send_keys_async(ctx, "\t")

    assert %{visible?: true, lifecycle: :conversation, prompt: ""} =
             await_conversation(ctx, prompt: "")

    send_keys_async(ctx, "iFollow-up draft<Esc>")
    assert %{visible?: true, prompt: "Follow-up draft"} = agent_chat(ctx)
  end

  # Returns the first committed frame correlated to the final key, not an unrelated redraw.
  defp frame_after_open(ctx, prefix, <<final_key>>) do
    send_keys_async(ctx, prefix)
    seq = System.unique_integer([:positive, :monotonic])
    frame = HeadlessPort.prepare_await(ctx.port, seq)
    send(ctx.editor, {:minga_input, {:key_press, final_key, 0, seq}})

    try do
      assert {:ok, %{agent_chat: chat}} = HeadlessPort.collect_frame(frame)
      chat
    after
      HeadlessPort.cancel_await(ctx.port, frame)
    end
  end

  # Match the requested draft only after the named conversation commits its session arrival.
  defp await_conversation(ctx, expected),
    do: await_conversation(ctx, expected, System.monotonic_time(:millisecond) + wait_timeout())

  defp await_conversation(ctx, expected, deadline) do
    ref = HeadlessPort.prepare_await(ctx.port)
    model = agent_chat(ctx)

    if conversation?(model, expected) do
      HeadlessPort.cancel_await(ctx.port, ref)
      model
    else
      timeout = max(deadline - System.monotonic_time(:millisecond), 0)

      case HeadlessPort.collect_frame(ref, timeout) do
        {:ok, _snapshot} ->
          await_conversation(ctx, expected, deadline)

        {:error, :timeout} ->
          HeadlessPort.cancel_await(ctx.port, ref)

          flunk(
            "No committed Agent conversation matching #{inspect(expected)}; last model: #{inspect(model)}"
          )
      end
    end
  end

  defp conversation?(%{visible?: true, lifecycle: :conversation} = model, expected),
    do: Enum.all?(expected, fn {key, value} -> Map.get(model, key) == value end)

  defp conversation?(_model, _expected), do: false

  defp activate_sidebar_session(ctx, sidebar, session_id) do
    key = "session:#{session_id}"

    assert {row_id, ^key} =
             Enum.find(sidebar.offered_rows, fn {_id, offered} -> offered == key end)

    send_gui_action(ctx, {:surface_action, 7, sidebar.offer, "visit", row_id})
    preview = editor_state(ctx)
    assert SessionsSidebarWorkflow.focused?(preview)
    assert SessionsSidebarWorkflow.state(preview).selected_key == key

    opened = send_keys_sync(ctx, "<CR>")
    refute SessionsSidebarWorkflow.focused?(opened)
    opened
  end

  defp announce_background_session(ctx, extra_opts \\ []) do
    opts =
      Keyword.merge(
        [messages: [{:user, "Inspect the file"}, {:assistant, "Child completed"}]],
        extra_opts
      )

    child = start_supervised!({StubServer, opts})

    handle = Handle.new(session_id: "journey-child", pid: child, task: "Inspect the file")
    send(ctx.editor, {:minga_event, :background_subagent_started, handle})
    _ = editor_state(ctx)
    handle
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
