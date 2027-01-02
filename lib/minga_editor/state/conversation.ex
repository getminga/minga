defmodule MingaEditor.State.Conversation do
  @moduledoc "Editor presentation and attachment for one SessionManager identity."

  alias MingaAgent.EventLog.EventRecord
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.UIState
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.State.Launchpad

  @type id :: String.t()
  @type t :: %__MODULE__{
          id: id(),
          opened_order: non_neg_integer(),
          session: pid() | nil,
          status: MingaEditor.State.Agent.display_status(),
          remote_session: RemoteSession.t() | nil,
          remote_driver: MingaEditor.Remote.SessionClient.Attachment.t() | nil,
          ui: UIState.t(),
          provider_id: String.t() | nil,
          initial_model_selection: MingaAgent.ModelSelection.t() | nil,
          pending_home_draft: Launchpad.composer_submission() | nil,
          pending_home_draft_session: pid() | nil,
          restored_home_draft_error: String.t() | nil,
          project_root: String.t() | nil,
          working_folder: WorkingFolder.t() | nil,
          read_only_peek: String.t() | nil,
          launch_folder: WorkingFolder.launch_selection(),
          pending_catchup_events: [EventRecord.t()],
          arrival_pending?: boolean(),
          command_help_origin: MingaEditor.Agent.CommandHelp.origin() | nil,
          command_help_grant: MingaAgent.CommandHelp.t() | nil
        }

  @enforce_keys [:id, :ui]
  @derive {Inspect, except: [:command_help_origin, :command_help_grant]}
  defstruct [
    :id,
    :ui,
    :session,
    :remote_session,
    :remote_driver,
    :provider_id,
    :initial_model_selection,
    :pending_home_draft,
    :pending_home_draft_session,
    :restored_home_draft_error,
    :project_root,
    :working_folder,
    :read_only_peek,
    :command_help_origin,
    :command_help_grant,
    opened_order: 0,
    status: :idle,
    arrival_pending?: false,
    launch_folder: {{:unavailable, :not_recorded}, nil},
    pending_catchup_events: []
  ]

  @spec new(id(), UIState.t(), String.t() | nil) :: t()
  def new(id, %UIState{} = ui, project_root \\ nil) when is_binary(id),
    do: %__MODULE__{id: id, ui: ui, project_root: project_root}

  @doc "Marks whether a background-restored conversation still owes ordered arrival when focused."
  @spec mark_arrival_pending(t(), boolean()) :: t()
  def mark_arrival_pending(%__MODULE__{} = conversation, pending?) when is_boolean(pending?),
    do: %{conversation | arrival_pending?: pending?}

  @doc false
  @spec attach_command_help(
          t(),
          MingaEditor.Agent.CommandHelp.origin() | nil,
          MingaAgent.CommandHelp.t() | nil
        ) :: t()
  def attach_command_help(%__MODULE__{} = conversation, origin, grant),
    do: %{conversation | command_help_origin: origin, command_help_grant: grant}

  @doc "Records where this conversation falls in the order the editor opened them."
  @spec set_opened_order(t(), non_neg_integer()) :: t()
  def set_opened_order(%__MODULE__{} = conversation, order),
    do: %{conversation | opened_order: order}

  @doc "Retains the launch selection, including its captured canonical source root, for a local start or retry."
  @spec pin_launch_folder(t(), WorkingFolder.launch_selection()) :: t()
  def pin_launch_folder(
        %__MODULE__{} = conversation,
        {{_, _} = folder, {:ok, root, _}} = selection
      ),
      do: %{conversation | launch_folder: selection, project_root: root, working_folder: folder}

  def pin_launch_folder(%__MODULE__{} = conversation, {folder, _identity} = selection),
    do: %{conversation | launch_folder: selection, project_root: nil, working_folder: folder}

  @doc "Records the chat's confirmed working folder without changing it while a move is pending or failed."
  @spec set_working_folder(t(), WorkingFolder.t() | nil) :: t()
  def set_working_folder(%__MODULE__{working_folder: folder} = conversation, folder),
    do: conversation

  def set_working_folder(%__MODULE__{} = conversation, folder),
    do: %{conversation | working_folder: folder}

  @doc "Extracts a validated working folder from an editor snapshot, or nil when absent."
  @spec snapshot_working_folder(term()) :: WorkingFolder.t() | nil
  def snapshot_working_folder(%{working_folder: {kind, root} = folder})
      when kind in [:project, :folder, :scratch] and is_binary(root) and root != "",
      do: folder

  def snapshot_working_folder(%{working_folder: {:unavailable, _reason} = unavailable}),
    do: unavailable

  def snapshot_working_folder(_snapshot), do: nil

  @spec in_project(t(), String.t() | nil) :: t()
  def in_project(%__MODULE__{project_root: root} = conversation, root), do: conversation

  def in_project(%__MODULE__{} = conversation, root), do: %{conversation | project_root: root}

  @doc "Marks or clears whether this conversation was opened as a cross-project read-only peek."
  @spec set_read_only_peek(t(), String.t() | nil) :: t()
  def set_read_only_peek(%__MODULE__{read_only_peek: project} = conversation, project),
    do: conversation

  def set_read_only_peek(%__MODULE__{} = conversation, project)
      when is_binary(project) or is_nil(project),
      do: %{conversation | read_only_peek: project}

  @doc "Records the explicit provider ID requested when starting this conversation."
  @spec set_provider_id(t(), String.t() | nil) :: t()
  def set_provider_id(%__MODULE__{} = conversation, provider_id),
    do: %{conversation | provider_id: provider_id}

  @doc "Preserves the exact model selection requested when starting this conversation."
  @spec set_initial_model_selection(t(), MingaAgent.ModelSelection.t() | nil) :: t()
  def set_initial_model_selection(%__MODULE__{} = conversation, selection),
    do: %{conversation | initial_model_selection: selection}

  @doc "Tracks or clears an unsent Home draft waiting on the originating Session's initial provider outcome."
  @spec set_pending_home_draft(t(), Launchpad.composer_submission() | nil) :: t()
  def set_pending_home_draft(%__MODULE__{} = conversation, nil),
    do: %{conversation | pending_home_draft: nil, pending_home_draft_session: nil}

  def set_pending_home_draft(%__MODULE__{session: session} = conversation, draft),
    do: %{
      conversation
      | pending_home_draft: draft,
        pending_home_draft_session: session,
        restored_home_draft_error: nil
    }

  @spec set_pending_home_draft(t(), Launchpad.composer_submission(), pid()) :: t()
  def set_pending_home_draft(%__MODULE__{} = conversation, draft, session)
      when is_pid(session),
      do: %{
        conversation
        | pending_home_draft: draft,
          pending_home_draft_session: session,
          restored_home_draft_error: nil
      }

  @doc "Keeps an unsent image prompt on its conversation until Home can accept it again."
  @spec retain_home_image_draft(t(), Launchpad.image_prompt()) :: t()
  def retain_home_image_draft(%__MODULE__{} = conversation, draft),
    do: %{conversation | pending_home_draft: draft, pending_home_draft_session: nil}

  @doc "Records the error reason associated with a restored pending Home draft."
  @spec set_restored_home_draft_error(t(), String.t()) :: t()
  def set_restored_home_draft_error(%__MODULE__{} = conversation, reason)
      when is_binary(reason) and reason != "",
      do: %{conversation | restored_home_draft_error: reason}

  @doc "Clears any retained error reason from a restored pending Home draft."
  @spec clear_restored_home_draft_error(t()) :: t()
  def clear_restored_home_draft_error(%__MODULE__{restored_home_draft_error: nil} = conversation),
    do: conversation

  def clear_restored_home_draft_error(%__MODULE__{} = conversation),
    do: %{conversation | restored_home_draft_error: nil}

  @doc "Clears a retained restored-draft error only for its currently attached Session."
  @spec clear_restored_home_draft_error(t(), pid() | nil) :: t()
  def clear_restored_home_draft_error(%__MODULE__{session: session} = conversation, session)
      when is_pid(session),
      do: clear_restored_home_draft_error(conversation)

  def clear_restored_home_draft_error(%__MODULE__{} = conversation, _session), do: conversation

  @doc "Clears a pending Home draft only when settled by its originating Session."
  @spec clear_pending_home_draft(t(), pid() | nil) :: t()
  def clear_pending_home_draft(
        %__MODULE__{pending_home_draft_session: session} = conversation,
        session
      )
      when is_pid(session),
      do: set_pending_home_draft(conversation, nil)

  def clear_pending_home_draft(%__MODULE__{} = conversation, _session), do: conversation

  @spec attach(t(), pid()) :: t()
  def attach(%__MODULE__{} = conversation, session) when is_pid(session),
    do: %{conversation | session: session}

  @spec session_ended(t(), :idle | :error) :: t()
  def session_ended(%__MODULE__{} = conversation, status),
    do: %{
      conversation
      | session: nil,
        status: status,
        remote_driver: nil,
        restored_home_draft_error: nil
    }

  @spec refresh_session_pid(t(), pid(), pid()) :: t()
  def refresh_session_pid(%__MODULE__{session: previous} = conversation, previous, replacement),
    do: attach(conversation, replacement)

  def refresh_session_pid(%__MODULE__{} = conversation, _previous, _replacement), do: conversation

  @spec set_remote_session(t(), RemoteSession.t() | nil) :: t()
  def set_remote_session(%__MODULE__{} = conversation, remote_session),
    do: %{conversation | remote_session: remote_session}

  @spec set_remote_driver(t(), MingaEditor.Remote.SessionClient.Attachment.t() | nil) :: t()
  def set_remote_driver(%__MODULE__{} = conversation, driver),
    do: %{conversation | remote_driver: driver}

  @spec set_status(t(), MingaEditor.State.Agent.display_status()) :: t()
  def set_status(%__MODULE__{} = conversation, status), do: %{conversation | status: status}

  @spec set_ui(t(), UIState.t()) :: t()
  def set_ui(%__MODULE__{} = conversation, %UIState{} = ui), do: %{conversation | ui: ui}

  @spec set_pending_catchup_events(t(), [EventRecord.t()]) :: t()
  def set_pending_catchup_events(%__MODULE__{} = conversation, events),
    do: %{conversation | pending_catchup_events: events}

  @spec render_snapshot(t()) :: t()
  def render_snapshot(%__MODULE__{ui: ui} = conversation),
    do: %{set_ui(conversation, UIState.render_snapshot(ui)) | remote_driver: nil}

  @spec retire_prompt_buffer(t(), pid()) :: t()
  def retire_prompt_buffer(%__MODULE__{ui: ui} = conversation, pid),
    do: set_ui(conversation, MingaEditor.Agent.PromptBuffer.retire(ui, pid))
end
