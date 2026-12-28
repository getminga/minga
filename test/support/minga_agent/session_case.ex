defmodule Minga.Test.SessionCase do
  @moduledoc "Shared fixtures for provider-backed Session behavior tests."

  use ExUnit.CaseTemplate

  alias Minga.Test.Call
  alias Minga.Test.TempDir
  alias MingaAgent.ArtifactRuntimeCase
  alias MingaAgent.EventLog
  alias MingaAgent.Test.NullEventLogBackend

  @provider_startup_timeout 30_000
  @artifact_runtime_key {__MODULE__, :artifact_runtime}
  @journal_key {__MODULE__, :journal}

  setup_all context do
    # Native stream fixtures and cost calculation use the real catalog before tool events arrive.
    # Load it before tests start their event deadlines.
    if LLMDB.epoch() == 0, do: assert([_ | _] = LLMDB.models())

    # Keep the real admission queue without routing unrelated tests through the application's SQLite writer.
    journal =
      start_supervised!(
        {EventLog,
         name: nil,
         db_dir: TempDir.create!(),
         health_check: :none,
         retention_sweep?: false,
         store_backend: NullEventLogBackend},
        id: {__MODULE__, :default_journal}
      )

    fixtures = %{session_case_journal: journal}

    if context[:share_session_artifacts] do
      runtime = ArtifactRuntimeCase.start_temporary_artifact_runtime()
      Map.put(fixtures, :shared_session_artifacts, runtime)
    else
      fixtures
    end
  end

  setup %{session_case_journal: journal} = context do
    Process.put(@journal_key, journal)

    if runtime = context[:shared_session_artifacts],
      do: Process.put(@artifact_runtime_key, runtime)

    :ok
  end

  using do
    quote do
      import Minga.Test.SessionCase

      alias Minga.Extension.CodeLease
      alias MingaAgent.Branch
      alias MingaAgent.Event
      alias MingaAgent.MCP.FakeTransport
      alias MingaAgent.MCP.ServerConfig
      alias MingaAgent.ProviderRegistry
      alias MingaAgent.Providers.Native
      alias MingaAgent.Session
      alias MingaAgent.SessionStore
    end
  end

  @spec await_turn_complete() :: :ok
  def await_turn_complete do
    ExUnit.Assertions.assert_receive({:agent_event, _, {:status_changed, :idle}})

    :ok
  end

  @spec send_provider_event(GenServer.server(), MingaAgent.Event.t()) :: :ok
  def send_provider_event(session, event) do
    case {Call.state(session).continuation.active_request, event} do
      {nil, %MingaAgent.Event.Error{} = lifecycle_error} ->
        send(session, {:agent_provider_lifecycle_event, lifecycle_error})

      {%{request_id: request_id}, request_event} ->
        send(session, {:agent_provider_event, request_id, request_event})

      {nil, request_event} ->
        send(session, {:agent_provider_event, "missing-request-identity", request_event})
    end

    MingaAgent.Session.status(session)
    :ok
  end

  @spec start_test_session(keyword()) :: pid()
  def start_test_session(opts) do
    # New sessions do not need to scan the application's journal. Recovery tests can opt in.
    opts =
      opts
      |> Keyword.put_new(:persist?, false)
      |> Keyword.put_new(:recover_interrupted_work?, false)

    # A caller that verifies journal persistence supplies its own real writer.
    opts =
      case Process.get(@journal_key) do
        nil -> opts
        journal -> Keyword.put_new(opts, :event_log_server, journal)
      end

    # A session keeps images and tool output in an artifact store; the application-wide one admits a fixed number of records.
    opts =
      Keyword.put_new_lazy(opts, :artifact_runtime, fn ->
        Process.get(@artifact_runtime_key) ||
          ArtifactRuntimeCase.start_temporary_artifact_runtime()
      end)

    opts = native_session_credentials(opts)
    child_id = {:session, System.unique_integer([:positive, :monotonic])}
    session = start_supervised!({MingaAgent.Session, opts}, id: child_id)
    :sys.get_state(session, @provider_startup_timeout)
    session
  end

  @spec start_subscribed_session(module(), keyword()) :: pid()
  def start_subscribed_session(provider \\ Minga.Test.SessionMockProvider, provider_opts \\ []) do
    provider_opts = native_provider_opts(provider, provider_opts)
    session = start_test_session(provider: provider, provider_opts: provider_opts)
    MingaAgent.Session.subscribe(session)
    session
  end

  @spec agent_config(keyword()) :: MingaAgent.Config.t()
  def agent_config(fields), do: struct!(MingaAgent.Config, fields)

  @spec build_stream_response(Enumerable.t(), map()) :: {:ok, ReqLLM.StreamResponse.t()}
  def build_stream_response(chunks, usage \\ %{}) do
    {:ok, handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: usage, finish_reason: :stop}
      end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: chunks,
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: elem(ReqLLM.model("anthropic:claude-sonnet-4-20250514"), 1),
       context: ReqLLM.Context.new()
     }}
  end

  @spec send_approval(GenServer.server(), pid()) :: :ok
  def send_approval(session, reply_to \\ self()) do
    :ok = MingaAgent.Session.send_prompt(session, "run tool")

    approval = %MingaAgent.Event.ToolApproval{
      tool_call_id: "tc1",
      name: "shell",
      args: %{"command" => "rm -rf /"},
      reply_to: reply_to
    }

    send_provider_event(session, approval)
    ExUnit.Assertions.assert_receive({:agent_event, _, {:approval_pending, _}})
    :ok
  end

  @doc "Returns the immutable target published by the current pending approval."
  @spec approval_target(GenServer.server()) :: MingaAgent.ToolApproval.Target.t()
  def approval_target(session) do
    %{pending_approval: %{target: %MingaAgent.ToolApproval.Target{} = target}} =
      MingaAgent.Session.editor_snapshot(session)

    target
  end

  @spec start_slow_turn(String.t()) :: pid()
  def start_slow_turn(prompt \\ "first") do
    session = start_subscribed_session(Minga.Test.SessionSlowMockProvider)
    ExUnit.Assertions.assert(is_pid(MingaAgent.Session.get_provider(session)))
    ExUnit.Assertions.assert(:ok = MingaAgent.Session.send_prompt(session, prompt))

    ExUnit.Assertions.assert_receive({:agent_event, ^session, {:status_changed, :thinking}})

    ExUnit.Assertions.assert_receive({:agent_event, ^session, {:text_delta, ^prompt}})
    session
  end

  @spec finish_slow_turn(GenServer.server()) :: :ok
  def finish_slow_turn(session) do
    Minga.Test.SessionSlowMockProvider.proceed(MingaAgent.Session.get_provider(session))
    ExUnit.Assertions.assert_receive({:agent_event, _, {:status_changed, :idle}})
    :ok
  end

  @spec mcp_session_builtin_tool() :: ReqLLM.Tool.t()
  def mcp_session_builtin_tool do
    ReqLLM.Tool.new!(
      name: "builtin_echo",
      description: "Builtin echo",
      parameter_schema: %{"type" => "object", "properties" => %{}},
      callback: fn _args -> {:ok, "builtin ok"} end
    )
  end

  @spec mcp_session_stream(Enumerable.t()) :: {:ok, ReqLLM.StreamResponse.t()}
  def mcp_session_stream(chunks) do
    {:ok, handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: %{}, finish_reason: :stop}
      end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: chunks,
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: elem(ReqLLM.model("anthropic:claude-sonnet-4-20250514"), 1),
       context: ReqLLM.Context.new()
     }}
  end

  @spec idle_process() :: pid()
  def idle_process do
    spawn(fn ->
      receive do
        :stop -> :ok
      end
    end)
  end

  @doc "Runs begin_native_dispatch and assess_native_dispatch on a mock Session before checkpointing."
  @spec admit_stub_dispatch!(
          pid(),
          String.t(),
          MingaAgent.Session.Dispatch.source()
        ) :: :ok
  def admit_stub_dispatch!(session, request_id, source \\ :initial) do
    selection = MingaAgent.Test.ModelSelectionFixture.selection(model_provider: "test")
    identity = MingaAgent.ModelSelection.replay_identity(selection, %{kind: :none})

    {:ok, prefix} =
      MingaAgent.Session.PrefixStore.candidate("test", [], identity)

    Call.replace_state(session, fn state ->
      continuation =
        case state.continuation.active_request do
          %MingaAgent.Session.Request{
            request_id: ^request_id,
            prefix: %MingaAgent.Session.Prefix{}
          } ->
            state.continuation

          %MingaAgent.Session.Request{request_id: ^request_id} = request ->
            %{state.continuation | active_request: %{request | prefix: prefix}}

          _other ->
            state.continuation
        end

      %{
        state
        | model_selection: state.model_selection || selection,
          continuation: continuation
      }
    end)

    {:ok, dispatch, _messages} =
      Call.call(session, {:begin_native_dispatch, request_id, source})

    limits = selection.policy.limits

    evidence =
      MingaAgent.ModelSelection.Policy.RequestCapacity.assess(
        limits,
        {:provider_count, 1},
        {:encoded, 16},
        100_000
      )

    digest = :crypto.hash(:sha256, "test-dispatch")
    :ok = Call.call(session, {:assess_native_dispatch, dispatch, digest, evidence})
    :ok
  end

  @doc "Selects a deterministic fixture prefix on a pure Continuation for unit tests."
  @spec seed_continuation_prefix(MingaAgent.Session.Continuation.t()) ::
          MingaAgent.Session.Continuation.t()
  def seed_continuation_prefix(%MingaAgent.Session.Continuation{} = continuation) do
    selection = MingaAgent.Test.ModelSelectionFixture.selection(model_provider: "test")
    identity = MingaAgent.ModelSelection.replay_identity(selection, %{kind: :none})
    {:ok, prefix} = MingaAgent.Session.PrefixStore.candidate("test", [], identity)
    {:ok, :applied, seeded} = MingaAgent.Session.Continuation.change_prefix(continuation, prefix)
    seeded
  end

  @doc "Admits a Dispatch attempt directly on a pure Continuation for unit tests."
  @spec admit_continuation_dispatch(
          MingaAgent.Session.Continuation.t(),
          String.t(),
          MingaAgent.Session.Dispatch.source()
        ) :: MingaAgent.Session.Continuation.t()
  def admit_continuation_dispatch(continuation, request_id, source \\ :initial) do
    continuation =
      case continuation.active_request do
        %MingaAgent.Session.Request{prefix: %MingaAgent.Session.Prefix{}} ->
          continuation

        %MingaAgent.Session.Request{} = request ->
          selection = MingaAgent.Test.ModelSelectionFixture.selection(model_provider: "test")
          identity = MingaAgent.ModelSelection.replay_identity(selection, %{kind: :none})

          {:ok, prefix} =
            MingaAgent.Session.PrefixStore.candidate("test", [], identity)

          prefixes = MingaAgent.Session.PrefixStore.select(continuation.prefixes, prefix)

          %{
            continuation
            | prefixes: prefixes,
              active_request: %{request | prefix: prefix, epoch_id: prefix.epoch_id}
          }
      end

    {:ok, dispatch, _messages, assessing} =
      MingaAgent.Session.Continuation.begin_dispatch(
        continuation,
        request_id,
        source,
        [],
        nil,
        self()
      )

    {:ok, limits} =
      MingaAgent.ModelSelection.Policy.Limits.new(%{
        input: nil,
        context: nil,
        output: nil,
        request_output: 16
      })

    evidence =
      MingaAgent.ModelSelection.Policy.RequestCapacity.assess(
        limits,
        {:provider_count, 10},
        {:encoded, 16},
        100
      )

    digest = :crypto.hash(:sha256, "test-dispatch")

    {:ok, admitted} =
      MingaAgent.Session.Continuation.assess_dispatch(assessing, dispatch, digest, evidence)

    admitted
  end

  @spec native_session_credentials(keyword()) :: keyword()
  defp native_session_credentials(opts) do
    case Keyword.get(opts, :provider) do
      MingaAgent.Providers.Native ->
        Keyword.put_new(opts, :credentials_snapshot_fn, fn ->
          MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil)
        end)

      _provider ->
        opts
    end
  end

  @spec native_provider_opts(module(), keyword()) :: keyword()
  defp native_provider_opts(MingaAgent.Providers.Native, provider_opts) do
    provider_opts
    |> Keyword.put(:provider, "openai")
    |> Keyword.put(:model, MingaAgent.Test.ModelSelectionFixture.model_intent())
    |> Keyword.put_new(
      :model_resolver_opts,
      MingaAgent.Test.ModelSelectionFixture.resolver_opts()
    )
    |> Keyword.put_new(:credential_opts,
      env: %{"OPENAI_API_KEY" => "fixture-openai-key"}
    )
  end

  defp native_provider_opts(_provider, provider_opts), do: provider_opts

  @doc """
  Runs `options[:on_finch_request]` when present so in-memory `llm_client` mocks exercise hosted admission.
  """
  @spec admit_mock_request!(term(), keyword()) ::
          :ok | {:error, {:request_admission_refused, term()}}
  def admit_mock_request!(messages, options) when is_list(options) do
    case Keyword.get(options, :on_finch_request) do
      hook when is_function(hook, 1) ->
        max_tokens =
          case Keyword.get(options, :max_tokens) do
            cap when is_integer(cap) and cap > 0 -> cap
            _other -> 16
          end

        message_list =
          case messages do
            %ReqLLM.Context{messages: msgs} when is_list(msgs) -> msgs
            msgs when is_list(msgs) -> msgs
            other -> List.wrap(other)
          end

        body =
          JSON.encode!(%{
            "messages" => Enum.map(message_list, &mock_message_json/1),
            "max_tokens" => max_tokens
          })

        request = Finch.build(:post, "https://localhost/mock", [], body)

        try do
          _request = hook.(request)
          :ok
        rescue
          error in MingaAgent.Providers.Native.HostedAdmission.RefusedError ->
            {:error, {:request_admission_refused, error.reason}}
        end

      _other ->
        :ok
    end
  end

  @spec mock_message_json(term()) :: map() | binary()
  defp mock_message_json(%{} = message) do
    %{
      "role" => message |> Map.get(:role, :user) |> to_string(),
      "content" => mock_content_json(Map.get(message, :content, ""))
    }
  end

  defp mock_message_json(other) when is_binary(other), do: other
  defp mock_message_json(other), do: inspect(other)

  @spec mock_content_json(term()) :: binary() | [term()]
  defp mock_content_json(content) when is_binary(content), do: content

  defp mock_content_json(parts) when is_list(parts) do
    Enum.map(parts, fn
      %{text: text} when is_binary(text) -> %{"type" => "text", "text" => text}
      part when is_binary(part) -> part
      part -> inspect(part)
    end)
  end

  defp mock_content_json(other), do: inspect(other)
end
