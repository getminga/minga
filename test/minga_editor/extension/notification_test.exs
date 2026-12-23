defmodule MingaEditor.Extension.NotificationTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.CodeLease
  alias Minga.Extension.InvocationContext
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.Extension.EventEffect
  alias MingaEditor.Extension.EventEffect.Result, as: EventEffectResult
  alias MingaEditor.Extension.Notification, as: ExtensionNotification
  alias MingaEditor.Extension.SourceFinalizer
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.Frontend
  alias MingaEditor.UI.Notification
  alias MingaEditor.UI.NotificationCenter

  defmodule RetryWorker do
    @behaviour MingaEditor.Extension.AsyncJob.Handler

    @impl true
    def run(%{notify: bin, tag: tag}) do
      send(:erlang.binary_to_term(bin), {:retry_job_ran, tag})
      {:ok, tag}
    end

    @impl true
    def on_result(state, _outcome, _args), do: state
  end

  setup do
    task_supervisor =
      start_supervised!(Supervisor.child_spec({Task.Supervisor, []}, id: make_ref()))

    scheduler =
      start_supervised!(
        Supervisor.child_spec(
          {EffectScheduler, task_supervisor: task_supervisor, observer: self()},
          id: make_ref()
        )
      )

    :ok = EffectScheduler.attach(scheduler, self())

    source_a = {:extension, unique_name(:notif_ext_a)}
    source_b = {:extension, unique_name(:notif_ext_b)}
    :ok = CodeLease.activate_source(source_a, [RetryWorker])
    :ok = CodeLease.activate_source(source_b, [RetryWorker])

    on_exit(fn ->
      quiesce_source(source_a)
      quiesce_source(source_b)
    end)

    state = %EditorState{
      effect_scheduler: scheduler,
      frontend: %Frontend{port_manager: nil},
      workspace: %SessionState{}
    }

    %{
      state: state,
      scheduler: scheduler,
      source_a: source_a,
      source_b: source_b,
      notify: :erlang.term_to_binary(self())
    }
  end

  test "publish/3 requires an extension source", %{state: state} do
    assert_raise ArgumentError, ~r/extension source/, fn ->
      ExtensionNotification.publish(state, "Hello")
    end
  end

  test "publish/3 scopes ids, sets owner_source, and optionally publishes a notice", %{
    state: state,
    source_a: {:extension, name_a} = source_a
  } do
    state =
      InvocationContext.with_source(source_a, fn ->
        ExtensionNotification.publish(state, "Build complete",
          id: :build,
          level: :success,
          body: "All checks passed",
          auto_dismiss_ms: 4_000,
          notice?: true
        )
      end)

    expected_id = "ext:#{name_a}:build"

    assert %Notification{} =
             notification = NotificationCenter.find(state.feedback.notifications, expected_id)

    assert notification.owner_source == source_a
    assert notification.level == :success
    assert notification.title == "Build complete"
    assert notification.body == "All checks passed"
    assert notification.source == Atom.to_string(name_a)
    assert notification.auto_dismiss_ms == 4_000
    assert NoticeWorkflow.message(state) == "Build complete"
  end

  test "publish/3 validates {:job, proposal} ownership and GuiActionHandler dispatches it", %{
    state: state,
    scheduler: scheduler,
    source_a: {:extension, name_a} = source_a,
    source_b: source_b,
    notify: notify
  } do
    {:ok, job_a} =
      InvocationContext.with_source(source_a, fn ->
        AsyncJob.propose(state, RetryWorker, %{notify: notify, tag: :retried},
          key: :retry,
          scope: :none
        )
      end)

    assert_raise ArgumentError, ~r/current extension source/, fn ->
      InvocationContext.with_source(source_b, fn ->
        ExtensionNotification.publish(state, "Oops",
          id: :bad,
          actions: [%{id: :retry, label: "Retry", dispatch: {:job, job_a}}]
        )
      end)
    end

    assert_raise ArgumentError, ~r/invalid notification job action/, fn ->
      InvocationContext.with_source(source_a, fn ->
        ExtensionNotification.publish(state, "Oops",
          id: :bad2,
          actions: [%{id: :retry, label: "Retry", dispatch: {:job, :not_a_job}}]
        )
      end)
    end

    state =
      InvocationContext.with_source(source_a, fn ->
        ExtensionNotification.publish(state, "Sync failed",
          id: :sync,
          level: :error,
          actions: [%{id: :retry, label: "Retry", dispatch: {:job, job_a}}]
        )
      end)

    scoped_id = "ext:#{name_a}:sync"
    updated = GuiActionHandler.dispatch(state, {:notification_action, scoped_id, "retry"})

    assert NotificationCenter.find(updated.feedback.notifications, scoped_id) == nil
    assert_receive {:retry_job_ran, :retried}

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{handler: AsyncJob}, value: {:completed, :retried}} =
                      outcome}

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    EffectScheduler.finalize(scheduler, outcome)
  end

  test "dismiss/2 removes only the caller's scoped notification", %{
    state: state,
    source_a: {:extension, name_a} = source_a,
    source_b: {:extension, name_b} = source_b
  } do
    state =
      InvocationContext.with_source(source_a, fn ->
        ExtensionNotification.publish(state, "A notice", id: :same)
      end)

    state =
      InvocationContext.with_source(source_b, fn ->
        ExtensionNotification.publish(state, "B notice", id: :same)
      end)

    state =
      InvocationContext.with_source(source_a, fn ->
        ExtensionNotification.dismiss(state, :same)
      end)

    assert NotificationCenter.find(state.feedback.notifications, "ext:#{name_a}:same") == nil
    assert NotificationCenter.find(state.feedback.notifications, "ext:#{name_b}:same") != nil
  end

  test "SourceFinalizer.finalize/2 removes only the unloaded source's notifications", %{
    state: state,
    source_a: {:extension, name_a} = source_a,
    source_b: {:extension, name_b} = source_b
  } do
    core_notification = Notification.new(id: "core:info", level: :info, title: "Core notice")
    state = %{state | feedback: Feedback.upsert_notification(state.feedback, core_notification)}

    state =
      InvocationContext.with_source(source_a, fn ->
        ExtensionNotification.publish(state, "A notice", id: :one)
      end)

    state =
      InvocationContext.with_source(source_b, fn ->
        ExtensionNotification.publish(state, "B notice", id: :one)
      end)

    assert {:ok, finalized} = SourceFinalizer.finalize(state, source_a)

    assert NotificationCenter.find(finalized.feedback.notifications, "ext:#{name_a}:one") == nil
    assert NotificationCenter.find(finalized.feedback.notifications, "ext:#{name_b}:one") != nil
    assert NotificationCenter.find(finalized.feedback.notifications, "core:info") != nil
  end

  test "publish/3 schedules auto_dismiss_ms on native_gui backend and invalid values raise", %{
    state: state,
    source_a: {:extension, name_a} = source_a
  } do
    gui_state = %{state | frontend: %Frontend{port_manager: nil, backend: :native_gui}}

    assert_raise ArgumentError, ~r/auto_dismiss_ms/, fn ->
      InvocationContext.with_source(source_a, fn ->
        ExtensionNotification.publish(gui_state, "Bad", auto_dismiss_ms: -1)
      end)
    end

    assert_raise ArgumentError, ~r/auto_dismiss_ms/, fn ->
      InvocationContext.with_source(source_a, fn ->
        ExtensionNotification.publish(gui_state, "Bad", auto_dismiss_ms: :soon)
      end)
    end

    updated =
      InvocationContext.with_source(source_a, fn ->
        ExtensionNotification.publish(gui_state, "Fading",
          id: :fade,
          level: :info,
          auto_dismiss_ms: 50
        )
      end)

    scoped_id = "ext:#{name_a}:fade"
    notification = NotificationCenter.find(updated.feedback.notifications, scoped_id)
    assert is_reference(notification.dismiss_ref)
    dismiss_ref = notification.dismiss_ref

    assert_receive {:dismiss_notification, ^scoped_id, ^dismiss_ref}

    dismissed = Feedback.dismiss_notification(updated.feedback, scoped_id, dismiss_ref)
    assert NotificationCenter.find(dismissed.notifications, scoped_id) == nil
  end

  test "EventEffect.apply/2 re-schedules auto_dismiss_ms on the editor process after worker commit",
       %{
         state: state,
         source_a: {:extension, name_a} = source_a
       } do
    gui_state = %{state | frontend: %Frontend{port_manager: nil, backend: :native_gui}}
    scoped_id = "ext:#{name_a}:worker_fade"

    {candidate, worker_ref} =
      Task.async(fn ->
        published =
          InvocationContext.with_source(source_a, fn ->
            ExtensionNotification.publish(gui_state, "From worker",
              id: :worker_fade,
              level: :success,
              auto_dismiss_ms: 50
            )
          end)

        ref = NotificationCenter.find(published.feedback.notifications, scoped_id).dismiss_ref
        {published, ref}
      end)
      |> Task.await()

    request = EventEffect.request(gui_state, {:buffer_saved, self()})

    outcome =
      Outcome.completed(request, %EventEffectResult{
        status: :handled,
        state: candidate,
        jobs: [],
        failures: []
      })

    {committed, _outcome} = EventEffect.apply(gui_state, outcome)
    committed_notification = NotificationCenter.find(committed.feedback.notifications, scoped_id)
    assert is_reference(committed_notification.dismiss_ref)
    assert committed_notification.dismiss_ref != worker_ref
    committed_ref = committed_notification.dismiss_ref

    assert_receive {:dismiss_notification, ^scoped_id, ^committed_ref}
    dismissed = Feedback.dismiss_notification(committed.feedback, scoped_id, committed_ref)
    assert NotificationCenter.find(dismissed.notifications, scoped_id) == nil
  end

  test "publish/3 routes :error notifications through Handlers.Notifications with Messages action",
       %{
         state: state,
         source_a: {:extension, name_a} = source_a
       } do
    updated =
      InvocationContext.with_source(source_a, fn ->
        ExtensionNotification.publish(state, "Sync failed",
          id: :err_card,
          level: :error,
          body: "Connection refused"
        )
      end)

    scoped_id = "ext:#{name_a}:err_card"
    notification = NotificationCenter.find(updated.feedback.notifications, scoped_id)
    assert notification.owner_source == source_a
    assert notification.message == "Sync failed: Connection refused"

    assert Enum.any?(
             notification.actions,
             &(&1.id == MingaEditor.UI.Notification.Action.messages_id())
           )
  end

  defp quiesce_source(source) do
    case CodeLease.quiesce_source(source) do
      {:ok, token} -> CodeLease.complete_unload(token)
      _other -> :ok
    end
  end

  defp unique_name(prefix),
    do: String.to_atom("#{prefix}_#{System.unique_integer([:positive])}")
end
