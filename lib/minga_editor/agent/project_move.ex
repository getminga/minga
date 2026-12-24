defmodule MingaEditor.Agent.ProjectMove do
  @moduledoc """
  Moves an idle, writable agent conversation into a new or existing project folder in place, and creates new projects via `:project_new`.

  Shared by the `SPC m p` (`:agent_move_to_project`) prompt, the `:project_new` command, and the approval-gated `move_to_project` builtin tool so target validation (`MingaAgent.WorkingFolder.validate_move_target/1`), `mkdir_p` + `git init`, scratch collision checking, unreviewed-diff guarding, and editor project activation live in one place.

  All filesystem I/O, `git init`, and `Session.change_working_folder/2` calls run inside supervised tasks under `Minga.Eval.TaskSupervisor` and deliver `{:project_move_event, event}` messages back to `MingaEditor`, keeping the Editor mailbox non-blocking.
  """

  alias Minga.Buffer
  alias Minga.Buffer.TaskReject
  alias Minga.Core.FileIdentity
  alias Minga.Project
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

  @typedoc "Where a move request originated."
  @type origin :: :prompt | :tool

  @typedoc "Outcome of preparing or moving a scratch folder's contents."
  @type move_error ::
          WorkingFolder.move_target_error()
          | :session_busy
          | :read_only
          | :no_session
          | {:unreviewed_edits, String.t()}
          | {:collision, String.t()}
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

  @typedoc "Editor review snapshot passed to off-editor eligibility and commit checks."
  @type review_context :: %{
          displayed_pending?: boolean(),
          buffers: [pid()],
          events_registry: Minga.Events.registry(),
          acquire_opts: keyword()
        }

  @typedoc "Message payload delivered from supervised tasks back to `MingaEditor`."
  @type event ::
          {:open_checked, String.t(), pid(), {:ok, WorkingFolder.t()} | {:error, move_error()}}
          | {:prepared, String.t(), pid(), String.t(), origin(), prepare_result()}
          | {:moved, String.t(), String.t(), origin(), execute_result()}
          | {:project_created, create_result()}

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
  @spec submit_target(EditorState.t(), String.t()) :: EditorState.t()
  def submit_target(state, input) when is_binary(input) do
    case active_local_session(state) do
      nil ->
        NoticeWorkflow.publish(state, format_error(:no_session))

      {session_id, session} ->
        if conversation_busy?(state, session_id) do
          NoticeWorkflow.publish(state, @busy_message)
        else
          start_prepare(state, session_id, session, input, :prompt)
        end
    end
  end

  @doc "Starts creating a new project directory asynchronously from `:project_new`."
  @spec start_create_project(EditorState.t(), String.t()) :: EditorState.t()
  def start_create_project(state, input) when is_binary(input) do
    editor = self()

    work = fn ->
      result = create_project_io(input)
      send(editor, {:project_move_event, {:project_created, result}})
    end

    start_task(state, work, "Could not start project creation.")
  end

  @doc "Completes a move asynchronously after the user answers the single `y/n` confirmation for non-empty scratch files."
  @spec confirm_scratch_move(EditorState.t(), pending_target(), boolean()) :: EditorState.t()
  def confirm_scratch_move(state, pending, move_files?) when is_boolean(move_files?) do
    cond do
      not prepared_origin_current?(state, pending.session_id, pending.session, pending.origin) ->
        state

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
  def receive_event(state, {:open_checked, session_id, session, result}) do
    case {active_local_session(state), result} do
      {{^session_id, ^session}, {:ok, source}} ->
        open_prompt_if_still_eligible(state, session_id, source)

      {{^session_id, ^session}, {:error, reason}} ->
        state
        |> NoticeWorkflow.publish(format_error(reason))
        |> MingaEditor.schedule_render(16)

      _stale ->
        state
    end
  end

  def receive_event(state, {:prepared, session_id, session, input, origin, result}) do
    if prepared_origin_current?(state, session_id, session, origin) do
      apply_prepared_result(state, session_id, session, input, origin, result)
    else
      state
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

      {:error, reason} ->
        state
        |> NoticeWorkflow.publish(format_error(reason))
        |> MingaEditor.schedule_render(16)
    end
  end

  def receive_event(state, {:project_created, {:ok, canonical, true}}) do
    state
    |> close_new_project_modal()
    |> register_and_activate_project(canonical)
    |> NoticeWorkflow.publish("Created project: #{Project.collapse_home(canonical)}")
    |> MingaEditor.schedule_render(16)
  end

  def receive_event(state, {:project_created, {:ok, canonical, false}}) do
    state
    |> close_new_project_modal()
    |> register_and_activate_project(canonical)
    |> NoticeWorkflow.publish("Activated project: #{Project.collapse_home(canonical)}")
    |> MingaEditor.schedule_render(16)
  end

  def receive_event(state, {:project_created, {:error, reason}}) do
    message = format_error(reason)

    case new_project_modal(state) do
      %NewProjectPayload{} = payload ->
        ModalWorkflow.transition(state, {:new_project, NewProjectPayload.fail(payload, message)})

      nil ->
        NoticeWorkflow.publish(state, message)
    end
  end

  @spec apply_prepared_result(
          EditorState.t(),
          String.t(),
          pid(),
          String.t(),
          origin(),
          prepare_result()
        ) :: EditorState.t()
  defp apply_prepared_result(state, session_id, session, input, origin, result) do
    case result do
      {:ready, source, target} ->
        cond do
          conversation_busy?(state, session_id) ->
            handle_busy_move(state, session_id, elem(target, 1), origin)

          unreviewed_edits?(state, session_id) ->
            state
            |> NoticeWorkflow.publish(unreviewed_message(project_label(source)))
            |> MingaEditor.schedule_render(16)

          true ->
            start_execute(state, session_id, session, source, target, false, origin)
        end

      {:prompt_scratch_confirm, pending} ->
        cond do
          conversation_busy?(state, session_id) ->
            handle_busy_move(state, session_id, elem(pending.target, 1), origin)

          unreviewed_edits?(state, session_id) ->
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

      {:error, :session_busy} ->
        handle_busy_move(state, session_id, input, origin)

      {:error, reason} ->
        state
        |> NoticeWorkflow.publish(format_error(reason))
        |> MingaEditor.schedule_render(16)
    end
  end

  @spec close_new_project_modal(EditorState.t()) :: EditorState.t()
  defp close_new_project_modal(state) do
    case new_project_modal(state) do
      %NewProjectPayload{} -> ModalWorkflow.close(state)
      nil -> state
    end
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

  Checks turn activity and task-scoped review state before creating directories and re-checks with a refreshed editor review snapshot before calling `Session.change_working_folder/2`. Missing directories are created with `File.mkdir/1` and only empty directories created by this call (verified by `FileIdentity`) are removed with `File.rmdir/1` if a check or folder change refuses before commit. Always calls `Session.change_working_folder/2` BEFORE moving or deleting scratch files, and never cleans up the target directory once `Session.change_working_folder/2` succeeds.
  """
  @spec execute_move_io(
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          boolean(),
          keyword()
        ) :: execute_result()
  def execute_move_io(session, source, target, move_files?, opts \\ []) do
    with :ok <- ensure_move_eligible_for_commit(session, source, opts),
         :ok <- preflight_scratch_collision(source, target, move_files?),
         {:ok, canonical, created?} <-
           prepare_target_and_commit(session, source, target, opts) do
      finalize_after_commit(source, canonical, created?, move_files?)
    end
  end

  @doc """
  Creates the target directory with `git init` when `target` is `{:create, path}`, or returns `{:ok, path, false}` when it already exists.
  """
  @spec ensure_project_dir(WorkingFolder.move_target()) :: create_result()
  def ensure_project_dir({:existing, canonical}), do: {:ok, canonical, false}

  def ensure_project_dir({:create, path}) do
    with {:ok, created_dirs} <- create_missing_dirs(path) do
      case git_init(path) do
        :ok ->
          {:ok, resolve_canonical_dir(path), created_dirs != []}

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
      result = check_open_eligibility(session_id, session, review_context)
      send(editor, {:project_move_event, {:open_checked, session_id, session, result}})
    end

    start_task(state, work, "Could not start move-to-project check.")
  end

  @spec start_prepare(EditorState.t(), String.t(), pid(), String.t(), origin()) :: EditorState.t()
  defp start_prepare(state, session_id, session, input, origin) do
    editor = self()
    review_context = capture_review_context(state, session_id)

    work = fn ->
      result = prepare_move(session_id, session, input, origin, review_context)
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
    review_context = capture_review_context(state, session_id)
    refresh_review_context = editor_refresh_fn(editor, session_id)

    work = fn ->
      result =
        execute_move_io(session, source, target, move_files?,
          session_id: session_id,
          review_context: review_context,
          refresh_review_context: refresh_review_context
        )

      send(editor, {:project_move_event, {:moved, session_id, target_path, origin, result}})
    end

    start_task(state, work, "Could not start move to project.")
  end

  @spec editor_refresh_fn(pid(), String.t()) ::
          (-> {:ok, review_context()} | {:error, :no_session | :refresh_failed}) | nil
  defp editor_refresh_fn(editor, session_id) do
    if match?({MingaEditor, :init, 1}, Process.get(:"$initial_call")) do
      fn ->
        try do
          {:ok, GenServer.call(editor, {:project_move_review_context, session_id})}
        catch
          :exit, :noproc -> {:error, :no_session}
          :exit, {:noproc, _reason} -> {:error, :no_session}
          :exit, _reason -> {:error, :refresh_failed}
        end
      end
    end
  end

  @spec start_task(EditorState.t(), (-> term()), String.t()) :: EditorState.t()
  defp start_task(state, work, failure_message) do
    case Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, work) do
      {:ok, _worker} ->
        state

      {:error, _reason} ->
        case new_project_modal(state) do
          %NewProjectPayload{} = payload ->
            ModalWorkflow.transition(
              state,
              {:new_project, NewProjectPayload.fail(payload, failure_message)}
            )

          nil ->
            NoticeWorkflow.publish(state, failure_message)
        end
    end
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

  @spec ensure_session_idle(pid()) :: :ok | {:error, :session_busy | :no_session}
  defp ensure_session_idle(session) do
    if Session.active?(session), do: {:error, :session_busy}, else: :ok
  catch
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
    :exit, _reason -> {:error, :no_session}
  end

  @spec ensure_move_eligible_for_commit(pid(), WorkingFolder.t(), keyword()) ::
          :ok | {:error, move_error()}
  defp ensure_move_eligible_for_commit(session, source, opts) do
    with :ok <- ensure_session_idle(session),
         :ok <- ensure_source_matches(session, source) do
      case {Keyword.get(opts, :session_id), Keyword.get(opts, :review_context)} do
        {session_id, %{} = review_context} when is_binary(session_id) ->
          ensure_no_unreviewed_edits(session_id, source, review_context)

        _no_review_context ->
          :ok
      end
    end
  end

  @spec ensure_source_matches(pid(), WorkingFolder.t()) :: :ok | {:error, move_error()}
  defp ensure_source_matches(session, source) do
    case fetch_movable_folder(session) do
      {:ok, ^source} -> :ok
      {:ok, _changed} -> {:error, :invalid_folder}
      {:error, _reason} = error -> error
    end
  end

  @spec capture_review_context(EditorState.t(), String.t()) :: review_context()
  defp capture_review_context(state, session_id) do
    %{
      displayed_pending?: TaskReviewWorkflow.pending_for_task?(state.workspace, session_id),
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
          :ok | {:error, {:unreviewed_edits, String.t()}}
  defp ensure_no_unreviewed_edits(session_id, source, review_context) do
    if review_context.displayed_pending? or
         task_has_pending_inventory?(session_id, source, review_context) do
      {:error, {:unreviewed_edits, project_label(source)}}
    else
      :ok
    end
  end

  @spec task_has_pending_inventory?(String.t(), WorkingFolder.t(), review_context()) :: boolean()
  defp task_has_pending_inventory?(session_id, source, review_context) do
    opts = [
      events_registry: review_context.events_registry,
      acquire_opts: review_context.acquire_opts
    ]

    # Check open buffers before scanning persisted swap records so a buffer that saves and closes
    # right before its open check returns :noproc is still found in the subsequent swap scan.
    scope_blocks?(session_id, review_context.buffers, opts) or
      scope_blocks?(session_id, source_index_files(source, review_context.acquire_opts), opts)
  end

  @spec scope_blocks?(String.t(), [TaskReject.target()], [TaskReject.option()]) :: boolean()
  defp scope_blocks?(_session_id, [], _opts), do: false

  defp scope_blocks?(session_id, targets, opts) do
    scope = TaskReject.scope({:minga, session_id}, targets, opts)
    scope.changes > 0 or Enum.any?(scope.entries, &unavailable_entry_blocks?/1)
  end

  @spec unavailable_entry_blocks?(TaskReject.entry()) :: boolean()
  defp unavailable_entry_blocks?({:unavailable, {nil, {:error, {:buffer_unavailable, :noproc}}}}),
    do: false

  defp unavailable_entry_blocks?(
         {:unavailable, {nil, {:error, {:buffer_unavailable, {:noproc, _reason}}}}}
       ),
       do: false

  defp unavailable_entry_blocks?({:unavailable, _reason}), do: true
  defp unavailable_entry_blocks?(_offer), do: false

  @spec source_index_files(WorkingFolder.t(), keyword()) :: [String.t()]
  defp source_index_files(source, acquire_opts) do
    case source_scope(source) do
      nil ->
        []

      scope ->
        case persisted_swap_opts(acquire_opts) do
          {:ok, swap_opts} ->
            Recovery.unreviewed_files(Keyword.put(swap_opts, :scope, scope))

          :disabled ->
            []
        end
    end
  end

  @spec source_scope(WorkingFolder.t()) :: Recovery.scope() | nil
  defp source_scope({kind, root}) when kind in [:project, :folder] do
    roots = ReviewIndex.project_roots(root)
    {:any, Enum.map(roots, &{:project, &1})}
  end

  defp source_scope({:scratch, dir}), do: {:project, dir}
  defp source_scope(_other), do: nil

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

  @spec prepare_target_and_commit(
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          keyword()
        ) :: {:ok, String.t(), boolean()} | {:error, move_error()}
  defp prepare_target_and_commit(session, source, {:existing, canonical}, opts) do
    new_folder = WorkingFolder.at(canonical)

    with :ok <- ensure_movable_destination(new_folder),
         {:ok, refreshed_opts} <- refresh_opts(opts, source),
         :ok <- ensure_move_eligible_for_commit(session, source, refreshed_opts),
         :ok <- call_change_working_folder(session, new_folder) do
      {:ok, canonical, false}
    end
  end

  defp prepare_target_and_commit(session, source, {:create, path}, opts) do
    dot_git_existed? = File.exists?(Path.join(path, ".git"))

    with {:ok, created_dirs} <- create_missing_dirs(path),
         {:ok, canonical, git_initialized?} <-
           initialize_created_target(session, source, path, created_dirs, dot_git_existed?, opts) do
      commit_created_target(
        session,
        source,
        canonical,
        path,
        created_dirs,
        git_initialized?,
        opts
      )
    end
  end

  @spec initialize_created_target(
          pid(),
          WorkingFolder.t(),
          String.t(),
          [created_dir()],
          boolean(),
          keyword()
        ) :: {:ok, String.t(), boolean()} | {:error, move_error()}
  defp initialize_created_target(session, source, path, created_dirs, dot_git_existed?, opts) do
    with {:ok, refreshed_opts} <- refresh_opts(opts, source),
         :ok <- ensure_move_eligible_for_commit(session, source, refreshed_opts),
         :ok <- git_init(path) do
      {:ok, resolve_canonical_dir(path), not dot_git_existed?}
    else
      {:error, _reason} = error ->
        cleanup_created_dirs(created_dirs)
        error
    end
  end

  @spec commit_created_target(
          pid(),
          WorkingFolder.t(),
          String.t(),
          String.t(),
          [created_dir()],
          boolean(),
          keyword()
        ) :: {:ok, String.t(), boolean()} | {:error, move_error()}
  defp commit_created_target(
         session,
         source,
         canonical,
         path,
         created_dirs,
         git_initialized?,
         opts
       ) do
    new_folder = WorkingFolder.at(canonical)

    with :ok <- ensure_movable_destination(new_folder),
         {:ok, refreshed_opts} <- refresh_opts(opts, source),
         :ok <- ensure_move_eligible_for_commit(session, source, refreshed_opts),
         :ok <- call_change_working_folder(session, new_folder) do
      {:ok, canonical, created_dirs != []}
    else
      {:error, _reason} = error ->
        if git_initialized?, do: cleanup_initialized_git(path, created_dirs)
        cleanup_created_dirs(created_dirs)
        error
    end
  end

  @spec finalize_after_commit(WorkingFolder.t(), String.t(), boolean(), boolean()) ::
          execute_result()
  defp finalize_after_commit(source, canonical, created?, move_files?) do
    with :ok <- finalize_scratch_after_move(source, canonical, move_files?) do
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

  @spec refresh_opts(keyword(), WorkingFolder.t()) ::
          {:ok, keyword()} | {:error, move_error()}
  defp refresh_opts(opts, source) do
    case Keyword.get(opts, :refresh_review_context) do
      fun when is_function(fun, 0) ->
        case fun.() do
          {:ok, %{} = context} -> {:ok, Keyword.put(opts, :review_context, context)}
          %{} = context -> {:ok, Keyword.put(opts, :review_context, context)}
          {:error, :no_session} -> {:error, :no_session}
          {:error, :refresh_failed} -> {:error, {:unreviewed_edits, project_label(source)}}
        end

      _none ->
        {:ok, opts}
    end
  end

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

  @spec cleanup_initialized_git(String.t(), [created_dir()]) :: :ok
  defp cleanup_initialized_git(path, created_dirs) do
    case List.keyfind(created_dirs, path, 0) do
      {^path, expected_identity} when is_tuple(expected_identity) ->
        if dir_identity(path) == expected_identity do
          _ = File.rm_rf(Path.join(path, ".git"))
        end

      _not_created_by_us ->
        :ok
    end

    :ok
  end

  @spec cleanup_created_dirs([created_dir()]) :: :ok
  defp cleanup_created_dirs(created_dirs) do
    Enum.each(created_dirs, fn {dir, expected_identity} ->
      if expected_identity != nil and dir_identity(dir) == expected_identity do
        _ = File.rmdir(dir)
      end
    end)
  end

  @spec prepared_origin_current?(EditorState.t(), String.t(), pid(), origin()) :: boolean()
  defp prepared_origin_current?(state, session_id, session, :prompt),
    do: active_local_session(state) == {session_id, session}

  defp prepared_origin_current?(state, session_id, session, :tool),
    do: resolve_local_session(state, session_id) == session

  @spec open_prompt_if_still_eligible(EditorState.t(), String.t(), WorkingFolder.t()) ::
          EditorState.t()
  defp open_prompt_if_still_eligible(state, session_id, source) do
    cond do
      conversation_busy?(state, session_id) ->
        state
        |> NoticeWorkflow.publish(@busy_message)
        |> MingaEditor.schedule_render(16)

      unreviewed_edits?(state, session_id) ->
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
    :exit, reason -> {:error, reason}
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

  @spec buffers_have_pending_task?(EditorState.t(), String.t()) :: boolean()
  defp buffers_have_pending_task?(state, session_id) do
    state
    |> BufferRegistry.buffer_inventory()
    |> Enum.any?(&buffer_has_pending_task?(&1, session_id))
  end

  @spec buffer_has_pending_task?(pid(), String.t()) :: boolean()
  defp buffer_has_pending_task?(buffer, session_id) do
    session_id in Buffer.pending_task_ids(buffer)
  catch
    :exit, :noproc -> false
    :exit, {:noproc, _reason} -> false
    :exit, _reason -> true
  end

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
end
