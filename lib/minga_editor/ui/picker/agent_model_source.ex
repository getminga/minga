defmodule MingaEditor.UI.Picker.AgentModelSource do
  @moduledoc """
  Shared model and connection actions for one captured workspace and Session target.

  Catalog work runs outside the Editor. Once a listed model can be used, the chooser lists the models, any setup operation in progress, and one "Connect another provider…" row that opens `AgentConnectionSource` as a child picker. Until then, and when the catalog is unavailable, the connection actions stay in this list. Every item retains its original target because the picker closes before invoking its selection callback.

  Model rows come from `MingaEditor.Agent.ModelChoices`, the one owner of the provider-grouped model list: the provider ("ChatGPT", "Claude (subscription)") is the item's group, which frontends draw once as a section header, so the row description does not repeat it, and the description names the thinking level the model would use if chosen now. The provider stays searchable. Choosing a model that offers more than one level opens its levels (`MingaEditor.UI.Picker.AgentModelLevelSource`), and choosing a level sets both; a model with one level or none switches at once. Connection rows follow the models in their own groups ("Setup in progress", "Connections").
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Frontend.Protocol.Encoding
  alias MingaAgent.ModelCandidate
  alias MingaAgent.ModelResolver
  alias MingaAgent.ModelSelection
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Snapshot, as: CredentialSnapshot
  alias MingaAgent.ModelDiscovery
  alias MingaAgent.ModelSelection.Credential.ApiKey
  alias MingaAgent.ModelSelection.Credential.OAuth
  alias MingaAgent.Session
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.ConnectionTarget
  alias MingaAgent.UsageLimit
  alias MingaEditor.Agent.ConnectionAction
  alias MingaEditor.Agent.ProviderChoices
  alias MingaEditor.PickerUI
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.UI.Picker
  alias MingaAgent.InferenceRoute.PlanWindow
  alias MingaAgent.InferenceRoute.Spec, as: InferenceRouteSpec
  alias MingaAgent.InferenceRoute.Status, as: InferenceRouteStatus
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.Provider.Status, as: ProviderStatus
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Agent.ModelChoices
  alias MingaEditor.UI.Picker.AgentConnectionSource
  alias MingaEditor.UI.Picker.AgentModelLevelSource
  alias MingaEditor.UI.Picker.Candidate
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.GroupNotice
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Item.Status
  alias MingaEditor.UI.Picker.Source

  @hidden_route_reasons [:not_signed_in, :no_subscription]
  @impl true
  @spec title() :: String.t()
  def title, do: "Models and connections"

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "select"

  @impl true
  @spec layout() :: MingaEditor.UI.Picker.Source.layout()
  def layout, do: :centered

  @doc "Opens the shared chooser with immutable origin metadata, or the Home chooser when Home is active."
  @spec open(EditorState.t()) :: EditorState.t()
  def open(state) do
    with {:ok, conversation_id, connection} <- ConnectionAction.origin(state),
         {:ok, ui} <- ConnectionAction.owner(state, connection.target) do
      if node(connection.target.session) == node(),
        do: Session.request_model_discovery(connection.target.session)

      driver = SessionClient.driver(state, connection.target.session)

      origin = %{
        target: connection.target,
        connection: connection,
        connection_prompt: ui.connection_prompt,
        remote_destination: driver && driver.destination,
        remote_server:
          MingaEditor.Commands.RemoteCredentials.remote_server_for_conversation(
            state,
            conversation_id,
            connection.target.session
          ),
        rows: :current
      }

      origin =
        if node(connection.target.session) != node() or
             driver != nil,
           do: Map.put(origin, :remote_revision, nil),
           else: origin

      PickerUI.open(state, __MODULE__, origin)
    else
      _unavailable ->
        if MingaEditor.Input.EmptyState.showing_home?(state) do
          MingaEditor.Commands.Launchpad.pick_model(state)
        else
          NoticeWorkflow.publish(
            state,
            "Connection details are unavailable. Reopen the conversation."
          )
        end
    end
  end

  @doc "Opens the shared model chooser for `*home*` before a conversation has been started."
  @spec open_home(EditorState.t(), keyword()) :: EditorState.t()
  def open_home(state, opts \\ [])

  def open_home(%{workspace: %{launchpad: %MingaEditor.State.Launchpad{} = home}} = state, opts) do
    origin = %{
      mode: :home,
      current_choice: home.model_choice,
      draft: home.composer_text,
      provider_opts: state.agent_connection.agent_provider_opts,
      options_server: state.interaction.options_server,
      status_notice: Keyword.get(opts, :status),
      rows: :current
    }

    PickerUI.open(state, __MODULE__, origin)
  end

  def open_home(state, _opts), do: open(state)

  @doc "Refreshes an open Home model chooser when shared discovery settles."
  @spec shared_discovery_changed(EditorState.t()) :: EditorState.t()
  def shared_discovery_changed(state) do
    case open_origin(state) do
      {:ok, %{mode: :home} = origin, :loading} ->
        if isolated_home_origin?(origin),
          do: state,
          else: mark_home_pending_refresh(state, origin)

      {:ok, %{mode: :home} = origin, _settled} ->
        if isolated_home_origin?(origin) do
          state
        else
          state
          |> PickerUI.update_picker(&PickerState.put_context(&1, %{origin | rows: :current}))
          |> PickerUI.refresh_items()
        end

      {:parent, %{mode: :home} = origin} ->
        if isolated_home_origin?(origin),
          do: state,
          else: mark_home_parent_pending_refresh(state, origin)

      _other ->
        state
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
    apply_rows_changed(state, open_origin(state), session)
  end

  @spec apply_rows_changed(
          EditorState.t(),
          {:ok, map(), MingaEditor.State.Picker.load_status()} | {:parent, map()} | :closed,
          pid() | :all
        ) :: EditorState.t()
  defp apply_rows_changed(state, {:ok, %{remote_revision: _revision}, _load_status}, _session),
    do: state

  defp apply_rows_changed(state, {:parent, %{remote_revision: _revision}}, _session), do: state

  defp apply_rows_changed(state, {:ok, %{mode: :home} = origin, :loading}, :all),
    do: mark_home_pending_refresh(state, origin)

  defp apply_rows_changed(state, {:ok, %{mode: :home} = origin, _settled}, :all) do
    state
    |> PickerUI.update_picker(&PickerState.put_context(&1, %{origin | rows: :current}))
    |> PickerUI.refresh_items()
  end

  defp apply_rows_changed(state, {:parent, %{mode: :home} = origin}, :all),
    do: mark_home_parent_pending_refresh(state, origin)

  defp apply_rows_changed(state, {:ok, %{target: %{session: owner}} = origin, :loading}, session)
       when session == :all or session == owner do
    PickerUI.update_picker(state, fn picker ->
      refresh_origin(picker, origin, session, changed_rows(origin, session))
    end)
  end

  defp apply_rows_changed(state, {:ok, %{target: %{session: owner}} = origin, _settled}, session)
       when session == :all or session == owner do
    state
    |> PickerUI.update_picker(&refresh_origin(&1, origin, session, :current))
    |> PickerUI.refresh_items()
  end

  defp apply_rows_changed(state, {:parent, %{target: %{session: owner}} = origin}, session)
       when session == :all or session == owner do
    PickerUI.update_picker(
      state,
      &PickerState.update_parent(&1, fn parent ->
        refresh_origin(parent, origin, session, changed_rows(origin, session))
      end)
    )
  end

  defp apply_rows_changed(state, _origin, _session), do: state

  @typep row_status :: :current | :route_changed | :discovery_changed | :remote_changed

  @spec changed_rows(map(), pid() | :all) :: row_status()
  defp changed_rows(_origin, :all), do: :route_changed
  defp changed_rows(%{rows: :route_changed}, _session), do: :route_changed
  defp changed_rows(_origin, _session), do: :discovery_changed

  @spec isolated_home_origin?(map()) :: boolean()
  defp isolated_home_origin?(origin) do
    provider_opts = Map.get(origin, :provider_opts, [])

    Keyword.has_key?(provider_opts, :credential_opts) or
      Keyword.has_key?(provider_opts, :model_resolver_opts)
  end

  @spec mark_home_pending_refresh(EditorState.t(), map()) :: EditorState.t()
  defp mark_home_pending_refresh(state, origin) do
    PickerUI.update_picker(state, &PickerState.put_context(&1, %{origin | rows: :route_changed}))
  end

  @spec mark_home_parent_pending_refresh(EditorState.t(), map()) :: EditorState.t()
  defp mark_home_parent_pending_refresh(state, origin) do
    PickerUI.update_picker(state, fn picker ->
      PickerState.update_parent(
        picker,
        &PickerState.put_context(&1, %{origin | rows: :route_changed})
      )
    end)
  end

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
  def async_fetch(%Context{picker_ui: %{context: %{mode: :home} = origin}}) do
    {{:ok, models}, notice, validity_meta} = fetch_home_models(origin)
    remembered = remembered_levels(origin)
    providers = external_provider_items(origin)
    now = DateTime.utc_now()
    visible_models = Enum.reject(models, &hidden_route_candidate?/1)
    hidden_routes = hidden_route_entries(origin, models, visible_models)
    group_notices = build_group_notices(visible_models)

    items =
      Enum.map(visible_models, fn model ->
        choice = ModelChoices.choice(model, remembered)

        model
        |> format_candidate(choice, now)
        |> with_origin(origin, {:model, model.selection})
        |> put_choice(choice)
      end)

    hidden_ids = MapSet.new(hidden_routes, &elem(&1, 0))

    {:ok,
     items ++
       providers ++
       hidden_route_items(origin, hidden_routes) ++
       connection_items(origin, visible_models, hidden_ids),
     validity_meta
     |> Map.put(:group_notices, group_notices)
     |> Map.put(
       :status,
       Map.get(origin, :status_notice) || notice || home_status_label(visible_models)
     )}
  end

  def async_fetch(%Context{
        picker_ui: %{context: %{target: %ConnectionTarget{} = target} = origin}
      }) do
    case fetch_models(target.session, origin) do
      {:ok, models, notice, validity} when is_list(models) ->
        now = DateTime.utc_now()
        remembered = remembered_levels(origin)
        visible_models = Enum.reject(models, &hidden_route_candidate?/1)
        hidden_routes = hidden_route_entries(origin, models, visible_models)
        group_notices = build_group_notices(visible_models)

        items =
          Enum.map(visible_models, fn model ->
            choice = ModelChoices.choice(model, remembered)

            model
            |> format_candidate(choice, now)
            |> with_origin(origin, {:model, model.selection})
            |> put_choice(choice)
          end)

        providers = external_provider_items(origin)
        active_notice = active_hidden_route_notice(origin.connection, hidden_routes)

        {:ok,
         items ++
           providers ++
           chat_connection_section(origin, visible_models, hidden_routes),
         target.session
         |> discovery_meta(active_notice || notice, validity, origin.connection)
         |> Map.put(:group_notices, group_notices)}

      {:error, _reason} ->
        providers = external_provider_items(origin)
        hidden_routes = hidden_route_entries(origin, [], [])

        {:ok,
         providers ++
           chat_connection_section(origin, [], hidden_routes),
         %{
           status: "Model catalog is unavailable. Connection actions are still available.",
           group_notices: []
         }}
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
  def selection_disposition(
        %Item{meta: %{intent: {:connections, connected}}},
        %{mode: :home} = origin
      ) do
    context = %{mode: :standalone, draft: Map.get(origin, :draft, ""), connected: connected}
    {:stay_open, {:nested, AgentConnectionSource, context}}
  end

  def selection_disposition(%Item{meta: %{intent: {:connections, connected}}}, origin) do
    context =
      origin
      |> Map.take([:target, :connection, :connection_prompt, :remote_server, :remote_destination])
      |> Map.put(:connected, connected)

    {:stay_open, {:nested, AgentConnectionSource, context}}
  end

  def selection_disposition(%Item{meta: %{choice: %ModelChoices{} = choice}}, %{mode: :home}) do
    if ModelChoices.choose_level?(choice),
      do: {:stay_open, {:nested, AgentModelLevelSource, %{mode: :home, choice: choice}}},
      else: :accept
  end

  def selection_disposition(%Item{meta: %{choice: %ModelChoices{} = choice}}, origin) do
    if ModelChoices.choose_level?(choice),
      do:
        {:stay_open, {:nested, AgentModelLevelSource, %{target: origin.target, choice: choice}}},
      else: :accept
  end

  def selection_disposition(
        %Item{meta: %{intent: {:check_shared_route, route_id, short_name}}},
        _origin
      ) do
    {:stay_open, {:check_shared_route, route_id, short_name}}
  end

  def selection_disposition(
        %Item{meta: %{target: target, intent: {:check_route, route_id, short_name}}},
        _origin
      ) do
    {:stay_open, {:check_route, target, route_id, short_name}}
  end

  def selection_disposition(%Item{}, _origin), do: :accept

  @impl true
  @spec on_select(Item.t(), EditorState.t()) :: EditorState.t()
  def on_select(%Item{meta: %{mode: :home, intent: {:model, selection}} = meta}, state) do
    chosen =
      case Map.get(meta, :choice) do
        %ModelChoices{level: level} when is_binary(level) and level != "" ->
          case ModelSelection.with_reasoning(selection, level) do
            {:ok, updated} -> updated
            {:error, _reason} -> selection
          end

        _other ->
          selection
      end

    MingaEditor.Commands.Launchpad.select_model(state, chosen)
  end

  def on_select(%Item{meta: %{mode: :home, intent: {:provider, provider_id}}} = item, state) do
    MingaEditor.Commands.Launchpad.select_model(state, {:provider, provider_id, item.label})
  end

  def on_select(
        %Item{meta: %{mode: :home, intent: {:provider_model, provider_id, model_id}}} = item,
        state
      ) do
    MingaEditor.Commands.Launchpad.select_model(
      state,
      {:provider_model, provider_id, model_id, item.label}
    )
  end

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
  @spec connection_items(map(), [ModelCandidate.t()], MapSet.t(String.t())) :: [Item.t()]
  defp connection_items(%{mode: :home} = origin, models, _hidden_ids) do
    if Enum.any?(models, &usable_model?/1) do
      connect_another_item(origin, connected_credentials(models))
    else
      origin |> AgentConnectionSource.standalone_items() |> connection_problems_only()
    end
  end

  @spec chat_connection_section(map(), [ModelCandidate.t()], [tuple()]) :: [Item.t()]
  defp chat_connection_section(origin, visible_models, hidden_routes) do
    if Enum.any?(visible_models, &usable_model?/1) do
      connected = connected_credentials(visible_models)

      hidden_route_items(origin, hidden_routes) ++
        AgentConnectionSource.pending_items(origin) ++
        connect_another_item(origin, connected)
    else
      setup = AgentConnectionSource.setup_items(origin, connected_credentials(visible_models))
      action_ids = setup_action_route_ids(setup)
      recheck_routes = Enum.reject(hidden_routes, &MapSet.member?(action_ids, elem(&1, 0)))
      recheck_ids = MapSet.new(recheck_routes, &elem(&1, 0))
      kept_setup = Enum.reject(setup, &duplicate_hidden_route_item?(&1, recheck_ids))

      hidden_route_items(origin, recheck_routes) ++
        connection_problems_only(kept_setup) ++
        AgentConnectionSource.pending_items(origin)
    end
  end

  @spec setup_action_route_ids([Item.t()]) :: MapSet.t(String.t())
  defp setup_action_route_ids(setup_items) do
    for %Item{id: {:route_setup, route_id}, meta: %{intent: intent}} <- setup_items,
        not match?({:check_route, _id, _short}, intent),
        into: MapSet.new(),
        do: route_id
  end

  @spec duplicate_hidden_route_item?(Item.t(), MapSet.t(String.t())) :: boolean()
  defp duplicate_hidden_route_item?(%Item{id: {:route_setup, route_id}}, hidden_ids),
    do: MapSet.member?(hidden_ids, route_id)

  defp duplicate_hidden_route_item?(_item, _hidden_ids), do: false

  # The same connection rows can show account status in the separate setup picker.
  @spec connection_problems_only([Item.t()]) :: [Item.t()]
  defp connection_problems_only(items) do
    Enum.map(items, fn
      %Item{status: %Status{tone: tone}} = item when tone in [:ready, :checking, :neutral] ->
        %{item | status: nil}

      item ->
        item
    end)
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
  defp external_provider_items(%{mode: :home} = origin) do
    {active_provider_id, active_model_id} =
      case Map.get(origin, :current_choice) do
        {:provider, id, _label} -> {id, nil}
        {:provider_model, id, model_id, _label} -> {id, model_id}
        _other -> {nil, nil}
      end

    :local
    |> ProviderChoices.list()
    |> Enum.map(fn choice ->
      choice
      |> format_provider_choice(
        ProviderChoices.active?(choice, active_provider_id, active_model_id)
      )
      |> with_origin(origin, ProviderChoices.intent(choice))
    end)
  end

  defp external_provider_items(%{target: %{session: session}} = origin) do
    active_provider_id = origin.connection.provider_id
    active_model_id = origin.connection.provider_model_name

    session
    |> ProviderChoices.list()
    |> Enum.map(fn choice ->
      choice
      |> format_provider_choice(
        ProviderChoices.active?(choice, active_provider_id, active_model_id)
      )
      |> with_origin(origin, ProviderChoices.intent(choice))
    end)
  end

  @spec format_provider_choice(ProviderChoices.Choice.t(), boolean()) :: Item.t()
  defp format_provider_choice(%ProviderChoices.Choice{model_id: nil} = choice, active?) do
    %Item{
      id: {:provider, choice.provider_id},
      label: choice.label,
      description: provider_detail(choice.status),
      status: provider_item_status(choice.status),
      group: choice.provider_name,
      search_text: "#{choice.provider_name} #{choice.provider_id} provider agent",
      active: active?
    }
  end

  defp format_provider_choice(%ProviderChoices.Choice{} = choice, active?) do
    status_desc = provider_detail(choice.status)

    description =
      case choice.model_description do
        desc when is_binary(desc) and desc != "" -> "#{status_desc} · #{desc}"
        _absent -> status_desc
      end

    %Item{
      id: {:provider_model, choice.provider_id, choice.model_id},
      label: choice.label,
      description: description,
      status: provider_item_status(choice.status),
      group: choice.provider_name,
      search_text:
        "#{choice.provider_name} #{choice.provider_id} #{choice.label} #{choice.model_id}",
      active: active?
    }
  end

  @spec provider_item_status(ProviderStatus.t()) :: Status.t() | nil
  defp provider_item_status(%ProviderStatus{availability: {:unavailable, _reason, _remedy}}),
    do: Status.new(:error, "Unavailable")

  defp provider_item_status(%ProviderStatus{}), do: nil

  @spec provider_detail(ProviderStatus.t()) :: String.t()
  defp provider_detail(%ProviderStatus{availability: :unknown} = status),
    do: "Checking… · #{ProviderChoices.status_detail(status)}"

  defp provider_detail(status), do: ProviderChoices.status_detail(status)

  @spec connect_another_item(map(), CredentialSnapshot.t()) :: [Item.t()]
  defp connect_another_item(%{mode: :home} = origin, connected) do
    [connect_another_row(origin, connected)]
  end

  defp connect_another_item(%{target: %{session: session}} = origin, connected)
       when is_pid(session) do
    [connect_another_row(origin, connected)]
  end

  defp connect_another_item(_other, _connected), do: []

  @spec connect_another_row(map(), CredentialSnapshot.t()) :: Item.t()
  defp connect_another_row(origin, connected) do
    item = %Item{
      id: {:connection, :connect_another_provider},
      label: "Connect another provider…",
      description: "Sign in, manage API keys, or retry the connection.",
      search_text: "connect another provider sign in login api key retry",
      group: "Connections"
    }

    with_origin(item, origin, {:connections, connected})
  end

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
    if node(session) != node(), do: Session.request_model_discovery(session)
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

  @spec fetch_home_models(map()) ::
          {{:ok, [ModelCandidate.t()]} | {:error, term()}, String.t() | nil, map()}
  defp fetch_home_models(origin) do
    provider_opts = Map.get(origin, :provider_opts, [])
    options_server = Map.get(origin, :options_server, Minga.Config.Options)
    current_id = home_current_selection_id(origin, options_server)

    if Keyword.has_key?(provider_opts, :credential_opts) or
         Keyword.has_key?(provider_opts, :model_resolver_opts) do
      candidates = fetch_home_candidates(provider_opts, options_server, current_id)
      {{:ok, candidates}, nil, %{}}
    else
      case ModelDiscovery.await_shared() do
        {:ok, candidates, notice, _token} ->
          {{:ok, mark_home_current(candidates, current_id)}, notice, %{}}

        :unavailable ->
          candidates = fetch_home_candidates(provider_opts, options_server, current_id)
          {{:ok, candidates}, nil, %{}}
      end
    end
  end

  @spec home_current_selection_id(map(), Minga.Config.Options.server()) :: String.t() | nil
  defp home_current_selection_id(%{current_choice: %ModelSelection{} = selection}, _options),
    do: ModelSelection.id(selection)

  defp home_current_selection_id(_origin, options_server) do
    MingaAgent.Config.configured_model(options_server)
  rescue
    ArgumentError -> nil
  catch
    :exit, _reason -> nil
  end

  @spec mark_home_current([ModelCandidate.t()], String.t() | nil) :: [ModelCandidate.t()]
  defp mark_home_current(candidates, nil), do: candidates

  defp mark_home_current(candidates, current_id) do
    Enum.map(candidates, fn candidate ->
      %{candidate | current: home_candidate_matches?(candidate.selection, current_id)}
    end)
  end

  @spec home_candidate_matches?(ModelSelection.t(), String.t()) :: boolean()
  defp home_candidate_matches?(selection, current_id) do
    id = ModelSelection.id(selection)

    if String.starts_with?(current_id, "ms2_") do
      base_id = current_id |> String.split(":", parts: 2) |> hd()
      id == base_id or ModelResolver.default_reference(selection) == current_id
    else
      {model_id, provider} = MingaAgent.Config.split_model_spec(current_id)

      selection.route.model_id == model_id and
        (is_nil(provider) or selection.route.model_provider == provider or
           Atom.to_string(selection.route.request_provider) == provider)
    end
  end

  @spec fetch_home_candidates(keyword(), Minga.Config.Options.server(), String.t() | nil) ::
          [ModelCandidate.t()]
  defp fetch_home_candidates(provider_opts, options_server, current_id) do
    resolver_opts = Keyword.get(provider_opts, :model_resolver_opts, [])
    credential_opts = Keyword.get(provider_opts, :credential_opts, [])
    snapshot = Credentials.snapshot(credential_opts)

    config =
      Keyword.get_lazy(provider_opts, :config, fn ->
        home_resolver_config(options_server)
      end)

    candidates =
      ModelResolver.candidates(
        Keyword.merge(resolver_opts,
          config: config,
          credential_snapshot: snapshot
        )
      )

    mark_home_current(candidates, current_id)
  end

  @spec home_resolver_config(Minga.Config.Options.server()) :: MingaAgent.Config.t()
  defp home_resolver_config(options_server) do
    %MingaAgent.Config{
      model:
        MingaAgent.Config.configured_model(options_server) ||
          MingaAgent.Config.unconfigured_model(),
      model_favorites: Minga.Config.Options.get(options_server, :agent_model_favorites) || [],
      models: Minga.Config.Options.get(options_server, :agent_models) || []
    }
  rescue
    ArgumentError -> %MingaAgent.Config{}
  catch
    :exit, _reason -> %MingaAgent.Config{}
  end

  @spec home_status_label([ModelCandidate.t()]) :: String.t()
  defp home_status_label([]),
    do: "Choose a model or connect a provider. Your draft will not be sent."

  defp home_status_label(_models),
    do: "Choose a model for your next chat. Selecting a model does not send your draft."

  @spec with_origin(Item.t(), map(), term()) :: Item.t()
  defp with_origin(item, %{mode: :home}, intent) do
    %{item | meta: %{mode: :home, intent: intent}}
  end

  defp with_origin(item, origin, intent) do
    %{item | meta: %{target: origin.target, intent: intent}}
  end

  @spec put_choice(Item.t(), ModelChoices.choice()) :: Item.t()
  defp put_choice(%Item{meta: meta} = item, choice),
    do: %{item | meta: Map.put(meta, :choice, choice)}

  # The levels each model would use: the ones you picked per model and your default, read from the config, and the
  # level the conversation uses now, from its captured connection.
  @spec remembered_levels(map()) :: ModelChoices.remembered()
  defp remembered_levels(%{mode: :home} = origin) do
    options_server = Map.get(origin, :options_server, Minga.Config.Options)

    {overrides, default} =
      try do
        MingaAgent.Config.remembered_thinking_levels(options_server)
      rescue
        ArgumentError -> {%{}, nil}
      catch
        :exit, _reason -> {%{}, nil}
      end

    in_use =
      case Map.get(origin, :current_choice) do
        %ModelSelection{} = selection -> selection.policy.reasoning.effort
        _other -> nil
      end

    %{overrides: overrides, default: default, in_use: in_use}
  end

  defp remembered_levels(%{connection: connection}) do
    {overrides, default} = MingaAgent.Config.remembered_thinking_levels()
    %{overrides: overrides, default: default, in_use: level_in_use(connection)}
  end

  @spec level_in_use(ConnectionSnapshot.t()) :: String.t() | nil
  defp level_in_use(%ConnectionSnapshot{queued_model_selection: %ModelSelection{} = queued}),
    do: queued.policy.reasoning.effort

  defp level_in_use(%ConnectionSnapshot{model_selection: %ModelSelection{} = selection}),
    do: selection.policy.reasoning.effort

  defp level_in_use(_connection), do: nil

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

  # The description carries non-column account, plan reset, or capability notes. Comparable details
  # (price, context size, thinking level) live in `columns` so frontends align them on the right.
  # Unavailable routes emit one group notice instead of repeating the chip and remedy on each row.
  @spec format_candidate(ModelCandidate.t(), ModelChoices.choice(), DateTime.t()) :: Item.t()
  defp format_candidate(
         %ModelCandidate{
           selection: %ModelSelection{route: %{request_provider: :contributed}} = selection,
           inference_route: %{status: status}
         } = candidate,
         choice,
         now
       ) do
    route = selection.route
    policy = selection.policy
    {badge, detail} = route_presentation(status, policy, now)

    columns =
      {metered_cost(policy), format_context(policy.limits.context), thinking_detail(choice)}

    description =
      [
        detail,
        compact_capabilities(policy.capabilities)
      ]
      |> List.flatten()
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" · ")

    %Item{
      id: ModelSelection.id(selection),
      label: route.display_name,
      description: contributed_detail(route.model_provider, description),
      annotation: if(candidate.favorite, do: "★ favorite", else: nil),
      status: badge,
      group: choice.provider,
      columns: columns,
      disabled: unavailable_route?(status),
      search_text: "#{choice.provider} #{route.model_provider} #{route.model_id}",
      active: candidate.current
    }
  end

  # Only a reached usage limit gets a badge on catalog rows. The reset comes first in the description.
  defp format_candidate(%ModelCandidate{selection: selection} = candidate, choice, now) do
    route = selection.route
    policy = selection.policy
    endpoint = endpoint_label(route.execution.base_url, route.execution.path)
    credential = ModelSelection.credential_id(selection.credential)
    route_name = choice.provider
    limit = active_usage_limit(candidate.usage_limit, now)

    columns = {
      metered_cost(policy),
      format_context(policy.limits.context),
      catalog_thinking(selection, choice)
    }

    description =
      [
        usage_limit_detail(limit, now),
        catalog_limitations(selection)
      ]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" · ")

    %Item{
      id: ModelSelection.id(selection),
      label: route.display_name,
      description: description,
      annotation: if(candidate.favorite, do: "★ favorite", else: nil),
      status: catalog_status(limit),
      group: route_name,
      columns: columns,
      search_text:
        "#{route_name} #{route.model_provider} #{route.model_id} #{route.execution.wire_protocol} #{endpoint} #{credential}",
      active: candidate.current
    }
  end

  @spec hidden_route_candidate?(ModelCandidate.t()) :: boolean()
  defp hidden_route_candidate?(%ModelCandidate{
         selection: %ModelSelection{route: %{request_provider: :contributed}},
         inference_route: %{status: %{availability: {:unavailable, reason, _remedy}}}
       })
       when reason in @hidden_route_reasons,
       do: true

  defp hidden_route_candidate?(%ModelCandidate{}), do: false

  @spec unavailable_route?(InferenceRouteStatus.t()) :: boolean()
  defp unavailable_route?(%{availability: {:unavailable, reason, _remedy}})
       when reason != :rate_limited,
       do: true

  defp unavailable_route?(_status), do: false

  @spec build_group_notices([ModelCandidate.t()]) :: [GroupNotice.t()]
  defp build_group_notices(candidates) do
    candidates
    |> Enum.reduce({MapSet.new(), []}, &accumulate_group_notice/2)
    |> elem(1)
    |> Enum.reverse()
  end

  @spec accumulate_group_notice(ModelCandidate.t(), {MapSet.t(String.t()), [GroupNotice.t()]}) ::
          {MapSet.t(String.t()), [GroupNotice.t()]}
  defp accumulate_group_notice(
         %ModelCandidate{
           selection: %ModelSelection{route: %{request_provider: :contributed}},
           inference_route: %{status: %{availability: {:unavailable, reason, remedy}} = status}
         } = candidate,
         {seen, acc}
       ) do
    group = ModelChoices.provider(candidate)

    if MapSet.member?(seen, group) do
      {seen, acc}
    else
      badge = group_notice_badge(reason, status)
      {MapSet.put(seen, group), [GroupNotice.new(group, badge, remedy) | acc]}
    end
  end

  defp accumulate_group_notice(_candidate, acc), do: acc

  @spec group_notice_badge(atom(), InferenceRouteStatus.t()) :: Status.t()
  defp group_notice_badge(:rate_limited, _status), do: limit_reached_status()
  defp group_notice_badge(_reason, status), do: AgentConnectionSource.availability_status(status)

  @spec hidden_route_entries(map(), [ModelCandidate.t()], [ModelCandidate.t()]) :: [
          {String.t(), String.t(), String.t(), atom(), String.t(), String.t()}
        ]
  defp hidden_route_entries(origin, models, visible_models) do
    visible_route_ids =
      for %ModelCandidate{selection: %ModelSelection{route: %{origin: {:contributed, id, _}}}} <-
            visible_models,
          into: MapSet.new(),
          do: id

    from_registry = registry_hidden_routes(origin, visible_route_ids)

    from_candidates =
      for %ModelCandidate{
            selection: %ModelSelection{route: %{origin: {:contributed, id, _}}},
            inference_route: %{
              display_name: display_name,
              status: %{availability: {:unavailable, reason, remedy}}
            }
          } <- models,
          reason in @hidden_route_reasons,
          into: %{},
          do: {id, {id, display_name, display_name, reason, remedy, ""}}

    from_registry
    |> Map.merge(from_candidates, fn _id,
                                     {id, reg_display, short_name, _reg_reason, _reg_remedy,
                                      action_label},
                                     {_cid, cand_display, _cand_short, reason, remedy,
                                      _cand_action} ->
      {id, reg_display || cand_display, short_name, reason, remedy, action_label}
    end)
    |> Map.values()
    |> Enum.sort_by(&elem(&1, 0))
  end

  @spec registry_hidden_routes(map(), MapSet.t(String.t())) :: %{String.t() => tuple()}
  defp registry_hidden_routes(%{mode: :home} = origin, visible_route_ids) do
    registry =
      origin
      |> Map.get(:provider_opts, [])
      |> Keyword.get(:model_resolver_opts, [])
      |> Keyword.get(:inference_routes)

    cond do
      not is_nil(registry) ->
        registry
        |> InferenceRouteRegistry.cached_list()
        |> hidden_entries_from_specs(visible_route_ids)

      isolated_home_origin?(origin) ->
        %{}

      true ->
        InferenceRouteRegistry
        |> InferenceRouteRegistry.cached_list()
        |> hidden_entries_from_specs(visible_route_ids)
    end
  end

  defp registry_hidden_routes(%{target: %{session: session}}, visible_route_ids)
       when is_pid(session) do
    # minga:allow-blocking — runs inside async_fetch/1 worker only
    case Session.inference_route_display_setups(session) do
      {:ok, entries} -> hidden_entries_from_display_setups(entries, visible_route_ids)
      {:error, :unsupported} -> %{}
    end
  catch
    :exit, _reason -> %{}
  end

  defp registry_hidden_routes(_origin, _visible_route_ids), do: %{}

  @spec hidden_entries_from_display_setups(
          [{String.t(), String.t(), String.t(), InferenceRouteStatus.t(), String.t()}],
          MapSet.t(String.t())
        ) :: %{String.t() => tuple()}
  defp hidden_entries_from_display_setups(entries, visible_route_ids) do
    for {id, display_name, short_name, %{availability: {:unavailable, reason, remedy}},
         action_label} <- entries,
        reason in @hidden_route_reasons or not MapSet.member?(visible_route_ids, id),
        into: %{} do
      {id, {id, display_name, short_name, reason, remedy, action_label}}
    end
  end

  @spec hidden_entries_from_specs([InferenceRouteRegistry.Entry.t()], MapSet.t(String.t())) :: %{
          String.t() => tuple()
        }
  defp hidden_entries_from_specs(entries, visible_route_ids) do
    for %{spec: spec, status: %{availability: {:unavailable, reason, remedy}}} <- entries,
        reason in @hidden_route_reasons or not MapSet.member?(visible_route_ids, spec.id),
        into: %{} do
      action_label =
        case spec.setup_action do
          %{label: label} when is_binary(label) -> label
          _none -> ""
        end

      {spec.id,
       {spec.id, spec.display_name, InferenceRouteSpec.short_name(spec), reason, remedy,
        action_label}}
    end
  end

  @spec hidden_route_items(map(), [tuple()]) :: [Item.t()]
  defp hidden_route_items(origin, hidden_routes) do
    Enum.map(hidden_routes, fn {route_id, display_name, short_name, reason, remedy, action_label} ->
      intent =
        case origin do
          %{mode: :home} -> {:check_shared_route, route_id, short_name}
          _chat -> {:check_route, route_id, short_name}
        end

      %Item{
        id: {:route_setup, route_id},
        label: display_name,
        description: hidden_route_description(reason, remedy),
        status: hidden_route_status(reason),
        group: "Connections",
        search_text:
          "#{display_name} #{short_name} #{route_id} #{action_label} connection recheck retry"
      }
      |> with_origin(origin, intent)
    end)
  end

  @spec hidden_route_status(atom()) :: Status.t()
  defp hidden_route_status(:no_subscription), do: Status.new(:error, "No subscription")
  defp hidden_route_status(:not_signed_in), do: Status.new(:error, "Not signed in")
  defp hidden_route_status(:rate_limited), do: limit_reached_status()
  defp hidden_route_status(_reason), do: Status.new(:error, "Unavailable")

  @spec hidden_route_description(atom(), String.t()) :: String.t()
  defp hidden_route_description(_reason, remedy),
    do: "#{remedy} Select to re-check."

  @spec active_hidden_route_notice(ConnectionSnapshot.t(), [tuple()]) :: String.t() | nil
  defp active_hidden_route_notice(
         %ConnectionSnapshot{
           model_selection: %ModelSelection{route: %{origin: {:contributed, route_id, _}}}
         },
         hidden_routes
       ) do
    case Enum.find(hidden_routes, &(elem(&1, 0) == route_id)) do
      {^route_id, display_name, _short, _reason, remedy, _label} ->
        "Current chat uses #{display_name}: #{remedy}"

      nil ->
        nil
    end
  end

  defp active_hidden_route_notice(_connection, _hidden_routes), do: nil

  @spec contributed_detail(String.t(), String.t()) :: String.t()
  defp contributed_detail("gateway-" <> _name, description),
    do: Encoding.utf8_prefix_bytes(description, 512)

  defp contributed_detail(_route_id, description), do: description

  # Cached candidates can outlive a limit's reset time.
  @spec active_usage_limit(UsageLimit.t() | nil, DateTime.t()) :: UsageLimit.t() | nil
  defp active_usage_limit(nil, _now), do: nil

  defp active_usage_limit(%UsageLimit{} = limit, now),
    do: if(UsageLimit.in_force?(limit, now), do: limit)

  # An observed usage limit uses the same badge as a contributed route's refusing plan window; the row stays selectable.
  @spec catalog_status(UsageLimit.t() | nil) :: Status.t() | nil
  defp catalog_status(nil), do: nil
  defp catalog_status(%UsageLimit{}), do: limit_reached_status()

  @spec usage_limit_detail(UsageLimit.t() | nil, DateTime.t()) :: String.t()
  defp usage_limit_detail(nil, _now), do: ""

  defp usage_limit_detail(limit, now),
    do: limit |> UsageLimit.plan_window() |> window_reset_label(now)

  @spec catalog_thinking(ModelSelection.t(), ModelChoices.choice()) :: String.t()
  defp catalog_thinking(%ModelSelection{route: %{request_provider: :apple}}, _choice),
    do: "no thinking controls"

  defp catalog_thinking(_selection, choice), do: thinking_detail(choice)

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

  @spec route_presentation(InferenceRouteStatus.t(), ModelSelection.Policy.t(), DateTime.t()) ::
          {Status.t() | nil, [String.t()]}
  defp route_presentation(%{availability: {:ready, account}} = status, policy, now) do
    plan = plan_state(status, policy, now)
    {plan_badge(plan), [account, plan_detail(plan, now)]}
  end

  defp route_presentation(
         %{availability: {:unavailable, _reason, _remedy}},
         _policy,
         _now
       ),
       do: {nil, []}

  defp route_presentation(%{availability: :unknown} = status, policy, now) do
    plan = plan_state(status, policy, now)
    {plan_badge(plan), ["Not checked", plan_detail(plan, now)]}
  end

  @spec plan_badge(plan_state()) :: Status.t() | nil
  defp plan_badge({:limit_reached, _window}), do: limit_reached_status()

  defp plan_badge({:near_limit, window}),
    do: Status.new(:warn, "Near limit · #{PlanWindow.percent(window)}%")

  defp plan_badge(_plan), do: nil

  @spec limit_reached_status() :: Status.t()
  defp limit_reached_status, do: Status.new(:error, "Limit reached")

  @spec plan_detail(plan_state(), DateTime.t()) :: String.t()
  defp plan_detail(:checking, _now), do: "checking plan usage"
  defp plan_detail(:unreported, _now), do: ""

  defp plan_detail({:within_limit, window}, now),
    do: "#{window_reset_label(window, now)} · #{PlanWindow.percent(window)}% used"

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

  # The level the model would use if chosen now; choosing a row with more than one level opens the others.
  @spec thinking_detail(ModelChoices.choice()) :: String.t()
  defp thinking_detail(%ModelChoices{levels: [_only]}), do: "thinking fixed"
  defp thinking_detail(%ModelChoices{level: nil}), do: ""
  defp thinking_detail(%ModelChoices{level: level}), do: "thinking #{level}"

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
