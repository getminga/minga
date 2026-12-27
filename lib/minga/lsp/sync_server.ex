defmodule Minga.LSP.SyncServer do
  @moduledoc """
  Manages LSP document synchronization by subscribing to the event bus.

  Owns the mapping of buffer pids to LSP client pids and handles the
  LSP document lifecycle protocol (didOpen, didChange, didSave, didClose)
  independently of the Editor GenServer.

  Maintains an ETS table (`Minga.LSP.SyncServer.Registry`) mapping
  buffer pids to their attached LSP client pids. Consumers like
  `CompletionTrigger` and `LspActions` look up
  clients via `clients_for_buffer/1` (direct ETS read, no GenServer
  call needed).

  Monitors all registered LSP client PIDs. If a client crashes outside
  the event bus path, the `:DOWN` handler removes stale ETS entries so
  they don't accumulate.
  When `Minga.LSP.Supervisor` has already replaced the client for the same server and root, for example after a framing-limit failure, the handler attaches the buffer to the replacement with its current content.

  ## Desired and derived state

  The open buffers in the buffer registry and their filetypes are the desired attachments, except a buffer opened only for Minga's edits (ADR-0012, decision 8), which gets a document only when Minga asks for diagnostics on its file (`open_document/2`).
  The ETS table, client monitors, and debounce timers are derived from them and from the running clients, so a restarted SyncServer rebuilds all three in `init/1`.
  A client that already holds a document reconciles the reopen itself and does not send a second didOpen.

  Visible source panes keep their servers active. The Client owns the final idle deadline and checks its own pending requests. This server remembers only instances stopped for idleness, so a matching pane can resume one without undoing an explicit stop.

  ## Event subscriptions

  | Event              | Action                                           |
  |--------------------|--------------------------------------------------|
  | `:buffer_opened`   | Detect filetype, start LSP clients, send didOpen; skipped for a buffer opened only for Minga |
  | `:buffer_saved`    | Send didSave to attached clients                   |
  | `:buffer_closed`   | Send didClose, remove tracking                     |
  | `:buffer_changed`  | Debounce and send didChange to attached clients    |
  """

  use GenServer

  alias Minga.Buffer
  alias Minga.Buffer.ChangeLog
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.TextSnapshot
  alias Minga.Config.Options
  alias Minga.Events
  alias Minga.Events.ToolMissingEvent
  alias Minga.LSP.Client
  alias Minga.LSP.Client.Metadata
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.DocumentSyncedEvent
  alias Minga.LSP.RootDetector
  alias Minga.LSP.ServerRegistry
  alias Minga.LSP.Supervisor, as: LSPSupervisor
  alias Minga.Tool.Recipe.Registry, as: RecipeRegistry

  @registry_table __MODULE__.Registry
  @debounce_ms 150

  @typedoc """
  Accumulated deltas per buffer, newest first, each with the change sequence it advances the buffer to.

  `:full_sync` means a change without a delta invalidated them, so the next flush sends the buffer's whole text.
  """
  @type delta_accumulator :: [{ChangeLog.sequence(), EditDelta.t()}] | :full_sync
  @typep pending_change :: {non_neg_integer(), delta_accumulator()}

  @typedoc "The server name and project root that identify a client across replacements."
  @type client_key :: {atom(), String.t()}

  @typedoc "Internal state."
  @type state :: %{
          debounce_timers: %{pid() => reference()},
          client_monitors: %{
            reference() => {buffer_pid :: pid(), client_pid :: pid(), client_key()}
          },
          closing_buffers: %{pid() => reference()},
          pending_tool_buffers: %{String.t() => [pid()]},
          pending_changes: %{pid() => pending_change()},
          pending_sequences: %{pid() => ChangeLog.sequence()},
          visible_buffers: MapSet.t(pid()) | nil,
          idle_monitors: %{pid() => reference()},
          idle_journal: :ets.tid(),
          events_registry: Events.registry(),
          table: atom(),
          buffer_registry: atom(),
          options_server: GenServer.server(),
          lsp_supervisor: GenServer.server(),
          servers_for: (atom() -> [ServerRegistry.server_config()])
        }

  # ── Client API ─────────────────────────────────────────────────────────

  @doc "Starts the LSP sync server."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, _opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Returns the LSP client pids attached to a buffer.

  Direct ETS read with `:read_concurrency`. Safe to call from any
  process without blocking.
  """
  @spec clients_for_buffer(pid(), atom()) :: [pid()]
  def clients_for_buffer(buffer_pid, table \\ @registry_table) when is_pid(buffer_pid) do
    case :ets.lookup(table, buffer_pid) do
      [{^buffer_pid, clients}] -> clients
      [] -> []
    end
  rescue
    ArgumentError -> []
  end

  @doc "The ETS table name used for buffer-to-client registration."
  @spec registry_table() :: atom()
  def registry_table, do: @registry_table

  @doc "Inserts a buffer-to-clients mapping into the sync registry."
  @spec put_clients(pid(), [pid()], atom()) :: true
  def put_clients(buffer_pid, clients, table \\ @registry_table)
      when is_pid(buffer_pid) and is_list(clients) do
    :ets.insert(table, {buffer_pid, clients})
  end

  @doc "Removes a buffer entry from the sync registry."
  @spec remove_buffer(pid(), atom()) :: true
  def remove_buffer(buffer_pid, table \\ @registry_table) when is_pid(buffer_pid) do
    :ets.delete(table, buffer_pid)
  end

  @doc "Retries one captured server and reattaches its open local documents."
  @spec retry_client(client_key(), GenServer.server()) :: :ok
  def retry_client({_name, _root} = key, server \\ __MODULE__),
    do: GenServer.cast(server, {:retry_client, key})

  @doc "Restarts one running client on the same lane as targeted recovery and stop."
  @spec restart_client(client_key(), GenServer.server()) :: :ok
  def restart_client({_name, _root} = key, server \\ __MODULE__),
    do: GenServer.cast(server, {:restart_client, key})

  @doc "Stops captured clients after earlier starts or retries, then publishes their stopped state."
  @spec stop_clients([client_key()], Events.registry(), GenServer.server()) :: :ok
  def stop_clients(keys, events_registry, server \\ __MODULE__) when is_list(keys) do
    GenServer.cast(server, {:stop_clients, keys, events_registry})
  end

  @doc "Publishes the source buffers shown by the current editor workspace."
  @spec set_visible_buffers(MapSet.t(pid()), GenServer.server()) :: :ok
  def set_visible_buffers(%MapSet{} = buffers, server \\ __MODULE__),
    do: GenServer.cast(server, {:visible_buffers, buffers})

  @doc "Stops a project's running servers, forgets its idle-stopped ones, and replies to the caller with the stopped keys."
  @spec stop_project(String.t(), Events.registry(), GenServer.server()) :: :ok
  def stop_project(root, events_registry, server \\ __MODULE__) when is_binary(root),
    do: GenServer.cast(server, {:stop_project, root, events_registry, self()})

  @doc "Restarts only the servers that were running when the system woke."
  @spec restart_running_clients(GenServer.server()) :: :ok
  def restart_running_clients(server \\ __MODULE__),
    do: GenServer.cast(server, :restart_running_clients)

  @doc "Confirms a failed instance's recovery only after reattaching its open documents."
  @spec reconcile_recovery(client_key(), reference(), GenServer.server()) :: :ok
  def reconcile_recovery({_name, _root} = key, ref, server \\ __MODULE__) when is_reference(ref),
    do: GenServer.cast(server, {:reconcile_recovery, key, ref})

  @doc """
  Admits a document request only for the exact file and text identity used to build its params.

  Flushes pending synchronization and gives the matching Buffer snapshot to the Client, which sends any missing text before writing the request. The return acknowledges local admission, not a language server reply. Change events still queued here are flushed later; the Client skips them if the admitted text already contained them.

  If SyncServer exits or times out before acknowledging admission, no request reference is returned, even if the Client already sent the request. `timeout` is the caller's admission budget and defaults to five seconds.
  """
  @spec request_document(
          pid(),
          pid(),
          TextSnapshot.identity(),
          String.t(),
          map(),
          GenServer.server(),
          timeout()
        ) :: {:ok, reference(), Minga.LSP.DocumentContext.t()} | {:error, atom()}
  def request_document(
        buffer,
        client,
        {_, _, _} = identity,
        method,
        params,
        server \\ __MODULE__,
        timeout \\ 5_000
      )
      when is_pid(buffer) and is_pid(client) and is_binary(method) and is_map(params) do
    GenServer.call(server, {:request_document, buffer, client, identity, method, params}, timeout)
  catch
    :exit, {:timeout, {GenServer, :call, _args}} -> {:error, :sync_timeout}
    :exit, {_reason, {GenServer, :call, _args}} -> {:error, :sync_unavailable}
  end

  @doc """
  Starts an independently cancellable document request without waiting for synchronization or for the server.

  The worker owns the attempt from the snapshot read through the server reply. Its ref identifies
  the attempt, not a confirmed admission. A successful admission delivers
  `{:lsp_document_admitted, ref, context}` before the terminal `{:lsp_response, ref, result}`.
  Refusals send only the terminal response. Cancelling the worker needs neither SyncServer nor
  Client to reply.
  """
  @spec request_document_async(
          pid(),
          pid(),
          TextSnapshot.identity(),
          String.t(),
          map(),
          GenServer.server()
        ) :: {reference(), pid()}
  def request_document_async(
        buffer,
        client,
        {_, _, _} = identity,
        method,
        params,
        server \\ __MODULE__
      )
      when is_pid(buffer) and is_pid(client) and is_binary(method) and is_map(params) do
    caller = self()
    ref = make_ref()

    {:ok, worker} =
      Task.start(fn ->
        caller_monitor = Process.monitor(caller)
        client_monitor = Process.monitor(client)

        result =
          with {:ok, uri, snapshot} <-
                 prepare_document_request(server, buffer, client, identity, method, params),
               :ok <- before_document_dispatch(caller_monitor, client_monitor) do
            Client.request_document_async(
              client,
              uri,
              buffer,
              snapshot,
              method,
              params,
              self(),
              ref
            )

            await_document_reply(client, ref, caller, caller_monitor, client_monitor)
          end

        send(caller, {:lsp_response, ref, result})
      end)

    {ref, worker}
  end

  @doc "Cancels a request worker, whether or not its Client has admitted the request."
  @spec cancel_document_request(pid()) :: :ok
  def cancel_document_request(worker) when is_pid(worker) do
    send(worker, :cancel_document_request)
    :ok
  end

  @spec prepare_document_request(
          GenServer.server(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          String.t(),
          map()
        ) ::
          {:ok, String.t(), TextSnapshot.t()} | {:error, atom()}
  defp prepare_document_request(server, buffer, client, identity, method, params) do
    GenServer.call(server, {:prepare_document_request, buffer, client, identity, method, params})
  catch
    :exit, {:timeout, {GenServer, :call, _args}} -> {:error, :sync_timeout}
    :exit, {_reason, {GenServer, :call, _args}} -> {:error, :sync_unavailable}
  end

  @spec before_document_dispatch(reference(), reference()) :: :ok | {:error, term()}
  defp before_document_dispatch(caller_monitor, client_monitor) do
    receive do
      :cancel_document_request -> {:error, :canceled}
      {:DOWN, ^caller_monitor, :process, _caller, _reason} -> {:error, :canceled}
      {:DOWN, ^client_monitor, :process, _client, reason} -> {:error, {:client_exited, reason}}
    after
      0 -> :ok
    end
  end

  @spec await_document_reply(pid(), reference(), pid(), reference(), reference()) ::
          {:ok, term()} | {:error, term()}
  defp await_document_reply(client, ref, caller, caller_monitor, client_monitor) do
    receive do
      {:lsp_document_admitted, ^ref, %DocumentContext{} = context} ->
        send(caller, {:lsp_document_admitted, ref, context})
        await_document_reply(client, ref, caller, caller_monitor, client_monitor)

      {:lsp_response, ^ref, result} ->
        result

      {:DOWN, ^client_monitor, :process, ^client, reason} ->
        {:error, {:client_exited, reason}}

      :cancel_document_request ->
        Client.cancel_request(client, ref)
        {:error, :canceled}

      {:DOWN, ^caller_monitor, :process, _caller, _reason} ->
        Client.cancel_request(client, ref)
        {:error, :canceled}
    after
      # Includes time waiting in the Client mailbox, before its wire timer starts.
      Client.request_timeout() ->
        Client.cancel_request(client, ref)
        {:error, :timeout}
    end
  end

  @doc """
  Opens `buffer`'s document with its language servers if it has none yet, and returns once they are attached.

  A buffer opened only for Minga's edits gets no document when it opens (ADR-0012, decision 8). Explicit diagnostics can launch a server; automatic feedback passes `false` to use only already-running servers. A buffer that already has a document is left as it is.
  """
  @spec open_document(pid(), GenServer.server(), boolean()) :: :ok
  def open_document(buffer, server \\ __MODULE__, start? \\ true)
      when is_pid(buffer) and is_boolean(start?),
      do: GenServer.call(server, {:open_document, buffer, start?})

  # ── GenServer callbacks ────────────────────────────────────────────────

  @impl true
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    table = Keyword.get(opts, :table, @registry_table)

    :ets.new(table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true
    ])

    events_registry = Keyword.get(opts, :events_registry, Events.default_registry())

    Events.subscribe(:buffer_opened, events_registry)
    Events.subscribe(:buffer_saved, events_registry)
    Events.subscribe(:buffer_closed, events_registry)
    Events.subscribe(:buffer_changed, events_registry)
    Events.subscribe(:tool_install_complete, events_registry)
    Events.subscribe(:file_written, events_registry)
    Events.subscribe(:lsp_status_changed, events_registry)
    Events.subscribe(:lsp_document_synced, events_registry)
    Events.subscribe(:option_changed, events_registry)

    lsp_supervisor = Keyword.get(opts, :lsp_supervisor, LSPSupervisor)

    state = %{
      debounce_timers: %{},
      client_monitors: %{},
      closing_buffers: %{},
      pending_tool_buffers: %{},
      pending_changes: %{},
      pending_sequences: %{},
      visible_buffers: nil,
      idle_monitors: %{},
      idle_journal: Metadata.idle_journal(GenServer.whereis(lsp_supervisor)),
      events_registry: events_registry,
      table: table,
      buffer_registry: Keyword.get(opts, :buffer_registry, Minga.Buffer.Registry),
      options_server: Keyword.get(opts, :options_server, Options),
      lsp_supervisor: lsp_supervisor,
      servers_for: Keyword.get(opts, :servers_for, &ServerRegistry.servers_for/1)
    }

    state = reconstruct_attachments(state)
    Events.broadcast(:lsp_visibility_requested, %{coordinator: self()}, events_registry)

    {:ok, state}
  end

  # Reattach only documents the surviving clients already hold, even when auto-start is off.
  @spec reconstruct_attachments(state()) :: state()
  defp reconstruct_attachments(state) do
    Enum.reduce(LSPSupervisor.all_clients(state.lsp_supervisor), state, &reconstruct_client/2)
  end

  @spec reconstruct_client(pid(), state()) :: state()
  defp reconstruct_client(client, state) do
    with %Metadata{open_documents: documents} = metadata <- Metadata.lifecycle(client),
         {_, _} = key <- Metadata.server_key(metadata) do
      Enum.reduce(documents, state, fn {uri, doc}, acc ->
        recover_published_document(acc, uri, doc.buffer, client, key)
      end)
    else
      _unavailable -> state
    end
  end

  @spec recover_published_document(state(), String.t(), pid() | nil, pid(), client_key()) ::
          state()
  defp recover_published_document(state, uri, buffer, client, key) do
    if current_binding?(state, buffer, uri),
      do: attach_recovered_document(state, buffer, client, key),
      else: state
  end

  # A buffer opened only for Minga's edits had no document before the restart unless Minga asked for diagnostics,
  # which it asks for again when it needs them.
  @spec attachable_after_restart?(pid()) :: boolean()
  defp attachable_after_restart?(buffer) do
    Process.alive?(buffer) and not Buffer.minga_only?(buffer)
  catch
    :exit, _ -> false
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), state()) :: {:reply, term(), state()}
  def handle_call({:open_document, buffer, start?}, _from, state) do
    if clients_for_buffer(buffer, state.table) == [] do
      {:reply, :ok, do_buffer_open(state, buffer, start?)}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call(
        {:request_document, buffer, client, identity, method, params},
        {response_to, _tag},
        state
      ) do
    state = flush_did_change(state, buffer)

    reply =
      with {:ok, uri, snapshot} <-
             document_request_snapshot(state, buffer, client, identity, method, params) do
        Client.request_document(client, uri, buffer, snapshot, method, params, response_to)
      end

    {:reply, reply, state}
  catch
    :exit, _ -> {:reply, {:error, :client_unavailable}, state}
  end

  def handle_call(
        {:prepare_document_request, buffer, client, identity, method, params},
        _from,
        state
      ) do
    state = flush_did_change(state, buffer)
    {:reply, document_request_snapshot(state, buffer, client, identity, method, params), state}
  end

  @spec document_request_snapshot(
          state(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          String.t(),
          map()
        ) ::
          {:ok, String.t(), TextSnapshot.t()} | {:error, atom()}
  defp document_request_snapshot(state, buffer, client, identity, method, params) do
    with :ok <- require_attached_client(state, buffer, client),
         %TextSnapshot{file_path: path} = snapshot when is_binary(path) <-
           safe_text_snapshot(buffer),
         ^identity <- TextSnapshot.identity(snapshot),
         uri = path_to_uri(path),
         :ok <- require_request_uri(method, params, uri) do
      {:ok, uri, snapshot}
    else
      {:error, _reason} = error -> error
      %TextSnapshot{file_path: nil} -> {:error, :unknown_document}
      _stale -> {:error, :stale_document}
    end
  end

  @spec require_request_uri(String.t(), map(), String.t()) :: :ok | {:error, :stale_document}
  defp require_request_uri(_method, %{"textDocument" => %{"uri" => uri}}, uri), do: :ok

  # A hierarchy continuation sends back a server-issued item. Its URI can be a
  # different file; admission fences the origin that produced the item, not the item URI.
  defp require_request_uri(method, %{"item" => %{"uri" => item_uri}}, _origin_uri)
       when method in ["callHierarchy/incomingCalls", "callHierarchy/outgoingCalls"] and
              is_binary(item_uri),
       do: :ok

  defp require_request_uri(_method, _params, _uri), do: {:error, :stale_document}

  @spec require_attached_client(state(), pid(), pid()) :: :ok | {:error, :client_replaced}
  defp require_attached_client(state, buffer, client) do
    if client in clients_for_buffer(buffer, state.table),
      do: :ok,
      else: {:error, :client_replaced}
  end

  @impl true
  @spec handle_cast(term(), state()) :: {:noreply, state()}
  def handle_cast({:retry_client, key}, state) do
    :ets.delete(state.idle_journal, key)
    {:noreply, retry_client_with_documents(state, key, recovery_documents(state, key))}
  end

  def handle_cast({:restart_client, key}, state),
    do: {:noreply, restart_attached_client(state, key)}

  def handle_cast(:restart_running_clients, state) do
    running = LSPSupervisor.all_clients(state.lsp_supervisor)
    prune_stale_attachments(state.table, MapSet.new(running))
    keys = for client <- running, key = lifecycle_key(client), do: key
    state = Enum.reduce(keys, state, &restart_attached_client(&2, &1))
    {:noreply, refresh_idle_clients(state)}
  end

  def handle_cast({:stop_clients, keys, events_registry}, state) do
    {state, _stopped} = stop_client_keys(state, keys, events_registry)
    {:noreply, state}
  end

  def handle_cast({:stop_project, root, events_registry, caller}, state) do
    keys =
      (running_client_keys(state.lsp_supervisor) ++
         :ets.select(state.idle_journal, [{{:"$1", :_}, [], [:"$1"]}]))
      |> Enum.filter(&key_in_project?(&1, root))
      |> Enum.uniq()

    {state, stopped} = stop_client_keys(state, keys, events_registry)
    send(caller, {:lsp_project_stopped, stopped})
    {:noreply, state}
  end

  def handle_cast({:visible_buffers, buffers}, state),
    do: {:noreply, refresh_idle_clients(%{state | visible_buffers: buffers})}

  def handle_cast({:reconcile_recovery, key, ref}, state) do
    case LSPSupervisor.find_client(state.lsp_supervisor, key) do
      {:ok, client} ->
        documents = recovery_documents(state, key)

        state = attach_recovered_documents(state, documents, client, key)

        confirm_recovered_client(state, key, client, ref, documents)
        {:noreply, state}

      :not_found ->
        {:noreply, state}
    end
  end

  def handle_cast(_msg, state), do: {:noreply, state}

  @impl true
  @spec handle_info(term(), state()) :: {:noreply, state()}
  def handle_info(
        {:minga_event, :buffer_changed,
         %Events.BufferChangedEvent{buffer: buf, delta: delta, version: version} = event},
        state
      ) do
    if clients_for_buffer(buf, state.table) == [] do
      {:noreply, state}
    else
      revision = event_revision(buf, version)
      state = accumulate_delta(state, buf, delta, {event.sequence, revision})
      {:noreply, schedule_did_change(state, buf)}
    end
  end

  # A buffer opened only for Minga's edits gets no document until Minga asks for diagnostics (ADR-0012, decision 8).
  def handle_info({:minga_event, :buffer_opened, %Events.BufferEvent{author: author}}, state)
      when author != :you,
      do: {:noreply, state}

  def handle_info(
        {:minga_event, :buffer_opened, %Events.BufferEvent{buffer: buf, path: _path}},
        state
      ) do
    {:noreply,
     state |> do_buffer_open(buf, lsp_auto_start?(state.options_server)) |> refresh_idle_clients()}
  end

  def handle_info({:minga_event, :buffer_saved, %Events.BufferEvent{buffer: buf}}, state) do
    do_buffer_save(state, buf)
    {:noreply, state}
  end

  def handle_info(
        {:minga_event, :file_written,
         %Events.FileWrittenEvent{path: path, change_type: change_type}},
        state
      ) do
    notify_file_watchers(state.lsp_supervisor, path, change_type)
    {:noreply, state}
  end

  def handle_info({:minga_event, :buffer_closed, %Events.BufferClosedEvent{buffer: buf}}, state) do
    # A close can reach us before the buffer unregisters or the client processes didClose.
    closing = state.closing_buffers

    closing =
      if is_map_key(closing, buf), do: closing, else: Map.put(closing, buf, Process.monitor(buf))

    {:noreply, do_buffer_close(%{state | closing_buffers: closing}, buf)}
  end

  def handle_info({:flush_did_change, buffer_pid}, state) do
    state = flush_did_change(state, buffer_pid)
    {:noreply, state}
  end

  # After a tool install completes, re-trigger buffer open for any open buffers
  # that need the newly installed tool. This auto-starts the LSP server.
  def handle_info({:minga_event, :tool_install_complete, %{name: tool_name}}, state) do
    state = retry_buffers_for_tool(state, tool_name)
    {:noreply, state}
  end

  def handle_info(
        {:minga_event, :lsp_status_changed, %Events.LspStatusEvent{status: :ready}},
        state
      ),
      do: {:noreply, refresh_idle_clients(state)}

  # A surviving client can finish an open queued before SyncServer restarted.
  def handle_info(
        {:minga_event, :lsp_document_synced,
         %DocumentSyncedEvent{context: %{client: client, buffer: buffer, uri: uri}}},
        state
      ) do
    with false <- is_map_key(state.closing_buffers, buffer),
         false <- client in clients_for_buffer(buffer, state.table),
         %Metadata{open_documents: %{^uri => %{buffer: ^buffer}}} = metadata <-
           Metadata.lifecycle(client),
         {_, _} = key <- Metadata.server_key(metadata) do
      {:noreply, recover_published_document(state, uri, buffer, client, key)}
    else
      _stale_or_attached -> {:noreply, state}
    end
  end

  def handle_info(
        {:minga_event, :option_changed, %Events.OptionChangedEvent{name: :lsp_idle_timeout_ms}},
        state
      ),
      do: {:noreply, refresh_idle_clients(state)}

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    cond do
      Map.get(state.closing_buffers, pid) == ref ->
        {:noreply, %{state | closing_buffers: Map.delete(state.closing_buffers, pid)}}

      Map.get(state.idle_monitors, pid) == ref ->
        state = %{state | idle_monitors: Map.delete(state.idle_monitors, pid)}

        if reason == {:shutdown, :idle} or :ets.match_object(state.idle_journal, {:_, pid}) != [] do
          {:noreply, state |> retire_client_attachments(pid) |> refresh_idle_clients()}
        else
          {:noreply, state}
        end

      true ->
        {:noreply, handle_client_down(state, ref, pid)}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── Private: buffer lifecycle ──────────────────────────────────────────

  @spec do_buffer_open(state(), pid(), boolean()) :: state()
  defp do_buffer_open(%{closing_buffers: closing} = state, buffer, _start?)
       when is_map_key(closing, buffer),
       do: state

  defp do_buffer_open(state, buffer_pid, start?) do
    if remote_buffer?(buffer_pid) do
      state
    else
      open_local_buffer(state, buffer_pid, start?)
    end
  end

  @spec open_local_buffer(state(), pid(), boolean()) :: state()
  defp open_local_buffer(state, buffer_pid, start?) do
    filetype = Buffer.filetype(buffer_pid)
    file_path = Buffer.file_path(buffer_pid)

    case file_path do
      nil ->
        state

      path ->
        configs = state.servers_for.(filetype)
        open_configured_buffer(state, buffer_pid, path, filetype, configs, start?)
    end
  rescue
    exception ->
      Minga.Log.warning(
        :lsp,
        "LSP buffer open failed: " <> Exception.format(:error, exception, __STACKTRACE__)
      )

      state
  catch
    :exit, reason ->
      Minga.Log.warning(:lsp, "LSP buffer open exited: #{inspect(reason)}")
      state
  end

  @spec open_configured_buffer(
          state(),
          pid(),
          String.t(),
          atom(),
          [
            ServerRegistry.server_config()
          ],
          boolean()
        ) ::
          state()
  defp open_configured_buffer(state, _buffer_pid, _path, _filetype, [], _start?), do: state

  defp open_configured_buffer(state, buffer_pid, path, filetype, configs, start?) do
    results =
      Enum.map(configs, fn config ->
        root = RootDetector.find_root(path, config.root_markers)

        result =
          if start? do
            LSPSupervisor.ensure_client(state.lsp_supervisor, config, root,
              events_registry: state.events_registry
            )
          else
            LSPSupervisor.find_client(state.lsp_supervisor, {config.name, root})
          end

        {config, root, result}
      end)

    state = if start?, do: track_missing_tools(state, results, buffer_pid), else: state

    clients =
      for {config, root, {:ok, pid}} <- results, do: {pid, {config.name, root}}

    case clients do
      [] ->
        state

      [_ | _] ->
        uri = path_to_uri(path)
        snapshot = Buffer.text_snapshot(buffer_pid)
        language_id = to_string(filetype)
        # The clients are registered before they open the document.
        # A client publishes each synced document.
        # A subscriber looks up the buffer's clients when that event arrives.
        :ets.insert(state.table, {buffer_pid, Enum.map(clients, &elem(&1, 0))})

        Enum.each(clients, fn {pid, _key} ->
          Client.did_open(pid, uri, language_id, buffer_pid, snapshot)
        end)

        state
        |> demonitor_clients_for_buffer(buffer_pid)
        |> monitor_clients(buffer_pid, clients)
    end
  end

  @spec lsp_auto_start?(GenServer.server()) :: boolean()
  defp lsp_auto_start?(options_server) do
    Options.get(options_server, :lsp_auto_start)
  catch
    :exit, _ -> false
  end

  @spec remote_buffer?(pid()) :: boolean()
  defp remote_buffer?(buffer_pid) do
    case Buffer.storage(buffer_pid) do
      {:remote, _node, _path} -> true
      _ -> false
    end
  catch
    :exit, _ -> false
  end

  @spec do_buffer_save(state(), pid()) :: :ok
  defp do_buffer_save(state, buffer_pid) do
    clients = clients_for_buffer(buffer_pid, state.table)
    notify_clients(clients, buffer_pid, &Client.did_save/2)
  catch
    :exit, _ -> :ok
  end

  @spec do_buffer_close(state(), pid()) :: state()
  defp do_buffer_close(state, buffer_pid) do
    clients = clients_for_buffer(buffer_pid, state.table)
    notify_clients(clients, buffer_pid, &Client.did_close/2)

    :ets.delete(state.table, buffer_pid)
    state = demonitor_clients_for_buffer(state, buffer_pid)

    state = %{
      state
      | pending_changes: Map.delete(state.pending_changes, buffer_pid),
        pending_sequences: Map.delete(state.pending_sequences, buffer_pid)
    }

    cancel_debounce(state, buffer_pid)
  catch
    :exit, _ -> state
  end

  # ── Private: missing tool detection ──────────────────────────────────────

  # Broadcasts :tool_missing for failed configs that have a recipe, and
  # tracks the buffer pid per command so we can retry after install.
  @spec track_missing_tools(state(), [{map(), String.t(), term()}], pid()) :: state()
  defp track_missing_tools(state, results, buffer_pid) do
    results
    |> Enum.filter(&failed_with_recipe?/1)
    |> Enum.reduce(state, fn {config, _root, _result}, acc ->
      Events.broadcast(
        :tool_missing,
        %ToolMissingEvent{command: config.command},
        state.events_registry
      )

      track_buffer_for_command(acc, config.command, buffer_pid)
    end)
  end

  @spec failed_with_recipe?({map(), String.t(), term()}) :: boolean()
  defp failed_with_recipe?({config, _root, {:error, :not_available}}),
    do: RecipeRegistry.for_command(config.command) != nil

  defp failed_with_recipe?(_), do: false

  @spec track_buffer_for_command(state(), String.t(), pid()) :: state()
  defp track_buffer_for_command(state, command, buffer_pid) do
    existing = Map.get(state.pending_tool_buffers, command, [])

    if buffer_pid in existing do
      state
    else
      updated = Map.put(state.pending_tool_buffers, command, [buffer_pid | existing])
      %{state | pending_tool_buffers: updated}
    end
  end

  # Re-trigger buffer open for buffers that were waiting on this tool.
  @spec retry_buffers_for_tool(state(), atom()) :: state()
  defp retry_buffers_for_tool(state, tool_name) do
    recipe = RecipeRegistry.get(tool_name)

    if recipe do
      # Collect all buffer pids that were waiting on any command this tool provides
      {buffer_pids, remaining_pending} =
        Enum.reduce(recipe.provides, {[], state.pending_tool_buffers}, fn cmd, {pids, pending} ->
          {Map.get(pending, cmd, []) ++ pids, Map.delete(pending, cmd)}
        end)

      state = %{state | pending_tool_buffers: remaining_pending}

      buffer_pids
      |> Enum.uniq()
      |> Enum.reduce(state, fn buf_pid, acc ->
        do_buffer_open(acc, buf_pid, true)
      end)
    else
      state
    end
  end

  @spec refresh_idle_clients(state()) :: state()
  defp refresh_idle_clients(%{visible_buffers: nil} = state), do: state

  defp refresh_idle_clients(state) do
    visible_keys =
      for buffer <- state.visible_buffers,
          key <- visible_buffer_keys(state, buffer),
          into: MapSet.new(),
          do: key

    state =
      Enum.reduce(:ets.tab2list(state.idle_journal), state, fn {key, retired}, acc ->
        if MapSet.member?(visible_keys, key) do
          monitor_or_resume(acc, key, retired)
        else
          acc
        end
      end)

    timeout = Options.get(state.options_server, :lsp_idle_timeout_ms)

    Enum.reduce(LSPSupervisor.all_clients(state.lsp_supervisor), state, fn pid, acc ->
      refresh_client_idle_timeout(acc, pid, timeout, visible_keys)
    end)
  end

  @spec refresh_client_idle_timeout(state(), pid(), non_neg_integer(), MapSet.t(client_key())) ::
          state()
  defp refresh_client_idle_timeout(state, pid, timeout, visible_keys) do
    case lifecycle_key(pid) do
      nil ->
        state

      key ->
        state = if timeout > 0, do: monitor_idle_client(state, pid), else: state
        idle_timeout = if MapSet.member?(visible_keys, key), do: 0, else: timeout
        Client.set_idle_timeout(pid, idle_timeout, state.idle_journal)
        state
    end
  end

  @spec monitor_or_resume(state(), client_key(), pid()) :: state()
  defp monitor_or_resume(state, key, retired) do
    state = monitor_idle_client(state, retired)

    with false <- Process.alive?(retired),
         1 <- :ets.select_delete(state.idle_journal, [{{key, retired}, [], [true]}]) do
      documents =
        Enum.filter(recovery_documents(state, key), fn {buffer, _} ->
          attachable_after_restart?(buffer)
        end)

      retry_client_with_documents(state, key, documents)
    else
      _still_retiring_or_replaced -> state
    end
  end

  @spec monitor_idle_client(state(), pid()) :: state()
  defp monitor_idle_client(%{idle_monitors: monitors} = state, pid)
       when is_map_key(monitors, pid), do: state

  defp monitor_idle_client(state, pid),
    do: %{state | idle_monitors: Map.put(state.idle_monitors, pid, Process.monitor(pid))}

  @spec visible_buffer_keys(state(), pid()) :: [client_key()]
  defp visible_buffer_keys(state, buffer) do
    with path when is_binary(path) <- safe_file_path(buffer),
         false <- remote_buffer?(buffer) do
      for config <- state.servers_for.(Buffer.filetype(buffer)),
          do: {config.name, RootDetector.find_root(path, config.root_markers)}
    else
      _not_local -> []
    end
  catch
    :exit, _ -> []
  end

  @spec lifecycle_key(pid()) :: client_key() | nil
  defp lifecycle_key(pid) do
    case Metadata.lifecycle(pid) do
      %Metadata{} = meta -> Metadata.server_key(meta)
      nil -> nil
    end
  end

  @spec running_client_keys(GenServer.server()) :: [client_key()]
  defp running_client_keys(supervisor) do
    for client <- LSPSupervisor.all_clients(supervisor), key = lifecycle_key(client), do: key
  end

  @spec key_in_project?(client_key(), String.t()) :: boolean()
  defp key_in_project?({_name, client_root}, root),
    do: Path.type(Path.relative_to(client_root, root)) == :relative

  @spec stop_client_keys(state(), [client_key()], Events.registry()) :: {state(), [client_key()]}
  defp stop_client_keys(state, keys, events_registry) do
    stopped =
      Enum.filter(keys, fn key ->
        result = LSPSupervisor.stop_client(state.lsp_supervisor, key)

        # Clear the journal after the supervisor confirms the client has exited.
        :ets.delete(state.idle_journal, key)
        Events.LspStatusEvent.publish(key, :stopped, events_registry)
        result == :ok
      end)

    {state, stopped}
  end

  @spec retry_client_with_documents(state(), client_key(), [
          {pid(), ServerRegistry.server_config()}
        ]) :: state()
  defp retry_client_with_documents(state, {name, root} = key, documents) do
    with %Minga.LSP.ServerConfig{} = config <- recovery_config(documents, name),
         {:ok, client} <-
           LSPSupervisor.ensure_client(state.lsp_supervisor, config, root,
             events_registry: state.events_registry
           ) do
      attach_recovered_documents(state, documents, client, key)
    else
      nil -> report_retry_failure(state, key, :no_config)
      {:error, :not_available} -> report_retry_failure(state, key, :not_available)
      {:error, _reported} -> state
    end
  end

  @spec restart_attached_client(state(), client_key()) :: state()
  defp restart_attached_client(state, key) do
    case LSPSupervisor.restart_client(state.lsp_supervisor, key,
           events_registry: state.events_registry
         ) do
      {:ok, client, old} ->
        buffers = for {_ref, {buffer, ^old, _key}} <- state.client_monitors, do: buffer
        state = retire_client_attachments(state, old)
        Enum.reduce(buffers, state, &attach_recovered_document(&2, &1, client, key))

      {:error, :not_found} ->
        state

      {:error, reason} ->
        report_retry_failure(state, key, reason)
    end
  end

  @spec prune_stale_attachments(atom(), MapSet.t(pid())) :: :ok
  defp prune_stale_attachments(table, running) do
    Enum.each(:ets.tab2list(table), fn {buffer, clients} ->
      for client <- clients,
          not MapSet.member?(running, client),
          do: remove_client_from_buffer(table, buffer, client)
    end)
  end

  # ── Private: client monitoring ─────────────────────────────────────────

  @spec monitor_clients(state(), pid(), [{pid(), client_key()}]) :: state()
  defp monitor_clients(state, buffer_pid, clients) do
    new_monitors =
      Enum.reduce(clients, state.client_monitors, fn {client_pid, client_key}, acc ->
        ref = Process.monitor(client_pid)
        Map.put(acc, ref, {buffer_pid, client_pid, client_key})
      end)

    %{state | client_monitors: new_monitors}
  end

  @spec demonitor_clients_for_buffer(state(), pid()) :: state()
  defp demonitor_clients_for_buffer(state, buffer_pid) do
    {to_remove, to_keep} =
      Map.split_with(state.client_monitors, fn {_ref, {buf_pid, _client_pid, _client_key}} ->
        buf_pid == buffer_pid
      end)

    Enum.each(to_remove, fn {ref, _} ->
      Process.demonitor(ref, [:flush])
    end)

    %{state | client_monitors: to_keep}
  end

  @spec handle_client_down(state(), reference(), pid()) :: state()
  defp handle_client_down(state, ref, client_pid) do
    case Map.pop(state.client_monitors, ref) do
      {nil, _monitors} ->
        state

      {{buffer_pid, ^client_pid, client_key}, remaining_monitors} ->
        state = %{state | client_monitors: remaining_monitors}
        remove_client_from_buffer(state.table, buffer_pid, client_pid)
        reattach_replacement(state, buffer_pid, client_pid, client_key)

      {_other, _monitors} ->
        # ref found but pid mismatch; shouldn't happen, but don't crash
        state
    end
  end

  @spec retire_client_attachments(state(), pid()) :: state()
  defp retire_client_attachments(state, pid) do
    {retired, remaining} =
      Map.split_with(state.client_monitors, fn {_ref, {_buffer, client, _key}} ->
        client == pid
      end)

    Enum.each(retired, fn {ref, {buffer, _client, _key}} ->
      Process.demonitor(ref, [:flush])
      remove_client_from_buffer(state.table, buffer, pid)
    end)

    %{state | client_monitors: remaining}
  end

  # The client supervisor restarts a client that stopped abnormally, for example on a framing-limit failure.
  # On one node that restart is normally done before this lookup is served, but Erlang does not guarantee it.
  # A missed replacement leaves the buffer detached until the next open, resync, or SyncServer restart.
  # Only an existing replacement is used, because starting a client here would undo a deliberate client stop.
  @spec reattach_replacement(state(), pid(), pid(), client_key()) :: state()
  defp reattach_replacement(state, buffer_pid, down_client, client_key) do
    case LSPSupervisor.find_client(state.lsp_supervisor, client_key) do
      {:ok, replacement} when replacement != down_client ->
        attach_replacement(state, buffer_pid, replacement, client_key)

      _not_replaced ->
        state
    end
  catch
    :exit, _ -> state
  end

  @spec recovery_config([{pid(), ServerRegistry.server_config()}], atom()) ::
          ServerRegistry.server_config() | nil
  defp recovery_config([{_buffer, config} | _], _name), do: config
  defp recovery_config([], name), do: ServerRegistry.find_config(name)

  @spec recovery_documents(state(), client_key()) :: [{pid(), ServerRegistry.server_config()}]
  defp recovery_documents(state, key) do
    state.buffer_registry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.flat_map(fn buffer -> recovery_document(state, buffer, key) end)
  end

  @spec attach_recovered_documents(
          state(),
          [{pid(), ServerRegistry.server_config()}],
          pid(),
          client_key()
        ) :: state()
  defp attach_recovered_documents(state, documents, client, key) do
    Enum.reduce(documents, state, fn {buffer, _config}, acc ->
      attach_recovered_document(acc, buffer, client, key)
    end)
  end

  @spec confirm_recovered_client(
          state(),
          client_key(),
          pid(),
          reference(),
          [{pid(), ServerRegistry.server_config()}]
        ) :: :ok
  defp confirm_recovered_client(state, key, client, ref, documents) do
    # The status call follows every didOpen cast from this process, so queued opens have been written before we confirm.
    attached? =
      Enum.all?(documents, fn {buffer, _config} ->
        not Process.alive?(buffer) or client in clients_for_buffer(buffer, state.table)
      end)

    if attached? and Client.status(client) == :ready do
      Events.LspStatusEvent.publish(key, :ready, state.events_registry, nil, ref)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  @spec recovery_document(state(), pid(), client_key()) :: [
          {pid(), ServerRegistry.server_config()}
        ]
  defp recovery_document(state, buffer, {name, root}) do
    with path when is_binary(path) <- safe_file_path(buffer),
         false <- remote_buffer?(buffer),
         %Minga.LSP.ServerConfig{} = config <-
           Enum.find(state.servers_for.(Buffer.filetype(buffer)), &(&1.name == name)),
         ^root <- RootDetector.find_root(path, config.root_markers) do
      [{buffer, config}]
    else
      _not_configured -> []
    end
  catch
    :exit, _ -> []
  end

  @spec current_binding?(state(), pid() | nil, String.t()) :: boolean()
  defp current_binding?(state, buffer, uri) when is_pid(buffer) do
    with path when is_binary(path) <- safe_file_path(buffer),
         ^uri <- path_to_uri(path) do
      match?([{^buffer, _}], Registry.lookup(state.buffer_registry, Path.expand(path)))
    else
      _stale -> false
    end
  end

  defp current_binding?(_state, nil, _uri), do: false

  @spec attach_recovered_document(state(), pid(), pid(), client_key()) :: state()
  defp attach_recovered_document(state, buffer, client, key) do
    attach_replacement(state, buffer, client, key)
  catch
    :exit, _ -> state
  end

  @spec report_retry_failure(state(), client_key(), term()) :: state()
  defp report_retry_failure(state, key, reason) do
    Events.LspStatusEvent.publish(key, :crashed, state.events_registry, {:start_failed, reason})
    state
  end

  @spec attach_replacement(state(), pid(), pid(), client_key()) :: state()
  defp attach_replacement(%{closing_buffers: closing} = state, buffer, _client, _key)
       when is_map_key(closing, buffer),
       do: state

  defp attach_replacement(state, buffer_pid, replacement, client_key) do
    clients = clients_for_buffer(buffer_pid, state.table)

    if replacement in clients do
      state
    else
      open_for_replacement(state, buffer_pid, clients, replacement, client_key)
    end
  end

  @spec open_for_replacement(state(), pid(), [pid()], pid(), client_key()) :: state()
  defp open_for_replacement(state, buffer_pid, clients, replacement, client_key) do
    case Buffer.file_path(buffer_pid) do
      nil ->
        state

      path ->
        # The snapshot already contains queued edits, so they must not reach the replacement again.
        # Flushing first still delivers them to surviving clients and leaves an empty queue.
        state = state |> cancel_debounce(buffer_pid) |> flush_did_change(buffer_pid)
        language_id = buffer_pid |> Buffer.filetype() |> to_string()
        snapshot = Buffer.text_snapshot(buffer_pid)
        uri = path_to_uri(path)
        # Registered before the open, which the replacement publishes as a synced document.
        :ets.insert(state.table, {buffer_pid, clients ++ [replacement]})
        Client.did_open(replacement, uri, language_id, buffer_pid, snapshot)
        monitor_clients(state, buffer_pid, [{replacement, client_key}])
    end
  end

  @spec remove_client_from_buffer(atom(), pid(), pid()) :: :ok
  defp remove_client_from_buffer(table, buffer_pid, client_pid) do
    case :ets.lookup(table, buffer_pid) do
      [{^buffer_pid, clients}] ->
        remaining = List.delete(clients, client_pid)

        case remaining do
          [] -> :ets.delete(table, buffer_pid)
          _ -> :ets.insert(table, {buffer_pid, remaining})
        end

        :ok

      [] ->
        :ok
    end
  end

  # ── Private: didChange debouncing ──────────────────────────────────────

  @spec schedule_did_change(state(), pid()) :: state()
  defp schedule_did_change(state, buffer_pid) do
    clients = clients_for_buffer(buffer_pid, state.table)

    case clients do
      [] ->
        state

      _ ->
        state = cancel_debounce(state, buffer_pid)

        timer =
          Process.send_after(
            self(),
            {:flush_did_change, buffer_pid},
            @debounce_ms
          )

        %{state | debounce_timers: Map.put(state.debounce_timers, buffer_pid, timer)}
    end
  end

  @spec flush_did_change(state(), pid()) :: state()
  defp flush_did_change(state, buffer_pid) do
    {change, pending_changes} = Map.pop(state.pending_changes, buffer_pid)

    case change do
      nil ->
        :ok

      {revision, deltas} ->
        clients = clients_for_buffer(buffer_pid, state.table)
        notify_clients_change(clients, buffer_pid, ordered_deltas(deltas), revision)
    end

    %{
      state
      | debounce_timers: Map.delete(state.debounce_timers, buffer_pid),
        pending_changes: pending_changes
    }
  end

  @spec cancel_debounce(state(), pid()) :: state()
  defp cancel_debounce(state, buffer_pid) do
    case Map.get(state.debounce_timers, buffer_pid) do
      nil ->
        state

      timer ->
        Process.cancel_timer(timer)
        %{state | debounce_timers: Map.delete(state.debounce_timers, buffer_pid)}
    end
  end

  # ── Private: delta accumulation ──────────────────────────────────────

  # Accumulates a delta for a buffer with the change sequence it advances the buffer to.
  # A nil delta (a bulk operation) marks the buffer as needing full sync by setting the value to :full_sync.
  #
  # A change is stale when its change sequence is not newer than the last one accumulated. The sequence only
  # grows. The revision does not: an undo can return the buffer to an earlier version, and its change is as new as
  # any other.
  # The client compares each delta's sequence with the text it already holds.
  # So a delta flushed here after a request sent the whole text is skipped there.
  @spec accumulate_delta(
          state(),
          pid(),
          EditDelta.t() | nil,
          {ChangeLog.sequence(), non_neg_integer()}
        ) :: state()
  defp accumulate_delta(state, buffer_pid, delta, {sequence, revision}) do
    pending = Map.get(state.pending_changes, buffer_pid)

    case state.pending_sequences do
      %{^buffer_pid => accumulated} when pending != nil and sequence <= accumulated ->
        state

      sequences ->
        change = {revision, accumulate_deltas(pending, delta, sequence)}

        %{
          state
          | pending_changes: Map.put(state.pending_changes, buffer_pid, change),
            pending_sequences: Map.put(sequences, buffer_pid, sequence)
        }
    end
  end

  @spec accumulate_deltas(pending_change() | nil, EditDelta.t() | nil, ChangeLog.sequence()) ::
          delta_accumulator()
  defp accumulate_deltas(_previous, nil, _sequence), do: :full_sync
  defp accumulate_deltas({_revision, :full_sync}, _delta, _sequence), do: :full_sync
  defp accumulate_deltas({_revision, deltas}, delta, sequence), do: [{sequence, delta} | deltas]
  defp accumulate_deltas(nil, delta, sequence), do: [{sequence, delta}]

  @spec ordered_deltas(delta_accumulator()) :: [{ChangeLog.sequence(), EditDelta.t()}]
  defp ordered_deltas(:full_sync), do: []
  defp ordered_deltas(deltas), do: Enum.reverse(deltas)

  # ── Private: file watcher notifications ───────────────────────────────

  @spec notify_file_watchers(
          GenServer.server(),
          String.t(),
          Minga.Events.FileWrittenEvent.change_type()
        ) :: :ok
  defp notify_file_watchers(lsp_supervisor, path, change_type) do
    changes = [{path, change_type}]

    lsp_supervisor
    |> LSPSupervisor.all_clients()
    |> Enum.each(fn client_pid ->
      try do
        Client.notify_file_changes(client_pid, changes)
      catch
        :exit, _ -> :ok
      end
    end)
  end

  # ── Private: LSP notification helpers ──────────────────────────────────

  @spec notify_clients([pid()], pid(), (pid(), String.t() -> :ok)) :: :ok
  defp notify_clients([], _buffer_pid, _fun), do: :ok

  defp notify_clients(clients, buffer_pid, fun) do
    uri = buffer_uri(buffer_pid)
    if uri, do: send_to_alive_clients(clients, fn c -> fun.(c, uri) end)
    :ok
  end

  # Full-sync clients share the first successful text snapshot per buffer flush.
  # Failed reads remain uncached so later clients can retry.
  @typep change_notification :: %{
           uri: String.t(),
           buffer: pid(),
           deltas: [{ChangeLog.sequence(), EditDelta.t()}],
           revision: non_neg_integer(),
           snapshot: TextSnapshot.t() | nil
         }

  @spec notify_clients_change(
          [pid()],
          pid(),
          [{ChangeLog.sequence(), EditDelta.t()}],
          non_neg_integer()
        ) :: :ok
  defp notify_clients_change([], _buffer_pid, _deltas, _revision), do: :ok

  defp notify_clients_change(clients, buffer_pid, deltas, revision) do
    with uri when is_binary(uri) <- buffer_uri(buffer_pid) do
      notification = %{
        uri: uri,
        buffer: buffer_pid,
        deltas: deltas,
        revision: revision,
        snapshot: nil
      }

      Enum.reduce(clients, notification, &send_change/2)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  # Send incremental changes when supported and deltas are available; otherwise fall back to full sync.
  # An exit skips only this client and keeps the notification unchanged, like `send_to_alive_clients/2`.
  @spec send_change(pid(), change_notification()) :: change_notification()
  defp send_change(client, notification) do
    sync_kind =
      try do
        Client.sync_kind(client)
      catch
        :exit, _ -> :full
      end

    encoding =
      try do
        Client.encoding(client)
      catch
        :exit, _ -> :unknown
      end

    case {sync_kind, encoding, notification.deltas} do
      {:incremental, :utf8, [_ | _] = deltas} ->
        changes =
          Enum.map(deltas, fn {sequence, delta} -> {sequence, delta_to_lsp_change(delta)} end)

        Client.did_change_incremental(
          client,
          notification.uri,
          changes,
          notification.buffer,
          notification.revision
        )

        notification

      _ ->
        notification = acquire_change_snapshot(notification)
        Client.did_change(client, notification.uri, notification.buffer, notification.snapshot)
        notification
    end
  catch
    :exit, _ -> notification
  end

  # A read that exits leaves the snapshot unset, so the next full-sync client retries the read.
  @spec acquire_change_snapshot(change_notification()) :: change_notification()
  defp acquire_change_snapshot(%{snapshot: nil} = notification) do
    %{notification | snapshot: Buffer.text_snapshot(notification.buffer)}
  end

  defp acquire_change_snapshot(notification), do: notification

  @spec delta_to_lsp_change(EditDelta.t()) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer(), String.t()}
  defp delta_to_lsp_change(delta) do
    {sl, sc} = delta.start_position
    {el, ec} = delta.old_end_position
    {sl, sc, el, ec, delta.inserted_text}
  end

  @doc """
  Returns the document URI language servers know `buffer_pid` by, or `nil` for a buffer without a file.

  The URI is built from the name the buffer was opened with, so a buffer opened through a symlink is known by the link path, not the path the link names. Every request about an open buffer must use this URI.
  """
  @spec buffer_uri(pid()) :: String.t() | nil
  def buffer_uri(buffer_pid) when is_pid(buffer_pid) do
    case Buffer.file_path(buffer_pid) do
      nil -> nil
      path -> path_to_uri(path)
    end
  end

  @spec event_revision(pid(), non_neg_integer() | nil) :: non_neg_integer()
  defp event_revision(_buffer_pid, version) when is_integer(version) and version >= 0, do: version
  defp event_revision(buffer_pid, _version), do: Buffer.version(buffer_pid)

  @spec safe_file_path(pid()) :: String.t() | nil
  defp safe_file_path(buffer) do
    Buffer.file_path(buffer)
  catch
    :exit, _ -> nil
  end

  @spec safe_text_snapshot(pid()) :: TextSnapshot.t() | :stale
  defp safe_text_snapshot(buffer) do
    Buffer.text_snapshot(buffer)
  catch
    :exit, _ -> :stale
  end

  @spec send_to_alive_clients([pid()], (pid() -> term())) :: :ok
  defp send_to_alive_clients(clients, fun) do
    Enum.each(clients, fn client ->
      try do
        fun.(client)
      catch
        :exit, _ -> :ok
      end
    end)
  end

  @doc """
  Converts a file system path to a `file://` URI.
  """
  @spec path_to_uri(String.t()) :: String.t()
  def path_to_uri(path) when is_binary(path) do
    # Preserve path separators and legal path characters, never a literal percent escape, query or fragment.
    encoded =
      URI.encode(Path.expand(path), &(URI.char_unreserved?(&1) or &1 in ~c"/:@!$&'()*+,;="))

    "file://" <> encoded
  end

  @doc """
  Converts a `file://` URI back to a file system path.
  """
  @spec uri_to_path(String.t()) :: String.t()
  def uri_to_path("file://" <> path), do: URI.decode(path)
  def uri_to_path(uri), do: uri
end
