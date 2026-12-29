defmodule MingaEditor.Shell.Traditional.HostsDrawerTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Distribution.ConnectionManager
  alias Minga.RenderModel.UI.StructuredList
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.HostsDrawer, as: HostsDrawerInput
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.HostsDrawer
  alias MingaEditor.Shell.Traditional.HostsDrawerWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State.Feedback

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
    assert list.surface_id == :install_output
    assert Bitwise.band(list.flags, StructuredList.flag_contiguous_ids()) == 0
    assert list.title == "Remote Hosts"
    assert list.subtitle == "2 upgrade required · 1 connected"
    assert list.status == :error
    assert list.status_label == "2 upgrade required"

    assert Enum.map(list.controls, & &1.action_id) == ["focus_query", "refresh_hosts", "close"]
    assert Enum.map(list.rows, & &1.title) == ["basement", "devbox", "studio"]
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
      assert Enum.all?(Enum.flat_map(blurred.rows, & &1.actions), &(&1.key == ""))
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
    {:surface_action, 3, offer, "connect_host", row_id} = displayed_action(state, "b", "Connect")
    selected = GuiActionHandler.dispatch(state, {:surface_action, 3, offer, "visit", row_id})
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

  test "Return on an online row disconnects only the selected host and leaves the drawer open" do
    {manager, a, b} = connected_hosts()
    ctx = start_editor("source", connection_manager: manager)
    state = open_drawer(ctx, [a, b], sample_feedback())
    {:handled, after_return} = HostsDrawerInput.handle_key(state, 13, 0)
    assert HostsDrawerWorkflow.focused?(after_return)
    refute ConnectionManager.current?(a)
    assert ConnectionManager.current?(b)
  end

  test "displayed Cancel withdraws only the original grant after an automatic retry reorders rows" do
    {manager, a, b} = connected_hosts()
    ctx = start_editor("source", connection_manager: manager)
    state = open_drawer(ctx, [a, b], sample_feedback())
    disconnect = displayed_action(state, "a", "Disconnect")
    send(manager, {:peer_result, a.name, a.attempt, :nodedown})
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :reconnecting} = retry, ^b]}}
    waiting = HostsDrawerWorkflow.receive_result(state, :changed, {:ok, [retry, b]})

    {:surface_action, 3, offer, receipt, old_id} =
      cancel = displayed_action(waiting, "a", "Cancel")

    send(manager, {:retry, retry.name, retry.attempt})

    assert_receive {:remote_hosts, :changed,
                    {:ok, [%{status: :connected, attempt: next} = online, ^b]}}
                   when next != a.attempt

    ready = HostsDrawerWorkflow.receive_result(waiting, :changed, {:ok, [online, b]})
    assert %{name: "b"} = HostsDrawer.entry_by_id(HostsDrawerWorkflow.shown(ready), old_id)

    GuiActionHandler.dispatch(ready, {:surface_action, 3, offer + 1, receipt, old_id})
    GuiActionHandler.dispatch(ready, {:surface_action, 3, offer, receipt, old_id - 2})
    GuiActionHandler.dispatch(ready, {:surface_action, 3, offer, receipt <> "x", old_id})
    GuiActionHandler.dispatch(HostsDrawerWorkflow.set_filter(ready, :connected), cancel)

    reopened =
      ready |> HostsDrawerWorkflow.close() |> HostsDrawerWorkflow.open(nodes: [online, b])

    GuiActionHandler.dispatch(reopened, cancel)
    assert ConnectionManager.current?(online)
    assert ConnectionManager.current?(b)

    GuiActionHandler.dispatch(ready, cancel)
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :disconnected} = offline, ^b]}}
    refute ConnectionManager.current?(online)
    assert ConnectionManager.current?(b)

    ConnectionManager.connect(offline, :again, manager)
    assert_receive {:remote_hosts, :again, {:connected, fresh}}
    replaced = HostsDrawerWorkflow.receive_result(ready, :changed, {:ok, [fresh, b]})
    GuiActionHandler.dispatch(replaced, cancel)
    GuiActionHandler.dispatch(replaced, disconnect)
    assert ConnectionManager.current?(fresh)
    assert ConnectionManager.current?(b)
    GuiActionHandler.dispatch(replaced, displayed_action(replaced, "a", "Disconnect"))
    refute ConnectionManager.current?(fresh)
    assert ConnectionManager.current?(b)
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
    list = StructuredListBuilder.build_hosts(HostsDrawerWorkflow.shown(state), true)
    row = Enum.find(list.rows, &(&1.title == title))
    control = Enum.find(row.actions, &(&1.label == label))
    {:surface_action, 3, list.offer, control.action_id, row.id}
  end

  test "a retained list cannot grant a connection and survives typing, a failed read and late replies" do
    manager = drawer_manager(fn _ -> true end)
    ConnectionManager.lookup(:list, manager)
    assert_receive {:remote_hosts, :list, {:ok, [a, b]}}
    ctx = start_editor("local", connection_manager: manager)
    state = open_drawer(ctx, [a, b]) |> HostsDrawerWorkflow.move(:next)
    original = HostsDrawerWorkflow.shown(state)
    pending = HostsDrawerWorkflow.refresh(state)
    assert HostsDrawerWorkflow.refresh(pending) == pending
    request = HostsDrawerWorkflow.shown(pending).lookup
    assert_receive {:remote_hosts, {:drawer, ^request}, {:ok, rows}}
    refute_received {:remote_hosts, {:drawer, _}, _}
    edited = pending |> HostsDrawerWorkflow.focus_query() |> HostsDrawerWorkflow.set_query("b")
    assert HostsDrawerWorkflow.shown(edited).offer != request

    assert StructuredListBuilder.build_hosts(HostsDrawerWorkflow.shown(edited), true).selected_id ==
             0

    assert HostsDrawerWorkflow.click(edited, original.offer, "connect_host", 4) == edited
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
    state = open_drawer(ctx, [a, b]) |> HostsDrawerWorkflow.probe(a, :pending)
    list = StructuredListBuilder.build_hosts(HostsDrawerWorkflow.shown(state), true)

    assert [
             %{
               glyph: :working,
               meta: "Online · Checking status…",
               actions: [%{label: "Disconnect"} | _]
             },
             %{meta: "Online"}
           ] = list.rows

    failed = HostsDrawerWorkflow.probe(state, a, :unavailable)

    assert [
             %{
               glyph: :done,
               tone: :success,
               meta: "Online · Status unavailable",
               actions: [%{key: "d"} | _]
             },
             %{meta: "Online"}
           ] = StructuredListBuilder.build_hosts(HostsDrawerWorkflow.shown(failed), true).rows

    replaced = HostsDrawerWorkflow.refresh_if_shown(failed, nodes: [b])
    assert HostsDrawerWorkflow.probe(replaced, a, :ready) == replaced
    assert HostsDrawerWorkflow.shown(replaced).probes == %{}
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
    refute HostsDrawer.set_query_active(drawer, 2, true).query_active?
    assert list.empty.title == "No remote hosts configured."
    assert list.empty.why =~ "minga remote setup user@host"
  end

  test "clicking Filter after returning to the editor gives the query the keyboard" do
    ctx = start_editor("hello")
    blurred = ctx |> open_drawer() |> blur()
    offer = HostsDrawerWorkflow.shown(blurred).offer
    refute HostsDrawerWorkflow.focused?(blurred)
    editing = GuiActionHandler.dispatch(blurred, {:surface_action, 3, offer, "focus_query", 0})
    assert HostsDrawerWorkflow.focused?(editing)
    {:handled, narrowed} = HostsDrawerInput.handle_paste(editing, "stud")

    assert %{rows: [%{name: "studio"} = row], offer: query_offer} =
             HostsDrawerWorkflow.shown(narrowed)

    selected =
      GuiActionHandler.dispatch(
        blur(narrowed),
        {:surface_action, 3, query_offer, "visit", row.id}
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
      assert GuiActionHandler.dispatch(filtered, {:surface_action, 3, issued, action, id}) ==
               filtered
    end

    empty = ctx |> open_drawer([]) |> blur()
    empty_offer = HostsDrawerWorkflow.shown(empty).offer

    assert GuiActionHandler.dispatch(empty, {:surface_action, 3, empty_offer, "focus_query", 0}) ==
             empty
  end

  test "supports filter pills, query filtering with filter_offer, and rapid query exits" do
    ctx = start_editor("hello")
    state = open_drawer(ctx)
    offer = HostsDrawerWorkflow.shown(state).offer

    editing = GuiActionHandler.dispatch(state, {:surface_action, 3, offer, "focus_query", 0})
    active = HostsDrawerWorkflow.shown(editing)
    assert active.query_active?
    list = StructuredListBuilder.build_hosts(active, true)
    assert [%{key: "↩", label: "finish"}, %{key: "esc", label: "clear"}] = list.hints
    assert Enum.all?(list.controls, &(&1.key == ""))
    assert Enum.all?(Enum.flat_map(list.rows, & &1.actions), &(&1.key == ""))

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
        {:surface_action, 3, active.offer, "filter_connected", 0}
      )

    assert Enum.map(HostsDrawerWorkflow.shown(filtered).rows, & &1.name) == ["studio"]

    all_offer = HostsDrawerWorkflow.shown(filtered).offer

    back =
      GuiActionHandler.dispatch(filtered, {:surface_action, 3, all_offer, "filter_all", 0})

    assert Enum.map(HostsDrawerWorkflow.shown(back).rows, & &1.name) == [
             "basement",
             "devbox",
             "studio"
           ]

    query_offer = HostsDrawerWorkflow.shown(back).offer

    queried =
      GuiActionHandler.dispatch(
        back,
        {:surface_action_payload, 3, query_offer, "set_query", 0, 0, "dev"}
      )

    assert HostsDrawerWorkflow.shown(queried).query == "dev"
    assert HostsDrawerWorkflow.shown(queried).filter_offer == query_offer
    assert Enum.map(HostsDrawerWorkflow.shown(queried).rows, & &1.name) == ["devbox"]

    # Stale filter_offer stays accepted for rapid typing before the next frame lands.
    narrowed =
      GuiActionHandler.dispatch(
        queried,
        {:surface_action_payload, 3, query_offer, "set_query", 0, 0, "dnf"}
      )

    assert Enum.map(HostsDrawerWorkflow.shown(narrowed).rows, & &1.name) == ["devbox"]

    cleared =
      GuiActionHandler.dispatch(narrowed, {:surface_action, 3, query_offer, "clear_filter", 0})

    assert HostsDrawerWorkflow.shown(cleared).query == ""
    refute HostsDrawerWorkflow.shown(cleared).query_active?
    assert HostsDrawerWorkflow.shown(cleared).filter_offer == nil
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
    devbox = Enum.find(drawer.rows, &(&1.name == "devbox"))

    updated =
      GuiActionHandler.dispatch(
        state,
        {:surface_action, 3, drawer.offer, "upgrade_host", devbox.id}
      )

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
    assert_receive {:remote_hosts, :dial, {:connected, _}}
    ctx = start_editor("hello", connection_manager: manager)

    connected =
      List.keyreplace(
        sample_nodes(),
        "basement",
        0,
        {"basement", :"minga_server@100.64.0.12", :connected}
      )

    state = open_drawer(ctx, connected)
    drawer = HostsDrawerWorkflow.shown(state)
    basement = Enum.find(drawer.rows, &(&1.name == "basement"))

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

  test ":remote_hosts command opens the Hosts drawer on the :hosts drawer stack slot" do
    ctx = start_editor("hello")
    state = editor_state(ctx)
    opened = MingaEditor.Commands.RemoteHosts.execute(state, :remote_hosts)

    assert %ShellState{drawers: drawers} = opened.shell_runtime.state
    assert Drawers.top(drawers) == :hosts
    assert HostsDrawerWorkflow.focused?(opened)
  end

  defmodule NoopBootstrap do
    @spec upgrade(String.t(), keyword()) :: {:ok, map()}
    def upgrade(name, _opts), do: {:ok, %{server_name: name, version: Minga.version()}}
  end
end
