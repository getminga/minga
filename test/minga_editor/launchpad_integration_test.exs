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

  defmodule StaleOnResolveProxy do
    @moduledoc false
    use GenServer

    @spec start_link({pid(), pid()}) :: GenServer.on_start()
    def start_link({target, notify}) do
      GenServer.start_link(__MODULE__, {target, notify})
    end

    @impl true
    @spec init({pid(), pid()}) :: {:ok, %{target: pid(), notify: pid(), edited?: boolean()}}
    def init({target, notify}) do
      {:ok, %{target: target, notify: notify, edited?: false}}
    end

    @impl true
    @spec handle_call(term(), GenServer.from(), map()) :: {:reply, term(), map()}
    def handle_call(
          {:resolve_utf16_position_if_snapshot, _identity, _line, _col} = call,
          _from,
          %{target: target, notify: notify, edited?: false} = state
        ) do
      reply = GenServer.call(target, call)
      :ok = Minga.Buffer.insert_text(target, "!")
      send(notify, {:stale_on_resolve, self()})
      {:reply, reply, %{state | edited?: true}}
    end

    def handle_call(call, _from, %{target: target} = state) do
      {:reply, GenServer.call(target, call), state}
    end
  end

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
    live_ref = Process.monitor(live_repo)
    :ok = MingaEditor.open_file(ctx.editor, outside_file)
    assert_receive {:DOWN, ^live_ref, :process, ^live_repo, _reason}
  end

  test "opening File tree from Project Home keeps its Git.Repo alive and updated after opening an outside file until File tree closes",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "tree-watch-project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule T.MixProject, do: nil\n")
    file_a = Path.join(root, "lib/a.ex")
    File.write!(file_a, "defmodule A, do: :ok\n")
    outside_file = Path.join(tmp, "outside.txt")
    File.write!(outside_file, "outside\n")

    {:ok, canonical_root} = Minga.Project.Root.canonical_path(root)

    events_registry = :"tree_watch_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events_registry})
    tracker_table = :"tree_watch_table_#{System.unique_integer([:positive])}"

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

    Minga.Events.subscribe(:git_status_changed, events_registry)
    Minga.Events.subscribe(:home_git_watched, events_registry)

    ctx =
      start_editor("",
        empty: true,
        events_registry: events_registry,
        project_root: canonical_root,
        project_server: project,
        rendering: :disabled
      )

    assert_receive {:minga_event, :home_git_watched,
                    %Minga.Events.HomeGitWatchedEvent{
                      mode: :add,
                      repos: [{^canonical_root, _}]
                    }}

    assert_receive {:minga_event, :git_status_changed,
                    %Minga.Events.GitStatusEvent{git_root: ^canonical_root, branch: "main"}}

    _ = :sys.get_state(tracker)
    assert is_pid(Minga.Git.Repo.lookup(canonical_root))

    # Open the file tree while on Project Home and let its opening scan settle before leaving Home.
    Call.replace_state(ctx.editor, &MingaEditor.Commands.FileTree.toggle/1)

    wait_until(ctx, fn state ->
      MingaEditor.State.FileTree.status(state.workspace.file_tree) == :ready and
        match?({:idle, _}, state.workspace.file_tree.refresh.phase)
    end)

    _ = :sys.get_state(tracker)

    :ok = MingaEditor.open_file(ctx.editor, outside_file)
    _ = :sys.get_state(tracker)

    live_repo = Minga.Git.Repo.lookup(canonical_root)
    assert is_pid(live_repo)
    repo_ref = Process.monitor(live_repo)

    Minga.Git.Stub.set_status(canonical_root, [
      %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}
    ])

    Minga.Git.Repo.refresh(live_repo)
    :ok = Minga.Git.Repo.await_refresh(live_repo)

    state = editor_state(ctx)
    tree = MingaEditor.State.FileTree.tree(state.workspace.file_tree)
    assert tree != nil
    assert tree.git_status[Path.join(canonical_root, "lib/a.ex")] == :modified

    # Closing the file tree releases the repo watch when no buffer holds it.
    Call.replace_state(ctx.editor, &MingaEditor.Commands.FileTree.close/1)
    assert_receive {:DOWN, ^repo_ref, :process, ^live_repo, _reason}
    assert Minga.Git.Repo.lookup(canonical_root) == nil
  end

  test "rejected staged tab switch keeps Home Git watch alive while Home split releases it",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "staged-and-split-project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule S.MixProject, do: nil\n")
    file_a = Path.join(root, "lib/a.ex")
    File.write!(file_a, "defmodule A, do: :ok\n")
    outside_file = Path.join(tmp, "outside_split.txt")
    File.write!(outside_file, "outside\n")

    {:ok, canonical_root} = Minga.Project.Root.canonical_path(root)
    {:ok, canonical_outside} = Minga.Project.Root.canonical_path(outside_file)

    events_registry = :"staged_split_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events_registry})
    tracker_table = :"staged_split_table_#{System.unique_integer([:positive])}"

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

    Minga.Events.subscribe(:home_git_watched, events_registry)

    ctx =
      start_editor("",
        empty: true,
        events_registry: events_registry,
        project_root: canonical_root,
        project_server: project,
        rendering: :disabled
      )

    assert %Launchpad{snapshot_ref: startup_ref} = editor_state(ctx).workspace.launchpad

    assert_receive {:minga_event, :home_git_watched,
                    %Minga.Events.HomeGitWatchedEvent{
                      ref: ^startup_ref,
                      mode: :add,
                      repos: [{^canonical_root, _}]
                    }}

    await_tracker_watch(tracker, ctx.editor, :home, startup_ref, canonical_root)

    init_repo = Minga.Git.Repo.lookup(canonical_root)
    assert is_pid(init_repo)
    init_ref = Process.monitor(init_repo)

    # Open an outside file so a buffer is available behind Home without holding canonical_root.
    :ok = MingaEditor.open_file(ctx.editor, canonical_outside)
    assert_receive {:DOWN, ^init_ref, :process, ^init_repo, _reason}

    outside_buf = editor_state(ctx).workspace.buffers.active
    assert is_pid(outside_buf)
    proxy_buf = start_supervised!({StaleOnResolveProxy, {outside_buf, self()}})

    Call.replace_state(ctx.editor, fn s ->
      {id, window} = MingaEditor.State.Windows.find_by_buffer(s.workspace.windows, outside_buf)
      replaced_window = MingaEditor.Window.show_buffer(window, proxy_buf)

      buffers =
        s.workspace.buffers
        |> MingaEditor.State.Buffers.add_background(proxy_buf)
        |> MingaEditor.State.Buffers.switch_to_pid(proxy_buf)

      workspace =
        s.workspace
        |> MingaEditor.Session.State.replace_window(id, replaced_window)
        |> MingaEditor.Session.State.set_buffers(buffers)

      MingaEditor.TabWorkflow.leave_to_home(%{s | workspace: workspace})
    end)

    state = editor_state(ctx)
    assert %Launchpad{snapshot_ref: home_ref} = state.workspace.launchpad

    assert_receive {:minga_event, :home_git_watched,
                    %Minga.Events.HomeGitWatchedEvent{
                      ref: ^home_ref,
                      mode: :add,
                      repos: [{^canonical_root, _}]
                    }}

    await_tracker_watch(tracker, ctx.editor, :home, home_ref, canonical_root)

    repo_pid = Minga.Git.Repo.lookup(canonical_root)
    assert is_pid(repo_pid)
    repo_ref = Process.monitor(repo_pid)

    scope_id = "test-scope"
    {:ok, snapshot} = MingaEditor.Control.Inspect.inspect(state, scope_id)
    [tab1 | _] = snapshot["authoritative"]["tabs"]
    [pane1 | _] = tab1["panes"]

    valid_goto = %MingaEditor.Control.Command{
      kind: :goto_location,
      tab_id: tab1["id"],
      pane_id: pane1["id"],
      target_token: String.to_integer(pane1["target_token"]),
      buffer_id: String.to_integer(pane1["buffer"]["id"]),
      buffer_revision: pane1["buffer"]["revision"],
      buffer_sequence: pane1["buffer"]["sequence"],
      line: 1,
      column: 0
    }

    test_pid = self()

    # Run inside ctx.editor with a valid snapshot so Navigate.apply executes TabWorkflow.stage_switch
    # before conditional move fails on the interleaved buffer edit.
    Call.replace_state(ctx.editor, fn s ->
      result = MingaEditor.Control.Navigate.apply(s, scope_id, valid_goto)
      send(test_pid, {:navigate_result, result})
      s
    end)

    assert_receive {:stale_on_resolve, ^proxy_buf}
    assert_receive {:navigate_result, {:error, :stale_revision}}

    assert %{ref: ^home_ref, repos: %{^canonical_root => _}} =
             :sys.get_state(tracker).home_watches[{ctx.editor, :home}]

    assert is_pid(Minga.Git.Repo.lookup(canonical_root))

    # Splitting Home materializes the pane and clears Launchpad, so it must release Home's watch.
    Call.replace_state(ctx.editor, fn s ->
      tab = Enum.find(s.shell_runtime.state.tab_bar.tabs, &(&1.id == tab1["id"]))

      buffers =
        MingaEditor.State.Buffers.add_background(s.workspace.buffers, tab.context.buffers.active)

      s = %{s | workspace: MingaEditor.Session.State.set_buffers(s.workspace, buffers)}
      MingaEditor.Commands.Movement.execute(s, :split_vertical)
    end)

    assert_receive {:DOWN, ^repo_ref, :process, ^repo_pid, _reason}
    assert editor_state(ctx).workspace.launchpad == nil
    assert Minga.Git.Repo.lookup(canonical_root) == nil
  end

  test "Outside Home acquires a Git watch and live branch/count for a visible recent project whose Git.Repo was stopped",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "outside-recent-project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule O.MixProject, do: nil\n")
    file_a = Path.join(root, "lib/a.ex")
    File.write!(file_a, "defmodule A, do: :ok\n")

    {:ok, canonical_root} = Minga.Project.Root.canonical_path(root)

    events_registry = :"outside_project_watch_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events_registry})
    tracker_table = :"outside_project_watch_table_#{System.unique_integer([:positive])}"

    Minga.Git.Stub.set_root(canonical_root, canonical_root)
    Minga.Git.Stub.set_branch(canonical_root, "develop")

    Minga.Git.Stub.set_status(canonical_root, [
      %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}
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

    # Confirm no Git.Repo is running when Outside Home opens with canonical_root as a recent project.
    assert Minga.Git.Repo.lookup(canonical_root) == nil

    Minga.Events.subscribe(:git_status_changed, events_registry)
    Minga.Events.subscribe(:home_git_watched, events_registry)

    home =
      Launchpad.new(
        place: :outside,
        project_root: nil,
        projects: [canonical_root],
        recents: [],
        events_registry: events_registry
      )

    assert_receive {:minga_event, :home_git_watched,
                    %Minga.Events.HomeGitWatchedEvent{mode: :add, repos: [{^canonical_root, _}]}}

    assert_receive {:minga_event, :git_status_changed,
                    %Minga.Events.GitStatusEvent{
                      git_root: ^canonical_root,
                      branch: "develop",
                      entries: [%Minga.Git.StatusEntry{path: "lib/a.ex"}]
                    } = event}

    flush_state = :sys.get_state(tracker)
    assert map_size(flush_state.home_watches) == 1
    repo_pid = Minga.Git.Repo.lookup(canonical_root)
    assert is_pid(repo_pid)
    repo_ref = Process.monitor(repo_pid)

    updated = Launchpad.accept_git(home, event)
    assert updated.project_git[canonical_root] == %{branch: "develop", changed: 1}

    :ok = Launchpad.maybe_release_git_watches(updated, nil, events_registry)
    assert_receive {:DOWN, ^repo_ref, :process, ^repo_pid, _reason}
    assert Minga.Git.Repo.lookup(canonical_root) == nil
  end

  test "Outside Home refreshes an existing recent project whose resident snapshot is incomplete",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "outside-incomplete-project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule Inc.MixProject, do: nil\n")
    File.write!(Path.join(root, "lib/a.ex"), "defmodule A, do: :ok\n")

    {:ok, canonical_root} = Minga.Project.Root.canonical_path(root)

    events_registry = :"outside_incomplete_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events_registry})
    tracker_table = :"outside_incomplete_table_#{System.unique_integer([:positive])}"

    Minga.Git.Stub.set_root(canonical_root, canonical_root)
    Minga.Git.Stub.set_branch(canonical_root, "feature/incomplete")
    Minga.Git.Stub.set_status_error(canonical_root, "status failed once")

    {:ok, repo_pid} =
      Minga.Git.Repo.ensure_started(canonical_root, canonical_root, events_registry)

    :ok = Minga.Git.Repo.await_refresh(repo_pid)
    assert %{entries_complete?: false} = Minga.Git.Repo.status_snapshot(repo_pid)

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

    Minga.Git.Stub.set_status(canonical_root, [
      %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}
    ])

    Minga.Events.subscribe(:git_status_changed, events_registry)
    Minga.Events.subscribe(:home_git_watched, events_registry)

    home =
      Launchpad.new(
        place: :outside,
        project_root: nil,
        projects: [canonical_root],
        recents: [],
        events_registry: events_registry
      )

    assert home.project_git[canonical_root] == %{branch: "feature/incomplete", changed: nil}

    base = MingaEditor.RenderPipeline.TestHelpers.base_state()
    base = %{base | workspace: MingaEditor.Session.State.set_launchpad(base.workspace, home)}
    input = Input.from_editor_state(base)

    build_ctx = %MingaEditor.Frontend.Emit.Context{
      intent: input.intent,
      workspace: input.workspace,
      windows: %MingaEditor.State.Windows{
        active: 1,
        map: %{1 => MingaEditor.Window.new_empty_state(1, 24, 80)},
        tree: {:leaf, 1}
      },
      layout: input.layout,
      font_registry: input.font_registry,
      title: "Minga"
    }

    incomplete_model = EmptyStateBuilder.build(build_ctx)
    projects_section = Enum.find(incomplete_model.sections, &(&1.id == :projects))
    assert [%{branch: "feature/incomplete", changed_count: 0}] = projects_section.items

    assert_receive {:minga_event, :home_git_watched,
                    %Minga.Events.HomeGitWatchedEvent{mode: :add, repos: [{^canonical_root, _}]}}

    assert_receive {:minga_event, :git_status_changed,
                    %Minga.Events.GitStatusEvent{
                      git_root: ^canonical_root,
                      branch: "feature/incomplete",
                      entries_complete?: true,
                      entries: [%Minga.Git.StatusEntry{path: "lib/a.ex"}]
                    } = event}

    assert map_size(:sys.get_state(tracker).home_watches) == 1
    updated = Launchpad.accept_git(home, event)
    assert updated.project_git[canonical_root] == %{branch: "feature/incomplete", changed: 1}
  end

  test "Folder Home and nested repo recent files refresh an incomplete resident snapshot and restore badges",
       %{tmp_dir: tmp} do
    repo_root = Path.join(tmp, "folder-incomplete-repo")
    docs_dir = Path.join(repo_root, "docs")
    nested_repo = Path.join(repo_root, "nested")
    File.mkdir_p!(docs_dir)
    File.mkdir_p!(Path.join(nested_repo, ".git"))
    File.mkdir_p!(Path.join(nested_repo, "lib"))
    doc_file = Path.join(docs_dir, "guide.md")
    nested_file = Path.join(nested_repo, "lib/item.ex")
    File.write!(doc_file, "# Guide\n")
    File.write!(nested_file, "defmodule Item, do: :ok\n")

    {:ok, canonical_repo} = Minga.Project.Root.canonical_path(repo_root)
    {:ok, canonical_docs} = Minga.Project.Root.canonical_path(docs_dir)
    {:ok, canonical_nested} = Minga.Project.Root.canonical_path(nested_repo)
    {:ok, canonical_doc_file} = Minga.Project.Root.canonical_path(doc_file)
    {:ok, canonical_nested_file} = Minga.Project.Root.canonical_path(nested_file)

    events_registry = :"folder_incomplete_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events_registry})
    tracker_table = :"folder_incomplete_table_#{System.unique_integer([:positive])}"

    Minga.Git.Stub.set_root(canonical_repo, canonical_repo)
    Minga.Git.Stub.set_root(canonical_docs, canonical_repo)
    Minga.Git.Stub.set_branch(canonical_repo, "main")
    Minga.Git.Stub.set_status_error(canonical_repo, "parent status failed once")

    Minga.Git.Stub.set_root(canonical_nested, canonical_nested)
    Minga.Git.Stub.set_branch(canonical_nested, "topic")
    Minga.Git.Stub.set_status_error(canonical_nested, "nested status failed once")

    {:ok, parent_pid} =
      Minga.Git.Repo.ensure_started(canonical_repo, canonical_docs, events_registry)

    {:ok, nested_pid} =
      Minga.Git.Repo.ensure_started(canonical_nested, canonical_nested, events_registry)

    :ok = Minga.Git.Repo.await_refresh(parent_pid)
    :ok = Minga.Git.Repo.await_refresh(nested_pid)
    assert %{entries_complete?: false} = Minga.Git.Repo.status_snapshot(parent_pid)
    assert %{entries_complete?: false} = Minga.Git.Repo.status_snapshot(nested_pid)

    project =
      start_supervised!(
        {Minga.Project,
         name: nil,
         subscribe: false,
         command_frecency: %{},
         startup_directory: canonical_docs,
         file_find_module: Minga.Project.SlowFileFind},
        id: make_ref()
      )

    tracker =
      start_supervised!(
        {Minga.Git.Tracker,
         name: nil,
         events_registry: events_registry,
         registry_table: tracker_table,
         project_server: project}
      )

    on_exit(fn ->
      for root <- [canonical_nested, canonical_repo] do
        if pid = Minga.Git.Repo.lookup(root) do
          DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        end

        Minga.Git.Stub.clear(root)
      end

      Minga.Git.Stub.clear(canonical_docs)
    end)

    Minga.Git.Stub.set_status(canonical_repo, [
      %Minga.Git.StatusEntry{path: "docs/guide.md", status: :modified, staged: false}
    ])

    Minga.Git.Stub.set_status(canonical_nested, [
      %Minga.Git.StatusEntry{path: "lib/item.ex", status: :modified, staged: false}
    ])

    Minga.Events.subscribe(:git_status_changed, events_registry)

    home =
      Launchpad.new(
        place: :folder,
        project_root: canonical_docs,
        projects: [],
        recents: [canonical_doc_file, canonical_nested_file],
        events_registry: events_registry
      )

    assert home.git_statuses == %{}

    assert_receive {:minga_event, :git_status_changed,
                    %Minga.Events.GitStatusEvent{
                      git_root: ^canonical_repo,
                      entries_complete?: true
                    } = parent_event}

    assert_receive {:minga_event, :git_status_changed,
                    %Minga.Events.GitStatusEvent{
                      git_root: ^canonical_nested,
                      entries_complete?: true
                    } = nested_event}

    watches = :sys.get_state(tracker).home_watches[{self(), :home}].repos
    assert Map.has_key?(watches, canonical_repo)
    assert Map.has_key?(watches, canonical_nested)

    updated = home |> Launchpad.accept_git(parent_event) |> Launchpad.accept_git(nested_event)
    assert updated.git_statuses[canonical_doc_file] == "M"
    assert updated.git_statuses[canonical_nested_file] == "M"
  end

  defp await_tracker_watch(tracker, owner, source, ref, git_root) do
    Minga.Test.HandledObserver.await(
      tracker,
      fn tracker_state ->
        case Map.get(tracker_state.home_watches, {owner, source}) do
          %{ref: ^ref, repos: %{^git_root => _}} -> true
          _other -> nil
        end
      end,
      message: "expected Tracker to hold watch #{inspect(ref)} for #{git_root}"
    )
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
