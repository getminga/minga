defmodule MingaAgent.Test.PrefixSessionCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  alias Minga.Config.Options
  alias Minga.Test.HandledObserver
  alias MingaAgent.ArtifactRuntimeCase
  alias MingaAgent.Credentials
  alias MingaAgent.Event
  alias MingaAgent.EventLog
  alias MingaAgent.Providers.Native
  alias MingaAgent.Providers.Native.ExecutionState
  alias MingaAgent.Session
  alias MingaAgent.SessionStore
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.Test.NullEventLogBackend
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias MingaAgent.Tool.Spec
  alias ReqLLM.StreamChunk

  @source {:extension, :prefix_authority_fixture}

  using do
    quote do
      import MingaAgent.Test.PrefixSessionCase
    end
  end

  setup_all context do
    # Native stream fixtures and cost calculation use the real catalog before tool events arrive.
    # Load it before tests start their event deadlines.
    if LLMDB.epoch() == 0, do: assert([_ | _] = LLMDB.models())

    # The fixture OAuth file and resolver catalog are read-only across tests in a module.
    fixture_dir = Minga.Test.TempDir.create!()
    credential_opts = ModelSelectionFixture.oauth_fixture_opts(fixture_dir)

    resolver_opts = ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")
    other = ModelSelectionFixture.resolver_opts(model_id: "other-model")[:models]

    resolver_opts =
      resolver_opts
      |> Keyword.delete(:credential_snapshot)
      |> Keyword.update!(:models, &(&1 ++ other))

    shared_journal =
      if context[:share_null_journal] do
        name = unique_name("ModuleJournal", System.unique_integer([:positive]))
        start_journal(name, Path.join(fixture_dir, "events"), store_backend: NullEventLogBackend)
      end

    shared_artifact_runtime =
      if context[:share_artifact_runtime] do
        ArtifactRuntimeCase.start_artifact_runtime(Path.join(fixture_dir, "artifacts"))
      end

    shared_registry =
      if context[:share_builtin_tool_registry] do
        start_tool_registry(System.unique_integer([:positive]))
      end

    %{
      credential_opts: credential_opts,
      resolver_opts: resolver_opts,
      shared_journal: shared_journal,
      shared_artifact_runtime: shared_artifact_runtime,
      shared_registry: shared_registry
    }
  end

  setup %{credential_opts: shared_credential_opts, resolver_opts: resolver_opts} = context do
    dir = Minga.Test.TempDir.create!()

    credential_opts =
      maybe_private_credentials(dir, shared_credential_opts, context[:private_oauth])

    suffix = System.unique_integer([:positive])
    events = unique_name("Events", suffix)
    start_supervised!({Registry, name: events, keys: :duplicate})
    options_name = unique_name("Options", suffix)

    options =
      start_supervised!({Options, name: options_name, events_registry: events},
        id: {:options, suffix}
      )

    assert {:ok, :none} = Options.set(options_name, :agent_tool_approval, :none)

    registry =
      if context[:share_builtin_tool_registry],
        do: context.shared_registry,
        else: start_tool_registry(suffix)

    journal = journal_for_case(context, dir, suffix)

    runtime =
      context.shared_artifact_runtime ||
        ArtifactRuntimeCase.start_artifact_runtime(Path.join(dir, "artifacts"))

    File.mkdir_p!(Path.join(dir, "project"))

    consent_store = Path.join(dir, "trusted-projects.json")

    %{
      dir: dir,
      project: Path.join(dir, "project"),
      consent_store: consent_store,
      runtime: runtime,
      registry: registry,
      journal: journal,
      options: options,
      options_name: options_name,
      resolver_opts: resolver_opts,
      credential_opts: credential_opts,
      store_dir: Path.join(dir, "records"),
      suffix: suffix
    }
  end

  defp start_tool_registry(suffix) do
    name = unique_name("Tools", suffix)
    start_supervised!({ToolRegistry, name: name})
    name
  end

  defp journal_for_case(%{with_event_log: true}, dir, suffix) do
    start_journal(unique_name("Journal", suffix), Path.join(dir, "events"),
      store_backend_opts: [synchronous: :off]
    )
  end

  defp journal_for_case(%{private_journal: true}, dir, suffix),
    do: start_null_journal(dir, suffix)

  defp journal_for_case(%{shared_journal: journal}, _dir, _suffix) when not is_nil(journal),
    do: journal

  defp journal_for_case(_context, dir, suffix), do: start_null_journal(dir, suffix)

  defp start_null_journal(dir, suffix) do
    start_journal(unique_name("Journal", suffix), Path.join(dir, "events"),
      store_backend: NullEventLogBackend
    )
  end

  defp start_journal(name, dir, backend_opts) do
    start_supervised!(
      {EventLog,
       [name: name, db_dir: dir, retention_sweep?: false, health_check: :none] ++ backend_opts},
      id: name
    )

    name
  end

  defp maybe_private_credentials(dir, shared_credential_opts, true) do
    credentials_dir = Path.join(dir, "credentials")
    oauth_path = Path.join(credentials_dir, "oauth.json")
    File.mkdir_p!(credentials_dir)
    File.cp!(Keyword.fetch!(shared_credential_opts, :oauth_path), oauth_path)
    File.chmod!(oauth_path, 0o600)

    shared_credential_opts
    |> Keyword.put(:config_dir, credentials_dir)
    |> Keyword.put(:oauth_path, oauth_path)
  end

  defp maybe_private_credentials(_dir, opts, _other) do
    path = Keyword.fetch!(opts, :oauth_path)
    identity = MingaAgent.ModelSelection.Credential.OAuth.new("fixture-account", path)

    Keyword.merge(opts,
      oauth_identity_probe: fn -> identity end,
      oauth_resolver: fn :openai_codex, oauth_file: ^path ->
        {:ok,
         %{
           provider_key: identity.provider_key,
           account_id: identity.account_id,
           oauth_file: path,
           token: "fixture-access"
         }}
      end
    )
  end

  @spec install_write_tool(map(), binary(), (-> term()), String.t()) :: :ok
  def install_write_tool(
        context,
        bytes \\ "written\n",
        before_write \\ fn -> :ok end,
        name \\ "prefix_write"
      ) do
    parent = self()

    spec =
      Spec.new!(
        source: @source,
        name: name,
        description: "Write one fixture file",
        parameter_schema: %{
          "type" => "object",
          "properties" => %{"path" => %{"type" => "string"}},
          "required" => ["path"]
        },
        category: :filesystem,
        capabilities: [:mutate_project],
        context_requirements: [:tool_context],
        build: fn tool_context ->
          send(parent, :callback_built)

          fn args ->
            before_write.()
            path = Path.expand(args["path"], tool_context.project_root)

            case File.write(path, bytes, [:append]) do
              :ok -> {:ok, "written"}
              {:error, reason} -> {:error, reason}
            end
          end
        end
      )

    assert :ok = ToolRegistry.register(context.registry, spec)
  end

  @spec trust_project!(map(), String.t() | nil) :: :ok
  def trust_project!(context, root \\ nil) do
    target = root || context.project

    case Minga.Project.Consent.check(target, store_path: context.consent_store) do
      {:untrusted, _reason, _inspection} ->
        {:ok, _canon, _digest} =
          Minga.Project.Consent.trust!(target,
            store_path: context.consent_store,
            broadcast?: false
          )

        :ok

      _other ->
        :ok
    end
  end

  @spec start_session(map(), keyword()) :: pid()
  def start_session(context, opts \\ []) do
    if Keyword.get(opts, :trust?, true), do: trust_project!(context)
    session_opts = native_session_options(context, opts)
    session = start_supervised!({Session, session_opts}, id: {:session, context.suffix})

    assert :ok =
             Session.subscribe(session, self(), questions?: Keyword.get(opts, :questions?, false))

    if Keyword.get(opts, :provider?, true), do: assert(is_pid(Session.get_provider(session)))
    session
  end

  @doc "Starts a real Session without snapshot writes or a background job owner."
  @spec start_live_session(map(), keyword()) :: pid()
  def start_live_session(context, opts) do
    live_opts = [persist?: false, start_job_owner?: false]

    start_session(
      context,
      Keyword.update(opts, :session_opts, live_opts, &Keyword.merge(&1, live_opts))
    )
  end

  @spec native_session_options(map(), keyword()) :: keyword()
  def native_session_options(context, opts) do
    owner = self()
    calls = :atomics.new(1, [])
    model = Keyword.get(opts, :model, "openai:gpt-6.1-sol")

    client = fn model, messages, options ->
      if server_compaction_request?(messages) do
        server_compaction_reply(owner, messages)
      else
        transport_reply(owner, calls, opts, model, messages, options)
      end
    end

    session_opts = [
      provider: Native,
      model_name: model,
      persist?: true,
      start_job_owner?: context[:start_job_owner?] != false,
      session_store_dir: context.store_dir,
      consent_store: context.consent_store,
      artifact_runtime: context.runtime,
      event_log_server: context.journal,
      recover_interrupted_work?: false,
      options_server: context.options_name,
      hooks_enabled?: false,
      credentials_snapshot_fn: fn -> Credentials.snapshot(context.credential_opts) end,
      provider_opts:
        [
          model: model,
          model_resolver_opts: context.resolver_opts,
          config: %MingaAgent.Config{
            tool_approval: Options.get(context.options_name, :agent_tool_approval),
            tool_permissions: Options.get(context.options_name, :agent_tool_permissions),
            destructive_tools: Options.get(context.options_name, :agent_destructive_tools)
          },
          credential_opts: context.credential_opts,
          consent_store: context.consent_store,
          tool_registry: context.registry,
          project_root: context.project,
          llm_client: client,
          max_retries: 0
        ]
        |> Keyword.merge(Keyword.get(opts, :provider_opts, []))
    ]

    Keyword.merge(session_opts, Keyword.get(opts, :session_opts, []))
  end

  # The OpenAI route asks the provider to compact on its server first. These fixtures answer that
  # request apart from the numbered transport requests, as a provider that fails it, so Session
  # falls back to the portable summary the tests observe.
  @spec server_compaction_request?([ReqLLM.Message.t()]) :: boolean()
  def server_compaction_request?(messages) do
    case List.last(messages) do
      %{metadata: %{responses_replay: %{items: [%{"type" => "compaction_trigger"}]}}} -> true
      _other -> false
    end
  end

  @spec server_compaction_reply(pid(), [ReqLLM.Message.t()]) :: {:error, term()}
  def server_compaction_reply(owner, messages) do
    send(owner, {:server_compaction_request, messages})
    {:error, :server_compaction_unavailable}
  end

  defp transport_reply(owner, calls, opts, model, messages, options) do
    count = :atomics.add_get(calls, 1, 1)
    send(owner, {:transport_request, count, messages, options})
    held = Keyword.get(opts, :hold_transport)

    if held == count or (is_list(held) and count in held) do
      send(owner, {:transport_held, count, self()})

      receive do
        :release_transport -> :ok
      after
        wait_timeout() -> raise "test did not release Native transport"
      end
    end

    if Keyword.get(opts, :wire?, false) do
      # The Req path rejects the streaming-only admission hook, which does not change the body.
      {:ok, request} =
        ReqLLM.Providers.OpenAICodex.prepare_request(
          :chat,
          model,
          messages,
          Keyword.delete(options, :on_finch_request)
        )

      wire =
        request
        |> ReqLLM.Providers.OpenAICodex.encode_body()
        |> Req.Steps.encode_body()
        |> Map.fetch!(:body)
        |> IO.iodata_to_binary()
        |> JSON.decode!()

      send(owner, {:wire_request, count, wire})
    end

    with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
      if Keyword.get(opts, :fail_transport) == count do
        {:error, :model_not_found}
      else
        call? =
          Keyword.get(opts, :tool_call?, true) and
            (count == 1 or
               (Keyword.get(opts, :each_prompt?, false) and List.last(messages).role == :user))

        chunks = response_chunks(call?, count, opts)
        stream_response(model, chunks)
      end
    end
  end

  @spec response_chunks(boolean(), non_neg_integer(), keyword()) :: [ReqLLM.StreamChunk.t()]
  def response_chunks(true, _count, opts) do
    calls =
      Keyword.get(opts, :tool_calls, [
        {"prefix_write", %{"path" => "effect.txt"}, "prefix-call"}
      ])

    Enum.map(calls, fn {name, args, id} -> StreamChunk.tool_call(name, args, %{id: id}) end) ++
      [StreamChunk.meta(%{finish_reason: :tool_use})]
  end

  def response_chunks(false, count, opts) do
    opaque =
      if Keyword.get(opts, :opaque?, false) do
        [
          StreamChunk.thinking("fixture reasoning summary", %{
            signature: "fixture-opaque-#{count}",
            encrypted?: true,
            provider: :openai_codex,
            format: "openai-responses-v1",
            provider_data: %{"type" => "reasoning", "id" => "rs_fixture_#{count}"}
          })
        ]
      else
        []
      end

    opaque ++ [StreamChunk.text("finished"), StreamChunk.meta(%{finish_reason: :stop})]
  end

  @spec stream_response(LLMDB.Model.t(), [ReqLLM.StreamChunk.t()]) ::
          {:ok, ReqLLM.StreamResponse.t()}
  def stream_response(model, chunks) do
    {:ok, handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: %{total_cost: 0.0}, finish_reason: :stop}
      end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: chunks,
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: model,
       context: ReqLLM.Context.new()
     }}
  end

  @spec await_done(pid(), String.t()) :: true
  def await_done(session, name \\ "prefix_write") do
    assert_receive {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: ^name}}}
    await_idle(session)
  end

  @spec await_idle(pid()) :: true
  def await_idle(session) do
    assert_receive {:agent_event, ^session, {:resumable_boundary, _boundary}}
    assert Session.editor_snapshot(session).status == :idle
  end

  @doc "Waits for a completed Native turn and its provider to be ready, without requiring a saved boundary."
  @spec await_live_turn(pid()) :: true
  def await_live_turn(session) do
    assert_receive {:agent_event, ^session, :turn_completed}
    assert Session.editor_snapshot(session).status == :idle
    provider = Session.get_provider(session)
    assert HandledObserver.await(provider, &(not ExecutionState.active?(&1.execution)))
  end

  @doc "Returns the correlated tool messages the Native provider sends to the model after a tool batch."
  @spec transport_tool_results() :: [ReqLLM.Message.t()]
  def transport_tool_results do
    assert_receive {:transport_request, 2, messages, _options}
    Enum.filter(messages, &(&1.role == :tool))
  end

  @doc "Waits for a live tool and its replacement model request without requiring a saved boundary."
  @spec await_live_tool_results(pid(), String.t()) :: [ReqLLM.Message.t()]
  def await_live_tool_results(session, tool_name) do
    assert_receive {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: ^tool_name}}}
    results = transport_tool_results()
    await_live_turn(session)
    results
  end

  @spec saved_tool_result(map(), pid(), String.t()) :: ReqLLM.Message.t() | nil
  def saved_tool_result(context, session, tool_call_id \\ "prefix-call") do
    assert {:ok, saved} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    Enum.find(
      saved.continuation.messages,
      &(&1.role == :tool and &1.tool_call_id == tool_call_id)
    )
  end

  @spec write_skill(map(), String.t()) :: :ok
  def write_skill(context, name) do
    path = Path.join([context.project, ".minga", "skills", name, "SKILL.md"])
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      "---\nname: #{name}\ndescription: Selected fixture instructions\n---\nApply the #{name} fixture instructions.\n"
    )
  end

  @spec target(map()) :: Path.t()
  def target(context), do: Path.join(context.project, "effect.txt")

  defp unique_name(label, suffix), do: Module.concat(__MODULE__, "#{label}#{suffix}")

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
