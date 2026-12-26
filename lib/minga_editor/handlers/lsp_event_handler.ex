defmodule MingaEditor.Handlers.LspEventHandler do
  @moduledoc """
  Owns Editor-side LSP, completion, and formatting response actions.

  `dispatch/2` applies tracked state and then renders in handler order. Request
  references, operation ids, tab ids, and formatting refs reject stale replies
  before mutation. LSP clients and format workers retain their existing OTP
  supervision; debounce timers are created by the Editor-side request owners
  and received here by the same Editor process. Timeouts cancel the tracked
  format operation, unknown replies are ignored or logged, and terminal
  rendering happens only after response handling completes.
  """

  alias Minga.Buffer
  alias Minga.Buffer.CursorContext
  alias Minga.Buffer.TextSnapshot
  alias Minga.LSP.Client
  alias Minga.LSP.Client.Metadata
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.SyncServer
  alias MingaEditor.CompletionHandling
  alias MingaEditor.CompletionTrigger
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Input.Ordered
  alias MingaEditor.MessageLog
  alias MingaEditor.LSP.FormatLifecycle
  alias MingaEditor.LspActions
  alias MingaEditor.SemanticTokenSync
  alias MingaEditor.Shell.Traditional.CodeHoverWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.OperationFeedback

  @typedoc "Effects that the LSP event handler may return."
  @type lsp_effect :: :render_now

  defguardp admission_rejection?(reason)
            when reason in [
                   :no_file_path,
                   :client_not_ready,
                   :client_unavailable,
                   :client_replaced,
                   :stale_document,
                   :document_replaced,
                   :unknown_document,
                   :sync_unavailable,
                   :sync_timeout
                 ] or (is_tuple(reason) and elem(reason, 0) == :client_exited)

  @doc "Applies one LSP/completion message and its focused render action."
  @spec dispatch(EditorState.t(), term()) :: EditorState.t()
  def dispatch(%EditorState{} = state, message) do
    {state, effects} = handle(state, message)
    apply_effects(state, effects)
  end

  @doc "Consumes the exact admission before an ordered navigation can resume."
  @spec complete_navigation(EditorState.t(), reference(), term()) ::
          {:resume | :abort, EditorState.t()}
  def complete_navigation(state, ref, result) do
    {worker, lsp} = LSPState.take_async_worker(state.lsp, ref)
    if is_pid(worker), do: SyncServer.cancel_document_request(worker)

    case LSPState.take_pending_request(lsp, ref) do
      {:ok, {:navigation, _, _, _, _, _} = request, lsp} ->
        {outcome, state} = resolve_navigation(request, %{state | lsp: lsp}, result)
        {outcome, apply_effects(state, [:render_now])}

      :error ->
        {:abort, %{state | lsp: lsp}}
    end
  end

  @doc "Retires the exact navigation request before releasing the input stream."
  @spec abandon_navigation(EditorState.t(), reference(), Ordered.abandon_reason()) ::
          EditorState.t()
  def abandon_navigation(state, ref, reason) do
    {worker, lsp} = LSPState.take_async_worker(state.lsp, ref)

    case LSPState.take_pending_request(lsp, ref) do
      {:ok, {:navigation, kind, context, _, _, _}, lsp} ->
        if is_pid(worker) and Process.alive?(worker) do
          SyncServer.cancel_document_request(worker)
        else
          Client.cancel_request(context.client, ref)
        end

        state = retire_navigation(%{state | lsp: lsp}, kind, reason)
        apply_effects(state, [:render_now])

      :error ->
        if is_pid(worker), do: SyncServer.cancel_document_request(worker)
        %{state | lsp: lsp}
    end
  end

  @doc "Consumes the exact admission before an ordered LSP smart selection can resume."
  @spec complete_selection(EditorState.t(), reference(), term()) ::
          {:resume | :abort, EditorState.t()}
  def complete_selection(state, ref, result) do
    {worker, lsp} = LSPState.take_async_worker(state.lsp, ref)
    if is_pid(worker), do: SyncServer.cancel_document_request(worker)

    case LSPState.take_pending_request(lsp, ref) do
      {:ok, {:selection_range, origin}, lsp} ->
        state = %{state | lsp: lsp}

        {outcome, state} = LspActions.settle_selection_range(state, result, origin)
        {outcome, apply_effects(state, [:render_now])}

      :error ->
        {:abort, %{state | lsp: lsp}}
    end
  end

  @doc "Retires the exact smart-selection request before releasing the input stream."
  @spec abandon_selection(EditorState.t(), reference(), Ordered.abandon_reason()) ::
          EditorState.t()
  def abandon_selection(state, ref, reason) do
    {worker, lsp} = LSPState.take_async_worker(state.lsp, ref)

    case LSPState.take_pending_request(lsp, ref) do
      {:ok, {:selection_range, origin}, lsp} ->
        if is_pid(worker) and Process.alive?(worker) do
          SyncServer.cancel_document_request(worker)
        else
          Client.cancel_request(origin.document.client, ref)
        end

        state =
          if reason == :timeout do
            NoticeWorkflow.publish_failure(
              %{state | lsp: lsp},
              "Selection range request timed out"
            )
          else
            %{state | lsp: lsp}
          end

        apply_effects(state, [:render_now])

      :error ->
        if is_pid(worker), do: SyncServer.cancel_document_request(worker)
        %{state | lsp: lsp}
    end
  end

  @doc """
  Dispatches an LSP or completion event to the appropriate handler.

  Returns `{state, effects}` where effects encode Editor-owned side effects such as rendering.
  """
  @spec handle(EditorState.t(), term()) :: {EditorState.t(), [lsp_effect()]}

  def handle(
        %{shell_runtime: %{state: %ShellState{}}} = state,
        {:timeout, timer, :completion_debounce}
      ) do
    if completion_event_admitted?(state) do
      {new_bridge, facts} =
        CompletionTrigger.flush_debounce(
          state
          |> MingaEditor.Shell.Traditional.ModalWorkflow.completion_trigger()
          |> CompletionTrigger.with_sync(state.lsp.sync_table, state.lsp.sync_server),
          timer
        )

      state =
        state
        |> MingaEditor.Shell.Traditional.ModalWorkflow.put_completion_trigger(new_bridge)
        |> CompletionHandling.install_completion_tracking(facts)

      {state, []}
    else
      {CompletionHandling.dismiss(state), []}
    end
  end

  def handle(state, {:timeout, _timer, :completion_debounce}), do: {state, []}

  def handle(state, {:lsp_document_admitted, ref, %DocumentContext{} = context}) do
    {%{state | lsp: LSPState.update_admitted_context(state.lsp, ref, context)}, []}
  end

  def handle(state, {:lsp_response, ref, result}) do
    {worker, lsp} = LSPState.take_async_worker(state.lsp, ref)
    if is_pid(worker), do: SyncServer.cancel_document_request(worker)

    case LSPState.take_pending_request_with_fence(lsp, ref) do
      {:ok, {:document_attempt, :hover, _worker, {:hover, client, encoding}}, _fence, lsp} ->
        {CodeHoverWorkflow.finish(%{state | lsp: lsp}, ref, client, encoding, result),
         [:render_now]}

      {:ok, request, fence, lsp} ->
        state = %{state | lsp: lsp}
        {dispatch_pending_response(request, state, result, fence), [:render_now]}

      :error ->
        semantic_or_unknown_response(%{state | lsp: lsp}, ref, result)
    end
  end

  # Converted semantic tokens are what a frame shows; an answer still being converted, or dropped, shows nothing.
  def handle(state, {:buffer_lines, {:semantic_tokens, ref}, result}) do
    case SemanticTokenSync.handle_lines(state, ref, result) do
      {:installed, state} -> {state, [:render_now]}
      {:dropped, state} -> {state, []}
    end
  end

  def handle(state, :inlay_hint_scroll_debounce) do
    state = %{state | lsp: (&LSPState.clear_inlay_hint_timer/1).(state.lsp)}
    {LspActions.inlay_hints(state), []}
  end

  def handle(state, :document_highlight_debounce) do
    state = %{state | lsp: (&LSPState.clear_highlight_timer/1).(state.lsp)}
    {LspActions.document_highlight(state), []}
  end

  def handle(
        %{shell_runtime: %{state: %ShellState{}}} = state,
        {:completion_resolve, session_id, gen, provider_id, item_id}
      ) do
    if completion_event_admitted?(state) and
         ModalOverlay.match(state.shell_runtime.state.modal, :completion) do
      {CompletionHandling.flush_resolve(state, session_id, gen, provider_id, item_id), []}
    else
      {state, []}
    end
  end

  def handle(state, {:completion_resolve, _session_id, _gen, _provider_id, _item_id}),
    do: {state, []}

  def handle(
        %{shell_runtime: %{state: %ShellState{}}} = state,
        {:completion_resolve, gen, raw_item}
      ) do
    if completion_event_admitted?(state) and
         ModalOverlay.match(state.shell_runtime.state.modal, :completion) do
      {CompletionHandling.flush_resolve(state, gen, raw_item), []}
    else
      {state, []}
    end
  end

  def handle(state, {:completion_resolve, _gen, _raw_item}), do: {state, []}

  def handle(state, :request_code_lens_and_inlay_hints) do
    state = LspActions.code_lens(state)
    {LspActions.inlay_hints(state), []}
  end

  def handle(state, {:lsp_format_spinner, ref}) do
    if LSPState.format_active?(state.lsp, ref) do
      {NoticeWorkflow.publish(state, "Formatting…"), [:render_now]}
    else
      {state, []}
    end
  end

  def handle(state, {:lsp_format_cancellable, ref}) do
    if LSPState.format_active?(state.lsp, ref) do
      {NoticeWorkflow.publish(state, "Formatting… [Esc to cancel]"), [:render_now]}
    else
      {state, []}
    end
  end

  def handle(state, {:lsp_format_timeout, ref}) do
    case LSPState.fetch_format(state.lsp, ref) do
      :error ->
        {state, []}

      {:ok, operation} ->
        {worker, lsp} = LSPState.take_async_worker(state.lsp, ref)
        if is_pid(worker), do: SyncServer.cancel_document_request(worker)
        state = %{state | lsp: LSPState.drop_format(lsp, ref)}
        FormatLifecycle.cancel(operation)
        timeout_current_format(state, operation)
    end
  end

  def handle(state, _msg), do: {state, []}

  @spec timeout_current_format(EditorState.t(), MingaEditor.State.LSP.FormatOperation.t()) ::
          {EditorState.t(), [lsp_effect()]}
  defp timeout_current_format(state, operation) do
    if BufferManagement.format_continuation_current?(state, operation.continuation) do
      state =
        if operation.admitted? do
          state
          |> NoticeWorkflow.publish("Format timed out [r to retry]")
          |> continue_format_save(operation, {:failed, :timeout})
        else
          reject_format(state, operation, :timeout)
        end

      {state, [:render_now]}
    else
      {state, []}
    end
  end

  @spec completion_event_admitted?(EditorState.t()) :: boolean()
  defp completion_event_admitted?(
         %{
           session: %{pending_quit: pq},
           shell_runtime: %{state: %ShellState{modal: modal}}
         } = state
       ) do
    tag = ModalOverlay.tag(modal)

    origin_ok? =
      tag == :none or
        MingaEditor.Shell.Traditional.ModalWorkflow.completion_origin_matches?(state)

    is_nil(pq) and Minga.Editing.inserting?(state) and
      tag in [:none, :completion] and origin_ok?
  end

  @spec apply_effects(EditorState.t(), [lsp_effect()]) :: EditorState.t()
  defp apply_effects(state, []), do: state

  defp apply_effects(state, [:render_now | rest]) do
    state = MingaEditor.Renderer.render_or_async(state)
    apply_effects(state, rest)
  end

  @spec dispatch_pending_response(
          LSPState.pending_request(),
          EditorState.t(),
          term(),
          LSPState.focus_fence() | nil
        ) :: EditorState.t()
  defp dispatch_pending_response(
         {:workspace_response, :code_action, generation, context, tab_id, _cursor} = _request,
         state,
         {:error, reason},
         fence
       )
       when admission_rejection?(reason) do
    active_tab = MingaEditor.Shell.Runtime.active_tab(state.shell_runtime)

    if tab_id == if(active_tab, do: active_tab.id) and
         LSPState.workspace_generation_current?(
           state.lsp,
           :code_action,
           context.buffer,
           generation
         ) and
         state.workspace.buffers.active == context.buffer and
         LspActions.focus_fence_current?(state, fence) do
      NoticeWorkflow.publish(state, LspActions.document_rejection_message(:code_action, reason))
    else
      state
    end
  end

  defp dispatch_pending_response(
         {:workspace_response, :code_action, generation, context, tab_id, cursor},
         state,
         result,
         fence
       ) do
    if workspace_response_current?(state, generation, context, tab_id, cursor, fence) do
      source =
        {context.buffer, {context.buffer_revision, context.buffer_sequence}, cursor, tab_id}

      LspActions.handle_code_action_response(state, result, context, generation, source)
    else
      state
    end
  end

  defp dispatch_pending_response(
         {:prepare_rename, target, encoding, tab_id, cursor},
         state,
         result,
         fence
       ) do
    %{buffer: buffer, client: client, identity: identity} = target

    if positioned_response_current?(state, buffer, client, identity, tab_id, cursor) and
         LspActions.focus_fence_current?(state, fence) do
      LspActions.handle_prepare_rename_response(state, result, target, encoding)
    else
      state
    end
  end

  defp dispatch_pending_response(request, state, result, _fence),
    do: dispatch_pending_response(request, state, result)

  @spec dispatch_pending_response(LSPState.pending_request(), EditorState.t(), term()) ::
          EditorState.t()
  defp dispatch_pending_response(
         {:format, %{admitted?: false} = operation},
         state,
         {:error, reason}
       ) do
    FormatLifecycle.finish(operation)

    if BufferManagement.format_continuation_current?(state, operation.continuation) do
      reject_format(state, operation, reason)
    else
      state
    end
  end

  defp dispatch_pending_response({:format, operation}, state, result) do
    FormatLifecycle.finish(operation)

    if BufferManagement.format_continuation_current?(state, operation.continuation) do
      dispatch_current_format_response(operation, state, result)
    else
      state
    end
  end

  defp dispatch_pending_response(
         {:workspace_operation, :rename, operation_id, origin_tab_id, context},
         state,
         result
       ) do
    dispatch_lsp_response({:rename, operation_id, origin_tab_id, context}, state, result)
  end

  defp dispatch_pending_response(
         {:completion_result, fact},
         state,
         result
       ) do
    CompletionHandling.handle_completion_result(state, fact, result)
  end

  defp dispatch_pending_response(
         {:completion_result, role, client, buffer, snapshot, gen, trigger_pos},
         state,
         result
       ) do
    CompletionHandling.handle_completion_result(
      state,
      role,
      client,
      buffer,
      snapshot,
      gen,
      trigger_pos,
      result
    )
  end

  defp dispatch_pending_response(
         {:completion_resolve, client, request_ref, buffer, snapshot, session_id, gen,
          provider_id, item_id, _raw_item},
         state,
         result
       ) do
    identity = {session_id, provider_id, item_id}

    if completion_resolve_current?(
         state,
         client,
         request_ref,
         buffer,
         snapshot,
         session_id,
         gen,
         identity
       ),
       do: apply_completion_resolve_response(state, identity, request_ref, result),
       else: state
  end

  defp dispatch_pending_response(
         {:completion_resolve, client, buffer, snapshot, gen, raw_item},
         state,
         result
       ) do
    if legacy_completion_resolve_current?(state, client, buffer, snapshot, gen, raw_item),
      do: CompletionHandling.handle_resolve_response(state, raw_item, result),
      else: state
  end

  defp dispatch_pending_response(
         {:signature_help, client, buffer, snapshot, cursor},
         state,
         result
       ) do
    if signature_help_current?(state, client, buffer, snapshot, cursor),
      do: apply_signature_help_response(state, result),
      else: state
  end

  defp dispatch_pending_response({:selection_range, origin}, state, result),
    do: LspActions.handle_selection_range_response(state, result, origin)

  defp dispatch_pending_response({:navigation, _, _, _, _, _} = request, state, result) do
    {_outcome, state} = resolve_navigation(request, state, result)
    state
  end

  defp dispatch_pending_response(
         {:document_attempt, _scope, _worker, {:positioned_response, kind, origin}},
         state,
         result
       ) do
    if positioned_response_current?(
         state,
         origin.buffer,
         origin.client,
         origin.identity,
         origin.tab_id,
         origin.cursor
       ) and positioned_admission_current?(origin, result) do
      case kind do
        :document_highlight ->
          LspActions.handle_document_highlight_response(state, result, origin)

        :incoming_calls ->
          LspActions.handle_incoming_calls_response(state, result, origin.encoding)

        :outgoing_calls ->
          LspActions.handle_outgoing_calls_response(state, result, origin.encoding)

        prepare_hierarchy ->
          LspActions.handle_prepare_hierarchy_response(state, result, prepare_hierarchy, origin)
      end
    else
      state
    end
  end

  defp dispatch_pending_response(
         {:response, kind, client, buffer, snapshot, tab_id, cursor},
         state,
         result
       ) do
    if response_current?(state, client, buffer, snapshot, tab_id, cursor),
      do: dispatch_current_response(kind, state, result, {client, buffer, snapshot, tab_id}),
      else: state
  end

  defp dispatch_pending_response(
         {:inlay_hint, client, buffer, snapshot, tab_id, viewport_top, viewport_rows},
         state,
         result
       ) do
    if response_current?(state, client, buffer, snapshot, tab_id, nil) and
         inlay_viewport_current?(state, viewport_top, viewport_rows),
       do: dispatch_lsp_response(:inlay_hint, state, result),
       else: state
  end

  @spec positioned_admission_current?(LSPState.positioned_origin(), term()) :: boolean()
  defp positioned_admission_current?(%{admitted_context: context}, _result),
    do: Metadata.context_current?(context)

  defp positioned_admission_current?(_origin, {:error, _reason}), do: true
  defp positioned_admission_current?(_origin, _result), do: false

  @spec resolve_navigation(LSPState.pending_request(), EditorState.t(), term()) ::
          {:resume | :abort, EditorState.t()}
  defp resolve_navigation(
         {:navigation, kind, context, _tab_id, _cursor, focus},
         state,
         {:error, reason}
       )
       when admission_rejection?(reason) do
    if focus == Ordered.focus_stamp(state) and state.workspace.buffers.active == context.buffer do
      {:abort, LspActions.handle_rejected_navigation(state, kind, reason)}
    else
      {:abort, retire_navigation(state, kind, :stale)}
    end
  end

  defp resolve_navigation({:navigation, kind, context, tab_id, cursor, focus}, state, result) do
    if focus == Ordered.focus_stamp(state) and navigation_current?(state, context, tab_id, cursor) do
      kind
      |> dispatch_navigation_response(state, result, context, tab_id, cursor)
      |> navigation_outcome()
    else
      {:abort, retire_navigation(state, kind, :stale)}
    end
  end

  @spec navigation_outcome(LspActions.navigation_result()) :: {:resume | :abort, EditorState.t()}
  defp navigation_outcome({:applied, state}), do: {:resume, state}
  defp navigation_outcome({:failed, state}), do: {:abort, state}
  defp navigation_outcome({:picker_failed, state}), do: {:abort, Ordered.picker_failed(state)}

  @spec dispatch_navigation_response(
          LSPState.navigation_kind(),
          EditorState.t(),
          term(),
          DocumentContext.t(),
          MingaEditor.State.Tab.id() | nil,
          {non_neg_integer(), non_neg_integer()}
        ) :: LspActions.navigation_result()
  defp dispatch_navigation_response(
         {:references, operation_id},
         state,
         result,
         context,
         tab_id,
         cursor
       ) do
    source = {context.buffer, {context.buffer_revision, context.buffer_sequence}, cursor, tab_id}
    LspActions.handle_references_response(state, result, operation_id, context.encoding, source)
  end

  defp dispatch_navigation_response(:definition, state, result, context, _tab_id, _cursor),
    do: LspActions.handle_definition_response(state, result, context.encoding)

  defp dispatch_navigation_response(:peek_definition, state, result, context, _tab_id, _cursor),
    do: LspActions.handle_peek_definition_response(state, result, context.encoding)

  defp dispatch_navigation_response(:type_definition, state, result, context, _tab_id, _cursor),
    do: LspActions.handle_type_definition_response(state, result, context.encoding)

  defp dispatch_navigation_response(:implementation, state, result, context, _tab_id, _cursor),
    do: LspActions.handle_implementation_response(state, result, context.encoding)

  @spec retire_navigation(EditorState.t(), LSPState.navigation_kind(), Ordered.abandon_reason()) ::
          EditorState.t()
  defp retire_navigation(state, {:references, operation_id}, reason) do
    {status, message} =
      case reason do
        :stale -> {:stale, "References response ignored after source changed"}
        :cancelled -> {:canceled, "References request canceled"}
        :timeout -> {:timeout, "References request timed out"}
      end

    operation_feedback =
      OperationFeedback.finish(state.feedback.operation_feedback, operation_id, status, message)

    %{state | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)}
  end

  defp retire_navigation(state, _kind, :timeout),
    do: NoticeWorkflow.publish(state, "Navigation request timed out")

  defp retire_navigation(state, _kind, _reason), do: state

  # A semantic token answer is converted before it changes what a frame shows, so it draws no frame yet.
  @spec semantic_or_unknown_response(EditorState.t(), reference(), term()) ::
          {EditorState.t(), [lsp_effect()]}
  defp semantic_or_unknown_response(state, ref, result) do
    case SemanticTokenSync.handle_response(state, ref, result) do
      {:ok, state} -> {state, []}
      :unknown -> {state, [:render_now]}
    end
  end

  @spec reject_format(EditorState.t(), MingaEditor.State.LSP.FormatOperation.t(), term()) ::
          EditorState.t()
  defp reject_format(state, operation, reason) do
    state = LspActions.handle_rejected_formatting(state, reason)
    terminal = if reason == :stale_document, do: :stale, else: {:rejected, reason}
    continue_format_save(state, operation, terminal)
  end

  @spec dispatch_current_format_response(
          MingaEditor.State.LSP.FormatOperation.t(),
          EditorState.t(),
          term()
        ) :: EditorState.t()
  defp dispatch_current_format_response(operation, state, result) do
    {path, _version, _sequence} = operation.identity

    {state, terminal} =
      LspActions.handle_formatting_response(
        state,
        result,
        operation.buffer,
        operation.identity,
        operation.encoding
      )

    state =
      case terminal do
        {:committed, _identity} ->
          label = if operation.continuation, do: "Format on save", else: "Formatted (LSP)"
          MessageLog.record_file(state, label, path)

        _other ->
          state
      end

    continue_format_save(state, operation, terminal)
  end

  @spec continue_format_save(
          EditorState.t(),
          MingaEditor.State.LSP.FormatOperation.t(),
          BufferManagement.format_terminal()
        ) :: EditorState.t()
  defp continue_format_save(state, %{continuation: nil}, _terminal), do: state

  defp continue_format_save(state, operation, terminal) do
    BufferManagement.continue_after_format(state, operation.continuation, terminal,
      expected_snapshot: operation.identity
    )
  end

  @spec apply_completion_resolve_response(
          EditorState.t(),
          Minga.Editing.Completion.Session.resolve_identity(),
          reference(),
          term()
        ) :: EditorState.t()
  defp apply_completion_resolve_response(
         %{shell_runtime: %{state: %ShellState{}}} = state,
         identity,
         request_ref,
         result
       ),
       do: CompletionHandling.handle_resolve_response(state, identity, request_ref, result)

  defp apply_completion_resolve_response(state, _identity, _request_ref, _result), do: state

  @spec apply_signature_help_response(EditorState.t(), term()) :: EditorState.t()
  defp apply_signature_help_response(%{shell_runtime: %{state: %ShellState{}}} = state, result),
    do: CompletionHandling.handle_signature_help_response(state, result)

  defp apply_signature_help_response(state, _result), do: state

  @spec dispatch_lsp_response(term(), EditorState.t(), term()) :: EditorState.t()
  defp dispatch_lsp_response(
         {:rename, operation_id, origin_tab_id, context},
         state,
         {:error, reason}
       )
       when admission_rejection?(reason) do
    {state, active_tab} = MingaEditor.Shell.Workflow.resolve_active_tab(state)

    if operation_response_current?(origin_tab_id, active_tab) and
         state.workspace.buffers.active == context.buffer do
      %{
        state
        | feedback:
            Feedback.accept_operation_feedback(
              state.feedback,
              OperationFeedback.finish(
                state.feedback.operation_feedback,
                operation_id,
                :error,
                LspActions.document_rejection_message(:rename, reason)
              )
            )
      }
    else
      %{
        state
        | feedback:
            Feedback.accept_operation_feedback(
              state.feedback,
              OperationFeedback.finish(
                state.feedback.operation_feedback,
                operation_id,
                :stale,
                "Rename response ignored after source document changed"
              )
            )
      }
    end
  end

  defp dispatch_lsp_response({:rename, operation_id, origin_tab_id, context}, state, result) do
    {state, active_tab} = MingaEditor.Shell.Workflow.resolve_active_tab(state)

    if operation_response_current?(origin_tab_id, active_tab) and
         workspace_context_current?(state, context) do
      LspActions.handle_rename_response(state, result, operation_id, context)
    else
      %{
        state
        | feedback:
            Feedback.accept_operation_feedback(
              state.feedback,
              OperationFeedback.finish(
                state.feedback.operation_feedback,
                operation_id,
                :stale,
                "Rename response ignored after source document changed"
              )
            )
      }
    end
  end

  defp dispatch_lsp_response(:document_symbol, state, result),
    do: LspActions.handle_document_symbol_response(state, result)

  defp dispatch_lsp_response(:workspace_symbol, state, result),
    do: LspActions.handle_workspace_symbol_response(state, result)

  defp dispatch_lsp_response(:code_lens_resolve, state, result),
    do: LspActions.handle_code_lens_resolve_response(state, result)

  defp dispatch_lsp_response(:inlay_hint, state, result),
    do: LspActions.handle_inlay_hint_response(state, result)

  defp dispatch_current_response(:code_lens, state, result, origin),
    do: LspActions.handle_code_lens_response(state, result, origin)

  defp dispatch_current_response(kind, state, result, _origin),
    do: dispatch_lsp_response(kind, state, result)

  @spec completion_resolve_current?(
          EditorState.t(),
          pid(),
          reference(),
          pid(),
          TextSnapshot.identity(),
          reference(),
          non_neg_integer(),
          Minga.Editing.Completion.Session.resolve_identity()
        ) :: boolean()
  defp completion_resolve_current?(
         state,
         client,
         request_ref,
         buffer,
         {_, version, _} = snapshot,
         session_id,
         gen,
         identity
       ) do
    trigger = MingaEditor.Shell.Traditional.ModalWorkflow.completion_trigger(state)
    session = CompletionTrigger.session(trigger)

    Minga.Editing.inserting?(state) and
      state.workspace.buffers.active == buffer and
      client in SyncServer.clients_for_buffer(buffer, state.lsp.sync_table) and
      match?(%Minga.Editing.Completion.Session{}, session) and
      Minga.Editing.Completion.Session.current?(session, session_id, gen, buffer, version) and
      Minga.Editing.Completion.Session.resolve_current?(session, identity, request_ref) and
      buffer_value(buffer, &Buffer.file_sync_revision/1) == snapshot
  end

  @spec legacy_completion_resolve_current?(
          EditorState.t(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          non_neg_integer(),
          map()
        ) :: boolean()
  defp legacy_completion_resolve_current?(state, client, buffer, snapshot, gen, raw_item) do
    state.workspace.buffers.active == buffer and
      client in SyncServer.clients_for_buffer(buffer, state.lsp.sync_table) and
      CompletionTrigger.generation(
        MingaEditor.Shell.Traditional.ModalWorkflow.completion_trigger(state)
      ) == gen and legacy_completion_selected_raw?(state, raw_item) and
      buffer_value(buffer, &Buffer.file_sync_revision/1) == snapshot
  end

  @spec legacy_completion_selected_raw?(EditorState.t(), map()) :: boolean()
  defp legacy_completion_selected_raw?(
         %{shell_runtime: %{state: %ShellState{}}} = state,
         raw_item
       ) do
    case MingaEditor.Shell.Traditional.ModalWorkflow.completion(state) do
      nil -> false
      completion -> Minga.Editing.Completion.selected_raw?(completion, raw_item)
    end
  end

  defp legacy_completion_selected_raw?(_state, _raw_item), do: false

  @spec signature_help_current?(
          EditorState.t(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          Buffer.position()
        ) :: boolean()
  defp signature_help_current?(state, client, buffer, snapshot, cursor) do
    state.workspace.buffers.active == buffer and
      match?([^client | _], SyncServer.clients_for_buffer(buffer, state.lsp.sync_table)) and
      case buffer_value(buffer, &Buffer.cursor_context/1) do
        %CursorContext{} = current ->
          CursorContext.identity(current) == snapshot and
            CursorContext.position(current) == cursor

        :stale ->
          false
      end
  end

  defp response_current?(state, client, buffer, snapshot, tab_id, cursor) do
    active_tab = MingaEditor.Shell.Runtime.active_tab(state.shell_runtime)

    tab_id == if(active_tab, do: active_tab.id) and state.workspace.buffers.active == buffer and
      match?([^client | _], Minga.LSP.SyncServer.clients_for_buffer(buffer, state.lsp.sync_table)) and
      buffer_value(buffer, &Buffer.file_sync_revision/1) == snapshot and
      (is_nil(cursor) or buffer_value(buffer, &Buffer.cursor/1) == cursor)
  end

  @spec navigation_current?(
          EditorState.t(),
          DocumentContext.t(),
          MingaEditor.State.Tab.id() | nil,
          {non_neg_integer(), non_neg_integer()}
        ) :: boolean()
  defp navigation_current?(state, context, tab_id, cursor) do
    positioned_response_current?(
      state,
      context.buffer,
      context.client,
      DocumentContext.identity(context),
      tab_id,
      cursor
    ) and Metadata.context_current?(context)
  end

  @spec positioned_response_current?(
          EditorState.t(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          MingaEditor.State.Tab.id() | nil,
          Buffer.position()
        ) :: boolean()
  defp positioned_response_current?(state, buffer, client, identity, tab_id, cursor) do
    active_tab = MingaEditor.Shell.Runtime.active_tab(state.shell_runtime)

    operation_response_current?(tab_id, active_tab) and
      state.workspace.buffers.active == buffer and
      match?([^client | _], SyncServer.clients_for_buffer(buffer, state.lsp.sync_table)) and
      document_cursor_current?(buffer, identity, cursor)
  end

  @spec document_cursor_current?(pid(), TextSnapshot.identity(), Buffer.position()) :: boolean()
  defp document_cursor_current?(buffer, identity, cursor) do
    case buffer_value(buffer, &Buffer.cursor_context/1) do
      %CursorContext{} = current ->
        CursorContext.identity(current) == identity and
          CursorContext.position(current) == cursor

      :stale ->
        false
    end
  end

  @spec workspace_response_current?(
          EditorState.t(),
          MingaEditor.State.LSP.workspace_generation(),
          Minga.LSP.DocumentContext.t(),
          MingaEditor.State.Tab.id() | nil,
          {non_neg_integer(), non_neg_integer()},
          LSPState.focus_fence() | nil
        ) :: boolean()
  defp workspace_response_current?(state, generation, context, tab_id, cursor, fence) do
    active_tab = MingaEditor.Shell.Runtime.active_tab(state.shell_runtime)

    tab_id == if(active_tab, do: active_tab.id) and
      LspActions.focus_fence_current?(state, fence) and
      LSPState.workspace_generation_current?(
        state.lsp,
        :code_action,
        context.buffer,
        generation
      ) and
      workspace_source_attached?(state, context) and
      document_cursor_current?(context.buffer, DocumentContext.identity(context), cursor) and
      Metadata.context_current?(context)
  end

  @spec workspace_context_current?(EditorState.t(), DocumentContext.t()) :: boolean()
  defp workspace_context_current?(state, context) do
    workspace_source_attached?(state, context) and
      buffer_value(context.buffer, &Buffer.sync_revision/1) ==
        {context.buffer_revision, context.buffer_sequence} and
      Metadata.context_current?(context)
  end

  @spec workspace_source_attached?(EditorState.t(), DocumentContext.t()) :: boolean()
  defp workspace_source_attached?(state, context) do
    state.workspace.buffers.active == context.buffer and
      context.client in SyncServer.clients_for_buffer(context.buffer, state.lsp.sync_table)
  end

  defp inlay_viewport_current?(state, top, rows) do
    viewport =
      MingaEditor.Session.State.current_viewport(
        state.workspace,
        state.frontend.terminal_viewport
      )

    viewport.top == top and viewport.rows == rows
  end

  defp buffer_value(buffer, fun) do
    fun.(buffer)
  catch
    :exit, _ -> :stale
  end

  @spec operation_response_current?(
          MingaEditor.State.Tab.id() | nil,
          MingaEditor.State.Tab.t() | nil
        ) :: boolean()
  defp operation_response_current?(nil, nil), do: true
  defp operation_response_current?(tab_id, %{id: tab_id}), do: true
  defp operation_response_current?(_origin_tab_id, _active_tab), do: false
end
