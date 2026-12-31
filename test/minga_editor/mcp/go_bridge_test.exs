defmodule MingaEditor.MCP.GoBridgeTest do
  use ExUnit.Case, async: false

  import MingaAgent.ArtifactRuntimeCase, only: [start_temporary_artifact_runtime: 0]

  alias Minga.Command
  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Config.Options
  alias Minga.MCP.Protocol
  alias Minga.Runtime.Supervisor, as: RuntimeSupervisor
  alias Minga.Test.Call
  alias Minga.Test.ScriptedProvider
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ProviderPacks.StandIn
  alias MingaAgent.SessionManager
  alias MingaEditor.GenerationSupervisor
  alias MingaEditor.MCP.Bridge
  alias MingaEditor.MCP.Server
  alias MingaEditor.MCP.Tools

  @moduletag timeout: 60_000

  setup_all do
    assert [_ | _] = LLMDB.models()
    mcp_bin = ensure_mcp_binary!()
    {:ok, mcp_bin: mcp_bin}
  end

  setup do
    base =
      Path.join(
        System.tmp_dir!(),
        "minga-mcp-bridge-e2e-#{System.unique_integer([:positive])}"
      )

    runtime_dir = Path.join(base, "runtime")
    workspace_a = Path.join(base, "workspace_a")
    workspace_b = Path.join(base, "workspace_b")
    File.mkdir_p!(workspace_a)
    File.mkdir_p!(workspace_b)
    File.write!(Path.join(workspace_a, "mix.exs"), "")
    File.write!(Path.join(workspace_b, "mix.exs"), "")
    File.write!(Path.join(workspace_a, "hello.ex"), "defmodule Hello, do: def(hi, do: :ok)\n")

    on_exit(fn -> File.rm_rf!(base) end)

    %{
      base: base,
      runtime_dir: runtime_dir,
      workspace_a: workspace_a,
      workspace_b: workspace_b
    }
  end

  test "minga-mcp discovers the headless BEAM tools and runs a turn against the named instance",
       ctx do
    suffix = System.unique_integer([:positive])
    registry = :"bridge_e2e_routes_#{suffix}"
    start_supervised!({InferenceRouteRegistry, name: registry})

    script_path = Path.join(ctx.base, "stand_in.json")

    File.write!(
      script_path,
      JSON.encode!([%{"reply" => "Turn A complete.", "done" => "Done A."}])
    )

    env = %{
      "MINGA_DRIVER_SOCKET" => Path.join(ctx.base, "driver.sock"),
      "MINGA_DRIVE_AGENT_SCRIPT" => script_path
    }

    start_supervised!({StandIn, env: env, enabled?: true, registry: registry})

    opts = start_options!(ctx, :sessions)
    Options.set(opts, :agent_model, StandIn.model_reference())
    Options.set(opts, :agent_tool_approval, :none)

    %{info: info} =
      start_generation_mcp!(ctx, :a,
        workspace: ctx.workspace_a,
        options: opts,
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: [
          mcp_enabled?: false,
          model_resolver_opts: [inference_routes: registry, models: [], providers: []],
          credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}]
        ]
      )

    port =
      open_bridge_port(ctx.mcp_bin, [
        "--runtime-dir",
        ctx.runtime_dir,
        "--project",
        ctx.workspace_a,
        "--strict"
      ])

    try do
      discovery = rpc_call(port, 1, "server/discover", %{})
      assert discovery["result"]["supportedVersions"] == [Protocol.version()]

      assert discovery["result"]["_meta"]["io.modelcontextprotocol/serverInfo"]["name"] ==
               "minga-mcp"

      listed = rpc_call(port, 7, "tools/call", %{"name" => "list_instances"})
      instance = listed["result"]["structuredContent"]["startup_core_instance_id"]
      assert instance == info.identity.core_instance_id

      tools_resp = rpc_call(port, 2, "tools/list", %{})
      tool_names = Enum.map(tools_resp["result"]["tools"], & &1["name"])
      assert "list_instances" in tool_names
      assert "select_instance" in tool_names
      assert Enum.count(tool_names, &(&1 == "minga_help")) == 1
      assert "get_context" in tool_names
      assert "start_session" in tool_names
      assert "send_prompt" in tool_names

      for definition <- Tools.tool_definitions(:sessions) do
        assert Bridge.editor_tool(definition) in tools_resp["result"]["tools"]
      end

      for {query, id} <-
            Enum.with_index(
              [
                "Minga.Config.command/3",
                "Minga.API.findings/3",
                "Minga.API.findings/3#example"
              ],
              40
            ) do
        args = %{"query" => query}
        assert {:ok, expected} = Minga.Help.Lookup.call(args, :host)

        help =
          rpc_call(port, id, "tools/call", %{
            "name" => "minga_help",
            "arguments" => Map.put(args, "core_instance_id", instance)
          })

        assert help["result"]["structuredContent"] == expected
      end

      ctx_resp =
        rpc_call(port, 3, "tools/call", %{
          "name" => "get_context",
          "arguments" => %{"core_instance_id" => instance}
        })

      refute ctx_resp["result"]["isError"] == true
      ctx_body = ctx_resp["result"]["structuredContent"]
      assert canonical(ctx_body["workspace_root"]) == canonical(ctx.workspace_a)

      read_resp =
        rpc_call(port, 31, "tools/call", %{
          "name" => "read_buffer",
          "arguments" => %{"core_instance_id" => instance, "path" => "hello.ex"}
        })

      refute read_resp["result"]["isError"] == true
      assert read_resp["result"]["structuredContent"]["content"] =~ "defmodule Hello"

      start_resp =
        rpc_call(port, 4, "tools/call", %{
          "name" => "start_session",
          "arguments" => %{
            "core_instance_id" => instance,
            "model" => StandIn.model_reference(),
            "thinking" => "off",
            "label" => "Go Bridge E2E"
          }
        })

      refute start_resp["result"]["isError"] == true
      session_id = start_resp["result"]["structuredContent"]["session_id"]
      assert is_binary(session_id)

      prompt_resp =
        rpc_call(port, 5, "tools/call", %{
          "name" => "send_prompt",
          "arguments" => %{
            "core_instance_id" => instance,
            "session_id" => session_id,
            "prompt" => "Say hi",
            "submission_id" => "11111111-2222-4333-8444-000000000001",
            "wait_ms" => 5_000
          }
        })

      refute prompt_resp["result"]["isError"] == true
      turn = prompt_resp["result"]["structuredContent"]
      assert turn["state"] == "done"
      assert turn["result"] =~ "Turn A complete."

      close_resp =
        rpc_call(port, 6, "tools/call", %{
          "name" => "close_session",
          "arguments" => %{"core_instance_id" => instance, "session_id" => session_id}
        })

      refute close_resp["result"]["isError"] == true
      assert info.identity.core_instance_id != ""
    after
      close_port_safely(port)
    end
  end

  test "instance resolution never changes the catalog or implicitly targets another request",
       ctx do
    opts_a = start_options!(ctx, :ro_a)
    opts_b = start_options!(ctx, :ro_b)

    %{info: info_a} =
      start_headless_mcp!(ctx, :multi_a, workspace: ctx.workspace_a, options: opts_a)

    %{info: info_b} =
      start_headless_mcp!(ctx, :multi_b, workspace: ctx.workspace_b, options: opts_b)

    launcher = Path.join(File.cwd!(), "bin/lib/minga")

    port =
      open_bridge_port(
        launcher,
        ["mcp"],
        cd: ctx.base,
        env: [
          {~c"MINGA_MCP_RUNTIME_DIR", String.to_charlist(ctx.runtime_dir)},
          {~c"MINGA_MCP_BIN", String.to_charlist(ctx.mcp_bin)},
          {~c"MINGA_SKIP_NATIVE_LAUNCH_BUILD", ~c"1"}
        ]
      )

    try do
      catalog = rpc_call(port, 1, "tools/list", %{})

      # Unattached mode because two instances exist and PWD (ctx.base) matches neither.
      rejected = rpc_call(port, 2, "tools/call", %{"name" => "get_context", "arguments" => %{}})
      assert rejected["result"]["isError"] == true
      [%{"text" => err_json}] = rejected["result"]["content"]
      err_payload = JSON.decode!(err_json)
      assert err_payload["code"] == "instance_not_selected"
      assert [_, _] = err_payload["candidates"]
      refute err_json =~ info_a.identity.token
      refute err_json =~ info_b.identity.token

      listed = rpc_call(port, 3, "tools/call", %{"name" => "list_instances", "arguments" => %{}})
      instances = listed["result"]["structuredContent"]["instances"]
      assert [_, _] = instances

      selected =
        rpc_call(port, 4, "tools/call", %{
          "name" => "select_instance",
          "arguments" => %{"project" => ctx.workspace_b}
        })

      refute selected["result"]["isError"] == true

      assert selected["result"]["structuredContent"]["core_instance_id"] ==
               info_b.identity.core_instance_id

      assert rpc_call(port, 6, "tools/list", %{})["result"] == catalog["result"]
      assert rpc_call(port, 7, "tools/call", %{"name" => "get_context"})["result"]["isError"]

      ctx_resp =
        rpc_call(port, 5, "tools/call", %{
          "name" => "get_context",
          "arguments" => %{"core_instance_id" => info_b.identity.core_instance_id}
        })

      refute ctx_resp["result"]["isError"] == true

      assert canonical(ctx_resp["result"]["structuredContent"]["workspace_root"]) ==
               canonical(ctx.workspace_b)
    after
      close_port_safely(port)
    end
  end

  test "bridged discover_operations and invoke_operation support paging, two editors, duplicate names, stale offers, and permission changes on one connection",
       ctx do
    reg_a = :"bridge_op_reg_a_#{System.unique_integer([:positive])}"
    reg_b = :"bridge_op_reg_b_#{System.unique_integer([:positive])}"
    start_supervised!(Supervisor.child_spec({CommandRegistry, name: reg_a}, id: :bridge_op_a))
    start_supervised!(Supervisor.child_spec({CommandRegistry, name: reg_b}, id: :bridge_op_b))

    test_pid = self()

    notebook_a = %Command{
      name: :open_notebook,
      description: "Open Notebook",
      agent_help: true,
      input_schema: %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{"heading" => %{"type" => "string", "minLength" => 1}}
      },
      execute: fn state, args ->
        send(test_pid, {:bridge_notebook, :a, args})
        {:ok, state, %{status_note: Map.get(args, "heading", "root")}}
      end
    }

    notebook_b = %Command{
      name: :open_notebook,
      description: "Open Notebook",
      agent_help: true,
      execute: fn state ->
        send(test_pid, {:bridge_notebook, :b})
        state
      end
    }

    assert :ok =
             CommandRegistry.register_command(reg_a, {:extension, :notebook}, notebook_a, :user)

    assert :ok =
             CommandRegistry.register_command(reg_b, {:extension, :notebook}, notebook_b, :user)

    opts_a = start_options!(ctx, :bridge_op_a)
    opts_b = start_options!(ctx, :bridge_op_b)

    %{editor: editor_a, info: info_a} =
      start_generation_mcp!(ctx, :op_a,
        workspace: ctx.workspace_a,
        options: opts_a,
        mode: :read_only,
        command_registry: reg_a
      )

    %{info: info_b} =
      start_generation_mcp!(ctx, :op_b,
        workspace: ctx.workspace_b,
        options: opts_b,
        mode: :read_only,
        command_registry: reg_b
      )

    id_a = info_a.identity.core_instance_id
    id_b = info_b.identity.core_instance_id

    port = open_bridge_port(ctx.mcp_bin, ["--runtime-dir", ctx.runtime_dir])

    try do
      # MCP 2026-07-28 caching rules: tools/list has ttlMs: 0, cacheScope: "private",
      # exposes discover_operations & invoke_operation, and NEVER adds a dedicated open_notebook tool.
      tools1 = rpc_call(port, 1, "tools/list", %{})
      assert tools1["result"]["ttlMs"] == 0
      assert tools1["result"]["cacheScope"] == "private"
      tool_names = Enum.map(tools1["result"]["tools"], & &1["name"])
      assert "discover_operations" in tool_names
      assert "invoke_operation" in tool_names
      refute "open_notebook" in tool_names

      # Bounded pagination over the bridge on Editor A
      p1 =
        rpc_call(port, 2, "tools/call", %{
          "name" => "discover_operations",
          "arguments" => %{"core_instance_id" => id_a, "limit" => 4}
        })

      refute p1["result"]["isError"] == true
      body1 = p1["result"]["structuredContent"]
      assert body1["instance"]["core_instance_id"] == id_a
      assert body1["page"]["returned"] == 4
      assert body1["page"]["truncated"] == true
      assert is_binary(body1["page"]["next_cursor"])

      p2 =
        rpc_call(port, 3, "tools/call", %{
          "name" => "discover_operations",
          "arguments" => %{
            "core_instance_id" => id_a,
            "limit" => 4,
            "cursor" => body1["page"]["next_cursor"]
          }
        })

      refute p2["result"]["isError"] == true
      body2 = p2["result"]["structuredContent"]
      assert body2["page"]["offset"] == 4

      # Invoke built-in open_location via bridged discover + invoke
      nav =
        rpc_call(port, 4, "tools/call", %{
          "name" => "discover_operations",
          "arguments" => %{
            "core_instance_id" => id_a,
            "purpose" => "navigation",
            "query" => "open_location"
          }
        })

      [open_op] = nav["result"]["structuredContent"]["operations"]
      assert open_op["availability"]["status"] == "available"

      opened =
        rpc_call(port, 5, "tools/call", %{
          "name" => "invoke_operation",
          "arguments" => %{
            "core_instance_id" => id_a,
            "operation" => "builtin:open_location",
            "offer" => open_op["offer"],
            "arguments" => %{"path" => "hello.ex", "line" => 1, "column" => 0}
          }
        })

      refute opened["result"]["isError"] == true
      assert opened["result"]["structuredContent"]["status"] == "applied"
      assert opened["result"]["structuredContent"]["affected"]["relative_path"] == "hello.ex"

      # Discover Open Notebook on Editor A (permission_required before grant)
      nb1 =
        rpc_call(port, 6, "tools/call", %{
          "name" => "discover_operations",
          "arguments" => %{"core_instance_id" => id_a, "query" => "notebook"}
        })

      [nb_op1] = nb1["result"]["structuredContent"]["operations"]
      assert nb_op1["id"] == "extension:notebook:open_notebook"
      assert nb_op1["availability"]["status"] == "permission_required"

      # Authorize on Editor A only -> fresh discovery on the SAME bridge connection shows available
      assert {:ok, _} =
               MingaEditor.authorize_mcp_operation(editor_a, "extension:notebook:open_notebook")

      nb2 =
        rpc_call(port, 7, "tools/call", %{
          "name" => "discover_operations",
          "arguments" => %{"core_instance_id" => id_a, "query" => "notebook"}
        })

      [nb_op2] = nb2["result"]["structuredContent"]["operations"]
      assert nb_op2["availability"]["status"] == "available"

      inv_a =
        rpc_call(port, 8, "tools/call", %{
          "name" => "invoke_operation",
          "arguments" => %{
            "core_instance_id" => id_a,
            "operation" => "extension:notebook:open_notebook",
            "offer" => nb_op2["offer"],
            "arguments" => %{"heading" => "Decisions"}
          }
        })

      assert inv_a["result"]["structuredContent"]["status"] == "applied"
      assert inv_a["result"]["structuredContent"]["affected"]["status_note"] == "Decisions"
      assert_receive {:bridge_notebook, :a, %{"heading" => "Decisions"}}

      # Replaying Editor A's offer against Editor B fails with instance_mismatch
      inv_b =
        rpc_call(port, 9, "tools/call", %{
          "name" => "invoke_operation",
          "arguments" => %{
            "core_instance_id" => id_b,
            "operation" => "extension:notebook:open_notebook",
            "offer" => nb_op2["offer"]
          }
        })

      assert inv_b["result"]["structuredContent"]["status"] == "stale"
      assert inv_b["result"]["structuredContent"]["reason_code"] == "instance_mismatch"
      refute_receive {:bridge_notebook, :b}

      # Replacing registration on Editor A invalidates offer & strips authorization, while tools/list stays stable
      assert :ok =
               CommandRegistry.register_command(reg_a, {:extension, :notebook}, notebook_a, :user)

      stale =
        rpc_call(port, 10, "tools/call", %{
          "name" => "invoke_operation",
          "arguments" => %{
            "core_instance_id" => id_a,
            "operation" => "extension:notebook:open_notebook",
            "offer" => nb_op2["offer"]
          }
        })

      assert stale["result"]["structuredContent"]["status"] == "stale"
      assert stale["result"]["structuredContent"]["reason_code"] == "registration_replaced"

      nb3 =
        rpc_call(port, 11, "tools/call", %{
          "name" => "discover_operations",
          "arguments" => %{"core_instance_id" => id_a, "query" => "notebook"}
        })

      [nb_op3] = nb3["result"]["structuredContent"]["operations"]
      assert nb_op3["availability"]["status"] == "permission_required"

      tools2 = rpc_call(port, 12, "tools/list", %{})
      assert tools2["result"] == tools1["result"]
    after
      close_port_safely(port)
    end
  end

  defp ensure_mcp_binary! do
    priv_bin = Path.join(File.cwd!(), "priv/minga-mcp")

    if File.regular?(priv_bin) do
      priv_bin
    else
      build_rust_mcp_binary!()
    end
  end

  defp build_rust_mcp_binary! do
    unless System.find_executable("cargo") do
      flunk("priv/minga-mcp missing and `cargo` executable not found; run `mix native.build.mcp`")
    end

    rust_dir = Path.join(File.cwd!(), "rust")

    {_out, 0} =
      System.cmd("cargo", ["build", "--locked", "-p", "minga-mcp"],
        cd: rust_dir,
        stderr_to_stdout: true
      )

    target_dir =
      case System.get_env("CARGO_TARGET_DIR") do
        dir when is_binary(dir) and dir != "" -> Path.expand(dir)
        _ -> Path.join(rust_dir, "target")
      end

    Path.join([target_dir, "debug", "minga-mcp"])
  end

  defp start_options!(ctx, tag) do
    opts =
      start_supervised!(
        Supervisor.child_spec(
          {Options, name: :"bridge_opts_#{tag}_#{System.unique_integer([:positive])}"},
          id: {:bridge_opts, tag}
        )
      )

    {:ok, _} =
      Options.set(opts, :mcp_server, if(tag == :sessions, do: :sessions, else: :read_only))

    _ = ctx
    opts
  end

  defp start_generation_mcp!(ctx, tag, opts) do
    suffix = System.unique_integer([:positive])
    workspace = Keyword.fetch!(opts, :workspace)
    options_server = Keyword.fetch!(opts, :options)

    events_registry = :"bridge_gen_events_#{tag}_#{suffix}"

    start_supervised!(
      Supervisor.child_spec(
        {Registry, keys: :duplicate, name: events_registry},
        id: {:bridge_gen_events, tag}
      )
    )

    children_sup =
      start_supervised!(
        Supervisor.child_spec(
          {DynamicSupervisor, strategy: :one_for_one},
          id: {:bridge_gen_children_sup, tag}
        )
      )

    session_manager =
      start_supervised!(
        Supervisor.child_spec(
          {SessionManager,
           name: nil,
           session_supervisor: children_sup,
           artifact_runtime: start_temporary_artifact_runtime()},
          id: {:bridge_gen_session_mgr, tag}
        )
      )

    mode = Keyword.get(opts, :mode, :sessions)
    command_registry = Keyword.get(opts, :command_registry)

    editor_opts =
      [
        name: {:global, {__MODULE__, tag, suffix, :editor}},
        backend: :headless,
        redirect_console: false,
        rendering: :disabled,
        port_manager: nil,
        events_registry: events_registry,
        options_server: options_server,
        suppress_tool_prompts: true,
        project_root: workspace,
        agent_session_manager: session_manager,
        agent_provider_module: Keyword.get(opts, :agent_provider_module, ScriptedProvider),
        agent_provider_opts: Keyword.get(opts, :agent_provider_opts, [])
      ]
      |> then(fn list ->
        if command_registry,
          do: Keyword.put(list, :command_registry, command_registry),
          else: list
      end)

    sup_opts = [
      name: nil,
      task_supervisor_name: {:global, {__MODULE__, tag, suffix, :tasks}},
      scheduler_name: {:global, {__MODULE__, tag, suffix, :scheduler}},
      options_server: options_server,
      mcp_server: [mode: mode, runtime_dir: ctx.runtime_dir],
      editor: {MingaEditor, editor_opts}
    ]

    generation =
      start_supervised!(
        Supervisor.child_spec({GenerationSupervisor, sup_opts},
          id: {:bridge_gen, tag},
          restart: :temporary
        )
      )

    {:ok, editor} = GenerationSupervisor.editor_owner(generation)
    mcp_sup = child_pid!(generation, MingaEditor.MCP.Supervisor)
    mcp_server = child_pid!(mcp_sup, Server)
    info = Server.info(mcp_server)
    _ = Call.state(editor)

    %{generation: generation, editor: editor, mcp_server: mcp_server, info: info}
  end

  defp start_headless_mcp!(ctx, tag, opts) do
    workspace = Keyword.fetch!(opts, :workspace)
    options_server = Keyword.fetch!(opts, :options)

    rt_sup =
      start_supervised!(
        Supervisor.child_spec(
          {RuntimeSupervisor,
           name: nil,
           editor_supervisor_name: nil,
           generation_name: nil,
           mode: :headless_mcp,
           options_server: options_server,
           project_root: workspace,
           mcp_server: [mode: :from_config, runtime_dir: ctx.runtime_dir]},
          id: {:bridge_rt, tag}
        )
      )

    editor_sup = child_pid!(rt_sup, MingaEditor.Supervisor)
    generation = child_pid!(editor_sup, GenerationSupervisor)
    {:ok, editor} = GenerationSupervisor.editor_owner(generation)
    mcp_sup = child_pid!(generation, MingaEditor.MCP.Supervisor)
    mcp_server = child_pid!(mcp_sup, Server)
    info = Server.info(mcp_server)
    _ = Call.state(editor)

    %{rt_sup: rt_sup, editor: editor, mcp_server: mcp_server, info: info}
  end

  defp child_pid!(sup, id) do
    case List.keyfind(Supervisor.which_children(sup), id, 0) do
      {^id, pid, _type, _mods} when is_pid(pid) -> pid
      other -> flunk("Expected child #{inspect(id)} under #{inspect(sup)}, got #{inspect(other)}")
    end
  end

  defp open_bridge_port(executable, args, opts \\ []) do
    port_opts =
      [
        {:args, args},
        :binary,
        :use_stdio,
        :exit_status,
        {:line, 262_144}
      ] ++
        if(opts[:cd], do: [{:cd, opts[:cd]}], else: []) ++
        if(opts[:env], do: [{:env, opts[:env]}], else: [])

    Port.open({:spawn_executable, executable}, port_opts)
  end

  defp rpc_call(port, id, method, params) do
    params =
      Map.put(params, "_meta", %{
        "io.modelcontextprotocol/protocolVersion" => Protocol.version(),
        "io.modelcontextprotocol/clientCapabilities" => %{},
        "io.modelcontextprotocol/clientInfo" => %{"name" => "bridge-test", "version" => "1"}
      })

    msg =
      JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
        "\n"

    Port.command(port, msg)
    assert %{"id" => ^id, "result" => %{"resultType" => "complete"}} = response = recv_line(port)
    response
  end

  defp recv_line(port) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        JSON.decode!(line)

      {^port, {:exit_status, status}} ->
        flunk("minga-mcp exited unexpectedly with status #{status}")
    after
      wait_timeout() ->
        flunk("timed out waiting for minga-mcp JSON-RPC response")
    end
  end

  defp close_port_safely(port) do
    if Port.info(port) != nil do
      Port.close(port)
    end
  rescue
    ArgumentError -> :ok
  end

  defp canonical(path) do
    case Minga.Project.Root.canonical_path(path, allow_missing: false) do
      {:ok, p} -> p
      _ -> Path.expand(path)
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
