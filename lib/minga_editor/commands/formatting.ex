defmodule MingaEditor.Commands.Formatting do
  @moduledoc """
  Buffer formatting command.

  Supports formatting via LSP (if available) or external formatters.
  Attempts LSP formatting first if the language server is ready and supports formatting.
  Falls back to configured external formatters if LSP is unavailable.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias Minga.Buffer.TextSnapshot
  alias Minga.LSP.TextEdit
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Effects.ExternalFormat
  alias MingaEditor.Effects.Feedback, as: EffectFeedback
  alias MingaEditor.LSP.FormatLifecycle
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.ToolPrompts
  alias MingaEditor.Shell.Traditional.ToolPromptWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.Session, as: SessionState
  alias Minga.Tool.Recipe.Registry, as: RecipeRegistry
  alias Minga.LSP.Client
  alias Minga.LSP.Client.Metadata
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.SyncServer

  @typedoc "Internal editor state."
  @type state :: EditorState.t()
  @type format_commit_error :: :invalid_edits | :not_alive | :read_only | :stale
  @type application_quit_setup_failure ::
          {:formatter_not_found, String.t()}
          | {:lsp_request_rejected, atom()}
          | :scheduler_unavailable
          | {:scheduling_rejected, term()}

  @spec format_buffer(state()) :: state()
  def format_buffer(%{workspace: %{buffers: %{active: buf}}} = state) when is_pid(buf) do
    case try_lsp_format(state, buf, nil) do
      {:ok, state} ->
        state

      {:failed, _reason, state} ->
        state

      :not_available ->
        case start_external_format(state, buf, nil) do
          {:pending, state} ->
            state

          {:not_configured, filetype} ->
            NoticeWorkflow.publish(state, "No formatter configured for #{filetype}")

          {:failed, _reason, state} ->
            state
        end
    end
  end

  def format_buffer(state),
    do: NoticeWorkflow.publish(state, "No buffer to format")

  @spec format_for_save(state(), pid(), BufferManagement.save_continuation()) ::
          {:pending, state()} | {:ready, state()} | {:rejected, state()}
  def format_for_save(state, buf, continuation) when is_pid(buf) do
    case try_lsp_format(state, buf, continuation) do
      {:ok, state} ->
        {:pending, state}

      {:failed, {:lsp_request_rejected, :stale_document}, state} ->
        {:rejected, BufferManagement.continue_after_format(state, continuation, :stale)}

      {:failed, {:lsp_request_rejected, reason}, state} ->
        {:rejected,
         BufferManagement.continue_after_format(state, continuation, {:rejected, reason})}

      :not_available ->
        case start_external_format(state, buf, continuation) do
          {:pending, _state} = pending -> pending
          {:not_configured, _filetype} -> {:ready, state}
          {:failed, _reason, state} -> {:ready, state}
        end
    end
  end

  @doc "Starts format-on-save for native quit while preserving setup failures."
  @spec format_for_application_quit(state(), pid(), BufferManagement.save_continuation()) ::
          {:pending, state()}
          | {:not_configured, state()}
          | {:failed, application_quit_setup_failure(), state()}
  def format_for_application_quit(state, buf, continuation) when is_pid(buf) do
    case try_lsp_format(state, buf, continuation) do
      {:ok, state} ->
        {:pending, state}

      {:failed, _reason, _state} = failure ->
        failure

      :not_available ->
        case start_external_format(state, buf, continuation) do
          {:pending, _state} = pending -> pending
          {:not_configured, _filetype} -> {:not_configured, state}
          {:failed, _reason, _state} = failure -> failure
        end
    end
  end

  # ── LSP Formatting ────────────────────────────────────────────────────────

  @spec try_lsp_format(state(), pid(), BufferManagement.save_continuation() | nil) ::
          {:ok, state()} | {:failed, {:lsp_request_rejected, atom()}, state()} | :not_available
  defp try_lsp_format(state, buf, continuation) when is_pid(buf) do
    buf
    |> SyncServer.clients_for_buffer(state.lsp.sync_table)
    |> Enum.find_value(:not_available, fn client ->
      if supports_formatting?(client) do
        request_lsp_format(state, buf, client, continuation)
      end
    end)
  end

  @spec supports_formatting?(pid()) :: boolean()
  defp supports_formatting?(client) when is_pid(client) do
    case Metadata.get(client) do
      %Metadata{capabilities: caps} ->
        provider = Map.get(caps, "documentFormattingProvider")
        is_map(provider) or provider == true

      nil ->
        false
    end
  end

  @spec ready_client_metadata(pid()) :: {:ok, Metadata.t()} | {:error, atom()}
  defp ready_client_metadata(client) when is_pid(client) do
    if Process.alive?(client) do
      case Metadata.get(client) do
        %Metadata{} = metadata -> {:ok, metadata}
        nil -> {:error, :client_not_ready}
      end
    else
      {:error, :client_unavailable}
    end
  end

  @spec request_lsp_format(
          state(),
          pid(),
          pid(),
          BufferManagement.save_continuation() | nil
        ) ::
          {:ok, state()} | {:failed, application_quit_setup_failure(), state()}
  defp request_lsp_format(state, buf, client, continuation) do
    state = cancel_buffer_format(state, buf)
    {file_path, version, sequence} = identity = Buffer.file_sync_revision(buf)
    uri = SyncServer.path_to_uri(file_path)
    tab_width = Buffer.get_option(buf, :tab_width) || 2
    insert_spaces = Buffer.get_option(buf, :indent_with) != :tabs

    params = %{
      "textDocument" => %{"uri" => uri},
      "options" => %{"tabSize" => tab_width, "insertSpaces" => insert_spaces}
    }

    with :ok <- require_save_revision(continuation, buf, identity),
         {:ok, %Metadata{encoding: encoding}} <- ready_client_metadata(client) do
      {ref, worker} =
        SyncServer.request_document_async(
          buf,
          client,
          identity,
          "textDocument/formatting",
          params,
          state.lsp.sync_server
        )

      context = %DocumentContext{
        client: client,
        buffer: buf,
        uri: uri,
        buffer_file_path: file_path,
        buffer_revision: version,
        buffer_sequence: sequence,
        lsp_version: 1,
        encoding: encoding
      }

      operation = FormatLifecycle.arm(context, ref, continuation)

      lsp =
        state.lsp
        |> LSPState.track_format(operation)
        |> LSPState.track_async_worker(ref, worker)

      {:ok, %{state | lsp: lsp}}
    else
      {:error, reason} ->
        state = NoticeWorkflow.publish(state, "Format request rejected: #{reason}")
        {:failed, {:lsp_request_rejected, reason}, state}
    end
  end

  @spec require_save_revision(
          BufferManagement.save_continuation() | nil,
          pid(),
          TextSnapshot.identity()
        ) ::
          :ok | {:error, :stale_document}
  defp require_save_revision(nil, _buffer, _identity), do: :ok

  defp require_save_revision({:save_after_format, buffer, identity, _action}, buffer, identity),
    do: :ok

  defp require_save_revision(_continuation, _buffer, _identity), do: {:error, :stale_document}

  @spec cancel_pending_format(state()) :: {:canceled | :confirmed_save_canceled, state()} | :none
  def cancel_pending_format(state) do
    buffer = state.workspace.buffers.active
    operation = if is_pid(buffer), do: LSPState.format_for_buffer(state.lsp, buffer)

    case operation do
      %{continuation: {:save_after_format, ^buffer, _, {:confirmed_save_as, _, _}}} ->
        if MingaEditor.FocusOwner.document_keyboard?(state),
          do: {:confirmed_save_canceled, cancel_operation(state, operation)},
          else: cancel_latest_ordinary_format(state)

      _other ->
        cancel_latest_ordinary_format(state)
    end
  end

  @spec cancel_latest_ordinary_format(state()) :: {:canceled, state()} | :none
  defp cancel_latest_ordinary_format(state) do
    case LSPState.newest_format(state.lsp) do
      nil -> :none
      %{continuation: {:save_after_format, _, _, {:confirmed_save_as, _, _}}} -> :none
      operation -> {:canceled, cancel_operation(state, operation)}
    end
  end

  @spec apply_lsp_edits(
          pid(),
          [map()],
          TextSnapshot.identity(),
          Minga.LSP.PositionEncoding.encoding()
        ) ::
          {:ok, TextSnapshot.identity()} | {:error, format_commit_error()}
  def apply_lsp_edits(buf, [], identity, _encoding) do
    safely_commit(fn ->
      if Buffer.file_sync_revision(buf) == identity,
        do: {:ok, identity},
        else: {:error, :stale}
    end)
  end

  def apply_lsp_edits(buf, edits, {path, version, sequence} = identity, encoding)
      when is_pid(buf) and is_list(edits) and encoding in [:utf8, :utf16, :utf32] do
    safely_commit(fn ->
      with %TextSnapshot{
             file_path: ^path,
             version: ^version,
             sequence: ^sequence,
             content: content
           } <- Buffer.text_snapshot(buf),
           {:ok, new_content} <- TextEdit.apply(content, edits, encoding) do
        Buffer.replace_content_if_snapshot(buf, identity, new_content, :formatter)
      else
        %TextSnapshot{} -> {:error, :stale}
        {:error, _reason} -> {:error, :invalid_edits}
      end
    end)
  end

  @spec cancel_buffer_format(state(), pid()) :: state()
  defp cancel_buffer_format(state, buffer) do
    case LSPState.format_for_buffer(state.lsp, buffer) do
      nil -> state
      operation -> cancel_operation(state, operation)
    end
  end

  @spec cancel_operation(state(), MingaEditor.State.LSP.FormatOperation.t()) :: state()
  defp cancel_operation(state, operation) do
    {worker, lsp} = LSPState.take_async_worker(state.lsp, operation.ref)
    if is_pid(worker), do: SyncServer.cancel_document_request(worker)
    state = %{state | lsp: LSPState.drop_format(lsp, operation.ref)}
    FormatLifecycle.cancel(operation)
    continue_canceled_format(state, operation)
  end

  defp continue_canceled_format(state, %{continuation: nil}), do: state

  defp continue_canceled_format(state, operation),
    do: BufferManagement.continue_after_format(state, operation.continuation, :canceled)

  # ── External Formatter ────────────────────────────────────────────────────

  @spec start_external_format(state(), pid(), BufferManagement.save_continuation() | nil) ::
          {:pending, state()}
          | {:not_configured, atom()}
          | {:failed, application_quit_setup_failure(), state()}
  defp start_external_format(state, buf, continuation) do
    filetype = Buffer.filetype(buf)

    case Minga.Editing.resolve_formatter(
           state.interaction.options_server,
           filetype,
           Buffer.file_path(buf)
         ) do
      nil ->
        {:not_configured, filetype}

      spec ->
        command = spec |> String.split() |> List.first()

        if System.find_executable(command) do
          {state, operation_id} = start_external_format_operation(state, buf)
          schedule_external_format(state, buf, spec, operation_id, continuation)
        else
          state = maybe_prompt_formatter_install(state, command)
          {:failed, {:formatter_not_found, command}, state}
        end
    end
  end

  defp start_external_format_operation(state, buf) do
    resource = "buffer:" <> inspect(buf)

    {operation_feedback, operation} =
      OperationFeedback.start(
        state.feedback.operation_feedback,
        :external_format,
        resource,
        "Formatting…"
      )

    state = %{
      state
      | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
    }

    {state, operation.id}
  end

  @doc "Retires any in-flight LSP or external format request owned by a canceled native quit."
  @spec cancel_application_quit_format(state(), non_neg_integer()) :: state()
  def cancel_application_quit_format(state, request_id) when is_integer(request_id) do
    {lsp_ops, lsp} = LSPState.take_application_quit_formats(state.lsp, request_id)
    lsp = Enum.reduce(lsp_ops, lsp, &retire_quit_lsp_operation/2)
    state = %{state | lsp: lsp}

    case SessionState.take_application_quit_format(state.session, request_id) do
      {{scheduler_request_id, operation_id}, session} ->
        state = EditorState.accept_application_quit_transition(state, session)
        cancel_scheduled_external_format(state.effect_scheduler, scheduler_request_id)
        EffectFeedback.finished(state, operation_id, :canceled, "Format canceled")

      {nil, session} ->
        EditorState.accept_application_quit_transition(state, session)
    end
  end

  defp retire_quit_lsp_operation(operation, lsp) do
    {worker, lsp} = LSPState.take_async_worker(lsp, operation.ref)

    if is_pid(worker),
      do: SyncServer.cancel_document_request(worker),
      else: Client.cancel_request(operation.client, operation.ref)

    FormatLifecycle.cancel(operation)
    lsp
  end

  defp cancel_scheduled_external_format(nil, _request_id), do: :ok

  defp cancel_scheduled_external_format(scheduler, request_id) do
    EffectScheduler.cancel(scheduler, request_id)
  catch
    :exit, _reason -> :ok
  end

  @spec schedule_external_format(
          state(),
          pid(),
          Minga.Editing.Formatter.formatter_spec(),
          pos_integer(),
          BufferManagement.save_continuation() | nil
        ) ::
          {:pending, state()} | {:failed, application_quit_setup_failure(), state()}
  defp schedule_external_format(
         %{effect_scheduler: nil} = state,
         _buf,
         _spec,
         operation_id,
         _continuation
       ) do
    state = finish_format_setup_failure(state, operation_id, "Formatter scheduler unavailable")
    {:failed, :scheduler_unavailable, state}
  end

  defp schedule_external_format(state, buf, spec, operation_id, continuation) do
    # The formatter runs in the open project's root, the same root a config reload passes on.
    directory = state.workspace.file_tree.project_root
    identity = Buffer.file_sync_revision(buf)

    case require_save_revision(continuation, buf, identity) do
      :ok ->
        request =
          ExternalFormat.request(buf, identity, spec, operation_id, continuation, directory)

        case EffectScheduler.schedule(state.effect_scheduler, request) do
          {:ok, scheduler_request_id, disposition} when disposition in [:queued, :running] ->
            {:pending,
             track_quit_external_format(state, continuation, scheduler_request_id, operation_id)}

          {:error, reason} ->
            state =
              finish_format_setup_failure(state, operation_id, "Format not scheduled: #{reason}")

            {:failed, {:scheduling_rejected, reason}, state}
        end

      {:error, reason} ->
        state = finish_format_setup_failure(state, operation_id, "Format rejected: #{reason}")
        {:failed, {:scheduling_rejected, reason}, state}
    end
  end

  @spec finish_format_setup_failure(state(), pos_integer(), String.t()) :: state()
  defp finish_format_setup_failure(state, operation_id, message) do
    operation_feedback =
      OperationFeedback.finish(
        state.feedback.operation_feedback,
        operation_id,
        :error,
        message
      )

    %{state | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)}
  end

  @spec track_quit_external_format(
          state(),
          BufferManagement.save_continuation() | nil,
          reference(),
          pos_integer()
        ) :: state()
  defp track_quit_external_format(
         state,
         {:save_after_format, _buf, _version,
          {:quit_save, {:application, request_id}, _rest, _name}},
         scheduler_request_id,
         operation_id
       ) do
    session =
      SessionState.track_application_quit_format(
        state.session,
        request_id,
        scheduler_request_id,
        operation_id
      )

    EditorState.accept_application_quit_transition(state, session)
  end

  defp track_quit_external_format(state, _continuation, _scheduler_request_id, _operation_id),
    do: state

  @spec safely_commit((-> term())) :: term()
  defp safely_commit(fun) do
    fun.()
  catch
    :exit, _reason -> {:error, :not_alive}
  end

  @spec formatter_not_found(String.t()) :: String.t()
  defp formatter_not_found(command),
    do: "Formatter not found: #{command}. #{Minga.SearchPath.looked_in()}"

  # When the formatter binary is missing and a tool recipe exists for it,
  # queue a tool install prompt. Since this runs inside the Editor process,
  # we modify state directly instead of broadcasting an event.
  @spec maybe_prompt_formatter_install(state(), String.t()) :: state()
  defp maybe_prompt_formatter_install(state, command) do
    case RecipeRegistry.for_command(command) do
      nil ->
        NoticeWorkflow.publish(state, formatter_not_found(command))

      recipe ->
        if ToolPromptWorkflow.skip?(state, recipe.name) do
          NoticeWorkflow.publish(state, formatter_not_found(command))
        else
          queue_and_show_prompt(state, recipe.name)
        end
    end
  end

  @spec queue_and_show_prompt(state(), atom()) :: state()
  defp queue_and_show_prompt(%{workspace: %{editing: %{mode: :normal}}} = state, tool_name) do
    state = ToolPromptWorkflow.enqueue(state, tool_name)
    prompts = ToolPromptWorkflow.prompts(state)

    ms =
      ToolPromptWorkflow.confirm_state(ToolPrompts.queue(prompts), ToolPrompts.declined(prompts))

    %{
      state
      | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :tool_confirm, ms)
    }
  end

  defp queue_and_show_prompt(state, tool_name), do: ToolPromptWorkflow.enqueue(state, tool_name)

  command(:format_buffer, "Format buffer", requires_buffer: true, execute: &format_buffer/1)
end
