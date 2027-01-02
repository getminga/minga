defmodule MingaAgent.ModelResolver do
  @moduledoc """
  Resolves boundary input into one exact executable `ModelSelection`.

  Catalog lookup happens only at selection and restore boundaries.
  Restore validates the persisted exact route against its current source-owned declaration and never substitutes another route.
  """

  alias MingaAgent.CodexModels
  alias MingaAgent.Config
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Snapshot
  alias MingaAgent.InferenceRoute.Model, as: RouteModel
  alias MingaAgent.InferenceRoute.Spec, as: RouteSpec
  alias MingaAgent.InferenceRoute.Status, as: RouteStatus
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.InferenceRouteRegistry.Entry, as: RouteEntry
  alias MingaAgent.ModelCandidate
  alias MingaAgent.ModelGateway
  alias MingaAgent.ModelSelection
  alias MingaAgent.ModelSelection.Credential.{ApiKey, OAuth, RouteOwned}
  alias MingaAgent.ModelSelection.{Evidence, Policy, Route, Stored, TextExecution}
  alias MingaAgent.Provider.Spec
  alias MingaAgent.ProviderRegistry
  alias MingaAgent.Providers.Apple

  @request_providers ~w(anthropic openai openai_codex google openrouter groq mistral deepseek)a
  @catalog_index_key {__MODULE__, :catalog_index}
  @request_provider_names Enum.map(@request_providers, &Atom.to_string/1)
  @codex_provider_label "OpenAI (ChatGPT subscription)"
  @reasoning_efforts ~w(off none minimal low medium high xhigh max)
  @apple_request_output 512

  @type intent :: String.t() | map() | ModelSelection.t() | Stored.t() | nil
  @type context :: %{
          required(:spec) => Spec.t(),
          required(:config) => Config.t(),
          required(:snapshot) => Snapshot.t(),
          required(:opts) => keyword(),
          optional(:favorites) => [String.t()],
          optional(:current_id) => String.t() | nil
        }
  @type apple_availability :: {:ok, pos_integer()} | {:error, atom()}

  @type resolution_error ::
          :no_available_model
          | {:invalid_model_selection, String.t()}
          | {:model_not_found, String.t()}
          | {:backend_unavailable, String.t()}
          | {:credential_unavailable, String.t()}
          | {:route_unavailable, String.t()}
          | {:incompatible_selection, String.t()}
          | {:selection_correction_required, String.t()}

  @doc "Resolves raw config, picker, command, or migration input to one exact selection."
  @spec resolve(intent(), keyword()) :: {:ok, ModelSelection.t()} | {:error, resolution_error()}
  def resolve(intent, opts \\ []) do
    with {:ok, spec} <- backend_spec(opts) do
      context = %{
        spec: spec,
        config: Keyword.get(opts, :config, %Config{}),
        snapshot: Keyword.get_lazy(opts, :credential_snapshot, &Credentials.snapshot/0),
        opts: opts
      }

      resolve_with_context(intent, context)
    end
  end

  @doc "Names a saved default exactly, with a route hint for loading a gateway's deferred catalog."
  @spec default_reference(ModelSelection.t()) :: String.t()
  def default_reference(
        %ModelSelection{route: %{origin: {:contributed, route_id, _}}} = selection
      ) do
    id = ModelSelection.id(selection)

    case ModelGateway.name_from_route_id(route_id) do
      {:ok, _name} -> "#{id}:#{route_id}"
      :error -> id
    end
  end

  def default_reference(%ModelSelection{} = selection), do: ModelSelection.id(selection)

  @doc """
  Checks that the credential a selection names can be used now: its API key is still configured from the same source, its OAuth account is still signed in, or its contributed route still reports the same account.
  """
  @spec credential_usable(ModelSelection.t(), keyword()) :: :ok | {:error, resolution_error()}
  def credential_usable(%ModelSelection{credential: credential}, opts \\ []) do
    snapshot = Keyword.get_lazy(opts, :credential_snapshot, &Credentials.snapshot/0)
    credential_available(credential, snapshot, opts)
  end

  @doc "Validates persisted exact route data against its source without route substitution."
  @spec restore(map() | Stored.t() | ModelSelection.t(), keyword()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  def restore(value, opts \\ [])

  def restore(%ModelSelection{} = selection, opts) do
    selection
    |> ModelSelection.encode()
    |> restore(opts)
  end

  def restore(%Stored{} = stored, opts), do: restore_stored(stored, opts)

  def restore(data, opts) when is_map(data) do
    case ModelSelection.decode(string_key_map(data)) do
      {:ok, stored} -> restore_stored(stored, opts)
      {:error, reason} -> correction("Saved model selection is invalid: #{inspect(reason)}")
    end
  end

  @doc "Lists exact executable routes, including Apple only when supplied a fresh discovery result."
  @spec candidates(keyword()) :: [ModelCandidate.t()]
  def candidates(opts \\ []) do
    config = Keyword.get(opts, :config, %Config{})
    snapshot = Keyword.get_lazy(opts, :credential_snapshot, &Credentials.snapshot/0)
    opts = candidate_catalog_options(config, snapshot, opts)
    favorites = Keyword.get(opts, :favorites, config.model_favorites)
    current_id = current_selection_id(Keyword.get(opts, :current))

    case backend_spec(opts) do
      {:ok, spec} ->
        build_candidates(%{
          spec: spec,
          config: config,
          snapshot: snapshot,
          favorites: canonical_favorites(favorites, spec, config, snapshot, opts),
          current_id: current_id,
          opts: opts
        })

      {:error, reason} ->
        Minga.Log.warning(
          :agent,
          "Model candidates unavailable: #{MingaAgent.Redaction.format_error(reason)}"
        )

        []
    end
  end

  @doc "Prepares the exact model lookup index for the current catalog epoch, off the Editor."
  @spec prepare_catalog() :: :ok
  def prepare_catalog do
    _index = model_index([])
    :ok
  end

  @doc "Checks the Apple system model without generating text."
  @spec apple_availability(keyword()) :: apple_availability()
  def apple_availability(opts \\ []) do
    probe = Keyword.get(opts, :apple_availability_fn, &Apple.availability/0)
    probe.()
  end

  @doc "Formats a local availability failure without exposing transport details."
  @spec apple_unavailable_message(atom()) :: String.t()
  def apple_unavailable_message(:unsupported),
    do: "Apple Intelligence requires a supported Mac with macOS 27 or later."

  def apple_unavailable_message(:helper_missing),
    do:
      "This Minga build does not include the Apple Intelligence helper. Use a build that includes it."

  def apple_unavailable_message(:disabled),
    do: "Apple Intelligence is disabled. Enable it in System Settings, then reopen /model."

  def apple_unavailable_message(:model_not_ready),
    do: "The Apple Intelligence model is not ready. Wait for it, then reopen /model."

  def apple_unavailable_message(:unsupported_locale),
    do: "Apple Intelligence is unavailable for the current language or region."

  def apple_unavailable_message(_reason),
    do: "Could not check the on-device Apple Intelligence model. Reopen /model to retry."

  @typep catalog_index :: %{
           by_key: %{{String.t(), String.t()} => map()},
           by_bare_id: %{String.t() => map() | :ambiguous},
           by_provider: %{String.t() => [map()]}
         }

  @spec candidate_catalog_options(Config.t(), Snapshot.t(), keyword()) :: keyword()
  defp candidate_catalog_options(_config, snapshot, opts) do
    if catalog_discovery_available?(snapshot) do
      Keyword.put(opts, :catalog_index, model_index(opts))
    else
      Keyword.put(opts, :models, [])
    end
  end

  @spec catalog_discovery_available?(Snapshot.t()) :: boolean()
  defp catalog_discovery_available?(%Snapshot{oauth_ref: %OAuth{}}), do: true

  defp catalog_discovery_available?(%Snapshot{provider_sources: sources}) do
    Enum.any?(@request_provider_names, fn provider ->
      provider != "openai_codex" and Map.has_key?(sources, provider)
    end)
  end

  @spec canonical_favorites(
          [String.t()],
          MingaAgent.Provider.Spec.t(),
          Config.t(),
          Snapshot.t(),
          keyword()
        ) :: [String.t()]
  defp canonical_favorites([], _spec, _config, _snapshot, _opts), do: []

  defp canonical_favorites(favorites, spec, config, snapshot, opts) do
    context = %{
      spec: spec,
      config: config,
      snapshot: snapshot,
      opts: Keyword.put(opts, :candidate_resolution, true)
    }

    Enum.flat_map(favorites, &canonical_favorite(&1, context))
  end

  @spec canonical_favorite(String.t(), map()) :: [String.t()]
  defp canonical_favorite("ms2_" <> _identity = favorite, _context), do: [favorite]

  defp canonical_favorite(favorite, context) do
    case resolve_with_context(favorite, context) do
      {:ok, selection} ->
        [ModelSelection.id(selection)]

      {:error, reason} ->
        Minga.Log.warning(
          :agent,
          "Favorite model requires correction: #{MingaAgent.Redaction.format_error(reason)}"
        )

        []
    end
  end

  @doc "Formats an actionable, secret-free resolution error."
  @spec message(resolution_error() | term()) :: String.t()
  def message({:invalid_model_selection, message}), do: message

  def message({:model_not_found, model}),
    do:
      "Model #{inspect(model)} is not in the executable hosted-provider catalog. Pick another model."

  def message({:backend_unavailable, backend}),
    do: "Agent backend #{inspect(backend)} is unavailable. Enable it or pick another backend."

  def message({:credential_unavailable, profile}),
    do:
      "Credential profile #{inspect(profile)} is missing, invalid, or was revoked. Re-authenticate that exact profile or pick another route."

  def message({:route_unavailable, message}), do: message
  def message({:incompatible_selection, message}), do: message
  def message({:selection_correction_required, message}), do: message

  def message(:no_available_model),
    do:
      "No executable model route is available. Open /model to choose an on-device model or connect a provider."

  def message(other), do: "Model selection failed: #{inspect(other)}"

  @spec resolve_with_context(intent(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp resolve_with_context(%ModelSelection{} = selection, %{opts: opts}),
    do: restore(selection, opts)

  defp resolve_with_context(%Stored{} = stored, %{opts: opts}),
    do: restore(stored, opts)

  defp resolve_with_context(intent, context) when is_map(intent) do
    normalized = string_key_map(intent)

    case Map.get(normalized, "version") do
      version when is_integer(version) ->
        restore(normalized, Keyword.put(context.opts, :backend_spec, context.spec))

      _raw ->
        resolve_raw_intent(normalized, context)
    end
  end

  defp resolve_with_context(nil, context), do: default_selection(context)

  defp resolve_with_context(intent, context) when is_binary(intent) do
    value = String.trim(intent)
    unconfigured_model = Config.unconfigured_model()

    case value do
      "" -> default_selection(context)
      ^unconfigured_model -> default_selection(context)
      "ms2_" <> _rest -> resolve_selection_reference(value, context)
      _model -> resolve_raw_intent(%{"model" => value}, context)
    end
  end

  defp resolve_with_context(_intent, _context) do
    {:error,
     {:invalid_model_selection,
      "Model selection must be an exact route id, model id, or versioned selection."}}
  end

  @spec resolve_selection_reference(String.t(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp resolve_selection_reference(reference, context) do
    case String.split(reference, ":", parts: 2) do
      [id] ->
        resolve_stable_id(id, context)

      [id, route_id] ->
        case ModelGateway.name_from_route_id(route_id) do
          {:ok, _name} -> resolve_gateway_default(route_id, id, context)
          :error -> saved_default_missing()
        end
    end
  end

  @spec resolve_gateway_default(String.t(), String.t(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp resolve_gateway_default(route_id, id, context) do
    with :ok <- contributed_backend(context.spec),
         {:ok, entry} <- fetch_route(route_id, context.opts),
         {:ok, loaded} <- load_route_catalog(entry, context.opts) do
      resolve_gateway_identity(loaded, id, context)
    end
  end

  @spec resolve_gateway_identity(RouteEntry.t(), String.t(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp resolve_gateway_identity(entry, id, context) do
    with :ok <- contributed_status_permits_selection(entry.status) do
      account = RouteStatus.account_label(entry.status)

      case gateway_identity_model(entry.spec, entry.models, account, id, context.spec.id) do
        nil -> saved_default_missing()
        model -> build_contributed_selection(entry, model, %{}, context)
      end
    end
  end

  @spec resolve_stable_id(String.t(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp resolve_stable_id(id, context) do
    with {:ok, route} <- apple_route(apple_source()),
         true <- id == ModelSelection.id(context.spec.id, route, :none) do
      resolve_apple(%{}, context)
    else
      _hosted -> resolve_hosted_stable_id(id, context)
    end
  end

  @spec resolve_hosted_stable_id(String.t(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp resolve_hosted_stable_id(id, context) do
    candidate_opts =
      context.opts
      |> Keyword.put(:backend_spec, context.spec)
      |> Keyword.put(:config, context.config)
      |> Keyword.put(:credential_snapshot, context.snapshot)
      |> Keyword.put(:current, id)

    matches =
      candidate_opts
      |> candidates()
      |> Enum.filter(& &1.current)

    case matches do
      [%ModelCandidate{selection: selection}] ->
        resolve_matched_stable_id(selection, id, context)

      [] ->
        resolve_legacy_gateway_default(id, context)

      _ambiguous ->
        correction("The exact route id is ambiguous. Open /model and choose a route again.")
    end
  end

  @spec resolve_matched_stable_id(ModelSelection.t(), String.t(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp resolve_matched_stable_id(
         %ModelSelection{route: %{origin: {:contributed, route_id, _}}} = selection,
         id,
         context
       ) do
    case ModelGateway.name_from_route_id(route_id) do
      {:ok, _name} -> resolve_gateway_default(route_id, id, context)
      :error -> authorize_matched_selection(selection, context)
    end
  end

  defp resolve_matched_stable_id(selection, _id, context),
    do: authorize_matched_selection(selection, context)

  @spec authorize_matched_selection(ModelSelection.t(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp authorize_matched_selection(selection, context) do
    with :ok <- credential_available(selection.credential, context.snapshot, context.opts),
         do: {:ok, selection}
  end

  # The first candidate scan may have seen a pending or older catalog. Consider both loaded and
  # pending gateways from the same later registry observation, preferring a match already in memory.
  @spec resolve_legacy_gateway_default(String.t(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp resolve_legacy_gateway_default(id, context) do
    case contributed_backend(context.spec) do
      :ok ->
        entries = registered_routes(context.opts)

        case Enum.find(entries, &matching_loaded_gateway?(&1, id, context.spec.id)) do
          %RouteEntry{} = entry -> resolve_loaded_gateway_default(entry, id, context)
          nil -> resolve_pending_gateway_default(entries, id, context)
        end

      {:error, _reason} ->
        saved_default_missing()
    end
  end

  @spec resolve_loaded_gateway_default(RouteEntry.t(), String.t(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp resolve_loaded_gateway_default(
         %RouteEntry{spec: spec, registration: registration},
         id,
         context
       ) do
    case fetch_route(spec.id, context.opts) do
      {:ok, %RouteEntry{registration: ^registration} = current} ->
        resolve_gateway_identity(current, id, context)

      {:ok, _replaced} ->
        saved_default_missing()

      {:error, _reason} = error ->
        error
    end
  end

  @spec matching_loaded_gateway?(RouteEntry.t(), String.t(), String.t()) :: boolean()
  defp matching_loaded_gateway?(
         %RouteEntry{
           models_pending?: false,
           spec: %{id: "gateway-" <> _} = spec,
           models: models,
           status: %RouteStatus{availability: {:ready, account}}
         },
         id,
         backend_id
       ),
       do: not is_nil(gateway_identity_model(spec, models, account, id, backend_id))

  defp matching_loaded_gateway?(_entry, _id, _backend_id), do: false

  @spec resolve_pending_gateway_default([RouteEntry.t()], String.t(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp resolve_pending_gateway_default(entries, id, context) do
    with {entry, catalog} <- Enum.find_value(entries, &matching_saved_gateway(&1, id, context)),
         {:ok, loaded} <- install_route_catalog(entry, catalog, context.opts) do
      resolve_gateway_identity(loaded, id, context)
    else
      nil -> saved_default_missing()
      {:error, {:route_unavailable, _reason}} -> saved_default_missing()
    end
  end

  @spec matching_saved_gateway(RouteEntry.t(), String.t(), context()) ::
          {RouteEntry.t(), InferenceRouteRegistry.initial_catalog()} | nil
  defp matching_saved_gateway(
         %RouteEntry{
           models_pending?: true,
           spec: %{id: "gateway-" <> _} = spec,
           status: %RouteStatus{availability: :unknown}
         } = entry,
         id,
         context
       ) do
    with {:ok, {%RouteStatus{availability: {:ready, account}}, models} = catalog} <-
           InferenceRouteRegistry.read_initial_catalog(entry),
         %RouteModel{} <- gateway_identity_model(spec, models, account, id, context.spec.id) do
      {entry, catalog}
    else
      _no_match -> nil
    end
  end

  defp matching_saved_gateway(_entry, _id, _context), do: nil

  @spec gateway_identity_model(
          MingaAgent.InferenceRoute.Spec.t(),
          [RouteModel.t()],
          String.t() | nil,
          String.t(),
          String.t()
        ) :: RouteModel.t() | nil
  defp gateway_identity_model(spec, models, account, id, backend_id) do
    credential = RouteOwned.new(spec.id, account)

    Enum.find(models, fn model ->
      case contributed_route(spec, model) do
        {:ok, route} -> ModelSelection.id(backend_id, route, credential) == id
        {:error, _reason} -> false
      end
    end)
  end

  @spec saved_default_missing() :: {:error, resolution_error()}
  defp saved_default_missing do
    correction("The exact saved route is no longer available. Open /model and choose it again.")
  end

  @spec restore_stored(Stored.t(), keyword()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp restore_stored(%Stored{backend_id: backend_id} = stored, opts) do
    snapshot = Keyword.get_lazy(opts, :credential_snapshot, &Credentials.snapshot/0)

    with {:ok, %Spec{id: ^backend_id} = spec} <-
           backend_spec(Keyword.put(opts, :backend_id, backend_id)),
         :ok <- credential_available(stored.credential, snapshot, opts),
         {:ok, route, stall_handling} <- validate_stored_source(stored, snapshot, spec, opts),
         {:ok, selection} <- materialize_stored(stored, route, stall_handling, spec, snapshot),
         :ok <- validate_streaming(selection) do
      {:ok, selection}
    else
      {:error, {:selection_correction_required, _message}} = error ->
        error

      {:error, {:route_unavailable, message}} when is_struct(stored.credential, RouteOwned) ->
        route_error(message)

      {:error, reason} ->
        correction(message(reason))

      {:ok, %Spec{}} ->
        correction(
          "The saved model selection belongs to a different backend. Choose the exact route again."
        )
    end
  end

  @spec materialize_stored(
          Stored.t(),
          Route.t(),
          Policy.stall_handling(),
          Spec.t(),
          Snapshot.t()
        ) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp materialize_stored(stored, route, stall_handling, spec, snapshot) do
    credential =
      case stored.credential do
        %OAuth{} -> Snapshot.oauth_ref(snapshot)
        credential -> credential
      end

    case ModelSelection.build(
           spec,
           route,
           credential,
           stored_policy(stored, route, stall_handling),
           stored.evidence
         ) do
      {:ok, selection} ->
        {:ok, selection}

      {:error, reason} ->
        {:error,
         {:route_unavailable,
          "Saved exact route cannot be materialized: #{MingaAgent.Redaction.format_error(reason)}. Choose the route again."}}
    end
  end

  # Returns the route and its current stall policy; a contributed route takes its source's current presentation.
  @spec validate_stored_source(Stored.t(), Snapshot.t(), Spec.t(), keyword()) ::
          {:ok, Route.t(), Policy.stall_handling()} | {:error, resolution_error()}
  defp validate_stored_source(%Stored{credential: :none} = stored, _snapshot, spec, opts) do
    saved_limit = stored.policy.limits.context

    with :ok <- apple_backend(spec),
         {:ok, limit} <- apple_context_limit(opts, saved_limit),
         true <- is_nil(saved_limit) or limit == saved_limit,
         source = apple_source(saved_limit),
         {:ok, expected} <- apple_route(source),
         :ok <- route_declaration_unchanged(expected, stored.route),
         true <- stored_policy_matches?(stored.policy, source),
         true <- stored.policy.limits.request_output <= @apple_request_output,
         true <- stored.policy.cost == %{} do
      {:ok, expected, :host}
    else
      {:error, {:route_unavailable, _message}} = error ->
        error

      _changed ->
        correction("The saved Apple route or its limits changed. Choose it again in /model.")
    end
  end

  defp validate_stored_source(
         %Stored{route: %Route{origin: {:contributed, route_id, model_id}}} = stored,
         _snapshot,
         spec,
         opts
       ) do
    with :ok <- contributed_backend(spec),
         {:ok, entry} <- fetch_route(route_id, opts),
         {:ok, entry} <- load_route_catalog(entry, opts),
         :ok <- route_owned_available(stored.credential, entry) do
      validate_contributed_stored_entry(stored, entry, model_id)
    else
      {:error, {:route_unavailable, _message}} = error ->
        error

      _changed ->
        correction(
          "The saved #{route_id} model route or its model declaration changed. Choose it again in /model."
        )
    end
  end

  defp validate_stored_source(%Stored{route: saved_route} = stored, snapshot, spec, opts) do
    %Route{
      origin: {:catalog, provider, model_id},
      execution: execution,
      request_provider: request_provider,
      id: id,
      metadata: saved_metadata
    } = saved_route

    context = %{config: %Config{}, snapshot: snapshot, spec: spec, opts: opts}

    input = %{
      provider: provider,
      model_id: model_id,
      credential: stored.credential
    }

    # Match route identity exactly, but keep numeric equality for source metadata.
    with {:ok, source} <- stored_source(stored, opts),
         {:ok,
          %Route{
            execution: ^execution,
            request_provider: ^request_provider,
            id: ^id,
            metadata: observed_metadata,
            provider_label: label
          }}
         when observed_metadata == saved_metadata <-
           build_route(Map.put(input, :source, source), context),
         true <- stored_policy_matches?(stored.policy, source) do
      {:ok, Route.with_provider_label(saved_route, label), :host}
    else
      _changed ->
        correction(
          "The saved route no longer matches its source-owned endpoint, authentication, model, or policy. Choose the exact route again."
        )
    end
  end

  @spec validate_contributed_stored_entry(Stored.t(), RouteEntry.t(), String.t()) ::
          {:ok, Route.t(), Policy.stall_handling()} | {:error, resolution_error()}
  defp validate_contributed_stored_entry(stored, entry, model_id) do
    with {:ok, model} <- RouteEntry.model(entry, model_id),
         {:ok, expected} <- contributed_route(entry.spec, model),
         :ok <- contributed_declaration_unchanged(stored, expected, entry.spec, model) do
      {:ok, expected, entry.spec.stall_handling}
    else
      {:error, :model_not_found} ->
        correction(
          "#{stored.route.display_name} was removed from #{entry.spec.display_name}. Choose another model in /model."
        )

      _changed ->
        correction(
          "The saved #{entry.spec.id} model route or its model declaration changed. Choose it again in /model."
        )
    end
  end

  @spec contributed_declaration_unchanged(
          Stored.t() | ModelSelection.t(),
          Route.t(),
          RouteSpec.t(),
          RouteModel.t()
        ) ::
          :ok | {:error, :declaration_changed}
  defp contributed_declaration_unchanged(%{route: route, policy: policy}, expected, spec, model) do
    with :ok <- route_declaration_unchanged(expected, route) do
      if contributed_policy_matches?(policy, spec, model),
        do: :ok,
        else: {:error, :declaration_changed}
    end
  end

  @doc "Validates the exact selected model and policy against an already-read contributed entry."
  @spec validate_contributed_selection(ModelSelection.t(), RouteEntry.t()) ::
          :ok | {:error, String.t()}
  def validate_contributed_selection(
        %ModelSelection{
          route: %Route{origin: {:contributed, route_id, model_id}},
          credential: %RouteOwned{route_id: route_id, account_ref: account}
        } = selection,
        %RouteEntry{spec: %{id: route_id}} = entry
      ) do
    with {:ok, model} <- RouteEntry.model(entry, model_id),
         {:ok, route} <- contributed_route(entry.spec, model),
         :ok <- contributed_declaration_unchanged(selection, route, entry.spec, model) do
      validate_contributed_account(route_id, account, entry.status)
    else
      {:error, :model_not_found} ->
        {:error,
         "#{selection.route.display_name} was removed from #{entry.spec.display_name}. Choose another model in /model."}

      _changed ->
        {:error,
         "The #{route_id} model route or its model declaration changed. Choose it again in /model."}
    end
  end

  @doc "Binds the first reported account when an unchecked selection (`account_ref: nil`) meets a ready route."
  @spec bind_initial_contributed_account(ModelSelection.t(), RouteEntry.t()) ::
          ModelSelection.t()
  def bind_initial_contributed_account(
        %ModelSelection{
          credential: %RouteOwned{route_id: route_id, account_ref: nil}
        } = selection,
        %RouteEntry{spec: %{id: route_id}, status: %RouteStatus{availability: {:ready, account}}}
      ) do
    case ModelSelection.build(
           %{id: selection.backend_id, module: selection.backend_module},
           selection.route,
           RouteOwned.new(route_id, account),
           selection.policy,
           selection.evidence
         ) do
      {:ok, bound} -> bound
      {:error, _reason} -> selection
    end
  end

  def bind_initial_contributed_account(selection, _entry), do: selection

  @spec validate_contributed_account(String.t(), String.t() | nil, RouteStatus.t()) ::
          :ok | {:error, String.t()}
  defp validate_contributed_account(_route_id, _account, %RouteStatus{
         availability: {:unavailable, _reason, remedy}
       }),
       do: {:error, remedy}

  defp validate_contributed_account(_route_id, nil, %RouteStatus{availability: :unknown}),
    do: :ok

  defp validate_contributed_account(route_id, account, %RouteStatus{availability: :unknown})
       when is_binary(account),
       do:
         {:error,
          "The #{route_id} model route has not confirmed its account yet. Choose it again in /model."}

  defp validate_contributed_account(_route_id, account, %RouteStatus{
         availability: {:ready, account}
       }),
       do: :ok

  defp validate_contributed_account(route_id, _account, %RouteStatus{
         availability: {:ready, _other}
       }),
       do: {:error, "The #{route_id} model route account changed. Choose it again in /model."}

  @spec route_declaration_unchanged(Route.t(), Route.t()) :: :ok | {:error, :declaration_changed}
  defp route_declaration_unchanged(expected, stored_route) do
    if Route.same_declaration?(expected, stored_route),
      do: :ok,
      else: {:error, :declaration_changed}
  end

  @spec stored_source(Stored.t(), keyword()) ::
          {:ok, source()} | {:error, term()}
  defp stored_source(
         %Stored{route: %Route{origin: {:catalog, provider, model_id}}},
         opts
       ) do
    case exact_catalog_model(provider, model_id, opts) do
      {:ok, model} -> {:ok, {:catalog, model}}
      error -> error
    end
  end

  # Apple selections saved before its route behavior was declared carry the catalog defaults.
  # Pre-change selections without stall_handling adopt the current route's stall setting.
  @spec stored_policy(Stored.t(), Route.t(), Policy.stall_handling()) :: Policy.t()
  defp stored_policy(%Stored{policy: policy}, %Route{request_provider: :apple}, stall_handling) do
    {:ok, policy} = Policy.with_behavior(policy, route_behavior(apple_source()))
    resolve_stored_stall_handling(policy, stall_handling)
  end

  defp stored_policy(%Stored{policy: policy}, _route, stall_handling),
    do: resolve_stored_stall_handling(policy, stall_handling)

  @spec resolve_stored_stall_handling(Policy.t(), Policy.stall_handling()) :: Policy.t()
  defp resolve_stored_stall_handling(%Policy{stall_handling: nil} = policy, stall_handling),
    do: Policy.with_stall_handling(policy, stall_handling)

  defp resolve_stored_stall_handling(%Policy{} = policy, _stall_handling), do: policy

  @spec stored_policy_matches?(Policy.t(), source()) :: boolean()
  defp stored_policy_matches?(policy, source) do
    expected_limits = limits(source)

    Map.take(policy.capabilities, [:tools, :images, :tool_result_images, :streaming]) ==
      capabilities(source) and
      policy.reasoning.options == reasoning_options(source) and
      Map.take(policy.limits, [:context, :input, :output]) == expected_limits and
      saved_output_within_limit?(policy.limits.request_output, expected_limits.output)
  end

  @spec saved_output_within_limit?(pos_integer(), pos_integer() | nil) :: boolean()
  defp saved_output_within_limit?(_requested, nil), do: true
  defp saved_output_within_limit?(requested, limit), do: requested <= limit

  @spec default_selection(context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp default_selection(context) do
    candidate_opts =
      context.opts
      |> Keyword.put(:backend_spec, context.spec)
      |> Keyword.put(:config, context.config)
      |> Keyword.put(:credential_snapshot, context.snapshot)
      |> Keyword.delete(:apple_discovery)
      |> Keyword.put_new(:codex_models, {:error, :not_loaded})

    case Enum.filter(candidates(candidate_opts), &ModelCandidate.selectable_by_default?/1) do
      [%ModelCandidate{selection: selection} | _rest] ->
        {:ok, selection}

      [] when is_struct(context.snapshot.oauth_ref, OAuth) ->
        route_error("Choose a model offered by your Codex account in /model.")

      [] ->
        {:error, :no_available_model}
    end
  end

  @spec resolve_raw_intent(map(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp resolve_raw_intent(intent, context) do
    requested_model = Map.get(intent, "model")

    case requested_model do
      "ms2_" <> _ -> resolve_selection_reference(requested_model, context)
      model when is_binary(model) and model != "" -> do_resolve_raw_intent(model, intent, context)
      _unconfigured -> default_selection(context)
    end
  end

  @spec do_resolve_raw_intent(String.t(), map(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp do_resolve_raw_intent(requested_model, intent, context) do
    exact_model = apply_legacy_provider_hint(requested_model, Map.get(intent, "provider"))

    case split_model_spec(exact_model) do
      {:ok, "apple", "system"} ->
        resolve_apple(intent, context)

      {:ok, "apple", _other} ->
        route_error("The only on-device Apple route is apple:system.")

      # Built-in provider names are reserved, so catalog references never consult the route registry.
      {:ok, prefix, model_id} when prefix not in @request_provider_names ->
        case fetch_route(prefix, context.opts) do
          {:ok, entry} -> resolve_contributed(entry, model_id, intent, context)
          {:error, _not_registered} -> resolve_hosted(exact_model, intent, context)
        end

      _hosted ->
        resolve_hosted(exact_model, intent, context)
    end
  end

  # Contributed routes resolve only through the registry; an unavailable route never becomes active.
  @spec resolve_contributed(RouteEntry.t(), String.t(), map(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp resolve_contributed(entry, model_id, intent, context) do
    with :ok <- contributed_backend(context.spec),
         {:ok, entry} <- load_route_catalog(entry, context.opts),
         :ok <- contributed_status_permits_selection(entry.status),
         {:ok, model} <- contributed_model(entry, model_id) do
      build_contributed_selection(entry, model, intent, context)
    end
  end

  @spec contributed_model(RouteEntry.t(), String.t()) ::
          {:ok, RouteModel.t()} | {:error, resolution_error()}
  defp contributed_model(entry, model_id) do
    case RouteEntry.model(entry, model_id) do
      {:ok, model} -> {:ok, model}
      {:error, :model_not_found} -> {:error, {:model_not_found, "#{entry.spec.id}:#{model_id}"}}
    end
  end

  @spec contributed_status_permits_selection(RouteStatus.t()) ::
          :ok | {:error, resolution_error()}
  defp contributed_status_permits_selection(%RouteStatus{
         availability: {:unavailable, _reason, remedy}
       }),
       do: route_error(remedy)

  defp contributed_status_permits_selection(%RouteStatus{}), do: :ok

  @spec build_contributed_selection(RouteEntry.t(), RouteModel.t(), map(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp build_contributed_selection(entry, model, intent, context) do
    credential = RouteOwned.new(entry.spec.id, RouteStatus.account_label(entry.status))

    with {:ok, route} <- contributed_route(entry.spec, model),
         {:ok, policy} <- contributed_policy(entry.spec, model, intent, context.config.max_tokens),
         {:ok, selection} <-
           ModelSelection.build(context.spec, route, credential, policy, Evidence.new()) do
      {:ok, selection}
    else
      {:error, reason} when is_tuple(reason) ->
        {:error, reason}

      {:error, reason} ->
        route_error(
          "The #{entry.spec.display_name} model route cannot be executed: #{MingaAgent.Redaction.format_error(reason)}."
        )
    end
  end

  @spec contributed_backend(Spec.t()) :: :ok | {:error, resolution_error()}
  defp contributed_backend(%Spec{id: "native", module: MingaAgent.Providers.Native}), do: :ok

  defp contributed_backend(_spec),
    do: route_error("Extension model routes require the Native agent backend.")

  @spec contributed_route(MingaAgent.InferenceRoute.Spec.t(), RouteModel.t()) ::
          {:ok, Route.t()} | {:error, term()}
  defp contributed_route(route_spec, %RouteModel{} = model) do
    with {:ok, execution} <-
           TextExecution.new(%{
             supported: true,
             family: "inference_route",
             wire_protocol: "inference_route",
             transport: "in_process",
             provider_model_id: model.id
           }) do
      Route.new(%{
        origin: {:contributed, route_spec.id, model.id},
        request_provider: :contributed,
        id: Route.contributed_id(route_spec.id, model.id),
        model_provider: route_spec.id,
        model_id: model.id,
        display_name: model.display_name,
        execution: execution,
        metadata: contributed_metadata(model),
        provider_label: route_spec.display_name
      })
    end
  end

  @spec contributed_metadata(RouteModel.t()) :: map()
  defp contributed_metadata(%RouteModel{} = model) do
    input = if model.images_in?, do: [:text, :image], else: [:text]

    %{
      limits: %{context: model.context_window, output: model.max_output},
      modalities: %{input: input, output: [:text]},
      capabilities: %{tools: %{enabled: model.tools?}, streaming: %{text: true}}
    }
  end

  @spec contributed_policy(RouteSpec.t(), RouteModel.t(), map(), pos_integer()) ::
          {:ok, Policy.t()} | {:error, resolution_error()}
  defp contributed_policy(%RouteSpec{} = spec, %RouteModel{} = model, intent, max_tokens) do
    options = model.reasoning_levels

    requested =
      Map.get(intent, "reasoning_effort") || Map.get(intent, "thinking") || List.first(options)

    if requested in options do
      %{
        reasoning: %{effort: requested, options: options},
        limits: %{
          context: model.context_window,
          input: nil,
          output: model.max_output,
          request_output: request_output_limit(max_tokens, model.max_output)
        },
        capabilities: contributed_capabilities(model),
        cost: %{},
        compaction: model.compaction,
        usage: model.usage,
        cost_mode: model.cost,
        stall_handling: spec.stall_handling
      }
      |> Policy.new()
      |> case do
        {:ok, policy} ->
          {:ok, policy}

        {:error, _reason} ->
          {:error, {:incompatible_selection, "The selected model has invalid policy metadata."}}
      end
    else
      {:error,
       {:incompatible_selection,
        "Thinking level #{inspect(requested)} is unavailable for #{model.display_name}. Available: #{Enum.join(options, ", ")}."}}
    end
  end

  @spec contributed_capabilities(RouteModel.t()) :: map()
  defp contributed_capabilities(%RouteModel{} = model) do
    %{
      tools: model.tools?,
      images: model.images_in?,
      tool_result_images: model.tool_result_images?,
      streaming: true
    }
  end

  @spec contributed_policy_matches?(Policy.t(), RouteSpec.t(), RouteModel.t()) :: boolean()
  defp contributed_policy_matches?(%Policy{} = policy, %RouteSpec{} = spec, %RouteModel{} = model) do
    policy.reasoning.options == model.reasoning_levels and
      policy.limits.context == model.context_window and
      policy.limits.output == model.max_output and
      policy.limits.request_output <= model.max_output and
      Map.from_struct(policy.capabilities) == contributed_capabilities(model) and
      policy.compaction == model.compaction and policy.usage == model.usage and
      policy.cost_mode == model.cost and
      policy.stall_handling in [nil, spec.stall_handling]
  end

  @spec fetch_route(String.t(), keyword()) :: {:ok, RouteEntry.t()} | {:error, resolution_error()}
  defp fetch_route(route_id, opts) do
    result =
      if Keyword.get(opts, :route_lookup) == :cached do
        InferenceRouteRegistry.cached_lookup(route_registry(opts), route_id)
      else
        InferenceRouteRegistry.lookup(route_registry(opts), route_id)
      end

    case result do
      {:ok, entry} -> {:ok, entry}
      {:error, :not_found} -> route_not_registered(route_id)
    end
  catch
    :exit, _reason -> route_not_registered(route_id)
  end

  @spec load_route_catalog(RouteEntry.t(), keyword()) ::
          {:ok, RouteEntry.t()} | {:error, resolution_error()}
  defp load_route_catalog(
         %RouteEntry{status: %RouteStatus{availability: {:unavailable, _, _}}} = entry,
         _opts
       ),
       do: {:ok, entry}

  defp load_route_catalog(%RouteEntry{models_pending?: true} = entry, opts) do
    case InferenceRouteRegistry.read_initial_catalog(entry) do
      {:ok, {status, models} = catalog} ->
        if Keyword.get(opts, :route_lookup) == :cached do
          loaded =
            entry
            |> RouteEntry.with_models(models)
            |> RouteEntry.with_status(RouteStatus.with_availability(entry.status, status))

          {:ok, loaded}
        else
          install_route_catalog(entry, catalog, opts)
        end

      {:error, _invalid} ->
        route_error("Could not read the saved #{entry.spec.display_name} models.")
    end
  end

  defp load_route_catalog(%RouteEntry{} = entry, _opts), do: {:ok, entry}

  @spec install_route_catalog(RouteEntry.t(), InferenceRouteRegistry.initial_catalog(), keyword()) ::
          {:ok, RouteEntry.t()} | {:error, resolution_error()}
  defp install_route_catalog(entry, catalog, opts) do
    case InferenceRouteRegistry.install_initial_catalog(route_registry(opts), entry, catalog) do
      {:ok, installed} -> {:ok, installed}
      {:error, :not_found} -> route_not_registered(entry.spec.id)
    end
  catch
    :exit, _reason -> route_not_registered(entry.spec.id)
  end

  @spec route_not_registered(String.t()) :: {:error, resolution_error()}
  defp route_not_registered(route_id),
    do: route_error(InferenceRouteRegistry.unregistered_message(route_id))

  @spec registered_routes(keyword()) :: [RouteEntry.t()]
  defp registered_routes(opts) do
    if Keyword.get(opts, :route_lookup) == :cached do
      InferenceRouteRegistry.cached_list(route_registry(opts))
    else
      InferenceRouteRegistry.list(route_registry(opts))
    end
  catch
    :exit, _reason -> []
  end

  @spec route_registry(keyword()) :: GenServer.server()
  defp route_registry(opts), do: Keyword.get(opts, :inference_routes, InferenceRouteRegistry)

  @spec resolve_hosted(String.t(), map(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp resolve_hosted(exact_model, intent, context) do
    with {:ok, requested_provider, model_id} <-
           exact_model_identity(exact_model, context.opts),
         source_provider = catalog_provider(requested_provider),
         {:ok, source} <- model_source(source_provider, model_id, context.opts),
         {:ok, credential} <-
           choose_credential(requested_provider, source_provider, intent, context),
         :ok <- credential_available(credential, context.snapshot, context.opts) do
      build_hosted_selection(source, source_provider, model_id, credential, intent, context)
    end
  end

  @spec build_hosted_selection(
          source(),
          String.t(),
          String.t(),
          ModelSelection.credential_ref(),
          map(),
          context()
        ) :: {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp build_hosted_selection(source, source_provider, model_id, credential, intent, context) do
    route_input = %{
      source: source,
      provider: source_provider,
      model_id: model_id,
      credential: credential
    }

    with {:ok, route} <- build_route(route_input, context),
         {:ok, policy} <- build_policy(source, intent, context.config.max_tokens),
         evidence = Evidence.new(),
         {:ok, selection} <-
           ModelSelection.build(context.spec, route, credential, policy, evidence),
         :ok <- validate_streaming(selection) do
      {:ok, selection}
    else
      {:error, reason} = error when is_tuple(reason) ->
        error

      {:error, reason} ->
        route_error(
          "The exact route cannot be executed by ReqLLM: #{MingaAgent.Redaction.format_error(reason)}. Check its protocol, limits, and capability declarations."
        )
    end
  end

  @type source :: {:catalog | :apple, map()}

  @spec resolve_apple(map(), context()) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp resolve_apple(intent, context) do
    with :ok <- apple_backend(context.spec),
         {:ok, :none} <- choose_from_profiles([:none], intent, "apple"),
         {:ok, limit} <- apple_context_limit(context.opts, nil) do
      build_apple_selection(intent, context, limit)
    end
  end

  @spec build_apple_selection(map(), context(), pos_integer() | nil) ::
          {:ok, ModelSelection.t()} | {:error, resolution_error()}
  defp build_apple_selection(intent, context, limit) do
    source = apple_source(limit)
    max_tokens = min(context.config.max_tokens, @apple_request_output)

    with :ok <- apple_backend(context.spec),
         {:ok, route} <- apple_route(source),
         {:ok, policy} <- build_policy(source, intent, max_tokens) do
      ModelSelection.build(context.spec, route, :none, policy, Evidence.new())
    end
  end

  @spec apple_backend(Spec.t()) :: :ok | {:error, resolution_error()}
  defp apple_backend(%Spec{id: "native", module: MingaAgent.Providers.Native}), do: :ok

  defp apple_backend(_spec),
    do: route_error("Apple Intelligence requires the Native agent backend.")

  # Config and restore validate exact route identity without starting a helper.
  # Interactive selection rechecks readiness on the connection effect worker.
  @spec apple_context_limit(keyword(), pos_integer() | nil) ::
          {:ok, pos_integer() | nil} | {:error, resolution_error()}
  defp apple_context_limit(opts, saved_limit) do
    if Keyword.get(opts, :require_apple_ready, false) do
      checked_apple_context_limit(opts)
    else
      {:ok, saved_limit}
    end
  end

  @spec checked_apple_context_limit(keyword()) ::
          {:ok, pos_integer()} | {:error, resolution_error()}
  defp checked_apple_context_limit(opts) do
    readiness =
      Keyword.get_lazy(opts, :apple_selection_readiness, fn -> apple_availability(opts) end)

    case readiness do
      {:ok, limit} when is_integer(limit) and limit > 0 -> {:ok, limit}
      {:error, reason} -> route_error(apple_unavailable_message(reason))
    end
  end

  @spec apple_source(pos_integer() | nil) :: source()
  defp apple_source(limit \\ nil) do
    {:apple,
     %{
       limits: %{context: limit},
       modalities: %{input: [:text], output: [:text]},
       capabilities: %{tools: %{enabled: true}, streaming: %{text: true}}
     }}
  end

  @spec apple_route(source()) :: {:ok, Route.t()} | {:error, term()}
  defp apple_route(source) do
    with {:ok, execution} <-
           TextExecution.new(%{
             supported: true,
             family: "apple_foundation_models",
             wire_protocol: "apple_foundation_models",
             transport: "in_process",
             provider_model_id: "system"
           }) do
      Route.new(%{
        origin: {:local, "apple", "system"},
        request_provider: :apple,
        id: "apple/system",
        model_provider: "apple",
        model_id: "system",
        display_name: "Apple Intelligence (On Device)",
        execution: execution,
        metadata: source_metadata(source),
        provider_label: "Apple"
      })
    end
  end

  @spec model_source(String.t(), String.t(), keyword()) ::
          {:ok, source()} | {:error, resolution_error()}
  defp model_source(provider, model_id, opts) do
    case exact_catalog_model(provider, model_id, opts) do
      {:ok, model} -> {:ok, {:catalog, model}}
      {:error, :not_found} -> {:error, {:model_not_found, "#{provider}:#{model_id}"}}
    end
  end

  @spec choose_credential(String.t(), String.t(), map(), context()) ::
          {:ok, ModelSelection.credential_ref()} | {:error, resolution_error()}
  defp choose_credential(
         "openai_codex",
         _source_provider,
         intent,
         context
       ) do
    choose_from_profiles(oauth_profiles(context.snapshot), intent, "openai_codex")
  end

  defp choose_credential(
         _requested_provider,
         source_provider,
         intent,
         context
       ) do
    profiles = catalog_credential_profiles(source_provider, context.snapshot)
    choose_from_profiles(profiles, intent, source_provider)
  end

  @spec choose_from_profiles([ModelSelection.credential_ref()], map(), String.t()) ::
          {:ok, ModelSelection.credential_ref()} | {:error, resolution_error()}
  defp choose_from_profiles(profiles, intent, provider) do
    requested_id = Map.get(intent, "selection_credential")
    requested_auth = normalize_auth_mode(Map.get(intent, "auth_mode"))

    filtered = filter_profiles(profiles, requested_id, requested_auth)

    case filtered do
      [credential] ->
        {:ok, credential}

      [] when is_binary(requested_id) ->
        {:error, {:credential_unavailable, requested_id}}

      [] ->
        {:error, {:credential_unavailable, "#{provider}:configured-profile"}}

      _ambiguous ->
        {:error,
         {:invalid_model_selection,
          "Model #{inspect(Map.get(intent, "model"))} has multiple credential routes. Choose an exact route from /model."}}
    end
  end

  @spec filter_profiles([ModelSelection.credential_ref()], term(), atom() | :invalid | nil) ::
          [ModelSelection.credential_ref()]
  defp filter_profiles(_profiles, _requested_id, :invalid), do: []

  defp filter_profiles(profiles, requested_id, requested_auth) do
    Enum.filter(profiles, fn credential ->
      (is_nil(requested_id) or ModelSelection.credential_id(credential) == requested_id) and
        (is_nil(requested_auth) or credential_auth_mode(credential) == requested_auth)
    end)
  end

  @spec catalog_credential_profiles(String.t(), Snapshot.t()) :: [ModelSelection.credential_ref()]
  defp catalog_credential_profiles(provider, snapshot) do
    api_key_profiles(provider, snapshot) ++
      if(provider == "openai", do: oauth_profiles(snapshot), else: [])
  end

  @spec api_key_profiles(String.t(), Snapshot.t()) :: [ApiKey.t()]
  defp api_key_profiles(provider, snapshot) do
    case Snapshot.provider_source(snapshot, provider) do
      source when source in [:env, :file] -> [ApiKey.new(provider, source)]
      nil -> []
    end
  end

  @spec oauth_profiles(Snapshot.t()) :: [OAuth.t()]
  defp oauth_profiles(%Snapshot{oauth_ref: %OAuth{} = ref}), do: [ref]
  defp oauth_profiles(%Snapshot{}), do: []

  @spec credential_available(ModelSelection.credential_ref(), Snapshot.t(), keyword()) ::
          :ok | {:error, resolution_error()}
  defp credential_available(
         %ApiKey{provider: provider, source: source} = credential,
         snapshot,
         _opts
       ) do
    if Snapshot.provider_source(snapshot, provider) == source do
      :ok
    else
      {:error, {:credential_unavailable, ModelSelection.credential_id(credential)}}
    end
  end

  defp credential_available(%OAuth{} = credential, snapshot, opts),
    do: validate_current_oauth(credential, Snapshot.oauth_ref(snapshot), opts)

  defp credential_available(:none, _snapshot, _opts), do: :ok

  defp credential_available(%RouteOwned{route_id: route_id} = credential, _snapshot, opts) do
    with {:ok, entry} <- fetch_route(route_id, opts),
         {:ok, loaded} <- load_route_catalog(entry, opts) do
      route_owned_available(credential, loaded)
    end
  end

  # An unchecked route keeps its saved account until a check reports otherwise.
  @spec route_owned_available(RouteOwned.t(), RouteEntry.t()) ::
          :ok | {:error, resolution_error()}
  defp route_owned_available(_credential, %RouteEntry{
         status: %RouteStatus{availability: {:unavailable, _reason, remedy}}
       }),
       do: route_error(remedy)

  defp route_owned_available(%RouteOwned{account_ref: account}, %RouteEntry{
         status: %RouteStatus{availability: {:ready, account}}
       }),
       do: :ok

  defp route_owned_available(_credential, %RouteEntry{
         spec: route_spec,
         status: %RouteStatus{availability: {:ready, _other_account}}
       }),
       do:
         correction(
           "#{route_spec.display_name} is signed in to a different account. Choose the model again in /model."
         )

  defp route_owned_available(_credential, %RouteEntry{
         status: %RouteStatus{availability: :unknown}
       }),
       do: :ok

  @spec validate_current_oauth(OAuth.t(), OAuth.t() | nil, keyword()) ::
          :ok | {:error, resolution_error()}
  defp validate_current_oauth(credential, %OAuth{} = current, opts) do
    with :ok <- compare_oauth_ref(credential, current) do
      if Keyword.get(opts, :candidate_resolution, false),
        do: :ok,
        else: pin_and_compare_oauth(current, opts)
    end
  end

  defp validate_current_oauth(credential, nil, _opts),
    do: {:error, {:credential_unavailable, ModelSelection.credential_id(credential)}}

  @spec pin_and_compare_oauth(OAuth.t(), keyword()) :: :ok | {:error, resolution_error()}
  defp pin_and_compare_oauth(credential, opts) do
    path = credential.oauth_path || Keyword.get(opts, :oauth_path, Credentials.oauth_path())

    case Credentials.pin_oauth(:openai_codex, path) do
      {:ok, current} ->
        compare_oauth_ref(credential, current)

      {:error, _reason} ->
        {:error, {:credential_unavailable, ModelSelection.credential_id(credential)}}
    end
  end

  @spec compare_oauth_ref(OAuth.t(), OAuth.t()) :: :ok | {:error, resolution_error()}
  defp compare_oauth_ref(expected, current) do
    exact_source? = expected.source_id == current.source_id

    if expected.provider == current.provider and
         expected.provider_key == current.provider_key and
         expected.account_id == current.account_id and exact_source? do
      :ok
    else
      {:error, {:credential_unavailable, ModelSelection.credential_id(expected)}}
    end
  end

  @spec build_route(map(), context()) :: {:ok, Route.t()} | {:error, resolution_error()}
  defp build_route(
         %{source: source, provider: provider, model_id: model_id, credential: %OAuth{}},
         _context
       ) do
    case TextExecution.new(%{
           supported: true,
           family: "openai_responses_compatible",
           wire_protocol: "openai_codex_responses",
           transport: "http",
           provider_model_id: provider_model_id(source, model_id),
           base_url: "https://chatgpt.com/backend-api",
           path: "/codex/responses"
         }) do
      {:ok, execution} ->
        route(source, %{
          provider: provider,
          model_id: model_id,
          request_provider: :openai_codex,
          provider_label: @codex_provider_label,
          execution: execution
        })

      {:error, _reason} ->
        route_error("The OpenAI Codex execution route is invalid.")
    end
  end

  defp build_route(
         %{source: {:catalog, model} = source, provider: provider, model_id: model_id},
         context
       ) do
    with {:ok, execution} <- catalog_execution(model, provider, context),
         {:ok, request_provider} <- catalog_request_provider(provider) do
      route(source, %{
        provider: provider,
        model_id: model_id,
        request_provider: request_provider,
        provider_label: catalog_provider_label(provider, context.opts),
        execution: execution
      })
    end
  end

  @spec route(source(), map()) :: {:ok, Route.t()} | {:error, resolution_error()}
  defp route(source, route_data) do
    provider = route_data.provider
    model_id = route_data.model_id

    attrs = %{
      origin: {:catalog, provider, model_id},
      request_provider: route_data.request_provider,
      id: route_id(route_data.request_provider, model_id),
      model_provider: provider,
      model_id: model_id,
      display_name: display_name(source, model_id),
      execution: route_data.execution,
      metadata: source_metadata(source),
      provider_label: route_data.provider_label
    }

    case Route.new(attrs) do
      {:ok, route} ->
        {:ok, route}

      {:error, _reason} ->
        route_error(
          "The selected provider, protocol, endpoint, and path do not form a supported ReqLLM route."
        )
    end
  end

  @spec catalog_execution(map(), String.t(), context()) ::
          {:ok, TextExecution.t()} | {:error, resolution_error()}
  defp catalog_execution(model, provider, context) do
    text = model |> value("execution") |> value("text")
    effective_base_url = catalog_base_url(provider, text, model, context)

    attrs = %{
      supported: value(text, "supported"),
      family: value(text, "family"),
      wire_protocol: value(text, "wire_protocol"),
      transport: value(text, "transport") || "http",
      provider_model_id:
        value(text, "provider_model_id") ||
          provider_model_id({:catalog, model}, value(model, "id")),
      base_url: effective_base_url,
      path: value(text, "path")
    }

    case TextExecution.new(attrs) do
      {:ok, execution} ->
        {:ok, execution}

      {:error, _reason} ->
        route_error(
          "The catalog entry has no complete supported text execution contract. Choose another model."
        )
    end
  end

  @spec catalog_base_url(String.t(), term(), map(), context()) :: String.t() | nil
  defp catalog_base_url(provider, text, model, context) do
    value(text, "base_url") || value(model, "base_url") ||
      provider_endpoint(provider, context.opts)
  end

  @spec catalog_request_provider(String.t()) ::
          {:ok, Route.request_provider()} | {:error, resolution_error()}
  defp catalog_request_provider(provider) do
    case Enum.find(@request_providers, &(Atom.to_string(&1) == provider)) do
      nil -> route_error("Provider #{inspect(provider)} has no installed exact ReqLLM adapter.")
      request_provider -> {:ok, request_provider}
    end
  end

  @spec build_policy(source(), map(), pos_integer()) ::
          {:ok, Policy.t()} | {:error, resolution_error()}
  defp build_policy(source, intent, max_tokens) do
    options = reasoning_options(source)

    requested =
      Map.get(intent, "reasoning_effort") || Map.get(intent, "thinking") || List.first(options)

    limits = limits(source)
    capabilities = capabilities(source)

    if requested in options do
      attrs = %{
        reasoning: %{effort: requested, options: options},
        limits: %{
          context: limits.context,
          input: limits.input,
          output: limits.output,
          request_output: request_output_limit(max_tokens, limits.output)
        },
        capabilities: capabilities,
        cost: cost(source)
      }

      attrs = Map.merge(attrs, route_behavior(source))

      case Policy.new(attrs) do
        {:ok, policy} ->
          {:ok, policy}

        {:error, _reason} ->
          {:error, {:incompatible_selection, "The selected model has invalid policy metadata."}}
      end
    else
      {:error,
       {:incompatible_selection,
        "Thinking level #{inspect(requested)} is unavailable for this exact model route. Available: #{Enum.join(options, ", ")}."}}
    end
  end

  @spec validate_streaming(ModelSelection.t()) :: :ok | {:error, resolution_error()}
  defp validate_streaming(
         %ModelSelection{policy: %{capabilities: %{streaming: false}}} = selection
       ) do
    {:error,
     {:incompatible_selection,
      "#{selection.route.display_name} does not support streaming text responses."}}
  end

  defp validate_streaming(_selection), do: :ok

  @spec build_candidates(map()) :: [ModelCandidate.t()]
  defp build_candidates(context) do
    inventory = Keyword.get(context.opts, :codex_models, :unchecked)

    context.opts
    |> candidate_models(context.snapshot)
    |> Enum.reduce(apple_candidates(context), fn model, selections ->
      catalog_candidate_selections(model, context, inventory, selections)
    end)
    |> Enum.map(&{&1, nil})
    |> Kernel.++(contributed_candidates(context))
    |> Enum.uniq_by(fn {selection, _route} -> ModelSelection.id(selection) end)
    |> Enum.map(fn {selection, route} ->
      ModelCandidate.new(selection, context.favorites, context.current_id, route)
    end)
    |> Enum.sort_by(&candidate_sort_key/1)
  end

  # Unavailable route models are listed too, so the picker can show the route's own remedy.
  @spec contributed_candidates(context()) :: [
          {ModelSelection.t(), ModelCandidate.inference_route()}
        ]
  defp contributed_candidates(context) do
    case contributed_backend(context.spec) do
      :ok -> Enum.flat_map(registered_routes(context.opts), &route_candidates(&1, context))
      {:error, _reason} -> []
    end
  end

  @spec route_candidates(RouteEntry.t(), context()) :: [
          {ModelSelection.t(), ModelCandidate.inference_route()}
        ]
  defp route_candidates(entry, context) do
    route = %{display_name: entry.spec.display_name, status: entry.status}

    Enum.flat_map(entry.models, fn model ->
      case build_contributed_selection(entry, model, %{}, context) do
        {:ok, selection} ->
          [{selection, route}]

        {:error, reason} ->
          Minga.Log.warning(
            :agent,
            "Model route #{entry.spec.id}:#{model.id} is not selectable: #{MingaAgent.Redaction.format_error(reason)}"
          )

          []
      end
    end)
  end

  @spec apple_candidates(context()) :: [ModelSelection.t()]
  defp apple_candidates(context) do
    with {:ok, limit} when is_integer(limit) and limit > 0 <-
           Keyword.get(context.opts, :apple_discovery),
         {:ok, selection} <- build_apple_selection(%{}, context, limit) do
      [selection]
    else
      _unavailable -> []
    end
  end

  # The epoch index groups selectable models by provider, so listing never
  # traverses unrelated providers or rechecks the catalog's static metadata.
  @spec candidate_models(keyword(), Snapshot.t()) :: [map()]
  defp candidate_models(opts, snapshot) do
    index = model_index(opts)

    @request_provider_names
    |> Enum.reject(&(&1 == "openai_codex"))
    |> Enum.flat_map(fn provider ->
      if catalog_credential_profiles(provider, snapshot) == [],
        do: [],
        else: Map.get(index.by_provider, provider, [])
    end)
  end

  @spec catalog_candidate_selections(
          map(),
          context(),
          CodexModels.result() | :unchecked,
          [ModelSelection.t()]
        ) :: [ModelSelection.t()]
  defp catalog_candidate_selections(model, context, inventory, selections) do
    provider = provider_string(model)
    model_id = canonical_model_id(model)
    # Use the same exact lookup as manual resolution, including alias precedence.
    {:ok, source} = model_source(provider, model_id, context.opts)

    Enum.reduce(
      catalog_credential_profiles(provider, context.snapshot),
      selections,
      fn credential, acc ->
        maybe_catalog_selection(source, provider, model_id, credential, context, inventory, acc)
      end
    )
  end

  @spec maybe_catalog_selection(
          source(),
          String.t(),
          String.t(),
          ModelSelection.credential_ref(),
          context(),
          CodexModels.result() | :unchecked,
          [ModelSelection.t()]
        ) :: [ModelSelection.t()]
  defp maybe_catalog_selection(source, provider, model_id, credential, context, inventory, acc) do
    if candidate_available?(credential, source, model_id, inventory) do
      case build_hosted_selection(source, provider, model_id, credential, %{}, context) do
        {:ok, selection} -> [selection | acc]
        {:error, _unavailable} -> acc
      end
    else
      acc
    end
  end

  @spec selectable_catalog_model?(map()) :: boolean()
  defp selectable_catalog_model?(model) do
    value(model, "deprecated") != true and value(model, "retired") != true and
      value(model, "catalog_only") != true and text_output?(value(model, "modalities")) and
      complete_text_execution?(model)
  end

  @spec complete_text_execution?(map()) :: boolean()
  defp complete_text_execution?(model) do
    text = model |> value("execution") |> value("text")

    value(text, "supported") == true and
      value(text, "transport") in [nil, "http"] and
      Enum.all?(~w(family wire_protocol path), fn key ->
        present_string?(value(text, key))
      end) and present_string?(provider_model_id({:catalog, model}, value(model, "id")))
  end

  @spec text_output?(term()) :: boolean()
  defp text_output?(modalities) when is_map(modalities) do
    outputs = value(modalities, "output")
    is_list(outputs) and (:text in outputs or "text" in outputs)
  end

  defp text_output?(_modalities), do: false

  @spec reasoning_options(source()) :: [String.t()]
  defp reasoning_options({:apple, _model}), do: ["off"]

  defp reasoning_options({:catalog, model}) do
    reasoning = model |> value("capabilities") |> value("reasoning")
    effort = value(reasoning, "effort")
    thinking = value(reasoning, "thinking")
    effort_values = if value(effort, "supported") == true, do: value(effort, "values"), else: nil

    thinking_values =
      if value(thinking, "supported") == true, do: value(thinking, "types"), else: nil

    canonical = effort_values || thinking_values
    fallback = model |> value("extra") |> value("reasoning_options")
    disable? = value(thinking, "disable_supported") == true
    normalize_reasoning_options(canonical || fallback, disable?)
  end

  @spec normalize_reasoning_options(term(), boolean()) :: [String.t()]
  defp normalize_reasoning_options(options, disable?) do
    normalized =
      options
      |> List.wrap()
      |> Enum.flat_map(&reasoning_values/1)
      |> Enum.map(&to_string/1)
      |> Enum.filter(&(&1 in @reasoning_efforts))
      |> Enum.uniq()

    case normalized do
      [] ->
        ["off"]

      controls ->
        controls = if disable? and "none" not in controls, do: ["none" | controls], else: controls
        ["default" | controls]
    end
  end

  @spec reasoning_values(term()) :: [String.t() | atom()]
  defp reasoning_values(value) when is_binary(value) or is_atom(value), do: [value]
  defp reasoning_values(value) when is_map(value), do: List.wrap(value(value, "values"))
  defp reasoning_values(_value), do: []

  @spec limits(source()) :: map()
  defp limits({_kind, model}) do
    raw = value(model, "limits") || %{}

    %{
      context: positive(value(raw, "context")),
      input: positive(value(raw, "input")),
      output: positive(value(raw, "output"))
    }
  end

  @spec capabilities(source()) :: %{
          tools: ModelSelection.capability(),
          images: ModelSelection.capability(),
          tool_result_images: ModelSelection.capability(),
          streaming: ModelSelection.capability()
        }
  defp capabilities({_source, model}) do
    caps = value(model, "capabilities")
    modalities = value(model, "modalities")
    images = image_capability(value(modalities, "input"))

    %{
      tools: nested_capability(value(caps, "tools"), "enabled"),
      images: images,
      tool_result_images: catalog_tool_result_images(model, caps, images),
      streaming: nested_capability(value(caps, "streaming"), "text")
    }
  end

  @spec catalog_tool_result_images(map(), term(), ModelSelection.capability()) ::
          ModelSelection.capability()
  defp catalog_tool_result_images(_model, _caps, images) when images != true, do: false

  defp catalog_tool_result_images(model, caps, true) do
    protocol =
      model
      |> value("execution")
      |> value("text")
      |> value("wire_protocol")

    catalog_tool_result_images_for_protocol(
      protocol,
      configured_capability(caps, "tool_result_images")
    )
  end

  @spec catalog_tool_result_images_for_protocol(String.t() | nil, ModelSelection.capability()) ::
          ModelSelection.capability()
  defp catalog_tool_result_images_for_protocol(protocol, _explicit)
       when protocol in ["anthropic_messages", "openai_responses", "openai_codex_responses"],
       do: true

  defp catalog_tool_result_images_for_protocol("google_generate_content", true), do: true
  defp catalog_tool_result_images_for_protocol("google_generate_content", _explicit), do: false
  defp catalog_tool_result_images_for_protocol("openai_chat", _explicit), do: false
  defp catalog_tool_result_images_for_protocol(_protocol, _explicit), do: :unknown

  @spec configured_capability(term(), String.t()) :: ModelSelection.capability()
  defp configured_capability(configured, key) when is_map(configured),
    do: boolean_or_unknown(value(configured, key))

  defp configured_capability(_configured, _key), do: :unknown

  @spec nested_capability(term(), String.t()) :: ModelSelection.capability()
  defp nested_capability(value, _key) when is_boolean(value), do: value
  defp nested_capability(value, key) when is_map(value), do: boolean_or_unknown(value(value, key))
  defp nested_capability(_value, _key), do: :unknown

  @spec image_capability(term()) :: ModelSelection.capability()
  defp image_capability(inputs) when is_list(inputs), do: :image in inputs or "image" in inputs
  defp image_capability(_inputs), do: :unknown

  @spec boolean_or_unknown(term()) :: ModelSelection.capability()
  defp boolean_or_unknown(value) when is_boolean(value), do: value
  defp boolean_or_unknown(_value), do: :unknown

  @spec source_metadata(source()) :: map()
  defp source_metadata(source) do
    {_kind, model} = source

    %{
      limits: value(model, "limits"),
      modalities: value(model, "modalities"),
      capabilities: value(model, "capabilities"),
      cost: value(model, "cost")
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  @spec request_output_limit(pos_integer(), pos_integer() | nil) :: pos_integer()
  defp request_output_limit(configured, model_limit) when is_integer(model_limit),
    do: min(configured, model_limit)

  defp request_output_limit(configured, nil), do: configured

  @spec apply_legacy_provider_hint(String.t(), term()) :: String.t()
  defp apply_legacy_provider_hint(model, provider) when is_binary(provider) do
    normalized_provider = String.downcase(provider)

    case split_model_spec(model) do
      :bare ->
        if normalized_provider in @request_provider_names do
          "#{normalized_provider}:#{model}"
        else
          model
        end

      _explicit ->
        model
    end
  end

  defp apply_legacy_provider_hint(model, _provider), do: model

  @spec exact_model_identity(String.t(), keyword()) ::
          {:ok, String.t(), String.t()} | {:error, resolution_error()}
  defp exact_model_identity(model, opts) do
    case split_model_spec(model) do
      {:ok, provider, id} ->
        {:ok, provider, id}

      :bare ->
        unique_bare_identity(model, model_index(opts))

      :error ->
        {:error,
         {:invalid_model_selection,
          "Model #{inspect(model)} must be provider:model (or model@provider)."}}
    end
  end

  @spec unique_bare_identity(String.t(), catalog_index()) ::
          {:ok, String.t(), String.t()} | {:error, resolution_error()}
  defp unique_bare_identity(id, index) do
    case Map.get(index.by_bare_id, id) do
      nil ->
        {:error, {:model_not_found, id}}

      :ambiguous ->
        {:error,
         {:invalid_model_selection,
          "Model #{inspect(id)} is ambiguous. Use provider:model to choose an exact route."}}

      model ->
        {:ok, provider_string(model), canonical_model_id(model)}
    end
  end

  @spec split_model_spec(String.t()) :: {:ok, String.t(), String.t()} | :bare | :error
  defp split_model_spec(model) do
    has_at = String.contains?(model, "@")
    has_colon = String.contains?(model, ":")

    case {has_at, has_colon} do
      {true, false} -> split_exact(model, "@", :model_first)
      {false, true} -> split_exact(model, ":", :provider_first)
      {false, false} -> :bare
      {true, true} -> :error
    end
  end

  @spec split_exact(String.t(), String.t(), :model_first | :provider_first) ::
          {:ok, String.t(), String.t()} | :error
  defp split_exact(value, separator, order) do
    case String.split(value, separator, parts: 2) do
      [left, right] when left != "" and right != "" -> split_order(left, right, order)
      _invalid -> :error
    end
  end

  @spec split_order(String.t(), String.t(), :model_first | :provider_first) ::
          {:ok, String.t(), String.t()}
  defp split_order(left, right, :model_first), do: {:ok, String.downcase(right), left}
  defp split_order(left, right, :provider_first), do: {:ok, String.downcase(left), right}

  @spec exact_catalog_model(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, :not_found}
  defp exact_catalog_model(provider, model_id, opts) do
    index = model_index(opts)

    case Map.get(index.by_key, {provider, model_id}) do
      nil -> {:error, :not_found}
      model -> {:ok, model}
    end
  end

  # The packaged catalog changes only when LLMDB loads a new snapshot, so its
  # index is built once per catalog epoch and shared by every session start.
  # An injected `:models` list is indexed directly and never cached.
  @spec model_index(keyword()) :: catalog_index()
  defp model_index(opts) do
    Keyword.get_lazy(opts, :catalog_index, fn ->
      case Keyword.fetch(opts, :models) do
        {:ok, catalog} -> catalog_index(catalog)
        :error -> cached_catalog_index(LLMDB.epoch())
      end
    end)
  end

  @spec cached_catalog_index(non_neg_integer()) :: catalog_index()
  defp cached_catalog_index(epoch) do
    case :persistent_term.get(@catalog_index_key, nil) do
      {^epoch, index} when epoch != 0 ->
        index

      _stale ->
        catalog = LLMDB.models()
        loaded_epoch = LLMDB.epoch()
        index = catalog_index(catalog)

        if loaded_epoch != 0 and (epoch == 0 or epoch == loaded_epoch) and
             LLMDB.epoch() == loaded_epoch do
          :persistent_term.put(@catalog_index_key, {loaded_epoch, index})
        end

        index
    end
  end

  @spec catalog_index([map()]) :: catalog_index()
  defp catalog_index(catalog) do
    index =
      Enum.reduce(catalog, %{by_key: %{}, by_bare_id: %{}, by_provider: %{}}, fn model, index ->
        provider = provider_string(model)

        index =
          Enum.reduce(catalog_model_identifiers(model), index, fn identifier, entries ->
            %{
              entries
              | by_key: Map.put_new(entries.by_key, {provider, identifier}, model),
                by_bare_id:
                  Map.update(entries.by_bare_id, identifier, model, fn _ -> :ambiguous end)
            }
          end)

        if provider in @request_provider_names and selectable_catalog_model?(model) do
          %{index | by_provider: Map.update(index.by_provider, provider, [model], &[model | &1])}
        else
          index
        end
      end)

    %{
      index
      | by_provider:
          Map.new(index.by_provider, fn {provider, models} ->
            {provider, Enum.reverse(models)}
          end)
    }
  end

  @spec catalog_model_identifiers(map()) :: [String.t()]
  defp catalog_model_identifiers(model) do
    ([canonical_model_id(model), value(model, "model"), value(model, "provider_model_id")] ++
       List.wrap(value(model, "aliases")))
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  @spec canonical_model_id(map()) :: String.t()
  defp canonical_model_id(model) do
    id = value(model, "id")
    String.replace_prefix(id, provider_string(model) <> "/", "")
  end

  @spec provider_model_id(source(), String.t()) :: String.t()
  defp provider_model_id({_kind, model}, fallback) do
    value(model, "provider_model_id") || value(model, "model") || fallback
  end

  @spec provider_string(map()) :: String.t()
  defp provider_string(model) do
    provider = value(model, "provider") || value(model, "id")

    case provider do
      value when is_atom(value) -> Atom.to_string(value)
      value when is_binary(value) -> String.split(value, "/", parts: 2) |> List.first()
    end
  end

  @spec catalog_provider(String.t()) :: String.t()
  defp catalog_provider("openai_codex"), do: "openai"
  defp catalog_provider(provider), do: provider

  @spec display_name(source(), String.t()) :: String.t()
  defp display_name({_kind, model}, fallback), do: value(model, "name") || fallback

  # Apple's on-device model has no history compaction and reports no token usage of its own.
  @spec route_behavior(source()) :: %{compaction: Policy.compaction(), usage: Policy.usage()}
  defp route_behavior({:apple, _model}), do: %{compaction: :unsupported, usage: :none}
  defp route_behavior({:catalog, _model}), do: %{compaction: :native, usage: :tokens}

  @spec cost(source()) :: map()
  defp cost({_kind, model}) do
    case value(model, "cost") do
      cost when is_map(cost) -> cost
      _missing -> %{}
    end
  end

  @spec route_id(Route.request_provider(), String.t()) :: String.t()
  defp route_id(request_provider, model_id), do: "#{request_provider}/#{model_id}"

  @spec credential_auth_mode(ModelSelection.credential_ref()) :: :api_key | :oauth | :none
  defp credential_auth_mode(%ApiKey{}), do: :api_key
  defp credential_auth_mode(%OAuth{}), do: :oauth
  defp credential_auth_mode(:none), do: :none

  @spec normalize_auth_mode(term()) :: :api_key | :oauth | :none | :invalid | nil
  defp normalize_auth_mode(nil), do: nil
  defp normalize_auth_mode(value) when value in [:api_key, "api_key"], do: :api_key
  defp normalize_auth_mode(value) when value in [:oauth, "oauth"], do: :oauth
  defp normalize_auth_mode(value) when value in [:none, "none"], do: :none
  defp normalize_auth_mode(_value), do: :invalid

  @spec backend_spec(keyword()) :: {:ok, Spec.t()} | {:error, resolution_error()}
  defp backend_spec(opts) do
    case Keyword.get(opts, :backend_spec) do
      %Spec{} = spec ->
        {:ok, spec}

      nil ->
        lookup_backend(
          Keyword.get(opts, :registry, ProviderRegistry),
          Keyword.get(opts, :backend_id, "native")
        )
    end
  end

  @spec lookup_backend(GenServer.server(), String.t()) ::
          {:ok, Spec.t()} | {:error, resolution_error()}
  defp lookup_backend(registry, id) do
    case ProviderRegistry.lookup(registry, id) do
      {:ok, %{spec: spec}} -> {:ok, spec}
      {:error, _reason} -> {:error, {:backend_unavailable, id}}
    end
  catch
    :exit, _reason -> {:error, {:backend_unavailable, id}}
  end

  @spec provider_endpoint(String.t(), keyword()) :: String.t() | nil
  defp provider_endpoint(provider, opts),
    do: provider |> catalog_provider(opts) |> provider_base_url()

  # The catalog's human name for a provider, such as "Anthropic"; the provider id when the catalog has none.
  @spec catalog_provider_label(String.t(), keyword()) :: String.t()
  defp catalog_provider_label(provider, opts) do
    case provider |> catalog_provider(opts) |> value("name") do
      name when is_binary(name) and name != "" -> name
      _missing -> provider
    end
  end

  @spec catalog_provider(String.t(), keyword()) :: term()
  defp catalog_provider(provider, opts) do
    case Keyword.get(opts, :providers) do
      providers when is_list(providers) ->
        Enum.find(providers, &(provider_string(&1) == provider))

      _runtime ->
        with provider_atom when is_atom(provider_atom) and not is_nil(provider_atom) <-
               existing_provider_atom(provider),
             {:ok, catalog_provider} <- LLMDB.provider(provider_atom) do
          catalog_provider
        else
          _missing -> nil
        end
    end
  end

  @spec provider_base_url(term()) :: String.t() | nil
  defp provider_base_url(nil), do: nil

  defp provider_base_url(provider),
    do: provider |> value("runtime") |> value("base_url") || value(provider, "base_url")

  @spec existing_provider_atom(String.t()) :: atom() | nil
  defp existing_provider_atom(provider),
    do: Enum.find(@request_providers, &(Atom.to_string(&1) == provider))

  @spec candidate_sort_key(ModelCandidate.t()) :: tuple()
  defp candidate_sort_key(%ModelCandidate{selection: selection} = candidate) do
    {
      if(candidate.current, do: 0, else: 1),
      if(candidate.favorite, do: 0, else: 1),
      selection.route.model_provider,
      String.downcase(selection.route.display_name),
      selection.route.execution.wire_protocol,
      ModelSelection.credential_id(selection.credential)
    }
  end

  @spec current_selection_id(term()) :: String.t() | nil
  defp current_selection_id(%ModelSelection{} = selection), do: ModelSelection.id(selection)
  defp current_selection_id(value) when is_binary(value), do: value
  defp current_selection_id(_value), do: nil

  @spec value(term(), String.t()) :: term()
  defp value(nil, _key), do: nil

  defp value(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, result} -> result
      :error -> value_from_atom_key(map, key)
    end
  end

  defp value(_other, _key), do: nil

  @spec value_from_atom_key(map(), String.t()) :: term()
  defp value_from_atom_key(map, key) do
    Map.get(map, String.to_existing_atom(key))
  rescue
    ArgumentError -> nil
  end

  @spec string_key_map(map()) :: map()
  defp string_key_map(map) do
    Map.new(map, fn {key, nested} ->
      string_key = if is_atom(key), do: Atom.to_string(key), else: key

      value =
        if is_map(nested) and not is_struct(nested), do: string_key_map(nested), else: nested

      {string_key, value}
    end)
  end

  @spec positive(term()) :: pos_integer() | nil
  defp positive(value) when is_integer(value) and value > 0, do: value
  defp positive(_value), do: nil

  @spec present_string?(term()) :: boolean()
  defp present_string?(value), do: is_binary(value) and value != ""

  @spec route_error(String.t()) :: {:error, resolution_error()}
  defp route_error(message), do: {:error, {:route_unavailable, message}}

  @spec correction(String.t()) :: {:error, resolution_error()}
  defp correction(message), do: {:error, {:selection_correction_required, message}}

  @spec candidate_available?(
          ModelSelection.credential_ref(),
          source(),
          String.t(),
          CodexModels.result() | :unchecked
        ) :: boolean()
  defp candidate_available?(%OAuth{} = credential, source, model_id, {:ok, inventory}),
    do: CodexModels.permits?(inventory, credential, provider_model_id(source, model_id))

  defp candidate_available?(%OAuth{}, _source, _model_id, {:error, _reason}), do: false
  defp candidate_available?(_credential, _source, _model_id, _inventory), do: true
end
