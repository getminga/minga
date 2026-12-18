defmodule MingaAgent.Subagent.LaunchCustody do
  @moduledoc """
  Holds runner-owned Session and checkout resources across a hosting manager restart.

  A failed broker's receipts are not adopted. Its resources are retired here while the
  replacement broker owns new receipts and waits for old cleanup when it drains.
  """
  use GenServer

  alias MingaAgent.SessionManager.SessionStoppedEvent
  alias MingaAgent.Subagent.OSWriter
  alias MingaAgent.Tools.Shell.Operation
  alias MingaAgent.Supervisor, as: Sessions

  @type checkout_outcome ::
          :ok | {:preserved, Minga.Git.Backend.worktree_preservation()} | {:error, term()}
  @type checkout :: %{path: String.t(), branch: String.t(), remove: (-> checkout_outcome())}
  @type admission :: {:ets.tid(), pid(), reference()}
  @typep broker :: %{
           group: GenServer.server(),
           hosted: GenServer.server(),
           monitor: reference(),
           token: reference(),
           draining?: boolean()
         }
  @typep effect :: :prepare | :start | :stop | :discard
  @typep writer_source :: :git | {:shell, reference()} | {:git_tool, reference(), pid()}
  @typep os_writer :: %{
           port: port(),
           caller: pid(),
           source: writer_source(),
           group: OSWriter.observation(),
           namespace: OSWriter.observation() | :awaiting | nil
         }
  @typep launch :: %{
           group: GenServer.server(),
           hosted: GenServer.server(),
           task_supervisor: GenServer.server(),
           checkout: checkout() | nil,
           child: {pid(), reference()} | nil,
           session_id: String.t() | nil,
           provider: {pid(), reference()} | nil,
           publication_deadline: integer(),
           writers: %{pid() => reference()},
           os_writers: %{reference() => os_writer()},
           discard_result: checkout_outcome() | nil,
           writer_key: reference(),
           published?: boolean(),
           retiring?: boolean(),
           stop_complete?: boolean(),
           effect: {effect(), Task.ref(), pid()} | nil,
           retry: reference() | nil
         }
  @type launch_key :: {pid(), reference()}
  @typep state :: %{
           table: :ets.tid(),
           bootstrap_key: binary(),
           brokers: %{pid() => broker()},
           launches: %{launch_key() => launch()}
         }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @spec bind(GenServer.server(), GenServer.server()) ::
          {:ok, :ets.tid(), reference()} | {:error, :already_bound | :invalid_binding}
  def bind(group, hosted) do
    request = make_ref()
    GenServer.cast(__MODULE__, {:request_binding, self(), request})

    receive do
      {:launch_custody_binding, ^request, proof} ->
        GenServer.call(__MODULE__, {:bind, request, proof, group, hosted})
    after
      5_000 -> exit(:launch_custody_binding_timeout)
    end
  end

  @spec prepare(
          reference(),
          reference(),
          integer(),
          GenServer.server(),
          (-> term()),
          checkout() | nil
        ) ::
          :ok | {:error, :draining | :duplicate_launch | :retired_child}
  def prepare(token, ref, deadline, supervisor, work, checkout),
    do: request(token, {:prepare, ref, deadline, supervisor, work, checkout})

  @spec start_session(reference(), reference(), keyword()) :: :ok | {:error, :retired_child}
  def start_session(token, ref, opts), do: request(token, {:start_session, ref, opts})

  @spec claim_session(admission(), reference()) :: :ok | {:stop, :retired_child}
  def claim_session({_table, broker, ref}, writer_key),
    do: GenServer.call(__MODULE__, {:claim_session, {broker, ref}, writer_key}, :infinity)

  @spec rekey(reference(), reference(), String.t()) :: :ok
  def rekey(token, ref, session_id), do: request(token, {:rekey, ref, session_id})

  @spec publish(reference(), reference(), pid()) :: :ok | {:error, :retired_child}
  def publish(token, ref, child), do: request(token, {:publish, ref, child})

  @spec revoke(reference(), reference()) :: :ok
  def revoke(token, ref), do: request(token, {:revoke, ref})

  @spec retire(reference(), reference()) :: :ok
  def retire(token, ref), do: request(token, {:retire, ref})

  @spec drain(reference()) :: [launch_key()]
  def drain(token), do: request(token, :drain)

  @spec session_drained(admission(), reference()) :: :ok
  def session_drained({_table, broker, ref}, writer_key),
    do: GenServer.call(__MODULE__, {:session_drained, {broker, ref}, writer_key})

  @spec writer(admission(), reference(), pid(), {:provider, reference()} | :peer) :: :ok
  def writer({_table, broker, ref}, writer_key, writer, kind),
    do: GenServer.call(__MODULE__, {:writer, {broker, ref}, writer_key, writer, kind})

  @spec register_effect_workers(admission(), reference(), [pid()]) ::
          :ok | {:error, :provider_mismatch | :invalid_effect_workers}
  def register_effect_workers({_table, broker, ref}, authority, workers),
    do: GenServer.call(__MODULE__, {:provider_effects, {broker, ref}, authority, workers})

  @spec shell_writer(admission(), reference()) :: Operation.register_group()
  def shell_writer({_table, broker, ref}, writer_key),
    do: &register_group({broker, ref}, {:shell, writer_key}, &1, &2, &3, &4)

  @spec git_tool_writer(admission(), reference(), pid()) :: Operation.register_group()
  def git_tool_writer({_table, broker, ref}, writer_key, worker),
    do: &register_group({broker, ref}, {:git_tool, writer_key, worker}, &1, &2, &3, &4)

  @spec register_group(
          launch_key(),
          writer_source(),
          port(),
          pos_integer(),
          Operation.transport(),
          integer()
        ) ::
          {:ok, Operation.namespace_grant() | nil} | {:error, atom()}
  defp register_group(key, writer, port, pgid, transport, deadline) do
    with {:ok, receipt} <-
           GenServer.call(__MODULE__, {:os_writer, key, writer, port, pgid, transport, deadline}) do
      {:ok, namespace_grant(transport, key, receipt, port)}
    end
  end

  @spec namespace_grant(Operation.transport(), launch_key(), reference(), port()) ::
          Operation.namespace_grant() | nil
  defp namespace_grant(:group, _key, _receipt, _port), do: nil

  defp namespace_grant(:bubblewrap, key, receipt, port) do
    fn pid, deadline ->
      GenServer.call(__MODULE__, {:os_namespace, key, receipt, port, pid, deadline})
    end
  end

  @spec request(reference(), term()) :: term()
  defp request(token, request),
    do: GenServer.call(__MODULE__, {:broker, token, request}, :infinity)

  @spec active?(admission(), pid()) :: boolean()
  def active?({table, broker, ref}, child) when is_pid(child) do
    :ets.lookup(table, {broker, ref}) == [{{broker, ref}, child}] and Process.alive?(broker)
  rescue
    ArgumentError -> false
  end

  def active?(_admission, _not_live), do: false

  @impl GenServer
  @spec init(keyword()) :: {:ok, state()}
  def init(_opts) do
    {:ok,
     %{
       table: :ets.new(:runner_child_admission, [:protected, read_concurrency: true]),
       bootstrap_key: :crypto.strong_rand_bytes(32),
       brokers: %{},
       launches: %{}
     }}
  end

  @impl GenServer
  def handle_cast({:request_binding, broker, request}, state)
      when is_pid(broker) and node(broker) == node() and is_reference(request) do
    # The challenge goes to the broker PID itself, never to a supplied reply address.
    send(broker, {:launch_custody_binding, request, binding_proof(state, broker, request)})
    {:noreply, state}
  end

  def handle_cast(_message, state), do: {:noreply, state}

  @impl GenServer
  def handle_call({:bind, request, proof, group, hosted}, {broker, _}, state)
      when is_pid(broker) and node(broker) == node() and is_reference(request) and
             is_binary(proof) do
    cond do
      Map.has_key?(state.brokers, broker) ->
        {:reply, {:error, :already_bound}, state}

      proof == binding_proof(state, broker, request) and Process.alive?(broker) ->
        bind_broker(state, broker, group, hosted)

      true ->
        {:reply, {:error, :invalid_binding}, state}
    end
  end

  def handle_call({:broker, token, request}, {broker, _}, state) do
    case Map.get(state.brokers, broker) do
      %{token: ^token} -> broker_call(request, broker, state)
      _not_owner -> {:reply, {:error, :retired_child}, state}
    end
  end

  def handle_call({:claim_session, {broker, _} = key, writer_key}, {child, _}, state) do
    case Map.get(state.launches, key) do
      %{child: nil, effect: {:start, _, _}, writer_key: ^writer_key, retiring?: false} = launch ->
        if Process.alive?(broker) and
             System.monotonic_time(:millisecond) < launch.publication_deadline do
          {:reply, :ok, store(state, key, %{launch | child: {child, Process.monitor(child)}})}
        else
          {:reply, {:stop, :retired_child}, state}
        end

      _retired_or_already_claimed ->
        {:reply, {:stop, :retired_child}, state}
    end
  end

  def handle_call({:os_writer, key, source, port, pgid, transport, deadline}, {caller, _}, state)
      when is_port(port) and is_integer(pgid) and pgid > 1 and transport in [:group, :bubblewrap] do
    with %{} = launch <- Map.get(state.launches, key),
         {:connected, ^caller} <- Port.info(port, :connected) do
      cond do
        System.monotonic_time(:millisecond) >= deadline ->
          {:reply, {:error, :timeout}, state}

        admit_os_writer?(state, launch, key, source, caller) ->
          admit_group(state, key, launch, {port, caller, source}, {pgid, transport, deadline})

        true ->
          {:reply, {:error, :retired_child}, state}
      end
    else
      _stale -> {:reply, {:error, :retired_child}, state}
    end
  end

  def handle_call({:os_namespace, key, receipt, port, pid, deadline}, {caller, _}, state)
      when is_port(port) and is_integer(pid) and pid > 1 and is_integer(deadline) do
    with %{
           os_writers: %{
             ^receipt => %{port: ^port, caller: ^caller, namespace: :awaiting} = writer
           }
         } = launch <-
           Map.get(state.launches, key),
         {:connected, ^caller} <- Port.info(port, :connected) do
      admit_namespace(state, key, launch, receipt, writer, pid, deadline)
    else
      _stale -> {:reply, {:error, :retired_child}, state}
    end
  end

  def handle_call({:writer, key, writer_key, writer, kind}, {child, _}, state)
      when is_pid(writer) do
    case Map.get(state.launches, key) do
      %{child: {^child, _}, writer_key: ^writer_key} = launch ->
        launch = remember_writer(launch, writer) |> remember_provider(writer, kind)
        {:reply, :ok, store(state, key, launch)}

      _closed ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:session_drained, {broker, _ref} = key, writer_key}, {child, _}, state) do
    with %{draining?: true} <- Map.get(state.brokers, broker),
         %{child: {^child, _}, writer_key: ^writer_key} <- Map.get(state.launches, key) do
      {:reply, :ok, close(state, key)}
    else
      _stale -> {:reply, :ok, state}
    end
  end

  def handle_call(
        {:provider_effects, {broker, ref} = key, authority, workers},
        {provider, _},
        state
      ) do
    case Map.get(state.launches, key) do
      %{child: {child, _}, provider: {^provider, ^authority}, retiring?: false} = launch ->
        cond do
          not valid_workers?(workers) ->
            {:reply, {:error, :invalid_effect_workers}, state}

          active?({state.table, broker, ref}, child) ->
            launch = Enum.reduce(workers, launch, &remember_writer(&2, &1))
            {:reply, :ok, store(state, key, launch)}

          true ->
            {:reply, {:error, :provider_mismatch}, state}
        end

      _closed ->
        {:reply, {:error, :provider_mismatch}, state}
    end
  end

  @spec binding_proof(state(), pid(), reference()) :: binary()
  defp binding_proof(state, broker, request),
    do:
      :crypto.mac(:hmac, :sha256, state.bootstrap_key, :erlang.term_to_binary({broker, request}))

  @spec bind_broker(state(), pid(), GenServer.server(), GenServer.server()) ::
          {:reply, {:ok, :ets.tid(), reference()}, state()}
  defp bind_broker(state, broker, group, hosted) do
    binding = %{
      group: group,
      hosted: hosted,
      monitor: Process.monitor(broker),
      token: make_ref(),
      draining?: false
    }

    {:reply, {:ok, state.table, binding.token}, put_in(state.brokers[broker], binding)}
  end

  @spec valid_workers?(term()) :: boolean()
  defp valid_workers?(workers) when is_list(workers),
    do: Enum.all?(workers, &(is_pid(&1) and node(&1) == node()))

  defp valid_workers?(_workers), do: false

  @spec broker_call(term(), pid(), state()) :: {:reply, term(), state()}
  defp broker_call({:prepare, ref, deadline, supervisor, work, checkout}, broker, state) do
    key = {broker, ref}

    case Map.fetch!(state.brokers, broker) do
      %{draining?: true} ->
        {:reply, {:error, :draining}, state}

      _binding when is_map_key(state.launches, key) ->
        {:reply, {:error, :duplicate_launch}, state}

      %{group: group, hosted: hosted} ->
        launch = %{
          group: group,
          hosted: hosted,
          task_supervisor: supervisor,
          checkout: checkout,
          child: nil,
          session_id: nil,
          provider: nil,
          publication_deadline: deadline,
          writers: %{},
          os_writers: %{},
          discard_result: nil,
          writer_key: make_ref(),
          published?: false,
          retiring?: false,
          stop_complete?: false,
          effect: nil,
          retry: nil
        }

        {:reply, :ok, start_effect(store(state, key, launch), key, launch, :prepare, work)}
    end
  end

  defp broker_call({:start_session, ref, opts}, broker, state) do
    key = {broker, ref}

    case Map.get(state.launches, key) do
      %{child: nil, effect: nil, retiring?: false, hosted: supervisor} = launch ->
        launch = %{launch | session_id: Keyword.fetch!(opts, :session_id)}
        opts = Keyword.put(opts, :runner_custody_writer, launch.writer_key)
        work = fn -> Sessions.start_session(supervisor, opts) end
        {:reply, :ok, start_effect(store(state, key, launch), key, launch, :start, work)}

      _closed ->
        {:reply, {:error, :retired_child}, state}
    end
  end

  defp broker_call({:rekey, ref, session_id}, broker, state) do
    key = {broker, ref}

    case Map.get(state.launches, key) do
      nil -> {:reply, :ok, state}
      launch -> {:reply, :ok, store(state, key, %{launch | session_id: session_id})}
    end
  end

  defp broker_call({:publish, ref, child}, broker, state) do
    key = {broker, ref}

    case Map.get(state.launches, key) do
      %{child: {^child, _}, retiring?: false, published?: false} = launch ->
        if Process.alive?(broker) and
             System.monotonic_time(:millisecond) < launch.publication_deadline do
          :ets.insert(state.table, {key, child})
          {:reply, :ok, store(state, key, %{launch | checkout: nil, published?: true})}
        else
          {:reply, {:error, :retired_child}, close(state, key)}
        end

      _closed ->
        {:reply, {:error, :retired_child}, state}
    end
  end

  defp broker_call({:revoke, ref}, broker, state) do
    :ets.delete(state.table, {broker, ref})
    {:reply, :ok, state}
  end

  defp broker_call({:retire, ref}, broker, state),
    do: {:reply, :ok, close(state, {broker, ref})}

  defp broker_call(:drain, broker, state) do
    group = Map.fetch!(state.brokers, broker).group
    state = put_in(state.brokers[broker].draining?, true)

    {pending, state} =
      Enum.reduce(state.launches, {[], state}, fn
        {{owner, _ref} = key, %{group: ^group} = launch}, {pending, state} ->
          include_drain_launch(pending, state, key, owner == broker, launch)

        _outside_group, acc ->
          acc
      end)

    {:reply, pending, state}
  end

  @spec include_drain_launch([launch_key()], state(), launch_key(), boolean(), launch()) ::
          {[launch_key()], state()}
  defp include_drain_launch(pending, state, {owner, _} = key, own?, launch) do
    if (own? or not Process.alive?(owner)) and unconfirmed_writer?(launch),
      do: notify_draining(state, key, launch, {:writer_exit_unconfirmed, key})

    cond do
      not Process.alive?(owner) or (own? and not launch.published?) ->
        {[key | pending], close(state, key)}

      own? ->
        {[key | pending], state}

      true ->
        {pending, state}
    end
  end

  @impl GenServer
  def handle_info({task, {:launch_custody_effect, key, effect, result}}, state)
      when is_reference(task) do
    case Map.get(state.launches, key) do
      %{effect: {^effect, ^task, _pid}} = launch ->
        Process.demonitor(task, [:flush])
        {:noreply, finish_effect(state, key, %{launch | effect: nil}, effect, result)}

      _stale ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case Map.get(state.brokers, pid) do
      %{monitor: ^ref} ->
        state = %{state | brokers: Map.delete(state.brokers, pid)}
        keys = for {{^pid, _} = key, _launch} <- state.launches, do: key
        {:noreply, Enum.reduce(keys, state, &close(&2, &1))}

      _other ->
        {:noreply, resource_down(state, pid, ref, reason)}
    end
  end

  def handle_info({:os_writer_observation, key, receipt, {scope, os_id}, proof, result}, state)
      when scope in [:group, :namespace] and result in [:gone, :unconfirmed] do
    with %{os_writers: %{^receipt => writer}} = launch <- Map.get(state.launches, key),
         %{proof: ^proof, os_id: ^os_id, status: status} = observation when status != :gone <-
           Map.fetch!(writer, scope) do
      if result == :gone, do: Process.demonitor(observation.monitor, [:flush])
      writer = Map.replace!(writer, scope, %{observation | status: result})
      {:noreply, record_observation(state, key, launch, receipt, writer, result)}
    else
      _already_closed -> {:noreply, state}
    end
  end

  def handle_info({:retry, key, token}, state) do
    case Map.get(state.launches, key) do
      %{retry: ^token} = launch ->
        {:noreply, settle(store(state, key, %{launch | retry: nil}), key)}

      _stale ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @spec record_observation(
          state(),
          launch_key(),
          launch(),
          reference(),
          os_writer(),
          :gone | :unconfirmed
        ) ::
          state()
  defp record_observation(state, key, launch, receipt, writer, result) do
    if result == :unconfirmed,
      do: notify_draining(state, key, launch, {:writer_exit_unconfirmed, key})

    writers =
      if writer_settled?(writer),
        do: Map.delete(launch.os_writers, receipt),
        else: Map.put(launch.os_writers, receipt, writer)

    settle(store(state, key, %{launch | os_writers: writers}), key)
  end

  @spec writer_settled?(os_writer()) :: boolean()
  defp writer_settled?(%{group: %{status: :gone}, namespace: %{status: :gone}}), do: true

  defp writer_settled?(%{group: %{status: :gone}, namespace: no_payload})
       when no_payload in [nil, :awaiting], do: true

  defp writer_settled?(_active), do: false

  @spec admit_group(
          state(),
          launch_key(),
          launch(),
          {port(), pid(), writer_source()},
          {pos_integer(), Operation.transport(), integer()}
        ) ::
          {:reply, {:ok, reference()} | {:error, :closed | :timeout}, state()}
  defp admit_group(state, key, launch, {port, caller, source}, {pgid, transport, deadline}) do
    receipt = make_ref()

    writer = %{
      port: port,
      caller: caller,
      source: source,
      group: OSWriter.observe(port, {:group, pgid}, self(), key, receipt),
      namespace: if(transport == :bubblewrap, do: :awaiting)
    }

    launch = put_in(launch.os_writers[receipt], writer)
    reply = with :ok <- Operation.release_gate(port, deadline), do: {:ok, receipt}
    {:reply, reply, store(state, key, launch)}
  end

  @spec admit_namespace(
          state(),
          launch_key(),
          launch(),
          reference(),
          os_writer(),
          pos_integer(),
          integer()
        ) ::
          {:reply, :ok | {:error, atom()}, state()}
  defp admit_namespace(state, key, launch, receipt, writer, pid, deadline) do
    cond do
      System.monotonic_time(:millisecond) >= deadline ->
        {:reply, {:error, :timeout}, state}

      admit_os_writer?(state, launch, key, writer.source, writer.caller) ->
        namespace = OSWriter.observe(writer.port, {:namespace, pid}, self(), key, receipt)
        launch = put_in(launch.os_writers[receipt], %{writer | namespace: namespace})
        {:reply, Operation.release_gate(writer.port, deadline), store(state, key, launch)}

      true ->
        {:reply, {:error, :retired_child}, state}
    end
  end

  @spec admit_os_writer?(state(), launch(), launch_key(), writer_source(), pid()) ::
          boolean()
  defp admit_os_writer?(_state, %{effect: {:discard, _, caller}}, _key, :git, caller), do: true

  defp admit_os_writer?(
         _state,
         %{effect: {:prepare, _, caller}, retiring?: false} = launch,
         {broker, _},
         :git,
         caller
       ),
       do:
         Process.alive?(broker) and
           System.monotonic_time(:millisecond) < launch.publication_deadline

  defp admit_os_writer?(
         state,
         %{child: {child, _}, writer_key: key, retiring?: false},
         {broker, ref},
         {:shell, key},
         _caller
       ),
       do: active?({state.table, broker, ref}, child)

  defp admit_os_writer?(
         state,
         %{child: {child, _}, writer_key: key, retiring?: false, writers: writers},
         {broker, ref},
         {:git_tool, key, caller},
         caller
       )
       when is_map_key(writers, caller),
       do: active?({state.table, broker, ref}, child)

  defp admit_os_writer?(_state, _launch, _key, _writer, _caller), do: false

  @spec remember_provider(launch(), pid(), {:provider, reference()} | :peer) :: launch()
  defp remember_provider(launch, pid, {:provider, key}), do: %{launch | provider: {pid, key}}
  defp remember_provider(launch, _pid, :peer), do: launch

  @spec remember_writer(launch(), pid()) :: launch()
  defp remember_writer(launch, pid) do
    if Map.has_key?(launch.writers, pid),
      do: launch,
      else: %{launch | writers: Map.put(launch.writers, pid, Process.monitor(pid))}
  end

  @spec resource_down(state(), pid(), reference(), term()) :: state()
  defp resource_down(state, pid, monitor, reason) do
    case Enum.find(state.launches, fn {_key, launch} ->
           launch.child == {pid, monitor} or Map.get(launch.writers, pid) == monitor or
             match?({_, ^monitor, ^pid}, launch.effect)
         end) do
      {key, %{effect: {effect, ^monitor, ^pid}} = launch} ->
        finish_effect(state, key, %{launch | effect: nil}, effect, {:error, reason})

      {key, %{child: {^pid, ^monitor}} = launch} ->
        if launch.published?, do: SessionStoppedEvent.broadcast(launch.session_id, pid, reason)
        close(store(state, key, %{launch | child: nil}), key)

      {key, launch} ->
        settle(store(state, key, %{launch | writers: Map.delete(launch.writers, pid)}), key)

      nil ->
        observer_down(state, pid, monitor)
    end
  end

  @spec observer_down(state(), pid(), reference()) :: state()
  defp observer_down(state, pid, monitor) do
    lost = Enum.find_value(state.launches, &lost_launch_observer(&1, pid, monitor))

    case lost do
      {key, launch, receipt, writer, scope, %{status: :running} = observation} ->
        writer = Map.replace!(writer, scope, %{observation | status: :unconfirmed})
        record_observation(state, key, launch, receipt, writer, :unconfirmed)

      _closed_or_unconfirmed ->
        state
    end
  end

  @spec lost_launch_observer({launch_key(), launch()}, pid(), reference()) ::
          {launch_key(), launch(), reference(), os_writer(), :group | :namespace,
           OSWriter.observation()}
          | nil
  defp lost_launch_observer({key, launch}, pid, monitor) do
    Enum.find_value(launch.os_writers, fn {receipt, writer} ->
      case find_observation(writer, pid, monitor) do
        nil -> nil
        {scope, observation} -> {key, launch, receipt, writer, scope, observation}
      end
    end)
  end

  @spec find_observation(os_writer(), pid(), reference()) ::
          {:group | :namespace, OSWriter.observation()} | nil
  defp find_observation(%{group: %{observer: pid, monitor: monitor} = group}, pid, monitor),
    do: {:group, group}

  defp find_observation(
         %{namespace: %{observer: pid, monitor: monitor} = namespace},
         pid,
         monitor
       ),
       do: {:namespace, namespace}

  defp find_observation(_writer, _pid, _monitor), do: nil

  @spec close(state(), launch_key()) :: state()
  defp close(state, key) do
    :ets.delete(state.table, key)

    case Map.get(state.launches, key) do
      nil -> state
      launch -> settle(store(state, key, %{launch | retiring?: true}), key)
    end
  end

  @spec settle(state(), launch_key()) :: state()
  defp settle(state, key) do
    case Map.get(state.launches, key) do
      %{
        retiring?: true,
        effect: nil,
        retry: nil,
        stop_complete?: false,
        child: {pid, _},
        hosted: supervisor
      } = launch ->
        start_effect(state, key, launch, :stop, fn -> Sessions.stop_session(supervisor, pid) end)

      %{
        retiring?: true,
        effect: nil,
        retry: nil,
        child: nil,
        writers: writers,
        os_writers: os_writers
      } = launch
      when map_size(writers) == 0 and map_size(os_writers) == 0 ->
        case launch.discard_result do
          nil -> discard_checkout(state, key, launch)
          result -> finish_effect(state, key, launch, :discard, result)
        end

      _waiting ->
        state
    end
  end

  @spec discard_checkout(state(), launch_key(), launch()) :: state()
  defp discard_checkout(state, key, %{checkout: nil} = launch), do: complete(state, key, launch)

  defp discard_checkout(state, key, %{checkout: %{remove: remove}} = launch),
    do: start_effect(state, key, launch, :discard, remove)

  @spec start_effect(state(), launch_key(), launch(), effect(), (-> term())) :: state()
  defp start_effect(state, key, launch, effect, work) do
    task =
      Task.Supervisor.async_nolink(launch.task_supervisor, fn ->
        {:launch_custody_effect, key, effect, run_effect(key, effect, work)}
      end)

    store(state, key, %{launch | effect: {effect, task.ref, task.pid}})
  catch
    :exit, reason -> finish_effect(state, key, launch, effect, {:error, reason})
  end

  @spec run_effect(launch_key(), effect(), (-> term())) :: term()
  defp run_effect(key, effect, work) when effect in [:prepare, :discard] do
    runner = fn executable, args, opts, timeout ->
      deadline = System.monotonic_time(:millisecond) + timeout

      OSWriter.git(
        [executable | args],
        opts,
        deadline,
        &register_group(key, :git, &1, &2, &3, &4),
        :group
      )
    end

    Minga.Git.System.with_command_runner(runner, work)
  end

  defp run_effect(_key, _effect, work), do: work.()

  @spec finish_effect(state(), launch_key(), launch(), effect(), term()) :: state()
  defp finish_effect(state, {broker, _} = key, launch, :prepare, result) do
    notify(state, broker, {:prepared, key, result})
    settle(store(state, key, launch), key)
  end

  defp finish_effect(
         state,
         {broker, _} = key,
         %{child: {child, _}, retiring?: false} = launch,
         :start,
         {:ok, child}
       ) do
    notify(state, broker, {:started, key, {:ok, child}})
    store(state, key, launch)
  end

  defp finish_effect(state, {broker, _} = key, launch, :start, result) do
    error =
      case result do
        {:error, _reason} = error -> error
        {:ok, _child} -> {:error, :retired_child}
      end

    notify(state, broker, {:started, key, error})
    close(store(state, key, launch), key)
  end

  defp finish_effect(state, key, launch, :stop, result)
       when result in [:ok, {:error, :not_found}] do
    state |> store(key, %{launch | stop_complete?: true}) |> settle(key)
  end

  defp finish_effect(state, key, %{os_writers: writers} = launch, :discard, result)
       when map_size(writers) > 0 and (result == :ok or elem(result, 0) == :preserved),
       do: store(state, key, %{launch | discard_result: result})

  defp finish_effect(state, key, launch, :discard, :ok), do: complete(state, key, launch)

  defp finish_effect(state, key, launch, :discard, {:preserved, reason}) do
    Minga.Log.warning(
      :agent,
      "[LaunchCustody] Preserved runner checkout #{launch.checkout.path}: #{reason}"
    )

    complete(state, key, launch)
  end

  defp finish_effect(state, key, launch, _effect, {:error, _reason}) do
    token = make_ref()
    Process.send_after(self(), {:retry, key, token}, 1_000)
    store(state, key, %{launch | retry: token})
  end

  @spec complete(state(), launch_key(), launch()) :: state()
  defp complete(state, {owner, _} = key, launch) do
    notify(state, owner, {:closed, key})

    notify_draining(state, key, launch, {:closed, key}, owner)

    %{state | launches: Map.delete(state.launches, key)}
  end

  @spec unconfirmed_writer?(launch()) :: boolean()
  defp unconfirmed_writer?(launch) do
    Enum.any?(launch.os_writers, fn {_receipt, writer} ->
      match?(%{status: :unconfirmed}, writer.group) or
        match?(%{status: :unconfirmed}, writer.namespace)
    end)
  end

  @spec notify_draining(state(), launch_key(), launch(), term(), pid() | nil) :: :ok
  defp notify_draining(state, {owner, _}, launch, message, exclude \\ nil) do
    Enum.each(state.brokers, fn {broker, binding} ->
      if broker != exclude and binding.group == launch.group and binding.draining? and
           (broker == owner or not Process.alive?(owner)),
         do: notify(state, broker, message)
    end)
  end

  @spec notify(state(), pid(), term()) :: :ok
  defp notify(state, broker, message) do
    case Map.get(state.brokers, broker) do
      %{token: token} -> send(broker, {:launch_custody, token, message})
      nil -> :ok
    end

    :ok
  end

  @spec store(state(), launch_key(), launch()) :: state()
  defp store(state, key, launch), do: %{state | launches: Map.put(state.launches, key, launch)}
end
