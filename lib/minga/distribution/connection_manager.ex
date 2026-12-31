defmodule Minga.Distribution.ConnectionManager do
  @moduledoc """
  Owns Erlang distribution connections to configured remote Minga servers.

  The manager starts empty. Explicit inventory reads publish non-secret offers.
  Only a current offer can start or retire a peer lease.
  """

  use GenServer

  alias Minga.Distribution.AttachmentGrant
  alias Minga.Distribution.Config
  alias Minga.Distribution.Events.NodeConnectedEvent
  alias Minga.Distribution.Events.NodeDisconnectedEvent
  alias Minga.Distribution.Events.NodeUpgradeRequiredEvent
  alias Minga.Distribution.Peer
  alias Minga.Distribution.WorkerCapabilities

  @type public_connection_status :: :connected | :disconnected | :upgrade_required
  @type connected_node :: {String.t(), node(), public_connection_status()}
  @type version_check_result :: :ok | {:upgrade_required, term()} | {:error, term()}
  @type capabilities_result :: {:ok, WorkerCapabilities.t() | nil} | {:error, term()}
  @type connect_result ::
          boolean()
          | {:connected, WorkerCapabilities.t() | nil}
          | :ignored
          | {:upgrade_required, term()}
          | {:error, term()}
  @type connect_fun :: (node() -> boolean() | :ignored)
  @type disconnect_fun :: (node() -> boolean() | :ignored)
  @type version_check_fun :: (node() -> version_check_result())
  @type capabilities_fun :: (node() -> capabilities_result())
  @type monitor_fun :: (node(), boolean() -> term())
  @type set_cookie_fun :: (node(), atom() -> term())
  @type available_worker :: %{
          server_name: String.t(),
          node: node(),
          capabilities: WorkerCapabilities.t() | nil,
          matched_repo_path: String.t() | nil
        }
  @type worker_summary :: %{
          server_name: String.t(),
          node: node(),
          status: public_connection_status(),
          capabilities: WorkerCapabilities.t() | nil
        }
  @type destination :: %{
          name: String.t(),
          node: node(),
          owner: pid(),
          revision: reference(),
          attempt: reference(),
          retrying?: boolean(),
          status:
            :connected | :disconnected | :connecting | :upgrade_required | :failed | :reconnecting,
          error: term()
        }
  @type server_state :: %{
          node: node(),
          cookie: atom(),
          revision: reference(),
          attempt: reference(),
          status: atom(),
          error: term(),
          lease: pid() | nil,
          timer: reference() | nil,
          retry_timer: reference() | nil,
          retry_count: non_neg_integer(),
          capabilities: WorkerCapabilities.t() | nil,
          previous_attempt: reference() | nil,
          confirmed?: boolean(),
          pending: MapSet.t({pid(), pos_integer()}),
          waiting: [{pid(), term()}]
        }
  @type state :: %{
          servers: %{String.t() => server_state()},
          node_to_server: %{node() => String.t()},
          events_registry: Minga.Events.registry(),
          ops: Peer.operations(),
          source: Config.source(),
          timeout: pos_integer(),
          startup: Task.t() | nil,
          starters: [GenServer.from()],
          lookup: Task.t() | nil,
          readers: [{pid(), term()}],
          timer: reference() | nil,
          observers: %{pid() => reference()}
        }

  @spec lookup(term(), GenServer.server()) :: :ok
  def lookup(tag, manager \\ __MODULE__), do: request(manager, {:lookup, {self(), tag}})

  @spec connect(destination(), term(), GenServer.server()) :: :ok
  def connect(row, tag, manager \\ __MODULE__),
    do: request(manager, {:connect, {self(), tag}, row})

  @spec disconnect(destination(), GenServer.server()) :: :ok
  def disconnect(row, manager \\ __MODULE__), do: GenServer.cast(manager, {:disconnect, row})

  @doc "Withdraws a displayed host offer only while its exact grant and withdrawal scope survive."
  @spec withdraw_destination(destination(), GenServer.server()) :: :ok
  def withdraw_destination(row, manager),
    do: GenServer.cast(manager, {:withdraw_destination, row})

  @doc "An initial dial is exact. Online offers and confirmed automatic retries share their grant scope."
  @spec withdrawal_scope(destination()) :: :online_grant | {atom(), reference()}
  def withdrawal_scope(%{status: :connected}), do: :online_grant
  def withdrawal_scope(%{retrying?: true}), do: :online_grant

  def withdrawal_scope(%{status: status, attempt: attempt}), do: {status, attempt}

  defp request(manager, action) do
    client = elem(action, 1)

    cond do
      Minga.SafeMode.active?() -> reply(client, {:error, :safe_mode})
      is_nil(GenServer.whereis(manager)) -> reply(client, {:error, :unavailable})
      true -> GenServer.cast(manager, action)
    end
  end

  defp reply({pid, tag}, result) do
    send(pid, {:remote_hosts, tag, result})
    :ok
  end

  @doc "An automatic retry changes the dial but preserves this consent. A new Connect never does."
  @spec same_consent?(destination() | nil, destination()) :: boolean()
  def same_consent?(%{owner: owner, name: name, node: peer, revision: revision}, %{
        owner: owner,
        name: name,
        node: peer,
        revision: revision
      }),
      do: true

  def same_consent?(_, _), do: false

  @spec current?(destination()) :: boolean()
  def current?(row) do
    not Minga.SafeMode.active?() and GenServer.call(row.owner, {:authorized, row})
  catch
    :exit, _ -> false
  end

  @doc "Current non-secret endpoint offers. A provisional lease belongs only to its pending attachment."
  @spec destinations(GenServer.server()) :: [destination()]
  def destinations(manager \\ __MODULE__) do
    if Minga.SafeMode.active?(), do: [], else: GenServer.call(manager, :destinations)
  catch
    :exit, _ -> []
  end

  @spec connected(String.t() | node(), GenServer.server()) :: destination() | nil
  def connected(target, manager \\ __MODULE__) do
    Enum.find(destinations(manager), fn row ->
      row.status == :connected and target in [row.name, row.node]
    end)
  end

  @spec resolve(String.t(), GenServer.server()) ::
          {:ok, destination()} | {:error, :not_found | :upgrade_required | :disconnected}
  def resolve(name, manager) do
    case Enum.find(destinations(manager), &(&1.name == name)) do
      %{status: :connected} = row -> {:ok, row}
      %{status: :upgrade_required} -> {:error, :upgrade_required}
      nil -> {:error, :not_found}
      _ -> {:error, :disconnected}
    end
  end

  @doc "Checks the captured entry against the registry on an isolated worker, never an Editor or Buffer owner."
  @spec revalidate(destination()) :: boolean()
  def revalidate(row) do
    with false <- Minga.SafeMode.active?(),
         {:ok, source, check} <- GenServer.call(row.owner, {:operation_check, row}) do
      Config.with_registry_lock(source, fn _ -> check.() == :ok and offered?(row) end) == true
    else
      _ -> false
    end
  catch
    :exit, _ -> false
  end

  @doc "Pins an operation result to one recipient and request until it is accepted, dropped or expires."
  @spec reserve_result(destination(), pid(), reference()) ::
          {:ok, AttachmentGrant.t()} | {:error, term()}
  def reserve_result(row, recipient, ref), do: reserve_result(row, recipient, ref, :attempt)

  @spec reserve_result(destination(), pid(), reference(), :attempt | :upgrade) ::
          {:ok, AttachmentGrant.t()} | {:error, term()}
  def reserve_result(row, recipient, ref, scope) do
    with false <- Minga.SafeMode.active?(),
         {:ok, source, check} <- GenServer.call(row.owner, {:operation_check, row, scope}) do
      AttachmentGrant.acquire(source, check, {row, {recipient, ref}}, recipient)
    else
      _ -> {:error, :destination_changed}
    end
  catch
    :exit, _ -> {:error, :destination_changed}
  end

  @doc "The authorized daemon may be down for the requested upgrade. Automatic retries keep consent; a new Connect never does."
  @spec upgrade_consent(destination()) :: :ok | {:error, :not_authorized}
  def upgrade_consent(row) do
    if not Minga.SafeMode.active?() and GenServer.call(row.owner, {:upgrade_consent, row}),
      do: :ok,
      else: {:error, :not_authorized}
  catch
    :exit, _ -> {:error, :not_authorized}
  end

  @doc "Validates an inventory offer, including a disconnected SSH destination, without resolving its alias again."
  @spec offered?(destination()) :: boolean()
  def offered?(row), do: row in destinations(row.owner)

  @doc "Rechecks the exact private registry entry on a worker before an endpoint-sensitive operation."
  @spec verify(destination(), Config.server_entry()) :: :ok | {:error, :destination_changed}
  def verify(row, entry) do
    if not Minga.SafeMode.active?() and GenServer.call(row.owner, {:verify, row, entry}),
      do: :ok,
      else: {:error, :destination_changed}
  catch
    :exit, _ -> {:error, :destination_changed}
  end

  @spec cancel(term(), GenServer.server()) :: :ok
  def cancel(tag, manager), do: GenServer.cast(manager, {:cancel, {self(), tag}})

  @doc "Checks a provisional attachment against its exact pending editor offer on a worker."
  @spec authorize_attachment(destination(), {pid(), pos_integer()}) ::
          :ok | {:error, :destination_changed}
  def authorize_attachment(row, client) do
    message = {:registry_check, row, client}

    with false <- Minga.SafeMode.active?(),
         {:ok, source, check} <- GenServer.call(row.owner, message),
         :ok <- Config.with_registry_lock(source, fn _ -> check.() end),
         {:ok, _, _} <- GenServer.call(row.owner, message) do
      :ok
    else
      _ -> {:error, :destination_changed}
    end
  catch
    :exit, _ -> {:error, :destination_changed}
  end

  @doc "Reserves a single handoff under the registry fence, off both owner mailboxes."
  @spec reserve(destination(), {pid(), pos_integer()}, pid()) ::
          {:ok, AttachmentGrant.t()} | {:error, term()}
  def reserve(row, client, driver) do
    with false <- Minga.SafeMode.active?(),
         {:ok, source, check} <- GenServer.call(row.owner, {:registry_check, row, client}) do
      AttachmentGrant.acquire(source, check, {row, client}, driver)
    else
      _ -> {:error, :destination_changed}
    end
  catch
    :exit, _ -> {:error, :destination_changed}
  end

  @doc "Consumes the exact staged offer, never a queued observation about the registry."
  @spec accept(destination(), pos_integer(), AttachmentGrant.t()) :: boolean()
  def accept(row, offer, grant) do
    not Minga.SafeMode.active?() and GenServer.call(row.owner, {:accept, row, offer, grant})
  catch
    :exit, _ -> false
  end

  @doc "Checks a private entry and the live, accepted lease in the calling remote worker."
  @spec grant(Config.server_entry(), GenServer.server()) ::
          {:ok, destination()} | {:error, :not_authorized}
  def grant(entry, manager \\ __MODULE__) do
    with false <- Minga.SafeMode.active?(),
         {:ok, row, source, load} <- GenServer.call(manager, {:grant, entry}),
         :ok <- Config.with_registry_lock(source, fn _ -> verify_grant(row, load, entry) end) do
      {:ok, row}
    else
      _ -> {:error, :not_authorized}
    end
  catch
    :exit, _ -> {:error, :not_authorized}
  end

  defp verify_grant(row, load, entry) do
    if check_entry(load, entry) == :ok and current?(row), do: :ok, else: {:error, :not_authorized}
  end

  @doc "Starts the connection manager."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case Keyword.fetch(opts, :name) do
      {:ok, nil} -> GenServer.start_link(__MODULE__, opts, [])
      {:ok, name} -> GenServer.start_link(__MODULE__, opts, name: name)
      :error -> GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    end
  end

  @doc "Returns every configured remote node with its public connection status. In-progress reconnect attempts are reported as disconnected."
  @spec connected_nodes() :: [connected_node()]
  def connected_nodes do
    call_or_default(:connected_nodes, [])
  end

  @doc "Returns the connected node for a configured server name."
  @spec node_for_server(String.t()) ::
          {:ok, node()} | {:error, :not_found | :disconnected | :upgrade_required}
  def node_for_server(server_name) when is_binary(server_name) do
    call_or_default({:node_for_server, server_name}, {:error, :not_found})
  end

  @doc "Returns the configured server name for a node."
  @spec server_name_for_node(node()) :: {:ok, String.t()} | {:error, :not_found}
  def server_name_for_node(node) when is_atom(node) do
    call_or_default({:server_name_for_node, node}, {:error, :not_found})
  end

  @doc "Returns true when `server_name` is currently connected."
  @spec connected?(String.t()) :: boolean()
  def connected?(server_name) when is_binary(server_name) do
    call_or_default({:connected?, server_name}, false)
  end

  @doc "Returns cached worker capabilities for `server_name`, or an error if unknown/offline."
  @spec worker_capabilities(String.t()) ::
          {:ok, WorkerCapabilities.t() | nil}
          | {:error, :not_found | :disconnected | :upgrade_required}
  def worker_capabilities(server_name) when is_binary(server_name) do
    call_or_default({:worker_capabilities, server_name}, {:error, :not_found})
  end

  @doc "Returns cached worker capabilities for `server_name` from an explicit manager."
  @spec worker_capabilities(GenServer.server(), String.t()) ::
          {:ok, WorkerCapabilities.t() | nil}
          | {:error, :not_found | :disconnected | :upgrade_required}
  def worker_capabilities(manager, server_name) when is_binary(server_name) do
    GenServer.call(manager, {:worker_capabilities, server_name})
  end

  @doc """
  Returns connected, non-draining workers matching `opts`.

  Supported options:
  - `:platform` - `:any` (default), `:linux`, `:macos`, or an OS atom
  - `:toolchains` - list of required toolchain atoms
  - `:repo` - local repository root path or `WorkerCapabilities.repo_info()`
  - `:server_name` - optional configured server name filter
  - `:include_unknown?` - include connected servers without cached capabilities (default `false`)
  """
  @spec available_workers(keyword()) :: [available_worker()]
  def available_workers(opts \\ []) when is_list(opts) do
    call_or_default({:available_workers, opts}, [])
  end

  @doc "Returns connected, non-draining workers matching `opts` from an explicit manager."
  @spec available_workers(GenServer.server(), keyword()) :: [available_worker()]
  def available_workers(manager, opts) when is_list(opts) do
    GenServer.call(manager, {:available_workers, opts})
  end

  @doc "Returns configured servers with their connection status and cached capabilities."
  @spec all_worker_capabilities() :: [worker_summary()]
  def all_worker_capabilities do
    call_or_default(:all_worker_capabilities, [])
  end

  @doc "Returns configured servers with their connection status and cached capabilities from an explicit manager."
  @spec all_worker_capabilities(GenServer.server()) :: [worker_summary()]
  def all_worker_capabilities(manager) do
    GenServer.call(manager, :all_worker_capabilities)
  end

  @doc "Marks a server or node as draining so it is immediately excluded from `available_workers/1`."
  @spec mark_draining(String.t() | node()) :: :ok
  def mark_draining(target) when is_binary(target) or is_atom(target) do
    cast_if_running(__MODULE__, {:mark_draining, target})
  end

  @doc "Marks a server or node as draining on an explicit manager."
  @spec mark_draining(GenServer.server(), String.t() | node()) :: :ok
  def mark_draining(manager, target) when is_binary(target) or is_atom(target) do
    GenServer.cast(manager, {:mark_draining, target})
  end

  @doc "Fetches worker capabilities from a connected BEAM node, returning `nil` if the endpoint is absent."
  @spec fetch_worker_capabilities(node()) :: capabilities_result()
  def fetch_worker_capabilities(node) when is_atom(node) do
    case :erpc.call(node, MingaAgent.RemoteAPI, :worker_capabilities, [], 5_000) do
      %{os: _os} = caps -> {:ok, caps}
      other -> {:error, {:invalid_worker_capabilities, other}}
    end
  rescue
    UndefinedFunctionError ->
      {:ok, nil}

    error in ErlangError ->
      case error.original do
        {:exception, :undef, _stack} -> {:ok, nil}
        {:erpc, reason} -> {:error, {:erpc, reason}}
        other -> {:error, other}
      end

    error ->
      {:error, error}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @doc "Returns the retry timer reference for a server, or nil if no retry is scheduled."
  @spec retry_timer(GenServer.server(), String.t()) :: reference() | nil
  def retry_timer(server, server_name) when is_binary(server_name) do
    GenServer.call(server, {:retry_timer, server_name})
  end

  @doc "Returns the retry delay for `retry_count`, starting at 1s and doubling until the 30s cap. Clamps once the doubled value would exceed 30s."
  @spec backoff_ms(non_neg_integer()) :: pos_integer()
  def backoff_ms(retry_count) when is_integer(retry_count) and retry_count >= 5, do: 30_000

  def backoff_ms(retry_count) when is_integer(retry_count) and retry_count >= 0 do
    1_000 * Integer.pow(2, retry_count)
  end

  @doc "Checks whether a remote node exports a compatible `MingaAgent.RemoteAPI.remote_api_version/0`."
  @spec check_remote_api_version(node()) :: version_check_result()
  def check_remote_api_version(node) when is_atom(node) do
    expected = MingaAgent.RemoteAPI.remote_api_version()

    case :erpc.call(node, MingaAgent.RemoteAPI, :remote_api_version, [], 5_000) do
      ^expected ->
        :ok

      actual when is_integer(actual) ->
        {:upgrade_required, {:version_mismatch, actual, expected}}

      other ->
        {:upgrade_required, {:invalid_remote_api_version, other}}
    end
  rescue
    UndefinedFunctionError ->
      {:upgrade_required, :missing_remote_api_version}

    error in ErlangError ->
      case error.original do
        {:exception, :undef, _stack} -> {:upgrade_required, :missing_remote_api_version}
        {:erpc, reason} -> {:error, {:erpc, reason}}
        other -> {:error, other}
      end

    error ->
      {:error, error}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @impl GenServer
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    Process.flag(:sensitive, true)
    injected = Keyword.has_key?(opts, :connect_fun)
    entries = Keyword.get(opts, :servers, [])

    {source, load} =
      cond do
        Keyword.has_key?(opts, :servers) -> {:memory, fn -> {:ok, entries} end}
        path = opts[:config_path] -> {path, fn -> Config.load(path) end}
        Keyword.has_key?(opts, :load_fun) -> {:memory, opts[:load_fun]}
        true -> {:default, &Config.load/0}
      end

    ops = %{
      load: Keyword.get(opts, :load_fun, load),
      start:
        Keyword.get(opts, :start_fun, if(injected, do: fn -> :ok end, else: &Peer.start_client/0)),
      connect: Keyword.get(opts, :connect_fun, &Node.connect/1),
      disconnect:
        Keyword.get(
          opts,
          :disconnect_fun,
          if(injected, do: fn _ -> true end, else: &Node.disconnect/1)
        ),
      version:
        Keyword.get(
          opts,
          :version_check_fun,
          if(injected, do: fn _ -> :ok end, else: &check_remote_api_version/1)
        ),
      capabilities:
        Keyword.get(
          opts,
          :capabilities_fun,
          if(injected, do: fn _ -> {:ok, nil} end, else: &fetch_worker_capabilities/1)
        ),
      set_cookie: Keyword.get(opts, :set_cookie_fun, &Node.set_cookie/2)
    }

    state = %{
      servers: %{},
      node_to_server: %{},
      ops: ops,
      source: source,
      events_registry: Keyword.get(opts, :events_registry, Minga.Events.default_registry()),
      timeout: Keyword.get(opts, :timeout, 15_000),
      startup: nil,
      starters: [],
      lookup: nil,
      readers: [],
      timer: nil,
      observers: %{}
    }

    {:ok, reconcile(state, entries)}
  end

  @impl GenServer
  def handle_call({:current, name, attempt}, _from, state) do
    {:reply, match?(%{attempt: ^attempt, status: :connecting}, state.servers[name]), state}
  end

  def handle_call({:start, name, attempt}, from, state) do
    if match?(%{attempt: ^attempt, status: :connecting}, state.servers[name]) do
      {:noreply, begin_start(%{state | starters: [from | state.starters]})}
    else
      {:reply, {:error, :cancelled}, state}
    end
  end

  def handle_call({:authorized, row}, _from, state),
    do: {:reply, live?(state.servers[row.name], row), state}

  def handle_call({:upgrade_consent, row}, _from, state) do
    host = state.servers[row.name]

    valid = host != nil and authorized_scope?(:upgrade, row, host)

    {:reply, valid, state}
  end

  def handle_call({:grant, entry}, _from, state) do
    host = state.servers[entry.name]

    if same?(host, entry) and host.confirmed? and host.status == :connected and
         Process.alive?(host.lease) do
      {:reply, {:ok, destination(entry.name, host), state.source, state.ops.load}, state}
    else
      {:reply, {:error, :not_authorized}, state}
    end
  end

  def handle_call({:registry_check, row, client}, _from, state) do
    host = state.servers[row.name]

    if live?(host, row) and MapSet.member?(host.pending, client) do
      load = sensitive(state.ops.load)
      entry = %{name: row.name, node: host.node, cookie: host.cookie}

      {:reply, {:ok, state.source, fn -> check_entry(load, entry) end}, state}
    else
      {:reply, :stale, state}
    end
  end

  def handle_call({:accept, row, offer, grant}, {editor, _}, state) do
    host = state.servers[row.name]
    client = {editor, offer}

    if live?(host, row) and MapSet.member?(host.pending, client) and
         AttachmentGrant.consume(grant, {row, client}) do
      accepted = %{host | confirmed?: true, pending: MapSet.delete(host.pending, client)}

      unless host.confirmed? do
        Minga.Events.broadcast(
          :node_connected,
          %NodeConnectedEvent{
            server_name: row.name,
            node: row.node,
            destination: row,
            connected_at: DateTime.utc_now(),
            capabilities: host.capabilities
          },
          state.events_registry
        )
      end

      {:reply, true, put_server(state, row.name, accepted)}
    else
      {:reply, false, state}
    end
  end

  def handle_call(:destinations, _from, state) do
    rows =
      Enum.filter(inventory(state), fn row ->
        host = state.servers[row.name]
        host.status != :connected or (host.confirmed? and live?(host, row))
      end)

    {:reply, rows, state}
  end

  def handle_call({:operation_check, row}, from, state),
    do: handle_call({:operation_check, row, :attempt}, from, state)

  def handle_call({:operation_check, row, scope}, _from, state) do
    host = state.servers[row.name]

    if host && authorized_scope?(scope, row, host) do
      load = sensitive(state.ops.load)
      entry = %{name: row.name, node: host.node, cookie: host.cookie}
      {:reply, {:ok, state.source, fn -> check_entry(load, entry) end}, state}
    else
      {:reply, :stale, state}
    end
  end

  def handle_call({:verify, row, entry}, _from, state) do
    host = state.servers[row.name]

    valid =
      row.name == entry.name and same?(host, entry) and destination(row.name, host) == row and
        (host.status != :connected or (host.confirmed? and live?(host, row)))

    {:reply, valid, state}
  end

  def handle_call(:connected_nodes, _from, state) do
    nodes =
      Enum.map(state.servers, fn {server_name, server} ->
        {server_name, server.node, public_status(server)}
      end)

    {:reply, nodes, state}
  end

  def handle_call({:node_for_server, server_name}, _from, state) do
    {:reply, node_for_server_result(state, server_name), state}
  end

  def handle_call({:server_name_for_node, node}, _from, state) do
    {:reply, server_name_for_node_result(state, node), state}
  end

  def handle_call({:retry_timer, server_name}, _from, state) do
    timer =
      case Map.fetch(state.servers, server_name) do
        {:ok, server} -> server.retry_timer
        :error -> nil
      end

    {:reply, timer, state}
  end

  def handle_call({:connected?, server_name}, _from, state) do
    {:reply, connected_server?(state, server_name), state}
  end

  def handle_call({:worker_capabilities, server_name}, _from, state) do
    {:reply, worker_capabilities_result(state, server_name), state}
  end

  def handle_call({:available_workers, opts}, _from, state) do
    {:reply, find_available_workers(state, opts), state}
  end

  def handle_call(:all_worker_capabilities, _from, state) do
    summaries =
      state.servers
      |> Enum.map(fn {server_name, server} ->
        %{
          server_name: server_name,
          node: server.node,
          status: public_status(server),
          capabilities: server.capabilities
        }
      end)
      |> Enum.sort_by(& &1.server_name)

    {:reply, summaries, state}
  end

  @impl GenServer
  def handle_cast({:mark_draining, target}, state) do
    {:noreply, mark_server_draining(state, target)}
  end

  def handle_cast({:lookup, {pid, _} = client}, state) do
    if Minga.SafeMode.active?() do
      reply(client, {:error, :safe_mode})
      {:noreply, state}
    else
      observers = Map.put_new_lazy(state.observers, pid, fn -> Process.monitor(pid) end)
      {:noreply, begin_lookup(%{state | observers: observers, readers: [client | state.readers]})}
    end
  end

  def handle_cast({:connect, client, row}, state) do
    host = state.servers[row.name]

    cond do
      Minga.SafeMode.active?() ->
        reply(client, {:error, :safe_mode})
        {:noreply, state}

      row.owner != self() or
          not match?(
            %{revision: rev, node: peer} when rev == row.revision and peer == row.node,
            host
          ) ->
        reply(client, {:error, :destination_changed})
        {:noreply, state}

      host.status == :connected and host.attempt == row.attempt ->
        reply(client, {:connected, destination(row.name, host)})
        {:noreply, put_server(state, row.name, remember(client, host))}

      host.status == :connecting and row.attempt in [host.attempt, host.previous_attempt] ->
        {:noreply, put_server(state, row.name, %{host | waiting: [client | host.waiting]})}

      host.attempt != row.attempt ->
        reply(client, {:error, :cancelled})
        {:noreply, state}

      true ->
        {:noreply, start_attempt(state, row.name, %{host | waiting: [client]})}
    end
  end

  def handle_cast({:cancel, {pid, {:session, %{offer: offer}}}}, state),
    do: {:noreply, withdraw(state, pid, offer)}

  def handle_cast({:disconnect, row}, state) do
    case state.servers[row.name] do
      %{revision: revision} = host
      when row.owner == self() and revision == row.revision and
             (host.attempt == row.attempt or
                row.status in [:connected, :connecting, :reconnecting]) ->
        {:noreply, withdraw_host(state, row.name, host)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_cast({:withdraw_destination, row}, state) do
    case state.servers[row.name] do
      %{status: status} = host when status in [:connected, :connecting, :reconnecting] ->
        current = destination(row.name, host)

        if same_consent?(row, current) and withdrawal_scope(row) == withdrawal_scope(current),
          do: {:noreply, withdraw_host(state, row.name, host)},
          else: {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info({ref, result}, %{startup: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, complete_start(state, result)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{startup: %Task{ref: ref}} = state),
    do: {:noreply, complete_start(state, {:error, :distribution_failed})}

  def handle_info({ref, result}, %{lookup: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, complete_lookup(state, result)}
  end

  def handle_info({:lookup_timeout, ref}, %{lookup: %Task{ref: ref} = task} = state) do
    Process.exit(task.pid, :kill)
    {:noreply, complete_lookup(state, {:error, :timeout})}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{lookup: %Task{ref: ref}} = state),
    do: {:noreply, complete_lookup(state, {:error, :unavailable})}

  def handle_info({:DOWN, _ref, :process, pid, _}, state) do
    case Enum.find(state.servers, fn {_, host} -> Map.get(host, :lease) == pid end) do
      {name, host} ->
        {:noreply, finish(state, name, host, {:error, :unavailable})}

      nil ->
        {:noreply, withdraw(%{state | observers: Map.delete(state.observers, pid)}, pid, :all)}
    end
  end

  def handle_info({:peer_result, name, attempt, result}, state) do
    case state.servers[name] do
      %{attempt: ^attempt, status: :connecting} = host ->
        {:noreply, finish(state, name, host, result)}

      %{attempt: ^attempt, status: :connected} = host when result == :nodedown ->
        {:noreply, lost(state, name, host)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:retry, name, attempt}, state) do
    case state.servers[name] do
      %{attempt: ^attempt, status: :reconnecting} = host ->
        {:noreply, start_attempt(state, name, host)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  defp authorized_scope?(:upgrade, row, host),
    do: host.confirmed? and same_consent?(row, destination(row.name, host))

  defp authorized_scope?(:attempt, row, host),
    do:
      destination(row.name, host) == row and
        (host.status != :connected or (host.confirmed? and live?(host, row)))

  defp live?(%{status: :connected} = host, row) do
    row.owner == self() and host.attempt == row.attempt and host.revision == row.revision and
      host.node == row.node and Process.alive?(host.lease)
  end

  defp live?(_, _), do: false

  defp remember({pid, {:session, %{offer: offer}}}, host),
    do: %{host | pending: MapSet.put(host.pending, {pid, offer})}

  defp remember(_, host), do: %{host | confirmed?: true}

  defp withdraw(state, pid, offer) do
    Enum.reduce(state.servers, state, fn {name, host}, acc ->
      waiting = Enum.reject(host.waiting, &request?(&1, pid, offer))

      pending =
        MapSet.reject(host.pending, fn {owner, token} ->
          owner == pid and offer in [:all, token]
        end)

      cond do
        waiting == host.waiting and pending == host.pending ->
          acc

        waiting == [] and MapSet.size(pending) == 0 and not host.confirmed? ->
          retire(acc, name, host, :cancelled)
          publish(acc, name, new_host(host))

        true ->
          put_server(acc, name, %{host | waiting: waiting, pending: pending})
      end
    end)
  end

  defp request?({pid, {:session, %{offer: token}}}, pid, offer), do: offer in [:all, token]
  defp request?(_, _, _), do: false

  defp begin_start(%{startup: nil} = state) do
    start = state.ops.start

    task =
      Task.Supervisor.async_nolink(
        Minga.Distribution.Tasks,
        fn ->
          :global.trans({{Peer, :startup}, self()}, start, [node()])
        end,
        shutdown: :brutal_kill
      )

    %{state | startup: task}
  end

  defp begin_start(state), do: state

  defp complete_start(state, result) do
    Enum.each(state.starters, &GenServer.reply(&1, result))
    %{state | startup: nil, starters: []}
  end

  defp check_entry(load, expected) do
    case load.() do
      {:ok, entries} -> if expected in entries, do: :ok, else: {:error, :destination_changed}
      {:error, _} -> {:error, :destination_changed}
    end
  end

  defp sensitive(load) do
    fn ->
      Process.flag(:sensitive, true)
      load.()
    end
  end

  defp begin_lookup(%{lookup: nil} = state) do
    task =
      Task.Supervisor.async_nolink(Minga.Distribution.Tasks, sensitive(state.ops.load),
        shutdown: :brutal_kill
      )

    timer = Process.send_after(self(), {:lookup_timeout, task.ref}, state.timeout)
    %{state | lookup: task, timer: timer}
  end

  defp begin_lookup(state), do: state

  defp complete_lookup(state, result) do
    Process.cancel_timer(state.timer)

    {state, response} =
      case result do
        {:ok, entries} ->
          updated = reconcile(state, entries)
          {updated, {:ok, inventory(updated)}}

        {:error, _} ->
          {state, result}
      end

    Enum.each(state.readers, &reply(&1, response))
    %{state | lookup: nil, readers: [], timer: nil}
  end

  defp reconcile(state, entries) do
    by_name = Map.new(entries, &{&1.name, &1})

    Enum.each(state.servers, fn {name, host} ->
      unless same?(host, by_name[name]), do: retire(state, name, host, :destination_changed)
    end)

    servers =
      Map.new(entries, fn entry ->
        old = state.servers[entry.name]
        {entry.name, if(same?(old, entry), do: old, else: new_host(entry))}
      end)

    aliases =
      Enum.reduce(servers, %{}, fn {name, host}, acc ->
        if host.status == :connected,
          do: Map.put(acc, host.node, name),
          else: Map.put_new(acc, host.node, name)
      end)

    %{state | servers: servers, node_to_server: aliases}
  end

  defp same?(%{node: n, cookie: c}, %{node: n, cookie: c}), do: true
  defp same?(_, _), do: false

  defp new_host(entry) do
    %{
      node: entry.node,
      cookie: entry.cookie,
      revision: make_ref(),
      previous_attempt: nil,
      attempt: make_ref(),
      status: :disconnected,
      error: nil,
      lease: nil,
      timer: nil,
      retry_timer: nil,
      retry_count: 0,
      capabilities: nil,
      confirmed?: false,
      pending: MapSet.new(),
      waiting: []
    }
  end

  defp destination(name, host),
    do: %{
      name: name,
      owner: self(),
      node: host.node,
      revision: host.revision,
      attempt: host.attempt,
      retrying?: host.confirmed? and host.status in [:connecting, :reconnecting],
      status: host.status,
      error: host.error
    }

  defp inventory(state),
    do:
      state.servers
      |> Enum.map(fn {name, host} -> destination(name, host) end)
      |> Enum.sort_by(& &1.name)

  defp publish(state, name, host) do
    updated = put_server(state, name, host)
    rows = inventory(updated)
    Enum.each(state.observers, fn {pid, _} -> reply({pid, :changed}, {:ok, rows}) end)
    updated
  end

  defp start_attempt(state, name, host) do
    owner = self()
    attempt = make_ref()
    entry = %{name: name, node: host.node, cookie: host.cookie}
    ops = state.ops

    {:ok, pid} =
      Task.Supervisor.start_child(
        Minga.Distribution.Tasks,
        fn -> Peer.run(owner, attempt, entry, ops) end,
        shutdown: :brutal_kill
      )

    Process.monitor(pid)

    timer =
      Process.send_after(owner, {:peer_result, name, attempt, {:error, :timeout}}, state.timeout)

    publish(state, name, %{
      host
      | status: :connecting,
        attempt: attempt,
        previous_attempt: host.attempt,
        timer: timer,
        retry_timer: nil,
        lease: pid,
        error: nil
    })
  end

  defp finish(state, name, host, {:connected, caps}) do
    Process.cancel_timer(host.timer)

    ready = %{
      host
      | status: :connected,
        capabilities: caps,
        timer: nil,
        waiting: [],
        retry_count: 0
    }

    online = Enum.reduce(host.waiting, ready, &remember/2)

    Minga.Events.broadcast(
      :node_connected,
      %NodeConnectedEvent{
        server_name: name,
        node: host.node,
        connected_at: DateTime.utc_now(),
        destination: destination(name, online),
        resumed: if(host.confirmed?, do: destination(name, online)),
        capabilities: caps
      },
      state.events_registry
    )

    Enum.each(host.waiting, &reply(&1, {:connected, destination(name, online)}))

    publish(
      %{state | node_to_server: Map.put(state.node_to_server, host.node, name)},
      name,
      online
    )
  end

  defp finish(state, name, host, {:upgrade_required, reason}) do
    Minga.Events.broadcast(
      :node_upgrade_required,
      %NodeUpgradeRequiredEvent{server_name: name, node: host.node, reason: reason},
      state.events_registry
    )

    failed(state, name, host, :upgrade_required, :upgrade_required)
  end

  # Only transport failures on an already authorized retry are transient.
  # Changed registry entries, Safe Mode and failed compatibility checks end it.
  defp finish(state, name, %{confirmed?: true} = host, {:error, reason})
       when reason in [:unreachable, :timeout, :busy, {:erpc, :noconnection}, {:erpc, :timeout}],
       do: schedule_retry(state, name, host, reason)

  defp finish(state, name, host, {:error, reason}), do: failed(state, name, host, :failed, reason)

  defp failed(state, name, host, status, reason) do
    error =
      case reason do
        atom when is_atom(atom) -> atom
        {kind, _} when kind in [:malformed_config, :unreadable_config] -> reason
        _ -> :unreachable
      end

    retire(state, name, host, error)
    publish(state, name, %{new_host(host) | status: status, error: error})
  end

  defp lost(state, name, %{confirmed?: false} = host),
    do: failed(state, name, host, :failed, :unreachable)

  defp lost(state, name, host), do: schedule_retry(state, name, host, :nodedown)

  defp schedule_retry(state, name, host, reason) do
    # An automatic retry is a new dial, not new consent. A Disconnect
    # clicked on the last live row must still withdraw this same grant.
    retire(state, name, host, reason, host.revision)
    retry = new_host(host)
    delay = backoff_ms(host.retry_count)
    timer = Process.send_after(self(), {:retry, name, retry.attempt}, delay)

    publish(state, name, %{
      retry
      | status: :reconnecting,
        revision: host.revision,
        confirmed?: true,
        retry_timer: timer,
        retry_count: host.retry_count + 1
    })
  end

  @spec withdraw_host(state(), String.t(), server_state()) :: state()
  defp withdraw_host(state, name, host) do
    retire(state, name, host, :disconnected)
    publish(state, name, new_host(host))
  end

  defp retire(state, name, host, reason, retry_revision \\ nil) do
    if host.timer, do: Process.cancel_timer(host.timer)
    if host.retry_timer, do: Process.cancel_timer(host.retry_timer)
    if host.lease, do: send(host.lease, {:retire, host.attempt})
    Enum.each(host.waiting, &reply(&1, {:error, reason}))

    if host.status == :connected do
      Minga.Distribution.Work.retire(destination(name, host))

      Minga.Events.broadcast(
        :node_disconnected,
        %NodeDisconnectedEvent{
          server_name: name,
          node: host.node,
          reason: reason,
          retry_revision: retry_revision,
          destination: destination(name, host),
          disconnected_at: DateTime.utc_now()
        },
        state.events_registry
      )
    end

    :ok
  end

  @spec call_or_default(term(), term()) :: term()
  defp call_or_default(request, default) do
    case Process.whereis(__MODULE__) do
      nil -> default
      _pid -> GenServer.call(__MODULE__, request)
    end
  catch
    :exit, _ -> default
  end

  @spec cast_if_running(GenServer.server(), term()) :: :ok
  defp cast_if_running(server, message) when is_atom(server) do
    case Process.whereis(server) do
      nil -> :ok
      _pid -> GenServer.cast(server, message)
    end
  end

  @spec public_status(server_state()) :: public_connection_status()
  defp public_status(%{status: :connected}), do: :connected
  defp public_status(%{status: :upgrade_required}), do: :upgrade_required
  defp public_status(_server), do: :disconnected

  @spec node_for_server_result(state(), String.t()) ::
          {:ok, node()} | {:error, :not_found | :disconnected | :upgrade_required}
  defp node_for_server_result(%{servers: servers}, server_name) do
    case Map.fetch(servers, server_name) do
      {:ok, %{node: node, status: :connected}} -> {:ok, node}
      {:ok, %{status: :upgrade_required}} -> {:error, :upgrade_required}
      {:ok, _server} -> {:error, :disconnected}
      :error -> {:error, :not_found}
    end
  end

  @spec server_name_for_node_result(state(), node()) :: {:ok, String.t()} | {:error, :not_found}
  defp server_name_for_node_result(%{node_to_server: node_to_server}, node) do
    case Map.fetch(node_to_server, node) do
      {:ok, server_name} -> {:ok, server_name}
      :error -> {:error, :not_found}
    end
  end

  @spec connected_server?(state(), String.t()) :: boolean()
  defp connected_server?(%{servers: servers}, server_name) do
    case Map.fetch(servers, server_name) do
      {:ok, %{status: :connected}} -> true
      _ -> false
    end
  end

  @spec worker_capabilities_result(state(), String.t()) ::
          {:ok, WorkerCapabilities.t() | nil}
          | {:error, :not_found | :disconnected | :upgrade_required}
  defp worker_capabilities_result(%{servers: servers}, server_name) do
    case Map.fetch(servers, server_name) do
      {:ok, %{status: :connected, capabilities: caps}} -> {:ok, caps}
      {:ok, %{status: :upgrade_required}} -> {:error, :upgrade_required}
      {:ok, _server} -> {:error, :disconnected}
      :error -> {:error, :not_found}
    end
  end

  @spec find_available_workers(state(), keyword()) :: [available_worker()]
  defp find_available_workers(%{servers: servers}, opts) do
    target_server = Keyword.get(opts, :server_name)
    include_unknown? = Keyword.get(opts, :include_unknown?, false)

    req = %{
      platform: Keyword.get(opts, :platform, :any),
      toolchains: Keyword.get(opts, :toolchains, []),
      repo: Keyword.get(opts, :repo)
    }

    servers
    |> Enum.sort_by(fn {name, _server} -> name end)
    |> Enum.flat_map(fn {name, server} ->
      match_server_worker(name, server, target_server, include_unknown?, req)
    end)
  end

  @spec match_server_worker(
          String.t(),
          server_state(),
          String.t() | nil,
          boolean(),
          WorkerCapabilities.requirement()
        ) :: [available_worker()]
  defp match_server_worker(_name, %{status: status}, _target, _include_unknown?, _req)
       when status != :connected,
       do: []

  defp match_server_worker(name, _server, target, _include_unknown?, _req)
       when is_binary(target) and name != target,
       do: []

  defp match_server_worker(name, %{node: node, capabilities: nil}, _target, true, _req) do
    [%{server_name: name, node: node, capabilities: nil, matched_repo_path: nil}]
  end

  defp match_server_worker(
         name,
         %{node: node, capabilities: caps},
         _target,
         _include_unknown?,
         req
       ) do
    case WorkerCapabilities.match_requirements(caps, req) do
      {:ok, matched_repo_path} ->
        [
          %{
            server_name: name,
            node: node,
            capabilities: caps,
            matched_repo_path: matched_repo_path
          }
        ]

      :mismatch ->
        []
    end
  end

  @spec mark_server_draining(state(), String.t() | node()) :: state()
  defp mark_server_draining(state, server_name) when is_binary(server_name) do
    case Map.fetch(state.servers, server_name) do
      {:ok, %{capabilities: %{} = caps} = server} ->
        put_server(state, server_name, %{server | capabilities: %{caps | draining?: true}})

      _ ->
        state
    end
  end

  defp mark_server_draining(state, node) when is_atom(node) do
    case Map.fetch(state.node_to_server, node) do
      {:ok, server_name} -> mark_server_draining(state, server_name)
      :error -> state
    end
  end

  @spec put_server(state(), String.t(), server_state()) :: state()
  defp put_server(%{servers: servers} = state, server_name, server) do
    %{state | servers: Map.put(servers, server_name, server)}
  end
end
