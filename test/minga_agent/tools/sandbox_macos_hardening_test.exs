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
      Shell.execute(command, workspace, 20, sandbox: policy, sandbox_backend: SandboxExec)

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

      for check <- ~w(mv rm swap hook), do: assert(output =~ "#{check}=1", check)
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

      assert output =~ "minga=1"
      assert output =~ "vscode=1"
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

      for check <- ~w(vendor lib workspace), do: assert(output =~ "#{check}=1", check)
      assert File.dir?(Path.join(nested, ".git"))
      assert File.exists?(Path.join(nested, ".git/config"))
    end

    test "the parent of a deny_write path cannot be renamed", ctx do
      File.mkdir_p!(Path.join(ctx.workspace, "conf"))
      policy = policy!(ctx.workspace, %{deny_write: ["./conf/settings.toml"]})

      output = run("mv conf conf2; echo rc=$?", ctx.workspace, policy)

      assert output =~ "rc=1"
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

      for check <- ~w(dir file rm), do: assert(output =~ "#{check}=1", check)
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

      assert output =~ "config=1"
      assert output =~ "hidden=1"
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
      assert output =~ "rc=1"
      assert {:error, :timeout} = :gen_tcp.accept(ctx.listener, 200)
    end

    test "a listed socket, or a socket inside a listed directory, can be reached", ctx do
      for listed <- [ctx.socket, ctx.dir] do
        policy = policy!(ctx.workspace, %{allow_unix_sockets: [listed]})
        output = run("perl #{ctx.connect} #{ctx.socket}", ctx.workspace, policy)

        assert output =~ "connected", listed
        assert {:ok, client} = :gen_tcp.accept(ctx.listener, 2_000)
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
end
