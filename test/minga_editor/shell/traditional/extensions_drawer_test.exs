defmodule MingaEditor.Shell.Traditional.ExtensionsDrawerTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Extension.InstallChangedEvent
  alias Minga.Extension.InstallJob
  alias MingaEditor.ExtensionInstallWorkflow
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.ExtensionsDrawerWorkflow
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

    send_gui_action(ctx, {:surface_action, 3, offer, "extension_browse_documented", 0})
    assert Buffer.content(active_window_buffer(ctx)) == content
    assert Buffer.read_only?(active_window_buffer(ctx))
  end

  test "filters, live refresh, and surface builder emit non-contiguous structured list on :install_output" do
    ctx = start_editor("hello")
    send_keys_sync(ctx, "<SPC>hel")
    state = editor_state(ctx)
    assert Drawers.showing?(ShellState.drawers(state.shell_runtime.state), :extensions)

    drawer = ExtensionsDrawerWorkflow.shown(state)
    list = StructuredListBuilder.build_extensions(drawer, true)
    assert list.surface_id == :install_output
    assert Bitwise.band(list.flags, 0x20) == 0
    assert list.title == "Extensions"

    assert Enum.map(list.controls, & &1.action_id) == [
             "filter_all",
             "filter_installing",
             "filter_failed",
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

    stale = ExtensionsDrawerWorkflow.click(state, offer + 1_000, "close", 0)
    assert ExtensionsDrawerWorkflow.focused?(stale)

    closed = ExtensionsDrawerWorkflow.click(stale, offer, "close", 0)
    refute ExtensionsDrawerWorkflow.focused?(closed)
  end
end
