defmodule MingaEditor.MCP.ServerTest do
  use ExUnit.Case, async: true

  import Bitwise, only: [&&&: 2]

  alias Minga.Buffer
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias MingaEditor.Commands.MCP, as: MCPCommands
  alias MingaEditor.GenerationSupervisor
  alias MingaEditor.MCP.Connection
  alias MingaEditor.MCP.Server
  alias MingaEditor.MCP.Tools
  alias MingaEditor.NativeIPC.NativePresentationObservation
  alias MingaEditor.StatusBar.Data, as: StatusBarData
  alias MingaEditor.Shell.Traditional.Modeline

  @max_frame 131_072

  setup do
    base =
      Path.join(
        System.tmp_dir!(),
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

    %{
      base: base,
      workspace: workspace,
      outside: outside,
      runtime_dir: runtime_dir,
      diag_server: diag_server,
      msg_buf: msg_buf
    }
  end

  defp start_mcp_generation!(ctx, opts \\ []) do
    backend = Keyword.get(opts, :backend, :headless)
    mode = Keyword.get(opts, :mode, :read_only)
    editor_name = {:global, {__MODULE__, make_ref(), :editor}}

    sup_opts = [
      name: nil,
      task_supervisor_name: {:global, {__MODULE__, make_ref(), :tasks}},
      scheduler_name: {:global, {__MODULE__, make_ref(), :scheduler}},
      mcp_server: [
        mode: mode,
        runtime_dir: ctx.runtime_dir,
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
      5_000
    )
  end

  defp send_frame(sock, map) do
    :ok = :gen_tcp.send(sock, JSON.encode!(map))
  end

  defp recv_frame(sock) do
    {:ok, bin} = :gen_tcp.recv(sock, 0, 5_000)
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

      assert_receive {:DOWN, ^editor_ref, :process, ^old_editor, :killed}, 2_000
      assert_receive {:DOWN, ^mcp_ref, :process, ^old_mcp, _reason}, 2_000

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

    test ":mcp-stop immediately revokes socket, descriptor, active tasks, and status bar", ctx do
      %{editor: editor, mcp_server: mcp_server, info: info} = start_mcp_generation!(ctx)

      # Ensure editor received :mcp_server_started and status bar shows MCP
      _ = :sys.get_state(editor)
      %MingaEditor.State{} = editor_state = :sys.get_state(editor)
      assert %{pid: ^mcp_server, mode: :read_only} = editor_state.session.mcp_server

      status_data = StatusBarData.from_state(editor_state)
      assert status_data.common.mcp_mode == :read_only
      modeline_data = StatusBarData.to_modeline_data(status_data)
      assert modeline_data.mcp_mode == :read_only

      %{left: left_segments} =
        Modeline.gui_segments(modeline_data, editor_state.appearance.theme)

      assert Enum.any?(left_segments, fn seg -> seg.id == :mcp and seg.text =~ "MCP" end)

      # Open an active persistent connection before stopping
      {sock, %{"type" => "hello_ok", "ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      # Execute :mcp-stop command on editor state
      next_editor_state = MCPCommands.execute(editor_state, :mcp_stop)
      assert next_editor_state.session.mcp_server == nil
      next_status = StatusBarData.from_state(next_editor_state)
      assert next_status.common.mcp_mode == nil

      %{left: next_left} =
        Modeline.gui_segments(
          StatusBarData.to_modeline_data(next_status),
          next_editor_state.appearance.theme
        )

      refute Enum.any?(next_left, fn seg -> seg.id == :mcp end)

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
          case :gen_tcp.recv(sock, 0, 1_000) do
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
               "get_context",
               "read_buffer",
               "list_diagnostics",
               "get_messages",
               "open_location"
             ]

      send_frame(sock, %{"version" => 1, "id" => 1, "type" => "ping"})
      assert %{"type" => "pong", "id" => 1, "ok" => true} = recv_frame(sock)

      send_frame(sock, %{"version" => 1, "id" => 2, "type" => "list_tools"})

      assert %{"type" => "tools_list", "id" => 2, "ok" => true, "tools" => ^tools} =
               recv_frame(sock)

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
          5_000
        )

      oversized = String.duplicate("a", Connection.max_frame() + 64)
      :ok = :gen_tcp.send(big_sock, oversized)

      # Server closes or replies frame_too_large because {:packet_size, 131_072} rejects oversized packets
      case :gen_tcp.recv(big_sock, 0, 1_000) do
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

        # 4. list_diagnostics reads ETS lock-free off Editor mailbox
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

      assert Buffer.buffer_type(agent_buf) == :nofile

      {sock, %{"type" => "hello_ok", "ok" => true}} =
        connect_and_hello(info.socket_path, info.identity.core_instance_id, info.identity.token)

      assert %{"ok" => false, "code" => "buffer_denied"} =
               call_tool(sock, "rb-agent", "read_buffer", %{"path" => "*Agent*"})

      :gen_tcp.close(sock)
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
      wait_for_waiter(editor)
      state = :sys.get_state(editor)
      [{_ref, _pid, token, window_id, revision} | _] = state.frontend.presentation_waiters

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
  end

  defp wait_for_waiter(editor, attempts \\ 200)

  defp wait_for_waiter(_editor, 0),
    do: flunk("Timed out waiting for presentation waiter registration")

  defp wait_for_waiter(editor, attempts) do
    case :sys.get_state(editor).frontend.presentation_waiters do
      [_ | _] ->
        :ok

      [] ->
        receive do
        after
          5 -> wait_for_waiter(editor, attempts - 1)
        end
    end
  end
end
