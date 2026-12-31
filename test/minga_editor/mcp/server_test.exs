defmodule MingaEditor.MCP.ServerTest do
  use ExUnit.Case, async: false

  import Bitwise, only: [&&&: 2]

  alias Minga.Buffer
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
    editor_name = {:global, {__MODULE__, make_ref(), :editor}}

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
      editor:
        {MingaEditor,
         [
           name: editor_name,
           backend: backend,
           redirect_console: false,
           rendering: :disabled,
           port_manager: nil,
           events_registry: ctx.events_registry,
           suppress_tool_prompts: true,
           project_root: ctx.workspace
         ]}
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

      for id <- [
            "MingaEditor.Extension.Sidebar.register/2",
            "MingaEditor.Extension.Sidebar.publish_snapshot/3",
            "MingaEditor.Extension.EditorAPI.navigate_to/4"
          ] do
        assert %{"ok" => true, "result" => %{"status" => "entry", "text" => contract}} =
                 call_tool(sock, "help-exact", "minga_help", %{"query" => id})

        assert contract =~ id
        assert contract =~ "Sources: "
      end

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
