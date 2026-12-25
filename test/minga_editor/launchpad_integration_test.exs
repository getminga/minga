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

    wait_until(ctx, fn state ->
      state.buffer_lifecycle.recent_cursors[canonical_a] == 11
    end)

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

  test "killing the last buffer via BufferSource with a lagging window.cursor preserves the live buffer line on Home",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "switcher-kill-project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule S.MixProject, do: nil\n")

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

    pre_close = editor_state(ctx)
    active_win = MingaEditor.Session.State.active_window_struct(pre_close.workspace)
    assert active_win.cursor == {0, 0}

    buf = pre_close.workspace.buffers.active
    item = %MingaEditor.UI.Picker.Item{id: {:buffer, buf}, label: "a.ex"}
    Call.replace_state(ctx.editor, &MingaEditor.UI.Picker.BufferSource.on_action(:kill, item, &1))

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

  test "opening a file symlink within the project preserves its known cursor line on Home after moving and closing",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "symlink-file-project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule Sym.MixProject, do: nil\n")

    lines = Enum.map_join(1..20, "\n", &"line_#{&1}")
    real_file = Path.join(root, "lib/real.ex")
    alias_file = Path.join(root, "alias.ex")
    File.write!(real_file, lines <> "\n")
    File.ln_s!(real_file, alias_file)

    {:ok, canonical_root} = Minga.Project.Root.canonical_path(root)
    canonical_real = Path.join(canonical_root, "lib/real.ex")
    canonical_alias = Path.join(canonical_root, "alias.ex")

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
    :ok = Minga.Project.SlowFileFind.complete(worker, {:ok, ["mix.exs", "lib/real.ex"]})

    ctx =
      start_editor("",
        empty: true,
        project_root: canonical_root,
        project_server: project,
        rendering: :disabled
      )

    :ok = MingaEditor.open_file(ctx.editor, canonical_alias)
    :ok = Minga.Project.record_file(project, canonical_alias)
    assert ["lib/real.ex"] = Minga.Project.recent_files(project)

    send_keys_sync(ctx, "12G")

    Call.replace_state(ctx.editor, &BufferManagement.execute(&1, :kill_buffer))

    state = editor_state(ctx)
    assert %Launchpad{} = state.workspace.launchpad
    assert state.buffer_lifecycle.recent_cursors[canonical_real] == 11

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
    assert [%{filename: "real.ex", line_hint: "Ln 12"}] = recent.items
  end

  test "diagnostics published under a file symlink URI appear on its canonical recent row on Home",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "symlink-diag-project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule DiagSym.MixProject, do: nil\n")

    real_file = Path.join(root, "lib/real.ex")
    alias_file = Path.join(root, "alias.ex")
    File.write!(real_file, "defmodule Real, do: nil\n")
    File.ln_s!(real_file, alias_file)

    {:ok, canonical_root} = Minga.Project.Root.canonical_path(root)
    canonical_alias = Path.join(canonical_root, "alias.ex")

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
    :ok = Minga.Project.SlowFileFind.complete(worker, {:ok, ["mix.exs", "lib/real.ex"]})

    source = {__MODULE__, self()}
    on_exit(fn -> Diagnostics.clear_source(source) end)

    ctx =
      start_editor("",
        empty: true,
        project_root: canonical_root,
        project_server: project,
        rendering: :disabled
      )

    :ok = MingaEditor.open_file(ctx.editor, canonical_alias)
    :ok = Minga.Project.record_file(project, canonical_alias)
    assert ["lib/real.ex"] = Minga.Project.recent_files(project)

    Diagnostics.publish(source, SyncServer.path_to_uri(canonical_alias), [
      %Diagnostic{
        range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 5},
        severity: :error,
        message: "alias error"
      }
    ])

    send_keys_sync(ctx, "<Space>ph")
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
    assert [%{filename: "real.ex", error_count: 1}] = recent.items
  end

  test "opening a symlink from Find File keeps canonical cursor and diagnostic indicators on its symlinked recent row",
       %{tmp_dir: tmp} do
    alias Minga.Project.Root
    alias MingaEditor.UI.Picker.FileSource
    alias MingaEditor.UI.Picker.Item
    alias MingaEditor.UI.Picker.ProjectFileCandidate

    root_dir = Path.join(tmp, "find-file-symlink")
    File.mkdir_p!(Path.join(root_dir, "lib"))
    File.write!(Path.join(root_dir, "mix.exs"), "defmodule FindSym.MixProject, do: nil\n")

    lines = Enum.map_join(1..20, "\n", &"line_#{&1}")
    real_file = Path.join(root_dir, "lib/real.ex")
    alias_file = Path.join(root_dir, "alias.ex")
    File.write!(real_file, lines <> "\n")
    File.ln_s!(real_file, alias_file)

    {:ok, canonical_root} = Root.canonical_path(root_dir)
    canonical_real = Path.join(canonical_root, "lib/real.ex")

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

    :ok =
      Minga.Project.SlowFileFind.complete(worker, {:ok, ["mix.exs", "alias.ex", "lib/real.ex"]})

    source = {__MODULE__, self()}
    on_exit(fn -> Diagnostics.clear_source(source) end)

    ctx =
      start_editor("",
        empty: true,
        project_root: canonical_root,
        project_server: project,
        rendering: :disabled
      )

    {:ok, root} = Root.directory(canonical_root)
    snapshot = Minga.Project.snapshot(project)
    {:ok, candidate} = ProjectFileCandidate.new(root, "alias.ex", snapshot.activation_id)
    item = %Item{id: candidate, label: "alias.ex"}

    Call.replace_state(ctx.editor, &FileSource.on_select(item, &1))
    assert ["alias.ex"] = Minga.Project.recent_files(project)

    send_keys_sync(ctx, "12G")

    Call.replace_state(ctx.editor, &BufferManagement.execute(&1, :kill_buffer))

    # Also test when cursor/diagnostic are keyed solely under the canonical target path.
    Call.replace_state(ctx.editor, fn s ->
      %{
        s
        | buffer_lifecycle: %{
            s.buffer_lifecycle
            | recent_cursors: %{canonical_real => 11},
              recent_cursor_order: [canonical_real]
          }
      }
    end)

    Diagnostics.publish(source, SyncServer.path_to_uri(canonical_real), [
      %Diagnostic{
        range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 5},
        severity: :error,
        message: "canonical error"
      }
    ])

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
    assert [%{filename: "alias.ex", line_hint: "Ln 12", error_count: 1}] = recent.items
  end

  test "opening Home does not wait on a stalled background buffer and still updates the active buffer line",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "stalled-bg")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule P.MixProject, do: nil\n")

    lines = Enum.map_join(1..20, "\n", &"line_#{&1}")
    file_a = Path.join(root, "lib/a.ex")
    file_b = Path.join(root, "lib/b.ex")
    File.write!(file_a, lines <> "\n")
    File.write!(file_b, lines <> "\n")
    {:ok, canonical_root} = Minga.Project.Root.canonical_path(root)
    canonical_a = Path.join(canonical_root, "lib/a.ex")
    canonical_b = Path.join(canonical_root, "lib/b.ex")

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
    :ok = Minga.Project.SlowFileFind.complete(worker, {:ok, ["mix.exs", "lib/a.ex", "lib/b.ex"]})

    ctx =
      start_editor("",
        empty: true,
        project_root: canonical_root,
        project_server: project,
        rendering: :disabled
      )

    :ok = MingaEditor.open_file(ctx.editor, canonical_b)
    bg_buffer = editor_state(ctx).workspace.buffers.active

    :ok = MingaEditor.open_file(ctx.editor, canonical_a)
    :ok = Minga.Project.record_file(project, canonical_a)
    _ = Minga.Project.recent_visits(project)

    send_keys_sync(ctx, "12G")

    :sys.suspend(bg_buffer)
    on_exit(fn -> if Process.alive?(bg_buffer), do: :sys.resume(bg_buffer) end)

    send_keys_sync(ctx, "<Space>ph")
    assert %Launchpad{} = editor_state(ctx).workspace.launchpad

    wait_until(ctx, fn state ->
      state.buffer_lifecycle.recent_cursors[canonical_a] == 11
    end)
  end

  test "named remote buffer cursor does not leak into local recent file line hints",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "remote-collision")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule P.MixProject, do: nil\n")

    lines = Enum.map_join(1..30, "\n", &"line_#{&1}")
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

    remote_buffer =
      start_supervised!(
        {BufferProcess, file_path: canonical_a, storage: {:remote, node(), canonical_a}},
        id: make_ref()
      )

    Minga.Buffer.move_to(remote_buffer, {24, 0})

    :ok = Minga.Project.record_file(project, canonical_a)
    _ = Minga.Project.recent_visits(project)

    Call.replace_state(ctx.editor, fn state ->
      state
      |> MingaEditor.Handlers.BufferRegistry.add_buffer(remote_buffer)
      |> put_in(
        [
          Access.key!(:workspace),
          Access.key!(:windows),
          Access.key!(:map),
          state.workspace.windows.active,
          Access.key!(:cursor)
        ],
        {24, 0}
      )
    end)

    send_keys_sync(ctx, "<Space>ph")
    state = editor_state(ctx)
    assert state.buffer_lifecycle.recent_cursors == %{}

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
    assert [%{filename: "a.ex", line_hint: ""}] = recent.items

    # Closing the named remote buffer must not leak its cursor into local recent_cursors either.
    Call.replace_state(ctx.editor, fn s ->
      %{active_id: nil, tabs: [%{id: tab_id} | _]} = s.shell_runtime.state.tab_bar

      s
      |> MingaEditor.TabWorkflow.switch(tab_id)
      |> BufferManagement.execute(:kill_buffer)
    end)

    assert editor_state(ctx).buffer_lifecycle.recent_cursors == %{}
  end

  test "closing the last buffer into Home while Git.Tracker has not yet processed buffer exit keeps live Home Git updates until Home closes",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "tracker-home-race")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule R.MixProject, do: nil\n")
    file_a = Path.join(root, "lib/a.ex")
    File.write!(file_a, "defmodule A, do: :ok\n")
    outside_file = Path.join(tmp, "scratch.txt")
    File.write!(outside_file, "outside\n")

    {:ok, canonical_root} = Minga.Project.Root.canonical_path(root)
    canonical_a = Path.join(canonical_root, "lib/a.ex")

    events_registry = :"home_tracker_race_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events_registry})
    tracker_table = :"home_tracker_race_table_#{System.unique_integer([:positive])}"

    Minga.Git.Stub.set_root(canonical_root, canonical_root)
    Minga.Git.Stub.set_branch(canonical_root, "main")
    Minga.Git.Stub.set_status(canonical_root, [])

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

    tracker =
      start_supervised!(
        {Minga.Git.Tracker,
         name: nil,
         events_registry: events_registry,
         registry_table: tracker_table,
         project_server: project}
      )

    on_exit(fn ->
      if pid = Minga.Git.Repo.lookup(canonical_root) do
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end

      Minga.Git.Stub.clear(canonical_root)
    end)

    ctx =
      start_editor("",
        empty: true,
        events_registry: events_registry,
        project_root: canonical_root,
        project_server: project,
        rendering: :disabled
      )

    :ok = MingaEditor.open_file(ctx.editor, canonical_a)
    :ok = Minga.Project.record_file(project, canonical_a)
    _ = Minga.Project.recent_visits(project)
    _ = :sys.get_state(tracker)

    repo_pid = Minga.Git.Repo.lookup(canonical_root)
    assert is_pid(repo_pid)
    :ok = Minga.Git.Repo.await_refresh(repo_pid)

    # Hold Tracker so Editor reads the resident snapshot and closes the buffer before Tracker handles :DOWN.
    :sys.suspend(tracker)
    Call.replace_state(ctx.editor, &BufferManagement.execute(&1, :kill_buffer))
    assert %Launchpad{git: %{branch: "main", changed: 0}} = editor_state(ctx).workspace.launchpad

    :sys.resume(tracker)
    _ = :sys.get_state(tracker)

    live_repo = Minga.Git.Repo.lookup(canonical_root)
    assert is_pid(live_repo)
    :ok = Minga.Git.Repo.await_refresh(live_repo)

    Minga.Git.Stub.set_branch(canonical_root, "feature")

    Minga.Git.Stub.set_status(canonical_root, [
      %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}
    ])

    Minga.Git.Repo.refresh(live_repo)
    :ok = Minga.Git.Repo.await_refresh(live_repo)

    state = editor_state(ctx)
    assert %Launchpad{git: %{branch: "feature", changed: 1}} = state.workspace.launchpad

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
    assert model.git_branch == "feature"
    assert model.git_changed_count == 1
    recent = Enum.find(model.sections, &(&1.id == :recent))
    assert [%{filename: "a.ex", git_status: "M"}] = recent.items

    # Leaving Home stops the untracked repo watcher cleanly.
    :ok = MingaEditor.open_file(ctx.editor, outside_file)
    _ = :sys.get_state(tracker)
    assert Minga.Git.Repo.lookup(canonical_root) == nil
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
