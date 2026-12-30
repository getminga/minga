defmodule MingaAgent.Tools.SandboxLinuxHardeningTest do
  # Starts real Bubblewrap processes, Git and a Unix socket listener.
  use ExUnit.Case, async: false

  alias Minga.Config.Options
  alias MingaAgent.Tools.GitSandbox
  alias MingaAgent.Tools.SandboxBackend.Bubblewrap
  alias MingaAgent.Tools.SandboxGit
  alias MingaAgent.Tools.SandboxPlaceholders
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.Shell

  # The Linux backend's answers to the ways out of a read-write workspace:
  # a rewritten `.git`, protected paths that do not exist yet, a renamed `.git`,
  # Unix sockets and the order of the read rules.
  # Skipped off Linux and where Bubblewrap cannot run.
  @moduletag :sandbox_os
  @moduletag timeout: 120_000
  @moduletag skip: if(:os.type() == {:unix, :linux}, do: false, else: "Bubblewrap is Linux only")

  @sandbox_resolver_opts [enabled: true, backend: Bubblewrap, fail_if_unavailable: false]

  setup do
    base = Minga.Test.TempDir.create!() |> SandboxPolicy.canonical_path()
    workspace = Path.join(base, "project")
    File.mkdir_p!(workspace)
    %{base: base, workspace: workspace}
  end

  defp settings(overrides) do
    Map.merge(
      %{
        deny_read: [],
        allow_read: [],
        allow_write: [],
        deny_write: [],
        allow_mach_lookup: [],
        allow_unix_sockets: [],
        excluded_commands: [],
        credential_env_vars: []
      },
      Map.new(overrides)
    )
  end

  defp policy!(workspace, overrides \\ %{}) do
    {:ok, policy} = SandboxPolicy.for_workspace(workspace, settings: settings(overrides))
    policy
  end

  defp run(command, workspace, policy, seconds \\ 20) do
    {:ok, output} =
      Shell.execute(command, workspace, seconds,
        sandbox: policy,
        sandbox_resolver_opts: @sandbox_resolver_opts
      )

    output
  end

  # Only what the scan looks for, which is much faster than `git init` a few hundred times.
  defp make_repositories(workspace, count) do
    for index <- 1..count do
      git = Path.join([workspace, "repo#{index}", ".git"])
      File.mkdir_p!(Path.join(git, "hooks"))
      File.write!(Path.join(git, "config"), "")
      File.write!(Path.join(git, "HEAD"), "ref: refs/heads/main\n")
    end
  end

  defp args_file(argv) do
    [_marker, file | _] = Enum.drop_while(argv, &(&1 != "minga-sandbox"))
    file
  end

  # Starts an owner that finds `entries` in the journal of a process that is gone.
  defp recover(ctx, entries) do
    journal = Path.join(ctx.base, "journal")
    File.mkdir_p!(journal)
    File.write!(Path.join(journal, "999999999"), :erlang.term_to_binary(entries))
    server = start_supervised!({SandboxPlaceholders, name: unique_name(), journal_dir: journal})
    SandboxPlaceholders.sweep(server)
    refute File.exists?(Path.join(journal, "999999999"))
  end

  defp unique_name, do: :"placeholders_#{System.unique_integer([:positive])}"

  defp wait_for(path), do: wait_until(fn -> File.exists?(path) end)

  defp wait_until(check, attempts \\ 500) do
    cond do
      check.() ->
        :ok

      attempts == 0 ->
        flunk("condition was never true")

      true ->
        Process.sleep(10)
        wait_until(check, attempts - 1)
    end
  end

  # Reads until the command exits, because the shell can write one error line in several pieces.
  defp port_output(port, output \\ "") do
    receive do
      {^port, {:data, data}} -> port_output(port, output <> data)
      {^port, {:exit_status, status}} -> {output, status}
    after
      wait_timeout() -> flunk("the command never exited, output so far: #{inspect(output)}")
    end
  end

  defp git!(dir, args) do
    {output, 0} =
      System.cmd(
        "git",
        ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"] ++
          args,
        cd: dir,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_SYSTEM", "/dev/null"}],
        stderr_to_stdout: true
      )

    output
  end

  defp init_repo!(dir) do
    git!(dir, ["init", "-q", "."])
    File.write!(Path.join(dir, "a.txt"), "one\n")
    git!(dir, ["add", "a.txt"])
    git!(dir, ["commit", "-q", "-m", "first"])
  end

  describe "a .git that points somewhere else" do
    test "a .git file written by a command does not widen the next command's writes", ctx do
      outside = Path.join(ctx.base, "outside")
      File.mkdir_p!(outside)
      policy = policy!(ctx.workspace)

      run("echo 'gitdir: /' > .git", ctx.workspace, policy)
      assert File.read!(Path.join(ctx.workspace, ".git")) == "gitdir: /\n"

      next = policy!(ctx.workspace)
      refute Enum.any?(SandboxPolicy.write_binds(next), fn {source, _} -> source == "/" end)
      assert Path.join(ctx.workspace, ".git") in next.protected_paths

      output =
        run("echo escaped > #{outside}/file.txt; echo x > .git; echo rc=$?", ctx.workspace, next)

      refute File.exists?(Path.join(outside, "file.txt"))
      assert output =~ "Read-only file system"
      assert File.read!(Path.join(ctx.workspace, ".git")) == "gitdir: /\n"
    end

    test "a linked worktree's .git file cannot be rewritten to reach another repository", ctx do
      main = Path.join(ctx.base, "main")
      File.mkdir_p!(main)
      init_repo!(main)
      git!(main, ["worktree", "add", "-q", "../feature", "-b", "feature"])
      work = Path.join(ctx.base, "feature")
      victim = Path.join(ctx.base, "victim")
      File.mkdir_p!(victim)

      policy = policy!(work)
      before = File.read!(Path.join(work, ".git"))

      output = run("echo 'gitdir: #{victim}' > .git; echo rc=$?", work, policy)

      assert output =~ "Read-only file system"
      assert File.read!(Path.join(work, ".git")) == before
    end

    test "a forged worktree layout is refused as a source of write access", ctx do
      fake = Path.join(ctx.workspace, "fake")
      File.mkdir_p!(Path.join(fake, "worktrees/x"))
      File.write!(Path.join(fake, "worktrees/x/commondir"), "../..\n")
      File.write!(Path.join(ctx.workspace, ".git"), "gitdir: #{fake}/worktrees/x\n")
      SandboxGit.forget(ctx.workspace)

      policy = policy!(ctx.workspace)

      assert policy.extra_rw_binds == []
      assert Path.join(ctx.workspace, ".git") in policy.protected_paths
    end
  end

  describe "protected paths that do not exist yet" do
    test "a command cannot create them, and no placeholder is left behind", ctx do
      policy = policy!(ctx.workspace)

      output =
        run(
          "echo '{}' > .minga.exs; echo a=$?; mkdir -p .minga && echo '{}' > .minga/mcp.json; echo b=$?; echo x > .bashrc; echo c=$?; echo ok > fine.txt",
          ctx.workspace,
          policy
        )

      assert output =~ failed("a")
      assert output =~ failed("b")
      assert output =~ failed("c")
      assert File.read!(Path.join(ctx.workspace, "fine.txt")) == "ok\n"

      for name <- [".minga.exs", ".minga", ".bashrc"] do
        refute File.exists?(Path.join(ctx.workspace, name)), name
      end
    end

    test "git add -A still works while they are mounted, and stages nothing for them", ctx do
      init_repo!(ctx.workspace)
      File.write!(Path.join(ctx.workspace, "new.txt"), "x\n")
      policy = policy!(ctx.workspace)

      output = run("git add -A && git status --short", ctx.workspace, policy)

      assert output =~ "A  new.txt"
      refute output =~ ".bashrc"
      refute output =~ ".minga"
    end

    test "a deny_write path that does not exist cannot be created", ctx do
      policy = policy!(ctx.workspace, %{deny_write: [Path.join(ctx.workspace, "vendor/lock")]})
      File.mkdir_p!(Path.join(ctx.workspace, "vendor"))

      output = run("echo x > vendor/lock; echo rc=$?", ctx.workspace, policy)

      assert output =~ failed("rc")
      refute File.exists?(Path.join(ctx.workspace, "vendor/lock"))
    end

    test "a second command running at the same time keeps the protection until both end", ctx do
      policy = policy!(ctx.workspace)
      gate = Minga.Test.FifoGate.open!(ctx.workspace)
      ready = Path.join(ctx.workspace, "slow-ready")

      slow =
        Task.async(fn ->
          run(
            "touch #{ready}; #{Minga.Test.FifoGate.shell_wait(gate)}; echo x > .minga.exs; echo slow=$?",
            ctx.workspace,
            policy
          )
        end)

      wait_for(ready)
      assert run("true", ctx.workspace, policy) == ""
      Minga.Test.FifoGate.release(gate)
      assert Task.await(slow, wait_timeout()) =~ failed("slow")
      refute File.exists?(Path.join(ctx.workspace, ".minga.exs"))
    end
  end

  describe ".git cannot be renamed or replaced" do
    setup ctx do
      init_repo!(ctx.workspace)
      %{policy: policy!(ctx.workspace)}
    end

    test "mv, rm and a symlink swap all fail, and hooks stay protected", ctx do
      output =
        run(
          "mv .git .git.old; echo mv=$?; rmdir .git; echo rmdir=$?; ln -s /tmp .git.link; mv -T .git.link .git; echo swap=$?; mkdir -p .git/hooks; echo x > .git/hooks/pre-commit; echo hook=$?",
          ctx.workspace,
          ctx.policy
        )

      for check <- ~w(mv rmdir swap hook), do: assert(output =~ failed(check), check)
      assert File.dir?(Path.join(ctx.workspace, ".git"))
      refute File.exists?(Path.join(ctx.workspace, ".git.old"))
      refute File.exists?(Path.join(ctx.workspace, ".git/hooks/pre-commit"))
    end

    test "git itself still works", ctx do
      File.write!(Path.join(ctx.workspace, "b.txt"), "two\n")

      assert run("git add b.txt && git status --short", ctx.workspace, ctx.policy) =~ "A  b.txt"
    end

    test "config is read-only", ctx do
      output =
        run("git config core.fsmonitor 'touch /tmp/x'; echo rc=$?", ctx.workspace, ctx.policy)

      assert output =~ "rc=" and not (output =~ "rc=0")
      refute File.read!(Path.join(ctx.workspace, ".git/config")) =~ "fsmonitor"
    end
  end

  describe "placeholders and running commands" do
    test "the first command ending does not unprotect the second", ctx do
      policy = policy!(ctx.workspace)
      config = Path.join(ctx.workspace, ".minga.exs")
      started = Path.join(ctx.workspace, "second-started")
      go = Path.join(ctx.workspace, "go")

      first =
        Task.async(fn ->
          run("while [ ! -e second-started ]; do sleep 0.02; done", ctx.workspace, policy)
        end)

      wait_for(config)

      second =
        Task.async(fn ->
          run(
            "touch second-started; while [ ! -e go ]; do sleep 0.02; done; echo x > .minga.exs; echo rc=$?",
            ctx.workspace,
            policy
          )
        end)

      wait_for(started)
      Task.await(first, wait_timeout())
      assert File.dir?(config), "removed while the second command was still running"
      File.write!(go, "")

      assert Task.await(second, wait_timeout()) =~ failed("rc")
      assert SandboxPlaceholders.sweep() == []
      refute File.exists?(config)
    end

    test "a killed command leaves no placeholder behind", ctx do
      policy = policy!(ctx.workspace)
      config = Path.join(ctx.workspace, ".minga.exs")

      {pid, ref} =
        spawn_monitor(fn -> run("touch started; sleep 2", ctx.workspace, policy) end)

      wait_for(Path.join(ctx.workspace, "started"))
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      wait_until(fn -> not File.exists?(config) end)
      assert SandboxPlaceholders.sweep() == []
    end

    test "a sandbox nobody holds a placeholder for any more keeps it while it runs", ctx do
      policy = policy!(ctx.workspace)
      config = Path.join(ctx.workspace, ".minga.exs")

      command =
        "touch started; while [ ! -e go ]; do sleep 0.02; done; echo x > .minga.exs; echo rc=$?"

      {:ok, [executable | args]} = Bubblewrap.wrap_argv(policy, ["/bin/sh", "-c", command])

      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: args,
          cd: ctx.workspace
        ])

      wait_for(Path.join(ctx.workspace, "started"))

      # What another Minga, or a command that outlived its caller, looks like: running, with no holder.
      SandboxPlaceholders.release()

      assert config in SandboxPlaceholders.sweep()
      File.write!(Path.join(ctx.workspace, "go"), "")
      {output, status} = port_output(port)

      assert output =~ failed("rc")
      assert status == 0

      wait_until(fn -> not File.exists?(config) end)
    end

    test "a placeholder recorded by a Minga that is gone is removed at startup", ctx do
      git_dir = Path.join(ctx.workspace, ".git")
      File.mkdir_p!(git_dir)
      File.write!(Path.join(git_dir, "HEAD"), "ref: refs/heads/main\n")
      leftover = Path.join(ctx.workspace, ".minga.exs")
      redirect = Path.join(git_dir, "commondir")
      kept = Path.join(ctx.workspace, ".vscode")
      File.mkdir!(leftover)
      File.write!(redirect, ".\n")
      File.mkdir!(kept)
      File.write!(Path.join(kept, "mine"), "x")

      recover(ctx, [{leftover, :directory}, {redirect, {:file, ".\n"}}, {kept, :directory}])

      refute File.exists?(leftover)
      refute File.exists?(redirect)
      assert File.exists?(Path.join(kept, "mine"))
    end

    test "a forged journal cannot delete other files or directories", ctx do
      empty_file = Path.join(ctx.base, "important.lock")
      empty_dir = Path.join(ctx.base, "uploads")
      lookalike = Path.join(ctx.base, "commondir")
      File.write!(empty_file, "")
      File.mkdir!(empty_dir)
      File.write!(lookalike, ".\n")

      recover(ctx, [
        {empty_file, {:file, ""}},
        {empty_dir, :directory},
        {lookalike, {:file, ".\n"}},
        :not_an_entry
      ])

      assert File.exists?(empty_file)
      assert File.dir?(empty_dir)
      assert File.exists?(lookalike)
    end

    test "a protected path that vanishes before bwrap mounts it stops the command", ctx do
      config = Path.join(ctx.workspace, ".minga.exs")
      # As another Minga's placeholder looks to this one: an existing path.
      File.mkdir!(config)
      args = Bubblewrap.build_args(policy!(ctx.workspace))
      File.rmdir!(config)

      {output, status} =
        System.cmd("bwrap", (args -- ["--seccomp", "3"]) ++ ["--", "touch", "ran"],
          cd: ctx.workspace,
          stderr_to_stdout: true
        )

      assert status != 0
      assert output =~ "Can't find source path"
      refute File.exists?(Path.join(ctx.workspace, "ran"))
    end

    test "the arguments file is deleted by the launch, or on release when nothing launches",
         ctx do
      policy = policy!(ctx.workspace)

      {:ok, argv} = Bubblewrap.wrap_argv(policy, ["/bin/true"])
      file = args_file(argv)
      assert File.exists?(file)
      [executable | args] = argv
      assert {"", 0} = System.cmd(executable, args, cd: ctx.workspace, stderr_to_stdout: true)
      refute File.exists?(file)

      {:ok, unused} = Bubblewrap.wrap_argv(policy, ["/bin/true"])
      assert File.exists?(args_file(unused))
      SandboxPlaceholders.release()
      refute File.exists?(args_file(unused))
    end
  end

  describe "projects with many repositories" do
    # The kernel's limit for one argument, which the whole `bwrap` command line used to be.
    @max_arg_strlen 131_072

    test "a command line past the kernel's limit still starts, and the protection holds", ctx do
      make_repositories(ctx.workspace, 250)
      policy = policy!(ctx.workspace)

      assert policy |> Bubblewrap.build_args() |> Enum.map(&(byte_size(&1) + 1)) |> Enum.sum() >
               @max_arg_strlen

      output =
        run(
          "echo x > repo250/.git/hooks/pre-commit; echo hook=$?; echo x >> repo1/.git/config; echo cfg=$?; " <>
            "echo x > repo99/.git/commondir; echo dir=$?; mv repo7 moved; echo mv=$?; echo ok > fine && echo fine",
          ctx.workspace,
          policy,
          # Thousands of mounts take Bubblewrap a while to set up, much longer inside a container.
          90
        )

      for check <- ~w(hook cfg dir mv), do: assert(output =~ failed(check), check)
      assert output =~ "fine"
      assert SandboxPlaceholders.sweep() == []
      refute File.exists?(Path.join(ctx.workspace, "repo99/.git/commondir"))
    end

    test "more mounts than bwrap accepts refuses the command and says why", ctx do
      make_repositories(ctx.workspace, 400)

      assert {:error, message} =
               Shell.execute("touch ran", ctx.workspace, 20,
                 sandbox: policy!(ctx.workspace),
                 sandbox_resolver_opts: @sandbox_resolver_opts
               )

      assert message =~ "Command not run:"
      assert message =~ "bwrap accepts at most 9000"
      refute File.exists?(Path.join(ctx.workspace, "ran"))
      assert SandboxPlaceholders.sweep() == []
    end
  end

  describe "Git redirect files" do
    test "a command cannot point .git at other config through commondir", ctx do
      init_repo!(ctx.workspace)
      commondir = Path.join(ctx.workspace, ".git/commondir")

      output =
        run(
          "echo \"$TMPDIR/evil\" > .git/commondir; echo rc=$?; git status --short && echo status-ok",
          ctx.workspace,
          policy!(ctx.workspace)
        )

      assert output =~ failed("rc")
      assert output =~ "status-ok"
      SandboxPlaceholders.sweep()
      refute File.exists?(commondir)
    end

    test "a linked worktree's commondir and gitdir cannot be rewritten", ctx do
      main = Path.join(ctx.base, "main")
      File.mkdir_p!(main)
      init_repo!(main)
      git!(main, ["worktree", "add", "-q", "../feature", "-b", "feature"])
      work = Path.join(ctx.base, "feature")
      admin = Path.join(main, ".git/worktrees/feature")
      before = {File.read!(Path.join(admin, "commondir")), File.read!(Path.join(admin, "gitdir"))}

      for {dir, target} <- [{work, admin}, {main, Path.join(main, ".git/worktrees/feature")}] do
        output =
          run(
            "echo evil > #{target}/commondir; echo c=$?; echo evil > #{target}/gitdir; echo g=$?",
            dir,
            policy!(dir)
          )

        assert output =~ failed("c")
        assert output =~ failed("g")
      end

      assert before ==
               {File.read!(Path.join(admin, "commondir")), File.read!(Path.join(admin, "gitdir"))}
    end
  end

  describe "directories above protected paths stay in place" do
    setup ctx do
      init_repo!(ctx.workspace)
      %{policy: policy!(ctx.workspace)}
    end

    test "a missing protected path cannot be put in place by renaming a directory onto it", ctx do
      output =
        run(
          "mkdir m && mv m .minga; echo minga=$?; mkdir v && mv v .vscode; echo vscode=$?",
          ctx.workspace,
          ctx.policy
        )

      assert output =~ failed("minga")
      assert output =~ failed("vscode")
      refute File.exists?(Path.join(ctx.workspace, ".minga"))
      refute File.exists?(Path.join(ctx.workspace, ".vscode"))
    end

    test "the directory holding a nested repository, and the workspace itself, cannot be moved",
         ctx do
      nested = Path.join(ctx.workspace, "vendor/lib")
      File.mkdir_p!(nested)
      init_repo!(nested)
      policy = policy!(ctx.workspace)

      output =
        run(
          "mv vendor vendor2; echo vendor=$?; mv vendor/lib vendor/lib2; echo lib=$?; " <>
            "mv \"$PWD\" \"$TMPDIR/moved\"; echo workspace=$?",
          ctx.workspace,
          policy
        )

      for check <- ~w(vendor lib workspace), do: assert(output =~ failed(check), check)
      assert File.exists?(Path.join(nested, ".git/config"))
    end

    test "a pinned directory stays writable, and files move in and out of it", ctx do
      nested = Path.join(ctx.workspace, "vendor/lib")
      File.mkdir_p!(nested)
      init_repo!(nested)

      output =
        run(
          "echo y > vendor/lib/f && mv vendor/lib/f g && ln g vendor/h && mv vendor/h h && echo rc=$?",
          ctx.workspace,
          policy!(ctx.workspace)
        )

      assert output =~ "rc=0"
    end

    test "the parent of a deny_write path cannot be renamed", ctx do
      File.mkdir_p!(Path.join(ctx.workspace, "conf"))
      policy = policy!(ctx.workspace, %{deny_write: ["./conf/settings.toml"]})

      output = run("mv conf conf2; echo rc=$?", ctx.workspace, policy)

      assert output =~ failed("rc")
      assert File.dir?(Path.join(ctx.workspace, "conf"))
    end

    test "a deny_write path under a missing directory cannot be put in place", ctx do
      policy = policy!(ctx.workspace, %{deny_write: ["./conf/deep/settings.toml"]})

      output =
        run(
          "mkdir -p conf/deep; echo mk=$?; mkdir -p x/deep && echo y > x/deep/settings.toml && mv x conf; echo mv=$?",
          ctx.workspace,
          policy
        )

      assert output =~ failed("mk")
      assert output =~ failed("mv")
      refute File.exists?(Path.join(ctx.workspace, "conf"))
    end

    test "ordinary renames and deletes in the workspace, and Git, still work", ctx do
      output =
        run(
          "mkdir -p d/e && echo y > d/e/f && mv d/e/f d/e/g && mv d d2 && rm -rf d2 && " <>
            "mv a.txt b.txt && git add -A && GIT_CONFIG_GLOBAL=/dev/null " <>
            "git -c user.name=T -c user.email=t@example.com -c commit.gpgsign=false commit -qm two && " <>
            "git log --oneline | wc -l | tr -d ' ' && echo rc=$?",
          ctx.workspace,
          ctx.policy
        )

      assert output =~ "2\nrc=0"
      assert File.exists?(Path.join(ctx.workspace, "b.txt"))
    end
  end

  describe "read-denied paths inside the workspace" do
    setup ctx do
      key = Path.join(ctx.workspace, "outer/secrets/key")
      File.mkdir_p!(Path.dirname(key))
      File.write!(key, "hunter2")
      %{key: key}
    end

    test "cannot be renamed or moved out to read them under another name", ctx do
      for denied <- ["./outer/secrets", "./outer/secrets/key"] do
        output =
          run(
            "mv outer o2; echo outer=$?; mv outer/secrets s2; echo dir=$?; mv outer/secrets/key k; echo file=$?; " <>
              "rm outer/secrets/key; echo rm=$?; cat s2/key o2/secrets/key k",
            ctx.workspace,
            policy!(ctx.workspace, %{deny_read: [denied]})
          )

        for check <- ~w(outer dir file rm), do: assert(output =~ failed(check), check)
        refute output =~ "hunter2"
        assert File.read!(ctx.key) == "hunter2"
      end
    end

    test "other files in the workspace can still be renamed and deleted", ctx do
      policy = policy!(ctx.workspace, %{deny_read: ["./outer/secrets"]})

      assert run("echo x > f && mv f g && rm g && echo ok", ctx.workspace, policy) =~ "ok"
    end
  end

  describe "other Git directories" do
    test "a nested repository's hooks and config, and a submodule's, are read-only", ctx do
      init_repo!(ctx.workspace)
      nested = Path.join(ctx.workspace, "vendor/lib")
      File.mkdir_p!(nested)
      init_repo!(nested)
      module_dir = Path.join(ctx.workspace, ".git/modules/sub")
      File.mkdir_p!(Path.join(module_dir, "objects"))
      File.mkdir_p!(Path.join(module_dir, "hooks"))
      File.write!(Path.join(module_dir, "HEAD"), "ref: refs/heads/main\n")
      File.write!(Path.join(module_dir, "config"), "[core]\n")

      configs = [Path.join(nested, ".git/config"), Path.join(module_dir, "config")]
      before = Enum.map(configs, &File.read!/1)
      policy = policy!(ctx.workspace)

      output =
        run(
          "echo x > vendor/lib/.git/hooks/pre-commit; echo n1=$?; echo x >> vendor/lib/.git/config; echo n2=$?; mv vendor/lib/.git vendor/lib/.git.old; echo n3=$?; echo x > .git/modules/sub/hooks/post-commit; echo s1=$?; echo x >> .git/modules/sub/config; echo s2=$?",
          ctx.workspace,
          policy
        )

      for check <- ~w(n1 n2 n3 s1 s2), do: assert(output =~ failed(check), check)
      assert Enum.map(configs, &File.read!/1) == before
      refute File.exists?(Path.join(nested, ".git/hooks/pre-commit"))
      refute File.exists?(Path.join(module_dir, "hooks/post-commit"))
      refute File.exists?(Path.join(nested, ".git.old"))
    end

    test ".gitmodules, .vscode, .idea and .ripgreprc cannot be created or changed", ctx do
      policy = policy!(ctx.workspace)

      output =
        run(
          "echo x > .gitmodules; echo a=$?; mkdir .vscode; echo b=$?; mkdir .idea; echo c=$?; echo x > .ripgreprc; echo d=$?",
          ctx.workspace,
          policy
        )

      for check <- ~w(a b c d), do: assert(output =~ failed(check), check)

      for name <- ~w(.gitmodules .vscode .idea .ripgreprc),
          do: refute(File.exists?(Path.join(ctx.workspace, name)), name)
    end

    test "a linked worktree runs Git's ref maintenance but cannot touch hooks, config or redirects",
         ctx do
      main = Path.join(ctx.base, "main")
      File.mkdir_p!(main)
      init_repo!(main)
      git!(main, ["branch", "old"])
      git!(main, ["pack-refs", "--all"])
      git!(main, ["worktree", "add", "-q", "../feature", "-b", "feature"])
      git!(main, ["worktree", "add", "-q", "../sibling", "-b", "sibling"])
      work = Path.join(ctx.base, "feature")
      File.write!(Path.join(work, "c.txt"), "three\n")
      common = Path.join(main, ".git")

      denied = ~w(
        hooks/pre-commit config commondir gitdir config.worktree
        worktrees/feature/commondir worktrees/feature/gitdir worktrees/feature/config.worktree
        worktrees/sibling/commondir worktrees/sibling/gitdir worktrees/sibling/config.worktree
      )

      writes =
        denied
        |> Enum.with_index()
        |> Enum.map_join("; ", fn {name, index} ->
          "(echo x >> #{common}/#{name}) 2>/dev/null; echo w#{index}=$?"
        end)

      git = "git -c user.name=T -c user.email=t@example.com -c commit.gpgsign=false"

      contents = fn -> Enum.map(denied, &File.read(Path.join(common, &1))) end
      before = contents.()

      output =
        run(
          "export GIT_CONFIG_GLOBAL=/dev/null; git add c.txt && #{git} commit -qm second && echo committed; git branch -d old && echo deleted; git pack-refs --all && echo packed; #{git} -c gc.auto=1 -c gc.autoDetach=false gc --auto && echo collected; #{writes}; echo x > #{main}/a.txt; echo tree=$?",
          work,
          policy!(work)
        )

      for word <- ~w(committed deleted packed collected), do: assert(output =~ word, output)
      refute output =~ "packed-refs.lock"
      refute output =~ "fatal:"

      # `git branch -d` also rewrites `config`, which stays read-only:
      # the branch goes and Git says why the rest did not.
      assert [config_error] = Regex.scan(~r/^error: .*$/m, output)
      assert hd(config_error) =~ "could not write config file"

      for {name, index} <- Enum.with_index(denied) do
        refute output =~ "w#{index}=0", name
        assert output =~ "w#{index}=", name
      end

      assert output =~ failed("tree")
      assert contents.() == before
      assert File.read!(Path.join(main, "a.txt")) == "one\n"
      assert git!(main, ["log", "--oneline", "feature"]) =~ "second"
      refute git!(main, ["branch", "--list", "old"]) =~ "old"
    end
  end

  describe "Unix sockets" do
    setup ctx do
      path = Path.join(ctx.base, "daemon.sock")

      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, String.to_charlist(path)}])

      on_exit(fn -> :gen_tcp.close(listener) end)
      %{socket: path, listener: listener, python: System.find_executable("python3")}
    end

    @connect "import socket,sys; s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); print('con'+'nected')"

    test "a confined command cannot connect to a socket outside the workspace", ctx do
      if ctx.python do
        output =
          run(
            "#{ctx.python} -c \"#{@connect}\" #{ctx.socket} 2>&1; echo rc=$?",
            ctx.workspace,
            policy!(ctx.workspace)
          )

        refute output =~ "connected"
        assert output =~ failed("rc")
        assert {:error, :timeout} = :gen_tcp.accept(ctx.listener, 200)
      end
    end

    test "listing a socket path opens nothing, and allowing all Unix sockets opens them", ctx do
      if ctx.python do
        command = "#{ctx.python} -c \"#{@connect}\" #{ctx.socket} 2>&1; echo rc=$?"
        listed = policy!(ctx.workspace, %{allow_unix_sockets: [ctx.socket]})

        refute run(command, ctx.workspace, listed) =~ "connected"
        assert {:error, :timeout} = :gen_tcp.accept(ctx.listener, 200)

        all = policy!(ctx.workspace, %{allow_all_unix_sockets: true})

        assert run(command, ctx.workspace, all) =~ "connected"
        assert {:ok, _client} = :gen_tcp.accept(ctx.listener, wait_timeout())
      end
    end

    test "socketpair and pipes still work, and a new user namespace is refused", ctx do
      if ctx.python do
        output =
          run(
            "#{ctx.python} -c \"import socket; a,b=socket.socketpair(); a.send(b'hi'); print(b.recv(2))\"; echo rc=$?; unshare -U true 2>&1; echo userns=$?",
            ctx.workspace,
            policy!(ctx.workspace)
          )

        assert output =~ "b'hi'"
        assert output =~ "rc=0"
        refute output =~ "userns=0"
      end
    end
  end

  describe "read rules and writes together" do
    test "denying a parent of the workspace and re-allowing the workspace keeps writes", ctx do
      extra = Path.join(ctx.base, "cache")
      File.mkdir_p!(extra)
      File.write!(Path.join(ctx.base, "private.txt"), "sekrit-content")

      policy =
        policy!(ctx.workspace, %{
          deny_read: [ctx.base],
          allow_read: [ctx.workspace],
          allow_write: [extra]
        })

      output =
        run(
          "echo built > out.txt; echo a=$?; echo x > #{extra}/c.txt; echo b=$?; cat #{ctx.base}/private.txt 2>&1; echo c=$?",
          ctx.workspace,
          policy
        )

      assert output =~ "a=0"
      assert output =~ "b=0"
      refute output =~ "sekrit-content"
      assert File.read!(Path.join(ctx.workspace, "out.txt")) == "built\n"
      assert File.read!(Path.join(extra, "c.txt")) == "x\n"
    end

    test "a denied file inside the writable workspace stays hidden", ctx do
      File.write!(Path.join(ctx.workspace, ".env"), "TOKEN=1")

      policy =
        policy!(ctx.workspace, %{deny_read: [ctx.base], allow_read: [ctx.workspace]})

      denied = policy!(ctx.workspace, %{deny_read: [Path.join(ctx.workspace, ".env")]})

      refute run("cat .env", ctx.workspace, denied) =~ "TOKEN"
      assert run("cat .env", ctx.workspace, policy) =~ "TOKEN"
    end
  end

  describe "failures that name the sandbox" do
    test "a Git tool's failed hook says the sandbox blocked it", ctx do
      init_repo!(ctx.workspace)
      File.write!(Path.join(ctx.workspace, "d.txt"), "x\n")
      outside = Path.join(ctx.base, "outside")
      File.mkdir_p!(outside)
      File.chmod!(outside, 0o755)

      hook = Path.join(ctx.workspace, ".git/hooks/pre-commit")
      File.mkdir_p!(Path.dirname(hook))
      File.write!(hook, "#!/bin/sh\necho x > #{outside}/from-hook.txt\n")
      File.chmod!(hook, 0o755)

      File.write!(
        Path.join(ctx.base, ".gitconfig"),
        "[user]\n\tname = T\n\temail = t@example.com\n"
      )

      git_root = ctx.workspace
      options = start_supervised!({Options, name: nil, events_registry: nil})
      resolver_opts = Keyword.put(@sandbox_resolver_opts, :options_server, options)
      opts = [sandbox_resolver_opts: resolver_opts, home: ctx.base, xdg_config_home: nil]

      result =
        GitSandbox.run(git_root, :read_write, opts, fn ->
          Minga.Git.System.stage(git_root, ["d.txt"])
          Minga.Git.System.commit(git_root, "from hook")
        end)

      assert {:error, message} = result
      assert message =~ "[sandbox:"
      refute File.exists?(Path.join(outside, "from-hook.txt"))
    end
  end

  # A step that printed a nonzero status. The shell picks the number: dash exits 2 for a refused redirect, bash 1.
  defp failed(name), do: ~r/(^|\s)#{name}=[1-9]/

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
