defmodule MingaEditor.Agent.ProjectMove do
  @moduledoc """
  Moves an idle, writable agent conversation into a new or existing project folder in place, and creates new projects via `:project_new`.

  Shared by the `SPC m p` (`:agent_move_to_project`) prompt, the `:project_new` command, and the approval-gated `move_to_project` builtin tool so target validation (`MingaAgent.WorkingFolder.validate_move_target/1`), `mkdir_p` + `git init`, scratch collision checking, unreviewed-diff guarding, and editor project activation live in one place.

  All filesystem I/O, `git init`, and `Session.change_working_folder/2` calls run inside supervised tasks under `Minga.Eval.TaskSupervisor` and deliver `{:project_move_event, event}` messages back to `MingaEditor`, keeping the Editor mailbox non-blocking.
  """

  alias Minga.Buffer
  alias Minga.Core.FileIdentity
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
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload
  alias MingaEditor.UI.Prompt.MoveToProject, as: MovePrompt
  alias MingaEditor.UI.Prompt.MoveToProjectConfirm

  @busy_message "Stop the current turn before moving this chat."
  @pending_key :pending_project_moves
  @copy_chunk_bytes 65_536

  @typedoc "Where a move request originated."
  @type origin :: :prompt | :tool

  @typep link_fn :: (String.t(), String.t() -> :ok | {:error, term()})
  @typep sync_dir_fn :: (String.t() -> :ok | {:error, term()})

  @typep stage_ctx :: %{
           stage_dir: String.t(),
           link_fn: link_fn(),
           sync_dir_fn: sync_dir_fn()
         }

  @typep snapshot_entry ::
           {:file, String.t(), entry_fingerprint()}
           | {:symlink, String.t(), entry_fingerprint()}
           | {:dir, String.t(), entry_fingerprint(), [String.t()]}

  @typep tracked_dir :: {String.t(), FileIdentity.t()}

  @typep target_info :: %{
           canonical: String.t(),
           created?: boolean(),
           git_snapshot: [snapshot_entry()] | nil,
           created_dirs: [tracked_dir()]
         }

  @typep entry_fingerprint ::
           {:regular, FileIdentity.t(), non_neg_integer(), binary()}
           | {:symlink, FileIdentity.t(), String.t()}
           | {:dir, FileIdentity.t(), non_neg_integer()}

  @typep staged_item ::
           {:entry, String.t(), String.t(), entry_fingerprint(), entry_fingerprint()}
           | {:dir, String.t(), String.t(), entry_fingerprint(), entry_fingerprint(),
              non_neg_integer()}

  @typedoc "Outcome of preparing or moving a scratch folder's contents."
  @type move_error ::
          WorkingFolder.move_target_error()
          | :session_busy
          | :read_only
          | :no_session
          | {:unreviewed_edits, String.t()}
          | {:collision, String.t()}
          | {:cannot_move_into_self, String.t()}
          | {:snapshot_commit_uncertain, term()}
          | {:working_folder_commit_uncertain, term()}
          | {:incomplete_transfer, String.t(), [String.t()]}
          | {:mkdir_failed, String.t(), term()}
          | {:git_init_failed, String.t(), String.t()}
          | {:file_move_failed, String.t(), term()}
          | term()

  @typedoc "A validated target waiting for scratch-file confirmation."
  @type pending_target :: %{
          session: pid(),
          session_id: String.t(),
          source: WorkingFolder.t(),
          target: WorkingFolder.move_target(),
          scratch_entries: [String.t()],
          origin: origin()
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

  @typedoc "Identity of a project-creation request."
  @type create_attempt :: {:modal, reference()} | :prompt

  @typedoc "Message payload delivered from supervised tasks back to `MingaEditor`."
  @type event ::
          {:prepared, String.t(), pid(), String.t(), origin(), prepare_result()}
          | {:moved, String.t(), String.t(), origin(), execute_result()}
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
          conversation_busy?(state, session_id) ->
            NoticeWorkflow.publish(state, @busy_message)

          unreviewed_edits?(state, session_id) ->
            NoticeWorkflow.publish(state, unreviewed_message(active_project_label(state)))

          true ->
            PromptUI.open(state, MovePrompt, default: "")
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
          conversation_busy?(state, session_id) ->
            NoticeWorkflow.publish(state, @busy_message)

          unreviewed_edits?(state, session_id) ->
            NoticeWorkflow.publish(state, unreviewed_message(active_project_label(state)))

          true ->
            start_prepare(state, session_id, session, input, :prompt)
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
    cond do
      conversation_busy?(state, pending.session_id) ->
        handle_busy_move(state, pending.session_id, elem(pending.target, 1), pending.origin)

      unreviewed_edits?(state, pending.session_id) ->
        NoticeWorkflow.publish(state, unreviewed_message(project_label(pending.source)))

      true ->
        start_execute(
          state,
          pending.session_id,
          pending.session,
          pending.source,
          pending.target,
          move_files?,
          pending.origin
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
        run_pending_for_session(state, session_id, session_pid)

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
  def receive_event(state, {:prepared, session_id, session, input, origin, result}) do
    case result do
      {:ready, source, target} ->
        if conversation_busy?(state, session_id) do
          handle_busy_move(state, session_id, elem(target, 1), origin)
        else
          start_execute(state, session_id, session, source, target, false, origin)
        end

      {:prompt_scratch_confirm, pending} ->
        if conversation_busy?(state, session_id) do
          handle_busy_move(state, session_id, elem(pending.target, 1), origin)
        else
          target_path = elem(pending.target, 1)

          PromptUI.open(state, MoveToProjectConfirm,
            context: %{
              pending: pending,
              target_path: target_path,
              create?: elem(pending.target, 0) == :create
            }
          )
        end

      {:error, :session_busy} ->
        handle_busy_move(state, session_id, input, origin)

      {:error, reason} ->
        NoticeWorkflow.publish(state, format_error(reason))
    end
  end

  def receive_event(state, {:moved, session_id, target_path, origin, result}) do
    case result do
      {:ok, canonical, created?, move_files?} ->
        state
        |> register_and_activate_project(canonical)
        |> NoticeWorkflow.publish(success_message(canonical, created?, move_files?))
        |> MingaEditor.schedule_render(16)

      {:error, :session_busy} ->
        handle_busy_move(state, session_id, target_path, origin)

      {:error, {:incomplete_transfer, canonical, _preserved} = reason} ->
        state
        |> register_and_activate_project(canonical)
        |> NoticeWorkflow.publish(format_error(reason))
        |> MingaEditor.schedule_render(16)

      {:error, reason} ->
        NoticeWorkflow.publish(state, format_error(reason))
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

  For `{:create, path}` targets, creates missing parent directories (recording each directory's `FileIdentity`), initializes the new project directory (including `git init`) and stages scratch entries inside a private `0o700` staging directory, syncs files and directories, creates the target directory with non-replacing `File.mkdir/1` (refusing any existing empty directory, non-empty directory, file, or symlink), and publishes `.git` and scratch entries into it with non-replacing `File.mkdir/1` / `File.ln/2` / `File.ln_s/2` (falling back to exclusive `0o600`-before-write in-place copy when hard links return `:enotsup`, `:eperm`, or `:emlink`). For `{:existing, path}` targets, checks collisions and stages independent copies inside a private `0o700` staging directory before publishing each entry with a non-replacing link. Re-verifies the entire staged set and checks for unlisted scratch entries at the `Session.change_working_folder/5` persistence boundary, safely restores the previous folder if a destination mismatch emerges after persistence and the same move is still current, rechecks each destination right before unlinking its source, and rolls back only identity-verified transfer-owned entries on confirmed failure.
  """
  @spec execute_move_io(
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          boolean(),
          keyword()
        ) ::
          execute_result()
  def execute_move_io(session, source, target, move_files?, opts \\ []) do
    with :ok <- ensure_target_outside_source(source, elem(target, 1)) do
      execute_target(session, source, target, move_files?, opts)
    end
  end

  @doc """
  Creates the target directory with `git init` when `target` is `{:create, path}`, or returns `{:ok, path, false}` when it already exists.
  """
  @spec ensure_project_dir(WorkingFolder.move_target()) :: create_result()
  def ensure_project_dir(target) do
    with {:ok, %{canonical: canonical, created?: created?}} <- init_project_dir(target) do
      {:ok, canonical, created?}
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

  Rolls back any staged destination files if a collision or transfer error occurs, and removes `scratch_dir` once empty.
  """
  @spec move_scratch_files(String.t(), String.t(), keyword()) :: :ok | {:error, move_error()}
  def move_scratch_files(scratch_dir, target_dir, opts \\ []) do
    with :ok <- ensure_target_outside_source({:scratch, scratch_dir}, target_dir),
         :ok <- check_scratch_collisions(scratch_dir, target_dir),
         {:ok, staged} <- stage_into_existing_dir(scratch_dir, target_dir, opts),
         :ok <- cleanup_moved_scratch(staged, scratch_dir, target_dir, opts) do
      _ = WorkingFolder.cleanup_if_empty({:scratch, scratch_dir})
      :ok
    end
  end

  @spec cleanup_moved_scratch([staged_item()], String.t(), String.t(), keyword()) ::
          :ok | {:error, move_error()}
  defp cleanup_moved_scratch(staged, scratch_dir, target_dir, opts) do
    case cleanup_staged_sources(staged, scratch_dir, target_dir, opts) do
      :ok ->
        :ok

      {:error, {kind, _src, _reason}}
      when kind in [:destination_changed, :cleanup_failed_before_unlink] ->
        all_sources = staged |> Enum.map(&staged_src/1) |> Enum.sort()
        {:error, {:incomplete_transfer, target_dir, all_sources}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Returns true when `session_id` has unreviewed edits in the editor's open buffers or displayed task review."
  @spec unreviewed_edits?(EditorState.t(), String.t()) :: boolean()
  def unreviewed_edits?(state, session_id) when is_binary(session_id) do
    TaskReviewWorkflow.pending_for_task?(state.workspace, session_id) or
      buffers_have_pending_task?(state, session_id)
  end

  @doc "Formats any move or project-creation error as a single user-facing sentence."
  @spec format_error(move_error()) :: String.t()
  def format_error(:session_busy), do: @busy_message
  def format_error(:no_session), do: "Open a local agent chat to move it to a project."
  def format_error({:unreviewed_edits, label}), do: unreviewed_message(label)

  def format_error({:collision, path}),
    do: "Cannot move scratch files: #{Project.collapse_home(path)} already exists."

  def format_error({:cannot_move_into_self, path}),
    do: "Cannot move scratch workspace into itself (#{Project.collapse_home(path)})."

  def format_error({:snapshot_commit_uncertain, _reason}),
    do: "Moved files, but saving the chat folder could not be confirmed; kept both copies intact."

  def format_error({:working_folder_commit_uncertain, _reason}),
    do:
      "Chat move timed out or was interrupted before confirmation; kept both destination and scratch files intact."

  def format_error({:incomplete_transfer, canonical, preserved}) do
    count = length(preserved)
    noun = if count == 1, do: "entry", else: "entries"
    shown = preserved |> Enum.take(3) |> Enum.map_join(", ", &Project.collapse_home/1)
    suffix = if count > 3, do: ", and #{count - 3} more", else: ""

    "Moved chat to #{Project.collapse_home(canonical)}, but kept #{count} scratch #{noun} (#{shown}#{suffix}) because the transfer could not finish cleaning up scratch."
  end

  def format_error({:mkdir_failed, path, reason}),
    do: "Could not create #{Project.collapse_home(path)}: #{inspect(reason)}"

  def format_error({:git_init_failed, path, output}),
    do: "Could not create #{Project.collapse_home(path)}: git init failed: #{String.trim(output)}"

  def format_error({:file_move_failed, path, reason}),
    do: "Could not move files from #{Project.collapse_home(path)}: #{inspect(reason)}"

  def format_error(other), do: MoveTool.format_error(other)

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec start_prepare(EditorState.t(), String.t(), pid(), String.t(), origin()) :: EditorState.t()
  defp start_prepare(state, session_id, session, input, origin) do
    editor = self()

    work = fn ->
      result = prepare_move(session_id, session, input, origin)
      send(editor, {:project_move_event, {:prepared, session_id, session, input, origin, result}})
    end

    start_task(state, work, "Could not start move-to-project check.")
  end

  @spec start_execute(
          EditorState.t(),
          String.t(),
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          boolean(),
          origin()
        ) :: EditorState.t()
  defp start_execute(state, session_id, session, source, target, move_files?, origin) do
    editor = self()
    target_path = elem(target, 1)

    work = fn ->
      result = execute_move_io(session, source, target, move_files?)
      send(editor, {:project_move_event, {:moved, session_id, target_path, origin, result}})
    end

    start_task(state, work, "Could not start move to project.")
  end

  @spec start_task(EditorState.t(), (-> term()), String.t(), create_attempt() | nil) ::
          EditorState.t()
  defp start_task(state, work, failure_message, attempt \\ nil) do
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
    with :ok <- ensure_target_outside_source(source, elem(target, 1)),
         {:ok, entries} <- read_scratch_entries(dir) do
      case entries do
        [] ->
          {:ready, source, target}

        _non_empty ->
          prepare_non_empty_scratch(session_id, session, source, target, entries, origin)
      end
    end
  end

  defp classify_prepared_move(_session_id, _session, source, target, _origin),
    do: {:ready, source, target}

  @spec read_scratch_entries(String.t()) :: {:ok, [String.t()]} | {:error, move_error()}
  defp read_scratch_entries(dir) do
    case File.ls(dir) do
      {:ok, entries} -> {:ok, Enum.sort(entries)}
      {:error, reason} -> {:error, {:file_move_failed, dir, reason}}
    end
  end

  @spec prepare_non_empty_scratch(
          String.t(),
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          [String.t()],
          origin()
        ) :: prepare_result()
  defp prepare_non_empty_scratch(
         session_id,
         session,
         {:scratch, dir} = source,
         target,
         entries,
         origin
       ) do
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

  @spec fetch_movable_folder(pid()) :: {:ok, WorkingFolder.t()} | {:error, move_error()}
  defp fetch_movable_folder(session) do
    folder = Session.working_folder(session)

    cond do
      WorkingFolder.read_only?(folder) -> {:error, :read_only}
      is_nil(folder) -> {:error, :no_session}
      true -> {:ok, folder}
    end
  catch
    :exit, _reason -> {:error, :no_session}
  end

  @spec maybe_check_existing_collisions(String.t(), WorkingFolder.move_target()) ::
          :ok | {:error, move_error()}
  defp maybe_check_existing_collisions(dir, {:existing, target_dir}),
    do: check_scratch_collisions(dir, target_dir)

  defp maybe_check_existing_collisions(_dir, {:create, _target_dir}), do: :ok

  @spec execute_target(
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          boolean(),
          keyword()
        ) :: execute_result()
  defp execute_target(session, source, {:existing, canonical}, true, opts) do
    target_info = %{canonical: canonical, created?: false, git_snapshot: nil, created_dirs: []}

    case source do
      {:scratch, scratch_dir} ->
        with :ok <- check_scratch_collisions(scratch_dir, canonical),
             {:ok, staged} <- stage_into_existing_dir(scratch_dir, canonical, opts) do
          commit_session_and_cleanup(session, source, target_info, staged, true, opts)
        end

      _other ->
        commit_session_and_cleanup(session, source, target_info, [], false, opts)
    end
  end

  defp execute_target(session, source, {:existing, canonical}, false, opts) do
    target_info = %{canonical: canonical, created?: false, git_snapshot: nil, created_dirs: []}
    commit_session_and_cleanup(session, source, target_info, [], false, opts)
  end

  defp execute_target(session, source, {:create, path}, move_files?, opts) do
    scratch_dir =
      case {source, move_files?} do
        {{:scratch, dir}, true} -> dir
        _ -> nil
      end

    with {:ok, target_info, staged} <- prepare_and_publish_new_target(path, scratch_dir, opts) do
      actual_move_files? = is_binary(scratch_dir)
      commit_session_and_cleanup(session, source, target_info, staged, actual_move_files?, opts)
    end
  end

  @spec commit_session_and_cleanup(
          pid(),
          WorkingFolder.t(),
          target_info(),
          [staged_item()],
          boolean(),
          keyword()
        ) :: execute_result()
  defp commit_session_and_cleanup(session, source, target_info, staged, move_files?, opts) do
    new_folder = WorkingFolder.at(target_info.canonical)

    with :ok <- ensure_movable_destination(new_folder),
         :ok <- verify_commit_boundary(source, staged, move_files?) do
      finish_session_commit(session, new_folder, source, target_info, staged, move_files?, opts)
    else
      {:error, reason} ->
        rollback_staged(staged)
        rollback_created_dirs(target_info)
        {:error, reason}
    end
  end

  @spec verify_commit_boundary(WorkingFolder.t(), [staged_item()], boolean()) ::
          :ok | {:error, move_error()}
  defp verify_commit_boundary({:scratch, scratch_dir}, staged, true) do
    with :ok <- map_destination_changed(verify_all_staged_destinations(staged)),
         :ok <- verify_all_staged_sources(staged),
         :ok <- verify_no_unlisted_source_entries(scratch_dir, staged) do
      verify_source_dirs_removable(scratch_dir, staged)
    end
  end

  defp verify_commit_boundary(_source, staged, _move_files?) do
    map_destination_changed(verify_all_staged_destinations(staged))
  end

  @spec map_destination_changed(:ok | {:error, {:destination_changed, String.t(), String.t()}}) ::
          :ok | {:error, move_error()}
  defp map_destination_changed(:ok), do: :ok

  defp map_destination_changed({:error, {:destination_changed, src, dst}}),
    do: {:error, {:file_move_failed, src, {:destination_changed, dst}}}

  @spec finish_session_commit(
          pid(),
          WorkingFolder.t(),
          WorkingFolder.t(),
          target_info(),
          [staged_item()],
          boolean(),
          keyword()
        ) :: execute_result()
  defp finish_session_commit(session, new_folder, source, target_info, staged, move_files?, opts) do
    pre_commit_check =
      if move_files?, do: fn -> verify_commit_boundary(source, staged, true) end, else: nil

    case call_change_working_folder(session, new_folder, opts, pre_commit_check) do
      {:ok, ref} ->
        finish_after_session_commit(session, ref, source, target_info, staged, move_files?, opts)

      {:error, {:uncertain, reason}} ->
        {:error, reason}

      {:error, reason} ->
        rollback_staged(staged)
        rollback_created_dirs(target_info)
        {:error, reason}
    end
  end

  @spec finish_after_session_commit(
          pid(),
          reference(),
          WorkingFolder.t(),
          target_info(),
          [staged_item()],
          boolean(),
          keyword()
        ) :: execute_result()
  defp finish_after_session_commit(session, ref, source, target_info, staged, move_files?, opts) do
    case finalize_source_after_commit(source, staged, target_info.canonical, move_files?, opts) do
      :ok ->
        {:ok, target_info.canonical, target_info.created?, move_files?}

      {:error, {:destination_changed, src, dst}} ->
        error = {:file_move_failed, src, {:destination_changed, dst}}
        restore_or_keep_both(session, ref, source, target_info, staged, error, opts)

      {:error, {:cleanup_failed_before_unlink, src, reason}} ->
        error = {:file_move_failed, src, {:cleanup_failed, reason}}
        restore_or_keep_both(session, ref, source, target_info, staged, error, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec restore_or_keep_both(
          pid(),
          reference(),
          WorkingFolder.t(),
          target_info(),
          [staged_item()],
          move_error(),
          keyword()
        ) :: execute_result()
  defp restore_or_keep_both(session, ref, source, target_info, staged, error, opts) do
    timeout = Keyword.get(opts, :resolve_timeout, 30_000)

    case call_rollback_if_current(session, ref, source, timeout) do
      :ok ->
        rollback_staged(staged)
        rollback_created_dirs(target_info)
        {:error, error}

      {:error, _not_restored} ->
        all_sources = staged |> Enum.map(&staged_src/1) |> Enum.sort()
        {:error, {:incomplete_transfer, target_info.canonical, all_sources}}
    end
  end

  @spec call_rollback_if_current(pid(), reference(), WorkingFolder.t(), timeout()) ::
          :ok | {:error, term()}
  defp call_rollback_if_current(session, ref, source, timeout) do
    Session.rollback_working_folder_if_current(session, ref, source, timeout)
  catch
    :exit, reason -> {:error, reason}
  end

  @spec finalize_source_after_commit(
          WorkingFolder.t(),
          [staged_item()],
          String.t(),
          boolean(),
          keyword()
        ) :: :ok | {:error, move_error()}
  defp finalize_source_after_commit(
         {:scratch, scratch_dir} = scratch,
         staged,
         target_dir,
         true,
         opts
       ) do
    case cleanup_staged_sources(staged, scratch_dir, target_dir, opts) do
      :ok ->
        _ = WorkingFolder.cleanup_if_empty(scratch)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp finalize_source_after_commit(
         {:scratch, _dir} = scratch,
         _staged,
         _target_dir,
         false,
         _opts
       ) do
    _ = WorkingFolder.cleanup_if_empty(scratch)
    :ok
  end

  defp finalize_source_after_commit(_other, _staged, _target_dir, _move_files?, _opts), do: :ok

  @spec ensure_movable_destination(WorkingFolder.t()) :: :ok | {:error, :invalid_folder}
  defp ensure_movable_destination(folder) do
    if WorkingFolder.available?(folder), do: :ok, else: {:error, :invalid_folder}
  end

  @spec call_change_working_folder(
          pid(),
          WorkingFolder.t(),
          keyword(),
          (-> :ok | {:error, term()}) | nil
        ) :: {:ok, reference()} | {:error, term()}
  defp call_change_working_folder(session, new_folder, opts, pre_commit_check) do
    timeout = Keyword.get(opts, :session_timeout, 30_000)
    ref = make_ref()

    try do
      case Session.change_working_folder(session, new_folder, timeout, ref, pre_commit_check) do
        :ok ->
          {:ok, ref}

        {:error, {:snapshot_commit_uncertain, _reason} = uncertain} ->
          {:error, {:uncertain, uncertain}}

        {:error, reason} ->
          {:error, reason}
      end
    catch
      :exit, {:timeout, _} = timeout_reason ->
        resolve_timeout_outcome(session, ref, opts, timeout_reason)

      :exit, exit_reason ->
        {:error, {:uncertain, {:working_folder_commit_uncertain, exit_reason}}}
    end
  end

  @spec resolve_timeout_outcome(pid(), reference(), keyword(), term()) ::
          {:ok, reference()} | {:error, term()}
  defp resolve_timeout_outcome(session, ref, opts, timeout_reason) do
    resolve_timeout = Keyword.get(opts, :resolve_timeout, 30_000)

    case Session.working_folder_commit_status(session, ref, resolve_timeout) do
      :committed ->
        {:ok, ref}

      :uncertain ->
        {:error, {:uncertain, {:snapshot_commit_uncertain, timeout_reason}}}

      :failed ->
        {:error, timeout_reason}

      :unknown ->
        {:error, {:uncertain, {:working_folder_commit_uncertain, timeout_reason}}}
    end
  catch
    :exit, exit_reason ->
      {:error, {:uncertain, {:working_folder_commit_uncertain, exit_reason}}}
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

  @spec handle_busy_move(EditorState.t(), String.t(), String.t(), origin()) :: EditorState.t()
  defp handle_busy_move(state, session_id, target_path, :tool),
    do: put_pending_tool_move(state, session_id, target_path)

  defp handle_busy_move(state, _session_id, _target_path, :prompt),
    do: NoticeWorkflow.publish(state, @busy_message)

  @spec run_pending_for_session(EditorState.t(), String.t(), pid()) :: EditorState.t()
  defp run_pending_for_session(state, session_id, session_pid) do
    case pop_pending_tool_move(state, session_id) do
      {nil, state} ->
        state

      {canonical_path, state} ->
        cond do
          node(session_pid) != node() ->
            state

          unreviewed_edits?(state, session_id) ->
            NoticeWorkflow.publish(state, unreviewed_message(active_project_label(state)))

          true ->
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

  @spec buffers_have_pending_task?(EditorState.t(), String.t()) :: boolean()
  defp buffers_have_pending_task?(state, session_id) do
    Enum.any?(state.workspace.buffers.list, fn buffer ->
      session_id in Buffer.pending_task_ids(buffer)
    end)
  catch
    :exit, _reason -> false
  end

  @spec init_project_dir(WorkingFolder.move_target()) ::
          {:ok, target_info()} | {:error, move_error()}
  defp init_project_dir({:existing, canonical}) do
    {:ok, %{canonical: canonical, created?: false, git_snapshot: nil, created_dirs: []}}
  end

  defp init_project_dir({:create, path}) do
    case prepare_and_publish_new_target(path, nil, []) do
      {:ok, target_info, _staged} -> {:ok, target_info}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec prepare_and_publish_new_target(String.t(), String.t() | nil, keyword()) ::
          {:ok, target_info(), [staged_item()]} | {:error, move_error()}
  defp prepare_and_publish_new_target(path, scratch_dir, opts) do
    normalized = if path == "/", do: path, else: String.trim_trailing(path, "/")
    sync_dir_fn = Keyword.get(opts, :sync_dir_fn, &sync_directory/1)
    link_fn = Keyword.get(opts, :link_fn, &File.ln/2)

    with {:ok, missing} <- missing_ancestors(normalized) do
      if normalized in missing do
        create_and_publish_leaf(normalized, missing, scratch_dir, link_fn, sync_dir_fn)
      else
        stage_into_existing_created_race(normalized, scratch_dir, opts)
      end
    end
  end

  @spec stage_into_existing_created_race(String.t(), String.t() | nil, keyword()) ::
          {:ok, target_info(), [staged_item()]} | {:error, move_error()}
  defp stage_into_existing_created_race(path, nil, _opts) do
    canonical = canonical_or_path(path)
    {:ok, %{canonical: canonical, created?: false, git_snapshot: nil, created_dirs: []}, []}
  end

  defp stage_into_existing_created_race(path, scratch_dir, opts) do
    canonical = canonical_or_path(path)

    with :ok <- check_scratch_collisions(scratch_dir, canonical),
         {:ok, staged} <- stage_into_existing_dir(scratch_dir, canonical, opts) do
      {:ok, %{canonical: canonical, created?: false, git_snapshot: nil, created_dirs: []}, staged}
    end
  end

  @spec create_and_publish_leaf(
          String.t(),
          [String.t()],
          String.t() | nil,
          link_fn(),
          sync_dir_fn()
        ) :: {:ok, target_info(), [staged_item()]} | {:error, move_error()}
  defp create_and_publish_leaf(path, missing, scratch_dir, link_fn, sync_dir_fn) do
    parent_dirs = Enum.drop(missing, -1)

    with {:ok, created_parents} <- create_tracked_dirs(parent_dirs),
         :ok <- sync_created_parents(created_parents, sync_dir_fn) do
      parent = Path.dirname(path)
      canon_parent = canonical_or_path(parent)
      canonical = Path.join(canon_parent, Path.basename(path))

      case build_and_publish_leaf(
             canon_parent,
             canonical,
             created_parents,
             scratch_dir,
             link_fn,
             sync_dir_fn
           ) do
        {:ok, _target_info, _staged} = ok ->
          ok

        {:error, reason} ->
          rollback_dir_list(created_parents)
          {:error, reason}
      end
    end
  end

  @spec sync_created_parents([tracked_dir()], sync_dir_fn()) :: :ok | {:error, move_error()}
  defp sync_created_parents([], _sync_dir_fn), do: :ok

  defp sync_created_parents(created_parents, sync_dir_fn) do
    parent_paths = Enum.map(created_parents, &elem(&1, 0))
    dirs_to_sync = [preexisting_parent(parent_paths) | parent_paths]

    case sync_directories(dirs_to_sync, sync_dir_fn) do
      :ok ->
        :ok

      {:error, failed_dir, reason} ->
        rollback_dir_list(created_parents)
        {:error, {:mkdir_failed, failed_dir, reason}}
    end
  end

  @spec preexisting_parent([String.t()]) :: String.t()
  defp preexisting_parent([topmost]), do: Path.dirname(topmost)
  defp preexisting_parent([_child | rest]), do: preexisting_parent(rest)

  @spec build_and_publish_leaf(
          String.t(),
          String.t(),
          [tracked_dir()],
          String.t() | nil,
          link_fn(),
          sync_dir_fn()
        ) :: {:ok, target_info(), [staged_item()]} | {:error, move_error()}
  defp build_and_publish_leaf(
         canon_parent,
         canonical,
         created_parents,
         scratch_dir,
         link_fn,
         sync_dir_fn
       ) do
    with {:ok, stage_dir, stage_dir_id} <-
           map_mkdir_err(canon_parent, create_private_stage_dir(canon_parent, 5, sync_dir_fn)) do
      stage_ctx = %{stage_dir: stage_dir, link_fn: link_fn, sync_dir_fn: sync_dir_fn}
      staged_leaf = Path.join(stage_dir, Path.basename(canonical))

      try do
        with {:ok, _leaf_id, leaf_mode} <- create_staged_leaf(staged_leaf),
             :ok <- git_init(staged_leaf),
             :ok <- sync_tree_dirs(Path.join(staged_leaf, ".git"), sync_dir_fn),
             {:ok, staged} <-
               maybe_stage_into_leaf(scratch_dir, staged_leaf, canonical, stage_ctx),
             :ok <- sync_leaf_before_rename(staged_leaf, canonical, sync_dir_fn),
             :ok <- verify_leaf_staged(staged, staged_leaf, canonical),
             {:ok, canon_id, published_items} <-
               publish_leaf_noreplace(
                 staged_leaf,
                 canonical,
                 canon_parent,
                 leaf_mode,
                 sync_dir_fn
               ) do
          rebased_staged =
            update_published_staged_items(staged, staged_leaf, canonical, published_items)

          published_git_snapshot =
            snapshot_from_published(published_items, Path.join(canonical, ".git"))

          {:ok,
           %{
             canonical: canonical,
             created?: true,
             git_snapshot: published_git_snapshot,
             created_dirs: [{canonical, canon_id} | created_parents]
           }, rebased_staged}
        else
          {:error, reason} ->
            {:error, rebase_error(reason, staged_leaf, canonical)}
        end
      after
        cleanup_private_stage_dir(stage_dir, stage_dir_id)
      end
    end
  end

  @spec create_staged_leaf(String.t()) ::
          {:ok, FileIdentity.t(), non_neg_integer()} | {:error, move_error()}
  defp create_staged_leaf(staged_leaf) do
    with :ok <- File.mkdir(staged_leaf),
         {:ok, %File.Stat{type: :directory, mode: mode} = stat} <- File.lstat(staged_leaf),
         leaf_id = FileIdentity.from_stat(stat),
         :ok <- restrict_new_dir(staged_leaf, leaf_id) do
      {:ok, leaf_id, Bitwise.band(mode, 0o7777)}
    else
      {:ok, _other} ->
        {:error, {:mkdir_failed, staged_leaf, {:destination_identity_mismatch, staged_leaf}}}

      {:error, reason} ->
        {:error, {:mkdir_failed, staged_leaf, reason}}
    end
  end

  @spec maybe_stage_into_leaf(String.t() | nil, String.t(), String.t(), stage_ctx()) ::
          {:ok, [staged_item()]} | {:error, move_error()}
  defp maybe_stage_into_leaf(nil, _staged_leaf, _canonical, _stage_ctx), do: {:ok, []}

  defp maybe_stage_into_leaf(scratch_dir, staged_leaf, canonical, stage_ctx) do
    case check_scratch_collisions(scratch_dir, staged_leaf) do
      :ok ->
        case stage_dir_contents(scratch_dir, staged_leaf, [], stage_ctx) do
          {:ok, staged} -> {:ok, staged}
          {:error, reason, _partial} -> {:error, rebase_error(reason, staged_leaf, canonical)}
        end

      {:error, reason} ->
        {:error, rebase_error(reason, staged_leaf, canonical)}
    end
  end

  @spec sync_leaf_before_rename(String.t(), String.t(), sync_dir_fn()) ::
          :ok | {:error, move_error()}
  defp sync_leaf_before_rename(staged_leaf, canonical, sync_dir_fn) do
    case sync_dir_fn.(staged_leaf) do
      :ok -> :ok
      {:error, reason} -> {:error, {:file_move_failed, canonical, {:sync_failed, reason}}}
    end
  end

  @spec verify_leaf_staged([staged_item()], String.t(), String.t()) ::
          :ok | {:error, move_error()}
  defp verify_leaf_staged(staged, staged_leaf, canonical) do
    case verify_all_staged_destinations(staged) do
      :ok ->
        :ok

      {:error, {:destination_changed, src, dst}} ->
        {:error,
         {:file_move_failed, src,
          {:destination_changed, rebase_path(dst, staged_leaf, canonical)}}}
    end
  end

  @spec publish_leaf_noreplace(
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer(),
          sync_dir_fn()
        ) :: {:ok, FileIdentity.t(), [staged_item()]} | {:error, move_error()}
  defp publish_leaf_noreplace(staged_leaf, canonical, canon_parent, leaf_mode, sync_dir_fn) do
    with :ok <- File.mkdir(canonical),
         {:ok, %File.Stat{type: :directory} = canon_stat} <- File.lstat(canonical) do
      canon_id = FileIdentity.from_stat(canon_stat)

      populate_published_leaf(
        staged_leaf,
        canonical,
        canon_id,
        canon_parent,
        leaf_mode,
        sync_dir_fn
      )
    else
      {:error, :eexist} -> {:error, {:collision, canonical}}
      {:ok, _other} -> {:error, {:collision, canonical}}
      {:error, reason} -> {:error, {:mkdir_failed, canonical, reason}}
    end
  end

  @spec populate_published_leaf(
          String.t(),
          String.t(),
          FileIdentity.t(),
          String.t(),
          non_neg_integer(),
          sync_dir_fn()
        ) :: {:ok, FileIdentity.t(), [staged_item()]} | {:error, move_error()}
  defp populate_published_leaf(
         staged_leaf,
         canonical,
         canon_id,
         canon_parent,
         leaf_mode,
         sync_dir_fn
       ) do
    with :ok <- map_leaf_err(canonical, restrict_new_dir(canonical, canon_id)) do
      case publish_dir_contents(staged_leaf, canonical, [], sync_dir_fn) do
        {:ok, published_items} ->
          finalize_published_leaf(
            canonical,
            canon_id,
            canon_parent,
            leaf_mode,
            published_items,
            sync_dir_fn
          )

        {:error, reason, partial_published} ->
          rollback_staged(partial_published)
          rmdir_if_identity_matches(canonical, canon_id)
          {:error, reason}
      end
    end
  end

  @spec finalize_published_leaf(
          String.t(),
          FileIdentity.t(),
          String.t(),
          non_neg_integer(),
          [staged_item()],
          sync_dir_fn()
        ) :: {:ok, FileIdentity.t(), [staged_item()]} | {:error, move_error()}
  defp finalize_published_leaf(
         canonical,
         canon_id,
         canon_parent,
         leaf_mode,
         published_items,
         sync_dir_fn
       ) do
    with :ok <- map_leaf_sync(canonical, sync_dir_fn.(canonical)),
         :ok <-
           map_leaf_err(canonical, apply_mode_if_identity_matches(canonical, canon_id, leaf_mode)),
         :ok <- map_leaf_sync(canonical, sync_dir_fn.(canon_parent)) do
      {:ok, canon_id, published_items}
    else
      {:error, reason} ->
        rollback_staged(published_items)
        rmdir_if_identity_matches(canonical, canon_id)
        {:error, reason}
    end
  end

  @spec map_leaf_sync(String.t(), :ok | {:error, term()}) :: :ok | {:error, move_error()}
  defp map_leaf_sync(_canonical, :ok), do: :ok

  defp map_leaf_sync(canonical, {:error, reason}),
    do: {:error, {:file_move_failed, canonical, {:sync_failed, reason}}}

  @spec publish_dir_contents(String.t(), String.t(), [staged_item()], sync_dir_fn()) ::
          {:ok, [staged_item()]} | {:error, move_error(), [staged_item()]}
  defp publish_dir_contents(src_dir, dst_dir, published, sync_dir_fn) do
    case File.ls(src_dir) do
      {:ok, names} ->
        publish_named_entries(Enum.sort(names), src_dir, dst_dir, published, sync_dir_fn)

      {:error, reason} ->
        {:error, {:file_move_failed, src_dir, reason}, published}
    end
  end

  @spec publish_named_entries(
          [String.t()],
          String.t(),
          String.t(),
          [staged_item()],
          sync_dir_fn()
        ) ::
          {:ok, [staged_item()]} | {:error, move_error(), [staged_item()]}
  defp publish_named_entries(names, src_dir, dst_dir, published, sync_dir_fn) do
    Enum.reduce_while(names, {:ok, published}, fn name, {:ok, acc} ->
      src = Path.join(src_dir, name)
      dst = Path.join(dst_dir, name)

      case publish_one_entry(src, dst, acc, sync_dir_fn) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, reason, next} -> {:halt, {:error, reason, next}}
      end
    end)
  end

  @spec publish_one_entry(String.t(), String.t(), [staged_item()], sync_dir_fn()) ::
          {:ok, [staged_item()]} | {:error, move_error(), [staged_item()]}
  defp publish_one_entry(src, dst, published, sync_dir_fn) do
    case File.lstat(src) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        publish_subdirectory(src, dst, stat, published, sync_dir_fn)

      {:ok, %File.Stat{type: :symlink} = stat} ->
        stage_symlink(src, dst, stat, published)

      {:ok, %File.Stat{type: :regular} = stat} ->
        publish_regular_entry(src, dst, stat, published)

      {:ok, %File.Stat{type: other_type}} ->
        {:error, {:file_move_failed, src, {:unsupported_file_type, other_type}}, published}

      {:error, reason} ->
        {:error, {:file_move_failed, src, reason}, published}
    end
  end

  @spec publish_subdirectory(
          String.t(),
          String.t(),
          File.Stat.t(),
          [staged_item()],
          sync_dir_fn()
        ) ::
          {:ok, [staged_item()]} | {:error, move_error(), [staged_item()]}
  defp publish_subdirectory(src, dst, %File.Stat{mode: mode} = src_stat, published, sync_dir_fn) do
    src_fp = {:dir, FileIdentity.from_stat(src_stat), mode}

    with :ok <- File.mkdir(dst),
         {:ok, %File.Stat{type: :directory} = dst_stat} <- File.lstat(dst) do
      dst_id = FileIdentity.from_stat(dst_stat)
      dst_fp = {:dir, dst_id, mode}

      case restrict_new_dir(dst, dst_id) do
        :ok ->
          populate_published_subdir(
            src,
            dst,
            dst_id,
            mode,
            [{:dir, src, dst, src_fp, dst_fp, mode} | published],
            sync_dir_fn
          )

        {:error, reason} ->
          {:error, {:file_move_failed, src, reason}, published}
      end
    else
      {:ok, _other} ->
        {:error, {:file_move_failed, src, {:destination_identity_mismatch, dst}}, published}

      {:error, :eexist} ->
        {:error, {:collision, dst}, published}

      {:error, reason} ->
        {:error, {:file_move_failed, src, reason}, published}
    end
  end

  @spec populate_published_subdir(
          String.t(),
          String.t(),
          FileIdentity.t(),
          non_neg_integer(),
          [staged_item()],
          sync_dir_fn()
        ) :: {:ok, [staged_item()]} | {:error, move_error(), [staged_item()]}
  defp populate_published_subdir(src, dst, dst_id, mode, published, sync_dir_fn) do
    with {:ok, next} <- publish_dir_contents(src, dst, published, sync_dir_fn),
         :ok <- map_sync_err(src, dst, sync_dir_fn.(dst), next),
         :ok <- map_mode_err(src, apply_mode_if_identity_matches(dst, dst_id, mode), next) do
      {:ok, next}
    end
  end

  @spec publish_regular_entry(String.t(), String.t(), File.Stat.t(), [staged_item()]) ::
          {:ok, [staged_item()]} | {:error, move_error(), [staged_item()]}
  defp publish_regular_entry(src, dst, %File.Stat{size: size} = src_stat, published) do
    src_id = FileIdentity.from_stat(src_stat)

    with {:ok, src_sha} <- sha256_file(src),
         {:ok, dst_fp} <-
           publish_copied_file(src, dst, src_id, src_sha, size, &File.ln/2) do
      src_fp = {:regular, src_id, size, src_sha}
      {:ok, [{:entry, src, dst, src_fp, dst_fp} | published]}
    else
      {:error, :eexist} -> {:error, {:collision, dst}, published}
      {:error, reason} -> {:error, {:file_move_failed, src, reason}, published}
    end
  end

  @spec update_published_staged_items([staged_item()], String.t(), String.t(), [staged_item()]) ::
          [staged_item()]
  defp update_published_staged_items(staged, staged_leaf, canonical, published_items) do
    dst_fp_by_path =
      Map.new(published_items, fn item -> {staged_dst(item), staged_dst_fp(item)} end)

    Enum.map(staged, fn
      {:entry, src, dst, src_fp, old_dst_fp} ->
        new_dst = rebase_path(dst, staged_leaf, canonical)
        {:entry, src, new_dst, src_fp, Map.get(dst_fp_by_path, new_dst, old_dst_fp)}

      {:dir, src, dst, src_fp, old_dst_fp, mode} ->
        new_dst = rebase_path(dst, staged_leaf, canonical)
        {:dir, src, new_dst, src_fp, Map.get(dst_fp_by_path, new_dst, old_dst_fp), mode}
    end)
  end

  @spec snapshot_from_published([staged_item()], String.t()) :: [snapshot_entry()] | nil
  defp snapshot_from_published(published_items, git_root) do
    git_items =
      Enum.filter(published_items, fn item ->
        dst = staged_dst(item)
        dst == git_root or String.starts_with?(dst, git_root <> "/")
      end)

    case git_items do
      [] ->
        nil

      items ->
        children_by_dir = Enum.reduce(items, %{}, &index_published_child(&1, &2, git_root))
        Enum.map(items, &published_to_snapshot_entry(&1, children_by_dir))
    end
  end

  @spec index_published_child(
          staged_item(),
          %{optional(String.t()) => [String.t()]},
          String.t()
        ) :: %{optional(String.t()) => [String.t()]}
  defp index_published_child(item, acc, git_root) do
    dst = staged_dst(item)

    if dst == git_root do
      acc
    else
      Map.update(acc, Path.dirname(dst), [Path.basename(dst)], &[Path.basename(dst) | &1])
    end
  end

  @spec published_to_snapshot_entry(staged_item(), %{optional(String.t()) => [String.t()]}) ::
          snapshot_entry()
  defp published_to_snapshot_entry({:dir, _src, dst, _src_fp, dst_fp, _mode}, children_by_dir) do
    children = children_by_dir |> Map.get(dst, []) |> Enum.sort()
    {:dir, dst, dst_fp, children}
  end

  defp published_to_snapshot_entry({:entry, _src, dst, _src_fp, {:symlink, _, _} = dst_fp}, _map),
    do: {:symlink, dst, dst_fp}

  defp published_to_snapshot_entry({:entry, _src, dst, _src_fp, dst_fp}, _map),
    do: {:file, dst, dst_fp}

  @spec staged_dst(staged_item()) :: String.t()
  defp staged_dst({:entry, _src, dst, _src_fp, _dst_fp}), do: dst
  defp staged_dst({:dir, _src, dst, _src_fp, _dst_fp, _mode}), do: dst

  @spec staged_dst_fp(staged_item()) :: entry_fingerprint()
  defp staged_dst_fp({:entry, _src, _dst, _src_fp, dst_fp}), do: dst_fp
  defp staged_dst_fp({:dir, _src, _dst, _src_fp, dst_fp, _mode}), do: dst_fp

  @spec canonical_or_path(String.t()) :: String.t()
  defp canonical_or_path(path) do
    case Root.canonical_path(path) do
      {:ok, resolved} -> resolved
      {:error, _reason} -> path
    end
  end

  @spec map_mkdir_err(String.t(), {:ok, a, b} | {:error, term()}) ::
          {:ok, a, b} | {:error, move_error()}
        when a: term(), b: term()
  defp map_mkdir_err(_path, {:ok, _a, _b} = ok), do: ok
  defp map_mkdir_err(path, {:error, reason}), do: {:error, {:mkdir_failed, path, reason}}

  @spec map_leaf_err(String.t(), :ok | {:error, term()}) :: :ok | {:error, move_error()}
  defp map_leaf_err(_path, :ok), do: :ok
  defp map_leaf_err(path, {:error, reason}), do: {:error, {:mkdir_failed, path, reason}}

  @spec rebase_path(String.t(), String.t(), String.t()) :: String.t()
  defp rebase_path(path, from_prefix, to_prefix) do
    cond do
      path == from_prefix ->
        to_prefix

      String.starts_with?(path, from_prefix <> "/") ->
        String.replace_prefix(path, from_prefix, to_prefix)

      true ->
        path
    end
  end

  @spec rebase_error(move_error(), String.t(), String.t()) :: move_error()
  defp rebase_error({:collision, path}, from_prefix, to_prefix),
    do: {:collision, rebase_path(path, from_prefix, to_prefix)}

  defp rebase_error({:git_init_failed, path, output}, from_prefix, to_prefix),
    do: {:git_init_failed, rebase_path(path, from_prefix, to_prefix), output}

  defp rebase_error({:mkdir_failed, path, reason}, from_prefix, to_prefix),
    do: {:mkdir_failed, rebase_path(path, from_prefix, to_prefix), reason}

  defp rebase_error({:file_move_failed, path, {:destination_identity_mismatch, dst}}, from, to),
    do:
      {:file_move_failed, rebase_path(path, from, to),
       {:destination_identity_mismatch, rebase_path(dst, from, to)}}

  defp rebase_error({:file_move_failed, path, {:destination_changed, dst}}, from, to),
    do:
      {:file_move_failed, rebase_path(path, from, to),
       {:destination_changed, rebase_path(dst, from, to)}}

  defp rebase_error({:file_move_failed, path, reason}, from_prefix, to_prefix),
    do: {:file_move_failed, rebase_path(path, from_prefix, to_prefix), reason}

  defp rebase_error(other, _from_prefix, _to_prefix), do: other

  @spec ensure_target_outside_source(WorkingFolder.t(), String.t()) ::
          :ok | {:error, move_error()}
  defp ensure_target_outside_source({:scratch, scratch_dir}, target_path) do
    source_canonical = canonicalize_for_containment(scratch_dir)
    target_canonical = canonicalize_for_containment(target_path)

    if target_canonical == source_canonical or
         String.starts_with?(target_canonical, source_canonical <> "/") do
      {:error, {:cannot_move_into_self, target_path}}
    else
      :ok
    end
  end

  defp ensure_target_outside_source(_other, _target_path), do: :ok

  @spec canonicalize_for_containment(String.t()) :: String.t()
  defp canonicalize_for_containment(path), do: resolve_containment_ancestor(path, [])

  @spec resolve_containment_ancestor(String.t(), [String.t()]) :: String.t()
  defp resolve_containment_ancestor(current, tail) do
    case Root.canonical_path(current) do
      {:ok, canonical} ->
        Enum.reduce(tail, canonical, &Path.join(&2, &1))

      {:error, _missing} ->
        parent = Path.dirname(current)

        if parent == current do
          Enum.reduce(tail, current, &Path.join(&2, &1))
        else
          resolve_containment_ancestor(parent, [Path.basename(current) | tail])
        end
    end
  end

  @spec missing_ancestors(String.t()) :: {:ok, [String.t()]} | {:error, move_error()}
  defp missing_ancestors(path), do: collect_missing_ancestors(path, [])

  @spec collect_missing_ancestors(String.t(), [String.t()]) ::
          {:ok, [String.t()]} | {:error, move_error()}
  defp collect_missing_ancestors(current, acc) do
    case File.lstat(current) do
      {:error, :enoent} ->
        parent = Path.dirname(current)

        if parent == current do
          {:ok, [current | acc]}
        else
          collect_missing_ancestors(parent, [current | acc])
        end

      {:ok, %File.Stat{type: :directory}} ->
        {:ok, acc}

      {:ok, %File.Stat{type: :symlink}} ->
        resolve_symlink_ancestor(current, acc)

      {:ok, %File.Stat{}} ->
        {:error, {:not_a_directory, current}}

      {:error, reason} ->
        {:error, {:mkdir_failed, current, reason}}
    end
  end

  @spec resolve_symlink_ancestor(String.t(), [String.t()]) ::
          {:ok, [String.t()]} | {:error, move_error()}
  defp resolve_symlink_ancestor(current, acc) do
    case File.stat(current) do
      {:ok, %File.Stat{type: :directory}} -> {:ok, acc}
      {:ok, %File.Stat{}} -> {:error, {:not_a_directory, current}}
      {:error, :enoent} -> {:error, {:not_a_directory, current}}
      {:error, reason} -> {:error, {:mkdir_failed, current, reason}}
    end
  end

  @spec create_tracked_dirs([String.t()]) :: {:ok, [tracked_dir()]} | {:error, move_error()}
  defp create_tracked_dirs(dirs) do
    Enum.reduce_while(dirs, {:ok, []}, fn dir, {:ok, created} ->
      case File.mkdir(dir) do
        :ok ->
          record_created_dir(dir, created)

        {:error, :eexist} ->
          handle_existing_dir_race(dir, created)

        {:error, reason} ->
          rollback_dir_list(created)
          {:halt, {:error, {:mkdir_failed, dir, reason}}}
      end
    end)
  end

  @spec record_created_dir(String.t(), [tracked_dir()]) ::
          {:cont, {:ok, [tracked_dir()]}} | {:halt, {:error, move_error()}}
  defp record_created_dir(dir, created) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        {:cont, {:ok, [{dir, FileIdentity.from_stat(stat)} | created]}}

      {:ok, _other} ->
        rollback_dir_list(created)
        {:halt, {:error, {:collision, dir}}}

      {:error, reason} ->
        rollback_dir_list(created)
        {:halt, {:error, {:mkdir_failed, dir, reason}}}
    end
  end

  @spec handle_existing_dir_race(String.t(), [tracked_dir()]) ::
          {:cont, {:ok, [tracked_dir()]}} | {:halt, {:error, move_error()}}
  defp handle_existing_dir_race(dir, created) do
    case File.stat(dir) do
      {:ok, %File.Stat{type: :directory}} ->
        {:cont, {:ok, created}}

      _not_a_directory ->
        rollback_dir_list(created)
        {:halt, {:error, {:mkdir_failed, dir, :eexist}}}
    end
  end

  @spec rollback_created_dirs(target_info()) :: :ok
  defp rollback_created_dirs(%{created_dirs: []}), do: :ok

  defp rollback_created_dirs(%{created_dirs: created_dirs, git_snapshot: git_snapshot}) do
    if is_list(git_snapshot), do: rollback_git_snapshot(git_snapshot)
    rollback_dir_list(created_dirs)
  end

  @spec rollback_git_snapshot([snapshot_entry()]) :: :ok
  defp rollback_git_snapshot(snapshot) do
    if tree_matches_snapshot?(snapshot) do
      chmodded = unlock_snapshot_dirs(snapshot)
      remove_snapshot_entries(snapshot, chmodded)
    end

    :ok
  end

  @spec tree_matches_snapshot?([snapshot_entry()]) :: boolean()
  defp tree_matches_snapshot?(snapshot) do
    Enum.all?(snapshot, fn
      {:dir, path, {:dir, _id, mode} = fp, expected_children} ->
        matches_dir_mode?(path, fp, mode) and sorted_dir_entries(path) == {:ok, expected_children}

      {:file, path, fp} ->
        matches_fingerprint?(path, fp)

      {:symlink, path, fp} ->
        matches_fingerprint?(path, fp)
    end)
  end

  @spec matches_dir_mode?(String.t(), entry_fingerprint(), non_neg_integer()) :: boolean()
  defp matches_dir_mode?(path, {:dir, identity, _mode}, expected_mode) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory, mode: mode} = stat} ->
        FileIdentity.from_stat(stat) == identity and mode == expected_mode

      _changed_or_missing ->
        false
    end
  end

  @spec sorted_dir_entries(String.t()) :: {:ok, [String.t()]} | :error
  defp sorted_dir_entries(path) do
    case File.ls(path) do
      {:ok, names} -> {:ok, Enum.sort(names)}
      {:error, _reason} -> :error
    end
  end

  @spec unlock_snapshot_dirs([snapshot_entry()]) :: MapSet.t(String.t())
  defp unlock_snapshot_dirs(snapshot) do
    snapshot
    |> Enum.reverse()
    |> Enum.reduce(MapSet.new(), fn
      {:dir, path, fp, _children}, acc ->
        if matches_fingerprint?(path, fp) do
          _ = File.chmod(path, 0o700)
          MapSet.put(acc, path)
        else
          acc
        end

      _entry, acc ->
        acc
    end)
  end

  @spec remove_snapshot_entries([snapshot_entry()], MapSet.t(String.t())) :: :ok
  defp remove_snapshot_entries(snapshot, chmodded) do
    Enum.each(snapshot, fn
      {:file, path, fp} ->
        if matches_fingerprint?(path, fp), do: _ = File.rm(path)

      {:symlink, path, fp} ->
        if matches_fingerprint?(path, fp), do: _ = File.rm(path)

      {:dir, path, {:dir, _id, mode} = fp, _children} ->
        remove_unlocked_dir(path, fp, mode, chmodded)
    end)
  end

  @spec rollback_dir_list([tracked_dir()]) :: :ok
  defp rollback_dir_list(dirs) do
    Enum.each(dirs, fn {dir, identity} -> rmdir_if_identity_matches(dir, identity) end)
    :ok
  end

  @spec git_init(String.t()) :: :ok | {:error, move_error()}
  defp git_init(path) do
    case Minga.Git.System.init_repo(path) do
      :ok -> :ok
      {:error, output} -> {:error, {:git_init_failed, path, output}}
    end
  end

  @spec stage_into_existing_dir(String.t(), String.t(), keyword()) ::
          {:ok, [staged_item()]} | {:error, move_error()}
  defp stage_into_existing_dir(scratch_dir, target_dir, opts) do
    link_fn = Keyword.get(opts, :link_fn, &File.ln/2)
    sync_dir_fn = Keyword.get(opts, :sync_dir_fn, &sync_directory/1)

    with {:ok, stage_dir, stage_dir_id} <-
           map_mkdir_err(target_dir, create_private_stage_dir(target_dir, 5, sync_dir_fn)) do
      stage_ctx = %{stage_dir: stage_dir, link_fn: link_fn, sync_dir_fn: sync_dir_fn}

      try do
        case stage_dir_contents(scratch_dir, target_dir, [], stage_ctx) do
          {:ok, staged} ->
            finalize_existing_stage(target_dir, staged, sync_dir_fn)

          {:error, reason, partial_staged} ->
            rollback_staged(partial_staged)
            {:error, reason}
        end
      after
        cleanup_private_stage_dir(stage_dir, stage_dir_id)
      end
    end
  end

  @spec finalize_existing_stage(String.t(), [staged_item()], sync_dir_fn()) ::
          {:ok, [staged_item()]} | {:error, move_error()}
  defp finalize_existing_stage(target_dir, staged, sync_dir_fn) do
    case sync_dir_fn.(target_dir) do
      :ok ->
        {:ok, staged}

      {:error, reason} ->
        rollback_staged(staged)
        {:error, {:file_move_failed, target_dir, {:sync_failed, reason}}}
    end
  end

  @spec stage_dir_contents(String.t(), String.t(), [staged_item()], stage_ctx()) ::
          {:ok, [staged_item()]} | {:error, move_error(), [staged_item()]}
  defp stage_dir_contents(src_dir, dst_dir, staged, stage_ctx) do
    case File.ls(src_dir) do
      {:ok, names} -> stage_named_entries(Enum.sort(names), src_dir, dst_dir, staged, stage_ctx)
      {:error, reason} -> {:error, {:file_move_failed, src_dir, reason}, staged}
    end
  end

  @spec stage_named_entries([String.t()], String.t(), String.t(), [staged_item()], stage_ctx()) ::
          {:ok, [staged_item()]} | {:error, move_error(), [staged_item()]}
  defp stage_named_entries(names, src_dir, dst_dir, staged, stage_ctx) do
    Enum.reduce_while(names, {:ok, staged}, fn name, {:ok, acc} ->
      src = Path.join(src_dir, name)
      dst = Path.join(dst_dir, name)

      case stage_one(src, dst, acc, stage_ctx) do
        {:ok, next_acc} -> {:cont, {:ok, next_acc}}
        {:error, reason, next_acc} -> {:halt, {:error, reason, next_acc}}
      end
    end)
  end

  @spec stage_one(String.t(), String.t(), [staged_item()], stage_ctx()) ::
          {:ok, [staged_item()]} | {:error, move_error(), [staged_item()]}
  defp stage_one(src, dst, staged, stage_ctx) do
    case File.lstat(src) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        stage_directory(src, dst, stat, staged, stage_ctx)

      {:ok, %File.Stat{type: :symlink} = stat} ->
        stage_symlink(src, dst, stat, staged)

      {:ok, %File.Stat{type: :regular} = stat} ->
        stage_regular(src, dst, stat, staged, stage_ctx)

      {:ok, %File.Stat{type: other_type}} ->
        {:error, {:file_move_failed, src, {:unsupported_file_type, other_type}}, staged}

      {:error, reason} ->
        {:error, {:file_move_failed, src, reason}, staged}
    end
  end

  @spec stage_directory(String.t(), String.t(), File.Stat.t(), [staged_item()], stage_ctx()) ::
          {:ok, [staged_item()]} | {:error, move_error(), [staged_item()]}
  defp stage_directory(src, dst, %File.Stat{mode: mode} = src_stat, staged, stage_ctx) do
    src_fp = {:dir, FileIdentity.from_stat(src_stat), mode}

    with :ok <- File.mkdir(dst),
         {:ok, %File.Stat{type: :directory} = dst_stat} <- File.lstat(dst) do
      dst_id = FileIdentity.from_stat(dst_stat)
      dst_fp = {:dir, dst_id, mode}

      case restrict_new_dir(dst, dst_id) do
        :ok ->
          populate_directory(
            src,
            dst,
            dst_id,
            mode,
            [{:dir, src, dst, src_fp, dst_fp, mode} | staged],
            stage_ctx
          )

        {:error, reason} ->
          {:error, {:file_move_failed, src, reason}, staged}
      end
    else
      {:ok, _other} ->
        {:error, {:file_move_failed, src, {:destination_identity_mismatch, dst}}, staged}

      {:error, :eexist} ->
        {:error, {:collision, dst}, staged}

      {:error, reason} ->
        {:error, {:file_move_failed, src, reason}, staged}
    end
  end

  @spec restrict_new_dir(String.t(), FileIdentity.t()) :: :ok | {:error, term()}
  defp restrict_new_dir(dst, dst_id) do
    with :ok <- verify_stat_identity(dst, dst_id) do
      case File.chmod(dst, 0o700) do
        :ok ->
          :ok

        {:error, reason} ->
          rmdir_if_identity_matches(dst, dst_id)
          {:error, reason}
      end
    end
  end

  @spec populate_directory(
          String.t(),
          String.t(),
          FileIdentity.t(),
          non_neg_integer(),
          [staged_item()],
          stage_ctx()
        ) :: {:ok, [staged_item()]} | {:error, move_error(), [staged_item()]}
  defp populate_directory(src, dst, dst_id, mode, staged, stage_ctx) do
    with {:ok, next_acc} <- stage_dir_contents(src, dst, staged, stage_ctx),
         :ok <- map_sync_err(src, dst, stage_ctx.sync_dir_fn.(dst), next_acc),
         :ok <- map_mode_err(src, apply_mode_if_identity_matches(dst, dst_id, mode), next_acc) do
      {:ok, next_acc}
    end
  end

  @spec map_sync_err(String.t(), String.t(), :ok | {:error, term()}, [staged_item()]) ::
          :ok | {:error, move_error(), [staged_item()]}
  defp map_sync_err(_src, _dst, :ok, _staged), do: :ok

  defp map_sync_err(src, _dst, {:error, reason}, staged),
    do: {:error, {:file_move_failed, src, {:sync_failed, reason}}, staged}

  @spec map_mode_err(String.t(), :ok | {:error, term()}, [staged_item()]) ::
          :ok | {:error, move_error(), [staged_item()]}
  defp map_mode_err(_src, :ok, _staged), do: :ok

  defp map_mode_err(src, {:error, reason}, staged),
    do: {:error, {:file_move_failed, src, reason}, staged}

  @spec stage_symlink(String.t(), String.t(), File.Stat.t(), [staged_item()]) ::
          {:ok, [staged_item()]} | {:error, move_error(), [staged_item()]}
  defp stage_symlink(src, dst, src_stat, staged) do
    with {:ok, link_target} <- File.read_link(src),
         :ok <- File.ln_s(link_target, dst),
         {:ok, %File.Stat{type: :symlink} = dst_stat} <- File.lstat(dst),
         {:ok, ^link_target} <- File.read_link(dst) do
      src_fp = {:symlink, FileIdentity.from_stat(src_stat), link_target}
      dst_fp = {:symlink, FileIdentity.from_stat(dst_stat), link_target}
      {:ok, [{:entry, src, dst, src_fp, dst_fp} | staged]}
    else
      {:ok, _other_target} ->
        {:error, {:file_move_failed, src, {:destination_identity_mismatch, dst}}, staged}

      {:error, :eexist} ->
        {:error, {:collision, dst}, staged}

      {:error, reason} ->
        {:error, {:file_move_failed, src, reason}, staged}
    end
  end

  @spec stage_regular(String.t(), String.t(), File.Stat.t(), [staged_item()], stage_ctx()) ::
          {:ok, [staged_item()]} | {:error, move_error(), [staged_item()]}
  defp stage_regular(src, dst, %File.Stat{size: size, mode: mode} = src_stat, staged, stage_ctx) do
    src_id = FileIdentity.from_stat(src_stat)

    with {:ok, src_sha} <- sha256_file(src),
         {:ok, dst_fp} <- copy_file_privately(src, dst, size, src_sha, mode, stage_ctx) do
      src_fp = {:regular, src_id, size, src_sha}
      {:ok, [{:entry, src, dst, src_fp, dst_fp} | staged]}
    else
      {:error, :eexist} -> {:error, {:collision, dst}, staged}
      {:error, reason} -> {:error, {:file_move_failed, src, reason}, staged}
    end
  end

  @spec copy_file_privately(
          String.t(),
          String.t(),
          non_neg_integer(),
          binary(),
          non_neg_integer(),
          stage_ctx()
        ) :: {:ok, entry_fingerprint()} | {:error, term()}
  defp copy_file_privately(src, dst, expected_size, expected_sha, mode, stage_ctx) do
    tmp_name = "f-#{System.unique_integer([:positive, :monotonic])}"
    tmp_file = Path.join(stage_ctx.stage_dir, tmp_name)

    case :file.open(tmp_file, [:write, :raw, :binary, :exclusive]) do
      {:ok, tmp_fd} ->
        opened_identity = fd_identity(tmp_fd)

        try do
          with {:ok, tmp_id} <- require_opened_identity(tmp_file, tmp_fd, opened_identity),
               {:ok, sha, size} <- copy_restrictive_and_chmod(src, tmp_file, tmp_fd, tmp_id, mode),
               :ok <- verify_copied_source_match(size, sha, expected_size, expected_sha) do
            publish_copied_file(tmp_file, dst, tmp_id, sha, size, stage_ctx.link_fn)
          end
        after
          remove_if_identity_matches(tmp_file, opened_identity)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec publish_copied_file(
          String.t(),
          String.t(),
          FileIdentity.t(),
          binary(),
          non_neg_integer(),
          link_fn()
        ) :: {:ok, entry_fingerprint()} | {:error, term()}
  defp publish_copied_file(private_file, dst, private_id, sha, size, link_fn) do
    case link_fn.(private_file, dst) do
      :ok ->
        build_copied_fingerprint(dst, private_id, sha, size)

      {:error, reason} when reason in [:enotsup, :eperm, :emlink] ->
        publish_by_rename_if_absent(private_file, dst, private_id, sha, size)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # shortcut: BEAM lacks RENAME_EXCL/dirfd, check-then-rename has a small local race window
  @spec publish_by_rename_if_absent(
          String.t(),
          String.t(),
          FileIdentity.t(),
          binary(),
          non_neg_integer()
        ) :: {:ok, entry_fingerprint()} | {:error, term()}
  defp publish_by_rename_if_absent(private_file, dst, private_id, sha, size) do
    case File.lstat(dst) do
      {:ok, _existing} ->
        {:error, :eexist}

      {:error, :enoent} ->
        with :ok <- File.rename(private_file, dst) do
          build_copied_fingerprint(dst, private_id, sha, size)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec verify_copied_source_match(non_neg_integer(), binary(), non_neg_integer(), binary()) ::
          :ok | {:error, :source_changed}
  defp verify_copied_source_match(size, sha, size, sha), do: :ok

  defp verify_copied_source_match(_size, _sha, _expected_size, _expected_sha),
    do: {:error, :source_changed}

  @spec create_private_stage_dir(String.t(), pos_integer(), sync_dir_fn()) ::
          {:ok, String.t(), FileIdentity.t()} | {:error, term()}
  defp create_private_stage_dir(parent, attempts_left, sync_dir_fn) do
    token = Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    stage_dir = Path.join(parent, ".minga-stage-#{token}")

    case File.mkdir(stage_dir) do
      :ok ->
        finish_private_stage_dir(stage_dir, parent, sync_dir_fn)

      {:error, :eexist} when attempts_left > 1 ->
        create_private_stage_dir(parent, attempts_left - 1, sync_dir_fn)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec finish_private_stage_dir(String.t(), String.t(), sync_dir_fn()) ::
          {:ok, String.t(), FileIdentity.t()} | {:error, term()}
  defp finish_private_stage_dir(stage_dir, parent, sync_dir_fn) do
    case File.lstat(stage_dir) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        stage_dir_id = FileIdentity.from_stat(stat)

        with :ok <- File.chmod(stage_dir, 0o700),
             :ok <- sync_dir_fn.(parent) do
          {:ok, stage_dir, stage_dir_id}
        else
          {:error, reason} ->
            rmdir_if_identity_matches(stage_dir, stage_dir_id)
            {:error, reason}
        end

      {:ok, _other} ->
        {:error, {:destination_identity_mismatch, stage_dir}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec cleanup_private_stage_dir(String.t(), FileIdentity.t()) :: :ok
  defp cleanup_private_stage_dir(stage_dir, stage_dir_id) do
    if stat_identity(stage_dir) == {:ok, stage_dir_id} do
      remove_dir_contents_safely(stage_dir)
      _ = File.rmdir(stage_dir)
    end

    :ok
  end

  @spec remove_dir_contents_safely(String.t()) :: :ok
  defp remove_dir_contents_safely(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.each(names, &remove_stage_entry(Path.join(dir, &1)))
      {:error, _reason} -> :ok
    end
  end

  @spec remove_stage_entry(String.t()) :: :ok
  defp remove_stage_entry(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        _ = File.chmod(path, 0o700)
        remove_dir_contents_safely(path)
        _ = File.rmdir(path)
        :ok

      {:ok, _other} ->
        _ = File.rm(path)
        :ok

      {:error, _reason} ->
        :ok
    end
  end

  @spec require_opened_identity(String.t(), :file.io_device(), {:ok, FileIdentity.t()} | :error) ::
          {:ok, FileIdentity.t()} | {:error, term()}
  defp require_opened_identity(_path, _fd, {:ok, id}), do: {:ok, id}

  defp require_opened_identity(path, fd, :error) do
    _ = :file.close(fd)
    {:error, {:destination_identity_mismatch, path}}
  end

  @spec build_copied_fingerprint(String.t(), FileIdentity.t(), binary(), non_neg_integer()) ::
          {:ok, entry_fingerprint()} | {:error, term()}
  defp build_copied_fingerprint(dst, expected_id, sha, size) do
    case File.lstat(dst) do
      {:ok, %File.Stat{type: :regular} = dst_stat} ->
        with :ok <- ensure_expected_identity(dst, dst_stat, expected_id) do
          {:ok, {:regular, expected_id, size, sha}}
        end

      {:ok, _other} ->
        {:error, {:destination_identity_mismatch, dst}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec copy_restrictive_and_chmod(
          String.t(),
          String.t(),
          :file.io_device(),
          FileIdentity.t(),
          non_neg_integer()
        ) :: {:ok, binary(), non_neg_integer()} | {:error, term()}
  defp copy_restrictive_and_chmod(src, dst, dst_fd, opened_id, mode) do
    with :ok <- apply_mode_if_identity_matches(dst, opened_id, 0o600),
         :ok <- verify_fd_mode_private(dst, dst_fd) do
      with {:ok, sha, size} <- open_src_and_copy(src, dst_fd),
           :ok <- apply_mode_if_identity_matches(dst, opened_id, mode) do
        {:ok, sha, size}
      end
    else
      {:error, reason} ->
        _ = :file.close(dst_fd)
        {:error, reason}
    end
  end

  @spec verify_fd_mode_private(String.t(), :file.io_device()) ::
          :ok | {:error, {:destination_identity_mismatch, String.t()}}
  defp verify_fd_mode_private(path, fd) do
    case :file.read_file_info(fd, time: :posix) do
      {:ok, info} ->
        stat = File.Stat.from_record(info)

        if Bitwise.band(stat.mode, 0o077) == 0,
          do: :ok,
          else: {:error, {:destination_identity_mismatch, path}}

      {:error, _reason} ->
        {:error, {:destination_identity_mismatch, path}}
    end
  end

  @spec fd_identity(:file.io_device()) :: {:ok, FileIdentity.t()} | :error
  defp fd_identity(fd) do
    case :file.read_file_info(fd, time: :posix) do
      {:ok, info} -> {:ok, info |> File.Stat.from_record() |> FileIdentity.from_stat()}
      {:error, _reason} -> :error
    end
  end

  @spec open_src_and_copy(String.t(), :file.io_device()) ::
          {:ok, binary(), non_neg_integer()} | {:error, term()}
  defp open_src_and_copy(src, dst_fd) do
    case :file.open(src, [:read, :raw, :binary]) do
      {:ok, src_fd} ->
        copy_with_open_src(src_fd, dst_fd)

      {:error, reason} ->
        _ = :file.close(dst_fd)
        {:error, reason}
    end
  end

  @spec copy_with_open_src(:file.io_device(), :file.io_device()) ::
          {:ok, binary(), non_neg_integer()} | {:error, term()}
  defp copy_with_open_src(src_fd, dst_fd) do
    result =
      try do
        with {:ok, sha, size} <- copy_stream(src_fd, dst_fd, :crypto.hash_init(:sha256), 0),
             :ok <- :file.sync(dst_fd) do
          {:ok, sha, size}
        end
      after
        _ = :file.close(src_fd)
      end

    case {result, :file.close(dst_fd)} do
      {{:ok, sha, size}, :ok} -> {:ok, sha, size}
      {{:ok, _sha, _size}, {:error, close_err}} -> {:error, close_err}
      {{:error, copy_err}, _} -> {:error, copy_err}
    end
  end

  @spec sync_directories([String.t()], sync_dir_fn()) :: :ok | {:error, String.t(), term()}
  defp sync_directories(dirs, sync_dir_fn) do
    Enum.reduce_while(dirs, :ok, fn dir, :ok ->
      case sync_dir_fn.(dir) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, dir, reason}}
      end
    end)
  end

  @spec sync_tree_dirs(String.t(), sync_dir_fn()) :: :ok | {:error, move_error()}
  defp sync_tree_dirs(root, sync_dir_fn) do
    case File.lstat(root) do
      {:ok, %File.Stat{type: :directory}} -> sync_dir_and_children(root, sync_dir_fn)
      _other -> :ok
    end
  end

  @spec sync_dir_and_children(String.t(), sync_dir_fn()) :: :ok | {:error, move_error()}
  defp sync_dir_and_children(dir, sync_dir_fn) do
    with {:ok, names} <- File.ls(dir),
         :ok <- sync_child_dirs(dir, names, sync_dir_fn),
         :ok <- sync_dir_fn.(dir) do
      :ok
    else
      {:error, reason} -> {:error, {:file_move_failed, dir, {:sync_failed, reason}}}
    end
  end

  @spec sync_child_dirs(String.t(), [String.t()], sync_dir_fn()) :: :ok | {:error, term()}
  defp sync_child_dirs(dir, names, sync_dir_fn) do
    Enum.reduce_while(names, :ok, &sync_one_child_dir(Path.join(dir, &1), &2, sync_dir_fn))
  end

  @spec sync_one_child_dir(String.t(), :ok, sync_dir_fn()) ::
          {:cont, :ok} | {:halt, {:error, term()}}
  defp sync_one_child_dir(child, :ok, sync_dir_fn) do
    case File.lstat(child) do
      {:ok, %File.Stat{type: :directory}} -> sync_nested_child_dir(child, sync_dir_fn)
      _other -> {:cont, :ok}
    end
  end

  @spec sync_nested_child_dir(String.t(), sync_dir_fn()) ::
          {:cont, :ok} | {:halt, {:error, term()}}
  defp sync_nested_child_dir(child, sync_dir_fn) do
    case sync_dir_and_children(child, sync_dir_fn) do
      :ok ->
        {:cont, :ok}

      {:error, {:file_move_failed, _path, {:sync_failed, reason}}} ->
        {:halt, {:error, reason}}
    end
  end

  @spec sync_directory(String.t()) :: :ok | {:error, term()}
  defp sync_directory(path) do
    case :file.open(String.to_charlist(path), [:read, :raw, :directory]) do
      {:ok, fd} ->
        result = :file.sync(fd)
        close_result = :file.close(fd)
        if result == :ok, do: close_result, else: result

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec copy_stream(:file.io_device(), :file.io_device(), :crypto.hash_state(), non_neg_integer()) ::
          {:ok, binary(), non_neg_integer()} | {:error, term()}
  defp copy_stream(src_fd, dst_fd, hash_state, total_bytes) do
    case :file.read(src_fd, @copy_chunk_bytes) do
      {:ok, data} ->
        case :file.write(dst_fd, data) do
          :ok ->
            next_hash = :crypto.hash_update(hash_state, data)
            copy_stream(src_fd, dst_fd, next_hash, total_bytes + byte_size(data))

          {:error, reason} ->
            {:error, reason}
        end

      :eof ->
        {:ok, :crypto.hash_final(hash_state), total_bytes}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec ensure_expected_identity(String.t(), File.Stat.t(), FileIdentity.t()) ::
          :ok | {:error, {:destination_identity_mismatch, String.t()}}
  defp ensure_expected_identity(path, stat, expected_identity) do
    if FileIdentity.from_stat(stat) == expected_identity do
      :ok
    else
      {:error, {:destination_identity_mismatch, path}}
    end
  end

  @spec verify_stat_identity(String.t(), FileIdentity.t()) ::
          :ok | {:error, {:destination_identity_mismatch, String.t()}}
  defp verify_stat_identity(path, expected_identity) do
    if stat_identity(path) == {:ok, expected_identity} do
      :ok
    else
      {:error, {:destination_identity_mismatch, path}}
    end
  end

  @spec apply_mode_if_identity_matches(String.t(), FileIdentity.t(), non_neg_integer()) ::
          :ok | {:error, term()}
  defp apply_mode_if_identity_matches(path, expected_identity, mode) do
    with :ok <- verify_stat_identity(path, expected_identity) do
      apply_mode(path, mode)
    end
  end

  @spec stat_identity(String.t()) :: {:ok, FileIdentity.t()} | :error
  defp stat_identity(path) do
    case File.lstat(path) do
      {:ok, stat} -> {:ok, FileIdentity.from_stat(stat)}
      {:error, _reason} -> :error
    end
  end

  @spec remove_if_identity_matches(String.t(), {:ok, FileIdentity.t()} | :error) :: :ok
  defp remove_if_identity_matches(_path, :error), do: :ok

  defp remove_if_identity_matches(path, {:ok, identity}) do
    if stat_identity(path) == {:ok, identity}, do: _ = File.rm(path)
    :ok
  end

  @spec rmdir_if_identity_matches(String.t(), FileIdentity.t()) :: :ok
  defp rmdir_if_identity_matches(path, identity) do
    if stat_identity(path) == {:ok, identity}, do: _ = File.rmdir(path)
    :ok
  end

  @spec apply_mode(String.t(), non_neg_integer()) :: :ok | {:error, File.posix()}
  defp apply_mode(path, mode) do
    File.chmod(path, Bitwise.band(mode, 0o7777))
  end

  @spec rollback_staged([staged_item()]) :: :ok
  defp rollback_staged([]), do: :ok

  defp rollback_staged(staged) do
    {chmodded_dirs, invalid_dst_dirs} = unlock_rollback_dirs(staged)
    unlink_rollback_entries(staged, chmodded_dirs, invalid_dst_dirs)
    :ok
  end

  @spec verify_all_staged_destinations([staged_item()]) ::
          :ok | {:error, {:destination_changed, String.t(), String.t()}}
  defp verify_all_staged_destinations(staged) do
    staged
    |> Enum.reverse()
    |> Enum.reduce_while(:ok, fn
      {:dir, src, dst, _src_fp, dst_fp, _mode}, :ok ->
        if matches_fingerprint?(dst, dst_fp),
          do: {:cont, :ok},
          else: {:halt, {:error, {:destination_changed, src, dst}}}

      {:entry, src, dst, _src_fp, dst_fp}, :ok ->
        if matches_fingerprint?(dst, dst_fp),
          do: {:cont, :ok},
          else: {:halt, {:error, {:destination_changed, src, dst}}}
    end)
  end

  @spec verify_all_staged_sources([staged_item()]) :: :ok | {:error, move_error()}
  defp verify_all_staged_sources(staged) do
    staged
    |> Enum.reverse()
    |> Enum.reduce_while(:ok, fn item, :ok ->
      src = staged_src(item)

      if matches_fingerprint?(src, staged_src_fp(item)),
        do: {:cont, :ok},
        else: {:halt, {:error, {:file_move_failed, src, :source_changed}}}
    end)
  end

  @spec verify_no_unlisted_source_entries(String.t(), [staged_item()]) ::
          :ok | {:error, move_error()}
  defp verify_no_unlisted_source_entries(scratch_dir, staged) do
    expected_by_dir =
      Enum.reduce(staged, %{scratch_dir => MapSet.new()}, &record_expected_source_entry/2)

    Enum.reduce_while(expected_by_dir, :ok, fn {dir, expected_names}, :ok ->
      case File.ls(dir) do
        {:ok, names} -> check_listed_source_names(dir, names, expected_names)
        {:error, reason} -> {:halt, {:error, {:file_move_failed, dir, reason}}}
      end
    end)
  end

  @spec record_expected_source_entry(
          staged_item(),
          %{optional(String.t()) => MapSet.t(String.t())}
        ) :: %{optional(String.t()) => MapSet.t(String.t())}
  defp record_expected_source_entry({:dir, src, _dst, _src_fp, _dst_fp, _mode}, acc) do
    acc
    |> Map.put_new(src, MapSet.new())
    |> Map.update(
      Path.dirname(src),
      MapSet.new([Path.basename(src)]),
      &MapSet.put(&1, Path.basename(src))
    )
  end

  defp record_expected_source_entry({:entry, src, _dst, _src_fp, _dst_fp}, acc) do
    Map.update(
      acc,
      Path.dirname(src),
      MapSet.new([Path.basename(src)]),
      &MapSet.put(&1, Path.basename(src))
    )
  end

  @spec verify_source_dirs_removable(String.t(), [staged_item()]) :: :ok | {:error, move_error()}
  defp verify_source_dirs_removable(scratch_dir, staged) do
    case File.lstat(scratch_dir) do
      {:ok, %File.Stat{type: :directory, access: :read_write, uid: scratch_uid}} ->
        verify_staged_source_dirs_removable(staged, scratch_uid)

      {:ok, %File.Stat{type: :directory}} ->
        {:error, {:file_move_failed, scratch_dir, :eacces}}

      {:ok, _other} ->
        {:error, {:file_move_failed, scratch_dir, :enotdir}}

      {:error, reason} ->
        {:error, {:file_move_failed, scratch_dir, reason}}
    end
  end

  @spec verify_staged_source_dirs_removable([staged_item()], non_neg_integer() | :undefined) ::
          :ok | {:error, move_error()}
  defp verify_staged_source_dirs_removable(staged, scratch_uid) do
    Enum.reduce_while(staged, :ok, fn
      {:dir, src, _dst, _src_fp, _dst_fp, _mode}, :ok ->
        case File.lstat(src) do
          {:ok, %File.Stat{type: :directory, access: :read_write}} ->
            {:cont, :ok}

          {:ok, %File.Stat{type: :directory, uid: ^scratch_uid}} ->
            {:cont, :ok}

          {:ok, %File.Stat{type: :directory}} ->
            {:halt, {:error, {:file_move_failed, src, :eacces}}}

          {:ok, _other} ->
            {:halt, {:error, {:file_move_failed, src, :source_changed}}}

          {:error, reason} ->
            {:halt, {:error, {:file_move_failed, src, reason}}}
        end

      _entry, :ok ->
        {:cont, :ok}
    end)
  end

  @spec check_listed_source_names(String.t(), [String.t()], MapSet.t(String.t())) ::
          {:cont, :ok} | {:halt, {:error, move_error()}}
  defp check_listed_source_names(dir, names, expected_names) do
    case Enum.find(Enum.sort(names), &(not MapSet.member?(expected_names, &1))) do
      nil -> {:cont, :ok}
      extra -> {:halt, {:error, {:file_move_failed, Path.join(dir, extra), :source_changed}}}
    end
  end

  @spec cleanup_staged_sources([staged_item()], String.t(), String.t(), keyword()) ::
          :ok | {:error, move_error()}
  defp cleanup_staged_sources(staged, scratch_dir, target_dir, opts) do
    with :ok <- verify_all_staged_destinations(staged),
         :ok <- map_source_cleanup_check(verify_all_staged_sources(staged)),
         :ok <- map_source_cleanup_check(verify_no_unlisted_source_entries(scratch_dir, staged)) do
      retire_and_delete_sources(staged, scratch_dir, target_dir, opts)
    end
  end

  @spec map_source_cleanup_check(:ok | {:error, move_error()}) ::
          :ok | {:error, {:cleanup_failed_before_unlink, String.t(), term()}}
  defp map_source_cleanup_check(:ok), do: :ok

  defp map_source_cleanup_check({:error, {:file_move_failed, src, reason}}),
    do: {:error, {:cleanup_failed_before_unlink, src, reason}}

  @spec retire_and_delete_sources([staged_item()], String.t(), String.t(), keyword()) ::
          :ok | {:error, move_error()}
  defp retire_and_delete_sources([], _scratch_dir, _target_dir, _opts), do: :ok

  defp retire_and_delete_sources(staged, scratch_dir, target_dir, opts) do
    parent = Path.dirname(scratch_dir)

    case create_private_retire_dir(parent, 5) do
      {:ok, retire_dir, retire_dir_id} ->
        run_reversible_retirement(
          staged,
          scratch_dir,
          retire_dir,
          retire_dir_id,
          target_dir,
          opts
        )

      {:error, reason} ->
        {:error, {:cleanup_failed_before_unlink, scratch_dir, reason}}
    end
  end

  @spec create_private_retire_dir(String.t(), pos_integer()) ::
          {:ok, String.t(), FileIdentity.t()} | {:error, term()}
  defp create_private_retire_dir(parent, attempts_left) do
    token = Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    retire_dir = Path.join(parent, ".minga-retire-#{token}")

    case File.mkdir(retire_dir) do
      :ok ->
        finish_private_retire_dir(retire_dir)

      {:error, :eexist} when attempts_left > 1 ->
        create_private_retire_dir(parent, attempts_left - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec finish_private_retire_dir(String.t()) ::
          {:ok, String.t(), FileIdentity.t()} | {:error, term()}
  defp finish_private_retire_dir(retire_dir) do
    case File.lstat(retire_dir) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        retire_dir_id = FileIdentity.from_stat(stat)

        case File.chmod(retire_dir, 0o700) do
          :ok ->
            {:ok, retire_dir, retire_dir_id}

          {:error, reason} ->
            rmdir_if_identity_matches(retire_dir, retire_dir_id)
            {:error, reason}
        end

      {:ok, _other} ->
        {:error, {:destination_identity_mismatch, retire_dir}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec run_reversible_retirement(
          [staged_item()],
          String.t(),
          String.t(),
          FileIdentity.t(),
          String.t(),
          keyword()
        ) :: :ok | {:error, move_error()}
  defp run_reversible_retirement(
         staged,
         scratch_dir,
         retire_dir,
         retire_dir_id,
         target_dir,
         opts
       ) do
    hook_fn = Keyword.get(opts, :retirement_hook_fn)

    top_level =
      staged
      |> Enum.filter(&(Path.dirname(staged_src(&1)) == scratch_dir))
      |> Enum.sort_by(&staged_src/1)

    case retire_top_level_entries(top_level, staged, retire_dir, []) do
      {:ok, retired} ->
        if is_function(hook_fn, 2), do: hook_fn.(:after_retire, retire_dir)

        finalize_retirement(
          staged,
          scratch_dir,
          retire_dir,
          retire_dir_id,
          retired,
          target_dir,
          opts
        )

      {:error, failure, retired} ->
        restore_after_failed_retirement(retired, retire_dir, retire_dir_id, target_dir, failure)
    end
  end

  @spec retire_top_level_entries(
          [staged_item()],
          [staged_item()],
          String.t(),
          [{String.t(), String.t(), entry_fingerprint()}]
        ) ::
          {:ok, [{String.t(), String.t(), entry_fingerprint()}]}
          | {:error, term(), [{String.t(), String.t(), entry_fingerprint()}]}
  defp retire_top_level_entries([], _staged, _retire_dir, retired), do: {:ok, retired}

  defp retire_top_level_entries([top_item | rest], staged, retire_dir, retired) do
    top_src = staged_src(top_item)
    retired_path = Path.join(retire_dir, Path.basename(top_src))
    subtree = Enum.filter(staged, &inside_subtree?(staged_src(&1), top_src))

    with :ok <- verify_subtree_for_retirement(subtree),
         :ok <- rename_retired_top_level(top_item, top_src, retired_path) do
      entry = {top_src, retired_path, staged_src_fp(top_item)}
      retire_top_level_entries(rest, staged, retire_dir, [entry | retired])
    else
      {:error, reason} -> {:error, reason, retired}
    end
  end

  @spec rename_retired_top_level(staged_item(), String.t(), String.t()) :: :ok | {:error, term()}
  defp rename_retired_top_level({:dir, _src, _dst, _src_fp, _dst_fp, mode}, top_src, retired_path) do
    case File.chmod(top_src, 0o700) do
      :ok ->
        case File.rename(top_src, retired_path) do
          :ok ->
            :ok

          {:error, reason} ->
            _ = apply_mode(top_src, mode)
            {:error, {:cleanup_failed_before_unlink, top_src, reason}}
        end

      {:error, reason} ->
        {:error, {:cleanup_failed_before_unlink, top_src, reason}}
    end
  end

  defp rename_retired_top_level(_entry, top_src, retired_path) do
    rename_if_absent(top_src, retired_path)
  end

  @spec inside_subtree?(String.t(), String.t()) :: boolean()
  defp inside_subtree?(path, root) do
    path == root or String.starts_with?(path, root <> "/")
  end

  @spec verify_subtree_for_retirement([staged_item()]) :: :ok | {:error, term()}
  defp verify_subtree_for_retirement(subtree) do
    Enum.reduce_while(subtree, :ok, fn item, :ok ->
      verify_one_for_retirement(item)
    end)
  end

  @spec verify_one_for_retirement(staged_item()) :: {:cont, :ok} | {:halt, {:error, term()}}
  defp verify_one_for_retirement({:entry, src, dst, src_fp, dst_fp}) do
    verify_pair_for_retirement(src, dst, src_fp, dst_fp)
  end

  defp verify_one_for_retirement({:dir, src, dst, src_fp, dst_fp, _mode}) do
    verify_pair_for_retirement(src, dst, src_fp, dst_fp)
  end

  @spec verify_pair_for_retirement(
          String.t(),
          String.t(),
          entry_fingerprint(),
          entry_fingerprint()
        ) ::
          {:cont, :ok} | {:halt, {:error, term()}}
  defp verify_pair_for_retirement(src, dst, src_fp, dst_fp) do
    cond do
      not matches_fingerprint?(dst, dst_fp) ->
        {:halt, {:error, {:destination_changed, src, dst}}}

      not matches_fingerprint?(src, src_fp) ->
        {:halt, {:error, {:cleanup_failed_before_unlink, src, :source_changed}}}

      true ->
        {:cont, :ok}
    end
  end

  @spec rename_if_absent(String.t(), String.t()) :: :ok | {:error, term()}
  defp rename_if_absent(src, dst) do
    case File.rename(src, dst) do
      :ok -> :ok
      {:error, reason} -> {:error, {:cleanup_failed_before_unlink, src, reason}}
    end
  end

  @spec finalize_retirement(
          [staged_item()],
          String.t(),
          String.t(),
          FileIdentity.t(),
          [{String.t(), String.t(), entry_fingerprint()}],
          String.t(),
          keyword()
        ) :: :ok | {:error, move_error()}
  defp finalize_retirement(
         staged,
         scratch_dir,
         retire_dir,
         retire_dir_id,
         retired,
         target_dir,
         opts
       ) do
    case File.ls(scratch_dir) do
      {:ok, []} ->
        delete_retired_entries(
          staged,
          scratch_dir,
          retire_dir,
          retire_dir_id,
          retired,
          target_dir,
          opts
        )

      {:ok, [extra | _]} ->
        failure = {:cleanup_failed_before_unlink, Path.join(scratch_dir, extra), :source_changed}
        restore_after_failed_retirement(retired, retire_dir, retire_dir_id, target_dir, failure)

      {:error, :enoent} ->
        delete_retired_entries(
          staged,
          scratch_dir,
          retire_dir,
          retire_dir_id,
          retired,
          target_dir,
          opts
        )

      {:error, reason} ->
        failure = {:cleanup_failed_before_unlink, scratch_dir, reason}
        restore_after_failed_retirement(retired, retire_dir, retire_dir_id, target_dir, failure)
    end
  end

  @spec restore_after_failed_retirement(
          [{String.t(), String.t(), entry_fingerprint()}],
          String.t(),
          FileIdentity.t(),
          String.t(),
          term()
        ) :: {:error, move_error()}
  defp restore_after_failed_retirement(retired, retire_dir, retire_dir_id, target_dir, failure) do
    unrestored =
      Enum.reduce(retired, [], fn {_top_src, retired_path, _fp} = entry, acc ->
        case restore_retired_entry(entry) do
          :ok -> acc
          :error -> [retired_path | acc]
        end
      end)

    remaining = remaining_retire_paths(retire_dir, unrestored)

    case remaining do
      [] ->
        rmdir_if_identity_matches(retire_dir, retire_dir_id)
        {:error, failure}

      paths ->
        {:error, {:incomplete_transfer, target_dir, paths}}
    end
  end

  @spec remaining_retire_paths(String.t(), [String.t()]) :: [String.t()]
  defp remaining_retire_paths(retire_dir, retained) do
    case File.ls(retire_dir) do
      {:ok, []} ->
        retained |> Enum.uniq() |> Enum.sort()

      {:ok, names} ->
        names
        |> Enum.map(&Path.join(retire_dir, &1))
        |> Enum.concat(retained)
        |> Enum.uniq()
        |> Enum.sort()

      {:error, :enoent} ->
        retained |> Enum.uniq() |> Enum.sort()

      {:error, _reason} ->
        [retire_dir | retained] |> Enum.uniq() |> Enum.sort()
    end
  end

  @spec require_fingerprint(String.t(), entry_fingerprint()) :: :ok | :error
  defp require_fingerprint(path, fp) do
    if matches_fingerprint?(path, fp), do: :ok, else: :error
  end

  @spec restore_retired_entry({String.t(), String.t(), entry_fingerprint()}) :: :ok | :error
  defp restore_retired_entry({top_src, retired_path, {:regular, id, _size, _sha} = fp}) do
    with :ok <- require_fingerprint(retired_path, fp),
         :ok <- File.ln(retired_path, top_src),
         :ok <- verify_stat_identity(top_src, id),
         :ok <- File.rm(retired_path) do
      :ok
    else
      _failed -> :error
    end
  end

  defp restore_retired_entry({top_src, retired_path, {:symlink, _id, target} = fp}) do
    with :ok <- require_fingerprint(retired_path, fp),
         :ok <- File.ln_s(target, top_src),
         {:ok, %File.Stat{type: :symlink}} <- File.lstat(top_src),
         {:ok, ^target} <- File.read_link(top_src),
         :ok <- File.rm(retired_path) do
      :ok
    else
      _failed -> :error
    end
  end

  defp restore_retired_entry({top_src, retired_path, {:dir, id, mode} = fp}) do
    with :ok <- require_fingerprint(retired_path, fp),
         :ok <- restore_directory_noreplace(retired_path, top_src, id, mode) do
      :ok
    else
      _failed ->
        _ = apply_mode_if_identity_matches(retired_path, id, mode)
        :error
    end
  end

  @spec restore_directory_noreplace(String.t(), String.t(), FileIdentity.t(), non_neg_integer()) ::
          :ok | :error
  defp restore_directory_noreplace(retired_dir, dst_dir, retired_id, mode) do
    with :ok <- File.mkdir(dst_dir),
         {:ok, %File.Stat{type: :directory} = dst_stat} <- File.lstat(dst_dir),
         dst_id = FileIdentity.from_stat(dst_stat),
         :ok <- restrict_new_dir(dst_dir, dst_id),
         :ok <- restore_dir_contents(retired_dir, dst_dir),
         :ok <- apply_mode_if_identity_matches(dst_dir, dst_id, mode),
         :ok <- verify_stat_identity(retired_dir, retired_id),
         :ok <- File.rmdir(retired_dir) do
      :ok
    else
      _failed ->
        _ = apply_mode_if_identity_matches(retired_dir, retired_id, mode)
        :error
    end
  end

  @spec restore_dir_contents(String.t(), String.t()) :: :ok | :error
  defp restore_dir_contents(src_dir, dst_dir) do
    case File.ls(src_dir) do
      {:ok, names} -> restore_named_children(Enum.sort(names), src_dir, dst_dir)
      {:error, _reason} -> :error
    end
  end

  @spec restore_named_children([String.t()], String.t(), String.t()) :: :ok | :error
  defp restore_named_children(names, src_dir, dst_dir) do
    Enum.reduce_while(names, :ok, fn name, :ok ->
      case restore_one_child(Path.join(src_dir, name), Path.join(dst_dir, name)) do
        :ok -> {:cont, :ok}
        :error -> {:halt, :error}
      end
    end)
  end

  @spec restore_one_child(String.t(), String.t()) :: :ok | :error
  defp restore_one_child(src, dst) do
    case File.lstat(src) do
      {:ok, %File.Stat{type: :directory, mode: mode} = stat} ->
        restore_child_dir(src, dst, FileIdentity.from_stat(stat), mode)

      {:ok, %File.Stat{type: :symlink}} ->
        restore_child_symlink(src, dst)

      {:ok, %File.Stat{type: :regular} = stat} ->
        restore_child_regular(src, dst, FileIdentity.from_stat(stat))

      _other ->
        :error
    end
  end

  @spec restore_child_dir(String.t(), String.t(), FileIdentity.t(), non_neg_integer()) ::
          :ok | :error
  defp restore_child_dir(src, dst, src_id, mode) do
    case File.chmod(src, 0o700) do
      :ok -> restore_directory_noreplace(src, dst, src_id, mode)
      {:error, _reason} -> :error
    end
  end

  @spec restore_child_regular(String.t(), String.t(), FileIdentity.t()) :: :ok | :error
  defp restore_child_regular(src, dst, src_id) do
    with :ok <- File.ln(src, dst),
         :ok <- verify_stat_identity(dst, src_id),
         :ok <- File.rm(src) do
      :ok
    else
      _failed -> :error
    end
  end

  @spec restore_child_symlink(String.t(), String.t()) :: :ok | :error
  defp restore_child_symlink(src, dst) do
    with {:ok, target} <- File.read_link(src),
         :ok <- File.ln_s(target, dst),
         {:ok, %File.Stat{type: :symlink}} <- File.lstat(dst),
         {:ok, ^target} <- File.read_link(dst),
         :ok <- File.rm(src) do
      :ok
    else
      _failed -> :error
    end
  end

  @spec delete_retired_entries(
          [staged_item()],
          String.t(),
          String.t(),
          FileIdentity.t(),
          [{String.t(), String.t(), entry_fingerprint()}],
          String.t(),
          keyword()
        ) :: :ok | {:error, move_error()}
  defp delete_retired_entries(
         staged,
         scratch_dir,
         retire_dir,
         retire_dir_id,
         retired,
         target_dir,
         opts
       ) do
    hook_fn = Keyword.get(opts, :retirement_hook_fn)
    rm_fn = Keyword.get(opts, :retire_rm_fn, &File.rm/1)
    if is_function(hook_fn, 2), do: hook_fn.(:before_delete_retired, retire_dir)

    retired_items =
      Enum.map(staged, fn
        {:entry, src, dst, src_fp, dst_fp} ->
          {:entry, rebase_path(src, scratch_dir, retire_dir), dst, src_fp, dst_fp}

        {:dir, src, dst, src_fp, dst_fp, mode} ->
          {:dir, rebase_path(src, scratch_dir, retire_dir), dst, src_fp, dst_fp, mode}
      end)

    case verify_retired_items_before_delete(retired_items, retire_dir, scratch_dir) do
      :ok ->
        unlink_and_finish_retire_dir(retired_items, retire_dir, retire_dir_id, target_dir, rm_fn)

      {:error, failure} ->
        restore_after_failed_retirement(retired, retire_dir, retire_dir_id, target_dir, failure)
    end
  end

  @spec verify_retired_items_before_delete([staged_item()], String.t(), String.t()) ::
          :ok | {:error, term()}
  defp verify_retired_items_before_delete(retired_items, retire_dir, scratch_dir) do
    case verify_subtree_for_retirement(retired_items) do
      :ok ->
        :ok

      {:error, {:destination_changed, retired_src, dst}} ->
        {:error, {:destination_changed, rebase_path(retired_src, retire_dir, scratch_dir), dst}}

      {:error, {:cleanup_failed_before_unlink, retired_src, reason}} ->
        {:error,
         {:cleanup_failed_before_unlink, rebase_path(retired_src, retire_dir, scratch_dir),
          reason}}
    end
  end

  @spec unlink_and_finish_retire_dir(
          [staged_item()],
          String.t(),
          FileIdentity.t(),
          String.t(),
          (String.t() -> :ok | {:error, term()})
        ) :: :ok
  defp unlink_and_finish_retire_dir(retired_items, retire_dir, retire_dir_id, target_dir, rm_fn) do
    chmodded_dirs = unlock_matching_source_dirs(retired_items)
    retained = unlink_retired_items(retired_items, chmodded_dirs, rm_fn)

    case remaining_retire_paths(retire_dir, retained) do
      [] ->
        rmdir_if_identity_matches(retire_dir, retire_dir_id)
        :ok

      paths ->
        # Every destination copy was verified and the chat already moved; keep leftovers for manual cleanup.
        Minga.Log.warning(
          :agent,
          "[ProjectMove] scratch cleanup left retired entries after moving to #{target_dir}: #{Enum.join(paths, ", ")}"
        )

        :ok
    end
  end

  @spec unlink_retired_items(
          [staged_item()],
          MapSet.t(String.t()),
          (String.t() -> :ok | {:error, term()})
        ) :: [String.t()]
  defp unlink_retired_items(retired_items, chmodded_dirs, rm_fn) do
    Enum.reduce(retired_items, [], &unlink_one_retired_item(&1, &2, chmodded_dirs, rm_fn))
  end

  @spec unlink_one_retired_item(
          staged_item(),
          [String.t()],
          MapSet.t(String.t()),
          (String.t() -> :ok | {:error, term()})
        ) :: [String.t()]
  defp unlink_one_retired_item(
         {:entry, retired_src, dst, src_fp, dst_fp},
         retained,
         _chmodded_dirs,
         rm_fn
       ) do
    if matches_fingerprint?(dst, dst_fp) and matches_fingerprint?(retired_src, src_fp) do
      case rm_fn.(retired_src) do
        :ok -> retained
        {:error, _reason} -> [retired_src | retained]
      end
    else
      [retired_src | retained]
    end
  end

  defp unlink_one_retired_item(
         {:dir, retired_src, dst, src_fp, dst_fp, mode},
         retained,
         chmodded_dirs,
         _rm_fn
       ) do
    if MapSet.member?(chmodded_dirs, retired_src) and
         matches_fingerprint?(dst, dst_fp) and
         matches_fingerprint?(retired_src, src_fp) do
      case File.rmdir(retired_src) do
        :ok ->
          retained

        {:error, _preserved} ->
          _ = apply_mode(retired_src, mode)
          [retired_src | retained]
      end
    else
      [retired_src | retained]
    end
  end

  @spec staged_src(staged_item()) :: String.t()
  defp staged_src({:entry, src, _dst, _src_fp, _dst_fp}), do: src
  defp staged_src({:dir, src, _dst, _src_fp, _dst_fp, _mode}), do: src

  @spec staged_src_fp(staged_item()) :: entry_fingerprint()
  defp staged_src_fp({:entry, _src, _dst, src_fp, _dst_fp}), do: src_fp
  defp staged_src_fp({:dir, _src, _dst, src_fp, _dst_fp, _mode}), do: src_fp

  @spec unlock_rollback_dirs([staged_item()]) :: {MapSet.t(String.t()), MapSet.t(String.t())}
  defp unlock_rollback_dirs(staged) do
    staged
    |> Enum.reverse()
    |> Enum.reduce({MapSet.new(), MapSet.new()}, fn
      {:dir, _src, dst, _src_fp, dst_fp, _mode}, {chmodded, invalid} ->
        if MapSet.member?(invalid, Path.dirname(dst)) or not matches_fingerprint?(dst, dst_fp) do
          {chmodded, MapSet.put(invalid, dst)}
        else
          _ = File.chmod(dst, 0o700)
          {MapSet.put(chmodded, dst), invalid}
        end

      _entry, acc ->
        acc
    end)
  end

  @spec unlink_rollback_entries([staged_item()], MapSet.t(String.t()), MapSet.t(String.t())) ::
          :ok
  defp unlink_rollback_entries(staged, chmodded_dirs, invalid_dst_dirs) do
    Enum.each(staged, fn
      {:entry, _src, dst, _src_fp, dst_fp} ->
        if not MapSet.member?(invalid_dst_dirs, Path.dirname(dst)) and
             matches_fingerprint?(dst, dst_fp) do
          _ = File.rm(dst)
        end

      {:dir, _src, dst, _src_fp, dst_fp, mode} ->
        if not MapSet.member?(invalid_dst_dirs, dst) do
          remove_unlocked_dir(dst, dst_fp, mode, chmodded_dirs)
        end
    end)
  end

  @spec unlock_matching_source_dirs([staged_item()]) :: MapSet.t(String.t())
  defp unlock_matching_source_dirs(staged) do
    staged
    |> Enum.reverse()
    |> Enum.reduce(MapSet.new(), fn
      {:dir, src, _dst, src_fp, _dst_fp, _mode}, chmodded ->
        if matches_fingerprint?(src, src_fp) and File.chmod(src, 0o700) == :ok do
          MapSet.put(chmodded, src)
        else
          chmodded
        end

      _entry, acc ->
        acc
    end)
  end

  @spec remove_unlocked_dir(
          String.t(),
          entry_fingerprint(),
          non_neg_integer(),
          MapSet.t(String.t())
        ) :: :ok
  defp remove_unlocked_dir(path, fp, mode, chmodded_dirs) do
    if MapSet.member?(chmodded_dirs, path) and matches_fingerprint?(path, fp) do
      case File.rmdir(path) do
        :ok -> :ok
        {:error, _preserved} -> _ = apply_mode(path, mode)
      end
    end

    :ok
  end

  @spec matches_fingerprint?(String.t(), entry_fingerprint()) :: boolean()
  defp matches_fingerprint?(path, {:regular, identity, size, sha}) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: ^size} = stat} ->
        FileIdentity.from_stat(stat) == identity and sha256_file(path) == {:ok, sha}

      _changed_or_missing ->
        false
    end
  end

  defp matches_fingerprint?(path, {:symlink, identity, target}) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink} = stat} ->
        FileIdentity.from_stat(stat) == identity and File.read_link(path) == {:ok, target}

      _changed_or_missing ->
        false
    end
  end

  defp matches_fingerprint?(path, {:dir, identity, _mode}) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        FileIdentity.from_stat(stat) == identity

      _changed_or_missing ->
        false
    end
  end

  @spec sha256_file(String.t()) :: {:ok, binary()} | {:error, term()}
  defp sha256_file(path) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, fd} ->
        try do
          hash_stream(fd, :crypto.hash_init(:sha256))
        after
          _ = :file.close(fd)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec hash_stream(:file.io_device(), :crypto.hash_state()) :: {:ok, binary()} | {:error, term()}
  defp hash_stream(fd, hash_state) do
    case :file.read(fd, @copy_chunk_bytes) do
      {:ok, data} -> hash_stream(fd, :crypto.hash_update(hash_state, data))
      :eof -> {:ok, :crypto.hash_final(hash_state)}
      {:error, reason} -> {:error, reason}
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
end
