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
          document: Minga.LSP.DocumentContext.t(),
          source: selection_source(),
          cursor: position(),
          sent_position: %{String.t() => non_neg_integer()},
          mode: atom(),
          visual: {position(), Minga.Mode.VisualState.selection_type()} | nil
        }
  @type attempt_scope :: :hover | :document_highlight | :call_hierarchy
  @type positioned_origin :: %{
          client: pid(),
          buffer: pid(),
          identity: TextSnapshot.identity(),
          encoding: Minga.LSP.PositionEncoding.encoding(),
          tab_id: MingaEditor.State.Tab.id() | nil,
          cursor: position()
        }
  @type attempt_response ::
          {:hover, pid(), Minga.LSP.PositionEncoding.encoding()}
          | {:positioned_response, MingaEditor.State.LSP.positioned_response_kind(),
             positioned_origin()}
  @type request ::
          {:response, MingaEditor.State.LSP.current_origin_response_kind(), pid(), pid(),
           non_neg_integer(), MingaEditor.State.Tab.id() | nil, position() | nil}
          | {:document_attempt, attempt_scope(), pid(), attempt_response()}
          | {:navigation, MingaEditor.State.LSP.navigation_kind(), DocumentContext.t(),
             MingaEditor.State.Tab.id() | nil, position(),
             MingaEditor.Input.Ordered.focus_stamp()}
          | {:prepare_rename, Minga.Mode.CommandState.rename_target(),
             Minga.LSP.PositionEncoding.encoding(), MingaEditor.State.Tab.id() | nil, position()}
          | {:selection_range, selection_origin()}
          | {:inlay_hint, pid(), pid(), non_neg_integer(), MingaEditor.State.Tab.id() | nil,
             non_neg_integer(), pos_integer()}
          | {:completion_result, MingaEditor.CompletionTrigger.tracking_fact()}
          | {:completion_resolve, pid(), reference(), pid(), TextSnapshot.identity(), reference(),
             non_neg_integer(), Minga.Editing.Completion.Item.provider_id(),
             Minga.Editing.Completion.Item.id(), map()}
          | {:completion_result, MingaEditor.CompletionTrigger.response_role(), pid(), pid(),
             non_neg_integer(), non_neg_integer(), position()}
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
          non_neg_integer(),
          non_neg_integer(),
          position()
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  def track_completion_result(pending, ref, role, client, buffer, version, gen, pos) do
    track_request(pending, ref, {:completion_result, role, client, buffer, version, gen, pos})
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
          non_neg_integer(),
          MingaEditor.State.Tab.id() | nil,
          {non_neg_integer(), non_neg_integer()} | nil
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  def track_response(%__MODULE__{} = pending, ref, kind, client, buffer, version, tab_id, nil)
      when is_reference(ref) and is_pid(client) and is_pid(buffer) and is_integer(version) and
             kind in [
               :document_symbol,
               :workspace_symbol,
               :code_lens,
               :code_lens_resolve
             ] and
             version >= 0 and (is_nil(tab_id) or (is_integer(tab_id) and tab_id > 0)) do
    track_request(pending, ref, {:response, kind, client, buffer, version, tab_id, nil})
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
          position()
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  def track_prepare_rename(pending, ref, target, encoding, tab_id, cursor) do
    track_request(pending, ref, {:prepare_rename, target, encoding, tab_id, cursor})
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
          position()
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  def track_workspace_response(
        %__MODULE__{} = pending,
        ref,
        :code_action,
        context,
        tab_id,
        cursor
      )
      when is_reference(ref) and is_struct(context, Minga.LSP.DocumentContext) and
             (is_nil(tab_id) or (is_integer(tab_id) and tab_id > 0)) and
             valid_cursor_guard(cursor) do
    track_workspace_request(pending, ref, context, tab_id, cursor)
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
          non_neg_integer(),
          MingaEditor.State.Tab.id() | nil,
          non_neg_integer(),
          pos_integer()
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  def track_inlay_hint(
        %__MODULE__{} = pending,
        ref,
        client,
        buffer,
        version,
        tab_id,
        viewport_top,
        viewport_rows
      )
      when is_reference(ref) and is_pid(client) and is_pid(buffer) and is_integer(version) and
             version >= 0 and (is_nil(tab_id) or (is_integer(tab_id) and tab_id > 0)) and
             is_integer(viewport_top) and viewport_top >= 0 and is_integer(viewport_rows) and
             viewport_rows > 0 do
    track_request(
      pending,
      ref,
      {:inlay_hint, client, buffer, version, tab_id, viewport_top, viewport_rows}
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
    case Map.pop(pending.by_ref, ref) do
      {nil, _by_ref} ->
        :error

      {{:format, %FormatOperation{} = operation} = request, by_ref} ->
        {:ok, request, drop_format_indexes(%{pending | by_ref: by_ref}, operation, ref)}

      {{:workspace_response, :code_action, generation, %{buffer: buffer}, _tab, _cursor} = request,
       by_ref} ->
        key = {:code_action, buffer}
        admissions = Map.put(pending.workspace_admissions, key, {generation, nil})
        {:ok, request, %{pending | by_ref: by_ref, workspace_admissions: admissions}}

      {{:selection_range, _origin} = request, by_ref} ->
        {:ok, request, %{pending | by_ref: by_ref, selection_ref: nil}}

      {{:document_attempt, scope, _worker, _response} = request, by_ref} ->
        attempts = Map.delete(pending.document_attempts, scope)
        {:ok, request, %{pending | by_ref: by_ref, document_attempts: attempts}}

      {request, by_ref} ->
        {:ok, request, %{pending | by_ref: by_ref}}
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

    {Enum.reverse(requests), %{pending | by_ref: by_ref}}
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

  @doc "Drops pending workspace responses and generation state for a retired buffer."
  @spec retire_buffer(t(), pid()) :: t()
  def retire_buffer(%__MODULE__{} = pending, buffer) when is_pid(buffer) do
    pending =
      case selection_origin(pending) do
        %{document: %{buffer: ^buffer}} -> drop_selection(pending)
        _other -> pending
      end

    {admission, admissions} = Map.pop(pending.workspace_admissions, {:code_action, buffer})
    by_ref = drop_workspace_ref(pending.by_ref, admission)

    %{pending | by_ref: by_ref, workspace_admissions: admissions}
  end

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

  @spec format_active?(t(), reference()) :: boolean()
  def format_active?(%__MODULE__{} = pending, ref) when is_reference(ref),
    do: match?({:ok, %FormatOperation{}}, fetch_format(pending, ref))

  defp track_request(%__MODULE__{} = pending, ref, request) do
    if Map.has_key?(pending.by_ref, ref),
      do: {:error, :duplicate_ref},
      else: {:ok, %{pending | by_ref: Map.put(pending.by_ref, ref, request)}}
  end

  @spec track_workspace_request(
          t(),
          reference(),
          Minga.LSP.DocumentContext.t(),
          MingaEditor.State.Tab.id() | nil,
          position()
        ) :: {:ok, t()} | {:error, :duplicate_ref}
  defp track_workspace_request(pending, ref, context, tab_id, cursor) do
    if Map.has_key?(pending.by_ref, ref) do
      {:error, :duplicate_ref}
    else
      generation = pending.next_workspace_generation
      key = {:code_action, context.buffer}
      by_ref = drop_workspace_ref(pending.by_ref, Map.get(pending.workspace_admissions, key))

      request =
        {:workspace_response, :code_action, generation, context, tab_id, cursor}

      {:ok,
       %{
         pending
         | by_ref: Map.put(by_ref, ref, request),
           workspace_admissions: Map.put(pending.workspace_admissions, key, {generation, ref}),
           next_workspace_generation: generation + 1
       }}
    end
  end

  @spec drop_workspace_ref(
          %{reference() => request()},
          {workspace_generation(), reference() | nil} | nil
        ) :: %{reference() => request()}
  defp drop_workspace_ref(by_ref, {_generation, ref}) when is_reference(ref),
    do: Map.delete(by_ref, ref)

  defp drop_workspace_ref(by_ref, _no_pending_ref), do: by_ref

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
