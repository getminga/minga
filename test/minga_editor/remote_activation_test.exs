defmodule MingaEditor.RemoteActivationTest do
  use ExUnit.Case, async: true

  import Minga.Test.EditorCase,
    only: [start_editor: 2, send_keys_sync: 2, send_gui_action_sync: 2, wait_until: 3]

  alias Minga.Distribution.ConnectionManager
  alias Minga.Session.{BufferEntry, Pane, Snapshot}
  alias MingaEditor.Commands.RemoteHosts
  alias MingaEditor.Session.Capture
  alias MingaEditor.Shell.Traditional.HostsDrawerWorkflow

  @host %{name: "build", node: :"build@remote.example", cookie: :abcdefghijklmnopqrstuvwxyz123456}

  @tag :tmp_dir
  test "Retry after setup lists the newly registered host without connecting", %{tmp_dir: dir} do
    path = Path.join(dir, "servers.exs")
    manager = start_supervised!({ConnectionManager, name: nil, config_path: path})
    editor = start_editor("", connection_manager: manager, rendering: :disabled)
    send_keys_sync(editor, "<Space>ah")
    assert %{rows: [], error: nil} = wait_for_drawer(editor)

    assert :ok = Minga.Distribution.Config.upsert(path, @host)
    send_keys_sync(editor, "r")

    assert [%{name: "build", status: :disconnected, actions: [{"Connect", "connect_host"}]}] =
             wait_for_drawer(editor).rows
  end

  @tag :tmp_dir
  test "a malformed refresh keeps the last row and shows safe repair instructions until recovery",
       %{tmp_dir: dir} do
    path = Path.join(dir, "servers.exs")
    :ok = Minga.Distribution.Config.upsert(path, @host)
    manager = start_supervised!({ConnectionManager, name: nil, config_path: path})
    editor = start_editor("", connection_manager: manager, rendering: :disabled)
    send_keys_sync(editor, "<Space>ah")
    assert [%{name: "build"}] = wait_for_drawer(editor).rows

    File.write!(path, "[untrusted_registry_value()]")
    send_keys_sync(editor, "R")
    assert [%{name: "build", actions: []}] = wait_for_drawer(editor).rows
    assert %{body: message} = registry_error(editor)
    assert message =~ "Invalid servers.exs"
    assert message =~ "minga remote setup"
    refute message =~ "untrusted_registry_value"
    refute message =~ Atom.to_string(@host.cookie)

    File.write!(path, "[]")
    send_keys_sync(editor, "R")
    assert %{rows: [], error: nil} = wait_for_drawer(editor)
    refute registry_error(editor)
  end

  defp registry_error(ctx) do
    state = Minga.Test.Call.state(ctx.editor)

    state.feedback.notifications
    |> MingaEditor.UI.NotificationCenter.list()
    |> Enum.find(&(&1.title == "Cannot refresh remote hosts"))
  end

  for endpoint <- [nil, "previous@remote.example"] do
    @tag :tmp_dir
    test "#{inspect(endpoint)} is not consent to dial a reused alias", %{tmp_dir: dir} do
      caller = self()

      manager =
        start_supervised!(
          {ConnectionManager,
           name: nil,
           load_fun: fn ->
             send(caller, :read_registry)
             {:ok, [@host]}
           end,
           set_cookie_fun: fn _, _ -> true end,
           connect_fun: fn node ->
             send(caller, {:dial, node})
             false
           end}
        )

      path = Path.join(dir, "source.txt")
      File.write!(path, "source\n")

      pane = %Pane{
        session_id: "my-session",
        server_name: "build",
        endpoint: unquote(endpoint),
        last_seen_event_id: 45,
        launcher_pane: 0
      }

      opts = [project_root: dir, session_dir: Path.join(dir, "sessions")]

      snapshot = %Snapshot{
        version: Snapshot.current_version(),
        project_root: dir,
        active_pane: 1,
        active_file: path,
        buffers: [%BufferEntry{file: path}],
        layout: {:split, :vertical, {:pane, %Pane{file: path}}, {:pane, pane}, 0}
      }

      :ok = Minga.Session.save(snapshot, opts)

      editor =
        start_editor("", opts ++ [empty: true, connection_manager: manager, rendering: :disabled])

      state =
        wait_until(editor, &Map.has_key?(&1.conversations, "my-session"),
          message: "expected the saved pane"
        )

      assert RemoteHosts.disconnected(state)
      send_keys_sync(editor, "q")
      closed = Minga.Test.Call.state(editor.editor)

      assert is_nil(
               MingaEditor.State.Windows.find_conversation(closed.workspace.windows, "my-session")
             )

      send_keys_sync(editor, "<Space>av")
      reopened = Minga.Test.Call.state(editor.editor)
      assert MingaEditor.State.Conversations.focused_id(reopened) == "my-session"
      remote = RemoteHosts.disconnected(reopened)
      assert MingaEditor.Agent.WorkspaceStatus.focused_title(reopened) == "my-session · build"
      assert remote.endpoint == unquote(endpoint)
      assert remote.last_seen_event_id == 45
      refute_received :read_registry
      send_gui_action_sync(editor, {:surface_action, 196, remote.offer, "activate_remote", 0})
      first = wait_for_drawer(editor)
      assert_receive :read_registry
      assert [%{node: :"build@remote.example"}] = first.rows
      refute_received {:dial, _}
      [offered] = first.rows
      send_gui_action_sync(editor, {:surface_action, 8, first.offer, "visit", offered.id})
      assert HostsDrawerWorkflow.shown(Minga.Test.Call.state(editor.editor)).selected == "build"
      refute_received {:dial, _}
      send_keys_sync(editor, "q")
      send_keys_sync(editor, "c")
      %{offer: current_offer, rows: [row]} = wait_for_drawer(editor)
      refute current_offer == first.offer

      send_gui_action_sync(
        editor,
        {:surface_action, 8, first.offer, "connect_session", offered.id}
      )

      assert %{offer: ^current_offer} =
               HostsDrawerWorkflow.shown(Minga.Test.Call.state(editor.editor))

      refute_received {:dial, _}
      send_gui_action_sync(editor, {:surface_action, 8, current_offer, "connect_session", row.id})
      assert_receive {:dial, :"build@remote.example"}

      failed =
        wait_until(editor, &match?(%{activation: {:failed, _}}, RemoteHosts.disconnected(&1)),
          message: "expected a scoped error"
        )

      assert pane in Minga.Session.Layout.panes(Capture.snapshot(failed).layout)

      for action <- [:open_send, :open_remove] do
        pending = apply(MingaEditor.Commands.RemoteCredentials, action, [reopened])
        assert_receive {:remote_hosts, {:credentials, ^manager, _} = lookup, result}
        selected = RemoteHosts.receive_result(pending, lookup, result)

        assert {:picker,
                %{
                  picker_ui: %{
                    source: MingaEditor.UI.Picker.RemoteServerSource,
                    context: %{destinations: [%{node: :"build@remote.example"}]}
                  }
                }} = selected.shell_runtime.state.modal
      end

      checked = MingaEditor.State.Conversation.RemoteSession.activation(remote, :checking)

      current =
        MingaEditor.State.Conversations.update(
          reopened,
          "my-session",
          &MingaEditor.State.Conversation.set_remote_session(&1, checked)
        )

      watched = MingaEditor.Remote.Operation.watch_manager(current, manager)
      {^manager, ref} = watched.remote.manager_monitor

      replacement =
        start_supervised!(
          Supervisor.child_spec({ConnectionManager, name: nil, servers: [@host]},
            id: :replacement
          )
        )

      GenServer.stop(manager)
      next = MingaEditor.Remote.Operation.watch_manager(watched, replacement)
      assert %{activation: {:failed, _}} = RemoteHosts.disconnected(next)
      assert RemoteHosts.owner_down(next, manager, ref) == next
    end
  end

  defp wait_for_drawer(ctx) do
    wait_until(ctx, &match?(%{lookup: nil}, HostsDrawerWorkflow.shown(&1)),
      message: "expected the host list"
    )
    |> HostsDrawerWorkflow.shown()
  end
end
