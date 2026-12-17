defmodule MingaAgent.Subagent.LaunchCustody do
  @moduledoc """
  Holds runner-owned Session and checkout resources across a hosting manager restart.

  A failed broker's receipts are not adopted. Its resources are retired here while the
  replacement broker owns new receipts and waits for old cleanup when it drains.
  """
  use GenServer

  alias MingaAgent.SessionManager.SessionStoppedEvent
  alias MingaAgent.Supervisor, as: Sessions

  @type checkout_outcome ::
          :ok | {:preserved, Minga.Git.Backend.worktree_preservation()} | {:error, term()}
  @type checkout :: %{path: String.t(), branch: String.t(), remove: (-> checkout_outcome())}
  @type admission :: {:ets.tid(), pid(), reference()}
  @typep broker :: %{
           group: GenServer.server(),
           monitor: reference(),
           token: reference(),
           draining?: boolean()
         }
  @typep effect :: :prepare | :stop | :discard
  @typep launch :: %{
           group: GenServer.server(),
           task_supervisor: GenServer.server(),
           checkout: checkout() | nil,
           child: {pid(), reference()} | nil,
           session_id: String.t() | nil,
           provider: {pid(), reference()} | nil,
           publication_deadline: integer(),
           writers: %{pid() => reference()},
           writer_key: reference(),
           published?: boolean(),
           retiring?: boolean(),
           stop_complete?: boolean(),
           effect: {effect(), Task.ref()} | nil,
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

  @spec bind(GenServer.server()) ::
          {:ok, :ets.tid(), reference()} | {:error, :already_bound | :invalid_binding}
  def bind(group) do
    request = make_ref()
    GenServer.cast(__MODULE__, {:request_binding, self(), request})

    receive do
      {:launch_custody_binding, ^request, proof} ->
        GenServer.call(__MODULE__, {:bind, request, proof, group})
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

  @spec start_session(reference(), reference(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start_session(token, ref, opts), do: request(token, {:start_session, ref, opts})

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
  def handle_call({:bind, request, proof, group}, {broker, _}, state)
      when is_pid(broker) and node(broker) == node() and is_reference(request) and
             is_binary(proof) do
    cond do
      Map.has_key?(state.brokers, broker) ->
        {:reply, {:error, :already_bound}, state}

      proof == binding_proof(state, broker, request) and Process.alive?(broker) ->
        bind_broker(state, broker, group)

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

  @spec bind_broker(state(), pid(), GenServer.server()) ::
          {:reply, {:ok, :ets.tid(), reference()}, state()}
  defp bind_broker(state, broker, group) do
    binding = %{
      group: group,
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

      %{group: group} ->
        launch = %{
          group: group,
          task_supervisor: supervisor,
          checkout: checkout,
          child: nil,
          session_id: nil,
          provider: nil,
          publication_deadline: deadline,
          writers: %{},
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
      %{child: nil, effect: nil, retiring?: false, group: supervisor} = launch ->
        start_owned_session(state, key, launch, supervisor, opts)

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
    Process.demonitor(task, [:flush])
    {:noreply, effect_finished(state, key, {effect, task}, result)}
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

  def handle_info({:retry, key, token}, state) do
    case Map.get(state.launches, key) do
      %{retry: ^token} = launch ->
        {:noreply, settle(store(state, key, %{launch | retry: nil}), key)}

      _stale ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @spec start_owned_session(state(), launch_key(), launch(), GenServer.server(), keyword()) ::
          {:reply, term(), state()}
  defp start_owned_session(state, {broker, _} = key, launch, supervisor, opts) do
    if Process.alive?(broker) do
      case Sessions.start_session(
             supervisor,
             Keyword.put(opts, :runner_custody_writer, launch.writer_key)
           ) do
        {:ok, child} ->
          launch = %{
            launch
            | child: {child, Process.monitor(child)},
              session_id: Keyword.fetch!(opts, :session_id)
          }

          {:reply, {:ok, child}, store(state, key, launch)}

        {:error, _reason} = error ->
          {:reply, error, state}
      end
    else
      {:reply, {:error, :retired_child}, close(state, key)}
    end
  catch
    :exit, reason -> {:reply, {:error, reason}, state}
  end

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
             match?({_, ^monitor}, launch.effect)
         end) do
      {key, %{effect: {effect, ^monitor}}} ->
        effect_finished(state, key, {effect, monitor}, {:error, reason})

      {key, %{child: {^pid, ^monitor}} = launch} ->
        if launch.published?, do: SessionStoppedEvent.broadcast(launch.session_id, pid, reason)
        close(store(state, key, %{launch | child: nil}), key)

      {key, launch} ->
        settle(store(state, key, %{launch | writers: Map.delete(launch.writers, pid)}), key)

      nil ->
        state
    end
  end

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
        group: supervisor
      } = launch ->
        start_effect(state, key, launch, :stop, fn -> Sessions.stop_session(supervisor, pid) end)

      %{retiring?: true, effect: nil, retry: nil, child: nil, writers: writers} = launch
      when map_size(writers) == 0 ->
        discard_checkout(state, key, launch)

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
        {:launch_custody_effect, key, effect, work.()}
      end)

    store(state, key, %{launch | effect: {effect, task.ref}})
  catch
    :exit, reason -> finish_effect(state, key, launch, effect, {:error, reason})
  end

  @spec effect_finished(state(), launch_key(), {effect(), Task.ref()}, term()) :: state()
  defp effect_finished(state, key, {kind, _task} = identity, result) do
    case Map.get(state.launches, key) do
      %{effect: ^identity} = launch ->
        finish_effect(state, key, %{launch | effect: nil}, kind, result)

      _stale ->
        state
    end
  end

  @spec finish_effect(state(), launch_key(), launch(), effect(), term()) :: state()
  defp finish_effect(state, {broker, _} = key, launch, :prepare, result) do
    notify(state, broker, {:prepared, key, result})
    settle(store(state, key, launch), key)
  end

  defp finish_effect(state, key, launch, :stop, result)
       when result in [:ok, {:error, :not_found}] do
    state |> store(key, %{launch | stop_complete?: true}) |> settle(key)
  end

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

    Enum.each(state.brokers, fn {broker, binding} ->
      if broker != owner and binding.group == launch.group and binding.draining?,
        do: notify(state, broker, {:closed, key})
    end)

    %{state | launches: Map.delete(state.launches, key)}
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
