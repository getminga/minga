defmodule MingaAgent.ProviderRegistry do
  @moduledoc """
  Source-owned registry for agent provider declarations.

  The registry resolves provider ids to implementation modules while core session code keeps ownership of sessions, credentials, retries, costs, events, and cleanup. Sources may replace their own provider ids during reload, but cross-source duplicate ids fail deterministically.
  """

  use GenServer

  alias MingaAgent.Provider.{Reporter, Spec, Status, StatusChangedEvent}
  alias MingaAgent.Session.ModelSwitch

  defmodule Entry do
    @moduledoc "Runtime registry entry for one provider."
    @enforce_keys [:spec, :enabled?]
    defstruct [
      :spec,
      :enabled?,
      status: %Status{availability: :unknown},
      models: [],
      models_reported?: false
    ]

    @type t :: %__MODULE__{
            spec: Spec.t(),
            enabled?: boolean(),
            status: Status.t(),
            models: [MingaAgent.ProviderRegistry.model_entry()],
            models_reported?: boolean()
          }
  end

  @typedoc "Provider registry server."
  @type server :: GenServer.server()

  @typedoc "Source that owns provider declarations."
  @type source :: Spec.source()

  @typedoc "Registration failure reason."
  @type register_error ::
          {:duplicate_provider_id, String.t(), existing_source :: source(),
           attempted_source :: source()}
          | {:reserved_provider_id, String.t()}
          | {:invalid_spec, term()}

  @typedoc """
  Dynamic model entry reported by an external provider.

  `:thinking_levels` lists the thinking levels the model offers, lowest first, from the shared vocabulary (`MingaAgent.Session.ModelSwitch.levels/0`); `[]` means the model has none. `:default_thinking_level` is the level a conversation starts on when the level in use is not offered, and is nil when the model has no levels.
  """
  @type model_entry :: %{
          required(:id) => String.t(),
          required(:name) => String.t(),
          optional(:description) => String.t() | nil,
          optional(:thinking_levels) => [String.t()],
          optional(:default_thinking_level) => String.t() | nil
        }

  @typedoc "Status or model report failure reason."
  @type report_error :: :unknown_provider | :stale_reporter | :invalid_status | :invalid_models

  @type state :: %{
          entries: %{String.t() => Entry.t()},
          reporters: %{String.t() => Reporter.t()},
          events: Minga.Events.registry() | nil,
          table: :ets.table()
        }

  @doc "Starts the provider registry."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    events = Keyword.get_lazy(opts, :events, fn -> default_events(name) end)
    GenServer.start_link(__MODULE__, [name: name, events: events], name: name)
  end

  @doc "Registers or replaces a provider spec."
  @spec register(Spec.t() | keyword() | map()) :: :ok | {:error, register_error()}
  @spec register(server(), Spec.t() | keyword() | map()) :: :ok | {:error, register_error()}
  def register(spec), do: register(__MODULE__, spec)

  def register(server, spec_or_attrs) do
    case register_with_reporter(server, spec_or_attrs) do
      {:ok, _reporter} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc "Registers or replaces a provider spec and returns a capability reporter for status updates."
  @spec register_with_reporter(Spec.t() | keyword() | map()) ::
          {:ok, Reporter.t()} | {:error, register_error()}
  @spec register_with_reporter(server(), Spec.t() | keyword() | map()) ::
          {:ok, Reporter.t()} | {:error, register_error()}
  def register_with_reporter(spec), do: register_with_reporter(__MODULE__, spec)

  def register_with_reporter(server, %Spec{} = spec) do
    register_validated(server, Map.from_struct(spec))
  end

  def register_with_reporter(server, attrs) when is_list(attrs) or is_map(attrs) do
    register_validated(server, attrs)
  end

  @doc "Records availability reported through the provider's current reporter, from any process."
  @spec report_status(Reporter.t(), term()) :: :ok | {:error, report_error()}
  @spec report_status(server(), Reporter.t(), term()) :: :ok | {:error, report_error()}
  def report_status(%Reporter{} = reporter, availability),
    do: report_status(__MODULE__, reporter, availability)

  def report_status(server, %Reporter{} = reporter, availability) do
    case Status.new(availability) do
      {:ok, status} -> GenServer.call(server, {:report_status, reporter, status})
      {:error, :invalid_status} -> {:error, :invalid_status}
    end
  end

  @doc """
  Records available models reported through the provider's current reporter, from any process.

  An entry may list `:thinking_levels` from the shared vocabulary, in any order and without repeats, and name one of them as `:default_thinking_level`; Minga stores them lowest first, and a missing default is `"medium"` when the model offers it, otherwise its lowest level. An unknown level, a repeat, or a default the model does not offer rejects the report with `:invalid_models`.
  """
  @spec report_models(Reporter.t(), [model_entry()]) :: :ok | {:error, report_error()}
  @spec report_models(server(), Reporter.t(), [model_entry()]) :: :ok | {:error, report_error()}
  def report_models(%Reporter{} = reporter, models),
    do: report_models(__MODULE__, reporter, models)

  def report_models(server, %Reporter{} = reporter, models) do
    case normalize_models(models) do
      {:ok, normalized} -> GenServer.call(server, {:report_models, reporter, normalized})
      {:error, :invalid_models} -> {:error, :invalid_models}
    end
  end

  @spec register_validated(server(), keyword() | map()) ::
          {:ok, Reporter.t()} | {:error, register_error()}
  defp register_validated(server, attrs) do
    case Spec.new(attrs) do
      {:ok, spec} -> GenServer.call(server, {:register, spec})
      {:error, reason} -> {:error, {:invalid_spec, reason}}
    end
  end

  @doc "Looks up an enabled provider from ETS without messaging the registry."
  @spec cached_lookup(String.t()) :: {:ok, Entry.t()} | {:error, :not_found | :disabled}
  @spec cached_lookup(server(), String.t()) :: {:ok, Entry.t()} | {:error, :not_found | :disabled}
  def cached_lookup(id), do: cached_lookup(__MODULE__, id)

  def cached_lookup(server, id) when is_atom(server) and not is_nil(server) and is_binary(id) do
    case :ets.lookup(server, :entries) do
      [{:entries, entries}] ->
        case Map.fetch(entries, id) do
          {:ok, %Entry{enabled?: true} = entry} -> {:ok, entry}
          {:ok, %Entry{enabled?: false}} -> {:error, :disabled}
          :error -> {:error, :not_found}
        end

      [] ->
        {:error, :not_found}
    end
  rescue
    ArgumentError -> {:error, :not_found}
  end

  def cached_lookup(server, id) when is_binary(id) do
    lookup(server, id)
  catch
    :exit, _reason -> {:error, :not_found}
  end

  @doc "Lists all registered provider entries from ETS without messaging the registry."
  @spec cached_all() :: [Entry.t()]
  @spec cached_all(server()) :: [Entry.t()]
  def cached_all, do: cached_all(__MODULE__)

  def cached_all(server) when is_atom(server) and not is_nil(server) do
    case :ets.lookup(server, :entries) do
      [{:entries, entries}] -> entries |> Map.values() |> Enum.sort_by(& &1.spec.id)
      [] -> []
    end
  rescue
    ArgumentError -> []
  end

  def cached_all(server) do
    all(server)
  catch
    :exit, _reason -> []
  end

  @doc "Looks up an enabled provider by id."
  @spec lookup(String.t()) :: {:ok, Entry.t()} | {:error, :not_found | :disabled}
  @spec lookup(server(), String.t()) :: {:ok, Entry.t()} | {:error, :not_found | :disabled}
  def lookup(id), do: lookup(__MODULE__, id)

  def lookup(server, id) when is_binary(id), do: GenServer.call(server, {:lookup, id})

  @doc "Looks up a provider regardless of enabled state."
  @spec get(String.t()) :: {:ok, Entry.t()} | {:error, :not_found}
  @spec get(server(), String.t()) :: {:ok, Entry.t()} | {:error, :not_found}
  def get(id), do: get(__MODULE__, id)

  def get(server, id) when is_binary(id), do: GenServer.call(server, {:get, id})

  @doc "Lists all registered provider entries."
  @spec all() :: [Entry.t()]
  @spec all(server()) :: [Entry.t()]
  def all, do: all(__MODULE__)
  def all(server), do: GenServer.call(server, :all)

  @doc "Disables a provider for new sessions."
  @spec disable(String.t()) :: :ok | {:error, :not_found}
  @spec disable(server(), String.t()) :: :ok | {:error, :not_found}
  def disable(id), do: disable(__MODULE__, id)

  def disable(server, id) when is_binary(id),
    do: GenServer.call(server, {:set_enabled, id, false})

  @doc "Enables a provider for new sessions."
  @spec enable(String.t()) :: :ok | {:error, :not_found}
  @spec enable(server(), String.t()) :: :ok | {:error, :not_found}
  def enable(id), do: enable(__MODULE__, id)
  def enable(server, id) when is_binary(id), do: GenServer.call(server, {:set_enabled, id, true})

  @doc "Removes every provider contributed by a source."
  @spec unregister_source(source()) :: :ok
  @spec unregister_source(server(), source()) :: :ok
  def unregister_source(source), do: unregister_source(__MODULE__, source)

  def unregister_source(server, source) do
    GenServer.call(server, {:unregister_source, source})
  catch
    :exit, {:noproc, _} -> :ok
  end

  @impl true
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    maybe_register_cleanup_callback(name)

    table =
      if is_atom(name) and not is_nil(name) do
        :ets.new(name, [:set, :protected, :named_table, read_concurrency: true])
      else
        :ets.new(__MODULE__, [:set, :protected, read_concurrency: true])
      end

    :ets.insert(table, {:entries, %{}})
    {:ok, %{entries: %{}, reporters: %{}, events: Keyword.get(opts, :events), table: table}}
  end

  @impl true
  def handle_call({:register, %Spec{} = spec}, _from, state) do
    case can_register?(state.entries, spec) do
      :ok ->
        reporter = Reporter.issue(spec.id)
        entry = %Entry{spec: spec, enabled?: true, status: Status.unknown()}

        next = %{
          state
          | entries: Map.put(state.entries, spec.id, entry),
            reporters: Map.put(state.reporters, spec.id, reporter)
        }

        sync_entries(next)
        publish_status(next.events, spec.id, spec.display_name, entry.status)
        {:reply, {:ok, reporter}, next}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:report_status, %Reporter{provider_id: id} = reporter, status}, _from, state) do
    case {Map.fetch(state.entries, id), Map.fetch(state.reporters, id)} do
      {{:ok, entry}, {:ok, ^reporter}} ->
        updated = %{entry | status: status}
        next = %{state | entries: Map.put(state.entries, id, updated)}
        sync_entries(next)
        warn_if_newly_unavailable(next.events, entry.spec, entry.status, status)
        publish_status(next.events, id, entry.spec.display_name, status)
        {:reply, :ok, next}

      {{:ok, _entry}, _other} ->
        {:reply, {:error, :stale_reporter}, state}

      {:error, _other} ->
        {:reply, {:error, :unknown_provider}, state}
    end
  end

  def handle_call({:report_models, %Reporter{provider_id: id} = reporter, models}, _from, state) do
    case {Map.fetch(state.entries, id), Map.fetch(state.reporters, id)} do
      {{:ok, entry}, {:ok, ^reporter}} ->
        updated = %{entry | models: models, models_reported?: true}
        next = %{state | entries: Map.put(state.entries, id, updated)}
        sync_entries(next)
        publish_status(next.events, id, entry.spec.display_name, entry.status)
        {:reply, :ok, next}

      {{:ok, _entry}, _other} ->
        {:reply, {:error, :stale_reporter}, state}

      {:error, _other} ->
        {:reply, {:error, :unknown_provider}, state}
    end
  end

  def handle_call({:lookup, id}, _from, state) do
    reply =
      case Map.fetch(state.entries, id) do
        {:ok, %Entry{enabled?: true} = entry} -> {:ok, entry}
        {:ok, %Entry{enabled?: false}} -> {:error, :disabled}
        :error -> {:error, :not_found}
      end

    {:reply, reply, state}
  end

  def handle_call({:get, id}, _from, state) do
    reply =
      case Map.fetch(state.entries, id) do
        {:ok, entry} -> {:ok, entry}
        :error -> {:error, :not_found}
      end

    {:reply, reply, state}
  end

  def handle_call(:all, _from, state) do
    entries = state.entries |> Map.values() |> Enum.sort_by(& &1.spec.id)
    {:reply, entries, state}
  end

  def handle_call({:set_enabled, id, enabled?}, _from, state) do
    case Map.fetch(state.entries, id) do
      {:ok, entry} ->
        next = %{state | entries: Map.put(state.entries, id, %{entry | enabled?: enabled?})}
        sync_entries(next)
        {:reply, :ok, next}

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:unregister_source, source}, _from, state) do
    {removed, kept} =
      Enum.split_with(state.entries, fn {_id, entry} -> entry.spec.source == source end)

    removed_ids = Enum.map(removed, fn {id, _entry} -> id end)
    {:ok, gone} = Status.new({:unavailable, :unregistered, "Provider was removed."})

    next = %{
      state
      | entries: Map.new(kept),
        reporters: Map.drop(state.reporters, removed_ids)
    }

    sync_entries(next)

    Enum.each(removed, fn {id, entry} ->
      publish_status(state.events, id, entry.spec.display_name, gone)
    end)

    {:reply, :ok, next}
  end

  @doc "Returns true when `model_id` is offered by `entry` or the provider has not reported a model list."
  @spec model_offered?(Entry.t(), String.t()) :: boolean()
  def model_offered?(%Entry{models_reported?: false}, _model_id), do: true

  def model_offered?(%Entry{models: models}, model_id) when is_binary(model_id) do
    Enum.any?(models, &model_entry_matches?(&1, model_id))
  end

  @spec model_entry_matches?(model_entry(), String.t()) :: boolean()
  defp model_entry_matches?(%{id: id} = model, model_id) do
    id == model_id or
      Enum.any?(Map.get(model, :thinking_levels, []), &(id <> "-" <> &1 == model_id))
  end

  @spec sync_entries(state()) :: true
  defp sync_entries(state), do: :ets.insert(state.table, {:entries, state.entries})

  @spec default_events(server()) :: Minga.Events.registry() | nil
  defp default_events(__MODULE__), do: Minga.Events.default_registry()
  defp default_events(_other), do: nil

  @spec publish_status(Minga.Events.registry() | nil, String.t(), String.t(), Status.t()) :: :ok
  defp publish_status(nil, _id, _display_name, _status), do: :ok

  defp publish_status(events, id, display_name, status) do
    event = %StatusChangedEvent{
      provider_id: id,
      display_name: display_name,
      status: status
    }

    Minga.Events.broadcast(:agent_provider_status_changed, event, events)
  end

  # A provider re-reports its status on every refresh, so only a change into unavailability, or to a
  # different reason, reaches `*Messages*` and the Messages drawer. Like status events, only a
  # registry that publishes events warns, so a private registry in a test stays out of `*Messages*`.
  @spec warn_if_newly_unavailable(Minga.Events.registry() | nil, Spec.t(), Status.t(), Status.t()) ::
          :ok
  defp warn_if_newly_unavailable(nil, _spec, _previous, _status), do: :ok

  defp warn_if_newly_unavailable(
         _events,
         _spec,
         %Status{availability: {:unavailable, reason, _previous}},
         %Status{availability: {:unavailable, reason, _remedy}}
       ),
       do: :ok

  defp warn_if_newly_unavailable(_events, spec, _previous, %Status{
         availability: {:unavailable, _, remedy}
       }),
       do:
         Minga.Log.message(
           :warning,
           :agent,
           "Agent provider #{spec.display_name} (#{spec.id}) is unavailable: #{remedy}"
         )

  defp warn_if_newly_unavailable(_events, _spec, _previous, _status), do: :ok

  @spec maybe_register_cleanup_callback(server()) :: :ok
  defp maybe_register_cleanup_callback(__MODULE__) do
    Minga.Extension.ContributionCleanup.register(
      :agent_provider_registry,
      &__MODULE__.unregister_source/1
    )
  end

  defp maybe_register_cleanup_callback(_name), do: :ok

  @spec can_register?(%{String.t() => Entry.t()}, Spec.t()) :: :ok | {:error, register_error()}
  defp can_register?(_entries, %Spec{id: "native", source: source})
       when source != {:bundle, :native_provider} do
    {:error, {:reserved_provider_id, "native"}}
  end

  defp can_register?(entries, %Spec{} = spec) do
    case Map.fetch(entries, spec.id) do
      {:ok, %Entry{spec: %{source: source}}} when source != spec.source ->
        {:error, {:duplicate_provider_id, spec.id, source, spec.source}}

      _other ->
        :ok
    end
  end

  @spec normalize_models(term()) :: {:ok, [model_entry()]} | {:error, :invalid_models}
  defp normalize_models(models) when is_list(models) do
    models
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case normalize_model_entry(item) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        :error -> {:halt, {:error, :invalid_models}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      {:error, :invalid_models} -> {:error, :invalid_models}
    end
  end

  defp normalize_models(_other), do: {:error, :invalid_models}

  @spec normalize_model_entry(term()) :: {:ok, model_entry()} | :error
  defp normalize_model_entry(%{id: id, name: name} = entry)
       when is_binary(id) and id != "" and is_binary(name) and name != "" do
    with {:ok, description} <- optional_description(Map.get(entry, :description)),
         {:ok, levels} <- normalize_thinking_levels(Map.get(entry, :thinking_levels, [])),
         {:ok, default} <- default_thinking_level(levels, Map.get(entry, :default_thinking_level)) do
      {:ok,
       %{
         id: id,
         name: name,
         description: description,
         thinking_levels: levels,
         default_thinking_level: default
       }}
    else
      _invalid -> :error
    end
  end

  defp normalize_model_entry(_other), do: :error

  @spec optional_description(term()) :: {:ok, String.t() | nil} | :error
  defp optional_description(description) when is_nil(description) or is_binary(description),
    do: {:ok, description}

  defp optional_description(_description), do: :error

  @spec normalize_thinking_levels(term()) :: {:ok, [String.t()]} | :error
  defp normalize_thinking_levels(nil), do: {:ok, []}

  defp normalize_thinking_levels(levels) when is_list(levels) do
    vocabulary = ModelSwitch.levels()

    if Enum.all?(levels, &(&1 in vocabulary)) and Enum.uniq(levels) == levels,
      do: {:ok, Enum.filter(vocabulary, &(&1 in levels))},
      else: :error
  end

  defp normalize_thinking_levels(_levels), do: :error

  @spec default_thinking_level([String.t()], term()) :: {:ok, String.t() | nil} | :error
  defp default_thinking_level([], nil), do: {:ok, nil}
  defp default_thinking_level([], _default), do: :error

  defp default_thinking_level(levels, nil),
    do: {:ok, if("medium" in levels, do: "medium", else: hd(levels))}

  defp default_thinking_level(levels, default),
    do: if(default in levels, do: {:ok, default}, else: :error)
end
