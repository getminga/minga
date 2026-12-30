defmodule Drive.CLI do
  @moduledoc false
  alias Drive.{Instance, MCP, Profile, Runner, Runtime}

  @root Path.expand("../..", __DIR__)
  @common [out: :string, timeout: :float, build: :boolean, help: :boolean]
  @usage """
  Drive isolated debug Minga.app instances with JSONL scripts or live through MCP.

      scripts/minga-drive run SCRIPT [SCRIPT ...] [--instances N] [--out DIR] [--no-build] [--timeout SECONDS]
      scripts/minga-drive mcp [--out DIR] [--no-build] [--timeout SECONDS]

  Builds the debug app unless --no-build is set. The default first-frame timeout is 120 seconds.
  The default output folder is tmp/drive. Each invocation gets a separate folder for its captures and logs.

  A script starts with a launch action. Follow it with input, capture and assert actions, one JSON object per line.
  See test/drive/drag_split_divider.jsonl for a complete example and docs/DRIVE-MCP.md for the MCP tools.

  ASSERTIONS read the active editor pane of a capture (editor.active).
    "that": a field path such as "buffer", "topLine", "bottomLine", "topRank", "localOffsetRows", "committed.anchorTop" or "viewport.totalLines"
    "op": ==, !=, <, <=, >, >=
    "value": a number, text or "$NAME.path" for a field of an earlier capture, with an optional "plus" to add to it

  Special checks for "that":
    "rowsMatchFile"   Every visible row shows the corresponding line of the file opened at launch.
    "fillsViewport"   Every text-area row is filled, without blank rows past the end.
    "showsLastLine"   A visible row shows the last line of the file.
    "showsEnd"        The bottom row is the buffer's last visual row.
    "accessibilityElement"   Match all supplied fields on one element, including offscreen elements.
      Example: "value": {"role": "AXStaticText", "value": "Expected text"}. Use "op": "!=" to require no match.
  """

  @spec main([String.t()]) :: non_neg_integer()
  def main([cmd | args]) when cmd in ["run", "mcp"] do
    switches = if cmd == "run", do: [instances: :integer] ++ @common, else: @common
    {flags, files} = OptionParser.parse!(args, strict: switches, aliases: [h: :help])

    if flags[:help] do
      main(["--help"])
    else
      execute(cmd, flags, files)
    end
  rescue
    error in [ArgumentError, RuntimeError, File.Error, File.CopyError, OptionParser.ParseError] ->
      IO.puts(:stderr, "minga-drive: #{Exception.message(error)}")
      2
  end

  def main([flag]) when flag in ["--help", "-h"] do
    IO.puts(@usage)
    0
  end

  def main(_) do
    IO.puts(:stderr, @usage)
    2
  end

  defp execute(cmd, flags, files) do
    timeout = round(Keyword.get(flags, :timeout, 120) * 1_000)
    if timeout < 1, do: raise(ArgumentError, "--timeout must be positive")
    Instance.validate_timeout!(timeout)
    opts = %{root: @root, build: Keyword.get(flags, :build, true), timeout: timeout}
    out = Path.expand(flags[:out] || Path.join(@root, "tmp/drive"))

    case cmd do
      "run" ->
        if files == [], do: raise(ArgumentError, "run requires at least one script")
        instances = Keyword.get(flags, :instances, 1)
        if instances < 1, do: raise(ArgumentError, "--instances is at least 1")

        path =
          if flags[:out],
            do: out,
            else: Path.join(out, Calendar.strftime(NaiveDateTime.local_now(), "%Y%m%d-%H%M%S"))

        scripts = Enum.map(files, &{&1, Runner.parse!(&1)})

        with_runtime(nil, fn runtime ->
          if opts.build,
            do: Runtime.ensure_built!(runtime, @root),
            else: Profile.check_built!(@root)

          ok =
            Enum.reduce(scripts, true, fn {file, actions}, passed ->
              Runner.run(file, actions, instances, path, timeout, @root) and passed
            end)

          if ok, do: 0, else: 1
        end)

      "mcp" ->
        if files != [], do: raise(ArgumentError, "mcp does not take script paths")
        :ok = :io.setopts(:standard_io, [:binary, encoding: :latin1])
        output = Runtime.private_dir!(out, "mcp-")
        workspace = Runtime.temp_dir!("md-")

        with_runtime(workspace, fn runtime ->
          server = Map.merge(opts, %{runtime: runtime, workspace: workspace, out: output})

          MCP.serve(IO.binstream(:stdio, :line), &write/1, &Runtime.call(server, &1, &2), fn ->
            Runtime.close_launches(runtime)
          end)

          0
        end)
    end
  end

  defp with_runtime(workspace, command) do
    {:ok, runtime} = Runtime.start_link(name: Runtime)

    traps =
      for {signal, status} <- [sigterm: 143, sighup: 129] do
        {:ok, ref} =
          System.trap_signal(signal, fn ->
            cleanup(runtime, workspace, true)
            System.halt(status)
          end)

        {signal, ref}
      end

    try do
      command.(runtime)
    after
      cleanup(runtime, workspace, false)
      for {signal, ref} <- traps, do: System.untrap_signal(signal, ref)
    end
  end

  defp cleanup(runtime, workspace, force) do
    if Process.alive?(runtime), do: Runtime.shutdown(runtime, force)
    if workspace, do: File.rm_rf!(workspace)
  end

  defp write(message), do: IO.binwrite(:stdio, [JSON.encode_to_iodata!(message), ?\n])
end
