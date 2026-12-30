defmodule MingaEditor.Agent.SemanticUI.Registry do
  @moduledoc "Semantic agent UI publication API and extension manifest subscriber."

  use GenServer

  alias Minga.Config.Loader
  alias Minga.Extension.{ContributionCleanup, Manifest, Publication, PublicationValidation}
  alias Minga.RenderModel.UI.{Action, AgentChat, ExtensionPanel}
  alias MingaEditor.Agent.SemanticUI.Entry
  alias MingaEditor.Extension.PanelOffers
  alias MingaEditor.State, as: EditorState

  @type table :: Publication.t() | GenServer.server()
  @type source :: Publication.source()
  @type surface :: Entry.surface()
  @type payload :: Entry.payload()
  @type register_attrs :: map() | keyword() | Entry.t()
  @type selector :: String.t() | {surface(), String.t()}
  @typep destination :: Publication.origin() | :config_declarations
  @typep publish_mode :: :merge | :replace | :initialize

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @spec default_table() :: table()
  def default_table, do: Publication

  @spec register(source(), register_attrs()) :: Publication.result()
  def register(source, attrs), do: with_origin(Publication, source, &register_entry(&1, attrs))

  @spec register(table(), source(), register_attrs()) :: Publication.result()
  def register(host, source, attrs), do: with_origin(host, source, &register_entry(&1, attrs))

  @spec register_entry(destination(), register_attrs()) :: Publication.result()
  defp register_entry(destination, attrs) do
    with :ok <- PublicationValidation.data(attrs),
         {:ok, entry} <- Entry.new(destination_source(destination), attrs) do
      publish_entries(destination, %{{entry.surface, entry.id} => entry}, :merge)
    end
  end

  @spec register_many(source(), [register_attrs()]) :: Publication.result()
  def register_many(source, entries),
    do: with_origin(Publication, source, &register_batch(&1, entries))

  @spec register_many(table(), source(), [register_attrs()]) :: Publication.result()
  def register_many(host, source, entries),
    do: with_origin(host, source, &register_batch(&1, entries))

  @spec register_batch(destination(), [register_attrs()], publish_mode()) ::
          Publication.result()
  defp register_batch(destination, entries, mode \\ :replace) do
    with :ok <- PublicationValidation.data(entries),
         {:ok, values} <- normalize_entries(destination_source(destination), entries, %{}) do
      publish_entries(destination, values, mode)
    end
  end

  @spec publish_entries(destination(), %{{surface(), String.t()} => Entry.t()}, publish_mode()) ::
          Publication.result()
  defp publish_entries(:config_declarations, entries, mode) do
    case Enum.find_value(entries, fn {_key, entry} -> entry.action_handler end) do
      nil ->
        Loader.stage_semantic_ui(fn current ->
          {:ok, if(mode == :replace, do: entries, else: Map.merge(current, entries))}
        end)

      handler ->
        {:error, {:action_handler_not_owned, elem(handler, 0)}}
    end
  end

  defp publish_entries(origin, entries, mode),
    do: Publication.publish(origin, :semantic, Map.to_list(entries), mode)

  @doc "Publishes a unique local entry, or an exact `{surface, id}` when the local ID is shared."
  @spec publish(source(), selector(), payload(), [Action.t()] | nil) :: Publication.result()
  def publish(source, id, payload, actions \\ nil),
    do: with_origin(Publication, source, &publish_entry(&1, id, payload, actions))

  @spec publish(table(), source(), selector(), payload(), [Action.t()] | nil) ::
          Publication.result()
  def publish(host, source, id, payload, actions),
    do: with_origin(host, source, &publish_entry(&1, id, payload, actions))

  @spec publish_entry(destination(), selector(), payload(), [Action.t()] | nil) ::
          Publication.result()
  defp publish_entry(destination, id, payload, actions) do
    with :ok <- PublicationValidation.data({payload, actions}) do
      transform = &Entry.publish(&1, payload, actions)

      case destination do
        :config_declarations -> update_declaration(id, transform, {:error, :not_found})
        origin -> Publication.update(origin, :semantic, id, transform)
      end
    end
  end

  @doc "Withdraws a unique local entry or the exact selected surface entry."
  @spec unregister(source(), selector()) :: Publication.result()
  def unregister(source, id), do: unregister(Publication, source, id)

  @spec unregister(table(), source(), selector()) :: Publication.result()
  def unregister(host, source, id),
    do: with_origin(host, source, &unregister_entry(&1, id))

  @spec unregister_entry(destination(), selector()) :: Publication.result()
  defp unregister_entry(:config_declarations, id),
    do: update_declaration(id, fn _entry -> {:ok, nil} end, :ok)

  defp unregister_entry(origin, id), do: Publication.remove(origin, :semantic, id)

  @spec unregister_source(source()) :: Publication.result()
  def unregister_source(source), do: unregister_source(Publication, source)

  @spec unregister_source(table(), source()) :: Publication.result()
  def unregister_source(host, source), do: with_origin(host, source, &clear_source/1)

  @spec clear_source(destination()) :: Publication.result()
  defp clear_source(:config_declarations), do: Loader.stage_semantic_ui(fn _ -> {:ok, %{}} end)
  defp clear_source(origin), do: Publication.remove_all(origin, :semantic)

  @spec update_declaration(
          selector(),
          (Entry.t() -> {:ok, Entry.t() | nil} | {:error, term()}),
          Publication.result()
        ) :: Publication.result()
  defp update_declaration(selector, transform, missing) do
    Loader.stage_semantic_ui(fn entries ->
      with {:ok, key} <- declaration_key(selector, entries),
           {:ok, updated} <- transform.(Map.fetch!(entries, key)) do
        {:ok, if(updated, do: Map.put(entries, key, updated), else: Map.delete(entries, key))}
      else
        {:error, :not_found} when missing == :ok -> :unchanged
        error -> error
      end
    end)
  end

  @spec declaration_key(selector(), Loader.semantic_ui_declarations()) ::
          {:ok, {surface(), String.t()}} | {:error, term()}
  defp declaration_key({surface, id} = key, entries)
       when surface in [:panel, :dashboard_section, :transcript_enrichment] and is_binary(id) do
    if Map.has_key?(entries, key), do: {:ok, key}, else: {:error, :not_found}
  end

  defp declaration_key(id, entries) when is_binary(id) do
    case for({{_, ^id} = key, _entry} <- entries, do: key) do
      [key] -> {:ok, key}
      [] -> {:error, :not_found}
      _ -> {:error, {:ambiguous_agent_ui_id, id}}
    end
  end

  defp declaration_key(_selector, _entries), do: {:error, :invalid_agent_ui_id}

  @doc "Finds a unique local ID across this editor. Missing and ambiguous IDs return nil."
  @spec get(String.t()) :: Entry.t() | nil
  def get(id), do: get(Publication, id)

  @spec get(table(), String.t()) :: Entry.t() | nil
  def get(host, id) do
    with {:ok, host} <- fetch_host(host),
         %{value: entry} <- Publication.semantic_entry(host, id),
         do: entry,
         else: (_ -> nil)
  end

  @spec all(table()) :: [Entry.t()]
  def all(host \\ Publication) do
    case fetch_host(host) do
      {:ok, host} ->
        host
        |> Publication.semantic_entries()
        |> Enum.map(& &1.value)
        |> Enum.sort_by(&{&1.priority, &1.id})

      _ ->
        []
    end
  end

  @spec entries(surface()) :: [Entry.t()]
  def entries(surface), do: entries(Publication, surface)

  @spec entries(table(), surface()) :: [Entry.t()]
  def entries(host, surface) do
    case fetch_host(host) do
      {:ok, host} ->
        host
        |> Publication.semantic_entries(surface)
        |> Enum.map(& &1.value)
        |> Enum.sort_by(&{&1.priority, &1.id})

      _ ->
        []
    end
  end

  @spec transcript_enrichments(table()) :: [{pos_integer(), AgentChat.message_body()}]
  def transcript_enrichments(host \\ Publication) do
    case fetch_host(host) do
      {:ok, host} -> transcript_enrichment_snapshot(host)
      _ -> []
    end
  end

  @doc "Reads the transcript footer from the exact editor publication table without resolving a host."
  @spec transcript_enrichment_snapshot(Publication.t() | nil) ::
          [{pos_integer(), AgentChat.message_body()}]
  def transcript_enrichment_snapshot(host) do
    host
    |> Publication.semantic_entries(:transcript_enrichment)
    |> Enum.sort_by(&{&1.value.priority, &1.value.id, &1.card_id})
    |> Enum.map(&{&1.card_id, &1.value.payload})
  end

  @spec panel(Entry.t()) :: ExtensionPanel.Panel.t()
  def panel(%Entry{surface: :panel, payload: panel}), do: panel

  def panel(%Entry{surface: :dashboard_section, id: id, source: source, payload: content}) do
    %ExtensionPanel.Panel{
      extension: source_label(source),
      panel_id: "agent-dashboard-#{id}",
      title: "Agent Dashboard",
      position: :right,
      size: {:percent, 30},
      visible?: true,
      content: content
    }
  end

  @spec dispatch_action(EditorState.t(), String.t(), String.t(), map()) :: EditorState.t()
  def dispatch_action(state, id, action, context \\ %{}),
    do: dispatch_action(state.extension_surfaces.panel_publication, state, id, action, context)

  @spec dispatch_action(table(), EditorState.t(), String.t(), String.t(), map()) ::
          EditorState.t()
  def dispatch_action(host, state, id, action, context) do
    with {:ok, host} <- fetch_host(host),
         %{value: entry} = slot <- Publication.semantic_entry(host, id),
         %Action{enabled?: true} = offered <- Enum.find(entry.actions, &(&1.id == action)) do
      PanelOffers.dispatch_bound(state, slot, offered, context)
    else
      _ -> state
    end
  end

  @impl true
  @spec init(:ok) :: {:ok, :ok}
  def init(:ok) do
    Minga.Events.subscribe(:extension_agent_contributions_started)
    ContributionCleanup.register(:agent_semantic_ui_registry, &cleanup_non_extension/1)
    {:ok, :ok}
  end

  @spec cleanup_non_extension(source()) :: Publication.result()
  defp cleanup_non_extension({:extension, _}), do: :ok

  defp cleanup_non_extension(source) do
    case unregister_source(source) do
      {:error, :publication_host_unavailable} -> :ok
      result -> result
    end
  end

  @impl true
  @spec handle_info(term(), :ok) :: {:noreply, :ok}
  def handle_info(
        {:minga_event, :extension_agent_contributions_started,
         %{publication: origin, manifest: %Manifest{} = manifest}},
        :ok
      ) do
    publish_manifest(origin, manifest)
    {:noreply, :ok}
  end

  def handle_info(_message, :ok), do: {:noreply, :ok}

  @doc false
  @spec publish_manifest(Publication.origin(), Manifest.t()) :: :ok
  def publish_manifest(_origin, %Manifest{agent_ui_metadata: []}), do: :ok

  def publish_manifest(origin, %Manifest{agent_ui_metadata: entries}) do
    case register_batch(origin, entries, :initialize) do
      :ok ->
        :ok

      {:error, reason} ->
        Minga.Log.warning(
          :agent,
          "Ignoring semantic agent UI for #{inspect(origin.source)}: #{inspect(reason)}"
        )
    end
  end

  @spec normalize_entries(source(), term(), map()) :: {:ok, map()} | {:error, term()}
  defp normalize_entries(_source, [], entries), do: {:ok, entries}

  defp normalize_entries(source, [attrs | rest], entries) do
    with {:ok, entry} <- Entry.new(source, attrs) do
      key = {entry.surface, entry.id}

      if Map.has_key?(entries, key),
        do: {:error, {:duplicate_agent_ui_id, entry.id, :same_batch}},
        else: normalize_entries(source, rest, Map.put(entries, key, entry))
    end
  end

  defp normalize_entries(_source, _entries, _acc), do: {:error, :invalid_agent_ui_metadata}

  @spec with_origin(table(), source(), (destination() -> Publication.result())) ::
          Publication.result()
  defp with_origin(Publication, :config, fun) do
    case Loader.with_semantic_ui_declarations(fn -> fun.(:config_declarations) end) do
      :not_collecting -> with_host_origin(Publication, :config, fun)
      result -> result
    end
  end

  defp with_origin(host, {:extension, _} = source, fun) do
    with {:ok, origin} <- Publication.current_origin(source) do
      case host do
        Publication -> fun.(origin)
        %Publication{} = exact when exact == origin.host -> fun.(origin)
        _ -> {:error, :publication_context_unavailable}
      end
    end
  end

  defp with_origin(host, source, fun), do: with_host_origin(host, source, fun)

  @spec with_host_origin(table(), source(), (Publication.origin() -> Publication.result())) ::
          Publication.result()
  defp with_host_origin(host, source, fun) do
    with {:ok, resolved} <- fetch_host(host),
         {:ok, origin} <- Publication.origin(resolved, source),
         do: fun.(origin)
  end

  @spec destination_source(destination()) :: source()
  defp destination_source(:config_declarations), do: :config
  defp destination_source(origin), do: origin.source

  @spec fetch_host(table() | nil) :: {:ok, Publication.t()} | {:error, term()}
  defp fetch_host(%Publication{} = host), do: {:ok, host}
  defp fetch_host(server), do: Publication.host(server)

  @spec source_label(source()) :: String.t()
  defp source_label(:builtin), do: "builtin"
  defp source_label(:config), do: "config"
  defp source_label({:bundle, name}), do: "bundle:#{name}"
  defp source_label({:extension, name}), do: "extension:#{name}"
end
