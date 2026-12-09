defmodule Minga.ExternalCommand.Port do
  @moduledoc """
  Port-backed `Minga.ExternalCommand`: the command is the Port's direct child.

  Stopping sends TERM and then KILL to that child, closes the Port and drains its messages. It does not reach the child's own descendants; a command that needs its whole process group killed runs under `minga-hook-runner`, which owns the group.
  """

  @behaviour Minga.ExternalCommand

  @enforce_keys [:port]
  defstruct [:port, :os_pid]

  @typedoc "A running Port command."
  @type t :: %__MODULE__{port: port(), os_pid: pos_integer() | nil}

  @impl true
  @spec start(String.t(), [String.t()], keyword()) :: {:ok, t()} | {:error, term()}
  def start(executable, args, opts) when is_binary(executable) and is_list(args) do
    port = Port.open({:spawn_executable, executable}, port_options(args, opts))
    handle = %__MODULE__{port: port, os_pid: os_pid(port)}

    case Keyword.get(opts, :input) do
      nil -> :ok
      input -> send_input(port, input)
    end

    {:ok, handle}
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @impl true
  @spec next(t(), non_neg_integer() | :infinity) :: Minga.ExternalCommand.event()
  def next(%__MODULE__{port: port} = handle, wait_ms) do
    receive do
      {^port, {:data, data}} when is_binary(data) -> {:data, data, handle}
      {^port, {:exit_status, status}} -> {:exit_status, status, handle}
    after
      wait_ms -> {:timeout, handle}
    end
  end

  @impl true
  @spec stop(t()) :: :ok
  def stop(%__MODULE__{port: port, os_pid: os_pid}) do
    signal(os_pid, "-TERM")
    signal(os_pid, "-KILL")

    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    drain(port)
  end

  @spec port_options([String.t()], keyword()) :: list()
  defp port_options(args, opts) do
    options = [:binary, :exit_status, :hide, args: args]

    options =
      if Keyword.get(opts, :stderr_to_stdout, false),
        do: [:stderr_to_stdout | options],
        else: options

    options =
      case Keyword.get(opts, :env) do
        nil -> options
        env -> [{:env, env} | options]
      end

    case Keyword.get(opts, :cd) do
      nil -> options
      cd -> [{:cd, cd} | options]
    end
  end

  @spec send_input(port(), iodata()) :: :ok
  defp send_input(port, input) do
    Port.command(port, input)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec os_pid(port()) :: pos_integer() | nil
  defp os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} when is_integer(pid) and pid > 0 -> pid
      _other -> nil
    end
  end

  @spec signal(pos_integer() | nil, String.t()) :: :ok
  defp signal(nil, _signal), do: :ok

  defp signal(os_pid, signal) do
    # A nonzero status is expected when the command has already exited, so only a `kill` that cannot run is reported.
    kill = System.find_executable("kill") || "/bin/kill"

    {_output, _status} =
      System.cmd(kill, [signal, Integer.to_string(os_pid)], stderr_to_stdout: true)

    :ok
  rescue
    error ->
      Minga.Log.warning(
        :editor,
        "Could not send #{signal} to process #{os_pid}, which may still be running: #{Exception.message(error)}"
      )
  end

  @spec drain(port()) :: :ok
  defp drain(port) do
    receive do
      {^port, _message} -> drain(port)
      {:EXIT, ^port, _reason} -> drain(port)
    after
      0 -> :ok
    end
  end
end
