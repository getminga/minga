defmodule MingaAgent.Tools.Shell.Operation do
  @moduledoc """
  Starts one native shell operation in its own process group and cancels it
  through the hook runner's control protocol.

  Each operation runs inside `minga-hook-runner --shell`, which forks the
  command into a dedicated POSIX process group. Cancellation sends a protocol
  byte that triggers TERM, one second of grace, then KILL on the entire
  group. If the hook runner does not exit within `@cancel_wait_ms` after the
  cancel signal, the BEAM escalates to an OS-level SIGKILL on the hook runner
  process itself.

  An operation opened with `input?: true` runs under `--shell-input`: the
  command reads its standard input from a pipe that `send_input/2` writes and
  `close_input/1` closes. Otherwise the command reads `/dev/null`.

  This module starts whatever arguments it is given and does not confine them.
  Its only production caller is `Shell.OutputReader`, which receives a command
  that `MingaAgent.Tools.Shell` has already wrapped in the sandbox backend. Do
  not call it with a model-directed command.
  """

  # The runner allows the group one second between TERM and KILL, so the BEAM waits longer than that.
  @cancel_wait_ms 3_000

  # Control bytes of the runner's stdin protocol (`rust/minga-helpers/src/bin/minga_hook_runner.rs`).
  @control_input 3
  @control_close_input 4
  @max_input_frame 65_536

  @type transport :: :group | :bubblewrap
  @type namespace_grant :: (pos_integer(), integer() -> :ok | {:error, atom()})
  @type register_group ::
          (port(), pos_integer(), transport(), integer() ->
             {:ok, namespace_grant() | nil} | {:error, atom()})
  @type open_result ::
          {:ok, port()} | {:awaiting_namespace, port(), namespace_grant()} | {:error, String.t()}

  # The helper makes this shell the group leader before exec. Nothing from the caller runs until
  # the custodian queues the release line. EOF or a closed helper before then cannot run the payload.
  @group_bootstrap ~S"""
  printf 'minga-group:%s\n' "$$"
  IFS= read -r minga_release && [ "$minga_release" = minga-release ] || exit 125
  """

  @doc "Starts a shell operation with the provided `/bin/sh -c` arguments."
  @spec open([String.t()], String.t(), [{charlist(), charlist() | false}], [atom()], keyword()) ::
          open_result()
  def open(args, cwd, env, options \\ [], opts \\ []) do
    path = Path.join(:code.priv_dir(:minga), "minga-hook-runner")
    register = Keyword.get(opts, :register_group)
    transport = Keyword.get(opts, :lifetime_transport, :group)
    input? = transport == :bubblewrap or Keyword.get(opts, :input?, false)
    mode = if input? or register, do: "--shell-input", else: "--shell"
    args = if register, do: gated_args(args, input?), else: args

    port =
      Port.open({:spawn_executable, path}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:args, [mode | args]},
        {:cd, cwd},
        {:env, env} | options
      ])

    case {transport, register} do
      {:group, nil} ->
        {:ok, port}

      {:bubblewrap, nil} ->
        close_unreleased(port, :missing_sandbox_custodian)

      {transport, callback} ->
        await_group(port, callback, transport, Keyword.fetch!(opts, :deadline), "")
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  @spec gated_args([String.t()], boolean()) :: [String.t()]
  defp gated_args([command | args], input?) do
    stdin = if input?, do: "", else: "exec </dev/null\n"
    [@group_bootstrap <> stdin <> command | args]
  end

  @spec await_group(port(), register_group(), transport(), integer(), binary()) :: open_result()
  defp await_group(port, register, transport, deadline, prefix) do
    receive do
      {^port, {:data, bytes}} when byte_size(prefix) + byte_size(bytes) <= 40 ->
        case :binary.split(prefix <> bytes, "\n") do
          ["minga-group:" <> group, ""] ->
            register_group(port, group, register, transport, deadline)

          [partial] ->
            await_group(port, register, transport, deadline, partial)

          _invalid ->
            close_unreleased(port, :invalid_process_group)
        end

      {^port, _message} ->
        close_unreleased(port, :group_bootstrap_closed)

      {:EXIT, ^port, _reason} ->
        close_unreleased(port, :group_bootstrap_closed)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        close_unreleased(port, :timeout)
    end
  end

  @spec register_group(port(), binary(), register_group(), transport(), integer()) ::
          open_result()
  defp register_group(port, group, register, transport, deadline) do
    case Integer.parse(group) do
      {pgid, ""} when pgid > 1 ->
        case {transport, register.(port, pgid, transport, deadline)} do
          {:group, {:ok, nil}} ->
            {:ok, port}

          {:bubblewrap, {:ok, grant}} when is_function(grant, 2) ->
            {:awaiting_namespace, port, grant}

          {_, {:error, reason}} ->
            close_unreleased(port, reason)

          _invalid ->
            close_unreleased(port, :missing_sandbox_custodian)
        end

      _invalid ->
        close_unreleased(port, :invalid_process_group)
    end
  end

  @spec close_unreleased(port(), atom()) :: {:error, String.t()}
  defp close_unreleased(port, reason) do
    close(port)
    {:error, Atom.to_string(reason)}
  end

  @doc "Releases the next bootstrap gate after the launch owner registers its lifetime receipt."
  @spec release_gate(port(), integer()) :: :ok | {:error, :closed | :timeout}
  def release_gate(port, deadline) do
    release = "minga-release\n"

    cond do
      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :timeout}

      Port.command(port, [@control_input, <<byte_size(release)::32>>, release], [:nosuspend]) ->
        :ok

      true ->
        {:error, :closed}
    end
  rescue
    ArgumentError -> {:error, :closed}
  end

  @doc """
  Requests cancellation and waits for the helper to finish group teardown.

  Sends the cancel byte to the hook runner, which triggers TERM then KILL on
  the child process group. If the hook runner does not exit within
  `@cancel_wait_ms`, the BEAM sends SIGKILL to the hook runner process itself
  as a last resort. The Port is always closed and drained before returning.
  """
  @spec cancel(port()) :: :ok
  def cancel(port) do
    os_pid = port_os_pid(port)
    previous = Process.flag(:trap_exit, true)

    try do
      case send_cancel(port) do
        :ok ->
          case await_exit(port, System.monotonic_time(:millisecond) + @cancel_wait_ms) do
            :exited -> :ok
            :timeout -> kill_by_pid(os_pid)
          end

        :closed ->
          # Port already closed. The hook runner exited on its own and already
          # killed the process group (normal-exit cleanup in the helper).
          :ok
      end
    after
      close(port)
      Process.flag(:trap_exit, previous)
    end

    :ok
  end

  @doc """
  Writes `data` to the standard input of an operation opened with `input?: true`.

  Any process may call it; the runner queues the bytes until the command reads them. Returns `{:error, :closed}` once the operation ended.
  """
  @spec send_input(port(), binary()) :: :ok | {:error, :closed}
  def send_input(_port, <<>>), do: :ok

  def send_input(port, data) when is_binary(data) do
    {frame, rest} = split_input(data)
    Port.command(port, [@control_input, <<byte_size(frame)::32>>, frame])
    send_input(port, rest)
  rescue
    ArgumentError -> {:error, :closed}
  end

  @doc "Closes the standard input of an operation opened with `input?: true`, after any queued input is written."
  @spec close_input(port()) :: :ok | {:error, :closed}
  def close_input(port) do
    Port.command(port, <<@control_close_input>>)
    :ok
  rescue
    ArgumentError -> {:error, :closed}
  end

  @spec split_input(binary()) :: {binary(), binary()}
  defp split_input(data) when byte_size(data) <= @max_input_frame, do: {data, <<>>}

  defp split_input(data) do
    <<frame::binary-size(@max_input_frame), rest::binary>> = data
    {frame, rest}
  end

  @spec send_cancel(port()) :: :ok | :closed
  defp send_cancel(port) do
    Port.command(port, <<1>>)
    :ok
  rescue
    ArgumentError -> :closed
  end

  @spec await_exit(port(), integer()) :: :exited | :timeout
  defp await_exit(port, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining == 0 do
      :timeout
    else
      receive do
        {^port, {:exit_status, _status}} -> :exited
        {^port, {:data, _bytes}} -> await_exit(port, deadline)
        {^port, :eof} -> await_exit(port, deadline)
        {:EXIT, ^port, _reason} -> :exited
      after
        remaining -> :timeout
      end
    end
  end

  @spec port_os_pid(port()) :: pos_integer() | nil
  defp port_os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} when is_integer(pid) and pid > 0 -> pid
      _other -> nil
    end
  end

  @spec kill_by_pid(pos_integer() | nil) :: :ok
  defp kill_by_pid(nil), do: :ok

  defp kill_by_pid(os_pid) do
    System.cmd("/bin/kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
    :ok
  rescue
    _ -> :ok
  end

  @spec close(port()) :: :ok
  defp close(port) do
    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    drain(port)
  end

  @spec drain(port()) :: :ok
  defp drain(port) do
    receive do
      {^port, _msg} -> drain(port)
      {:EXIT, ^port, _reason} -> drain(port)
    after
      0 -> :ok
    end
  end
end
