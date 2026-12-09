defmodule MingaEditor.UI.Picker.AgentModelSource do
  @moduledoc """
  Shared model and connection actions for one captured workspace and Session target.

  Catalog work runs outside the Editor. Once a listed model can be used, the chooser lists the models, any setup operation in progress, and one "Connect another provider…" row that opens `AgentConnectionSource` as a child picker. Until then, and when the catalog is unavailable, the connection actions stay in this list. Every item retains its original target because the picker closes before invoking its selection callback.

  Model rows are grouped by route: the route name ("ChatGPT", "Claude (subscription)") is the item's group, which frontends draw once as a section header, so the row description does not repeat it. The route name stays searchable. Connection rows follow the models in their own groups ("Setup in progress", "Connections").
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaAgent.ModelCandidate
  alias MingaAgent.ModelResolver
  alias MingaAgent.ModelSelection
  alias MingaAgent.Credentials.Snapshot, as: CredentialSnapshot
  alias MingaAgent.ModelSelection.Credential.ApiKey
  alias MingaAgent.ModelSelection.Credential.OAuth
  alias MingaAgent.Session
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.ConnectionTarget
  alias MingaAgent.UsageLimit
  alias MingaEditor.Agent.ConnectionAction
  alias MingaEditor.PickerUI
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.UI.Picker
  alias MingaAgent.InferenceRoute.PlanWindow
  alias MingaAgent.InferenceRoute.Status, as: InferenceRouteStatus
  alias MingaAgent.Provider.Status, as: ProviderStatus
  alias MingaAgent.ProviderRegistry
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.AgentConnectionSource
  alias MingaEditor.UI.Picker.Candidate
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Item.Status
  alias MingaEditor.UI.Picker.Source
  @impl true
  @spec title() :: String.t()
  def title, do: "Models and connections"

  @impl true
  @spec layout() :: MingaEditor.UI.Picker.Source.layout()
  def layout, do: :centered

  @doc "Opens the shared chooser with immutable origin metadata."
  @spec open(EditorState.t()) :: EditorState.t()
  def open(state) do
    with {:ok, _id, connection} <- ConnectionAction.origin(state),
         {:ok, ui} <- ConnectionAction.owner(state, connection.target) do
      Session.request_model_discovery(connection.target.session)

      origin = %{
        target: connection.target,
        connection: connection,
        connection_prompt: ui.connection_prompt,
        rows: :current
      }

      origin =
        if node(connection.target.session) != node() or
             SessionClient.driver(state, connection.target.session) != nil,
           do: Map.put(origin, :remote_revision, nil),
           else: origin

      PickerUI.open(state, __MODULE__, origin)
    else
      _unavailable ->
        NoticeWorkflow.publish(
          state,
          "Connection details are unavailable. Reopen the conversation."
        )
    end
  end

  @doc """
  Lists the open chooser's rows again after a contributed route's status or plan usage changed.

  Relisting reads the resident discovery snapshot, never requests provider refresh. Changes while a fetch is running or the connection child picker is open are coalesced until the chooser can list again. The query and selected item stay.
  """
  @spec route_status_changed(EditorState.t()) :: EditorState.t()
  def route_status_changed(state), do: rows_changed(state, :all)

  @doc "Lists again only when the discovery update belongs to the captured Session."
  @spec discovery_changed(EditorState.t(), pid()) :: EditorState.t()
  def discovery_changed(state, session), do: rows_changed(state, session)

  @doc "Relists the authoritative remote snapshot, retiring any fetch predating this publication."
  @spec remote_discovery_changed(EditorState.t(), pid(), pos_integer(), [String.t()]) ::
          EditorState.t()
  def remote_discovery_changed(state, session, revision, ids) do
    case open_origin(state) do
      {:ok, %{target: %{session: ^session}} = origin, _load_status} ->
        if newer_remote_revision?(origin, revision) do
          state
          |> PickerUI.update_picker(&accept_remote_revision(&1, origin, revision, ids, :current))
          |> PickerUI.refresh_items()
        else
          state
        end

      {:parent, %{target: %{session: ^session}} = origin} ->
        if newer_remote_revision?(origin, revision) do
          update_remote_parent(state, origin, revision, ids)
        else
          state
        end

      _other ->
        state
    end
  end

  @spec update_remote_parent(EditorState.t(), map(), pos_integer(), [String.t()]) ::
          EditorState.t()
  defp update_remote_parent(state, origin, revision, ids) do
    PickerUI.update_picker(state, fn picker ->
      PickerState.update_parent(
        picker,
        &accept_remote_revision(&1, origin, revision, ids, :remote_changed)
      )
    end)
  end

  @spec newer_remote_revision?(map(), pos_integer()) :: boolean()
  defp newer_remote_revision?(origin, revision) do
    case Map.get(origin, :remote_revision) do
      current when is_integer(current) -> revision > current
      nil -> true
    end
  end

  @spec accept_remote_revision(PickerState.t(), map(), pos_integer(), [String.t()], row_status()) ::
          PickerState.t()
  defp accept_remote_revision(ps, origin, revision, ids, status) do
    origin = origin |> Map.put(:remote_revision, revision) |> Map.put(:rows, status)

    ps
    |> PickerState.put_context(origin)
    |> PickerState.update_picker(prune_to_ids(ps.picker, MapSet.new(ids)))
  end

  @spec rows_changed(EditorState.t(), pid() | :all) :: EditorState.t()
  defp rows_changed(state, session) do
    case open_origin(state) do
      {:ok, %{remote_revision: _revision}, _load_status} ->
        state

      {:parent, %{remote_revision: _revision}} ->
        state

      {:ok, %{target: %{session: owner}} = origin, :loading}
      when session == :all or session == owner ->
        PickerUI.update_picker(state, fn picker ->
          refresh_origin(picker, origin, session, changed_rows(origin, session))
        end)

      {:ok, %{target: %{session: owner}} = origin, _settled}
      when session == :all or session == owner ->
        state
        |> PickerUI.update_picker(&refresh_origin(&1, origin, session, :current))
        |> PickerUI.refresh_items()

      {:parent, %{target: %{session: owner}} = origin}
      when session == :all or session == owner ->
        PickerUI.update_picker(
          state,
          &PickerState.update_parent(&1, fn parent ->
            refresh_origin(parent, origin, session, changed_rows(origin, session))
          end)
        )

      _other ->
        state
    end
  end

  @typep row_status :: :current | :route_changed | :discovery_changed | :remote_changed

  @spec changed_rows(map(), pid() | :all) :: row_status()
  defp changed_rows(_origin, :all), do: :route_changed
  defp changed_rows(%{rows: :route_changed}, _session), do: :route_changed
  defp changed_rows(_origin, _session), do: :discovery_changed

  @spec refresh_origin(PickerState.t(), map(), pid() | :all, row_status()) :: PickerState.t()
  defp refresh_origin(ps, origin, session, status) do
    ps = PickerState.put_context(ps, %{origin | rows: status})

    case session do
      :all -> ps
      pid -> PickerState.update_picker(ps, prune_picker(ps.picker, pid))
    end
  end

  # An invalidated credential/registration must not keep its old row visible while a refresh
  # worker formats the new snapshot. Keep existing rows whose exact identities are still present;
  # this also keeps the highlight on the same model when another provider's rows change.
  @spec prune_picker(Picker.t(), pid()) :: Picker.t()
  defp prune_picker(%Picker{items: []} = picker, _session), do: picker

  defp prune_picker(picker, session) do
    ids =
      case Session.cached_available_models(session) do
        {:ok, models, _notice, validity} ->
          if Session.model_discovery_current?(session, validity) do
            MapSet.new(models, &ModelSelection.id(&1.selection))
          else
            MapSet.new()
          end

        :unavailable ->
          MapSet.new()
      end

    prune_to_ids(picker, ids)
  end

  @spec prune_to_ids(Picker.t(), MapSet.t(String.t())) :: Picker.t()
  defp prune_to_ids(picker, ids) do
    keep? = fn item -> not model_item?(item) or MapSet.member?(ids, item.id) end

    if Enum.all?(picker.items, keep?) do
      picker
    else
      items = Enum.filter(picker.items, keep?)
      candidates = Enum.filter(picker.candidates, &keep?.(&1.item))

      picker
      |> Picker.put_candidates(items, candidates)
      |> Picker.select_id(Picker.selected_id(picker))
    end
  end

  @doc "Lists rows again if an update arrived while the fetch that just landed was running."
  @spec relist_after_fetch(EditorState.t(), Source.fetch_meta()) :: EditorState.t()
  def relist_after_fetch(state, meta \\ %{}) do
    case open_origin(state) do
      {:ok, origin, _load_status}
      when is_map_key(meta, :remote_model_revision) and
             is_integer(elem(meta.remote_model_revision, 1)) ->
        {_owner, revision} = meta.remote_model_revision
        origin = Map.merge(origin, %{rows: :current, remote_revision: revision})

        PickerUI.update_picker(state, fn picker ->
          PickerState.put_context(picker, origin)
        end)

      {:ok, %{rows: :remote_changed} = origin, _load_status} ->
        state
        |> PickerUI.update_picker(&PickerState.put_context(&1, %{origin | rows: :current}))
        |> PickerUI.refresh_items()

      {:ok, %{rows: :route_changed}, _load_status} ->
        route_status_changed(state)

      {:ok, %{rows: :discovery_changed} = origin, _load_status} ->
        # A valid fetch may already contain the update that arrived while it ran.
        if Map.has_key?(meta, :model_discovery) do
          PickerUI.update_picker(state, &PickerState.put_context(&1, %{origin | rows: :current}))
        else
          route_status_changed(state)
        end

      _current_or_closed ->
        state
    end
  end

  @spec open_origin(EditorState.t()) ::
          {:ok, map(), MingaEditor.State.Picker.load_status()} | {:parent, map()} | :closed
  defp open_origin(%{
         shell_runtime: %{
           state: %{
             modal:
               {:picker,
                %{
                  picker_ui: %{
                    source: __MODULE__,
                    context: %{rows: _status} = origin,
                    load_status: load_status
                  }
                }}
           }
         }
       }),
       do: {:ok, origin, load_status}

  # The chooser waits behind its "Connect a provider" child picker.
  defp open_origin(%{
         shell_runtime: %{
           state: %{
             modal:
               {:picker,
                %{
                  picker_ui: %{
                    parent: %{
                      source: __MODULE__,
                      context: %{rows: _status} = origin
                    }
                  }
                }}
           }
         }
       }),
       do: {:parent, origin}

  defp open_origin(_state), do: :closed

  @impl true
  @spec async?() :: boolean()
  def async?, do: true

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(context) do
    case async_fetch(context) do
      {:ok, items, _metadata} -> items
      {:error, _message} -> []
    end
  end

  @impl true
  @spec async_fetch(Context.t()) :: {:ok, [Item.t()], Source.fetch_meta()} | {:error, String.t()}
  def async_fetch(%Context{
        picker_ui: %{context: %{target: %ConnectionTarget{} = target} = origin}
      }) do
    case fetch_models(target.session, origin) do
      {:ok, models, notice, validity} when is_list(models) ->
        now = DateTime.utc_now()

        items =
          Enum.map(
            models,
            &with_origin(format_candidate(&1, now), origin, {:model, &1.selection})
          )

        providers = external_provider_items(origin)

        {:ok, items ++ providers ++ connection_items(origin, models),
         discovery_meta(target.session, notice, validity, origin.connection)}

      {:error, _reason} ->
        providers = external_provider_items(origin)

        {:ok, providers ++ connection_items(origin, []),
         %{status: "Model catalog is unavailable. Connection actions are still available."}}
    end
  end

  def async_fetch(_context),
    do: {:error, "The original connection is unavailable. Reopen the agent workspace."}

  @doc "Rejects superseded worker rows and notices, keeping still-current previous rows and connection actions."
  @spec for_publication(
          {:ok, [Item.t()], [Candidate.t()], Source.fetch_meta()},
          pid() | nil,
          Picker.t() | nil,
          pos_integer() | nil
        ) :: {:ok, [Item.t()], [Candidate.t()], Source.fetch_meta()}
  def for_publication(result, session, previous \\ nil, remote_revision \\ nil)

  def for_publication(
        {:ok, _items, _candidates, %{remote_model_revision: {owner, revision}}} = result,
        session,
        previous,
        expected
      ) do
    if owner == session and (is_nil(expected) or (is_integer(revision) and revision >= expected)),
      do: result,
      else: retain_remote_rows(result, owner, session, previous)
  end

  # An unversioned fallback cannot replace a snapshot whose authoritative revision we saw.
  def for_publication({:ok, _, _, _} = result, session, previous, expected)
      when is_integer(expected),
      do: retain_remote_rows(result, session, session, previous)

  def for_publication(
        {:ok, items, candidates, %{model_discovery: {owner, validity}}} = result,
        session,
        previous,
        _remote_revision
      ) do
    cond do
      owner == session and Session.model_discovery_current?(owner, validity) ->
        result

      owner == session and match?(%Picker{items: [_ | _]}, previous) ->
        # Do not let an obsolete worker result displace the still-current selected row.
        picker = prune_picker(previous, owner)
        {:ok, picker.items, picker.candidates, %{}}

      true ->
        {:ok, Enum.reject(items, &model_item?/1), Enum.reject(candidates, &model_item?(&1.item)),
         %{}}
    end
  end

  def for_publication(result, _session, _previous, _remote_revision), do: result

  @spec retain_remote_rows(
          {:ok, [Item.t()], [Candidate.t()], Source.fetch_meta()},
          pid() | nil,
          pid() | nil,
          Picker.t() | nil
        ) :: {:ok, [Item.t()], [Candidate.t()], Source.fetch_meta()}
  defp retain_remote_rows(_result, owner, owner, %Picker{} = previous),
    do: {:ok, previous.items, previous.candidates, %{}}

  defp retain_remote_rows({:ok, items, candidates, _meta}, _owner, _session, _previous),
    do:
      {:ok, Enum.reject(items, &model_item?/1), Enum.reject(candidates, &model_item?(&1.item)),
       %{}}

  # "Connect another provider…" opens the connection actions as a child picker; Escape returns here.
  @impl true
  @spec selection_disposition(Item.t(), map()) :: Source.selection_disposition()
  def selection_disposition(%Item{meta: %{intent: {:connections, connected}}}, origin) do
    context =
      origin
      |> Map.take([:target, :connection, :connection_prompt])
      |> Map.put(:connected, connected)

    {:stay_open, {:nested, AgentConnectionSource, context}}
  end

  def selection_disposition(%Item{}, _origin), do: :accept

  @impl true
  @spec on_select(Item.t(), EditorState.t()) :: EditorState.t()
  def on_select(
        %Item{meta: %{target: target, intent: {:model, _selection} = intent}},
        state
      ),
      do: ConnectionAction.schedule(state, target, intent)

  def on_select(
        %Item{meta: %{target: target, intent: {:provider, _provider_id} = intent}},
        state
      ),
      do: ConnectionAction.schedule(state, target, intent)

  def on_select(
        %Item{
          meta: %{target: target, intent: {:provider_model, _provider_id, _model_id} = intent}
        },
        state
      ),
      do: ConnectionAction.schedule(state, target, intent)

  def on_select(%Item{} = item, state), do: AgentConnectionSource.on_select(item, state)

  # Until a listed model can be used, the connection actions stay in this list as first-run setup.
  # After that, only a setup in progress stays here and the rest moves behind one row.
  @spec connection_items(map(), [ModelCandidate.t()]) :: [Item.t()]
  defp connection_items(origin, models) do
    if Enum.any?(models, &usable_model?/1) do
      connected = connected_credentials(models)
      AgentConnectionSource.pending_items(origin) ++ connect_another_item(origin, connected)
    else
      AgentConnectionSource.setup_items(origin, connected_credentials(models)) ++
        AgentConnectionSource.pending_items(origin)
    end
  end

  # A contributed route's model is usable once its route is ready; a catalog route is listed only
  # with a configured credential.
  @spec usable_model?(ModelCandidate.t()) :: boolean()
  defp usable_model?(%ModelCandidate{
         selection: %ModelSelection{route: %{request_provider: :contributed}},
         inference_route: %{status: status}
       }),
       do: InferenceRouteStatus.ready?(status)

  defp usable_model?(%ModelCandidate{}), do: true

  # The credentials that listed models use, so the connection actions offer account actions for
  # them instead of a first sign-in.
  @spec connected_credentials([ModelCandidate.t()]) :: CredentialSnapshot.t()
  defp connected_credentials(models) do
    credentials = Enum.map(models, & &1.selection.credential)

    api_keys =
      for %ApiKey{provider: provider, source: source} <- credentials,
          into: %{},
          do: {provider, source}

    CredentialSnapshot.new(api_keys, Enum.find(credentials, &match?(%OAuth{}, &1)))
  end

  @spec external_provider_items(map()) :: [Item.t()]
  defp external_provider_items(%{target: %{session: session}} = origin)
       when node(session) == node() do
    active_provider_id = origin.connection.provider_id
    active_model_id = origin.connection.provider_model_name

    registered_external_providers()
    |> Enum.flat_map(&format_provider_items(&1, origin, active_provider_id, active_model_id))
  end

  defp external_provider_items(_origin), do: []

  @spec format_provider_items(
          ProviderRegistry.Entry.t(),
          map(),
          String.t() | nil,
          String.t() | nil
        ) :: [Item.t()]
  defp format_provider_items(
         %ProviderRegistry.Entry{models: []} = entry,
         origin,
         active_provider_id,
         _active_model_id
       ) do
    item = format_provider_entry(entry, active_provider_id)
    [with_origin(item, origin, {:provider, entry.spec.id})]
  end

  defp format_provider_items(
         %ProviderRegistry.Entry{models: models} = entry,
         origin,
         active_provider_id,
         active_model_id
       ) do
    Enum.map(models, fn model ->
      item = format_provider_model_entry(entry, model, active_provider_id, active_model_id)
      with_origin(item, origin, {:provider_model, entry.spec.id, model.id})
    end)
  end

  @spec registered_external_providers() :: [ProviderRegistry.Entry.t()]
  defp registered_external_providers do
    ProviderRegistry.all()
    |> Enum.filter(fn entry -> entry.enabled? and entry.spec.id != "native" end)
  catch
    :exit, _reason -> []
  end

  @spec format_provider_entry(ProviderRegistry.Entry.t(), String.t() | nil) :: Item.t()
  defp format_provider_entry(entry, active_provider_id) do
    spec = entry.spec
    status = entry.status

    %Item{
      id: {:provider, spec.id},
      label: spec.display_name,
      description: provider_description(status),
      status: provider_item_status(status),
      group: spec.display_name,
      search_text: "#{spec.display_name} #{spec.id} provider agent",
      active: active_provider_id == spec.id
    }
  end

  @spec format_provider_model_entry(
          ProviderRegistry.Entry.t(),
          ProviderRegistry.model_entry(),
          String.t() | nil,
          String.t() | nil
        ) :: Item.t()
  defp format_provider_model_entry(entry, model, active_provider_id, active_model_id) do
    spec = entry.spec
    status = entry.status
    status_desc = provider_description(status)

    description =
      case Map.get(model, :description) do
        desc when is_binary(desc) and desc != "" -> "#{status_desc} · #{desc}"
        _absent -> status_desc
      end

    %Item{
      id: {:provider_model, spec.id, model.id},
      label: model.name,
      description: description,
      status: provider_item_status(status),
      group: spec.display_name,
      search_text: "#{spec.display_name} #{spec.id} #{model.name} #{model.id}",
      active: active_provider_id == spec.id and active_model_id == model.id
    }
  end

  @spec provider_description(ProviderStatus.t()) :: String.t()
  defp provider_description(%ProviderStatus{availability: {:ready, label}}), do: label

  defp provider_description(%ProviderStatus{availability: {:unavailable, _reason, remedy}}),
    do: remedy

  defp provider_description(%ProviderStatus{availability: :unknown}),
    do: "External agent provider"

  @spec provider_item_status(ProviderStatus.t()) :: Status.t()
  defp provider_item_status(%ProviderStatus{availability: {:ready, _label}}),
    do: Status.new(:ready, "Ready")

  defp provider_item_status(%ProviderStatus{availability: {:unavailable, _reason, _remedy}}),
    do: Status.new(:error, "Unavailable")

  defp provider_item_status(%ProviderStatus{availability: :unknown}),
    do: Status.new(:checking, "Checking…")

  @spec connect_another_item(map(), CredentialSnapshot.t()) :: [Item.t()]
  defp connect_another_item(%{target: %{session: session}} = origin, connected)
       when node(session) == node() do
    item = %Item{
      id: {:connection, :connect_another_provider},
      label: "Connect another provider…",
      description: "Sign in, manage API keys, or retry the connection.",
      search_text: "connect another provider sign in login api key retry",
      group: "Connections"
    }

    [with_origin(item, origin, {:connections, connected})]
  end

  defp connect_another_item(_remote, _connected), do: []

  @spec discovery_meta(
          pid(),
          String.t() | nil,
          MingaAgent.ModelDiscovery.token() | {:remote, pos_integer() | nil} | nil,
          ConnectionSnapshot.t()
        ) ::
          Source.fetch_meta()
  defp discovery_meta(_session, notice, nil, connection),
    do: %{status: notice || connection_label(connection)}

  defp discovery_meta(session, notice, {:remote, revision}, connection),
    do: %{
      status: notice || connection_label(connection),
      remote_model_revision: {session, revision}
    }

  defp discovery_meta(session, notice, validity, connection),
    do: %{status: notice || connection_label(connection), model_discovery: {session, validity}}

  @spec model_item?(Item.t()) :: boolean()
  defp model_item?(%Item{meta: %{intent: {:model, %ModelSelection{}}}}), do: true
  defp model_item?(%Item{}), do: false

  @spec fetch_models(pid(), map()) ::
          {:ok, [ModelCandidate.t()], String.t() | nil,
           MingaAgent.ModelDiscovery.token() | {:remote, pos_integer() | nil} | nil}
          | {:error, term()}
  defp fetch_models(session, origin)
       when node(session) != node() or is_map_key(origin, :remote_revision) do
    # minga:allow-blocking — remote reads run exclusively in the picker fetch worker.
    case Session.remote_cached_available_models(session) do
      {:ok, models, notice, revision} ->
        {:ok, models, notice, {:remote, revision}}

      :unavailable ->
        with {:ok, models, notice, nil} <- legacy_models(session),
             do: {:ok, models, notice, {:remote, nil}}
    end
  catch
    :exit, _reason -> {:error, :session_unavailable}
  end

  defp fetch_models(session, _origin) do
    case Session.cached_available_models(session) do
      {:ok, _models, _notice, _validity} = snapshot ->
        snapshot

      :unavailable ->
        legacy_models(session)
    end
  catch
    :exit, _reason -> {:error, :session_unavailable}
  end

  @spec legacy_models(pid()) ::
          {:ok, [ModelCandidate.t()], nil, nil} | {:error, term()}
  defp legacy_models(session) do
    # minga:allow-blocking — only picker fetch workers list legacy backend models.
    with {:ok, models} <- Session.get_available_models(session), do: {:ok, models, nil, nil}
  end

  @spec with_origin(Item.t(), map(), term()) :: Item.t()
  defp with_origin(item, origin, intent) do
    %{item | meta: %{target: origin.target, intent: intent}}
  end

  @spec connection_label(ConnectionSnapshot.t()) :: String.t()
  defp connection_label(connection),
    do: connection |> ConnectionSnapshot.status() |> status_label(connection.problem)

  # A resolver failure other than "no model" names what to fix; the generic label would hide it.
  @spec status_label(atom(), ConnectionSnapshot.problem() | nil) :: String.t()
  defp status_label(status, {:resolution, reason})
       when status in [:unsupported, :credential_failure],
       do: ModelResolver.message(reason)

  defp status_label(status, _problem), do: status_label(status)

  @spec status_label(atom()) :: String.t()
  defp status_label(:unconfigured),
    do: "Choose a model or connect a provider. Your draft will not be sent."

  defp status_label(:checking),
    do: "Checking local credentials. No provider request is made by this menu."

  defp status_label(:connecting), do: "Connecting. Your draft will not be sent."

  defp status_label(:ready),
    do: "Provider is running. Selecting a model does not send your draft."

  defp status_label(_status), do: "Connection needs attention. Connect a provider or retry."

  # A contributed route's readiness and plan usage live in the status chip, and its name is the row's
  # group. The description names the account, remedy or plan reset, then the model's details. `now`
  # decides which plan windows still apply and how their reset times read.
  @spec format_candidate(ModelCandidate.t(), DateTime.t()) :: Item.t()
  defp format_candidate(
         %ModelCandidate{
           selection: %ModelSelection{route: %{request_provider: :contributed}} = selection,
           inference_route: %{display_name: route_name, status: status}
         } = candidate,
         now
       ) do
    route = selection.route
    policy = selection.policy

    description =
      [
        route_detail(status, policy, now),
        metered_cost(policy),
        format_context(policy.limits.context),
        compact_thinking(selection),
        compact_capabilities(policy.capabilities)
      ]
      |> List.flatten()
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" · ")

    %Item{
      id: ModelSelection.id(selection),
      label: route.display_name,
      description: description,
      annotation: if(candidate.favorite, do: "★ favorite", else: nil),
      status: route_status(status, policy, now),
      group: route_name,
      search_text: "#{route_name} #{route.model_provider} #{route.model_id}",
      active: candidate.current
    }
  end

  # A catalog route is listed only when its credential is configured, so its chip says it is
  # ready, or that its plan's usage limit was reached, with the reset first in the description. The
  # route is the row's group. The description shows the price and context; only a capability the
  # model lacks is named.
  defp format_candidate(%ModelCandidate{selection: selection} = candidate, now) do
    route = selection.route
    policy = selection.policy
    endpoint = endpoint_label(route.execution.base_url, route.execution.path)
    credential = ModelSelection.credential_id(selection.credential)
    route_name = catalog_route_name(route.request_provider)

    description =
      [
        usage_limit_detail(candidate.usage_limit, now),
        metered_cost(policy),
        format_context(policy.limits.context),
        catalog_thinking(selection),
        catalog_limitations(selection)
      ]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" · ")

    %Item{
      id: ModelSelection.id(selection),
      label: route.display_name,
      description: description,
      annotation: if(candidate.favorite, do: "★ favorite", else: nil),
      status: catalog_status(candidate.usage_limit),
      group: route_name,
      search_text:
        "#{route_name} #{route.model_provider} #{route.model_id} #{route.execution.wire_protocol} #{endpoint} #{credential}",
      active: candidate.current
    }
  end

  # An observed usage limit uses the same chip and reset label as a contributed route's refusing
  # plan window; the row stays selectable.
  @spec catalog_status(UsageLimit.t() | nil) :: Status.t()
  defp catalog_status(nil), do: Status.new(:ready, "Ready")
  defp catalog_status(%UsageLimit{}), do: limit_reached_status()

  @spec usage_limit_detail(UsageLimit.t() | nil, DateTime.t()) :: String.t()
  defp usage_limit_detail(nil, _now), do: ""

  defp usage_limit_detail(limit, now),
    do: limit |> UsageLimit.plan_window() |> window_reset_label(now)

  @spec catalog_route_name(ModelSelection.Route.request_provider()) :: String.t()
  defp catalog_route_name(:apple), do: "On device"
  defp catalog_route_name(:openai_codex), do: "ChatGPT"
  defp catalog_route_name(provider), do: "#{provider} API"

  @spec catalog_thinking(ModelSelection.t()) :: String.t()
  defp catalog_thinking(%ModelSelection{route: %{request_provider: :apple}}),
    do: "no thinking controls"

  defp catalog_thinking(selection), do: compact_thinking(selection)

  # Apple's on-device model has its own compact tool set and sends instruction files only when
  # they fit its context. Other routes name only what they lack.
  @spec catalog_limitations(ModelSelection.t()) :: String.t()
  defp catalog_limitations(%ModelSelection{route: %{request_provider: :apple}}),
    do: "compact file tools, no images, instruction files only if they fit"

  defp catalog_limitations(%ModelSelection{policy: %{capabilities: capabilities}}) do
    [tools: capabilities.tools, images: capabilities.images]
    |> Enum.filter(fn {_name, supported} -> supported == false end)
    |> Enum.map_join(", ", fn {name, false} -> "no #{name}" end)
  end

  @spec format_cost(map() | nil) :: String.t()
  defp format_cost(%{"input" => input, "output" => output})
       when is_number(input) and is_number(output),
       do: "$#{input}/#{output} per MTok"

  defp format_cost(%{input: input, output: output})
       when is_number(input) and is_number(output),
       do: "$#{input}/#{output} per MTok"

  defp format_cost(_cost), do: ""

  @spec format_context(integer() | nil) :: String.t()
  defp format_context(nil), do: ""

  defp format_context(ctx) when is_integer(ctx) and ctx >= 1000 do
    "#{div(ctx, 1000)}k ctx"
  end

  defp format_context(_), do: ""

  # Plan usage at or above this percentage of the busiest window warns before the limit is reached.
  @warn_percent 80

  @typep plan_state ::
           :checking
           | :unreported
           | {:limit_reached, PlanWindow.t()}
           | {:near_limit, PlanWindow.t()}
           | {:within_limit, PlanWindow.t()}

  # The chip for a contributed model route: readiness and the busiest plan window's usage. A ready
  # subscription route measures its plan beside the availability check, so until its first usage
  # report the chip says the check is under way. Metered routes have no plan to report. A reached
  # limit is an error, but the row stays selectable.
  @spec route_status(InferenceRouteStatus.t(), ModelSelection.Policy.t(), DateTime.t()) ::
          Status.t()
  defp route_status(%InferenceRouteStatus{availability: {:ready, _account}} = status, policy, now) do
    case plan_state(status, policy, now) do
      :checking -> Status.new(:checking, "Checking…")
      :unreported -> Status.new(:ready, "Ready")
      {:limit_reached, _window} -> limit_reached_status()
      {:near_limit, window} -> Status.new(:warn, "Ready · #{PlanWindow.percent(window)}%")
      {:within_limit, window} -> Status.new(:ready, "Ready · #{PlanWindow.percent(window)}%")
    end
  end

  defp route_status(status, _policy, _now),
    do: AgentConnectionSource.availability_status(status)

  @spec limit_reached_status() :: Status.t()
  defp limit_reached_status, do: Status.new(:error, "Limit reached")

  # The account with the plan detail the chip leaves out, the remedy, or only the plan detail when
  # unchecked.
  @spec route_detail(InferenceRouteStatus.t(), ModelSelection.Policy.t(), DateTime.t()) ::
          [String.t()]
  defp route_detail(%InferenceRouteStatus{availability: {:ready, account}} = status, policy, now),
    do: [account, plan_detail(plan_state(status, policy, now), now)]

  defp route_detail(%{availability: {:unavailable, _reason, remedy}}, _policy, _now), do: [remedy]

  defp route_detail(%InferenceRouteStatus{availability: :unknown} = status, policy, now),
    do: [plan_detail(plan_state(status, policy, now), now)]

  @spec plan_detail(plan_state(), DateTime.t()) :: String.t()
  defp plan_detail(:checking, _now), do: "checking plan usage"
  defp plan_detail(:unreported, _now), do: ""
  defp plan_detail({_state, window}, now), do: window_reset_label(window, now)

  # Only windows still in force at `now` count: a window whose reset passed limits nothing.
  @spec plan_state(InferenceRouteStatus.t(), ModelSelection.Policy.t(), DateTime.t()) ::
          plan_state()
  defp plan_state(%InferenceRouteStatus{plan_usage: :unreported} = status, policy, _now) do
    if awaits_plan_usage?(status, policy), do: :checking, else: :unreported
  end

  defp plan_state(status, _policy, now) do
    windows = status |> InferenceRouteStatus.plan_windows() |> PlanWindow.in_force(now)

    case {PlanWindow.rejected(windows), PlanWindow.busiest(windows)} do
      {nil, nil} -> :unreported
      {%PlanWindow{} = rejected, _busiest} -> {:limit_reached, rejected}
      {nil, window} -> usage_state(window, PlanWindow.percent(window))
    end
  end

  @spec usage_state(PlanWindow.t(), non_neg_integer()) :: plan_state()
  defp usage_state(window, percent) when percent >= 100, do: {:limit_reached, window}
  defp usage_state(window, percent) when percent >= @warn_percent, do: {:near_limit, window}
  defp usage_state(window, _percent), do: {:within_limit, window}

  @spec awaits_plan_usage?(InferenceRouteStatus.t(), ModelSelection.Policy.t()) :: boolean()
  defp awaits_plan_usage?(status, %{cost_mode: :subscription}),
    do: InferenceRouteStatus.ready?(status)

  defp awaits_plan_usage?(_status, _policy), do: false

  # "5h limit resets 3:40 PM", or "5h limit" when the route does not know the reset time.
  @spec window_reset_label(PlanWindow.t(), DateTime.t()) :: String.t()
  defp window_reset_label(window, now) do
    limit = "#{PlanWindow.kind_label(window.kind)} limit"

    case PlanWindow.reset_label(window, now, &MingaAgent.InferenceRouteRegistry.local_time/1) do
      nil -> limit
      reset -> "#{limit} resets #{reset}"
    end
  end

  # Subscription routes are paid by the plan the chip reports, so only metered routes show a price.
  @spec metered_cost(ModelSelection.Policy.t()) :: String.t()
  defp metered_cost(%{cost_mode: :subscription}), do: ""
  defp metered_cost(%{cost: cost}), do: format_cost(cost)

  @spec compact_thinking(ModelSelection.t()) :: String.t()
  defp compact_thinking(%ModelSelection{policy: %{reasoning: %{options: [_only]}}}),
    do: "thinking fixed"

  defp compact_thinking(%ModelSelection{policy: %{reasoning: reasoning}}),
    do: "thinking #{reasoning.effort}"

  # Supported capabilities by name, such as "tools, images, streaming"; others say "no images" or
  # "images unknown".
  @spec compact_capabilities(map()) :: String.t()
  defp compact_capabilities(capabilities) do
    [tools: capabilities.tools, images: capabilities.images, streaming: capabilities.streaming]
    |> Enum.map_join(", ", fn
      {name, true} -> "#{name}"
      {name, false} -> "no #{name}"
      {name, :unknown} -> "#{name} unknown"
    end)
  end

  @spec endpoint_label(String.t() | nil, String.t() | nil) :: String.t()
  defp endpoint_label(nil, nil), do: "On device"

  defp endpoint_label(endpoint, path) do
    case URI.parse(endpoint) do
      %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil} = uri
      when scheme in ["http", "https"] and is_binary(host) ->
        base_path = String.trim_trailing(uri.path || "", "/")
        route_path = String.trim_leading(path, "/")
        URI.to_string(%{uri | path: "#{base_path}/#{route_path}"})

      _invalid ->
        endpoint
    end
  end
end
