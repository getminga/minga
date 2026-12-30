defmodule Minga.Storyboard.LaunchpadProjectTest do
  # Opening a recent folder starts a real file discovery Port. The test also observes the application Project.
  use ExUnit.Case, async: false

  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.RenderModel.UI.StructuredList
  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Render
  alias Minga.Test.Storyboard.Session
  alias Minga.Test.TempDir

  @moduletag :storyboard
  @moduletag timeout: 60_000

  test "opening a recent project from Home restores it without changing the application Project" do
    global = Process.whereis(Project)
    assert is_pid(global)
    global_root = Project.root(global)

    {:ok, entry} = Registry.fetch("start.empty")
    session = Session.start(entry.start)
    %{interaction: %{project_server: project}} = EditorCase.editor_state(session.ctx)
    assert is_pid(project) and project != global
    assert Project.root(project) == nil

    session = Session.press(session, "1")
    assert {:ok, %{path: expected}} = Root.directory(session.root)
    assert Project.root(project) == expected
    assert Project.root(global) == global_root
    assert Session.file_open?(session)
  end

  test "an aliased fixture keeps its Home path and can preview its project session" do
    dir = TempDir.create!()
    backing = Path.join(dir, "project")
    root = Path.join(dir, "display-project")
    File.mkdir!(backing)
    File.ln_s!(backing, root)

    ordinary = Session.start(root: root)
    assert Session.model(ordinary).ui.empty_state.path == root

    tree = Session.press(ordinary, "1 SPC o p ~")
    assert %{root_path: ^root, status: :ready} = Session.model(tree).ui.file_tree
    Session.stop(tree)

    themes = Render.themes()

    for theme <- themes ++ Enum.reverse(themes) do
      session = Registry.drive("minga.session_resume", root: root, theme: theme)
      sidebar = session |> Session.model() |> Model.sessions_sidebar()

      assert [%{id: id, title: "Audit Storyboard spacing on narrow splits"}] =
               Enum.reject(sidebar.rows, fn row ->
                 Bitwise.band(row.flags, StructuredList.row_section_header()) != 0
               end)

      assert sidebar.selected_id == id
      Session.stop(session)
    end
  end

  test "Home opens exact file and task destinations by key and pointer at both sizes" do
    entry = Registry.fetch!("start.open_dir.home")

    for {width, height} <- [{120, 40}, {80, 24}] do
      session = Session.start(entry.start ++ [width: width, height: height])

      try do
        state = EditorCase.editor_state(session.ctx)
        project_root = Project.root(state.interaction.project_server)
        assert is_binary(project_root)
        assert state.conversations["home-local-task"].project_root == project_root

        session = Session.press(session, "2")
        buffer = EditorCase.active_window_buffer(session.ctx)

        assert Minga.Buffer.file_path(buffer) ==
                 Path.join(session.root, "lib/ledger/workspace/root.ex")

        session = Session.press(session, "SPC p h")
        home = Session.model(session).ui.empty_state
        assert home.visible?
        recent = Enum.find(home.sections, &(&1.id == :recent))
        item = Enum.find(recent.items, &(&1.label == "project_search.ex"))
        session = Session.click(session, {:gui_action, {:empty_state_activate, item.id}})

        assert Minga.Buffer.file_path(EditorCase.active_window_buffer(session.ctx)) ==
                 session.file

        session = Session.press(session, "SPC p h")
        home = Session.model(session).ui.empty_state
        task = Enum.find(home.sections, &(&1.id == :recent_chats)).items |> hd()
        session = Enum.reduce(recent.items, session, fn _, acc -> Session.press(acc, "j") end)
        assert Session.model(session).ui.empty_state.focused_id == task.id
        session = Session.press(session, "↩")
        state = EditorCase.editor_state(session.ctx)

        assert %{content: {:agent_chat, "home-local-task"}} =
                 MingaEditor.Session.State.active_window_struct(state.workspace)

        assert state.conversations["home-local-task"].project_root == project_root
      after
        Session.stop(session)
      end
    end
  end
end
