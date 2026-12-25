defmodule MingaEditor.Agent.ProjectMove do
  @moduledoc """
  Moves an idle, writable agent conversation into a new or existing project folder in place, and creates new projects via `:project_new`.

  Shared by the `SPC m p` (`:agent_move_to_project`) prompt, the `:project_new` command, and the approval-gated `move_to_project` builtin tool so target validation (`MingaAgent.WorkingFolder.validate_move_target/1`), `mkdir_p` + `git init`, scratch collision checking, unreviewed-diff guarding, and editor project activation live in one place.

  All filesystem I/O, `git init`, and `Session.change_working_folder/2` calls run inside supervised tasks under `Minga.Eval.TaskSupervisor` and deliver `{:project_move_event, event}` messages back to `MingaEditor`, keeping the Editor mailbox non-blocking.
  """

  alias Minga.Buffer
  alias Minga.Editing
  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.Project.WorkspaceSnapshot
  alias MingaAgent.Session
  alias MingaAgent.Tools.MoveToProject, as: MoveTool
  alias MingaAgent.WorkingFolder
  alias MingaEditor.FileTree.Freshness, as: FileTreeFreshness
  alias MingaEditor.PromptUI
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations, Tab, TabBar, Windows}
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload
  alias MingaEditor.State.ModalOverlay.Prompt, as: PromptPayload
  alias MingaEditor.State.Prompt, as: PromptState
  alias MingaEditor.UI.Prompt.MoveToProject, as: MovePrompt
  alias MingaEditor.UI.Prompt.MoveToProjectConfirm

  @busy_message "Stop the current turn before moving this chat."

  @typedoc "Where a move request originated."
  @type origin :: :prompt | :tool

  @typedoc "Outcome of preparing or moving a scratch folder's contents."
  @type move_error ::
          WorkingFolder.move_target_error()
          | :session_busy
          | :read_only
          | :no_session
          | :session_unavailable
          | :session_timeout
          | {:session_exited, term()}
          | {:unreviewed_edits, String.t()}
          | {:collision, String.t()}
          | {:mkdir_failed, String.t(), term()}
          | {:git_init_failed, String.t(), String.t()}
          | {:file_move_failed, String.t(), term()}
          | term()

  @typedoc "A validated target waiting for scratch-file confirmation."
  @type pending_target :: %{
          required(:session) => pid(),
          required(:session_id) => String.t(),
          required(:source) => WorkingFolder.t(),
          required(:target) => WorkingFolder.move_target(),
          required(:scratch_entries) => [String.t()],
          required(:origin) => origin(),
          optional(:request_id) => reference()
        }

  @typedoc "Outcome returned by a background preparation task."
  @type prepare_result ::
          {:ready, WorkingFolder.t(), WorkingFolder.move_target()}
          | {:prompt_scratch_confirm, pending_target()}
          | {:error, move_error()}

  @typedoc "Outcome returned by a background move execution task."
  @type execute_result ::
          {:ok, String.t(), boolean(), boolean()}
          | {:error, move_error()}

  @typedoc "Outcome delivered to `MingaEditor`, including post-commit failures where the Session already moved."
  @type safe_execute_result ::
          execute_result()
          | {:committed_with_error, String.t(), move_error()}
          | {:error_with_folder, WorkingFolder.t(), move_error()}

  @typep watched_result :: safe_execute_result() | {:timeout_unmoved, String.t()}

  @typedoc "Outcome returned by a background project creation task."
  @type create_result ::
          {:ok, String.t(), boolean()}
          | {:error, move_error()}

  @typedoc "Identity of a project-creation request."
  @type create_attempt :: {:modal, reference()} | :prompt

  @typedoc "Message payload delivered from supervised tasks back to `MingaEditor`."
  @type event ::
          {:prepared, String.t(), pid(), String.t(), origin(), reference(), non_neg_integer(),
           prepare_result()}
          | {:moved, String.t(), String.t(), origin(), reference(), pid(), non_neg_integer(),
             safe_execute_result()}
          | {:worker_crash_reconciled, String.t(), reference(), pid(), WorkingFolder.t(),
             String.t(), term(), WorkingFolder.t() | nil}
          | {:session_restarted_reconciled, String.t(), pid(), WorkingFolder.t() | nil,
             MingaEditor.State.Agent.display_status() | nil, non_neg_integer(), non_neg_integer(),
             reference()}
          | {:project_created, create_attempt(), create_result()}

  @doc "The refusal sentence shown when a turn is actively running."
  @spec busy_message() :: String.t()
  def busy_message, do: @busy_message

  @doc "The refusal sentence shown when the chat has unreviewed edits in its current project."
  @spec unreviewed_message(String.t()) :: String.t()
  def unreviewed_message(project_label),
    do: "Keep or reject pending changes in #{project_label} before moving this chat."

  @doc "Opens the `SPC m p` move-to-project prompt for the active local conversation after checking idle and unreviewed-diff guards."
  @spec open(EditorState.t()) :: EditorState.t()
  def open(state) do
    case active_local_session(state) do
      nil ->
        NoticeWorkflow.publish(state, "Open a local agent chat to move it to a project.")

      {session_id, _session} ->
        cond do
          EditorState.in_flight_project_move?(state, session_id) ->
            NoticeWorkflow.publish(state, "A project move is already in progress for this chat.")

          conversation_busy?(state, session_id) ->
            NoticeWorkflow.publish(state, @busy_message)

          unreviewed_edits?(state, session_id) ->
            NoticeWorkflow.publish(state, unreviewed_message(active_project_label(state)))

          true ->
            state
            |> resync_pending_folder(session_id)
            |> PromptUI.open(MovePrompt, default: "")
        end
    end
  end

  @doc "Validates a path entered in the `SPC m p` prompt asynchronously and either confirms non-empty scratch file transfer or moves immediately."
  @spec submit_target(EditorState.t(), String.t()) :: EditorState.t()
  def submit_target(state, input) when is_binary(input) do
    case active_local_session(state) do
      nil ->
        NoticeWorkflow.publish(state, format_error(:no_session))

      {session_id, session} ->
        cond do
          EditorState.in_flight_project_move?(state, session_id) ->
            NoticeWorkflow.publish(state, "A project move is already in progress for this chat.")

          conversation_busy?(state, session_id) ->
            NoticeWorkflow.publish(state, @busy_message)

          unreviewed_edits?(state, session_id) ->
            NoticeWorkflow.publish(state, unreviewed_message(active_project_label(state)))

          true ->
            ref = make_ref()

            state
            |> supersede_pending_move(session_id, ref)
            |> start_prepare(session_id, session, input, :prompt, ref, 0)
        end
    end
  end

  @doc "Starts creating a new project directory asynchronously from `:project_new`."
  @spec start_create_project(EditorState.t(), String.t()) :: EditorState.t()
  def start_create_project(state, input) when is_binary(input) do
    editor = self()
    attempt = create_attempt(state)

    work = fn ->
      result = create_project_io(input)
      send(editor, {:project_move_event, {:project_created, attempt, result}})
    end

    start_task(state, work, "Could not start project creation.", attempt)
  end

  @doc "Completes a move asynchronously after the user answers the single `y/n` confirmation for non-empty scratch files."
  @spec confirm_scratch_move(EditorState.t(), pending_target(), boolean()) :: EditorState.t()
  def confirm_scratch_move(state, pending, move_files?) when is_boolean(move_files?) do
    request_id = Map.get(pending, :request_id)

    cond do
      is_reference(request_id) and
          not EditorState.current_project_move?(state, pending.session_id, request_id) ->
        state

      resolve_local_session(state, pending.session_id) != nil and
          not active_conversation?(state, pending.session_id) ->
        state
        |> ModalWorkflow.dismiss()
        |> EditorState.put_pending_project_move_confirm(pending.session_id, pending)

      true ->
        execute_confirmed_scratch_move(state, pending, move_files?, request_id)
    end
  end

  @doc "Cancels an open or retained scratch confirmation if it still belongs to the active request."
  @spec cancel_scratch_confirm(EditorState.t(), pending_target(), String.t()) :: EditorState.t()
  def cancel_scratch_confirm(
        state,
        pending,
        message \\ "Move to project cancelled."
      )
      when is_binary(message) do
    request_id = Map.get(pending, :request_id)

    if is_reference(request_id) and
         not EditorState.current_project_move?(state, pending.session_id, request_id) do
      state
    else
      state
      |> clear_request_state(pending.session_id, request_id)
      |> sync_active_workspace_to_conversation(pending.session_id)
      |> NoticeWorkflow.publish(message)
    end
  end

  @doc "Handles a move request broadcast by the approved `move_to_project` builtin tool, queueing per session when busy."
  @spec handle_tool_request(EditorState.t(), String.t(), String.t(), boolean()) :: EditorState.t()
  def handle_tool_request(state, session_id, canonical_path, _create?)
      when is_binary(session_id) and is_binary(canonical_path) do
    ref = make_ref()
    state = supersede_pending_move(state, session_id, ref)

    case resolve_local_session(state, session_id) do
      session when is_pid(session) ->
        if conversation_busy?(state, session_id) or
             EditorState.in_flight_project_move?(state, session_id) do
          put_pending_tool_move(state, session_id, canonical_path)
        else
          start_prepare(state, session_id, session, canonical_path, :tool, ref, 0)
        end

      nil ->
        put_pending_tool_move(state, session_id, canonical_path)
    end
  end

  @spec supersede_pending_move(EditorState.t(), String.t(), reference()) :: EditorState.t()
  defp supersede_pending_move(state, session_id, ref) do
    {dismissed_pending, state} = dismiss_open_confirm_for_session(state, session_id)
    {retained_confirm, state} = EditorState.pop_pending_project_move_confirm(state, session_id)

    {_, state} =
      state
      |> maybe_publish_superseded_confirm(dismissed_pending || retained_confirm)
      |> flush_resolved_scratch_watches(session_id)

    EditorState.begin_project_move(state, session_id, ref)
  end

  @spec maybe_publish_superseded_confirm(EditorState.t(), pending_target() | nil) ::
          EditorState.t()
  defp maybe_publish_superseded_confirm(state, %{target: {_kind, old_target}})
       when is_binary(old_target) do
    display = Project.collapse_home(old_target)

    NoticeWorkflow.publish(
      state,
      "Superseded pending move to #{display}; scratch confirmation cleared."
    )
  end

  defp maybe_publish_superseded_confirm(state, _other), do: state

  @doc "Advances the move settle epoch and executes any pending tool-requested move for the exact `session_pid` that transitioned to `:idle`, `:stopped`, or `:error`."
  @spec run_pending_if_idle(EditorState.t(), pid() | nil, atom()) :: EditorState.t()
  def run_pending_if_idle(state, session_pid, status)
      when is_pid(session_pid) and status in [:idle, :stopped, :error] do
    case Conversations.id_for_session(state, session_pid) do
      session_id when is_binary(session_id) ->
        state
        |> EditorState.note_project_move_settled(session_id)
        |> resync_pending_folder(session_id)
        |> run_pending_for_session(session_id, session_pid)

      _unknown ->
        state
    end
  end

  def run_pending_if_idle(state, _session_pid, _status), do: state

  @doc "Returns the map of currently queued tool-requested moves keyed by `session_id`."
  @spec pending_tool_moves(EditorState.t()) :: %{optional(String.t()) => String.t()}
  def pending_tool_moves(state), do: state.agent_connection.pending_project_moves

  @doc "Returns the map of retained scratch-file confirmations keyed by `session_id`."
  @spec pending_scratch_confirmations(EditorState.t()) :: %{
          optional(String.t()) => pending_target()
        }
  def pending_scratch_confirmations(state),
    do: state.agent_connection.pending_project_move_confirms

  @doc "Shows any retained scratch confirmation for the active conversation when a modal slot is free."
  @spec resume_pending_confirm(EditorState.t(), keyword()) :: EditorState.t()
  def resume_pending_confirm(state, opts \\ [])

  def resume_pending_confirm(%EditorState{last_conversation: id} = state, opts)
      when is_binary(id) do
    case Map.fetch(pending_scratch_confirmations(state), id) do
      {:ok, pending} -> present_or_retain_confirm(state, pending, opts)
      :error -> state
    end
  end

  def resume_pending_confirm(state, _opts), do: state

  @doc "Retires an open scratch-move confirmation back into retained state when its chat is no longer presented."
  @spec retire_confirm_prompt(EditorState.t()) :: EditorState.t()
  def retire_confirm_prompt(
        %{
          shell_runtime: %{
            state: %{
              modal:
                {:prompt,
                 %{
                   prompt_ui: %{
                     handler: MoveToProjectConfirm,
                     context: %{pending: %{session_id: id} = pending}
                   }
                 }}
            }
          }
        } = state
      ) do
    if active_conversation?(state, id) do
      state
    else
      state
      |> ModalWorkflow.dismiss()
      |> EditorState.put_pending_project_move_confirm(id, pending)
    end
  end

  def retire_confirm_prompt(state), do: state

  @doc "Clears any pending move, retained confirmation, or open confirmation modal when `session_id`'s session stops."
  @spec session_stopped(EditorState.t(), String.t()) :: EditorState.t()
  def session_stopped(state, session_id) when is_binary(session_id) do
    {stop_in_flight, demonitor_ref, state} =
      EditorState.retire_in_flight_for_stop(state, session_id)

    maybe_demonitor_worker(demonitor_ref)

    {resolved_refs, state} = flush_resolved_scratch_watches(state, session_id)
    pending_watches = pending_watches_for_session(state, session_id)

    {early_entry, state} = EditorState.pop_early_exit_scratch_check(state, session_id)

    {retained_early, state} =
      EditorState.pop_retained_early_exit_scratch_checks(state, session_id)

    {resync_entry, state} = EditorState.pop_pending_folder_resync(state, session_id)
    {retained_timeouts, state} = EditorState.pop_retained_timeout_resyncs(state, session_id)
    {restart_entry, state} = EditorState.pop_restart_pending_project_move(state, session_id)
    {open_confirm, state} = dismiss_open_confirm_for_session(state, session_id)
    preparing_input = preparing_move_input(state, session_id)

    {{pending_move, retained_confirm}, state} =
      EditorState.clear_pending_project_move(state, session_id)

    retired_restart_entry = restart_to_resync_entry(restart_entry)
    stop_restart_entry = if retired_restart_entry == nil, do: restart_entry, else: nil
    active_resync = unretired_if_resolved(resync_entry, resolved_refs)
    active_retired_restart = unretired_if_resolved(retired_restart_entry, resolved_refs)

    remaining_watches =
      pending_watches
      |> reject_resync_watch(active_resync)
      |> reject_resync_watch(active_retired_restart)

    state
    |> retire_unresolved_early_failure(session_id, early_entry)
    |> retire_unresolved_resync_failure(session_id, resync_entry)
    |> prune_stopped_refs(resync_entry, restart_entry)
    |> publish_retained_stopped_checks(
      session_id,
      retained_early,
      retained_timeouts,
      resolved_refs
    )
    |> publish_early_exit_stop_notice(
      session_id,
      early_entry,
      active_resync || active_retired_restart,
      resolved_refs
    )
    |> publish_resync_stop_notice(session_id, early_entry, active_resync)
    |> publish_resync_stop_notice(session_id, early_entry, active_retired_restart)
    |> publish_stopped_notice(
      session_id,
      open_confirm || retained_confirm,
      pending_move || preparing_input,
      stop_restart_entry,
      stop_in_flight,
      remaining_watches
    )
    |> EditorState.clear_scratch_transferred(session_id)
  end

  @spec unretired_if_resolved(term(), MapSet.t(reference())) :: term()
  defp unretired_if_resolved(
         {:retired_executing, ref, _target_path, _move_files?} = entry,
         resolved_refs
       ) do
    if MapSet.member?(resolved_refs, ref), do: nil, else: entry
  end

  defp unretired_if_resolved(entry, _resolved_refs), do: entry

  @spec restart_to_resync_entry(term()) ::
          {:retired_executing, reference(), String.t(), boolean()} | nil
  defp restart_to_resync_entry({:retired_executing, ref, _source, target_path, move_files?}),
    do: {:retired_executing, ref, target_path, move_files?}

  defp restart_to_resync_entry(_other), do: nil

  @spec reject_resync_watch(
          [{reference(), reference() | nil, WorkingFolder.t(), String.t(), :pending}],
          term()
        ) :: [{reference(), reference() | nil, WorkingFolder.t(), String.t(), :pending}]
  defp reject_resync_watch(watches, {:retired_executing, retired_ref, _target, _mf?}) do
    Enum.reject(watches, fn {ref, _mon, _src, _target, _st} -> ref == retired_ref end)
  end

  defp reject_resync_watch(watches, _resync_entry), do: watches

  @spec publish_retained_stopped_checks(
          EditorState.t(),
          String.t(),
          [{reference(), String.t(), :unmoved | :unconfirmed}],
          [{reference(), String.t(), boolean()}],
          MapSet.t(reference())
        ) :: EditorState.t()
  defp publish_retained_stopped_checks(
         state,
         session_id,
         retained_early,
         retained_timeouts,
         resolved_refs
       ) do
    early_refs = MapSet.new(retained_early, &elem(&1, 0))

    extra_scratch_timeouts =
      Enum.flat_map(retained_timeouts, fn {r, target, mf?} ->
        if mf? and not MapSet.member?(early_refs, r), do: [{r, target, :unmoved}], else: []
      end)

    chat_only_timeouts =
      Enum.flat_map(retained_timeouts, fn {r, target, mf?} ->
        if not mf? and not MapSet.member?(early_refs, r), do: [target], else: []
      end)

    state =
      Enum.reduce(retained_timeouts, state, fn {r, _t, _mf?}, acc ->
        acc
        |> retire_unresolved_failure(session_id, r)
        |> EditorState.prune_attempt_seq_if_unused(r)
      end)

    state =
      Enum.reduce(retained_early ++ extra_scratch_timeouts, state, fn {r, _t, _k} = entry, acc ->
        acc
        |> retire_unresolved_failure(session_id, r)
        |> publish_early_exit_stop_notice(session_id, entry, nil, resolved_refs)
      end)

    Enum.reduce(chat_only_timeouts, state, fn target, acc ->
      publish_chat_only_timeout_stop_notice(acc, target)
    end)
  end

  @spec publish_early_exit_stop_notice(
          EditorState.t(),
          String.t(),
          {reference(), String.t(), :unmoved | :unconfirmed} | nil,
          term(),
          MapSet.t(reference())
        ) :: EditorState.t()
  defp publish_early_exit_stop_notice(state, _session_id, nil, _resync_entry, _resolved_refs),
    do: state

  defp publish_early_exit_stop_notice(
         state,
         _session_id,
         {early_ref, early_target, :unconfirmed},
         resync_entry,
         resolved_refs
       )
       when is_reference(early_ref) do
    if MapSet.member?(resolved_refs, early_ref) do
      state
    else
      publish_early_exit_unconfirmed_stop(state, early_ref, resync_entry, early_target)
    end
  end

  defp publish_early_exit_stop_notice(
         state,
         session_id,
         {early_ref, early_target, :unmoved},
         {:retired_executing, early_ref, _target_path, _mf?},
         _resolved_refs
       ) do
    message = early_exit_stop_message(state, session_id, early_target, :retired_executing)

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
    |> MingaEditor.schedule_render(16)
  end

  defp publish_early_exit_stop_notice(
         state,
         session_id,
         {_ref, early_target, :unmoved},
         _resync_entry,
         _resolved_refs
       ) do
    message = early_exit_stop_message(state, session_id, early_target, :default)

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
    |> MingaEditor.schedule_render(16)
  end

  @spec early_exit_stop_message(
          EditorState.t(),
          String.t(),
          String.t(),
          :retired_executing | :default
        ) :: String.t()
  defp early_exit_stop_message(state, session_id, early_target, :retired_executing) do
    display = Project.collapse_home(early_target)

    if EditorState.scratch_transferred?(state, session_id) do
      "Could not confirm whether chat moved to #{display} before the chat session ended; scratch files were not transferred."
    else
      "Could not confirm whether chat moved to #{display} before the chat session ended; scratch files were not moved and remain in Scratch."
    end
  end

  defp early_exit_stop_message(state, session_id, early_target, :default) do
    display = Project.collapse_home(early_target)

    if EditorState.scratch_transferred?(state, session_id) do
      "Move to #{display} did not transfer scratch files before the chat session ended."
    else
      "Scratch files for #{display} were not moved before the chat session ended and remain in Scratch."
    end
  end

  @spec publish_early_exit_unconfirmed_stop(
          EditorState.t(),
          reference(),
          term(),
          String.t()
        ) :: EditorState.t()
  defp publish_early_exit_unconfirmed_stop(
         state,
         early_ref,
         {:retired_executing, early_ref, _target_path, _mf?},
         early_target
       ) do
    display = Project.collapse_home(early_target)

    message =
      "Could not confirm whether chat or scratch files moved to #{display} before the chat session ended."

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
    |> MingaEditor.schedule_render(16)
  end

  defp publish_early_exit_unconfirmed_stop(state, _early_ref, _resync_entry, early_target) do
    display = Project.collapse_home(early_target)

    message =
      "Scratch file transfer for #{display} could not be confirmed before the chat session ended."

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
    |> MingaEditor.schedule_render(16)
  end

  @spec publish_resync_stop_notice(
          EditorState.t(),
          String.t(),
          {reference(), String.t(), :unmoved | :unconfirmed} | nil,
          term()
        ) :: EditorState.t()
  defp publish_resync_stop_notice(
         state,
         _session_id,
         {early_ref, _early_target, _kind},
         {:retired_executing, early_ref, _target_path, _move_files?}
       ) do
    state
  end

  defp publish_resync_stop_notice(
         state,
         session_id,
         _early_entry,
         {:retired_executing, retired_ref, target_path, true}
       ) do
    display = Project.collapse_home(target_path)

    message =
      "Could not confirm whether chat or scratch files moved to #{display} before the chat session ended."

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message, [],
      id: unresolved_failure_id(session_id, retired_ref)
    )
    |> MingaEditor.schedule_render(16)
  end

  defp publish_resync_stop_notice(
         state,
         session_id,
         _early_entry,
         {:retired_executing, retired_ref, target_path, false}
       ) do
    display = Project.collapse_home(target_path)

    message =
      "Could not confirm whether chat moved to #{display} before the chat session ended."

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message, [],
      id: unresolved_failure_id(session_id, retired_ref)
    )
    |> MingaEditor.schedule_render(16)
  end

  defp publish_resync_stop_notice(
         state,
         session_id,
         _early_entry,
         {:awaiting_folder, ref, canonical, {:ok, _created?, true}}
       ) do
    display = Project.collapse_home(canonical)

    message =
      "Moved scratch files to #{display}, but chat folder could not be confirmed before the chat session ended."

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message, [], id: unresolved_failure_id(session_id, ref))
    |> MingaEditor.schedule_render(16)
  end

  defp publish_resync_stop_notice(
         state,
         session_id,
         _early_entry,
         {:awaiting_folder, ref, canonical, {:ok, _created?, false}}
       ) do
    display = Project.collapse_home(canonical)

    message =
      "Could not confirm whether chat moved to #{display} before the chat session ended."

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message, [], id: unresolved_failure_id(session_id, ref))
    |> MingaEditor.schedule_render(16)
  end

  defp publish_resync_stop_notice(
         state,
         session_id,
         _early_entry,
         {:awaiting_folder, ref, canonical, {:committed_with_error, reason}}
       ) do
    display = Project.collapse_home(canonical)

    message =
      "Could not move scratch files for #{display} (chat folder could not be confirmed before the chat session ended): #{format_error(reason)}"

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message, [], id: unresolved_failure_id(session_id, ref))
    |> MingaEditor.schedule_render(16)
  end

  defp publish_resync_stop_notice(
         state,
         _session_id,
         _early_entry,
         {:timeout_pending, _ref, target_path, false}
       ),
       do: publish_chat_only_timeout_stop_notice(state, target_path)

  defp publish_resync_stop_notice(state, _session_id, _early_entry, _resync_entry), do: state

  @spec publish_chat_only_timeout_stop_notice(EditorState.t(), String.t()) :: EditorState.t()
  defp publish_chat_only_timeout_stop_notice(state, target_path) do
    display = Project.collapse_home(target_path)

    message =
      "Move to #{display} timed out and chat folder could not be confirmed before the chat session ended."

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
    |> MingaEditor.schedule_render(16)
  end

  @spec pending_watches_for_session(EditorState.t(), String.t()) :: [
          {reference(), reference() | nil, WorkingFolder.t(), String.t(), :pending}
        ]
  defp pending_watches_for_session(state, session_id) do
    seqs = state.agent_connection.project_move_attempt_seqs

    state.agent_connection.scratch_transfer_watches
    |> Enum.flat_map(fn
      {ref, {^session_id, mon, source, target_path, :pending}} ->
        [{ref, mon, source, target_path, :pending}]

      _other ->
        []
    end)
    |> Enum.sort_by(fn {ref, _mon, _src, _target, _st} -> Map.get(seqs, ref, 0) end)
  end

  @spec prune_stopped_refs(EditorState.t(), term(), term()) :: EditorState.t()
  defp prune_stopped_refs(state, resync_entry, restart_entry) do
    [resync_entry, restart_entry]
    |> Enum.reduce(state, fn
      {:retired_executing, ref, _t, _mf}, acc ->
        EditorState.prune_attempt_seq_if_unused(acc, ref)

      {:retired_executing, ref, _s, _t, _mf}, acc ->
        EditorState.prune_attempt_seq_if_unused(acc, ref)

      {:awaiting_folder, ref, _canon, _outcome}, acc ->
        EditorState.prune_attempt_seq_if_unused(acc, ref)

      {:timeout_pending, ref, _t, _mf}, acc ->
        EditorState.prune_attempt_seq_if_unused(acc, ref)

      {:interrupted_prepare, ref, _t}, acc ->
        EditorState.prune_attempt_seq_if_unused(acc, ref)

      _other, acc ->
        acc
    end)
  end

  @spec preparing_move_input(EditorState.t(), String.t()) :: String.t() | nil
  defp preparing_move_input(state, session_id) do
    case Map.get(state.agent_connection.preparing_project_moves, session_id) do
      {_ref, _pid, input, _origin} -> input
      nil -> nil
    end
  end

  @spec publish_stopped_notice(
          EditorState.t(),
          String.t(),
          pending_target() | nil,
          String.t() | nil,
          {:interrupted_prepare, reference(), String.t()} | nil,
          {:executing | :crash_reconciling, String.t(), boolean()} | nil,
          [{reference(), reference() | nil, WorkingFolder.t(), String.t(), :pending}]
        ) :: EditorState.t()
  defp publish_stopped_notice(
         state,
         _session_id,
         pending_confirm,
         _pending_move,
         _restart_entry,
         _stop_in_flight,
         _watches
       )
       when is_map(pending_confirm) do
    message = cannot_show_message(pending_confirm, :session_ended)

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
  end

  defp publish_stopped_notice(
         state,
         _session_id,
         nil,
         canonical_path,
         _restart_entry,
         _stop_in_flight,
         _watches
       )
       when is_binary(canonical_path) do
    display = Project.collapse_home(canonical_path)
    NoticeWorkflow.publish(state, "Could not move chat to #{display}: the chat session ended.")
  end

  defp publish_stopped_notice(
         state,
         _session_id,
         nil,
         nil,
         {:interrupted_prepare, _ref, target_path},
         _stop_in_flight,
         _watches
       ) do
    display = Project.collapse_home(target_path)
    NoticeWorkflow.publish(state, "Could not move chat to #{display}: the chat session ended.")
  end

  defp publish_stopped_notice(
         state,
         _session_id,
         nil,
         nil,
         nil,
         {_phase, target_path, true},
         _watches
       ) do
    display = Project.collapse_home(target_path)

    NoticeWorkflow.publish(
      state,
      "Could not confirm scratch file transfer for #{display}: the chat session ended."
    )
  end

  defp publish_stopped_notice(
         state,
         _session_id,
         nil,
         nil,
         nil,
         {_phase, target_path, false},
         _watches
       ) do
    display = Project.collapse_home(target_path)
    NoticeWorkflow.publish(state, "Could not move chat to #{display}: the chat session ended.")
  end

  defp publish_stopped_notice(
         state,
         session_id,
         nil,
         nil,
         nil,
         nil,
         [_ | _] = pending_watches
       ) do
    state =
      Enum.reduce(pending_watches, state, fn {watch_ref, _mon, watch_source, target_path,
                                              :pending},
                                             acc ->
        display = Project.collapse_home(target_path)

        message =
          if match?({:scratch, _}, watch_source) do
            "Could not confirm scratch file transfer for #{display}: the chat session ended."
          else
            "Could not confirm move to #{display}: the chat session ended."
          end

        acc
        |> NoticeWorkflow.publish(message)
        |> NoticeWorkflow.publish_failure(message, [],
          id: unresolved_failure_id(session_id, watch_ref)
        )
      end)

    MingaEditor.schedule_render(state, 16)
  end

  defp publish_stopped_notice(state, _session_id, nil, nil, nil, nil, _watches), do: state

  @doc "Reconciles a committed working folder change reported by `session_pid`."
  @spec working_folder_changed(EditorState.t(), pid(), String.t(), WorkingFolder.t()) ::
          EditorState.t()
  def working_folder_changed(state, session_pid, session_id, folder)
      when is_pid(session_pid) and is_binary(session_id) do
    if resolve_local_session(state, session_id) == session_pid and
         concrete_working_folder?(folder) do
      activate? = not Map.has_key?(pending_tool_moves(state), session_id)

      state
      |> EditorState.confirm_session_folder(session_id)
      |> EditorState.note_conversation_folder_event(session_id)
      |> record_working_folder_changed_seq(session_id, session_pid, folder)
      |> retire_confirmed_chat_only_watches_for_folder(session_id, folder)
      |> reconcile_committed_folder(session_id, folder, activate_if_active?: activate?)
      |> resolve_folder_with_retained_checks(session_id, folder)
      |> MingaEditor.schedule_render(16)
    else
      state
    end
  end

  @spec confirm_concrete_folder(EditorState.t(), String.t(), WorkingFolder.t() | nil) ::
          EditorState.t()
  defp confirm_concrete_folder(state, session_id, folder) do
    if concrete_working_folder?(folder),
      do: EditorState.confirm_session_folder(state, session_id),
      else: state
  end

  @spec concrete_working_folder?(WorkingFolder.t() | nil) :: boolean()
  defp concrete_working_folder?({kind, path})
       when kind in [:project, :folder, :scratch] and is_binary(path),
       do: true

  defp concrete_working_folder?(_other), do: false

  @spec record_working_folder_changed_seq(
          EditorState.t(),
          String.t(),
          pid(),
          WorkingFolder.t()
        ) :: EditorState.t()
  defp record_working_folder_changed_seq(state, session_id, session_pid, folder) do
    case Map.get(state.agent_connection.in_flight_project_moves, session_id) do
      {active_ref, ^session_pid, _mon, _src, active_target, _mf?, :executing} ->
        if committed_target_if_moved(folder, active_target) != nil do
          EditorState.record_confirmed_folder_seq_for_ref(state, session_id, active_ref)
        else
          EditorState.record_next_confirmed_folder_seq(state, session_id)
        end

      _other ->
        EditorState.record_next_confirmed_folder_seq(state, session_id)
    end
  end

  @doc "Asynchronously resyncs a chat's working folder when a prior restart reconciliation could not observe it."
  @spec resync_pending_folder(EditorState.t(), String.t(), keyword()) :: EditorState.t()
  def resync_pending_folder(state, session_id, opts \\ [])
      when is_binary(session_id) and is_list(opts) do
    if EditorState.has_pending_folder_resync?(state, session_id) and
         not EditorState.has_restart_reconcile_in_flight?(state, session_id) do
      case resolve_local_session(state, session_id) do
        live_session when is_pid(live_session) ->
          task_supervisor = Keyword.get(opts, :task_supervisor, Minga.Eval.TaskSupervisor)
          max_retries = Keyword.get(opts, :max_reconcile_retries, 1)

          state
          |> EditorState.put_restart_reconcile_retries(session_id, max_retries)
          |> start_restart_reconcile(session_id, live_session, task_supervisor)

        nil ->
          state
      end
    else
      state
    end
  end

  @doc "Updates the live session pid, reconciles committed folder and turn status, and resumes or reports affected moves after a restart."
  @spec session_restarted(EditorState.t(), String.t(), pid(), pid(), keyword()) ::
          EditorState.t()
  def session_restarted(state, session_id, old_pid, new_pid, opts \\ [])
      when is_binary(session_id) and is_pid(old_pid) and is_pid(new_pid) and is_list(opts) do
    {demonitor_ref, state} =
      EditorState.reconcile_project_move_session(state, session_id, old_pid, new_pid)

    maybe_demonitor_worker(demonitor_ref)
    state = reconcile_open_confirm_session(state, session_id, old_pid, new_pid)

    if EditorState.has_restart_pending_project_move?(state, session_id) or
         EditorState.has_early_exit_scratch_check?(state, session_id) or
         EditorState.has_pending_folder_resync?(state, session_id) or
         EditorState.has_pending_scratch_transfer_watch?(state, session_id) or
         Map.has_key?(pending_tool_moves(state), session_id) do
      task_supervisor = Keyword.get(opts, :task_supervisor, Minga.Eval.TaskSupervisor)
      max_retries = Keyword.get(opts, :max_reconcile_retries, 2)

      state
      |> EditorState.put_restart_reconcile_retries(session_id, max_retries)
      |> start_restart_reconcile(session_id, new_pid, task_supervisor)
    else
      state
    end
  end

  @doc "Handles unexpected termination of a monitored move-execution, crash-reconcile, or scratch-transfer worker task."
  @spec worker_down(EditorState.t(), reference(), pid(), term()) ::
          {:handled, EditorState.t()} | :unrelated
  def worker_down(state, monitor_ref, _pid, reason) when is_reference(monitor_ref) do
    case EditorState.pop_in_flight_project_move_by_monitor(state, monitor_ref) do
      {:ok, {session_id, ref, worker_session, source, target_path, move_files?, :executing},
       state} ->
        {:handled,
         handle_worker_down(
           state,
           session_id,
           ref,
           worker_session,
           {source, target_path, move_files?},
           reason
         )}

      {:ok,
       {session_id, ref, worker_session, source, target_path, _mf?,
        {:crash_reconciling, orig_reason}}, state} ->
        {:handled,
         handle_reconcile_down(
           state,
           session_id,
           ref,
           worker_session,
           source,
           target_path,
           orig_reason
         )}

      :error ->
        handle_watched_scratch_down_lookup(state, monitor_ref, reason)
    end
  end

  @spec handle_watched_scratch_down_lookup(EditorState.t(), reference(), term()) ::
          {:handled, EditorState.t()} | :unrelated
  defp handle_watched_scratch_down_lookup(state, monitor_ref, reason) do
    case EditorState.fetch_scratch_transfer_watch_by_monitor(state, monitor_ref) do
      {:ok, {ref, session_id, _source, target_path}} ->
        {:handled,
         handle_watched_scratch_result(
           state,
           session_id,
           ref,
           target_path,
           {:error, {:worker_crashed, reason}}
         )}

      :error ->
        :unrelated
    end
  end

  @doc "Applies the outcome of a supervised task back on the `MingaEditor` process."
  @spec receive_event(EditorState.t(), event()) :: EditorState.t()
  def receive_event(
        state,
        {:prepared, session_id, worker_session, input, origin, ref, attempt_epoch, result}
      ) do
    live_matches? = resolve_local_session(state, session_id) == worker_session
    current? = EditorState.current_project_move?(state, session_id, ref)

    if live_matches? and current? and result == {:error, :session_unavailable} do
      state
    else
      state = EditorState.clear_preparing_project_move(state, session_id, ref, worker_session)

      if live_matches? and current? do
        apply_prepared_event(state, session_id, input, origin, ref, attempt_epoch, result)
      else
        state
      end
    end
  end

  def receive_event(
        state,
        {:moved, session_id, target_path, origin, ref, worker_session, attempt_epoch, result}
      ) do
    in_flight_entry = Map.get(state.agent_connection.in_flight_project_moves, session_id)

    was_in_flight? =
      EditorState.in_flight_project_move_matches?(state, session_id, ref, worker_session)

    {monitor_ref, state} =
      EditorState.clear_in_flight_project_move(state, session_id, ref, worker_session)

    maybe_demonitor_worker(monitor_ref)
    live_session = resolve_local_session(state, session_id)

    cond do
      live_session != worker_session ->
        maybe_handle_watched_scratch_moved(state, session_id, ref, target_path, result)

      match?({:error, {:session_exited, _}}, result) and
          match?({^ref, ^worker_session, _, _, _, _, _}, in_flight_entry) ->
        {^ref, ^worker_session, _mon, source, _target, move_files?, _phase} = in_flight_entry

        EditorState.retain_exited_in_flight_move(
          state,
          session_id,
          ref,
          source,
          target_path,
          move_files?
        )

      result == {:error, :session_timeout} and
          (EditorState.current_project_move?(state, session_id, ref) or was_in_flight?) ->
        move_files? = in_flight_move_files?(in_flight_entry, ref, worker_session)
        handle_execute_timeout(state, session_id, target_path, ref, move_files?, live_session)

      EditorState.current_project_move?(state, session_id, ref) ->
        apply_current_moved_result(
          state,
          session_id,
          target_path,
          origin,
          ref,
          attempt_epoch,
          result
        )

      was_in_flight? ->
        apply_superseded_in_flight_result(state, session_id, live_session, ref, result)

      true ->
        state
    end
  end

  def receive_event(
        state,
        {:worker_crash_reconciled, session_id, ref, worker_session, source, target_path, reason,
         committed}
      ) do
    was_in_flight? =
      EditorState.in_flight_project_move_matches?(state, session_id, ref, worker_session)

    {monitor_ref, state} =
      EditorState.clear_in_flight_project_move(state, session_id, ref, worker_session)

    maybe_demonitor_worker(monitor_ref)
    live_session = resolve_local_session(state, session_id)

    if live_session == worker_session and
         (was_in_flight? or EditorState.current_project_move?(state, session_id, ref)) do
      apply_worker_crash_reconciled(
        state,
        session_id,
        ref,
        live_session,
        source,
        target_path,
        reason,
        committed
      )
    else
      state
    end
  end

  def receive_event(
        state,
        {:session_restarted_reconciled, session_id, restarted_pid, committed, live_status,
         captured_status_gen, captured_folder_gen, reconcile_token}
      ) do
    if resolve_local_session(state, session_id) == restarted_pid do
      case EditorState.consume_restart_reconcile(state, session_id, reconcile_token) do
        {:ok, reconcile_seq, next_state} ->
          apply_session_restarted_reconciled(
            next_state,
            session_id,
            restarted_pid,
            committed,
            live_status,
            captured_status_gen,
            captured_folder_gen,
            reconcile_seq
          )

        :error ->
          state
      end
    else
      state
    end
  end

  def receive_event(state, {:project_created, attempt, {:ok, canonical, created?}}) do
    case resolve_create_target(state, attempt) do
      :matching_modal ->
        state
        |> ModalWorkflow.close()
        |> finish_created_project(canonical, created?)

      :prompt_active ->
        finish_created_project(state, canonical, created?)

      :stale ->
        state
        |> register_known_project(canonical)
        |> NoticeWorkflow.publish(stale_created_notice(canonical, created?))
        |> MingaEditor.schedule_render(16)
    end
  end

  def receive_event(state, {:project_created, attempt, {:error, reason}}) do
    message = format_error(reason)

    case resolve_create_target(state, attempt) do
      :matching_modal ->
        payload = new_project_modal(state)

        state
        |> ModalWorkflow.transition({:new_project, NewProjectPayload.fail(payload, message)})
        |> MingaEditor.schedule_render(16)

      :prompt_active ->
        state
        |> NoticeWorkflow.publish_failure("Project creation failed: #{message}")
        |> MingaEditor.schedule_render(16)

      :stale ->
        report_stale_create_error(state, message)
    end
  end

  @spec create_attempt(EditorState.t()) :: create_attempt()
  defp create_attempt(state) do
    case new_project_modal(state) do
      %NewProjectPayload{attempt: ref} when is_reference(ref) -> {:modal, ref}
      _other -> :prompt
    end
  end

  @spec resolve_create_target(EditorState.t(), create_attempt()) ::
          :matching_modal | :prompt_active | :stale
  defp resolve_create_target(state, {:modal, ref}) when is_reference(ref) do
    case new_project_modal(state) do
      %NewProjectPayload{attempt: ^ref, submitting?: true} -> :matching_modal
      _other -> :stale
    end
  end

  defp resolve_create_target(state, :prompt) do
    case new_project_modal(state) do
      nil -> :prompt_active
      %NewProjectPayload{} -> :stale
    end
  end

  @spec finish_created_project(EditorState.t(), String.t(), boolean()) :: EditorState.t()
  defp finish_created_project(state, canonical, created?) do
    case activate_created_project(state, canonical) do
      {:ok, updated} ->
        updated
        |> NoticeWorkflow.publish(created_notice(canonical, created?))
        |> MingaEditor.schedule_render(16)

      {:error, reason} ->
        state
        |> NoticeWorkflow.publish_failure(activation_failure_message(canonical, created?, reason))
        |> MingaEditor.schedule_render(16)
    end
  end

  @spec report_stale_create_error(EditorState.t(), String.t()) :: EditorState.t()
  defp report_stale_create_error(state, message) do
    case new_project_modal(state) do
      %NewProjectPayload{} ->
        state

      nil ->
        state
        |> NoticeWorkflow.publish(message)
        |> MingaEditor.schedule_render(16)
    end
  end

  @spec created_notice(String.t(), boolean()) :: String.t()
  defp created_notice(canonical, true), do: "Created project: #{Project.collapse_home(canonical)}"

  defp created_notice(canonical, false),
    do: "Activated project: #{Project.collapse_home(canonical)}"

  @spec stale_created_notice(String.t(), boolean()) :: String.t()
  defp stale_created_notice(canonical, true),
    do: "Created project: #{Project.collapse_home(canonical)}"

  defp stale_created_notice(canonical, false),
    do: "Registered project: #{Project.collapse_home(canonical)}"

  @spec activation_failure_message(String.t(), boolean(), term()) :: String.t()
  defp activation_failure_message(canonical, true, reason) do
    "Project activation failed: created #{Project.collapse_home(canonical)}, but could not activate it (#{inspect(reason)})"
  end

  defp activation_failure_message(canonical, false, reason) do
    "Project activation failed: #{Project.collapse_home(canonical)} (#{inspect(reason)})"
  end

  @spec new_project_modal(EditorState.t()) :: NewProjectPayload.t() | nil
  defp new_project_modal(%{
         shell_runtime: %Runtime{state: %{modal: {:new_project, %NewProjectPayload{} = payload}}}
       }),
       do: payload

  defp new_project_modal(_state), do: nil

  @doc """
  Creates a new project directory if missing (`mkdir_p` + `git init`), registers it in known projects, and activates it in the editor.

  For callers running on the Editor process, prefer `start_create_project/2`.
  """
  @spec create_project(EditorState.t(), String.t()) ::
          {:ok, String.t(), boolean(), EditorState.t()} | {:error, move_error()}
  def create_project(state, input) when is_binary(input) do
    with {:ok, canonical, created?} <- create_project_io(input) do
      updated = register_and_activate_project(state, canonical)
      {:ok, canonical, created?, updated}
    end
  end

  @doc "Validates `input` and creates the target directory (`mkdir_p` + `git init`) when missing."
  @spec create_project_io(String.t()) :: create_result()
  def create_project_io(input) when is_binary(input) do
    with {:ok, target} <- WorkingFolder.validate_move_target(input) do
      ensure_project_dir(target)
    end
  end

  @doc "Worker-safe preparation: reads the session's folder, validates the target, and checks scratch entries and collisions."
  @spec prepare_move(String.t(), pid(), String.t(), origin()) :: prepare_result()
  def prepare_move(session_id, session, input, origin) do
    with {:ok, source} <- fetch_movable_folder(session),
         {:ok, target} <- WorkingFolder.validate_move_target(input) do
      classify_prepared_move(session_id, session, source, target, origin)
    end
  end

  @doc """
  Worker-safe move execution.

  Always calls `Session.change_working_folder/2` BEFORE moving or deleting scratch files so a session refusal or failure leaves scratch files completely intact.
  """
  @spec execute_move_io(pid(), WorkingFolder.t(), WorkingFolder.move_target(), boolean()) ::
          execute_result()
  def execute_move_io(session, source, target, move_files?) do
    with :ok <- preflight_scratch_collision(source, target, move_files?),
         {:ok, canonical, created?} <- ensure_project_dir(target),
         new_folder <- WorkingFolder.at(canonical),
         :ok <- ensure_movable_destination(new_folder),
         :ok <- call_change_working_folder(session, new_folder),
         :ok <- finalize_scratch_after_move(source, canonical, move_files?) do
      {:ok, canonical, created?, move_files?}
    end
  end

  @doc """
  Creates the target directory with `git init` when `target` is `{:create, path}`, or returns `{:ok, path, false}` when it already exists.
  """
  @spec ensure_project_dir(WorkingFolder.move_target()) :: create_result()
  def ensure_project_dir({:existing, canonical}), do: {:ok, canonical, false}

  def ensure_project_dir({:create, path}) do
    with :ok <- mkdir_p(path),
         :ok <- git_init(path) do
      canonical =
        case Root.canonical_path(path) do
          {:ok, resolved} -> resolved
          {:error, _reason} -> path
        end

      {:ok, canonical, true}
    end
  end

  @doc "Checks whether any top-level entry in `scratch_dir` already exists in `target_dir` using `File.lstat/1` so dangling symlinks count as collisions."
  @spec check_scratch_collisions(String.t(), String.t()) ::
          :ok | {:error, {:collision, String.t()} | {:file_move_failed, String.t(), term()}}
  def check_scratch_collisions(scratch_dir, target_dir) do
    case File.ls(scratch_dir) do
      {:ok, entries} -> find_collision(Enum.sort(entries), target_dir)
      {:error, reason} -> {:error, {:file_move_failed, scratch_dir, reason}}
    end
  end

  @spec find_collision([String.t()], String.t()) ::
          :ok | {:error, {:collision, String.t()} | {:file_move_failed, String.t(), term()}}
  defp find_collision(entries, target_dir) do
    Enum.reduce_while(entries, :ok, fn name, :ok ->
      candidate = Path.join(target_dir, name)

      case File.lstat(candidate) do
        {:ok, _stat} -> {:halt, {:error, {:collision, candidate}}}
        {:error, :enoent} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:file_move_failed, candidate, reason}}}
      end
    end)
  end

  @doc """
  Moves all top-level entries from `scratch_dir` into `target_dir`, refusing without overwriting on any filename collision (including dangling symlinks).

  Removes `scratch_dir` once empty.
  """
  @spec move_scratch_files(String.t(), String.t()) :: :ok | {:error, move_error()}
  def move_scratch_files(scratch_dir, target_dir) do
    with {:ok, entries} <- File.ls(scratch_dir),
         :ok <- check_scratch_collisions(scratch_dir, target_dir),
         :ok <- move_entries(entries, scratch_dir, target_dir) do
      _ = WorkingFolder.cleanup_if_empty({:scratch, scratch_dir})
      :ok
    else
      {:error, {:collision, _} = collision} -> {:error, collision}
      {:error, {:file_move_failed, _, _} = failure} -> {:error, failure}
      {:error, reason} -> {:error, {:file_move_failed, scratch_dir, reason}}
    end
  end

  @doc "Returns true when `session_id` has unreviewed edits in any open buffer, retained tab snapshot, or task review."
  @spec unreviewed_edits?(EditorState.t(), String.t()) :: boolean()
  def unreviewed_edits?(state, session_id) when is_binary(session_id) do
    tab_bar = Runtime.traditional_tab_bar(state.shell_runtime)

    TaskReviewWorkflow.pending_for_task?(state.workspace, session_id) or
      TaskReviewWorkflow.pending_for_task_in_tabs?(tab_bar, session_id) or
      buffers_have_pending_task?(state, tab_bar, session_id)
  end

  @doc "Formats any move or project-creation error as a single user-facing sentence."
  @spec format_error(move_error()) :: String.t()
  def format_error(:session_busy), do: @busy_message
  def format_error(:no_session), do: "Open a local agent chat to move it to a project."
  def format_error(:session_unavailable), do: "Open a local agent chat to move it to a project."

  def format_error(:session_timeout),
    do: "Could not move chat to project: the chat session timed out."

  def format_error({:session_exited, _reason}),
    do: "Open a local agent chat to move it to a project."

  def format_error({:unreviewed_edits, label}), do: unreviewed_message(label)

  def format_error({:collision, path}),
    do: "Cannot move scratch files: #{Project.collapse_home(path)} already exists."

  def format_error({:mkdir_failed, path, reason}),
    do: "Could not create #{Project.collapse_home(path)}: #{inspect(reason)}"

  def format_error({:git_init_failed, path, output}),
    do: "Created #{Project.collapse_home(path)}, but git init failed: #{String.trim(output)}"

  def format_error({:file_move_failed, path, reason}),
    do: "Could not move files from #{Project.collapse_home(path)}: #{inspect(reason)}"

  def format_error({:worker_crashed, reason}),
    do: "Could not move chat to project: move worker failed (#{inspect(reason)})."

  def format_error(other), do: MoveTool.format_error(other)

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec apply_current_moved_result(
          EditorState.t(),
          String.t(),
          String.t(),
          origin(),
          reference(),
          non_neg_integer(),
          safe_execute_result()
        ) :: EditorState.t()
  defp apply_current_moved_result(
         state,
         session_id,
         target_path,
         origin,
         ref,
         attempt_epoch,
         result
       ) do
    case result do
      {:ok, canonical, created?, move_files?} ->
        {displaced_resync, state} = EditorState.pop_pending_folder_resync(state, session_id)

        state
        |> EditorState.confirm_session_folder(session_id)
        |> maybe_mark_scratch_transferred(session_id, move_files?)
        |> EditorState.record_confirmed_folder_seq_for_ref(session_id, ref)
        |> EditorState.finish_project_move(session_id, ref)
        |> retire_unresolved_failure(session_id, ref)
        |> maybe_clear_stale_early_exit_scratch_check(
          session_id,
          ref,
          canonical,
          move_files? or EditorState.scratch_transferred?(state, session_id)
        )
        |> EditorState.note_conversation_folder_event(session_id)
        |> Conversations.update(session_id, &Conversation.in_project(&1, canonical))
        |> register_and_maybe_activate_project(session_id, canonical)
        |> settle_retained_on_move_success(session_id, {:project, canonical}, displaced_resync)
        |> NoticeWorkflow.publish(success_message(canonical, created?, move_files?))
        |> resolve_displaced_resync(session_id, displaced_resync)
        |> MingaEditor.schedule_render(16)

      {:committed_with_error, canonical, reason} ->
        {displaced_resync, state} = EditorState.pop_pending_folder_resync(state, session_id)

        state
        |> EditorState.confirm_session_folder(session_id)
        |> EditorState.record_confirmed_folder_seq_for_ref(session_id, ref)
        |> EditorState.finish_project_move(session_id, ref)
        |> retire_unresolved_failure(session_id, ref)
        |> EditorState.note_conversation_folder_event(session_id)
        |> reconcile_committed_folder(session_id, WorkingFolder.at(canonical),
          activate_if_active?: true
        )
        |> settle_deferred_checks_on_folder(session_id, {:project, canonical})
        |> NoticeWorkflow.publish(format_post_commit_error(canonical, reason))
        |> resolve_displaced_resync(session_id, displaced_resync)
        |> MingaEditor.schedule_render(16)

      {:error_with_folder, committed, reason} ->
        state
        |> confirm_concrete_folder(session_id, committed)
        |> EditorState.record_confirmed_folder_seq_for_ref(session_id, ref)
        |> EditorState.finish_project_move(session_id, ref)
        |> EditorState.note_conversation_folder_event(session_id)
        |> reconcile_committed_folder(session_id, committed, activate_if_active?: true)
        |> settle_deferred_checks_on_folder(session_id, committed)
        |> NoticeWorkflow.publish(format_error(reason))
        |> MingaEditor.schedule_render(16)

      {:error, :session_busy} ->
        handle_busy_move(state, session_id, target_path, origin, ref, attempt_epoch)

      {:error, reason} ->
        state
        |> EditorState.finish_project_move(session_id, ref)
        |> sync_active_workspace_to_conversation(session_id)
        |> settle_deferred_checks_after_error(session_id, target_path)
        |> NoticeWorkflow.publish(format_error(reason))
        |> MingaEditor.schedule_render(16)
    end
  end

  @spec in_flight_move_files?(term(), reference(), pid()) :: boolean()
  defp in_flight_move_files?(
         {ref, worker_session, _mon, _src, _target, move_files?, _phase},
         ref,
         worker_session
       )
       when is_boolean(move_files?),
       do: move_files?

  defp in_flight_move_files?(_other, _ref, _worker_session), do: false

  @spec handle_execute_timeout(
          EditorState.t(),
          String.t(),
          String.t(),
          reference(),
          boolean(),
          pid()
        ) :: EditorState.t()
  defp handle_execute_timeout(state, session_id, target_path, ref, true, live_session) do
    current? = EditorState.current_project_move?(state, session_id, ref)
    state = EditorState.finish_project_move(state, session_id, ref)
    recorded = conversation_project_root(state, session_id)

    already_committed? =
      not EditorState.folder_unconfirmed?(state, session_id) and is_binary(recorded) and
        same_canonical_target?(recorded, target_path)

    if already_committed? do
      {displaced_resync, state} = EditorState.pop_pending_folder_resync(state, session_id)

      state =
        state
        |> maybe_clear_stale_early_exit_scratch_check(session_id, ref, recorded, true)
        |> resolve_displaced_resync(session_id, displaced_resync)
        |> settle_deferred_checks_on_folder(session_id, {:project, recorded})

      state =
        if current?,
          do: sync_active_workspace_to_conversation(state, session_id),
          else: run_pending_for_session(state, session_id, live_session)

      state
      |> publish_same_target_timeout_unmoved_notice(session_id, target_path, recorded)
      |> MingaEditor.schedule_render(16)
    else
      state =
        state
        |> spill_early_exit_scratch_check(session_id, ref, target_path, :unmoved)
        |> spill_or_clear_displaced_resync(session_id)
        |> EditorState.put_pending_folder_resync(
          session_id,
          {:timeout_pending, ref, target_path, true}
        )

      state =
        if current?,
          do: sync_active_workspace_to_conversation(state, session_id),
          else: run_pending_for_session(state, session_id, live_session)

      message = timeout_waiting_message(state, session_id, target_path)

      state
      |> NoticeWorkflow.publish(message)
      |> NoticeWorkflow.publish_failure(message, [], id: unresolved_failure_id(session_id, ref))
      |> resync_pending_folder(session_id, max_reconcile_retries: 1)
      |> MingaEditor.schedule_render(16)
    end
  end

  defp handle_execute_timeout(state, session_id, target_path, ref, false, live_session) do
    current? = EditorState.current_project_move?(state, session_id, ref)
    recorded = conversation_project_root(state, session_id)

    confirmed_for_attempt? =
      not EditorState.folder_unconfirmed?(state, session_id) and
        EditorState.confirmed_folder_for_attempt?(state, session_id, ref) and
        is_binary(recorded) and same_canonical_target?(recorded, target_path)

    state = EditorState.finish_project_move(state, session_id, ref)

    if confirmed_for_attempt? do
      handle_confirmed_chat_only_timeout(state, session_id, ref, recorded, current?, live_session)
    else
      handle_unconfirmed_chat_only_timeout(
        state,
        session_id,
        ref,
        target_path,
        current?,
        live_session
      )
    end
  end

  @spec handle_confirmed_chat_only_timeout(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          boolean(),
          pid() | nil
        ) :: EditorState.t()
  defp handle_confirmed_chat_only_timeout(
         state,
         session_id,
         ref,
         recorded,
         current?,
         live_session
       ) do
    {displaced_resync, state} = EditorState.pop_pending_folder_resync(state, session_id)

    state =
      state
      |> retire_unresolved_failure(session_id, ref)
      |> maybe_clear_stale_early_exit_scratch_check(
        session_id,
        ref,
        recorded,
        EditorState.scratch_transferred?(state, session_id)
      )
      |> settle_retained_on_move_success(session_id, {:project, recorded}, displaced_resync)

    state =
      if current? do
        state
        |> sync_active_workspace_to_conversation(session_id)
        |> NoticeWorkflow.publish(success_message(recorded, false, false))
      else
        run_pending_for_session(state, session_id, live_session)
      end

    state
    |> resolve_displaced_resync(session_id, displaced_resync)
    |> MingaEditor.schedule_render(16)
  end

  @spec handle_unconfirmed_chat_only_timeout(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          boolean(),
          pid() | nil
        ) :: EditorState.t()
  defp handle_unconfirmed_chat_only_timeout(
         state,
         session_id,
         ref,
         target_path,
         true,
         _live_session
       ) do
    state =
      state
      |> spill_or_clear_displaced_resync(session_id)
      |> EditorState.put_pending_folder_resync(
        session_id,
        {:timeout_pending, ref, target_path, false}
      )
      |> sync_active_workspace_to_conversation(session_id)

    message = chat_only_timeout_waiting_message(target_path)

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message, [], id: unresolved_failure_id(session_id, ref))
    |> resync_pending_folder(session_id, max_reconcile_retries: 1)
    |> MingaEditor.schedule_render(16)
  end

  defp handle_unconfirmed_chat_only_timeout(
         state,
         session_id,
         _ref,
         target_path,
         false,
         live_session
       ) do
    state
    |> run_pending_for_session(session_id, live_session)
    |> settle_deferred_checks_after_error(session_id, target_path)
    |> MingaEditor.schedule_render(16)
  end

  @spec spill_early_exit_scratch_check(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          :unmoved | :unconfirmed
        ) :: EditorState.t()
  defp spill_early_exit_scratch_check(state, session_id, ref, target_path, kind) do
    {displaced_early, state} =
      EditorState.put_early_exit_scratch_check(state, session_id, ref, target_path, kind)

    case displaced_early do
      {older_ref, _t, _k} when older_ref != ref ->
        EditorState.retain_early_exit_scratch_check(state, session_id, displaced_early)

      _other ->
        state
    end
  end

  @spec spill_or_clear_displaced_resync(EditorState.t(), String.t()) :: EditorState.t()
  defp spill_or_clear_displaced_resync(state, session_id) do
    case EditorState.pop_pending_folder_resync(state, session_id) do
      {{:timeout_pending, older_ref, older_target, older_mf?}, next_state} ->
        EditorState.retain_timeout_resync(
          next_state,
          session_id,
          {older_ref, older_target, older_mf?}
        )

      {{:retired_executing, older_ref, older_target, true}, next_state} ->
        display = Project.collapse_home(older_target)

        message =
          "Could not confirm whether chat or scratch files moved to #{display} before a newer move superseded it."

        next_state
        |> retire_unresolved_failure(session_id, older_ref)
        |> EditorState.prune_attempt_seq_if_unused(older_ref)
        |> NoticeWorkflow.publish(message)
        |> NoticeWorkflow.publish_failure(message)

      {{:retired_executing, older_ref, older_target, false}, next_state} ->
        display = Project.collapse_home(older_target)

        next_state
        |> retire_unresolved_failure(session_id, older_ref)
        |> EditorState.prune_attempt_seq_if_unused(older_ref)
        |> NoticeWorkflow.publish(
          "Earlier move to #{display} was superseded before its chat folder was confirmed."
        )

      {{:awaiting_folder, older_ref, canonical, outcome}, next_state} ->
        next_state
        |> retire_unresolved_failure(session_id, older_ref)
        |> EditorState.prune_attempt_seq_if_unused(older_ref)
        |> publish_unconfirmed_awaiting_outcome(canonical, outcome)

      {displaced, next_state} ->
        retire_unresolved_resync_failure(next_state, session_id, displaced)
    end
  end

  @spec chat_only_timeout_waiting_message(String.t()) :: String.t()
  defp chat_only_timeout_waiting_message(target_path),
    do:
      "Move to #{Project.collapse_home(target_path)} timed out while confirming the chat folder."

  @spec chat_only_timeout_exhausted_message(String.t()) :: String.t()
  defp chat_only_timeout_exhausted_message(target_path) do
    "Move to #{Project.collapse_home(target_path)} timed out and chat folder could not be confirmed. Reopen this chat to check its folder."
  end

  @spec chat_only_timeout_rollback_message(String.t(), WorkingFolder.t() | nil) :: String.t()
  defp chat_only_timeout_rollback_message(target_path, folder) do
    display = Project.collapse_home(target_path)

    if concrete_working_folder?(folder),
      do: "Move to #{display} timed out; chat remains in #{folder_location_display(folder)}.",
      else: "Move to #{display} timed out."
  end

  @spec timeout_waiting_message(EditorState.t(), String.t(), String.t()) :: String.t()
  defp timeout_waiting_message(state, session_id, target_path) do
    display = Project.collapse_home(target_path)

    if EditorState.scratch_transferred?(state, session_id) do
      "Move to #{display} timed out before transferring scratch files while confirming the chat folder."
    else
      "Move to #{display} timed out; scratch files were not moved and remain in Scratch while confirming the chat folder."
    end
  end

  @spec timeout_exhausted_message(EditorState.t(), String.t(), String.t()) :: String.t()
  defp timeout_exhausted_message(state, session_id, target_path) do
    display = Project.collapse_home(target_path)

    if EditorState.scratch_transferred?(state, session_id) do
      "Move to #{display} timed out before transferring scratch files and chat folder could not be confirmed. Reopen this chat to check its folder."
    else
      "Move to #{display} timed out; scratch files remain in Scratch and chat folder could not be confirmed. Reopen this chat to check its folder."
    end
  end

  @spec timeout_rollback_message(EditorState.t(), String.t(), String.t(), WorkingFolder.t() | nil) ::
          String.t()
  defp timeout_rollback_message(state, session_id, target_path, folder) do
    display = Project.collapse_home(target_path)

    if EditorState.scratch_transferred?(state, session_id) do
      if concrete_working_folder?(folder) do
        "Move to #{display} timed out before transferring scratch files; chat remains in #{folder_location_display(folder)}."
      else
        "Move to #{display} timed out before transferring scratch files."
      end
    else
      timeout_unmoved_folder_message(display, folder)
    end
  end

  @spec timeout_unmoved_folder_message(String.t(), WorkingFolder.t() | nil) :: String.t()
  defp timeout_unmoved_folder_message(display, {kind, path})
       when kind in [:project, :folder] and is_binary(path),
       do:
         "Move to #{display} timed out; chat remains in #{Project.collapse_home(path)} and scratch files remain in Scratch."

  defp timeout_unmoved_folder_message(display, _folder),
    do:
      "Move to #{display} timed out; chat stayed in Scratch and scratch files remain in Scratch."

  @spec same_canonical_target?(String.t(), String.t()) :: boolean()
  defp same_canonical_target?(left, right),
    do: canonicalize_path(left) == canonicalize_path(right)

  @spec maybe_handle_watched_scratch_moved(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          safe_execute_result()
        ) :: EditorState.t()
  defp maybe_handle_watched_scratch_moved(state, session_id, ref, target_path, result) do
    case EditorState.fetch_scratch_transfer_watch(state, ref) do
      {:ok, {^session_id, monitor_ref, _source, _t, :pending}} ->
        maybe_demonitor_worker(monitor_ref)
        handle_watched_scratch_result(state, session_id, ref, target_path, result)

      _other ->
        state
    end
  end

  @spec handle_watched_scratch_result(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          safe_execute_result()
        ) :: EditorState.t()
  defp handle_watched_scratch_result(state, session_id, ref, target_path, result) do
    if EditorState.restart_pending_for_request?(state, session_id, ref) do
      entry_source =
        case EditorState.fetch_scratch_transfer_watch(state, ref) do
          {:ok, entry} -> watch_entry_source(entry)
          :error -> nil
        end

      normalized = normalize_watched_result(result, entry_source, target_path)

      {published?, state} =
        maybe_publish_watched_failure_early(state, session_id, ref, target_path, normalized)

      EditorState.resolve_scratch_transfer_watch(state, ref, normalized, published?)
    else
      stale_folder? = EditorState.watched_move_stale?(state, session_id, ref)
      {entry, state} = EditorState.pop_scratch_transfer_watch(state, ref)
      entry_source = watch_entry_source(entry)
      normalized = normalize_watched_result(result, entry_source, target_path)

      state
      |> retire_unresolved_failure(session_id, ref)
      |> apply_watched_scratch_outcome(
        session_id,
        ref,
        target_path,
        entry_source,
        stale_folder?,
        normalized
      )
      |> EditorState.prune_attempt_seq_if_unused(ref)
      |> EditorState.prune_stopped_scratch_transferred(session_id)
    end
  end

  @spec normalize_watched_result(safe_execute_result(), WorkingFolder.t() | nil, String.t()) ::
          watched_result()
  defp normalize_watched_result({:error, :session_timeout}, {:scratch, _dir}, target_path),
    do: {:timeout_unmoved, target_path}

  defp normalize_watched_result(result, _entry_source, _target_path), do: result

  @spec apply_watched_scratch_outcome(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          WorkingFolder.t() | nil,
          boolean(),
          watched_result()
        ) :: EditorState.t()
  defp apply_watched_scratch_outcome(
         state,
         session_id,
         ref,
         _target_path,
         _entry_source,
         stale_folder?,
         {:timeout_unmoved, timeout_target}
       ) do
    apply_watched_timeout_unmoved(state, session_id, ref, timeout_target, stale_folder?)
  end

  defp apply_watched_scratch_outcome(
         state,
         session_id,
         ref,
         target_path,
         entry_source,
         stale_folder?,
         result
       ) do
    state = maybe_mark_scratch_transferred_from_result(state, session_id, result)

    if defer_until_authoritative_folder?(state, session_id, stale_folder?, result) do
      record_awaiting_folder_outcome(state, session_id, ref, result)
    else
      state
      |> EditorState.downgrade_pending_folder_resync(session_id, ref)
      |> reconcile_stopped_watch_commit(session_id, ref, stale_folder?, result)
      |> publish_watched_scratch_outcome(
        session_id,
        target_path,
        entry_source,
        stale_folder?,
        result
      )
    end
  end

  @spec apply_watched_timeout_unmoved(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          boolean()
        ) :: EditorState.t()
  defp apply_watched_timeout_unmoved(state, session_id, ref, target_path, stale_folder?) do
    live_session = resolve_local_session(state, session_id)

    cond do
      live_session != nil and
          (EditorState.folder_unconfirmed?(state, session_id) or
             (not stale_folder? and EditorState.has_pending_folder_resync?(state, session_id))) ->
        record_timeout_unmoved_resync(state, session_id, ref, target_path)
        |> maybe_resync_timeout_folder(session_id)

      live_session == nil ->
        publish_early_exit_stop_notice(
          state,
          session_id,
          {ref, target_path, :unmoved},
          nil,
          MapSet.new()
        )

      true ->
        apply_settled_watched_timeout_unmoved(state, session_id, ref, target_path, stale_folder?)
    end
  end

  @spec apply_settled_watched_timeout_unmoved(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          boolean()
        ) :: EditorState.t()
  defp apply_settled_watched_timeout_unmoved(state, session_id, ref, target_path, stale_folder?) do
    recorded = conversation_project_root(state, session_id)
    same_recorded? = is_binary(recorded) and same_canonical_target?(recorded, target_path)

    cond do
      not stale_folder? and same_recorded? ->
        state
        |> EditorState.downgrade_pending_folder_resync(session_id, ref)
        |> publish_same_target_timeout_unmoved_notice(session_id, target_path, recorded)
        |> MingaEditor.schedule_render(16)

      stale_folder? and same_recorded? and EditorState.scratch_transferred?(state, session_id) ->
        state
        |> EditorState.downgrade_pending_folder_resync(session_id, ref)
        |> clear_matching_early_exit_check(session_id, ref)

      true ->
        state
        |> EditorState.downgrade_pending_folder_resync(session_id, ref)
        |> NoticeWorkflow.publish(
          timeout_unmoved_rollback_message(state, session_id, target_path)
        )
        |> MingaEditor.schedule_render(16)
    end
  end

  @spec maybe_resync_timeout_folder(EditorState.t(), String.t()) :: EditorState.t()
  defp maybe_resync_timeout_folder(state, session_id) do
    if EditorState.has_restart_reconcile_in_flight?(state, session_id),
      do: state,
      else: resync_pending_folder(state, session_id, max_reconcile_retries: 1)
  end

  @spec timeout_unmoved_rollback_message(EditorState.t(), String.t(), String.t()) :: String.t()
  defp timeout_unmoved_rollback_message(state, session_id, target_path) do
    display = Project.collapse_home(target_path)

    cond do
      EditorState.folder_unconfirmed?(state, session_id) ->
        "Move to #{display} timed out before transferring scratch files."

      EditorState.scratch_transferred?(state, session_id) ->
        case conversation_project_root(state, session_id) do
          path when is_binary(path) ->
            "Move to #{display} timed out before transferring scratch files; chat remains in #{Project.collapse_home(path)}."

          nil ->
            "Move to #{display} timed out before transferring scratch files; chat stayed in Scratch."
        end

      true ->
        recorded_folder =
          case conversation_project_root(state, session_id) do
            path when is_binary(path) -> {:project, path}
            nil -> nil
          end

        timeout_rollback_message(state, session_id, target_path, recorded_folder)
    end
  end

  @spec publish_same_target_timeout_unmoved_notice(
          EditorState.t(),
          String.t(),
          String.t(),
          String.t()
        ) :: EditorState.t()
  defp publish_same_target_timeout_unmoved_notice(state, session_id, target_path, committed_path) do
    if EditorState.scratch_transferred?(state, session_id) do
      NoticeWorkflow.publish(
        state,
        timeout_unmoved_rollback_message(state, session_id, target_path)
      )
    else
      publish_early_exit_scratch_notice(state, committed_path, :unmoved)
    end
  end

  @spec maybe_mark_scratch_transferred(EditorState.t(), String.t(), boolean()) :: EditorState.t()
  defp maybe_mark_scratch_transferred(state, session_id, true),
    do: EditorState.mark_scratch_transferred(state, session_id)

  defp maybe_mark_scratch_transferred(state, _session_id, false), do: state

  @spec maybe_mark_scratch_transferred_from_result(
          EditorState.t(),
          String.t(),
          watched_result() | safe_execute_result()
        ) :: EditorState.t()
  defp maybe_mark_scratch_transferred_from_result(
         state,
         session_id,
         {:ok, _canonical, _created?, true}
       ),
       do: EditorState.mark_scratch_transferred(state, session_id)

  defp maybe_mark_scratch_transferred_from_result(state, _session_id, _result), do: state

  @spec flush_resolved_scratch_watches(EditorState.t(), String.t()) ::
          {MapSet.t(reference()), EditorState.t()}
  defp flush_resolved_scratch_watches(state, session_id) do
    {entries, state} = EditorState.pop_resolved_scratch_transfer_watches(state, session_id)

    {resolved_refs, state} =
      Enum.reduce(entries, {MapSet.new(), state}, fn {ref, _mon, source, target_path, result,
                                                      published?},
                                                     {refs, acc} ->
        stale_folder? = EditorState.watched_move_stale?(acc, session_id, ref)

        acc = retire_unresolved_failure(acc, session_id, ref)

        acc =
          if published? do
            acc
            |> EditorState.downgrade_pending_folder_resync(session_id, ref)
            |> reconcile_stopped_watch_commit(session_id, ref, stale_folder?, result)
          else
            apply_watched_scratch_outcome(
              acc,
              session_id,
              ref,
              target_path,
              source,
              stale_folder?,
              result
            )
          end

        acc = EditorState.prune_attempt_seq_if_unused(acc, ref)
        {MapSet.put(refs, ref), acc}
      end)

    {resolved_refs, state}
  end

  @spec watch_entry_source(
          {String.t(), reference() | nil, WorkingFolder.t(), String.t(), term()}
          | nil
        ) :: WorkingFolder.t() | nil
  defp watch_entry_source({_id, _mon, source, _target, _status}), do: source
  defp watch_entry_source(nil), do: nil

  @spec maybe_publish_watched_failure_early(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          safe_execute_result()
        ) :: {boolean(), EditorState.t()}
  defp maybe_publish_watched_failure_early(
         state,
         session_id,
         ref,
         _target_path,
         {:committed_with_error, canonical, reason}
       ) do
    stale_folder? = EditorState.watched_move_stale?(state, session_id, ref)
    recorded = conversation_project_root(state, session_id)

    cond do
      EditorState.folder_unconfirmed?(state, session_id) ->
        message = pending_post_commit_error(canonical, reason)

        {false,
         state
         |> NoticeWorkflow.publish(message)
         |> NoticeWorkflow.publish_failure(message, [],
           id: unresolved_failure_id(session_id, ref)
         )
         |> MingaEditor.schedule_render(16)}

      stale_folder? ->
        message = stale_post_commit_error(canonical, recorded, reason)

        {true,
         state
         |> NoticeWorkflow.publish(message)
         |> NoticeWorkflow.publish_failure(message)
         |> MingaEditor.schedule_render(16)}

      not EditorState.folder_unconfirmed?(state, session_id) and recorded == canonical ->
        message = format_post_commit_error(canonical, reason)

        {true,
         state
         |> NoticeWorkflow.publish(message)
         |> NoticeWorkflow.publish_failure(message)
         |> MingaEditor.schedule_render(16)}

      true ->
        message = pending_post_commit_error(canonical, reason)

        {false,
         state
         |> NoticeWorkflow.publish(message)
         |> NoticeWorkflow.publish_failure(message, [],
           id: unresolved_failure_id(session_id, ref)
         )
         |> MingaEditor.schedule_render(16)}
    end
  end

  defp maybe_publish_watched_failure_early(state, _session_id, _ref, _target_path, _result),
    do: {false, state}

  @spec reconcile_stopped_watch_commit(
          EditorState.t(),
          String.t(),
          reference(),
          boolean(),
          safe_execute_result()
        ) :: EditorState.t()
  defp reconcile_stopped_watch_commit(state, _session_id, _ref, true, _result), do: state

  defp reconcile_stopped_watch_commit(
         state,
         session_id,
         ref,
         false,
         {:ok, canonical, _created?, _mf?}
       ) do
    if resolve_local_session(state, session_id) == nil do
      state
      |> EditorState.record_confirmed_folder_seq_for_ref(session_id, ref)
      |> reconcile_committed_folder(session_id, WorkingFolder.at(canonical),
        activate_if_active?: false
      )
    else
      state
    end
  end

  defp reconcile_stopped_watch_commit(
         state,
         session_id,
         ref,
         false,
         {:committed_with_error, canonical, _reason}
       ) do
    if resolve_local_session(state, session_id) == nil do
      state
      |> EditorState.record_confirmed_folder_seq_for_ref(session_id, ref)
      |> reconcile_committed_folder(session_id, WorkingFolder.at(canonical),
        activate_if_active?: false
      )
    else
      state
    end
  end

  defp reconcile_stopped_watch_commit(
         state,
         session_id,
         ref,
         false,
         {:error_with_folder, committed, _reason}
       ) do
    if resolve_local_session(state, session_id) == nil do
      state
      |> EditorState.record_confirmed_folder_seq_for_ref(session_id, ref)
      |> reconcile_committed_folder(session_id, committed, activate_if_active?: false)
    else
      state
    end
  end

  defp reconcile_stopped_watch_commit(state, _session_id, _ref, _stale?, _other), do: state

  @spec publish_watched_scratch_outcome(
          EditorState.t(),
          String.t(),
          String.t(),
          WorkingFolder.t() | nil,
          boolean(),
          watched_result()
        ) :: EditorState.t()
  defp publish_watched_scratch_outcome(
         state,
         session_id,
         _target_path,
         _src,
         _stale_folder?,
         {:timeout_unmoved, timeout_target}
       ) do
    if resolve_local_session(state, session_id) == nil do
      message =
        if EditorState.scratch_transferred?(state, session_id) do
          "Move to #{Project.collapse_home(timeout_target)} timed out before transferring scratch files before the chat session ended."
        else
          "Scratch files for #{Project.collapse_home(timeout_target)} were not moved before the chat session ended and remain in Scratch."
        end

      state
      |> NoticeWorkflow.publish(message)
      |> NoticeWorkflow.publish_failure(message)
      |> MingaEditor.schedule_render(16)
    else
      state
      |> NoticeWorkflow.publish(
        timeout_unmoved_rollback_message(state, session_id, timeout_target)
      )
      |> MingaEditor.schedule_render(16)
    end
  end

  defp publish_watched_scratch_outcome(
         state,
         session_id,
         _target_path,
         _src,
         stale_folder?,
         {:ok, canonical, created?, move_files?}
       ) do
    recorded = conversation_project_root(state, session_id)

    cond do
      EditorState.folder_unconfirmed?(state, session_id) ->
        publish_unconfirmed_awaiting_outcome(state, canonical, {:ok, created?, move_files?})
        |> MingaEditor.schedule_render(16)

      not stale_folder? and recorded == canonical ->
        state
        |> NoticeWorkflow.publish(success_message(canonical, created?, move_files?))
        |> MingaEditor.schedule_render(16)

      true ->
        state
        |> NoticeWorkflow.publish(stale_watch_success_message(canonical, recorded, move_files?))
        |> MingaEditor.schedule_render(16)
    end
  end

  defp publish_watched_scratch_outcome(
         state,
         session_id,
         target_path,
         source,
         stale_folder?,
         result
       ) do
    message =
      watched_failure_message(state, session_id, target_path, source, stale_folder?, result)

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
    |> MingaEditor.schedule_render(16)
  end

  @spec watched_post_commit_message(
          EditorState.t(),
          String.t(),
          String.t(),
          boolean(),
          move_error()
        ) :: String.t()
  defp watched_post_commit_message(state, session_id, canonical, stale_folder?, reason) do
    recorded = conversation_project_root(state, session_id)

    cond do
      EditorState.folder_unconfirmed?(state, session_id) ->
        unconfirmed_post_commit_error(canonical, reason)

      not stale_folder? and recorded == canonical ->
        format_post_commit_error(canonical, reason)

      true ->
        stale_post_commit_error(canonical, recorded, reason)
    end
  end

  @spec stale_post_commit_error(String.t(), String.t() | nil, move_error()) :: String.t()
  defp stale_post_commit_error(canonical, recorded, {:collision, path}) do
    display = Project.collapse_home(canonical)
    recorded_display = recorded_location_display(recorded)

    "Earlier move to #{display} could not move scratch files (chat remains in #{recorded_display}): #{Project.collapse_home(path)} already exists."
  end

  defp stale_post_commit_error(canonical, recorded, {:file_move_failed, path, reason}) do
    display = Project.collapse_home(canonical)
    recorded_display = recorded_location_display(recorded)

    "Earlier move to #{display} could not move scratch files from #{Project.collapse_home(path)} (chat remains in #{recorded_display}): #{inspect(reason)}."
  end

  defp stale_post_commit_error(canonical, recorded, {:worker_crashed, reason}) do
    display = Project.collapse_home(canonical)
    recorded_display = recorded_location_display(recorded)

    "Earlier move to #{display} failed after commit (chat remains in #{recorded_display}): move worker failed (#{inspect(reason)})."
  end

  defp stale_post_commit_error(canonical, recorded, reason) do
    display = Project.collapse_home(canonical)
    recorded_display = recorded_location_display(recorded)

    "Earlier move to #{display} failed after commit (chat remains in #{recorded_display}): #{format_error(reason)}"
  end

  @spec pending_post_commit_error(String.t(), move_error()) :: String.t()
  defp pending_post_commit_error(canonical, reason),
    do: tagged_post_commit_error(canonical, reason, "waiting to confirm chat folder")

  @spec unconfirmed_post_commit_error(String.t(), move_error()) :: String.t()
  defp unconfirmed_post_commit_error(canonical, reason),
    do: tagged_post_commit_error(canonical, reason, "chat folder could not be confirmed")

  @spec tagged_post_commit_error(String.t(), move_error(), String.t()) :: String.t()
  defp tagged_post_commit_error(canonical, {:collision, path}, tag) do
    display = Project.collapse_home(canonical)

    "Could not move scratch files for #{display} (#{tag}): #{Project.collapse_home(path)} already exists."
  end

  defp tagged_post_commit_error(canonical, {:file_move_failed, path, reason}, tag) do
    display = Project.collapse_home(canonical)

    "Could not move scratch files from #{Project.collapse_home(path)} for #{display} (#{tag}): #{inspect(reason)}."
  end

  defp tagged_post_commit_error(canonical, {:worker_crashed, reason}, tag) do
    display = Project.collapse_home(canonical)
    "Move worker failed for #{display} (#{tag}): #{inspect(reason)}."
  end

  defp tagged_post_commit_error(canonical, reason, tag) do
    display = Project.collapse_home(canonical)

    "Post-move cleanup failed for #{display} (#{tag}): #{format_error(reason)}"
  end

  @spec stale_watch_success_message(String.t(), String.t() | nil, boolean()) :: String.t()
  defp stale_watch_success_message(canonical, recorded, true) do
    display = Project.collapse_home(canonical)
    recorded_display = recorded_location_display(recorded)
    "Moved scratch files to #{display}; chat remains in #{recorded_display}."
  end

  defp stale_watch_success_message(canonical, recorded, false) do
    display = Project.collapse_home(canonical)
    recorded_display = recorded_location_display(recorded)

    "Earlier move to #{display} finished after a newer move; chat remains in #{recorded_display}."
  end

  @spec recorded_location_display(String.t() | nil) :: String.t()
  defp recorded_location_display(path) when is_binary(path), do: Project.collapse_home(path)
  defp recorded_location_display(_other), do: "Scratch"

  @spec watched_failure_message(
          EditorState.t(),
          String.t(),
          String.t(),
          WorkingFolder.t() | nil,
          boolean(),
          {:committed_with_error, String.t(), move_error()}
          | {:error_with_folder, WorkingFolder.t(), move_error()}
          | {:error, move_error()}
        ) :: String.t()
  defp watched_failure_message(
         state,
         session_id,
         _target_path,
         _source,
         stale_folder?,
         {:committed_with_error, canonical, reason}
       ),
       do: watched_post_commit_message(state, session_id, canonical, stale_folder?, reason)

  defp watched_failure_message(
         _state,
         _session_id,
         target_path,
         source,
         _stale_folder?,
         {:error_with_folder, _folder, reason}
       ),
       do: format_scratch_watch_error(target_path, source, reason)

  defp watched_failure_message(
         _state,
         _session_id,
         target_path,
         source,
         _stale_folder?,
         {:error, reason}
       ),
       do: format_scratch_watch_error(target_path, source, reason)

  @spec format_scratch_watch_error(String.t(), WorkingFolder.t() | nil, move_error()) ::
          String.t()
  defp format_scratch_watch_error(target_path, {:scratch, _dir}, reason) do
    display = Project.collapse_home(target_path)
    "Scratch file transfer for #{display} did not complete: #{format_error(reason)}"
  end

  defp format_scratch_watch_error(target_path, _source, reason) do
    display = Project.collapse_home(target_path)
    "Move to #{display} did not complete: #{format_error(reason)}"
  end

  @spec apply_superseded_in_flight_result(
          EditorState.t(),
          String.t(),
          pid(),
          reference(),
          safe_execute_result()
        ) :: EditorState.t()
  defp apply_superseded_in_flight_result(
         state,
         session_id,
         live_session,
         ref,
         {:ok, canonical, _created?, move_files?}
       ) do
    {displaced_resync, state} = EditorState.pop_pending_folder_resync(state, session_id)

    state
    |> EditorState.confirm_session_folder(session_id)
    |> maybe_mark_scratch_transferred(session_id, move_files?)
    |> EditorState.record_confirmed_folder_seq_for_ref(session_id, ref)
    |> EditorState.prune_attempt_seq_if_unused(ref)
    |> maybe_clear_stale_early_exit_scratch_check(
      session_id,
      nil,
      canonical,
      move_files? or EditorState.scratch_transferred?(state, session_id)
    )
    |> EditorState.note_conversation_folder_event(session_id)
    |> Conversations.update(session_id, &Conversation.in_project(&1, canonical))
    |> register_project_only(canonical)
    |> settle_retained_on_move_success(session_id, {:project, canonical}, displaced_resync)
    |> resolve_displaced_resync(session_id, displaced_resync)
    |> run_pending_for_session(session_id, live_session)
    |> MingaEditor.schedule_render(16)
  end

  defp apply_superseded_in_flight_result(
         state,
         session_id,
         live_session,
         ref,
         {:committed_with_error, canonical, reason}
       ) do
    message = format_post_commit_error(canonical, reason)
    {displaced_resync, state} = EditorState.pop_pending_folder_resync(state, session_id)

    state
    |> EditorState.confirm_session_folder(session_id)
    |> EditorState.record_confirmed_folder_seq_for_ref(session_id, ref)
    |> EditorState.prune_attempt_seq_if_unused(ref)
    |> EditorState.note_conversation_folder_event(session_id)
    |> reconcile_committed_folder(session_id, WorkingFolder.at(canonical),
      activate_if_active?: false
    )
    |> settle_deferred_checks_on_folder(session_id, {:project, canonical})
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
    |> resolve_displaced_resync(session_id, displaced_resync)
    |> run_pending_for_session(session_id, live_session)
    |> MingaEditor.schedule_render(16)
  end

  defp apply_superseded_in_flight_result(
         state,
         session_id,
         live_session,
         ref,
         {:error_with_folder, committed, reason}
       ) do
    message = format_superseded_folder_error(committed, reason)

    state
    |> confirm_concrete_folder(session_id, committed)
    |> EditorState.record_confirmed_folder_seq_for_ref(session_id, ref)
    |> EditorState.prune_attempt_seq_if_unused(ref)
    |> EditorState.note_conversation_folder_event(session_id)
    |> reconcile_committed_folder(session_id, committed, activate_if_active?: false)
    |> settle_deferred_checks_on_folder(session_id, committed)
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
    |> run_pending_for_session(session_id, live_session)
    |> MingaEditor.schedule_render(16)
  end

  defp apply_superseded_in_flight_result(state, session_id, live_session, ref, {:error, _reason}) do
    state
    |> EditorState.prune_attempt_seq_if_unused(ref)
    |> settle_deferred_checks_after_error(session_id, nil)
    |> run_pending_for_session(session_id, live_session)
    |> MingaEditor.schedule_render(16)
  end

  @spec format_superseded_folder_error(WorkingFolder.t(), move_error()) :: String.t()
  defp format_superseded_folder_error({kind, canonical}, reason)
       when kind in [:project, :folder] and is_binary(canonical),
       do: format_post_commit_error(canonical, reason)

  defp format_superseded_folder_error(_committed, reason), do: format_error(reason)

  @spec handle_worker_down(
          EditorState.t(),
          String.t(),
          reference(),
          pid(),
          {WorkingFolder.t(), String.t(), boolean()},
          term()
        ) :: EditorState.t()
  defp handle_worker_down(
         state,
         session_id,
         ref,
         worker_session,
         {source, target_path, move_files?},
         reason
       ) do
    live_session = resolve_local_session(state, session_id)

    if live_session == worker_session do
      start_crash_reconcile(
        state,
        session_id,
        ref,
        live_session,
        {source, target_path, move_files?},
        reason
      )
    else
      state
    end
  end

  @spec handle_reconcile_down(
          EditorState.t(),
          String.t(),
          reference(),
          pid(),
          WorkingFolder.t(),
          String.t(),
          term()
        ) :: EditorState.t()
  defp handle_reconcile_down(
         state,
         session_id,
         ref,
         worker_session,
         source,
         target_path,
         orig_reason
       ) do
    live_session = resolve_local_session(state, session_id)

    if live_session == worker_session do
      apply_worker_crash_reconciled(
        state,
        session_id,
        ref,
        live_session,
        source,
        target_path,
        orig_reason,
        nil
      )
    else
      state
    end
  end

  @spec start_crash_reconcile(
          EditorState.t(),
          String.t(),
          reference(),
          pid(),
          {WorkingFolder.t(), String.t(), boolean()},
          term()
        ) :: EditorState.t()
  defp start_crash_reconcile(
         state,
         session_id,
         ref,
         live_session,
         {source, target_path, move_files?},
         reason
       ) do
    editor = self()

    work = fn ->
      committed = safe_working_folder(live_session)

      send(
        editor,
        {:project_move_event,
         {:worker_crash_reconciled, session_id, ref, live_session, source, target_path, reason,
          committed}}
      )
    end

    case Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, work) do
      {:ok, reconcile_pid} ->
        reconcile_mon = Process.monitor(reconcile_pid)

        EditorState.start_in_flight_project_move(
          state,
          session_id,
          {ref, live_session, reconcile_mon},
          {source, target_path, move_files?},
          {:crash_reconciling, reason}
        )

      {:error, _start_err} ->
        apply_worker_crash_reconciled(
          state,
          session_id,
          ref,
          live_session,
          source,
          target_path,
          reason,
          nil
        )
    end
  end

  @spec apply_worker_crash_reconciled(
          EditorState.t(),
          String.t(),
          reference(),
          pid(),
          WorkingFolder.t(),
          String.t(),
          term(),
          WorkingFolder.t() | nil
        ) :: EditorState.t()
  defp apply_worker_crash_reconciled(
         state,
         session_id,
         ref,
         live_session,
         source,
         target_path,
         reason,
         committed
       ) do
    crash_result =
      classify_post_commit_or_error(committed, source, target_path, {:worker_crashed, reason})

    if EditorState.current_project_move?(state, session_id, ref) do
      apply_current_moved_result(state, session_id, target_path, :tool, ref, 0, crash_result)
    else
      apply_superseded_in_flight_result(state, session_id, live_session, ref, crash_result)
    end
  end

  @spec start_restart_reconcile(EditorState.t(), String.t(), pid(), Supervisor.supervisor()) ::
          EditorState.t()
  defp start_restart_reconcile(state, session_id, new_pid, task_supervisor) do
    editor = self()
    token = make_ref()
    state = EditorState.put_restart_reconcile_token(state, session_id, token)

    {captured_status_gen, captured_folder_gen} =
      EditorState.conversation_event_generations(state, session_id)

    work = fn ->
      committed = safe_working_folder(new_pid)
      live_status = safe_session_display_status(new_pid)

      send(
        editor,
        {:project_move_event,
         {:session_restarted_reconciled, session_id, new_pid, committed, live_status,
          captured_status_gen, captured_folder_gen, token}}
      )
    end

    case Task.Supervisor.start_child(task_supervisor, work) do
      {:ok, _worker} ->
        state

      {:error, _reason} ->
        state
        |> EditorState.clear_restart_reconcile_token(session_id)
        |> EditorState.clear_restart_reconcile_retries(session_id)
        |> finalize_unresolved_restart_reconcile(session_id, new_pid, nil, true)
    end
  end

  @spec apply_session_restarted_reconciled(
          EditorState.t(),
          String.t(),
          pid(),
          WorkingFolder.t() | nil,
          MingaEditor.State.Agent.display_status() | nil,
          non_neg_integer(),
          non_neg_integer(),
          pos_integer()
        ) :: EditorState.t()
  defp apply_session_restarted_reconciled(
         state,
         session_id,
         live_session,
         committed,
         live_status,
         captured_status_gen,
         captured_folder_gen,
         _reconcile_seq
       )
       when is_nil(committed) or
              (is_tuple(committed) and tuple_size(committed) == 2 and
                 elem(committed, 0) == :unavailable) do
    {cur_status_gen, cur_folder_gen} =
      EditorState.conversation_event_generations(state, session_id)

    status_fresh? = cur_status_gen == captured_status_gen
    state = reconcile_restarted_status(state, session_id, live_status, status_fresh?)

    state =
      if match?({:unavailable, _}, committed) and cur_folder_gen == captured_folder_gen do
        Conversations.update(state, session_id, &Conversation.in_project(&1, nil))
      else
        state
      end

    case maybe_retry_restart_reconcile(state, session_id, live_session) do
      {:retried, next_state} ->
        next_state

      {:exhausted, next_state} ->
        finalize_unresolved_restart_reconcile(
          next_state,
          session_id,
          live_session,
          live_status,
          status_fresh?
        )
    end
  end

  defp apply_session_restarted_reconciled(
         state,
         session_id,
         live_session,
         committed,
         live_status,
         captured_status_gen,
         captured_folder_gen,
         reconcile_seq
       ) do
    {cur_status_gen, cur_folder_gen} =
      EditorState.conversation_event_generations(state, session_id)

    status_fresh? = cur_status_gen == captured_status_gen
    folder_fresh? = cur_folder_gen == captured_folder_gen

    state = reconcile_restarted_status(state, session_id, live_status, status_fresh?)

    {resync_entry, state} =
      pop_or_defer_pending_resync_for_reconcile(state, session_id, committed, folder_fresh?)

    {early_entry, state} =
      pop_or_defer_early_check_for_reconcile(state, session_id, committed, folder_fresh?)

    state =
      state
      |> retire_unresolved_resync_failure(session_id, resync_entry)
      |> retire_unresolved_early_failure(session_id, early_entry)

    {state, early_reported_ref} =
      maybe_reconcile_early_exit_scratch(
        state,
        session_id,
        early_entry,
        committed,
        folder_fresh?
      )

    {restart_entry, state} = EditorState.pop_restart_pending_project_move(state, session_id)
    effective_entry = restart_entry || resync_to_restart_entry(resync_entry)
    state = retire_unresolved_restart_failure(state, session_id, effective_entry)

    state =
      dispatch_restart_reconcile_entry(
        state,
        session_id,
        live_session,
        effective_entry,
        committed,
        {folder_fresh?, early_reported_ref, reconcile_seq, resync_entry}
      )

    state =
      if folder_fresh? do
        resolve_retained_for_confirmed_folder(state, session_id, committed)
      else
        state
      end

    maybe_retry_missing_status(state, session_id, live_session, live_status, status_fresh?)
  end

  @spec pop_or_defer_pending_resync_for_reconcile(
          EditorState.t(),
          String.t(),
          WorkingFolder.t() | nil,
          boolean()
        ) :: {term(), EditorState.t()}
  defp pop_or_defer_pending_resync_for_reconcile(state, session_id, committed, folder_fresh?) do
    case EditorState.pop_pending_folder_resync(state, session_id) do
      {{_kind, ref, target_path, _mf?} = entry, next_state} ->
        if defer_reconcile_check_for_in_flight?(
             next_state,
             session_id,
             ref,
             target_path,
             committed,
             folder_fresh?
           ) do
          {nil, EditorState.put_pending_folder_resync(next_state, session_id, entry)}
        else
          {entry, next_state}
        end

      {entry, next_state} ->
        {entry, next_state}
    end
  end

  @spec pop_or_defer_early_check_for_reconcile(
          EditorState.t(),
          String.t(),
          WorkingFolder.t() | nil,
          boolean()
        ) :: {{reference(), String.t(), :unmoved | :unconfirmed} | nil, EditorState.t()}
  defp pop_or_defer_early_check_for_reconcile(state, session_id, committed, folder_fresh?) do
    case EditorState.pop_early_exit_scratch_check(state, session_id) do
      {{ref, target_path, kind} = entry, next_state} ->
        if defer_reconcile_check_for_in_flight?(
             next_state,
             session_id,
             ref,
             target_path,
             committed,
             folder_fresh?
           ) do
          {_displaced, restored} =
            EditorState.put_early_exit_scratch_check(
              next_state,
              session_id,
              ref,
              target_path,
              kind
            )

          {nil, restored}
        else
          {entry, next_state}
        end

      {nil, next_state} ->
        {nil, next_state}
    end
  end

  @spec defer_reconcile_check_for_in_flight?(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          WorkingFolder.t() | nil,
          boolean()
        ) :: boolean()
  defp defer_reconcile_check_for_in_flight?(
         state,
         session_id,
         ref,
         target_path,
         committed,
         folder_fresh?
       ) do
    effective_folder =
      cond do
        folder_fresh? ->
          committed

        not EditorState.folder_unconfirmed?(state, session_id) ->
          case conversation_project_root(state, session_id) do
            path when is_binary(path) -> {:project, path}
            nil -> nil
          end

        true ->
          nil
      end

    case committed_target_if_moved(effective_folder, target_path) do
      committed_target when is_binary(committed_target) ->
        newer_in_flight_move_to?(state, session_id, ref, committed_target)

      nil ->
        false
    end
  end

  @spec maybe_retry_missing_status(
          EditorState.t(),
          String.t(),
          pid(),
          MingaEditor.State.Agent.display_status() | nil,
          boolean()
        ) :: EditorState.t()
  defp maybe_retry_missing_status(state, session_id, live_session, nil, true) do
    if Map.has_key?(pending_tool_moves(state), session_id) do
      case EditorState.consume_restart_reconcile_retry(state, session_id) do
        {:retry, next_state} ->
          start_restart_reconcile(next_state, session_id, live_session, Minga.Eval.TaskSupervisor)

        {:exhausted, next_state} ->
          report_and_clear_stranded_queued_move(next_state, session_id)
      end
    else
      EditorState.clear_restart_reconcile_retries(state, session_id)
    end
  end

  defp maybe_retry_missing_status(state, session_id, _live_session, _live_status, _status_fresh?),
    do: EditorState.clear_restart_reconcile_retries(state, session_id)

  @spec resync_to_restart_entry(
          {:retired_executing, reference(), String.t(), boolean()}
          | :folder_only
          | nil
        ) :: {:retired_executing, reference(), WorkingFolder.t(), String.t(), boolean()} | nil
  defp resync_to_restart_entry({:retired_executing, ref, target_path, move_files?}),
    do: {:retired_executing, ref, WorkingFolder.at(target_path), target_path, move_files?}

  defp resync_to_restart_entry(_other), do: nil

  @spec maybe_retry_restart_reconcile(EditorState.t(), String.t(), pid()) ::
          {:retried | :exhausted, EditorState.t()}
  defp maybe_retry_restart_reconcile(state, session_id, live_session) do
    if EditorState.has_restart_pending_project_move?(state, session_id) or
         EditorState.has_early_exit_scratch_check?(state, session_id) or
         EditorState.has_pending_folder_resync?(state, session_id) or
         EditorState.has_pending_scratch_transfer_watch?(state, session_id) or
         Map.has_key?(pending_tool_moves(state), session_id) do
      case EditorState.consume_restart_reconcile_retry(state, session_id) do
        {:retry, next_state} ->
          {:retried,
           start_restart_reconcile(
             next_state,
             session_id,
             live_session,
             Minga.Eval.TaskSupervisor
           )}

        {:exhausted, next_state} ->
          {:exhausted, next_state}
      end
    else
      {:exhausted, EditorState.clear_restart_reconcile_retries(state, session_id)}
    end
  end

  @spec finalize_unresolved_restart_reconcile(
          EditorState.t(),
          String.t(),
          pid(),
          MingaEditor.State.Agent.display_status() | nil,
          boolean()
        ) :: EditorState.t()
  defp finalize_unresolved_restart_reconcile(
         state,
         session_id,
         live_session,
         live_status,
         status_fresh?
       ) do
    {restart_entry, state} = EditorState.pop_restart_pending_project_move(state, session_id)

    state
    |> record_unresolved_folder_resync(session_id, restart_entry)
    |> resolve_unresolved_queued_move(session_id, live_session, live_status, status_fresh?)
    |> MingaEditor.schedule_render(16)
  end

  @spec record_unresolved_folder_resync(
          EditorState.t(),
          String.t(),
          {:retired_executing, reference(), WorkingFolder.t(), String.t(), boolean()}
          | {:interrupted_prepare, reference(), String.t()}
          | nil
        ) :: EditorState.t()
  defp record_unresolved_folder_resync(
         state,
         session_id,
         {:retired_executing, retired_ref, source, target_path, move_files?}
       ) do
    state = clear_displaced_resync_for_exhausted_restart(state, session_id)
    watch_source = if move_files?, do: source, else: nil
    stale_folder? = EditorState.watched_move_stale?(state, session_id, retired_ref)

    case pop_resolved_watch(state, retired_ref) do
      {{:resolved, watch_result, published?}, state} ->
        state = retire_unresolved_failure(state, session_id, retired_ref)

        state =
          record_resolved_resync_outcome(
            state,
            session_id,
            retired_ref,
            target_path,
            watch_source,
            stale_folder?,
            published?,
            watch_result
          )

        EditorState.prune_attempt_seq_if_unused(state, retired_ref)

      {_none_or_pending, state} ->
        state
        |> EditorState.put_pending_folder_resync(
          session_id,
          {:retired_executing, retired_ref, target_path, move_files?}
        )
        |> publish_unresolved_retired_notice(session_id, retired_ref, target_path, move_files?)
    end
  end

  defp record_unresolved_folder_resync(
         state,
         session_id,
         {:interrupted_prepare, _retired_ref, target_path}
       ) do
    display = Project.collapse_home(target_path)

    state
    |> clear_displaced_resync_for_exhausted_restart(session_id)
    |> EditorState.put_pending_folder_resync(session_id, :folder_only)
    |> NoticeWorkflow.publish(
      "Move to #{display} was interrupted when the chat session restarted."
    )
  end

  defp record_unresolved_folder_resync(state, session_id, nil) do
    state = update_retained_timeout_cards_to_exhausted(state, session_id)

    case Map.get(state.agent_connection.pending_folder_resyncs, session_id) do
      {:timeout_pending, timeout_ref, target_path, mf?} ->
        message =
          if mf?,
            do: timeout_exhausted_message(state, session_id, target_path),
            else: chat_only_timeout_exhausted_message(target_path)

        state
        |> NoticeWorkflow.publish(message)
        |> NoticeWorkflow.publish_failure(message, [],
          id: unresolved_failure_id(session_id, timeout_ref)
        )

      nil ->
        case Map.get(state.agent_connection.early_exit_scratch_checks, session_id) do
          {early_ref, early_target, _kind} ->
            state
            |> EditorState.put_pending_folder_resync(session_id, :folder_only)
            |> publish_unresolved_retired_notice(session_id, early_ref, early_target, true)

          nil ->
            maybe_mark_folder_only_resync(state, session_id)
        end

      _other ->
        state
    end
  end

  @spec update_retained_timeout_cards_to_exhausted(EditorState.t(), String.t()) ::
          EditorState.t()
  defp update_retained_timeout_cards_to_exhausted(state, session_id) do
    retained = Map.get(state.agent_connection.retained_timeout_resyncs, session_id, [])

    Enum.reduce(Enum.reverse(retained), state, fn
      {older_ref, older_target, mf?}, acc ->
        message =
          if mf?,
            do: timeout_exhausted_message(acc, session_id, older_target),
            else: chat_only_timeout_exhausted_message(older_target)

        NoticeWorkflow.publish_failure(
          acc,
          message,
          [],
          id: unresolved_failure_id(session_id, older_ref)
        )

      _other, acc ->
        acc
    end)
  end

  @spec maybe_mark_folder_only_resync(EditorState.t(), String.t()) :: EditorState.t()
  defp maybe_mark_folder_only_resync(state, session_id) do
    if Map.has_key?(pending_tool_moves(state), session_id) or
         EditorState.has_pending_scratch_transfer_watch?(state, session_id),
       do: EditorState.put_pending_folder_resync(state, session_id, :folder_only),
       else: state
  end

  @spec publish_unresolved_retired_notice(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          boolean()
        ) :: EditorState.t()
  defp publish_unresolved_retired_notice(state, session_id, ref, target_path, true) do
    display = Project.collapse_home(target_path)

    message =
      "Could not confirm whether chat or scratch files moved to #{display} after the chat session restarted."

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message, [], id: unresolved_failure_id(session_id, ref))
  end

  defp publish_unresolved_retired_notice(state, session_id, ref, target_path, false) do
    display = Project.collapse_home(target_path)

    message =
      "Could not confirm whether chat moved to #{display} after the chat session restarted."

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message, [], id: unresolved_failure_id(session_id, ref))
  end

  @spec unresolved_failure_id(String.t(), reference()) :: String.t()
  defp unresolved_failure_id(session_id, ref)
       when is_binary(session_id) and is_reference(ref),
       do: "project_move:unresolved:#{session_id}:#{:erlang.ref_to_list(ref)}"

  @spec retire_unresolved_failure(EditorState.t(), String.t(), reference() | nil) ::
          EditorState.t()
  defp retire_unresolved_failure(state, session_id, ref) when is_reference(ref),
    do: NoticeWorkflow.retire_failure(state, unresolved_failure_id(session_id, ref))

  defp retire_unresolved_failure(state, _session_id, _ref), do: state

  @spec retire_unresolved_resync_failure(EditorState.t(), String.t(), term()) :: EditorState.t()
  defp retire_unresolved_resync_failure(state, session_id, {:retired_executing, ref, _t, _mf?}),
    do: retire_unresolved_failure(state, session_id, ref)

  defp retire_unresolved_resync_failure(
         state,
         session_id,
         {:awaiting_folder, ref, _canon, _outcome}
       ),
       do: retire_unresolved_failure(state, session_id, ref)

  defp retire_unresolved_resync_failure(
         state,
         session_id,
         {:timeout_pending, ref, _target, _mf?}
       ),
       do: retire_unresolved_failure(state, session_id, ref)

  defp retire_unresolved_resync_failure(state, _session_id, _other), do: state

  @spec retire_unresolved_early_failure(EditorState.t(), String.t(), term()) :: EditorState.t()
  defp retire_unresolved_early_failure(state, session_id, {ref, _target, _kind}),
    do: retire_unresolved_failure(state, session_id, ref)

  defp retire_unresolved_early_failure(state, _session_id, _other), do: state

  @spec retire_unresolved_restart_failure(EditorState.t(), String.t(), term()) :: EditorState.t()
  defp retire_unresolved_restart_failure(
         state,
         session_id,
         {:retired_executing, ref, _source, _target, _mf?}
       ),
       do: retire_unresolved_failure(state, session_id, ref)

  defp retire_unresolved_restart_failure(state, _session_id, _other), do: state

  @spec clear_displaced_resync_for_exhausted_restart(EditorState.t(), String.t()) ::
          EditorState.t()
  defp clear_displaced_resync_for_exhausted_restart(state, session_id) do
    state
    |> spill_or_clear_displaced_resync(session_id)
    |> update_retained_timeout_cards_to_exhausted(session_id)
  end

  @spec resolve_unresolved_queued_move(
          EditorState.t(),
          String.t(),
          pid(),
          MingaEditor.State.Agent.display_status() | nil,
          boolean()
        ) :: EditorState.t()
  defp resolve_unresolved_queued_move(state, session_id, live_session, live_status, status_fresh?) do
    if Map.has_key?(pending_tool_moves(state), session_id) do
      cond do
        not conversation_busy?(state, session_id) ->
          run_pending_for_session(state, session_id, live_session)

        is_nil(live_status) and status_fresh? ->
          report_and_clear_stranded_queued_move(state, session_id)

        true ->
          state
      end
    else
      state
    end
  end

  @spec report_and_clear_stranded_queued_move(EditorState.t(), String.t()) :: EditorState.t()
  defp report_and_clear_stranded_queued_move(state, session_id) do
    {queued_target, state} = EditorState.pop_pending_project_move(state, session_id)
    {ref, _epoch, state} = EditorState.ensure_project_move_attempt(state, session_id)
    state = EditorState.finish_project_move(state, session_id, ref)

    if is_binary(queued_target) do
      display = Project.collapse_home(queued_target)

      message =
        "Could not confirm chat turn status for #{display} after the chat session restarted; queued move was not run."

      state
      |> NoticeWorkflow.publish(message)
      |> NoticeWorkflow.publish_failure(message)
      |> MingaEditor.schedule_render(16)
    else
      state
    end
  end

  @spec maybe_resolve_pending_folder_resync(EditorState.t(), String.t(), WorkingFolder.t()) ::
          EditorState.t()
  defp maybe_resolve_pending_folder_resync(state, session_id, folder) do
    case EditorState.pop_pending_folder_resync(state, session_id) do
      {{:retired_executing, retired_ref, target_path, false}, next_state} ->
        next_state =
          next_state
          |> retire_unresolved_failure(session_id, retired_ref)
          |> EditorState.prune_attempt_seq_if_unused(retired_ref)

        case committed_target_if_moved(folder, target_path) do
          committed_target when is_binary(committed_target) ->
            next_state
            |> NoticeWorkflow.publish("Moved chat to #{Project.collapse_home(committed_target)}.")

          nil ->
            NoticeWorkflow.publish(
              next_state,
              "Move to #{Project.collapse_home(target_path)} was interrupted when the chat session restarted."
            )
        end

      {{:retired_executing, retired_ref, target_path, true}, next_state} ->
        if committed_target_if_moved(folder, target_path) == nil do
          {early_entry, next_state} =
            EditorState.pop_early_exit_scratch_check(next_state, session_id)

          next_state
          |> retire_unresolved_failure(session_id, retired_ref)
          |> retire_unresolved_early_failure(session_id, early_entry)
          |> EditorState.prune_attempt_seq_if_unused(retired_ref)
          |> NoticeWorkflow.publish(
            "Move to #{Project.collapse_home(target_path)} was interrupted when the chat session restarted."
          )
        else
          EditorState.prune_attempt_seq_if_unused(next_state, retired_ref)
        end

      {{:awaiting_folder, _ref, _canon, _outcome} = awaiting, next_state} ->
        resolve_awaiting_folder_outcome(next_state, session_id, awaiting, true)

      {{:timeout_pending, timeout_ref, target_path, mf?} = timeout_entry, next_state} ->
        committed = committed_target_if_moved(folder, target_path)

        if is_binary(committed) and
             newer_in_flight_move_to?(next_state, session_id, timeout_ref, committed) do
          EditorState.put_pending_folder_resync(next_state, session_id, timeout_entry)
        else
          settle_timeout_pending_outcome(
            next_state,
            session_id,
            timeout_ref,
            target_path,
            mf?,
            folder
          )
        end

      {_other, next_state} ->
        next_state
    end
  end

  @spec settle_timeout_pending_outcome(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          boolean(),
          WorkingFolder.t() | nil
        ) :: EditorState.t()
  defp settle_timeout_pending_outcome(state, session_id, timeout_ref, target_path, mf?, folder) do
    state =
      state
      |> retire_unresolved_failure(session_id, timeout_ref)
      |> EditorState.prune_attempt_seq_if_unused(timeout_ref)

    case {committed_target_if_moved(folder, target_path), mf?} do
      {committed_target, false} when is_binary(committed_target) ->
        NoticeWorkflow.publish(state, "Moved chat to #{Project.collapse_home(committed_target)}.")

      {committed_target, true} when is_binary(committed_target) ->
        state

      {nil, false} ->
        NoticeWorkflow.publish(state, chat_only_timeout_rollback_message(target_path, folder))

      {nil, true} ->
        state
        |> clear_matching_early_exit_check(session_id, timeout_ref)
        |> NoticeWorkflow.publish(
          timeout_rollback_message(state, session_id, target_path, folder)
        )
    end
  end

  @spec clear_matching_early_exit_check(EditorState.t(), String.t(), reference()) ::
          EditorState.t()
  defp clear_matching_early_exit_check(state, session_id, ref) do
    case Map.get(state.agent_connection.early_exit_scratch_checks, session_id) do
      {^ref, _target, _kind} ->
        {_popped, next_state} = EditorState.pop_early_exit_scratch_check(state, session_id)
        next_state

      _other ->
        state
    end
  end

  @spec dispatch_restart_reconcile_entry(
          EditorState.t(),
          String.t(),
          pid(),
          {:retired_executing, reference(), WorkingFolder.t(), String.t(), boolean()}
          | {:interrupted_prepare, reference(), String.t()}
          | nil,
          WorkingFolder.t() | nil,
          {boolean(), reference() | nil, pos_integer(), term()}
        ) :: EditorState.t()
  defp dispatch_restart_reconcile_entry(
         state,
         session_id,
         live_session,
         {:retired_executing, retired_ref, _source, target_path, move_files?},
         committed,
         {folder_fresh?, early_reported_ref, reconcile_seq, resync_entry}
       ) do
    reconcile_restarted_with_retired(
      state,
      session_id,
      live_session,
      {retired_ref, target_path, move_files?},
      committed,
      {folder_fresh?, is_reference(early_reported_ref) and early_reported_ref == retired_ref,
       reconcile_seq, resync_entry}
    )
  end

  defp dispatch_restart_reconcile_entry(
         state,
         session_id,
         live_session,
         {:interrupted_prepare, retired_ref, target_path},
         committed,
         {folder_fresh?, _early_reported_ref, reconcile_seq, resync_entry}
       ) do
    state
    |> reconcile_restarted_interrupted_prepare(
      session_id,
      live_session,
      target_path,
      committed,
      {folder_fresh?, reconcile_seq, resync_entry}
    )
    |> EditorState.prune_attempt_seq_if_unused(retired_ref)
  end

  defp dispatch_restart_reconcile_entry(
         state,
         session_id,
         live_session,
         nil,
         committed,
         {folder_fresh?, _early_reported_ref, reconcile_seq, resync_entry}
       ) do
    reconcile_restarted_queued(
      state,
      session_id,
      live_session,
      committed,
      {folder_fresh?, reconcile_seq, resync_entry}
    )
  end

  @spec reconcile_restarted_status(
          EditorState.t(),
          String.t(),
          MingaEditor.State.Agent.display_status() | nil,
          boolean()
        ) :: EditorState.t()
  defp reconcile_restarted_status(state, _session_id, nil, _fresh?), do: state
  defp reconcile_restarted_status(state, _session_id, _live_status, false), do: state

  defp reconcile_restarted_status(state, session_id, live_status, true) do
    state =
      Conversations.update(state, session_id, &Conversation.set_status(&1, live_status))

    if live_status in [:idle, :stopped, :error],
      do: EditorState.note_project_move_settled(state, session_id),
      else: state
  end

  @spec reconcile_restarted_with_retired(
          EditorState.t(),
          String.t(),
          pid(),
          {reference(), String.t(), boolean()},
          WorkingFolder.t() | nil,
          {boolean(), boolean(), pos_integer(), term()}
        ) :: EditorState.t()
  defp reconcile_restarted_with_retired(
         state,
         session_id,
         live_session,
         {retired_ref, target_path, move_files?},
         committed,
         {folder_fresh?, early_reported?, reconcile_seq, resync_entry}
       ) do
    pending? = Map.has_key?(pending_tool_moves(state), session_id)
    committed_target = committed_target_if_moved(committed, target_path)

    state =
      state
      |> reconcile_restart_folder_with_seq(
        session_id,
        committed,
        folder_fresh?,
        not pending?,
        if(committed_target != nil, do: {:ref, retired_ref}, else: {:seq, reconcile_seq})
      )
      |> resolve_awaiting_folder_outcome(session_id, resync_entry, folder_fresh?)
      |> resolve_timeout_pending_reconcile(session_id, resync_entry, committed, folder_fresh?)

    stale_folder? = EditorState.watched_move_stale?(state, session_id, retired_ref)
    {watch_status, state} = pop_resolved_watch(state, retired_ref)

    state =
      if is_binary(committed_target) and
           newer_in_flight_move_to?(state, session_id, retired_ref, committed_target) do
        state
        |> retain_retired_check_if_absent(session_id, retired_ref, target_path, move_files?)
        |> run_pending_for_session(session_id, live_session)
      else
        apply_retired_restart_outcome(
          state,
          session_id,
          live_session,
          {target_path, committed_target, move_files?},
          {pending?, folder_fresh?, early_reported?, stale_folder?},
          watch_status
        )
      end

    state
    |> EditorState.prune_attempt_seq_if_unused(retired_ref)
    |> MingaEditor.schedule_render(16)
  end

  @spec retain_retired_check_if_absent(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          boolean()
        ) :: EditorState.t()
  defp retain_retired_check_if_absent(state, session_id, retired_ref, target_path, true) do
    if Map.has_key?(state.agent_connection.early_exit_scratch_checks, session_id) do
      state
    else
      {_displaced, next_state} =
        EditorState.put_early_exit_scratch_check(
          state,
          session_id,
          retired_ref,
          target_path,
          :unconfirmed
        )

      next_state
    end
  end

  defp retain_retired_check_if_absent(state, _session_id, _retired_ref, _target_path, false),
    do: state

  @spec retire_confirmed_chat_only_watches_for_folder(
          EditorState.t(),
          String.t(),
          WorkingFolder.t() | nil
        ) :: EditorState.t()
  defp retire_confirmed_chat_only_watches_for_folder(state, session_id, folder) do
    case committed_project_path(folder) do
      committed_path when is_binary(committed_path) ->
        {monitor_refs, next_state} =
          EditorState.retire_confirmed_chat_only_watches(state, session_id, committed_path)

        Enum.each(monitor_refs, &maybe_demonitor_worker/1)
        next_state

      nil ->
        state
    end
  end

  @spec defer_until_authoritative_folder?(
          EditorState.t(),
          String.t(),
          boolean(),
          watched_result()
        ) :: boolean()
  defp defer_until_authoritative_folder?(state, session_id, stale_folder?, result) do
    case result_committed_canonical(result) do
      canonical when is_binary(canonical) ->
        resolve_local_session(state, session_id) != nil and
          (EditorState.folder_unconfirmed?(state, session_id) or
             (not stale_folder? and EditorState.has_pending_folder_resync?(state, session_id)))

      nil ->
        false
    end
  end

  @spec result_committed_canonical(watched_result()) :: String.t() | nil
  defp result_committed_canonical({:ok, canonical, _created?, _mf?}), do: canonical
  defp result_committed_canonical({:committed_with_error, canonical, _reason}), do: canonical
  defp result_committed_canonical(_other), do: nil

  @spec record_resolved_resync_outcome(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          WorkingFolder.t() | nil,
          boolean(),
          boolean(),
          watched_result()
        ) :: EditorState.t()
  defp record_resolved_resync_outcome(
         state,
         session_id,
         retired_ref,
         _target_path,
         _watch_source,
         _stale_folder?,
         false,
         {:timeout_unmoved, timeout_target}
       ) do
    record_timeout_unmoved_resync(state, session_id, retired_ref, timeout_target)
  end

  defp record_resolved_resync_outcome(
         state,
         session_id,
         retired_ref,
         target_path,
         watch_source,
         stale_folder?,
         published?,
         watch_result
       ) do
    canonical = result_committed_canonical(watch_result)

    if not published? and is_binary(canonical) and
         (EditorState.folder_unconfirmed?(state, session_id) or
            (not stale_folder? and conversation_project_root(state, session_id) != canonical)) do
      record_awaiting_folder_outcome(state, session_id, retired_ref, watch_result)
    else
      state = EditorState.put_pending_folder_resync(state, session_id, :folder_only)

      if published?,
        do: state,
        else:
          publish_watched_scratch_outcome(
            state,
            session_id,
            target_path,
            watch_source,
            stale_folder?,
            watch_result
          )
    end
  end

  @spec record_timeout_unmoved_resync(EditorState.t(), String.t(), reference(), String.t()) ::
          EditorState.t()
  defp record_timeout_unmoved_resync(state, session_id, ref, target_path) do
    existing_resync = Map.get(state.agent_connection.pending_folder_resyncs, session_id)

    if can_claim_pending_resync?(existing_resync, ref) do
      state =
        state
        |> spill_early_exit_scratch_check(session_id, ref, target_path, :unmoved)
        |> EditorState.put_pending_folder_resync(
          session_id,
          {:timeout_pending, ref, target_path, true}
        )

      message = timeout_waiting_message(state, session_id, target_path)

      state
      |> NoticeWorkflow.publish(message)
      |> NoticeWorkflow.publish_failure(message, [], id: unresolved_failure_id(session_id, ref))
      |> MingaEditor.schedule_render(16)
    else
      display = Project.collapse_home(target_path)

      message =
        if EditorState.scratch_transferred?(state, session_id) do
          "Move to #{display} timed out before transferring scratch files (chat folder could not be confirmed)."
        else
          "Move to #{display} timed out before moving scratch files (chat folder could not be confirmed); scratch files were not moved."
        end

      state
      |> NoticeWorkflow.publish(message)
      |> NoticeWorkflow.publish_failure(message)
      |> MingaEditor.schedule_render(16)
    end
  end

  @spec can_claim_pending_resync?(term(), reference()) :: boolean()
  defp can_claim_pending_resync?(nil, _ref), do: true
  defp can_claim_pending_resync?(:folder_only, _ref), do: true
  defp can_claim_pending_resync?({:retired_executing, ref, _t, _mf}, ref), do: true
  defp can_claim_pending_resync?({:timeout_pending, ref, _t, _mf}, ref), do: true
  defp can_claim_pending_resync?(_other, _ref), do: false

  @spec record_awaiting_folder_outcome(
          EditorState.t(),
          String.t(),
          reference(),
          {:ok, String.t(), boolean(), boolean()} | {:committed_with_error, String.t(), term()}
        ) :: EditorState.t()
  defp record_awaiting_folder_outcome(
         state,
         session_id,
         ref,
         {:ok, canonical, created?, move_files?}
       ) do
    existing = Map.get(state.agent_connection.pending_folder_resyncs, session_id)

    if can_claim_pending_resync?(existing, ref) do
      display = Project.collapse_home(canonical)

      message =
        if move_files?,
          do: "Moved scratch files to #{display}; chat folder is still unconfirmed.",
          else: "Move worker finished for #{display}; chat folder is still unconfirmed."

      state
      |> EditorState.put_pending_folder_resync(
        session_id,
        {:awaiting_folder, ref, canonical, {:ok, created?, move_files?}}
      )
      |> NoticeWorkflow.publish(message)
      |> NoticeWorkflow.publish_failure(message, [], id: unresolved_failure_id(session_id, ref))
      |> MingaEditor.schedule_render(16)
    else
      state
      |> publish_unconfirmed_awaiting_outcome(canonical, {:ok, created?, move_files?})
      |> MingaEditor.schedule_render(16)
    end
  end

  defp record_awaiting_folder_outcome(
         state,
         session_id,
         ref,
         {:committed_with_error, canonical, reason}
       ) do
    existing = Map.get(state.agent_connection.pending_folder_resyncs, session_id)

    if can_claim_pending_resync?(existing, ref) do
      message = pending_post_commit_error(canonical, reason)

      state
      |> EditorState.put_pending_folder_resync(
        session_id,
        {:awaiting_folder, ref, canonical, {:committed_with_error, reason}}
      )
      |> NoticeWorkflow.publish(message)
      |> NoticeWorkflow.publish_failure(message, [], id: unresolved_failure_id(session_id, ref))
      |> MingaEditor.schedule_render(16)
    else
      state
      |> publish_unconfirmed_awaiting_outcome(canonical, {:committed_with_error, reason})
      |> MingaEditor.schedule_render(16)
    end
  end

  @spec resolve_awaiting_folder_outcome(EditorState.t(), String.t(), term(), boolean()) ::
          EditorState.t()
  defp resolve_awaiting_folder_outcome(
         state,
         session_id,
         {:awaiting_folder, ref, canonical, outcome},
         true
       ) do
    state = retire_unresolved_failure(state, session_id, ref)
    recorded = conversation_project_root(state, session_id)

    state =
      case outcome do
        {:ok, created?, move_files?} ->
          message =
            if recorded == canonical,
              do: success_message(canonical, created?, move_files?),
              else: stale_watch_success_message(canonical, recorded, move_files?)

          NoticeWorkflow.publish(state, message)

        {:committed_with_error, reason} ->
          message =
            if recorded == canonical,
              do: format_post_commit_error(canonical, reason),
              else: stale_post_commit_error(canonical, recorded, reason)

          state
          |> NoticeWorkflow.publish(message)
          |> NoticeWorkflow.publish_failure(message)
      end

    state
    |> EditorState.prune_attempt_seq_if_unused(ref)
    |> MingaEditor.schedule_render(16)
  end

  defp resolve_awaiting_folder_outcome(
         state,
         session_id,
         {:awaiting_folder, ref, canonical, outcome},
         false
       ) do
    state
    |> retire_unresolved_failure(session_id, ref)
    |> EditorState.prune_attempt_seq_if_unused(ref)
    |> publish_unconfirmed_awaiting_outcome(canonical, outcome)
    |> MingaEditor.schedule_render(16)
  end

  defp resolve_awaiting_folder_outcome(state, _session_id, _other, _confirmed?), do: state

  @spec publish_unconfirmed_awaiting_outcome(EditorState.t(), String.t(), term()) ::
          EditorState.t()
  defp publish_unconfirmed_awaiting_outcome(state, canonical, {:ok, _created?, true}) do
    display = Project.collapse_home(canonical)
    message = "Moved scratch files to #{display}, but chat folder could not be confirmed."

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
  end

  defp publish_unconfirmed_awaiting_outcome(state, canonical, {:ok, _created?, false}) do
    display = Project.collapse_home(canonical)
    message = "Could not confirm whether chat moved to #{display}."

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
  end

  defp publish_unconfirmed_awaiting_outcome(state, canonical, {:committed_with_error, reason}) do
    message = unconfirmed_post_commit_error(canonical, reason)

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
  end

  @spec resolve_displaced_resync(EditorState.t(), String.t(), term()) :: EditorState.t()
  defp resolve_displaced_resync(
         state,
         session_id,
         {:awaiting_folder, ref, canonical, {:committed_with_error, reason}}
       ) do
    recorded = conversation_project_root(state, session_id)
    message = stale_post_commit_error(canonical, recorded, reason)

    state
    |> retire_unresolved_failure(session_id, ref)
    |> EditorState.prune_attempt_seq_if_unused(ref)
    |> NoticeWorkflow.publish_failure(message)
  end

  defp resolve_displaced_resync(
         state,
         session_id,
         {:awaiting_folder, ref, canonical, {:ok, _created?, true}}
       ) do
    recorded = conversation_project_root(state, session_id)

    state =
      state
      |> retire_unresolved_failure(session_id, ref)
      |> EditorState.prune_attempt_seq_if_unused(ref)

    if recorded != canonical do
      NoticeWorkflow.publish(state, stale_watch_success_message(canonical, recorded, true))
    else
      state
    end
  end

  defp resolve_displaced_resync(state, session_id, {:awaiting_folder, ref, _canon, _outcome}) do
    state
    |> retire_unresolved_failure(session_id, ref)
    |> EditorState.prune_attempt_seq_if_unused(ref)
  end

  defp resolve_displaced_resync(state, session_id, {:timeout_pending, ref, target, _mf?}) do
    recorded = conversation_project_root(state, session_id)

    state =
      state
      |> retire_unresolved_failure(session_id, ref)
      |> EditorState.prune_attempt_seq_if_unused(ref)

    if EditorState.scratch_transferred?(state, session_id) or
         (is_binary(recorded) and not same_canonical_target?(recorded, target)) do
      clear_matching_early_exit_check(state, session_id, ref)
    else
      state
    end
  end

  defp resolve_displaced_resync(state, session_id, displaced) do
    state
    |> retire_unresolved_resync_failure(session_id, displaced)
    |> prune_stopped_refs(displaced, nil)
  end

  @spec settle_retained_on_move_success(
          EditorState.t(),
          String.t(),
          WorkingFolder.t(),
          term()
        ) :: EditorState.t()
  defp settle_retained_on_move_success(
         state,
         _session_id,
         _folder,
         {:retired_executing, _r, _t, _mf?}
       ),
       do: state

  defp settle_retained_on_move_success(state, session_id, folder, _displaced) do
    if EditorState.has_restart_pending_project_move?(state, session_id) do
      state
    else
      state
      |> resolve_retained_for_confirmed_folder(session_id, folder)
      |> maybe_resolve_unmatched_early_exit_check(session_id, folder)
    end
  end

  @spec reconcile_restart_folder_with_seq(
          EditorState.t(),
          String.t(),
          WorkingFolder.t() | nil,
          boolean(),
          boolean(),
          {:ref, reference()} | {:seq, pos_integer()}
        ) :: EditorState.t()
  defp reconcile_restart_folder_with_seq(
         state,
         _session_id,
         _committed,
         false,
         _activate?,
         _seq_source
       ),
       do: state

  defp reconcile_restart_folder_with_seq(
         state,
         session_id,
         committed,
         true,
         activate?,
         seq_source
       ) do
    previous_root = conversation_project_root(state, session_id)
    committed_path = committed_project_path(committed)

    state =
      state
      |> EditorState.confirm_session_folder(session_id)
      |> retire_confirmed_chat_only_watches_for_folder(session_id, committed)
      |> reconcile_committed_folder(session_id, committed, activate_if_active?: activate?)

    cond do
      match?({:ref, _}, seq_source) and
          (previous_root != committed_path or committed_path != nil) ->
        {:ref, ref} = seq_source
        EditorState.record_confirmed_folder_seq_for_ref(state, session_id, ref)

      not is_nil(committed) and (previous_root != committed_path or committed_path != nil) ->
        {:seq, seq} = seq_source
        EditorState.record_confirmed_folder_seq(state, session_id, seq)

      true ->
        state
    end
  end

  @spec pop_resolved_watch(EditorState.t(), reference()) ::
          {:none | :pending | {:resolved, safe_execute_result(), boolean()}, EditorState.t()}
  defp pop_resolved_watch(state, ref) do
    case EditorState.fetch_scratch_transfer_watch(state, ref) do
      {:ok, {_id, _mon, _src, _target, :pending}} ->
        {:pending, state}

      {:ok, {_id, _mon, _src, _target, {:resolved, result, published?}}} ->
        {_popped, state} = EditorState.pop_scratch_transfer_watch(state, ref)
        {{:resolved, result, published?}, state}

      :error ->
        {:none, state}
    end
  end

  @spec apply_retired_restart_outcome(
          EditorState.t(),
          String.t(),
          pid(),
          {String.t(), String.t() | nil, boolean()},
          {boolean(), boolean(), boolean(), boolean()},
          :none | :pending | {:resolved, safe_execute_result(), boolean()}
        ) :: EditorState.t()
  defp apply_retired_restart_outcome(
         state,
         session_id,
         live_session,
         {target_path, committed_target, _move_files?},
         {true, folder_fresh?, _early_reported?, stale_folder?},
         {:resolved, watch_result, published?}
       ) do
    state
    |> maybe_publish_resolved_watch(
      session_id,
      target_path,
      committed_target,
      {folder_fresh?, stale_folder?},
      watch_result,
      published?
    )
    |> run_pending_for_session(session_id, live_session)
  end

  defp apply_retired_restart_outcome(
         state,
         session_id,
         live_session,
         {_target_path, committed_target, true},
         {true, true, false, _stale?},
         :none
       ) do
    state
    |> maybe_publish_early_exit_unmoved_scratch(committed_target)
    |> run_pending_for_session(session_id, live_session)
  end

  defp apply_retired_restart_outcome(
         state,
         session_id,
         live_session,
         _targets,
         {true, _folder_fresh?, _early_reported?, _stale?},
         _watch_status
       ) do
    run_pending_for_session(state, session_id, live_session)
  end

  defp apply_retired_restart_outcome(
         state,
         _session_id,
         _live_session,
         _targets,
         {false, false, _early_reported?, _stale?},
         {:resolved, _watch_result, true}
       ) do
    state
  end

  defp apply_retired_restart_outcome(
         state,
         session_id,
         _live_session,
         {target_path, _committed_target, _move_files?},
         {false, false, _early_reported?, stale_folder?},
         {:resolved, watch_result, false}
       ) do
    publish_watched_scratch_outcome(
      state,
      session_id,
      target_path,
      nil,
      stale_folder?,
      watch_result
    )
  end

  defp apply_retired_restart_outcome(
         state,
         _session_id,
         _live_session,
         _targets,
         {false, false, _early_reported?, _stale?},
         _watch_status
       ) do
    state
  end

  defp apply_retired_restart_outcome(
         state,
         _session_id,
         _live_session,
         _targets,
         {false, true, _early_reported?, _stale?},
         {:resolved, _watch_result, true}
       ) do
    state
  end

  defp apply_retired_restart_outcome(
         state,
         session_id,
         _live_session,
         {target_path, committed_target, _move_files?},
         {false, true, _early_reported?, stale_folder?},
         {:resolved, watch_result, false}
       ) do
    publish_reconciled_with_watch_result(
      state,
      session_id,
      target_path,
      committed_target,
      stale_folder?,
      watch_result
    )
  end

  defp apply_retired_restart_outcome(
         state,
         _session_id,
         _live_session,
         {target_path, committed_target, true},
         {false, true, _early_reported?, _stale?},
         :pending
       ) do
    if is_binary(committed_target) do
      NoticeWorkflow.publish(
        state,
        "Moved chat to #{Project.collapse_home(committed_target)}; scratch file transfer is still pending confirmation."
      )
    else
      NoticeWorkflow.publish(
        state,
        "Move to #{Project.collapse_home(target_path)} was interrupted when the chat session restarted; scratch file transfer is still pending confirmation."
      )
    end
  end

  defp apply_retired_restart_outcome(
         state,
         _session_id,
         _live_session,
         {_target_path, _committed_target, _move_files?},
         {false, true, true, _stale?},
         :none
       ) do
    state
  end

  defp apply_retired_restart_outcome(
         state,
         _session_id,
         _live_session,
         {target_path, committed_target, true},
         {false, true, false, _stale?},
         :none
       ) do
    if is_binary(committed_target) do
      publish_early_exit_scratch_notice(state, committed_target, :unconfirmed)
    else
      NoticeWorkflow.publish(
        state,
        "Move to #{Project.collapse_home(target_path)} was interrupted when the chat session restarted."
      )
    end
  end

  defp apply_retired_restart_outcome(
         state,
         _session_id,
         _live_session,
         {target_path, committed_target, _move_files?},
         {false, true, _early_reported?, _stale?},
         _watch_status
       ) do
    if is_binary(committed_target) do
      NoticeWorkflow.publish(state, "Moved chat to #{Project.collapse_home(committed_target)}.")
    else
      NoticeWorkflow.publish(
        state,
        "Move to #{Project.collapse_home(target_path)} was interrupted when the chat session restarted."
      )
    end
  end

  @spec maybe_report_early_exit_folder_match(EditorState.t(), String.t(), WorkingFolder.t()) ::
          EditorState.t()
  defp maybe_report_early_exit_folder_match(state, session_id, folder) do
    with {early_ref, early_target, kind} <-
           Map.get(state.agent_connection.early_exit_scratch_checks, session_id),
         committed_target when is_binary(committed_target) <-
           committed_target_if_moved(folder, early_target) do
      handle_matching_early_exit_folder(state, session_id, early_ref, committed_target, kind)
    else
      _other -> state
    end
  end

  @spec handle_matching_early_exit_folder(
          EditorState.t(),
          String.t(),
          reference(),
          String.t(),
          :unmoved | :unconfirmed
        ) :: EditorState.t()
  defp handle_matching_early_exit_folder(state, session_id, early_ref, committed_target, kind) do
    if newer_in_flight_move_to?(state, session_id, early_ref, committed_target) do
      state
    else
      {_popped, state} = EditorState.pop_early_exit_scratch_check(state, session_id)

      state
      |> retire_unresolved_failure(session_id, early_ref)
      |> EditorState.prune_attempt_seq_if_unused(early_ref)
      |> publish_matched_early_or_transferred_notice(session_id, committed_target, kind)
    end
  end

  @spec publish_matched_early_or_transferred_notice(
          EditorState.t(),
          String.t(),
          String.t(),
          :unmoved | :unconfirmed
        ) :: EditorState.t()
  defp publish_matched_early_or_transferred_notice(state, session_id, committed_target, :unmoved) do
    if EditorState.scratch_transferred?(state, session_id) do
      NoticeWorkflow.publish(
        state,
        timeout_unmoved_rollback_message(state, session_id, committed_target)
      )
    else
      publish_early_exit_scratch_notice(state, committed_target, :unmoved)
    end
  end

  defp publish_matched_early_or_transferred_notice(state, _session_id, committed_target, kind),
    do: publish_early_exit_scratch_notice(state, committed_target, kind)

  @spec maybe_clear_stale_early_exit_scratch_check(
          EditorState.t(),
          String.t(),
          reference() | nil,
          String.t() | nil,
          boolean()
        ) :: EditorState.t()
  defp maybe_clear_stale_early_exit_scratch_check(
         state,
         session_id,
         ref,
         committed_path,
         true
       ) do
    previous_early = Map.get(state.agent_connection.early_exit_scratch_checks, session_id)

    next_state =
      EditorState.clear_stale_early_exit_scratch_check(state, session_id, ref, committed_path)

    {matched_retained, next_state} =
      EditorState.pop_stale_retained_early_exit_scratch_checks(
        next_state,
        session_id,
        ref,
        committed_path
      )

    {matched_timeouts, next_state} =
      EditorState.pop_stale_retained_timeout_resyncs(
        next_state,
        session_id,
        ref,
        committed_path
      )

    next_state =
      Enum.reduce(matched_retained ++ matched_timeouts, next_state, fn {r, _t, _extra}, acc ->
        acc
        |> retire_unresolved_failure(session_id, r)
        |> EditorState.prune_attempt_seq_if_unused(r)
      end)

    if previous_early != nil and
         Map.get(next_state.agent_connection.early_exit_scratch_checks, session_id) == nil do
      {prev_ref, _t, _k} = previous_early

      next_state
      |> retire_unresolved_early_failure(session_id, previous_early)
      |> EditorState.prune_attempt_seq_if_unused(prev_ref)
    else
      next_state
    end
  end

  defp maybe_clear_stale_early_exit_scratch_check(
         state,
         _session_id,
         _ref,
         _committed_path,
         false
       ),
       do: state

  @spec resolve_folder_with_retained_checks(EditorState.t(), String.t(), WorkingFolder.t()) ::
          EditorState.t()
  defp resolve_folder_with_retained_checks(state, session_id, folder) do
    {matched, unmatched, state} = take_partitioned_retained_checks(state, session_id, folder)

    state
    |> apply_unmatched_retained_checks(session_id, unmatched, folder)
    |> maybe_report_early_exit_folder_match(session_id, folder)
    |> maybe_resolve_pending_folder_resync(session_id, folder)
    |> maybe_resolve_unmatched_early_exit_check(session_id, folder)
    |> apply_matched_retained_checks(session_id, matched)
  end

  @spec maybe_resolve_unmatched_early_exit_check(
          EditorState.t(),
          String.t(),
          WorkingFolder.t()
        ) :: EditorState.t()
  defp maybe_resolve_unmatched_early_exit_check(state, session_id, folder) do
    with false <- EditorState.has_restart_pending_project_move?(state, session_id),
         false <- EditorState.has_restart_reconcile_in_flight?(state, session_id),
         {early_ref, early_target, kind} <-
           Map.get(state.agent_connection.early_exit_scratch_checks, session_id),
         nil <- committed_target_if_moved(folder, early_target),
         false <- newer_in_flight_move_to?(state, session_id, early_ref, early_target) do
      {_popped, next_state} = EditorState.pop_early_exit_scratch_check(state, session_id)

      next_state
      |> retire_unresolved_failure(session_id, early_ref)
      |> EditorState.prune_attempt_seq_if_unused(early_ref)
      |> publish_unmatched_retained_notice(session_id, early_target, folder, {:early, kind})
    else
      _other -> state
    end
  end

  @spec resolve_retained_for_confirmed_folder(EditorState.t(), String.t(), WorkingFolder.t()) ::
          EditorState.t()
  defp resolve_retained_for_confirmed_folder(state, session_id, folder) do
    {matched, unmatched, state} = take_partitioned_retained_checks(state, session_id, folder)

    state
    |> apply_unmatched_retained_checks(session_id, unmatched, folder)
    |> apply_matched_retained_checks(session_id, matched)
  end

  @spec take_partitioned_retained_checks(EditorState.t(), String.t(), WorkingFolder.t()) ::
          {[{reference(), String.t(), term()}], [{reference(), String.t(), term()}],
           EditorState.t()}
  defp take_partitioned_retained_checks(state, session_id, folder) do
    {retained_early, state} =
      EditorState.pop_retained_early_exit_scratch_checks(state, session_id)

    {retained_timeouts, state} = EditorState.pop_retained_timeout_resyncs(state, session_id)

    {keep_early, consume_early} =
      Enum.split_with(retained_early, fn {r, t, _k} ->
        keep_retained_for_in_flight?(state, session_id, folder, r, t)
      end)

    {keep_timeouts, consume_timeouts} =
      Enum.split_with(retained_timeouts, fn {r, t, _mf?} ->
        keep_retained_for_in_flight?(state, session_id, folder, r, t)
      end)

    state =
      keep_early
      |> Enum.reduce(state, &EditorState.retain_early_exit_scratch_check(&2, session_id, &1))
      |> then(fn acc ->
        Enum.reduce(keep_timeouts, acc, &EditorState.retain_timeout_resync(&2, session_id, &1))
      end)

    early_refs = MapSet.new(consume_early, &elem(&1, 0))
    timeout_refs = MapSet.new(consume_timeouts, &elem(&1, 0))

    combined =
      Enum.map(consume_early, fn
        {r, t, :unconfirmed} ->
          {r, t, {:early, :unconfirmed}}

        {r, t, :unmoved} ->
          tag = if MapSet.member?(timeout_refs, r), do: {:timeout, true}, else: {:early, :unmoved}
          {r, t, tag}
      end) ++
        Enum.flat_map(consume_timeouts, fn {r, t, mf?} ->
          if MapSet.member?(early_refs, r), do: [], else: [{r, t, {:timeout, mf?}}]
        end)

    {matched, unmatched} =
      Enum.reduce(combined, {[], []}, fn {r, t, tag}, {m_acc, u_acc} ->
        case committed_target_if_moved(folder, t) do
          committed when is_binary(committed) -> {[{r, committed, tag} | m_acc], u_acc}
          nil -> {m_acc, [{r, t, tag} | u_acc]}
        end
      end)

    {Enum.reverse(matched), Enum.reverse(unmatched), state}
  end

  @spec keep_retained_for_in_flight?(
          EditorState.t(),
          String.t(),
          WorkingFolder.t(),
          reference(),
          String.t()
        ) :: boolean()
  defp keep_retained_for_in_flight?(state, session_id, folder, ref, target_path) do
    case committed_target_if_moved(folder, target_path) do
      committed when is_binary(committed) ->
        newer_in_flight_move_to?(state, session_id, ref, committed)

      nil ->
        false
    end
  end

  @spec apply_unmatched_retained_checks(
          EditorState.t(),
          String.t(),
          [{reference(), String.t(), term()}],
          WorkingFolder.t()
        ) :: EditorState.t()
  defp apply_unmatched_retained_checks(state, session_id, unmatched, folder) do
    Enum.reduce(unmatched, state, fn {r, target, tag}, acc ->
      acc =
        acc
        |> retire_unresolved_failure(session_id, r)
        |> EditorState.prune_attempt_seq_if_unused(r)

      publish_unmatched_retained_notice(acc, session_id, target, folder, tag)
    end)
  end

  @spec publish_unmatched_retained_notice(
          EditorState.t(),
          String.t(),
          String.t(),
          WorkingFolder.t(),
          term()
        ) :: EditorState.t()
  defp publish_unmatched_retained_notice(
         state,
         _session_id,
         target,
         folder,
         {:early, :unconfirmed}
       ) do
    display = Project.collapse_home(target)
    location = folder_location_display(folder)

    NoticeWorkflow.publish(
      state,
      "Could not confirm whether scratch files moved to #{display}; chat remains in #{location}."
    )
  end

  defp publish_unmatched_retained_notice(state, session_id, target, folder, {:early, :unmoved}) do
    display = Project.collapse_home(target)
    location = folder_location_display(folder)

    message =
      if EditorState.scratch_transferred?(state, session_id) do
        "Move to #{display} was interrupted before moving scratch files; chat remains in #{location}."
      else
        "Move to #{display} was interrupted before moving scratch files; chat remains in #{location} and scratch files remain in Scratch."
      end

    NoticeWorkflow.publish(state, message)
  end

  defp publish_unmatched_retained_notice(state, _session_id, target, folder, {:timeout, false}) do
    display = Project.collapse_home(target)
    location = folder_location_display(folder)
    NoticeWorkflow.publish(state, "Move to #{display} timed out; chat remains in #{location}.")
  end

  defp publish_unmatched_retained_notice(state, session_id, target, folder, _timeout_tag) do
    NoticeWorkflow.publish(state, timeout_rollback_message(state, session_id, target, folder))
  end

  @spec folder_location_display(WorkingFolder.t()) :: String.t()
  defp folder_location_display({kind, path})
       when kind in [:project, :folder] and is_binary(path),
       do: Project.collapse_home(path)

  defp folder_location_display(_other), do: "Scratch"

  @spec apply_matched_retained_checks(
          EditorState.t(),
          String.t(),
          [{reference(), String.t(), term()}]
        ) :: EditorState.t()
  defp apply_matched_retained_checks(state, session_id, matched) do
    Enum.reduce(matched, state, fn {r, target, tag}, acc ->
      acc =
        acc
        |> retire_unresolved_failure(session_id, r)
        |> EditorState.prune_attempt_seq_if_unused(r)

      case tag do
        {:early, k} ->
          publish_matched_early_or_transferred_notice(acc, session_id, target, k)

        {:timeout, true} ->
          publish_matched_early_or_transferred_notice(acc, session_id, target, :unmoved)

        {:timeout, false} ->
          NoticeWorkflow.publish(acc, "Moved chat to #{Project.collapse_home(target)}.")
      end
    end)
  end

  @spec newer_in_flight_move_to?(EditorState.t(), String.t(), reference(), String.t()) ::
          boolean()
  defp newer_in_flight_move_to?(state, session_id, early_ref, committed_target) do
    case Map.get(state.agent_connection.in_flight_project_moves, session_id) do
      {active_ref, _pid, _mon, _src, active_target, move_files?, _phase}
      when active_ref != early_ref ->
        (move_files? or EditorState.scratch_transferred?(state, session_id)) and
          committed_target_if_moved(WorkingFolder.at(committed_target), active_target) != nil

      _other ->
        false
    end
  end

  @spec settle_deferred_checks_on_folder(
          EditorState.t(),
          String.t(),
          WorkingFolder.t() | nil
        ) :: EditorState.t()
  defp settle_deferred_checks_on_folder(state, session_id, folder) do
    if not EditorState.folder_unconfirmed?(state, session_id) and
         not EditorState.has_restart_pending_project_move?(state, session_id) and
         concrete_working_folder?(folder) do
      resolve_folder_with_retained_checks(state, session_id, folder)
    else
      state
    end
  end

  @spec settle_deferred_checks_after_error(EditorState.t(), String.t(), String.t() | nil) ::
          EditorState.t()
  defp settle_deferred_checks_after_error(state, session_id, target_path) do
    recorded = conversation_project_root(state, session_id)

    matches_target? =
      is_binary(recorded) and
        (is_nil(target_path) or same_canonical_target?(recorded, target_path))

    if not EditorState.folder_unconfirmed?(state, session_id) and
         not EditorState.has_restart_pending_project_move?(state, session_id) and
         matches_target? do
      resolve_folder_with_retained_checks(state, session_id, {:project, recorded})
    else
      state
    end
  end

  @spec maybe_reconcile_early_exit_scratch(
          EditorState.t(),
          String.t(),
          {reference(), String.t(), :unmoved | :unconfirmed} | nil,
          WorkingFolder.t() | nil,
          boolean()
        ) :: {EditorState.t(), reference() | nil}
  defp maybe_reconcile_early_exit_scratch(
         state,
         session_id,
         {early_ref, early_target, kind},
         committed,
         folder_fresh?
       ) do
    case committed_target_if_moved(committed, early_target) do
      committed_target when is_binary(committed_target) ->
        recorded = conversation_project_root(state, session_id)

        notice_state =
          if folder_fresh? or
               (not EditorState.folder_unconfirmed?(state, session_id) and
                  recorded == committed_target) do
            publish_matched_early_or_transferred_notice(state, session_id, committed_target, kind)
          else
            publish_stale_early_exit_scratch_notice(
              state,
              session_id,
              committed_target,
              recorded,
              kind
            )
          end

        {notice_state, early_ref}

      nil ->
        {state, nil}
    end
  end

  defp maybe_reconcile_early_exit_scratch(state, _session_id, nil, _committed, _folder_fresh?),
    do: {state, nil}

  @spec maybe_publish_early_exit_unmoved_scratch(EditorState.t(), String.t() | nil) ::
          EditorState.t()
  defp maybe_publish_early_exit_unmoved_scratch(state, committed_target)
       when is_binary(committed_target),
       do: publish_early_exit_scratch_notice(state, committed_target, :unconfirmed)

  defp maybe_publish_early_exit_unmoved_scratch(state, _other), do: state

  @spec publish_stale_early_exit_scratch_notice(
          EditorState.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          :unmoved | :unconfirmed
        ) :: EditorState.t()
  defp publish_stale_early_exit_scratch_notice(
         state,
         session_id,
         earlier_target,
         recorded,
         :unmoved
       ) do
    display = Project.collapse_home(earlier_target)
    recorded_display = recorded_location_display(recorded)

    message =
      if EditorState.scratch_transferred?(state, session_id) do
        "Earlier move attempt to #{display} completed before restart without transferring scratch files; chat remains in #{recorded_display}."
      else
        "Earlier move attempt to #{display} completed before restart, but scratch files were not moved and remain in Scratch; chat remains in #{recorded_display}."
      end

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
  end

  defp publish_stale_early_exit_scratch_notice(
         state,
         _session_id,
         earlier_target,
         recorded,
         :unconfirmed
       ) do
    display = Project.collapse_home(earlier_target)
    recorded_display = recorded_location_display(recorded)

    message =
      "Earlier move attempt to #{display} completed before restart, but scratch file transfer could not be confirmed after the chat session restarted; chat remains in #{recorded_display}."

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
  end

  @spec unconfirmed_folder_timeout_message(EditorState.t(), String.t(), String.t()) :: String.t()
  defp unconfirmed_folder_timeout_message(state, session_id, committed_target) do
    display = Project.collapse_home(committed_target)

    if EditorState.scratch_transferred?(state, session_id) do
      "Earlier move attempt to #{display} completed before restart without transferring scratch files; chat folder is still unconfirmed."
    else
      "Earlier move attempt to #{display} completed before restart, but scratch files were not moved and remain in Scratch; chat folder is still unconfirmed."
    end
  end

  @spec publish_early_exit_scratch_notice(
          EditorState.t(),
          String.t(),
          :unmoved | :unconfirmed
        ) :: EditorState.t()
  defp publish_early_exit_scratch_notice(state, committed_target, :unmoved) do
    display = Project.collapse_home(committed_target)

    message =
      "Moved chat to #{display}, but scratch files were not moved and remain in Scratch."

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
  end

  defp publish_early_exit_scratch_notice(state, committed_target, :unconfirmed) do
    display = Project.collapse_home(committed_target)

    message =
      "Moved chat to #{display}, but scratch file transfer could not be confirmed after the chat session restarted."

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
  end

  @spec publish_reconciled_with_watch_result(
          EditorState.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          boolean(),
          safe_execute_result()
        ) :: EditorState.t()
  defp publish_reconciled_with_watch_result(
         state,
         session_id,
         _target_path,
         committed_target,
         stale_folder?,
         {:timeout_unmoved, timeout_target}
       ) do
    if is_binary(committed_target) do
      recorded = conversation_project_root(state, session_id)

      cond do
        EditorState.folder_unconfirmed?(state, session_id) ->
          message = unconfirmed_folder_timeout_message(state, session_id, committed_target)

          state
          |> NoticeWorkflow.publish(message)
          |> NoticeWorkflow.publish_failure(message)

        not stale_folder? and recorded == committed_target ->
          publish_same_target_timeout_unmoved_notice(
            state,
            session_id,
            timeout_target,
            committed_target
          )

        stale_folder? and is_binary(recorded) and
          same_canonical_target?(recorded, committed_target) and
            EditorState.scratch_transferred?(state, session_id) ->
          state

        true ->
          publish_stale_early_exit_scratch_notice(
            state,
            session_id,
            committed_target,
            recorded,
            :unmoved
          )
      end
    else
      NoticeWorkflow.publish(
        state,
        timeout_unmoved_rollback_message(state, session_id, timeout_target)
      )
    end
  end

  defp publish_reconciled_with_watch_result(
         state,
         session_id,
         _target_path,
         _committed_target,
         stale_folder?,
         {:ok, canonical, created?, move_files?}
       ) do
    state = maybe_mark_scratch_transferred(state, session_id, move_files?)
    recorded = conversation_project_root(state, session_id)

    message =
      if not stale_folder? and not EditorState.folder_unconfirmed?(state, session_id) and
           recorded == canonical do
        success_message(canonical, created?, move_files?)
      else
        stale_watch_success_message(canonical, recorded, move_files?)
      end

    NoticeWorkflow.publish(state, message)
  end

  defp publish_reconciled_with_watch_result(
         state,
         session_id,
         _target_path,
         _committed_target,
         stale_folder?,
         {:committed_with_error, canonical, reason}
       ) do
    message = watched_post_commit_message(state, session_id, canonical, stale_folder?, reason)

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
  end

  defp publish_reconciled_with_watch_result(
         state,
         session_id,
         target_path,
         committed_target,
         stale_folder?,
         {:error_with_folder, _folder, reason}
       ) do
    publish_reconciled_watch_failure(
      state,
      session_id,
      target_path,
      committed_target,
      stale_folder?,
      reason
    )
  end

  defp publish_reconciled_with_watch_result(
         state,
         session_id,
         target_path,
         committed_target,
         stale_folder?,
         {:error, reason}
       ) do
    publish_reconciled_watch_failure(
      state,
      session_id,
      target_path,
      committed_target,
      stale_folder?,
      reason
    )
  end

  defp publish_reconciled_with_watch_result(
         state,
         _session_id,
         target_path,
         committed_target,
         _stale_folder?,
         _other
       ) do
    if is_binary(committed_target) do
      NoticeWorkflow.publish(state, "Moved chat to #{Project.collapse_home(committed_target)}.")
    else
      NoticeWorkflow.publish(
        state,
        "Move to #{Project.collapse_home(target_path)} was interrupted when the chat session restarted."
      )
    end
  end

  @spec publish_reconciled_watch_failure(
          EditorState.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          boolean(),
          move_error()
        ) :: EditorState.t()
  defp publish_reconciled_watch_failure(
         state,
         session_id,
         target_path,
         committed_target,
         stale_folder?,
         reason
       ) do
    message =
      if is_binary(committed_target) do
        watched_post_commit_message(state, session_id, committed_target, stale_folder?, reason)
      else
        "Move to #{Project.collapse_home(target_path)} was interrupted when the chat session restarted: #{format_error(reason)}"
      end

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
  end

  @spec maybe_publish_resolved_watch(
          EditorState.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          {boolean(), boolean()},
          safe_execute_result(),
          boolean()
        ) :: EditorState.t()
  defp maybe_publish_resolved_watch(
         state,
         _session_id,
         _target,
         _committed,
         _flags,
         _watch_result,
         true
       ),
       do: state

  defp maybe_publish_resolved_watch(
         state,
         session_id,
         target_path,
         committed_target,
         {true, stale_folder?},
         watch_result,
         false
       ),
       do:
         publish_reconciled_with_watch_result(
           state,
           session_id,
           target_path,
           committed_target,
           stale_folder?,
           watch_result
         )

  defp maybe_publish_resolved_watch(
         state,
         session_id,
         target_path,
         _committed_target,
         {false, stale_folder?},
         watch_result,
         false
       ),
       do:
         publish_watched_scratch_outcome(
           state,
           session_id,
           target_path,
           nil,
           stale_folder?,
           watch_result
         )

  @spec reconcile_restarted_interrupted_prepare(
          EditorState.t(),
          String.t(),
          pid(),
          String.t(),
          WorkingFolder.t() | nil,
          {boolean(), pos_integer(), term()}
        ) :: EditorState.t()
  defp reconcile_restarted_interrupted_prepare(
         state,
         session_id,
         live_session,
         target_path,
         committed,
         {folder_fresh?, reconcile_seq, resync_entry}
       ) do
    pending? = Map.has_key?(pending_tool_moves(state), session_id)

    state =
      state
      |> reconcile_restart_folder_with_seq(
        session_id,
        committed,
        folder_fresh?,
        not pending?,
        {:seq, reconcile_seq}
      )
      |> resolve_awaiting_folder_outcome(session_id, resync_entry, folder_fresh?)
      |> resolve_timeout_pending_reconcile(session_id, resync_entry, committed, folder_fresh?)

    if pending? do
      state
      |> run_pending_for_session(session_id, live_session)
      |> MingaEditor.schedule_render(16)
    else
      state
      |> NoticeWorkflow.publish(
        "Move to #{Project.collapse_home(target_path)} was interrupted when the chat session restarted."
      )
      |> MingaEditor.schedule_render(16)
    end
  end

  @spec reconcile_restarted_queued(
          EditorState.t(),
          String.t(),
          pid(),
          WorkingFolder.t() | nil,
          {boolean(), pos_integer(), term()}
        ) :: EditorState.t()
  defp reconcile_restarted_queued(
         state,
         session_id,
         live_session,
         committed,
         {folder_fresh?, reconcile_seq, resync_entry}
       ) do
    pending? = Map.has_key?(pending_tool_moves(state), session_id)

    state =
      state
      |> reconcile_restart_folder_with_seq(
        session_id,
        committed,
        folder_fresh?,
        not pending? or conversation_busy?(state, session_id),
        {:seq, reconcile_seq}
      )
      |> resolve_awaiting_folder_outcome(session_id, resync_entry, folder_fresh?)
      |> resolve_timeout_pending_reconcile(session_id, resync_entry, committed, folder_fresh?)

    state
    |> run_pending_for_session(session_id, live_session)
    |> MingaEditor.schedule_render(16)
  end

  @spec resolve_timeout_pending_reconcile(
          EditorState.t(),
          String.t(),
          term(),
          WorkingFolder.t() | nil,
          boolean()
        ) :: EditorState.t()
  defp resolve_timeout_pending_reconcile(
         state,
         session_id,
         {:timeout_pending, timeout_ref, target_path, mf?},
         committed,
         true
       ) do
    settle_timeout_pending_outcome(state, session_id, timeout_ref, target_path, mf?, committed)
  end

  defp resolve_timeout_pending_reconcile(
         state,
         session_id,
         {:timeout_pending, timeout_ref, target_path, mf?},
         _committed,
         false
       ) do
    EditorState.put_pending_folder_resync(
      state,
      session_id,
      {:timeout_pending, timeout_ref, target_path, mf?}
    )
  end

  defp resolve_timeout_pending_reconcile(state, _session_id, _other, _committed, _fresh?),
    do: state

  @spec apply_prepared_event(
          EditorState.t(),
          String.t(),
          String.t(),
          origin(),
          reference(),
          non_neg_integer(),
          prepare_result()
        ) :: EditorState.t()
  defp apply_prepared_event(state, session_id, input, origin, ref, attempt_epoch, result) do
    case result do
      {:ready, source, target} ->
        execute_prepared_move(state, session_id, source, target, origin, ref, attempt_epoch)

      {:prompt_scratch_confirm, pending} ->
        pending = Map.put_new(pending, :request_id, ref)
        handle_prepared_scratch_confirm(state, session_id, pending, origin, ref, attempt_epoch)

      {:error, :session_busy} ->
        handle_busy_move(state, session_id, input, origin, ref, attempt_epoch)

      {:error, reason} ->
        state
        |> EditorState.finish_project_move(session_id, ref)
        |> sync_active_workspace_to_conversation(session_id)
        |> NoticeWorkflow.publish(format_error(reason))
        |> MingaEditor.schedule_render(16)
    end
  end

  @spec handle_prepared_scratch_confirm(
          EditorState.t(),
          String.t(),
          pending_target(),
          origin(),
          reference(),
          non_neg_integer()
        ) :: EditorState.t()
  defp handle_prepared_scratch_confirm(state, session_id, pending, origin, ref, attempt_epoch) do
    cond do
      EditorState.in_flight_project_move?(state, session_id) ->
        defer_while_in_flight(state, session_id, elem(pending.target, 1), origin, ref)

      conversation_busy?(state, session_id) ->
        handle_busy_move(state, session_id, elem(pending.target, 1), origin, ref, attempt_epoch)

      true ->
        state
        |> present_or_retain_confirm(pending, notify_if_blocked?: true)
        |> MingaEditor.schedule_render(16)
    end
  end

  @spec execute_prepared_move(
          EditorState.t(),
          String.t(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          origin(),
          reference(),
          non_neg_integer()
        ) :: EditorState.t()
  defp execute_prepared_move(state, session_id, source, target, origin, ref, attempt_epoch) do
    cond do
      EditorState.in_flight_project_move?(state, session_id) ->
        defer_while_in_flight(state, session_id, elem(target, 1), origin, ref)

      conversation_busy?(state, session_id) ->
        handle_busy_move(state, session_id, elem(target, 1), origin, ref, attempt_epoch)

      live_session = resolve_local_session(state, session_id) ->
        start_execute(state, session_id, live_session, source, target, false, origin, ref)

      true ->
        state
        |> EditorState.finish_project_move(session_id, ref)
        |> sync_active_workspace_to_conversation(session_id)
        |> NoticeWorkflow.publish(format_error(:no_session))
        |> MingaEditor.schedule_render(16)
    end
  end

  @spec defer_while_in_flight(
          EditorState.t(),
          String.t(),
          String.t(),
          origin(),
          reference() | nil
        ) :: EditorState.t()
  defp defer_while_in_flight(state, session_id, target_path, :tool, _ref),
    do: put_pending_tool_move(state, session_id, target_path)

  defp defer_while_in_flight(state, session_id, _target_path, :prompt, ref) do
    state
    |> clear_request_state(session_id, ref)
    |> sync_active_workspace_to_conversation(session_id)
    |> NoticeWorkflow.publish("A project move is already in progress for this chat.")
    |> MingaEditor.schedule_render(16)
  end

  @spec execute_confirmed_scratch_move(
          EditorState.t(),
          pending_target(),
          boolean(),
          reference() | nil
        ) :: EditorState.t()
  defp execute_confirmed_scratch_move(state, pending, move_files?, request_id) do
    {_popped, state} = EditorState.pop_pending_project_move_confirm(state, pending.session_id)

    case resolve_local_session(state, pending.session_id) do
      live_session when is_pid(live_session) ->
        run_confirmed_scratch_move(state, pending, live_session, move_files?, request_id)

      nil ->
        state
        |> clear_request_state(pending.session_id, request_id)
        |> NoticeWorkflow.publish(cannot_show_message(pending, :session_ended))
    end
  end

  @spec run_confirmed_scratch_move(
          EditorState.t(),
          pending_target(),
          pid(),
          boolean(),
          reference() | nil
        ) :: EditorState.t()
  defp run_confirmed_scratch_move(state, pending, live_session, move_files?, request_id) do
    {ref, attempt_epoch, state} = ensure_request_attempt(state, pending.session_id, request_id)

    cond do
      EditorState.in_flight_project_move?(state, pending.session_id) ->
        defer_while_in_flight(
          state,
          pending.session_id,
          elem(pending.target, 1),
          pending.origin,
          ref
        )

      conversation_busy?(state, pending.session_id) ->
        handle_busy_move(
          state,
          pending.session_id,
          elem(pending.target, 1),
          pending.origin,
          ref,
          attempt_epoch
        )

      unreviewed_edits?(state, pending.session_id) ->
        state
        |> clear_request_state(pending.session_id, ref)
        |> sync_active_workspace_to_conversation(pending.session_id)
        |> NoticeWorkflow.publish(unreviewed_message(project_label(pending.source)))

      true ->
        start_execute(
          state,
          pending.session_id,
          live_session,
          pending.source,
          pending.target,
          move_files?,
          pending.origin,
          ref
        )
    end
  end

  @spec ensure_request_attempt(EditorState.t(), String.t(), reference() | nil) ::
          {reference(), non_neg_integer(), EditorState.t()}
  defp ensure_request_attempt(state, session_id, _request_id),
    do: EditorState.ensure_project_move_attempt(state, session_id)

  @spec clear_request_state(EditorState.t(), String.t(), reference() | nil) :: EditorState.t()
  defp clear_request_state(state, session_id, ref) when is_reference(ref),
    do: EditorState.finish_project_move(state, session_id, ref)

  defp clear_request_state(state, session_id, nil) do
    {_popped, next} = EditorState.pop_pending_project_move_confirm(state, session_id)
    next
  end

  @spec start_prepare(
          EditorState.t(),
          String.t(),
          pid(),
          String.t(),
          origin(),
          reference(),
          non_neg_integer()
        ) :: EditorState.t()
  defp start_prepare(state, session_id, session, input, origin, ref, attempt_epoch) do
    editor = self()

    work = fn ->
      result =
        case run_prepare_safely(session_id, session, input, origin) do
          {:prompt_scratch_confirm, pending} ->
            {:prompt_scratch_confirm, Map.put(pending, :request_id, ref)}

          other ->
            other
        end

      send(
        editor,
        {:project_move_event,
         {:prepared, session_id, session, input, origin, ref, attempt_epoch, result}}
      )
    end

    case Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, work) do
      {:ok, _worker} ->
        EditorState.start_preparing_project_move(state, session_id, ref, session, input, origin)

      {:error, _reason} ->
        state
        |> EditorState.finish_project_move(session_id, ref)
        |> sync_active_workspace_to_conversation(session_id)
        |> NoticeWorkflow.publish("Could not start move-to-project check.")
        |> MingaEditor.schedule_render(16)
    end
  end

  @spec start_execute(
          EditorState.t(),
          String.t(),
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          boolean(),
          origin(),
          reference()
        ) :: EditorState.t()
  defp start_execute(state, session_id, session, source, target, move_files?, origin, ref) do
    {^ref, attempt_epoch, state} = ensure_request_attempt(state, session_id, ref)
    editor = self()
    target_path = elem(target, 1)

    work = fn ->
      result = run_execute_safely(session, source, target, move_files?)

      send(
        editor,
        {:project_move_event,
         {:moved, session_id, target_path, origin, ref, session, attempt_epoch, result}}
      )
    end

    case Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, work) do
      {:ok, worker_pid} ->
        monitor_ref = Process.monitor(worker_pid)

        EditorState.start_in_flight_project_move(
          state,
          session_id,
          {ref, session, monitor_ref},
          {source, target_path, move_files?}
        )

      {:error, _reason} ->
        state
        |> EditorState.finish_project_move(session_id, ref)
        |> sync_active_workspace_to_conversation(session_id)
        |> NoticeWorkflow.publish("Could not start move to project.")
        |> MingaEditor.schedule_render(16)
    end
  end

  @spec run_prepare_safely(String.t(), pid(), String.t(), origin()) :: prepare_result()
  defp run_prepare_safely(session_id, session, input, origin) do
    prepare_move(session_id, session, input, origin)
  rescue
    exception ->
      {:error, {:worker_crashed, exception}}
  catch
    kind, reason ->
      {:error, {:worker_crashed, {kind, reason}}}
  end

  @spec run_execute_safely(pid(), WorkingFolder.t(), WorkingFolder.move_target(), boolean()) ::
          safe_execute_result()
  defp run_execute_safely(session, source, target, move_files?) do
    target_path = elem(target, 1)

    case execute_move_io(session, source, target, move_files?) do
      {:ok, _, _, _} = ok ->
        ok

      {:error, reason} ->
        maybe_annotate_committed_error(session, source, target_path, reason)
    end
  rescue
    exception ->
      post_commit_or_crash_error(
        session,
        source,
        elem(target, 1),
        {:worker_crashed, exception}
      )
  catch
    kind, reason ->
      post_commit_or_crash_error(
        session,
        source,
        elem(target, 1),
        {:worker_crashed, {kind, reason}}
      )
  end

  @spec maybe_annotate_committed_error(
          pid(),
          WorkingFolder.t(),
          String.t(),
          move_error()
        ) :: safe_execute_result()
  defp maybe_annotate_committed_error(_session, _source, _target_path, reason)
       when reason in [:session_busy, :read_only, :no_session, :session_timeout, :invalid_folder],
       do: {:error, reason}

  defp maybe_annotate_committed_error(
         _session,
         _source,
         _target_path,
         {:session_exited, _} = reason
       ),
       do: {:error, reason}

  defp maybe_annotate_committed_error(_session, _source, _target_path, {tag, _, _} = reason)
       when tag in [:mkdir_failed, :git_init_failed],
       do: {:error, reason}

  defp maybe_annotate_committed_error(session, source, target_path, reason) do
    committed = safe_working_folder(session)
    classify_post_commit_or_error(committed, source, target_path, reason)
  end

  @spec post_commit_or_crash_error(
          pid(),
          WorkingFolder.t(),
          String.t(),
          {:worker_crashed, term()}
        ) :: safe_execute_result()
  defp post_commit_or_crash_error(session, source, target_path, crash_reason) do
    committed = safe_working_folder(session)
    classify_post_commit_or_error(committed, source, target_path, crash_reason)
  end

  @spec classify_post_commit_or_error(
          WorkingFolder.t() | nil,
          WorkingFolder.t(),
          String.t(),
          move_error()
        ) :: safe_execute_result()
  defp classify_post_commit_or_error(nil, _source, _target_path, reason), do: {:error, reason}

  defp classify_post_commit_or_error(committed, source, target_path, reason) do
    case committed_target_if_moved(committed, target_path) do
      canonical when is_binary(canonical) ->
        {:committed_with_error, canonical, reason}

      nil when committed != source ->
        {:error_with_folder, committed, reason}

      nil ->
        {:error, reason}
    end
  end

  @spec format_post_commit_error(String.t(), move_error()) :: String.t()
  defp format_post_commit_error(canonical, {:collision, path}) do
    "Moved chat to #{Project.collapse_home(canonical)}, but could not move scratch files: #{Project.collapse_home(path)} already exists."
  end

  defp format_post_commit_error(canonical, {:file_move_failed, path, reason}) do
    "Moved chat to #{Project.collapse_home(canonical)}, but could not move scratch files from #{Project.collapse_home(path)}: #{inspect(reason)}."
  end

  defp format_post_commit_error(canonical, {:worker_crashed, reason}) do
    "Moved chat to #{Project.collapse_home(canonical)}, but move worker failed (#{inspect(reason)})."
  end

  defp format_post_commit_error(canonical, reason) do
    "Moved chat to #{Project.collapse_home(canonical)}, but post-move cleanup failed: #{inspect(reason)}."
  end

  @spec safe_working_folder(pid()) :: WorkingFolder.t() | nil
  defp safe_working_folder(session) when is_pid(session) and node(session) == node() do
    Session.working_folder(session)
  catch
    :exit, _reason -> nil
  end

  defp safe_working_folder(_session), do: nil

  @spec safe_session_display_status(pid()) :: MingaEditor.State.Agent.display_status() | nil
  defp safe_session_display_status(session) when is_pid(session) and node(session) == node() do
    # minga:allow-blocking — runs inside the restart-reconcile Task, never on the Editor GenServer
    %{display_status: display_status} = Session.editor_snapshot(session)
    display_status
  catch
    :exit, _reason -> nil
  end

  defp safe_session_display_status(_session), do: nil

  @spec committed_target_if_moved(WorkingFolder.t() | nil, String.t()) :: String.t() | nil
  defp committed_target_if_moved(committed, target_path) when is_binary(target_path) do
    case committed_project_path(committed) do
      nil ->
        nil

      canonical ->
        if canonicalize_path(canonical) == canonicalize_path(target_path),
          do: canonical,
          else: nil
    end
  end

  @spec canonicalize_path(String.t()) :: String.t()
  defp canonicalize_path(path) when is_binary(path) do
    case Root.canonical_path(path) do
      {:ok, resolved} -> resolved
      {:error, _reason} -> Path.expand(path)
    end
  end

  @spec committed_project_path(WorkingFolder.t() | nil) :: String.t() | nil
  defp committed_project_path({kind, path}) when kind in [:project, :folder] and is_binary(path),
    do: path

  defp committed_project_path(_other), do: nil

  @spec reconcile_committed_folder(
          EditorState.t(),
          String.t(),
          WorkingFolder.t() | nil,
          keyword()
        ) :: EditorState.t()
  defp reconcile_committed_folder(state, _session_id, nil, _opts), do: state

  defp reconcile_committed_folder(state, session_id, {:scratch, _dir}, _opts) do
    state =
      if conversation_project_root(state, session_id) != nil,
        do: EditorState.note_conversation_folder_event(state, session_id),
        else: state

    Conversations.update(state, session_id, &Conversation.in_project(&1, nil))
  end

  defp reconcile_committed_folder(state, session_id, {kind, canonical}, opts)
       when kind in [:project, :folder] and is_binary(canonical) do
    activate? = Keyword.get(opts, :activate_if_active?, true)
    previous_root = conversation_project_root(state, session_id)

    state =
      if previous_root != canonical,
        do: EditorState.note_conversation_folder_event(state, session_id),
        else: state

    state = Conversations.update(state, session_id, &Conversation.in_project(&1, canonical))

    cond do
      activate? and previous_root != canonical ->
        register_and_maybe_activate_project(state, session_id, canonical)

      activate? and active_conversation?(state, session_id) and
          workspace_out_of_sync?(state, canonical) ->
        register_and_maybe_activate_project(state, session_id, canonical)

      true ->
        register_project_only(state, canonical)
    end
  end

  defp reconcile_committed_folder(state, _session_id, _other, _opts), do: state

  @spec sync_active_workspace_to_conversation(EditorState.t(), String.t()) ::
          EditorState.t()
  defp sync_active_workspace_to_conversation(state, session_id) do
    if active_conversation?(state, session_id) do
      sync_conversation_root_if_needed(
        state,
        session_id,
        conversation_project_root(state, session_id)
      )
    else
      state
    end
  end

  @spec sync_conversation_root_if_needed(EditorState.t(), String.t(), String.t() | nil) ::
          EditorState.t()
  defp sync_conversation_root_if_needed(state, session_id, canonical) when is_binary(canonical) do
    if workspace_out_of_sync?(state, canonical) do
      register_and_maybe_activate_project(state, session_id, canonical)
    else
      state
    end
  end

  defp sync_conversation_root_if_needed(state, _session_id, nil), do: state

  @spec workspace_out_of_sync?(EditorState.t(), String.t()) :: boolean()
  defp workspace_out_of_sync?(state, canonical) do
    Project.root(state.interaction.project_server) != canonical or
      state.workspace.file_tree.project_root != canonical
  catch
    :exit, _reason -> false
  end

  @spec conversation_project_root(EditorState.t(), String.t()) :: String.t() | nil
  defp conversation_project_root(state, session_id) do
    case Conversations.fetch(state, session_id) do
      {:ok, %Conversation{project_root: root}} -> root
      :error -> nil
    end
  end

  @spec maybe_demonitor_worker(reference() | nil) :: :ok
  defp maybe_demonitor_worker(ref) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    :ok
  end

  defp maybe_demonitor_worker(nil), do: :ok

  @spec start_task(EditorState.t(), (-> term()), String.t(), create_attempt() | nil) ::
          EditorState.t()
  defp start_task(state, work, failure_message, attempt) do
    case Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, work) do
      {:ok, _worker} ->
        state

      {:error, _reason} ->
        handle_start_task_failure(state, failure_message, attempt)
    end
  end

  @spec handle_start_task_failure(EditorState.t(), String.t(), create_attempt() | nil) ::
          EditorState.t()
  defp handle_start_task_failure(state, failure_message, {:modal, _ref} = attempt) do
    if resolve_create_target(state, attempt) == :matching_modal do
      payload = new_project_modal(state)

      state
      |> ModalWorkflow.transition(
        {:new_project, NewProjectPayload.fail(payload, failure_message)}
      )
      |> MingaEditor.schedule_render(16)
    else
      report_stale_create_error(state, failure_message)
    end
  end

  defp handle_start_task_failure(state, failure_message, _attempt) do
    state
    |> NoticeWorkflow.publish(failure_message)
    |> MingaEditor.schedule_render(16)
  end

  @spec classify_prepared_move(
          String.t(),
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          origin()
        ) :: prepare_result()
  defp classify_prepared_move(session_id, session, {:scratch, dir} = source, target, origin) do
    case non_empty_entries(dir) do
      [] ->
        {:ready, source, target}

      entries ->
        case maybe_check_existing_collisions(dir, target) do
          :ok ->
            {:prompt_scratch_confirm,
             %{
               session: session,
               session_id: session_id,
               source: source,
               target: target,
               scratch_entries: entries,
               origin: origin
             }}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp classify_prepared_move(_session_id, _session, source, target, _origin),
    do: {:ready, source, target}

  @spec fetch_movable_folder(pid()) :: {:ok, WorkingFolder.t()} | {:error, move_error()}
  defp fetch_movable_folder(session) do
    folder = Session.working_folder(session)

    cond do
      WorkingFolder.read_only?(folder) -> {:error, :read_only}
      is_nil(folder) -> {:error, :no_session}
      true -> {:ok, folder}
    end
  catch
    :exit, {:timeout, _call} -> {:error, :session_timeout}
    :exit, _reason -> {:error, :session_unavailable}
  end

  @spec maybe_check_existing_collisions(String.t(), WorkingFolder.move_target()) ::
          :ok | {:error, move_error()}
  defp maybe_check_existing_collisions(dir, {:existing, target_dir}),
    do: check_scratch_collisions(dir, target_dir)

  defp maybe_check_existing_collisions(_dir, {:create, _target_dir}), do: :ok

  @spec preflight_scratch_collision(WorkingFolder.t(), WorkingFolder.move_target(), boolean()) ::
          :ok | {:error, move_error()}
  defp preflight_scratch_collision({:scratch, dir}, {:existing, target_dir}, true),
    do: check_scratch_collisions(dir, target_dir)

  defp preflight_scratch_collision(_source, _target, _move_files?), do: :ok

  @spec finalize_scratch_after_move(WorkingFolder.t(), String.t(), boolean()) ::
          :ok | {:error, move_error()}
  defp finalize_scratch_after_move({:scratch, dir}, canonical, true),
    do: move_scratch_files(dir, canonical)

  defp finalize_scratch_after_move({:scratch, _dir} = scratch, _canonical, false) do
    _ = WorkingFolder.cleanup_if_empty(scratch)
    :ok
  end

  defp finalize_scratch_after_move(_other, _canonical, _move_files?), do: :ok

  @spec ensure_movable_destination(WorkingFolder.t()) :: :ok | {:error, :invalid_folder}
  defp ensure_movable_destination(folder) do
    if WorkingFolder.available?(folder), do: :ok, else: {:error, :invalid_folder}
  end

  @spec call_change_working_folder(pid(), WorkingFolder.t()) :: :ok | {:error, term()}
  defp call_change_working_folder(session, new_folder) do
    Session.change_working_folder(session, new_folder)
  catch
    :exit, {:timeout, _call} -> {:error, :session_timeout}
    :exit, reason -> {:error, {:session_exited, reason}}
  end

  @spec register_project_only(EditorState.t(), String.t()) :: EditorState.t()
  defp register_project_only(state, canonical), do: register_known_project(state, canonical)

  @spec register_known_project(EditorState.t(), String.t()) :: EditorState.t()
  defp register_known_project(state, canonical) do
    Project.add(state.interaction.project_server, canonical)
    state
  catch
    :exit, _reason -> state
  end

  @spec activate_created_project(EditorState.t(), String.t()) ::
          {:ok, EditorState.t()} | {:error, term()}
  defp activate_created_project(state, canonical) do
    server = state.interaction.project_server

    try do
      case Root.directory(canonical) do
        {:ok, root} ->
          case Project.activate(server, root) do
            {:ok, %WorkspaceSnapshot{root: installed_root}} ->
              Project.add(server, installed_root.path)

              updated =
                state
                |> FileTreeFreshness.update_project_root(installed_root.path)
                |> MingaEditor.TabWorkflow.leave_to_home()

              {:ok, updated}

            {:error, reason} ->
              {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end
    catch
      :exit, reason -> {:error, reason}
    end
  end

  @spec register_and_activate_project(EditorState.t(), String.t()) :: EditorState.t()
  defp register_and_activate_project(state, canonical) do
    server = state.interaction.project_server

    try do
      Project.add(server, canonical)
      activate_project(state, server, canonical)
    catch
      :exit, _reason -> state
    end
  end

  @spec register_and_maybe_activate_project(EditorState.t(), String.t(), String.t()) ::
          EditorState.t()
  defp register_and_maybe_activate_project(state, session_id, canonical) do
    server = state.interaction.project_server

    try do
      Project.add(server, canonical)

      if active_conversation?(state, session_id),
        do: activate_project(state, server, canonical),
        else: state
    catch
      :exit, _reason -> state
    end
  end

  @spec activate_project(EditorState.t(), GenServer.server(), String.t()) :: EditorState.t()
  defp activate_project(state, server, canonical) do
    case Root.directory(canonical) do
      {:ok, root} ->
        case Project.activate(server, root) do
          {:ok, %WorkspaceSnapshot{root: installed_root}} ->
            FileTreeFreshness.update_project_root(state, installed_root.path)

          {:error, _reason} ->
            FileTreeFreshness.update_project_root(state, canonical)
        end

      {:error, _reason} ->
        state
    end
  end

  @spec dismiss_open_confirm_for_session(EditorState.t(), String.t()) ::
          {pending_target() | nil, EditorState.t()}
  defp dismiss_open_confirm_for_session(
         %{
           shell_runtime: %{
             state: %{
               modal:
                 {:prompt,
                  %{
                    prompt_ui: %{
                      handler: MoveToProjectConfirm,
                      context: %{pending: %{session_id: session_id} = pending}
                    }
                  }}
             }
           }
         } = state,
         session_id
       ) do
    {pending, ModalWorkflow.dismiss(state)}
  end

  defp dismiss_open_confirm_for_session(state, _session_id), do: {nil, state}

  @spec reconcile_open_confirm_session(EditorState.t(), String.t(), pid(), pid()) ::
          EditorState.t()
  defp reconcile_open_confirm_session(
         %{
           shell_runtime: %{
             state: %{
               modal:
                 {:prompt,
                  %PromptPayload{
                    prompt_ui:
                      %PromptState{
                        handler: MoveToProjectConfirm,
                        context:
                          %{pending: %{session_id: session_id, session: old_pid} = pending} =
                            context
                      } = prompt_ui
                  } = payload}
             }
           }
         } = state,
         session_id,
         old_pid,
         new_pid
       ) do
    updated_context = %{context | pending: %{pending | session: new_pid}}
    updated_prompt = PromptState.replace_context(prompt_ui, updated_context)

    ModalWorkflow.transition(
      state,
      {:prompt, PromptPayload.put_prompt_ui(payload, updated_prompt)}
    )
  end

  defp reconcile_open_confirm_session(state, _session_id, _old_pid, _new_pid), do: state

  @spec success_message(String.t(), boolean(), boolean()) :: String.t()
  defp success_message(canonical, created?, moved_files?) do
    display = Project.collapse_home(canonical)

    cond do
      created? and moved_files? -> "Created project #{display} and moved chat and scratch files."
      created? -> "Created project #{display} and moved chat."
      moved_files? -> "Moved chat and scratch files to #{display}."
      true -> "Moved chat to #{display}."
    end
  end

  @spec handle_busy_move(
          EditorState.t(),
          String.t(),
          String.t(),
          origin(),
          reference() | nil,
          non_neg_integer()
        ) :: EditorState.t()
  defp handle_busy_move(state, session_id, target_path, :tool, ref, attempt_epoch) do
    cond do
      is_reference(ref) and not EditorState.current_project_move?(state, session_id, ref) ->
        state

      conversation_busy?(state, session_id) ->
        put_pending_tool_move(state, session_id, target_path)

      unreviewed_edits?(state, session_id) ->
        state
        |> clear_request_state(session_id, ref)
        |> sync_active_workspace_to_conversation(session_id)
        |> NoticeWorkflow.publish(
          unreviewed_message(conversation_project_label(state, session_id))
        )
        |> MingaEditor.schedule_render(16)

      true ->
        retry_settled_busy_move(state, session_id, target_path, ref, attempt_epoch)
    end
  end

  defp handle_busy_move(state, session_id, _target_path, :prompt, ref, _attempt_epoch) do
    state
    |> clear_request_state(session_id, ref)
    |> sync_active_workspace_to_conversation(session_id)
    |> NoticeWorkflow.publish(@busy_message)
  end

  @spec retry_settled_busy_move(
          EditorState.t(),
          String.t(),
          String.t(),
          reference() | nil,
          non_neg_integer()
        ) :: EditorState.t()
  defp retry_settled_busy_move(state, session_id, target_path, ref, attempt_epoch) do
    case EditorState.project_move_settled_since?(state, session_id, ref, attempt_epoch) do
      {true, current_epoch} ->
        case resolve_local_session(state, session_id) do
          live_session when is_pid(live_session) ->
            start_prepare(state, session_id, live_session, target_path, :tool, ref, current_epoch)

          nil ->
            state
            |> clear_request_state(session_id, ref)
            |> NoticeWorkflow.publish(format_error(:no_session))
            |> MingaEditor.schedule_render(16)
        end

      false ->
        put_pending_tool_move(state, session_id, target_path)
    end
  end

  @spec run_pending_for_session(EditorState.t(), String.t(), pid()) :: EditorState.t()
  defp run_pending_for_session(state, session_id, session_pid) do
    cond do
      EditorState.in_flight_project_move?(state, session_id) ->
        state

      conversation_busy?(state, session_id) ->
        state

      true ->
        drain_pending_tool_move(state, session_id, session_pid)
    end
  end

  @spec drain_pending_tool_move(EditorState.t(), String.t(), pid()) :: EditorState.t()
  defp drain_pending_tool_move(state, session_id, session_pid) do
    case pop_pending_tool_move(state, session_id) do
      {nil, state} ->
        state

      {canonical_path, state} ->
        cond do
          node(session_pid) != node() ->
            state

          unreviewed_edits?(state, session_id) ->
            {{_move, _confirm}, state} = EditorState.clear_pending_project_move(state, session_id)

            state
            |> sync_active_workspace_to_conversation(session_id)
            |> NoticeWorkflow.publish(
              unreviewed_message(conversation_project_label(state, session_id))
            )
            |> MingaEditor.schedule_render(16)

          true ->
            {ref, attempt_epoch, state} =
              EditorState.ensure_project_move_attempt(state, session_id)

            start_prepare(
              state,
              session_id,
              session_pid,
              canonical_path,
              :tool,
              ref,
              attempt_epoch
            )
        end
    end
  end

  @spec present_or_retain_confirm(EditorState.t(), pending_target(), keyword()) :: EditorState.t()
  defp present_or_retain_confirm(state, %{session_id: session_id} = pending, opts) do
    request_id = Map.get(pending, :request_id)

    case resolve_local_session(state, session_id) do
      live_session when is_pid(live_session) ->
        pending = %{pending | session: live_session}

        cond do
          conversation_busy?(state, session_id) ->
            {_old, state} = EditorState.pop_pending_project_move_confirm(state, session_id)
            {_ref, attempt_epoch, state} = ensure_request_attempt(state, session_id, request_id)

            handle_busy_move(
              state,
              session_id,
              elem(pending.target, 1),
              pending.origin,
              request_id,
              attempt_epoch
            )

          unreviewed_edits?(state, session_id) ->
            state
            |> clear_request_state(session_id, request_id)
            |> NoticeWorkflow.publish(unreviewed_message(project_label(pending.source)))

          true ->
            try_open_confirm(state, pending, opts)
        end

      nil ->
        state
        |> clear_request_state(session_id, request_id)
        |> NoticeWorkflow.publish(cannot_show_message(pending, :session_ended))
    end
  end

  @spec try_open_confirm(EditorState.t(), pending_target(), keyword()) :: EditorState.t()
  defp try_open_confirm(state, %{session_id: session_id} = pending, opts) do
    notify? = Keyword.get(opts, :notify_if_blocked?, true)
    request_id = Map.get(pending, :request_id)

    case confirm_presentation_gate(state, session_id) do
      :already_open ->
        EditorState.put_pending_project_move_confirm(state, session_id, pending)

      :open ->
        open_confirm_prompt(state, pending, notify?)

      {:cannot_show, reason} ->
        state
        |> clear_request_state(session_id, request_id)
        |> NoticeWorkflow.publish(cannot_show_message(pending, reason))

      {:defer, reason} ->
        state = EditorState.put_pending_project_move_confirm(state, session_id, pending)
        if notify?, do: NoticeWorkflow.publish(state, defer_message(pending, reason)), else: state
    end
  end

  @spec open_confirm_prompt(EditorState.t(), pending_target(), boolean()) :: EditorState.t()
  defp open_confirm_prompt(state, %{session_id: session_id} = pending, notify?) do
    target_path = elem(pending.target, 1)
    # Keep the pending confirmation until answered, canceled, or superseded so a
    # preempting :conflict modal cannot discard it before the user responds.
    retained = EditorState.put_pending_project_move_confirm(state, session_id, pending)

    opened =
      PromptUI.open(retained, MoveToProjectConfirm,
        context: %{
          pending: pending,
          target_path: target_path,
          create?: elem(pending.target, 0) == :create
        }
      )

    if confirm_prompt_open?(opened, session_id) do
      opened
    else
      if notify?,
        do: NoticeWorkflow.publish(retained, defer_message(pending, :modal_open)),
        else: retained
    end
  end

  @spec confirm_presentation_gate(EditorState.t(), String.t()) ::
          :already_open
          | :open
          | {:cannot_show, :unsupported_shell}
          | {:defer,
             :different_conversation
             | :pending_quit
             | :editing_prompt
             | :conflict_modal
             | :modal_open}
  defp confirm_presentation_gate(state, session_id) do
    cond do
      confirm_prompt_open?(state, session_id) ->
        :already_open

      not match?(%ShellState{}, state.shell_runtime.state) ->
        {:cannot_show, :unsupported_shell}

      not active_conversation?(state, session_id) ->
        {:defer, :different_conversation}

      state.session.pending_quit != nil ->
        {:defer, :pending_quit}

      Editing.prompt_mode?(state) ->
        {:defer, :editing_prompt}

      ModalWorkflow.admit_open(state, :prompt) == :ok ->
        :open

      match?(%{shell_runtime: %{state: %{modal: {:conflict, _}}}}, state) ->
        {:defer, :conflict_modal}

      true ->
        {:defer, :modal_open}
    end
  end

  @spec active_conversation?(EditorState.t(), String.t()) :: boolean()
  defp active_conversation?(%EditorState{last_conversation: session_id} = state, session_id) do
    Windows.find_conversation(state.workspace.windows, session_id) != nil and
      Conversations.focused_id(state) in [nil, session_id]
  end

  defp active_conversation?(_state, _session_id), do: false

  @spec confirm_prompt_open?(EditorState.t(), String.t()) :: boolean()
  defp confirm_prompt_open?(
         %{
           shell_runtime: %{
             state: %{
               modal:
                 {:prompt,
                  %{
                    prompt_ui: %{
                      handler: MoveToProjectConfirm,
                      context: %{pending: %{session_id: session_id}}
                    }
                  }}
             }
           }
         },
         session_id
       ),
       do: true

  defp confirm_prompt_open?(_state, _session_id), do: false

  @spec defer_message(pending_target(), atom()) :: String.t()
  defp defer_message(pending, reason) do
    display = Project.collapse_home(elem(pending.target, 1))

    case reason do
      :different_conversation ->
        "Scratch files need confirmation before moving to #{display}; switch back to that chat to confirm."

      :pending_quit ->
        "Scratch files need confirmation before moving to #{display}; resolve the quit prompt first."

      :editing_prompt ->
        "Scratch files need confirmation before moving to #{display}; resolve the active prompt first."

      :conflict_modal ->
        "Scratch files need confirmation before moving to #{display}; resolve the file conflict first."

      :modal_open ->
        "Scratch files need confirmation before moving to #{display}; close the active modal first."
    end
  end

  @spec cannot_show_message(pending_target(), atom()) :: String.t()
  defp cannot_show_message(pending, reason) do
    display = Project.collapse_home(elem(pending.target, 1))

    case reason do
      :session_ended ->
        "Could not confirm scratch move to #{display}: the chat session ended."

      :unsupported_shell ->
        "Could not show scratch file confirmation for move to #{display}: no prompt modal is available."
    end
  end

  @spec conversation_project_label(EditorState.t(), String.t()) :: String.t()
  defp conversation_project_label(state, session_id) do
    case Conversations.fetch(state, session_id) do
      {:ok, %Conversation{project_root: root}} when is_binary(root) -> Path.basename(root)
      _other -> active_project_label(state)
    end
  end

  @spec active_local_session(EditorState.t()) :: {String.t(), pid()} | nil
  defp active_local_session(%EditorState{shell_runtime: runtime} = state) do
    with id when is_binary(id) <- focused_session_id(state),
         session when is_pid(session) and node(session) == node() <-
           resolve_session_pid(state, id, runtime) do
      {id, session}
    else
      _none -> nil
    end
  end

  @spec resolve_local_session(EditorState.t(), String.t()) :: pid() | nil
  defp resolve_local_session(state, session_id) do
    case Conversations.fetch(state, session_id) do
      {:ok, %Conversation{session: session}} when is_pid(session) and node(session) == node() ->
        session

      _ ->
        nil
    end
  end

  @spec focused_session_id(EditorState.t()) :: String.t() | nil
  defp focused_session_id(state) do
    Conversations.focused_id(state) ||
      case state.workspace.agent_ui.connection do
        %{target: %{session_id: id}} when is_binary(id) -> id
        _ -> nil
      end
  end

  @spec resolve_session_pid(EditorState.t(), String.t(), Runtime.t()) :: pid() | nil
  defp resolve_session_pid(state, id, runtime) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{session: session}} when is_pid(session) -> session
      _ -> Runtime.active_session(runtime)
    end
  end

  @spec conversation_busy?(EditorState.t(), String.t()) :: boolean()
  defp conversation_busy?(state, session_id) do
    case Conversations.fetch(state, session_id) do
      {:ok, %Conversation{status: status}} -> status not in [:idle, :stopped, :error]
      :error -> false
    end
  end

  @spec active_project_label(EditorState.t()) :: String.t()
  defp active_project_label(state) do
    case state.workspace.file_tree.project_root do
      root when is_binary(root) -> Path.basename(root)
      _ -> "current project"
    end
  end

  @spec project_label(WorkingFolder.t() | nil) :: String.t()
  defp project_label({:scratch, _dir}), do: "scratch folder"
  defp project_label({kind, root}) when kind in [:project, :folder], do: Path.basename(root)
  defp project_label(_other), do: "current project"

  @spec buffers_have_pending_task?(EditorState.t(), TabBar.t() | nil, String.t()) :: boolean()
  defp buffers_have_pending_task?(state, tab_bar, session_id) do
    state
    |> known_buffer_pids(tab_bar)
    |> Enum.any?(&buffer_has_pending_task?(&1, session_id))
  end

  @spec known_buffer_pids(EditorState.t(), TabBar.t() | nil) :: [pid()]
  defp known_buffer_pids(%EditorState{workspace: workspace}, tab_bar) do
    workspace_pids =
      [workspace.buffers.active, workspace.buffers.help | workspace.buffers.list]
      |> Enum.filter(&is_pid/1)

    window_pids = window_buffer_pids(workspace.windows)
    tab_pids = tab_bar_buffer_pids(tab_bar)

    (workspace_pids ++ window_pids ++ tab_pids)
    |> Enum.uniq()
  end

  @spec tab_bar_buffer_pids(TabBar.t() | nil) :: [pid()]
  defp tab_bar_buffer_pids(%TabBar{tabs: tabs} = tab_bar) do
    tab_window_pids =
      Enum.flat_map(tabs, fn %Tab{context: context} ->
        case Tab.Context.from_map(context).windows do
          %Windows{} = windows -> window_buffer_pids(windows)
          nil -> []
        end
      end)

    TabBar.buffer_pids(tab_bar) ++ tab_window_pids
  end

  defp tab_bar_buffer_pids(nil), do: []

  @spec window_buffer_pids(Windows.t()) :: [pid()]
  defp window_buffer_pids(%Windows{map: map}) do
    for {_id, %{content: {:buffer, pid}}} when is_pid(pid) <- map, do: pid
  end

  @spec buffer_has_pending_task?(pid(), String.t()) :: boolean()
  defp buffer_has_pending_task?(buffer, session_id) when is_pid(buffer) do
    session_id in Buffer.pending_task_ids(buffer)
  catch
    :exit, _reason -> false
  end

  @spec non_empty_entries(String.t()) :: [String.t()]
  defp non_empty_entries(dir) do
    case File.ls(dir) do
      {:ok, entries} -> Enum.sort(entries)
      {:error, _reason} -> []
    end
  end

  @spec mkdir_p(String.t()) :: :ok | {:error, move_error()}
  defp mkdir_p(path) do
    case File.mkdir_p(path) do
      :ok -> :ok
      {:error, reason} -> {:error, {:mkdir_failed, path, reason}}
    end
  end

  @spec git_init(String.t()) :: :ok | {:error, move_error()}
  defp git_init(path) do
    case Minga.Git.System.init_repo(path) do
      :ok -> :ok
      {:error, output} -> {:error, {:git_init_failed, path, output}}
    end
  end

  @spec move_entries([String.t()], String.t(), String.t()) :: :ok | {:error, move_error()}
  defp move_entries(entries, scratch_dir, target_dir) do
    Enum.reduce_while(Enum.sort(entries), :ok, fn name, :ok ->
      src = Path.join(scratch_dir, name)
      dst = Path.join(target_dir, name)

      case move_one(src, dst) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:file_move_failed, src, reason}}}
      end
    end)
  end

  @spec move_one(String.t(), String.t()) :: :ok | {:error, term()}
  defp move_one(src, dst) do
    case File.rename(src, dst) do
      :ok ->
        :ok

      {:error, :exdev} ->
        with {:ok, _copied} <- File.cp_r(src, dst),
             {:ok, _removed} <- File.rm_rf(src) do
          :ok
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec put_pending_tool_move(EditorState.t(), String.t(), String.t()) :: EditorState.t()
  defp put_pending_tool_move(state, session_id, canonical_path),
    do: EditorState.put_pending_project_move(state, session_id, canonical_path)

  @spec pop_pending_tool_move(EditorState.t(), String.t()) :: {String.t() | nil, EditorState.t()}
  defp pop_pending_tool_move(state, session_id),
    do: EditorState.pop_pending_project_move(state, session_id)
end
