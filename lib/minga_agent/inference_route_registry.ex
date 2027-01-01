defmodule MingaAgent.InferenceRouteRegistry do
  @moduledoc """
  Source-owned registry for contributed model routes, and the shared record of usage limits on catalog routes.

  The registry owns registered route declarations, their offered models, and each route's last known `Status`. A source may replace its own routes, but a route id another source owns is rejected and the first route keeps working. When a source stops, `ContributionCleanup` drops its routes through the `:inference_routes` family.

  Route callbacks never run inside the registry process. Eager model lists and deferred local catalogs are read in the caller. `refresh_availability/2` checks availability and models in bounded worker processes, so the Editor must never call it. Every change to a route's status publishes `:inference_route_status_changed` on `Minga.Events`. A privately named registry publishes only to the event registry passed as `:events`, so tests never touch the global bus.

  A catalog route, such as the ChatGPT subscription, has no route process to report its plan. When a Session's request on one is refused by the plan's usage limit, the Session records the limit here with `usage_limit_observed/3`, and a later successful request on that route clears it with `usage_limit_lifted/2`. Every Session reads the same record through `usage_limits/1`, so `/model` shows the limit on that route whichever session hit it.
  """

  use GenServer

  alias MingaAgent.InferenceRoute
  alias MingaAgent.Event
  alias MingaAgent.InferenceRoute.{Model, PlanWindow, Reporter, Spec, Status}
  alias MingaAgent.InferenceRoute.StatusChangedEvent
  alias MingaAgent.InferenceRouteRegistry.Entry
  alias MingaAgent.InferenceRouteRegistry.UsageLimits
  alias MingaAgent.ModelSelection
  alias MingaAgent.UsageLimit

  @default_availability_timeout 5_000

  @error_kinds [
    :auth_failed,
    :rate_limited,
    :usage_limit_reached,
    :overloaded,
    :timeout,
    :unreachable,
    :invalid_model,
    :context_transition_required,
    :request_admission_refused,
    :provider_error,
    :tool_error,
    :internal_error,
    :unknown
  ]

  @typedoc "Inference route registry server."
  @type server :: GenServer.server()

  @typedoc "Read handle for the registry's atomic revision and catalog usage facts."
  @opaque discovery_ref :: :ets.tid()

  @typedoc "Registration failure reason."
  @type register_error ::
          {:duplicate_route_id, String.t(), existing_source :: Spec.source(),
           attempted_source :: Spec.source()}
          | {:invalid_spec, Spec.error()}
          | {:invalid_route_module, module()}
          | {:invalid_models, term()}

  @typedoc "A validated local catalog with the availability observed while reading it."
  @type initial_catalog :: {Status.t(), [Model.t()]}

  @typedoc "Status report failure reason."
  @type report_error ::
          :unknown_route | :stale_reporter | :invalid_status | PlanWindow.error()

  @type state :: %{
          routes: %{String.t() => Entry.t()},
          reporters: %{String.t() => Reporter.t()},
          events: Minga.Events.registry() | nil,
          discovery_revision: discovery_ref(),
          discovery_guards: %{String.t() => :atomics.atomics_ref()}
        }

  @doc "Starts the inference route registry."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    events = Keyword.get_lazy(opts, :events, fn -> default_events(name) end)
    GenServer.start_link(__MODULE__, [name: name, events: events], name: name)
  end

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
  end

  @doc """
  Registers or replaces a route declaration.

  Status starts unknown. For routes that implement `saved_catalog/1`, registration does not read models. Otherwise `models/1` runs in the caller with `opts[:config]` (default `[]`). A replaced route starts with a new reporter, so the previous reporter becomes stale.
  """
  @spec register(server(), Spec.t() | map() | keyword(), keyword()) ::
          {:ok, Reporter.t()} | {:error, register_error()}
  def register(server, spec_or_attrs, opts \\ [])

  def register(server, %Spec{} = spec, opts) do
    config = Keyword.get(opts, :config, [])

    with :ok <- validate_module(spec.module),
         {:ok, models} <- initial_models(spec.module, config) do
      GenServer.call(server, {:register, spec, models, config})
    end
  end

  def register(server, attrs, opts) when is_map(attrs) or is_list(attrs) do
    case Spec.new(attrs) do
      {:ok, spec} -> register(server, spec, opts)
      {:error, reason} -> {:error, {:invalid_spec, reason}}
    end
  end

  @doc """
  Commits a locally verified connection only while its admitted registration is current.
  `persist` must perform only the local credential write and must not call the registry.
  """
  @spec commit_connection(
          server(),
          String.t(),
          reference(),
          [Model.t()],
          InferenceRoute.availability(),
          (-> :ok | {:error, term()})
        ) :: :ok | {:error, term()}
  def commit_connection(server, id, registration, models, availability, persist) do
    with {:ok, models} <- validate_models(models),
         {:ok, status} <- Status.new(availability) do
      GenServer.call(
        server,
        {:commit_connection, id, registration, models, status, persist},
        :infinity
      )
    end
  end

  @doc "Looks up a registered route by id."
  @spec lookup(server(), String.t()) :: {:ok, Entry.t()} | {:error, :not_found}
  def lookup(server, id) when is_binary(id), do: GenServer.call(server, {:lookup, id})

  @doc "Reads a deferred catalog in the caller, without changing the current registration."
  @spec read_initial_catalog(Entry.t()) ::
          {:ok, initial_catalog()} | {:error, :invalid_status | {:invalid_models, term()}}
  def read_initial_catalog(%Entry{models_pending?: true, spec: spec, config: config}) do
    case spec.module.saved_catalog(config) do
      {availability, models} when is_list(models) ->
        with {:ok, status} <- Status.new(availability),
             {:ok, models} <- validate_models(models),
             do: {:ok, {status, models}}

      _invalid ->
        {:error, {:invalid_models, :expected_catalog}}
    end
  rescue
    exception -> {:error, {:invalid_models, {:exception, Exception.message(exception)}}}
  end

  @doc "Installs a local catalog only if its registration and observed availability are current."
  @spec install_initial_catalog(server(), Entry.t(), initial_catalog()) ::
          {:ok, Entry.t()} | {:error, :not_found}
  def install_initial_catalog(server, %Entry{models_pending?: true} = entry, catalog) do
    GenServer.call(
      server,
      {:install_initial_catalog, entry.spec.id, entry.registration, entry.availability_version,
       catalog}
    )
  end

  @doc "Reads the exact entry and its admission guard from one registry state."
  @spec lookup_guarded(server(), String.t()) ::
          {:ok, Entry.t(), :atomics.atomics_ref()} | {:error, :not_found}
  def lookup_guarded(server, id), do: GenServer.call(server, {:lookup_guarded, id})

  @doc "Lists registered routes sorted by id."
  @spec list(server()) :: [Entry.t()]
  def list(server), do: GenServer.call(server, :list)

  @doc "Records availability reported through the route's current reporter, from any process."
  @spec report_status(server(), Reporter.t(), term()) :: :ok | {:error, report_error()}
  def report_status(server, %Reporter{} = reporter, availability) do
    case Status.new(availability) do
      {:ok, status} -> GenServer.call(server, {:report_status, reporter, status})
      {:error, :invalid_status} -> {:error, :invalid_status}
    end
  end

  @doc """
  Records plan limit windows reported through the route's current reporter, from any process.

  An empty list or nil means the route has no usage data, and Minga shows nothing. Availability is unchanged.
  """
  @spec report_usage(server(), Reporter.t(), [PlanWindow.t() | map() | keyword()] | nil) ::
          :ok | {:error, report_error()}
  def report_usage(server, %Reporter{} = reporter, windows) do
    case PlanWindow.new_list(windows) do
      {:ok, windows} -> GenServer.call(server, {:report_usage, reporter, windows})
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Maps a route failure to a Minga error kind and one actionable sentence.

  The route's `classify_error/1` runs in the calling process. A missing route, a raising callback, or an invalid return falls back to a generic provider error that names the route.
  """
  @spec classify_error(server(), String.t(), term()) :: {Event.Error.kind(), String.t()}
  def classify_error(server, route_id, reason) when is_binary(route_id) do
    case lookup(server, route_id) do
      {:ok, %Entry{spec: spec}} -> route_classification(spec, reason)
      {:error, :not_found} -> {:unreachable, unregistered_message(route_id)}
    end
  catch
    :exit, _reason -> {:unreachable, unregistered_message(route_id)}
  end

  # Wait only for the in-memory owner. Discovery rebuilds asynchronously.
  # A timeout could let the turn finish before the queued write commits.
  @doc "Records a usage limit on the selection's catalog route and commits its discovery revision before returning."
  @spec usage_limit_observed(server(), ModelSelection.t() | nil, UsageLimit.t()) :: :ok
  def usage_limit_observed(server, selection, %UsageLimit{} = limit),
    do: GenServer.call(server, {:usage_limit_observed, selection, limit}, :infinity)

  @doc "Clears the selection's route usage limit and commits its discovery revision before returning."
  @spec usage_limit_lifted(server(), ModelSelection.t() | nil) :: :ok
  def usage_limit_lifted(server, selection),
    do: GenServer.call(server, {:usage_limit_lifted, selection}, :infinity)

  @doc "Returns the usage limits sessions observed on catalog routes."
  @spec usage_limits(server()) :: UsageLimits.t()
  def usage_limits(server), do: GenServer.call(server, :usage_limits)

  @doc "Returns the read handle guarding resident picker snapshots."
  @spec discovery_revision(server()) :: discovery_ref()
  def discovery_revision(server), do: GenServer.call(server, :discovery_revision)

  @doc "Reads the owner's committed revision without sending a process message."
  @spec revision_value(discovery_ref()) :: non_neg_integer() | :unavailable
  def revision_value(ref) do
    :ets.lookup_element(ref, :discovery, 2)
  rescue
    ArgumentError -> :unavailable
  end

  @doc "Reads each registered route's last known `Status` from the ETS snapshot without messaging the registry."
  @spec cached_statuses(server()) :: %{String.t() => Status.t()}
  def cached_statuses(server) do
    case cached_statuses_snapshot(server) do
      {:ok, statuses} -> statuses
      :unavailable -> %{}
    end
  end

  @doc "Reads the ETS route status map if the registry's snapshot table is available, without messaging the registry."
  @spec cached_statuses_snapshot(server()) :: {:ok, %{String.t() => Status.t()}} | :unavailable
  def cached_statuses_snapshot(server) do
    case lookup_ets(server, :route_statuses) do
      {:ok, statuses} -> {:ok, statuses}
      :empty -> {:ok, %{}}
      :unavailable -> :unavailable
    end
  end

  @doc "Reads a registered route from ETS without messaging the registry, distinguishing an unavailable table from a missing id."
  @spec cached_lookup_snapshot(server(), String.t()) ::
          {:ok, Entry.t()} | {:error, :not_found} | :unavailable
  def cached_lookup_snapshot(server, id) when is_binary(id) do
    case lookup_ets(server, :route_entries) do
      {:ok, entries} ->
        case Map.fetch(entries, id) do
          {:ok, entry} -> {:ok, entry}
          :error -> {:error, :not_found}
        end

      :empty ->
        {:error, :not_found}

      :unavailable ->
        :unavailable
    end
  end

  @doc "Looks up a registered route by id from ETS without messaging the registry."
  @spec cached_lookup(server(), String.t()) :: {:ok, Entry.t()} | {:error, :not_found}
  def cached_lookup(server, id) when is_binary(id) do
    case lookup_ets(server, :route_entries) do
      {:ok, entries} ->
        case Map.fetch(entries, id) do
          {:ok, entry} -> {:ok, entry}
          :error -> {:error, :not_found}
        end

      _missing ->
        {:error, :not_found}
    end
  end

  @doc "Lists registered routes sorted by id from ETS without messaging the registry."
  @spec cached_list(server()) :: [Entry.t()]
  def cached_list(server) do
    case lookup_ets(server, :route_entries) do
      {:ok, entries} -> entries |> Map.values() |> Enum.sort_by(& &1.spec.id)
      _missing -> []
    end
  end

  @spec lookup_ets(server(), atom()) :: {:ok, term()} | :empty | :unavailable
  defp lookup_ets(server, key) when is_atom(server) and not is_nil(server) do
    case :ets.lookup(server, key) do
      [{^key, value}] -> {:ok, value}
      [] -> :empty
    end
  rescue
    ArgumentError -> :unavailable
  end

  defp lookup_ets(server, key) when is_pid(server) and node(server) == node() do
    case Process.info(server, :registered_name) do
      {:registered_name, name} when is_atom(name) and not is_nil(name) ->
        lookup_ets(name, key)

      _unregistered ->
        :unavailable
    end
  end

  defp lookup_ets(_server, _key), do: :unavailable

  @doc "Reads the revision and catalog usage facts from one atomic owner publication."
  @spec discovery_snapshot(discovery_ref()) :: {non_neg_integer(), UsageLimits.t()} | :unavailable
  def discovery_snapshot(ref) do
    [{:discovery, revision, limits}] = :ets.lookup(ref, :discovery)
    {revision, limits}
  rescue
    ArgumentError -> :unavailable
  end

  @doc "Returns guards for the exact registered model and account identities."
  @spec discovery_guards(server()) :: %{String.t() => :atomics.atomics_ref()}
  def discovery_guards(server), do: GenServer.call(server, :discovery_guards)

  @doc "Converts a UTC time to this machine's local calendar time, the clock `PlanWindow.reset_label/3` formats."
  @spec local_time(DateTime.t()) :: :calendar.datetime()
  def local_time(%DateTime{} = at) do
    at
    |> DateTime.shift_zone!("Etc/UTC")
    |> DateTime.to_naive()
    |> NaiveDateTime.to_erl()
    |> :calendar.universal_time_to_local_time()
  end

  @doc "Returns the sentence shown when no extension provides a route."
  @spec unregistered_message(String.t()) :: String.t()
  def unregistered_message(route_id) when is_binary(route_id) do
    "The #{route_id} model route is unavailable because no extension provides it. Enable the extension that provides it, or choose another model in /model."
  end

  @doc "Removes every route contributed by a source."
  @spec unregister_source(Spec.source()) :: :ok
  @spec unregister_source(server(), Spec.source()) :: :ok
  def unregister_source(source), do: unregister_source(__MODULE__, source)

  def unregister_source(server, source) do
    GenServer.call(server, {:unregister_source, source})
  catch
    :exit, {:noproc, _} -> :ok
  end

  @doc """
  Checks every registered route's availability in the calling process and records the results.

  Each route is checked in its own monitored process: it calls `availability/2` under `:timeout` (default 5000 ms), and then `models/1` with the registration config under its own `:models_timeout` (default `:timeout`), so a route can offer new models after the user installs or signs in to its tool. A route whose availability check raises, exits, returns an invalid value, or misses its deadline is recorded as unavailable, with diagnostics in `*Messages*`. A model listing that fails, is invalid, or misses its deadline keeps the previous models and never changes availability. A result is discarded when the route was registered again meanwhile, and its availability is skipped when a newer report arrived during the check. `:route_ids` limits the check to those routes. `:route_credential_fn` receives a route id and returns `{:ok, credential}` for the opaque credential passed to the route, or `{:error, remedy}` to mark the route unavailable without calling it (default: `{:ok, nil}`).
  """
  @spec refresh_availability(server(), keyword()) :: [Entry.t()]
  def refresh_availability(server, opts \\ []) do
    refresh_availability_results(server, opts)
    list(server)
  end

  @typedoc "Whether a probe's availability was actually installed, with its exact resulting guard."
  @type refresh_result :: {:accepted, Entry.t(), :atomics.atomics_ref()} | :discarded

  @doc "Refreshes routes and returns the installation disposition of each check."
  @spec refresh_availability_results(server(), keyword()) :: [refresh_result()]
  def refresh_availability_results(server, opts) do
    timeout = Keyword.get(opts, :timeout, @default_availability_timeout)
    models_timeout = Keyword.get(opts, :models_timeout, timeout)
    credential_fn = Keyword.get(opts, :route_credential_fn, fn _route_id -> {:ok, nil} end)
    deadline = System.monotonic_time(:millisecond) + timeout

    # Start every check before awaiting any, so all routes share one deadline per phase.
    checks =
      server
      |> list()
      |> only_routes(Keyword.get(opts, :route_ids))
      |> only_registration(Keyword.get(opts, :registration))
      |> Enum.map(&start_check(&1, credential_fn))

    # Availability is recorded on its own result before any model listing is awaited.
    checked = Enum.map(checks, &await_availability(&1, deadline))
    models_deadline = System.monotonic_time(:millisecond) + models_timeout

    Enum.map(checked, fn check ->
      {entry, status, models} = await_models(check, models_deadline)

      if Keyword.get(opts, :generation_check, fn -> true end).() do
        GenServer.call(
          server,
          {:refreshed, entry.spec.id, entry.registration, entry.availability_version, status,
           models, Keyword.get(opts, :generation)}
        )
      else
        :discarded
      end
    end)
  end

  @impl true
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    maybe_register_cleanup_callback(name)

    # The registry is the sole writer; cached discovery and readiness readers never wait on its mailbox.
    discovery =
      if is_atom(name) and not is_nil(name) do
        :ets.new(name, [:set, :protected, :named_table, read_concurrency: true])
      else
        :ets.new(__MODULE__, [:set, :protected, read_concurrency: true])
      end

    :ets.insert(discovery, [
      {:discovery, 0, UsageLimits.new()},
      {:route_statuses, %{}},
      {:route_entries, %{}}
    ])

    {:ok,
     %{
       routes: %{},
       reporters: %{},
       events: Keyword.fetch!(opts, :events),
       discovery_revision: discovery,
       discovery_guards: %{}
     }}
  end

  @impl true
  def handle_call({:register, %Spec{} = spec, models, config}, _from, state) do
    case Map.fetch(state.routes, spec.id) do
      {:ok, %Entry{spec: %Spec{source: source}}} when source != spec.source ->
        {:reply, {:error, {:duplicate_route_id, spec.id, source, spec.source}}, state}

      _new_or_same_source ->
        {state, reporter} = install_registration(state, spec, models, config, Status.unknown())
        {:reply, {:ok, reporter}, state}
    end
  end

  def handle_call(
        {:install_initial_catalog, id, registration, version, {status, models}},
        _from,
        state
      ) do
    case Map.fetch(state.routes, id) do
      {:ok,
       %Entry{
         registration: ^registration,
         availability_version: ^version,
         models_pending?: true
       } = entry} ->
        # This local observation is provisional: an in-flight refresh may still supersede it.
        entry = Entry.with_models(entry, models)
        state = put_status(state, entry, Status.with_availability(entry.status, status))
        {:reply, {:ok, Map.fetch!(state.routes, id)}, state}

      {:ok, %Entry{registration: ^registration} = newer} ->
        {:reply, {:ok, newer}, state}

      _replaced_or_removed ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:lookup, id}, _from, state) do
    reply =
      case Map.fetch(state.routes, id) do
        {:ok, entry} -> {:ok, entry}
        :error -> {:error, :not_found}
      end

    {:reply, reply, state}
  end

  def handle_call({:lookup_guarded, id}, _from, state) do
    reply =
      case Map.fetch(state.routes, id) do
        {:ok, entry} -> {:ok, entry, Map.fetch!(state.discovery_guards, id)}
        :error -> {:error, :not_found}
      end

    {:reply, reply, state}
  end

  def handle_call(:list, _from, state) do
    {:reply, state.routes |> Map.values() |> Enum.sort_by(& &1.spec.id), state}
  end

  def handle_call(:usage_limits, _from, state) do
    {_revision, limits} = discovery_snapshot(state.discovery_revision)
    {:reply, limits, state}
  end

  def handle_call(:discovery_revision, _from, state),
    do: {:reply, state.discovery_revision, state}

  def handle_call(:discovery_guards, _from, state), do: {:reply, state.discovery_guards, state}

  def handle_call(
        {:report_status, %Reporter{route_id: route_id} = reporter, status},
        _from,
        state
      ) do
    case {Map.fetch(state.routes, route_id), Map.fetch(state.reporters, route_id)} do
      {{:ok, entry}, {:ok, ^reporter}} ->
        entry = Entry.availability_updated(entry)
        {:reply, :ok, put_status(state, entry, Status.with_availability(entry.status, status))}

      {{:ok, _entry}, _other_registration} ->
        {:reply, {:error, :stale_reporter}, state}

      {:error, _no_reporter} ->
        {:reply, {:error, :unknown_route}, state}
    end
  end

  def handle_call({:commit_connection, id, registration, models, status, persist}, _from, state) do
    case Map.fetch(state.routes, id) do
      {:ok, %Entry{registration: ^registration, spec: spec, config: config}} ->
        case persist.() do
          :ok ->
            {state, _reporter} = install_registration(state, spec, models, config, status)
            {:reply, :ok, state}

          {:error, _reason} = error ->
            {:reply, error, state}
        end

      _changed ->
        {:reply, {:error, :stale_registration}, state}
    end
  end

  def handle_call(
        {:report_usage, %Reporter{route_id: route_id} = reporter, windows},
        _from,
        state
      ) do
    case {Map.fetch(state.routes, route_id), Map.fetch(state.reporters, route_id)} do
      {{:ok, entry}, {:ok, ^reporter}} ->
        {:reply, :ok, put_status(state, entry, Status.with_plan_usage(entry.status, windows))}

      {{:ok, _entry}, _other_registration} ->
        {:reply, {:error, :stale_reporter}, state}

      {:error, _no_reporter} ->
        {:reply, {:error, :unknown_route}, state}
    end
  end

  # A refresh result applies only to the registration it checked, and only if no newer availability arrived.
  def handle_call(
        {:refreshed, id, registration, version, status, models, generation},
        _from,
        state
      ) do
    if is_nil(generation) or generation_current?(generation) do
      {result, state} = install_refreshed(state, id, registration, version, status, models)
      {:reply, result, state}
    else
      {:reply, :discarded, state}
    end
  end

  def handle_call({:unregister_source, source}, _from, state) do
    {removed, specs} =
      Enum.reduce(state.routes, {[], []}, fn
        {id, %Entry{spec: %Spec{source: ^source} = spec}}, {ids, specs} ->
          invalidate_discovery_guard(state, id)
          {[id | ids], [spec | specs]}

        _other, acc ->
          acc
      end)

    next_state = %{
      state
      | routes: Map.drop(state.routes, removed),
        reporters: Map.drop(state.reporters, removed),
        discovery_guards: Map.drop(state.discovery_guards, removed)
    }

    if removed != [] do
      sync_route_statuses(next_state)
      discovery_changed(next_state, :registration)

      for spec <- Enum.reverse(specs) do
        {:ok, status} = Status.new({:unavailable, :unregistered, unregistered_message(spec.id)})
        publish_status(state.events, spec, status)
      end
    end

    {:reply, :ok, next_state}
  end

  def handle_call({:usage_limit_observed, selection, limit}, _from, state) do
    update_usage_limits(state, &UsageLimits.observed(&1, selection, limit))
    {:reply, :ok, state}
  end

  def handle_call({:usage_limit_lifted, selection}, _from, state) do
    update_usage_limits(state, &UsageLimits.request_succeeded(&1, selection))
    {:reply, :ok, state}
  end

  @spec generation_current?({:atomics.atomics_ref(), integer(), integer()}) :: boolean()
  defp generation_current?({generation, index, version}),
    do: :atomics.get(generation, index) == version

  @spec install_refreshed(
          state(),
          String.t(),
          reference(),
          non_neg_integer(),
          Status.t(),
          models_result()
        ) :: {refresh_result(), state()}
  defp install_refreshed(state, id, registration, version, status, models) do
    case Map.fetch(state.routes, id) do
      {:ok, %Entry{registration: ^registration, availability_version: ^version} = entry} ->
        entry = entry |> refreshed_models(models) |> Entry.availability_updated()
        state = put_status(state, entry, Status.with_availability(entry.status, status))
        {{:accepted, Map.fetch!(state.routes, id), Map.fetch!(state.discovery_guards, id)}, state}

      {:ok, %Entry{registration: ^registration, spec: spec} = entry} ->
        if discovers_models?(spec.module) do
          {:discarded, state}
        else
          {:discarded, put_route(state, refreshed_models(entry, models))}
        end

      _replaced_or_removed ->
        {:discarded, state}
    end
  end

  @spec update_usage_limits(state(), (UsageLimits.t() -> UsageLimits.t())) :: :ok
  defp update_usage_limits(state, update) do
    {revision, limits} = discovery_snapshot(state.discovery_revision)

    case update.(limits) do
      ^limits ->
        :ok

      updated ->
        :ets.insert(state.discovery_revision, {:discovery, revision + 1, updated})
        notify_discovery_changed(:result)
    end
  end

  @spec install_registration(state(), Spec.t(), [Model.t()] | :deferred, keyword(), Status.t()) ::
          {state(), Reporter.t()}
  defp install_registration(state, spec, models, config, status) do
    reporter = Reporter.issue(spec.id)

    entry =
      case models do
        :deferred -> spec |> Entry.new([], config) |> Entry.defer_models()
        models -> Entry.new(spec, models, config)
      end
      |> Entry.with_status(status)

    state =
      %{
        state
        | routes: Map.put(state.routes, spec.id, entry),
          reporters: Map.put(state.reporters, spec.id, reporter)
      }
      |> replace_discovery_guard(spec.id)

    sync_route_statuses(state)
    discovery_changed(state, :registration)
    {state, reporter}
  end

  @spec sync_route_statuses(state()) :: true
  defp sync_route_statuses(state) do
    statuses = Map.new(state.routes, fn {id, entry} -> {id, entry.status} end)

    :ets.insert(state.discovery_revision, [
      {:route_statuses, statuses},
      {:route_entries, state.routes}
    ])
  end

  @spec discovery_changed(state(), :registration | :result) :: :ok
  defp discovery_changed(state, change) do
    :ets.update_counter(state.discovery_revision, :discovery, {2, 1})
    notify_discovery_changed(change)
  end

  @spec notify_discovery_changed(:registration | :result) :: :ok
  defp notify_discovery_changed(change) do
    if Process.whereis(MingaAgent.ModelDiscovery),
      do: MingaAgent.ModelDiscovery.routes_changed(self(), change),
      else: :ok
  end

  # Publishes only real changes, so chrome re-renders when what it shows changed.
  @spec put_status(state(), Entry.t(), Status.t()) :: state()
  defp put_status(state, %Entry{status: status} = entry, status), do: put_route(state, entry)

  defp put_status(state, %Entry{spec: spec} = entry, status) do
    next_state = put_route(state, Entry.with_status(entry, status))
    publish_status(state.events, spec, status)
    next_state
  end

  @spec publish_status(Minga.Events.registry() | nil, Spec.t(), Status.t()) :: :ok
  defp publish_status(nil, _spec, _status), do: :ok

  defp publish_status(events, spec, status) do
    Minga.Events.broadcast(
      :inference_route_status_changed,
      %StatusChangedEvent{route_id: spec.id, short_name: Spec.short_name(spec), status: status},
      events
    )
  end

  @spec default_events(server()) :: Minga.Events.registry() | nil
  defp default_events(__MODULE__), do: Minga.Events.default_registry()
  defp default_events(_private_name), do: nil

  @spec refreshed_models(Entry.t(), {:ok, [Model.t()]} | {:error, term()}) :: Entry.t()
  defp refreshed_models(entry, {:ok, models}), do: Entry.with_models(entry, models)
  defp refreshed_models(entry, {:error, _kept}), do: entry

  @spec only_routes([Entry.t()], [String.t()] | nil) :: [Entry.t()]
  defp only_routes(entries, nil), do: entries
  defp only_routes(entries, ids) when is_list(ids), do: Enum.filter(entries, &(&1.spec.id in ids))

  @spec only_registration([Entry.t()], reference() | nil) :: [Entry.t()]
  defp only_registration(entries, nil), do: entries

  defp only_registration(entries, registration),
    do: Enum.filter(entries, &(&1.registration == registration))

  @spec put_route(state(), Entry.t()) :: state()
  defp put_route(state, %Entry{spec: spec} = entry) do
    previous = Map.fetch!(state.routes, spec.id)

    state =
      if previous.models != entry.models or
           previous.status.availability != entry.status.availability,
         do: replace_discovery_guard(state, spec.id),
         else: state

    next_state = %{state | routes: Map.put(state.routes, spec.id, entry)}

    if previous != entry do
      sync_route_statuses(next_state)
    end

    if previous.models != entry.models or previous.status != entry.status do
      discovery_changed(next_state, :result)
    end

    next_state
  end

  @spec replace_discovery_guard(state(), String.t()) :: state()
  defp replace_discovery_guard(state, id) do
    invalidate_discovery_guard(state, id)
    guard = :atomics.new(1, [])
    :atomics.put(guard, 1, 1)
    %{state | discovery_guards: Map.put(state.discovery_guards, id, guard)}
  end

  @spec invalidate_discovery_guard(state(), String.t()) :: :ok
  defp invalidate_discovery_guard(state, id) do
    case Map.get(state.discovery_guards, id) do
      nil -> :ok
      guard -> :atomics.put(guard, 1, 0)
    end
  end

  @spec route_classification(Spec.t(), term()) :: {Event.Error.kind(), String.t()}
  defp route_classification(spec, reason) do
    case spec.module.classify_error(reason) do
      {kind, message} when is_atom(kind) and is_binary(message) and message != "" ->
        {known_kind(kind), message}

      other ->
        classification_failed(spec, {:invalid_return, other})
    end
  rescue
    exception -> classification_failed(spec, {:exception, Exception.message(exception)})
  end

  @spec known_kind(atom()) :: Event.Error.kind()
  defp known_kind(kind) when kind in @error_kinds, do: kind
  defp known_kind(_kind), do: :provider_error

  @spec classification_failed(Spec.t(), term()) :: {Event.Error.kind(), String.t()}
  defp classification_failed(spec, failure) do
    Minga.Log.warning(
      :agent,
      "Model route #{spec.id} could not classify an error: #{MingaAgent.Redaction.format_error(failure)}"
    )

    {:provider_error,
     "#{spec.display_name} could not complete this request. Open *Messages* for details."}
  end

  @spec maybe_register_cleanup_callback(server()) :: :ok
  defp maybe_register_cleanup_callback(__MODULE__) do
    Minga.Extension.ContributionCleanup.register(
      :inference_routes,
      &__MODULE__.unregister_source/1
    )
  end

  defp maybe_register_cleanup_callback(_name), do: :ok

  @spec validate_module(module()) :: :ok | {:error, {:invalid_route_module, module()}}
  defp validate_module(module) do
    exported? =
      Code.ensure_loaded?(module) and
        Enum.all?(InferenceRoute.callbacks(), fn {fun, arity} ->
          function_exported?(module, fun, arity)
        end) and
        (discovers_models?(module) or function_exported?(module, :availability, 2))

    if exported?, do: :ok, else: {:error, {:invalid_route_module, module}}
  end

  @spec initial_models(module(), keyword()) ::
          {:ok, [Model.t()] | :deferred} | {:error, {:invalid_models, term()}}
  defp initial_models(module, config) do
    if function_exported?(module, :saved_catalog, 1),
      do: {:ok, :deferred},
      else: list_models(module, config)
  end

  @spec list_models(module(), keyword()) ::
          {:ok, [Model.t()]} | {:error, {:invalid_models, term()}}
  defp list_models(module, config) do
    case module.models(config) do
      [_first | _rest] = models -> validate_models(models)
      [] -> if discovers_models?(module), do: {:ok, []}, else: empty_model_list()
      other -> {:error, {:invalid_models, {:expected_non_empty_list, other}}}
    end
  rescue
    exception -> {:error, {:invalid_models, {:exception, Exception.message(exception)}}}
  end

  @spec discovers_models?(module()) :: boolean()
  defp discovers_models?(module), do: function_exported?(module, :discover, 2)

  @spec empty_model_list() :: {:error, {:invalid_models, {:expected_non_empty_list, []}}}
  defp empty_model_list, do: {:error, {:invalid_models, {:expected_non_empty_list, []}}}

  @spec validate_models([term()]) :: {:ok, [Model.t()]} | {:error, {:invalid_models, term()}}
  defp validate_models(models) do
    validated =
      Enum.reduce_while(models, {:ok, []}, fn model, {:ok, acc} ->
        case Model.validate(model) do
          {:ok, valid} -> {:cont, {:ok, [valid | acc]}}
          {:error, reason} -> {:halt, {:error, {:invalid_models, reason}}}
        end
      end)

    with {:ok, reversed} <- validated do
      valid = Enum.reverse(reversed)

      if length(Enum.uniq_by(valid, & &1.id)) == length(valid),
        do: {:ok, valid},
        else: {:error, {:invalid_models, :duplicate_model_id}}
    end
  end

  @typep check :: {Entry.t(), pid(), reference(), reference()}
  @typep models_result :: {:ok, [Model.t()]} | {:error, term()}

  @typep credential_fn ::
           (String.t() -> {:ok, InferenceRoute.route_credential()} | {:error, String.t()})

  @spec start_check(Entry.t(), credential_fn()) :: check()
  defp start_check(%Entry{spec: spec} = entry, credential_fn) do
    parent = self()
    tag = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        if discovers_models?(spec.module) do
          probe_catalog(entry, credential_fn, parent, tag)
        else
          probe_availability(entry, credential_fn, parent, tag)
        end
      end)

    {entry, pid, monitor, tag}
  end

  # Routes with a separate readiness check report it before running the model listing.
  @spec probe_availability(Entry.t(), credential_fn(), pid(), reference()) :: :ok
  defp probe_availability(%Entry{spec: spec, config: config}, credential_fn, parent, tag) do
    availability =
      try do
        check_with_credential(spec, credential_fn.(spec.id))
      rescue
        exception -> {:raised, Exception.message(exception)}
      end

    send(parent, {tag, :availability, availability})
    send(parent, {tag, :models, list_models(spec.module, config)})
    :ok
  end

  @spec probe_catalog(Entry.t(), credential_fn(), pid(), reference()) :: :ok
  defp probe_catalog(%Entry{spec: spec, config: config}, credential_fn, parent, tag) do
    {status, models} =
      case credential_fn.(spec.id) do
        {:ok, credential} -> spec.module.discover(config, credential)
        {:error, remedy} -> {{:unavailable, :invalid_route_credential, remedy}, :keep_models}
      end

    send(parent, {tag, :availability, {:returned, status}})
    send(parent, {tag, :models, catalog_models(models)})
    :ok
  end

  @spec catalog_models(term()) :: models_result()
  defp catalog_models(:keep_models), do: {:error, :not_listed}
  defp catalog_models(models) when is_list(models), do: validate_models(models)
  defp catalog_models(_models), do: {:error, {:invalid_models, :expected_list}}

  @spec check_with_credential(Spec.t(), term()) :: {:returned, term()}
  defp check_with_credential(spec, {:ok, credential}),
    do: {:returned, spec.module.availability(spec.id, credential)}

  defp check_with_credential(_spec, {:error, remedy}) when is_binary(remedy),
    do: {:returned, {:unavailable, :invalid_route_credential, remedy}}

  @spec await_availability(check(), integer()) :: {check(), Status.t(), :listing | :stopped}
  defp await_availability({%Entry{spec: spec}, pid, monitor, tag} = check, deadline) do
    receive do
      {^tag, :availability, result} ->
        {check, check_status(spec, result), :listing}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {check, check_status(spec, {:exited, reason}), :stopped}
    after
      remaining(deadline) ->
        stop_check(check)
        {check, check_status(spec, :timeout), :stopped}
    end
  end

  @spec await_models({check(), Status.t(), :listing | :stopped}, integer()) ::
          {Entry.t(), Status.t(), models_result()}
  defp await_models({{entry, _pid, _monitor, _tag}, status, :stopped}, _deadline),
    do: {entry, status, {:error, :not_listed}}

  defp await_models({{entry, pid, monitor, tag} = check, status, :listing}, deadline) do
    receive do
      {^tag, :models, result} ->
        Process.demonitor(monitor, [:flush])
        {entry, status, refreshed_model_list(entry.spec, result)}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {entry, status, refreshed_model_list(entry.spec, {:error, {:exited, reason}})}
    after
      remaining(deadline) ->
        stop_check(check)
        {entry, status, refreshed_model_list(entry.spec, {:error, :timeout})}
    end
  end

  @spec remaining(integer()) :: non_neg_integer()
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  @spec stop_check(check()) :: :ok
  defp stop_check({_entry, pid, monitor, tag}) do
    Process.exit(pid, :kill)
    Process.demonitor(monitor, [:flush])

    receive do
      {^tag, _phase, _late} -> :ok
    after
      0 -> :ok
    end

    receive do
      {^tag, _phase, _late} -> :ok
    after
      0 -> :ok
    end
  end

  @spec refreshed_model_list(Spec.t(), term()) :: {:ok, [Model.t()]} | {:error, term()}
  defp refreshed_model_list(_spec, {:ok, models}), do: {:ok, models}
  defp refreshed_model_list(_spec, {:error, :not_listed} = kept), do: kept

  defp refreshed_model_list(spec, {:error, reason} = kept) do
    Minga.Log.warning(
      :agent,
      "Model route #{spec.id} returned an invalid model list; keeping its previous models: #{MingaAgent.Redaction.format_error(reason)}"
    )

    kept
  end

  @spec check_status(Spec.t(), term()) :: Status.t()
  defp check_status(spec, {:returned, availability}) do
    case Status.new(availability) do
      {:ok, %Status{availability: :unknown}} -> failed_status(spec, {:invalid_return, :unknown})
      {:ok, status} -> status
      {:error, :invalid_status} -> failed_status(spec, {:invalid_return, availability})
    end
  end

  defp check_status(spec, failure), do: failed_status(spec, failure)

  @spec failed_status(Spec.t(), term()) :: Status.t()
  defp failed_status(spec, failure) do
    Minga.Log.warning(
      :agent,
      "Model route #{spec.id} availability check failed: #{MingaAgent.Redaction.format_error(failure)}"
    )

    {:ok, status} =
      Status.new(
        {:unavailable, :availability_check_failed,
         "Could not check #{spec.display_name}. Reopen /model to retry, or open *Messages* for details."}
      )

    status
  end
end
