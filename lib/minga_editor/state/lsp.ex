defmodule MingaEditor.State.LSP do
  @moduledoc """
  LSP coordination state for the Editor.

  Groups the Editor's LSP-related fields into a focused sub-struct:
  server status tracking, cached responses (code lenses, inlay hints,
  selection ranges), and debounce timers for highlight and inlay hint
  requests.

  All mutations go through functions on this module. Other modules
  read fields directly but never do `%{lsp | field: value}`.
  """

  alias Minga.Buffer.TextSnapshot
  alias Minga.Events.LspStatusEvent
  alias MingaEditor.State.LSP.FormatOperation
  alias MingaEditor.State.LSP.PendingRequests
  alias MingaEditor.State.LSP.SemanticRequests
  alias MingaEditor.UI.Highlight.SemanticLayer

  @type server_instance :: {atom(), String.t() | nil}
  @type server_status ::
          :starting | :initializing | :ready | {:crashed, term(), reference() | nil}
  @type navigation_kind ::
          :definition
          | :peek_definition
          | :type_definition
          | :implementation
          | {:references, MingaEditor.State.Operation.id()}
  @type current_origin_response_kind ::
          :document_symbol
          | :workspace_symbol
          | :code_lens
          | :code_lens_resolve
  @type positioned_response_kind ::
          :document_highlight
          | :prepare_call_hierarchy
          | :prepare_outgoing_hierarchy
          | :incoming_calls
          | :outgoing_calls
  @type pending_request :: PendingRequests.request()
  @type retired_operation :: {reference(), PendingRequests.request(), pid() | nil}
  @type focus_fence :: PendingRequests.focus_fence()
  @type selection_origin :: PendingRequests.selection_origin()
  @type selection_source :: PendingRequests.selection_source()
  @type selection_chain :: %{
          source: selection_source(),
          snapshot: TextSnapshot.identity(),
          ranges: [MingaEditor.SyntaxSelection.range()],
          index: non_neg_integer()
        }
  @type workspace_generation :: PendingRequests.workspace_generation()
  @type semantic_layer :: SemanticLayer.t()
  @type operation_request ::
          {:workspace_operation, :rename, MingaEditor.State.Operation.id(),
           MingaEditor.State.Tab.id() | nil, Minga.LSP.DocumentContext.t()}
          | {:navigation, {:references, MingaEditor.State.Operation.id()},
             Minga.LSP.DocumentContext.t(), MingaEditor.State.Tab.id() | nil,
             PendingRequests.position(), MingaEditor.Input.Ordered.focus_stamp()}

  @type t :: %__MODULE__{
          status: MingaEditor.Shell.Traditional.Modeline.lsp_status(),
          server_statuses: %{server_instance() => server_status()},
          visible_buffers: MapSet.t(pid()) | nil,
          code_lenses: [map()],
          inlay_hints: [map()],
          selection_chain: selection_chain() | nil,
          pending_requests: PendingRequests.t(),
          semantic_tokens: %{pid() => semantic_layer()},
          semantic_token_revisions: %{pid() => reference()},
          semantic_requests: SemanticRequests.t(),
          semantic_clients: %{pid() => reference()},
          sync_table: atom(),
          sync_server: GenServer.server(),
          highlight_debounce_timer: reference() | nil,
          inlay_hint_debounce_timer: reference() | nil,
          last_inlay_viewport_top: non_neg_integer() | nil,
          async_workers: %{reference() => pid()}
        }

  defstruct status: :none,
            server_statuses: %{},
            visible_buffers: nil,
            code_lenses: [],
            inlay_hints: [],
            selection_chain: nil,
            pending_requests: PendingRequests.new(),
            semantic_tokens: %{},
            semantic_token_revisions: %{},
            semantic_requests: %SemanticRequests{},
            semantic_clients: %{},
            sync_table: Minga.LSP.SyncServer.Registry,
            sync_server: Minga.LSP.SyncServer,
            highlight_debounce_timer: nil,
            inlay_hint_debounce_timer: nil,
            last_inlay_viewport_top: nil,
            async_workers: %{}

  @doc """
  Returns empty LSP state.

  `sync_server` owns document requests and `sync_table` names its buffer-to-client table. Both default to the application's SyncServer. An isolated editor can supply a corresponding private server and table.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) when is_list(opts),
    do: %__MODULE__{
      sync_table: Keyword.get(opts, :sync_table, Minga.LSP.SyncServer.Registry),
      sync_server: Keyword.get(opts, :sync_server, Minga.LSP.SyncServer)
    }

  @doc "Records the visible source buffers last sent to the sync server."
  @spec record_visible_buffers(t(), MapSet.t(pid())) :: t()
  def record_visible_buffers(%__MODULE__{} = lsp, buffers), do: %{lsp | visible_buffers: buffers}

  # ── Status tracking ──────────────────────────────────────────────────────

  @doc """
  Records an instance transition. A failed instance stays failed until document reconciliation is confirmed; an explicit stop retires it.
  """
  @spec update_server_status(t(), LspStatusEvent.t()) :: t()
  def update_server_status(%__MODULE__{} = lsp, %LspStatusEvent{} = event) do
    key = {event.name, event.uri}

    server_statuses =
      case event.status do
        :stopped -> Map.delete(lsp.server_statuses, key)
        :crashed -> Map.put(lsp.server_statuses, key, {:crashed, event.failure, nil})
        :ready -> ready_instance(lsp.server_statuses, key, event.reconciliation_ref)
        phase -> Map.update(lsp.server_statuses, key, phase, &retrying_status(&1, phase))
      end

    %{lsp | server_statuses: server_statuses, status: aggregate(server_statuses)}
  end

  @doc "Reports failed instance identities and their last failure reason."
  @spec failed_servers(t()) :: [{server_instance(), term()}]
  def failed_servers(%__MODULE__{server_statuses: statuses}) do
    for {instance, {:crashed, reason, _ref}} <- statuses, do: {instance, reason}
  end

  @doc "Checks whether the exact instance still needs recovery."
  @spec failed_server?(t(), server_instance()) :: boolean()
  def failed_server?(%__MODULE__{server_statuses: statuses}, instance) do
    match?({:crashed, _, _}, Map.get(statuses, instance))
  end

  @doc "Correlates a ready handshake with a reconciliation of this exact instance's documents."
  @spec begin_reconciliation(t(), server_instance(), reference()) :: t()
  def begin_reconciliation(%__MODULE__{} = lsp, instance, ref) when is_reference(ref) do
    case Map.fetch(lsp.server_statuses, instance) do
      {:ok, {:crashed, reason, _previous}} ->
        %{lsp | server_statuses: Map.put(lsp.server_statuses, instance, {:crashed, reason, ref})}

      _not_failed ->
        lsp
    end
  end

  @spec ready_instance(
          %{server_instance() => server_status()},
          server_instance(),
          reference() | nil
        ) ::
          %{server_instance() => server_status()}
  defp ready_instance(statuses, instance, ref) do
    case Map.get(statuses, instance) do
      {:crashed, _reason, ^ref} when is_reference(ref) ->
        Map.put(statuses, instance, :ready)

      {:crashed, _reason, _other} ->
        statuses

      _running_or_unknown when is_nil(ref) ->
        Map.put(statuses, instance, :ready)

      _stale_confirmation ->
        statuses
    end
  end

  @spec retrying_status(server_status(), :starting | :initializing) :: server_status()
  defp retrying_status({:crashed, _reason, _ref} = failure, _phase), do: failure
  defp retrying_status(_status, phase), do: phase

  # ── Code lenses ──────────────────────────────────────────────────────────

  @doc "Replaces the stored code lenses."
  @spec set_code_lenses(t(), [map()]) :: t()
  def set_code_lenses(%__MODULE__{} = lsp, lenses) when is_list(lenses) do
    %{lsp | code_lenses: lenses}
  end

  @doc "Appends a single resolved code lens entry."
  @spec append_code_lens(t(), map()) :: t()
  def append_code_lens(%__MODULE__{} = lsp, entry) when is_map(entry) do
    %{lsp | code_lenses: Enum.concat(lsp.code_lenses, [entry])}
  end

  # ── Inlay hints ──────────────────────────────────────────────────────────

  @doc "Replaces the stored inlay hints."
  @spec set_inlay_hints(t(), [map()]) :: t()
  def set_inlay_hints(%__MODULE__{} = lsp, hints) when is_list(hints) do
    %{lsp | inlay_hints: hints}
  end

  # ── Selection ranges ─────────────────────────────────────────────────────

  @doc "Stores a selection range chain and resets the index to 0."
  @spec set_selection_ranges(
          t(),
          [MingaEditor.SyntaxSelection.range()],
          selection_source(),
          TextSnapshot.identity()
        ) :: t()
  def set_selection_ranges(%__MODULE__{} = lsp, ranges, source, snapshot) do
    %{lsp | selection_chain: %{ranges: ranges, index: 0, source: source, snapshot: snapshot}}
  end

  @doc "Clears the stored selection ranges and resets the index."
  @spec clear_selection_ranges(t()) :: t()
  def clear_selection_ranges(%__MODULE__{} = lsp) do
    %{lsp | selection_chain: nil}
  end

  @doc "Moves the selection range index forward (expand) by one step."
  @spec expand_selection(t()) :: t()
  def expand_selection(%__MODULE__{selection_chain: %{index: idx} = chain} = lsp) do
    %{lsp | selection_chain: %{chain | index: idx + 1}}
  end

  @doc "Moves the selection range index backward (shrink) by one step."
  @spec shrink_selection(t()) :: t()
  def shrink_selection(%__MODULE__{selection_chain: %{index: idx} = chain} = lsp) when idx > 0 do
    %{lsp | selection_chain: %{chain | index: idx - 1}}
  end

  @doc "Tracks a smart-selection request, superseding any earlier request."
  @spec track_selection_request(t(), reference(), selection_origin()) :: t()
  def track_selection_request(%__MODULE__{} = lsp, ref, origin) do
    lsp = drop_selection_request(lsp)
    {:ok, pending_requests} = PendingRequests.track_selection(lsp.pending_requests, ref, origin)
    %{lsp | pending_requests: pending_requests}
  end

  @doc "Returns the pending smart-selection origin, if any."
  @spec selection_request_origin(t()) :: selection_origin() | nil
  def selection_request_origin(%__MODULE__{} = lsp),
    do: PendingRequests.selection_origin(lsp.pending_requests)

  @doc "Discards the pending smart-selection request without changing the stored chain."
  @spec drop_selection_request(t()) :: t()
  def drop_selection_request(%__MODULE__{} = lsp) do
    case lsp.pending_requests.selection_ref do
      ref when is_reference(ref) ->
        {_worker, lsp} = take_async_worker(lsp, ref)
        %{lsp | pending_requests: PendingRequests.drop_selection(lsp.pending_requests)}

      nil ->
        lsp
    end
  end

  @doc "Returns any async worker PID tracked for the current smart-selection request."
  @spec selection_worker(t()) :: pid() | nil
  def selection_worker(%__MODULE__{
        pending_requests: %{selection_ref: ref},
        async_workers: workers
      })
      when is_reference(ref),
      do: Map.get(workers, ref)

  def selection_worker(%__MODULE__{}), do: nil

  # ── Pending requests and formatting operations ────────────────────────────

  @doc "Tracks navigation against the exact document admitted for its cursor."
  @spec track_navigation_request(
          t(),
          reference(),
          navigation_kind(),
          Minga.LSP.DocumentContext.t(),
          MingaEditor.State.Tab.id() | nil,
          PendingRequests.position(),
          MingaEditor.Input.Ordered.focus_stamp()
        ) :: t()
  def track_navigation_request(%__MODULE__{} = lsp, ref, kind, context, tab_id, cursor, focus) do
    accept_pending(
      lsp,
      PendingRequests.track_navigation(
        lsp.pending_requests,
        ref,
        kind,
        context,
        tab_id,
        cursor,
        focus
      )
    )
  end

  @spec track_response_request(
          t(),
          reference(),
          current_origin_response_kind(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          MingaEditor.State.Tab.id() | nil,
          {non_neg_integer(), non_neg_integer()} | nil
        ) :: t()
  def track_response_request(
        %__MODULE__{} = lsp,
        ref,
        kind,
        client,
        buffer,
        snapshot,
        tab_id,
        cursor
      )
      when is_reference(ref) do
    accept_pending(
      lsp,
      PendingRequests.track_response(
        lsp.pending_requests,
        ref,
        kind,
        client,
        buffer,
        snapshot,
        tab_id,
        cursor
      )
    )
  end

  @spec track_inlay_hint_request(
          t(),
          reference(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          MingaEditor.State.Tab.id() | nil,
          non_neg_integer(),
          pos_integer()
        ) :: t()
  def track_inlay_hint_request(
        %__MODULE__{} = lsp,
        ref,
        client,
        buffer,
        snapshot,
        tab_id,
        viewport_top,
        viewport_rows
      ) do
    accept_pending(
      lsp,
      PendingRequests.track_inlay_hint(
        lsp.pending_requests,
        ref,
        client,
        buffer,
        snapshot,
        tab_id,
        viewport_top,
        viewport_rows
      )
    )
  end

  @typedoc "Lazy resolve request identity tracked until its LSP response arrives."
  @type resolve_tracking_fact ::
          {reference(), pid(), pid(), TextSnapshot.identity(), reference(), non_neg_integer(),
           Minga.Editing.Completion.Item.provider_id(), Minga.Editing.Completion.Item.id(), map()}

  @doc "Tracks one provider-owned completion result request."
  @spec track_completion_result_request(t(), MingaEditor.CompletionTrigger.tracking_fact()) :: t()
  def track_completion_result_request(%__MODULE__{} = lsp, fact) do
    accept_pending(
      lsp,
      PendingRequests.track_completion_result(lsp.pending_requests, fact)
    )
  end

  @doc "Tracks a legacy completion request that predates stable session ownership."
  @spec track_completion_result_request(
          t(),
          reference(),
          MingaEditor.CompletionTrigger.response_role(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          non_neg_integer(),
          {non_neg_integer(), non_neg_integer()}
        ) :: t()
  def track_completion_result_request(lsp, ref, role, client, buffer, snapshot, gen, pos) do
    accept_pending(
      lsp,
      PendingRequests.track_completion_result(
        lsp.pending_requests,
        ref,
        role,
        client,
        buffer,
        snapshot,
        gen,
        pos
      )
    )
  end

  @doc "Tracks one lazy completion resolve request by its stable identity."
  @spec track_completion_resolve_request(t(), resolve_tracking_fact()) :: t()
  def track_completion_resolve_request(%__MODULE__{} = lsp, fact) do
    accept_pending(
      lsp,
      PendingRequests.track_completion_resolve(lsp.pending_requests, fact)
    )
  end

  @doc "Tracks a legacy completion resolve request that predates stable item identity."
  @spec track_completion_resolve_request(
          t(),
          reference(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          non_neg_integer(),
          map()
        ) :: t()
  def track_completion_resolve_request(lsp, ref, client, buffer, snapshot, gen, raw_item) do
    accept_pending(
      lsp,
      PendingRequests.track_completion_resolve(
        lsp.pending_requests,
        ref,
        client,
        buffer,
        snapshot,
        gen,
        raw_item
      )
    )
  end

  @spec track_signature_help_request(
          t(),
          reference(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          PendingRequests.position()
        ) :: t()
  def track_signature_help_request(%__MODULE__{} = lsp, ref, client, buffer, snapshot, cursor) do
    accept_pending(
      lsp,
      PendingRequests.track_signature_help(
        lsp.pending_requests,
        ref,
        client,
        buffer,
        snapshot,
        cursor
      )
    )
  end

  @type positioned_origin :: PendingRequests.positioned_origin()
  @type attempt_scope :: PendingRequests.attempt_scope()
  @type attempt_response :: PendingRequests.attempt_response()

  @spec track_document_attempt(t(), reference(), pid(), attempt_response()) :: {t(), pid() | nil}
  def track_document_attempt(%__MODULE__{} = lsp, ref, worker, response) do
    {pending, previous} =
      PendingRequests.track_document_attempt(lsp.pending_requests, ref, worker, response)

    {%{lsp | pending_requests: pending}, previous}
  end

  @spec drop_document_attempt(t(), attempt_scope()) :: {t(), pid() | nil}
  def drop_document_attempt(%__MODULE__{} = lsp, scope) do
    {pending, worker} = PendingRequests.drop_document_attempt(lsp.pending_requests, scope)
    {%{lsp | pending_requests: pending}, worker}
  end

  # ── Semantic token requests ──────────────────────────────────────────────

  @doc """
  Records the latest synced state of a buffer's document, as its language server announced it (`MingaEditor.State.LSP.SemanticRequests.synced/3`). Returns a request the client still holds for the previous state, for cancellation.
  """
  @spec semantic_synced(
          t(),
          Minga.LSP.DocumentContext.t(),
          Minga.LSP.DocumentSyncedEvent.legend() | nil
        ) :: {t(), SemanticRequests.cancel()}
  def semantic_synced(%__MODULE__{} = lsp, context, legend) do
    {requests, cancel} = SemanticRequests.synced(lsp.semantic_requests, context, legend)
    {%{lsp | semantic_requests: requests}, cancel}
  end

  @doc "Returns whether a language server's synced state of the buffer's document is recorded."
  @spec semantic_synced?(t(), pid()) :: boolean()
  def semantic_synced?(%__MODULE__{} = lsp, buffer),
    do: SemanticRequests.tracked?(lsp.semantic_requests, buffer)

  @doc "Returns the synced state to request for a buffer, when one is due."
  @spec semantic_due(t(), pid()) :: {:ok, Minga.LSP.DocumentContext.t()} | :not_due
  def semantic_due(%__MODULE__{} = lsp, buffer),
    do: SemanticRequests.due(lsp.semantic_requests, buffer)

  @doc "Records that a buffer's due synced state was requested under `ref`."
  @spec semantic_requested(t(), pid(), reference()) :: t()
  def semantic_requested(%__MODULE__{} = lsp, buffer, ref),
    do: %{lsp | semantic_requests: SemanticRequests.requested(lsp.semantic_requests, buffer, ref)}

  @doc "Finds the semantic token request an answer under `ref` belongs to, if a buffer is still waiting for it."
  @spec fetch_semantic_request(t(), reference()) ::
          {:ok, pid(), Minga.LSP.DocumentContext.t(), Minga.LSP.DocumentSyncedEvent.legend()}
          | :unknown
  def fetch_semantic_request(%__MODULE__{} = lsp, ref),
    do: SemanticRequests.fetch_requested(lsp.semantic_requests, ref)

  @doc "Records that the answer under `ref` is being converted in the buffer's process into records indexing `names`."
  @spec semantic_converting(t(), reference(), tuple()) :: t()
  def semantic_converting(%__MODULE__{} = lsp, ref, names),
    do: %{lsp | semantic_requests: SemanticRequests.converting(lsp.semantic_requests, ref, names)}

  @doc "Settles the semantic token request under `ref` without a result."
  @spec settle_semantic_request(t(), reference()) :: t()
  def settle_semantic_request(%__MODULE__{} = lsp, ref),
    do: %{lsp | semantic_requests: SemanticRequests.settle(lsp.semantic_requests, ref)}

  @doc """
  Takes the conversion under `ref`, if its buffer is still waiting for it: the buffer, the capture names and the change sequence of the text the converted records describe.
  """
  @spec take_semantic_conversion(t(), reference()) ::
          {:ok, pid(), tuple(), Minga.Buffer.ChangeLog.sequence(), t()} | :unknown
  def take_semantic_conversion(%__MODULE__{} = lsp, ref) do
    case SemanticRequests.converted(lsp.semantic_requests, ref) do
      {:ok, buffer, names, sequence, requests} ->
        {:ok, buffer, names, sequence, %{lsp | semantic_requests: requests}}

      :unknown ->
        :unknown
    end
  end

  @doc """
  Follows a buffer change for the buffer's semantic token request: a change past its synced state settles it (`MingaEditor.State.LSP.SemanticRequests.buffer_changed/3`). Returns a request the client still holds, for cancellation.
  """
  @spec semantic_buffer_changed(t(), pid(), Minga.Buffer.ChangeLog.sequence()) ::
          {t(), SemanticRequests.cancel()}
  def semantic_buffer_changed(%__MODULE__{} = lsp, buffer, sequence) do
    {requests, cancel} = SemanticRequests.buffer_changed(lsp.semantic_requests, buffer, sequence)
    {%{lsp | semantic_requests: requests}, cancel}
  end

  @doc "Returns whether a language client is monitored for the semantic tokens it supplies."
  @spec semantic_client_monitored?(t(), pid()) :: boolean()
  def semantic_client_monitored?(%__MODULE__{} = lsp, client),
    do: Map.has_key?(lsp.semantic_clients, client)

  @doc "Records the monitor of a language client that supplies semantic tokens."
  @spec monitor_semantic_client(t(), pid(), reference()) :: t()
  def monitor_semantic_client(%__MODULE__{} = lsp, client, monitor)
      when is_pid(client) and is_reference(monitor),
      do: %{lsp | semantic_clients: Map.put(lsp.semantic_clients, client, monitor)}

  @doc """
  Forgets a language client that exited, with its monitor `monitor`: every buffer whose tokens it supplied loses them, and their requests are forgotten. Returns the buffers whose tokens were dropped, or `:unknown` for another monitor.
  """
  @spec semantic_client_down(t(), reference(), pid()) :: {:ok, [pid()], t()} | :unknown
  def semantic_client_down(%__MODULE__{} = lsp, monitor, client) do
    case Map.fetch(lsp.semantic_clients, client) do
      {:ok, ^monitor} ->
        buffers = SemanticRequests.buffers_of_client(lsp.semantic_requests, client)
        lsp = %{lsp | semantic_clients: Map.delete(lsp.semantic_clients, client)}
        {:ok, buffers, Enum.reduce(buffers, lsp, &drop_semantic_tokens(&2, &1))}

      _other ->
        :unknown
    end
  end

  @doc "Drops a buffer's semantic tokens and its request: no server supplies them any more."
  @spec drop_semantic_tokens(t(), pid()) :: t()
  def drop_semantic_tokens(%__MODULE__{} = lsp, buffer) when is_pid(buffer) do
    {requests, _cancel} = SemanticRequests.forget(lsp.semantic_requests, buffer)
    clear_semantic_tokens(%{lsp | semantic_requests: requests}, buffer)
  end

  @doc """
  Installs a buffer's accepted semantic token result: its capture names and the lines of records converted from the text at buffer change `sequence` (`MingaEditor.UI.Highlight.SemanticLayer.install/4`).
  """
  @spec accept_semantic_tokens(
          t(),
          pid(),
          tuple(),
          Minga.Language.Highlight.LineSpans.lines(),
          Minga.Buffer.ChangeLog.sequence()
        ) :: t()
  def accept_semantic_tokens(%__MODULE__{} = lsp, buffer, names, lines, sequence)
      when is_pid(buffer) and is_tuple(names) and is_tuple(lines) and is_integer(sequence) do
    layer = SemanticLayer.install(Map.get(lsp.semantic_tokens, buffer), names, lines, sequence)
    put_semantic_layer(lsp, buffer, layer)
  end

  @doc """
  Carries a buffer's semantic tokens through one of its changes, so they stay on their characters until the next result (`MingaEditor.UI.Highlight.SemanticLayer.apply_buffer_change/3`). A buffer without tokens is left alone.
  """
  @spec follow_buffer_change(
          t(),
          pid(),
          Minga.Buffer.EditDelta.t() | nil,
          Minga.Buffer.ChangeLog.sequence()
        ) :: t()
  def follow_buffer_change(%__MODULE__{} = lsp, buffer, delta, sequence) when is_pid(buffer) do
    case Map.fetch(lsp.semantic_tokens, buffer) do
      # A change the layer already reflects leaves its sequence, and the layer, as they were.
      {:ok, layer} ->
        moved = SemanticLayer.apply_buffer_change(layer, delta, sequence)

        if moved.sequence == layer.sequence,
          do: lsp,
          else: put_semantic_layer(lsp, buffer, moved)

      :error ->
        lsp
    end
  end

  # A new revision for every change of the layer, so the renderer receives it.
  @spec put_semantic_layer(t(), pid(), SemanticLayer.t()) :: t()
  defp put_semantic_layer(lsp, buffer, layer),
    do: %{
      lsp
      | semantic_tokens: Map.put(lsp.semantic_tokens, buffer, layer),
        semantic_token_revisions: Map.put(lsp.semantic_token_revisions, buffer, make_ref())
    }

  @spec clear_semantic_tokens(t(), pid()) :: t()
  def clear_semantic_tokens(%__MODULE__{} = lsp, buffer) when is_pid(buffer),
    do: %{
      lsp
      | semantic_tokens: Map.delete(lsp.semantic_tokens, buffer),
        semantic_token_revisions: Map.delete(lsp.semantic_token_revisions, buffer)
    }

  @doc "Retires pending requests bound to a buffer and drops their tracked async workers."
  @spec retire_buffer(t(), pid()) :: t()
  def retire_buffer(%__MODULE__{} = lsp, buffer) when is_pid(buffer),
    do: elem(retire_buffer_workers(lsp, buffer), 0)

  @doc "Retires pending requests bound to a buffer and returns `{updated_lsp, retired_worker_pids}`."
  @spec retire_buffer_workers(t(), pid()) :: {t(), [pid()]}
  def retire_buffer_workers(%__MODULE__{} = lsp, buffer) when is_pid(buffer) do
    {next, retired_operations, leftover_workers} = retire_buffer_operations(lsp, buffer)

    workers =
      for({_ref, _request, worker} <- retired_operations, is_pid(worker), do: worker) ++
        leftover_workers

    {next, workers}
  end

  @doc "Retires pending requests bound to a buffer together with their async admission workers."
  @spec retire_buffer_operations(t(), pid()) :: {t(), [retired_operation()], [pid()]}
  def retire_buffer_operations(%__MODULE__{} = lsp, buffer) when is_pid(buffer) do
    lsp = drop_semantic_tokens(lsp, buffer)

    {retired_requests, pending_requests} =
      PendingRequests.take_buffer(lsp.pending_requests, buffer)

    {remaining_workers, retired_workers} =
      Map.split(lsp.async_workers, Map.keys(pending_requests.by_ref))

    {retired_operations, leftover_workers} =
      Enum.map_reduce(retired_requests, retired_workers, fn
        {ref, {:document_attempt, _scope, worker, _response} = request}, workers ->
          {{ref, request, worker}, workers}

        {ref, request}, workers ->
          {worker, workers} = Map.pop(workers, ref)
          {{ref, request, worker}, workers}
      end)

    next = %{
      lsp
      | pending_requests: pending_requests,
        async_workers: remaining_workers
    }

    {next, retired_operations, Map.values(leftover_workers)}
  end

  @doc "Updates a pending request's admitted document context."
  @spec update_admitted_context(t(), reference(), Minga.LSP.DocumentContext.t()) :: t()
  def update_admitted_context(%__MODULE__{} = lsp, ref, context) when is_reference(ref) do
    %{
      lsp
      | pending_requests:
          PendingRequests.update_admitted_context(lsp.pending_requests, ref, context)
    }
  end

  @doc "Tracks an async document request worker PID by its response reference."
  @spec track_async_worker(t(), reference(), pid()) :: t()
  def track_async_worker(%__MODULE__{} = lsp, ref, worker)
      when is_reference(ref) and is_pid(worker) do
    %{lsp | async_workers: Map.put(lsp.async_workers, ref, worker)}
  end

  @doc "Removes and returns any tracked async document request worker PID for `ref`."
  @spec take_async_worker(t(), reference()) :: {pid() | nil, t()}
  def take_async_worker(%__MODULE__{} = lsp, ref) when is_reference(ref) do
    {worker, remaining} = Map.pop(lsp.async_workers, ref)
    {worker, %{lsp | async_workers: remaining}}
  end

  @doc "Returns any async worker PID tracked for `{kind, buffer}` workspace admission."
  @spec workspace_worker(t(), :code_action, pid()) :: pid() | nil
  def workspace_worker(%__MODULE__{} = lsp, kind, buffer) when is_pid(buffer) do
    case Map.get(lsp.pending_requests.workspace_admissions, {kind, buffer}) do
      {_gen, ref} when is_reference(ref) -> Map.get(lsp.async_workers, ref)
      _other -> nil
    end
  end

  @doc "Tracks a prepare-rename reply with the exact target the prompt will confirm."
  @spec track_prepare_rename(
          t(),
          reference(),
          Minga.Mode.CommandState.rename_target(),
          Minga.LSP.PositionEncoding.encoding(),
          MingaEditor.State.Tab.id() | nil,
          PendingRequests.position(),
          focus_fence() | nil
        ) :: t()
  def track_prepare_rename(lsp, ref, target, encoding, tab_id, cursor, fence \\ nil) do
    accept_pending(
      lsp,
      PendingRequests.track_prepare_rename(
        lsp.pending_requests,
        ref,
        target,
        encoding,
        tab_id,
        cursor,
        fence
      )
    )
  end

  @doc "Tracks a code-action response with its producing document context."
  @spec track_workspace_response_request(
          t(),
          reference(),
          :code_action,
          Minga.LSP.DocumentContext.t(),
          MingaEditor.State.Tab.id() | nil,
          {non_neg_integer(), non_neg_integer()},
          focus_fence() | nil
        ) :: t()
  def track_workspace_response_request(lsp, ref, kind, context, tab_id, cursor, fence \\ nil) do
    lsp = drop_superseded_workspace_worker(lsp, {kind, context.buffer})

    accept_pending(
      lsp,
      PendingRequests.track_workspace_response(
        lsp.pending_requests,
        ref,
        kind,
        context,
        tab_id,
        cursor,
        fence
      )
    )
  end

  defp drop_superseded_workspace_worker(lsp, key) do
    case Map.get(lsp.pending_requests.workspace_admissions, key) do
      {_gen, old_ref} when is_reference(old_ref) ->
        {_worker, lsp} = take_async_worker(lsp, old_ref)
        lsp

      _other ->
        lsp
    end
  end

  @doc "Returns whether a code-action generation is still current for its origin buffer."
  @spec workspace_generation_current?(t(), :code_action, pid(), workspace_generation()) ::
          boolean()
  def workspace_generation_current?(lsp, kind, buffer, generation) do
    PendingRequests.workspace_generation_current?(
      lsp.pending_requests,
      kind,
      buffer,
      generation
    )
  end

  @doc "Tracks a rename operation with its producing document context."
  @spec track_workspace_operation_request(
          t(),
          reference(),
          :rename,
          MingaEditor.State.Operation.id(),
          MingaEditor.State.Tab.id() | nil,
          Minga.LSP.DocumentContext.t()
        ) :: t()
  def track_workspace_operation_request(lsp, ref, kind, operation_id, tab_id, context) do
    accept_pending(
      lsp,
      PendingRequests.track_workspace_operation(
        lsp.pending_requests,
        ref,
        kind,
        operation_id,
        tab_id,
        context
      )
    )
  end

  @doc "Tracks an Editor-global formatting operation."
  @spec track_format(t(), FormatOperation.t()) :: t()
  def track_format(%__MODULE__{} = lsp, %FormatOperation{} = operation) do
    {:ok, pending_requests} = PendingRequests.track_format(lsp.pending_requests, operation)
    %{lsp | pending_requests: pending_requests}
  end

  @doc "Takes an Editor-global LSP request by response reference."
  @spec take_pending_request(t(), reference()) :: {:ok, pending_request(), t()} | :error
  def take_pending_request(%__MODULE__{} = lsp, ref) when is_reference(ref) do
    case PendingRequests.take(lsp.pending_requests, ref) do
      {:ok, request, pending_requests} ->
        {:ok, request, %{lsp | pending_requests: pending_requests}}

      :error ->
        :error
    end
  end

  @doc "Takes an Editor-global LSP request together with its focus fence, if any."
  @spec take_pending_request_with_fence(t(), reference()) ::
          {:ok, pending_request(), focus_fence() | nil, t()} | :error
  def take_pending_request_with_fence(%__MODULE__{} = lsp, ref) when is_reference(ref) do
    case PendingRequests.take_with_fence(lsp.pending_requests, ref) do
      {:ok, request, fence, pending_requests} ->
        {:ok, request, fence, %{lsp | pending_requests: pending_requests}}

      :error ->
        :error
    end
  end

  @doc "Takes all structured operation requests originating from one departing tab."
  @spec take_operation_requests_for_tab(t(), pos_integer()) :: {[operation_request()], t()}
  def take_operation_requests_for_tab(%__MODULE__{} = lsp, tab_id) do
    {requests, pending_requests} =
      PendingRequests.take_operations_for_tab(lsp.pending_requests, tab_id)

    {requests, %{lsp | pending_requests: pending_requests}}
  end

  @doc "Drops pending requests owned by the active completion lifecycle."
  @spec drop_completion_requests(t()) :: t()
  def drop_completion_requests(%__MODULE__{} = lsp) do
    %{lsp | pending_requests: PendingRequests.drop_completion_requests(lsp.pending_requests)}
  end

  @doc "Fetches an Editor-global LSP pending request by response reference."
  @spec fetch_pending_request(t(), reference()) :: {:ok, pending_request()} | :error
  def fetch_pending_request(%__MODULE__{} = lsp, ref) when is_reference(ref) do
    PendingRequests.fetch(lsp.pending_requests, ref)
  end

  @doc "Fetches a formatting operation by request reference."
  @spec fetch_format(t(), reference()) :: {:ok, FormatOperation.t()} | :error
  def fetch_format(%__MODULE__{} = lsp, ref) when is_reference(ref) do
    PendingRequests.fetch_format(lsp.pending_requests, ref)
  end

  @doc "Returns the formatting operation for one Buffer."
  @spec format_for_buffer(t(), pid()) :: FormatOperation.t() | nil
  def format_for_buffer(%__MODULE__{} = lsp, buffer) when is_pid(buffer) do
    PendingRequests.format_for_buffer(lsp.pending_requests, buffer)
  end

  @doc "Returns the newest active formatting operation."
  @spec newest_format(t()) :: FormatOperation.t() | nil
  def newest_format(%__MODULE__{} = lsp), do: PendingRequests.newest_format(lsp.pending_requests)

  @doc "Drops a formatting operation by request reference."
  @spec drop_format(t(), reference()) :: t()
  def drop_format(%__MODULE__{} = lsp, ref) when is_reference(ref) do
    %{lsp | pending_requests: PendingRequests.drop_format(lsp.pending_requests, ref)}
  end

  @doc "Takes and removes pending formatting operations owned by a native quit request."
  @spec take_application_quit_formats(t(), non_neg_integer()) :: {[FormatOperation.t()], t()}
  def take_application_quit_formats(%__MODULE__{} = lsp, request_id)
      when is_integer(request_id) do
    {ops, pending_requests} =
      PendingRequests.take_application_quit_formats(lsp.pending_requests, request_id)

    {ops, %{lsp | pending_requests: pending_requests}}
  end

  @doc "Returns whether a formatting operation is active."
  @spec format_active?(t(), reference()) :: boolean()
  def format_active?(%__MODULE__{} = lsp, ref) when is_reference(ref) do
    PendingRequests.format_active?(lsp.pending_requests, ref)
  end

  # ── Highlight debounce timer ─────────────────────────────────────────────

  @doc "Sets the highlight debounce timer reference."
  @spec set_highlight_timer(t(), reference()) :: t()
  def set_highlight_timer(%__MODULE__{} = lsp, timer) when is_reference(timer) do
    %{lsp | highlight_debounce_timer: timer}
  end

  @doc "Returns a pure instruction for canceling the highlight debounce timer."
  @spec cancel_highlight_timer(t()) :: {:cancel_timer, t(), reference() | nil}
  def cancel_highlight_timer(%__MODULE__{highlight_debounce_timer: nil} = lsp),
    do: {:cancel_timer, lsp, nil}

  def cancel_highlight_timer(%__MODULE__{highlight_debounce_timer: timer} = lsp) do
    {:cancel_timer, %{lsp | highlight_debounce_timer: nil}, timer}
  end

  # ── Inlay hint debounce timer ────────────────────────────────────────────

  @doc "Sets the inlay hint debounce timer and records the viewport top."
  @spec set_inlay_hint_timer(t(), reference(), non_neg_integer()) :: t()
  def set_inlay_hint_timer(%__MODULE__{} = lsp, timer, viewport_top)
      when is_reference(timer) do
    %{lsp | inlay_hint_debounce_timer: timer, last_inlay_viewport_top: viewport_top}
  end

  @doc "Records the viewport top used by the latest inlay-hint request."
  @spec remember_inlay_viewport(t(), non_neg_integer()) :: t()
  def remember_inlay_viewport(%__MODULE__{} = lsp, viewport_top) do
    %{lsp | last_inlay_viewport_top: viewport_top}
  end

  @doc "Returns a pure instruction for canceling the inlay hint debounce timer."
  @spec cancel_inlay_hint_timer(t()) :: {:cancel_timer, t(), reference() | nil}
  def cancel_inlay_hint_timer(%__MODULE__{inlay_hint_debounce_timer: nil} = lsp),
    do: {:cancel_timer, lsp, nil}

  def cancel_inlay_hint_timer(%__MODULE__{inlay_hint_debounce_timer: timer} = lsp) do
    {:cancel_timer, %{lsp | inlay_hint_debounce_timer: nil}, timer}
  end

  @doc "Clears the inlay hint debounce timer reference without cancelling it."
  @spec clear_inlay_hint_timer(t()) :: t()
  def clear_inlay_hint_timer(%__MODULE__{} = lsp) do
    %{lsp | inlay_hint_debounce_timer: nil}
  end

  @spec accept_pending(t(), {:ok, PendingRequests.t()}) :: t()
  defp accept_pending(%__MODULE__{} = lsp, {:ok, pending_requests}),
    do: %{lsp | pending_requests: pending_requests}

  @doc "Clears the highlight debounce timer reference without cancelling it."
  @spec clear_highlight_timer(t()) :: t()
  def clear_highlight_timer(%__MODULE__{} = lsp) do
    %{lsp | highlight_debounce_timer: nil}
  end

  # ── Aggregation ──────────────────────────────────────────────────────────

  # Derives an aggregate LSP status from the per-server status map.
  # A healthy peer must not hide a failed server instance.
  @spec aggregate(%{server_instance() => server_status()}) ::
          MingaEditor.Shell.Traditional.Modeline.lsp_status()
  defp aggregate(server_statuses) when server_statuses == %{}, do: :none

  defp aggregate(server_statuses) do
    server_statuses
    |> Map.values()
    |> Enum.reduce(:none, fn
      {:crashed, _, _}, _acc -> :error
      _status, :error -> :error
      :ready, _acc -> :ready
      _status, :ready -> :ready
      :initializing, _acc -> :initializing
      _status, :initializing -> :initializing
      :starting, _acc -> :starting
      _status, :starting -> :starting
      _status, acc -> acc
    end)
  end
end
