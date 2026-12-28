defmodule MingaEditor.RenderModel.UI.EmptyStateBuilderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.EmptyStateEncoder
  alias Minga.RenderModel.UI.EmptyList
  alias Minga.RenderModel.UI.EmptyState
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.RenderPipeline.WindowIntent
  alias MingaEditor.Renderer.RenderWindow
  alias MingaEditor.Renderer.WindowCache
  alias MingaEditor.Window
  alias MingaEditor.State.Launchpad
  alias MingaEditor.State.Windows

  defp ctx(launchpad, opts \\ []) do
    window = Keyword.get(opts, :window, render_window(Window.new_empty_state(1, 24, 80)))
    input = Input.from_editor_state(TestHelpers.base_state())

    frame =
      input.intent.frame
      |> maybe_put_editing_model(Keyword.get(opts, :editing_model))
      |> maybe_put_platform(Keyword.get(opts, :platform))
      |> Map.put(:home_git_status_available?, Keyword.get(opts, :git_status_available?, false))

    %Context{
      intent: %{input.intent | frame: frame},
      workspace: %{input.workspace | launchpad: launchpad},
      windows: %Windows{tree: {:leaf, 1}, map: %{1 => window}, active: 1, next_id: 2},
      layout: input.layout,
      font_registry: input.font_registry,
      title: "Minga"
    }
  end

  defp maybe_put_editing_model(frame, nil), do: frame
  defp maybe_put_editing_model(frame, model), do: %{frame | editing_model: model}

  defp maybe_put_platform(frame, nil), do: frame

  defp maybe_put_platform(frame, platform) do
    %{frame | capabilities: %{frame.capabilities | platform: platform}}
  end

  defp render_window(window) do
    RenderWindow.materialize(window.id, WindowIntent.from_window(window, []), WindowCache.reset())
  end

  defp home(opts) do
    defaults = [project_root: "/work/minga", place: :project, git: nil, recents: [], projects: []]
    Launchpad.new(Keyword.merge(defaults, opts))
  end

  defp section(model, id), do: Enum.find(model.sections, &(&1.id == id))

  test "hidden when the workspace has no home" do
    assert %EmptyState{visible?: false} = EmptyStateBuilder.build(ctx(nil))
  end

  test "hidden when the active render window is agent chat" do
    agent_window =
      render_window(
        Window.new_agent_chat(1, "fixture-agent", MingaEditor.Viewport.new(24, 80), nil)
      )

    assert %EmptyState{visible?: false} =
             EmptyStateBuilder.build(ctx(home([]), window: agent_window))
  end

  test "a project home names the project, its git state and its recent files, numbered" do
    git = %{branch: "main", changed: 11, last_commit_at: System.os_time(:second) - 7_500}
    model = EmptyStateBuilder.build(ctx(home(git: git, recents: ["lib/a.ex", "README.md"])))

    assert model.visible?
    assert model.place == :project
    assert model.title == "minga"
    assert model.path == "/work/minga"
    assert model.git_branch == "main"
    assert model.git_changed_count == 11
    assert model.last_commit_age == "2 h ago"
    assert model.status == "main · 11 changed · last commit 2 h ago"
    assert model.focused_id == "recent-1"
    assert model.composer_target_label == "minga"
    refute model.composer_is_scratch?
    assert model.composer_focus_hint == "i"

    recent = section(model, :recent)
    assert recent.title == "Recent files"
    assert Enum.map(recent.items, & &1.label) == ["a.ex", "README.md"]
    assert Enum.map(recent.items, & &1.detail) == ["lib", ""]
    assert Enum.map(recent.items, & &1.dir_path) == ["lib", ""]
    assert Enum.map(recent.items, & &1.filename) == ["a.ex", "README.md"]
    assert Enum.map(recent.items, & &1.jump_key) == ["1", "2"]
  end

  test "recent metadata comes from actual visit times, not invented for unknown visits" do
    now = div(System.os_time(:second), 60) * 60

    model =
      EmptyStateBuilder.build(
        ctx(
          home(
            recent_visits: [{"lib/a.ex", now - 7_500}, {"test/a.ex", nil}],
            recents: ["lib/a.ex", "test/a.ex"]
          )
        )
      )

    assert Enum.map(section(model, :recent).items, &{&1.label, &1.detail, &1.meta}) == [
             {"a.ex", "lib", "2 h ago"},
             {"a.ex", "test", ""}
           ]
  end

  test "the project's next actions carry live leader keys in Vim and platform CUA chords in CUA" do
    vim_model = EmptyStateBuilder.build(ctx(home([]), editing_model: :vim, platform: :macos))

    assert Enum.map(section(vim_model, :next).items, &{&1.label, &1.chord}) == [
             {"Find a file", "SPC SPC"},
             {"File tree", "SPC o p"},
             {"Switch project", "SPC p p"}
           ]

    vim_with_git =
      EmptyStateBuilder.build(
        ctx(home([]), editing_model: :vim, platform: :macos, git_status_available?: true)
      )

    assert Enum.map(section(vim_with_git, :next).items, &{&1.label, &1.chord}) == [
             {"Find a file", "SPC SPC"},
             {"File tree", "SPC o p"},
             {"Git status", ""},
             {"Switch project", "SPC p p"}
           ]

    cua_mac =
      EmptyStateBuilder.build(
        ctx(home(editing_model: :cua), editing_model: :cua, platform: :macos)
      )

    assert cua_mac.composer_focused?
    assert cua_mac.composer_focus_hint == ""

    assert Enum.map(section(cua_mac, :next).items, &{&1.label, &1.chord}) == [
             {"Find a file", "⌘P"},
             {"File tree", "⌘B"},
             {"Switch project", ""}
           ]

    cua_gtk =
      EmptyStateBuilder.build(
        ctx(home(editing_model: :cua), editing_model: :cua, platform: :gtk4)
      )

    assert Enum.map(section(cua_gtk, :next).items, &{&1.label, &1.chord}) == [
             {"Find a file", "⌃P"},
             {"File tree", "⌃B"},
             {"Switch project", ""}
           ]
  end

  test "a project with nothing recent says so and focuses the first action" do
    model = EmptyStateBuilder.build(ctx(home([])))

    assert %{items: [], empty: "Nothing opened here yet."} = section(model, :recent)
    assert model.focused_id == "action-project_find_file"
  end

  test "a folder without markers says so and offers Add as project" do
    model = EmptyStateBuilder.build(ctx(home(project_root: "/tmp/notes", place: :folder)))

    assert model.place == :folder
    assert model.title == "notes"
    assert model.folder_note == "Not a project folder · no .git or mix.exs marker found"
    assert model.status =~ "Not a project"
    assert section(model, :recent).title == "Recent files"

    assert Enum.map(section(model, :next).items, & &1.label) == [
             "File tree",
             "Find a file",
             "Add as project"
           ]
  end

  test "outside a project the home drops 'No project here.' and leads with New project" do
    now = div(System.os_time(:second), 60) * 60

    lp =
      home(
        project_root: nil,
        place: :outside,
        launch_directory: "/work/loose",
        projects: ["/work/minga", "/work/notes"],
        project_visits: [{"/work/minga", now}, {"/work/notes", now - 90_000}]
      )

    model = EmptyStateBuilder.build(ctx(lp))

    assert model.place == :outside
    assert model.title == "Minga"
    assert model.status == ""
    assert model.path == "/work/loose"
    assert model.composer_is_scratch?
    assert model.composer_target_label == "Scratch"
    assert section(model, :recent) == nil

    projects = section(model, :projects)

    assert Enum.map(projects.items, &{&1.jump_key, &1.label, &1.kind}) == [
             {"1", "minga", :project},
             {"2", "notes", :project}
           ]

    assert Enum.map(projects.items, & &1.meta) == ["today", "yesterday"]

    assert Enum.map(section(model, :next).items, &{&1.label, &1.chord}) == [
             {"New project", "SPC p n"},
             {"Switch project", "SPC p p"},
             {"Find a file", "SPC f f"}
           ]
  end

  test "review_label formats 0, 1, and N files" do
    assert EmptyStateBuilder.build(ctx(home(review_count: 0))).review_label == ""
    assert EmptyStateBuilder.build(ctx(home(review_count: 1))).review_label == "Review 1 file"
    assert EmptyStateBuilder.build(ctx(home(review_count: 3))).review_label == "Review 3 files"
  end

  test "installing_label formats installing counts cleanly" do
    assert EmptyStateBuilder.format_installing_label(0) == "Installing…"
    assert EmptyStateBuilder.format_installing_label(1) == "Installing 1 extension…"
    assert EmptyStateBuilder.format_installing_label(2) == "Installing 2 extensions…"
  end

  test "recent_chats groups active before earlier and adds All sessions footer" do
    lp =
      home(
        project_root: nil,
        place: :outside,
        recent_chats: [
          %{id: "c1", label: "Earlier chat", live_state: :done, group: :earlier},
          %{
            id: "c2",
            label: "Needs approval",
            live_state: :needs_you,
            group: :active,
            target_label: "minga",
            snippet: "Approval pending"
          }
        ]
      )

    chats = section(EmptyStateBuilder.build(ctx(lp)), :recent_chats)
    assert chats.active_count == 1
    assert Enum.map(chats.items, & &1.label) == ["Needs approval", "Earlier chat", "All sessions"]

    assert Enum.map(chats.items, & &1.jump_key) == ["1", "2", nil]
    assert Launchpad.numbered_activation(lp, 1) == {:conversation, "c2"}
    assert Launchpad.numbered_activation(lp, 2) == {:conversation, "c1"}
    assert Launchpad.ordered_chat_ids(lp, []) == ["task-c2", "task-c1"]
    assert Enum.at(chats.items, -1).icon_kind == :sessions
  end

  @tag :tmp_dir
  test "a symlinked recent project counts its canonical working tasks", %{tmp_dir: dir} do
    project = Path.join(dir, "project")
    alias_root = Path.join(dir, "alias")
    File.mkdir_p!(project)
    File.ln_s!(project, alias_root)
    {:ok, canonical_root} = Minga.Project.Root.canonical_path(project)
    now = div(System.os_time(:second), 60) * 60

    lp =
      home(
        project_root: nil,
        place: :outside,
        projects: [alias_root],
        project_visits: [{alias_root, now - 7 * 86_400}]
      )

    entry =
      MingaEditor.Agent.Tasks.Entry.new(self(), 1, now)
      |> MingaEditor.Agent.Tasks.Entry.observe({:status_changed, :thinking}, now)

    context = ctx(lp)
    context = put_in(context.intent.frame.home_tasks, [{"task", entry, canonical_root}])

    assert [%{label: "alias", meta: "last week · ◐ 1 working", working_count: 1}] =
             section(EmptyStateBuilder.build(context), :projects).items
  end

  test "a recent project with unsaved text waiting says so on its row" do
    lp =
      home(project_root: nil, place: :outside, projects: ["/work/minga", "/work/notes"])
      |> Launchpad.mark_waiting([%{root: "/work/notes", files: 1}])

    projects = section(EmptyStateBuilder.build(ctx(lp)), :projects)

    assert Enum.map(projects.items, &{&1.label, &1.meta, &1.unsaved_recovery?}) == [
             {"minga", "", false},
             {"notes", "unsaved text to recover", true}
           ]
  end

  @tag :tmp_dir
  test "recent Git projects show live branch and changed count without project_meta overrides", %{
    tmp_dir: dir
  } do
    git_proj = Path.join(dir, "minga")
    plain_proj = Path.join(dir, "notes")
    File.mkdir_p!(git_proj)
    File.mkdir_p!(plain_proj)

    Minga.Git.Stub.set_root(git_proj, git_proj)
    Minga.Git.Stub.set_branch(git_proj, "feat/live-details")

    Minga.Git.Stub.set_status(git_proj, [
      %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false},
      %Minga.Git.StatusEntry{path: "lib/b.ex", status: :added, staged: true},
      %Minga.Git.StatusEntry{path: "c.ex", status: :untracked, staged: false}
    ])

    {:ok, repo_pid} = Minga.Git.Repo.ensure_started(git_proj)
    :ok = Minga.Git.Repo.await_refresh(repo_pid)

    on_exit(fn ->
      if pid = Minga.Git.Repo.lookup(git_proj) do
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end

      Minga.Git.Stub.clear(git_proj)
    end)

    lp = Launchpad.new(project_root: nil, place: :outside, projects: [git_proj, plain_proj])
    assert lp.overrides == %{}

    projects = section(EmptyStateBuilder.build(ctx(lp)), :projects)

    assert [
             %{label: "minga", branch: "feat/live-details", changed_count: 3},
             %{label: "notes", branch: "", changed_count: 0}
           ] = projects.items
  end

  @tag :tmp_dir
  test "recent file rows show live git status, location, pin, edit, and error indicators without file_meta overrides",
       %{tmp_dir: dir} do
    alias Minga.Diagnostics
    alias Minga.Diagnostics.Diagnostic
    alias Minga.LSP.SyncServer
    alias Minga.Session.ReviewIndex
    alias MingaEditor.State, as: EditorState
    alias MingaEditor.State.Pins

    file_a = Path.join(dir, "lib/a.ex")
    file_b = Path.join(dir, "lib/b.ex")
    file_c = Path.join(dir, "README.md")
    File.mkdir_p!(Path.dirname(file_a))
    File.write!(file_a, "defmodule A, do: nil\n")
    File.write!(file_b, "defmodule B, do: nil\n")
    File.write!(file_c, "# Readme\n")

    Minga.Git.Stub.set_root(dir, dir)
    Minga.Git.Stub.set_branch(dir, "main")

    Minga.Git.Stub.set_status(dir, [
      %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false},
      %Minga.Git.StatusEntry{path: "lib/b.ex", status: :untracked, staged: false}
    ])

    {:ok, repo_pid} = Minga.Git.Repo.ensure_started(dir)
    :ok = Minga.Git.Repo.await_refresh(repo_pid)

    swap_dir = Path.join(dir, "swaps")
    {:ok, review_index} = ReviewIndex.ensure_started(dir, swap_opts: [swap_dir: swap_dir])
    :ok = ReviewIndex.rebuild(dir, swap_opts: [swap_dir: swap_dir])

    source = {__MODULE__, self()}
    uri_a = SyncServer.path_to_uri(file_a)
    uri_b = SyncServer.path_to_uri(file_b)

    on_exit(fn ->
      if pid = Minga.Git.Repo.lookup(dir) do
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end

      Minga.Git.Stub.clear(dir)

      if Process.alive?(review_index) do
        DynamicSupervisor.terminate_child(Minga.Session.ReviewIndex.Supervisor, review_index)
      end

      Diagnostics.clear_source(source)
    end)

    Diagnostics.publish(source, uri_a, [
      %Diagnostic{
        range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 5},
        severity: :error,
        message: "err 1"
      },
      %Diagnostic{
        range: %{start_line: 1, start_col: 0, end_line: 1, end_col: 5},
        severity: :error,
        message: "err 2"
      },
      %Diagnostic{
        range: %{start_line: 2, start_col: 0, end_line: 2, end_col: 5},
        severity: :warning,
        message: "warn only"
      }
    ])

    Diagnostics.publish(source, uri_b, [
      %Diagnostic{
        range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 5},
        severity: :warning,
        message: "warning does not count as error"
      }
    ])

    lp =
      Launchpad.new(
        project_root: dir,
        place: :project,
        recents: ["lib/a.ex", "lib/b.ex", "README.md"],
        projects: []
      )

    assert lp.overrides == %{}

    state =
      TestHelpers.base_state()
      |> EditorState.put_pins(Pins.restore(dir, [file_a]))
      |> EditorState.record_recent_cursors([{file_a, 141}, {file_b, 0}])

    timeline =
      MingaEditor.Agent.EditTimeline.record_edit(
        state.workspace.agent_ui.edit_timeline,
        %MingaEditor.Agent.FileChange{
          path: "lib/a.ex",
          before_content: "old",
          after_content: "new",
          tool_call_id: "tc-1",
          tool_name: "write_file"
        }
      )

    empty_win = Window.new_empty_state(1, 24, 80)

    empty_windows = %Windows{
      tree: {:leaf, 1},
      map: %{1 => empty_win},
      active: 1,
      next_id: 2
    }

    agent_ui = MingaEditor.Agent.UIState.replace_edit_timeline(state.workspace.agent_ui, timeline)
    workspace = %{state.workspace | launchpad: lp, agent_ui: agent_ui}
    hidden_state = %{state | workspace: workspace}

    hidden_facts = MingaEditor.RenderPipeline.FrameIntent.home_facts(hidden_state)
    assert MapSet.size(hidden_facts.pinned_paths) == 0
    assert MapSet.size(hidden_facts.edited_paths) == 0
    assert hidden_facts.recent_locations == %{}
    assert hidden_facts.file_errors == %{}

    state = %{hidden_state | workspace: %{workspace | windows: empty_windows}}
    input = Input.from_editor_state(state)
    window = render_window(empty_win)

    context = %Context{
      intent: input.intent,
      workspace: input.workspace,
      windows: %Windows{tree: {:leaf, 1}, map: %{1 => window}, active: 1, next_id: 2},
      layout: input.layout,
      font_registry: input.font_registry,
      title: "Minga"
    }

    model = EmptyStateBuilder.build(context)
    recent = section(model, :recent)

    assert [
             %{
               filename: "a.ex",
               git_status: "M",
               line_hint: "Ln 142",
               pinned?: true,
               minga_edit?: false,
               error_count: 2
             },
             %{
               filename: "b.ex",
               git_status: "?",
               line_hint: "Ln 1",
               pinned?: false,
               minga_edit?: false,
               error_count: 0
             },
             %{
               filename: "README.md",
               git_status: "",
               line_hint: "",
               pinned?: false,
               minga_edit?: false,
               error_count: 0
             }
           ] = recent.items

    # Stop the empty ReviewIndex so EditTimeline supplies live in-session edit state.
    DynamicSupervisor.terminate_child(Minga.Session.ReviewIndex.Supervisor, review_index)
    input_from_timeline = Input.from_editor_state(state)

    model_from_timeline =
      EmptyStateBuilder.build(%{context | intent: input_from_timeline.intent})

    assert [%{filename: "a.ex", minga_edit?: true} | _] =
             section(model_from_timeline, :recent).items
  end

  @tag :tmp_dir
  test "absolute recent file under a symlinked project matches canonical-keyed git, pin, cursor, and diagnostic metadata",
       %{tmp_dir: dir} do
    alias Minga.Diagnostics
    alias Minga.Diagnostics.Diagnostic
    alias Minga.LSP.SyncServer
    alias MingaEditor.State, as: EditorState
    alias MingaEditor.State.Pins

    real_proj = Path.join(dir, "real-project")
    link_proj = Path.join(dir, "project-alias")
    File.mkdir_p!(Path.join(real_proj, "lib"))
    File.write!(Path.join(real_proj, "mix.exs"), "")
    File.write!(Path.join(real_proj, "lib/a.ex"), "defmodule A, do: nil\n")
    File.ln_s!(real_proj, link_proj)

    {:ok, canonical_proj} = Minga.Project.Root.canonical_path(real_proj)
    canonical_file = Path.join(canonical_proj, "lib/a.ex")
    alias_file = Path.join(link_proj, "lib/a.ex")

    Minga.Git.Stub.set_root(canonical_proj, canonical_proj)
    Minga.Git.Stub.set_branch(canonical_proj, "main")

    Minga.Git.Stub.set_status(canonical_proj, [
      %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}
    ])

    {:ok, repo_pid} = Minga.Git.Repo.ensure_started(canonical_proj)
    :ok = Minga.Git.Repo.await_refresh(repo_pid)

    source = {__MODULE__, self()}

    Diagnostics.publish(source, SyncServer.path_to_uri(canonical_file), [
      %Diagnostic{
        range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 5},
        severity: :error,
        message: "err 1"
      }
    ])

    on_exit(fn ->
      if pid = Minga.Git.Repo.lookup(canonical_proj) do
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end

      Minga.Git.Stub.clear(canonical_proj)
      Diagnostics.clear_source(source)
    end)

    lp =
      Launchpad.new(
        project_root: link_proj,
        place: :project,
        recents: [alias_file],
        projects: []
      )

    state =
      TestHelpers.base_state()
      |> EditorState.put_pins(Pins.restore(canonical_proj, [canonical_file]))
      |> EditorState.record_recent_cursors([{canonical_file, 41}])

    empty_win = Window.new_empty_state(1, 24, 80)

    empty_windows = %Windows{
      tree: {:leaf, 1},
      map: %{1 => empty_win},
      active: 1,
      next_id: 2
    }

    workspace = %{state.workspace | launchpad: lp, windows: empty_windows}
    state = %{state | workspace: workspace}
    input = Input.from_editor_state(state)

    context = %Context{
      intent: input.intent,
      workspace: input.workspace,
      windows: %Windows{
        tree: {:leaf, 1},
        map: %{1 => render_window(empty_win)},
        active: 1,
        next_id: 2
      },
      layout: input.layout,
      font_registry: input.font_registry,
      title: "Minga"
    }

    model = EmptyStateBuilder.build(context)

    assert [
             %{
               filename: "a.ex",
               git_status: "M",
               line_hint: "Ln 42",
               pinned?: true,
               error_count: 1
             }
           ] = section(model, :recent).items
  end

  @tag :tmp_dir
  test "remote conversation edit timeline sharing a local path does not mark the local recent file as Minga-edited",
       %{tmp_dir: dir} do
    file_a = Path.join(dir, "lib/a.ex")
    file_b = Path.join(dir, "lib/b.ex")
    File.mkdir_p!(Path.dirname(file_a))
    File.write!(file_a, "defmodule A, do: nil\n")
    File.write!(file_b, "defmodule B, do: nil\n")

    remote_timeline =
      MingaEditor.Agent.EditTimeline.record_edit(
        MingaEditor.Agent.EditTimeline.new(),
        %MingaEditor.Agent.FileChange{
          path: file_a,
          before_content: "old",
          after_content: "new",
          tool_call_id: "tc-remote-1",
          tool_name: "write_file"
        }
      )

    local_timeline =
      MingaEditor.Agent.EditTimeline.record_edit(
        MingaEditor.Agent.EditTimeline.new(),
        %MingaEditor.Agent.FileChange{
          path: file_b,
          before_content: "old",
          after_content: "new",
          tool_call_id: "tc-local-1",
          tool_name: "write_file"
        }
      )

    remote_ui =
      MingaEditor.Agent.UIState.replace_edit_timeline(
        MingaEditor.Agent.UIState.new(),
        remote_timeline
      )

    local_ui =
      MingaEditor.Agent.UIState.replace_edit_timeline(
        MingaEditor.Agent.UIState.new(),
        local_timeline
      )

    remote_conv =
      MingaEditor.State.Conversation.new("remote-1", remote_ui, dir)
      |> MingaEditor.State.Conversation.set_remote_session(
        MingaEditor.State.Conversation.RemoteSession.new("dev", "remote-1")
      )

    local_conv = MingaEditor.State.Conversation.new("local-1", local_ui, dir)

    lp =
      Launchpad.new(
        project_root: dir,
        place: :project,
        recents: ["lib/a.ex", "lib/b.ex"],
        projects: [],
        git: nil
      )

    empty_win = Window.new_empty_state(1, 24, 80)
    empty_windows = %Windows{tree: {:leaf, 1}, map: %{1 => empty_win}, active: 1, next_id: 2}

    base = TestHelpers.base_state()

    state = %{
      base
      | workspace: %{
          base.workspace
          | launchpad: lp,
            windows: empty_windows,
            agent_ui: remote_ui
        },
        conversations: %{"remote-1" => remote_conv, "local-1" => local_conv},
        last_conversation: "remote-1"
    }

    input = Input.from_editor_state(state)

    context = %Context{
      intent: input.intent,
      workspace: input.workspace,
      windows: %Windows{
        tree: {:leaf, 1},
        map: %{1 => render_window(empty_win)},
        active: 1,
        next_id: 2
      },
      layout: input.layout,
      font_registry: input.font_registry,
      title: "Minga"
    }

    model = EmptyStateBuilder.build(context)

    assert [
             %{filename: "a.ex", minga_edit?: false},
             %{filename: "b.ex", minga_edit?: true}
           ] = section(model, :recent).items
  end

  test "empty recent_chats shows calm empty-card copy and keeps All sessions footer" do
    chats = section(EmptyStateBuilder.build(ctx(home([]))), :recent_chats)

    assert [
             %{
               id: "action-agent_session_history",
               kind: :action,
               label: "All sessions",
               icon_kind: :sessions
             }
           ] =
             chats.items

    assert chats.empty == "No conversations in this folder yet."

    outside_chats =
      section(
        EmptyStateBuilder.build(ctx(home(project_root: nil, place: :outside))),
        :recent_chats
      )

    assert [
             %{
               id: "action-agent_session_history",
               kind: :action,
               label: "All sessions",
               icon_kind: :sessions
             }
           ] =
             outside_chats.items

    assert outside_chats.empty == "No conversations yet. Type a prompt to start in Scratch."
  end

  test "large recent chat lists are bounded, keep active chats first and All sessions last, and encode inside 65,535 bytes with a max draft" do
    chats =
      for i <- 1..300 do
        %{
          id: "chat-#{i}",
          label: "Conversation #{i}: " <> String.duplicate("w", 200),
          live_state: if(i in [280, 299], do: :needs_you, else: :done),
          group: if(i in [280, 299], do: :active, else: :earlier),
          target_label: "minga",
          recency_label: "2m",
          snippet: String.duplicate("s", 250)
        }
      end

    long_files = for i <- 1..50, do: "lib/" <> String.duplicate("nested/", 10) <> "file_#{i}.ex"

    lp =
      home(
        place: :project,
        project_root: "/work/" <> String.duplicate("long-project-", 10),
        git: %{branch: "feature/" <> String.duplicate("branch-", 20), changed: 42},
        recents: long_files,
        recent_chats: chats,
        composer_text: String.duplicate("λ", div(EmptyState.max_composer_bytes(), 2))
      )

    model = EmptyStateBuilder.build(ctx(lp))

    recent = section(model, :recent)
    assert length(recent.items) == EmptyState.max_primary_rows()

    chats_section = section(model, :recent_chats)
    assert length(chats_section.items) <= EmptyState.max_recent_chats() + 1
    assert length(chats_section.items) <= EmptyState.max_section_items()

    [first_chat, second_chat | _rest] = chats_section.items
    assert first_chat.id == "task-chat-280"
    assert second_chat.id == "task-chat-299"
    assert Enum.at(chats_section.items, -1).id == "action-agent_session_history"
    assert Enum.at(chats_section.items, -1).label == "All sessions"

    {cmd, _caches} = EmptyStateEncoder.encode(model, Caches.new())
    <<_op::8, len::16, _payload::binary-size(len)>> = cmd
    assert len <= EmptyState.max_payload_bytes()
  end

  test "retains the same recent chat rows when focus moves onto a max-length chat ID or composer focus toggles" do
    max_raw_id = fn i -> "#{String.duplicate("c", 247)}-#{String.pad_leading("#{i}", 2, "0")}" end

    base_chats =
      for i <- 1..EmptyState.max_recent_chats() do
        %{
          id: max_raw_id.(i),
          label: "Chat #{i} #{String.duplicate("l", 100)}",
          live_state: :done,
          group: :earlier,
          target_label: String.duplicate("p", 64),
          recency_label: String.duplicate("r", 32),
          snippet: if(i == 50, do: "", else: String.duplicate("s", 50))
        }
      end

    # Use a long project root, git branch, and recents so 50 chats sit close to the 32,767-byte non-composer budget.
    long_files =
      for i <- 1..EmptyState.max_primary_rows(),
          do: "lib/#{String.duplicate("dir_", 35)}file_#{i}.ex"

    max_composer = String.duplicate("a", EmptyState.max_composer_bytes())

    build_with = fn chats, focused_id, composer_focused? ->
      lp =
        home(
          place: :project,
          project_root: "/work/#{String.duplicate("p", 120)}",
          git: %{branch: String.duplicate("b", 120), changed: 12},
          recents: long_files,
          recent_chats: chats,
          composer_text: max_composer
        )

      lp = %{lp | focused_id: focused_id, composer_focused?: composer_focused?}
      EmptyStateBuilder.build(ctx(lp))
    end

    # First prove the exact 65,535-byte ceiling: all 50 chats fit when focused on chat 50's 255-byte ID.
    probe_chats = base_chats

    last_item_id = Launchpad.task_id(max_raw_id.(50))
    assert byte_size(last_item_id) == 255

    probe_model = build_with.(probe_chats, last_item_id, false)

    probe_retained =
      probe_model
      |> section(:recent_chats)
      |> Map.fetch!(:items)
      |> Enum.filter(&(&1.kind == :recent_chat))
      |> Enum.map(& &1.id)

    assert Enum.count(probe_retained) == 50

    {probe_cmd, _} = EmptyStateEncoder.encode(probe_model, Caches.new())
    <<_op::8, probe_len::16, _::binary-size(probe_len)>> = probe_cmd
    slack = EmptyState.max_payload_bytes() - probe_len
    assert slack >= 0

    # Spread slack across snippets (up to 160 bytes each) until chat 50 hits the exact 65,535-byte ceiling.
    {exact_chats, left} =
      probe_chats
      |> Enum.reverse()
      |> Enum.map_reduce(slack, fn chat, remaining ->
        room = 160 - byte_size(chat.snippet)
        add = min(remaining, room)
        {%{chat | snippet: chat.snippet <> String.duplicate("x", add)}, remaining - add}
      end)

    assert left == 0
    exact_chats = Enum.reverse(exact_chats)

    on_action = build_with.(exact_chats, "action-project_find_file", false)
    on_last = build_with.(exact_chats, last_item_id, false)
    on_composer = build_with.(exact_chats, nil, true)

    chat_ids = fn model ->
      model
      |> section(:recent_chats)
      |> Map.fetch!(:items)
      |> Enum.filter(&(&1.kind == :recent_chat))
      |> Enum.map(& &1.id)
    end

    assert chat_ids.(on_action) == chat_ids.(on_last)
    assert chat_ids.(on_action) == chat_ids.(on_composer)
    assert on_last.focused_id == last_item_id
    assert Enum.count(chat_ids.(on_last)) == 50

    {exact_cmd, _} = EmptyStateEncoder.encode(on_last, Caches.new())
    <<_op::8, exact_len::16, _::binary-size(exact_len)>> = exact_cmd
    assert exact_len == EmptyState.max_payload_bytes()
    assert on_composer.composer_focus_hint == ""
    assert on_last.composer_focus_hint == "i"

    # Second, push chat 50 just inside the unreserved 24-byte-focus budget (over the fixed 255-byte reservation).
    # Both short and long focus must agree on the exact same retained rows.
    chats_over_reserved =
      Enum.map(exact_chats, fn chat ->
        if chat.id == max_raw_id.(50) do
          %{chat | label: chat.label <> "z"}
        else
          chat
        end
      end)

    over_on_action = build_with.(chats_over_reserved, "action-project_find_file", false)
    over_on_last = build_with.(chats_over_reserved, last_item_id, false)
    over_on_49 = build_with.(chats_over_reserved, Launchpad.task_id(max_raw_id.(49)), false)

    assert Enum.count(chat_ids.(over_on_action)) == 49
    assert chat_ids.(over_on_action) == chat_ids.(over_on_last)
    assert chat_ids.(over_on_action) == chat_ids.(over_on_49)
    assert over_on_49.focused_id == Launchpad.task_id(max_raw_id.(49))
  end

  test "bounds live Vim shortcuts at UTF-8 boundaries before sizing and encoding" do
    keymap = start_supervised!({Minga.Keymap.Active, name: nil})
    :ok = Minga.Keymap.Active.unbind(keymap, :normal, "SPC '")
    :ok = Minga.Keymap.Active.unbind(keymap, :normal, "SPC a a")
    :ok = Minga.Keymap.Active.unbind(keymap, :normal, "SPC SPC")
    :ok = Minga.Keymap.Active.unbind(keymap, :normal, "SPC p f")
    :ok = Minga.Keymap.Active.unbind(keymap, :normal, "SPC a r")

    # Distinct multi-byte `λ` sequences each format well over 255 bytes and cross byte 61 mid-codepoint.
    long_tail = Enum.join(List.duplicate("λ", 100), " ")
    sessions_seq = "SPC a " <> long_tail
    find_seq = "SPC b " <> long_tail
    review_seq = "SPC c " <> long_tail
    assert byte_size(sessions_seq) > 255

    :ok =
      Minga.Keymap.Active.bind(keymap, :normal, sessions_seq, :agent_session_history, "Sessions")

    :ok = Minga.Keymap.Active.bind(keymap, :normal, find_seq, :project_find_file, "Find")
    :ok = Minga.Keymap.Active.bind(keymap, :normal, review_seq, :task_review, "Review")

    context = ctx(home(review_count: 2), editing_model: :vim, platform: :macos)
    context = put_in(context.intent.frame.keymap_server, keymap)

    model = EmptyStateBuilder.build(context)

    find_item =
      model
      |> section(:next)
      |> Map.fetch!(:items)
      |> Enum.find(&(&1.id == "action-project_find_file"))

    sessions_item = model |> section(:recent_chats) |> Map.fetch!(:items) |> List.last()

    for label <- [model.review_shortcut, find_item.chord, sessions_item.chord] do
      assert String.valid?(label)
      assert byte_size(label) <= 64
      assert String.ends_with?(label, "…")
    end

    {cmd, _caches} = EmptyStateEncoder.encode(model, Caches.new())
    <<_op::8, len::16, _payload::binary-size(len)>> = cmd
    assert len <= EmptyState.max_payload_bytes()
  end

  test "preserves known branch while omitting changed count when changed is nil" do
    project_home =
      home(
        place: :project,
        root: "/work/minga",
        git: %{branch: "feature/incomplete", changed: nil}
      )

    header_model = EmptyStateBuilder.build(ctx(project_home))
    assert header_model.git_branch == ""
    assert header_model.git_changed_count == 0
    assert header_model.last_commit_age == ""
    assert header_model.status == "feature/incomplete"
    refute header_model.status =~ "changed"
    refute header_model.status =~ "clean"

    outside_home =
      home(
        place: :outside,
        root: nil,
        projects: ["/work/minga"],
        project_git: %{"/work/minga" => %{branch: "feature/incomplete", changed: nil}}
      )

    row_model = EmptyStateBuilder.build(ctx(outside_home))

    assert [%{branch: "feature/incomplete", changed_count: 0}] =
             section(row_model, :projects).items
  end

  test "clamps diagnostic and open-file counts above 65,535 so Home frames encode without rejecting" do
    file_a = "/work/minga/lib/a.ex"
    proj_a = "/work/minga"

    recent_home = home(recents: [file_a])
    recent_ctx = ctx(recent_home)
    recent_ctx = put_in(recent_ctx.intent.frame.home_file_errors, %{file_a => 65_536})

    recent_model = EmptyStateBuilder.build(recent_ctx)
    assert [%{filename: "a.ex", error_count: 65_535}] = section(recent_model, :recent).items
    {recent_cmd, _caches} = EmptyStateEncoder.encode(recent_model, Caches.new())
    assert is_binary(recent_cmd)

    outside_home = home(project_root: nil, place: :outside, projects: [proj_a])
    outside_ctx = ctx(outside_home)
    outside_ctx = put_in(outside_ctx.intent.frame.home_open_files, %{proj_a => 65_536})

    outside_model = EmptyStateBuilder.build(outside_ctx)
    assert [%{open_files_count: 65_535}] = section(outside_model, :projects).items
    {outside_cmd, _caches} = EmptyStateEncoder.encode(outside_model, Caches.new())
    assert is_binary(outside_cmd)
  end

  describe "empty_list/4" do
    test "builds the anatomy with each action's key from the live keymap and its command as the id" do
      list =
        EmptyStateBuilder.empty_list(
          "No projects yet.",
          "Minga remembers folders you open.",
          [{:project_add, "Add a folder"}, {:find_file, "Open a file"}]
        )

      assert %EmptyList{
               glyph: "",
               title: "No projects yet.",
               why: "Minga remembers folders you open.",
               selected: 0,
               actions: [
                 %EmptyList.Action{id: "project_add", key: "SPC p a", label: "Add a folder"},
                 %EmptyList.Action{id: "find_file", key: "SPC f f", label: "Open a file"}
               ]
             } = list
    end

    test "a surface's own bare key, a glyph and a preselected action are kept as given" do
      list =
        EmptyStateBuilder.empty_list(
          "Nothing to commit on main.",
          "Up to date.",
          [
            {:git_log, "Show log", "l"},
            {:project_add, "Add a folder"}
          ],
          glyph: "●",
          selected: 1
        )

      assert list.glyph == "●"
      assert list.selected == 1
      assert [%{id: "git_log", key: "l"}, %{key: "SPC p a"}] = list.actions
    end
  end
end
