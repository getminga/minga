defmodule MingaAgent.ModelDiscovery do
  @moduledoc """
  Owns resident model inventories and session picker snapshots. Provider probes and catalog
  processing run in independent workers; the owner only coordinates publication. Private
  resolver contexts never contribute inventory to the production context.
  """
  use GenServer

  alias MingaAgent.{
    CodexModels,
    Config,
    Credentials,
    InferenceRouteRegistry,
    ModelCandidate,
    ModelCatalog,
    ModelResolver,
    ModelSelection
  }

  alias MingaAgent.InferenceRouteRegistry.UsageLimits
  alias MingaAgent.ModelSelection.Credential.OAuth

  @table __MODULE__
  @fresh_ms 60_000
  @credential_check_ms 2_000
  @typep credential_versions :: {integer(), integer(), integer()}
  @type token :: {:atomics.atomics_ref(), credential_versions(), integer()}
  @type snapshot :: {:ok, [ModelCandidate.t()], String.t() | nil, token() | nil}
  @opaque route_admission :: %{
            owner: pid(),
            session: pid(),
            key: term(),
            generation: :atomics.atomics_ref(),
            api_version: integer(),
            registry: pid(),
            route_id: String.t(),
            registration: reference(),
            guard: :atomics.atomics_ref(),
            path: String.t() | nil,
            file_revision: term()
          }
  @typep context :: map()
  @typep state :: map()

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Begins discovery after the initial frontend frame or headless gateway is ready."
  @spec preload() :: :ok
  def preload do
    if Application.get_env(:minga, :agent_catalog_preload, true) and ensure_started() == :ok,
      do: GenServer.cast(__MODULE__, :preload),
      else: :ok
  end

  @doc "Begins shared Home discovery on demand when a user action needs it."
  @spec request_shared() :: :ok
  def request_shared do
    if ensure_started() == :ok,
      do: GenServer.cast(__MODULE__, :preload),
      else: :ok
  end

  @doc "Registers a local native session without waiting for provider discovery."
  @spec register(pid(), ModelSelection.t() | nil, keyword()) :: :ok
  def register(session, selection, opts) do
    if ensure_started() == :ok,
      do: GenServer.cast(__MODULE__, {:register, session, selection, opts}),
      else: :ok
  end

  @spec ensure_started() :: :ok | :unavailable
  defp ensure_started do
    if Process.whereis(__MODULE__) do
      :ok
    else
      case DynamicSupervisor.start_child(MingaAgent.ModelDiscovery.Supervisor, __MODULE__) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
        {:error, _reason} -> :unavailable
      end
    end
  catch
    :exit, {:noproc, _} -> :unavailable
  end

  @doc "Reads an already prepared snapshot without sending a process message."
  @spec cached(pid() | :shared) :: snapshot() | :unavailable
  def cached(session) do
    case read_snapshot(session) do
      {snapshot, _revision} -> snapshot
      :unavailable -> :unavailable
    end
  end

  @doc "Reads the shared Home model discovery snapshot without sending a process message."
  @spec cached_shared() :: snapshot() | :unavailable
  def cached_shared, do: cached(:shared)

  @doc "Returns true when shared Home discovery is starting or rebuilding in the background."
  @spec shared_loading?() :: boolean()
  def shared_loading? do
    case :ets.lookup(@table, :shared_status) do
      [{:shared_status, :loading}] ->
        true

      [{:shared_status, status}] when status in [:ready, :error] ->
        false

      [] ->
        Application.get_env(:minga, :agent_catalog_preload, true) and
          cached_shared() == :unavailable
    end
  rescue
    ArgumentError ->
      Application.get_env(:minga, :agent_catalog_preload, true)
  end

  @doc "Returns true when shared Home discovery has neither started nor settled yet."
  @spec shared_unstarted?() :: boolean()
  def shared_unstarted? do
    case :ets.lookup(@table, :shared_status) do
      [{:shared_status, _status}] -> false
      [] -> cached_shared() == :unavailable
    end
  rescue
    ArgumentError -> true
  end

  @doc "Returns true when the shared Home discovery context settled successfully."
  @spec shared_ready?() :: boolean()
  def shared_ready? do
    Process.whereis(__MODULE__) != nil and
      :ets.lookup(@table, :shared_status) == [{:shared_status, :ready}]
  rescue
    ArgumentError -> false
  end

  @doc "Returns true when shared Home discovery is running an initial probe for `route_id`."
  @spec shared_route_pending?(String.t()) :: boolean()
  def shared_route_pending?(route_id) when is_binary(route_id) do
    Process.whereis(__MODULE__) != nil and
      case :ets.lookup(@table, :shared_pending_routes) do
        [{:shared_pending_routes, ids}] -> MapSet.member?(ids, route_id)
        [] -> false
      end
  rescue
    ArgumentError -> false
  end

  @doc "Returns true when shared Home discovery is running any initial contributed route probe."
  @spec any_shared_route_pending?() :: boolean()
  def any_shared_route_pending? do
    Process.whereis(__MODULE__) != nil and
      case :ets.lookup(@table, :shared_pending_routes) do
        [{:shared_pending_routes, ids}] -> MapSet.size(ids) > 0
        [] -> false
      end
  rescue
    ArgumentError -> false
  end

  @doc "Reads the resident shared credential snapshot without touching files or messaging the discovery process."
  @spec cached_shared_credentials() :: {:ok, Credentials.Snapshot.t()} | :unavailable
  def cached_shared_credentials do
    case :ets.lookup(@table, :shared_credentials) do
      [{:shared_credentials, generation, versions, %Credentials.Snapshot{} = snapshot}] ->
        if credential_versions(generation) == versions, do: {:ok, snapshot}, else: :unavailable

      _other ->
        :unavailable
    end
  rescue
    ArgumentError -> :unavailable
  end

  @doc "Reads a terminal shared credential-read failure without touching files or blocking."
  @spec shared_credentials_error() :: {:error, String.t()} | :ok
  def shared_credentials_error do
    case :ets.lookup(@table, :shared_credentials) do
      [{:shared_credentials, generation, versions, {:error, message}}] ->
        if credential_versions(generation) == versions,
          do: {:error, message},
          else: :ok

      _other ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc "Reads a terminal shared credential or catalog build failure without blocking."
  @spec shared_terminal_error() :: {:error, String.t()} | :ok
  def shared_terminal_error do
    case shared_credentials_error() do
      {:error, _message} = error ->
        error

      :ok ->
        if Process.whereis(__MODULE__) != nil and
             :ets.lookup(@table, :shared_status) == [{:shared_status, :error}] do
          shared_build_error_message()
        else
          :ok
        end
    end
  rescue
    ArgumentError -> :ok
  end

  @spec shared_build_error_message() :: {:error, String.t()}
  defp shared_build_error_message do
    case cached_shared() do
      {:ok, _candidates, notice, _token} when is_binary(notice) and notice != "" ->
        {:error, notice}

      _other ->
        {:error, "Could not prepare available models."}
    end
  end

  @doc "Reads the resident resolution for the configured shared model string without blocking."
  @spec cached_shared_configured(String.t()) ::
          {:ok, {:ok, ModelSelection.t()} | {:error, ModelResolver.resolution_error()}}
          | :unavailable
  def cached_shared_configured(model_spec) when is_binary(model_spec) do
    case :ets.lookup(@table, :shared_configured) do
      [
        {:shared_configured, generation, versions, routes, route_version, route_guards,
         ^model_spec, result}
      ] ->
        if credential_versions(generation) == versions and
             revision_current?(routes, route_version) and
             not configured_route_stale?(result, route_guards) do
          {:ok, result}
        else
          :unavailable
        end

      _other ->
        :unavailable
    end
  rescue
    ArgumentError -> :unavailable
  end

  @spec configured_route_stale?(
          {:ok, ModelSelection.t()} | {:error, term()},
          map()
        ) :: boolean()
  defp configured_route_stale?(
         {:ok, %ModelSelection{route: %{origin: {:contributed, id, _}}}},
         guards
       ) do
    case Map.fetch(guards, id) do
      {:ok, guard} -> :atomics.get(guard, 1) == 0
      :error -> true
    end
  end

  defp configured_route_stale?(_result, _guards), do: false

  @doc "Reads a resident snapshot with its transportable authoritative revision."
  @spec remote_cached(pid()) ::
          {:ok, [ModelCandidate.t()], String.t() | nil, pos_integer()} | :unavailable
  def remote_cached(session) do
    case read_snapshot(session) do
      {{:ok, candidates, notice, _token}, revision} -> {:ok, candidates, notice, revision}
      :unavailable -> :unavailable
    end
  end

  @spec read_snapshot(pid() | :shared) :: {snapshot(), pos_integer()} | :unavailable
  defp read_snapshot(target)
       when target == :shared or (is_pid(target) and node(target) == node()) do
    case :ets.lookup(@table, target) do
      [
        {^target, generation, versions, routes, route_version, candidates, notice, validity,
         route_guards, publication}
      ] ->
        {_, oauth_version, api_version} = versions
        {_, current_oauth, current_api} = current_versions = credential_versions(generation)
        current_route = revision_value(routes)
        oauth? = oauth_version != current_oauth
        api? = api_version != current_api

        candidates =
          if oauth? or api?, do: reject_credentials(candidates, oauth?, api?), else: candidates

        case current_route_rows(candidates, route_guards, routes, route_version, current_route) do
          {rows, revision} ->
            {{:ok, rows, if(oauth?, do: nil, else: notice),
              {validity, current_versions, revision}}, publication}

          :unavailable ->
            :unavailable
        end

      [] ->
        :unavailable
    end
  rescue
    ArgumentError -> :unavailable
  end

  defp read_snapshot(_session), do: :unavailable

  # A new token must certify the facts for that revision, even before the async rebuild lands.
  @spec current_route_rows(
          [ModelCandidate.t()],
          map(),
          InferenceRouteRegistry.discovery_ref() | nil,
          non_neg_integer() | :unavailable,
          non_neg_integer() | :unavailable
        ) :: {[ModelCandidate.t()], non_neg_integer()} | :unavailable
  defp current_route_rows(_candidates, _guards, _routes, _version, :unavailable),
    do: :unavailable

  defp current_route_rows(candidates, _guards, _routes, version, version),
    do: {candidates, version}

  defp current_route_rows(candidates, guards, routes, _version, _current) do
    case InferenceRouteRegistry.discovery_snapshot(routes) do
      {revision, usage} ->
        candidates = Enum.reject(candidates, &stale_route?(&1, guards))
        {UsageLimits.reconcile(usage, candidates, DateTime.utc_now()), revision}

      :unavailable ->
        :unavailable
    end
  end

  @spec stale_route?(ModelCandidate.t(), map()) :: boolean()
  defp stale_route?(%{selection: %{route: %{origin: {:contributed, id, _}}}}, guards) do
    case Map.fetch(guards, id) do
      {:ok, guard} -> :atomics.get(guard, 1) == 0
      :error -> true
    end
  end

  defp stale_route?(_candidate, _guards), do: false

  @doc "Checks the publication token without copying resident model rows."
  @spec current?(pid() | :shared, token()) :: boolean()
  def current?(:shared, {validity, versions, route_version}) do
    Process.whereis(__MODULE__) != nil and :atomics.get(validity, 1) == 1 and
      :ets.lookup_element(@table, :shared, 8, nil) == validity and
      credential_versions(:ets.lookup_element(@table, :shared, 2)) == versions and
      revision_current?(:ets.lookup_element(@table, :shared, 4), route_version) and
      :atomics.get(validity, 1) == 1
  rescue
    ArgumentError -> false
  end

  def current?(session, {validity, versions, route_version})
      when is_pid(session) and node(session) == node() do
    Process.alive?(session) and :atomics.get(validity, 1) == 1 and
      :ets.lookup_element(@table, session, 8, nil) == validity and
      credential_versions(:ets.lookup_element(@table, session, 2)) == versions and
      revision_current?(:ets.lookup_element(@table, session, 4), route_version) and
      :atomics.get(validity, 1) == 1
  rescue
    ArgumentError -> false
  end

  def current?(_session, _validity), do: false

  @doc "Asks for a refresh only if the inventory is stale."
  @spec request(pid()) :: :ok
  def request(session), do: GenServer.cast(__MODULE__, {:request, session, false})

  @doc "Starts an asynchronous re-check for one contributed route in the shared Home context without restarting or blocking the Editor."
  @spec check_shared_route(String.t()) :: :ok
  def check_shared_route(route_id) when is_binary(route_id) do
    if ensure_started() == :ok,
      do: GenServer.cast(__MODULE__, {:check_shared_route, route_id}),
      else: :ok
  end

  @doc "Refreshes explicitly, joining any checks already running for the same generation."
  @spec retry(pid()) :: :ok
  def retry(session), do: GenServer.cast(__MODULE__, {:request, session, true})

  @spec apple_unavailable(pid()) :: :ok
  def apple_unavailable(session), do: GenServer.cast(__MODULE__, {:apple_unavailable, session})

  @doc "Waits in a calling worker for the shared Home discovery context to settle."
  @spec await_shared() :: snapshot() | :unavailable
  def await_shared do
    if ensure_started() == :ok,
      do: GenServer.call(__MODULE__, :await_shared, 30_000),
      else: :unavailable
  end

  @doc "Waits in a calling worker for the current discovery to settle."
  @spec await(pid(), ModelSelection.t() | nil, keyword()) :: snapshot() | :unavailable
  def await(session, selection, opts) do
    if ensure_started() == :ok,
      do: GenServer.call(__MODULE__, {:await, session, selection, opts}, 30_000),
      else: :unavailable
  end

  @doc "Joins or starts the selected route's check without waiting for unrelated providers."
  @spec check_route(pid(), ModelSelection.t() | nil, keyword(), String.t()) ::
          {:ok, InferenceRouteRegistry.Entry.t()} | {:error, :not_found}
  def check_route(session, selection, opts, route_id) do
    if ensure_started() == :ok,
      do: GenServer.call(__MODULE__, {:check_route, session, selection, opts, route_id}, 15_000),
      else: {:error, :not_found}
  end

  @doc "Obtains current credential and registry evidence for an exact contributed selection, without awaiting probes."
  @spec route_admission(pid(), ModelSelection.t(), keyword()) ::
          {:ok, route_admission()} | {:error, String.t()}
  def route_admission(
        session,
        %ModelSelection{route: %{origin: {:contributed, id, _}}} = selection,
        opts
      ) do
    if ensure_started() == :ok,
      do: GenServer.call(__MODULE__, {:route_admission, session, selection, opts}),
      else: refreshing_route(id)
  catch
    :exit, _reason -> refreshing_route(id)
  end

  @doc "Revalidates the original admission at commit, without calling a process or provider."
  @spec validate_route_admission(route_admission()) :: :ok | {:error, String.t()}
  def validate_route_admission(proof) do
    if proof.file_revision == file_revision(proof.path) and
         Process.whereis(__MODULE__) == proof.owner and Process.alive?(proof.session) and
         Process.alive?(proof.registry) and
         :ets.lookup_element(@table, {:generation, proof.key}, 2, nil) == proof.generation and
         :atomics.get(proof.generation, 3) == proof.api_version and
         :atomics.get(proof.guard, 1) == 1,
       do: :ok,
       else: refreshing_route(proof.route_id)
  rescue
    ArgumentError -> refreshing_route(proof.route_id)
  end

  @spec refreshing_route(String.t()) :: {:error, String.t()}
  defp refreshing_route(id),
    do: {:error, "The #{id} model route is refreshing. Try again in /model."}

  @doc "Updates only the exact session's current selection annotation."
  @spec selection_changed(pid(), ModelSelection.t() | nil) :: :ok
  def selection_changed(session, selection),
    do: GenServer.cast(__MODULE__, {:selection, session, selection})

  @doc "Invalidates only contexts reading the credential file that changed."
  @spec credential_file_changed(String.t(), :api_key | :oauth) :: :ok
  def credential_file_changed(path, kind) do
    revision = file_revision(path)
    pattern = {{:generation, :_}, :_, :_, :_}

    keys =
      for {{:generation, key}, generation, api, oauth} <- :ets.match_object(@table, pattern),
          same_file?(if(kind == :api_key, do: api, else: oauth), path, revision) do
        invalidate(generation, kind)
        key
      end

    GenServer.cast(__MODULE__, {:credential_files_changed, keys})
  rescue
    ArgumentError -> :ok
  end

  @doc "A route registry has installed a changed declaration, result, or usage limit."
  @spec routes_changed(pid(), :registration | :result) :: :ok
  def routes_changed(registry, change),
    do: GenServer.cast(__MODULE__, {:routes_changed, registry, change})

  @spec generation_current?(:atomics.atomics_ref(), integer()) :: boolean()
  defp generation_current?(generation, version), do: :atomics.get(generation, 1) == version

  @spec credential_versions(:atomics.atomics_ref()) :: credential_versions()
  defp credential_versions(generation) do
    {:atomics.get(generation, 1), :atomics.get(generation, 2), :atomics.get(generation, 3)}
  end

  @impl true
  @spec init(keyword()) :: {:ok, state()}
  def init(_opts) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    Minga.Events.subscribe(:option_changed)
    state = %{contexts: %{}, sessions: %{}, jobs: %{}, waiters: %{}, route_waiters: %{}}
    Process.send_after(self(), :credential_freshness, @credential_check_ms)

    {:ok, state}
  end

  @impl true
  def handle_cast(:preload, state) do
    ModelCatalog.preload()
    {:noreply, state |> ensure_context(:shared, []) |> refresh(:shared, false)}
  end

  def handle_cast({:register, session, selection, opts}, state) do
    {state, key} = register_session(state, session, selection, opts)
    {:noreply, refresh(state, key, false)}
  end

  def handle_cast({:selection, session, selection}, state) do
    case Map.fetch(state.sessions, session) do
      {:ok, {key, _, monitor}} ->
        state = %{state | sessions: Map.put(state.sessions, session, {key, selection, monitor})}
        {:noreply, publish_session(state, session)}

      :error ->
        {:noreply, state}
    end
  end

  def handle_cast({:request, session, force?}, state) do
    {:noreply, with_session(state, session, &refresh(&1, &2, force?))}
  end

  def handle_cast({:check_shared_route, route_id}, state) do
    state = ensure_context(state, :shared, [])
    context = Map.fetch!(state.contexts, :shared)

    next =
      case lookup_route(context, route_id) do
        {:ok, entry} -> refresh_route(state, :shared, entry)
        {:error, :not_found} -> state
      end

    {:noreply, next}
  end

  def handle_cast({:apple_unavailable, session}, state) do
    {:noreply,
     with_session(state, session, fn state, key ->
       context = Map.fetch!(state.contexts, key)
       apple_version = :atomics.add_get(context.generation, 4, 1)

       context = %{
         context
         | apple_version: apple_version,
           apple: nil,
           dirty?: running?(state, key, :build),
           candidates:
             Enum.reject(context.candidates, &(&1.selection.route.request_provider == :apple)),
           configured: clear_apple_configured(context.configured)
       }

       state
       |> put_context(key, context)
       |> start_job(key, :apple, fn -> probe_apple(context) end)
       |> publish_context(key)
     end)}
  end

  def handle_cast({:credential_files_changed, keys}, state) do
    state =
      Enum.reduce(keys, state, fn key, acc ->
        if Map.has_key?(acc.contexts, key), do: refresh(acc, key, false), else: acc
      end)

    {:noreply, state}
  end

  def handle_cast({:routes_changed, registry, change}, state) do
    state =
      Enum.reduce(state.contexts, state, fn {key, context}, acc ->
        if registry_pid(context) == registry,
          do: refresh_registry_context(acc, key, change),
          else: acc
      end)

    {:noreply, state}
  end

  @spec refresh_registry_context(state(), term(), :registration | :result) :: state()
  defp refresh_registry_context(state, key, :registration),
    do: state |> refresh_routes(key, false) |> rebuild(key)

  defp refresh_registry_context(state, key, :result), do: rebuild(state, key)

  @impl true
  def handle_call(:await_shared, from, state) do
    state = state |> ensure_context(:shared, []) |> refresh(:shared, false)

    if settled?(state, :shared) do
      {:reply, cached(:shared), state}
    else
      {:noreply,
       %{
         state
         | waiters: Map.update(state.waiters, :shared, [{:shared, from}], &[{:shared, from} | &1])
       }}
    end
  end

  def handle_call({:await, session, selection, opts}, from, state) do
    {state, key} = register_session(state, session, selection, opts)
    state = refresh(state, key, false)

    if settled?(state, key) do
      {:reply, cached(session), state}
    else
      {:noreply,
       %{
         state
         | waiters: Map.update(state.waiters, key, [{session, from}], &[{session, from} | &1])
       }}
    end
  end

  def handle_call({:check_route, session, selection, opts, id}, from, state) do
    {state, key} = register_session(state, session, selection, opts)
    state = refresh(state, key, false)
    context = Map.fetch!(state.contexts, key)

    case lookup_route(context, id) do
      {:ok, entry} ->
        operation = {:route, id, entry.registration}
        job = {key, operation, job_version(context, operation)}
        state = refresh_route(state, key, entry)

        {:noreply,
         %{state | route_waiters: Map.update(state.route_waiters, job, [from], &[from | &1])}}

      {:error, :not_found} ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:route_admission, session, selection, opts}, _from, state) do
    {state, key} = register_session(state, session, nil, opts)
    state = refresh(state, key, false)
    {state, result} = admit_route(state, key, session, selection)
    {:reply, result, state}
  end

  @spec admit_route(state(), term(), pid(), ModelSelection.t()) ::
          {state(), {:ok, route_admission()} | {:error, String.t()}}
  defp admit_route(
         state,
         key,
         session,
         %ModelSelection{route: %{origin: {:contributed, id, _}}} = selection
       ) do
    context = Map.fetch!(state.contexts, key)
    {path, _} = context.paths
    {previous, _} = context.file_revisions
    revision = file_revision(path)

    state =
      if changed_revision?(previous, revision) do
        invalidate(context.generation, :api_key)
        reset_credentials(state, key)
      else
        state
      end

    context = Map.fetch!(state.contexts, key)
    registry = registry_pid(context)

    case guarded_route(registry, id) do
      {:ok, entry, guard} ->
        operation = {:route, id, entry.registration}

        cond do
          :atomics.get(context.generation, 3) != context.api_version ->
            {refresh(state, key, false), refreshing_route(id)}

          not route_verified?(context, operation, guard, revision) ->
            {refresh_route(state, key, entry), refreshing_route(id)}

          match?({:unavailable, _, _}, entry.status.availability) ->
            {:unavailable, _, remedy} = entry.status.availability
            {state, {:error, remedy}}

          entry.status.availability == :unknown ->
            {refresh_route(state, key, entry), refreshing_route(id)}

          true ->
            {state,
             build_route_admission(
               context,
               key,
               session,
               selection,
               {registry, entry, guard},
               revision
             )}
        end

      {:error, :not_found} ->
        {state, {:error, InferenceRouteRegistry.unregistered_message(id)}}
    end
  end

  @spec build_route_admission(
          context(),
          term(),
          pid(),
          ModelSelection.t(),
          {pid(), InferenceRouteRegistry.Entry.t(), :atomics.atomics_ref()},
          term()
        ) ::
          {:ok, route_admission()} | {:error, String.t()}
  defp build_route_admission(context, key, session, selection, {registry, entry, guard}, revision) do
    {path, _} = context.paths

    proof = %{
      owner: self(),
      session: session,
      key: key,
      generation: context.generation,
      api_version: context.api_version,
      registry: registry,
      route_id: entry.spec.id,
      registration: entry.registration,
      guard: guard,
      path: path,
      file_revision: revision
    }

    with :ok <- ModelResolver.validate_contributed_selection(selection, entry),
         :ok <- validate_route_admission(proof) do
      {:ok, proof}
    end
  end

  @spec route_verified?(context(), term(), :atomics.atomics_ref(), term()) :: boolean()
  defp route_verified?(%{paths: {nil, _}}, _operation, _guard, _revision), do: true

  defp route_verified?(context, operation, guard, revision),
    do: Map.get(context.verified_routes, operation) == {guard, revision}

  @impl true
  def handle_info({:minga_event, :option_changed, %{name: name}}, state)
      when name in [
             :agent_model,
             :agent_thinking_level,
             :agent_model_favorites,
             :agent_models,
             :agent_max_tokens
           ] do
    {:noreply,
     if(Map.has_key?(state.contexts, :shared), do: rebuild(state, :shared), else: state)}
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    case Map.pop(state.jobs, ref) do
      {nil, _} ->
        {:noreply, state}

      {{key, operation, version}, jobs} ->
        Process.demonitor(ref, [:flush])
        state = %{state | jobs: jobs}

        {:noreply,
         state
         |> accept(key, operation, version, result)
         |> tap_sync_shared_status(key)
         |> reply_route_waiters({key, operation, version})
         |> reply_waiters(key)}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.pop(state.jobs, ref) do
      {nil, _} ->
        {:noreply, remove_session(state, pid, ref)}

      {{key, operation, version}, jobs} ->
        state = %{state | jobs: jobs}

        {:noreply,
         state
         |> accept(key, operation, version, {:error, :request_failed})
         |> tap_sync_shared_status(key)
         |> reply_route_waiters({key, operation, version})
         |> reply_waiters(key)}
    end
  end

  def handle_info({:probe_timeout, ref, pid}, state) do
    if Map.has_key?(state.jobs, ref), do: Process.exit(pid, :kill)
    {:noreply, state}
  end

  def handle_info(:credential_freshness, state) do
    state = Enum.reduce(state.contexts, state, &check_credential_files/2)

    Process.send_after(self(), :credential_freshness, @credential_check_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @spec check_credential_files({term(), context()}, state()) :: state()
  defp check_credential_files({_key, %{paths: {nil, nil}}}, state), do: state

  defp check_credential_files({key, %{paths: paths}}, state),
    do: start_job(state, key, :files, fn -> {:files, file_revisions(paths)} end)

  @spec register_session(state(), pid(), ModelSelection.t() | nil, keyword()) :: {state(), term()}
  defp register_session(state, session, selection, opts) do
    case Map.fetch(state.sessions, session) do
      {:ok, {key, _, _}} ->
        {state, key}

      :error ->
        key = context_key(session, opts)
        state = ensure_context(state, key, opts)

        state = %{
          state
          | sessions: Map.put(state.sessions, session, {key, selection, Process.monitor(session)})
        }

        {publish_session(state, session), key}
    end
  end

  @spec context_key(pid(), keyword()) :: term()
  defp context_key(_session, []), do: :shared
  defp context_key(session, opts), do: {:private, Keyword.get(opts, :context_id, session)}

  @spec ensure_context(state(), term(), keyword()) :: state()
  defp ensure_context(state, key, opts) do
    if Map.has_key?(state.contexts, key) do
      state
    else
      generation = :atomics.new(4, [])
      {api_path, oauth_path} = credential_paths(key, opts)

      :ets.insert(
        @table,
        {{:generation, key}, generation, api_path, oauth_path}
      )

      context = %{
        key: key,
        opts: opts,
        paths: {api_path, oauth_path},
        file_revisions: {:unread, :unread},
        generation: generation,
        version: 0,
        oauth_version: 0,
        api_version: 0,
        apple_version: 0,
        build_apple_version: 0,
        snapshot: nil,
        oauth_ref: nil,
        codex: {:error, :not_loaded},
        apple: nil,
        candidates: [],
        configured: nil,
        notice: nil,
        refreshed: nil,
        routes: MapSet.new(),
        verified_routes: %{},
        route_guards: %{},
        dirty?: false,
        ready?: false,
        build_failed?: false,
        credentials_failed?: false,
        route_revision: route_revision(opts),
        route_version: 0,
        build_route_version: 0
      }

      state = put_context(state, key, context)
      sync_shared_status(state, key)
      state
    end
  end

  @spec refresh(state(), term(), boolean()) :: state()
  defp refresh(state, key, force?) do
    context = Map.fetch!(state.contexts, key)

    state =
      if generation_current?(context.generation, context.version) and
           not revision_current?(context.route_revision, context.route_version) and
           not is_nil(context.snapshot),
         do: state |> refresh_routes(key, false) |> rebuild(key),
         else: state

    cond do
      not generation_current?(context.generation, context.version) ->
        reset_credentials(state, key)

      running?(state, key, :credentials) ->
        state

      force? or is_nil(context.refreshed) or
          System.monotonic_time(:millisecond) - context.refreshed >= @fresh_ms ->
        start_job(state, key, :credentials, fn -> snapshot(context) end)

      true ->
        state
    end
  end

  @spec reset_credentials(state(), term()) :: state()
  defp reset_credentials(state, key) do
    context = Map.fetch!(state.contexts, key)
    version = :atomics.get(context.generation, 1)
    oauth_version = :atomics.get(context.generation, 2)
    api_version = :atomics.get(context.generation, 3)
    oauth_changed? = oauth_version != context.oauth_version
    api_changed? = api_version != context.api_version
    candidates = reject_credentials(context.candidates, oauth_changed?, api_changed?)
    {api_revision, oauth_revision} = context.file_revisions

    context = %{
      context
      | version: version,
        oauth_version: oauth_version,
        api_version: api_version,
        snapshot: nil,
        file_revisions:
          {if(api_changed?, do: :unread, else: api_revision),
           if(oauth_changed?, do: :unread, else: oauth_revision)},
        codex: if(oauth_changed?, do: {:error, :not_loaded}, else: context.codex),
        oauth_ref: if(oauth_changed?, do: nil, else: context.oauth_ref),
        candidates: candidates,
        configured: nil,
        refreshed: nil,
        routes: if(api_changed?, do: MapSet.new(), else: context.routes),
        verified_routes: if(api_changed?, do: %{}, else: context.verified_routes),
        dirty?: false,
        ready?: false,
        credentials_failed?: false,
        notice: if(oauth_changed?, do: nil, else: context.notice)
    }

    if key == :shared, do: :ets.delete(@table, :shared_credentials)

    state = state |> put_context(key, context) |> publish_context(key)
    sync_shared_status(state, key)
    start_job(state, key, :credentials, fn -> snapshot(context) end)
  end

  @spec reject_credentials([ModelCandidate.t()], boolean(), boolean()) :: [ModelCandidate.t()]
  defp reject_credentials(candidates, oauth?, api?) do
    Enum.reject(candidates, fn
      %{selection: %{credential: %ModelSelection.Credential.OAuth{}}} -> oauth?
      %{selection: %{credential: %ModelSelection.Credential.ApiKey{}}} -> api?
      %{selection: %{credential: %ModelSelection.Credential.RouteOwned{}}} -> api?
      _ -> false
    end)
  end

  @spec snapshot(context()) :: {Credentials.Snapshot.t(), tuple(), tuple()}
  defp snapshot(context) do
    before = file_revisions(context.paths)

    snapshot =
      case Keyword.get(context.opts, :snapshot_fn) do
        nil -> Credentials.snapshot(credential_opts(context))
        fun -> fun.()
      end

    {snapshot, before, file_revisions(context.paths)}
  end

  @spec accept(state(), term(), term(), {:atomics.atomics_ref(), integer(), integer()}, term()) ::
          state()
  defp accept(state, key, operation, version, result) do
    case Map.fetch(state.contexts, key) do
      {:ok, context} ->
        {_generation, index, expected} = version

        if job_version(context, operation) == version and
             :atomics.get(context.generation, index) == expected,
           do: install(state, key, context, operation, result),
           else: state

      _ ->
        state
    end
  end

  @spec install(state(), term(), context(), term(), term()) :: state()
  defp install(state, key, context, :files, {:files, revisions}) do
    if invalidate_changed_files(context, context.file_revisions, revisions),
      do: reset_credentials(state, key),
      else: state
  end

  defp install(state, _key, _context, :files, _error), do: state

  defp install(
         state,
         key,
         context,
         :credentials,
         {%Credentials.Snapshot{} = snapshot, before, revisions}
       ) do
    changed? = invalidate_changed_files(context, [before, context.file_revisions], revisions)

    cond do
      changed? ->
        reset_credentials(state, key)

      context.snapshot && context.oauth_ref != snapshot.oauth_ref ->
        invalidate(context.generation, :oauth)
        reset_credentials(state, key)

      true ->
        install_snapshot(state, key, context, snapshot, revisions)
    end
  end

  defp install(state, key, context, :credentials, _error) do
    message = "Could not read model credentials."

    if key == :shared do
      versions = {context.version, context.oauth_version, context.api_version}
      :ets.insert(@table, {:shared_credentials, context.generation, versions, {:error, message}})
    end

    configured =
      if key == :shared do
        resolve_terminal_configured(context, message)
      else
        context.configured
      end

    context = %{
      context
      | snapshot: nil,
        dirty?: false,
        refreshed: System.monotonic_time(:millisecond),
        ready?: true,
        credentials_failed?: true,
        candidates: reject_credentials(context.candidates, true, true),
        configured: configured,
        notice: message,
        route_version: revision_value(context.route_revision)
    }

    state |> put_context(key, context) |> publish_context(key)
  end

  defp install(state, key, context, :codex, {:inventory, result, revision}) do
    {_, expected} = context.file_revisions

    if changed_revision?(expected, revision) do
      invalidate(context.generation, :oauth)
      reset_credentials(state, key)
    else
      state |> put_context(key, %{context | codex: result}) |> rebuild(key)
    end
  end

  defp install(state, key, context, :codex, error),
    do: state |> put_context(key, %{context | codex: error}) |> rebuild(key)

  defp install(state, key, context, :apple, result),
    do: state |> put_context(key, %{context | apple: result}) |> rebuild(key)

  defp install(
         state,
         key,
         context,
         {:route, id, registration} = operation,
         {revision, [{:accepted, %{registration: registration} = accepted, guard}]}
       ) do
    {path, _} = context.paths
    registry = registry_pid(context)

    case guarded_route(registry, id) do
      {:ok, %{registration: ^registration, availability_version: version}, ^guard}
      when version == accepted.availability_version ->
        if revision == file_revision(path) do
          state
          |> put_context(key, %{
            context
            | verified_routes: Map.put(context.verified_routes, operation, {guard, revision})
          })
          |> rebuild(key)
        else
          invalidate(context.generation, :api_key)
          reset_credentials(state, key)
        end

      _superseded ->
        state
    end
  end

  defp install(state, _key, _context, {:route, _id, _registration}, _result), do: state

  defp install(
         state,
         key,
         context,
         :build,
         {candidates, notice, route_version, route_guards, configured}
       )
       when is_list(candidates) do
    cond do
      Map.get(context, :credentials_failed?, false) or is_nil(context.snapshot) ->
        state

      context.dirty? or not revision_current?(context.route_revision, route_version) or
          Map.get(context, :build_apple_version, context.apple_version) != context.apple_version ->
        rebuild(state, key)

      true ->
        state
        |> put_context(key, %{
          context
          | candidates: candidates,
            configured: configured,
            notice: notice,
            route_version: route_version,
            route_guards: route_guards,
            ready?: true,
            build_failed?: false
        })
        |> publish_context(key)
    end
  end

  defp install(state, key, context, :build, _error) do
    cond do
      Map.get(context, :credentials_failed?, false) or is_nil(context.snapshot) ->
        state

      context.dirty? or
        not revision_current?(
          context.route_revision,
          Map.get(context, :build_route_version, context.route_version)
        ) or
          Map.get(context, :build_apple_version, context.apple_version) != context.apple_version ->
        rebuild(state, key)

      true ->
        message = "Could not prepare available models."

        configured =
          if key == :shared do
            resolve_terminal_configured(context, message)
          else
            nil
          end

        context = %{
          context
          | candidates: [],
            configured: configured,
            notice: message,
            route_version: revision_value(context.route_revision),
            dirty?: false,
            ready?: true,
            build_failed?: true
        }

        state |> put_context(key, context) |> publish_context(key)
    end
  end

  @spec install_snapshot(state(), term(), context(), Credentials.Snapshot.t(), tuple()) :: state()
  defp install_snapshot(state, key, context, snapshot, revisions) do
    refresh? = not is_nil(context.refreshed)

    codex =
      if context.oauth_ref == snapshot.oauth_ref, do: context.codex, else: {:error, :not_loaded}

    context = %{
      context
      | snapshot: snapshot,
        file_revisions: revisions,
        oauth_ref: snapshot.oauth_ref,
        codex: codex,
        credentials_failed?: false,
        refreshed: System.monotonic_time(:millisecond)
    }

    if key == :shared do
      versions = {context.version, context.oauth_version, context.api_version}
      :ets.insert(@table, {:shared_credentials, context.generation, versions, snapshot})

      if :ets.lookup(@table, :shared) == [] do
        broadcast_shared_change(context)
      end
    end

    state = put_context(state, key, context)

    state =
      if snapshot.oauth_ref && probe_codex?(context) &&
           (refresh? or codex == {:error, :not_loaded}),
         do: start_job(state, key, :codex, fn -> fetch_codex(context, snapshot.oauth_ref) end),
         else: state

    state =
      if refresh? or is_nil(context.apple),
        do: start_job(state, key, :apple, fn -> probe_apple(context) end),
        else: state

    state |> refresh_routes(key, refresh?) |> rebuild(key)
  end

  @spec probe_codex?(context()) :: boolean()
  defp probe_codex?(context) do
    Keyword.has_key?(resolver_opts(context), :codex_fetch_fn) or
      Keyword.has_key?(credential_opts(context), :plug) or
      Application.get_env(:minga, :agent_model_discovery_network, true)
  end

  @spec fetch_codex(context(), ModelSelection.Credential.OAuth.t()) ::
          {:inventory, CodexModels.result(), term()}
  defp fetch_codex(context, credential) do
    fetch = Keyword.get(resolver_opts(context), :codex_fetch_fn, &CodexModels.fetch/2)
    result = fetch.(credential, credential_opts(context))
    {_, oauth_path} = context.paths
    {:inventory, result, file_revision(oauth_path)}
  end

  @spec probe_apple(context()) :: ModelResolver.apple_availability()
  defp probe_apple(context) do
    opts = resolver_opts(context)

    if Keyword.has_key?(opts, :apple_availability_fn) or
         Application.get_env(:minga, :agent_model_discovery_network, true) do
      ModelResolver.apple_availability(opts)
    else
      {:error, :unsupported}
    end
  end

  @spec refresh_routes(state(), term(), boolean()) :: state()
  defp refresh_routes(state, key, force?) do
    context = Map.fetch!(state.contexts, key)
    registry = registry(context)

    entries =
      if is_pid(registry_pid(context)) and
           (key == :shared or Keyword.has_key?(resolver_opts(context), :inference_routes)),
         do: list_routes(registry),
         else: []

    active = MapSet.new(entries, &{:route, &1.spec.id, &1.registration})

    state =
      put_context(state, key, %{
        context
        | routes: MapSet.intersection(context.routes, active),
          verified_routes: Map.take(context.verified_routes, MapSet.to_list(active))
      })

    Enum.reduce(entries, state, fn entry, acc ->
      op = {:route, entry.spec.id, entry.registration}

      if force? or not MapSet.member?(context.routes, op),
        do: refresh_route(acc, key, entry),
        else: acc
    end)
  end

  @spec refresh_route(state(), term(), InferenceRouteRegistry.Entry.t()) :: state()
  defp refresh_route(state, key, entry) do
    context = Map.fetch!(state.contexts, key)
    op = {:route, entry.spec.id, entry.registration}

    state =
      start_job(state, key, op, fn ->
        {api_path, _} = context.paths
        before = file_revision(api_path)

        result =
          InferenceRouteRegistry.refresh_availability_results(registry(context),
            route_ids: [entry.spec.id],
            registration: entry.registration,
            generation: {context.generation, 3, context.api_version},
            generation_check: fn ->
              cond do
                :atomics.get(context.generation, 3) != context.api_version ->
                  false

                changed_revision?(before, file_revision(api_path)) ->
                  invalidate_probe_generation(context, key)
                  false

                true ->
                  true
              end
            end,
            route_credential_fn: fn id ->
              case Credentials.route_credential(id, credential_opts(context)) do
                {:ok, credential} -> {:ok, credential}
                {:error, {:route_unavailable, remedy}} -> {:error, remedy}
              end
            end
          )

        {before, result}
      end)

    put_context(state, key, %{context | routes: MapSet.put(context.routes, op)})
  end

  # An obsolete probe must not invalidate the newer generation that superseded it.
  @spec invalidate_probe_generation(context(), term()) :: :ok
  defp invalidate_probe_generation(context, key) do
    case :atomics.compare_exchange(
           context.generation,
           3,
           context.api_version,
           context.api_version + 1
         ) do
      :ok ->
        :atomics.add(context.generation, 1, 1)
        GenServer.cast(__MODULE__, {:credential_files_changed, [key]})

      _superseded ->
        :ok
    end
  end

  @spec reply_route_waiters(state(), term()) :: state()
  defp reply_route_waiters(state, {key, {:route, _, _} = operation, version} = job) do
    case Map.pop(state.route_waiters, job) do
      {nil, _} ->
        state

      {waiters, remaining} ->
        result = route_waiter_result(state, key, operation, version)

        Enum.each(waiters, &GenServer.reply(&1, result))
        %{state | route_waiters: remaining}
    end
  end

  defp reply_route_waiters(state, _job), do: state

  @spec route_waiter_result(state(), term(), term(), tuple()) ::
          {:ok, InferenceRouteRegistry.Entry.t()} | {:error, :not_found}
  defp route_waiter_result(
         state,
         key,
         {:route, id, registration} = operation,
         {_generation, index, expected} = version
       ) do
    with {:ok, context} <- Map.fetch(state.contexts, key),
         ^version <- job_version(context, operation),
         :ok <-
           if(:atomics.get(context.generation, index) == expected, do: :ok, else: :superseded),
         {:ok, %{registration: ^registration} = entry} <- lookup_route(context, id) do
      {:ok, entry}
    else
      _superseded -> {:error, :not_found}
    end
  end

  @spec rebuild(state(), term()) :: state()
  defp rebuild(state, key) do
    context = Map.fetch!(state.contexts, key)

    cond do
      key == :shared and Map.get(context, :credentials_failed?, false) ->
        configured = resolve_terminal_configured(context, "Could not read model credentials.")
        state |> put_context(key, %{context | configured: configured}) |> publish_context(key)

      is_nil(context.snapshot) ->
        state

      running?(state, key, :build) ->
        state = put_context(state, key, %{context | dirty?: true})
        sync_shared_status(state, key)
        state

      true ->
        updated_context = %{
          context
          | dirty?: false,
            build_route_version: revision_value(context.route_revision),
            build_apple_version: context.apple_version
        }

        state = put_context(state, key, updated_context)
        start_job(state, key, :build, fn -> build(updated_context) end)
    end
  end

  @spec build(context()) ::
          {[ModelCandidate.t()], String.t() | nil, non_neg_integer() | :unavailable, map(),
           {String.t(), {:ok, ModelSelection.t()} | {:error, ModelResolver.resolution_error()}}
           | nil}
  defp build(context) do
    route_version = revision_value(context.route_revision)

    route_guards =
      if registry_pid(context),
        do: InferenceRouteRegistry.discovery_guards(registry(context)),
        else: %{}

    opts = resolver_opts(context)
    if not Keyword.has_key?(opts, :models), do: ModelCatalog.load()

    opts =
      Keyword.put_new_lazy(opts, :config, fn ->
        Keyword.get_lazy(context.opts, :config, &Config.resolve/0)
      end)

    candidates =
      ModelResolver.candidates(
        Keyword.merge(opts,
          credential_snapshot: context.snapshot,
          codex_models: context.codex,
          apple_discovery: context.apple
        )
      )

    candidates =
      case context.paths do
        {nil, _} ->
          candidates

        {_path, _} ->
          verified =
            Map.new(context.verified_routes, fn {{:route, id, _}, {guard, _}} -> {id, guard} end)

          Enum.reject(candidates, fn
            %{selection: %{route: %{origin: {:contributed, id, _}}}} ->
              not Map.has_key?(verified, id) or Map.get(verified, id) != Map.get(route_guards, id)

            _ ->
              false
          end)
      end

    usage =
      if registry_pid(context),
        do: InferenceRouteRegistry.usage_limits(registry(context)),
        else: UsageLimits.new()

    notice =
      case {context.snapshot.oauth_ref, context.codex} do
        {nil, _} -> nil
        {_, {:error, reason}} -> CodexModels.message(reason)
        _ -> nil
      end

    configured =
      if context.key == :shared do
        resolve_shared_configured(opts, context)
      else
        nil
      end

    {UsageLimits.annotate(usage, candidates, DateTime.utc_now()), notice, route_version,
     route_guards, configured}
  end

  @spec resolve_terminal_configured(context(), String.t()) ::
          {String.t(), {:error, ModelResolver.resolution_error()}} | nil
  defp resolve_terminal_configured(context, message) do
    opts = resolver_opts(context)
    config = Keyword.get_lazy(opts, :config, &Config.resolve/0)

    if is_binary(config.model) and config.model != "" and
         config.model != Config.unconfigured_model() do
      {config.model, {:error, {:route_unavailable, message}}}
    else
      nil
    end
  end

  @spec resolve_shared_configured(keyword(), context()) ::
          {String.t(), {:ok, ModelSelection.t()} | {:error, ModelResolver.resolution_error()}}
          | nil
  defp resolve_shared_configured(_opts, %{apple: nil}), do: nil

  defp resolve_shared_configured(opts, context) do
    config = Keyword.fetch!(opts, :config)

    if is_binary(config.model) and config.model != "" and
         config.model != Config.unconfigured_model() do
      resolve_opts =
        Keyword.merge(opts,
          credential_snapshot: context.snapshot,
          codex_models: context.codex,
          require_apple_ready: true,
          apple_selection_readiness: context.apple
        )

      case resolve_configured_result(config, resolve_opts, context) do
        :pending -> nil
        result -> {config.model, result}
      end
    else
      nil
    end
  end

  @spec resolve_configured_result(Config.t(), keyword(), context()) ::
          {:ok, ModelSelection.t()} | {:error, ModelResolver.resolution_error()} | :pending
  defp resolve_configured_result(config, resolve_opts, context) do
    case ModelResolver.resolve(config.model, resolve_opts) do
      {:ok, selection} ->
        validate_codex_selection(selection, config, context)

      {:error, _reason} = error ->
        if codex_inventory_pending?(context), do: :pending, else: error
    end
  end

  @spec validate_codex_selection(ModelSelection.t(), Config.t(), context()) ::
          {:ok, ModelSelection.t()} | {:error, ModelResolver.resolution_error()} | :pending
  defp validate_codex_selection(
         %ModelSelection{credential: %OAuth{} = credential} = selection,
         config,
         context
       ) do
    case context.codex do
      {:ok, inventory} ->
        if CodexModels.permits?(
             inventory,
             credential,
             selection.route.execution.provider_model_id
           ) do
          {:ok, apply_shared_configured_thinking(selection, config)}
        else
          {:error,
           {:route_unavailable,
            "This Codex account does not offer #{selection.route.display_name}. Choose another model in /model."}}
        end

      {:error, :not_loaded} ->
        if probe_codex?(context),
          do: :pending,
          else: {:error, {:route_unavailable, CodexModels.message(:not_loaded)}}

      {:error, reason} ->
        {:error, {:route_unavailable, CodexModels.message(reason)}}
    end
  end

  defp validate_codex_selection(%ModelSelection{} = selection, config, _context) do
    {:ok, apply_shared_configured_thinking(selection, config)}
  end

  @spec codex_inventory_pending?(context()) :: boolean()
  defp codex_inventory_pending?(context) do
    not is_nil(context.snapshot) and
      not is_nil(context.snapshot.oauth_ref) and
      context.codex == {:error, :not_loaded} and
      probe_codex?(context)
  end

  @spec apply_shared_configured_thinking(ModelSelection.t(), Config.t()) :: ModelSelection.t()
  defp apply_shared_configured_thinking(selection, _config) do
    level = Config.configured_thinking_level(Minga.Config.Options)

    if is_binary(level) and level in selection.policy.reasoning.options do
      case ModelSelection.with_reasoning(selection, level) do
        {:ok, updated} -> updated
        {:error, _reason} -> selection
      end
    else
      selection
    end
  rescue
    ArgumentError -> selection
  catch
    :exit, _reason -> selection
  end

  @spec publish_context(state(), term()) :: state()
  defp publish_context(state, :shared) do
    settled_transition? = sync_shared_status(state, :shared)
    context = Map.fetch!(state.contexts, :shared)
    configured_changed? = write_shared_configured(context)

    broadcasted? =
      write_snapshot(:shared, context, context.candidates, session_notice(context, nil))

    if (configured_changed? or settled_transition?) and not broadcasted? do
      broadcast_shared_change(context)
    end

    publish_registered_sessions(state, :shared)
  end

  defp publish_context(state, key), do: publish_registered_sessions(state, key)

  @spec write_shared_configured(context()) :: boolean()
  defp write_shared_configured(%{configured: {model_spec, result}} = context) do
    versions = {context.version, context.oauth_version, context.api_version}

    row =
      {:shared_configured, context.generation, versions, context.route_revision,
       context.route_version, context.route_guards, model_spec, result}

    existing = :ets.lookup(@table, :shared_configured)
    :ets.insert(@table, row)
    existing != [row]
  end

  defp write_shared_configured(_context) do
    existing = :ets.lookup(@table, :shared_configured)
    :ets.delete(@table, :shared_configured)
    existing != []
  end

  @spec publish_registered_sessions(state(), term()) :: state()
  defp publish_registered_sessions(state, key) do
    Enum.reduce(state.sessions, state, fn
      {session, {^key, _, _}}, acc -> publish_session(acc, session)
      _, acc -> acc
    end)
  end

  @spec publish_session(state(), pid()) :: state()
  defp publish_session(state, session) do
    {key, selection, _} = Map.fetch!(state.sessions, session)
    context = Map.fetch!(state.contexts, key)
    selected = if selection, do: ModelSelection.id(selection)

    {current, remaining} =
      Enum.split_with(context.candidates, &(ModelSelection.id(&1.selection) == selected))

    candidates = Enum.map(current, &%{&1 | current: true}) ++ remaining

    notice = session_notice(context, selection)
    _ = write_snapshot(session, context, candidates, notice)
    state
  end

  @spec session_notice(context(), ModelSelection.t() | nil) :: String.t() | nil
  defp session_notice(context, selection) do
    apple_notice =
      case {context.apple, selection} do
        {{:error, reason}, %ModelSelection{route: %{request_provider: :apple}}} ->
          ModelResolver.apple_unavailable_message(reason)

        {{:error, reason}, _} when reason not in [:unsupported, :helper_missing] ->
          ModelResolver.apple_unavailable_message(reason)

        _ ->
          nil
      end

    case Enum.reject([context.notice, apple_notice], &is_nil/1) do
      [] -> nil
      notices -> Enum.join(notices, " ")
    end
  end

  @spec write_snapshot(pid() | :shared, context(), [ModelCandidate.t()], String.t() | nil) ::
          boolean()
  defp write_snapshot(target, context, candidates, notice) do
    versions = {context.version, context.oauth_version, context.api_version}

    case :ets.lookup(@table, target) do
      [{^target, _, ^versions, _, route_version, ^candidates, ^notice, validity, _, publication}]
      when route_version == context.route_version ->
        :ets.insert(
          @table,
          {target, context.generation, versions, context.route_revision, context.route_version,
           candidates, notice, validity, context.route_guards, publication}
        )

        false

      old ->
        for {^target, _, _, _, _, _, _, validity, _, _} <- old, do: :atomics.put(validity, 1, 0)
        validity = :atomics.new(1, [])
        :atomics.put(validity, 1, 1)
        publication = System.unique_integer([:positive, :monotonic])

        :ets.insert(
          @table,
          {target, context.generation, versions, context.route_revision, context.route_version,
           candidates, notice, validity, context.route_guards, publication}
        )

        if old == [] and candidates == [] and is_nil(notice) do
          false
        else
          broadcast_snapshot_change(target, context, publication)
          true
        end
    end
  end

  @spec broadcast_snapshot_change(pid() | :shared, context(), pos_integer()) :: :ok
  defp broadcast_snapshot_change(:shared, context, _publication),
    do: broadcast_shared_change(context)

  defp broadcast_snapshot_change(session, context, publication) do
    events = Keyword.get(context.opts, :events_registry, Minga.Events.default_registry())
    Minga.Events.broadcast(:agent_model_discovery_changed, %{session: session}, events)
    send(session, {:model_discovery_updated, publication})
    :ok
  end

  @spec broadcast_shared_change(context()) :: :ok
  defp broadcast_shared_change(context) do
    events = Keyword.get(context.opts, :events_registry, Minga.Events.default_registry())
    Minga.Events.broadcast(:agent_shared_model_discovery_changed, %{}, events)
  end

  @spec start_job(state(), term(), term(), (-> term())) :: state()
  defp start_job(state, key, operation, fun) do
    if running?(state, key, operation) do
      state
    else
      task =
        Task.Supervisor.async_nolink(Minga.Eval.TaskSupervisor, fn ->
          Process.flag(:priority, :low)
          fun.()
        end)

      if operation in [:codex, :apple, :credentials, :files],
        do: Process.send_after(self(), {:probe_timeout, task.ref, task.pid}, 15_000)

      context = Map.fetch!(state.contexts, key)

      next = %{
        state
        | jobs: Map.put(state.jobs, task.ref, {key, operation, job_version(context, operation)})
      }

      sync_shared_status(next, key)
      next
    end
  end

  @spec tap_sync_shared_status(state(), term()) :: state()
  defp tap_sync_shared_status(state, :shared) do
    if sync_shared_status(state, :shared) do
      broadcast_shared_change(Map.fetch!(state.contexts, :shared))
    end

    state
  end

  defp tap_sync_shared_status(state, _key), do: state

  @spec sync_shared_status(state(), term()) :: boolean()
  defp sync_shared_status(state, :shared) do
    case Map.fetch(state.contexts, :shared) do
      {:ok, context} ->
        previous_status = :ets.lookup(@table, :shared_status)
        pending_route_ids = initial_pending_route_ids(state, context)

        status =
          cond do
            shared_loading_context?(state, context, pending_route_ids) -> :loading
            Map.get(context, :build_failed?, false) -> :error
            true -> :ready
          end

        :ets.insert(@table, [
          {:shared_status, status},
          {:shared_pending_routes, pending_route_ids}
        ])

        previous_status != [{:shared_status, status}] and status in [:ready, :error]

      :error ->
        false
    end
  end

  defp sync_shared_status(_state, _key), do: false

  @spec clear_apple_configured(
          {String.t(), {:ok, ModelSelection.t()} | {:error, ModelResolver.resolution_error()}}
          | nil
        ) ::
          {String.t(), {:ok, ModelSelection.t()} | {:error, ModelResolver.resolution_error()}}
          | nil
  defp clear_apple_configured(
         {_spec, {:ok, %ModelSelection{route: %{request_provider: :apple}}}}
       ),
       do: nil

  defp clear_apple_configured({"apple:" <> _rest, _result}), do: nil
  defp clear_apple_configured(other), do: other

  @spec shared_loading_context?(state(), context(), MapSet.t(String.t())) :: boolean()
  defp shared_loading_context?(state, context, pending_route_ids) do
    not context.ready? or context.dirty? or
      running?(state, :shared, :credentials) or
      running?(state, :shared, :build) or
      (is_nil(context.apple) and running?(state, :shared, :apple)) or
      codex_inventory_loading?(state, context) or
      MapSet.size(pending_route_ids) > 0
  end

  @spec codex_inventory_loading?(state(), context()) :: boolean()
  defp codex_inventory_loading?(state, context) do
    not is_nil(context.snapshot) and
      not is_nil(context.snapshot.oauth_ref) and
      context.codex == {:error, :not_loaded} and
      running?(state, :shared, :codex)
  end

  @spec initial_pending_route_ids(state(), context()) :: MapSet.t(String.t())
  defp initial_pending_route_ids(state, context) do
    Enum.reduce(state.jobs, MapSet.new(), fn
      {_ref, {:shared, {:route, route_id, _reg} = op, version}}, acc ->
        if version == job_version(context, op) and
             not Map.has_key?(context.verified_routes, op),
           do: MapSet.put(acc, route_id),
           else: acc

      _other, acc ->
        acc
    end)
  end

  @spec running?(state(), term(), term()) :: boolean()
  defp running?(state, key, operation) do
    version = job_version(Map.fetch!(state.contexts, key), operation)
    Enum.any?(state.jobs, fn {_ref, job} -> job == {key, operation, version} end)
  end

  @spec job_version(context(), term()) :: {:atomics.atomics_ref(), integer(), integer()}
  defp job_version(context, :codex), do: {context.generation, 2, context.oauth_version}
  defp job_version(context, {:route, _, _}), do: {context.generation, 3, context.api_version}
  defp job_version(context, :apple), do: {context.generation, 4, context.apple_version}
  defp job_version(context, _operation), do: {context.generation, 1, context.version}

  @spec settled?(state(), term()) :: boolean()
  defp settled?(state, key) do
    context = Map.fetch!(state.contexts, key)

    context.ready? and generation_current?(context.generation, context.version) and
      revision_current?(context.route_revision, context.route_version) and
      not Enum.any?(state.jobs, fn {_, {job_key, op, version}} ->
        job_key == key and version == job_version(context, op)
      end)
  end

  @spec reply_waiters(state(), term()) :: state()
  defp reply_waiters(state, key) do
    if Map.has_key?(state.contexts, key) and settled?(state, key) do
      {waiters, remaining} = Map.pop(state.waiters, key, [])
      Enum.each(waiters, fn {session, from} -> GenServer.reply(from, cached(session)) end)
      %{state | waiters: remaining}
    else
      state
    end
  end

  @spec remove_session(state(), pid(), reference()) :: state()
  defp remove_session(state, session, ref) do
    case Map.get(state.sessions, session) do
      {key, _, ^ref} ->
        :ets.delete(@table, session)
        state = %{state | sessions: Map.delete(state.sessions, session)}

        remove_context_if_unused(state, key)

      _ ->
        state
    end
  end

  @spec remove_context_if_unused(state(), term()) :: state()
  defp remove_context_if_unused(state, :shared), do: state

  defp remove_context_if_unused(state, key) do
    if Enum.any?(state.sessions, fn {_, {context_key, _, _}} -> context_key == key end) do
      state
    else
      :ets.delete(@table, {:generation, key})

      %{
        state
        | contexts: Map.delete(state.contexts, key),
          waiters: Map.delete(state.waiters, key)
      }
    end
  end

  @spec with_session(state(), pid(), (state(), term() -> state())) :: state()
  defp with_session(state, session, fun) do
    case Map.fetch(state.sessions, session) do
      {:ok, {key, _, _}} -> fun.(state, key)
      :error -> state
    end
  end

  @spec put_context(state(), term(), context()) :: state()
  defp put_context(state, key, context),
    do: %{state | contexts: Map.put(state.contexts, key, context)}

  @spec resolver_opts(context()) :: keyword()
  defp resolver_opts(context), do: Keyword.get(context.opts, :resolver_opts, [])

  @spec credential_opts(context()) :: keyword()
  defp credential_opts(context), do: Keyword.get(context.opts, :credential_opts, [])

  @spec registry(context()) :: GenServer.server()
  defp registry(context),
    do: Keyword.get(resolver_opts(context), :inference_routes, InferenceRouteRegistry)

  @spec registry_pid(context()) :: pid() | nil
  defp registry_pid(context), do: GenServer.whereis(registry(context))

  @spec list_routes(GenServer.server()) :: [InferenceRouteRegistry.Entry.t()]
  defp list_routes(registry) do
    InferenceRouteRegistry.list(registry)
  catch
    :exit, _reason -> []
  end

  @spec lookup_route(context(), String.t()) ::
          {:ok, InferenceRouteRegistry.Entry.t()} | {:error, :not_found}
  defp lookup_route(context, id) do
    InferenceRouteRegistry.lookup(registry(context), id)
  catch
    :exit, _reason -> {:error, :not_found}
  end

  @spec guarded_route(pid() | nil, String.t()) ::
          {:ok, InferenceRouteRegistry.Entry.t(), :atomics.atomics_ref()} | {:error, :not_found}
  defp guarded_route(nil, _id), do: {:error, :not_found}

  defp guarded_route(registry, id) do
    InferenceRouteRegistry.lookup_guarded(registry, id)
  catch
    :exit, _reason -> {:error, :not_found}
  end

  @spec route_revision(keyword()) :: InferenceRouteRegistry.discovery_ref() | nil
  defp route_revision(opts) do
    registry =
      opts
      |> Keyword.get(:resolver_opts, [])
      |> Keyword.get(:inference_routes, InferenceRouteRegistry)

    if GenServer.whereis(registry), do: InferenceRouteRegistry.discovery_revision(registry)
  catch
    :exit, _reason -> nil
  end

  @spec revision_current?(
          InferenceRouteRegistry.discovery_ref() | nil,
          non_neg_integer() | :unavailable
        ) :: boolean()
  defp revision_current?(revision, version), do: revision_value(revision) == version

  @spec revision_value(InferenceRouteRegistry.discovery_ref() | nil) ::
          non_neg_integer() | :unavailable
  defp revision_value(nil), do: 0
  defp revision_value(revision), do: InferenceRouteRegistry.revision_value(revision)

  @spec invalidate(:atomics.atomics_ref(), :api_key | :oauth) :: :ok
  defp invalidate(generation, kind) do
    index = if kind == :oauth, do: 2, else: 3
    :atomics.add(generation, index, 1)
    :atomics.add(generation, 1, 1)
  end

  @spec credential_paths(term(), keyword()) :: {String.t() | nil, String.t() | nil}
  defp credential_paths(key, opts) do
    credential_opts = Keyword.get(opts, :credential_opts, [])

    default_source? =
      key == :shared or
        (not Keyword.has_key?(opts, :snapshot_fn) and not Keyword.has_key?(credential_opts, :env))

    api_path =
      if default_source? or Keyword.has_key?(credential_opts, :config_dir),
        do: Path.absname(Credentials.credentials_path(credential_opts))

    oauth_path =
      if default_source? or Keyword.has_key?(credential_opts, :oauth_path),
        do:
          Path.absname(Keyword.get_lazy(credential_opts, :oauth_path, &Credentials.oauth_path/0))

    {api_path, oauth_path}
  end

  @spec same_file?(String.t() | nil, String.t(), term()) :: boolean()
  defp same_file?(path, path, _revision), do: true
  defp same_file?(nil, _path, _revision), do: false

  defp same_file?(configured, _changed, {major, minor, inode, _, _, _}) do
    case file_revision(configured) do
      {^major, ^minor, ^inode, _, _, _} -> true
      _ -> false
    end
  end

  defp same_file?(_configured, _changed, _revision), do: false

  @spec file_revisions({String.t() | nil, String.t() | nil}) :: tuple()
  defp file_revisions({api, oauth}), do: {file_revision(api), file_revision(oauth)}

  @spec file_revision(String.t() | nil) :: term()
  defp file_revision(nil), do: nil

  defp file_revision(path) do
    case File.stat(path, time: :posix) do
      {:ok, stat} ->
        {stat.major_device, stat.minor_device, stat.inode, stat.mtime, stat.ctime, stat.size}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec changed_revision?(term(), term()) :: boolean()
  defp changed_revision?(:unread, _revision), do: false
  defp changed_revision?(before, after_revision), do: before != after_revision

  @spec invalidate_changed_files(context(), tuple() | [tuple()], tuple()) :: boolean()
  defp invalidate_changed_files(context, previous, {api, oauth}) do
    previous = List.wrap(previous)
    api? = Enum.any?(previous, fn {old_api, _} -> changed_revision?(old_api, api) end)
    oauth? = Enum.any?(previous, fn {_, old_oauth} -> changed_revision?(old_oauth, oauth) end)
    if api?, do: invalidate(context.generation, :api_key)
    if oauth?, do: invalidate(context.generation, :oauth)
    api? or oauth?
  end
end
