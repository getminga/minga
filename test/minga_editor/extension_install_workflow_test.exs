defmodule MingaEditor.ExtensionInstallWorkflowTest do
  @moduledoc "Background extension installs in the editor: the Installing count, the failure card and its SPC ! keys, and the word after a retry."

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Extension.InstallChangedEvent
  alias Minga.Extension.InstallJob
  alias Minga.Extension.InstallOutputEvent
  alias Minga.Test.Call
  alias MingaEditor.Handlers.Notifications
  alias MingaEditor.RenderModel.UI.NotificationsBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.InstallOutputDrawer
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.Feedback
  alias MingaEditor.UI.Panel.MessageStore
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Traditional.ExtensionsDrawer

  # One installer's identity, the same on every call.
  defp installer, do: :erlang.list_to_ref(~c"#Ref<0.1.2.3>")

  defp job(name, stage, failures \\ 0, reason \\ nil, installer \\ installer()) do
    %InstallJob{
      InstallJob.new(name, :hex, installer)
      | stage: stage,
        failures: failures,
        reason: reason
    }
  end

  # Opens Show output on `name` as if `run` of it had printed `text`, its chunks up to `seq`.
  defp open_drawer(ctx, name, run, seq, text) do
    drawer = InstallOutputDrawer.new(name, 1, run, seq, text)

    Call.replace_state(ctx.editor, fn state ->
      runtime = state.shell_runtime
      shell = TraditionalState.open_install_output_drawer(Runtime.state(runtime), drawer)
      %{state | shell_runtime: Runtime.install_traditional_state(runtime, shell)}
    end)
  end

  defp output(ctx, name, run, seq, text) do
    event = %InstallOutputEvent{name: name, run: run, seq: seq, text: text}
    send(ctx.editor, {:minga_event, :extension_install_output, event})
    editor_state(ctx).shell_runtime.state.install_output_drawer
  end

  defp restart_installer(ctx, jobs) do
    send(
      ctx.editor,
      {:minga_event, :extension_install_changed, InstallChangedEvent.snapshot(jobs)}
    )

    editor_state(ctx).shell_runtime.state.install_output_drawer
  end

  defp publish(ctx, changed, jobs) do
    send(
      ctx.editor,
      {:minga_event, :extension_install_changed, InstallChangedEvent.new(changed, jobs)}
    )

    editor_state(ctx)
  end

  test "the editor counts the extensions still installing, in config order" do
    ctx = start_editor("hello")

    jobs = [
      job(:minga_org, :compiling),
      job(:minga_snippets, :ready),
      job(:minga_tools, :waiting)
    ]

    state = publish(ctx, hd(jobs), jobs)

    assert Feedback.installing_extensions(state.feedback) == [:minga_org, :minga_tools]
    assert state.feedback.notifications.items == []
  end

  test "a restarted installer's first word replaces the installs the old one left, so the Installing count clears" do
    ctx = start_editor("hello")
    jobs = [job(:minga_org, :compiling), job(:minga_tools, :waiting)]
    state = publish(ctx, hd(jobs), jobs)
    assert Feedback.installing_extensions(state.feedback) == [:minga_org, :minga_tools]

    send(ctx.editor, {:minga_event, :extension_install_changed, InstallChangedEvent.snapshot([])})
    state = editor_state(ctx)

    assert Feedback.installing_extensions(state.feedback) == []
    assert state.feedback.notifications.items == []
  end

  describe "a restarted installer while Show output is open" do
    test "a drawer on the old installer's attempt 2 shows the new installer's attempt 1" do
      ctx = start_editor("hello")
      old = make_ref()
      new = make_ref()
      open_drawer(ctx, :minga_org, {old, 2}, 1, "old run\n")

      drawer = restart_installer(ctx, [job(:minga_org, :waiting, 0, nil, new)])
      assert drawer.offer != 1
      assert InstallOutputDrawer.lines(drawer) == []

      drawer = output(ctx, :minga_org, {new, 1}, 1, "new run\n")
      assert InstallOutputDrawer.lines(drawer) == [{1, "new run"}]

      # The old installer's last chunk, arriving late, is not mixed in.
      assert output(ctx, :minga_org, {old, 2}, 2, "old tail\n") == drawer
    end

    test "a drawer on the old installer's attempt 1 drops the old run's text and takes the new attempt 1 from its first chunk" do
      ctx = start_editor("hello")
      old = make_ref()
      new = make_ref()
      open_drawer(ctx, :minga_org, {old, 1}, 3, "a\nb\nc\n")

      restart_installer(ctx, [job(:minga_org, :waiting, 0, nil, new)])
      drawer = output(ctx, :minga_org, {new, 1}, 1, "fresh\n")
      assert InstallOutputDrawer.lines(drawer) == [{1, "fresh"}]

      assert output(ctx, :minga_org, {old, 1}, 4, "old tail\n") == drawer
    end

    test "with no install of the drawer's extension, the drawer ends the old run and keeps its lines" do
      ctx = start_editor("hello")
      old = make_ref()
      open_drawer(ctx, :minga_org, {old, 1}, 1, "a\nunfinished")

      drawer = restart_installer(ctx, [job(:minga_tools, :waiting, 0, nil, make_ref())])
      assert InstallOutputDrawer.lines(drawer) == [{1, "a"}, {2, "unfinished"}]
      assert drawer.offer == 1
    end
  end

  test "a failed install is a chip card with Retry and Show output on SPC ! keys, and no Messages button" do
    ctx = start_editor("hello")
    failed = job(:minga_org, :failed, 1, "Mix.install failed: {:failed_connect, []}")

    state = publish(ctx, failed, [failed])

    assert [card] = state.feedback.notifications.items

    assert %{
             id: "extension_install:minga_org",
             level: :error,
             title: "minga_org failed to install",
             body: "repo.hex.pm did not answer.",
             style: :chips,
             repeat_count: 1
           } = card

    assert [
             %{id: "retry", label: "Retry", key: "SPC ! r", letter: "r"},
             %{id: "show_output", label: "Show output", key: "SPC ! o", letter: "o"},
             %{id: "messages"}
           ] = card.actions

    [wire] = NotificationsBuilder.build(state.feedback.notifications).items
    assert wire.style == :chips
    assert Enum.map(wire.actions, & &1.id) == ["retry", "show_output"]

    # The same failure published again (another subscriber's event, say) does not stack a second card.
    assert [_one] = publish(ctx, failed, [failed]).feedback.notifications.items
  end

  test "a click on the failed install card, the view_messages command a chip card sends, opens Messages on its error" do
    ctx = start_editor("hello")
    entry = "minga_org failed to install: no matching version"

    # The card's entry reaches *Messages* through the log stream; seeding it keeps the test off that timing.
    Call.replace_state(ctx.editor, fn state ->
      update_in(state.render.message_store, &MessageStore.append(&1, entry, :error))
    end)

    failed = job(:minga_org, :failed, 1, "no matching version")
    publish(ctx, failed, [failed])

    # GTK and macOS send this for a click on a chip card's body, since the card has no Messages action on the wire.
    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "view_messages"}}})
    opened = editor_state(ctx)
    shell = opened.shell_runtime.state

    row = MessageStore.newest_matching(opened.render.message_store, :error, entry)

    assert is_integer(row)
    assert Drawers.showing?(TraditionalState.drawers(shell), :output)
    assert %{preset: :messages, selected_id: ^row} = shell.output
    assert opened.feedback.notifications.items == []
  end

  test "a retry that fails again shows the card with x2, and one that succeeds says so in the echo line" do
    ctx = start_editor("hello")
    first = job(:minga_org, :failed, 1, "no matching version")
    publish(ctx, first, [first])

    # Retry closes the card; the install's next failure brings it back counting both.
    Call.replace_state(
      ctx.editor,
      &Notifications.retire_extension_install_failure(&1, :minga_org)
    )

    waiting = job(:minga_org, :waiting, 1)
    publish(ctx, waiting, [waiting])

    second = job(:minga_org, :failed, 2, "no matching version")
    state = publish(ctx, second, [second])
    assert [%{repeat_count: 2, body: "no matching version"}] = state.feedback.notifications.items

    ready = job(:minga_org, :ready, 2)
    state = publish(ctx, ready, [ready])

    assert state.feedback.notifications.items == []
    assert state.shell_runtime.state.notice.message == "minga_org installed"
  end

  test "SPC ! and a letter run that action of the newest error card" do
    ctx = start_editor("hello")
    failed = job(:minga_org, :failed, 1, "no matching version")
    publish(ctx, failed, [failed])

    send_keys_sync(ctx, "<Space>!o")
    state = editor_state(ctx)

    # Show output ran: without a background install of minga_org in this VM, it says so.
    assert state.shell_runtime.state.notice.message =~ ~r/minga_org did not install|not running/
    assert state.feedback.notifications.items == []
  end

  test "SPC ! with a letter the newest card has no action for does nothing" do
    ctx = start_editor("hello")
    Call.replace_state(ctx.editor, &Notifications.report_failure(&1, "Save failed: :eacces"))

    send_keys_sync(ctx, "<Space>!r")

    assert [%{title: "Save failed"}] = editor_state(ctx).feedback.notifications.items
    assert buffer_content(ctx) == "hello"
  end

  test "the extensions drawer summarizes what is installing and what failed" do
    ctx = start_editor("hello")
    state = editor_state(ctx)

    jobs = [
      job(:a, :compiling),
      job(:b, :waiting),
      job(:c, :failed, 1),
      job(:d, :ready)
    ]

    drawer = ExtensionsDrawer.new(1, state.extension_surfaces.extension_registry, jobs)
    list = StructuredListBuilder.build_extensions(drawer, true)

    assert list.title == "Extensions"
    assert list.surface_id == :snapshot_drawer
    assert Bitwise.band(list.flags, 0x20) == 0
  end
end
