defmodule MingaEditor.Agent.ProjectMove do
  @moduledoc """
  Moves an idle, writable agent conversation into a new or existing project folder in place, and creates new projects via `:project_new`.

  Shared by the `SPC m p` (`:agent_move_to_project`) prompt, the `:project_new` command, and the approval-gated `move_to_project` builtin tool so target validation (`MingaAgent.WorkingFolder.validate_move_target/1`), `mkdir_p` + `git init`, scratch collision checking, unreviewed-diff guarding, and editor project activation live in one place.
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
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.UI.Prompt.MoveToProject, as: MovePrompt
  alias MingaEditor.UI.Prompt.MoveToProjectConfirm

  @busy_message "Stop the current turn before moving this chat."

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
          scratch_entries: [String.t()]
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
        case check_move_preconditions(state, session_id, session) do
          {:ok, _folder} ->
            PromptUI.open(state, MovePrompt, default: "")

          {:error, :session_busy} ->
            NoticeWorkflow.publish(state, @busy_message)

          {:error, {:unreviewed_edits, label}} ->
            NoticeWorkflow.publish(state, unreviewed_message(label))

          {:error, reason} ->
            NoticeWorkflow.publish(state, format_error(reason))
        end
    end
  end

  @doc "Validates a path entered in the `SPC m p` prompt and either confirms non-empty scratch file transfer or moves immediately."
  @spec submit_target(EditorState.t(), String.t()) :: EditorState.t()
  def submit_target(state, input) when is_binary(input) do
    with {:ok, {session_id, session}} <- require_local_session(state),
         {:ok, source} <- check_move_preconditions(state, session_id, session),
         {:ok, target} <- WorkingFolder.validate_move_target(input) do
      dispatch_validated_move(state, session_id, session, source, target)
    else
      {:error, reason} -> NoticeWorkflow.publish(state, format_error(reason))
    end
  end

  @doc "Completes a move after the user answers the single `y/n` confirmation for non-empty scratch files."
  @spec confirm_scratch_move(EditorState.t(), pending_target(), boolean()) :: EditorState.t()
  def confirm_scratch_move(state, pending, move_files?) when is_boolean(move_files?) do
    case check_move_preconditions(state, pending.session_id, pending.session) do
      {:ok, current_source} ->
        run_move(state, pending.session, current_source, pending.target, move_files?)

      {:error, reason} ->
        NoticeWorkflow.publish(state, format_error(reason))
    end
  end

  @doc "Handles a move request broadcast by the approved `move_to_project` builtin tool."
  @spec handle_tool_request(EditorState.t(), String.t(), String.t(), boolean()) :: EditorState.t()
  def handle_tool_request(state, session_id, canonical_path, _create?)
      when is_binary(session_id) and is_binary(canonical_path) do
    case active_local_session(state) do
      {^session_id, _session} ->
        if conversation_busy?(state, session_id) do
          store_pending_tool_move(state, session_id, canonical_path)
        else
          submit_target(state, canonical_path)
        end

      _other ->
        store_pending_tool_move(state, session_id, canonical_path)
    end
  end

  @doc "Executes any pending tool-requested move once the active conversation transitions back to idle or stopped."
  @spec run_pending_if_idle(EditorState.t(), atom()) :: EditorState.t()
  def run_pending_if_idle(state, status) when status in [:idle, :stopped] do
    case take_pending_tool_move(state) do
      {nil, state} ->
        state

      {{session_id, canonical_path}, state} ->
        if focused_session_id(state) == session_id do
          submit_target(state, canonical_path)
        else
          state
        end
    end
  end

  def run_pending_if_idle(state, _status), do: state

  @doc """
  Creates a new project directory if missing (`mkdir_p` + `git init`), registers it in known projects, and activates it in the editor.

  Returns `{:ok, canonical_path, created?, updated_state}` or `{:error, reason}`.
  """
  @spec create_project(EditorState.t(), String.t()) ::
          {:ok, String.t(), boolean(), EditorState.t()} | {:error, move_error()}
  def create_project(state, input) when is_binary(input) do
    with {:ok, target} <- WorkingFolder.validate_move_target(input),
         {:ok, canonical, created?} <- ensure_project_dir(target) do
      updated = register_and_activate_project(state, canonical)
      {:ok, canonical, created?, updated}
    end
  end

  @doc """
  Creates the target directory with `git init` when `target` is `{:create, path}`, or returns `{:ok, path, false}` when it already exists.
  """
  @spec ensure_project_dir(WorkingFolder.move_target()) ::
          {:ok, String.t(), boolean()} | {:error, move_error()}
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

  @doc "Checks whether any top-level entry in `scratch_dir` already exists in `target_dir`."
  @spec check_scratch_collisions(String.t(), String.t()) ::
          :ok | {:error, {:collision, String.t()} | {:file_move_failed, String.t(), term()}}
  def check_scratch_collisions(scratch_dir, target_dir) do
    case File.ls(scratch_dir) do
      {:ok, entries} ->
        case Enum.find(Enum.sort(entries), &File.exists?(Path.join(target_dir, &1))) do
          nil -> :ok
          name -> {:error, {:collision, Path.join(target_dir, name)}}
        end

      {:error, reason} ->
        {:error, {:file_move_failed, scratch_dir, reason}}
    end
  end

  @doc """
  Moves all top-level entries from `scratch_dir` into `target_dir`, refusing without overwriting on any filename collision.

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
    review_pending?(state, session_id) or buffers_have_pending_task?(state, session_id)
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

  @spec dispatch_validated_move(
          EditorState.t(),
          String.t(),
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target()
        ) :: EditorState.t()
  defp dispatch_validated_move(state, session_id, session, {:scratch, dir} = source, target) do
    case non_empty_entries(dir) do
      [] ->
        run_move(state, session, source, target, false)

      entries ->
        target_path = elem(target, 1)

        case maybe_check_existing_collisions(dir, target) do
          :ok ->
            pending = %{
              session: session,
              session_id: session_id,
              source: source,
              target: target,
              scratch_entries: entries
            }

            PromptUI.open(state, MoveToProjectConfirm,
              context: %{pending: pending, target_path: target_path, create?: elem(target, 0) == :create}
            )

          {:error, reason} ->
            NoticeWorkflow.publish(state, format_error(reason))
        end
    end
  end

  defp dispatch_validated_move(state, _session_id, session, source, target) do
    run_move(state, session, source, target, false)
  end

  @spec maybe_check_existing_collisions(String.t(), WorkingFolder.move_target()) ::
          :ok | {:error, move_error()}
  defp maybe_check_existing_collisions(dir, {:existing, target_dir}),
    do: check_scratch_collisions(dir, target_dir)

  defp maybe_check_existing_collisions(_dir, {:create, _target_dir}), do: :ok

  @spec run_move(
          EditorState.t(),
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          boolean()
        ) :: EditorState.t()
  defp run_move(state, session, source, target, move_files?) do
    with :ok <- preflight_scratch_collision(source, target, move_files?),
         {:ok, canonical, created?} <- ensure_project_dir(target),
         :ok <- maybe_move_scratch(source, canonical, move_files?),
         new_folder <- WorkingFolder.at(canonical),
         :ok <- ensure_movable_destination(new_folder),
         :ok <- call_change_working_folder(session, new_folder) do
      cleanup_old_empty_scratch(source)
      updated = register_and_activate_project(state, canonical)
      NoticeWorkflow.publish(updated, success_message(canonical, created?, move_files?))
    else
      {:error, reason} ->
        NoticeWorkflow.publish(state, format_error(reason))
    end
  end

  @spec preflight_scratch_collision(WorkingFolder.t(), WorkingFolder.move_target(), boolean()) ::
          :ok | {:error, move_error()}
  defp preflight_scratch_collision({:scratch, dir}, {:existing, target_dir}, true),
    do: check_scratch_collisions(dir, target_dir)

  defp preflight_scratch_collision(_source, _target, _move_files?), do: :ok

  @spec maybe_move_scratch(WorkingFolder.t(), String.t(), boolean()) ::
          :ok | {:error, move_error()}
  defp maybe_move_scratch({:scratch, dir}, canonical, true),
    do: move_scratch_files(dir, canonical)

  defp maybe_move_scratch(_source, _canonical, _move_files?), do: :ok

  @spec cleanup_old_empty_scratch(WorkingFolder.t()) :: :ok | :kept
  defp cleanup_old_empty_scratch({:scratch, _dir} = scratch),
    do: WorkingFolder.cleanup_if_empty(scratch)

  defp cleanup_old_empty_scratch(_other), do: :kept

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

  @spec check_move_preconditions(EditorState.t(), String.t(), pid()) ::
          {:ok, WorkingFolder.t()} | {:error, move_error()}
  defp check_move_preconditions(state, session_id, session) do
    if conversation_busy?(state, session_id) do
      {:error, :session_busy}
    else
      check_folder_preconditions(state, session_id, session)
    end
  end

  @spec check_folder_preconditions(EditorState.t(), String.t(), pid()) ::
          {:ok, WorkingFolder.t()} | {:error, move_error()}
  defp check_folder_preconditions(state, session_id, session) do
    folder = current_working_folder(session)

    cond do
      WorkingFolder.read_only?(folder) ->
        {:error, :read_only}

      unreviewed_edits?(state, session_id) ->
        {:error, {:unreviewed_edits, project_label(folder)}}

      is_nil(folder) ->
        {:error, :no_session}

      true ->
        {:ok, folder}
    end
  end

  @spec require_local_session(EditorState.t()) ::
          {:ok, {String.t(), pid()}} | {:error, :no_session}
  defp require_local_session(state) do
    case active_local_session(state) do
      nil -> {:error, :no_session}
      pair -> {:ok, pair}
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
      {:ok, %Conversation{status: status}} -> status not in [:idle, :stopped]
      :error -> false
    end
  end

  @spec current_working_folder(pid()) :: WorkingFolder.t() | nil
  defp current_working_folder(session) do
    Session.working_folder(session)
  catch
    :exit, _reason -> nil
  end

  @spec project_label(WorkingFolder.t() | nil) :: String.t()
  defp project_label({:scratch, _dir}), do: "scratch folder"
  defp project_label({kind, root}) when kind in [:project, :folder], do: Path.basename(root)
  defp project_label(_other), do: "current project"

  @spec review_pending?(EditorState.t(), String.t()) :: boolean()
  defp review_pending?(state, session_id),
    do: TaskReviewWorkflow.pending_for_task?(state.workspace, session_id)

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

  @pending_key :pending_project_move

  @spec store_pending_tool_move(EditorState.t(), String.t(), String.t()) :: EditorState.t()
  defp store_pending_tool_move(state, session_id, canonical_path) do
    workspace =
      MingaEditor.Session.State.put_feature_state(
        state.workspace,
        :builtin,
        @pending_key,
        {session_id, canonical_path}
      )

    %{state | workspace: workspace}
  end

  @spec take_pending_tool_move(EditorState.t()) ::
          {{String.t(), String.t()} | nil, EditorState.t()}
  defp take_pending_tool_move(state) do
    pending =
      MingaEditor.Session.State.get_feature_state(state.workspace, :builtin, @pending_key)

    workspace =
      MingaEditor.Session.State.drop_feature_state(state.workspace, :builtin, @pending_key)

    {pending, %{state | workspace: workspace}}
  end
end
