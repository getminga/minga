defmodule MingaAgent.Subagent.OSWriter do
  @moduledoc """
  Checkout writers outlive the BEAM request that launched them. The helper owns
  cancellation; this observer can only confirm that the admitted group is gone.
  """

  alias MingaAgent.Subagent.LaunchCustody
  alias MingaAgent.Tools.SandboxBackend
  alias MingaAgent.Tools.Shell.Operation

  @exit_observation_ms 5_000

  @type target :: {:group | :namespace, pos_integer()}
  @type observation :: %{
          observer: pid(),
          monitor: reference(),
          proof: reference(),
          os_id: pos_integer(),
          status: :running | :gone | :unconfirmed
        }

  @spec git(String.t(), [String.t()], keyword(), pos_integer(), Operation.register_group()) ::
          {String.t(), non_neg_integer()}
  def git(executable, args, opts, timeout, register) do
    deadline = System.monotonic_time(:millisecond) + timeout
    command = "exec " <> SandboxBackend.shell_join([executable | args])
    cwd = Keyword.get_lazy(opts, :cd, &File.cwd!/0)

    case Operation.open([command], cwd, [], [], deadline: deadline, register_group: register) do
      {:ok, port} -> collect_git(port, deadline, [])
      {:error, "timeout"} -> {"git command timed out", 124}
      {:error, message} -> {message, 1}
    end
  end

  @spec collect_git(port(), integer(), [binary()]) :: {String.t(), non_neg_integer()}
  defp collect_git(port, deadline, chunks) do
    receive do
      {^port, {:data, bytes}} -> collect_git(port, deadline, [bytes | chunks])
      {^port, {:exit_status, status}} -> {IO.iodata_to_binary(Enum.reverse(chunks)), status}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        Operation.cancel(port)
        {"git command timed out", 124}
    end
  end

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
