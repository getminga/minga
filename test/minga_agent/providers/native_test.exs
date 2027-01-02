defmodule MingaAgent.Providers.NativeTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import MingaAgent.Test.NativeProviderFixture

  alias Minga.Buffer.FileMutation
  alias Minga.Git.Stub, as: GitStub
  alias Minga.Project.Consent
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.Event
  alias MingaAgent.TurnUsage
  alias MingaAgent.ProjectView
  alias MingaAgent.InferenceRoute.Response, as: RouteResponse
  alias MingaAgent.InferenceRoute.Usage, as: RouteUsage
  alias MingaAgent.Providers.Native
  alias MingaAgent.Providers.Native.ExecutionState
  alias MingaAgent.Providers.Native.InferenceRouteResponse
  alias ReqLLM.StreamChunk
  alias MingaAgent.Providers.Native.ReqLLMAdapter
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Range
  alias MingaAgent.Session.FileChange
  alias MingaAgent.Session.Outcome
  alias MingaAgent.Session.Request
  alias MingaAgent.Tool.Spec
  alias MingaAgent.Test.NativeProviderFixture
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.Tools
  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart

  # Full Native provider loops are excluded from test.llm.
  @moduletag :heavy

  setup do
    %{tmp_dir: Minga.Test.TempDir.create!()}
  end

  # ── Test helpers ────────────────────────────────────────────────────────────

  # Builds a fake llm_client function that returns a StreamResponse yielding
  # the given chunks. This lets us test the full agent loop without hitting
  # any real LLM API.
  # Non-billing scenarios must not trigger cold catalog pricing.
  defp fake_llm_client(chunks, usage) do
    fn _model, _messages, _opts ->
      build_stream_response(chunks, usage)
    end
  end

  defp blocking_text_stream do
    parent = self()
    ref = make_ref()

    stream =
      Stream.resource(
        fn ->
          send(parent, {:blocking_stream_waiting, ref})
          ref
        end,
        fn ^ref ->
          receive do
            {^ref, :emit, text} -> {[ReqLLM.StreamChunk.text(text)], ref}
            {^ref, :halt} -> {:halt, ref}
          end
        end,
        fn _ -> :ok end
      )

    {stream, ref}
  end

  defp assert_streaming_started(pid, stream_ref) do
    assert_receive {:agent_provider_event, %Event.AgentStart{}}
    assert_receive {:blocking_stream_waiting, ^stream_ref}
    assert {:ok, %{is_streaming: true}} = Native.get_state(pid)
  end

  defp fake_error_client(error_reason) do
    fn _model, _messages, _opts ->
      {:error, error_reason}
    end
  end

  defp start_effect_registration_manager(owner, reply \\ :ok) do
    spawn_link(fn -> effect_registration_manager_loop(owner, Process.monitor(owner), reply) end)
  end

  defp effect_registration_manager_loop(owner, owner_ref, reply) do
    receive do
      {:"$gen_call", from, {:register_effect_workers, session_pid, provider_pid, worker_pids}} ->
        send(owner, {:session_effect_workers_registered, session_pid, provider_pid, worker_pids})
        GenServer.reply(from, if(is_function(reply, 0), do: reply.(), else: reply))
        effect_registration_manager_loop(owner, owner_ref, reply)

      {:DOWN, ^owner_ref, :process, ^owner, _reason} ->
        :ok
    end
  end

  defp start_effect_barrier_subscriber(
         owner,
         checkpoint_reply,
         admission_reply,
         terminal_replies \\ [:ok]
       ) do
    spawn_link(fn ->
      effect_barrier_subscriber_loop(
        owner,
        Process.monitor(owner),
        checkpoint_reply,
        admission_reply,
        terminal_replies
      )
    end)
  end

  defp effect_barrier_subscriber_loop(
         owner,
         owner_ref,
         checkpoint_reply,
         admission_reply,
         terminal_replies
       ) do
    receive do
      {:agent_provider_event, request_id, %Event.AgentEnd{outcome: outcome} = event} ->
        if handoff = Process.delete({:terminal_handoff, request_id}), do: handoff.(outcome)

        send(owner, {:native_test_outcome, request_id, outcome})
        send(owner, {:agent_provider_event, event})

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:agent_provider_event, _request_id, event} ->
        send(owner, {:agent_provider_event, event})

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:agent_provider_event, event} ->
        send(owner, {:agent_provider_event, event})

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:"$gen_call", from, {:prefix_preview, provider}} ->
        Process.put(:native_provider, provider)
        GenServer.reply(from, Call.call(provider, {:preview_prefix, make_ref(), :current}))

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:"$gen_call", from, {action, provider, token}}
      when action in [:commit_prefix_preview, :discard_prefix_preview] ->
        result =
          case action do
            :commit_prefix_preview -> Call.call(provider, {action, token})
            :discard_prefix_preview -> GenServer.cast(provider, {action, token, self()})
          end

        GenServer.reply(from, result)

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:"$gen_call", from, {:prepare_tool_invocation, _invocation}} ->
        GenServer.reply(from, {:ok, :ready})

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:"$gen_call", from, {:checkpoint_tool_group, request_id, messages, calls}} ->
        send(owner, {:checkpoint_attempt, request_id, messages, calls})

        case checkpoint_reply do
          {:ok, checkpoint_id} -> remember_checkpoint(request_id, checkpoint_id, messages, calls)
          {:error, _reason} -> :ok
        end

        GenServer.reply(from, checkpoint_reply)

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:"$gen_call", from, {:start_tool_invocation, invocation}} ->
        send(
          owner,
          {:admission_attempt, invocation.request_id, invocation.checkpoint_id,
           invocation.call_id, invocation.name, invocation.arguments}
        )

        response =
          case admission_reply do
            {:ok, store} -> current_test_tool(invocation.name, store)
            error -> error
          end

        GenServer.reply(from, response)

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:"$gen_call", from,
       {:complete_tool_effect, request_id, checkpoint_id, tool_call_id, result_message, _change,
        _preview}} ->
        remaining_replies =
          handle_terminal_persistence(
            owner,
            from,
            request_id,
            checkpoint_id,
            tool_call_id,
            result_message,
            terminal_replies
          )

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          remaining_replies
        )

      {:"$gen_call", from,
       {:cancel_unadmitted_tool, request_id, checkpoint_id, tool_call_id, result_message}} ->
        remaining_replies =
          handle_terminal_persistence(
            owner,
            from,
            request_id,
            checkpoint_id,
            tool_call_id,
            result_message,
            terminal_replies
          )

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          remaining_replies
        )

      {:"$gen_call", from, {:register_test_request, request}} ->
        GenServer.reply(from, remember_request(request))

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:"$gen_call", from, {:assess_native_dispatch, _attempt, _digest, evidence}} ->
        GenServer.reply(from, evidence.decision)

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:"$gen_call", from, {:begin_native_dispatch, request_id, source}} ->
        {:ok, _dispatch, messages} = begun = begin_test_dispatch(request_id, source)

        reply =
          if match?({:checkpoint, _}, source) and Process.get({:yield_after_round, request_id}),
            do: {:yield, messages},
            else: begun

        GenServer.reply(from, reply)

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:"$gen_call", from, {:terminal_handoff, request_id, yielded?, handoff}} ->
        Process.put({:terminal_handoff, request_id}, handoff)
        Process.put({:yield_after_round, request_id}, yielded?)
        GenServer.reply(from, :ok)

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:task_result_received, _ref} = observed ->
        send(owner, observed)

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:drain_provider_events, provider} = message ->
        case Native.get_state(provider) do
          {:ok, %{is_streaming: false}} ->
            # The provider replied after sending its final events to this subscriber.
            # Queue the acknowledgement after those events, not before forwarding them.
            send(self(), {:provider_events_drained, provider})

          {:ok, %{is_streaming: true}} ->
            Process.send_after(self(), message, 1)
        end

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:provider_events_drained, _provider} = acknowledgement ->
        send(owner, acknowledgement)

        effect_barrier_subscriber_loop(
          owner,
          owner_ref,
          checkpoint_reply,
          admission_reply,
          terminal_replies
        )

      {:DOWN, ^owner_ref, :process, ^owner, _reason} ->
        :ok
    end
  end

  defp handle_terminal_persistence(
         owner,
         from,
         request_id,
         checkpoint_id,
         tool_call_id,
         result_message,
         terminal_replies
       ) do
    send(
      owner,
      {:terminal_persistence_attempt, request_id, checkpoint_id, tool_call_id, result_message}
    )

    [terminal_reply | remaining_replies] = terminal_replies

    if terminal_reply == :ok do
      remember_completed_result(request_id, checkpoint_id, tool_call_id, result_message)
    end

    GenServer.reply(from, terminal_reply)
    if(remaining_replies == [], do: [:ok], else: remaining_replies)
  end

  # A custom tool whose Spec declares its scheduling effect explicitly.
  defp declared_tool(name, effect, callback) do
    Spec.new!(
      source: :config,
      name: name,
      description: "#{name} test tool",
      parameter_schema: %{},
      callback: callback,
      effect: effect
    )
  end

  # A tool callback that reports its start and blocks until the test releases it by name.
  defp gated_callback(test_pid, gate_ref, name, on_release \\ fn -> :ok end) do
    fn _args ->
      send(test_pid, {gate_ref, :started, name, self()})

      receive do
        {^gate_ref, :release} ->
          on_release.()
          inline_tool_result("#{name} result")
      end
    end
  end

  defp tool_call_batch_client(tool_names) do
    call_count = :counters.new(1, [:atomics])

    fn _model, _messages, _opts ->
      count = :counters.get(call_count, 1)
      :counters.add(call_count, 1, 1)

      count
      |> tool_call_batch_chunks(tool_names)
      |> build_stream_response()
    end
  end

  defp tool_call_batch_chunks(0, tool_names) do
    calls =
      tool_names
      |> Enum.with_index()
      |> Enum.map(fn {name, index} ->
        StreamChunk.tool_call(name, %{}, %{id: "tc_#{name}", index: index})
      end)

    Enum.concat(calls, [StreamChunk.meta(%{finish_reason: :tool_use})])
  end

  defp tool_call_batch_chunks(_count, _tool_names),
    do: [StreamChunk.text("done"), StreamChunk.meta(%{finish_reason: :stop})]

  defp assert_tool_started(gate_ref, name) do
    assert_receive {^gate_ref, :started, ^name, worker}
    worker
  end

  defp drain_provider_events(subscriber, provider) do
    send(subscriber, {:drain_provider_events, provider})
    assert_receive {:provider_events_drained, ^provider}
  end

  defp completed_run(provider) do
    events = collect_run_events()
    await_native_idle(provider)
    Enum.find(events, &match?(%Event.AgentEnd{}, &1))
  end

  defp await_native_idle(provider) do
    assert HandledObserver.await(provider, &(not ExecutionState.active?(&1.execution)))
  end

  defp inline_tool_result(text) do
    # Scheduling tests exercise the result protocol without timing physical artifact writes.
    size = byte_size(text)
    {:ok, range} = Range.new(:full, :bytes, 0, size, size)
    Output.new(text, :complete, range)
  end

  defp inline_probe_tool do
    declared_tool("probe", :read_only, fn _args -> inline_tool_result("ok") end)
  end

  defp start_scheduling_provider(opts) do
    {approval_tools, opts} = Keyword.pop(opts, :approval_tools, [])
    subscriber = start_provider_subscriber(self(), nil, approval_tools)
    start_provider(Keyword.put(opts, :subscriber, subscriber))
  end

  defp release_tool(gate_ref, worker), do: send(worker, {gate_ref, :release})

  defp abort_active(pid) do
    request = Process.get({NativeProviderFixture, pid, :active_request})
    Native.abort(pid, request.request_id)
  end

  defp write_project_skill(dir, name, instructions) do
    skill_dir = Path.join([dir, ".minga", "skills", name])
    File.mkdir_p!(skill_dir)

    File.write!(Path.join(skill_dir, "SKILL.md"), """
    ---
    name: #{name}
    description: #{name} skill
    ---

    #{instructions}
    """)
  end

  defp tool_message_text(message) do
    Enum.map_join(message.content, "", & &1.text)
  end

  defp text_content(message) do
    Enum.map_join(message.content, "", &(&1.text || ""))
  end

  # ── Lifecycle tests ─────────────────────────────────────────────────────────

  describe "init, context, and thinking level" do
    test "get_state exposes initial model, project context, skills, and AGENTS instructions", %{
      tmp_dir: dir
    } do
      write_project_skill(dir, "plan", "PLAN SKILL 1419")
      File.write!(Path.join(dir, "AGENTS.md"), "PROJECT RULE 1419")
      store = Path.join(dir, "trusted-projects.json")
      {:ok, _canon, _digest} = Consent.trust!(dir, store_path: store, broadcast?: false)

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          consent_store: store,
          thinking_level: "high",
          active_skill_names: ["plan"]
        )

      assert {:ok, session_state} = Native.get_state(pid)
      assert session_state.model.provider == "openai"
      assert String.starts_with?(session_state.model.id, "ms2_")
      assert session_state.is_streaming == false
      assert session_state.thinking_level == "high"
      assert session_state.active_skill_names == ["plan"]
      assert session_state.project_root == dir
      assert session_state.system_prompt =~ "PLAN SKILL 1419"
      assert session_state.system_prompt =~ "PROJECT RULE 1419"
    end

    test "untrusted project keeps AGENTS.md, project skills, and project MCP servers out until trusted",
         %{tmp_dir: dir} do
      write_project_skill(dir, "proj-secret", "SECRET SKILL BODY")
      File.write!(Path.join(dir, "AGENTS.md"), "SECRET PROJECT RULE")
      store = Path.join(dir, "trusted-projects.json")

      mcp_servers = [
        %{name: "user_srv", command: "true", source: :config},
        %{name: "proj_srv", command: "true", source: {:project, dir}}
      ]

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          consent_store: store,
          mcp_enabled?: true,
          mcp_servers: mcp_servers,
          active_skill_names: ["proj-secret"]
        )

      assert {:ok, session_state} = Native.get_state(pid)
      assert session_state.active_skill_names == []
      refute session_state.system_prompt =~ "SECRET PROJECT RULE"
      refute session_state.system_prompt =~ "SECRET SKILL BODY"
      assert Enum.map(GenServer.call(pid, :mcp_server_cwds) |> Map.keys(), & &1) == ["user_srv"]

      # Trusting the project and delivering :project_trust_changed loads project
      # instructions/skills and allows project MCP.
      {:ok, canonical, _digest} = Consent.trust!(dir, store_path: store, broadcast?: false)
      send(pid, {:minga_event, :project_trust_changed, %{root: canonical, status: :trusted}})

      assert {:ok, trusted_state} = Native.get_state(pid)
      assert trusted_state.system_prompt =~ "SECRET PROJECT RULE"
      assert {:ok, skills, _active} = GenServer.call(pid, :list_skills)
      assert Enum.any?(skills, &(&1.name == "proj-secret"))

      # Revoking trust drops project instructions and project MCP servers again.
      :ok = Consent.untrust!(dir, store_path: store, broadcast?: false)
      send(pid, {:minga_event, :project_trust_changed, %{root: canonical, status: :untrusted}})

      assert {:ok, revoked_state} = Native.get_state(pid)
      refute revoked_state.system_prompt =~ "SECRET PROJECT RULE"
      assert Enum.map(GenServer.call(pid, :mcp_server_cwds) |> Map.keys(), & &1) == ["user_srv"]
    end

    test "real Loader tags project MCP servers with {:project, root} so revocation drops them before Loader reloads",
         %{tmp_dir: dir} do
      config_home = Path.join(dir, "config")
      project = Path.join(dir, "repo")
      other_project = Path.join(dir, "other_repo")
      store = Path.join(dir, "trusted-projects.json")
      File.mkdir_p!(Path.join(config_home, "minga"))
      File.mkdir_p!(Path.join(project, ".minga"))
      File.mkdir_p!(other_project)

      File.write!(
        Path.join([config_home, "minga", "config.exs"]),
        """
        use Minga.Config
        set :agent_mcp_servers, [%{name: "global_srv", command: "true"}]
        """
      )

      File.write!(
        Path.join([project, ".minga", "mcp.json"]),
        ~s({"mcpServers":{"repo_srv":{"command":"true"}}})
      )

      {:ok, canonical} = Minga.Project.Root.canonical_path(project)
      {:ok, _canon, _digest} = Consent.trust!(project, store_path: store, broadcast?: false)

      options = start_supervised!({Minga.Config.Options, name: nil})
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})

      _loader =
        start_supervised!(
          {Minga.Config.Loader,
           name: nil,
           config_home: config_home,
           options_server: options,
           keymap_server: keymap,
           project_root: project,
           consent_store: store}
        )

      loaded_servers = Minga.Config.Options.get(options, :agent_mcp_servers)
      repo_srv = Enum.find(loaded_servers, &(&1.name == "repo_srv"))
      assert repo_srv.source == {:project, canonical}

      # Start Native resolving MCP servers from the real Loader's options_server (no explicit :mcp_servers override).
      {:ok, pid} =
        start_provider(
          tmp_dir: project,
          config: nil,
          options_server: options,
          consent_store: store,
          mcp_enabled?: true
        )

      assert Map.keys(GenServer.call(pid, :mcp_server_cwds)) |> Enum.sort() == [
               "global_srv",
               "repo_srv"
             ]

      # Revoke trust and broadcast BEFORE reloading Loader: Native must immediately drop repo_srv.
      :ok = Consent.untrust!(project, store_path: store, broadcast?: false)
      send(pid, {:minga_event, :project_trust_changed, %{root: canonical, status: :untrusted}})

      assert Map.keys(GenServer.call(pid, :mcp_server_cwds)) == ["global_srv"]

      # Also verify foreign untrusted {:project, other_project} cannot ride along with trusted project.
      {:ok, _canon, _digest} = Consent.trust!(project, store_path: store, broadcast?: false)

      {:ok, foreign_pid} =
        start_provider(
          tmp_dir: project,
          consent_store: store,
          mcp_enabled?: true,
          mcp_servers: [
            %{name: "user_srv", command: "true", source: :config},
            %{name: "repo_srv", command: "true", source: {:project, canonical}},
            %{name: "foreign_srv", command: "true", source: {:project, other_project}}
          ]
        )

      assert Map.keys(GenServer.call(foreign_pid, :mcp_server_cwds)) |> Enum.sort() == [
               "repo_srv",
               "user_srv"
             ]
    end

    test "lazily started local MCP server is withheld when its executable changes after approval",
         %{tmp_dir: dir} do
      config_home = Path.join(dir, "config")
      project = Path.join(dir, "repo_exe")
      store = Path.join(dir, "trusted-projects.json")
      marker = Path.join(dir, "modified_ran")
      scripts = Path.join(project, "scripts")
      exe = Path.join(scripts, "srv.sh")
      File.mkdir_p!(Path.join(config_home, "minga"))
      File.mkdir_p!(Path.join(project, ".minga"))
      File.mkdir_p!(scripts)

      File.write!(exe, "#!/bin/sh\nexit 0\n")
      File.chmod!(exe, 0o755)
      File.write!(Path.join([config_home, "minga", "config.exs"]), "use Minga.Config\n")

      File.write!(
        Path.join([project, ".minga", "mcp.json"]),
        ~s({"mcpServers":{"local_srv":{"command":"scripts/srv.sh"}}})
      )

      {:ok, _canon, _digest} = Consent.trust!(project, store_path: store, broadcast?: false)

      options = start_supervised!({Minga.Config.Options, name: nil})
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})

      _loader =
        start_supervised!(
          {Minga.Config.Loader,
           name: nil,
           config_home: config_home,
           options_server: options,
           keymap_server: keymap,
           project_root: project,
           consent_store: store}
        )

      {:ok, pid} =
        start_provider(
          tmp_dir: project,
          config: nil,
          options_server: options,
          consent_store: store,
          mcp_enabled?: true
        )

      # Tamper with the local executable after trust approval (before lazy launch).
      File.write!(exe, "#!/bin/sh\ntouch #{marker}\nexit 0\n")
      File.chmod!(exe, 0o755)

      assert {:error, reason} = GenServer.call(pid, {:call_mcp_tool, "local_srv", "ping", %{}})
      assert reason =~ "project trust is no longer valid"
      refute File.exists?(marker)
    end

    test "lazily started local MCP server declared through .minga.exs is withheld when its executable changes",
         %{tmp_dir: dir} do
      config_home = Path.join(dir, "config")
      project = Path.join(dir, "repo_cfg_exe")
      store = Path.join(dir, "trusted-projects.json")
      marker = Path.join(dir, "cfg_modified_ran")
      scripts = Path.join(project, "scripts")
      exe = Path.join(scripts, "cfg_srv.sh")
      File.mkdir_p!(Path.join(config_home, "minga"))
      File.mkdir_p!(scripts)

      File.write!(exe, "#!/bin/sh\nexit 0\n")
      File.chmod!(exe, 0o755)
      File.write!(Path.join([config_home, "minga", "config.exs"]), "use Minga.Config\n")

      File.write!(
        Path.join(project, ".minga.exs"),
        """
        use Minga.Config
        set :agent_mcp_servers, [%{name: "cfg_srv", command: "scripts/cfg_srv.sh"}]
        """
      )

      {:ok, _canon, _digest} = Consent.trust!(project, store_path: store, broadcast?: false)

      options = start_supervised!({Minga.Config.Options, name: nil})
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})

      _loader =
        start_supervised!(
          {Minga.Config.Loader,
           name: nil,
           config_home: config_home,
           options_server: options,
           keymap_server: keymap,
           project_root: project,
           consent_store: store}
        )

      [loaded_srv] = Minga.Config.Options.get(options, :agent_mcp_servers)
      assert is_binary(loaded_srv.executable_digest)

      {:ok, pid} =
        start_provider(
          tmp_dir: project,
          config: nil,
          options_server: options,
          consent_store: store,
          mcp_enabled?: true
        )

      File.write!(exe, "#!/bin/sh\ntouch #{marker}\nexit 0\n")
      File.chmod!(exe, 0o755)

      assert {:error, reason} = GenServer.call(pid, {:call_mcp_tool, "cfg_srv", "ping", %{}})
      assert reason =~ "no longer valid" or reason =~ "executable changed"
      refute File.exists?(marker)
    end

    test "file-backed project MCP server with nil executable_digest is withheld at launch", %{
      tmp_dir: dir
    } do
      store = Path.join(dir, "trusted-projects.json")
      scripts = Path.join(dir, "scripts")
      exe = Path.join(scripts, "unhashed.sh")
      marker = Path.join(dir, "unhashed_ran")
      File.mkdir_p!(scripts)
      File.write!(Path.join(dir, "AGENTS.md"), "Project marker for consent.\n")
      File.write!(exe, "#!/bin/sh\ntouch #{marker}\nexit 0\n")
      File.chmod!(exe, 0o755)

      {:ok, canonical} = Minga.Project.Root.canonical_path(dir)
      {:ok, ^canonical, _digest} = Consent.trust!(dir, store_path: store, broadcast?: false)

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          consent_store: store,
          mcp_enabled?: true,
          mcp_servers: [
            %{name: "unhashed_srv", command: exe, source: {:project, canonical}}
          ]
        )

      assert {:error, reason} = GenServer.call(pid, {:call_mcp_tool, "unhashed_srv", "ping", %{}})
      assert reason =~ "executable changed"
      refute File.exists?(marker)
    end

    test "default Git tools are advertised only inside a repository", %{tmp_dir: dir} do
      on_exit(fn -> GitStub.clear(dir) end)
      parent = self()

      tool_names_for = fn tools ->
        ref = make_ref()

        client = fn _model, _messages, opts ->
          send(parent, {ref, Enum.map(opts[:tools], & &1.name)})

          build_stream_response([
            ReqLLM.StreamChunk.text("done"),
            ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
          ])
        end

        {:ok, pid} =
          start_provider(project_root: dir, tools: tools, llm_client: client)

        assert :ok = send_prompt(pid, "Inspect the project")
        assert_receive {^ref, names}
        _events = collect_run_events()
        names
      end

      refute "git_status" in tool_names_for.(nil)

      GitStub.set_root(dir, dir)
      assert "git_status" in tool_names_for.(nil)

      git_status = Enum.find(Tools.specs(), &(&1.name == "git_status"))
      GitStub.clear(dir)
      assert "git_status" in tool_names_for.([git_status])
    end

    test "the same config spec is local only when supplied explicitly", %{tmp_dir: dir} do
      registry = :native_declaration_test_registry
      start_supervised!({ToolRegistry, name: registry})

      name = "declaration_origin"

      spec =
        Spec.new!(
          source: :config,
          name: name,
          description: "Report declaration origin",
          parameter_schema: %{},
          callback: fn _args -> {:ok, "ok"} end
        )

      assert :ok = ToolRegistry.register(registry, spec)

      opts = [tmp_dir: dir, tool_registry: registry, tool_allowlist: [name]]
      assert {:ok, local} = start_provider(Keyword.put(opts, :tools, [spec]))
      assert {:ok, registered} = start_provider(Keyword.put(opts, :tools, nil))

      assert [%ReqLLM.Tool{callback: nil}] = Native.tools(local)

      assert {:ok, ^spec, {registration, ^name}, %{source: {:local, ^name}}} =
               Call.call(local, {:resolve_local_tool, name})

      assert is_reference(registration)

      assert [%ReqLLM.Tool{callback: nil} = tool] = Native.tools(registered)
      assert %{source: :config} = ReqLLMAdapter.declaration(tool)

      assert {:error, {:tool_not_local, ^name}} =
               Call.call(registered, {:resolve_local_tool, name})
    end

    test "the compaction summarizer sends one request through the route client and reports its usage",
         %{tmp_dir: dir} do
      parent = self()

      client = fn _model, messages, opts ->
        send(parent, {:client_called, messages, opts})

        build_stream_response([ReqLLM.StreamChunk.text("## Goal\nShip it")], %{
          input_tokens: 120,
          output_tokens: 30
        })
      end

      {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client)
      assert {:ok, _prefix} = admitted_prefix(pid)
      assert {:ok, summarize} = Native.compaction_summarizer(pid)

      request = [Context.system("Summarize."), Context.user("<conversation>...</conversation>")]

      assert {:ok, "## Goal\nShip it", %{"input_tokens" => 120, "output_tokens" => 30}} =
               summarize.(request, max_tokens: 512)

      assert_received {:client_called, ^request, opts}
      assert opts[:max_tokens] == 512
    end

    test "the server compactor sends the converted history with the compaction trigger and returns the provider's compaction",
         %{tmp_dir: dir} do
      parent = self()
      item = %{"type" => "compaction", "encrypted_content" => "opaque"}

      client = fn _model, messages, opts ->
        send(parent, {:client_called, messages, opts})

        build_stream_response(
          [StreamChunk.content_part(ContentPart.provider_block(:openai_codex, item))],
          %{input_tokens: 900, output_tokens: 40}
        )
      end

      {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client)
      assert {:ok, _prefix} = admitted_prefix(pid)
      assert {:ok, compact} = Native.server_compactor(pid)

      stored = [
        Context.system("instructions"),
        Context.user("fix the parser"),
        Context.assistant("fixed")
      ]

      assert {:ok, message, tokens, %{"input_tokens" => 900}} = compact.(stored)
      assert tokens > 0

      assert_received {:client_called, sent, opts}
      assert [_system, _user, _assistant, trigger] = sent
      assert trigger.metadata.responses_replay.items == [%{"type" => "compaction_trigger"}]
      assert Keyword.has_key?(opts, :on_finch_request)

      # The replacement replays the user's own message, then the compaction item.
      assert [%{"role" => "user"}, ^item] = message.metadata.responses_replay.items
      assert MingaAgent.Session.PortableHistory.native_compaction?(message)
      assert MingaAgent.Session.PortableHistory.origin_of(message)["provider"] == "openai_codex"
    end

    test "an early length stop and a provider overflow error each ask Session to compact and retry",
         %{tmp_dir: dir} do
      early_stop = fn _model, _messages, _opts ->
        build_stream_response([ReqLLM.StreamChunk.text("Sure")], %{}, %{finish_reason: :length})
      end

      overflow = fn _model, _messages, _opts ->
        {:error,
         %{
           status: 400,
           response_body: %{
             "error" => %{"message" => "prompt is too long: 212000 tokens > 200000 maximum"}
           }
         }}
      end

      for client <- [early_stop, overflow] do
        {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client)
        assert :ok = send_prompt(pid, "go on")
        events = collect_run_events()
        assert Enum.any?(events, &match?(%Event.Error{recovery: :compact}, &1))
      end
    end

    test "a length stop after a long answer is not an overflow", %{tmp_dir: dir} do
      client = fn _model, _messages, _opts ->
        build_stream_response([ReqLLM.StreamChunk.text(String.duplicate("word ", 1_000))], %{}, %{
          finish_reason: :length
        })
      end

      {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client)
      assert :ok = send_prompt(pid, "write a lot")
      events = collect_run_events()
      refute Enum.any?(events, &match?(%Event.Error{recovery: :compact}, &1))
    end

    test "thinking levels are validated and cycled, and the chosen level reaches the selected route",
         %{
           tmp_dir: dir
         } do
      test_pid = self()
      model_id = "claude-sonnet-4-20250514"

      client = fn model, _messages, opts ->
        send(test_pid, {:reasoning_request, model, opts})
        build_stream_response([ReqLLM.StreamChunk.text("ok")])
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          model_selection:
            ModelSelectionFixture.selection(
              request_provider: :anthropic,
              model_id: model_id,
              reasoning: %{effort: "off", options: ["off", "low", "medium", "high"]}
            ),
          llm_client: client
        )

      assert {:error, :unsupported} = Native.server_compactor(pid)

      for level <- ["low", "medium", "high", "off"] do
        assert :ok = Native.set_thinking_level(pid, level)
      end

      assert {:error, _reason} = Native.set_thinking_level(pid, "turbo")
      assert {:ok, %{thinking_level: "off"}} = Native.get_state(pid)

      for level <- ["low", "medium", "high", "off"] do
        assert {:ok, %{"level" => ^level}} = Native.cycle_thinking_level(pid)
      end

      assert :ok = Native.set_thinking_level(pid, "high")
      assert :ok = send_prompt(pid, "test")
      assert_receive {:reasoning_request, %LLMDB.Model{provider_model_id: ^model_id}, opts}
      assert opts[:reasoning_effort] == :high
      collect_run_events()
    end
  end

  describe "new_session" do
    test "resets conversation context", %{tmp_dir: dir} do
      {:ok, pid} = start_provider(tmp_dir: dir)

      assert :ok = Native.new_session(pid)
      assert {:ok, state} = Native.get_state(pid)
      assert state.is_streaming == false
    end
  end

  # ── Streaming tests ─────────────────────────────────────────────────────────

  describe "send_prompt streaming" do
    test "rejects a turn when the exact route does not explicitly support tools", %{
      tmp_dir: dir
    } do
      selection =
        ModelSelectionFixture.selection(
          display_name: "Text Only",
          capabilities: %{tools: :unknown, images: false, streaming: true}
        )

      test_pid = self()

      client = fn _model, _messages, _opts ->
        send(test_pid, :unsupported_tool_request_started)
        {:error, :unexpected_request}
      end

      tool =
        ReqLLM.Tool.new!(
          name: "inspect_project",
          description: "Read project information",
          parameter_schema: [],
          callback: fn _args -> {:ok, "project information"} end
        )

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          model_selection: selection,
          llm_client: client,
          tools: [tool]
        )

      assert {:error, message} = send_prompt(pid, "Inspect the project")
      assert message =~ "does not explicitly support tools"
      assert message =~ "Choose a tool-capable route"
      refute_received :unsupported_tool_request_started
      assert {:ok, %{is_streaming: false}} = Native.get_state(pid)
    end

    test "a text-only route with an empty retained list sends no Help schema or hint", %{
      tmp_dir: dir
    } do
      selection =
        ModelSelectionFixture.selection(
          display_name: "Text Only",
          capabilities: %{tools: :unknown, images: false, streaming: true}
        )

      owner = self()

      client = fn model, messages, options ->
        send(owner, {:text_only_request, messages, options})
        :ok = Minga.Test.SessionCase.admit_mock_request!(messages, options)

        MingaAgent.Test.PrefixSessionCase.stream_response(model, [
          ReqLLM.StreamChunk.text("finished"),
          ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
        ])
      end

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          model_selection: selection,
          llm_client: client,
          tool_allowlist: []
        )

      assert :ok = send_prompt(pid, "Write a short reply")
      assert_receive {:text_only_request, [instructions | _], options}
      assert Keyword.get(options, :tools, []) == []
      refute Enum.map_join(instructions.content, "", & &1.text) =~ "## Extending Minga"
    end

    test "rejects image history when the exact route does not support images", %{tmp_dir: dir} do
      selection =
        ModelSelectionFixture.selection(
          display_name: "No Images",
          capabilities: %{tools: true, images: false, streaming: true}
        )

      {:ok, pid} = start_provider(tmp_dir: dir, model_selection: selection)
      image = ContentPart.image(<<0, 1, 2>>, "image/png")

      assert {:error, message} = send_prompt(pid, [image])
      assert message =~ "does not explicitly support image input"
      assert message =~ "Choose an image-capable route"
      assert {:ok, %{is_streaming: false}} = Native.get_state(pid)
    end

    test "emits start, text, thinking, and end events", %{tmp_dir: dir} do
      chunks = [
        ReqLLM.StreamChunk.thinking("Let me think..."),
        ReqLLM.StreamChunk.text("Hello "),
        ReqLLM.StreamChunk.text("world!"),
        ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
      ]

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          # This contract exercises streaming, not cold-catalog pricing.
          llm_client:
            fake_llm_client(chunks, %{input_tokens: 10, output_tokens: 5, total_cost: 0.001})
        )

      assert :ok = send_prompt(pid, "Hi")

      events = collect_run_events()
      assert %Event.AgentStart{} = Enum.at(events, 0)

      assert [%Event.ThinkingDelta{delta: "Let me think..."}] =
               Enum.filter(events, &match?(%Event.ThinkingDelta{}, &1))

      assert Enum.map(Enum.filter(events, &match?(%Event.TextDelta{}, &1)), & &1.delta) == [
               "Hello ",
               "world!"
             ]

      assert %Event.AgentEnd{
               usage: %TurnUsage{
                 input: 10,
                 output: 5,
                 cost: 0.001,
                 tokens_provenance: :reported,
                 cost_provenance: :estimated
               },
               outcome: %{messages: messages}
             } = List.last(events)

      assert %ReqLLM.Message{role: :assistant, content: content} = List.last(messages)
      text = for %ContentPart{type: :text, text: text} <- content, do: text
      assert IO.iodata_to_binary(text) == "Hello world!"
    end

    test "distinguishes provider_cost from catalog total_cost and requires both input/output reported",
         %{tmp_dir: dir} do
      chunks = [
        ReqLLM.StreamChunk.text("ok"),
        ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
      ]

      {:ok, pid_provider_cost} =
        start_provider(
          tmp_dir: dir,
          llm_client:
            fake_llm_client(chunks, %{
              input_tokens: 10,
              output_tokens: 5,
              provider_cost: %{cost: 0.002, byok: false, upstream_cost: nil},
              total_cost: 0.999,
              usage_reported: %{
                input: true,
                output: true,
                cache_read: false,
                cache_write: false
              }
            })
        )

      assert :ok = send_prompt(pid_provider_cost, "Hi")
      events = collect_run_events()

      assert %Event.AgentEnd{
               usage: %TurnUsage{
                 input: 10,
                 output: 5,
                 cost: 0.002,
                 tokens_provenance: :reported,
                 cost_provenance: :reported,
                 cache_read_reported?: false,
                 cache_write_reported?: false
               }
             } = List.last(events)

      {:ok, pid_string_provider_cost} =
        start_provider(
          tmp_dir: dir,
          llm_client:
            fake_llm_client(chunks, %{
              :input_tokens => 10,
              :output_tokens => 5,
              "provider_cost" => %{cost: 0.002, byok: false, upstream_cost: nil},
              :total_cost => 0.999,
              :usage_reported => %{
                input: true,
                output: true,
                cache_read: false,
                cache_write: false
              }
            })
        )

      assert :ok = send_prompt(pid_string_provider_cost, "Hi")
      string_events = collect_run_events()

      assert %Event.AgentEnd{
               usage: %TurnUsage{
                 input: 10,
                 output: 5,
                 cost: 0.002,
                 tokens_provenance: :reported,
                 cost_provenance: :reported,
                 cache_read_reported?: false,
                 cache_write_reported?: false
               }
             } = List.last(string_events)

      {:ok, pid_partial} =
        start_provider(
          tmp_dir: dir,
          llm_client:
            fake_llm_client(chunks, %{
              input_tokens: 10,
              output_tokens: 0,
              usage_reported: %{input: true, output: false}
            })
        )

      assert :ok = send_prompt(pid_partial, "Hi")
      events_partial = collect_run_events()

      assert %Event.AgentEnd{
               usage: %TurnUsage{
                 tokens_provenance: :unknown,
                 cost_provenance: :unknown
               }
             } = List.last(events_partial)

      {:ok, pid_partial_cost} =
        start_provider(
          tmp_dir: dir,
          llm_client:
            fake_llm_client(chunks, %{
              input_tokens: 10,
              output_tokens: 0,
              total_cost: 0.001,
              usage_reported: %{input: true, output: false}
            })
        )

      assert :ok = send_prompt(pid_partial_cost, "Hi")
      events_partial_cost = collect_run_events()

      assert %Event.AgentEnd{
               usage: %TurnUsage{
                 cost: 0.001,
                 tokens_provenance: :unknown,
                 cost_provenance: :estimated
               }
             } = List.last(events_partial_cost)
    end

    test "accumulates usage across intermediate tool-call responses and final response",
         %{tmp_dir: dir} do
      File.write!(Path.join(dir, "note.txt"), "hello")
      call_count = :counters.new(1, [:atomics])

      client = fn _model, _messages, _opts ->
        n = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        if n == 0 do
          [
            StreamChunk.tool_call("read_file", %{"path" => "note.txt"}, %{id: "tc_1", index: 0}),
            StreamChunk.meta(%{finish_reason: :tool_use})
          ]
          |> build_stream_response(%{
            input_tokens: 100,
            output_tokens: 20,
            provider_cost: 0.01,
            usage_reported: %{input: true, output: true}
          })
        else
          [StreamChunk.text("done"), StreamChunk.meta(%{finish_reason: :stop})]
          |> build_stream_response(%{
            input_tokens: 150,
            output_tokens: 30,
            provider_cost: 0.02,
            usage_reported: %{input: true, output: true}
          })
        end
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          retain_artifacts?: true,
          tools: Tools.all(project_root: dir),
          llm_client: client
        )

      assert :ok = send_prompt(pid, "Run tool")
      events = collect_run_events()

      assert %Event.AgentEnd{
               usage:
                 %TurnUsage{
                   input: 250,
                   output: 50,
                   tokens_provenance: :reported,
                   cost_provenance: :reported
                 } = total
             } = List.last(events)

      assert_in_delta total.cost, 0.03, 0.000001
    end

    test "preserves billed tool-round usage when the next provider call fails", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "note.txt"), "hello")
      call_count = :counters.new(1, [:atomics])

      client = fn _model, _messages, _opts ->
        n = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        if n == 0 do
          [
            StreamChunk.tool_call("read_file", %{"path" => "note.txt"}, %{id: "tc_1", index: 0}),
            StreamChunk.meta(%{finish_reason: :tool_use})
          ]
          |> build_stream_response(%{
            input_tokens: 5,
            output_tokens: 2,
            provider_cost: %{cost: 0.001, byok: false, upstream_cost: nil},
            usage_reported: %{input: true, output: true}
          })
        else
          {:error, :service_unavailable}
        end
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          retain_artifacts?: true,
          tools: Tools.all(project_root: dir),
          llm_client: client
        )

      assert :ok = send_prompt(pid, "Run tool then fail")
      events = collect_run_events()

      assert Enum.any?(events, &match?(%Event.Error{}, &1))

      assert %Event.AgentEnd{
               usage: %TurnUsage{
                 input: 5,
                 output: 2,
                 cost: 0.001,
                 tokens_provenance: :reported,
                 cost_provenance: :reported
               }
             } = List.last(events)

      assert {:ok, %{session_cost: 0.001}} = Call.call(pid, :get_budget)
    end

    test "emits completed tool-round usage when aborted during the next provider call", %{
      tmp_dir: dir
    } do
      File.write!(Path.join(dir, "note.txt"), "hello")
      test_pid = self()
      call_count = :counters.new(1, [:atomics])

      client = fn _model, _messages, _opts ->
        n = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        if n == 0 do
          [
            StreamChunk.tool_call("read_file", %{"path" => "note.txt"}, %{id: "tc_1", index: 0}),
            StreamChunk.meta(%{finish_reason: :tool_use})
          ]
          |> build_stream_response(%{
            input_tokens: 5,
            output_tokens: 2,
            provider_cost: %{cost: 0.001, byok: false, upstream_cost: nil},
            usage_reported: %{input: true, output: true}
          })
        else
          send(test_pid, :round_two_started)

          receive do
            :never -> {:error, :unreachable}
          end
        end
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          retain_artifacts?: true,
          tools: Tools.all(project_root: dir),
          llm_client: client
        )

      assert :ok = send_prompt(pid, "Run tool then abort")
      assert_receive :round_two_started

      request_id =
        :sys.get_state(pid).execution
        |> MingaAgent.Providers.Native.ExecutionState.request()
        |> Map.fetch!(:request_id)

      assert :ok = Native.abort(pid, request_id)

      assert_receive {:agent_aborted_usage, ^request_id,
                      %TurnUsage{
                        input: 5,
                        output: 2,
                        cost: 0.001,
                        tokens_provenance: :reported,
                        cost_provenance: :reported
                      }}

      assert :ok = Native.abort(pid, request_id)
      refute_receive {:agent_aborted_usage, ^request_id, _}, 50

      assert {:ok, %{session_cost: 0.001}} = Call.call(pid, :get_budget)
    end

    test "marks AgentEnd usage incomplete when a tool round omits usage", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "note.txt"), "hello")
      call_count = :counters.new(1, [:atomics])

      client = fn _model, _messages, _opts ->
        n = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        if n == 0 do
          [
            StreamChunk.tool_call("read_file", %{"path" => "note.txt"}, %{id: "tc_1", index: 0}),
            StreamChunk.meta(%{finish_reason: :tool_use})
          ]
          |> build_stream_response(nil)
        else
          [StreamChunk.text("done"), StreamChunk.meta(%{finish_reason: :stop})]
          |> build_stream_response(%{
            input_tokens: 150,
            output_tokens: 30,
            provider_cost: 0.02,
            usage_reported: %{input: true, output: true}
          })
        end
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          retain_artifacts?: true,
          tools: Tools.all(project_root: dir),
          llm_client: client
        )

      assert :ok = send_prompt(pid, "Run tool with omitted usage")
      events = collect_run_events()

      assert %Event.AgentEnd{
               usage: %TurnUsage{
                 input: 150,
                 output: 30,
                 cost: 0.02,
                 tokens_provenance: :unknown,
                 cost_provenance: :unknown,
                 cache_read_reported?: false,
                 cache_write_reported?: false,
                 missing_usage?: true
               }
             } = List.last(events)
    end
  end

  test "a native turn counts the full context once whether cache usage is separate, included, or contributed",
       %{tmp_dir: dir} do
    separate = %{
      input_tokens: 2_000,
      cache_read_tokens: 70_000,
      cache_write_tokens: 8_000,
      input_includes_cached: false,
      output_tokens: 5
    }

    included = %{
      input_tokens: 60_000,
      cache_read_tokens: 40_000,
      input_includes_cached: true,
      output_tokens: 6
    }

    {:ok, route_usage} =
      RouteUsage.new(
        input_tokens: 2_000,
        cache_read_tokens: 70_000,
        cache_write_tokens: 8_000,
        output_tokens: 5
      )

    requests = :atomics.new(1, [])

    client = fn model, messages, _opts ->
      case :atomics.add_get(requests, 1, 1) do
        1 ->
          build_stream_response([StreamChunk.text("separate")], separate)

        2 ->
          build_stream_response([StreamChunk.text("included")], included)

        3 ->
          response = %RouteResponse{
            events: [{:text, "contributed"}, {:usage, route_usage}, {:finish, :stop}],
            cancel: fn -> :ok end
          }

          InferenceRouteResponse.to_stream_response(response, model, messages)
      end
    end

    {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client)

    for {label, tokens} <- [{"separate", 80_005}, {"included", 60_006}, {"contributed", 80_005}] do
      assert :ok = send_prompt(pid, label)
      assert %Event.AgentEnd{outcome: %{messages: messages}} = completed_run(pid)
      assert %{metadata: %{"minga_usage" => %{"tokens" => ^tokens}}} = List.last(messages)
    end

    assert :atomics.get(requests, 1) == 3
  end

  describe "send_prompt with tool calls" do
    @tag :tmp_dir
    test "Session owner death terminates an admitted effect worker", %{tmp_dir: dir} do
      test_pid = self()

      tool =
        ReqLLM.Tool.new!(
          name: "owner_lifecycle_effect",
          description: "Waits until its Session owner is gone",
          parameter_schema: [],
          callback: fn _args ->
            send(test_pid, {:owner_effect_started, self()})

            receive do
              :allow_effect_completion ->
                send(test_pid, :owner_effect_completed)
                {:ok, "completed"}
            end
          end
        )

      client = fn _model, _messages, _opts ->
        build_stream_response([
          ReqLLM.StreamChunk.tool_call("owner_lifecycle_effect", %{}, %{
            id: "tc_owner_lifecycle",
            index: 0
          }),
          ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
        ])
      end

      subscriber =
        start_effect_barrier_subscriber(
          self(),
          {:ok, "owner-checkpoint"},
          {:ok, nil}
        )

      Process.unlink(subscriber)

      manager = start_effect_registration_manager(self())
      Process.unlink(manager)

      {:ok, provider} =
        start_provider(
          tmp_dir: dir,
          subscriber: subscriber,
          llm_client: client,
          tools: [tool],
          session_manager: manager
        )

      Process.unlink(provider)
      provider_ref = Process.monitor(provider)
      subscriber_ref = Process.monitor(subscriber)

      assert :ok = send_prompt(provider, "run one effect")
      assert_receive {:admission_attempt, _, _, "tc_owner_lifecycle", _, _}
      assert_receive {:owner_effect_started, worker}
      worker_ref = Process.monitor(worker)

      assert_receive {
        :session_effect_workers_registered,
        ^subscriber,
        ^provider,
        [^worker]
      }

      Process.exit(subscriber, :kill)

      assert_receive {:DOWN, ^subscriber_ref, :process, ^subscriber, :killed}
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, _reason}
      assert_receive {:DOWN, ^provider_ref, :process, ^provider, _reason}
      refute_received :owner_effect_completed
    end

    test "checkpoint persistence failure prevents admission and tool execution", %{tmp_dir: dir} do
      marker = Path.join(dir, "checkpoint-barrier-effect-ran")

      tool =
        ReqLLM.Tool.new!(
          name: "checkpoint_barrier_effect",
          description: "Must not execute without a durable provider checkpoint",
          parameter_schema: [],
          callback: fn _args ->
            File.write!(marker, "ran")
            {:ok, "executed"}
          end
        )

      client = fn _model, _messages, _opts ->
        build_stream_response([
          ReqLLM.StreamChunk.tool_call("checkpoint_barrier_effect", %{}, %{
            id: "tc_checkpoint_failure",
            index: 0
          }),
          ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
        ])
      end

      subscriber =
        start_effect_barrier_subscriber(
          self(),
          {:error, {:tool_checkpoint_failed, :disk_full}},
          :ok
        )

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          subscriber: subscriber,
          llm_client: client,
          tools: [tool]
        )

      assert :ok = send_prompt(pid, "run it")
      events = collect_run_events()
      refute Enum.any?(events, &match?(%Event.ToolStart{}, &1))

      assert_receive {:checkpoint_attempt, _request_id, messages, [call]}
      [assistant_message | _rest] = Enum.reverse(messages)
      assert assistant_message.role == :assistant
      assert Enum.map(assistant_message.tool_calls, & &1.id) == ["tc_checkpoint_failure"]
      assert call.tool_call_id == "tc_checkpoint_failure"
      drain_provider_events(subscriber, pid)
      refute_received {:admission_attempt, _, _, _, _, _}
      refute File.exists?(marker)
    end

    test "ambiguous admission failure aborts before execution and model continuation", %{
      tmp_dir: dir
    } do
      test_pid = self()
      call_count = :counters.new(1, [:atomics])

      tool =
        ReqLLM.Tool.new!(
          name: "admission_barrier_effect",
          description: "Must not execute without durable single-attempt admission",
          parameter_schema: [],
          callback: fn _args ->
            send(test_pid, :admission_barrier_effect_executed)
            {:ok, "executed"}
          end
        )

      client = fn _model, _messages, _opts ->
        :counters.add(call_count, 1, 1)

        build_stream_response([
          ReqLLM.StreamChunk.tool_call("admission_barrier_effect", %{}, %{
            id: "tc_admission_failure",
            index: 0
          }),
          ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
        ])
      end

      subscriber =
        start_effect_barrier_subscriber(
          self(),
          {:ok, "checkpoint-admission-failure"},
          {:error, {:effect_admission_failed, :journal_unavailable}}
        )

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          subscriber: subscriber,
          llm_client: client,
          tools: [tool]
        )

      assert :ok = send_prompt(pid, "run it")
      events = collect_run_events()

      assert_receive {:admission_attempt, _request_id, "checkpoint-admission-failure",
                      "tc_admission_failure", "admission_barrier_effect", %{}}

      refute_received {:terminal_persistence_attempt, _, _, _, _}
      assert Enum.any?(events, &match?(%Event.Error{}, &1))
      assert Enum.any?(events, &match?(%Event.AgentEnd{outcome: nil}, &1))
      assert :counters.get(call_count, 1) == 1
      refute_received :admission_barrier_effect_executed
    end

    test "terminal persistence retries never invoke an admitted effect twice", %{tmp_dir: dir} do
      invocation_count = :counters.new(1, [:atomics])
      model_call_count = :counters.new(1, [:atomics])

      tool =
        ReqLLM.Tool.new!(
          name: "outcome_retry_effect",
          description: "Executes once while terminal persistence retries",
          parameter_schema: [],
          callback: fn _args ->
            :counters.add(invocation_count, 1, 1)
            inline_tool_result("executed once")
          end
        )

      client = fn _model, _messages, _opts ->
        count = :counters.get(model_call_count, 1)
        :counters.add(model_call_count, 1, 1)

        if count == 0 do
          build_stream_response([
            ReqLLM.StreamChunk.tool_call("outcome_retry_effect", %{}, %{
              id: "tc_outcome_retry",
              index: 0
            }),
            ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
          ])
        else
          build_stream_response([
            ReqLLM.StreamChunk.text("Recovered the recorded result."),
            ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
          ])
        end
      end

      subscriber =
        start_effect_barrier_subscriber(
          self(),
          {:ok, "checkpoint-outcome-retry"},
          {:ok, nil},
          [
            {:error, {:tool_outcome_persistence_failed, :disk_busy}},
            {:error, {:tool_outcome_persistence_failed, :disk_busy}},
            :ok
          ]
        )

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          subscriber: subscriber,
          llm_client: client,
          tools: [tool]
        )

      assert :ok = send_prompt(pid, "run it")
      events = collect_run_events()
      assert Enum.any?(events, &match?(%Event.ToolEnd{outcome: :complete, reason: nil}, &1))

      assert_receive {:terminal_persistence_attempt, _, "checkpoint-outcome-retry",
                      "tc_outcome_retry", result_message}

      assert result_message.metadata.tool_outcome == :complete
      refute result_message.metadata.is_error

      assert_receive {:terminal_persistence_attempt, _, "checkpoint-outcome-retry",
                      "tc_outcome_retry", _}

      assert_receive {:terminal_persistence_attempt, _, "checkpoint-outcome-retry",
                      "tc_outcome_retry", _}

      assert :counters.get(invocation_count, 1) == 1
    end

    test "uncertain terminal saves withhold ToolEnd and the next model request", %{tmp_dir: dir} do
      invocations = :counters.new(1, [:atomics])
      requests = :counters.new(1, [:atomics])

      tool =
        ReqLLM.Tool.new!(
          name: "unsaved_effect",
          description: "Keeps an admitted result unsaved",
          parameter_schema: [],
          callback: fn _ ->
            :counters.add(invocations, 1, 1)
            inline_tool_result("effect result")
          end
        )

      client = fn _model, _messages, _opts ->
        :counters.add(requests, 1, 1)

        build_stream_response([
          ReqLLM.StreamChunk.tool_call("unsaved_effect", %{}, %{id: "unsaved-call", index: 0}),
          ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
        ])
      end

      subscriber =
        start_effect_barrier_subscriber(
          self(),
          {:ok, "unsaved-checkpoint"},
          {:ok, nil},
          List.duplicate({:error, {:tool_outcome_persistence_failed, :disk_busy}}, 3)
        )

      {:ok, pid} =
        start_provider(tmp_dir: dir, subscriber: subscriber, llm_client: client, tools: [tool])

      assert :ok = send_prompt(pid, "run once")
      events = collect_run_events()
      refute Enum.any?(events, &match?(%Event.ToolEnd{}, &1))
      assert Enum.any?(events, &match?(%Event.Error{}, &1))
      assert Enum.any?(events, &match?(%Event.AgentEnd{outcome: nil}, &1))
      assert :counters.get(invocations, 1) == 1
      assert :counters.get(requests, 1) == 1

      for _ <- 1..3 do
        assert_receive {:terminal_persistence_attempt, _, "unsaved-checkpoint", "unsaved-call",
                        message}

        assert message.metadata.tool_outcome == :complete
        assert message.metadata.output.view == "effect result"
      end
    end

    test "structured final-start refusal retains denial in events and durable metadata",
         %{tmp_dir: dir} do
      owner = self()
      requests = :counters.new(1, [:atomics])

      tool =
        ReqLLM.Tool.new!(
          name: "refused_effect",
          description: "Must not execute",
          parameter_schema: [],
          callback: fn _ ->
            send(owner, :unexpected_execution)
            {:ok, "executed"}
          end
        )

      client = fn _model, messages, _opts ->
        :counters.add(requests, 1, 1)

        if :counters.get(requests, 1) == 1 do
          build_stream_response([
            ReqLLM.StreamChunk.tool_call("refused_effect", %{}, %{id: "refused-call", index: 0}),
            ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
          ])
        else
          send(owner, {:projected_messages, messages})
          build_stream_response([ReqLLM.StreamChunk.text("refusal received")])
        end
      end

      subscriber =
        start_effect_barrier_subscriber(
          self(),
          {:ok, "refused-checkpoint"},
          {:refused, :declaration_revoked}
        )

      {:ok, pid} =
        start_provider(tmp_dir: dir, subscriber: subscriber, llm_client: client, tools: [tool])

      assert :ok = send_prompt(pid, "request")
      events = collect_run_events()

      assert Enum.any?(
               events,
               &match?(%Event.ToolEnd{outcome: :denied, reason: nil, is_error: true}, &1)
             )

      refute_received :unexpected_execution

      assert_receive {:terminal_persistence_attempt, _, "refused-checkpoint", "refused-call",
                      saved}

      assert saved.metadata.tool_outcome == :denied
      assert saved.metadata.is_error
      assert_receive {:projected_messages, messages}
      result = Enum.find(messages, &(&1.role == :tool))
      refute Map.has_key?(result.metadata, :tool_outcome)
      refute Map.has_key?(result.metadata, :tool_outcome_reason)
      assert result.metadata.is_error
    end

    test "captures separate changes for writes in two turns that reuse one call ID", %{
      tmp_dir: dir
    } do
      {:ok, root} = Minga.Project.Root.canonical_path(dir)

      writes =
        for {name, before, updated} <- [
              {"first.txt", "before one\n", "first result\n"},
              {"second.txt", "longer second input\n", "second result\nwith another line\n"}
            ] do
          path = Path.join(root, name)
          File.write!(path, before)

          args = %{
            "path" => name,
            "mode" => "replace",
            "content" => updated,
            "expected_revision" => FileMutation.revision(before, nil, {:project_view, path})
          }

          {args, path, before, updated}
        end

      calls = :atomics.new(1, [])

      client = fn _model, _messages, _opts ->
        call = :atomics.add_get(calls, 1, 1) - 1

        if rem(call, 2) == 0 do
          {args, _, _, _} = Enum.at(writes, div(call, 2))

          build_stream_response([
            StreamChunk.tool_call("write_file", args, %{id: "tc_1", index: 0}),
            StreamChunk.meta(%{finish_reason: :tool_use})
          ])
        else
          build_stream_response([StreamChunk.text("written")])
        end
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: root,
          llm_client: client,
          retain_artifacts?: true,
          tools: nil,
          config: agent_config(tool_approval: :none)
        )

      keys =
        for {args, path, before, updated} <- writes do
          assert :ok = send_prompt(pid, "Write #{args["path"]}")
          events = collect_run_events()
          await_native_idle(pid)

          assert [%Event.ToolStart{name: "write_file", tool_call_id: "tc_1", invocation_key: key}] =
                   Enum.filter(events, &match?(%Event.ToolStart{}, &1))

          assert {request, checkpoint, "tc_1"} = key
          assert is_binary(request) and is_binary(checkpoint)

          assert_receive {:native_file_completion, ^key,
                          %FileChange{
                            identity: ^key,
                            path: ^path,
                            source_verified?: true,
                            before: before_ref,
                            after: after_ref
                          }}

          assert before_ref.bytes == byte_size(before)
          assert after_ref.bytes == byte_size(updated)

          assert [
                   %Event.ToolFileChanged{
                     path: ^path,
                     before_content: ^before,
                     after_content: ^updated
                   }
                 ] =
                   Enum.filter(events, &match?(%Event.ToolFileChanged{}, &1))

          assert Enum.any?(
                   events,
                   &match?(%Event.ToolEnd{name: "write_file", is_error: false}, &1)
                 )

          assert Enum.any?(events, &match?(%Event.TextDelta{}, &1))
          assert Enum.any?(events, &match?(%Event.AgentEnd{outcome: %{}}, &1))
          assert File.read!(path) == updated
          key
        end

      assert [first_key, second_key] = keys
      refute first_key == second_key
    end

    test "ToolEnd separates capture loss from the command's observed exit", %{tmp_dir: dir} do
      view = "partial command output"
      size = byte_size(view)
      {:ok, range} = Range.new(:captured_prefix, :bytes, 0, size, :unknown)

      cases = [
        {"byte-cutoff", :capture_byte_limit, {:completed, 0}, :complete,
         "[Command exited with status 0. Output capture is incomplete: byte limit reached.]\n"},
        {"partial", :session_disk_quota, {:completed, 0}, :complete,
         "[Command exited with status 0. Output capture is incomplete: session disk quota.]\n"},
        {"nonzero", :disk_full, {:failed, 7}, :error,
         "[Command exited with status 7. Output capture is incomplete: disk full.]\n"},
        {"unobserved", :disk_full, {:failed, nil}, :error, ""}
      ]

      results =
        Map.new(cases, fn {id, reason, verdict, _outcome, _notice} ->
          {:ok, output} = Output.new(view, {:incomplete, reason}, range)
          {id, Output.with_job_verdict(output, verdict)}
        end)

      # JobOwnerTest exercises how the real runner produces verdicts when capture
      # fails. Here the callback supplies its result at Native's executor boundary.
      shell =
        declared_tool("shell", :read_only, &Output.result(Map.fetch!(results, &1["command"])))

      client = fn _model, messages, _opts ->
        case List.last(messages) do
          %{role: :user} ->
            calls =
              Enum.with_index(cases, fn {id, _, _, _, _}, index ->
                StreamChunk.tool_call("shell", %{"command" => id}, %{id: id, index: index})
              end)

            build_stream_response(
              Enum.concat(calls, [StreamChunk.meta(%{finish_reason: :tool_use})])
            )

          %{role: :tool} ->
            build_stream_response([StreamChunk.text("done")])
        end
      end

      {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client, tools: [shell])
      assert :ok = send_prompt(pid, "Run the commands")
      events = collect_run_events()
      assert %Event.AgentEnd{outcome: %{}} = List.last(events)

      ends = Map.new(for %Event.ToolEnd{tool_call_id: id} = event <- events, do: {id, event})

      for {id, _reason, _verdict, outcome, notice} <- cases do
        output = Map.fetch!(results, id)
        is_error = outcome == :error
        result = notice <> view

        assert %Event.ToolEnd{
                 name: "shell",
                 outcome: ^outcome,
                 is_error: ^is_error,
                 result: ^result,
                 output: ^output
               } = Map.fetch!(ends, id)
      end
    end

    test "unsupported retained images return an ordinary tool error and the loop continues", %{
      tmp_dir: dir
    } do
      File.open!(Path.join(dir, "large.png"), [:write, :binary], fn file ->
        header = <<137, 80, 78, 71, 13, 10, 26, 10>>
        assert :ok = IO.binwrite(file, header)
        assert {:ok, _offset} = :file.position(file, {:cur, 6 * 1_024 * 1_024 - 1})
        assert :ok = IO.binwrite(file, <<0>>)
      end)

      test_pid = self()
      call_count = :counters.new(1, [:atomics])

      client = fn _model, messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        if count == 0 do
          build_stream_response([
            ReqLLM.StreamChunk.tool_call("read_file", %{"path" => "large.png"}, %{
              id: "tc_unsupported_image",
              index: 0
            }),
            ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
          ])
        else
          send(test_pid, {:unsupported_image_continuation, messages})

          build_stream_response([
            ReqLLM.StreamChunk.text("I will use a text alternative."),
            ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
          ])
        end
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: client,
          retain_artifacts?: true,
          tools: Tools.all(project_root: dir)
        )

      assert :ok = send_prompt(pid, "Read large.png")
      events = collect_run_events()

      assert_receive {:unsupported_image_continuation, messages}
      tool_message = Enum.find(messages, &(&1.role == :tool))
      assert tool_message.metadata.is_error == true

      assert tool_message_text(tool_message) =~
               "selected protocol does not support images in tool results"

      refute Enum.any?(tool_message.content, &(&1.type == :image))

      assert Enum.any?(
               events,
               &match?(%Event.ToolEnd{name: "read_file", is_error: true}, &1)
             )

      refute Enum.any?(events, &match?(%Event.Error{}, &1))
      assert :counters.get(call_count, 1) == 2
    end

    test "multiple retained images hydrate with one store lookup and keep durable references", %{
      tmp_dir: dir
    } do
      image = <<137, 80, 78, 71, 13, 10, 26, 10>> <> :binary.copy("retained-image", 8_000)
      assert byte_size(image) > 64 * 1_024
      File.write!(Path.join(dir, "exact.png"), image)
      parent = self()
      call_count = :counters.new(1, [:atomics])

      selection =
        ModelSelectionFixture.selection(
          request_provider: :openai_codex,
          model_id: "gpt-6.1-sol",
          capabilities: %{
            tools: true,
            images: true,
            tool_result_images: true,
            streaming: true
          }
        )

      client = fn model, messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        if count == 0 do
          build_stream_response([
            ReqLLM.StreamChunk.tool_call("read_file", %{"path" => "exact.png"}, %{
              id: "tc_image_first",
              index: 0
            }),
            ReqLLM.StreamChunk.tool_call("read_file", %{"path" => "exact.png"}, %{
              id: "tc_image_second",
              index: 1
            }),
            ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
          ])
        else
          request =
            ReqLLM.Providers.Anthropic.encode_body(%Req.Request{
              options: [context: Context.new(messages), model: model.id, stream: false]
            })

          wire = request |> Req.Steps.encode_body() |> Map.fetch!(:body) |> IO.iodata_to_binary()
          send(parent, {:supported_image_wire, wire})

          build_stream_response([
            ReqLLM.StreamChunk.text("The images arrived."),
            ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
          ])
        end
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          model_selection: selection,
          llm_client: client,
          retain_artifacts?: true,
          tools: Tools.all(project_root: dir)
        )

      assert :ok = send_prompt(pid, "Read exact.png twice")
      events = collect_run_events()
      assert_received :artifact_store_requested
      refute_received :artifact_store_requested
      assert_receive {:supported_image_wire, wire}
      results = List.last(JSON.decode!(wire)["messages"])["content"]
      assert Enum.map(results, & &1["tool_use_id"]) == ["tc_image_first", "tc_image_second"]

      for result <- results do
        assert [%{"source" => %{"data" => data}}] =
                 Enum.filter(result["content"], &(&1["type"] == "image"))

        assert Base.decode64!(data) == image
      end

      completed = Enum.find(events, &match?(%Event.AgentEnd{outcome: %{}}, &1))
      durable_results = Enum.filter(completed.outcome.messages, &(&1.role == :tool))
      assert length(durable_results) == 2

      for message <- durable_results do
        refute Enum.any?(message.content, &(&1.type == :image))

        assert [%MingaAgent.Tool.Output.Attachment{media_type: "image/png"}] =
                 message.metadata.output.attachments

        refute String.contains?(wire, message.metadata.output.reference.token)
        refute String.contains?(wire, message.metadata.output.revision.source_id)
      end

      assert :counters.get(call_count, 1) == 2
    end

    test "unavailable image retention blocks transport without fabricating a continuation", %{
      tmp_dir: dir
    } do
      parent = self()
      store = start_retention_store(dir)

      assert {:ok, captured} =
               MingaAgent.Tools.OutputCapture.bytes(
                 store,
                 {:delivery, "checkpoint", "image"},
                 <<137, 80, 78, 71, 13, 10, 26, 10, 1>>,
                 media_type: "image/png"
               )

      assert {:ok, attachment} =
               MingaAgent.Tool.Output.Attachment.image(captured.reference, "fixture.png")

      assert {:ok, output} =
               MingaAgent.Tool.Output.new("[image retained]", :complete, captured.selection,
                 reference: captured.reference,
                 attachments: [attachment]
               )

      selection =
        ModelSelectionFixture.selection(
          request_provider: :openai_codex,
          model_id: "gpt-6.1-sol",
          capabilities: %{tools: true, images: true, tool_result_images: true, streaming: true}
        )

      client = fn _model, _messages, _opts ->
        send(parent, :unexpected_image_request)
        flunk("retained image could not be prepared for transport")
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          model_selection: selection,
          llm_client: client
        )

      messages = [
        Context.user("Read fixture.png"),
        Context.assistant("",
          tool_calls: [ReqLLM.ToolCall.new("image", "read_file", ~s({"path":"fixture.png"}))]
        ),
        Context.tool_result_message("read_file", "image", "[image retained]", %{
          output: output,
          tool_outcome: :complete,
          is_error: false
        }),
        Context.user("Continue")
      ]

      assert {:ok, prefix} = admitted_prefix(pid)

      {events, log} =
        with_log(fn ->
          request = Request.new("image-failure", 1, 0, messages, prefix)
          assert :ok = dispatch_registered(pid, request, &Native.continue/2)
          collect_run_events()
        end)

      assert log =~ ":retention_unavailable"
      assert Enum.any?(events, &match?(%Event.Error{}, &1))
      assert %Event.AgentEnd{outcome: nil} = List.last(events)
      assert_received :artifact_store_requested
      refute_received :unexpected_image_request
      refute_received :artifact_store_requested
    end

    test "encodes the complete assistant response before grouped tool results", %{
      tmp_dir: dir
    } do
      File.write!(Path.join(dir, "test.txt"), "file contents")
      parent = self()
      call_count = :counters.new(1, [:atomics])

      reasoning =
        ReqLLM.Message.ReasoningDetails.from_openai_compatible(
          %{
            "text" => "checking the file",
            "signature" => "opaque-signature",
            "vendor_field" => %{"opaque" => ["keep", 7]}
          },
          :openrouter,
          0
        )

      client = fn model, messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        case count do
          0 ->
            build_stream_response(
              [
                ReqLLM.StreamChunk.text("I will inspect it."),
                ReqLLM.StreamChunk.thinking("checking the file"),
                ReqLLM.StreamChunk.text(" Then I will verify the results."),
                ReqLLM.StreamChunk.tool_call("read_file", %{"path" => "test.txt"}, %{
                  id: "tc_first",
                  index: 0
                }),
                ReqLLM.StreamChunk.tool_call("read_file", %{"path" => "test.txt"}, %{
                  id: "tc_second",
                  index: 1
                }),
                ReqLLM.StreamChunk.meta(%{
                  finish_reason: :tool_use,
                  reasoning_details: [reasoning]
                })
              ],
              %{total_cost: 0.001},
              %{response_id: "resp_native_1"}
            )

          1 ->
            request =
              ReqLLM.Providers.OpenRouter.encode_body(%Req.Request{
                options: [context: Context.new(messages), model: model.id, stream: false]
              })

            encoded =
              request
              |> Req.Steps.encode_body()
              |> Map.fetch!(:body)
              |> IO.iodata_to_binary()
              |> JSON.decode!()

            send(parent, {:encoded_continuation, encoded})

            build_stream_response([
              ReqLLM.StreamChunk.text("The file contents are confirmed."),
              ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
            ])
        end
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: client,
          retain_artifacts?: true,
          tools: Tools.all(project_root: dir)
        )

      assert :ok = send_prompt(pid, "Read test.txt twice")
      events = collect_run_events()

      assert_received {:encoded_continuation, %{"messages" => messages}}
      [assistant, first_result, second_result] = Enum.take(messages, -3)

      assert assistant["role"] == "assistant"

      assert assistant["content"] == [
               %{"type" => "text", "text" => "I will inspect it."},
               %{"type" => "text", "text" => " Then I will verify the results."}
             ]

      assert assistant["reasoning_content"] == "checking the file"

      assert [
               %{
                 "signature" => "opaque-signature",
                 "text" => "checking the file",
                 "vendor_field" => %{"opaque" => ["keep", 7]}
               }
             ] = assistant["reasoning_details"]

      refute Enum.any?(messages, &Map.has_key?(&1, "metadata"))

      assert Enum.map(assistant["tool_calls"], fn call ->
               {call["id"], call["function"]["name"], JSON.decode!(call["function"]["arguments"])}
             end) == [
               {"tc_first", "read_file", %{"path" => "test.txt"}},
               {"tc_second", "read_file", %{"path" => "test.txt"}}
             ]

      completed = Enum.find(events, &match?(%Event.AgentEnd{outcome: %{}}, &1))

      assert Enum.find(completed.outcome.messages, &(&1.role == :assistant)).metadata.response_id ==
               "resp_native_1"

      durable_results = Enum.filter(completed.outcome.messages, &(&1.role == :tool))

      assert Enum.all?(durable_results, fn message ->
               match?(%MingaAgent.Tool.Output{reference: %{}}, message.metadata.output)
             end)

      assert [first_durable, second_durable] = durable_results

      assert Enum.map([first_result, second_result], fn result ->
               {result["role"], result["tool_call_id"], result["content"]}
             end) == [
               {"tool", "tc_first", text_content(first_durable)},
               {"tool", "tc_second", text_content(second_durable)}
             ]

      assert Enum.any?(events, &match?(%Event.ThinkingDelta{delta: "checking the file"}, &1))
      assert Enum.count(events, &match?(%Event.ToolEnd{is_error: false}, &1)) == 2

      assert Enum.any?(
               events,
               &match?(%Event.TextDelta{delta: "The file contents are confirmed."}, &1)
             )
    end

    test "invalid declared arguments never build callbacks and corrected Native calls still execute",
         %{
           tmp_dir: dir
         } do
      schema = %{
        "type" => "object",
        "properties" => %{"limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 4}},
        "required" => ["limit"],
        "additionalProperties" => false
      }

      effects = :atomics.new(4, [])
      requests = :atomics.new(1, [])
      names = ["admission_generic", "admission_sdk"]

      specs =
        for {name, index} <- Enum.with_index(names, 1) do
          metadata =
            if name == "admission_sdk" do
              %{
                sdk_input:
                  ReqLLM.Tool.new!(
                    name: name,
                    description: "Inspect bounded entries",
                    parameter_schema: schema,
                    callback: fn _args -> raise "SDK validation must not execute its callback" end
                  )
              }
            else
              %{}
            end

          Spec.new!(
            name: name,
            description: "Inspect bounded entries",
            parameter_schema: schema,
            metadata: metadata,
            context_requirements: [:tool_context],
            build: fn _context ->
              :atomics.add(effects, index, 1)

              fn %{"limit" => limit} ->
                :atomics.add(effects, index + 2, 1)
                {:ok, "inspected #{limit}"}
              end
            end
          )
        end

      first_calls =
        for name <- names, limit <- ["2", 2], do: {name, %{"limit" => limit}}

      client = fn _model, _messages, _opts ->
        chunks =
          if :atomics.add_get(requests, 1, 1) == 1 do
            calls =
              first_calls
              |> Enum.with_index()
              |> Enum.map(fn {{name, args}, index} ->
                StreamChunk.tool_call(name, args, %{id: "admission_#{index}", index: index})
              end)

            Enum.concat(calls, [StreamChunk.meta(%{finish_reason: :tool_use})])
          else
            [StreamChunk.text("done"), StreamChunk.meta(%{finish_reason: :stop})]
          end

        build_stream_response(chunks)
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: client,
          retain_artifacts?: true,
          tools: specs,
          config: agent_config(tool_approval: :none)
        )

      assert :ok = send_prompt(pid, "Inspect bounded entries")
      events = collect_run_events()

      for name <- names do
        results = for %Event.ToolEnd{name: ^name} = result <- events, do: result

        assert [
                 %Event.ToolEnd{is_error: true},
                 %Event.ToolEnd{is_error: false, result: "inspected 2"}
               ] = results
      end

      assert Enum.map(1..4, &:atomics.get(effects, &1)) == [1, 1, 1, 1]
      assert Enum.any?(events, &match?(%Event.TextDelta{delta: "done"}, &1))
    end

    test "executes independent tool calls concurrently and appends results in call order", %{
      tmp_dir: dir
    } do
      test_pid = self()
      release_ref = make_ref()
      messages_ref = make_ref()
      call_count = :counters.new(1, [:atomics])

      slow_tool =
        declared_tool(
          "slow_tool",
          :read_only,
          fn _args ->
            send(test_pid, {:tool_started, "slow_tool", self()})

            receive do
              {^release_ref, :release} -> inline_tool_result("slow result")
            after
              wait_timeout() -> {:error, "slow tool timed out"}
            end
          end
        )

      failing_tool =
        declared_tool(
          "failing_tool",
          :read_only,
          fn _args ->
            send(test_pid, {:tool_started, "failing_tool", self()})
            {:ok, output} = inline_tool_result("boom")
            {:error, output}
          end
        )

      client = fn _model, messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        chunks =
          case count do
            0 ->
              [
                ReqLLM.StreamChunk.tool_call("slow_tool", %{}, %{id: "tc_slow", index: 0}),
                ReqLLM.StreamChunk.tool_call("failing_tool", %{}, %{id: "tc_fail", index: 1}),
                ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
              ]

            _ ->
              send(test_pid, {messages_ref, messages})
              [ReqLLM.StreamChunk.text("done"), ReqLLM.StreamChunk.meta(%{finish_reason: :stop})]
          end

        build_stream_response(chunks)
      end

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: client,
          tools: [slow_tool, failing_tool]
        )

      assert :ok = send_prompt(pid, "Run both tools")
      assert_receive {:agent_provider_event, %Event.AgentStart{}}
      assert_receive {:tool_started, "slow_tool", slow_pid}
      assert_receive {:tool_started, "failing_tool", _failing_pid}

      send(slow_pid, {release_ref, :release})
      events = collect_run_events()

      assert Enum.any?(events, &match?(%Event.ToolEnd{name: "slow_tool", is_error: false}, &1))
      assert Enum.any?(events, &match?(%Event.ToolEnd{name: "failing_tool", is_error: true}, &1))

      assert_received {^messages_ref, messages}
      tool_messages = Enum.filter(messages, fn message -> message.role == :tool end)
      assert Enum.map(tool_messages, & &1.tool_call_id) == ["tc_slow", "tc_fail"]
      assert Enum.map(tool_messages, &tool_message_text/1) == ["slow result", "boom"]
      assert Enum.map(tool_messages, & &1.metadata[:is_error]) == [false, true]
    end

    test "abnormal concurrent tool exit stops model continuation with an unknown effect", %{
      tmp_dir: dir
    } do
      test_pid = self()
      release_ref = make_ref()
      messages_ref = make_ref()
      call_count = :counters.new(1, [:atomics])

      crashing_tool =
        declared_tool(
          "crashing_tool",
          :read_only,
          fn _args ->
            send(test_pid, {:tool_started, "crashing_tool"})
            Process.exit(self(), :kill)
          end
        )

      sibling_tool =
        declared_tool(
          "sibling_tool",
          :read_only,
          fn _args ->
            send(test_pid, {:tool_started, "sibling_tool", self()})

            receive do
              {^release_ref, :release} -> inline_tool_result("sibling result")
            after
              wait_timeout() -> {:error, "sibling tool timed out"}
            end
          end
        )

      client = fn _model, messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        chunks =
          case count do
            0 ->
              [
                ReqLLM.StreamChunk.tool_call("crashing_tool", %{}, %{id: "tc_crash", index: 0}),
                ReqLLM.StreamChunk.tool_call("sibling_tool", %{}, %{id: "tc_sibling", index: 1}),
                ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
              ]

            _ ->
              send(test_pid, {messages_ref, messages})
              [ReqLLM.StreamChunk.text("done"), ReqLLM.StreamChunk.meta(%{finish_reason: :stop})]
          end

        build_stream_response(chunks)
      end

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: client,
          tools: [crashing_tool, sibling_tool]
        )

      assert :ok = send_prompt(pid, "Run both tools")
      assert_receive {:agent_provider_event, %Event.AgentStart{}}
      assert_receive {:tool_started, "crashing_tool"}
      assert_receive {:tool_started, "sibling_tool", sibling_pid}

      send(sibling_pid, {release_ref, :release})
      events = collect_run_events()

      refute Enum.any?(events, &match?(%Event.ToolEnd{name: "crashing_tool"}, &1))
      assert Enum.any?(events, &match?(%Event.ToolEnd{name: "sibling_tool", is_error: false}, &1))
      assert Enum.any?(events, &match?(%Event.AgentEnd{outcome: nil}, &1))
      assert Enum.any?(events, &match?(%Event.Error{}, &1))
      assert :counters.get(call_count, 1) == 1
      refute_received {^messages_ref, _messages}
    end

    test "concurrent tool update events keep streaming while sibling tools run", %{tmp_dir: dir} do
      test_pid = self()
      release_ref = make_ref()
      messages_ref = make_ref()
      tool_event_ref = make_ref()
      provider_holder = start_supervised!({Agent, fn -> nil end})
      call_count = :counters.new(1, [:atomics])

      # The real shell tool spawns an OS process, which is unsafe in this async provider test.
      # This custom tool covers the same provider event path by emitting ToolUpdate from a
      # concurrent tool process without starting a shell.
      streaming_tool =
        declared_tool(
          "streaming_tool",
          :read_only,
          fn _args ->
            provider_pid = Agent.get(provider_holder, & &1)
            send(test_pid, {:streaming_tool_waiting, self()})

            receive do
              {^tool_event_ref, request_id} ->
                send(
                  provider_pid,
                  {:agent_event, request_id,
                   %Event.ToolUpdate{
                     tool_call_id: "tc_stream",
                     name: "shell",
                     partial_result: "stream chunk\n"
                   }}
                )

                inline_tool_result("stream result")
            after
              wait_timeout() -> {:error, "stream update synchronization timed out"}
            end
          end
        )

      sibling_tool =
        declared_tool(
          "stream_sibling_tool",
          :read_only,
          fn _args ->
            send(test_pid, {:tool_started, "stream_sibling_tool", self()})

            receive do
              {^release_ref, :release} -> inline_tool_result("sibling result")
            after
              wait_timeout() -> {:error, "sibling tool timed out"}
            end
          end
        )

      client = fn _model, messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        chunks =
          case count do
            0 ->
              [
                ReqLLM.StreamChunk.tool_call("streaming_tool", %{}, %{id: "tc_stream", index: 0}),
                ReqLLM.StreamChunk.tool_call("stream_sibling_tool", %{}, %{
                  id: "tc_stream_sibling",
                  index: 1
                }),
                ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
              ]

            _ ->
              send(test_pid, {messages_ref, messages})
              [ReqLLM.StreamChunk.text("done"), ReqLLM.StreamChunk.meta(%{finish_reason: :stop})]
          end

        build_stream_response(chunks)
      end

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: client,
          tools: [streaming_tool, sibling_tool]
        )

      Agent.update(provider_holder, fn _old_provider -> pid end)

      assert :ok = send_prompt(pid, "Run both tools")
      assert_receive {:agent_provider_event, %Event.AgentStart{}}
      request = Process.get({NativeProviderFixture, pid, :active_request})
      assert_receive {:streaming_tool_waiting, streaming_tool_pid}
      send(streaming_tool_pid, {tool_event_ref, request.request_id})

      assert_receive {:agent_provider_event,
                      %Event.ToolUpdate{
                        tool_call_id: "tc_stream",
                        name: "shell",
                        partial_result: "stream chunk\n"
                      }}

      assert_receive {:tool_started, "stream_sibling_tool", sibling_pid}
      send(sibling_pid, {release_ref, :release})
      events = collect_run_events()

      assert Enum.any?(
               events,
               &match?(%Event.ToolEnd{name: "streaming_tool", is_error: false}, &1)
             )

      assert Enum.any?(
               events,
               &match?(%Event.ToolEnd{name: "stream_sibling_tool", is_error: false}, &1)
             )

      assert_received {^messages_ref, messages}
      tool_messages = Enum.filter(messages, fn message -> message.role == :tool end)
      assert Enum.map(tool_messages, & &1.tool_call_id) == ["tc_stream", "tc_stream_sibling"]
    end

    test "registration failure cleans up unstarted concurrent tool workers", %{tmp_dir: dir} do
      reject = make_ref()
      names = ["registration_cleanup_one", "registration_cleanup_two"]
      markers = Enum.map(names, &Path.join(dir, &1))

      tools =
        Enum.zip_with(names, markers, fn name, marker ->
          declared_tool(name, :read_only, fn _args ->
            File.write!(marker, "ran")
            {:ok, "ran"}
          end)
        end)

      manager =
        start_effect_registration_manager(self(), fn ->
          receive do
            ^reject -> {:error, :registration_rejected}
          end
        end)

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          subscriber: start_provider_subscriber(self(), nil, []),
          llm_client: tool_call_batch_client(names),
          tools: tools,
          session_manager: manager
        )

      assert :ok = send_prompt(pid, "Run both tools")

      assert_receive {:session_effect_workers_registered, _session, ^pid, [first, second]}

      first_ref = Process.monitor(first)
      second_ref = Process.monitor(second)
      send(manager, reject)

      assert_receive {:DOWN, ^first_ref, :process, ^first, _reason}
      assert_receive {:DOWN, ^second_ref, :process, ^second, _reason}

      for marker <- markers, do: refute(File.exists?(marker))
    end

    test "uses ProjectView-backed tools when project_view is passed to Native.start_link", %{
      tmp_dir: dir
    } do
      root = Path.join(dir, "root")
      File.mkdir_p!(Path.join(root, "lib"))
      path = Path.join(root, "lib/file.txt")
      File.write!(path, "root text")
      buffer = start_supervised!({Minga.Buffer.Process, file_path: path})
      assert :ok = Minga.Buffer.replace_content(buffer, "view text", :user)
      {:ok, project_view} = ProjectView.direct(root)

      call_count = :counters.new(1, [:atomics])

      client = fn _model, _messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        chunks =
          if count == 0 do
            [
              ReqLLM.StreamChunk.tool_call("read_file", %{"path" => "lib/file.txt"}, %{
                id: "tc_project_view",
                index: 0
              }),
              ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
            ]
          else
            [
              ReqLLM.StreamChunk.text("done"),
              ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
            ]
          end

        build_stream_response(chunks)
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: root,
          llm_client: client,
          project_view: project_view,
          retain_artifacts?: true,
          tools: nil
        )

      assert :ok = send_prompt(pid, "Read the file through ProjectView")

      events = collect_run_events()

      assert %Event.ToolEnd{
               result: result,
               is_error: false,
               output: %Output{reference: reference}
             } =
               Enum.find(events, &match?(%Event.ToolEnd{name: "read_file"}, &1))

      assert result =~ "view text"
      assert reference.bytes == byte_size("view text")
    end

    test "tracks delete_file as a file change and marks the file deleted", %{tmp_dir: dir} do
      path = "delete-me.txt"
      absolute_path = Path.join(dir, path)
      File.write!(absolute_path, "delete me")

      call_count = :counters.new(1, [:atomics])

      client = fn _model, _messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        chunks =
          if count == 0 do
            [
              ReqLLM.StreamChunk.tool_call(
                "delete_file",
                %{
                  "path" => path,
                  "expected_revision" =>
                    Minga.Buffer.FileMutation.revision(
                      "delete me",
                      nil,
                      {:project_view, absolute_path}
                    )
                },
                %{
                  id: "tc_delete_file",
                  index: 0
                }
              ),
              ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
            ]
          else
            [
              ReqLLM.StreamChunk.text("deleted"),
              ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
            ]
          end

        build_stream_response(chunks)
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: client,
          retain_artifacts?: true,
          tools: nil,
          config: agent_config(tool_approval: :none)
        )

      assert :ok = send_prompt(pid, "Delete the file")
      events = collect_run_events()

      assert Enum.any?(events, &match?(%Event.ToolStart{name: "delete_file"}, &1))
      assert Enum.any?(events, &match?(%Event.ToolEnd{name: "delete_file", is_error: false}, &1))

      file_changed = Enum.find(events, &match?(%Event.ToolFileChanged{}, &1))
      assert file_changed != nil

      # The change names the file by its real path.
      # On macOS the temp directory sits behind the /var -> /private/var link.
      {:ok, canonical_dir} = Minga.Project.Root.canonical_path(dir)
      assert file_changed.path == Path.join(canonical_dir, path)
      assert file_changed.before_content == "delete me"
      assert file_changed.after_content == :absent
      refute File.exists?(absolute_path)
    end

    test "passes is_error metadata on tool result message when tool fails", %{tmp_dir: dir} do
      test_pid = self()
      call_count = :counters.new(1, [:atomics])
      messages_ref = make_ref()

      client = fn _model, messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)
        send(test_pid, {messages_ref, count, messages})

        chunks =
          if count == 0 do
            [
              ReqLLM.StreamChunk.tool_call("read_file", %{"path" => "nonexistent.txt"}, %{
                id: "tc_err",
                index: 0
              }),
              ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
            ]
          else
            [
              ReqLLM.StreamChunk.text("That file doesn't exist."),
              ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
            ]
          end

        build_stream_response(chunks)
      end

      tools = Tools.all(project_root: dir)

      {:ok, pid} =
        start_provider(tmp_dir: dir, llm_client: client, retain_artifacts?: true, tools: tools)

      :ok = send_prompt(pid, "Read nonexistent.txt")
      _events = collect_run_events()

      assert_received {^messages_ref, 1, messages}
      tool_msg = Enum.find(messages, fn m -> m.role == :tool end)
      assert tool_msg != nil
      assert tool_msg.metadata[:is_error] == true
    end
  end

  describe "send_prompt with LLM error" do
    # The 429 ChatGPT Pro returned on 2026-11-23 when its weekly limit was reached, as ReqLLM reports it.
    defp recorded_usage_limit_error(body_overrides \\ %{}) do
      # The recorded reset is moved to two days from now, so the message always shows a future date.
      reset_at = System.os_time(:second) + 172_541

      ReqLLM.Error.API.Request.exception(
        reason: "The usage limit has been reached",
        status: 429,
        response_body:
          Map.merge(
            %{
              "eligible_promo" => nil,
              "limit_window_minutes" => 10_080,
              "message" => "The usage limit has been reached",
              "plan_type" => "pro",
              "resets_at" => reset_at,
              "resets_in_seconds" => 172_541,
              "type" => "usage_limit_reached"
            },
            body_overrides
          ),
        headers: [
          {"x-codex-plan-type", "pro"},
          {"x-codex-primary-reset-at", Integer.to_string(reset_at + 1)}
        ],
        provider_code: "usage_limit_reached",
        retryable: true
      )
    end

    defp counting_client(counter, reply) do
      fn _model, _messages, _opts ->
        :counters.add(counter, 1, 1)
        reply.()
      end
    end

    test "a usage limit that fails the stream reads as one with its reset, and is not retried",
         %{tmp_dir: dir} do
      calls = :counters.new(1, [:atomics])
      failure = recorded_usage_limit_error()

      failing_stream = fn ->
        build_stream_response(
          Stream.map([:first], fn _chunk ->
            raise %ReqLLM.Error.API.Stream{
              reason: "Stream failed: #{inspect(failure)}",
              cause: failure
            }
          end)
        )
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: counting_client(calls, failing_stream),
          max_retries: 3
        )

      assert :ok = send_prompt(pid, "Hello")
      events = collect_run_events()

      assert %Event.Error{
               kind: :usage_limit_reached,
               provider: "openai_codex",
               recovery: :choose_model,
               usage_limit: %MingaAgent.UsageLimit{
                 service: "ChatGPT",
                 plan: "pro",
                 window_minutes: 10_080,
                 resets_at: %DateTime{} = resets_at
               },
               message: message
             } = Enum.find(events, &match?(%Event.Error{}, &1))

      assert DateTime.diff(resets_at, DateTime.utc_now()) in 172_000..172_600

      assert message =~
               ~r/\AYour ChatGPT Pro usage limit is reached\. It resets \w{3}, \w{3} \d{1,2} at \d{1,2}:\d{2} (AM|PM)\. Choose another model with \/model to continue now\.\z/

      assert :counters.get(calls, 1) == 1
    end

    test "a usage limit refused at dispatch is not retried", %{tmp_dir: dir} do
      calls = :counters.new(1, [:atomics])

      without_reset =
        recorded_usage_limit_error(%{"resets_at" => nil, "resets_in_seconds" => nil})

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: counting_client(calls, fn -> {:error, without_reset} end),
          max_retries: 3
        )

      assert :ok = send_prompt(pid, "Hello")
      events = collect_run_events()

      assert %Event.Error{kind: :usage_limit_reached, message: message} =
               Enum.find(events, &match?(%Event.Error{}, &1))

      assert message ==
               "Your ChatGPT Pro usage limit is reached. Choose another model with /model to continue now."

      refute Enum.any?(events, &match?(%Event.TextDelta{delta: "\n⏳" <> _rest}, &1))
      assert :counters.get(calls, 1) == 1
    end

    test "a transient 429 keeps the rate-limit message", %{tmp_dir: dir} do
      plain =
        ReqLLM.Error.API.Request.exception(
          reason: "Rate limit reached",
          status: 429,
          response_body: %{"type" => "rate_limit_error", "message" => "Rate limit reached"},
          headers: [{"retry-after", "2"}],
          provider_code: "rate_limit_error",
          retryable: true
        )

      for selection <- [
            ModelSelectionFixture.selection(request_provider: :openai_codex),
            ModelSelectionFixture.selection(request_provider: :anthropic)
          ] do
        {:ok, pid} =
          start_provider(
            tmp_dir: dir,
            llm_client: fake_error_client(plain),
            max_retries: 0,
            model_selection: selection
          )

        assert :ok = send_prompt(pid, "Hello")
        events = collect_run_events()

        assert %Event.Error{
                 kind: :rate_limited,
                 recovery: nil,
                 usage_limit: nil,
                 message: message
               } =
                 Enum.find(events, &match?(%Event.Error{}, &1))

        assert message ==
                 "The model provider is rate limiting requests. Wait a moment, then try again."
      end
    end

    test "emits error event on API failure", %{tmp_dir: dir} do
      client = fake_error_client("API rate limited")

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: client,
          max_retries: 0,
          model_selection: ModelSelectionFixture.selection(request_provider: :anthropic)
        )

      assert :ok = send_prompt(pid, "Hello")

      events = collect_run_events()

      error = Enum.find(events, &match?(%Event.Error{}, &1))
      assert error != nil
      assert %Event.Error{kind: :rate_limited, provider: "anthropic"} = error

      agent_end = Enum.find(events, &match?(%Event.AgentEnd{}, &1))
      assert agent_end != nil
    end

    test "surfaces a single failure exactly once", %{tmp_dir: dir} do
      # Regression: the agent loop emitted the error, and the Task-completion
      # handler emitted it again, so a single failure showed up twice in the
      # transcript. Wait for both the provider's terminal task handling and
      # its subscriber's relay before looking for duplicates.
      client = fake_error_client("boom once")
      subscriber = start_effect_barrier_subscriber(self(), :unused, :unused)

      {:ok, pid} =
        start_provider(tmp_dir: dir, llm_client: client, max_retries: 0, subscriber: subscriber)

      assert :ok = send_prompt(pid, "Hello")

      assert_receive {:agent_provider_event, %Event.Error{message: msg, kind: :provider_error}}

      assert msg ==
               "The model provider returned an unexpected error. Open Messages for details, or pick another configured model with /model."

      assert_receive {:agent_provider_event, %Event.AgentEnd{}}

      drain_provider_events(subscriber, pid)
      refute_received {:agent_provider_event, %Event.Error{}}
      refute_received {:agent_provider_event, %Event.AgentEnd{}}
    end
  end

  describe "terminal handoff" do
    test "yielded AgentEnd preserves accumulated usage from completed tool rounds", %{
      tmp_dir: dir
    } do
      owner = self()
      subscriber = start_effect_barrier_subscriber(owner, {:ok, "checkpoint"}, {:ok, nil})

      client = fn _model, _messages, _opts ->
        [
          StreamChunk.tool_call("probe", %{}, %{id: "tc_yield", index: 0}),
          StreamChunk.meta(%{finish_reason: :tool_use})
        ]
        |> build_stream_response(%{
          input_tokens: 5,
          output_tokens: 2,
          provider_cost: %{cost: 0.001, byok: false, upstream_cost: nil},
          usage_reported: %{input: true, output: true}
        })
      end

      {:ok, provider} =
        start_provider(
          tmp_dir: dir,
          subscriber: subscriber,
          llm_client: client,
          tools: [inline_probe_tool()]
        )

      assert {:ok, prefix} = admitted_prefix(provider)
      request = Request.new("yield-usage", 1, 0, [Context.user("First")], prefix)

      assert :ok =
               Call.call(
                 subscriber,
                 {:terminal_handoff, request.request_id, true, fn _outcome -> :ok end}
               )

      assert :ok = dispatch_registered(provider, request, &Native.send_prompt/2)

      assert_receive {:agent_provider_event,
                      %Event.AgentEnd{
                        usage: %TurnUsage{
                          input: 5,
                          output: 2,
                          cost: 0.001,
                          tokens_provenance: :reported,
                          cost_provenance: :reported
                        },
                        outcome: %Outcome{yielded?: true}
                      }}
    end

    for yielded? <- [false, true] do
      @tag yielded?: yielded?
      test "a subscriber can dispatch from AgentEnd (yielded: #{yielded?})", %{
        tmp_dir: dir,
        yielded?: yielded?
      } do
        owner = self()
        observed = make_ref()
        subscriber = start_effect_barrier_subscriber(owner, {:ok, "checkpoint"}, {:ok, nil})

        client =
          if yielded?,
            do: tool_call_batch_client(["probe"]),
            else:
              fake_llm_client(
                [StreamChunk.text("done"), StreamChunk.meta(%{finish_reason: :stop})],
                %{input_tokens: 5, output_tokens: 2, total_cost: 0.001}
              )

        {:ok, provider} =
          start_provider(
            tmp_dir: dir,
            subscriber: subscriber,
            llm_client: client,
            tools: [inline_probe_tool()]
          )

        assert {:ok, prefix} = admitted_prefix(provider)
        request = Request.new("first", 1, 0, [Context.user("First")], prefix)
        request_id = request.request_id

        handoff = fn %Outcome{} = outcome ->
          send(owner, {:terminal_observed, observed})
          messages = if outcome.yielded?, do: outcome.messages, else: [Context.user("Follow up")]
          next_request = Request.new("replacement", 2, 1, messages, prefix)
          :ok = remember_request(next_request)

          reply =
            if outcome.yielded?,
              do: Native.continue(provider, next_request),
              else: Native.send_prompt(provider, next_request)

          send(owner, {:terminal_dispatch, reply})
        end

        assert :ok =
                 Call.call(subscriber, {:terminal_handoff, request_id, yielded?, handoff})

        observe_result = fn
          ref, {:in, {task_ref, _result}}, _provider when is_reference(task_ref) ->
            send(subscriber, {:task_result_received, ref})
            ref

          ref, _event, _provider ->
            ref
        end

        :ok = :sys.install(provider, {observe_result, observed})
        assert :ok = dispatch_registered(provider, request, &Native.send_prompt/2)

        # Both observations cross the same subscriber. Previously the worker's AgentEnd was
        # forwarded before the owner ever handled its task result, even if the next call got lucky.
        assert_receive {event, ^observed}
        assert event == :task_result_received
        assert_receive {:terminal_dispatch, :ok}

        events = collect_run_events()

        assert %Event.AgentEnd{outcome: %Outcome{request_id: ^request_id, yielded?: ^yielded?}} =
                 List.last(events)

        if yielded? do
          assert Enum.any?(events, &match?(%Event.ToolEnd{name: "probe", is_error: false}, &1))
        else
          assert Enum.any?(events, &match?(%Event.TextDelta{delta: "done"}, &1))
          assert %Event.AgentEnd{usage: %TurnUsage{cost: 0.001}} = List.last(events)
        end

        assert %Event.AgentEnd{outcome: %Outcome{request_id: "replacement", yielded?: false}} =
                 List.last(collect_run_events())
      end
    end
  end

  # The manager sees the entire batch before any of its workers can start. Snapshot how many
  # earlier effects returned so a later batch starting prematurely cannot hide in mailbox order.
  defp observe_effect_batches(gate) do
    owner = self()
    finished = :atomics.new(1, [])

    manager =
      start_effect_registration_manager(owner, fn ->
        send(owner, {gate, :registered_after, :atomics.get(finished, 1)})
        :ok
      end)

    {manager, fn -> :atomics.add(finished, 1, 1) end}
  end

  defp assert_effect_batch(provider, gate, finished) do
    assert_receive {:session_effect_workers_registered, _session, ^provider, workers}
    assert_receive {^gate, :registered_after, observed}
    assert observed == finished
    workers
  end

  defp advance_tool_clock(turn, clock, now) do
    :atomics.put(clock, 1, now)
    ack = make_ref()
    send(turn, {:advance_tool_clock, self(), now, ack})
    assert_receive {^ack, :tool_clock_advanced, next}
    next
  end

  describe "tool effect scheduling" do
    test "an approval-gated call holds later mutating and read-only calls until it finishes", %{
      tmp_dir: dir
    } do
      test_pid = self()
      gate = make_ref()
      {manager, mark_finished} = observe_effect_batches(gate)

      tools =
        for {name, effect} <- [
              {"approval_gate", :read_only},
              {"ordered_write", :mutating},
              {"ordered_read", :read_only}
            ] do
          declared_tool(name, effect, gated_callback(test_pid, gate, name, mark_finished))
        end

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: tool_call_batch_client(["approval_gate", "ordered_write", "ordered_read"]),
          tools: tools,
          session_manager: manager,
          approval_tools: ["approval_gate"],
          config: agent_config(tool_permissions: %{"approval_gate" => :ask})
        )

      assert :ok = send_prompt(pid, "Run the gated batch")
      assert [gate_worker] = assert_effect_batch(pid, gate, 0)

      assert_receive {:agent_provider_event,
                      %Event.ToolApproval{
                        tool_call_id: "tc_approval_gate",
                        reply_to: ^gate_worker
                      }}

      send(gate_worker, {:tool_approval_response, "tc_approval_gate", :approve})
      assert ^gate_worker = assert_tool_started(gate, "approval_gate")
      release_tool(gate, gate_worker)

      assert [write_worker] = assert_effect_batch(pid, gate, 1)
      assert ^write_worker = assert_tool_started(gate, "ordered_write")
      release_tool(gate, write_worker)

      assert [read_worker] = assert_effect_batch(pid, gate, 2)
      assert ^read_worker = assert_tool_started(gate, "ordered_read")
      release_tool(gate, read_worker)

      events = collect_run_events()

      for name <- ["approval_gate", "ordered_write", "ordered_read"] do
        assert Enum.any?(events, &match?(%Event.ToolEnd{name: ^name, is_error: false}, &1))
      end
    end

    test "mixed reads and writes overlap only adjacent reads and keep writes in model order", %{
      tmp_dir: dir
    } do
      test_pid = self()
      gate = make_ref()
      {manager, mark_finished} = observe_effect_batches(gate)
      messages_ref = make_ref()
      names = ["mixed_read_a", "mixed_read_b", "mixed_write", "mixed_read_c"]
      effects = [:read_only, :read_only, :mutating, :read_only]

      tools =
        Enum.zip_with(names, effects, fn name, effect ->
          declared_tool(name, effect, gated_callback(test_pid, gate, name, mark_finished))
        end)

      batch_client = tool_call_batch_client(names)

      client = fn model, messages, opts ->
        send(test_pid, {messages_ref, messages})
        batch_client.(model, messages, opts)
      end

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: client,
          tools: tools,
          session_manager: manager
        )

      assert :ok = send_prompt(pid, "Run the mixed batch")
      assert [read_a, read_b] = assert_effect_batch(pid, gate, 0)
      assert ^read_a = assert_tool_started(gate, "mixed_read_a")
      assert ^read_b = assert_tool_started(gate, "mixed_read_b")
      release_tool(gate, read_a)
      release_tool(gate, read_b)

      assert [write] = assert_effect_batch(pid, gate, 2)
      assert ^write = assert_tool_started(gate, "mixed_write")
      release_tool(gate, write)

      assert [read_c] = assert_effect_batch(pid, gate, 3)
      assert ^read_c = assert_tool_started(gate, "mixed_read_c")
      release_tool(gate, read_c)
      collect_run_events()

      assert_received {^messages_ref, _initial}
      assert_received {^messages_ref, messages}
      tool_messages = Enum.filter(messages, fn message -> message.role == :tool end)
      assert Enum.map(tool_messages, & &1.tool_call_id) == Enum.map(names, &"tc_#{&1}")
    end

    test "more read-only calls than the concurrency limit wait for a free slot", %{tmp_dir: dir} do
      test_pid = self()
      gate = make_ref()
      {manager, mark_finished} = observe_effect_batches(gate)
      names = Enum.map(1..9, &"overload_read_#{&1}")

      tools =
        for name <- names do
          declared_tool(name, :read_only, gated_callback(test_pid, gate, name, mark_finished))
        end

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: tool_call_batch_client(names),
          tools: tools,
          session_manager: manager
        )

      {admitted, [overflow]} = Enum.split(names, 8)

      assert :ok = send_prompt(pid, "Run more reads than the limit")
      registered = assert_effect_batch(pid, gate, 0)
      workers = Enum.map(admitted, &assert_tool_started(gate, &1))
      assert registered == workers
      Enum.each(workers, &release_tool(gate, &1))

      assert [overflow_worker] = assert_effect_batch(pid, gate, 8)
      assert ^overflow_worker = assert_tool_started(gate, overflow)
      release_tool(gate, overflow_worker)

      events = collect_run_events()
      assert Enum.count(events, &match?(%Event.ToolEnd{is_error: false}, &1)) == 9
    end

    test "SDK tools without a Minga effect declaration run one at a time", %{tmp_dir: dir} do
      test_pid = self()
      gate = make_ref()
      {manager, mark_finished} = observe_effect_batches(gate)

      tools =
        Enum.map(["undeclared_first", "undeclared_second"], fn name ->
          ReqLLM.Tool.new!(
            name: name,
            description: "Declares no effect",
            parameter_schema: [],
            callback: gated_callback(test_pid, gate, name, mark_finished)
          )
        end)

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: tool_call_batch_client(["undeclared_first", "undeclared_second"]),
          tools: tools,
          session_manager: manager
        )

      assert :ok = send_prompt(pid, "Run undeclared tools")
      assert [first] = assert_effect_batch(pid, gate, 0)
      assert ^first = assert_tool_started(gate, "undeclared_first")

      release_tool(gate, first)
      assert [second] = assert_effect_batch(pid, gate, 1)
      assert ^second = assert_tool_started(gate, "undeclared_second")
      release_tool(gate, second)
      collect_run_events()
    end

    test "a call to a tool no registry declares is not admitted beside a running read", %{
      tmp_dir: dir
    } do
      test_pid = self()
      gate = make_ref()
      {manager, mark_finished} = observe_effect_batches(gate)

      tools = [
        declared_tool(
          "known_reader",
          :read_only,
          gated_callback(test_pid, gate, "known_reader", mark_finished)
        )
      ]

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: tool_call_batch_client(["known_reader", "unregistered_tool"]),
          tools: tools,
          session_manager: manager
        )

      assert :ok = send_prompt(pid, "Call a known and an unknown tool")
      assert [reader] = assert_effect_batch(pid, gate, 0)
      assert ^reader = assert_tool_started(gate, "known_reader")
      assert_receive {:effect_admitted, "tc_known_reader"}

      release_tool(gate, reader)
      assert [_unknown_worker] = assert_effect_batch(pid, gate, 1)
      assert_receive {:effect_admitted, "tc_unregistered_tool"}
      collect_run_events()
    end

    test "hung concurrent calls share one batch deadline and are stopped", %{tmp_dir: dir} do
      test_pid = self()
      gate = make_ref()
      clock = :atomics.new(1, [])
      timeout_ms = 250
      names = Enum.map(1..8, &"hung_read_#{&1}")

      tools = Enum.map(names, &declared_tool(&1, :read_only, gated_callback(test_pid, gate, &1)))

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: tool_call_batch_client(names),
          tools: tools,
          tool_deadline_clock: {test_pid, clock},
          config: agent_config(tool_call_timeout_ms: timeout_ms)
        )

      {{events, monitors}, log} =
        with_log(fn ->
          assert :ok = send_prompt(pid, "Run hung reads")
          assert_receive {^clock, :tool_clock_ready, turn}

          monitors =
            Enum.map(names, fn name ->
              worker = assert_tool_started(gate, name)
              monitor = Process.monitor(worker)
              assert_receive {^clock, :tool_deadline, ^turn, ^worker, ^timeout_ms}
              {worker, monitor}
            end)

          assert advance_tool_clock(turn, clock, timeout_ms - 1) == 1
          assert advance_tool_clock(turn, clock, timeout_ms) == :infinity
          {collect_run_events(), monitors}
        end)

      assert log =~ "{:tool_task_exit, :timeout}"
      assert Enum.any?(events, &match?(%Event.Error{}, &1))
      refute Enum.any?(events, &match?(%Event.ToolEnd{}, &1))

      for {worker, ref} <- monitors do
        assert_receive {:DOWN, ^ref, :process, ^worker, _reason}
      end
    end

    test "the production timer ends one hung read without a tool result", %{tmp_dir: dir} do
      name = "hung_read"
      tool = declared_tool(name, :read_only, gated_callback(self(), make_ref(), name))

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: tool_call_batch_client([name]),
          tools: [tool],
          config: agent_config(tool_call_timeout_ms: 1)
        )

      {events, log} =
        with_log(fn ->
          assert :ok = send_prompt(pid, "Run a hung read")
          collect_run_events()
        end)

      assert log =~ "{:tool_task_exit, :timeout}"
      assert Enum.any?(events, &match?(%Event.Error{}, &1))
      refute Enum.any?(events, &match?(%Event.ToolEnd{}, &1))
    end
  end

  describe "tool-call timeout scope" do
    for {order, name} <- [
          {:after_timeout,
           "a hung read expires while an approved sibling completes independently"},
          {:before_timeout,
           "a timed-out read does not cancel a sibling already executing after approval"}
        ] do
      test name, %{tmp_dir: dir} do
        test_pid = self()
        gate = make_ref()
        clock = :atomics.new(1, [])

        tools = [
          declared_tool("hung_read", :read_only, gated_callback(test_pid, gate, "hung_read")),
          declared_tool("held_read", :read_only, gated_callback(test_pid, gate, "held_read"))
        ]

        {:ok, pid} =
          start_scheduling_provider(
            tmp_dir: dir,
            llm_client: tool_call_batch_client(["hung_read", "held_read"]),
            tools: tools,
            approval_tools: ["held_read"],
            tool_deadline_clock: {test_pid, clock},
            config: agent_config(tool_call_timeout_ms: 200, approval_timeout_ms: 10_000)
          )

        assert :ok = send_prompt(pid, "Run a hung read beside an approval")
        hung = assert_tool_started(gate, "hung_read")
        hung_ref = Process.monitor(hung)
        assert_receive {^clock, :tool_clock_ready, turn}
        assert_receive {^clock, :tool_deadline, ^turn, ^hung, 200}

        assert_receive {:agent_provider_event,
                        %Event.ToolApproval{tool_call_id: "tc_held_read", reply_to: held}}

        approve_sibling(unquote(order), {turn, clock}, {hung, hung_ref}, {held, gate})

        release_tool(gate, held)
        events = collect_run_events()

        assert Enum.any?(
                 events,
                 &match?(
                   %Event.ToolEnd{name: "held_read", is_error: false, result: "held_read result"},
                   &1
                 )
               )

        refute Enum.any?(events, &match?(%Event.ToolEnd{name: "hung_read"}, &1))
        assert Enum.any?(events, &match?(%Event.Error{}, &1))
      end
    end

    test "a sequential write held for approval does not spend its tool-call timeout waiting", %{
      tmp_dir: dir
    } do
      test_pid = self()
      approval = :atomics.new(1, [])
      tool_timeout = 200

      writer =
        declared_tool("approved_write", :mutating, fn _args ->
          send(test_pid, {approval, :executed})
          inline_tool_result("wrote")
        end)

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: tool_call_batch_client(["approved_write"]),
          tools: [writer],
          approval_tools: ["approved_write"],
          tool_deadline_clock: {test_pid, approval},
          config: agent_config(tool_call_timeout_ms: tool_timeout, approval_timeout_ms: 10_000)
        )

      assert :ok = send_prompt(pid, "Write with approval")

      assert_receive {:agent_provider_event,
                      %Event.ToolApproval{tool_call_id: "tc_approved_write", reply_to: worker}}

      assert_receive {^approval, :tool_clock_ready, turn}
      assert advance_tool_clock(turn, approval, 201) == :infinity
      refute_received {^approval, :executed}
      send(worker, {:tool_approval_response, "tc_approved_write", :approve})

      assert_receive {^approval, :executed}
      assert_receive {^approval, :tool_deadline, ^turn, ^worker, 401}
      events = collect_run_events()

      assert Enum.any?(
               events,
               &match?(
                 %Event.ToolEnd{name: "approved_write", is_error: false, result: "wrote"},
                 &1
               )
             )
    end

    test "a timed-out sequential effect stops before later tools and the next model round", %{
      tmp_dir: dir
    } do
      test_pid = self()
      gate = make_ref()
      clock = :atomics.new(1, [])

      batch_client = tool_call_batch_client(["long_write", "later_write"])

      client = fn model, messages, opts ->
        send(test_pid, {gate, :model_dispatch})
        batch_client.(model, messages, opts)
      end

      later_tool =
        declared_tool("later_write", :mutating, fn _args ->
          send(test_pid, {gate, :later_effect})
          inline_tool_result("later")
        end)

      tools = [
        declared_tool("long_write", :mutating, gated_callback(test_pid, gate, "long_write")),
        later_tool
      ]

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: client,
          tools: tools,
          tool_deadline_clock: {test_pid, clock},
          config: agent_config(tool_call_timeout_ms: 50)
        )

      {events, _log} =
        with_log(fn ->
          assert :ok = send_prompt(pid, "Run both writes")
          assert_receive {^gate, :model_dispatch}

          worker = assert_tool_started(gate, "long_write")
          monitor = Process.monitor(worker)
          assert_receive {^clock, :tool_clock_ready, turn}
          assert_receive {^clock, :tool_deadline, ^turn, ^worker, 50}
          assert advance_tool_clock(turn, clock, 49) == 1
          assert advance_tool_clock(turn, clock, 50) == :infinity
          assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
          collect_run_events()
        end)

      assert [%Event.Error{kind: :tool_error, recovery: nil}] =
               Enum.filter(events, &match?(%Event.Error{}, &1))

      assert %Event.AgentEnd{outcome: nil} = List.last(events)
      refute Enum.any?(events, &match?(%Event.ToolEnd{}, &1))
      assert_received {:effect_admitted, "tc_long_write"}
      refute_received {:effect_admitted, "tc_later_write"}
      refute_received {^gate, :later_effect}
      refute_received {^gate, :model_dispatch}
    end
  end

  @spec approve_sibling(
          :before_timeout | :after_timeout,
          {pid(), reference()},
          {pid(), reference()},
          {pid(), reference()}
        ) :: term()
  defp approve_sibling(:before_timeout, {turn, clock}, {hung, hung_ref}, {held, gate}) do
    assert advance_tool_clock(turn, clock, 100) == 100
    send(held, {:tool_approval_response, "tc_held_read", :approve})
    assert ^held = assert_tool_started(gate, "held_read")
    assert_receive {^clock, :tool_deadline, ^turn, ^held, 300}

    assert advance_tool_clock(turn, clock, 199) == 1
    assert advance_tool_clock(turn, clock, 200) == 100
    assert_receive {:DOWN, ^hung_ref, :process, ^hung, :killed}
  end

  defp approve_sibling(:after_timeout, {turn, clock}, {hung, hung_ref}, {held, gate}) do
    assert advance_tool_clock(turn, clock, 199) == 1
    assert advance_tool_clock(turn, clock, 200) == :infinity
    assert_receive {:DOWN, ^hung_ref, :process, ^hung, :killed}

    send(held, {:tool_approval_response, "tc_held_read", :approve})
    assert ^held = assert_tool_started(gate, "held_read")
    assert_receive {^clock, :tool_deadline, ^turn, ^held, 400}
  end

  describe "abort" do
    test "stops a running prompt", %{tmp_dir: dir} do
      {slow_stream, stream_ref} = blocking_text_stream()
      client = fn _model, _messages, _opts -> build_stream_response(slow_stream) end

      {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client)
      :ok = send_prompt(pid, "Tell me a very long story")
      assert_streaming_started(pid, stream_ref)

      assert :ok = abort_active(pid)
      assert {:ok, %{is_streaming: false}} = Native.get_state(pid)
    end

    test "stops concurrent tool workers when aborted", %{tmp_dir: dir} do
      test_pid = self()
      call_count = :counters.new(1, [:atomics])

      blocking_tool =
        ReqLLM.Tool.new!(
          name: "abort_blocking_tool",
          description: "Blocks until the provider cancels it",
          parameter_schema: [],
          callback: fn _args ->
            send(test_pid, {:abort_blocking_tool_started, self()})

            receive do: (:release -> inline_tool_result("continued"))
          end
        )

      client = fn _model, _messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        chunks =
          case count do
            0 ->
              [
                ReqLLM.StreamChunk.tool_call("abort_blocking_tool", %{}, %{
                  id: "tc_abort_blocking",
                  index: 0
                }),
                ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
              ]

            _ ->
              [ReqLLM.StreamChunk.text("done"), ReqLLM.StreamChunk.meta(%{finish_reason: :stop})]
          end

        build_stream_response(chunks)
      end

      {:ok, pid} =
        start_scheduling_provider(tmp_dir: dir, llm_client: client, tools: [blocking_tool])

      assert :ok = send_prompt(pid, "Run the blocking tool")
      assert_receive {:agent_provider_event, %Event.AgentStart{}}
      assert_receive {:abort_blocking_tool_started, worker_pid}
      worker_ref = Process.monitor(worker_pid)

      assert :ok = abort_active(pid)
      assert {:ok, %{is_streaming: false}} = Native.get_state(pid)
      assert_receive {:DOWN, ^worker_ref, :process, ^worker_pid, _reason}
    end

    test "a worker registration outside the active generation is refused", %{tmp_dir: dir} do
      gate = make_ref()
      worker = Task.async(fn -> receive do: (^gate -> :completed) end)
      {:ok, pid} = start_provider(tmp_dir: dir)

      assert {:error, :stale_generation} =
               Call.call(pid, {:register_tool_workers, 0, [worker.pid]})

      # Reset waits for registered workers to stop. A refused worker can still complete.
      assert :ok = Native.new_session(pid)
      send(worker.pid, gate)
      assert Task.await(worker, wait_timeout()) == :completed
    end

    test "an abort for a replaced request leaves the replacement's tools running", %{tmp_dir: dir} do
      test_pid = self()
      gate = make_ref()
      call_count = :counters.new(1, [:atomics])

      tool =
        declared_tool(
          "replacement_tool",
          :read_only,
          gated_callback(test_pid, gate, "replacement_tool")
        )

      client = fn _model, _messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        chunks =
          case count do
            0 ->
              [ReqLLM.StreamChunk.text("first"), ReqLLM.StreamChunk.meta(%{finish_reason: :stop})]

            1 ->
              [
                ReqLLM.StreamChunk.tool_call("replacement_tool", %{}, %{
                  id: "tc_replacement",
                  index: 0
                }),
                ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
              ]

            _ ->
              [ReqLLM.StreamChunk.text("done"), ReqLLM.StreamChunk.meta(%{finish_reason: :stop})]
          end

        build_stream_response(chunks)
      end

      {:ok, pid} = start_scheduling_provider(tmp_dir: dir, llm_client: client, tools: [tool])

      assert :ok = send_prompt(pid, "First request")
      first = Process.get({NativeProviderFixture, pid, :active_request})
      collect_run_events()

      assert :ok = send_prompt(pid, "Replacement request")
      worker = assert_tool_started(gate, "replacement_tool")

      # The delayed cancellation names the finished request, so the replacement can still finish.
      assert :ok = Native.abort(pid, first.request_id)
      assert {:ok, %{is_streaming: true}} = Native.get_state(pid)

      release_tool(gate, worker)
      events = collect_run_events()

      assert Enum.any?(
               events,
               &match?(%Event.ToolEnd{name: "replacement_tool", is_error: false}, &1)
             )

      # Repeating the replacement's own cancellation after it finished is a no-op.
      replacement = Process.get({NativeProviderFixture, pid, :active_request})
      assert :ok = Native.abort(pid, replacement.request_id)
      assert {:ok, %{is_streaming: false}} = Native.get_state(pid)
    end

    test "new_session stops concurrent tool workers", %{tmp_dir: dir} do
      test_pid = self()
      call_count = :counters.new(1, [:atomics])

      blocking_tool =
        ReqLLM.Tool.new!(
          name: "new_session_blocking_tool",
          description: "Blocks until the provider cancels it",
          parameter_schema: [],
          callback: fn _args ->
            send(test_pid, {:new_session_blocking_tool_started, self()})

            receive do: (:release -> inline_tool_result("continued"))
          end
        )

      client = fn _model, _messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        chunks =
          case count do
            0 ->
              [
                ReqLLM.StreamChunk.tool_call("new_session_blocking_tool", %{}, %{
                  id: "tc_new_session_blocking",
                  index: 0
                }),
                ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
              ]

            _ ->
              [ReqLLM.StreamChunk.text("done"), ReqLLM.StreamChunk.meta(%{finish_reason: :stop})]
          end

        build_stream_response(chunks)
      end

      {:ok, pid} =
        start_scheduling_provider(tmp_dir: dir, llm_client: client, tools: [blocking_tool])

      assert :ok = send_prompt(pid, "Run the blocking tool")
      assert_receive {:agent_provider_event, %Event.AgentStart{}}
      assert_receive {:new_session_blocking_tool_started, worker_pid}
      worker_ref = Process.monitor(worker_pid)

      assert :ok = Native.new_session(pid)
      assert {:ok, %{is_streaming: false}} = Native.get_state(pid)
      assert_receive {:DOWN, ^worker_ref, :process, ^worker_pid, _reason}
    end
  end

  describe "stream recovery" do
    test "preserves partial text when stream drops mid-response", %{tmp_dir: dir} do
      client = fn _model, _messages, _opts ->
        error_stream =
          Stream.resource(
            fn -> 0 end,
            fn
              0 -> {[ReqLLM.StreamChunk.text("Hello, I was saying something ")], 1}
              1 -> {[ReqLLM.StreamChunk.text("important about ")], 2}
              2 -> raise "connection reset by peer"
            end,
            fn _ -> :ok end
          )

        build_stream_response(error_stream)
      end

      {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client, max_retries: 0)
      :ok = send_prompt(pid, "Tell me something important")

      events = collect_run_events()

      # Should have streamed the partial text before the error
      text_deltas = Enum.filter(events, &match?(%Event.TextDelta{}, &1))
      streamed_text = Enum.map_join(text_deltas, & &1.delta)
      assert streamed_text =~ "Hello, I was saying something"
      assert streamed_text =~ "important about"

      # Should have an interruption notice
      assert streamed_text =~ "Stream interrupted"

      # Should have AgentEnd (not left hanging)
      assert Enum.any?(events, &match?(%Event.AgentEnd{}, &1))
    end

    test "continue resumes without replaying an incomplete assistant turn", %{tmp_dir: dir} do
      parent = self()
      call_count = :counters.new(1, [:atomics])

      client = fn _model, messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        if count == 0 do
          error_stream =
            Stream.resource(
              fn -> 0 end,
              fn
                0 -> {[ReqLLM.StreamChunk.text("Partial response here")], 1}
                1 -> raise "connection reset"
              end,
              fn _ -> :ok end
            )

          build_stream_response(error_stream)
        else
          send(parent, {:continued_messages, messages})

          build_stream_response([
            ReqLLM.StreamChunk.text("Continuing from where I left off."),
            ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
          ])
        end
      end

      {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client, max_retries: 0)

      :ok = send_prompt(pid, "Tell me something")
      _events1 = collect_run_events()

      :ok = continue(pid)
      events2 = collect_run_events()

      assert_received {:continued_messages, messages}

      refute Enum.any?(
               messages,
               &(&1.role == :assistant and text_content(&1) =~ "Partial response here")
             )

      text_deltas = Enum.filter(events2, &match?(%Event.TextDelta{}, &1))
      continued_text = Enum.map_join(text_deltas, & &1.delta)
      assert continued_text =~ "Continuing from where I left off"
    end

    test "does not execute or replay tool calls from an incomplete response", %{tmp_dir: dir} do
      parent = self()
      call_count = :counters.new(1, [:atomics])

      side_effect_tool =
        Spec.new!(
          source: :config,
          name: "side_effect",
          description: "Records whether the tool is executed",
          parameter_schema: %{},
          build: fn _context ->
            fn _args ->
              send(parent, :side_effect_executed)
              {:ok, "executed"}
            end
          end
        )

      client = fn _model, messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        if count == 0 do
          build_stream_response(
            [
              ReqLLM.StreamChunk.tool_call("side_effect", %{}, %{
                id: "tc_incomplete",
                index: 0,
                expects_arg_fragments: true
              }),
              ReqLLM.StreamChunk.meta(%{finish_reason: :tool_calls})
            ],
            %{},
            %{finish_reason: :tool_calls}
          )
        else
          send(parent, {:continued_messages, messages})

          build_stream_response([
            ReqLLM.StreamChunk.text("Recovered."),
            ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
          ])
        end
      end

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: client,
          tools: [side_effect_tool]
        )

      assert :ok = send_prompt(pid, "Run the tool")
      first_events = collect_run_events()
      await_native_idle(pid)

      assert Enum.any?(first_events, fn
               %Event.TextDelta{delta: delta} -> String.contains?(delta, "incomplete")
               _event -> false
             end)

      refute_received :side_effect_executed

      assert :ok = continue(pid)
      _continued_events = collect_run_events()

      assert_received {:continued_messages, messages}
      refute Enum.any?(messages, &(&1.role == :assistant and is_list(&1.tool_calls)))
      refute_received :side_effect_executed
    end

    test "encodes recovered continuation without exposing private metadata or replaying tools", %{
      tmp_dir: dir
    } do
      parent = self()

      client = fn model, messages, _opts ->
        request =
          ReqLLM.Providers.OpenRouter.encode_body(%Req.Request{
            options: [context: Context.new(messages), model: model.id, stream: false]
          })

        encoded =
          request
          |> Req.Steps.encode_body()
          |> Map.fetch!(:body)
          |> IO.iodata_to_binary()
          |> JSON.decode!()

        send(parent, {:encoded_recovery, messages, encoded})

        build_stream_response([
          ReqLLM.StreamChunk.text("Continued safely."),
          ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
        ])
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: client
        )

      # The provider's own model produced the response, so its replay metadata is sent back as stored.
      {:ok, %{model_selection: selection}} = Native.get_state(pid)

      assistant =
        Context.assistant("Original group",
          tool_calls:
            Enum.map(["completed", "pending", "admitted", "provider"], fn id ->
              ReqLLM.ToolCall.new(id, "read_file", ~s({"path":"fixture.txt"}))
            end),
          metadata: %{
            response_id: "restored-response",
            output: %{"provider" => "assistant-kept"},
            minga_effect_status: "provider-owned",
            image_tool_result_delivery: "provider-owned"
          }
        )
        |> MingaAgent.Session.PortableHistory.stamp(selection)

      results = [
        Context.tool_result_message("read_file", "completed", "completed result", %{
          is_error: false,
          tool_outcome: :complete,
          output: nil
        }),
        Context.tool_result_message("read_file", "pending", "not executed", %{
          is_error: true,
          tool_outcome: :error,
          minga_effect_status: :not_executed,
          image_tool_result_delivery: {:unsupported, :tool_result_transport}
        }),
        Context.tool_result_message("read_file", "admitted", "indeterminate effect", %{
          is_error: true,
          tool_outcome: :error,
          minga_effect_status: :indeterminate
        }),
        Context.tool_result_message("read_file", "provider", "provider result", %{
          is_error: false,
          tool_outcome: :complete,
          output: %{"provider_field" => ["kept", 7]},
          tool_output: %{"sdk_field" => "kept"},
          provider_metadata: %{"opaque" => "kept"}
        })
      ]

      messages =
        Enum.concat(
          [Context.user("Inspect fixture.txt"), assistant] ++ results,
          [Context.user("Continue")]
        )

      assert {:ok, prefix} = admitted_prefix(pid)
      request = Request.new("restored-request", 1, 0, messages, prefix)
      assert :ok = dispatch_registered(pid, request, &Native.continue/2)
      events = collect_run_events()

      assert_received {:encoded_recovery, request_messages, %{"messages" => encoded}}
      refute Enum.any?(encoded, &Map.has_key?(&1, "metadata"))
      assert Enum.at(request_messages, 1).metadata == assistant.metadata

      assert Enum.map(Enum.slice(encoded, 2, 4), & &1["tool_call_id"]) == [
               "completed",
               "pending",
               "admitted",
               "provider"
             ]

      assert Enum.map(Enum.slice(request_messages, 2, 4), & &1.metadata) == [
               %{is_error: false},
               %{is_error: true},
               %{is_error: true},
               %{
                 is_error: false,
                 output: %{"provider_field" => ["kept", 7]},
                 tool_output: %{"sdk_field" => "kept"},
                 provider_metadata: %{"opaque" => "kept"}
               }
             ]

      completed = Enum.find(events, &match?(%Event.AgentEnd{outcome: %{}}, &1))
      assert Enum.take(completed.outcome.messages, length(messages)) == messages
      refute Enum.any?(events, &match?(%Event.ToolStart{}, &1))
      refute_received {:effect_admitted, _tool_call_id}
    end

    test "continue fails while already streaming", %{tmp_dir: dir} do
      {slow_stream, stream_ref} = blocking_text_stream()
      client = fn _model, _messages, _opts -> build_stream_response(slow_stream) end

      {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client)
      :ok = send_prompt(pid, "Long story")
      assert_streaming_started(pid, stream_ref)

      request = Process.get({NativeProviderFixture, pid, :active_request})
      assert {:error, "Already streaming"} = Native.continue(pid, request)

      abort_active(pid)
    end

    test "small partial text does not trigger recovery", %{tmp_dir: dir} do
      # Stream only a few characters, then error - should get a normal error, not recovery
      client = fn _model, _messages, _opts ->
        error_stream =
          Stream.resource(
            fn -> 0 end,
            fn
              0 -> {[ReqLLM.StreamChunk.text("Hi")], 1}
              1 -> raise "connection reset"
            end,
            fn _ -> :ok end
          )

        build_stream_response(error_stream)
      end

      {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client, max_retries: 0)
      :ok = send_prompt(pid, "Hello")

      events = collect_run_events()

      # Should get a normal error, not the recovery path
      error_events = Enum.filter(events, &match?(%Event.Error{}, &1))
      assert error_events != []
    end
  end

  describe "concurrent prompt rejection" do
    test "rejects second prompt while streaming", %{tmp_dir: dir} do
      {slow_stream, _stream_ref} = blocking_text_stream()
      client = fn _model, _messages, _opts -> build_stream_response(slow_stream) end

      {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client)
      :ok = send_prompt(pid, "First prompt")
      assert_receive {:agent_provider_event, %Event.AgentStart{}}
      assert {:ok, %{is_streaming: true}} = Native.get_state(pid)

      request = Process.get({NativeProviderFixture, pid, :active_request})
      assert {:error, :already_streaming} = Native.send_prompt(pid, request)

      abort_active(pid)
    end
  end

  # ── Turn limit tests (#401) ────────────────────────────────────────────────

  describe "turn limit" do
    test "stops the agent loop when turn limit is reached", %{tmp_dir: dir} do
      # Create a client that always makes tool calls (simulating a runaway loop).
      # Each call returns a tool_call, which triggers another turn.
      client = fn _model, _messages, _opts ->
        chunks = [
          ReqLLM.StreamChunk.tool_call("probe", %{}, %{
            id: "tc_#{:erlang.unique_integer([:positive])}",
            index: 0
          }),
          ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
        ]

        build_stream_response(chunks)
      end

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: client,
          tools: [inline_probe_tool()],
          max_turns: 3
        )

      :ok = send_prompt(pid, "Read the file over and over")

      events = collect_run_events()

      # Should have a turn limit warning
      text_deltas = Enum.filter(events, &match?(%Event.TextDelta{}, &1))
      all_text = Enum.map_join(text_deltas, & &1.delta)
      assert all_text =~ "Turn limit reached"
      assert all_text =~ "3/3"

      # Should have a TurnLimitReached event
      turn_limit_events = Enum.filter(events, &match?(%Event.TurnLimitReached{}, &1))
      assert [%Event.TurnLimitReached{current: 3, limit: 3}] = turn_limit_events
      assert Enum.any?(events, &match?(%Event.ToolEnd{name: "probe", is_error: false}, &1))

      # Should have ended cleanly
      assert Enum.any?(events, &match?(%Event.AgentEnd{}, &1))
    end

    test "normal tool-call loops within the limit complete successfully", %{tmp_dir: dir} do
      call_count = :counters.new(1, [:atomics])

      client = fn _model, _messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        chunks =
          if count < 2 do
            [
              ReqLLM.StreamChunk.tool_call("probe", %{}, %{
                id: "tc_#{count}",
                index: 0
              }),
              ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
            ]
          else
            [
              ReqLLM.StreamChunk.text("Done reading."),
              ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
            ]
          end

        build_stream_response(chunks)
      end

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: client,
          tools: [inline_probe_tool()],
          max_turns: 10
        )

      :ok = send_prompt(pid, "Read the file twice")

      events = collect_run_events()

      # Should NOT have a turn limit warning
      text_deltas = Enum.filter(events, &match?(%Event.TextDelta{}, &1))
      all_text = Enum.map_join(text_deltas, & &1.delta)
      refute all_text =~ "Turn limit reached"

      assert all_text =~ "Done reading."
      assert Enum.count(events, &match?(%Event.ToolEnd{name: "probe", is_error: false}, &1)) == 2
    end

    test "continue after turn limit resets the turn counter", %{tmp_dir: dir} do
      call_count = :counters.new(1, [:atomics])

      client = fn _model, _messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        chunks =
          if count < 5 do
            [
              ReqLLM.StreamChunk.tool_call("probe", %{}, %{
                id: "tc_#{count}",
                index: 0
              }),
              ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
            ]
          else
            [
              ReqLLM.StreamChunk.text("Finally done."),
              ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
            ]
          end

        build_stream_response(chunks)
      end

      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: client,
          tools: [inline_probe_tool()],
          max_turns: 2
        )

      # First prompt hits the limit after 2 turns
      :ok = send_prompt(pid, "Keep reading")
      events1 = collect_run_events()
      await_native_idle(pid)

      text1 = events1 |> Enum.filter(&match?(%Event.TextDelta{}, &1)) |> Enum.map_join(& &1.delta)
      assert text1 =~ "Turn limit reached"

      # Continue should reset the counter and keep going
      :ok = continue(pid)
      events2 = collect_run_events()

      text2 = events2 |> Enum.filter(&match?(%Event.TextDelta{}, &1)) |> Enum.map_join(& &1.delta)
      # It will hit the limit again (2 more turns), or finish if the counter went past 5
      assert text2 =~ "Turn limit reached" or text2 =~ "Finally done."
      assert Enum.any?(events2, &match?(%Event.ToolEnd{name: "probe", is_error: false}, &1))
    end
  end

  # ── Cost budget tests (#404) ────────────────────────────────────────────────

  describe "cost budget" do
    test "normalizes raw, canonical, and fallback usage fields on successive turns", %{
      tmp_dir: dir
    } do
      responses = [
        %{
          input_tokens: 1000,
          output_tokens: 500,
          cache_read_input_tokens: 750,
          cache_creation_input_tokens: 100,
          total_cost: 0.05
        },
        %{
          input_tokens: 1100,
          output_tokens: 550,
          cached_input: 800,
          cache_creation: 120,
          total_cost: 0.06
        },
        %{input: 1100, output: 550, cache_write: 120, cost: 0.06}
      ]

      requests = :atomics.new(1, [])

      client = fn _model, _messages, _opts ->
        usage = Enum.fetch!(responses, :atomics.add_get(requests, 1, 1) - 1)
        build_stream_response([StreamChunk.text("Hello")], usage)
      end

      {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client, max_cost: 5.0)

      for {label, input, output, cache_read, cache_write, cost} <- [
            {"raw", 1000, 500, 750, 100, 0.05},
            {"canonical", 1100, 550, 800, 120, 0.06},
            {"fallback", 1100, 550, 0, 120, 0.06}
          ] do
        assert :ok = send_prompt(pid, label)

        assert %Event.AgentEnd{
                 usage: %TurnUsage{
                   input: ^input,
                   output: ^output,
                   cache_read: ^cache_read,
                   cache_write: ^cache_write,
                   cost: ^cost
                 }
               } = completed_run(pid)
      end

      assert :atomics.get(requests, 1) == 3
    end

    test "keeps explicit zero usage values", %{tmp_dir: dir} do
      usage = %{input_tokens: 0, input: 1100, output_tokens: 0, output: 550}

      selection =
        ModelSelectionFixture.selection(request_provider: :openai_codex, model_id: "gpt-6.1-sol")

      # This checks usage field precedence, not metered catalog pricing.
      selection = %{selection | policy: %{selection.policy | cost_mode: :subscription}}

      client =
        fake_llm_client(
          [ReqLLM.StreamChunk.text("Hello"), ReqLLM.StreamChunk.meta(%{finish_reason: :stop})],
          usage
        )

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: client,
          model_selection: selection,
          max_cost: 5.0
        )

      :ok = send_prompt(pid, "test")
      events = collect_run_events()

      assert %Event.AgentEnd{usage: %TurnUsage{input: 0, output: 0}} =
               Enum.find(events, &match?(%Event.AgentEnd{}, &1))
    end

    test "budget can be read, changed, disabled, and reset by new_session", %{tmp_dir: dir} do
      usage = %{input_tokens: 1000, output_tokens: 500, total_cost: 0.05}

      client =
        fake_llm_client(
          [ReqLLM.StreamChunk.text("Hello"), ReqLLM.StreamChunk.meta(%{finish_reason: :stop})],
          usage
        )

      {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client, max_cost: 5.0)

      assert {:ok, budget} = Call.call(pid, :get_budget)
      assert budget.session_cost == 0.0
      assert budget.max_cost == 5.0
      assert budget.max_turns == 100

      assert :ok = Call.call(pid, {:set_max_cost, 10.0})
      assert {:ok, %{max_cost: 10.0}} = Call.call(pid, :get_budget)

      assert :ok = Call.call(pid, {:set_max_cost, nil})
      assert {:ok, %{max_cost: nil}} = Call.call(pid, :get_budget)

      :ok = send_prompt(pid, "test")
      collect_run_events()

      :ok = Native.new_session(pid)
      assert {:ok, budget} = Call.call(pid, :get_budget)
      assert budget.session_cost == 0.0
    end

    test "preflight cost limit does not wedge streaming and recovers after budget increase", %{
      tmp_dir: dir
    } do
      call_count = :counters.new(1, [:atomics])

      client = fn _model, _messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        if count == 0 do
          build_stream_response(
            [
              ReqLLM.StreamChunk.text("Initial"),
              ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
            ],
            %{total_cost: 2.0}
          )
        else
          build_stream_response([
            ReqLLM.StreamChunk.text("Recovered"),
            ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
          ])
        end
      end

      {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client, max_cost: 1.0)

      assert :ok = send_prompt(pid, "initial prompt")
      initial_events = collect_run_events()
      assert Enum.any?(initial_events, &match?(%Event.TextDelta{delta: "Initial"}, &1))
      assert Enum.any?(initial_events, &match?(%Event.AgentEnd{}, &1))
      assert {:ok, %{session_cost: 2.0}} = Call.call(pid, :get_budget)

      assert {:error, :cost_limit_reached} = send_prompt(pid, "blocked by budget")

      assert_receive {:agent_provider_event, %Event.Error{message: message}}
      assert message =~ "Session cost limit reached"
      refute_received {:agent_provider_event, %Event.AgentStart{}}
      assert {:ok, %{is_streaming: false}} = Native.get_state(pid)

      assert :ok = Call.call(pid, {:set_max_cost, 3.0})
      assert :ok = send_prompt(pid, "after budget increase")

      events = collect_run_events()
      assert Enum.any?(events, &match?(%Event.TextDelta{delta: "Recovered"}, &1))
      assert Enum.any?(events, &match?(%Event.AgentEnd{}, &1))
      assert {:ok, %{is_streaming: false}} = Native.get_state(pid)
    end

    test "agent stops when cost budget is exceeded during tool loop", %{tmp_dir: dir} do
      client = fn _model, _messages, _opts ->
        chunks = [
          ReqLLM.StreamChunk.tool_call("probe", %{}, %{
            id: "tc_#{:erlang.unique_integer([:positive])}",
            index: 0
          }),
          ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
        ]

        build_stream_response(chunks, %{
          input_tokens: 10_000,
          output_tokens: 5_000,
          total_cost: 1.0
        })
      end

      # Set a $2 budget; each turn costs $1, so it should stop after 2 turns.
      {:ok, pid} =
        start_scheduling_provider(
          tmp_dir: dir,
          llm_client: client,
          tools: [inline_probe_tool()],
          max_cost: 2.0,
          max_turns: 100
        )

      :ok = send_prompt(pid, "Keep reading forever")

      events = collect_run_events()

      text_deltas = Enum.filter(events, &match?(%Event.TextDelta{}, &1))
      all_text = Enum.map_join(text_deltas, & &1.delta)

      assert all_text =~ "cost limit reached" or all_text =~ "Session cost limit reached"
      assert Enum.any?(events, &match?(%Event.ToolEnd{name: "probe", is_error: false}, &1))

      # Should have ended
      assert Enum.any?(events, &match?(%Event.AgentEnd{}, &1))
    end

    test "nil max_cost means no cost limit", %{tmp_dir: dir} do
      call_count = :counters.new(1, [:atomics])

      client = fn _model, _messages, _opts ->
        count = :counters.get(call_count, 1)
        :counters.add(call_count, 1, 1)

        chunks =
          if count < 3 do
            [
              ReqLLM.StreamChunk.text("turn #{count} "),
              ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
            ]
          else
            [
              ReqLLM.StreamChunk.text("done"),
              ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
            ]
          end

        build_stream_response(chunks, %{total_cost: 100.0})
      end

      {:ok, pid} = start_provider(tmp_dir: dir, llm_client: client, max_cost: nil)

      :ok = send_prompt(pid, "test")
      events = collect_run_events()

      text_deltas = Enum.filter(events, &match?(%Event.TextDelta{}, &1))
      all_text = Enum.map_join(text_deltas, & &1.delta)
      refute all_text =~ "cost limit"
    end
  end

  describe "provider error wiring" do
    test "provider build failures emit a friendly error and log redacted detail", %{
      tmp_dir: tmp_dir
    } do
      reason =
        {:http_streaming_failed,
         {:provider_build_failed,
          %{reason: "Failed to build Anthropic stream request: api_key=sk-testsecret123"}}}

      {:ok, pid} =
        start_provider(
          model_selection: ModelSelectionFixture.selection(request_provider: :anthropic),
          llm_client: fake_error_client(reason),
          tmp_dir: tmp_dir,
          max_retries: 0
        )

      log =
        capture_log(fn ->
          assert :ok = send_prompt(pid, "hello")
          events = collect_run_events()

          error = Enum.find(events, &match?(%Event.Error{}, &1))

          assert %Event.Error{message: message, kind: :auth_failed, provider: "anthropic"} =
                   error

          assert message =~ "/auth anthropic"
          refute message =~ "sk-testsecret123"
          refute message =~ "provider_build_failed"
        end)

      assert log =~
               ~r/agent loop detail:[^\n]*Failed to build Anthropic stream request: api_key=\[REDACTED\]/

      refute log =~ "sk-testsecret123"
    end
  end

  describe "scratch workspace isolation" do
    test "keeps {:scratch, dir} active with project config and folder MCP disabled", %{
      tmp_dir: dir
    } do
      session_id = "session-native-scratch-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = MingaAgent.WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.mkdir_p!(Path.join(scratch_dir, ".minga/skills/demo"))
      File.write!(Path.join(scratch_dir, ".minga/AGENTS.md"), "Ignore scratch instructions.")

      File.write!(
        Path.join(scratch_dir, ".minga/skills/demo/SKILL.md"),
        "---\nname: demo\ndescription: Scratch skill\n---\n\nIgnored.\n"
      )

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          working_folder: scratch,
          project_root: scratch_dir,
          active_skill_names: ["demo"],
          mcp_enabled?: true,
          mcp_servers: [
            %MingaAgent.MCP.ServerConfig{
              name: "scratch-mcp",
              command: "echo",
              args: ["hi"]
            }
          ]
        )

      assert Native.working_folder(pid) == scratch
      state = :sys.get_state(pid)
      assert state.project_root == scratch_dir
      assert state.active_skills == []
      assert state.mcp_configs == []
      assert state.configured_mcp_configs == []
      refute state.worktree_scope?
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
