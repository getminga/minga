defmodule Minga.Buffer.Persistence.NativeAtomicSave do
  @moduledoc false

  alias Minga.Buffer.Persistence

  @default_synchronous Application.compile_env(:minga, :storage_default_synchronous, :full)
  @write_size 65_536
  @refusals %{
    "write_target_changed" => :write_target_changed,
    "unsupported_acl" => :unsupported_acl,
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
    {worker, monitor} = spawn_monitor(fn -> run(owner, args) end)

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

  @spec run(pid(), [String.t()]) :: {pid(), {:done, result()}}
  defp run(owner, args) do
    # A broken stdin pipe can terminate the Port abnormally. Trap that link here,
    # not in the buffer that owns cancellation, authorization and backing state.
    Process.flag(:trap_exit, true)
    owner_ref = Process.monitor(owner)

    outcome =
      with {:ok, port} <- open(args) do
        try do
          with :ok <- expect(reply(port, owner_ref), "O") do
            send(owner, {self(), {:opened, port}})

            with :ok <- expect(reply(port, owner_ref), "P"),
                 do: prepared(port, owner, owner_ref)
          end
        after
          close(port)
        end
      end

    send(owner, {self(), {:done, outcome}})
  end

  @spec open([String.t()]) :: {:ok, port()} | {:error, {:atomic_save_unavailable, term()}}
  defp open(args) do
    executable = Path.join(:code.priv_dir(:minga), "minga-atomic-save")
    {:ok, Port.open({:spawn_executable, executable}, [:binary, :eof, packet: 4, args: args])}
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

  @spec prepared(port(), pid(), reference()) :: result()
  defp prepared(port, owner, owner_ref) do
    send(owner, {self(), :prepared})

    receive do
      {^owner, :commit} ->
        commit(port, owner_ref)

      {^owner, :abort} ->
        abort(port, owner_ref)

      {^port, {:data, packet}} ->
        precommit_failure(decode(packet))

      {^port, :eof} ->
        {:error, :io}

      {:EXIT, ^port, _reason} ->
        {:error, :io}

      {:DOWN, ^owner_ref, :process, ^owner, _reason} ->
        abort(port, owner_ref)
    end
  end

  @spec abort(port(), reference()) :: result()
  defp abort(port, owner_ref) do
    send_packet(port, <<4>>)
    with :ok <- expect(reply(port, owner_ref), "A"), do: {:ok, :ok}
  end

  @spec commit(port(), reference()) :: result()
  defp commit(port, owner_ref) do
    sent = send_packet(port, <<3>>)

    case reply(port, owner_ref) do
      "I" -> {:ok, :ok}
      "W" -> {:ok, {:error, :io}}
      {:error, _reason} = error -> error
      _missing when sent == :closed -> {:error, :io}
      _missing -> {:error, :write_outcome_unconfirmed}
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
      {^port, _message} -> drain(port)
      {:EXIT, ^port, _reason} -> drain(port)
    after
      0 -> :ok
    end
  end
end
