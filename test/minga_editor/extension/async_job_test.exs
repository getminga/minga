defmodule MingaEditor.Extension.AsyncJobTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Command
  alias Minga.Extension.ArtifactAdmission
  alias Minga.Extension.ArtifactGenerationState
  alias Minga.Extension.CallbackRegistry
  alias Minga.Extension.CodeLease
  alias Minga.Extension.InvocationContext
  alias MingaEditor.Commands
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.Extension.EditorAPI
  alias MingaEditor.Extension.EventDispatchResult
  alias MingaEditor.Extension.EventDispatcher
  alias MingaEditor.Extension.EventEffect
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.FileTree
  alias MingaEditor.State.Frontend
  alias MingaEditor.Test.ExtensionEventHandlerOne, as: HandlerOne
  alias MingaEditor.Test.ExtensionEventHandlerTwo, as: HandlerTwo

  defmodule TestWorker do
    @behaviour MingaEditor.Extension.AsyncJob.Handler

    @impl true
    def run(%{notify: bin, tag: tag} = args) do
      notify = :erlang.binary_to_term(bin)
      send(notify, {:async_job_ran, tag, self()})

      if Map.get(args, :block?, false) do
        receive do
          {:release, ^tag} -> {:ok, Map.get(args, :result, tag)}
        end
      else
        case Map.get(args, :error) do
          nil -> {:ok, Map.get(args, :result, tag)}
          reason -> {:error, reason}
        end
      end
    end

    @impl true
    def on_start(state, %{notify: bin, tag: tag}) do
      send(:erlang.binary_to_term(bin), {:async_job_started, tag})
      EditorAPI.notice(state, "Started #{inspect(tag)}")
    end

    @impl true
    def on_result(state, outcome, %{notify: bin, tag: tag}) do
      send(:erlang.binary_to_term(bin), {:async_job_result, tag, outcome})
      EditorAPI.notice(state, "Finished #{inspect(tag)}")
    end

    @impl true
    def on_stale(state, reason, %{notify: bin, tag: tag}) do
      send(:erlang.binary_to_term(bin), {:async_job_stale, tag, reason})
      EditorAPI.notice(state, "Stale #{inspect(tag)}: #{reason}")
    end
  end

  defmodule MinimalWorker do
    @behaviour MingaEditor.Extension.AsyncJob.Handler

    @impl true
    def run(value), do: {:ok, value}

    @impl true
    def on_result(state, _outcome, _args), do: state
  end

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

    source = {:extension, unique_name(:async_source)}
    :ok = CodeLease.activate_source(source, [TestWorker, MinimalWorker])

    other_source = {:extension, unique_name(:other_source)}
    :ok = CodeLease.activate_source(other_source, [TestWorker])

    on_exit(fn ->
      ArtifactGenerationState.reset_for_test(persistence_key)
      quiesce_source(source)
      quiesce_source(other_source)
    end)

    state = %EditorState{
      effect_scheduler: scheduler,
      frontend: %Frontend{port_manager: nil},
      workspace: %SessionState{}
    }

    %{
      state: state,
      scheduler: scheduler,
      registry: registry,
      admission: admission,
      code_lease: code_lease,
      source: source,
      other_source: other_source,
      notify: :erlang.term_to_binary(self())
    }
  end

  test "propose/4 validates source, arguments, keys, and options", ctx do
    assert {:error, :source_unavailable} = AsyncJob.propose(ctx.state, TestWorker, %{ok: true})

    InvocationContext.with_source(ctx.source, fn ->
      assert {:error, :invalid_arguments} = AsyncJob.propose(ctx.state, TestWorker, self())

      assert {:error, :invalid_arguments} =
               AsyncJob.propose(ctx.state, TestWorker, %{ok: true}, key: self())

      assert {:error, :invalid_options} =
               AsyncJob.propose(ctx.state, TestWorker, %{ok: true}, policy: :bogus)

      assert {:error, :invalid_options} =
               AsyncJob.propose(ctx.state, TestWorker, %{ok: true}, scope: :bogus)

      assert {:error, :invalid_options} =
               AsyncJob.propose(ctx.state, TestWorker, %{ok: true}, timeout_ms: 0)

      assert {:error, :invalid_options} =
               AsyncJob.propose(ctx.state, TestWorker, %{ok: true}, timeout_ms: 300_001)

      assert {:error, :invalid_options} =
               AsyncJob.propose(ctx.state, TestWorker, %{ok: true}, busy_message: :not_binary)

      assert {:error, :invalid_options} =
               AsyncJob.propose(ctx.state, TestWorker, %{ok: true}, activity: "not_an_atom")

      assert {:ok, _} =
               AsyncJob.propose(ctx.state, TestWorker, %{ok: true},
                 key: {:k, 1},
                 policy: {:fifo, 2},
                 scope: :workspace,
                 timeout_ms: 10_000,
                 busy_message: "Busy",
                 activity: :git_syncing
               )

      assert {:ok, _} =
               AsyncJob.propose(ctx.state, TestWorker, %{ok: true}, policy: :latest_wins)

      assert {:ok, _} =
               AsyncJob.propose(ctx.state, TestWorker, %{ok: true}, policy: {:coalescing, 4})
    end)
  end

  test "submit/3 executes run/1 off-thread and invokes on_start/2 and on_result/3", ctx do
    args = %{notify: ctx.notify, tag: :happy, result: :done}

    {:ok, job} =
      InvocationContext.with_source(ctx.source, fn ->
        AsyncJob.propose(ctx.state, TestWorker, args, key: :happy, scope: :workspace)
      end)

    state = AsyncJob.submit(ctx.state, ctx.source, job)

    assert_receive {:effect_lifecycle,
                    %Outcome{value: :running, request: %{handler: AsyncJob}} = running}

    {state, _} = AsyncJob.apply(state, running)
    assert_receive {:async_job_started, :happy}
    assert NoticeWorkflow.message(state) == "Started :happy"

    assert_receive {:async_job_ran, :happy, worker}
    refute worker == self()

    scheduler = ctx.scheduler

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{handler: AsyncJob}, value: {:completed, :done}} = outcome}

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    {state, applied} = AsyncJob.apply(state, outcome)
    assert_receive {:async_job_result, :happy, {:completed, :done}}
    assert NoticeWorkflow.message(state) == "Finished :happy"
    assert AsyncJob.render?(applied)
    EffectScheduler.finalize(scheduler, applied)
  end

  test "submit/3 rejects a job owned by another extension source", ctx do
    args = %{notify: ctx.notify, tag: :foreign}

    {:ok, job} =
      InvocationContext.with_source(ctx.source, fn ->
        AsyncJob.propose(ctx.state, TestWorker, args)
      end)

    state = AsyncJob.submit(ctx.state, ctx.other_source, job)
    assert NoticeWorkflow.message(state) == "Async job does not belong to this extension"
    refute_received {:async_job_ran, :foreign, _}
  end

  test "stale delivery invokes on_stale/3 and marks outcome stale when scope changes", ctx do
    buf1 = start_supervised!({Buffer, content: "one"})
    buf2 = start_supervised!(Supervisor.child_spec({Buffer, content: "two"}, id: :buf2))
    {state, _reg} = EditorState.register_buffer(ctx.state, buf1, :open)
    args = %{notify: ctx.notify, tag: :buf_scoped}

    {:ok, job} =
      InvocationContext.with_source(ctx.source, fn ->
        AsyncJob.propose(state, TestWorker, args, scope: :active_buffer, key: :buf_scoped)
      end)

    state = AsyncJob.submit(state, ctx.source, job)
    assert_receive {:async_job_ran, :buf_scoped, _worker}

    scheduler = ctx.scheduler

    assert_receive {:effect_result, ^scheduler, %Outcome{request: %{handler: AsyncJob}} = outcome}

    {changed, _reg} = EditorState.register_buffer(state, buf2, :open)
    assert :ok = EffectScheduler.claim(scheduler, outcome)

    assert {updated, %Outcome{value: {:stale, :scope_changed}} = stale} =
             AsyncJob.apply(changed, outcome)

    assert_receive {:async_job_stale, :buf_scoped, :scope_changed}
    refute_received {:async_job_result, :buf_scoped, _}
    assert NoticeWorkflow.message(updated) == "Stale :buf_scoped: scope_changed"
    assert AsyncJob.render?(stale)
    EffectScheduler.finalize(scheduler, stale)
  end

  test "scope :none delivers even after workspace and buffer changes", ctx do
    args = %{notify: ctx.notify, tag: :global}

    {:ok, job} =
      InvocationContext.with_source(ctx.source, fn ->
        AsyncJob.propose(ctx.state, TestWorker, args, scope: :none, key: :global)
      end)

    state = AsyncJob.submit(ctx.state, ctx.source, job)
    assert_receive {:async_job_ran, :global, _worker}

    scheduler = ctx.scheduler

    assert_receive {:effect_result, ^scheduler, %Outcome{request: %{handler: AsyncJob}} = outcome}

    tree = FileTree.set_project_root(state.workspace.file_tree, "/changed/root")
    changed = %{state | workspace: SessionState.set_file_tree(state.workspace, tree)}

    assert :ok = EffectScheduler.claim(scheduler, outcome)

    assert {_updated, %Outcome{value: {:completed, :global}} = done} =
             AsyncJob.apply(changed, outcome)

    assert_receive {:async_job_result, :global, {:completed, :global}}
    EffectScheduler.finalize(scheduler, done)
  end

  test "MinimalWorker without on_stale leaves state unchanged when stale", ctx do
    {:ok, job} =
      InvocationContext.with_source(ctx.source, fn ->
        AsyncJob.propose(ctx.state, MinimalWorker, :payload, scope: :workspace, key: :minimal)
      end)

    state = AsyncJob.submit(ctx.state, ctx.source, job)
    scheduler = ctx.scheduler

    assert_receive {:effect_result, ^scheduler, %Outcome{request: %{handler: AsyncJob}} = outcome}

    tree = FileTree.set_project_root(state.workspace.file_tree, "/other")
    changed = %{state | workspace: SessionState.set_file_tree(state.workspace, tree)}

    assert :ok = EffectScheduler.claim(scheduler, outcome)

    assert {^changed, %Outcome{value: {:stale, :scope_changed}} = stale} =
             AsyncJob.apply(changed, outcome)

    EffectScheduler.finalize(scheduler, stale)
  end

  test "single_flight rejects concurrent duplicate job with busy_message and cancel/2 cancels it",
       ctx do
    args = %{notify: ctx.notify, tag: :slow, block?: true}

    {:ok, job} =
      InvocationContext.with_source(ctx.source, fn ->
        AsyncJob.propose(ctx.state, TestWorker, args,
          key: :slow_key,
          policy: :single_flight,
          busy_message: "Already scanning"
        )
      end)

    state = AsyncJob.submit(ctx.state, ctx.source, job)
    assert_receive {:async_job_ran, :slow, _worker}

    busy = AsyncJob.submit(state, ctx.source, job)
    assert NoticeWorkflow.message(busy) == "Already scanning"

    assert :ok =
             InvocationContext.with_source(ctx.source, fn ->
               AsyncJob.cancel(state, :slow_key)
             end)

    assert_receive {:effect_terminal,
                    %Outcome{
                      request: %{handler: AsyncJob},
                      value: {:canceled, :resource_canceled}
                    }}
  end

  test "propose/4 forwards :activity to Effect.Request and EffectScheduler.active_activity?/2",
       ctx do
    args = %{notify: ctx.notify, tag: :activity_job, block?: true}

    {:ok, job} =
      InvocationContext.with_source(ctx.source, fn ->
        AsyncJob.propose(ctx.state, TestWorker, args,
          key: :activity_key,
          scope: :none,
          activity: :git_syncing
        )
      end)

    state = AsyncJob.submit(ctx.state, ctx.source, job)
    assert_receive {:async_job_ran, :activity_job, _worker}
    assert EffectScheduler.active_activity?(ctx.scheduler, :git_syncing)
    refute EffectScheduler.active_activity?(ctx.scheduler, :other_activity)

    assert :ok =
             InvocationContext.with_source(ctx.source, fn ->
               AsyncJob.cancel(state, :activity_key)
             end)

    assert_receive {:effect_terminal,
                    %Outcome{
                      request: %{handler: AsyncJob, activity: :git_syncing},
                      value: {:canceled, :resource_canceled}
                    }}
  end

  test "EventDispatcher and EventEffect schedule AsyncJob from :editor_action and :buffer_saved fan-out",
       ctx do
    source_one = register_event_handler(ctx, HandlerOne, [:editor_action, :buffer_saved], 20)
    source_two = register_event_handler(ctx, HandlerTwo, [:buffer_saved], 10)
    on_exit(fn -> quiesce_source(source_one) end)
    on_exit(fn -> quiesce_source(source_two) end)

    args = %{notify: ctx.notify, tag: :from_action}

    Process.put({HandlerOne, :callback}, fn
      state, {:editor_action, :run_async, action_args} ->
        {:ok, job} =
          AsyncJob.propose(state, TestWorker, action_args, scope: :none, key: action_args.tag)

        {:schedule, state, job}

      state, {:buffer_saved, _buffer} ->
        {:ok, job} =
          AsyncJob.propose(state, TestWorker, %{notify: ctx.notify, tag: :from_save_1},
            scope: :none,
            key: :from_save_1
          )

        {:schedule, state, job}

      _state, _event ->
        :not_matched
    end)

    Process.put({HandlerTwo, :callback}, fn
      state, {:buffer_saved, _buffer} ->
        {:ok, job} =
          AsyncJob.propose(state, TestWorker, %{notify: ctx.notify, tag: :from_save_2},
            scope: :none,
            key: :from_save_2
          )

        {:schedule, state, job}

      _state, _event ->
        :not_matched
    end)

    action_result =
      EventDispatcher.dispatch(
        ctx.state,
        {:editor_action, :run_async, args},
        ctx.registry,
        ctx.code_lease
      )

    assert %EventDispatchResult{status: :handled, jobs: [{^source_one, %AsyncJob{}}]} =
             action_result

    save_result =
      EventDispatcher.dispatch(ctx.state, {:buffer_saved, self()}, ctx.registry, ctx.code_lease)

    assert %EventDispatchResult{
             status: :handled,
             jobs: [{^source_one, %AsyncJob{}}, {^source_two, %AsyncJob{}}]
           } = save_result

    effect_result = MingaEditor.Extension.EventEffect.Result.from_dispatch(save_result, ctx.state)
    request = EventEffect.request(ctx.state, {:buffer_saved, self()})
    outcome = Outcome.completed(request, effect_result)

    {_state, _committed} = EventEffect.apply(ctx.state, outcome)

    assert_receive {:async_job_ran, :from_save_1, _}
    assert_receive {:async_job_ran, :from_save_2, _}
  end

  test "Commands normalizes {:schedule, state, async_job} from a registered extension command",
       ctx do
    command_name = unique_name(:async_cmd)
    source = ctx.source
    notify = ctx.notify

    command = %Command{
      name: command_name,
      description: "Schedule async job",
      scope: :editor,
      execute: fn state ->
        result =
          InvocationContext.with_source(source, fn ->
            {:ok, job} =
              AsyncJob.propose(state, TestWorker, %{notify: notify, tag: :from_cmd},
                key: :from_cmd,
                scope: :none
              )

            {:schedule, state, job}
          end)

        {:extension_callback, source, TestWorker, :run, {:ok, result}}
      end
    }

    assert :ok =
             Minga.Command.Registry.register_command(
               Minga.Command.Registry,
               source,
               command
             )

    on_exit(fn -> Minga.Command.Registry.unregister_source(source) end)

    _state = Commands.execute(ctx.state, command_name)
    assert_receive {:async_job_ran, :from_cmd, _}
  end

  defp register_event_handler(ctx, module, events, priority) do
    name = unique_name(:event_ext)
    source = {:extension, name}

    {:ok, claim} =
      ArtifactAdmission.claim_source_modules(
        source,
        [module],
        :crypto.hash(:sha256, inspect({source, module})),
        server: ctx.admission,
        trusted_application: :minga
      )

    :ok = ArtifactAdmission.commit_attempt(claim, server: ctx.admission)
    :ok = CodeLease.activate_source(source, [module], server: ctx.code_lease)
    :ok = CodeLease.activate_source(source, [module, TestWorker])

    :ok =
      CallbackRegistry.register_extension(name, [{module, events, [priority: priority]}],
        registry: ctx.registry,
        artifact_admission: ctx.admission
      )

    source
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
