defmodule Minga.Git.BackendOperationsTest do
  @moduledoc """
  Tests for Git mutations and stable history pagination.

  Uses a real temporary git repository (async: false) since these
  operations require actual git state. Each test creates a clean repo
  with committed files and verifies the git CLI-backed operations.
  """

  # async: false, spawns real git CLI processes, which can hit the BEAM erl_child_setup EPIPE race under concurrency.
  use ExUnit.Case, async: false

  @moduletag :heavy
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

  @tag :tmp_dir
  test "commit returns the new short hash, including for the first commit", %{tmp_dir: dir} do
    init_git_repo(dir)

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

  @tag :tmp_dir
  test "a pinned file history page does not shift after HEAD moves", %{tmp_dir: dir} do
    init_git_repo(dir)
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
    @tag :tmp_dir
    test "removes a staged file from the index", %{tmp_dir: dir} do
      init_git_repo(dir)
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

    @tag :tmp_dir
    test "unstages multiple files", %{tmp_dir: dir} do
      init_git_repo(dir)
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
    @tag :tmp_dir
    test "unstages all staged files", %{tmp_dir: dir} do
      init_git_repo(dir)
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
    @tag :tmp_dir
    test "discards changes to a tracked file", %{tmp_dir: dir} do
      init_git_repo(dir)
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

    @tag :tmp_dir
    test "removes an untracked file", %{tmp_dir: dir} do
      init_git_repo(dir)
      file = Path.join(dir, "new_file.txt")
      File.write!(file, "new content")
      assert File.exists?(file)

      assert :ok = Minga.Git.System.discard(dir, "new_file.txt")
      refute File.exists?(file)
    end

    @tag :tmp_dir
    test "returns error for nonexistent file", %{tmp_dir: dir} do
      init_git_repo(dir)

      result = Minga.Git.System.discard(dir, "nonexistent.txt")
      assert {:error, _} = result
    end
  end

  describe "stash operations" do
    @tag :tmp_dir
    test "saves tracked and untracked changes and pops them back", %{tmp_dir: dir} do
      init_git_repo(dir)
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

    @tag :tmp_dir
    test "returns a no-op error when there are no changes to stash", %{tmp_dir: dir} do
      init_git_repo(dir)
      file = Path.join(dir, "file.txt")
      File.write!(file, "original")
      git_cmd(dir, ["add", "."])
      git_cmd(dir, ["commit", "-m", "init"])

      assert {:error, "No changes to stash"} =
               Minga.Git.System.stash(dir, include_untracked: true)

      assert {:ok, []} = Minga.Git.System.stash_list(dir)
    end

    @tag :tmp_dir
    test "drops a stash by index", %{tmp_dir: dir} do
      init_git_repo(dir)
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
    @tag :tmp_dir
    test "returns a commit diff for commit: hash", %{tmp_dir: dir} do
      init_git_repo(dir)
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

    @tag :tmp_dir
    test "returns a commit diff when staged is explicitly false", %{tmp_dir: dir} do
      init_git_repo(dir)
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

    @tag :tmp_dir
    test "returns a path-specific commit diff when commit and path are given", %{tmp_dir: dir} do
      init_git_repo(dir)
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
    @tag :tmp_dir
    test "lists non-ignored untracked files inside collapsed untracked directories and Repo reports per-file counts",
         %{tmp_dir: dir} do
      init_git_repo(dir)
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

    @tag :tmp_dir
    test "lists untracked files for literal directory names starting with Git pathspec syntax", %{
      tmp_dir: dir
    } do
      init_git_repo(dir)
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

    @tag :tmp_dir
    test "expands 5,000 collapsed untracked directories with bounded argv and keeps exact directory matching",
         %{tmp_dir: dir} do
      init_git_repo(dir)
      File.write!(Path.join(dir, "tracked.ex"), "ok\n")
      {_, 0} = git_cmd(dir, ["add", "tracked.ex"])
      {_, 0} = git_cmd(dir, ["commit", "-m", "init"])

      for i <- 0..4_999 do
        sub = Path.join(dir, "dir_#{i}")
        :ok = File.mkdir_p(sub)
        :ok = File.write(Path.join(sub, "f.ex"), "ok\n")
      end

      unrequested_dir = Path.join(dir, "dir_10000")
      :ok = File.mkdir_p(unrequested_dir)
      :ok = File.write(Path.join(unrequested_dir, "extra.ex"), "extra\n")

      {:ok, canonical_dir} = Minga.Project.Root.canonical_path(dir)

      # Exact prefix matching: requesting dir_1/ must not match dir_10/, dir_100/, or dir_10000/.
      assert {:ok, ["dir_1/f.ex"]} =
               Minga.Git.System.untracked_files(canonical_dir, ["dir_1/"], [])

      # Requesting 5,000 directories must not fail with Argument list too long.
      requested_dirs = Enum.map(0..4_999, &"dir_#{&1}/")

      assert {:ok, expanded_files} =
               Minga.Git.System.untracked_files(canonical_dir, requested_dirs, [])

      assert Enum.count(expanded_files) == 5_000
      refute "dir_10000/extra.ex" in expanded_files

      # Full Repo refresh completes with entries_complete?: true across all 5,001 directories.
      Minga.Git.Stub.use_system(canonical_dir)

      events_registry = :"many_dirs_repo_events_#{System.unique_integer([:positive])}"
      start_supervised!({Minga.Events, name: events_registry})
      {:ok, repo_pid} = Minga.Git.Repo.ensure_started(canonical_dir, nil, events_registry)
      :ok = Minga.Git.Repo.await_refresh(repo_pid)

      on_exit(fn ->
        if pid = Minga.Git.Repo.lookup(canonical_dir) do
          DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        end

        Minga.Git.Stub.clear(canonical_dir)
      end)

      snapshot = Minga.Git.Repo.status_snapshot(repo_pid)
      assert snapshot.entries_complete?
      assert snapshot.degraded? == false
      assert Enum.count(snapshot.entries) == 5_001

      home =
        MingaEditor.State.Launchpad.new(
          project_root: canonical_dir,
          place: :project,
          recents: ["dir_1/f.ex"],
          projects: [],
          events_registry: events_registry
        )

      assert %{branch: "main", changed: 5_001} = home.git
      assert home.git_statuses[Path.join(canonical_dir, "dir_1/f.ex")] == "?"
    end

    @tag :tmp_dir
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

    @tag :tmp_dir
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

    @tag :tmp_dir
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

    @tag :tmp_dir
    test "real git checkout and file edit update Home even when Home read resident snapshot before Tracker processed buffer close",
         %{tmp_dir: dir} do
      {:ok, canonical_dir} = Minga.Project.Root.canonical_path(dir)
      init_git_repo(canonical_dir)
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
    @tag :tmp_dir
    test "clears ambient GIT_* location overrides and initializes only the target directory", %{
      tmp_dir: dir
    } do
      ambient = Path.join(dir, "ambient-hook-repo")
      target = Path.join(dir, "new-project")
      File.mkdir_p!(ambient)
      File.mkdir_p!(target)

      vars = [
        "GIT_DIR",
        "GIT_COMMON_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES"
      ]

      previous = Enum.map(vars, fn var -> {var, System.get_env(var)} end)

      on_exit(fn ->
        Enum.each(previous, fn
          {var, nil} -> System.delete_env(var)
          {var, val} -> System.put_env(var, val)
        end)
      end)

      System.put_env("GIT_DIR", Path.join(ambient, ".git"))
      System.put_env("GIT_COMMON_DIR", Path.join(ambient, ".git"))
      System.put_env("GIT_WORK_TREE", ambient)
      System.put_env("GIT_INDEX_FILE", Path.join(ambient, "index"))
      System.put_env("GIT_OBJECT_DIRECTORY", Path.join(ambient, "objects"))
      System.put_env("GIT_ALTERNATE_OBJECT_DIRECTORIES", Path.join(ambient, "alt"))

      assert :ok = Minga.Git.System.init_repo(target)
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

  defp init_git_repo(dir) do
    {_, 0} = System.cmd("git", ["init", "-b", "main"], cd: dir, env: @git_env)
    {_, 0} = System.cmd("git", ["config", "user.email", "test@test.com"], cd: dir, env: @git_env)
    {_, 0} = System.cmd("git", ["config", "user.name", "Test"], cd: dir, env: @git_env)
  end

  defp git_cmd(dir, args) do
    System.cmd("git", args, cd: dir, env: @git_env)
  end
end
