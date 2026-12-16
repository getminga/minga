defmodule MingaEditor.State.LSP.PendingRequests do
  @moduledoc """
  Pure indexes for Editor-global LSP request correlations.

  One response reference has exactly one semantic owner. Formatting keeps extra Buffer and newest indexes for cancellation while all request variants share the `by_ref` authority.

  Workspace admissions keep the current generation after delivery for preview freshness. Only a pending admission has a reference to remove on supersession or retirement.
  """

  alias Minga.Buffer.TextSnapshot
  alias Minga.LSP.DocumentContext
  alias MingaEditor.State.LSP.FormatOperation

  defstruct by_ref: %{},
            format_by_buffer: %{},
            newest_formats: [],
            workspace_admissions: %{},
            document_attempts: %{},
            focus_fences: %{},
            selection_ref: nil,
            next_workspace_generation: 1

  @type position :: {non_neg_integer(), non_neg_integer()}
  @type workspace_generation :: pos_integer()
  @type workspace_key :: {:code_action, pid()}
  @type selection_source :: {
          MingaEditor.State.Tab.id() | nil,
          MingaEditor.Window.id() | nil,
          pid() | nil
        }
  @type selection_origin :: %{
          required(:document) => DocumentContext.t(),
          required(:source) => selection_source(),
          required(:cursor) => position(),
          required(:sent_position) => %{String.t() => non_neg_integer()},
          required(:mode) => atom(),
          required(:visual) => {position(), Minga.Mode.VisualState.selection_type()} | nil,
          optional(:focus) => MingaEditor.Input.Ordered.focus_stamp(),
          optional(:fallback) => :lsp_only | :smart,
          optional(:admitted?) => boolean()
        }
  @type focus_fence :: %{
          focus: MingaEditor.Input.Ordered.focus_stamp(),
          mode: atom(),
          visual: {position(), Minga.Mode.VisualState.selection_type()} | nil,
          key_prefix: MingaEditor.Input.WhichKey.key_prefix()
        }
  @type attempt_scope :: :hover | :document_highlight | :call_hierarchy
  @type positioned_origin :: %{
          required(:client) => pid(),
          required(:buffer) => pid(),
          required(:identity) => TextSnapshot.identity(),
          required(:encoding) => Minga.LSP.PositionEncoding.encoding(),
          required(:tab_id) => MingaEditor.State.Tab.id() | nil,
          required(:cursor) => position(),
          optional(:admitted_context) => DocumentContext.t()
        }
  @type attempt_response ::
          {:hover, pid(), Minga.LSP.PositionEncoding.encoding()}
          | {:positioned_response, MingaEditor.State.LSP.positioned_response_kind(),
             positioned_origin()}
  @type request ::
          {:response, MingaEditor.State.LSP.current_origin_response_kind(), pid(), pid(),
           TextSnapshot.identity(), MingaEditor.State.Tab.id() | nil, position() | nil}
          | {:document_attempt, attempt_scope(), pid(), attempt_response()}
          | {:navigation, MingaEditor.State.LSP.navigation_kind(), DocumentContext.t(),
             MingaEditor.State.Tab.id() | nil, position(),
             MingaEditor.Input.Ordered.focus_stamp()}
          | {:prepare_rename, Minga.Mode.CommandState.rename_target(),
             Minga.LSP.PositionEncoding.encoding(), MingaEditor.State.Tab.id() | nil, position()}
          | {:selection_range, selection_origin()}
          | {:inlay_hint, pid(), pid(), TextSnapshot.identity(), MingaEditor.State.Tab.id() | nil,
             non_neg_integer(), pos_integer()}
          | {:completion_result, MingaEditor.CompletionTrigger.tracking_fact()}
          | {:completion_resolve, pid(), reference(), pid(), TextSnapshot.identity(), reference(),
             non_neg_integer(), Minga.Editing.Completion.Item.provider_id(),
             Minga.Editing.Completion.Item.id(), map()}
          | {:completion_result, MingaEditor.CompletionTrigger.response_role(), pid(), pid(),
             TextSnapshot.identity(), non_neg_integer(), position()}
          | {:completion_resolve, pid(), pid(), TextSnapshot.identity(), non_neg_integer(), map()}
          | {:signature_help, pid(), pid(), TextSnapshot.identity(), position()}
          | {:workspace_operation, :rename, MingaEditor.State.Operation.id(),
             MingaEditor.State.Tab.id() | nil, Minga.LSP.DocumentContext.t()}
          | {:workspace_response, :code_action, workspace_generation(),
             Minga.LSP.DocumentContext.t(), MingaEditor.State.Tab.id() | nil, position()}
          | {:format, FormatOperation.t()}

  @type t :: %__MODULE__{
          by_ref: %{reference() => request()},
          format_by_buffer: %{pid() => reference()},
          newest_formats: [reference()],
          focus_fences: %{reference() => focus_fence()},
          selection_ref: reference() | nil,
          workspace_admissions: %{workspace_key() => {workspace_generation(), reference() | nil}},
          document_attempts: %{attempt_scope() => reference()},
          next_workspace_generation: workspace_generation()
        }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  defguardp valid_cursor_guard(cursor)
            when is_tuple(cursor) and tuple_size(cursor) == 2 and is_integer(elem(cursor, 0)) and
                   elem(cursor, 0) >= 0 and is_integer(elem(cursor, 1)) and elem(cursor, 1) >= 0

  defguardp navigation_kind_guard(kind)
            when kind in [:definition, :peek_definition, :type_definition, :implementation] or
                   (is_tuple(kind) and tuple_size(kind) == 2 and elem(kind, 0) == :references and
                      is_integer(elem(kind, 1)) and elem(kind, 1) > 0)

  defguardp valid_text_identity_guard(path, version, sequence)
            when (is_binary(path) or is_nil(path)) and is_integer(version) and version >= 0 and
                   is_integer(sequence) and sequence >= 0

  @doc "Tracks one provider-owned completion result request by its full session identity."
  @spec track_completion_result(t(), MingaEditor.CompletionTrigger.tracking_fact()) ::
          {:ok, t()} | {:error, :duplicate_ref}
  def track_completion_result(
        %__MODULE__{} = pending,
        {ref, role, _provider_id, client, buffer, {path, version, sequence}, session_id, gen, pos} =
          fact
      )
      when is_reference(ref) and role in [:primary, :secondary] and is_pid(client) and
             is_pid(buffer) and valid_text_identity_guard(path, version, sequence) and
             is_integer(gen) and is_reference(session_id) and gen >= 0 and valid_cursor_guard(pos) do
    track_request(pending, ref, {:completion_result, fact})
  end

  @doc "Tracks a legacy completion request that predates stable session ownership."
  @spec track_completion_result(
          t(),
          reference(),
          MingaEditor.CompletionTrigger.response_role(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          non_neg_integer(),
          position()
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  def track_completion_result(
        pending,
        ref,
        role,
        client,
        buffer,
        {path, version, sequence} = snapshot,
        gen,
        pos
      )
      when valid_text_identity_guard(path, version, sequence) do
    track_request(pending, ref, {:completion_result, role, client, buffer, snapshot, gen, pos})
  end

  @doc "Tracks one lazy resolve request by its full session and item identity."
  @spec track_completion_resolve(t(), MingaEditor.State.LSP.resolve_tracking_fact()) ::
          {:ok, t()} | {:error, :duplicate_ref}
  def track_completion_resolve(
        %__MODULE__{} = pending,
        {ref, client, buffer, {path, version, sequence} = snapshot, session_id, gen, provider_id,
         item_id, raw_item}
      )
      when is_reference(ref) and is_pid(client) and is_pid(buffer) and
             valid_text_identity_guard(path, version, sequence) and is_integer(gen) and gen >= 0 and
             is_map(raw_item) do
    track_request(
      pending,
      ref,
      {:completion_resolve, client, ref, buffer, snapshot, session_id, gen, provider_id, item_id,
       raw_item}
    )
  end

  @doc "Tracks a legacy completion resolve request that predates stable item identity."
  @spec track_completion_resolve(
          t(),
          reference(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          non_neg_integer(),
          map()
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  def track_completion_resolve(pending, ref, client, buffer, snapshot, gen, raw_item) do
    track_request(pending, ref, {:completion_resolve, client, buffer, snapshot, gen, raw_item})
  end

  @spec track_signature_help(t(), reference(), pid(), pid(), TextSnapshot.identity(), position()) ::
          {:ok, t()} | {:error, :duplicate_ref}
  def track_signature_help(
        %__MODULE__{} = pending,
        ref,
        client,
        buffer,
        {path, version, sequence} = snapshot,
        cursor
      )
      when is_reference(ref) and is_pid(client) and is_pid(buffer) and
             valid_text_identity_guard(path, version, sequence) and valid_cursor_guard(cursor) do
    track_request(pending, ref, {:signature_help, client, buffer, snapshot, cursor})
  end

  @spec track_response(
          t(),
          reference(),
          MingaEditor.State.LSP.current_origin_response_kind(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          MingaEditor.State.Tab.id() | nil,
          position() | nil
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  def track_response(
        %__MODULE__{} = pending,
        ref,
        kind,
        client,
        buffer,
        {path, version, sequence} = snapshot,
        tab_id,
        nil
      )
      when is_reference(ref) and is_pid(client) and is_pid(buffer) and
             valid_text_identity_guard(path, version, sequence) and
             kind in [
               :document_symbol,
               :workspace_symbol,
               :code_lens,
               :code_lens_resolve
             ] and
             (is_nil(tab_id) or (is_integer(tab_id) and tab_id > 0)) do
    track_request(pending, ref, {:response, kind, client, buffer, snapshot, tab_id, nil})
  end

  @spec track_navigation(
          t(),
          reference(),
          MingaEditor.State.LSP.navigation_kind(),
          DocumentContext.t(),
          MingaEditor.State.Tab.id() | nil,
          position(),
          MingaEditor.Input.Ordered.focus_stamp()
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  def track_navigation(
        %__MODULE__{} = pending,
        ref,
        kind,
        %DocumentContext{} = context,
        tab_id,
        cursor,
        focus
      )
      when is_reference(ref) and navigation_kind_guard(kind) and
             (is_nil(tab_id) or (is_integer(tab_id) and tab_id > 0)) and
             valid_cursor_guard(cursor) do
    track_request(pending, ref, {:navigation, kind, context, tab_id, cursor, focus})
  end

  @spec track_prepare_rename(
          t(),
          reference(),
          Minga.Mode.CommandState.rename_target(),
          Minga.LSP.PositionEncoding.encoding(),
          MingaEditor.State.Tab.id() | nil,
          position(),
          focus_fence() | nil
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  def track_prepare_rename(pending, ref, target, encoding, tab_id, cursor, fence \\ nil) do
    track_request(pending, ref, {:prepare_rename, target, encoding, tab_id, cursor}, fence)
  end

  @doc "Tracks only the newest smart-selection request."
  @spec track_selection(t(), reference(), selection_origin()) ::
          {:ok, t()} | {:error, :duplicate_ref}
  def track_selection(%__MODULE__{} = pending, ref, origin) when is_reference(ref) do
    if Map.has_key?(pending.by_ref, ref) do
      {:error, :duplicate_ref}
    else
      pending = drop_selection(pending)
      request = {:selection_range, origin}
      {:ok, %{pending | by_ref: Map.put(pending.by_ref, ref, request), selection_ref: ref}}
    end
  end

  @doc "Returns the origin of the pending smart-selection request, if any."
  @spec selection_origin(t()) :: selection_origin() | nil
  def selection_origin(%__MODULE__{selection_ref: nil}), do: nil

  def selection_origin(%__MODULE__{selection_ref: ref, by_ref: by_ref}) do
    {:selection_range, origin} = Map.fetch!(by_ref, ref)
    origin
  end

  @doc "Retires the pending smart-selection request."
  @spec drop_selection(t()) :: t()
  def drop_selection(%__MODULE__{selection_ref: nil} = pending), do: pending

  def drop_selection(%__MODULE__{selection_ref: ref} = pending),
    do: %{pending | selection_ref: nil, by_ref: Map.delete(pending.by_ref, ref)}

  @spec track_workspace_response(
          t(),
          reference(),
          :code_action,
          Minga.LSP.DocumentContext.t(),
          MingaEditor.State.Tab.id() | nil,
          position(),
          focus_fence() | nil
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  def track_workspace_response(
        %__MODULE__{} = pending,
        ref,
        :code_action,
        context,
        tab_id,
        cursor,
        fence \\ nil
      )
      when is_reference(ref) and is_struct(context, Minga.LSP.DocumentContext) and
             (is_nil(tab_id) or (is_integer(tab_id) and tab_id > 0)) and
             valid_cursor_guard(cursor) do
    track_workspace_request(pending, ref, context, tab_id, cursor, fence)
  end

  @doc "Returns whether a workspace response generation is still current for its origin."
  @spec workspace_generation_current?(
          t(),
          :code_action,
          pid(),
          workspace_generation()
        ) :: boolean()
  def workspace_generation_current?(pending, :code_action, buffer, generation)
      when is_pid(buffer) and is_integer(generation) and generation > 0 do
    match?({^generation, _ref}, Map.get(pending.workspace_admissions, {:code_action, buffer}))
  end

  @spec track_inlay_hint(
          t(),
          reference(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          MingaEditor.State.Tab.id() | nil,
          non_neg_integer(),
          pos_integer()
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  def track_inlay_hint(
        %__MODULE__{} = pending,
        ref,
        client,
        buffer,
        {path, version, sequence} = snapshot,
        tab_id,
        viewport_top,
        viewport_rows
      )
      when is_reference(ref) and is_pid(client) and is_pid(buffer) and
             valid_text_identity_guard(path, version, sequence) and
             (is_nil(tab_id) or (is_integer(tab_id) and tab_id > 0)) and
             is_integer(viewport_top) and viewport_top >= 0 and is_integer(viewport_rows) and
             viewport_rows > 0 do
    track_request(
      pending,
      ref,
      {:inlay_hint, client, buffer, snapshot, tab_id, viewport_top, viewport_rows}
    )
  end

  @doc "Installs the newest attempt in its scope and returns any displaced worker."
  @spec track_document_attempt(t(), reference(), pid(), attempt_response()) :: {t(), pid() | nil}
  def track_document_attempt(%__MODULE__{} = pending, ref, worker, response)
      when is_reference(ref) and is_pid(worker) do
    scope = attempt_scope(response)
    {pending, replaced_worker} = drop_document_attempt(pending, scope)
    {:ok, pending} = track_request(pending, ref, {:document_attempt, scope, worker, response})

    {%{pending | document_attempts: Map.put(pending.document_attempts, scope, ref)},
     replaced_worker}
  end

  @spec attempt_scope(attempt_response()) :: attempt_scope()
  defp attempt_scope({:hover, _, _}), do: :hover
  defp attempt_scope({:positioned_response, :document_highlight, _}), do: :document_highlight
  defp attempt_scope({:positioned_response, _kind, _}), do: :call_hierarchy

  @spec drop_document_attempt(t(), attempt_scope()) :: {t(), pid() | nil}
  def drop_document_attempt(%__MODULE__{} = pending, scope) do
    case Map.fetch(pending.document_attempts, scope) do
      {:ok, ref} ->
        {:ok, {:document_attempt, ^scope, worker, _response}, pending} = take(pending, ref)
        {pending, worker}

      :error ->
        {pending, nil}
    end
  end

  @spec track_workspace_operation(
          t(),
          reference(),
          :rename,
          MingaEditor.State.Operation.id(),
          MingaEditor.State.Tab.id() | nil,
          Minga.LSP.DocumentContext.t()
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  def track_workspace_operation(
        %__MODULE__{} = pending,
        ref,
        :rename,
        operation_id,
        tab_id,
        context
      )
      when is_reference(ref) and is_integer(operation_id) and operation_id > 0 and
             (is_nil(tab_id) or (is_integer(tab_id) and tab_id > 0)) and
             is_struct(context, Minga.LSP.DocumentContext) do
    track_request(pending, ref, {:workspace_operation, :rename, operation_id, tab_id, context})
  end

  @spec track_format(t(), FormatOperation.t()) ::
          {:ok, t()} | {:error, :duplicate_ref | :buffer_busy}
  def track_format(%__MODULE__{} = pending, %FormatOperation{} = operation) do
    track_format_ref(Map.fetch(pending.by_ref, operation.ref), pending, operation)
  end

  @spec take(t(), reference()) :: {:ok, request(), t()} | :error
  def take(%__MODULE__{} = pending, ref) when is_reference(ref) do
    case take_with_fence(pending, ref) do
      {:ok, request, _fence, next_pending} -> {:ok, request, next_pending}
      :error -> :error
    end
  end

  @doc "Takes a tracked request together with its captured focus fence, if any."
  @spec take_with_fence(t(), reference()) :: {:ok, request(), focus_fence() | nil, t()} | :error
  def take_with_fence(%__MODULE__{} = pending, ref) when is_reference(ref) do
    {fence, focus_fences} = Map.pop(pending.focus_fences, ref)
    pending = %{pending | focus_fences: focus_fences}

    case Map.pop(pending.by_ref, ref) do
      {nil, _by_ref} ->
        :error

      {{:format, %FormatOperation{} = operation} = request, by_ref} ->
        {:ok, request, fence, drop_format_indexes(%{pending | by_ref: by_ref}, operation, ref)}

      {{:workspace_response, :code_action, generation, %{buffer: buffer}, _tab, _cursor} = request,
       by_ref} ->
        key = {:code_action, buffer}
        admissions = Map.put(pending.workspace_admissions, key, {generation, nil})
        {:ok, request, fence, %{pending | by_ref: by_ref, workspace_admissions: admissions}}

      {{:selection_range, _origin} = request, by_ref} ->
        {:ok, request, fence, %{pending | by_ref: by_ref, selection_ref: nil}}

      {{:document_attempt, scope, _worker, _response} = request, by_ref} ->
        attempts = Map.delete(pending.document_attempts, scope)
        {:ok, request, fence, %{pending | by_ref: by_ref, document_attempts: attempts}}

      {request, by_ref} ->
        {:ok, request, fence, %{pending | by_ref: by_ref}}
    end
  end

  @doc "Updates a pending admitted request's producing document context preserving open targets."
  @spec update_admitted_context(t(), reference(), DocumentContext.t()) :: t()
  def update_admitted_context(%__MODULE__{} = pending, ref, %DocumentContext{} = context)
      when is_reference(ref) do
    case Map.fetch(pending.by_ref, ref) do
      {:ok, {:workspace_response, :code_action, gen, old_context, tab_id, cursor}} ->
        updated = %{context | open_targets: old_context.open_targets}

        %{
          pending
          | by_ref:
              Map.put(
                pending.by_ref,
                ref,
                {:workspace_response, :code_action, gen, updated, tab_id, cursor}
              )
        }

      {:ok, {:workspace_operation, :rename, op_id, tab_id, old_context}} ->
        updated = %{context | open_targets: old_context.open_targets}

        %{
          pending
          | by_ref:
              Map.put(
                pending.by_ref,
                ref,
                {:workspace_operation, :rename, op_id, tab_id, updated}
              )
        }

      {:ok, {:selection_range, origin}} ->
        %{
          pending
          | by_ref:
              Map.put(
                pending.by_ref,
                ref,
                {:selection_range, Map.merge(origin, %{document: context, admitted?: true})}
              )
        }

      {:ok, {:navigation, kind, _origin, tab_id, cursor, focus}} ->
        request = {:navigation, kind, context, tab_id, cursor, focus}
        %{pending | by_ref: Map.put(pending.by_ref, ref, request)}

      {:ok, {:document_attempt, scope, worker, {:positioned_response, kind, origin}}} ->
        response = {:positioned_response, kind, Map.put(origin, :admitted_context, context)}
        request = {:document_attempt, scope, worker, response}
        %{pending | by_ref: Map.put(pending.by_ref, ref, request)}

      {:ok, {:format, operation}} ->
        operation = FormatOperation.admit(operation, context)
        %{pending | by_ref: Map.put(pending.by_ref, ref, {:format, operation})}

      _other ->
        pending
    end
  end

  @spec take_operations_for_tab(t(), MingaEditor.State.Tab.id()) :: {[request()], t()}
  def take_operations_for_tab(%__MODULE__{} = pending, tab_id)
      when is_integer(tab_id) and tab_id > 0 do
    {requests, by_ref} =
      Enum.reduce(pending.by_ref, {[], pending.by_ref}, fn
        {ref, {:navigation, {:references, _}, _, ^tab_id, _, _} = request}, {requests, by_ref} ->
          {[request | requests], Map.delete(by_ref, ref)}

        {ref, {:workspace_operation, _kind, _operation_id, ^tab_id, _context} = request},
        {requests, by_ref} ->
          {[request | requests], Map.delete(by_ref, ref)}

        _entry, acc ->
          acc
      end)

    {Enum.reverse(requests),
     %{pending | by_ref: by_ref, focus_fences: Map.take(pending.focus_fences, Map.keys(by_ref))}}
  end

  @spec drop_completion_requests(t()) :: t()
  def drop_completion_requests(%__MODULE__{} = pending) do
    by_ref =
      Map.reject(pending.by_ref, fn
        {_ref, {:completion_result, _fact}} ->
          true

        {_map_ref,
         {:completion_resolve, _client, _request_ref, _buffer, _version, _session, _gen,
          _provider, _item, _raw_item}} ->
          true

        {_ref, {:completion_result, _role, _client, _buffer, _version, _gen, _pos}} ->
          true

        {_ref, {:completion_resolve, _client, _buffer, _version, _gen, _raw_item}} ->
          true

        {_ref, _request} ->
          false
      end)

    %{pending | by_ref: by_ref}
  end

  @doc "Drops pending buffer-bound requests and workspace generation state for a retired buffer."
  @spec retire_buffer(t(), pid()) :: t()
  def retire_buffer(%__MODULE__{} = pending, buffer) when is_pid(buffer),
    do: elem(take_buffer(pending, buffer), 1)

  @doc "Takes and drops pending buffer-bound requests and workspace generation state for a retired buffer."
  @spec take_buffer(t(), pid()) :: {[{reference(), request()}], t()}
  def take_buffer(%__MODULE__{} = pending, buffer) when is_pid(buffer) do
    selection_ref =
      case selection_origin(pending) do
        %{document: %{buffer: ^buffer}} -> nil
        _other -> pending.selection_ref
      end

    {admission, admissions} = Map.pop(pending.workspace_admissions, {:code_action, buffer})
    {_format_ref, format_by_buffer} = Map.pop(pending.format_by_buffer, buffer)

    newest_formats =
      Enum.reject(pending.newest_formats, fn ref ->
        match?(
          {:ok, {:format, %FormatOperation{buffer: ^buffer}}},
          Map.fetch(pending.by_ref, ref)
        )
      end)

    {retired, by_ref} =
      Enum.reduce(pending.by_ref, {[], pending.by_ref}, fn {ref, request}, {retired, remaining} ->
        if workspace_admission_ref?(admission, ref) or request_for_buffer?(request, buffer) do
          {[{ref, request} | retired], Map.delete(remaining, ref)}
        else
          {retired, remaining}
        end
      end)

    refs = Map.keys(by_ref)

    attempts =
      Map.filter(pending.document_attempts, fn {_scope, ref} -> Map.has_key?(by_ref, ref) end)

    updated = %{
      pending
      | by_ref: by_ref,
        format_by_buffer: format_by_buffer,
        newest_formats: newest_formats,
        workspace_admissions: admissions,
        focus_fences: Map.take(pending.focus_fences, refs),
        document_attempts: attempts,
        selection_ref: selection_ref
    }

    {Enum.reverse(retired), updated}
  end

  @spec workspace_admission_ref?({workspace_generation(), reference() | nil} | nil, reference()) ::
          boolean()
  defp workspace_admission_ref?({_generation, ref}, ref) when is_reference(ref), do: true
  defp workspace_admission_ref?(_admission, _ref), do: false

  defp request_for_buffer?({:response, _kind, _client, buffer, _snapshot, _tab, _cursor}, buffer),
    do: true

  defp request_for_buffer?(
         {:navigation, _kind, %{buffer: buffer}, _tab, _cursor, _focus},
         buffer
       ),
       do: true

  defp request_for_buffer?({:selection_range, %{document: %{buffer: buffer}}}, buffer), do: true

  defp request_for_buffer?(
         {:inlay_hint, _client, buffer, _snapshot, _tab, _top, _rows},
         buffer
       ),
       do: true

  defp request_for_buffer?(
         {:completion_result, {_ref, _role, _pid, _client, buffer, _snap, _sid, _gen, _pos}},
         buffer
       ),
       do: true

  defp request_for_buffer?(
         {:completion_result, _role, _client, buffer, _ver, _gen, _pos},
         buffer
       ),
       do: true

  defp request_for_buffer?(
         {:completion_resolve, _client, _ref, buffer, _snap, _sid, _gen, _prov, _id, _raw},
         buffer
       ),
       do: true

  defp request_for_buffer?({:completion_resolve, _client, buffer, _snap, _gen, _raw}, buffer),
    do: true

  defp request_for_buffer?({:signature_help, _client, buffer, _snap, _pos}, buffer), do: true

  defp request_for_buffer?(
         {:document_attempt, _, _, {:positioned_response, _, %{buffer: buffer}}},
         buffer
       ),
       do: true

  defp request_for_buffer?(
         {:workspace_operation, _kind, _op_id, _tab, %{buffer: buffer}},
         buffer
       ),
       do: true

  defp request_for_buffer?(
         {:workspace_response, _kind, _gen, %{buffer: buffer}, _tab, _cursor},
         buffer
       ),
       do: true

  defp request_for_buffer?(
         {:prepare_rename, %{buffer: buffer}, _encoding, _tab, _cursor},
         buffer
       ),
       do: true

  defp request_for_buffer?({:format, %FormatOperation{buffer: buffer}}, buffer), do: true

  defp request_for_buffer?(_request, _buffer), do: false

  @spec fetch(t(), reference()) :: {:ok, request()} | :error
  def fetch(%__MODULE__{} = pending, ref) when is_reference(ref),
    do: Map.fetch(pending.by_ref, ref)

  @spec fetch_format(t(), reference()) :: {:ok, FormatOperation.t()} | :error
  def fetch_format(%__MODULE__{} = pending, ref) when is_reference(ref) do
    case Map.fetch(pending.by_ref, ref) do
      {:ok, {:format, operation}} -> {:ok, operation}
      _ -> :error
    end
  end

  @spec format_for_buffer(t(), pid()) :: FormatOperation.t() | nil
  def format_for_buffer(%__MODULE__{} = pending, buffer) when is_pid(buffer) do
    with {:ok, ref} <- Map.fetch(pending.format_by_buffer, buffer),
         {:ok, operation} <- fetch_format(pending, ref) do
      operation
    else
      _ -> nil
    end
  end

  @spec newest_format(t()) :: FormatOperation.t() | nil
  def newest_format(%__MODULE__{newest_formats: [ref | _]} = pending) do
    case fetch_format(pending, ref) do
      {:ok, operation} -> operation
      :error -> nil
    end
  end

  def newest_format(%__MODULE__{}), do: nil

  @spec drop_format(t(), reference()) :: t()
  def drop_format(%__MODULE__{} = pending, ref) when is_reference(ref) do
    case Map.pop(pending.by_ref, ref) do
      {{:format, %FormatOperation{} = operation}, by_ref} ->
        drop_format_indexes(%{pending | by_ref: by_ref}, operation, ref)

      _ ->
        pending
    end
  end

  @doc "Takes and removes every pending format operation owned by a native quit request."
  @spec take_application_quit_formats(t(), non_neg_integer()) :: {[FormatOperation.t()], t()}
  def take_application_quit_formats(%__MODULE__{} = pending, request_id)
      when is_integer(request_id) do
    matching_refs =
      for {ref,
           {:format,
            %FormatOperation{
              continuation:
                {:save_after_format, _, _, {:quit_save, {:application, ^request_id}, _, _}}
            }}} <- pending.by_ref do
        ref
      end

    Enum.reduce(matching_refs, {[], pending}, fn ref, {ops, acc} ->
      case take(acc, ref) do
        {:ok, {:format, op}, next} -> {[op | ops], next}
        :error -> {ops, acc}
      end
    end)
  end

  @spec format_active?(t(), reference()) :: boolean()
  def format_active?(%__MODULE__{} = pending, ref) when is_reference(ref),
    do: match?({:ok, %FormatOperation{}}, fetch_format(pending, ref))

  defp track_request(%__MODULE__{} = pending, ref, request, fence \\ nil) do
    if Map.has_key?(pending.by_ref, ref) do
      {:error, :duplicate_ref}
    else
      focus_fences =
        if fence, do: Map.put(pending.focus_fences, ref, fence), else: pending.focus_fences

      {:ok,
       %{pending | by_ref: Map.put(pending.by_ref, ref, request), focus_fences: focus_fences}}
    end
  end

  @spec track_workspace_request(
          t(),
          reference(),
          Minga.LSP.DocumentContext.t(),
          MingaEditor.State.Tab.id() | nil,
          position(),
          focus_fence() | nil
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  defp track_workspace_request(pending, ref, context, tab_id, cursor, fence) do
    if Map.has_key?(pending.by_ref, ref) do
      {:error, :duplicate_ref}
    else
      generation = pending.next_workspace_generation
      key = {:code_action, context.buffer}
      admission = Map.get(pending.workspace_admissions, key)
      by_ref = drop_workspace_ref(pending.by_ref, admission)
      focus_fences = drop_workspace_ref(pending.focus_fences, admission)

      focus_fences =
        if fence, do: Map.put(focus_fences, ref, fence), else: focus_fences

      request =
        {:workspace_response, :code_action, generation, context, tab_id, cursor}

      {:ok,
       %{
         pending
         | by_ref: Map.put(by_ref, ref, request),
           workspace_admissions: Map.put(pending.workspace_admissions, key, {generation, ref}),
           focus_fences: focus_fences,
           next_workspace_generation: generation + 1
       }}
    end
  end

  @spec drop_workspace_ref(
          %{reference() => term()},
          {workspace_generation(), reference() | nil} | nil
        ) :: %{reference() => term()}
  defp drop_workspace_ref(map, {_generation, ref}) when is_reference(ref),
    do: Map.delete(map, ref)

  defp drop_workspace_ref(map, _no_pending_ref), do: map

  defp track_format_ref({:ok, _request}, %__MODULE__{}, %FormatOperation{}),
    do: {:error, :duplicate_ref}

  defp track_format_ref(:error, %__MODULE__{} = pending, %FormatOperation{} = operation) do
    track_format_buffer(Map.fetch(pending.format_by_buffer, operation.buffer), pending, operation)
  end

  defp track_format_buffer({:ok, _ref}, %__MODULE__{}, %FormatOperation{}),
    do: {:error, :buffer_busy}

  defp track_format_buffer(:error, %__MODULE__{} = pending, %FormatOperation{} = operation) do
    {:ok,
     %__MODULE__{
       pending
       | by_ref: Map.put(pending.by_ref, operation.ref, {:format, operation}),
         format_by_buffer: Map.put(pending.format_by_buffer, operation.buffer, operation.ref),
         newest_formats: [operation.ref | pending.newest_formats]
     }}
  end

  defp drop_format_indexes(%__MODULE__{} = pending, %FormatOperation{} = operation, ref) do
    %__MODULE__{
      pending
      | format_by_buffer: Map.delete(pending.format_by_buffer, operation.buffer),
        newest_formats: List.delete(pending.newest_formats, ref)
    }
  end
end
