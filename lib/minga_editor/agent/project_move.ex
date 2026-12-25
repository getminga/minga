defmodule MingaEditor.Agent.ProjectMove do
  @moduledoc """
  Moves an idle, writable agent conversation into a new or existing project folder in place, and creates new projects via `:project_new`.

  Shared by the `SPC m p` (`:agent_move_to_project`) prompt, the `:project_new` command, and the approval-gated `move_to_project` builtin tool so target validation (`MingaAgent.WorkingFolder.validate_move_target/1`), `mkdir_p` + `git init`, scratch collision checking, unreviewed-diff guarding, and editor project activation live in one place.

  All filesystem I/O, `git init`, and `Session.change_working_folder/2` calls run inside supervised tasks under `Minga.Eval.TaskSupervisor` and deliver `{:project_move_event, event}` messages back to `MingaEditor`, keeping the Editor mailbox non-blocking.
  """

  alias Minga.Buffer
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
          | {:uncertain_move, String.t(), term()}
          | {:rollback_failed, term(), [term()]}
          | {:copied_files_remaining, term(), [String.t()]}
          | {:source_retained_recoverable, String.t(), String.t()}
          | {:mkdir_failed, String.t(), term()}
          | {:git_init_failed, String.t(), String.t()}
          | {:file_move_failed, String.t(), term()}
          | term()

  @typedoc "Warning emitted when cross-volume copies left source originals recoverable in scratch."
  @type cleanup_warning :: {:source_retained_recoverable, String.t(), String.t()}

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
          | {:ok_with_warning, String.t(), boolean(), boolean(), [cleanup_warning()]}
          | {:error, move_error()}

  @typedoc "Outcome returned by a background project creation task."
  @type create_result ::
          {:ok, String.t(), boolean()}
          | {:error, move_error()}

  @typedoc "Message payload delivered from supervised tasks back to `MingaEditor`."
  @type event ::
          {:prepared, String.t(), pid(), String.t(), origin(), prepare_result()}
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

      {:ok_with_warning, canonical, created?, _move_files?, warnings} ->
        state
        |> register_and_activate_project(canonical)
        |> NoticeWorkflow.publish(cleanup_warning_message(canonical, created?, warnings))
        |> MingaEditor.schedule_render(16)

      {:error, :session_busy} ->
        handle_busy_move(state, session_id, target_path, origin)

      {:error, reason} ->
        NoticeWorkflow.publish(state, format_error(reason))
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

  Transfers any confirmed scratch files into the destination before `Session.change_working_folder/2` so the destination prefix reflects the final directory contents, and rolls back transferred files only on a definite session refusal or confirmed failure to move.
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
    with :ok <- preflight_scratch_collision(source, target, move_files?),
         {:ok, canonical, created?} <- ensure_project_dir(target),
         new_folder <- WorkingFolder.at(canonical),
         :ok <- ensure_movable_destination(new_folder) do
      wrap_execute_move_result(
        move_scratch_with_session(source, canonical, move_files?, session, new_folder, opts),
        canonical,
        created?,
        move_files?
      )
    end
  end

  @spec wrap_execute_move_result(
          :ok | {:ok_with_warning, [cleanup_warning()]} | {:error, move_error()},
          String.t(),
          boolean(),
          boolean()
        ) :: execute_result()
  defp wrap_execute_move_result(:ok, canonical, created?, move_files?),
    do: {:ok, canonical, created?, move_files?}

  defp wrap_execute_move_result(
         {:ok_with_warning, warnings},
         canonical,
         created?,
         move_files?
       ),
       do: {:ok_with_warning, canonical, created?, move_files?, warnings}

  defp wrap_execute_move_result({:error, reason}, _canonical, _created?, _move_files?),
    do: {:error, reason}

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

  @typep transferred_entry ::
           {:moved, String.t()}
           | {:copied, String.t(), String.t(), String.t()}

  @doc """
  Moves all top-level entries from `scratch_dir` into `target_dir`, refusing without overwriting on any filename collision (including dangling symlinks).

  Same-volume moves remove `scratch_dir` once empty; cross-volume copies leave originals recoverable without unlinking them and return `{:ok_with_warning, warnings}`.
  """
  @spec move_scratch_files(String.t(), String.t(), keyword()) ::
          :ok | {:ok_with_warning, [cleanup_warning()]} | {:error, move_error()}
  def move_scratch_files(scratch_dir, target_dir, opts \\ []) do
    with {:ok, transferred} <- move_scratch_entries(scratch_dir, target_dir, opts) do
      case recoverable_copied_warnings(transferred) do
        [] ->
          _ = WorkingFolder.cleanup_if_empty({:scratch, scratch_dir})
          :ok

        warnings ->
          {:ok_with_warning, warnings}
      end
    end
  end

  @spec move_scratch_entries(String.t(), String.t(), keyword()) ::
          {:ok, [transferred_entry()]} | {:error, move_error()}
  defp move_scratch_entries(scratch_dir, target_dir, opts) do
    with {:ok, entries} <- File.ls(scratch_dir),
         :ok <- check_scratch_collisions(scratch_dir, target_dir),
         {:ok, transferred} <- move_entries_tracked(entries, scratch_dir, target_dir, opts) do
      {:ok, transferred}
    else
      {:error, {:collision, _} = collision} -> {:error, collision}
      {:error, {:copied_files_remaining, _, _} = failure} -> {:error, failure}
      {:error, {:file_move_failed, _, _} = failure} -> {:error, failure}
      {:error, {:rollback_failed, _, _} = failure} -> {:error, failure}
      {:error, reason} -> {:error, {:file_move_failed, scratch_dir, reason}}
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

  def format_error({:uncertain_move, canonical, _reason}),
    do:
      "Moved chat files to #{Project.collapse_home(canonical)}, but could not confirm whether the session finished updating. Check the conversation before retrying."

  def format_error({:rollback_failed, _reason, _failures}),
    do:
      "Move failed and some scratch files could not be moved back without overwriting existing files."

  def format_error({:copied_files_remaining, reason, copied_dsts}) do
    paths = Enum.map_join(copied_dsts, ", ", &Project.collapse_home/1)
    "#{format_error(reason)} Copied files remain at #{paths} for recovery."
  end

  def format_error({:source_retained_recoverable, src, dst}),
    do:
      "Copied files to #{Project.collapse_home(dst)} and kept recoverable original #{Project.collapse_home(src)}."

  def format_error({:mkdir_failed, path, reason}),
    do: "Could not create #{Project.collapse_home(path)}: #{inspect(reason)}"

  def format_error({:git_init_failed, path, output}),
    do: "Created #{Project.collapse_home(path)}, but git init failed: #{String.trim(output)}"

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

  @spec preflight_scratch_collision(WorkingFolder.t(), WorkingFolder.move_target(), boolean()) ::
          :ok | {:error, move_error()}
  defp preflight_scratch_collision({:scratch, dir}, {:existing, target_dir}, true),
    do: check_scratch_collisions(dir, target_dir)

  defp preflight_scratch_collision(_source, _target, _move_files?), do: :ok

  @spec move_scratch_with_session(
          WorkingFolder.t(),
          String.t(),
          boolean(),
          pid(),
          WorkingFolder.t(),
          keyword()
        ) :: :ok | {:ok_with_warning, [cleanup_warning()]} | {:error, move_error()}
  defp move_scratch_with_session(
         {:scratch, dir} = source,
         canonical,
         true,
         session,
         new_folder,
         opts
       ) do
    with {:ok, transferred} <- move_scratch_entries(dir, canonical, opts) do
      case call_change_working_folder(session, new_folder, opts) do
        :ok ->
          finalize_copied_scratch_move(source, transferred)

        {:refused, reason} ->
          rollback_after_refusal(transferred, canonical, dir, reason, opts)

        {:uncertain_commit, reason} ->
          _ = WorkingFolder.cleanup_if_empty(source)
          {:error, {:uncertain_move, canonical, reason}}

        {:uncertain_exit, reason} ->
          reconcile_uncertain_move(
            session,
            source,
            canonical,
            new_folder,
            transferred,
            reason,
            opts
          )
      end
    end
  end

  defp move_scratch_with_session(source, canonical, move_files?, session, new_folder, opts) do
    case call_change_working_folder(session, new_folder, opts) do
      :ok ->
        finalize_scratch_after_move(source, canonical, move_files?)

      {:refused, reason} ->
        {:error, reason}

      {:uncertain_commit, reason} ->
        {:error, {:uncertain_move, canonical, reason}}

      {:uncertain_exit, reason} ->
        reconcile_uncertain_move(session, source, canonical, new_folder, [], reason, opts)
    end
  end

  @spec finalize_copied_scratch_move(WorkingFolder.t(), [transferred_entry()]) ::
          :ok | {:ok_with_warning, [cleanup_warning()]}
  defp finalize_copied_scratch_move(source, transferred) do
    case recoverable_copied_warnings(transferred) do
      [] ->
        _ = WorkingFolder.cleanup_if_empty(source)
        :ok

      warnings ->
        _ = WorkingFolder.cleanup_if_empty(source)
        {:ok_with_warning, warnings}
    end
  end

  @spec rollback_after_refusal([transferred_entry()], String.t(), String.t(), term(), keyword()) ::
          {:error, move_error()}
  defp rollback_after_refusal(transferred, canonical, dir, reason, opts) do
    moved_names = for {:moved, name} <- transferred, do: name

    copied_dsts =
      transferred
      |> Enum.reverse()
      |> Enum.flat_map(fn
        {:copied, _name, _src, dst} -> [dst]
        {:moved, _name} -> []
      end)

    base_error =
      case rollback_moved_entries(moved_names, canonical, dir, opts) do
        :ok -> reason
        {:error, failures} -> {:rollback_failed, reason, failures}
      end

    case copied_dsts do
      [] -> {:error, base_error}
      _ -> {:error, {:copied_files_remaining, base_error, copied_dsts}}
    end
  end

  @spec reconcile_uncertain_move(
          pid(),
          WorkingFolder.t(),
          String.t(),
          WorkingFolder.t(),
          [transferred_entry()],
          term(),
          keyword()
        ) :: {:error, move_error()}
  defp reconcile_uncertain_move(
         session,
         source,
         canonical,
         new_folder,
         transferred,
         exit_reason,
         opts
       ) do
    query_timeout = Keyword.get(opts, :working_folder_query_timeout, 5_000)

    case query_session_working_folder(session, query_timeout) do
      {:ok, ^source} when transferred != [] ->
        rollback_after_refusal(transferred, canonical, elem(source, 1), exit_reason, opts)

      {:ok, ^source} ->
        {:error, exit_reason}

      {:ok, ^new_folder} ->
        _ = WorkingFolder.cleanup_if_empty(source)
        {:error, {:uncertain_move, canonical, exit_reason}}

      _other_or_exit ->
        {:error, {:uncertain_move, canonical, exit_reason}}
    end
  end

  @spec query_session_working_folder(pid(), pos_integer()) ::
          {:ok, WorkingFolder.t() | nil} | {:error, term()}
  defp query_session_working_folder(session, timeout) do
    {:ok, GenServer.call(session, :working_folder, timeout)}
  catch
    :exit, reason -> {:error, reason}
  end

  @spec rollback_moved_entries([String.t()], String.t(), String.t(), keyword()) ::
          :ok | {:error, [term()]}
  defp rollback_moved_entries(moved_names, from_dir, to_dir, opts) do
    failures =
      Enum.reduce(moved_names, [], fn name, acc ->
        case rollback_one_entry(Path.join(from_dir, name), Path.join(to_dir, name), opts) do
          :ok -> acc
          {:error, failure} -> [failure | acc]
        end
      end)

    case failures do
      [] -> :ok
      _ -> {:error, Enum.reverse(failures)}
    end
  end

  @spec rollback_one_entry(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  defp rollback_one_entry(src, dst, opts) do
    case move_same_volume(src, dst, opts) do
      :ok -> :ok
      {:error, :eexist} -> {:error, {:collision, dst}}
      {:error, {:collision, _} = collision} -> {:error, collision}
      {:error, reason} -> {:error, {:file_move_failed, src, reason}}
    end
  end

  @spec finalize_scratch_after_move(WorkingFolder.t(), String.t(), boolean()) ::
          :ok | {:error, move_error()}
  defp finalize_scratch_after_move({:scratch, _dir} = scratch, _canonical, false) do
    _ = WorkingFolder.cleanup_if_empty(scratch)
    :ok
  end

  defp finalize_scratch_after_move(_other, _canonical, _move_files?), do: :ok

  @spec ensure_movable_destination(WorkingFolder.t()) :: :ok | {:error, :invalid_folder}
  defp ensure_movable_destination(folder) do
    if WorkingFolder.available?(folder), do: :ok, else: {:error, :invalid_folder}
  end

  @spec call_change_working_folder(pid(), WorkingFolder.t(), keyword()) ::
          :ok | {:refused, term()} | {:uncertain_commit, term()} | {:uncertain_exit, term()}
  defp call_change_working_folder(session, new_folder, opts) do
    result =
      case Keyword.get(opts, :call_timeout) do
        nil -> Session.change_working_folder(session, new_folder)
        timeout -> Session.change_working_folder(session, new_folder, timeout)
      end

    case result do
      :ok -> :ok
      {:error, {:snapshot_commit_uncertain, reason}} -> {:uncertain_commit, reason}
      {:error, reason} -> {:refused, reason}
    end
  catch
    :exit, reason -> {:uncertain_exit, reason}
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

  @spec cleanup_warning_message(String.t(), boolean(), [cleanup_warning()]) :: String.t()
  defp cleanup_warning_message(canonical, created?, warnings) do
    display = Project.collapse_home(canonical)

    prefix =
      if created?,
        do: "Created project #{display} and moved chat",
        else: "Moved chat to #{display}"

    details = Enum.map_join(warnings, ", ", &format_cleanup_warning/1)

    "#{prefix}; copied files across volumes and kept recoverable originals: #{details}."
  end

  @spec format_cleanup_warning(cleanup_warning()) :: String.t()
  defp format_cleanup_warning({:source_retained_recoverable, src, _dst}),
    do: Project.collapse_home(src)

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

  @spec move_entries_tracked([String.t()], String.t(), String.t(), keyword()) ::
          {:ok, [transferred_entry()]} | {:error, move_error()}
  defp move_entries_tracked(entries, scratch_dir, target_dir, opts) do
    Enum.reduce_while(Enum.sort(entries), {:ok, []}, fn name, {:ok, transferred} ->
      src = Path.join(scratch_dir, name)
      dst = Path.join(target_dir, name)

      case move_one(src, dst, opts) do
        {:ok, :moved} ->
          {:cont, {:ok, [{:moved, name} | transferred]}}

        {:ok, :copied} ->
          {:cont, {:ok, [{:copied, name, src, dst} | transferred]}}

        {:error, {:collision, _} = collision} ->
          rollback_after_refusal(transferred, target_dir, scratch_dir, collision, opts)
          |> halt_with_error()

        {:error, reason} ->
          rollback_after_refusal(
            transferred,
            target_dir,
            scratch_dir,
            {:file_move_failed, src, reason},
            opts
          )
          |> halt_with_error()
      end
    end)
  end

  @spec recoverable_copied_warnings([transferred_entry()]) :: [cleanup_warning()]
  defp recoverable_copied_warnings(transferred) do
    transferred
    |> Enum.reverse()
    |> Enum.flat_map(fn
      {:copied, _name, src, dst} -> [{:source_retained_recoverable, src, dst}]
      {:moved, _name} -> []
    end)
  end

  @spec halt_with_error({:error, move_error()}) :: {:halt, {:error, move_error()}}
  defp halt_with_error({:error, _reason} = error), do: {:halt, error}

  @spec move_one(String.t(), String.t(), keyword()) ::
          {:ok, :moved | :copied} | {:error, term()}
  defp move_one(src, dst, opts) do
    if exdev_simulated?(src, opts) do
      copy_only(src, dst, opts)
    else
      move_or_copy_on_exdev(src, dst, opts)
    end
  end

  @spec exdev_simulated?(String.t(), keyword()) :: boolean()
  defp exdev_simulated?(src, opts) do
    case Keyword.get(opts, :exdev_fn) do
      fun when is_function(fun, 1) -> fun.(src)
      _other -> false
    end
  end

  @spec move_or_copy_on_exdev(String.t(), String.t(), keyword()) ::
          {:ok, :moved | :copied} | {:error, term()}
  defp move_or_copy_on_exdev(src, dst, opts) do
    case move_same_volume(src, dst, opts) do
      :ok -> {:ok, :moved}
      {:error, :exdev} -> copy_only(src, dst, opts)
      {:error, :eexist} -> {:error, {:collision, dst}}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec copy_only(String.t(), String.t(), keyword()) :: {:ok, :copied} | {:error, term()}
  defp copy_only(src, dst, opts) do
    case Keyword.get(opts, :cp_fn) do
      nil ->
        staged_copy(src, dst, opts)

      cp_fn ->
        case cp_fn.(src, dst) do
          {:ok, _copied} -> {:ok, :copied}
          {:error, reason, path} -> {:error, {:copy_failed, path, reason}}
        end
    end
  end

  @typep mode_spec :: :leaf | {:dir, non_neg_integer(), [{String.t(), mode_spec()}]}

  @spec staged_copy(String.t(), String.t(), keyword()) :: {:ok, :copied} | {:error, term()}
  defp staged_copy(src, dst, opts) do
    staging_root = resolve_staging_root(dst, opts)

    case create_private_dir(staging_root) do
      :ok ->
        populate_and_publish_stage(src, dst, staging_root, opts)

      {:error, reason} ->
        {:error, {:copy_failed, staging_root, reason}}
    end
  end

  @spec resolve_staging_root(String.t(), keyword()) :: String.t()
  defp resolve_staging_root(dst, opts) do
    case Keyword.get(opts, :staging_root) do
      path when is_binary(path) ->
        path

      nil ->
        suffix = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
        Path.join(Path.dirname(dst), ".minga-stage-#{suffix}")
    end
  end

  @spec populate_and_publish_stage(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, :copied} | {:error, term()}
  defp populate_and_publish_stage(src, dst, staging_root, opts) do
    staged_dst = Path.join(staging_root, Path.basename(dst))

    case copy_tree_preserving_mode(src, staged_dst) do
      {:ok, mode_spec} ->
        publish_staged_copy(staged_dst, dst, mode_spec, staging_root, opts)

      {:error, reason} ->
        _ = File.rm_rf(staging_root)
        {:error, {:copy_failed, staged_dst, reason}}
    end
  end

  @spec publish_staged_copy(String.t(), String.t(), mode_spec(), String.t(), keyword()) ::
          {:ok, :copied} | {:error, term()}
  defp publish_staged_copy(staged_dst, dst, mode_spec, staging_root, opts) do
    case move_same_volume(staged_dst, dst, opts) do
      :ok ->
        _ = apply_dir_modes(dst, mode_spec)
        _ = File.rmdir(staging_root)
        {:ok, :copied}

      {:error, :eexist} ->
        _ = File.rm_rf(staging_root)
        {:error, {:collision, dst}}

      {:error, reason} ->
        _ = File.rm_rf(staging_root)
        {:error, {:copy_failed, dst, reason}}
    end
  end

  @spec apply_dir_modes(String.t(), mode_spec()) :: :ok | {:error, term()}
  defp apply_dir_modes(_path, :leaf), do: :ok

  defp apply_dir_modes(dir_path, {:dir, mode, children}) do
    Enum.each(children, fn {name, child_spec} ->
      _ = apply_dir_modes(Path.join(dir_path, name), child_spec)
    end)

    File.chmod(dir_path, mode)
  end

  @spec create_private_dir(String.t()) :: :ok | {:error, term()}
  defp create_private_dir(path) do
    with :ok <- File.mkdir(path) do
      chmod_created_dir(path)
    end
  end

  @spec chmod_created_dir(String.t()) :: :ok | {:error, term()}
  defp chmod_created_dir(path) do
    case File.chmod(path, 0o700) do
      :ok ->
        :ok

      {:error, reason} ->
        _ = File.rmdir(path)
        {:error, reason}
    end
  end

  @spec copy_tree_preserving_mode(String.t(), String.t()) ::
          {:ok, mode_spec()} | {:error, term()}
  defp copy_tree_preserving_mode(src, dst) do
    case File.lstat(src) do
      {:ok, %File.Stat{type: :regular, mode: mode}} ->
        with {:ok, _bytes} <- File.copy(src, dst),
             :ok <- File.chmod(dst, mode) do
          {:ok, :leaf}
        end

      {:ok, %File.Stat{type: :symlink}} ->
        with {:ok, target} <- File.read_link(src),
             :ok <- File.ln_s(target, dst) do
          {:ok, :leaf}
        end

      {:ok, %File.Stat{type: :directory, mode: mode}} ->
        with :ok <- create_private_dir(dst),
             {:ok, child_specs} <- copy_directory_children(src, dst) do
          {:ok, {:dir, mode, child_specs}}
        end

      {:ok, %File.Stat{type: other}} ->
        {:error, {:unsupported_file_type, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec copy_directory_children(String.t(), String.t()) ::
          {:ok, [{String.t(), mode_spec()}]} | {:error, term()}
  defp copy_directory_children(src_dir, dst_dir) do
    with {:ok, children} <- File.ls(src_dir) do
      children
      |> Enum.sort()
      |> Enum.reduce_while({:ok, []}, &copy_child_entry(&1, src_dir, dst_dir, &2))
      |> reverse_child_specs()
    end
  end

  @spec copy_child_entry(
          String.t(),
          String.t(),
          String.t(),
          {:ok, [{String.t(), mode_spec()}]}
        ) :: {:cont, {:ok, [{String.t(), mode_spec()}]}} | {:halt, {:error, term()}}
  defp copy_child_entry(name, src_dir, dst_dir, {:ok, specs}) do
    case copy_tree_preserving_mode(Path.join(src_dir, name), Path.join(dst_dir, name)) do
      {:ok, spec} -> {:cont, {:ok, [{name, spec} | specs]}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  @spec reverse_child_specs({:ok, [{String.t(), mode_spec()}]} | {:error, term()}) ::
          {:ok, [{String.t(), mode_spec()}]} | {:error, term()}
  defp reverse_child_specs({:ok, specs}), do: {:ok, Enum.reverse(specs)}
  defp reverse_child_specs({:error, _reason} = error), do: error

  @spec move_same_volume(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  defp move_same_volume(src, dst, opts) do
    with :ok <- ensure_same_device(src, dst),
         :ok <- run_before_publish(opts, src, dst) do
      move_entry_no_replace(src, dst)
    end
  end

  @spec ensure_same_device(String.t(), String.t()) :: :ok | {:error, term()}
  defp ensure_same_device(src, dst) do
    with {:ok, %File.Stat{major_device: src_dev}} <- File.lstat(src),
         {:ok, %File.Stat{major_device: dst_dev}} <- File.lstat(Path.dirname(dst)) do
      if src_dev == dst_dev, do: :ok, else: {:error, :exdev}
    end
  end

  @spec run_before_publish(keyword(), String.t(), String.t()) :: :ok
  defp run_before_publish(opts, src, dst) do
    case Keyword.get(opts, :before_publish_fn) do
      fun when is_function(fun, 2) ->
        _ = fun.(src, dst)
        :ok

      _other ->
        :ok
    end
  end

  @spec move_entry_no_replace(String.t(), String.t()) :: :ok | {:error, term()}
  defp move_entry_no_replace(src, dst) do
    case File.lstat(src) do
      {:ok, %File.Stat{type: :regular}} ->
        with :ok <- :file.make_link(src, dst) do
          File.rm(src)
        end

      {:ok, %File.Stat{type: :symlink}} ->
        with {:ok, target} <- File.read_link(src),
             :ok <- File.ln_s(target, dst) do
          File.rm(src)
        end

      {:ok, %File.Stat{type: :directory, mode: mode}} ->
        move_directory_no_replace(src, dst, mode)

      {:ok, %File.Stat{type: other}} ->
        {:error, {:unsupported_file_type, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec move_directory_no_replace(String.t(), String.t(), non_neg_integer()) ::
          :ok | {:error, term()}
  defp move_directory_no_replace(src, dst, mode) do
    with :ok <- create_private_dir(dst) do
      move_directory_with_unlock(src, dst, mode)
    end
  end

  @spec move_directory_with_unlock(String.t(), String.t(), non_neg_integer()) ::
          :ok | {:error, term()}
  defp move_directory_with_unlock(src, dst, mode) do
    case maybe_unlock_owner_write(src, mode) do
      {:ok, unlocked?} ->
        run_tracked_directory_move(src, dst, mode, unlocked?)

      {:error, reason} ->
        _ = File.rmdir(dst)
        {:error, reason}
    end
  end

  @spec maybe_unlock_owner_write(String.t(), non_neg_integer()) ::
          {:ok, boolean()} | {:error, term()}
  defp maybe_unlock_owner_write(src, mode) do
    if Bitwise.band(mode, 0o500) == 0o500 and Bitwise.band(mode, 0o200) == 0 do
      with :ok <- File.chmod(src, Bitwise.bor(mode, 0o200)) do
        {:ok, true}
      end
    else
      {:ok, false}
    end
  end

  @spec run_tracked_directory_move(String.t(), String.t(), non_neg_integer(), boolean()) ::
          :ok | {:error, term()}
  defp run_tracked_directory_move(src, dst, mode, unlocked?) do
    case move_directory_children_tracked(src, dst) do
      {:ok, moved_children} ->
        finalize_moved_directory(src, dst, mode, unlocked?, moved_children)

      {:error, reason, moved_children} ->
        rollback_directory_move(src, dst, mode, unlocked?, moved_children, reason)
    end
  end

  @spec finalize_moved_directory(
          String.t(),
          String.t(),
          non_neg_integer(),
          boolean(),
          [String.t()]
        ) :: :ok | {:error, term()}
  defp finalize_moved_directory(src, dst, mode, unlocked?, moved_children) do
    case File.rmdir(src) do
      :ok ->
        _ = File.chmod(dst, mode)
        :ok

      {:error, reason} ->
        rollback_directory_move(src, dst, mode, unlocked?, moved_children, reason)
    end
  end

  @spec rollback_directory_move(
          String.t(),
          String.t(),
          non_neg_integer(),
          boolean(),
          [String.t()],
          term()
        ) :: {:error, term()}
  defp rollback_directory_move(src, dst, mode, unlocked?, moved_children, reason) do
    Enum.each(moved_children, fn name ->
      _ = move_entry_no_replace(Path.join(dst, name), Path.join(src, name))
    end)

    if unlocked?, do: _ = File.chmod(src, mode)
    _ = File.rmdir(dst)
    {:error, reason}
  end

  @spec move_directory_children_tracked(String.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, term(), [String.t()]}
  defp move_directory_children_tracked(src_dir, dst_dir) do
    case File.ls(src_dir) do
      {:ok, children} ->
        children
        |> Enum.sort()
        |> Enum.reduce_while({:ok, []}, &move_child_no_replace(&1, src_dir, dst_dir, &2))

      {:error, reason} ->
        {:error, reason, []}
    end
  end

  @spec move_child_no_replace(String.t(), String.t(), String.t(), {:ok, [String.t()]}) ::
          {:cont, {:ok, [String.t()]}} | {:halt, {:error, term(), [String.t()]}}
  defp move_child_no_replace(name, src_dir, dst_dir, {:ok, moved}) do
    case move_entry_no_replace(Path.join(src_dir, name), Path.join(dst_dir, name)) do
      :ok -> {:cont, {:ok, [name | moved]}}
      {:error, reason} -> {:halt, {:error, reason, moved}}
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
