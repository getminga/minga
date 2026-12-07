defmodule MingaAgent.Tools.SandboxOsEnforcementTest do
  # Starts real sandboxed OS processes, a loopback listener and mutates the process environment.
  use ExUnit.Case, async: false

  alias Minga.Test.SandboxProbe
  alias MingaAgent.Session.JobLedger.Record
  alias MingaAgent.Tools.JobOwner
  alias MingaAgent.Tools.ProcessBackend.System, as: SystemBackend
  alias MingaAgent.Tools.SandboxDenial
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.Shell

  # These run the same scenarios against whichever real backend the platform uses
  # (Bubblewrap on Linux, sandbox-exec on macOS). They are skipped where the host
  # cannot run the backend (see `Minga.Test.SandboxProbe`) and must run in CI.
  @moduletag :sandbox_os
  @moduletag timeout: 120_000

  @secret "hunter2-private-credential"

  defmodule RealBackend do
    @moduledoc false
    # The production process backend, with the platform's real sandbox backend named explicitly,
    # because the suite's default is the passthrough.
    @behaviour MingaAgent.Tools.ProcessBackend

    @impl true
    def find(pattern, path, opts, exec_opts),
      do: SystemBackend.find(pattern, path, opts, exec_opts)

    @impl true
    def grep(pattern, path, opts, exec_opts),
      do: SystemBackend.grep(pattern, path, opts, exec_opts)

    @impl true
    def shell(command, cwd, timeout_secs, opts) do
      opts = Keyword.put(opts, :sandbox_backend, Minga.Test.SandboxProbe.backend())
      SystemBackend.shell(command, cwd, timeout_secs, opts)
    end
  end

  setup do
    workspace = Minga.Test.TempDir.create!()
    outside = Minga.Test.TempDir.create!()
    File.write!(Path.join(outside, "secret.txt"), @secret)
    {:ok, policy} = SandboxPolicy.for_workspace(workspace)
    %{workspace: workspace, outside: outside, policy: policy}
  end

  defp run(command, ctx, opts \\ []) do
    policy = Keyword.get(opts, :policy, ctx.policy)

    Shell.execute(
      command,
      ctx.workspace,
      Keyword.get(opts, :timeout, 20),
      sandbox: policy,
      sandbox_backend: SandboxProbe.backend(),
      on_sandbox_denial: fn denial ->
        send(self(), {:sandbox_denial, denial})
        :ok
      end
    )
  end

  describe "filesystem scope" do
    test "writes inside the workspace succeed", ctx do
      assert {:ok, ""} = run("echo built > artifact.txt && cat artifact.txt > copy.txt", ctx)
      assert File.read!(Path.join(ctx.workspace, "copy.txt")) == "built\n"
    end

    test "a write outside the workspace is refused and leaves the target unchanged", ctx do
      target = Path.join(ctx.outside, "new.txt")

      assert {:ok, output} = run("echo escape > #{target}", ctx)

      refute File.exists?(target)
      assert output =~ "[exit code:"
      assert_received {:sandbox_denial, %SandboxDenial{kind: :filesystem}}
      assert output =~ "[sandbox:"
      assert output =~ "nothing was rolled back"
    end

    test "private files outside the workspace cannot be read", ctx do
      secret = Path.join(ctx.outside, "secret.txt")

      assert {:ok, output} = run("cat #{secret}", ctx)

      refute output =~ @secret
      assert output =~ "[exit code:"
    end

    test "the user's home directory credentials are not readable", ctx do
      home = System.user_home!()

      assert {:ok, output} =
               run(
                 "cat #{home}/.ssh/id_rsa #{home}/.ssh/id_ed25519 #{home}/.aws/credentials #{home}/.netrc 2>&1; true",
                 ctx
               )

      refute output =~ "PRIVATE KEY"
      refute output =~ "aws_secret_access_key"
    end

    test "a symlink in the workspace cannot reach a file outside it", ctx do
      secret = Path.join(ctx.outside, "secret.txt")
      File.ln_s!(secret, Path.join(ctx.workspace, "link"))

      assert {:ok, output} = run("cat link; echo overwritten > link", ctx)

      refute output =~ @secret
      assert File.read!(secret) == @secret
    end

    test "child and grandchild processes inherit the confinement", ctx do
      target = Path.join(ctx.outside, "grandchild.txt")

      command =
        "sh -c 'sh -c \"echo escape > #{target}\"'; (sleep 0.2; echo escape > #{target}) & wait"

      assert {:ok, _output} = run(command, ctx)

      refute File.exists?(target)
    end

    test "a read-only workspace refuses writes", ctx do
      {:ok, read_only} = SandboxPolicy.for_workspace(ctx.workspace, workspace_access: :read_only)

      assert {:ok, output} = run("echo nope > blocked.txt", ctx, policy: read_only)

      refute File.exists?(Path.join(ctx.workspace, "blocked.txt"))
      assert output =~ "[exit code:"
    end

    test "Git hooks and config stay read-only so a command cannot plant code for later", ctx do
      git_dir = Path.join(ctx.workspace, ".git")
      File.mkdir_p!(Path.join(git_dir, "hooks"))
      File.write!(Path.join(git_dir, "config"), "[core]\n")
      {:ok, policy} = SandboxPolicy.for_workspace(ctx.workspace)

      assert {:ok, _output} =
               run(
                 "echo '#!/bin/sh' > .git/hooks/pre-commit; echo '[alias]' >> .git/config; echo ok > .git/ordinary",
                 ctx,
                 policy: policy
               )

      refute File.exists?(Path.join(git_dir, "hooks/pre-commit"))
      assert File.read!(Path.join(git_dir, "config")) == "[core]\n"
      assert File.exists?(Path.join(git_dir, "ordinary"))
    end
  end

  describe "network" do
    setup do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      on_exit(fn -> :gen_tcp.close(listener) end)
      %{listener: listener, port: port}
    end

    @describetag :curl

    test "a connection to a listening local server is refused", ctx do
      if System.find_executable("curl") do
        assert {:ok, output} = run("curl -sS -m 5 http://127.0.0.1:#{ctx.port}/", ctx)

        assert {:error, :timeout} = :gen_tcp.accept(ctx.listener, 300)
        assert output =~ "[exit code:"
        assert_received {:sandbox_denial, %SandboxDenial{}}
      end
    end

    test "the same request reaches the server only when the policy allows network", ctx do
      if System.find_executable("curl") do
        policy = %{ctx.policy | allow_network: true}
        task = Task.async(fn -> :gen_tcp.accept(ctx.listener, 5_000) end)

        run("curl -sS -m 5 http://127.0.0.1:#{ctx.port}/", ctx, policy: policy)

        assert {:ok, _socket} = Task.await(task)
      end
    end
  end

  describe "system services" do
    # On macOS a process can ask launchd to start a job, which runs outside the caller's sandbox.
    # Linux has no equivalent.
    test "a command cannot ask launchd to run an unconfined job", ctx do
      if match?({:unix, :darwin}, :os.type()) do
        label = "dev.minga.sandbox-probe.#{System.unique_integer([:positive])}"
        target = Path.join(ctx.outside, "launchd.txt")
        on_exit(fn -> System.cmd("launchctl", ["remove", label], stderr_to_stdout: true) end)

        assert {:ok, output} =
                 run("launchctl submit -l #{label} -- /usr/bin/touch #{target}", ctx)

        assert output =~ "[exit code:"
        Process.sleep(1_000)
        refute File.exists?(target)
      end
    end
  end

  describe "environment and descriptors" do
    test "host environment variables outside the allowlist do not reach the command", ctx do
      # The test profile (config/test.exs) gives this BEAM a private XDG_DATA_HOME, standing in for a host credential.
      assert System.get_env("XDG_DATA_HOME")

      assert {:ok, output} = run("env; echo \"xdg=[$XDG_DATA_HOME]\"", ctx)

      refute output =~ "XDG_DATA_HOME="
      assert output =~ "xdg=[]"
    end

    test "only the allowlist and explicit env are visible", ctx do
      {:ok, policy} = SandboxPolicy.for_workspace(ctx.workspace, env: [{"EXPLICIT_VAR", "yes"}])

      assert {:ok, output} = run("echo explicit=$EXPLICIT_VAR pager=$PAGER", ctx, policy: policy)

      assert output =~ "explicit=yes"
      assert output =~ "pager=cat"
    end

    test "no descriptor beyond stdio is inherited", ctx do
      command =
        "for n in 3 4 5 6 7 8 9; do if (: >&$n) 2>/dev/null; then echo OPEN$n; fi; done; echo checked"

      assert {:ok, output} = run(command, ctx)

      assert output =~ "checked"
      refute output =~ "OPEN"
    end
  end

  describe "legitimate work" do
    test "the system runtime on PATH can run", ctx do
      assert {:ok, output} = run("erl -noshell -eval 'io:format(\"runtime-ok~n\"), halt().'", ctx)

      assert output =~ "runtime-ok"
    end

    test "git can create a repository and commit inside the workspace", ctx do
      command =
        "git init -q . && echo hi > file && git add file && git -c user.name=t -c user.email=t@example.com commit -q -m first && git log --oneline | wc -l"

      assert {:ok, output} = run(command, ctx)

      assert String.trim(output) == "1"
    end
  end

  describe "timeout" do
    test "descendants that outlive a timed-out command do not keep writing", ctx do
      marker = Path.join(ctx.workspace, "late.txt")

      assert {:error, {:incomplete, :timeout, _output}} =
               run("(sleep 2; echo late > #{marker}) & sleep 30", ctx, timeout: 1)

      Process.sleep(2_500)
      refute File.exists?(marker)
    end
  end

  describe "production paths use the same boundary" do
    setup ctx do
      owner = start_supervised!({JobOwner, session: self(), epoch: 1})
      Map.put(ctx, :owner, owner)
    end

    defp job(id, command, cwd, background?) do
      spec = %{command: command, cwd: cwd, background?: background?, timeout_secs: 20}
      Record.admit(id, 1, spec, DateTime.utc_now())
    end

    test "the production shell backend refuses an outside write with no policy supplied", ctx do
      target = Path.join(ctx.outside, "prod.txt")

      assert {:ok, output} =
               RealBackend.shell("echo escape > #{target}", ctx.workspace, 20, [])

      refute File.exists?(target)
      assert output =~ "[exit code:"
    end

    test "a foreground job is confined", ctx do
      target = Path.join(ctx.outside, "fg.txt")
      record = job("fg", "echo escape > #{target}; echo ok > inside.txt", ctx.workspace, false)

      assert {:settled, {:ok, _output}, _outcome} =
               JobOwner.start_foreground(ctx.owner, record, process_backend: RealBackend)

      refute File.exists?(target)
      assert File.exists?(Path.join(ctx.workspace, "inside.txt"))
    end

    test "a background job is confined", ctx do
      target = Path.join(ctx.outside, "bg.txt")
      record = job("bg", "echo escape > #{target}; cat #{target}", ctx.workspace, true)

      assert :ok = JobOwner.start_background(ctx.owner, record, process_backend: RealBackend)
      assert_receive {:job_settled, "bg", 1, _status, _code, _output}, 20_000

      refute File.exists?(target)
    end

    test "find and grep run read-only: they see the project and cannot reach outside it", ctx do
      File.write!(Path.join(ctx.workspace, "needle.txt"), "needle in a haystack\n")

      assert {:ok, found} =
               SystemBackend.grep("needle", ctx.workspace, %{},
                 sandbox_backend: SandboxProbe.backend()
               )

      assert found =~ "needle.txt"
    end
  end
end
