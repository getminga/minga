defmodule Minga.Bench.AgentSandboxSpawn do
  @moduledoc """
  Measures what the agent command sandbox costs on the production shell path.

  Three paths run the same workloads, alternating in each repetition so drift hits all of them equally:

    * `baseline`: `/bin/sh -c` through a BEAM Port, no sandbox and no Minga code. This is the floor.
    * `backend`: the sandbox backend's wrapped argv through the same Port. This is the backend overhead alone, comparable to the #3438 measurements.
    * `production`: `MingaAgent.Tools.ProcessBackend.System.shell/4`, the path the agent tool uses. It adds policy construction, the hook-runner process group, the output-reader FIFO and the collector.

  It also times policy construction on its own and records the BEAM process count and memory around each production run.

  ## Running

      XDG_DATA_HOME=$(mktemp -d) mix run bench/agent_sandbox_spawn.exs -- --reps 30 --output /tmp/agent_sandbox_spawn.json

  `--nested-repos N` adds N repositories to the workspace.

  Run it in the dev or prod environment (the default sandbox backend is selected there; the test environment substitutes a passthrough). Use `MIX_ENV=prod` for numbers you mean to quote. `XDG_DATA_HOME` must be a temporary directory, so the run never writes your real `agent_events.db`; the script refuses otherwise. It prints a p50/p95 table and writes every raw sample as JSON.
  """

  alias MingaAgent.Tools.ProcessBackend.System, as: Production
  alias MingaAgent.Tools.SandboxBackend.Resolver
  alias MingaAgent.Tools.SandboxPolicy

  @workloads [
    {"noop", "true"},
    # #3438's compile fixture: one hello-world object file.
    {"cc_compile", "cc -c hello.c -o hello.o"},
    {"runtime_start", "erl -noshell -eval 'halt().'"},
    {"output_51200", "head -c 51200 /dev/zero | tr '\\\\0' x"}
  ]

  @spec main([String.t()]) :: :ok
  def main(argv) do
    # `mix run script -- --flag` hands the "--" through, and OptionParser stops at it.
    argv = Enum.drop_while(argv, &(&1 == "--"))

    {opts, _rest} = OptionParser.parse!(argv, strict: [reps: :integer, output: :string, warmup: :integer, nested_repos: :integer])
    # The sandbox is off by default; the bench measures it on.
    {:ok, true} = Minga.Config.Options.set(:agent_sandbox_enabled, true)
    reps = Keyword.get(opts, :reps, 30)
    warmup = Keyword.get(opts, :warmup, 3)
    workspace = Path.join(System.tmp_dir!(), "minga-sandbox-bench-#{System.unique_integer([:positive])}")
    File.mkdir_p!(workspace)
    File.write!(Path.join(workspace, "hello.c"), "#include <stdio.h>\nint main(void) { puts(\"hello\"); return 0; }\n")
    make_nested_repos(workspace, Keyword.get(opts, :nested_repos, 0))

    {:ok, policy} = SandboxPolicy.for_workspace(workspace)
    backend = select_backend!()

    results =
      for {name, command} <- @workloads do
        # Warm the page cache and the BEAM code paths once, then discard.
        for _ <- 1..warmup, do: run_all(command, workspace, policy)
        samples = for _ <- 1..reps, do: run_all(command, workspace, policy)
        {name, samples}
      end

    policy_us = for _ <- 1..reps, do: timed(fn -> SandboxPolicy.for_workspace(workspace) end)

    IO.puts("protected paths=#{length(policy.protected_paths)}")
    report(results, policy_us, backend, reps, opts[:output])
    File.rm_rf(workspace)
    :ok
  end

  # Repository directories the sandbox protects, to measure a project with many of them.
  defp make_nested_repos(_workspace, 0), do: :ok

  defp make_nested_repos(workspace, count) do
    for index <- 1..count do
      git = Path.join([workspace, "repo#{index}", ".git"])
      File.mkdir_p!(Path.join(git, "hooks"))
      File.write!(Path.join(git, "config"), "")
      File.write!(Path.join(git, "HEAD"), "ref: refs/heads/main\n")
    end

    :ok
  end

  defp select_backend! do
    case Resolver.select() do
      {:ok, backend} -> backend
      other -> raise "no sandbox backend: #{inspect(other)}"
    end
  end

  defp run_all(command, workspace, policy) do
    {:ok, argv} = Resolver.wrap_argv(policy, ["/bin/sh", "-c", command])
    [exe | args] = argv

    baseline = timed(fn -> port_run("/bin/sh", ["-c", command], workspace) end)
    backend = timed(fn -> port_run(exe, args, workspace) end)

    before = %{processes: :erlang.system_info(:process_count), memory: :erlang.memory(:total)}
    production = timed(fn -> {:ok, _} = Production.shell(command, workspace, 30, []) end)
    after_ = %{processes: :erlang.system_info(:process_count), memory: :erlang.memory(:total)}

    %{
      baseline_us: baseline,
      backend_us: backend,
      production_us: production,
      process_delta: after_.processes - before.processes,
      memory_delta_bytes: after_.memory - before.memory
    }
  end

  defp port_run(exe, args, cwd) do
    port =
      Port.open({:spawn_executable, exe}, [:binary, :exit_status, :stderr_to_stdout, args: args, cd: cwd])

    drain(port)
  end

  defp drain(port) do
    receive do
      {^port, {:data, _}} -> drain(port)
      {^port, {:exit_status, status}} -> status
    end
  end

  defp timed(fun) do
    {us, _} = :timer.tc(fun)
    us
  end

  defp report(results, policy_us, backend, reps, output) do
    IO.puts("backend=#{inspect(backend)} reps=#{reps} os=#{inspect(:os.type())} otp=#{System.otp_release()}")
    IO.puts("policy construction (us): p50=#{pct(policy_us, 50)} p95=#{pct(policy_us, 95)}")
    IO.puts("\n#{pad("workload", 16)}#{pad("path", 12)}#{pad("p50 ms", 10)}#{pad("p95 ms", 10)}")

    for {name, samples} <- results, {label, key} <- [{"baseline", :baseline_us}, {"backend", :backend_us}, {"production", :production_us}] do
      values = Enum.map(samples, &Map.fetch!(&1, key))
      IO.puts("#{pad(name, 16)}#{pad(label, 12)}#{pad(ms(pct(values, 50)), 10)}#{pad(ms(pct(values, 95)), 10)}")
    end

    IO.puts("\nproduction process delta (max) and memory delta bytes (p50) per workload")

    for {name, samples} <- results do
      IO.puts("#{pad(name, 16)}procs=#{samples |> Enum.map(& &1.process_delta) |> Enum.max()} mem_p50=#{samples |> Enum.map(& &1.memory_delta_bytes) |> pct(50)}")
    end

    if output do
      File.write!(output, :json.encode(%{backend: inspect(backend), reps: reps, policy_us: policy_us, results: Map.new(results)}))
      IO.puts("\nraw samples written to #{output}")
    end
  end

  defp pct(values, p) do
    sorted = Enum.sort(values)
    Enum.at(sorted, min(length(sorted) - 1, round(p / 100 * (length(sorted) - 1))))
  end

  defp ms(us), do: :erlang.float_to_binary(us / 1000, decimals: 2)
  defp pad(value, width), do: String.pad_trailing(to_string(value), width)
end

# `mix run` starts the application, which opens `agent_events.db` under the data directory before this script runs, so the script can't redirect it afterwards. It refuses to run unless the caller pointed `XDG_DATA_HOME` at a throwaway directory.
tmp = System.tmp_dir!() |> Path.expand()

unless String.starts_with?(Minga.UserPaths.data_dir(), tmp <> "/") do
  IO.puts(:stderr, "refusing to run: the bench would write #{Minga.UserPaths.data_dir()}. Run it as:\n  XDG_DATA_HOME=$(mktemp -d) mix run bench/agent_sandbox_spawn.exs -- --reps 30")
  System.halt(2)
end

Minga.Bench.AgentSandboxSpawn.main(System.argv())
