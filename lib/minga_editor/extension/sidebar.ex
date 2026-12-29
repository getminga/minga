defmodule MingaEditor.Extension.Sidebar do
  @moduledoc """
  Source-owned registry for extension sidebar contributions.

  Extensions register sidebar metadata once, then publish snapshots whenever their content changes. The editor render and layout paths read the cached registry state directly instead of invoking extension callbacks per frame.
  """

  use GenServer

  alias Minga.Extension.CallbackInvoker
  alias Minga.Extension.ContributionCleanup
  alias Minga.Extension.InvocationContext
  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.Extension.Sidebar.Dispatch
  alias MingaEditor.Extension.Sidebar.Entry
  alias MingaEditor.Extension.Sidebar.Snapshot
  alias MingaEditor.Shell.Traditional.{NoticeWorkflow, SessionsSidebarWorkflow}
  alias MingaEditor.State.FileTree, as: FileTreeState

  @table __MODULE__
  @reserved_builtin_ids MapSet.new(["file_tree", "observatory", "sessions"])
  @default_notify MingaEditor

  @typedoc "Registry table name."
  @type table :: atom()

  @typep state :: %{table: table(), notify: atom() | pid()}

  @typedoc "Contribution source that owns a sidebar."
  @type source :: ContributionCleanup.contribution_source()

  @typedoc "Sidebar placement."
  @type placement :: Entry.placement()

  @typedoc "Action handler invoked through the editor action pipeline."
  @type action_handler :: Entry.action_handler()
  @typep entry_action :: (entry(), MingaEditor.State.t(), String.t(), map() ->
                            MingaEditor.State.t())

  @typedoc "Registered sidebar entry."
  @type entry :: Entry.t()

  @typedoc "Outcome of selecting a registered sidebar."
  @type selection :: {:ok, MingaEditor.State.t()} | :unavailable | :no_action_handler

  @typedoc "Public visibility, focus, and badge state for an owned sidebar."
  @type state_info :: %{
          visible?: boolean(),
          focused?: boolean(),
          badge_count: non_neg_integer() | nil
        }

  @typedoc "Registration attributes."
  @type register_attrs :: %{
          required(:id) => String.t(),
          required(:display_name) => String.t(),
          optional(:description) => String.t(),
          optional(:placement) => placement(),
          optional(:priority) => integer(),
          optional(:preferred_width) => pos_integer(),
          optional(:visible?) => boolean(),
          optional(:focused?) => boolean(),
          optional(:semantic_kind) => String.t(),
          optional(:icon) => String.t(),
          optional(:input_handler) => module() | nil,
          optional(:action_handler) => action_handler(),
          optional(:notify_on_close?) => boolean(),
          optional(:badge_count) => non_neg_integer() | nil,
          optional(:snapshot) => Snapshot.t()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    id = Keyword.get(opts, :name, __MODULE__)
    %{id: id, start: {__MODULE__, :start_link, [opts]}, type: :worker}
  end

  @doc "Returns the default production sidebar registry table."
  @spec default_table() :: table()
  def default_table, do: @table

  @doc "Returns the sidebar registry table for a state-like value."
  @spec table_for(
          MingaEditor.Frontend.Emit.Context.t()
          | MingaEditor.RenderPipeline.Input.t()
          | MingaEditor.State.t()
        ) :: table()
  def table_for(%MingaEditor.Frontend.Emit.Context{intent: %{frame: %{sidebar_registry: table}}})
      when is_atom(table), do: table

  def table_for(%MingaEditor.RenderPipeline.Input{intent: %{frame: %{sidebar_registry: table}}})
      when is_atom(table), do: table

  def table_for(%MingaEditor.State{extension_surfaces: %{sidebar_registry: table}})
      when is_atom(table), do: table

  @doc "Registers or replaces a sidebar owned by `source`."
  @spec register(source(), register_attrs() | keyword()) :: :ok | {:error, term()}
  @spec register(table(), source(), register_attrs() | keyword()) :: :ok | {:error, term()}
  def register(source, attrs), do: register(@table, source, attrs)

  def register(table, source, attrs) when is_list(attrs) or is_map(attrs) do
    call_table(table, {:register, source, attrs})
  end

  @doc "Unregisters a sidebar when it is owned by the caller's source."
  @spec unregister(source(), String.t()) :: :ok | {:error, term()}
  @spec unregister(table(), source(), String.t()) :: :ok | {:error, term()}
  def unregister(source, id), do: unregister(@table, source, id)

  def unregister(table, source, id) when is_binary(id) do
    call_table(table, {:unregister, source, id})
  end

  @doc "Removes every sidebar owned by a source."
  @spec unregister_source(source()) :: :ok
  @spec unregister_source(table(), source()) :: :ok
  def unregister_source(source), do: unregister_source(@table, source)

  def unregister_source(table, source) do
    case call_table(table, {:unregister_source, source}) do
      :ok -> :ok
      {:error, :table_not_started} -> :ok
    end
  end

  @doc "Publishes a cached snapshot for a sidebar."
  @spec publish_snapshot(source(), String.t(), Snapshot.t() | keyword() | map()) ::
          :ok | {:error, term()}
  @spec publish_snapshot(table(), source(), String.t(), Snapshot.t() | keyword() | map()) ::
          :ok | {:error, term()}
  def publish_snapshot(source, id, snapshot), do: publish_snapshot(@table, source, id, snapshot)

  def publish_snapshot(table, source, id, snapshot) do
    call_table(table, {:publish_snapshot, source, id, snapshot})
  end

  @doc "Updates sidebar visibility."
  @spec set_visible(source(), String.t(), boolean()) :: :ok | {:error, term()}
  @spec set_visible(table(), source(), String.t(), boolean()) :: :ok | {:error, term()}
  def set_visible(source, id, visible?), do: set_visible(@table, source, id, visible?)

  def set_visible(table, source, id, visible?) when is_boolean(visible?) do
    call_table(table, {:set_visible, source, id, visible?})
  end

  @doc "Updates sidebar focus state."
  @spec set_focused(source(), String.t(), boolean()) :: :ok | {:error, term()}
  @spec set_focused(table(), source(), String.t(), boolean()) :: :ok | {:error, term()}
  def set_focused(source, id, focused?), do: set_focused(@table, source, id, focused?)

  def set_focused(table, source, id, focused?) when is_boolean(focused?) do
    call_table(table, {:set_focused, source, id, focused?})
  end

  @doc "Returns visibility, focus, and badge state for a sidebar owned by `source`."
  @spec state(source(), String.t()) :: {:ok, state_info()} | :error
  @spec state(table(), source(), String.t()) :: {:ok, state_info()} | :error
  def state(source, id), do: state(@table, source, id)

  def state(table, source, id) when is_binary(id) do
    case lookup(table, id) do
      %Entry{source: ^source, visible?: visible?, focused?: focused?, badge_count: badge_count} ->
        {:ok, %{visible?: visible?, focused?: focused?, badge_count: badge_count}}

      _ ->
        :error
    end
  end

  @doc """
  Makes an owned left-rail sidebar visible and focused while clearing focus on other left-rail entries.

  Updates the sidebar registry only; it does not clear `state.workspace.file_tree.focused?` or `keymap_scope`, so callers holding `EditorState` should update those if needed.
  """
  @spec focus(source(), String.t()) :: :ok | {:error, term()}
  @spec focus(table(), source(), String.t()) :: :ok | {:error, term()}
  def focus(source, id), do: focus(@table, source, id)

  def focus(table, source, id) when is_binary(id) do
    call_table(table, {:focus, source, id})
  end

  @doc "Updates the badge count for an owned sidebar without rotating its offer."
  @spec set_badge_count(source(), String.t(), non_neg_integer() | nil) :: :ok | {:error, term()}
  @spec set_badge_count(table(), source(), String.t(), non_neg_integer() | nil) ::
          :ok | {:error, term()}
  def set_badge_count(source, id, badge_count),
    do: set_badge_count(@table, source, id, badge_count)

  def set_badge_count(table, source, id, badge_count)
      when is_binary(id) and
             (is_nil(badge_count) or (is_integer(badge_count) and badge_count >= 0)) do
    call_table(table, {:set_badge_count, source, id, badge_count})
  end

  @doc "Makes one visible left sidebar focused and clears focus from the rest."
  @spec focus_left(String.t() | nil) :: :ok | {:error, term()}
  @spec focus_left(table(), String.t() | nil) :: :ok | {:error, term()}
  def focus_left(id), do: focus_left(@table, id)

  def focus_left(table, id) when is_binary(id) or is_nil(id) do
    call_table(table, {:focus_left, id})
  end

  @doc "Returns a sidebar by id."
  @spec get(String.t()) :: entry() | nil
  @spec get(table(), String.t()) :: entry() | nil
  def get(id), do: get(@table, id)
  def get(table, id), do: lookup(table, id)

  @doc """
  Selects a provider ID from trusted config for the Sessions slot or a registered extension sidebar.
  The default remains available until the provider registers an action handler. Pass nil to restore
  the default. A replacement keeps its own registry ID and action offers.
  """
  @spec replace(String.t(), String.t() | nil) :: :ok | {:error, term()}
  @spec replace(table(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  def replace(table \\ @table, slot, id)
      when is_binary(slot) and (is_binary(id) or is_nil(id)),
      do: replace_from_config(table, slot, id)

  @spec replace_from_config(table(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  defp replace_from_config(table, slot, id) do
    case InvocationContext.current_source() do
      {:ok, {:extension, _name}} -> {:error, :requires_config}
      _config -> call_table(table, {:replace, slot, id})
    end
  end

  @doc "Returns the registered provider currently selected for a sidebar slot."
  @spec replacement(table(), String.t()) :: entry() | nil
  def replacement(table, slot) do
    if table_ready?(table), do: lookup_replacement(table, slot), else: nil
  end

  @spec lookup_replacement(table(), String.t()) :: entry() | nil
  defp lookup_replacement(table, slot) do
    with [{{:replacement, ^slot}, id}] <- :ets.lookup(table, {:replacement, slot}),
         %Entry{source: source, action_handler: handler} = entry
         when source != :builtin and (is_tuple(handler) or is_function(handler)) <- get(table, id) do
      entry
    else
      _unavailable -> nil
    end
  end

  @doc "Returns the logical slot for a registered sidebar, or its ID if it replaces no slot."
  @spec slot_for(table(), entry()) :: String.t()
  def slot_for(table, %Entry{id: id}) do
    case :ets.match_object(table, {{:replacement, :_}, id}) do
      [{{:replacement, slot}, _owner}] -> slot
      _none -> id
    end
  end

  @doc "Finds the visible extension sidebar matching `offer` (excluding built-in reserved sidebars)."
  @spec find_by_offer(table(), pos_integer()) :: entry() | nil
  def find_by_offer(table, offer) when is_integer(offer) and offer > 0 do
    case active_left(table) do
      %Entry{offer: ^offer, id: id} = entry
      when id not in ["file_tree", "observatory"] ->
        entry

      _ ->
        nil
    end
  end

  @doc "Closes the active sidebar identified by the renderer offer through action advice."
  @spec close_presented(MingaEditor.State.t(), pos_integer()) :: MingaEditor.State.t()
  def close_presented(state, offer) do
    table = table_for(state)

    case find_by_offer(table, offer) do
      %Entry{id: id} = entry ->
        Dispatch.run(
          state,
          slot_for(table, entry),
          "close",
          %{sidebar_id: id, row_id: 0},
          &close_entry_by_offer(&1, table, entry, offer)
        )

      nil ->
        state
    end
  end

  @spec close_entry_by_offer(MingaEditor.State.t(), table(), entry(), pos_integer()) ::
          MingaEditor.State.t()
  defp close_entry_by_offer(editor, table, entry, offer) do
    case close_by_offer(table, offer) do
      :ok when entry.notify_on_close? -> invoke_or_keep(entry, editor, "close", %{row_id: 0})
      _closed_or_stale -> editor
    end
  end

  @doc "Closes the active extension sidebar only if its current offer matches `offer`."
  @spec close_by_offer(pos_integer()) :: :ok | :stale
  @spec close_by_offer(table(), pos_integer()) :: :ok | :stale
  def close_by_offer(offer), do: close_by_offer(@table, offer)

  def close_by_offer(table, offer) when is_integer(offer) and offer > 0 do
    case call_table(table, {:close_by_offer, offer}) do
      :ok -> :ok
      _ -> :stale
    end
  end

  @doc "Returns all registered sidebars ordered by priority and id."
  @spec all() :: [entry()]
  @spec all(table()) :: [entry()]
  def all, do: all(@table)

  def all(table) do
    if table_ready?(table) do
      table
      |> :ets.tab2list()
      |> Enum.flat_map(fn
        {_id, %Entry{} = entry} -> [entry]
        _selection -> []
      end)
      |> sort_entries()
    else
      []
    end
  end

  @doc "Returns visible registered sidebars ordered by priority and id."
  @spec visible() :: [entry()]
  @spec visible(table()) :: [entry()]
  def visible, do: visible(@table)
  def visible(table), do: all(table) |> Enum.filter(& &1.visible?)

  @doc "Returns the active visible left sidebar from a registry or its already-read entries."
  @spec active_left() :: entry() | nil
  @spec active_left(table() | [entry()]) :: entry() | nil
  def active_left, do: active_left(@table)

  def active_left(table) when is_atom(table), do: table |> all() |> active_left()

  def active_left(entries) when is_list(entries) do
    Enum.reduce(entries, nil, &prefer_active_sidebar/2)
  end

  @spec prefer_active_sidebar(entry(), entry() | nil) :: entry() | nil
  defp prefer_active_sidebar(%Entry{visible?: true, placement: :left} = entry, nil), do: entry

  defp prefer_active_sidebar(%Entry{visible?: true, placement: :left} = entry, active) do
    if {not entry.focused?, entry.priority, entry.id} <
         {not active.focused?, active.priority, active.id},
       do: entry,
       else: active
  end

  defp prefer_active_sidebar(%Entry{}, active), do: active

  @doc "Dispatches a semantic action through the registered action handler."
  @spec dispatch_action(table(), MingaEditor.State.t(), String.t(), String.t(), map()) ::
          MingaEditor.State.t()
  def dispatch_action(table, state, sidebar_id, action, context) do
    case get(table, sidebar_id) do
      %Entry{} = entry -> dispatch_action_for_entry(state, entry, action, context)
      nil -> state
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
    table = table_for(state)

    case dispatch_entry_action(entry, state, action, context) do
      {:ok, new_state} -> clear_file_tree_focus_if_superseded(new_state, table)
      :unavailable -> state
      :no_action_handler -> report_missing_handler(state, entry.id, action)
    end
  end

  @doc "Activates the selected sidebar, or closes it if already active, only for the selected source."
  @spec select(MingaEditor.State.t(), source(), String.t()) :: selection()
  def select(state, source, id) do
    table = table_for(state)

    case get(table, id) do
      %Entry{source: ^source} = entry ->
        active? = match?(%Entry{id: ^id, source: ^source}, active_left(table))

        case select_entry(entry, state, active?) do
          {:ok, new_state} -> {:ok, clear_file_tree_focus_if_superseded(new_state, table)}
          other -> other
        end

      _ ->
        :unavailable
    end
  end

  @spec select_entry(entry(), MingaEditor.State.t(), boolean()) :: selection()
  defp select_entry(%Entry{source: :builtin} = entry, state, active?) do
    replacement = replacement(table_for(state), entry.id)

    action =
      if active? or match?(%Entry{focused?: true}, replacement), do: "toggle", else: "activate"

    invoke(entry, state, action, %{kind: entry.semantic_kind})
  end

  defp select_entry(%Entry{} = entry, state, active?) do
    action = if active?, do: "toggle", else: "activate"
    table = table_for(state)
    slot = slot_for(table, entry)
    context = %{kind: entry.semantic_kind}

    case replacement(table, slot) do
      %Entry{id: id} when id != entry.id ->
        action = if match?(%Entry{id: ^id}, active_left(table)), do: "toggle", else: action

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
        if action_offer_current?(entry, editor, context) do
          execute.(entry, editor, action, context)
        else
          editor
        end
      end)

    {:ok, next}
  end

  @spec action_offer_current?(entry(), MingaEditor.State.t(), map()) :: boolean()
  defp action_offer_current?(%Entry{id: id}, editor, %{offer: offer}) do
    match?(%Entry{id: ^id}, find_by_offer(table_for(editor), offer))
  end

  defp action_offer_current?(_entry, _editor, _context), do: true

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

  def invoke(%Entry{} = entry, state, action, context) do
    run_action_handler(
      entry.action_handler,
      entry.source,
      state,
      action,
      Map.put(context, :sidebar_id, entry.id)
    )
  end

  @impl true
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    table = Keyword.get(opts, :name, @table)
    notify = Keyword.get(opts, :notify, if(table == @table, do: @default_notify, else: false))
    create_owned_table(table)

    if table == @table do
      ContributionCleanup.register(:editor_sidebars, fn source ->
        unregister_source(table, source)
      end)
    end

    {:ok, %{table: table, notify: notify}}
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), state()) :: {:reply, term(), state()}
  def handle_call({:replace, slot, id}, _from, state),
    do: {:reply, put_replacement(state, slot, id), state}

  def handle_call({:register, source, attrs}, _from, state) do
    {:reply, do_register(state, source, attrs), state}
  end

  def handle_call({:unregister, source, id}, _from, state) do
    {:reply, do_unregister(state, source, id), state}
  end

  def handle_call({:unregister_source, source}, _from, state) do
    {:reply, do_unregister_source(state, source), state}
  end

  def handle_call({:publish_snapshot, source, id, snapshot}, _from, state) do
    result =
      update_owned(state, source, id, fn entry ->
        Entry.publish_snapshot(entry, normalize_snapshot(snapshot))
      end)

    {:reply, result, state}
  end

  def handle_call({:set_visible, source, id, visible?}, _from, state) do
    {:reply, update_owned(state, source, id, &Entry.set_visible(&1, visible?)), state}
  end

  def handle_call({:set_focused, source, id, focused?}, _from, state) do
    {:reply, update_owned(state, source, id, &Entry.set_focused(&1, focused?)), state}
  end

  def handle_call({:focus, source, id}, _from, state) do
    {:reply, do_focus(state, source, id), state}
  end

  def handle_call({:set_badge_count, source, id, badge_count}, _from, state) do
    {:reply, update_owned(state, source, id, &Entry.set_badge_count(&1, badge_count)), state}
  end

  def handle_call({:focus_left, id}, _from, state) do
    focus_left_entries(state, id)
    {:reply, :ok, state}
  end

  def handle_call({:close_by_offer, offer}, _from, %{table: table} = state) do
    case active_left(table) do
      %Entry{offer: ^offer, id: id} = entry
      when id not in ["file_tree", "observatory"] ->
        closed = entry |> Entry.set_visible(false) |> Entry.set_focused(false)
        :ets.insert(table, {id, closed})
        maybe_rotate_activated_offer(table, id)
        notify_changed(state)
        {:reply, :ok, state}

      _ ->
        {:reply, :stale, state}
    end
  end

  @spec put_replacement(state(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  defp put_replacement(%{table: table} = state, slot, nil) do
    clear_replacements(state, :ets.lookup(table, {:replacement, slot}))
    :ok
  end

  defp put_replacement(%{table: table} = state, slot, id) do
    cond do
      not replaceable_slot?(table, slot) ->
        {:error, :unsupported_sidebar_slot}

      not valid_provider?(table, slot, id) ->
        {:error, :sidebar_unavailable}

      :ets.match_object(table, {{:replacement, :_}, id}) in [[], [{{:replacement, slot}, id}]] ->
        set_replacement(state, slot, id)

      true ->
        {:error, :sidebar_already_replaces_a_slot}
    end
  end

  @spec replaceable_slot?(table(), String.t()) :: boolean()
  defp replaceable_slot?(_table, "sessions"), do: true

  defp replaceable_slot?(table, slot) do
    match?(%Entry{source: source} when source != :builtin, get(table, slot))
  end

  @spec valid_provider?(table(), String.t(), String.t()) :: boolean()
  defp valid_provider?(table, slot, id) do
    id != "" and id != slot and String.valid?(id) and
      not MapSet.member?(@reserved_builtin_ids, id) and
      not match?(%Entry{action_handler: nil}, get(table, id))
  end

  @spec set_replacement(state(), String.t(), String.t()) :: :ok
  defp set_replacement(%{table: table} = state, slot, id) do
    case :ets.lookup(table, {:replacement, slot}) do
      [{{:replacement, ^slot}, ^id}] ->
        :ok

      previous ->
        clear_replacements(state, previous)
        :ets.insert(table, {{:replacement, slot}, id})
        notify_changed(state)
    end
  end

  @spec clear_replacements(state(), list()) :: :ok
  defp clear_replacements(state, selections) do
    Enum.each(selections, fn {{:replacement, _slot} = key, id} ->
      :ets.delete(state.table, key)
      hide_replacement(state, id)
    end)
  end

  @spec hide_replacement(state(), String.t()) :: :ok
  defp hide_replacement(state, id) do
    case get(state.table, id) do
      %Entry{source: source} when source != :builtin ->
        update_owned(state, source, id, fn entry ->
          entry |> Entry.set_visible(false) |> Entry.set_focused(false)
        end)

      _unregistered ->
        :ok
    end
  end

  @spec do_register(state(), source(), register_attrs() | keyword()) :: :ok | {:error, term()}
  defp do_register(%{table: table} = state, source, attrs) do
    with {:ok, entry} <- build_entry(source, attrs),
         :ok <- reject_reserved_entry(entry),
         :ok <- reject_foreign_duplicate(table, source, entry.id) do
      put_entry(state, entry)
    end
  end

  @spec put_entry(state(), entry()) :: :ok
  defp put_entry(%{table: table} = state, %Entry{id: id} = entry) do
    prev_active_id = active_left_id(table)
    :ets.insert(table, {id, entry})
    if entry.focused?, do: clear_other_left_focus(table, id)
    maybe_rotate_activated_offer(table, prev_active_id)
    notify_changed(state)
  end

  @spec do_unregister(state(), source(), String.t()) :: :ok | {:error, term()}
  defp do_unregister(%{table: table} = state, source, id) do
    case lookup(table, id) do
      nil ->
        :ok

      %{source: ^source} ->
        prev_active_id = active_left_id(table)
        :ets.delete(table, id)
        maybe_rotate_activated_offer(table, prev_active_id)
        notify_changed(state)
        :ok

      %{source: other} ->
        {:error, {:owned_by, other}}
    end
  end

  @spec do_unregister_source(state(), source()) :: :ok
  defp do_unregister_source(%{table: table} = state, source) do
    if source == :config do
      clear_replacements(state, :ets.match_object(table, {{:replacement, :_}, :_}))
    end

    prev_active_id = active_left_id(table)

    if remove_source_entries(table, source) do
      maybe_rotate_activated_offer(table, prev_active_id)
      notify_changed(state)
    end

    :ok
  end

  @spec build_entry(source(), register_attrs() | keyword()) :: {:ok, entry()} | {:error, term()}
  defp build_entry(source, attrs) do
    attrs = Map.new(attrs)

    with {:ok, id} <- sidebar_id(attrs),
         {:ok, display_name} <- required_string(attrs, :display_name),
         {:ok, preferred_width} <- preferred_width(attrs),
         {:ok, placement} <- placement(attrs),
         {:ok, semantic_kind} <- semantic_kind(attrs, id),
         :ok <- validate_action_handler(source, Map.get(attrs, :action_handler)) do
      {:ok,
       %Entry{
         source: source,
         id: id,
         display_name: display_name,
         description: Map.get(attrs, :description, ""),
         placement: placement,
         priority: Map.get(attrs, :priority, 100),
         preferred_width: preferred_width,
         visible?: Map.get(attrs, :visible?, false),
         focused?: Map.get(attrs, :focused?, false),
         semantic_kind: semantic_kind,
         icon: Map.get(attrs, :icon, "sidebar.left"),
         input_handler: Map.get(attrs, :input_handler),
         action_handler: Map.get(attrs, :action_handler),
         notify_on_close?: Map.get(attrs, :notify_on_close?, false),
         badge_count: Map.get(attrs, :badge_count),
         offer: System.unique_integer([:monotonic, :positive]),
         snapshot: normalize_snapshot(Map.get(attrs, :snapshot, Snapshot.new()))
       }}
    end
  end

  # A sidebar id crosses to every frontend as an identity (the sidebar host's `active_id` and each sidebar's `id`, `docs/GUI_PROTOCOL.md` 0x9F), and a frontend refuses a frame whose id is not UTF-8, so an id that is not valid UTF-8 never enters the registry.
  @spec sidebar_id(map()) :: {:ok, String.t()} | {:error, term()}
  defp sidebar_id(attrs) do
    case required_string(attrs, :id) do
      {:ok, id} -> if String.valid?(id), do: {:ok, id}, else: {:error, {:invalid, :id}}
      error -> error
    end
  end

  @spec required_string(map(), atom()) :: {:ok, String.t()} | {:error, term()}
  defp required_string(attrs, key) do
    case Map.get(attrs, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, {:invalid, key}}
    end
  end

  @spec preferred_width(map()) :: {:ok, pos_integer()} | {:error, term()}
  defp preferred_width(attrs) do
    case Map.get(attrs, :preferred_width, 30) do
      value when is_integer(value) and value > 0 -> {:ok, value}
      _ -> {:error, {:invalid, :preferred_width}}
    end
  end

  @spec placement(map()) :: {:ok, placement()} | {:error, term()}
  defp placement(attrs) do
    case Map.get(attrs, :placement, :left) do
      :left -> {:ok, :left}
      other -> {:error, {:unsupported_placement, other}}
    end
  end

  @spec semantic_kind(map(), String.t()) :: {:ok, String.t()} | {:error, term()}
  defp semantic_kind(attrs, id) do
    case Map.get(attrs, :semantic_kind, "generic") do
      value when is_binary(value) and value != "" -> {:ok, value}
      nil -> {:ok, id}
      _ -> {:error, {:invalid, :semantic_kind}}
    end
  end

  @spec validate_action_handler(source(), term()) :: :ok | {:error, term()}
  defp validate_action_handler(_source, nil), do: :ok

  defp validate_action_handler({:extension, _name}, {module, function})
       when is_atom(module) and is_atom(function),
       do: :ok

  defp validate_action_handler({:extension, _name}, {module, function, extra})
       when is_atom(module) and is_atom(function) and is_list(extra),
       do: :ok

  defp validate_action_handler({:extension, _name}, handler),
    do: {:error, {:extension_action_handler_requires_mfa, handler}}

  defp validate_action_handler(_source, handler) when is_function(handler, 3), do: :ok

  defp validate_action_handler(_source, {module, function})
       when is_atom(module) and is_atom(function),
       do: :ok

  defp validate_action_handler(_source, {module, function, extra})
       when is_atom(module) and is_atom(function) and is_list(extra),
       do: :ok

  defp validate_action_handler(_source, handler), do: {:error, {:invalid_action_handler, handler}}

  @spec normalize_snapshot(Snapshot.t() | keyword() | map()) :: Snapshot.t()
  defp normalize_snapshot(%Snapshot{} = snapshot) do
    snapshot
    |> Map.from_struct()
    |> Snapshot.new()
  end

  defp normalize_snapshot(snapshot), do: Snapshot.new(snapshot)

  @spec do_focus(state(), source(), String.t()) :: :ok | {:error, term()}
  defp do_focus(%{table: table} = state, source, id) do
    case lookup(table, id) do
      nil ->
        {:error, :not_found}

      %Entry{source: ^source} = entry ->
        prev_active_id = active_left_id(table)
        updated = entry |> Entry.set_visible(true) |> Entry.set_focused(true)
        :ets.insert(table, {id, updated})
        clear_other_left_focus(table, id)
        maybe_rotate_activated_offer(table, prev_active_id)
        notify_changed(state)
        :ok

      %Entry{source: other} ->
        {:error, {:owned_by, other}}
    end
  end

  @spec clear_other_left_focus(table(), String.t()) :: :ok
  defp clear_other_left_focus(table, target_id) do
    table
    |> :ets.tab2list()
    |> Enum.each(fn
      {entry_id, %Entry{placement: :left, focused?: true} = entry} when entry_id != target_id ->
        :ets.insert(table, {entry_id, Entry.set_focused(entry, false)})

      _ ->
        :ok
    end)
  end

  @spec focus_left_entries(state(), String.t() | nil) :: :ok
  defp focus_left_entries(%{table: table} = state, id) do
    prev_active_id = active_left_id(table)

    table
    |> :ets.tab2list()
    |> Enum.each(fn
      {entry_id, %Entry{} = entry} ->
        focused? = entry.placement == :left and entry.visible? and entry_id == id
        :ets.insert(table, {entry_id, Entry.set_focused(entry, focused?)})

      _selection ->
        :ok
    end)

    maybe_rotate_activated_offer(table, prev_active_id)
    notify_changed(state)
  end

  @spec active_left_id(table()) :: String.t() | nil
  defp active_left_id(table) do
    case active_left(table) do
      %Entry{id: id} -> id
      nil -> nil
    end
  end

  @spec maybe_rotate_activated_offer(table(), String.t() | nil) :: :ok
  defp maybe_rotate_activated_offer(table, prev_active_id) do
    case active_left(table) do
      %Entry{id: id} = entry
      when id != prev_active_id and id != "file_tree" ->
        :ets.insert(table, {id, Entry.refresh_offer(entry)})
        :ok

      _ ->
        :ok
    end
  end

  @spec remove_source_entries(table(), source()) :: boolean()
  defp remove_source_entries(table, source) do
    table
    |> :ets.tab2list()
    |> Enum.reduce(false, fn {id, entry}, removed? ->
      remove_source_entry(table, source, id, entry, removed?)
    end)
  end

  @spec remove_source_entry(table(), source(), String.t(), Entry.t(), boolean()) :: boolean()
  defp remove_source_entry(table, source, id, %Entry{source: source}, _removed?) do
    :ets.delete(table, id)
    true
  end

  defp remove_source_entry(_table, _source, _id, _record, removed?), do: removed?

  @spec reject_reserved_entry(entry()) :: :ok | {:error, term()}
  defp reject_reserved_entry(%Entry{source: source, id: id}),
    do: reject_reserved_builtin_id(source, id)

  @spec reject_reserved_builtin_id(source(), String.t()) :: :ok | {:error, term()}
  defp reject_reserved_builtin_id(:builtin, _id), do: :ok

  defp reject_reserved_builtin_id(_source, id) do
    if MapSet.member?(@reserved_builtin_ids, id) do
      {:error, {:reserved_sidebar_id, id}}
    else
      :ok
    end
  end

  @spec reject_foreign_duplicate(table(), source(), String.t()) :: :ok | {:error, term()}
  defp reject_foreign_duplicate(table, source, id) do
    case lookup(table, id) do
      nil -> :ok
      %{source: ^source} -> :ok
      %{source: other} -> {:error, {:duplicate_sidebar_id, id, other}}
    end
  end

  @spec update_owned(state(), source(), String.t(), (entry() -> entry())) ::
          :ok | {:error, term()}
  defp update_owned(%{table: table} = state, source, id, fun) do
    case lookup(table, id) do
      nil ->
        {:error, :not_found}

      %{source: ^source} = entry ->
        prev_active_id = active_left_id(table)
        updated = fun.(entry)
        :ets.insert(table, {id, updated})

        if not entry.focused? and updated.focused?,
          do: clear_other_left_focus(table, id)

        maybe_rotate_activated_offer(table, prev_active_id)
        notify_changed(state)
        :ok

      %{source: other} ->
        {:error, {:owned_by, other}}
    end
  end

  @spec lookup(table(), String.t()) :: entry() | nil
  defp lookup(table, id) do
    if table_ready?(table) do
      case :ets.lookup(table, id) do
        [{^id, entry}] -> entry
        [] -> nil
      end
    end
  end

  @spec sort_entries([entry()]) :: [entry()]
  defp sort_entries(entries), do: Enum.sort_by(entries, &{&1.priority, &1.id})

  @spec notify_changed(state()) :: :ok
  defp notify_changed(%{table: table, notify: notify}) do
    case notify do
      false ->
        :ok

      MingaEditor ->
        if Process.whereis(MingaEditor), do: MingaEditor.render()
        :ok

      pid when is_pid(pid) ->
        send(pid, {:sidebar_changed, table})
        :ok

      name when is_atom(name) ->
        if Process.whereis(name), do: GenServer.cast(name, :render)
        :ok
    end
  end

  @spec report_missing_handler(MingaEditor.State.t(), String.t(), String.t()) ::
          MingaEditor.State.t()
  defp report_missing_handler(state, sidebar_id, action) do
    Minga.Log.warning(
      :editor,
      "Ignored sidebar action #{inspect(action)} for #{inspect(sidebar_id)}: no action handler"
    )

    NoticeWorkflow.publish(state, "Sidebar #{sidebar_id} has no action handler")
  end

  @spec run_action_handler(action_handler(), source(), MingaEditor.State.t(), String.t(), map()) ::
          {:ok, MingaEditor.State.t()} | :unavailable
  defp run_action_handler(fun, source, state, action, context) when is_function(fun, 3) do
    returned = InvocationContext.with_source(source, fn -> fun.(state, action, context) end)
    core_action_result(returned, source)
  end

  defp run_action_handler({module, function}, source, state, action, context) do
    invoke_action_mfa(source, module, function, [state, action, context], state)
  end

  defp run_action_handler({module, function, extra}, source, state, action, context) do
    invoke_action_mfa(source, module, function, [state, action, context | extra], state)
  end

  @spec invoke_action_mfa(source(), module(), atom(), [term()], MingaEditor.State.t()) ::
          {:ok, MingaEditor.State.t()} | :unavailable
  defp invoke_action_mfa({:extension, _name} = source, module, function, args, original_state) do
    case CallbackInvoker.invoke(source, module, function, args, :sidebar_action) do
      {:ok, %MingaEditor.State{} = updated_state} ->
        {:ok, updated_state}

      {:ok, {:schedule, %MingaEditor.State{} = updated_state, proposal} = returned} ->
        schedule_extension_action_job(
          source,
          module,
          function,
          original_state,
          updated_state,
          proposal,
          returned
        )

      {:ok, :unhandled} ->
        :unavailable

      {:ok, returned} ->
        _failure = CallbackInvoker.invalid_return(source, module, function, returned)
        {:ok, original_state}

      {:error, {:source_unavailable, _source, _module, _function, _reason}} ->
        :unavailable

      {:error, _failure} ->
        {:ok, original_state}
    end
  end

  defp invoke_action_mfa(source, module, function, args, _original_state) do
    result = InvocationContext.with_source(source, fn -> apply(module, function, args) end)
    core_action_result(result, source)
  end

  @spec core_action_result(term(), source()) :: {:ok, MingaEditor.State.t()} | :unavailable
  defp core_action_result(:unhandled, _source), do: :unavailable
  defp core_action_result(result, source), do: {:ok, validate_core_action_result(result, source)}

  @spec schedule_extension_action_job(
          source(),
          module(),
          atom(),
          MingaEditor.State.t(),
          MingaEditor.State.t(),
          term(),
          term()
        ) :: {:ok, MingaEditor.State.t()}
  defp schedule_extension_action_job(
         source,
         module,
         function,
         original_state,
         updated_state,
         proposal,
         returned
       ) do
    case AsyncJob.cast(proposal) do
      {:ok, job} ->
        {:ok, AsyncJob.submit(updated_state, source, job)}

      :error ->
        _failure = CallbackInvoker.invalid_return(source, module, function, returned)
        {:ok, original_state}
    end
  end

  @doc "Clears focus from the active extension sidebar while leaving it visible."
  @spec leave_extension_focus(MingaEditor.State.t()) :: MingaEditor.State.t()
  def leave_extension_focus(%MingaEditor.State{} = state) do
    table = table_for(state)

    case active_left(table) do
      %Entry{source: source, id: id, focused?: true} = entry
      when id not in ["file_tree", "observatory", "sessions"] ->
        Dispatch.run(state, slot_for(table, entry), "release", %{sidebar_id: id}, fn editor ->
          _ = set_focused(table, source, id, false)
          editor
        end)

      _ ->
        state
    end
  end

  @doc "Reconciles File Tree and Sessions when another left sidebar takes focus."
  @spec clear_file_tree_focus_if_superseded(MingaEditor.State.t()) :: MingaEditor.State.t()
  def clear_file_tree_focus_if_superseded(%MingaEditor.State{} = state) do
    if state.workspace.keymap_scope == :file_tree or file_tree_focused?(state.workspace.file_tree) or
         SessionsSidebarWorkflow.state(state).visible? do
      clear_file_tree_focus_if_superseded(state, table_for(state))
    else
      state
    end
  end

  @doc "Reconciles File Tree and Sessions with the focused sidebar in the registry."
  @spec clear_file_tree_focus_if_superseded(MingaEditor.State.t(), table()) ::
          MingaEditor.State.t()
  def clear_file_tree_focus_if_superseded(state, table) do
    case active_left(table) do
      %Entry{id: id, focused?: true} ->
        state
        |> maybe_clear_file_tree_focus(id)
        |> SessionsSidebarWorkflow.sidebar_focused(id)

      _ ->
        state
    end
  end

  @spec maybe_clear_file_tree_focus(MingaEditor.State.t(), String.t()) :: MingaEditor.State.t()
  defp maybe_clear_file_tree_focus(state, "file_tree"), do: state

  defp maybe_clear_file_tree_focus(state, _id) do
    state =
      case state.workspace.file_tree do
        %FileTreeState{} = file_tree ->
          if FileTreeState.focused?(file_tree) do
            workspace =
              MingaEditor.Session.State.set_file_tree(
                state.workspace,
                FileTreeState.unfocus(file_tree)
              )

            %{state | workspace: workspace}
          else
            state
          end

        _ ->
          state
      end

    if state.workspace.keymap_scope == :file_tree do
      MingaEditor.State.focus_keymap_scope(state, :editor)
    else
      state
    end
  end

  @spec file_tree_focused?(term()) :: boolean()
  defp file_tree_focused?(%FileTreeState{} = file_tree), do: FileTreeState.focused?(file_tree)
  defp file_tree_focused?(_other), do: false

  @spec validate_core_action_result(term(), source()) :: MingaEditor.State.t()
  defp validate_core_action_result(%MingaEditor.State{} = updated_state, _source),
    do: updated_state

  defp validate_core_action_result(
         {:schedule, %MingaEditor.State{} = updated_state, proposal} = returned,
         source
       ) do
    case AsyncJob.cast(proposal) do
      {:ok, job} ->
        AsyncJob.submit(updated_state, source, job)

      :error ->
        raise ArgumentError, "sidebar action returned invalid state: #{inspect(returned)}"
    end
  end

  defp validate_core_action_result(returned, _source) do
    raise ArgumentError, "sidebar action returned invalid state: #{inspect(returned)}"
  end

  @spec call_table(table(), term()) :: term()
  defp call_table(nil, _message) do
    raise ArgumentError,
          "No sidebar registry configured. Pass sidebar_registry: table to MingaEditor.State.ExtensionSurfaces.new/1."
  end

  defp call_table(table, message) do
    case Process.whereis(table) do
      nil -> {:error, :table_not_started}
      _pid -> GenServer.call(table, message)
    end
  end

  @spec table_ready?(table()) :: boolean()
  defp table_ready?(table), do: :ets.whereis(table) != :undefined

  @spec create_owned_table(table()) :: :ok
  defp create_owned_table(table) do
    :ets.new(table, [:named_table, :set, :protected, read_concurrency: true])
    :ok
  end
end
