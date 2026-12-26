defmodule MingaEditor.Commands.ErrorCardTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Commands.ErrorCard
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback
  alias MingaEditor.UI.Notification
  alias MingaEditor.UI.Notification.Action

  defmodule RetryWorker do
    @behaviour MingaEditor.Extension.AsyncJob.Handler

    @impl true
    def run(%{notify: bin, tag: tag}) do
      send(:erlang.binary_to_term(bin), {:error_card_job_ran, tag})
      {:ok, tag}
    end

    @impl true
    def on_result(state, _outcome, _args), do: state
  end

  test "SPC ! r dismisses an error card and submits its {:job, {source, job}} dispatch" do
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

    source = {:extension, :"error_card_retry_#{System.unique_integer([:positive])}"}
    :ok = Minga.Extension.CodeLease.activate_source(source, [RetryWorker])

    on_exit(fn ->
      case Minga.Extension.CodeLease.quiesce_source(source) do
        {:ok, token} -> Minga.Extension.CodeLease.complete_unload(token)
        {:error, _reason} -> :ok
      end
    end)

    base = %EditorState{workspace: %MingaEditor.Session.State{}, effect_scheduler: scheduler}

    {:ok, job} =
      Minga.Extension.InvocationContext.with_source(source, fn ->
        AsyncJob.propose(
          base,
          RetryWorker,
          %{notify: :erlang.term_to_binary(self()), tag: :retried},
          scope: :none
        )
      end)

    action = Action.new(id: "retry", label: "Retry", dispatch: {:job, {source, job}}, letter: "r")
    card = Notification.new(id: "ext:test:fail", level: :error, title: "boom", actions: [action])
    state = %{base | feedback: Feedback.upsert_notification(base.feedback, card)}

    assert ErrorCard.run(state, "o") == state
    assert state.feedback.notifications.items != []

    updated = ErrorCard.run(state, "r")
    assert updated.feedback.notifications.items == []
    assert_receive {:error_card_job_ran, :retried}
  end
end
