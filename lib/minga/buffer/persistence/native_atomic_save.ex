defmodule Minga.Buffer.Persistence.NativeAtomicSave do
  @moduledoc false

  alias Minga.Buffer.CancellationGate
  alias Minga.Buffer.Persistence

  @default_synchronous Application.compile_env(:minga, :storage_default_synchronous, :full)
  @write_size 65_536
  @refusals %{
    "write_target_changed" => :write_target_changed,
    "unsupported_acl" => :unsupported_acl,
    "unsafe_staging" => :unsafe_staging,
    "eexist" => :eexist,
    "eacces" => :eacces,
    "eperm" => :eperm,
    "enoent" => :enoent,
    "enospc" => :enospc,
    "io" => :io
  }

  @typep cleanup :: :ok | {:error, :io}
  @typep result :: {:ok, cleanup()} | {:error, term()}
  @typep reply :: binary() | {:error, atom()} | :closed
  @typep observer :: {pid(), reference()} | nil
  @typep unconfirmed_kind :: :helper_terminated | :worker_lost
  @typep terminal_status ::
           :committed
           | :aborted
           | {:refused, term()}
           | {:unconfirmed, unconfirmed_kind()}

  @doc "Stages an authorized target and installs it only if the caller approves the prepared write."
  @spec write(
          String.t(),
          String.t(),
          binary(),
          Persistence.write_policy(),
          keyword(),
          (-> {:ok, evidence} | {:error, term()})
        ) :: {:ok, evidence, cleanup()} | {:error, term()}
        when evidence: term()
  def write(target, staging_name, content, policy, opts, check) do
    owner = self()
    args = [mode(policy), durability(opts), target, staging_name]
    commit = Keyword.get(opts, :file_commit)
    observer = Keyword.get(opts, :commit_observer)
    {worker, monitor} = spawn_monitor(fn -> run(owner, args, commit, observer) end)
    notify_observer(observer, {:native_save_participant, worker})

    receive do
      {^worker, {:opened, port}} ->
        # Only the worker is linked to the Port. The caller feeds it directly so
        # the worker can still close it if the caller dies under backpressure.
        if send_content(port, content) == :ok, do: send_packet(port, <<2>>)
        await_prepared(worker, monitor, check)

      {^worker, {:done, outcome}} ->
        complete(monitor, outcome)

      {:DOWN, ^monitor, :process, ^worker, _reason} ->
        {:error, :io}
    end
  end

  @spec await_prepared(pid(), reference(), (-> {:ok, evidence} | {:error, term()})) ::
          {:ok, evidence, cleanup()} | {:error, term()}
        when evidence: term()
  defp await_prepared(worker, monitor, check) do
    receive do
      {^worker, :prepared} ->
        decide(worker, monitor, authorize(worker, monitor, check))

      {^worker, {:done, outcome}} ->
        complete(monitor, outcome)

      {:DOWN, ^monitor, :process, ^worker, _reason} ->
        {:error, :io}
    end
  end

  @spec authorize(pid(), reference(), (-> decision)) :: decision when decision: term()
  defp authorize(worker, monitor, check) do
    check.()
  catch
    kind, reason ->
      send(worker, {self(), :abort})
      _outcome = await(worker, monitor, :io)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @spec decide(pid(), reference(), {:ok, evidence} | {:error, term()}) ::
          {:ok, evidence, cleanup()} | {:error, term()}
        when evidence: term()
  defp decide(worker, monitor, {:ok, evidence}) do
    send(worker, {self(), :commit})

    with {:ok, cleanup} <- await(worker, monitor, :write_outcome_unconfirmed),
         do: {:ok, evidence, cleanup}
  end

  defp decide(worker, monitor, {:error, _reason} = refusal) do
    send(worker, {self(), :abort})
    _ = await(worker, monitor, :io)
    refusal
  end

  @spec await(pid(), reference(), atom()) :: result()
  defp await(worker, monitor, unknown) do
    receive do
      {^worker, {:done, outcome}} -> complete(monitor, outcome)
      {:DOWN, ^monitor, :process, ^worker, _reason} -> {:error, unknown}
    end
  end

  @spec complete(reference(), result()) :: result()
  defp complete(monitor, outcome) do
    Process.demonitor(monitor, [:flush])
    outcome
  end

  @spec run(pid(), [String.t()], CancellationGate.write_participant() | nil, observer()) ::
          {pid(), {:done, result()}}
  defp run(owner, args, commit, observer) do
    # A broken stdin pipe can terminate the Port abnormally. Trap that link here,
    # not in the buffer that owns cancellation, authorization and backing state.
    Process.flag(:trap_exit, true)
    owner_ref = Process.monitor(owner)

    {outcome, terminal} =
      case open(args) do
        {:ok, port} ->
          try do
            run_opened(port, owner, owner_ref, commit)
          after
            close(port)
          end

        {:error, reason} = error ->
          {error, {:refused, reason}}
      end

    notify_observer(observer, {:native_save_outcome, terminal})
    send(owner, {self(), {:done, outcome}})
  end

  @spec run_opened(port(), pid(), reference(), CancellationGate.write_participant() | nil) ::
          {result(), terminal_status()}
  defp run_opened(port, owner, owner_ref, commit) do
    case expect(reply(port, owner_ref), "O") do
      :ok ->
        send(owner, {self(), {:opened, port}})
        await_prepared_phase(port, owner, owner_ref, commit)

      {:error, reason} = error ->
        {error, {:refused, reason}}
    end
  end

  @spec await_prepared_phase(
          port(),
          pid(),
          reference(),
          CancellationGate.write_participant() | nil
        ) ::
          {result(), terminal_status()}
  defp await_prepared_phase(port, owner, owner_ref, commit) do
    case expect(reply(port, owner_ref), "P") do
      :ok -> prepared(port, owner, owner_ref, commit)
      {:error, reason} = error -> {error, {:refused, reason}}
    end
  end

  @spec notify_observer(observer(), term()) :: :ok
  defp notify_observer(nil, _event), do: :ok

  defp notify_observer({pid, token}, {:native_save_participant, worker}) do
    send(pid, {:native_save_participant, token, worker})
    :ok
  end

  defp notify_observer({pid, token}, {:native_save_outcome, status}) do
    send(pid, {:native_save_outcome, token, status})
    :ok
  end

  @spec open([String.t()]) :: {:ok, port()} | {:error, {:atomic_save_unavailable, term()}}
  defp open(args) do
    executable = Path.join(:code.priv_dir(:minga), "minga-atomic-save")

    {:ok,
     Port.open({:spawn_executable, executable}, [
       :binary,
       :eof,
       :exit_status,
       packet: 4,
       args: args
     ])}
  rescue
    error in ErlangError -> {:error, {:atomic_save_unavailable, error.original}}
    ArgumentError -> {:error, {:atomic_save_unavailable, :badarg}}
  end

  @spec mode(Persistence.write_policy()) :: String.t()
  defp mode(:replace), do: "replace"
  defp mode(:exclusive_create), do: "create"

  @spec durability(keyword()) :: String.t()
  defp durability(opts) do
    case Keyword.get(opts, :synchronous, @default_synchronous) do
      :full -> "full"
      :off -> "none"
    end
  end

  @spec send_content(port(), binary()) :: :ok | :closed
  defp send_content(port, <<chunk::binary-size(@write_size), rest::binary>>) do
    with :ok <- send_packet(port, [1, chunk]), do: send_content(port, rest)
  end

  defp send_content(_port, <<>>), do: :ok
  defp send_content(port, bytes), do: send_packet(port, [1, bytes])

  @spec prepared(port(), pid(), reference(), CancellationGate.write_participant() | nil) ::
          {result(), terminal_status()}
  defp prepared(port, owner, owner_ref, commit) do
    :ok = CancellationGate.join_file_commit(commit)

    try do
      send(owner, {self(), :prepared})
      await_decision(port, owner, owner_ref)
    after
      CancellationGate.end_file_commit(commit)
    end
  end

  @spec await_decision(port(), pid(), reference()) :: {result(), terminal_status()}
  defp await_decision(port, owner, owner_ref) do
    receive do
      {^owner, :commit} ->
        commit_with_status(port, owner_ref)

      {^owner, :abort} ->
        {abort(port, owner_ref), :aborted}

      {^port, {:data, packet}} ->
        err = precommit_failure(decode(packet))
        {err, {:refused, elem(err, 1)}}

      {^port, :eof} ->
        {{:error, :io}, {:refused, :io}}

      {:EXIT, ^port, _reason} ->
        {{:error, :io}, {:refused, :io}}

      {:DOWN, ^owner_ref, :process, ^owner, _reason} ->
        {abort(port, owner_ref), :aborted}
    end
  end

  @spec abort(port(), reference()) :: result()
  defp abort(port, owner_ref) do
    send_packet(port, <<4>>)
    with :ok <- expect(reply(port, owner_ref), "A"), do: {:ok, :ok}
  end

  @spec commit_with_status(port(), reference()) :: {result(), terminal_status()}
  defp commit_with_status(port, owner_ref) do
    case send_packet(port, <<3>>) do
      :ok ->
        commit_reply(port, owner_ref)

      :closed ->
        {{:error, :write_outcome_unconfirmed}, {:unconfirmed, :helper_terminated}}
    end
  end

  # After authorizing the helper, the buffer's death no longer cancels the rename.
  # Even stdout EOF without a receipt is not enough: retain the claim until exit.
  @spec commit_reply(port(), reference()) :: {result(), terminal_status()}
  defp commit_reply(port, owner_ref) do
    receive do
      {^port, {:data, packet}} ->
        commit_receipt(decode(packet), port, owner_ref)

      {^port, :eof} ->
        commit_reply(port, owner_ref)

      {^port, {:exit_status, _status}} ->
        {{:error, :write_outcome_unconfirmed}, {:unconfirmed, :helper_terminated}}

      {:EXIT, ^port, _reason} ->
        {{:error, :write_outcome_unconfirmed}, {:unconfirmed, :helper_terminated}}

      {:DOWN, ^owner_ref, :process, _owner, _reason} ->
        commit_reply(port, owner_ref)
    end
  end

  @spec commit_receipt(reply(), port(), reference()) :: {result(), terminal_status()}
  defp commit_receipt("I", _port, _owner_ref), do: {{:ok, :ok}, :committed}
  defp commit_receipt("W", _port, _owner_ref), do: {{:ok, {:error, :io}}, :committed}

  defp commit_receipt("U", port, _owner_ref) do
    kind = await_helper_exit(port)
    {{:error, :write_outcome_unconfirmed}, {:unconfirmed, kind}}
  end

  defp commit_receipt({:error, reason} = error, _port, _owner_ref),
    do: {error, {:refused, reason}}

  defp commit_receipt(_unknown, port, owner_ref), do: commit_reply(port, owner_ref)

  @spec await_helper_exit(port()) :: unconfirmed_kind()
  defp await_helper_exit(port) do
    receive do
      {^port, {:exit_status, _status}} -> :helper_terminated
      {:EXIT, ^port, _reason} -> :helper_terminated
    after
      1_000 -> :worker_lost
    end
  end

  @spec expect(reply(), binary()) :: :ok | {:error, atom()}
  defp expect(packet, packet), do: :ok
  defp expect(other, _expected), do: precommit_failure(other)

  @spec precommit_failure(reply()) :: {:error, atom()}
  defp precommit_failure({:error, _reason} = error), do: error
  defp precommit_failure(_other), do: {:error, :io}

  @spec reply(port(), reference()) :: reply()
  defp reply(port, owner_ref) do
    receive do
      {^port, {:data, packet}} -> decode(packet)
      {^port, :eof} -> :closed
      {^port, {:exit_status, _status}} -> :closed
      {:EXIT, ^port, _reason} -> :closed
      {:DOWN, ^owner_ref, :process, _owner, _reason} -> :closed
    end
  end

  @spec decode(binary()) :: reply()
  defp decode(<<"E", reason::binary>> = packet) do
    case @refusals do
      %{^reason => refusal} -> {:error, refusal}
      _unknown -> packet
    end
  end

  defp decode(packet), do: packet

  @spec send_packet(port(), iodata()) :: :ok | :closed
  defp send_packet(port, bytes) do
    Port.command(port, bytes)
    :ok
  rescue
    ArgumentError -> :closed
  end

  @spec close(port()) :: :ok
  defp close(port) do
    # This worker exits after reporting the outcome, so its Port messages do not need draining.
    Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end
end
