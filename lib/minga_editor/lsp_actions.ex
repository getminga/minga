defmodule MingaEditor.LspActions do
  @moduledoc """
  LSP request/response handlers for navigation, refactoring, and code intelligence.

  Tracks request references in `state.lsp` and processes responses when they
  arrive in `MingaEditor.handle_info`. Navigation admits each request against
  the exact buffer snapshot used to encode its cursor.

  Supported LSP methods:
  - textDocument/definition (go to definition)
  - textDocument/hover (hover documentation)
  - textDocument/references (find all references)
  - textDocument/documentHighlight (highlight symbol occurrences)
  - textDocument/codeAction (quickfix and refactor)
  - textDocument/rename (rename symbol)
  - textDocument/prepareRename (validate rename position)
  - textDocument/typeDefinition (go to type definition)
  - textDocument/implementation (go to implementation)
  - textDocument/documentSymbol (document outline)
  - workspace/symbol (project-wide symbol search)
  - textDocument/selectionRange (smart expand/shrink selection)
  - callHierarchy/incomingCalls + outgoingCalls
  - textDocument/codeLens (inline code annotations)
  - textDocument/inlayHint (inline type hints)
  """

  alias Minga.Buffer
  alias Minga.Buffer.Cursor
  alias Minga.Buffer.CursorContext
  alias Minga.Buffer.Document
  alias Minga.Buffer.Position
  alias Minga.Buffer.TextSnapshot
  alias Minga.Core.Plural
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.Notice
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Commands
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.Input.Ordered
  alias MingaEditor.HoverPopup
  alias MingaEditor.LspDecorations
  alias MingaEditor.LspLocationNavigation
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Operation
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.SyntaxSelection
  alias MingaEditor.Input.ParserQuery
  alias MingaEditor.VimState
  alias Minga.Log
  alias Minga.LSP.BufferEdit
  alias Minga.LSP.Client
  alias Minga.LSP.Client.Metadata
  alias Minga.LSP.Client.OpenDocument
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.Location
  alias Minga.LSP.PositionEncoding
  alias Minga.LSP.DocumentHighlight
  alias Minga.LSP.SyncServer
  alias Minga.LSP.TextEdit
  alias Minga.LSP.WorkspaceEdit
  alias Minga.Mode.CommandState
  alias Minga.Mode.VisualState
  alias MingaEditor.UI.Picker.LocationSource

  @type state :: EditorState.t()

  @type navigation_result :: {:applied | :failed | :picker_failed, state()}

  @highlight_debounce_ms 150

  # ── Request senders ────────────────────────────────────────────────────────

  @doc "Sends a textDocument/definition request for the symbol under the cursor."
  @spec goto_definition(state()) :: state()
  def goto_definition(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def goto_definition(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        send_navigation_request(state, client, buf, "textDocument/definition", :definition)
    end
  end

  # Empty answers stay in the echo area (docs/design/surfaces.md, "Diagnostics"): say so, where, and the next step.
  @spec no_code_actions(state(), String.t(), Notice.action_source() | nil) :: state()
  defp no_code_actions(state, why, {_buffer, _revision, {line, col}, _tab} = source) do
    NoticeWorkflow.publish(
      state,
      "No code actions at #{line + 1}:#{col + 1}#{why}",
      EmptyStateBuilder.next_steps([{:inline_ask, "ask Minga"}]),
      source
    )
  end

  defp no_code_actions(state, why, nil),
    do:
      NoticeWorkflow.publish(
        state,
        "No code actions here#{why}",
        EmptyStateBuilder.next_steps([{:inline_ask, "ask Minga"}])
      )

  # Without a language server nothing can find references.
  # The next step searches the project for the word, which `SPC s p` carries.
  # The copy stays short so the step's key fits beside it in 80 columns.
  @spec references_without_server(state()) :: state()
  defp references_without_server(state) do
    step = EmptyStateBuilder.next_steps([{:search_project, "search the project"}])
    source = NoticeWorkflow.current_source(state)

    case symbol_at_source(source) do
      nil ->
        NoticeWorkflow.publish(state, "No references to this symbol (no server)", step, source)

      symbol ->
        search =
          MingaEditor.State.Search.offer_project_query(
            state.workspace.search,
            symbol,
            System.monotonic_time(:millisecond)
          )

        NoticeWorkflow.publish(
          %{state | workspace: MingaEditor.Session.State.set_search(state.workspace, search)},
          "No references to #{symbol} (no server)",
          step,
          source
        )
    end
  end

  # The word under the cursor, which a project search can look for, or nil when the cursor is not on a word.
  @spec symbol_at_source(Notice.action_source() | nil) :: String.t() | nil
  defp symbol_at_source({buf, _revision, {line, col}, _tab}) do
    text = buf |> Buffer.lines_at([line]) |> Map.get(line, "")
    Minga.Editing.Search.word_at_cursor(Minga.Buffer.Document.new(text), {0, col})
  end

  defp symbol_at_source(nil), do: nil

  @doc "Sends a textDocument/definition request and previews the target in a popup."
  @spec peek_definition(state()) :: state()
  def peek_definition(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def peek_definition(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        send_navigation_request(state, client, buf, "textDocument/definition", :peek_definition)
    end
  end

  @doc "Jumps to an already-resolved location with a byte column."
  @spec open_location(state(), String.t(), non_neg_integer(), non_neg_integer()) :: state()
  def open_location(state, uri, line, byte_col),
    do: open_location(state, uri, line, byte_col, nil)

  @doc "Jumps to a location, decoding an LSP column against the destination buffer when encoded."
  @spec open_location(
          state(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          PositionEncoding.encoding() | nil
        ) :: state()
  def open_location(
        %{workspace: %{buffers: %{active: nil}}} = state,
        _uri,
        _line,
        _col,
        _encoding
      ) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def open_location(state, uri, line, col, encoding) do
    {_outcome, state} = jump_to_navigation_location(state, {uri, line, col}, encoding)
    state
  end

  @spec jump_to_navigation_location(state(), Location.t(), PositionEncoding.encoding() | nil) ::
          navigation_result()
  defp jump_to_navigation_location(state, {uri, line, col}, encoding) do
    case LspLocationNavigation.jump(state, SyncServer.uri_to_path(uri), {line, col}, encoding) do
      {:ok, state} ->
        {:applied, state}

      {:error, reason, state} ->
        {:failed, NoticeWorkflow.publish(state, LspLocationNavigation.failure_message(reason))}
    end
  end

  # ── Find references ─────────────────────────────────────────────────────────

  @doc "Sends a textDocument/references request for the symbol under the cursor."
  @spec find_references(state()) :: state()
  def find_references(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def find_references(%{workspace: %{buffers: %{active: buf}}} = state) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)

    case lsp_client_for(state, buf) do
      nil ->
        references_without_server(state)

      client ->
        case queue_navigation(state.lsp.sync_server, buf, client, "textDocument/references") do
          {:ok, ref, worker, document, cursor} ->
            {operation_feedback, operation} =
              OperationFeedback.start(
                state.feedback.operation_feedback,
                :lsp_references,
                "lsp:references:" <> document.buffer_file_path,
                "Finding references…",
                cancelable?: false
              )

            state = %{
              state
              | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
            }

            state
            |> track_navigation(ref, worker, {:references, operation.id}, document, cursor)
            |> mark_operation_running(operation.id, "Finding references…")

          {:error, reason} ->
            navigation_request_rejected(state, reason)
        end
    end
  end

  # ── Document highlight ────────────────────────────────────────────────────

  @doc """
  Sends a textDocument/documentHighlight request for the symbol under the cursor.

  Called on a debounce timer after cursor movement. Results are stored in
  `state.workspace.document_highlights` for the render pipeline to consume.
  """
  @spec document_highlight(state()) :: state()
  def document_highlight(%{workspace: %{buffers: %{active: nil}}} = state), do: state

  def document_highlight(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        state

      client ->
        if match?(%Metadata{document_highlight?: true}, Metadata.get(client)) do
          send_lsp_request(
            state,
            client,
            buf,
            "textDocument/documentHighlight",
            :document_highlight
          )
        else
          state
        end
    end
  end

  @doc """
  Schedules a debounced document highlight request.

  Cancels any pending highlight timer and starts a new one. Called on
  cursor movement in normal mode.
  """
  @spec schedule_document_highlight(state()) :: state()
  def schedule_document_highlight(%{workspace: %{buffers: %{active: nil}}} = state), do: state

  def schedule_document_highlight(state) do
    # Cancel any pending timer
    state = cancel_highlight_timer(state)

    # Only schedule if there's an LSP client available
    case lsp_client_for(state, state.workspace.buffers.active) do
      nil ->
        state

      _client ->
        if state.frontend.backend != :headless do
          timer = Process.send_after(self(), :document_highlight_debounce, @highlight_debounce_ms)

          %{state | lsp: (&LSPState.set_highlight_timer(&1, timer)).(state.lsp)}
        else
          state
        end
    end
  end

  @doc "Cancels the debounce timer and clears highlights."
  @spec clear_document_highlights(state()) :: state()
  def clear_document_highlights(
        %{workspace: %{document_highlights: nil}, lsp: %{highlight_debounce_timer: nil}} = state
      ),
      do: cancel_document_attempt(state, :document_highlight)

  def clear_document_highlights(state) do
    state
    |> cancel_highlight_timer()
    |> cancel_document_attempt(:document_highlight)
    |> set_document_highlights(nil)
  end

  @spec cancel_highlight_timer(state()) :: state()
  defp cancel_highlight_timer(state) do
    {:cancel_timer, lsp, timer} = LSPState.cancel_highlight_timer(state.lsp)
    cancel_timer(timer)
    %{state | lsp: lsp}
  end

  # ── Code actions ──────────────────────────────────────────────────────────

  @doc "Sends a textDocument/codeAction request for the cursor or visual range."
  @spec code_action(state()) :: state()
  def code_action(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def code_action(%{workspace: %{buffers: %{active: buf}}} = state) do
    case code_action_client_for(state, buf) || lsp_client_for(state, buf) do
      nil -> no_code_actions(state, " (no language server)", NoticeWorkflow.current_source(state))
      client -> code_action_for_client(state, buf, client)
    end
  end

  @doc "Returns the first attached alive LSP client advertising `codeActionProvider`, or nil."
  @spec code_action_client_for(state(), pid()) :: pid() | nil
  def code_action_client_for(state, buffer_pid) when is_pid(buffer_pid) do
    buffer_pid
    |> SyncServer.clients_for_buffer(state.lsp.sync_table)
    |> Enum.find(&client_supports_code_actions?/1)
  end

  @spec client_supports_code_actions?(pid()) :: boolean()
  defp client_supports_code_actions?(client) do
    case Metadata.get(client) do
      %Metadata{capabilities: %{"codeActionProvider" => provider}} ->
        provider == true or is_map(provider)

      _missing_or_unsupported ->
        false
    end
  end

  @spec code_action_for_client(state(), pid(), pid()) :: state()
  defp code_action_for_client(state, buf, client) do
    state = Ordered.track_focus(state)
    fence = workspace_focus_fence(state)

    capture =
      case state.workspace.editing do
        %{
          mode: :visual,
          mode_state: %VisualState{
            anchor_source: {^buf, identity},
            visual_anchor: anchor,
            visual_type: type
          }
        } ->
          kind = if type == :line, do: :linewise, else: :characterwise
          Buffer.cursor_offsets(buf, {identity, kind, anchor})

        %{mode: :visual} ->
          :stale

        _editing ->
          Buffer.cursor_offsets(buf)
      end

    case capture do
      :stale ->
        reject_stale_code_action(state)

      {{nil, _, _}, _cursor, _text, _points} ->
        NoticeWorkflow.publish(state, "Buffer has no file path")

      {{path, _, _} = identity, cursor, text, points} ->
        case ready_client_encoding(client) do
          {:ok, encoding} ->
            uri = SyncServer.path_to_uri(path)
            range = text |> TextEdit.positions_at(points, encoding) |> code_action_range()

            params = %{
              "textDocument" => %{"uri" => uri},
              "range" => range,
              "context" => %{"diagnostics" => diagnostics_at_range(uri, range), "only" => nil}
            }

            admit_code_action_request(
              state,
              buf,
              client,
              identity,
              encoding,
              params,
              cursor,
              fence
            )

          {:error, reason} ->
            navigation_request_rejected(state, reason)
        end
    end
  end

  @spec code_action_range([map()]) :: map()
  defp code_action_range([point]), do: %{"start" => point, "end" => point}
  defp code_action_range([start, finish]), do: %{"start" => start, "end" => finish}

  @spec admit_code_action_request(
          state(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          PositionEncoding.encoding(),
          map(),
          {non_neg_integer(), non_neg_integer()},
          LSPState.focus_fence()
        ) :: state()
  defp admit_code_action_request(state, buf, client, identity, encoding, params, cursor, fence) do
    {ref, worker, context} =
      admit_workspace_request(
        state,
        buf,
        client,
        identity,
        encoding,
        "textDocument/codeAction",
        params
      )

    state
    |> track_workspace_response_request(
      ref,
      :code_action,
      context,
      active_tab_id(state),
      cursor,
      fence
    )
    |> track_async_worker(ref, worker)
  end

  @spec reject_stale_code_action(state()) :: state()
  defp reject_stale_code_action(state),
    do: NoticeWorkflow.publish(state, "Code action request rejected because the document changed")

  # ── Rename ────────────────────────────────────────────────────────────────

  @doc "Sends a textDocument/prepareRename request to validate the rename position."
  @spec prepare_rename(state()) :: state()
  def prepare_rename(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def prepare_rename(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        prepare_rename_for_client(state, buf, client)
    end
  end

  @spec prepare_rename_for_client(state(), pid(), pid()) :: state()
  defp prepare_rename_for_client(state, buffer, client) do
    with {:ok, encoding} <- ready_client_encoding(client),
         {:ok, identity, cursor, uri, position} <- capture_rename_position(buffer, encoding) do
      state = Ordered.track_focus(state)
      fence = workspace_focus_fence(state)
      params = %{"textDocument" => %{"uri" => uri}, "position" => position}

      {ref, worker} =
        SyncServer.request_document_async(
          buffer,
          client,
          identity,
          "textDocument/prepareRename",
          params,
          state.lsp.sync_server
        )

      target = %{buffer: buffer, client: client, identity: identity, position: position}

      lsp =
        LSPState.track_prepare_rename(
          state.lsp,
          ref,
          target,
          encoding,
          active_tab_id(state),
          cursor,
          fence
        )

      %{state | lsp: lsp}
      |> track_async_worker(ref, worker)
    else
      {:error, :no_file_path} -> NoticeWorkflow.publish(state, "Buffer has no file path")
      {:error, reason} -> navigation_request_rejected(state, reason)
    end
  end

  @doc "Sends a textDocument/rename request with the given new name."
  @spec rename(state(), String.t()) :: state()
  def rename(%{workspace: %{buffers: %{active: nil}}} = state, _new_name) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def rename(%{workspace: %{buffers: %{active: buf}}} = state, new_name) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)

    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        with {:ok, encoding} <- ready_client_encoding(client),
             {:ok, identity, _cursor, uri, position} <- capture_rename_position(buf, encoding) do
          start_rename(state, buf, client, identity, encoding, uri, position, new_name)
        else
          {:error, :no_file_path} ->
            NoticeWorkflow.publish(state, "Buffer has no file path")

          {:error, reason} ->
            navigation_request_rejected(state, reason)
        end
    end
  end

  @doc "Confirms the exact target shown in a prepared rename prompt."
  @spec confirm_prepared_rename(state(), CommandState.rename_target(), String.t()) :: state()
  def confirm_prepared_rename(
        %{workspace: %{buffers: %{active: buffer}}} = state,
        %{buffer: buffer, client: client, identity: {path, _, _} = identity, position: position},
        new_name
      ) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)

    case ready_client_encoding(client) do
      {:ok, encoding} ->
        start_rename(
          state,
          buffer,
          client,
          identity,
          encoding,
          SyncServer.path_to_uri(path),
          position,
          new_name
        )

      {:error, reason} ->
        navigation_request_rejected(state, reason)
    end
  end

  def confirm_prepared_rename(state, _target, _new_name),
    do: NoticeWorkflow.publish(state, "Rename request rejected because the document changed")

  @spec capture_rename_position(pid(), PositionEncoding.encoding()) ::
          {:ok, TextSnapshot.identity(), Buffer.position(), String.t(), map()}
          | {:error, :no_file_path}
  defp capture_rename_position(buffer, encoding) do
    case Buffer.cursor_offsets(buffer) do
      {{nil, _, _}, _cursor, _text, _points} ->
        {:error, :no_file_path}

      {{path, _, _} = identity, cursor, text, points} ->
        [position] = TextEdit.positions_at(text, points, encoding)
        {:ok, identity, cursor, SyncServer.path_to_uri(path), position}
    end
  end

  @spec start_rename(
          state(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          PositionEncoding.encoding(),
          String.t(),
          map(),
          String.t()
        ) ::
          state()
  defp start_rename(
         state,
         buf,
         client,
         {path, _, _} = identity,
         encoding,
         uri,
         position,
         new_name
       ) do
    params = %{
      "textDocument" => %{"uri" => uri},
      "position" => position,
      "newName" => new_name
    }

    {operation_feedback, operation} =
      OperationFeedback.start(
        state.feedback.operation_feedback,
        :lsp_rename,
        "lsp:rename:" <> path,
        "Renaming…",
        cancelable?: false
      )

    state = %{
      state
      | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
    }

    admit_rename_request(state, buf, client, identity, encoding, params, operation)
  end

  @spec admit_rename_request(
          state(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          PositionEncoding.encoding(),
          map(),
          Operation.t()
        ) :: state()
  defp admit_rename_request(state, buf, client, identity, encoding, params, operation) do
    {ref, worker, context} =
      admit_workspace_request(
        state,
        buf,
        client,
        identity,
        encoding,
        "textDocument/rename",
        params
      )

    state
    |> track_workspace_operation_request(
      ref,
      :rename,
      operation.id,
      active_tab_id(state),
      context
    )
    |> mark_operation_running(operation.id, "Renaming…")
    |> track_async_worker(ref, worker)
  end

  @spec admit_workspace_request(
          state(),
          pid(),
          pid(),
          TextSnapshot.identity(),
          PositionEncoding.encoding(),
          String.t(),
          map()
        ) :: {reference(), pid(), DocumentContext.t()}
  defp admit_workspace_request(
         state,
         buf,
         client,
         {path, version, sequence} = identity,
         encoding,
         method,
         params
       ) do
    open_targets = capture_open_targets(state)

    {ref, worker} =
      SyncServer.request_document_async(
        buf,
        client,
        identity,
        method,
        params,
        state.lsp.sync_server
      )

    context = %DocumentContext{
      client: client,
      buffer: buf,
      uri: SyncServer.path_to_uri(path),
      buffer_file_path: path,
      buffer_revision: version,
      buffer_sequence: sequence,
      lsp_version: 1,
      encoding: encoding,
      open_targets: open_targets
    }

    {ref, worker, context}
  end

  # ── Type definition / Implementation ──────────────────────────────────────

  @doc "Sends a textDocument/typeDefinition request."
  @spec goto_type_definition(state()) :: state()
  def goto_type_definition(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def goto_type_definition(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        send_navigation_request(
          state,
          client,
          buf,
          "textDocument/typeDefinition",
          :type_definition
        )
    end
  end

  @doc "Sends a textDocument/implementation request."
  @spec goto_implementation(state()) :: state()
  def goto_implementation(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def goto_implementation(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        send_navigation_request(
          state,
          client,
          buf,
          "textDocument/implementation",
          :implementation
        )
    end
  end

  # ── Document symbols ──────────────────────────────────────────────────────

  @doc "Sends a textDocument/documentSymbol request."
  @spec document_symbols(state()) :: state()
  def document_symbols(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def document_symbols(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil -> NoticeWorkflow.publish(state, "No language server")
      client -> request_document_symbols(state, buf, client)
    end
  end

  @spec request_document_symbols(state(), pid(), pid()) :: state()
  defp request_document_symbols(state, buf, client) do
    case capture_lsp_origin(state, buf) do
      {:ok, path, snapshot, tab_id} ->
        params = %{"textDocument" => %{"uri" => SyncServer.path_to_uri(path)}}

        {ref, worker} =
          SyncServer.request_document_async(
            buf,
            client,
            snapshot,
            "textDocument/documentSymbol",
            params,
            state.lsp.sync_server
          )

        track_response_request(state, ref, :document_symbol, client, buf, snapshot, tab_id, nil)
        |> track_async_worker(ref, worker)

      :no_file ->
        NoticeWorkflow.publish(state, "Buffer has no file path")

      :stale ->
        state
    end
  end

  # ── Workspace symbols ─────────────────────────────────────────────────────

  @doc "Sends a workspace/symbol request with the given query."
  @spec workspace_symbols(state(), String.t()) :: state()
  def workspace_symbols(%{workspace: %{buffers: %{active: nil}}} = state, _query) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def workspace_symbols(%{workspace: %{buffers: %{active: buf}}} = state, query) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        params = %{"query" => query}
        ref = Client.request(client, "workspace/symbol", params)

        track_response_request(state, ref, :workspace_symbol, client, buf, nil)
    end
  end

  # ── Selection range ───────────────────────────────────────────────────────

  @doc "Sends a textDocument/selectionRange request."
  @spec selection_range(state()) :: state()
  def selection_range(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def selection_range(%{workspace: %{buffers: %{active: buf}}} = state) do
    state = drop_pending_selection(state)

    case selection_range_client(state, buf) do
      nil -> NoticeWorkflow.publish(state, "No language server")
      {client, encoding} -> request_selection_range(state, buf, client, encoding, :lsp_only)
    end
  end

  @spec request_selection_range(
          state(),
          pid(),
          pid(),
          PositionEncoding.encoding(),
          :lsp_only | :smart
        ) :: state()
  defp request_selection_range(state, buf, client, encoding, source) do
    case Buffer.cursor_offsets(buf) do
      {{nil, _, _}, _cursor, _text, _points} ->
        NoticeWorkflow.publish(state, "Buffer has no file path")

      {{path, version, sequence} = identity, cursor, text, [point]} when is_binary(path) ->
        uri = SyncServer.path_to_uri(path)
        [sent_position] = TextEdit.positions_at(text, [point], encoding)
        params = %{"textDocument" => %{"uri" => uri}, "positions" => [sent_position]}

        {ref, worker} =
          SyncServer.request_document_async(
            buf,
            client,
            identity,
            "textDocument/selectionRange",
            params,
            state.lsp.sync_server
          )

        document = %DocumentContext{
          client: client,
          buffer: buf,
          uri: uri,
          buffer_file_path: path,
          buffer_revision: version,
          buffer_sequence: sequence,
          lsp_version: 1,
          encoding: encoding
        }

        state = Ordered.track_focus(state)

        origin = %{
          document: document,
          source: selection_source(state),
          mode: Minga.Editing.mode(state),
          visual: visual_selection(state),
          cursor: cursor,
          sent_position: sent_position,
          focus: Ordered.focus_stamp(state),
          fallback: source
        }

        %{state | lsp: LSPState.track_selection_request(state.lsp, ref, origin)}
        |> track_async_worker(ref, worker)
        |> Ordered.await({:selection, ref}, 5_000, fn state, reason ->
          LspEventHandler.abandon_selection(state, ref, reason)
        end)
    end
  end

  @doc "Reconciles pending and accepted smart selections against their current owner."
  @spec reconcile_selection(state()) :: state()
  def reconcile_selection(state) do
    state
    |> reconcile_pending_selection()
    |> reconcile_selection_chain()
  end

  @spec reconcile_pending_selection(state()) :: state()
  defp reconcile_pending_selection(state) do
    case LSPState.selection_request_origin(state.lsp) do
      nil ->
        state

      origin ->
        if selection_origin_current?(state, origin),
          do: state,
          else: drop_pending_selection(state)
    end
  end

  @spec selection_origin_current?(state(), LSPState.selection_origin()) :: boolean()
  defp selection_origin_current?(state, %{document: document} = origin) do
    buffer = document.buffer

    selection_focus_current?(state, origin) and
      selection_source(state) == origin.source and
      Minga.Editing.mode(state) == origin.mode and
      visual_selection(state) == origin.visual and
      selection_cursor_current?(Buffer.cursor_context(buffer), document, origin.cursor)
  catch
    :exit, _ -> false
  end

  @spec selection_focus_current?(state(), LSPState.selection_origin()) :: boolean()
  defp selection_focus_current?(state, %{focus: focus}), do: Ordered.focus_stamp(state) == focus
  defp selection_focus_current?(_state, _origin), do: true

  @spec selection_cursor_current?(CursorContext.t(), DocumentContext.t(), Buffer.position()) ::
          boolean()
  defp selection_cursor_current?(current, document, cursor) do
    CursorContext.identity(current) == DocumentContext.identity(document) and
      CursorContext.position(current) == cursor
  end

  @spec selection_source(state()) :: LSPState.selection_source()
  defp selection_source(state) do
    {active_tab_id(state), state.workspace.windows.active, state.workspace.buffers.active}
  end

  @spec reconcile_selection_chain(state()) :: state()
  defp reconcile_selection_chain(%{lsp: %{selection_chain: nil}} = state), do: state

  defp reconcile_selection_chain(%{lsp: %{selection_chain: chain}} = state) do
    if selection_chain_current?(state, chain),
      do: state,
      else: %{state | lsp: LSPState.clear_selection_ranges(state.lsp)}
  end

  @spec selection_chain_current?(state(), LSPState.selection_chain()) :: boolean()
  defp selection_chain_current?(state, %{source: {_, _, buffer} = source, snapshot: snapshot}) do
    selection_source(state) == source and Minga.Editing.mode(state) == :visual and
      Buffer.file_sync_revision(buffer) == snapshot
  catch
    :exit, _ -> false
  end

  @spec visual_selection(state()) :: {Buffer.position(), VisualState.selection_type()} | nil
  defp visual_selection(state) do
    case MingaEditor.Editing.mode_state(state) do
      %VisualState{visual_anchor: anchor, visual_type: type} -> {anchor, type}
      _other -> nil
    end
  end

  @spec drop_pending_selection(state()) :: state()
  defp drop_pending_selection(state) do
    state = Ordered.observe_focus(state)
    ref = state.lsp.pending_requests.selection_ref
    cancel_selection_worker(state.lsp)

    %{state | lsp: LSPState.drop_selection_request(state.lsp)}
    |> invalidate_selection_wait(ref)
  end

  @spec invalidate_selection_wait(state(), reference() | nil) :: state()
  defp invalidate_selection_wait(state, ref) when is_reference(ref),
    do: Ordered.invalidate_wait(state, {:selection, ref})

  defp invalidate_selection_wait(state, nil), do: state

  @spec cancel_selection_worker(LSPState.t()) :: :ok
  defp cancel_selection_worker(lsp) do
    if worker = LSPState.selection_worker(lsp),
      do: SyncServer.cancel_document_request(worker)

    :ok
  end

  @doc """
  Expands or initiates smart selection.

  If the selection is still the step a stored chain left it on, moves to the next wider range. Otherwise it starts a new chain: from the language server's `selectionRange` when one serves the buffer, or from the syntax tree when none does (`MingaEditor.SyntaxSelection`), so `SPC c v` and `⌥h` work in every buffer with a grammar.
  """
  @spec selection_expand(state()) :: state()
  def selection_expand(state),
    do: state |> drop_pending_selection() |> reconcile_selection_chain() |> expand_selection()

  @spec expand_selection(state()) :: state()
  defp expand_selection(%{lsp: %{selection_chain: %{ranges: ranges, index: idx}}} = state) do
    next = Enum.at(ranges, idx + 1)

    if next != nil and on_selection_step?(state, Enum.at(ranges, idx)) do
      cursor = Buffer.cursor(state.workspace.buffers.active)

      if encloses_selection?(state, next, cursor) do
        state = %{state | lsp: LSPState.expand_selection(state.lsp)}
        apply_selection_range(state, next, cursor)
      else
        restart_selection_chain(state)
      end
    else
      restart_selection_chain(state)
    end
  end

  defp expand_selection(state), do: start_selection_chain(state)

  @spec restart_selection_chain(state()) :: state()
  defp restart_selection_chain(state),
    do: start_selection_chain(%{state | lsp: LSPState.clear_selection_ranges(state.lsp)})

  @doc """
  Shrinks the smart selection to the previous (narrower) range.

  Walks back down the stored selection range chain. If already at the innermost range, exits visual mode. With no chain to walk and no language server, it selects the first named child of the syntax node at the cursor.
  """
  @spec selection_shrink(state()) :: state()
  def selection_shrink(state),
    do: state |> drop_pending_selection() |> reconcile_selection_chain() |> shrink_selection()

  @spec shrink_selection(state()) :: state()
  defp shrink_selection(%{lsp: %{selection_chain: %{ranges: ranges, index: idx}}} = state)
       when idx > 0 do
    if on_selection_step?(state, Enum.at(ranges, idx)) do
      cursor = Buffer.cursor(state.workspace.buffers.active)
      state = %{state | lsp: LSPState.shrink_selection(state.lsp)}
      apply_selection_range(state, Enum.at(ranges, idx - 1), cursor)
    else
      shrink_selection(%{state | lsp: LSPState.clear_selection_ranges(state.lsp)})
    end
  end

  defp shrink_selection(%{lsp: %{selection_chain: %{ranges: [_ | _]}}} = state) do
    # At innermost range, exit visual mode
    vim = VimState.transition(state.workspace.editing, :normal)

    %{
      %{state | workspace: MingaEditor.Session.State.set_editing(state.workspace, vim)}
      | lsp: LSPState.clear_selection_ranges(state.lsp)
    }
  end

  defp shrink_selection(%{workspace: %{buffers: %{active: buf}}} = state) when is_pid(buf) do
    if selection_range_client(state, buf) do
      NoticeWorkflow.publish(state, "No selection ranges to shrink")
    else
      origin = ParserQuery.file_origin(state, buf)

      SyntaxSelection.first_child(state, origin, fn
        state, {:ok, %{} = child} -> apply_syntax_range(state, origin, child)
        state, _miss -> {:abort, NoticeWorkflow.publish(state, "No selection ranges to shrink")}
      end)
    end
  end

  defp shrink_selection(state) do
    NoticeWorkflow.publish(state, "No selection ranges to shrink")
  end

  # Starts a smart-selection chain.
  # The language server answers when one serves the buffer; otherwise the syntax tree does.
  @spec start_selection_chain(state()) :: state()
  defp start_selection_chain(%{workspace: %{buffers: %{active: buf}}} = state) when is_pid(buf) do
    case selection_range_client(state, buf) do
      nil -> start_syntax_selection(state, ParserQuery.file_origin(state, buf))
      {client, encoding} -> request_selection_range(state, buf, client, encoding, :smart)
    end
  end

  defp start_selection_chain(state), do: selection_range(state)

  @spec start_syntax_selection(state(), ParserQuery.file_origin()) :: state()
  defp start_syntax_selection(state, %{marker: {_, _, cursor}} = origin) do
    SyntaxSelection.ranges(state, origin, current_selection(state, cursor), fn
      state, {:ok, [first | _] = ranges} ->
        case apply_syntax_range(state, origin, first) do
          {:resume, state} -> {:resume, put_selection_chain(state, ranges, origin.snapshot)}
          {:abort, _} = aborted -> aborted
        end

      state, _miss ->
        {:abort, NoticeWorkflow.publish(state, "No larger syntax node to select")}
    end)
  end

  @spec apply_syntax_range(state(), ParserQuery.file_origin(), SyntaxSelection.range()) ::
          {Ordered.outcome(), state()}
  defp apply_syntax_range(
         state,
         %{buffer: buffer, marker: {_, _, cursor}, snapshot: snapshot},
         range
       ) do
    case Buffer.move_to_if_snapshot(buffer, snapshot, {range.end_line, range.end_col}, cursor) do
      {:ok, _position} -> {:resume, enter_range_visual(state, range, {buffer, snapshot})}
      {:error, _reason} -> {:abort, state}
    end
  end

  # The Visual selection as inclusive, ordered positions, or the cursor when nothing is selected.
  @spec current_selection(state(), Buffer.position()) :: SyntaxSelection.selection()
  defp current_selection(state, cursor) do
    case MingaEditor.Editing.visual_anchor(state) do
      {_, _} = anchor -> {min(anchor, cursor), max(anchor, cursor)}
      nil -> {cursor, cursor}
    end
  end

  # The first language server on the buffer that answers selectionRange.
  # Linters and other servers without it do not count.
  @spec selection_range_client(state(), pid()) :: {pid(), PositionEncoding.encoding()} | nil
  defp selection_range_client(state, buf) do
    Enum.find_value(SyncServer.clients_for_buffer(buf, state.lsp.sync_table), fn client ->
      case Metadata.get(client) do
        %Metadata{selection_range?: true, encoding: encoding} -> {client, encoding}
        _not_capable_or_ready -> nil
      end
    end)
  end

  # The next step must still cover what is selected now; a selection grown by hand past it starts a new chain.
  @spec encloses_selection?(state(), SyntaxSelection.range(), Buffer.position()) :: boolean()
  defp encloses_selection?(state, range, cursor) do
    {sel_start, sel_end} = current_selection(state, cursor)

    {range.start_line, range.start_col} <= sel_start and
      {range.end_line, range.end_col} >= sel_end
  end

  # A chain's owner is checked separately; its next step must still start at the current anchor.
  @spec on_selection_step?(state(), map() | nil) :: boolean()
  defp on_selection_step?(state, %{} = range),
    do: visual_selection(state) == {{range.start_line, range.start_col}, :char}

  defp on_selection_step?(_state, _range), do: false

  # ── Call hierarchy ────────────────────────────────────────────────────────

  @doc "Sends a textDocument/prepareCallHierarchy request."
  @spec prepare_call_hierarchy(state()) :: state()
  def prepare_call_hierarchy(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def prepare_call_hierarchy(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        send_lsp_request(
          state,
          client,
          buf,
          "textDocument/prepareCallHierarchy",
          :prepare_call_hierarchy
        )
    end
  end

  @doc "Sends a textDocument/prepareCallHierarchy request for outgoing calls."
  @spec prepare_outgoing_call_hierarchy(state()) :: state()
  def prepare_outgoing_call_hierarchy(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def prepare_outgoing_call_hierarchy(%{workspace: %{buffers: %{active: buf}}} = state) do
    case lsp_client_for(state, buf) do
      nil ->
        NoticeWorkflow.publish(state, "No language server")

      client ->
        send_lsp_request(
          state,
          client,
          buf,
          "textDocument/prepareCallHierarchy",
          :prepare_outgoing_hierarchy
        )
    end
  end

  # ── Code lens ─────────────────────────────────────────────────────────────

  @doc "Sends a textDocument/codeLens request."
  @spec code_lens(state()) :: state()
  def code_lens(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def code_lens(%{workspace: %{buffers: %{active: buf}}} = state) do
    request_code_lens(state, lsp_client_for(state, buf), buf)
  end

  @spec request_code_lens(state(), pid() | nil, pid()) :: state()
  defp request_code_lens(state, nil, _buf), do: state

  defp request_code_lens(state, client, buf) do
    state
    |> request_code_lens_for_capability(
      client,
      supports_capability?(client, "codeLensProvider"),
      buf
    )
  end

  @spec request_code_lens_for_capability(state(), pid(), boolean(), pid()) :: state()
  defp request_code_lens_for_capability(state, _client, false, _buf), do: state

  defp request_code_lens_for_capability(state, client, true, buf) do
    case capture_lsp_origin(state, buf) do
      {:ok, path, snapshot, tab_id} ->
        uri = SyncServer.path_to_uri(path)
        params = %{"textDocument" => %{"uri" => uri}}

        {ref, worker} =
          SyncServer.request_document_async(
            buf,
            client,
            snapshot,
            "textDocument/codeLens",
            params,
            state.lsp.sync_server
          )

        track_response_request(state, ref, :code_lens, client, buf, snapshot, tab_id, nil)
        |> track_async_worker(ref, worker)

      :no_file ->
        NoticeWorkflow.publish(state, "Buffer has no file path")

      :stale ->
        state
    end
  end

  # ── Inlay hints ───────────────────────────────────────────────────────────

  @doc "Sends a textDocument/inlayHint request for the visible range."
  @spec inlay_hints(state()) :: state()
  def inlay_hints(%{workspace: %{buffers: %{active: nil}}} = state) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  def inlay_hints(%{workspace: %{buffers: %{active: buf}}} = state) do
    request_inlay_hints(state, lsp_client_for(state, buf), buf)
  end

  @spec request_inlay_hints(state(), pid() | nil, pid()) :: state()
  defp request_inlay_hints(state, nil, _buf), do: state

  defp request_inlay_hints(state, client, buf) do
    request_inlay_hints_for_capability(
      state,
      client,
      supports_capability?(client, "inlayHintProvider"),
      buf
    )
  end

  @spec request_inlay_hints_for_capability(state(), pid(), boolean(), pid()) :: state()
  defp request_inlay_hints_for_capability(state, _client, false, _buf), do: state

  defp request_inlay_hints_for_capability(state, client, true, buf) do
    case capture_lsp_origin(state, buf) do
      {:ok, path, snapshot, tab_id} ->
        viewport = effective_viewport(state)
        top = viewport.top
        rows = viewport.rows
        uri = SyncServer.path_to_uri(path)

        params = %{
          "textDocument" => %{"uri" => uri},
          "range" => %{
            "start" => %{"line" => top, "character" => 0},
            "end" => %{"line" => top + rows, "character" => 0}
          }
        }

        {ref, worker} =
          SyncServer.request_document_async(
            buf,
            client,
            snapshot,
            "textDocument/inlayHint",
            params,
            state.lsp.sync_server
          )

        %{state | lsp: LSPState.remember_inlay_viewport(state.lsp, top)}
        |> track_inlay_hint_request(ref, client, buf, snapshot, tab_id, top, rows)
        |> track_async_worker(ref, worker)

      _ ->
        state
    end
  end

  @inlay_hint_scroll_debounce_ms 200

  @doc """
  Schedules a debounced inlay hint request when the viewport scrolls.

  Only fires the request if the viewport top has actually changed since
  the last inlay hint request. Debounced at 200ms to avoid flooding
  during rapid scrolling.
  """
  @spec schedule_inlay_hints_on_scroll(state()) :: state()
  def schedule_inlay_hints_on_scroll(%{workspace: %{buffers: %{active: nil}}} = state), do: state

  def schedule_inlay_hints_on_scroll(state) do
    vp_top = effective_viewport_top(state)

    if vp_top == state.lsp.last_inlay_viewport_top or state.frontend.backend == :headless do
      state
    else
      # Cancel any pending timer
      state = cancel_inlay_hint_timer(state)

      timer =
        Process.send_after(self(), :inlay_hint_scroll_debounce, @inlay_hint_scroll_debounce_ms)

      %{state | lsp: (&LSPState.set_inlay_hint_timer(&1, timer, vp_top)).(state.lsp)}
    end
  end

  @spec cancel_inlay_hint_timer(state()) :: state()
  defp cancel_inlay_hint_timer(state) do
    {:cancel_timer, lsp, timer} = LSPState.cancel_inlay_hint_timer(state.lsp)
    cancel_timer(timer)
    %{state | lsp: lsp}
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)

  @spec effective_viewport(state()) :: MingaEditor.Viewport.t()
  defp effective_viewport(%EditorState{} = state) do
    MingaEditor.Session.State.current_viewport(state.workspace, state.frontend.terminal_viewport)
  end

  defp effective_viewport(state), do: state.frontend.terminal_viewport

  @spec effective_viewport_top(state()) :: non_neg_integer()
  defp effective_viewport_top(state), do: effective_viewport(state).top

  # ── Response handlers ──────────────────────────────────────────────────────

  @doc """
  Handles a textDocument/definition response.

  Parses Location or LocationLink results and navigates to the target.
  Sets the `'` mark before jumping so `''` returns to the previous position.
  """
  @spec handle_definition_response(
          state(),
          {:ok, term()} | {:error, term()},
          PositionEncoding.encoding()
        ) :: navigation_result()
  def handle_definition_response(state, response, encoding),
    do: handle_jump_response(state, response, encoding, "Definition", "No definition found")

  @spec handle_jump_response(
          state(),
          {:ok, term()} | {:error, term()},
          PositionEncoding.encoding(),
          String.t(),
          String.t()
        ) :: navigation_result()
  defp handle_jump_response(state, {:error, error}, _encoding, title, _missing) do
    message = "#{title} request failed"
    Log.debug(:lsp, "#{message}: #{inspect(error)}")
    {:failed, NoticeWorkflow.publish_failure(state, message)}
  end

  defp handle_jump_response(state, {:ok, result}, encoding, _title, missing) do
    case Location.navigation_target(result) do
      nil -> {:failed, NoticeWorkflow.publish(state, missing)}
      location -> jump_to_navigation_location(state, location, encoding)
    end
  end

  @doc """
  Handles a textDocument/definition response for peek.

  Parses the target location and shows a focused popup with nearby source lines.
  The popup exposes an Open action that jumps to the resolved target location.
  """
  @spec handle_peek_definition_response(
          state(),
          {:ok, term()} | {:error, term()},
          PositionEncoding.encoding()
        ) :: navigation_result()
  def handle_peek_definition_response(state, {:error, error}, _encoding) do
    Log.debug(:lsp, "Peek definition request failed: #{inspect(error)}")
    {:failed, NoticeWorkflow.publish_failure(state, "Peek definition request failed")}
  end

  def handle_peek_definition_response(state, {:ok, result}, encoding) do
    case Location.navigation_target(result) do
      nil ->
        {:failed, NoticeWorkflow.publish(state, "No definition found")}

      {uri, line, col} ->
        show_peek_definition_popup(state, uri, line, col, encoding)
    end
  end

  # ── References response ─────────────────────────────────────────────────────

  @doc """
  Handles a textDocument/references response.

  Domain effects are applied only while the correlated operation identity is active. A stale or
  replaced response is an identity-safe no-op.
  """
  @spec handle_references_response(
          state(),
          {:ok, term()} | {:error, term()},
          pos_integer()
        ) :: navigation_result()
  def handle_references_response(state, response, operation_id) do
    handle_references_response(state, response, operation_id, reference_encoding(state))
  end

  @doc "Handles a references response with the encoding negotiated for its request."
  @spec handle_references_response(
          state(),
          {:ok, term()} | {:error, term()},
          pos_integer(),
          PositionEncoding.encoding()
        ) :: navigation_result()
  def handle_references_response(state, response, operation_id, encoding) do
    handle_references_response(
      state,
      response,
      operation_id,
      encoding,
      NoticeWorkflow.current_source(state)
    )
  end

  @doc "Handles an admitted references response with its exact requesting source."
  @spec handle_references_response(
          state(),
          {:ok, term()} | {:error, term()},
          pos_integer(),
          PositionEncoding.encoding(),
          Notice.action_source() | nil
        ) :: navigation_result()
  def handle_references_response(state, response, operation_id, encoding, source)
      when encoding in [:utf8, :utf16, :utf32] do
    if OperationFeedback.active?(state.feedback.operation_feedback, operation_id) do
      do_handle_references_response(state, response, operation_id, encoding, source)
    else
      {:failed, state}
    end
  end

  @spec do_handle_references_response(
          state(),
          {:ok, term()} | {:error, term()},
          pos_integer(),
          PositionEncoding.encoding(),
          Notice.action_source() | nil
        ) :: navigation_result()
  defp do_handle_references_response(state, {:error, :timeout}, operation_id, _encoding, _source),
    do:
      {:failed, finish_references(state, operation_id, :timeout, "References request timed out")}

  defp do_handle_references_response(state, {:error, error}, operation_id, _encoding, _source) do
    Log.debug(:lsp, "References request failed: #{inspect(error)}")
    {:failed, finish_references(state, operation_id, :error, "References request failed")}
  end

  defp do_handle_references_response(state, {:ok, empty}, operation_id, _encoding, source)
       when empty in [nil, []],
       do: {:failed, no_references(state, operation_id, source)}

  defp do_handle_references_response(state, {:ok, [single]}, operation_id, encoding, source) do
    case Location.decode(single) do
      nil ->
        {:failed, no_references(state, operation_id, source)}

      {uri, line, col} ->
        {state, status, message} =
          case LspLocationNavigation.jump(
                 state,
                 SyncServer.uri_to_path(uri),
                 {line, col},
                 encoding
               ) do
            {:ok, state} ->
              {state, :success, "Reference found"}

            {:error, :target_changed, state} ->
              {state, :error, "Reference target changed"}

            {:error, reason, state} ->
              {state, :error, LspLocationNavigation.failure_message(reason)}
          end

        outcome = if status == :success, do: :applied, else: :failed
        {outcome, finish_references(state, operation_id, status, message)}
    end
  end

  defp do_handle_references_response(state, {:ok, locations}, operation_id, encoding, source)
       when is_list(locations) do
    items = locations_to_picker_items(locations, encoding, &Location.decode/1)
    finish_references_picker(state, operation_id, items, source)
  end

  @spec finish_references_picker(state(), pos_integer(), list(), Notice.action_source() | nil) ::
          navigation_result()
  defp finish_references_picker(state, operation_id, [], source),
    do: {:picker_failed, no_references(state, operation_id, source)}

  defp finish_references_picker(state, operation_id, items, _source) do
    count = length(items)

    case open_locations(state, items, "References (#{count})") do
      {:applied, state} ->
        message = "Found #{Plural.count(count, "reference", "references")}"
        {:applied, finish_references(state, operation_id, :success, message)}

      {:picker_failed, state} ->
        {:picker_failed,
         finish_references(state, operation_id, :error, "Could not open references picker")}
    end
  end

  @spec finish_references(state(), pos_integer(), Operation.terminal_status(), String.t()) ::
          state()
  defp finish_references(state, operation_id, status, message) do
    feedback =
      Feedback.accept_operation_feedback(
        state.feedback,
        OperationFeedback.finish(state.feedback.operation_feedback, operation_id, status, message)
      )

    %{state | feedback: feedback}
  end

  @spec open_locations(state(), list(), String.t()) :: {:applied | :picker_failed, state()}
  defp open_locations(state, items, title) do
    case PickerUI.open_result(state, LocationSource, %{locations: items, title: title}) do
      {:ok, opened} -> {:applied, opened}
      {:error, _reason, rejected} -> {:picker_failed, rejected}
    end
  end

  # The server found none: the operation ends, and the echo line names the next step instead of opening an empty list.
  @spec no_references(state(), pos_integer(), Notice.action_source() | nil) :: state()
  defp no_references(state, operation_id, source) do
    feedback =
      Feedback.accept_operation_feedback(
        state.feedback,
        OperationFeedback.finish(
          state.feedback.operation_feedback,
          operation_id,
          :success,
          "No references found"
        )
      )

    NoticeWorkflow.publish(
      %{state | feedback: feedback},
      "No references to #{symbol_at_source(source) || "this symbol"}",
      EmptyStateBuilder.next_steps([{:goto_definition, "go to definition"}]),
      source
    )
  end

  # ── Document highlight response ───────────────────────────────────────────

  @doc """
  Handles a textDocument/documentHighlight response.

  Stores the highlight ranges in `state.workspace.document_highlights` for the
  render pipeline to consume.
  """
  @spec handle_document_highlight_response(
          state(),
          {:ok, term()} | {:error, term()},
          LSPState.positioned_origin()
        ) :: state()
  def handle_document_highlight_response(state, {:ok, [_ | _] = highlights}, origin) do
    {doc, identity} = Buffer.snapshot_with_revision(origin.buffer)

    if identity == origin.identity do
      case DocumentHighlight.from_lsp(highlights, doc, origin.encoding) do
        [] -> set_document_highlights(state, nil)
        ranges -> set_document_highlights(state, {origin.buffer, identity, ranges})
      end
    else
      state
    end
  catch
    :exit, _gone -> state
  end

  def handle_document_highlight_response(state, _empty_or_failed, _document),
    do: set_document_highlights(state, nil)

  # ── Code action response ──────────────────────────────────────────────────

  @doc """
  Handles a textDocument/codeAction response.

  Opens a picker with available code actions. Selecting an action applies
  its workspace edit or executes its command.
  """
  @spec handle_code_action_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_code_action_response(state, result),
    do: handle_code_action_response(state, result, nil, nil)

  @doc "Handles a code-action response with the exact producing document context."
  @spec handle_code_action_response(
          state(),
          {:ok, term()} | {:error, term()},
          DocumentContext.t() | nil
        ) :: state()
  def handle_code_action_response(state, result, context),
    do: handle_code_action_response(state, result, context, nil)

  @doc "Handles a code-action response with its producing context and pending generation."
  @spec handle_code_action_response(
          state(),
          {:ok, term()} | {:error, term()},
          DocumentContext.t() | nil,
          LSPState.workspace_generation() | nil
        ) :: state()
  def handle_code_action_response(state, result, context, generation) do
    handle_code_action_response(
      state,
      result,
      context,
      generation,
      NoticeWorkflow.current_source(state)
    )
  end

  @doc "Handles an admitted code action with its exact requesting source."
  @spec handle_code_action_response(
          state(),
          {:ok, term()} | {:error, term()},
          DocumentContext.t() | nil,
          LSPState.workspace_generation() | nil,
          Notice.action_source() | nil
        ) :: state()
  def handle_code_action_response(state, {:error, error}, _context, _generation, _source) do
    Log.debug(:lsp, "Code action request failed: #{inspect(error)}")
    NoticeWorkflow.publish_failure(state, "Code action request failed")
  end

  def handle_code_action_response(state, {:ok, nil}, _context, _generation, source),
    do: no_code_actions(state, "", source)

  def handle_code_action_response(state, {:ok, []}, _context, _generation, source),
    do: no_code_actions(state, "", source)

  def handle_code_action_response(state, {:ok, actions}, context, generation, _source)
      when is_list(actions) do
    PickerUI.open(state, MingaEditor.UI.Picker.CodeActionSource, %{
      actions: actions,
      document_context: context,
      workspace_generation: generation
    })
  end

  # ── Rename response ───────────────────────────────────────────────────────

  @doc """
  Handles a textDocument/prepareRename response.

  If the server confirms the position is renameable, enters command mode
  with the current symbol name pre-filled for the user to edit.
  """
  @spec handle_prepare_rename_response(
          state(),
          {:ok, term()} | {:error, term()},
          CommandState.rename_target(),
          PositionEncoding.encoding()
        ) :: state()
  def handle_prepare_rename_response(state, {:error, error}, _target, _encoding) do
    Log.debug(:lsp, "Prepare rename failed: #{inspect(error)}")
    NoticeWorkflow.publish(state, "Cannot rename at this position")
  end

  def handle_prepare_rename_response(state, {:ok, nil}, _target, _encoding) do
    NoticeWorkflow.publish(state, "Cannot rename at this position")
  end

  def handle_prepare_rename_response(state, {:ok, result}, target, encoding) do
    case extract_rename_placeholder(result, target, encoding) do
      {:ok, placeholder} ->
        command_state = CommandState.for_rename(placeholder, target)
        vim = VimState.transition(state.workspace.editing, :command, command_state)
        %{state | workspace: MingaEditor.Session.State.set_editing(state.workspace, vim)}

      :stale ->
        state
    end
  end

  @doc """
  Handles a textDocument/rename response.

  Workspace edits are applied only while the correlated operation identity is active. A stale or
  replaced response is an identity-safe no-op.
  """
  @spec handle_rename_response(state(), {:ok, term()} | {:error, term()}, pos_integer()) ::
          state()
  def handle_rename_response(state, response, operation_id) do
    handle_rename_response(state, response, operation_id, nil)
  end

  @doc "Handles a rename response using its captured producing document context."
  @spec handle_rename_response(
          state(),
          {:ok, term()} | {:error, term()},
          pos_integer(),
          DocumentContext.t() | nil
        ) :: state()
  def handle_rename_response(state, response, operation_id, context) do
    if OperationFeedback.active?(state.feedback.operation_feedback, operation_id) do
      do_handle_rename_response(state, response, operation_id, context)
    else
      state
    end
  end

  @spec do_handle_rename_response(
          state(),
          {:ok, term()} | {:error, term()},
          pos_integer(),
          DocumentContext.t() | nil
        ) ::
          state()
  defp do_handle_rename_response(state, {:error, :timeout}, operation_id, _context) do
    %{
      state
      | feedback:
          Feedback.accept_operation_feedback(
            state.feedback,
            OperationFeedback.finish(
              state.feedback.operation_feedback,
              operation_id,
              :timeout,
              "Rename timed out"
            )
          )
    }
  end

  defp do_handle_rename_response(state, {:error, error}, operation_id, _context) do
    Log.debug(:lsp, "Rename failed: #{inspect(error)}")

    %{
      state
      | feedback:
          Feedback.accept_operation_feedback(
            state.feedback,
            OperationFeedback.finish(
              state.feedback.operation_feedback,
              operation_id,
              :error,
              "Rename failed"
            )
          )
    }
  end

  defp do_handle_rename_response(state, {:ok, nil}, operation_id, _context) do
    %{
      state
      | feedback:
          Feedback.accept_operation_feedback(
            state.feedback,
            OperationFeedback.finish(
              state.feedback.operation_feedback,
              operation_id,
              :success,
              "Rename returned no edits"
            )
          )
    }
  end

  defp do_handle_rename_response(state, {:ok, workspace_edit}, operation_id, context) do
    case apply_workspace_edit_result(state, workspace_edit, "Rename", context) do
      {:ok, state, message} ->
        %{
          state
          | feedback:
              Feedback.accept_operation_feedback(
                state.feedback,
                OperationFeedback.finish(
                  state.feedback.operation_feedback,
                  operation_id,
                  :success,
                  message
                )
              )
        }

      {:error, state, message} ->
        %{
          state
          | feedback:
              Feedback.accept_operation_feedback(
                state.feedback,
                OperationFeedback.finish(
                  state.feedback.operation_feedback,
                  operation_id,
                  :error,
                  message
                )
              )
        }
    end
  end

  # ── Formatting response ──────────────────────────────────────────────────

  @doc "Handles a textDocument/formatting response with staleness guard."
  @spec handle_formatting_response(
          state(),
          {:ok, term()} | {:error, term()},
          pid(),
          Minga.Buffer.TextSnapshot.identity(),
          Minga.LSP.PositionEncoding.encoding()
        ) :: {state(), MingaEditor.Commands.BufferManagement.format_terminal()}
  def handle_formatting_response(state, {:error, reason}, _buf, _version, _encoding) do
    Log.warning(:lsp, "LSP formatting error: #{inspect(reason)}")

    {NoticeWorkflow.publish(
       state,
       "Format error: LSP request failed"
     ), {:failed, reason}}
  end

  def handle_formatting_response(state, {:ok, result}, buf, identity, encoding)
      when is_list(result) or is_nil(result) do
    if InFileReview.rejecting_buffer?(state, buf) do
      {NoticeWorkflow.publish(state, "Reject is writing this file, format skipped"), :stale}
    else
      commit_formatting_response(state, buf, result || [], identity, encoding)
    end
  end

  def handle_formatting_response(state, {:ok, malformed}, _buf, _version, _encoding) do
    Log.warning(:lsp, "Invalid LSP formatting response: #{inspect(malformed)}")

    {NoticeWorkflow.publish(state, "Invalid LSP formatting response skipped"),
     {:failed, :invalid_response}}
  end

  @spec commit_formatting_response(
          state(),
          pid(),
          [map()],
          Minga.Buffer.TextSnapshot.identity(),
          Minga.LSP.PositionEncoding.encoding()
        ) :: {state(), MingaEditor.Commands.BufferManagement.format_terminal()}
  defp commit_formatting_response(state, buf, edits, identity, encoding) do
    case Commands.Formatting.apply_lsp_edits(buf, edits, identity, encoding) do
      {:ok, _identity} when edits == [] ->
        {NoticeWorkflow.publish(state, "No formatting changes"), :unchanged}

      {:ok, committed_identity} ->
        {NoticeWorkflow.publish(state, "Formatted (LSP)"), {:committed, committed_identity}}

      {:error, :invalid_edits} ->
        {NoticeWorkflow.publish(state, "Invalid LSP formatting edits skipped"),
         {:failed, :invalid_edits}}

      {:error, :stale} ->
        {NoticeWorkflow.publish(state, "Buffer changed, format skipped"), :stale}

      {:error, :read_only} ->
        {NoticeWorkflow.publish(state, "Buffer is read-only, format skipped"),
         {:failed, :read_only}}

      {:error, :not_alive} ->
        {NoticeWorkflow.publish(state, "Buffer closed, format skipped"), {:failed, :not_alive}}
    end
  end

  # ── Type definition / Implementation responses ────────────────────────────

  @doc "Handles a textDocument/typeDefinition response (same format as definition)."
  @spec handle_type_definition_response(
          state(),
          {:ok, term()} | {:error, term()},
          PositionEncoding.encoding()
        ) :: navigation_result()
  def handle_type_definition_response(state, response, encoding),
    do:
      handle_jump_response(
        state,
        response,
        encoding,
        "Type definition",
        "No type definition found"
      )

  @doc "Handles a textDocument/implementation response (same format as definition)."
  @spec handle_implementation_response(
          state(),
          {:ok, term()} | {:error, term()},
          PositionEncoding.encoding()
        ) :: navigation_result()
  def handle_implementation_response(state, {:ok, [_, _ | _] = locations}, encoding) do
    case locations_to_picker_items(locations, encoding, &Location.navigation_target/1) do
      [] -> {:picker_failed, NoticeWorkflow.publish(state, "No implementation found")}
      items -> open_locations(state, items, "Implementations")
    end
  end

  def handle_implementation_response(state, response, encoding),
    do:
      handle_jump_response(state, response, encoding, "Implementation", "No implementation found")

  # ── Document symbol response ──────────────────────────────────────────────

  @doc "Handles a textDocument/documentSymbol response."
  @spec handle_document_symbol_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_document_symbol_response(state, {:error, error}) do
    Log.debug(:lsp, "Document symbol request failed: #{inspect(error)}")
    NoticeWorkflow.publish_failure(state, "Document symbol request failed")
  end

  def handle_document_symbol_response(state, {:ok, nil}) do
    NoticeWorkflow.publish(state, "No symbols found")
  end

  def handle_document_symbol_response(state, {:ok, []}) do
    NoticeWorkflow.publish(state, "No symbols found")
  end

  def handle_document_symbol_response(state, {:ok, symbols}) when is_list(symbols) do
    items = flatten_document_symbols(symbols, 0)

    case items do
      [] ->
        NoticeWorkflow.publish(state, "No symbols found")

      _ ->
        PickerUI.open(state, LocationSource, %{
          locations: items,
          title: "Document Symbols (#{Enum.count(items)})"
        })
    end
  end

  # ── Workspace symbol response ─────────────────────────────────────────────

  @doc "Handles a workspace/symbol response."
  @spec handle_workspace_symbol_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_workspace_symbol_response(state, {:error, error}) do
    Log.debug(:lsp, "Workspace symbol request failed: #{inspect(error)}")
    NoticeWorkflow.publish_failure(state, "Workspace symbol request failed")
  end

  def handle_workspace_symbol_response(state, {:ok, nil}) do
    NoticeWorkflow.publish(state, "No symbols found")
  end

  def handle_workspace_symbol_response(state, {:ok, []}) do
    NoticeWorkflow.publish(state, "No symbols found")
  end

  def handle_workspace_symbol_response(state, {:ok, symbols}) when is_list(symbols) do
    items = Enum.map(symbols, &workspace_symbol_to_location/1)

    case items do
      [] ->
        NoticeWorkflow.publish(state, "No symbols found")

      _ ->
        PickerUI.open(state, LocationSource, %{
          locations: items,
          title: "Workspace Symbols (#{Enum.count(items)})"
        })
    end
  end

  # ── Selection range response ──────────────────────────────────────────────

  @doc """
  Handles a textDocument/selectionRange response.

  Stores the selection range tree in state for expand/shrink navigation.
  Immediately expands to the first range, and routes admission rejections
  through the same settlement path as ordered smart selection.
  """
  @spec handle_selection_range_response(
          state(),
          {:ok, term()} | {:error, term()},
          LSPState.selection_origin()
        ) :: state()
  def handle_selection_range_response(state, response, origin) do
    {_outcome, state} = settle_selection_range(state, response, origin)
    state
  end

  @doc "Distinguishes a request refused before admission from a failure of a sent request."
  @spec settle_selection_range(
          state(),
          {:ok, term()} | {:error, term()},
          LSPState.selection_origin()
        ) ::
          {Ordered.outcome(), state()}
  def settle_selection_range(state, {:error, reason} = response, origin) do
    if !Map.get(origin, :admitted?, false) and selection_admission_rejection?(reason),
      do: settle_selection_range_rejection(state, reason, origin),
      else: settle_selection_range_response(state, response, origin)
  end

  def settle_selection_range(state, response, origin),
    do: settle_selection_range_response(state, response, origin)

  @doc """
  Settles a textDocument/selectionRange response and reports whether dependent
  queued/macro input may resume (`:resume`) or must abort (`:abort`).
  """
  @spec settle_selection_range_response(
          state(),
          {:ok, term()} | {:error, term()},
          LSPState.selection_origin()
        ) :: {Ordered.outcome(), state()}
  def settle_selection_range_response(state, response, %{document: document} = origin) do
    if selection_origin_current?(state, origin) and
         document.client in SyncServer.clients_for_buffer(document.buffer, state.lsp.sync_table) and
         Metadata.context_current?(document) do
      apply_selection_range_response(state, response, origin)
    else
      {:abort, state}
    end
  end

  @doc """
  Settles an un-admitted smart-selection request, falling back to syntax selection
  when a smart request loses its client cleanly at the captured position.
  """
  @spec settle_selection_range_rejection(state(), term(), LSPState.selection_origin()) ::
          {Ordered.outcome(), state()}
  def settle_selection_range_rejection(state, reason, %{document: document} = origin) do
    if selection_origin_current?(state, origin) and
         (document.client in SyncServer.clients_for_buffer(document.buffer, state.lsp.sync_table) or
            selection_syntax_fallback?(reason, origin) or
            reason in [:client_replaced, :client_unavailable] or
            match?({:client_exited, _}, reason)) do
      apply_selection_range_rejection(state, reason, origin)
    else
      {:abort, state}
    end
  end

  @selection_admission_reasons MapSet.new([
                                 :no_file_path,
                                 :client_not_ready,
                                 :client_unavailable,
                                 :client_replaced,
                                 :stale_document,
                                 :document_replaced,
                                 :unknown_document,
                                 :sync_unavailable,
                                 :sync_timeout
                               ])

  @spec selection_admission_rejection?(term()) :: boolean()
  defp selection_admission_rejection?({:client_exited, _reason}), do: true

  defp selection_admission_rejection?(reason),
    do: MapSet.member?(@selection_admission_reasons, reason)

  @spec apply_selection_range_rejection(state(), term(), LSPState.selection_origin()) ::
          {Ordered.outcome(), state()}
  defp apply_selection_range_rejection(state, reason, %{document: document} = origin) do
    if selection_syntax_fallback?(reason, origin) do
      fallback_to_syntax_selection(state, document, origin.cursor)
    else
      {:abort,
       NoticeWorkflow.publish_failure(state, document_rejection_message(:navigation, reason))}
    end
  end

  @spec fallback_to_syntax_selection(state(), DocumentContext.t(), Buffer.position()) ::
          {Ordered.outcome(), state()}
  defp fallback_to_syntax_selection(state, document, cursor) do
    marker = {DocumentContext.identity(document), cursor}
    syntax_origin = ParserQuery.file_origin(state, document.buffer, marker)

    if ParserQuery.current?(state, syntax_origin) do
      next = start_syntax_selection(state, syntax_origin)
      if Ordered.waiting?(next), do: {:resume, next}, else: {:abort, next}
    else
      {:abort,
       NoticeWorkflow.publish(
         state,
         "Selection range request rejected because the document changed"
       )}
    end
  end

  @spec selection_syntax_fallback?(term(), LSPState.selection_origin()) :: boolean()
  defp selection_syntax_fallback?(reason, %{fallback: :smart, document: %{client: client}}) do
    reason in [:client_replaced, :client_not_ready] or
      ((reason == :client_unavailable or match?({:client_exited, _}, reason)) and
         not Process.alive?(client))
  end

  defp selection_syntax_fallback?(_reason, _origin), do: false

  @spec apply_selection_range_response(
          state(),
          {:ok, term()} | {:error, term()},
          LSPState.selection_origin()
        ) :: {Ordered.outcome(), state()}
  defp apply_selection_range_response(state, {:error, error}, _origin) do
    Log.debug(:lsp, "Selection range request failed: #{inspect(error)}")
    {:abort, NoticeWorkflow.publish_failure(state, "Selection range request failed")}
  end

  defp apply_selection_range_response(state, {:ok, empty}, _origin) when empty in [nil, []] do
    {:abort, NoticeWorkflow.publish(state, "No selection ranges available")}
  end

  defp apply_selection_range_response(state, {:ok, [range]}, origin) when is_map(range) do
    %{document: document, cursor: cursor, sent_position: position} = origin
    decoded = decode_selection_from_document(range, document, position)

    case decoded do
      {:ok, []} ->
        {:abort, NoticeWorkflow.publish(state, "No selection ranges available")}

      {:ok, [first | _] = ranges} ->
        snapshot = DocumentContext.identity(document)

        case Buffer.move_to_if_snapshot(
               document.buffer,
               snapshot,
               {first.end_line, first.end_col},
               cursor
             ) do
          {:ok, _position} ->
            state =
              state
              |> enter_range_visual(first, {document.buffer, snapshot})
              |> put_selection_chain(ranges, snapshot)

            {:resume, state}

          {:error, _reason} ->
            {:abort, state}
        end

      :error ->
        {:abort, NoticeWorkflow.publish(state, "Invalid selection ranges")}
    end
  end

  defp apply_selection_range_response(state, {:ok, _invalid_shape}, _origin),
    do: {:abort, NoticeWorkflow.publish(state, "Invalid selection ranges")}

  # ── Call hierarchy response ───────────────────────────────────────────────

  @doc "Continues a prepared call hierarchy on the same client and exact source observation."
  @spec handle_prepare_hierarchy_response(
          state(),
          {:ok, term()} | {:error, term()},
          :prepare_call_hierarchy | :prepare_outgoing_hierarchy,
          LSPState.positioned_origin()
        ) :: state()
  def handle_prepare_hierarchy_response(state, {:error, error}, _kind, _origin) do
    Log.debug(:lsp, "Call hierarchy request failed: #{inspect(error)}")
    NoticeWorkflow.publish_failure(state, "Call hierarchy request failed")
  end

  def handle_prepare_hierarchy_response(state, {:ok, [item | _]}, kind, origin) do
    {method, response_kind} =
      case kind do
        :prepare_call_hierarchy -> {"callHierarchy/incomingCalls", :incoming_calls}
        :prepare_outgoing_hierarchy -> {"callHierarchy/outgoingCalls", :outgoing_calls}
      end

    queue_positioned_request(
      state,
      Map.delete(origin, :admitted_context),
      method,
      %{"item" => item},
      response_kind
    )
  end

  def handle_prepare_hierarchy_response(state, {:ok, _empty}, _kind, _origin),
    do: NoticeWorkflow.publish(state, "No call hierarchy available")

  @doc "Handles a callHierarchy/incomingCalls response."
  @spec handle_incoming_calls_response(
          state(),
          {:ok, term()} | {:error, term()},
          PositionEncoding.encoding()
        ) :: state()
  def handle_incoming_calls_response(state, {:error, _}, _encoding) do
    NoticeWorkflow.publish_failure(state, "Failed to fetch incoming calls")
  end

  def handle_incoming_calls_response(state, {:ok, nil}, _encoding) do
    NoticeWorkflow.publish(state, "No incoming calls")
  end

  def handle_incoming_calls_response(state, {:ok, []}, _encoding) do
    NoticeWorkflow.publish(state, "No incoming calls")
  end

  def handle_incoming_calls_response(state, {:ok, calls}, encoding) when is_list(calls) do
    items =
      Enum.map(calls, fn call ->
        from = call["from"]
        uri = from["uri"]
        range = from["range"]
        {line, col} = Location.range_start(range["start"])
        path = SyncServer.uri_to_path(uri)
        name = from["name"]
        detail = Map.get(from, "detail", "")
        label = if detail != "", do: "#{name} (#{detail})", else: name
        {path, line, col, label, %{lsp_encoding: encoding}}
      end)

    PickerUI.open(state, LocationSource, %{locations: items, title: "Incoming Calls"})
  end

  @doc "Handles a callHierarchy/outgoingCalls response."
  @spec handle_outgoing_calls_response(
          state(),
          {:ok, term()} | {:error, term()},
          PositionEncoding.encoding()
        ) :: state()
  def handle_outgoing_calls_response(state, {:error, _}, _encoding) do
    NoticeWorkflow.publish_failure(state, "Failed to fetch outgoing calls")
  end

  def handle_outgoing_calls_response(state, {:ok, nil}, _encoding) do
    NoticeWorkflow.publish(state, "No outgoing calls")
  end

  def handle_outgoing_calls_response(state, {:ok, []}, _encoding) do
    NoticeWorkflow.publish(state, "No outgoing calls")
  end

  def handle_outgoing_calls_response(state, {:ok, calls}, encoding) when is_list(calls) do
    items =
      Enum.map(calls, fn call ->
        to = call["to"]
        uri = to["uri"]
        range = to["range"]
        {line, col} = Location.range_start(range["start"])
        path = SyncServer.uri_to_path(uri)
        name = to["name"]
        detail = Map.get(to, "detail", "")
        label = if detail != "", do: "#{name} (#{detail})", else: name
        {path, line, col, label, %{lsp_encoding: encoding}}
      end)

    PickerUI.open(state, LocationSource, %{locations: items, title: "Outgoing Calls"})
  end

  @doc "Handles a textDocument/codeLens response (stores for rendering)."
  @spec handle_code_lens_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_code_lens_response(state, result), do: handle_code_lens_response(state, result, nil)

  @spec handle_code_lens_response(
          state(),
          {:ok, term()} | {:error, term()},
          {pid(), pid(), TextSnapshot.identity(), MingaEditor.State.Tab.id() | nil} | nil
        ) :: state()
  def handle_code_lens_response(state, {:error, _}, _origin) do
    Log.debug(:lsp, "Code lens request failed")
    state
  end

  def handle_code_lens_response(state, {:ok, nil}, _origin), do: clear_code_lenses(state)
  def handle_code_lens_response(state, {:ok, []}, _origin), do: clear_code_lenses(state)

  def handle_code_lens_response(state, {:ok, lenses}, origin) when is_list(lenses) do
    {resolved, unresolved} =
      Enum.split_with(lenses, fn lens -> lens["command"] != nil end)

    state = resolve_code_lenses(state, unresolved, origin)

    parsed =
      Enum.map(resolved, fn lens ->
        range = lens["range"]
        {line, _col} = Location.range_start(range["start"])
        command = lens["command"]
        title = if command, do: command["title"], else: nil
        %{line: line, title: title, data: lens}
      end)
      |> Enum.filter(fn l -> l.title != nil end)

    state =
      %{state | lsp: (&LSPState.set_code_lenses(&1, parsed)).(state.lsp)}

    LspDecorations.apply_code_lenses(state)
  end

  def handle_code_lens_response(state, {:ok, _}, _origin), do: state

  defp clear_code_lenses(state) do
    %{state | lsp: LSPState.set_code_lenses(state.lsp, [])}
    |> LspDecorations.apply_code_lenses()
  end

  # ── Inlay hint response ──────────────────────────────────────────────────

  @doc "Handles a textDocument/inlayHint response (stores for rendering)."
  @spec handle_inlay_hint_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_inlay_hint_response(state, {:error, _}) do
    Log.debug(:lsp, "Inlay hint request failed")
    state
  end

  def handle_inlay_hint_response(state, {:ok, nil}), do: clear_inlay_hints(state)
  def handle_inlay_hint_response(state, {:ok, []}), do: clear_inlay_hints(state)

  def handle_inlay_hint_response(state, {:ok, hints}) when is_list(hints) do
    parsed =
      Enum.map(hints, fn hint ->
        pos = hint["position"]
        label = extract_inlay_label(hint["label"])

        kind =
          case hint["kind"] do
            1 -> :type
            2 -> :parameter
            _ -> :other
          end

        %{
          line: pos["line"],
          col: pos["character"],
          label: label,
          kind: kind,
          padding_left: Map.get(hint, "paddingLeft", false),
          padding_right: Map.get(hint, "paddingRight", false)
        }
      end)

    state =
      %{state | lsp: (&LSPState.set_inlay_hints(&1, parsed)).(state.lsp)}

    LspDecorations.apply_inlay_hints(state)
  end

  def handle_inlay_hint_response(state, {:ok, _}), do: state

  defp clear_inlay_hints(state) do
    %{state | lsp: LSPState.set_inlay_hints(state.lsp, [])}
    |> LspDecorations.apply_inlay_hints()
  end

  # ── WorkspaceEdit application ─────────────────────────────────────────────

  @doc """
  Applies a WorkspaceEdit to the editor, opening/modifying buffers as needed.

  Returns updated state with a status message indicating success or failure.
  """
  @spec apply_workspace_edit(state(), map(), String.t()) :: state()
  def apply_workspace_edit(state, workspace_edit, label) do
    apply_workspace_edit(state, workspace_edit, label, nil)
  end

  @doc "Applies a WorkspaceEdit using the captured producing-client document context."
  @spec apply_workspace_edit(state(), map(), String.t(), DocumentContext.t() | nil) :: state()
  def apply_workspace_edit(state, workspace_edit, label, context) do
    case apply_workspace_edit_result(state, workspace_edit, label, context) do
      {:ok, state, message} ->
        NoticeWorkflow.publish(state, message)

      {:error, state, message} ->
        NoticeWorkflow.publish(state, message)
    end
  end

  @doc "Applies a WorkspaceEdit and returns a terminal result before any follow-on command."
  @spec apply_workspace_edit_result(
          state(),
          map(),
          String.t(),
          DocumentContext.t() | nil
        ) ::
          {:ok, state(), String.t()} | {:error, state(), String.t()}
  def apply_workspace_edit_result(state, workspace_edit, label, context \\ nil) do
    with :ok <- validate_workspace_origin(state, context),
         {:ok, documents} <- WorkspaceEdit.parse(workspace_edit) do
      state
      |> apply_file_edits(documents, label, context)
      |> workspace_edit_result(label)
    else
      {:error, reason} ->
        {:error, state, "#{label}: could not apply edits (#{format_workspace_error(reason)})"}
    end
  end

  @spec apply_file_edits(
          state(),
          [WorkspaceEdit.Document.t()],
          String.t(),
          DocumentContext.t() | nil
        ) ::
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]}
  defp apply_file_edits(state, [], _label, _context), do: {state, 0, 0, 0, []}

  defp apply_file_edits(state, file_edits, label, context) do
    {state, requested_files, file_count, edit_count, errors} =
      Enum.reduce(file_edits, {state, 0, 0, 0, []}, fn document, counts ->
        apply_single_file_edit(document, counts, label, context)
      end)

    {state, requested_files, file_count, edit_count, Enum.reverse(errors)}
  end

  @spec workspace_edit_result(
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]},
          String.t()
        ) :: {:ok, state(), String.t()} | {:error, state(), String.t()}
  defp workspace_edit_result({state, 0, 0, 0, []}, label) do
    {:ok, state, "#{label}: no edits to apply"}
  end

  defp workspace_edit_result({state, _requested_files, 0, 0, []}, label) do
    {:ok, state, "#{label}: no edits to apply"}
  end

  defp workspace_edit_result({state, _requested_files, 0, 0, errors}, label) do
    {:error, state, "#{label}: could not apply edits; #{Enum.join(errors, "; ")}"}
  end

  defp workspace_edit_result({state, requested_files, file_count, edit_count, errors}, label)
       when file_count < requested_files do
    {:error, state,
     "#{label}: applied #{Plural.count(edit_count, "edit", "edits")} across #{file_count} of #{Plural.count(requested_files, "file", "files")}; failed: #{Enum.join(errors, "; ")}"}
  end

  defp workspace_edit_result({state, _requested_files, file_count, edit_count, []}, label) do
    {:ok, state,
     "#{label}: applied #{Plural.count(edit_count, "edit", "edits")} across #{Plural.count(file_count, "file", "files")}"}
  end

  @spec apply_single_file_edit(
          WorkspaceEdit.Document.t(),
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]},
          String.t(),
          DocumentContext.t() | nil
        ) ::
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]}
  defp apply_single_file_edit(
         %WorkspaceEdit.Document{edits: [], version: nil},
         counts,
         _label,
         _context
       ),
       do: counts

  defp apply_single_file_edit(
         %WorkspaceEdit.Document{edits: []} = document,
         counts,
         label,
         context
       ) do
    validate_empty_file_edit(document, counts, label, context)
  end

  defp apply_single_file_edit(
         %WorkspaceEdit.Document{} = document,
         {st, requested, fc, ec, errors},
         label,
         context
       ) do
    case open_edit_target(st, document, context) do
      {:ok, st, pid, acquisition} ->
        counts = {st, requested + 1, fc, ec, errors}
        apply_buffer_edits(pid, document, counts, label, context, acquisition)

      {:error, reason} ->
        Log.warning(:lsp, "#{label}: could not open target #{document.path}: #{inspect(reason)}")

        {st, requested + 1, fc, ec,
         ["#{document.path}: #{format_workspace_error(reason)}" | errors]}
    end
  end

  @spec validate_empty_file_edit(
          WorkspaceEdit.Document.t(),
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]},
          String.t(),
          DocumentContext.t() | nil
        ) ::
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]}
  defp validate_empty_file_edit(
         %WorkspaceEdit.Document{} = document,
         {state, requested, file_count, edit_count, errors} = counts,
         label,
         context
       ) do
    validation =
      case Buffer.editable_file_owner(document.path) do
        {:ok, pid} ->
          validate_target_version(context, document, pid, Buffer.text_snapshot(pid), :existing)

        :not_found ->
          {:error, :unknown_document_version}

        {:error, _reason} = error ->
          error
      end

    case validation do
      :ok ->
        counts

      {:error, reason} ->
        empty_file_edit_error(
          document,
          {state, requested + 1, file_count, edit_count, errors},
          label,
          reason
        )
    end
  catch
    :exit, reason ->
      empty_file_edit_error(
        document,
        {state, requested + 1, file_count, edit_count, errors},
        label,
        {:buffer_unavailable, reason}
      )
  end

  @spec empty_file_edit_error(
          WorkspaceEdit.Document.t(),
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]},
          String.t(),
          term()
        ) ::
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]}
  defp empty_file_edit_error(
         document,
         {state, requested, file_count, edit_count, errors},
         label,
         reason
       ) do
    Log.warning(
      :lsp,
      "#{label}: could not validate empty edit for #{document.path}: #{inspect(reason)}"
    )

    {state, requested, file_count, edit_count,
     ["#{document.path}: #{format_workspace_error(reason)}" | errors]}
  end

  @spec apply_buffer_edits(
          pid(),
          WorkspaceEdit.Document.t(),
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]},
          String.t(),
          DocumentContext.t() | nil,
          :existing | :started
        ) ::
          {state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), [String.t()]}
  defp apply_buffer_edits(
         pid,
         %WorkspaceEdit.Document{} = document,
         {state, requested, file_count, edit_count, errors},
         label,
         context,
         acquisition
       ) do
    text = Buffer.text_snapshot(pid)
    encoding = if context, do: context.encoding, else: :utf16

    with :ok <- validate_target_path(document.path, text.file_path),
         :ok <- validate_target_version(context, document, pid, text, acquisition),
         {:ok, _new_revision} <-
           BufferEdit.apply(pid, text, document.edits, encoding, :lsp) do
      {state, requested, file_count + 1, edit_count + Enum.count(document.edits), errors}
    else
      {:error, reason} ->
        Log.warning(
          :lsp,
          "#{label}: could not apply edits to #{document.path}: #{inspect(reason)}"
        )

        {state, requested, file_count, edit_count,
         ["#{document.path}: #{format_workspace_error(reason)}" | errors]}
    end
  catch
    :exit, reason ->
      Log.warning(:lsp, "#{label}: buffer unavailable for #{document.path}: #{inspect(reason)}")

      {state, requested, file_count, edit_count,
       ["#{document.path}: buffer unavailable (#{inspect(reason)})" | errors]}
  end

  @spec validate_workspace_origin(state(), DocumentContext.t() | nil) :: :ok | {:error, atom()}
  defp validate_workspace_origin(_state, nil), do: :ok

  defp validate_workspace_origin(state, %DocumentContext{} = context) do
    if state.workspace.buffers.active == context.buffer and Metadata.context_current?(context) and
         context.client in SyncServer.clients_for_buffer(context.buffer, state.lsp.sync_table) and
         Buffer.sync_revision(context.buffer) ==
           {context.buffer_revision, context.buffer_sequence} do
      :ok
    else
      {:error, :stale_origin}
    end
  catch
    :exit, _ -> {:error, :stale_origin}
  end

  @spec validate_target_path(String.t(), String.t() | nil) :: :ok | {:error, :stale_target}
  defp validate_target_path(path, path), do: :ok

  defp validate_target_path(path, observed) when is_binary(observed) do
    if Buffer.file_identity(path) == Buffer.file_identity(observed),
      do: :ok,
      else: {:error, :stale_target}
  end

  defp validate_target_path(_path, nil), do: {:error, :stale_target}

  # Numeric versions still need the captured file owner: didOpen restarts the
  # same URI at version 1 when another buffer replaces it.
  @spec validate_target_version(
          DocumentContext.t() | nil,
          WorkspaceEdit.Document.t(),
          pid(),
          TextSnapshot.t(),
          :existing | :started
        ) :: :ok | {:error, atom()}
  defp validate_target_version(
         nil,
         %WorkspaceEdit.Document{version: nil},
         _pid,
         _text,
         _acquisition
       ),
       do: :ok

  defp validate_target_version(
         %DocumentContext{} = context,
         %WorkspaceEdit.Document{version: nil} = document,
         pid,
         %TextSnapshot{} = text,
         acquisition
       ) do
    observed = Map.get(context.open_targets, Buffer.file_identity(document.path))

    case {observed, synchronized_target(context, document, pid)} do
      {:unavailable, _baseline} ->
        {:error, :stale_target}

      {{owner, {path, _, _}}, _baseline} when owner != pid or path != text.file_path ->
        {:error, :stale_target}

      {_observed, %OpenDocument{buffer: buffer} = baseline} when is_pid(buffer) ->
        case OpenDocument.validate(baseline, baseline.version, pid, text.version, text.sequence) do
          :ok -> :ok
          {:error, _reason} -> {:error, :stale_target}
        end

      {_observed, _baseline} ->
        validate_local_target(context, document, pid, text, acquisition)
    end
  end

  defp validate_target_version(
         %DocumentContext{} = context,
         %WorkspaceEdit.Document{path: path, uri: uri, version: version},
         pid,
         %TextSnapshot{file_path: file_path, version: revision, sequence: sequence},
         :existing
       ) do
    case Map.get(context.open_targets, Buffer.file_identity(path)) do
      {^pid, {^file_path, _, _}} ->
        Metadata.validate_document_version(context.client, uri, version, pid, revision, sequence)

      _changed ->
        {:error, :stale_target}
    end
  end

  defp validate_target_version(_context, %WorkspaceEdit.Document{}, _pid, _text, _acquisition),
    do: {:error, :unknown_document_version}

  @spec synchronized_target(DocumentContext.t(), WorkspaceEdit.Document.t(), pid()) ::
          OpenDocument.t() | nil
  defp synchronized_target(context, document, pid) do
    case Map.fetch(context.workspace_baselines, document.uri) do
      {:ok, baseline} ->
        baseline

      :error ->
        synchronized_alias(context, document.path, pid)
    end
  end

  @spec synchronized_alias(DocumentContext.t(), String.t(), pid()) :: OpenDocument.t() | nil
  defp synchronized_alias(context, path, pid) do
    # An alternate URI may name the same observed local file. Do not
    # reuse a server record merely because the buffer has the same PID.
    case Map.get(context.open_targets, Buffer.file_identity(path)) do
      {^pid, _identity} ->
        Enum.find_value(context.workspace_baselines, fn
          {_uri, %OpenDocument{buffer: ^pid} = baseline} -> baseline
          _other -> nil
        end)

      _unobserved ->
        nil
    end
  end

  @spec validate_local_target(
          DocumentContext.t(),
          WorkspaceEdit.Document.t(),
          pid(),
          TextSnapshot.t(),
          :existing | :started
        ) :: :ok | {:error, :stale_target}
  defp validate_local_target(context, document, pid, text, acquisition) do
    identity = TextSnapshot.identity(text)

    case Map.fetch(context.open_targets, Buffer.file_identity(document.path)) do
      {:ok, {^pid, ^identity}} -> :ok
      {:ok, _changed} -> {:error, :stale_target}
      :error when acquisition == :started -> :ok
      :error -> {:error, :stale_target}
    end
  end

  @spec capture_open_targets(state()) :: DocumentContext.open_targets()
  defp capture_open_targets(state) do
    Enum.reduce(BufferRegistry.buffer_inventory(state), %{}, &capture_open_target/2)
  end

  @spec capture_open_target(pid(), DocumentContext.open_targets()) ::
          DocumentContext.open_targets()
  defp capture_open_target(buffer, targets) do
    keys = Buffer.file_identities(buffer)

    case observe_target(buffer, keys) do
      {key, identity} ->
        Map.update(targets, key, {buffer, identity}, fn _other -> :unavailable end)

      nil ->
        Enum.reduce(keys, targets, &Map.put(&2, &1, :unavailable))
    end
  end

  @spec observe_target(pid(), [String.t()]) :: {String.t(), TextSnapshot.identity()} | nil
  defp observe_target(_buffer, []), do: nil

  defp observe_target(buffer, _keys) do
    case Buffer.file_sync_revision(buffer) do
      {path, _, _} = identity when is_binary(path) ->
        {Buffer.file_identity(path), identity}

      _scratch ->
        nil
    end
  catch
    :exit, _reason -> nil
  end

  @spec known_open_target?(DocumentContext.t() | nil, WorkspaceEdit.Document.t()) :: boolean()
  defp known_open_target?(
         %DocumentContext{} = context,
         %WorkspaceEdit.Document{} = document
       ) do
    match?(
      %OpenDocument{buffer: buffer} when is_pid(buffer),
      Map.get(context.workspace_baselines, document.uri)
    ) or
      Map.has_key?(context.open_targets, Buffer.file_identity(document.path))
  end

  defp known_open_target?(_context, _document), do: false

  @spec open_edit_target(state(), WorkspaceEdit.Document.t(), DocumentContext.t() | nil) ::
          {:ok, state(), pid(), :existing | :started} | {:error, term()}
  defp open_edit_target(state, document, context) do
    case Buffer.editable_file_owner(document.path) do
      {:ok, buffer} ->
        {:ok, register_edit_target(state, buffer), buffer, :existing}

      :not_found ->
        cond do
          known_open_target?(context, document) -> {:error, :stale_target}
          is_nil(document.version) -> acquire_edit_target(state, document.path)
          true -> {:error, :unknown_document_version}
        end

      {:error, _reason} = error ->
        error
    end
  end

  @spec acquire_edit_target(state(), String.t()) ::
          {:ok, state(), pid(), :existing | :started} | {:error, term()}
  defp acquire_edit_target(state, path) do
    options = state.interaction.options_server || Minga.Config.Options.default_server()

    case MingaEditor.HugeFile.oversize(path, MingaEditor.HugeFile.limit(options)) do
      :ok ->
        case Buffer.acquire_file(path, state.extension_surfaces.events_registry,
               options_server: options
             ) do
          {:ok, buffer, acquisition} ->
            {:ok, register_edit_target(state, buffer), buffer, acquisition}

          {:error, _reason} ->
            {:error, :target_unavailable}
        end

      {:refuse, _, _} ->
        {:error, :target_unavailable}
    end
  end

  @spec register_edit_target(state(), pid()) :: state()
  defp register_edit_target(state, buffer) do
    if buffer in state.workspace.buffers.list,
      do: state,
      else: BufferRegistry.add_background_buffer(state, buffer)
  end

  @spec format_workspace_error(term()) :: String.t()
  defp format_workspace_error(:unsupported_resource_operation),
    do: "unsupported resource operation"

  defp format_workspace_error(:stale_origin), do: "source document changed"
  defp format_workspace_error(:stale_target), do: "target document changed"
  defp format_workspace_error(:target_unavailable), do: "could not open buffer"
  defp format_workspace_error(reason), do: inspect(reason)

  # ── Hover text extraction ──────────────────────────────────────────────────

  @doc """
  Extracts plain text from LSP hover contents.

  Handles MarkupContent (`%{"kind" => ..., "value" => ...}`), plain strings,
  and MarkedString arrays. Strips markdown fences for readability.
  """
  @spec extract_hover_text(term()) :: String.t()
  def extract_hover_text(%{"kind" => _, "value" => value}) when is_binary(value) do
    strip_markdown(value)
  end

  def extract_hover_text(text) when is_binary(text) do
    strip_markdown(text)
  end

  def extract_hover_text(items) when is_list(items) do
    items
    |> Enum.map(&extract_hover_text/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" | ")
  end

  def extract_hover_text(%{"language" => _, "value" => value}) when is_binary(value) do
    String.trim(value)
  end

  def extract_hover_text(_), do: ""

  # ── Private ────────────────────────────────────────────────────────────────

  @spec supports_capability?(GenServer.server(), String.t()) :: boolean()
  defp supports_capability?(client, key) when is_pid(client) do
    case Metadata.get(client) do
      %Metadata{capabilities: caps} ->
        provider = caps[key]
        provider == true or is_map(provider)

      nil ->
        false
    end
  end

  @spec lsp_client_for(state(), pid()) :: pid() | nil
  defp lsp_client_for(state, buffer_pid) do
    case SyncServer.clients_for_buffer(buffer_pid, state.lsp.sync_table) do
      [client | _] -> client
      [] -> nil
    end
  end

  @spec reference_encoding(state()) :: PositionEncoding.encoding()
  defp reference_encoding(%{workspace: %{buffers: %{active: buffer}}} = state)
       when is_pid(buffer) do
    case lsp_client_for(state, buffer) do
      nil ->
        :utf16

      client ->
        case Metadata.get(client) do
          %Metadata{encoding: encoding} -> encoding
          nil -> :utf16
        end
    end
  end

  defp reference_encoding(_state), do: :utf16

  @spec send_navigation_request(state(), pid(), pid(), String.t(), LSPState.navigation_kind()) ::
          state()
  defp send_navigation_request(state, client, buffer, method, kind) do
    case queue_navigation(state.lsp.sync_server, buffer, client, method) do
      {:ok, ref, worker, document, cursor} ->
        track_navigation(state, ref, worker, kind, document, cursor)

      {:error, reason} ->
        navigation_request_rejected(state, reason)
    end
  end

  @spec queue_navigation(GenServer.server(), pid(), pid(), String.t()) ::
          {:ok, reference(), pid(), DocumentContext.t(), Buffer.position()} | {:error, atom()}
  defp queue_navigation(sync_server, buffer, client, method) do
    with {{path, version, sequence} = identity, cursor, text, [point]} when is_binary(path) <-
           Buffer.cursor_offsets(buffer),
         {:ok, encoding} <- ready_client_encoding(client) do
      uri = SyncServer.path_to_uri(path)
      [position] = TextEdit.positions_at(text, [point], encoding)
      params = %{"textDocument" => %{"uri" => uri}, "position" => position}

      params =
        if method == "textDocument/references",
          do: Map.put(params, "context", %{"includeDeclaration" => true}),
          else: params

      {ref, worker} =
        SyncServer.request_document_async(buffer, client, identity, method, params, sync_server)

      document = %DocumentContext{
        client: client,
        buffer: buffer,
        uri: uri,
        buffer_file_path: path,
        buffer_revision: version,
        buffer_sequence: sequence,
        lsp_version: 1,
        encoding: encoding
      }

      {:ok, ref, worker, document, cursor}
    else
      {{nil, _, _}, _cursor, _text, _points} -> {:error, :no_file_path}
      {:error, _reason} = error -> error
    end
  end

  @spec ready_client_encoding(pid()) :: {:ok, PositionEncoding.encoding()} | {:error, atom()}
  defp ready_client_encoding(client) when is_pid(client) do
    if Process.alive?(client) do
      case Metadata.get(client) do
        %Metadata{encoding: encoding} -> {:ok, encoding}
        nil -> {:error, :client_not_ready}
      end
    else
      {:error, :client_unavailable}
    end
  end

  @spec track_navigation(
          state(),
          reference(),
          pid(),
          LSPState.navigation_kind(),
          DocumentContext.t(),
          Buffer.Document.position()
        ) :: state()
  defp track_navigation(state, ref, worker, kind, document, cursor) do
    state = Ordered.track_focus(state)

    lsp =
      state.lsp
      |> LSPState.track_navigation_request(
        ref,
        kind,
        document,
        active_tab_id(state),
        cursor,
        Ordered.focus_stamp(state)
      )
      |> LSPState.track_async_worker(ref, worker)

    Ordered.await(%{state | lsp: lsp}, {:navigation, ref}, 5_000, fn state, reason ->
      LspEventHandler.abandon_navigation(state, ref, reason)
    end)
  end

  @doc "Publishes rejection feedback and cleans up active operation state when async navigation admission fails."
  @spec handle_rejected_navigation(state(), LSPState.navigation_kind(), term()) :: state()
  def handle_rejected_navigation(state, kind, {:client_exited, _reason}),
    do: handle_rejected_navigation(state, kind, :client_unavailable)

  def handle_rejected_navigation(state, {:references, operation_id}, reason) do
    message = navigation_rejection_message(reason)
    status = if reason == :stale_document, do: :stale, else: :error

    operation_feedback =
      OperationFeedback.finish(state.feedback.operation_feedback, operation_id, status, message)

    %{state | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)}
    |> NoticeWorkflow.publish(message)
  end

  def handle_rejected_navigation(state, _kind, reason),
    do: navigation_request_rejected(state, reason)

  @doc "Formats a user-visible rejection notice when async document admission fails."
  @spec document_rejection_message(:code_action | :rename | :navigation | :format, term()) ::
          String.t()
  def document_rejection_message(:code_action, :stale_document),
    do: "Code action request rejected because the document changed"

  def document_rejection_message(:rename, :stale_document),
    do: "Rename request rejected because the document changed"

  def document_rejection_message(:format, {:client_exited, _reason}),
    do: document_rejection_message(:format, :client_unavailable)

  def document_rejection_message(:format, reason) when is_atom(reason),
    do: "Format request rejected: #{reason}"

  def document_rejection_message(:format, reason),
    do: "Format request rejected: #{inspect(reason)}"

  def document_rejection_message(_kind, reason),
    do: navigation_rejection_message(reason)

  @doc "Publishes a user-visible notice when async formatting admission fails before reaching the server."
  @spec handle_rejected_formatting(state(), term()) :: state()
  def handle_rejected_formatting(state, reason),
    do: NoticeWorkflow.publish(state, document_rejection_message(:format, reason))

  @spec navigation_request_rejected(state(), atom()) :: state()
  defp navigation_request_rejected(state, reason),
    do: NoticeWorkflow.publish(state, navigation_rejection_message(reason))

  @spec navigation_rejection_message(term()) :: String.t()
  defp navigation_rejection_message(:no_file_path), do: "Buffer has no file path"
  defp navigation_rejection_message(:client_not_ready), do: "Language server is not ready"

  defp navigation_rejection_message(reason)
       when reason in [:client_unavailable, :client_replaced],
       do: "Language server is unavailable"

  defp navigation_rejection_message({:client_exited, _reason}),
    do: navigation_rejection_message(:client_unavailable)

  defp navigation_rejection_message(:stale_document),
    do: "Navigation request rejected because the document changed"

  defp navigation_rejection_message(:sync_unavailable),
    do: "Language server synchronization is unavailable"

  defp navigation_rejection_message(:sync_timeout),
    do: "Navigation request admission timed out"

  defp navigation_rejection_message(_reason),
    do: "Language server is not synchronized with this buffer"

  @doc "Checks focus and selection and leaves any current ordered input wait in control."
  @spec focus_fence_current?(state(), LSPState.focus_fence() | nil) :: boolean()
  def focus_fence_current?(_state, nil), do: true

  def focus_fence_current?(state, %{focus: focus, mode: mode, visual: visual, key_prefix: prefix}) do
    not Ordered.waiting?(state) and Ordered.focus_stamp(state) == focus and
      Minga.Editing.mode(state) == mode and visual_selection(state) == visual and
      MingaEditor.Input.WhichKey.key_prefix(state) == prefix
  end

  @spec workspace_focus_fence(state()) :: LSPState.focus_fence()
  defp workspace_focus_fence(state) do
    %{
      focus: Ordered.focus_stamp(state),
      mode: Minga.Editing.mode(state),
      visual: visual_selection(state),
      key_prefix: MingaEditor.Input.WhichKey.key_prefix(state)
    }
  end

  @spec send_lsp_request(
          state(),
          pid(),
          pid(),
          String.t(),
          LSPState.positioned_response_kind()
        ) :: state()
  defp send_lsp_request(state, client, buffer, method, kind) do
    with %Metadata{encoding: encoding} <- Metadata.get(client),
         {{path, _, _} = identity, cursor, text, [point]} when is_binary(path) <-
           Buffer.cursor_offsets(buffer) do
      [position] = TextEdit.positions_at(text, [point], encoding)

      params = %{
        "textDocument" => %{"uri" => SyncServer.path_to_uri(path)},
        "position" => position
      }

      origin = %{
        client: client,
        buffer: buffer,
        identity: identity,
        encoding: encoding,
        tab_id: active_tab_id(state),
        cursor: cursor
      }

      queue_positioned_request(state, origin, method, params, kind)
    else
      _unavailable when kind == :document_highlight -> state
      nil -> navigation_request_rejected(state, :client_not_ready)
      {{nil, _, _}, _, _, _} -> navigation_request_rejected(state, :no_file_path)
    end
  end

  @spec queue_positioned_request(
          state(),
          LSPState.positioned_origin(),
          String.t(),
          map(),
          LSPState.positioned_response_kind()
        ) :: state()
  defp queue_positioned_request(state, origin, method, params, kind) do
    {ref, worker} =
      SyncServer.request_document_async(
        origin.buffer,
        origin.client,
        origin.identity,
        method,
        params,
        state.lsp.sync_server
      )

    track_document_attempt(state, ref, worker, {:positioned_response, kind, origin})
  end

  @doc "Registers an async document attempt and cancels any older attempt in its scope."
  @spec track_document_attempt(state(), reference(), pid(), LSPState.attempt_response()) ::
          state()
  def track_document_attempt(state, ref, worker, response) do
    {lsp, previous} = LSPState.track_document_attempt(state.lsp, ref, worker, response)
    if previous, do: SyncServer.cancel_document_request(previous)
    %{state | lsp: lsp}
  end

  @doc "Retires the outstanding document attempt for a dismissed surface."
  @spec cancel_document_attempt(state(), LSPState.attempt_scope()) :: state()
  def cancel_document_attempt(state, scope) do
    {lsp, worker} = LSPState.drop_document_attempt(state.lsp, scope)
    if worker, do: SyncServer.cancel_document_request(worker)
    %{state | lsp: lsp}
  end

  @spec track_async_worker(state(), reference(), pid()) :: state()
  defp track_async_worker(state, ref, worker),
    do: %{state | lsp: LSPState.track_async_worker(state.lsp, ref, worker)}

  defp track_inlay_hint_request(
         state,
         ref,
         client,
         buffer,
         snapshot,
         tab_id,
         viewport_top,
         viewport_rows
       ) do
    %{
      state
      | lsp:
          LSPState.track_inlay_hint_request(
            state.lsp,
            ref,
            client,
            buffer,
            snapshot,
            tab_id,
            viewport_top,
            viewport_rows
          )
    }
  end

  defp track_response_request(state, ref, kind, client, buffer, cursor) do
    case capture_lsp_origin(state, buffer) do
      {:ok, _path, snapshot, tab_id} ->
        track_response_request(state, ref, kind, client, buffer, snapshot, tab_id, cursor)

      _ ->
        state
    end
  end

  defp track_response_request(
         state,
         ref,
         kind,
         client,
         buffer,
         snapshot,
         tab_id,
         cursor
       ) do
    lsp =
      LSPState.track_response_request(
        state.lsp,
        ref,
        kind,
        client,
        buffer,
        snapshot,
        tab_id,
        cursor
      )

    %{state | lsp: lsp}
  end

  @spec track_workspace_response_request(
          state(),
          reference(),
          :code_action,
          DocumentContext.t(),
          pos_integer() | nil,
          {non_neg_integer(), non_neg_integer()},
          LSPState.focus_fence() | nil
        ) :: state()
  defp track_workspace_response_request(
         state,
         ref,
         kind,
         context,
         tab_id,
         cursor,
         fence
       ) do
    if worker = LSPState.workspace_worker(state.lsp, kind, context.buffer),
      do: SyncServer.cancel_document_request(worker)

    lsp =
      LSPState.track_workspace_response_request(
        state.lsp,
        ref,
        kind,
        context,
        tab_id,
        cursor,
        fence
      )

    %{state | lsp: lsp}
  end

  defp capture_lsp_origin(state, buffer) do
    case Buffer.file_sync_revision(buffer) do
      {nil, _version, _sequence} -> :no_file
      {path, _version, _sequence} = snapshot -> {:ok, path, snapshot, active_tab_id(state)}
    end
  catch
    :exit, _ -> :stale
  end

  @spec mark_operation_running(state(), Operation.id(), String.t()) :: state()
  defp mark_operation_running(state, operation_id, message) do
    operation_feedback =
      OperationFeedback.running(state.feedback.operation_feedback, operation_id, message)

    %{state | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)}
  end

  @spec track_workspace_operation_request(
          state(),
          reference(),
          :rename,
          Operation.id(),
          pos_integer() | nil,
          DocumentContext.t()
        ) :: state()
  defp track_workspace_operation_request(state, ref, kind, operation_id, tab_id, context) do
    lsp =
      LSPState.track_workspace_operation_request(
        state.lsp,
        ref,
        kind,
        operation_id,
        tab_id,
        context
      )

    %{state | lsp: lsp}
  end

  @spec active_tab_id(state()) :: pos_integer() | nil
  defp active_tab_id(state) do
    case MingaEditor.Shell.Runtime.active_tab(state.shell_runtime) do
      %{id: id} -> id
      nil -> nil
    end
  end

  @spec set_document_highlights(state(), DocumentHighlight.offer() | nil) :: state()
  defp set_document_highlights(state, highlights) do
    %{
      state
      | workspace: MingaEditor.Session.State.set_document_highlights(state.workspace, highlights)
    }
  end

  @spec show_peek_definition_popup(
          state(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          PositionEncoding.encoding()
        ) :: navigation_result()
  defp show_peek_definition_popup(state, uri, line, col, encoding) do
    path = SyncServer.uri_to_path(uri)

    case File.read(path) do
      {:ok, content} ->
        markdown = peek_definition_markdown(path, content, line, col)
        {cursor_row, cursor_col} = hover_cursor_screen_position(state)

        popup =
          markdown
          |> MingaEditor.HoverPopup.Builder.new(cursor_row, cursor_col)
          |> HoverPopup.focus()
          |> HoverPopup.with_open_action({:goto_location, uri, line, col, encoding})

        {:applied, MingaEditor.Shell.Traditional.HoverPopupWorkflow.show(state, popup)}

      {:error, reason} ->
        {:failed, NoticeWorkflow.publish(state, "Could not read definition: #{inspect(reason)}")}
    end
  end

  @spec peek_definition_markdown(String.t(), String.t(), non_neg_integer(), non_neg_integer()) ::
          String.t()
  defp peek_definition_markdown(path, content, line, col) do
    lines = TextEdit.index_lines(content)
    start_line = max(line - 7, 0)
    end_line = min(line + 7, tuple_size(lines) - 1)

    preview =
      if start_line <= end_line do
        Enum.map_join(start_line..end_line, "\n", fn index ->
          format_peek_line(elem(lines, index).text, index + 1, line + 1)
        end)
      else
        ""
      end

    "### #{path}:#{line + 1}:#{col + 1}\n\n```\n#{preview}\n```"
  end

  @spec format_peek_line(String.t(), pos_integer(), pos_integer()) :: String.t()
  defp format_peek_line(text, number, target_line) when number == target_line do
    "▶ #{String.pad_leading(Integer.to_string(number), 4)} │ #{text}"
  end

  defp format_peek_line(text, number, _target_line) do
    "  #{String.pad_leading(Integer.to_string(number), 4)} │ #{text}"
  end

  # Computes the cursor's screen position for anchoring the hover popup.
  # Uses the last rendered cursor position from the compose stage.
  @spec hover_cursor_screen_position(state()) :: {non_neg_integer(), non_neg_integer()}
  defp hover_cursor_screen_position(state) do
    # Use the viewport cursor position from the active window
    buf = state.workspace.buffers.active

    if buf do
      {line, col} = Buffer.cursor(buf)
      # Approximate screen position: line offset from viewport top + gutter
      vp = state.frontend.terminal_viewport
      screen_row = line - vp.top + 1
      screen_col = col + 4
      {clamp(screen_row, 1, vp.rows - 2), clamp(screen_col, 0, vp.cols - 1)}
    else
      {div(state.frontend.terminal_viewport.rows, 2),
       div(state.frontend.terminal_viewport.cols, 2)}
    end
  end

  @spec clamp(integer(), integer(), integer()) :: integer()
  defp clamp(val, lo, hi), do: max(lo, min(val, hi))

  @spec strip_markdown(String.t()) :: String.t()
  defp strip_markdown(text) do
    text
    # Remove code fences
    |> String.replace(~r/```\w*\n?/, "")
    # Collapse multiple newlines into single space for minibuffer display
    |> String.replace(~r/\n+/, " ")
    |> String.trim()
  end

  # ── Helpers for new LSP features ──────────────────────────────────────────

  @spec locations_to_picker_items([term()], PositionEncoding.encoding(), (term() ->
                                                                            Location.t() | nil)) ::
          [
            {String.t(), non_neg_integer(), non_neg_integer(), String.t(), map()}
          ]
  defp locations_to_picker_items(locations, encoding, decode) do
    for location <- locations, decoded = decode.(location) do
      {uri, line, col} = decoded
      path = SyncServer.uri_to_path(uri)
      label = read_line_content(path, line)
      {path, line, col, label, %{lsp_encoding: encoding}}
    end
  end

  @spec read_line_content(String.t(), non_neg_integer()) :: String.t()
  defp read_line_content(path, line) do
    case File.read(path) do
      {:ok, content} ->
        lines = TextEdit.index_lines(content)
        if line < tuple_size(lines), do: String.trim(elem(lines, line).text), else: ""

      {:error, _} ->
        ""
    end
  end

  @spec diagnostics_at_range(String.t(), map()) :: [map()]
  defp diagnostics_at_range(uri, range) do
    start_line = range["start"]["line"]
    end_line = range["end"]["line"]

    uri
    |> Minga.Diagnostics.for_uri()
    |> Enum.filter(fn diag ->
      diag.range.start_line >= start_line and diag.range.start_line <= end_line
    end)
    |> Enum.map(fn diag ->
      %{
        "range" => %{
          "start" => %{"line" => diag.range.start_line, "character" => diag.range.start_col},
          "end" => %{"line" => diag.range.end_line, "character" => diag.range.end_col}
        },
        "message" => diag.message,
        "severity" => severity_to_lsp(diag.severity)
      }
    end)
  end

  @spec severity_to_lsp(atom()) :: non_neg_integer()
  defp severity_to_lsp(:error), do: 1
  defp severity_to_lsp(:warning), do: 2
  defp severity_to_lsp(:info), do: 3
  defp severity_to_lsp(:hint), do: 4

  defp resolve_code_lenses(state, [], _origin), do: state
  defp resolve_code_lenses(state, _unresolved, nil), do: state

  defp resolve_code_lenses(state, unresolved, {client, buffer, snapshot, tab_id}) do
    Enum.reduce(unresolved, state, fn lens, st ->
      ref = Client.request(client, "codeLens/resolve", lens)
      track_response_request(st, ref, :code_lens_resolve, client, buffer, snapshot, tab_id, nil)
    end)
  end

  @doc "Handles a codeLens/resolve response, merging the resolved lens into the existing list."
  @spec handle_code_lens_resolve_response(state(), {:ok, term()} | {:error, term()}) :: state()
  def handle_code_lens_resolve_response(state, {:error, _}) do
    Log.debug(:lsp, "Code lens resolve failed")
    state
  end

  def handle_code_lens_resolve_response(state, {:ok, nil}), do: state

  def handle_code_lens_resolve_response(state, {:ok, lens}) when is_map(lens) do
    command = lens["command"]

    case command do
      %{"title" => title} when is_binary(title) ->
        range = lens["range"]
        {line, _col} = Location.range_start(range["start"])
        entry = %{line: line, title: title, data: lens}

        state =
          %{state | lsp: (&LSPState.append_code_lens(&1, entry)).(state.lsp)}

        LspDecorations.apply_code_lenses(state)

      _ ->
        state
    end
  end

  def handle_code_lens_resolve_response(state, {:ok, _}), do: state

  @spec extract_rename_placeholder(
          term(),
          CommandState.rename_target(),
          PositionEncoding.encoding()
        ) ::
          {:ok, String.t()} | :stale
  defp extract_rename_placeholder(%{"placeholder" => name}, _target, _encoding)
       when is_binary(name),
       do: {:ok, name}

  defp extract_rename_placeholder(%{"range" => range}, target, encoding),
    do: extract_rename_placeholder(range, target, encoding)

  defp extract_rename_placeholder(%{"start" => _, "end" => _} = range, target, encoding) do
    snapshot = Buffer.text_snapshot(target.buffer)

    if TextSnapshot.identity(snapshot) == target.identity do
      case TextEdit.text_at_range(snapshot.content, range, encoding) do
        {:ok, text} -> {:ok, text}
        {:error, _reason} -> {:ok, ""}
      end
    else
      :stale
    end
  catch
    :exit, _ -> :stale
  end

  defp extract_rename_placeholder(_, _target, _encoding), do: {:ok, ""}

  @spec flatten_document_symbols([map()], non_neg_integer()) :: [
          {String.t(), non_neg_integer(), non_neg_integer(), String.t()}
        ]
  defp flatten_document_symbols(symbols, depth) do
    Enum.flat_map(symbols, fn sym ->
      range = sym["range"] || sym["location"]["range"]
      {line, col} = Location.range_start(range["start"])
      name = sym["name"]
      kind = symbol_kind_name(sym["kind"])
      indent = String.duplicate("  ", depth)
      label = "#{indent}#{kind} #{name}"

      # For DocumentSymbol format (hierarchical)
      path =
        case sym do
          %{"location" => %{"uri" => uri}} -> SyncServer.uri_to_path(uri)
          _ -> nil
        end

      # Use empty path for document symbols (same file)
      entry = {path || "", line, col, label}

      children = Map.get(sym, "children", [])
      [entry | flatten_document_symbols(children, depth + 1)]
    end)
  end

  @spec workspace_symbol_to_location(map()) ::
          {String.t(), non_neg_integer(), non_neg_integer(), String.t()}
  defp workspace_symbol_to_location(sym) do
    location = sym["location"]
    uri = location["uri"]
    range = location["range"]
    {line, col} = Location.range_start(range["start"])
    path = SyncServer.uri_to_path(uri)
    kind = symbol_kind_name(sym["kind"])
    container = Map.get(sym, "containerName", "")
    name = sym["name"]
    label = if container != "", do: "#{kind} #{container}.#{name}", else: "#{kind} #{name}"
    {path, line, col, label}
  end

  @spec symbol_kind_name(non_neg_integer() | nil) :: String.t()
  defp symbol_kind_name(1), do: "File"
  defp symbol_kind_name(2), do: "Module"
  defp symbol_kind_name(3), do: "Namespace"
  defp symbol_kind_name(4), do: "Package"
  defp symbol_kind_name(5), do: "Class"
  defp symbol_kind_name(6), do: "Method"
  defp symbol_kind_name(7), do: "Property"
  defp symbol_kind_name(8), do: "Field"
  defp symbol_kind_name(9), do: "Constructor"
  defp symbol_kind_name(10), do: "Enum"
  defp symbol_kind_name(11), do: "Interface"
  defp symbol_kind_name(12), do: "Function"
  defp symbol_kind_name(13), do: "Variable"
  defp symbol_kind_name(14), do: "Constant"
  defp symbol_kind_name(15), do: "String"
  defp symbol_kind_name(16), do: "Number"
  defp symbol_kind_name(17), do: "Boolean"
  defp symbol_kind_name(18), do: "Array"
  defp symbol_kind_name(19), do: "Object"
  defp symbol_kind_name(20), do: "Key"
  defp symbol_kind_name(21), do: "Null"
  defp symbol_kind_name(22), do: "EnumMember"
  defp symbol_kind_name(23), do: "Struct"
  defp symbol_kind_name(24), do: "Event"
  defp symbol_kind_name(25), do: "Operator"
  defp symbol_kind_name(26), do: "TypeParameter"
  defp symbol_kind_name(_), do: "Symbol"

  @spec decode_selection_from_document(term(), DocumentContext.t(), map()) ::
          {:ok, [SyntaxSelection.range()]} | :error
  defp decode_selection_from_document(range, %DocumentContext{} = document, sent_position) do
    {doc, identity} = Buffer.snapshot_with_revision(document.buffer)

    if identity == DocumentContext.identity(document) do
      source = {doc, TextEdit.index_lines(Document.content(doc))}

      with {:ok, cursor_offset, _} <- selection_offset(source, sent_position, document.encoding) do
        decode_selection_chain(range, source, document.encoding, {cursor_offset, cursor_offset})
      end
    else
      :error
    end
  catch
    :exit, _ -> :error
  end

  @spec decode_selection_chain(
          term(),
          {Document.t(), tuple()},
          PositionEncoding.encoding(),
          {non_neg_integer(), non_neg_integer()}
        ) :: {:ok, [SyntaxSelection.range()]} | :error
  defp decode_selection_chain(nil, _source, _encoding, _required), do: {:ok, []}

  defp decode_selection_chain(
         %{"range" => %{"start" => from, "end" => to}} = node,
         source,
         encoding,
         {required_start, required_end}
       ) do
    # A caret on the exclusive end boundary may legitimately select the preceding span.
    # Each ancestor must enclose its child's entire half-open range, including empty leaves.
    with {:ok, start_offset, _start_coord} when start_offset <= required_start <-
           selection_offset(source, from, encoding),
         {:ok, end_offset, end_coord} when end_offset >= required_end <-
           selection_offset(source, to, encoding),
         {:ok, parents} <-
           decode_selection_chain(
             Map.get(node, "parent"),
             source,
             encoding,
             {start_offset, end_offset}
           ) do
      prepend_selection_range(parents, source, start_offset, {end_offset, end_coord})
    else
      _invalid_range -> :error
    end
  end

  defp decode_selection_chain(_invalid, _source, _encoding, _required), do: :error

  @spec prepend_selection_range(
          [SyntaxSelection.range()],
          {Document.t(), tuple()},
          non_neg_integer(),
          {non_neg_integer(), {non_neg_integer(), non_neg_integer()}}
        ) :: {:ok, [SyntaxSelection.range()]} | :error
  defp prepend_selection_range(parents, _source, offset, {offset, _end_coord}) do
    # Visual cannot represent an empty range; only use a validated nonempty ancestor.
    {:ok, parents}
  end

  defp prepend_selection_range(parents, {doc, _indexed} = source, start_offset, ending) do
    {start_line, raw_start_byte} = Position.from_point(doc, start_offset)
    start_text = Document.line_at(doc, start_line) || ""

    with {:ok, {end_line, end_col}} <- inclusive_selection_end(source, ending) do
      entry = %{
        start_line: start_line,
        start_col: Cursor.caret_column(start_text, raw_start_byte),
        end_line: end_line,
        end_col: end_col
      }

      {:ok, [entry | parents]}
    end
  end

  @spec selection_offset({Document.t(), tuple()}, term(), PositionEncoding.encoding()) ::
          {:ok, non_neg_integer(), {non_neg_integer(), non_neg_integer()}} | :error
  defp selection_offset(
         {_doc, indexed},
         %{"line" => line, "character" => col},
         encoding
       )
       when is_integer(line) and line >= 0 and is_integer(col) and col >= 0 do
    case TextEdit.exact_external_offset(indexed, line, col, encoding) do
      {:ok, offset, byte_col} -> {:ok, offset, {line, byte_col}}
      :error -> :error
    end
  end

  defp selection_offset(_source, _position, _encoding), do: :error

  # LSP range ends are exclusive; Visual includes the caret's character.
  @spec inclusive_selection_end(
          {Document.t(), tuple()},
          {non_neg_integer(), {non_neg_integer(), non_neg_integer()}}
        ) :: {:ok, Buffer.position()} | :error
  defp inclusive_selection_end({doc, indexed}, {_end_offset, {line, 0}}) when line > 0 do
    %{start_offset: prev_start, text: prev_text} = elem(indexed, line - 1)
    {end_line, raw_end_byte} = Position.from_point(doc, prev_start + byte_size(prev_text))
    end_text = Document.line_at(doc, end_line) || ""
    {:ok, {end_line, Cursor.caret_column(end_text, raw_end_byte)}}
  end

  defp inclusive_selection_end({doc, _indexed}, {end_offset, {_lsp_line, byte_col}})
       when byte_col > 0 and end_offset > 0 do
    {end_line, raw_end_byte} = Position.from_point(doc, end_offset - 1)
    end_text = Document.line_at(doc, end_line) || ""
    {:ok, {end_line, Cursor.caret_column(end_text, raw_end_byte)}}
  end

  defp inclusive_selection_end(_source, _ending), do: :error

  @spec put_selection_chain(state(), [SyntaxSelection.range()], TextSnapshot.identity()) ::
          state()
  defp put_selection_chain(state, ranges, snapshot) do
    lsp = LSPState.set_selection_ranges(state.lsp, ranges, selection_source(state), snapshot)
    %{state | lsp: lsp}
  end

  @spec apply_selection_range(state(), SyntaxSelection.range(), Buffer.position()) :: state()
  defp apply_selection_range(
         %{lsp: %{selection_chain: %{snapshot: snapshot}}} = state,
         range,
         cursor
       ) do
    buffer = state.workspace.buffers.active

    case Buffer.move_to_if_snapshot(buffer, snapshot, {range.end_line, range.end_col}, cursor) do
      {:ok, _position} -> enter_range_visual(state, range, {buffer, snapshot})
      {:error, _reason} -> %{state | lsp: LSPState.clear_selection_ranges(state.lsp)}
    end
  end

  @spec enter_range_visual(state(), SyntaxSelection.range(), VisualState.anchor_source()) ::
          state()
  defp enter_range_visual(state, range, source) do
    visual_state = VisualState.new(:char, {range.start_line, range.start_col}, source)

    vim = VimState.transition(state.workspace.editing, :visual, visual_state)
    %{state | workspace: MingaEditor.Session.State.set_editing(state.workspace, vim)}
  end

  @spec extract_inlay_label(term()) :: String.t()
  defp extract_inlay_label(label) when is_binary(label), do: label

  defp extract_inlay_label(parts) when is_list(parts) do
    Enum.map_join(parts, fn
      %{"value" => v} when is_binary(v) -> v
      s when is_binary(s) -> s
      _ -> ""
    end)
  end

  defp extract_inlay_label(_), do: ""
end
