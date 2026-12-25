defmodule MingaEditor.Agent.ProjectMove do
  @moduledoc """
  Moves an idle, writable agent conversation into a new or existing project folder in place, and creates new projects via `:project_new`.

  Shared by the `SPC m p` (`:agent_move_to_project`) prompt, the `:project_new` command, and the approval-gated `move_to_project` builtin tool so target validation (`MingaAgent.WorkingFolder.validate_move_target/1`), `mkdir_p` + `git init`, scratch collision checking, unreviewed-diff guarding, and editor project activation live in one place.

  All filesystem I/O, `git init`, and `Session.change_working_folder/2` calls run inside supervised tasks under `Minga.Eval.TaskSupervisor` and deliver `{:project_move_event, event}` messages back to `MingaEditor`, keeping the Editor mailbox non-blocking.
  """

  alias Minga.Buffer.TaskReject
  alias Minga.Core.FileIdentity
  alias Minga.Editing
  alias Minga.Platform.System, as: PlatformSystem
  alias Minga.Project
  alias Minga.Project.MoveCoordinator
  alias Minga.Project.Root
  alias Minga.Project.WorkspaceSnapshot
  alias Minga.Session.ReviewIndex
  alias Minga.Session.Swap.Recovery
  alias MingaAgent.Session
  alias MingaAgent.ToolApproval.MoveBinding
  alias MingaAgent.Tools.MoveToProject, as: MoveTool
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.FileTree.Freshness, as: FileTreeFreshness
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.PromptUI
  alias MingaEditor.Session.State, as: EditorSessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload
  alias MingaEditor.State.ModalOverlay.Prompt, as: PromptPayload
  alias MingaEditor.State.Prompt, as: PromptState
  alias MingaEditor.UI.Prompt.MoveToProject, as: MovePrompt
  alias MingaEditor.UI.Prompt.MoveToProjectConfirm

  @busy_message "Stop the current turn before moving this chat."
  @idle_gen_key :project_move_idle_gen
  @active_attempt_key :project_move_active_attempt
  @committed_seq_key :project_move_committed_seq
  @in_flight_origin_key :project_move_in_flight_origin
  @before_commit_timeout_ms 10_000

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
          | :stale_move
          | :move_timed_out
          | :same_directory
          | :move_target_changed
          | :session_changed
          | :source_folder_changed
          | {:uncertain_commit, term()}
          | {:snapshot_commit_uncertain, term()}
          | {:snapshot_commit_reverted, term()}
          | {:unreviewed_edits, String.t()}
          | {:review_unavailable, String.t()}
          | {:coordinator_unavailable, String.t()}
          | {:missing_directory, String.t()}
          | {:destination_changed, String.t()}
          | {:superseded_scratch_transfer, WorkingFolder.t(), WorkingFolder.t()}
          | {:before_commit_failed, term()}
          | {:collision, String.t()}
          | {:mkdir_failed, String.t(), term()}
          | {:git_init_failed, String.t(), String.t()}
          | {:file_move_failed, String.t(), term()}
          | {:retain_target_failure, move_error(), String.t()}
          | {:staged_cleanup_failed, String.t(), term()}
          | term()

  @typedoc "A validated target waiting for scratch-file confirmation."
  @type pending_target :: %{
          required(:session) => pid(),
          required(:session_id) => String.t(),
          required(:source) => WorkingFolder.t(),
          required(:target) => WorkingFolder.move_target(),
          required(:scratch_entries) => [String.t()],
          required(:origin) => origin(),
          optional(:request_id) => reference(),
          optional(:source_canon_prefixes) => [String.t()],
          optional(:move_binding) => MoveBinding.t() | nil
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

  @typedoc "Editor review snapshot passed to off-editor eligibility and commit checks."
  @type review_context :: %{
          required(:displayed_pending?) => boolean(),
          optional(:displayed_pending_paths) => [String.t()],
          required(:buffers) => [pid()],
          required(:events_registry) => Minga.Events.registry(),
          required(:acquire_opts) => keyword()
        }

  @typedoc "Identity of a project-creation request."
  @type create_attempt :: {:modal, reference()} | :prompt

  @typep task_attempt :: create_attempt() | nil
  @typep destination_check :: {String.t(), FileIdentity.t() | nil} | nil
  @typep commit_target_result ::
           {:ok, String.t(), boolean(), Session.move_commit_receipt(), destination_check(),
            WorkingFolder.t() | nil}
           | {:error, move_error()}
           | {:uncertain_settlement, move_error(), map()}

  @typedoc "Identity and idle-generation snapshot of one preparation or execution attempt."
  @type move_attempt :: %{
          required(:ref) => reference(),
          required(:session) => pid(),
          required(:idle_gen) => non_neg_integer(),
          optional(:attempt_epoch) => non_neg_integer(),
          optional(:started_while_in_flight?) => boolean(),
          optional(:prior_in_flight_ref) => reference() | nil,
          optional(:committed_seq) => non_neg_integer(),
          optional(:target_path) => String.t(),
          optional(:move_files?) => boolean(),
          optional(:commit_receipt) => Session.move_commit_receipt(),
          optional(:committed_canonical) => String.t(),
          optional(:superseded_commit?) => boolean(),
          optional(:pending_settlement) => map(),
          optional(:source_canon_prefixes) => [String.t()],
          optional(:session_call_opts) => keyword(),
          optional(:move_binding) => MoveBinding.t() | nil
        }

  @typedoc "Message payload delivered from supervised tasks back to `MingaEditor`."
  @type event ::
          {:open_checked, String.t(), pid(),
           {:ok, WorkingFolder.t()}
           | {:ok, WorkingFolder.t(), [String.t()]}
           | {:error, move_error()}}
          | {:prepared, move_attempt(), String.t(), AgentConnection.pending_move_input(),
             origin(), prepare_result()}
          | {:moved, move_attempt(), String.t(), String.t(), origin(), execute_result()}
          | {:settled, move_attempt(), String.t(),
             {:committed, execute_result()} | :not_committed}
          | {:prepared, String.t(), pid(), String.t(), origin(), reference(), non_neg_integer(),
             prepare_result()}
          | {:moved, String.t(), String.t(), origin(), reference(), pid(), non_neg_integer(),
             safe_execute_result()}
          | {:worker_crash_reconciled, String.t(), reference(), pid(), WorkingFolder.t(),
             String.t(), term(), WorkingFolder.t() | nil}
          | {:session_restarted_reconciled, String.t(), pid(), WorkingFolder.t() | nil,
             MingaEditor.State.Agent.display_status() | nil, non_neg_integer(), non_neg_integer(),
             reference()}
          | {:folder_event_confirmed, String.t(), pid(), WorkingFolder.t(),
             {:ok, term()} | :unavailable}
          | {:project_created, create_attempt(), create_result()}

  @typep transfer_ops :: %{
           move_fn: (String.t(), String.t() -> :ok | {:error, term()}),
           cp_r_fn: (String.t(), String.t() -> :ok | {:ok, [String.t()]} | {:error, term()}),
           rm_rf_fn: (String.t() -> {:ok, [String.t()]} | {:error, term(), term()}),
           install_fn: (String.t(), String.t() -> :ok | {:error, term()}),
           restore_fn: (String.t(), String.t() -> :ok | {:error, term()}),
           chmod_fn: (String.t(), non_neg_integer() -> :ok | {:error, term()})
         }

  @typep moved_entry ::
           {:renamed, String.t(), String.t(), FileIdentity.t()}
           | {:copied, String.t(), String.t(), FileIdentity.t(), FileIdentity.t(), binary()}
           | {:delete_failed, String.t(), String.t(), FileIdentity.t(), FileIdentity.t(),
              binary()}

  @typep transfer_ctx :: %{
           scratch_dir: String.t(),
           source_identity: FileIdentity.t() | nil,
           target_dir: String.t(),
           target_identity: FileIdentity.t() | nil,
           ops: transfer_ops()
         }

  @typep transfer_manifest :: %{
           source_dir: String.t(),
           target_dir: String.t(),
           entries: [String.t()],
           target_identity: FileIdentity.t() | nil
         }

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

      {session_id, session} ->
        cond do
          EditorState.in_flight_project_move?(state, session_id) ->
            NoticeWorkflow.publish(state, "A project move is already in progress for this chat.")

          conversation_busy?(state, session_id) ->
            NoticeWorkflow.publish(state, @busy_message)

          true ->
            start_open_check(state, session_id, session)
        end
    end
  end

  @doc "Validates a path entered in the `SPC m p` prompt asynchronously and either confirms non-empty scratch file transfer or moves immediately."
  @spec submit_target(EditorState.t(), String.t(), keyword()) :: EditorState.t()
  def submit_target(state, input, opts \\ []) when is_binary(input) do
    case active_local_session(state) do
      nil ->
        NoticeWorkflow.publish(state, format_error(:no_session))

      {session_id, session} ->
        cond do
          EditorState.in_flight_project_move?(state, session_id) ->
            NoticeWorkflow.publish(state, "A project move is already in progress for this chat.")

          conversation_busy?(state, session_id) ->
            NoticeWorkflow.publish(state, @busy_message)

          true ->
            ref = make_ref()

            state
            |> supersede_pending_move(session_id, ref)
            |> start_prepare(session_id, session, input, :prompt, Keyword.put(opts, :ref, ref))
        end
    end
  end

  @doc "Starts creating a new project directory asynchronously from `:project_new`."
  @spec start_create_project(EditorState.t(), String.t(), keyword()) :: EditorState.t()
  def start_create_project(state, input, opts \\ []) when is_binary(input) do
    editor = self()
    attempt = create_attempt(state)

    work = fn ->
      result = create_project_io(input, opts)
      send(editor, {:project_move_event, {:project_created, attempt, result}})
    end

    start_task(state, work, "Could not start project creation.", attempt)
  end

  @doc "Completes a move asynchronously after the user answers the single `y/n` confirmation for non-empty scratch files."
  @spec confirm_scratch_move(EditorState.t(), pending_target(), boolean(), keyword()) ::
          EditorState.t()
  def confirm_scratch_move(state, pending, move_files?, opts \\ [])
      when is_boolean(move_files?) do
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
        execute_confirmed_scratch_move(state, pending, move_files?, request_id, opts)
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
      |> pop_matching_attempt(pending.session_id, pending.session, request_id)
      |> clear_request_state(pending.session_id, request_id)
      |> sync_active_workspace_to_conversation(pending.session_id)
      |> NoticeWorkflow.publish(message)
    end
  end

  @doc "Handles a bound move request broadcast by an approved `move_to_project` builtin tool, queueing per session when busy."
  @spec handle_tool_request(EditorState.t(), String.t(), MoveBinding.t()) :: EditorState.t()
  def handle_tool_request(state, session_id, %MoveBinding{} = binding)
      when is_binary(session_id) do
    do_handle_tool_request(state, session_id, binding)
  end

  @doc "Handles a move request broadcast by the approved `move_to_project` builtin tool, queueing per session when busy."
  @spec handle_tool_request(EditorState.t(), String.t(), String.t(), boolean()) :: EditorState.t()
  def handle_tool_request(state, session_id, canonical_path, _create?)
      when is_binary(session_id) and is_binary(canonical_path) do
    do_handle_tool_request(state, session_id, canonical_path)
  end

  @spec do_handle_tool_request(
          EditorState.t(),
          String.t(),
          AgentConnection.pending_move_input()
        ) :: EditorState.t()
  defp do_handle_tool_request(state, session_id, target) do
    case Map.get(state.agent_connection.in_flight_project_moves, session_id) do
      {_ref, _pid, _mon, _src, _target, _mf?, :executing} ->
        if in_flight_origin(state, session_id) == :prompt do
          handle_tool_while_prompt_in_flight(state, session_id, target)
        else
          queue_superseded_tool_move(state, session_id, target)
        end

      {_ref, _pid, _mon, _src, _target, _mf?, {:crash_reconciling, _reason}} ->
        queue_superseded_tool_move(state, session_id, target)

      nil ->
        start_or_queue_tool_move(state, session_id, target)
    end
  end

  @spec queue_superseded_tool_move(
          EditorState.t(),
          String.t(),
          AgentConnection.pending_move_input()
        ) :: EditorState.t()
  defp queue_superseded_tool_move(state, session_id, target) do
    state
    |> supersede_pending_move(session_id, make_ref())
    |> put_pending_tool_move(session_id, target)
  end

  @spec start_or_queue_tool_move(
          EditorState.t(),
          String.t(),
          AgentConnection.pending_move_input()
        ) :: EditorState.t()
  defp start_or_queue_tool_move(state, session_id, target) do
    ref = make_ref()
    state = supersede_pending_move(state, session_id, ref)

    case resolve_local_session(state, session_id) do
      session when is_pid(session) ->
        if conversation_busy?(state, session_id),
          do: put_pending_tool_move(state, session_id, target),
          else: start_prepare(state, session_id, session, target, :tool, ref: ref)

      nil ->
        put_pending_tool_move(state, session_id, target)
    end
  end

  @spec handle_tool_while_prompt_in_flight(
          EditorState.t(),
          String.t(),
          AgentConnection.pending_move_input()
        ) :: EditorState.t()
  defp handle_tool_while_prompt_in_flight(state, session_id, target) do
    {dismissed_pending, state} = dismiss_open_confirm_for_session(state, session_id)
    {retained_confirm, state} = EditorState.pop_pending_project_move_confirm(state, session_id)

    {_, state} =
      state
      |> maybe_publish_superseded_confirm(dismissed_pending || retained_confirm)
      |> flush_resolved_scratch_watches(session_id)

    case resolve_local_session(state, session_id) do
      session when is_pid(session) ->
        if conversation_busy?(state, session_id) do
          state
          |> EditorState.begin_project_move(session_id, make_ref())
          |> put_pending_tool_move(session_id, target)
        else
          start_prepare(state, session_id, session, target, :tool, started_while_in_flight?: true)
        end

      nil ->
        state
        |> EditorState.begin_project_move(session_id, make_ref())
        |> put_pending_tool_move(session_id, target)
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
    case session_id_for_pid(state, session_pid) do
      session_id when is_binary(session_id) ->
        state
        |> EditorState.note_project_move_settled(session_id)
        |> bump_idle_generation(session_id)
        |> resync_pending_folder(session_id)
        |> drain_on_idle_signal(session_id, session_pid)

      _unknown ->
        state
    end
  end

  def run_pending_if_idle(state, _session_pid, _status), do: state

  @doc "Handles background session events that may initiate or drain a queued `move_to_project` move."
  @spec handle_background_event(EditorState.t(), pid() | nil, term()) :: EditorState.t()
  def handle_background_event(
        state,
        session_pid,
        {:move_to_project_requested, session_id, _canonical_path, _create?,
         %MoveBinding{} = binding}
      )
      when is_pid(session_pid) and is_binary(session_id) do
    if resolve_local_session(state, session_id) == session_pid do
      handle_tool_request(state, session_id, binding)
    else
      state
    end
  end

  def handle_background_event(
        state,
        session_pid,
        {:move_to_project_requested, session_id, canonical_path, create?, _invalid}
      )
      when is_pid(session_pid) and is_binary(session_id) and is_binary(canonical_path) do
    if resolve_local_session(state, session_id) == session_pid do
      handle_tool_request(state, session_id, canonical_path, create?)
    else
      state
    end
  end

  def handle_background_event(
        state,
        session_pid,
        {:move_to_project_requested, session_id, canonical_path, create?}
      )
      when is_pid(session_pid) and is_binary(session_id) and is_binary(canonical_path) do
    if resolve_local_session(state, session_id) == session_pid do
      handle_tool_request(state, session_id, canonical_path, create?)
    else
      state
    end
  end

  def handle_background_event(state, session_pid, {event, status})
      when event in [:status_changed, :display_status_changed],
      do: run_pending_if_idle(state, session_pid, status)

  def handle_background_event(state, _session_pid, _event), do: state

  @doc "Returns the map of currently queued tool-requested moves keyed by `session_id`."
  @spec pending_tool_moves(EditorState.t()) :: %{
          optional(String.t()) => AgentConnection.pending_move_input()
        }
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

    early_entry_for_stop = drop_watched_early_entry(early_entry, pending_watches)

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
      early_entry_for_stop,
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
    |> clear_session_attempt_state(session_id)
  end

  @spec drop_watched_early_entry(
          {reference(), String.t(), :unmoved | :unconfirmed} | nil,
          [{reference(), reference() | nil, WorkingFolder.t(), String.t(), :pending}]
        ) :: {reference(), String.t(), :unmoved | :unconfirmed} | nil
  defp drop_watched_early_entry({early_ref, _target, _kind} = entry, pending_watches) do
    if Enum.any?(pending_watches, fn {r, _, _, _, _} -> r == early_ref end),
      do: nil,
      else: entry
  end

  defp drop_watched_early_entry(nil, _pending_watches), do: nil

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
         resync_entry,
         resolved_refs
       ) do
    if MapSet.member?(resolved_refs, early_ref) do
      state
    else
      kind =
        case resync_entry do
          {:retired_executing, ^early_ref, _target_path, _mf?} -> :retired_executing
          _other -> :default
        end

      message = early_exit_stop_message(state, session_id, early_target, kind)

      state
      |> NoticeWorkflow.publish(message)
      |> NoticeWorkflow.publish_failure(message)
      |> MingaEditor.schedule_render(16)
    end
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
         pending_move,
         _restart_entry,
         _stop_in_flight,
         _watches
       )
       when is_binary(pending_move) or is_struct(pending_move, MoveBinding) do
    display = Project.collapse_home(move_input_path(pending_move))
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
    display = Project.collapse_home(move_input_path(target_path))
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
      if confirm_folder_event_async?(state, session_id, session_pid, folder) do
        start_folder_event_confirm(state, session_id, session_pid, folder)
      else
        apply_confirmed_working_folder_changed(state, session_pid, session_id, folder)
      end
    else
      state
    end
  end

  @spec confirm_folder_event_async?(
          EditorState.t(),
          String.t(),
          pid(),
          WorkingFolder.t()
        ) :: boolean()
  defp confirm_folder_event_async?(state, session_id, session_pid, folder) do
    committed_sequence(state, session_id, session_pid) > 0 or
      case Map.get(state.agent_connection.in_flight_project_moves, session_id) do
        {_ref, ^session_pid, _mon, _src, active_target, _mf?, :executing} ->
          committed_target_if_moved(folder, active_target) == nil

        _other ->
          false
      end
  end

  @spec start_folder_event_confirm(EditorState.t(), String.t(), pid(), WorkingFolder.t()) ::
          EditorState.t()
  defp start_folder_event_confirm(state, session_id, session_pid, event_folder) do
    editor = self()

    work = fn ->
      snapshot = safe_working_folder_snapshot(session_pid, [], nil)

      send(
        editor,
        {:project_move_event,
         {:folder_event_confirmed, session_id, session_pid, event_folder, snapshot}}
      )
    end

    case Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, work) do
      {:ok, _worker} -> state
      {:error, _reason} -> state
    end
  end

  @spec apply_confirmed_working_folder_changed(
          EditorState.t(),
          pid(),
          String.t(),
          WorkingFolder.t(),
          boolean()
        ) :: EditorState.t()
  defp apply_confirmed_working_folder_changed(
         state,
         session_pid,
         session_id,
         folder,
         record_seq? \\ true
       ) do
    activate? = not Map.has_key?(pending_tool_moves(state), session_id)

    state
    |> EditorState.confirm_session_folder(session_id)
    |> EditorState.note_conversation_folder_event(session_id)
    |> maybe_record_working_folder_changed_seq(session_id, session_pid, folder, record_seq?)
    |> retire_confirmed_chat_only_watches_for_folder(session_id, folder)
    |> reconcile_committed_folder(session_id, folder, activate_if_active?: activate?)
    |> resolve_folder_with_retained_checks(session_id, folder)
    |> MingaEditor.schedule_render(16)
  end

  @spec maybe_record_working_folder_changed_seq(
          EditorState.t(),
          String.t(),
          pid(),
          WorkingFolder.t(),
          boolean()
        ) :: EditorState.t()
  defp maybe_record_working_folder_changed_seq(state, session_id, session_pid, folder, true),
    do: record_working_folder_changed_seq(state, session_id, session_pid, folder)

  defp maybe_record_working_folder_changed_seq(state, _session_id, _session_pid, _folder, false),
    do: state

  @spec already_settled_at_folder?(EditorState.t(), String.t(), WorkingFolder.t()) :: boolean()
  defp already_settled_at_folder?(state, session_id, observed_folder) do
    not EditorState.folder_unconfirmed?(state, session_id) and
      not EditorState.has_pending_folder_resync?(state, session_id) and
      not EditorState.has_early_exit_scratch_check?(state, session_id) and
      same_recorded_folder?(conversation_project_root(state, session_id), observed_folder)
  end

  @spec same_recorded_folder?(String.t() | nil, WorkingFolder.t()) :: boolean()
  defp same_recorded_folder?(path, {:project, dir}) when is_binary(path),
    do: same_canonical_target?(path, dir)

  defp same_recorded_folder?(path, {:folder, dir}) when is_binary(path),
    do: same_canonical_target?(path, dir)

  defp same_recorded_folder?(nil, {:scratch, _dir}), do: true
  defp same_recorded_folder?(_recorded, _folder), do: false

  @spec same_working_folder?(WorkingFolder.t(), WorkingFolder.t()) :: boolean()
  defp same_working_folder?({kind_a, path_a}, {kind_b, path_b})
       when is_binary(path_a) and is_binary(path_b),
       do: kind_a == kind_b and same_canonical_target?(path_a, path_b)

  defp same_working_folder?(left, right), do: left == right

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

    state =
      state
      |> clear_pid_attempt_state(session_id, old_pid)
      |> reconcile_open_confirm_session(session_id, old_pid, new_pid)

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
         state
         |> clear_in_flight_origin(session_id)
         |> handle_worker_down(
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
         state
         |> clear_in_flight_origin(session_id)
         |> handle_reconcile_down(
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
        live_session = resolve_local_session(state, session_id)

        state =
          if is_pid(live_session) and EditorState.current_project_move?(state, session_id, ref) do
            state
            |> pop_matching_attempt(session_id, live_session, ref)
            |> EditorState.finish_project_move(session_id, ref)
            |> sync_active_workspace_to_conversation(session_id)
          else
            state
          end

        {:handled,
         state
         |> clear_matching_early_exit_check(session_id, ref)
         |> EditorState.clear_retained_entries_for_ref(session_id, ref)
         |> handle_watched_scratch_result(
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
  def receive_event(state, {:open_checked, session_id, session, result}) do
    case {active_local_session(state), result} do
      {{^session_id, ^session}, {:ok, source, canon_prefixes}} ->
        open_prompt_if_still_eligible(state, session_id, source, canon_prefixes)

      {{^session_id, ^session}, {:ok, source}} ->
        open_prompt_if_still_eligible(state, session_id, source, source)

      {{^session_id, ^session}, {:error, reason}} ->
        state
        |> NoticeWorkflow.publish(format_error(reason))
        |> MingaEditor.schedule_render(16)

      _stale ->
        state
    end
  end

  def receive_event(state, {:prepared, attempt, session_id, input, origin, result}) do
    live_matches? = resolve_local_session(state, session_id) == attempt.session
    started_in_flight? = Map.get(attempt, :started_while_in_flight?, false)

    current? =
      EditorState.current_project_move?(state, session_id, attempt.ref) or started_in_flight?

    if live_matches? and current? and not started_in_flight? and
         result == {:error, :session_unavailable} do
      pop_matching_attempt(state, session_id, attempt.session, attempt.ref)
    else
      state =
        state
        |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
        |> EditorState.clear_preparing_project_move(session_id, attempt.ref, attempt.session)

      cond do
        started_in_flight? and live_matches? ->
          handle_started_while_in_flight_prepared(
            state,
            attempt,
            session_id,
            input,
            origin,
            result
          )

        live_matches? and EditorState.current_project_move?(state, session_id, attempt.ref) and
            prepared_origin_current?(state, session_id, attempt.session, origin) ->
          handle_current_prepared(state, attempt, session_id, input, origin, result)

        true ->
          state
      end
    end
  end

  def receive_event(
        state,
        {:prepared, session_id, worker_session, input, origin, ref, attempt_epoch, result}
      ) do
    live_matches? = resolve_local_session(state, session_id) == worker_session
    current? = EditorState.current_project_move?(state, session_id, ref)

    if live_matches? and current? and result == {:error, :session_unavailable} do
      pop_matching_attempt(state, session_id, worker_session, ref)
    else
      state =
        state
        |> pop_matching_attempt(session_id, worker_session, ref)
        |> EditorState.clear_preparing_project_move(session_id, ref, worker_session)

      if live_matches? and current? and
           prepared_origin_current?(state, session_id, worker_session, origin) do
        apply_prepared_event(state, session_id, input, origin, ref, attempt_epoch, result)
      else
        state
      end
    end
  end

  def receive_event(state, {:moved, attempt, session_id, target_path, origin, result}) do
    handle_moved_event(state, attempt, session_id, target_path, origin, result)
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

    state =
      if is_reference(monitor_ref), do: clear_in_flight_origin(state, session_id), else: state

    maybe_demonitor_worker(monitor_ref)
    live_session = resolve_local_session(state, session_id)
    state = pop_matching_attempt(state, session_id, worker_session, ref)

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

  def receive_event(state, {:settled, attempt, session_id, outcome}) do
    local_session = resolve_local_session(state, session_id)
    state = pop_matching_attempt(state, session_id, attempt.session, attempt.ref)

    if local_session == attempt.session do
      state = pop_settled_watch(state, attempt.ref)
      apply_live_settled_outcome(state, attempt, session_id, local_session, outcome)
    else
      handle_restarted_settled_outcome(state, attempt, session_id, outcome)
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

    state =
      if is_reference(monitor_ref), do: clear_in_flight_origin(state, session_id), else: state

    maybe_demonitor_worker(monitor_ref)
    live_session = resolve_local_session(state, session_id)
    state = pop_matching_attempt(state, session_id, worker_session, ref)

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

  def receive_event(
        state,
        {:folder_event_confirmed, session_id, session_pid, event_folder, snapshot}
      ) do
    apply_folder_event_snapshot(state, session_id, session_pid, event_folder, snapshot)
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

  @spec apply_folder_event_snapshot(
          EditorState.t(),
          String.t(),
          pid(),
          WorkingFolder.t(),
          {:ok, term()} | :unavailable
        ) :: EditorState.t()
  defp apply_folder_event_snapshot(
         state,
         session_id,
         session_pid,
         event_folder,
         {:ok, {observed_folder, commit_seq, _receipt}}
       )
       when is_integer(commit_seq) and commit_seq >= 0 do
    if resolve_local_session(state, session_id) == session_pid and
         concrete_working_folder?(observed_folder) do
      current_seq = committed_sequence(state, session_id, session_pid)

      cond do
        commit_seq > current_seq ->
          state
          |> put_committed_sequence(session_id, session_pid, commit_seq)
          |> apply_confirmed_working_folder_changed(
            session_pid,
            session_id,
            observed_folder,
            true
          )

        commit_seq == current_seq and same_working_folder?(observed_folder, event_folder) and
            not (current_seq > 0 and
                     already_settled_at_folder?(state, session_id, observed_folder)) ->
          apply_confirmed_working_folder_changed(
            state,
            session_pid,
            session_id,
            observed_folder,
            current_seq == 0
          )

        true ->
          state
      end
    else
      state
    end
  end

  defp apply_folder_event_snapshot(
         state,
         _session_id,
         _session_pid,
         _event_folder,
         _unavailable
       ),
       do: state

  @spec handle_moved_event(
          EditorState.t(),
          move_attempt(),
          String.t(),
          String.t(),
          origin(),
          execute_result()
        ) :: EditorState.t()
  defp handle_moved_event(state, attempt, session_id, target_path, origin, result) do
    in_flight_entry = Map.get(state.agent_connection.in_flight_project_moves, session_id)

    was_in_flight? =
      EditorState.in_flight_project_move_matches?(state, session_id, attempt.ref, attempt.session)

    {monitor_ref, state} =
      EditorState.clear_in_flight_project_move(state, session_id, attempt.ref, attempt.session)

    state = clear_moved_monitor_origin(state, session_id, monitor_ref)
    maybe_demonitor_worker(monitor_ref)

    ctx = %{
      in_flight_entry: in_flight_entry,
      exited_in_flight?:
        exited_in_flight_move?(result, in_flight_entry, attempt.ref, attempt.session),
      local_session: resolve_local_session(state, session_id),
      active_move?:
        matching_active_attempt?(state, session_id, attempt.session, attempt.ref) or
          EditorState.current_project_move?(state, session_id, attempt.ref) or was_in_flight?
    }

    dispatch_moved_outcome(state, attempt, session_id, target_path, origin, result, ctx)
  end

  @spec clear_moved_monitor_origin(EditorState.t(), String.t(), reference() | nil) ::
          EditorState.t()
  defp clear_moved_monitor_origin(state, session_id, monitor_ref)
       when is_reference(monitor_ref),
       do: clear_in_flight_origin(state, session_id)

  defp clear_moved_monitor_origin(state, _session_id, _monitor_ref), do: state

  @spec dispatch_moved_outcome(
          EditorState.t(),
          move_attempt(),
          String.t(),
          String.t(),
          origin(),
          execute_result(),
          map()
        ) :: EditorState.t()
  defp dispatch_moved_outcome(
         state,
         attempt,
         session_id,
         target_path,
         _origin,
         result,
         %{local_session: local_session}
       )
       when local_session != attempt.session do
    state
    |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
    |> maybe_handle_watched_scratch_moved(
      session_id,
      attempt.ref,
      target_path,
      adapt_live_moved_result(attempt, result)
    )
  end

  defp dispatch_moved_outcome(
         state,
         attempt,
         session_id,
         target_path,
         _origin,
         _result,
         %{
           exited_in_flight?: true,
           in_flight_entry: {ref, _ws, _mon, source, _target, move_files?, _phase}
         }
       ) do
    state
    |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
    |> EditorState.retain_exited_in_flight_move(
      session_id,
      ref,
      source,
      target_path,
      move_files?
    )
  end

  defp dispatch_moved_outcome(
         state,
         attempt,
         session_id,
         _target_path,
         _origin,
         {:ok, canonical, _created?, _move_files?} = result,
         _ctx
       ) do
    apply_committed_move(state, attempt, session_id, canonical, result)
  end

  defp dispatch_moved_outcome(
         state,
         %{committed_canonical: committed_canonical} = attempt,
         session_id,
         _target_path,
         _origin,
         {:error, reason},
         _ctx
       ) do
    apply_committed_move(
      state,
      attempt,
      session_id,
      committed_canonical,
      {:transfer_failed, reason}
    )
  end

  defp dispatch_moved_outcome(
         state,
         attempt,
         session_id,
         target_path,
         origin,
         result,
         %{in_flight_entry: in_flight_entry, active_move?: active_move?}
       ) do
    cond do
      result == {:error, :session_busy} and active_move? ->
        state
        |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
        |> handle_busy_move(
          session_id,
          attempt.session,
          Map.get(attempt, :move_binding) || target_path,
          origin,
          attempt.ref,
          attempt.idle_gen,
          Map.get(attempt, :attempt_epoch, 0)
        )

      match?({:error, _reason}, result) and active_move? ->
        {:error, reason} = result
        move_files? = in_flight_move_files?(in_flight_entry, attempt.ref, attempt.session)

        handle_failed_move(
          state,
          Map.merge(attempt, %{target_path: target_path, move_files?: move_files?}),
          session_id,
          reason
        )

      true ->
        state
        |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
        |> EditorState.prune_attempt_seq_if_unused(attempt.ref)
        |> run_pending_for_session(session_id, attempt.session)
    end
  end

  @spec handle_current_prepared(
          EditorState.t(),
          move_attempt(),
          String.t(),
          String.t(),
          origin(),
          prepare_result()
        ) :: EditorState.t()
  defp handle_current_prepared(
         state,
         attempt,
         session_id,
         _input,
         _origin,
         {:error, :move_timed_out}
       ) do
    state
    |> put_active_attempt(session_id, attempt.session, attempt.ref)
    |> NoticeWorkflow.publish(format_error(:move_timed_out))
    |> MingaEditor.schedule_render(16)
    |> start_settle_probe(attempt, session_id)
  end

  defp handle_current_prepared(state, attempt, session_id, input, origin, result) do
    apply_prepared_result(state, attempt, session_id, input, origin, result)
  end

  @spec handle_started_while_in_flight_prepared(
          EditorState.t(),
          move_attempt(),
          String.t(),
          AgentConnection.pending_move_input(),
          origin(),
          prepare_result()
        ) :: EditorState.t()
  defp handle_started_while_in_flight_prepared(
         state,
         attempt,
         session_id,
         input,
         origin,
         result
       ) do
    if EditorState.current_concurrent_tool_prepare?(state, session_id, attempt.ref) do
      state = EditorState.clear_concurrent_tool_prepare(state, session_id, attempt.ref)

      cond do
        EditorState.in_flight_project_move?(state, session_id) and
            in_flight_origin(state, session_id) == :prompt ->
          handle_prompt_in_flight_concurrent_prepared(
            state,
            attempt,
            session_id,
            input,
            origin,
            result
          )

        EditorState.in_flight_project_move?(state, session_id) ->
          handle_in_flight_concurrent_prepared(state, attempt, session_id, input, result)

        committed_sequence(state, session_id, attempt.session) >
            Map.get(attempt, :committed_seq, 0) ->
          new_ref = make_ref()
          opts = [ref: new_ref, session_call_opts: Map.get(attempt, :session_call_opts, [])]

          state
          |> supersede_pending_move(session_id, new_ref)
          |> start_prepare(session_id, attempt.session, input, origin, opts)

        true ->
          state
          |> supersede_pending_move(session_id, attempt.ref)
          |> handle_current_prepared(attempt, session_id, input, origin, result)
      end
    else
      state
    end
  end

  @spec handle_prompt_in_flight_concurrent_prepared(
          EditorState.t(),
          move_attempt(),
          String.t(),
          AgentConnection.pending_move_input(),
          origin(),
          prepare_result()
        ) :: EditorState.t()
  defp handle_prompt_in_flight_concurrent_prepared(
         state,
         attempt,
         session_id,
         _input,
         _origin,
         {:error, :move_timed_out}
       ) do
    state
    |> put_active_attempt(session_id, attempt.session, attempt.ref)
    |> NoticeWorkflow.publish(format_error(:move_timed_out))
    |> MingaEditor.schedule_render(16)
    |> start_settle_probe(attempt, session_id)
  end

  defp handle_prompt_in_flight_concurrent_prepared(
         state,
         attempt,
         session_id,
         _input,
         origin,
         {:ready, source, target}
       ) do
    canon_prefixes = Map.get(attempt, :source_canon_prefixes)
    session_call_opts = Map.get(attempt, :session_call_opts, [])
    binding = Map.get(attempt, :move_binding)

    cond do
      conversation_busy?(state, session_id) ->
        queue_concurrent_prompt_move(
          state,
          attempt,
          session_id,
          binding || elem(target, 1)
        )

      unreviewed_edits?(state, session_id, canon_prefixes || source) ->
        state
        |> NoticeWorkflow.publish(unreviewed_message(project_label(source)))
        |> MingaEditor.schedule_render(16)

      true ->
        prior_ref =
          case Map.get(state.agent_connection.project_move_requests, session_id) do
            {r, _epoch} -> r
            nil -> nil
          end

        start_execute(
          state,
          session_id,
          attempt.session,
          source,
          target,
          false,
          origin,
          ref: attempt.ref,
          session_call_opts: session_call_opts,
          move_binding: binding,
          keep_in_flight?: true,
          prior_in_flight_ref: prior_ref
        )
    end
  end

  defp handle_prompt_in_flight_concurrent_prepared(
         state,
         attempt,
         session_id,
         _input,
         _origin,
         {:prompt_scratch_confirm, pending}
       ) do
    queue_concurrent_prompt_move(
      state,
      attempt,
      session_id,
      Map.get(pending, :move_binding) || Map.get(attempt, :move_binding) ||
        elem(pending.target, 1)
    )
  end

  defp handle_prompt_in_flight_concurrent_prepared(
         state,
         attempt,
         session_id,
         input,
         _origin,
         {:error, :session_busy}
       ) do
    queue_concurrent_prompt_move(state, attempt, session_id, input)
  end

  defp handle_prompt_in_flight_concurrent_prepared(
         state,
         _attempt,
         _session_id,
         _input,
         _origin,
         {:error, reason}
       ) do
    state
    |> NoticeWorkflow.publish(format_error(reason))
    |> MingaEditor.schedule_render(16)
  end

  @spec queue_concurrent_prompt_move(
          EditorState.t(),
          move_attempt(),
          String.t(),
          AgentConnection.pending_move_input()
        ) :: EditorState.t()
  defp queue_concurrent_prompt_move(state, attempt, session_id, target_path) do
    state
    |> supersede_pending_move(session_id, attempt.ref)
    |> put_pending_tool_move(session_id, target_path)
  end

  @spec handle_in_flight_concurrent_prepared(
          EditorState.t(),
          move_attempt(),
          String.t(),
          AgentConnection.pending_move_input(),
          prepare_result()
        ) :: EditorState.t()
  defp handle_in_flight_concurrent_prepared(
         state,
         attempt,
         session_id,
         _input,
         {:error, :move_timed_out}
       ) do
    state
    |> put_active_attempt(session_id, attempt.session, attempt.ref)
    |> NoticeWorkflow.publish(format_error(:move_timed_out))
    |> MingaEditor.schedule_render(16)
    |> start_settle_probe(attempt, session_id)
  end

  defp handle_in_flight_concurrent_prepared(
         state,
         attempt,
         session_id,
         _input,
         {:ready, _source, target}
       ) do
    state
    |> supersede_pending_move(session_id, attempt.ref)
    |> put_pending_tool_move(
      session_id,
      Map.get(attempt, :move_binding) || elem(target, 1)
    )
  end

  defp handle_in_flight_concurrent_prepared(
         state,
         attempt,
         session_id,
         _input,
         {:prompt_scratch_confirm, %{target: target} = pending}
       ) do
    state
    |> supersede_pending_move(session_id, attempt.ref)
    |> put_pending_tool_move(
      session_id,
      Map.get(pending, :move_binding) || Map.get(attempt, :move_binding) || elem(target, 1)
    )
  end

  defp handle_in_flight_concurrent_prepared(
         state,
         attempt,
         session_id,
         input,
         {:error, :session_busy}
       ) do
    state
    |> supersede_pending_move(session_id, attempt.ref)
    |> put_pending_tool_move(session_id, input)
  end

  defp handle_in_flight_concurrent_prepared(
         state,
         _attempt,
         _session_id,
         _input,
         {:error, reason}
       ) do
    state
    |> NoticeWorkflow.publish(format_error(reason))
    |> MingaEditor.schedule_render(16)
  end

  @spec handle_failed_move(EditorState.t(), move_attempt(), String.t(), move_error()) ::
          EditorState.t()
  defp handle_failed_move(state, attempt, session_id, reason) do
    current_request? = EditorState.current_project_move?(state, session_id, attempt.ref)
    move_files? = Map.get(attempt, :move_files?, false)
    target_path = Map.get(attempt, :target_path)

    if timeout_or_uncertain?(reason) do
      state =
        if reason == :move_timed_out and move_files? and is_binary(target_path) and
             current_request? do
          record_live_timeout_pending(state, session_id, attempt.ref, target_path)
        else
          state
          |> NoticeWorkflow.publish(format_error(reason))
        end

      state
      |> MingaEditor.schedule_render(16)
      |> start_settle_probe(attempt, session_id)
    else
      state = pop_matching_attempt(state, session_id, attempt.session, attempt.ref)

      if current_request? do
        state
        |> EditorState.finish_project_move(session_id, attempt.ref)
        |> sync_active_workspace_to_conversation(session_id)
        |> settle_deferred_checks_after_error(session_id, target_path)
        |> NoticeWorkflow.publish(format_error(reason))
        |> MingaEditor.schedule_render(16)
      else
        state
        |> EditorState.prune_attempt_seq_if_unused(attempt.ref)
        |> settle_deferred_checks_after_error(session_id, nil)
        |> run_pending_for_session(session_id, attempt.session)
        |> MingaEditor.schedule_render(16)
      end
    end
  end

  @spec record_live_timeout_pending(EditorState.t(), String.t(), reference(), String.t()) ::
          EditorState.t()
  defp record_live_timeout_pending(state, session_id, ref, target_path) do
    recorded = conversation_project_root(state, session_id)

    already_committed? =
      not EditorState.folder_unconfirmed?(state, session_id) and is_binary(recorded) and
        same_canonical_target?(recorded, target_path)

    if already_committed? do
      NoticeWorkflow.publish(state, timeout_waiting_message(state, session_id, target_path))
    else
      message = timeout_waiting_message(state, session_id, target_path)

      state
      |> spill_early_exit_scratch_check(session_id, ref, target_path, :unmoved)
      |> spill_or_clear_displaced_resync(session_id, ref)
      |> EditorState.put_pending_folder_resync(
        session_id,
        {:timeout_pending, ref, target_path, true}
      )
      |> NoticeWorkflow.publish(message)
      |> NoticeWorkflow.publish_failure(message, [], id: unresolved_failure_id(session_id, ref))
    end
  end

  @spec settle_uncommitted_attempt(EditorState.t(), move_attempt(), String.t(), pid()) ::
          EditorState.t()
  defp settle_uncommitted_attempt(state, attempt, session_id, local_session) do
    current_request? = EditorState.current_project_move?(state, session_id, attempt.ref)
    move_files? = Map.get(attempt, :move_files?, false)
    target_path = Map.get(attempt, :target_path)

    if is_binary(target_path) and move_files? do
      handle_execute_timeout(state, session_id, target_path, attempt.ref, true, local_session)
    else
      state =
        if current_request? do
          state
          |> EditorState.finish_project_move(session_id, attempt.ref)
          |> sync_active_workspace_to_conversation(session_id)
        else
          state
          |> EditorState.prune_attempt_seq_if_unused(attempt.ref)
          |> run_pending_for_session(session_id, local_session)
        end

      MingaEditor.schedule_render(state, 16)
    end
  end

  @spec exited_in_flight_move?(term(), term(), reference(), pid()) :: boolean()
  defp exited_in_flight_move?(
         result,
         {ref, worker_session, _mon, _src, _target, _mf?, _phase},
         ref,
         worker_session
       ) do
    match?({:error, {:session_exited, _}}, result) or
      result == {:error, :no_session} or
      match?({:error, {:uncertain_commit, _}}, result)
  end

  defp exited_in_flight_move?(_result, _entry, _ref, _worker_session), do: false

  @spec adapt_live_moved_result(move_attempt(), execute_result()) :: safe_execute_result()
  defp adapt_live_moved_result(%{committed_canonical: canonical}, {:error, reason}),
    do: {:committed_with_error, canonical, reason}

  defp adapt_live_moved_result(_attempt, {:error, :move_timed_out}),
    do: {:error, :session_timeout}

  defp adapt_live_moved_result(_attempt, result), do: result

  @spec timeout_or_uncertain?(move_error()) :: boolean()
  defp timeout_or_uncertain?(:move_timed_out), do: true
  defp timeout_or_uncertain?(:session_timeout), do: true
  defp timeout_or_uncertain?({:uncertain_commit, _reason}), do: true
  defp timeout_or_uncertain?(_other), do: false

  @spec apply_prepared_result(
          EditorState.t(),
          move_attempt(),
          String.t(),
          String.t(),
          origin(),
          prepare_result()
        ) :: EditorState.t()
  defp apply_prepared_result(state, attempt, session_id, input, origin, result) do
    case result do
      {:ready, source, target} ->
        apply_ready_prepared(state, attempt, session_id, origin, {source, target})

      {:prompt_scratch_confirm, pending} ->
        pending = Map.put_new(pending, :request_id, attempt.ref)
        apply_scratch_confirm_prepared(state, attempt, session_id, origin, pending)

      {:error, :session_busy} ->
        handle_busy_move(
          state,
          session_id,
          attempt.session,
          input,
          origin,
          attempt.ref,
          attempt.idle_gen,
          Map.get(attempt, :attempt_epoch, 0)
        )

      {:error, reason} ->
        state
        |> EditorState.finish_project_move(session_id, attempt.ref)
        |> sync_active_workspace_to_conversation(session_id)
        |> NoticeWorkflow.publish(format_error(reason))
        |> MingaEditor.schedule_render(16)
    end
  end

  @spec apply_ready_prepared(
          EditorState.t(),
          move_attempt(),
          String.t(),
          origin(),
          {WorkingFolder.t(), WorkingFolder.move_target()}
        ) :: EditorState.t()
  defp apply_ready_prepared(state, attempt, session_id, origin, {source, target}) do
    canon_prefixes = Map.get(attempt, :source_canon_prefixes)
    session_call_opts = Map.get(attempt, :session_call_opts, [])
    binding = Map.get(attempt, :move_binding)
    queued_target = binding || elem(target, 1)

    cond do
      EditorState.in_flight_project_move?(state, session_id) ->
        defer_while_in_flight(state, session_id, queued_target, origin, attempt.ref)

      conversation_busy?(state, session_id) ->
        handle_busy_move(
          state,
          session_id,
          attempt.session,
          queued_target,
          origin,
          attempt.ref,
          attempt.idle_gen,
          Map.get(attempt, :attempt_epoch, 0)
        )

      unreviewed_edits?(state, session_id, canon_prefixes || source) ->
        state
        |> EditorState.finish_project_move(session_id, attempt.ref)
        |> sync_active_workspace_to_conversation(session_id)
        |> NoticeWorkflow.publish(unreviewed_message(project_label(source)))
        |> MingaEditor.schedule_render(16)

      true ->
        start_execute(
          state,
          session_id,
          attempt.session,
          source,
          target,
          false,
          origin,
          ref: attempt.ref,
          session_call_opts: session_call_opts,
          move_binding: binding
        )
    end
  end

  @spec apply_scratch_confirm_prepared(
          EditorState.t(),
          move_attempt(),
          String.t(),
          origin(),
          pending_target()
        ) :: EditorState.t()
  defp apply_scratch_confirm_prepared(state, attempt, session_id, origin, pending) do
    canon_prefixes = Map.get(attempt, :source_canon_prefixes)
    pending_scope = Map.get(pending, :source_canon_prefixes) || canon_prefixes || pending.source

    queued_target =
      Map.get(pending, :move_binding) || Map.get(attempt, :move_binding) ||
        elem(pending.target, 1)

    cond do
      EditorState.in_flight_project_move?(state, session_id) ->
        defer_while_in_flight(state, session_id, queued_target, origin, attempt.ref)

      conversation_busy?(state, session_id) ->
        handle_busy_move(
          state,
          session_id,
          attempt.session,
          queued_target,
          origin,
          attempt.ref,
          attempt.idle_gen,
          Map.get(attempt, :attempt_epoch, 0)
        )

      unreviewed_edits?(state, session_id, pending_scope) ->
        state
        |> EditorState.finish_project_move(session_id, attempt.ref)
        |> sync_active_workspace_to_conversation(session_id)
        |> NoticeWorkflow.publish(unreviewed_message(project_label(pending.source)))
        |> MingaEditor.schedule_render(16)

      true ->
        state
        |> present_or_retain_confirm(pending, notify_if_blocked?: true)
        |> MingaEditor.schedule_render(16)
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
  @spec create_project_io(String.t(), keyword()) :: create_result()
  def create_project_io(input, opts \\ []) when is_binary(input) do
    with {:ok, target} <- WorkingFolder.validate_move_target(input) do
      ensure_project_dir(target, opts)
    end
  end

  @doc "Worker-safe eligibility check before opening the `SPC m p` prompt."
  @spec check_open_eligibility(String.t(), pid(), review_context()) ::
          {:ok, WorkingFolder.t()} | {:error, move_error()}
  def check_open_eligibility(session_id, session, review_context) do
    with :ok <- ensure_session_idle(session),
         {:ok, source} <- fetch_movable_folder(session),
         :ok <- ensure_no_unreviewed_edits(session_id, source, review_context) do
      {:ok, source}
    end
  end

  @doc "Worker-safe preparation: checks turn activity, reads the session's folder, checks task-scoped review state, validates the target, and checks scratch entries and collisions."
  @spec prepare_move(String.t(), pid(), String.t(), origin(), review_context()) ::
          prepare_result()
  def prepare_move(
        session_id,
        session,
        input,
        origin,
        review_context \\ default_review_context()
      ) do
    with :ok <- ensure_session_idle(session),
         {:ok, source} <- fetch_movable_folder(session),
         :ok <- ensure_no_unreviewed_edits(session_id, source, review_context),
         {:ok, target} <- WorkingFolder.validate_move_target(input) do
      classify_prepared_move(session_id, session, source, target, origin, nil)
    end
  end

  @doc "Worker-safe preparation for a tool-approved move binding: re-validates the pinned destination and creation status."
  @spec prepare_bound_move(String.t(), pid(), MoveBinding.t(), review_context()) ::
          prepare_result()
  def prepare_bound_move(
        session_id,
        session,
        %MoveBinding{} = binding,
        review_context \\ default_review_context()
      ) do
    with :ok <- ensure_session_idle(session),
         {:ok, source} <- fetch_movable_folder(session),
         :ok <- ensure_no_unreviewed_edits(session_id, source, review_context),
         :ok <- validate_bound_target(session, session_id, binding),
         :ok <- ensure_different_destination(source, binding.target, binding.identity) do
      classify_prepared_move(session_id, session, source, binding.target, :tool, binding)
    end
  end

  @doc """
  Worker-safe move execution.

  Captures the Session's eligibility fence, checks task-scoped review state before creating directories, stages `git init` privately and re-checks with a refreshed editor review snapshot before publishing or calling `Session.change_working_folder/3`. Missing directories are created with `File.mkdir/1` and only owned files/empty directories verified by `FileIdentity` are removed if a pre-commit check or folder change refuses. Always calls `Session.change_working_folder/3` BEFORE moving or deleting scratch files, and never cleans up the target directory once `Session.change_working_folder/3` succeeds.
  """
  @spec execute_move_io(
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          boolean(),
          keyword()
        ) :: execute_result()
  def execute_move_io(session, source, target, move_files?, opts \\ []) do
    {result, _commit_meta} =
      execute_move_io_with_receipt(session, source, target, move_files?, opts)

    result
  end

  @spec execute_move_io_with_receipt(
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          boolean(),
          keyword()
        ) ::
          {execute_result(),
           %{
             optional(:commit_receipt) => Session.move_commit_receipt(),
             optional(:committed_canonical) => String.t(),
             optional(:superseded_commit?) => boolean(),
             optional(:pending_settlement) => map()
           }
           | nil}
  defp execute_move_io_with_receipt(session, source, target, move_files?, opts) do
    commit_token = Keyword.get(opts, :commit_token) || make_ref()
    binding = Keyword.get(opts, :move_binding)

    {target, opts} =
      if match?(%MoveBinding{}, binding) do
        {binding.target, opts}
      else
        {target, opts}
      end

    opts = Keyword.put(opts, :commit_token, commit_token)

    with :ok <- preflight_bound_execute(session, source, target, binding, opts),
         {:ok, fence} <- fetch_move_fence(session, source),
         :ok <- ensure_unreviewed_clean(opts[:session_id], source, opts[:review_context]),
         :ok <- preflight_scratch_collision(source, target, move_files?),
         {:ok, source_identity} <- capture_source_identity(source, move_files?),
         opts = Keyword.put(opts, :source_identity, source_identity),
         {:ok, canonical, created?, commit_receipt, dest_check, observed_folder} <-
           prepare_target_and_commit(session, source, fence, target, opts) do
      new_folder = WorkingFolder.at(canonical)
      superseded? = superseded_observation?(observed_folder, new_folder)

      {post_commit_finalize(
         source,
         canonical,
         created?,
         move_files?,
         dest_check,
         superseded?,
         observed_folder,
         opts
       ),
       %{
         commit_receipt: commit_receipt,
         committed_canonical: canonical,
         superseded_commit?: superseded?
       }}
    else
      {:uncertain_settlement, reason, settlement} ->
        pending =
          Map.merge(settlement, %{
            source: source,
            move_files?: move_files?,
            commit_token: commit_token
          })

        {{:error, reason}, %{pending_settlement: pending}}

      {:error, _reason} = error ->
        {error, nil}
    end
  end

  @spec preflight_bound_execute(
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          MoveBinding.t() | nil,
          keyword()
        ) :: :ok | {:error, move_error()}
  defp preflight_bound_execute(_session, _source, _target, nil, _opts), do: :ok

  defp preflight_bound_execute(session, source, _target, %MoveBinding{} = binding, opts) do
    session_id = Keyword.get(opts, :session_id)

    with :ok <- verify_origin_session(session, session_id, source),
         :ok <- validate_bound_target(session, session_id, binding) do
      ensure_different_destination(source, binding.target, binding.identity)
    end
  end

  @doc """
  Creates the target directory with `git init` when `target` is `{:create, path}`, or returns `{:ok, path, false}` when it already exists.
  """
  @spec ensure_project_dir(WorkingFolder.move_target(), keyword()) :: create_result()
  def ensure_project_dir(target, opts \\ [])

  def ensure_project_dir({:existing, canonical}, opts) do
    coord = move_coordinator(opts)
    timeout = Keyword.get(opts, :lock_timeout, 30_000)

    case MoveCoordinator.confirm_adopted(resolve_canonical_dir(canonical), nil, coord, timeout) do
      :ok ->
        {:ok, canonical, false}

      {:error, :missing_directory} ->
        {:error, {:missing_directory, canonical}}

      {:error, :coordinator_unavailable} ->
        {:error, {:coordinator_unavailable, canonical}}
    end
  end

  def ensure_project_dir({:create, path}, opts) do
    coord = move_coordinator(opts)
    timeout = Keyword.get(opts, :lock_timeout, 30_000)

    try do
      MoveCoordinator.with_lock(
        canonical_target_key(path),
        fn coord_pid -> create_locked_project_dir(path, coord_pid) end,
        coord,
        timeout
      )
    catch
      :exit, _reason ->
        {:error, {:coordinator_unavailable, path}}
    end
  end

  @spec create_locked_project_dir(String.t(), pid() | nil) :: create_result()
  defp create_locked_project_dir(path, nil), do: {:error, {:coordinator_unavailable, path}}

  defp create_locked_project_dir(path, coord_pid) when is_pid(coord_pid) do
    with {:ok, created_dirs} <- create_missing_dirs(path) do
      canonical = resolve_canonical_dir(path)

      with :ok <- git_init(path),
           :ok <- MoveCoordinator.record_adopted(canonical, nil, coord_pid) do
        {:ok, canonical, created_dirs != []}
      else
        {:error, :missing_directory} ->
          {:error, {:missing_directory, path}}

        {:error, :coordinator_unavailable} ->
          {:error, {:coordinator_unavailable, path}}

        {:error, _reason} = error ->
          cleanup_created_dirs(created_dirs)
          error
      end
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
  @spec move_scratch_files(String.t(), String.t(), keyword()) :: :ok | {:error, move_error()}
  def move_scratch_files(scratch_dir, target_dir, opts \\ []) when is_list(opts) do
    ops = transfer_ops_from_opts(opts)
    source_identity = Keyword.get(opts, :source_identity)
    target_identity = Keyword.get(opts, :target_identity)

    with {:ok, manifest} <-
           freeze_transfer_manifest(scratch_dir, target_dir, target_identity),
         :ok <-
           finalize_frozen_scratch_entries(
             scratch_dir,
             target_dir,
             manifest,
             source_identity,
             target_identity,
             ops
           ) do
      _ = cleanup_scratch_after_commit({:scratch, scratch_dir}, target_dir)
      :ok
    end
  end

  @spec finalize_frozen_scratch_entries(
          String.t(),
          String.t(),
          transfer_manifest() | nil,
          FileIdentity.t() | nil,
          FileIdentity.t() | nil,
          transfer_ops()
        ) :: :ok | {:error, move_error()}
  defp finalize_frozen_scratch_entries(
         scratch_dir,
         _target_dir,
         nil,
         _source_identity,
         _target_identity,
         _ops
       ),
       do: verify_scratch_drained(scratch_dir)

  defp finalize_frozen_scratch_entries(
         scratch_dir,
         target_dir,
         %{entries: entries},
         source_identity,
         target_identity,
         ops
       ) do
    with {:ok, _rollback} <-
           move_scratch_entries(
             scratch_dir,
             target_dir,
             entries,
             source_identity,
             target_identity,
             ops
           ) do
      :ok
    end
  end

  @spec move_scratch_entries(
          String.t(),
          String.t(),
          [String.t()],
          FileIdentity.t() | nil,
          FileIdentity.t() | nil,
          transfer_ops()
        ) :: {:ok, (-> :ok | :retain_target)} | {:error, move_error()}
  defp move_scratch_entries(
         scratch_dir,
         target_dir,
         entries,
         source_identity,
         target_identity,
         ops
       ) do
    ctx = %{
      scratch_dir: scratch_dir,
      source_identity: source_identity,
      target_dir: target_dir,
      target_identity: target_identity,
      ops: ops
    }

    with :ok <- find_collision(entries, target_dir),
         {:ok, moved} <- transfer_entries(entries, ctx),
         :ok <- verify_drained_with_rollback(scratch_dir, moved, ctx) do
      {:ok, fn -> rollback_transfer(moved, ctx) end}
    else
      {:error, {:retain_target_failure, inner_reason}} ->
        {:error, {:retain_target_failure, inner_reason, target_dir}}

      {:error, reason} ->
        normalize_scratch_transfer_error(scratch_dir, reason)
    end
  end

  @spec verify_drained_with_rollback(String.t(), [moved_entry()], transfer_ctx()) ::
          :ok | {:error, move_error()}
  defp verify_drained_with_rollback(scratch_dir, moved, ctx) do
    case verify_scratch_drained(scratch_dir) do
      :ok ->
        :ok

      {:error, reason} ->
        case rollback_transfer(moved, ctx) do
          :ok -> {:error, reason}
          :retain_target -> {:error, {:retain_target_failure, reason}}
        end
    end
  end

  @doc "Captures the editor-side review inventory snapshot for `session_id`."
  @spec review_context(EditorState.t(), String.t()) :: review_context()
  def review_context(state, session_id) when is_binary(session_id) do
    capture_review_context(state, session_id)
  end

  @doc "Returns true when `session_id` has unreviewed edits in the displayed or retained-tab task review (resident editor state, non-blocking)."
  @spec unreviewed_edits?(EditorState.t(), String.t()) :: boolean()
  def unreviewed_edits?(state, session_id) when is_binary(session_id) do
    tab_bar = Runtime.traditional_tab_bar(state.shell_runtime)

    TaskReviewWorkflow.pending_for_task?(state.workspace, session_id) or
      TaskReviewWorkflow.pending_for_task_in_tabs?(tab_bar, session_id)
  end

  @doc "Returns true when `session_id` has displayed unreviewed edits inside `source` or pre-resolved `canon_prefixes`."
  @spec unreviewed_edits?(EditorState.t(), String.t(), WorkingFolder.t() | [String.t()]) ::
          boolean()
  def unreviewed_edits?(state, session_id, canon_prefixes)
      when is_binary(session_id) and is_list(canon_prefixes) do
    case displayed_pending_paths(state, session_id) do
      [] -> false
      paths -> Enum.any?(paths, &path_in_prefixes?(&1, canon_prefixes))
    end
  end

  def unreviewed_edits?(state, session_id, source) when is_binary(session_id) do
    case displayed_pending_paths(state, session_id) do
      [] ->
        false

      paths ->
        canon_prefixes = fallback_editor_canon_prefixes(source)
        Enum.any?(paths, &path_in_prefixes?(&1, canon_prefixes))
    end
  end

  @spec displayed_pending_paths(EditorState.t(), String.t()) :: [String.t()]
  defp displayed_pending_paths(state, session_id) do
    tab_bar = Runtime.traditional_tab_bar(state.shell_runtime)

    TaskReviewWorkflow.pending_paths_for_task(state.workspace, session_id) ++
      TaskReviewWorkflow.pending_paths_for_task_in_tabs(tab_bar, session_id)
  end

  @doc "Returns true when `session` currently has an in-flight move-to-project preparation or commit."
  @spec moving_session?(EditorState.t(), pid() | nil) :: boolean()
  def moving_session?(state, session) when is_pid(session) do
    case Conversations.id_for_session(state, session) do
      session_id when is_binary(session_id) ->
        active_attempt_for_session?(state, session_id, session) or
          in_flight_for_session_pid?(state, session_id, session) or
          preparing_for_session_pid?(state, session_id, session)

      _unknown ->
        false
    end
  end

  def moving_session?(_state, _session), do: false

  @spec active_attempt_for_session?(EditorState.t(), String.t(), pid()) :: boolean()
  defp active_attempt_for_session?(state, session_id, session) do
    case state |> feature_map(@active_attempt_key) |> Map.get({session_id, session}) do
      %MapSet{} = refs -> MapSet.size(refs) > 0
      _other -> false
    end
  end

  @spec in_flight_for_session_pid?(EditorState.t(), String.t(), pid()) :: boolean()
  defp in_flight_for_session_pid?(state, session_id, session) do
    match?(
      {_ref, ^session, _mon, _src, _target, _mf?, _phase},
      Map.get(state.agent_connection.in_flight_project_moves, session_id)
    )
  end

  @spec preparing_for_session_pid?(EditorState.t(), String.t(), pid()) :: boolean()
  defp preparing_for_session_pid?(state, session_id, session) do
    match?(
      {_ref, ^session, _input, _origin},
      Map.get(state.agent_connection.preparing_project_moves, session_id)
    )
  end

  @doc "Formats any move or project-creation error as a single user-facing sentence."
  @spec format_error(move_error()) :: String.t()
  def format_error(:session_busy), do: @busy_message
  def format_error(:no_session), do: "Open a local agent chat to move it to a project."
  def format_error(:same_directory), do: "Conversation is already in that folder."

  def format_error(:session_changed),
    do: "Move cancelled because this conversation was replaced before execution."

  def format_error(:source_folder_changed),
    do: "Move cancelled because the conversation's working folder changed before execution."

  def format_error(:move_target_changed),
    do:
      "Destination or its creation status changed after approval; chat stayed in its original folder. Request a new move to approve it."

  def format_error(:session_unavailable), do: "Open a local agent chat to move it to a project."

  def format_error(:session_timeout),
    do: "Could not move chat to project: the chat session timed out."

  def format_error({:session_exited, _reason}),
    do: "Open a local agent chat to move it to a project."

  def format_error(:stale_move),
    do: "Could not move chat because its conversation state changed. Try SPC m p again."

  def format_error(:move_timed_out),
    do:
      "Timed out waiting for the chat session to finish moving. Check the current folder before retrying."

  def format_error({:uncertain_commit, reason}) do
    sanitized = sanitize_exit_reason(reason)

    "Could not confirm whether the chat finished moving (#{inspect(sanitized)}). Check the current folder before retrying."
  end

  def format_error({:snapshot_commit_uncertain, reason}),
    do:
      "Could not confirm the saved folder after moving (#{inspect(reason)}). Kept the destination directory intact; check the chat folder before retrying."

  def format_error({:snapshot_commit_reverted, reason}),
    do:
      "Could not finish saving the conversation (#{inspect(reason)}). The chat stayed in its source folder."

  def format_error({:unreviewed_edits, label}), do: unreviewed_message(label)

  def format_error({:review_unavailable, label}),
    do:
      "Could not check pending changes in #{label} because persisted review state is unreadable."

  def format_error({:coordinator_unavailable, path}),
    do: "Could not coordinate project at #{Project.collapse_home(path)}. Try again."

  def format_error({:missing_directory, path}),
    do: "#{Project.collapse_home(path)} no longer exists. Submit again to create it."

  def format_error({:destination_changed, path}),
    do:
      "Destination #{Project.collapse_home(path)} changed or disappeared before the move completed."

  def format_error({:superseded_scratch_transfer, {:scratch, scratch_dir}, observed}) do
    current_label =
      case WorkingFolder.root(observed) do
        root when is_binary(root) -> Project.collapse_home(root)
        nil -> "another folder"
      end

    "chat moved on to #{current_label}, so scratch files remain in #{Project.collapse_home(scratch_dir)}."
  end

  def format_error({:before_commit_failed, reason}),
    do: "Could not validate pending changes before moving chat (#{inspect(reason)})."

  def format_error({:collision, path}),
    do: "Cannot move scratch files: #{Project.collapse_home(path)} already exists."

  def format_error({:mkdir_failed, path, reason}),
    do: "Could not create #{Project.collapse_home(path)}: #{inspect(reason)}"

  def format_error({:git_init_failed, path, output}),
    do: "Created #{Project.collapse_home(path)}, but git init failed: #{String.trim(output)}"

  def format_error({:file_move_failed, path, reason}),
    do: "Could not move files from #{Project.collapse_home(path)}: #{inspect(reason)}"

  def format_error({:retain_target_failure, reason, target_dir}),
    do:
      "#{format_error(reason)} Moved files could not be safely restored to scratch; last known destination path is #{Project.collapse_home(target_dir)}."

  def format_error({:staged_cleanup_failed, stage, reason}),
    do:
      "#{format_error(reason)} Staged transfer data could not be cleaned up at #{Project.collapse_home(stage)}."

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
        handle_busy_move(
          state,
          session_id,
          resolve_local_session(state, session_id),
          target_path,
          origin,
          ref,
          nil,
          attempt_epoch
        )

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
        |> spill_or_clear_displaced_resync(session_id, ref)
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
      |> spill_or_clear_displaced_resync(session_id, ref)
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

  @spec spill_or_clear_displaced_resync(EditorState.t(), String.t(), reference() | nil) ::
          EditorState.t()
  defp spill_or_clear_displaced_resync(state, session_id, current_ref \\ nil) do
    case EditorState.pop_pending_folder_resync(state, session_id) do
      {{:timeout_pending, older_ref, _older_target, _older_mf?}, next_state}
      when older_ref == current_ref ->
        next_state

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

  @spec start_open_check(EditorState.t(), String.t(), pid()) :: EditorState.t()
  defp start_open_check(state, session_id, session) do
    editor = self()
    review_context = capture_review_context(state, session_id)

    work = fn ->
      result =
        case check_open_eligibility(session_id, session, review_context) do
          {:ok, source} -> {:ok, source, source_canon_prefixes(source)}
          {:error, _reason} = error -> error
        end

      send(editor, {:project_move_event, {:open_checked, session_id, session, result}})
    end

    start_task(state, work, "Could not start move-to-project check.", nil)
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
    display = Project.collapse_home(move_input_path(target_path))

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

    if is_nil(queued_target) do
      state
    else
      display = Project.collapse_home(move_input_path(queued_target))

      message =
        "Could not confirm chat turn status for #{display} after the chat session restarted; queued move was not run."

      state
      |> NoticeWorkflow.publish(message)
      |> NoticeWorkflow.publish_failure(message)
      |> MingaEditor.schedule_render(16)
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
    if mf? and pending_watch_for_ref?(state, timeout_ref) do
      state = clear_matching_early_exit_check(state, session_id, timeout_ref)

      message =
        case committed_target_if_moved(folder, target_path) do
          committed_target when is_binary(committed_target) ->
            "Moved chat to #{Project.collapse_home(committed_target)}; waiting for scratch file transfer to finish."

          nil ->
            "Waiting for earlier move to #{Project.collapse_home(target_path)} to finish settling."
        end

      state
      |> NoticeWorkflow.publish(message)
      |> NoticeWorkflow.publish_failure(message, [],
        id: unresolved_failure_id(session_id, timeout_ref)
      )
    else
      state =
        state
        |> retire_unresolved_failure(session_id, timeout_ref)
        |> EditorState.prune_attempt_seq_if_unused(timeout_ref)

      case {committed_target_if_moved(folder, target_path), mf?} do
        {committed_target, false} when is_binary(committed_target) ->
          NoticeWorkflow.publish(
            state,
            "Moved chat to #{Project.collapse_home(committed_target)}."
          )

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
    cond do
      newer_in_flight_move_to?(state, session_id, early_ref, committed_target) ->
        state

      pending_watch_for_ref?(state, early_ref) ->
        {_popped, state} = EditorState.pop_early_exit_scratch_check(state, session_id)

        message =
          "Moved chat to #{Project.collapse_home(committed_target)}; waiting for scratch file transfer to finish."

        state
        |> NoticeWorkflow.publish(message)
        |> NoticeWorkflow.publish_failure(message, [],
          id: unresolved_failure_id(session_id, early_ref)
        )

      true ->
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
    cond do
      pending_watch_for_ref?(state, early_ref) ->
        {state, early_ref}

      committed_target = committed_target_if_moved(committed, early_target) ->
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

      true ->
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
        "Move to #{Project.collapse_home(move_input_path(target_path))} was interrupted when the chat session restarted."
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

    seq_source =
      case resync_entry do
        {:timeout_pending, timeout_ref, target_path, _mf?} ->
          if committed_target_if_moved(committed, target_path) != nil,
            do: {:ref, timeout_ref},
            else: {:seq, reconcile_seq}

        _other ->
          {:seq, reconcile_seq}
      end

    state =
      state
      |> reconcile_restart_folder_with_seq(
        session_id,
        committed,
        folder_fresh?,
        not pending? or conversation_busy?(state, session_id),
        seq_source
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
          AgentConnection.pending_move_input(),
          origin(),
          reference(),
          non_neg_integer(),
          prepare_result()
        ) :: EditorState.t()
  defp apply_prepared_event(state, session_id, input, origin, ref, attempt_epoch, result) do
    binding = move_input_binding(input)

    case result do
      {:ready, source, target} ->
        execute_prepared_move(
          state,
          session_id,
          source,
          target,
          origin,
          ref,
          attempt_epoch,
          binding
        )

      {:prompt_scratch_confirm, pending} ->
        pending = Map.put_new(pending, :request_id, ref)
        handle_prepared_scratch_confirm(state, session_id, pending, origin, ref, attempt_epoch)

      {:error, :session_busy} ->
        handle_busy_move(
          state,
          session_id,
          resolve_local_session(state, session_id),
          input,
          origin,
          ref,
          nil,
          attempt_epoch
        )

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
    queued_target = Map.get(pending, :move_binding) || elem(pending.target, 1)

    cond do
      EditorState.in_flight_project_move?(state, session_id) ->
        defer_while_in_flight(state, session_id, queued_target, origin, ref)

      conversation_busy?(state, session_id) ->
        handle_busy_move(
          state,
          session_id,
          resolve_local_session(state, session_id),
          queued_target,
          origin,
          ref,
          nil,
          attempt_epoch
        )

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
          non_neg_integer(),
          MoveBinding.t() | nil
        ) :: EditorState.t()
  defp execute_prepared_move(
         state,
         session_id,
         source,
         target,
         origin,
         ref,
         attempt_epoch,
         binding
       ) do
    queued_target = binding || elem(target, 1)

    cond do
      EditorState.in_flight_project_move?(state, session_id) ->
        defer_while_in_flight(state, session_id, queued_target, origin, ref)

      conversation_busy?(state, session_id) ->
        handle_busy_move(
          state,
          session_id,
          resolve_local_session(state, session_id),
          queued_target,
          origin,
          ref,
          nil,
          attempt_epoch
        )

      live_session = resolve_local_session(state, session_id) ->
        start_execute(state, session_id, live_session, source, target, false, origin,
          ref: ref,
          move_binding: binding
        )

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
          AgentConnection.pending_move_input(),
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
          reference() | nil,
          keyword()
        ) :: EditorState.t()
  defp execute_confirmed_scratch_move(state, pending, move_files?, request_id, opts) do
    {_popped, state} = EditorState.pop_pending_project_move_confirm(state, pending.session_id)

    case resolve_local_session(state, pending.session_id) do
      live_session when is_pid(live_session) ->
        run_confirmed_scratch_move(state, pending, live_session, move_files?, request_id, opts)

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
          reference() | nil,
          keyword()
        ) :: EditorState.t()
  defp run_confirmed_scratch_move(state, pending, live_session, move_files?, request_id, opts) do
    {ref, attempt_epoch, state} = ensure_request_attempt(state, pending.session_id, request_id)
    pending_scope = Map.get(pending, :source_canon_prefixes, pending.source)
    binding = Map.get(pending, :move_binding)
    queued_target = binding || elem(pending.target, 1)

    cond do
      EditorState.in_flight_project_move?(state, pending.session_id) ->
        defer_while_in_flight(
          state,
          pending.session_id,
          queued_target,
          pending.origin,
          ref
        )

      conversation_busy?(state, pending.session_id) ->
        handle_busy_move(
          state,
          pending.session_id,
          live_session,
          queued_target,
          pending.origin,
          ref,
          nil,
          attempt_epoch
        )

      unreviewed_edits?(state, pending.session_id, pending_scope) ->
        state
        |> clear_request_state(pending.session_id, ref)
        |> sync_active_workspace_to_conversation(pending.session_id)
        |> NoticeWorkflow.publish(unreviewed_message(project_label(pending.source)))

      true ->
        execute_opts = [
          ref: ref,
          move_binding: binding,
          session_call_opts: Keyword.get(opts, :session_call_opts, [])
        ]

        start_execute(
          state,
          pending.session_id,
          live_session,
          pending.source,
          pending.target,
          move_files?,
          pending.origin,
          execute_opts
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
          AgentConnection.pending_move_input(),
          origin(),
          keyword()
        ) :: EditorState.t()
  defp start_prepare(state, session_id, session, input, origin, opts) do
    editor = self()
    review_context = capture_review_context(state, session_id)
    explicit_ref = Keyword.get(opts, :ref)

    {attempt_epoch, state} =
      if is_reference(explicit_ref) do
        {_ref, epoch, next_state} = EditorState.ensure_project_move_attempt(state, session_id)
        {epoch, next_state}
      else
        {0, state}
      end

    started_in_flight? = Keyword.get(opts, :started_while_in_flight?, false)

    attempt =
      state
      |> new_move_attempt(session_id, session)
      |> then(fn base ->
        if is_reference(explicit_ref), do: %{base | ref: explicit_ref}, else: base
      end)
      |> Map.put(:attempt_epoch, attempt_epoch)
      |> Map.put(:committed_seq, committed_sequence(state, session_id, session))
      |> maybe_put_move_binding(move_input_binding(input))
      |> maybe_put_started_while_in_flight(started_in_flight?)
      |> maybe_put_session_call_opts(Keyword.get(opts, :session_call_opts, []))

    state = put_active_attempt(state, session_id, session, attempt.ref)

    state =
      if started_in_flight?,
        do: EditorState.start_concurrent_tool_prepare(state, session_id, attempt.ref),
        else: state

    work = fn ->
      result =
        case run_prepare_safely(session_id, session, input, origin, review_context) do
          {:prompt_scratch_confirm, pending} ->
            {:prompt_scratch_confirm, Map.put(pending, :request_id, attempt.ref)}

          other ->
            other
        end

      attempt = attach_source_prefixes(attempt, result)

      send(
        editor,
        {:project_move_event, {:prepared, attempt, session_id, input, origin, result}}
      )
    end

    case Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, work) do
      {:ok, _worker} ->
        EditorState.start_preparing_project_move(
          state,
          session_id,
          attempt.ref,
          session,
          input,
          origin
        )

      {:error, _reason} ->
        state
        |> pop_matching_attempt(session_id, session, attempt.ref)
        |> maybe_finish_prepare_failure(
          session_id,
          attempt.ref,
          started_in_flight?
        )
        |> NoticeWorkflow.publish("Could not start move-to-project check.")
        |> MingaEditor.schedule_render(16)
    end
  end

  @spec maybe_put_started_while_in_flight(move_attempt(), boolean()) :: move_attempt()
  defp maybe_put_started_while_in_flight(attempt, true),
    do: Map.put(attempt, :started_while_in_flight?, true)

  defp maybe_put_started_while_in_flight(attempt, false), do: attempt

  @spec maybe_finish_prepare_failure(EditorState.t(), String.t(), reference(), boolean()) ::
          EditorState.t()
  defp maybe_finish_prepare_failure(state, session_id, ref, true),
    do: EditorState.clear_concurrent_tool_prepare(state, session_id, ref)

  defp maybe_finish_prepare_failure(state, session_id, ref, false) do
    state
    |> EditorState.finish_project_move(session_id, ref)
    |> sync_active_workspace_to_conversation(session_id)
  end

  @spec start_execute(
          EditorState.t(),
          String.t(),
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          boolean(),
          origin(),
          keyword()
        ) :: EditorState.t()
  defp start_execute(
         state,
         session_id,
         session,
         source,
         target,
         move_files?,
         origin,
         opts
       ) do
    editor = self()
    target_path = elem(target, 1)
    review_context = capture_review_context(state, session_id)
    explicit_ref = Keyword.get(opts, :ref)

    {ref, state} =
      if is_reference(explicit_ref) do
        {explicit_ref, state}
      else
        {next_ref, _epoch, next_state} = ensure_request_attempt(state, session_id, nil)
        {next_ref, next_state}
      end

    session_call_opts = Keyword.get(opts, :session_call_opts, [])
    binding = Keyword.get(opts, :move_binding)

    attempt =
      %{new_move_attempt(state, session_id, session) | ref: ref}
      |> Map.put(:target_path, target_path)
      |> Map.put(:move_files?, move_files?)
      |> maybe_put_move_binding(binding)
      |> then(fn base ->
        case Keyword.get(opts, :prior_in_flight_ref) do
          r when is_reference(r) -> Map.put(base, :prior_in_flight_ref, r)
          _ -> base
        end
      end)

    state = put_active_attempt(state, session_id, session, attempt.ref)

    commit_token = make_ref()

    execute_opts =
      [session_id: session_id, review_context: review_context, commit_token: commit_token]
      |> then(fn base ->
        if is_struct(binding, MoveBinding),
          do: Keyword.put(base, :move_binding, binding),
          else: base
      end)
      |> then(fn base ->
        if session_call_opts == [],
          do: base,
          else: Keyword.put(base, :session_call_opts, session_call_opts)
      end)

    work = fn ->
      {result, commit_meta} =
        execute_move_io_with_receipt(session, source, target, move_files?, execute_opts)

      attempt =
        if is_map(commit_meta),
          do: Map.merge(attempt, commit_meta),
          else: attempt

      send(
        editor,
        {:project_move_event, {:moved, attempt, session_id, target_path, origin, result}}
      )
    end

    case Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, work) do
      {:ok, worker_pid} ->
        if Keyword.get(opts, :keep_in_flight?, false) do
          state
        else
          monitor_ref = Process.monitor(worker_pid)

          state
          |> put_in_flight_origin(session_id, origin)
          |> EditorState.start_in_flight_project_move(
            session_id,
            {attempt.ref, session, monitor_ref},
            {source, target_path, move_files?}
          )
        end

      {:error, _reason} ->
        state
        |> pop_matching_attempt(session_id, session, attempt.ref)
        |> maybe_finish_prepare_failure(
          session_id,
          attempt.ref,
          Keyword.get(opts, :keep_in_flight?, false)
        )
        |> NoticeWorkflow.publish("Could not start move to project.")
        |> MingaEditor.schedule_render(16)
    end
  end

  @spec maybe_put_move_binding(move_attempt(), MoveBinding.t() | nil) :: move_attempt()
  defp maybe_put_move_binding(attempt, %MoveBinding{} = binding),
    do: Map.put(attempt, :move_binding, binding)

  defp maybe_put_move_binding(attempt, _other), do: attempt

  @spec run_prepare_safely(
          String.t(),
          pid(),
          AgentConnection.pending_move_input(),
          origin(),
          review_context()
        ) :: prepare_result()
  defp run_prepare_safely(session_id, session, %MoveBinding{} = binding, :tool, review_context) do
    prepare_bound_move(session_id, session, binding, review_context)
  rescue
    exception ->
      {:error, {:worker_crashed, exception}}
  catch
    kind, reason ->
      {:error, {:worker_crashed, {kind, reason}}}
  end

  defp run_prepare_safely(session_id, session, input, origin, review_context) do
    prepare_move(session_id, session, input, origin, review_context)
  rescue
    exception ->
      {:error, {:worker_crashed, exception}}
  catch
    kind, reason ->
      {:error, {:worker_crashed, {kind, reason}}}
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

  defp format_post_commit_error(canonical, {:retain_target_failure, reason, target_dir}) do
    "Moved chat to #{Project.collapse_home(canonical)}, but #{format_error({:retain_target_failure, reason, target_dir})}"
  end

  defp format_post_commit_error(canonical, :move_target_changed) do
    "Moved chat to #{Project.collapse_home(canonical)}, but destination state changed while transferring scratch files."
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

  @spec start_settle_probe(EditorState.t(), move_attempt(), String.t()) :: EditorState.t()
  defp start_settle_probe(state, attempt, session_id) do
    editor = self()
    session = attempt.session

    work = fn ->
      {settled_attempt, outcome} = settle_with_session(attempt)
      send(editor, {:project_move_event, {:settled, settled_attempt, session_id, outcome}})
    end

    case Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, work) do
      {:ok, worker} ->
        maybe_register_settle_watch(state, attempt, session_id, worker)

      {:error, _reason} ->
        pop_matching_attempt(state, session_id, session, attempt.ref)
    end
  end

  @spec maybe_register_settle_watch(EditorState.t(), move_attempt(), String.t(), pid()) ::
          EditorState.t()
  defp maybe_register_settle_watch(
         state,
         %{
           ref: ref,
           pending_settlement: %{source: source, canonical: canonical, move_files?: move_files?}
         },
         session_id,
         worker
       ) do
    watch_source = if move_files?, do: source, else: nil
    monitor_ref = Process.monitor(worker)

    EditorState.put_scratch_transfer_watch(
      state,
      ref,
      session_id,
      monitor_ref,
      watch_source,
      canonical
    )
  end

  defp maybe_register_settle_watch(state, _attempt, _session_id, _worker), do: state

  @spec apply_live_settled_outcome(
          EditorState.t(),
          move_attempt(),
          String.t(),
          pid() | nil,
          {:committed, execute_result()} | :not_committed
        ) :: EditorState.t()
  defp apply_live_settled_outcome(
         state,
         attempt,
         session_id,
         _local_session,
         {:committed, {:ok, canonical, _created?, _move_files?} = ok}
       ) do
    apply_committed_move(state, attempt, session_id, canonical, ok)
  end

  defp apply_live_settled_outcome(
         state,
         %{committed_canonical: canonical} = attempt,
         session_id,
         _local_session,
         {:committed, {:error, reason}}
       ) do
    apply_committed_move(state, attempt, session_id, canonical, {:transfer_failed, reason})
  end

  defp apply_live_settled_outcome(state, attempt, session_id, local_session, :not_committed) do
    settle_uncommitted_attempt(state, attempt, session_id, local_session)
  end

  defp apply_live_settled_outcome(state, _attempt, _session_id, _local_session, _other),
    do: state

  @spec handle_restarted_settled_outcome(
          EditorState.t(),
          move_attempt(),
          String.t(),
          {:committed, execute_result()} | :not_committed
        ) :: EditorState.t()
  defp handle_restarted_settled_outcome(state, attempt, session_id, outcome) do
    case Conversations.fetch(state, session_id) do
      :error ->
        pop_settled_watch(state, attempt.ref)

      {:ok, _conversation} ->
        dispatch_restarted_settled_outcome(state, attempt, session_id, outcome)
    end
  end

  @spec dispatch_restarted_settled_outcome(
          EditorState.t(),
          move_attempt(),
          String.t(),
          {:committed, execute_result()} | :not_committed
        ) :: EditorState.t()
  defp dispatch_restarted_settled_outcome(
         state,
         attempt,
         session_id,
         {:committed, {:ok, canonical, _created?, false} = ok}
       ) do
    if chat_only_already_confirmed?(state, session_id, attempt.ref, canonical) do
      state
      |> pop_settled_watch(attempt.ref)
      |> retire_unresolved_failure(session_id, attempt.ref)
      |> EditorState.prune_attempt_seq_if_unused(attempt.ref)
    else
      settle_post_restart_outcome(state, attempt, session_id, canonical, ok)
    end
  end

  defp dispatch_restarted_settled_outcome(
         state,
         attempt,
         session_id,
         {:committed, {:ok, canonical, _created?, true} = ok}
       ) do
    settle_post_restart_outcome(state, attempt, session_id, canonical, ok)
  end

  defp dispatch_restarted_settled_outcome(
         state,
         %{committed_canonical: canonical} = attempt,
         session_id,
         {:committed, {:error, reason}}
       ) do
    settle_post_restart_outcome(
      state,
      attempt,
      session_id,
      canonical,
      {:committed_with_error, canonical, reason}
    )
  end

  defp dispatch_restarted_settled_outcome(state, attempt, session_id, :not_committed) do
    target_path = attempt_target_path(attempt)

    if attempt_move_files?(attempt) and is_binary(target_path) do
      settle_post_restart_outcome(
        state,
        attempt,
        session_id,
        target_path,
        {:error, :session_timeout}
      )
    else
      state
      |> pop_settled_watch(attempt.ref)
      |> retire_unresolved_failure(session_id, attempt.ref)
      |> EditorState.prune_attempt_seq_if_unused(attempt.ref)
    end
  end

  defp dispatch_restarted_settled_outcome(state, attempt, session_id, _other) do
    state
    |> pop_settled_watch(attempt.ref)
    |> retire_unresolved_failure(session_id, attempt.ref)
    |> EditorState.prune_attempt_seq_if_unused(attempt.ref)
  end

  @spec settle_post_restart_outcome(
          EditorState.t(),
          move_attempt(),
          String.t(),
          String.t(),
          safe_execute_result()
        ) :: EditorState.t()
  defp settle_post_restart_outcome(state, attempt, session_id, target_path, watch_result) do
    ref = attempt.ref
    {watch_entry, state} = EditorState.pop_scratch_transfer_watch(state, ref)
    maybe_demonitor_watch(watch_entry)
    entry_source = watch_entry_source(watch_entry) || attempt_watch_source(attempt)
    stale_folder? = EditorState.watched_move_stale?(state, session_id, ref)
    normalized = normalize_watched_result(watch_result, entry_source, target_path)

    if EditorState.restart_pending_for_request?(state, session_id, ref) do
      {published?, state} =
        maybe_publish_watched_failure_early(state, session_id, ref, target_path, normalized)

      state
      |> ensure_watch_for_restart_pending(ref, session_id, entry_source, target_path)
      |> EditorState.resolve_scratch_transfer_watch(ref, normalized, published?)
    else
      state
      |> retire_unresolved_failure(session_id, ref)
      |> clear_timeout_artifacts_for_settled_ref(
        state_target(normalized, target_path),
        session_id,
        ref,
        normalized
      )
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

  @spec ensure_watch_for_restart_pending(
          EditorState.t(),
          reference(),
          String.t(),
          WorkingFolder.t() | nil,
          String.t()
        ) :: EditorState.t()
  defp ensure_watch_for_restart_pending(state, ref, session_id, source, target_path) do
    case EditorState.fetch_scratch_transfer_watch(state, ref) do
      {:ok, _entry} ->
        state

      :error ->
        EditorState.put_scratch_transfer_watch(
          state,
          ref,
          session_id,
          make_ref(),
          source,
          target_path
        )
    end
  end

  @spec clear_timeout_artifacts_for_settled_ref(
          EditorState.t(),
          String.t(),
          String.t(),
          reference(),
          watched_result()
        ) :: EditorState.t()
  defp clear_timeout_artifacts_for_settled_ref(
         state,
         committed_target,
         session_id,
         ref,
         {:ok, _canonical, _created?, true}
       ) do
    state
    |> clear_matching_early_exit_check(session_id, ref)
    |> EditorState.clear_retained_entries_for_ref(session_id, ref)
    |> maybe_clear_stale_early_exit_scratch_check(session_id, nil, committed_target, true)
  end

  defp clear_timeout_artifacts_for_settled_ref(
         state,
         _committed_target,
         session_id,
         ref,
         _normalized
       ) do
    state
    |> clear_matching_early_exit_check(session_id, ref)
    |> EditorState.clear_retained_entries_for_ref(session_id, ref)
  end

  @spec state_target(watched_result(), String.t()) :: String.t()
  defp state_target({:ok, canonical, _created?, _mf?}, _fallback), do: canonical
  defp state_target({:committed_with_error, canonical, _reason}, _fallback), do: canonical
  defp state_target({:timeout_unmoved, target}, _fallback), do: target
  defp state_target(_other, fallback), do: fallback

  @spec chat_only_already_confirmed?(EditorState.t(), String.t(), reference(), String.t()) ::
          boolean()
  defp chat_only_already_confirmed?(state, session_id, ref, canonical) do
    EditorState.fetch_scratch_transfer_watch(state, ref) == :error and
      not EditorState.folder_unconfirmed?(state, session_id) and
      not EditorState.has_pending_folder_resync?(state, session_id) and
      conversation_project_root(state, session_id) == canonical
  end

  @spec pending_watch_for_ref?(EditorState.t(), reference()) :: boolean()
  defp pending_watch_for_ref?(state, ref) when is_reference(ref) do
    match?(
      {:ok, {_id, _mon, _src, _target, :pending}},
      EditorState.fetch_scratch_transfer_watch(state, ref)
    )
  end

  @spec pop_settled_watch(EditorState.t(), reference()) :: EditorState.t()
  defp pop_settled_watch(state, ref) when is_reference(ref) do
    {watch_entry, state} = EditorState.pop_scratch_transfer_watch(state, ref)
    maybe_demonitor_watch(watch_entry)
    state
  end

  @spec maybe_demonitor_watch(tuple() | nil) :: :ok
  defp maybe_demonitor_watch({_id, monitor_ref, _src, _target, _status}),
    do: maybe_demonitor_worker(monitor_ref)

  defp maybe_demonitor_watch(_other), do: :ok

  @spec attempt_move_files?(move_attempt()) :: boolean()
  defp attempt_move_files?(%{move_files?: move_files?}) when is_boolean(move_files?),
    do: move_files?

  defp attempt_move_files?(%{pending_settlement: %{move_files?: move_files?}})
       when is_boolean(move_files?),
       do: move_files?

  defp attempt_move_files?(_attempt), do: false

  @spec attempt_target_path(move_attempt()) :: String.t() | nil
  defp attempt_target_path(%{target_path: target_path}) when is_binary(target_path),
    do: target_path

  defp attempt_target_path(%{pending_settlement: %{canonical: canonical}})
       when is_binary(canonical),
       do: canonical

  defp attempt_target_path(_attempt), do: nil

  @spec attempt_watch_source(move_attempt()) :: WorkingFolder.t() | nil
  defp attempt_watch_source(%{pending_settlement: %{source: source, move_files?: true}}),
    do: source

  defp attempt_watch_source(%{move_files?: true, target_path: target_path})
       when is_binary(target_path),
       do: {:scratch, target_path}

  defp attempt_watch_source(_attempt), do: nil

  @spec settle_with_session(move_attempt()) ::
          {move_attempt(), {:committed, execute_result()} | :not_committed}
  defp settle_with_session(%{session: session, pending_settlement: pending} = attempt) do
    base_attempt = Map.delete(attempt, :pending_settlement)
    probe_opts = [session_call_opts: [probe_timeout: :infinity]]

    case safe_working_folder_snapshot(session, probe_opts, pending.commit_token) do
      {:ok, {observed, _seq, {:committed, commit_seq}}}
      when is_integer(commit_seq) and commit_seq > 0 ->
        superseded? = superseded_observation?(observed, pending.new_folder)

        result =
          post_commit_finalize(
            pending.source,
            pending.canonical,
            pending.created?,
            pending.move_files?,
            pending.dest_check,
            superseded?,
            observed,
            Map.get(pending, :opts, [])
          )

        settled_attempt =
          Map.merge(base_attempt, %{
            commit_receipt: {:committed, commit_seq},
            committed_canonical: pending.canonical,
            superseded_commit?: superseded?
          })

        {settled_attempt, {:committed, result}}

      _not_committed_or_unavailable ->
        {base_attempt, :not_committed}
    end
  end

  defp settle_with_session(%{session: session} = attempt) do
    _snapshot =
      safe_working_folder_snapshot(
        session,
        [session_call_opts: [probe_timeout: :infinity]],
        attempt.ref
      )

    {attempt, :not_committed}
  end

  @spec maybe_put_session_call_opts(move_attempt(), keyword()) :: move_attempt()
  defp maybe_put_session_call_opts(attempt, call_opts)
       when is_list(call_opts) and call_opts != [],
       do: Map.put(attempt, :session_call_opts, call_opts)

  defp maybe_put_session_call_opts(attempt, _other), do: attempt

  @spec start_task(EditorState.t(), (-> term()), String.t(), task_attempt()) ::
          EditorState.t()
  defp start_task(state, work, failure_message, attempt) do
    case Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, work) do
      {:ok, _worker} ->
        state

      {:error, _reason} ->
        handle_start_task_failure(state, failure_message, attempt)
    end
  end

  @spec handle_start_task_failure(EditorState.t(), String.t(), task_attempt()) ::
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
          origin(),
          MoveBinding.t() | nil
        ) :: prepare_result()
  defp classify_prepared_move(
         session_id,
         session,
         {:scratch, dir} = source,
         target,
         origin,
         binding
       ) do
    with false <- same_directory?(dir, elem(target, 1)),
         [_ | _] = entries <- non_empty_entries(dir),
         :ok <- maybe_check_existing_collisions(dir, target) do
      pending = %{
        session: session,
        session_id: session_id,
        source: source,
        target: target,
        scratch_entries: entries,
        origin: origin,
        source_canon_prefixes: source_canon_prefixes(source)
      }

      pending =
        if is_struct(binding, MoveBinding),
          do: Map.put(pending, :move_binding, binding),
          else: pending

      {:prompt_scratch_confirm, pending}
    else
      true -> {:ready, source, target}
      [] -> {:ready, source, target}
      {:error, reason} -> {:error, reason}
    end
  end

  defp classify_prepared_move(_session_id, _session, source, target, _origin, _binding),
    do: {:ready, source, target}

  @spec ensure_session_idle(pid()) ::
          :ok | {:error, :session_busy | :move_timed_out | :session_unavailable}
  defp ensure_session_idle(session) do
    if Session.active?(session), do: {:error, :session_busy}, else: :ok
  catch
    :exit, {:timeout, _callee} -> {:error, :move_timed_out}
    :exit, :timeout -> {:error, :move_timed_out}
    :exit, _reason -> {:error, :session_unavailable}
  end

  @spec fetch_movable_folder(pid()) :: {:ok, WorkingFolder.t()} | {:error, move_error()}
  defp fetch_movable_folder(session) do
    folder = Session.working_folder(session)

    cond do
      WorkingFolder.read_only?(folder) -> {:error, :read_only}
      is_nil(folder) -> {:error, :no_session}
      true -> {:ok, folder}
    end
  catch
    :exit, {:timeout, _callee} -> {:error, :move_timed_out}
    :exit, :timeout -> {:error, :move_timed_out}
    :exit, _reason -> {:error, :session_unavailable}
  end

  @spec fetch_move_fence(pid(), WorkingFolder.t()) ::
          {:ok, Session.move_fence()} | {:error, move_error()}
  defp fetch_move_fence(session, expected_source) do
    case Session.move_eligibility_fence(session) do
      {:ok, {^expected_source, _token} = fence} -> {:ok, fence}
      {:ok, {_changed, _token}} -> {:error, :invalid_folder}
      {:error, _reason} = error -> error
    end
  catch
    :exit, {:timeout, _callee} -> {:error, :move_timed_out}
    :exit, :timeout -> {:error, :move_timed_out}
    :exit, _reason -> {:error, :no_session}
  end

  @spec ensure_unreviewed_clean(String.t() | nil, WorkingFolder.t(), review_context() | nil) ::
          :ok | {:error, move_error()}
  defp ensure_unreviewed_clean(session_id, source, %{} = review_context)
       when is_binary(session_id),
       do: ensure_no_unreviewed_edits(session_id, source, review_context)

  defp ensure_unreviewed_clean(_session_id, _source, _review_context), do: :ok

  @spec ensure_move_eligible_for_commit(
          pid(),
          WorkingFolder.t(),
          Session.move_fence(),
          keyword()
        ) :: :ok | {:error, move_error()}
  defp ensure_move_eligible_for_commit(session, source, expected_fence, opts) do
    with {:ok, current_fence} <- fetch_move_fence(session, source),
         :ok <- if(current_fence == expected_fence, do: :ok, else: {:error, :stale_move}) do
      ensure_unreviewed_clean(
        Keyword.get(opts, :session_id),
        source,
        Keyword.get(opts, :review_context)
      )
    end
  end

  @spec reconcile_stale_move_error(WorkingFolder.t(), keyword()) :: move_error()
  defp reconcile_stale_move_error(source, opts) do
    case ensure_unreviewed_clean(
           Keyword.get(opts, :session_id),
           source,
           Keyword.get(opts, :review_context)
         ) do
      {:error, reason} -> reason
      :ok -> :stale_move
    end
  end

  @spec capture_review_context(EditorState.t(), String.t()) :: review_context()
  defp capture_review_context(state, session_id) do
    %{
      displayed_pending?: unreviewed_edits?(state, session_id),
      displayed_pending_paths: displayed_pending_paths(state, session_id),
      buffers: BufferRegistry.buffer_inventory(state),
      events_registry: state.extension_surfaces.events_registry,
      acquire_opts: MingaEditor.State.Session.swap_opts(state.session)
    }
  end

  @spec default_review_context() :: review_context()
  defp default_review_context do
    %{
      displayed_pending?: false,
      buffers: [],
      events_registry: Minga.Events.default_registry(),
      acquire_opts: []
    }
  end

  @spec ensure_no_unreviewed_edits(String.t(), WorkingFolder.t(), review_context()) ::
          :ok | {:error, {:unreviewed_edits, String.t()} | {:review_unavailable, String.t()}}
  defp ensure_no_unreviewed_edits(session_id, source, review_context) do
    if displayed_pending_in_source?(source, review_context) do
      {:error, {:unreviewed_edits, project_label(source)}}
    else
      check_task_inventory(session_id, source, review_context)
    end
  end

  @spec displayed_pending_in_source?(WorkingFolder.t(), review_context()) :: boolean()
  defp displayed_pending_in_source?(source, review_context) do
    case Map.fetch(review_context, :displayed_pending_paths) do
      {:ok, paths} when is_list(paths) ->
        canon_prefixes = source_canon_prefixes(source)
        Enum.any?(paths, &path_in_prefixes?(&1, canon_prefixes))

      :error ->
        Map.get(review_context, :displayed_pending?, false)
    end
  end

  @spec check_task_inventory(String.t(), WorkingFolder.t(), review_context()) ::
          :ok | {:error, {:unreviewed_edits, String.t()} | {:review_unavailable, String.t()}}
  defp check_task_inventory(session_id, source, review_context) do
    opts = [
      events_registry: review_context.events_registry,
      acquire_opts: review_context.acquire_opts
    ]

    # Check open buffers before scanning persisted swap records so a buffer that saves and closes
    # right before its open check returns :noproc is still found in the subsequent swap scan,
    # then re-verify open buffers so edits added to an already-checked buffer mid-scan cannot slip by.
    with :ok <- check_open_buffers(session_id, source, review_context.buffers, opts),
         :ok <- check_persisted_inventory(session_id, source, review_context.acquire_opts, opts) do
      reverify_open_buffers(session_id, source, review_context, opts)
    end
  end

  @spec check_open_buffers(String.t(), WorkingFolder.t(), [pid()], [TaskReject.option()]) ::
          :ok | {:error, {:unreviewed_edits, String.t()}}
  defp check_open_buffers(session_id, source, buffers, opts) do
    canon_prefixes = source_canon_prefixes(source)
    scoped_buffers = filter_buffers_in_source(buffers, canon_prefixes)

    if scope_blocks?(session_id, scoped_buffers, opts, canon_prefixes),
      do: {:error, {:unreviewed_edits, project_label(source)}},
      else: :ok
  end

  @spec reverify_open_buffers(
          String.t(),
          WorkingFolder.t(),
          review_context(),
          [TaskReject.option()]
        ) :: :ok | {:error, {:unreviewed_edits, String.t()}}
  defp reverify_open_buffers(session_id, source, review_context, opts) do
    current_buffers =
      if Map.get(review_context, :merge_live_buffers?, false) do
        known = MapSet.new(review_context.buffers)
        review_context.buffers ++ live_registered_buffers_in(source, known)
      else
        review_context.buffers
      end

    check_open_buffers(session_id, source, current_buffers, opts)
  end

  @spec check_persisted_inventory(String.t(), WorkingFolder.t(), keyword(), [TaskReject.option()]) ::
          :ok | {:error, {:unreviewed_edits, String.t()} | {:review_unavailable, String.t()}}
  defp check_persisted_inventory(session_id, source, acquire_opts, opts) do
    case source_index_files(source, acquire_opts) do
      {:ok, files} ->
        if scope_blocks?(session_id, files, opts, source_canon_prefixes(source)),
          do: {:error, {:unreviewed_edits, project_label(source)}},
          else: :ok

      {:error, _reason} ->
        {:error, {:review_unavailable, project_label(source)}}
    end
  end

  @spec scope_blocks?(String.t(), [TaskReject.target()], [TaskReject.option()], [String.t()]) ::
          boolean()
  defp scope_blocks?(_session_id, [], _opts, _canon_prefixes), do: false

  defp scope_blocks?(session_id, targets, opts, canon_prefixes) do
    scope = TaskReject.scope({:minga, session_id}, targets, opts)
    Enum.any?(scope.entries, &entry_blocks_in_source?(&1, canon_prefixes))
  end

  @spec entry_blocks_in_source?(TaskReject.entry(), [String.t()]) :: boolean()
  defp entry_blocks_in_source?({:unavailable, {path, _reason}} = entry, canon_prefixes)
       when is_binary(path) do
    path_in_prefixes?(path, canon_prefixes) and unavailable_entry_blocks?(entry)
  end

  defp entry_blocks_in_source?({:unavailable, _reason} = entry, _canon_prefixes),
    do: unavailable_entry_blocks?(entry)

  defp entry_blocks_in_source?(%{path: path}, canon_prefixes) when is_binary(path),
    do: path_in_prefixes?(path, canon_prefixes)

  defp entry_blocks_in_source?(%{path: nil}, _canon_prefixes), do: true

  @spec filter_buffers_in_source([pid()], [String.t()]) :: [pid()]
  defp filter_buffers_in_source([], _canon_prefixes), do: []
  defp filter_buffers_in_source(_buffers, []), do: []

  defp filter_buffers_in_source(buffers, canon_prefixes) do
    case Process.whereis(Minga.Buffer.Registry) do
      pid when is_pid(pid) -> Enum.filter(buffers, &buffer_in_source?(&1, canon_prefixes))
      nil -> buffers
    end
  end

  @spec buffer_in_source?(pid(), [String.t()]) :: boolean()
  defp buffer_in_source?(buf_pid, canon_prefixes) do
    case Registry.keys(Minga.Buffer.Registry, buf_pid) do
      [_ | _] = paths -> Enum.any?(paths, &path_in_prefixes?(&1, canon_prefixes))
      [] -> true
    end
  end

  @spec unavailable_entry_blocks?({:unavailable, TaskReject.result()}) :: boolean()
  defp unavailable_entry_blocks?({:unavailable, {nil, {:error, {:buffer_unavailable, :noproc}}}}),
    do: false

  defp unavailable_entry_blocks?(
         {:unavailable, {nil, {:error, {:buffer_unavailable, {:noproc, _reason}}}}}
       ),
       do: false

  defp unavailable_entry_blocks?({:unavailable, _reason}), do: true

  @spec source_index_files(WorkingFolder.t(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  defp source_index_files(source, acquire_opts) do
    case source_scope(source) do
      nil ->
        {:ok, []}

      scope ->
        case persisted_swap_opts(acquire_opts) do
          {:ok, swap_opts} ->
            Recovery.unreviewed_files_result(Keyword.put(swap_opts, :scope, scope))

          :disabled ->
            {:ok, []}
        end
    end
  end

  @spec source_scope(WorkingFolder.t()) :: Recovery.scope() | nil
  defp source_scope(source) do
    case source_roots(source) do
      [] -> nil
      roots -> {:any, Enum.map(roots, &{:project, &1})}
    end
  end

  @spec source_roots(WorkingFolder.t()) :: [String.t()]
  defp source_roots({kind, root}) when kind in [:project, :folder],
    do: ReviewIndex.project_roots(root)

  defp source_roots({:scratch, dir}), do: [dir]
  defp source_roots(_other), do: []

  @spec persisted_swap_opts(keyword()) :: {:ok, keyword()} | :disabled
  defp persisted_swap_opts(acquire_opts) do
    extra = Keyword.take(acquire_opts, [:pid_alive?, :owner_alive?])

    case Keyword.fetch(acquire_opts, :swap_dir) do
      {:ok, dir} when is_binary(dir) ->
        {:ok, Keyword.put(extra, :swap_dir, dir)}

      {:ok, nil} ->
        :disabled

      :error ->
        case Minga.Session.buffer_swap_dir() do
          dir when is_binary(dir) -> {:ok, Keyword.put(extra, :swap_dir, dir)}
          nil -> :disabled
        end
    end
  end

  @typep created_dir :: {String.t(), FileIdentity.t() | nil}
  @typep owned_entry :: {String.t(), FileIdentity.t()}
  @typep owned_tree :: {FileIdentity.t() | nil, [owned_entry()], [owned_entry()]}
  @typep published_git :: {:published, String.t(), owned_tree()} | :not_published

  @typep rollback_target ::
           {:existing, String.t(), MoveCoordinator.claim(), GenServer.server()}
           | {:created, published_git(), [created_dir()], String.t(),
              MoveCoordinator.claim() | nil, FileIdentity.t() | nil, GenServer.server()}

  @spec prepare_target_and_commit(
          pid(),
          WorkingFolder.t(),
          Session.move_fence(),
          WorkingFolder.move_target(),
          keyword()
        ) :: commit_target_result()
  defp prepare_target_and_commit(session, source, fence, {:existing, canonical}, opts) do
    session_id = Keyword.get(opts, :session_id)
    binding = Keyword.get(opts, :move_binding)

    with :ok <- validate_bound_target_opt(session, session_id, binding) do
      canonical = resolve_canonical_dir(canonical)
      coord = move_coordinator(opts)

      case MoveCoordinator.claim_existing(canonical, self(), coord) do
        nil ->
          {:error, {:coordinator_unavailable, canonical}}

        claim ->
          rollback_info = {:existing, canonical, claim, coord}

          try do
            new_folder = WorkingFolder.at(canonical)

            with :ok <-
                   ensure_movable_destination_for_opts(new_folder, session, session_id, binding),
                 {:ok, dest_identity} <-
                   fetch_destination_identity(canonical, session, session_id, binding),
                 {:ok, refreshed_opts} <- refresh_opts(opts, source),
                 :ok <- ensure_move_eligible_for_commit(session, source, fence, refreshed_opts) do
              commit_move_to_session(
                session,
                source,
                new_folder,
                fence,
                canonical,
                false,
                rollback_info,
                Keyword.put(opts, :destination_check, {canonical, dest_identity})
              )
            else
              {:error, :stale_move} ->
                {:error, reconcile_stale_after_refresh(source, opts)}

              {:error, _reason} = error ->
                error
            end
          after
            MoveCoordinator.release_claim(canonical, claim, coord)
          end
      end
    end
  end

  defp prepare_target_and_commit(session, source, fence, {:create, path}, opts) do
    session_id = Keyword.get(opts, :session_id)
    binding = Keyword.get(opts, :move_binding)
    parent = Path.dirname(path)

    with :ok <- validate_bound_target_opt(session, session_id, binding),
         {:ok, created_parents} <- ensure_move_parents(session, session_id, path, parent, binding),
         {:ok, stage_dir, stage_identity, owned_git} <- stage_git_init(parent, created_parents) do
      publish_and_commit_created_target(
        session,
        source,
        fence,
        path,
        created_parents,
        {stage_dir, stage_identity, owned_git},
        opts
      )
    end
  end

  @spec stage_git_init(String.t(), [created_dir()]) ::
          {:ok, String.t(), FileIdentity.t() | nil, owned_tree()} | {:error, move_error()}
  defp stage_git_init(parent, created_parents) do
    unique = "#{System.unique_integer([:positive])}-#{System.monotonic_time(:nanosecond)}"
    stage_dir = Path.join(parent, ".minga-project-stage-#{unique}")

    with {:ok, stage_identity} <- mkdir_private_stage(stage_dir),
         :ok <- init_staged_repo(stage_dir, stage_identity) do
      {:ok, stage_dir, stage_identity, snapshot_owned_tree(Path.join(stage_dir, ".git"))}
    else
      {:error, _reason} = error ->
        cleanup_created_dirs(created_parents)
        error
    end
  end

  @spec mkdir_private_stage(String.t()) :: {:ok, FileIdentity.t() | nil} | {:error, move_error()}
  defp mkdir_private_stage(stage_dir) do
    with :ok <- mkdir_stage(stage_dir),
         :ok <- chmod_private(stage_dir) do
      {:ok, dir_identity(stage_dir)}
    end
  end

  @spec mkdir_stage(String.t()) :: :ok | {:error, move_error()}
  defp mkdir_stage(stage_dir) do
    case File.mkdir(stage_dir) do
      :ok -> :ok
      {:error, reason} -> {:error, {:mkdir_failed, stage_dir, reason}}
    end
  end

  @spec chmod_private(String.t()) :: :ok | {:error, move_error()}
  defp chmod_private(stage_dir) do
    case File.chmod(stage_dir, 0o700) do
      :ok ->
        :ok

      {:error, reason} ->
        _ = File.rmdir(stage_dir)
        {:error, {:mkdir_failed, stage_dir, reason}}
    end
  end

  @spec init_staged_repo(String.t(), FileIdentity.t() | nil) :: :ok | {:error, move_error()}
  defp init_staged_repo(stage_dir, stage_identity) do
    case git_init(stage_dir) do
      :ok ->
        :ok

      {:error, _reason} = error ->
        staged_git = Path.join(stage_dir, ".git")
        cleanup_stage_dir(stage_dir, stage_identity, snapshot_owned_tree(staged_git))
        error
    end
  end

  @spec publish_and_commit_created_target(
          pid(),
          WorkingFolder.t(),
          Session.move_fence(),
          String.t(),
          [created_dir()],
          {String.t(), FileIdentity.t() | nil, owned_tree()},
          keyword()
        ) :: commit_target_result()
  defp publish_and_commit_created_target(
         session,
         source,
         fence,
         path,
         created_parents,
         {stage_dir, stage_identity, owned_git},
         opts
       ) do
    with {:ok, refreshed_opts} <- refresh_opts(opts, source),
         :ok <- ensure_move_eligible_for_commit(session, source, fence, refreshed_opts) do
      publish_locked_target(
        session,
        source,
        fence,
        path,
        created_parents,
        {stage_dir, stage_identity, owned_git},
        opts
      )
    else
      {:error, :stale_move} ->
        cleanup_stage_dir(stage_dir, stage_identity, owned_git)
        cleanup_created_dirs(created_parents)
        {:error, reconcile_stale_after_refresh(source, opts)}

      {:error, _reason} = error ->
        cleanup_stage_dir(stage_dir, stage_identity, owned_git)
        cleanup_created_dirs(created_parents)
        error
    end
  end

  @spec publish_locked_target(
          pid(),
          WorkingFolder.t(),
          Session.move_fence(),
          String.t(),
          [created_dir()],
          {String.t(), FileIdentity.t() | nil, owned_tree()},
          keyword()
        ) :: commit_target_result()
  defp publish_locked_target(
         session,
         source,
         fence,
         path,
         created_parents,
         {stage_dir, stage_identity, owned_git},
         opts
       ) do
    coord = move_coordinator(opts)

    claim_result =
      try do
        MoveCoordinator.with_lock(
          canonical_target_key(path),
          fn coord_pid ->
            claim_and_publish_under_lock(
              coord_pid,
              path,
              created_parents,
              {stage_dir, stage_identity, owned_git},
              opts
            )
          end,
          coord
        )
      catch
        :exit, _reason ->
          cleanup_stage_dir(stage_dir, stage_identity, owned_git)
          cleanup_created_dirs(created_parents)
          {:error, {:coordinator_unavailable, path}}
      end

    case claim_result do
      {:ok, canonical, created_dirs, published_git, identity, claim} ->
        rollback_info =
          {:created, published_git, created_dirs, canonical, claim, identity, coord}

        try do
          commit_created_target(session, source, fence, canonical, rollback_info, opts)
        after
          MoveCoordinator.release_claim(canonical, claim, coord)
        end

      {:error, _reason} = error ->
        error
    end
  end

  @spec claim_and_publish_under_lock(
          pid() | nil,
          String.t(),
          [created_dir()],
          {String.t(), FileIdentity.t() | nil, owned_tree()},
          keyword()
        ) ::
          {:ok, String.t(), [created_dir()], published_git(), FileIdentity.t() | nil,
           MoveCoordinator.claim() | nil}
          | {:error, move_error()}
  defp claim_and_publish_under_lock(
         nil,
         path,
         created_parents,
         {stage_dir, stage_identity, owned_git},
         _opts
       ) do
    cleanup_stage_dir(stage_dir, stage_identity, owned_git)
    cleanup_created_dirs(created_parents)
    {:error, {:coordinator_unavailable, path}}
  end

  defp claim_and_publish_under_lock(
         coord_pid,
         path,
         created_parents,
         {stage_dir, stage_identity, owned_git},
         opts
       )
       when is_pid(coord_pid) do
    case claim_target_dir(path, created_parents, opts) do
      {:ok, created_dirs} ->
        publish_claimed_dir(
          coord_pid,
          path,
          created_dirs,
          stage_dir,
          stage_identity,
          owned_git,
          opts
        )

      {:error, _reason} = error ->
        cleanup_stage_dir(stage_dir, stage_identity, owned_git)
        cleanup_created_dirs(created_parents)
        error
    end
  end

  @spec publish_claimed_dir(
          pid(),
          String.t(),
          [created_dir()],
          String.t(),
          FileIdentity.t() | nil,
          owned_tree(),
          keyword()
        ) ::
          {:ok, String.t(), [created_dir()], published_git(), FileIdentity.t() | nil,
           MoveCoordinator.claim() | nil}
          | {:error, move_error()}
  defp publish_claimed_dir(
         coord_pid,
         path,
         created_dirs,
         stage_dir,
         stage_identity,
         owned_git,
         opts
       ) do
    case publish_staged_git(stage_dir, stage_identity, owned_git, path, opts) do
      {:ok, published_git} ->
        canonical = resolve_canonical_dir(path)
        identity = dir_identity(canonical)
        claim = MoveCoordinator.record_created_claim(canonical, identity, self(), coord_pid)
        {:ok, canonical, created_dirs, published_git, identity, claim}

      {:error, _reason} = error ->
        cleanup_created_dirs(created_dirs)
        error
    end
  end

  @spec claim_target_dir(String.t(), [created_dir()], keyword()) ::
          {:ok, [created_dir()]} | {:error, move_error()}
  defp claim_target_dir(path, created_parents, opts) do
    bound? = Keyword.has_key?(opts, :move_binding)

    case File.mkdir(path) do
      :ok ->
        {:ok, [{path, dir_identity(path)} | created_parents]}

      {:error, :eexist} ->
        if not bound? and File.dir?(path),
          do: {:ok, created_parents},
          else: {:error, bound_or_mkdir_error(bound?, path, :eexist)}

      {:error, reason} ->
        {:error, {:mkdir_failed, path, reason}}
    end
  end

  @spec bound_or_mkdir_error(boolean(), String.t(), atom()) :: move_error()
  defp bound_or_mkdir_error(true, _path, _reason), do: :move_target_changed
  defp bound_or_mkdir_error(false, path, reason), do: {:mkdir_failed, path, reason}

  @spec publish_staged_git(
          String.t(),
          FileIdentity.t() | nil,
          owned_tree(),
          String.t(),
          keyword()
        ) :: {:ok, published_git()} | {:error, move_error()}
  defp publish_staged_git(stage_dir, stage_identity, owned_git, path, opts) do
    staged_git = Path.join(stage_dir, ".git")
    dest_git = Path.join(path, ".git")
    rename_fn = Keyword.get(opts, :git_rename, &File.rename/2)
    bound? = Keyword.has_key?(opts, :move_binding)

    case File.lstat(dest_git) do
      {:error, :enoent} ->
        rename_staged_git(
          stage_dir,
          stage_identity,
          owned_git,
          path,
          staged_git,
          dest_git,
          rename_fn,
          bound?
        )

      {:ok, %File.Stat{type: :directory}} when not bound? ->
        cleanup_stage_dir(stage_dir, stage_identity, owned_git)
        verify_existing_git_repo(path)

      {:ok, %File.Stat{type: :directory}} ->
        cleanup_stage_dir(stage_dir, stage_identity, owned_git)
        {:error, :move_target_changed}

      {:ok, %File.Stat{type: type}} ->
        cleanup_stage_dir(stage_dir, stage_identity, owned_git)
        {:error, {:git_init_failed, path, "destination .git is #{type}, not a git repository"}}

      {:error, reason} ->
        cleanup_stage_dir(stage_dir, stage_identity, owned_git)
        {:error, {:git_init_failed, path, "could not inspect .git: #{inspect(reason)}"}}
    end
  end

  @spec rename_staged_git(
          String.t(),
          FileIdentity.t() | nil,
          owned_tree(),
          String.t(),
          String.t(),
          String.t(),
          (String.t(), String.t() -> :ok | {:error, File.posix()}),
          boolean()
        ) :: {:ok, published_git()} | {:error, move_error()}
  defp rename_staged_git(
         stage_dir,
         stage_identity,
         owned_git,
         path,
         staged_git,
         dest_git,
         rename_fn,
         bound?
       ) do
    case rename_fn.(staged_git, dest_git) do
      :ok ->
        if is_tuple(stage_identity) and dir_identity(stage_dir) == stage_identity do
          _ = File.rmdir(stage_dir)
        end

        _ = sync_directory(path)
        _ = sync_directory(Path.dirname(path))
        {:ok, {:published, dest_git, owned_git}}

      {:error, reason} when reason in [:eexist, :enotempty] and not bound? ->
        cleanup_stage_dir(stage_dir, stage_identity, owned_git)
        verify_existing_git_repo(path)

      {:error, reason} when reason in [:eexist, :enotempty] ->
        cleanup_stage_dir(stage_dir, stage_identity, owned_git)
        {:error, :move_target_changed}

      {:error, reason} ->
        cleanup_stage_dir(stage_dir, stage_identity, owned_git)
        {:error, {:git_init_failed, path, inspect(reason)}}
    end
  end

  @spec verify_existing_git_repo(String.t()) :: {:ok, published_git()} | {:error, move_error()}
  defp verify_existing_git_repo(path) do
    canonical = resolve_canonical_dir(path)

    case Minga.Git.System.root_for(path) do
      {:ok, root} ->
        if resolve_canonical_dir(root) == canonical do
          {:ok, :not_published}
        else
          {:error,
           {:git_init_failed, path, "destination .git is not an initialized git repository"}}
        end

      :not_git ->
        {:error,
         {:git_init_failed, path, "destination .git is not an initialized git repository"}}
    end
  end

  @spec commit_created_target(
          pid(),
          WorkingFolder.t(),
          Session.move_fence(),
          String.t(),
          rollback_target(),
          keyword()
        ) :: commit_target_result()
  defp commit_created_target(session, source, fence, canonical, rollback_info, opts) do
    new_folder = WorkingFolder.at(canonical)
    {:created, _published_git, created_dirs, _canon, _claim, identity, _coord} = rollback_info
    session_id = Keyword.get(opts, :session_id)
    binding = Keyword.get(opts, :move_binding)
    commit_opts = Keyword.put(opts, :created_identity, identity)

    with :ok <- ensure_created_project_destination(new_folder, canonical),
         {:ok, dest_identity} <- ensure_created_identity(canonical, identity),
         :ok <- validate_created_binding(session, session_id, binding, new_folder, dest_identity),
         {:ok, refreshed_opts} <- refresh_opts(commit_opts, source),
         :ok <- ensure_move_eligible_for_commit(session, source, fence, refreshed_opts) do
      commit_move_to_session(
        session,
        source,
        new_folder,
        fence,
        canonical,
        created_dirs != [],
        rollback_info,
        Keyword.put(commit_opts, :destination_check, {canonical, dest_identity})
      )
    else
      {:error, :stale_move} ->
        rollback_target(rollback_info)
        {:error, reconcile_stale_after_refresh(source, opts)}

      {:error, _reason} = error ->
        rollback_target(rollback_info)
        error
    end
  end

  @spec ensure_created_project_destination(WorkingFolder.t(), String.t()) ::
          :ok | {:error, move_error()}
  defp ensure_created_project_destination({:project, _root}, _canonical), do: :ok

  defp ensure_created_project_destination(_other, canonical) do
    {:error, {:git_init_failed, canonical, "destination is not an initialized git repository"}}
  end

  @spec commit_move_to_session(
          pid(),
          WorkingFolder.t(),
          WorkingFolder.t(),
          Session.move_fence(),
          String.t(),
          boolean(),
          rollback_target(),
          keyword()
        ) :: commit_target_result()
  defp commit_move_to_session(
         session,
         source,
         new_folder,
         fence,
         canonical,
         created?,
         rollback_info,
         opts
       ) do
    dest_check = Keyword.get(opts, :destination_check)

    case call_change_working_folder(session, source, new_folder, fence, opts) do
      {:ok, receipt} ->
        adopt_claim(rollback_info)
        {:ok, canonical, created?, receipt, dest_check, nil}

      {:uncertain_commit, reason} ->
        adopt_claim(rollback_info)

        handle_uncertain_commit(
          session,
          source,
          new_folder,
          canonical,
          created?,
          reason,
          opts
        )

      {:error, {:snapshot_commit_uncertain, _reason}} = uncertain ->
        adopt_claim(rollback_info)
        uncertain

      {:error, {:snapshot_commit_reverted, _reason}} = reverted ->
        rollback_target(rollback_info)
        reverted

      {:error, :stale_move} ->
        rollback_target(rollback_info)
        {:error, reconcile_stale_after_refresh(source, opts)}

      {:error, _reason} = error ->
        rollback_target(rollback_info)
        error
    end
  end

  @spec handle_uncertain_commit(
          pid(),
          WorkingFolder.t(),
          WorkingFolder.t(),
          String.t(),
          boolean(),
          term(),
          keyword()
        ) :: commit_target_result()
  defp handle_uncertain_commit(session, source, new_folder, canonical, created?, reason, opts) do
    dest_check = Keyword.get(opts, :destination_check)

    case reconcile_uncertain_commit(
           session,
           source,
           new_folder,
           canonical,
           created?,
           reason,
           opts
         ) do
      {:ok, _canonical, _created?, _receipt, _dest_check, _observed} = ok ->
        ok

      {:error, error_reason} ->
        if WorkingFolder.same_place?(source, new_folder),
          do: {:error, error_reason},
          else:
            {:uncertain_settlement, error_reason,
             %{
               new_folder: new_folder,
               canonical: canonical,
               created?: created?,
               dest_check: dest_check
             }}
    end
  end

  @spec reconcile_uncertain_commit(
          pid(),
          WorkingFolder.t(),
          WorkingFolder.t(),
          String.t(),
          boolean(),
          term(),
          keyword()
        ) :: commit_target_result()
  defp reconcile_uncertain_commit(
         session,
         source,
         new_folder,
         canonical,
         created?,
         reason,
         opts
       ) do
    if WorkingFolder.same_place?(source, new_folder) do
      {:error, uncertain_commit_error(reason)}
    else
      reconcile_distinct_commit(session, canonical, created?, reason, opts)
    end
  end

  @spec reconcile_distinct_commit(
          pid(),
          String.t(),
          boolean(),
          term(),
          keyword()
        ) :: commit_target_result()
  defp reconcile_distinct_commit(session, canonical, created?, reason, opts) do
    commit_token = Keyword.fetch!(opts, :commit_token)
    dest_check = Keyword.get(opts, :destination_check)

    case safe_working_folder_snapshot(session, opts, commit_token) do
      {:ok, {observed, _seq, {:committed, commit_seq}}}
      when is_integer(commit_seq) and commit_seq > 0 ->
        {:ok, canonical, created?, {:committed, commit_seq}, dest_check, observed}

      _not_committed_or_unavailable ->
        {:error, uncertain_commit_error(reason)}
    end
  end

  @spec uncertain_commit_error(term()) :: move_error()
  defp uncertain_commit_error({:timeout, _callee}), do: :move_timed_out
  defp uncertain_commit_error(:timeout), do: :move_timed_out
  defp uncertain_commit_error(reason), do: {:uncertain_commit, reason}

  @spec make_before_commit_fn(WorkingFolder.t(), keyword()) :: (-> :ok | {:error, move_error()})
  defp make_before_commit_fn(source, opts) do
    timeout_ms =
      opts
      |> Keyword.get(:session_call_opts, [])
      |> Keyword.get(:before_commit_timeout, @before_commit_timeout_ms)

    fn ->
      run_before_commit_task(source, fn -> before_commit_check(source, opts) end, timeout_ms)
    end
  end

  @spec before_commit_check(WorkingFolder.t(), keyword()) :: :ok | {:error, move_error()}
  defp before_commit_check(source, opts) do
    dest_check = Keyword.get(opts, :destination_check)

    with :ok <- validate_before_commit_binding(opts),
         :ok <- ensure_destination_intact(dest_check),
         {:ok, refreshed_opts} <- refresh_opts(opts, source),
         :ok <-
           ensure_unreviewed_clean(
             Keyword.get(refreshed_opts, :session_id),
             source,
             Keyword.get(refreshed_opts, :review_context)
           ),
         :ok <- validate_before_commit_binding(opts) do
      ensure_destination_intact(dest_check)
    end
  end

  @spec validate_before_commit_binding(keyword()) :: :ok | {:error, :move_target_changed}
  defp validate_before_commit_binding(opts) do
    case Keyword.get(opts, :move_binding) do
      %MoveBinding{} = binding ->
        new_folder = WorkingFolder.at(binding.canonical_path)
        created_identity = Keyword.get(opts, :created_identity)
        MoveBinding.validate_for_folder_change(binding, new_folder, created_identity)

      _other ->
        :ok
    end
  end

  @spec fetch_destination_identity(String.t(), pid(), String.t() | nil, MoveBinding.t() | nil) ::
          {:ok, FileIdentity.t()} | {:error, :invalid_folder | :move_target_changed}
  defp fetch_destination_identity(canonical, session, session_id, %MoveBinding{} = binding) do
    case dir_identity(canonical) do
      identity when is_tuple(identity) and identity == binding.identity ->
        {:ok, identity}

      _missing_or_changed ->
        notify_stale_move(session, session_id, canonical)
        {:error, :move_target_changed}
    end
  end

  defp fetch_destination_identity(canonical, _session, _session_id, nil) do
    case dir_identity(canonical) do
      identity when is_tuple(identity) -> {:ok, identity}
      nil -> {:error, :invalid_folder}
    end
  end

  @spec ensure_created_identity(String.t(), FileIdentity.t() | nil) ::
          {:ok, FileIdentity.t()} | {:error, {:destination_changed, String.t()}}
  defp ensure_created_identity(_canonical, identity) when is_tuple(identity),
    do: {:ok, identity}

  defp ensure_created_identity(canonical, _nil),
    do: {:error, {:destination_changed, canonical}}

  @spec ensure_destination_intact({String.t(), FileIdentity.t() | nil} | nil) ::
          :ok | {:error, {:destination_changed, String.t()}}
  defp ensure_destination_intact(nil), do: :ok

  defp ensure_destination_intact({canonical, expected_identity})
       when is_binary(canonical) and is_tuple(expected_identity) do
    if dir_identity(canonical) == expected_identity,
      do: :ok,
      else: {:error, {:destination_changed, canonical}}
  end

  defp ensure_destination_intact({canonical, _nil}) when is_binary(canonical),
    do: {:error, {:destination_changed, canonical}}

  @spec attach_source_prefixes(move_attempt(), prepare_result()) :: move_attempt()
  defp attach_source_prefixes(attempt, {:ready, source, _target}),
    do: Map.put(attempt, :source_canon_prefixes, source_canon_prefixes(source))

  defp attach_source_prefixes(attempt, {:prompt_scratch_confirm, pending}),
    do: Map.put(attempt, :source_canon_prefixes, pending.source_canon_prefixes)

  defp attach_source_prefixes(attempt, _error), do: attempt

  @spec run_before_commit_task(
          WorkingFolder.t(),
          (-> :ok | {:error, move_error()}),
          pos_integer()
        ) :: :ok | {:error, move_error()}
  defp run_before_commit_task(source, work, timeout_ms) do
    task = Task.Supervisor.async_nolink(Minga.Eval.TaskSupervisor, work)
    down_ref = Process.monitor(task.pid)

    result =
      case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
        {:ok, outcome} -> outcome
        _timeout_or_exit -> {:error, {:review_unavailable, project_label(source)}}
      end

    await_task_down(down_ref)
    result
  catch
    :exit, _reason -> {:error, {:review_unavailable, project_label(source)}}
  end

  @spec await_task_down(reference()) :: :ok
  defp await_task_down(down_ref) do
    receive do
      {:DOWN, ^down_ref, :process, _pid, _reason} -> :ok
    after
      1_000 ->
        Process.demonitor(down_ref, [:flush])
        :ok
    end
  end

  @spec move_coordinator(keyword()) :: GenServer.server()
  defp move_coordinator(opts), do: Keyword.get(opts, :move_coordinator, MoveCoordinator)

  @spec adopt_claim(rollback_target()) :: :ok
  defp adopt_claim({:existing, canonical, claim, coord}),
    do: MoveCoordinator.mark_adopted(canonical, claim, coord)

  defp adopt_claim({:created, _published_git, _created_dirs, canonical, claim, _identity, coord}),
    do: MoveCoordinator.mark_adopted(canonical, claim, coord)

  @spec rollback_target(rollback_target()) :: :ok
  defp rollback_target({:existing, canonical, claim, coord}),
    do: MoveCoordinator.release_claim(canonical, claim, coord)

  defp rollback_target({:created, published_git, created_dirs, canonical, claim, identity, coord}) do
    _ =
      MoveCoordinator.rollback_if_unadopted(
        canonical,
        claim,
        identity,
        fn ->
          rollback_published_target(published_git, created_dirs)
        end,
        coord
      )

    :ok
  end

  @spec rollback_published_target(published_git(), [created_dir()]) :: :ok
  defp rollback_published_target({:published, dest_git, owned_git}, created_dirs) do
    cleanup_owned_tree(dest_git, owned_git)
    cleanup_created_dirs(created_dirs)
  end

  defp rollback_published_target(:not_published, created_dirs),
    do: cleanup_created_dirs(created_dirs)

  @spec reconcile_stale_after_refresh(WorkingFolder.t(), keyword()) :: move_error()
  defp reconcile_stale_after_refresh(source, opts) do
    case refresh_opts(opts, source) do
      {:ok, refreshed_opts} -> reconcile_stale_move_error(source, refreshed_opts)
      {:error, reason} -> reason
    end
  end

  @spec superseded_observation?(WorkingFolder.t() | nil, WorkingFolder.t()) :: boolean()
  defp superseded_observation?(nil, _new_folder), do: false

  defp superseded_observation?(observed, new_folder),
    do: not WorkingFolder.same_place?(observed, new_folder)

  @spec post_commit_finalize(
          WorkingFolder.t(),
          String.t(),
          boolean(),
          boolean(),
          destination_check(),
          boolean(),
          WorkingFolder.t() | nil,
          keyword()
        ) :: execute_result()
  defp post_commit_finalize(
         source,
         canonical,
         created?,
         move_files?,
         dest_check,
         superseded?,
         observed,
         opts
       )

  defp post_commit_finalize(
         source,
         canonical,
         created?,
         move_files?,
         dest_check,
         false,
         _observed,
         opts
       ),
       do: finalize_after_commit(source, canonical, created?, move_files?, dest_check, opts)

  defp post_commit_finalize(
         source,
         canonical,
         created?,
         move_files?,
         _dest_check,
         true,
         observed,
         _opts
       ),
       do: finalize_superseded_commit(source, canonical, created?, move_files?, observed)

  @spec finalize_superseded_commit(
          WorkingFolder.t(),
          String.t(),
          boolean(),
          boolean(),
          WorkingFolder.t() | nil
        ) :: execute_result()
  defp finalize_superseded_commit(
         {:scratch, dir} = scratch,
         canonical,
         created?,
         true,
         observed
       ) do
    if same_directory?(dir, canonical),
      do: {:ok, canonical, created?, false},
      else: {:error, {:superseded_scratch_transfer, scratch, observed}}
  end

  defp finalize_superseded_commit(source, canonical, created?, false, _observed) do
    if match?({:scratch, dir} when is_binary(dir), source) and
         not same_directory?(elem(source, 1), canonical) do
      _ = WorkingFolder.cleanup_if_empty(source)
    end

    {:ok, canonical, created?, false}
  end

  defp finalize_superseded_commit(_source, canonical, created?, move_files?, _observed),
    do: {:ok, canonical, created?, move_files?}

  @spec finalize_after_commit(
          WorkingFolder.t(),
          String.t(),
          boolean(),
          boolean(),
          destination_check(),
          keyword()
        ) :: execute_result()
  defp finalize_after_commit(source, canonical, created?, move_files?, dest_check, opts) do
    with :ok <- finalize_scratch_after_move(source, canonical, move_files?, dest_check, opts) do
      {:ok, canonical, created?, move_files?}
    end
  end

  @spec resolve_canonical_dir(String.t()) :: String.t()
  defp resolve_canonical_dir(path) do
    case Root.canonical_path(path) do
      {:ok, resolved} -> resolved
      {:error, _reason} -> path
    end
  end

  @spec canonical_target_key(String.t()) :: String.t()
  defp canonical_target_key(path) do
    normalized = Path.expand(path)
    Path.join(resolve_canonical_dir(Path.dirname(normalized)), Path.basename(normalized))
  end

  @spec refresh_opts(keyword(), WorkingFolder.t()) ::
          {:ok, keyword()} | {:error, move_error()}
  defp refresh_opts(opts, source) do
    case Keyword.get(opts, :refresh_review_context) do
      fun when is_function(fun, 0) ->
        case fun.() do
          {:ok, %{} = context} -> {:ok, Keyword.put(opts, :review_context, context)}
          %{} = context -> {:ok, Keyword.put(opts, :review_context, context)}
          {:error, :no_session} -> {:error, :no_session}
          {:error, :refresh_failed} -> {:error, {:review_unavailable, project_label(source)}}
        end

      _none ->
        {:ok, merge_live_registered_buffers(opts, source)}
    end
  end

  @spec merge_live_registered_buffers(keyword(), WorkingFolder.t()) :: keyword()
  defp merge_live_registered_buffers(opts, source) do
    case Keyword.get(opts, :review_context) do
      %{} = context ->
        known = MapSet.new(context.buffers)

        updated =
          context
          |> Map.put(:buffers, context.buffers ++ live_registered_buffers_in(source, known))
          |> Map.put(:merge_live_buffers?, true)

        Keyword.put(opts, :review_context, updated)

      _none ->
        opts
    end
  end

  @spec live_registered_buffers_in(WorkingFolder.t(), MapSet.t(pid())) :: [pid()]
  defp live_registered_buffers_in(source, known_pids) do
    with [_ | _] = canon_prefixes <- source_canon_prefixes(source),
         pid when is_pid(pid) <- Process.whereis(Minga.Buffer.Registry) do
      entries =
        Registry.select(Minga.Buffer.Registry, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])

      for {path, buf_pid} <- entries,
          is_binary(path),
          is_pid(buf_pid),
          not MapSet.member?(known_pids, buf_pid),
          Process.alive?(buf_pid),
          path_in_prefixes?(path, canon_prefixes),
          do: buf_pid
    else
      _none -> []
    end
  end

  @spec source_canon_prefixes(WorkingFolder.t()) :: [String.t()]
  defp source_canon_prefixes(source) do
    source
    |> source_roots()
    |> Enum.map(&(String.trim_trailing(canonical_scope_path(&1), "/") <> "/"))
    |> Enum.uniq()
  end

  @spec fallback_editor_canon_prefixes(WorkingFolder.t()) :: [String.t()]
  defp fallback_editor_canon_prefixes({kind, root}) when kind in [:project, :folder, :scratch],
    do: [String.trim_trailing(canonical_scope_path(root), "/") <> "/"]

  defp fallback_editor_canon_prefixes(_other), do: []

  @spec path_in_prefixes?(String.t(), [String.t()]) :: boolean()
  defp path_in_prefixes?(_path, []), do: false

  defp path_in_prefixes?(path, canon_prefixes) do
    canon_path = canonical_scope_path(path)
    Enum.any?(canon_prefixes, &String.starts_with?(canon_path, &1))
  end

  @spec canonical_scope_path(String.t()) :: String.t()
  defp canonical_scope_path(path) do
    expanded = Path.expand(path)

    case Root.canonical_path(expanded) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> canonical_missing_scope_path(expanded, Path.dirname(expanded))
    end
  end

  @spec canonical_missing_scope_path(String.t(), String.t()) :: String.t()
  defp canonical_missing_scope_path(path, path), do: path

  defp canonical_missing_scope_path(path, parent),
    do: Path.join(canonical_scope_path(parent), Path.basename(path))

  @spec create_missing_dirs(String.t()) :: {:ok, [created_dir()]} | {:error, move_error()}
  defp create_missing_dirs(path) do
    with {:ok, dirs_to_create} <- missing_dirs_top_down(path, []) do
      mkdir_chain(dirs_to_create, [])
    end
  end

  @spec missing_dirs_top_down(String.t(), [String.t()]) ::
          {:ok, [String.t()]} | {:error, move_error()}
  defp missing_dirs_top_down(path, acc) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        {:ok, acc}

      {:ok, %File.Stat{type: :symlink}} ->
        if File.dir?(path), do: {:ok, acc}, else: {:error, {:mkdir_failed, path, :enotdir}}

      {:ok, _other_stat} ->
        {:error, {:mkdir_failed, path, :eexist}}

      {:error, :enoent} ->
        parent = Path.dirname(path)

        if parent == path do
          {:error, {:mkdir_failed, path, :enoent}}
        else
          missing_dirs_top_down(parent, [path | acc])
        end

      {:error, reason} ->
        {:error, {:mkdir_failed, path, reason}}
    end
  end

  @spec mkdir_chain([String.t()], [created_dir()]) ::
          {:ok, [created_dir()]} | {:error, move_error()}
  defp mkdir_chain([], created_dirs), do: {:ok, created_dirs}

  defp mkdir_chain([dir | rest], created_dirs) do
    case File.mkdir(dir) do
      :ok ->
        mkdir_chain(rest, [{dir, dir_identity(dir)} | created_dirs])

      {:error, :eexist} ->
        if File.dir?(dir) do
          mkdir_chain(rest, created_dirs)
        else
          cleanup_created_dirs(created_dirs)
          {:error, {:mkdir_failed, dir, :eexist}}
        end

      {:error, reason} ->
        cleanup_created_dirs(created_dirs)
        {:error, {:mkdir_failed, dir, reason}}
    end
  end

  @spec dir_identity(String.t()) :: FileIdentity.t() | nil
  defp dir_identity(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory} = stat} -> FileIdentity.from_stat(stat)
      _other -> nil
    end
  end

  @spec entry_identity(String.t()) :: FileIdentity.t() | nil
  defp entry_identity(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{} = stat} -> FileIdentity.from_stat(stat)
      _other -> nil
    end
  end

  @spec snapshot_owned_tree(String.t()) :: owned_tree()
  defp snapshot_owned_tree(root) do
    case dir_identity(root) do
      nil ->
        {nil, [], []}

      root_id ->
        {files, subdirs} = walk_owned_tree(root, "", [], [])
        {root_id, files, subdirs}
    end
  end

  @spec walk_owned_tree(String.t(), String.t(), [owned_entry()], [owned_entry()]) ::
          {[owned_entry()], [owned_entry()]}
  defp walk_owned_tree(base, rel, files, subdirs) do
    current = if rel == "", do: base, else: Path.join(base, rel)

    case File.ls(current) do
      {:ok, names} -> walk_owned_names(base, rel, names, files, subdirs)
      {:error, _reason} -> {files, subdirs}
    end
  end

  @spec walk_owned_names(
          String.t(),
          String.t(),
          [String.t()],
          [owned_entry()],
          [owned_entry()]
        ) :: {[owned_entry()], [owned_entry()]}
  defp walk_owned_names(base, rel, names, files, subdirs) do
    Enum.reduce(names, {files, subdirs}, fn name, {acc_files, acc_subdirs} ->
      child_rel = if rel == "", do: name, else: Path.join(rel, name)
      child_abs = Path.join(base, child_rel)
      accumulate_owned_entry(base, child_rel, child_abs, acc_files, acc_subdirs)
    end)
  end

  @spec accumulate_owned_entry(
          String.t(),
          String.t(),
          String.t(),
          [owned_entry()],
          [owned_entry()]
        ) :: {[owned_entry()], [owned_entry()]}
  defp accumulate_owned_entry(base, child_rel, child_abs, files, subdirs) do
    case File.lstat(child_abs) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        walk_owned_tree(base, child_rel, files, [
          {child_rel, FileIdentity.from_stat(stat)} | subdirs
        ])

      {:ok, %File.Stat{} = stat} ->
        {[{child_rel, FileIdentity.from_stat(stat)} | files], subdirs}

      {:error, _reason} ->
        {files, subdirs}
    end
  end

  @spec cleanup_stage_dir(String.t(), FileIdentity.t() | nil, owned_tree()) :: :ok
  defp cleanup_stage_dir(stage_dir, stage_identity, owned_git) do
    cleanup_owned_tree(Path.join(stage_dir, ".git"), owned_git)

    if is_tuple(stage_identity) and dir_identity(stage_dir) == stage_identity do
      _ = File.rmdir(stage_dir)
    end

    :ok
  end

  @spec cleanup_owned_tree(String.t(), owned_tree()) :: :ok
  defp cleanup_owned_tree(_root, {nil, _files, _subdirs}), do: :ok

  defp cleanup_owned_tree(root, {root_id, files, subdirs}) do
    if dir_identity(root) == root_id do
      Enum.each(files, &remove_owned_file(root, &1))
      Enum.each(subdirs, &remove_owned_subdir(root, &1))
      if dir_identity(root) == root_id, do: _ = File.rmdir(root)
    end

    :ok
  end

  @spec remove_owned_file(String.t(), owned_entry()) :: :ok
  defp remove_owned_file(root, {rel, expected_id}) do
    abs = Path.join(root, rel)
    if entry_identity(abs) == expected_id, do: _ = File.rm(abs)
    :ok
  end

  @spec remove_owned_subdir(String.t(), owned_entry()) :: :ok
  defp remove_owned_subdir(root, {rel, expected_id}) do
    abs = Path.join(root, rel)
    if dir_identity(abs) == expected_id, do: _ = File.rmdir(abs)
    :ok
  end

  @spec cleanup_created_dirs([created_dir()]) :: :ok
  defp cleanup_created_dirs(created_dirs) do
    Enum.each(created_dirs, fn {dir, expected_identity} ->
      if is_tuple(expected_identity) and dir_identity(dir) == expected_identity do
        _ = File.rmdir(dir)
      end
    end)
  end

  @spec prepared_origin_current?(EditorState.t(), String.t(), pid(), origin()) :: boolean()
  defp prepared_origin_current?(state, session_id, session, :prompt),
    do: active_local_session(state) == {session_id, session}

  defp prepared_origin_current?(state, session_id, session, :tool),
    do: resolve_local_session(state, session_id) == session

  @spec open_prompt_if_still_eligible(
          EditorState.t(),
          String.t(),
          WorkingFolder.t(),
          WorkingFolder.t() | [String.t()]
        ) :: EditorState.t()
  defp open_prompt_if_still_eligible(state, session_id, source, scope_check) do
    cond do
      EditorState.in_flight_project_move?(state, session_id) ->
        state
        |> NoticeWorkflow.publish("A project move is already in progress for this chat.")
        |> MingaEditor.schedule_render(16)

      conversation_busy?(state, session_id) ->
        state
        |> NoticeWorkflow.publish(@busy_message)
        |> MingaEditor.schedule_render(16)

      unreviewed_edits?(state, session_id, scope_check) ->
        state
        |> NoticeWorkflow.publish(unreviewed_message(project_label(source)))
        |> MingaEditor.schedule_render(16)

      ModalWorkflow.admit_open(state, :prompt) != :ok ->
        state

      true ->
        state
        |> resync_pending_folder(session_id)
        |> PromptUI.open(MovePrompt, default: "")
        |> MingaEditor.schedule_render(16)
    end
  end

  @spec maybe_check_existing_collisions(String.t(), WorkingFolder.move_target()) ::
          :ok | {:error, move_error()}
  defp maybe_check_existing_collisions(dir, {:existing, target_dir}),
    do: check_scratch_collisions(dir, target_dir)

  defp maybe_check_existing_collisions(_dir, {:create, _target_dir}), do: :ok

  @spec preflight_scratch_collision(WorkingFolder.t(), WorkingFolder.move_target(), boolean()) ::
          :ok | {:error, move_error()}
  defp preflight_scratch_collision({:scratch, dir}, {:existing, target_dir}, true) do
    if same_directory?(dir, target_dir),
      do: :ok,
      else: check_scratch_collisions(dir, target_dir)
  end

  defp preflight_scratch_collision(_source, _target, _move_files?), do: :ok

  @spec finalize_scratch_after_move(
          WorkingFolder.t(),
          String.t(),
          boolean(),
          destination_check(),
          keyword()
        ) :: :ok | {:error, move_error()}
  defp finalize_scratch_after_move(
         {:scratch, dir} = scratch,
         canonical,
         move_files?,
         dest_check,
         opts
       ) do
    cond do
      same_directory?(dir, canonical) ->
        :ok

      move_files? ->
        move_scratch_files_checked(dir, canonical, dest_check, opts)

      true ->
        _ = cleanup_scratch_after_commit(scratch, canonical)
        :ok
    end
  end

  defp finalize_scratch_after_move(_other, _canonical, _move_files?, _dest_check, _opts), do: :ok

  @spec move_scratch_files_checked(String.t(), String.t(), destination_check(), keyword()) ::
          :ok | {:error, move_error()}
  defp move_scratch_files_checked(dir, canonical, dest_check, opts) do
    with :ok <- ensure_destination_intact_for_opts(dest_check, opts) do
      move_scratch_files(
        dir,
        canonical,
        Keyword.put(opts, :target_identity, dest_check_identity(dest_check))
      )
    end
  end

  @spec dest_check_identity(destination_check()) :: FileIdentity.t() | nil
  defp dest_check_identity({_path, id}) when is_tuple(id), do: id
  defp dest_check_identity(_other), do: nil

  @spec ensure_destination_intact_for_opts(destination_check(), keyword()) ::
          :ok | {:error, move_error()}
  defp ensure_destination_intact_for_opts(dest_check, opts) do
    case ensure_destination_intact(dest_check) do
      :ok ->
        :ok

      {:error, {:destination_changed, _path}} = err ->
        if Keyword.has_key?(opts, :move_binding), do: {:error, :move_target_changed}, else: err
    end
  end

  @spec same_directory?(String.t(), String.t()) :: boolean()
  defp same_directory?(path_a, path_b) when is_binary(path_a) and is_binary(path_b) do
    canon_same? =
      case {Root.canonical_path(path_a), Root.canonical_path(path_b)} do
        {{:ok, canon_a}, {:ok, canon_b}} -> canon_a == canon_b
        _error -> Path.expand(path_a) == Path.expand(path_b)
      end

    identity_same? =
      case {dir_identity(path_a), dir_identity(path_b)} do
        {id_a, id_b} when is_tuple(id_a) and is_tuple(id_b) -> id_a == id_b
        _missing -> false
      end

    canon_same? or identity_same?
  end

  @spec ensure_movable_destination(WorkingFolder.t()) :: :ok | {:error, :invalid_folder}
  defp ensure_movable_destination(folder) do
    if WorkingFolder.available?(folder), do: :ok, else: {:error, :invalid_folder}
  end

  @spec call_change_working_folder(
          pid(),
          WorkingFolder.t(),
          WorkingFolder.t(),
          Session.move_fence(),
          keyword()
        ) ::
          {:ok, Session.move_commit_receipt()}
          | {:error, term()}
          | {:uncertain_commit, term()}
  defp call_change_working_folder(session, source, new_folder, fence, opts) do
    call_opts =
      opts
      |> Keyword.get(:session_call_opts, [])
      |> Keyword.put_new(:before_commit, make_before_commit_fn(source, opts))
      |> Keyword.put(:commit_receipt?, true)
      |> Keyword.put(:commit_token, Keyword.get(opts, :commit_token))
      |> maybe_put_bound_session_opts(source, opts)

    case Session.change_working_folder(session, new_folder, fence, call_opts) do
      {:ok, receipt} -> {:ok, receipt}
      :ok -> {:ok, {:committed, 0}}
      {:error, _reason} = error -> error
    end
  catch
    :exit, :noproc -> {:error, :no_session}
    :exit, {:noproc, _reason} -> {:error, :no_session}
    :exit, reason -> {:uncertain_commit, reason}
  end

  @spec safe_working_folder_snapshot(pid(), keyword(), term()) ::
          {:ok,
           {WorkingFolder.t() | nil, non_neg_integer(),
            Session.move_commit_receipt() | :not_committed}}
          | :unavailable
  defp safe_working_folder_snapshot(session, opts, commit_token) do
    probe_timeout =
      opts
      |> Keyword.get(:session_call_opts, [])
      |> Keyword.get(:probe_timeout, 5_000)

    {:ok, Session.working_folder_snapshot(session, probe_timeout, commit_token)}
  catch
    :exit, _reason -> :unavailable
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
          pid() | nil,
          AgentConnection.pending_move_input(),
          origin(),
          reference() | nil,
          non_neg_integer() | nil,
          non_neg_integer()
        ) :: EditorState.t()
  defp handle_busy_move(
         state,
         session_id,
         session,
         target_path,
         :tool,
         ref,
         prep_gen,
         attempt_epoch
       ) do
    cond do
      is_reference(ref) and not EditorState.current_project_move?(state, session_id, ref) ->
        drain_superseded_busy_move(state, session_id, session, ref)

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
        retry_settled_busy_move(
          state,
          session_id,
          session,
          target_path,
          ref,
          prep_gen,
          attempt_epoch
        )
    end
  end

  defp handle_busy_move(
         state,
         session_id,
         session,
         _target_path,
         :prompt,
         ref,
         _prep_gen,
         _attempt_epoch
       ) do
    if is_reference(ref) and not EditorState.current_project_move?(state, session_id, ref) do
      drain_superseded_busy_move(state, session_id, session, ref)
    else
      state
      |> clear_request_state(session_id, ref)
      |> sync_active_workspace_to_conversation(session_id)
      |> NoticeWorkflow.publish(@busy_message)
    end
  end

  @spec drain_superseded_busy_move(EditorState.t(), String.t(), pid() | nil, reference()) ::
          EditorState.t()
  defp drain_superseded_busy_move(state, session_id, session, ref) do
    live_session = resolve_local_session(state, session_id) || session

    state =
      state
      |> EditorState.prune_attempt_seq_if_unused(ref)
      |> settle_deferred_checks_after_error(session_id, nil)

    state =
      if is_pid(live_session),
        do: run_pending_for_session(state, session_id, live_session),
        else: state

    MingaEditor.schedule_render(state, 16)
  end

  @spec retry_settled_busy_move(
          EditorState.t(),
          String.t(),
          pid() | nil,
          AgentConnection.pending_move_input(),
          reference() | nil,
          non_neg_integer() | nil,
          non_neg_integer()
        ) :: EditorState.t()
  defp retry_settled_busy_move(
         state,
         session_id,
         session,
         target_path,
         ref,
         prep_gen,
         attempt_epoch
       ) do
    live_session = resolve_local_session(state, session_id)

    settled_by_gen? =
      is_integer(prep_gen) and idle_generation(state, session_id) > prep_gen and
        is_pid(session) and live_session == session

    settled_by_epoch? =
      match?(
        {true, _},
        EditorState.project_move_settled_since?(state, session_id, ref, attempt_epoch)
      )

    cond do
      (settled_by_gen? or settled_by_epoch?) and is_pid(live_session) ->
        start_prepare(state, session_id, live_session, target_path, :tool, ref: ref)

      settled_by_epoch? ->
        state
        |> clear_request_state(session_id, ref)
        |> NoticeWorkflow.publish(format_error(:no_session))
        |> MingaEditor.schedule_render(16)

      true ->
        put_pending_tool_move(state, session_id, target_path)
    end
  end

  @spec sanitize_exit_reason(term()) :: term()
  defp sanitize_exit_reason({reason, {GenServer, :call, _args}}), do: sanitize_exit_reason(reason)
  defp sanitize_exit_reason(reason), do: reason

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

  @spec drain_on_idle_signal(EditorState.t(), String.t(), pid()) :: EditorState.t()
  defp drain_on_idle_signal(state, session_id, session_pid) do
    cond do
      EditorState.in_flight_project_move?(state, session_id) ->
        state

      task_running?(state, session_pid, session_id) ->
        state

      approval_waiting?(state, session_id) ->
        state

      true ->
        drain_pending_tool_move(state, session_id, session_pid)
    end
  end

  @spec approval_waiting?(EditorState.t(), String.t()) :: boolean()
  defp approval_waiting?(state, session_id) do
    match?(
      {:ok, %Conversation{status: :approval_waiting}},
      Conversations.fetch(state, session_id)
    )
  end

  @spec drain_pending_tool_move(EditorState.t(), String.t(), pid()) :: EditorState.t()
  defp drain_pending_tool_move(state, session_id, session_pid) do
    if Map.has_key?(state.agent_connection.concurrent_tool_prepare_refs, session_id) do
      state
    else
      do_drain_pending_tool_move(state, session_id, session_pid)
    end
  end

  @spec do_drain_pending_tool_move(EditorState.t(), String.t(), pid()) :: EditorState.t()
  defp do_drain_pending_tool_move(state, session_id, session_pid) do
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
            {ref, _attempt_epoch, state} =
              EditorState.ensure_project_move_attempt(state, session_id)

            start_prepare(state, session_id, session_pid, canonical_path, :tool, ref: ref)
        end
    end
  end

  @spec present_or_retain_confirm(EditorState.t(), pending_target(), keyword()) :: EditorState.t()
  defp present_or_retain_confirm(state, %{session_id: session_id} = pending, opts) do
    request_id = Map.get(pending, :request_id)

    if is_reference(request_id) and
         not EditorState.current_project_move?(state, session_id, request_id) do
      state
    else
      do_present_or_retain_confirm(state, pending, request_id, opts)
    end
  end

  @spec do_present_or_retain_confirm(
          EditorState.t(),
          pending_target(),
          reference() | nil,
          keyword()
        ) :: EditorState.t()
  defp do_present_or_retain_confirm(state, %{session_id: session_id} = pending, request_id, opts) do
    case resolve_local_session(state, session_id) do
      live_session when is_pid(live_session) ->
        pending = %{pending | session: live_session}
        pending_scope = Map.get(pending, :source_canon_prefixes, pending.source)

        cond do
          conversation_busy?(state, session_id) ->
            {_old, state} = EditorState.pop_pending_project_move_confirm(state, session_id)
            {_ref, attempt_epoch, state} = ensure_request_attempt(state, session_id, request_id)
            queued = Map.get(pending, :move_binding) || elem(pending.target, 1)

            handle_busy_move(
              state,
              session_id,
              live_session,
              queued,
              pending.origin,
              request_id,
              nil,
              attempt_epoch
            )

          unreviewed_edits?(state, session_id, pending_scope) ->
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
        case find_task_by_session_id(state, session_id) do
          %Tasks.Entry{pid: session} when is_pid(session) and node(session) == node() -> session
          _ -> nil
        end
    end
  end

  @spec find_task_by_session_id(EditorState.t(), String.t()) :: Tasks.Entry.t() | nil
  defp find_task_by_session_id(state, session_id) do
    state.agent_connection.tasks.entries
    |> Map.values()
    |> Enum.find(&(&1.task_id == session_id))
  end

  @spec session_id_for_pid(EditorState.t(), pid()) :: String.t() | nil
  defp session_id_for_pid(state, session_pid) do
    case Conversations.id_for_session(state, session_pid) do
      id when is_binary(id) ->
        id

      nil ->
        case Tasks.fetch(state.agent_connection.tasks, session_pid) do
          {:ok, %Tasks.Entry{task_id: id}} when is_binary(id) -> id
          _ -> nil
        end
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
      {:ok, %Conversation{session: session, status: status}} ->
        task_running?(state, session, session_id) or
          status not in [:idle, :stopped, :error, :plan]

      :error ->
        case find_task_by_session_id(state, session_id) do
          %Tasks.Entry{status: status} -> status not in [:idle, :stopped, :error, :plan]
          nil -> false
        end
    end
  end

  @spec task_running?(EditorState.t(), pid() | nil, String.t()) :: boolean()
  defp task_running?(state, session, session_id) when is_pid(session) do
    case Tasks.fetch(state.agent_connection.tasks, session, session_id) do
      {:ok, %Tasks.Entry{stop_target: {_, _}}} -> true
      _other -> false
    end
  end

  defp task_running?(_state, _session, _session_id), do: false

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

  @spec non_empty_entries(String.t()) :: [String.t()]
  defp non_empty_entries(dir) do
    case File.ls(dir) do
      {:ok, entries} -> Enum.sort(entries)
      {:error, _reason} -> []
    end
  end

  @spec git_init(String.t()) :: :ok | {:error, move_error()}
  defp git_init(path) do
    case Minga.Git.System.init_repo(path) do
      :ok -> :ok
      {:error, output} -> {:error, {:git_init_failed, path, output}}
    end
  end

  @spec put_pending_tool_move(
          EditorState.t(),
          String.t(),
          AgentConnection.pending_move_input()
        ) :: EditorState.t()
  defp put_pending_tool_move(state, session_id, canonical_path),
    do: EditorState.put_pending_project_move(state, session_id, canonical_path)

  @spec pop_pending_tool_move(EditorState.t(), String.t()) ::
          {AgentConnection.pending_move_input() | nil, EditorState.t()}
  defp pop_pending_tool_move(state, session_id),
    do: EditorState.pop_pending_project_move(state, session_id)

  @spec move_input_path(AgentConnection.pending_move_input()) :: String.t()
  defp move_input_path(%MoveBinding{canonical_path: canonical}), do: canonical
  defp move_input_path(path) when is_binary(path), do: path

  @spec move_input_binding(AgentConnection.pending_move_input()) :: MoveBinding.t() | nil
  defp move_input_binding(%MoveBinding{} = binding), do: binding
  defp move_input_binding(_path), do: nil

  @spec maybe_put_bound_session_opts(keyword(), WorkingFolder.t(), keyword()) :: keyword()
  defp maybe_put_bound_session_opts(call_opts, source, opts) do
    case Keyword.get(opts, :move_binding) do
      %MoveBinding{} = binding ->
        call_opts
        |> Keyword.put(:move_binding, binding)
        |> Keyword.put(:expected_source, source)
        |> maybe_put_created_identity_opt(Keyword.get(opts, :created_identity))
        |> maybe_put_expected_session_id_opt(Keyword.get(opts, :session_id))

      _other ->
        call_opts
    end
  end

  @spec maybe_put_created_identity_opt(keyword(), FileIdentity.t() | nil) :: keyword()
  defp maybe_put_created_identity_opt(opts, nil), do: opts
  defp maybe_put_created_identity_opt(opts, id), do: Keyword.put(opts, :created_identity, id)

  @spec maybe_put_expected_session_id_opt(keyword(), String.t() | nil) :: keyword()
  defp maybe_put_expected_session_id_opt(opts, id) when is_binary(id),
    do: Keyword.put(opts, :expected_session_id, id)

  defp maybe_put_expected_session_id_opt(opts, _id), do: opts

  @spec validate_bound_target_opt(pid(), String.t() | nil, MoveBinding.t() | nil) ::
          :ok | {:error, :move_target_changed}
  defp validate_bound_target_opt(_session, _session_id, nil), do: :ok

  defp validate_bound_target_opt(session, session_id, %MoveBinding{} = binding),
    do: validate_bound_target(session, session_id, binding)

  @spec validate_bound_target(pid(), String.t() | nil, MoveBinding.t()) ::
          :ok | {:error, :move_target_changed}
  defp validate_bound_target(session, session_id, %MoveBinding{} = binding) do
    case MoveBinding.validate(binding) do
      :ok ->
        :ok

      {:error, :move_target_changed} ->
        notify_stale_move(session, session_id, binding.canonical_path)
        {:error, :move_target_changed}
    end
  end

  @spec ensure_movable_destination_for_opts(
          WorkingFolder.t(),
          pid(),
          String.t() | nil,
          MoveBinding.t() | nil
        ) :: :ok | {:error, :invalid_folder | :move_target_changed}
  defp ensure_movable_destination_for_opts(new_folder, session, session_id, %MoveBinding{} = b) do
    if WorkingFolder.available?(new_folder) do
      :ok
    else
      notify_stale_move(session, session_id, b.canonical_path)
      {:error, :move_target_changed}
    end
  end

  defp ensure_movable_destination_for_opts(new_folder, _session, _session_id, nil),
    do: ensure_movable_destination(new_folder)

  @spec ensure_move_parents(
          pid(),
          String.t() | nil,
          String.t(),
          String.t(),
          MoveBinding.t() | nil
        ) ::
          {:ok, [created_dir()]} | {:error, move_error()}
  defp ensure_move_parents(_session, _session_id, _path, parent, nil),
    do: create_missing_dirs(parent)

  defp ensure_move_parents(session, session_id, path, _parent, %MoveBinding{ancestor: ancestor}) do
    ensure_canonical_parent(session, session_id, path, ancestor)
  end

  @spec validate_created_binding(
          pid(),
          String.t() | nil,
          MoveBinding.t() | nil,
          WorkingFolder.t(),
          FileIdentity.t()
        ) :: :ok | {:error, :move_target_changed}
  defp validate_created_binding(_session, _session_id, nil, _new_folder, _dest_identity), do: :ok

  defp validate_created_binding(
         session,
         session_id,
         %MoveBinding{} = binding,
         new_folder,
         dest_identity
       ) do
    case MoveBinding.validate_for_folder_change(binding, new_folder, dest_identity) do
      :ok ->
        :ok

      {:error, :move_target_changed} ->
        notify_stale_move(session, session_id, binding.canonical_path)
        {:error, :move_target_changed}
    end
  end

  @spec verify_origin_session(pid(), String.t() | nil, WorkingFolder.t()) ::
          :ok | {:error, :session_changed | :source_folder_changed | :no_session}
  defp verify_origin_session(session, expected_session_id, expected_source) do
    # minga:allow-blocking — runs inside a supervised Task worker, never on the Editor GenServer
    id_ok? = is_nil(expected_session_id) or Session.session_id(session) == expected_session_id

    cond do
      not id_ok? -> {:error, :session_changed}
      Session.working_folder(session) != expected_source -> {:error, :source_folder_changed}
      true -> :ok
    end
  catch
    :exit, _reason -> {:error, :no_session}
  end

  @spec notify_stale_move(pid(), String.t() | nil, String.t()) :: :ok
  defp notify_stale_move(session, session_id, canonical) when is_binary(session_id) do
    message =
      "Not moved: #{Project.collapse_home(canonical)} or its creation status changed after approval. Request a new move to approve it."

    Session.add_system_message_for_id(session, session_id, message, :info)
  catch
    :exit, _reason -> :ok
  end

  defp notify_stale_move(session, nil, canonical) do
    message =
      "Not moved: #{Project.collapse_home(canonical)} or its creation status changed after approval. Request a new move to approve it."

    Session.add_system_message(session, message, :info)
  catch
    :exit, _reason -> :ok
  end

  @spec ensure_canonical_parent(
          pid(),
          String.t() | nil,
          String.t(),
          {String.t(), FileIdentity.t()} | nil
        ) :: {:ok, [created_dir()]} | {:error, move_error()}
  defp ensure_canonical_parent(session, session_id, canonical, {ancestor_dir, ancestor_id}) do
    parent_dir = Path.dirname(canonical)

    with :ok <- verify_directory_identity(ancestor_dir, ancestor_id),
         {:ok, segments} <- missing_parent_segments(ancestor_dir, parent_dir),
         {:ok, final_id, created} <-
           create_parent_segments(segments, ancestor_dir, ancestor_id, []),
         {:ok, ^parent_dir} <- Root.canonical_path(parent_dir),
         :ok <- verify_directory_identity(parent_dir, final_id) do
      {:ok, created}
    else
      {:error, {:mkdir_failed_with_rollback, created, err}} ->
        cleanup_created_dirs(created)
        {:error, err}

      {:error, {:stale_with_rollback, created}} ->
        cleanup_created_dirs(created)
        notify_stale_move(session, session_id, canonical)
        {:error, :move_target_changed}

      _changed ->
        notify_stale_move(session, session_id, canonical)
        {:error, :move_target_changed}
    end
  end

  defp ensure_canonical_parent(session, session_id, canonical, nil) do
    notify_stale_move(session, session_id, canonical)
    {:error, :move_target_changed}
  end

  @spec missing_parent_segments(String.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, :move_target_changed}
  defp missing_parent_segments(ancestor_dir, ancestor_dir), do: {:ok, []}

  defp missing_parent_segments(ancestor_dir, parent_dir) do
    rel = Path.relative_to(parent_dir, ancestor_dir)
    segments = Path.split(rel)

    if Path.type(rel) == :relative and not Enum.any?(segments, &(&1 in [".", ".."])),
      do: {:ok, segments},
      else: {:error, :move_target_changed}
  end

  # shortcut: BEAM lacks dirfd/RENAME_NOREPLACE, check-then-rename and FileIdentity have a small local race window
  @spec create_parent_segments(
          [String.t()],
          String.t(),
          FileIdentity.t(),
          [created_dir()]
        ) ::
          {:ok, FileIdentity.t(), [created_dir()]}
          | {:error,
             {:stale_with_rollback, [created_dir()]}
             | {:mkdir_failed_with_rollback, [created_dir()], move_error()}}
  defp create_parent_segments([], _current_dir, current_id, created),
    do: {:ok, current_id, created}

  defp create_parent_segments([seg | rest], current_dir, current_id, created) do
    next_dir = Path.join(current_dir, seg)

    with :ok <- verify_directory_identity(current_dir, current_id),
         {:ok, next_id} <- mkdir_exclusive_and_pin(next_dir) do
      updated = [{next_dir, next_id} | created]

      with :ok <- sync_dir_result(current_dir),
           :ok <- sync_dir_result(next_dir) do
        create_parent_segments(rest, next_dir, next_id, updated)
      else
        {:error, {:file_move_failed, failed_dir, reason}} ->
          {:error, {:mkdir_failed_with_rollback, updated, {:mkdir_failed, failed_dir, reason}}}
      end
    else
      {:error, :move_target_changed} ->
        {:error, {:stale_with_rollback, created}}

      {:error, {:mkdir_failed, _, _} = err} ->
        {:error, {:mkdir_failed_with_rollback, created, err}}
    end
  end

  @spec mkdir_exclusive_and_pin(String.t()) ::
          {:ok, FileIdentity.t()} | {:error, :move_target_changed | move_error()}
  defp mkdir_exclusive_and_pin(dir) do
    case File.mkdir(dir) do
      :ok ->
        case dir_identity(dir) do
          id when is_tuple(id) -> {:ok, id}
          nil -> {:error, :move_target_changed}
        end

      {:error, :eexist} ->
        {:error, :move_target_changed}

      {:error, reason} ->
        {:error, {:mkdir_failed, dir, reason}}
    end
  end

  @spec verify_directory_identity(String.t(), FileIdentity.t()) ::
          :ok | {:error, :move_target_changed}
  defp verify_directory_identity(dir, expected_id) do
    if dir_identity(dir) == expected_id, do: :ok, else: {:error, :move_target_changed}
  end

  @spec ensure_different_destination(
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          FileIdentity.t() | nil
        ) :: :ok | {:error, :same_directory}
  defp ensure_different_destination(source, target, target_identity) do
    source_root = WorkingFolder.root(source)
    target_path = target_path_for_check(target)

    if is_binary(source_root) and
         (same_canonical_path?(source_root, target_path) or
            same_directory_identity?(source_root, target_path, target_identity)) do
      {:error, :same_directory}
    else
      :ok
    end
  end

  @spec target_path_for_check(WorkingFolder.move_target()) :: String.t()
  defp target_path_for_check({:existing, path}), do: path
  defp target_path_for_check({:create, path}), do: path

  @spec same_canonical_path?(String.t(), String.t()) :: boolean()
  defp same_canonical_path?(source_root, target_path) do
    case {Root.canonical_path(source_root), Root.canonical_path(target_path)} do
      {{:ok, canon_src}, {:ok, canon_dst}} -> canon_src == canon_dst
      _missing -> false
    end
  end

  @spec same_directory_identity?(String.t(), String.t(), FileIdentity.t() | nil) :: boolean()
  defp same_directory_identity?(source_root, target_path, target_identity) do
    case {capture_entry_identity(source_root), resolve_target_id(target_path, target_identity)} do
      {{:ok, src_id}, {:ok, dst_id}} -> src_id == dst_id
      _missing -> false
    end
  end

  @spec resolve_target_id(String.t(), FileIdentity.t() | nil) ::
          {:ok, FileIdentity.t()} | {:error, term()}
  defp resolve_target_id(_target_path, target_identity) when is_tuple(target_identity),
    do: {:ok, target_identity}

  defp resolve_target_id(target_path, nil), do: capture_entry_identity(target_path)

  @spec cleanup_scratch_after_commit(WorkingFolder.t(), String.t()) :: :ok
  defp cleanup_scratch_after_commit({:scratch, dir} = scratch, canonical) do
    if same_directory?(dir, canonical) do
      :ok
    else
      _ = WorkingFolder.cleanup_if_empty(scratch)
      :ok
    end
  end

  @spec capture_source_identity(WorkingFolder.t(), boolean()) ::
          {:ok, FileIdentity.t() | nil} | {:error, move_error()}
  defp capture_source_identity({:scratch, dir}, true) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory} = stat} -> {:ok, FileIdentity.from_stat(stat)}
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, {:file_move_failed, dir, reason}}
    end
  end

  defp capture_source_identity(_source, _move_files?), do: {:ok, nil}

  @spec transfer_ops_from_opts(keyword()) :: transfer_ops()
  defp transfer_ops_from_opts(opts) do
    %{
      move_fn: Keyword.get(opts, :move_fn, &File.rename/2),
      cp_r_fn: Keyword.get(opts, :cp_r_fn, &File.cp_r/2),
      rm_rf_fn: Keyword.get(opts, :rm_rf_fn, &File.rm_rf/1),
      install_fn: Keyword.get(opts, :install_fn, &File.rename/2),
      restore_fn: Keyword.get(opts, :restore_fn, &File.rename/2),
      chmod_fn: Keyword.get(opts, :chmod_fn, &PlatformSystem.chmod_preserving_special/2)
    }
  end

  @spec normalize_scratch_transfer_error(String.t(), term()) :: {:error, move_error()}
  defp normalize_scratch_transfer_error(_scratch_dir, :move_target_changed),
    do: {:error, :move_target_changed}

  defp normalize_scratch_transfer_error(_scratch_dir, {:collision, _} = collision),
    do: {:error, collision}

  defp normalize_scratch_transfer_error(_scratch_dir, {:file_move_failed, _, _} = failure),
    do: {:error, failure}

  defp normalize_scratch_transfer_error(
         _scratch_dir,
         {:retain_target_failure, _, _} = retain
       ),
       do: {:error, retain}

  defp normalize_scratch_transfer_error(scratch_dir, reason),
    do: {:error, {:file_move_failed, scratch_dir, reason}}

  @spec freeze_transfer_manifest(
          String.t(),
          String.t(),
          FileIdentity.t() | nil
        ) :: {:ok, transfer_manifest() | nil} | {:error, move_error()}
  defp freeze_transfer_manifest(dir, canonical, target_identity) do
    case File.ls(dir) do
      {:ok, []} ->
        {:ok, nil}

      {:ok, entries} ->
        {:ok,
         %{
           source_dir: dir,
           target_dir: canonical,
           entries: Enum.sort(entries),
           target_identity: target_identity
         }}

      {:error, reason} ->
        {:error, {:file_move_failed, dir, reason}}
    end
  end

  @spec transfer_entries([String.t()], transfer_ctx()) ::
          {:ok, [moved_entry()]} | {:error, term()}
  defp transfer_entries(entries, ctx) do
    entries
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn name, {:ok, moved} ->
      transfer_single_entry(name, moved, ctx)
    end)
    |> finish_transfer_entries(ctx)
  end

  @spec finish_transfer_entries({:ok, [moved_entry()]} | {:error, term()}, transfer_ctx()) ::
          {:ok, [moved_entry()]} | {:error, term()}
  defp finish_transfer_entries({:error, _reason} = err, _ctx), do: err

  defp finish_transfer_entries({:ok, moved}, ctx) do
    case sync_copied_destinations(moved, ctx) do
      :ok -> finish_transfer_durability(moved, ctx)
      {:error, reason} -> rollback_sync_failure(moved, ctx, reason)
    end
  end

  @spec finish_transfer_durability([moved_entry()], transfer_ctx()) ::
          {:ok, [moved_entry()]} | {:error, term()}
  defp finish_transfer_durability(moved, ctx) do
    with {:ok, done} <- delete_exdev_sources(moved, ctx),
         :ok <- sync_transfer_directories(ctx) do
      {:ok, done}
    else
      {:error, {:file_move_failed, _path, _reason} = err} ->
        {:error, err}

      {:error, {:retain_target_failure, _reason} = err} ->
        {:error, err}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec sync_copied_destinations([moved_entry()], transfer_ctx()) :: :ok | {:error, term()}
  defp sync_copied_destinations([], _ctx), do: :ok

  defp sync_copied_destinations([{:renamed, _src, _dst, _id} | rest], ctx),
    do: sync_copied_destinations(rest, ctx)

  defp sync_copied_destinations(
         [{:copied, _src, dst, _src_id, dst_id, expected_digest} | rest],
         ctx
       ) do
    with :ok <- verify_optional_identity(ctx.target_dir, ctx.target_identity),
         :ok <- verify_entry_identity(dst, dst_id, :destination_entry_changed),
         :ok <- sync_transferred_tree(dst),
         :ok <- verify_entry_digest(dst, expected_digest, :destination_entry_changed) do
      sync_copied_destinations(rest, ctx)
    else
      {:error, {:entry_changed, path, reason}} ->
        {:error, {:file_move_failed, path, reason}}

      {:error, _reason} = err ->
        err
    end
  end

  @spec rollback_sync_failure([moved_entry()], transfer_ctx(), term()) :: {:error, term()}
  defp rollback_sync_failure(moved, ctx, failure) do
    case rollback_transfer(moved, ctx) do
      :ok -> {:error, failure}
      :retain_target -> {:error, {:retain_target_failure, failure}}
    end
  end

  @spec sync_transfer_directories(transfer_ctx()) :: :ok | {:error, term()}
  defp sync_transfer_directories(ctx) do
    with :ok <- sync_dir_result(ctx.target_dir) do
      sync_dir_result(ctx.scratch_dir)
    end
  end

  @spec sync_dir_result(String.t()) :: :ok | {:error, move_error()}
  defp sync_dir_result(dir) do
    case sync_directory(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, {:file_move_failed, dir, reason}}
    end
  end

  @spec sync_transferred_tree(String.t()) :: :ok | {:error, term()}
  defp sync_transferred_tree(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> sync_regular_file(path)
      {:ok, %File.Stat{type: :directory}} -> sync_directory_tree(path)
      {:ok, %File.Stat{type: :symlink}} -> :ok
      {:ok, _other} -> :ok
      {:error, _reason} = err -> err
    end
  end

  @spec sync_directory_tree(String.t()) :: :ok | {:error, term()}
  defp sync_directory_tree(dir) do
    with {:ok, entries} <- File.ls(dir),
         :ok <- sync_directory_children(dir, Enum.sort(entries)) do
      sync_directory(dir)
    end
  end

  @spec sync_directory_children(String.t(), [String.t()]) :: :ok | {:error, term()}
  defp sync_directory_children(dir, children) do
    Enum.reduce_while(children, :ok, fn name, :ok ->
      case sync_transferred_tree(Path.join(dir, name)) do
        :ok -> {:cont, :ok}
        {:error, _reason} = err -> {:halt, err}
      end
    end)
  end

  @spec sync_regular_file(String.t()) :: :ok | {:error, term()}
  defp sync_regular_file(path) do
    case :file.open(String.to_charlist(path), [:read, :raw, :binary]) do
      {:ok, io} ->
        sync_result = :file.sync(io)
        _closed = :file.close(io)
        sync_result

      {:error, _reason} = err ->
        err
    end
  end

  @spec sync_directory(String.t()) :: :ok | {:error, term()}
  defp sync_directory(dir) do
    case :file.open(String.to_charlist(dir), [:read, :raw]) do
      {:ok, io} ->
        sync_result = :file.sync(io)
        _closed = :file.close(io)
        sync_result

      {:error, :eisdir} ->
        :ok

      {:error, _reason} = err ->
        err
    end
  end

  @spec verify_scratch_drained(String.t()) :: :ok | {:error, move_error()}
  defp verify_scratch_drained(scratch_dir) do
    case File.ls(scratch_dir) do
      {:ok, []} ->
        :ok

      {:ok, remaining} ->
        {:error, {:file_move_failed, scratch_dir, {:unexpected_entries, Enum.sort(remaining)}}}

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        {:error, {:file_move_failed, scratch_dir, reason}}
    end
  end

  @spec transfer_single_entry(String.t(), [moved_entry()], transfer_ctx()) ::
          {:cont, {:ok, [moved_entry()]}} | {:halt, {:error, move_error()}}
  defp transfer_single_entry(name, moved, ctx) do
    src = Path.join(ctx.scratch_dir, name)
    dst = Path.join(ctx.target_dir, name)

    with :ok <- verify_optional_identity(ctx.scratch_dir, ctx.source_identity),
         :ok <- verify_optional_identity(ctx.target_dir, ctx.target_identity),
         {:ok, src_id} <- capture_entry_identity(src),
         :ok <- ensure_absent(dst, {:collision, dst}),
         {:ok, entry} <- move_or_stage_entry(src, dst, src_id, ctx) do
      {:cont, {:ok, [entry | moved]}}
    else
      {:error, :move_target_changed} ->
        rollback_transfer_halt(moved, ctx, :move_target_changed)

      {:error, {:collision, _} = collision} ->
        rollback_transfer_halt(moved, ctx, collision)

      {:error, {:retain_target_failure, _} = retain} ->
        _ = rollback_transfer(moved, ctx)
        {:halt, {:error, retain}}

      {:error, reason} ->
        rollback_transfer_halt(moved, ctx, {:file_move_failed, src, reason})
    end
  end

  @spec capture_entry_identity(String.t()) :: {:ok, FileIdentity.t()} | {:error, term()}
  defp capture_entry_identity(path) do
    with {:ok, stat} <- File.lstat(path) do
      {:ok, FileIdentity.from_stat(stat)}
    end
  end

  @spec rollback_transfer_halt([moved_entry()], transfer_ctx(), move_error()) ::
          {:halt, {:error, move_error()}}
  defp rollback_transfer_halt(moved, ctx, reason) do
    case rollback_transfer(moved, ctx) do
      :ok -> {:halt, {:error, reason}}
      :retain_target -> {:halt, {:error, {:retain_target_failure, reason}}}
    end
  end

  # shortcut: BEAM lacks dirfd/RENAME_NOREPLACE, check-then-rename and FileIdentity have a small local race window
  @spec move_or_stage_entry(String.t(), String.t(), FileIdentity.t(), transfer_ctx()) ::
          {:ok, moved_entry()} | {:error, term()}
  defp move_or_stage_entry(src, dst, src_id, ctx) do
    case normalize_file_result(ctx.ops.move_fn.(src, dst)) do
      :ok -> {:ok, {:renamed, src, dst, src_id}}
      {:error, :exdev} -> stage_exdev_copy(src, dst, src_id, ctx)
      {:error, reason} -> {:error, reason}
    end
  end

  @spec stage_exdev_copy(String.t(), String.t(), FileIdentity.t(), transfer_ctx()) ::
          {:ok, moved_entry()} | {:error, term()}
  defp stage_exdev_copy(src, dst, src_id, ctx) do
    stage =
      Path.join(
        ctx.target_dir,
        ".minga-move-stage-#{System.unique_integer([:positive, :monotonic])}"
      )

    case ensure_absent(stage, :eexist) do
      :ok -> copy_staged_entry(src, stage, dst, src_id, ctx)
      {:error, _reason} = err -> err
    end
  end

  @spec copy_staged_entry(String.t(), String.t(), String.t(), FileIdentity.t(), transfer_ctx()) ::
          {:ok, moved_entry()} | {:error, term()}
  defp copy_staged_entry(src, stage, dst, src_id, ctx) do
    with :ok <- normalize_file_result(ctx.ops.cp_r_fn.(src, stage)),
         {:ok, staged_id} <- capture_entry_identity(stage),
         :ok <- sync_staged_modes_and_verify(src, stage, staged_id, ctx.ops),
         {:ok, staged_digest} <- entry_digest_for_stage(stage, staged_id),
         :ok <- verify_staged_and_rename(stage, staged_id, dst, ctx) do
      verify_installed_copy(src, dst, src_id, staged_id, staged_digest, ctx)
    else
      {:error, {:stage_cleanup_check, staged_id, reason}} ->
        cleanup_failed_stage(src, stage, staged_id, reason, ctx)

      {:error, reason} ->
        cleanup_failed_stage(src, stage, nil, reason, ctx)
    end
  end

  @spec sync_staged_modes_and_verify(
          String.t(),
          String.t(),
          FileIdentity.t(),
          transfer_ops()
        ) :: :ok | {:error, {:stage_cleanup_check, FileIdentity.t(), term()}}
  defp sync_staged_modes_and_verify(src, stage, staged_id, ops) do
    with :ok <- sync_copied_modes(src, stage, ops),
         {:ok, ^staged_id} <- capture_entry_identity(stage) do
      :ok
    else
      {:ok, _mismatched_id} ->
        {:error, {:stage_cleanup_check, staged_id, :destination_entry_changed}}

      {:error, reason} ->
        {:error, {:stage_cleanup_check, staged_id, reason}}
    end
  end

  @spec entry_digest_for_stage(String.t(), FileIdentity.t()) ::
          {:ok, binary()} | {:error, {:stage_cleanup_check, FileIdentity.t(), term()}}
  defp entry_digest_for_stage(stage, staged_id) do
    case entry_digest(stage) do
      {:ok, digest} -> {:ok, digest}
      {:error, reason} -> {:error, {:stage_cleanup_check, staged_id, reason}}
    end
  end

  @spec copy_preserving_modes(String.t(), String.t(), transfer_ops()) :: :ok | {:error, term()}
  defp copy_preserving_modes(src, dst, ops) do
    with :ok <- normalize_file_result(ops.cp_r_fn.(src, dst)) do
      sync_copied_modes(src, dst, ops)
    end
  end

  @spec sync_copied_modes(String.t(), String.t(), transfer_ops()) :: :ok | {:error, term()}
  defp sync_copied_modes(src, dst, ops) do
    case File.lstat(src) do
      {:ok, %File.Stat{type: :symlink}} ->
        :ok

      {:ok, %File.Stat{type: :regular, mode: mode}} ->
        chmod_matching_type(dst, :regular, Bitwise.band(mode, 0o7777), ops)

      {:ok, %File.Stat{type: :directory, mode: mode}} ->
        sync_copied_dir_modes(src, dst, Bitwise.band(mode, 0o7777), ops)

      {:ok, _other} ->
        :ok

      {:error, _reason} = error ->
        error
    end
  end

  @spec sync_copied_dir_modes(String.t(), String.t(), non_neg_integer(), transfer_ops()) ::
          :ok | {:error, term()}
  defp sync_copied_dir_modes(src, dst, target_mode, ops) do
    with {:ok, %File.Stat{type: :directory, mode: current_mode}} <- File.lstat(dst),
         :ok <- ensure_owner_rwx(dst, current_mode, ops),
         {:ok, children} <- File.ls(src),
         :ok <- sync_copied_children_modes(src, dst, Enum.sort(children), ops) do
      chmod_matching_type(dst, :directory, target_mode, ops)
    else
      {:ok, _other} -> {:error, :enotdir}
      {:error, _reason} = error -> error
    end
  end

  @spec sync_copied_children_modes(String.t(), String.t(), [String.t()], transfer_ops()) ::
          :ok | {:error, term()}
  defp sync_copied_children_modes(src, dst, children, ops) do
    Enum.reduce_while(children, :ok, fn name, :ok ->
      case sync_copied_modes(Path.join(src, name), Path.join(dst, name), ops) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @spec chmod_matching_type(String.t(), atom(), non_neg_integer(), transfer_ops()) ::
          :ok | {:error, term()}
  defp chmod_matching_type(dst, expected_type, target_mode, ops) do
    with {:ok, %File.Stat{type: ^expected_type}} <- File.lstat(dst),
         :ok <- normalize_file_result(ops.chmod_fn.(dst, target_mode)) do
      verify_chmod_result(dst, expected_type, target_mode)
    else
      {:ok, _other} -> {:error, :unexpected_entry_type}
      {:error, _reason} = error -> error
    end
  end

  @spec verify_chmod_result(String.t(), atom(), non_neg_integer()) :: :ok | {:error, term()}
  defp verify_chmod_result(dst, expected_type, target_mode) do
    case File.lstat(dst) do
      {:ok, %File.Stat{type: ^expected_type, mode: actual_mode}} ->
        actual_perm = Bitwise.band(actual_mode, 0o7777)

        if actual_perm == target_mode,
          do: :ok,
          else: {:error, {:mode_not_preserved, dst, target_mode, actual_perm}}

      {:ok, _other} ->
        {:error, :unexpected_entry_type}

      {:error, _reason} = error ->
        error
    end
  end

  @spec ensure_owner_rwx(String.t(), non_neg_integer(), transfer_ops()) :: :ok | {:error, term()}
  defp ensure_owner_rwx(dir, current_mode, ops) do
    perm = Bitwise.band(current_mode, 0o7777)

    if Bitwise.band(perm, 0o700) == 0o700,
      do: :ok,
      else: normalize_file_result(ops.chmod_fn.(dir, Bitwise.bor(perm, 0o700)))
  end

  @spec verify_staged_and_rename(
          String.t(),
          FileIdentity.t(),
          String.t(),
          transfer_ctx()
        ) :: :ok | {:error, {:stage_cleanup_check, FileIdentity.t(), term()}}
  defp verify_staged_and_rename(stage, staged_id, dst, ctx) do
    with :ok <- verify_optional_identity(ctx.scratch_dir, ctx.source_identity),
         :ok <- verify_optional_identity(ctx.target_dir, ctx.target_identity),
         {:ok, ^staged_id} <- capture_entry_identity(stage),
         :ok <- ensure_absent(dst, {:collision, dst}),
         :ok <- normalize_file_result(ctx.ops.install_fn.(stage, dst)) do
      :ok
    else
      {:ok, _mismatched_id} ->
        {:error, {:stage_cleanup_check, staged_id, :destination_entry_changed}}

      {:error, reason} ->
        {:error, {:stage_cleanup_check, staged_id, reason}}
    end
  end

  @spec verify_installed_copy(
          String.t(),
          String.t(),
          FileIdentity.t(),
          FileIdentity.t(),
          binary(),
          transfer_ctx()
        ) :: {:ok, moved_entry()} | {:error, term()}
  defp verify_installed_copy(src, dst, src_id, staged_id, staged_digest, ctx) do
    with :ok <- verify_optional_identity(ctx.target_dir, ctx.target_identity),
         {:ok, ^staged_id} <- capture_entry_identity(dst),
         {:ok, ^staged_digest} <- entry_digest(dst) do
      {:ok, {:copied, src, dst, src_id, staged_id, staged_digest}}
    else
      {:ok, _mismatched_id_or_digest} ->
        {:error,
         {:retain_target_failure, stage_failure_outer_reason(dst, :destination_entry_changed)}}

      {:error, reason} ->
        {:error, {:retain_target_failure, stage_failure_outer_reason(dst, reason)}}
    end
  end

  @spec cleanup_failed_stage(
          String.t(),
          String.t(),
          FileIdentity.t() | nil,
          term(),
          transfer_ctx()
        ) :: {:error, term()}
  defp cleanup_failed_stage(src, stage, staged_id, reason, ctx) do
    case cleanup_staged_copy(stage, staged_id, ctx) do
      :ok ->
        {:error, reason}

      {:error, _cleanup_err} ->
        outer = stage_failure_outer_reason(src, reason)
        {:error, {:retain_target_failure, {:staged_cleanup_failed, stage, outer}}}
    end
  end

  @spec stage_failure_outer_reason(String.t(), term()) :: move_error()
  defp stage_failure_outer_reason(_src, :move_target_changed), do: :move_target_changed
  defp stage_failure_outer_reason(_src, {:collision, _} = collision), do: collision
  defp stage_failure_outer_reason(src, reason), do: {:file_move_failed, src, reason}

  @spec cleanup_staged_copy(String.t(), FileIdentity.t() | nil, transfer_ctx()) ::
          :ok | {:error, term()}
  defp cleanup_staged_copy(stage, staged_id, ctx) do
    case File.lstat(stage) do
      {:error, :enoent} ->
        :ok

      {:ok, stat} ->
        with :ok <- verify_optional_identity(ctx.target_dir, ctx.target_identity),
             :ok <- verify_optional_entry_identity(stat, staged_id) do
          normalize_file_result(ctx.ops.rm_rf_fn.(stage))
        end

      {:error, _reason} = err ->
        err
    end
  end

  @spec verify_optional_entry_identity(File.Stat.t(), FileIdentity.t() | nil) ::
          :ok | {:error, :stage_entry_changed}
  defp verify_optional_entry_identity(_stat, nil), do: :ok

  defp verify_optional_entry_identity(stat, expected_id) do
    if FileIdentity.from_stat(stat) == expected_id,
      do: :ok,
      else: {:error, :stage_entry_changed}
  end

  @spec delete_exdev_sources([moved_entry()], transfer_ctx()) ::
          {:ok, [moved_entry()]} | {:error, move_error()}
  defp delete_exdev_sources(entries, ctx), do: do_delete_exdev_sources(entries, [], ctx)

  @spec do_delete_exdev_sources([moved_entry()], [moved_entry()], transfer_ctx()) ::
          {:ok, [moved_entry()]} | {:error, move_error()}
  defp do_delete_exdev_sources([], done, _ctx), do: {:ok, Enum.reverse(done)}

  defp do_delete_exdev_sources([{:renamed, _src, _dst, _id} = entry | rest], done, ctx),
    do: do_delete_exdev_sources(rest, [entry | done], ctx)

  defp do_delete_exdev_sources(
         [{:copied, src, dst, src_id, dst_id, expected_digest} | rest],
         done,
         ctx
       ) do
    entry = {:copied, src, dst, src_id, dst_id, expected_digest}

    with :ok <- verify_optional_identity(ctx.scratch_dir, ctx.source_identity),
         :ok <- verify_optional_identity(ctx.target_dir, ctx.target_identity),
         :ok <- verify_copied_entry_state(src, src_id, dst, dst_id, expected_digest),
         :ok <- delete_exdev_source_file(src, ctx) do
      do_delete_exdev_sources(rest, [{:renamed, src, dst, dst_id} | done], ctx)
    else
      {:error, :move_target_changed} ->
        rollback_delete_exdev_error(done, [entry | rest], ctx, :move_target_changed)

      {:error, {:entry_changed, path, reason}} ->
        rollback_delete_exdev_error(done, [entry | rest], ctx, {:file_move_failed, path, reason})

      {:error, {:delete_failed, reason}} ->
        delete_failed = {:delete_failed, src, dst, src_id, dst_id, expected_digest}

        rollback_delete_exdev_error(
          done,
          [delete_failed | rest],
          ctx,
          {:file_move_failed, src, reason}
        )
    end
  end

  @spec delete_exdev_source_file(String.t(), transfer_ctx()) ::
          :ok | {:error, {:delete_failed, term()}}
  defp delete_exdev_source_file(src, ctx) do
    case normalize_file_result(ctx.ops.rm_rf_fn.(src)) do
      :ok -> :ok
      {:error, reason} -> {:error, {:delete_failed, reason}}
    end
  end

  @spec rollback_delete_exdev_error(
          [moved_entry()],
          [moved_entry()],
          transfer_ctx(),
          move_error()
        ) :: {:error, move_error()}
  defp rollback_delete_exdev_error(done, pending, ctx, failure) do
    case rollback_transfer(Enum.reverse(done, pending), ctx) do
      :ok -> {:error, failure}
      :retain_target -> {:error, {:retain_target_failure, failure}}
    end
  end

  @spec verify_copied_entry_state(
          String.t(),
          FileIdentity.t(),
          String.t(),
          FileIdentity.t(),
          binary()
        ) :: :ok | {:error, {:entry_changed, String.t(), term()}}
  defp verify_copied_entry_state(src, src_id, dst, dst_id, expected_digest) do
    with :ok <- verify_entry_identity(dst, dst_id, :destination_entry_changed),
         :ok <- verify_entry_digest(dst, expected_digest, :destination_entry_changed),
         :ok <- verify_entry_identity(src, src_id, :source_changed) do
      verify_entry_digest(src, expected_digest, :source_changed)
    end
  end

  @spec verify_entry_digest(String.t(), binary(), atom()) ::
          :ok | {:error, {:entry_changed, String.t(), term()}}
  defp verify_entry_digest(path, expected_digest, mismatch_reason) do
    case entry_digest(path) do
      {:ok, ^expected_digest} -> :ok
      {:ok, _mismatched_digest} -> {:error, {:entry_changed, path, mismatch_reason}}
      {:error, reason} -> {:error, {:entry_changed, path, reason}}
    end
  end

  @spec entry_digest(String.t()) :: {:ok, binary()} | {:error, term()}
  defp entry_digest(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size, mode: mode}} ->
        perm = Bitwise.band(mode, 0o7777)

        with {:ok, content_hash} <- hash_regular_file(path) do
          {:ok, hash_tagged("reg:#{size}:#{perm}:", content_hash)}
        end

      {:ok, %File.Stat{type: :symlink}} ->
        with {:ok, target} <- File.read_link(path) do
          {:ok, hash_tagged("lnk:", target)}
        end

      {:ok, %File.Stat{type: :directory, mode: mode}} ->
        hash_directory_tree(path, Bitwise.band(mode, 0o7777))

      {:ok, %File.Stat{type: type}} ->
        {:ok, hash_tagged("other:", Atom.to_string(type))}

      {:error, _reason} = error ->
        error
    end
  end

  @spec hash_regular_file(String.t()) :: {:ok, binary()} | {:error, term()}
  defp hash_regular_file(path) do
    case :file.open(String.to_charlist(path), [:read, :raw, :binary]) do
      {:ok, io} ->
        result = stream_file_sha256(io, :crypto.hash_init(:sha256))
        _closed = :file.close(io)
        result

      {:error, _reason} = error ->
        error
    end
  end

  @spec stream_file_sha256(:file.io_device(), :crypto.hash_state()) ::
          {:ok, binary()} | {:error, term()}
  defp stream_file_sha256(io, state) do
    case :file.read(io, 65_536) do
      {:ok, chunk} -> stream_file_sha256(io, :crypto.hash_update(state, chunk))
      :eof -> {:ok, :crypto.hash_final(state)}
      {:error, _reason} = error -> error
    end
  end

  @spec hash_directory_tree(String.t(), non_neg_integer()) :: {:ok, binary()} | {:error, term()}
  defp hash_directory_tree(dir, perm) do
    with {:ok, entries} <- File.ls(dir) do
      entries
      |> Enum.sort()
      |> Enum.reduce_while({:ok, :crypto.hash_init(:sha256)}, fn name, {:ok, acc} ->
        hash_directory_child(dir, name, acc)
      end)
      |> case do
        {:ok, state} -> {:ok, hash_tagged("dir:#{perm}:", :crypto.hash_final(state))}
        {:error, _reason} = error -> error
      end
    end
  end

  @spec hash_directory_child(String.t(), String.t(), :crypto.hash_state()) ::
          {:cont, {:ok, :crypto.hash_state()}} | {:halt, {:error, term()}}
  defp hash_directory_child(dir, name, acc) do
    case entry_digest(Path.join(dir, name)) do
      {:ok, child_digest} ->
        next =
          acc
          |> :crypto.hash_update(<<byte_size(name)::32, name::binary>>)
          |> :crypto.hash_update(child_digest)

        {:cont, {:ok, next}}

      {:error, _reason} = error ->
        {:halt, error}
    end
  end

  @spec hash_tagged(String.t(), binary()) :: binary()
  defp hash_tagged(tag, payload) do
    :crypto.hash_init(:sha256)
    |> :crypto.hash_update(tag)
    |> :crypto.hash_update(payload)
    |> :crypto.hash_final()
  end

  @spec verify_entry_identity(String.t(), FileIdentity.t(), atom()) ::
          :ok | {:error, {:entry_changed, String.t(), term()}}
  defp verify_entry_identity(path, expected_id, mismatch_reason) do
    case capture_entry_identity(path) do
      {:ok, ^expected_id} -> :ok
      {:ok, _mismatched_id} -> {:error, {:entry_changed, path, mismatch_reason}}
      {:error, reason} -> {:error, {:entry_changed, path, reason}}
    end
  end

  @spec rollback_transfer([moved_entry()], transfer_ctx()) :: :ok | :retain_target
  defp rollback_transfer([], _ctx), do: :ok

  defp rollback_transfer(moved, ctx) do
    status =
      Enum.reduce(moved, :ok, fn entry, acc ->
        case {rollback_single_entry(entry, ctx), acc} do
          {:retain_target, _} -> :retain_target
          {_, :retain_target} -> :retain_target
          {:ok, :ok} -> :ok
        end
      end)

    case status do
      :ok ->
        with :ok <- sync_directory(ctx.scratch_dir),
             :ok <- sync_directory(ctx.target_dir) do
          :ok
        else
          {:error, _reason} -> :retain_target
        end

      :retain_target ->
        :retain_target
    end
  end

  @spec rollback_single_entry(moved_entry(), transfer_ctx()) :: :ok | :retain_target
  defp rollback_single_entry({:renamed, src, dst, expected_id}, ctx) do
    with :ok <- verify_optional_identity(ctx.scratch_dir, ctx.source_identity),
         :ok <- verify_optional_identity(ctx.target_dir, ctx.target_identity) do
      restore_existing_dst(src, dst, expected_id, ctx.ops)
    else
      _other -> :retain_target
    end
  end

  defp rollback_single_entry({:copied, src, dst, src_id, dst_id, expected_digest}, ctx) do
    with :ok <- verify_optional_identity(ctx.scratch_dir, ctx.source_identity),
         :ok <- verify_optional_identity(ctx.target_dir, ctx.target_identity),
         {:ok, ^src_id} <- capture_entry_identity(src),
         {:ok, ^expected_digest} <- entry_digest(src),
         :ok <- remove_verified_copied_dst_if_present(dst, dst_id, expected_digest, ctx.ops) do
      :ok
    else
      _other -> :retain_target
    end
  end

  defp rollback_single_entry({:delete_failed, src, dst, src_id, dst_id, expected_digest}, ctx) do
    with :ok <- verify_optional_identity(ctx.scratch_dir, ctx.source_identity),
         :ok <- verify_optional_identity(ctx.target_dir, ctx.target_identity) do
      restore_or_prune_delete_failed(src, dst, src_id, dst_id, expected_digest, ctx.ops)
    else
      _other -> :retain_target
    end
  end

  @spec remove_verified_copied_dst_if_present(
          String.t(),
          FileIdentity.t(),
          binary(),
          transfer_ops()
        ) :: :ok | {:error, term()}
  defp remove_verified_copied_dst_if_present(dst, expected_dst_id, expected_digest, ops) do
    case File.lstat(dst) do
      {:ok, dst_stat} ->
        if FileIdentity.from_stat(dst_stat) == expected_dst_id and
             entry_digest(dst) == {:ok, expected_digest},
           do: normalize_file_result(ops.rm_rf_fn.(dst)),
           else: {:error, :destination_entry_changed}

      {:error, :enoent} ->
        :ok

      {:error, _reason} = err ->
        err
    end
  end

  @spec restore_existing_dst(String.t(), String.t(), FileIdentity.t(), transfer_ops()) ::
          :ok | :retain_target
  defp restore_existing_dst(src, dst, expected_id, ops) do
    case {File.lstat(src), File.lstat(dst)} do
      {{:error, :enoent}, {:ok, dst_stat}} ->
        restore_verified_dst(dst, src, dst_stat, expected_id, ops)

      {{:ok, src_stat}, {:error, :enoent}} ->
        if FileIdentity.from_stat(src_stat) == expected_id, do: :ok, else: :retain_target

      _concurrent_or_missing ->
        :retain_target
    end
  end

  @spec restore_verified_dst(
          String.t(),
          String.t(),
          File.Stat.t(),
          FileIdentity.t(),
          transfer_ops()
        ) :: :ok | :retain_target
  defp restore_verified_dst(dst, src, dst_stat, expected_id, ops) do
    if FileIdentity.from_stat(dst_stat) == expected_id and
         restore_renamed_entry(dst, src, ops) == :ok,
       do: :ok,
       else: :retain_target
  end

  @spec restore_or_prune_delete_failed(
          String.t(),
          String.t(),
          FileIdentity.t(),
          FileIdentity.t(),
          binary(),
          transfer_ops()
        ) :: :ok | :retain_target
  defp restore_or_prune_delete_failed(src, dst, src_id, dst_id, expected_digest, ops) do
    case File.lstat(src) do
      {:error, :enoent} ->
        restore_delete_failed_missing_src(dst, src, dst_id, expected_digest, ops)

      {:ok, %File.Stat{type: :directory} = stat} ->
        if FileIdentity.from_stat(stat) == src_id,
          do: restore_partial_directory_from_copy(dst, src, dst_id, expected_digest, ops),
          else: :retain_target

      {:ok, %File.Stat{} = stat} ->
        prune_verified_non_dir(src, dst, stat, src_id, dst_id, expected_digest, ops)

      {:error, _reason} ->
        :retain_target
    end
  end

  @spec restore_delete_failed_missing_src(
          String.t(),
          String.t(),
          FileIdentity.t(),
          binary(),
          transfer_ops()
        ) :: :ok | :retain_target
  defp restore_delete_failed_missing_src(dst, src, dst_id, expected_digest, ops) do
    with {:ok, ^dst_id} <- capture_entry_identity(dst),
         {:ok, ^expected_digest} <- entry_digest(dst),
         :ok <- restore_renamed_entry(dst, src, ops) do
      :ok
    else
      _missing_or_error -> :retain_target
    end
  end

  @spec prune_verified_non_dir(
          String.t(),
          String.t(),
          File.Stat.t(),
          FileIdentity.t(),
          FileIdentity.t(),
          binary(),
          transfer_ops()
        ) :: :ok | :retain_target
  defp prune_verified_non_dir(src, dst, stat, src_id, dst_id, expected_digest, ops) do
    if FileIdentity.from_stat(stat) == src_id and
         entry_digest(src) == {:ok, expected_digest} and
         remove_verified_copied_dst_if_present(dst, dst_id, expected_digest, ops) == :ok,
       do: :ok,
       else: :retain_target
  end

  @spec restore_partial_directory_from_copy(
          String.t(),
          String.t(),
          FileIdentity.t() | nil,
          binary(),
          transfer_ops()
        ) :: :ok | :retain_target
  defp restore_partial_directory_from_copy(_dst, _src, nil, _expected_digest, _ops),
    do: :retain_target

  defp restore_partial_directory_from_copy(dst, src, dst_id, expected_digest, ops) do
    with {:ok, ^dst_id} <- capture_entry_identity(dst),
         {:ok, ^expected_digest} <- entry_digest(dst),
         :ok <- merge_missing_dir_tree(dst, src, ops),
         :ok <- sync_transferred_tree(src),
         :ok <- sync_directory(Path.dirname(src)),
         {:ok, ^expected_digest} <- entry_digest(src),
         {:ok, ^dst_id} <- capture_entry_identity(dst),
         {:ok, ^expected_digest} <- entry_digest(dst),
         :ok <- normalize_file_result(ops.rm_rf_fn.(dst)) do
      :ok
    else
      _mismatch_or_error -> :retain_target
    end
  end

  @spec merge_missing_dir_tree(String.t(), String.t(), transfer_ops()) :: :ok | {:error, term()}
  defp merge_missing_dir_tree(dst_dir, src_dir, ops) do
    with {:ok, %File.Stat{type: :directory, mode: dst_mode}} <- File.lstat(dst_dir),
         {:ok, %File.Stat{type: :directory, mode: src_mode}} <- File.lstat(src_dir),
         :ok <- ensure_owner_rwx(src_dir, src_mode, ops) do
      original_src_mode = Bitwise.band(src_mode, 0o7777)
      target_src_mode = Bitwise.band(dst_mode, 0o7777)
      merge_and_restore_dir_mode(dst_dir, src_dir, original_src_mode, target_src_mode, ops)
    else
      {:ok, _other} -> {:error, :enotdir}
      {:error, _reason} = error -> error
    end
  end

  @spec merge_and_restore_dir_mode(
          String.t(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          transfer_ops()
        ) :: :ok | {:error, term()}
  defp merge_and_restore_dir_mode(dst_dir, src_dir, original_src_mode, target_src_mode, ops) do
    with :ok <- merge_missing_tree(dst_dir, src_dir, ops),
         :ok <- chmod_matching_type(src_dir, :directory, target_src_mode, ops) do
      :ok
    else
      {:error, _reason} = error ->
        _ = restore_broadened_dir_mode(src_dir, original_src_mode, ops)
        error
    end
  end

  @spec restore_broadened_dir_mode(String.t(), non_neg_integer(), transfer_ops()) ::
          :ok | {:error, term()}
  defp restore_broadened_dir_mode(src_dir, original_src_mode, ops) do
    if Bitwise.band(original_src_mode, 0o700) != 0o700 do
      normalize_file_result(ops.chmod_fn.(src_dir, original_src_mode))
    else
      :ok
    end
  end

  @spec merge_missing_tree(String.t(), String.t(), transfer_ops()) :: :ok | {:error, term()}
  defp merge_missing_tree(dst_dir, src_dir, ops) do
    with {:ok, entries} <- File.ls(dst_dir) do
      Enum.reduce_while(Enum.sort(entries), :ok, fn name, :ok ->
        merge_missing_entry(Path.join(dst_dir, name), Path.join(src_dir, name), ops)
      end)
    end
  end

  @spec merge_missing_entry(String.t(), String.t(), transfer_ops()) ::
          {:cont, :ok} | {:halt, {:error, term()}}
  defp merge_missing_entry(dst_child, src_child, ops) do
    case File.lstat(src_child) do
      {:error, :enoent} ->
        case copy_preserving_modes(dst_child, src_child, ops) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end

      {:ok, %File.Stat{type: :directory}} ->
        merge_missing_subdir(dst_child, src_child, ops)

      {:ok, _stat} ->
        {:cont, :ok}

      {:error, reason} ->
        {:halt, {:error, reason}}
    end
  end

  @spec merge_missing_subdir(String.t(), String.t(), transfer_ops()) ::
          {:cont, :ok} | {:halt, {:error, term()}}
  defp merge_missing_subdir(dst_child, src_child, ops) do
    with {:ok, %File.Stat{type: :directory}} <- File.lstat(dst_child),
         :ok <- merge_missing_dir_tree(dst_child, src_child, ops) do
      {:cont, :ok}
    else
      {:error, reason} -> {:halt, {:error, reason}}
      _other -> {:cont, :ok}
    end
  end

  @spec restore_renamed_entry(String.t(), String.t(), transfer_ops()) ::
          :ok | {:error, term()}
  defp restore_renamed_entry(dst, src, ops) do
    case normalize_file_result(ops.restore_fn.(dst, src)) do
      :ok ->
        :ok

      {:error, :exdev} ->
        with {:ok, dst_id} <- capture_entry_identity(dst),
             {:ok, pre_copy_digest} <- entry_digest(dst),
             :ok <- copy_preserving_modes(dst, src, ops),
             :ok <- sync_transferred_tree(src),
             :ok <- sync_directory(Path.dirname(src)),
             {:ok, ^pre_copy_digest} <- entry_digest(src),
             {:ok, ^dst_id} <- capture_entry_identity(dst),
             {:ok, ^pre_copy_digest} <- entry_digest(dst) do
          normalize_file_result(ops.rm_rf_fn.(dst))
        else
          {:ok, _mismatched} -> {:error, :destination_entry_changed}
          {:error, _reason} = err -> err
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec verify_optional_identity(String.t(), FileIdentity.t() | nil) ::
          :ok | {:error, :move_target_changed}
  defp verify_optional_identity(_path, nil), do: :ok
  defp verify_optional_identity(path, identity), do: verify_directory_identity(path, identity)

  @spec ensure_absent(String.t(), term()) :: :ok | {:error, term()}
  defp ensure_absent(path, collision_error) do
    case File.lstat(path) do
      {:error, :enoent} -> :ok
      {:ok, _stat} -> {:error, collision_error}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec normalize_file_result(:ok | {:ok, term()} | {:error, term()} | {:error, term(), term()}) ::
          :ok | {:error, term()}
  defp normalize_file_result(:ok), do: :ok
  defp normalize_file_result({:ok, _}), do: :ok
  defp normalize_file_result({:error, reason}), do: {:error, reason}
  defp normalize_file_result({:error, reason, file}), do: {:error, {reason, file}}

  @spec idle_generation(EditorState.t(), String.t()) :: non_neg_integer()
  defp idle_generation(state, session_id) do
    state
    |> feature_map(@idle_gen_key)
    |> Map.get(session_id, 0)
  end

  @spec bump_idle_generation(EditorState.t(), String.t()) :: EditorState.t()
  defp bump_idle_generation(state, session_id) do
    updated =
      state
      |> feature_map(@idle_gen_key)
      |> Map.update(session_id, 1, &(&1 + 1))

    put_feature_map(state, @idle_gen_key, updated)
  end

  @spec apply_committed_move(
          EditorState.t(),
          move_attempt(),
          String.t(),
          String.t(),
          execute_result() | {:transfer_failed, move_error()}
        ) :: EditorState.t()
  defp apply_committed_move(state, attempt, session_id, canonical, outcome) do
    latest_seq = committed_sequence(state, session_id, attempt.session)
    superseded_commit? = Map.get(attempt, :superseded_commit?, false)
    current_request? = not newer_request_active?(state, session_id, attempt)

    case effective_commit_seq(Map.get(attempt, :commit_receipt), latest_seq, superseded_commit?) do
      {:latest, seq} ->
        apply_latest_committed_move(
          state,
          attempt,
          session_id,
          canonical,
          seq,
          outcome,
          current_request?
        )

      {:superseded, seq_or_nil} ->
        state
        |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
        |> finish_matching_request(session_id, attempt.ref, current_request?)
        |> maybe_put_committed_sequence(session_id, attempt.session, seq_or_nil)
        |> publish_superseded_outcome(canonical, outcome)
        |> maybe_drain_after_superseded(session_id, attempt.session, current_request?)
    end
  end

  @spec newer_request_active?(EditorState.t(), String.t(), move_attempt()) :: boolean()
  defp newer_request_active?(state, session_id, attempt) do
    Map.has_key?(pending_tool_moves(state), session_id) or
      case Map.get(state.agent_connection.project_move_requests, session_id) do
        {other_ref, _epoch} when other_ref != attempt.ref ->
          other_ref != Map.get(attempt, :prior_in_flight_ref)

        _same_or_nil ->
          false
      end
  end

  @spec effective_commit_seq(term(), non_neg_integer(), boolean()) ::
          {:latest, non_neg_integer()} | {:superseded, non_neg_integer() | nil}
  defp effective_commit_seq({:committed, seq}, latest_seq, true)
       when is_integer(seq) and seq >= latest_seq,
       do: {:superseded, seq}

  defp effective_commit_seq({:committed, seq}, latest_seq, false)
       when is_integer(seq) and seq >= latest_seq,
       do: {:latest, seq}

  defp effective_commit_seq({:unchanged, seq}, latest_seq, false)
       when is_integer(seq) and seq >= latest_seq,
       do: {:latest, seq}

  defp effective_commit_seq(_other, _latest_seq, _superseded?), do: {:superseded, nil}

  @spec maybe_put_committed_sequence(
          EditorState.t(),
          String.t(),
          pid(),
          non_neg_integer() | nil
        ) :: EditorState.t()
  defp maybe_put_committed_sequence(state, _session_id, _session, nil), do: state

  defp maybe_put_committed_sequence(state, session_id, session, seq),
    do: put_committed_sequence(state, session_id, session, seq)

  @spec apply_latest_committed_move(
          EditorState.t(),
          move_attempt(),
          String.t(),
          String.t(),
          non_neg_integer(),
          execute_result() | {:transfer_failed, move_error()},
          boolean()
        ) :: EditorState.t()
  defp apply_latest_committed_move(
         state,
         attempt,
         session_id,
         canonical,
         seq,
         {:ok, canonical, created?, move_files?},
         true
       ) do
    {displaced_resync, state} = EditorState.pop_pending_folder_resync(state, session_id)

    state
    |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
    |> put_committed_sequence(session_id, attempt.session, seq)
    |> EditorState.confirm_session_folder(session_id)
    |> maybe_mark_scratch_transferred(session_id, move_files?)
    |> EditorState.record_confirmed_folder_seq_for_ref(session_id, attempt.ref)
    |> EditorState.finish_project_move(session_id, attempt.ref)
    |> retire_unresolved_failure(session_id, attempt.ref)
    |> maybe_clear_stale_early_exit_scratch_check(
      session_id,
      attempt.ref,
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
  end

  defp apply_latest_committed_move(
         state,
         attempt,
         session_id,
         canonical,
         seq,
         {:ok, canonical, _created?, move_files?},
         false
       ) do
    {displaced_resync, state} = EditorState.pop_pending_folder_resync(state, session_id)

    state
    |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
    |> put_committed_sequence(session_id, attempt.session, seq)
    |> EditorState.confirm_session_folder(session_id)
    |> maybe_mark_scratch_transferred(session_id, move_files?)
    |> EditorState.record_confirmed_folder_seq_for_ref(session_id, attempt.ref)
    |> EditorState.prune_attempt_seq_if_unused(attempt.ref)
    |> retire_unresolved_failure(session_id, attempt.ref)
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
    |> run_pending_for_session(session_id, attempt.session)
    |> MingaEditor.schedule_render(16)
  end

  defp apply_latest_committed_move(
         state,
         attempt,
         session_id,
         canonical,
         seq,
         {:transfer_failed, reason},
         current_request?
       ) do
    {displaced_resync, state} = EditorState.pop_pending_folder_resync(state, session_id)

    state =
      state
      |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
      |> put_committed_sequence(session_id, attempt.session, seq)
      |> EditorState.confirm_session_folder(session_id)
      |> EditorState.record_confirmed_folder_seq_for_ref(session_id, attempt.ref)
      |> finish_matching_request(session_id, attempt.ref, current_request?)
      |> retire_unresolved_failure(session_id, attempt.ref)
      |> clear_matching_early_exit_check(session_id, attempt.ref)
      |> EditorState.note_conversation_folder_event(session_id)
      |> reconcile_committed_folder(session_id, WorkingFolder.at(canonical),
        activate_if_active?: current_request?
      )
      |> settle_deferred_checks_on_folder(session_id, {:project, canonical})
      |> publish_committed_outcome(canonical, {:transfer_failed, reason})
      |> resolve_displaced_resync(session_id, displaced_resync)

    state =
      if current_request?,
        do: state,
        else: run_pending_for_session(state, session_id, attempt.session)

    MingaEditor.schedule_render(state, 16)
  end

  @spec finish_matching_request(EditorState.t(), String.t(), reference(), boolean()) ::
          EditorState.t()
  defp finish_matching_request(state, session_id, ref, true),
    do: EditorState.finish_project_move(state, session_id, ref)

  defp finish_matching_request(state, _session_id, ref, false),
    do: EditorState.prune_attempt_seq_if_unused(state, ref)

  @spec maybe_drain_after_superseded(EditorState.t(), String.t(), pid(), boolean()) ::
          EditorState.t()
  defp maybe_drain_after_superseded(state, _session_id, _session, true), do: state

  defp maybe_drain_after_superseded(state, session_id, session, false) do
    state
    |> run_pending_for_session(session_id, session)
    |> MingaEditor.schedule_render(16)
  end

  @spec publish_committed_outcome(
          EditorState.t(),
          String.t(),
          {:transfer_failed, move_error()}
        ) :: EditorState.t()
  defp publish_committed_outcome(state, canonical, {:transfer_failed, reason}) do
    display = Project.collapse_home(canonical)
    message = "Moved chat to #{display}, but scratch transfer failed: #{format_error(reason)}"

    state
    |> NoticeWorkflow.publish(message)
    |> NoticeWorkflow.publish_failure(message)
  end

  @spec publish_superseded_outcome(
          EditorState.t(),
          String.t(),
          execute_result() | {:transfer_failed, move_error()}
        ) :: EditorState.t()
  defp publish_superseded_outcome(state, _canonical, {:ok, _canon, _created?, _mf?}), do: state

  defp publish_superseded_outcome(state, canonical, {:transfer_failed, reason}) do
    display = Project.collapse_home(canonical)

    state
    |> NoticeWorkflow.publish_failure(
      "Could not finish scratch transfer to #{display}: #{format_error(reason)}"
    )
    |> MingaEditor.schedule_render(16)
  end

  @spec new_move_attempt(EditorState.t(), String.t(), pid()) :: move_attempt()
  defp new_move_attempt(state, session_id, session) do
    %{
      ref: make_ref(),
      session: session,
      idle_gen: idle_generation(state, session_id)
    }
  end

  @spec committed_sequence(EditorState.t(), String.t(), pid()) :: non_neg_integer()
  defp committed_sequence(state, session_id, session) do
    state
    |> feature_map(@committed_seq_key)
    |> Map.get({session_id, session}, 0)
  end

  @spec put_committed_sequence(EditorState.t(), String.t(), pid(), non_neg_integer()) ::
          EditorState.t()
  defp put_committed_sequence(state, session_id, session, seq) do
    pruned =
      state
      |> feature_map(@committed_seq_key)
      |> Enum.reject(fn
        {{^session_id, other_pid}, _seq} -> other_pid != session
        _other -> false
      end)
      |> Map.new()

    updated = Map.update(pruned, {session_id, session}, seq, &max(&1, seq))
    put_feature_map(state, @committed_seq_key, updated)
  end

  @spec clear_session_attempt_state(EditorState.t(), String.t()) :: EditorState.t()
  defp clear_session_attempt_state(state, session_id) do
    state
    |> delete_session_keys(@active_attempt_key, session_id)
    |> delete_session_keys(@committed_seq_key, session_id)
    |> delete_session_idle_gen(session_id)
    |> clear_in_flight_origin(session_id)
  end

  @spec clear_pid_attempt_state(EditorState.t(), String.t(), pid()) :: EditorState.t()
  defp clear_pid_attempt_state(state, session_id, pid) do
    updated =
      state
      |> feature_map(@active_attempt_key)
      |> Map.delete({session_id, pid})

    state
    |> put_feature_map(@active_attempt_key, updated)
    |> clear_in_flight_origin(session_id)
  end

  @spec in_flight_origin(EditorState.t(), String.t()) :: origin() | nil
  defp in_flight_origin(state, session_id) do
    state |> feature_map(@in_flight_origin_key) |> Map.get(session_id)
  end

  @spec put_in_flight_origin(EditorState.t(), String.t(), origin()) :: EditorState.t()
  defp put_in_flight_origin(state, session_id, origin) do
    updated = state |> feature_map(@in_flight_origin_key) |> Map.put(session_id, origin)
    put_feature_map(state, @in_flight_origin_key, updated)
  end

  @spec clear_in_flight_origin(EditorState.t(), String.t()) :: EditorState.t()
  defp clear_in_flight_origin(state, session_id) do
    updated = state |> feature_map(@in_flight_origin_key) |> Map.delete(session_id)
    put_feature_map(state, @in_flight_origin_key, updated)
  end

  @spec delete_session_keys(EditorState.t(), atom(), String.t()) :: EditorState.t()
  defp delete_session_keys(state, key, session_id) do
    updated =
      state
      |> feature_map(key)
      |> Enum.reject(fn
        {{^session_id, _pid}, _val} -> true
        _other -> false
      end)
      |> Map.new()

    put_feature_map(state, key, updated)
  end

  @spec delete_session_idle_gen(EditorState.t(), String.t()) :: EditorState.t()
  defp delete_session_idle_gen(state, session_id) do
    updated = state |> feature_map(@idle_gen_key) |> Map.delete(session_id)
    put_feature_map(state, @idle_gen_key, updated)
  end

  @spec put_active_attempt(EditorState.t(), String.t(), pid(), reference()) :: EditorState.t()
  defp put_active_attempt(state, session_id, session, ref) do
    updated =
      state
      |> feature_map(@active_attempt_key)
      |> Map.update({session_id, session}, MapSet.new([ref]), &MapSet.put(&1, ref))

    put_feature_map(state, @active_attempt_key, updated)
  end

  @spec matching_active_attempt?(EditorState.t(), String.t(), pid(), reference()) :: boolean()
  defp matching_active_attempt?(state, session_id, session, ref) do
    case state |> feature_map(@active_attempt_key) |> Map.get({session_id, session}) do
      %MapSet{} = refs -> MapSet.member?(refs, ref)
      _other -> false
    end
  end

  @spec pop_matching_attempt(EditorState.t(), String.t(), pid(), reference() | nil) ::
          EditorState.t()
  defp pop_matching_attempt(state, session_id, session, ref) when is_reference(ref) do
    attempts = feature_map(state, @active_attempt_key)
    key = {session_id, session}

    case Map.get(attempts, key) do
      %MapSet{} = refs ->
        remaining = MapSet.delete(refs, ref)

        updated =
          if MapSet.size(remaining) == 0,
            do: Map.delete(attempts, key),
            else: Map.put(attempts, key, remaining)

        put_feature_map(state, @active_attempt_key, updated)

      _other ->
        state
    end
  end

  defp pop_matching_attempt(state, _session_id, _session, _ref), do: state

  @spec feature_map(EditorState.t(), atom()) :: map()
  defp feature_map(state, key) do
    case EditorSessionState.get_feature_state(state.workspace, :builtin, key) do
      map when is_map(map) -> map
      _ -> %{}
    end
  end

  @spec put_feature_map(EditorState.t(), atom(), map()) :: EditorState.t()
  defp put_feature_map(state, key, map) do
    workspace =
      if map == %{} do
        EditorSessionState.drop_feature_state(state.workspace, :builtin, key)
      else
        EditorSessionState.put_feature_state(state.workspace, :builtin, key, map)
      end

    %{state | workspace: workspace}
  end
end
