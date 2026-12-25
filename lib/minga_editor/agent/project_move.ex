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
  alias MingaAgent.ToolApproval.MoveBinding
  alias MingaAgent.Tools.MoveToProject, as: MoveTool
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.Entry, as: TaskEntry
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
  @idle_retried_key :pending_project_move_retried

  @typedoc "Where a move request originated."
  @type origin :: :prompt | :tool

  @typedoc "Outcome of preparing or moving a scratch folder's contents."
  @type move_error ::
          WorkingFolder.move_target_error()
          | :session_busy
          | :read_only
          | :no_session
          | :same_directory
          | :move_target_changed
          | {:unreviewed_edits, String.t()}
          | {:collision, String.t()}
          | {:mkdir_failed, String.t(), term()}
          | {:git_init_failed, String.t(), String.t()}
          | {:file_move_failed, String.t(), term()}
          | {:session_outcome_lost, String.t(), term()}
          | term()

  @typedoc "A validated target waiting for scratch-file confirmation."
  @type pending_target :: %{
          required(:session) => pid(),
          required(:session_id) => String.t(),
          required(:source) => WorkingFolder.t(),
          required(:target) => WorkingFolder.move_target(),
          required(:scratch_entries) => [String.t()],
          required(:origin) => origin(),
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

  @typedoc "Outcome returned by a background project creation task."
  @type create_result ::
          {:ok, String.t(), boolean()}
          | {:error, move_error()}

  @typep transfer_ops :: %{
           move_fn: (String.t(), String.t() ->
                       :ok | {:error, term()} | {:error, term(), binary()}),
           install_fn: (String.t(), String.t() ->
                          :ok | {:error, term()} | {:error, term(), binary()}),
           restore_fn: (String.t(), String.t() ->
                          :ok | {:error, term()} | {:error, term(), binary()}),
           cp_r_fn: (String.t(), String.t() -> {:ok, [binary()]} | {:error, term(), binary()}),
           rm_rf_fn: (String.t() -> {:ok, [binary()]} | {:error, term(), binary()}),
           chmod_fn: (String.t(), non_neg_integer() ->
                        :ok | {:error, term()} | {:error, term(), binary()})
         }

  @typep moved_entry ::
           {:renamed, String.t(), String.t(), FileIdentity.t()}
           | {:copied, String.t(), String.t(), FileIdentity.t(), FileIdentity.t(), binary()}
           | {:delete_failed, String.t(), String.t(), FileIdentity.t(), FileIdentity.t(),
              binary()}

  @typep transfer_manifest :: %{
           required(:source_dir) => String.t(),
           required(:target_dir) => String.t(),
           required(:entries) => [String.t()],
           optional(:target_identity) => FileIdentity.t() | nil
         }

  @typep transfer_ctx :: %{
           scratch_dir: String.t(),
           source_identity: FileIdentity.t() | nil,
           target_dir: String.t(),
           target_identity: FileIdentity.t() | nil,
           ops: transfer_ops()
         }

  @typedoc "Identity of a project-creation request."
  @type create_attempt :: {:modal, reference()} | :prompt

  @typedoc "Message payload delivered from supervised tasks back to `MingaEditor`."
  @type event ::
          {:prepared, String.t(), pid(), String.t() | MoveBinding.t(), origin(), prepare_result()}
          | {:moved, String.t(), String.t() | MoveBinding.t(), origin(), execute_result()}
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
    binding = Map.get(pending, :move_binding)

    cond do
      conversation_busy?(state, pending.session_id) ->
        handle_busy_move(
          state,
          pending.session_id,
          binding || elem(pending.target, 1),
          pending.origin
        )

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
          pending.origin,
          binding
        )
    end
  end

  @doc "Handles a bound move request broadcast by the approved `move_to_project` builtin tool, queueing per session when busy."
  @spec handle_tool_request(EditorState.t(), String.t(), MoveBinding.t()) :: EditorState.t()
  def handle_tool_request(state, session_id, %MoveBinding{} = binding)
      when is_binary(session_id) do
    state = clear_idle_retry(state, session_id)

    case resolve_local_session(state, session_id) do
      session when is_pid(session) ->
        if conversation_busy?(state, session_id) do
          put_pending_tool_move(state, session_id, binding)
        else
          start_prepare_bound(state, session_id, session, binding)
        end

      nil ->
        put_pending_tool_move(state, session_id, binding)
    end
  end

  @doc "Executes a pending tool-requested move for the exact `session_pid` that transitioned to `:idle`, `:stopped`, or `:error`."
  @spec run_pending_if_idle(EditorState.t(), pid() | nil, atom()) :: EditorState.t()
  def run_pending_if_idle(state, session_pid, status)
      when is_pid(session_pid) and status in [:idle, :stopped, :error] do
    case session_id_for_pid(state, session_pid) do
      session_id when is_binary(session_id) ->
        state
        |> clear_idle_retry(session_id)
        |> run_pending_for_session(session_id, session_pid)

      _unknown ->
        state
    end
  end

  def run_pending_if_idle(state, _session_pid, _status), do: state

  @doc "Applies move-related events emitted by background sessions outside the active chat view."
  @spec handle_background_event(EditorState.t(), pid(), term()) :: EditorState.t()
  def handle_background_event(
        state,
        _session_pid,
        {:move_to_project_requested, session_id, _canonical_path, _create?,
         %MoveBinding{} = binding}
      )
      when is_binary(session_id),
      do: handle_tool_request(state, session_id, binding)

  def handle_background_event(state, session_pid, {event, status})
      when event in [:status_changed, :display_status_changed] and is_pid(session_pid),
      do: run_pending_if_idle(state, session_pid, status)

  def handle_background_event(state, _session_pid, _event), do: state

  @doc "Returns the map of currently queued tool-requested move bindings keyed by `session_id`."
  @spec pending_tool_moves(EditorState.t()) :: %{optional(String.t()) => MoveBinding.t()}
  def pending_tool_moves(state) do
    case MingaEditor.Session.State.get_feature_state(state.workspace, :builtin, @pending_key) do
      map when is_map(map) -> map
      _ -> %{}
    end
  end

  @doc "Applies the outcome of a supervised task back on the `MingaEditor` process."
  @spec receive_event(EditorState.t(), event()) :: EditorState.t()
  def receive_event(state, {:prepared, session_id, session, target_ref, origin, result}) do
    case result do
      {:ready, source, target} ->
        handle_prepared_ready(state, session_id, session, target_ref, source, target, origin)

      {:prompt_scratch_confirm, pending} ->
        handle_prepared_scratch_confirm(state, session_id, target_ref, pending, origin)

      {:error, :session_busy} ->
        handle_busy_move(state, session_id, target_ref, origin)

      {:error, reason} ->
        NoticeWorkflow.publish(state, format_error(reason))
    end
  end

  def receive_event(state, {:moved, session_id, target_ref, origin, result}) do
    case result do
      {:ok, canonical, created?, move_files?} ->
        state
        |> register_and_activate_project(canonical)
        |> NoticeWorkflow.publish(success_message(canonical, created?, move_files?))
        |> MingaEditor.schedule_render(16)

      {:error, :session_busy} ->
        handle_busy_move(state, session_id, target_ref, origin)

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
    with {:ok, source} <- fetch_movable_folder(session, session_id),
         {:ok, target} <- WorkingFolder.validate_move_target(input),
         :ok <- ensure_different_destination(source, target) do
      classify_prepared_move(session_id, session, source, target, origin, nil)
    end
  end

  @doc "Worker-safe preparation for a tool-approved move binding: re-validates the pinned destination and creation status."
  @spec prepare_bound_move(String.t(), pid(), MoveBinding.t()) :: prepare_result()
  def prepare_bound_move(session_id, session, %MoveBinding{} = binding) do
    with {:ok, source} <- fetch_movable_folder(session, session_id),
         :ok <- validate_bound_target(session, session_id, binding),
         :ok <- ensure_different_destination(source, binding.target, binding.identity) do
      classify_prepared_move(session_id, session, source, binding.target, :tool, binding)
    end
  end

  @doc """
  Worker-safe move execution.

  Always calls `Session.change_working_folder` BEFORE moving or deleting scratch files so a session refusal or failure leaves scratch files completely intact. When `:move_binding` is supplied in `opts`, validates the approved destination and creation status before creating directories or reconfiguring the session.
  """
  @spec execute_move_io(
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          boolean(),
          keyword()
        ) :: execute_result()
  def execute_move_io(session, source, target, move_files?, opts \\ []) when is_list(opts) do
    ops = transfer_ops_from_opts(opts)
    session_id = Keyword.get(opts, :session_id)

    call_opts =
      opts
      |> Keyword.take([:call_timeout])
      |> Keyword.put(:expected_source, source)
      |> maybe_put_expected_session_id(session_id)

    case Keyword.get(opts, :move_binding) do
      %MoveBinding{} = binding ->
        execute_bound_move_io(
          session,
          source,
          binding,
          move_files?,
          session_id,
          ops,
          call_opts
        )

      nil ->
        execute_unbound_move_io(
          session,
          source,
          target,
          move_files?,
          session_id,
          ops,
          call_opts
        )
    end
  end

  @spec maybe_put_expected_session_id(keyword(), String.t() | nil) :: keyword()
  defp maybe_put_expected_session_id(call_opts, session_id) when is_binary(session_id),
    do: Keyword.put(call_opts, :expected_session_id, session_id)

  defp maybe_put_expected_session_id(call_opts, _session_id), do: call_opts

  @spec execute_unbound_move_io(
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          boolean(),
          String.t() | nil,
          transfer_ops(),
          keyword()
        ) ::
          execute_result()
  defp execute_unbound_move_io(
         session,
         source,
         target,
         move_files?,
         session_id,
         ops,
         call_opts
       ) do
    with :ok <- verify_origin_session(session, session_id, source),
         :ok <- ensure_different_destination(source, target),
         :ok <- preflight_scratch_collision(source, target, move_files?),
         {:ok, canonical, created?} <- ensure_project_dir(target) do
      perform_unbound_move(session, source, canonical, created?, move_files?, ops, call_opts)
    end
  end

  @spec perform_unbound_move(
          pid(),
          WorkingFolder.t(),
          String.t(),
          boolean(),
          boolean(),
          transfer_ops(),
          keyword()
        ) :: execute_result()
  defp perform_unbound_move(session, source, canonical, created?, move_files?, ops, call_opts) do
    with :ok <- ensure_different_destination(source, canonical),
         {:ok, manifest} <- freeze_transfer_manifest(source, canonical, move_files?),
         new_folder <- WorkingFolder.at(canonical),
         :ok <- ensure_movable_destination(new_folder),
         :ok <-
           call_change_working_folder(
             session,
             new_folder,
             Keyword.merge(call_opts,
               transfer_manifest: manifest,
               before_commit: fn ->
                 finalize_scratch_after_move(source, canonical, move_files?, manifest, ops)
               end
             )
           ) do
      _ = cleanup_scratch_after_commit(source, canonical)
      {:ok, canonical, created?, move_files?}
    else
      {:error, {:session_outcome_lost, reason}} ->
        {:error, {:session_outcome_lost, canonical, reason}}

      {:error, {:retain_target_failure, reason}} ->
        {:error, {:retain_target_failure, reason, canonical}}

      {:error, {:rollback_persist_failed, {:retain_target_failure, reason}, persist_reason}} ->
        {:error,
         {:rollback_persist_failed, {:retain_target_failure, reason, canonical}, persist_reason}}

      {:error, _reason} = err ->
        err
    end
  end

  @spec execute_bound_move_io(
          pid(),
          WorkingFolder.t(),
          MoveBinding.t(),
          boolean(),
          String.t() | nil,
          transfer_ops(),
          keyword()
        ) :: execute_result()
  defp execute_bound_move_io(
         session,
         source,
         %MoveBinding{} = binding,
         move_files?,
         session_id,
         ops,
         call_opts
       ) do
    with :ok <- verify_origin_session(session, session_id, source),
         :ok <- ensure_session_idle_before_create(session),
         :ok <- validate_bound_target(session, session_id, binding),
         :ok <- ensure_different_destination(source, binding.target, binding.identity),
         {:ok, source_identity} <- capture_source_identity(source, move_files?),
         :ok <- preflight_scratch_collision(source, binding.target, move_files?),
         {:ok, canonical, created?, created_identity, created_parents} <-
           ensure_bound_project_dir(session, session_id, binding) do
      move_ctx = %{
        session: session,
        session_id: session_id,
        source: source,
        source_identity: source_identity,
        binding: binding,
        move_files?: move_files?,
        ops: ops,
        call_opts: call_opts
      }

      created_ctx = %{
        canonical: canonical,
        created?: created?,
        created_identity: created_identity,
        created_parents: created_parents
      }

      complete_bound_move(move_ctx, created_ctx)
    end
  end

  @spec complete_bound_move(
          %{
            session: pid(),
            session_id: String.t() | nil,
            source: WorkingFolder.t(),
            source_identity: FileIdentity.t() | nil,
            binding: MoveBinding.t(),
            move_files?: boolean(),
            ops: transfer_ops(),
            call_opts: keyword()
          },
          %{
            canonical: String.t(),
            created?: boolean(),
            created_identity: FileIdentity.t() | nil,
            created_parents: [{String.t(), FileIdentity.t()}]
          }
        ) :: execute_result()
  defp complete_bound_move(
         %{
           session: session,
           session_id: session_id,
           source: source,
           source_identity: source_identity,
           binding: binding,
           move_files?: move_files?,
           ops: ops,
           call_opts: call_opts
         },
         %{
           canonical: canonical,
           created?: created?,
           created_identity: created_identity,
           created_parents: created_parents
         }
       ) do
    target_identity = created_identity || binding.identity

    destination_binding = %{
      source_dir: WorkingFolder.root(source),
      target_dir: canonical,
      target_identity: target_identity
    }

    with :ok <- verify_directory_identity(canonical, target_identity),
         :ok <- ensure_different_destination(source, canonical, target_identity),
         {:ok, manifest} <-
           freeze_transfer_manifest(source, canonical, move_files?, target_identity),
         new_folder <- WorkingFolder.at(canonical),
         :ok <- ensure_movable_destination(new_folder),
         :ok <- verify_directory_identity(canonical, target_identity),
         :ok <-
           call_change_working_folder(
             session,
             new_folder,
             Keyword.merge(call_opts,
               move_binding: binding,
               created_identity: created_identity,
               destination_binding: destination_binding,
               transfer_manifest: manifest,
               before_commit: fn ->
                 finalize_bound_scratch_after_move(
                   source,
                   source_identity,
                   canonical,
                   target_identity,
                   move_files?,
                   manifest,
                   ops
                 )
               end
             )
           ) do
      _ = cleanup_scratch_after_commit(source, canonical)
      {:ok, canonical, created?, move_files?}
    else
      {:error, {:folder_commit_uncertain, _target, _uncertain_reason, _persist_reason}} = err ->
        err

      {:error, {:session_outcome_lost, reason}} ->
        {:error, {:session_outcome_lost, canonical, reason}}

      {:error,
       {:retain_target_failure, {:staged_cleanup_failed, _stage, :move_target_changed}} =
           retain} ->
        notify_stale_move(session, session_id, canonical)
        {:error, put_elem_target(retain, canonical)}

      {:error, {:retain_target_failure, :move_target_changed}} ->
        notify_stale_move(session, session_id, canonical)
        {:error, {:retain_target_failure, :move_target_changed, canonical}}

      {:error, {:retain_target_failure, reason}} ->
        {:error, {:retain_target_failure, reason, canonical}}

      {:error,
       {:rollback_persist_failed, {:retain_target_failure, :move_target_changed}, persist_reason}} ->
        notify_stale_move(session, session_id, canonical)

        {:error,
         {:rollback_persist_failed, {:retain_target_failure, :move_target_changed, canonical},
          persist_reason}}

      {:error, {:rollback_persist_failed, {:retain_target_failure, reason}, persist_reason}} ->
        {:error,
         {:rollback_persist_failed, {:retain_target_failure, reason, canonical}, persist_reason}}

      {:error, {:rollback_persist_failed, :move_target_changed, _}} = err ->
        if created?,
          do: rollback_created_project(canonical, created_identity, created_parents)

        notify_stale_move(session, session_id, canonical)
        err

      {:error, :move_target_changed} = err ->
        if created?,
          do: rollback_created_project(canonical, created_identity, created_parents)

        notify_stale_move(session, session_id, canonical)
        err

      {:error, reason} ->
        if created?,
          do: rollback_created_project(canonical, created_identity, created_parents)

        {:error, reason}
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

      _ = sync_directory(Path.dirname(canonical))
      _ = sync_directory(canonical)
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
    move_scratch_files(scratch_dir, target_dir, transfer_ops_from_opts([]))
  end

  @spec move_scratch_files(String.t(), String.t(), transfer_ops()) :: :ok | {:error, move_error()}
  defp move_scratch_files(scratch_dir, target_dir, ops) do
    with {:ok, manifest} <- freeze_transfer_manifest({:scratch, scratch_dir}, target_dir, true),
         :ok <- finalize_frozen_scratch_entries(scratch_dir, target_dir, manifest, ops) do
      _ = cleanup_scratch_after_commit({:scratch, scratch_dir}, target_dir)
      :ok
    end
  end

  @spec finalize_frozen_scratch_entries(
          String.t(),
          String.t(),
          %{source_dir: String.t(), target_dir: String.t(), entries: [String.t()]} | nil,
          transfer_ops()
        ) :: :ok | {:error, move_error()}
  defp finalize_frozen_scratch_entries(scratch_dir, _target_dir, nil, _ops),
    do: verify_scratch_drained(scratch_dir)

  defp finalize_frozen_scratch_entries(scratch_dir, target_dir, %{entries: entries}, ops) do
    with {:ok, _rollback} <- move_scratch_entries(scratch_dir, target_dir, entries, ops) do
      :ok
    end
  end

  @spec move_scratch_entries(String.t(), String.t(), [String.t()], transfer_ops()) ::
          {:ok, (-> :ok | :retain_target)} | {:error, move_error()}
  defp move_scratch_entries(scratch_dir, target_dir, entries, ops) do
    ctx = %{
      scratch_dir: scratch_dir,
      source_identity: nil,
      target_dir: target_dir,
      target_identity: nil,
      ops: ops
    }

    with :ok <- find_collision(entries, target_dir),
         {:ok, moved} <- transfer_entries(entries, ctx) do
      {:ok, fn -> rollback_transfer(moved, ctx) end}
    else
      {:error, reason} -> normalize_scratch_transfer_error(scratch_dir, reason)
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
  def format_error(:same_directory), do: "Conversation is already in that folder."

  def format_error(:session_changed),
    do: "Move cancelled because this conversation was replaced before execution."

  def format_error(:source_folder_changed),
    do: "Move cancelled because the conversation's working folder changed before execution."

  def format_error(:move_target_changed),
    do:
      "Destination or its creation status changed after approval; chat stayed in its original folder. Request a new move to approve it."

  def format_error({:unreviewed_edits, label}), do: unreviewed_message(label)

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

  def format_error({:folder_commit_uncertain, target_dir, _uncertain_reason, _persist_reason}),
    do:
      "Move could not be confirmed on disk; any transferred files were left at #{Project.collapse_home(target_dir)}. Reopen the conversation before continuing."

  def format_error({:session_outcome_lost, target_dir, _reason}),
    do:
      "Move could not be confirmed because the session stopped before replying; any created directory or files were left at #{Project.collapse_home(target_dir)}. Reopen the conversation before continuing."

  def format_error({:interrupted_folder_transfer, %{source_dir: src, target_dir: dst}}),
    do:
      "Previous folder move was interrupted while transferring files from #{Project.collapse_home(src)} to #{Project.collapse_home(dst)}."

  def format_error({:rollback_persist_failed, reason, persist_reason}),
    do:
      "#{format_error(reason)} Could not restore the saved conversation folder (#{inspect(persist_reason)})."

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

  @spec start_prepare_bound(EditorState.t(), String.t(), pid(), MoveBinding.t()) ::
          EditorState.t()
  defp start_prepare_bound(state, session_id, session, %MoveBinding{} = binding) do
    editor = self()

    work = fn ->
      result = prepare_bound_move(session_id, session, binding)

      send(
        editor,
        {:project_move_event, {:prepared, session_id, session, binding, :tool, result}}
      )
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
          origin(),
          MoveBinding.t() | nil
        ) :: EditorState.t()
  defp start_execute(state, session_id, session, source, target, move_files?, origin, binding) do
    editor = self()
    target_ref = binding || elem(target, 1)

    opts =
      if binding,
        do: [move_binding: binding, session_id: session_id],
        else: [session_id: session_id]

    work = fn ->
      result = execute_move_io(session, source, target, move_files?, opts)
      send(editor, {:project_move_event, {:moved, session_id, target_ref, origin, result}})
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

  @spec handle_prepared_ready(
          EditorState.t(),
          String.t(),
          pid(),
          String.t() | MoveBinding.t(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          origin()
        ) :: EditorState.t()
  defp handle_prepared_ready(state, session_id, session, target_ref, source, target, origin) do
    if conversation_busy?(state, session_id) do
      handle_busy_move(state, session_id, target_ref, origin)
    else
      binding = if origin == :tool and is_struct(target_ref, MoveBinding), do: target_ref
      start_execute(state, session_id, session, source, target, false, origin, binding)
    end
  end

  @spec handle_prepared_scratch_confirm(
          EditorState.t(),
          String.t(),
          String.t() | MoveBinding.t(),
          pending_target(),
          origin()
        ) :: EditorState.t()
  defp handle_prepared_scratch_confirm(state, session_id, target_ref, pending, origin) do
    if conversation_busy?(state, session_id) do
      handle_busy_move(state, session_id, target_ref, origin)
    else
      PromptUI.open(state, MoveToProjectConfirm,
        context: %{
          pending: pending,
          target_path: elem(pending.target, 1),
          create?: elem(pending.target, 0) == :create
        }
      )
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
    case non_empty_entries(dir) do
      [] ->
        {:ready, source, target}

      entries ->
        build_scratch_confirm(session_id, session, source, target, entries, origin, binding)
    end
  end

  defp classify_prepared_move(_session_id, _session, source, target, _origin, _binding),
    do: {:ready, source, target}

  @spec build_scratch_confirm(
          String.t(),
          pid(),
          WorkingFolder.t(),
          WorkingFolder.move_target(),
          [String.t()],
          origin(),
          MoveBinding.t() | nil
        ) :: prepare_result()
  defp build_scratch_confirm(
         session_id,
         session,
         {:scratch, dir} = source,
         target,
         entries,
         origin,
         binding
       ) do
    case maybe_check_existing_collisions(dir, target) do
      :ok ->
        pending = %{
          session: session,
          session_id: session_id,
          source: source,
          target: target,
          scratch_entries: entries,
          origin: origin
        }

        pending = if binding, do: Map.put(pending, :move_binding, binding), else: pending
        {:prompt_scratch_confirm, pending}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec fetch_movable_folder(pid(), String.t()) ::
          {:ok, WorkingFolder.t()} | {:error, move_error()}
  defp fetch_movable_folder(session, expected_session_id) do
    # minga:allow-blocking — runs inside a supervised Task worker, never on the Editor GenServer
    if Session.session_id(session) == expected_session_id do
      folder = Session.working_folder(session)

      cond do
        WorkingFolder.read_only?(folder) -> {:error, :read_only}
        is_nil(folder) -> {:error, :no_session}
        true -> {:ok, folder}
      end
    else
      {:error, :session_changed}
    end
  catch
    :exit, _reason -> {:error, :no_session}
  end

  @spec verify_origin_session(pid(), String.t() | nil, WorkingFolder.t()) ::
          :ok | {:error, :no_session | :session_changed | :source_folder_changed}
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

  @spec finalize_scratch_after_move(
          WorkingFolder.t(),
          String.t(),
          boolean(),
          %{source_dir: String.t(), target_dir: String.t(), entries: [String.t()]} | nil,
          transfer_ops()
        ) ::
          :ok | {:ok, (-> :ok | :retain_target)} | {:error, move_error()}
  defp finalize_scratch_after_move({:scratch, dir}, _canonical, true, nil, _ops),
    do: verify_scratch_drained(dir)

  defp finalize_scratch_after_move({:scratch, dir}, canonical, true, %{entries: entries}, ops),
    do: move_scratch_entries(dir, canonical, entries, ops)

  defp finalize_scratch_after_move({:scratch, _dir}, _canonical, false, _manifest, _ops), do: :ok

  defp finalize_scratch_after_move(_other, _canonical, _move_files?, _manifest, _ops), do: :ok

  @spec ensure_different_destination(
          WorkingFolder.t(),
          WorkingFolder.move_target() | String.t(),
          FileIdentity.t() | nil
        ) :: :ok | {:error, :same_directory}
  defp ensure_different_destination(source, target, target_identity \\ nil) do
    case WorkingFolder.root(source) do
      nil ->
        :ok

      source_root ->
        target_path = target_path_for_check(target)

        if same_canonical_path?(source_root, target_path) or
             same_directory_identity?(source_root, target_path, target_identity),
           do: {:error, :same_directory},
           else: :ok
    end
  end

  @spec target_path_for_check(WorkingFolder.move_target() | String.t()) :: String.t()
  defp target_path_for_check({:existing, path}), do: path
  defp target_path_for_check({:create, path}), do: path
  defp target_path_for_check(path) when is_binary(path), do: path

  @spec same_canonical_path?(String.t(), String.t()) :: boolean()
  defp same_canonical_path?(source_root, target_path) do
    with {:ok, canonical_source} <- Root.canonical_path(source_root),
         {:ok, canonical_target} <- Root.canonical_path(target_path) do
      canonical_source == canonical_target
    else
      _missing_or_error -> Path.expand(source_root) == Path.expand(target_path)
    end
  end

  @spec same_directory_identity?(String.t(), String.t(), FileIdentity.t() | nil) :: boolean()
  defp same_directory_identity?(source_root, target_path, target_identity) do
    with {:ok, source_id} <- capture_entry_identity(source_root),
         {:ok, resolved_target_id} <- resolve_target_id(target_path, target_identity) do
      source_id == resolved_target_id
    else
      _missing_or_error -> false
    end
  end

  @spec resolve_target_id(String.t(), FileIdentity.t() | nil) ::
          {:ok, FileIdentity.t()} | {:error, term()}
  defp resolve_target_id(_target_path, target_identity) when is_tuple(target_identity),
    do: {:ok, target_identity}

  defp resolve_target_id(target_path, nil), do: capture_entry_identity(target_path)

  @spec cleanup_scratch_after_commit(WorkingFolder.t(), String.t()) :: :ok
  defp cleanup_scratch_after_commit({:scratch, dir} = scratch, canonical) do
    if ensure_different_destination(scratch, canonical) == :ok do
      case WorkingFolder.cleanup_if_empty(scratch) do
        :ok -> _ = sync_directory(Path.dirname(dir))
        _other -> :ok
      end
    end

    :ok
  end

  defp cleanup_scratch_after_commit(_other, _canonical), do: :ok

  @spec ensure_session_idle_before_create(pid()) :: :ok | {:error, move_error()}
  defp ensure_session_idle_before_create(session) do
    # minga:allow-blocking — execute_bound_move_io runs in a supervised Task, never on the Editor GenServer
    case Session.status(session) do
      status when status in [:idle, :stopped, :error] -> :ok
      _active -> {:error, :session_busy}
    end
  catch
    :exit, _reason -> {:error, :no_session}
  end

  @spec capture_source_identity(WorkingFolder.t(), boolean()) ::
          {:ok, FileIdentity.t() | nil} | {:error, move_error()}
  defp capture_source_identity({:scratch, dir}, true) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory} = stat} -> {:ok, FileIdentity.from_stat(stat)}
      {:error, reason} -> {:error, {:file_move_failed, dir, reason}}
      _other -> {:error, :move_target_changed}
    end
  end

  defp capture_source_identity(_source, _move_files?), do: {:ok, nil}

  @spec finalize_bound_scratch_after_move(
          WorkingFolder.t(),
          FileIdentity.t() | nil,
          String.t(),
          FileIdentity.t() | nil,
          boolean(),
          %{source_dir: String.t(), target_dir: String.t(), entries: [String.t()]} | nil,
          transfer_ops()
        ) :: :ok | {:ok, (-> :ok | :retain_target)} | {:error, move_error()}
  defp finalize_bound_scratch_after_move(
         {:scratch, dir},
         source_identity,
         canonical,
         target_identity,
         true,
         %{entries: entries},
         ops
       )
       when is_tuple(source_identity) and is_tuple(target_identity) do
    move_bound_scratch_entries(dir, source_identity, canonical, target_identity, entries, ops)
  end

  defp finalize_bound_scratch_after_move(
         {:scratch, dir},
         source_identity,
         _canonical,
         _dst_id,
         true,
         nil,
         _ops
       )
       when is_tuple(source_identity) do
    with :ok <- verify_directory_identity(dir, source_identity) do
      verify_scratch_drained(dir)
    end
  end

  defp finalize_bound_scratch_after_move(
         source,
         _src_id,
         canonical,
         _dst_id,
         move_files?,
         manifest,
         ops
       ),
       do: finalize_scratch_after_move(source, canonical, move_files?, manifest, ops)

  @spec move_bound_scratch_entries(
          String.t(),
          FileIdentity.t(),
          String.t(),
          FileIdentity.t(),
          [String.t()],
          transfer_ops()
        ) :: {:ok, (-> :ok | :retain_target)} | {:error, move_error()}
  defp move_bound_scratch_entries(
         scratch_dir,
         source_identity,
         target_dir,
         target_identity,
         entries,
         ops
       ) do
    ctx = %{
      scratch_dir: scratch_dir,
      source_identity: source_identity,
      target_dir: target_dir,
      target_identity: target_identity,
      ops: ops
    }

    with :ok <- verify_directory_identity(scratch_dir, source_identity),
         {:ok, ^target_dir} <- Root.canonical_path(target_dir),
         :ok <- verify_directory_identity(target_dir, target_identity),
         :ok <- find_collision(entries, target_dir),
         {:ok, moved} <- transfer_entries(entries, ctx) do
      {:ok, fn -> rollback_transfer(moved, ctx) end}
    else
      {:error, reason} -> normalize_scratch_transfer_error(scratch_dir, reason)
    end
  end

  @spec normalize_scratch_transfer_error(String.t(), term()) :: {:error, move_error()}
  defp normalize_scratch_transfer_error(_scratch_dir, :move_target_changed),
    do: {:error, :move_target_changed}

  defp normalize_scratch_transfer_error(_scratch_dir, {:collision, _} = collision),
    do: {:error, collision}

  defp normalize_scratch_transfer_error(_scratch_dir, {:file_move_failed, _, _} = failure),
    do: {:error, failure}

  defp normalize_scratch_transfer_error(_scratch_dir, {:retain_target_failure, _} = retain),
    do: {:error, retain}

  defp normalize_scratch_transfer_error(scratch_dir, reason),
    do: {:error, {:file_move_failed, scratch_dir, reason}}

  @spec transfer_ops_from_opts(keyword()) :: transfer_ops()
  defp transfer_ops_from_opts(opts) do
    %{
      move_fn: Keyword.get(opts, :move_fn, &File.rename/2),
      install_fn: Keyword.get(opts, :install_fn, &File.rename/2),
      restore_fn: Keyword.get(opts, :restore_fn, &File.rename/2),
      cp_r_fn: Keyword.get(opts, :cp_r_fn, &File.cp_r/2),
      rm_rf_fn: Keyword.get(opts, :rm_rf_fn, &File.rm_rf/1),
      chmod_fn: Keyword.get(opts, :chmod_fn, &Minga.Platform.System.chmod_preserving_special/2)
    }
  end

  @spec transfer_entries([String.t()], transfer_ctx()) ::
          {:ok, [moved_entry()]} | {:error, move_error()}
  defp transfer_entries(entries, ctx) do
    entries
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn name, {:ok, moved} ->
      transfer_single_entry(name, moved, ctx)
    end)
    |> case do
      {:ok, moved} -> finish_transfer_entries(Enum.reverse(moved), ctx)
      {:error, _reason} = err -> err
    end
  end

  @spec finish_transfer_entries([moved_entry()], transfer_ctx()) ::
          {:ok, [moved_entry()]} | {:error, move_error()}
  defp finish_transfer_entries(moved, ctx) do
    with :ok <- sync_copied_destinations(moved, ctx),
         {:ok, done} <- delete_exdev_sources(moved, ctx),
         :ok <- finish_transfer_durability(done, ctx) do
      {:ok, done}
    end
  end

  @spec finish_transfer_durability([moved_entry()], transfer_ctx()) ::
          :ok | {:error, move_error()}
  defp finish_transfer_durability(done, ctx) do
    with :ok <- verify_scratch_drained(ctx.scratch_dir),
         :ok <- sync_transfer_directories(ctx) do
      :ok
    else
      {:error, reason} ->
        case rollback_transfer(done, ctx) do
          :ok -> {:error, reason}
          :retain_target -> {:error, {:retain_target_failure, reason}}
        end
    end
  end

  @spec sync_copied_destinations([moved_entry()], transfer_ctx()) ::
          :ok | {:error, move_error()}
  defp sync_copied_destinations(moved, ctx) do
    result =
      Enum.reduce_while(moved, :ok, fn
        {:copied, _src, dst, _src_id, dst_id, _digest}, :ok ->
          with :ok <- verify_optional_identity(ctx.target_dir, ctx.target_identity),
               {:ok, ^dst_id} <- capture_entry_identity(dst),
               :ok <- sync_transferred_tree(dst) do
            {:cont, :ok}
          else
            {:error, :move_target_changed} ->
              {:halt, {:error, :move_target_changed}}

            {:ok, _mismatched_id} ->
              {:halt, {:error, {:file_move_failed, dst, :destination_entry_changed}}}

            {:error, reason} ->
              {:halt, {:error, {:file_move_failed, dst, reason}}}
          end

        {:renamed, _src, _dst, _id}, :ok ->
          {:cont, :ok}
      end)

    case result do
      :ok ->
        case sync_directory(ctx.target_dir) do
          :ok ->
            :ok

          {:error, reason} ->
            rollback_sync_failure(moved, ctx, {:file_move_failed, ctx.target_dir, reason})
        end

      {:error, failure} ->
        rollback_sync_failure(moved, ctx, failure)
    end
  end

  @spec rollback_sync_failure([moved_entry()], transfer_ctx(), move_error()) ::
          {:error, move_error()}
  defp rollback_sync_failure(moved, ctx, failure) do
    case rollback_transfer(moved, ctx) do
      :ok -> {:error, failure}
      :retain_target -> {:error, {:retain_target_failure, failure}}
    end
  end

  @spec sync_transfer_directories(transfer_ctx()) :: :ok | {:error, move_error()}
  defp sync_transfer_directories(ctx) do
    with :ok <- sync_dir_result(ctx.target_dir) do
      sync_dir_result(ctx.scratch_dir)
    end
  end

  @spec sync_dir_result(String.t()) :: :ok | {:error, {:file_move_failed, String.t(), term()}}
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
      {:error, _reason} = error -> error
    end
  end

  @spec sync_directory_tree(String.t()) :: :ok | {:error, term()}
  defp sync_directory_tree(dir) do
    with {:ok, children} <- File.ls(dir),
         :ok <- sync_directory_children(dir, children) do
      sync_directory(dir)
    end
  end

  @spec sync_directory_children(String.t(), [String.t()]) :: :ok | {:error, term()}
  defp sync_directory_children(dir, children) do
    Enum.reduce_while(children, :ok, fn name, :ok ->
      case sync_transferred_tree(Path.join(dir, name)) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @spec sync_regular_file(String.t()) :: :ok | {:error, term()}
  defp sync_regular_file(path) do
    case :file.open(String.to_charlist(path), [:read, :raw]) do
      {:ok, io} ->
        result = :file.sync(io)
        _closed = :file.close(io)
        result

      {:error, _reason} = error ->
        error
    end
  end

  @spec sync_directory(String.t()) :: :ok | {:error, term()}
  defp sync_directory(dir) do
    case :file.open(String.to_charlist(dir), [:read, :raw, :directory]) do
      {:ok, io} ->
        result = :file.sync(io)
        _closed = :file.close(io)
        result

      {:error, _reason} = error ->
        error
    end
  end

  @spec verify_scratch_drained(String.t()) :: :ok | {:error, move_error()}
  defp verify_scratch_drained(scratch_dir) do
    case File.ls(scratch_dir) do
      {:ok, []} ->
        :ok

      {:ok, remaining} ->
        {:error, {:file_move_failed, scratch_dir, {:unexpected_entries, Enum.sort(remaining)}}}

      {:error, reason} ->
        {:error, {:file_move_failed, scratch_dir, reason}}
    end
  end

  @spec freeze_transfer_manifest(
          WorkingFolder.t(),
          String.t(),
          boolean(),
          FileIdentity.t() | nil
        ) ::
          {:ok, transfer_manifest() | nil} | {:error, move_error()}
  defp freeze_transfer_manifest(source, canonical, move_files?, target_identity \\ nil)

  defp freeze_transfer_manifest({:scratch, dir}, canonical, true, target_identity) do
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

  defp freeze_transfer_manifest(_source, _canonical, _move_files?, _target_identity),
    do: {:ok, nil}

  @spec put_elem_target({:retain_target_failure, term()}, String.t()) ::
          {:retain_target_failure, term(), String.t()}
  defp put_elem_target({:retain_target_failure, reason}, canonical),
    do: {:retain_target_failure, reason, canonical}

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

  @spec delete_exdev_sources([moved_entry()], transfer_ctx()) :: :ok | {:error, move_error()}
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
        ) ::
          {:error, move_error()}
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
        ) ::
          :ok | {:error, term()}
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
        ) ::
          :ok | :retain_target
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
        ) ::
          :ok | :retain_target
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
        ) ::
          :ok | :retain_target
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
          FileIdentity.t(),
          binary(),
          transfer_ops()
        ) ::
          :ok | :retain_target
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

  @spec ensure_movable_destination(WorkingFolder.t()) :: :ok | {:error, :invalid_folder}
  defp ensure_movable_destination(folder) do
    if WorkingFolder.available?(folder), do: :ok, else: {:error, :invalid_folder}
  end

  @spec call_change_working_folder(pid(), WorkingFolder.t(), keyword()) :: :ok | {:error, term()}
  defp call_change_working_folder(session, new_folder, opts) do
    outcome_ref = make_ref()
    monitor_ref = Process.monitor(session)
    call_opts = Keyword.put(opts, :outcome_listener, {self(), outcome_ref})

    result =
      try do
        Session.change_working_folder(session, new_folder, call_opts)
      catch
        :exit, {:timeout, _} ->
          await_folder_change_outcome(monitor_ref, outcome_ref)

        :exit, {:noproc, _} ->
          {:error, :no_session}

        :exit, reason ->
          {:error, {:session_outcome_lost, reason}}
      end

    Process.demonitor(monitor_ref, [:flush])
    flush_folder_change_outcome(outcome_ref)
    result
  end

  @spec await_folder_change_outcome(reference(), reference()) :: :ok | {:error, term()}
  defp await_folder_change_outcome(monitor_ref, outcome_ref) do
    receive do
      {:working_folder_change_outcome, ^outcome_ref, reply} ->
        reply

      {:DOWN, ^monitor_ref, :process, _pid, reason} ->
        {:error, {:session_outcome_lost, reason}}
    end
  end

  @spec flush_folder_change_outcome(reference()) :: :ok
  defp flush_folder_change_outcome(outcome_ref) do
    receive do
      {:working_folder_change_outcome, ^outcome_ref, _reply} -> :ok
    after
      0 -> :ok
    end
  end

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

  @spec ensure_bound_project_dir(pid(), String.t() | nil, MoveBinding.t()) ::
          {:ok, String.t(), boolean(), FileIdentity.t() | nil, [{String.t(), FileIdentity.t()}]}
          | {:error, move_error()}
  defp ensure_bound_project_dir(
         session,
         session_id,
         %MoveBinding{create?: false, canonical_path: canonical} = binding
       ) do
    with :ok <- validate_bound_target(session, session_id, binding) do
      {:ok, canonical, false, nil, []}
    end
  end

  defp ensure_bound_project_dir(
         session,
         session_id,
         %MoveBinding{create?: true, canonical_path: canonical, ancestor: ancestor} = binding
       ) do
    with :ok <- validate_bound_target(session, session_id, binding),
         {:ok, parent_dir, parent_id, created_parents} <-
           ensure_canonical_parent(session, session_id, canonical, ancestor) do
      create_bound_leaf(session, session_id, canonical, parent_dir, parent_id, created_parents)
    end
  end

  @spec create_bound_leaf(
          pid(),
          String.t() | nil,
          String.t(),
          String.t(),
          FileIdentity.t(),
          [{String.t(), FileIdentity.t()}]
        ) ::
          {:ok, String.t(), true, FileIdentity.t(), [{String.t(), FileIdentity.t()}]}
          | {:error, move_error()}
  defp create_bound_leaf(session, session_id, canonical, parent_dir, parent_id, created_parents) do
    with :ok <- verify_directory_identity(parent_dir, parent_id),
         {:ok, created_identity} <- mkdir_exclusive_and_pin(canonical),
         :ok <- verify_directory_identity(parent_dir, parent_id),
         :ok <- verify_directory_identity(canonical, created_identity) do
      run_git_init_and_verify(
        session,
        session_id,
        canonical,
        created_identity,
        created_parents
      )
    else
      {:error, {:mkdir_failed, _, _}} = err ->
        rollback_created_dirs(created_parents)
        err

      {:error, :move_target_changed} ->
        rollback_created_dirs(created_parents)
        notify_stale_move(session, session_id, canonical)
        {:error, :move_target_changed}
    end
  end

  @spec run_git_init_and_verify(
          pid(),
          String.t() | nil,
          String.t(),
          FileIdentity.t(),
          [{String.t(), FileIdentity.t()}]
        ) ::
          {:ok, String.t(), true, FileIdentity.t(), [{String.t(), FileIdentity.t()}]}
          | {:error, move_error()}
  defp run_git_init_and_verify(session, session_id, canonical, created_identity, created_parents) do
    with {:ok, ^canonical} <- Root.canonical_path(canonical),
         :ok <- verify_directory_identity(canonical, created_identity),
         :ok <- git_init(canonical),
         :ok <- verify_directory_identity(canonical, created_identity),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(Path.join(canonical, ".git")),
         :ok <- sync_directory(canonical),
         :ok <- sync_directory(Path.dirname(canonical)) do
      {:ok, canonical, true, created_identity, created_parents}
    else
      {:error, {:git_init_failed, _, _}} = err ->
        err

      _changed ->
        rollback_created_project(canonical, created_identity, created_parents)
        notify_stale_move(session, session_id, canonical)
        {:error, :move_target_changed}
    end
  end

  # Walks down from the pinned existing ancestor segment by segment using exclusive mkdir/1 so no
  # newly added intermediate segment can be replaced by a symlink before descending.
  # Pure Elixir cannot issue POSIX openat/mkdirat O_NOFOLLOW; the residual window between mkdir/1 and
  # lstat/1 on each segment is closed by verifying identity before and after descending and before git init.
  @spec ensure_canonical_parent(
          pid(),
          String.t() | nil,
          String.t(),
          {String.t(), FileIdentity.t()} | nil
        ) ::
          {:ok, String.t(), FileIdentity.t(), [{String.t(), FileIdentity.t()}]}
          | {:error, move_error()}
  defp ensure_canonical_parent(session, session_id, canonical, {ancestor_dir, ancestor_id}) do
    parent_dir = Path.dirname(canonical)

    with :ok <- verify_directory_identity(ancestor_dir, ancestor_id),
         {:ok, segments} <- missing_parent_segments(ancestor_dir, parent_dir),
         {:ok, final_id, created} <-
           create_parent_segments(segments, ancestor_dir, ancestor_id, []),
         {:ok, ^parent_dir} <- Root.canonical_path(parent_dir),
         :ok <- verify_directory_identity(parent_dir, final_id) do
      {:ok, parent_dir, final_id, created}
    else
      {:error, {:mkdir_failed_with_rollback, created, err}} ->
        rollback_created_dirs(created)
        err

      {:error, {:stale_with_rollback, created}} ->
        rollback_created_dirs(created)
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

  @spec create_parent_segments(
          [String.t()],
          String.t(),
          FileIdentity.t(),
          [{String.t(), FileIdentity.t()}]
        ) ::
          {:ok, FileIdentity.t(), [{String.t(), FileIdentity.t()}]}
          | {:error,
             {:stale_with_rollback, [{String.t(), FileIdentity.t()}]}
             | {:mkdir_failed_with_rollback, [{String.t(), FileIdentity.t()}], move_error()}}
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
        created_directory_identity(dir)

      {:error, :eexist} ->
        {:error, :move_target_changed}

      {:error, reason} ->
        {:error, {:mkdir_failed, dir, reason}}
    end
  end

  @spec verify_directory_identity(String.t(), FileIdentity.t()) ::
          :ok | {:error, :move_target_changed}
  defp verify_directory_identity(dir, expected_id) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        if FileIdentity.from_stat(stat) == expected_id,
          do: :ok,
          else: {:error, :move_target_changed}

      _changed ->
        {:error, :move_target_changed}
    end
  end

  @spec rollback_created_project(String.t(), FileIdentity.t(), [{String.t(), FileIdentity.t()}]) ::
          :ok
  defp rollback_created_project(canonical, created_identity, created_parents) do
    if verify_directory_identity(canonical, created_identity) == :ok do
      remove_created_leaf_dir(canonical)
    end

    rollback_created_dirs(created_parents)
  end

  @spec remove_created_leaf_dir(String.t()) :: :ok
  defp remove_created_leaf_dir(canonical) do
    case File.ls(canonical) do
      {:ok, []} ->
        _ = File.rmdir(canonical)

      {:ok, [".git"]} ->
        remove_created_git_dir(Path.join(canonical, ".git"))
        _ = File.rmdir(canonical)

      _populated_or_error ->
        :ok
    end

    :ok
  end

  @spec remove_created_git_dir(String.t()) :: :ok
  defp remove_created_git_dir(git_dir) do
    if match?({:ok, %File.Stat{type: :directory}}, File.lstat(git_dir)),
      do: _ = File.rm_rf(git_dir)

    :ok
  end

  @spec rollback_created_dirs([{String.t(), FileIdentity.t()}]) :: :ok
  defp rollback_created_dirs(created) do
    Enum.each(created, fn {dir, expected_id} ->
      if verify_directory_identity(dir, expected_id) == :ok do
        _ = File.rmdir(dir)
      end
    end)

    :ok
  end

  @spec created_directory_identity(String.t()) ::
          {:ok, FileIdentity.t()} | {:error, :move_target_changed}
  defp created_directory_identity(canonical) do
    case File.lstat(canonical) do
      {:ok, %File.Stat{type: :directory} = stat} -> {:ok, FileIdentity.from_stat(stat)}
      _changed -> {:error, :move_target_changed}
    end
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

  @spec handle_busy_move(EditorState.t(), String.t(), String.t() | MoveBinding.t(), origin()) ::
          EditorState.t()
  defp handle_busy_move(state, session_id, %MoveBinding{} = binding, :tool) do
    state = put_pending_tool_move(state, session_id, binding)

    case resolve_local_session(state, session_id) do
      session when is_pid(session) ->
        if conversation_busy?(state, session_id),
          do: state,
          else: maybe_retry_idle_move(state, session_id, session)

      nil ->
        state
    end
  end

  defp handle_busy_move(state, _session_id, _target_path, :prompt),
    do: NoticeWorkflow.publish(state, @busy_message)

  # Retries at most once when :idle arrived ahead of :session_busy so stale status cannot spin.
  @spec maybe_retry_idle_move(EditorState.t(), String.t(), pid()) :: EditorState.t()
  defp maybe_retry_idle_move(state, session_id, session) do
    retried = idle_retried_sessions(state)

    if MapSet.member?(retried, session_id) do
      state
    else
      state
      |> put_idle_retried_sessions(MapSet.put(retried, session_id))
      |> run_pending_for_session(session_id, session)
    end
  end

  @spec idle_retried_sessions(EditorState.t()) :: MapSet.t(String.t())
  defp idle_retried_sessions(state) do
    case MingaEditor.Session.State.get_feature_state(state.workspace, :builtin, @idle_retried_key) do
      %MapSet{} = set -> set
      _other -> MapSet.new()
    end
  end

  @spec clear_idle_retry(EditorState.t(), String.t()) :: EditorState.t()
  defp clear_idle_retry(state, session_id) do
    retried = idle_retried_sessions(state)

    if MapSet.member?(retried, session_id),
      do: put_idle_retried_sessions(state, MapSet.delete(retried, session_id)),
      else: state
  end

  @spec put_idle_retried_sessions(EditorState.t(), MapSet.t(String.t())) :: EditorState.t()
  defp put_idle_retried_sessions(state, set) do
    workspace =
      if MapSet.size(set) == 0 do
        MingaEditor.Session.State.drop_feature_state(state.workspace, :builtin, @idle_retried_key)
      else
        MingaEditor.Session.State.put_feature_state(
          state.workspace,
          :builtin,
          @idle_retried_key,
          set
        )
      end

    %{state | workspace: workspace}
  end

  @spec run_pending_for_session(EditorState.t(), String.t(), pid()) :: EditorState.t()
  defp run_pending_for_session(state, session_id, session_pid) do
    case pop_pending_tool_move(state, session_id) do
      {nil, state} ->
        state

      {%MoveBinding{} = binding, state} ->
        cond do
          node(session_pid) != node() ->
            state

          unreviewed_edits?(state, session_id) ->
            NoticeWorkflow.publish(state, unreviewed_message(active_project_label(state)))

          true ->
            start_prepare_bound(state, session_id, session_pid, binding)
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
        case find_task_by_session_id(state, session_id) do
          %TaskEntry{pid: session} when is_pid(session) and node(session) == node() -> session
          _ -> nil
        end
    end
  end

  @spec session_id_for_pid(EditorState.t(), pid()) :: String.t() | nil
  defp session_id_for_pid(state, session_pid) do
    case Conversations.id_for_session(state, session_pid) do
      id when is_binary(id) ->
        id

      nil ->
        case Tasks.fetch(state.agent_connection.tasks, session_pid) do
          {:ok, %TaskEntry{task_id: id}} when is_binary(id) -> id
          _ -> nil
        end
    end
  end

  @spec find_task_by_session_id(EditorState.t(), String.t()) :: TaskEntry.t() | nil
  defp find_task_by_session_id(state, session_id) do
    state.agent_connection.tasks.entries
    |> Map.values()
    |> Enum.find(&(&1.task_id == session_id))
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
      {:ok, %Conversation{status: status}} ->
        status not in [:idle, :stopped, :error]

      :error ->
        case find_task_by_session_id(state, session_id) do
          %TaskEntry{status: status} -> status not in [:idle, :stopped, :error]
          nil -> false
        end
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

  @spec put_pending_tool_move(EditorState.t(), String.t(), MoveBinding.t()) :: EditorState.t()
  defp put_pending_tool_move(state, session_id, %MoveBinding{} = binding) do
    updated = Map.put(pending_tool_moves(state), session_id, binding)

    workspace =
      MingaEditor.Session.State.put_feature_state(
        state.workspace,
        :builtin,
        @pending_key,
        updated
      )

    %{state | workspace: workspace}
  end

  @spec pop_pending_tool_move(EditorState.t(), String.t()) ::
          {MoveBinding.t() | nil, EditorState.t()}
  defp pop_pending_tool_move(state, session_id) do
    {binding, remaining} = Map.pop(pending_tool_moves(state), session_id)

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

    {binding, %{state | workspace: workspace}}
  end
end
