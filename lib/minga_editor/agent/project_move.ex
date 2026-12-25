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
