defmodule MingaEditor.LaunchpadIntegrationTest do
  @moduledoc """
  Thin integration coverage for entering the zero-buffer launchpad.

  Launchpad state transitions and activation behavior are covered directly by command and state tests.
  """

  use Minga.Test.EditorCase, async: true

  @moduletag :tmp_dir

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.LSP.SyncServer
  alias Minga.Test.Call
  alias MingaEditor.Agent.FileChange
  alias MingaEditor.Agent.FileEventWorkflow
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.PinWorkflow
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.Startup
  alias MingaEditor.State.Launchpad

  test "killing the last buffer enters the launchpad with zero buffers", %{tmp_dir: tmp} do
    {:ok, buffer} = BufferProcess.start_link(content: "only buffer")
    state = initial_state(buffer, tmp)

    state = BufferManagement.execute(state, :kill_buffer)

    assert state.workspace.buffers.active == nil
    assert state.workspace.buffers.list == []
    assert %Launchpad{} = state.workspace.launchpad

    assert MingaEditor.Session.State.active_window_struct(state.workspace).content ==
             {:empty, :semantic}
  end

  test "Home shows live git, location, pin, edit, and diagnostic details from production editor state",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule P.MixProject, do: nil\n")

    lines = Enum.map_join(1..20, "\n", &"line_#{&1}")
    file_a = Path.join(root, "lib/a.ex")
    File.write!(file_a, lines <> "\n")
    {:ok, canonical_root} = Minga.Project.Root.canonical_path(root)
    canonical_a = Path.join(canonical_root, "lib/a.ex")

    Minga.Git.Stub.set_root(canonical_root, canonical_root)
    Minga.Git.Stub.set_branch(canonical_root, "main")

    Minga.Git.Stub.set_status(canonical_root, [
      %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}
    ])

    {:ok, repo_pid} = Minga.Git.Repo.ensure_started(canonical_root)
    :ok = Minga.Git.Repo.await_refresh(repo_pid)

    source = {__MODULE__, self()}
    uri_a = SyncServer.path_to_uri(canonical_a)

    on_exit(fn ->
      if pid = Minga.Git.Repo.lookup(canonical_root) do
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end

      Minga.Git.Stub.clear(canonical_root)
      Diagnostics.clear_source(source)
    end)

    Diagnostics.publish(source, uri_a, [
      %Diagnostic{
        range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 4},
        severity: :error,
        message: "boom"
      }
    ])

    project =
      start_supervised!(
        {Minga.Project,
         name: nil,
         subscribe: false,
         command_frecency: %{},
         startup_directory: canonical_root,
         file_find_module: Minga.Project.SlowFileFind},
        id: make_ref()
      )

    %{rebuild_pid: worker} = Call.state(project)
    :ok = Minga.Project.SlowFileFind.complete(worker, {:ok, ["mix.exs", "lib/a.ex"]})

    ctx =
      start_editor("",
        empty: true,
        project_root: canonical_root,
        project_server: project,
        rendering: :disabled
      )

    :ok = MingaEditor.open_file(ctx.editor, canonical_a)
    :ok = Minga.Project.record_file(project, canonical_a)
    _ = Minga.Project.recent_visits(project)

    send_keys_sync(ctx, "12G")

    Call.replace_state(ctx.editor, fn state ->
      state
      |> PinWorkflow.toggle(canonical_a)
      |> FileEventWorkflow.changed(%FileChange{
        path: "lib/a.ex",
        before_content: lines,
        after_content: lines <> "\n# edited",
        tool_call_id: "tc-home-1",
        tool_name: "write_file"
      })
    end)

    send_keys_sync(ctx, "<Space>ph")

    state = editor_state(ctx)
    assert %Launchpad{overrides: %{}} = state.workspace.launchpad

    input = Input.from_editor_state(state)

    build_ctx = %MingaEditor.Frontend.Emit.Context{
      intent: input.intent,
      workspace: input.workspace,
      windows: input.windows,
      layout: input.layout,
      font_registry: input.font_registry,
      title: "Minga"
    }

    model = EmptyStateBuilder.build(build_ctx)
    recent = Enum.find(model.sections, &(&1.id == :recent))

    assert [
             %{
               filename: "a.ex",
               git_status: "M",
               line_hint: "Ln 12",
               pinned?: true,
               minga_edit?: true,
               error_count: 1
             }
           ] = recent.items
  end

  test "closing a buffer whose window.cursor lags Buffer.cursor preserves the live buffer line on Home",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule P.MixProject, do: nil\n")

    lines = Enum.map_join(1..20, "\n", &"line_#{&1}")
    file_a = Path.join(root, "lib/a.ex")
    File.write!(file_a, lines <> "\n")
    {:ok, canonical_root} = Minga.Project.Root.canonical_path(root)
    canonical_a = Path.join(canonical_root, "lib/a.ex")

    project =
      start_supervised!(
        {Minga.Project,
         name: nil,
         subscribe: false,
         command_frecency: %{},
         startup_directory: canonical_root,
         file_find_module: Minga.Project.SlowFileFind},
        id: make_ref()
      )

    %{rebuild_pid: worker} = Call.state(project)
    :ok = Minga.Project.SlowFileFind.complete(worker, {:ok, ["mix.exs", "lib/a.ex"]})

    ctx =
      start_editor("",
        empty: true,
        project_root: canonical_root,
        project_server: project,
        rendering: :disabled
      )

    :ok = MingaEditor.open_file(ctx.editor, canonical_a)
    :ok = Minga.Project.record_file(project, canonical_a)
    _ = Minga.Project.recent_visits(project)

    send_keys_sync(ctx, "12G")

    # Confirm window.cursor still lags at {0, 0} while Buffer.cursor is at line 11.
    pre_close = editor_state(ctx)
    active_win = MingaEditor.Session.State.active_window_struct(pre_close.workspace)
    assert active_win.cursor == {0, 0}

    Call.replace_state(ctx.editor, &BufferManagement.execute(&1, :kill_buffer))

    state = editor_state(ctx)
    assert %Launchpad{} = state.workspace.launchpad

    input = Input.from_editor_state(state)

    build_ctx = %MingaEditor.Frontend.Emit.Context{
      intent: input.intent,
      workspace: input.workspace,
      windows: input.windows,
      layout: input.layout,
      font_registry: input.font_registry,
      title: "Minga"
    }

    model = EmptyStateBuilder.build(build_ctx)
    recent = Enum.find(model.sections, &(&1.id == :recent))
    assert [%{filename: "a.ex", line_hint: "Ln 12"}] = recent.items
  end

  defp initial_state(buffer, tmp) do
    {:ok, options} = Options.start_link(name: nil)

    Startup.build_initial_state(
      port_manager: nil,
      options_server: options,
      buffer: buffer,
      width: 60,
      height: 20,
      editing_model: :vim,
      session_dir: Path.join(tmp, "empty-sessions")
    )
  end
end
