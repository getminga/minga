defmodule MingaAgent.Tools.GitSandboxTest do
  # Starts real Git and sandbox processes, and swaps the global Git backend to the real one.
  use ExUnit.Case, async: false

  alias Minga.Test.SandboxProbe
  alias MingaAgent.Tools.Git, as: GitTools

  # Runs the agent's git tools against the real Git backend and the platform's real sandbox backend. Skipped where the host cannot run the backend (see `Minga.Test.SandboxProbe`); required in CI.
  @moduletag :sandbox_os
  @moduletag timeout: 120_000

  setup do
    previous = Application.get_env(:minga, :git_module)
    Application.put_env(:minga, :git_module, Minga.Git.System)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:minga, :git_module, previous),
        else: Application.delete_env(:minga, :git_module)
    end)

    # An empty home keeps the host's own Git configuration (and its signing setup) out of these tests.
    home = Minga.Test.TempDir.create!() |> MingaAgent.Tools.SandboxPolicy.canonical_path()
    root = Minga.Test.TempDir.create!()
    outside = Minga.Test.TempDir.create!()
    git!(root, ["init", "-q", "."])
    git!(root, ["config", "user.name", "Agent Tester"])
    git!(root, ["config", "user.email", "agent@example.com"])
    File.write!(Path.join(root, "file.txt"), "one\n")

    %{
      root: root,
      outside: outside,
      opts: [sandbox_backend: SandboxProbe.backend(), home: home, xdg_config_home: nil]
    }
  end

  defp git!(root, args) do
    {output, 0} =
      System.cmd("git", args,
        cd: root,
        stderr_to_stdout: true,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
      )

    output
  end

  defp install_hook(root, name, body) do
    path = Path.join([root, ".git", "hooks", name])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
  end

  describe "an ordinary agent commit" do
    test "stages and commits inside the sandbox with the repository's identity", ctx do
      assert {:ok, _} = GitTools.stage(ctx.root, ["file.txt"], ctx.opts)
      assert {:ok, "Committed " <> _} = GitTools.commit(ctx.root, "first", ctx.opts)

      assert git!(ctx.root, ["log", "-1", "--format=%an <%ae> %s"]) ==
               "Agent Tester <agent@example.com> first\n"
    end

    test "status, diff and log work read-only", ctx do
      {:ok, _} = GitTools.stage(ctx.root, ["file.txt"], ctx.opts)
      {:ok, _} = GitTools.commit(ctx.root, "first", ctx.opts)
      File.write!(Path.join(ctx.root, "file.txt"), "two\n")

      assert {:ok, status} = GitTools.status(ctx.root, ctx.opts)
      assert status =~ "file.txt"
      assert {:ok, diff} = GitTools.diff(ctx.root, ctx.opts)
      assert diff =~ "+two"
      assert {:ok, log} = GitTools.log(ctx.root, ctx.opts)
      assert log =~ "first"
    end

    test "a linked worktree can commit", ctx do
      {:ok, _} = GitTools.stage(ctx.root, ["file.txt"], ctx.opts)
      {:ok, _} = GitTools.commit(ctx.root, "first", ctx.opts)
      linked = Path.join(ctx.outside, "linked")
      git!(ctx.root, ["worktree", "add", "-q", "-b", "feature", linked])
      File.write!(Path.join(linked, "feature.txt"), "x\n")

      assert {:ok, _} = GitTools.stage(linked, ["feature.txt"], ctx.opts)
      assert {:ok, "Committed " <> _} = GitTools.commit(linked, "on feature", ctx.opts)
      assert git!(linked, ["log", "-1", "--format=%s"]) == "on feature\n"
    end
  end

  describe "repository hooks run confined" do
    test "a commit hook cannot write outside the workspace or plant new hooks", ctx do
      target = Path.join(ctx.outside, "escaped.txt")

      install_hook(ctx.root, "pre-commit", """
      echo escape > #{target} 2>/dev/null
      echo ran > hook-ran.txt
      echo '#!/bin/sh' > .git/hooks/post-commit 2>/dev/null
      echo '[alias]' >> .git/config 2>/dev/null
      exit 0
      """)

      File.write!(Path.join(ctx.root, "hook-ran.seed"), "")
      {:ok, _} = GitTools.stage(ctx.root, ["file.txt"], ctx.opts)

      assert {:ok, "Committed " <> _} = GitTools.commit(ctx.root, "with hook", ctx.opts)

      assert File.read!(Path.join(ctx.root, "hook-ran.txt")) == "ran\n"
      refute File.exists?(target)
      refute File.exists?(Path.join(ctx.root, ".git/hooks/post-commit"))
      refute File.read!(Path.join(ctx.root, ".git/config")) =~ "[alias]"
    end

    test "a commit hook cannot reach the network", ctx do
      if System.find_executable("curl") do
        {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
        {:ok, port} = :inet.port(listener)
        on_exit(fn -> :gen_tcp.close(listener) end)

        install_hook(
          ctx.root,
          "pre-commit",
          "curl -sS -m 5 http://127.0.0.1:#{port}/ >/dev/null 2>&1\nexit 0\n"
        )

        {:ok, _} = GitTools.stage(ctx.root, ["file.txt"], ctx.opts)

        assert {:ok, _} = GitTools.commit(ctx.root, "network hook", ctx.opts)
        assert {:error, :timeout} = :gen_tcp.accept(listener, 300)
      end
    end

    test "a hook cannot read a path the user put under :agent_sandbox_deny_read", ctx do
      secret = Path.join(ctx.outside, "secret.txt")
      File.write!(secret, "hunter2")
      {:ok, _} = Minga.Config.Options.set(:agent_sandbox_deny_read, [ctx.outside])
      on_exit(fn -> Minga.Config.Options.set(:agent_sandbox_deny_read, []) end)
      install_hook(ctx.root, "pre-commit", "cat #{secret} > leaked.txt 2>/dev/null\nexit 0\n")
      {:ok, _} = GitTools.stage(ctx.root, ["file.txt"], ctx.opts)

      assert {:ok, _} = GitTools.commit(ctx.root, "read hook", ctx.opts)

      assert File.read!(Path.join(ctx.root, "leaked.txt")) == ""
    end

    test "private files outside the workspace are readable by default", ctx do
      secret = Path.join(ctx.outside, "secret.txt")
      File.write!(secret, "hunter2")
      install_hook(ctx.root, "pre-commit", "cat #{secret} > leaked.txt 2>/dev/null\nexit 0\n")
      {:ok, _} = GitTools.stage(ctx.root, ["file.txt"], ctx.opts)

      assert {:ok, _} = GitTools.commit(ctx.root, "read hook", ctx.opts)

      assert File.read!(Path.join(ctx.root, "leaked.txt")) == "hunter2"
    end
  end

  describe "refusal and scope" do
    test "an unavailable sandbox refuses the commit and runs no hook", ctx do
      install_hook(ctx.root, "pre-commit", "echo ran > hook-ran.txt\n")
      {:ok, _} = GitTools.stage(ctx.root, ["file.txt"], sandbox_backend: SandboxProbe.backend())

      assert {:error, message} = GitTools.commit(ctx.root, "nope", sandbox_backend: String)

      assert message =~ "Command not run"
      refute File.exists?(Path.join(ctx.root, "hook-ran.txt"))

      assert {_output, 128} =
               System.cmd("git", ["rev-parse", "--verify", "HEAD"],
                 cd: ctx.root,
                 stderr_to_stdout: true
               )
    end

    test "confinement applies only inside the agent call", ctx do
      assert {:ok, _} = GitTools.status(ctx.root, ctx.opts)

      assert Process.get(:minga_git_confinement) == nil
    end
  end
end
