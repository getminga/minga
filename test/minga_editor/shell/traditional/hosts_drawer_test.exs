defmodule MingaEditor.Shell.Traditional.HostsDrawerTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Distribution.ConnectionManager
  alias Minga.RenderModel.UI.StructuredList
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Protocol.GUI
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.HostsDrawer, as: HostsDrawerInput
  alias MingaEditor.Input.Router
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.GroupedDrawer
  alias MingaEditor.Shell.Traditional.HostsDrawer
  alias MingaEditor.Shell.Traditional.HostsDrawerWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.SnapshotDrawer
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.Shell.Traditional.ToolsDrawerWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback
  alias MingaEditor.UI.NotificationCenter

  defp sample_nodes do
    [
      {"studio", :"minga_server@100.64.0.24", :connected},
      {"devbox", :"minga_server@100.64.0.18", :connected},
      {"basement", :"minga_server@100.64.0.12", :upgrade_required}
    ]
  end

  defp sample_feedback, do: %Feedback{}

  defp blur(state),
    do: %{state | shell_runtime: MingaEditor.Shell.Runtime.blur_drawer(state.shell_runtime)}

  defp populated_feedback do
    sample_feedback()
    |> Feedback.report_remote_upgrade_required("basement", :version_mismatch)
    |> Feedback.report_remote_version("devbox", "0.4.2", "0.5.0", 1,
      remote_node: :"minga_server@100.64.0.18",
      install_kind: :package_manager,
      package_kind: :headless,
      package_manager: :dnf
    )
    |> Feedback.report_remote_version("studio", "0.5.0", "0.5.0", 2)
  end

  defp open_drawer(ctx, nodes \\ sample_nodes(), feedback \\ populated_feedback()) do
    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      state = %{state | feedback: feedback}
      HostsDrawerWorkflow.open(state, nodes: nodes, check_status?: false)
    end)

    editor_state(ctx)
  end

  test "groups hosts into Upgrade Required and Connected with semantic state marks and actions" do
    drawer = HostsDrawer.snapshot(1, sample_nodes(), populated_feedback())

    assert HostsDrawer.counts(drawer) == {3, 2, 1}
    assert Enum.map(drawer.rows, & &1.name) == ["basement", "devbox", "studio"]
    assert Enum.map(drawer.rows, & &1.id) == [2, 4, 6]

    [basement, devbox, studio] = drawer.rows
    assert basement.group == :upgrade_required
    assert basement.glyph == :failed
    assert basement.tone == :error
    assert basement.edge_mark?
    assert basement.actions == [{"Copy cmd", "copy_upgrade_cmd"}]
    assert basement.upgrade_command == "minga remote upgrade 'basement'"

    assert devbox.group == :upgrade_required
    assert devbox.glyph == :warning
    assert devbox.tone == :warning
    assert devbox.package_managed?

    assert devbox.actions == [
             {"Copy cmd", "copy_upgrade_cmd"},
             {"Messages", "open_messages"},
             {"Start Agent", "start_agent"}
           ]

    assert studio.group == :connected
    assert studio.glyph == :done
    assert studio.tone == :success
    refute studio.edge_mark?
    assert studio.actions == [{"Messages", "open_messages"}, {"Start Agent", "start_agent"}]

    list = StructuredListBuilder.build_hosts(drawer, true)
    assert list.surface_id == :snapshot_drawer
    assert Bitwise.band(list.flags, StructuredList.flag_contiguous_ids()) == 0
    assert list.title == "Remote Hosts"
    assert list.subtitle == "2 upgrade required · 1 connected"
    assert list.status == :error
    assert list.status_label == "2 upgrade required"

    assert Enum.map(list.controls, & &1.action_id) == ["focus_query", "refresh_hosts", "close"]
    assert Enum.map(list.rows, & &1.title) == ["basement", "devbox", "studio"]
    assert [basement, devbox, studio] = list.rows
    assert [%{key: "u", action_id: "copy_upgrade_cmd"}] = basement.actions
    assert [%{key: "u", action_id: "copy_upgrade_cmd"} | _] = devbox.actions
    refute Enum.any?(studio.actions, &(&1.key == "u"))
  end

  test "moving between live hosts advertises the selected grant's actual shortcut" do
    {_, a, b} = connected_hosts()

    for {status, key, label, summary} <- [
          {:disconnected, "c", "Connect", "Offline"},
          {:connecting, "p", "Cancel", "Connecting"},
          {:failed, "r", "Retry", "Failed · No response."},
          {:connected, "d", "Disconnect", "Online"}
        ] do
      destination = %{b | status: status, error: :timeout}
      drawer = HostsDrawer.snapshot(1, [a, destination], sample_feedback(), selected: b.name)
      list = StructuredListBuilder.build_hosts(drawer, true)
      assert [%{key: "j/k"}, %{key: ^key, label: ^label}] = list.hints
      row = Enum.find(list.rows, &(&1.id == list.selected_id))
      assert row.title == b.name
      assert row.subtitle == Atom.to_string(b.node)
      assert String.starts_with?(row.meta, summary)
      assert [%{key: ^key, label: ^label} | _] = row.actions
      blurred = StructuredListBuilder.build_hosts(drawer, false)
      assert blurred.hints == []
      assert Enum.all?(blurred.controls, &(&1.key == ""))
      assert blurred.rows == list.rows
      online = Enum.find(list.rows, &(&1.title == a.name))

      assert Enum.map(online.actions, &{&1.key, &1.label}) == [
               {"d", "Disconnect"},
               {"m", "Messages"},
               {"s", "Start Agent"}
             ]
    end
  end

  test "a row click selects without dialing, then Return connects, retries and cancels the selected host" do
    caller = self()

    manager =
      drawer_manager(fn node ->
        send(caller, {:dial, node, self()})

        receive do
          :fail -> false
        end
      end)

    ConnectionManager.lookup(:list, manager)
    assert_receive {:remote_hosts, :list, {:ok, [a, b]}}
    ctx = start_editor("source", connection_manager: manager)
    state = ctx |> open_drawer([a, b], sample_feedback()) |> blur()
    refute HostsDrawerWorkflow.focused?(state)
    {:surface_action, 8, offer, "connect_host", row_id} = displayed_action(state, "b", "Connect")
    selected = GuiActionHandler.dispatch(state, {:surface_action, 8, offer, "visit", row_id})
    assert HostsDrawerWorkflow.focused?(selected)
    assert HostsDrawerWorkflow.shown(selected).selected == "b"
    ConnectionManager.lookup(:after_click, manager)
    assert_receive {:remote_hosts, :after_click, {:ok, [^a, ^b]}}
    refute_received {:dial, _, _}

    {:handled, _} = HostsDrawerInput.handle_key(selected, 13, 0)
    assert_receive {:dial, :"b@drawer.test", dialer}
    assert_receive {:remote_hosts, :changed, {:ok, [^a, %{status: :connecting}]}}
    send(dialer, :fail)
    assert_receive {:remote_hosts, :changed, {:ok, [^a, %{status: :failed} = failed]}}
    retry = HostsDrawerWorkflow.receive_result(selected, :changed, {:ok, [a, failed]})
    {:handled, _} = HostsDrawerInput.handle_key(retry, 13, 0)
    assert_receive {:dial, :"b@drawer.test", replacement}
    assert_receive {:remote_hosts, :changed, {:ok, [^a, %{status: :connecting} = pending]}}
    cancel = HostsDrawerWorkflow.receive_result(retry, :changed, {:ok, [a, pending]})
    {:handled, _} = HostsDrawerInput.handle_key(cancel, 13, 0)
    assert_receive {:remote_hosts, :changed, {:ok, [^a, %{status: :disconnected}]}}
    send(replacement, :fail)
  end

  test "an unoffered native key cannot borrow the present selection or upgrade a healthy host" do
    {manager, a, b} = connected_hosts()
    ctx = start_editor("source", connection_manager: manager)
    state = open_drawer(ctx, [a, b], sample_feedback())
    frontend = state.frontend
    state = %{state | frontend: %{frontend | capabilities: Capabilities.for_backend(:native_gui)}}
    shown = HostsDrawerWorkflow.shown(state)
    selected = shown.selected

    assert {:handled, rejected_return} =
             MingaEditor.Input.SnapshotDrawer.handle_native_key(state, 13, 0, :unknown)

    assert NoticeWorkflow.message(rejected_return) =~ "not accepted"
    assert HostsDrawerWorkflow.shown(rejected_return).selected == selected

    assert {:handled, rejected_letter} =
             MingaEditor.Input.SnapshotDrawer.handle_native_key(state, ?b, 0, :unknown)

    assert NoticeWorkflow.message(rejected_letter) =~ "not accepted"

    assert {:handled, rejected_space} =
             MingaEditor.Input.SnapshotDrawer.handle_native_key(state, ?\s, 0, :unknown)

    assert NoticeWorkflow.message(rejected_space) =~ "not accepted"

    pending = Router.dispatch(state, ?g, 0, :unowned)
    assert MingaEditor.Input.key_sequence_pending?(pending)

    assert {:passthrough, ^pending} =
             MingaEditor.Input.SnapshotDrawer.handle_native_key(pending, ?\s, 0, :unknown)

    assert {:handled, rejected_colon} =
             MingaEditor.Input.SnapshotDrawer.handle_native_key(state, ?:, 0, :unknown)

    assert NoticeWorkflow.message(rejected_colon) =~ "not accepted"
    assert Minga.Editing.mode(rejected_colon) == :normal

    command_open = Router.dispatch(state, ?:, 0, :unowned)
    assert Minga.Editing.mode(command_open) == :command

    assert {:passthrough, ^command_open} =
             MingaEditor.Input.SnapshotDrawer.handle_native_key(command_open, ?q, 0, :unknown)

    binding = displayed_keys(state)
    assert :miss = KeyBinding.intent(binding, ?u, 0)
    moved = Router.dispatch(state, ?j, 0, binding)
    refute HostsDrawerWorkflow.shown(moved).selected == selected

    # The live selection and even an active replacement filter are not a fallback.
    filtered = HostsDrawerWorkflow.focus_query(moved)
    moved = Router.dispatch(moved, ?u, 0, binding)
    filtered = Router.dispatch(filtered, ?u, 0, binding)
    assert HostsDrawerWorkflow.shown(filtered).query == ""
    ConnectionManager.lookup(:after_keys, manager)
    assert_receive {:remote_hosts, :after_keys, {:ok, [^a, ^b]}}

    # The archived key operates on the displayed row, not the ordered live selection.
    Router.dispatch(moved, 13, 0, binding)
    assert_receive {:remote_hosts, :changed, {:ok, [%{name: "a", status: :disconnected}, ^b]}}
  end

  test "Describe Key owns the ordered Return before its displayed host action" do
    {manager, a, b} = connected_hosts()
    ctx = start_editor("source", connection_manager: manager, editing_model: :vim)
    state = open_drawer(ctx, [a, b], sample_feedback())
    binding = displayed_keys(state)

    describing =
      MingaEditor.Editing.update_mode_state(state, fn mode ->
        %{mode | describe_key: %Minga.Mode.DescribeKey{}}
      end)

    assert MingaEditor.Input.key_sequence_pending?(describing)
    after_describe = Router.dispatch(describing, 13, 0, binding)
    refute MingaEditor.Input.key_sequence_pending?(after_describe)
    assert is_pid(after_describe.workspace.buffers.help)
    refute HostsDrawerWorkflow.focused?(after_describe)
    ConnectionManager.lookup(:after_describe, manager)
    assert_receive {:remote_hosts, :after_describe, {:ok, [^a, ^b]}}
  end

  test "a literal CUA document Space is refused until display focus is acknowledged while verified or overlay input still works" do
    ctx = start_editor("source", editing_model: :cua)
    state = editor_state(ctx)
    Minga.Buffer.move_to(ctx.buffer, {0, 6})

    rejected = Router.dispatch(state, ?\s, 0, :unknown)
    assert NoticeWorkflow.message(rejected) =~ "not accepted"
    assert buffer_content(ctx) == "source"

    # Established overlay input owners stay ahead of the restart fence.
    picker_state =
      state
      |> MingaEditor.PickerUI.open(MingaEditor.UI.Picker.BufferSource)
      |> Router.dispatch(?\s, 0, :unknown)

    assert {:picker, %{picker_ui: %{picker: %{query: " "}}}} =
             picker_state.shell_runtime.state.modal

    assert buffer_content(ctx) == "source"

    Router.dispatch(state, ?\s, 0, :unowned)
    assert buffer_content(ctx) == "source "
  end

  test "Escape from the last displayed filter cannot clear its replacement at the same row offer" do
    ctx = start_editor("source", editing_model: :vim)

    filtered =
      ctx
      |> open_drawer()
      |> HostsDrawerWorkflow.focus_query()
      |> HostsDrawerWorkflow.set_query("studio")
      |> HostsDrawerWorkflow.finish_filter()

    first = SnapshotDrawer.shown(filtered)
    held = displayed_keys(filtered)
    assert {:action, offer, "clear_filter", 0} = KeyBinding.intent(held, 27, 0)
    assert offer == first.filter_offer

    refocused =
      filtered
      |> blur()
      |> GroupedDrawer.update_traditional_state(&ShellState.focus_drawer/1)
      |> SnapshotDrawer.synchronize_filter()

    current = SnapshotDrawer.shown(refocused)
    refute current.filter_offer == first.filter_offer
    assert current.model.offer == first.model.offer
    assert current.model.selected_id == first.model.selected_id

    delayed = Router.dispatch(refocused, 27, 0, held)
    assert HostsDrawerWorkflow.shown(delayed).query == "studio"
    assert SnapshotDrawer.shown(delayed).filter_offer == current.filter_offer

    cleared = Router.dispatch(delayed, 27, 0, displayed_keys(delayed))
    assert HostsDrawerWorkflow.shown(cleared).query == ""
    assert HostsDrawerWorkflow.focused?(cleared)

    closed = Router.dispatch(cleared, 27, 0, displayed_keys(cleared))
    assert HostsDrawerWorkflow.shown(closed) == nil
  end

  test "a known retired drawer's unbound D does not edit the document" do
    ctx = start_editor("source", editing_model: :vim)
    state = open_drawer(ctx)
    held = displayed_keys(state)
    closed = Router.dispatch(state, ?q, 0, held)
    refute HostsDrawerWorkflow.focused?(closed)

    after_delayed = Router.dispatch(closed, ?D, 0, held)
    assert buffer_content(ctx) == "source"

    Router.dispatch(after_delayed, ?D, 0, :unowned)
    assert buffer_content(ctx) == ""
  end

  test "Return on an online row disconnects only the selected host and leaves the drawer open" do
    {manager, a, b} = connected_hosts()
    ctx = start_editor("source", connection_manager: manager)
    state = open_drawer(ctx, [a, b], sample_feedback())
    {:handled, after_return} = HostsDrawerInput.handle_key(state, 13, 0)
    assert HostsDrawerWorkflow.focused?(after_return)
    refute ConnectionManager.current?(a)
    assert ConnectionManager.current?(b)
  end

  test "first-dial completion revokes the displayed Cancel before or after the drawer refresh" do
    caller = self()

    manager =
      drawer_manager(fn node ->
        send(caller, {:dial, node, self()})

        receive do
          :connected -> true
        end
      end)

    ConnectionManager.lookup(:list, manager)
    assert_receive {:remote_hosts, :list, {:ok, [a, b]}}
    ConnectionManager.connect(a, :first, manager)
    assert_receive {:dial, :"a@drawer.test", dialer}
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :connecting} = dialing, ^b]}}
    ctx = start_editor("source", connection_manager: manager)
    shown = open_drawer(ctx, [dialing, b], sample_feedback())
    cancel = displayed_action(shown, "a", "Cancel")

    send(dialer, :connected)
    assert_receive {:remote_hosts, :first, {:connected, online}}
    assert_receive {:remote_hosts, :changed, {:ok, [^online, ^b]}}
    assert ConnectionManager.same_consent?(dialing, online)

    Router.dispatch(shown, 13, 0, displayed_keys(shown))
    deliver_plain(shown, cancel)
    ConnectionManager.lookup(:after_held_cancel, manager)
    assert_receive {:remote_hosts, :after_held_cancel, {:ok, [^online, ^b]}}

    ready = HostsDrawerWorkflow.receive_result(shown, :changed, {:ok, [online, b]})
    deliver_plain(ready, cancel)
    ConnectionManager.lookup(:after_refresh, manager)
    assert_receive {:remote_hosts, :after_refresh, {:ok, [^online, ^b]}}

    deliver_plain(ready, displayed_action(ready, "a", "Disconnect"))
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :disconnected}, ^b]}}
  end

  test "displayed Cancel withdraws only the original grant after an automatic retry reorders rows" do
    {manager, a, b} = connected_hosts()
    ctx = start_editor("source", connection_manager: manager)
    state = open_drawer(ctx, [a, b], sample_feedback())
    disconnect = displayed_action(state, "a", "Disconnect")
    send(manager, {:peer_result, a.name, a.attempt, :nodedown})
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :reconnecting} = retry, ^b]}}
    waiting = HostsDrawerWorkflow.receive_result(state, :changed, {:ok, [retry, b]})

    {:surface_action, 8, offer, receipt, old_id} =
      cancel = displayed_action(waiting, "a", "Cancel")

    send(manager, {:retry, retry.name, retry.attempt})

    assert_receive {:remote_hosts, :changed,
                    {:ok, [%{status: :connected, attempt: next} = online, ^b]}}
                   when next != a.attempt

    ready = HostsDrawerWorkflow.receive_result(waiting, :changed, {:ok, [online, b]})
    assert %{name: "b"} = HostsDrawer.entry_by_id(HostsDrawerWorkflow.shown(ready), old_id)

    deliver_plain(ready, {:surface_action, 8, offer + 1, receipt, old_id})
    deliver_plain(ready, {:surface_action, 8, offer, receipt, old_id - 2})
    deliver_plain(ready, {:surface_action, 8, offer, receipt, old_id - 1})
    deliver_plain(ready, {:surface_action, 8, offer, receipt, 0})

    for {surface, presented_offer} <- [{3, offer}, {8, 0}] do
      bytes = <<surface, presented_offer::64, byte_size(receipt), receipt::binary, old_id::64>>
      assert :error = GUI.decode_gui_action(0x89, bytes)
    end

    deliver_plain(ready, put_elem(cancel, 3, elem(displayed_action(ready, "b", "Disconnect"), 3)))
    deliver_plain(ready, put_elem(cancel, 3, "not-an-offered-host-control"))

    assert {:ok, payload} =
             GUI.decode_gui_action(
               0x8A,
               <<8, offer::64, byte_size(receipt), receipt::binary, old_id::64, 0::64, 0::16>>
             )

    GuiActionHandler.dispatch(ready, payload)

    filtered = HostsDrawerWorkflow.set_query(ready, "b")
    deliver_plain(filtered, cancel)
    deliver_plain(HostsDrawerWorkflow.clear_filter(filtered), cancel)
    deliver_plain(HostsDrawerWorkflow.set_filter(ready, :connected), cancel)

    reopened =
      ready |> HostsDrawerWorkflow.close() |> HostsDrawerWorkflow.open(nodes: [online, b])

    deliver_plain(reopened, cancel)
    assert ConnectionManager.current?(online)
    assert ConnectionManager.current?(b)

    deliver_plain(ready, cancel)
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :disconnected} = offline, ^b]}}
    refute ConnectionManager.current?(online)
    assert ConnectionManager.current?(b)

    ConnectionManager.connect(offline, :again, manager)
    assert_receive {:remote_hosts, :again, {:connected, fresh}}
    replaced = HostsDrawerWorkflow.receive_result(ready, :changed, {:ok, [fresh, b]})
    deliver_plain(replaced, cancel)
    deliver_plain(replaced, disconnect)
    assert ConnectionManager.current?(fresh)
    assert ConnectionManager.current?(b)
    deliver_plain(replaced, displayed_action(replaced, "a", "Disconnect"))
    refute ConnectionManager.current?(fresh)
    assert ConnectionManager.current?(b)
  end

  test "a held Disconnect withdraws the original grant while its automatic retry offers Cancel" do
    {manager, a, b} = connected_hosts()
    ctx = start_editor("source", connection_manager: manager)
    state = open_drawer(ctx, [a, b], sample_feedback())
    {:surface_action, 8, _, _, old_id} = disconnect = displayed_action(state, "a", "Disconnect")

    send(manager, {:peer_result, a.name, a.attempt, :nodedown})
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :reconnecting} = retry, ^b]}}

    # Capture again from the old published model after the Editor has advanced.
    waiting = HostsDrawerWorkflow.receive_result(state, :changed, {:ok, [retry, b]})
    assert displayed_action(state, "a", "Disconnect") == disconnect
    assert elem(displayed_action(waiting, "a", "Cancel"), 4) != old_id
    assert %{name: "b"} = HostsDrawer.entry_by_id(HostsDrawerWorkflow.shown(waiting), old_id)

    deliver_plain(waiting, disconnect)
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :disconnected} = offline, ^b]}}
    deliver_plain(waiting, disconnect)
    ConnectionManager.lookup(:after_duplicate, manager)
    assert_receive {:remote_hosts, :after_duplicate, {:ok, [^offline, ^b]}}
  end

  test "a Cancel first displayed while automatic retry is dialing survives completion" do
    caller = self()

    manager =
      drawer_manager(fn node ->
        send(caller, {:dial, node, self()})

        receive do
          :connected -> true
        end
      end)

    ConnectionManager.lookup(:list, manager)
    assert_receive {:remote_hosts, :list, {:ok, [a, b]}}
    ConnectionManager.connect(a, :first, manager)
    assert_receive {:dial, :"a@drawer.test", first_dial}
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :connecting}, ^b]}}
    send(first_dial, :connected)
    assert_receive {:remote_hosts, :first, {:connected, online}}
    assert_receive {:remote_hosts, :changed, {:ok, [^online, ^b]}}

    send(manager, {:peer_result, online.name, online.attempt, :nodedown})
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :reconnecting} = retry, ^b]}}
    send(manager, {:retry, retry.name, retry.attempt})
    assert_receive {:dial, :"a@drawer.test", retry_dial}

    assert_receive {:remote_hosts, :changed,
                    {:ok, [%{status: :connecting, retrying?: true} = dialing, ^b]}}

    ctx = start_editor("source", connection_manager: manager)
    shown = open_drawer(ctx, [dialing, b], sample_feedback())
    cancel = displayed_action(shown, "a", "Cancel")

    send(retry_dial, :connected)
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :connected} = resumed, ^b]}}
    ready = HostsDrawerWorkflow.receive_result(shown, :changed, {:ok, [resumed, b]})
    deliver_plain(ready, cancel)
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :disconnected}, ^b]}}
  end

  test "receipt retires on Refresh, displacement and reconnect, but not modal dismissal or blur" do
    {manager, a, b} = connected_hosts()
    ctx = start_editor("source", connection_manager: manager)
    state = open_drawer(ctx, [a, b], sample_feedback())
    click = displayed_action(state, a.name, "Disconnect")

    covered = ActMenuWorkflow.open_file(state, :caret)
    assert MingaEditor.FocusOwner.derive(covered).surface == :act_menu
    deliver_plain(covered, click)

    displaced = ToolsDrawerWorkflow.open(state, :all, statuses: [], check_updates?: false)
    deliver_plain(displaced, click)
    deliver_plain(ToolsDrawerWorkflow.close(displaced), click)
    deliver_plain(reset_frontend(state, :new_connection), click)

    refreshing = HostsDrawerWorkflow.refresh(state)
    deliver_plain(refreshing, click)
    lookup = HostsDrawerWorkflow.shown(refreshing).lookup
    assert_receive {:remote_hosts, {:drawer, ^lookup}, {:ok, [^a, ^b]}}
    refreshed = HostsDrawerWorkflow.receive_result(refreshing, {:drawer, lookup}, {:ok, [a, b]})
    deliver_plain(refreshed, click)
    assert ConnectionManager.current?(a)
    assert ConnectionManager.current?(b)

    current = displayed_action(refreshed, a.name, "Disconnect")

    Minga.Test.Call.replace_state(ctx.editor, fn _ ->
      ActMenuWorkflow.open_file(refreshed, :caret)
    end)

    send_keys_sync(ctx, "<Esc>")
    restored = ctx |> editor_state() |> blur() |> reset_frontend(:in_place_reset)
    deliver_plain(restored, current)
    refute ConnectionManager.current?(a)
    assert ConnectionManager.current?(b)
  end

  test "a temporarily unavailable grant never regains its old displayed action" do
    {manager, a, b} = connected_hosts()
    ctx = start_editor("source", connection_manager: manager)
    state = open_drawer(ctx, [a, b], sample_feedback())
    held = displayed_action(state, a.name, "Disconnect")

    absent = HostsDrawerWorkflow.refresh_if_shown(state, nodes: [b])
    deliver_plain(absent, held)
    restored = HostsDrawerWorkflow.refresh_if_shown(absent, nodes: [a, b])
    deliver_plain(restored, held)

    unavailable =
      HostsDrawerWorkflow.refresh_if_shown(restored, nodes: [%{a | status: :failed}, b])

    fresh_click = displayed_action(restored, a.name, "Disconnect")
    deliver_plain(unavailable, fresh_click)
    eligible = HostsDrawerWorkflow.refresh_if_shown(unavailable, nodes: [a, b])
    deliver_plain(eligible, fresh_click)
    assert ConnectionManager.current?(a)
    assert ConnectionManager.current?(b)

    deliver_plain(eligible, displayed_action(eligible, a.name, "Disconnect"))
    refute ConnectionManager.current?(a)
    assert ConnectionManager.current?(b)
  end

  defp displayed_keys(state) do
    presented = SnapshotDrawer.present(SnapshotDrawer.shown(state), true)

    KeyBinding.project(
      [presented],
      SnapshotDrawer.key_policy(state),
      Minga.Editing.binding_state(state)
    )
  end

  defp reset_frontend(state, origin) do
    frontend = state.frontend

    EditorState.accept_frontend_ready(
      state,
      frontend.terminal_viewport,
      frontend.capabilities,
      frontend.text_inset,
      origin
    )
  end

  defp deliver_plain(state, {:surface_action, surface, offer, action, row}) do
    bytes = <<surface, offer::64, byte_size(action), action::binary, row::64>>
    assert {:ok, decoded} = GUI.decode_gui_action(0x89, bytes)

    GuiActionHandler.dispatch(state, decoded)
  end

  defp drawer_manager(dial) do
    cookie = :abcdefghijklmnopqrstuvwxyz123456

    entries = [
      %{name: "a", node: :"a@drawer.test", cookie: cookie},
      %{name: "b", node: :"b@drawer.test", cookie: cookie}
    ]

    registry = :"hosts_drawer_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})

    start_supervised!(
      {ConnectionManager,
       name: nil,
       servers: entries,
       events_registry: registry,
       connect_fun: dial,
       set_cookie_fun: fn _, _ -> true end}
    )
  end

  defp connected_hosts do
    manager = drawer_manager(fn _ -> true end)
    ConnectionManager.lookup(:list, manager)
    assert_receive {:remote_hosts, :list, {:ok, [first, second]}}
    ConnectionManager.connect(first, :first, manager)
    assert_receive {:remote_hosts, :first, {:connected, a}}
    ConnectionManager.connect(second, :second, manager)
    assert_receive {:remote_hosts, :second, {:connected, b}}
    {manager, a, b}
  end

  defp displayed_action(state, title, label) do
    list = SnapshotDrawer.shown(state).model
    row = Enum.find(list.rows, &(&1.title == title))
    control = Enum.find(row.actions, &(&1.label == label))
    {:surface_action, 8, list.offer, control.action_id, row.id}
  end

  test "a retained list cannot grant a connection and survives typing, a failed read and late replies" do
    manager = drawer_manager(fn _ -> true end)
    ConnectionManager.lookup(:list, manager)
    assert_receive {:remote_hosts, :list, {:ok, [a, b]}}
    ctx = start_editor("local", connection_manager: manager)
    state = open_drawer(ctx, [a, b]) |> HostsDrawerWorkflow.move(:next)
    original = HostsDrawerWorkflow.shown(state)
    pending = HostsDrawerWorkflow.refresh(state)
    request = HostsDrawerWorkflow.shown(pending).lookup
    assert HostsDrawerWorkflow.shown(HostsDrawerWorkflow.refresh(pending)).lookup == request
    assert_receive {:remote_hosts, {:drawer, ^request}, {:ok, rows}}
    refute_received {:remote_hosts, {:drawer, _}, _}
    edited = pending |> HostsDrawerWorkflow.focus_query() |> HostsDrawerWorkflow.set_query("b")
    assert HostsDrawerWorkflow.shown(edited).offer != request

    assert StructuredListBuilder.build_hosts(HostsDrawerWorkflow.shown(edited), true).selected_id ==
             0

    assert deliver_plain(edited, {:surface_action, 8, original.offer, "connect_host", 4}) ==
             edited

    failed = HostsDrawerWorkflow.receive_result(edited, {:drawer, request}, {:error, :timeout})
    drawer = HostsDrawerWorkflow.shown(failed)
    assert %{query_active?: true, query: "b", selected: "b", lookup: nil} = drawer
    assert [%{name: "b", actions: []}] = drawer.rows

    assert StructuredListBuilder.build_hosts(drawer, true).subtitle ==
             "Unavailable · Last known hosts"

    assert HostsDrawerWorkflow.connection_key(failed, ?c) == failed
    assert HostsDrawerWorkflow.receive_result(failed, {:drawer, request}, {:ok, rows}) == failed
    retry = HostsDrawerWorkflow.refresh(failed)
    assert_receive {:remote_hosts, {:drawer, id}, {:ok, ^rows}}
    ok = HostsDrawerWorkflow.receive_result(retry, {:drawer, id}, {:ok, rows})

    assert %{query_active?: true, selected: "b", rows: [%{actions: [{"Connect", _}]}]} =
             HostsDrawerWorkflow.shown(ok)

    assert HostsDrawerWorkflow.receive_result(ok, {:drawer, request}, {:error, :timeout}) == ok
  end

  test "status checks are scoped to the exact row and cannot displace a withdrawal" do
    {manager, a, b} = connected_hosts()
    ctx = start_editor("local", connection_manager: manager)

    state =
      ctx
      |> open_drawer([a, b])
      |> HostsDrawerWorkflow.probe(b, :pending)
      |> HostsDrawerWorkflow.probe(a, :pending)

    list = StructuredListBuilder.build_hosts(HostsDrawerWorkflow.shown(state), true)

    assert [
             %{
               glyph: :working,
               meta: "Online · Checking status…",
               actions: [%{label: "Disconnect"} | _]
             },
             %{meta: "Online · Checking status…"}
           ] = list.rows

    failed = HostsDrawerWorkflow.probe(state, a, :unavailable)

    assert [
             %{
               glyph: :done,
               tone: :success,
               meta: "Online · Status unavailable",
               actions: [%{key: "d"} | _]
             },
             %{meta: "Online · Checking status…"}
           ] = StructuredListBuilder.build_hosts(HostsDrawerWorkflow.shown(failed), true).rows

    replaced = HostsDrawerWorkflow.refresh_if_shown(failed, nodes: [b])
    assert HostsDrawerWorkflow.probe(replaced, a, :ready) == replaced
    assert HostsDrawerWorkflow.shown(replaced).probes == %{b => :pending}
  end

  test "a failed status refresh qualifies the retained version without reporting a failed connection" do
    {_, a, b} = connected_hosts()

    feedback =
      sample_feedback()
      |> Feedback.report_remote_version(a.name, "1.1.0", "1.0.0", 0, destination: a)
      |> Feedback.report_remote_version(b.name, "0.9.0", "1.0.0", 0, destination: b)

    drawer = HostsDrawer.snapshot(1, [a, b], feedback)

    list =
      StructuredListBuilder.build_hosts(
        %{drawer | probes: %{a => :unavailable, b => :unavailable}},
        true
      )

    assert [
             %{glyph: :warning, tone: :warning, meta: "update available · Last known status"},
             %{glyph: :done, tone: :success, meta: "Online · Last known status"}
           ] = list.rows
  end

  test "empty drawer shows setup guidance" do
    drawer = HostsDrawer.snapshot(1, [], sample_feedback())
    list = StructuredListBuilder.build_hosts(drawer, true)

    assert list.subtitle == "0 hosts"
    assert Enum.map(list.controls, & &1.action_id) == ["refresh_hosts", "close"]
    assert list.hints == []
    assert list.empty.selected == 0
    assert [%{key: "r", label: "Retry"}] = list.empty.actions
    ctx = start_editor("hello")
    state = ctx |> open_drawer([]) |> HostsDrawerWorkflow.focus_query()
    refute HostsDrawerWorkflow.shown(state).query_active?
    assert list.empty.title == "No remote hosts configured."
    assert list.empty.why =~ "minga remote setup user@host"
  end

  test "clicking Filter after returning to the editor gives the query the keyboard" do
    ctx = start_editor("hello")
    blurred = ctx |> open_drawer() |> blur()
    offer = HostsDrawerWorkflow.shown(blurred).offer
    refute HostsDrawerWorkflow.focused?(blurred)
    editing = deliver_plain(blurred, {:surface_action, 8, offer, "focus_query", 0})
    assert HostsDrawerWorkflow.focused?(editing)
    {:handled, narrowed} = HostsDrawerInput.handle_paste(editing, "stud")

    assert %{rows: [%{name: "studio"} = row], offer: query_offer} =
             HostsDrawerWorkflow.shown(narrowed)

    selected =
      GuiActionHandler.dispatch(
        blur(narrowed),
        {:surface_action, 8, query_offer, "visit", row.id}
      )

    assert HostsDrawerWorkflow.focused?(selected)

    assert %{selected: "studio", query_active?: false, query: "stud"} =
             HostsDrawerWorkflow.shown(selected)
  end

  test "stale offers, hidden rows and absent filter buttons cannot take the keyboard" do
    ctx = start_editor("hello")
    state = ctx |> open_drawer() |> blur()
    %{offer: offer, rows: [row | _]} = HostsDrawerWorkflow.shown(state)
    filtered = HostsDrawerWorkflow.set_filter(state, :connected)
    %{offer: current, rows: [visible]} = HostsDrawerWorkflow.shown(filtered)
    refute HostsDrawerWorkflow.focused?(filtered)

    for {issued, action, id} <- [
          {offer, "visit", visible.id},
          {offer, "focus_query", 0},
          {current, "visit", row.id},
          {current, "focus_query", 0}
        ] do
      assert deliver_plain(filtered, {:surface_action, 8, issued, action, id}) ==
               filtered
    end

    empty = ctx |> open_drawer([]) |> blur()
    empty_offer = HostsDrawerWorkflow.shown(empty).offer

    assert deliver_plain(empty, {:surface_action, 8, empty_offer, "focus_query", 0}) ==
             empty
  end

  test "supports filter pills, query filtering with filter_offer, and rapid query exits" do
    ctx = start_editor("hello")
    state = open_drawer(ctx)
    offer = HostsDrawerWorkflow.shown(state).offer

    editing = deliver_plain(state, {:surface_action, 8, offer, "focus_query", 0})
    active = HostsDrawerWorkflow.shown(editing)
    assert active.query_active?
    list = StructuredListBuilder.build_hosts(active, true)
    assert [%{key: "↩", label: "finish"}, %{key: "esc", label: "clear"}] = list.hints
    assert Enum.all?(list.controls, &(&1.key == ""))
    assert list.selected_id == 0

    assert Enum.map(list.controls, & &1.action_id) == [
             "filter_all",
             "filter_upgrade_required",
             "filter_connected",
             "set_query",
             "refresh_hosts",
             "close"
           ]

    filtered =
      GuiActionHandler.dispatch(
        editing,
        {:surface_action, 8, active.offer, "filter_connected", 0}
      )

    assert Enum.map(HostsDrawerWorkflow.shown(filtered).rows, & &1.name) == ["studio"]

    all_offer = HostsDrawerWorkflow.shown(filtered).offer

    back =
      deliver_plain(filtered, {:surface_action, 8, all_offer, "filter_all", 0})

    assert Enum.map(HostsDrawerWorkflow.shown(back).rows, & &1.name) == [
             "basement",
             "devbox",
             "studio"
           ]

    query_offer = SnapshotDrawer.shown(back).filter_offer
    assert query_offer != SnapshotDrawer.shown(back).model.offer

    queried =
      GuiActionHandler.dispatch(
        back,
        {:surface_action_payload, 8, query_offer, "set_query", 0, 0, "dev"}
      )

    assert HostsDrawerWorkflow.shown(queried).query == "dev"
    assert SnapshotDrawer.shown(queried).filter_offer == query_offer
    assert Enum.map(HostsDrawerWorkflow.shown(queried).rows, & &1.name) == ["devbox"]

    # Stale filter_offer stays accepted for rapid typing before the next frame lands.
    narrowed =
      GuiActionHandler.dispatch(
        queried,
        {:surface_action_payload, 8, query_offer, "set_query", 0, 0, "dnf"}
      )

    assert Enum.map(HostsDrawerWorkflow.shown(narrowed).rows, & &1.name) == ["devbox"]

    cleared =
      deliver_plain(narrowed, {:surface_action, 8, query_offer, "clear_filter", 0})

    assert HostsDrawerWorkflow.shown(cleared).query == ""
    refute HostsDrawerWorkflow.shown(cleared).query_active?
    assert SnapshotDrawer.shown(cleared).filter_offer == nil
  end

  test "Escape clears a committed no-match query before it closes the drawer" do
    ctx = start_editor("hello")
    state = open_drawer(ctx)
    {:handled, editing} = HostsDrawerInput.handle_key(state, ?/, 0)
    {:handled, searched} = HostsDrawerInput.handle_paste(editing, "no-such-host")
    {:handled, committed} = HostsDrawerInput.handle_key(searched, 13, 0)
    assert %{rows: [], query_active?: false} = HostsDrawerWorkflow.shown(committed)
    {:handled, cleared} = HostsDrawerInput.handle_key(committed, 27, 0)
    assert %{query: "", rows: [_ | _]} = HostsDrawerWorkflow.shown(cleared)
    {:handled, closed} = HostsDrawerInput.handle_key(cleared, 27, 0)
    assert HostsDrawerWorkflow.shown(closed) == nil
  end

  test "keyboard navigation, filter keys, and close work through Input.HostsDrawer" do
    ctx = start_editor("hello")
    state = open_drawer(ctx)
    assert HostsDrawerWorkflow.focused?(state)
    assert HostsDrawerWorkflow.shown(state).selected == "basement"

    {:handled, moved} = HostsDrawerInput.handle_key(state, ?j, 0)
    assert HostsDrawerWorkflow.shown(moved).selected == "devbox"

    {:handled, filtered} = HostsDrawerInput.handle_key(moved, ?3, 0)
    assert HostsDrawerWorkflow.shown(filtered).filter == :connected
    assert Enum.map(HostsDrawerWorkflow.shown(filtered).rows, & &1.name) == ["studio"]

    {:handled, cycled} = HostsDrawerInput.handle_key(filtered, 9, 0)
    assert HostsDrawerWorkflow.shown(cycled).filter == :all

    {:handled, closed} = HostsDrawerInput.handle_key(cycled, ?q, 0)
    refute HostsDrawerWorkflow.focused?(closed)
    assert HostsDrawerWorkflow.shown(closed) == nil
  end

  test "copy_upgrade_cmd copies the package-manager command and never runs a tarball upgrade" do
    test_pid = self()
    clipboard = Minga.Test.ClipboardFixture.start!()

    Mox.stub(Minga.Clipboard.Mock, :write, fn text ->
      send(test_pid, {:copied, text})
      :ok
    end)

    ctx = start_editor("hello")

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      interaction = %{state.interaction | clipboard_server: clipboard}

      %{state | interaction: interaction, feedback: populated_feedback()}
      |> HostsDrawerWorkflow.open(nodes: sample_nodes(), check_status?: false)
    end)

    state = editor_state(ctx)
    drawer = HostsDrawerWorkflow.shown(state)
    updated = deliver_plain(state, displayed_action(state, "devbox", "Copy cmd"))

    basement = Enum.find(drawer.rows, &(&1.name == "basement"))
    copied = HostsDrawerWorkflow.upgrade_host(state, basement.id)
    refute Feedback.remote_upgrade_in_flight?(copied.feedback, "basement")
    assert_receive {:copied, "minga remote upgrade 'basement'"}
    refute Feedback.remote_upgrade_in_flight?(updated.feedback, "devbox")

    assert_receive {:copied,
                    "sudo dnf upgrade minga-headless && systemctl --user restart minga-headless.service"}
  end

  test "upgrade_host marks a connected tarball host as upgrading and refreshes the drawer in place" do
    alias Minga.Distribution.ConnectionManager

    entry = %{
      name: "basement",
      node: :"minga_server@100.64.0.12",
      cookie: :abcdefghijklmnopqrstuvwxyz123456
    }

    registry = :"upgrade_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})

    manager =
      start_supervised!(
        {ConnectionManager,
         name: nil,
         servers: [entry],
         events_registry: registry,
         connect_fun: fn _ -> true end,
         set_cookie_fun: fn _, _ -> true end}
      )

    ConnectionManager.lookup(:list, manager)
    assert_receive {:remote_hosts, :list, {:ok, [offer]}}
    ConnectionManager.connect(offer, :dial, manager)
    assert_receive {:remote_hosts, :dial, {:connected, live}}
    ctx = start_editor("hello", connection_manager: manager)
    connected = [live]
    state = open_drawer(ctx, connected)
    drawer = HostsDrawerWorkflow.shown(state)
    [basement] = drawer.rows
    assert basement.destination == live
    [offered] = SnapshotDrawer.shown(state).model.rows
    assert [%{key: "d"}, %{key: "u", action_id: "upgrade_host", flags: 0} | _] = offered.actions

    # The advertised pointer action reaches the real scheduler boundary rather
    # than being discarded by a first-action check. There is no remote I/O here.
    pointer = displayed_action(state, "basement", "Upgrade")
    without_scheduler = %{state | effect_scheduler: nil}
    unavailable = deliver_plain(without_scheduler, pointer)
    from_key = Router.dispatch(without_scheduler, ?u, 0, displayed_keys(state))

    for rejected <- [unavailable, from_key] do
      assert %{title: "Upgrade unavailable. Check the connection to basement."} =
               NotificationCenter.newest_error(rejected.feedback.notifications)
    end

    healthy = open_drawer(ctx, connected, sample_feedback())
    %{offer: offer, rows: [%{id: healthy_id}]} = SnapshotDrawer.shown(healthy).model

    assert deliver_plain(healthy, {:surface_action, 8, offer, "upgrade_host", healthy_id}) ==
             healthy

    assert HostsDrawerWorkflow.upgrade_host(healthy, healthy_id) == healthy
    assert :miss = KeyBinding.intent(displayed_keys(healthy), ?u, 0)

    refute NotificationCenter.newest_error(
             Router.dispatch(healthy, ?u, 0, displayed_keys(healthy)).feedback.notifications
           )

    refute NotificationCenter.newest_error(
             Router.dispatch(without_scheduler, ?u, 0, displayed_keys(healthy)).feedback.notifications
           )

    updated =
      HostsDrawerWorkflow.upgrade_host(state, basement.id, bootstrap: __MODULE__.NoopBootstrap)

    assert Feedback.remote_upgrade_in_flight?(updated.feedback, "basement")

    refreshed = HostsDrawerWorkflow.refresh_if_shown(updated, nodes: connected)
    row = Enum.find(HostsDrawerWorkflow.shown(refreshed).rows, &(&1.name == "basement"))
    assert row.status == :upgrading
    assert row.meta == "upgrading..."
  end

  test "open_messages closes the Hosts drawer so the messages buffer receives focus" do
    ctx = start_editor("hello")
    state = open_drawer(ctx)
    drawer = HostsDrawerWorkflow.shown(state)
    studio = Enum.find(drawer.rows, &(&1.name == "studio"))

    updated = HostsDrawerWorkflow.open_messages(state, studio.id)
    assert HostsDrawerWorkflow.shown(updated) == nil
    refute HostsDrawerWorkflow.focused?(updated)
  end

  test ":remote_hosts command opens the registered Hosts snapshot drawer" do
    ctx = start_editor("hello")
    state = editor_state(ctx)
    opened = MingaEditor.Commands.RemoteHosts.execute(state, :remote_hosts)

    assert %ShellState{drawers: drawers} = opened.shell_runtime.state
    assert Drawers.top(drawers) == {:snapshot, HostsDrawerWorkflow}
    assert HostsDrawerWorkflow.focused?(opened)
  end

  test "a retired drawer binding refuses its key with an explicit notice when the drawer is no longer open" do
    {manager, a, b} = connected_hosts()
    ctx = start_editor("original", connection_manager: manager, editing_model: :vim)
    state = open_drawer(ctx, [a, b], sample_feedback())
    frontend = state.frontend
    state = %{state | frontend: %{frontend | capabilities: Capabilities.for_backend(:native_gui)}}
    binding = displayed_keys(state)
    buffer = state.workspace.buffers.active
    Minga.Buffer.insert_text(buffer, "!")
    assert Minga.Buffer.content(buffer) == "!original"

    closed = HostsDrawerWorkflow.close(state)
    assert HostsDrawerWorkflow.shown(closed) == nil

    rejected = Router.dispatch(closed, ?u, 0, binding)
    assert NoticeWorkflow.message(rejected) =~ "not accepted"
    assert Minga.Buffer.content(buffer) == "!original"

    ConnectionManager.lookup(:after_missing_drawer, manager)
    assert_receive {:remote_hosts, :after_missing_drawer, {:ok, [^a, ^b]}}

    leader = Router.dispatch(rejected, ?\s, 0, binding)
    assert Minga.Editing.key_sequence_pending?(leader)
  end

  defmodule NoopBootstrap do
    @spec upgrade(String.t(), keyword()) :: {:ok, map()}
    def upgrade(name, _opts), do: {:ok, %{server_name: name, version: Minga.version()}}
  end
end
