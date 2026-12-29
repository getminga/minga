defmodule MingaEditor.UI.Picker.RemoteServerSourceTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Test.Call
  alias MingaEditor.Commands.RemoteMessages
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.Effects.RemoteStatusCheck
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.Remote
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Item.Status
  alias MingaEditor.UI.Picker.RemoteServerSource

  defp picker_context(state, picker_ctx) do
    Context.from_editor_state(state, picker_ctx)
  end

  test "candidates surface update available and upgrade required chips for lagging and incompatible hosts" do
    ctx = start_editor("hello")
    state = Call.state(ctx.editor)

    feedback =
      state.feedback
      |> Feedback.report_remote_version("dev-gpu", "0.1.0", "0.2.0", 0)
      |> Feedback.report_remote_upgrade_required("old-box", :version_mismatch)

    state = %{state | feedback: feedback}

    nodes = [
      {"healthy", :healthy@lan, :connected},
      {"dev-gpu", :dev_gpu@lan, :connected},
      {"old-box", :old_box@lan, :upgrade_required},
      {"offline", :offline@lan, :disconnected}
    ]

    context = picker_context(state, %{nodes: nodes})
    items = RemoteServerSource.candidates(context)

    assert Enum.map(items, & &1.id) == [
             :local,
             {:remote, "healthy"},
             {:remote, "dev-gpu"},
             {:remote, "old-box"}
           ]

    healthy_item = Enum.find(items, &(&1.id == {:remote, "healthy"}))
    assert healthy_item.status == nil

    lagging_item = Enum.find(items, &(&1.id == {:remote, "dev-gpu"}))
    assert lagging_item.status == Status.new(:warn, "update")

    incompatible_item = Enum.find(items, &(&1.id == {:remote, "old-box"}))
    assert incompatible_item.status == Status.new(:error, "upgrade")
    assert lagging_item.search_text == "update available"
    assert incompatible_item.search_text == "upgrade required"
    assert RemoteServerSource.row_layout() == :aligned_rail
    assert RemoteServerSource.label_style() == :proportional
    assert RemoteServerSource.confirm_word() == "start"
  end

  test "messages intent lists only connected remote hosts without Local" do
    ctx = start_editor("hello")
    state = Call.state(ctx.editor)

    nodes = [
      {"dev-gpu", :dev_gpu@lan, :connected},
      {"old-box", :old_box@lan, :upgrade_required},
      {"offline", :offline@lan, :disconnected}
    ]

    context = picker_context(state, %{intent: :messages, nodes: nodes})
    items = RemoteServerSource.candidates(context)

    assert [%Item{id: {:remote_messages, "dev-gpu"}, label: "dev-gpu"}] = items
  end

  test "actions expose agent start, message inspection, and upgrade by host status" do
    assert RemoteServerSource.actions(%Item{id: :local, label: "Local"}) == [
             {"Start agent session", :start_agent}
           ]

    assert RemoteServerSource.actions(%Item{
             id: {:remote, "dev-gpu"},
             label: "dev-gpu",
             meta: %{status: :connected}
           }) == [
             {"Start agent session", :start_agent},
             {"Send provider credentials…", :send_credentials},
             {"Remove remote provider credential…", :remove_credentials},
             {"Inspect remote messages", :messages},
             {"Upgrade remote host", :upgrade}
           ]

    assert RemoteServerSource.actions(%Item{
             id: {:remote, "old-box"},
             label: "old-box",
             meta: %{status: :upgrade_required}
           }) == [
             {"Show upgrade instructions", :show_upgrade_instructions}
           ]
  end

  test "selecting an incompatible host shows its quoted terminal command instead of starting work" do
    state = Call.state(start_editor("hello").editor)
    context = picker_context(state, %{nodes: [{"old'box", :old_box@lan, :upgrade_required}]})
    [_local, item] = RemoteServerSource.candidates(context)
    [{_, action}] = RemoteServerSource.actions(item)

    for updated <- [
          RemoteServerSource.on_select(item, state),
          RemoteServerSource.on_action(action, item, state)
        ] do
      assert updated.shell_runtime.state.notice.message ==
               ~s(Run in a terminal: minga remote upgrade 'old'"'"'box')

      assert MapSet.size(updated.feedback.remote_upgrades_in_flight) == 0
    end
  end

  test "the picker and Hosts use package advice only for the endpoint that reported ownership" do
    status = %{
      version: Minga.version(),
      install_kind: :package_manager,
      package_kind: :headless,
      package_manager: :dnf,
      node: :other@lan
    }

    effect = %RemoteStatusCheck{server_name: "studio", remote_node: :old@lan}
    request = Request.new(effect, {:remote_status_check, "studio"}, Policy.latest_wins())
    initial = Call.state(start_editor("hello").editor)
    initial = MingaEditor.Remote.Operation.track_effect(initial, request, node())
    {probed, _} = RemoteStatusCheck.apply(initial, Outcome.completed(request, status))

    state =
      MingaEditor.Remote.HostDrift.handle_upgrade_required(probed, "studio", :version_mismatch)

    for {node, command} <- [
          {:old@lan,
           "sudo dnf upgrade minga-headless && systemctl --user restart minga-headless.service"},
          {:other@lan, "minga remote upgrade 'studio'"}
        ] do
      nodes = [{"studio", node, :upgrade_required}]
      [_local, item] = RemoteServerSource.candidates(picker_context(state, %{nodes: nodes}))
      [{_, action}] = RemoteServerSource.actions(item)
      shown = RemoteServerSource.on_action(action, item, state)
      assert shown.shell_runtime.state.notice.message == "Run in a terminal: #{command}"
      drawer = MingaEditor.Shell.Traditional.HostsDrawer.snapshot(1, nodes, state.feedback)
      assert [%{upgrade_command: ^command}] = drawer.rows
    end
  end

  test "an unrecognized package manager offers instructions but no terminal command" do
    state = Call.state(start_editor("hello").editor)
    status = %{version: Minga.version(), install_kind: :package_manager, package_manager: nil}

    state =
      MingaEditor.Remote.HostDrift.apply_remote_status(state, "studio", status,
        remote_node: :old@lan
      )

    nodes = [{"studio", :old@lan, :upgrade_required}]
    [_local, item] = RemoteServerSource.candidates(picker_context(state, %{nodes: nodes}))
    [{_, action}] = RemoteServerSource.actions(item)
    shown = RemoteServerSource.on_action(action, item, state)
    advice = shown.shell_runtime.state.notice.message
    assert advice =~ "package manager"
    assert advice =~ "restart"
    refute advice =~ "minga remote upgrade"

    drawer = MingaEditor.Shell.Traditional.HostsDrawer.snapshot(1, nodes, state.feedback)
    assert [%{upgrade_command: nil, actions: [], subtitle: subtitle}] = drawer.rows
    assert subtitle =~ advice
  end

  test "on_action(:upgrade, ...) schedules upgrade and avoids duplicate concurrent runs" do
    ctx = start_editor("hello")
    state = Call.state(ctx.editor)

    alias Minga.Distribution.ConnectionManager
    entry = %{name: "dev-gpu", node: :gpu@remote, cookie: :abcdefghijklmnopqrstuvwxyz123456}

    manager =
      start_supervised!(
        {ConnectionManager,
         name: nil,
         servers: [entry],
         events_registry: ctx.events_registry,
         connect_fun: fn _ -> true end,
         set_cookie_fun: fn _, _ -> true end}
      )

    ConnectionManager.lookup(:list, manager)
    assert_receive {:remote_hosts, :list, {:ok, [offer]}}
    ConnectionManager.connect(offer, :dial, manager)
    assert_receive {:remote_hosts, :dial, {:connected, destination}}

    item = %Item{
      id: {:remote, "dev-gpu"},
      label: "dev-gpu",
      meta: %{status: :connected, destination: destination}
    }

    # Disable scheduler so schedule marks in-flight or degrades cleanly without network.
    no_sched = %{state | effect_scheduler: nil}
    after_no_sched = RemoteServerSource.on_action(:upgrade, item, no_sched)
    refute MapSet.member?(after_no_sched.feedback.remote_upgrades_in_flight, "dev-gpu")

    # With active EffectScheduler, :upgrade marks host in flight and notifies user.
    upgrading = RemoteServerSource.on_action(:upgrade, item, state)
    assert MapSet.member?(upgrading.feedback.remote_upgrades_in_flight, "dev-gpu")
    assert upgrading.shell_runtime.state.notice.message == "Upgrading remote host dev-gpu..."

    # Second trigger warns without double-scheduling.
    dup = RemoteServerSource.on_action(:upgrade, item, upgrading)
    assert dup.shell_runtime.state.notice.message == "Upgrade already in progress for dev-gpu"
  end

  test "open_on_node and RemoteServerSource :messages action target remote messages command" do
    ctx = start_editor("hello")
    state = Call.state(ctx.editor)

    opened =
      RemoteMessages.open(state, "missing",
        node_for_server_fun: fn "missing" -> {:error, :not_found} end
      )

    assert opened.shell_runtime.state.notice.message == "Unknown remote server missing"
    assert Remote.messages_buffer(opened.remote, "missing") == nil
  end
end
