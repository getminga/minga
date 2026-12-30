defmodule MingaAgent.SessionStartOffPathTest do
  @moduledoc """
  Session start work that must stay off every Editor-facing path (#3934 AC 3, 6, 7).
  """

  # Serial: the trace tests install global Erlang call-trace patterns.
  use ExUnit.Case, async: false

  alias Minga.Config.Options
  alias Minga.Test.Call
  alias Minga.Test.StubProvider
  alias MingaAgent.Config, as: AgentConfig
  alias MingaAgent.Credentials.Snapshot
  alias MingaAgent.EventLog
  alias MingaAgent.Hooks.Registry, as: HookRegistry
  alias MingaAgent.ModelResolver
  alias MingaAgent.Session
  alias MingaAgent.Test.NullEventLogBackend

  # The hook and its gate outlast the test's metadata call, so a session that blocked on the hook fails that call
  # instead of answering once the hook gives up.
  @hook_guard_ms 60_000

  defmodule TestHooks do
    @moduledoc false

    @spec block_start(map()) :: :allow
    def block_start(%{"session_id" => receiver}) do
      # The test's session ID carries the reply address, so no other test can receive this signal.
      owner = receiver |> String.to_charlist() |> :erlang.list_to_pid()
      ref = Process.monitor(owner)
      send(owner, {:hook_started, self()})

      receive do
        :release -> :allow
        {:DOWN, ^ref, :process, ^owner, _reason} -> :allow
      end
    end

    @spec veto_prompt(map()) :: {:veto, String.t()}
    def veto_prompt(_payload), do: {:veto, "Rejected by the session's Options hook"}
  end

  describe "session start" do
    @tag :tmp_dir
    test "private hooks run without holding initial subscribers or the session mailbox", %{
      tmp_dir: dir
    } do
      token = make_ref()
      options = start_supervised!({Options, name: nil, events_registry: nil})
      registry = start_supervised!({HookRegistry, name: nil})
      hook_tasks = start_supervised!(Task.Supervisor)

      journal =
        start_supervised!(
          {EventLog,
           name: nil,
           db_dir: dir,
           health_check: :none,
           retention_sweep?: false,
           store_backend: NullEventLogBackend}
        )

      assert :ok =
               HookRegistry.register_many(
                 :config,
                 [
                   {:session_start,
                    [module: TestHooks, function: :block_start, timeout_ms: @hook_guard_ms]}
                 ],
                 server: registry
               )

      assert {:ok, _hooks} =
               Options.set(options, :agent_hooks, [
                 %{event: :user_prompt_submit, module: TestHooks, function: :veto_prompt}
               ])

      session =
        start_supervised!(
          {Session,
           provider: StubProvider,
           options_server: options,
           hook_registry: registry,
           hook_task_supervisor: hook_tasks,
           event_log_server: journal,
           events_registry: nil,
           credentials_snapshot_fn: fn -> Snapshot.new(%{}, nil) end,
           idle_gc_timeout_ms: 0,
           persist?: false,
           recover_interrupted_work?: false,
           start_job_owner?: false,
           session_id: self() |> :erlang.pid_to_list() |> List.to_string(),
           subscribers: [{self(), []}],
           start_token: token}
        )

      # The attach acknowledgement is the first event in the session's order.
      assert_receive {:agent_event, ^session, first}
      assert first == {:session_start_attached, token}

      assert_receive {:hook_started, hook}

      # While the hook is still running, the session answers calls and has
      # already broadcast that its provider is ready.
      assert %MingaAgent.SessionMetadata{} = GenServer.call(session, :metadata, Call.timeout())
      assert_receive {:agent_event, ^session, {:connection_changed, %{provider_phase: :running}}}

      assert {:error, {:hook_veto, reason}} =
               Session.send_prompt(session, "Do not send this", Call.timeout())

      assert reason =~ "Rejected by the session's Options hook"
      send(hook, :release)
    end
  end

  describe "repeated catalog work" do
    test "session model resolution reuses the cached catalog index" do
      _catalog = LLMDB.providers()
      resolve = fn -> ModelResolver.resolve("unknown", resolver_opts()) end
      _warm = resolve.()

      {_result, calls} = trace_local({ModelResolver, :catalog_index, 1}, resolve)
      assert calls == []
    end

    test "hook dispatch reads the hook list without resolving a model" do
      options = start_supervised!({Options, name: nil, events_registry: nil})
      registry = start_supervised!({HookRegistry, name: nil})

      {_hooks, calls} =
        trace_local({ModelResolver, :_, :_}, fn ->
          AgentConfig.agent_hooks(options, registry)
        end)

      assert calls == []
    end
  end

  @spec resolver_opts() :: keyword()
  defp resolver_opts do
    [
      config: %AgentConfig{},
      credential_snapshot: Snapshot.new(%{"openai" => :env}, nil),
      backend_spec: MingaAgent.ProviderResolver.resolve(:native).spec
    ]
  end

  @spec trace_local({module(), atom(), atom() | non_neg_integer()}, (-> result)) ::
          {result, [tuple()]}
        when result: var
  defp trace_local({module, _function, _arity} = pattern, operation) do
    {:module, ^module} = Code.ensure_loaded(module)
    :erlang.trace_pattern(pattern, true, [:local])
    tracer = spawn_link(fn -> collect([]) end)
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    try do
      result = operation.()
      :erlang.trace(self(), false, [:call])
      ref = :erlang.trace_delivered(self())
      assert_receive {:trace_delivered, _, ^ref}
      send(tracer, {:take, self()})
      assert_receive {:calls, calls}
      {result, calls}
    after
      :erlang.trace(self(), false, [:call])
      :erlang.trace_pattern(pattern, false, [:local])
      send(tracer, :stop)
    end
  end

  @spec collect([tuple()]) :: :ok
  defp collect(calls) do
    receive do
      {:trace, _pid, :call, call} ->
        collect([call | calls])

      {:take, owner} ->
        send(owner, {:calls, calls})
        collect([])

      :stop ->
        :ok
    end
  end
end
