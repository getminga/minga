defmodule MingaEditor.State.LaunchpadTest do
  use ExUnit.Case, async: true

  alias MingaEditor.State.Launchpad

  defp home(opts) do
    defaults = [project_root: "/work/minga", place: :project, git: nil, recents: [], projects: []]
    Launchpad.new(Keyword.merge(defaults, opts))
  end

  test "changing Home attachments cancels Send deferred by model discovery" do
    draft = home(composer_text: "Send this") |> Launchpad.mark_pending_submit()
    offer = draft.composer_image_offer
    assert {:ok, reading} = Launchpad.begin_composer_image_drop(draft, offer, 1, 1)
    refute reading.pending_submit?
    assert reading.composer_text == "Send this"

    image = %{
      path: "/capture/Screenshot.png",
      bytes: "image",
      media_type: "image/png",
      byte_size: 5,
      sha256: ""
    }

    assert {:ok, attached} = Launchpad.finish_composer_image_drop(reading, offer, [image])
    assert %{images: [{id, ^image}]} = Launchpad.composer_submission(attached)

    draft = Launchpad.mark_pending_submit(attached)
    removed = Launchpad.remove_composer_image(draft, id)
    refute removed.pending_submit?
    assert Launchpad.composer_submission(removed) == "Send this"
  end

  test "restoring an unsent image prompt leaves a newer promise and read alone" do
    home = home([])
    offer = home.composer_image_offer

    old_image = %{
      path: "/capture/Old.png",
      bytes: "old",
      media_type: "image/png",
      byte_size: 3,
      sha256: ""
    }

    old_draft = %{text: "Try again", images: [{1, old_image}], root: home.root}
    new_image = %{old_image | path: "/capture/New.png", bytes: "new"}

    assert {:ok, promised} = Launchpad.reserve_composer_image(home, offer, 1)
    promised = Launchpad.restore_image_prompt(promised, old_draft)

    assert {:ok, reading} = Launchpad.begin_composer_image_drop(promised, offer, 1, 1)
    reading = Launchpad.restore_image_prompt(reading, old_draft)

    assert {:ok, attached} = Launchpad.finish_composer_image_drop(reading, offer, [new_image])
    assert %{text: "", images: [{_id, ^new_image}]} = Launchpad.composer_submission(attached)
  end

  describe "item_ids/2" do
    test "recent files, then Minga's tasks, then the next actions, then All sessions" do
      lp = home(recents: ["a.ex", "b.ex"])

      assert Launchpad.item_ids(lp, ["task-7"]) == [
               "recent-1",
               "recent-2",
               "task-7",
               "action-project_find_file",
               "action-toggle_file_tree",
               "action-project_switch",
               "action-agent_session_history"
             ]

      with_git = Launchpad.put_git_status_available(lp, true)

      assert Launchpad.item_ids(with_git, ["task-7"]) == [
               "recent-1",
               "recent-2",
               "task-7",
               "action-project_find_file",
               "action-toggle_file_tree",
               "action-git_status_toggle",
               "action-project_switch",
               "action-agent_session_history"
             ]
    end

    test "outside a project the rows are recent projects" do
      lp = home(project_root: nil, place: :outside, projects: ["/a", "/b"])

      assert Launchpad.item_ids(lp, []) == [
               "project-1",
               "project-2",
               "action-project_new",
               "action-project_switch",
               "action-find_file",
               "action-agent_session_history"
             ]
    end

    test "an empty home still includes All sessions at the end of the focus order" do
      lp = home(recents: [])

      assert Launchpad.item_ids(lp, []) == [
               "action-project_find_file",
               "action-toggle_file_tree",
               "action-project_switch",
               "action-agent_session_history"
             ]
    end

    test "a folder that is not a project offers the file tree first" do
      lp = home(project_root: "/tmp/notes", place: :folder)
      assert lp.focused_id == "action-toggle_file_tree"
    end
  end

  describe "activation resolution" do
    test "number keys select the recent collection for the current place" do
      project = home(recents: ["lib/a.ex"], projects: ["/other"])
      outside = home(project_root: nil, place: :outside, recents: ["a.ex"], projects: ["/other"])

      assert Launchpad.numbered_activation(project, 1) == {:edit, "/work/minga/lib/a.ex"}
      assert Launchpad.numbered_activation(project, 2) == nil
      assert Launchpad.numbered_activation(outside, 1) == {:open_project, "/other"}
    end

    test "IDs name their own collection and malformed or unoffered items do not resolve" do
      lp = home(recents: ["lib/a.ex"], projects: ["/other"])

      for {id, expected} <- [
            {"recent-+01", {:edit, "/work/minga/lib/a.ex"}},
            {"project-1", {:open_project, "/other"}},
            {"task-session-0", {:conversation, "session-0"}},
            {"task-session-37", {:conversation, "session-37"}},
            {"action-project_find_file", {:command, :project_find_file}},
            {"action-find_file", {:command, :find_file}},
            {"recent-0", nil},
            {"recent--1", nil},
            {"recent-9", nil},
            {"project-1x", nil},
            {"task-", nil},
            {"unknown", nil}
          ] do
        assert Launchpad.activation(lp, id) == expected
      end
    end
  end

  describe "move_focus/3" do
    test "moves over rows and tasks and clamps at the edges" do
      lp = home(recents: ["a.ex"])
      assert lp.focused_id == "recent-1"

      assert Launchpad.move_focus(lp, :prev, []).focused_id == "recent-1"
      assert Launchpad.move_focus(lp, :next, ["task-3"]).focused_id == "task-3"
      assert Launchpad.move_focus(lp, :last, []).focused_id == "action-agent_session_history"
    end

    test "gg goes to the first row" do
      lp = home(recents: ["a.ex"]) |> Launchpad.move_focus(:last, [])
      lp = lp |> Launchpad.press_g([]) |> Launchpad.press_g([])

      assert lp.focused_id == "recent-1"
      refute lp.pending_g?
    end

    test "blur_composer resets stale focus when the previously focused chat is no longer retained" do
      lp =
        home(recents: ["a.ex"], composer_focused?: true)
        |> Map.put(:focused_id, "task-trimmed")
        |> Launchpad.blur_composer(["task-kept"])

      refute lp.composer_focused?
      assert lp.focused_id == "recent-1"
    end

    test "numbered_activation_for_chat_ids ignores chats omitted from retained_chat_ids" do
      lp = home(recents: ["a.ex"])

      assert Launchpad.numbered_activation_for_chat_ids(lp, 1, ["task-c1"]) ==
               {:edit, "/work/minga/a.ex"}

      assert Launchpad.numbered_activation_for_chat_ids(lp, 2, ["task-c1"]) ==
               {:conversation, "c1"}

      assert Launchpad.numbered_activation_for_chat_ids(lp, 3, ["task-c1"]) == nil
    end
  end

  describe "new/1 reads the root" do
    @tag :tmp_dir
    test "a root with a project marker is a project, any other directory a folder", %{
      tmp_dir: dir
    } do
      project = Path.join(dir, "project")
      folder = Path.join(dir, "folder")
      File.mkdir_p!(project)
      File.mkdir_p!(folder)
      File.write!(Path.join(project, "mix.exs"), "")

      assert Launchpad.new(project_root: project, recents: [], git: nil).place == :project
      assert Launchpad.new(project_root: folder, recents: [], git: nil).place == :folder
      assert Launchpad.new(project_root: nil, projects: []).place == :outside
    end
  end

  describe "tasks/3" do
    alias MingaEditor.Agent.Tasks
    alias MingaEditor.Agent.UIState
    alias MingaEditor.State.Conversation

    defp followed(specs) do
      Enum.reduce(specs, {Tasks.new(), %{}}, fn {id, root}, {tasks, conversations} ->
        pid = start_supervised!({Minga.Test.StubServer, []}, id: id)
        conversation = Conversation.new(id, UIState.new(), root) |> Conversation.attach(pid)
        tasks = Tasks.follow(tasks, pid, 0, session_id: id, title: "Goal #{id}")
        {tasks, Map.put(conversations, id, conversation)}
      end)
    end

    defp listed(tasks, conversations, home),
      do: tasks |> Launchpad.tasks(conversations, home) |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    test "a project's home lists that project's tasks and tasks tied to no project" do
      {tasks, conversations} = followed([{"a", "/work/minga"}, {"b", "/work/other"}, {"c", nil}])

      assert listed(tasks, conversations, home([])) == ["a", "c"]
    end

    @tag :tmp_dir
    test "an aliased home lists the project's tasks and keeps its open path", %{tmp_dir: dir} do
      project = Path.join(dir, "project")
      alias_root = Path.join(dir, "alias")
      other = Path.join(project, "other")
      File.mkdir_p!(other)
      File.ln_s!(project, alias_root)
      {:ok, project_root} = Minga.Project.Root.canonical_path(project)
      {:ok, other_root} = Minga.Project.Root.canonical_path(other)

      {tasks, conversations} = followed([{"a", project_root}, {"b", other_root}])
      home = home(project_root: alias_root, recents: ["note.txt"])

      assert listed(tasks, conversations, home) == ["a"]
      assert home.root == alias_root
      assert Launchpad.numbered_activation(home, 1) == {:edit, Path.join(alias_root, "note.txt")}
    end

    @tag :tmp_dir
    test "remote task associations still use the original local tree spelling", %{tmp_dir: dir} do
      project = Path.join(dir, "project")
      alias_root = Path.join(dir, "alias")
      File.mkdir_p!(project)
      File.ln_s!(project, alias_root)
      {:ok, project_root} = Minga.Project.Root.canonical_path(project)

      {tasks, conversations} = followed([{"a", alias_root}, {"b", project_root}])

      conversations =
        Map.new(conversations, fn {id, conversation} ->
          remote = Conversation.RemoteSession.new("server", id)
          {id, Conversation.set_remote_session(conversation, remote)}
        end)

      assert listed(tasks, conversations, home(project_root: alias_root)) == ["a"]
    end

    test "outside a project every task is listed" do
      {tasks, conversations} = followed([{"a", "/work/minga"}, {"b", "/work/other"}])

      assert listed(tasks, conversations, home(project_root: nil, place: :outside)) == ["a", "b"]
    end

    test "a conversation that was opened and never prompted is not listed" do
      pid = start_supervised!({Minga.Test.StubServer, []})
      conversation = Conversation.new("unprompted", UIState.new(), "/work/minga")
      conversations = %{"unprompted" => Conversation.attach(conversation, pid)}

      tasks = Tasks.follow(Tasks.new(), pid, 0, session_id: "unprompted")

      assert listed(tasks, conversations, home([])) == []
    end

    test "a task with no matching conversation is not listed" do
      {tasks, _conversations} = followed([{"a", "/work/minga"}])

      assert listed(tasks, %{}, home([])) == []
    end
  end

  describe "mark_waiting/2" do
    @tag :tmp_dir
    test "marks the recent projects with unsaved text waiting, comparing canonical roots", %{
      tmp_dir: dir
    } do
      waiting = Path.join(dir, "waiting")
      clean = Path.join(dir, "clean")
      File.mkdir_p!(waiting)
      File.mkdir_p!(clean)
      outside = home(project_root: nil, place: :outside, projects: [waiting, clean])

      marked =
        Launchpad.mark_waiting(outside, [
          %{root: waiting <> "/", files: 2},
          %{root: nil, files: 1}
        ])

      assert Launchpad.waiting?(marked, waiting)
      refute Launchpad.waiting?(marked, clean)
    end
  end

  @tag :tmp_dir
  test "a cold project Home with no open buffer learns the repository's real status", %{
    tmp_dir: dir
  } do
    registry = :"home_git_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: registry})
    Minga.Events.subscribe(:git_status_changed, registry)
    Minga.Git.Stub.set_root(dir, dir)
    Minga.Git.Stub.set_branch(dir, "main")
    entry = %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}
    Minga.Git.Stub.set_status(dir, [entry])
    at = System.system_time(:second) - 7_500
    Minga.Git.Stub.set_head_commit(dir, String.duplicate("1", 40), "Fixture commit", at)

    on_exit(fn ->
      if pid = Minga.Git.Repo.lookup(dir) do
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end

      Minga.Git.Stub.clear(dir)
    end)

    launchpad =
      Launchpad.new(
        project_root: dir,
        place: :project,
        recents: ["lib/a.ex"],
        projects: [],
        events_registry: registry
      )

    assert_receive {:minga_event, :git_status_changed,
                    %Minga.Events.GitStatusEvent{
                      git_root: ^dir,
                      branch: "main",
                      entries: [^entry],
                      last_commit_at: ^at
                    } = event}

    expected = %{branch: "main", changed: 1, last_commit_at: at}
    assert Launchpad.accept_git(launchpad, event).git == expected

    assert Launchpad.new(project_root: dir, place: :project, recents: [], projects: []).git ==
             expected
  end

  @tag :tmp_dir
  test "a cold Folder Home inside a Git repository discovers and tracks its enclosing repo for recent file badges across subdirectories",
       %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    docs = Path.join(repo, "docs")
    docs_one = Path.join(docs, "one")
    docs_two = Path.join(docs, "two")
    File.mkdir_p!(Path.join(repo, ".git"))
    File.mkdir_p!(docs_one)
    File.mkdir_p!(docs_two)
    File.write!(Path.join(docs_one, "a.ex"), "defmodule A, do: nil\n")
    File.write!(Path.join(docs_two, "b.ex"), "defmodule B, do: nil\n")

    {:ok, canonical_repo} = Minga.Project.Root.canonical_path(repo)
    {:ok, canonical_docs} = Minga.Project.Root.canonical_path(docs)

    registry = :"folder_home_git_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: registry})
    Minga.Events.subscribe(:git_status_changed, registry)

    Minga.Git.Stub.set_root(canonical_repo, canonical_repo)
    Minga.Git.Stub.set_root(canonical_docs, canonical_repo)
    Minga.Git.Stub.set_root(docs, canonical_repo)
    Minga.Git.Stub.set_branch(canonical_repo, "main")

    Minga.Git.Stub.set_status(canonical_repo, [
      %Minga.Git.StatusEntry{path: "docs/one/a.ex", status: :modified, staged: false},
      %Minga.Git.StatusEntry{path: "docs/two/b.ex", status: :added, staged: true}
    ])

    on_exit(fn ->
      if pid = Minga.Git.Repo.lookup(canonical_repo) do
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end

      for p <- [docs, canonical_docs, canonical_repo], do: Minga.Git.Stub.clear(p)
    end)

    folder_home =
      Launchpad.new(
        project_root: docs,
        place: :folder,
        recents: ["one/a.ex", "two/b.ex"],
        projects: [],
        events_registry: registry
      )

    assert folder_home.place == :folder
    assert folder_home.git == nil

    assert_receive {:minga_event, :git_status_changed,
                    %Minga.Events.GitStatusEvent{git_root: ^canonical_repo} = event}

    updated = Launchpad.accept_git(folder_home, event)
    assert updated.git == nil

    assert updated.git_statuses == %{
             Path.join(canonical_docs, "one/a.ex") => "M",
             Path.join(canonical_docs, "two/b.ex") => "A"
           }

    reopened =
      Launchpad.new(
        project_root: docs,
        place: :folder,
        recents: ["one/a.ex", "two/b.ex"],
        projects: [],
        events_registry: registry
      )

    assert reopened.git == nil

    assert reopened.git_statuses == %{
             Path.join(canonical_docs, "one/a.ex") => "M",
             Path.join(canonical_docs, "two/b.ex") => "A"
           }
  end

  @tag :tmp_dir
  test "Folder Home widens a pending enclosing Git.Repo scoped to one subdirectory so sibling recent files receive badges",
       %{tmp_dir: dir} do
    repo = Path.join(dir, "pending-folder-repo")
    docs = Path.join(repo, "docs")
    docs_one = Path.join(docs, "one")
    docs_two = Path.join(docs, "two")
    File.mkdir_p!(Path.join(repo, ".git"))
    File.mkdir_p!(docs_one)
    File.mkdir_p!(docs_two)
    File.write!(Path.join(docs_one, "a.ex"), "defmodule A, do: nil\n")
    File.write!(Path.join(docs_two, "b.ex"), "defmodule B, do: nil\n")

    {:ok, canonical_repo} = Minga.Project.Root.canonical_path(repo)
    {:ok, canonical_docs} = Minga.Project.Root.canonical_path(docs)
    canonical_one = Path.join(canonical_docs, "one")

    registry = :"pending_folder_widen_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: registry})
    Minga.Events.subscribe(:git_status_changed, registry)

    Minga.Git.Stub.set_root(canonical_repo, canonical_repo)
    Minga.Git.Stub.set_root(canonical_docs, canonical_repo)
    Minga.Git.Stub.set_root(docs, canonical_repo)
    Minga.Git.Stub.set_branch(canonical_repo, "main")

    Minga.Git.Stub.set_status(canonical_repo, [
      %Minga.Git.StatusEntry{path: "docs/one/a.ex", status: :modified, staged: false},
      %Minga.Git.StatusEntry{path: "docs/two/b.ex", status: :added, staged: true}
    ])

    {:ok, repo_pid} = Minga.Git.Repo.ensure_started(canonical_repo, canonical_one, registry)
    :ok = Minga.Git.Repo.await_refresh(repo_pid)
    assert_receive {:minga_event, :git_status_changed, %Minga.Events.GitStatusEvent{}}

    blocker =
      spawn_link(fn ->
        receive do
          :finish -> :ok
        end
      end)

    # Reset the repo back to an in-flight initial refresh scoped only to docs/one with nil ETS snapshot.
    :sys.replace_state(repo_pid, fn s ->
      {nil, _prev} =
        Registry.update_value(Minga.Git.Repo.Registry, canonical_repo, fn _prev -> nil end)

      %{
        s
        | project_root: canonical_one,
          entries_base_path: canonical_one,
          entries: [],
          refresh_task: %{
            pid: blocker,
            ref: Process.monitor(blocker),
            project_root: canonical_one
          }
      }
    end)

    on_exit(fn ->
      send(blocker, :finish)

      if pid = Minga.Git.Repo.lookup(canonical_repo) do
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end

      for p <- [docs, canonical_docs, canonical_repo], do: Minga.Git.Stub.clear(p)
    end)

    folder_home =
      Launchpad.new(
        project_root: docs,
        place: :folder,
        recents: ["one/a.ex", "two/b.ex"],
        projects: [],
        events_registry: registry
      )

    # Wait until the widening call reached repo_pid, then complete the in-flight narrow task.
    Enum.reduce_while(1..50, :wait, fn _, _ ->
      if :sys.get_state(repo_pid).refresh_pending? do
        {:halt, :ok}
      else
        :erlang.yield()
        {:cont, :wait}
      end
    end)

    send(blocker, :finish)

    assert_receive {:minga_event, :git_status_changed,
                    %Minga.Events.GitStatusEvent{
                      git_root: ^canonical_repo,
                      entry_base_path: ^canonical_docs
                    } = widened_event}

    updated = Launchpad.accept_git(folder_home, widened_event)

    assert updated.git_statuses == %{
             Path.join(canonical_docs, "one/a.ex") => "M",
             Path.join(canonical_docs, "two/b.ex") => "A"
           }
  end

  @tag :tmp_dir
  test "Folder Home widens a warm enclosing Git.Repo scoped to docs/one/deep so recents in docs/one and docs/two receive badges",
       %{tmp_dir: dir} do
    repo = Path.join(dir, "warm-folder-repo")
    docs = Path.join(repo, "docs")
    docs_one = Path.join(docs, "one")
    docs_deep = Path.join(docs_one, "deep")
    docs_two = Path.join(docs, "two")
    File.mkdir_p!(Path.join(repo, ".git"))
    File.mkdir_p!(docs_deep)
    File.mkdir_p!(docs_two)
    File.write!(Path.join(docs_one, "a.ex"), "defmodule A, do: nil\n")
    File.write!(Path.join(docs_two, "b.ex"), "defmodule B, do: nil\n")

    {:ok, canonical_repo} = Minga.Project.Root.canonical_path(repo)
    {:ok, canonical_docs} = Minga.Project.Root.canonical_path(docs)
    canonical_deep = Path.join([canonical_docs, "one", "deep"])

    registry = :"warm_folder_widen_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: registry})
    Minga.Events.subscribe(:git_status_changed, registry)

    Minga.Git.Stub.set_root(canonical_repo, canonical_repo)
    Minga.Git.Stub.set_root(canonical_docs, canonical_repo)
    Minga.Git.Stub.set_root(docs, canonical_repo)
    Minga.Git.Stub.set_branch(canonical_repo, "main")

    Minga.Git.Stub.set_status(canonical_repo, [
      %Minga.Git.StatusEntry{path: "docs/one/a.ex", status: :modified, staged: false},
      %Minga.Git.StatusEntry{path: "docs/two/b.ex", status: :added, staged: true}
    ])

    {:ok, repo_pid} = Minga.Git.Repo.ensure_started(canonical_repo, canonical_deep, registry)
    :ok = Minga.Git.Repo.await_refresh(repo_pid)
    assert_receive {:minga_event, :git_status_changed, %Minga.Events.GitStatusEvent{}}

    on_exit(fn ->
      if pid = Minga.Git.Repo.lookup(canonical_repo) do
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end

      for p <- [docs, canonical_docs, canonical_repo], do: Minga.Git.Stub.clear(p)
    end)

    folder_home =
      Launchpad.new(
        project_root: docs,
        place: :folder,
        recents: ["one/a.ex", "two/b.ex"],
        projects: [],
        events_registry: registry
      )

    assert_receive {:minga_event, :git_status_changed,
                    %Minga.Events.GitStatusEvent{
                      git_root: ^canonical_repo,
                      entry_base_path: ^canonical_docs
                    } = widened_event}

    updated = Launchpad.accept_git(folder_home, widened_event)

    assert updated.git_statuses == %{
             Path.join(canonical_docs, "one/a.ex") => "M",
             Path.join(canonical_docs, "two/b.ex") => "A"
           }
  end

  describe "accept_git/2" do
    test "takes the branch and change count of the repository the root is in" do
      event = %Minga.Events.GitStatusEvent{
        git_root: "/work/minga",
        entries: [:a, :b],
        branch: "main",
        ahead: 0,
        behind: 0
      }

      assert Launchpad.accept_git(home([]), event).git == %{branch: "main", changed: 2}

      other = %{event | git_root: "/work/other"}
      assert Launchpad.accept_git(home([]), other).git == nil
    end

    test "updates git_statuses for project files and project_git for recent projects" do
      project_home = home(recents: ["lib/a.ex", "lib/b.ex"])

      file_event = %Minga.Events.GitStatusEvent{
        git_root: "/work/minga",
        entry_base_path: "/work/minga",
        branch: "main",
        ahead: 0,
        behind: 0,
        entries: [
          %Minga.Git.StatusEntry{path: "lib/a.ex", status: :added, staged: true},
          %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false},
          %Minga.Git.StatusEntry{path: "lib/b.ex", status: :untracked, staged: false}
        ]
      }

      updated_project = Launchpad.accept_git(project_home, file_event)

      assert updated_project.git_statuses == %{
               "/work/minga/lib/a.ex" => "M",
               "/work/minga/lib/b.ex" => "?"
             }

      outside =
        home(project_root: nil, place: :outside, projects: ["/work/minga", "/work/notes"])

      updated_outside = Launchpad.accept_git(outside, file_event)

      assert updated_outside.project_git == %{
               "/work/minga" => %{branch: "main", changed: 2}
             }
    end

    test "matches collapsed untracked directory status entries against recent files inside that directory" do
      project_home = home(recents: ["new_dir/a.ex", "new_dir/sub/b.ex", "new_dir_other/c.ex"])

      dir_event = %Minga.Events.GitStatusEvent{
        git_root: "/work/minga",
        entry_base_path: "/work/minga",
        branch: "main",
        ahead: 0,
        behind: 0,
        entries: [
          %Minga.Git.StatusEntry{path: "new_dir/", status: :untracked, staged: false}
        ]
      }

      updated = Launchpad.accept_git(project_home, dir_event)

      assert updated.git_statuses == %{
               "/work/minga/new_dir/a.ex" => "?",
               "/work/minga/new_dir/sub/b.ex" => "?"
             }
    end

    test "counts distinct changed file paths when a file has staged and unstaged entries across whole-repo and nested targets" do
      entries = [
        %Minga.Git.StatusEntry{path: "apps/a/one.ex", status: :modified, staged: true},
        %Minga.Git.StatusEntry{path: "apps/a/one.ex", status: :modified, staged: false},
        %Minga.Git.StatusEntry{path: "apps/b/two.ex", status: :added, staged: true},
        %Minga.Git.StatusEntry{path: "apps/b/two.ex", status: :deleted, staged: false}
      ]

      repo_event = %Minga.Events.GitStatusEvent{
        git_root: "/mono",
        entry_base_path: "/mono",
        branch: "main",
        ahead: 0,
        behind: 0,
        entries: entries
      }

      whole_header = home(project_root: "/mono", recents: []) |> Launchpad.accept_git(repo_event)
      assert whole_header.git == %{branch: "main", changed: 2}

      nested_header =
        home(project_root: "/mono/apps/a", recents: []) |> Launchpad.accept_git(repo_event)

      assert nested_header.git == %{branch: "main", changed: 1}

      outside =
        home(
          project_root: nil,
          place: :outside,
          projects: ["/mono", "/mono/apps/a", "/mono/apps/b"]
        )
        |> Launchpad.accept_git(repo_event)

      assert outside.project_git == %{
               "/mono" => %{branch: "main", changed: 2},
               "/mono/apps/a" => %{branch: "main", changed: 1},
               "/mono/apps/b" => %{branch: "main", changed: 1}
             }
    end

    @tag :tmp_dir
    test "parent GitStatusEvent does not overwrite a nested git repository's Project Home header or recent project row",
         %{tmp_dir: dir} do
      parent = Path.join(dir, "mono")
      nested = Path.join(parent, "nested")
      File.mkdir_p!(Path.join(parent, ".git"))
      File.mkdir_p!(Path.join(nested, ".git"))
      File.mkdir_p!(Path.join(nested, "lib"))

      nested_event = %Minga.Events.GitStatusEvent{
        git_root: nested,
        entry_base_path: nested,
        branch: "topic",
        ahead: 0,
        behind: 0,
        entries: [
          %Minga.Git.StatusEntry{path: "lib/nested.ex", status: :modified, staged: false}
        ]
      }

      parent_event = %Minga.Events.GitStatusEvent{
        git_root: parent,
        entry_base_path: parent,
        branch: "main",
        ahead: 0,
        behind: 0,
        entries: [
          %Minga.Git.StatusEntry{path: "README.md", status: :modified, staged: false}
        ]
      }

      nested_home =
        Launchpad.new(project_root: nested, place: :project, git: nil, recents: ["lib/nested.ex"])
        |> Launchpad.accept_git(nested_event)
        |> Launchpad.accept_git(parent_event)

      assert nested_home.git == %{branch: "topic", changed: 1}
      assert nested_home.git_statuses == %{Path.join(nested, "lib/nested.ex") => "M"}

      # Even before the nested repo publishes, a parent update must not claim a nested .git directory.
      unseeded_nested =
        Launchpad.new(project_root: nested, place: :project, git: nil, recents: ["lib/nested.ex"])
        |> Launchpad.accept_git(parent_event)

      assert unseeded_nested.git == nil
      assert unseeded_nested.git_statuses == %{}

      outside =
        Launchpad.new(
          project_root: nil,
          place: :outside,
          projects: [parent, nested]
        )
        |> Launchpad.accept_git(nested_event)
        |> Launchpad.accept_git(parent_event)

      assert outside.project_git == %{
               parent => %{branch: "main", changed: 1},
               nested => %{branch: "topic", changed: 1}
             }
    end

    test "subproject-scoped GitStatusEvent updates only matching monorepo projects, not siblings or parent" do
      outside =
        home(
          project_root: nil,
          place: :outside,
          projects: ["/mono", "/mono/apps/a", "/mono/apps/b"]
        )

      scoped_event = %Minga.Events.GitStatusEvent{
        git_root: "/mono",
        entry_base_path: "/mono/apps/a",
        branch: "main",
        ahead: 0,
        behind: 0,
        entries: [
          %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}
        ]
      }

      updated = Launchpad.accept_git(outside, scoped_event)

      assert updated.project_git == %{
               "/mono" => %{branch: "main", changed: nil},
               "/mono/apps/a" => %{branch: "main", changed: 1},
               "/mono/apps/b" => %{branch: "main", changed: nil}
             }
    end

    test "repository-wide GitStatusEvent filters changed counts per monorepo parent and sibling project" do
      outside =
        home(
          project_root: nil,
          place: :outside,
          projects: ["/mono", "/mono/apps/a", "/mono/apps/b", "/mono/apps/c"]
        )

      repo_event = %Minga.Events.GitStatusEvent{
        git_root: "/mono",
        entry_base_path: "/mono",
        branch: "main",
        ahead: 0,
        behind: 0,
        entries: [
          %Minga.Git.StatusEntry{path: "apps/a/one.ex", status: :modified, staged: false},
          %Minga.Git.StatusEntry{path: "apps/a/two.ex", status: :untracked, staged: false},
          %Minga.Git.StatusEntry{path: "apps/b/three.ex", status: :modified, staged: false}
        ]
      }

      updated = Launchpad.accept_git(outside, repo_event)

      assert updated.project_git == %{
               "/mono" => %{branch: "main", changed: 3},
               "/mono/apps/a" => %{branch: "main", changed: 2},
               "/mono/apps/b" => %{branch: "main", changed: 1},
               "/mono/apps/c" => %{branch: "main", changed: 0}
             }
    end
  end

  describe "monorepo seeding from cached Git.Repo" do
    @describetag :tmp_dir

    test "repository-wide Git.Repo seeds filtered counts for parent and sibling rows", %{
      tmp_dir: dir
    } do
      mono = Path.join(dir, "mono")
      app_a = Path.join(mono, "apps/a")
      app_b = Path.join(mono, "apps/b")
      app_c = Path.join(mono, "apps/c")
      for p <- [mono, app_a, app_b, app_c], do: File.mkdir_p!(p)

      Minga.Git.Stub.set_root(mono, mono)
      Minga.Git.Stub.set_branch(mono, "main")

      Minga.Git.Stub.set_status(mono, [
        %Minga.Git.StatusEntry{path: "apps/a/one.ex", status: :modified, staged: false},
        %Minga.Git.StatusEntry{path: "apps/a/two.ex", status: :added, staged: true},
        %Minga.Git.StatusEntry{path: "apps/b/three.ex", status: :untracked, staged: false}
      ])

      {:ok, repo_pid} = Minga.Git.Repo.ensure_started(mono)
      :ok = Minga.Git.Repo.await_refresh(repo_pid)

      on_exit(fn ->
        if pid = Minga.Git.Repo.lookup(mono) do
          DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        end

        Minga.Git.Stub.clear(mono)
      end)

      outside =
        Launchpad.new(project_root: nil, place: :outside, projects: [mono, app_a, app_b, app_c])

      assert outside.project_git == %{
               mono => %{branch: "main", changed: 3},
               app_a => %{branch: "main", changed: 2},
               app_b => %{branch: "main", changed: 1},
               app_c => %{branch: "main", changed: 0}
             }
    end

    test "subproject-scoped Git.Repo seeds only the scoped project, leaving parent and sibling counts unknown",
         %{tmp_dir: dir} do
      mono = Path.join(dir, "mono-sub")
      app_a = Path.join(mono, "apps/a")
      app_b = Path.join(mono, "apps/b")
      for p <- [mono, app_a, app_b], do: File.mkdir_p!(p)

      Minga.Git.Stub.set_root(mono, mono)
      Minga.Git.Stub.set_branch(mono, "feat/sub")

      Minga.Git.Stub.set_status(mono, [
        %Minga.Git.StatusEntry{path: "apps/a/one.ex", status: :modified, staged: false},
        %Minga.Git.StatusEntry{path: "apps/b/two.ex", status: :modified, staged: false}
      ])

      {:ok, repo_pid} = Minga.Git.Repo.ensure_started(mono, app_a)
      :ok = Minga.Git.Repo.await_refresh(repo_pid)

      on_exit(fn ->
        if pid = Minga.Git.Repo.lookup(mono) do
          DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        end

        Minga.Git.Stub.clear(mono)
      end)

      outside = Launchpad.new(project_root: nil, place: :outside, projects: [mono, app_a, app_b])

      assert outside.project_git == %{
               mono => %{branch: "feat/sub", changed: nil},
               app_a => %{branch: "feat/sub", changed: 1},
               app_b => %{branch: "feat/sub", changed: nil}
             }
    end

    test "opening Home for sibling app_b widens an app_a-scoped Git.Repo without losing app_a facts",
         %{tmp_dir: dir} do
      mono = Path.join(dir, "mono-switch")
      app_a = Path.join(mono, "apps/a")
      app_b = Path.join(mono, "apps/b")
      for p <- [mono, app_a, app_b], do: File.mkdir_p!(p)
      File.write!(Path.join(app_a, "mix.exs"), "")
      File.write!(Path.join(app_b, "mix.exs"), "")
      File.write!(Path.join(app_a, "one.ex"), "")
      File.write!(Path.join(app_b, "two.ex"), "")

      registry = :"mono_switch_events_#{System.unique_integer([:positive])}"
      start_supervised!({Minga.Events, name: registry})
      Minga.Events.subscribe(:git_status_changed, registry)

      Minga.Git.Stub.set_root(mono, mono)
      Minga.Git.Stub.set_root(app_a, mono)
      Minga.Git.Stub.set_root(app_b, mono)
      Minga.Git.Stub.set_branch(mono, "feat/mono")

      Minga.Git.Stub.set_status(mono, [
        %Minga.Git.StatusEntry{path: "apps/a/one.ex", status: :modified, staged: false},
        %Minga.Git.StatusEntry{path: "apps/b/two.ex", status: :added, staged: true},
        %Minga.Git.StatusEntry{path: "apps/b/three.ex", status: :untracked, staged: false}
      ])

      {:ok, repo_pid} = Minga.Git.Repo.ensure_started(mono, app_a, registry)
      :ok = Minga.Git.Repo.await_refresh(repo_pid)

      on_exit(fn ->
        if pid = Minga.Git.Repo.lookup(mono) do
          DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        end

        for p <- [app_b, app_a, mono], do: Minga.Git.Stub.clear(p)
      end)

      assert_receive {:minga_event, :git_status_changed,
                      %Minga.Events.GitStatusEvent{git_root: ^mono, entry_base_path: ^app_a}}

      home_a =
        Launchpad.new(
          project_root: app_a,
          place: :project,
          recents: ["one.ex"],
          projects: [],
          events_registry: registry
        )

      assert home_a.git == %{branch: "feat/mono", changed: 1}
      assert home_a.git_statuses == %{Path.join(app_a, "one.ex") => "M"}

      home_b =
        Launchpad.new(
          project_root: app_b,
          place: :project,
          recents: ["two.ex"],
          projects: [],
          events_registry: registry
        )

      assert home_b.git == %{branch: "feat/mono", changed: nil}

      base = MingaEditor.RenderPipeline.TestHelpers.base_state()

      base = %{
        base
        | workspace: MingaEditor.Session.State.set_launchpad(base.workspace, home_b)
      }

      input = MingaEditor.RenderPipeline.Input.from_editor_state(base)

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

      initial_b_model = MingaEditor.RenderModel.UI.EmptyStateBuilder.build(build_ctx)
      assert initial_b_model.git_branch == ""
      assert initial_b_model.git_changed_count == 0
      assert initial_b_model.status == "feat/mono"
      refute initial_b_model.status =~ "clean"

      failed_widen_event = %Minga.Events.GitStatusEvent{
        git_root: mono,
        entry_base_path: app_a,
        branch: "feat/mono",
        ahead: 0,
        behind: 0,
        entries: [
          %Minga.Git.StatusEntry{path: "one.ex", status: :modified, staged: false}
        ],
        entries_complete?: false
      }

      after_failed_widen_b = Launchpad.accept_git(home_b, failed_widen_event)
      assert after_failed_widen_b.git == %{branch: "feat/mono", changed: nil}

      failed_widen_ctx = %{
        build_ctx
        | workspace: MingaEditor.Session.State.set_launchpad(base.workspace, after_failed_widen_b)
      }

      failed_b_model = MingaEditor.RenderModel.UI.EmptyStateBuilder.build(failed_widen_ctx)
      assert failed_b_model.git_branch == ""
      assert failed_b_model.git_changed_count == 0
      assert failed_b_model.status == "feat/mono"
      refute failed_b_model.status =~ "clean"

      assert_receive {:minga_event, :git_status_changed,
                      %Minga.Events.GitStatusEvent{
                        git_root: ^mono,
                        entry_base_path: ^mono
                      } = widened_event}

      updated_b = Launchpad.accept_git(home_b, widened_event)
      assert updated_b.git == %{branch: "feat/mono", changed: 2}
      assert updated_b.git_statuses == %{Path.join(app_b, "two.ex") => "A"}

      updated_a = Launchpad.accept_git(home_a, widened_event)
      assert updated_a.git == %{branch: "feat/mono", changed: 1}
      assert updated_a.git_statuses == %{Path.join(app_a, "one.ex") => "M"}

      outside =
        Launchpad.new(
          project_root: nil,
          place: :outside,
          projects: [mono, app_a, app_b],
          events_registry: registry
        )

      assert outside.project_git == %{
               mono => %{branch: "feat/mono", changed: 3},
               app_a => %{branch: "feat/mono", changed: 1},
               app_b => %{branch: "feat/mono", changed: 2}
             }
    end
  end

  @tag :tmp_dir
  test "Launchpad.new reads resident Git status without waiting on a stalled Git.Repo process", %{
    tmp_dir: dir
  } do
    refreshed_proj = Path.join(dir, "refreshed-stalled")
    uninitialized_proj = Path.join(dir, "pending-stalled")
    File.mkdir_p!(refreshed_proj)
    File.mkdir_p!(uninitialized_proj)

    snapshot =
      Minga.Git.Repo.StatusSnapshot.new(%{
        git_root: refreshed_proj,
        entry_base_path: refreshed_proj,
        branch: "main",
        entries: [%Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}]
      })

    test_pid = self()

    # Publish both resident entries without a process that can answer repository calls.
    tracked_pid =
      start_supervised!(
        {Task,
         fn ->
           {:ok, _} = Registry.register(Minga.Git.Repo.Registry, refreshed_proj, snapshot)
           {:ok, _} = Registry.register(Minga.Git.Repo.Registry, uninitialized_proj, nil)
           send(test_pid, {:registered_repos, self()})

           receive do
             :stop -> :ok
           end
         end}
      )

    assert_receive {:registered_repos, ^tracked_pid}

    lp =
      Launchpad.new(
        project_root: nil,
        place: :outside,
        projects: [refreshed_proj, uninitialized_proj]
      )

    assert lp.project_git == %{
             refreshed_proj => %{branch: "main", changed: 1}
           }
  end

  @tag :tmp_dir
  test "Launchpad.new finds cached Git.Repo status through a symlinked project path", %{
    tmp_dir: dir
  } do
    real_proj = Path.join(dir, "real-repo")
    symlink_proj = Path.join(dir, "link-repo")
    File.mkdir_p!(Path.join(real_proj, "lib"))
    File.write!(Path.join(real_proj, "mix.exs"), "")
    File.ln_s!(real_proj, symlink_proj)

    {:ok, canonical_proj} = Minga.Project.Root.canonical_path(real_proj)
    Minga.Git.Stub.set_root(canonical_proj, canonical_proj)
    Minga.Git.Stub.set_branch(canonical_proj, "feat/symlink")

    Minga.Git.Stub.set_status(canonical_proj, [
      %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}
    ])

    {:ok, repo_pid} = Minga.Git.Repo.ensure_started(canonical_proj)
    :ok = Minga.Git.Repo.await_refresh(repo_pid)

    on_exit(fn ->
      if pid = Minga.Git.Repo.lookup(canonical_proj) do
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end

      Minga.Git.Stub.clear(canonical_proj)
    end)

    outside = Launchpad.new(project_root: nil, place: :outside, projects: [symlink_proj])
    assert outside.project_git == %{symlink_proj => %{branch: "feat/symlink", changed: 1}}

    project_home =
      Launchpad.new(project_root: symlink_proj, place: :project, recents: ["lib/a.ex"])

    assert project_home.git == %{branch: "feat/symlink", changed: 1}
    assert project_home.git_statuses == %{Path.join(canonical_proj, "lib/a.ex") => "M"}

    alias_file = Path.join(symlink_proj, "lib/a.ex")
    canonical_file = Path.join(canonical_proj, "lib/a.ex")

    assert canonical_file in Launchpad.expanded_candidate_paths(
             alias_file,
             symlink_proj,
             canonical_proj
           )

    abs_recent_home =
      Launchpad.new(project_root: symlink_proj, place: :project, recents: [alias_file])

    assert abs_recent_home.git_statuses == %{canonical_file => "M"}
  end

  @tag :tmp_dir
  test "in-repo directory symlink resolves to its canonical subproject scope without dropping changes",
       %{tmp_dir: dir} do
    repo = Path.join(dir, "inrepo-symlink-repo")
    docs = Path.join(repo, "docs")
    alias_dir = Path.join(repo, "alias")
    File.mkdir_p!(Path.join(repo, ".git"))
    File.mkdir_p!(docs)
    File.write!(Path.join(docs, "guide.md"), "# Guide\n")
    File.ln_s!(docs, alias_dir)

    {:ok, canonical_repo} = Minga.Project.Root.canonical_path(repo)
    {:ok, canonical_docs} = Minga.Project.Root.canonical_path(docs)

    registry = :"inrepo_symlink_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: registry})
    Minga.Events.subscribe(:git_status_changed, registry)

    Minga.Git.Stub.set_root(canonical_repo, canonical_repo)
    Minga.Git.Stub.set_root(canonical_docs, canonical_repo)
    Minga.Git.Stub.set_root(alias_dir, canonical_repo)
    Minga.Git.Stub.set_branch(canonical_repo, "main")

    Minga.Git.Stub.set_status(canonical_repo, [
      %Minga.Git.StatusEntry{path: "docs/guide.md", status: :modified, staged: false}
    ])

    on_exit(fn ->
      if pid = Minga.Git.Repo.lookup(canonical_repo) do
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end

      for p <- [alias_dir, canonical_docs, canonical_repo], do: Minga.Git.Stub.clear(p)
    end)

    folder_home =
      Launchpad.new(
        project_root: alias_dir,
        place: :folder,
        recents: ["guide.md"],
        projects: [],
        events_registry: registry
      )

    assert folder_home.root == alias_dir

    assert_receive {:minga_event, :git_status_changed,
                    %Minga.Events.GitStatusEvent{
                      git_root: ^canonical_repo,
                      entry_base_path: ^canonical_docs,
                      entries: [%Minga.Git.StatusEntry{path: "guide.md", status: :modified}]
                    } = event}

    updated = Launchpad.accept_git(folder_home, event)
    assert updated.git_statuses == %{Path.join(canonical_docs, "guide.md") => "M"}
  end

  @tag :tmp_dir
  test "outside Home snapshots cached branch and change count for tracked recent Git projects", %{
    tmp_dir: dir
  } do
    git_proj = Path.join(dir, "tracked")
    plain_proj = Path.join(dir, "plain")
    File.mkdir_p!(git_proj)
    File.mkdir_p!(plain_proj)

    Minga.Git.Stub.set_root(git_proj, git_proj)
    Minga.Git.Stub.set_branch(git_proj, "feat/live-home")

    Minga.Git.Stub.set_status(git_proj, [
      %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false},
      %Minga.Git.StatusEntry{path: "README.md", status: :untracked, staged: false}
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

    assert lp.project_git == %{
             git_proj => %{branch: "feat/live-home", changed: 2}
           }
  end

  @tag :tmp_dir
  test "parent Home resolves recent file Git statuses from nested owning repositories on entry and live updates",
       %{tmp_dir: dir} do
    parent = Path.join(dir, "parent-repo")
    nested = Path.join(parent, "nested-repo")
    File.mkdir_p!(Path.join(parent, ".git"))
    File.mkdir_p!(Path.join(nested, ".git"))
    File.mkdir_p!(Path.join(nested, "lib"))
    File.write!(Path.join(parent, "mix.exs"), "")
    File.write!(Path.join(parent, "README.md"), "parent\n")
    File.write!(Path.join(nested, "lib/a.ex"), "defmodule A, do: nil\n")
    File.write!(Path.join(nested, "lib/b.ex"), "defmodule B, do: nil\n")

    {:ok, canonical_parent} = Minga.Project.Root.canonical_path(parent)
    {:ok, canonical_nested} = Minga.Project.Root.canonical_path(nested)

    Minga.Git.Stub.set_root(canonical_parent, canonical_parent)
    Minga.Git.Stub.set_branch(canonical_parent, "main")

    Minga.Git.Stub.set_status(canonical_parent, [
      %Minga.Git.StatusEntry{path: "README.md", status: :modified, staged: false}
    ])

    Minga.Git.Stub.set_root(canonical_nested, canonical_nested)
    Minga.Git.Stub.set_branch(canonical_nested, "topic")

    Minga.Git.Stub.set_status(canonical_nested, [
      %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}
    ])

    {:ok, parent_repo} = Minga.Git.Repo.ensure_started(canonical_parent)
    {:ok, nested_repo} = Minga.Git.Repo.ensure_started(canonical_nested)
    :ok = Minga.Git.Repo.await_refresh(parent_repo)
    :ok = Minga.Git.Repo.await_refresh(nested_repo)

    on_exit(fn ->
      for root <- [canonical_nested, canonical_parent] do
        if pid = Minga.Git.Repo.lookup(root) do
          DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        end

        Minga.Git.Stub.clear(root)
      end
    end)

    # 1. Resident nested snapshot on entry while Home is opened in parent.
    lp =
      Launchpad.new(
        project_root: canonical_parent,
        place: :project,
        recents: ["README.md", "nested-repo/lib/a.ex", "nested-repo/lib/b.ex"],
        projects: []
      )

    assert lp.git == %{branch: "main", changed: 1}
    assert lp.git_statuses[Path.join(canonical_parent, "README.md")] == "M"
    assert lp.git_statuses[Path.join(canonical_nested, "lib/a.ex")] == "M"
    refute Map.has_key?(lp.git_statuses, Path.join(canonical_nested, "lib/b.ex"))

    # 2. Live nested update while Home is open leaves header on parent and updates nested files.
    nested_update = %Minga.Events.GitStatusEvent{
      git_root: canonical_nested,
      entry_base_path: canonical_nested,
      branch: "topic",
      ahead: 0,
      behind: 0,
      entries: [
        %Minga.Git.StatusEntry{path: "lib/b.ex", status: :untracked, staged: false}
      ]
    }

    after_nested = Launchpad.accept_git(lp, nested_update)
    assert after_nested.git == %{branch: "main", changed: 1}
    assert after_nested.git_statuses[Path.join(canonical_parent, "README.md")] == "M"
    refute Map.has_key?(after_nested.git_statuses, Path.join(canonical_nested, "lib/a.ex"))
    assert after_nested.git_statuses[Path.join(canonical_nested, "lib/b.ex")] == "?"

    # 3. Subsequent parent update leaves nested recent file status intact.
    parent_update = %Minga.Events.GitStatusEvent{
      git_root: canonical_parent,
      entry_base_path: canonical_parent,
      branch: "main",
      ahead: 0,
      behind: 0,
      entries: [
        %Minga.Git.StatusEntry{path: "README.md", status: :added, staged: true}
      ]
    }

    after_parent = Launchpad.accept_git(after_nested, parent_update)
    assert after_parent.git == %{branch: "main", changed: 1}
    assert after_parent.git_statuses[Path.join(canonical_parent, "README.md")] == "A"
    assert after_parent.git_statuses[Path.join(canonical_nested, "lib/b.ex")] == "?"
  end

  @tag :tmp_dir
  test "symlinked parent Home discovers and requests untracked nested Git repo for recent files",
       %{tmp_dir: dir} do
    real_parent = Path.join(dir, "real-parent")
    link_parent = Path.join(dir, "link-parent")
    nested = Path.join(real_parent, "nested")
    File.mkdir_p!(Path.join(real_parent, ".git"))
    File.mkdir_p!(Path.join(nested, ".git"))
    File.mkdir_p!(Path.join(nested, "lib"))
    File.write!(Path.join(real_parent, "mix.exs"), "")
    File.write!(Path.join(nested, "lib/a.ex"), "defmodule A, do: nil\n")
    File.ln_s!(real_parent, link_parent)

    {:ok, canonical_parent} = Minga.Project.Root.canonical_path(real_parent)
    {:ok, canonical_nested} = Minga.Project.Root.canonical_path(nested)

    registry = :"symlink_nested_git_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: registry})
    Minga.Events.subscribe(:git_status_changed, registry)

    Minga.Git.Stub.set_root(canonical_parent, canonical_parent)
    Minga.Git.Stub.set_branch(canonical_parent, "main")
    Minga.Git.Stub.set_status(canonical_parent, [])

    Minga.Git.Stub.set_root(canonical_nested, canonical_nested)
    Minga.Git.Stub.set_branch(canonical_nested, "topic")

    Minga.Git.Stub.set_status(canonical_nested, [
      %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}
    ])

    {:ok, parent_repo} = Minga.Git.Repo.ensure_started(canonical_parent)
    :ok = Minga.Git.Repo.await_refresh(parent_repo)

    on_exit(fn ->
      for root <- [canonical_nested, canonical_parent] do
        if pid = Minga.Git.Repo.lookup(root) do
          DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        end

        Minga.Git.Stub.clear(root)
      end
    end)

    lp =
      Launchpad.new(
        project_root: link_parent,
        place: :project,
        recents: ["nested/lib/a.ex"],
        projects: [],
        events_registry: registry
      )

    assert_receive {:minga_event, :git_status_changed,
                    %Minga.Events.GitStatusEvent{
                      git_root: ^canonical_nested,
                      branch: "topic"
                    } = nested_event}

    updated = Launchpad.accept_git(lp, nested_event)
    assert updated.git == %{branch: "main", changed: 0}
    assert updated.git_statuses[Path.join(canonical_nested, "lib/a.ex")] == "M"
  end

  @tag :tmp_dir
  test "discovers and requests untracked nested Git repo while parent repo is still pending initial refresh",
       %{tmp_dir: dir} do
    parent = Path.join(dir, "pending-parent")
    nested = Path.join(parent, "nested")
    File.mkdir_p!(Path.join(parent, ".git"))
    File.mkdir_p!(Path.join(nested, ".git"))
    File.mkdir_p!(Path.join(nested, "lib"))
    File.write!(Path.join(parent, "mix.exs"), "")
    File.write!(Path.join(parent, "README.md"), "parent\n")
    File.write!(Path.join(nested, "lib/a.ex"), "defmodule A, do: nil\n")

    {:ok, canonical_parent} = Minga.Project.Root.canonical_path(parent)
    {:ok, canonical_nested} = Minga.Project.Root.canonical_path(nested)

    registry = :"pending_parent_nested_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: registry})
    Minga.Events.subscribe(:git_status_changed, registry)

    Minga.Git.Stub.set_root(canonical_nested, canonical_nested)
    Minga.Git.Stub.set_branch(canonical_nested, "topic")

    Minga.Git.Stub.set_status(canonical_nested, [
      %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}
    ])

    test_pid = self()

    pending_parent =
      spawn_link(fn ->
        {:ok, _} = Registry.register(Minga.Git.Repo.Registry, canonical_parent, nil)
        send(test_pid, {:pending_registered, self()})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:pending_registered, ^pending_parent}

    on_exit(fn ->
      send(pending_parent, :stop)

      if pid = Minga.Git.Repo.lookup(canonical_nested) do
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end

      Minga.Git.Stub.clear(canonical_nested)
    end)

    lp =
      Launchpad.new(
        project_root: canonical_parent,
        place: :project,
        recents: ["README.md", "nested/lib/a.ex"],
        projects: [],
        events_registry: registry
      )

    assert_receive {:minga_event, :git_status_changed,
                    %Minga.Events.GitStatusEvent{
                      git_root: ^canonical_nested,
                      branch: "topic"
                    } = nested_event}

    after_nested = Launchpad.accept_git(lp, nested_event)
    assert after_nested.git_statuses[Path.join(canonical_nested, "lib/a.ex")] == "M"

    parent_event = %Minga.Events.GitStatusEvent{
      git_root: canonical_parent,
      entry_base_path: canonical_parent,
      branch: "main",
      ahead: 0,
      behind: 0,
      entries: [%Minga.Git.StatusEntry{path: "README.md", status: :added, staged: true}]
    }

    after_parent = Launchpad.accept_git(after_nested, parent_event)
    assert after_parent.git == %{branch: "main", changed: 1}
    assert after_parent.git_statuses[Path.join(canonical_parent, "README.md")] == "A"
    assert after_parent.git_statuses[Path.join(canonical_nested, "lib/a.ex")] == "M"
  end

  test "accept_git/2 counts all 2,500 changed paths but keeps statuses only for visible recents" do
    entries =
      for i <- 1..2_500 do
        path = if i == 2_500, do: "lib/target.ex", else: "lib/other_#{i}.ex"
        %Minga.Git.StatusEntry{path: path, status: :modified, staged: false}
      end

    event = %Minga.Events.GitStatusEvent{
      git_root: "/work/minga",
      entry_base_path: "/work/minga",
      branch: "main",
      ahead: 0,
      behind: 0,
      entries: entries
    }

    lp = home(recents: ["lib/target.ex"])
    updated = Launchpad.accept_git(lp, event)

    assert updated.git == %{branch: "main", changed: 2_500}
    assert updated.git_statuses == %{"/work/minga/lib/target.ex" => "M"}
    assert updated.git_status_roots == %{"/work/minga/lib/target.ex" => "/work/minga"}
  end

  test "accept_git/2 clears file badges in an incomplete scope without dropping unrelated nested repos and restores on recovery" do
    lp = %Launchpad{
      home(recents: ["lib/a.ex", "nested/lib/b.ex"])
      | git: %{branch: "main", changed: 1},
        root_git_root: "/work/minga",
        git_statuses: %{
          "/work/minga/lib/a.ex" => "M",
          "/work/minga/nested/lib/b.ex" => "M"
        },
        git_status_roots: %{
          "/work/minga/lib/a.ex" => "/work/minga",
          "/work/minga/nested/lib/b.ex" => "/work/minga/nested"
        }
    }

    incomplete_event = %Minga.Events.GitStatusEvent{
      git_root: "/work/minga",
      entry_base_path: "/work/minga",
      branch: "main",
      ahead: 0,
      behind: 0,
      entries: [%Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}],
      entries_complete?: false
    }

    cleared = Launchpad.accept_git(lp, incomplete_event)
    assert cleared.git == %{branch: "main", changed: nil}
    assert cleared.git_statuses == %{"/work/minga/nested/lib/b.ex" => "M"}
    assert cleared.git_status_roots == %{"/work/minga/nested/lib/b.ex" => "/work/minga/nested"}

    recovered_event = %Minga.Events.GitStatusEvent{
      git_root: "/work/minga",
      entry_base_path: "/work/minga",
      branch: "main",
      ahead: 0,
      behind: 0,
      entries: [%Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}],
      entries_complete?: true
    }

    recovered = Launchpad.accept_git(cleared, recovered_event)
    assert recovered.git == %{branch: "main", changed: 1}

    assert recovered.git_statuses == %{
             "/work/minga/nested/lib/b.ex" => "M",
             "/work/minga/lib/a.ex" => "M"
           }
  end

  describe "readiness and model summary isolation" do
    test "isolated provider_opts ignores global ModelDiscovery shared snapshot" do
      options = start_supervised!({Minga.Config.Options, name: nil})

      state =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> then(fn st ->
          %{
            st
            | interaction: %{st.interaction | options_server: options},
              agent_connection: %{
                st.agent_connection
                | agent_provider_module: MingaAgent.Providers.Native,
                  agent_provider_opts: [
                    credential_opts: [env: %{}, credentials_reader: fn _ -> {:ok, %{}} end],
                    model_resolver_opts: [
                      inference_routes: :"isolated_routes_#{System.unique_integer([:positive])}",
                      models: [],
                      providers: []
                    ]
                  ]
              }
          }
        end)
        |> MingaEditor.State.enter_empty_state()

      assert {:none, "", ""} = Launchpad.home_summary(state, state.workspace.launchpad)
    end

    test "default_candidate/2 skips Apple and Codex OAuth candidates to match ModelResolver.default_selection/1" do
      apple =
        MingaAgent.ModelCandidate.new(
          MingaAgent.Test.ModelSelectionFixture.selection(
            request_provider: :apple,
            origin: {:local, "apple", "system"},
            route_id: "apple/system",
            model_id: "system",
            model_provider: "apple",
            display_name: "Apple Intelligence (On Device)",
            credential: :none
          ),
          [],
          nil
        )

      codex =
        MingaAgent.ModelCandidate.new(
          MingaAgent.Test.ModelSelectionFixture.selection(
            request_provider: :openai_codex,
            model_id: "gpt-5.4",
            model_provider: "openai",
            display_name: "GPT 5.4",
            credential:
              MingaAgent.ModelSelection.Credential.OAuth.new("acct-1", "/work/minga/oauth.json")
          ),
          [],
          nil
        )

      openai =
        MingaAgent.ModelCandidate.new(
          MingaAgent.Test.ModelSelectionFixture.selection(
            request_provider: :openai,
            model_id: "gpt-6.1-sol",
            model_provider: "openai",
            display_name: "GPT 6.1 Sol"
          ),
          [],
          nil
        )

      assert Launchpad.default_candidate([apple, codex]) == nil
      assert Launchpad.default_candidate([apple, codex, openai]) == openai
    end

    test "an unavailable selected Native model reports :none even when another Native provider is configured" do
      options = start_supervised!({Minga.Config.Options, name: nil})

      apple_selection =
        MingaAgent.Test.ModelSelectionFixture.selection(
          request_provider: :apple,
          origin: {:local, "apple", "system"},
          route_id: "apple/system",
          model_id: "system",
          model_provider: "apple",
          display_name: "Apple Intelligence (On Device)",
          credential: :none
        )

      state =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> then(fn st ->
          %{
            st
            | interaction: %{st.interaction | options_server: options},
              agent_connection: %{
                st.agent_connection
                | agent_provider_module: MingaAgent.Providers.Native,
                  agent_provider_opts: [
                    credential_opts: [
                      env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
                      credentials_reader: fn _ -> {:ok, %{}} end
                    ],
                    model_resolver_opts: [
                      inference_routes:
                        :"apple_unavail_routes_#{System.unique_integer([:positive])}",
                      apple_discovery: {:error, :unsupported},
                      models: [],
                      providers: []
                    ]
                  ]
              }
          }
        end)
        |> MingaEditor.State.enter_empty_state()
        |> MingaEditor.Commands.Launchpad.select_model(apple_selection)

      assert {:none, "", ""} = Launchpad.home_summary(state, state.workspace.launchpad)
      assert Launchpad.any_provider_ready?(state)
      assert Launchpad.unavailable_reason(state) =~ "Apple Intelligence is unavailable"
    end

    test "authoritative empty :shared snapshot keeps Home :none even if a contributed route reports :ready with models: []" do
      defmodule EmptyModelsRoute do
        @behaviour MingaAgent.InferenceRoute

        @impl true
        def models(_config), do: []

        @impl true
        def discover(_config, _cred), do: {{:ready, "acct"}, []}

        @impl true
        def stream(_req), do: {:error, :unused}

        @impl true
        def classify_error(_err), do: {:provider_error, "unused"}
      end

      registry = :"empty_models_routes_#{System.unique_integer([:positive])}"
      start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry})

      {:ok, reporter} =
        MingaAgent.InferenceRouteRegistry.register(registry,
          source: {:extension, :empty_models},
          id: "empty_models",
          module: EmptyModelsRoute,
          display_name: "Empty Models Route"
        )

      :ok =
        MingaAgent.InferenceRouteRegistry.report_status(registry, reporter, {:ready, "acct"})

      options = start_supervised!({Minga.Config.Options, name: nil})

      state =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> then(fn st ->
          %{
            st
            | interaction: %{st.interaction | options_server: options},
              agent_connection: %{
                st.agent_connection
                | agent_provider_module: MingaAgent.Providers.Native,
                  agent_provider_opts: [
                    shared_discovery_fn: fn -> {:ok, [], nil, nil} end,
                    model_resolver_opts: [
                      inference_routes: registry,
                      models: [],
                      providers: []
                    ]
                  ]
              }
          }
        end)
        |> MingaEditor.State.enter_empty_state()

      assert {:none, "", ""} = Launchpad.home_summary(state, state.workspace.launchpad)
      refute Launchpad.any_provider_ready?(state)
    end

    test "mismatched extension_lookup ID and inconsistent discovery/route snapshots cannot produce send_ready?: true with empty selected_model_opts" do
      defmodule InconsistentRouteFixture do
        @behaviour MingaAgent.InferenceRoute

        @impl true
        def models(config), do: Keyword.get(config, :models, [])

        @impl true
        def discover(_config, _cred), do: {:unknown, []}

        @impl true
        def stream(_req), do: {:error, :unused}

        @impl true
        def classify_error(_err), do: {:provider_error, "unused"}
      end

      options = start_supervised!({Minga.Config.Options, name: nil})
      provider_registry = :"launchpad_provider_registry_#{System.unique_integer([:positive])}"
      start_supervised!({MingaAgent.ProviderRegistry, name: provider_registry})
      other_id = "other-ext-#{System.unique_integer([:positive])}"
      other_source = {:extension, String.to_atom(other_id)}

      assert {:ok, reporter} =
               MingaAgent.ProviderRegistry.register_with_reporter(provider_registry,
                 id: other_id,
                 source: other_source,
                 module: Minga.Test.StubProvider,
                 display_name: "Other Ext"
               )

      :ok =
        MingaAgent.ProviderRegistry.report_status(
          provider_registry,
          reporter,
          {:ready, "signed in"}
        )

      {:ok, other_entry} = MingaAgent.ProviderRegistry.cached_lookup(provider_registry, other_id)

      {:ok, _} = Minga.Config.Options.set(options, :agent_provider, "missing-ext")

      mismatched_state =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> then(fn st ->
          %{
            st
            | interaction: %{st.interaction | options_server: options},
              agent_connection: %{
                st.agent_connection
                | agent_provider_module: MingaAgent.Providers.Native,
                  agent_provider_opts: []
              }
          }
        end)
        |> MingaEditor.State.enter_empty_state()
        |> then(fn st ->
          cache = %{
            st.workspace.launchpad.readiness_cache
            | provider_id: "missing-ext",
              extension_lookup: {:ok, other_entry},
              extension_ready?: true,
              send_ready?: true,
              resolved_choice: {:provider, "missing-ext", "Other Ext"}
          }

          home = %{st.workspace.launchpad | readiness_cache: cache}
          %{st | workspace: MingaEditor.Session.State.set_launchpad(st.workspace, home)}
        end)

      refute Launchpad.send_ready?(mismatched_state)
      assert Launchpad.resolved_model_choice(mismatched_state) == nil
      assert MingaEditor.Commands.Launchpad.selected_model_opts(mismatched_state) == []

      assert Launchpad.unavailable_reason(mismatched_state) ==
               "missing-ext is no longer available."

      {:ok, _} = Minga.Config.Options.set(options, :agent_provider, :auto)

      inconsistent_native_cache =
        mismatched_state
        |> Launchpad.refresh_readiness()
        |> then(fn st ->
          cache = %{
            st.workspace.launchpad.readiness_cache
            | native?: true,
              send_ready?: true,
              resolved_choice: nil,
              provider_id: nil,
              extension_lookup: nil
          }

          home =
            %{st.workspace.launchpad | readiness_cache: cache}
            |> Launchpad.set_composer_text("Keep inconsistent draft")

          %{st | workspace: MingaEditor.Session.State.set_launchpad(st.workspace, home)}
        end)

      refute Launchpad.send_ready?(inconsistent_native_cache)
      assert Launchpad.resolved_model_choice(inconsistent_native_cache) == nil
      assert MingaEditor.Commands.Launchpad.selected_model_opts(inconsistent_native_cache) == []

      after_submit = MingaEditor.Commands.Launchpad.submit_composer(inconsistent_native_cache)
      assert after_submit.workspace.launchpad.composer_text == "Keep inconsistent draft"
      assert after_submit.conversations == %{}

      # Discovery returning a contributed candidate whose route status is :unknown must not become send_ready?.
      registry = :"inconsistent_routes_#{System.unique_integer([:positive])}"
      start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry})

      {:ok, _route_reporter} =
        MingaAgent.InferenceRouteRegistry.register(
          registry,
          source: {:extension, :inconsistent_route},
          id: "inconsistent_route",
          module: InconsistentRouteFixture,
          display_name: "Inconsistent Route"
        )

      contributed_candidate =
        MingaAgent.ModelCandidate.new(
          MingaAgent.Test.ModelSelectionFixture.selection(
            request_provider: :contributed,
            origin: {:contributed, "inconsistent_route", "m1"},
            route_id: "inconsistent_route/m1",
            model_id: "m1",
            model_provider: "inconsistent_route",
            provider_label: "Inconsistent Route",
            display_name: "Route Model",
            credential:
              MingaAgent.ModelSelection.Credential.RouteOwned.new("inconsistent_route", "acct")
          ),
          [],
          nil
        )

      unready_route_state =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> then(fn st ->
          %{
            st
            | interaction: %{st.interaction | options_server: options},
              agent_connection: %{
                st.agent_connection
                | agent_provider_module: MingaAgent.Providers.Native,
                  agent_provider_opts: [
                    shared_discovery_fn: fn -> {:ok, [contributed_candidate], nil, nil} end,
                    model_resolver_opts: [
                      inference_routes: registry,
                      models: [],
                      providers: []
                    ]
                  ]
              }
          }
        end)
        |> MingaEditor.State.enter_empty_state()
        |> Launchpad.refresh_readiness()

      refute Launchpad.send_ready?(unready_route_state)
      assert Launchpad.resolved_model_choice(unready_route_state) == nil
      assert MingaEditor.Commands.Launchpad.selected_model_opts(unready_route_state) == []

      # Refreshing readiness captures shared_discovery once so a changing fn cannot split send_ready? from opts.
      openai_candidate =
        MingaAgent.ModelCandidate.new(
          MingaAgent.Test.ModelSelectionFixture.selection(
            request_provider: :openai,
            model_id: "gpt-once",
            model_provider: "openai",
            display_name: "GPT Once"
          ),
          [],
          nil
        )

      counter = start_supervised!({Agent, fn -> 0 end}, id: :single_snapshot_counter)

      single_snapshot_state =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> then(fn st ->
          %{
            st
            | interaction: %{st.interaction | options_server: options},
              agent_connection: %{
                st.agent_connection
                | agent_provider_module: MingaAgent.Providers.Native,
                  agent_provider_opts: [
                    shared_discovery_fn: fn ->
                      n = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})

                      if n == 1,
                        do: {:ok, [openai_candidate], nil, nil},
                        else: {:ok, [], nil, nil}
                    end,
                    model_resolver_opts: [
                      inference_routes: registry,
                      models: [],
                      providers: []
                    ]
                  ]
              }
          }
        end)
        |> MingaEditor.State.enter_empty_state()

      assert Agent.get(counter, & &1) == 1
      assert Launchpad.send_ready?(single_snapshot_state) == true
      assert %MingaAgent.ModelSelection{} = Launchpad.resolved_model_choice(single_snapshot_state)

      assert [model: %MingaAgent.ModelSelection{}, provider_id: "native"] =
               MingaEditor.Commands.Launchpad.selected_model_opts(single_snapshot_state)
    end

    test "home_summary/2 reads pre-captured readiness without calling credentials_reader" do
      options = start_supervised!({Minga.Config.Options, name: nil}, id: :home_summary_pure_opts)

      state =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> then(fn st ->
          %{
            st
            | interaction: %{st.interaction | options_server: options},
              agent_connection: %{
                st.agent_connection
                | agent_provider_module: MingaAgent.Providers.Native,
                  agent_provider_opts: [
                    credential_opts: [
                      env: %{},
                      credentials_reader: fn _ -> raise "must not read credentials" end
                    ],
                    model_resolver_opts: [
                      inference_routes: :"pure_home_routes_#{System.unique_integer([:positive])}",
                      models: [],
                      providers: []
                    ]
                  ]
              }
          }
        end)

      home =
        Launchpad.new(place: :outside)
        |> Map.put(:readiness_cache, %{
          native?: false,
          any_native?: false,
          discovery_loading?: false,
          choice: nil,
          resolved_choice: nil,
          send_ready?: false,
          configured_provider: :auto,
          configured_model: nil,
          configured_resolution: :unconfigured,
          provider_id: nil,
          extension_lookup: nil,
          route_statuses: :unavailable,
          extension_ready?: false
        })

      assert {:none, "", ""} = Launchpad.home_summary(state, home)
      assert {:none, "", ""} = Launchpad.home_summary(state, Launchpad.new(place: :outside))
    end
  end
end
