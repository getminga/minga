defmodule Minga.Extension.Publication do
  @moduledoc """
  Serialized panel, sidebar and semantic UI publications for one Editor host. The host
  descriptor names one process and table lifetime, not a registered name that
  can resolve to its replacement. Readers copy only the projection they need.
  """

  use GenServer

  alias Minga.Extension.{CodeLease, ContributionCleanup, InvocationContext}

  @result_timeout 5_000

  @enforce_keys [:owner, :table, :epoch]
  defstruct [:owner, :table, :epoch, primary?: false]
  @type t :: %__MODULE__{owner: pid(), table: :ets.tid(), epoch: reference(), primary?: boolean()}
  @type source :: ContributionCleanup.contribution_source()
  @type origin :: %{
          required(:host) => t(),
          required(:source) => source(),
          required(:activation) => reference() | :core,
          required(:admission) => GenServer.server(),
          required(:module) => module() | nil,
          optional(:sidebar_policy) => InvocationContext.sidebar_policy()
        }
  @type kind :: :panel | :semantic | :sidebar | :sidebar_replacement
  @type semantic_surface :: :panel | :dashboard_section | :transcript_enrichment
  @type key ::
          {source(), reference() | :core,
           :panel | :sidebar | :sidebar_replacement | {:semantic, semantic_surface()}, term()}
  @type binding :: {key(), reference()}
  @type callback_identity ::
          reference()
          | {:sidebar_action, reference(), reference()}
          | {:sidebar_open, reference()}
          | {:sidebar_closed, reference()}
  @type callback_binding :: {key(), callback_identity()}
  @type command_bindings :: %{atom() => Minga.Command.Registry.registration_id()}
  @type slot :: %{
          optional(:sidebar_incarnation) => reference(),
          key: key(),
          origin: origin(),
          card_id: pos_integer(),
          revision: reference(),
          command_bindings: command_bindings() | nil,
          value: term()
        }
  @type version :: {reference(), non_neg_integer()}
  @type result :: :ok | {:error, term()}
  @typep state :: %{
           host: t(),
           revision: non_neg_integer(),
           slots: %{key() => slot()},
           editor: {pid(), reference()} | nil,
           sidebar_head: sidebar_head(),
           panels: {version(), [slot()]},
           transcript: {version(), [Minga.RenderModel.UI.AgentChat.message()]},
           panel_result: {reference(), origin(), callback_binding()} | nil,
           semantic_initialized: MapSet.t({source(), reference() | :core})
         }

  @type sidebar_head :: {version(), {key(), pos_integer()} | nil, String.t() | nil}

  @doc "Reads the sidebar version, latest requested focus, and first visible sidebar by priority."
  @spec sidebar_head(t() | nil) :: sidebar_head() | nil
  def sidebar_head(host), do: lookup_element(host, :sidebar_head, 2)

  @doc "Reads one exact sidebar contribution by its public ID."
  @spec sidebar(t() | nil, String.t()) :: slot() | nil
  def sidebar(host, id), do: lookup_element(host, {:sidebar, id}, 2)

  @doc "Lists public IDs for the on-demand sidebar picker."
  @spec sidebar_ids(t() | nil) :: [String.t()]
  def sidebar_ids(host), do: lookup_element(host, :sidebar_ids, 2) || []

  @doc "Reads a trusted config replacement in either direction."
  @spec sidebar_replacement(t() | nil, :slot | :provider, String.t()) :: String.t() | nil
  def sidebar_replacement(host, direction, id),
    do: lookup_element(host, {:sidebar_replacement, direction, id}, 2)

  @doc "Changes a trusted config replacement and hides its old provider atomically."
  @spec replace_sidebar(origin(), String.t(), String.t() | nil, (term() -> term())) :: result()
  def replace_sidebar(origin, slot, id, hide),
    do: mutate(origin, {:replace_sidebar, slot, id, hide})

  @doc "Tests the offered sidebar revision and its advice slot in one owner-published record."
  @spec sidebar_action_current?(t(), key(), reference(), String.t()) :: boolean()
  def sidebar_action_current?(host, key, revision, advice_slot) do
    match?({^revision, ^advice_slot, _}, lookup_element(host, {:sidebar_action, key}, 2))
  end

  @doc "Captures the exact sidebar revision and, for open actions, its independent open lifetime."
  @spec sidebar_callback_binding(slot() | {:closed, slot()}) :: callback_binding()
  def sidebar_callback_binding(
        {:closed, %{key: key, revision: revision, value: %{visible?: false}}}
      ),
      do: {key, {:sidebar_closed, revision}}

  def sidebar_callback_binding(%{key: key, revision: revision, sidebar_incarnation: incarnation}),
    do: {key, {:sidebar_action, revision, incarnation}}

  @doc "Binds sidebar work to its open lifetime; other work still uses the exact revision."
  @spec job_binding(callback_binding()) :: callback_binding()
  def job_binding({key, {:sidebar_action, _revision, incarnation}}),
    do: {key, {:sidebar_open, incarnation}}

  def job_binding(binding), do: binding

  @doc "Hides the exact admitted sidebar, returning the resulting slot for the close callback."
  @spec close_sidebar(origin(), binding(), String.t(), (term() -> term())) ::
          {:ok, slot()} | {:error, term()}
  def close_sidebar(origin, {key, revision}, advice_slot, hide),
    do: call(origin.host.owner, {:close_sidebar, origin, key, revision, advice_slot, hide})

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, nil)
      name -> GenServer.start_link(__MODULE__, name, name: name)
    end
  end

  @doc "Resolves a configured host at startup, never on the render or action path."
  @spec host(t() | GenServer.server() | nil) ::
          {:ok, t()} | {:error, :publication_host_unavailable}
  def host(server \\ __MODULE__)
  def host(%__MODULE__{} = host), do: {:ok, host}

  def host(server) when is_atom(server) do
    case :ets.lookup_element(server, :host, 2, nil) do
      %__MODULE__{} = host -> {:ok, host}
      _ -> {:error, :publication_host_unavailable}
    end
  rescue
    ArgumentError -> {:error, :publication_host_unavailable}
  end

  def host(server) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) -> call(pid, :host)
      nil -> {:error, :publication_host_unavailable}
    end
  end

  @doc "Claims this host for one Editor until that Editor exits."
  @spec attach(t(), pid()) :: result()
  def attach(%__MODULE__{owner: pid}, editor), do: call(pid, {:attach, editor})

  @doc "Reads the editor attached to this exact host; a replacement host cannot answer."
  @spec attached_editor(t()) :: pid() | nil
  def attached_editor(host), do: lookup_element(host, :editor, 2)

  @doc "Obtains authority only from the active host invocation, never from the extension name."
  @spec current_origin(source()) :: {:ok, origin()} | {:error, term()}
  def current_origin(source) do
    with {:ok, ^source} <- InvocationContext.current_source(),
         %{source: ^source} = origin <- InvocationContext.current_publication() do
      {:ok, origin}
    else
      _ -> {:error, :publication_context_unavailable}
    end
  end

  @doc "Provides the origin for built-in, config and bundled declarations in an explicit host."
  @spec origin(t(), source()) :: {:ok, origin()} | {:error, term()}
  def origin(%__MODULE__{} = host, source)
      when source == :config or source == :builtin or
             (tuple_size(source) == 2 and elem(source, 0) == :bundle and is_atom(elem(source, 1))) do
    {:ok, %{host: host, source: source, activation: :core, admission: CodeLease, module: nil}}
  end

  def origin(_host, _source), do: {:error, :publication_context_unavailable}

  @doc "Publishes one already validated contribution or replaces one family's complete source batch."
  @spec publish(origin(), kind(), [{term(), term()}], :merge | :replace | :initialize) :: result()
  def publish(origin, kind, entries, mode \\ :merge),
    do: mutate(origin, {:publish, kind, entries, mode})

  @doc "Checks ownership before adding a sidebar to an extension setup draft."
  @spec check_sidebar_setup(origin(), String.t(), term()) :: result()
  def check_sidebar_setup(origin, id, entry) do
    handlers = handler_modules(origin, {:publish, :sidebar, [{id, entry}], :merge})

    with :ok <- admit(origin.host, origin, handlers) do
      case sidebar(origin.host, id) do
        %{origin: %{source: owner}} when owner != origin.source ->
          {:error, {:duplicate_sidebar_id, id, owner}}

        _ ->
          :ok
      end
    end
  end

  @doc "Preserves the ownership error for a sidebar absent from a setup draft."
  @spec check_sidebar_setup_owner(origin(), String.t()) :: result()
  def check_sidebar_setup_owner(origin, id) do
    case sidebar(origin.host, id) do
      %{origin: %{source: owner}} when owner != origin.source -> {:error, {:owned_by, owner}}
      %{origin: prior} when prior != origin -> {:error, :stale_activation}
      _ -> :ok
    end
  end

  @doc "Accepts startup, installs the private sidebar batch, and opens readiness before waking the Editor."
  @spec publish_sidebar_setup(origin(), map(), CodeLease.startup(), (-> result())) :: result()
  def publish_sidebar_setup(origin, entries, startup, project) do
    call(
      origin.host.owner,
      {:publish_sidebar_setup, origin, Map.to_list(entries), startup, project},
      :infinity
    )
  end

  @doc "Replaces the accepted config batch with the registrations captured when it was evaluated."
  @spec publish_config_semantic(
          t(),
          [{{semantic_surface(), String.t()}, term()}],
          command_bindings()
        ) ::
          result()
  def publish_config_semantic(host, entries, commands) do
    {:ok, origin} = origin(host, :config)
    mutate(origin, {:publish, :semantic, entries, {:replace_config, commands}})
  end

  @doc "Installs the sidebar and semantic UI declarations from one accepted config evaluation."
  @spec publish_config_ui(t(), list(), command_bindings(), map()) :: result()
  def publish_config_ui(host, entries, commands, sidebar) do
    {:ok, origin} = origin(host, :config)
    mutate(origin, {:config_ui, entries, commands, sidebar})
  end

  @doc "Invalidates this activation's offers for newly registered commands."
  @spec refresh_commands(origin(), MapSet.t(atom())) :: result()
  def refresh_commands(origin, commands), do: mutate(origin, {:refresh_commands, commands})

  @doc "Updates only the exact slot observed when the request started."
  @spec update(origin(), kind(), term(), (term() -> {:ok, term()} | {:error, term()}), result()) ::
          result()
  def update(origin, kind, id, transform, missing \\ {:error, :not_found}) do
    case slot_revision(origin, kind, id) do
      {:ok, key, revision} -> mutate(origin, {:update, key, revision, transform})
      {:error, :not_found} when missing == :ok -> mutate(origin, :check_origin)
      error -> error
    end
  end

  @doc "Removes only the exact slot observed when the request started."
  @spec remove(origin(), kind(), term()) :: result()
  def remove(origin, kind, id) do
    case slot_revision(origin, kind, id) do
      {:ok, key, revision} -> mutate(origin, {:remove, key, revision})
      {:error, :not_found} -> mutate(origin, {:check_origin, kind})
      error -> error
    end
  end

  @doc "Withdraws one source's family from its invocation's activation."
  @spec remove_all(origin(), kind()) :: result()
  def remove_all(origin, :sidebar), do: mutate(origin, :withdraw_sidebars)
  def remove_all(origin, kind), do: publish(origin, kind, [], :replace)

  @doc "Finalizes the exact retired activation, without reading a replacement by name."
  @spec retire(origin()) :: result()
  def retire(origin) do
    case call(origin.host.owner, {:retire, origin}) do
      {:error, :publication_host_unavailable} -> :ok
      result -> result
    end
  end

  @doc "Versions of the panel and transcript projections in one committed transaction."
  @spec semantic_versions(t() | nil) :: {version(), version()} | nil
  def semantic_versions(host), do: lookup_element(host, :semantic_versions, 2)

  @doc "Reads the revision and all visible panel snapshots atomically, on a changed version only."
  @spec visible_panels(t() | nil) :: {version(), [slot()]} | nil
  def visible_panels(host) do
    case lookup(host, :visible_panels) do
      [{:visible_panels, version, slots, _}] -> {version, slots}
      [] -> nil
    end
  end

  @spec has_visible_panels?(t() | nil) :: boolean()
  def has_visible_panels?(host), do: lookup_element(host, :visible_panels, 4) == true

  @doc "Reads only the ordered transcript footer intended for this editor's parent chat."
  @spec transcript(t() | nil) :: {version(), [Minga.RenderModel.UI.AgentChat.message()]} | nil
  def transcript(host), do: lookup_element(host, :transcript, 2)

  @spec semantic_entries(t() | nil) :: [slot()]
  def semantic_entries(host), do: lookup_element(host, :semantic_entries, 2) || []

  @spec semantic_entries(t() | nil, semantic_surface()) :: [slot()]
  def semantic_entries(host, surface),
    do: lookup_element(host, {:semantic_entries, surface}, 2) || []

  @spec semantic_entry(t() | nil, String.t()) :: slot() | nil
  def semantic_entry(host, id) do
    case lookup_element(host, {:semantic, id}, 2) do
      %{} = slot -> slot
      _ -> nil
    end
  end

  @doc "Checks a captured contribution revision or sidebar open lifetime in its exact host."
  @spec current?(t() | nil, key(), callback_identity()) :: boolean()
  def current?(host, key, {:sidebar_action, revision, _incarnation}),
    do: current?(host, key, revision)

  def current?(host, key, {:sidebar_open, incarnation}),
    do: match?({_, _, ^incarnation}, lookup_element(host, {:sidebar_action, key}, 2))

  def current?(host, key, {:sidebar_closed, revision}),
    do: match?({^revision, _, nil}, lookup_element(host, {:sidebar_action, key}, 2))

  def current?(host, key, revision), do: lookup_element(host, {:revision, key}, 2) == revision

  @doc "Allocates a positive VM-wide wire identity without wrapping and reviving old input."
  @spec next_wire_id() :: pos_integer()
  def next_wire_id do
    case System.unique_integer([:positive, :monotonic]) do
      id when id in 1..0xFFFF_FFFF_FFFF_FFFF -> id
      _overflow -> raise "extension panel wire identities exhausted"
    end
  end

  @doc "Admits and accepts one leased panel result on the exact attached editor."
  @spec with_panel_result(origin(), callback_binding(), (-> value)) ::
          {:ok, value} | {:error, term()}
        when value: var
  def with_panel_result(origin, binding, fun) do
    owner = origin.host.owner
    ref = make_ref()

    try do
      with :ok <- result_call(owner, {:begin_panel_result, ref, origin, binding}) do
        returned = fun.()

        with :ok <- result_call(owner, {:finish_panel_result, ref, origin}) do
          {:ok, returned}
        end
      end
    after
      # A timed-out begin can still reach the mailbox. Release only this
      # invocation, after its begin/finish messages and without awaiting a reply.
      send(owner, {:release_panel_result, self(), ref})
    end
  end

  @spec result_call(pid(), tuple()) :: result()
  defp result_call(owner, request) do
    request_id = :gen_server.send_request(owner, request)

    case :gen_server.receive_response(request_id, @result_timeout) do
      {:reply, result} -> result
      {:error, _owner_exit} -> {:error, :publication_host_unavailable}
      :timeout -> {:error, :panel_result_timeout}
    end
  end

  @doc false
  @spec retire_source(source(), term()) :: result()
  def retire_source(source, %{source: source} = origin), do: retire(origin)
  def retire_source(_source, _context), do: :ok

  @spec mutate(origin(), term()) :: result()
  defp mutate(origin, operation) do
    case InvocationContext.current_panel() do
      {:result, {^origin, _binding}} ->
        call(origin.host.owner, {:mutate, origin, operation, :panel_result})

      {:result, _} ->
        {:error, :stale_contribution}

      _ ->
        call(origin.host.owner, {:mutate, origin, operation, nil})
    end
  end

  @spec call(pid(), term(), timeout()) :: term()
  defp call(pid, message, timeout \\ 5_000) do
    GenServer.call(pid, message, timeout)
  catch
    :exit, {reason, {GenServer, :call, _}}
    when reason in [:noproc, :normal, :shutdown, :killed] ->
      {:error, :publication_host_unavailable}

    :exit, {{:shutdown, _}, {GenServer, :call, _}} ->
      {:error, :publication_host_unavailable}
  end

  @spec slot_revision(origin(), kind(), term()) :: {:ok, key(), reference()} | {:error, term()}
  defp slot_revision(origin, :semantic, id) when is_binary(id) do
    case lookup_element(origin.host, {:semantic_source, origin.source, origin.activation, id}, 2) do
      :ambiguous ->
        {:error, {:ambiguous_agent_ui_id, id}}

      %{key: key, revision: revision} ->
        {:ok, key, revision}

      nil ->
        case semantic_entry(origin.host, id) do
          %{origin: %{source: other}} when other != origin.source -> {:error, {:owned_by, other}}
          _ -> {:error, :not_found}
        end
    end
  end

  defp slot_revision(origin, :semantic, {surface, id})
       when surface in [:panel, :dashboard_section, :transcript_enrichment] and is_binary(id) do
    exact_revision(origin.host, {origin.source, origin.activation, {:semantic, surface}, id})
  end

  defp slot_revision(_origin, :semantic, _invalid), do: {:error, :invalid_agent_ui_id}

  defp slot_revision(origin, :sidebar, id) do
    case sidebar(origin.host, id) do
      %{origin: ^origin, key: key, value: %{revision: revision}} ->
        {:ok, key, revision}

      %{origin: %{source: source}} when source != origin.source ->
        {:error, {:owned_by, source}}

      %{origin: %{source: source}} when source == origin.source ->
        {:error, :stale_activation}

      _missing ->
        {:error, :not_found}
    end
  end

  defp slot_revision(origin, :panel, id),
    do: exact_revision(origin.host, {origin.source, origin.activation, :panel, id})

  @spec exact_revision(t(), key()) :: {:ok, key(), reference()} | {:error, :not_found}
  defp exact_revision(host, key) do
    case lookup_element(host, {:revision, key}, 2) do
      nil -> {:error, :not_found}
      revision -> {:ok, key, revision}
    end
  end

  @impl true
  @spec init(GenServer.name() | nil) :: {:ok, state()}
  def init(name) do
    opts = [:set, :protected, read_concurrency: true]

    table =
      if is_atom(name) and name != nil,
        do: :ets.whereis(:ets.new(name, [:named_table | opts])),
        else: :ets.new(__MODULE__, opts)

    epoch = make_ref()
    version = {epoch, 0}
    host = %__MODULE__{owner: self(), table: table, epoch: epoch, primary?: name == __MODULE__}

    :ets.insert(table, [
      {:host, host},
      {:visible_panels, version, [], false},
      {:transcript, {version, []}},
      {:semantic_versions, {version, version}},
      {:sidebar_head, {version, nil, nil}}
    ])

    {:ok,
     %{
       host: host,
       revision: 0,
       slots: %{},
       editor: nil,
       panel_result: nil,
       sidebar_head: {version, nil, nil},
       panels: {version, []},
       transcript: {version, []},
       semantic_initialized: MapSet.new()
     }}
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), state()) :: {:reply, term(), state()}
  def handle_call(:host, _from, state), do: {:reply, {:ok, state.host}, state}

  def handle_call({:attach, editor}, _from, %{editor: nil} = state) do
    :ets.insert(state.host.table, {:editor, editor})
    {:reply, :ok, %{state | editor: {editor, Process.monitor(editor)}}}
  end

  def handle_call({:attach, editor}, _from, %{editor: {editor, _}} = state),
    do: {:reply, :ok, state}

  def handle_call({:attach, _editor}, _from, state),
    do: {:reply, {:error, :publication_host_claimed}, state}

  def handle_call({:begin_panel_result, ref, origin, {key, _} = binding}, {editor, _}, state) do
    with %{editor: {^editor, _}, panel_result: nil} <- state,
         %{origin: ^origin} = slot <- Map.get(state.slots, key),
         :ok <- admit_result_slot(slot, binding),
         :ok <- admit(state.host, origin, []) do
      {:reply, :ok, %{state | panel_result: {ref, origin, binding}}}
    else
      _ -> {:reply, {:error, :stale_contribution}, state}
    end
  end

  def handle_call({:finish_panel_result, ref, origin}, {editor, _}, state) do
    case state do
      %{editor: {^editor, _}, panel_result: {^ref, ^origin, _binding}} ->
        {:reply, admit(state.host, origin, []), %{state | panel_result: nil}}

      _ ->
        {:reply, {:error, :stale_contribution}, state}
    end
  end

  def handle_call({:close_sidebar, origin, key, revision, advice_slot, hide}, _from, state) do
    with :ok <- admit(state.host, origin, []),
         {^revision, ^advice_slot, _} <- lookup_element(state.host, {:sidebar_action, key}, 2),
         %{origin: ^origin, revision: ^revision, value: %{visible?: true} = value} = prior <-
           Map.get(state.slots, key) do
      slot = replace_slot_value(prior, hide.(value))
      {:reply, {:ok, slot}, commit(state, Map.put(state.slots, key, slot))}
    else
      _stale -> {:reply, {:error, :stale_contribution}, state}
    end
  end

  def handle_call({:publish_sidebar_setup, origin, entries, startup, project}, _from, state) do
    operation = {:publish_sidebar_setup, entries}

    with :ok <- admit(state.host, origin, handler_modules(origin, operation)),
         {:ok, slots} <- apply_operation(state, origin, operation) do
      finish_sidebar_setup(state, slots, startup, project)
    else
      {:error, reason} -> {:reply, {:error, {:sidebar_setup, reason}}, state}
    end
  end

  def handle_call({:mutate, origin, operation, mode}, {caller, _}, state) do
    with :ok <- admit_result_write(state, origin, caller, mode),
         :ok <- admit(state.host, origin, handler_modules(origin, operation)),
         {:ok, slots} <- apply_operation(state, origin, operation),
         :ok <- admit_result_transition(state, slots, mode) do
      {:reply, :ok, state |> mark_initialized(origin, operation) |> commit(slots, mode)}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call(
        {:retire, %{host: host, source: source, activation: activation}},
        _from,
        %{host: host} = state
      ) do
    slots =
      Map.reject(state.slots, fn {{owner, generation, _, _}, _} ->
        owner == source and generation == activation
      end)

    state = %{
      state
      | semantic_initialized: MapSet.delete(state.semantic_initialized, {source, activation})
    }

    {:reply, :ok, commit(state, slots)}
  end

  @impl true
  @spec handle_info(term(), state()) :: {:noreply, state()}
  def handle_info({:DOWN, ref, :process, editor, _}, %{editor: {editor, ref}} = state) do
    :ets.delete(state.host.table, :editor)
    {:noreply, %{state | editor: nil, panel_result: nil}}
  end

  def handle_info(
        {:release_panel_result, editor, ref},
        %{editor: {editor, _}, panel_result: {ref, _, _}} = state
      ),
      do: {:noreply, %{state | panel_result: nil}}

  def handle_info(_message, state), do: {:noreply, state}

  @spec handler_modules(origin(), term()) :: [module()]
  defp handler_modules(%{activation: :core}, {:publish, :sidebar, _, _}), do: []

  defp handler_modules(origin, {:publish_sidebar_setup, entries}),
    do: handler_modules(origin, {:publish, :sidebar, entries, :merge})

  defp handler_modules(_origin, {:publish, _, entries, _}) do
    for {_, value} <- entries,
        handler <- [Map.get(value, :action_handler), Map.get(value, :input_handler)],
        is_tuple(handler) or (is_atom(handler) and not is_nil(handler)),
        do: if(is_tuple(handler), do: elem(handler, 0), else: handler)
  end

  defp handler_modules(_origin, _operation), do: []

  @spec admit(t(), origin(), [module()]) :: result()
  defp admit(host, %{host: host, activation: :core}, []), do: :ok

  defp admit(host, %{host: host, activation: :core, source: :builtin}, _handlers), do: :ok

  defp admit(host, %{host: host, activation: :core}, [mod | _]),
    do: {:error, {:action_handler_not_owned, mod}}

  defp admit(host, %{host: host} = origin, handlers) do
    case CodeLease.publication_origin(origin.source, host,
           server: origin.admission,
           handlers: handlers
         ) do
      {:ok, ^origin} -> :ok
      {:error, {:action_handler_not_owned, _}} = error -> error
      _ -> {:error, :stale_activation}
    end
  end

  defp admit(_host, _origin, _handlers), do: {:error, :publication_host_unavailable}

  @spec admit_result_write(state(), origin(), pid(), :panel_result | nil) :: result()
  defp admit_result_write(_state, _origin, _caller, nil), do: :ok

  defp admit_result_write(
         %{editor: {editor, _}, panel_result: {_, origin, _}},
         origin,
         editor,
         :panel_result
       ),
       do: :ok

  defp admit_result_write(_state, _origin, _caller, :panel_result),
    do: {:error, :stale_contribution}

  @spec admit_result_transition(state(), map(), :panel_result | nil) :: result()
  defp admit_result_transition(
         %{panel_result: {_, _, {key, {:sidebar_closed, _}}}},
         slots,
         :panel_result
       ) do
    case Map.get(slots, key) do
      %{value: %{visible?: true}} -> {:error, :sidebar_hidden}
      _hidden_or_removed -> :ok
    end
  end

  defp admit_result_transition(_state, _slots, _mode), do: :ok

  @spec admit_result_slot(slot() | nil, callback_binding()) :: result()
  defp admit_result_slot(
         %{sidebar_incarnation: incarnation, value: %{visible?: true}},
         {_, {:sidebar_open, incarnation}}
       ),
       do: :ok

  defp admit_result_slot(
         %{revision: revision, value: %{visible?: false}},
         {_, {:sidebar_closed, revision}}
       ),
       do: :ok

  defp admit_result_slot(%{key: {_, _, kind, _}, revision: revision}, {_, revision})
       when kind != :sidebar and is_reference(revision),
       do: :ok

  defp admit_result_slot(_slot, _binding), do: {:error, :stale_contribution}

  @spec apply_operation(state(), origin(), term()) :: {:ok, map()} | {:error, term()}
  defp apply_operation(state, origin, {:publish, :semantic, entries, :initialize}) do
    if MapSet.member?(state.semantic_initialized, {origin.source, origin.activation}),
      do: {:ok, state.slots},
      else: transition(state.slots, origin, {:publish, :semantic, entries, :replace})
  end

  defp apply_operation(state, origin, operation), do: transition(state.slots, origin, operation)

  @spec mark_initialized(state(), origin(), term()) :: state()
  defp mark_initialized(state, origin, operation) do
    case operation do
      {:publish, :semantic, _, _} -> mark_semantic(state, origin)
      {:update, {_, _, {:semantic, _}, _}, _, _} -> mark_semantic(state, origin)
      {:remove, {_, _, {:semantic, _}, _}, _} -> mark_semantic(state, origin)
      {:check_origin, :semantic} -> mark_semantic(state, origin)
      _ -> state
    end
  end

  @spec mark_semantic(state(), origin()) :: state()
  defp mark_semantic(state, origin) do
    key = {origin.source, origin.activation}
    %{state | semantic_initialized: MapSet.put(state.semantic_initialized, key)}
  end

  @spec transition(map(), origin(), term()) :: {:ok, map()} | {:error, term()}
  defp transition(slots, %{source: source, activation: activation} = origin, :withdraw_sidebars) do
    slots =
      Map.reject(slots, fn
        {{^source, ^activation, :sidebar, _}, _} -> true
        _other -> false
      end)

    if origin.source == :config, do: config_replacements(slots, origin, %{}), else: {:ok, slots}
  end

  defp transition(slots, origin, {:config_ui, semantic, commands, sidebar}) do
    with {:ok, slots} <-
           transition(slots, origin, {:publish, :semantic, semantic, :replace, commands}),
         {:ok, slots} <- config_sidebars(slots, origin, sidebar.entries) do
      config_replacements(slots, origin, sidebar.replacements)
    end
  end

  defp transition(slots, origin, {:publish_sidebar_setup, entries}) do
    Enum.reduce_while(entries, {:ok, slots}, fn entry, {:ok, current} ->
      case transition(current, origin, {:publish, :sidebar, [entry], :merge}) do
        {:ok, updated} -> {:cont, {:ok, updated}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp transition(slots, origin, {:publish, :sidebar, [{id, value}], :merge}) do
    case public_sidebar_slot(slots, id) do
      %{origin: %{source: source}} when source != origin.source ->
        {:error, {:duplicate_sidebar_id, id, source}}

      previous ->
        slots = if previous, do: Map.delete(slots, previous.key), else: slots
        key = {origin.source, origin.activation, :sidebar, id}
        prior = if previous && previous.key == key, do: previous

        slot =
          if prior do
            replace_slot_value(prior, value)
          else
            %{
              key: key,
              origin: origin,
              card_id: next_wire_id(),
              revision: make_ref(),
              command_bindings: nil,
              value: value
            }
          end

        {:ok, Map.put(slots, key, Map.put(slot, :sidebar_incarnation, make_ref()))}
    end
  end

  defp transition(slots, %{source: :config} = origin, {:replace_sidebar, slot, provider, hide}) do
    key = {:config, origin.activation, :sidebar_replacement, slot}
    previous = Map.get(slots, key)

    cond do
      slot != "sessions" and public_sidebar_slot(slots, slot) == nil ->
        {:error, :unsupported_replacement_slot}

      match?(%{value: ^provider}, previous) ->
        {:ok, slots}

      provider != nil and
          Enum.any?(slots, fn
            {{_, _, :sidebar_replacement, _}, %{value: ^provider}} -> true
            _ -> false
          end) ->
        {:error, :sidebar_already_replaces_a_slot}

      true ->
        slots =
          case previous && public_sidebar_slot(slots, previous.value) do
            %{key: key, value: value} = previous_provider ->
              Map.put(slots, key, restart_sidebar_incarnation(previous_provider, hide.(value)))

            _missing ->
              slots
          end

        if provider do
          value = %{
            key: key,
            origin: origin,
            card_id: next_wire_id(),
            revision: make_ref(),
            command_bindings: nil,
            value: provider
          }

          {:ok, slots |> Map.put(key, value) |> refresh_sidebar_provider(provider)}
        else
          {:ok, Map.delete(slots, key)}
        end
    end
  end

  defp transition(slots, origin, {:publish, :semantic, entries, {:replace_config, commands}}) do
    transition(slots, origin, {:publish, :semantic, entries, :replace, commands})
  end

  defp transition(slots, origin, {:publish, kind, entries, mode}) do
    transition(slots, origin, {:publish, kind, entries, mode, nil})
  end

  defp transition(slots, origin, {:publish, kind, entries, mode, commands}) do
    retained =
      Map.reject(slots, fn {{source, activation, family, id}, _} ->
        source == origin.source and family_group(family) == kind and
          (activation != origin.activation or
             (mode == :replace and not List.keymember?(entries, local_selector(family, id), 0)))
      end)

    updated =
      Enum.reduce(entries, retained, fn {selector, value}, acc ->
        bindings =
          if commands, do: Map.take(commands, Enum.map(value.actions, & &1.editor_action))

        publish_slot(acc, slots, origin, kind, {selector, value, bindings})
      end)

    {:ok, updated}
  end

  defp transition(slots, origin, {:refresh_commands, commands}) do
    updated =
      Enum.reduce(slots, slots, fn
        {key, %{origin: ^origin, value: %{actions: actions}} = slot}, acc ->
          if Enum.any?(actions, &MapSet.member?(commands, &1.editor_action)),
            do: Map.put(acc, key, %{slot | revision: make_ref()}),
            else: acc

        _entry, acc ->
          acc
      end)

    {:ok, updated}
  end

  defp transition(slots, _origin, :check_origin), do: {:ok, slots}
  defp transition(slots, _origin, {:check_origin, _kind}), do: {:ok, slots}

  defp transition(slots, _origin, {:update, {_, _, :sidebar, _} = key, revision, transform}) do
    case Map.get(slots, key) do
      %{value: %{revision: ^revision} = value} = slot ->
        case transform.(value) do
          {:ok, ^value} -> {:ok, slots}
          {:ok, updated} -> {:ok, Map.put(slots, key, replace_slot_value(slot, updated))}
          error -> error
        end

      _stale ->
        {:error, :stale_contribution}
    end
  end

  defp transition(slots, _origin, {:update, key, revision, transform}) do
    case Map.get(slots, key) do
      %{revision: ^revision, value: previous} = slot ->
        case transform.(previous) do
          {:ok, ^previous} -> {:ok, slots}
          {:ok, value} -> {:ok, Map.put(slots, key, %{slot | value: value, revision: make_ref()})}
          error -> error
        end

      _ ->
        {:error, :stale_contribution}
    end
  end

  defp transition(slots, _origin, {:remove, key, revision}) do
    case Map.get(slots, key) do
      %{key: {_, _, :sidebar, _}, value: %{revision: ^revision}} -> {:ok, Map.delete(slots, key)}
      %{revision: ^revision} -> {:ok, Map.delete(slots, key)}
      _ -> {:error, :stale_contribution}
    end
  end

  @spec publish_slot(map(), map(), origin(), kind(), {term(), term(), command_bindings() | nil}) ::
          map()
  defp publish_slot(retained, previous, origin, kind, {selector, value, bindings}) do
    {family, id} =
      case {kind, selector} do
        {:panel, id} -> {:panel, id}
        {:semantic, {surface, id}} -> {{:semantic, surface}, id}
      end

    key = {origin.source, origin.activation, family, id}

    slot =
      case Map.get(previous, key) do
        %{value: ^value, command_bindings: ^bindings} = unchanged ->
          unchanged

        %{card_id: _} = prior ->
          %{prior | value: value, command_bindings: bindings, revision: make_ref()}

        nil ->
          %{
            key: key,
            origin: origin,
            card_id: next_wire_id(),
            revision: make_ref(),
            command_bindings: bindings,
            value: value
          }
      end

    Map.put(retained, key, slot)
  end

  @spec public_sidebar_slot(map(), String.t()) :: slot() | nil
  defp public_sidebar_slot(slots, id) do
    Enum.find_value(slots, fn
      {{_, _, :sidebar, ^id}, slot} -> slot
      _other -> nil
    end)
  end

  @spec config_sidebars(map(), origin(), map()) :: {:ok, map()} | {:error, term()}
  defp config_sidebars(slots, origin, entries) do
    retained =
      Map.reject(slots, fn
        {{:config, :core, :sidebar, id}, _slot} -> not Map.has_key?(entries, id)
        _slot -> false
      end)

    Enum.reduce_while(entries, {:ok, retained}, fn {id, value}, {:ok, current} ->
      case transition(current, origin, {:publish, :sidebar, [{id, value}], :merge}) do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  @spec config_replacements(map(), origin(), map()) :: {:ok, map()} | {:error, term()}
  defp config_replacements(slots, origin, replacements) do
    removed =
      for {{:config, :core, :sidebar_replacement, slot}, _} <- slots,
          not Map.has_key?(replacements, slot),
          do: slot

    cleared =
      Enum.reduce(removed, slots, fn slot, acc ->
        key = {:config, :core, :sidebar_replacement, slot}
        provider = Map.fetch!(acc, key).value
        acc |> Map.delete(key) |> hide_provider(provider)
      end)

    Enum.reduce_while(replacements, {:ok, cleared}, fn {slot, provider}, {:ok, current} ->
      case transition(current, origin, {:replace_sidebar, slot, provider, &hide_sidebar_value/1}) do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  @spec refresh_sidebar_provider(map(), String.t()) :: map()
  defp refresh_sidebar_provider(slots, provider) do
    case public_sidebar_slot(slots, provider) do
      %{key: key, value: value} = slot ->
        value = %{value | offer: next_wire_id(), revision: make_ref()}
        Map.put(slots, key, restart_sidebar_incarnation(slot, value))

      _unregistered ->
        slots
    end
  end

  @spec hide_provider(map(), String.t()) :: map()
  defp hide_provider(slots, provider) do
    case public_sidebar_slot(slots, provider) do
      %{value: value, key: key} = previous ->
        Map.put(slots, key, restart_sidebar_incarnation(previous, hide_sidebar_value(value)))

      _unregistered ->
        slots
    end
  end

  @spec hide_sidebar_value(map()) :: map()
  defp hide_sidebar_value(%{visible?: true} = value) do
    %{
      value
      | visible?: false,
        focused?: false,
        offer: next_wire_id(),
        revision: make_ref(),
        focus_request: {System.unique_integer([:positive, :monotonic]), false}
    }
  end

  defp hide_sidebar_value(value), do: value

  @spec restart_sidebar_incarnation(slot(), term()) :: slot()
  defp restart_sidebar_incarnation(slot, value) do
    %{slot | value: value, revision: make_ref(), sidebar_incarnation: make_ref()}
  end

  # The hidden slot's identity can be captured by a picker action that opens it.
  # Closing retires that identity before any later reopening can use it.
  @spec replace_slot_value(slot(), term()) :: slot()
  defp replace_slot_value(
         %{sidebar_incarnation: _, value: %{visible?: true}} = slot,
         %{visible?: false} = value
       ),
       do: restart_sidebar_incarnation(slot, value)

  defp replace_slot_value(%{value: %{offer: offer}} = slot, %{offer: offer} = value),
    do: %{slot | value: value}

  defp replace_slot_value(slot, value), do: %{slot | value: value, revision: make_ref()}

  @spec family_group(:panel | :sidebar | :sidebar_replacement | {:semantic, semantic_surface()}) ::
          kind()
  defp family_group(kind) when kind in [:panel, :sidebar, :sidebar_replacement], do: kind
  defp family_group({:semantic, _surface}), do: :semantic

  @spec local_selector(
          :panel | :sidebar | :sidebar_replacement | {:semantic, semantic_surface()},
          term()
        ) :: term()
  defp local_selector(:panel, id), do: id
  defp local_selector({:semantic, surface}, id), do: {surface, id}

  @spec finish_sidebar_setup(state(), map(), CodeLease.startup(), (-> result())) ::
          {:reply, result(), state()}
  defp finish_sidebar_setup(state, slots, startup, project) do
    case project.() do
      :ok ->
        installed = install(state, slots, nil)
        {:reply, notify_sidebar_setup(installed, state.revision, startup), installed}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  @spec notify_sidebar_setup(state(), non_neg_integer(), CodeLease.startup()) :: result()
  defp notify_sidebar_setup(installed, previous_revision, startup) do
    with :ok <- CodeLease.open_startup(startup),
         :ok <- CodeLease.wake_startup(startup) do
      if installed.revision != previous_revision, do: wake_editor(installed)
      :ok
    end
  end

  @spec commit(state(), map(), :panel_result | nil) :: state()
  defp commit(state, slots, mode \\ nil)
  defp commit(%{slots: slots} = state, slots, _mode), do: state

  defp commit(state, slots, mode) do
    installed = install(state, slots, mode)
    wake_editor(installed)
    installed
  end

  @spec install(state(), map(), :panel_result | nil) :: state()
  defp install(%{slots: slots} = state, slots, _mode), do: state

  defp install(state, slots, mode) do
    table = state.host.table
    values = Map.values(slots)
    semantic = Enum.filter(values, &match?({_, _, {:semantic, _}, _}, &1.key))
    revision = state.revision + 1
    by_surface = Enum.group_by(semantic, & &1.value.surface)

    {sidebar_head, sidebar_indexes} = sidebar_indexes(state, slots, revision)

    {panels, transcript, projection_indexes} =
      semantic_projections(
        state,
        values,
        Map.get(by_surface, :transcript_enrichment, []),
        revision
      )

    listed = [
      {:semantic_entries, semantic}
      | for(
          surface <- [:panel, :dashboard_section, :transcript_enrichment],
          do: {{:semantic_entries, surface}, Map.get(by_surface, surface, [])}
        )
    ]

    indexes =
      Enum.reduce(semantic, %{}, fn %{key: {source, activation, _, id}} = slot, index ->
        index
        |> Map.update({:semantic, id}, slot, fn _ -> :ambiguous end)
        |> Map.update({:semantic_source, source, activation, id}, slot, fn _ -> :ambiguous end)
      end)

    tombstones =
      for {key, _slot} <- state.slots, not Map.has_key?(slots, key), reduce: [] do
        acc ->
          case key do
            {source, activation, {:semantic, _}, id} ->
              [
                {{:revision, key}, nil},
                {{:semantic, id}, nil},
                {{:semantic_source, source, activation, id}, nil}
                | acc
              ]

            _ ->
              [{{:revision, key}, nil} | acc]
          end
      end

    revisions =
      for {key, slot} <- slots,
          Map.get(state.slots, key) != slot,
          do: {{:revision, key}, slot.revision}

    :ets.insert(
      table,
      Enum.uniq_by(
        projection_indexes ++
          listed ++ revisions ++ Map.to_list(indexes) ++ sidebar_indexes ++ tombstones,
        &elem(&1, 0)
      )
    )

    Enum.each(tombstones, &:ets.delete_object(table, &1))

    state = invalidate_panel_result(state, slots, mode)

    %{
      state
      | revision: revision,
        slots: slots,
        sidebar_head: sidebar_head,
        panels: panels,
        transcript: transcript
    }
  end

  @spec wake_editor(state()) :: :ok
  defp wake_editor(state) do
    case state.editor do
      {editor, _} -> send(editor, {:extension_publication_changed, state.host.epoch})
      nil -> :ok
    end

    :ok
  end

  @spec semantic_projections(state(), [slot()], [slot()], non_neg_integer()) ::
          {{version(), [slot()]}, {version(), [Minga.RenderModel.UI.AgentChat.message()]},
           [tuple()]}
  defp semantic_projections(state, values, enrichments, revision) do
    visible = Enum.sort_by(Enum.filter(values, &visible_panel?/1), &panel_order/1)

    footer =
      enrichments
      |> Enum.sort_by(&panel_order/1)
      |> Enum.map(&{&1.card_id, &1.value.payload})

    version = {state.host.epoch, revision}

    {panels, indexes} =
      case state.panels do
        {_, ^visible} = panels -> {panels, []}
        _ -> {{version, visible}, [{:visible_panels, version, visible, visible != []}]}
      end

    {transcript, indexes} =
      case state.transcript do
        {_, ^footer} = transcript -> {transcript, indexes}
        _ -> {{version, footer}, [{:transcript, {version, footer}} | indexes]}
      end

    case indexes do
      [] ->
        {panels, transcript, []}

      _ ->
        {panels, transcript,
         [{:semantic_versions, {elem(panels, 0), elem(transcript, 0)}} | indexes]}
    end
  end

  @spec sidebar_indexes(state(), map(), non_neg_integer()) :: {sidebar_head(), [tuple()]}
  defp sidebar_indexes(state, slots, revision) do
    current = sidebar_records(slots)
    previous = sidebar_records(state.slots)

    if current == previous do
      {state.sidebar_head, []}
    else
      {{epoch, _}, focus, _fallback} = state.sidebar_head

      sidebars =
        for {{_, _, :sidebar, id}, slot} <- current, do: {id, slot}

      focus =
        Enum.reduce(sidebars, nil, fn {_, slot}, requested ->
          latest_sidebar_focus(slot, previous, requested)
        end) || focus

      fallback =
        sidebars
        |> Stream.filter(fn {_, slot} -> slot.value.visible? end)
        |> Enum.min_by(fn {id, slot} -> {slot.value.priority, id} end, fn -> nil end)
        |> case do
          {id, _slot} -> id
          nil -> nil
        end

      head = {{epoch, revision}, focus, fallback}
      indexes = sidebar_index_entries(current)
      removed = Map.keys(sidebar_index_entries(previous)) -- Map.keys(indexes)
      tombstones = Enum.map(removed, &{&1, nil})

      {head,
       [
         {:sidebar_head, head},
         {:sidebar_ids, Enum.map(sidebars, &elem(&1, 0))} | Map.to_list(indexes) ++ tombstones
       ]}
    end
  end

  @spec latest_sidebar_focus(slot(), map(), {key(), pos_integer()} | nil) ::
          {key(), pos_integer()} | nil
  defp latest_sidebar_focus(slot, previous, requested) do
    case slot.value.focus_request do
      {order, true} = request ->
        prior = get_in(previous, [slot.key, :value, Access.key(:focus_request)])

        case requested do
          _ when prior == request -> requested
          {_, latest} when latest > order -> requested
          _ -> {slot.key, order}
        end

      _other ->
        requested
    end
  end

  @spec sidebar_records(map()) :: map()
  defp sidebar_records(slots),
    do: Map.filter(slots, fn {{_, _, kind, _}, _} -> kind in [:sidebar, :sidebar_replacement] end)

  @spec sidebar_index_entries(map()) :: map()
  defp sidebar_index_entries(records) do
    replacements =
      Enum.reduce(records, %{}, fn
        {{_, _, :sidebar_replacement, slot}, %{value: id}}, acc ->
          acc
          |> Map.put({:sidebar_replacement, :slot, slot}, id)
          |> Map.put({:sidebar_replacement, :provider, id}, slot)

        _other, acc ->
          acc
      end)

    Enum.reduce(records, replacements, fn
      {{_, _, :sidebar, id} = key, slot}, acc ->
        advice_slot = Map.get(replacements, {:sidebar_replacement, :provider, id}, id)
        open_incarnation = if slot.value.visible?, do: slot.sidebar_incarnation

        acc
        |> Map.put({:sidebar, id}, slot)
        |> Map.put({:sidebar_action, key}, {slot.revision, advice_slot, open_incarnation})

      _other, acc ->
        acc
    end)
  end

  # A sidebar callback may update its own content, but ending its open lifetime
  # revokes the result even when the callback made the change itself.
  @spec invalidate_panel_result(state(), map(), :panel_result | nil) :: state()
  defp invalidate_panel_result(
         %{panel_result: {_, _, {key, {:sidebar_open, _}} = binding}} = state,
         slots,
         _mode
       ) do
    case admit_result_slot(Map.get(slots, key), binding) do
      :ok -> state
      {:error, :stale_contribution} -> %{state | panel_result: nil}
    end
  end

  # Other contribution results keep their exact-revision rules.
  defp invalidate_panel_result(%{panel_result: {_, _, {key, _}}} = state, slots, nil) do
    if get_in(state.slots, [key, :revision]) == get_in(slots, [key, :revision]),
      do: state,
      else: %{state | panel_result: nil}
  end

  defp invalidate_panel_result(state, _slots, _mode), do: state

  @spec panel_order(slot()) :: tuple()
  defp panel_order(%{key: {_, _, :panel, _}, card_id: id}), do: {0, 0, id}

  defp panel_order(%{key: {_, _, {:semantic, _}, id}, value: value, card_id: card_id}),
    do: {1, value.priority, id, card_id}

  @spec visible_panel?(slot()) :: boolean()
  defp visible_panel?(%{key: {_, _, :panel, _}, value: %{panel: %{visible?: visible}}}),
    do: visible

  defp visible_panel?(%{value: %{surface: :panel, payload: %{visible?: visible}}}), do: visible
  defp visible_panel?(%{value: %{surface: surface}}), do: surface == :dashboard_section
  defp visible_panel?(_other), do: false

  @spec lookup(t() | nil, term()) :: [tuple()]
  defp lookup(nil, _key), do: []

  defp lookup(%__MODULE__{table: table}, key) do
    :ets.lookup(table, key)
  rescue
    ArgumentError -> []
  end

  @spec lookup_element(t() | nil, term(), pos_integer()) :: term()
  defp lookup_element(nil, _, _), do: nil

  defp lookup_element(%__MODULE__{table: table}, key, pos) do
    :ets.lookup_element(table, key, pos, nil)
  rescue
    ArgumentError -> nil
  end
end
