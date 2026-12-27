defmodule Minga.Git.BackendOperationsTest do
  @moduledoc """
  Tests for Git mutations and stable history pagination.

  Uses private copies of an unborn Git repository so each test can run real Git operations without sharing history or repeating initialization.
  """

  # async: false, spawns real git CLI processes, which can hit the BEAM erl_child_setup EPIPE race under concurrency.
  use ExUnit.Case, async: false

  @moduletag :heavy
  @moduletag :tmp_dir
  @moduletag timeout: 60_000

  # Isolate from CI runner's global git config
  @git_env [
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_AUTHOR_NAME", "Test"},
    {"GIT_AUTHOR_EMAIL", "test@test.com"},
    {"GIT_COMMITTER_NAME", "Test"},
    {"GIT_COMMITTER_EMAIL", "test@test.com"}
  ]

  setup_all do
    root = Minga.Test.TempDir.create!()
    {_, 0} = git_cmd(root, ["init", "-b", "main"])
    {_, 0} = git_cmd(root, ["config", "user.email", "test@test.com"])
    {_, 0} = git_cmd(root, ["config", "user.name", "Test"])
    %{git_template: Path.join(root, ".git")}
  end

  setup %{tmp_dir: dir, git_template: git_template} = context do
    if Map.get(context, :git_repo, true), do: File.cp_r!(git_template, Path.join(dir, ".git"))
    :ok
  end

  test "commit returns the new short hash, including for the first commit", %{tmp_dir: dir} do
    # Minga.Git.System.commit/2 uses the real global config, so keep the developer's signing and hooks out.
    hooks = Path.join(dir, ".no-hooks")
    File.mkdir_p!(hooks)
    {_, 0} = git_cmd(dir, ["config", "commit.gpgsign", "false"])
    {_, 0} = git_cmd(dir, ["config", "core.hooksPath", hooks])

    for message <- ["first", "second"] do
      File.write!(Path.join(dir, "file.txt"), message)
      git_cmd(dir, ["add", "file.txt"])

      assert {:ok, hash} = Minga.Git.System.commit(dir, message)
      {head, 0} = git_cmd(dir, ["rev-parse", "--short", "HEAD"])
      assert hash == String.trim(head)
    end
  end

  test "a pinned file history page does not shift after HEAD moves", %{tmp_dir: dir} do
    path = "file.txt"

    for message <- ["first", "second"] do
      File.write!(Path.join(dir, path), message)
      git_cmd(dir, ["add", path])
      git_cmd(dir, ["commit", "-m", message])
    end

    assert {:ok, [%{hash: revision, message: "second"}]} =
             Minga.Git.System.log(dir, count: 1)

    File.write!(Path.join(dir, path), "new head")
    git_cmd(dir, ["commit", "-am", "new head"])

    assert {:ok, [%{message: "first"}]} =
             Minga.Git.System.log(dir, count: 1, path: path, revision: revision, skip: 1)
  end

  describe "unstage/2" do
    test "removes a staged file from the index", %{tmp_dir: dir} do
      file = Path.join(dir, "file.txt")
      File.write!(file, "content")
      git_cmd(dir, ["add", "file.txt"])

      # Verify it's staged
      {output, 0} = git_cmd(dir, ["status", "--porcelain"])
      assert output =~ "A  file.txt"

      # Unstage it
      assert :ok = Minga.Git.System.unstage(dir, "file.txt")

      # Verify it's now untracked
      {output, 0} = git_cmd(dir, ["status", "--porcelain"])
      assert output =~ "?? file.txt"
    end

    test "unstages multiple files", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "a.txt"), "a")
      File.write!(Path.join(dir, "b.txt"), "b")
      git_cmd(dir, ["add", "a.txt", "b.txt"])

      assert :ok = Minga.Git.System.unstage(dir, ["a.txt", "b.txt"])

      {output, 0} = git_cmd(dir, ["status", "--porcelain"])
      assert output =~ "?? a.txt"
      assert output =~ "?? b.txt"
    end
  end

  describe "unstage_all/1" do
    test "unstages all staged files", %{tmp_dir: dir} do
      # Need an initial commit so HEAD exists for `git reset HEAD`
      File.write!(Path.join(dir, "init.txt"), "init")
      git_cmd(dir, ["add", "."])
      git_cmd(dir, ["commit", "-m", "init"])

      File.write!(Path.join(dir, "a.txt"), "a")
      File.write!(Path.join(dir, "b.txt"), "b")
      git_cmd(dir, ["add", "."])

      # Verify files are staged
      {output, 0} = git_cmd(dir, ["status", "--porcelain"])
      assert output =~ "A  a.txt"

      assert :ok = Minga.Git.System.unstage_all(dir)

      {output, 0} = git_cmd(dir, ["status", "--porcelain"])
      refute output =~ "A "
    end
  end

  describe "discard/2" do
    test "discards changes to a tracked file", %{tmp_dir: dir} do
      file = Path.join(dir, "file.txt")
      File.write!(file, "original")
      git_cmd(dir, ["add", "."])
      git_cmd(dir, ["commit", "-m", "init"])

      # Modify the file
      File.write!(file, "modified")
      {output, 0} = git_cmd(dir, ["status", "--porcelain"])
      assert output =~ " M file.txt"

      # Discard changes
      assert :ok = Minga.Git.System.discard(dir, "file.txt")

      # Verify content is restored
      assert File.read!(file) == "original"
      {output, 0} = git_cmd(dir, ["status", "--porcelain"])
      assert output == ""
    end

    test "removes an untracked file", %{tmp_dir: dir} do
      file = Path.join(dir, "new_file.txt")
      File.write!(file, "new content")
      assert File.exists?(file)

      assert :ok = Minga.Git.System.discard(dir, "new_file.txt")
      refute File.exists?(file)
    end

    test "returns error for nonexistent file", %{tmp_dir: dir} do
      result = Minga.Git.System.discard(dir, "nonexistent.txt")
      assert {:error, _} = result
    end
  end

  describe "stash operations" do
    test "saves tracked and untracked changes and pops them back", %{tmp_dir: dir} do
      file = Path.join(dir, "file.txt")
      untracked = Path.join(dir, "new.txt")
      File.write!(file, "original")
      git_cmd(dir, ["add", "."])
      git_cmd(dir, ["commit", "-m", "init"])

      File.write!(file, "modified")
      File.write!(untracked, "new")

      assert :ok = Minga.Git.System.stash(dir, include_untracked: true)
      assert File.read!(file) == "original"
      refute File.exists?(untracked)

      assert {:ok, [entry]} = Minga.Git.System.stash_list(dir)
      assert entry.index == 0
      assert entry.ref == "stash@{0}"
      assert entry.message =~ "WIP on main"

      assert :ok = Minga.Git.System.stash_pop(dir)
      assert File.read!(file) == "modified"
      assert File.read!(untracked) == "new"
    end

    test "returns a no-op error when there are no changes to stash", %{tmp_dir: dir} do
      file = Path.join(dir, "file.txt")
      File.write!(file, "original")
      git_cmd(dir, ["add", "."])
      git_cmd(dir, ["commit", "-m", "init"])

      assert {:error, "No changes to stash"} =
               Minga.Git.System.stash(dir, include_untracked: true)

      assert {:ok, []} = Minga.Git.System.stash_list(dir)
    end

    test "drops a stash by index", %{tmp_dir: dir} do
      file = Path.join(dir, "file.txt")
      File.write!(file, "original")
      git_cmd(dir, ["add", "."])
      git_cmd(dir, ["commit", "-m", "init"])
      File.write!(file, "modified")

      assert :ok = Minga.Git.System.stash(dir)
      assert {:ok, [_entry]} = Minga.Git.System.stash_list(dir)

      assert :ok = Minga.Git.System.stash_drop(dir, 0)
      assert {:ok, []} = Minga.Git.System.stash_list(dir)
    end
  end

  describe "diff/2" do
    test "returns a commit diff for commit: hash", %{tmp_dir: dir} do
      file = Path.join(dir, "file.txt")
      File.write!(file, "original\n")
      git_cmd(dir, ["add", "file.txt"])
      git_cmd(dir, ["commit", "-m", "init"])

      File.write!(file, "changed\n")
      git_cmd(dir, ["add", "file.txt"])
      git_cmd(dir, ["commit", "-m", "update"])

      {hash, 0} = git_cmd(dir, ["rev-parse", "HEAD"])
      assert {:ok, diff} = Minga.Git.System.diff(dir, commit: String.trim(hash))

      assert diff =~ "diff --git a/file.txt b/file.txt"
      assert diff =~ "+changed"
    end

    test "returns a commit diff when staged is explicitly false", %{tmp_dir: dir} do
      file = Path.join(dir, "file.txt")
      File.write!(file, "original\n")
      git_cmd(dir, ["add", "file.txt"])
      git_cmd(dir, ["commit", "-m", "init"])

      File.write!(file, "changed\n")
      git_cmd(dir, ["add", "file.txt"])
      git_cmd(dir, ["commit", "-m", "update"])

      {hash, 0} = git_cmd(dir, ["rev-parse", "HEAD"])
      commit = String.trim(hash)

      assert {:ok, diff} = Minga.Git.System.diff(dir, commit: commit, staged: false)

      assert diff =~ "diff --git a/file.txt b/file.txt"
      assert diff =~ "+changed"
    end

    test "returns a path-specific commit diff when commit and path are given", %{tmp_dir: dir} do
      file_a = Path.join(dir, "a.txt")
      file_b = Path.join(dir, "b.txt")
      File.write!(file_a, "a1\n")
      File.write!(file_b, "b1\n")
      git_cmd(dir, ["add", "."])
      git_cmd(dir, ["commit", "-m", "init"])

      File.write!(file_a, "a2\n")
      File.write!(file_b, "b2\n")
      git_cmd(dir, ["add", "."])
      git_cmd(dir, ["commit", "-m", "update"])

      {hash, 0} = git_cmd(dir, ["rev-parse", "HEAD"])
      assert {:ok, diff} = Minga.Git.System.diff(dir, commit: String.trim(hash), path: "a.txt")

      assert diff =~ "diff --git a/a.txt b/a.txt"
      assert diff =~ "+a2"
      refute diff =~ "b.txt"
    end
  end

  describe "untracked_files/3 and Repo expansion" do
    test "lists non-ignored untracked files inside collapsed untracked directories and Repo reports per-file counts",
         %{tmp_dir: dir} do
      File.write!(Path.join(dir, ".gitignore"), "*.tmp\n")
      File.write!(Path.join(dir, "tracked.ex"), "ok\n")
      git_cmd(dir, ["add", ".gitignore", "tracked.ex"])
      git_cmd(dir, ["commit", "-m", "init"])

      new_dir = Path.join(dir, "new_dir")
      File.mkdir_p!(new_dir)
      File.write!(Path.join(new_dir, "a.ex"), "a\n")
      File.write!(Path.join(new_dir, "b.ex"), "b\n")
      File.write!(Path.join(new_dir, "ignored.tmp"), "ignore\n")

      {:ok, canonical_dir} = Minga.Project.Root.canonical_path(dir)

      assert {:ok, [%Minga.Git.StatusEntry{path: "new_dir/", status: :untracked, staged: false}]} =
               Minga.Git.System.status(canonical_dir, untracked_mode: :normal)

      assert {:ok, ["new_dir/a.ex", "new_dir/b.ex"]} =
               Minga.Git.System.untracked_files(canonical_dir, ["new_dir/"], [])

      Minga.Git.Stub.use_system(canonical_dir)

      events_registry = :"system_repo_events_#{System.unique_integer([:positive])}"
      start_supervised!({Minga.Events, name: events_registry})
      {:ok, repo_pid} = Minga.Git.Repo.ensure_started(canonical_dir, nil, events_registry)
      :ok = Minga.Git.Repo.await_refresh(repo_pid)

      on_exit(fn ->
        if pid = Minga.Git.Repo.lookup(canonical_dir) do
          DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        end

        Minga.Git.Stub.clear(canonical_dir)
      end)

      assert [
               %Minga.Git.StatusEntry{path: "new_dir/a.ex", status: :untracked, staged: false},
               %Minga.Git.StatusEntry{path: "new_dir/b.ex", status: :untracked, staged: false}
             ] = Minga.Git.Repo.status(repo_pid)

      # Ignored recent files under new_dir/ do not receive an untracked badge on Home.
      home =
        MingaEditor.State.Launchpad.new(
          project_root: canonical_dir,
          place: :project,
          recents: ["new_dir/a.ex", "new_dir/ignored.tmp"],
          projects: [],
          events_registry: events_registry
        )

      assert %{branch: "main", changed: 2} = home.git
      assert home.git_statuses == %{Path.join(canonical_dir, "new_dir/a.ex") => "?"}
    end

    test "lists untracked files for literal directory names starting with Git pathspec syntax", %{
      tmp_dir: dir
    } do
      File.write!(Path.join(dir, "tracked.ex"), "ok\n")
      git_cmd(dir, ["add", "tracked.ex"])
      git_cmd(dir, ["commit", "-m", "init"])

      magic_dir = Path.join(dir, ":!magic_dir")
      File.mkdir_p!(magic_dir)
      File.write!(Path.join(magic_dir, "a.ex"), "a\n")

      {:ok, canonical_dir} = Minga.Project.Root.canonical_path(dir)

      assert {:ok, [":!magic_dir/a.ex"]} =
               Minga.Git.System.untracked_files(canonical_dir, [":!magic_dir/"], [])
    end

    test "5,000 requested directories use the same Git argv as one and match exact prefixes",
         %{tmp_dir: dir} do
      for name <- ["dir_1", "dir_10", "dir_100", "dir_10000"] do
        sub = Path.join(dir, name)
        File.mkdir!(sub)
        File.write!(Path.join(sub, "f.ex"), "ok\n")
      end

      requested_dirs =
        ["dir_1/" | Enum.map(0..4_996, &"absent_#{&1}/")] ++ ["dir_10/", "dir_100/"]

      observe_argv = fn argv ->
        send(self(), {:git_argv, argv})
        {:ok, argv}
      end

      Minga.Git.confined(observe_argv, fn ->
        assert {:ok, ["dir_1/f.ex"]} = Minga.Git.System.untracked_files(dir, ["dir_1/"], [])
        assert_received {:git_argv, argv}
        refute_received {:git_argv, _}

        assert {:ok, files} = Minga.Git.System.untracked_files(dir, requested_dirs, [])
        assert Enum.sort(files) == ["dir_1/f.ex", "dir_10/f.ex", "dir_100/f.ex"]
        assert_received {:git_argv, ^argv}
        refute_received {:git_argv, _}
      end)
    end

    @tag git_repo: false
    test "preserves last complete entries and flags degraded when untracked directory expansion times out",
         %{tmp_dir: dir} do
      Minga.Git.Stub.set_root(dir, dir)
      Minga.Git.Stub.set_branch(dir, "main")

      initial_entry = %Minga.Git.StatusEntry{path: "tracked.ex", status: :modified, staged: false}
      Minga.Git.Stub.set_status(dir, [initial_entry])

      Minga.Git.Stub.set_untracked_files(
        dir,
        {:error, "git ls-files failed: git command timed out after 2000ms"}
      )

      events_registry = :"timeout_expand_events_#{System.unique_integer([:positive])}"
      start_supervised!({Minga.Events, name: events_registry})
      {:ok, repo_pid} = Minga.Git.Repo.ensure_started(dir, nil, events_registry)
      :ok = Minga.Git.Repo.await_refresh(repo_pid)

      on_exit(fn ->
        if pid = Minga.Git.Repo.lookup(dir) do
          DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        end

        Minga.Git.Stub.clear(dir)
      end)

      assert [^initial_entry] = Minga.Git.Repo.status(repo_pid)
      assert {false, nil} = Minga.Git.Repo.degraded(repo_pid)

      Minga.Git.Stub.set_status(dir, [
        initial_entry,
        %Minga.Git.StatusEntry{path: "new_dir/", status: :untracked, staged: false}
      ])

      Minga.Git.Repo.refresh(repo_pid)
      :ok = Minga.Git.Repo.await_refresh(repo_pid)

      assert [^initial_entry] = Minga.Git.Repo.status(repo_pid)
      assert {true, :status_timeout} = Minga.Git.Repo.degraded(repo_pid)
    end

    @tag git_repo: false
    test "cold refresh whose branch succeeds and untracked directory expansion fails omits bogus zero count on Home",
         %{tmp_dir: dir} do
      Minga.Git.Stub.set_root(dir, dir)
      Minga.Git.Stub.set_branch(dir, "main")

      Minga.Git.Stub.set_status(dir, [
        %Minga.Git.StatusEntry{path: "new_dir/", status: :untracked, staged: false}
      ])

      Minga.Git.Stub.set_untracked_files(
        dir,
        {:error, "git ls-files failed: permission denied"}
      )

      events_registry = :"cold_fail_expand_events_#{System.unique_integer([:positive])}"
      start_supervised!({Minga.Events, name: events_registry})
      Minga.Events.subscribe(:git_status_changed, events_registry)

      {:ok, repo_pid} = Minga.Git.Repo.ensure_started(dir, nil, events_registry)
      :ok = Minga.Git.Repo.await_refresh(repo_pid)

      on_exit(fn ->
        if pid = Minga.Git.Repo.lookup(dir) do
          DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        end

        Minga.Git.Stub.clear(dir)
      end)

      assert_receive {:minga_event, :git_status_changed,
                      %Minga.Events.GitStatusEvent{
                        git_root: ^dir,
                        branch: "main",
                        entries: [],
                        entries_complete?: false
                      } = event}

      assert %Minga.Git.Repo.StatusSnapshot{
               branch: "main",
               entries: [],
               entries_complete?: false
             } = Minga.Git.Repo.status_snapshot(repo_pid)

      home =
        MingaEditor.State.Launchpad.new(
          project_root: dir,
          place: :project,
          recents: ["new_dir/a.ex"],
          projects: [],
          events_registry: events_registry
        )

      assert home.git == %{branch: "main", changed: nil}
      assert home.git_statuses == %{}

      after_event = MingaEditor.State.Launchpad.accept_git(home, event)
      assert after_event.git == %{branch: "main", changed: nil}
      assert after_event.git_statuses == %{}
    end

    @tag git_repo: false
    test "clean refresh followed by failed untracked directory expansion clears stale count on Home until recovery succeeds",
         %{tmp_dir: dir} do
      Minga.Git.Stub.set_root(dir, dir)
      Minga.Git.Stub.set_branch(dir, "main")
      Minga.Git.Stub.set_status(dir, [])
      Minga.Git.Stub.set_untracked_files(dir, {:ok, ["new_dir/a.ex"]})

      events_registry = :"clean_fail_recover_events_#{System.unique_integer([:positive])}"
      start_supervised!({Minga.Events, name: events_registry})
      Minga.Events.subscribe(:git_status_changed, events_registry)

      {:ok, repo_pid} = Minga.Git.Repo.ensure_started(dir, nil, events_registry)
      :ok = Minga.Git.Repo.await_refresh(repo_pid)

      on_exit(fn ->
        if pid = Minga.Git.Repo.lookup(dir) do
          DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        end

        Minga.Git.Stub.clear(dir)
      end)

      assert_receive {:minga_event, :git_status_changed,
                      %Minga.Events.GitStatusEvent{
                        git_root: ^dir,
                        entries: [],
                        entries_complete?: true
                      }}

      home =
        MingaEditor.State.Launchpad.new(
          project_root: dir,
          place: :project,
          recents: ["new_dir/a.ex"],
          projects: [dir],
          events_registry: events_registry
        )

      assert %{branch: "main", changed: 0} = home.git
      assert %{branch: "main", changed: 0} = home.project_git[dir]

      Minga.Git.Stub.set_untracked_files(
        dir,
        {:error, "git ls-files failed: permission denied"}
      )

      Minga.Git.Stub.set_status(dir, [
        %Minga.Git.StatusEntry{path: "new_dir/", status: :untracked, staged: false}
      ])

      Minga.Git.Repo.refresh(repo_pid)
      :ok = Minga.Git.Repo.await_refresh(repo_pid)

      assert_receive {:minga_event, :git_status_changed,
                      %Minga.Events.GitStatusEvent{
                        git_root: ^dir,
                        branch: "main",
                        entries_complete?: false
                      } = failed_event}

      cleared = MingaEditor.State.Launchpad.accept_git(home, failed_event)
      assert cleared.git == %{branch: "main", changed: nil}
      assert cleared.project_git[dir] == %{branch: "main", changed: nil}

      Minga.Git.Stub.set_untracked_files(dir, {:ok, ["new_dir/a.ex"]})
      Minga.Git.Repo.refresh(repo_pid)
      :ok = Minga.Git.Repo.await_refresh(repo_pid)

      assert_receive {:minga_event, :git_status_changed,
                      %Minga.Events.GitStatusEvent{
                        git_root: ^dir,
                        branch: "main",
                        entries: [%Minga.Git.StatusEntry{path: "new_dir/a.ex"}],
                        entries_complete?: true
                      } = recovered_event}

      recovered = MingaEditor.State.Launchpad.accept_git(cleared, recovered_event)
      assert %{branch: "main", changed: 1} = recovered.git
      assert %{branch: "main", changed: 1} = recovered.project_git[dir]
      assert recovered.git_statuses[Path.join(dir, "new_dir/a.ex")] == "?"
    end

    test "real git checkout and file edit update Home even when Home read resident snapshot before Tracker processed buffer close",
         %{tmp_dir: dir} do
      {:ok, canonical_dir} = Minga.Project.Root.canonical_path(dir)
      File.mkdir_p!(Path.join(canonical_dir, "lib"))
      File.write!(Path.join(canonical_dir, "mix.exs"), "defmodule R.MixProject, do: nil\n")
      file_a = Path.join(canonical_dir, "lib/a.ex")
      File.write!(file_a, "defmodule A, do: :ok\n")
      {_, 0} = git_cmd(canonical_dir, ["add", "."])
      {_, 0} = git_cmd(canonical_dir, ["commit", "-m", "init"])

      Minga.Git.Stub.use_system(canonical_dir)

      events_registry = :"real_git_home_race_events_#{System.unique_integer([:positive])}"
      start_supervised!({Minga.Events, name: events_registry})
      Minga.Events.subscribe(:git_status_changed, events_registry)
      tracker_table = :"real_git_home_race_table_#{System.unique_integer([:positive])}"

      project =
        start_supervised!(
          {Minga.Project,
           name: nil,
           subscribe: false,
           command_frecency: %{},
           startup_directory: canonical_dir,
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

      buf =
        start_supervised!(
          {Minga.Buffer.Process, file_path: file_a, events_registry: events_registry}
        )

      on_exit(fn ->
        if pid = Minga.Git.Repo.lookup(canonical_dir) do
          DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        end

        Minga.Git.Stub.clear(canonical_dir)
      end)

      Minga.Events.broadcast(
        :buffer_opened,
        %Minga.Events.BufferEvent{buffer: buf, path: file_a},
        events_registry
      )

      _ = :sys.get_state(tracker)
      repo_pid = Minga.Git.Repo.lookup(canonical_dir)
      assert is_pid(repo_pid)
      :ok = Minga.Git.Repo.await_refresh(repo_pid)

      assert_receive {:minga_event, :git_status_changed,
                      %Minga.Events.GitStatusEvent{
                        git_root: ^canonical_dir,
                        branch: "main",
                        entries: []
                      }}

      :sys.suspend(tracker)
      GenServer.stop(buf, :normal)

      home =
        MingaEditor.State.Launchpad.new(
          project_root: canonical_dir,
          place: :project,
          recents: ["lib/a.ex"],
          projects: [],
          events_registry: events_registry
        )

      assert %{branch: "main", changed: 0} = home.git

      :sys.resume(tracker)
      _ = :sys.get_state(tracker)

      live_repo = Minga.Git.Repo.lookup(canonical_dir)
      assert is_pid(live_repo)
      :ok = Minga.Git.Repo.await_refresh(live_repo)

      {_, 0} = git_cmd(canonical_dir, ["checkout", "-b", "topic"])
      File.write!(file_a, "defmodule A, do: :changed\n")
      Minga.Git.Repo.refresh(live_repo)
      :ok = Minga.Git.Repo.await_refresh(live_repo)

      assert_receive {:minga_event, :git_status_changed,
                      %Minga.Events.GitStatusEvent{
                        git_root: ^canonical_dir,
                        branch: "topic",
                        entries: [%Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified}]
                      } = event}

      updated = MingaEditor.State.Launchpad.accept_git(home, event)
      assert %{branch: "topic", changed: 1} = updated.git
      assert updated.git_statuses[file_a] == "M"

      :ok = MingaEditor.State.Launchpad.maybe_release_git_watches(updated, nil, events_registry)
      _ = :sys.get_state(tracker)
      assert Minga.Git.Repo.lookup(canonical_dir) == nil
    end
  end

  describe "init_repo/1" do
    @tag git_repo: false
    test "clears ambient GIT_* location overrides and initializes only the target directory", %{
      tmp_dir: dir
    } do
      ambient = Path.join(dir, "ambient-hook-repo")
      target = Path.join(dir, "new-project")
      File.mkdir_p!(ambient)
      File.mkdir_p!(target)

      ambient_env = [
        {"GIT_DIR", Path.join(ambient, ".git")},
        {"GIT_COMMON_DIR", Path.join(ambient, ".git")},
        {"GIT_WORK_TREE", ambient},
        {"GIT_INDEX_FILE", Path.join(ambient, "index")},
        {"GIT_OBJECT_DIRECTORY", Path.join(ambient, "objects")},
        {"GIT_ALTERNATE_OBJECT_DIRECTORIES", Path.join(ambient, "alt")}
      ]

      assert :ok = Minga.Git.System.init_repo(target, env: ambient_env)
      assert File.dir?(Path.join(target, ".git"))
      refute File.exists?(Path.join(ambient, ".git"))
      refute File.exists?(Path.join(ambient, "index"))
      refute File.exists?(Path.join(ambient, "objects"))

      symlink = Path.join(dir, "link-to-dir")
      File.ln_s!(Path.join(dir, "outside-target"), symlink)
      assert {:error, _msg} = Minga.Git.System.init_repo(symlink)
    end
  end

  # ── Helpers ──────────────────────────────────────────────────────────────

  defp git_cmd(dir, args) do
    System.cmd("git", args, cd: dir, env: @git_env)
  end
end
