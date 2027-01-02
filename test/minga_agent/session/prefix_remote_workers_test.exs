defmodule MingaAgent.Session.PrefixRemoteWorkersTest do
  # Spawns a dedicated child BEAM VM so ConnectionManager runs under its default
  # registered name without touching global state in the ExUnit VM.
  use ExUnit.Case, async: false

  @moduletag timeout: 60_000

  @tag :tmp_dir
  test "connecting, draining, and disconnecting a remote worker preserves the Native prefix and session continuity",
       %{tmp_dir: tmp_dir} do
    repo_dir = Path.join(tmp_dir, "minga")
    File.mkdir_p!(Path.join(repo_dir, ".git"))

    File.write!(
      Path.join([repo_dir, ".git", "config"]),
      """
      [core]
      \trepositoryformatversion = 0
      [remote "origin"]
      \turl = git@github.com:getminga/minga.git
      """
    )

    script = ~S"""
    [tmp_dir, repo_dir] = System.argv()

    {:ok, _} = Application.ensure_all_started(:crypto)
    {:ok, _} = Application.ensure_all_started(:jason)
    {:ok, _} = Application.ensure_all_started(:telemetry)
    {:ok, _} = Application.ensure_all_started(:llm_db)

    {:ok, _} = Registry.start_link(keys: :unique, name: Minga.EtsTableRegistry)
    {:ok, _} = Registry.start_link(keys: :unique, name: Minga.Buffer.Registry)
    Minga.Buffer.CancellationGate.init()
    {:ok, _} = Registry.start_link(keys: :duplicate, name: Minga.Buffer.CancellationGate.Registry)
    events_reg = Minga.Events.default_registry()
    {:ok, _} = Registry.start_link(keys: :duplicate, name: events_reg)
    {:ok, _} = Minga.Config.Options.start_link(name: Minga.Config.Options, events_registry: events_reg)
    {:ok, :none} = Minga.Config.Options.set(Minga.Config.Options, :agent_tool_approval, :none)
    {:ok, _} = Minga.Extension.ContributionCleanup.start_link([])
    {:ok, _} = MingaAgent.Tool.Registry.start_link(name: MingaAgent.Tool.Registry)

    for spec <- MingaAgent.Tools.ChildAgents.specs() do
      :ok = MingaAgent.Tool.Registry.register(MingaAgent.Tool.Registry, spec)
    end

    {:ok, _} = MingaAgent.SessionManager.start_link(name: MingaAgent.SessionManager)
    {:ok, _} = Task.Supervisor.start_link(name: Minga.Distribution.Tasks)
    {:ok, _} = Minga.Distribution.Work.start_link([])

    remote_node = :worker@devbox
    remote_caps = %{
      node: remote_node,
      os: :linux,
      arch: "x86_64",
      schedulers_online: 16,
      toolchains: [:elixir, :mix, :cargo, :git],
      repo_roots: ["/srv/code"],
      repos: [
        %{
          path: "/srv/code/minga",
          basename: "minga",
          remote_url: "github.com/getminga/minga"
        }
      ],
      draining?: false
    }

    {:ok, _cm} =
      Minga.Distribution.ConnectionManager.start_link(
        servers: [%{name: "devbox", node: remote_node, cookie: :test_cookie}],
        events_registry: events_reg,
        connect_fun: fn _node -> true end,
        disconnect_fun: fn _node -> true end,
        version_check_fun: fn _node -> :ok end,
        capabilities_fun: fn ^remote_node -> {:ok, remote_caps} end,
        set_cookie_fun: fn _node, _cookie -> true end
      )

    artifact_dir = Path.join(tmp_dir, "artifacts")
    event_dir = Path.join(tmp_dir, "events")
    store_dir = Path.join(tmp_dir, "records")
    cred_dir = Path.join(tmp_dir, "creds")
    File.mkdir_p!(cred_dir)

    art_opts = [
      name: :remote_art_sup,
      root: artifact_dir,
      quota: :remote_art_quota,
      registry: :remote_art_reg,
      store_supervisor: :remote_art_stores,
      synchronous: :off
    ]

    {:ok, _} = MingaAgent.ArtifactSupervisor.start_link(art_opts)
    {:ok, runtime} = MingaAgent.ArtifactSupervisor.runtime(art_opts)

    {:ok, _journal} =
      MingaAgent.EventLog.start_link(
        name: :remote_prefix_journal,
        db_dir: event_dir,
        retention_sweep?: false,
        health_check: :none,
        store_backend: MingaAgent.Test.NullEventLogBackend
      )

    env =
      Map.new(MingaAgent.Credentials.known_providers(), fn provider ->
        {MingaAgent.Credentials.env_var_for(provider), nil}
      end)
      |> Map.put("OPENAI_API_KEY", "sk-test-fixture")

    credential_opts = [config_dir: cred_dir, env: env]

    resolver_opts =
      MingaAgent.Test.ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")
      |> Keyword.delete(:credential_snapshot)

    test_pid = self()
    calls = :atomics.new(1, [])

    llm_client = fn model, messages, options ->
      turn = :atomics.add_get(calls, 1, 1)
      send(test_pid, {:llm_turn, turn, messages, options})

      chunks = [
        ReqLLM.StreamChunk.text("ok turn #{turn}"),
        ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
      ]

      MingaAgent.Test.PrefixSessionCase.stream_response(model, chunks)
    end

    {:ok, session} =
      MingaAgent.Session.start_link(
        provider: MingaAgent.Providers.Native,
        model_name: "openai:gpt-6.1-sol",
        persist?: true,
        start_job_owner?: false,
        session_store_dir: store_dir,
        artifact_runtime: runtime,
        event_log_server: :remote_prefix_journal,
        recover_interrupted_work?: false,
        options_server: Minga.Config.Options,
        hooks_enabled?: false,
        credentials_snapshot_fn: fn -> MingaAgent.Credentials.snapshot(credential_opts) end,
        provider_opts: [
          model: "openai:gpt-6.1-sol",
          model_resolver_opts: resolver_opts,
          config: %MingaAgent.Config{tool_approval: :none},
          credential_opts: credential_opts,
          tool_registry: MingaAgent.Tool.Registry,
          project_root: repo_dir,
          llm_client: llm_client,
          max_retries: 0
        ]
      )

    :ok = MingaAgent.Session.subscribe(session, self())

    await_idle = fn ->
      receive_loop = fn loop ->
        receive do
          {:agent_event, ^session, {:status_changed, :idle}} -> :ok
          {:agent_event, ^session, _other} -> loop.(loop)
        after
          10_000 -> raise "timed out waiting for session to return to idle"
        end
      end

      receive_loop.(receive_loop)
    end

    run_turn = fn prompt_text, expected_turn ->
      case MingaAgent.Session.send_prompt(session, prompt_text) do
        :ok ->
          :ok

        other ->
          raise "send_prompt failed on turn #{expected_turn}: #{inspect(other)}"
      end

      {messages, options} =
        receive do
          {:llm_turn, ^expected_turn, msgs, opts} -> {msgs, opts}
        after
          10_000 -> raise "timed out waiting for llm_turn #{expected_turn}"
        end

      await_idle.()
      {messages, options}
    end

    extract_system = fn messages ->
      %ReqLLM.Message{role: :system, content: parts} = hd(messages)
      Enum.map_join(parts, "", & &1.text)
    end

    load_prefix = fn ->
      record_id = MingaAgent.Session.session_id(session)
      {:ok, saved} = MingaAgent.SessionStore.load(record_id, store_dir, artifact_runtime: runtime)
      prefixes = saved.continuation.prefixes
      MingaAgent.Session.PrefixStore.resolve(prefixes, prefixes.selected)
    end

    # Turn 1: worker disconnected.
    {msgs_1, opts_1} = run_turn.("turn 1", 1)
    sys_1 = extract_system.(msgs_1)

    if String.contains?(sys_1, "Remote workers:") do
      raise "expected system prompt not to contain Remote workers:, got:\n#{sys_1}"
    end

    prefix_1 = load_prefix.()

    task_tool_1 = Enum.find(Keyword.fetch!(opts_1, :tools), &(&1.name == "task"))
    true = task_tool_1 != nil

    host_schema =
      get_in(task_tool_1.parameter_schema, ["properties", "tasks", "items", "properties", "host"])

    %{"type" => "string"} = Map.take(host_schema, ["type"])
    false = Map.has_key?(host_schema, "enum")

    # Connect remote worker "devbox".
    Minga.Distribution.ConnectionManager.lookup(:list)

    [row] =
      receive do
        {:remote_hosts, :list, {:ok, rows}} -> rows
      after
        5_000 -> raise "timed out waiting for ConnectionManager.lookup"
      end

    Minga.Distribution.ConnectionManager.connect(row, :dial)

    connected_row =
      receive do
        {:remote_hosts, :dial, {:connected, live}} -> live
      after
        5_000 -> raise "timed out waiting for ConnectionManager.connect"
      end

    # Router routes :auto to devbox and describe_runtime reports live remote workers on demand.
    {:ok, {:remote, %{server_name: "devbox"}}} =
      MingaAgent.Subagent.Router.resolve(
        host: :auto,
        project_root: repo_dir,
        dirty_files_fun: fn _ -> [] end
      )

    {:ok, runtime_text} = MingaAgent.Tools.Introspection.describe_runtime(%{})
    true = String.contains?(runtime_text, "Remote workers: devbox (linux, x86_64, 16 CPUs)")

    # Turn 2: worker connected. Prefix and epoch must remain byte-identical.
    {msgs_2, opts_2} = run_turn.("turn 2", 2)
    ^sys_1 = extract_system.(msgs_2)
    prefix_2 = load_prefix.()
    ^prefix_1 = prefix_2
    task_tool_2 = Enum.find(Keyword.fetch!(opts_2, :tools), &(&1.name == "task"))
    true = task_tool_2.parameter_schema == task_tool_1.parameter_schema

    # Mark worker draining. Router falls back to :local; prefix stays unchanged.
    :ok = Minga.Distribution.ConnectionManager.mark_draining(remote_node)

    {:ok, :local} =
      MingaAgent.Subagent.Router.resolve(
        host: :auto,
        project_root: repo_dir,
        dirty_files_fun: fn _ -> [] end
      )

    # Turn 3: worker draining.
    {msgs_3, _opts_3} = run_turn.("turn 3", 3)
    ^sys_1 = extract_system.(msgs_3)
    ^prefix_1 = load_prefix.()

    # Disconnect worker.
    Minga.Distribution.ConnectionManager.disconnect(connected_row)

    {:ok, :local} =
      MingaAgent.Subagent.Router.resolve(
        host: :auto,
        project_root: repo_dir,
        dirty_files_fun: fn _ -> [] end
      )

    # Turn 4: worker disconnected again.
    {msgs_4, _opts_4} = run_turn.("turn 4", 4)
    ^sys_1 = extract_system.(msgs_4)
    ^prefix_1 = load_prefix.()

    IO.puts("remote-worker-prefix-ok")
    """

    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    {result, status} =
      System.cmd(
        System.find_executable("elixir"),
        ["--erl", "+S 2:2"] ++ paths ++ ["-e", script, tmp_dir, repo_dir],
        stderr_to_stdout: true
      )

    assert status == 0, result
    assert result =~ "remote-worker-prefix-ok"
  end
end
