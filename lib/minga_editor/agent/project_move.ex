defmodule MingaEditor.Agent.ProjectMove do
  @moduledoc """
  Moves an idle, writable agent conversation into a new or existing project folder in place, and creates new projects via `:project_new`.

  Shared by the `SPC m p` (`:agent_move_to_project`) prompt, the `:project_new` command, and the approval-gated `move_to_project` builtin tool so target validation (`MingaAgent.WorkingFolder.validate_move_target/1`), `mkdir_p` + `git init`, scratch collision checking, unreviewed-diff guarding, and editor project activation live in one place.

  All filesystem I/O, `git init`, and `Session.change_working_folder/2` calls run inside supervised tasks under `Minga.Eval.TaskSupervisor` and deliver `{:project_move_event, event}` messages back to `MingaEditor`, keeping the Editor mailbox non-blocking.
  """

  alias Minga.Buffer.TaskReject
  alias Minga.Core.FileIdentity
  alias Minga.Project
  alias Minga.Project.MoveCoordinator
  alias Minga.Project.Root
  alias Minga.Project.WorkspaceSnapshot
  alias Minga.Session.ReviewIndex
  alias Minga.Session.Swap.Recovery
  alias MingaAgent.Session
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
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload
  alias MingaEditor.UI.Prompt.MoveToProject, as: MovePrompt
  alias MingaEditor.UI.Prompt.MoveToProjectConfirm

  @busy_message "Stop the current turn before moving this chat."
  @pending_key :pending_project_moves
  @idle_gen_key :project_move_idle_gen
  @active_attempt_key :project_move_active_attempt
  @committed_seq_key :project_move_committed_seq
  @before_commit_timeout_ms 10_000

  @typedoc "Where a move request originated."
  @type origin :: :prompt | :tool

  @typedoc "Outcome of preparing or moving a scratch folder's contents."
  @type move_error ::
          WorkingFolder.move_target_error()
          | :session_busy
          | :read_only
          | :no_session
          | :stale_move
          | :move_timed_out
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
          | term()

  @typedoc "A validated target waiting for scratch-file confirmation."
  @type pending_target :: %{
          required(:session) => pid(),
          required(:session_id) => String.t(),
          required(:source) => WorkingFolder.t(),
          required(:target) => WorkingFolder.move_target(),
          required(:scratch_entries) => [String.t()],
          required(:origin) => origin(),
          optional(:source_canon_prefixes) => [String.t()]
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

  @typep task_attempt :: create_attempt() | {:move, String.t(), pid(), reference()} | nil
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
          optional(:commit_receipt) => Session.move_commit_receipt(),
          optional(:committed_canonical) => String.t(),
          optional(:superseded_commit?) => boolean(),
          optional(:pending_settlement) => map(),
          optional(:source_canon_prefixes) => [String.t()],
          optional(:session_call_opts) => keyword()
        }

  @typedoc "Message payload delivered from supervised tasks back to `MingaEditor`."
  @type event ::
          {:open_checked, String.t(), pid(),
           {:ok, WorkingFolder.t()}
           | {:ok, WorkingFolder.t(), [String.t()]}
           | {:error, move_error()}}
          | {:prepared, move_attempt(), String.t(), String.t(), origin(), prepare_result()}
          | {:moved, move_attempt(), String.t(), String.t(), origin(), execute_result()}
          | {:settled, move_attempt(), String.t(),
             {:committed, execute_result()} | :not_committed}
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

      {session_id, session} ->
        if conversation_busy?(state, session_id) do
          NoticeWorkflow.publish(state, @busy_message)
        else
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
        if conversation_busy?(state, session_id) do
          NoticeWorkflow.publish(state, @busy_message)
        else
          start_prepare(state, session_id, session, input, :prompt, opts)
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
    cond do
      not prepared_origin_current?(state, pending.session_id, pending.session, pending.origin) ->
        state

      conversation_busy?(state, pending.session_id) ->
        handle_busy_move(
          state,
          pending.session_id,
          pending.session,
          elem(pending.target, 1),
          pending.origin,
          nil
        )

      unreviewed_edits?(
        state,
        pending.session_id,
        Map.get(pending, :source_canon_prefixes, pending.source)
      ) ->
        NoticeWorkflow.publish(state, unreviewed_message(project_label(pending.source)))

      true ->
        start_execute(
          state,
          pending.session_id,
          pending.session,
          pending.source,
          pending.target,
          move_files?,
          pending.origin,
          Keyword.get(opts, :session_call_opts, [])
        )
    end
  end

  @doc "Handles a move request broadcast by the approved `move_to_project` builtin tool, queueing per session when busy."
  @spec handle_tool_request(EditorState.t(), String.t(), String.t(), boolean()) :: EditorState.t()
  def handle_tool_request(state, session_id, canonical_path, _create?)
      when is_binary(session_id) and is_binary(canonical_path) do
    case resolve_local_session(state, session_id) do
      session when is_pid(session) ->
        if conversation_busy?(state, session_id) do
          put_pending_tool_move(state, session_id, canonical_path)
        else
          start_prepare(state, session_id, session, canonical_path, :tool)
        end

      nil ->
        put_pending_tool_move(state, session_id, canonical_path)
    end
  end

  @doc "Executes a pending tool-requested move for the exact `session_pid` that transitioned to `:idle`, `:stopped`, or `:error`."
  @spec run_pending_if_idle(EditorState.t(), pid() | nil, atom()) :: EditorState.t()
  def run_pending_if_idle(state, session_pid, status)
      when is_pid(session_pid) and status in [:idle, :stopped, :error] do
    case Conversations.id_for_session(state, session_pid) do
      session_id when is_binary(session_id) ->
        state
        |> bump_idle_generation(session_id)
        |> run_pending_for_session(session_id, session_pid)

      _unknown ->
        state
    end
  end

  def run_pending_if_idle(state, _session_pid, _status), do: state

  @doc "Returns the map of currently queued tool-requested moves keyed by `session_id`."
  @spec pending_tool_moves(EditorState.t()) :: %{optional(String.t()) => String.t()}
  def pending_tool_moves(state) do
    case MingaEditor.Session.State.get_feature_state(state.workspace, :builtin, @pending_key) do
      map when is_map(map) -> map
      _ -> %{}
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
    if matching_active_attempt?(state, session_id, attempt.session, attempt.ref) and
         prepared_origin_current?(state, session_id, attempt.session, origin) do
      handle_current_prepared(state, attempt, session_id, input, origin, result)
    else
      pop_matching_attempt(state, session_id, attempt.session, attempt.ref)
    end
  end

  def receive_event(state, {:moved, attempt, session_id, target_path, origin, result}) do
    local_session = resolve_local_session(state, session_id)
    current_attempt? = matching_active_attempt?(state, session_id, attempt.session, attempt.ref)

    case result do
      {:ok, canonical, created?, move_files?} when local_session == attempt.session ->
        apply_committed_move(
          state,
          attempt,
          session_id,
          canonical,
          {:ok, success_message(canonical, created?, move_files?)}
        )

      {:error, reason}
      when local_session == attempt.session and is_map_key(attempt, :committed_canonical) ->
        apply_committed_move(
          state,
          attempt,
          session_id,
          attempt.committed_canonical,
          {:transfer_failed, reason}
        )

      {:error, :session_busy} when current_attempt? and local_session == attempt.session ->
        state
        |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
        |> handle_busy_move(
          session_id,
          attempt.session,
          target_path,
          origin,
          attempt.idle_gen
        )

      {:error, reason} when current_attempt? and local_session == attempt.session ->
        handle_failed_move(state, attempt, session_id, reason)

      _stale when current_attempt? ->
        pop_matching_attempt(state, session_id, attempt.session, attempt.ref)

      _stale ->
        state
    end
  end

  def receive_event(state, {:settled, attempt, session_id, outcome}) do
    local_session = resolve_local_session(state, session_id)

    case outcome do
      {:committed, {:ok, canonical, created?, move_files?}}
      when local_session == attempt.session ->
        apply_committed_move(
          state,
          attempt,
          session_id,
          canonical,
          {:ok, success_message(canonical, created?, move_files?)}
        )

      {:committed, {:error, reason}}
      when local_session == attempt.session and is_map_key(attempt, :committed_canonical) ->
        apply_committed_move(
          state,
          attempt,
          session_id,
          attempt.committed_canonical,
          {:transfer_failed, reason}
        )

      _not_committed_or_stale ->
        pop_matching_attempt(state, session_id, attempt.session, attempt.ref)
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
    |> NoticeWorkflow.publish(format_error(:move_timed_out))
    |> MingaEditor.schedule_render(16)
    |> start_settle_probe(attempt, session_id)
  end

  defp handle_current_prepared(state, attempt, session_id, input, origin, result) do
    state
    |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
    |> apply_prepared_result(attempt, session_id, input, origin, result)
  end

  @spec handle_failed_move(EditorState.t(), move_attempt(), String.t(), move_error()) ::
          EditorState.t()
  defp handle_failed_move(state, attempt, session_id, reason) do
    if timeout_or_uncertain?(reason) do
      state
      |> NoticeWorkflow.publish(format_error(reason))
      |> MingaEditor.schedule_render(16)
      |> start_settle_probe(attempt, session_id)
    else
      state
      |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
      |> NoticeWorkflow.publish(format_error(reason))
      |> MingaEditor.schedule_render(16)
    end
  end

  @spec timeout_or_uncertain?(move_error()) :: boolean()
  defp timeout_or_uncertain?(:move_timed_out), do: true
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
        apply_scratch_confirm_prepared(state, attempt, session_id, origin, pending)

      {:error, :session_busy} ->
        handle_busy_move(
          state,
          session_id,
          attempt.session,
          input,
          origin,
          attempt.idle_gen
        )

      {:error, reason} ->
        state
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

    cond do
      conversation_busy?(state, session_id) ->
        handle_busy_move(
          state,
          session_id,
          attempt.session,
          elem(target, 1),
          origin,
          attempt.idle_gen
        )

      unreviewed_edits?(state, session_id, canon_prefixes || source) ->
        state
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
          session_call_opts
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

    cond do
      conversation_busy?(state, session_id) ->
        handle_busy_move(
          state,
          session_id,
          attempt.session,
          elem(pending.target, 1),
          origin,
          attempt.idle_gen
        )

      unreviewed_edits?(state, session_id, pending_scope) ->
        state
        |> NoticeWorkflow.publish(unreviewed_message(project_label(pending.source)))
        |> MingaEditor.schedule_render(16)

      ModalWorkflow.admit_open(state, :prompt) != :ok ->
        state

      true ->
        target_path = elem(pending.target, 1)

        state
        |> PromptUI.open(MoveToProjectConfirm,
          context: %{
            pending: pending,
            target_path: target_path,
            create?: elem(pending.target, 0) == :create
          }
        )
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
      classify_prepared_move(session_id, session, source, target, origin)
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
    opts = Keyword.put(opts, :commit_token, commit_token)

    with {:ok, fence} <- fetch_move_fence(session, source),
         :ok <- ensure_unreviewed_clean(opts[:session_id], source, opts[:review_context]),
         :ok <- preflight_scratch_collision(source, target, move_files?),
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
         observed_folder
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

  @doc "Captures the editor-side review inventory snapshot for `session_id`."
  @spec review_context(EditorState.t(), String.t()) :: review_context()
  def review_context(state, session_id) when is_binary(session_id) do
    capture_review_context(state, session_id)
  end

  @doc "Returns true when `session_id` has unreviewed edits in the displayed task review (resident editor state, non-blocking)."
  @spec unreviewed_edits?(EditorState.t(), String.t()) :: boolean()
  def unreviewed_edits?(state, session_id) when is_binary(session_id) do
    TaskReviewWorkflow.pending_for_task?(state.workspace, session_id)
  end

  @doc "Returns true when `session_id` has displayed unreviewed edits inside `source` or pre-resolved `canon_prefixes`."
  @spec unreviewed_edits?(EditorState.t(), String.t(), WorkingFolder.t() | [String.t()]) ::
          boolean()
  def unreviewed_edits?(state, session_id, canon_prefixes)
      when is_binary(session_id) and is_list(canon_prefixes) do
    case TaskReviewWorkflow.pending_paths_for_task(state.workspace, session_id) do
      [] -> false
      paths -> Enum.any?(paths, &path_in_prefixes?(&1, canon_prefixes))
    end
  end

  def unreviewed_edits?(state, session_id, source) when is_binary(session_id) do
    case TaskReviewWorkflow.pending_paths_for_task(state.workspace, session_id) do
      [] ->
        false

      paths ->
        canon_prefixes = fallback_editor_canon_prefixes(source)
        Enum.any?(paths, &path_in_prefixes?(&1, canon_prefixes))
    end
  end

  @doc "Returns true when `session` currently has an in-flight move-to-project preparation or commit."
  @spec moving_session?(EditorState.t(), pid() | nil) :: boolean()
  def moving_session?(state, session) when is_pid(session) do
    case Conversations.id_for_session(state, session) do
      session_id when is_binary(session_id) ->
        case state |> feature_map(@active_attempt_key) |> Map.get({session_id, session}) do
          %MapSet{} = refs -> MapSet.size(refs) > 0
          _other -> false
        end

      _unknown ->
        false
    end
  end

  def moving_session?(_state, _session), do: false

  @doc "Formats any move or project-creation error as a single user-facing sentence."
  @spec format_error(move_error()) :: String.t()
  def format_error(:session_busy), do: @busy_message
  def format_error(:no_session), do: "Open a local agent chat to move it to a project."

  def format_error(:stale_move),
    do: "Could not move chat because its conversation state changed. Try SPC m p again."

  def format_error(:move_timed_out),
    do:
      "Timed out waiting for the chat session to finish moving. Check the current folder before retrying."

  def format_error({:uncertain_commit, reason}),
    do:
      "Could not confirm whether the chat finished moving (#{inspect(reason)}). Check the current folder before retrying."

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

  def format_error(other), do: MoveTool.format_error(other)

  # ── Private helpers ────────────────────────────────────────────────────────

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

    start_task(state, work, "Could not start move-to-project check.")
  end

  @spec start_prepare(EditorState.t(), String.t(), pid(), String.t(), origin(), keyword()) ::
          EditorState.t()
  defp start_prepare(state, session_id, session, input, origin, opts \\ []) do
    editor = self()
    review_context = capture_review_context(state, session_id)

    attempt =
      state
      |> new_move_attempt(session_id, session)
      |> maybe_put_session_call_opts(opts)

    state = put_active_attempt(state, session_id, session, attempt.ref)

    work = fn ->
      result = prepare_move(session_id, session, input, origin, review_context)
      attempt = attach_source_prefixes(attempt, result)

      send(
        editor,
        {:project_move_event, {:prepared, attempt, session_id, input, origin, result}}
      )
    end

    start_task(
      state,
      work,
      "Could not start move-to-project check.",
      {:move, session_id, session, attempt.ref}
    )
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
         session_call_opts
       ) do
    editor = self()
    target_path = elem(target, 1)
    review_context = capture_review_context(state, session_id)
    attempt = new_move_attempt(state, session_id, session)
    state = put_active_attempt(state, session_id, session, attempt.ref)

    execute_opts =
      [session_id: session_id, review_context: review_context, commit_token: attempt.ref]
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

    start_task(
      state,
      work,
      "Could not start move to project.",
      {:move, session_id, session, attempt.ref}
    )
  end

  @spec start_settle_probe(EditorState.t(), move_attempt(), String.t()) :: EditorState.t()
  defp start_settle_probe(state, attempt, session_id) do
    editor = self()
    session = attempt.session

    work = fn ->
      {settled_attempt, outcome} = settle_with_session(attempt)
      send(editor, {:project_move_event, {:settled, settled_attempt, session_id, outcome}})
    end

    case Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, work) do
      {:ok, _worker} -> state
      {:error, _reason} -> pop_matching_attempt(state, session_id, session, attempt.ref)
    end
  end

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
            observed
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
  defp maybe_put_session_call_opts(attempt, opts) do
    case Keyword.get(opts, :session_call_opts) do
      call_opts when is_list(call_opts) and call_opts != [] ->
        Map.put(attempt, :session_call_opts, call_opts)

      _other ->
        attempt
    end
  end

  @spec start_task(EditorState.t(), (-> term()), String.t(), task_attempt()) ::
          EditorState.t()
  defp start_task(state, work, failure_message, attempt \\ nil) do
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

  defp handle_start_task_failure(state, failure_message, {:move, session_id, session, ref}) do
    state
    |> pop_matching_attempt(session_id, session, ref)
    |> NoticeWorkflow.publish(failure_message)
    |> MingaEditor.schedule_render(16)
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
    with false <- same_directory?(dir, elem(target, 1)),
         [_ | _] = entries <- non_empty_entries(dir),
         :ok <- maybe_check_existing_collisions(dir, target) do
      {:prompt_scratch_confirm,
       %{
         session: session,
         session_id: session_id,
         source: source,
         target: target,
         scratch_entries: entries,
         origin: origin,
         source_canon_prefixes: source_canon_prefixes(source)
       }}
    else
      true -> {:ready, source, target}
      [] -> {:ready, source, target}
      {:error, reason} -> {:error, reason}
    end
  end

  defp classify_prepared_move(_session_id, _session, source, target, _origin),
    do: {:ready, source, target}

  @spec ensure_session_idle(pid()) ::
          :ok | {:error, :session_busy | :move_timed_out | :no_session}
  defp ensure_session_idle(session) do
    if Session.active?(session), do: {:error, :session_busy}, else: :ok
  catch
    :exit, {:timeout, _callee} -> {:error, :move_timed_out}
    :exit, :timeout -> {:error, :move_timed_out}
    :exit, _reason -> {:error, :no_session}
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
    :exit, _reason -> {:error, :no_session}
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
      displayed_pending?: TaskReviewWorkflow.pending_for_task?(state.workspace, session_id),
      displayed_pending_paths:
        TaskReviewWorkflow.pending_paths_for_task(state.workspace, session_id),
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
    canonical = resolve_canonical_dir(canonical)
    coord = move_coordinator(opts)

    case MoveCoordinator.claim_existing(canonical, self(), coord) do
      nil ->
        {:error, {:coordinator_unavailable, canonical}}

      claim ->
        rollback_info = {:existing, canonical, claim, coord}

        try do
          new_folder = WorkingFolder.at(canonical)

          with :ok <- ensure_movable_destination(new_folder),
               {:ok, dest_identity} <- fetch_destination_identity(canonical),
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

  defp prepare_target_and_commit(session, source, fence, {:create, path}, opts) do
    parent = Path.dirname(path)

    with {:ok, created_parents} <- create_missing_dirs(parent),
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
    case claim_target_dir(path, created_parents) do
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

  @spec claim_target_dir(String.t(), [created_dir()]) ::
          {:ok, [created_dir()]} | {:error, move_error()}
  defp claim_target_dir(path, created_parents) do
    case File.mkdir(path) do
      :ok ->
        {:ok, [{path, dir_identity(path)} | created_parents]}

      {:error, :eexist} ->
        if File.dir?(path),
          do: {:ok, created_parents},
          else: {:error, {:mkdir_failed, path, :eexist}}

      {:error, reason} ->
        {:error, {:mkdir_failed, path, reason}}
    end
  end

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

    case File.lstat(dest_git) do
      {:error, :enoent} ->
        rename_staged_git(
          stage_dir,
          stage_identity,
          owned_git,
          path,
          staged_git,
          dest_git,
          rename_fn
        )

      {:ok, %File.Stat{type: :directory}} ->
        cleanup_stage_dir(stage_dir, stage_identity, owned_git)
        verify_existing_git_repo(path)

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
          (String.t(), String.t() -> :ok | {:error, File.posix()})
        ) :: {:ok, published_git()} | {:error, move_error()}
  defp rename_staged_git(
         stage_dir,
         stage_identity,
         owned_git,
         path,
         staged_git,
         dest_git,
         rename_fn
       ) do
    case rename_fn.(staged_git, dest_git) do
      :ok ->
        if is_tuple(stage_identity) and dir_identity(stage_dir) == stage_identity do
          _ = File.rmdir(stage_dir)
        end

        {:ok, {:published, dest_git, owned_git}}

      {:error, reason} when reason in [:eexist, :enotempty] ->
        cleanup_stage_dir(stage_dir, stage_identity, owned_git)
        verify_existing_git_repo(path)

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

    with :ok <- ensure_created_project_destination(new_folder, canonical),
         {:ok, dest_identity} <- ensure_created_identity(canonical, identity),
         {:ok, refreshed_opts} <- refresh_opts(opts, source),
         :ok <- ensure_move_eligible_for_commit(session, source, fence, refreshed_opts) do
      commit_move_to_session(
        session,
        source,
        new_folder,
        fence,
        canonical,
        created_dirs != [],
        rollback_info,
        Keyword.put(opts, :destination_check, {canonical, dest_identity})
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

    with :ok <- ensure_destination_intact(dest_check),
         {:ok, refreshed_opts} <- refresh_opts(opts, source),
         :ok <-
           ensure_unreviewed_clean(
             Keyword.get(refreshed_opts, :session_id),
             source,
             Keyword.get(refreshed_opts, :review_context)
           ) do
      ensure_destination_intact(dest_check)
    end
  end

  @spec fetch_destination_identity(String.t()) ::
          {:ok, FileIdentity.t()} | {:error, :invalid_folder}
  defp fetch_destination_identity(canonical) do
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
          WorkingFolder.t() | nil
        ) :: execute_result()
  defp post_commit_finalize(
         source,
         canonical,
         created?,
         move_files?,
         dest_check,
         false,
         _observed
       ),
       do: finalize_after_commit(source, canonical, created?, move_files?, dest_check)

  defp post_commit_finalize(
         source,
         canonical,
         created?,
         move_files?,
         _dest_check,
         true,
         observed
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
          destination_check()
        ) :: execute_result()
  defp finalize_after_commit(source, canonical, created?, move_files?, dest_check) do
    with :ok <- finalize_scratch_after_move(source, canonical, move_files?, dest_check) do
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
          destination_check()
        ) :: :ok | {:error, move_error()}
  defp finalize_scratch_after_move({:scratch, dir} = scratch, canonical, move_files?, dest_check) do
    cond do
      same_directory?(dir, canonical) ->
        :ok

      move_files? ->
        with :ok <- ensure_destination_intact(dest_check) do
          move_scratch_files(dir, canonical)
        end

      true ->
        _ = WorkingFolder.cleanup_if_empty(scratch)
        :ok
    end
  end

  defp finalize_scratch_after_move(_other, _canonical, _move_files?, _dest_check), do: :ok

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
    catch
      :exit, _reason -> state
    end
  end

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
          String.t(),
          origin(),
          non_neg_integer() | nil
        ) :: EditorState.t()
  defp handle_busy_move(state, session_id, session, target_path, :tool, prep_gen)
       when is_integer(prep_gen) and is_pid(session) do
    if idle_generation(state, session_id) > prep_gen and
         not conversation_busy?(state, session_id) and
         resolve_local_session(state, session_id) == session do
      start_prepare(state, session_id, session, target_path, :tool)
    else
      put_pending_tool_move(state, session_id, target_path)
    end
  end

  defp handle_busy_move(state, session_id, _session, target_path, :tool, _prep_gen),
    do: put_pending_tool_move(state, session_id, target_path)

  defp handle_busy_move(state, _session_id, _session, _target_path, :prompt, _prep_gen),
    do: NoticeWorkflow.publish(state, @busy_message)

  @spec run_pending_for_session(EditorState.t(), String.t(), pid()) :: EditorState.t()
  defp run_pending_for_session(state, session_id, session_pid) do
    case pop_pending_tool_move(state, session_id) do
      {nil, state} ->
        state

      {canonical_path, state} ->
        if node(session_pid) != node() do
          state
        else
          start_prepare(state, session_id, session_pid, canonical_path, :tool)
        end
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
      {:ok, %Conversation{session: session, status: status}} ->
        task_running?(state, session, session_id) or
          status not in [:idle, :stopped, :error, :plan]

      :error ->
        false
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
  defp put_pending_tool_move(state, session_id, canonical_path) do
    updated = Map.put(pending_tool_moves(state), session_id, canonical_path)

    workspace =
      MingaEditor.Session.State.put_feature_state(
        state.workspace,
        :builtin,
        @pending_key,
        updated
      )

    %{state | workspace: workspace}
  end

  @spec pop_pending_tool_move(EditorState.t(), String.t()) :: {String.t() | nil, EditorState.t()}
  defp pop_pending_tool_move(state, session_id) do
    {canonical_path, remaining} = Map.pop(pending_tool_moves(state), session_id)

    workspace =
      if remaining == %{} do
        MingaEditor.Session.State.drop_feature_state(state.workspace, :builtin, @pending_key)
      else
        MingaEditor.Session.State.put_feature_state(
          state.workspace,
          :builtin,
          @pending_key,
          remaining
        )
      end

    {canonical_path, %{state | workspace: workspace}}
  end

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
          {:ok, String.t()} | {:transfer_failed, move_error()}
        ) :: EditorState.t()
  defp apply_committed_move(state, attempt, session_id, canonical, outcome) do
    latest_seq = committed_sequence(state, session_id, attempt.session)
    superseded? = Map.get(attempt, :superseded_commit?, false)

    case Map.get(attempt, :commit_receipt) do
      {:committed, seq} when is_integer(seq) and seq >= latest_seq and superseded? ->
        state
        |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
        |> put_committed_sequence(session_id, attempt.session, seq)
        |> publish_superseded_outcome(canonical, outcome)

      {:committed, seq} when is_integer(seq) and seq >= latest_seq ->
        state
        |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
        |> put_committed_sequence(session_id, attempt.session, seq)
        |> register_and_activate_project(canonical)
        |> publish_committed_outcome(canonical, outcome)
        |> MingaEditor.schedule_render(16)

      {:committed, _older_seq} ->
        state
        |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
        |> publish_superseded_outcome(canonical, outcome)

      {:unchanged, observed_seq} when is_integer(observed_seq) and observed_seq >= latest_seq ->
        state
        |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
        |> put_committed_sequence(session_id, attempt.session, observed_seq)
        |> register_and_activate_project(canonical)
        |> publish_committed_outcome(canonical, outcome)
        |> MingaEditor.schedule_render(16)

      {:unchanged, _older_seq} ->
        state
        |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
        |> publish_superseded_outcome(canonical, outcome)

      _missing_receipt ->
        state
        |> pop_matching_attempt(session_id, attempt.session, attempt.ref)
        |> publish_superseded_outcome(canonical, outcome)
    end
  end

  @spec publish_committed_outcome(
          EditorState.t(),
          String.t(),
          {:ok, String.t()} | {:transfer_failed, move_error()}
        ) :: EditorState.t()
  defp publish_committed_outcome(state, _canonical, {:ok, message}),
    do: NoticeWorkflow.publish(state, message)

  defp publish_committed_outcome(state, canonical, {:transfer_failed, reason}) do
    display = Project.collapse_home(canonical)

    NoticeWorkflow.publish_failure(
      state,
      "Moved chat to #{display}, but scratch transfer failed: #{format_error(reason)}"
    )
  end

  @spec publish_superseded_outcome(
          EditorState.t(),
          String.t(),
          {:ok, String.t()} | {:transfer_failed, move_error()}
        ) :: EditorState.t()
  defp publish_superseded_outcome(state, _canonical, {:ok, _message}), do: state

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

  @spec pop_matching_attempt(EditorState.t(), String.t(), pid(), reference()) :: EditorState.t()
  defp pop_matching_attempt(state, session_id, session, ref) do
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
