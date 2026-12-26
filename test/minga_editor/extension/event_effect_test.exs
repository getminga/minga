defmodule MingaEditor.Extension.EventEffectTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.ArtifactAdmission
  alias Minga.Extension.ArtifactGenerationState
  alias Minga.Extension.CallbackRegistry
  alias Minga.Extension.CodeLease
  alias Minga.Test.Call
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Extension.EventEffect.Result
  alias MingaEditor.Extension.EventEffect
  alias MingaEditor.Extension.EventWorkflow
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Frontend
  alias MingaEditor.State.Render, as: RenderState
  alias MingaEditor.Test.ExtensionBlockingEventHandler, as: BlockingHandler

  setup do
    registry = unique_name(:callback_registry)
    admission = unique_name(:callback_admission)
    generation = unique_name(:callback_generation)
    persistence_key = {__MODULE__, make_ref()}
    code_lease = unique_name(:callback_code_admission)

    start_supervised!({CallbackRegistry, name: registry})

    start_supervised!(
      {ArtifactGenerationState, name: generation, persistence_key: persistence_key}
    )

    start_supervised!({ArtifactAdmission, name: admission, state_owner: generation})
    start_supervised!({CodeLease, name: code_lease})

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
    source = register_handler(registry, admission, code_lease)

    state = %EditorState{
      effect_scheduler: scheduler,
      frontend: %Frontend{port_manager: nil},
      workspace: %SessionState{}
    }

    on_exit(fn -> ArtifactGenerationState.reset_for_test(persistence_key) end)

    %{
      registry: registry,
      code_lease: code_lease,
      scheduler: scheduler,
      source: source,
      state: state
    }
  end

  test "blocking callbacks run off the caller and commit against the exact snapshot", ctx do
    token = make_ref()

    returned =
      EventWorkflow.dispatch(
        ctx.state,
        {:editor_action, :block, {self(), token}},
        callback_registry: ctx.registry,
        callback_admission: ctx.code_lease
      )

    assert returned == ctx.state

    assert_receive {:effect_lifecycle,
                    %Outcome{
                      value: :running,
                      request: %{id: request_id, effect: %EventEffect{}}
                    }}

    assert_receive {:extension_callback_entered, ^token, worker}
    refute worker == self()
    send(worker, {:release_extension_callback, token})

    outcome = receive_outcome(ctx.scheduler, request_id, :completed)

    assert {:completed, %Result{status: :handled, state: :base, failures: []}} = outcome.value

    assert :ok = EffectScheduler.claim(ctx.scheduler, outcome)

    assert {state, %Outcome{value: {:completed, _result}} = applied} =
             EventEffect.apply(ctx.state, outcome)

    assert state == ctx.state
    EffectScheduler.finalize(ctx.scheduler, applied)
  end

  test "a changed callback candidate commits through the compact result", ctx do
    theme = MingaEditor.UI.Theme.get!(:astrodark)
    expected = EditorState.apply_theme(ctx.state, theme)
    refute expected == ctx.state

    EventWorkflow.dispatch(ctx.state, {:editor_action, :theme, theme},
      callback_registry: ctx.registry,
      callback_admission: ctx.code_lease
    )

    assert_receive {:effect_lifecycle, %Outcome{value: :running, request: %{id: request_id}}}

    outcome = receive_outcome(ctx.scheduler, request_id, :completed)
    assert :ok = EffectScheduler.claim(ctx.scheduler, outcome)

    assert {^expected, %Outcome{value: {:completed, _}} = applied} =
             EventEffect.apply(ctx.state, outcome)

    EffectScheduler.finalize(ctx.scheduler, applied)
  end

  test "render and invoking key history do not invalidate a callback, but newer input does",
       ctx do
    render = RenderState.append_message(ctx.state.render, "render advanced", :info, :editor)
    current = %{ctx.state | render: render}
    candidate = EditorState.apply_theme(ctx.state, MingaEditor.UI.Theme.get!(:astrodark))

    history =
      MingaEditor.KeystrokeHistory.record(
        current.interaction.keystroke_history,
        %MingaEditor.KeystrokeHistory.Entry{
          key: {?p, 0},
          mode_before: :normal,
          mode_after: :normal,
          timestamp: 1
        }
      )

    interaction =
      MingaEditor.State.Interaction.accept_keystroke_history(current.interaction, history)

    current = %{current | interaction: interaction}

    assert {:ok, accepted} =
             EditorState.accept_extension_event_result(current, ctx.state, candidate)

    assert accepted.interaction.keystroke_history == history

    assert :stale =
             EditorState.accept_extension_event_result(
               %{current | interaction: MingaEditor.State.Interaction.admit(interaction)},
               ctx.state,
               candidate
             )

    assert accepted.render == render
    assert accepted.appearance == candidate.appearance
  end

  test "failing unload callbacks complete the deferred Editor reply with an error", ctx do
    {:ok, token} = CodeLease.quiesce_source(ctx.source, server: ctx.code_lease)
    reply_tag = make_ref()

    context = %{
      token: token,
      callback_registry: ctx.registry,
      callback_admission: ctx.code_lease
    }

    assert {:noreply, state} =
             MingaEditor.handle_cast(
               {:unload_extension_source_request, ctx.source, context, {self(), reply_tag}},
               ctx.state
             )

    assert_receive {:effect_lifecycle,
                    %Outcome{
                      value: :running,
                      request: %{id: request_id, source: nil, resource: resource}
                    }}

    assert resource == {:extension_editor_unload, ctx.source}
    outcome = receive_outcome(ctx.scheduler, request_id, :completed)
    assert :ok = EffectScheduler.claim(ctx.scheduler, outcome)

    assert {:completed,
            %Result{
              status: :callback_failed,
              failures: [failure],
              state: :base
            }} = outcome.value

    assert {^state, %Outcome{value: {:completed, _result}} = applied} =
             EventEffect.apply(state, outcome)

    assert EventEffect.render?(applied)
    EffectScheduler.finalize(ctx.scheduler, applied)

    assert_receive {:extension_source_finalized, ^reply_tag, {:error, [^failure]}}
  end

  test "a callback result cannot overwrite newer Editor state", ctx do
    token = make_ref()

    _state =
      EventWorkflow.dispatch(
        ctx.state,
        {:editor_action, :block, {self(), token}},
        callback_registry: ctx.registry,
        callback_admission: ctx.code_lease
      )

    assert_receive {:effect_lifecycle, %Outcome{value: :running, request: %{id: request_id}}}

    assert_receive {:extension_callback_entered, ^token, worker}
    current = EditorState.apply_theme(ctx.state, MingaEditor.UI.Theme.get!(:astrodark))
    refute current == ctx.state
    send(worker, {:release_extension_callback, token})

    outcome = receive_outcome(ctx.scheduler, request_id, :completed)
    assert :ok = EffectScheduler.claim(ctx.scheduler, outcome)

    assert {^current, %Outcome{value: {:stale, :editor_state_changed}} = applied} =
             EventEffect.apply(current, outcome)

    EffectScheduler.finalize(ctx.scheduler, applied)
  end

  test "a callback that never returns times out without holding its code lease", ctx do
    token = make_ref()

    _state =
      EventWorkflow.dispatch(
        ctx.state,
        {:editor_action, :block, {self(), token}},
        callback_registry: ctx.registry,
        callback_admission: ctx.code_lease,
        timeout_ms: 500
      )

    assert_receive {:effect_lifecycle, %Outcome{value: :running, request: %{id: request_id}}}

    assert_receive {:extension_callback_entered, ^token, _worker}
    outcome = receive_outcome(ctx.scheduler, request_id, :failed)
    assert :ok = EffectScheduler.claim(ctx.scheduler, outcome)

    assert {state, %Outcome{value: {:failed, _reason}} = applied} =
             EventEffect.apply(ctx.state, outcome)

    assert state == ctx.state
    EffectScheduler.finalize(ctx.scheduler, applied)
    _lease_state = Call.state(ctx.code_lease)
    assert CodeLease.active_leases(server: ctx.code_lease, source: ctx.source) == []
  end

  defp register_handler(registry, admission, code_lease) do
    source = {:extension, unique_name(:event_source)}

    {:ok, claim} =
      ArtifactAdmission.claim_source_modules(
        source,
        [BlockingHandler],
        :crypto.hash(:sha256, inspect({source, BlockingHandler})),
        server: admission,
        trusted_application: :minga
      )

    :ok = ArtifactAdmission.commit_attempt(claim, server: admission)
    :ok = CodeLease.activate_source(source, [BlockingHandler], server: code_lease)

    :ok =
      CallbackRegistry.register_extension(
        elem(source, 1),
        [{BlockingHandler, [:editor_action, :source_unload], []}],
        registry: registry,
        artifact_admission: admission
      )

    source
  end

  defp receive_outcome(scheduler, request_id, status) do
    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{id: ^request_id}, value: {^status, _payload}} = outcome}

    outcome
  end

  defp unique_name(prefix),
    do: String.to_atom("#{prefix}_#{System.unique_integer([:positive])}")
end
