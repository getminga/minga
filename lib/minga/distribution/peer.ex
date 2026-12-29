defmodule Minga.Distribution.Peer do
  @moduledoc """
  Holds one physical distribution lease, including the interval between a
  cancellation and the return of OTP's synchronous dial. The VM-local lock
  spans cleanup, so even a replacement manager cannot adopt a retiring socket.
  """

  alias Minga.Distribution.ConnectionManager

  @type operations :: %{
          start: (-> :ok | {:error, atom()}),
          load: (-> {:ok, [Minga.Distribution.Config.server_entry()]} | {:error, term()}),
          connect: ConnectionManager.connect_fun(),
          disconnect: ConnectionManager.disconnect_fun(),
          version: ConnectionManager.version_check_fun(),
          capabilities: ConnectionManager.capabilities_fun(),
          set_cookie: ConnectionManager.set_cookie_fun()
        }

  @spec start_client() :: :ok | {:error, atom()}
  def start_client do
    flags = Minga.CLI.startup_flags()
    domain = if flags.short_name, do: :shortnames, else: :longnames
    host = if flags.short_name, do: "localhost", else: "127.0.0.1"
    name = flags.node_name || "minga_gui_#{System.pid()}@#{host}"

    cond do
      Minga.SafeMode.active?() ->
        {:error, :safe_mode}

      Node.alive?() ->
        reuse(domain, flags.node_name)

      not Minga.CLI.client_cookie_ready?(flags) ->
        {:error, :cookie_not_preloaded}

      byte_size(name) > 255 or not Regex.match?(~r/\A[A-Za-z0-9_.@-]+\z/, name) ->
        {:error, :invalid_node_name}

      true ->
        # OTP reads dist_auto_connect from the kernel application on each
        # implicit connection, not from net_kernel:start/2's option map.
        :ok = :application.set_env(:kernel, :dist_auto_connect, :never)

        case :net_kernel.start(:erlang.binary_to_atom(name, :utf8), %{
               name_domain: domain,
               dist_listen: false
             }) do
          {:ok, _} -> :ok
          {:error, _} -> {:error, :distribution_failed}
        end
    end
  end

  defp reuse(domain, requested) do
    if Application.get_env(:kernel, :dist_auto_connect) == :never and
         match?(%{name_domain: ^domain}, :net_kernel.get_state()) and
         (is_nil(requested) or requested == Atom.to_string(node())) do
      :ok
    else
      {:error, :incompatible_distribution}
    end
  end

  @spec run(pid(), reference(), Minga.Distribution.Config.server_entry(), operations()) :: :ok
  def run(owner, attempt, entry, ops) do
    Process.flag(:sensitive, true)
    monitor = Process.monitor(owner)

    with :ok <- current(owner, attempt, entry, ops),
         :ok <- ask(owner, {:start, entry.name, attempt}) do
      acquire(owner, monitor, attempt, entry, ops)
    else
      error -> report(owner, attempt, entry.name, error)
    end
  end

  defp acquire(owner, monitor, attempt, %{node: peer, name: name} = entry, ops) do
    worker = self()
    # The lock holder survives brutal shutdown of the lease worker. It owns
    # the blocking OTP dial itself, so even a late success is retired before
    # another attempt can acquire this node's socket.
    {:ok, guard} = Task.start(fn -> guard_socket(worker, peer) end)
    ref = Process.monitor(guard)

    with :ok <- await_guard(guard, ref),
         :ok <- current(owner, attempt, entry, ops),
         :ok <- monitor_connections(),
         :ok <- request_dial(guard, ref, entry, ops) do
      verify(owner, monitor, attempt, entry, ops)
    else
      error -> report(owner, attempt, name, error)
    end
  end

  defp await_guard(guard, ref) do
    receive do
      {:acquired, ^guard} -> :ok
      {:DOWN, ^ref, :process, ^guard, _} -> {:error, :busy}
    end
  end

  defp request_dial(guard, ref, entry, ops) do
    send(guard, {:dial, self(), entry, ops})

    receive do
      {:dialed, ^guard, result} -> result
      {:DOWN, ^ref, :process, ^guard, _} -> {:error, :unreachable}
    end
  end

  defp guard_socket(worker, peer) do
    Process.flag(:sensitive, true)
    monitor = Process.monitor(worker)

    work = fn ->
      if unclaimed(peer) == :ok and Process.alive?(worker) do
        send(worker, {:acquired, self()})
        guard_dial(worker, monitor)
      end
    end

    :global.trans({{__MODULE__, peer}, self()}, work, [node()], 3)
  end

  defp guard_dial(worker, monitor) do
    receive do
      {:DOWN, ^monitor, :process, ^worker, _} ->
        :ok

      {:dial, ^worker, entry, ops} ->
        if Process.alive?(worker), do: own_socket(worker, monitor, entry, ops)
    end
  end

  defp own_socket(worker, monitor, entry, ops) do
    result = dial(entry, ops)
    send(worker, {:dialed, self(), result})

    if result == :ok do
      receive do
        {:DOWN, ^monitor, :process, ^worker, _} -> ops.disconnect.(entry.node)
      end
    end
  end

  defp verify(owner, monitor, attempt, %{node: peer, name: name} = entry, ops) do
    with :ok <- ops.version.(peer),
         capabilities = capabilities(ops, peer),
         :ok <- current(owner, attempt, entry, ops) do
      report(owner, attempt, name, {:connected, capabilities})

      receive do
        {:retire, ^attempt} -> :ok
        {:DOWN, ^monitor, :process, ^owner, _} -> :ok
        {:nodedown, ^peer, _} -> report(owner, attempt, name, :nodedown)
      end
    else
      error -> report(owner, attempt, name, error)
    end
  end

  defp monitor_connections do
    if Node.alive?(), do: :net_kernel.monitor_nodes(true, %{node_type: :all}), else: :ok
  end

  defp unclaimed(peer) do
    if peer == node() or peer in Node.list(:connected), do: {:error, :busy}, else: :ok
  end

  defp dial(%{node: peer, cookie: cookie}, ops) do
    ops.set_cookie.(peer, cookie)
    if ops.connect.(peer) == true, do: :ok, else: {:error, :unreachable}
  end

  defp capabilities(ops, peer) do
    case ops.capabilities.(peer) do
      {:ok, caps} -> caps
      {:error, _} -> nil
    end
  end

  # A retired owner can disappear while its synchronous dial is in OTP.
  # The lease must still unwind through its disconnect, not crash its task.
  defp ask(owner, request) do
    GenServer.call(owner, request, :infinity)
  catch
    :exit, {_, {GenServer, :call, [^owner | _]}} -> {:error, :cancelled}
  end

  defp current(owner, attempt, entry, ops) do
    with :ok <- authorized(owner, attempt, entry.name),
         {:ok, entries} <- ops.load.() do
      if entry in entries,
        do: authorized(owner, attempt, entry.name),
        else: {:error, :destination_changed}
    end
  end

  defp authorized(owner, attempt, name) do
    cond do
      Minga.SafeMode.active?() -> {:error, :safe_mode}
      ask(owner, {:current, name, attempt}) == true -> :ok
      true -> {:error, :cancelled}
    end
  end

  defp report(owner, attempt, name, result) do
    send(owner, {:peer_result, name, attempt, result})
    :ok
  end
end
