defmodule MingaEditor.MCP.ServerTest do
  use ExUnit.Case, async: false

  import Bitwise, only: [&&&: 2]
  import ExUnit.CaptureLog

  alias Minga.Buffer
  alias Minga.Command
  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Config.Options
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.Help.Lookup
  alias Minga.Runtime.Supervisor, as: RuntimeSupervisor
  alias Minga.Test.Call
  alias MingaEditor.Commands.MCP, as: MCPCommands
  alias MingaEditor.Effects.McpServerReconfigure
  alias MingaEditor.GenerationSupervisor
  alias MingaEditor.MCP.Connection
  alias MingaEditor.MCP.Server
  alias MingaEditor.MCP.Tools
  alias Minga.Test.HandledObserver
  alias MingaEditor.NativeIPC.NativePresentationObservation
  alias MingaEditor.StatusBar.Data, as: StatusBarData
  alias MingaEditor.Shell.Traditional.Modeline

  @max_frame 131_072

  setup do
    base =
      Path.join(
        Minga.Test.TempDir.root!(),
        "minga-mcp-test-#{System.unique_integer([:positive])}"
      )

    workspace = Path.join(base, "workspace")
    outside = Path.join(base, "outside")
    runtime_dir = Path.join(base, "runtime")

    File.mkdir_p!(workspace)
    File.mkdir_p!(outside)

    File.write!(
      Path.join(workspace, "hello.ex"),
      "defmodule Hello do\n  def world, do: :ok\nend\n"
    )

    File.write!(Path.join(workspace, "emoji.txt"), "😀hello world\nsecond line\n")
    File.write!(Path.join(workspace, ".env"), "SECRET=123\n")
    File.write!(Path.join(workspace, ".env.local"), "SECRET=456\n")
    File.write!(Path.join(workspace, "server.pem"), "PEM\n")
    File.write!(Path.join(workspace, "private.key"), "KEY\n")
    File.write!(Path.join(workspace, "id_rsa"), "RSA\n")
    File.write!(Path.join(workspace, "id_ed25519"), "ED25519\n")
    File.write!(Path.join(workspace, "id_ecdsa"), "ECDSA\n")
    File.write!(Path.join(workspace, "id_dsa"), "DSA\n")
    File.write!(Path.join(workspace, "legacy.ppk"), "PPK\n")
    File.write!(Path.join(workspace, "authorized_keys"), "AUTH\n")
    File.write!(Path.join(workspace, "known_hosts"), "HOSTS\n")
    File.write!(Path.join(outside, "secret.txt"), "top secret\n")
    File.ln_s!(Path.join(outside, "secret.txt"), Path.join(workspace, "escape_link.txt"))

    on_exit(fn -> File.rm_rf!(base) end)

    diag_server = start_supervised!({Diagnostics, name: :"mcp_diag_#{System.unique_integer()}"})

    msg_lines =
      Enum.map_join(1..30, "\n", fn i ->
        "msg line #{i} #{if rem(i, 5) == 0, do: "ERR_TAG", else: "INFO_TAG"}"
      end)

    msg_buf =
      start_supervised!(
        Supervisor.child_spec(
          {Buffer, content: msg_lines, buffer_type: :nofile, buffer_name: "*Messages*"},
          id: :mcp_test_messages_buffer
        )
      )

    events_registry = :"mcp_events_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec(
        {Registry, keys: :duplicate, name: events_registry},
        id: :mcp_test_events_registry
      )
    )

    %{
      base: base,
      workspace: workspace,
      outside: outside,
      runtime_dir: runtime_dir,
      diag_server: diag_server,
      msg_buf: msg_buf,
      events_registry: events_registry
    }
  end

  defp start_mcp_generation!(ctx, opts \\ []) do
    backend = Keyword.get(opts, :backend, :headless)
    mode = Keyword.get(opts, :mode, :read_only)
    runtime_dir = Keyword.get(opts, :runtime_dir, ctx.runtime_dir)
    workspace = Keyword.get(opts, :workspace, ctx.workspace)
    command_registry = Keyword.get(opts, :command_registry)
    options_server = Keyword.get(opts, :options_server)
    editor_name = {:global, {__MODULE__, make_ref(), :editor}}

    editor_opts =
      [
        name: editor_name,
        backend: backend,
        redirect_console: false,
        rendering: :disabled,
        port_manager: nil,
        events_registry: ctx.events_registry,
        suppress_tool_prompts: true,
        project_root: workspace
      ]
      |> then(fn list ->
        if command_registry,
          do: Keyword.put(list, :command_registry, command_registry),
          else: list
      end)
      |> then(fn list ->
        if options_server, do: Keyword.put(list, :options_server, options_server), else: list
      end)

    sup_opts = [
      name: nil,
      task_supervisor_name: {:global, {__MODULE__, make_ref(), :tasks}},
      scheduler_name: {:global, {__MODULE__, make_ref(), :scheduler}},
      mcp_server: [
        mode: mode,
        runtime_dir: runtime_dir,
        diagnostics_server: ctx.diag_server,
        messages_buffer: ctx.msg_buf
      ],
      editor: {MingaEditor, editor_opts}
    ]

    generation =
      start_supervised!(
        Supervisor.child_spec({GenerationSupervisor, sup_opts},
          id: {:mcp_gen, make_ref()},
          restart: :temporary
        )
      )

    {:ok, editor} = GenerationSupervisor.editor_owner(generation)
    mcp_sup = child_pid!(generation, MingaEditor.MCP.Supervisor)
    mcp_server = child_pid!(mcp_sup, MingaEditor.MCP.Server)
    info = Server.info(mcp_server)

    %{
      generation: generation,
      editor: editor,
      mcp_sup: mcp_sup,
      mcp_server: mcp_server,
      info: info
    }
  end

  defp child_pid!(sup, id) do
    case List.keyfind(Supervisor.which_children(sup), id, 0) do
      {^id, pid, _type, _mods} when is_pid(pid) -> pid
      other -> flunk("Expected child #{inspect(id)} under #{inspect(sup)}, got #{inspect(other)}")
    end
  end

  # Waits for the editor to record `count` MCP clients, then returns the MCP segment's words.
  defp await_mcp_text(editor, count) do
    state =
      HandledObserver.await(editor, fn
        %{session: %{mcp_server: %{clients: ^count}}} = state -> state
        _other -> nil
      end)

    modeline = state |> StatusBarData.from_state() |> StatusBarData.to_modeline_data()
    %{right: right} = Modeline.gui_segments(modeline, state.appearance.theme)
    Enum.find_value(right, fn segment -> segment.id == :mcp and segment.text end)
  end

  defp connect_and_hello(socket_path, instance_id, token) do
    {:ok, sock} = connect_unix(socket_path)

    send_frame(sock, %{
      "version" => 1,
      "type" => "hello",
      "core_instance_id" => instance_id,
      "token" => token
    })

    {sock, recv_frame(sock)}
  end

  defp connect_unix(socket_path) do
    :gen_tcp.connect(
      {:local, String.to_charlist(socket_path)},
      0,
      [:binary, {:packet, 4}, {:packet_size, @max_frame}, {:active, false}],
      wait_timeout()
    )
  end

  defp send_frame(sock, map) do
    :ok = :gen_tcp.send(sock, JSON.encode!(map))
  end

  defp recv_frame(sock) do
    {:ok, bin} = :gen_tcp.recv(sock, 0, wait_timeout())
    JSON.decode!(bin)
  end

  defp call_tool(sock, id, tool, args) do
    send_frame(sock, %{
      "version" => 1,
      "id" => id,
      "type" => "tool_call",
      "tool" => tool,
      "arguments" => args
    })

    recv_frame(sock)
  end

  describe "supervision, descriptor security, and lifecycle" do
    test "places MCP.Supervisor immediately after :editor_owner with transient restart and secure permissions",
         ctx do
      %{generation: generation, mcp_sup: mcp_sup, info: info} = start_mcp_generation!(ctx)

      children = Supervisor.which_children(generation)
      # Supervisor.which_children/1 returns children in reverse start order
      ids = children |> Enum.map(&elem(&1, 0)) |> Enum.reverse()
      editor_idx = Enum.find_index(ids, &(&1 == :editor_owner))
      mcp_idx = Enum.find_index(ids, &(&1 == MingaEditor.MCP.Supervisor))
      assert is_integer(editor_idx)
      assert mcp_idx == editor_idx + 1

      assert %{restart: :transient, type: :supervisor} =
               MingaEditor.MCP.Supervisor.child_spec(mode: :read_only, generation: generation)

      assert info.status == :active
      assert File.exists?(info.socket_path)
      assert File.exists?(info.descriptor_path)

      # Verify permissions: 0o700 dir, 0o600 socket and descriptor
      assert (File.stat!(ctx.runtime_dir).mode &&& 0o777) == 0o700
      assert (File.stat!(info.socket_path).mode &&& 0o777) == 0o600
      assert (File.stat!(info.descriptor_path).mode &&& 0o777) == 0o600

      # Verify descriptor JSON fields and omission of euid
      descriptor = info.descriptor_path |> File.read!() |> JSON.decode!()
      assert descriptor["version"] == 1
      assert descriptor["core_instance_id"] == info.identity.core_instance_id
      assert descriptor["socket"] == info.socket_path
      assert descriptor["token"] == info.identity.token
      assert descriptor["mode"] == "read_only"
      assert descriptor["platform"] == "headless"
      assert is_integer(descriptor["pid"])
      assert is_binary(descriptor["workspace_root"])
      refute Map.has_key?(descriptor, "euid")

      assert {:ok, _task_sup} = {:ok, child_pid!(mcp_sup, :mcp_tasks)}
    end

    test "GenerationSupervisor restart rotates core_instance_id and token and invalidates old socket",
         ctx do
      %{generation: generation, editor: old_editor, mcp_server: old_mcp, info: old_info} =
        start_mcp_generation!(ctx)

      old_id = old_info.identity.core_instance_id
      old_token = old_info.identity.token
      old_sock_path = old_info.socket_path
      old_desc_path = old_info.descriptor_path

      mcp_ref = Process.monitor(old_mcp)
      editor_ref = Process.monitor(old_editor)

      Process.exit(old_editor, :kill)

      assert_receive {:DOWN, ^editor_ref, :process, ^old_editor, :killed}
      assert_receive {:DOWN, ^mcp_ref, :process, ^old_mcp, _reason}

      {:ok, new_editor} = GenerationSupervisor.editor_owner(generation)
      new_mcp_sup = child_pid!(generation, MingaEditor.MCP.Supervisor)
      new_mcp = child_pid!(new_mcp_sup, MingaEditor.MCP.Server)
      new_info = Server.info(new_mcp)

      assert new_editor != old_editor
      assert new_mcp != old_mcp
      assert new_info.status == :active
      assert new_info.identity.core_instance_id != old_id
      assert new_info.identity.token != old_token
      assert new_info.socket_path != old_sock_path
      refute File.exists?(old_sock_path)
      refute File.exists?(old_desc_path)

      # Old token cannot authenticate against the new socket
      {sock, resp} = connect_and_hello(new_info.socket_path, old_id, old_token)
      assert %{"ok" => false, "code" => "authentication_failed"} = resp
      :gen_tcp.close(sock)
    end

    test "the modeline counts authenticated MCP clients as they connect and leave", ctx do
      %{editor: editor, info: info} = start_mcp_generation!(ctx)

      hello = fn ->
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)
      end

      assert "MCP on · no clients" == await_mcp_text(editor, 0)

      {first, %{"type" => "hello_ok"}} = hello.()
      assert "MCP on · 1 client" == await_mcp_text(editor, 1)

      {second, %{"type" => "hello_ok"}} = hello.()
      assert "MCP on · 2 clients" == await_mcp_text(editor, 2)

      # A connection that never authenticates is not a client.
      {:ok, stranger} = connect_unix(info.socket_path)

      :gen_tcp.close(first)
      assert "MCP on · 1 client" == await_mcp_text(editor, 1)

      :gen_tcp.close(second)
      :gen_tcp.close(stranger)
      assert "MCP on · no clients" == await_mcp_text(editor, 0)
    end

    test ":mcp-stop immediately revokes socket, descriptor, active tasks, and status bar", ctx do
      %{editor: editor, mcp_server: mcp_server, info: info} = start_mcp_generation!(ctx)

      # Ensure editor received :mcp_server_started and status bar shows MCP
      _ = Call.state(editor)
      %MingaEditor.State{} = editor_state = Call.state(editor)
      assert %{pid: ^mcp_server, mode: :read_only} = editor_state.session.mcp_server

      status_data = StatusBarData.from_state(editor_state)
      assert status_data.common.mcp_mode == :read_only
      modeline_data = StatusBarData.to_modeline_data(status_data)
      assert modeline_data.mcp_mode == :read_only

      %{right: right_segments} =
        Modeline.gui_segments(modeline_data, editor_state.appearance.theme)

      assert Enum.any?(right_segments, fn seg -> seg.id == :mcp and seg.text =~ "MCP on" end)

      # Open an active persistent connection before stopping
      {sock, %{"type" => "hello_ok", "ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      # Execute :mcp-stop command on editor state
      next_editor_state = MCPCommands.execute(editor_state, :mcp_stop)
      assert next_editor_state.session.mcp_server == nil
      next_status = StatusBarData.from_state(next_editor_state)
      assert next_status.common.mcp_mode == nil

      %{left: next_left, right: next_right} =
        Modeline.gui_segments(
          StatusBarData.to_modeline_data(next_status),
          next_editor_state.appearance.theme
        )

      refute Enum.any?(next_left ++ next_right, fn seg -> seg.id == :mcp end)

      # Listener closed, files unlinked, active connection disconnected/rejected
      assert Server.info(mcp_server).status == :stopped
      refute File.exists?(info.socket_path)
      refute File.exists?(info.descriptor_path)
      assert {:error, _} = connect_unix(info.socket_path)

      # Active socket is closed immediately or rejects subsequent requests
      case :gen_tcp.send(
             sock,
             JSON.encode!(%{"version" => 1, "id" => "after-stop", "type" => "ping"})
           ) do
        {:error, reason} when reason in [:closed, :epipe] ->
          :ok

        :ok ->
          case :gen_tcp.recv(sock, 0, wait_timeout()) do
            {:error, :closed} -> :ok
            {:ok, bin} -> assert %{"ok" => false, "code" => "server_stopped"} = JSON.decode!(bin)
          end
      end

      :gen_tcp.close(sock)
    end
  end

  describe "transport authentication, schema validation, and frame limits" do
    test "rejects bad tokens, extra keys, unknown tools, and 128 KiB oversized frames", ctx do
      %{info: info} = start_mcp_generation!(ctx)
      id = info.identity.core_instance_id
      token = info.identity.token

      # Extra property on hello fails additionalProperties: false
      {:ok, bad_hello_sock} = connect_unix(info.socket_path)

      send_frame(bad_hello_sock, %{
        "version" => 1,
        "type" => "hello",
        "core_instance_id" => id,
        "token" => token,
        "extra" => true
      })

      assert %{"ok" => false, "code" => "invalid_request"} = recv_frame(bad_hello_sock)
      :gen_tcp.close(bad_hello_sock)

      # Wrong token fails with constant-time auth failure
      {bad_auth_sock, resp} = connect_and_hello(info.socket_path, id, "wrong-token")
      assert %{"ok" => false, "code" => "authentication_failed"} = resp
      :gen_tcp.close(bad_auth_sock)

      # Valid auth -> multi-request loop
      {sock, %{"type" => "hello_ok", "ok" => true, "tools" => tools}} =
        connect_and_hello(info.socket_path, id, token)

      assert Enum.map(tools, & &1["name"]) == [
               "minga_help",
               "get_context",
               "discover_operations",
               "invoke_operation",
               "read_buffer",
               "list_diagnostics",
               "get_messages",
               "open_location",
               "read_screen",
               "run_command"
             ]

      send_frame(sock, %{"version" => 1, "id" => 1, "type" => "ping"})
      assert %{"type" => "pong", "id" => 1, "ok" => true} = recv_frame(sock)

      send_frame(sock, %{"version" => 1, "id" => 2, "type" => "list_tools"})

      assert %{"type" => "tools_list", "id" => 2, "ok" => true, "tools" => ^tools} =
               recv_frame(sock)

      help = Enum.find(tools, &(&1["name"] == "minga_help"))

      for tool <- tools do
        refute Map.has_key?(tool["inputSchema"]["properties"], "core_instance_id")
        refute "core_instance_id" in Map.get(tool["inputSchema"], "required", [])
      end

      assert "query" in help["inputSchema"]["required"]

      assert help["inputSchema"]["properties"]["query"] ==
               Lookup.descriptor()["inputSchema"]["properties"]["query"]

      for query <- [
            "Minga.Config.command/3",
            "Minga.API.findings/3",
            "Minga.API.findings/3#example",
            "Publish jumpable Quickfix results from my config command",
            "How can I read the current unsaved buffer?",
            "Minga.Buffer.content/1"
          ] do
        args = %{"query" => query}
        assert {:ok, expected} = Lookup.call(args, :host)

        assert %{"ok" => true, "result" => ^expected} =
                 call_tool(sock, "help", "minga_help", args)
      end

      for {query, canonical} <- [
            {"MingaEditor.Extension.Sidebar.register",
             "MingaEditor.Extension.Sidebar.register/2"},
            {"MingaEditor.Extension.Sidebar.publish_snapshot/3",
             "MingaEditor.Extension.Sidebar.publish_snapshot/3"},
            {"MingaEditor.Extension.EditorAPI.navigate_to/4",
             "MingaEditor.Extension.EditorAPI.navigate_to/4"},
            {"Minga.Config.bind/5", "Minga.Config.bind/5"}
          ] do
        assert %{"ok" => true, "result" => %{"status" => "entry", "text" => contract}} =
                 call_tool(sock, "help-entry", "minga_help", %{"query" => query})

        assert contract =~ "\n\n#{canonical}\n"
        assert contract =~ "Sources: "
      end

      assert %{"ok" => true, "result" => %{"status" => "matches", "text" => overloads}} =
               call_tool(sock, "help-overloads", "minga_help", %{"query" => "Minga.Config.bind"})

      assert [["Minga.Config.bind/4"], ["Minga.Config.bind/5"]] =
               Regex.scan(~r/^\- (\S+) \(/m, overloads, capture: :all_but_first)

      assert %{
               "ok" => true,
               "result" => %{"status" => "not_found", "text" => missing}
             } =
               call_tool(sock, "help-hidden", "minga_help", %{
                 "query" => "Minga.Config.register_declared_command"
               })

      assert missing =~ "No public entry with that identity"

      assert %{"ok" => true, "result" => %{"status" => "matches", "text" => placement}} =
               call_tool(sock, "help-placement", "minga_help", %{"query" => "right sidebar"})

      assert placement =~
               "Installed Help matches:\n- MingaEditor.Extension.Sidebar.register/2 (extension):"

      assert placement =~ "`:left`"
      assert placement =~ "`placement: :right`"

      guide = "help:guide:minga/architecture#the-big-idea"

      assert %{"ok" => true, "result" => %{"status" => "entry", "next" => cursor, "text" => page}} =
               call_tool(sock, "help-guide", "minga_help", %{"query" => guide})

      assert page =~ "guide:minga/architecture"
      assert page =~ "## The Big Idea"
      assert byte_size(page) <= 2_048

      assert %{"ok" => true, "result" => %{"status" => "entry", "text" => continued}} =
               call_tool(sock, "help-continuation", "minga_help", %{"query" => cursor})

      assert byte_size(continued) <= 2_048
      refute continued == page

      assert %{"ok" => true, "result" => %{"status" => "unavailable", "text" => text}} =
               call_tool(sock, "help-facts", "minga_help", %{"query" => "command:format_buffer"})

      assert text =~ "No attached editor pane"
      refute text =~ "Effective keys"

      assert %{"ok" => false, "code" => "invalid_arguments"} =
               call_tool(sock, "bad-help", "minga_help", %{
                 "query" => "content",
                 "path" => "hello.ex"
               })

      # Unknown tool -> closed-set atom code
      assert %{"ok" => false, "code" => "unknown_tool", "message" => "unknown tool"} =
               call_tool(sock, 3, "delete_everything", %{})

      # additionalProperties: false on tool arguments
      assert %{"ok" => false, "code" => "invalid_arguments"} =
               call_tool(sock, 4, "read_buffer", %{"path" => "hello.ex", "unexpected" => 1})

      assert %{"ok" => false, "code" => "invalid_arguments"} =
               call_tool(sock, 5, "get_context", %{"unknown" => true})

      # Request frame exceeding 128 KiB triggers frame_too_large / emsgsize
      {:ok, big_sock} =
        :gen_tcp.connect(
          {:local, String.to_charlist(info.socket_path)},
          0,
          [:binary, {:packet, 4}, {:active, false}],
          wait_timeout()
        )

      oversized = String.duplicate("a", Connection.max_frame() + 64)
      :ok = :gen_tcp.send(big_sock, oversized)

      # Server closes or replies frame_too_large because {:packet_size, 131_072} rejects oversized packets
      case :gen_tcp.recv(big_sock, 0, wait_timeout()) do
        {:error, :closed} -> :ok
        {:ok, bin} -> assert %{"code" => "frame_too_large"} = JSON.decode!(bin)
      end

      :gen_tcp.close(big_sock)
      :gen_tcp.close(sock)
    end
  end

  describe "five MCP tools and Layer 1 off-mailbox guarantees" do
    test "read_buffer, list_diagnostics, and get_messages work off MingaEditor's mailbox", ctx do
      %{editor: editor, info: info} = start_mcp_generation!(ctx)

      # Open an unsaved dirty buffer for hello.ex
      hello_path = Path.join(ctx.workspace, "hello.ex")

      dirty_buf =
        start_supervised!(
          Supervisor.child_spec({Buffer, file_path: hello_path}, id: :mcp_test_dirty_buffer)
        )

      Buffer.replace_content(
        dirty_buf,
        "defmodule Hello do\n  def unsaved, do: :dirty\nend\n",
        :user
      )

      # Publish warm diagnostics into ETS
      Diagnostics.publish(
        ctx.diag_server,
        :elixir_ls,
        Minga.LSP.SyncServer.path_to_uri(hello_path),
        [
          %Diagnostic{
            range: %{start_line: 1, start_col: 2, end_line: 1, end_col: 10},
            severity: :error,
            message: "undefined function unsaved/0",
            source: "elixir_ls",
            code: "E001"
          },
          %Diagnostic{
            range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 5},
            severity: :warning,
            message: "unused module attribute",
            source: "elixir_ls"
          }
        ]
      )

      {sock, %{"type" => "hello_ok", "ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      # Suspend MingaEditor so its mailbox cannot process ANY messages!
      :sys.suspend(editor)

      try do
        # 1. read_buffer reads unsaved in-memory buffer content off Editor mailbox
        resp = call_tool(sock, "rb-dirty", "read_buffer", %{"path" => "hello.ex"})
        assert %{"ok" => true, "result" => res} = resp
        assert res["source"] == "buffer"
        assert res["dirty"] == true
        assert res["content"] =~ "def unsaved, do: :dirty"
        assert is_integer(res["version"])

        # 2. read_buffer reads unopened disk file within workspace
        resp_disk =
          call_tool(sock, "rb-disk", "read_buffer", %{
            "path" => "emoji.txt",
            "start_line" => 2,
            "line_count" => 1
          })

        assert %{"ok" => true, "result" => disk_res} = resp_disk
        assert disk_res["source"] == "disk"
        assert disk_res["content"] == "second line"

        # 3. read_buffer rejects path escapes, symlink escapes, *Agent*, terminal, and sensitive files
        for bad_path <- [
              "../outside/secret.txt",
              Path.join(ctx.outside, "secret.txt"),
              "escape_link.txt"
            ] do
          assert %{"ok" => false, "code" => "path_outside_workspace"} =
                   call_tool(sock, "rb-esc", "read_buffer", %{"path" => bad_path})
        end

        for special <- ["*Agent*", "*Messages*", "terminal://1"] do
          assert %{"ok" => false, "code" => "buffer_denied"} =
                   call_tool(sock, "rb-spec", "read_buffer", %{"path" => special})
        end

        for secret <- [
              ".env",
              ".env.local",
              "server.pem",
              "private.key",
              "id_rsa",
              "id_ed25519",
              "id_ecdsa",
              "id_dsa",
              "legacy.ppk",
              "authorized_keys",
              "known_hosts"
            ] do
          assert %{"ok" => false, "code" => "sensitive_path_denied"} =
                   call_tool(sock, "rb-sec", "read_buffer", %{"path" => secret})
        end

        # 4. list_diagnostics reads ETS lock-free off Editor mailbox (file-scoped and workspace-scoped)
        assert %{"ok" => true, "result" => diag_res} =
                 call_tool(sock, "diag-all", "list_diagnostics", %{
                   "path" => "hello.ex",
                   "severity" => "error"
                 })

        assert diag_res["total"] == 1
        assert [diag] = diag_res["diagnostics"]
        assert diag["severity"] == "error"
        assert diag["message"] == "undefined function unsaved/0"
        assert diag["range"]["start_line"] == 2

        # Workspace-scoped list_diagnostics (omitting "path") flattens {uri, diags} and excludes outside files
        other_path = Path.join(ctx.workspace, "emoji.txt")
        outside_path = Path.join(ctx.outside, "secret.txt")

        Diagnostics.publish(
          ctx.diag_server,
          :elixir_ls,
          Minga.LSP.SyncServer.path_to_uri(other_path),
          [
            %Diagnostic{
              range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 4},
              severity: :info,
              message: "emoji info"
            }
          ]
        )

        Diagnostics.publish(
          ctx.diag_server,
          :elixir_ls,
          Minga.LSP.SyncServer.path_to_uri(outside_path),
          [
            %Diagnostic{
              range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 4},
              severity: :error,
              message: "outside error"
            }
          ]
        )

        assert %{"ok" => true, "result" => ws_diag_res} =
                 call_tool(sock, "diag-ws", "list_diagnostics", %{})

        assert ws_diag_res["total"] == 3
        ws_messages = Enum.map(ws_diag_res["diagnostics"], & &1["message"])
        assert "undefined function unsaved/0" in ws_messages
        assert "unused module attribute" in ws_messages
        assert "emoji info" in ws_messages
        refute "outside error" in ws_messages

        # 5. get_messages reads *Messages* directly off Editor mailbox with since_line & filter
        assert %{"ok" => true, "result" => tail_res} =
                 call_tool(sock, "msg-tail", "get_messages", %{"limit" => 5})

        assert Enum.count(tail_res["lines"]) == 5
        assert hd(tail_res["lines"])["line"] == 26
        assert tail_res["next_since_line"] == 30

        assert %{"ok" => true, "result" => page_res} =
                 call_tool(sock, "msg-page", "get_messages", %{
                   "since_line" => 20,
                   "limit" => 5,
                   "filter" => "ERR_TAG"
                 })

        assert [
                 %{"line" => 25, "text" => "msg line 25 ERR_TAG"},
                 %{"line" => 30, "text" => "msg line 30 ERR_TAG"}
               ] = page_res["lines"]

        assert page_res["next_since_line"] == 30
      after
        :sys.resume(editor)
      end

      :gen_tcp.close(sock)
    end

    test "non-file *Agent* and terminal buffer pids registered for workspace paths are denied",
         ctx do
      %{info: info} = start_mcp_generation!(ctx)

      agent_buf =
        start_supervised!(
          Supervisor.child_spec(
            {Buffer, content: "secret prompt", buffer_type: :nofile, buffer_name: "*Agent*"},
            id: :mcp_test_agent_buffer
          )
        )

      term_path = Path.join(ctx.workspace, "term_backing.txt")
      File.write!(term_path, "not a terminal")

      term_buf =
        start_supervised!(
          Supervisor.child_spec(
            {Buffer,
             file_path: term_path,
             content: "shell session output",
             buffer_type: :terminal,
             buffer_name: "terminal://workspace"},
            id: :mcp_test_terminal_buffer
          )
        )

      assert Buffer.buffer_type(agent_buf) == :nofile
      assert Buffer.buffer_type(term_buf) == :terminal

      {sock, %{"type" => "hello_ok", "ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      assert %{"ok" => false, "code" => "buffer_denied"} =
               call_tool(sock, "rb-agent", "read_buffer", %{"path" => "*Agent*"})

      assert %{"ok" => false, "code" => "buffer_denied"} =
               call_tool(sock, "rb-term", "read_buffer", %{"path" => "term_backing.txt"})

      :gen_tcp.close(sock)
    end

    test "read_buffer safely truncates multi-byte UTF-8 at 32 KiB on both open buffer and disk",
         ctx do
      %{info: info} = start_mcp_generation!(ctx)

      # Put a 4-byte emoji spanning byte 32,768 (32,767 ASCII bytes + 4-byte emoji = 32,771 bytes on line 1)
      line1 = String.duplicate("a", 32_767) <> "😀"
      utf8_content = line1 <> "\nline two"

      buf_path = Path.join(ctx.workspace, "huge_open.txt")
      disk_path = Path.join(ctx.workspace, "huge_disk.txt")
      File.write!(buf_path, "small\n")
      File.write!(disk_path, utf8_content)

      huge_buf =
        start_supervised!(
          Supervisor.child_spec({Buffer, file_path: buf_path}, id: :mcp_test_huge_buffer)
        )

      Buffer.replace_content(huge_buf, utf8_content, :user)

      {sock, %{"type" => "hello_ok", "ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      # Open buffer truncation must back up to valid UTF-8 and report line_count: 1 (not 2)
      assert %{"ok" => true, "result" => open_res} =
               call_tool(sock, "rb-huge-open", "read_buffer", %{"path" => "huge_open.txt"})

      assert open_res["source"] == "buffer"
      assert open_res["complete"] == false
      assert open_res["line_count"] == 1
      assert String.valid?(open_res["content"])
      assert byte_size(open_res["content"]) == 32_767

      # Disk file truncation must also preserve valid UTF-8 and accurate line_count: 1
      assert %{"ok" => true, "result" => disk_res} =
               call_tool(sock, "rb-huge-disk", "read_buffer", %{"path" => "huge_disk.txt"})

      assert disk_res["source"] == "disk"
      assert disk_res["complete"] == false
      assert disk_res["line_count"] == 1
      assert String.valid?(disk_res["content"])
      assert byte_size(disk_res["content"]) == 32_767

      :gen_tcp.close(sock)
    end

    test "get_messages multi-page since_line pagination handles filter limits and 32 KiB byte cap without skipping",
         ctx do
      %{info: info} = start_mcp_generation!(ctx)

      {sock, %{"type" => "hello_ok", "ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      # 1. Filtered pagination: 6 matches (5, 10, 15, 20, 25, 30) paged 2 at a time
      assert %{"ok" => true, "result" => f1} =
               call_tool(sock, "mf-1", "get_messages", %{
                 "since_line" => 0,
                 "limit" => 2,
                 "filter" => "ERR_TAG"
               })

      assert Enum.map(f1["lines"], & &1["line"]) == [5, 10]
      assert f1["next_since_line"] == 10
      assert f1["has_more"] == true

      assert %{"ok" => true, "result" => f2} =
               call_tool(sock, "mf-2", "get_messages", %{
                 "since_line" => f1["next_since_line"],
                 "limit" => 2,
                 "filter" => "ERR_TAG"
               })

      assert Enum.map(f2["lines"], & &1["line"]) == [15, 20]
      assert f2["next_since_line"] == 20
      assert f2["has_more"] == true

      assert %{"ok" => true, "result" => f3} =
               call_tool(sock, "mf-3", "get_messages", %{
                 "since_line" => f2["next_since_line"],
                 "limit" => 2,
                 "filter" => "ERR_TAG"
               })

      assert Enum.map(f3["lines"], & &1["line"]) == [25, 30]
      assert f3["next_since_line"] == 30
      assert f3["has_more"] == false

      :gen_tcp.close(sock)

      # 2. Byte-capped pagination on a dedicated large *Messages* buffer (12 lines * 4,000 bytes = 48 KB)
      large_lines =
        Enum.map_join(1..12, "\n", fn i ->
          prefix = "L#{String.pad_leading(Integer.to_string(i), 2, "0")}:"
          prefix <> String.duplicate("x", 3_990)
        end)

      big_msg_buf =
        start_supervised!(
          Supervisor.child_spec(
            {Buffer, content: large_lines, buffer_type: :nofile, buffer_name: "*Messages*"},
            id: :mcp_test_big_messages_buffer
          )
        )

      %{info: info2} =
        start_mcp_generation!(%{ctx | msg_buf: big_msg_buf})

      {sock2, %{"type" => "hello_ok", "ok" => true}} =
        connect_and_hello(
          info2.socket_path,
          info2.identity.core_instance_id,
          info2.identity.token
        )

      assert %{"ok" => true, "result" => b1} =
               call_tool(sock2, "mb-1", "get_messages", %{"since_line" => 0, "limit" => 20})

      assert b1["truncated_by_bytes"] == true
      assert b1["has_more"] == true
      first_page_nums = Enum.map(b1["lines"], & &1["line"])
      assert first_page_nums == Enum.to_list(1..b1["next_since_line"])
      assert b1["next_since_line"] < 12

      assert %{"ok" => true, "result" => b2} =
               call_tool(sock2, "mb-2", "get_messages", %{
                 "since_line" => b1["next_since_line"],
                 "limit" => 20
               })

      assert b2["has_more"] == false
      assert b2["next_since_line"] == 12
      second_page_nums = Enum.map(b2["lines"], & &1["line"])
      assert first_page_nums ++ second_page_nums == Enum.to_list(1..12)

      :gen_tcp.close(sock2)
    end

    test "get_context and open_location handle navigation, UTF-16 columns, and presented degradation",
         ctx do
      %{info: info} = start_mcp_generation!(ctx, backend: :tui)

      {sock, %{"type" => "hello_ok", "ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      # Jump to emoji.txt line 1, UTF-16 column 2 (after surrogate-pair emoji 😀 which takes 2 UTF-16 code units = 4 UTF-8 bytes)
      assert %{"ok" => true, "result" => open_res} =
               call_tool(sock, "open-1", "open_location", %{
                 "path" => "emoji.txt",
                 "line" => 1,
                 "column" => 2
               })

      assert open_res["status"] == "applied"
      assert open_res["line"] == 1
      assert open_res["column"] == 2
      assert open_res["byte_column"] == 4

      # Inspect context via get_context
      assert %{"ok" => true, "result" => ctx_res} = call_tool(sock, "ctx-1", "get_context", %{})
      assert ctx_res["active_file"]["path"] =~ "emoji.txt"
      assert ctx_res["cursor"]["line"] == 1
      assert ctx_res["cursor"]["column"] == 2
      assert ctx_res["cursor"]["byte_column"] == 4
      assert ctx_res["capabilities"]["platform"] == "tui"
      assert ctx_res["capabilities"]["supports_presented_wait"] == false
      assert is_map(ctx_res["inspection"])

      # On TUI (no native presentation ack): wait_for: "presented" degrades cleanly to status: "unsupported"
      assert %{"ok" => true, "result" => unsup_res} =
               call_tool(sock, "open-2", "open_location", %{
                 "path" => "hello.ex",
                 "line" => 2,
                 "column" => 2,
                 "wait_for" => "presented"
               })

      assert unsup_res["status"] == "unsupported"

      # require_presented: true returns unsupported_capability
      assert %{"ok" => false, "code" => "unsupported_capability"} =
               call_tool(sock, "open-3", "open_location", %{
                 "path" => "hello.ex",
                 "line" => 1,
                 "require_presented" => true
               })

      :gen_tcp.close(sock)
    end

    test "open_location waits for NativePresentationObservation on macOS GUI backend", ctx do
      %{editor: editor, info: info} = start_mcp_generation!(ctx, backend: :gui)

      {sock, %{"type" => "hello_ok", "ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      # Dispatch async open_location with wait_for: "presented"
      send_frame(sock, %{
        "version" => 1,
        "id" => "mac-pres",
        "type" => "tool_call",
        "tool" => "open_location",
        "arguments" => %{
          "path" => "hello.ex",
          "line" => 2,
          "column" => 2,
          "wait_for" => "presented",
          "require_presented" => true,
          "timeout_ms" => 2_000
        }
      })

      # Wait until editor has registered the presentation waiter, then simulate native observation
      [{_ref, _pid, token, window_id, revision} | _] =
        HandledObserver.await(editor, fn state ->
          case state.frontend.presentation_waiters do
            [_ | _] = waiters -> waiters
            [] -> nil
          end
        end)

      send(
        editor,
        {:minga_input,
         {:native_presentation_observation,
          %NativePresentationObservation{
            target_token: token,
            application_revision: revision,
            generation: 1,
            frame_seq: 42,
            window_id: window_id,
            focus_ready: true
          }}}
      )

      assert %{"ok" => true, "id" => "mac-pres", "result" => pres_res} = recv_frame(sock)
      assert pres_res["status"] == "presented"
      assert pres_res["presentation"]["frame_sequence"] == 42
      assert pres_res["presentation"]["native_focus"] == true

      :gen_tcp.close(sock)
    end
  end

  describe "sun_path length guard, headless_mcp supervision, config-driven activation, and --minimal" do
    test "long runtime_dir (> 90 bytes) keeps descriptor in runtime_dir and socket <= 103 bytes",
         ctx do
      long_runtime_dir =
        Path.join(ctx.base, String.duplicate("very_long_dev_profile_segment_", 4))

      assert byte_size(long_runtime_dir) > 90

      %{info: info} =
        start_mcp_generation!(ctx, runtime_dir: long_runtime_dir)

      assert info.status == :active
      assert String.starts_with?(info.descriptor_path, long_runtime_dir)
      assert byte_size(info.socket_path) <= 103
      assert File.exists?(info.descriptor_path)
      assert File.exists?(info.socket_path)
      assert (File.stat!(info.socket_path).mode &&& 0o777) == 0o600
      assert (File.stat!(Path.dirname(info.socket_path)).mode &&& 0o777) == 0o700

      descriptor = info.descriptor_path |> File.read!() |> JSON.decode!()
      assert descriptor["socket"] == info.socket_path

      {sock, %{"type" => "hello_ok", "ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      send_frame(sock, %{"version" => 1, "id" => "long-ping", "type" => "ping"})
      assert %{"type" => "pong", "id" => "long-ping", "ok" => true} = recv_frame(sock)
      :gen_tcp.close(sock)
      File.rm(info.socket_path)
    end

    test "Runtime.Supervisor :headless_mcp respects config :mcp_server, disables rendering, and obeys minimal",
         ctx do
      # 1. Default (:off) in config starts no editor/MCP children under :headless_mcp
      opts_off =
        start_supervised!(
          Supervisor.child_spec(
            {Options, name: :"mcp_opts_off_#{System.unique_integer([:positive])}"},
            id: :mcp_opts_off
          )
        )

      rt_off =
        start_supervised!(
          Supervisor.child_spec(
            {RuntimeSupervisor,
             name: nil, mode: :headless_mcp, mcp_server: :from_config, options_server: opts_off},
            id: :mcp_rt_off
          )
        )

      assert Supervisor.which_children(rt_off) == []

      # 2. Config set :mcp_server, :read_only starts headless editor (no Frontend.Manager) + MCP.Server
      opts_on =
        start_supervised!(
          Supervisor.child_spec(
            {Options, name: :"mcp_opts_on_#{System.unique_integer([:positive])}"},
            id: :mcp_opts_on
          )
        )

      assert {:ok, :read_only} = Options.set(opts_on, :mcp_server, :read_only)

      rt_on =
        start_supervised!(
          Supervisor.child_spec(
            {RuntimeSupervisor,
             name: nil,
             editor_supervisor_name: nil,
             generation_name: nil,
             mode: :headless_mcp,
             options_server: opts_on,
             project_root: ctx.workspace,
             mcp_server: [mode: :from_config, runtime_dir: ctx.runtime_dir]},
            id: :mcp_rt_on
          )
        )

      editor_sup = child_pid!(rt_on, MingaEditor.Supervisor)
      generation = child_pid!(editor_sup, MingaEditor.GenerationSupervisor)
      {:ok, editor} = GenerationSupervisor.editor_owner(generation)
      mcp_sup = child_pid!(generation, MingaEditor.MCP.Supervisor)
      mcp_server = child_pid!(mcp_sup, MingaEditor.MCP.Server)
      info = Server.info(mcp_server)

      assert info.status == :active
      assert info.identity.mode == :read_only
      assert Call.state(editor).frontend.rendering == :disabled
      assert Call.state(editor).frontend.port_manager == nil

      # Verify open_location (triggers Renderer.render_or_async) does NOT crash with :noproc
      {sock, %{"type" => "hello_ok", "ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      assert %{"ok" => true, "result" => %{"status" => "applied"}} =
               call_tool(sock, "hl-open", "open_location", %{"path" => "hello.ex", "line" => 2})

      :gen_tcp.close(sock)

      # 3. minimal: true forces MCP off even when config :mcp_server is :read_only
      rt_min =
        start_supervised!(
          Supervisor.child_spec(
            {RuntimeSupervisor,
             name: nil,
             mode: :headless_mcp,
             minimal: true,
             options_server: opts_on,
             mcp_server: [mode: :from_config, runtime_dir: ctx.runtime_dir]},
            id: :mcp_rt_min
          )
        )

      assert Supervisor.which_children(rt_min) == []

      gen_min =
        start_supervised!(
          Supervisor.child_spec(
            {GenerationSupervisor,
             name: nil,
             task_supervisor_name: {:global, {__MODULE__, make_ref(), :tasks}},
             scheduler_name: {:global, {__MODULE__, make_ref(), :scheduler}},
             minimal: true,
             options_server: opts_on,
             mcp_server: :from_config,
             editor:
               {MingaEditor,
                [
                  name: {:global, {__MODULE__, make_ref(), :editor}},
                  backend: :headless,
                  redirect_console: false,
                  rendering: :disabled,
                  port_manager: nil,
                  events_registry: ctx.events_registry,
                  suppress_tool_prompts: true
                ]}},
            id: :mcp_gen_min
          )
        )

      refute List.keyfind(Supervisor.which_children(gen_min), MingaEditor.MCP.Supervisor, 0)
    end
  end

  describe "read_screen and run_command over the socket" do
    test "read_screen reads the chrome; run_command is refused until :mcp_commands is on", ctx do
      %{info: info} = start_mcp_generation!(ctx, mode: :read_only)

      {sock, %{"ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      assert %{"ok" => true, "result" => screen} = call_tool(sock, 1, "read_screen", %{})

      assert %{"status_line" => %{"left" => [_ | _]}, "popups" => _, "notifications" => _} =
               screen

      # In :read_only mode without :mcp_commands, no message body crosses the socket.
      assert Enum.all?(screen["notifications"], &is_nil(&1["body"]))
      assert screen["agent"] == nil or screen["agent"]["composer"]["text"] == nil
      assert screen["agent"] == nil or screen["agent"]["transcript"] == []

      assert %{"ok" => false, "code" => "commands_disabled"} =
               call_tool(sock, 2, "run_command", %{"command" => "agent_toggle"})

      assert %{"ok" => false, "code" => "unknown_command"} =
               call_tool(sock, 3, "run_command", %{"command" => "execute_ex_command"})

      assert %{"ok" => false, "code" => "invalid_arguments"} =
               call_tool(sock, 4, "run_command", %{"command" => "agent_send", "keys" => "ihi"})

      assert %{"ok" => false, "code" => "invalid_arguments"} =
               call_tool(sock, 5, "read_screen", %{"transcript_limit" => 41})

      :gen_tcp.close(sock)
    end
  end

  describe "discover_operations and invoke_operation (#6674)" do
    test "discovers context, targets, bounded pages, and live changes on one connection while keeping tool schema stable",
         ctx do
      reg_name = :"mcp_disc_reg_#{System.unique_integer([:positive])}"
      start_supervised!({CommandRegistry, name: reg_name})

      # Private unapproved command & foreign-project command must NEVER be enumerated
      assert :ok =
               CommandRegistry.register_command(
                 reg_name,
                 {:extension, :vault},
                 %Command{
                   name: :secret_export,
                   description: "Export private key sk-live-99999",
                   execute: fn state -> state end,
                   agent_help: false
                 },
                 :user
               )

      assert :ok =
               CommandRegistry.register_command(
                 reg_name,
                 {:extension, :other_ext},
                 %Command{
                   name: :other_project_cmd,
                   description: "Other project action",
                   execute: fn state -> state end,
                   agent_help: true
                 },
                 {:project, ctx.outside}
               )

      %{editor: editor, info: info} =
        start_mcp_generation!(ctx, mode: :read_only, backend: :tui, command_registry: reg_name)

      {sock, %{"type" => "hello_ok", "ok" => true, "tools" => initial_tools}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      # 1. Discovery with no agent session: bounded pagination across pages
      assert %{"ok" => true, "result" => page1} =
               call_tool(sock, "p1", "discover_operations", %{"limit" => 5})

      assert page1["instance"]["core_instance_id"] == info.identity.core_instance_id
      assert page1["instance"]["mode"] == "read_only"
      assert is_binary(page1["workspace"]["root"])
      assert is_list(page1["surfaces"])
      assert is_list(page1["targets"])
      assert page1["page"]["returned"] == 5
      assert page1["page"]["truncated"] == true
      assert is_binary(page1["page"]["next_cursor"])

      # Private content and other-project commands are never enumerated
      refute inspect(page1) =~ "sk-live-99999"
      refute inspect(page1) =~ "secret_export"
      refute inspect(page1) =~ "other_project_cmd"

      assert %{"ok" => true, "result" => page2} =
               call_tool(sock, "p2", "discover_operations", %{
                 "limit" => 5,
                 "cursor" => page1["page"]["next_cursor"]
               })

      assert page2["page"]["offset"] == 5
      p1_ids = MapSet.new(page1["operations"], & &1["id"])
      p2_ids = MapSet.new(page2["operations"], & &1["id"])
      assert MapSet.disjoint?(p1_ids, p2_ids)

      # 2. Register Open Notebook dynamically on the SAME connection
      notebook_cmd = %Command{
        name: :open_notebook,
        description: "Open Notebook",
        requires_buffer: true,
        agent_help: true,
        input_schema: %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "section" => %{"type" => "string", "minLength" => 1}
          }
        },
        execute: fn state, args ->
          {:ok, state, %{status_note: Map.get(args, "section", "all")}}
        end
      }

      assert :ok =
               CommandRegistry.register_command(
                 reg_name,
                 {:extension, :notebook},
                 notebook_cmd,
                 :user
               )

      # Old pagination cursor is now stale because registrations changed!
      assert %{"ok" => false, "code" => "stale_cursor"} =
               call_tool(sock, "p-stale", "discover_operations", %{
                 "limit" => 5,
                 "cursor" => page1["page"]["next_cursor"]
               })

      # Fresh discovery on the SAME connection sees Open Notebook immediately;
      # no active buffer yet -> unavailable_here (no_buffer)
      assert %{"ok" => true, "result" => nb_no_buf} =
               call_tool(sock, "nb-1", "discover_operations", %{
                 "purpose" => "extension",
                 "query" => "notebook"
               })

      assert [nb_op1] = nb_no_buf["operations"]
      assert nb_op1["id"] == "extension:notebook:open_notebook"
      assert nb_op1["origin"]["kind"] == "extension"
      assert nb_op1["origin"]["source"] == "extension:notebook"
      assert is_binary(nb_op1["origin"]["registration_id"])
      assert nb_op1["availability"]["status"] == "unavailable_here"
      assert nb_op1["availability"]["reason_code"] == "no_buffer"

      # Stable tool schema: list_tools did NOT add a dedicated open_notebook tool!
      send_frame(sock, %{"version" => 1, "id" => "lt-stable", "type" => "list_tools"})
      assert %{"ok" => true, "tools" => ^initial_tools} = recv_frame(sock)

      # 3. Discover and invoke built-in open_location with typed inputs (no UI sequence!)
      assert %{"ok" => true, "result" => nav_disc} =
               call_tool(sock, "nav-1", "discover_operations", %{
                 "purpose" => "navigation",
                 "query" => "open_location"
               })

      assert [open_loc_op] = nav_disc["operations"]
      assert open_loc_op["availability"]["status"] == "available"

      # Unsupported capability check on TUI when require_presented: true
      assert %{"ok" => true, "result" => unsup_disc} =
               call_tool(sock, "nav-unsup", "discover_operations", %{
                 "purpose" => "navigation",
                 "query" => "open_location",
                 "require_presented" => true
               })

      assert [unsup_op] = unsup_disc["operations"]
      assert unsup_op["availability"]["status"] == "unsupported"
      assert unsup_op["availability"]["reason_code"] == "unsupported_capability"

      # Invoke open_location to open hello.ex line 2, col 2
      assert %{"ok" => true, "result" => open_receipt} =
               call_tool(sock, "inv-open", "invoke_operation", %{
                 "operation" => "builtin:open_location",
                 "offer" => open_loc_op["offer"],
                 "arguments" => %{"path" => "hello.ex", "line" => 2, "column" => 2}
               })

      assert open_receipt["status"] == "applied"
      assert open_receipt["applied"] == true
      assert open_receipt["affected"]["kind"] == "document"
      assert open_receipt["affected"]["line"] == 2
      assert open_receipt["affected"]["column"] == 2
      assert open_receipt["read_back"]["tool"] == "get_context"

      # Whole-number JSON decimals normalize to integers; fractional decimals are refused
      assert %{"ok" => true, "result" => float_open_receipt} =
               call_tool(sock, "inv-open-float", "invoke_operation", %{
                 "operation" => "builtin:open_location",
                 "offer" => open_loc_op["offer"],
                 "arguments" => %{"path" => "hello.ex", "line" => 2.0, "column" => 2.0}
               })

      assert float_open_receipt["status"] == "applied"
      assert float_open_receipt["applied"] == true
      assert is_integer(float_open_receipt["affected"]["line"])
      assert float_open_receipt["affected"]["line"] == 2
      assert is_integer(float_open_receipt["affected"]["column"])
      assert float_open_receipt["affected"]["column"] == 2

      assert %{"ok" => true, "result" => frac_open_receipt} =
               call_tool(sock, "inv-open-frac", "invoke_operation", %{
                 "operation" => "builtin:open_location",
                 "offer" => open_loc_op["offer"],
                 "arguments" => %{"path" => "hello.ex", "line" => 2.5, "column" => 0}
               })

      assert frac_open_receipt["status"] == "refused"
      assert frac_open_receipt["applied"] == false
      assert frac_open_receipt["reason_code"] == "invalid_arguments"

      # 4. Now a buffer IS active -> Open Notebook moves to permission_required (installation granted no authority!)
      assert %{"ok" => true, "result" => nb_perm} =
               call_tool(sock, "nb-2", "discover_operations", %{"query" => "notebook"})

      assert [nb_op2] = nb_perm["operations"]
      assert nb_op2["availability"]["status"] == "permission_required"
      assert is_binary(nb_op2["availability"]["grant_hint"])
      assert nb_perm["focused_pane"]["document"]["relative_path"] == "hello.ex"

      # Invoking before grant is refused and audit logs stay free of private bodies and bearer tokens
      refusal_log =
        capture_log(fn ->
          assert %{"ok" => true, "result" => nb_refused} =
                   call_tool(sock, "inv-nb-refused", "invoke_operation", %{
                     "operation" => "extension:notebook:open_notebook",
                     "offer" => nb_op2["offer"],
                     "arguments" => %{"section" => "SecretSectionBody"}
                   })

          assert nb_refused["status"] == "refused"
          assert nb_refused["applied"] == false
          assert nb_refused["reason_code"] == "permission_required"
          refute inspect(nb_refused) =~ info.identity.token
          refute inspect(nb_refused) =~ "SecretSectionBody"
        end)

      assert refusal_log =~
               "MCP operation refused: extension:notebook:open_notebook [editor] (permission_required)"

      refute refusal_log =~ info.identity.token
      refute refusal_log =~ "SecretSectionBody"
      refute refusal_log =~ "def world, do: :ok"

      # 5. Grant exact registration -> becomes available and executes with typed inputs
      assert {:ok, _grant} =
               MingaEditor.authorize_mcp_operation(editor, "extension:notebook:open_notebook")

      assert %{"ok" => true, "result" => nb_ready} =
               call_tool(sock, "nb-3", "discover_operations", %{"query" => "notebook"})

      assert [nb_op3] = nb_ready["operations"]
      assert nb_op3["availability"]["status"] == "available"

      # Invalid typed input is refused
      assert %{"ok" => true, "result" => bad_args} =
               call_tool(sock, "inv-nb-bad", "invoke_operation", %{
                 "operation" => "extension:notebook:open_notebook",
                 "offer" => nb_op3["offer"],
                 "arguments" => %{"section" => 123}
               })

      assert bad_args["status"] == "refused"
      assert bad_args["reason_code"] == "invalid_arguments"

      # Valid typed input applies cleanly and receipt stays free of private buffer bodies and bearer tokens
      assert %{"ok" => true, "result" => nb_applied} =
               call_tool(sock, "inv-nb-ok", "invoke_operation", %{
                 "operation" => "extension:notebook:open_notebook",
                 "offer" => nb_op3["offer"],
                 "arguments" => %{"section" => "Decisions"}
               })

      assert nb_applied["status"] == "applied"
      assert nb_applied["applied"] == true
      assert nb_applied["affected"]["registration_id"] == nb_op3["origin"]["registration_id"]
      assert nb_applied["affected"]["status_note"] == "Decisions"
      refute inspect(nb_applied) =~ info.identity.token
      refute inspect(nb_applied) =~ "def world, do: :ok"

      # 6. Waiting for a person (quit confirmation prompt) switches availability to waiting_for_person
      Call.replace_state(editor, fn state ->
        quit = MingaEditor.State.QuitPrompt.at_stake(:editor, 1, [])
        %{state | session: MingaEditor.State.Session.request_quit(state.session, quit)}
      end)

      assert %{"ok" => true, "result" => nb_wait} =
               call_tool(sock, "nb-wait", "discover_operations", %{"query" => "notebook"})

      assert [nb_wait_op] = nb_wait["operations"]
      assert nb_wait["focus"]["waiting_for_person"] == true
      assert nb_wait_op["availability"]["status"] == "waiting_for_person"

      assert %{"ok" => true, "result" => wait_refused} =
               call_tool(sock, "inv-wait", "invoke_operation", %{
                 "operation" => "extension:notebook:open_notebook",
                 "offer" => nb_op3["offer"],
                 "arguments" => %{"section" => "Decisions"}
               })

      assert wait_refused["status"] == "refused"
      assert wait_refused["reason_code"] == "waiting_for_person"

      # Dismiss quit prompt
      Call.replace_state(editor, fn state ->
        %{state | session: MingaEditor.State.Session.clear_quit_request(state.session)}
      end)

      # 7. Switching to another document invalidates the old offer (no silent redirect!)
      assert %{"ok" => true, "result" => _} =
               call_tool(sock, "open-emoji", "open_location", %{
                 "path" => "emoji.txt",
                 "line" => 1
               })

      assert %{"ok" => true, "result" => stale_doc} =
               call_tool(sock, "inv-stale-doc", "invoke_operation", %{
                 "operation" => "extension:notebook:open_notebook",
                 "offer" => nb_op3["offer"],
                 "arguments" => %{"section" => "Decisions"}
               })

      assert stale_doc["status"] == "stale"
      assert stale_doc["applied"] == false
      assert stale_doc["reason_code"] == "target_changed"

      # 8. Re-discover on emoji.txt, then replace registration -> old offer rejected & replacement inherits NO grant
      assert %{"ok" => true, "result" => nb_emoji} =
               call_tool(sock, "nb-emoji", "discover_operations", %{"query" => "notebook"})

      assert [nb_emoji_op] = nb_emoji["operations"]
      assert nb_emoji_op["availability"]["status"] == "available"

      assert :ok =
               CommandRegistry.register_command(
                 reg_name,
                 {:extension, :notebook},
                 notebook_cmd,
                 :user
               )

      assert %{"ok" => true, "result" => stale_reg} =
               call_tool(sock, "inv-stale-reg", "invoke_operation", %{
                 "operation" => "extension:notebook:open_notebook",
                 "offer" => nb_emoji_op["offer"]
               })

      assert stale_reg["status"] == "stale"
      assert stale_reg["reason_code"] == "registration_replaced"

      assert %{"ok" => true, "result" => nb_after_replace} =
               call_tool(sock, "nb-after-replace", "discover_operations", %{"query" => "notebook"})

      assert [replaced_op] = nb_after_replace["operations"]
      assert replaced_op["origin"]["registration_id"] != nb_emoji_op["origin"]["registration_id"]
      assert replaced_op["availability"]["status"] == "permission_required"

      # 9. Re-grant then revoke -> old offer refused
      assert {:ok, _} =
               MingaEditor.authorize_mcp_operation(editor, "extension:notebook:open_notebook")

      assert %{"ok" => true, "result" => nb_regranted} =
               call_tool(sock, "nb-regranted", "discover_operations", %{"query" => "notebook"})

      assert [regranted_op] = nb_regranted["operations"]
      assert regranted_op["availability"]["status"] == "available"

      assert :ok = MingaEditor.revoke_mcp_operation(editor, "extension:notebook:open_notebook")

      assert %{"ok" => true, "result" => revoked_res} =
               call_tool(sock, "inv-revoked", "invoke_operation", %{
                 "operation" => "extension:notebook:open_notebook",
                 "offer" => regranted_op["offer"]
               })

      assert revoked_res["status"] == "refused"
      assert revoked_res["reason_code"] == "permission_required"

      # 10. Remove extension -> disappears from discovery and old offer is stale
      assert :ok = CommandRegistry.unregister_source(reg_name, {:extension, :notebook})

      assert %{"ok" => true, "result" => nb_removed} =
               call_tool(sock, "nb-removed", "discover_operations", %{"query" => "notebook"})

      assert nb_removed["operations"] == []

      assert %{"ok" => true, "result" => removed_res} =
               call_tool(sock, "inv-removed", "invoke_operation", %{
                 "operation" => "extension:notebook:open_notebook",
                 "offer" => regranted_op["offer"]
               })

      assert removed_res["status"] == "stale"
      assert removed_res["reason_code"] == "operation_removed"

      :gen_tcp.close(sock)
    end

    test "two editors with duplicate operation names isolate offers and grants", ctx do
      reg_a = :"mcp_dup_a_#{System.unique_integer([:positive])}"
      reg_b = :"mcp_dup_b_#{System.unique_integer([:positive])}"
      start_supervised!(Supervisor.child_spec({CommandRegistry, name: reg_a}, id: :dup_reg_a))
      start_supervised!(Supervisor.child_spec({CommandRegistry, name: reg_b}, id: :dup_reg_b))

      test_pid = self()

      for {reg, tag} <- [{reg_a, :editor_a}, {reg_b, :editor_b}] do
        cmd = %Command{
          name: :open_notebook,
          description: "Open Notebook",
          agent_help: true,
          execute: fn state ->
            send(test_pid, {:ran_notebook, tag})
            state
          end
        }

        assert :ok = CommandRegistry.register_command(reg, {:extension, :notebook}, cmd, :user)
      end

      %{editor: editor_a, info: info_a} = start_mcp_generation!(ctx, command_registry: reg_a)
      %{info: info_b} = start_mcp_generation!(ctx, command_registry: reg_b)

      # Authorize ONLY on Editor A
      assert {:ok, _} =
               MingaEditor.authorize_mcp_operation(editor_a, "extension:notebook:open_notebook")

      {sock_a, %{"ok" => true}} =
        connect_and_hello(
          info_a.socket_path,
          info_a.identity.core_instance_id,
          info_a.identity.token
        )

      {sock_b, %{"ok" => true}} =
        connect_and_hello(
          info_b.socket_path,
          info_b.identity.core_instance_id,
          info_b.identity.token
        )

      assert %{"ok" => true, "result" => %{"operations" => [op_a]}} =
               call_tool(sock_a, "da", "discover_operations", %{"query" => "notebook"})

      assert %{"ok" => true, "result" => %{"operations" => [op_b]}} =
               call_tool(sock_b, "db", "discover_operations", %{"query" => "notebook"})

      assert op_a["availability"]["status"] == "available"
      assert op_b["availability"]["status"] == "permission_required"
      assert op_a["origin"]["registration_id"] != op_b["origin"]["registration_id"]

      # Replaying Editor A's offer against Editor B fails with instance_mismatch!
      assert %{"ok" => true, "result" => cross_res} =
               call_tool(sock_b, "cross", "invoke_operation", %{
                 "operation" => "extension:notebook:open_notebook",
                 "offer" => op_a["offer"]
               })

      assert cross_res["status"] == "stale"
      assert cross_res["reason_code"] == "instance_mismatch"
      refute_receive {:ran_notebook, :editor_b}

      # Invoking Editor A's offer on Editor A succeeds!
      assert %{"ok" => true, "result" => ok_a} =
               call_tool(sock_a, "ok-a", "invoke_operation", %{
                 "operation" => "extension:notebook:open_notebook",
                 "offer" => op_a["offer"]
               })

      assert ok_a["status"] == "applied"
      assert_receive {:ran_notebook, :editor_a}
      refute_receive {:ran_notebook, :editor_b}

      :gen_tcp.close(sock_a)
      :gen_tcp.close(sock_b)
    end

    test "invoke_operation correlates presentation on GUI backend and reports honest timeout when unconfirmed",
         ctx do
      %{editor: editor, info: info} = start_mcp_generation!(ctx, backend: :gui)

      {sock, %{"ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      assert %{"ok" => true, "result" => %{"operations" => [open_op]}} =
               call_tool(sock, "d-open", "discover_operations", %{
                 "purpose" => "navigation",
                 "query" => "open_location",
                 "require_presented" => true
               })

      assert open_op["availability"]["status"] == "available"

      # 1. Confirmed presentation
      send_frame(sock, %{
        "version" => 1,
        "id" => "op-pres",
        "type" => "tool_call",
        "tool" => "invoke_operation",
        "arguments" => %{
          "operation" => "builtin:open_location",
          "offer" => open_op["offer"],
          "arguments" => %{"path" => "hello.ex", "line" => 2, "column" => 2},
          "wait_for" => "presented",
          "require_presented" => true,
          "timeout_ms" => 2_000
        }
      })

      [{_ref, _pid, token, window_id, revision} | _] =
        HandledObserver.await(editor, fn state ->
          case state.frontend.presentation_waiters do
            [_ | _] = waiters -> waiters
            [] -> nil
          end
        end)

      send(
        editor,
        {:minga_input,
         {:native_presentation_observation,
          %NativePresentationObservation{
            target_token: token,
            application_revision: revision,
            generation: 1,
            frame_seq: 99,
            window_id: window_id,
            focus_ready: true
          }}}
      )

      assert %{"ok" => true, "id" => "op-pres", "result" => pres_res} = recv_frame(sock)
      assert pres_res["status"] == "presented"
      assert pres_res["applied"] == true
      assert pres_res["presented"] == true
      assert pres_res["presentation"]["status"] == "presented"
      assert pres_res["presentation"]["expected_intent_revision"] == revision
      assert pres_res["presentation"]["observation"]["frame_sequence"] == 99

      # 2. Honest timeout when frontend never confirms presentation
      assert %{"ok" => true, "result" => timeout_res} =
               call_tool(sock, "op-timeout", "invoke_operation", %{
                 "operation" => "builtin:open_location",
                 "offer" => open_op["offer"],
                 "arguments" => %{"path" => "emoji.txt", "line" => 1, "column" => 0},
                 "wait_for" => "presented",
                 "require_presented" => true,
                 "timeout_ms" => 60
               })

      assert timeout_res["status"] == "timeout"
      assert timeout_res["applied"] == true
      assert timeout_res["presented"] == false
      assert timeout_res["reason_code"] == "presentation_timeout"
      assert timeout_res["presentation"]["status"] == "timeout"

      # 3. Bound tab/pane offers refuse mismatched arguments instead of redirecting
      assert %{"ok" => true, "result" => %{"operations" => [pane_op]}} =
               call_tool(sock, "d-pane", "discover_operations", %{
                 "purpose" => "navigation",
                 "query" => "focus_pane"
               })

      assert pane_op["availability"]["status"] == "available"

      assert %{"ok" => true, "result" => mismatch_res} =
               call_tool(sock, "op-mismatch", "invoke_operation", %{
                 "operation" => "builtin:focus_pane",
                 "offer" => pane_op["offer"],
                 "arguments" => %{"pane_id" => 999}
               })

      assert mismatch_res["status"] == "refused"
      assert mismatch_res["applied"] == false
      assert mismatch_res["reason_code"] == "target_mismatch"

      :gen_tcp.close(sock)
    end

    test "revalidation fails closed on empty-target offers, conversation switches, and exact target queries",
         ctx do
      reg_name = :"mcp_closed_reg_#{System.unique_integer([:positive])}"
      start_supervised!({CommandRegistry, name: reg_name})
      test_pid = self()

      nb_cmd = %Command{
        name: :open_notebook,
        description: "Open Notebook",
        requires_buffer: true,
        agent_help: true,
        execute: fn state ->
          send(test_pid, :nb_should_not_redirect)
          state
        end
      }

      pane_cmd = %Command{
        name: :inspect_current_pane,
        description: "Inspect Current Pane",
        requires_buffer: false,
        agent_help: true,
        execute: fn state -> state end
      }

      assert :ok =
               CommandRegistry.register_command(reg_name, {:extension, :notebook}, nb_cmd, :user)

      assert :ok =
               CommandRegistry.register_command(
                 reg_name,
                 {:extension, :notebook},
                 pane_cmd,
                 :user
               )

      %{editor: editor, info: info} =
        start_mcp_generation!(ctx, mode: :read_only, backend: :tui, command_registry: reg_name)

      {sock, %{"ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      # 1. Capture pre-buffer offer (target_id: nil) and pre-picker offer (gen: nil)
      assert %{"ok" => true, "result" => %{"operations" => [nb_empty_op]}} =
               call_tool(sock, "d-empty-nb", "discover_operations", %{"query" => "open_notebook"})

      assert nb_empty_op["availability"]["status"] == "unavailable_here"
      assert nb_empty_op["target"]["target_id"] == nil

      assert %{"ok" => true, "result" => %{"operations" => [picker_empty_op]}} =
               call_tool(sock, "d-empty-pk", "discover_operations", %{"query" => "picker_close"})

      assert picker_empty_op["target"]["target_id"] == nil

      # Open a real file and authorize open_notebook; replaying pre-buffer offer must fail stale!
      assert %{"ok" => true, "result" => _} =
               call_tool(sock, "open-file", "open_location", %{
                 "path" => "hello.ex",
                 "line" => 1
               })

      assert {:ok, _} =
               MingaEditor.authorize_mcp_operation(editor, "extension:notebook:open_notebook")

      assert %{"ok" => true, "result" => stale_pre_buf} =
               call_tool(sock, "inv-pre-buf", "invoke_operation", %{
                 "operation" => "extension:notebook:open_notebook",
                 "offer" => nb_empty_op["offer"]
               })

      assert stale_pre_buf["status"] == "stale"
      assert stale_pre_buf["reason_code"] == "target_changed"
      refute_receive :nb_should_not_redirect

      # Authorize picker_close and open a picker; replaying pre-picker offer must fail stale!
      assert {:ok, _} = MingaEditor.authorize_mcp_operation(editor, "command:picker_close")

      Call.replace_state(editor, fn state ->
        MingaEditor.PickerUI.open(state, MingaEditor.UI.Picker.ThinkingLevelSource)
      end)

      assert %{"ok" => true, "result" => stale_pre_pk} =
               call_tool(sock, "inv-pre-pk", "invoke_operation", %{
                 "operation" => "command:picker_close",
                 "offer" => picker_empty_op["offer"]
               })

      assert stale_pre_pk["status"] == "stale"
      assert stale_pre_pk["reason_code"] == "target_changed"

      # 2. Fire-and-forget commands like agent_set_model stay out of verified discovery and grants;
      # verified conversation-bound commands cannot redirect when active conversation changes
      assert %{"ok" => true, "result" => %{"operations" => []}} =
               call_tool(sock, "d-no-model", "discover_operations", %{
                 "query" => "agent_set_model"
               })

      assert {:error, :operation_not_discoverable} =
               MingaEditor.authorize_mcp_operation(editor, "command:agent_set_model")

      Call.replace_state(editor, fn state ->
        %{state | last_conversation: "conv-alpha"}
      end)

      assert {:ok, _} = MingaEditor.authorize_mcp_operation(editor, "command:composer_clear")

      assert %{"ok" => true, "result" => %{"operations" => [clear_op]}} =
               call_tool(sock, "d-clear", "discover_operations", %{"query" => "composer_clear"})

      assert clear_op["target"]["target_id"] == "agent:conv-alpha"

      Call.replace_state(editor, fn state ->
        %{state | last_conversation: "conv-beta"}
      end)

      assert %{"ok" => true, "result" => stale_conv} =
               call_tool(sock, "inv-stale-conv", "invoke_operation", %{
                 "operation" => "command:composer_clear",
                 "offer" => clear_op["offer"]
               })

      assert stale_conv["status"] == "stale"
      assert stale_conv["reason_code"] == "target_changed"

      # 3. Missing tab/pane target queries report unavailable_here and never return wrong-target offers
      assert %{"ok" => true, "result" => %{"operations" => tab99_ops}} =
               call_tool(sock, "d-tab99", "discover_operations", %{"target" => "tab:99"})

      assert [tab99_op] = tab99_ops
      assert tab99_op["id"] == "builtin:select_tab"
      assert tab99_op["target"]["target_id"] == "tab:99"
      assert tab99_op["availability"]["status"] == "unavailable_here"
      assert tab99_op["availability"]["reason_code"] == "tab_not_found"

      assert %{"ok" => true, "result" => stale_tab99} =
               call_tool(sock, "inv-tab99", "invoke_operation", %{
                 "operation" => "builtin:select_tab",
                 "offer" => tab99_op["offer"]
               })

      assert stale_tab99["status"] == "stale"

      assert %{"ok" => true, "result" => %{"operations" => pane99_ops}} =
               call_tool(sock, "d-pane99", "discover_operations", %{"target" => "pane:1:99"})

      assert [pane99_op] = pane99_ops
      assert pane99_op["id"] == "builtin:focus_pane"
      assert pane99_op["target"]["target_id"] == "pane:1:99"
      assert pane99_op["availability"]["status"] == "unavailable_here"
      assert pane99_op["availability"]["reason_code"] == "pane_not_found"

      :gen_tcp.close(sock)
    end

    test "invoke_operation correlates GUI presentation for async CommandFindingsWorkflow operations",
         ctx do
      reg_name = :"mcp_async_pres_reg_#{System.unique_integer([:positive])}"
      start_supervised!({CommandRegistry, name: reg_name})

      findings_cmd = %Command{
        name: :notebook_async_findings,
        description: "Async Notebook Findings",
        requires_buffer: true,
        agent_help: true,
        execute: fn state ->
          {:config_input_command, state,
           fn input ->
             Minga.API.findings(input, "Notebook Findings", [
               %{line: 0, column: 0, message: "Verified finding"}
             ])
           end}
        end
      }

      assert :ok = CommandRegistry.register_command(reg_name, :config, findings_cmd, :user)

      %{editor: editor, info: info} =
        start_mcp_generation!(ctx, mode: :read_only, backend: :gui, command_registry: reg_name)

      {sock, %{"ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      assert %{"ok" => true, "result" => _} =
               call_tool(sock, "open-h", "open_location", %{"path" => "hello.ex", "line" => 1})

      assert {:ok, _} =
               MingaEditor.authorize_mcp_operation(editor, "config:notebook_async_findings")

      assert %{"ok" => true, "result" => %{"operations" => [op]}} =
               call_tool(sock, "d-async", "discover_operations", %{
                 "query" => "notebook_async_findings",
                 "require_presented" => true
               })

      assert op["availability"]["status"] == "available"

      # 1. Confirmed presentation after worker completes
      send_frame(sock, %{
        "version" => 1,
        "id" => "async-pres-ok",
        "type" => "tool_call",
        "tool" => "invoke_operation",
        "arguments" => %{
          "operation" => "config:notebook_async_findings",
          "offer" => op["offer"],
          "wait_for" => "presented",
          "require_presented" => true,
          "timeout_ms" => 2_000
        }
      })

      [{_ref, _pid, token, window_id, revision} | _] =
        HandledObserver.await(editor, fn state ->
          case state.frontend.presentation_waiters do
            [_ | _] = waiters -> waiters
            [] -> nil
          end
        end)

      send(
        editor,
        {:minga_input,
         {:native_presentation_observation,
          %NativePresentationObservation{
            target_token: token,
            application_revision: revision,
            generation: 1,
            frame_seq: 123,
            window_id: window_id,
            focus_ready: true
          }}}
      )

      assert %{"ok" => true, "id" => "async-pres-ok", "result" => pres_ok} = recv_frame(sock)
      assert pres_ok["status"] == "presented"
      assert pres_ok["applied"] == true
      assert pres_ok["presented"] == true
      assert pres_ok["affected"]["finding_count"] == 1
      assert pres_ok["presentation"]["observation"]["frame_sequence"] == 123

      # 2. Honest presentation timeout when frontend never confirms
      assert %{"ok" => true, "result" => pres_timeout} =
               call_tool(sock, "async-pres-to", "invoke_operation", %{
                 "operation" => "config:notebook_async_findings",
                 "offer" => op["offer"],
                 "wait_for" => "presented",
                 "require_presented" => true,
                 "timeout_ms" => 80
               })

      assert pres_timeout["status"] == "timeout"
      assert pres_timeout["applied"] == true
      assert pres_timeout["presented"] == false
      assert pres_timeout["reason_code"] == "presentation_timeout"

      :gen_tcp.close(sock)
    end

    test "enforces nested JSON Schema constraints on authored operations and rejects unsupported schemas",
         ctx do
      reg_name = :"mcp_nested_schema_reg_#{System.unique_integer([:positive])}"
      start_supervised!({CommandRegistry, name: reg_name})
      test_pid = self()

      nested_cmd = %Command{
        name: :open_notebook_view,
        description: "Open Notebook View",
        agent_help: true,
        input_schema: %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["view"],
          "properties" => %{
            "view" => %{
              "type" => "object",
              "additionalProperties" => false,
              "required" => ["mode"],
              "properties" => %{
                "mode" => %{"type" => "string", "enum" => ["preview", "source"]}
              }
            }
          }
        },
        execute: fn state, args ->
          send(test_pid, {:nested_ran, args})
          {:ok, state, %{status_note: get_in(args, ["view", "mode"])}}
        end
      }

      broken_schema_cmd = %Command{
        name: :broken_notebook_schema,
        description: "Broken Notebook Schema",
        agent_help: true,
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "view" => %{"type" => "unsupported_kind"}
          }
        },
        execute: fn state, _args -> state end
      }

      assert :ok =
               CommandRegistry.register_command(
                 reg_name,
                 {:extension, :notebook},
                 nested_cmd,
                 :user
               )

      assert :ok =
               CommandRegistry.register_command(
                 reg_name,
                 {:extension, :notebook},
                 broken_schema_cmd,
                 :user
               )

      %{editor: editor, info: info} =
        start_mcp_generation!(ctx, mode: :read_only, backend: :tui, command_registry: reg_name)

      assert {:ok, _} =
               MingaEditor.authorize_mcp_operation(
                 editor,
                 "extension:notebook:open_notebook_view"
               )

      assert {:ok, _} =
               MingaEditor.authorize_mcp_operation(
                 editor,
                 "extension:notebook:broken_notebook_schema"
               )

      {sock, %{"ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      assert %{"ok" => true, "result" => %{"operations" => [nested_op]}} =
               call_tool(sock, "d-nested", "discover_operations", %{
                 "query" => "open_notebook_view"
               })

      assert nested_op["availability"]["status"] == "available"

      # Nested required property missing -> refused before callback runs
      assert %{"ok" => true, "result" => empty_view_res} =
               call_tool(sock, "inv-empty-view", "invoke_operation", %{
                 "operation" => "extension:notebook:open_notebook_view",
                 "offer" => nested_op["offer"],
                 "arguments" => %{"view" => %{}}
               })

      assert empty_view_res["status"] == "refused"
      assert empty_view_res["applied"] == false
      assert empty_view_res["reason_code"] == "invalid_arguments"
      refute_receive {:nested_ran, _}

      # Nested extra property -> refused
      assert %{"ok" => true, "result" => extra_view_res} =
               call_tool(sock, "inv-extra-view", "invoke_operation", %{
                 "operation" => "extension:notebook:open_notebook_view",
                 "offer" => nested_op["offer"],
                 "arguments" => %{"view" => %{"mode" => "preview", "extra" => true}}
               })

      assert extra_view_res["status"] == "refused"
      assert extra_view_res["reason_code"] == "invalid_arguments"
      refute_receive {:nested_ran, _}

      # Valid nested object -> applied
      assert %{"ok" => true, "result" => ok_view_res} =
               call_tool(sock, "inv-ok-view", "invoke_operation", %{
                 "operation" => "extension:notebook:open_notebook_view",
                 "offer" => nested_op["offer"],
                 "arguments" => %{"view" => %{"mode" => "preview"}}
               })

      assert ok_view_res["status"] == "applied"
      assert ok_view_res["applied"] == true
      assert ok_view_res["affected"]["status_note"] == "preview"
      assert_receive {:nested_ran, %{"view" => %{"mode" => "preview"}}}

      # Authored command with unsupported schema is surfaced as unsupported and refused
      assert %{"ok" => true, "result" => %{"operations" => [broken_op]}} =
               call_tool(sock, "d-broken", "discover_operations", %{
                 "query" => "broken_notebook_schema"
               })

      assert broken_op["availability"]["status"] == "unsupported"
      assert broken_op["availability"]["reason_code"] == "invalid_input_schema"

      assert %{"ok" => true, "result" => broken_res} =
               call_tool(sock, "inv-broken", "invoke_operation", %{
                 "operation" => "extension:notebook:broken_notebook_schema",
                 "offer" => broken_op["offer"],
                 "arguments" => %{}
               })

      assert broken_res["status"] == "refused"
      assert broken_res["reason_code"] == "invalid_input_schema"

      :gen_tcp.close(sock)
    end

    test "a later presented frame confirms only its exact submitted revision and times out an earlier coalesced navigation on the same file",
         ctx do
      %{editor: editor, info: info} = start_mcp_generation!(ctx, backend: :gui)

      {sock1, %{"ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      {sock2, %{"ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      # 1. Two concurrent invoke_operation(builtin:open_location) requests on the same file
      assert %{"ok" => true, "result" => %{"operations" => [open_op]}} =
               call_tool(sock1, "d-open-conc", "discover_operations", %{
                 "purpose" => "navigation",
                 "query" => "open_location",
                 "require_presented" => true
               })

      send_frame(sock1, %{
        "version" => 1,
        "id" => "inv-line2",
        "type" => "tool_call",
        "tool" => "invoke_operation",
        "arguments" => %{
          "operation" => "builtin:open_location",
          "offer" => open_op["offer"],
          "arguments" => %{"path" => "hello.ex", "line" => 2, "column" => 0},
          "wait_for" => "presented",
          "require_presented" => true,
          "timeout_ms" => 2_000
        }
      })

      [{_r1, _p1, token1, win1, rev1}] =
        HandledObserver.await(editor, fn state ->
          case state.frontend.presentation_waiters do
            [_single] = waiters -> waiters
            _other -> nil
          end
        end)

      send_frame(sock2, %{
        "version" => 1,
        "id" => "inv-line1",
        "type" => "tool_call",
        "tool" => "invoke_operation",
        "arguments" => %{
          "operation" => "builtin:open_location",
          "offer" => open_op["offer"],
          "arguments" => %{"path" => "hello.ex", "line" => 1, "column" => 0},
          "wait_for" => "presented",
          "require_presented" => true,
          "timeout_ms" => 2_000
        }
      })

      [{_r2, _p2, token2, win2, rev2}, _older] =
        HandledObserver.await(editor, fn state ->
          case state.frontend.presentation_waiters do
            [_, _] = waiters -> waiters
            _other -> nil
          end
        end)

      assert token1 == token2
      assert win1 == win2
      assert rev2 > rev1

      # Supply native presentation observation ONLY for the later revision (rev2)
      send(
        editor,
        {:minga_input,
         {:native_presentation_observation,
          %NativePresentationObservation{
            target_token: token2,
            application_revision: rev2,
            generation: 1,
            frame_seq: 202,
            window_id: win2,
            focus_ready: true
          }}}
      )

      assert %{"ok" => true, "id" => "inv-line1", "result" => res2} = recv_frame(sock2)
      assert res2["status"] == "presented"
      assert res2["applied"] == true
      assert res2["presented"] == true
      assert res2["presentation"]["expected_intent_revision"] == rev2
      assert res2["presentation"]["observation"]["frame_sequence"] == 202

      assert %{"ok" => true, "id" => "inv-line2", "result" => res1} = recv_frame(sock1)
      assert res1["status"] == "timeout"
      assert res1["applied"] == true
      assert res1["presented"] == false
      assert res1["reason_code"] == "presentation_timeout"
      assert res1["presentation"]["expected_intent_revision"] == rev1

      # 2. Same guarantee for direct open_location tool calls on separate connections
      send_frame(sock1, %{
        "version" => 1,
        "id" => "direct-line2",
        "type" => "tool_call",
        "tool" => "open_location",
        "arguments" => %{
          "path" => "hello.ex",
          "line" => 2,
          "column" => 0,
          "wait_for" => "presented",
          "require_presented" => true,
          "timeout_ms" => 2_000
        }
      })

      [{_dr1, _dp1, dtoken1, dwin1, drev1}] =
        HandledObserver.await(editor, fn state ->
          case state.frontend.presentation_waiters do
            [_single] = waiters -> waiters
            _other -> nil
          end
        end)

      send_frame(sock2, %{
        "version" => 1,
        "id" => "direct-line1",
        "type" => "tool_call",
        "tool" => "open_location",
        "arguments" => %{
          "path" => "hello.ex",
          "line" => 1,
          "column" => 0,
          "wait_for" => "presented",
          "require_presented" => true,
          "timeout_ms" => 2_000
        }
      })

      [{_dr2, _dp2, dtoken2, dwin2, drev2}, _older2] =
        HandledObserver.await(editor, fn state ->
          case state.frontend.presentation_waiters do
            [_, _] = waiters -> waiters
            _other -> nil
          end
        end)

      assert dtoken1 == dtoken2
      assert dwin1 == dwin2
      assert drev2 > drev1

      send(
        editor,
        {:minga_input,
         {:native_presentation_observation,
          %NativePresentationObservation{
            target_token: dtoken2,
            application_revision: drev2,
            generation: 1,
            frame_seq: 203,
            window_id: dwin2,
            focus_ready: true
          }}}
      )

      assert %{"ok" => true, "id" => "direct-line1", "result" => dres2} = recv_frame(sock2)
      assert dres2["status"] == "presented"
      assert dres2["presentation"]["frame_sequence"] == 203

      assert %{"ok" => true, "id" => "direct-line2", "result" => dres1} = recv_frame(sock1)
      assert dres1["status"] == "timeout"

      :gen_tcp.close(sock1)
      :gen_tcp.close(sock2)
    end
  end

  describe "Tools.validate_arguments/2" do
    test "enforces schema constraints and closed-set errors without raw inspect terms" do
      assert :ok ==
               if(match?({:ok, _}, Tools.validate_arguments("get_context", %{})),
                 do: :ok,
                 else: :err
               )

      assert {:error, :unknown_tool} = Tools.validate_arguments("nope", %{})
      assert {:error, :invalid_arguments} = Tools.validate_arguments("read_buffer", %{})

      assert {:error, :invalid_arguments} =
               Tools.validate_arguments("read_buffer", %{"path" => "a.ex", "line_count" => 201})

      assert {:error, :invalid_arguments} =
               Tools.validate_arguments("open_location", %{"path" => "a.ex", "line" => 0})

      assert {:error, :invalid_arguments} =
               Tools.validate_arguments("open_location", %{
                 "path" => "a.ex",
                 "line" => 1,
                 "wait_for" => "bad"
               })

      assert Tools.error_code(:unknown_atom_that_does_not_exist) == "internal_error"
      refute Tools.error_message(:unknown_atom_that_does_not_exist) =~ "unknown_atom"
    end

    test "GenerationSupervisor.reconfigure_mcp_server/3 transitions mode without restarting editor_owner",
         ctx do
      %{generation: gen, editor: editor, mcp_sup: old_sup, info: old_info} =
        start_mcp_generation!(ctx, mode: :read_only)

      assert old_info.mode == :read_only

      assert :ok =
               GenerationSupervisor.reconfigure_mcp_server(gen, :sessions,
                 runtime_dir: ctx.runtime_dir,
                 diagnostics_server: ctx.diag_server,
                 messages_buffer: ctx.msg_buf
               )

      assert {:ok, ^editor} = GenerationSupervisor.editor_owner(gen)
      new_sup = child_pid!(gen, MingaEditor.MCP.Supervisor)
      assert new_sup != old_sup
      new_server = child_pid!(new_sup, MingaEditor.MCP.Server)
      new_info = Server.info(new_server)
      assert new_info.mode == :sessions
      assert new_info.identity.core_instance_id != old_info.identity.core_instance_id
      refute File.exists?(old_info.descriptor_path)

      assert :ok = GenerationSupervisor.reconfigure_mcp_server(gen, :off)
      assert {:ok, ^editor} = GenerationSupervisor.editor_owner(gen)
      assert List.keyfind(Supervisor.which_children(gen), MingaEditor.MCP.Supervisor, 0) == nil
      refute File.exists?(new_info.descriptor_path)
    end

    test "McpServerReconfigure applies the option's mode when it runs, not when it was requested",
         ctx do
      %{generation: gen, editor: editor, info: old_info} =
        start_mcp_generation!(ctx, mode: :read_only)

      registry = :"#{__MODULE__}.reconfigure.#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: registry})
      options = start_supervised!({Options, name: nil, events_registry: registry})
      server_opts = [runtime_dir: ctx.runtime_dir, diagnostics_server: ctx.diag_server]

      assert {:ok, :sessions} = Options.set(options, :mcp_server, :sessions)
      enable = McpServerReconfigure.request(gen, options, server_opts)
      assert {:ok, :sessions} = McpServerReconfigure.run(enable.effect)

      sessions_server = child_pid!(child_pid!(gen, MingaEditor.MCP.Supervisor), Server)

      assert %{mode: :sessions, descriptor_path: sessions_descriptor} =
               Server.info(sessions_server)

      refute File.exists?(old_info.descriptor_path)

      # A reload that keeps the setting leaves the live server, its socket and its token alone.
      %{identity: sessions_identity} = Server.info(sessions_server)
      keep = McpServerReconfigure.request(gen, options, server_opts)
      assert {:ok, :sessions} = McpServerReconfigure.run(keep.effect)
      assert child_pid!(child_pid!(gen, MingaEditor.MCP.Supervisor), Server) == sessions_server
      assert %{identity: ^sessions_identity} = Server.info(sessions_server)

      # A request made while the option said :sessions, run after it turned :off, stops the server.
      stale = McpServerReconfigure.request(gen, options, server_opts)
      assert {:ok, :off} = Options.set(options, :mcp_server, :off)
      assert {:ok, :off} = McpServerReconfigure.run(stale.effect)

      assert List.keyfind(Supervisor.which_children(gen), MingaEditor.MCP.Supervisor, 0) == nil
      refute File.exists?(sessions_descriptor)
      assert {:ok, ^editor} = GenerationSupervisor.editor_owner(gen)
    end

    test "a failed reconfiguration revokes the running server when the effective mode is :off",
         ctx do
      %{editor: editor, mcp_server: mcp_server, info: info} = start_mcp_generation!(ctx)
      %MingaEditor.State{} = editor_state = Call.state(editor)
      assert %{pid: ^mcp_server} = editor_state.session.mcp_server

      put_launch_flags(%{minimal: true})
      request = McpServerReconfigure.request(GenerationSupervisor, Options.default_server())
      outcome = %MingaEditor.Effect.Outcome{request: request, value: {:failed, :scheduler_down}}

      assert {next_state, ^outcome} = McpServerReconfigure.apply(editor_state, outcome)

      assert next_state.session.mcp_server == nil
      assert %{status: :stopped} = Server.info(mcp_server)
      refute File.exists?(info.descriptor_path)
    end
  end

  # Launch flags are VM-global, so the suite is not async; each test puts back what it found.
  @spec put_launch_flags(map()) :: :ok
  defp put_launch_flags(flags) do
    previous = Application.get_env(:minga, :cli_startup_flags)

    on_exit(fn -> restore_launch_flags(previous) end)
    restore_launch_flags(flags)
  end

  @spec restore_launch_flags(map() | nil) :: :ok
  # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
  defp restore_launch_flags(nil), do: Application.delete_env(:minga, :cli_startup_flags)
  # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
  defp restore_launch_flags(flags), do: Application.put_env(:minga, :cli_startup_flags, flags)

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
