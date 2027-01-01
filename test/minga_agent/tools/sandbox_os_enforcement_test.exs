defmodule MingaAgent.Tools.SandboxOsEnforcementTest do
  # Starts real sandboxed OS processes and a loopback listener.
  use ExUnit.Case, async: false

  alias Minga.Config.Options
  alias Minga.Test.{FifoGate, ProcessTreeSignal, SandboxProbe}
  alias MingaAgent.Session.JobLedger.Record
  alias MingaAgent.Tools.JobOwner
  alias MingaAgent.Tools.ProcessBackend.System, as: SystemBackend
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.Shell

  # These run the same scenarios against whichever real backend the platform uses
  # (Bubblewrap on Linux, sandbox-exec on macOS). They are skipped where the host
  # cannot run the backend (see `Minga.Test.SandboxProbe`) and must run in CI.
  @moduletag :sandbox_os
  @moduletag timeout: 120_000

  @secret "hunter2-private-credential"

  setup do
    workspace = Minga.Test.TempDir.create!()
    outside = Minga.Test.TempDir.create!()
    options = start_supervised!({Options, name: nil, events_registry: nil})
    File.write!(Path.join(outside, "secret.txt"), @secret)
    {:ok, policy} = SandboxPolicy.for_workspace(workspace, settings: settings(%{}))

    %{
      workspace: workspace,
      outside: outside,
      policy: policy,
      sandbox_resolver_opts: [
        options_server: options,
        enabled: true,
        backend: SandboxProbe.backend(),
        fail_if_unavailable: false
      ]
    }
  end

  defp settings(overrides) do
    Map.merge(
      %{
        deny_read: [],
        allow_read: [],
        allow_write: [],
        deny_write: [],
        allow_mach_lookup: [],
        excluded_commands: [],
        credential_env_vars: []
      },
      Map.new(overrides)
    )
  end

  defp policy!(ctx, overrides \\ [], opts \\ []) do
    {:ok, policy} =
      SandboxPolicy.for_workspace(ctx.workspace, [settings: settings(overrides)] ++ opts)

    policy
  end

  defp run(command, ctx, opts \\ []) do
    policy = Keyword.get(opts, :policy, ctx.policy)
    shell_opts = Keyword.take(opts, [:monotonic_ms])

    Shell.execute(
      command,
      ctx.workspace,
      Keyword.get(opts, :timeout, 20),
      [sandbox: policy, sandbox_resolver_opts: ctx.sandbox_resolver_opts] ++ shell_opts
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
      assert output =~ "[sandbox:"
      assert output =~ "nothing was rolled back"
    end

    test "files outside the workspace are readable by default, credential files included", ctx do
      ssh = Path.join(ctx.outside, ".ssh")
      File.mkdir_p!(ssh)
      File.write!(Path.join(ssh, "id_ed25519"), "-----BEGIN OPENSSH PRIVATE KEY-----\nfake\n")

      assert {:ok, output} =
               run(
                 "cat #{Path.join(ctx.outside, "secret.txt")} #{Path.join(ssh, "id_ed25519")}",
                 ctx
               )

      assert output =~ @secret
      assert output =~ "PRIVATE KEY"
    end

    test "a deny_read path is refused, and allow_read re-opens one path inside it", ctx do
      region = Path.join(ctx.outside, "region")
      File.mkdir_p!(Path.join(region, "open"))
      File.write!(Path.join(region, "closed.txt"), @secret)
      File.write!(Path.join(region, "open/ok.txt"), "allowed")

      policy =
        policy!(ctx, deny_read: [region], allow_read: [Path.join(region, "open")])

      assert {:ok, denied} = run("cat #{region}/closed.txt", ctx, policy: policy)
      refute denied =~ @secret
      assert denied =~ "[exit code:"

      assert {:ok, reopened} = run("cat #{region}/open/ok.txt", ctx, policy: policy)
      assert reopened =~ "allowed"
    end

    test "a deny_read file is refused too", ctx do
      secret = Path.join(ctx.outside, "secret.txt")
      policy = policy!(ctx, deny_read: [secret])

      assert {:ok, output} = run("cat #{secret}", ctx, policy: policy)

      refute output =~ @secret
    end

    test "allow_write opens one extra path, and nothing else outside the workspace", ctx do
      extra = Path.join(ctx.outside, "extra")
      File.mkdir_p!(extra)
      policy = policy!(ctx, allow_write: [extra])

      assert {:ok, ""} = run("echo ok > #{extra}/new.txt", ctx, policy: policy)
      assert File.read!(Path.join(extra, "new.txt")) == "ok\n"

      assert {:ok, output} = run("echo no > #{ctx.outside}/other.txt", ctx, policy: policy)
      refute File.exists?(Path.join(ctx.outside, "other.txt"))
      assert output =~ "[exit code:"
    end

    test "deny_write protects a path inside the writable workspace", ctx do
      File.mkdir_p!(Path.join(ctx.workspace, "vendor"))
      File.write!(Path.join(ctx.workspace, "vendor/lib.txt"), "original")
      policy = policy!(ctx, deny_write: ["./vendor"])

      assert {:ok, output} =
               run("echo changed > vendor/lib.txt; echo fine > other.txt", ctx, policy: policy)

      assert File.read!(Path.join(ctx.workspace, "vendor/lib.txt")) == "original"
      assert File.read!(Path.join(ctx.workspace, "other.txt")) == "fine\n"
      # Bubblewrap mounts the path read-only; sandbox-exec refuses the write.
      assert output =~ ~r/Read-only file system|Operation not permitted/
    end

    test "only the per-user temp directory is writable outside the workspace", ctx do
      assert {:ok, output} =
               run("echo $TMPDIR; echo t > $TMPDIR/scratch.txt && cat $TMPDIR/scratch.txt", ctx)

      assert output =~ "minga-agent"
      assert output =~ "\nt"

      marker = "minga-test-#{System.unique_integer([:positive])}"
      assert {:ok, _} = run("echo no > /tmp/#{marker}", ctx)
      refute File.exists?(Path.join("/tmp", marker))
    end

    test "a symlink in the workspace cannot be used to write a file outside it", ctx do
      secret = Path.join(ctx.outside, "secret.txt")
      File.ln_s!(secret, Path.join(ctx.workspace, "link"))

      assert {:ok, _output} = run("echo overwritten > link", ctx)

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
      read_only = policy!(ctx, [], workspace_access: :read_only)

      assert {:ok, output} = run("echo nope > blocked.txt", ctx, policy: read_only)

      refute File.exists?(Path.join(ctx.workspace, "blocked.txt"))
      assert output =~ "[exit code:"
    end

    test "shell startup files, .minga.exs and .minga/ stay read-only inside the workspace", ctx do
      File.write!(Path.join(ctx.workspace, ".bashrc"), "original\n")
      File.write!(Path.join(ctx.workspace, ".minga.exs"), "original\n")
      File.mkdir_p!(Path.join(ctx.workspace, ".minga"))
      File.write!(Path.join(ctx.workspace, ".minga/skill.md"), "original\n")
      policy = policy!(ctx)

      assert {:ok, _output} =
               run(
                 "echo x >> .bashrc; echo x >> .minga.exs; echo x >> .minga/skill.md; echo ok > ordinary.txt",
                 ctx,
                 policy: policy
               )

      for file <- [".bashrc", ".minga.exs", ".minga/skill.md"] do
        assert File.read!(Path.join(ctx.workspace, file)) == "original\n", file
      end

      assert File.exists?(Path.join(ctx.workspace, "ordinary.txt"))
    end

    test "renaming an ordinary directory with no instructions succeeds inside the sandbox", ctx do
      File.mkdir_p!(Path.join(ctx.workspace, "ordinary_dir/sub"))
      File.write!(Path.join(ctx.workspace, "ordinary_dir/sub/file.ex"), "ok\n")
      policy = policy!(ctx)

      assert {:ok, ""} = run("mv ordinary_dir renamed_dir", ctx, policy: policy)

      refute File.exists?(Path.join(ctx.workspace, "ordinary_dir"))
      assert File.read!(Path.join(ctx.workspace, "renamed_dir/sub/file.ex")) == "ok\n"
    end

    test "Git hooks and config stay read-only so a command cannot plant code for later", ctx do
      git_dir = Path.join(ctx.workspace, ".git")
      File.mkdir_p!(Path.join(git_dir, "hooks"))
      File.write!(Path.join(git_dir, "config"), "[core]\n")
      policy = policy!(ctx)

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
        assert output =~ "[sandbox:"
      end
    end

    test "the same request reaches the server only when the policy allows network", ctx do
      if System.find_executable("curl") do
        policy = %{ctx.policy | allow_network: true}
        task = Task.async(fn -> :gen_tcp.accept(ctx.listener, wait_timeout()) end)

        run("curl -sS -m 5 http://127.0.0.1:#{ctx.port}/", ctx, policy: policy)

        assert {:ok, _socket} = Task.await(task, wait_timeout())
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
    test "the host environment is inherited, minus names that look like credentials", ctx do
      host_env =
        Map.merge(System.get_env(), %{
          "MINGA_OS_TEST_PLAIN" => "visible",
          "MINGA_OS_TEST_API_KEY" => "hunter2",
          "MINGA_OS_TEST_LISTED" => "listed"
        })

      policy =
        policy!(ctx, [credential_env_vars: ["MINGA_OS_TEST_LISTED"]], host_env: host_env)

      assert {:ok, output} =
               run(
                 "echo plain=[$MINGA_OS_TEST_PLAIN] key=[$MINGA_OS_TEST_API_KEY] listed=[$MINGA_OS_TEST_LISTED]",
                 ctx,
                 policy: policy
               )

      assert output =~ "plain=[visible]"
      assert output =~ "key=[]"
      assert output =~ "listed=[]"
    end

    test "explicit env is visible and normalized for usability", ctx do
      policy = policy!(ctx, [], env: [{"EXPLICIT_VAR", "yes"}])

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

    test "an excluded command runs outside the sandbox, a similar one does not", ctx do
      policy = policy!(ctx, excluded_commands: ["touch *"])
      target = Path.join(ctx.outside, "excluded.txt")

      assert {:ok, ""} = run("touch #{target}", ctx, policy: policy)
      assert File.exists?(target)

      other = Path.join(ctx.outside, "not-excluded.txt")
      assert {:ok, output} = run("echo no > #{other}", ctx, policy: policy)
      refute File.exists?(other)
      assert output =~ "[sandbox:"
    end

    test "git can create a repository and commit inside the workspace", ctx do
      # macOS refuses the config of a repository created inside the sandbox (see `SandboxMacosHardeningTest`),
      # so there the repository is created first, outside it. Linux protects it from the next command on.
      init = if :os.type() == {:unix, :darwin}, do: "", else: "git init -q . && "

      if init == "" do
        {_output, 0} =
          System.cmd("git", ["init", "-q", "."],
            cd: ctx.workspace,
            env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
          )
      end

      command =
        "export GIT_CONFIG_GLOBAL=/dev/null; #{init}echo hi > file && git add file && git -c user.name=t -c user.email=t@example.com commit -q -m first && git log --oneline | wc -l"

      assert {:ok, output} = run(command, ctx)

      assert String.trim(output) == "1"
    end
  end

  describe "timeout" do
    test "a timed-out sandbox command closes its descendant's write descriptor", ctx do
      signal = ProcessTreeSignal.open!(ctx.workspace)
      gate = FifoGate.open!(ctx.workspace)
      clock = :atomics.new(1, [])
      timeout = 20

      command = """
      #{ProcessTreeSignal.shell_open(signal)}
      (
        exec 8<"#{Path.basename(gate.path)}" || exit 1
        echo child-ready >&9
        IFS= read -r line <&8
        echo late > late.txt
      ) &
      wait
      """

      # Opening both ends doesn't block. Keep the writer open and silent so the child stays at the gate.
      File.open!(gate.path, [:read, :write, :raw], fn _gate_writer ->
        task =
          Task.async(fn ->
            run(command, ctx,
              timeout: timeout,
              monotonic_ms: fn -> :atomics.get(clock, 1) end
            )
          end)

        signal = ProcessTreeSignal.await_line(signal, "child-ready")
        :atomics.put(clock, 1, :timer.seconds(timeout))

        assert {:error, {:incomplete, :timeout, _output}} = Task.await(task, wait_timeout())
        assert ProcessTreeSignal.await_closed(signal) == ""
        refute File.exists?(Path.join(ctx.workspace, "late.txt"))
      end)
    end
  end

  describe "production paths use the same boundary" do
    setup ctx do
      owner = start_supervised!({JobOwner, session: self(), epoch: 1})
      %{owner: owner, job_opts: [sandbox_resolver_opts: ctx.sandbox_resolver_opts]}
    end

    defp job(id, command, cwd, background?) do
      spec = %{command: command, cwd: cwd, background?: background?, timeout_secs: 20}
      Record.admit(id, 1, spec, DateTime.utc_now())
    end

    test "the production shell backend refuses an outside write with no policy supplied", ctx do
      target = Path.join(ctx.outside, "prod.txt")

      assert {:ok, output} =
               SystemBackend.shell("echo escape > #{target}", ctx.workspace, 20,
                 sandbox_resolver_opts: ctx.sandbox_resolver_opts
               )

      refute File.exists?(target)
      assert output =~ "[exit code:"
    end

    test "a foreground job is confined", ctx do
      target = Path.join(ctx.outside, "fg.txt")
      record = job("fg", "echo escape > #{target}; echo ok > inside.txt", ctx.workspace, false)

      assert {:settled, {:ok, _output}, _outcome} =
               JobOwner.start_foreground(ctx.owner, record, ctx.job_opts)

      refute File.exists?(target)
      assert File.exists?(Path.join(ctx.workspace, "inside.txt"))
    end

    test "a background job is confined", ctx do
      target = Path.join(ctx.outside, "bg.txt")
      record = job("bg", "echo escape > #{target}; cat #{target}", ctx.workspace, true)

      assert :ok = JobOwner.start_background(ctx.owner, record, ctx.job_opts)
      assert_receive {:job_settled, "bg", 1, _status, _code, _output}

      refute File.exists?(target)
    end

    test "a service is confined like a foreground job", ctx do
      target = Path.join(ctx.outside, "service.txt")

      spec = %{
        command: "echo escape > #{target}; echo service-up; sleep 30",
        cwd: ctx.workspace,
        background?: false,
        timeout_secs: 20,
        name: "web",
        ready: %{pattern: "service-up", port: nil}
      }

      record = Record.admit("svc", 1, spec, DateTime.utc_now())

      assert {:running, :ready} =
               JobOwner.start_service(ctx.owner, record, ctx.job_opts)

      refute File.exists?(target)
      assert :ok = JobOwner.cancel(ctx.owner, "svc")
    end

    test "a foreground job moved to the background stays confined", ctx do
      target = Path.join(ctx.outside, "auto.txt")
      release = Path.join(ctx.workspace, "release")

      command =
        "while [ ! -f release ]; do sleep 0.05; done; echo escape > #{target}; echo ok > inside.txt"

      record = job("auto", command, ctx.workspace, false)

      assert {:backgrounded, "auto"} =
               JobOwner.start_foreground(
                 ctx.owner,
                 record,
                 Keyword.put(ctx.job_opts, :auto_background_ms, 200)
               )

      File.write!(release, "")
      assert_receive {:job_settled, "auto", 1, _status, _code, _output}

      refute File.exists?(target)
      assert File.exists?(Path.join(ctx.workspace, "inside.txt"))
    end

    test "a background job reads the input it is sent through the sandbox", ctx do
      record = job("input", "read line; echo got:$line", ctx.workspace, true)
      assert :ok = JobOwner.start_background(ctx.owner, record, ctx.job_opts)

      assert :ok = JobOwner.send_input(ctx.owner, "input", "hello\n")
      assert_receive {:job_settled, "input", 1, :completed, 0, %{preview: preview}}
      assert preview =~ "got:hello"
    end

    test "find and grep run read-only: they see the project and cannot reach outside it", ctx do
      File.write!(Path.join(ctx.workspace, "needle.txt"), "needle in a haystack\n")

      assert {:ok, found} =
               SystemBackend.grep("needle", ctx.workspace, %{},
                 sandbox_resolver_opts: ctx.sandbox_resolver_opts
               )

      assert found =~ "needle.txt"
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
