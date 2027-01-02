defmodule MingaEditor.State do
  @moduledoc """
  Immutable root value for the single Editor GenServer.

  Each field belongs to a designated owner. This module retains only pure
  transitions whose invariant atomically
  spans at least two top-level owners; process, registry, persistence, logging,
  rendering, and service work belongs to focused workflows around these
  transitions.
  """

  alias MingaEditor.FeatureState
  alias MingaEditor.Renderer.ReceiptProjection
  alias MingaEditor.Renderer.RenderReceipt
  alias MingaEditor.Renderer.WindowObservation
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Entry
  alias MingaEditor.Shell.Identity, as: ShellIdentity
  alias MingaEditor.Shell.Runtime, as: ShellRuntime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.Appearance
  alias MingaEditor.State.BufferLifecycle
  alias MingaEditor.State.BufferLifecycle.FileIdentities
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.Frontend, as: FrontendState
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.Launchpad
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Operation
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.Parser, as: ParserState
  alias MingaEditor.State.Pins
  alias MingaEditor.State.Remote
  alias MingaEditor.State.Render, as: RenderState
  alias MingaEditor.State.RenderCorrelation
  alias MingaEditor.State.Session, as: EditorSessionState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar
  alias MingaEditor.UI.Theme

  @typedoc "Line number display style."
  @type line_number_style :: :hybrid | :absolute | :relative | :none

  @typedoc "A document highlight range from the LSP server."
  @type document_highlight :: Minga.LSP.DocumentHighlight.t()

  @typedoc "Transient Cmd/Ctrl-hover go-to-definition link range, or nil."
  @type cmd_hover_link :: SessionState.cmd_hover_link()

  @typedoc "Re-export of `Minga.Keymap.server/0` for editor-state callers."
  @type keymap_server :: Minga.Keymap.server()

  @typedoc "Re-export of `Minga.Config.Options.server/0` for editor-state callers."
  @type options_server :: Minga.Config.Options.server()

  @typedoc "Event bus registry used by this editor instance."
  @type events_registry :: Minga.Events.registry()

  @type backend :: FrontendState.backend()
  @type rendering_policy :: FrontendState.rendering_policy()
  @type shell_state :: MingaEditor.Shell.shell_state()

  @typedoc "Focused result from a pure buffer-registration transition."
  @type buffer_registration_result :: :already_registered | {:monitor, pid()}

  @typedoc "Focused result from a pure tab-switch transition."
  @type tab_switch_result :: :unchanged | {:switched, Tab.t()}

  @type render_receipt_result ::
          :applied | {:stale, RenderCorrelation.freshness_reason() | :shell_identity}

  @enforce_keys [:workspace]
  defstruct workspace: nil,
            shell_runtime: ShellRuntime.new(ShellRuntime.default_entry(), %ShellState{}),
            frontend: %FrontendState{},
            render: %RenderState{},
            parser: %ParserState{},
            agent_connection: %AgentConnection{},
            conversations: %{},
            last_conversation: nil,
            interaction: %Interaction{},
            extension_surfaces: %ExtensionSurfaces{},
            buffer_lifecycle: %BufferLifecycle{},
            session: %EditorSessionState{},
            effect_scheduler: nil,
            feedback: %Feedback{},
            lsp: %LSPState{},
            remote: %Remote{},
            appearance: %Appearance{},
            pins: %Pins{root: nil}

  @type t :: %__MODULE__{
          workspace: SessionState.t(),
          shell_runtime: ShellRuntime.t(),
          frontend: FrontendState.t(),
          render: RenderState.t(),
          parser: ParserState.t(),
          agent_connection: AgentConnection.t(),
          conversations: Conversations.t(),
          last_conversation: MingaEditor.State.Conversation.id() | nil,
          interaction: Interaction.t(),
          extension_surfaces: ExtensionSurfaces.t(),
          buffer_lifecycle: BufferLifecycle.t(),
          session: EditorSessionState.t(),
          effect_scheduler: GenServer.server() | nil,
          feedback: Feedback.t(),
          lsp: LSPState.t(),
          remote: Remote.t(),
          appearance: Appearance.t(),
          pins: Pins.t()
        }

  @doc """
  The pinned files of the project the editor works in.

  Pins belong to a project root. After a project switch, the previous project's pins are not this project's, so this returns no pins until `MingaEditor.PinWorkflow.ensure_loaded/1` installs the new project's own.
  """
  @spec pins(t()) :: Pins.t()
  def pins(%__MODULE__{pins: pins, workspace: workspace}),
    do: Pins.for_project(pins, SessionState.project_root(workspace), [])

  @doc "Installs the project's pinned files, after a pin or unpin or when a project's saved pins are read."
  @spec put_pins(t(), Pins.t()) :: t()
  def put_pins(%__MODULE__{} = state, %Pins{} = pins), do: %{state | pins: pins}

  @doc "Installs the OTP correlation collection for in-file Keep requests."
  @spec put_keep_requests(t(), :gen_server.request_id_collection() | nil) :: t()
  def put_keep_requests(%__MODULE__{} = state, requests),
    do: %{state | interaction: Interaction.put_keep_requests(state.interaction, requests)}

  @doc "Installs the exact confirmed Save As owner and the physical input it holds."
  @spec put_confirmed_save(
          t(),
          pid(),
          MingaEditor.Shell.Traditional.InFileReview.save_state() | nil
        ) :: t()
  def put_confirmed_save(%__MODULE__{} = state, buffer, entry),
    do: %{state | interaction: Interaction.put_confirmed_save(state.interaction, buffer, entry)}

  @doc "Reserves Buffers under the exact request that owns each review receipt."
  @spec reserve_review_writer(t(), reference() | pid(), %{pid() => Path.t()}) :: t()
  def reserve_review_writer(%__MODULE__{} = state, owner, files),
    do: %{state | interaction: Interaction.reserve_review_writer(state.interaction, owner, files)}

  @doc "Releases a settled writer and returns its queued disk notifications."
  @spec settle_review_writer(t(), reference() | pid()) :: {list(), t()}
  def settle_review_writer(%__MODULE__{} = state, owner) do
    {events, interaction} = Interaction.settle_review_writer(state.interaction, owner)
    {events, %{state | interaction: interaction}}
  end

  @doc "Coalesces an exact accepted operation until the review write settles."
  @spec hold_review_operation(t(), term(), (t() -> t())) :: t()
  def hold_review_operation(%__MODULE__{} = state, key, resume),
    do: %{state | interaction: Interaction.hold_review_operation(state.interaction, key, resume)}

  @doc "Takes pending review operations in admission order."
  @spec take_review_operations(t()) :: {[{term(), (t() -> t())}], t()}
  def take_review_operations(%__MODULE__{} = state) do
    {operations, interaction} = Interaction.take_review_operations(state.interaction)
    {operations, %{state | interaction: interaction}}
  end

  @doc "Installs the shared quickfix list in this editor."
  @spec put_quickfix(t(), MingaEditor.Quickfix.t()) :: t()
  def put_quickfix(%__MODULE__{} = state, list),
    do: %{state | interaction: Interaction.put_quickfix(state.interaction, list)}

  @doc "Records an in-flight composer raw image drop attempt keyed by preparation `ref`."
  @spec put_pending_data_drop(t(), reference(), MingaEditor.Agent.ImageAttach.attempt()) :: t()
  def put_pending_data_drop(%__MODULE__{} = state, ref, attempt),
    do: %{state | interaction: Interaction.put_pending_data_drop(state.interaction, ref, attempt)}

  @doc "Takes the pending composer raw image drop attempt for `ref` once preparation completes."
  @spec take_pending_data_drop(t(), reference()) ::
          {:ok, MingaEditor.Agent.ImageAttach.attempt(), t()} | :none
  def take_pending_data_drop(%__MODULE__{} = state, ref) do
    case Interaction.take_pending_data_drop(state.interaction, ref) do
      {:ok, attempt, interaction} -> {:ok, attempt, %{state | interaction: interaction}}
      :none -> :none
    end
  end

  @doc "Records an in-flight Home composer raw image drop entry keyed by preparation `ref`."
  @spec put_pending_home_drop(
          t(),
          reference(),
          {non_neg_integer(), non_neg_integer(), MingaEditor.Effects.HomeImageDrop.provenance()}
        ) :: t()
  def put_pending_home_drop(%__MODULE__{} = state, ref, entry),
    do: %{state | interaction: Interaction.put_pending_home_drop(state.interaction, ref, entry)}

  @doc "Takes the pending Home composer raw image drop entry for `ref` once preparation completes."
  @spec take_pending_home_drop(t(), reference()) ::
          {:ok,
           {non_neg_integer(), non_neg_integer(), MingaEditor.Effects.HomeImageDrop.provenance()},
           t()}
          | :none
  def take_pending_home_drop(%__MODULE__{} = state, ref) do
    case Interaction.take_pending_home_drop(state.interaction, ref) do
      {:ok, entry, interaction} -> {:ok, entry, %{state | interaction: interaction}}
      :none -> :none
    end
  end

  @doc "Records or clears the input command that can publish to Quickfix."
  @spec put_command_findings(t(), Interaction.command_findings_request() | nil) :: t()
  def put_command_findings(%__MODULE__{} = state, request),
    do: %{state | interaction: Interaction.put_command_findings(state.interaction, request)}

  @doc "Records an in-flight onboarding save request and the wizard snapshot it owns."
  @spec start_onboarding_save(t(), reference(), MingaEditor.State.Onboarding.t()) :: t()
  def start_onboarding_save(%__MODULE__{} = state, request_id, snapshot)
      when is_reference(request_id) do
    %{
      state
      | interaction: Interaction.start_onboarding_save(state.interaction, request_id, snapshot)
    }
  end

  @doc "Consumes the in-flight onboarding save when its exact request id matches."
  @spec take_onboarding_save(t(), reference()) ::
          {:ok, MingaEditor.State.Onboarding.t(), t()} | :stale
  def take_onboarding_save(%__MODULE__{} = state, request_id) when is_reference(request_id) do
    case Interaction.take_onboarding_save(state.interaction, request_id) do
      {:ok, snapshot, interaction} -> {:ok, snapshot, %{state | interaction: interaction}}
      :stale -> :stale
    end
  end

  @doc "Drops one feature source across the live workspace, tab snapshots, and shell stash."
  @spec drop_feature_state_source(t(), [Entry.t()], FeatureState.source()) :: t()
  def drop_feature_state_source(%__MODULE__{} = state, entries, source) when is_list(entries) do
    workspace = SessionState.drop_feature_state_source(state.workspace, source)
    runtime = ShellRuntime.drop_feature_state_source(state.shell_runtime, entries, source)
    %{state | workspace: workspace, shell_runtime: runtime}
  end

  @doc "Drops extension feature state across the live workspace, tab snapshots, and shell stash."
  @spec drop_extension_feature_state_sources(t(), [Entry.t()]) :: t()
  def drop_extension_feature_state_sources(%__MODULE__{} = state, entries)
      when is_list(entries) do
    workspace = SessionState.drop_extension_feature_state_sources(state.workspace)
    runtime = ShellRuntime.drop_extension_feature_state_sources(state.shell_runtime, entries)
    %{state | workspace: workspace, shell_runtime: runtime}
  end

  @doc "Atomically selects a theme and recolors parser-owned highlights."
  @spec apply_theme(t(), Theme.t()) :: t()
  def apply_theme(%__MODULE__{} = state, %Theme{} = theme) do
    appearance = Appearance.select_theme(state.appearance, theme)
    highlighting = MingaEditor.State.Highlighting.retheme_all(state.parser.highlighting, theme)
    parser = ParserState.accept_highlighting(state.parser, highlighting)
    %{state | appearance: appearance, parser: parser}
  end

  @doc "Accepts the next state of a correlated native application-quit transition."
  @spec accept_application_quit_transition(t(), EditorSessionState.t()) :: t()
  def accept_application_quit_transition(
        %__MODULE__{} = state,
        %EditorSessionState{} = session
      ),
      do: %{state | session: session}

  @doc "Transfers the session's pending updates to the active extension confirmation."
  @spec enter_extension_confirmation(t()) :: t()
  def enter_extension_confirmation(%__MODULE__{} = state) do
    {updates, session} = EditorSessionState.take_extension_updates(state.session)
    mode_state = %Minga.Mode.ExtensionConfirmState{updates: updates}
    workspace = SessionState.transition_mode(state.workspace, :extension_confirm, mode_state)
    %{state | session: session, workspace: workspace}
  end

  @doc "Records a buffer conflict while another buffer owns the conflict modal."
  @spec defer_conflict(t(), pid(), String.t(), BufferLifecycle.conflict_reason()) :: t()
  def defer_conflict(%__MODULE__{} = state, buffer, path, reason) do
    lifecycle = BufferLifecycle.defer_conflict(state.buffer_lifecycle, buffer, path, reason)
    %{state | buffer_lifecycle: lifecycle}
  end

  @doc "Takes the oldest deferred conflict for rechecking."
  @spec take_deferred_conflict(t()) :: {BufferLifecycle.deferred_conflict() | nil, t()}
  def take_deferred_conflict(%__MODULE__{} = state) do
    {conflict, lifecycle} = BufferLifecycle.take_deferred_conflict(state.buffer_lifecycle)
    {conflict, %{state | buffer_lifecycle: lifecycle}}
  end

  @doc "Clears any deferred conflict entry for a buffer."
  @spec clear_deferred_conflict(t(), pid()) :: t()
  def clear_deferred_conflict(%__MODULE__{} = state, buffer) when is_pid(buffer) do
    lifecycle = BufferLifecycle.clear_deferred_conflict(state.buffer_lifecycle, buffer)
    %{state | buffer_lifecycle: lifecycle}
  end

  @doc "Accepts the next state of a correlated native file-dialog transition."
  @spec accept_file_dialog_transition(t(), FrontendState.t()) :: t()
  def accept_file_dialog_transition(%__MODULE__{} = state, %FrontendState{} = frontend),
    do: %{state | frontend: frontend}

  @doc "Records the active generation-owned MCP server handle."
  @spec accept_mcp_server(t(), pid(), reference(), EditorSessionState.mcp_mode()) :: t()
  def accept_mcp_server(%__MODULE__{} = state, pid, monitor, mode) do
    %{state | session: EditorSessionState.accept_mcp_server(state.session, pid, monitor, mode)}
  end

  @doc "Records the client count the active generation-owned MCP server `pid` reports."
  @spec accept_mcp_client_count(t(), pid(), non_neg_integer()) :: t()
  def accept_mcp_client_count(%__MODULE__{} = state, pid, count) do
    %{state | session: EditorSessionState.accept_mcp_client_count(state.session, pid, count)}
  end

  @doc "Clears the active generation-owned MCP server handle."
  @spec clear_mcp_server(t()) :: t()
  def clear_mcp_server(%__MODULE__{} = state) do
    %{state | session: EditorSessionState.clear_mcp_server(state.session)}
  end

  @doc "Records an exact-registration MCP operation grant."
  @spec grant_mcp_operation(t(), EditorSessionState.mcp_operation_grant()) :: t()
  def grant_mcp_operation(%__MODULE__{} = state, grant) do
    %{state | session: EditorSessionState.grant_mcp_operation(state.session, grant)}
  end

  @doc "Revokes one MCP operation grant by operation ID."
  @spec revoke_mcp_operation(t(), String.t()) :: t()
  def revoke_mcp_operation(%__MODULE__{} = state, operation_id) do
    %{state | session: EditorSessionState.revoke_mcp_operation(state.session, operation_id)}
  end

  @doc "Revokes all MCP operation grants for this editor session."
  @spec revoke_all_mcp_operations(t()) :: t()
  def revoke_all_mcp_operations(%__MODULE__{} = state) do
    %{state | session: EditorSessionState.revoke_all_mcp_operations(state.session)}
  end

  @doc "Registers a presentation waiter for a correlated native navigation jump or operation, returning any superseded waiters."
  @spec register_presentation_waiter(
          t(),
          reference(),
          pid(),
          non_neg_integer() | :any,
          non_neg_integer(),
          non_neg_integer()
        ) :: {[{reference(), pid()}], t()}
  def register_presentation_waiter(%__MODULE__{} = state, ref, pid, token, window_id, revision) do
    {retired, frontend} =
      FrontendState.register_presentation_waiter(
        state.frontend,
        ref,
        pid,
        token,
        window_id,
        revision
      )

    {retired, %{state | frontend: frontend}}
  end

  @doc "Partitions presentation waiters into exact revision matches and superseded waiters for `observation`."
  @spec settle_presentation_waiters(
          t(),
          MingaEditor.NativeIPC.NativePresentationObservation.t()
        ) :: {[{reference(), pid()}], [{reference(), pid()}], t()}
  def settle_presentation_waiters(%__MODULE__{} = state, observation) do
    {matched, superseded, frontend} =
      FrontendState.settle_presentation_waiters(state.frontend, observation)

    {matched, superseded, %{state | frontend: frontend}}
  end

  @doc "Cancels a pending presentation waiter on timeout or client disconnect."
  @spec cancel_presentation_waiter(t(), reference()) :: t()
  def cancel_presentation_waiter(%__MODULE__{} = state, ref) do
    %{state | frontend: FrontendState.cancel_presentation_waiter(state.frontend, ref)}
  end

  @doc "Installs the Editor-owned local Agent arrival correlation."
  @spec install_agent_arrival(t(), MingaEditor.Agent.Arrival.t() | nil) :: t()
  def install_agent_arrival(%__MODULE__{} = state, arrival) do
    %{state | agent_connection: AgentConnection.install_arrival(state.agent_connection, arrival)}
  end

  @doc "Installs the Editor's outstanding transcript read from its active local Session."
  @spec install_agent_transcript_sync(t(), MingaEditor.Agent.TranscriptSync.t() | nil) :: t()
  def install_agent_transcript_sync(%__MODULE__{} = state, sync) do
    %{
      state
      | agent_connection: AgentConnection.install_transcript_sync(state.agent_connection, sync)
    }
  end

  @doc "Installs the child reader without altering its parent Agent connection."
  @spec install_subagent_peek_session(t(), MingaEditor.Agent.SubagentPeekSession.t() | nil) :: t()
  def install_subagent_peek_session(%__MODULE__{} = state, peek) do
    %{
      state
      | agent_connection: AgentConnection.install_peek_session(state.agent_connection, peek)
    }
  end

  @doc "Installs independent child drafts and the child composer's focus."
  @spec install_subagent_peek_composer(t(), MingaEditor.Agent.SubagentPeekComposer.t()) :: t()
  def install_subagent_peek_composer(%__MODULE__{} = state, composer) do
    %{
      state
      | agent_connection: AgentConnection.install_peek_composer(state.agent_connection, composer)
    }
  end

  @doc "Keeps the Editor-owned local Session start request."
  @spec track_agent_session_start(t(), MingaEditor.Agent.SessionStart.t()) :: t()
  def track_agent_session_start(%__MODULE__{} = state, start) do
    %{
      state
      | agent_connection: AgentConnection.track_session_start(state.agent_connection, start)
    }
  end

  @doc "Forgets a finished local Session start request."
  @spec finish_agent_session_start(t(), reference()) :: t()
  def finish_agent_session_start(%__MODULE__{} = state, token) do
    %{
      state
      | agent_connection: AgentConnection.finish_session_start(state.agent_connection, token)
    }
  end

  @doc "Keeps the Editor-owned follow-up request to a newly started Session."
  @spec track_agent_session_follow_up(t(), MingaEditor.Agent.SessionFollowUp.t()) :: t()
  def track_agent_session_follow_up(%__MODULE__{} = state, follow_up) do
    connection = AgentConnection.track_session_follow_up(state.agent_connection, follow_up)
    %{state | agent_connection: connection}
  end

  @doc "Forgets a settled follow-up request."
  @spec finish_agent_session_follow_up(t(), reference()) :: t()
  def finish_agent_session_follow_up(%__MODULE__{} = state, token) do
    connection = AgentConnection.finish_session_follow_up(state.agent_connection, token)
    %{state | agent_connection: connection}
  end

  @doc "Keeps a composer send or a stop the Editor sent to a Session and has not seen answered."
  @spec track_agent_turn_request(t(), MingaEditor.Agent.TurnRequest.t()) :: t()
  def track_agent_turn_request(%__MODULE__{} = state, request) do
    connection = AgentConnection.track_turn_request(state.agent_connection, request)
    %{state | agent_connection: connection}
  end

  @doc "Forgets an answered send or stop."
  @spec finish_agent_turn_request(t(), reference()) :: t()
  def finish_agent_turn_request(%__MODULE__{} = state, token) do
    connection = AgentConnection.finish_turn_request(state.agent_connection, token)
    %{state | agent_connection: connection}
  end

  @doc "Starts a new move request identity for `session_id`, clearing superseded pending state."
  @spec begin_project_move(t(), String.t(), reference()) :: t()
  def begin_project_move(%__MODULE__{} = state, session_id, ref) do
    connection = AgentConnection.begin_project_move(state.agent_connection, session_id, ref)
    %{state | agent_connection: connection}
  end

  @doc "Returns true when `ref` is still the active move request identity for `session_id`."
  @spec current_project_move?(t(), String.t(), reference()) :: boolean()
  def current_project_move?(%__MODULE__{} = state, session_id, ref),
    do: AgentConnection.current_project_move?(state.agent_connection, session_id, ref)

  @doc "Returns `{ref, settle_epoch, state}` for the active move request of `session_id`, allocating one if missing."
  @spec ensure_project_move_attempt(t(), String.t()) :: {reference(), non_neg_integer(), t()}
  def ensure_project_move_attempt(%__MODULE__{} = state, session_id) do
    {ref, epoch, connection} =
      AgentConnection.ensure_project_move_attempt(state.agent_connection, session_id)

    {ref, epoch, %{state | agent_connection: connection}}
  end

  @doc "Advances the settle epoch on an active move request when `session_id` settles."
  @spec note_project_move_settled(t(), String.t()) :: t()
  def note_project_move_settled(%__MODULE__{} = state, session_id) do
    connection = AgentConnection.note_project_move_settled(state.agent_connection, session_id)
    %{state | agent_connection: connection}
  end

  @doc "Returns `{true, current_epoch}` if a settle event occurred after `attempt_epoch` for the active `ref`."
  @spec project_move_settled_since?(t(), String.t(), reference() | nil, non_neg_integer()) ::
          {true, non_neg_integer()} | false
  def project_move_settled_since?(%__MODULE__{} = state, session_id, ref, attempt_epoch),
    do:
      AgentConnection.project_move_settled_since?(
        state.agent_connection,
        session_id,
        ref,
        attempt_epoch
      )

  @doc "Records an active move-preparation task for `session_id`."
  @spec start_preparing_project_move(
          t(),
          String.t(),
          reference(),
          pid(),
          AgentConnection.pending_move_input(),
          :prompt | :tool
        ) :: t()
  def start_preparing_project_move(
        %__MODULE__{} = state,
        session_id,
        ref,
        session_pid,
        input,
        origin
      ) do
    connection =
      AgentConnection.start_preparing_project_move(
        state.agent_connection,
        session_id,
        ref,
        session_pid,
        input,
        origin
      )

    %{state | agent_connection: connection}
  end

  @doc "Clears the active preparation entry for `session_id` if `{ref, session_pid}` matches."
  @spec clear_preparing_project_move(t(), String.t(), reference() | nil, pid() | nil) :: t()
  def clear_preparing_project_move(%__MODULE__{} = state, session_id, ref, session_pid) do
    connection =
      AgentConnection.clear_preparing_project_move(
        state.agent_connection,
        session_id,
        ref,
        session_pid
      )

    %{state | agent_connection: connection}
  end

  @doc "Records the latest concurrent tool-prepare request ref for `session_id` without replacing the in-flight request identity."
  @spec start_concurrent_tool_prepare(t(), String.t(), reference()) :: t()
  def start_concurrent_tool_prepare(%__MODULE__{} = state, session_id, ref) do
    connection =
      AgentConnection.start_concurrent_tool_prepare(state.agent_connection, session_id, ref)

    %{state | agent_connection: connection}
  end

  @doc "Returns true when `ref` is still the latest concurrent tool-prepare request for `session_id`."
  @spec current_concurrent_tool_prepare?(t(), String.t(), reference() | nil) :: boolean()
  def current_concurrent_tool_prepare?(%__MODULE__{} = state, session_id, ref),
    do: AgentConnection.current_concurrent_tool_prepare?(state.agent_connection, session_id, ref)

  @doc "Clears the latest concurrent tool-prepare request ref for `session_id` when it matches `ref`."
  @spec clear_concurrent_tool_prepare(t(), String.t(), reference() | nil) :: t()
  def clear_concurrent_tool_prepare(%__MODULE__{} = state, session_id, ref) do
    connection =
      AgentConnection.clear_concurrent_tool_prepare(state.agent_connection, session_id, ref)

    %{state | agent_connection: connection}
  end

  @doc "Records the single in-flight move execution and worker monitor for `session_id`."
  @spec start_in_flight_project_move(
          t(),
          String.t(),
          {reference(), pid(), reference()},
          {MingaAgent.WorkingFolder.t(), String.t(), boolean()},
          :executing | {:crash_reconciling, term()}
        ) :: t()
  def start_in_flight_project_move(
        %__MODULE__{} = state,
        session_id,
        worker_identity,
        move_details,
        phase \\ :executing
      ) do
    connection =
      AgentConnection.start_in_flight_project_move(
        state.agent_connection,
        session_id,
        worker_identity,
        move_details,
        phase
      )

    %{state | agent_connection: connection}
  end

  @doc "Returns true when `session_id` has a move execution worker currently running."
  @spec in_flight_project_move?(t(), String.t()) :: boolean()
  def in_flight_project_move?(%__MODULE__{} = state, session_id),
    do: AgentConnection.in_flight_project_move?(state.agent_connection, session_id)

  @doc "Returns the active worker monitor ref for `session_id`, if any."
  @spec in_flight_project_move_monitor(t(), String.t()) :: reference() | nil
  def in_flight_project_move_monitor(%__MODULE__{} = state, session_id),
    do: AgentConnection.in_flight_project_move_monitor(state.agent_connection, session_id)

  @doc "Returns true when `{ref, session_pid}` matches the active in-flight execution for `session_id`."
  @spec in_flight_project_move_matches?(t(), String.t(), reference() | nil, pid() | nil) ::
          boolean()
  def in_flight_project_move_matches?(%__MODULE__{} = state, session_id, ref, session_pid),
    do:
      AgentConnection.in_flight_project_move_matches?(
        state.agent_connection,
        session_id,
        ref,
        session_pid
      )

  @doc "Clears the in-flight execution entry when `{ref, session_pid}` finishes, returning its monitor ref."
  @spec clear_in_flight_project_move(t(), String.t(), reference() | nil, pid() | nil) ::
          {reference() | nil, t()}
  def clear_in_flight_project_move(%__MODULE__{} = state, session_id, ref, session_pid) do
    {monitor_ref, connection} =
      AgentConnection.clear_in_flight_project_move(
        state.agent_connection,
        session_id,
        ref,
        session_pid
      )

    {monitor_ref, %{state | agent_connection: connection}}
  end

  @doc "Finds and removes the in-flight execution entry matching `monitor_ref`."
  @spec pop_in_flight_project_move_by_monitor(t(), reference()) ::
          {:ok,
           {String.t(), reference(), pid(), MingaAgent.WorkingFolder.t(), String.t(), boolean(),
            :executing | {:crash_reconciling, term()}}, t()}
          | :error
  def pop_in_flight_project_move_by_monitor(%__MODULE__{} = state, monitor_ref) do
    case AgentConnection.pop_in_flight_project_move_by_monitor(
           state.agent_connection,
           monitor_ref
         ) do
      {:ok, entry, connection} -> {:ok, entry, %{state | agent_connection: connection}}
      :error -> :error
    end
  end

  @doc "Finishes a move request if `ref` still owns `session_id`."
  @spec finish_project_move(t(), String.t(), reference() | nil) :: t()
  def finish_project_move(%__MODULE__{} = state, session_id, ref) do
    connection = AgentConnection.finish_project_move(state.agent_connection, session_id, ref)
    %{state | agent_connection: connection}
  end

  @doc "Queues a tool-requested project move for `session_id`."
  @spec put_pending_project_move(t(), String.t(), AgentConnection.pending_move_input()) :: t()
  def put_pending_project_move(%__MODULE__{} = state, session_id, target) do
    connection =
      AgentConnection.put_pending_project_move(state.agent_connection, session_id, target)

    %{state | agent_connection: connection}
  end

  @doc "Pops any queued tool-requested project move for `session_id`."
  @spec pop_pending_project_move(t(), String.t()) ::
          {AgentConnection.pending_move_input() | nil, t()}
  def pop_pending_project_move(%__MODULE__{} = state, session_id) do
    {path, connection} =
      AgentConnection.pop_pending_project_move(state.agent_connection, session_id)

    {path, %{state | agent_connection: connection}}
  end

  @doc "Retains a scratch-file confirmation waiting to be presented for `session_id`."
  @spec put_pending_project_move_confirm(t(), String.t(), map()) :: t()
  def put_pending_project_move_confirm(%__MODULE__{} = state, session_id, pending) do
    connection =
      AgentConnection.put_pending_project_move_confirm(
        state.agent_connection,
        session_id,
        pending
      )

    %{state | agent_connection: connection}
  end

  @doc "Pops any retained scratch-file confirmation for `session_id`."
  @spec pop_pending_project_move_confirm(t(), String.t()) :: {map() | nil, t()}
  def pop_pending_project_move_confirm(%__MODULE__{} = state, session_id) do
    {pending, connection} =
      AgentConnection.pop_pending_project_move_confirm(state.agent_connection, session_id)

    {pending, %{state | agent_connection: connection}}
  end

  @doc "Clears any pending project move and retained scratch confirmation for `session_id`."
  @spec clear_pending_project_move(t(), String.t()) ::
          {{AgentConnection.pending_move_input() | nil, map() | nil}, t()}
  def clear_pending_project_move(%__MODULE__{} = state, session_id) do
    {cleared, connection} =
      AgentConnection.clear_pending_project_move(state.agent_connection, session_id)

    {cleared, %{state | agent_connection: connection}}
  end

  @doc "Advances the monotonic status event generation for `session_id`."
  @spec note_conversation_status_event(t(), String.t()) :: t()
  def note_conversation_status_event(%__MODULE__{} = state, session_id) do
    connection =
      AgentConnection.note_conversation_status_event(state.agent_connection, session_id)

    %{state | agent_connection: connection}
  end

  @doc "Advances the monotonic folder event generation for `session_id`."
  @spec note_conversation_folder_event(t(), String.t()) :: t()
  def note_conversation_folder_event(%__MODULE__{} = state, session_id) do
    connection =
      AgentConnection.note_conversation_folder_event(state.agent_connection, session_id)

    %{state | agent_connection: connection}
  end

  @doc "Returns `{status_gen, folder_gen}` for `session_id`."
  @spec conversation_event_generations(t(), String.t()) ::
          {non_neg_integer(), non_neg_integer()}
  def conversation_event_generations(%__MODULE__{} = state, session_id),
    do: AgentConnection.conversation_event_generations(state.agent_connection, session_id)

  @doc "Pops any pending restart recovery entry for `session_id`."
  @spec pop_restart_pending_project_move(t(), String.t()) ::
          {{:retired_executing, reference(), MingaAgent.WorkingFolder.t(), String.t(), boolean()}
           | {:interrupted_prepare, reference(), AgentConnection.pending_move_input()}
           | nil, t()}
  def pop_restart_pending_project_move(%__MODULE__{} = state, session_id) do
    {entry, connection} =
      AgentConnection.pop_restart_pending_project_move(state.agent_connection, session_id)

    {entry, %{state | agent_connection: connection}}
  end

  @doc "Returns true when `session_id` has a pending restart recovery entry."
  @spec has_restart_pending_project_move?(t(), String.t()) :: boolean()
  def has_restart_pending_project_move?(%__MODULE__{} = state, session_id),
    do: AgentConnection.has_restart_pending_project_move?(state.agent_connection, session_id)

  @doc "Returns true when `session_id` has a pending restart recovery entry belonging to `ref`."
  @spec restart_pending_for_request?(t(), String.t(), reference()) :: boolean()
  def restart_pending_for_request?(%__MODULE__{} = state, session_id, ref),
    do: AgentConnection.restart_pending_for_request?(state.agent_connection, session_id, ref)

  @doc "Sets the remaining restart-reconcile retry budget for `session_id`."
  @spec put_restart_reconcile_retries(t(), String.t(), non_neg_integer()) :: t()
  def put_restart_reconcile_retries(%__MODULE__{} = state, session_id, retries) do
    %{
      state
      | agent_connection:
          AgentConnection.put_restart_reconcile_retries(
            state.agent_connection,
            session_id,
            retries
          )
    }
  end

  @doc "Consumes one restart-reconcile retry for `session_id` when remaining retries are positive."
  @spec consume_restart_reconcile_retry(t(), String.t()) :: {:retry | :exhausted, t()}
  def consume_restart_reconcile_retry(%__MODULE__{} = state, session_id) do
    {outcome, connection} =
      AgentConnection.consume_restart_reconcile_retry(state.agent_connection, session_id)

    {outcome, %{state | agent_connection: connection}}
  end

  @doc "Clears any restart-reconcile retry budget tracked for `session_id`."
  @spec clear_restart_reconcile_retries(t(), String.t()) :: t()
  def clear_restart_reconcile_retries(%__MODULE__{} = state, session_id) do
    %{
      state
      | agent_connection:
          AgentConnection.clear_restart_reconcile_retries(state.agent_connection, session_id)
    }
  end

  @doc "Records the active restart-reconcile token for `session_id`."
  @spec put_restart_reconcile_token(t(), String.t(), reference()) :: t()
  def put_restart_reconcile_token(%__MODULE__{} = state, session_id, token) do
    %{
      state
      | agent_connection:
          AgentConnection.put_restart_reconcile_token(state.agent_connection, session_id, token)
    }
  end

  @doc "Atomically validates `token` for `session_id` and consumes both token and captured restart-reconcile sequence."
  @spec consume_restart_reconcile(t(), String.t(), reference()) ::
          {:ok, pos_integer(), t()} | :error
  def consume_restart_reconcile(%__MODULE__{} = state, session_id, token) do
    case AgentConnection.consume_restart_reconcile(state.agent_connection, session_id, token) do
      {:ok, seq, connection} -> {:ok, seq, %{state | agent_connection: connection}}
      :error -> :error
    end
  end

  @doc "Returns true when `session_id` has an active restart-reconcile task in flight."
  @spec has_restart_reconcile_in_flight?(t(), String.t()) :: boolean()
  def has_restart_reconcile_in_flight?(%__MODULE__{} = state, session_id),
    do: AgentConnection.has_restart_reconcile_in_flight?(state.agent_connection, session_id)

  @doc "Clears any active restart-reconcile token for `session_id`."
  @spec clear_restart_reconcile_token(t(), String.t()) :: t()
  def clear_restart_reconcile_token(%__MODULE__{} = state, session_id) do
    %{
      state
      | agent_connection:
          AgentConnection.clear_restart_reconcile_token(state.agent_connection, session_id)
    }
  end

  @doc "Records a pending folder resync entry for `session_id` when restart folder lookup failed."
  @spec put_pending_folder_resync(
          t(),
          String.t(),
          {:retired_executing, reference(), String.t(), boolean()}
          | {:awaiting_folder, reference(), String.t(),
             {:ok, boolean(), boolean()} | {:committed_with_error, term()}}
          | {:timeout_pending, reference(), String.t(), boolean()}
          | :folder_only
        ) :: t()
  def put_pending_folder_resync(%__MODULE__{} = state, session_id, entry) do
    %{
      state
      | agent_connection:
          AgentConnection.put_pending_folder_resync(state.agent_connection, session_id, entry)
    }
  end

  @doc "Pops any pending folder resync entry recorded for `session_id`."
  @spec pop_pending_folder_resync(t(), String.t()) ::
          {{:retired_executing, reference(), String.t(), boolean()}
           | {:awaiting_folder, reference(), String.t(),
              {:ok, boolean(), boolean()} | {:committed_with_error, term()}}
           | {:timeout_pending, reference(), String.t(), boolean()}
           | :folder_only
           | nil, t()}
  def pop_pending_folder_resync(%__MODULE__{} = state, session_id) do
    {entry, connection} =
      AgentConnection.pop_pending_folder_resync(state.agent_connection, session_id)

    {entry, %{state | agent_connection: connection}}
  end

  @doc "Returns true when `session_id` has a pending folder resync entry."
  @spec has_pending_folder_resync?(t(), String.t()) :: boolean()
  def has_pending_folder_resync?(%__MODULE__{} = state, session_id),
    do: AgentConnection.has_pending_folder_resync?(state.agent_connection, session_id)

  @doc "Clears any pending folder resync entry tracked for `session_id`."
  @spec clear_pending_folder_resync(t(), String.t()) :: t()
  def clear_pending_folder_resync(%__MODULE__{} = state, session_id) do
    %{
      state
      | agent_connection:
          AgentConnection.clear_pending_folder_resync(state.agent_connection, session_id)
    }
  end

  @doc "Converts a matching `:retired_executing` folder resync entry for `ref` to `:folder_only` once its worker outcome is known."
  @spec downgrade_pending_folder_resync(t(), String.t(), reference()) :: t()
  def downgrade_pending_folder_resync(%__MODULE__{} = state, session_id, ref) do
    %{
      state
      | agent_connection:
          AgentConnection.downgrade_pending_folder_resync(state.agent_connection, session_id, ref)
    }
  end

  @doc "Fetches a scratch-transfer watch entry by `ref`."
  @spec fetch_scratch_transfer_watch(t(), reference()) ::
          {:ok,
           {String.t(), reference() | nil, MingaAgent.WorkingFolder.t() | nil, String.t(),
            :pending | {:resolved, term(), boolean()}}}
          | :error
  def fetch_scratch_transfer_watch(%__MODULE__{} = state, ref),
    do: AgentConnection.fetch_scratch_transfer_watch(state.agent_connection, ref)

  @doc "Pops a scratch-transfer watch entry by `ref`."
  @spec pop_scratch_transfer_watch(t(), reference()) ::
          {{String.t(), reference() | nil, MingaAgent.WorkingFolder.t() | nil, String.t(),
            :pending | {:resolved, term(), boolean()}}
           | nil, t()}
  def pop_scratch_transfer_watch(%__MODULE__{} = state, ref) do
    {entry, connection} = AgentConnection.pop_scratch_transfer_watch(state.agent_connection, ref)
    {entry, %{state | agent_connection: connection}}
  end

  @doc "Retires all chat-only watches (`source == nil`) for `session_id` matching `committed_path`, returning their worker monitor refs."
  @spec retire_confirmed_chat_only_watches(t(), String.t(), String.t()) :: {[reference()], t()}
  def retire_confirmed_chat_only_watches(%__MODULE__{} = state, session_id, committed_path) do
    {monitor_refs, connection} =
      AgentConnection.retire_confirmed_chat_only_watches(
        state.agent_connection,
        session_id,
        committed_path
      )

    {monitor_refs, %{state | agent_connection: connection}}
  end

  @doc "Returns true when `session_id` confirmed a newer folder change from a move ordered after `ref`."
  @spec watched_move_stale?(t(), String.t(), reference()) :: boolean()
  def watched_move_stale?(%__MODULE__{} = state, session_id, ref),
    do: AgentConnection.watched_move_stale?(state.agent_connection, session_id, ref)

  @doc "Returns true when `session_id`'s latest confirmed folder sequence matches `ref`'s attempt sequence."
  @spec confirmed_folder_for_attempt?(t(), String.t(), reference()) :: boolean()
  def confirmed_folder_for_attempt?(%__MODULE__{} = state, session_id, ref),
    do: AgentConnection.confirmed_folder_for_attempt?(state.agent_connection, session_id, ref)

  @doc "Records `seq` as the newest confirmed folder sequence for `session_id` when strictly newer."
  @spec record_confirmed_folder_seq(t(), String.t(), pos_integer()) :: t()
  def record_confirmed_folder_seq(%__MODULE__{} = state, session_id, seq) do
    %{
      state
      | agent_connection:
          AgentConnection.record_confirmed_folder_seq(state.agent_connection, session_id, seq)
    }
  end

  @doc "Records the attempt sequence of `ref` as the newest confirmed folder sequence for `session_id`."
  @spec record_confirmed_folder_seq_for_ref(t(), String.t(), reference()) :: t()
  def record_confirmed_folder_seq_for_ref(%__MODULE__{} = state, session_id, ref) do
    %{
      state
      | agent_connection:
          AgentConnection.record_confirmed_folder_seq_for_ref(
            state.agent_connection,
            session_id,
            ref
          )
    }
  end

  @doc "Allocates and records a fresh monotonic confirmed folder sequence for `session_id`."
  @spec record_next_confirmed_folder_seq(t(), String.t()) :: t()
  def record_next_confirmed_folder_seq(%__MODULE__{} = state, session_id) do
    %{
      state
      | agent_connection:
          AgentConnection.record_next_confirmed_folder_seq(state.agent_connection, session_id)
    }
  end

  @doc "Removes `ref` from `project_move_attempt_seqs` when no active or watched move record retains it."
  @spec prune_attempt_seq_if_unused(t(), reference() | nil) :: t()
  def prune_attempt_seq_if_unused(%__MODULE__{} = state, ref) do
    %{
      state
      | agent_connection: AgentConnection.prune_attempt_seq_if_unused(state.agent_connection, ref)
    }
  end

  @doc "Registers a pending scratch-transfer watch for `ref` and `session_id`."
  @spec put_scratch_transfer_watch(
          t(),
          reference(),
          String.t(),
          reference(),
          MingaAgent.WorkingFolder.t() | nil,
          String.t()
        ) :: t()
  def put_scratch_transfer_watch(
        %__MODULE__{} = state,
        ref,
        session_id,
        monitor_ref,
        source,
        target_path
      ) do
    connection =
      AgentConnection.put_scratch_transfer_watch(
        state.agent_connection,
        ref,
        session_id,
        monitor_ref,
        source,
        target_path
      )

    %{state | agent_connection: connection}
  end

  @doc "Removes retained early-exit and timeout-resync entries belonging to `ref` for `session_id`."
  @spec clear_retained_entries_for_ref(t(), String.t(), reference()) :: t()
  def clear_retained_entries_for_ref(%__MODULE__{} = state, session_id, ref) do
    %{
      state
      | agent_connection:
          AgentConnection.clear_retained_entries_for_ref(state.agent_connection, session_id, ref)
    }
  end

  @doc "Finds a pending scratch-transfer watch by worker `monitor_ref`."
  @spec fetch_scratch_transfer_watch_by_monitor(t(), reference()) ::
          {:ok, {reference(), String.t(), MingaAgent.WorkingFolder.t() | nil, String.t()}}
          | :error
  def fetch_scratch_transfer_watch_by_monitor(%__MODULE__{} = state, monitor_ref) do
    AgentConnection.fetch_scratch_transfer_watch_by_monitor(
      state.agent_connection,
      monitor_ref
    )
  end

  @doc "Records a resolved scratch-transfer outcome when restart reconciliation has not run yet."
  @spec resolve_scratch_transfer_watch(t(), reference(), term(), boolean()) :: t()
  def resolve_scratch_transfer_watch(%__MODULE__{} = state, ref, result, published? \\ false) do
    connection =
      AgentConnection.resolve_scratch_transfer_watch(
        state.agent_connection,
        ref,
        result,
        published?
      )

    %{state | agent_connection: connection}
  end

  @doc "Removes and returns all resolved scratch-transfer watches for `session_id`, sorted newest attempt first."
  @spec pop_resolved_scratch_transfer_watches(t(), String.t()) ::
          {[
             {reference(), reference() | nil, MingaAgent.WorkingFolder.t() | nil, String.t(),
              term(), boolean()}
           ], t()}
  def pop_resolved_scratch_transfer_watches(%__MODULE__{} = state, session_id) do
    {entries, connection} =
      AgentConnection.pop_resolved_scratch_transfer_watches(state.agent_connection, session_id)

    {entries, %{state | agent_connection: connection}}
  end

  @doc "Retires an in-flight move when `session_id` stops, keeping executing workers watched."
  @spec retire_in_flight_for_stop(t(), String.t()) ::
          {{:executing | :crash_reconciling, String.t(), boolean()} | nil, reference() | nil, t()}
  def retire_in_flight_for_stop(%__MODULE__{} = state, session_id) do
    {info, demonitor_ref, connection} =
      AgentConnection.retire_in_flight_for_stop(state.agent_connection, session_id)

    {info, demonitor_ref, %{state | agent_connection: connection}}
  end

  @doc "Retains an in-flight execution entry for restart/stop reconciliation after an early session exit reply."
  @spec retain_exited_in_flight_move(
          t(),
          String.t(),
          reference(),
          MingaAgent.WorkingFolder.t(),
          String.t(),
          boolean()
        ) :: t()
  def retain_exited_in_flight_move(
        %__MODULE__{} = state,
        session_id,
        ref,
        source,
        target_path,
        move_files?
      ) do
    connection =
      AgentConnection.retain_exited_in_flight_move(
        state.agent_connection,
        session_id,
        ref,
        source,
        target_path,
        move_files?
      )

    %{state | agent_connection: connection}
  end

  @doc "Records an unverified early-exit scratch transfer target for `session_id`, returning any displaced entry."
  @spec put_early_exit_scratch_check(
          t(),
          String.t(),
          reference(),
          String.t(),
          :unmoved | :unconfirmed
        ) :: {{reference(), String.t(), :unmoved | :unconfirmed} | nil, t()}
  def put_early_exit_scratch_check(%__MODULE__{} = state, session_id, ref, target_path, kind) do
    {displaced, connection} =
      AgentConnection.put_early_exit_scratch_check(
        state.agent_connection,
        session_id,
        ref,
        target_path,
        kind
      )

    {displaced, %{state | agent_connection: connection}}
  end

  @doc "Pops any pending unmoved/unconfirmed scratch verification entry recorded for `session_id`."
  @spec pop_early_exit_scratch_check(t(), String.t()) ::
          {{reference(), String.t(), :unmoved | :unconfirmed} | nil, t()}
  def pop_early_exit_scratch_check(%__MODULE__{} = state, session_id) do
    {entry, connection} =
      AgentConnection.pop_early_exit_scratch_check(state.agent_connection, session_id)

    {entry, %{state | agent_connection: connection}}
  end

  @doc "Clears any stale early-exit scratch verification entry matching `committed_path` for another request."
  @spec clear_stale_early_exit_scratch_check(t(), String.t(), reference() | nil, String.t() | nil) ::
          t()
  def clear_stale_early_exit_scratch_check(
        %__MODULE__{} = state,
        session_id,
        committed_ref,
        committed_path
      ) do
    connection =
      AgentConnection.clear_stale_early_exit_scratch_check(
        state.agent_connection,
        session_id,
        committed_ref,
        committed_path
      )

    %{state | agent_connection: connection}
  end

  @doc "Returns true when `session_id` has an unverified early-exit scratch transfer target."
  @spec has_early_exit_scratch_check?(t(), String.t()) :: boolean()
  def has_early_exit_scratch_check?(%__MODULE__{} = state, session_id),
    do: AgentConnection.has_early_exit_scratch_check?(state.agent_connection, session_id)

  @doc "Retains a displaced timeout folder resync entry for `session_id`."
  @spec retain_timeout_resync(t(), String.t(), {reference(), String.t(), boolean()}) :: t()
  def retain_timeout_resync(%__MODULE__{} = state, session_id, entry) do
    %{
      state
      | agent_connection:
          AgentConnection.retain_timeout_resync(state.agent_connection, session_id, entry)
    }
  end

  @doc "Pops all retained timeout folder resync entries for `session_id`."
  @spec pop_retained_timeout_resyncs(t(), String.t()) ::
          {[{reference(), String.t(), boolean()}], t()}
  def pop_retained_timeout_resyncs(%__MODULE__{} = state, session_id) do
    {entries, connection} =
      AgentConnection.pop_retained_timeout_resyncs(state.agent_connection, session_id)

    {entries, %{state | agent_connection: connection}}
  end

  @doc "Retains a displaced early-exit scratch check for `session_id`."
  @spec retain_early_exit_scratch_check(
          t(),
          String.t(),
          {reference(), String.t(), :unmoved | :unconfirmed}
        ) :: t()
  def retain_early_exit_scratch_check(%__MODULE__{} = state, session_id, entry) do
    %{
      state
      | agent_connection:
          AgentConnection.retain_early_exit_scratch_check(
            state.agent_connection,
            session_id,
            entry
          )
    }
  end

  @doc "Pops all retained early-exit scratch checks for `session_id`."
  @spec pop_retained_early_exit_scratch_checks(t(), String.t()) ::
          {[{reference(), String.t(), :unmoved | :unconfirmed}], t()}
  def pop_retained_early_exit_scratch_checks(%__MODULE__{} = state, session_id) do
    {entries, connection} =
      AgentConnection.pop_retained_early_exit_scratch_checks(state.agent_connection, session_id)

    {entries, %{state | agent_connection: connection}}
  end

  @doc "Pops retained early-exit scratch checks matching `committed_path` for another request."
  @spec pop_stale_retained_early_exit_scratch_checks(
          t(),
          String.t(),
          reference() | nil,
          String.t() | nil
        ) :: {[{reference(), String.t(), :unmoved | :unconfirmed}], t()}
  def pop_stale_retained_early_exit_scratch_checks(
        %__MODULE__{} = state,
        session_id,
        committed_ref,
        committed_path
      ) do
    {matched, connection} =
      AgentConnection.pop_stale_retained_early_exit_scratch_checks(
        state.agent_connection,
        session_id,
        committed_ref,
        committed_path
      )

    {matched, %{state | agent_connection: connection}}
  end

  @doc "Pops retained timeout resyncs matching `committed_path` for another request."
  @spec pop_stale_retained_timeout_resyncs(
          t(),
          String.t(),
          reference() | nil,
          String.t() | nil
        ) :: {[{reference(), String.t(), boolean()}], t()}
  def pop_stale_retained_timeout_resyncs(
        %__MODULE__{} = state,
        session_id,
        committed_ref,
        committed_path
      ) do
    {matched, connection} =
      AgentConnection.pop_stale_retained_timeout_resyncs(
        state.agent_connection,
        session_id,
        committed_ref,
        committed_path
      )

    {matched, %{state | agent_connection: connection}}
  end

  @doc "Returns true when the current replacement session for `session_id` has not yet reported an authoritative folder."
  @spec folder_unconfirmed?(t(), String.t()) :: boolean()
  def folder_unconfirmed?(%__MODULE__{} = state, session_id),
    do: AgentConnection.folder_unconfirmed?(state.agent_connection, session_id)

  @doc "Marks `session_id` as having confirmed its current session folder."
  @spec confirm_session_folder(t(), String.t()) :: t()
  def confirm_session_folder(%__MODULE__{} = state, session_id) do
    %{
      state
      | agent_connection:
          AgentConnection.confirm_session_folder(state.agent_connection, session_id)
    }
  end

  @doc "Returns true when a move with `move_files?: true` has already transferred scratch files for `session_id`."
  @spec scratch_transferred?(t(), String.t()) :: boolean()
  def scratch_transferred?(%__MODULE__{} = state, session_id),
    do: AgentConnection.scratch_transferred?(state.agent_connection, session_id)

  @doc "Records that scratch files have been transferred out of Scratch for `session_id`."
  @spec mark_scratch_transferred(t(), String.t()) :: t()
  def mark_scratch_transferred(%__MODULE__{} = state, session_id) do
    %{
      state
      | agent_connection:
          AgentConnection.mark_scratch_transferred(state.agent_connection, session_id)
    }
  end

  @doc "Clears scratch-transferred tracking for `session_id`, deferring cleanup while pending watches remain."
  @spec clear_scratch_transferred(t(), String.t()) :: t()
  def clear_scratch_transferred(%__MODULE__{} = state, session_id) do
    %{
      state
      | agent_connection:
          AgentConnection.clear_scratch_transferred(state.agent_connection, session_id)
    }
  end

  @doc "Clears deferred scratch-transferred tracking once a stopped session's last pending watch resolves."
  @spec prune_stopped_scratch_transferred(t(), String.t()) :: t()
  def prune_stopped_scratch_transferred(%__MODULE__{} = state, session_id) do
    %{
      state
      | agent_connection:
          AgentConnection.prune_stopped_scratch_transferred(state.agent_connection, session_id)
    }
  end

  @doc "Returns true when `session_id` has a pending scratch-transfer watch."
  @spec has_pending_scratch_transfer_watch?(t(), String.t()) :: boolean()
  def has_pending_scratch_transfer_watch?(%__MODULE__{} = state, session_id),
    do: AgentConnection.has_pending_scratch_transfer_watch?(state.agent_connection, session_id)

  @doc "Removes and returns all scratch-transfer watches belonging to `session_id`."
  @spec clear_scratch_transfer_watches(t(), String.t()) ::
          {[
             {reference(), reference() | nil, MingaAgent.WorkingFolder.t() | nil, String.t(),
              :pending | {:resolved, term(), boolean()}}
           ], t()}
  def clear_scratch_transfer_watches(%__MODULE__{} = state, session_id) do
    {entries, connection} =
      AgentConnection.clear_scratch_transfer_watches(state.agent_connection, session_id)

    {entries, %{state | agent_connection: connection}}
  end

  @doc "Records a dropped replacement pid for `session_id` when no live replacement could be attached."
  @spec record_unattached_restart_pid(t(), String.t(), pid()) :: t()
  def record_unattached_restart_pid(%__MODULE__{} = state, session_id, pid) do
    connection =
      AgentConnection.record_unattached_restart_pid(state.agent_connection, session_id, pid)

    %{state | agent_connection: connection}
  end

  @doc "Returns true when `pid` was previously recorded as an unattached restart target for `session_id`."
  @spec unattached_restart_pid?(t(), String.t(), pid()) :: boolean()
  def unattached_restart_pid?(%__MODULE__{} = state, session_id, pid),
    do: AgentConnection.unattached_restart_pid?(state.agent_connection, session_id, pid)

  @doc "Clears recorded unattached restart pids for `session_id` after attachment or termination."
  @spec clear_unattached_restart_pids(t(), String.t()) :: t()
  def clear_unattached_restart_pids(%__MODULE__{} = state, session_id) do
    connection = AgentConnection.clear_unattached_restart_pids(state.agent_connection, session_id)
    %{state | agent_connection: connection}
  end

  @doc "Reconciles preparing, executing, scratch-transfer, and retained confirmation state across a session restart."
  @spec reconcile_project_move_session(t(), String.t(), pid(), pid()) ::
          {reference() | nil, t()}
  def reconcile_project_move_session(%__MODULE__{} = state, session_id, old_pid, new_pid) do
    {demonitor_ref, connection} =
      AgentConnection.reconcile_project_move_session(
        state.agent_connection,
        session_id,
        old_pid,
        new_pid
      )

    {demonitor_ref, %{state | agent_connection: connection}}
  end

  @doc "Records a contributed model route's reported status from its change event."
  @spec record_inference_route_status(t(), MingaAgent.InferenceRoute.StatusChangedEvent.t()) ::
          t()
  def record_inference_route_status(%__MODULE__{} = state, event) do
    connection = AgentConnection.record_route_status(state.agent_connection, event)
    %{state | agent_connection: connection}
  end

  @spec put_task_receipts(t(), MingaEditor.Agent.TaskReceipts.t()) :: t()
  def put_task_receipts(%__MODULE__{} = state, receipts),
    do: %{
      state
      | agent_connection: AgentConnection.put_task_receipts(state.agent_connection, receipts)
    }

  @doc "Installs updated MCP session registry and receipt state."
  @spec put_mcp_sessions(t(), MingaEditor.Agent.MCPSessions.t()) :: t()
  def put_mcp_sessions(%__MODULE__{} = state, mcp_sessions),
    do: %{
      state
      | agent_connection: AgentConnection.put_mcp_sessions(state.agent_connection, mcp_sessions)
    }

  @doc "Applies one session event to the task it belongs to, at wall-clock time `now`."
  @spec observe_agent_task_event(t(), pid(), term(), integer()) :: t()
  def observe_agent_task_event(%__MODULE__{} = state, session, event, now) do
    connection = AgentConnection.observe_task_event(state.agent_connection, session, event, now)
    %{state | agent_connection: connection}
  end

  @doc "Stores pre-validated `file:line` output references on a task still bound to `session` and `task_id`."
  @spec put_task_output_refs(
          t(),
          pid(),
          String.t() | nil,
          MingaEditor.Agent.Tasks.Entry.output_refs()
        ) :: t()
  def put_task_output_refs(%__MODULE__{} = state, session, task_id, refs) do
    connection =
      AgentConnection.put_task_output_refs(state.agent_connection, session, task_id, refs)

    %{state | agent_connection: connection}
  end

  @doc "Follows a session as a task. Options as `MingaEditor.Agent.Tasks.follow/4`."
  @spec follow_agent_task(t(), pid(), integer(), keyword()) :: t()
  def follow_agent_task(%__MODULE__{} = state, session, now, opts) do
    connection = AgentConnection.follow_task(state.agent_connection, session, now, opts)
    %{state | agent_connection: connection}
  end

  @doc "Shows a task the drawer started before its session binds; returns the row's sequence number too."
  @spec start_agent_task(t(), reference(), String.t(), integer()) :: {t(), non_neg_integer()}
  def start_agent_task(%__MODULE__{} = state, id, title, now) do
    {connection, seq} = AgentConnection.start_task(state.agent_connection, id, title, now)
    {%{state | agent_connection: connection}, seq}
  end

  @doc "Turns a starting task into the task of the session that bound for it."
  @spec bind_agent_task(t(), reference(), pid(), integer()) :: t()
  def bind_agent_task(%__MODULE__{} = state, id, session, now) do
    connection = AgentConnection.bind_task(state.agent_connection, id, session, now)
    %{state | agent_connection: connection}
  end

  @doc "Shows that a starting task's session could not start."
  @spec fail_agent_task_start(t(), reference(), String.t()) :: t()
  def fail_agent_task_start(%__MODULE__{} = state, id, message) do
    connection = AgentConnection.fail_task_start(state.agent_connection, id, message)
    %{state | agent_connection: connection}
  end

  @doc "Carries a task over to the session that replaced its crashed one."
  @spec replace_agent_task_session(t(), pid(), pid(), integer()) :: t()
  def replace_agent_task_session(%__MODULE__{} = state, old, new, now) do
    connection = AgentConnection.replace_task_session(state.agent_connection, old, new, now)
    %{state | agent_connection: connection}
  end

  @doc "Stops following every task on a node that disconnected."
  @spec forget_agent_node_tasks(t(), node()) :: t()
  def forget_agent_node_tasks(%__MODULE__{} = state, node) do
    connection = AgentConnection.forget_node_tasks(state.agent_connection, node)
    %{state | agent_connection: connection}
  end

  @doc "Stops following a session that ended."
  @spec forget_agent_task(t(), pid()) :: t()
  def forget_agent_task(%__MODULE__{} = state, session) do
    connection = AgentConnection.forget_task(state.agent_connection, session)
    %{state | agent_connection: connection}
  end

  @doc "Clears a task's approval once its session accepted an answer or said none is pending."
  @spec resolve_agent_task_approval(t(), pid(), MingaAgent.ToolApproval.Target.t()) :: t()
  def resolve_agent_task_approval(%__MODULE__{} = state, session, target) do
    connection = AgentConnection.resolve_task_approval(state.agent_connection, session, target)
    %{state | agent_connection: connection}
  end

  @doc "Records the \"needs you\" alert just posted for a task."
  @spec post_agent_task_alert(t(), pid(), <<_::128>>) :: t()
  def post_agent_task_alert(%__MODULE__{} = state, session, id) do
    %{
      state
      | agent_connection: AgentConnection.post_task_alert(state.agent_connection, session, id)
    }
  end

  @doc "Records that a task's posted alert was withdrawn."
  @spec withdraw_agent_task_alert(t(), pid()) :: t()
  def withdraw_agent_task_alert(%__MODULE__{} = state, session) do
    %{
      state
      | agent_connection: AgentConnection.withdraw_task_alert(state.agent_connection, session)
    }
  end

  @doc "Commits an extension snapshot transition unless semantic Editor state superseded it."
  @spec accept_extension_event_result(t(), t(), t()) :: {:ok, t()} | :stale
  def accept_extension_event_result(
        %__MODULE__{} = current,
        %__MODULE__{} = base,
        %__MODULE__{} = candidate
      ) do
    # The invoking key is recorded after its handler schedules the callback.
    # Preserve that diagnostic history just like render progress, without
    # accepting another interaction (whose generation has advanced).
    history = current.interaction.keystroke_history
    base = %{base | interaction: Interaction.accept_keystroke_history(base.interaction, history)}

    if current == %{base | render: current.render} do
      interaction = Interaction.accept_keystroke_history(candidate.interaction, history)
      {:ok, %{candidate | render: current.render, interaction: interaction}}
    else
      :stale
    end
  end

  @doc "Routes subsequent keys to the input scope owned by the focused surface."
  @spec focus_keymap_scope(t(), Minga.Keymap.Scope.scope_name()) :: t()
  def focus_keymap_scope(%__MODULE__{} = state, scope) do
    %{state | workspace: SessionState.set_keymap_scope(state.workspace, scope)}
  end

  @doc "Atomically integrates a synchronous focused renderer receipt."
  @spec integrate_synchronous_renderer_receipt(
          t(),
          RenderReceipt.t(),
          WindowObservation.revision_reads()
        ) ::
          t()
  def integrate_synchronous_renderer_receipt(
        %__MODULE__{} = state,
        %RenderReceipt{} = receipt,
        revisions
      ) do
    correlation =
      RenderCorrelation.accept_synchronous_receipt(
        state.render.render_correlation,
        receipt.intent_revision,
        receipt.frame_seq
      )

    commit_renderer_receipt(state, receipt, correlation, revisions)
  end

  @doc "Atomically integrates a fresh asynchronous receipt or returns its stale reason."
  @spec integrate_renderer_receipt(
          t(),
          RenderReceipt.t(),
          WindowObservation.revision_reads() | (-> WindowObservation.revision_reads())
        ) :: {t(), render_receipt_result()}
  def integrate_renderer_receipt(%__MODULE__{} = state, %RenderReceipt{} = receipt, revisions) do
    case RenderCorrelation.classify_receipt(
           state.render.render_correlation,
           receipt.intent_revision,
           receipt.frame_seq
         ) do
      {:stale, reason} ->
        {state, {:stale, reason}}

      {:fresh, revision} ->
        integrate_fresh_renderer_receipt(
          state,
          RenderReceipt.correlate(receipt, revision),
          revisions
        )
    end
  end

  @doc "Installs the Editor's matching offers and presentation for a captured panel revision."
  @spec install_panel_offers(t(), MingaEditor.Extension.PanelOffers.t()) :: t()
  def install_panel_offers(%__MODULE__{extension_surfaces: surfaces} = state, offers) do
    %{state | extension_surfaces: %{surfaces | panel_offers: offers}}
  end

  @doc "Installs the panel action bindings from an acknowledged frontend frame."
  @spec install_displayed_panel_offers(t(), %{
          pos_integer() => MingaEditor.Extension.PanelOffers.target()
        }) :: t()
  def install_displayed_panel_offers(%__MODULE__{extension_surfaces: surfaces} = state, offers) do
    %{state | extension_surfaces: %{surfaces | displayed_panel_offers: offers}}
  end

  @doc "Records observed native extension focus separately from the acknowledged frame."
  @spec install_native_focus(t(), MingaEditor.Extension.NativeFocus.selection()) :: t()
  def install_native_focus(%__MODULE__{extension_surfaces: surfaces} = state, focus) do
    %{state | extension_surfaces: %{surfaces | native_focus: focus}}
  end

  @doc "Installs the Editor’s pinned sidebar selection and publication."
  @spec install_sidebar_view(t(), MingaEditor.Extension.Sidebar.View.t()) :: t()
  def install_sidebar_view(%__MODULE__{extension_surfaces: surfaces} = state, view) do
    %{state | extension_surfaces: %{surfaces | sidebar_view: view}}
  end

  @doc "Installs the sidebar offer from an acknowledged frontend frame."
  @spec install_displayed_sidebar_offer(t(), MingaEditor.Extension.Sidebar.Offers.target() | nil) ::
          t()
  def install_displayed_sidebar_offer(%__MODULE__{extension_surfaces: surfaces} = state, offer) do
    %{state | extension_surfaces: %{surfaces | displayed_sidebar_offer: offer}}
  end

  @doc "Advances the semantic render revision and installs it through the Render owner."
  @spec submit_render_intent(t()) :: {t(), pos_integer()}
  def submit_render_intent(%__MODULE__{} = state) do
    state = MingaEditor.Shell.Traditional.SnapshotDrawer.synchronize_filter(state)
    {correlation, revision} = RenderCorrelation.submit(state.render.render_correlation)
    render = RenderState.accept_correlation(state.render, correlation)
    {%{state | render: render}, revision}
  end

  @doc "Transfers one queued keyframe request to the renderer boundary."
  @spec take_keyframe_request(t()) :: {boolean(), t()}
  def take_keyframe_request(%__MODULE__{} = state) do
    {keyframe?, correlation} =
      RenderCorrelation.take_keyframe_request(state.render.render_correlation)

    render = RenderState.accept_correlation(state.render, correlation)
    {keyframe?, %{state | render: render}}
  end

  @doc "Accepts frontend dimensions and capabilities, then resets render observations."
  @spec accept_frontend_ready(
          t(),
          MingaEditor.Viewport.t(),
          MingaEditor.Frontend.Capabilities.t(),
          non_neg_integer(),
          MingaEditor.Frontend.Adapter.ready_origin()
        ) :: t()
  def accept_frontend_ready(
        %__MODULE__{} = state,
        %MingaEditor.Viewport{} = viewport,
        %MingaEditor.Frontend.Capabilities{} = capabilities,
        text_inset,
        origin
      ) do
    frontend =
      state.frontend
      |> FrontendState.resize_terminal(viewport, text_inset)
      |> FrontendState.accept_capabilities(capabilities)
      |> FrontendState.clear_native_presentation()
      |> FrontendState.clear_connection_reports()
      |> FrontendState.clear_picker_rows()
      |> FrontendState.clear_file_dialog()

    # The acknowledged layout still describes the visible presentation after
    # an in-place reset. Discarding it would change an otherwise identical intent.
    invalidate_layout? =
      origin == :new_connection or viewport != state.frontend.terminal_viewport or
        text_inset != state.frontend.text_inset or capabilities != state.frontend.capabilities

    state = reset_frontend_render_state(%{state | frontend: frontend})

    state =
      if origin == :new_connection,
        do: MingaEditor.Shell.Traditional.SnapshotDrawer.retire_connection(state),
        else: state

    if invalidate_layout?,
      do: %{state | render: RenderState.invalidate_layout(state.render)},
      else: state
  end

  @doc """
  Records whether the frontend is in the foreground, and says whether that changed what the editor knew.

  The second element is the new status when it differs from the old one, so the caller can tell other parts of Minga exactly once.
  """
  @spec report_frontend_foreground(t(), :foreground | :background) ::
          {t(), :foreground | :background | :unchanged}
  def report_frontend_foreground(%__MODULE__{} = state, status) do
    if FrontendState.foreground(state.frontend) == status do
      {state, :unchanged}
    else
      {%{state | frontend: FrontendState.report_foreground(state.frontend, status)}, status}
    end
  end

  @doc "Replaces the terminal frontend's report of its host terminal's features."
  @spec accept_terminal_report(t(), MingaEditor.Frontend.TerminalReport.t()) :: t()
  def accept_terminal_report(%__MODULE__{} = state, report),
    do: %{state | frontend: FrontendState.accept_terminal_report(state.frontend, report)}

  @doc "Records how many result rows the frontend's picker list shows."
  @spec report_picker_rows(t(), pos_integer()) :: t()
  def report_picker_rows(%__MODULE__{} = state, rows),
    do: %{state | frontend: FrontendState.report_picker_rows(state.frontend, rows)}

  @doc "Returns how many rows one picker page moves, from the frontend's last report."
  @spec picker_page_rows(t()) :: pos_integer()
  def picker_page_rows(%__MODULE__{frontend: frontend}),
    do: FrontendState.picker_page_rows(frontend)

  @doc "Accepts frontend dimensions and invalidates layout observations."
  @spec resize_frontend(t(), MingaEditor.Viewport.t(), non_neg_integer()) :: t()
  def resize_frontend(%__MODULE__{} = state, %MingaEditor.Viewport{} = viewport, text_inset \\ 0) do
    frontend = FrontendState.resize_terminal(state.frontend, viewport, text_inset)
    render = RenderState.invalidate_layout(state.render)
    %{state | frontend: frontend, render: render}
  end

  @doc "Clears render observations after frontend state loss."
  @spec reset_frontend_render_state(t()) :: t()
  def reset_frontend_render_state(%__MODULE__{} = state) do
    correlation = RenderCorrelation.frontend_ready(state.render.render_correlation)
    render = RenderState.accept_correlation(state.render, correlation)
    %{state | render: render}
  end

  @doc "Ensures the per-editor message stream has an identity before it is offered."
  @spec ensure_message_stream(t()) :: t()
  def ensure_message_stream(%__MODULE__{} = state),
    do: %{state | render: RenderState.ensure_message_stream(state.render)}

  @doc "Purely adds or activates a buffer across workspace and lifecycle owners."
  @spec register_buffer(t(), pid(), MingaEditor.Shell.buffer_add_context()) ::
          {t(), buffer_registration_result()}
  def register_buffer(%__MODULE__{workspace: %{buffers: buffers}} = state, pid, context)
      when is_pid(pid) and context in [:open, :preview] do
    already_registered? = pid in buffers.list

    buffers =
      if already_registered? do
        Buffers.switch_to(buffers, Enum.find_index(buffers.list, &(&1 == pid)))
      else
        Buffers.add(buffers, pid)
      end

    workspace =
      state.workspace
      |> SessionState.set_buffers(buffers)
      |> SessionState.activate_buffer(buffers)

    MingaEditor.State.Launchpad.maybe_release_git_watches(
      state.workspace.launchpad,
      workspace.launchpad,
      state.extension_surfaces.events_registry
    )

    {_consumed_context, lifecycle} =
      BufferLifecycle.consume_buffer_context(state.buffer_lifecycle)

    state = %{state | workspace: workspace, buffer_lifecycle: lifecycle}
    result = if already_registered?, do: :already_registered, else: {:monitor, pid}
    {state, result}
  end

  @doc """
  Takes a pending picker preview: returns whether the next buffer selection was only a preview, and clears it.

  The buffer picker on the project home uses it so that moving through the list never switches tabs; only a confirmed selection does.
  """
  @spec take_preview(t()) :: {boolean(), t()}
  def take_preview(%__MODULE__{} = state) do
    {context, lifecycle} = BufferLifecycle.consume_buffer_context(state.buffer_lifecycle)
    {context == :preview, %{state | buffer_lifecycle: lifecycle}}
  end

  @doc "Purely installs a workflow-calculated buffer shell transition into the root."
  @spec install_buffer_shell_transition(t(), ShellRuntime.t(), SessionState.t()) :: t()
  def install_buffer_shell_transition(
        %__MODULE__{} = state,
        %ShellRuntime{} = runtime,
        %SessionState{} = workspace
      ) do
    MingaEditor.State.Launchpad.maybe_release_git_watches(
      state.workspace.launchpad,
      workspace.launchpad,
      state.extension_surfaces.events_registry
    )

    %{state | workspace: workspace, shell_runtime: runtime}
  end

  @doc "Activates a buffer selection on workspace state and releases any departing Home watches."
  @spec activate_workspace_buffer(t(), SessionState.buffer_activation(), keyword()) :: t()
  def activate_workspace_buffer(%__MODULE__{} = state, activation, opts \\ [])
      when is_list(opts) do
    workspace = SessionState.activate_buffer(state.workspace, activation, opts)

    MingaEditor.State.Launchpad.maybe_release_git_watches(
      state.workspace.launchpad,
      workspace.launchpad,
      state.extension_surfaces.events_registry
    )

    %{state | workspace: workspace}
  end

  @doc "Keeps a buffer in the Editor inventory even when no tab owns it."
  @spec retain_unplaced_file(t(), pid()) :: t()
  def retain_unplaced_file(%__MODULE__{} = state, pid) when is_pid(pid),
    do: %{state | buffer_lifecycle: BufferLifecycle.retain_file(state.buffer_lifecycle, pid)}

  @doc "Correlates a buffer's DOWN notification with the monitor established by the editor."
  @spec record_buffer_monitor(t(), pid(), reference()) :: t()
  def record_buffer_monitor(%__MODULE__{} = state, pid, ref) do
    lifecycle = BufferLifecycle.record_monitor(state.buffer_lifecycle, pid, ref)
    %{state | buffer_lifecycle: lifecycle}
  end

  @doc "Installs the prepared display identity of a registered buffer."
  @spec record_buffer_identity(t(), pid(), BufferLifecycle.FileIdentities.source() | nil) :: t()
  def record_buffer_identity(%__MODULE__{} = state, pid, source) do
    lifecycle = BufferLifecycle.record_file_identity(state.buffer_lifecycle, pid, source)
    %{state | buffer_lifecycle: lifecycle}
  end

  @doc "Forgets identities unowned by the live workspace, surviving tabs, or Editor retention."
  @spec prune_buffer_identities(t()) :: t()
  def prune_buffer_identities(%__MODULE__{workspace: workspace} = state) do
    open_pids =
      [workspace.buffers.active, workspace.buffers.help | workspace.buffers.list]
      |> Enum.reduce(state.buffer_lifecycle.retained_files, fn
        pid, open when is_pid(pid) -> MapSet.put(open, pid)
        _missing, open -> open
      end)

    open_pids =
      Enum.reduce(workspace.windows.map, open_pids, fn
        {_id, %{content: {:buffer, pid}}}, open -> MapSet.put(open, pid)
        _non_buffer, open -> open
      end)

    open_pids =
      case traditional_tab_bar(state.shell_runtime) do
        %TabBar{} = tabs -> Enum.reduce(TabBar.buffer_pids(tabs), open_pids, &MapSet.put(&2, &1))
        nil -> open_pids
      end

    lifecycle = BufferLifecycle.retain_file_identities(state.buffer_lifecycle, open_pids)
    %{state | buffer_lifecycle: lifecycle}
  end

  @doc "Records recent 0-based cursor lines for file paths in `buffer_lifecycle`."
  @spec record_recent_cursors(t(), [{String.t(), non_neg_integer()}]) :: t()
  def record_recent_cursors(%__MODULE__{} = state, entries) when is_list(entries) do
    %{state | buffer_lifecycle: BufferLifecycle.record_cursors(state.buffer_lifecycle, entries)}
  end

  @doc "Records recent 0-based cursor lines for file paths not already tracked in `buffer_lifecycle`."
  @spec record_recent_cursors_if_absent(t(), [{String.t(), non_neg_integer()}]) :: t()
  def record_recent_cursors_if_absent(%__MODULE__{} = state, entries) when is_list(entries) do
    %{
      state
      | buffer_lifecycle:
          BufferLifecycle.record_cursors_if_absent(state.buffer_lifecycle, entries)
    }
  end

  @doc "Records crash-announcement metadata before a buffer exits."
  @spec record_buffer_crash(t(), Minga.Events.BufferCrashedEvent.t()) :: t()
  def record_buffer_crash(%__MODULE__{} = state, %Minga.Events.BufferCrashedEvent{} = crash),
    do: %{state | buffer_lifecycle: BufferLifecycle.record_crash(state.buffer_lifecycle, crash)}

  @doc "Takes the crash a dead buffer announced, or `nil` when it stopped without one."
  @spec take_buffer_crash(t(), pid()) :: {BufferLifecycle.crash() | nil, t()}
  def take_buffer_crash(%__MODULE__{} = state, pid) when is_pid(pid) do
    {crash, lifecycle} = BufferLifecycle.take_crash(state.buffer_lifecycle, pid)
    {crash, %{state | buffer_lifecycle: lifecycle}}
  end

  @doc "Remembers that crash recovery reopened this buffer."
  @spec mark_buffer_crash_recovered(t(), pid()) :: t()
  def mark_buffer_crash_recovered(%__MODULE__{} = state, pid) when is_pid(pid) do
    lifecycle = BufferLifecycle.mark_crash_recovered(state.buffer_lifecycle, pid)
    %{state | buffer_lifecycle: lifecycle}
  end

  @doc "Removes a retired buffer across every root owner and returns its retired LSP operations."
  @spec retire_buffer(t(), pid()) :: {t(), [LSPState.retired_operation()], [pid()]}
  def retire_buffer(%__MODULE__{} = state, pid) when is_pid(pid) do
    {lsp, retired_operations, leftover_workers} =
      LSPState.retire_buffer_operations(state.lsp, pid)

    feedback = settle_retired_lsp_feedback(state.feedback, retired_operations)
    state = do_remove_buffer(state, pid, lsp, feedback)
    {state, retired_operations, leftover_workers}
  end

  @doc "Removes a retired buffer across every root owner that retains its identity."
  @spec remove_buffer(t(), pid()) :: t()
  def remove_buffer(%__MODULE__{} = state, pid) when is_pid(pid),
    do: elem(retire_buffer(state, pid), 0)

  @spec do_remove_buffer(t(), pid(), LSPState.t(), Feedback.t()) :: t()
  defp do_remove_buffer(state, pid, lsp, feedback) do
    parser = ParserState.retire_buffer(state.parser, pid)

    lifecycle =
      state.buffer_lifecycle
      |> record_window_cursors_for_buffer(state.workspace.windows.map, pid)
      |> BufferLifecycle.retire_monitor(pid)

    workspace =
      state.workspace
      |> SessionState.retire_buffer(pid)
      |> SessionState.retire_agent_prompt_buffer(pid)
      |> SessionState.retire_keep_input(pid)

    runtime = ShellRuntime.retire_buffer(state.shell_runtime, pid)
    remote = Remote.retire_buffer(state.remote, pid)

    %{
      state
      | parser: parser,
        buffer_lifecycle: lifecycle,
        workspace: workspace,
        shell_runtime: runtime,
        lsp: lsp,
        feedback: feedback,
        remote: remote
    }
    |> Conversations.retire_prompt_buffer(pid)
  end

  @spec settle_retired_lsp_feedback(Feedback.t(), [LSPState.retired_operation()]) :: Feedback.t()
  defp settle_retired_lsp_feedback(feedback, retired_operations) do
    Enum.reduce(retired_operations, feedback, fn
      {_ref, {:workspace_operation, :rename, operation_id, _tab_id, _context}, _worker}, acc ->
        finish_retired_operation_feedback(acc, operation_id, "Rename cancelled: buffer closed")

      {_ref, {:navigation, {:references, operation_id}, _context, _tab_id, _cursor, _focus},
       _worker},
      acc ->
        finish_retired_operation_feedback(
          acc,
          operation_id,
          "References cancelled: buffer closed"
        )

      _other, acc ->
        acc
    end)
  end

  @spec finish_retired_operation_feedback(Feedback.t(), Operation.id(), String.t()) ::
          Feedback.t()
  defp finish_retired_operation_feedback(feedback, operation_id, message) do
    if OperationFeedback.active?(feedback.operation_feedback, operation_id) do
      Feedback.finish_operation(feedback, operation_id, :stale, message)
    else
      feedback
    end
  end

  @doc "Enters the zero-buffer launchpad and retires every departing file tab operation."
  @spec enter_empty_state(t()) :: t()
  def enter_empty_state(%__MODULE__{} = state) do
    state =
      state
      |> record_open_window_cursors()
      |> retire_file_tab_operations()

    runtime = remove_file_tabs(state.shell_runtime)

    workspace = SessionState.enter_empty_state(state.workspace, home_opts(state))

    %{state | shell_runtime: runtime, workspace: workspace}
    |> prune_buffer_identities()
    |> Launchpad.recover_home_image_prompt()
    |> Launchpad.refresh_readiness()
  end

  @doc "Marks the home's recent projects that have unsaved text waiting, when the home shows (startup recovery)."
  @spec mark_home_waiting(t(), [Minga.Session.waiting_project()]) :: t()
  def mark_home_waiting(
        %__MODULE__{workspace: %{launchpad: %MingaEditor.State.Launchpad{} = home}} = state,
        [_ | _] = waiting
      ) do
    home = MingaEditor.State.Launchpad.mark_waiting(home, waiting)
    %{state | workspace: SessionState.set_launchpad(state.workspace, home)}
  end

  def mark_home_waiting(%__MODULE__{} = state, _waiting), do: state

  @doc """
  Shows the project home: the active tab steps aside with a snapshot of its buffers, windows and splits, and the home is what shows while no tab is active (`SPC p h`, or leaving a task).

  Opening any of the tab's files, or the task's row on the home, switches back to the tab and restores the snapshot. Callers that leave an agent tab stash its agent state first (`MingaEditor.TabWorkflow.leave_to_home/1`).
  """
  @spec show_home(t()) :: t()
  def show_home(%__MODULE__{} = state) do
    state = record_open_window_cursors(state)

    case traditional_tab_bar(state.shell_runtime) do
      %TabBar{active_id: current_id} = tab_bar when is_integer(current_id) ->
        state = retire_file_tab_operations(state)
        context = TabContext.snapshot(state.workspace)
        tab_bar = tab_bar |> TabBar.update_context(current_id, context) |> TabBar.step_aside()
        runtime = install_tab_bar(state.shell_runtime, tab_bar)
        workspace = SessionState.enter_home(state.workspace, home_opts(state))

        %{state | shell_runtime: runtime, workspace: workspace}
        |> Launchpad.recover_home_image_prompt()
        |> Launchpad.refresh_readiness()

      _no_active_tab ->
        %{state | workspace: SessionState.enter_home(state.workspace, home_opts(state))}
        |> Launchpad.recover_home_image_prompt()
        |> Launchpad.refresh_readiness()
    end
  end

  @spec home_opts(t()) :: keyword()
  defp home_opts(%__MODULE__{} = state) do
    [
      project_root: SessionState.project_root(state.workspace),
      project_server: state.interaction.project_server,
      events_registry: state.extension_surfaces.events_registry,
      editing_model: state.interaction.editing_model
    ]
  end

  @spec record_open_window_cursors(t()) :: t()
  defp record_open_window_cursors(%__MODULE__{} = state) do
    entries =
      for {_id, %{content: {:buffer, pid}, cursor: {line, _col}}} <- state.workspace.windows.map,
          path <- FileIdentities.local_paths(state.buffer_lifecycle.file_identities, pid),
          do: {path, line}

    record_recent_cursors_if_absent(state, entries)
  end

  @spec record_window_cursors_for_buffer(BufferLifecycle.t(), map(), pid()) :: BufferLifecycle.t()
  defp record_window_cursors_for_buffer(lifecycle, windows_map, pid) do
    entries =
      for {_id, %{content: {:buffer, ^pid}, cursor: {line, _col}}} <- windows_map,
          path <- FileIdentities.local_paths(lifecycle.file_identities, pid),
          do: {path, line}

    BufferLifecycle.record_cursors(lifecycle, entries)
  end

  @doc "Restores a tab context and installs synthesized defaults for a brand-new tab."
  @spec restore_tab_context(t(), Tab.context() | Tab.legacy_context()) :: t()
  def restore_tab_context(%__MODULE__{} = state, context) when is_map(context) do
    {context, runtime} = resolve_tab_context(state, context)
    workspace = SessionState.restore_tab_context(state.workspace, context)
    workspace = activate_file_tab_buffer(workspace, runtime)
    %{state | workspace: workspace, shell_runtime: runtime}
  end

  @doc "Updates a background tab's stored context without activating it or changing the front workspace."
  @spec install_background_tab_context(t(), Tab.id(), Tab.context()) :: t()
  def install_background_tab_context(%__MODULE__{} = state, tab_id, %Tab.Context{} = context)
      when is_integer(tab_id) do
    case traditional_tab_bar(state.shell_runtime) do
      %TabBar{active_id: active_id} = tab_bar when active_id != tab_id ->
        updated_bar = TabBar.update_context(tab_bar, tab_id, context)
        %{state | shell_runtime: install_tab_bar(state.shell_runtime, updated_bar)}

      _active_or_absent ->
        state
    end
  end

  @doc "Purely switches tab-owned root values and returns the selected tab."
  @spec switch_tab(t(), Tab.id()) :: {t(), tab_switch_result()}
  def switch_tab(%__MODULE__{} = state, target_id) do
    case traditional_tab_bar(state.shell_runtime) do
      nil ->
        {state, :unchanged}

      %TabBar{active_id: ^target_id} ->
        {state, :unchanged}

      %TabBar{active_id: current_id} = tab_bar ->
        switch_existing_tab(state, tab_bar, current_id, TabBar.get(tab_bar, target_id))
    end
  end

  @doc "Retires tab-scoped LSP correlations and their operation feedback atomically."
  @spec retire_lsp_operations_for_tab(t(), Tab.id() | nil) :: t()
  def retire_lsp_operations_for_tab(%__MODULE__{} = state, nil), do: state

  def retire_lsp_operations_for_tab(%__MODULE__{} = state, tab_id) do
    {requests, lsp} = LSPState.take_operation_requests_for_tab(state.lsp, tab_id)

    feedback =
      Enum.reduce(requests, state.feedback, fn request, feedback ->
        {kind, operation_id} = tab_operation_identity(request, tab_id)

        operation_feedback =
          OperationFeedback.finish(
            feedback.operation_feedback,
            operation_id,
            :stale,
            lsp_operation_tab_departure_message(kind)
          )

        Feedback.accept_operation_feedback(feedback, operation_feedback)
      end)

    %{state | lsp: lsp, feedback: feedback}
  end

  @spec tab_operation_identity(LSPState.operation_request(), Tab.id()) ::
          {:references | :rename, Operation.id()}
  defp tab_operation_identity(
         {:navigation, {:references, operation_id}, _context, tab_id, _cursor, _focus},
         tab_id
       ),
       do: {:references, operation_id}

  defp tab_operation_identity(
         {:workspace_operation, kind, operation_id, tab_id, _context},
         tab_id
       ),
       do: {kind, operation_id}

  @spec integrate_fresh_renderer_receipt(
          t(),
          RenderReceipt.t(),
          WindowObservation.revision_reads() | (-> WindowObservation.revision_reads())
        ) ::
          {t(), render_receipt_result()}
  defp integrate_fresh_renderer_receipt(state, receipt, revisions) do
    if renderer_receipt_shell_current?(state, receipt) do
      revisions = if is_function(revisions, 0), do: revisions.(), else: revisions

      correlation =
        RenderCorrelation.accept_receipt(
          state.render.render_correlation,
          receipt.intent_revision,
          receipt.frame_seq
        )

      {commit_renderer_receipt(state, receipt, correlation, revisions), :applied}
    else
      {state, {:stale, :shell_identity}}
    end
  end

  @spec commit_renderer_receipt(
          t(),
          RenderReceipt.t(),
          RenderCorrelation.t(),
          WindowObservation.revision_reads()
        ) :: t()
  defp commit_renderer_receipt(state, receipt, correlation, revisions) do
    {workspace, runtime, render} =
      ReceiptProjection.project(
        state.workspace,
        state.shell_runtime,
        state.render,
        receipt,
        correlation,
        revisions
      )

    %{state | workspace: workspace, shell_runtime: runtime, render: render}
  end

  @spec renderer_receipt_shell_current?(t(), RenderReceipt.t()) :: boolean()
  defp renderer_receipt_shell_current?(%__MODULE__{} = state, %RenderReceipt{} = receipt) do
    case receipt.shell_identity do
      %ShellIdentity{} = identity ->
        receipt.shell_id == ShellRuntime.id(state.shell_runtime) and
          ShellRuntime.matches_identity?(state.shell_runtime, identity)

      _missing_or_invalid ->
        false
    end
  end

  @spec switch_existing_tab(t(), TabBar.t(), Tab.id() | nil, Tab.t() | nil) ::
          {t(), tab_switch_result()}
  defp switch_existing_tab(%__MODULE__{} = state, _tab_bar, _current_id, nil),
    do: {state, :unchanged}

  defp switch_existing_tab(%__MODULE__{} = state, tab_bar, current_id, %Tab{} = target) do
    state = retire_lsp_operations_for_tab(state, current_id)
    context = TabContext.snapshot(state.workspace)

    tab_bar =
      tab_bar
      |> TabBar.snapshot_and_switch(current_id, context, target.id)

    runtime = install_tab_bar(state.shell_runtime, tab_bar)
    state = %{state | shell_runtime: runtime}
    state = restore_tab_context(state, target.context)
    render = RenderState.invalidate_layout(state.render)
    {%{state | render: render}, {:switched, target}}
  end

  @spec resolve_tab_context(t(), Tab.context() | Tab.legacy_context()) ::
          {Tab.context(), ShellRuntime.t()}
  defp resolve_tab_context(%__MODULE__{} = state, context) do
    if TabContext.empty?(context) do
      synthesized = new_tab_context(state)
      {synthesized, install_active_tab_context(state.shell_runtime, synthesized)}
    else
      {TabContext.from_map(context), state.shell_runtime}
    end
  end

  @spec new_tab_context(t()) :: Tab.context()
  defp new_tab_context(%__MODULE__{} = state) do
    TabContext.new_file(state.workspace, state.frontend.terminal_viewport)
  end

  @spec install_active_tab_context(ShellRuntime.t(), Tab.context()) :: ShellRuntime.t()
  defp install_active_tab_context(runtime, context) do
    case traditional_tab_bar(runtime) do
      %TabBar{active_id: active_id} = tab_bar ->
        install_tab_bar(runtime, TabBar.update_context(tab_bar, active_id, context))

      nil ->
        runtime
    end
  end

  @spec activate_file_tab_buffer(SessionState.t(), ShellRuntime.t()) :: SessionState.t()
  defp activate_file_tab_buffer(workspace, runtime) do
    case traditional_tab_bar(runtime) do
      %TabBar{} = tab_bar ->
        case TabBar.active(tab_bar) do
          %Tab{kind: :file} -> SessionState.activate_buffer(workspace, workspace.buffers)
          _agent_or_missing -> workspace
        end

      nil ->
        workspace
    end
  end

  @spec retire_file_tab_operations(t()) :: t()
  defp retire_file_tab_operations(%__MODULE__{} = state) do
    case traditional_tab_bar(state.shell_runtime) do
      %TabBar{tabs: tabs} ->
        tabs
        |> Enum.filter(&(&1.kind == :file))
        |> Enum.reduce(state, fn tab, acc -> retire_lsp_operations_for_tab(acc, tab.id) end)

      nil ->
        state
    end
  end

  @spec remove_file_tabs(ShellRuntime.t()) :: ShellRuntime.t()
  defp remove_file_tabs(runtime) do
    case traditional_tab_bar(runtime) do
      %TabBar{} = tab_bar -> install_tab_bar(runtime, TabBar.remove_file_tabs(tab_bar))
      nil -> runtime
    end
  end

  @spec traditional_tab_bar(ShellRuntime.t()) :: TabBar.t() | nil
  defp traditional_tab_bar(%ShellRuntime{state: %ShellState{} = shell_state}) do
    ShellState.tab_bar(shell_state)
  end

  defp traditional_tab_bar(%ShellRuntime{}), do: nil

  @spec install_tab_bar(ShellRuntime.t(), TabBar.t()) :: ShellRuntime.t()
  defp install_tab_bar(%ShellRuntime{} = runtime, %TabBar{} = tab_bar) do
    shell_state = ShellState.install_tab_bar(ShellRuntime.state(runtime), tab_bar)
    ShellRuntime.install_traditional_state(runtime, shell_state)
  end

  @doc "Updates the active editing model (`:vim` or `:cua`) on interaction state."
  @spec set_editing_model(t(), :vim | :cua) :: t()
  def set_editing_model(%__MODULE__{interaction: interaction} = state, model)
      when model in [:vim, :cua] do
    %{state | interaction: Interaction.put_editing_model(interaction, model)}
  end

  @spec lsp_operation_tab_departure_message(:references | :rename) :: String.t()
  defp lsp_operation_tab_departure_message(:references),
    do: "References response ignored after tab switch"

  defp lsp_operation_tab_departure_message(:rename),
    do: "Rename response ignored after tab switch"
end
