defmodule Drive.TargetDiscovery.Runner do
  @moduledoc false

  alias Drive.TargetDiscovery.{Client, Command, Evaluator, Manifest, Proxy}

  @root Path.expand("../..", __DIR__)
  @script Path.join(@root, "bench/target_discovery.exs")
  @model "claude-haiku-4-5-20251001"
  @system "Use only the provided MCP tools, with a budget of eight calls including failures. For input, use named targets returned by the tools in this session, not coordinates or keys."
  @agent_flags [
    "-p",
    "--model",
    @model,
    "--effort",
    "low",
    "--restricted",
    "--setting-sources",
    "",
    "--strict-mcp-config",
    "--disable-slash-commands",
    "--tools",
    "",
    "--no-session-persistence",
    "--system-prompt",
    @system,
    "--output-format",
    "stream-json",
    "--verbose"
  ]
  @help """
  Usage: elixir bench/target_discovery.exs --out DIR [options]

  Run blinded Claude Code trials against a built checkout's real minga-drive MCP server.

    --out DIR       New directory for trial evidence and results (required).
    --checkout DIR  Checkout to drive, built in advance (defaults to this checkout).
    --baseline DIR  Require the frozen evaluator and agent settings recorded by this run.
    --claude PATH   Claude Code executable (defaults to claude); use a versioned path to pin it.
    --holdout       Run only the holdout; use after selecting a winner.
    -h, --help      Show this help.
  """

  @spec main([String.t()]) :: :ok
  def main(["--bridge", path]), do: Proxy.bridge(path)

  def main(argv) do
    {opts, rest, invalid} =
      OptionParser.parse(argv,
        strict: [
          out: :string,
          checkout: :string,
          baseline: :string,
          claude: :string,
          holdout: :boolean,
          help: :boolean
        ],
        aliases: [h: :help]
      )

    cond do
      opts[:help] -> IO.write(@help)
      invalid != [] or rest != [] -> raise ArgumentError, "Invalid arguments; see --help"
      not Keyword.has_key?(opts, :out) -> raise ArgumentError, "--out DIR is required; see --help"
      true -> run!(opts)
    end
  end

  defp run!(opts) do
    checkout = canonical_path(Keyword.get(opts, :checkout, @root))
    out = canonical_path(Keyword.fetch!(opts, :out))
    holdout = Keyword.get(opts, :holdout, false)
    executable = Keyword.get(opts, :claude, "claude")

    claude =
      case System.find_executable(executable) do
        nil -> raise ArgumentError, "Claude Code executable not found: #{executable}"
        found -> canonical_path(found)
      end

    version = agent_version!(claude)
    frozen = Manifest.frozen(@root, claude, version, @agent_flags)
    Manifest.write!(out, checkout, opts[:baseline], holdout, frozen)

    jobs =
      for number <- 1..Evaluator.trials(),
          trial_case <- Evaluator.cases(holdout),
          do: {trial_case, number}

    {passes, invalid} = collect_trials(checkout, out, claude, version, jobs)
    line = metric!(passes, invalid, length(jobs), holdout)
    File.write!(Path.join(out, "metric.txt"), [line, ?\n])
    IO.puts(line)
  end

  defp canonical_path(path) do
    path = Path.expand(path)

    if File.exists?(path) do
      case System.cmd("realpath", [path], stderr_to_stdout: true) do
        {canonical, 0} -> String.trim_trailing(canonical, "\n")
        {reason, _} -> raise ArgumentError, "Could not resolve #{path}: #{String.trim(reason)}"
      end
    else
      Path.join(canonical_path(Path.dirname(path)), Path.basename(path))
    end
  end

  defp agent_version!(claude) do
    case System.cmd(claude, ["--version"]) do
      {text, 0} ->
        case String.split(text, parts: 2) do
          [version | _] -> version
          [] -> raise RuntimeError, "Claude Code did not report its version"
        end

      {_text, status} ->
        raise RuntimeError, "Claude Code --version exited with status #{status}"
    end
  end

  defp collect_trials(checkout, out, claude, version, jobs) do
    {:ok, supervisor} = Task.Supervisor.start_link()

    try do
      File.open!(Path.join(out, "trials.jsonl"), [:write, :binary, :raw], fn results ->
        stream =
          Task.Supervisor.async_stream_nolink(
            supervisor,
            Enum.with_index(jobs, 1),
            fn {{trial_case, number}, index} ->
              trial_out =
                Path.join(out, "trial-" <> String.pad_leading(Integer.to_string(index), 2, "0"))

              trial(checkout, trial_out, trial_case, number, claude, version)
            end,
            max_concurrency: 3,
            ordered: false,
            timeout: :infinity
          )

        # Finish teardown for the other trials even when one fails. Do not publish a metric for a partial run.
        case Enum.reduce(stream, {0, 0}, &collect_trial(&1, &2, results)) do
          {:exit, reason} -> raise RuntimeError, "Trial failed: #{Exception.format_exit(reason)}"
          counts -> counts
        end
      end)
    after
      Supervisor.stop(supervisor)
    end
  end

  defp collect_trial(_result, {:exit, _reason} = failure, _file), do: failure
  defp collect_trial({:exit, _reason} = failure, _counts, _file), do: failure

  defp collect_trial({:ok, record}, {passes, invalid}, file) do
    :ok = :file.write(file, [JSON.encode_to_iodata!(record), ?\n])
    status = %{true => "PASS", false => "FAIL", nil => "INVALID SETUP"}[record["pass"]]

    IO.puts(
      "#{record["case"]} #{record["trial"]}: #{status}, #{record["calls"]} calls, #{record["failed_calls"]} failed, #{record["response_bytes"]} response bytes, #{inspect(record["proof"])}"
    )

    case record["pass"] do
      true -> {passes + 1, invalid}
      false -> {passes, invalid}
      nil -> {passes, invalid + 1}
    end
  end

  @spec metric!(non_neg_integer(), non_neg_integer(), pos_integer(), boolean()) :: String.t()
  def metric!(passes, invalid, total, _holdout) when invalid > 0 do
    raise RuntimeError,
          "No metric emitted: #{passes} passes across #{total - invalid} valid trials; #{invalid} trials lacked a verified starting surface."
  end

  def metric!(passes, 0, _total, holdout) do
    metric = if holdout, do: "holdout_success", else: "target_discovery_success"
    "METRIC #{metric}=#{passes}"
  end

  defp trial(checkout, out, trial_case, number, claude, version) do
    File.mkdir!(out)
    {_path, launch, setup, goal} = Evaluator.fixture(@root, trial_case)

    Client.with_driver(checkout, out, fn client, discovery, tools ->
      %{"instance" => instance} = Client.call!(client, "launch", launch)

      try do
        for action <- setup do
          Client.call!(client, "act", %{
            "instance" => instance,
            "action" => action,
            "settle" => false
          })
        end

        start =
          Client.call!(client, "capture", %{"instance" => instance, "name" => "benchmark-before"})

        record = %{"case" => trial_case, "trial" => number, "before" => start["files"]}

        if Evaluator.setup_valid?(trial_case, start) do
          summary =
            run_agent(client, discovery, tools, instance, trial_case, out, claude, version, goal)

          verify_trial(client, instance, trial_case, start, summary, record)
        else
          Map.merge(record, %{
            "pass" => nil,
            "calls" => 0,
            "failed_calls" => 0,
            "response_bytes" => 0,
            "proof" => %{"setup_error" => "Starting surface not visible"},
            "after" => nil
          })
        end
      after
        Client.call!(client, "quit", %{"instance" => instance})
      end
    end)
  end

  defp verify_trial(client, instance, trial_case, start, summary, record) do
    # A settle reply is not evidence of the outcome; the capture is.
    Client.call(client, "act", %{
      "instance" => instance,
      "action" => %{"action" => "waitFrame", "quietMs" => 500}
    })

    {captured_goal, proof, after_files} =
      case Client.call(client, "capture", %{"instance" => instance, "name" => "benchmark-after"}) do
        {:ok, final} ->
          {captured_goal, proof} = Evaluator.verdict(trial_case, start, final)
          {captured_goal, proof, final["files"]}

        {:error, reason} ->
          {false, %{"verification_error" => reason}, nil}
      end

    {pass, proof} = Evaluator.score(captured_goal, proof, summary.calls, summary.named_input)

    Map.merge(record, %{
      "pass" => pass,
      "calls" => summary.calls,
      "failed_calls" => summary.failed,
      "response_bytes" => summary.bytes,
      "proof" => proof,
      "after" => after_files
    })
  end

  defp run_agent(client, discovery, tools, instance, trial_case, out, claude, version, goal) do
    Command.with_temp_dir(fn working ->
      socket = Path.join(working, "mcp.sock")

      elixir =
        System.find_executable("elixir") || raise(RuntimeError, "Elixir executable not found")

      config = %{
        "mcpServers" => %{
          "minga_drive" => %{"command" => elixir, "args" => [@script, "--bridge", socket]}
        }
      }

      args =
        @agent_flags ++
          [
            "--mcp-config",
            JSON.encode!(config),
            "--allowedTools",
            "mcp__minga_drive__*",
            "--",
            goal
          ]

      {status, summary} =
        Proxy.with_relay(
          socket,
          client,
          discovery,
          tools,
          instance,
          trial_case,
          Path.join(out, "calls.jsonl"),
          fn ->
            Command.run_agent!(claude, args, working, out, 180_000)
          end
        )

      verify_agent!(out, version, status)
      summary
    end)
  end

  defp verify_agent!(out, version, status) do
    events =
      out
      |> Path.join("agent.jsonl")
      |> File.stream!()
      |> Stream.map(&String.trim/1)
      |> Stream.reject(&(&1 == ""))
      |> Enum.map(&JSON.decode!/1)

    start = Enum.find(events, %{}, &(&1["subtype"] == "init"))
    actual = MapSet.new(Map.get(start, "tools", []))
    expected = MapSet.new(Evaluator.tools(), &("mcp__minga_drive__" <> &1))

    unless actual == expected and start["model"] == @model and
             start["claude_code_version"] == version do
      extra = actual |> MapSet.difference(expected) |> Enum.sort()
      missing = expected |> MapSet.difference(actual) |> Enum.sort()

      raise RuntimeError,
            "Wrong agent environment: version=#{inspect(start["claude_code_version"])}, model=#{inspect(start["model"])}, unexpected tools=#{inspect(extra)}, missing tools=#{inspect(missing)}"
    end

    finish = Enum.find(events, %{}, &(&1["type"] == "result"))

    unless status == 0 and finish["is_error"] === false do
      raise RuntimeError,
            "Agent failed: #{inspect(finish["subtype"])}, exit #{status}; see #{Path.join(out, "agent.stderr")}"
    end
  end
end
