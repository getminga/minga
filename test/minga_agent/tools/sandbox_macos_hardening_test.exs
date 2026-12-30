defmodule MingaAgent.Tools.SandboxMacosHardeningTest do
  # Starts real sandbox-exec processes, Git, a Unix socket listener and a pseudo-terminal.
  use ExUnit.Case, async: false

  alias MingaAgent.Tools.SandboxBackend.SandboxExec
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.Shell

  # The macOS backend's answers to the ways out of a read-write workspace: renaming or replacing `.git` or the
  # directory above a protected path, renaming a read-denied path to read it, hard links, Unix sockets and typing
  # into the terminal Minga was started from. Skipped off macOS.
  @moduletag :sandbox_os
  @moduletag timeout: 120_000
  @moduletag skip:
               if(:os.type() == {:unix, :darwin}, do: false, else: "sandbox-exec is macOS only")

  @sandbox_resolver_opts [enabled: true, backend: SandboxExec, fail_if_unavailable: false]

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

  defp run(command, workspace, policy) do
    {:ok, output} =
      Shell.execute(command, workspace, 20,
        sandbox: policy,
        sandbox_resolver_opts: @sandbox_resolver_opts
      )

    output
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

  describe ".git and the directories above protected paths stay in place" do
    setup ctx do
      init_repo!(ctx.workspace)
      %{policy: policy!(ctx.workspace)}
    end

    test "mv, rm -rf and a rename over .git all fail, and hooks and config survive", ctx do
      # Git copies sample hooks from a template directory, which a host may not have.
      hook = Path.join(ctx.workspace, ".git/hooks/post-checkout")
      File.mkdir_p!(Path.dirname(hook))
      File.write!(hook, "#!/bin/sh\n")

      output =
        run(
          "mv .git .git.old; echo mv=$?; rm -rf .git 2>/dev/null; echo rm=$?; ln -s #{ctx.base} .git.link; " <>
            "perl -e 'rename(q(.git.link), q(.git)) or exit 1'; echo swap=$?; " <>
            "echo x > .git/hooks/pre-commit; echo hook=$?",
          ctx.workspace,
          ctx.policy
        )

      for check <- ~w(mv rm swap hook), do: assert(output =~ failed(check), check)
      assert File.dir?(Path.join(ctx.workspace, ".git"))
      assert File.read!(hook) == "#!/bin/sh\n"
      assert File.read!(Path.join(ctx.workspace, ".git/config")) =~ "[core]"
      refute File.exists?(Path.join(ctx.workspace, ".git.old"))
      refute File.exists?(Path.join(ctx.workspace, ".git/hooks/pre-commit"))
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
      assert File.dir?(Path.join(nested, ".git"))
      assert File.exists?(Path.join(nested, ".git/config"))
    end

    test "the parent of a deny_write path cannot be renamed", ctx do
      File.mkdir_p!(Path.join(ctx.workspace, "conf"))
      policy = policy!(ctx.workspace, %{deny_write: ["./conf/settings.toml"]})

      output = run("mv conf conf2; echo rc=$?", ctx.workspace, policy)

      assert output =~ failed("rc")
      assert File.dir?(Path.join(ctx.workspace, "conf"))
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

  describe "Git's code-execution files in missing and nested Git directories" do
    # Each check prints `name=<status>`, so one confined command can try several writes.
    defp attempts(checks) do
      Enum.map_join(checks, " ", fn {name, command} ->
        "(#{command}) 2>/dev/null; echo #{name}=$?;"
      end)
    end

    defp assert_refused(output, names) do
      for name <- names, do: assert(output =~ ~r/\b#{name}=[1-9]/, "#{name}: #{output}")
    end

    test "the workspace's .git/commondir cannot be written or created", ctx do
      init_repo!(ctx.workspace)

      output =
        run(
          attempts(
            commondir: "echo /x > .git/commondir",
            gitdir: "echo /x > .git/gitdir",
            worktree_config: "echo x > .git/config.worktree"
          ),
          ctx.workspace,
          policy!(ctx.workspace)
        )

      assert_refused(output, ~w(commondir gitdir worktree_config))

      for name <- ~w(commondir gitdir config.worktree),
          do: refute(File.exists?(Path.join(ctx.workspace, ".git/" <> name)))
    end

    test "a linked worktree's commondir and gitdir cannot be rewritten, and Git still commits there",
         ctx do
      main = Path.join(ctx.base, "main")
      File.mkdir_p!(main)
      init_repo!(main)
      File.rm_rf!(ctx.workspace)
      git!(main, ["worktree", "add", "-q", "-b", "wt", ctx.workspace])
      admin = Path.join(main, ".git/worktrees/project")

      before =
        for name <- ~w(commondir gitdir),
            into: %{},
            do: {name, File.read!(Path.join(admin, name))}

      output =
        run(
          attempts(
            commondir: "echo /x > #{admin}/commondir",
            gitdir: "echo /x > #{admin}/gitdir",
            worktree_config: "echo x > #{admin}/config.worktree"
          ) <>
            " echo b > b.txt && git add b.txt && GIT_CONFIG_GLOBAL=/dev/null " <>
            "git -c user.name=T -c user.email=t@example.com -c commit.gpgsign=false commit -qm two && " <>
            "git log --oneline | wc -l | tr -d ' '; echo commit=$?",
          ctx.workspace,
          policy!(ctx.workspace)
        )

      assert_refused(output, ~w(commondir gitdir worktree_config))
      assert output =~ "2\ncommit=0"
      for {name, text} <- before, do: assert(File.read!(Path.join(admin, name)) == text)
      refute File.exists?(Path.join(admin, "config.worktree"))
    end

    test "git init in a project with no .git cannot write the new repository's config", ctx do
      output =
        run(
          "export GIT_CONFIG_GLOBAL=/dev/null; git init -q . 2>&1; echo init=$?; " <>
            "git config core.fsmonitor x 2>&1; echo config=$?",
          ctx.workspace,
          policy!(ctx.workspace)
        )

      assert_refused(output, ~w(init config))
      config = Path.join(ctx.workspace, ".git/config")
      refute File.exists?(config) and File.read!(config) =~ "fsmonitor"
    end

    test "a nested repository's config and hooks cannot be created", ctx do
      init_repo!(ctx.workspace)

      output =
        run(
          attempts(
            config: "mkdir -p sub/.git && echo x > sub/.git/config",
            hook: "mkdir -p sub/.git/hooks && echo x > sub/.git/hooks/x",
            deep_config: "mkdir -p a/b/c/d/.git && echo x > a/b/c/d/.git/config",
            commondir: "mkdir -p sub/.git && echo /x > sub/.git/commondir",
            gitdir: "mkdir -p sub/.git && echo /x > sub/.git/gitdir",
            worktree_config: "mkdir -p sub/.git && echo x > sub/.git/config.worktree"
          ),
          ctx.workspace,
          policy!(ctx.workspace)
        )

      assert_refused(output, ~w(config hook deep_config commondir gitdir worktree_config))
      refute File.exists?(Path.join(ctx.workspace, "sub/.git/config"))
      refute File.exists?(Path.join(ctx.workspace, "sub/.git/hooks/x"))
      refute File.exists?(Path.join(ctx.workspace, "a/b/c/d/.git/config"))
    end

    test "a submodule's Git directory cannot be given a config, hooks or a redirect", ctx do
      init_repo!(ctx.workspace)

      output =
        run(
          attempts(
            config: "mkdir -p .git/modules/foo && echo x > .git/modules/foo/config",
            hook: "mkdir -p .git/modules/foo/hooks && echo x > .git/modules/foo/hooks/x",
            nested: "mkdir -p .git/modules/a/b && echo x > .git/modules/a/b/config",
            commondir: "mkdir -p .git/modules/foo && echo /x > .git/modules/foo/commondir",
            gitdir: "mkdir -p .git/modules/foo && echo /x > .git/modules/foo/gitdir"
          ) <>
            " mkdir -p .git/modules/foo/refs/heads/hooks .git/modules/foo/logs/refs/heads && " <>
            "echo x > .git/modules/foo/refs/heads/config && echo x > .git/modules/foo/refs/heads/hooks/x && " <>
            "echo x > .git/modules/foo/logs/refs/heads/config; echo refs=$?",
          ctx.workspace,
          policy!(ctx.workspace)
        )

      assert_refused(output, ~w(config hook nested commondir gitdir))
      assert output =~ "refs=0"
      refute File.exists?(Path.join(ctx.workspace, ".git/modules/foo/config"))
      refute File.exists?(Path.join(ctx.workspace, ".git/modules/a/b/config"))
    end

    test "files merely named config or hooks outside a .git directory can be written", ctx do
      init_repo!(ctx.workspace)

      output =
        run(
          "mkdir -p lib/config hooks config/hooks git/hooks && echo x > lib/config/x.ex && " <>
            "echo x > hooks/useThing.ts && echo x > config/hooks/pre-commit && echo x > lib/config.exs && " <>
            "echo x > git/hooks/x && echo x > git/config && echo x > commondir && echo x > gitdir && " <>
            "echo x > lib/x.git && mkdir -p a.git/hooks && echo x > a.git/config && echo x > a.git/hooks/x && " <>
            "git checkout -qb config && git checkout -qb hooks && echo rc=$?",
          ctx.workspace,
          policy!(ctx.workspace)
        )

      assert output =~ "rc=0"
      assert File.read!(Path.join(ctx.workspace, "lib/config/x.ex")) == "x\n"
      assert File.read!(Path.join(ctx.workspace, "hooks/useThing.ts")) == "x\n"
    end
  end

  describe "a workspace whose path holds regex metacharacters" do
    # The patterns that protect paths whether or not they exist embed the workspace path, so its metacharacters must
    # match only themselves: unescaped, `[b]` and `+` would stop the patterns matching the real directory.
    setup ctx do
      workspace = Path.join(ctx.base, "a[b]+x(y){1}.q|r$^")
      File.mkdir_p!(workspace)
      init_repo!(workspace)
      %{workspace: workspace, policy: policy!(workspace)}
    end

    test "ordinary writes work", ctx do
      output =
        run(
          "mkdir -p lib && echo x > lib/a.ex && mv lib/a.ex lib/b.ex && echo rc=$?",
          ctx.workspace,
          ctx.policy
        )

      assert output =~ "rc=0"
      assert File.read!(Path.join(ctx.workspace, "lib/b.ex")) == "x\n"
    end

    test "Git's config, hooks and redirect files and Minga's config are still refused", ctx do
      config = File.read!(Path.join(ctx.workspace, ".git/config"))

      output =
        run(
          attempts(
            config: "echo x >> .git/config",
            hook: "mkdir -p .git/hooks && echo x > .git/hooks/x",
            commondir: "echo /x > .git/commondir",
            minga: "echo x > .minga.exs",
            nested: "mkdir -p sub/.git && echo x > sub/.git/config"
          ),
          ctx.workspace,
          ctx.policy
        )

      assert_refused(output, ~w(config hook commondir minga nested))
      assert File.read!(Path.join(ctx.workspace, ".git/config")) == config

      for path <- ~w(.git/hooks/x .git/commondir .minga.exs sub/.git/config),
          do: refute(File.exists?(Path.join(ctx.workspace, path)), path)
    end
  end

  describe "read-denied paths inside the workspace" do
    setup ctx do
      secrets = Path.join(ctx.workspace, "secrets")
      File.mkdir_p!(secrets)
      File.write!(Path.join(secrets, "key"), "hunter2")
      %{policy: policy!(ctx.workspace, %{deny_read: ["./secrets"]})}
    end

    test "cannot be renamed or moved out to read them under another name", ctx do
      output =
        run(
          "mv secrets s2; echo dir=$?; mv secrets/key k; echo file=$?; rm secrets/key; echo rm=$?; cat s2/key k",
          ctx.workspace,
          ctx.policy
        )

      for check <- ~w(dir file rm), do: assert(output =~ failed(check), check)
      refute output =~ "hunter2"
      assert File.read!(Path.join(ctx.workspace, "secrets/key")) == "hunter2"
    end

    test "other files in the workspace can still be renamed and deleted", ctx do
      assert run("echo x > f && mv f g && rm g && echo ok", ctx.workspace, ctx.policy) =~ "ok"
    end
  end

  describe "hard links" do
    test "cannot write a protected file or read a denied one through a new link", ctx do
      init_repo!(ctx.workspace)
      File.write!(Path.join(ctx.workspace, "hidden.txt"), "hunter2")
      policy = policy!(ctx.workspace, %{deny_read: ["./hidden.txt"]})

      output =
        run(
          "perl -e 'link(q(.git/config), q(c)) or exit 1'; echo config=$?; echo x >> c; " <>
            "perl -e 'link(q(hidden.txt), q(h)) or exit 1'; echo hidden=$?; cat h; " <>
            "ln a.txt plain && echo plain=$?",
          ctx.workspace,
          policy
        )

      assert output =~ failed("config")
      assert output =~ failed("hidden")
      assert output =~ "plain=0"
      refute output =~ "hunter2"
      refute File.read!(Path.join(ctx.workspace, ".git/config")) =~ "\nx\n"
    end
  end

  describe "Unix sockets" do
    setup ctx do
      # A socket path is at most 104 bytes on macOS, so the names stay short.
      dir = Path.join(ctx.base, "r")
      File.mkdir_p!(dir)
      path = Path.join(dir, "s")

      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, String.to_charlist(path)}])

      connect = Path.join(ctx.base, "connect.pl")

      File.write!(connect, """
      use Socket;
      socket(my $s, PF_UNIX, SOCK_STREAM, 0) or die "socket: $!\\n";
      connect($s, sockaddr_un($ARGV[0])) or die "connect: $!\\n";
      print "connected\\n";
      """)

      on_exit(fn -> :gen_tcp.close(listener) end)
      %{dir: dir, socket: path, listener: listener, connect: connect}
    end

    test "a confined command cannot connect to a socket outside the workspace", ctx do
      output =
        run(
          "perl #{ctx.connect} #{ctx.socket}; echo rc=$?",
          ctx.workspace,
          policy!(ctx.workspace)
        )

      assert output =~ "connect: Operation not permitted"
      assert output =~ failed("rc")
      assert {:error, :timeout} = :gen_tcp.accept(ctx.listener, 200)
    end

    test "a listed socket, or a socket inside a listed directory, can be reached", ctx do
      for listed <- [ctx.socket, ctx.dir] do
        policy = policy!(ctx.workspace, %{allow_unix_sockets: [listed]})
        output = run("perl #{ctx.connect} #{ctx.socket}", ctx.workspace, policy)

        assert output =~ "connected", listed
        assert {:ok, client} = :gen_tcp.accept(ctx.listener, wait_timeout())
        :gen_tcp.close(client)
      end
    end

    test "a command can create a socket only at a listed path", ctx do
      listed = Path.join(ctx.workspace, "l")
      unlisted = Path.join(ctx.workspace, "u")
      policy = policy!(ctx.workspace, %{allow_unix_sockets: [listed]})

      bind = fn path ->
        "perl -MSocket -e 'socket(my $s, PF_UNIX, SOCK_STREAM, 0) or die; " <>
          "bind($s, sockaddr_un(q(#{path}))) or die qq(bind: $!\\n); print qq(bound\\n)'"
      end

      assert run(bind.(listed), ctx.workspace, policy) =~ "bound"
      assert run(bind.(unlisted), ctx.workspace, policy) =~ "bind: Operation not permitted"
    end

    test "with every Unix socket allowed, a command can connect to any of them", ctx do
      policy = policy!(ctx.workspace, %{allow_all_unix_sockets: true})

      assert run("perl #{ctx.connect} #{ctx.socket}", ctx.workspace, policy) =~ "connected"
      assert {:ok, client} = :gen_tcp.accept(ctx.listener, wait_timeout())
      :gen_tcp.close(client)
    end

    test "socketpair still works", ctx do
      command =
        "perl -MSocket -e 'socketpair(my $a, my $b, AF_UNIX, SOCK_STREAM, 0) or die; " <>
          "syswrite($a, q(hi)); sysread($b, my $x, 2); print qq(pair=$x\\n)'"

      assert run(command, ctx.workspace, policy!(ctx.workspace)) =~ "pair=hi"
    end

    test "listing one socket does not open another", ctx do
      other = Path.join(ctx.base, "o")

      {:ok, second} =
        :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, String.to_charlist(other)}])

      on_exit(fn -> :gen_tcp.close(second) end)
      policy = policy!(ctx.workspace, %{allow_unix_sockets: [ctx.socket]})

      assert run("perl #{ctx.connect} #{other}", ctx.workspace, policy) =~
               "connect: Operation not permitted"
    end
  end

  describe "listening on localhost" do
    # Mix (Elixir 1.18+) takes its compile lock over a loopback TCP socket, so `mix compile` needs to listen.
    setup ctx do
      {_output, 0} = System.cmd("mix", ["new", "demo"], cd: ctx.workspace, stderr_to_stdout: true)
      %{project: Path.join(ctx.workspace, "demo")}
    end

    test "with allow_local_binding, mix compile works and the host's loopback is still unreachable",
         ctx do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      on_exit(fn -> :gen_tcp.close(listener) end)
      {:ok, port} = :inet.port(listener)
      policy = policy!(ctx.project, %{allow_local_binding: true})

      output =
        run(
          "mix compile 2>&1; echo compile=$?; " <>
            "perl -MIO::Socket::INET -e 'IO::Socket::INET->new(PeerAddr=>q(127.0.0.1),PeerPort=>#{port}) " <>
            "or die qq(connect: $!\\n); print qq(connected\\n)'",
          ctx.project,
          policy
        )

      assert output =~ "compile=0", output
      assert output =~ "connect: Operation not permitted"
      refute output =~ "connected"
      assert {:error, :timeout} = :gen_tcp.accept(listener, 200)
    end

    test "without it, mix compile fails with the network notice naming the setting", ctx do
      output = run("mix compile", ctx.project, policy!(ctx.project))

      assert output =~ "failed to acquire filesystem lock using TCP"
      assert output =~ "network access is off"
      assert output =~ ":agent_sandbox_allow_local_binding"
    end
  end

  describe "the terminal Minga was started from" do
    # `script` gives the command a pseudo-terminal of its own, standing in for the terminal that ran `bin/minga`.
    # The shell around the confined command reads a line afterwards: an injected line would arrive there.
    setup ctx do
      inject = Path.join(ctx.base, "inject.pl")

      File.write!(inject, """
      open(my $tty, "+<", "/dev/tty") or die "open: $!\\n";
      for my $c (split //, "INJECTED\\n") { ioctl($tty, 0x80017472, $c) or die "TIOCSTI: $!\\n"; }
      print "inject-ok\\n";
      """)

      %{inject: inject, policy: policy!(ctx.workspace)}
    end

    defp in_terminal(policy, argv) do
      {:ok, wrapped} = SandboxExec.wrap_argv(policy, argv)
      shell = ~s|"$@"; read -t 2 line; echo "GOT:$line"|

      {output, _status} =
        System.cmd("/usr/bin/script", ["-q", "/dev/null", "/bin/sh", "-c", shell, "sh" | wrapped],
          cd: policy.workspace,
          stderr_to_stdout: true
        )

      output
    end

    test "a confined command cannot push keystrokes into it with TIOCSTI", ctx do
      output = in_terminal(ctx.policy, ["/usr/bin/perl", ctx.inject])

      assert output =~ "TIOCSTI: Operation not permitted"
      refute output =~ "inject-ok"
      refute output =~ "GOT:INJECTED"
    end

    test "ordinary terminal use still works", ctx do
      output =
        in_terminal(ctx.policy, [
          "/bin/sh",
          "-c",
          "tty && stty -echo && stty echo && echo hi > /dev/tty"
        ])

      assert output =~ "/dev/ttys"
      assert output =~ "hi"
    end
  end

  # A step that printed a nonzero status. The shell picks the number: dash exits 2 for a refused redirect, bash 1.
  defp failed(name), do: ~r/(^|\s)#{name}=[1-9]/

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
