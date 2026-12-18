defmodule MingaAgent.Subagent.OSWriter do
  @moduledoc """
  Checkout writers outlive the BEAM request that launched them. The helper owns
  cancellation; this observer can only confirm that the admitted group is gone.
  """

  alias MingaAgent.Subagent.LaunchCustody
  alias MingaAgent.Tools.SandboxBackend
  alias MingaAgent.Tools.Shell.Operation
  alias MingaAgent.Tools.Shell.OutputReader

  @exit_observation_ms 5_000

  @type target :: {:group | :namespace, pos_integer()}
  @type observation :: %{
          observer: pid(),
          monitor: reference(),
          proof: reference(),
          os_id: pos_integer(),
          status: :running | :gone | :unconfirmed
        }

  @typep git_result :: {String.t(), non_neg_integer()}
  @git_timeout {"git command timed out", 124}

  @spec git(
          [String.t(), ...],
          keyword(),
          integer(),
          Operation.register_group(),
          Operation.transport()
        ) ::
          git_result()
  def git(argv, opts, deadline, register, transport) do
    if remaining(deadline) > 0 do
      command = "exec " <> SandboxBackend.shell_join(argv)
      cwd = Keyword.get_lazy(opts, :cd, &File.cwd!/0)

      env =
        Enum.map(Keyword.get(opts, :env, []), fn {key, value} ->
          {to_charlist(key), if(value, do: to_charlist(value), else: false)}
        end)

      run_git(command, cwd, env, deadline, register, transport)
    else
      @git_timeout
    end
  end

  @spec run_git(
          String.t(),
          String.t(),
          OutputReader.env(),
          integer(),
          Operation.register_group(),
          Operation.transport()
        ) ::
          git_result()
  defp run_git(command, cwd, env, deadline, register, :group) do
    case Operation.open([command], cwd, env, [], deadline: deadline, register_group: register) do
      {:ok, port} -> collect_git(port, deadline, [])
      {:error, "timeout"} -> @git_timeout
      {:error, message} -> {message, 1}
    end
  end

  defp run_git(command, cwd, env, deadline, register, :bubblewrap) do
    case OutputReader.open(command, cwd, env, deadline,
           register_group: register,
           lifetime_transport: :bubblewrap
         ) do
      {:ok, reader} -> collect_sandbox_git(reader, deadline, [])
      {:error, :timeout} -> @git_timeout
      {:error, reason} -> {inspect(reason), 1}
    end
  end

  @spec collect_git(port(), integer(), [binary()]) :: git_result()
  defp collect_git(port, deadline, chunks) do
    case remaining(deadline) do
      0 ->
        cancel_git(port)

      wait ->
        receive do
          {^port, {:data, bytes}} -> collect_git(port, deadline, [bytes | chunks])
          {^port, {:exit_status, status}} -> git_result(chunks, status, deadline)
        after
          wait -> cancel_git(port)
        end
    end
  end

  @spec collect_sandbox_git(OutputReader.t(), integer(), [binary()]) :: git_result()
  defp collect_sandbox_git(reader, deadline, chunks) do
    case remaining(deadline) do
      0 ->
        OutputReader.stop(reader)
        @git_timeout

      wait ->
        case OutputReader.next(reader, wait) do
          {:data, bytes, reader} ->
            collect_sandbox_git(reader, deadline, [bytes | chunks])

          {:exit_status, status, _reader} ->
            git_result(chunks, status, deadline)

          {:timeout, reader} ->
            collect_sandbox_git(reader, deadline, chunks)

          {:error, reason, reader} ->
            OutputReader.stop(reader)
            {inspect(reason), 1}
        end
    end
  end

  @spec cancel_git(port()) :: git_result()
  defp cancel_git(port) do
    Operation.cancel(port)
    @git_timeout
  end

  @spec git_result([binary()], non_neg_integer(), integer()) :: git_result()
  defp git_result(chunks, status, deadline) do
    if remaining(deadline) > 0,
      do: {IO.iodata_to_binary(Enum.reverse(chunks)), status},
      else: @git_timeout
  end

  @spec remaining(integer()) :: non_neg_integer()
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  @spec observe(port(), target(), pid(), LaunchCustody.launch_key(), reference()) :: observation()
  def observe(port, {_scope, os_id} = target, custodian, key, receipt) do
    proof = make_ref()

    {observer, monitor} =
      spawn_monitor(fn ->
        port_ref = :erlang.monitor(:port, port)
        owner_ref = Process.monitor(custodian)

        receive do
          {:DOWN, ^port_ref, :port, ^port, _reason} ->
            deadline = System.monotonic_time(:millisecond) + @exit_observation_ms
            await_absence(target, custodian, owner_ref, key, receipt, proof, deadline)

          {:DOWN, ^owner_ref, :process, ^custodian, _reason} ->
            :ok
        end
      end)

    %{observer: observer, monitor: monitor, proof: proof, os_id: os_id, status: :running}
  end

  @spec await_absence(
          target(),
          pid(),
          reference(),
          LaunchCustody.launch_key(),
          reference(),
          reference(),
          integer() | nil
        ) :: :ok
  defp await_absence(target, custodian, owner_ref, key, receipt, proof, deadline) do
    if absent?(target) do
      send(custodian, {:os_writer_observation, key, receipt, target, proof, :gone})
      :ok
    else
      deadline =
        if deadline && System.monotonic_time(:millisecond) >= deadline do
          send(custodian, {:os_writer_observation, key, receipt, target, proof, :unconfirmed})
          nil
        else
          deadline
        end

      receive do
        {:DOWN, ^owner_ref, :process, ^custodian, _reason} -> :ok
      after
        250 -> await_absence(target, custodian, owner_ref, key, receipt, proof, deadline)
      end
    end
  end

  @spec absent?(target()) :: boolean()
  defp absent?({scope, os_id}) do
    # Reaping Bubblewrap's exact namespace init follows the kernel's wait for every namespace member.
    id = if scope == :group, do: "-#{os_id}", else: Integer.to_string(os_id)

    case System.cmd("/bin/kill", ["-0", "--", id],
           stderr_to_stdout: true,
           env: [{"LC_ALL", "C"}]
         ) do
      {message, 1} ->
        message in [
          "kill: sending signal to #{id} failed: No such process\n",
          "kill: #{id}: No such process\n",
          "kill: (#{id}): No such process\n",
          "/bin/kill: (#{id}): No such process\n"
        ]

      _unknown_or_alive ->
        false
    end
  rescue
    ErlangError -> false
  end
end
