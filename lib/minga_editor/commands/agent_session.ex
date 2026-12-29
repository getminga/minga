defmodule MingaEditor.Commands.AgentSession do
  @moduledoc """
  Agent session lifecycle commands.

  Handles starting, restarting, subscribing to, and opening code blocks
  from agent sessions. Extracted from `Commands.Agent` to reduce module size.
  """

  alias MingaAgent.ModelSelection
  alias MingaAgent.ProjectView
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaAgent.Session
  alias MingaAgent.WorkingFolder
  alias Minga.Buffer
  alias MingaEditor.Agent.CatalogStartup
  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.SessionStart
  alias MingaEditor.Agent.StartFailure
  alias MingaEditor.Agent.StartRequest
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.HighlightSync
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Remote.Operation
  alias Minga.Distribution.ConnectionManager
  @behaviour Operation
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations, Launchpad, Remote, Windows}
  alias MingaEditor.Window
  alias MingaEditor.State.Conversation.RemoteSession
  @type state :: EditorState.t()

  # ── Session lifecycle ──────────────────────────────────────────────────────

  @doc "Starts a fresh conversation at the confirmed working folder with an unsent text draft."
  @spec start_in_folder(state(), WorkingFolder.launch_selection(), String.t()) :: state()
  def start_in_folder(state, selection, draft),
    do: start_conversation(state, launch_folder: selection, draft: draft)

  @doc "Starts a new named conversation and opens its split unless started in the background."
  @spec start_conversation(state(), keyword()) :: state()
  def start_conversation(state, opts) do
    {state, id, request} = initialize_conversation(state, opts)

    state =
      if Keyword.get(opts, :background, false) do
        state
      else
        origin = MingaEditor.Agent.CommandHelp.start_origin(state)
        state = Conversations.open_in_split(state, id)
        MingaEditor.Agent.CommandHelp.record_start_origin(state, id, origin)
      end

    start_pinned_conversation(state, id, request, opts)
  end

  @doc "Starts a conversation without showing it; returns its ID to the presentation caller."
  @spec start_background_conversation(state(), keyword()) :: {state(), String.t()}
  def start_background_conversation(state, opts) do
    {state, id, request} = initialize_conversation(state, opts)
    {start_pinned_conversation(state, id, request, opts), id}
  end

  @spec initialize_conversation(state(), keyword()) :: {state(), String.t(), StartRequest.t()}
  defp initialize_conversation(state, opts) do
    id = "session-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    request =
      StartRequest.new(
        Keyword.get(opts, :session_start_hook_enabled?, true),
        Keyword.get(opts, :recover_interrupted_work?, false),
        Keyword.get(opts, :follow_up)
      )

    entry =
      id
      |> Conversation.new(initial_background_ui(state, opts))
      |> Conversation.set_provider_id(Keyword.get(opts, :provider_id))
      |> Conversation.set_initial_model_selection(Keyword.get(opts, :model))

    state =
      state
      |> Conversations.open(entry)
      |> start_on_model(id, Keyword.get(opts, :model))

    {state, id, request}
  end

  @spec initial_background_ui(state(), keyword()) :: UIState.t()
  defp initial_background_ui(state, opts) do
    ui = UIState.toggle(UIState.new(state.interaction.options_server))

    ui =
      case Keyword.get(opts, :model_name) do
        model_name when is_binary(model_name) and model_name != "" ->
          provider_name =
            Keyword.get_lazy(opts, :provider_id, fn ->
              MingaAgent.Config.extract_provider_prefix(model_name)
            end)

          panel =
            ui.panel
            |> Panel.set_model_name(model_name)
            |> Panel.set_provider_name(provider_name)

          UIState.replace_panel(ui, panel)

        _other ->
          case Keyword.get(opts, :provider_id) do
            provider_id when is_binary(provider_id) and provider_id not in ["", "native"] ->
              panel =
                ui.panel
                |> Panel.set_model_name(MingaAgent.Config.unconfigured_model())
                |> Panel.set_provider_name(provider_id)

              UIState.replace_panel(ui, panel)

            _non_extension ->
              ui
          end
      end

    case Keyword.get(opts, :thinking_level) do
      thinking when is_binary(thinking) and thinking != "" ->
        UIState.set_thinking_level(ui, thinking)

      _other ->
        ui
    end
  end

  @spec start_pinned_conversation(state(), String.t(), StartRequest.t(), keyword()) :: state()
  defp start_pinned_conversation(state, id, request, opts) do
    selection =
      case request.follow_up do
        {:task_prompt, _goal, _id, _handle, launch} ->
          launch

        _internal ->
          Keyword.get_lazy(opts, :launch_folder, fn ->
            WorkingFolder.pin_launch(launch_working_folder(state, id))
          end)
      end

    state
    |> Conversations.update(id, &Conversation.pin_launch_folder(&1, selection))
    |> seed_draft(id, Keyword.get(opts, :draft, ""))
    |> begin_start(id, request)
  end

  @spec seed_draft(state(), String.t(), String.t()) :: state()
  defp seed_draft(state, _id, ""), do: state

  defp seed_draft(state, id, text) do
    update_workspace_ui(state, id, fn ui ->
      ui
      |> PromptBuffer.ensure()
      |> PromptBuffer.set_prompt_text(text)
      |> UIState.record_prompt_edit()
    end)
  end

  @doc """
  Runs a failed start again in the active Agent tab, keeping its draft.

  A start that never bound a session runs again with the same request, so the tab returns to Starting. A session whose provider failed retries that provider on the same session; the session's connection events move the tab back to Starting. Any other lifecycle is left unchanged. Unlike a new session, nothing is reset.
  """
  @spec retry_start(state()) :: state()
  def retry_start(state) do
    case active_start_failure(state) do
      {workspace_id, %StartFailure{remedy: {:retry, %StartRequest{} = request}}} ->
        request =
          case request.follow_up do
            {:home_prompt, _draft} -> StartRequest.new(request.hooks?, request.recover?, nil)
            _other -> request
          end

        begin_start(state, workspace_id, request)

      {_workspace_id, %StartFailure{remedy: {:retry, :provider}}} ->
        MingaEditor.Agent.ConnectionAction.schedule_current(state, :retry)

      _not_retryable ->
        state
    end
  end

  @doc """
  Runs the remedy the active tab's failed start offers: a retry runs `retry_start/1`, a setup opens the model and provider picker. Any other lifecycle is left unchanged. The draft is never touched or sent.
  """
  @spec run_start_remedy(state()) :: state()
  def run_start_remedy(state) do
    case UIState.start_remedy(state.workspace.agent_ui) do
      :retry -> retry_start(state)
      :set_up_provider -> MingaEditor.UI.Picker.AgentModelSource.open(state)
      nil -> state
    end
  end

  @spec active_start_failure(state()) :: {String.t() | pos_integer(), StartFailure.t()} | nil
  defp active_start_failure(%EditorState{last_conversation: id} = state) when is_binary(id) do
    case UIState.start_failure(state.workspace.agent_ui) do
      %StartFailure{} = failure -> {id, failure}
      nil -> nil
    end
  end

  defp active_start_failure(_state), do: nil

  @spec start_on_model(state(), String.t(), ModelSelection.t() | nil) :: state()
  defp start_on_model(state, _workspace_id, nil), do: state

  defp start_on_model(state, workspace_id, %ModelSelection{} = selection),
    do: update_workspace_ui(state, workspace_id, &UIState.start_on_model(&1, selection))

  @spec begin_start(state(), String.t(), StartRequest.t()) :: state()
  defp begin_start(state, workspace_id, %StartRequest{} = request) do
    with false <- SessionStart.pending?(state, workspace_id),
         {:ok, state} <- TaskWorkflow.reserve_live(state, workspace_id, request.follow_up) do
      state
      |> update_workspace_ui(workspace_id, &UIState.transition_chat(&1, :starting))
      |> CatalogStartup.continue(
        {:start, workspace_id, request.hooks?, request.recover?, request.follow_up}
      )
    else
      {:error, :live_capacity} ->
        NoticeWorkflow.publish(
          state,
          "Minga is at its limit for externally started conversations."
        )

      _already_starting ->
        state
    end
  end

  @doc "Starts the exact conversation once the model catalog is ready."
  @spec start_catalog_ready(
          state(),
          String.t(),
          boolean(),
          boolean(),
          SessionStart.follow_up()
        ) :: state()
  def start_catalog_ready(state, workspace_id, hooks?, recover?, follow_up) do
    Minga.Telemetry.span([:minga, :agent, :start_agent_session], %{}, fn ->
      do_start_agent_session(state, workspace_id, StartRequest.new(hooks?, recover?, follow_up))
    end)
  end

  @type catalog_start_result ::
          {:ready, boolean(), boolean(), SessionStart.follow_up()} | {:failed, StartFailure.t()}

  @doc """
  Finishes a start that waited for the model catalog, in the workspace it was requested for.

  Stale when that workspace is gone, already has a session or a start in flight, or no longer shows the starting chat. Focus never changes.
  """
  @spec complete_deferred_start(state(), String.t(), catalog_start_result()) ::
          {:ok, state()} | :stale
  def complete_deferred_start(state, workspace_id, result) do
    if deferred_start_current?(state, workspace_id),
      do: {:ok, finish_deferred_start(state, workspace_id, result)},
      else: :stale
  end

  @spec finish_deferred_start(state(), String.t(), catalog_start_result()) ::
          state()
  defp finish_deferred_start(state, workspace_id, {:ready, hooks?, recover?, follow_up}),
    do: start_catalog_ready(state, workspace_id, hooks?, recover?, follow_up)

  defp finish_deferred_start(state, workspace_id, {:failed, %StartFailure{} = failure}),
    do: workspace_start_failed(state, workspace_id, failure)

  @spec deferred_start_current?(state(), String.t()) :: boolean()
  defp deferred_start_current?(state, id) when is_binary(id) do
    not SessionStart.pending?(state, id) and
      match?(
        {:ok, %Conversation{session: nil, ui: %UIState{chat_lifecycle: :starting}}},
        Conversations.fetch(state, id)
      )
  end

  @doc """
  Shows a startup failure in the active Agent tab and keeps its draft.

  The tab shows the failure's cause and remedy. It does not mark the Agent errored; the chat, tab and status bar derive their "needs you" status from the failed lifecycle.
  """
  @spec startup_failed(state(), StartFailure.t()) :: state()
  def startup_failed(state, %StartFailure{} = failure) do
    Minga.Log.error(:agent, "[Agent] #{failure.message}")
    state = fail_drawer_task(state, failure)

    state
    |> TraditionalWorkflow.install_agent_ui(UIState.fail_start(state.workspace.agent_ui, failure))
    |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.refresh_after_conversation_change()
  end

  # A start the tasks drawer asked for shows its failure on the drawer's row too.
  @spec fail_drawer_task(state(), StartFailure.t()) :: state()
  defp fail_drawer_task(
         state,
         %StartFailure{remedy: {:retry, %StartRequest{follow_up: follow_up}}} = failure
       ),
       do: MingaEditor.Agent.TaskWorkflow.start_failed(state, follow_up, failure.headline)

  defp fail_drawer_task(state, %StartFailure{}), do: state

  @doc "Shows a startup failure in the exact conversation and preserves its draft."
  @spec workspace_start_failed(state(), String.t(), StartFailure.t()) :: state()
  def workspace_start_failed(state, id, %StartFailure{} = failure) when is_binary(id) do
    state = fail_drawer_task(state, failure)
    {state, failure} = restore_failed_home_draft(state, id, failure)

    state
    |> update_workspace_ui(id, &UIState.fail_start(&1, failure))
    |> TaskWorkflow.retire_refused_start(id)
    |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.refresh_after_conversation_change()
  end

  @doc "Restores an unsent Home draft if start or send failed."
  @spec restore_home_draft(state(), String.t(), Launchpad.composer_submission()) :: state()
  def restore_home_draft(state, id, %{images: [_ | _]} = draft) do
    restored = MingaEditor.Commands.Launchpad.restore_image_prompt(state, draft)

    if restored === state do
      state
      |> Conversations.update(id, &Conversation.retain_home_image_draft(&1, draft))
      |> NoticeWorkflow.publish(
        "Your unsent screenshot prompt was kept. Reopen its project Home with an empty draft to recover it."
      )
    else
      restored
    end
  end

  def restore_home_draft(state, id, draft)
      when is_binary(id) and is_binary(draft) and draft != "" do
    update_workspace_ui(state, id, fn ui ->
      ui = PromptBuffer.ensure(ui)
      current = PromptBuffer.prompt_text(ui)

      cond do
        current == draft or String.starts_with?(current, draft <> "\n\n") ->
          ui

        String.trim(current) == "" ->
          ui
          |> PromptBuffer.set_prompt_text(draft)
          |> UIState.record_prompt_edit()

        true ->
          ui
          |> PromptBuffer.set_prompt_text(draft <> "\n\n" <> current)
          |> UIState.record_prompt_edit()
      end
    end)
  end

  def restore_home_draft(state, _id, _draft), do: state

  @doc "Records a Home draft awaiting the started session's initial provider outcome."
  @spec track_pending_home_draft(state(), String.t(), pid(), Launchpad.composer_submission()) ::
          state()
  def track_pending_home_draft(state, id, session, draft)
      when is_binary(id) and is_pid(session) and draft != "" do
    Conversations.update(state, id, fn
      %Conversation{session: ^session} = conv ->
        Conversation.set_pending_home_draft(conv, draft, session)

      other ->
        other
    end)
  end

  def track_pending_home_draft(state, _id, _session, _draft), do: state

  @doc "Restores and clears a pending Home draft if the originating Session's initial request fails or exits."
  @spec restore_pending_home_draft(state(), pid() | nil, String.t() | nil) :: state()
  def restore_pending_home_draft(state, session, error_reason \\ nil)

  def restore_pending_home_draft(state, session, error_reason) when is_pid(session) do
    case pending_home_draft_for_session(state, session) do
      {id, draft} ->
        apply_pending_home_draft_restore(state, id, session, draft, error_reason)

      nil ->
        state
    end
  end

  def restore_pending_home_draft(state, _session, _error_reason), do: state

  @doc "Restores a pending Home draft and preserves a non-empty failure reason on the originating conversation."
  @spec restore_pending_home_draft_with_error(state(), pid() | nil, term()) :: state()
  def restore_pending_home_draft_with_error(state, session, message) do
    case restore_pending_home_draft_with_error_result(state, session, message) do
      {:restored, _reason, restored} -> restored
      {:retained, _reason, retained} -> retained
      :unchanged -> state
    end
  end

  @doc "Returns whether the failed Home draft was restored, retained for later recovery, or already settled."
  @spec restore_pending_home_draft_with_error_result(state(), pid() | nil, term()) ::
          {:restored | :retained, String.t(), state()} | :unchanged
  def restore_pending_home_draft_with_error_result(state, session, message)
      when is_pid(session) do
    case pending_home_draft_for_session(state, session) do
      {id, draft} ->
        reason = normalize_home_draft_error(message)
        updated = apply_pending_home_draft_restore(state, id, session, draft, reason)

        case Conversations.fetch(updated, id) do
          {:ok, %Conversation{pending_home_draft: ^draft, pending_home_draft_session: nil}} ->
            {:retained, reason, updated}

          _ ->
            {:restored, reason, updated}
        end

      nil ->
        :unchanged
    end
  end

  def restore_pending_home_draft_with_error_result(_state, _session, _message), do: :unchanged

  @spec maybe_record_restored_home_draft_error(Conversation.t(), String.t() | nil) ::
          Conversation.t()
  defp maybe_record_restored_home_draft_error(conv, reason)
       when is_binary(reason) and reason != "",
       do: Conversation.set_restored_home_draft_error(conv, reason)

  defp maybe_record_restored_home_draft_error(conv, _reason), do: conv

  @spec normalize_home_draft_error(term()) :: String.t()
  defp normalize_home_draft_error(message) when is_binary(message) do
    if String.trim(message) != "",
      do: message,
      else: "Agent provider stopped before sending your prompt."
  end

  defp normalize_home_draft_error(_other),
    do: "Agent provider stopped before sending your prompt."

  @doc """
  Restores and clears `draft` into conversation `id` only while `pending_home_draft` still matches `draft` for `session`.

  When `error_reason` is a non-empty binary, retains it on the originating conversation until the next turn succeeds. Prevents a late follow-up error or exit settlement from re-inserting the original draft after a session error event or restart already restored it and the user began editing.
  """
  @spec restore_pending_home_draft_for(
          state(),
          String.t(),
          pid() | nil,
          Launchpad.composer_submission(),
          String.t() | nil
        ) :: state()
  def restore_pending_home_draft_for(state, id, session, draft, error_reason \\ nil)

  def restore_pending_home_draft_for(state, id, session, draft, error_reason)
      when is_binary(id) and is_pid(session) and draft != "" do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{pending_home_draft: ^draft, pending_home_draft_session: ^session}} ->
        apply_pending_home_draft_restore(state, id, session, draft, error_reason)

      _already_settled ->
        state
    end
  end

  def restore_pending_home_draft_for(state, _id, _session, _draft, _error_reason), do: state

  @spec apply_pending_home_draft_restore(
          state(),
          String.t(),
          pid(),
          Launchpad.composer_submission(),
          String.t() | nil
        ) :: state()
  defp apply_pending_home_draft_restore(state, id, session, draft, error_reason) do
    state
    |> Conversations.update(id, fn conv ->
      conv
      |> Conversation.clear_pending_home_draft(session)
      |> maybe_record_restored_home_draft_error(error_reason)
    end)
    |> restore_home_draft(id, draft)
  end

  @doc "Clears a pending Home draft once the originating Session's initial turn settles or emits work."
  @spec clear_pending_home_draft(state(), pid() | nil) :: state()
  def clear_pending_home_draft(state, session) when is_pid(session) do
    case pending_home_draft_for_session(state, session) do
      {id, _draft} ->
        Conversations.update(state, id, &Conversation.clear_pending_home_draft(&1, session))

      nil ->
        state
    end
  end

  def clear_pending_home_draft(state, _session), do: state

  @spec pending_home_draft_for_session(state(), pid()) ::
          {String.t(), Launchpad.composer_submission()} | nil
  defp pending_home_draft_for_session(%{conversations: conversations}, session) do
    Enum.find_value(conversations, fn
      {id, %Conversation{pending_home_draft: draft, pending_home_draft_session: ^session}}
      when draft not in [nil, ""] ->
        {id, draft}

      _other ->
        nil
    end)
  end

  @doc "Returns true when `event` proves the initial Home request completed, stopped after admission, or produced work."
  @spec settles_pending_home_draft?(term()) :: boolean()
  def settles_pending_home_draft?(:turn_completed), do: true
  def settles_pending_home_draft?(:turn_aborted), do: true

  def settles_pending_home_draft?(
        {:tool_started, %MingaAgent.Event.ToolStart{execution: :running}}
      ),
      do: true

  def settles_pending_home_draft?({:tool_executing, _id, _name, _args}), do: true
  def settles_pending_home_draft?({:approval_pending, _approval}), do: true
  def settles_pending_home_draft?({:question_requested, _target, _question}), do: true
  def settles_pending_home_draft?(_event), do: false

  @doc "Clears a pending Home draft if `event` proves the initial Home request settled or produced work."
  @spec maybe_clear_pending_home_draft(state(), pid() | nil, term()) :: state()
  def maybe_clear_pending_home_draft(state, session, event) do
    if settles_pending_home_draft?(event) do
      state
      |> clear_pending_home_draft(session)
      |> clear_restored_home_draft_error(session)
    else
      state
    end
  end

  @doc "Clears any retained restored-draft error for `session` and the active foreground cache when matching."
  @spec clear_restored_home_draft_error(state(), pid() | nil) :: state()
  def clear_restored_home_draft_error(state, session) when is_pid(session) do
    case Conversations.id_for_session(state, session) do
      nil -> state
      id -> clear_restored_home_draft_error_for_id(state, id, session)
    end
  end

  def clear_restored_home_draft_error(state, _session), do: state

  @doc "Clears a retained restored-draft error on conversation `id` when still bound to `session`."
  @spec clear_restored_home_draft_error_for_id(state(), String.t() | nil, pid() | nil) ::
          state()
  def clear_restored_home_draft_error_for_id(state, id, session)
      when is_binary(id) and is_pid(session) do
    had_restored_error? = is_binary(Conversations.restored_home_draft_error(state, id, session))

    state =
      Conversations.update(state, id, &Conversation.clear_restored_home_draft_error(&1, session))

    if had_restored_error? and state.last_conversation == id and
         Conversations.session(state) == session,
       do: TraditionalWorkflow.clear_agent_error(state),
       else: state
  end

  def clear_restored_home_draft_error_for_id(state, _id, _session), do: state

  @doc "Clears a previously restored Home draft if the composer still matches `draft` verbatim."
  @spec clear_matching_home_draft(state(), String.t(), String.t()) :: state()
  def clear_matching_home_draft(state, id, draft)
      when is_binary(id) and is_binary(draft) and draft != "" do
    update_workspace_ui(state, id, fn ui ->
      if is_pid(ui.panel.prompt_buffer) and PromptBuffer.prompt_text(ui) == draft do
        PromptBuffer.clear_input_and_scroll(ui)
      else
        ui
      end
    end)
  end

  def clear_matching_home_draft(state, _id, _draft), do: state

  @spec restore_failed_home_draft(state(), String.t(), StartFailure.t()) ::
          {state(), StartFailure.t()}
  defp restore_failed_home_draft(
         state,
         id,
         %StartFailure{remedy: {:retry, %StartRequest{follow_up: {:home_prompt, draft}}}} =
           failure
       ) do
    {restore_home_draft(state, id, draft), StartFailure.retire_home_prompt(failure)}
  end

  defp restore_failed_home_draft(state, _id, failure), do: {state, failure}

  # The panel takes its model from configuration only (#3641). With no
  # configured model it reads "Resolving model…" until the session's
  # connection reports the model the session resolved.
  @spec do_start_agent_session(state(), String.t(), StartRequest.t()) :: state()
  defp do_start_agent_session(state, id, %StartRequest{} = request) when is_binary(id) do
    with {:ok,
          %Conversation{
            session: nil,
            remote_session: nil,
            ui: ui,
            launch_folder: selection,
            provider_id: provider_id,
            initial_model_selection: initial_model_selection
          }} <-
           Conversations.fetch(state, id),
         {:ok, folder} <- WorkingFolder.validate_launch(selection) do
      start_in_folder(
        state,
        id,
        ui,
        folder,
        selection,
        request,
        provider_id,
        initial_model_selection
      )
    else
      :folder_changed ->
        workspace_start_failed(state, id, StartFailure.launch_folder_changed(request))

      _gone_or_attached ->
        state
    end
  end

  @spec start_in_folder(
          state(),
          String.t(),
          UIState.t(),
          WorkingFolder.t(),
          WorkingFolder.launch_selection(),
          StartRequest.t(),
          String.t() | nil,
          ModelSelection.t() | nil
        ) ::
          state()
  defp start_in_folder(
         state,
         id,
         ui,
         folder,
         selection,
         request,
         provider_id,
         initial_model_selection
       ) do
    view = project_view_from_root(WorkingFolder.root(folder), request)

    if task_launch_allowed?(state, id, request.follow_up, view) do
      effective_provider_id =
        resolve_effective_provider_id(
          provider_id,
          state.interaction.options_server,
          state.agent_connection.agent_provider_module
        )

      panel =
        resolve_start_panel(
          ui.panel,
          state.interaction.options_server,
          request.follow_up,
          effective_provider_id
        )

      state = update_workspace_ui(state, id, &UIState.replace_panel(&1, panel))

      opts =
        state
        |> session_start_opts(
          panel,
          view,
          folder,
          request.hooks?,
          request.recover?,
          effective_provider_id
        )
        |> maybe_put_initial_model_selection(initial_model_selection)
        |> Keyword.put(:session_id, id)
        |> Keyword.put(:launch_folder, selection)
        |> put_conversation_title(request.follow_up)
        |> manage_task_conversation(state, id, view)

      SessionStart.request(state, id, opts, request)
    else
      workspace_start_failed(state, id, StartFailure.launch_folder_changed(request))
    end
  end

  @spec maybe_put_initial_model_selection(keyword(), ModelSelection.t() | nil) :: keyword()
  defp maybe_put_initial_model_selection(opts, %ModelSelection{} = selection),
    do: Keyword.put(opts, :initial_model_selection, selection)

  defp maybe_put_initial_model_selection(opts, nil), do: opts

  @spec task_launch_allowed?(state(), String.t(), SessionStart.follow_up(), ProjectView.t() | nil) ::
          boolean()
  defp task_launch_allowed?(state, id, {:task_prompt, _, _, _, launch}, view) do
    not is_nil(view) and not is_nil(TaskWorkflow.live_token(state, id)) and
      TaskWorkflow.in_launch_scope?(state, launch)
  end

  defp task_launch_allowed?(_state, _id, _ui, _view), do: true

  @spec manage_task_conversation(keyword(), state(), String.t(), ProjectView.t() | nil) ::
          keyword()
  defp manage_task_conversation(opts, state, id, %ProjectView{launch_folder: {_, _}}) do
    Keyword.put(
      opts,
      :managed_task_conversation,
      {self(), id, TaskWorkflow.live_token(state, id)}
    )
  end

  defp manage_task_conversation(opts, _state, _id, _view), do: opts

  @spec resolve_start_panel(
          Panel.t(),
          Minga.Config.Options.server(),
          SessionStart.follow_up(),
          String.t() | nil
        ) ::
          Panel.t()
  defp resolve_start_panel(
         panel,
         _options_server,
         {:mcp_session, _label, explicit_model},
         _provider_id
       )
       when is_binary(explicit_model) and explicit_model != "" do
    panel
  end

  defp resolve_start_panel(panel, options_server, _follow_up, provider_id) do
    if explicit_extension_provider_id?(provider_id) do
      panel
    else
      Panel.ensure_configured_model(panel, options_server)
    end
  end

  @spec explicit_extension_provider_id?(String.t() | nil) :: boolean()
  defp explicit_extension_provider_id?(provider_id)
       when is_binary(provider_id) and provider_id not in ["", "native"],
       do: true

  defp explicit_extension_provider_id?(_provider_id), do: false

  @spec put_conversation_title(keyword(), SessionStart.follow_up()) :: keyword()
  defp put_conversation_title(opts, {:prompt, goal, _task}),
    do: Keyword.put(opts, :conversation_title, goal)

  defp put_conversation_title(opts, {:attached_task, goal, _task, _snapshots}),
    do: Keyword.put(opts, :conversation_title, goal)

  defp put_conversation_title(opts, {:task_prompt, goal, _task, _handle, _launch}),
    do: Keyword.put(opts, :conversation_title, goal)

  defp put_conversation_title(opts, {:mcp_session, label, _model}) when is_binary(label),
    do: Keyword.put(opts, :conversation_title, label)

  defp put_conversation_title(opts, _follow_up), do: opts

  @spec launch_working_folder(state(), String.t()) :: WorkingFolder.t()
  defp launch_working_folder(state, session_id) do
    tree = state.workspace.file_tree
    file_candidate = WorkingFolder.for_file(source_path(state.workspace.windows))

    candidates =
      if tree.browsing_only? do
        [WorkingFolder.at(project_server_root(state)), file_candidate]
      else
        [
          WorkingFolder.at(SessionState.project_root(state.workspace)),
          WorkingFolder.at(tree.project_root),
          WorkingFolder.at(project_server_root(state)),
          file_candidate
        ]
      end

    candidate = WorkingFolder.first_available(candidates)

    if WorkingFolder.available?(candidate),
      do: candidate,
      else: WorkingFolder.scratch(session_id)
  end

  @spec project_server_root(state()) :: String.t() | nil
  defp project_server_root(%EditorState{interaction: %{project_server: nil}}), do: nil

  defp project_server_root(%EditorState{interaction: %{project_server: server}}) do
    Minga.Project.root(server)
  catch
    :exit, _reason -> nil
  end

  @spec source_path(Windows.t()) :: String.t() | nil
  defp source_path(windows) do
    case Windows.active_struct(windows) do
      %Window{content: {:buffer, buffer}} ->
        buffer_file_path(buffer)

      %Window{content: {:agent_chat, _id}, launched_from: source} ->
        case Windows.fetch(windows, ConversationWorkflow.return_window(windows, source)) do
          {:ok, %Window{content: {:buffer, buffer}}} -> buffer_file_path(buffer)
          _not_a_file -> nil
        end

      _not_a_file ->
        nil
    end
  end

  @spec buffer_file_path(pid()) :: String.t() | nil
  defp buffer_file_path(buffer) do
    case Buffer.file_path(buffer) do
      path when is_binary(path) -> path
      _no_file -> nil
    end
  catch
    :exit, _reason -> nil
  end

  @spec update_workspace_ui(state(), String.t(), (UIState.t() -> UIState.t())) ::
          state()
  defp update_workspace_ui(state, id, transition) when is_binary(id) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{ui: ui}} ->
        if state.last_conversation == id,
          do: TraditionalWorkflow.install_agent_ui(state, transition.(ui)),
          else: Conversations.put_ui(state, id, transition.(ui))

      :error ->
        state
    end
  end

  @spec session_start_opts(
          state(),
          Panel.t(),
          ProjectView.t() | nil,
          WorkingFolder.t(),
          boolean(),
          boolean(),
          String.t() | nil
        ) ::
          keyword()
  defp session_start_opts(
         state,
         panel,
         project_view,
         working_folder,
         hooks?,
         recover?,
         provider_id
       ) do
    effective_provider_id =
      resolve_effective_provider_id(
        provider_id,
        state.interaction.options_server,
        state.agent_connection.agent_provider_module
      )

    model_name =
      if explicit_extension_provider_id?(effective_provider_id) and
           panel.model_name in ["", MingaAgent.Config.unconfigured_model()],
         do: nil,
         else: panel.model_name

    [
      thinking_level: panel.thinking_level,
      options_server: state.interaction.options_server,
      model_defaults: SessionStart.model_defaults(state),
      model_name: model_name,
      provider_name: panel.provider_name,
      session_start_hook_enabled?: hooks?,
      recover_interrupted_work?: recover?,
      provider_opts: provider_opts(state, panel, project_view, working_folder)
    ]
    |> maybe_put_provider_id(effective_provider_id)
    |> maybe_put_provider_module(
      state.agent_connection.agent_provider_module,
      effective_provider_id
    )
  end

  @spec resolve_effective_provider_id(
          String.t() | nil,
          Minga.Config.Options.server(),
          module() | nil
        ) :: String.t() | nil
  defp resolve_effective_provider_id(provider_id, options_server, module)
       when module in [nil, MingaAgent.Providers.Native] do
    if is_binary(provider_id) and provider_id != "" do
      provider_id
    else
      configured_extension_provider_id(options_server)
    end
  end

  defp resolve_effective_provider_id(_provider_id, _options_server, _module), do: nil

  @spec configured_extension_provider_id(Minga.Config.Options.server()) :: String.t() | nil
  defp configured_extension_provider_id(options_server) do
    case Minga.Config.Options.get(options_server, :agent_provider) do
      provider_id when is_binary(provider_id) and provider_id not in ["", "native"] ->
        provider_id

      _other ->
        nil
    end
  rescue
    ArgumentError -> nil
  catch
    :exit, _reason -> nil
  end

  @spec maybe_put_provider_id(keyword(), String.t() | nil) :: keyword()
  defp maybe_put_provider_id(opts, provider_id)
       when is_binary(provider_id) and provider_id != "",
       do: Keyword.put(opts, :provider_id, provider_id)

  defp maybe_put_provider_id(opts, _provider_id), do: opts

  @doc "Connects the local GUI to an existing remote agent session."
  @spec connect_remote_session(
          state(),
          String.t(),
          String.t(),
          pid(),
          String.t(),
          non_neg_integer()
        ) ::
          state()
  def connect_remote_session(
        state,
        server_name,
        session_id,
        remote_pid,
        token,
        last_seen_event_id \\ 0
      )
      when is_binary(server_name) and is_binary(session_id) and is_pid(remote_pid) and
             is_binary(token) and is_integer(last_seen_event_id) and last_seen_event_id >= 0 do
    if MingaEditor.Agent.ConversationRestore.accepts_identity?(state, {session_id, server_name}) do
      MingaEditor.Agent.ConversationRestore.schedule_remote(
        state,
        {session_id, server_name},
        remote_pid,
        token,
        last_seen_event_id
      )
    else
      NoticeWorkflow.publish(state, "That session ID belongs to another conversation")
    end
  end

  @doc "Starts a new agent session on a connected remote server and opens it locally."
  @spec start_remote_session(state(), String.t()) :: state()
  def start_remote_session(state, server_name) when is_binary(server_name) do
    case ConnectionManager.resolve(server_name, state.remote.manager) do
      {:ok, row} ->
        start_remote_session(state, server_name, row)

      {:error, :disconnected} ->
        NoticeWorkflow.publish(
          state,
          "Remote server #{server_name} is disconnected"
        )

      {:error, :upgrade_required} ->
        NoticeWorkflow.publish(
          state,
          "Remote server #{server_name} requires an upgrade (run: minga remote upgrade #{server_name})"
        )

      {:error, :not_found} ->
        NoticeWorkflow.publish(
          state,
          "Unknown remote server #{server_name}"
        )
    end
  end

  @spec start_remote_session(state(), String.t(), ConnectionManager.destination()) :: state()
  def start_remote_session(state, name, %{name: name, status: :connected} = row) do
    opts = remote_session_opts(state)
    ref = make_ref()
    context = {:start, row, start_origin(state, ref)}

    case Minga.Distribution.Work.start(
           row,
           :editor,
           fn -> remote_start_session(row.node, opts) end,
           key: :start_session
         ) do
      {:ok, admitted} ->
        state = Operation.watch_manager(state, row.owner)

        remote =
          state.remote
          |> Remote.begin_start(ref)
          |> Remote.track(admitted, __MODULE__, context, row)

        %{state | remote: remote}

      {:error, reason} ->
        NoticeWorkflow.publish_failure(
          state,
          "Failed to start remote session: #{inspect(reason)}"
        )
    end
  end

  @doc "Resolves the exact displayed tool approval through the local or remote session boundary."
  @spec respond_to_approval_pid(
          state(),
          pid(),
          Session.approval_target(),
          Session.approval_decision()
        ) ::
          :ok | {:error, term()}
  def respond_to_approval_pid(
        _state,
        session,
        %MingaAgent.ToolApproval.Target{} = target,
        decision
      )
      when is_pid(session) and node(session) == node() do
    # Foreground Ingest holds the driver subscription.
    # Local Editor decisions use the trusted entry point, which validates the full target atomically.
    Session.respond_to_approval(session, target, decision)
  catch
    :exit, reason -> {:error, {:session_unavailable, reason}}
  end

  def respond_to_approval_pid(
        state,
        session,
        %MingaAgent.ToolApproval.Target{} = target,
        decision
      )
      when is_pid(session) do
    state
    |> SessionClient.driver(session)
    |> SessionClient.drive({:approve, target, decision})
  end

  @doc "Stops a session pid, routing remote pids to their owning node."
  @spec stop_session_pid(pid()) :: :ok | {:error, term()}
  def stop_session_pid(session) when is_pid(session) and node(session) == node() do
    MingaAgent.SessionManager.stop_session_by_pid(session)
  catch
    :exit, reason -> {:error, reason}
  end

  def stop_session_pid(session) when is_pid(session) do
    SessionClient.stop_session_pid(session)
  end

  @doc "Detaches from the current remote agent session without stopping it."
  @spec detach_current_remote_session(state()) :: state()
  def detach_current_remote_session(state) do
    case detach_terminal(state) do
      {{:error, :not_attached}, _} ->
        case MingaEditor.Agent.ConversationRestore.cancel_open(state) do
          {:ok, state} -> NoticeWorkflow.publish(state, "Canceled remote conversation open")
          :none -> NoticeWorkflow.publish(state, "No attached remote session")
        end

      {_result, next} ->
        next
    end
  end

  @doc "Detaches only an installed driver; a pending open isn't an attached session."
  @spec detach_terminal(state(), GenServer.from() | nil) ::
          {:pending | {:error, :not_attached}, state()}
  def detach_terminal(state, from \\ nil) do
    with session when is_pid(session) and node(session) != node() <- Conversations.session(state),
         %SessionClient.Attachment{} = driver <- SessionClient.driver(state, session) do
      target = driver.destination || node(session)

      next =
        Operation.start(
          state,
          target,
          __MODULE__,
          {:detach, driver, from},
          fn ->
            SessionClient.drive(driver, :detach)
          end,
          key: {:detach, driver.pid},
          timeout: 17_000
        )

      {:pending, next}
    else
      _ -> {{:error, :not_attached}, state}
    end
  end

  @doc "Stops the current agent session, routing remote sessions to their remote manager."
  @spec stop_current_session(state()) :: state()
  def stop_current_session(state) do
    MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.guard_read_only_peek(
      state,
      &do_stop_current_session/1
    )
  end

  @spec do_stop_current_session(state()) :: state()
  defp do_stop_current_session(state) do
    case MingaEditor.State.Conversations.session(state) do
      nil ->
        state

      session when node(session) == node() ->
        MingaAgent.SessionManager.stop_session_by_pid(
          state.agent_connection.session_manager,
          session
        )

        state

      session ->
        stop_remote_session(state, session)
    end
  catch
    :exit, reason ->
      NoticeWorkflow.publish(
        state,
        "Failed to stop session: #{inspect(reason)}"
      )
  end

  # ── Code block helpers ─────────────────────────────────────────────────────

  @doc """
  Opens a code block from an agent chat message as an unnamed buffer.

  Creates a new buffer with the code block content, sets its filetype
  based on the language tag, and displays it in the preview pane.
  """
  @spec open_code_block(state(), String.t(), String.t()) :: state()
  def open_code_block(state, language, content) do
    name = buffer_name_for_language(language)
    filetype = filetype_from_language(language)
    old_buffer = state.workspace.buffers.active

    case Buffer.start_link(
           content: content,
           buffer_name: name,
           filetype: filetype,
           options_server: state.interaction.options_server
         ) do
      {:ok, buf} ->
        buffers = MingaEditor.State.Buffers.set_active_override(state.workspace.buffers, buf)
        workspace = MingaEditor.Session.State.set_buffers(state.workspace, buffers)

        %{state | workspace: workspace}
        |> maybe_log_code_block_opened(language)
        |> HighlightSync.ensure_active_buffer_presentation(old_buffer)

      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "Failed to open code block: #{inspect(reason)}"
        )
    end
  end

  @spec maybe_log_code_block_opened(state(), String.t()) :: state()
  defp maybe_log_code_block_opened(state, language) do
    case MingaEditor.State.Conversations.session(state) do
      nil ->
        state

      session ->
        Session.add_system_message(
          session,
          "Opened #{code_block_language_label(language)} code block in buffer"
        )

        state
    end
  end

  @spec code_block_language_label(String.t()) :: String.t()
  defp code_block_language_label(""), do: "text"
  defp code_block_language_label(language), do: language

  @doc "Formats a session start error into a user-facing message."
  @spec format_session_error(term()) :: String.t()
  def format_session_error({:noproc, _}), do: "Agent supervisor not running"
  def format_session_error(reason), do: "Failed to start session: #{inspect(reason)}"

  # ── Private helpers ────────────────────────────────────────────────────────

  defp start_origin(state), do: start_origin(state, state.remote.foreground_start)

  defp start_origin(state, ref),
    do:
      {ref, state.last_conversation, state.workspace.windows.active,
       state.workspace.buffers.active}

  @impl true
  @spec remote_result(state(), term(), term()) :: state()
  def remote_result(state, {:start, row, origin}, {:ok, id, pid, token}) do
    if start_origin(state) == origin and node(pid) == row.node,
      do:
        connect_remote_session(
          %{state | remote: Remote.withdraw_open(state.remote)},
          row.name,
          id,
          pid,
          token
        ),
      else: MingaEditor.Remote.Discovery.start(state, row)
  end

  def remote_result(state, {:start, _, origin}, {:error, reason}) do
    if start_origin(state) == origin do
      NoticeWorkflow.publish_failure(
        %{state | remote: Remote.withdraw_open(state.remote)},
        "Failed to start remote session: #{inspect(reason)}"
      )
    else
      state
    end
  end

  def remote_result(state, {:stop, session}, {:error, reason}) do
    if is_binary(Conversations.id_for_session(state, session)),
      do:
        NoticeWorkflow.publish_failure(state, "Failed to stop remote session: #{inspect(reason)}"),
      else: state
  end

  def remote_result(state, {:stop, _}, :ok), do: state

  def remote_result(state, {:detach, driver, from}, result) do
    if from, do: GenServer.reply(from, if(result == :ok, do: :ok, else: {:error, :detach_failed}))

    case Conversations.fetch(state, driver.id) do
      {:ok, %Conversation{remote_driver: ^driver, remote_session: %RemoteSession{} = remote}} ->
        if result == :ok,
          do: detached(state, driver.id, driver.session, remote),
          else: NoticeWorkflow.publish_failure(state, "Failed to detach remote session")

      _ ->
        state
    end
  end

  @doc "Submits the displayed approval to its original driver without blocking input."
  @spec answer_remote(state(), pid(), term(), term(), module(), term()) :: state()
  def answer_remote(state, session, target, decision, handler, context) do
    driver = SessionClient.driver(state, session)

    Operation.session(
      state,
      session,
      handler,
      context,
      fn ->
        SessionClient.drive(driver, {:approve, target, decision})
      end,
      key: {:approval, session, target},
      timeout: 17_000
    )
  end

  @spec remote_session_opts(state()) :: keyword()
  defp remote_session_opts(state) do
    panel = state.workspace.agent_ui.panel
    [thinking_level: panel.thinking_level]
  end

  @spec remote_start_session(node(), keyword()) ::
          {:ok, String.t(), pid(), String.t()} | {:error, term()}
  defp remote_start_session(remote_node, opts) do
    case SessionClient.start_session(remote_node, opts) do
      {:ok, %{session_id: session_id, pid: pid, token: token}} -> {:ok, session_id, pid, token}
      {:error, _reason} = error -> error
    end
  end

  defp detached(state, id, session, remote) do
    state
    |> MingaEditor.Agent.DraftWorkflow.flush_held_image_attaches(id, :disconnected)
    |> MingaEditor.Agent.ConversationRestore.cancel_remote({id, remote.server_name})
    |> MingaEditor.Agent.TaskWorkflow.stopped(session)
    |> MingaEditor.Agent.SessionEventWorkflow.session_unreachable(session, :unavailable)
    |> Conversations.ended(id, :idle)
    |> Conversations.update(
      id,
      &Conversation.set_remote_session(
        &1,
        RemoteSession.set_connection_status(remote, :unavailable)
      )
    )
    |> NoticeWorkflow.publish("Detached remote session #{id}")
  end

  defp stop_remote_session(state, session) do
    target = SessionClient.target(SessionClient.driver(state, session), session)

    Operation.session(
      state,
      session,
      __MODULE__,
      {:stop, session},
      fn ->
        SessionClient.stop_session_pid(session, target)
      end,
      key: {:stop, session}
    )
  end

  @spec buffer_name_for_language(String.t()) :: String.t()
  defp buffer_name_for_language(""), do: "*Agent: text*"
  defp buffer_name_for_language(lang), do: "*Agent: #{lang}*"

  @spec filetype_from_language(String.t()) :: atom() | nil
  defp filetype_from_language(""), do: nil

  defp filetype_from_language(lang) do
    mapping = %{
      "elixir" => :elixir,
      "ex" => :elixir,
      "exs" => :elixir,
      "javascript" => :javascript,
      "js" => :javascript,
      "typescript" => :typescript,
      "ts" => :typescript,
      "python" => :python,
      "py" => :python,
      "ruby" => :ruby,
      "rb" => :ruby,
      "rust" => :rust,
      "rs" => :rust,
      "go" => :go,
      "golang" => :go,
      "zig" => :zig,
      "c" => :c,
      "cpp" => :cpp,
      "c++" => :cpp,
      "java" => :java,
      "json" => :json,
      "yaml" => :yaml,
      "yml" => :yaml,
      "toml" => :toml,
      "html" => :html,
      "css" => :css,
      "lua" => :lua,
      "bash" => :bash,
      "sh" => :bash,
      "shell" => :bash,
      "zsh" => :bash,
      "sql" => :sql,
      "markdown" => :markdown,
      "md" => :markdown,
      "xml" => :xml,
      "dockerfile" => :dockerfile,
      "docker" => :dockerfile,
      "makefile" => :makefile,
      "make" => :makefile
    }

    Map.get(mapping, String.downcase(lang))
  end

  @spec provider_opts(state(), Panel.t(), ProjectView.t() | nil, WorkingFolder.t()) :: keyword()
  defp provider_opts(state, panel, project_view, working_folder) do
    opts =
      state.agent_connection.agent_provider_opts
      |> Keyword.merge(
        provider: panel.provider_name,
        project_view: project_view,
        working_folder: working_folder
      )
      |> put_session_project_root(
        session_project_root(project_view, WorkingFolder.root(working_folder))
      )

    if panel.model_name in ["", MingaAgent.Config.unconfigured_model()] do
      Keyword.delete(opts, :model)
    else
      Keyword.put(opts, :model, panel.model_name)
    end
  end

  # The session works on the project the editor shows, never the launch
  # directory. A project view already carries that root; without one, the
  # editor's project root is passed explicitly.
  @spec session_project_root(ProjectView.t() | nil, String.t() | nil) :: String.t() | nil
  defp session_project_root(%ProjectView{project_root: root}, _fallback), do: root
  defp session_project_root(nil, root), do: root

  @spec put_session_project_root(keyword(), String.t() | nil) :: keyword()
  defp put_session_project_root(opts, root) when is_binary(root),
    do: Keyword.put(opts, :project_root, root)

  defp put_session_project_root(opts, nil), do: opts

  @spec maybe_put_provider_module(keyword(), module() | nil, String.t() | nil) :: keyword()
  defp maybe_put_provider_module(opts, MingaAgent.Providers.Native, provider_id)
       when is_binary(provider_id) and provider_id not in ["", "native"],
       do: opts

  defp maybe_put_provider_module(opts, provider_module, _provider_id)
       when is_atom(provider_module) and not is_nil(provider_module),
       do: Keyword.put(opts, :provider, provider_module)

  defp maybe_put_provider_module(opts, _provider_module, _provider_id), do: opts

  @spec project_view_from_root(String.t() | nil, StartRequest.t()) :: ProjectView.t() | nil
  defp project_view_from_root(nil, _request), do: nil

  defp project_view_from_root(root, request) do
    opts =
      case request.follow_up do
        {:task_prompt, _, _, _, launch} -> [launch_folder: launch]
        _ordinary -> []
      end

    case ProjectView.direct(root, opts) do
      {:ok, project_view} -> project_view
      {:error, _reason} -> nil
    end
  end
end
