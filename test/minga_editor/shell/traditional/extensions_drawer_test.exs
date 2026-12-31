defmodule MingaEditor.Shell.Traditional.ExtensionsDrawerTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Extension.InstallChangedEvent
  alias Minga.Extension.InstallJob
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Protocol.Opcodes
  alias MingaEditor.Commands.Extensions, as: ExtensionCommands
  alias MingaEditor.ExtensionInstallWorkflow
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.ExtensionsDrawerWorkflow
  alias MingaEditor.Shell.Traditional.SnapshotDrawer
  alias MingaEditor.Shell.Traditional.State, as: ShellState

  test "empty installed list opens the same read-only documentation by Return and click" do
    ctx = start_editor("prior surface")
    send_keys_sync(ctx, "<SPC>hel")

    state = editor_state(ctx)
    assert ExtensionsDrawerWorkflow.focused?(state)
    drawer = ExtensionsDrawerWorkflow.shown(state)
    assert drawer.all_rows == []
    assert drawer.empty_selected == 0

    send_keys_sync(ctx, "j")
    assert ExtensionsDrawerWorkflow.shown(editor_state(ctx)).empty_selected == 1
    send_keys_sync(ctx, "k<Esc>")
    refute ExtensionsDrawerWorkflow.focused?(editor_state(ctx))
    assert active_window_buffer(ctx) == ctx.buffer

    send_keys_sync(ctx, "<SPC>hel<CR>")
    help = active_window_buffer(ctx)
    assert Buffer.buffer_name(help) == "*Help*"
    assert Buffer.read_only?(help)
    content = Buffer.content(help)
    assert content =~ "documented examples of optional extensions"
    assert content =~ "## Loading extensions"

    send_keys_sync(ctx, "q")
    assert active_window_buffer(ctx) == ctx.buffer
    send_keys_sync(ctx, "<SPC>hel")
    offer = ExtensionsDrawerWorkflow.shown(editor_state(ctx)).offer

    send_gui_action(ctx, {:surface_action, 8, offer, "extension_browse_documented", 0})
    assert Buffer.content(active_window_buffer(ctx)) == content
    assert Buffer.read_only?(active_window_buffer(ctx))
  end

  test "filters, live refresh, and surface builder emit non-contiguous structured list on :snapshot_drawer" do
    ctx = start_editor("hello")
    send_keys_sync(ctx, "<SPC>hel")
    state = editor_state(ctx)

    assert Drawers.showing?(
             ShellState.drawers(state.shell_runtime.state),
             {:snapshot, ExtensionsDrawerWorkflow}
           )

    drawer = ExtensionsDrawerWorkflow.shown(state)
    list = StructuredListBuilder.build_extensions(drawer, true)
    assert list.surface_id == :snapshot_drawer
    assert Bitwise.band(list.flags, 0x20) == 0
    assert list.title == "Extensions"

    assert Enum.map(list.controls, & &1.action_id) == [
             "output",
             "retry",
             "config",
             "close"
           ]

    job = %InstallJob{
      installer: make_ref(),
      name: :demo_ext,
      source: :hex,
      stage: :compiling,
      attempt: 1,
      failures: 0,
      reason: nil
    }

    event = %InstallChangedEvent{job: job, jobs: [job]}
    updated = ExtensionInstallWorkflow.changed(state, event)
    assert ExtensionsDrawerWorkflow.shown(updated).offer > drawer.offer
  end

  test "ignores stale close clicks from another offer on the shared surface_id" do
    ctx = start_editor("hello")
    send_keys_sync(ctx, "<SPC>hel")

    state = editor_state(ctx)
    offer = ExtensionsDrawerWorkflow.shown(state).offer

    stale = SnapshotDrawer.click(state, offer + 1_000, "close", 0)
    assert ExtensionsDrawerWorkflow.focused?(stale)

    closed = SnapshotDrawer.click(stale, offer, "close", 0)
    refute ExtensionsDrawerWorkflow.focused?(closed)
  end

  test "failed row Retry action uses retry_extension, decodes over wire, and dispatches retry" do
    ctx = start_editor("hello")
    registry = start_supervised!({ExtRegistry, name: nil})

    ExtRegistry.register_git(
      registry,
      :demo_failed,
      "https://example.com/demo_failed.git",
      []
    )

    failed_job = %InstallJob{
      installer: make_ref(),
      name: :demo_failed,
      source: :git,
      stage: :failed,
      attempt: 1,
      failures: 1,
      reason: "network timeout"
    }

    event = %InstallChangedEvent{job: failed_job, jobs: [failed_job]}

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      state = %{
        state
        | extension_surfaces: %{state.extension_surfaces | extension_registry: registry}
      }

      ExtensionInstallWorkflow.changed(state, event)
    end)

    send_keys_sync(ctx, "<SPC>hel")
    drawer = ExtensionsDrawerWorkflow.shown(editor_state(ctx))
    list = StructuredListBuilder.build_extensions(drawer, true)
    assert [header, row] = list.rows
    assert header.title == "Failed"
    assert Bitwise.band(header.flags, 0x80) != 0
    assert row.id > 0

    assert Enum.map(row.actions, & &1.action_id) == ["retry_extension", "output"]

    gui_action = Opcodes.gui_action()
    surface_action = Opcodes.gui_action_surface_action()
    action_id = "retry_extension"

    payload =
      <<gui_action, surface_action, 8::8, drawer.offer::64, byte_size(action_id)::8,
        action_id::binary, row.id::64>>

    assert {:ok, {:gui_action, {:surface_action, 8, offer, "retry_extension", row_id} = action}} =
             Protocol.decode_event(payload)

    assert offer == drawer.offer
    assert row_id == row.id

    send_gui_action(ctx, action)

    assert editor_state(ctx).shell_runtime.state.notice.message ==
             "demo_failed is not waiting for a retry"

    # The toolbar retry action still uses row_id 0 on the shared surface.
    toolbar_payload =
      <<gui_action, surface_action, 8::8, drawer.offer::64, 5::8, "retry", 0::64>>

    assert {:ok, {:gui_action, {:surface_action, 8, ^offer, "retry", 0}}} =
             Protocol.decode_event(toolbar_payload)

    # The generic codec accepts the packet, but the offer does not bind the toolbar action to a row.
    stale_retry_payload =
      <<gui_action, surface_action, 8::8, drawer.offer::64, 5::8, "retry", row.id::64>>

    assert {:ok, {:gui_action, rejected}} = Protocol.decode_event(stale_retry_payload)
    notice = editor_state(ctx).shell_runtime.state.notice
    send_gui_action(ctx, rejected)
    assert editor_state(ctx).shell_runtime.state.notice == notice
  end

  test "selection renews the toolbar offer only when it changes an authorized extension" do
    ctx = start_editor("hello")
    registry = start_supervised!({ExtRegistry, name: nil})

    for name <- [:demo_first, :demo_second] do
      ExtRegistry.register_hex(registry, name, Atom.to_string(name), version: "~> 1.0")
    end

    for name <- [:demo_ready, :demo_ready_other] do
      ExtRegistry.register_module(registry, name, __MODULE__, [])
    end

    [first_job | _] =
      jobs =
      for name <- [:demo_first, :demo_second] do
        %InstallJob{
          installer: make_ref(),
          name: name,
          source: :hex,
          stage: :failed,
          attempt: 1,
          failures: 1,
          reason: "network timeout"
        }
      end

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      state = %{
        state
        | extension_surfaces: %{state.extension_surfaces | extension_registry: registry}
      }

      ExtensionInstallWorkflow.changed(state, %InstallChangedEvent{job: first_job, jobs: jobs})
    end)

    send_keys_sync(ctx, "<SPC>hel")

    assert %{selected: :demo_first, offer: first_offer} =
             ExtensionsDrawerWorkflow.shown(editor_state(ctx))

    send_keys_sync(ctx, "j")
    st = editor_state(ctx)
    assert %{selected: :demo_second, offer: second_offer} = ExtensionsDrawerWorkflow.shown(st)
    assert second_offer > first_offer

    for action <- ["retry", "output"] do
      notice = editor_state(ctx).shell_runtime.state.notice
      send_gui_action_sync(ctx, {:surface_action, 8, first_offer, action, 0})
      assert editor_state(ctx).shell_runtime.state.notice == notice
      assert ExtensionsDrawerWorkflow.focused?(editor_state(ctx))
    end

    send_gui_action_sync(ctx, {:surface_action, 8, second_offer, "retry", 0})

    assert editor_state(ctx).shell_runtime.state.notice.message ==
             "demo_second is not waiting for a retry"

    send_keys_sync(ctx, "j")
    ready = ExtensionsDrawerWorkflow.shown(editor_state(ctx))
    assert ready.selected == :demo_ready
    assert ready.offer > second_offer

    controls = StructuredListBuilder.build_extensions(ready, true).controls

    for action <- ["retry", "output"] do
      control = Enum.find(controls, &(&1.action_id == action))

      assert Bitwise.band(control.flags, Minga.RenderModel.UI.StructuredList.control_disabled()) !=
               0
    end

    send_keys_sync(ctx, "j")

    assert %{selected: :demo_ready_other, offer: offer} =
             ExtensionsDrawerWorkflow.shown(editor_state(ctx))

    assert offer == ready.offer
  end

  test "installed non-built-in extensions expose inline Update action and u shortcut while built-in and installing do not" do
    ctx = start_editor("hello")
    registry = start_supervised!({ExtRegistry, name: nil})

    ExtRegistry.register_git(registry, :demo_git, "https://example.com/demo_git.git", [])
    ExtRegistry.register_module(registry, :demo_builtin, __MODULE__, [])

    ExtRegistry.register_hex(registry, :demo_installing, "demo_installing", version: "~> 1.0")

    installing_job = %InstallJob{
      installer: make_ref(),
      name: :demo_installing,
      source: :hex,
      stage: :downloading,
      attempt: 1,
      failures: 0,
      reason: nil
    }

    event = %InstallChangedEvent{job: installing_job, jobs: [installing_job]}

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      state = %{
        state
        | extension_surfaces: %{state.extension_surfaces | extension_registry: registry}
      }

      ExtensionInstallWorkflow.changed(state, event)
    end)

    send_keys_sync(ctx, "<SPC>hel")
    drawer = ExtensionsDrawerWorkflow.shown(editor_state(ctx))

    installing_row = Enum.find(drawer.rows, &(&1.name == :demo_installing))
    git_row = Enum.find(drawer.rows, &(&1.name == :demo_git))
    builtin_row = Enum.find(drawer.rows, &(&1.name == :demo_builtin))

    refute Enum.any?(installing_row.actions, fn {_l, id} -> id == "update_extension" end)

    assert Enum.any?(git_row.actions, fn {l, id} -> l == "Update" and id == "update_extension" end)

    refute Enum.any?(builtin_row.actions, fn {_l, id} -> id == "update_extension" end)

    # First selected row is :demo_installing, so `u` refuses to update while installing and keeps focus.
    send_keys_sync(ctx, "u")
    assert editor_state(ctx).shell_runtime.state.notice.message =~ "not ready for update"
    assert ExtensionsDrawerWorkflow.focused?(editor_state(ctx))

    # The offer does not advertise Update on the built-in row.
    send_gui_action(
      ctx,
      {:surface_action, 8, drawer.offer, "update_extension", builtin_row.id}
    )

    assert editor_state(ctx).shell_runtime.state.notice.message =~ "not ready for update"
    assert ExtensionsDrawerWorkflow.focused?(editor_state(ctx))

    # Pressing `u` on :demo_git releases drawer focus so update confirmation opens right away.
    send_keys_sync(ctx, "j")
    assert ExtensionsDrawerWorkflow.shown(editor_state(ctx)).selected == :demo_git
    send_keys_sync(ctx, "u")

    after_u = editor_state(ctx)
    assert after_u.shell_runtime.state.notice.message == "Checking demo_git for updates..."
    refute ExtensionsDrawerWorkflow.focused?(after_u)

    update_entry = %{name: :demo_git, source: :git, old_ref: "aaa", new_ref: "bbb"}
    confirmed = ExtensionCommands.offer_updates(after_u, [update_entry])

    assert confirmed.workspace.editing.mode == :extension_confirm

    assert %Minga.Mode.ExtensionConfirmState{updates: [^update_entry]} =
             confirmed.workspace.editing.mode_state
  end
end
