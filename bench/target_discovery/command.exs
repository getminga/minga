defmodule Drive.TargetDiscovery.Command do
  @moduledoc false

  @exec """
  stdin=$1 stdout=$2 stderr=$3
  shift 3
  exec 2>"$stderr" <"$stdin"
  if [ -n "$stdout" ]; then exec >"$stdout"; fi
  exec "$@"
  """

  @spec with_temp_dir((Path.t() -> result)) :: result when result: var
  def with_temp_dir(fun) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    path = Path.join(System.tmp_dir!(), "td-" <> suffix)
    File.mkdir!(path)

    try do
      File.chmod!(path, 0o700)
      fun.(path)
    after
      File.rm_rf!(path)
    end
  end

  @doc "Open a separate stdin pipe so EOF can be sent without discarding the exit status."
  @spec input!(Path.t()) :: :file.fd()
  def input!(path) do
    case System.cmd("mkfifo", [path], stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      {error, _} ->
        raise RuntimeError, "Could not create benchmark input pipe: #{String.trim(error)}"
    end

    # Open both ends here so startup does not block waiting for the child to open its reader.
    File.open!(path, [:read, :write, :raw, :binary])
  end

  @spec open(Path.t(), [String.t()], Path.t(), keyword()) :: port()
  def open(executable, args, cwd, opts) do
    stdin = Keyword.get(opts, :stdin, "/dev/null")
    stdout = Keyword.get(opts, :stdout, "")
    stderr = Keyword.fetch!(opts, :stderr)
    args = ["-c", @exec, "target-discovery", stdin, stdout, stderr, executable | args]

    env =
      for {key, value} <- Keyword.get(opts, :env, []), do: {to_charlist(key), to_charlist(value)}

    port_opts = [
      :binary,
      :exit_status,
      :in,
      args: Enum.map(args, &to_charlist/1),
      cd: to_charlist(cwd),
      env: env
    ]

    port_opts = if size = opts[:line], do: [{:line, size} | port_opts], else: port_opts
    Port.open({:spawn_executable, ~c"/bin/sh"}, port_opts)
  end

  @spec signal(port(), String.t()) :: :ok
  def signal(port, signal) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        System.cmd("/bin/kill", [signal, Integer.to_string(pid)], stderr_to_stdout: true)

      nil ->
        :ok
    end

    :ok
  end

  @spec run_agent!(Path.t(), [String.t()], Path.t(), Path.t(), pos_integer()) :: non_neg_integer()
  def run_agent!(executable, args, cwd, out, timeout) do
    stderr = Path.join(out, "agent.stderr")

    port =
      open(executable, args, cwd,
        stdout: Path.join(out, "agent.jsonl"),
        stderr: stderr,
        env: [
          {"ENABLE_TOOL_SEARCH", "false"},
          {"CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1"},
          {"DISABLE_AUTOUPDATER", "1"}
        ]
      )

    receive do
      {^port, {:exit_status, status}} -> status
    after
      timeout ->
        signal(port, "-KILL")

        receive do
          {^port, {:exit_status, _}} -> :ok
        end

        raise RuntimeError, "Agent timed out; see #{stderr}"
    end
  end
end
