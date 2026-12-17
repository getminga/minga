defmodule MingaEditor.ExtensionInstallWorkflowTest do
  @moduledoc "Background extension installs in the editor: the Installing count, the failure card and its SPC ! keys, and the word after a retry."

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Extension.InstallChangedEvent
  alias Minga.Extension.InstallJob
  alias Minga.Test.Call
  alias MingaEditor.Handlers.Notifications
  alias MingaEditor.RenderModel.UI.NotificationsBuilder
  alias MingaEditor.State.Feedback
  alias MingaEditor.UI.Picker.ExtensionListSource

  defp job(name, stage, failures \\ 0, reason \\ nil) do
    %InstallJob{InstallJob.new(name, :hex) | stage: stage, failures: failures, reason: reason}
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

  test "the extensions list title counts what is installing and what failed" do
    assert ExtensionListSource.header([]) == "Extensions"

    assert ExtensionListSource.header([
             job(:a, :compiling),
             job(:b, :waiting),
             job(:c, :failed, 1),
             job(:d, :ready)
           ]) == "Extensions   ◌ 2 installing   ◆ 1 failed"
  end
end
