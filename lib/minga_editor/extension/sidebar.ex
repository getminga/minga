defmodule MingaEditor.Extension.Sidebar do
  @moduledoc "SDK publication and Editor routing for native sidebars."

  alias Minga.Config.Loader
  alias Minga.Extension.{CallbackInvoker, InvocationContext, Publication, PublicationValidation}

  alias MingaEditor.Extension.{
    AsyncJob,
    NativeFocus,
    Sidebar.Dispatch,
    Sidebar.Entry,
    Sidebar.Snapshot
  }

  alias MingaEditor.Shell.Traditional.{NoticeWorkflow, SidebarWorkflow}
  alias MingaEditor.Sidebar.BuiltinSurfaces
  alias MingaEditor.State

  @reserved ~w(file_tree observatory sessions)
  @default Publication

  @type table :: Publication.t() | GenServer.server() | nil
  @type source :: Publication.source()
  @type action_handler :: Entry.action_handler()
  @type entry :: Entry.t()
  @type selection :: {:ok, State.t()} | :unavailable | :no_action_handler
  @type state_info :: %{
          visible?: boolean(),
          focused?: boolean(),
          badge_count: non_neg_integer() | nil
        }
  @type register_attrs :: map() | keyword()
  @typep entry_action :: (entry(), State.t(), String.t(), map() -> State.t())

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: Publication.start_link(Keyword.delete(opts, :notify))

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  @doc "Returns the default sidebar publication host."
  @spec default_table() :: table()
  def default_table, do: @default

  @doc "Returns the exact publication host attached to the Editor."
  @spec table_for(State.t()) :: table()
  def table_for(%State{extension_surfaces: surfaces}),
    do: surfaces.panel_publication || surfaces.sidebar_registry

  @doc """
  Registers a native sidebar. Omit `placement` for `:left`, or use `placement: :right`
  to keep File Tree on the left. Other values, including `"right"`, return
  `{:error, {:invalid, :placement}}`.

  In trusted `config.exs`, use `:config` as the source. From an admitted extension
  callback, use `{:extension, name}`. Publish rows with `publish_snapshot/3`.

  Each edge shows one sidebar. Showing a list or moving it on config reload leaves an
  occupied edge's selection intact. Use `focus/2` or the sidebar picker to switch it.
  In a narrow window, editor panes take priority. If only one sidebar fits, the keyboard
  target stays visible, even under a picker. Otherwise the left side wins. If neither
  fits, both wait until the window widens.

  See the [sidebar contributions guide](../../../docs/EXTENSION_API.md#sidebar-contributions) for the registration attributes and action handler.
  """
  @doc minga_search: ["sidebar", "register an extension sidebar"]
  @spec register(source(), register_attrs()) :: Publication.result()
  @spec register(table(), source(), register_attrs()) :: Publication.result()
  def register(source, attrs), do: register(@default, source, attrs)

  def register(@default, :config, attrs) do
    stage_config(
      fn declared ->
        with {:ok, entry, _pointer_only?} <- build_entry(:config, attrs),
             do: {:ok, %{declared | entries: Map.put(declared.entries, entry.id, entry)}}
      end,
      fn -> register_at_host(@default, :config, attrs) end
    )
  end

  def register(table, source, attrs), do: register_at_host(table, source, attrs)

  @spec register_at_host(table(), source(), register_attrs()) :: Publication.result()
  defp register_at_host(table, source, attrs) do
    with {:ok, entry, pointer_only?} <- build_entry(source, attrs),
         :ok <- validate_keyboard_declaration(entry, pointer_only?) do
      with_live_origin(table, source, handler_modules(entry), &stage_registration(&1, entry))
    end
  end

  @spec stage_registration(Publication.origin(), entry()) :: Publication.result()
  defp stage_registration(origin, entry) do
    InvocationContext.stage_sidebar(
      origin,
      fn entries ->
        with :ok <- Publication.check_sidebar_setup(origin, entry.id, entry),
             do: {:ok, Map.put(entries, entry.id, entry)}
      end,
      fn -> Publication.publish(origin, :sidebar, [{entry.id, entry}]) end
    )
  end

  @doc "Withdraws one owned sidebar."
  @spec unregister(source(), String.t()) :: Publication.result()
  @spec unregister(table(), source(), String.t()) :: Publication.result()
  def unregister(source, id), do: unregister(@default, source, id)

  def unregister(@default, :config, id) do
    stage_config(
      fn declared -> {:ok, %{declared | entries: Map.delete(declared.entries, id)}} end,
      fn -> unregister_at_host(@default, :config, id) end
    )
  end

  def unregister(table, source, id), do: unregister_at_host(table, source, id)

  @spec unregister_at_host(table(), source(), String.t()) :: Publication.result()
  defp unregister_at_host(table, source, id) do
    with_live_origin(table, source, [], fn origin ->
      stage_owned_change(
        origin,
        id,
        &{:ok, Map.delete(&1, id)},
        fn -> Publication.remove(origin, :sidebar, id) end
      )
    end)
  end

  @doc "Withdraws all sidebars owned by the source."
  @spec unregister_source(source()) :: Publication.result()
  @spec unregister_source(table(), source()) :: Publication.result()
  def unregister_source(source), do: unregister_source(@default, source)

  def unregister_source(table, source) do
    with_live_origin(table, source, [], fn origin ->
      InvocationContext.stage_sidebar(origin, fn _ -> {:ok, %{}} end, fn ->
        Publication.remove_all(origin, :sidebar)
      end)
    end)
  end

  @doc """
  Publishes the rows and selection for an extension sidebar.

  Use the same source and ID you registered with `register/2`. Each row can have a unique string `id` that the action handler receives as `context.item_id`; native row numbers belong only to the displayed snapshot. Invalid or stale publications do not replace the last accepted snapshot.
  """
  @spec publish_snapshot(source(), String.t(), term()) :: Publication.result()
  @spec publish_snapshot(table(), source(), String.t(), term()) :: Publication.result()
  def publish_snapshot(source, id, snapshot), do: publish_snapshot(@default, source, id, snapshot)

  def publish_snapshot(table, source, id, snapshot) do
    with {:ok, snapshot} <- Snapshot.cast(snapshot) do
      update(table, source, id, &Entry.publish_snapshot(&1, snapshot))
    end
  end

  @doc "Changes sidebar visibility. Hiding releases its keyboard focus."
  @spec set_visible(source(), String.t(), boolean()) :: Publication.result()
  @spec set_visible(table(), source(), String.t(), boolean()) :: Publication.result()
  def set_visible(source, id, visible?), do: set_visible(@default, source, id, visible?)

  def set_visible(table, source, id, visible?) when is_boolean(visible?),
    do: update(table, source, id, &Entry.set_visible(&1, visible?))

  def set_visible(_table, _source, _id, _value), do: {:error, {:invalid, :visible?}}

  @doc "Requests keyboard focus on a visible sidebar or releases its focus."
  @spec set_focused(source(), String.t(), boolean()) :: Publication.result()
  @spec set_focused(table(), source(), String.t(), boolean()) :: Publication.result()
  def set_focused(source, id, focused?), do: set_focused(@default, source, id, focused?)

  def set_focused(table, source, id, true) do
    change_entry(table, source, id, fn
      %Entry{visible?: true} = entry -> {:ok, Entry.request_focus(entry, true)}
      _hidden -> {:error, :sidebar_hidden}
    end)
  end

  def set_focused(table, source, id, false),
    do: update(table, source, id, &Entry.request_focus(&1, false))

  def set_focused(_table, _source, _id, _value), do: {:error, {:invalid, :focused?}}

  @doc "Shows the sidebar and requests keyboard focus from the Editor."
  @spec focus(source(), String.t()) :: Publication.result()
  @spec focus(table(), source(), String.t()) :: Publication.result()
  def focus(source, id), do: focus(@default, source, id)

  def focus(table, source, id) do
    update(table, source, id, fn entry ->
      entry |> Entry.set_visible(true) |> Entry.request_focus(true)
    end)
  end

  @doc "Updates a sidebar badge without changing its action offer."
  @spec set_badge_count(source(), String.t(), non_neg_integer() | nil) :: Publication.result()
  @spec set_badge_count(table(), source(), String.t(), non_neg_integer() | nil) ::
          Publication.result()
  def set_badge_count(source, id, count), do: set_badge_count(@default, source, id, count)

  def set_badge_count(table, source, id, count) do
    if valid_count?(count),
      do: update(table, source, id, &Entry.set_badge_count(&1, count)),
      else: {:error, {:invalid, :badge_count}}
  end

  @doc "Returns visibility, the current keyboard selection and badge state for an owned sidebar."
  @spec state(source(), String.t()) :: {:ok, state_info()} | :error
  @spec state(table(), source(), String.t()) :: {:ok, state_info()} | :error
  def state(source, id), do: state(@default, source, id)

  def state(table, source, id) do
    case origin(table, source) do
      {:ok, origin} -> owned_state(origin, id)
      {:error, _reason} -> :error
    end
  end

  @spec owned_state(Publication.origin(), String.t()) :: {:ok, state_info()} | :error
  defp owned_state(origin, id) do
    case InvocationContext.sidebar_setup_entries(origin) do
      {:ok, entries} ->
        case Map.fetch(entries, id) do
          {:ok, entry} -> sidebar_state(entry, false)
          :error -> :error
        end

      :none ->
        case Publication.sidebar(origin.host, id) do
          %{origin: ^origin, value: entry} = slot -> sidebar_state(entry, focused?(slot))
          _ -> :error
        end
    end
  end

  @spec sidebar_state(entry(), boolean()) :: {:ok, state_info()}
  defp sidebar_state(entry, focused?) do
    {:ok,
     %{
       visible?: entry.visible?,
       focused?: entry.visible? and focused?,
       badge_count: entry.badge_count
     }}
  end

  @spec focused?(Publication.slot()) :: boolean()
  defp focused?(%{origin: %{host: host}, key: key} = slot) do
    case InvocationContext.sidebar_selection(host) do
      {:ok, selected} -> selected == key
      :none -> editor_focused?(host, slot)
    end
  end

  @spec editor_focused?(Publication.t(), Publication.slot()) :: boolean()
  defp editor_focused?(host, slot) do
    case Publication.attached_editor(host) do
      pid when is_pid(pid) and pid != self() -> MingaEditor.sidebar_focused?(pid, slot.key)
      pid when is_pid(pid) -> false
      nil -> requested_focus?(host, slot)
    end
  end

  @doc "Makes live keyboard selection available to a synchronous sidebar callback."
  @spec with_editor_selection(State.t(), (-> result)) :: result when result: var
  def with_editor_selection(%State{} = state, fun) do
    case Publication.host(table_for(state)) do
      {:ok, host} ->
        InvocationContext.with_sidebar_selection(
          host,
          NativeFocus.selected_rail_key(state),
          fun
        )

      {:error, _unavailable} ->
        fun.()
    end
  end

  @doc "Configures a replacement for Sessions or another sidebar's logical slot."
  @spec replace(String.t(), String.t() | nil) :: Publication.result()
  @spec replace(table(), String.t(), String.t() | nil) :: Publication.result()
  def replace(table \\ @default, slot, id)

  def replace(@default, slot, id) do
    stage_config(&stage_replacement(&1, slot, id), fn -> replace_at_host(@default, slot, id) end)
  end

  def replace(table, slot, id), do: replace_at_host(table, slot, id)

  @spec stage_replacement(Loader.sidebar_declarations(), String.t(), String.t() | nil) ::
          {:ok, Loader.sidebar_declarations()} | {:error, term()}
  defp stage_replacement(declared, slot, id) do
    if valid_replacement?(slot, id) do
      replacements =
        if id,
          do: Map.put(declared.replacements, slot, id),
          else: Map.delete(declared.replacements, slot)

      {:ok, %{declared | replacements: replacements}}
    else
      {:error, :invalid_replacement_sidebar}
    end
  end

  @spec replace_at_host(table(), String.t(), String.t() | nil) :: Publication.result()
  defp replace_at_host(table, slot, id) do
    case {trusted_config(), valid_replacement?(slot, id)} do
      {:ok, true} ->
        with {:ok, origin} <- origin(table, :config),
             do: Publication.replace_sidebar(origin, slot, id, &Entry.set_visible(&1, false))

      {:ok, false} ->
        {:error, :invalid_replacement_sidebar}

      {{:error, _reason} = error, _valid?} ->
        error
    end
  end

  @doc "Returns the configured provider when its action handler is available."
  @spec replacement(table(), String.t()) :: entry() | nil
  def replacement(table, slot) do
    with {:ok, host} <- Publication.host(table),
         id when is_binary(id) <- Publication.sidebar_replacement(host, :slot, slot),
         %Entry{source: source, action_handler: handler} = entry
         when source != :builtin and handler != nil <- get(host, id),
         do: entry,
         else: (_missing -> nil)
  end

  @doc "Returns a sidebar’s configured slot or its own ID."
  @spec slot_for(table(), entry()) :: String.t()
  def slot_for(table, %Entry{id: id}) do
    case Publication.host(table) do
      {:ok, host} -> Publication.sidebar_replacement(host, :provider, id) || id
      {:error, _reason} -> id
    end
  end

  @doc "Reads one registration or built-in sidebar by its public ID."
  @spec get(String.t()) :: entry() | nil
  @spec get(table() | State.t(), String.t()) :: entry() | nil
  def get(id), do: get(@default, id)

  def get(%State{} = state, id) when id in @reserved, do: BuiltinSurfaces.get(state, id)
  def get(%State{} = state, id), do: get(table_for(state), id)

  def get(table, id) do
    with {:ok, host} <- Publication.host(table),
         %{value: entry} = slot <- Publication.sidebar(host, id) do
      Entry.set_focused(entry, requested_focus?(host, slot))
    else
      _missing -> nil
    end
  end

  @doc "Lists all sidebar registrations for an explicitly opened picker."
  @spec all() :: [entry()]
  @spec all(table() | State.t()) :: [entry()]
  def all, do: all(@default)

  def all(%State{} = state), do: sort(BuiltinSurfaces.all(state) ++ all(table_for(state)))

  def all(table) do
    case Publication.host(table) do
      {:ok, host} ->
        host
        |> Publication.sidebar_ids()
        |> Enum.map(&get(host, &1))
        |> Enum.reject(&is_nil/1)
        |> sort()

      {:error, _reason} ->
        []
    end
  end

  @doc "Lists visible sidebar registrations in priority order."
  @spec visible(table() | State.t()) :: [entry()]
  @spec visible() :: [entry()]
  def visible(table \\ @default), do: Enum.filter(all(table), & &1.visible?)

  @doc "Returns the Editor-selected sidebar, or its first visible rail by priority."
  @spec active_in_editor(State.t()) :: entry() | nil
  def active_in_editor(%State{} = state) do
    case NativeFocus.occurrence(state) do
      {:rail, offer, _} ->
        case __MODULE__.View.by_offer(state.extension_surfaces.sidebar_view, offer) do
          %{entry: %Entry{} = entry} -> Entry.set_focused(entry, true)
          nil -> active_left(state)
        end

      _other ->
        legacy_active(state)
    end
  end

  @spec legacy_active(State.t()) :: entry() | nil
  defp legacy_active(state) do
    case __MODULE__.View.edge(state, :right) do
      %{offer: nil} -> active_left(state)
      %{entry: %Entry{focused?: true} = right} -> right
      %{entry: right} -> active_left(state) || right
    end
  end

  @spec left_candidate(State.t(), entry() | nil) :: entry() | nil
  def left_candidate(state, candidate) do
    selected = state.extension_surfaces.sidebar_view.left_selected
    builtins = BuiltinSurfaces.all(state)
    active_id = SidebarWorkflow.active_id(state)

    focus =
      Enum.find(builtins, &(&1.id == active_id and &1.visible? and &1.focused?))

    retained =
      case candidate do
        %Entry{id: ^selected, visible?: true} -> candidate
        _other -> Enum.find(builtins, &(&1.id == selected and &1.visible?))
      end

    cond do
      focus != nil -> focus
      match?(%Entry{focused?: true}, candidate) -> candidate
      retained != nil -> retained
      true -> Enum.reduce(builtins, candidate, &prefer_active_sidebar/2)
    end
  end

  @doc "Reads the active rail pinned in a renderer or emit frame."
  @spec active_in_frame(map()) :: entry() | nil
  def active_in_frame(%{intent: %{frame: frame}}), do: Map.get(frame, :active_left_sidebar)

  @doc "Reads the active sidebar for an Editor or a standalone publication owner."
  @spec active_left(State.t() | table()) :: entry() | nil
  @spec active_left() :: entry() | nil
  def active_left(table \\ @default)

  def active_left(%State{extension_surfaces: %{sidebar_view: %{left_fitted?: false}}}), do: nil

  def active_left(%State{} = state),
    do: left_candidate(state, __MODULE__.View.edge(state, :left).entry)

  def active_left(table) do
    with {:ok, host} <- Publication.host(table),
         {_version, requested, _fallback} <- Publication.sidebar_head(host) do
      case requested_slot(host, requested) do
        %{value: %{placement: :left} = entry} -> Entry.set_focused(entry, true)
        _other -> Enum.find(visible(host), &(&1.placement == :left))
      end
    else
      _missing -> nil
    end
  end

  @spec prefer_active_sidebar(entry() | nil, entry() | nil) :: entry() | nil
  defp prefer_active_sidebar(%Entry{visible?: true} = entry, nil), do: entry

  defp prefer_active_sidebar(%Entry{visible?: true} = entry, active) do
    if {not entry.focused?, entry.priority, entry.id} <
         {not active.focused?, active.priority, active.id}, do: entry, else: active
  end

  defp prefer_active_sidebar(_hidden, active), do: active

  @spec sort([entry()]) :: [entry()]
  defp sort(entries), do: Enum.sort_by(entries, &{&1.priority, &1.id})

  @doc "Returns the visible sidebar slot if it still owns the given focus request."
  @spec requested_slot(Publication.t(), {Publication.key(), reference()} | nil) ::
          Publication.slot() | nil
  def requested_slot(host, {key, ref}) do
    case Publication.sidebar(host, elem(key, 3)) do
      %{key: ^key, value: %{visible?: true, focus_request: {^ref, true}}} = slot -> slot
      _stale -> nil
    end
  end

  def requested_slot(_host, nil), do: nil

  @spec requested_focus?(Publication.t(), Publication.slot()) :: boolean()
  defp requested_focus?(host, %{key: key, value: %{focus_request: {ref, true}, visible?: true}}),
    do: match?({_version, {^key, ^ref}, _fallback}, Publication.sidebar_head(host))

  defp requested_focus?(_host, _slot), do: false

  @doc "Gives the displayed sidebar focus from an admitted pointer action."
  @spec pointer_focus(State.t(), String.t()) :: State.t()
  def pointer_focus(state, id) do
    case __MODULE__.View.by_id(state, id).entry do
      %Entry{id: ^id, source: source} when source != :builtin ->
        state |> SidebarWorkflow.select(id) |> __MODULE__.View.capture()

      _other ->
        state
    end
  end

  @doc "Clears extension keyboard focus on document focus, leaving the rail open."
  @spec leave_extension_focus(State.t()) :: State.t()
  def leave_extension_focus(state) do
    case active_in_editor(state) do
      %Entry{source: source, id: id, focused?: true} = entry when source != :builtin ->
        Dispatch.run(
          state,
          slot_for(table_for(state), entry),
          "release",
          %{sidebar_id: id},
          fn editor ->
            editor |> SidebarWorkflow.select(nil) |> __MODULE__.View.capture()
          end
        )

      _other ->
        state
    end
  end

  @doc "Refreshes sidebar selection after a publication may have taken focus from File Tree."
  @spec clear_file_tree_focus_if_superseded(State.t()) :: State.t()
  def clear_file_tree_focus_if_superseded(state), do: __MODULE__.View.capture(state)

  @doc "Hides a published sidebar whose provider left its close action unhandled."
  @spec hide_unhandled(State.t(), String.t()) :: Publication.result()
  def hide_unhandled(state, id) do
    with {:ok, host} <- Publication.host(table_for(state)),
         %{origin: origin} <- Publication.sidebar(host, id) do
      Publication.update(origin, :sidebar, id, &{:ok, Entry.set_visible(&1, false)})
    else
      _missing -> :ok
    end
  end

  @doc "Dispatches a raw input or an internal logical action to a sidebar."
  @spec dispatch_action(table(), State.t(), String.t(), String.t(), map()) :: State.t()
  def dispatch_action(_table, state, id, action, context) do
    case active_in_editor(state) do
      %Entry{id: ^id} = entry -> dispatch_action_for_entry(state, entry, action, context)
      _other -> state
    end
  end

  @doc "Dispatches a semantic action directly through a previously validated sidebar entry."
  @spec dispatch_action_for_entry(
          MingaEditor.State.t(),
          entry(),
          String.t(),
          map()
        ) :: MingaEditor.State.t()
  def dispatch_action_for_entry(state, %Entry{} = entry, action, context) do
    case dispatch_entry_action(entry, state, action, context) do
      {:ok, new_state} -> clear_file_tree_focus_if_superseded(new_state)
      :unavailable -> state
      :no_action_handler -> report_missing_handler(state, entry.id, action)
    end
  end

  @doc "Dispatches an action through the exact slot captured for the displayed sidebar."
  @spec dispatch_bound_action(State.t(), Publication.slot(), String.t(), map()) :: State.t()
  def dispatch_bound_action(state, %{value: entry} = slot, action, context) do
    execute = fn _entry, editor, action, context ->
      invoke_current_slot(slot, editor, action, context)
    end

    case dispatch_entry_action(entry, state, action, context, execute) do
      {:ok, updated} -> clear_file_tree_focus_if_superseded(updated)
      :unavailable -> state
      :no_action_handler -> report_missing_handler(state, entry.id, action)
    end
  end

  @spec invoke_current_slot(Publication.slot(), State.t(), String.t(), map()) :: State.t()
  defp invoke_current_slot(
         %{origin: origin, key: key, revision: revision} = slot,
         state,
         action,
         context
       ) do
    if Publication.current?(origin.host, key, revision) do
      case invoke_bound(slot, state, action, context) do
        {:ok, updated} -> updated
        _unhandled -> state
      end
    else
      state
    end
  end

  @doc "Activates the selected sidebar, or closes it if already active, only for the selected source."
  @spec select(MingaEditor.State.t(), source(), String.t()) :: selection()
  def select(state, source, id) do
    case get(state, id) do
      %Entry{source: ^source} = entry ->
        active? = match?(%Entry{id: ^id, source: ^source}, active_in_editor(state))

        case select_entry(entry, state, active?) do
          {:ok, new_state} -> {:ok, clear_file_tree_focus_if_superseded(new_state)}
          other -> other
        end

      _ ->
        :unavailable
    end
  end

  @spec select_entry(entry(), MingaEditor.State.t(), boolean()) :: selection()
  defp select_entry(%Entry{source: :builtin} = entry, state, active?) do
    replacement = replacement(table_for(state), entry.id)
    current = active_in_editor(state)

    provider_focused? =
      replacement != nil and match?(%Entry{focused?: true}, current) and
        current.id == replacement.id

    action =
      if (active? and (entry.id != "sessions" or entry.focused?)) or provider_focused?,
        do: "toggle",
        else: "activate"

    invoke(entry, state, action, %{kind: entry.semantic_kind})
  end

  defp select_entry(%Entry{} = entry, state, active?) do
    action = if active?, do: "toggle", else: "activate"
    table = table_for(state)
    slot = slot_for(table, entry)
    context = %{kind: entry.semantic_kind}

    case replacement(table, slot) do
      %Entry{id: id} when id != entry.id ->
        action = if match?(%Entry{id: ^id}, active_in_editor(state)), do: "toggle", else: action

        {:ok,
         Dispatch.route(
           state,
           slot,
           action,
           context,
           &invoke_picker_selection(entry, &1, action, context),
           &Function.identity/1
         )}

      _default ->
        dispatch_entry_action(entry, state, action, context, &invoke_picker_selection/4)
    end
  end

  @spec dispatch_entry_action(entry(), MingaEditor.State.t(), String.t(), map()) :: selection()
  @spec dispatch_entry_action(entry(), MingaEditor.State.t(), String.t(), map(), entry_action()) ::
          selection()
  defp dispatch_entry_action(entry, state, action, context, execute \\ &invoke_or_keep/4)

  defp dispatch_entry_action(%Entry{source: :builtin} = entry, state, action, context, _execute),
    do: invoke(entry, state, action, context)

  defp dispatch_entry_action(%Entry{action_handler: nil}, _state, _action, _context, _execute),
    do: :no_action_handler

  defp dispatch_entry_action(%Entry{} = entry, state, action, context, execute) do
    slot = slot_for(table_for(state), entry)

    next =
      Dispatch.run(state, slot, action, Map.put(context, :sidebar_id, entry.id), fn editor ->
        execute.(entry, editor, action, context)
      end)

    {:ok, next}
  end

  @spec invoke_or_keep(entry(), MingaEditor.State.t(), String.t(), map()) :: MingaEditor.State.t()
  defp invoke_or_keep(entry, state, action, context) do
    case invoke(entry, state, action, context) do
      {:ok, updated} -> updated
      _unhandled -> state
    end
  end

  @spec invoke_picker_selection(entry(), MingaEditor.State.t(), String.t(), map()) ::
          MingaEditor.State.t()
  defp invoke_picker_selection(entry, state, action, context) do
    case invoke(entry, state, action, context) do
      {:ok, updated} ->
        updated

      :unavailable ->
        NoticeWorkflow.publish(state, "Sidebar #{entry.display_name} is no longer available")

      :no_action_handler ->
        report_missing_handler(state, entry.id, action)
    end
  end

  @doc "Invokes a registered handler inside its source scope."
  @spec invoke(entry(), MingaEditor.State.t(), String.t(), map()) :: selection()
  def invoke(%Entry{action_handler: nil}, _state, _action, _context), do: :no_action_handler

  def invoke(%Entry{source: :builtin} = entry, state, action, context) do
    invoke_core(entry, state, action, context, nil)
  end

  def invoke(%Entry{id: id, source: source, offer: offer}, state, action, context) do
    with {:ok, host} <- Publication.host(table_for(state)),
         %{value: %{source: ^source, offer: ^offer}} = slot <- Publication.sidebar(host, id) do
      invoke_bound(slot, state, action, context)
    else
      _stale -> :unavailable
    end
  end

  @doc "Invokes the handler bound to a specific publication slot and revision."
  @spec invoke_bound(
          Publication.slot() | {:closed, Publication.slot()},
          State.t(),
          String.t(),
          map()
        ) ::
          selection()
  def invoke_bound({:closed, slot} = closed, state, action, context),
    do: invoke_slot(slot, state, action, context, closed)

  def invoke_bound(slot, state, action, context),
    do: invoke_slot(slot, state, action, context, slot)

  @spec invoke_slot(
          Publication.slot(),
          State.t(),
          String.t(),
          map(),
          Publication.slot() | {:closed, Publication.slot()}
        ) ::
          selection()
  defp invoke_slot(%{value: %{action_handler: nil}}, _state, _action, _context, _binding_source),
    do: :no_action_handler

  defp invoke_slot(
         %{origin: %{activation: :core} = origin, value: entry},
         state,
         action,
         context,
         _binding_source
       ),
       do: invoke_core(entry, state, action, context, origin)

  defp invoke_slot(
         %{origin: origin, value: entry},
         state,
         action,
         context,
         binding_source
       ) do
    {module, function, extra} = mfa(entry.action_handler)
    context = Map.put(context, :sidebar_id, entry.id)
    binding = Publication.sidebar_callback_binding(binding_source)

    InvocationContext.with_panel({origin, binding}, {:action, nil}, fn ->
      result =
        with_editor_selection(state, fn ->
          CallbackInvoker.invoke_in_activation(
            origin.source,
            origin.activation,
            module,
            function,
            [state, action, context | extra],
            :sidebar_action,
            origin.admission
          )
        end)

      finish_bound_action(result, origin.source, module, function, state)
    end)
  end

  @spec finish_bound_action(
          {:ok, term()} | {:error, term()},
          source(),
          module(),
          atom(),
          State.t()
        ) ::
          selection()
  defp finish_bound_action(result, source, module, function, state) do
    case result do
      {:ok, %State{} = updated} ->
        {:ok, updated}

      {:ok, {:schedule, %State{} = updated, proposal} = returned} ->
        case AsyncJob.cast(proposal) do
          {:ok, job} -> {:ok, AsyncJob.submit(updated, source, job)}
          :error -> invalid_return(source, module, function, state, returned)
        end

      {:ok, :unhandled} ->
        :unavailable

      {:ok, other} ->
        invalid_return(source, module, function, state, other)

      {:error, {:source_unavailable, _, _, _, _}} ->
        :unavailable

      {:error, _failure} ->
        {:ok, state}
    end
  end

  @spec invoke_core(entry(), State.t(), String.t(), map(), Publication.origin() | nil) ::
          selection()
  defp invoke_core(entry, state, action, context, origin) do
    args = [state, action, Map.put(context, :sidebar_id, entry.id)]

    result =
      with_editor_selection(state, fn ->
        InvocationContext.with_publication(entry.source, origin, fn ->
          apply_core_handler(entry.action_handler, args)
        end)
      end)

    case result do
      %State{} = next ->
        {:ok, next}

      :unhandled ->
        :unavailable

      {:schedule, %State{} = next, proposal} ->
        {:ok, AsyncJob.submit(next, entry.source, proposal)}
    end
  end

  @spec apply_core_handler(action_handler(), [term()]) :: term()
  defp apply_core_handler(fun, args) when is_function(fun, 3), do: apply(fun, args)

  defp apply_core_handler(handler, args) do
    {module, function, extra} = mfa(handler)
    apply(module, function, args ++ extra)
  end

  @spec mfa(tuple()) :: {module(), atom(), list()}
  defp mfa({module, function}), do: {module, function, []}
  defp mfa({module, function, args}), do: {module, function, args}

  @spec invalid_return(source(), module(), atom(), State.t(), term()) :: selection()
  defp invalid_return(source, module, function, state, returned) do
    _failure = CallbackInvoker.invalid_return(source, module, function, returned)
    {:ok, state}
  end

  @spec report_missing_handler(State.t(), String.t(), String.t()) :: State.t()
  defp report_missing_handler(state, id, action) do
    Minga.Log.warning(
      :editor,
      "Ignored sidebar action #{inspect(action)} for #{inspect(id)}: no action handler"
    )

    NoticeWorkflow.publish(state, "Sidebar #{id} has no action handler")
  end

  @spec update(table(), source(), String.t(), (entry() -> entry())) :: Publication.result()
  defp update(table, source, id, transform),
    do: change_entry(table, source, id, &{:ok, transform.(&1)})

  @spec change_entry(
          table(),
          source(),
          String.t(),
          (entry() -> {:ok, entry()} | {:error, term()})
        ) :: Publication.result()
  defp change_entry(@default, :config, id, change) do
    stage_config(
      fn declared ->
        with {:ok, entries} <- change_draft_entry(declared.entries, id, change),
             do: {:ok, %{declared | entries: entries}}
      end,
      fn -> change_at_host(@default, :config, id, change) end
    )
  end

  defp change_entry(table, source, id, change), do: change_at_host(table, source, id, change)

  @spec change_at_host(
          table(),
          source(),
          String.t(),
          (entry() -> {:ok, entry()} | {:error, term()})
        ) :: Publication.result()
  defp change_at_host(table, source, id, change) do
    with_live_origin(table, source, [], fn origin ->
      stage_owned_change(
        origin,
        id,
        &change_draft_entry(&1, id, change),
        fn -> Publication.update(origin, :sidebar, id, change) end
      )
    end)
  end

  @spec stage_owned_change(
          Publication.origin(),
          String.t(),
          (map() -> {:ok, map()} | {:error, term()}),
          (-> Publication.result())
        ) :: Publication.result()
  defp stage_owned_change(origin, id, change, publish) do
    InvocationContext.stage_sidebar(
      origin,
      fn entries ->
        with :ok <- Publication.check_sidebar_setup_owner(origin, id), do: change.(entries)
      end,
      publish
    )
  end

  @spec change_draft_entry(map(), String.t(), (entry() -> {:ok, entry()} | {:error, term()})) ::
          {:ok, map()} | {:error, term()}
  defp change_draft_entry(entries, id, change) do
    with {:ok, entry} <- Map.fetch(entries, id),
         {:ok, changed} <- change.(entry) do
      {:ok, Map.put(entries, id, changed)}
    else
      :error -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @spec with_live_origin(table(), source(), [module()], (Publication.origin() ->
                                                           Publication.result())) ::
          Publication.result()
  defp with_live_origin(@default, {:extension, _} = source, handlers, work) do
    case InvocationContext.editorless_setup_modules(source) do
      {:ok, modules} ->
        case Enum.find(handlers, &(&1 not in modules)) do
          nil -> :ok
          module -> {:error, {:action_handler_not_owned, module}}
        end

      :none ->
        with {:ok, origin} <- origin(@default, source), do: work.(origin)
    end
  end

  defp with_live_origin(table, source, _handlers, work) do
    with {:ok, origin} <- origin(table, source), do: work.(origin)
  end

  @spec handler_modules(entry()) :: [module()]
  defp handler_modules(entry) do
    action = if is_tuple(entry.action_handler), do: elem(entry.action_handler, 0)
    Enum.reject([action, entry.input_handler], &is_nil/1)
  end

  @spec origin(table(), source()) :: {:ok, Publication.origin()} | {:error, term()}
  defp origin(table, {:extension, _name} = source) do
    with {:ok, origin} <- Publication.current_origin(source) do
      if table == @default or table == origin.host,
        do: {:ok, origin},
        else: {:error, :publication_context_unavailable}
    end
  end

  defp origin(_table, :builtin), do: {:error, :requires_editor}

  defp origin(table, source) do
    with :ok <- trusted_config(), do: config_origin(table, source)
  end

  @spec config_origin(table(), source()) :: {:ok, Publication.origin()} | {:error, term()}
  defp config_origin(table, source) do
    case InvocationContext.current_publication() do
      %{source: ^source} = origin when table in [@default, origin.host] ->
        {:ok, origin}

      _core ->
        with {:ok, host} <- Publication.host(table), do: Publication.origin(host, source)
    end
  end

  @spec stage_config(
          (Loader.sidebar_declarations() ->
             {:ok, Loader.sidebar_declarations()} | {:error, term()}),
          (-> Publication.result())
        ) :: Publication.result()
  defp stage_config(change, publish) do
    with :ok <- trusted_config() do
      case Loader.stage_sidebar(change) do
        :not_collecting -> publish.()
        result -> result
      end
    end
  end

  @spec trusted_config() :: :ok | {:error, :requires_config}
  defp trusted_config do
    case InvocationContext.current_source() do
      {:ok, {:extension, _name}} -> {:error, :requires_config}
      _other -> :ok
    end
  end

  @spec valid_replacement?(term(), term()) :: boolean()
  defp valid_replacement?(slot, id) do
    PublicationValidation.id?(slot) and
      (is_nil(id) or (PublicationValidation.id?(id) and id != slot and id not in @reserved))
  end

  @spec validate_keyboard_declaration(entry(), boolean()) :: :ok | {:error, String.t()}
  defp validate_keyboard_declaration(%Entry{action_handler: nil}, _pointer_only?), do: :ok
  defp validate_keyboard_declaration(%Entry{}, true), do: :ok

  defp validate_keyboard_declaration(%Entry{source: source, id: id}, false),
    do: InvocationContext.require_sidebar_shortcuts(source, id)

  @spec build_entry(source(), term()) :: {:ok, entry(), boolean()} | {:error, term()}
  defp build_entry(source, attrs) do
    with {:ok, attrs} <- Snapshot.attributes(attrs, :sidebar),
         {:ok, id} <- required(attrs, :id, &PublicationValidation.id?/1),
         :ok <- reserved_id(source, id),
         {:ok, name} <- required(attrs, :display_name, &Snapshot.title?/1),
         :ok <-
           Snapshot.fields(attrs,
             description: &PublicationValidation.text?/1,
             placement: &(&1 in [:left, :right]),
             preferred_width: &(is_integer(&1) and &1 in 1..65_535),
             priority: &is_integer/1,
             semantic_kind: &(is_nil(&1) or PublicationValidation.id?(&1)),
             icon: &PublicationValidation.text?(&1, 255),
             visible?: &is_boolean/1,
             focused?: &is_boolean/1,
             notify_on_close?: &is_boolean/1,
             pointer_only?: &is_boolean/1,
             badge_count: &valid_count?/1,
             input_handler: &is_atom/1
           ),
         :ok <- validate_action_handler(source, Map.get(attrs, :action_handler)),
         {:ok, snapshot} <- Snapshot.cast(Map.get(attrs, :snapshot, %{})) do
      entry =
        struct(
          %Entry{source: source, id: id, display_name: name, semantic_kind: "generic"},
          Map.drop(attrs, [
            :source,
            :offer,
            :revision,
            :focus_request,
            :selection,
            :row_revision,
            :snapshot,
            :pointer_only?
          ])
        )

      entry = %{entry | semantic_kind: entry.semantic_kind || id, focused?: false}
      entry = entry |> Entry.publish_snapshot(snapshot) |> Entry.refresh_offer()

      entry =
        if entry.visible? and Map.get(attrs, :focused?, false),
          do: Entry.request_focus(entry, true),
          else: entry

      {:ok, entry, Map.get(attrs, :pointer_only?, false)}
    end
  end

  @spec required(map(), atom(), (term() -> boolean())) :: {:ok, term()} | {:error, term()}
  defp required(attrs, key, validate) do
    value = Map.get(attrs, key)
    if validate.(value), do: {:ok, value}, else: {:error, {:invalid, key}}
  end

  @spec reserved_id(source(), String.t()) :: :ok | {:error, term()}
  defp reserved_id(source, id) when id in @reserved and source != :builtin,
    do: {:error, {:reserved_sidebar_id, id}}

  defp reserved_id(_source, _id), do: :ok

  @spec validate_action_handler(source(), term()) :: :ok | {:error, term()}
  defp validate_action_handler(_source, nil), do: :ok

  defp validate_action_handler({:extension, _}, fun) when is_function(fun),
    do: {:error, {:extension_action_handler_requires_mfa, fun}}

  defp validate_action_handler(_source, fun) when is_function(fun, 3), do: :ok

  defp validate_action_handler(_source, {module, function})
       when is_atom(module) and is_atom(function), do: :ok

  defp validate_action_handler(_source, {module, function, args})
       when is_atom(module) and is_atom(function) and is_list(args),
       do: PublicationValidation.data(args)

  defp validate_action_handler(_source, invalid), do: {:error, {:invalid_action_handler, invalid}}

  @spec valid_count?(term()) :: boolean()
  defp valid_count?(count), do: is_nil(count) or (is_integer(count) and count in 0..0xFFFFFFFF)
end
