defmodule MingaAgent.Session do
  @moduledoc """
  Manages the lifecycle of one AI agent conversation.

  The session holds conversation history, tracks agent status, and coordinates between the provider and the editor UI. Each session is supervised independently under `MingaAgent.Supervisor`.

  ## Status lifecycle

      :idle → :thinking → :tool_executing → :thinking → ... → :idle
                 ↓                              ↓
              :error                          :error

  ## Subscribing to events

  Call `subscribe/2` with a pid to receive `{:agent_event, session_pid, event}`
  messages. The editor uses this to update the modeline and chat panel.

  `{:transcript_activity, session_id, last_message_at}` reports the transcript's
  stored wall-clock timestamp in milliseconds on subscription and before
  `:messages_changed`. Reading or restoring history does not renew that timestamp.
  """

  use GenServer

  alias Minga.Config.Options
  alias Minga.Project.ProtectedPaths
  alias MingaAgent.Branch
  alias MingaAgent.Checklist
  alias Minga.Extension.CodeLease
  alias MingaAgent.ModelDiscovery
  alias MingaAgent.Config, as: AgentConfig
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Snapshot, as: CredentialSnapshot
  alias MingaAgent.Credentials.Secret
  alias MingaAgent.DraftAttachment
  alias MingaAgent.DraftFileMentions
  alias MingaAgent.DraftImages
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.Event
  alias MingaAgent.EventLog
  alias MingaAgent.EventLog.Failure
  alias MingaAgent.Compaction
  alias MingaAgent.Compaction.BranchSummary
  alias MingaAgent.Hooks.CompactFailedPayload
  alias MingaAgent.Hooks.Dispatcher, as: HookDispatcher
  alias MingaAgent.Hooks.PreBranchSwitchPayload
  alias MingaAgent.Hooks.PreCompactPayload
  alias MingaAgent.Hooks.Registry, as: HookRegistry
  alias MingaAgent.Hooks.SessionEndPayload
  alias MingaAgent.Hooks.SessionStartPayload
  alias MingaAgent.Hooks.NotificationPayload
  alias MingaAgent.Hooks.Result, as: HookResult
  alias MingaAgent.Hooks.StopPayload
  alias MingaAgent.Hooks.UserPromptSubmitPayload
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.InferenceRouteRegistry.UsageLimits
  alias MingaAgent.ArtifactStores
  alias MingaAgent.ArtifactStore
  alias MingaAgent.ArtifactStorage.FaultInjector
  alias MingaAgent.ArtifactStores.Runtime, as: ArtifactRuntime
  alias MingaAgent.Message
  alias MingaAgent.ModelCandidate
  alias MingaAgent.ModelGateway
  alias MingaAgent.ModelResolver
  alias MingaAgent.ModelSelection
  alias MingaAgent.Redaction
  alias MingaAgent.ModelSelection.Policy.RequestCapacity
  alias MingaAgent.ModelSelection.Stored
  alias MingaAgent.Provider.Status, as: ProviderStatus
  alias MingaAgent.Provider.StatusChangedEvent, as: ProviderStatusChangedEvent
  alias MingaAgent.ProviderRegistry
  alias MingaAgent.ProviderResolver
  alias MingaAgent.ProjectView
  alias MingaAgent.Question
  alias MingaAgent.Question.Pending, as: PendingQuestion
  alias MingaAgent.Question.Target, as: QuestionTarget
  alias MingaAgent.SessionMetadata
  alias MingaAgent.Session.ChecklistArchive
  alias MingaAgent.Session.Connection
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.ConnectionTarget
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.Dispatch
  alias MingaAgent.Session.ModelSwitch
  alias MingaAgent.Session.FileChange
  alias MingaAgent.Session.LiveEffects
  alias Minga.Buffer.CancellationGate
  alias Minga.Buffer.EffectAdmission
  alias Minga.Buffer.FileMutation.Admission
  alias MingaAgent.Session.Outcome
  alias MingaAgent.Session.Prefix
  alias MingaAgent.Session.PrefixStore
  alias MingaAgent.Session.PortableHistory
  alias MingaAgent.Session.Request
  alias MingaAgent.Session.ProviderLifecycle
  alias MingaAgent.Session.Persistence
  alias MingaAgent.Session.SubscriberAttachment
  alias MingaAgent.Session.SubscriberLifecycle
  alias MingaAgent.Session.TaskTurn
  alias MingaAgent.Session.Transcript
  alias MingaAgent.Session.QueuedInputSummary
  alias MingaAgent.Session.TurnExecution
  alias Minga.RenderModel.UI.AgentChat.SendErrorRecovery
  require ProviderLifecycle

  alias Minga.Help.Lookup, as: HelpLookup

  alias MingaAgent.CommandHelp
  alias MingaAgent.Tools.MingaHelp

  @provider_help_name HelpLookup.name()

  defguardp is_registered_external_provider(provider)
            when is_struct(provider, ProviderLifecycle) and provider.registered_external?

  alias MingaAgent.SessionManager
  alias MingaAgent.SessionStore
  alias MingaAgent.SubagentContext
  alias MingaAgent.ProjectRules
  alias MingaAgent.ShellRules
  alias MingaAgent.ToolApproval
  alias MingaAgent.ToolApproval.MoveBinding
  alias MingaAgent.ToolApproval.Offer
  alias MingaAgent.UsageLimit
  alias MingaAgent.ToolApproval.Public, as: PublicApproval
  alias MingaAgent.ToolApproval.Target, as: ApprovalTarget
  alias MingaAgent.ToolCall
  alias MingaAgent.Tool.Context, as: ToolContext
  alias MingaAgent.TranscriptEntry
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Codec, as: OutputCodec
  alias MingaAgent.Tool.Output.Range
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.Tool.Invocation
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias MingaAgent.Tool.Spec, as: ToolSpec
  alias MingaAgent.WorkingFolder
  alias MingaAgent.WorktreeScope
  alias MingaAgent.Session.ChildLedger.Record, as: ChildRecord
  alias MingaAgent.Session.Children
  alias MingaAgent.Session.JobLedger
  alias MingaAgent.Session.JobLedger.Record, as: JobRecord
  alias MingaAgent.Session.JobNotice
  alias MingaAgent.Tools.JobOwner
  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaAgent.Tools.SandboxDenial
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.SandboxPolicy.Access
  alias MingaAgent.Providers.Native.ReqLLMAdapter
  alias ReqLLM.Context

  @typep reply_facts :: %{
           started_at_ms: integer(),
           entry_id: pos_integer() | nil,
           files: MapSet.t(String.t())
         }

  @typep seed_message :: Message.t() | {Message.t(), DateTime.t()}

  @typedoc "Agent session status."
  @type status :: TurnExecution.status()

  @typedoc "Pending tool approval data."
  @type pending_approval :: MingaAgent.ToolApproval.t()

  @typedoc "Tool trust lifetime."
  @type trust_scope :: TurnExecution.trust_scope()

  @typedoc "Context inherited by child subagent sessions."
  @type subagent_context :: SubagentContext.t()

  @typedoc "Callback that reports whether credentials are currently configured."
  @type credentials_configured_fn :: (-> boolean())

  @typedoc "Callback that acquires one local credential snapshot."
  @type credentials_snapshot_fn :: (-> CredentialSnapshot.t())

  @typedoc "Remote attachment role."
  @type attachment_role :: SubscriberLifecycle.role()

  @typedoc "Latest EventLog admission or persistence failure retained for reconnecting subscribers."
  @type event_log_failure :: Failure.t()

  @typedoc "How a session handles tool approvals when no interactive driver should answer them."
  @type tool_approval_policy ::
          :interactive | {:auto_approve, trust_scope()} | {:reject, String.t()}

  @typedoc "Why a compaction runs: `/compact`, the automatic threshold, or a request that did not fit."
  @type compaction_trigger :: :manual | :auto | :overflow

  @typedoc """
  A running compaction, or a move to another branch that waits for its summary or its `PreBranchSwitch` hook (`kind: {:branch, target}`). `waiters` are answered when it settles, `deferred` holds calls that would have started a turn, newest first, and `then` says what runs after it: `:retry` retries an overflowed request once after success, `:resume` continues a turn that stopped between tool rounds so the compaction could run, and `:release_queue` sends the prompts that were queued behind the turn.
  """
  @type compaction_run :: %{
          kind: :compaction | {:branch, branch_target()},
          task: Task.t(),
          trigger: compaction_trigger(),
          focus: String.t() | nil,
          preparation: Compaction.Preparation.t() | BranchSummary.Preparation.t() | nil,
          session_id: String.t(),
          base_revision: non_neg_integer(),
          line_id: pos_integer(),
          waiters: [GenServer.from()],
          deferred: [{term(), GenServer.from()}],
          then: compaction_then(),
          display_turn: pos_integer() | nil
        }

  @typep summary_source :: :hook | {:model, PortableHistory.gateway_producer() | nil}

  @typep summary_result ::
           {:ok, String.t(), Compaction.usage(), summary_source()}
           | {:cancelled, String.t()}
           | {:error, term()}

  @typedoc "Compacts the stored history on the provider's server (`MingaAgent.Provider.server_compactor/1`)."
  @type server_compact_fn :: ([ReqLLM.Message.t()] ->
                                {:ok, ReqLLM.Message.t(), non_neg_integer(), map()}
                                | {:error, term()})

  @typedoc "What runs after a compaction settles (see `t:compaction_run/0`)."
  @type compaction_then :: :none | :retry | {:resume, Request.t()} | :release_queue

  @typedoc """
  How full the conversation's context is, as `context_usage/1` reports it.

  `tokens` is `reported_tokens` (the provider's total for the last trusted response) plus `estimated_tokens` (characters / 4 for the `estimated_messages` after it). `context_window` is `nil` when the model's limit is unknown, and then so is `compacts_above`.
  """
  @type context_usage :: %{
          tokens: non_neg_integer(),
          reported_tokens: non_neg_integer(),
          estimated_tokens: non_neg_integer(),
          reported?: boolean(),
          messages: non_neg_integer(),
          estimated_messages: non_neg_integer(),
          context_window: pos_integer() | nil,
          reserve_tokens: non_neg_integer(),
          auto_compaction?: boolean(),
          compacts_above: non_neg_integer() | nil,
          instructions_tokens: non_neg_integer(),
          tool_schemas_tokens: non_neg_integer(),
          history_tokens: non_neg_integer(),
          draft_tokens: non_neg_integer(),
          total_estimated_tokens: non_neg_integer(),
          headroom_tokens: non_neg_integer() | nil,
          pressure_percent: non_neg_integer() | nil,
          pressure_high?: boolean(),
          prefix_available?: boolean()
        }

  @typedoc "Secret-free active model route, credential profile, and capability summary."
  @type model_routing :: %{
          model_name: String.t(),
          provider_name: String.t(),
          thinking_level: String.t() | nil,
          route_label: String.t(),
          credential_profile: String.t(),
          capabilities_label: String.t()
        }

  @typedoc "Aggregated session identity, turn/tool/error counts, usage, and pre-send context budget."
  @type usage_summary :: %{
          session_id: String.t(),
          title: String.t() | nil,
          created_at: DateTime.t() | nil,
          elapsed_ms: non_neg_integer(),
          turn_count: non_neg_integer(),
          tool_call_count: non_neg_integer(),
          tool_error_count: non_neg_integer(),
          usage: Event.token_usage(),
          context: context_usage(),
          model_routing: model_routing()
        }

  @typedoc "Internal session state."
  @type state :: %{
          session_id: String.t(),
          custom_title: String.t() | nil,
          archived?: boolean(),
          completed_turns: non_neg_integer() | nil,
          interrupted_on_restore?: boolean(),
          artifact_runtime: ArtifactRuntime.t() | nil,
          workdir: String.t() | nil,
          # `place` is where this session's provider works.
          # `working_folder` is where the conversation it shows works.
          # They differ only for a restored conversation that belongs somewhere else.
          place: MingaAgent.WorkingFolder.t() | nil,
          # What the conversation's record says about its folder. `:here` for one that began in this session.
          recorded_folder: MingaAgent.WorkingFolder.t() | :undecided | :here,
          working_folder: MingaAgent.WorkingFolder.t() | nil,
          stored_working_folder: term(),
          move_commit_seq: non_neg_integer(),
          move_commit_receipts: %{optional(term()) => move_commit_receipt()},
          move_commit_receipt_order: [term()],
          pending_volatile_recalls: %{
            optional(reference()) => {reference(), {pid(), binary()}, [TurnExecution.content()]}
          },
          pending_volatile_recall_order: [reference()],
          settled_volatile_recalls: %{optional(reference()) => reference()},
          settled_volatile_recall_order: [reference()],
          tool_worktree: MingaAgent.WorktreeScope.selection(),
          event_log_server: GenServer.server(),
          event_log_failure: event_log_failure() | nil,
          provider: ProviderLifecycle.t(),
          provider_registry: GenServer.server(),
          native_provider_opts: keyword(),
          prefix_preview_timeout: timeout(),
          prefix_count_wait: timeout(),
          credentials_configured_fn: credentials_configured_fn() | nil,
          credentials_snapshot_fn: credentials_snapshot_fn(),
          credential_readiness: Credentials.readiness(),
          connection: Connection.t(),
          turn_execution: TurnExecution.t(),
          next_question_id: pos_integer(),
          cursor_turn: Admission.cursor_turn() | nil,
          request_authored_text: {String.t(), String.t()} | nil,
          reply_facts: reply_facts() | nil,
          live_request_id: String.t() | nil,
          stopped_request_id: String.t() | nil,
          settled_usage_request_ids: MapSet.t(String.t()),
          last_turn_origin: map() | nil,
          round_retry_origin: map() | nil,
          round_recovery: map() | nil,
          pending_error_recovery:
            map() | {:overloaded, pos_integer() | nil, :retry | :open_messages} | nil,
          send_error_recovery: SendErrorRecovery.t() | nil,
          admission: admission() | nil,
          task_turn: TaskTurn.t() | nil,
          transcript: Transcript.t(),
          continuation: Continuation.t(),
          checklist: Checklist.t(),
          checklist_archive: ChecklistArchive.t(),
          file_changes: [FileChange.t()],
          # Running file edits that wait for the user to save: tool call id => {buffer, path}.
          save_waits: %{String.t() => {pid(), String.t()}},
          live_effects: %{String.t() => LiveEffects.t()},
          subscriber_lifecycle: SubscriberLifecycle.t(),
          tool_approval_policy: tool_approval_policy(),
          sandbox_fallback_announced?: boolean(),
          sandbox_backend: module() | nil,
          # The last shell command the sandbox blocked and what it was denied, so the card for its rerun says so.
          sandbox_denial: {String.t(), SandboxDenial.kind()} | nil,
          tool_authority: map(),
          command_help: {CommandHelp.t(), reference()} | nil,
          provider_help: %{
            binding: {reference(), String.t(), reference()} | nil,
            calls: %{reference() => map()},
            host_role: HelpLookup.host_role(),
            permitted?: boolean()
          },
          idle_gc_timeout_ms: non_neg_integer(),
          persistence: Persistence.t(),
          model_selection: ModelSelection.t() | nil,
          model_defaults: {Options.server(), GenServer.server()} | nil,
          unresolved_route: unresolved_route() | nil,
          model_discovery_opts: keyword() | nil,
          apple_selection_probe:
            {reference(), pid(), ConnectionTarget.t(), ModelResolver.intent()} | nil,
          queued_model_selection: ModelSelection.t() | nil,
          route_rollback_failure: term() | nil,
          switch_level: String.t() | nil,
          pending_thinking_level: String.t() | {:default, String.t() | nil} | nil,
          background_subagent: boolean(),
          hooks_enabled?: boolean(),
          session_start_hook_enabled?: boolean(),
          hook_registry: GenServer.server(),
          hook_task_supervisor: GenServer.server(),
          compaction: compaction_run() | nil,
          compaction_skip_revision: non_neg_integer() | nil,
          round_compaction_floor: {non_neg_integer(), non_neg_integer()} | nil,
          overflow_recovery: nil | :pending | :retried | :exhausted,
          session_store_dir: String.t() | nil,
          session_store_fault_injector: FaultInjector.t(),
          session_manager: pid() | nil,
          drain_mode: :settle | :now | nil,
          drain_reply_to: pid() | nil,
          created_at: DateTime.t() | nil,
          credentials_configured: boolean(),
          validate_initial_external_model?: boolean(),
          initial_resolution_problem?: boolean(),
          user_turn_started?: boolean(),
          job_owner: pid() | nil,
          job_owner_ref: reference() | nil,
          job_epoch: non_neg_integer(),
          job_ledger: JobLedger.t(),
          job_admissions: %{reference() => JobRecord.id()},
          children: Children.t(),
          external_turn_call_ms: pos_integer(),
          external_turn_idle_ms: pos_integer(),
          external_turn_end_ms: pos_integer(),
          external_turn_watch: external_turn_watch() | nil,
          provider_turn_fence: {String.t(), String.t()} | nil,
          external_tool_grace_ms: non_neg_integer(),
          external_tool_grace_timer: {reference(), reference() | nil, String.t()} | nil
        }

  @typep external_turn_watch ::
           {String.t(), reference(), {:progress, integer()} | :ending}
           | {String.t(), nil, :waiting}

  @provider_stop_timeout_ms 1_000
  @default_external_turn_call_ms 4_000
  @default_prompt_call_ms 2 * @default_external_turn_call_ms + 2_000
  @default_external_turn_idle_ms 180_000
  @default_external_turn_end_ms 5_000
  @default_external_tool_grace_ms 5_000
  @unconfirmed_dispatch "Minga could not confirm whether the provider received this prompt. It is kept in the conversation and will not be sent again automatically."
  @unconfirmed_provider_turn "Minga cannot confirm that the provider finished the previous turn. Review any unfinished tools before starting a new conversation."
  @approval_decisions [
    :approve,
    :approve_session,
    :approve_turn,
    :approve_rule_session,
    :approve_rule_project,
    :reject
  ]
  @boundary_save_failure_message "Conversation save failed. The previous durable boundary remains resumable; this change is not yet durable."
  @provider_restart_options [
    provider_restart_backoff_base_ms: :base_delay_ms,
    provider_restart_backoff_max_ms: :max_delay_ms,
    provider_restart_max_attempts: :max_attempts,
    provider_restart_window_ms: :window_ms
  ]

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :id, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary,
      shutdown: 5_000,
      type: :worker
    }
  end

  @doc """
  Starts a new agent session.

  `:subscribers` is a list of `{pid, subscribe_opts}` attached inside `init/1`, before provider start is queued, so no subscriber waits behind provider start or SessionStart hooks. With `:start_token`, each initial subscriber first receives `{:agent_event, session, {:session_start_attached, token}}`, which orders the start acknowledgement ahead of every other event from this session.

  `:options_server` and `:hook_registry` select the owners of configured and contributed hooks for this session and its Native provider.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name))
  end

  @doc "Returns this durable record's retained-artifact authority."
  @spec artifact_store(GenServer.server()) :: {:ok, GenServer.server()} | {:error, term()}
  def artifact_store(session), do: GenServer.call(session, :artifact_store)

  @doc "Reads stored image bytes for this session outside the Session GenServer mailbox."
  @spec read_image_bytes(GenServer.server(), Reference.t()) ::
          {:ok, binary()} | {:error, term()}
  def read_image_bytes(session, %Reference{} = reference) do
    with {:ok, store} <- artifact_store(session) do
      DraftAttachment.read_bytes(store, reference)
    end
  catch
    :exit, {:timeout, _call} -> {:error, :timeout}
    :exit, reason -> {:error, {:session_unavailable, reason}}
  end

  @doc """
  Sends a user prompt to the agent.

  Accepts either a plain text string or a list of ContentPart structs
  (for multi-modal messages with images).

  The call returns when the Session has admitted the prompt, which includes preparing the provider request and
  committing the turn. `timeout` bounds that wait, as in `send_prompt_for_id/4`.
  """
  @spec send_prompt(
          GenServer.server(),
          String.t() | [ReqLLM.Message.ContentPart.t()],
          non_neg_integer() | :infinity
        ) :: :ok | {:queued, :steering} | {:error, term()}
  def send_prompt(session, content, timeout \\ @default_prompt_call_ms)
      when is_binary(content) or is_list(content) do
    GenServer.call(session, {:send_prompt, content}, timeout)
  end

  @doc """
  Sends a prompt only when the Session still has the expected identity.

  Returns `{:error, :session_id_changed}` when a manager lookup became stale.
  """
  @spec send_prompt_for_id(
          GenServer.server(),
          String.t(),
          String.t() | [ReqLLM.Message.ContentPart.t()]
        ) :: :ok | {:queued, :steering} | {:error, term()}
  def send_prompt_for_id(session, expected_session_id, content) do
    send_prompt_for_id(session, expected_session_id, content, @default_prompt_call_ms)
  end

  @doc """
  Sends a prompt only when the Session still has the expected identity.

  Use the timeout to bound an asynchronous caller's wait for prompt admission.
  Returns `{:error, :session_id_changed}` when a manager lookup became stale.
  """
  @spec send_prompt_for_id(
          GenServer.server(),
          String.t(),
          String.t() | [ReqLLM.Message.ContentPart.t()],
          non_neg_integer() | :infinity
        ) :: :ok | {:queued, :steering} | {:error, term()}
  def send_prompt_for_id(session, expected_session_id, content, timeout)
      when is_binary(expected_session_id) and (is_binary(content) or is_list(content)) do
    GenServer.call(session, {:send_prompt_for_id, expected_session_id, content}, timeout)
  end

  @doc "Starts an ordinary local composer send without treating an intervening active turn as a queue acceptance."
  @spec send_idle_composer(GenServer.server(), String.t(), TurnExecution.content()) ::
          :ok | {:error, term()}
  def send_idle_composer(session, record_id, content) do
    GenServer.call(session, {:send_idle_composer, record_id, content}, @default_prompt_call_ms)
  end

  @doc "Submits the displayed set of retained draft attachments to the still-matching local record."
  @spec send_attached_prompt(
          GenServer.server(),
          String.t(),
          [DraftAttachment.identity()],
          String.t() | [ReqLLM.Message.ContentPart.t()]
        ) :: {:ok, non_neg_integer()} | {:accepted, non_neg_integer(), term()} | {:error, term()}
  def send_attached_prompt(session, record_id, [_ | _] = shown, content) do
    GenServer.call(
      session,
      {:send_attached_prompt, record_id, shown, content},
      @default_prompt_call_ms
    )
  end

  @doc """
  Starts a composer send without blocking the caller.

  `send` names the send: `{:idle, record_id}` and `{:recalled, record_id}` send only while no turn is active, `:prompt` sends or steers, `:follow_up` queues, and `{:attached, record_id, shown}` sends a draft with attachments. A recalled prompt is separate from the saved draft and cannot reference its attachments. The reply is the answer of the matching synchronous send, except that a prompt that started a turn answers `{:sent, queue_target}` instead of `:ok`, so the caller knows the turn's queue target without waiting for its event.

  The Session never waits for the provider's prefix on this path. A send whose prefix is still being counted is admitted when the count ends, and the reply arrives then; meanwhile the Session reports the turn as working, and Stop ends the admission. The request monitors the Session, so a Session that exits answers with its exit.

  `authored_text` is the original composer text before resolving any attached material. When the caller cannot prove it, omit it.
  """
  @spec request_composer_send(pid(), composer_send(), TurnExecution.content()) ::
          :gen_server.request_id()
  @spec request_composer_send(pid(), composer_send(), TurnExecution.content(), String.t() | nil) ::
          :gen_server.request_id()
  def request_composer_send(session, send, content, authored_text \\ nil)
      when is_pid(session) and node(session) == node() and
             (is_binary(content) or is_list(content)) and
             (is_binary(authored_text) or is_nil(authored_text)),
      do: :gen_server.send_request(session, {:composer_send, send, content, authored_text})

  @doc "Aborts only when the Session still has the expected identity."
  @spec abort_for_id(GenServer.server(), String.t()) ::
          :ok | {:error, :session_id_changed | :stop_unconfirmed}
  def abort_for_id(session, expected_session_id) when is_binary(expected_session_id) do
    CancellationGate.cancel_for_id(session, expected_session_id)
    GenServer.call(session, {:abort_for_id, expected_session_id})
  end

  @doc """
  Aborts only the turn running the named request in the Session with the expected identity.

  Returns `{:error, :stale_turn}` when that request is no longer running, so a late abort cannot stop a later turn.
  """
  @spec abort_for_id(GenServer.server(), String.t(), String.t()) ::
          :ok | {:error, :session_id_changed | :stale_turn | :stop_unconfirmed}
  def abort_for_id(session, expected_session_id, request_id)
      when is_binary(expected_session_id) and is_binary(request_id) do
    CancellationGate.cancel_turn(session, {expected_session_id, request_id})
    GenServer.call(session, {:abort_for_id, expected_session_id, request_id})
  end

  @doc """
  Stops the matching turn and keeps every queued input queued.

  The Session reports `:stopped` until the next turn starts; the queue is sent after that turn. An unconfirmed provider stop returns `{:error, :stop_unconfirmed}`. If effect reconciliation cannot be saved, the turn ends but the Session returns `{:error, :effect_reconciliation_failed}` and blocks further execution until reload.
  """
  @spec stop_turn(GenServer.server(), {String.t(), String.t()}) ::
          :ok | {:error, :stale_turn | :stop_unconfirmed | :effect_reconciliation_failed}
  def stop_turn(session, target) do
    CancellationGate.cancel_turn(session, target)
    GenServer.call(session, {:stop_turn, target}, :infinity)
  end

  @doc "Halts the current turn for the editor holding this task's reject reservation."
  @spec halt_for_reject(pid(), CancellationGate.task_halt()) ::
          :ok | {:error, :stop_unconfirmed | :effect_reconciliation_failed}
  def halt_for_reject(session, token) when is_pid(session) and node(session) == node() do
    CancellationGate.cancel_for_id(session, CancellationGate.task_halt_id(token))
    GenServer.call(session, {:halt_for_reject, token}, :infinity)
  end

  @doc "Starts `stop_turn/2` without blocking the caller; the reply is its answer, or the Session's exit."
  @spec request_stop_turn(pid(), {String.t(), String.t()}) :: :gen_server.request_id()
  def request_stop_turn(session, {_, _} = target)
      when is_pid(session) and node(session) == node() do
    CancellationGate.cancel_turn(session, target)
    :gen_server.send_request(session, {:stop_turn, target})
  end

  @doc "Continues the exact stopped request for a trusted local caller, preserving draft and queue."
  @spec continue_stopped(GenServer.server(), {String.t(), String.t()}) :: :ok | {:error, term()}
  def continue_stopped(session, {_, _} = target),
    do: GenServer.call(session, {:continue_stopped, target}, @default_prompt_call_ms)

  @doc "Continues a stopped request as the driver of the exact broker attachment."
  @spec continue_stopped_as(GenServer.server(), {pid(), binary()}, {String.t(), String.t()}) ::
          :ok | {:error, term()}
  def continue_stopped_as(session, {driver, receipt} = authority, {_, _} = target)
      when is_pid(driver) and is_binary(receipt),
      do:
        GenServer.call(
          session,
          {:continue_stopped_as, authority, target},
          @default_prompt_call_ms
        )

  @doc "Starts `continue_stopped/2` without blocking the calling Editor."
  @spec request_continue_stopped(pid(), {String.t(), String.t()}) :: :gen_server.request_id()
  def request_continue_stopped(session, {_, _} = target)
      when is_pid(session) and node(session) == node(),
      do: :gen_server.send_request(session, {:continue_stopped, target})

  @doc "Retries the exact failed send offer in the same session with its original prompt and attachments."
  @spec retry_send_error(GenServer.server(), pos_integer(), pos_integer()) ::
          :ok | {:error, term()}
  def retry_send_error(session, offer, message_id)
      when is_integer(offer) and offer > 0 and is_integer(message_id) and message_id > 0,
      do: GenServer.call(session, {:retry_send_error, offer, message_id}, @default_prompt_call_ms)

  @doc "Starts `retry_send_error/3` without blocking the calling Editor."
  @spec request_retry_send_error(pid(), pos_integer(), pos_integer()) :: :gen_server.request_id()
  def request_retry_send_error(session, offer, message_id)
      when is_pid(session) and node(session) == node() and is_integer(offer) and offer > 0 and
             is_integer(message_id) and message_id > 0,
      do: :gen_server.send_request(session, {:retry_send_error, offer, message_id})

  @doc "Aborts the current agent operation."
  @spec abort(GenServer.server()) :: :ok | {:error, :stop_unconfirmed}
  def abort(session) do
    CancellationGate.cancel_session(session)
    GenServer.call(session, :abort)
  end

  @doc "Aborts the current operation on a session without blocking the caller."
  @spec request_abort(pid()) :: :gen_server.request_id()
  def request_abort(session) when is_pid(session) and node(session) == node() do
    CancellationGate.cancel_session(session)
    :gen_server.send_request(session, :abort)
  end

  @doc "Starts a fresh conversation."
  @spec new_session(GenServer.server()) :: :ok | {:error, term()}
  def new_session(session) do
    GenServer.call(session, :new_session)
  end

  @doc "Clears conversation history on an idle MCP-owned session without rotating its ID."
  @spec request_clear_mcp_session(pid(), String.t()) :: :gen_server.request_id()
  def request_clear_mcp_session(session, session_id)
      when is_pid(session) and node(session) == node() and is_binary(session_id),
      do: :gen_server.send_request(session, {:clear_mcp_session, session_id})

  @doc "Retries provider startup immediately, resetting any exhausted restart backoff."
  @spec restart_provider(GenServer.server()) :: :ok | {:error, term()}
  def restart_provider(session) do
    GenServer.call(session, :restart_provider)
  end

  @doc """
  Seeds a session transcript without sending a prompt.

  It takes user and assistant messages, and finished tool calls: a finished call becomes the assistant's call and its result in the model's history, so the two stay paired. A running call cannot be seeded.

  Pair a message with its recorded `DateTime` when available. Untimed history does not acquire a new timestamp.
  """
  @spec seed_messages(GenServer.server(), [seed_message()]) :: :ok | {:error, term()}
  def seed_messages(session, messages) when is_list(messages) do
    GenServer.call(session, {:seed_messages, messages})
  end

  @doc "Starts a transcript seed without waiting; the reply is `seed_messages/2`'s result."
  @spec request_seed_messages(pid(), [seed_message()]) :: :gen_server.request_id()
  def request_seed_messages(session, messages)
      when is_pid(session) and node(session) == node() and is_list(messages) do
    :gen_server.send_request(session, {:seed_messages, messages})
  end

  @doc "Sends a prompt without waiting; the reply is `send_prompt/2`'s result."
  @spec request_send_prompt(pid(), String.t()) :: :gen_server.request_id()
  def request_send_prompt(session, content) when is_pid(session) and is_binary(content),
    do: :gen_server.send_request(session, {:send_prompt, content})

  @doc "Adopts a new local task's snapshots as its exact first saved draft."
  @spec request_start_attached_task(pid(), String.t(), String.t(), [
          DraftAttachment.text_snapshot()
        ]) ::
          :gen_server.request_id()
  def request_start_attached_task(session, record, goal, [_ | _] = snapshots)
      when node(session) == node(),
      do: :gen_server.send_request(session, {:start_attached_task, record, goal, snapshots})

  @doc "Admits only the exact adopted New Task draft, including its authored goal."
  @spec request_admit_attached_task(
          pid(),
          String.t(),
          :current | SessionStore.draft_revision(),
          :current | [DraftAttachment.identity()]
        ) ::
          :gen_server.request_id()
  def request_admit_attached_task(session, record, revision, shown)
      when node(session) == node(),
      do: :gen_server.send_request(session, {:admit_attached_task, record, revision, shown})

  @doc "Starts a local task's first turn without waiting for the provider."
  @spec request_task_prompt(
          pid(),
          String.t(),
          String.t(),
          MingaAgent.WorkingFolder.launch_selection()
        ) ::
          :gen_server.request_id()
  def request_task_prompt(session, goal, handle, launch) when node(session) == node(),
    do: :gen_server.send_request(session, {:task_prompt, goal, handle, launch})

  @doc "Starts a warm MCP-owned session turn without blocking the editor mailbox."
  @spec request_mcp_prompt(pid(), String.t(), String.t(), String.t()) ::
          :gen_server.request_id()
  def request_mcp_prompt(session, session_id, prompt, handle)
      when is_pid(session) and node(session) == node() and is_binary(session_id) and
             is_binary(prompt) and is_binary(handle),
      do: :gen_server.send_request(session, {:mcp_prompt, session_id, prompt, handle})

  @doc "Returns the current session status."
  @spec status(GenServer.server()) :: status()
  def status(session) do
    GenServer.call(session, :status)
  end

  @doc "Enters plan mode, where destructive tools are refused before execution."
  @spec enter_plan(GenServer.server()) :: :ok
  def enter_plan(session) do
    GenServer.call(session, :enter_plan)
  end

  @doc "Requests entering plan mode without waiting on the session."
  @spec request_enter_plan(GenServer.server()) :: :ok
  def request_enter_plan(session) do
    GenServer.cast(session, :enter_plan)
  end

  @doc "Leaves plan mode and returns the session to execution mode."
  @spec enter_exec(GenServer.server()) :: :ok
  def enter_exec(session) do
    GenServer.call(session, :enter_exec)
  end

  @doc "Requests leaving plan mode without waiting on the session."
  @spec request_enter_exec(GenServer.server()) :: :ok
  def request_enter_exec(session) do
    GenServer.cast(session, :enter_exec)
  end

  @doc "Returns the provider context that should be inherited by a subagent."
  @spec subagent_context(GenServer.server()) :: subagent_context()
  def subagent_context(session) do
    GenServer.call(session, :subagent_context, 15_000)
  end

  @doc "Returns the child context and the sandbox dependencies for a child in this VM."
  @spec local_child_context(GenServer.server()) :: {subagent_context(), keyword()}
  def local_child_context(session) do
    GenServer.call(session, :local_child_context, 15_000)
  end

  @doc "Records the ordered file plan before any file is applied."
  @spec plan_workspace_edit(GenServer.server(), Invocation.t(), [String.t()]) ::
          :ok | {:error, :stale_invocation | {:protected_path, String.t(), String.t()}}
  def plan_workspace_edit(session, %Invocation{} = invocation, paths) do
    GenServer.call(session, {:plan_workspace_edit, invocation, paths}, :infinity)
  end

  @doc "Issues an admission that only the effect's owner can claim, while this invocation is live."
  @spec register_live_effect(GenServer.server(), Invocation.t(), pid(), Admission.effect()) ::
          {:ok, Admission.t()} | {:error, :stale_invocation}
  def register_live_effect(session, %Invocation{} = invocation, owner, effect) do
    GenServer.call(session, {:register_live_effect, invocation, owner, effect}, :infinity)
  end

  @doc "Returns the conversation messages."
  @spec messages(GenServer.server()) :: [Message.t()]
  def messages(session) do
    GenServer.call(session, :messages)
  end

  @doc "Returns the conversation messages paired with their stable BEAM-assigned IDs."
  @spec messages_with_ids(GenServer.server()) :: [{pos_integer(), Message.t()}]
  def messages_with_ids(session) do
    GenServer.call(session, :messages_with_ids)
  end

  @doc "Returns the set of pinned message IDs."
  @spec pinned_ids(GenServer.server()) :: MapSet.t(pos_integer())
  def pinned_ids(session) do
    GenServer.call(session, :pinned_ids)
  end

  @doc "Toggles the pinned state of a message by its stable ID."
  @spec toggle_pin(GenServer.server(), pos_integer()) :: :ok
  def toggle_pin(session, message_id) when is_integer(message_id) do
    GenServer.call(session, {:toggle_pin, message_id})
  end

  @doc "Requests toggling a message pin without waiting on the session."
  @spec request_toggle_pin(GenServer.server(), pos_integer()) :: :ok
  def request_toggle_pin(session, message_id) when is_integer(message_id) do
    GenServer.cast(session, {:toggle_pin, message_id})
  end

  @doc "Returns accumulated token usage."
  @spec usage(GenServer.server()) :: Event.token_usage()
  def usage(session) do
    GenServer.call(session, :usage)
  end

  @typedoc "Deprecated: use `MingaAgent.SessionMetadata.t()` directly."
  @type metadata :: SessionMetadata.t()

  @typedoc "The exact active turn identified by its saved conversation and request."
  @type stop_target :: {record_id :: String.t(), request_id :: String.t()}

  @typedoc "Snapshot of session state needed by the editor for rendering."
  @type editor_snapshot :: %{
          optional(:conversation_title) => String.t() | nil,
          optional(:completed_turns) => non_neg_integer() | nil,
          optional(:interrupted?) => boolean(),
          optional(:working_folder) => MingaAgent.WorkingFolder.t() | nil,
          optional(:child_activity) => Children.activity(),
          optional(:jobs) => [JobRecord.t()],
          created_at: DateTime.t() | nil,
          status: status(),
          display_status: TurnExecution.display_status(),
          stop_target: stop_target() | nil,
          continue_target: {String.t(), String.t()} | nil,
          send_error_recovery: SendErrorRecovery.t() | nil,
          pending_approval: PublicApproval.t() | nil,
          pending_question: {QuestionTarget.t(), Question.t()} | nil,
          queue_target: queue_target() | nil,
          error: String.t() | nil,
          active_tool_name: String.t() | nil,
          active_tools: [TurnExecution.active_tool()],
          checklist: Checklist.t(),
          credentials_configured: boolean(),
          credential_readiness: Credentials.readiness(),
          model_selection: ModelSelection.t() | nil,
          connection: ConnectionSnapshot.t()
        }

  @typedoc "One local arrival's ordered snapshot and transcript projection."
  @type editor_arrival :: {editor_snapshot(), editor_arrival_transcript()}
  @typedoc "The first live source ordinal, if any, with the transcript read at the same instant."
  @type editor_arrival_transcript :: {non_neg_integer() | nil, editor_transcript_update()}

  @typedoc "An unconditional transcript snapshot with its live boundary and file counts."
  @type editor_transcript_snapshot ::
          {non_neg_integer() | nil,
           {:replace, :changed, Transcript.Snapshot.t(), %{String.t() => pos_integer()} | nil}}

  @typep editor_transcript_update ::
           {:unchanged, Transcript.Cursor.t()}
           | {:changes, Transcript.Changes.t()}
           | {:replace, :changed | :reset, Transcript.Snapshot.t(),
              %{String.t() => pos_integer()} | nil}

  @doc "Returns a snapshot of session state for the editor to rebuild AgentState."
  @spec editor_snapshot(GenServer.server()) :: editor_snapshot()
  def editor_snapshot(session) do
    GenServer.call(session, :editor_snapshot)
  end

  @doc "Starts an editor snapshot read without installing a caller-side timeout."
  @spec request_editor_snapshot(pid()) :: :gen_server.request_id()
  def request_editor_snapshot(session) when is_pid(session) and node(session) == node() do
    :gen_server.send_request(session, :editor_snapshot)
  end

  @doc """
  Starts a read of the transcript changes since `cursor` without blocking the caller.

  The reply carries the live request's start with the entries at that cursor. A replacement carries the changed-file counts, and an invalid cursor answers with a reset snapshot, so one read is always enough.
  """
  @spec request_editor_transcript(pid(), :snapshot | Transcript.Cursor.t()) ::
          :gen_server.request_id()
  def request_editor_transcript(session, cursor) when is_pid(session) and node(session) == node(),
    do: :gen_server.send_request(session, {:editor_transcript, cursor})

  @doc "Synchronously reads the transcript changes since `cursor`."
  @spec editor_transcript(pid(), :snapshot) :: editor_transcript_snapshot()
  @spec editor_transcript(pid(), Transcript.Cursor.t()) :: editor_arrival_transcript()
  def editor_transcript(session, cursor) when is_pid(session) do
    GenServer.call(session, {:editor_transcript, cursor})
  end

  @doc "Requests the final local arrival snapshot in the subscriber's Session event order."
  @spec request_editor_arrival(pid(), :snapshot | Transcript.Cursor.t(), pid(), reference()) ::
          :gen_server.request_id()
  def request_editor_arrival(session, cursor, subscriber, arrival)
      when is_pid(session) and node(session) == node() and is_pid(subscriber) and
             node(subscriber) == node() and is_reference(arrival) do
    :gen_server.send_request(session, {:editor_arrival, cursor, subscriber, arrival})
  end

  @doc "Renames the exact displayed local conversation after its record commits."
  @spec rename_conversation(ConnectionTarget.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def rename_conversation(%ConnectionTarget{session: session} = target, title)
      when node(session) == node() and is_binary(title) do
    GenServer.call(session, {:rename_conversation, target, title})
  end

  def rename_conversation(%ConnectionTarget{}, _title), do: {:error, :unsupported_session}

  @doc "Changes organization only, for the exact displayed local saved conversation."
  @spec set_archived(ConnectionTarget.t(), boolean()) :: :ok | {:error, term()}
  def set_archived(%ConnectionTarget{session: session} = target, archived?)
      when node(session) == node() and is_boolean(archived?) do
    GenServer.call(session, {:set_archived, target, archived?})
  end

  def set_archived(%ConnectionTarget{}, _archived?), do: {:error, :unsupported_session}

  @doc "Toggles archive status atomically inside the session for the exact displayed local saved conversation."
  @spec toggle_archived(ConnectionTarget.t()) :: {:ok, boolean()} | {:error, term()}
  def toggle_archived(%ConnectionTarget{session: session} = target)
      when node(session) == node() do
    GenServer.call(session, {:toggle_archived, target})
  end

  def toggle_archived(%ConnectionTarget{}), do: {:error, :unsupported_session}

  @doc "Deletes the saved transcript inside the session for the exact local saved conversation, stopping only after deletion succeeds."
  @spec delete_conversation(ConnectionTarget.t()) :: :ok | {:error, term()}
  def delete_conversation(%ConnectionTarget{session: session} = target)
      when node(session) == node() do
    GenServer.call(session, {:delete_conversation, target})
  end

  def delete_conversation(%ConnectionTarget{}), do: {:error, :unsupported_session}

  @type composer_draft_operation ::
          :read
          | {:save, SessionStore.draft_revision(), DraftSnapshot.t() | nil}
          | {:recall, SessionStore.draft_revision(), DraftSnapshot.t() | nil, :keep_running}
          | {:recall_one, QueuedInputSummary.identity(), SessionStore.draft_revision(),
             DraftSnapshot.t() | nil}
          | {:queue, queue_target(), TurnExecution.prompt_kind(), queue_draft(),
             TurnExecution.content()}
          | {:reconcile_queue, pos_integer(), String.t(), SessionStore.draft_revision()}
          | {:remove_attachment, SessionStore.draft_revision(), DraftSnapshot.t() | nil}
          | {:attach_text, SessionStore.draft_revision(), DraftSnapshot.t(),
             DraftAttachment.text_snapshot()}
          | {:attach_texts, SessionStore.draft_revision(), DraftSnapshot.t(),
             [DraftAttachment.text_snapshot(), ...]}
          | {:attach_images, SessionStore.draft_revision(), DraftSnapshot.t(),
             [SessionStore.image_capture(), ...]}

  @type remote_composer_operation ::
          composer_draft_operation()
          | {:inspect_attachment, DraftAttachment.identity()}
          | {:submit, SessionStore.draft_revision(), String.t(), [DraftAttachment.identity()],
             String.t() | [ReqLLM.Message.ContentPart.t()]}
          | {:send_recalled, String.t(), String.t() | nil}
          | {:queue_recalled, queue_target(), TurnExecution.prompt_kind(), String.t(),
             String.t() | nil}
          | {:reconcile_submission, SessionStore.draft_revision(), String.t()}
          | {:confirm_queue_receipt, TurnExecution.queue_receipt()}
          | :read_queue
          | :read_queue_contents
          | {:withdraw_queued_input, QueuedInputSummary.identity()}
          | {:send_queued_input_now, QueuedInputSummary.identity()}
          | {:place_queued_input, QueuedInputSummary.identity(), TurnExecution.queue_placement()}
          | {:read_queued_input_text, QueuedInputSummary.identity()}
          | {:edit_queued_input, QueuedInputSummary.identity(), String.t()}

  @type composer_result ::
          {:ok, SessionStore.draft_revision(),
           DraftSnapshot.t() | DraftSnapshot.attachment() | nil}
          | {:ok, SessionStore.draft_revision()}
          | {:ok, DraftSnapshot.attachment(), String.t()}
          | {:ok, TurnExecution.queue_receipt()}
          | {:ok, [QueuedInputSummary.t()]}
          | {:ok, queue_contents()}
          | {:ok, String.t()}
          | :ok
          | {:sent, queue_target() | nil}
          | {:queued, TurnExecution.prompt_kind()}
          | {:accepted, SessionStore.draft_revision(), term()}
          | {:admitted, SessionStore.draft_revision()}
          | {:not_admitted, SessionStore.draft_revision()}
          | {:error, term()}

  @doc "Executes a saved-composer operation after checking the exact current attachment receipt."
  @spec remote_composer(pid(), String.t(), {pid(), binary()}, remote_composer_operation()) ::
          composer_result()
  def remote_composer(session, record_id, {driver, receipt} = authority, operation)
      when is_pid(session) and node(session) == node() and is_binary(record_id) and
             is_pid(driver) and is_binary(receipt) do
    GenServer.call(
      session,
      {:remote_composer, record_id, authority, operation},
      remote_composer_timeout(operation)
    )
  end

  @spec remote_composer_timeout(remote_composer_operation()) :: pos_integer()
  defp remote_composer_timeout({:attach_images, _, _, _}), do: 30_000
  defp remote_composer_timeout({:submit, _, _, _, _}), do: 15_000
  defp remote_composer_timeout({:queue, _, _, _, _}), do: 15_000
  defp remote_composer_timeout({:send_recalled, _, _}), do: 15_000
  defp remote_composer_timeout({:queue_recalled, _, _, _, _}), do: 15_000
  defp remote_composer_timeout(_operation), do: 5_000

  @type composer_draft_correlation :: reference() | {String.t() | non_neg_integer(), reference()}

  @doc "Requests a record-bound draft read or commit and reports the outcome to the caller."
  @spec request_composer_draft(
          GenServer.server(),
          String.t(),
          composer_draft_correlation(),
          composer_draft_operation()
        ) :: :ok
  def request_composer_draft(session, record_id, correlation, operation)
      when is_binary(record_id) do
    GenServer.cast(session, {:composer_draft, self(), record_id, correlation, operation})
  end

  @doc "Confirms the local composer applied the exact saved queue reply."
  @spec confirm_queue_receipt(GenServer.server(), String.t(), TurnExecution.queue_receipt()) ::
          :ok
  def confirm_queue_receipt(session, record_id, receipt) when is_binary(record_id) do
    GenServer.cast(session, {:confirm_queue_receipt, self(), record_id, receipt})
  end

  @doc "Reads an exact unsent attachment only from the specified local record."
  @spec read_draft_attachment(GenServer.server(), String.t(), DraftAttachment.identity()) ::
          {:ok, DraftSnapshot.attachment(), String.t()} | {:error, term()}
  def read_draft_attachment(session, record_id, identity),
    do: GenServer.call(session, {:read_draft_attachment, record_id, identity})

  @doc """
  Admits explicitly requested setup against an exact live target.
  A subscriber can receive an optional secret-free input request after its canonical change event.
  """
  @spec begin_connection(
          GenServer.server(),
          ConnectionTarget.t(),
          Connection.method(),
          pid(),
          {pid(), term()} | nil
        ) ::
          {:ok, reference()} | {:error, atom()}
  def begin_connection(session, target, method, owner_pid, notify \\ nil)
      when is_pid(owner_pid) do
    GenServer.call(session, {:begin_connection, target, method, owner_pid, notify})
  end

  @doc "Binds the exact acquisition worker for operation-specific cancellation."
  @spec register_connection_worker(GenServer.server(), ConnectionTarget.t(), reference(), pid()) ::
          :ok | {:error, atom()}
  def register_connection_worker(session, target, operation_ref, worker_pid)
      when is_pid(worker_pid) do
    GenServer.call(session, {:register_connection_worker, target, operation_ref, worker_pid})
  end

  @doc "Binds an acquisition worker from the original owner without waiting on Session."
  @spec request_connection_worker(GenServer.server(), ConnectionTarget.t(), reference(), pid()) ::
          :ok
  def request_connection_worker(session, target, operation_ref, worker_pid)
      when is_pid(worker_pid) do
    GenServer.cast(
      session,
      {:request_connection_worker, target, operation_ref, worker_pid, self()}
    )
  end

  @doc "Cancels only the captured setup operation; committed storage is never rolled back."
  @spec cancel_connection(GenServer.server(), ConnectionTarget.t(), reference()) ::
          :ok | {:error, atom()}
  def cancel_connection(session, target, operation_ref) do
    GenServer.call(session, {:cancel_connection, target, operation_ref})
  end

  @doc """
  Requests exact-operation cancellation without waiting for Session.

  This acknowledges delivery only, not cancellation or rollback of a commit
  that already won Session's serialized persistence boundary.
  """
  @spec request_connection_cancel(GenServer.server(), ConnectionTarget.t(), reference()) :: :ok
  def request_connection_cancel(session, target, operation_ref)
      when is_reference(operation_ref) do
    GenServer.cast(session, {:request_connection_cancel, target, operation_ref, self()})
  end

  @doc "Serializes API-key installation for the exact local session."
  @spec commit_api_key(
          pid(),
          ConnectionTarget.t(),
          reference(),
          String.t(),
          Secret.t()
        ) ::
          {:ok, ConnectionSnapshot.t()} | {:error, atom()}
  def commit_api_key(
        session,
        %ConnectionTarget{session: session} = target,
        operation_ref,
        provider,
        secret
      )
      when is_pid(session) and node(session) == node() do
    GenServer.call(session, {:commit_api_key, target, operation_ref, provider, secret})
  end

  def commit_api_key(_session, _target, _operation_ref, _provider, _secret),
    do: {:error, :local_credentials_only}

  @doc "Installs a gateway token and its verified model catalog for the original local target."
  @spec commit_gateway_token(
          pid(),
          ConnectionTarget.t(),
          reference(),
          ModelGateway.t(),
          [String.t()],
          Secret.t()
        ) :: {:ok, ConnectionSnapshot.t()} | {:error, atom()}
  def commit_gateway_token(
        session,
        %ConnectionTarget{session: session} = target,
        operation_ref,
        %ModelGateway{} = gateway,
        ids,
        secret
      )
      when is_pid(session) and node(session) == node() do
    GenServer.call(
      session,
      {:commit_gateway_token, target, operation_ref, gateway, ids, secret},
      :infinity
    )
  end

  def commit_gateway_token(_session, _target, _operation_ref, _gateway, _ids, _secret),
    do: {:error, :local_credentials_only}

  @doc "Commits acquired OAuth credentials for the original target and authorized worker."
  @spec commit_oauth(pid(), ConnectionTarget.t(), reference(), Secret.t()) ::
          {:ok, ConnectionSnapshot.t()} | {:error, atom()}
  def commit_oauth(session, %ConnectionTarget{session: session} = target, operation_ref, secret)
      when is_pid(session) and node(session) == node() do
    GenServer.call(session, {:commit_oauth, target, operation_ref, secret})
  end

  def commit_oauth(_session, _target, _operation_ref, _secret),
    do: {:error, :local_credentials_only}

  @doc "Reports failure only for the current OAuth operation and its authorized actor."
  @spec report_oauth_failure(GenServer.server(), ConnectionTarget.t(), reference(), atom()) :: :ok
  def report_oauth_failure(session, target, ref, reason) do
    GenServer.cast(session, {:report_oauth_failure, target, ref, reason, self()})
  end

  @doc "Retries the captured connection without submitting or replaying any draft."
  @spec retry_connection(GenServer.server(), ConnectionTarget.t()) :: :ok | {:error, term()}
  def retry_connection(session, target) do
    GenServer.call(session, {:retry_connection, target})
  end

  @doc """
  Atomically queries current transcript entries, stable IDs, pins and source facts.

  Use `:snapshot` for an explicit full snapshot, then the returned runtime cursor
  for coalesced current changes. Reset outcomes contain a replacement snapshot;
  invalid cursors are rejected. Normal GenServer timeout/process exits propagate.
  """
  @spec transcript_since(GenServer.server(), :snapshot | Transcript.Cursor.t()) ::
          Transcript.query_result()
  def transcript_since(session, cursor) do
    GenServer.call(session, {:transcript_since, cursor})
  end

  @doc "Reads up to 64 KiB of the original retained tool output, without rerunning it."
  @spec read_retained_output(
          ConnectionTarget.t(),
          pos_integer(),
          Reference.t(),
          Range.t()
        ) ::
          {:ok, ArtifactStore.Fetched.t()} | {:error, term()}
  def read_retained_output(
        %ConnectionTarget{session: session} = target,
        id,
        %Reference{} = reference,
        %Range{unit: :bytes, start: start, count: count} = range
      )
      when is_integer(id) and id > 0 and is_integer(start) and
             start >= 0 and is_integer(count) and count in 0..65_536 do
    with {:ok, store} <-
           GenServer.call(session, {:retained_output_store, target, id, reference}) do
      ArtifactStore.fetch(store, reference, range)
    end
  end

  def read_retained_output(_target, _id, _reference, _range),
    do: {:error, :invalid_range}

  @doc "Reads up to 64 KiB of a job record's retained output, correlated to the exact session, job id, epoch, and reference."
  @spec read_job_output(
          GenServer.server(),
          String.t(),
          JobRecord.id(),
          JobRecord.epoch(),
          Reference.t(),
          Range.t()
        ) ::
          {:ok, ArtifactStore.Fetched.t()} | {:error, term()}
  def read_job_output(
        session,
        session_id,
        job_id,
        epoch,
        %Reference{} = reference,
        %Range{unit: :bytes, start: start, count: count} = range
      )
      when is_binary(session_id) and is_binary(job_id) and is_integer(epoch) and epoch > 0 and
             is_integer(start) and start >= 0 and is_integer(count) and count in 0..65_536 do
    with {:ok, store} <-
           GenServer.call(session, {:job_output_store, session_id, job_id, epoch, reference}) do
      ArtifactStore.fetch(store, reference, range)
    end
  end

  def read_job_output(_session, _session_id, _job_id, _epoch, _reference, _range),
    do: {:error, :invalid_range}

  @doc "Reads up to 64 KiB of a checklist item's retained result output without rerunning the tool."
  @spec read_checklist_output(
          ConnectionTarget.t(),
          String.t(),
          Reference.t(),
          Range.t()
        ) ::
          {:ok, ArtifactStore.Fetched.t()} | {:error, term()}
  def read_checklist_output(
        %ConnectionTarget{session: session} = target,
        item_id,
        %Reference{} = reference,
        %Range{unit: :bytes, start: start, count: count} = range
      )
      when is_binary(item_id) and is_integer(start) and start >= 0 and is_integer(count) and
             count in 0..65_536 do
    with {:ok, store} <-
           GenServer.call(session, {:checklist_output_store, target, item_id, reference}) do
      ArtifactStore.fetch(store, reference, range)
    end
  end

  def read_checklist_output(_target, _item_id, _reference, _range),
    do: {:error, :invalid_range}

  @doc "Reads the original and latest retained sides for a file in the targeted session."
  @spec read_cumulative_file_change(ConnectionTarget.t(), String.t()) ::
          {:ok, {binary() | :absent, binary() | :absent}} | {:error, term()}
  def read_cumulative_file_change(%ConnectionTarget{session: session} = target, path)
      when is_binary(path) do
    with {:ok, store, before_side, after_side} <-
           GenServer.call(session, {:cumulative_file_change, target, path}),
         {:ok, before_bytes} <- FileChange.read_side(store, before_side),
         {:ok, after_bytes} <- FileChange.read_side(store, after_side),
         {:ok, ^store, ^before_side, ^after_side} <-
           GenServer.call(session, {:cumulative_file_change, target, path}) do
      {:ok, {before_bytes, after_bytes}}
    else
      {:ok, _store, _before_side, _after_side} -> {:error, :file_change_changed}
      {:error, _reason} = error -> error
    end
  end

  @doc "Returns attributed mutation counts per changed file in the targeted session."
  @spec changed_file_counts(ConnectionTarget.t()) ::
          {:ok, %{String.t() => pos_integer()}} | {:error, :stale_target}
  def changed_file_counts(%ConnectionTarget{session: session} = target),
    do: GenServer.call(session, {:changed_file_counts, target})

  @doc "Reads a bounded history page for an exact conversation target or transcript cursor."
  @spec transcript_history_before(
          GenServer.server(),
          ConnectionTarget.t() | Transcript.Cursor.t(),
          pos_integer() | :tail,
          1..64
        ) :: Transcript.history_result() | {:error, :stale_target}
  def transcript_history_before(session, source, anchor, limit) do
    GenServer.call(session, {:transcript_history_before, source, anchor, limit})
  end

  @doc """
  Resolves the exact session, admitted request and tool approval shown by a control.

  Identity validation and resolution occur together inside the Session callback. A stale target leaves the current approval untouched.
  """
  @type approval_decision :: Offer.decision()
  @type approval_target :: ApprovalTarget.t()
  @type approval_error ::
          :stale_session
          | :stale_request
          | :approval_not_found
          | :no_pending_approval
          | :decision_not_offered
          | :policy_changed
          | :move_target_changed
  @typep approval_resolution :: {state(), ToolApproval.t(), approval_decision()}
  @typep approval_retirement ::
           {state(), ToolApproval.t(), approval_decision() | :approval_timeout | :interrupted}

  @spec respond_to_approval(GenServer.server(), approval_target(), approval_decision()) ::
          :ok | {:error, approval_error()}
  def respond_to_approval(session, %ApprovalTarget{} = target, decision)
      when decision in @approval_decisions do
    GenServer.call(session, {:respond_to_approval, target, decision})
  end

  @doc "Trusts a tool for the session or current turn."
  @spec set_tool_trust(GenServer.server(), String.t(), trust_scope()) :: :ok
  def set_tool_trust(session, name, scope)
      when is_binary(name) and scope in [:session, :turn] do
    GenServer.call(session, {:set_tool_trust, name, scope})
  end

  @doc "Revokes trust for one tool, or all tools with `:all`."
  @spec revoke_tool_trust(GenServer.server(), String.t() | :all) :: :ok
  def revoke_tool_trust(session, name_or_all)
      when is_binary(name_or_all) or name_or_all == :all do
    GenServer.call(session, {:revoke_tool_trust, name_or_all})
  end

  @doc "Lists trusted tools and their trust scope."
  @spec list_tool_trust(GenServer.server()) :: %{String.t() => trust_scope()}
  def list_tool_trust(session) do
    GenServer.call(session, :list_tool_trust)
  end

  @doc "Returns the session ID."
  @spec session_id(GenServer.server()) :: String.t()
  def session_id(session) do
    GenServer.call(session, :session_id)
  end

  @typedoc "Why the Session refused to admit a shell job."
  @type job_admission_error :: :no_job_owner | JobLedger.limit_error()

  @doc """
  Admits a shell job in this session's job ledger.

  Allocates the job id, records the job as running under the current JobOwner epoch, and returns the record with the JobOwner that must run it. The caller then passes the record to `JobOwner.start_foreground/3`, `JobOwner.start_background/3` or `JobOwner.start_service/3`. If the caller exits before a background job starts, or before a foreground job ends, the Session cancels the job so it cannot hold a running slot.

  A spec with a `name` is a service. Admitting a service with a name that is already running returns `{:error, {:service_already_running, name}}`.
  """
  @spec admit_job(GenServer.server(), JobRecord.spec()) ::
          {:ok, JobRecord.t(), pid()} | {:error, job_admission_error()}
  def admit_job(
        session,
        %{command: command, cwd: cwd, background?: background?, timeout_secs: timeout_secs} =
          spec
      )
      when is_binary(command) and is_binary(cwd) and is_boolean(background?) and
             ((is_integer(timeout_secs) and timeout_secs > 0) or timeout_secs == :infinity) do
    GenServer.call(session, {:admit_job, spec}, 30_000)
  end

  @doc """
  Returns the bounded live view of a running job's output, read from its JobOwner. Reading it consumes nothing: a pending notice stays pending.
  """
  @spec job_live_output(GenServer.server(), JobRecord.id()) ::
          {:ok, String.t(), MingaAgent.Tools.OutputSink.summary()} | {:error, :job_not_found}
  def job_live_output(session, job_id) when is_binary(job_id),
    do: GenServer.call(session, {:job_live_output, job_id})

  @doc "Writes input to a running job that reads standard input; with `close?`, closes its input afterwards."
  @spec send_job_input(GenServer.server(), JobRecord.id(), binary(), boolean()) ::
          :ok | {:error, JobOwner.input_error() | :already_terminal}
  def send_job_input(session, job_id, data, close?)
      when is_binary(job_id) and is_binary(data) and is_boolean(close?),
      do: GenServer.call(session, {:send_job_input, job_id, data, close?})

  @doc "Returns one job record from this session's ledger."
  @spec job(GenServer.server(), JobRecord.id()) :: {:ok, JobRecord.t()} | {:error, :job_not_found}
  def job(session, job_id) when is_binary(job_id) do
    GenServer.call(session, {:job, job_id})
  end

  @doc "Returns every retained job record, oldest admission first."
  @spec jobs(GenServer.server()) :: [JobRecord.t()]
  def jobs(session), do: GenServer.call(session, :jobs)

  @doc "Cancels a running job through this session's JobOwner."
  @spec cancel_job(GenServer.server(), JobRecord.id()) ::
          :ok | {:error, :job_not_found | :already_terminal}
  def cancel_job(session, job_id) when is_binary(job_id) do
    GenServer.call(session, {:cancel_job, job_id})
  end

  @doc "Cancels a running job correlated to its exact session id, job id, and JobOwner epoch."
  @spec cancel_job(GenServer.server(), String.t(), JobRecord.id(), JobRecord.epoch()) ::
          :ok | {:error, :stale_session | :stale_job | :job_not_found | :already_terminal}
  def cancel_job(session, session_id, job_id, epoch)
      when is_binary(session_id) and is_binary(job_id) and is_integer(epoch) and epoch > 0 do
    GenServer.call(session, {:cancel_job, session_id, job_id, epoch})
  end

  @doc """
  Starts one background child agent per task and returns their records at once.

  Each task is `%{agent: type, task: text}`, optionally with `call`, the `task` tool call that started it; `context` is shared background given to every child. Children run in this session's working directory with its approvals, at most `MingaAgent.Session.ChildLedger.max_running/0` at a time; the rest wait for a slot. A child session cannot start children of its own. Each child's final answer reaches this session's agent as a host notice when it ends.
  """
  @spec spawn_children(GenServer.server(), String.t(), [
          %{
            required(:agent) => MingaAgent.Subagent.AgentType.t(),
            required(:task) => String.t(),
            optional(:call) => MingaAgent.Tool.Invocation.key() | nil,
            optional(:host) => :auto | :local | {:remote, String.t()},
            optional(:platform) => :any | :linux | :macos,
            optional(:worktree) => boolean() | nil
          },
          ...
        ]) ::
          {:ok, [ChildRecord.t()]}
          | {:error, :child_cannot_spawn | MingaAgent.Session.ChildLedger.limit_error()}
  def spawn_children(session, context, [_ | _] = tasks) when is_binary(context) do
    GenServer.call(session, {:spawn_children, context, tasks})
  end

  @typedoc "A child-agent operation requested by an admitted tool worker."
  @type child_tool_operation ::
          {:spawn, String.t(), [map(), ...]}
          | {:wait, [ChildRecord.id()], non_neg_integer()}
          | {:inspect, ChildRecord.id() | nil}
          | {:message, ChildRecord.id(), String.t()}
          | {:stop, ChildRecord.id()}

  @doc "Runs a child tool only while its exact invocation still belongs to the calling worker."
  @spec child_tool(GenServer.server(), Invocation.t(), child_tool_operation()) ::
          :ok | [ChildRecord.t()] | {:ok, term()} | {:error, term()}
  def child_tool(session, %Invocation{} = invocation, operation),
    do:
      GenServer.call(session, {:child_tool, invocation, operation}, child_tool_timeout(operation))

  # Only a wait blocks, until its children end or its own deadline passes, as `await_children/3` does.
  @spec child_tool_timeout(child_tool_operation()) :: timeout()
  defp child_tool_timeout({:wait, _ids, _timeout_ms}), do: :infinity
  defp child_tool_timeout(_operation), do: 5_000

  @doc "Returns every retained child agent of this session, oldest first."
  @spec children(GenServer.server()) :: [ChildRecord.t()]
  def children(session), do: GenServer.call(session, :children)

  @doc "Returns one child agent's record without consuming its result."
  @spec child(GenServer.server(), ChildRecord.id()) ::
          {:ok, ChildRecord.t()} | {:error, :child_not_found}
  def child(session, id) when is_binary(id), do: GenServer.call(session, {:child, id})

  @doc """
  Waits until the named children, or every unfinished child when `ids` is empty, have ended, or until `timeout_ms` passes.

  Returns their records, or `{:error, :conversation_replaced}` if their conversation is replaced while waiting.
  """
  @spec await_children(GenServer.server(), [ChildRecord.id()], non_neg_integer()) ::
          {:ok, Children.wait_result()} | {:error, Children.wait_error()}
  def await_children(session, ids, timeout_ms)
      when is_list(ids) and is_integer(timeout_ms) and timeout_ms >= 0 do
    GenServer.call(session, {:await_children, ids, timeout_ms}, :infinity)
  end

  @doc "Sends a child agent a message: within its current request while it works, or as a new request once it ended."
  @spec message_child(GenServer.server(), ChildRecord.id(), String.t()) ::
          :ok
          | {:error, :child_not_found | :child_starting | :child_busy | :child_session_gone}
  def message_child(session, id, text) when is_binary(id) and is_binary(text) do
    GenServer.call(session, {:message_child, id, text})
  end

  @doc "Stops a child agent's current request. Its session stays, so it can be sent a follow-up."
  @spec stop_child(GenServer.server(), ChildRecord.id()) ::
          :ok | {:error, :child_not_found | :already_ended}
  def stop_child(session, id) when is_binary(id), do: GenServer.call(session, {:stop_child, id})

  @doc "Starts `stop_child/2` without blocking the caller; the reply is its answer, or the Session's exit."
  @spec request_stop_child(pid(), ChildRecord.id()) :: :gen_server.request_id()
  def request_stop_child(session, id)
      when is_pid(session) and node(session) == node() and is_binary(id),
      do: :gen_server.send_request(session, {:stop_child, id})

  @doc """
  Loads a previously saved session, replacing the current conversation history.

  The current session is saved before replacement. The restored conversation history, branches, model, and metadata become the active session state. A saved model route that cannot resolve now still opens its history: the session has no model selection and its connection snapshot reports the resolution problem until the user chooses a route.

  Pass the currently displayed session ID to reject a delayed activation after this process has changed conversations.
  """
  @spec load_session(GenServer.server(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  def load_session(session, session_id, origin_id \\ nil) when is_binary(session_id) do
    GenServer.call(session, {:load_session, session_id, origin_id})
  end

  @doc """
  Explicitly imports an unversioned display-only session into a new portable record.

  The source file is never changed. The imported transcript is visibly marked
  as reconstructed and is not represented as lossless provider continuation.
  Pass the currently displayed session ID to reject a delayed activation after this process has changed conversations.
  """
  @spec import_legacy_session(GenServer.server(), String.t(), String.t() | nil) ::
          :ok | {:error, term()}
  def import_legacy_session(session, session_id, origin_id \\ nil) when is_binary(session_id) do
    GenServer.call(session, {:import_legacy_session, session_id, origin_id})
  end

  @doc "Copies a legacy record without changing the identity of the current Session."
  @spec request_copy_legacy_session(pid(), String.t(), String.t()) :: :gen_server.request_id()
  def request_copy_legacy_session(session, source_id, origin_id)
      when is_pid(session) and node(session) == node() and is_binary(source_id) and
             is_binary(origin_id) do
    :gen_server.send_request(session, {:copy_legacy_session, source_id, origin_id})
  end

  @doc "Returns lightweight metadata about this session (for the picker)."
  @spec metadata(GenServer.server()) :: SessionMetadata.t()
  def metadata(session) do
    GenServer.call(session, :metadata)
  end

  @doc "Returns true when this session currently has an active turn."
  @spec active?(GenServer.server()) :: boolean()
  def active?(session) do
    GenServer.call(session, :active?)
  end

  @doc "The local folder this conversation can currently work in; read-only restored history has none."
  @spec source_project_root(GenServer.server()) :: String.t() | nil
  def source_project_root(session), do: GenServer.call(session, :source_project_root)

  @doc "Subscribes the calling process to session events."
  @spec subscribe(GenServer.server()) :: :ok | {:error, :invalid_role | :already_reserved}
  def subscribe(session) do
    subscribe(session, self())
  end

  @doc "Subscribes the given process to session events."
  @spec subscribe(GenServer.server(), pid(), keyword()) ::
          :ok | {:error, :invalid_role | :already_reserved}
  def subscribe(session, pid, opts \\ []) when is_pid(pid) do
    GenServer.call(session, {:subscribe, pid, opts})
  end

  @doc "Subscribes the given process, allowing callers to bound startup waits explicitly."
  @spec subscribe(GenServer.server(), pid(), keyword(), timeout()) ::
          :ok | {:error, :invalid_role | :already_reserved}
  def subscribe(session, pid, opts, timeout) when is_pid(pid) do
    GenServer.call(session, {:subscribe, pid, opts}, timeout)
  end

  @doc "Starts an asynchronous subscription request for the exact event reader."
  @spec request_subscribe(pid(), pid(), keyword()) :: :gen_server.request_id()
  def request_subscribe(session, subscriber, opts) when is_pid(session) and is_pid(subscriber) do
    :gen_server.send_request(session, {:subscribe, subscriber, opts})
  end

  @doc "Returns the current remote attachment role for a subscriber."
  @spec subscriber_role(GenServer.server(), pid()) :: attachment_role() | nil
  def subscriber_role(session, pid) when is_pid(pid) do
    GenServer.call(session, {:subscriber_role, pid})
  end

  @doc "Claims the driver role for a subscribed client when the role is vacant."
  @spec claim_driver(GenServer.server(), pid()) :: :ok | {:error, :driver_taken | :not_subscribed}
  def claim_driver(session, pid) when is_pid(pid) do
    GenServer.call(session, {:claim_driver, pid})
  end

  @doc "Sends a user prompt as an attached remote client."
  @spec send_prompt_as(GenServer.server(), pid(), String.t() | [ReqLLM.Message.ContentPart.t()]) ::
          :ok | {:queued, :steering} | {:error, term()}
  def send_prompt_as(session, client_pid, content)
      when is_pid(client_pid) and (is_binary(content) or is_list(content)) do
    GenServer.call(session, {:send_prompt_as, client_pid, content}, @default_prompt_call_ms)
  end

  @doc "Resolves the exact displayed approval as an attached remote driver."
  @spec respond_to_approval_as(GenServer.server(), pid(), approval_target(), approval_decision()) ::
          :ok | {:error, approval_error() | :not_driver}
  def respond_to_approval_as(session, client_pid, %ApprovalTarget{} = target, decision)
      when is_pid(client_pid) and decision in @approval_decisions do
    GenServer.call(session, {:respond_to_approval_as, client_pid, target, decision})
  end

  @doc "Reads the current question and its exact control target without exposing the tool worker."
  @spec pending_question(GenServer.server()) :: {QuestionTarget.t(), Question.t()} | nil
  def pending_question(session), do: GenServer.call(session, :pending_question)

  @typedoc "Authoritative eligibility snapshot captured before preparing or committing a project move."
  @type move_fence :: {MingaAgent.WorkingFolder.t(), term()}

  @typedoc "Commit outcome returned when `:commit_receipt?` is passed to `change_working_folder/4`."
  @type move_commit_receipt :: {:committed, pos_integer()} | {:unchanged, non_neg_integer()}

  @typedoc "Options for `change_working_folder/4`."
  @type change_working_folder_opt ::
          {:timeout, timeout()}
          | {:call_timeout, timeout()}
          | {:deadline_ms, integer()}
          | {:before_commit, (-> :ok | {:error, term()})}
          | {:commit_receipt?, boolean()}
          | {:commit_token, term()}
          | {:expected_session_id, String.t()}
          | {:expected_source, MingaAgent.WorkingFolder.t() | nil}
          | {:move_binding, MoveBinding.t()}
          | {:created_identity, Minga.Core.FileIdentity.t() | nil}

  @doc "Returns the conversation's current working folder, or nil when none is tracked."
  @spec working_folder(GenServer.server(), timeout()) :: MingaAgent.WorkingFolder.t() | nil
  def working_folder(session, timeout \\ 5_000),
    do: GenServer.call(session, :working_folder, timeout)

  @doc "Returns the monotonic count of committed working-folder changes on this session."
  @spec move_commit_seq(GenServer.server(), timeout()) :: non_neg_integer()
  def move_commit_seq(session, timeout \\ 5_000),
    do: GenServer.call(session, :move_commit_seq, timeout)

  @doc "Returns `{working_folder, move_commit_seq}` from a single Session call."
  @spec working_folder_snapshot(GenServer.server(), timeout()) ::
          {MingaAgent.WorkingFolder.t() | nil, non_neg_integer()}
  def working_folder_snapshot(session, timeout \\ 5_000),
    do: GenServer.call(session, :working_folder_snapshot, timeout)

  @doc "Returns `{working_folder, move_commit_seq, commit_receipt}` for `commit_token` from a single Session call."
  @spec working_folder_snapshot(GenServer.server(), timeout(), term()) ::
          {MingaAgent.WorkingFolder.t() | nil, non_neg_integer(),
           move_commit_receipt() | :not_committed}
  def working_folder_snapshot(session, timeout, commit_token),
    do: GenServer.call(session, {:working_folder_snapshot, commit_token}, timeout)

  @doc "Returns the current working folder and move revision token when idle and writable."
  @spec move_eligibility_fence(GenServer.server()) ::
          {:ok, move_fence()} | {:error, :session_busy | :read_only | :no_session}
  def move_eligibility_fence(session) do
    GenServer.call(session, :move_eligibility_fence)
  end

  @working_folder_call_timeout_ms 45_000

  @doc """
  Moves an idle, writable conversation to a new working folder in place.

  Rejects active turns (`:session_busy`), read-only restored conversations (`:read_only`), and unavailable targets (`:invalid_folder`). Stops the old provider process, replaces its folder options via `ProviderLifecycle.replace/4`, restarts the provider so sandbox, skills, and MCP servers rebind to the target directory, appends one system notice, persists metadata, and broadcasts `{:working_folder_changed, session_id, folder}`. In-memory conversation history and subscriber connections stay intact.
  """
  @spec change_working_folder(GenServer.server(), MingaAgent.WorkingFolder.t()) ::
          :ok | {:error, :session_busy | :read_only | :invalid_folder | term()}
  def change_working_folder(session, folder) do
    GenServer.call(
      session,
      {:change_working_folder, folder, nil},
      @working_folder_call_timeout_ms
    )
  end

  @spec change_working_folder(GenServer.server(), MingaAgent.WorkingFolder.t(), keyword()) ::
          :ok | {:error, :session_busy | :read_only | :invalid_folder | term()}
  def change_working_folder(session, folder, opts) when is_list(opts) do
    change_working_folder(session, folder, nil, opts)
  end

  @doc """
  Moves an idle, writable conversation to a new working folder only when `expected_fence` still matches.

  Options:
  - `:timeout`: call timeout in milliseconds (default `45_000`, must be a positive integer)
  - `:deadline_ms`: monotonic deadline in milliseconds after which the session refuses the call
  - `:before_commit`: zero-arity validation callback executed inside the session before mutating, persisting, or broadcasting `folder` (must not call back into `Session`)
  """
  @spec change_working_folder(
          GenServer.server(),
          MingaAgent.WorkingFolder.t(),
          move_fence() | nil,
          [change_working_folder_opt()]
        ) ::
          :ok
          | {:ok, move_commit_receipt()}
          | {:error,
             :session_busy | :read_only | :invalid_folder | :stale_move | :move_timed_out | term()}
  def change_working_folder(session, folder, expected_fence, opts \\ []) do
    timeout =
      validate_working_folder_timeout!(
        Keyword.get(
          opts,
          :timeout,
          Keyword.get(opts, :call_timeout, @working_folder_call_timeout_ms)
        )
      )

    deadline_ms = Keyword.get(opts, :deadline_ms, System.monotonic_time(:millisecond) + timeout)
    before_commit = Keyword.get(opts, :before_commit)
    commit_token = Keyword.get(opts, :commit_token)

    binding_opts =
      Keyword.take(opts, [
        :expected_session_id,
        :expected_source,
        :move_binding,
        :created_identity
      ])

    receipt_arg =
      cond do
        not is_nil(commit_token) -> {:receipt, commit_token}
        Keyword.get(opts, :commit_receipt?, false) -> :receipt
        true -> nil
      end

    request =
      cond do
        binding_opts != [] ->
          {:change_working_folder_bound, folder, expected_fence, deadline_ms, before_commit,
           receipt_arg, binding_opts}

        is_nil(receipt_arg) ->
          {:change_working_folder, folder, expected_fence, deadline_ms, before_commit}

        true ->
          {:change_working_folder, folder, expected_fence, deadline_ms, before_commit,
           receipt_arg}
      end

    GenServer.call(session, request, timeout)
  end

  @doc "Returns the consent store path override configured for this session, if any."
  @spec consent_store(GenServer.server()) :: String.t() | nil
  def consent_store(session) do
    GenServer.call(session, :consent_store)
  catch
    :exit, _reason -> nil
  end

  @doc """
  Refreshes and persists the continuation prefix after scratch files land in `expected_folder`.
  """
  @spec refresh_working_folder_prefix(
          GenServer.server(),
          MingaAgent.WorkingFolder.t(),
          keyword()
        ) :: :ok | {:error, term()}
  def refresh_working_folder_prefix(session, expected_folder, opts \\ []) do
    timeout =
      validate_working_folder_timeout!(
        Keyword.get(opts, :timeout, @working_folder_call_timeout_ms)
      )

    GenServer.call(session, {:refresh_working_folder_prefix, expected_folder}, timeout)
  end

  @spec validate_working_folder_timeout!(term()) :: pos_integer()
  defp validate_working_folder_timeout!(timeout) when is_integer(timeout) and timeout > 0,
    do: timeout

  defp validate_working_folder_timeout!(timeout) do
    raise ArgumentError, "expected positive integer timeout, got: #{inspect(timeout)}"
  end

  @doc "Answers or cancels the displayed question as the attached driver."
  @spec respond_to_question_as(
          GenServer.server(),
          pid() | {pid(), binary()},
          QuestionTarget.t(),
          Question.response()
        ) ::
          :ok | {:error, :not_driver | :question_not_found | :invalid_answer}
  def respond_to_question_as(session, authority, %QuestionTarget{} = target, response) do
    GenServer.call(session, {:respond_to_question_as, authority, target, response})
  end

  @doc "Unsubscribes the calling process from session events."
  @spec unsubscribe(GenServer.server()) :: :ok
  def unsubscribe(session) do
    unsubscribe(session, self())
  end

  @doc "Unsubscribes the given process from session events."
  @spec unsubscribe(GenServer.server(), pid()) :: :ok
  def unsubscribe(session, pid) when is_pid(pid) do
    GenServer.call(session, {:unsubscribe, pid})
  end

  # A saved route resolved for restore, or the resolution problem that keeps it unavailable.
  @typep saved_route ::
           {:resolved, ModelSelection.t() | nil}
           | {:unresolved, ModelResolver.resolution_error()}
           | {:external, ProviderRegistry.Entry.t()}
           | {:external_unavailable, String.t(), term()}

  # The stored selection and intent of a restored route that did not resolve. Saving writes them
  # back verbatim so an unavailable route keeps its exact route and policy until a model is chosen.
  @typep unresolved_route :: {Stored.t() | nil, map() | nil, provider_id :: String.t() | nil}

  @typedoc "Internal rollback handle for a broker attach that may have created a monitor."
  @type broker_attachment :: :existing | {:created, pid(), reference()}

  @doc "Subscribes through the broker and reports whether this operation created the attachment."
  @spec broker_attach(GenServer.server(), pid(), attachment_role(), boolean()) ::
          {:ok, broker_attachment()} | {:error, :invalid_role | :already_reserved}
  def broker_attach(session, pid, role, questions?) when is_pid(pid) and is_boolean(questions?) do
    GenServer.call(session, {:broker_attach, pid, role, questions?})
  end

  @doc "Prepares a one-use, monitored editor attachment without assigning a role."
  @spec broker_reserve_editor(GenServer.server(), pid()) ::
          {:ok, reference()} | {:error, :already_attached}
  def broker_reserve_editor(session, endpoint) when is_pid(endpoint),
    do: GenServer.call(session, {:broker_reserve_editor, endpoint})

  @doc "Installs a reserved editor attachment, claiming driver when vacant or viewer when occupied."
  @spec broker_commit_editor(GenServer.server(), pid(), reference()) ::
          {:ok, broker_attachment()} | {:error, :stale_attachment}
  def broker_commit_editor(session, endpoint, reservation)
      when is_pid(endpoint) and is_reference(reservation),
      do: GenServer.call(session, {:broker_commit_editor, endpoint, reservation})

  @doc "Fences an exact editor reservation without granting authority over attached drivers."
  @spec broker_retire_editor(GenServer.server(), pid(), reference()) ::
          :ok | {:error, :not_driver | :stale_attachment}
  def broker_retire_editor(session, endpoint, reservation)
      when is_pid(endpoint) and is_reference(reservation),
      do: GenServer.call(session, {:broker_retire_editor, endpoint, reservation})

  @doc "Rolls back only the monitor installed by a failed broker attach."
  @spec rollback_broker_attach(GenServer.server(), broker_attachment()) :: :ok
  def rollback_broker_attach(_session, :existing), do: :ok

  def rollback_broker_attach(session, {:created, pid, ref}) do
    GenServer.call(session, {:rollback_broker_attach, pid, ref})
  end

  @doc "Atomically authorizes and detaches the current broker attachment."
  @spec broker_detach(GenServer.server(), pid() | {pid(), binary()}) ::
          :ok | {:error, :not_driver}
  def broker_detach(session, authority), do: GenServer.call(session, {:broker_detach, authority})

  @doc "Reports how full the conversation's context is (see `t:context_usage/0`)."
  @spec context_usage(GenServer.server(), keyword()) :: context_usage()
  def context_usage(session, opts \\ []) when is_list(opts),
    do: GenServer.call(session, {:context_usage, opts})

  @doc "Requests a context usage report asynchronously, sending `:context_usage_report` to `reply_to`."
  @spec request_context_usage(GenServer.server(), pid() | nil, keyword()) :: :ok
  def request_context_usage(session, reply_to \\ self(), opts \\ []) when is_list(opts) do
    GenServer.cast(session, {:context_usage, reply_to, opts})
  end

  @doc "Returns aggregated session identity, turn/tool/error counts, usage, context budget, and routing summary."
  @spec usage_summary(GenServer.server(), keyword()) :: usage_summary()
  def usage_summary(session, opts \\ []) when is_list(opts),
    do: GenServer.call(session, {:usage_summary, opts})

  @doc "Requests an aggregated session usage summary asynchronously, sending `{:usage_summary, summary}` to `reply_to`."
  @spec request_usage_summary(GenServer.server(), pid() | nil, keyword()) :: :ok
  def request_usage_summary(session, reply_to \\ self(), opts \\ []) when is_list(opts) do
    GenServer.cast(session, {:usage_summary, reply_to, opts})
  end

  @doc """
  Compacts the conversation now and answers when the compacted history is saved.

  Older history is replaced by a structured summary and recent messages are kept as they were (`MingaAgent.Compaction`). `focus` is optional text that steers the summary, as in `/compact <instructions>`. The transcript shows a running line, then the summary in its place. Compaction refuses while a turn is running, and an abort cancels it with the conversation unchanged.

  With `await: false` the call answers `:ok` as soon as the compaction has started, and the transcript shows how it ends; `/compact` uses this so the editor never waits on the model.

  This is the same operation the automatic trigger runs before a new prompt when the context estimate is over the window minus the reserve.
  """
  @spec compact(GenServer.server(), keyword()) ::
          :ok
          | {:ok, String.t()}
          | {:error, String.t() | {:conversation_read_only, String.t()}}
  def compact(session, opts \\ []) when is_list(opts) do
    if Keyword.get(opts, :await, true),
      do: GenServer.call(session, {:compact, Keyword.get(opts, :focus)}, :infinity),
      else: GenServer.call(session, {:compact, Keyword.get(opts, :focus), :start}, 30_000)
  end

  @doc "Requests manual compaction asynchronously without waiting on the session."
  @spec request_compact(GenServer.server(), keyword()) :: :ok
  def request_compact(session, opts \\ []) when is_list(opts) do
    GenServer.cast(
      session,
      {:compact, Keyword.get(opts, :focus), Keyword.get(opts, :reply_to)}
    )
  end

  @doc "Continues from an interrupted stream response."
  @spec continue(GenServer.server()) :: :ok | {:error, term()}
  def continue(session) do
    GenServer.call(session, :continue, @default_prompt_call_ms)
  end

  @doc "Activates a skill by name."
  @spec activate_skill(GenServer.server(), String.t()) :: {:ok, term()} | {:error, term()}
  def activate_skill(session, name) do
    GenServer.call(session, {:activate_skill, name})
  end

  @doc "Deactivates a skill by name."
  @spec deactivate_skill(GenServer.server(), String.t()) :: :ok | {:error, term()}
  def deactivate_skill(session, name) do
    GenServer.call(session, {:deactivate_skill, name})
  end

  @doc "Lists all discovered skills and which are active."
  @spec list_skills(GenServer.server()) :: {:ok, [map()], [String.t()]} | {:error, term()}
  def list_skills(session) do
    GenServer.call(session, :list_skills)
  end

  @doc "Returns the immutable executable model selection owned by this session."
  @spec model_selection(GenServer.server()) :: ModelSelection.t() | nil
  def model_selection(session) do
    GenServer.call(session, :model_selection)
  end

  @doc "Starts a model selection read without waiting; the reply is `model_selection/1`'s result."
  @spec request_model_selection(pid()) :: :gen_server.request_id()
  def request_model_selection(session) when is_pid(session) and node(session) == node() do
    :gen_server.send_request(session, :model_selection)
  end

  @doc "Fetches available models from the provider."
  @spec get_available_models(GenServer.server()) :: {:ok, term()} | {:error, term()}
  def get_available_models(session) do
    GenServer.call(session, :get_available_models, 10_000)
  end

  @doc "Reads the local native session's prepared model snapshot without calling the Session."
  @spec cached_available_models(pid()) :: ModelDiscovery.snapshot() | :unavailable
  def cached_available_models(session), do: ModelDiscovery.cached(session)

  @doc "Requests a stale inventory refresh without waiting. Remote sessions use their own node."
  @spec request_model_discovery(pid()) :: :ok
  def request_model_discovery(session) when is_pid(session) and node(session) == node(),
    do: ModelDiscovery.request(session)

  def request_model_discovery(session) when is_pid(session),
    do: cast_if_connected({ModelDiscovery, node(session)}, {:request, session, false})

  def request_model_discovery(_session), do: :ok

  @doc "Reads the authoritative resident rows in a calling worker, including for remote sessions."
  @spec remote_cached_available_models(pid()) ::
          {:ok, [ModelCandidate.t()], String.t() | nil, pos_integer()} | :unavailable
  def remote_cached_available_models(session) when is_pid(session) do
    :erpc.call(node(session), ModelDiscovery, :remote_cached, [session], 5_000)
  catch
    :error, {:erpc, _reason} -> :unavailable
  end

  @doc "Waits for discovery in a calling worker, on the session's authoritative node."
  @spec discover_available_models(GenServer.server()) ::
          ModelDiscovery.snapshot() | {:error, term()}
  def discover_available_models(session) do
    case GenServer.call(session, :model_discovery_context) do
      {:native, pid, selection, opts} ->
        case :erpc.call(node(pid), ModelDiscovery, :await, [pid, selection, opts], 15_000) do
          :unavailable ->
            {:error, :discovery_unavailable}

          {:ok, candidates, notice, _validity} when node(pid) != node() ->
            {:ok, candidates, notice, nil}

          snapshot ->
            snapshot
        end

      :local ->
        with {:ok, candidates} <- get_available_models(session), do: {:ok, candidates, nil, nil}
    end
  end

  @spec inference_route_registry(keyword()) :: GenServer.server()
  defp inference_route_registry(resolver_opts),
    do: Keyword.get(resolver_opts, :inference_routes, MingaAgent.InferenceRouteRegistry)

  @doc """
  Lists registered model routes that declare a setup action. Runs in the calling worker.

  Returns `{:error, :unsupported}` when the session's backend cannot run contributed routes.
  """
  @spec inference_route_setups(GenServer.server()) ::
          {:ok, [MingaAgent.InferenceRouteRegistry.Entry.t()]} | {:error, :unsupported}
  def inference_route_setups(session) do
    with {:ok, registry, _credential_opts} <- GenServer.call(session, :inference_route_context) do
      {:ok,
       registry |> MingaAgent.InferenceRouteRegistry.list() |> Enum.filter(& &1.spec.setup_action)}
    end
  catch
    :exit, _reason -> {:ok, []}
  end

  @doc "Lists display-only route status tuples from the session's authoritative host."
  @spec inference_route_display_setups(GenServer.server()) ::
          {:ok,
           [
             {String.t(), String.t(), String.t(), MingaAgent.InferenceRoute.Status.t(),
              String.t()}
           ]}
          | {:error, :unsupported}
  def inference_route_display_setups(session) when is_pid(session) do
    if node(session) == node() do
      inference_route_display_setups_local(session)
    else
      :erpc.call(
        node(session),
        __MODULE__,
        :inference_route_display_setups_local,
        [session],
        5_000
      )
    end
  catch
    :error, {:erpc, _reason} -> {:error, :unsupported}
    :exit, _reason -> {:ok, []}
  end

  @doc "Runs on the session's node to collect display-only route status tuples without crossing config or registration refs."
  @spec inference_route_display_setups_local(GenServer.server()) ::
          {:ok,
           [
             {String.t(), String.t(), String.t(), MingaAgent.InferenceRoute.Status.t(),
              String.t()}
           ]}
          | {:error, :unsupported}
  def inference_route_display_setups_local(session) do
    with {:ok, registry, _credential_opts} <- GenServer.call(session, :inference_route_context) do
      {:ok,
       registry
       |> MingaAgent.InferenceRouteRegistry.list()
       |> Enum.map(fn %{spec: spec, status: status} ->
         action_label =
           case spec.setup_action do
             %{label: label} when is_binary(label) -> label
             _none -> ""
           end

         {spec.id, spec.display_name, MingaAgent.InferenceRoute.Spec.short_name(spec), status,
          action_label}
       end)}
    end
  catch
    :exit, _reason -> {:ok, []}
  end

  @doc """
  Runs one route's availability check in the calling worker, never in the Session or Editor process, and returns its refreshed registration.
  """
  @spec check_inference_route(GenServer.server(), String.t()) ::
          {:ok, MingaAgent.InferenceRouteRegistry.Entry.t()} | {:error, :unsupported | :not_found}
  def check_inference_route(session, route_id) when is_binary(route_id) do
    case GenServer.call(session, :model_discovery_context) do
      {:native, pid, selection, opts} ->
        :erpc.call(
          node(pid),
          ModelDiscovery,
          :check_route,
          [pid, selection, opts, route_id],
          15_000
        )

      :local ->
        {:error, :unsupported}
    end
  catch
    :exit, _reason -> {:error, :not_found}
  end

  @doc "Checks discovery publication without calling the Session process."
  @spec model_discovery_current?(pid(), ModelDiscovery.token()) :: boolean()
  def model_discovery_current?(session, validity) do
    ModelDiscovery.current?(session, validity)
  end

  @doc "Fetches available commands from the provider."
  @spec get_commands(GenServer.server()) :: {:ok, [map()]} | {:error, term()}
  def get_commands(session) do
    GenServer.call(session, :get_commands, 10_000)
  end

  @doc """
  Sets the thinking level. While a turn runs the level waits for the next model request, as a
  model switch does, and the reply is `:queued`.
  """
  @spec set_thinking_level(GenServer.server(), String.t()) :: :ok | :queued | {:error, term()}
  def set_thinking_level(session, level) when is_binary(level) do
    GenServer.call(session, {:set_thinking_level, level})
  end

  @doc "Requests setting the thinking level asynchronously, sending `:thinking_level_result` to `reply_to`."
  @spec request_set_thinking_level(GenServer.server(), String.t(), pid() | nil) :: :ok
  def request_set_thinking_level(session, level, reply_to \\ self()) when is_binary(level) do
    GenServer.cast(session, {:set_thinking_level, level, reply_to})
  end

  @doc "Cycles to the next thinking level; `{:queued, _}` while a turn runs, as `set_thinking_level/2`."
  @spec cycle_thinking_level(GenServer.server()) ::
          {:ok, term()} | {:queued, term()} | {:error, term()}
  def cycle_thinking_level(session) do
    GenServer.call(session, :cycle_thinking_level, 10_000)
  end

  @doc "Requests cycling the thinking level asynchronously, sending `:thinking_level_result` to `reply_to`."
  @spec request_cycle_thinking_level(GenServer.server(), pid() | nil) :: :ok
  def request_cycle_thinking_level(session, reply_to \\ self()) do
    GenServer.cast(session, {:cycle_thinking_level, reply_to})
  end

  @doc "Cycles to the next model in the configured rotation."
  @spec cycle_model(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def cycle_model(session) do
    GenServer.call(session, :cycle_model, 10_000)
  end

  @doc """
  Sets the model without resetting conversation context.

  Apple availability runs in the calling process on the Session host. Use a
  worker if the caller must remain responsive. Pass a larger `timeout` when
  slow provider startup should not surface as a call timeout.
  """
  @spec set_model(GenServer.server(), ModelResolver.intent(), timeout()) ::
          :ok | {:error, term()}
  def set_model(session, model, timeout \\ 5_000) do
    request_model_change(session, {:set_model, model}, timeout)
  end

  @doc "Changes a model only while its captured conversation and selection epoch remain current."
  @spec set_model_for_target(
          GenServer.server(),
          ConnectionTarget.t(),
          ModelResolver.intent(),
          timeout()
        ) ::
          :ok | {:error, term()}
  def set_model_for_target(session, target, intent, timeout \\ 5_000) do
    request_model_change(session, {:set_model_for_target, target, intent}, timeout)
  end

  @doc """
  Changes the model and its thinking level in one step, while its captured conversation and selection epoch remain current.

  The model starts at `level`, limited to the levels it supports, instead of the level a switch would choose, and remembers `level` as its own for the next switch to it.
  """
  @spec set_model_and_level_for_target(
          GenServer.server(),
          ConnectionTarget.t(),
          ModelResolver.intent(),
          String.t(),
          timeout()
        ) :: :ok | {:error, term()}
  def set_model_and_level_for_target(session, target, intent, level, timeout \\ 5_000)
      when is_binary(level) do
    request_model_change(session, {:set_model_for_target, target, intent, level}, timeout)
  end

  @doc "Switches the session to a registered agent provider while idle."
  @spec set_provider(GenServer.server(), String.t(), keyword() | timeout()) ::
          :ok | {:error, term()}
  @spec set_provider(GenServer.server(), String.t(), keyword(), timeout()) ::
          :ok | {:error, term()}
  def set_provider(session, provider_id, opts_or_timeout \\ 5_000)

  def set_provider(session, provider_id, opts)
      when is_binary(provider_id) and is_list(opts) do
    set_provider(session, provider_id, opts, 5_000)
  end

  def set_provider(session, provider_id, timeout)
      when is_binary(provider_id) and (is_integer(timeout) or timeout == :infinity) do
    set_provider(session, provider_id, [], timeout)
  end

  def set_provider(session, provider_id, opts, timeout)
      when is_binary(provider_id) and is_list(opts) do
    GenServer.call(session, {:set_provider, provider_id, opts}, timeout)
  end

  @doc "Switches the session to a registered agent provider only while the captured target is current."
  @spec set_provider_for_target(
          GenServer.server(),
          ConnectionTarget.t(),
          String.t(),
          keyword() | timeout()
        ) :: :ok | {:error, term()}
  @spec set_provider_for_target(
          GenServer.server(),
          ConnectionTarget.t(),
          String.t(),
          keyword(),
          timeout()
        ) :: :ok | {:error, term()}
  def set_provider_for_target(session, target, provider_id, opts_or_timeout \\ 5_000)

  def set_provider_for_target(session, target, provider_id, opts)
      when is_binary(provider_id) and is_list(opts) do
    set_provider_for_target(session, target, provider_id, opts, 5_000)
  end

  def set_provider_for_target(session, target, provider_id, timeout)
      when is_binary(provider_id) and (is_integer(timeout) or timeout == :infinity) do
    set_provider_for_target(session, target, provider_id, [], timeout)
  end

  def set_provider_for_target(session, target, provider_id, opts, timeout)
      when is_binary(provider_id) and is_list(opts) do
    GenServer.call(session, {:set_provider_for_target, target, provider_id, opts}, timeout)
  end

  @spec request_model_change(GenServer.server(), tuple(), timeout()) :: :ok | {:error, term()}
  defp request_model_change(session, request, timeout) do
    case GenServer.call(session, request, timeout) do
      {:check_apple, ref, host, opts} ->
        readiness = probe_apple_for_selection(host, opts, timeout)
        GenServer.call(session, {:finish_apple_model_selection, ref, readiness}, timeout)

      result ->
        result
    end
  end

  @spec probe_apple_for_selection(node(), keyword(), timeout()) ::
          ModelResolver.apple_availability()
  defp probe_apple_for_selection(host, opts, _timeout) when host == node(),
    do: ModelResolver.apple_availability(opts)

  defp probe_apple_for_selection(host, opts, timeout) do
    :erpc.call(host, ModelResolver, :apple_availability, [opts], timeout)
  catch
    :error, {:erpc, _reason} -> {:error, :probe_failed}
  end

  @doc "Toggles the collapsed state of a tool or thinking message by stable transcript ID."
  @spec toggle_tool_collapse(GenServer.server(), non_neg_integer()) :: :ok
  def toggle_tool_collapse(session, message_id) do
    GenServer.call(session, {:toggle_tool_collapse, message_id})
  end

  @doc "Requests toggling a tool or thinking message collapse state without waiting on the session."
  @spec request_toggle_tool_collapse(GenServer.server(), non_neg_integer()) :: :ok
  def request_toggle_tool_collapse(session, message_id) do
    GenServer.cast(session, {:toggle_tool_collapse, message_id})
  end

  @doc "Toggles all tool call messages between collapsed and expanded."
  @spec toggle_all_tool_collapses(GenServer.server()) :: :ok
  def toggle_all_tool_collapses(session) do
    GenServer.call(session, :toggle_all_tool_collapses)
  end

  @doc "Requests toggling all tool call messages without waiting on the session."
  @spec request_toggle_all_tool_collapses(GenServer.server()) :: :ok
  def request_toggle_all_tool_collapses(session) do
    GenServer.cast(session, :toggle_all_tool_collapses)
  end

  @typedoc "A move to another branch: back to a turn (`/branch`) or to a saved branch (`/switch`)."
  @type branch_target :: {:turn, non_neg_integer()} | {:branch, integer()}

  @typedoc "Identity and revision snapshot validated by `Session` before accepting a picker-selected branch move."
  @type branch_expectation :: %{
          required(:entry_index) => non_neg_integer(),
          required(:entry_id) => pos_integer(),
          required(:boundary_index) => non_neg_integer(),
          required(:boundary_id) => pos_integer(),
          required(:revision) => non_neg_integer(),
          required(:entry_count) => non_neg_integer(),
          required(:last_entry_id) => pos_integer()
        }

  @typedoc """
  Options for a move to another branch.

    * `:summarize` - carry the work on the branch being left into the one moved to as a summary (pi's branch summarization).
    * `:instructions` - extra focus for that summary.
    * `:expected` - snapshot guard validated by `Session` before accepting the move.
    * `:display_turn` - user-facing 1-based turn number shown in branch notices for bare `/branch`.
  """
  @type branch_option ::
          {:summarize, boolean()}
          | {:instructions, String.t() | nil}
          | {:expected, branch_expectation()}
          | {:display_turn, pos_integer()}

  @doc """
  Branches the conversation at the given turn index.

  The conversation as it was is saved as a branch. With `summarize: true` the work after the turn is summarized first and the summary is appended at the turn (`MingaAgent.Compaction.BranchSummary`). A summary, or a `PreBranchSwitch` hook, runs before the move: the call then answers `{:ok, :started}` and the transcript shows how the move ends. A hook can cancel the move or supply the summary.
  """
  @spec branch_at(GenServer.server(), non_neg_integer(), [branch_option()]) ::
          {:ok, String.t() | :started} | {:error, term()}
  def branch_at(session, turn_index, opts \\ []) when is_integer(turn_index) and is_list(opts) do
    GenServer.call(session, {:branch_at, turn_index, opts})
  end

  @doc """
  Resolves the exact 0-based `transcript.active` index of the completed branch boundary and its stale-conversation expectation for the user turn starting at `{entry_index, entry_id}`.
  """
  @spec branch_point_for_turn(GenServer.server(), non_neg_integer(), pos_integer()) ::
          {:ok, non_neg_integer(), branch_expectation()} | {:error, term()}
  def branch_point_for_turn(session, entry_index, entry_id)
      when is_integer(entry_index) and entry_index >= 0 and is_integer(entry_id) and entry_id > 0 do
    GenServer.call(session, {:branch_point_for_turn, entry_index, entry_id})
  end

  @doc """
  How many messages of the branch being left a summary would cover when moving to `target`.

  0 means there is nothing to summarize, so the move needs no offer.
  """
  @spec branch_leaving(GenServer.server(), branch_target()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def branch_leaving(session, {kind, index} = target)
      when kind in [:turn, :branch] and is_integer(index) do
    GenServer.call(session, {:branch_leaving, target})
  end

  @doc "Lists all conversation branches."
  @spec list_branches(GenServer.server()) :: {:ok, String.t()}
  def list_branches(session) do
    GenServer.call(session, :list_branches)
  end

  @doc """
  Switches to a saved branch, replacing the current messages.

  Takes the options of `branch_at/3`: with `summarize: true` the work on the branch being left is summarized and appended to the branch moved to, and the call answers `{:ok, :started}` when a summary or a `PreBranchSwitch` hook runs first.
  """
  @spec switch_branch(GenServer.server(), integer(), [branch_option()]) ::
          :ok | {:ok, :started} | {:error, term()}
  def switch_branch(session, branch_index, opts \\ [])
      when is_integer(branch_index) and is_list(opts) do
    GenServer.call(session, {:switch_branch, branch_index, opts})
  end

  @doc "Appends a system message to the conversation and notifies subscribers."
  @spec add_system_message(GenServer.server(), String.t(), Message.system_level()) :: :ok
  def add_system_message(session, text, level \\ :info) do
    cast_if_connected(session, {:add_system_message, text, level})
  end

  @doc "Appends a system message only when the session still has the expected identity."
  @spec add_system_message_for_id(
          GenServer.server(),
          String.t(),
          String.t(),
          Message.system_level()
        ) :: :ok
  def add_system_message_for_id(session, expected_session_id, text, level) do
    cast_if_connected(session, {:add_system_message_for_id, expected_session_id, text, level})
  end

  defp cast_if_connected({name, peer} = target, message)
       when is_atom(name) and is_atom(peer) and peer != node(), do: send_cast(target, message)

  defp cast_if_connected(target, message) when is_pid(target) and node(target) != node(),
    do: send_cast(target, message)

  defp cast_if_connected(target, message), do: GenServer.cast(target, message)

  defp send_cast(target, message) do
    :erlang.send(target, {:"$gen_cast", message}, [:noconnect, :nosuspend])
    :ok
  end

  @doc """
  Re-checks whether any provider credential is now configured.

  Call after `/auth` or `/login` so the current session stops gating prompts
  and the UI's "not configured" state clears without a restart.
  """
  @spec refresh_credentials(GenServer.server()) :: :ok
  def refresh_credentials(session) do
    GenServer.cast(session, :refresh_credentials)
  end

  @doc """
  Queues a message as a steering prompt (injected between tool calls on the next turn).

  When the agent is idle, behaves identically to `send_prompt/2`.
  Returns `{:queued, :steering}` when the message was queued.
  """
  @spec queue_steering(GenServer.server(), String.t() | [ReqLLM.Message.ContentPart.t()]) ::
          :ok | {:queued, :steering} | {:error, term()}
  def queue_steering(session, content), do: send_prompt(session, content)

  @doc """
  Queues a message as a follow-up (sent automatically once the current agent run finishes).

  When the agent is idle, behaves identically to `send_prompt/2`.
  Returns `{:queued, :follow_up}` when the message was queued.
  """
  @spec queue_follow_up(GenServer.server(), String.t() | [ReqLLM.Message.ContentPart.t()]) ::
          :ok | {:queued, :follow_up} | {:error, term()}
  def queue_follow_up(session, content) when is_binary(content) or is_list(content) do
    GenServer.call(session, {:send_follow_up, content}, @default_prompt_call_ms)
  end

  @typedoc """
  A composer send whose provider request is still being prepared (`TurnExecution`'s `:admitting`). Its caller is answered when the provider reports its prefix: `token` names that report, and `request_id` is the id the turn's request will carry, so the Stop and queue targets shown during admission stay valid once the turn starts.
  """
  @type admission :: %{
          token: reference(),
          from: GenServer.from(),
          request_id: String.t(),
          input: prompt_input(),
          draft_revision: draft_admission(),
          task_target: TaskTurn.target() | nil
        }

  @typep prompt_input :: {TurnExecution.content(), String.t() | nil}

  @typedoc "Which composer send `request_composer_send/3` starts."
  @type composer_send ::
          {:idle, record_id :: String.t()}
          | {:recalled, record_id :: String.t()}
          | :prompt
          | :follow_up
          | {:attached, record_id :: String.t(), [DraftAttachment.identity()]}
          | {:first_task, record_id :: String.t(), SessionStore.draft_revision(),
             [DraftAttachment.identity()]}

  @type queue_target :: {record_id :: String.t(), request_id :: String.t(), pos_integer()}
  @type queue_draft :: {non_neg_integer(), String.t(), [DraftAttachment.identity()], String.t()}

  @doc "Returns the exact active turn and queue fence for a saved composer to display."
  @spec queue_target(GenServer.server(), String.t()) ::
          {:ok, queue_target()}
          | {:error,
             :not_persistent | :stale_target | :turn_not_active | :effect_reconciliation_required}
  def queue_target(session, record_id), do: GenServer.call(session, {:queue_target, record_id})

  @doc "Requests queueing an independent recalled prompt against the exact displayed target, keeping the saved draft intact."
  @spec request_queued_recall(
          pid(),
          queue_target(),
          TurnExecution.prompt_kind(),
          TurnExecution.content(),
          String.t() | nil
        ) :: :gen_server.request_id()
  def request_queued_recall(session, target, kind, content, authored_text)
      when is_pid(session) and node(session) == node(),
      do:
        :gen_server.send_request(session, {:queue_recalled, target, kind, content, authored_text})

  @doc "Consumes the exact saved draft only when this displayed turn accepts the queued submission."
  @spec submit_queued_draft(
          GenServer.server(),
          queue_target(),
          TurnExecution.prompt_kind(),
          queue_draft(),
          TurnExecution.content()
        ) :: {:ok, TurnExecution.queue_receipt()} | {:error, term()}
  def submit_queued_draft(session, target, kind, draft, content) do
    GenServer.call(session, {:submit_queued_draft, target, kind, draft, content}, 30_000)
  end

  @doc "Returns bounded previews of pending input for the original local saved conversation."
  @spec queued_input_summaries(GenServer.server(), String.t()) ::
          {:ok, [QueuedInputSummary.t()]} | {:error, term()}
  def queued_input_summaries(session, record_id) do
    GenServer.call(session, {:queued_input_summaries, record_id})
  end

  @typedoc "A conversation's queue as its user sees it: what waits to be sent, and what they removed and can still put back (newest first)."
  @type queue_contents :: %{
          optional(:queued_during_question) => QuestionTarget.t(),
          pending: [QueuedInputSummary.t()],
          removed: [QueuedInputSummary.t()]
        }

  @doc "Returns bounded previews of the pending inputs and of the removed inputs that can still be put back."
  @spec queue_contents(GenServer.server(), String.t()) ::
          {:ok, queue_contents()} | {:error, term()}
  def queue_contents(session, record_id) do
    GenServer.call(session, {:queue_contents, record_id})
  end

  @doc "Reads the editable text of one exact pending revision in the local saved Session."
  @spec queued_input_text(GenServer.server(), String.t(), QueuedInputSummary.identity()) ::
          {:ok, String.t()} | {:error, term()}
  def queued_input_text(session, record_id, identity) do
    GenServer.call(session, {:queued_input_text, record_id, identity})
  end

  @doc "Changes the displayed pending entry. Removing it returns the count of removed entries that expired, including any lost to the byte limit."
  @spec change_queued_input(
          GenServer.server(),
          String.t(),
          {pos_integer(), pos_integer()},
          TurnExecution.queued_edit()
        ) :: :ok | {:ok, non_neg_integer()} | {:error, term()}
  def change_queued_input(session, record_id, identity, operation) do
    GenServer.call(session, {:change_queued_input, record_id, identity, operation}, 30_000)
  end

  @doc """
  Sends the displayed pending entry immediately as the next prompt.

  When a turn is active, stops it cleanly first, removes the matching entry from its queue while preserving remaining queued siblings in order, and dispatches the entry right away. When the session is idle with recovered pending queued entries, commits the dequeue and dispatches the entry without calling abort. Refused with `:turn_not_active` when no turn is running and the queue is empty.
  """
  @spec send_queued_input_now(GenServer.server(), String.t(), {pos_integer(), pos_integer()}) ::
          :ok | {:error, term()}
  def send_queued_input_now(session, record_id, identity) do
    GenServer.call(session, {:send_queued_input_now, record_id, identity}, 30_000)
  end

  @doc """
  Moves the displayed pending entry within its queue, or puts a removed entry back, in the original saved Session.

  The source and any pending anchor both carry their displayed `{id, revision}`, never a list position.
  """
  @spec place_queued_input(
          GenServer.server(),
          String.t(),
          {pos_integer(), pos_integer()},
          TurnExecution.queue_placement()
        ) :: :ok | {:error, term()}
  def place_queued_input(session, record_id, identity, placement) do
    GenServer.call(session, {:place_queued_input, record_id, identity, placement}, 30_000)
  end

  @doc """
  Sets an edit boundary for the agent on the given file path.

  The agent will be restricted to editing within the specified line range
  (0-indexed, both inclusive). Edits outside the boundary are rejected with
  a descriptive error message.
  """
  @spec set_boundary(GenServer.server(), String.t(), non_neg_integer(), non_neg_integer()) ::
          :ok | {:error, String.t()}
  def set_boundary(session, path, start_line, end_line)
      when is_binary(path) and is_integer(start_line) and is_integer(end_line) do
    GenServer.call(session, {:set_boundary, path, start_line, end_line})
  end

  @doc "Clears the edit boundary for the given file path, restoring full-buffer access."
  @spec clear_boundary(GenServer.server(), String.t()) :: :ok
  def clear_boundary(session, path) when is_binary(path) do
    GenServer.call(session, {:clear_boundary, path})
  end

  @doc "Clears all edit boundaries for this session."
  @spec clear_all_boundaries(GenServer.server()) :: :ok
  def clear_all_boundaries(session) do
    GenServer.call(session, :clear_all_boundaries)
  end

  @doc "Returns the edit boundary for the given file path, or nil if unbounded."
  @spec boundary_for(GenServer.server(), String.t()) ::
          {non_neg_integer(), non_neg_integer()} | nil
  def boundary_for(session, path) when is_binary(path) do
    GenServer.call(session, {:boundary_for, path})
  end

  @doc """
  Returns and clears the volatile queue. A saved Session requires a draft recall transaction.
  """
  @spec recall_queues(GenServer.server()) ::
          {[String.t() | [ReqLLM.Message.ContentPart.t()]],
           [String.t() | [ReqLLM.Message.ContentPart.t()]]}
          | {:error, :saved_draft_required}
  def recall_queues(session) do
    GenServer.call(session, :recall_queues)
  end

  @doc "Recalls volatile queued input asynchronously for an exact local conversation."
  @spec request_volatile_queue_recall(pid(), reference(), String.t(), keyword()) :: :ok
  def request_volatile_queue_recall(session, conversation, owner, opts \\ [])
      when node(session) == node() and is_reference(conversation) and is_binary(owner) and
             is_list(opts) do
    message =
      if opts == [],
        do: {:recall_volatile_queue, self(), conversation, owner},
        else: {:recall_volatile_queue, self(), conversation, owner, opts}

    GenServer.cast(session, message)
  end

  @doc "Recalls volatile queued input idempotently for the exact broker driver receipt."
  @spec recall_volatile_as(GenServer.server(), {pid(), binary()}, reference(), reference()) ::
          {:ok, reference(), [String.t() | [ReqLLM.Message.ContentPart.t()]]}
          | {:error, term()}
  def recall_volatile_as(session, {driver, receipt} = authority, conversation, recall_ref)
      when is_pid(driver) and is_binary(receipt) and is_reference(conversation) and
             is_reference(recall_ref),
      do:
        GenServer.call(
          session,
          {:recall_volatile_as, authority, conversation, recall_ref},
          10_000
        )

  @doc "Acknowledges that the exact remote driver installed a volatile recall receipt."
  @spec ack_volatile_recall_as(GenServer.server(), {pid(), binary()}, reference(), reference()) ::
          :ok | {:error, term()}
  def ack_volatile_recall_as(session, {driver, receipt} = authority, conversation, recall_ref)
      when is_pid(driver) and is_binary(receipt) and is_reference(conversation) and
             is_reference(recall_ref),
      do:
        GenServer.call(
          session,
          {:ack_volatile_recall_as, authority, conversation, recall_ref},
          10_000
        )

  @doc "Clears both queues without returning their contents."
  @spec clear_queues(GenServer.server()) :: :ok | {:error, term()}
  def clear_queues(session) do
    GenServer.call(session, :clear_queues)
  end

  @doc "Returns both queues without modifying them (for pending message display)."
  @spec get_queued_messages(GenServer.server()) ::
          {[String.t() | [ReqLLM.Message.ContentPart.t()]],
           [String.t() | [ReqLLM.Message.ContentPart.t()]]}
  def get_queued_messages(session) do
    GenServer.call(session, :get_queued_messages)
  end

  @doc """
  Converts a list of queue entries (strings or ContentPart lists) into a single
  string suitable for display or restoring to the prompt input.
  """
  @spec combine_queue_entries_to_text([String.t() | [ReqLLM.Message.ContentPart.t()]]) ::
          String.t()
  def combine_queue_entries_to_text(entries) do
    entries
    |> Enum.map(fn
      text when is_binary(text) ->
        text

      parts when is_list(parts) ->
        parts
        |> Enum.filter(&(&1.type == :text))
        |> Enum.map_join("", & &1.text)
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  @doc "Combines queued input for the provider without flattening captured content to display text."
  @spec combine_queued_prompts([TurnExecution.content()]) :: TurnExecution.content()
  def combine_queued_prompts([content]), do: content

  def combine_queued_prompts(entries) do
    if Enum.all?(entries, &is_binary/1) do
      entries |> Enum.reject(&(&1 == "")) |> Enum.join("\n\n")
    else
      entries |> Enum.reduce([], &prepend_queued_content/2) |> Enum.reverse()
    end
  end

  @spec prepend_queued_content(TurnExecution.content(), [ReqLLM.Message.ContentPart.t()]) ::
          [ReqLLM.Message.ContentPart.t()]
  defp prepend_queued_content("", acc), do: acc
  defp prepend_queued_content([], acc), do: acc

  defp prepend_queued_content(text, acc) when is_binary(text),
    do: [ReqLLM.Message.ContentPart.text(text) | separate_queued_content(acc)]

  defp prepend_queued_content(parts, acc),
    do: Enum.reverse(parts, separate_queued_content(acc))

  @spec separate_queued_content([ReqLLM.Message.ContentPart.t()]) :: [
          ReqLLM.Message.ContentPart.t()
        ]
  defp separate_queued_content([]), do: []
  defp separate_queued_content(acc), do: [ReqLLM.Message.ContentPart.text("\n\n") | acc]

  @doc "Returns the provider pid for direct provider-specific calls."
  @spec get_provider(GenServer.server()) :: pid() | nil
  def get_provider(session) do
    GenServer.call(session, :get_provider)
  end

  @doc "Returns whether this session persists its conversation to disk."
  @spec persist?(GenServer.server()) :: boolean()
  def persist?(session) do
    GenServer.call(session, :persist?)
  end

  @doc "Returns whether hooks are enabled for this session."
  @spec hooks_enabled?(GenServer.server()) :: boolean()
  def hooks_enabled?(session) do
    GenServer.call(session, :hooks_enabled?)
  end

  # ── GenServer callbacks ─────────────────────────────────────────────────────

  @impl GenServer
  @dialyzer {:no_contracts, init: 1}
  @dialyzer {:no_opaque, init: 1}
  @spec init(keyword()) :: {:ok, state()} | {:stop, term()}
  def init(opts) do
    Minga.Telemetry.span([:minga, :agent, :session_init], %{}, fn ->
      with :ok <- admit_launch_folder(Keyword.get(opts, :launch_folder)) do
        do_init(opts)
      end
    end)
  end

  @spec admit_launch_folder(MingaAgent.WorkingFolder.launch_selection() | nil) ::
          :ok | {:stop, :launch_folder_changed}
  defp admit_launch_folder(nil), do: :ok

  defp admit_launch_folder(selection) do
    case MingaAgent.WorkingFolder.validate_launch(selection) do
      {:ok, _folder} -> :ok
      :folder_changed -> {:stop, :launch_folder_changed}
    end
  end

  @spec initial_reasoning(module(), String.t(), String.t() | nil, Options.server()) ::
          String.t() | {:default, String.t() | nil} | nil
  defp initial_reasoning(MingaAgent.Providers.Native, model, nil, options_server) do
    if model == AgentConfig.configured_model(options_server),
      do: {:default, AgentConfig.configured_thinking_level(options_server)}
  end

  defp initial_reasoning(_module, _model, level, _options_server), do: level

  @spec validate_configured_provider(GenServer.server(), boolean(), map(), module()) ::
          :ok | {:error, ProviderResolver.fetch_error()}
  defp validate_configured_provider(
         registry,
         true,
         %{source: {tag, _} = source, id: provider_id},
         provider_module
       )
       when tag in [:bundle, :extension] do
    case validate_source_owned_provider(registry, source, provider_module, provider_id) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, normalize_provider_unavailable_error(provider_id, reason)}
    end
  end

  defp validate_configured_provider(_registry, _configured?, _resolution, _provider_module),
    do: :ok

  @spec normalize_provider_unavailable_error(String.t(), term()) ::
          ProviderResolver.fetch_error() | {:provider_unavailable, String.t(), term()}
  defp normalize_provider_unavailable_error(_provider_id, {:provider_disabled, id}),
    do: {:provider_unavailable, id, :disabled}

  defp normalize_provider_unavailable_error(_provider_id, {:provider_not_found, id}),
    do: {:provider_unavailable, id, :not_found}

  defp normalize_provider_unavailable_error(
         _provider_id,
         {:provider_registry_unavailable, id, detail}
       ),
       do: {:provider_unavailable, id, {:registry_unavailable, detail}}

  defp normalize_provider_unavailable_error(provider_id, reason),
    do: {:provider_unavailable, provider_id, reason}

  @spec do_init(keyword()) :: {:ok, state()} | {:stop, term()}
  defp do_init(opts) do
    Process.flag(:trap_exit, true)

    case resolve_provider(opts) do
      {:ok, resolved_provider_resolution} ->
        do_init_with_provider(opts, resolved_provider_resolution)

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @spec do_init_with_provider(keyword(), ProviderResolver.resolved()) ::
          {:ok, state()} | {:stop, term()}
  defp do_init_with_provider(opts, resolved_provider_resolution) do
    provider_opts =
      Keyword.merge(
        [subscriber: self()],
        Keyword.get(opts, :provider_opts, [])
      )

    provider_opts =
      case Keyword.get(opts, :launch_folder) do
        nil -> provider_opts
        selection -> Keyword.put(provider_opts, :launch_folder, selection)
      end

    credentials_configured_fn = Keyword.get(opts, :credentials_configured_fn)
    credential_opts = Keyword.get(provider_opts, :credential_opts, [])

    credentials_snapshot_fn =
      Keyword.get(opts, :credentials_snapshot_fn, fn -> Credentials.snapshot(credential_opts) end)

    initial_thinking_level =
      Keyword.get(opts, :thinking_level, Keyword.get(provider_opts, :thinking_level))

    timestamp = Minga.Log.LocalTime.format_hms(DateTime.utc_now())

    session_id = Keyword.get(opts, :session_id, generate_session_id())
    :ok = CancellationGate.register_task_session(session_id)
    options_server = Keyword.get(opts, :options_server, Options)
    hook_registry = Keyword.get(opts, :hook_registry, HookRegistry)
    sandbox_backend = Keyword.get(opts, :sandbox_backend, provider_opts[:sandbox_backend])

    protected_path_opts =
      Keyword.get(
        opts,
        :protected_path_opts,
        Keyword.get(provider_opts, :protected_path_opts, [])
      )

    consent_store = Keyword.get(opts, :consent_store, provider_opts[:consent_store])

    native_dependencies = [
      options_server: options_server,
      hook_registry: hook_registry,
      sandbox_backend: sandbox_backend,
      protected_path_opts: protected_path_opts,
      consent_store: consent_store
    ]

    provider_opts =
      if resolved_provider_resolution.module == MingaAgent.Providers.Native,
        do: Keyword.merge(provider_opts, native_dependencies),
        else: provider_opts

    raw_model_name = session_model_name(opts, provider_opts, resolved_provider_resolution.module)

    initial_reasoning =
      initial_reasoning(
        resolved_provider_resolution.module,
        raw_model_name,
        initial_thinking_level,
        options_server
      )

    credential_snapshot = credentials_snapshot_fn.()

    {model_selection, resolution_problem} =
      initial_model_selection(
        resolved_provider_resolution,
        raw_model_name,
        provider_opts,
        credential_snapshot,
        initial_reasoning,
        Keyword.get(opts, :initial_model_selection)
      )

    credentials_configured? =
      initial_credentials_configured?(
        resolved_provider_resolution.module,
        model_selection,
        provider_opts,
        credential_snapshot,
        credentials_configured_fn
      )

    provider_resolution =
      if credentials_configured?,
        do: resolved_provider_resolution,
        else: unconfigured_provider_resolution()

    provider_module = provider_resolution.module
    model_name = selection_model_name(model_selection, raw_model_name)

    {provider_name, provider_opts} =
      session_provider_configuration(provider_module, model_name, provider_opts)

    {provider_name, model_name} =
      external_provider_identity(model_selection, provider_resolution, provider_name, model_name)

    provider_opts = maybe_put_model_selection(provider_opts, model_selection)
    provider_registry = Keyword.get(opts, :provider_registry, ProviderRegistry)

    case validate_configured_provider(
           provider_registry,
           credentials_configured?,
           provider_resolution,
           provider_module
         ) do
      :ok ->
        finish_do_init_with_provider(opts, %{
          provider_opts: provider_opts,
          provider_resolution: provider_resolution,
          provider_module: provider_module,
          model_name: model_name,
          provider_name: provider_name,
          model_selection: model_selection,
          resolution_problem: resolution_problem,
          credentials_configured?: credentials_configured?,
          credentials_configured_fn: credentials_configured_fn,
          credentials_snapshot_fn: credentials_snapshot_fn,
          initial_reasoning: initial_reasoning,
          raw_model_name: raw_model_name,
          session_id: session_id,
          timestamp: timestamp,
          provider_registry: provider_registry,
          options_server: options_server,
          hook_registry: hook_registry,
          sandbox_backend: sandbox_backend,
          native_provider_opts:
            initial_native_provider_opts(
              provider_module,
              provider_opts,
              opts,
              native_dependencies
            )
        })

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @spec finish_do_init_with_provider(keyword(), map()) :: {:ok, state()}
  defp finish_do_init_with_provider(opts, %{
         provider_opts: provider_opts,
         provider_resolution: provider_resolution,
         provider_module: provider_module,
         model_name: model_name,
         provider_name: provider_name,
         model_selection: model_selection,
         resolution_problem: resolution_problem,
         credentials_configured?: credentials_configured?,
         credentials_configured_fn: credentials_configured_fn,
         credentials_snapshot_fn: credentials_snapshot_fn,
         initial_reasoning: initial_reasoning,
         raw_model_name: raw_model_name,
         session_id: session_id,
         timestamp: timestamp,
         provider_registry: provider_registry,
         options_server: options_server,
         hook_registry: hook_registry,
         sandbox_backend: sandbox_backend,
         native_provider_opts: native_provider_opts
       }) do
    provider =
      ProviderLifecycle.new(
        module: provider_module,
        id: provider_resolution.id,
        source: provider_resolution.source,
        registered_external?:
          not is_nil(provider_resolution.spec) and provider_module != MingaAgent.Providers.Native,
        provider_opts: provider_opts,
        capabilities:
          Keyword.get(opts, :provider_capabilities) || resolved_capabilities(provider_resolution),
        model_name: model_name,
        provider_name: provider_name,
        restart: provider_restart_options(opts)
      )

    now = DateTime.utc_now()

    credential_readiness = if(credentials_configured?, do: :configured, else: :unconfigured)

    state = %{
      session_id: session_id,
      custom_title: SessionStore.initial_title(opts[:conversation_title]),
      archived?: false,
      completed_turns: 0,
      interrupted_on_restore?: false,
      artifact_runtime: Keyword.get(opts, :artifact_runtime),
      workdir: Keyword.get(opts, :workdir),
      place: nil,
      recorded_folder: :here,
      working_folder: nil,
      stored_working_folder: nil,
      move_commit_seq: 0,
      move_commit_receipts: %{},
      move_commit_receipt_order: [],
      pending_volatile_recalls: %{},
      pending_volatile_recall_order: [],
      settled_volatile_recalls: %{},
      settled_volatile_recall_order: [],
      tool_worktree: nil,
      event_log_server: Keyword.get(opts, :event_log_server, EventLog),
      event_log_failure: nil,
      provider: provider,
      provider_registry: provider_registry,
      native_provider_opts: native_provider_opts,
      prefix_preview_timeout: 5_000,
      # A synchronous prompt can refuse while a slow count keeps running for the next attempt.
      prefix_count_wait: Keyword.get(opts, :prefix_count_wait, 3_000),
      credentials_configured_fn: credentials_configured_fn,
      credentials_snapshot_fn: credentials_snapshot_fn,
      credential_readiness: credential_readiness,
      connection: Connection.new(resolution_problem),
      turn_execution: TurnExecution.new(),
      next_question_id: 1,
      cursor_turn: nil,
      request_authored_text: nil,
      reply_facts: nil,
      live_request_id: nil,
      stopped_request_id: nil,
      settled_usage_request_ids: MapSet.new(),
      last_turn_origin: nil,
      round_retry_origin: nil,
      round_recovery: nil,
      pending_error_recovery: nil,
      send_error_recovery: nil,
      admission: nil,
      task_turn: nil,
      transcript:
        Transcript.new(
          [Message.system(initial_system_message(timestamp, Keyword.get(opts, :startup_notice)))],
          now,
          make_ref()
        ),
      continuation: Continuation.new(),
      checklist: Checklist.new(),
      checklist_archive: ChecklistArchive.new(),
      file_changes: [],
      save_waits: %{},
      live_effects: %{},
      subscriber_lifecycle: SubscriberLifecycle.new(),
      tool_approval_policy: Keyword.get(opts, :tool_approval_policy, :interactive),
      sandbox_fallback_announced?: false,
      sandbox_backend: sandbox_backend,
      sandbox_denial: nil,
      command_help: nil,
      provider_help: %{
        binding: nil,
        calls: %{},
        host_role: Keyword.get(provider_opts, :help_host_role, :host),
        # This caller policy survives provider-specific startup option changes.
        permitted?: provider_help_in_tool_set?(provider_opts)
      },
      tool_authority: %{
        options: options_server,
        registry: Keyword.get(provider_opts, :tool_registry, ToolRegistry),
        read_only?: Keyword.get(provider_opts, :read_only?, false),
        protected_path_opts:
          Keyword.get(
            opts,
            :protected_path_opts,
            Keyword.get(provider_opts, :protected_path_opts, [])
          ),
        consent_store:
          Keyword.get(
            opts,
            :consent_store,
            Keyword.get(provider_opts, :consent_store)
          ),
        git_backend: Keyword.get(provider_opts, :git_backend, Minga.Git.configured_backend()),
        initial_project_view: Keyword.get(provider_opts, :project_view),
        worktree_views: Keyword.get(provider_opts, :worktree_views),
        revision: make_ref(),
        invocations: %{},
        persistence_failure: nil
      },
      idle_gc_timeout_ms: Keyword.get_lazy(opts, :idle_gc_timeout_ms, &idle_gc_timeout_ms/0),
      persistence: Persistence.new(Keyword.get(opts, :persist?, true)),
      model_selection: model_selection,
      model_defaults: Keyword.get(opts, :model_defaults),
      unresolved_route: nil,
      model_discovery_opts:
        if(provider_module == MingaAgent.Providers.Native,
          do: discovery_context_opts(opts, provider_opts)
        ),
      apple_selection_probe: nil,
      queued_model_selection: nil,
      route_rollback_failure: nil,
      switch_level: nil,
      pending_thinking_level: if(model_selection, do: nil, else: initial_reasoning),
      background_subagent: Keyword.get(opts, :background_subagent, false),
      hooks_enabled?: Keyword.get(opts, :hooks_enabled?, true),
      session_start_hook_enabled?:
        Keyword.get(opts, :session_start_hook_enabled?, Keyword.get(opts, :hooks_enabled?, true)),
      hook_registry: hook_registry,
      hook_task_supervisor: Keyword.get(opts, :hook_task_supervisor, Minga.Eval.TaskSupervisor),
      compaction: nil,
      compaction_skip_revision: nil,
      round_compaction_floor: nil,
      overflow_recovery: nil,
      session_store_dir: Keyword.get(opts, :session_store_dir),
      session_store_fault_injector: Keyword.get(opts, :session_store_fault_injector),
      session_manager: Keyword.get(opts, :session_manager),
      drain_mode: nil,
      drain_reply_to: nil,
      created_at: now,
      credentials_configured: credentials_configured?,
      validate_initial_external_model?:
        validate_initial_external_model?(provider_module, raw_model_name),
      initial_resolution_problem?:
        initial_resolution_problem?(
          provider_module,
          model_selection,
          resolution_problem,
          raw_model_name
        ),
      user_turn_started?: false,
      job_owner: nil,
      job_owner_ref: nil,
      job_epoch: 0,
      job_ledger: JobLedger.new(),
      job_admissions: %{},
      children: new_children(opts),
      external_turn_call_ms:
        Keyword.get(opts, :external_turn_call_ms, @default_external_turn_call_ms),
      external_turn_idle_ms:
        Keyword.get(opts, :external_turn_idle_ms, @default_external_turn_idle_ms),
      external_turn_end_ms:
        Keyword.get(opts, :external_turn_end_ms, @default_external_turn_end_ms),
      external_turn_watch: nil,
      provider_turn_fence: nil,
      external_tool_grace_ms:
        Keyword.get(opts, :external_tool_grace_ms, @default_external_tool_grace_ms),
      external_tool_grace_timer: nil
    }

    state = maybe_start_job_owner(state, Keyword.get(opts, :start_job_owner?, true))

    maybe_mark_interrupted_work(state, Keyword.get(opts, :recover_interrupted_work?, true))

    record_critical_event(state, :session_started, %{
      model: state.provider.model_name,
      provider: state.provider.provider_name,
      background_subagent: state.background_subagent
    })

    # Queue provider start before notifying initial subscribers so immediate calls land behind :start_provider.
    if credentials_configured? do
      send(self(), :start_provider)
    end

    state =
      subscribe_initial(
        state,
        Keyword.get(opts, :subscribers, []),
        Keyword.get(opts, :start_token)
      )

    if is_list(state.model_discovery_opts) do
      ModelDiscovery.register(self(), state.model_selection, state.model_discovery_opts)
    end

    maybe_subscribe_provider_status(
      Keyword.get(opts, :events_registry, Minga.Events.default_registry())
    )

    {:ok, maybe_schedule_idle_gc(state)}
  end

  # A reject reservation refuses new work before compaction or prefix admission can queue it.
  @impl GenServer
  @spec handle_call(term(), GenServer.from(), state()) ::
          {:reply, term(), state()} | {:noreply, state()} | {:stop, term(), term(), state()}
  def handle_call(request, from, state) do
    if starts_request?(request) and CancellationGate.task_halt_reserved?(state.session_id) do
      {:reply, {:error, task_halt_message()}, state}
    else
      case compaction_gate(request, state) do
        {:pass, state} -> session_call(request, from, state)
        {:defer, state} -> {:noreply, defer_call(state, request, from)}
        {:refuse, state} -> {:reply, {:error, compaction_running_message()}, state}
      end
    end
  end

  @spec session_call(term(), GenServer.from(), state()) ::
          {:reply, term(), state()} | {:noreply, state()} | {:stop, term(), term(), state()}
  defp session_call({:seed_messages, messages}, _from, state) do
    case model_seed_messages(messages) do
      {:ok, model_messages} -> reply_to_seed_messages(state, messages, model_messages)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # The Editor's composer send. Unlike `send_prompt/2` it never makes the Session wait for the
  # provider's prefix: a send whose prefix is still being counted is admitted when the count
  # ends, and `from` is answered then. A send that went answers `{:sent, queue_target}`, so
  # the caller knows the turn's queue target without waiting for its event.
  defp session_call(
         {:composer_send, {:idle, record_id}, content, authored_text},
         {caller, _tag} = from,
         state
       )
       when node(caller) == node() and (is_binary(content) or is_list(content)),
       do: handle_idle_composer_send(state, record_id, {content, authored_text}, from)

  defp session_call(
         {:composer_send, {:recalled, record_id}, content, authored_text},
         {caller, _tag} = from,
         state
       )
       when node(caller) == node(),
       do: handle_recalled_send(state, record_id, {content, authored_text}, from)

  defp session_call({:composer_send, :prompt, content, authored_text}, from, state)
       when is_binary(content) or is_list(content),
       do:
         {content, authored_text}
         |> handle_prompt(:steering, state, :preserve, from)
         |> reply_to_composer_send()

  defp session_call({:composer_send, :follow_up, content, authored_text}, from, state)
       when is_binary(content) or is_list(content),
       do:
         {content, authored_text}
         |> handle_prompt(:follow_up, state, :preserve, from)
         |> reply_to_composer_send()

  defp session_call(
         {:composer_send, {:attached, record_id, shown}, content, authored_text},
         {caller, _tag} = from,
         state
       )
       when node(caller) == node(),
       do: handle_attached_prompt(state, record_id, shown, {content, authored_text}, from)

  defp session_call(
         {:composer_send, {:first_task, record_id, revision, shown}, content, authored_text},
         {caller, _tag} = from,
         state
       )
       when node(caller) == node() do
    with :ok <- validate_writable_composer_record(state, record_id),
         {:ok, ^revision, %DraftSnapshot{}} <-
           SessionStore.read_presentation(
             record_id,
             state.session_store_dir,
             artifact_store_opts(state)
           ) do
      handle_attached_prompt(state, record_id, shown, {content, authored_text}, from, revision)
    else
      {:ok, _, _} -> {:reply, {:error, :draft_attachments_changed}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp session_call({:start_attached_task, record_id, goal, snapshots}, {caller, _}, state)
       when node(caller) == node() and is_binary(goal) do
    result =
      with :ok <- validate_writable_composer_record(state, record_id),
           false <- TurnExecution.active?(state.turn_execution) do
        SessionStore.adopt_task_draft(
          record_id,
          goal,
          snapshots,
          state.session_store_dir,
          artifact_store_opts(state)
        )
      else
        true -> {:error, :attachment_send_busy}
        {:error, _} = error -> error
      end

    {:reply, result, state}
  end

  defp session_call({:start_attached_task, _, _, _}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call({:admit_attached_task, record_id, expected, shown}, {caller, _} = from, state)
       when node(caller) == node() do
    with :ok <- validate_writable_composer_record(state, record_id),
         {:ok, revision, %DraftSnapshot{} = draft} <-
           SessionStore.read_presentation(
             record_id,
             state.session_store_dir,
             artifact_store_opts(state)
           ) do
      cond do
        expected not in [:current, revision] ->
          {:reply, {:error, :draft_attachments_changed}, state}

        String.trim(draft.text) == "" ->
          {:reply, {:error, "A task needs a goal."}, state}

        draft.paste_blocks != [] ->
          {:reply, {:error, "Send the saved pasted text from the composer."}, state}

        true ->
          identities = task_draft_identities(draft, shown)

          handle_attached_prompt(
            state,
            record_id,
            identities,
            {draft.text, draft.text},
            from,
            revision
          )
      end
    else
      {:ok, _, _} -> {:reply, {:error, :draft_attachments_changed}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp session_call({:admit_attached_task, _, _, _}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call({:send_prompt_as, client_pid, content}, _from, state) do
    if driver_allowed?(state, client_pid) do
      handle_prompt(prompt_input(content), :steering, state)
    else
      {:reply, {:error, :not_driver}, state}
    end
  end

  defp session_call({:send_prompt, content}, _from, state) do
    handle_prompt(prompt_input(content), :steering, state)
  end

  defp session_call({:task_prompt, goal, handle, launch}, {editor, _} = from, state)
       when node(editor) == node() do
    handle_prompt(
      prompt_input(goal),
      :steering,
      state,
      :preserve,
      {from, {editor, handle, launch}}
    )
  end

  defp session_call({:mcp_prompt, expected_session_id, prompt, handle}, {editor, _} = from, state)
       when node(editor) == node() do
    if state.session_id == expected_session_id do
      handle_prompt(
        prompt_input(prompt),
        :steering,
        state,
        :preserve,
        {from, {:mcp, editor, handle}}
      )
    else
      {:reply, {:error, :session_id_changed}, state}
    end
  end

  defp session_call(
         {:send_idle_composer, record_id, content},
         {caller, _tag},
         %{session_id: record_id} = state
       )
       when node(caller) == node() and is_binary(record_id) and
              (is_binary(content) or is_list(content)) do
    cond do
      blocked_effect_state?(state) ->
        {:reply, {:error, :effect_reconciliation_required}, state}

      TurnExecution.active?(state.turn_execution) ->
        {:reply, {:error, :queue_target_unavailable}, state}

      true ->
        handle_prompt({content, nil}, :steering, state)
    end
  end

  defp session_call({:send_idle_composer, _record, _content}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call(
         {:send_prompt_for_id, expected_session_id, _content},
         _from,
         %{session_id: current_session_id} = state
       )
       when expected_session_id != current_session_id do
    {:reply, {:error, :session_id_changed}, state}
  end

  defp session_call(
         {:send_prompt_for_id, session_id, content},
         _from,
         %{session_id: session_id} = state
       ) do
    handle_prompt(prompt_input(content), :steering, state)
  end

  defp session_call({:send_attached_prompt, record_id, shown, content}, {caller, _tag}, state)
       when node(caller) == node() do
    handle_attached_prompt(state, record_id, shown, prompt_input(content))
  end

  defp session_call({:send_attached_prompt, _record_id, _shown, _content}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call({:submit_queued_draft, target, kind, draft, content}, {caller, _tag}, state)
       when node(caller) == node() do
    handle_queued_draft(state, target, kind, draft, content)
  end

  defp session_call({:submit_queued_draft, _target, _kind, _draft, _content}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call(
         {:queue_recalled, target, kind, content, authored_text},
         {caller, _tag},
         state
       )
       when node(caller) == node(),
       do: handle_queued_recall(state, target, kind, {content, authored_text})

  defp session_call({:queue_recalled, _, _, _, _}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call({:queue_target, record_id}, {caller, _tag}, state)
       when node(caller) == node(),
       do: {:reply, queue_target_for_record(state, record_id), state}

  defp session_call({:queue_target, _record_id}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call({:queued_input_summaries, record_id}, {caller, _tag}, state)
       when node(caller) == node() and is_binary(record_id) do
    case validate_composer_record(state, record_id) do
      :ok -> {:reply, {:ok, pending_input_summaries(state.turn_execution)}, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp session_call({:queued_input_summaries, _record_id}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call({:queue_contents, record_id}, {caller, _tag}, state)
       when node(caller) == node() and is_binary(record_id) do
    case validate_composer_record(state, record_id) do
      :ok -> {:reply, {:ok, queue_contents_of(state.turn_execution)}, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp session_call({:queue_contents, _record_id}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call({:queued_input_text, record_id, identity}, {caller, _tag}, state)
       when node(caller) == node() and is_binary(record_id) do
    {:reply, queued_input_text_result(state, record_id, identity), state}
  end

  defp session_call({:queued_input_text, _record_id, _identity}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call(
         {:change_queued_input, record_id, {id, revision}, operation},
         {caller, _tag},
         state
       )
       when node(caller) == node() and is_binary(record_id) and is_integer(id) and id > 0 and
              is_integer(revision) and revision > 0 do
    change_queued_input_reply(state, record_id, id, revision, operation)
  end

  defp session_call({:change_queued_input, _record_id, _identity, _operation}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call(
         {:place_queued_input, record_id, {id, revision} = identity, placement},
         {caller, _tag},
         state
       )
       when node(caller) == node() and is_binary(record_id) and is_integer(id) and id > 0 and
              is_integer(revision) and revision > 0 do
    place_queued_input_reply(state, record_id, identity, placement)
  end

  defp session_call({:place_queued_input, _record_id, _identity, _placement}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call(
         {:send_queued_input_now, record_id, {id, revision} = identity},
         {caller, _tag},
         state
       )
       when node(caller) == node() and is_binary(record_id) and is_integer(id) and id > 0 and
              is_integer(revision) and revision > 0,
       do: send_queued_input_now_reply(state, record_id, identity)

  defp session_call({:send_queued_input_now, _record_id, _identity}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call({:read_draft_attachment, record_id, identity}, {caller, _tag}, state)
       when node(caller) == node() do
    {:reply, inspect_composer_attachment(state, record_id, identity), state}
  end

  defp session_call({:read_draft_attachment, _record_id, _identity}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call(
         {:remote_composer, record_id, {_driver, _receipt} = authority, operation},
         {caller, _tag},
         state
       )
       when node(caller) == node() do
    with true <- SubscriberLifecycle.question_driver?(state.subscriber_lifecycle, authority),
         :ok <- validate_composer_record(state, record_id) do
      handle_remote_composer(state, record_id, operation)
    else
      false -> {:reply, {:error, :not_driver}, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  catch
    class, _private_reason ->
      reason = {:remote_composer_failed, class}
      {:stop, reason, {:error, {:remote_unavailable, reason}}, state}
  end

  defp session_call({:remote_composer, _record_id, _authority, _operation}, _from, state),
    do: {:reply, {:error, :not_driver}, state}

  defp session_call(
         {:abort_for_id, expected_session_id},
         _from,
         %{session_id: current_session_id} = state
       )
       when expected_session_id != current_session_id do
    {:reply, {:error, :session_id_changed}, state}
  end

  defp session_call(
         {:abort_for_id, _expected_session_id},
         _from,
         %{provider: provider} = state
       )
       when ProviderLifecycle.is_detached(provider) do
    confirm_abort(state)
  end

  defp session_call({:abort_for_id, _expected_session_id}, _from, state) do
    if abortable_turn?(state), do: confirm_abort(abort_turn(state)), else: confirm_abort(state)
  end

  defp session_call(
         {:abort_for_id, expected_session_id, _request_id},
         _from,
         %{session_id: current_session_id} = state
       )
       when expected_session_id != current_session_id do
    {:reply, {:error, :session_id_changed}, state}
  end

  defp session_call({:abort_for_id, session_id, request_id}, _from, state) do
    case active_turn_target(state) do
      {^session_id, ^request_id} -> confirm_abort(abort_turn(state))
      _other -> {:reply, {:error, :stale_turn}, state}
    end
  end

  defp session_call({:stop_turn, {_, _} = target}, _from, state) do
    case active_turn_target(state) do
      ^target -> stop_active_turn(state)
      _ -> {:reply, {:error, :stale_turn}, state}
    end
  end

  defp session_call({:stop_turn, _target}, _from, state),
    do: {:reply, {:error, :stale_turn}, state}

  defp session_call({:halt_for_reject, token}, {owner, _}, state) do
    if state.session_id == CancellationGate.task_halt_id(token) and
         CancellationGate.task_halt_current?(token, owner) do
      case active_turn_target(state) do
        {_, _} -> stop_active_turn(state)
        nil -> confirm_idle_for_reject(state)
      end
    else
      {:reply, {:error, :stop_unconfirmed}, state}
    end
  end

  defp session_call({:continue_stopped, {_, _} = target}, {caller, _tag}, state)
       when node(caller) == node(),
       do: resume_stopped_request(state, target)

  defp session_call({:continue_stopped, _target}, _from, state),
    do: {:reply, {:error, :not_driver}, state}

  defp session_call(
         {:continue_stopped_as, {_, _} = authority, {_, _} = target},
         {caller, _tag},
         state
       )
       when node(caller) == node() do
    if SubscriberLifecycle.question_driver?(state.subscriber_lifecycle, authority),
      do: resume_stopped_request(state, target),
      else: {:reply, {:error, :not_driver}, state}
  end

  defp session_call({:continue_stopped_as, _authority, _target}, _from, state),
    do: {:reply, {:error, :not_driver}, state}

  defp session_call({:send_follow_up, content}, _from, state) do
    handle_prompt(prompt_input(content), :follow_up, state)
  end

  defp session_call(:recall_queues, _from, state) do
    if Persistence.enabled?(state.persistence) do
      {:reply, {:error, :saved_draft_required}, state}
    else
      {queues, execution} = TurnExecution.recall_queues(state.turn_execution)
      {:reply, queues, broadcast(%{state | turn_execution: execution}, :queues_recalled)}
    end
  end

  defp session_call(
         {:recall_volatile_as, {_driver, _receipt} = authority, conversation, recall_ref},
         {caller, _tag},
         state
       )
       when node(caller) == node() and is_reference(conversation) and is_reference(recall_ref) do
    cond do
      not SubscriberLifecycle.question_driver?(state.subscriber_lifecycle, authority) ->
        {:reply, {:error, :not_driver}, state}

      Persistence.enabled?(state.persistence) ->
        {:reply, {:error, :saved_draft_required}, state}

      state.connection.conversation != conversation ->
        {:reply, {:error, :stale_target}, state}

      true ->
        do_recall_volatile_as(state, authority, conversation, recall_ref)
    end
  end

  defp session_call(
         {:recall_volatile_as, _authority, _conversation, _recall_ref},
         _from,
         state
       ),
       do: {:reply, {:error, :not_driver}, state}

  defp session_call(
         {:ack_volatile_recall_as, {_driver, _receipt} = authority, conversation, recall_ref},
         {caller, _tag},
         state
       )
       when node(caller) == node() and is_reference(conversation) and is_reference(recall_ref) do
    cond do
      not SubscriberLifecycle.question_driver?(state.subscriber_lifecycle, authority) ->
        {:reply, {:error, :not_driver}, state}

      state.connection.conversation != conversation ->
        {:reply, {:error, :stale_target}, state}

      true ->
        {:reply, :ok, settle_volatile_recall(state, recall_ref, conversation)}
    end
  end

  defp session_call(
         {:ack_volatile_recall_as, _authority, _conversation, _recall_ref},
         _from,
         state
       ),
       do: {:reply, {:error, :not_driver}, state}

  defp session_call(:clear_queues, _from, state) do
    candidate = %{state | turn_execution: TurnExecution.clear_queues(state.turn_execution)}

    case commit_effect_snapshot(state, candidate) do
      {:ok, committed} -> {:reply, :ok, broadcast(committed, :queues_recalled)}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp session_call(:get_queued_messages, _from, state) do
    {:reply, TurnExecution.queues(state.turn_execution), state}
  end

  defp session_call({:set_boundary, path, start_line, end_line}, _from, state) do
    case TurnExecution.set_boundary(state.turn_execution, path, start_line, end_line) do
      {:ok, execution} -> {:reply, :ok, revise_tool_policy(state, execution)}
      {:error, _message} = error -> {:reply, error, state}
    end
  end

  defp session_call({:clear_boundary, path}, _from, state) do
    execution = TurnExecution.clear_boundary(state.turn_execution, path)
    {:reply, :ok, revise_tool_policy(state, execution)}
  end

  defp session_call(:clear_all_boundaries, _from, state) do
    execution = TurnExecution.clear_boundaries(state.turn_execution)
    {:reply, :ok, revise_tool_policy(state, execution)}
  end

  defp session_call({:boundary_for, path}, _from, state) do
    {:reply, TurnExecution.boundary(state.turn_execution, path), state}
  end

  defp session_call(:abort, _from, %{provider: provider} = state)
       when ProviderLifecycle.is_detached(provider) do
    if is_nil(state.compaction), do: confirm_abort(state), else: confirm_abort(abort_turn(state))
  end

  defp session_call(:abort, _from, state) do
    if abortable_turn?(state), do: confirm_abort(abort_turn(state)), else: confirm_abort(state)
  end

  defp session_call(:new_session, _from, state) do
    session_id = generate_session_id()

    case reserve_session_identity(state, session_id) do
      {:ok, reservation} ->
        case commit_session_identity(state, reservation) do
          :ok ->
            {:reply, :ok, reset_new_session(state, session_id)}

          {:error, reason} ->
            abort_session_identity(state, reservation)
            {:reply, {:error, {:session_identity_commit_failed, reason}}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp session_call({:clear_mcp_session, expected_session_id}, _from, state) do
    cond do
      state.session_id != expected_session_id ->
        {:reply, {:error, :session_id_changed}, state}

      blocked_effect_state?(state) ->
        {:reply, {:error, :effect_reconciliation_required}, state}

      provider_turn_fenced?(state) ->
        {:reply, {:error, :provider_turn_unconfirmed}, state}

      TurnExecution.active?(state.turn_execution) or not is_nil(state.admission) or
        not is_nil(state.compaction) or not is_nil(state.continuation.active_request) ->
        {:reply, {:error, :session_busy}, state}

      true ->
        clear_mcp_session_history(state)
    end
  end

  defp session_call(:session_id, _from, state) do
    {:reply, state.session_id, state}
  end

  defp session_call(:active?, _from, state) do
    {:reply, TurnExecution.active?(state.turn_execution), state}
  end

  defp session_call({:admit_job, _spec}, _from, %{job_owner: nil} = state),
    do: {:reply, {:error, :no_job_owner}, state}

  defp session_call({:admit_job, spec}, {caller, _tag}, state) do
    case JobLedger.admit(state.job_ledger, spec, state.job_epoch, DateTime.utc_now()) do
      {:ok, record, ledger} ->
        # The caller's exit cancels the job until a background job starts or a foreground job ends.
        admissions = Map.put(state.job_admissions, Process.monitor(caller), record.id)

        {:reply, {:ok, record, state.job_owner},
         %{state | job_ledger: ledger, job_admissions: admissions}
         |> schedule_save()
         |> publish_jobs()}

      {:error, _limit} = error ->
        {:reply, error, state}
    end
  end

  defp session_call({:job_live_output, job_id}, _from, state) do
    case {JobLedger.fetch(state.job_ledger, job_id), state.job_owner} do
      {{:ok, %JobRecord{status: :running}}, owner} when is_pid(owner) ->
        {:reply, owner_call(fn -> JobOwner.output(owner, job_id) end), state}

      _ended_or_unknown ->
        {:reply, {:error, :job_not_found}, state}
    end
  end

  defp session_call({:send_job_input, job_id, data, close?}, _from, state) do
    case {JobLedger.fetch(state.job_ledger, job_id), state.job_owner} do
      {{:ok, %JobRecord{status: :running}}, owner} when is_pid(owner) ->
        {:reply, owner_call(fn -> JobOwner.send_input(owner, job_id, data, close?) end), state}

      {{:ok, %JobRecord{}}, _owner} ->
        {:reply, {:error, :already_terminal}, state}

      {{:error, :job_not_found} = error, _owner} ->
        {:reply, error, state}
    end
  end

  defp session_call({:job, job_id}, _from, state),
    do: {:reply, JobLedger.fetch(state.job_ledger, job_id), state}

  defp session_call(:jobs, _from, state), do: {:reply, JobLedger.list(state.job_ledger), state}

  defp session_call(
         {:child_tool, %Invocation{} = invocation, operation},
         {worker, _} = from,
         state
       ) do
    with :ok <- live_admitted_invocation(state, invocation, worker),
         {:ok, request} <- child_tool_request(invocation, operation) do
      session_call(request, from, state)
    else
      {:error, :stale_invocation} = error -> {:reply, error, state}
    end
  end

  defp session_call({:spawn_children, _context, _tasks}, _from, state)
       when state.background_subagent,
       do: {:reply, {:error, :child_cannot_spawn}, state}

  defp session_call({:spawn_children, context, tasks}, _from, state) do
    case Children.spawn(state.children, context, tasks, DateTime.utc_now()) do
      {:ok, records, children} ->
        {:reply, {:ok, records}, publish_child_activity(state, children)}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  defp session_call(:children, _from, state), do: {:reply, Children.list(state.children), state}

  defp session_call({:child, id}, _from, state),
    do: {:reply, Children.fetch(state.children, id), state}

  defp session_call({:await_children, ids, timeout_ms}, from, state) do
    case Children.await(state.children, from, ids, timeout_ms) do
      {:reply, reply, children} -> {:reply, reply, %{state | children: children}}
      {:noreply, children} -> {:noreply, %{state | children: children}}
    end
  end

  defp session_call({:message_child, id, text}, _from, state) do
    case Children.message(state.children, id, text, DateTime.utc_now()) do
      {:ok, children} -> {:reply, :ok, publish_child_activity(state, children)}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp session_call({:stop_child, id}, _from, state) do
    case Children.stop(state.children, id, DateTime.utc_now()) do
      {:ok, children} ->
        {:reply, :ok, state |> publish_child_activity(children) |> wake_for_job_notices()}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  defp session_call({:cancel_job, job_id}, _from, state) do
    case JobLedger.fetch(state.job_ledger, job_id) do
      {:ok, %JobRecord{status: :running}} -> {:reply, cancel_owned_job(state, job_id), state}
      {:ok, %JobRecord{}} -> {:reply, {:error, :already_terminal}, state}
      {:error, :job_not_found} = error -> {:reply, error, state}
    end
  end

  defp session_call({:cancel_job, session_id, job_id, epoch}, _from, state) do
    if state.session_id != session_id do
      {:reply, {:error, :stale_session}, state}
    else
      case JobLedger.fetch(state.job_ledger, job_id) do
        {:ok, %JobRecord{epoch: ^epoch, status: :running}} ->
          {:reply, cancel_owned_job(state, job_id), state}

        {:ok, %JobRecord{epoch: ^epoch}} ->
          {:reply, {:error, :already_terminal}, state}

        {:ok, %JobRecord{}} ->
          {:reply, {:error, :stale_job}, state}

        {:error, :job_not_found} = error ->
          {:reply, error, state}
      end
    end
  end

  defp session_call(:enter_plan, _from, state) do
    {:reply, :ok, enter_plan_mode(state)}
  end

  defp session_call(:enter_exec, _from, state) do
    {:reply, :ok, maybe_enter_exec_mode(state)}
  end

  defp session_call({:load_session, _id, origin_id}, _from, state)
       when is_binary(origin_id) and origin_id != state.session_id,
       do: {:reply, {:error, :stale_session}, state}

  defp session_call({:load_session, session_id, _origin_id}, from, state) do
    case SessionStore.load_recoverable(
           session_id,
           state.session_store_dir,
           artifact_store_opts(state)
         ) do
      {:ok, :draft_only} -> restore_draft_only_session(state, session_id)
      {:ok, data} -> begin_loaded_session_restore(state, data, from)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp session_call({:import_legacy_session, _id, origin_id}, _from, state)
       when is_binary(origin_id) and origin_id != state.session_id,
       do: {:reply, {:error, :stale_session}, state}

  defp session_call({:import_legacy_session, session_id, _origin_id}, from, state) do
    case copy_legacy_session(state, session_id) do
      {:ok, data} -> begin_loaded_session_restore(state, data, from)
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp session_call(
         {:copy_legacy_session, id, origin},
         {caller, _},
         %{session_id: origin} = state
       )
       when node(caller) == node() and is_binary(id) and is_binary(origin) do
    result =
      case copy_legacy_session(state, id) do
        {:ok, data} -> {:ok, data.id}
        {:error, _reason} = error -> error
      end

    {:reply, result, state}
  end

  defp session_call({:copy_legacy_session, _id, _origin}, _from, state),
    do: {:reply, {:error, :stale_session}, state}

  defp session_call(:status, _from, state) do
    {:reply, TurnExecution.status(state.turn_execution), state}
  end

  defp session_call(:subagent_context, _from, state) do
    {:reply, build_subagent_context(state), state}
  end

  defp session_call(:local_child_context, _from, state) do
    sandbox = [
      options_server: state.tool_authority.options,
      sandbox_backend: state.sandbox_backend,
      protected_path_opts: state.tool_authority.protected_path_opts
    ]

    {:reply, {build_subagent_context(state), sandbox}, state}
  end

  defp session_call(:consent_store, _from, state) do
    {:reply, state.tool_authority.consent_store, state}
  end

  defp session_call(:messages, _from, state) do
    {:reply, Transcript.messages(state.transcript), state}
  end

  defp session_call(:messages_with_ids, _from, state) do
    {:reply, Transcript.messages_with_ids(state.transcript), state}
  end

  defp session_call({:transcript_since, cursor}, _from, state) do
    {:reply, Transcript.since(state.transcript, cursor), state}
  end

  defp session_call({:editor_transcript, cursor}, _from, state) do
    {:reply, editor_arrival_transcript(state, cursor), state}
  end

  defp session_call({:editor_arrival, cursor, subscriber, arrival}, _from, state)
       when is_pid(subscriber) and node(subscriber) == node() and is_reference(arrival) do
    case SubscriberLifecycle.role(state.subscriber_lifecycle, subscriber) do
      nil ->
        {:reply, {:error, :unsubscribed}, state}

      _role ->
        snapshot = editor_snapshot_from_state(state)
        transcript = editor_arrival_transcript(state, cursor)

        send(
          subscriber,
          {:agent_event, self(), {:editor_arrival_ready, arrival, {snapshot, transcript}}}
        )

        {:reply, :forwarded, state}
    end
  end

  defp session_call({:retained_output_store, target, id, reference}, _from, state) do
    result =
      with :ok <- validate_connection_target(state, target),
           {:ok, ^reference} <- Transcript.retained_output(state.transcript, id, reference),
           do: ensure_artifact_store(state)

    {:reply, result, state}
  end

  defp session_call({:job_output_store, session_id, job_id, epoch, reference}, _from, state) do
    result =
      if state.session_id != session_id do
        {:error, :stale_target}
      else
        case JobLedger.fetch(state.job_ledger, job_id) do
          {:ok, %JobRecord{epoch: ^epoch, output_ref: ^reference}} ->
            ensure_artifact_store(state)

          {:ok, %JobRecord{}} ->
            {:error, :output_changed}

          {:error, :job_not_found} ->
            {:error, :output_unavailable}
        end
      end

    {:reply, result, state}
  end

  defp session_call({:checklist_output_store, target, item_id, reference}, _from, state) do
    result =
      with :ok <- validate_connection_target(state, target),
           {:ok, %MingaAgent.TodoItem{result_ref: ^reference}} <-
             Checklist.fetch(state.checklist, item_id) do
        ensure_artifact_store(state)
      else
        {:ok, %MingaAgent.TodoItem{}} -> {:error, :output_changed}
        {:error, :not_found} -> {:error, :output_unavailable}
        {:error, _reason} = error -> error
      end

    {:reply, result, state}
  end

  defp session_call({:cumulative_file_change, target, path}, _from, state) do
    result =
      with :ok <- validate_connection_target(state, target),
           {:ok, before_side, after_side} <- FileChange.cumulative_sides(state.file_changes, path),
           {:ok, store} <- ensure_artifact_store(state) do
        {:ok, store, before_side, after_side}
      end

    {:reply, result, state}
  end

  defp session_call({:changed_file_counts, target}, _from, state) do
    case validate_connection_target(state, target) do
      :ok -> {:reply, {:ok, FileChange.changed_file_counts(state.file_changes)}, state}
      {:error, :stale_target} = error -> {:reply, error, state}
    end
  end

  defp session_call(
         {:transcript_history_before, %ConnectionTarget{} = target, anchor, limit},
         _from,
         state
       ) do
    case validate_connection_target(state, target) do
      :ok ->
        cursor = Transcript.cursor(state.transcript)
        {:reply, Transcript.history_before(state.transcript, cursor, anchor, limit), state}

      {:error, :stale_target} = error ->
        {:reply, error, state}
    end
  end

  defp session_call({:transcript_history_before, cursor, anchor, limit}, _from, state) do
    {:reply, Transcript.history_before(state.transcript, cursor, anchor, limit), state}
  end

  defp session_call(:usage, _from, state) do
    {:reply, Transcript.usage(state.transcript), state}
  end

  defp session_call(:pinned_ids, _from, state) do
    {:reply, Transcript.pinned_ids(state.transcript), state}
  end

  defp session_call({:toggle_pin, message_id}, _from, state) do
    {:reply, :ok, do_toggle_pin(state, message_id)}
  end

  defp session_call(:get_provider, _from, state) do
    {:reply, ProviderLifecycle.pid(state.provider), state}
  end

  defp session_call(:persist?, _from, state) do
    {:reply, Persistence.enabled?(state.persistence), state}
  end

  defp session_call(:hooks_enabled?, _from, state) do
    {:reply, state.hooks_enabled?, state}
  end

  defp session_call(:editor_snapshot, _from, state) do
    {:reply, editor_snapshot_from_state(state), state}
  end

  defp session_call({:begin_connection, _, {:gateway_token, _}, _, _}, {caller, _}, state)
       when node(caller) != node(),
       do: {:reply, {:error, :local_credentials_only}, state}

  defp session_call({:begin_connection, target, method, owner, notify}, _from, state) do
    begin_connection_workflow(state, target, method, owner, notify)
  end

  defp session_call({:register_connection_worker, target, ref, worker}, {caller, _}, state) do
    register_connection_worker_workflow(state, target, ref, worker, caller)
  end

  defp session_call({:cancel_connection, target, ref}, {caller, _}, state) do
    cancel_connection_workflow(state, target, ref, caller)
  end

  defp session_call({:commit_api_key, target, ref, provider, secret}, {caller, _}, state) do
    commit_api_key_workflow(state, target, ref, provider, secret, caller)
  end

  defp session_call(
         {:commit_gateway_token, target, ref, %ModelGateway{} = gateway, ids, secret},
         {caller, _},
         state
       ) do
    commit_gateway_token_workflow(state, target, ref, gateway, ids, secret, caller)
  end

  defp session_call({:commit_oauth, target, ref, secret}, {caller, _}, state) do
    commit_oauth_workflow(state, target, ref, secret, caller)
  end

  defp session_call({:retry_connection, target}, _from, state) do
    retry_connection_workflow(state, target)
  end

  defp session_call(:artifact_store, _from, state) do
    {:reply, ensure_artifact_store(state), state}
  end

  defp session_call({:rename_conversation, target, title}, {caller, _tag}, state)
       when node(caller) == node() do
    case rename_saved_conversation(state, target, title) do
      # The tasks drawer shows the new name.
      {:ok, title} ->
        {:reply, {:ok, title}, broadcast(%{state | custom_title: title}, {:title_changed, title})}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  defp session_call({:rename_conversation, _target, _title}, _from, state),
    do: {:reply, {:error, :unsupported_session}, state}

  defp session_call({:set_archived, target, archived?}, {caller, _tag}, state)
       when node(caller) == node() and is_boolean(archived?) do
    case set_saved_archive_status(state, target, archived?) do
      :ok -> {:reply, :ok, %{state | archived?: archived?}}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp session_call({:set_archived, _target, _archived?}, _from, state),
    do: {:reply, {:error, :unsupported_session}, state}

  defp session_call({:toggle_archived, target}, {caller, _tag}, state)
       when node(caller) == node() do
    next = not state.archived?

    case set_saved_archive_status(state, target, next) do
      :ok -> {:reply, {:ok, next}, %{state | archived?: next}}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp session_call({:toggle_archived, _target}, _from, state),
    do: {:reply, {:error, :unsupported_session}, state}

  defp session_call({:delete_conversation, target}, {caller, _tag}, state)
       when node(caller) == node() do
    case delete_saved_conversation(state, target) do
      :ok ->
        {:stop, :normal, :ok, cancel_save_timer(state)}

      {:unlinked, _artifact_error} ->
        {:stop, {:shutdown, :conversation_deleted}, :ok, cancel_save_timer(state)}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  defp session_call({:delete_conversation, _target}, _from, state),
    do: {:reply, {:error, :unsupported_session}, state}

  defp session_call(:metadata, _from, state) do
    messages = Transcript.messages(state.transcript)
    first_prompt = first_user_prompt(messages)

    title = state.custom_title || default_title_from_messages(messages)

    meta = %SessionMetadata{
      id: state.session_id,
      title: title,
      archived?: state.archived?,
      model_name: state.provider.model_name,
      provider_name: state.provider.provider_name,
      provider_id: saved_provider_id(state),
      created_at: state.created_at,
      last_message_at: Transcript.last_changed_at(state.transcript),
      message_count: length(messages),
      turn_count: SessionMetadata.turn_count(messages),
      first_prompt: first_prompt,
      cost: Transcript.usage(state.transcript).cost,
      status: TurnExecution.status(state.turn_execution),
      workdir: state.workdir,
      active_request_id: active_turn_request_id(state)
    }

    {:reply, meta, state}
  end

  defp session_call(:source_project_root, _from, state) do
    root = if state.working_folder, do: MingaAgent.WorkingFolder.root(state.working_folder)
    {:reply, root, state}
  end

  defp session_call(:working_folder, _from, state) do
    folder = state.working_folder || Keyword.get(state.provider.opts, :working_folder)
    {:reply, folder, state}
  end

  defp session_call(:move_eligibility_fence, _from, state) do
    {:reply, current_move_fence(state), state}
  end

  defp session_call(:move_commit_seq, _from, state) do
    {:reply, state.move_commit_seq, state}
  end

  defp session_call(:working_folder_snapshot, _from, state) do
    folder = state.working_folder || Keyword.get(state.provider.opts, :working_folder)
    {:reply, {folder, state.move_commit_seq}, state}
  end

  defp session_call({:working_folder_snapshot, commit_token}, _from, state) do
    folder = state.working_folder || Keyword.get(state.provider.opts, :working_folder)
    token_receipt = Map.get(state.move_commit_receipts, commit_token, :not_committed)
    {:reply, {folder, state.move_commit_seq, token_receipt}, state}
  end

  defp session_call({:change_working_folder, new_folder}, _from, state) do
    change_working_folder_workflow(state, new_folder, nil, nil, nil, {false, nil}, [])
  end

  defp session_call({:change_working_folder, new_folder, expected_fence}, _from, state) do
    change_working_folder_workflow(state, new_folder, expected_fence, nil, nil, {false, nil}, [])
  end

  defp session_call(
         {:change_working_folder, new_folder, expected_fence, deadline_ms},
         _from,
         state
       ) do
    change_working_folder_workflow(
      state,
      new_folder,
      expected_fence,
      deadline_ms,
      nil,
      {false, nil},
      []
    )
  end

  defp session_call(
         {:change_working_folder, new_folder, expected_fence, deadline_ms, before_commit},
         _from,
         state
       ) do
    change_working_folder_workflow(
      state,
      new_folder,
      expected_fence,
      deadline_ms,
      before_commit,
      {false, nil},
      []
    )
  end

  defp session_call(
         {:change_working_folder, new_folder, expected_fence, deadline_ms, before_commit,
          :receipt},
         _from,
         state
       ) do
    change_working_folder_workflow(
      state,
      new_folder,
      expected_fence,
      deadline_ms,
      before_commit,
      {true, nil},
      []
    )
  end

  defp session_call(
         {:change_working_folder, new_folder, expected_fence, deadline_ms, before_commit,
          {:receipt, commit_token}},
         _from,
         state
       ) do
    change_working_folder_workflow(
      state,
      new_folder,
      expected_fence,
      deadline_ms,
      before_commit,
      {true, commit_token},
      []
    )
  end

  defp session_call(
         {:change_working_folder_bound, new_folder, expected_fence, deadline_ms, before_commit,
          receipt_arg, binding_opts},
         _from,
         state
       ) do
    receipt_spec =
      case receipt_arg do
        {:receipt, commit_token} -> {true, commit_token}
        :receipt -> {true, nil}
        nil -> {false, nil}
      end

    change_working_folder_workflow(
      state,
      new_folder,
      expected_fence,
      deadline_ms,
      before_commit,
      receipt_spec,
      binding_opts
    )
  end

  defp session_call({:refresh_working_folder_prefix, expected_folder}, _from, state) do
    refresh_working_folder_prefix_workflow(state, expected_folder)
  end

  defp session_call({:respond_to_approval_as, client_pid, target, decision}, _from, state) do
    if driver_allowed?(state, client_pid) do
      handle_approval_response(target, decision, state)
    else
      {:reply, {:error, :not_driver}, state}
    end
  end

  defp session_call({:respond_to_approval, target, decision}, _from, state) do
    handle_approval_response(target, decision, state)
  end

  defp session_call(:pending_question, _from, state) do
    {:reply, public_question(state.turn_execution), state}
  end

  defp session_call({:respond_to_question_as, authority, target, response}, _from, state) do
    if SubscriberLifecycle.question_driver?(state.subscriber_lifecycle, authority) do
      respond_to_question(state, target, response)
    else
      {:reply, {:error, :not_driver}, state}
    end
  end

  # Trust for the whole shell tool is bound to the sandbox settings like every other shell grant.
  defp session_call({:set_tool_trust, "shell", scope}, _from, state)
       when scope in [:session, :turn] do
    execution =
      TurnExecution.put_bound_trust(
        state.turn_execution,
        "shell",
        scope,
        policy_generation(state)
      )

    {:reply, :ok, revise_tool_policy(state, execution)}
  end

  defp session_call({:set_tool_trust, "move_to_project", scope}, _from, state)
       when scope in [:session, :turn] do
    {:reply, :ok, state}
  end

  defp session_call({:set_tool_trust, name, scope}, _from, state)
       when is_binary(name) and scope in [:session, :turn] do
    execution = TurnExecution.put_trust(state.turn_execution, name, scope)
    {:reply, :ok, revise_tool_policy(state, execution)}
  end

  defp session_call({:set_tool_trust, _name, _scope}, _from, state) do
    {:reply, {:error, :invalid_scope}, state}
  end

  defp session_call(:restart_provider, _from, state) do
    restart_provider_workflow(state)
  end

  defp session_call({:revoke_tool_trust, :all}, _from, state) do
    execution = TurnExecution.revoke_trust(state.turn_execution, :all)
    {:reply, :ok, revise_tool_policy(state, execution)}
  end

  defp session_call({:revoke_tool_trust, name}, _from, state) do
    execution = TurnExecution.revoke_trust(state.turn_execution, name)
    {:reply, :ok, revise_tool_policy(state, execution)}
  end

  defp session_call(:list_tool_trust, _from, state) do
    {:reply, TurnExecution.trust_levels(state.turn_execution), state}
  end

  defp session_call({:subscribe, pid, opts}, _from, state) do
    role = Keyword.get(opts, :role, SubscriberLifecycle.default_role(state.subscriber_lifecycle))

    case reply_to_subscribe(state, pid, role, Keyword.get(opts, :questions?, false) == true) do
      # A driver that answers questions changes the prefix, so it is counted again for it.
      {:reply, {:ok, _attachment}, subscribed} -> {:reply, :ok, warm_native_prefix(subscribed)}
      {:reply, {:error, _reason}, _state} = error -> error
    end
  end

  defp session_call({:subscriber_role, pid}, _from, state) do
    {:reply, SubscriberLifecycle.role(state.subscriber_lifecycle, pid), state}
  end

  defp session_call({:claim_driver, pid}, _from, state) do
    reply_to_claim_driver(state, pid)
  end

  defp session_call({:unsubscribe, pid}, _from, state) do
    {:reply, :ok, detach_subscriber(state, pid, :detached)}
  end

  defp session_call({:broker_attach, pid, role, questions?}, _from, state) do
    mode = if questions?, do: :remote, else: false
    reply_to_subscribe(state, pid, role, mode)
  end

  defp session_call({:broker_reserve_editor, endpoint}, _from, state) do
    reservation = make_ref()
    monitor = Process.monitor(endpoint)

    case SubscriberLifecycle.reserve_editor(
           state.subscriber_lifecycle,
           endpoint,
           reservation,
           monitor
         ) do
      {:ok, lifecycle} ->
        {:reply, {:ok, reservation},
         maybe_schedule_idle_gc(%{state | subscriber_lifecycle: lifecycle})}

      {:error, :already_attached} = error ->
        Process.demonitor(monitor, [:flush])
        {:reply, error, state}
    end
  end

  defp session_call({:broker_commit_editor, endpoint, reservation}, _from, state) do
    commit_editor_attachment(state, endpoint, reservation)
  end

  defp session_call({:broker_retire_editor, endpoint, reservation}, _from, state) do
    lifecycle = state.subscriber_lifecycle

    if SubscriberLifecycle.role(lifecycle, endpoint) == nil do
      case SubscriberLifecycle.take_editor_reservation(lifecycle, endpoint, reservation) do
        {:ok, detached, monitor} ->
          Process.demonitor(monitor, [:flush])
          {:reply, :ok, maybe_schedule_idle_gc(%{state | subscriber_lifecycle: detached})}

        :absent ->
          {:reply, :ok, state}

        :stale ->
          {:reply, {:error, :stale_attachment}, state}
      end
    else
      {:reply, {:error, :not_driver}, state}
    end
  end

  defp session_call({:rollback_broker_attach, pid, ref}, _from, state) do
    Process.demonitor(ref, [:flush])
    {:reply, :ok, handle_subscriber_down(state, pid, ref, :attach_failed)}
  end

  defp session_call({:broker_detach, authority}, _from, state) do
    case SubscriberLifecycle.authorize_broker_detach(state.subscriber_lifecycle, authority) do
      {:ok, pid} -> {:reply, :ok, detach_subscriber(state, pid, :detached)}
      {:error, :not_driver} = error -> {:reply, error, state}
    end
  end

  defp session_call(:context_usage, _from, state),
    do: {:reply, context_usage_report(state, []), state}

  defp session_call({:context_usage, opts}, _from, state) when is_list(opts),
    do: {:reply, context_usage_report(state, opts), state}

  defp session_call(:usage_summary, _from, state),
    do: {:reply, build_usage_summary(state, []), state}

  defp session_call({:usage_summary, opts}, _from, state) when is_list(opts),
    do: {:reply, build_usage_summary(state, opts), state}

  defp session_call({:compact, focus}, from, state), do: request_compaction(state, focus, from)

  defp session_call({:compact, focus, :start}, _from, state),
    do: request_compaction(state, focus, nil)

  defp session_call(:continue, _from, %{route_rollback_failure: failure} = state)
       when failure != nil do
    {:reply, {:error, {:provider_route_restore_failed, failure}}, state}
  end

  defp session_call(:continue, _from, %{provider: provider} = state)
       when ProviderLifecycle.is_detached(provider) do
    {:reply, {:error, "No active provider"}, state}
  end

  defp session_call(:continue, _from, %{working_folder: {:unavailable, _reason}} = state) do
    if MingaAgent.WorkingFolder.read_only?(state.working_folder),
      do: decline_read_only(state),
      else: continue_turn(state)
  end

  defp session_call(:continue, _from, state), do: continue_turn(state)

  defp session_call({:retry_send_error, offer, message_id}, _from, state),
    do: do_retry_send_error(state, offer, message_id)

  defp session_call(
         {:activate_skill, _name},
         _from,
         %{provider: provider} = state
       )
       when ProviderLifecycle.is_detached(provider) do
    {:reply, {:error, "No active provider"}, state}
  end

  defp session_call({:activate_skill, name}, _from, state) do
    case refresh_continuation_prefix(state, {:activate, name}) do
      {:ok, updated, result} -> {:reply, result, updated}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp session_call(
         {:deactivate_skill, _name},
         _from,
         %{provider: provider} = state
       )
       when ProviderLifecycle.is_detached(provider) do
    {:reply, {:error, "No active provider"}, state}
  end

  defp session_call({:deactivate_skill, name}, _from, state) do
    case refresh_continuation_prefix(state, {:deactivate, name}) do
      {:ok, updated, result} -> {:reply, result, updated}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp session_call(
         :list_skills,
         _from,
         %{provider: provider} = state
       )
       when ProviderLifecycle.is_detached(provider) do
    {:reply, {:error, "No active provider"}, state}
  end

  defp session_call(
         :list_skills,
         _from,
         %{provider: %{module: MingaAgent.Providers.Native}} = state
       ) do
    result = GenServer.call(ProviderLifecycle.pid(state.provider), :list_skills)

    result =
      case result do
        {:ok, available, active} -> {:ok, available, selected_skill_names(state, active)}
        error -> error
      end

    {:reply, result, state}
  end

  defp session_call(:list_skills, _from, state) do
    {:reply, {:ok, [], []}, state}
  end

  defp session_call(:model_selection, _from, state) do
    {:reply, state.model_selection, state}
  end

  defp session_call(:model_discovery_context, _from, %{model_discovery_opts: opts} = state)
       when is_list(opts) do
    {:reply, {:native, self(), state.model_selection, opts}, state}
  end

  defp session_call(:model_discovery_context, _from, state), do: {:reply, :local, state}

  defp session_call(:inference_route_context, _from, state)
       when state.provider.module == MingaAgent.Providers.Native do
    credential_opts = connection_credential_opts(state)

    case GenServer.whereis(route_registry(state)) do
      pid when is_pid(pid) -> {:reply, {:ok, pid, credential_opts}, state}
      nil -> {:reply, {:error, :unsupported}, state}
    end
  end

  defp session_call(:inference_route_context, _from, state),
    do: {:reply, {:error, :unsupported}, state}

  defp session_call(:get_available_models, _from, state)
       when state.provider.module == MingaAgent.Providers.Native do
    {:reply, {:ok, discovered_model_candidates(state, :list)}, state}
  end

  defp session_call(
         :get_available_models,
         _from,
         %{provider: provider} = state
       )
       when ProviderLifecycle.is_detached(provider) do
    {:reply, {:error, :provider_not_ready}, state}
  end

  defp session_call(:get_available_models, _from, state) do
    result = state.provider.module.get_available_models(ProviderLifecycle.pid(state.provider))
    {:reply, result, state}
  end

  defp session_call(
         :get_commands,
         _from,
         %{provider: provider} = state
       )
       when ProviderLifecycle.is_detached(provider) do
    {:reply, {:error, :provider_not_ready}, state}
  end

  defp session_call(:get_commands, _from, state) do
    result = state.provider.module.get_commands(ProviderLifecycle.pid(state.provider))
    {:reply, result, state}
  end

  defp session_call({:set_thinking_level, level}, _from, state),
    do: handle_set_thinking_level_request(state, level)

  defp session_call(:cycle_thinking_level, _from, state),
    do: handle_cycle_thinking_level_request(state)

  defp session_call(
         :cycle_model,
         _from,
         %{provider: %{module: MingaAgent.Providers.Native}} = state
       ) do
    if blocked_effect_state?(state),
      do: {:reply, {:error, :effect_reconciliation_required}, state},
      else: apply_cycle_model(state)
  end

  defp session_call(
         :cycle_model,
         _from,
         %{provider: provider} = state
       )
       when ProviderLifecycle.is_detached(provider) do
    {:reply, {:error, :provider_not_ready}, state}
  end

  defp session_call(:cycle_model, _from, state) do
    result =
      dispatch_optional(state.provider.module, :cycle_model, [
        ProviderLifecycle.pid(state.provider)
      ])

    {:reply, result, state}
  end

  defp session_call({:set_model, intent}, {caller, _tag}, state) do
    set_model_workflow(state, intent, caller)
  end

  defp session_call({:set_model_for_target, target, intent}, {caller, _tag}, state) do
    case validate_connection_target(state, target) do
      :ok -> set_model_workflow(state, intent, caller)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # The chosen level holds only for this switch (`with_switch_thinking_level/2`).
  defp session_call({:set_model_for_target, target, intent, level}, {caller, _tag}, state)
       when is_binary(level) do
    case validate_connection_target(state, target) do
      :ok ->
        {:reply, reply, switched} =
          set_model_workflow(%{state | switch_level: level}, intent, caller)

        if reply == :ok, do: remember_thinking_default(switched, next_model_selection(switched))
        {:reply, reply, %{switched | switch_level: nil}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp session_call({:set_provider, provider_id}, _from, state) do
    set_provider_workflow(state, provider_id, [])
  end

  defp session_call({:set_provider, provider_id, opts}, _from, state) do
    set_provider_workflow(state, provider_id, opts)
  end

  defp session_call({:set_provider_for_target, target, provider_id}, _from, state) do
    case validate_connection_target(state, target) do
      :ok -> set_provider_workflow(state, provider_id, [])
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp session_call({:set_provider_for_target, target, provider_id, opts}, _from, state) do
    case validate_connection_target(state, target) do
      :ok -> set_provider_workflow(state, provider_id, opts)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp session_call(
         {:finish_apple_model_selection, ref, readiness},
         {caller, _tag},
         %{apple_selection_probe: {ref, caller, target, intent}} = state
       ) do
    state = %{state | apple_selection_probe: nil}

    case validate_connection_target(state, target) do
      :ok -> finish_apple_model_selection(state, intent, readiness)
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp session_call({:finish_apple_model_selection, _ref, _readiness}, _from, state),
    do: {:reply, {:error, :stale_target}, state}

  defp session_call({:toggle_tool_collapse, message_id}, _from, state) do
    {:reply, :ok, do_toggle_tool_collapse(state, message_id)}
  end

  defp session_call(:toggle_all_tool_collapses, _from, state) do
    {:reply, :ok, do_toggle_all_tool_collapses(state)}
  end

  defp session_call({:branch_at, turn_index, opts}, _from, state),
    do: navigate_branch(state, {:turn, turn_index}, opts)

  defp session_call({:branch_leaving, target}, _from, state) do
    reply =
      with {:ok, abandoned} <- abandoned_messages(state, target) do
        case BranchSummary.prepare(abandoned, context_window(state)) do
          {:ok, preparation} -> {:ok, length(preparation.messages)}
          {:error, :nothing_to_summarize} -> {:ok, 0}
        end
      end

    {:reply, reply, state}
  end

  defp session_call({:branch_point_for_turn, entry_index, entry_id}, _from, state) do
    raw_entries = Transcript.messages_with_ids(state.transcript)
    entries = Enum.with_index(raw_entries)
    boundaries = MapSet.new(state.continuation.boundaries, & &1.transcript_id)

    reply =
      case resolve_turn_branch_point(entries, boundaries, entry_index, entry_id) do
        {:ok, boundary_index, boundary_id} ->
          {entry_count, last_entry_id} = entry_count_and_last_id(raw_entries)

          expected = %{
            entry_index: entry_index,
            entry_id: entry_id,
            boundary_index: boundary_index,
            boundary_id: boundary_id,
            revision: state.continuation.revision,
            entry_count: entry_count,
            last_entry_id: last_entry_id
          }

          {:ok, boundary_index, expected}

        {:error, _reason} = error ->
          error
      end

    {:reply, reply, state}
  end

  defp session_call(:list_branches, _from, state) do
    {:reply, {:ok, Branch.list(Transcript.branches(state.transcript))}, state}
  end

  defp session_call({:switch_branch, branch_index, opts}, _from, state),
    do: navigate_branch(state, {:branch, branch_index}, opts)

  defp session_call({:begin_native_dispatch, request_id, source}, {worker, _}, state) do
    begin_native_dispatch(state, worker, request_id, source)
  end

  defp session_call(
         {:assess_native_dispatch, %Dispatch{} = attempt, digest,
          %RequestCapacity{} = assessment},
         _from,
         state
       ) do
    assess_native_dispatch(state, attempt, digest, assessment)
  end

  defp session_call({:checkpoint_tool_group, request_id, messages, calls}, _from, state)
       when is_binary(request_id) and is_list(messages) and is_list(calls) do
    checkpoint_tool_group_call(state, request_id, messages, calls)
  end

  defp session_call({:list_provider_help, binding}, _from, state) do
    list_provider_help(state, binding)
  end

  defp session_call({:call_provider_help, binding, request_id, name, args}, from, state) do
    begin_provider_help(state, binding, request_id, name, args, from)
  end

  defp session_call({:start_provider_help, ticket}, {worker, _}, state) do
    start_provider_help(state, ticket, worker)
  end

  defp session_call({:prepare_tool_invocation, %Invocation{} = invocation}, {worker, _}, state) do
    prepare_tool_invocation(state, invocation, worker)
  end

  defp session_call({:start_tool_invocation, %Invocation{} = invocation}, {worker, _}, state) do
    start_tool_invocation(state, invocation, worker)
  end

  defp session_call(
         {:stage_command_help, %Invocation{} = invocation, candidate},
         {worker, _},
         state
       ) do
    with %{generation: generation, freshness: %MingaAgent.CommandHelp.Freshness{}} <- candidate,
         :ok <- authorize_command_help_retention(state, invocation, worker, generation) do
      key = Invocation.key(invocation)

      entries =
        Map.update!(state.tool_authority.invocations, key, &Map.put(&1, :command_help, candidate))

      {:reply, :ok, put_in(state.tool_authority.invocations, entries)}
    else
      _ -> {:reply, {:error, :stale_invocation}, state}
    end
  end

  defp session_call(:tool_worktree, _from, state), do: {:reply, state.tool_worktree, state}

  defp session_call(
         {:select_tool_worktree, %Invocation{name: "set_worktree"} = invocation, path},
         {worker, _},
         state
       )
       when is_binary(path) do
    with :ok <- live_admitted_invocation(state, invocation, worker),
         {:ok, committed} <-
           persist_session_transition(%{state | tool_worktree: {:selected, path}}) do
      committed =
        committed
        |> invalidate_session_worktree_views()
        |> broadcast(
          {:tool_worktree_changed, committed.session_id, effective_working_folder(committed)}
        )

      {:reply, :ok, committed}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp session_call(
         {:move_to_project_invocation, %Invocation{name: "move_to_project"} = invocation, path},
         {worker, _},
         state
       )
       when is_binary(path) do
    with :ok <- live_admitted_invocation(state, invocation, worker),
         :ok <- ensure_movable_folder(state.working_folder),
         {:ok, %MoveBinding{} = binding} <- approved_move_binding(state, invocation, path),
         :ok <- MoveBinding.validate(binding) do
      broadcast(
        state,
        {:move_to_project_requested, state.session_id, binding.canonical_path, binding.create?,
         binding}
      )

      {:reply, {:ok, {:requested, binding.canonical_path, binding.create?}}, state}
    else
      {:error, :move_target_changed} ->
        updated =
          state
          |> append_system_message(
            "Not moved: the approved destination or its creation status changed before execution. Call move_to_project again to ask for approval of the current destination.",
            :info
          )
          |> notify_messages_changed()

        {:reply, {:error, :move_target_changed}, updated}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp session_call({:reset_tool_worktree, request_id, path}, _from, state) do
    case state do
      %{
        continuation: %{active_request: %Request{request_id: ^request_id}},
        tool_worktree: {:selected, ^path}
      } ->
        if live_request_accepted?(state, request_id) and not blocked_effect_state?(state),
          do: commit_reset_tool_worktree(state, path),
          else: {:reply, {:error, :effect_reconciliation_required}, state}

      _changed ->
        {:reply, :ok, state}
    end
  end

  defp session_call(
         {:plan_workspace_edit, %Invocation{} = invocation, paths},
         {worker, _tag},
         state
       ) do
    state = ensure_worktree_views(state)

    case live_admitted_invocation(state, invocation, worker) do
      :ok ->
        case unauthorized_protected_workspace_edit(state, invocation, paths) do
          :ok ->
            id = invocation.call_id
            effects = LiveEffects.plan(Map.get(state.live_effects, id, %LiveEffects{}), paths)
            {:reply, :ok, %{state | live_effects: Map.put(state.live_effects, id, effects)}}

          {:error, _reason} = error ->
            {:reply, error, state}
        end

      {:error, :stale_invocation} = error ->
        {:reply, error, state}
    end
  end

  defp session_call(
         {:register_live_effect, %Invocation{} = invocation, owner, effect},
         {worker, _tag},
         state
       ) do
    case live_admitted_invocation(state, invocation, worker) do
      :ok ->
        id = invocation.call_id

        turn_gate =
          case active_turn_target(state) do
            {session_id, _request_id} = target ->
              CancellationGate.ensure_turn_gate(self(), session_id, target)

            nil ->
              nil
          end

        cursor_turn = state.cursor_turn || EffectAdmission.new_cursor_turn()

        admission =
          EffectAdmission.new(self(), id, owner, effect, cursor_turn, turn_gate, state.session_id)

        effects =
          Map.get(state.live_effects, id, %LiveEffects{})
          |> LiveEffects.seal()
          |> LiveEffects.settle_claimed()

        effects = LiveEffects.open(effects, admission)

        {:reply, {:ok, admission},
         %{
           state
           | live_effects: Map.put(state.live_effects, id, effects),
             cursor_turn: cursor_turn
         }}

      {:error, :stale_invocation} = error ->
        {:reply, error, state}
    end
  end

  defp session_call({:checklist_invocation, %Invocation{} = invocation}, {worker, _}, state) do
    reply_to_checklist_invocation(state, invocation, worker)
  end

  defp session_call({:question_invocation, %Invocation{} = invocation, token}, from, state)
       when is_reference(token) do
    begin_question(state, invocation, from, token)
  end

  defp session_call(
         {:tool_storage_failed, %Invocation{} = invocation, reason},
         {worker, _},
         state
       ) do
    record_tool_storage_failure(state, invocation, worker, reason)
  end

  defp session_call(
         {:admit_tool_effect, request_id, checkpoint_id, tool_call_id, name, args},
         _from,
         state
       )
       when is_binary(request_id) and is_binary(checkpoint_id) and is_binary(tool_call_id) and
              is_binary(name) and is_map(args) do
    with :ok <- authorize_live_request(state, request_id),
         {:ok, continuation} <-
           Continuation.admit_tool_effect(
             state.continuation,
             request_id,
             checkpoint_id,
             tool_call_id,
             name,
             args
           ) do
      admit_tool_effect_capture(
        state,
        %{state | continuation: continuation},
        request_id,
        checkpoint_id,
        tool_call_id,
        name,
        args
      )
    else
      {:error, :effect_reconciliation_required} = error ->
        {:reply, error, state}

      {:error, reason} ->
        {:reply, {:error, {:effect_admission_failed, reason}}, state}
    end
  end

  defp session_call(
         {:complete_tool_effect, request_id, checkpoint_id, tool_call_id, result_message, change,
          counts},
         _from,
         state
       )
       when is_binary(request_id) and is_binary(checkpoint_id) and is_binary(tool_call_id) do
    identity = {request_id, checkpoint_id, tool_call_id}

    with :ok <- authorize_tool_effect_settlement(state, request_id, identity),
         {result_message, help_text} =
           finalize_native_command_help(state, identity, result_message),
         {settled, settled_message} = settle_effect_result(state, tool_call_id, result_message),
         {:ok, changes} <- retain_file_change(settled.file_changes, identity, change),
         {:ok, _outcome, _reason} <- ToolCall.saved_outcome(settled_message.metadata),
         {:ok, continuation} <-
           Continuation.complete_tool_effect(
             settled.continuation,
             request_id,
             checkpoint_id,
             tool_call_id,
             settled_message
           ) do
      case reply_completed_effect(
             settled,
             continuation,
             changes,
             identity,
             settled_message,
             counts
           ) do
        {:reply, :ok, state} when is_binary(help_text) -> {:reply, {:ok, help_text}, state}
        reply -> reply
      end
    else
      {:error, reason} ->
        {:reply, {:error, {:tool_outcome_persistence_failed, reason}}, state}
    end
  end

  defp session_call(
         {:cancel_unadmitted_tool, request_id, checkpoint_id, tool_call_id, result_message},
         _from,
         state
       )
       when is_binary(request_id) and is_binary(checkpoint_id) and is_binary(tool_call_id) do
    identity = {request_id, checkpoint_id, tool_call_id}

    with :ok <- authorize_tool_effect_settlement(state, request_id, identity),
         {settled, settled_message} = settle_effect_result(state, tool_call_id, result_message),
         {:ok, _outcome, _reason} <- ToolCall.saved_outcome(settled_message.metadata) do
      finish_cancel_unadmitted_tool(state, settled, identity, settled_message)
    else
      {:error, reason} ->
        {:reply, {:error, {:tool_outcome_persistence_failed, reason}}, state}
    end
  end

  @spec finish_cancel_unadmitted_tool(
          state(),
          state(),
          FileChange.identity(),
          ReqLLM.Message.t()
        ) ::
          {:reply, :ok | {:error, term()}, state()}
  defp finish_cancel_unadmitted_tool(
         original_state,
         settled,
         {request_id, checkpoint_id, tool_call_id} = identity,
         settled_message
       ) do
    case Continuation.cancel_unadmitted_tool(
           settled.continuation,
           request_id,
           checkpoint_id,
           tool_call_id,
           settled_message
         ) do
      {:ok, continuation} ->
        reply_completed_effect(
          settled,
          continuation,
          settled.file_changes,
          identity,
          settled_message,
          nil
        )

      {:already_completed, ^settled_message} ->
        {:reply, :ok, original_state}

      {:already_completed, _different_message} ->
        {:reply, {:error, {:tool_outcome_persistence_failed, :conflicting_tool_outcome}},
         original_state}

      {:error, reason} ->
        {:reply, {:error, {:tool_outcome_persistence_failed, reason}}, original_state}
    end
  end

  @spec live_request_accepted?(state(), String.t()) :: boolean()
  defp live_request_accepted?(state, request_id) do
    state.live_request_id == request_id and
      Continuation.accepts?(state.continuation, request_id)
  end

  @spec revoke_execution_authority(state()) :: state()
  defp revoke_execution_authority(state) do
    %{state | live_request_id: nil}
    |> cancel_external_turn_watch()
    |> revoke_provider_help_calls()
  end

  @spec authorize_live_request(state(), String.t()) ::
          :ok | {:error, :effect_reconciliation_required | :stale_request}
  defp authorize_live_request(state, request_id) do
    cond do
      blocked_effect_state?(state) -> {:error, :effect_reconciliation_required}
      awaiting_external_turn_end?(state, request_id) -> {:error, :stale_request}
      external_results_pending?(state.provider, state.turn_execution) -> {:error, :stale_request}
      live_request_accepted?(state, request_id) -> :ok
      true -> {:error, :stale_request}
    end
  end

  @spec authorize_tool_effect_settlement(state(), String.t(), tuple()) :: :ok | {:error, term()}
  defp authorize_tool_effect_settlement(state, request_id, identity) do
    cond do
      not is_nil(state.tool_authority.persistence_failure) or
          Continuation.interrupted_checkpoint?(state.continuation) ->
        {:error, :effect_reconciliation_required}

      not live_request_accepted?(state, request_id) ->
        if blocked_effect_state?(state),
          do: {:error, :effect_reconciliation_required},
          else: {:error, :stale_outcome}

      true ->
        invocation_storage_outcome(state, identity)
    end
  end

  @spec commit_reset_tool_worktree(state(), String.t()) ::
          {:reply, :ok | {:error, term()}, state()}
  defp commit_reset_tool_worktree(state, path) do
    case persist_session_transition(%{state | tool_worktree: {:reset, path}}) do
      {:ok, committed} ->
        committed =
          committed
          |> invalidate_session_worktree_views()
          |> broadcast(
            {:tool_worktree_changed, committed.session_id, effective_working_folder(committed)}
          )

        {:reply, :ok, committed}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec apply_set_thinking_level(state(), String.t()) :: {:reply, term(), state()}
  defp apply_set_thinking_level(%{model_selection: %ModelSelection{}} = state, level) do
    case change_thinking_level(state, level) do
      {result, updated} when result in [:ok, :queued] -> {:reply, result, updated}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp apply_set_thinking_level(%{provider: provider} = state, _level)
       when ProviderLifecycle.is_detached(provider),
       do: {:reply, {:error, :provider_not_ready}, state}

  defp apply_set_thinking_level(
         %{provider: %ProviderLifecycle{thinking_levels: [_ | _]}} = state,
         level
       ) do
    case set_external_thinking_level(state, level) do
      {result, updated} when result in [:ok, :queued] -> {:reply, result, updated}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp apply_set_thinking_level(state, level) do
    result =
      dispatch_optional(state.provider.module, :set_thinking_level, [
        ProviderLifecycle.pid(state.provider),
        level
      ])

    {:reply, result, state}
  end

  @spec apply_cycle_thinking_level(state()) :: {:reply, term(), state()}
  defp apply_cycle_thinking_level(%{model_selection: %ModelSelection{}} = state) do
    next = next_model_selection(state)
    options = next.policy.reasoning.options
    current_effort = next.policy.reasoning.effort
    current = Enum.find_index(options, &(&1 == current_effort)) || 0
    level = Enum.at(options, rem(current + 1, length(options)))

    case change_thinking_level(state, level) do
      {result, updated} when result in [:ok, :queued] ->
        {:reply, {result, %{"level" => level}}, updated}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp apply_cycle_thinking_level(%{provider: provider} = state)
       when ProviderLifecycle.is_detached(provider),
       do: {:reply, {:error, :provider_not_ready}, state}

  defp apply_cycle_thinking_level(
         %{provider: %ProviderLifecycle{thinking_levels: [_ | _]} = provider} = state
       ) do
    level = next_external_thinking_level(provider)

    case set_external_thinking_level(state, level) do
      {result, updated} when result in [:ok, :queued] ->
        {:reply, {result, %{"level" => level}}, updated}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp apply_cycle_thinking_level(state) do
    result =
      dispatch_optional(state.provider.module, :cycle_thinking_level, [
        ProviderLifecycle.pid(state.provider)
      ])

    {:reply, result, state}
  end

  @spec apply_cycle_model(state()) :: {:reply, term(), state()}
  defp apply_cycle_model(state) do
    candidates = discovered_model_candidates(state, :cycle)

    case next_model_candidate(candidates) do
      %ModelCandidate{selection: selection} -> commit_cycled_model(state, selection)
      nil -> {:reply, {:error, :no_available_model}, state}
    end
  end

  @spec commit_cycled_model(state(), ModelSelection.t()) :: {:reply, term(), state()}
  defp commit_cycled_model(state, selection) do
    case switch_model(state, selection) do
      {:ok, switched} ->
        reply = %{
          "model" => selection.route.display_name,
          "provider" => selection.route.model_provider,
          "route" => selection.route.execution.wire_protocol
        }

        {:reply, {:ok, reply}, switched}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec reply_completed_effect(
          state(),
          Continuation.t(),
          [FileChange.t()],
          FileChange.identity(),
          ReqLLM.Message.t(),
          ToolCall.diff_counts() | nil
        ) ::
          {:reply, :ok | {:error, term()}, state()}
  defp reply_completed_effect(
         %{continuation: continuation, file_changes: changes} = state,
         continuation,
         changes,
         _identity,
         _message,
         _counts
       ),
       do: {:reply, :ok, state}

  defp reply_completed_effect(
         state,
         continuation,
         changes,
         {request_id, _, tool_call_id} = identity,
         result_message,
         counts
       ) do
    source = completed_effect_source(state.continuation, changes, identity, result_message)

    candidate =
      %{
        state
        | continuation: continuation,
          file_changes: changes,
          live_effects: Map.delete(state.live_effects, tool_call_id)
      }
      |> install_saved_tool_result(identity, result_message, source, counts)

    case commit_effect_snapshot(state, candidate) do
      {:ok, committed} ->
        committed =
          committed
          |> maybe_retain_committed_file_change(state.file_changes, changes)
          |> retire_completed_approval(request_id, tool_call_id, result_message, :saved)

        entries =
          Map.delete(
            committed.tool_authority.invocations,
            identity
          )

        authority = %{committed.tool_authority | invocations: entries}
        {:reply, :ok, %{committed | tool_authority: authority}}

      {:error, {:snapshot_commit_uncertain, reason}} ->
        uncertain = {:tool_outcome_uncertain, reason}

        failed =
          candidate
          |> record_effect_persistence_failure(uncertain)
          |> record_invocation_persistence_failure(identity, uncertain)
          |> retire_completed_approval(request_id, tool_call_id, result_message, :uncertain)

        {:reply, {:error, uncertain}, failed}

      {:error, reason} ->
        failed =
          mark_tool_outcome_persistence_failed(
            state,
            identity,
            reason,
            result_message
          )
          |> retire_completed_approval(request_id, tool_call_id, result_message, :uncertain)

        {:reply, {:error, {:tool_outcome_persistence_failed, reason}}, failed}
    end
  end

  @spec completed_effect_source(
          Continuation.t(),
          [FileChange.t()],
          FileChange.identity(),
          ReqLLM.Message.t()
        ) ::
          ToolCall.source() | nil
  defp completed_effect_source(
         %Continuation{tool_checkpoint: %{calls: calls}},
         [
           %FileChange{identity: identity, path: path, after: after_side, source_verified?: true}
           | _
         ],
         {_, _, tool_call_id} = identity,
         %ReqLLM.Message{metadata: %{tool_outcome: :complete, is_error: false}}
       )
       when after_side != :absent do
    if Path.type(path) == :absolute and
         Enum.any?(calls, &(&1.tool_call_id == tool_call_id and &1.status == :admitted)) do
      %{identity: identity, path: path}
    end
  end

  defp completed_effect_source(_continuation, _changes, _identity, _result), do: nil

  @spec retain_file_change([FileChange.t()], FileChange.identity(), FileChange.t() | nil) ::
          {:ok, [FileChange.t()]} | {:error, :file_change_identity_conflict}
  defp retain_file_change(changes, identity, change) do
    case {Enum.find(changes, &(&1.identity == identity)), change} do
      {same, same} -> {:ok, changes}
      {nil, %FileChange{identity: ^identity}} -> {:ok, [change | changes]}
      _ -> {:error, :file_change_identity_conflict}
    end
  end

  @spec invocation_storage_outcome(state(), tuple()) :: :ok | {:error, term()}
  defp invocation_storage_outcome(state, key) do
    case Map.get(state.tool_authority.invocations, key) do
      %{failure: nil} -> :ok
      %{failure: {:tool_outcome_persistence_failed, _reason}} -> :ok
      %{failure: reason} -> {:error, {:effect_admission_failed, reason}}
      _ordinary_result -> :ok
    end
  end

  @spec mark_tool_outcome_persistence_failed(state(), tuple(), term(), ReqLLM.Message.t()) ::
          state()
  defp mark_tool_outcome_persistence_failed(
         state,
         key,
         reason,
         result
       ) do
    state =
      record_invocation_persistence_failure(
        state,
        key,
        {:tool_outcome_persistence_failed, reason}
      )

    transcript =
      revise_checkpoint_tool(state, key, fn tool ->
        output = Map.get(result.metadata, :output) || tool.output
        explanation = uncertain_tool_result_text(tool.result, result_message_text(result))
        ToolCall.result_persistence_failed(tool, explanation, output)
      end)

    %{state | transcript: transcript}
  end

  defp uncertain_tool_result_text("", returned),
    do: "Tool result persistence is uncertain; no durable outcome is confirmed.\n\n" <> returned

  defp uncertain_tool_result_text(partial, returned),
    do:
      "Tool result persistence is uncertain; no durable outcome is confirmed.\n\n" <>
        partial <> "\n\nReturned result:\n" <> returned

  @spec install_saved_tool_result(
          state(),
          Invocation.key(),
          ReqLLM.Message.t(),
          ToolCall.source() | nil,
          ToolCall.diff_counts() | nil
        ) :: state()
  defp install_saved_tool_result(state, identity, result_message, source, counts) do
    transcript =
      revise_checkpoint_tool(state, identity, fn tool ->
        {:tool_call, reconciled} =
          reconcile_transcript_tool_call(
            tool,
            %{status: :completed, result_message: result_message},
            active_request_authored_text(state)
          )

        reconciled
        |> ToolCall.bind_source(source)
        |> ToolCall.record_committed_file_counts(counts)
      end)

    %{state | transcript: transcript}
  end

  @spec revise_checkpoint_tool(state(), Invocation.key(), (ToolCall.t() -> ToolCall.t())) ::
          Transcript.t()
  defp revise_checkpoint_tool(
         %{continuation: %Continuation{tool_checkpoint: %{tail: floor, calls: calls}}} = state,
         {_, _, id} = key,
         update
       ) do
    build = fn ->
      call = Enum.find(calls, &(&1.tool_call_id == id))
      ToolCall.new(id, call.name, call.arguments, key)
    end

    Transcript.update_checkpoint_tool_call(state.transcript, key, update, {floor, build})
  end

  @spec retire_completed_approval(
          state(),
          String.t(),
          String.t(),
          ReqLLM.Message.t(),
          :saved | :uncertain
        ) :: state()
  defp retire_completed_approval(
         %{continuation: %Continuation{active_request: %Request{request_id: request_id}}} = state,
         request_id,
         tool_call_id,
         result_message,
         durability
       ) do
    retire_ending_approval(
      state,
      tool_call_id,
      approval_retirement_reason(result_message.metadata, durability)
    )
  end

  defp retire_completed_approval(state, _request_id, _tool_call_id, _message, _durability),
    do: state

  @spec retire_ending_approval(state(), String.t(), :approval_timeout | :interrupted | :reject) ::
          state()
  defp retire_ending_approval(state, tool_call_id, resolution) do
    case TurnExecution.resolve_approval(state.turn_execution, tool_call_id, :reject) do
      {:ok, approval, execution} ->
        state =
          {state, approval, resolution}
          |> record_approval_resolution()
          |> broadcast_approval_retirement()
          |> notify_messages_changed()
          |> announce_display_status(execution)

        %{state | turn_execution: execution}

      {:error, _not_pending} ->
        state
    end
  end

  defp approval_retirement_reason(%{tool_outcome_reason: :approval_timeout}, _durability),
    do: :approval_timeout

  defp approval_retirement_reason(_metadata, :uncertain), do: :interrupted
  defp approval_retirement_reason(%{tool_outcome: :denied}, :saved), do: :reject
  defp approval_retirement_reason(_metadata, :saved), do: :interrupted

  @spec broadcast_approval_retirement(approval_retirement()) :: state()
  defp broadcast_approval_retirement({state, approval, resolution}) do
    %PublicApproval{target: target} = public_pending_approval(approval, state)
    broadcast(state, {:approval_resolved, target, resolution})
  end

  @spec record_tool_storage_failure(state(), Invocation.t(), pid(), term()) ::
          {:reply, term(), state()}
  defp record_tool_storage_failure(state, invocation, worker, reason) do
    key = Invocation.key(invocation)

    if live_request_accepted?(state, invocation.request_id) and
         is_nil(state.tool_authority.persistence_failure) do
      case Map.get(state.tool_authority.invocations, key) do
        %{invocation: ^invocation, worker: ^worker, started: true} = entry ->
          entries = Map.put(state.tool_authority.invocations, key, %{entry | failure: reason})
          {:reply, :ok, %{state | tool_authority: %{state.tool_authority | invocations: entries}}}

        _not_started ->
          {:reply, {:error, :invocation_not_started}, state}
      end
    else
      {:reply, {:error, :effect_reconciliation_required}, state}
    end
  end

  @spec checkpoint_tool_group_call(state(), String.t(), [ReqLLM.Message.t()], [map()]) ::
          {:reply, term(), state()}
  defp checkpoint_tool_group_call(state, request_id, messages, calls) do
    case authorize_live_request(state, request_id) do
      :ok -> do_checkpoint_tool_group_call(state, request_id, messages, calls)
      {:error, :effect_reconciliation_required} = error -> {:reply, error, state}
      {:error, reason} -> {:reply, {:error, {:tool_checkpoint_failed, reason}}, state}
    end
  end

  @spec do_checkpoint_tool_group_call(state(), String.t(), [ReqLLM.Message.t()], [map()]) ::
          {:reply, term(), state()}
  defp do_checkpoint_tool_group_call(state, request_id, messages, calls) do
    case Continuation.checkpoint_tool_group(
           state.continuation,
           request_id,
           messages,
           calls,
           min_tail_id: state.transcript.next_id
         ) do
      {:ok, checkpoint_id, continuation} ->
        commit_tool_group_checkpoint(state, checkpoint_id, continuation, messages)

      {:error, reason} ->
        {:reply, {:error, {:tool_checkpoint_failed, reason}}, state}
    end
  end

  @spec commit_tool_group_checkpoint(
          state(),
          String.t(),
          Continuation.t(),
          [ReqLLM.Message.t()]
        ) :: {:reply, term(), state()}
  defp commit_tool_group_checkpoint(state, checkpoint_id, continuation, messages) do
    transcript = Transcript.advance_next_id(state.transcript, continuation.next_boundary_id)
    authority = %{state.tool_authority | persistence_failure: nil}

    candidate = %{
      state
      | continuation: continuation,
        transcript: transcript,
        tool_authority: authority
    }

    case commit_effect_snapshot(state, candidate) do
      {:ok, committed} ->
        {:reply, {:ok, checkpoint_id}, broadcast_context_usage(committed, messages)}

      {:error, {:snapshot_commit_uncertain, reason}} ->
        uncertain = {:tool_checkpoint_uncertain, reason}
        failed = record_effect_persistence_failure(candidate, uncertain)
        {:reply, {:error, uncertain}, failed}

      {:error, reason} ->
        failed = record_effect_persistence_failure(state, {:tool_checkpoint_failed, reason})
        {:reply, {:error, {:tool_checkpoint_failed, reason}}, failed}
    end
  end

  @spec record_invocation_persistence_failure(state(), Invocation.key(), term()) :: state()
  defp record_invocation_persistence_failure(state, key, reason) do
    entry =
      case Map.fetch(state.tool_authority.invocations, key) do
        {:ok, existing} -> %{existing | failure: reason}
        :error -> %{started: false, approved: false, failure: reason}
      end

    entries = Map.put(state.tool_authority.invocations, key, entry)
    %{state | tool_authority: %{state.tool_authority | invocations: entries}}
  end

  @spec fail_tool_effect_admission(state(), Invocation.key(), term()) ::
          {:reply, {:error, term()}, state()}
  defp fail_tool_effect_admission(state, identity, reason) do
    failed =
      state
      |> record_effect_persistence_failure(reason)
      |> record_invocation_persistence_failure(identity, reason)

    {:reply, {:error, reason}, failed}
  end

  @spec admit_tool_effect_capture(
          state(),
          state(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          map()
        ) :: {:reply, term(), state()}
  defp admit_tool_effect_capture(
         state,
         candidate,
         request_id,
         checkpoint_id,
         tool_call_id,
         name,
         args
       ) do
    identity = {request_id, checkpoint_id, tool_call_id}

    case commit_effect_snapshot(state, candidate) do
      {:ok, committed} ->
        admit_captured_effect_store(
          committed,
          identity,
          checkpoint_id,
          tool_call_id,
          name,
          args
        )

      {:error, {:snapshot_commit_uncertain, reason}} ->
        fail_tool_effect_admission(candidate, identity, {:effect_admission_uncertain, reason})

      {:error, reason} ->
        fail_tool_effect_admission(state, identity, {:effect_admission_failed, reason})
    end
  end

  @spec admit_captured_effect_store(
          state(),
          Invocation.key(),
          String.t(),
          String.t(),
          String.t(),
          map()
        ) :: {:reply, term(), state()}
  defp admit_captured_effect_store(committed, identity, checkpoint_id, tool_call_id, name, args) do
    case ensure_artifact_store(committed) do
      {:ok, store} ->
        record_tool_effect_admission(committed, store, checkpoint_id, tool_call_id, name, args)

      {:error, reason} ->
        fail_tool_effect_admission(
          committed,
          identity,
          {:artifact_store_admission_failed, reason}
        )
    end
  end

  @spec record_tool_effect_admission(
          state(),
          GenServer.server(),
          String.t(),
          String.t(),
          String.t(),
          map()
        ) :: {:reply, term(), state()}
  defp record_tool_effect_admission(state, store, checkpoint_id, tool_call_id, name, args) do
    result =
      case EventLog.record(
             state.session_id,
             :tool_call_started,
             %{
               checkpoint_id: checkpoint_id,
               tool_call_id: tool_call_id,
               name: name,
               args: args
             },
             state.event_log_server
           ) do
        {:queued, receipt} -> EventLog.await(receipt)
        {:error, reason} -> {:error, reason}
      end

    case result do
      {:persisted, _event_id} ->
        {:reply, {:ok, store}, state}

      {:error, reason} ->
        message =
          "Tool effect admission was durably saved, but its event journal record failed: #{inspect(reason)}"

        warned =
          state
          |> append_error_message_once(message)
          |> notify_messages_changed()
          |> broadcast({:warning, message})

        {:reply, {:ok, store}, warned}
    end
  end

  @authorization_options [
    :agent_tool_permissions,
    :agent_tool_approval,
    :agent_destructive_tools,
    :agent_sandbox_enabled,
    :agent_sandbox_fail_if_unavailable,
    :agent_sandbox_excluded_commands,
    :agent_allow_unsandboxed_commands
  ]

  @provider_help_options [:agent_approval_timeout | @authorization_options]

  @spec list_provider_help(state(), reference()) :: {:reply, term(), state()}
  defp list_provider_help(state, binding) do
    result =
      with :ok <- validate_help_binding(state, binding),
           {:ok, _registration, requirement, _stamp, _timeout} <-
             authorize_provider_help(state, %{}),
           :ok <- provider_help_approval_path(state, requirement) do
        {:ok, [HelpLookup.descriptor()]}
      else
        {:error, :stale_provider} = error -> error
        {:error, _reason} -> {:ok, []}
      end

    {:reply, result, state}
  end

  @spec begin_provider_help(
          state(),
          reference(),
          String.t(),
          String.t(),
          term(),
          GenServer.from()
        ) ::
          {:reply, term(), state()} | {:noreply, state()}
  defp begin_provider_help(
         state,
         binding,
         request_id,
         @provider_help_name,
         args,
         {caller, _} = from
       ) do
    with :ok <- validate_help_binding(state, binding),
         :ok <- authorize_live_request(state, request_id),
         :ok <- provider_help_caller(state, caller),
         {:ok, args} <- HelpLookup.validate(args),
         {:ok, registration, requirement, stamp, timeout} <- authorize_provider_help(state, args),
         :ok <- provider_help_approval_path(state, requirement),
         turn_gate =
           CancellationGate.ensure_turn_gate(
             self(),
             state.session_id,
             {state.session_id, request_id}
           ),
         :ok <- check_provider_help_turn(turn_gate) do
      session = self()
      ticket = make_ref()
      call_id = "installed-help-#{System.unique_integer([:positive, :monotonic])}"

      {worker, worker_monitor} =
        spawn_monitor(fn -> run_provider_help(session, ticket, call_id, requirement, timeout) end)

      entry = %{
        binding: binding,
        request_id: request_id,
        call_id: call_id,
        turn_gate: turn_gate,
        arguments: args,
        caller: from,
        caller_monitor: Process.monitor(caller),
        worker: worker,
        worker_monitor: worker_monitor,
        registration: registration,
        requirement: requirement,
        stamp: stamp,
        revision: state.tool_authority.revision,
        approved: false,
        started: false
      }

      state = put_provider_help_call(state, ticket, entry)

      state =
        case requirement do
          :ready ->
            state

          :approval_required ->
            handle_provider_event(
              %Event.ToolApproval{
                tool_call_id: call_id,
                name: @provider_help_name,
                reply_to: worker,
                args: args
              },
              state
            )
        end

      {:noreply, state}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp begin_provider_help(state, _binding, _request_id, _name, _args, _from),
    do: {:reply, {:error, :unknown_tool}, state}

  @spec provider_help_caller(state(), pid()) :: :ok | {:error, :provider_worker_required}
  defp provider_help_caller(state, caller) do
    if caller == ProviderLifecycle.pid(state.provider),
      do: {:error, :provider_worker_required},
      else: :ok
  end

  @spec provider_help_approval_path(state(), :ready | :approval_required) ::
          :ok | {:error, :approval_unavailable}
  defp provider_help_approval_path(
         %{tool_approval_policy: :interactive} = state,
         :approval_required
       ) do
    if SubscriberLifecycle.driver(state.subscriber_lifecycle),
      do: :ok,
      else: {:error, :approval_unavailable}
  end

  defp provider_help_approval_path(
         %{tool_approval_policy: {:reject, _message}},
         :approval_required
       ),
       do: {:error, :approval_unavailable}

  defp provider_help_approval_path(_state, _requirement), do: :ok

  @spec validate_help_binding(state(), reference()) :: :ok | {:error, :stale_provider}
  defp validate_help_binding(
         %{
           provider: provider,
           provider_help: %{binding: {binding, session_id, registration}},
           session_id: session_id
         } = state,
         binding
       )
       when is_registered_external_provider(provider) do
    with pid when is_pid(pid) and node(pid) == node() <- ProviderLifecycle.pid(provider),
         :ok <- provider_help_process_available(pid),
         {:ok, ^registration} <- provider_help_registration(state) do
      :ok
    else
      _stale -> {:error, :stale_provider}
    end
  end

  defp validate_help_binding(_state, _binding), do: {:error, :stale_provider}

  @spec provider_help_registration(state()) :: {:ok, reference()} | {:error, term()}
  defp provider_help_registration(state) do
    provider = state.provider

    with {:ok, entry} <- ProviderRegistry.cached_lookup(state.provider_registry, provider.id),
         :ok <- validate_provider_registry_entry(entry.spec, provider.source, provider.module),
         :ok <- validate_provider_registry_availability(entry) do
      {:ok, entry.registration}
    end
  end

  @spec provider_help_process_available(pid()) :: :ok | {:error, :stale_provider}
  defp provider_help_process_available(pid) do
    if Process.alive?(pid), do: :ok, else: {:error, :stale_provider}
  end

  @spec resolve_provider_help(state()) :: {:ok, ToolSpec.t(), reference()} | {:error, term()}
  defp resolve_provider_help(%{provider_help: %{permitted?: true}} = state) do
    ToolRegistry.resolve_execution(state.tool_authority.registry, @provider_help_name)
  end

  defp resolve_provider_help(_state), do: {:error, :tool_not_permitted}

  @spec provider_help_in_tool_set?(keyword()) :: boolean()
  defp provider_help_in_tool_set?(opts) do
    retained? =
      case Keyword.get(opts, :tool_allowlist, :all) do
        :all -> true
        {:except, names} -> @provider_help_name not in names
        names when is_list(names) -> @provider_help_name in names
        _invalid -> false
      end

    base? =
      case Keyword.get(opts, :tools) do
        tools when is_list(tools) ->
          Enum.any?(tools, fn
            %ToolSpec{name: @provider_help_name} = spec ->
              ToolRegistry.check_canonical(spec) == :ok

            _other ->
              false
          end)

        _default ->
          true
      end

    retained? and base?
  end

  @spec authorize_provider_help(state(), map()) ::
          {:ok, reference(), :ready | :approval_required, Options.version_stamp(), pos_integer()}
          | {:error, term()}
  defp authorize_provider_help(state, args) do
    with {:ok, spec, registration} <- resolve_provider_help(state),
         {:ok, %{agent_approval_timeout: timeout} = values, stamp} <-
           Options.read_versioned(state.tool_authority.options, @provider_help_options),
         {:ok, requirement} <- authorize_invocation(state, spec, args, values),
         :ok <- Options.validate_version(state.tool_authority.options, stamp) do
      {:ok, registration, requirement, stamp, timeout}
    end
  end

  @spec authorize_provider_help_phase(state(), map()) :: :ok | {:error, term()}
  defp authorize_provider_help_phase(state, entry) do
    resolve = fn ->
      case resolve_provider_help(state) do
        {:ok, spec, registration} when registration == entry.registration -> {:ok, spec}
        {:ok, _spec, _registration} -> {:error, :tool_declaration_changed}
        {:error, _reason} = error -> error
      end
    end

    with :ok <- authorize_live_request(state, entry.request_id),
         {:ok, _spec} <-
           authorize_final_tool(state, entry, entry.arguments, resolve, @provider_help_options),
         :ok <- Options.validate_version(state.tool_authority.options, entry.stamp),
         :ok <- validate_help_binding(state, entry.binding) do
      check_provider_help_turn(entry.turn_gate)
    end
  end

  @spec check_provider_help_turn(:atomics.atomics_ref()) :: :ok | {:error, :stale_request}
  defp check_provider_help_turn(gate) do
    if CancellationGate.cancelled_ref?(gate), do: {:error, :stale_request}, else: :ok
  end

  @spec finalize_native_command_help(state(), tuple(), ReqLLM.Message.t()) ::
          {ReqLLM.Message.t(), String.t() | nil}
  defp finalize_native_command_help(
         state,
         {request_id, checkpoint_id, tool_call_id} = identity,
         message
       ) do
    checkpoint = state.continuation.tool_checkpoint

    with %{request_id: ^request_id, checkpoint_id: ^checkpoint_id, calls: calls} <- checkpoint,
         %{name: @provider_help_name} = call <-
           Enum.find(calls, &(&1.tool_call_id == tool_call_id)) do
      case {call.status, Map.get(state.tool_authority.invocations, identity)} do
        {{:completed, saved}, _entry} ->
          {saved, Enum.map_join(saved.content, "", & &1.text)}

        {:admitted, %{invocation: invocation, worker: worker, command_help: candidate}} ->
          retain_native_help_answer(state, invocation, worker, candidate, message)

        _static ->
          {message, nil}
      end
    else
      _other_tool -> {message, nil}
    end
  end

  @spec retain_native_help_answer(
          state(),
          Invocation.t(),
          pid(),
          CommandHelp.candidate(),
          ReqLLM.Message.t()
        ) ::
          {ReqLLM.Message.t(), String.t()}
  defp retain_native_help_answer(state, invocation, worker, candidate, message) do
    text = native_help_text(state, invocation, worker, candidate)
    output = CommandHelp.output(text)
    content = [ReqLLM.Message.ContentPart.text(text)]
    {%{message | content: content, metadata: Map.put(message.metadata, :output, output)}, text}
  end

  @spec native_help_text(state(), Invocation.t(), pid(), CommandHelp.candidate()) :: String.t()
  defp native_help_text(state, invocation, worker, candidate) do
    with :ok <- authorize_command_help_retention(state, invocation, worker, candidate.generation),
         gate =
           CancellationGate.ensure_turn_gate(
             self(),
             state.session_id,
             {state.session_id, invocation.request_id}
           ),
         answer = CommandHelp.release(candidate, active_command_help(state)),
         :ok <- check_provider_help_turn(gate) do
      answer["text"]
    else
      _revoked -> CommandHelp.release(candidate, nil)["text"]
    end
  end

  @spec active_command_help(state()) :: CommandHelp.t() | nil
  defp active_command_help(
         %{
           session_id: id,
           background_subagent: false,
           command_help: {%CommandHelp{conversation: id} = grant, _monitor}
         } = state
       ) do
    if CommandHelp.active?(grant) and
         grant.working_root == command_help_workspace(state),
       do: grant
  end

  defp active_command_help(_state), do: nil

  @spec command_help_workspace(state()) :: String.t() | nil
  defp command_help_workspace(%{working_folder: nil, provider: %{opts: opts}}),
    do: CommandHelp.workspace_root(Keyword.get(opts, :working_folder))

  defp command_help_workspace(state), do: CommandHelp.workspace_root(state.working_folder)

  @spec remove_command_help(state()) :: state()
  defp remove_command_help(%{command_help: {grant, monitor}} = state) do
    CommandHelp.revoke(grant)
    Process.demonitor(monitor, [:flush])
    %{state | command_help: nil}
  end

  defp remove_command_help(state), do: state

  @spec authorize_command_help_retention(state(), Invocation.t(), pid(), reference()) ::
          :ok | {:error, :stale_invocation}
  defp authorize_command_help_retention(state, invocation, worker, generation) do
    with :ok <- live_admitted_invocation(state, invocation, worker),
         %CommandHelp{generation: ^generation} <- active_command_help(state),
         {:ok, %{source: :builtin} = declaration} <-
           invocation_declaration(state, invocation, :admitted),
         %{registration: registration} = entry <-
           Map.get(state.tool_authority.invocations, Invocation.key(invocation)),
         {:ok, spec, ^registration, ^declaration} <-
           resolve_invocation(state, declaration, invocation.name),
         :ok <- MingaHelp.check_canonical(spec),
         {:ok, _spec} <- authorize_final_start_invocation(state, entry, invocation, declaration) do
      :ok
    else
      _revoked -> {:error, :stale_invocation}
    end
  end

  @spec start_provider_help(state(), reference(), pid()) :: {:reply, term(), state()}
  defp start_provider_help(state, ticket, worker) do
    case state.provider_help.calls[ticket] do
      %{worker: ^worker, started: false} = entry ->
        case authorize_provider_help_phase(state, entry) do
          :ok ->
            reply =
              {:ok, entry.arguments, state.provider_help.host_role, entry.turn_gate,
               active_command_help(state)}

            {:reply, reply, put_provider_help_call(state, ticket, %{entry | started: true})}

          {:error, _reason} = error ->
            {:reply, error, state}
        end

      _stale ->
        {:reply, {:error, :stale_invocation}, state}
    end
  end

  @spec run_provider_help(
          pid(),
          reference(),
          String.t(),
          :ready | :approval_required,
          pos_integer()
        ) :: term()
  defp run_provider_help(session, ticket, call_id, requirement, timeout) do
    result =
      with :ok <- await_provider_help_approval(session, call_id, requirement, timeout),
           {:ok, args, role, turn_gate, grant} <-
             GenServer.call(session, {:start_provider_help, ticket}),
           :ok <- check_provider_help_turn(turn_gate) do
        CommandHelp.lookup(args, role, grant, session)
      end

    send(session, {:provider_help_result, ticket, self(), result})
  end

  @spec await_provider_help_approval(
          pid(),
          String.t(),
          :ready | :approval_required,
          pos_integer()
        ) ::
          :ok | {:error, :approval_rejected | :approval_timeout | :session_unavailable}
  defp await_provider_help_approval(_session, _id, :ready, _timeout), do: :ok

  defp await_provider_help_approval(session, id, :approval_required, timeout) do
    monitor = Process.monitor(session)

    result =
      receive do
        {:tool_approval_response, ^id, :approve} -> :ok
        {:tool_approval_response, ^id, _rejected} -> {:error, :approval_rejected}
        {:DOWN, ^monitor, :process, ^session, _reason} -> {:error, :session_unavailable}
      after
        timeout -> {:error, :approval_timeout}
      end

    Process.demonitor(monitor, [:flush])
    result
  end

  @spec deliver_provider_help(state(), reference(), pid(), term()) :: state()
  defp deliver_provider_help(state, ticket, worker, result) do
    case {state.provider_help.calls[ticket], result} do
      {%{worker: ^worker, started: true} = entry, {:ok, candidate}} ->
        delivery =
          with :ok <- authorize_provider_help_phase(state, entry),
               answer = CommandHelp.release(candidate, active_command_help(state)),
               :ok <- check_provider_help_turn(entry.turn_gate) do
            {:ok, answer}
          end

        finish_provider_help(state, ticket, entry, delivery)

      {%{worker: ^worker} = entry, {:error, :approval_timeout}} ->
        state
        |> retire_ending_approval(entry.call_id, :approval_timeout)
        |> finish_provider_help(ticket, entry, result)

      {%{worker: ^worker} = entry, {:error, _reason}} ->
        finish_provider_help(state, ticket, entry, result)

      _stale ->
        state
    end
  end

  @spec put_provider_help_call(state(), reference(), map()) :: state()
  defp put_provider_help_call(state, ticket, entry) do
    put_in(state.provider_help.calls[ticket], entry)
    |> sync_external_turn_watch(state.turn_execution)
  end

  @spec finish_provider_help(state(), reference(), map(), term()) :: state()
  defp finish_provider_help(state, ticket, entry, outcome) do
    Process.demonitor(entry.worker_monitor, [:flush])
    Process.demonitor(entry.caller_monitor, [:flush])
    GenServer.reply(entry.caller, outcome)

    state
    |> update_in([:provider_help, :calls], &Map.delete(&1, ticket))
    |> sync_external_turn_watch(state.turn_execution)
  end

  @spec retire_provider_help_call(state(), reference(), map(), term()) :: state()
  defp retire_provider_help_call(state, ticket, entry, reason) do
    state =
      case TurnExecution.pending_approval(state.turn_execution) do
        %ToolApproval{tool_call_id: id, reply_to: worker}
        when id == entry.call_id and worker == entry.worker ->
          interrupt_pending_approval(state)

        _other ->
          state
      end

    Process.exit(entry.worker, :shutdown)
    finish_provider_help(state, ticket, entry, {:error, reason})
  end

  @spec revoke_provider_help_calls(state()) :: state()
  defp revoke_provider_help_calls(state) do
    Enum.reduce(state.provider_help.calls, state, fn {ticket, entry}, state ->
      retire_provider_help_call(state, ticket, entry, :stale_invocation)
    end)
  end

  @spec provider_help_worker_down(state(), reference(), pid(), term()) :: state()
  defp provider_help_worker_down(state, monitor, pid, reason) do
    case Enum.find(state.provider_help.calls, fn {_ticket, entry} ->
           monitor in [entry.worker_monitor, entry.caller_monitor]
         end) do
      {ticket, entry} -> retire_provider_help_call(state, ticket, entry, :lookup_interrupted)
      nil -> handle_question_worker_down(state, pid, monitor, reason)
    end
  end

  @spec prepare_tool_invocation(state(), Invocation.t(), pid()) :: {:reply, term(), state()}
  defp prepare_tool_invocation(state, invocation, worker) do
    case authorize_live_request(state, invocation.request_id) do
      :ok -> do_prepare_tool_invocation(state, invocation, worker)
      {:error, :effect_reconciliation_required} = error -> {:reply, error, state}
      {:error, reason} -> {:reply, {:refused, reason}, state}
    end
  end

  @spec do_prepare_tool_invocation(state(), Invocation.t(), pid()) :: {:reply, term(), state()}
  defp do_prepare_tool_invocation(state, invocation, worker) do
    key = Invocation.key(invocation)
    state = ensure_worktree_views(state)

    with {:ok, declaration} <- invocation_declaration(state, invocation),
         false <- Map.has_key?(state.tool_authority.invocations, key),
         {:ok, values, stamp} <-
           Options.read_versioned(state.tool_authority.options, @authorization_options),
         {:ok, spec, registration, current} <-
           resolve_invocation(state, declaration, invocation.name),
         true <- current == declaration,
         {:ok, requirement} <- authorize_invocation(state, spec, invocation.arguments, values),
         :ok <- Options.validate_version(state.tool_authority.options, stamp) do
      entry = %{
        invocation: invocation,
        worker: worker,
        registration: registration,
        stamp: stamp,
        requirement: requirement,
        approved: false,
        started: false,
        move_binding: nil,
        revision: state.tool_authority.revision,
        failure: nil
      }

      entries = Map.put(state.tool_authority.invocations, key, entry)
      authority = %{state.tool_authority | invocations: entries}

      state =
        announce_sandbox_fallback(
          %{state | tool_authority: authority},
          spec,
          invocation.arguments,
          values
        )

      {:reply, {:ok, requirement}, state}
    else
      true -> {:reply, {:refused, :duplicate_invocation}, state}
      false -> {:reply, {:refused, :tool_declaration_changed}, state}
      {:error, reason} -> {:reply, {:refused, reason}, state}
    end
  end

  # Tells the user, once per session, that agent commands are running without the sandbox.
  # It goes to the transcript (the agent surface) and to *Messages*,
  # even when a rule or `:none` approval means no prompt follows.
  @spec announce_sandbox_fallback(state(), ToolSpec.t(), map(), map()) :: state()
  defp announce_sandbox_fallback(
         %{sandbox_fallback_announced?: true} = state,
         _spec,
         _args,
         _values
       ),
       do: state

  defp announce_sandbox_fallback(state, spec, args, values) do
    case unconfined_run(spec.name, args, values, state.sandbox_backend) do
      {:unavailable, reason} ->
        message =
          "Agent commands are running without the sandbox. #{reason} Commands follow your agent_tool_approval setting, which defaults to no prompts. Set agent_sandbox_fail_if_unavailable to refuse them instead."

        Minga.API.message(message)

        %{state | sandbox_fallback_announced?: true}
        |> append_error_message_once(message)
        |> notify_messages_changed()
        |> broadcast({:warning, message})

      _confined_or_excluded ->
        state
    end
  end

  @spec start_tool_invocation(state(), Invocation.t(), pid()) :: {:reply, term(), state()}
  defp start_tool_invocation(state, invocation, worker) do
    case authorize_live_request(state, invocation.request_id) do
      :ok -> do_start_tool_invocation(state, invocation, worker)
      {:error, :effect_reconciliation_required} = error -> {:reply, error, state}
      {:error, reason} -> {:reply, {:refused, reason}, state}
    end
  end

  @spec do_start_tool_invocation(state(), Invocation.t(), pid()) :: {:reply, term(), state()}
  defp do_start_tool_invocation(state, invocation, worker) do
    key = Invocation.key(invocation)
    state = ensure_worktree_views(state)

    with {:ok, declaration} <- invocation_declaration(state, invocation),
         {:ok, entry} <- fetch_prepared_invocation(state, invocation, worker),
         {:ok, _spec, registration, current} <-
           resolve_invocation(state, declaration, invocation.name),
         true <- current == declaration and registration == entry.registration,
         {:ok, selected} <-
           authorize_final_start_invocation(state, entry, invocation, declaration) do
      admit_and_start_invocation(state, invocation, key, entry, selected, declaration)
    else
      false -> {:reply, {:refused, :tool_declaration_changed}, state}
      {:refused, reason} -> {:reply, {:refused, reason}, state}
      {:error, reason} -> {:reply, {:refused, reason}, state}
    end
  end

  @spec started_invocation(state(), ToolSpec.t(), term(), map()) :: tuple()
  defp started_invocation(state, %ToolSpec{name: @provider_help_name} = spec, store, %{
         source: :builtin
       }) do
    grant = if MingaHelp.canonical?(spec), do: active_command_help(state)

    case grant do
      %CommandHelp{} -> {:ok, spec, store, state.session_id, grant}
      nil -> {:ok, spec, store, state.session_id}
    end
  end

  defp started_invocation(state, spec, store, _declaration),
    do: {:ok, spec, store, state.session_id}

  @spec authorize_final_start_invocation(state(), map(), Invocation.t(), map()) ::
          {:ok, ToolSpec.t()} | {:refused, term()}
  defp authorize_final_start_invocation(state, entry, invocation, declaration) do
    registration = entry.registration

    resolve = fn ->
      case resolve_invocation(state, declaration, invocation.name) do
        {:ok, spec, ^registration, ^declaration} -> {:ok, spec}
        {:ok, _spec, _registration, _declaration} -> {:error, :tool_declaration_changed}
        {:error, _reason} = error -> error
      end
    end

    case authorize_final_tool(state, entry, invocation.arguments, resolve, @authorization_options) do
      {:ok, _spec} = approved -> approved
      {:error, reason} -> {:refused, reason}
    end
  end

  @spec authorize_final_tool(state(), map(), map(), (-> {:ok, ToolSpec.t()} | {:error, term()}), [
          atom()
        ]) ::
          {:ok, ToolSpec.t()} | {:error, term()}
  defp authorize_final_tool(state, entry, args, resolve, keys) do
    policy_revision = state.tool_authority.revision

    with {:ok, values, stamp} <-
           Options.read_versioned(state.tool_authority.options, keys),
         true <- entry.revision == policy_revision,
         {:ok, provisional} <- resolve.(),
         {:ok, requirement} <- authorize_invocation(state, provisional, args, values),
         :ok <- validate_invocation_approval(entry, requirement, stamp),
         {:ok, selected} <- resolve.(),
         :ok <- Options.validate_version(state.tool_authority.options, stamp) do
      {:ok, selected}
    else
      false -> {:error, :tool_declaration_changed}
      {:error, _reason} = error -> error
    end
  end

  @spec admit_and_start_invocation(state(), Invocation.t(), tuple(), map(), ToolSpec.t(), map()) ::
          {:reply, term(), state()}
  defp admit_and_start_invocation(state, invocation, key, entry, selected, declaration) do
    case Continuation.admit_tool_effect(
           state.continuation,
           invocation.request_id,
           invocation.checkpoint_id,
           invocation.call_id,
           invocation.name,
           invocation.arguments
         ) do
      {:ok, continuation} ->
        case admit_tool_effect_capture(
               state,
               %{state | continuation: continuation},
               invocation.request_id,
               invocation.checkpoint_id,
               invocation.call_id,
               invocation.name,
               invocation.arguments
             ) do
          {:reply, {:ok, store}, committed} ->
            entries =
              Map.put(
                committed.tool_authority.invocations,
                key,
                %{entry | started: true, failure: nil}
              )

            authority = %{committed.tool_authority | invocations: entries}
            # The session id names the task this invocation's edits belong to.
            reply = started_invocation(committed, selected, store, declaration)
            {:reply, reply, %{committed | tool_authority: authority}}

          {:reply, {:error, reason}, committed} ->
            entries =
              Map.put(committed.tool_authority.invocations, key, %{entry | failure: reason})

            authority = %{committed.tool_authority | invocations: entries}
            {:reply, {:error, reason}, %{committed | tool_authority: authority}}
        end

      {:error, reason} ->
        {:reply, {:refused, reason}, state}
    end
  end

  @spec invocation_declaration(state(), Invocation.t(), :pending | :admitted) ::
          {:ok, map()} | {:error, term()}
  defp invocation_declaration(state, invocation, phase \\ :pending)

  defp invocation_declaration(
         %{
           continuation: %Continuation{
             active_request: %Request{} = request,
             tool_checkpoint: %{} = checkpoint
           }
         },
         invocation,
         phase
       ) do
    with true <-
           request.request_id == invocation.request_id and
             checkpoint.request_id == invocation.request_id and
             checkpoint.checkpoint_id == invocation.checkpoint_id and
             checkpoint.epoch_id == request.epoch_id,
         %{name: name, arguments: arguments, status: status} <-
           Enum.find(checkpoint.calls, &(&1.tool_call_id == invocation.call_id)),
         true <-
           name == invocation.name and arguments == invocation.arguments and status == phase,
         %MingaAgent.Session.Prefix{schemas: schemas} <- request.prefix,
         %{} = declaration <- Enum.find(schemas, &(&1.name == name)) do
      {:ok, declaration}
    else
      _mismatch -> {:error, :tool_call_identity_mismatch}
    end
  end

  defp invocation_declaration(_state, _invocation, _phase), do: {:error, :stale_request}

  @spec live_admitted_invocation(state(), Invocation.t(), pid()) ::
          :ok | {:error, :stale_invocation}
  defp live_admitted_invocation(state, invocation, worker) do
    if live_request_accepted?(state, invocation.request_id) and not blocked_effect_state?(state),
      do: check_admitted_invocation(state, invocation, worker),
      else: {:error, :stale_invocation}
  end

  @spec check_admitted_invocation(state(), Invocation.t(), pid()) ::
          :ok | {:error, :stale_invocation}
  defp check_admitted_invocation(state, invocation, worker) do
    key = Invocation.key(invocation)

    with %{invocation: ^invocation, worker: ^worker, started: true, failure: nil} <-
           Map.get(state.tool_authority.invocations, key),
         {:ok, _declaration} <- invocation_declaration(state, invocation, :admitted) do
      :ok
    else
      _stale -> {:error, :stale_invocation}
    end
  end

  @spec reply_to_checklist_invocation(state(), Invocation.t(), pid()) :: {:reply, term(), state()}
  defp reply_to_checklist_invocation(state, invocation, worker) do
    case live_admitted_invocation(state, invocation, worker) do
      :ok -> apply_checklist_invocation(state, invocation)
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  @spec begin_question(state(), Invocation.t(), GenServer.from(), reference()) ::
          {:noreply, state()} | {:reply, {:error, term()}, state()}
  defp begin_question(
         state,
         %Invocation{name: "ask_user"} = invocation,
         {worker, _} = from,
         token
       ) do
    with :ok <- live_admitted_invocation(state, invocation, worker),
         true <-
           SubscriberLifecycle.driver_supports_questions?(state.subscriber_lifecycle) or
             {:error, :no_question_driver},
         {:ok, question} <- Question.from_arguments(invocation.arguments) do
      {question_id, state} = allocate_question_id(state)

      target = %QuestionTarget{
        session_id: state.session_id,
        request_id: invocation.request_id,
        checkpoint_id: invocation.checkpoint_id,
        tool_call_id: invocation.call_id,
        question_id: question_id
      }

      {next_input, _, _, _} = TurnExecution.pending_inputs(state.turn_execution)

      pending = %PendingQuestion{
        question: question,
        target: target,
        reply_to: from,
        monitor: Process.monitor(worker),
        queue_from: next_input
      }

      install_pending_question(state, pending, worker, token)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp begin_question(state, _invocation, _from, _token),
    do: {:reply, {:error, :stale_invocation}, state}

  @spec install_pending_question(state(), PendingQuestion.t(), pid(), reference()) ::
          {:noreply, state()} | {:reply, {:error, term()}, state()}
  defp install_pending_question(state, pending, worker, token) do
    case TurnExecution.request_question(state.turn_execution, pending) do
      {:ok, execution} ->
        send(worker, {:question_parked, token})

        state =
          %{state | turn_execution: execution}
          |> sync_external_turn_watch(execution)
          |> broadcast({:question_requested, pending.target, pending.question})

        {:noreply, state}

      {:error, reason} ->
        Process.demonitor(pending.monitor, [:flush])
        {:reply, {:error, reason}, state}
    end
  end

  @spec public_question(TurnExecution.t()) :: {QuestionTarget.t(), Question.t()} | nil
  defp public_question(execution) do
    case TurnExecution.pending_question(execution) do
      %PendingQuestion{target: target, question: question} -> {target, question}
      nil -> nil
    end
  end

  @spec respond_to_question(state(), QuestionTarget.t(), Question.response()) ::
          {:reply, :ok | {:error, :question_not_found | :invalid_answer}, state()}
  defp respond_to_question(state, target, response) do
    case TurnExecution.resolve_question(state.turn_execution, target, response) do
      {:ok, pending, outcome, execution} ->
        deliver_question_answer(state, pending, outcome, execution)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec deliver_question_answer(
          state(),
          PendingQuestion.t(),
          Question.outcome(),
          TurnExecution.t()
        ) ::
          {:reply, :ok | {:error, :question_not_found}, state()}
  defp deliver_question_answer(state, pending, outcome, execution) do
    worker = pending_question_pid(pending.reply_to)

    if Process.alive?(worker) do
      Process.demonitor(pending.monitor, [:flush])
      reply_pending_question(pending.reply_to, {:ok, outcome})

      state =
        %{state | turn_execution: execution}
        |> sync_external_turn_watch(execution)
        |> broadcast({question_resolution(outcome), pending.target})

      {:reply, :ok, state}
    else
      {:reply, {:error, :question_not_found}, interrupt_question(state)}
    end
  end

  @spec allocate_question_id(state()) :: {pos_integer(), state()}
  defp allocate_question_id(%{next_question_id: id} = state),
    do: {id, %{state | next_question_id: id + 1}}

  @spec pending_question_pid(PendingQuestion.reply_target()) :: pid()
  defp pending_question_pid({worker, _ref}) when is_pid(worker), do: worker
  defp pending_question_pid({:provider, pid, _tool_call_id}) when is_pid(pid), do: pid

  @spec reply_pending_question(
          PendingQuestion.reply_target(),
          {:ok, Question.outcome()} | {:error, term()}
        ) :: term()
  defp reply_pending_question({worker, _ref} = from, result) when is_pid(worker),
    do: GenServer.reply(from, result)

  defp reply_pending_question({:provider, pid, tool_call_id}, {:ok, outcome}) when is_pid(pid),
    do: send(pid, {:question_response, tool_call_id, outcome})

  defp reply_pending_question({:provider, pid, tool_call_id}, {:error, reason})
       when is_pid(pid) do
    if Process.alive?(pid), do: send(pid, {:question_error, tool_call_id, reason})
  end

  @spec question_resolution(Question.outcome()) :: :question_answered | :question_cancelled
  defp question_resolution({:answered, _answer}), do: :question_answered
  defp question_resolution(:cancelled), do: :question_cancelled
  defp question_resolution(:declined), do: :question_cancelled

  @spec interrupt_question(state()) :: state()
  defp interrupt_question(state) do
    case TurnExecution.interrupt_question(state.turn_execution) do
      {:interrupted, pending, execution} ->
        Process.demonitor(pending.monitor, [:flush])
        reply_pending_question(pending.reply_to, {:error, :question_interrupted})

        %{state | turn_execution: execution}
        |> sync_external_turn_watch(execution)
        |> broadcast({:question_interrupted, pending.target})

      :no_question ->
        state
    end
  end

  @spec wait_for_provider_tool_results(state(), Event.agent_end()) :: state()
  defp wait_for_provider_tool_results(%{continuation: %{tool_checkpoint: nil}} = state, ended) do
    state = interrupt_pending_approval(state)

    state =
      case TurnExecution.record_provider_end(state.turn_execution, ended) do
        {:interrupted, pending, execution} ->
          Process.demonitor(pending.monitor, [:flush])
          reply_pending_question(pending.reply_to, {:error, :question_interrupted})

          %{state | turn_execution: execution}
          |> broadcast({:question_interrupted, pending.target})

        {:ok, execution} ->
          %{state | turn_execution: execution}
      end

    schedule_external_tool_grace_timer(state)
  end

  defp wait_for_provider_tool_results(state, _ended), do: state

  # The host cannot prove how an external provider's tools settled. An expired watch stops admitting work
  # for this conversation, but only a matching terminal event can release the provider's live fence.
  @spec watch_admitted_external_turn(state(), String.t()) :: state()
  defp watch_admitted_external_turn(%{provider: provider} = state, request_id)
       when is_registered_external_provider(provider) do
    start_external_turn_progress_watch(state, request_id, state.external_turn_idle_ms)
  end

  defp watch_admitted_external_turn(state, _request_id), do: state

  @spec start_external_turn_progress_watch(state(), String.t(), pos_integer()) :: state()
  defp start_external_turn_progress_watch(state, request_id, duration) do
    deadline = System.monotonic_time(:millisecond) + duration
    ref = :erlang.start_timer(duration, self(), {:external_turn, request_id})
    %{state | external_turn_watch: {request_id, ref, {:progress, deadline}}}
  end

  @spec cancel_external_turn_watch(state()) :: state()
  defp cancel_external_turn_watch(%{external_turn_watch: {_id, ref, _kind}} = state) do
    cancel_provider_timer(ref)
    %{state | external_turn_watch: nil}
  end

  defp cancel_external_turn_watch(state), do: state

  @spec sync_external_turn_watch(state(), TurnExecution.t()) :: state()
  defp sync_external_turn_watch(
         %{external_turn_watch: {id, ref, {:progress, _}}} = state,
         execution
       ) do
    if external_turn_waiting?(state, execution) do
      cancel_provider_timer(ref)
      %{state | external_turn_watch: {id, nil, :waiting}}
    else
      state
    end
  end

  defp sync_external_turn_watch(%{external_turn_watch: {id, nil, :waiting}} = state, execution) do
    if not external_turn_waiting?(state, execution) and live_request_accepted?(state, id),
      do: start_external_turn_progress_watch(state, id, state.external_turn_idle_ms),
      else: state
  end

  defp sync_external_turn_watch(state, _execution), do: state

  @spec external_turn_waiting?(state(), TurnExecution.t()) :: boolean()
  defp external_turn_waiting?(state, execution) do
    TurnExecution.phase(execution) in [:approval_waiting, :question_waiting] or
      map_size(state.provider_help.calls) > 0 or map_size(state.save_waits) > 0
  end

  @spec awaiting_external_turn_end?(state(), String.t()) :: boolean()
  defp awaiting_external_turn_end?(%{external_turn_watch: {id, _, :ending}}, id), do: true
  defp awaiting_external_turn_end?(_state, _id), do: false

  @spec handle_live_provider_event(state(), String.t(), Event.t()) :: state()
  defp handle_live_provider_event(
         %{external_turn_watch: {id, _, _}} = state,
         id,
         %Event.AgentEnd{} = event
       ) do
    if TurnExecution.awaiting_provider_start?(state.turn_execution) do
      fail_external_turn(
        state,
        id,
        "The provider ended the turn before confirming it had started."
      )
    else
      handle_provider_event(event, cancel_external_turn_watch(state))
    end
  end

  defp handle_live_provider_event(
         %{external_turn_watch: {id, _ref, _kind}} = state,
         id,
         %Event.Error{} = event
       ) do
    state = cancel_external_turn_watch(state)
    ref = :erlang.start_timer(state.external_turn_end_ms, self(), {:external_turn, id})

    %{state | external_turn_watch: {id, ref, :ending}}
    |> interrupt_pending_approval()
    |> interrupt_question()
    |> revoke_provider_help_calls()
    |> then(&handle_provider_event(event, &1))
  end

  defp handle_live_provider_event(%{external_turn_watch: {id, _ref, _kind}} = state, id, event) do
    next = handle_provider_event(event, state)
    next = sync_external_turn_watch(next, next.turn_execution)
    refresh_external_turn_progress(next, id, event, state.turn_execution)
  end

  defp handle_live_provider_event(state, _id, event), do: handle_provider_event(event, state)

  @spec handle_ending_external_event(state(), Event.t()) :: state()
  defp handle_ending_external_event(state, %Event.AgentEnd{} = event),
    do: handle_provider_event(event, cancel_external_turn_watch(state))

  defp handle_ending_external_event(state, event), do: handle_provider_tool_result(state, event)

  @spec handle_ended_external_event(state(), Event.t()) :: state()
  defp handle_ended_external_event(state, %Event.QuestionRequest{} = event),
    do: handle_provider_event(event, state)

  defp handle_ended_external_event(state, event), do: handle_provider_tool_result(state, event)

  @spec handle_provider_tool_result(state(), Event.t()) :: state()
  defp handle_provider_tool_result(state, %Event.ToolEnd{} = event),
    do: handle_provider_event(event, state)

  defp handle_provider_tool_result(state, event), do: reject_stale_tool_approval(event, state)

  @spec refresh_external_turn_progress(state(), String.t(), Event.t(), TurnExecution.t()) ::
          state()
  defp refresh_external_turn_progress(
         %{external_turn_watch: {id, ref, {:progress, _}}} = state,
         id,
         event,
         previous
       ) do
    if external_turn_progress?(event, previous, state.turn_execution) do
      deadline = System.monotonic_time(:millisecond) + state.external_turn_idle_ms
      %{state | external_turn_watch: {id, ref, {:progress, deadline}}}
    else
      state
    end
  end

  defp refresh_external_turn_progress(state, _id, _event, _previous), do: state

  @spec external_turn_progress?(Event.t(), TurnExecution.t(), TurnExecution.t()) :: boolean()
  defp external_turn_progress?(%Event.TextDelta{delta: delta}, _, _), do: delta != ""
  defp external_turn_progress?(%Event.ThinkingDelta{delta: delta}, _, _), do: delta != ""

  defp external_turn_progress?(
         %Event.ToolUpdate{tool_call_id: id, partial_result: result},
         _,
         execution
       ),
       do: result != "" and List.keymember?(TurnExecution.active_tools(execution), id, 0)

  defp external_turn_progress?(event, previous, execution)
       when is_struct(event, Event.AgentStart) or is_struct(event, Event.ToolStart) or
              is_struct(event, Event.ToolEnd),
       do: previous != execution

  defp external_turn_progress?(_event, _previous, _execution), do: false

  @spec expire_external_turn_watch(state(), String.t(), reference()) :: state()
  defp expire_external_turn_watch(%{external_turn_watch: {id, ref, phase}} = state, id, ref)
       when is_reference(ref) do
    if live_request_accepted?(state, id),
      do: expire_current_external_turn(state, id, phase),
      else: cancel_external_turn_watch(state)
  end

  defp expire_external_turn_watch(state, _id, _ref), do: state

  @spec expire_current_external_turn(state(), String.t(), {:progress, integer()} | :ending) ::
          state()
  defp expire_current_external_turn(state, id, :ending),
    do: fail_unsettled_external_turn(state, id, @unconfirmed_provider_turn)

  defp expire_current_external_turn(state, id, {:progress, deadline}) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      start_external_turn_progress_watch(state, id, remaining)
    else
      reason = "The provider stopped reporting progress. " <> @unconfirmed_provider_turn
      fail_unsettled_external_turn(state, id, reason)
    end
  end

  @spec fail_unsettled_external_turn(state(), String.t(), String.t()) :: state()
  defp fail_unsettled_external_turn(state, id, reason),
    do: state |> put_provider_turn_fence(id) |> fail_external_turn(id, reason)

  @spec fail_external_turn(state(), String.t(), String.t()) :: state()
  defp fail_external_turn(state, id, reason) do
    CancellationGate.cancel_turn(self(), {state.session_id, id})

    state =
      state
      |> cancel_external_turn_watch()
      |> clear_send_error_recovery()
      |> mark_unsaved_active_tools()
      |> mark_provider_failed(reason)
      |> recover_interrupted_request()
      |> report_turn_error(reason)

    install_recovery_at(state, Transcript.last_entry_id(state.transcript), :open_messages)
  end

  @spec provider_turn_fenced?(state()) :: boolean()
  defp provider_turn_fenced?(%{session_id: id, provider_turn_fence: {id, _request_id}}), do: true
  defp provider_turn_fenced?(_state), do: false

  @spec put_provider_turn_fence(state(), String.t()) :: state()
  defp put_provider_turn_fence(state, request_id) do
    %{state | provider_turn_fence: {state.session_id, request_id}}
  end

  @spec fence_unconfirmed_provider(state(), String.t()) :: state()
  defp fence_unconfirmed_provider(
         %{provider: %{module: MingaAgent.Providers.Native}} = state,
         _request_id
       ),
       do: stop_provider_lifecycle(state)

  defp fence_unconfirmed_provider(state, request_id),
    do: put_provider_turn_fence(state, request_id)

  @spec settle_fenced_provider_turn(state()) :: state()
  defp settle_fenced_provider_turn(state) do
    message = "The provider confirmed that the previous turn ended. You can send a new message."

    %{state | provider_turn_fence: nil}
    |> append_system_message(message, :info)
    |> broadcast({:system_message, message, :info})
    |> notify_messages_changed()
  end

  @spec schedule_external_tool_grace_timer(state()) :: state()
  defp schedule_external_tool_grace_timer(
         %{
           provider: %ProviderLifecycle{module: module},
           continuation: %{tool_checkpoint: nil}
         } = state
       )
       when module != MingaAgent.Providers.Native do
    if TurnExecution.provider_ended?(state.turn_execution) do
      arm_external_tool_grace_timer(state, active_turn_request_id(state))
    else
      state
    end
  end

  defp schedule_external_tool_grace_timer(state), do: state

  @spec arm_external_tool_grace_timer(state(), String.t() | nil) :: state()
  defp arm_external_tool_grace_timer(
         %{external_tool_grace_timer: {_token, _ref, request_id}} = state,
         request_id
       )
       when is_binary(request_id),
       do: state

  defp arm_external_tool_grace_timer(state, request_id) when is_binary(request_id) do
    state = cancel_external_tool_grace_timer(state)
    token = make_ref()

    timer_ref =
      if state.external_tool_grace_ms == 0 do
        send(self(), {:external_tool_grace_timeout, token, request_id})
        nil
      else
        Process.send_after(
          self(),
          {:external_tool_grace_timeout, token, request_id},
          state.external_tool_grace_ms
        )
      end

    %{state | external_tool_grace_timer: {token, timer_ref, request_id}}
  end

  defp arm_external_tool_grace_timer(state, _request_id), do: state

  @spec cancel_external_tool_grace_timer(state()) :: state()
  defp cancel_external_tool_grace_timer(%{external_tool_grace_timer: nil} = state), do: state

  defp cancel_external_tool_grace_timer(
         %{external_tool_grace_timer: {_token, timer_ref, _request_id}} = state
       ) do
    if is_reference(timer_ref), do: Process.cancel_timer(timer_ref)
    %{state | external_tool_grace_timer: nil}
  end

  @spec settle_orphaned_external_tools(state(), String.t()) :: state()
  defp settle_orphaned_external_tools(state, reason_text) do
    state = cancel_external_tool_grace_timer(state)
    active = TurnExecution.active_tools(state.turn_execution)

    if TurnExecution.provider_ended?(state.turn_execution) and active != [] do
      tool_ids = Enum.map_join(active, ", ", fn {id, _name} -> id end)

      Minga.Log.warning(
        :agent,
        "[Agent.Session] settling orphaned external tool(s) after AgentEnd (#{state.provider.provider_name}): #{tool_ids}"
      )

      state =
        if Enum.any?(active, &unknown_external_tool?(state.transcript, &1)) do
          report_turn_error(
            state,
            "The provider ended without confirming all tool results. Review unfinished tools before sending a follow-up."
          )
        else
          state
        end

      reason = "Tool outcome is unknown. " <> reason_text
      Enum.reduce(active, state, &settle_orphaned_external_tool(&1, &2, reason))
    else
      state
    end
  end

  @spec unknown_external_tool?(Transcript.t(), {String.t(), String.t()}) :: boolean()
  defp unknown_external_tool?(transcript, {id, _name}) do
    case Transcript.current_tool_call(transcript, id) do
      %ToolCall{status: status} when status != :running -> false
      _not_terminal -> true
    end
  end

  @spec settle_orphaned_external_tool({String.t(), String.t()}, state(), String.t()) :: state()
  defp settle_orphaned_external_tool({id, name}, acc, reason_text) do
    event =
      case Transcript.current_tool_call(acc.transcript, id) do
        %ToolCall{status: status, terminal_reason: reason, result: result, output: output}
        when status != :running ->
          %Event.ToolEnd{
            tool_call_id: id,
            name: name,
            outcome: status,
            reason: reason,
            result: result,
            output: output,
            is_error: status != :complete
          }

        %ToolCall{result: existing} when is_binary(existing) and existing != "" ->
          %Event.ToolEnd{
            tool_call_id: id,
            name: name,
            outcome: :error,
            reason: nil,
            result: existing <> "\n\n" <> reason_text,
            is_error: true
          }

        _other ->
          %Event.ToolEnd{
            tool_call_id: id,
            name: name,
            outcome: :error,
            reason: nil,
            result: reason_text,
            is_error: true
          }
      end

    handle_provider_event(event, acc)
  end

  @spec handle_question_worker_down(state(), pid(), reference(), term()) :: state()
  defp handle_question_worker_down(state, worker, ref, reason) do
    case TurnExecution.pending_question(state.turn_execution) do
      %PendingQuestion{reply_to: {^worker, _}, monitor: ^ref} ->
        interrupt_question(state)

      %PendingQuestion{reply_to: {:provider, ^worker, _}, monitor: ^ref} ->
        interrupt_question(state)

      _other ->
        connection_dependency_down(state, worker, ref, reason)
    end
  end

  @spec apply_checklist_invocation(state(), Invocation.t()) :: {:reply, term(), state()}
  defp apply_checklist_invocation(state, %Invocation{name: "todo_read", arguments: arguments})
       when map_size(arguments) == 0 do
    {:reply, {:page, state.checklist, Persistence.enabled?(state.persistence), 0}, state}
  end

  defp apply_checklist_invocation(
         state,
         %Invocation{
           name: "todo_read",
           arguments: %{"offset" => offset, "expected_revision" => expected}
         }
       )
       when is_integer(offset) and offset in 1..100 and is_integer(expected) and expected >= 0 do
    {revision, tasks} = Checklist.snapshot(state.checklist)

    case {revision == expected, offset < length(tasks)} do
      {true, true} ->
        {:reply, {:page, state.checklist, Persistence.enabled?(state.persistence), offset}, state}

      {false, _} ->
        {:reply, {:error, {:stale_revision, revision}}, state}

      {true, false} ->
        {:reply, {:error, :invalid_checklist_offset}, state}
    end
  end

  defp apply_checklist_invocation(
         state,
         %Invocation{
           name: "todo_write",
           arguments: %{"expected_revision" => expected, "tasks" => items}
         }
       )
       when is_integer(expected) and expected >= 0 and is_list(items) do
    {revision, _tasks} = Checklist.snapshot(state.checklist)

    with true <- revision == expected or {:error, {:stale_revision, revision}},
         {:ok, resolved} <- resolve_checklist_references(state, items),
         {:ok, checklist} <- Checklist.replace(state.checklist, expected, resolved),
         {:ok, committed} <-
           persist_session_transition(%{state | checklist: checklist}) do
      response =
        {:written, expected + 1, length(items), Persistence.enabled?(committed.persistence)}

      {:reply, response, publish_checklist(committed)}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp apply_checklist_invocation(state, _invocation),
    do: {:reply, {:error, :invalid_checklist_invocation}, state}

  @spec publish_checklist(state()) :: state()
  defp publish_checklist(state) do
    {_revision, todos} = Checklist.snapshot(state.checklist)
    broadcast(state, {:todo_plan_updated, todos})
  end

  @spec resolve_checklist_references(state(), [term()]) :: {:ok, [map()]} | {:error, term()}
  defp resolve_checklist_references(state, items),
    do: resolve_checklist_references(state, items, 100, [])

  @spec resolve_checklist_references(state(), [term()], non_neg_integer(), [map()]) ::
          {:ok, [map()]} | {:error, term()}
  defp resolve_checklist_references(_state, [], _remaining, resolved),
    do: {:ok, Enum.reverse(resolved)}

  defp resolve_checklist_references(state, [item | rest], remaining, resolved)
       when remaining > 0 do
    with {:ok, item} <- resolve_checklist_reference(state, item),
         do: resolve_checklist_references(state, rest, remaining - 1, [item | resolved])
  end

  defp resolve_checklist_references(_state, _items, 0, _resolved),
    do: {:error, :invalid_checklist}

  @spec resolve_checklist_reference(state(), term()) :: {:ok, map()} | {:error, term()}
  defp resolve_checklist_reference(state, %{"result_ref" => token} = item)
       when is_binary(token) and byte_size(token) <= 140 do
    with {:ok, store} <- ensure_artifact_store(state),
         {:ok, reference} <- ArtifactStore.reference(store, token) do
      {:ok, %{item | "result_ref" => reference}}
    end
  end

  defp resolve_checklist_reference(_state, %{"result_ref" => nil} = item), do: {:ok, item}

  defp resolve_checklist_reference(_state, %{"result_ref" => _invalid}),
    do: {:error, :invalid_checklist}

  defp resolve_checklist_reference(_state, item) when is_map(item), do: {:ok, item}
  defp resolve_checklist_reference(_state, _item), do: {:error, :invalid_checklist}

  @spec fetch_prepared_invocation(state(), Invocation.t(), pid()) ::
          {:ok, map()} | {:error, term()}
  defp fetch_prepared_invocation(state, invocation, worker) do
    case Map.get(state.tool_authority.invocations, Invocation.key(invocation)) do
      %{invocation: ^invocation, worker: ^worker, started: false, failure: nil} = entry ->
        {:ok, entry}

      _missing_or_started ->
        {:error, :invocation_not_eligible}
    end
  end

  @spec resolve_invocation(state(), map(), String.t()) ::
          {:ok, ToolSpec.t(), term(), map()} | {:error, term()}
  defp resolve_invocation(state, %{source: {:local, name}}, name) do
    GenServer.call(ProviderLifecycle.pid(state.provider), {:resolve_local_tool, name})
  end

  defp resolve_invocation(state, _declaration, name) do
    with {:ok, spec, registration} <-
           ToolRegistry.resolve_execution(state.tool_authority.registry, name) do
      tool = ReqLLMAdapter.tool(spec, :registry)
      {:ok, spec, registration, ReqLLMAdapter.declaration(tool)}
    end
  end

  @spec authorize_invocation(state(), ToolSpec.t(), map(), map()) ::
          {:ok, :ready | :approval_required} | {:error, term()}
  defp authorize_invocation(
         state,
         spec,
         args,
         %{
           agent_tool_permissions: permissions,
           agent_tool_approval: approval,
           agent_destructive_tools: destructive
         } = values
       )
       when (is_map(permissions) or is_nil(permissions)) and
              approval in [:none, :all, :destructive] and is_list(destructive) do
    # A command-backed tool that would run unconfined (sandbox unavailable,
    # the shell command is excluded, or it asked to run unconfined) is treated as destructive,
    # so it asks under `:destructive` even when it only reads.
    # A confined shell command that asks for nothing beyond the sandbox's defaults is not destructive:
    # the sandbox carries the safety, as in Claude Code's sandboxed auto-allow and Codex's on-request mode.
    # `:none` still means no prompts, and an explicit per-tool permission still wins.
    unconfined = unconfined_run(spec.name, args, values, state.sandbox_backend)
    sandboxed? = Map.get(values, :agent_sandbox_enabled) == true and unconfined == nil

    destructive_call? =
      unconfined != nil or
        MingaAgent.Tools.destructive?(spec.name, args, destructive, sandboxed: sandboxed?)

    protected? =
      classify_session_call(state, spec.name, args, effect: spec.effect) != :clear

    with :ok <- unsandboxed_allowed(spec, args, values) do
      authorize_mode(state, spec, args, permissions, approval, destructive_call?, protected?)
    end
  end

  defp authorize_invocation(_state, _spec, _args, _invalid), do: {:error, :options_unavailable}

  # Claude Code's `allowUnsandboxedCommands: false`: a request to run without the sandbox is refused before asking,
  # and the model is told to work within it.
  @spec unsandboxed_allowed(ToolSpec.t(), map(), map()) ::
          :ok | {:error, :unsandboxed_commands_disabled}
  defp unsandboxed_allowed(%ToolSpec{name: "shell"}, %{"unconfined" => true}, %{
         agent_sandbox_enabled: true,
         agent_allow_unsandboxed_commands: false
       }),
       do: {:error, :unsandboxed_commands_disabled}

  defp unsandboxed_allowed(_spec, _args, _values), do: :ok

  @spec authorize_mode(state(), ToolSpec.t(), map(), map() | nil, atom(), boolean(), boolean()) ::
          {:ok, :ready | :approval_required} | {:error, term()}
  defp authorize_mode(state, spec, args, permissions, approval, destructive_call?, protected?) do
    case {state.tool_authority.read_only?, TurnExecution.mode(state.turn_execution)} do
      {true, _mode} ->
        if MingaAgent.Tools.read_only_name?(spec.name),
          do: tool_policy(spec, permissions, approval, destructive_call?, protected?),
          else: {:error, :read_only_session}

      {false, :plan} ->
        if MingaAgent.Tool.PlanMode.blocked?(spec.name, args),
          do: {:error, :plan_mode},
          else: tool_policy(spec, permissions, approval, destructive_call?, protected?)

      {false, :exec} ->
        tool_policy(spec, permissions, approval, destructive_call?, protected?)
    end
  end

  # How this call would run without the sandbox:
  # `{:unavailable, reason}` when no backend can confine it and the user has not asked for refusal,
  # `:requested` when it is a shell command that asked to run unconfined,
  # `:excluded` when it is a shell command the user listed in `:agent_sandbox_excluded_commands`,
  # and `nil` when it is confined, refused, not command-backed, or the sandbox is off.
  @spec unconfined_run(String.t(), map(), map(), module() | nil) ::
          {:unavailable, String.t()} | :excluded | :requested | :checking | nil
  defp unconfined_run(name, args, values, sandbox_backend) do
    cond do
      Map.get(values, :agent_sandbox_enabled) != true ->
        nil

      not MingaAgent.Tools.command_backed?(name) ->
        nil

      name == "shell" and Map.get(args, "unconfined") == true ->
        :requested

      excluded_shell?(name, args, values) ->
        :excluded

      Map.get(values, :agent_sandbox_fail_if_unavailable) == true ->
        nil

      true ->
        # Never probe here: this runs inside the Session, and a probe can block for seconds.
        # Until the first probe has finished the call is treated as unconfined, and its authorization
        # follows the configured approval policy, but nothing is announced.
        opts =
          if sandbox_backend, do: [enabled: true, backend: sandbox_backend], else: [enabled: true]

        case SandboxResolver.cached_unavailable_reason(opts) do
          {:ok, nil} -> nil
          {:ok, reason} -> {:unavailable, reason}
          :unknown -> :checking
        end
    end
  end

  @spec excluded_shell?(String.t(), map(), map()) :: boolean()
  defp excluded_shell?("shell", %{"command" => command}, values)
       when is_binary(command) do
    SandboxPolicy.excluded_command?(
      %SandboxPolicy{
        workspace: "/",
        excluded_commands: Map.get(values, :agent_sandbox_excluded_commands, [])
      },
      command
    )
  end

  defp excluded_shell?(_spec, _args, _values), do: false

  # ── Shell approval offers and trust rules ─────────────────────────────────

  # What a shell approval is judged against and what its card offers.
  # With the sandbox on, the card names the access the command runs with, and when rules apply
  # (`:destructive` approval and no per-tool permission for shell, which always wins)
  # it offers the rules that would trust this kind of command.
  # Everything else keeps the standard card and exact-command trust, as before rules existed.
  @spec approval_terms(state(), Event.ToolApproval.t()) ::
          {TurnExecution.rule_context(), Offer.t()}
  defp approval_terms(_state, %Event.ToolApproval{name: "move_to_project"} = event),
    do: {nil, ToolApproval.move_offer(event.move_binding, event.args)}

  defp approval_terms(state, %Event.ToolApproval{} = event) do
    classification =
      classify_session_call(state, event.name, event.args, [], event.working_directory)

    {rule_context, offer} = base_approval_terms(state, event)

    case classification do
      :clear ->
        {rule_context, offer}

      {:protected, match} ->
        lines = ProtectedPaths.approval_lines(match) ++ offer.access_lines
        {%{protected?: true}, Offer.single_request(lines)}

      {:ambiguous, lines} ->
        {%{protected?: true}, Offer.single_request(lines ++ offer.access_lines)}
    end
  end

  @spec base_approval_terms(state(), Event.ToolApproval.t()) ::
          {TurnExecution.rule_context(), Offer.t()}
  defp base_approval_terms(
         state,
         %Event.ToolApproval{name: "shell", args: %{"command" => command} = args} = event
       )
       when is_binary(command) do
    with {:ok, values, _stamp} <-
           Options.read_versioned(state.tool_authority.options, @authorization_options),
         :sandboxed <- sandbox_setting(values),
         {:ok, {requested, reason}} <- Access.from_args(args) do
      shell_approval_terms(state, event, command, {requested, reason}, values)
    else
      _sandbox_off_or_unreadable -> {nil, Offer.standard()}
    end
  end

  defp base_approval_terms(_state, _event), do: {nil, Offer.standard()}

  @spec sandbox_setting(map()) :: :sandboxed | :off
  defp sandbox_setting(%{agent_sandbox_enabled: true}), do: :sandboxed
  defp sandbox_setting(_values), do: :off

  @spec shell_approval_terms(
          state(),
          Event.ToolApproval.t(),
          String.t(),
          Access.request(),
          map()
        ) :: {TurnExecution.rule_context(), Offer.t()}
  defp shell_approval_terms(state, event, command, {requested, reason}, values) do
    home = System.get_env("HOME")
    root = session_root(state)
    workspace = event.working_directory || root || "/"
    cause = unconfined_cause(unconfined_run("shell", event.args, values, state.sandbox_backend))

    access =
      if cause,
        do: Access.unconfined(),
        else: SandboxPolicy.normalize_access(requested, workspace, home)

    if Access.default?(access) do
      # Nothing beyond the sandbox's defaults: it asks only because a setting says so (approval `:all`,
      # or a per-tool permission), and the standard card with exact-command trust answers it.
      {nil, Offer.standard()}
    else
      escalation_terms(state, command, access, {reason, cause, home}, values)
    end
  end

  @spec escalation_terms(
          state(),
          String.t(),
          Access.t(),
          {String.t(), Offer.unconfined_cause(), String.t() | nil},
          map()
        ) :: {TurnExecution.rule_context(), Offer.t()}
  defp escalation_terms(state, command, access, {reason, cause, home}, values) do
    offer_opts = [
      access: access,
      reason: reason,
      unconfined: cause,
      rerun: rerun_kind(state, command, access),
      home: home
    ]

    if rules_apply?(values) do
      rule_root = project_rule_root(state)
      rules_opts = project_rules_opts(state)
      project_rules = project_rules(rule_root, rules_opts)
      trusted = TurnExecution.session_rules(state.turn_execution) ++ project_rules
      project_root = if ProjectRules.savable?(rule_root, rules_opts), do: rule_root

      offer =
        Offer.shell([
          {:rules, ShellRules.uncovered_rules(command, access, trusted)},
          {:project_root, project_root} | offer_opts
        ])

      {%{access: access, project_rules: project_rules}, offer}
    else
      {nil, Offer.shell([{:rules, :not_applicable} | offer_opts])}
    end
  end

  @spec rules_apply?(map()) :: boolean()
  defp rules_apply?(%{agent_tool_approval: :destructive} = values) do
    case Map.get(values, :agent_tool_permissions) do
      permissions when is_map(permissions) ->
        not Map.has_key?(permissions, "shell") and not Map.has_key?(permissions, :shell)

      _none ->
        true
    end
  end

  defp rules_apply?(_values), do: false

  @spec unconfined_cause({:unavailable, String.t()} | :excluded | :requested | :checking | nil) ::
          Offer.unconfined_cause()
  defp unconfined_cause(nil), do: nil
  defp unconfined_cause(:requested), do: :requested
  defp unconfined_cause(:excluded), do: :excluded
  defp unconfined_cause(_unavailable_or_checking), do: :unavailable

  @spec session_root(state()) :: String.t() | nil
  defp session_root(%{working_folder: nil}), do: nil
  defp session_root(%{working_folder: folder}), do: MingaAgent.WorkingFolder.root(folder)

  # Scratch and unavailable folders never load, offer, or save project-local shell trust rules.
  @spec project_rule_root(state()) :: String.t() | nil
  defp project_rule_root(%{working_folder: folder}) do
    if MingaAgent.WorkingFolder.project_config_allowed?(folder),
      do: MingaAgent.WorkingFolder.root(folder)
  end

  @spec project_rules_opts(state()) :: [ProjectRules.option()]
  defp project_rules_opts(%{tool_authority: %{consent_store: store}}) when is_binary(store),
    do: [store_path: store]

  defp project_rules_opts(_state), do: []

  @spec project_rules(String.t() | nil, [ProjectRules.option()]) :: [
          MingaAgent.ShellRules.Rule.t()
        ]
  defp project_rules(nil, _opts), do: []

  defp project_rules(root, opts) do
    case ProjectRules.load(root, opts) do
      {:ok, rules} ->
        rules

      {:error, reason} ->
        Minga.Log.warning(
          :agent,
          "Shell trust rules for #{root} were not loaded: #{inspect(reason)}"
        )

        []
    end
  end

  # The card for a command the sandbox just blocked says it is a rerun, when the rerun asks for more access.
  @spec rerun_kind(state(), String.t(), Access.t()) :: SandboxDenial.kind() | nil
  defp rerun_kind(%{sandbox_denial: {command, kind}}, command, access) do
    if Access.default?(access), do: nil, else: kind
  end

  defp rerun_kind(_state, _command, _access), do: nil

  # A card was shown for the rerun, so the denial has been offered once and is not offered again.
  @spec forget_sandbox_denial(state(), Event.ToolApproval.t()) :: state()
  defp forget_sandbox_denial(
         %{sandbox_denial: {command, _kind}} = state,
         %Event.ToolApproval{args: %{"command" => command}}
       ),
       do: %{state | sandbox_denial: nil}

  defp forget_sandbox_denial(state, _event), do: state

  @spec note_sandbox_denial(state(), ToolCall.t(), Event.ToolEnd.t()) :: state()
  defp note_sandbox_denial(
         state,
         %ToolCall{name: "shell", args: %{"command" => command}},
         %Event.ToolEnd{result: result}
       )
       when is_binary(command) and is_binary(result) do
    case SandboxDenial.reported_kind(result) do
      nil -> state
      kind -> %{state | sandbox_denial: {command, kind}}
    end
  end

  defp note_sandbox_denial(state, _tool, _event), do: state

  # "Always for this project": the rule is saved to the project's rules file. The call is approved either way,
  # and the rule is trusted for the session; if it cannot be saved the user is told it lasts only for this session.
  @spec save_project_rules(approval_resolution()) :: approval_resolution()
  defp save_project_rules(
         {state, %ToolApproval{offer: %Offer{project_root: root, rules: rules}} = approval,
          :approve_rule_project}
       )
       when is_binary(root) do
    state =
      if project_rule_root(state) == root do
        case ProjectRules.add(root, rules, project_rules_opts(state)) do
          {:ok, _saved} ->
            append_system_message(
              state,
              "Saved for this project: #{ShellRules.describe(rules)} runs without asking (#{Minga.UserPaths.collapse_home(ProjectRules.path(root))}).",
              :info
            )

          {:error, reason} ->
            append_system_message(
              state,
              "Could not save the rule for this project (#{inspect(reason)}). #{ShellRules.describe(rules)} is trusted for this session only.",
              :error
            )
        end
      else
        state
      end

    {state, approval, :approve_rule_project}
  end

  defp save_project_rules(resolution), do: resolution

  @spec tool_policy(ToolSpec.t(), map() | nil, atom(), boolean(), boolean()) ::
          {:ok, :ready | :approval_required} | {:error, term()}
  defp tool_policy(spec, permissions, _approval, _destructive_call?, true) do
    case Map.get(permissions || %{}, spec.name) do
      permission when permission in [:deny, "deny"] ->
        {:error, :permission_denied}

      permission when permission in [nil, :allow, "allow", :ask, "ask"] ->
        if registry_approval(spec) == :deny,
          do: {:error, :tool_denied},
          else: {:ok, :approval_required}

      _invalid ->
        {:error, :invalid_tool_permission}
    end
  end

  defp tool_policy(
         %ToolSpec{source: :builtin, name: name},
         permissions,
         _approval,
         _destructive_call?,
         false
       )
       when name in ["set_worktree", "move_to_project"] do
    case Map.get(permissions || %{}, name) do
      permission when permission in [:deny, "deny"] ->
        {:error, :permission_denied}

      permission when permission in [nil, :allow, "allow", :ask, "ask"] ->
        {:ok, :approval_required}

      _invalid ->
        {:error, :invalid_tool_permission}
    end
  end

  defp tool_policy(spec, permissions, approval, destructive_call?, false) do
    case Map.get(permissions || %{}, spec.name) do
      permission when permission in [:deny, "deny"] -> {:error, :permission_denied}
      permission when permission in [:allow, "allow"] -> {:ok, :ready}
      permission when permission in [:ask, "ask"] -> {:ok, :approval_required}
      nil -> default_tool_policy(spec, approval, destructive_call?)
      _invalid -> {:error, :invalid_tool_permission}
    end
  end

  @spec ensure_worktree_views(state()) :: state()
  defp ensure_worktree_views(%{tool_authority: %{worktree_views: views}} = state)
       when is_list(views),
       do: state

  defp ensure_worktree_views(state) do
    views = discover_session_worktree_views(state)
    put_in(state, [:tool_authority, :worktree_views], views)
  end

  @spec invalidate_session_worktree_views(state()) :: state()
  defp invalidate_session_worktree_views(state),
    do: put_in(state, [:tool_authority, :worktree_views], nil)

  @spec discover_session_worktree_views(state()) :: WorktreeScope.t()
  defp discover_session_worktree_views(state) do
    root = effective_working_root(state) || session_root(state)
    origin = session_origin_view(state, root)

    case origin do
      %ProjectView{} = view ->
        siblings = WorktreeScope.discover(view, state.tool_authority.git_backend)

        [view | siblings]
        |> Enum.uniq_by(& &1.project_root)

      nil ->
        []
    end
  end

  @spec session_origin_view(state(), String.t() | nil) :: ProjectView.t() | nil
  defp session_origin_view(
         %{tool_authority: %{initial_project_view: %ProjectView{} = view}},
         _root
       ),
       do: view

  defp session_origin_view(state, root) when is_binary(root) and root != "" do
    if MingaAgent.WorkingFolder.project_config_allowed?(state.working_folder) and
         File.dir?(root) do
      case ProjectView.direct(root) do
        {:ok, view} -> view
        {:error, _reason} -> nil
      end
    end
  end

  defp session_origin_view(_state, _root), do: nil

  @spec effective_working_root(state()) :: String.t() | nil
  defp effective_working_root(state) do
    case effective_working_folder(state) do
      nil -> nil
      folder -> MingaAgent.WorkingFolder.root(folder)
    end
  end

  @spec session_tool_context(state(), String.t() | nil, String.t() | nil) ::
          ToolContext.t() | nil
  defp session_tool_context(state, extra_root \\ nil, tool_name \\ nil) do
    root = effective_working_root(state) || session_root(state) || extra_root
    views = state.tool_authority.worktree_views || discover_session_worktree_views(state)

    if is_binary(root) and root != "" do
      active_view =
        Enum.find(views, &(&1.project_root == root)) ||
          case ProjectView.direct(root) do
            {:ok, view} -> view
            {:error, _reason} -> nil
          end

      metadata =
        %{worktree_views: views}
        |> maybe_attach_session_mcp_cwds(state, tool_name)

      ToolContext.new(
        project_root: root,
        project_view: active_view,
        git_backend: state.tool_authority.git_backend,
        metadata: metadata
      )
    end
  end

  @spec maybe_attach_session_mcp_cwds(map(), state(), String.t() | nil) :: map()
  defp maybe_attach_session_mcp_cwds(metadata, state, "call_mcp_tool") do
    cwds = fetch_session_mcp_cwds(state)
    if is_map(cwds), do: Map.put(metadata, :mcp_server_cwds, cwds), else: metadata
  end

  defp maybe_attach_session_mcp_cwds(metadata, _state, _tool_name), do: metadata

  @spec fetch_session_mcp_cwds(state()) :: %{String.t() => String.t() | nil} | nil
  defp fetch_session_mcp_cwds(state) do
    case ProviderLifecycle.pid(state.provider) do
      pid when is_pid(pid) ->
        try do
          GenServer.call(pid, :mcp_server_cwds)
        catch
          :exit, _reason -> nil
        end

      _not_running ->
        nil
    end
  end

  @spec classify_session_call(
          state(),
          String.t(),
          map(),
          [ProtectedPaths.option()],
          String.t() | nil
        ) :: {:protected, ProtectedPaths.match()} | {:ambiguous, [String.t()]} | :clear
  defp classify_session_call(state, tool_name, args, extra_opts, extra_root \\ nil) do
    opts = Keyword.merge(protected_path_context(state, extra_root), extra_opts)

    case session_tool_context(state, extra_root, tool_name) do
      %ToolContext{} = ctx ->
        ToolContext.classify_call(ctx, tool_name, args, opts)

      nil ->
        case ProtectedPaths.for_tool_call(tool_name, args, opts) do
          %{} = match -> {:protected, match}
          nil -> :clear
        end
    end
  end

  @spec protected_path_context(state(), String.t() | nil) :: [ProtectedPaths.option()]
  defp protected_path_context(state, extra_root \\ nil) do
    views = state.tool_authority.worktree_views || []
    view_roots = Enum.map(views, & &1.project_root)

    roots =
      ([effective_working_root(state), session_root(state), extra_root] ++ view_roots)
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    base =
      case roots do
        [primary | _] -> [project_root: primary, roots: roots]
        [] -> [roots: []]
      end

    Keyword.merge(base, state.tool_authority.protected_path_opts)
  end

  @spec unauthorized_protected_workspace_edit(state(), Invocation.t(), [String.t()]) ::
          :ok | {:error, {:protected_path, String.t(), String.t()}}
  defp unauthorized_protected_workspace_edit(state, invocation, paths) do
    ctx = protected_path_context(state)
    tool_ctx = session_tool_context(state)
    entry = Map.get(state.tool_authority.invocations, Invocation.key(invocation))
    approved_path = resolve_session_path(tool_ctx, approved_invocation_path(entry))

    Enum.reduce_while(paths, :ok, fn path, :ok ->
      resolved_path = resolve_session_path(tool_ctx, path)
      check_workspace_edit_path(resolved_path, approved_path, ctx)
    end)
  end

  @spec resolve_session_path(ToolContext.t() | nil, String.t() | nil) :: String.t() | nil
  defp resolve_session_path(_tool_ctx, nil), do: nil
  defp resolve_session_path(nil, path), do: path

  defp resolve_session_path(%ToolContext{} = tool_ctx, path) do
    {_routed, resolved} = ToolContext.for_path(tool_ctx, path)
    resolved
  end

  @spec check_workspace_edit_path(String.t(), String.t() | nil, [ProtectedPaths.option()]) ::
          {:cont, :ok} | {:halt, {:error, {:protected_path, String.t(), String.t()}}}
  defp check_workspace_edit_path(path, approved_path, ctx) do
    case ProtectedPaths.classify(path, ctx) do
      nil ->
        {:cont, :ok}

      match ->
        if ProtectedPaths.same_target?(approved_path, path, ctx),
          do: {:cont, :ok},
          else: {:halt, {:error, {:protected_path, path, match.effect}}}
    end
  end

  @spec approved_invocation_path(map() | nil) :: String.t() | nil
  defp approved_invocation_path(%{approved: true, invocation: %{arguments: args}})
       when is_map(args) do
    args
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> Map.get("path")
  end

  defp approved_invocation_path(_entry), do: nil

  @spec default_tool_policy(ToolSpec.t(), atom(), boolean()) ::
          {:ok, :ready | :approval_required} | {:error, term()}
  defp default_tool_policy(spec, approval, destructive_call?) do
    case registry_approval(spec) do
      :deny ->
        {:error, :tool_denied}

      level ->
        default_policy_requirement(
          spec,
          approval,
          level == :ask or destructive_call?
        )
    end
  end

  @spec registry_approval(ToolSpec.t()) :: ToolSpec.approval_level() | nil
  defp registry_approval(%ToolSpec{source: :builtin}), do: nil
  defp registry_approval(%ToolSpec{source: {:bundle, _}}), do: nil
  defp registry_approval(%ToolSpec{approval_level: level}), do: level

  @spec default_policy_requirement(ToolSpec.t(), atom(), boolean()) ::
          {:ok, :ready | :approval_required}
  defp default_policy_requirement(_spec, :none, _destructive?), do: {:ok, :ready}

  defp default_policy_requirement(spec, :all, false) do
    if MingaHelp.canonical_read_only?(spec),
      do: {:ok, :ready},
      else: {:ok, :approval_required}
  end

  defp default_policy_requirement(_spec, :all, true), do: {:ok, :approval_required}
  defp default_policy_requirement(_spec, :destructive, true), do: {:ok, :approval_required}
  defp default_policy_requirement(_spec, :destructive, false), do: {:ok, :ready}

  @spec validate_invocation_approval(map(), atom(), Options.version_stamp()) ::
          :ok | {:error, term()}
  defp validate_invocation_approval(
         %{requirement: :approval_required, approved: true, stamp: stamp},
         _requirement,
         stamp
       ),
       do: :ok

  defp validate_invocation_approval(%{requirement: :ready}, :ready, _stamp), do: :ok
  defp validate_invocation_approval(_entry, _requirement, _stamp), do: {:error, :approval_changed}

  @spec approve_prepared_invocation(approval_resolution()) :: approval_resolution()
  defp approve_prepared_invocation({state, approval, decision}) do
    entries =
      Map.new(state.tool_authority.invocations, fn {key, entry} ->
        case entry do
          %{
            worker: worker,
            invocation: %{call_id: call_id, name: name, arguments: args},
            started: false
          }
          when worker == approval.reply_to and call_id == approval.tool_call_id and
                 name == approval.name and args == approval.args ->
            {key, %{entry | approved: decision != :reject, move_binding: approval.move_binding}}

          _other ->
            {key, entry}
        end
      end)

    state = %{state | tool_authority: %{state.tool_authority | invocations: entries}}

    state =
      case Enum.find(state.provider_help.calls, fn {_ticket, entry} ->
             approval.name == @provider_help_name and entry.worker == approval.reply_to and
               entry.call_id == approval.tool_call_id and entry.arguments == approval.args and
               not entry.started
           end) do
        {ticket, entry} ->
          put_provider_help_call(state, ticket, %{entry | approved: decision != :reject})

        nil ->
          state
      end

    {state, approval, decision}
  end

  @spec begin_approved_tool_execution(approval_resolution()) :: approval_resolution()
  defp begin_approved_tool_execution({_state, _approval, :reject} = resolution), do: resolution

  defp begin_approved_tool_execution({state, approval, decision})
       when decision in @approval_decisions do
    transcript =
      Transcript.update_tool_call(
        state.transcript,
        approval.tool_call_id,
        &ToolCall.approve_execution/1
      )

    {%{state | transcript: transcript}, approval, decision}
  end

  @spec revise_tool_policy(state(), TurnExecution.t()) :: state()
  defp revise_tool_policy(state, execution) do
    %{
      state
      | turn_execution: execution,
        tool_authority: %{state.tool_authority | revision: make_ref()}
    }
  end

  @spec ensure_artifact_store(state()) :: {:ok, GenServer.server()} | {:error, term()}
  defp ensure_artifact_store(%{artifact_runtime: nil, session_id: session_id}),
    do: ArtifactStores.ensure_record(session_id)

  defp ensure_artifact_store(%{
         artifact_runtime: %ArtifactRuntime{} = runtime,
         session_id: session_id
       }),
       do: ArtifactStores.ensure_record(session_id, runtime)

  @spec reply_to_seed_messages(state(), [seed_message()], [ReqLLM.Message.t()]) ::
          {:reply, term(), state()}
  defp reply_to_seed_messages(state, _messages, []), do: {:reply, :ok, state}

  defp reply_to_seed_messages(state, messages, model_messages) do
    candidate = append_msgs(state, Enum.map(messages, &seed_payload/1))
    transcript_id = Transcript.last_entry_id(candidate.transcript)

    case Continuation.seed_messages(state.continuation, model_messages, transcript_id) do
      {:ok, continuation} -> commit_seed_messages(state, candidate, continuation)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @spec commit_seed_messages(state(), state(), Continuation.t()) :: {:reply, term(), state()}
  defp commit_seed_messages(state, candidate, continuation) do
    case commit_conversation_transition(state, %{candidate | continuation: continuation}) do
      {:ok, committed} ->
        {:reply, :ok, committed}

      {:error, reason, failed} ->
        {:reply, {:error, {:conversation_persistence_failed, reason}}, failed}
    end
  end

  @spec copy_legacy_session(state(), String.t()) ::
          {:ok, SessionStore.session_data()} | {:error, term()}
  defp copy_legacy_session(state, source_id) do
    notice =
      "Imported legacy display history. Continuation is reconstructed and may omit provider signatures, tool groups, or attachments; the original record was preserved."

    with {:ok, legacy_data} <-
           SessionStore.load_legacy(source_id, state.session_store_dir, notice) do
      imported = Map.delete(%{legacy_data | id: legacy_import_id(source_id)}, :memory)

      case SessionStore.save(imported, state.session_store_dir, artifact_store_opts(state)) do
        :ok -> {:ok, imported}
        {:error, reason} -> {:error, {:legacy_import_persistence_failed, reason}}
      end
    end
  end

  # ── Branch navigation ───────────────────────────────────────────────────────
  #
  # A move to another branch runs at once, unless the user asked for a summary of the branch
  # being left or a PreBranchSwitch hook is configured. Then the hook and the summary request run
  # in a task in the compaction slot, so turns wait behind it as they wait behind a compaction,
  # and the move happens only when the task succeeds, over the exact history it summarized.

  @spec navigate_branch(state(), branch_target(), [branch_option()]) :: {:reply, term(), state()}
  defp navigate_branch(state, target, opts) do
    case branch_blocker(state) do
      :ok -> execute_branch_navigation(state, target, opts)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @spec branch_blocker(state()) :: :ok | {:error, term()}
  defp branch_blocker(%{compaction: %{}}),
    do: {:error, "A compaction or branch summary is running. Move when it finishes."}

  defp branch_blocker(%{continuation: %Continuation{tool_checkpoint: %{}} = continuation} = state) do
    if Continuation.interrupted_checkpoint?(continuation) or
         is_nil(continuation.active_request) or
         effect_persistence_failed?(state),
       do: {:error, :effect_reconciliation_required},
       else: {:error, :request_active}
  end

  defp branch_blocker(state) do
    cond do
      effect_persistence_failed?(state) ->
        {:error, :effect_reconciliation_required}

      not is_nil(state.admission) or
        TurnExecution.active?(state.turn_execution) or
          not is_nil(state.continuation.active_request) ->
        {:error, :request_active}

      true ->
        :ok
    end
  end

  @spec execute_branch_navigation(state(), branch_target(), [branch_option()]) ::
          {:reply, term(), state()}
  defp execute_branch_navigation(state, target, opts) do
    hooks = branch_switch_hooks(state)
    display_turn = Keyword.get(opts, :display_turn)

    with :ok <- validate_branch_expectation(state, Keyword.get(opts, :expected)),
         {:ok, abandoned} <- abandoned_messages(state, target) do
      preparation = branch_preparation(state, abandoned, Keyword.get(opts, :summarize, false))

      if hooks == [] and is_nil(preparation),
        do: move_to_branch(state, target, &{:ok, &1}, display_turn),
        else:
          start_branch_switch(
            state,
            target,
            preparation,
            Keyword.get(opts, :instructions),
            hooks,
            display_turn
          )
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec validate_branch_expectation(state(), branch_expectation() | nil) ::
          :ok | {:error, String.t()}
  defp validate_branch_expectation(_state, nil), do: :ok

  defp validate_branch_expectation(state, %{} = expected) do
    raw_entries = Transcript.messages_with_ids(state.transcript)
    {entry_count, last_id} = entry_count_and_last_id(raw_entries)

    if state.continuation.revision == expected.revision and
         entry_count == expected.entry_count and
         last_id == expected.last_entry_id and
         entry_id_at?(raw_entries, expected.entry_index, expected.entry_id) and
         entry_id_at?(raw_entries, expected.boundary_index, expected.boundary_id) do
      :ok
    else
      {:error, Branch.stale_notice()}
    end
  end

  @spec entry_count_and_last_id([{pos_integer(), Message.t()}]) ::
          {non_neg_integer(), pos_integer() | nil}
  defp entry_count_and_last_id(entries) do
    Enum.reduce(entries, {0, nil}, fn {id, _message}, {count, _last} ->
      {count + 1, id}
    end)
  end

  @spec entry_id_at?([{pos_integer(), Message.t()}], non_neg_integer(), pos_integer()) ::
          boolean()
  defp entry_id_at?(entries, index, expected_id) do
    match?({^expected_id, _message}, Enum.at(entries, index))
  end

  # What a requested summary covers, or nil when none was asked for or the branch holds nothing to summarize.
  @spec branch_preparation(state(), [ReqLLM.Message.t()], boolean()) ::
          BranchSummary.Preparation.t() | nil
  defp branch_preparation(_state, _abandoned, false), do: nil

  defp branch_preparation(state, abandoned, true) do
    case BranchSummary.prepare(abandoned, context_window(state)) do
      {:ok, preparation} -> preparation
      {:error, :nothing_to_summarize} -> nil
    end
  end

  @spec branch_switch_hooks(state()) :: [MingaAgent.Hooks.Hook.t()]
  defp branch_switch_hooks(%{hooks_enabled?: false}), do: []

  defp branch_switch_hooks(state) do
    Enum.filter(lifecycle_hooks(state), &MingaAgent.Hooks.Hook.matches?(&1, :pre_branch_switch))
  end

  # The model messages of the branch being left: those after the longest prefix the current
  # history shares with the target's, without any provider compaction's opaque payload.
  @spec abandoned_messages(state(), branch_target()) ::
          {:ok, [ReqLLM.Message.t()]} | {:error, term()}
  defp abandoned_messages(state, target) do
    with {:ok, target_messages} <- target_messages(state, target) do
      current = state.continuation.messages
      shared = shared_prefix_length(current, target_messages, 0)
      {:ok, current |> Enum.drop(shared) |> PortableHistory.view(nil)}
    end
  end

  @spec resolve_turn_branch_point(
          [{{pos_integer(), Message.t()}, non_neg_integer()}],
          MapSet.t(pos_integer()),
          non_neg_integer(),
          pos_integer()
        ) :: {:ok, non_neg_integer(), pos_integer()} | {:error, String.t()}
  defp resolve_turn_branch_point(entries, boundaries, entry_index, entry_id) do
    case Enum.drop(entries, entry_index) do
      [{{^entry_id, _message}, ^entry_index} = head | rest] ->
        turn_entries = [head | Enum.take_while(rest, &(not turn_start_message?(&1)))]
        latest_boundary_index(turn_entries, boundaries)

      _mismatch ->
        {:error, Branch.stale_notice()}
    end
  end

  @spec latest_boundary_index(
          [{{pos_integer(), Message.t()}, non_neg_integer()}],
          MapSet.t(pos_integer())
        ) :: {:ok, non_neg_integer(), pos_integer()} | {:error, String.t()}
  defp latest_boundary_index(turn_entries, boundaries) do
    result =
      turn_entries
      |> Enum.reverse()
      |> Enum.find_value(fn {{id, _message}, idx} ->
        if MapSet.member?(boundaries, id), do: {:ok, idx, id}
      end)

    result || {:error, "This turn has no completed branch point yet."}
  end

  @spec turn_start_message?({{pos_integer(), Message.t()}, non_neg_integer()}) :: boolean()
  defp turn_start_message?({{_id, {:user, _text}}, _idx}), do: true
  defp turn_start_message?({{_id, {:user, _text, _attachments}}, _idx}), do: true
  defp turn_start_message?(_entry), do: false

  @spec target_messages(state(), branch_target()) ::
          {:ok, [ReqLLM.Message.t()]} | {:error, term()}
  defp target_messages(state, {:turn, turn_index}) do
    with {:ok, transcript, branch} <-
           Transcript.branch_at(state.transcript, turn_index, DateTime.utc_now()),
         [{selected_id, _message} | _rest] <-
           transcript |> Transcript.messages_with_ids() |> Enum.reverse(),
         {:ok, continuation} <-
           Continuation.branch_at(state.continuation, branch.name, selected_id) do
      {:ok, continuation.messages}
    end
  end

  defp target_messages(state, {:branch, branch_index}) do
    with :ok <- validate_branch_switch(state),
         %Branch{name: name} <- Enum.at(Transcript.branches(state.transcript), branch_index - 1),
         {:ok, continuation} <- Continuation.switch_branch(state.continuation, name) do
      {:ok, continuation.messages}
    else
      nil ->
        {:error, "Branch #{branch_index} not found. Use /branches to list."}

      # A legacy branch is rebuilt from its display text, so it shares no model history.
      {:error, :branch_not_resumable} when state.continuation.provenance == :legacy_reconstructed ->
        {:ok, []}

      {:error, _reason} = error ->
        error
    end
  end

  @spec shared_prefix_length([term()], [term()], non_neg_integer()) :: non_neg_integer()
  defp shared_prefix_length([same | left], [same | right], count),
    do: shared_prefix_length(left, right, count + 1)

  defp shared_prefix_length(_left, _right, count), do: count

  @spec start_branch_switch(
          state(),
          branch_target(),
          BranchSummary.Preparation.t() | nil,
          String.t() | nil,
          [MingaAgent.Hooks.Hook.t()],
          pos_integer() | nil
        ) :: {:reply, term(), state()}
  defp start_branch_switch(state, target, preparation, instructions, hooks, display_turn) do
    case branch_summarizer(state, preparation) do
      {:ok, summarize} ->
        {kind, index} = target

        payload =
          if(kind == :turn, do: "turn", else: "branch")
          |> PreBranchSwitchPayload.new(index, state.session_id,
            summarize: not is_nil(preparation),
            messages_to_summarize: if(preparation, do: length(preparation.messages), else: 0),
            instructions: instructions
          )
          |> PreBranchSwitchPayload.to_map()

        task =
          Task.Supervisor.async_nolink(state.hook_task_supervisor, fn ->
            run_branch_switch(hooks, payload, preparation, summarize, instructions)
          end)

        run = %{
          kind: {:branch, target},
          task: task,
          trigger: :manual,
          focus: instructions,
          preparation: preparation,
          session_id: state.session_id,
          base_revision: state.continuation.revision,
          line_id: state.transcript.next_id,
          waiters: [],
          deferred: [],
          then: :none,
          display_turn: display_turn
        }

        line =
          if preparation,
            do: "Summarizing the branch you are leaving...",
            else: "Moving to another branch..."

        state = state |> append_system_message(line, :info) |> notify_messages_changed()
        {:reply, {:ok, :started}, %{state | compaction: run}}

      {:error, message} ->
        {:reply, {:error, "Branch summary failed: #{message}"}, state}
    end
  end

  @spec branch_summarizer(state(), BranchSummary.Preparation.t() | nil) ::
          {:ok, MingaAgent.Providers.Native.summary_admission() | nil} | {:error, String.t()}
  defp branch_summarizer(_state, nil), do: {:ok, nil}
  defp branch_summarizer(state, %BranchSummary.Preparation{}), do: compaction_summarizer(state)

  # Runs in the task: a PreBranchSwitch hook may cancel the move, or supply the summary the user
  # asked for, before the model is asked for one.
  @spec run_branch_switch(
          [MingaAgent.Hooks.Hook.t()],
          map(),
          BranchSummary.Preparation.t() | nil,
          MingaAgent.Providers.Native.summary_admission() | nil,
          String.t() | nil
        ) :: {:ok, nil} | summary_result()
  defp run_branch_switch(hooks, payload, preparation, admit, instructions) do
    case {HookDispatcher.pre_branch_switch(hooks, payload), preparation} do
      {{:error, %HookResult{} = result}, _preparation} ->
        {:cancelled, HookResult.message(result)}

      {_allowed, nil} ->
        {:ok, nil}

      {{:summary, summary}, _preparation} ->
        if String.trim(summary) == "",
          do: {:error, :empty_summary},
          else: {:ok, String.trim(summary), %{}, :hook}

      {:ok, preparation} ->
        with {:ok, {summarize, producer}} <- admit.(preparation.messages),
             {:ok, summary, usage} <-
               BranchSummary.summarize(preparation, summarize, instructions),
             do: {:ok, summary, usage, {:model, producer}}
    end
  end

  # The task finished: the move happens only over the exact history the summary covers, and the
  # summary is saved with it.
  @spec finish_branch_switch(state(), compaction_run(), branch_target(), term()) :: state()
  defp finish_branch_switch(state, run, target, result) do
    case branch_summary_outcome(result, run.preparation) do
      {:ok, summary} ->
        if state.continuation.revision != run.base_revision or
             not is_nil(compaction_blocker(state)) do
          fail_branch_switch(
            state,
            run,
            "The conversation changed while the branch summary was made, so the move was cancelled."
          )
        else
          state
          |> remove_transcript_line(run.line_id)
          |> move_with_summary(target, summary, Map.get(run, :display_turn))
        end

      {:error, message} ->
        fail_branch_switch(state, run, message)
    end
    |> notify_messages_changed()
  end

  @spec move_with_summary(
          state(),
          branch_target(),
          {String.t(), ReqLLM.Message.t()} | nil,
          pos_integer() | nil
        ) ::
          state()
  defp move_with_summary(state, target, summary, display_turn) do
    decorate = fn candidate ->
      candidate
      |> append_system_message(moved_line(target, display_turn), :info)
      |> add_branch_summary(summary)
    end

    case move_to_branch(state, target, decorate, display_turn) do
      {:reply, {:error, reason}, unchanged} ->
        append_system_message(
          unchanged,
          "Could not move: #{sentence(branch_error_text(reason))} You are still on the same branch.",
          :error
        )

      {:reply, _moved, moved} ->
        moved
    end
  end

  @spec branch_summary_outcome(term(), BranchSummary.Preparation.t() | nil) ::
          {:ok, {String.t(), ReqLLM.Message.t()} | nil} | {:error, String.t()}
  defp branch_summary_outcome({:ok, nil}, _preparation), do: {:ok, nil}

  defp branch_summary_outcome({:ok, summary, usage, source}, preparation) do
    message =
      BranchSummary.message(summary, preparation,
        usage: usage,
        from_hook: source == :hook,
        gateway_producer: summary_gateway_producer(source)
      )

    {:ok, {summary, message}}
  end

  defp branch_summary_outcome({:cancelled, message}, _preparation),
    do: {:error, "The move to another branch was cancelled: #{message}"}

  defp branch_summary_outcome({:error, reason}, _preparation),
    do: {:error, "Branch summary failed: #{branch_error_text(reason)}"}

  defp branch_summary_outcome(other, _preparation),
    do: {:error, "Branch summary failed: #{branch_error_text(other)}"}

  @spec summary_gateway_producer(summary_source()) :: PortableHistory.gateway_producer() | nil
  defp summary_gateway_producer(:hook), do: nil
  defp summary_gateway_producer({:model, producer}), do: producer

  @spec branch_error_text(term()) :: String.t()
  defp branch_error_text(reason) when is_binary(reason), do: reason

  defp branch_error_text(reason) do
    case compaction_failure_text(reason) do
      "Compaction failed: " <> text -> text
      text -> text
    end
  end

  @spec fail_branch_switch(state(), compaction_run(), String.t()) :: state()
  defp fail_branch_switch(state, run, message) do
    replace_compaction_line(
      state,
      run.line_id,
      Message.system("#{sentence(message)} You are still on the same branch.", :error)
    )
  end

  @spec sentence(String.t()) :: String.t()
  defp sentence(text) do
    text = String.trim_trailing(text)
    if String.ends_with?(text, [".", "!", "?"]), do: text, else: text <> "."
  end

  @spec moved_line(branch_target(), pos_integer() | nil) :: String.t()
  defp moved_line({:turn, turn_index}, display_turn),
    do:
      "Branched at turn #{display_turn || turn_index}. The conversation as it was is saved as a branch.\n#{Branch.history_only_notice()}"

  defp moved_line({:branch, branch_index}, _display_turn),
    do: "Switched to branch #{branch_index}."

  # The running line belongs to the branch being left, so it goes before that branch is saved.
  @spec remove_transcript_line(state(), pos_integer()) :: state()
  defp remove_transcript_line(state, line_id) do
    kept =
      for {id, _message} <- Transcript.messages_with_ids(state.transcript),
          id != line_id,
          do: id

    %{state | transcript: Transcript.compact(state.transcript, kept)}
  end

  # The branch-summary entry at the navigation point: shown in the transcript and appended to
  # the model history, bound to the transcript line that shows it.
  @spec add_branch_summary(state(), {String.t(), ReqLLM.Message.t()} | nil) ::
          {:ok, state()} | {:error, term()}
  defp add_branch_summary(candidate, nil), do: {:ok, candidate}

  defp add_branch_summary(candidate, {summary, message}) do
    line_id = candidate.transcript.next_id

    candidate =
      append_system_message(candidate, "Summary of the branch you left:\n\n#{summary}", :info)

    with {:ok, continuation} <-
           Continuation.seed_messages(candidate.continuation, [message], line_id) do
      {:ok, %{candidate | continuation: continuation}}
    end
  end

  @spec move_to_branch(
          state(),
          branch_target(),
          (state() -> {:ok, state()} | {:error, term()}),
          pos_integer() | nil
        ) ::
          {:reply, term(), state()}
  defp move_to_branch(state, {:turn, turn_index}, decorate, display_turn) do
    case Transcript.branch_at(state.transcript, turn_index, DateTime.utc_now()) do
      {:ok, transcript, branch} ->
        reply_to_branch_at(state, turn_index, transcript, branch, decorate, display_turn)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp move_to_branch(state, {:branch, branch_index}, decorate, _display_turn) do
    with :ok <- validate_branch_switch(state),
         {:ok, transcript} <- Transcript.switch_branch(state.transcript, branch_index) do
      %Branch{name: branch_name} =
        Enum.at(Transcript.branches(state.transcript), branch_index - 1)

      reply_to_switch_branch(state, transcript, branch_name, decorate)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # External providers can fork their current conversation, but the contract cannot select a saved remote branch.
  @spec validate_branch_switch(state()) :: :ok | {:error, String.t()}
  defp validate_branch_switch(state) do
    if saved_provider_id(state) do
      {:error,
       "This provider can't switch to a saved branch. The current conversation is unchanged."}
    else
      :ok
    end
  end

  @spec reply_to_branch_at(
          state(),
          pos_integer(),
          Transcript.t(),
          Branch.t(),
          (state() -> {:ok, state()} | {:error, term()}),
          pos_integer() | nil
        ) :: {:reply, term(), state()}
  defp reply_to_branch_at(state, turn_index, transcript, branch, decorate, display_turn) do
    [{selected_id, _message} | _rest] =
      transcript |> Transcript.messages_with_ids() |> Enum.reverse()

    case Continuation.branch_at(state.continuation, branch.name, selected_id) do
      {:ok, continuation} ->
        {checklist, archive} =
          ChecklistArchive.fork(
            state.checklist_archive,
            branch.name,
            selected_id,
            state.checklist
          )

        candidate = %{
          state
          | transcript: Transcript.advance_next_id(transcript, continuation.next_boundary_id),
            continuation: continuation,
            stopped_request_id: nil,
            turn_execution: TurnExecution.clear_stopped(state.turn_execution),
            checklist: checklist,
            checklist_archive: archive
        }

        commit_branch_at(state, candidate, turn_index, branch.name, decorate, display_turn)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec commit_branch_at(
          state(),
          state(),
          pos_integer(),
          String.t(),
          (state() -> {:ok, state()} | {:error, term()}),
          pos_integer() | nil
        ) :: {:reply, term(), state()}
  defp commit_branch_at(state, candidate, turn_index, branch_name, decorate, display_turn) do
    with :ok <- validate_branch_model(candidate),
         :ok <- validate_external_branch_point(state, candidate),
         :ok <- maybe_fork_external_provider(state),
         {:ok, candidate} <- decorate.(candidate),
         {:ok, committed} <- commit_conversation_transition(state, candidate) do
      committed = announce_maintenance_transition(state, committed)

      {:reply,
       {:ok,
        "Branched at turn #{display_turn || turn_index}. Branch saved as '#{branch_name}'.\n#{Branch.history_only_notice()}"},
       publish_checklist(committed)}
    else
      {:error, reason, failed} ->
        {:reply, {:error, {:conversation_persistence_failed, reason}}, failed}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # `fork_session/1` carries no branch point, so a provider's copy would keep anything the branch drops.
  @spec validate_external_branch_point(state(), state()) :: :ok | {:error, String.t()}
  defp validate_external_branch_point(%{provider: provider} = state, candidate)
       when is_registered_external_provider(provider) do
    kept = MapSet.new(Transcript.messages_with_ids(candidate.transcript), &elem(&1, 0))

    dropped_conversation? =
      state.transcript
      |> Transcript.messages_with_ids()
      |> Enum.any?(fn {id, message} ->
        not MapSet.member?(kept, id) and elem(message, 0) in [:user, :assistant, :tool_call]
      end)

    if dropped_conversation?,
      do:
        {:error,
         "#{provider.provider_name} can't branch from an earlier message. Branch from its latest answer."},
      else: :ok
  end

  defp validate_external_branch_point(_state, _candidate), do: :ok

  @spec maybe_fork_external_provider(state()) :: :ok | {:error, term()}
  defp maybe_fork_external_provider(%{provider: provider})
       when is_registered_external_provider(provider) do
    pid = ProviderLifecycle.pid(provider)

    if is_pid(pid) and function_exported?(provider.module, :fork_session, 1) do
      case provider.module.fork_session(pid) do
        {:ok, _fork_id} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp maybe_fork_external_provider(_state), do: :ok

  @spec reply_to_switch_branch(
          state(),
          Transcript.t(),
          String.t(),
          (state() -> {:ok, state()} | {:error, term()})
        ) :: {:reply, term(), state()}
  defp reply_to_switch_branch(state, transcript, branch_name, decorate) do
    {checklist, archive} = ChecklistArchive.switch(state.checklist_archive, branch_name)

    candidate = %{
      state
      | transcript: transcript,
        checklist: checklist,
        checklist_archive: archive,
        stopped_request_id: nil,
        turn_execution: TurnExecution.clear_stopped(state.turn_execution)
    }

    case Continuation.switch_branch(state.continuation, branch_name) do
      {:ok, continuation} ->
        transcript = Transcript.advance_next_id(transcript, continuation.next_boundary_id)

        commit_branch_switch(
          state,
          %{candidate | transcript: transcript, continuation: continuation},
          decorate
        )

      {:error, :branch_not_resumable}
      when state.continuation.provenance == :legacy_reconstructed ->
        continuation = Continuation.import_legacy(Transcript.messages(transcript))

        candidate =
          %{candidate | continuation: continuation}
          |> append_system_message(
            "This explicitly imported legacy branch is portable reconstructed text. It is not a lossless continuation and no tool, attachment, or provider metadata was invented.",
            :info
          )

        commit_branch_switch(state, candidate, decorate)

      {:error, :branch_not_resumable} ->
        {:reply, {:error, :branch_not_resumable}, state}
    end
  end

  @spec commit_branch_switch(state(), state(), (state() -> {:ok, state()} | {:error, term()})) ::
          {:reply, term(), state()}
  defp commit_branch_switch(state, candidate, decorate) do
    with :ok <- validate_branch_model(candidate),
         {:ok, candidate} <- decorate.(candidate),
         {:ok, committed} <- commit_conversation_transition(state, candidate) do
      {:reply, :ok, state |> announce_maintenance_transition(committed) |> publish_checklist()}
    else
      {:error, reason, failed} ->
        {:reply, {:error, {:conversation_persistence_failed, reason}}, failed}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec validate_branch_model(state()) :: :ok | {:error, String.t()}
  defp validate_branch_model(%{model_selection: %ModelSelection{} = selection} = state) do
    case PrefixStore.resolve(state.continuation.prefixes, state.continuation.prefixes.selected) do
      %Prefix{identity: %{selection_id: branch_model}} ->
        if branch_model == ModelSelection.id(selection),
          do: :ok,
          else:
            {:error,
             "This branch uses another model. Select it with /model #{branch_model}, then switch branches."}

      _legacy ->
        :ok
    end
  end

  defp validate_branch_model(_state), do: :ok

  # A registry provider is restarted with the new id instead, see `restart_external_provider/1`.
  @spec reset_provider_conversation(state()) :: term()
  defp reset_provider_conversation(%{provider: provider})
       when is_registered_external_provider(provider),
       do: :ok

  defp reset_provider_conversation(%{provider: provider}) do
    if ProviderLifecycle.pid(provider),
      do: provider.module.new_session(ProviderLifecycle.pid(provider))
  end

  @spec restart_external_provider(state(), boolean()) :: state()
  defp restart_external_provider(state, start_detached? \\ false)

  defp restart_external_provider(%{provider: provider} = state, start_detached?)
       when is_registered_external_provider(provider) and
              (start_detached? or not ProviderLifecycle.is_detached(provider)) do
    {restarted, _result} = state |> stop_provider_lifecycle() |> maybe_start_provider_result()
    restarted
  end

  defp restart_external_provider(state, _start_detached?), do: state

  @spec reset_new_session(state(), String.t()) :: state()
  defp reset_new_session(state, session_id) do
    # The reset drops the stopped turn before announcing, so the withdrawn Continue offer is judged against this.
    previous = state

    # A send still being admitted belongs to the conversation that is being replaced.
    CancellationGate.retire_session(self())

    state =
      state
      |> cancel_compaction()
      |> cancel_external_tool_grace_timer()
      |> interrupt_live_effects(:aborted)
      |> stop_save_waits()
      |> cancel_admission({:error, admission_replaced_message()})
      |> settle_active_task_turn(:stopped, "The conversation was replaced.")
      |> interrupt_question()
      |> retire_conversation_children()
      |> remove_command_help()

    source_execution = state.turn_execution
    state = interrupt_execution_approval(state, source_execution)

    reset_provider_conversation(state)

    record_critical_event(state, :session_stopped, %{
      reason: "new_session",
      status: TurnExecution.status(state.turn_execution)
    })

    now = DateTime.utc_now()
    timestamp = Minga.Log.LocalTime.format_hms(now)

    state = cancel_save_timer(state)
    state = cancel_external_tool_grace_timer(state)
    execution = TurnExecution.reset(source_execution)

    # A new conversation in this session works where the session does, whatever the previous one was.
    :ok = CancellationGate.register_task_session(session_id, state.session_id)

    state = %{
      state
      | session_id: session_id,
        custom_title: nil,
        archived?: false,
        completed_turns: 0,
        interrupted_on_restore?: false,
        provider_turn_fence: nil,
        recorded_folder: :here,
        working_folder: state.place,
        stored_working_folder: nil,
        tool_worktree: nil,
        pending_volatile_recalls: %{},
        pending_volatile_recall_order: [],
        settled_volatile_recalls: %{},
        settled_volatile_recall_order: [],
        created_at: now
    }

    state = invalidate_connection(state, :conversation)

    transcript =
      state.transcript
      |> Transcript.reset([Message.system("Session cleared · #{timestamp}")])
      |> Transcript.touch(now)

    state = %{
      state
      | transcript: transcript,
        continuation: Continuation.reset(state.continuation),
        compaction_skip_revision: nil,
        connection: Connection.provider_recovered(state.connection),
        live_request_id: nil,
        stopped_request_id: nil,
        settled_usage_request_ids: MapSet.new(),
        last_turn_origin: nil,
        round_retry_origin: nil,
        round_recovery: nil,
        pending_error_recovery: nil,
        send_error_recovery: nil,
        reply_facts: nil,
        route_rollback_failure: nil,
        checklist: Checklist.new(),
        checklist_archive: ChecklistArchive.new(),
        file_changes: [],
        user_turn_started?: false,
        tool_authority: %{
          state.tool_authority
          | revision: make_ref(),
            invocations: %{},
            persistence_failure: nil
        }
    }

    state =
      state
      |> install_job_ledger(JobLedger.new())
      |> restart_external_provider(provider_turn_fenced?(previous))

    record_critical_event(state, :session_started, %{
      model: state.provider.model_name,
      provider: state.provider.provider_name,
      background_subagent: state.background_subagent
    })

    state =
      state
      |> announce_continue_target_change(previous, state)
      |> announce_send_error_recovery_change(previous, state)
      |> announce_turn_status(execution)

    state = Map.put(state, :turn_execution, execution)

    state
    |> publish_checklist()
    |> notify_messages_changed()
  end

  @spec clear_mcp_session_history(state()) ::
          {:reply, :ok | {:error, term()}, state()}
  defp clear_mcp_session_history(state) do
    candidate = build_cleared_mcp_candidate(state)

    case persist_session_transition(candidate) do
      {:ok, persisted} ->
        finish_cleared_mcp_session(state, persisted, :ok)

      {:error, {:snapshot_commit_uncertain, reason}} ->
        uncertain = mark_uncertain_persistence(candidate, reason)

        finish_cleared_mcp_session(
          state,
          uncertain,
          {:error, {:conversation_persistence_uncertain, reason}}
        )

      {:error, reason} ->
        {:reply, {:error, {:conversation_persistence_failed, reason}}, state}
    end
  end

  # Pure candidate assembly only: retiring jobs and children and notifying
  # subscribers must wait until persistence commits or becomes uncertain.
  @spec build_cleared_mcp_candidate(state()) :: state()
  defp build_cleared_mcp_candidate(state) do
    now = DateTime.utc_now()
    timestamp = Minga.Log.LocalTime.format_hms(now)

    %{
      state
      | created_at: now,
        reply_facts: nil,
        turn_execution: TurnExecution.reset(state.turn_execution),
        connection: Connection.provider_recovered(state.connection),
        transcript:
          state.transcript
          |> Transcript.reset([Message.system("Session cleared · #{timestamp}")])
          |> Transcript.touch(now),
        continuation: Continuation.reset(state.continuation),
        live_request_id: nil,
        stopped_request_id: nil,
        settled_usage_request_ids: MapSet.new(),
        last_turn_origin: nil,
        round_retry_origin: nil,
        round_recovery: nil,
        pending_error_recovery: nil,
        send_error_recovery: nil,
        queued_model_selection: nil,
        route_rollback_failure: nil,
        checklist: Checklist.new(),
        checklist_archive: ChecklistArchive.new(),
        file_changes: [],
        user_turn_started?: false,
        job_ledger: JobLedger.new(),
        tool_authority: %{
          state.tool_authority
          | revision: make_ref(),
            invocations: %{},
            persistence_failure: nil
        }
    }
  end

  @spec finish_cleared_mcp_session(state(), state(), :ok | {:error, term()}) ::
          {:reply, :ok | {:error, term()}, state()}
  defp finish_cleared_mcp_session(previous, state, reply_outcome) do
    next =
      state
      |> cancel_save_timer()
      |> retire_conversation_children()
      |> install_job_ledger(JobLedger.new())

    {next, provider_result} = clear_or_restart_provider_session(next)

    # The candidate already dropped the stopped turn, so announce its Continue offer and status against `previous`.
    finalized =
      %{next | turn_execution: previous.turn_execution}
      |> announce_continue_target_change(previous, next)
      |> announce_send_error_recovery_change(previous, next)
      |> announce_turn_status(next.turn_execution)
      |> Map.put(:turn_execution, next.turn_execution)
      |> publish_checklist()
      |> publish_connection()
      |> broadcast_context_usage(next.continuation.messages)
      |> notify_messages_changed()

    case reply_outcome do
      {:error, _reason} = uncertain ->
        {:reply, uncertain, finalized}

      :ok ->
        {:reply, provider_result, finalized}
    end
  end

  @spec clear_or_restart_provider_session(state()) :: {state(), :ok | {:error, term()}}
  defp clear_or_restart_provider_session(state) do
    case clear_provider_session(state) do
      :ok -> {state, :ok}
      {:error, _reason} -> restart_cleared_provider(state)
    end
  end

  @spec restart_cleared_provider(state()) :: {state(), :ok | {:error, term()}}
  defp restart_cleared_provider(state) do
    {restarted, result} = state |> stop_provider_lifecycle() |> maybe_start_provider_result()

    case result do
      :ok -> {restarted, :ok}
      {:error, reason} -> {restarted, {:error, {:provider_reset_failed, reason}}}
    end
  end

  @spec clear_provider_session(state()) :: :ok | {:error, term()}
  defp clear_provider_session(state) do
    case ProviderLifecycle.pid(state.provider) do
      pid when is_pid(pid) -> state.provider.module.new_session(pid)
      nil -> :ok
    end
  catch
    :exit, reason -> {:error, {:provider_exit, reason}}
  end

  @impl GenServer
  @spec handle_cast(term(), state()) :: {:noreply, state()}
  def handle_cast(
        {:attach_command_help, %CommandHelp{conversation: id} = grant},
        %{session_id: id, background_subagent: false} = state
      ) do
    if node(grant.editor) == node() and CommandHelp.active?(grant) and
         grant.working_root == command_help_workspace(state) do
      monitor = Process.monitor(grant.editor)
      state = remove_command_help(state)
      {:noreply, %{state | command_help: {grant, monitor}}}
    else
      {:noreply, state}
    end
  end

  def handle_cast({:attach_command_help, _grant}, state), do: {:noreply, state}

  def handle_cast({:report_oauth_failure, target, ref, reason, caller}, state) do
    {:noreply, fail_oauth_workflow(state, target, ref, reason, caller)}
  end

  def handle_cast({:request_connection_cancel, target, operation_ref, caller}, state) do
    {:reply, _result, state} = cancel_connection_workflow(state, target, operation_ref, caller)
    {:noreply, state}
  end

  def handle_cast({:recall_volatile_queue, caller, conversation, owner}, state) do
    handle_volatile_queue_recall(state, caller, conversation, owner, [])
  end

  def handle_cast({:recall_volatile_queue, caller, conversation, owner, opts}, state) do
    handle_volatile_queue_recall(state, caller, conversation, owner, opts)
  end

  def handle_cast({:request_connection_worker, target, ref, worker, caller}, state) do
    {:reply, result, state} =
      register_connection_worker_workflow(state, target, ref, worker, caller)

    send(worker, {:connection_worker_binding, ref, result})
    {:noreply, state}
  end

  def handle_cast(
        {:composer_draft, caller, record_id, correlation,
         {:queue, {record_id, _, _} = target, kind, draft, content}},
        state
      )
      when is_pid(caller) and node(caller) == node() do
    {:reply, result, next} = handle_queued_draft(state, target, kind, draft, content)
    send(caller, {:composer_draft_result, self(), record_id, correlation, result})
    {:noreply, next}
  end

  def handle_cast({:composer_draft, caller, record_id, correlation, {:queue, _, _, _, _}}, state)
      when is_pid(caller) and node(caller) == node() do
    send(
      caller,
      {:composer_draft_result, self(), record_id, correlation, {:error, :stale_target}}
    )

    {:noreply, state}
  end

  def handle_cast(
        {:composer_draft, _caller, _record_id, _correlation, {:queue, _, _, _, _}},
        state
      ),
      do: {:noreply, state}

  def handle_cast(
        {:composer_draft, caller, record_id, correlation, {:recall, revision, draft, action}},
        state
      )
      when is_pid(caller) and node(caller) == node() and is_binary(record_id) and
             is_integer(revision) and revision >= 0 and
             (is_struct(draft, DraftSnapshot) or is_nil(draft)) do
    {result, next} = recall_composer_draft(state, record_id, revision, draft, action)
    send(caller, {:composer_draft_result, self(), record_id, correlation, result})
    {:noreply, next}
  end

  def handle_cast({:composer_draft, caller, record_id, correlation, {:recall, _, _, _}}, state)
      when is_pid(caller) and node(caller) == node() do
    send(
      caller,
      {:composer_draft_result, self(), record_id, correlation, {:error, :invalid_draft_snapshot}}
    )

    {:noreply, state}
  end

  def handle_cast(
        {:composer_draft, _caller, _record_id, _correlation, {:recall, _, _, _}},
        state
      ),
      do: {:noreply, state}

  def handle_cast(
        {:composer_draft, caller, record_id, correlation,
         {:recall_one, {id, entry_revision}, revision, draft}},
        state
      )
      when is_pid(caller) and node(caller) == node() and is_binary(record_id) and
             is_integer(id) and id > 0 and is_integer(entry_revision) and entry_revision > 0 and
             is_integer(revision) and revision >= 0 and
             (is_struct(draft, DraftSnapshot) or is_nil(draft)) do
    {result, next} =
      recall_composer_draft(state, record_id, revision, draft, {:one, {id, entry_revision}})

    send(caller, {:composer_draft_result, self(), record_id, correlation, result})
    {:noreply, next}
  end

  def handle_cast(
        {:composer_draft, caller, record_id, correlation, {:recall_one, _, _, _}},
        state
      )
      when is_pid(caller) and node(caller) == node() do
    send(
      caller,
      {:composer_draft_result, self(), record_id, correlation, {:error, :invalid_draft_snapshot}}
    )

    {:noreply, state}
  end

  def handle_cast(
        {:composer_draft, _caller, _record_id, _correlation, {:recall_one, _, _, _}},
        state
      ),
      do: {:noreply, state}

  def handle_cast({:composer_draft, caller, record_id, correlation, operation}, state)
      when is_pid(caller) and node(caller) == node() do
    result =
      with :ok <- validate_composer_draft_access(state, record_id, operation) do
        composer_draft(state, record_id, operation)
      end

    send(caller, {:composer_draft_result, self(), record_id, correlation, result})
    {:noreply, state}
  end

  def handle_cast({:composer_draft, _caller, _record_id, _correlation, _operation}, state),
    do: {:noreply, state}

  def handle_cast({:confirm_queue_receipt, caller, record_id, {_, _, _, _} = receipt}, state)
      when is_pid(caller) and node(caller) == node() do
    {:reply, result, next} = acknowledge_queue_receipt(state, record_id, receipt)

    case result do
      {:error, reason} ->
        Minga.Log.warning(
          :agent,
          "Queue acknowledgement could not be recorded: #{inspect(reason)}"
        )

      :ok ->
        :ok
    end

    {:noreply, next}
  end

  def handle_cast({:confirm_queue_receipt, _caller, _record_id, _receipt}, state),
    do: {:noreply, state}

  def handle_cast({:add_system_message, text, level}, state) do
    state = append_system_message(state, text, level)
    state = notify_messages_changed(state)
    {:noreply, state}
  end

  def handle_cast({:add_system_message_for_id, expected_session_id, text, level}, state)
      when state.session_id == expected_session_id do
    state = append_system_message(state, text, level)
    state = notify_messages_changed(state)
    {:noreply, state}
  end

  def handle_cast({:add_system_message_for_id, _expected_session_id, _text, _level}, state) do
    {:noreply, state}
  end

  def handle_cast({:set_thinking_level, level, reply_to}, state) do
    {:reply, result, updated} = handle_set_thinking_level_request(state, level)

    updated =
      deliver_command_event(updated, reply_to, {:thinking_level_result, {:set, level, result}})

    {:noreply, updated}
  end

  def handle_cast({:cycle_thinking_level, reply_to}, state) do
    {:reply, result, updated} = handle_cycle_thinking_level_request(state)
    updated = deliver_command_event(updated, reply_to, {:thinking_level_result, {:cycle, result}})
    {:noreply, updated}
  end

  def handle_cast({:toggle_pin, message_id}, state) do
    {:noreply, do_toggle_pin(state, message_id)}
  end

  def handle_cast(:enter_plan, state) do
    {:noreply, enter_plan_mode(state)}
  end

  def handle_cast(:enter_exec, state) do
    {:noreply, maybe_enter_exec_mode(state)}
  end

  def handle_cast({:context_usage, reply_to}, state) do
    handle_cast({:context_usage, reply_to, []}, state)
  end

  def handle_cast({:context_usage, reply_to, opts}, state) when is_list(opts) do
    updated =
      deliver_direct_event(
        state,
        reply_to,
        {:context_usage_report, context_usage_report(state, opts)}
      )

    {:noreply, updated}
  end

  def handle_cast({:usage_summary, reply_to, opts}, state) when is_list(opts) do
    updated =
      deliver_direct_event(
        state,
        reply_to,
        {:usage_summary, build_usage_summary(state, opts)}
      )

    {:noreply, updated}
  end

  def handle_cast({:compact, focus, reply_to}, state) do
    case request_compaction(state, focus, nil) do
      {:reply, :ok, started} ->
        {:noreply, started}

      {:reply, {:error, {:conversation_read_only, _line}}, updated} ->
        {:noreply, updated}

      {:reply, {:error, reason}, unchanged} ->
        updated = deliver_command_event(unchanged, reply_to, {:compact_error, reason})
        {:noreply, updated}
    end
  end

  def handle_cast({:toggle_tool_collapse, message_id}, state) do
    {:noreply, do_toggle_tool_collapse(state, message_id)}
  end

  def handle_cast(:toggle_all_tool_collapses, state) do
    {:noreply, do_toggle_all_tool_collapses(state)}
  end

  def handle_cast(:refresh_credentials, state) do
    {:noreply,
     state
     |> reset_credential_blocked_provider()
     |> retry_model_discovery()
     |> refresh_credentials_state()}
  end

  @impl GenServer
  @spec handle_info(term(), state()) :: {:noreply, state()} | {:stop, term(), state()}
  def handle_info({ref, result}, %{compaction: %{task: %Task{ref: ref}}} = state)
      when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    finish_compaction(state, result)
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{compaction: %{task: %Task{ref: ref}}} = state
      ),
      do: finish_compaction(state, {:error, {:crashed, reason}})

  def handle_info(:start_provider, state) do
    {state, _result} = maybe_start_provider_result(state)
    {:noreply, state}
  end

  def handle_info({:model_discovery_updated, _publication}, state) do
    remote_subscribers =
      Enum.filter(
        SubscriberLifecycle.subscribers(state.subscriber_lifecycle),
        &(node(&1) != node())
      )

    relay_resident_models(remote_subscribers)

    {:noreply, state}
  end

  def handle_info({:start_provider, token}, state) do
    case ProviderLifecycle.retry_due(state.provider, token) do
      {:ready, lifecycle} ->
        state = %{state | provider: lifecycle}

        case refresh_credentials_for_due_retry(state) do
          {%{credentials_configured: false} = state, {:error, message}} ->
            {:failed, stopped_lifecycle, nil} =
              ProviderLifecycle.failure(state.provider, :credentials_unconfigured)

            state = %{state | provider: stopped_lifecycle}
            {:noreply, put_provider_retry_blocked_error(state, message)}

          {%{credentials_configured: true} = state, _result} ->
            {:noreply, state}
        end

      {:stale, _lifecycle} ->
        {:noreply, state}
    end
  end

  def handle_info({:timeout, timer_ref, :provider_health}, state) do
    lifecycle =
      case ProviderLifecycle.health_check_due(state.provider, timer_ref) do
        {:check, pid, gen, due_lifecycle} ->
          maybe_reset_provider_retry(due_lifecycle, pid, gen)

        :stale ->
          state.provider
      end

    {:noreply, %{state | provider: lifecycle}}
  end

  def handle_info(
        {:agent_provider_event, request_id, %Event.AgentEnd{}},
        %{session_id: session_id, provider_turn_fence: {session_id, request_id}} = state
      ) do
    {:noreply, settle_fenced_provider_turn(state)}
  end

  def handle_info({:agent_provider_event, request_id, event}, state)
      when is_binary(request_id) do
    event = normalize_provider_event(event)

    cond do
      not live_request_accepted?(state, request_id) ->
        {:noreply, reject_stale_tool_approval(event, state)}

      awaiting_external_turn_end?(state, request_id) ->
        {:noreply, handle_ending_external_event(state, event)}

      external_results_pending?(state.provider, state.turn_execution) ->
        {:noreply, handle_ended_external_event(state, event)}

      true ->
        {:noreply, handle_live_provider_event(state, request_id, event)}
    end
  end

  # Native reports optional MCP failures outside the request. Keep the warning in
  # the transcript, but only a request event can change an in-flight turn.
  def handle_info(
        {:agent_provider_lifecycle_event, %Event.Error{} = event},
        %{
          continuation: %Continuation{
            active_request: %Request{conversation_revision: conv_rev},
            revision: conv_rev
          }
        } = state
      ) do
    state =
      state
      |> append_error_message_once(humanize_error(event, state))
      |> notify_messages_changed()

    {:noreply, state}
  end

  def handle_info({:agent_provider_lifecycle_event, %Event.Error{} = event}, state) do
    state = retain_connection_error(state, event)
    {:noreply, report_turn_error(state, humanize_error(event, state))}
  end

  def handle_info({:agent_aborted_usage, request_id, usage}, state)
      when is_binary(request_id) do
    {:noreply, apply_aborted_request_usage(state, request_id, normalize_provider_usage(usage))}
  end

  def handle_info({:agent_provider_event, %Event.SystemMessage{} = event}, state) do
    {:noreply, handle_provider_event(event, state)}
  end

  def handle_info({:agent_provider_event, _event_without_request_identity}, state) do
    Minga.Log.warning(
      :agent,
      "[Agent.Session] ignored provider response without request identity"
    )

    {:noreply, state}
  end

  def handle_info(
        {:event_log_commit, _receipt, _event_type, {:persisted, _event_id}},
        state
      ) do
    {:noreply, state}
  end

  def handle_info(
        {:event_log_commit, receipt, event_type, {:error, {:persistence_failed, reason}}},
        state
      ) do
    Minga.Log.error(
      :agent,
      "[Agent.Session] event-log persistence failed for #{event_type}: #{inspect(reason)}"
    )

    failure = Failure.persistence(receipt, event_type, reason)
    notify_event_log_failure(state, failure)
    {:noreply, %{state | event_log_failure: failure}}
  end

  def handle_info({:event_log_failure, %Failure{} = failure}, state) do
    Minga.Log.error(
      :agent,
      "[Agent.Session] event-log admission failed for #{failure.event_type}: #{inspect(failure.reason)}"
    )

    notify_event_log_failure(state, failure)
    {:noreply, %{state | event_log_failure: failure}}
  end

  def handle_info(
        {:DOWN, monitor_ref, :process, pid, reason},
        %{
          provider: %ProviderLifecycle{
            phase: {:running, pid, monitor_ref, _lease, _retry}
          }
        } = state
      ) do
    {:noreply, handle_provider_death(state, pid, monitor_ref, reason)}
  end

  def handle_info(
        {:DOWN, monitor_ref, :process, pid, reason},
        %{
          provider: %ProviderLifecycle{
            phase: {:stopping, pid, monitor_ref, _lease, _stop_reason, _retry}
          }
        } = state
      ) do
    {:noreply, handle_provider_death(state, pid, monitor_ref, reason)}
  end

  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  def handle_info({:job_started, job_id, epoch}, state) do
    case JobLedger.fetch(state.job_ledger, job_id) do
      # A foreground job ends with its caller, so its caller stays monitored until the job settles.
      {:ok, %JobRecord{status: :running, background?: false}} -> {:noreply, state}
      _background_or_ended -> {:noreply, release_job_admission(state, job_id, epoch)}
    end
  end

  def handle_info({:job_backgrounded, job_id, epoch}, state) do
    # The caller stopped waiting, so its exit no longer cancels the job; the job's end becomes a notice.
    {:noreply,
     %{state | job_ledger: JobLedger.background(state.job_ledger, job_id, epoch)}
     |> release_job_admission(job_id, epoch)
     |> schedule_save()
     |> publish_jobs()}
  end

  def handle_info({:job_readiness, job_id, epoch, outcome}, state)
      when outcome in [:ready, :timed_out] do
    {:noreply,
     %{state | job_ledger: JobLedger.readiness(state.job_ledger, job_id, epoch, outcome)}
     |> schedule_save()
     |> publish_jobs()}
  end

  def handle_info({:job_settled, job_id, epoch, outcome, exit_code, output}, state) do
    ledger =
      JobLedger.settle(
        state.job_ledger,
        job_id,
        epoch,
        outcome,
        exit_code,
        output,
        DateTime.utc_now()
      )

    # A job can settle while the session is idle, after its last save.
    {:noreply,
     state
     |> Map.put(:job_ledger, ledger)
     |> release_job_admission(job_id, epoch)
     |> schedule_save()
     |> publish_jobs()
     |> wake_for_job_notices()}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{job_owner_ref: ref} = state
      )
      when is_reference(ref) do
    {:noreply, state |> replace_job_owner() |> wake_for_job_notices()}
  end

  def handle_info({:job_unstarted, job_id}, state) do
    {:noreply, state |> settle_unstarted_job(job_id) |> wake_for_job_notices()}
  end

  def handle_info({:child_agent_event, id, runner, event}, state) when is_pid(runner) do
    case Children.event(state.children, id, runner, event, DateTime.utc_now()) do
      {:settled, record, children} ->
        state = state |> publish_child_activity(children) |> announce_child_settled(record)
        {:noreply, wake_for_job_notices(state)}

      {:ok, children} ->
        {:noreply, publish_child_activity(state, children)}

      :stale ->
        {:noreply, state}
    end
  end

  def handle_info({:child_wait_timeout, key}, state) do
    {:noreply, %{state | children: Children.wait_timed_out(state.children, key)}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.children.refs, ref) do
    children = Children.runner_down(state.children, ref, reason, DateTime.utc_now())
    {:noreply, state |> publish_child_activity(children) |> wake_for_job_notices()}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{job_admissions: admissions} = state)
      when is_map_key(admissions, ref) do
    {job_id, admissions} = Map.pop!(admissions, ref)
    {:noreply, abandon_job(%{state | job_admissions: admissions}, job_id)}
  end

  def handle_info(
        {:DOWN, monitor, :process, editor, _reason},
        %{command_help: {%CommandHelp{editor: editor}, monitor}} = state
      ) do
    {:noreply, remove_command_help(state)}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    {:noreply, provider_help_worker_down(state, ref, pid, reason)}
  end

  def handle_info({:provider_help_result, ticket, worker, result}, state) do
    {:noreply, deliver_provider_help(state, ticket, worker, result)}
  end

  def handle_info({:timeout, timer_ref, :idle_gc}, state) do
    handle_reclaim_timeout(state, timer_ref)
  end

  def handle_info({:timeout, ref, {:external_turn, request_id}}, state) do
    {:noreply, expire_external_turn_watch(state, request_id, ref)}
  end

  def handle_info(
        {:external_tool_grace_timeout, token, request_id},
        %{external_tool_grace_timer: {token, _timer_ref, request_id}} = state
      ) do
    state = %{state | external_tool_grace_timer: nil}

    if active_turn_request_id(state) == request_id do
      {:noreply,
       settle_orphaned_external_tools(
         state,
         "Turn ended before the provider reported this tool's completion."
       )}
    else
      {:noreply, state}
    end
  end

  def handle_info({:external_tool_grace_timeout, _stale_token, _request_id}, state) do
    {:noreply, state}
  end

  def handle_info({:session_drain, mode, reply_to}, state)
      when mode in [:settle, :now] and is_pid(reply_to) do
    {:noreply, enter_drain_mode(state, mode, reply_to)}
  end

  def handle_info(:save_session, %{persistence: %Persistence{enabled?: false}} = state) do
    {:noreply, state}
  end

  def handle_info(:save_session, %{persistence: %Persistence{saving?: true}} = state) do
    {:noreply, state}
  end

  def handle_info(:save_session, %{persistence: %Persistence{timer: {token, _timer_ref}}} = state) do
    handle_info({:save_session, token}, state)
  end

  def handle_info(:save_session, state) do
    if save_blocked_checkpoint?(state) do
      {:noreply, state}
    else
      {dirty, nil} = Persistence.changed(state.persistence)
      {:ok, persistence, nil} = Persistence.begin_save(dirty)
      save_session(state, persistence)
    end
  end

  def handle_info(
        {:save_session, token},
        %{persistence: %Persistence{timer: {token, _timer_ref}}} = state
      ) do
    if save_blocked_checkpoint?(state) do
      {:noreply, cancel_save_timer(state)}
    else
      {:save, persistence} = Persistence.save_due(state.persistence, token)
      save_session(state, persistence)
    end
  end

  def handle_info({:save_session, _stale_token}, state), do: {:noreply, state}

  def handle_info(
        {:prefix_preview_ready, token, reply},
        %{admission: %{token: token} = admission} = state
      ),
      do: finish_admission(state, admission, reply)

  def handle_info({:live_effect_settled, id, ref, outcome}, state) do
    case state.live_effects do
      %{^id => effects} ->
        effects = LiveEffects.settled(effects, ref, outcome)
        {:noreply, %{state | live_effects: Map.put(state.live_effects, id, effects)}}

      _settled_or_unknown ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:minga_event, :agent_provider_status_changed,
         %ProviderStatusChangedEvent{
           provider_id: id,
           status: %ProviderStatus{availability: {:unavailable, :unregistered, _remedy}}
         }},
        %{provider: %ProviderLifecycle{id: id}} = state
      ) do
    {:noreply, handle_external_provider_unloaded(state)}
  end

  def handle_info(
        {:minga_event, :agent_provider_status_changed,
         %ProviderStatusChangedEvent{provider_id: id}},
        %{provider: %ProviderLifecycle{id: id}} = state
      ) do
    {:noreply, refresh_external_model(state)}
  end

  def handle_info({:minga_event, :agent_provider_status_changed, _event}, state) do
    {:noreply, state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @spec save_session(state(), Persistence.t()) :: {:noreply, state()}
  defp save_session(state, persistence) do
    state = %{state | persistence: persistence}
    previous_durable_revision = state.continuation.durable_revision
    {candidate, recovered_turn?} = recover_durable_retry(state)
    candidate = durable_save_candidate(candidate)

    case save_to_disk(candidate) do
      :ok ->
        finish_successful_save(
          candidate,
          recovered_turn?,
          previous_durable_revision,
          TurnExecution.display_status(state.turn_execution)
        )

      {:error, reason} ->
        Minga.Log.error(
          :agent,
          "[Agent.Session] failed to save session #{state.session_id} to disk: #{inspect(reason)}"
        )

        {:noreply, schedule_save_retry(state)}
    end
  end

  @spec finish_successful_save(
          state(),
          boolean(),
          non_neg_integer(),
          TurnExecution.display_status()
        ) :: {:noreply, state()}
  defp finish_successful_save(
         candidate,
         recovered_turn?,
         previous_durable_revision,
         previous_display_status
       ) do
    {:ok, saved_persistence} = Persistence.saved(candidate.persistence)
    state = %{candidate | persistence: saved_persistence}
    state = maybe_reschedule_dirty_save(state)

    state =
      announce_display_status_change(
        state,
        previous_display_status,
        TurnExecution.display_status(state.turn_execution)
      )

    state =
      if recovered_turn? do
        state
        |> broadcast(:messages_changed)
        |> announce_turn_status(state.turn_execution)
      else
        state
      end

    {:noreply, maybe_publish_resumable_boundary(state, previous_durable_revision)}
  end

  @spec reply_to_continue(state(), TurnExecution.t()) :: {:reply, term(), state()}
  defp reply_to_continue(state, proposed_execution) do
    content =
      "Your previous response was interrupted mid-stream. Please continue from where you left off. Do not repeat what you already said."

    if function_exported?(state.provider.module, :continue, 2) do
      case continue_provider_request(
             %{state | overflow_recovery: nil},
             proposed_execution,
             content
           ) do
        {:reply, :ok, continued} ->
          {:reply, :ok, %{continued | transcript: Transcript.begin_request(continued.transcript)}}

        error ->
          error
      end
    else
      {:reply, {:error, "Provider does not support continue"}, state}
    end
  end

  @spec continue_provider_request(
          state(),
          TurnExecution.t(),
          String.t() | nil,
          :new_reply | :same_reply
        ) :: {:reply, term(), state()}
  defp continue_provider_request(state, proposed_execution, content, reply \\ :new_reply) do
    state = apply_queued_model(state)

    authored_text =
      case continue_target(state) do
        {_session_id, request_id} -> request_authored_text(state, request_id)
        nil -> nil
      end

    case begin_provider_request(state, {content, authored_text}) do
      {:ok, request, request_state} ->
        request_state =
          case {reply, state.reply_facts} do
            {:same_reply, %{} = facts} -> %{request_state | reply_facts: facts}
            _new_reply -> request_state
          end

        dispatch_continue_request(state, request_state, request, proposed_execution)

      {:error, reason, failed_state} ->
        {:reply, {:error, reason}, failed_state}
    end
  end

  @spec dispatch_continue_request(state(), state(), Request.t(), TurnExecution.t()) ::
          {:reply, term(), state()}
  defp dispatch_continue_request(state, request_state, request, proposed_execution) do
    case invoke_provider_turn(state, :continue, request) do
      :ok ->
        next = finish_continue(request_state, proposed_execution)
        {:reply, :ok, watch_admitted_external_turn(next, request.request_id)}

      {:error, reason} ->
        {:error, reason, failed_state} = persist_provider_dispatch_failure(request_state, reason)
        {:reply, {:error, reason}, failed_state}

      :unconfirmed ->
        {:error, reason, failed_state} = persist_unconfirmed_dispatch(request_state, request)
        reply_to_prompt_admission_failure(failed_state, reason)
    end
  end

  @spec finish_continue(state(), TurnExecution.t()) :: state()
  defp finish_continue(state, %TurnExecution{} = execution) do
    state = announce_display_status(state, execution)
    %{state | turn_execution: execution}
  end

  @spec active_turn_target(state()) :: stop_target() | nil
  defp active_turn_target(%{provider: provider}) when ProviderLifecycle.is_detached(provider),
    do: nil

  defp active_turn_target(%{session_id: session_id, admission: %{request_id: request_id}}),
    do: {session_id, request_id}

  defp active_turn_target(%{
         session_id: session_id,
         continuation: %Continuation{active_request: %Request{request_id: request_id}},
         turn_execution: execution
       }) do
    if TurnExecution.active?(execution), do: {session_id, request_id}
  end

  defp active_turn_target(_state), do: nil

  @spec active_turn_request_id(state()) :: String.t() | nil
  defp active_turn_request_id(state) do
    case active_turn_target(state) do
      {_session_id, request_id} -> request_id
      nil -> nil
    end
  end

  @spec stop_active_turn(state()) ::
          {:reply, :ok | {:error, :stop_unconfirmed | :effect_reconciliation_failed}, state()}
  defp stop_active_turn(state) do
    state = abort_turn(state, :stopped)

    if not provider_turn_fenced?(state) and
         (not is_nil(state.continuation.tool_checkpoint) or effect_persistence_failed?(state)),
       do: {:reply, {:error, :effect_reconciliation_failed}, state},
       else: confirm_abort(state)
  end

  @spec confirm_abort(state()) :: {:reply, :ok | {:error, :stop_unconfirmed}, state()}
  defp confirm_abort(state) do
    if provider_turn_fenced?(state),
      do: {:reply, {:error, :stop_unconfirmed}, state},
      else: {:reply, :ok, state}
  end

  @spec confirm_idle_for_reject(state()) :: {:reply, :ok | {:error, :stop_unconfirmed}, state()}
  defp confirm_idle_for_reject(state) do
    reply =
      if abortable_turn?(state) or provider_turn_fenced?(state),
        do: {:error, :stop_unconfirmed},
        else: :ok

    {:reply, reply, state}
  end

  # A stop is the user's choice: the turn ends as stopped, its running tools as
  # cancelled, and the transcript says only "Stopped". An abort ends the turn idle
  # and reports what the interruption left uncertain.
  @typep interruption :: :stopped | :aborted

  @spec abortable_turn?(state()) :: boolean()
  defp abortable_turn?(state) do
    TurnExecution.active?(state.turn_execution) or
      not is_nil(state.admission) or
      not is_nil(state.compaction) or
      (not is_nil(state.continuation.active_request) and
         not Continuation.interrupted_checkpoint?(state.continuation) and
         not effect_persistence_failed?(state))
  end

  @spec abort_turn(state()) :: state()
  defp abort_turn(state), do: abort_turn(state, :aborted)

  @spec abort_turn(state(), interruption()) :: state()
  defp abort_turn(state, cause) do
    CancellationGate.cancel_session(self())
    CancellationGate.cancel_turn(self(), active_turn_target(state))
    source_execution = state.turn_execution
    source_request = state.continuation.active_request
    already_admitted? = is_nil(state.admission) and not is_nil(source_request)

    state =
      state
      |> clear_send_error_recovery()
      |> Map.put(:last_turn_origin, nil)
      |> Map.put(:round_retry_origin, nil)
      |> cancel_compaction()
      |> interrupt_live_effects(cause)
      |> remember_stopped_request(cause)
      |> cancel_admission(interrupted_admission(state.admission, cause))
      |> cancel_waiting_tool(source_execution)
      |> stop_save_waits()
      |> interrupt_execution_approval(source_execution)
      |> interrupt_question()
      |> abort_provider()
      |> interrupt_provider_tools(source_execution, cause)
      |> cancel_provider_request()
      |> collapse_transcript_thinking()

    {state, final_execution} = settle_interrupted_turn(state, source_execution, cause)
    state = notify_messages_changed(state)

    state =
      case TurnExecution.error(final_execution) do
        nil -> settle_task_turn(state, source_request, :stopped, "The task was #{cause}.")
        message -> settle_task_turn(state, source_request, :failed, message)
      end

    state = if already_admitted?, do: broadcast(state, :turn_aborted), else: state
    state = announce_turn_status(state, final_execution)
    %{state | turn_execution: final_execution, reply_facts: nil}
  end

  @spec settle_interrupted_turn(state(), TurnExecution.t(), interruption()) ::
          {state(), TurnExecution.t()}
  defp settle_interrupted_turn(state, source_execution, cause) do
    if provider_turn_fenced?(state) do
      message = @unconfirmed_provider_turn

      state =
        state
        |> reconcile_interrupted_checkpoint()
        |> append_error_message_once(message)
        |> broadcast({:error, message})

      {state, TurnExecution.fail(source_execution, message)}
    else
      state = reconcile_checkpoint_and_notice(state, cause)
      {state, blocked_checkpoint_execution(state, interrupted_execution(source_execution, cause))}
    end
  end

  @spec clear_blocked_stopped_request(state()) :: state()
  defp clear_blocked_stopped_request(state) do
    if is_nil(state.continuation.tool_checkpoint) and not effect_persistence_failed?(state) and
         not provider_turn_fenced?(state),
       do: state,
       else: %{state | stopped_request_id: nil}
  end

  @spec blocked_checkpoint_execution(state(), TurnExecution.t()) :: TurnExecution.t()
  defp blocked_checkpoint_execution(state, execution) do
    if not is_nil(state.continuation.tool_checkpoint) or effect_persistence_failed?(state) do
      message =
        TurnExecution.error(state.turn_execution) ||
          "Effect reconciliation failed; reload the session to retry safely."

      TurnExecution.fail(execution, message)
    else
      execution
    end
  end

  @spec interrupted_admission(admission() | nil, interruption()) :: {:error, term()}
  defp interrupted_admission(%{task_target: {_, _, _}}, :stopped),
    do: {:error, :task_stopped}

  defp interrupted_admission(%{task_target: {:mcp, _, _}}, :aborted),
    do: {:error, :task_aborted}

  defp interrupted_admission(_admission, _cause),
    do: {:error, "Stopped before the message was sent. Your draft is preserved."}

  # A turn stopped before request admission has no model response to continue.
  @spec remember_stopped_request(state(), interruption()) :: state()
  defp remember_stopped_request(
         %{admission: nil, continuation: %Continuation{active_request: %Request{request_id: id}}} =
           state,
         :stopped
       ) do
    if effect_persistence_failed?(state) or
         external_results_pending?(state.provider, state.turn_execution),
       do: %{state | stopped_request_id: nil},
       else: %{state | stopped_request_id: id}
  end

  defp remember_stopped_request(state, _cause), do: %{state | stopped_request_id: nil}

  @spec continue_target(state()) :: {String.t(), String.t()} | nil
  defp continue_target(%{stopped_request_id: id, provider: provider} = state)
       when is_binary(id) and not ProviderLifecycle.is_detached(provider) do
    if not provider_turn_fenced?(state) and TurnExecution.phase(state.turn_execution) == :stopped and
         is_nil(state.continuation.tool_checkpoint) and
         not effect_persistence_failed?(state) and
         function_exported?(provider.module, :continue, 2) and
         not MingaAgent.WorkingFolder.read_only?(state.working_folder) do
      {state.session_id, id}
    end
  end

  defp continue_target(_state), do: nil

  @spec resume_stopped_request(state(), {String.t(), String.t()}) :: {:reply, term(), state()}
  defp resume_stopped_request(%{drain_mode: mode} = state, _target) when mode != nil do
    {:reply, {:error, :draining}, state}
  end

  defp resume_stopped_request(state, target) do
    case continue_target(state) do
      ^target -> continue_turn(state)
      _other -> {:reply, {:error, :stale_turn}, state}
    end
  end

  @spec interrupted_execution(TurnExecution.t(), interruption()) :: TurnExecution.t()
  defp interrupted_execution(execution, :stopped), do: TurnExecution.stop(execution)
  defp interrupted_execution(execution, :aborted), do: TurnExecution.abort(execution)

  @spec interruption_notice(interruption()) :: String.t()
  defp interruption_notice(:stopped), do: "Stopped"
  defp interruption_notice(:aborted), do: "Aborted"

  @spec enter_plan_mode(state()) :: state()
  defp enter_plan_mode(state) do
    source_execution = state.turn_execution
    execution = TurnExecution.enter_plan(source_execution)

    state =
      state
      |> interrupt_execution_approval(source_execution)
      |> append_system_message(plan_mode_message(), :info)
      |> notify_messages_changed()
      |> broadcast({:status_changed, :plan})
      |> announce_display_status(execution)
      |> maybe_schedule_idle_gc(execution)

    revise_tool_policy(state, execution)
  end

  @spec maybe_enter_exec_mode(state()) :: state()
  defp maybe_enter_exec_mode(state) do
    case TurnExecution.enter_exec(state.turn_execution) do
      {:changed, execution} -> enter_exec_mode(state, execution)
      :unchanged -> state
    end
  end

  @spec enter_exec_mode(state(), TurnExecution.t()) :: state()
  defp enter_exec_mode(state, execution) do
    state =
      state
      |> append_system_message(exec_mode_message(), :info)
      |> notify_messages_changed()
      |> announce_turn_status(execution)

    revise_tool_policy(state, execution)
  end

  @spec queued_send_failed(state(), TurnExecution.t(), term()) :: state()
  defp queued_send_failed(state, proposed_execution, reason) do
    {:ok, idle_execution} = TurnExecution.queued_send_failed(proposed_execution)

    case reason do
      {:conversation_persistence_failed, _} ->
        execution = TurnExecution.report_error(idle_execution, @boundary_save_failure_message)

        state =
          state
          |> notify_hooks(:error, @boundary_save_failure_message)
          |> announce_turn_status(execution)

        %{state | turn_execution: execution}

      :provider_dispatch_unconfirmed ->
        message = @unconfirmed_dispatch
        apply_turn_error(state, TurnExecution.report_error(idle_execution, message), message)

      _ ->
        message = "Could not start the queued turn: #{format_error(reason)}"
        apply_turn_error(state, TurnExecution.report_error(idle_execution, message), message)
    end
  end

  @spec complete_provider_turn(state(), Event.token_usage() | nil, Outcome.t() | nil) :: state()
  defp complete_provider_turn(state, usage, outcome) do
    source_execution = state.turn_execution

    if TurnExecution.active?(source_execution) and
         is_binary(TurnExecution.error(source_execution)) do
      state =
        state
        |> interrupt_pending_approval()
        |> interrupt_question()

      fail_reported_provider_turn(state, state.turn_execution, usage)
    else
      finish_or_complete_turn(state, usage, outcome)
    end
  end

  @spec finish_or_complete_turn(state(), Event.token_usage() | nil, Outcome.t() | nil) :: state()
  defp finish_or_complete_turn(%{provider: provider} = state, usage, nil)
       when is_registered_external_provider(provider) do
    source_request = state.continuation.active_request

    case begin_completion_for_turn(state, usage, nil) do
      {:ok, completing, state} ->
        state
        |> collapse_transcript_thinking()
        |> apply_request_usage_once(request_id_of(source_request), usage)
        |> finish_external_turn(completing, source_request)

      {:error, state} ->
        state
    end
  end

  defp finish_or_complete_turn(state, usage, outcome) do
    source_request = state.continuation.active_request

    case begin_completion_for_turn(state, usage, outcome) do
      {:ok, completing, state} ->
        state =
          state
          |> collapse_transcript_thinking()
          |> apply_request_usage_once(request_id_of(source_request), usage)

        {state, outcome_result} = apply_provider_outcome(state, outcome)

        state =
          case {outcome_result, outcome} do
            {:accepted, %Outcome{yielded?: false}} -> summarize_completed_reply(state)
            _incomplete -> state
          end

        {state, boundary_result} = persist_completed_boundary(state)

        case {outcome_result, boundary_result} do
          {:accepted, :ok} when outcome.yielded? ->
            lift_usage_limit(state)

            state
            |> broadcast_context_usage(state.continuation.messages)
            |> continue_or_drain_yielded_turn(completing, source_request)

          {:accepted, :ok} ->
            lift_usage_limit(state)

            %{state | overflow_recovery: nil}
            |> broadcast_context_usage(state.continuation.messages)
            |> settle_task_turn(source_request, :done, nil)
            |> apply_queued_model()
            |> finish_provider_turn(completing)

          {:accepted, {:error, _reason}} ->
            message =
              "The turn finished in memory but could not be saved. Its result is not yet durable."

            state
            |> settle_task_turn(source_request, :failed, message)
            |> fail_completed_turn(completing, message)

          {{:reported, message}, _boundary_result} ->
            state
            |> settle_task_turn(source_request, :failed, message)
            |> settle_reported_failure(completing, message)
            |> recover_overflow()

          {{kind, message}, _boundary_result} when kind in [:interrupted, :rejected] ->
            state
            |> settle_task_turn(source_request, :failed, message)
            |> fail_completed_turn(completing, message)
        end

      {:error, state} ->
        state
    end
  end

  @spec begin_completion_for_turn(state(), Event.token_usage() | nil, Outcome.t() | nil) ::
          {:ok, TurnExecution.t(), state()} | {:error, state()}
  defp begin_completion_for_turn(state, usage, outcome) do
    if TurnExecution.can_begin_completion_retiring_interactions?(state.turn_execution) do
      state =
        state
        |> interrupt_pending_approval()
        |> interrupt_question()

      case TurnExecution.begin_completion(state.turn_execution) do
        {:ok, completing} -> {:ok, completing, cancel_external_tool_grace_timer(state)}
        {:error, :invalid_phase} -> {:error, state}
      end
    else
      {:error,
       wait_for_provider_tool_results(state, %Event.AgentEnd{usage: usage, outcome: outcome})}
    end
  end

  @spec finish_external_turn(state(), TurnExecution.t(), Request.t() | nil) :: state()
  defp finish_external_turn(state, completing, source_request) do
    {:ok, idle_execution} = TurnExecution.hold_completion(completing)

    case settle_external_continuation(state, idle_execution) do
      {:ok, state, transcript_id} ->
        state
        |> freeze_checklist(transcript_id)
        |> summarize_completed_reply()
        |> persist_external_turn_boundary(completing, idle_execution, source_request)

      {:error, reason, state} ->
        message = "Could not complete continuation: #{inspect(reason)}"

        state
        |> reconcile_rejected_outcome()
        |> settle_task_turn(source_request, :failed, message)
        |> fail_completed_turn(completing, message)
    end
  end

  @spec settle_external_continuation(state(), TurnExecution.t()) ::
          {:ok, state(), pos_integer()} | {:error, term(), state()}
  defp settle_external_continuation(state, idle_execution) do
    state = revoke_execution_authority(state)

    if effect_persistence_failed?(state) do
      {:error, :effect_reconciliation_required, state}
    else
      state =
        state
        |> cancel_provider_request()
        |> reconcile_interrupted_checkpoint()

      finish_external_continuation_settlement(state, idle_execution)
    end
  end

  @spec finish_external_continuation_settlement(state(), TurnExecution.t()) ::
          {:ok, state(), pos_integer()} | {:error, term(), state()}
  defp finish_external_continuation_settlement(state, idle_execution) do
    candidate_id = last_non_usage_transcript_id(state.transcript)
    latest = Continuation.latest_boundary_transcript_id(state.continuation)

    cond do
      not is_nil(state.continuation.tool_checkpoint) ->
        {:error, :effect_reconciliation_required, state}

      is_nil(latest) or (not is_nil(candidate_id) and candidate_id > latest) ->
        {transcript_id, candidate} = completion_boundary_entry(state)

        case Continuation.complete_external(state.continuation, transcript_id, idle_execution) do
          {:ok, continuation} ->
            {:ok,
             %{
               candidate
               | continuation: continuation,
                 completed_turns: increment_completed_turns(candidate.completed_turns)
             }, transcript_id}

          {:error, reason} ->
            {:error, reason, state}
        end

      true ->
        {:ok, state, latest}
    end
  end

  @spec persist_external_turn_boundary(
          state(),
          TurnExecution.t(),
          TurnExecution.t(),
          Request.t() | nil
        ) :: state()
  defp persist_external_turn_boundary(state, completing, idle_execution, source_request) do
    case persist_completed_boundary(state) do
      {persisted, :ok} ->
        lift_usage_limit(persisted)

        %{persisted | overflow_recovery: nil}
        |> broadcast_context_usage(persisted.continuation.messages)
        |> settle_task_turn(source_request, :done, nil)
        |> apply_queued_model()
        |> finish_held_provider_turn(completing, idle_execution)

      {persisted, {:error, _reason}} ->
        message =
          "The turn finished in memory but could not be saved. Its result is not yet durable."

        persisted
        |> settle_task_turn(source_request, :failed, message)
        |> fail_completed_turn(completing, message)
    end
  end

  @spec fail_reported_provider_turn(state(), TurnExecution.t(), Event.token_usage() | nil) ::
          state()
  defp fail_reported_provider_turn(state, source_execution, usage) do
    source_request = state.continuation.active_request

    state =
      state
      |> collapse_transcript_thinking()
      |> apply_request_usage_once(request_id_of(source_request), usage)

    {state, outcome_result} = apply_provider_outcome(state, nil)
    {state, _boundary_result} = persist_completed_boundary(state)

    case outcome_result do
      {:reported, message} ->
        state
        |> resolve_reported_error_recovery()
        |> settle_task_turn(source_request, :failed, message)
        |> settle_reported_failure(source_execution, message)
        |> recover_trusted_overflow()

      {kind, message} when kind in [:interrupted, :rejected] ->
        state
        |> settle_task_turn(source_request, :failed, message)
        |> fail_completed_turn(source_execution, message)
    end
  end

  @spec recover_trusted_overflow(state()) :: state()
  defp recover_trusted_overflow(%{provider: provider} = state)
       when is_registered_external_provider(provider),
       do: state

  defp recover_trusted_overflow(state), do: recover_overflow(state)

  @spec continue_or_drain_yielded_turn(state(), TurnExecution.t(), map() | nil) :: state()
  defp continue_or_drain_yielded_turn(%{drain_mode: nil} = state, completing, source_request) do
    hold_for_round_compaction(state, completing, source_request)
  end

  defp continue_or_drain_yielded_turn(state, completing, source_request) do
    pause_for_drain(state, completing, source_request)
  end

  @spec settle_active_task_turn(state(), :failed | :stopped, String.t()) :: state()
  defp settle_active_task_turn(state, status, message),
    do: settle_task_turn(state, state.continuation.active_request, status, message)

  @spec settle_task_turn(state(), Request.t() | nil, :done | :failed | :stopped, String.t() | nil) ::
          state()
  defp settle_task_turn(
         %{task_turn: %TaskTurn{} = task} = state,
         %Request{request_id: id},
         status,
         message
       ) do
    if TaskTurn.observes?(task, id) do
      TaskTurn.settle(task, status, message, session_model_label(state))
      %{state | task_turn: nil}
    else
      state
    end
  end

  defp settle_task_turn(state, _request, _status, _message), do: state

  @spec session_model_label(state()) :: String.t() | nil
  defp session_model_label(%{model_selection: %ModelSelection{route: route}}),
    do: "#{route.model_provider}:#{route.model_id}"

  defp session_model_label(%{provider: %{model_name: model}})
       when is_binary(model) and model != "" and model != "unknown",
       do: model

  defp session_model_label(_state), do: nil

  @spec fail_completed_turn(state(), TurnExecution.t(), String.t()) :: state()
  defp fail_completed_turn(state, completing, message) do
    execution = TurnExecution.fail(completing, message)

    state
    |> mark_unsaved_active_tools()
    |> notify_hooks(:error, message)
    |> announce_turn_status(execution)
    |> append_error_message_once(message)
    |> notify_messages_changed()
    |> broadcast({:error, message})
    |> Map.put(:turn_execution, execution)
  end

  # The provider error event already reported this failure through report_turn_error/2, which owns its
  # transcript message, notification, and error broadcast. Completion only settles the turn.
  @spec settle_reported_failure(state(), TurnExecution.t(), String.t()) :: state()
  defp settle_reported_failure(state, completing, message) do
    execution = TurnExecution.fail(completing, message)

    state
    |> mark_unsaved_active_tools()
    |> announce_turn_status(execution)
    |> notify_messages_changed()
    |> Map.put(:turn_execution, execution)
  end

  @spec mark_unsaved_active_tools(state()) :: state()
  defp mark_unsaved_active_tools(state) do
    transcript =
      Enum.reduce(TurnExecution.active_tools(state.turn_execution), state.transcript, fn
        {id, _name}, transcript ->
          Transcript.update_tool_call(transcript, id, fn
            %ToolCall{status: :running} = tool ->
              ToolCall.error(tool, indeterminate_tool_text(tool.result), tool.output)

            settled ->
              settled
          end)
      end)

    %{state | transcript: transcript}
  end

  defp indeterminate_tool_text(""),
    do: "Outcome indeterminate after interruption; the tool was not rerun."

  defp indeterminate_tool_text(partial),
    do: "Outcome indeterminate after interruption; the tool was not rerun.\n\n" <> partial

  @spec apply_provider_outcome(state(), Outcome.t() | nil) ::
          {state(),
           :accepted
           | {:reported, String.t()}
           | {:interrupted, String.t()}
           | {:rejected, String.t()}}
  defp apply_provider_outcome(state, nil) do
    state = reconcile_after_interruption(state)

    case TurnExecution.error(state.turn_execution) do
      nil -> {state, {:interrupted, "Agent response ended before a continuation was returned."}}
      reported -> {state, {:reported, reported}}
    end
  end

  defp apply_provider_outcome(state, %Outcome{} = outcome) do
    state = revoke_execution_authority(state)

    if effect_persistence_failed?(state) do
      message =
        "Provider outcome could not be committed after an effect persistence failure. The active request was preserved until reload."

      {state, {:rejected, message}}
    else
      commit_provider_outcome(state, outcome)
    end
  end

  @spec commit_provider_outcome(state(), Outcome.t()) ::
          {state(), :accepted | {:rejected, String.t()}}
  defp commit_provider_outcome(state, outcome) do
    {transcript_id, candidate} = completion_boundary_entry(state)

    case Continuation.complete(state.continuation, outcome, transcript_id) do
      {:ok, continuation} ->
        next_completed_turns =
          if outcome.yielded?,
            do: candidate.completed_turns,
            else: increment_completed_turns(candidate.completed_turns)

        {%{
           candidate
           | continuation: continuation,
             completed_turns: next_completed_turns
         }
         |> revoke_execution_authority()
         |> freeze_checklist(transcript_id), :accepted}

      {:error, reason} ->
        state = reconcile_rejected_outcome(state)

        message =
          "Provider outcome was rejected (#{inspect(reason)}). The active request was canceled and the last durable continuation was preserved."

        {state, {:rejected, message}}
    end
  end

  @spec reconcile_rejected_outcome(state()) :: state()
  defp reconcile_rejected_outcome(state) do
    state = cancel_provider_request(state)

    if state.continuation.tool_checkpoint do
      reconcile_interrupted_checkpoint(state)
    else
      state
    end
  end

  @spec reconcile_after_interruption(state()) :: state()
  defp reconcile_after_interruption(%{provider: provider} = state)
       when is_registered_external_provider(provider),
       do: state |> cancel_external_tool_grace_timer() |> recover_interrupted_request()

  defp reconcile_after_interruption(state) do
    state
    |> cancel_provider_request()
    |> reconcile_interrupted_checkpoint()
  end

  @spec freeze_checklist(state(), pos_integer()) :: state()
  defp freeze_checklist(state, transcript_id) do
    archive = ChecklistArchive.record(state.checklist_archive, transcript_id, state.checklist)
    %{state | checklist_archive: archive}
  end

  @spec completion_boundary_entry(state()) :: {pos_integer(), state()}
  defp completion_boundary_entry(state) do
    floor_id = Continuation.next_boundary_floor(state.continuation)

    case last_non_usage_transcript_id(state.transcript) do
      id when is_integer(id) and id >= floor_id ->
        {id, state}

      _no_fresh_entry ->
        transcript = Transcript.advance_next_id(state.transcript, floor_id)

        candidate =
          append_msg(
            %{state | transcript: transcript},
            Message.system("Model response recorded.", :info)
          )

        {transcript.next_id, candidate}
    end
  end

  @spec last_non_usage_transcript_id(Transcript.t()) :: pos_integer() | nil
  defp last_non_usage_transcript_id(transcript) do
    entries = Enum.reverse(Transcript.messages_with_ids(transcript))

    case entries do
      [] ->
        nil

      [{fallback_id, _message} | _rest] ->
        Enum.find_value(entries, fallback_id, fn
          {_id, {:usage, _usage}} -> nil
          {id, _message} -> id
        end)
    end
  end

  @spec reconcile_checkpoint_and_notice(state(), interruption()) :: state()
  defp reconcile_checkpoint_and_notice(state, cause) do
    {state, appended_stop_notice?} = reconcile_interrupted_checkpoint_with_status(state, cause)

    state = clear_blocked_stopped_request(state)

    if appended_stop_notice? or not is_nil(state.continuation.tool_checkpoint) or
         effect_persistence_failed?(state),
       do: state,
       else: append_system_message(state, interruption_notice(cause), :info)
  end

  @spec reconcile_interrupted_checkpoint(state(), interruption()) :: state()
  defp reconcile_interrupted_checkpoint(state, cause \\ :aborted) do
    {next, _appended_stop_notice?} = reconcile_interrupted_checkpoint_with_status(state, cause)
    next
  end

  @spec reconcile_interrupted_checkpoint_with_status(state(), interruption(), String.t()) ::
          {state(), boolean()}
  defp reconcile_interrupted_checkpoint_with_status(state, cause, partial \\ "")

  defp reconcile_interrupted_checkpoint_with_status(
         %{continuation: %Continuation{tool_checkpoint: nil}} = state,
         _cause,
         _partial
       ),
       do: {state, false}

  defp reconcile_interrupted_checkpoint_with_status(state, cause, partial) do
    state = interrupt_live_effects(state, cause)

    if effect_persistence_failed?(state) do
      {state, false}
    else
      case reconciliation_outputs(state) do
        {:ok, outputs} ->
          finish_interrupted_checkpoint_reconciliation(state, outputs, cause, partial)

        {:error, reason} ->
          failed =
            state
            |> record_effect_persistence_failure({:effect_reconciliation_failed, reason})
            |> append_error_message_once(
              "Interrupted effect reconciliation could not inspect retained delivery state. The durable checkpoint was preserved; reload the session to retry safely."
            )
            |> broadcast({:error, "Effect reconciliation failed: #{inspect(reason)}"})

          {failed, false}
      end
    end
  end

  @spec finish_interrupted_checkpoint_reconciliation(
          state(),
          %{optional(String.t()) => Output.t()},
          interruption(),
          String.t()
        ) :: {state(), boolean()}
  defp finish_interrupted_checkpoint_reconciliation(state, outputs, cause, partial) do
    notice = fn indeterminate_count, not_executed_count ->
      live_reconciliation_notice(cause, indeterminate_count, not_executed_count)
    end

    {candidate, entry_exists?} =
      build_reconciled_checkpoint_candidate(state, outputs, cause, notice, partial)

    case commit_effect_snapshot(state, candidate) do
      {:ok, committed} ->
        {committed, cause == :stopped and not entry_exists?}

      {:error, {:snapshot_commit_uncertain, reason}} ->
        failed =
          candidate
          |> record_effect_persistence_failure({:effect_reconciliation_uncertain, reason})
          |> append_error_message_once(
            "Interrupted effect reconciliation commit status is uncertain. Further model execution is blocked; reload the session to inspect disk state."
          )
          |> broadcast({:error, "Effect reconciliation commit uncertain: #{inspect(reason)}"})

        {failed, false}

      {:error, reason} ->
        failed =
          state
          |> record_effect_persistence_failure({:effect_reconciliation_failed, reason})
          |> append_error_message_once(
            "Interrupted effect reconciliation could not be saved. Further model execution is blocked; reload the session to retry safely."
          )
          |> broadcast({:error, "Effect reconciliation save failed: #{inspect(reason)}"})

        {failed, false}
    end
  end

  @spec build_reconciled_checkpoint_candidate(
          state(),
          %{optional(String.t()) => Output.t()},
          interruption(),
          (non_neg_integer(), non_neg_integer() -> {String.t(), Message.system_level()} | nil),
          String.t()
        ) :: {state(), boolean()}
  defp build_reconciled_checkpoint_candidate(state, outputs, cause, notice_builder, partial \\ "") do
    floor_id = Continuation.next_boundary_floor(state.continuation)

    staged = Map.update!(state, :transcript, &Transcript.advance_next_id(&1, floor_id))

    {_results, reconciliation} =
      prepared = Continuation.prepare_reconciliation(staged.continuation, outputs)

    staged = reconcile_transcript_tool_calls(staged, reconciliation, cause)

    last_id = last_non_usage_transcript_id(staged.transcript)
    entry_exists? = is_integer(last_id) and last_id >= floor_id
    transcript_id = if entry_exists?, do: last_id, else: max(floor_id, staged.transcript.next_id)

    {continuation, _entries} =
      Continuation.finish_reconciliation(staged.continuation, prepared, transcript_id, partial)

    indeterminate_count = Enum.count(reconciliation, &(&1.status == :indeterminate))
    not_executed_count = Enum.count(reconciliation, &(&1.status == :not_executed))

    notice =
      case {notice_builder.(indeterminate_count, not_executed_count), entry_exists?} do
        {nil, false} when cause == :stopped -> {interruption_notice(:stopped), :info}
        {built, _exists?} -> built
      end

    candidate =
      staged
      |> Map.put(:continuation, continuation)
      |> freeze_checklist(transcript_id)
      |> attach_reconciliation_notice(notice, entry_exists?, continuation.next_boundary_id)

    {candidate, entry_exists?}
  end

  @spec attach_reconciliation_notice(
          state(),
          {String.t(), Message.system_level()} | nil,
          boolean(),
          pos_integer()
        ) :: state()
  defp attach_reconciliation_notice(state, nil, _entry_exists?, next_boundary_id) do
    Map.update!(state, :transcript, &Transcript.advance_next_id(&1, next_boundary_id))
  end

  defp attach_reconciliation_notice(state, {text, level}, true, next_boundary_id) do
    state
    |> Map.update!(:transcript, &Transcript.advance_next_id(&1, next_boundary_id))
    |> append_system_message(text, level)
  end

  defp attach_reconciliation_notice(state, {text, level}, false, next_boundary_id) do
    state
    |> append_system_message(text, level)
    |> Map.update!(:transcript, &Transcript.advance_next_id(&1, next_boundary_id))
  end

  @spec live_reconciliation_notice(
          interruption(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {String.t(), Message.system_level()} | nil
  defp live_reconciliation_notice(:stopped, _indeterminate, _not_executed), do: nil

  defp live_reconciliation_notice(:aborted, indeterminate_count, not_executed_count) do
    {
      "Interrupted tool-call group reconciled without replay: " <>
        "#{indeterminate_count} admitted call(s) are indeterminate and " <>
        "#{not_executed_count} unadmitted call(s) were not executed.",
      if(indeterminate_count == 0, do: :info, else: :error)
    }
  end

  @spec reconcile_transcript_tool_calls(state(), [map()], interruption()) :: state()
  defp reconcile_transcript_tool_calls(
         %{continuation: %{tool_checkpoint: checkpoint}} = state,
         reconciliation,
         cause
       ) do
    transcript =
      checkpoint.calls
      |> Enum.zip(reconciliation)
      |> Enum.reduce(state.transcript, fn {call, result}, transcript ->
        identity = {checkpoint.request_id, checkpoint.checkpoint_id, result.tool_call_id}

        Transcript.upsert_checkpoint_tool_call(
          transcript,
          identity,
          checkpoint.tail,
          fn tool_call ->
            {:tool_call, reconciled} = reconcile_transcript_tool_call(tool_call, result)
            keep_stopped(reconciled, tool_call, cause)
          end,
          fn -> ToolCall.new(call.tool_call_id, call.name, call.arguments, identity) end
        )
      end)

    %{state | transcript: transcript}
  end

  # A call the user stopped stays stopped, even though its outcome is uncertain:
  # the reconciled result text still says what the model was told.
  @spec keep_stopped(ToolCall.t(), ToolCall.t(), interruption()) :: ToolCall.t()
  defp keep_stopped(
         %ToolCall{status: :error} = reconciled,
         %ToolCall{status: :cancelled},
         :stopped
       ),
       do: ToolCall.reconcile(reconciled, :cancelled, nil, reconciled.result, reconciled.output)

  defp keep_stopped(reconciled, _tool_call, _cause), do: reconciled

  @spec reconcile_transcript_tool_call(ToolCall.t(), map() | nil, String.t() | nil) :: Message.t()
  defp reconcile_transcript_tool_call(tool_call, result, authored_text \\ nil)

  defp reconcile_transcript_tool_call(
         tool_call,
         %{
           status: status,
           result_message: %ReqLLM.Message{metadata: metadata} = result_message
         },
         authored_text
       )
       when status in [:completed, :indeterminate, :not_executed] do
    result = result_message_text(result_message)
    output = Map.get(metadata || %{}, :output)

    result =
      if status != :completed and output == nil and tool_call.result != "" do
        result <> "\n\nPrevious tool result:\n" <> tool_call.result
      else
        result
      end

    case ToolCall.saved_outcome(metadata || %{}) do
      {:ok, :error, nil} when status == :not_executed ->
        {:tool_call, ToolCall.reconcile_not_executed(tool_call, result, output)}

      {:ok, outcome, reason} ->
        {:tool_call,
         ToolCall.reconcile(tool_call, outcome, reason, result, output, authored_text)}

      {:error, :invalid_tool_outcome} ->
        {:tool_call, ToolCall.reconcile(tool_call, :error, nil, result, output)}
    end
  end

  defp reconcile_transcript_tool_call(tool_call, _unrelated, _authored_text),
    do: {:tool_call, tool_call}

  @spec reconciliation_outputs(state()) ::
          {:ok, %{optional(String.t()) => Output.t()}} | {:error, term()}
  defp reconciliation_outputs(%{continuation: %Continuation{tool_checkpoint: checkpoint}} = state) do
    with {:ok, store} <- ensure_artifact_store(state) do
      Enum.reduce_while(checkpoint.calls, {:ok, %{}}, fn call, acc ->
        reconcile_checkpoint_call(store, checkpoint, call, acc)
      end)
    end
  rescue
    ArgumentError -> {:error, :artifact_runtime_unavailable}
  catch
    :exit, reason -> {:error, {:artifact_runtime_unavailable, reason}}
  end

  @spec reconcile_checkpoint_call(GenServer.server(), map(), map(), {:ok, map()}) ::
          {:cont, {:ok, map()}} | {:halt, {:error, term()}}
  defp reconcile_checkpoint_call(store, checkpoint, call, acc) do
    identity = {checkpoint.request_id, checkpoint.checkpoint_id, call.tool_call_id}

    case FileChange.reconcile_delivery(store, identity) do
      :ok -> reconcile_delivery_output(call, acc, store, checkpoint.checkpoint_id)
      {:error, _reason} = error -> {:halt, error}
    end
  end

  @spec reconcile_delivery_output(map(), {:ok, map()}, GenServer.server(), String.t()) ::
          {:cont, {:ok, map()}} | {:halt, {:error, term()}}
  defp reconcile_delivery_output(
         %{status: :admitted} = call,
         {:ok, outputs},
         store,
         checkpoint_id
       ) do
    case ArtifactStore.lookup_delivery(store, {:delivery, checkpoint_id, call.tool_call_id}) do
      {:ok, stored} ->
        {:cont, {:ok, Map.put(outputs, call.tool_call_id, indeterminate_output(stored))}}

      {:error, :unknown_delivery} ->
        {:cont, {:ok, outputs}}

      {:error, reason} ->
        {:halt, {:error, reason}}
    end
  end

  defp reconcile_delivery_output(_call, acc, _store, _checkpoint_id), do: {:cont, acc}

  @spec indeterminate_output(MingaAgent.ArtifactStore.Stored.t()) :: Output.t()
  defp indeterminate_output(stored) do
    reference = stored.reference
    count = reference.items || reference.bytes
    unit = if reference.items == nil, do: :bytes, else: :items
    kind = if stored.capture == :complete, do: :full, else: :captured_prefix
    total = if stored.capture == :complete, do: count, else: :unknown
    {:ok, selection} = Range.new(kind, unit, 0, count, total)

    presentation =
      if reference.bytes == 0, do: :complete, else: {:truncated, :unknown}

    {:ok, output} =
      Output.new(
        "A retained producer capture exists, but effect completion is indeterminate.",
        stored.capture,
        selection,
        reference: reference,
        presentation: presentation
      )

    output
  end

  @spec result_message_text(ReqLLM.Message.t()) :: String.t()
  defp result_message_text(%ReqLLM.Message{content: content}) when is_binary(content),
    do: content

  defp result_message_text(%ReqLLM.Message{content: content}) when is_list(content) do
    Enum.map_join(content, "", fn
      %ReqLLM.Message.ContentPart{type: :text, text: text} when is_binary(text) -> text
    end)
  end

  @spec persist_completed_boundary(state()) :: {state(), :ok | {:error, term()}}
  defp persist_completed_boundary(state) do
    cond do
      not is_nil(state.continuation.tool_checkpoint) or effect_persistence_failed?(state) ->
        {state, {:error, :effect_reconciliation_required}}

      not is_nil(state.continuation.active_request) ->
        {state, {:error, :request_active}}

      Persistence.enabled?(state.persistence) and not Continuation.durable?(state.continuation) ->
        candidate = %{state | continuation: Continuation.mark_durable(state.continuation)}
        persist_boundary_candidate(state, candidate)

      true ->
        {state, :ok}
    end
  end

  @typep draft_admission :: :preserve | SessionStore.draft_admission()
  @spec persist_boundary_candidate(state(), state(), draft_admission()) ::
          {state(), :ok | {:error, term()}}
  defp persist_boundary_candidate(state, candidate, draft_revision \\ :preserve) do
    draft_revision = snapshot_write_mode(state, candidate, draft_revision)

    case save_to_disk(candidate, draft_revision) do
      :ok ->
        {persisted, :ok} =
          candidate
          |> finish_synchronous_save()
          |> then(fn committed ->
            {announce_resumable_boundary(committed, candidate.continuation), :ok}
          end)

        {persisted, :ok}

      {:error, {:draft_commit_uncertain, :admit_draft, _, _}} = error ->
        {state, error}

      {:error, reason} ->
        Minga.Log.error(
          :agent,
          "[Agent.Session] failed to commit resumable boundary #{state.session_id}: #{inspect(reason)}"
        )

        {:ok, saving_persistence, timer_to_cancel} = Persistence.begin_save(state.persistence)
        cancel_runtime_timer(timer_to_cancel)

        failed =
          %{state | persistence: saving_persistence}
          |> append_error_message_once(@boundary_save_failure_message)
          |> broadcast(:messages_changed)
          |> broadcast({:error, "Conversation save failed: #{inspect(reason)}"})
          |> schedule_save_retry()

        {failed, {:error, reason}}
    end
  end

  @spec announce_resumable_boundary(state(), Continuation.t()) :: state()
  defp announce_resumable_boundary(state, %Continuation{active_request: nil} = continuation),
    do: broadcast(state, {:resumable_boundary, continuation.revision})

  defp announce_resumable_boundary(state, %Continuation{}), do: state

  @spec commit_conversation_transition(state(), state()) ::
          {:ok, state()} | {:error, term(), state()}
  defp commit_conversation_transition(previous, candidate) do
    case commit_session_transition(previous, candidate) do
      {:ok, committed} ->
        {:ok, committed |> invalidate_connection(:conversation) |> publish_connection()}

      {:error, reason, failed} ->
        {:error, reason, failed}
    end
  end

  @spec commit_session_transition(state(), state()) ::
          {:ok, state()} | {:error, term(), state()}
  defp commit_session_transition(previous, candidate) do
    case persist_session_transition(candidate) do
      {:ok, committed} ->
        {:ok, broadcast(committed, :messages_changed)}

      {:error, reason} ->
        {:error, reason, report_session_transition_failure(previous, reason)}
    end
  end

  @spec persist_session_transition(state(), keyword()) :: {:ok, state()} | {:error, term()}
  defp persist_session_transition(state, save_opts \\ []) do
    if Persistence.enabled?(state.persistence) do
      candidate = durable_save_candidate(state)

      case save_to_disk(candidate, :preserve, save_opts) do
        :ok -> {:ok, finish_synchronous_save(candidate)}
        {:error, reason} -> {:error, reason}
      end
    else
      {:ok, state}
    end
  end

  @spec report_session_transition_failure(state(), term()) :: state()
  defp report_session_transition_failure(state, reason) do
    message =
      "Conversation save failed. The previous durable conversation remains available; this change was not saved."

    Minga.Log.error(
      :agent,
      "[Agent.Session] failed to persist session transition: #{inspect(reason)}"
    )

    state
    |> append_error_message_once(message)
    |> broadcast({:error, "Conversation save failed: #{inspect(reason)}"})
    |> notify_messages_changed()
  end

  @spec collapse_transcript_thinking(state()) :: state()
  defp collapse_transcript_thinking(state) do
    %{
      state
      | transcript:
          Transcript.collapse_thinking(state.transcript, System.monotonic_time(:millisecond))
    }
  end

  @spec collapse_failed_thinking(state()) :: state()
  defp collapse_failed_thinking(state) do
    collapsed = collapse_transcript_thinking(state)

    if collapsed.transcript == state.transcript,
      do: state,
      else: notify_messages_changed(collapsed)
  end

  @spec summarize_completed_reply(state()) :: state()
  defp summarize_completed_reply(%{reply_facts: %{entry_id: id} = facts} = state)
       when is_integer(id) do
    state = %{state | reply_facts: nil}

    case MapSet.size(facts.files) do
      0 ->
        state

      files ->
        summary = %{
          files_changed: files,
          duration_ms: System.monotonic_time(:millisecond) - facts.started_at_ms
        }

        state
        |> Map.update!(:transcript, &Transcript.summarize_reply(&1, id, summary))
        |> broadcast(:messages_changed)
    end
  end

  defp summarize_completed_reply(state), do: %{state | reply_facts: nil}

  @spec finish_provider_turn(state(), TurnExecution.t()) :: state()
  defp finish_provider_turn(%{drain_mode: mode} = state, completing) when mode != nil do
    {:ok, execution} = TurnExecution.hold_completion(completing)
    complete_held_turn(state, execution)
  end

  defp finish_provider_turn(state, completing) do
    release_finished_turn(state, completing, TurnExecution.finish_completion(completing))
  end

  @spec finish_held_provider_turn(state(), TurnExecution.t(), TurnExecution.t()) :: state()
  defp finish_held_provider_turn(%{drain_mode: mode} = state, _completing, idle_execution)
       when mode != nil do
    complete_held_turn(state, idle_execution)
  end

  defp finish_held_provider_turn(state, completing, idle_execution) do
    release_finished_turn(state, completing, TurnExecution.release_queue(idle_execution))
  end

  @spec complete_held_turn(state(), TurnExecution.t()) :: state()
  defp complete_held_turn(state, execution) do
    state =
      state
      |> notify_hooks(:complete, completion_notification(state))
      |> clear_send_error_recovery()
      |> dispatch_stop()
      |> broadcast(:turn_completed)
      |> announce_turn_status(execution)

    %{state | turn_execution: execution}
  end

  @spec release_finished_turn(
          state(),
          TurnExecution.t(),
          {:idle, TurnExecution.t()}
          | {:send_next, [TurnExecution.content(), ...], TurnExecution.t()}
        ) :: state()
  defp release_finished_turn(state, _completing, {:idle, execution}) do
    state |> complete_held_turn(execution) |> wake_for_job_notices()
  end

  defp release_finished_turn(state, completing, {:send_next, contents, execution}) do
    dispatch_notification(state, :complete, completion_notification(state))
    authored_text = TurnExecution.queued_authored_text(completing, :next_turn)
    state = state |> dispatch_stop() |> broadcast(:turn_completed)

    case compact_before_queue(state, completing) do
      {:ok, compacting} -> compacting
      {:send, state} -> send_queued_turn(state, contents, authored_text, execution)
    end
  end

  # A request that succeeds on a route lifts its usage limit for every session on that route.
  # Losing the registry must not turn a successful provider request into a session crash.
  @spec lift_usage_limit(state()) :: :ok
  defp lift_usage_limit(state) do
    InferenceRouteRegistry.usage_limit_lifted(route_registry(state), state.model_selection)
  catch
    :exit, _reason -> :ok
  end

  @spec report_turn_error(state(), String.t()) :: state()
  defp report_turn_error(state, message),
    do:
      apply_turn_error(state, TurnExecution.report_error(state.turn_execution, message), message)

  @spec apply_turn_error(state(), TurnExecution.t(), String.t()) :: state()
  defp apply_turn_error(state, execution, message) do
    state =
      state
      |> notify_hooks(:error, message)
      |> announce_turn_status(execution)
      |> append_error_message_once(message)
      |> notify_messages_changed()
      |> broadcast({:error, message})

    %{state | turn_execution: execution}
  end

  @spec mark_provider_failed(state(), String.t()) :: state()
  defp mark_provider_failed(state, message) do
    state = cancel_external_tool_grace_timer(state)
    source_execution = state.turn_execution
    execution = TurnExecution.fail(source_execution, message)

    state =
      state
      |> settle_active_task_turn(:failed, message)
      |> interrupt_execution_approval(source_execution)
      |> interrupt_question()
      |> collapse_failed_thinking()
      |> abort_active_tools(source_execution, true)
      |> announce_turn_status(execution)

    %{state | turn_execution: execution}
  end

  @spec restore_turn_execution(state(), TurnExecution.t()) :: state()
  defp restore_turn_execution(state, execution) do
    # A send still being admitted belongs to the conversation that is being replaced.
    CancellationGate.retire_session(self())

    state =
      state
      |> clear_send_error_recovery()
      |> Map.put(:last_turn_origin, nil)
      |> Map.put(:round_retry_origin, nil)
      |> cancel_external_tool_grace_timer()
      |> interrupt_live_effects(:aborted)
      |> stop_save_waits()
      |> cancel_admission({:error, admission_replaced_message()})

    source_execution = state.turn_execution

    state =
      if TurnExecution.active?(source_execution) do
        state
        |> settle_active_task_turn(:stopped, "The conversation was replaced.")
        |> interrupt_execution_approval(source_execution)
        |> interrupt_question()
        |> abort_provider()
        |> abort_active_tools(source_execution, true)
      else
        state
      end

    state = announce_display_status(state, execution)

    %{state | turn_execution: execution, reply_facts: nil}
  end

  @spec announce_turn_status(state(), TurnExecution.t()) :: state()
  defp announce_turn_status(state, execution) do
    next_target = displayed_queue_target(%{state | turn_execution: execution})

    state =
      state
      |> announce_display_status(execution)
      |> broadcast({:queue_target_changed, next_target})

    case TurnExecution.mode(execution) do
      :exec ->
        state
        |> broadcast({:status_changed, TurnExecution.status(execution)})
        |> maybe_schedule_idle_gc(execution)

      :plan ->
        maybe_schedule_idle_gc(state, execution)
    end
  end

  @spec announce_display_status(state(), TurnExecution.t(), TurnExecution.t() | nil) :: state()
  defp announce_display_status(state, execution, previous_execution \\ nil) do
    previous_execution = previous_execution || state.turn_execution
    previous = TurnExecution.display_status(previous_execution)
    next = TurnExecution.display_status(execution)

    state =
      if TurnExecution.active?(previous_execution) and not TurnExecution.active?(execution) do
        state
        |> retire_edit_cursors()
        |> maybe_notify_drain_settled()
      else
        state
      end

    state = sync_external_turn_watch(state, execution)
    projected = %{state | turn_execution: execution}
    next_target = active_turn_target(projected)
    CancellationGate.sync_turn(self(), projected.session_id, next_target)

    state
    |> announce_display_status_change(previous, next)
    |> broadcast({:stop_target_changed, next_target})
    |> announce_continue_target_change(%{state | turn_execution: previous_execution}, projected)
  end

  @spec retire_edit_cursors(state()) :: state()
  defp retire_edit_cursors(state) do
    EffectAdmission.retire_cursor_turn(state.cursor_turn)
    Minga.Buffer.clear_minga_cursors(state.session_id)
    %{state | cursor_turn: nil}
  end

  @spec announce_maintenance_transition(state(), state()) :: state()
  defp announce_maintenance_transition(previous, next) do
    next
    |> announce_continue_target_change(previous, next)
    |> broadcast_maintenance_display_status(previous)
    |> broadcast_maintenance_status(previous)
  end

  @spec announce_continue_target_change(state(), state(), state()) :: state()
  defp announce_continue_target_change(broadcast_state, previous, next) do
    case {continue_target(previous), continue_target(next)} do
      {target, target} ->
        broadcast_state

      {_previous, next_target} ->
        broadcast(broadcast_state, {:continue_target_changed, next_target})
    end
  end

  @spec broadcast_maintenance_display_status(state(), state()) :: state()
  defp broadcast_maintenance_display_status(state, previous) do
    announce_display_status_change(
      state,
      TurnExecution.display_status(previous.turn_execution),
      TurnExecution.display_status(state.turn_execution)
    )
  end

  @spec broadcast_maintenance_status(state(), state()) :: state()
  defp broadcast_maintenance_status(state, previous) do
    prev_status = TurnExecution.status(previous.turn_execution)
    next_status = TurnExecution.status(state.turn_execution)

    if prev_status != next_status and TurnExecution.mode(state.turn_execution) == :exec do
      broadcast(state, {:status_changed, next_status})
    else
      state
    end
  end

  @spec announce_display_status_change(
          state(),
          TurnExecution.display_status(),
          TurnExecution.display_status()
        ) :: state()
  defp announce_display_status_change(state, status, status), do: state

  defp announce_display_status_change(state, _previous, next),
    do: broadcast(state, {:display_status_changed, next})

  @spec cancel_waiting_tool(state(), TurnExecution.t()) :: state()
  defp cancel_waiting_tool(state, execution) do
    case TurnExecution.pending_approval(execution) do
      %ToolApproval{tool_call_id: id} = approval ->
        case cancel_waiting_checkpoint(state, approval) do
          {:ok, candidate} ->
            transcript =
              Transcript.update_tool_call(
                candidate.transcript,
                id,
                &ToolCall.reconcile(
                  &1,
                  :cancelled,
                  :before_execution,
                  "Cancelled before approval",
                  nil
                )
              )

            %{candidate | transcript: transcript}

          {:already_completed, result} ->
            checkpoint = state.continuation.tool_checkpoint
            identity = {checkpoint.request_id, checkpoint.checkpoint_id, id}
            install_saved_tool_result(state, identity, result, nil, nil)

          {:error, reason} ->
            append_system_message(
              state,
              "Stop could not establish tool non-execution: #{inspect(reason)}",
              :error
            )
        end

      nil ->
        state
    end
  end

  @spec cancel_waiting_checkpoint(state(), ToolApproval.t()) ::
          {:ok, state()} | {:already_completed, ReqLLM.Message.t()} | {:error, term()}
  defp cancel_waiting_checkpoint(
         %{continuation: %Continuation{tool_checkpoint: nil}} = state,
         _approval
       ),
       do: {:ok, state}

  defp cancel_waiting_checkpoint(
         %{
           continuation: %Continuation{
             active_request: %Request{} = request,
             tool_checkpoint: checkpoint
           }
         } = state,
         approval
       ) do
    case Continuation.cancel_unadmitted_tool(
           state.continuation,
           request.request_id,
           checkpoint.checkpoint_id,
           approval.tool_call_id
         ) do
      {:ok, continuation} -> {:ok, %{state | continuation: continuation}}
      {:already_completed, _result} = saved -> saved
      {:error, _reason} = error -> error
    end
  end

  defp cancel_waiting_checkpoint(_state, _approval), do: {:error, :stale_request}

  @spec interrupt_pending_approval(state()) :: state()
  defp interrupt_pending_approval(state) do
    case TurnExecution.interrupt_approval(state.turn_execution) do
      {:interrupted, approval, execution} ->
        state =
          {state, approval, :interrupted}
          |> reject_pending_approval()
          |> record_approval_resolution()
          |> broadcast_approval_retirement()

        sync_external_turn_watch(%{state | turn_execution: execution}, execution)

      :no_approval ->
        state
    end
  end

  @spec interrupt_execution_approval(state(), TurnExecution.t()) :: state()
  defp interrupt_execution_approval(state, execution) do
    case TurnExecution.pending_approval(execution) do
      %ToolApproval{} = approval ->
        {state, approval, :interrupted}
        |> reject_pending_approval()
        |> record_approval_resolution()
        |> broadcast_approval_retirement()

      nil ->
        state
    end
  end

  @spec send_approval_response(approval_resolution()) :: approval_resolution()
  defp send_approval_response({state, approval, decision}) do
    send_approval_response(approval, decision)
    {state, approval, decision}
  end

  @spec send_approval_response(ToolApproval.t(), approval_decision()) :: :ok
  defp send_approval_response(approval, decision) do
    send(
      approval.reply_to,
      {:tool_approval_response, approval.tool_call_id, execution_decision(decision)}
    )

    :ok
  end

  @spec record_approval_resolution(approval_retirement()) :: approval_retirement()
  defp record_approval_resolution({state, approval, decision} = resolution) do
    record_critical_event(state, :approval_resolved, %{
      approval_id: approval.tool_call_id,
      tool_call_id: approval.tool_call_id,
      session_id: state.session_id,
      request_id: state.continuation.active_request.request_id,
      name: approval.name,
      decision: decision
    })

    resolution
  end

  @spec maybe_append_approval_rejection(approval_resolution()) :: state()
  defp maybe_append_approval_rejection({state, approval, :reject}) do
    transcript =
      Transcript.update_tool_call(state.transcript, approval.tool_call_id, fn tool ->
        ToolCall.deny(tool, "Tool rejected by user")
      end)

    %{state | transcript: transcript}
    |> append_system_message(
      "Denied #{approval.name}: the tool was refused and the agent was notified.",
      :info
    )
  end

  defp maybe_append_approval_rejection({state, _approval, _decision}), do: state

  @spec mark_tool_auto_approved(state(), Event.ToolApproval.t(), trust_scope()) :: state()
  defp mark_tool_auto_approved(state, event, scope) do
    transcript =
      Transcript.update_tool_call(state.transcript, event.tool_call_id, fn tool_call ->
        ToolCall.set_auto_approved_scope(tool_call, scope)
      end)

    %{state | transcript: transcript}
    |> broadcast({:tool_auto_approved, event.tool_call_id, event.name, scope})
    |> notify_messages_changed()
  end

  @spec append_tool_start(state(), Event.ToolStart.t(), trust_scope() | nil) :: state()
  defp append_tool_start(state, event, scope) do
    tool_call =
      case event.execution do
        :waiting ->
          ToolCall.waiting(event.tool_call_id, event.name, event.args, event.invocation_key)

        :running ->
          ToolCall.new(event.tool_call_id, event.name, event.args, event.invocation_key)
      end

    tool_call = ToolCall.set_auto_approved_scope(tool_call, scope)

    # A `task` call names the transcript row it draws, so the editor can open the children it starts from that row.
    event =
      if event.name == "task" and event.invocation_key,
        do: %{event | entry_id: state.transcript.next_id},
        else: event

    state
    |> append_msg({:tool_call, tool_call})
    |> remember_reply_entry()
    |> broadcast({:tool_started, event})
    |> notify_messages_changed()
  end

  @spec finish_tool(state(), Event.ToolEnd.t(), ToolCall.t()) :: state()
  defp finish_tool(state, event, completed_tool) do
    transcript =
      Transcript.update_tool_call(state.transcript, event.tool_call_id, fn _tool_call ->
        completed_tool
      end)

    state = %{state | transcript: transcript}
    status = event.outcome

    record_critical_event(state, :tool_call_finished, %{
      tool_call_id: event.tool_call_id,
      name: event.name,
      result: event.result,
      output: encode_output(event.output),
      status: status,
      reason: event.reason
    })

    state
    |> broadcast({:tool_ended, event})
    |> notify_messages_changed()
  end

  defp record_tool_terminal(tool, %Event.ToolEnd{outcome: :complete} = event, _authored_text),
    do: ToolCall.complete(tool, event.result, event.output)

  defp record_tool_terminal(
         tool,
         %Event.ToolEnd{outcome: :denied, reason: :no_working_folder} = event,
         authored_text
       ),
       do: ToolCall.refuse_without_folder(tool, event.result, event.output, authored_text)

  defp record_tool_terminal(tool, %Event.ToolEnd{outcome: :denied} = event, _authored_text),
    do: ToolCall.deny(tool, event.result, event.output)

  defp record_tool_terminal(tool, %Event.ToolEnd{outcome: :cancelled} = event, _authored_text),
    do: ToolCall.cancel(tool, event.result, event.output)

  defp record_tool_terminal(
         tool,
         %Event.ToolEnd{outcome: :error, reason: :approval_timeout} = event,
         _authored_text
       ),
       do: ToolCall.expire_approval(tool, event.result, event.output)

  defp record_tool_terminal(
         tool,
         %Event.ToolEnd{outcome: :error, reason: nil} = event,
         _authored_text
       ),
       do: ToolCall.error(tool, event.result, event.output)

  @spec encode_output(Output.t() | nil) :: map() | nil
  defp encode_output(nil), do: nil
  defp encode_output(%Output{} = output), do: OutputCodec.encode(output)

  @spec steering_inputs([TurnExecution.content()]) :: {[ReqLLM.Message.t()], [Message.t()]}
  defp steering_inputs([]), do: {[], []}

  # Steering is read only after a step of a running turn, so its message is shown as sent now, inside that reply.
  defp steering_inputs(inputs) do
    content = combine_queued_prompts(inputs)
    {display, _provider_input} = build_user_message(content)
    {[Context.user(content)], [Message.sent_now(display)]}
  end

  # Cancels only the provider work admitted for the active request.
  # Without an active request the provider holds no Session-owned work, so there is nothing to cancel.
  @spec abort_provider(state()) :: state()
  defp abort_provider(
         %{continuation: %Continuation{active_request: %Request{request_id: request_id}}} = state
       ) do
    if external_results_pending?(state.provider, state.turn_execution),
      do: state,
      else: abort_running_provider(state, request_id)
  end

  defp abort_provider(state), do: state

  @spec abort_running_provider(state(), String.t()) :: state()
  defp abort_running_provider(state, request_id) do
    case ProviderLifecycle.pid(state.provider) do
      pid when is_pid(pid) ->
        case invoke_provider_turn(state, :abort, request_id) do
          :ok -> consume_aborted_usage(state, request_id)
          :unconfirmed -> fence_unconfirmed_provider(state, request_id)
        end

      nil ->
        state
    end
  end

  @spec external_results_pending?(ProviderLifecycle.t(), TurnExecution.t()) :: boolean()
  defp external_results_pending?(%{module: MingaAgent.Providers.Native}, _execution), do: false

  defp external_results_pending?(_provider, execution),
    do: TurnExecution.provider_ended?(execution)

  @spec interrupt_provider_tools(state(), TurnExecution.t(), interruption()) :: state()
  defp interrupt_provider_tools(state, execution, cause) do
    if provider_turn_fenced?(state) or external_results_pending?(state.provider, execution),
      do: mark_unsaved_active_tools(state),
      else: abort_active_tools(state, execution, false, cause)
  end

  @spec abort_active_tools(state(), TurnExecution.t(), boolean(), interruption()) :: state()
  defp abort_active_tools(state, execution, notify?, cause \\ :aborted) do
    case TurnExecution.active_tools(execution) do
      [] ->
        state

      tools ->
        state =
          Enum.reduce(tools, state, fn {id, _name}, state ->
            transcript =
              Transcript.update_tool_call(state.transcript, id, &interrupt_tool_call(&1, cause))

            state = %{state | transcript: transcript}
            record_critical_event(state, :tool_call_interrupted, %{tool_call_id: id})
            broadcast(state, {:tool_interrupted, id})
          end)

        if notify?, do: notify_messages_changed(state), else: state
    end
  end

  @spec interrupt_tool_call(ToolCall.t(), interruption()) :: ToolCall.t()
  defp interrupt_tool_call(tool_call, :stopped), do: ToolCall.stop(tool_call)
  defp interrupt_tool_call(tool_call, :aborted), do: ToolCall.abort(tool_call)

  @spec consume_aborted_usage(state(), String.t()) :: state()
  defp consume_aborted_usage(state, request_id) do
    receive do
      {:agent_aborted_usage, ^request_id, usage} ->
        apply_aborted_request_usage(state, request_id, usage)
    after
      0 -> state
    end
  end

  @spec apply_aborted_request_usage(state(), String.t(), Event.token_usage() | nil) :: state()
  defp apply_aborted_request_usage(state, _request_id, nil), do: state

  defp apply_aborted_request_usage(state, request_id, usage) do
    if MapSet.member?(state.settled_usage_request_ids, request_id) do
      state
    else
      state
      |> Map.update!(:settled_usage_request_ids, &MapSet.put(&1, request_id))
      |> apply_turn_usage(usage)
    end
  end

  @spec request_id_of(Request.t() | nil) :: String.t() | nil
  defp request_id_of(%Request{request_id: request_id}), do: request_id
  defp request_id_of(nil), do: nil

  @spec apply_request_usage_once(state(), String.t() | nil, Event.token_usage() | nil) :: state()
  defp apply_request_usage_once(state, _request_id, nil), do: notify_messages_changed(state)

  defp apply_request_usage_once(state, nil, usage), do: apply_turn_usage(state, usage)

  defp apply_request_usage_once(state, request_id, usage) do
    if MapSet.member?(state.settled_usage_request_ids, request_id) do
      notify_messages_changed(state)
    else
      state
      |> Map.update!(:settled_usage_request_ids, &MapSet.put(&1, request_id))
      |> apply_turn_usage(usage)
    end
  end

  @spec normalize_provider_event(Event.t()) :: Event.t()
  defp normalize_provider_event(%Event.AgentEnd{usage: usage} = event),
    do: %{event | usage: normalize_provider_usage(usage)}

  defp normalize_provider_event(event), do: event

  @spec normalize_provider_usage(Event.token_usage() | nil) :: Event.token_usage() | nil
  defp normalize_provider_usage(nil), do: nil

  defp normalize_provider_usage(%{__struct__: MingaAgent.TurnUsage} = usage),
    do: MingaAgent.TurnUsage.normalize(usage)

  defp normalize_provider_usage(usage), do: usage

  @spec apply_turn_usage(state(), Event.token_usage()) :: state()
  defp apply_turn_usage(state, usage) do
    usage = normalize_provider_usage(usage)
    log_turn_usage(usage, state)

    state
    |> retain_task_usage(usage)
    |> Map.update!(:transcript, &Transcript.add_usage(&1, usage))
    |> maybe_append_usage_message(usage)
    |> notify_messages_changed()
  end

  # The native reply usage wire message carries raw counters without provenance, so omit it
  # when tokens are unknown rather than displaying `↑ 0 ↓ 0`; Session Details keeps the record.
  @spec maybe_append_usage_message(state(), Event.token_usage()) :: state()
  defp maybe_append_usage_message(state, %{tokens_provenance: :unknown}), do: state
  defp maybe_append_usage_message(state, usage), do: append_msg(state, Message.usage(usage))

  @spec send_queued_turn(
          state(),
          [TurnExecution.content(), ...],
          String.t() | nil,
          TurnExecution.t()
        ) :: state()
  defp send_queued_turn(state, contents, authored_text, execution) do
    state = apply_queued_model(state)
    combined = combine_queued_prompts(contents)
    {user_message, send_content} = build_user_message(combined)

    with :ok <- images_accepted(state, resolved_image_count(send_content)),
         {:ok, prepared} <- prepare_provider_request(state),
         first_goal = first_goal(prepared, user_message),
         candidate = append_msg(%{prepared | turn_execution: execution}, user_message),
         {:ok, request, admitted} <-
           admit_fresh_prompt(prepared, candidate, {send_content, authored_text}) do
      # The queue left with this request: an open queue view must hear it, as it hears an edit.
      origin = build_turn_origin(request, send_content, authored_text, admitted)

      admitted =
        %{admitted | last_turn_origin: origin, round_retry_origin: nil}
        |> clear_send_error_recovery()
        |> record_user_message_event(user_message)
        |> announce_first_goal(first_goal)
        |> notify_messages_changed()
        |> broadcast(:queues_recalled)

      # Pass the pre-dispatch execution because `admitted` already holds `execution` for queue persistence.
      case send_admitted_prompt(admitted, request, execution, prepared.turn_execution) do
        {:ok, started} -> started
        {:error, reason, failed} -> queued_send_failed(failed, execution, reason)
      end
    else
      {:error, reason} -> retain_unconsumed_inputs(state, reason)
      {:error, reason, failed} -> retain_unconsumed_inputs(failed, reason)
    end
  end

  @spec retain_unconsumed_inputs(state(), term()) :: state()
  defp retain_unconsumed_inputs(state, reason) do
    state = %{state | turn_execution: TurnExecution.abort(state.turn_execution)}
    report_turn_error(state, "Queued input could not be admitted: #{inspect(reason)}")
  end

  @spec handle_approval_response(approval_target(), approval_decision(), state()) ::
          {:reply, :ok | {:error, approval_error()}, state()}
  defp handle_approval_response(
         %ApprovalTarget{
           session_id: session_id,
           request_id: request_id,
           tool_call_id: approval_id
         } = target,
         decision,
         %{
           session_id: session_id,
           continuation: %Continuation{active_request: %Request{request_id: request_id}}
         } = state
       ) do
    with :ok <- validate_approval_liveness(state, approval_id, :response),
         :ok <- validate_pending_move_approval(state.turn_execution, approval_id, decision),
         {:ok, approval, execution} <-
           TurnExecution.resolve_approval(
             state.turn_execution,
             approval_id,
             decision,
             policy_generation(state)
           ) do
      state =
        {state, approval, decision}
        |> approve_prepared_invocation()
        |> begin_approved_tool_execution()
        |> send_approval_response()
        |> record_approval_resolution()
        |> save_project_rules()
        |> maybe_append_approval_rejection()
        |> notify_messages_changed()
        |> broadcast({:approval_resolved, target, decision})
        |> announce_display_status(execution)

      {:reply, :ok, %{state | turn_execution: execution}}
    else
      {:error, :approval_not_found} ->
        {:reply, {:error, :approval_not_found}, state}

      {:error, :decision_not_offered} ->
        {:reply, {:error, :decision_not_offered}, state}

      {:error, :policy_changed} ->
        {:reply, {:error, :policy_changed}, refuse_stale_policy_approval(state, target)}

      {:error, :move_target_changed} ->
        {:reply, {:error, :move_target_changed}, refuse_stale_move_approval(state, target)}

      {:error, :no_pending_approval} ->
        Minga.Log.warning(:agent, "[Session] respond_to_approval called with no pending approval")
        {:reply, {:error, :no_pending_approval}, state}
    end
  end

  defp handle_approval_response(
         %ApprovalTarget{session_id: expected_session_id},
         _decision,
         %{session_id: current_session_id} = state
       )
       when expected_session_id != current_session_id,
       do: {:reply, {:error, :stale_session}, state}

  defp handle_approval_response(%ApprovalTarget{}, _decision, state),
    do: {:reply, {:error, :stale_request}, state}

  @policy_changed_message "Not run: the sandbox settings changed while this command waited for approval. " <>
                            "Call shell again to be asked under the current settings."

  @move_target_changed_message "Not run: the destination or whether it will be created changed while this move waited for approval. " <>
                                 "Call move_to_project again to ask for approval of the current destination."

  @spec validate_pending_move_approval(TurnExecution.t(), String.t(), approval_decision()) ::
          :ok | {:error, :move_target_changed}
  defp validate_pending_move_approval(execution, approval_id, decision)
       when decision != :reject do
    case TurnExecution.pending_approval(execution) do
      %ToolApproval{
        tool_call_id: ^approval_id,
        name: "move_to_project",
        offer: offer,
        move_binding: %MoveBinding{} = binding
      } ->
        if Offer.offered?(offer, decision), do: MoveBinding.validate(binding), else: :ok

      _other ->
        :ok
    end
  end

  defp validate_pending_move_approval(_execution, _approval_id, :reject), do: :ok

  @spec approved_move_binding(state(), Invocation.t(), String.t()) ::
          {:ok, MoveBinding.t()} | {:error, term()}
  defp approved_move_binding(state, invocation, path) do
    case Map.fetch(state.tool_authority.invocations, Invocation.key(invocation)) do
      {:ok, %{approved: true, move_binding: %MoveBinding{raw_path: ^path} = binding}} ->
        {:ok, binding}

      {:ok, %{approved: true, move_binding: {:error, reason}}} ->
        {:error, reason}

      _missing_or_mismatched ->
        {:error, :move_target_changed}
    end
  end

  # The card was shown under other sandbox settings, so neither its approval nor any trust it offered stands.
  # The call is denied with a reason the model can act on; calling shell again shows a card for the current settings.
  @spec refuse_stale_policy_approval(state(), approval_target()) :: state()
  defp refuse_stale_policy_approval(state, target) do
    refuse_stale_approval(
      state,
      target,
      @policy_changed_message,
      "The sandbox settings changed while shell waited, so the card no longer applied."
    )
  end

  @spec refuse_stale_move_approval(state(), approval_target()) :: state()
  defp refuse_stale_move_approval(state, target) do
    refuse_stale_approval(
      state,
      target,
      @move_target_changed_message,
      "The destination for move_to_project changed while it waited, so the card no longer applied."
    )
  end

  @spec refuse_stale_approval(state(), approval_target(), String.t(), String.t()) :: state()
  defp refuse_stale_approval(
         state,
         %ApprovalTarget{tool_call_id: approval_id} = target,
         tool_message,
         system_message
       ) do
    {:ok, approval, execution} =
      TurnExecution.resolve_approval(state.turn_execution, approval_id, :reject)

    {state, approval, :reject} = approve_prepared_invocation({state, approval, :reject})

    send(
      approval.reply_to,
      {:tool_approval_response, approval.tool_call_id, {:reject, tool_message}}
    )

    state =
      {state, approval, :reject}
      |> record_approval_resolution()
      |> maybe_append_approval_rejection()
      |> append_system_message(system_message, :info)
      |> notify_messages_changed()
      |> broadcast({:approval_resolved, target, :reject})
      |> announce_display_status(execution)

    %{state | turn_execution: execution}
  end

  @spec validate_approval_liveness(state(), String.t(), :arrival | :response) ::
          :ok | {:error, :approval_not_found}
  defp validate_approval_liveness(state, tool_call_id, mode \\ :arrival)

  defp validate_approval_liveness(
         %{continuation: %Continuation{active_request: %Request{request_id: request_id}}} =
           state,
         tool_call_id,
         mode
       ) do
    invocation_ended? =
      Enum.any?(state.tool_authority.invocations, fn
        {{^request_id, _checkpoint_id, ^tool_call_id}, entry} ->
          invocation_ended_for_approval?(entry, mode)

        _other ->
          false
      end)

    if invocation_ended? or
         Continuation.tool_call_completed?(state.continuation, tool_call_id),
       do: {:error, :approval_not_found},
       else: :ok
  end

  defp validate_approval_liveness(_state, _tool_call_id, _mode),
    do: {:error, :approval_not_found}

  @spec invocation_ended_for_approval?(map(), :arrival | :response) :: boolean()
  defp invocation_ended_for_approval?(
         %{started: started, approved: approved, failure: failure},
         :arrival
       ),
       do: started or approved or not is_nil(failure)

  defp invocation_ended_for_approval?(
         %{started: started, approved: approved, failure: failure},
         :response
       ) do
    started or approved or
      (not is_nil(failure) and not match?({:tool_outcome_persistence_failed, _}, failure))
  end

  @spec task_draft_identities(DraftSnapshot.t(), :current | [DraftAttachment.identity()]) ::
          [DraftAttachment.identity() | nil]
  defp task_draft_identities(draft, :current),
    do: Enum.map(draft.attachments, &DraftAttachment.identity/1)

  defp task_draft_identities(_draft, shown), do: shown

  @spec handle_attached_prompt(
          state(),
          String.t(),
          [DraftAttachment.identity()],
          prompt_input(),
          GenServer.from() | nil,
          :current | SessionStore.draft_revision()
        ) :: {:reply, term(), state()} | {:noreply, state()} | {:stop, term(), term(), state()}
  defp handle_attached_prompt(
         state,
         record_id,
         shown,
         {content, authored_text},
         reply_to \\ nil,
         expected \\ :current
       ) do
    with :ok <- validate_writable_composer_record(state, record_id),
         false <- TurnExecution.active?(state.turn_execution),
         {:ok, revision, retained} <-
           SessionStore.resolve_draft_attachments(
             record_id,
             shown,
             state.session_store_dir,
             artifact_store_opts(state)
           ),
         :ok <-
           if(expected in [:current, revision],
             do: :ok,
             else: {:error, :draft_attachments_changed}
           ),
         {:ok, prompt} <-
           if(retained == [] and expected != :current,
             do: {:ok, content},
             else: DraftAttachment.append_to_prompt(content, retained, state.model_selection)
           ) do
      admission = if expected == :current, do: revision, else: {:first_task, revision}
      handle_draft_prompt(state, {prompt, authored_text}, admission, reply_to)
    else
      true -> {:reply, {:error, :attachment_send_busy}, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  @spec handle_draft_prompt(
          state(),
          prompt_input(),
          SessionStore.draft_admission(),
          GenServer.from() | nil
        ) ::
          {:reply, term(), state()} | {:noreply, state()} | {:stop, term(), term(), state()}
  defp handle_draft_prompt(state, prompt, admission, reply_to \\ nil) do
    case handle_prompt(prompt, :steering, state, admission, reply_to) do
      {:reply,
       {:error,
        {:conversation_persistence_failed, {:draft_commit_uncertain, :admit_draft, _, _}} = reason},
       failed} ->
        {:stop, reason, {:error, reason}, failed}

      reply ->
        reply
    end
  end

  # At plain prompt entry points a binary is the whole user input. A list of
  # already-prepared parts doesn't say which text the user wrote.
  @spec prompt_input(TurnExecution.content()) :: prompt_input()
  defp prompt_input(content) when is_binary(content), do: {content, content}
  defp prompt_input(parts) when is_list(parts), do: {parts, nil}

  @spec handle_idle_composer_send(state(), String.t(), prompt_input(), prompt_reply()) ::
          {:reply, term(), state()} | {:noreply, state()}
  defp handle_idle_composer_send(state, record_id, input, reply_to) do
    cond do
      state.session_id != record_id ->
        {:reply, {:error, :stale_target}, state}

      blocked_effect_state?(state) ->
        {:reply, {:error, :effect_reconciliation_required}, state}

      TurnExecution.active?(state.turn_execution) ->
        {:reply, {:error, :queue_target_unavailable}, state}

      true ->
        input
        |> handle_prompt(:steering, state, :preserve, reply_to)
        |> reply_to_composer_send()
    end
  end

  @spec handle_recalled_send(state(), String.t(), prompt_input(), prompt_reply()) ::
          {:reply, term(), state()} | {:noreply, state()}
  defp handle_recalled_send(state, record_id, input, reply_to) do
    case validate_recalled_input(input) do
      :ok -> handle_idle_composer_send(state, record_id, input, reply_to)
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  @spec validate_recalled_input(prompt_input()) :: :ok | {:error, :invalid_recalled_input}
  defp validate_recalled_input({content, authored_text}) do
    if recalled_content?(content) and (is_nil(authored_text) or recalled_text?(authored_text)),
      do: :ok,
      else: {:error, :invalid_recalled_input}
  end

  @spec recalled_content?(term()) :: boolean()
  defp recalled_content?(parts) when is_list(parts) do
    Enum.all?(parts, fn
      %ReqLLM.Message.ContentPart{type: :text, text: text, metadata: metadata}
      when is_map(metadata) and map_size(metadata) == 0 ->
        recalled_text?(text)

      %ReqLLM.Message.ContentPart{
        type: :image,
        data: data,
        media_type: "image/" <> _format,
        metadata: %{filename: filename, size_display: size_display} = metadata
      }
      when is_binary(data) and is_binary(filename) and is_binary(size_display) and
             map_size(metadata) == 2 ->
        true

      _invalid ->
        false
    end)
  end

  defp recalled_content?(text), do: recalled_text?(text)

  # A recalled prompt has no draft object table. A marker in it must never resolve against the saved draft.
  @spec recalled_text?(term()) :: boolean()
  defp recalled_text?(text) when is_binary(text),
    do:
      String.valid?(text) and not String.contains?(text, <<0>>) and
        not DraftImages.markers?(text) and not DraftFileMentions.markers?(text)

  defp recalled_text?(_text), do: false

  @spec handle_prompt(
          prompt_input(),
          TurnExecution.prompt_kind(),
          state(),
          draft_admission(),
          prompt_reply()
        ) :: {:reply, term(), state()} | {:noreply, state()}
  defp handle_prompt(content, kind, state, draft_revision \\ :preserve, reply_to \\ nil)

  @typep prompt_reply :: GenServer.from() | {GenServer.from(), TaskTurn.target()} | nil

  defp handle_prompt(_content, _kind, %{drain_mode: mode} = state, _draft, _to)
       when mode != nil do
    {:reply, {:error, :draining}, state}
  end

  defp handle_prompt(content, kind, state, draft_revision, reply_to) do
    cond do
      blocked_effect_state?(state) ->
        {:reply, {:error, :effect_reconciliation_required}, state}

      provider_turn_fenced?(state) ->
        {:reply, {:error, @unconfirmed_provider_turn}, state}

      not is_nil(state.route_rollback_failure) ->
        {:reply, {:error, {:provider_route_restore_failed, state.route_rollback_failure}}, state}

      true ->
        dispatch_admitted_prompt(content, kind, state, draft_revision, reply_to)
    end
  end

  @spec dispatch_admitted_prompt(
          prompt_input(),
          TurnExecution.prompt_kind(),
          state(),
          draft_admission(),
          prompt_reply()
        ) :: {:reply, term(), state()} | {:noreply, state()}
  defp dispatch_admitted_prompt(
         _content,
         _kind,
         %{credential_readiness: :checking} = state,
         _draft,
         _to
       ) do
    {:reply, {:error, :credentials_pending}, state}
  end

  defp dispatch_admitted_prompt(
         _content,
         _kind,
         %{
           credentials_configured: false,
           initial_resolution_problem?: true,
           connection: connection
         } =
           state,
         _draft,
         _to
       ) do
    case Connection.problem(connection) do
      {:resolution, reason} -> {:reply, {:error, ModelResolver.message(reason)}, state}
      _other -> {:reply, {:error, :credentials_not_configured}, state}
    end
  end

  defp dispatch_admitted_prompt(
         _content,
         _kind,
         %{credentials_configured: false} = state,
         _draft,
         _to
       ) do
    # No usable provider yet. Refuse locally so callers can preserve the draft instead of clearing it.
    {:reply, {:error, :credentials_not_configured}, state}
  end

  defp dispatch_admitted_prompt(
         content,
         kind,
         %{provider: provider} = state,
         draft_revision,
         reply_to
       )
       when ProviderLifecycle.is_detached(provider) do
    {state, refresh_result} = refresh_credentials_state_result(state)

    case {ProviderLifecycle.pid(state.provider), refresh_result} do
      {_provider, {:error, reason}} ->
        {:reply, {:error, reason}, state}

      {nil, :ok} ->
        case {retryable_provider_failure?(ProviderLifecycle.failure_reason(state.provider)),
              TurnExecution.error(state.turn_execution)} do
          {false, message} when is_binary(message) and message != "" ->
            {:reply, {:error, message}, state}

          _other ->
            {:reply, {:error, :provider_not_ready}, state}
        end

      {_provider, :ok} ->
        dispatch_admitted_prompt(content, kind, state, draft_revision, reply_to)
    end
  end

  defp dispatch_admitted_prompt(content, kind, state, draft_revision, reply_to) do
    case validate_initial_contributed_before_dispatch(state) do
      {:ok, validated_state} ->
        dispatch_validated_prompt(content, kind, validated_state, draft_revision, reply_to)

      {:error, message} ->
        {:reply, {:error, message}, state}
    end
  end

  @spec dispatch_validated_prompt(
          prompt_input(),
          TurnExecution.prompt_kind(),
          state(),
          draft_admission(),
          prompt_reply()
        ) :: {:reply, term(), state()} | {:noreply, state()}
  defp dispatch_validated_prompt(content, kind, state, draft_revision, reply_to) do
    cond do
      not task_turn_scope?(state, task_target(reply_to)) ->
        {:reply, {:error, :project_mismatch}, state}

      MingaAgent.WorkingFolder.read_only?(state.working_folder) ->
        refuse_read_only(state)

      true ->
        case place_draft_images(state, content) do
          {:ok, content} -> admit_prompt(content, kind, state, draft_revision, reply_to)
          {:error, _reason} = error -> {:reply, error, state}
        end
    end
  end

  # A composer image sits in the prompt text as a marker character. Here each marker
  # becomes its stored image, at its place in the text, and the authored text the
  # transcript shows gets the marker's label instead. A marker with no stored image
  # is dropped, as the composer showed it as plain text. Any already-resolved image
  # parts (such as `@file` image mentions) are checked against the active provider or
  # model here too so a provider switch during file resolution cannot slip an image
  # into a text-only provider.
  @spec place_draft_images(state(), prompt_input()) ::
          {:ok, prompt_input()} | {:error, term()}
  defp place_draft_images(state, {content, authored} = input) do
    text = content |> content_texts() |> Enum.join()
    resolved_count = resolved_image_count(content)

    if DraftImages.markers?(text) do
      with {:ok, images, bytes} <- stored_draft_images(state, text),
           :ok <- images_accepted(state, map_size(images.images) + resolved_count) do
        {labelled_authored, authored_spans} = label_images_with_spans(authored, images)
        {:ok, {place_images(content, images, bytes, authored_spans), labelled_authored}}
      end
    else
      with :ok <- images_accepted(state, resolved_count) do
        {:ok, input}
      end
    end
  end

  @spec resolved_image_count(TurnExecution.content()) :: non_neg_integer()
  defp resolved_image_count(parts) when is_list(parts) do
    Enum.count(parts, fn
      %ReqLLM.Message.ContentPart{type: type} when type in [:image, :image_url] -> true
      _other -> false
    end)
  end

  defp resolved_image_count(_text), do: 0

  @spec content_texts(TurnExecution.content()) :: [String.t()]
  defp content_texts(text) when is_binary(text), do: [text]

  defp content_texts(parts) when is_list(parts),
    do: for(%ReqLLM.Message.ContentPart{type: :text, text: text} <- parts, do: text)

  @spec stored_draft_images(state(), String.t()) ::
          {:ok, DraftImages.t(), %{DraftImages.object_id() => binary()}} | {:error, term()}
  defp stored_draft_images(state, text) do
    if Persistence.enabled?(state.persistence),
      do:
        SessionStore.resolve_draft_images(
          state.session_id,
          text,
          state.session_store_dir,
          artifact_store_opts(state)
        ),
      else: {:ok, DraftImages.new(), %{}}
  end

  @spec images_accepted(state(), non_neg_integer()) ::
          :ok | {:error, {:images_unsupported, pos_integer()}}
  defp images_accepted(_state, 0), do: :ok

  defp images_accepted(state, count) do
    if images_supported?(state), do: :ok, else: {:error, {:images_unsupported, count}}
  end

  @spec images_accepted_for_queued_send(state(), non_neg_integer()) ::
          :ok | {:error, {:images_unsupported, pos_integer()}}
  defp images_accepted_for_queued_send(_state, 0), do: :ok

  defp images_accepted_for_queued_send(
         %{queued_model_selection: %ModelSelection{} = selection},
         count
       ) do
    if ModelSelection.images?(selection), do: :ok, else: {:error, {:images_unsupported, count}}
  end

  defp images_accepted_for_queued_send(state, count), do: images_accepted(state, count)

  @spec images_supported?(state()) :: boolean()
  defp images_supported?(%{model_selection: %ModelSelection{} = selection}),
    do: ModelSelection.images?(selection)

  defp images_supported?(%{model_selection: nil, provider: %ProviderLifecycle{id: id} = provider})
       when id != "native",
       do: ProviderLifecycle.images?(provider)

  defp images_supported?(_state), do: false

  @spec resolved_capabilities(ProviderResolver.resolved()) :: [
          MingaAgent.Provider.Spec.capability()
        ]
  defp resolved_capabilities(%{spec: %{capabilities: capabilities}}) when is_list(capabilities),
    do: capabilities

  defp resolved_capabilities(_resolution), do: []

  @spec place_images(
          TurnExecution.content(),
          DraftImages.t(),
          %{DraftImages.object_id() => binary()},
          %{DraftImages.object_id() => {non_neg_integer(), non_neg_integer()}}
        ) :: [ReqLLM.Message.ContentPart.t()]
  defp place_images(text, images, bytes, authored_spans) when is_binary(text),
    do: DraftImages.parts(images, text, bytes, authored_spans)

  defp place_images(parts, images, bytes, authored_spans) when is_list(parts) do
    Enum.flat_map(parts, fn
      %ReqLLM.Message.ContentPart{type: :text, text: text} ->
        DraftImages.parts(images, text, bytes, authored_spans)

      part ->
        [part]
    end)
  end

  @spec label_images_with_spans(String.t() | nil, DraftImages.t()) ::
          {String.t() | nil, %{DraftImages.object_id() => {non_neg_integer(), non_neg_integer()}}}
  defp label_images_with_spans(nil, _images), do: {nil, %{}}

  defp label_images_with_spans(authored, images),
    do: DraftImages.labelled_with_spans(images, authored)

  # A restored conversation that does not belong in this session's folder would be refused further down,
  # for its changed instructions, in words about prefixes.
  # It is refused here, in the words it already shows.
  @spec refuse_read_only(state()) :: {:reply, {:error, term()}, state()}
  defp refuse_read_only(state) do
    line = MingaAgent.WorkingFolder.refusal(state.working_folder)
    broadcast(state, {:conversation_read_only, line})
    {:reply, {:error, {:conversation_read_only, line}}, say_declined(state, line)}
  end

  # A continue or a compaction carries no draft.
  # The conversation already shows its line, so the answer is that line and the card again, and no new row.
  @spec decline_read_only(state()) :: {:reply, {:error, term()}, state()}
  defp decline_read_only(state) do
    line = MingaAgent.WorkingFolder.refusal(state.working_folder)
    {:reply, {:error, {:conversation_read_only, line}}, say_read_only_line(state)}
  end

  # Nothing failed: the person asked for something this conversation cannot do here.
  # The answer is one calm line in the transcript, said once in a row, and the turn status stays what it was.
  @spec say_declined(state(), String.t()) :: state()
  defp say_declined(state, line) do
    # The line ends with the folder's path, so what happened to the draft comes first.
    message = "Your draft was not sent and is preserved. #{line}"

    case Transcript.last_message(state.transcript) do
      {:system, ^message, :info} -> state
      _other -> state |> append_system_message(message, :info) |> notify_messages_changed()
    end
  end

  @spec continue_turn(state()) :: {:reply, term(), state()}
  defp continue_turn(state) do
    cond do
      not is_nil(state.continuation.tool_checkpoint) or effect_persistence_failed?(state) ->
        {:reply, {:error, :effect_reconciliation_required}, state}

      not is_nil(state.route_rollback_failure) ->
        {:reply, {:error, {:provider_route_restore_failed, state.route_rollback_failure}}, state}

      not is_nil(state.continuation.active_request) ->
        {:reply, {:error, :request_active}, state}

      true ->
        continue_stopped_turn(state)
    end
  end

  @spec continue_stopped_turn(state()) :: {:reply, term(), state()}
  defp continue_stopped_turn(%{stopped_request_id: nil} = state) do
    case TurnExecution.continue_turn(state.turn_execution) do
      {:error, :turn_active} -> {:reply, {:error, :turn_active}, state}
      _not_stopped -> {:reply, {:error, :turn_not_stopped}, state}
    end
  end

  defp continue_stopped_turn(state) do
    with {:ok, execution} <- TurnExecution.continue_turn(state.turn_execution),
         {:ok, _turn_id} <- request_turn_id(state) do
      reply_to_continue(state, execution)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @spec admit_prompt(prompt_input(), atom(), state(), draft_admission(), prompt_reply()) ::
          {:reply, term(), state()} | {:noreply, state()}
  defp admit_prompt({content, authored_text} = input, kind, state, draft_revision, reply_to) do
    case TurnExecution.admit_prompt(state.turn_execution, kind, content, authored_text) do
      {:queued, _execution} when is_tuple(reply_to) and is_tuple(elem(reply_to, 0)) ->
        {:reply, {:error, :task_session_busy}, state}

      {:queued, _execution} when draft_revision != :preserve ->
        {:reply, {:error, :attachment_send_busy}, state}

      {:queued, execution} ->
        admit_queued_input(state, execution, kind, content)

      {:send_now, execution} ->
        if is_map(state.continuation.tool_checkpoint) or effect_persistence_failed?(state),
          do: {:reply, {:error, :effect_reconciliation_required}, state},
          else: send_new_turn(input, state, execution, draft_revision, reply_to)

      {:error, :prompt_queue_full} = error ->
        {:reply, error, state}
    end
  end

  @spec admit_queued_input(
          state(),
          TurnExecution.t(),
          TurnExecution.prompt_kind(),
          TurnExecution.content()
        ) ::
          {:reply, {:queued, TurnExecution.prompt_kind()} | {:error, term()}, state()}
  defp admit_queued_input(state, execution, kind, content) do
    if effect_persistence_failed?(state) do
      {:reply, {:error, :effect_reconciliation_required}, state}
    else
      commit_queued_input(state, execution, kind, content)
    end
  end

  @spec commit_queued_input(
          state(),
          TurnExecution.t(),
          TurnExecution.prompt_kind(),
          TurnExecution.content()
        ) ::
          {:reply, {:queued, TurnExecution.prompt_kind()} | {:error, term()}, state()}
  defp commit_queued_input(state, execution, kind, content) do
    candidate = %{state | turn_execution: execution}

    case commit_effect_snapshot(state, candidate) do
      {:ok, committed} ->
        {:reply, {:queued, kind}, broadcast_queued_prompt(committed, content, kind)}

      {:error, reason} ->
        {:reply, {:error, {:queue_persistence_failed, reason}}, state}
    end
  end

  @spec queue_target_for_record(state(), String.t()) ::
          {:ok, queue_target()}
          | {:error,
             :not_persistent | :stale_target | :turn_not_active | :effect_reconciliation_required}
  defp queue_target_for_record(%{admission: %{request_id: request_id}} = state, record_id) do
    with :ok <- validate_writable_composer_record(state, record_id) do
      {next, _, _, _} = TurnExecution.pending_inputs(state.turn_execution)
      {:ok, {record_id, request_id, next}}
    end
  end

  defp queue_target_for_record(state, record_id) do
    with :ok <- validate_writable_composer_record(state, record_id),
         {:ok, request_id} <- active_queue_target_request(state) do
      {next, _, _, _} = TurnExecution.pending_inputs(state.turn_execution)
      {:ok, {record_id, request_id, next}}
    end
  end

  @spec active_queue_target_request(state()) :: {:ok, String.t()} | {:error, :turn_not_active}
  defp active_queue_target_request(
         %{continuation: %Continuation{active_request: %Request{request_id: request_id}}} = state
       ) do
    if TurnExecution.active?(state.turn_execution) and live_request_accepted?(state, request_id),
      do: {:ok, request_id},
      else: {:error, :turn_not_active}
  end

  defp active_queue_target_request(_state), do: {:error, :turn_not_active}

  @spec displayed_queue_target(state()) :: queue_target() | nil
  defp displayed_queue_target(state) do
    case queue_target_for_record(state, state.session_id) do
      {:ok, target} -> target
      {:error, _reason} -> nil
    end
  end

  @spec broadcast_queued_prompt(state(), TurnExecution.content(), TurnExecution.prompt_kind()) ::
          state()
  defp broadcast_queued_prompt(state, content, kind) do
    state
    |> broadcast({:queue_target_changed, displayed_queue_target(state)})
    |> broadcast({:prompt_queued, queued_preview(content), kind})
  end

  @spec queued_preview(TurnExecution.content()) :: String.t()
  defp queued_preview(content) when is_binary(content), do: content
  defp queued_preview(parts), do: combine_queue_entries_to_text([parts])

  @spec handle_queued_recall(state(), queue_target(), TurnExecution.prompt_kind(), prompt_input()) ::
          {:reply, {:queued, TurnExecution.prompt_kind()} | {:error, term()}, state()}
  defp handle_queued_recall(
         state,
         {record_id, _, _} = target,
         kind,
         {content, authored_text} = input
       )
       when is_binary(record_id) and kind in [:steering, :follow_up] do
    with {:ok, ^target} <- queue_target_for_record(state, record_id),
         :ok <- validate_recalled_input(input),
         :ok <- images_accepted(state, resolved_image_count(content)),
         {:queued, execution} <-
           TurnExecution.queue_active_prompt(state.turn_execution, kind, content, authored_text) do
      admit_queued_input(state, execution, kind, authored_text || content)
    else
      {:ok, _other_target} -> {:reply, {:error, :queue_submission_stale}, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp handle_queued_recall(state, _target, _kind, _input),
    do: {:reply, {:error, :invalid_queue_submission}, state}

  @spec handle_queued_draft(
          state(),
          queue_target(),
          TurnExecution.prompt_kind(),
          queue_draft(),
          TurnExecution.content()
        ) :: {:reply, {:ok, TurnExecution.queue_receipt()} | {:error, term()}, state()}
  defp handle_queued_draft(
         state,
         {record_id, request_id, next},
         kind,
         {revision, submission_id, shown, source},
         content
       )
       when is_binary(record_id) and is_binary(request_id) and is_integer(next) and next > 0 and
              kind in [:steering, :follow_up] and is_integer(revision) and revision >= 0 and
              is_binary(submission_id) and byte_size(submission_id) == 24 and is_list(shown) and
              (is_binary(content) or is_list(content)) do
    with :ok <- validate_writable_composer_record(state, record_id),
         :ok <- validate_queue_submission_id(submission_id),
         :new <- TurnExecution.queued_submission(state.turn_execution, next, submission_id),
         :ok <- validate_queue_request(state, request_id),
         {:ok, prompt, retained} <-
           resolve_queued_draft(state, revision, shown, {source, content}),
         {:ok, {prompt, source}} <- place_draft_images(state, {prompt, source}),
         attachments = Enum.map(retained, &elem(&1, 0)),
         {:ok, receipt, execution} <-
           TurnExecution.admit_queued_submission(
             state.turn_execution,
             kind,
             prompt,
             next,
             {submission_id, revision + 1},
             attachments,
             source
           ),
         candidate = %{state | turn_execution: execution},
         {:ok, committed} <- commit_effect_snapshot(state, candidate, {:queued_draft, revision}) do
      {:reply, {:ok, receipt}, broadcast_queued_prompt(committed, source, kind)}
    else
      {:queued, receipt} -> {:reply, {:ok, receipt}, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp handle_queued_draft(state, _target, _kind, _draft, _content),
    do: {:reply, {:error, :invalid_queue_submission}, state}

  @spec validate_queue_submission_id(String.t()) :: :ok | {:error, :invalid_submission_id}
  defp validate_queue_submission_id(id) do
    if String.valid?(id), do: :ok, else: {:error, :invalid_submission_id}
  end

  @spec validate_queue_request(state(), String.t()) ::
          :ok | {:error, :stale_request | :effect_reconciliation_required}
  # While a send is admitted, its turn's request does not exist yet. The queue target shown
  # for it carries the id that request will have, and an input queued into it is kept when the
  # turn starts.
  defp validate_queue_request(%{admission: %{request_id: request_id}} = state, request_id) do
    if blocked_effect_state?(state), do: {:error, :effect_reconciliation_required}, else: :ok
  end

  defp validate_queue_request(state, request_id) do
    cond do
      blocked_effect_state?(state) -> {:error, :effect_reconciliation_required}
      live_request_accepted?(state, request_id) -> :ok
      true -> {:error, :stale_request}
    end
  end

  @spec resolve_queued_draft(
          state(),
          non_neg_integer(),
          [DraftAttachment.identity()],
          {String.t(), TurnExecution.content()}
        ) ::
          {:ok, TurnExecution.content(), [{DraftSnapshot.attachment(), String.t()}]}
          | {:error, term()}
  defp resolve_queued_draft(state, revision, shown, {source, content}) do
    with true <- (is_binary(source) and String.valid?(source)) || {:error, :invalid_queue_text},
         {:ok, ^revision, retained} <-
           SessionStore.resolve_draft_attachments(
             state.session_id,
             shown,
             state.session_store_dir,
             artifact_store_opts(state)
           ),
         {:ok, prompt} <- queued_draft_content(content, retained, state.model_selection) do
      {:ok, prompt, retained}
    else
      {:ok, current, _retained} -> {:error, {:stale_draft_revision, current}}
      {:error, _reason} = error -> error
    end
  end

  @spec queued_draft_content(
          TurnExecution.content(),
          [{DraftSnapshot.attachment(), String.t()}],
          ModelSelection.t() | nil
        ) :: {:ok, TurnExecution.content()} | {:error, term()}
  defp queued_draft_content(content, [], _selection), do: {:ok, content}

  defp queued_draft_content(content, retained, selection),
    do: DraftAttachment.append_to_prompt(content, retained, selection)

  @spec pending_input_summaries(TurnExecution.t()) :: [QueuedInputSummary.t()]
  defp pending_input_summaries(execution) do
    {_next, steering, follow_up, _receipts} = TurnExecution.pending_inputs(execution)

    Enum.map(steering, &QueuedInputSummary.new(&1, :steering)) ++
      Enum.map(follow_up, &QueuedInputSummary.new(&1, :follow_up))
  end

  @spec queue_contents_of(TurnExecution.t()) :: queue_contents()
  defp queue_contents_of(execution) do
    removed =
      execution
      |> TurnExecution.withdrawn_inputs()
      |> Enum.map(fn {kind, entry} -> QueuedInputSummary.new(entry, kind) end)

    contents = %{pending: pending_input_summaries(execution), removed: removed}
    mark_question_queue(contents, TurnExecution.pending_question(execution))
  end

  @spec mark_question_queue(queue_contents(), PendingQuestion.t() | nil) :: queue_contents()
  defp mark_question_queue(contents, %PendingQuestion{target: target, queue_from: first}) do
    if Enum.any?(contents.pending, fn %QueuedInputSummary{identity: {id, _}} -> id >= first end),
      do: Map.put(contents, :queued_during_question, target),
      else: contents
  end

  defp mark_question_queue(contents, nil), do: contents

  @spec queued_input_text_result(state(), String.t(), term()) ::
          {:ok, String.t()} | {:error, term()}
  defp queued_input_text_result(state, record, {id, revision})
       when is_integer(id) and id > 0 and is_integer(revision) and revision > 0 do
    with :ok <- validate_composer_record(state, record),
         do: TurnExecution.queued_editable_text(state.turn_execution, id, revision)
  end

  defp queued_input_text_result(_state, _record, _identity), do: {:error, :invalid_queue_edit}

  @spec change_queued_input_reply(state(), String.t(), pos_integer(), pos_integer(), term()) ::
          {:reply, :ok | {:ok, non_neg_integer()} | {:error, term()}, state()}
  defp change_queued_input_reply(state, record_id, id, revision, operation)
       when operation == :remove or
              (is_tuple(operation) and tuple_size(operation) == 2 and
                 elem(operation, 0) == :replace_text and is_binary(elem(operation, 1))) or
              (is_tuple(operation) and tuple_size(operation) == 3 and
                 elem(operation, 0) == :replace_prompt and is_binary(elem(operation, 1)) and
                 (is_binary(elem(operation, 2)) or is_list(elem(operation, 2)))) do
    with :ok <- validate_writable_composer_record(state, record_id),
         {:ok, execution} <-
           TurnExecution.change_queued_input(state.turn_execution, id, revision, operation),
         {:ok, committed} <- commit_effect_snapshot(state, %{state | turn_execution: execution}) do
      reply = queue_change_receipt(state.turn_execution, execution, operation)
      {:reply, reply, broadcast(committed, :queues_recalled)}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp change_queued_input_reply(state, _record_id, _id, _revision, _operation),
    do: {:reply, {:error, :invalid_queue_edit}, state}

  @spec queue_change_receipt(TurnExecution.t(), TurnExecution.t(), TurnExecution.queued_edit()) ::
          :ok | {:ok, non_neg_integer()}
  defp queue_change_receipt(previous, current, :remove) do
    total = length(TurnExecution.withdrawn_inputs(previous)) + 1
    {:ok, total - length(TurnExecution.withdrawn_inputs(current))}
  end

  defp queue_change_receipt(_previous, _current, _edit), do: :ok

  defguardp is_queue_identity(identity)
            when is_tuple(identity) and tuple_size(identity) == 2 and
                   is_integer(elem(identity, 0)) and elem(identity, 0) > 0 and
                   is_integer(elem(identity, 1)) and elem(identity, 1) > 0

  defguardp is_queue_position(placement)
            when placement == :end or
                   (is_tuple(placement) and tuple_size(placement) == 2 and
                      elem(placement, 0) in [:before, :after] and
                      is_queue_identity(elem(placement, 1)))

  defguardp is_restore_position(position)
            when is_queue_position(position) or
                   (is_tuple(position) and tuple_size(position) == 2 and
                      elem(position, 0) == :empty_queue and
                      (is_nil(elem(position, 1)) or is_queue_identity(elem(position, 1))))

  @spec place_queued_input_reply(state(), String.t(), {pos_integer(), pos_integer()}, term()) ::
          {:reply, :ok | {:error, term()}, state()}
  defp place_queued_input_reply(state, record_id, identity, placement)
       when is_queue_position(placement) or
              (is_tuple(placement) and tuple_size(placement) == 2 and
                 elem(placement, 0) == :removed and is_restore_position(elem(placement, 1))) do
    with :ok <- validate_writable_composer_record(state, record_id),
         {:ok, execution} <-
           TurnExecution.place_queued_input(state.turn_execution, identity, placement),
         {:ok, committed} <- commit_effect_snapshot(state, %{state | turn_execution: execution}) do
      {:reply, :ok, broadcast(committed, :queues_recalled)}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp place_queued_input_reply(state, _record_id, _identity, _placement),
    do: {:reply, {:error, :invalid_queue_edit}, state}

  @spec send_queued_input_now_reply(state(), String.t(), {pos_integer(), pos_integer()}) ::
          {:reply, :ok | {:error, term()}, state()}
  defp send_queued_input_now_reply(state, record_id, identity) do
    with :ok <- validate_writable_composer_record(state, record_id),
         :ok <- require_not_draining(state),
         :ok <- require_restored_route(state),
         :ok <- require_active_or_pending_queue(state),
         :ok <- require_attached_provider(state.provider),
         {:ok, {_id, _rev, content, _attachments, _source}, _popped} <-
           TurnExecution.send_queued_now(state.turn_execution, identity),
         :ok <- images_accepted_for_queued_send(state, resolved_image_count(content)) do
      if TurnExecution.active?(state.turn_execution) do
        interrupt_and_send_queued_now(state, identity)
      else
        send_recovered_queued_now(state, identity)
      end
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  @spec require_restored_route(state()) ::
          :ok | {:error, {:provider_route_restore_failed, term()}}
  defp require_restored_route(%{route_rollback_failure: nil}), do: :ok

  defp require_restored_route(%{route_rollback_failure: failure}),
    do: {:error, {:provider_route_restore_failed, failure}}

  @spec require_not_draining(state()) :: :ok | {:error, :draining}
  defp require_not_draining(%{drain_mode: nil}), do: :ok
  defp require_not_draining(_state), do: {:error, :draining}

  @spec require_active_or_pending_queue(state()) :: :ok | {:error, :turn_not_active}
  defp require_active_or_pending_queue(state) do
    cond do
      TurnExecution.active?(state.turn_execution) -> :ok
      has_pending_inputs?(state.turn_execution) -> :ok
      true -> {:error, :turn_not_active}
    end
  end

  @spec has_pending_inputs?(TurnExecution.t()) :: boolean()
  defp has_pending_inputs?(turn_execution) do
    {_next, steering, follow_up, _receipts} = TurnExecution.pending_inputs(turn_execution)
    steering != [] or follow_up != []
  end

  @spec send_recovered_queued_now(state(), {pos_integer(), pos_integer()}) ::
          {:reply, :ok | {:error, term()}, state()}
  defp send_recovered_queued_now(state, identity) do
    cond do
      is_map(state.continuation.tool_checkpoint) or effect_persistence_failed?(state) ->
        {:reply, {:error, :effect_reconciliation_required}, state}

      not is_nil(state.continuation.active_request) ->
        {:reply, {:error, :request_active}, state}

      true ->
        send_queued_after_stop(state, identity)
    end
  end

  @spec require_attached_provider(ProviderLifecycle.t()) :: :ok | {:error, :provider_not_ready}
  defp require_attached_provider(provider) when ProviderLifecycle.is_detached(provider),
    do: {:error, :provider_not_ready}

  defp require_attached_provider(_provider), do: :ok

  @spec interrupt_and_send_queued_now(state(), {pos_integer(), pos_integer()}) ::
          {:reply, :ok | {:error, term()}, state()}
  defp interrupt_and_send_queued_now(state, identity) do
    stopped = abort_turn(state, :stopped)

    cond do
      provider_turn_fenced?(stopped) ->
        {:reply, {:error, :stop_unconfirmed}, stopped}

      is_map(stopped.continuation.tool_checkpoint) or effect_persistence_failed?(stopped) ->
        {:reply, {:error, :effect_reconciliation_required}, stopped}

      true ->
        send_queued_after_stop(stopped, identity)
    end
  end

  @spec send_queued_after_stop(state(), {pos_integer(), pos_integer()}) ::
          {:reply, :ok | {:error, term()}, state()}
  defp send_queued_after_stop(stopped, identity) do
    {:ok, {_id, _rev, content, _attachments, source}, popped_execution} =
      TurnExecution.send_queued_now(stopped.turn_execution, identity)

    {:ok, started_execution} = TurnExecution.begin_turn(popped_execution)
    authored_text = queued_entry_authored_text(content, source)

    dispatch_sent_now_turn(
      stopped,
      %{stopped | turn_execution: popped_execution},
      started_execution,
      content,
      authored_text
    )
  end

  @spec queued_entry_authored_text(TurnExecution.content(), TurnExecution.queued_source()) ::
          String.t() | nil
  defp queued_entry_authored_text(content, true) when is_binary(content), do: content
  defp queued_entry_authored_text(_content, source) when is_binary(source), do: source
  defp queued_entry_authored_text(_content, _source), do: nil

  @spec dispatch_sent_now_turn(
          state(),
          state(),
          TurnExecution.t(),
          TurnExecution.content(),
          String.t() | nil
        ) :: {:reply, :ok | {:error, term()}, state()}
  defp dispatch_sent_now_turn(stopped, popped_state, started_execution, content, authored_text) do
    # Prepare the provider prefix with the original unpopped queue so a prefix refresh save
    # cannot persist the dequeue before the request itself is admitted.
    prepared_source = apply_queued_model(stopped)
    {user_message, send_content} = build_user_message(content)

    with :ok <- images_accepted(prepared_source, resolved_image_count(send_content)),
         {:ok, prepared} <- prepare_provider_request(prepared_source),
         first_goal = first_goal(prepared, user_message),
         candidate =
           prepared
           |> Map.put(:turn_execution, popped_state.turn_execution)
           |> append_msg(user_message),
         {:ok, request, admitted} <-
           admit_fresh_prompt(prepared, candidate, {send_content, authored_text}) do
      origin = build_turn_origin(request, send_content, authored_text, admitted)

      admitted =
        %{admitted | last_turn_origin: origin, round_retry_origin: nil}
        |> clear_send_error_recovery()
        |> record_user_message_event(user_message)
        |> announce_first_goal(first_goal)
        |> notify_messages_changed()
        |> broadcast(:queues_recalled)

      case send_admitted_prompt(admitted, request, started_execution) do
        {:ok, started} ->
          started =
            %{started | stopped_request_id: nil}
            |> announce_turn_status(started_execution)

          {:reply, :ok, started}

        {:error, reason, failed} ->
          failed =
            failed
            |> queued_send_failed(started_execution, reason)
            |> Map.put(:stopped_request_id, nil)

          {:reply, {:error, reason}, failed}
      end
    else
      {:error, reason} ->
        {:reply, {:error, reason}, %{prepared_source | turn_execution: stopped.turn_execution}}

      {:error, reason, failed} ->
        {:reply, {:error, reason}, %{failed | turn_execution: stopped.turn_execution}}
    end
  end

  @spec recall_composer_draft(
          state(),
          String.t(),
          non_neg_integer(),
          DraftSnapshot.t() | nil,
          :keep_running | {:one, QueuedInputSummary.identity()}
        ) :: {{:ok, non_neg_integer(), DraftSnapshot.t()} | {:error, term()}, state()}
  # `:keep_running` recalls the whole queue; `{:one, identity}` recalls a single queued input.
  defp recall_composer_draft(state, record_id, revision, current, which)
       when which == :keep_running or
              (tuple_size(which) == 2 and elem(which, 0) == :one and
                 tuple_size(elem(which, 1)) == 2) do
    with :ok <- validate_writable_composer_record(state, record_id),
         {:ok, ^revision, prior} <- composer_draft(state, record_id, :read),
         :ok <- match_recalled_attachments(prior, current),
         {:ok, draft, execution} <- recall_into_draft(state.turn_execution, current, which),
         candidate = %{state | turn_execution: execution},
         {:ok, committed} <-
           commit_effect_snapshot(state, candidate, {:recalled_draft, revision, draft}) do
      {{:ok, revision + 1, draft}, broadcast(committed, :queues_recalled)}
    else
      {:ok, latest_revision, _draft} ->
        {{:error, {:stale_draft_revision, latest_revision}}, state}

      {:error, _reason} = error ->
        {error, state}
    end
  end

  defp recall_composer_draft(state, _record, _revision, _draft, _action),
    do: {{:error, :invalid_draft_snapshot}, state}

  @spec recall_into_draft(
          TurnExecution.t(),
          DraftSnapshot.t() | nil,
          :keep_running | {:one, QueuedInputSummary.identity()}
        ) :: {:ok, DraftSnapshot.t(), TurnExecution.t()} | {:error, term()}
  defp recall_into_draft(execution, draft, :keep_running),
    do: TurnExecution.recall_draft(execution, draft)

  defp recall_into_draft(execution, draft, {:one, identity}),
    do: TurnExecution.recall_queued_input(execution, identity, draft)

  @spec match_recalled_attachments(DraftSnapshot.t() | nil, DraftSnapshot.t() | nil) ::
          :ok | {:error, :draft_attachments_changed}
  defp match_recalled_attachments(%DraftSnapshot{attachments: attachments}, %DraftSnapshot{
         attachments: attachments
       }),
       do: :ok

  defp match_recalled_attachments(nil, %DraftSnapshot{attachments: []}), do: :ok
  defp match_recalled_attachments(%DraftSnapshot{attachments: []}, nil), do: :ok
  defp match_recalled_attachments(nil, nil), do: :ok
  defp match_recalled_attachments(_prior, _current), do: {:error, :draft_attachments_changed}

  @spec send_new_turn(
          prompt_input(),
          state(),
          TurnExecution.t(),
          draft_admission(),
          prompt_reply()
        ) :: {:reply, term(), state()} | {:noreply, state()}
  defp send_new_turn(
         {content, _authored_text} = input,
         state,
         execution,
         draft_revision,
         reply_to
       ) do
    case dispatch_user_prompt_submit(state, content) do
      :ok -> begin_new_turn(input, state, execution, draft_revision, reply_to)
      {:error, %HookResult{} = result} -> reply_to_prompt_veto(state, result)
    end
  end

  # A caller that can be answered later (`reply_to`) never makes the Session wait for the
  # provider's prefix: the send is admitted when the provider reports it (`finish_admission/3`).
  @spec begin_new_turn(
          prompt_input(),
          state(),
          TurnExecution.t(),
          draft_admission(),
          prompt_reply()
        ) :: {:reply, term(), state()} | {:noreply, state()}
  defp begin_new_turn(input, state, execution, draft_revision, reply_to) do
    state = apply_queued_model(state)
    wait = if reply_to, do: :defer, else: :wait

    case prepare_provider_request(state, wait) do
      {:ok, prepared} ->
        admit_new_turn(input, prepared, execution, draft_revision, {nil, task_target(reply_to)})

      {:pending, token} ->
        {:noreply, begin_admission(state, token, reply_to, input, draft_revision)}

      {:error, reason} ->
        reply_to_prompt_admission_failure(state, reason)
    end
  end

  @spec begin_admission(
          state(),
          reference(),
          prompt_reply(),
          prompt_input(),
          draft_admission()
        ) :: state()
  defp begin_admission(state, token, reply_to, input, draft_revision) do
    {:ok, admitting} = TurnExecution.begin_admission(state.turn_execution)

    admission = %{
      token: token,
      from: reply_to_caller(reply_to),
      request_id: new_request_id(),
      input: input,
      draft_revision: draft_revision,
      task_target: task_target(reply_to)
    }

    state = announce_turn_status(%{state | admission: admission}, admitting)
    %{state | turn_execution: admitting}
  end

  @spec reply_to_caller(prompt_reply()) :: GenServer.from() | nil
  defp reply_to_caller({{_pid, _tag} = from, _target}), do: from
  defp reply_to_caller(from), do: from

  @spec task_target(prompt_reply()) :: TaskTurn.target() | nil
  defp task_target({{_pid, _tag}, target}), do: target
  defp task_target(_from), do: nil

  # The provider reported the prefix an admission waited for. The execution leaves `:admitting`
  # first, so the turn then starts, or its refusal is reported, exactly as for a send whose
  # prefix was ready at once.
  @spec finish_admission(state(), admission(), term()) ::
          {:noreply, state()} | {:stop, term(), state()}
  defp finish_admission(state, admission, reply) do
    case TurnExecution.end_admission(state.turn_execution) do
      {:ok, idle} ->
        %{state | admission: nil, turn_execution: idle}
        |> start_admitted_turn(admission, reply)
        |> answer_admission(admission)

      {:error, :not_admitting} ->
        # The execution left the admission without answering its caller. The send is refused,
        # so the caller keeps its draft.
        GenServer.reply(admission.from, {:error, admission_replaced_message()})
        {:noreply, %{state | admission: nil}}
    end
  end

  @spec start_admitted_turn(state(), admission(), term()) :: {:reply, term(), state()}
  defp start_admitted_turn(state, admission, reply) do
    with {:ok, candidate, token, result} <- reply,
         {:ok, prepared, _result} <-
           commit_native_prefix_preview(state, :current, candidate, token, result),
         {:ok, started} <- TurnExecution.begin_turn(prepared.turn_execution) do
      admit_new_turn(
        admission.input,
        prepared,
        started,
        admission.draft_revision,
        {admission.request_id, admission.task_target}
      )
    else
      {:error, reason} ->
        CancellationGate.sync_turn(self(), state.session_id, nil)

        reply_to_prompt_admission_failure(state, reason)
    end
  end

  # An admitted draft whose commit is uncertain stops the Session, as it does for a send whose
  # prefix was ready at once (`handle_draft_prompt/4`).
  @spec answer_admission({:reply, term(), state()}, admission()) ::
          {:noreply, state()} | {:stop, term(), state()}
  defp answer_admission(
         {:reply,
          {:error,
           {:conversation_persistence_failed, {:draft_commit_uncertain, :admit_draft, _, _}} =
             reason} = answer, failed},
         admission
       ) do
    GenServer.reply(admission.from, answer)
    {:stop, reason, failed}
  end

  defp answer_admission(reply, admission) do
    {:reply, answer, next} = reply_to_composer_send(reply)
    GenServer.reply(admission.from, answer)
    {:noreply, next}
  end

  @spec admission_replaced_message() :: String.t()
  defp admission_replaced_message,
    do: "Not sent: the conversation changed before the message was sent. Your draft is preserved."

  # Ends an admission that will not be finished (a Stop, an abort, a provider that exited): its
  # caller is answered now, and the provider's count goes on so the next send finds its result.
  @spec cancel_admission(state(), term()) :: state()
  defp cancel_admission(%{admission: nil} = state, _answer), do: state

  defp cancel_admission(%{admission: %{token: token, from: from}} = state, answer) do
    if pid = ProviderLifecycle.pid(state.provider), do: discard_native_prefix_preview(pid, token)
    GenServer.reply(from, answer)
    %{state | admission: nil}
  end

  # The provider that was counting an admission's prefix is gone: the send is refused the way
  # a send to a provider that is still starting is, and the execution is idle again.
  @spec end_admission_without_provider(state()) :: state()
  defp end_admission_without_provider(%{admission: nil} = state), do: state

  defp end_admission_without_provider(%{admission: %{from: from}} = state) do
    GenServer.reply(from, {:error, :provider_not_ready})

    CancellationGate.sync_turn(self(), state.session_id, nil)

    state = %{state | admission: nil}

    case TurnExecution.end_admission(state.turn_execution) do
      {:ok, idle} -> %{announce_turn_status(state, idle) | turn_execution: idle}
      {:error, :not_admitting} -> state
    end
  end

  # A composer send that went tells its caller the queue target of the turn it started.
  @spec reply_to_composer_send({:reply, term(), state()} | {:noreply, state()}) ::
          {:reply, term(), state()} | {:noreply, state()}
  defp reply_to_composer_send({:reply, :ok, state}),
    do: {:reply, {:sent, displayed_queue_target(state)}, state}

  defp reply_to_composer_send(other), do: other

  @spec admit_new_turn(
          prompt_input(),
          state(),
          TurnExecution.t(),
          draft_admission(),
          {String.t() | nil, TaskTurn.target() | nil}
        ) :: {:reply, term(), state()}
  defp admit_new_turn(input, state, execution, draft_revision, {request_id, target}) do
    if task_turn_scope?(state, target),
      do: admit_scoped_turn(input, state, execution, draft_revision, request_id, target),
      else: {:reply, {:error, :project_mismatch}, state}
  end

  @spec task_turn_scope?(state(), TaskTurn.target() | nil) :: boolean()
  defp task_turn_scope?(_state, nil), do: true
  defp task_turn_scope?(_state, {:mcp, _recipient, _handle}), do: true

  defp task_turn_scope?(state, {_recipient, _handle, launch}) do
    alias MingaAgent.{ProjectView, WorkingFolder}

    with {:ok, {:project, root} = folder} <- WorkingFolder.validate_launch(launch),
         ^folder <- state.working_folder,
         %ProjectView{project_root: ^root, launch_folder: ^launch} = view <-
           Keyword.get(state.provider.opts, :project_view) do
      ProjectView.active?(view)
    else
      _changed -> false
    end
  end

  @spec admit_scoped_turn(
          prompt_input(),
          state(),
          TurnExecution.t(),
          draft_admission(),
          String.t() | nil,
          TaskTurn.target() | nil
        ) ::
          {:reply, term(), state()}
  defp admit_scoped_turn(
         {content, authored_text},
         state,
         execution,
         draft_revision,
         request_id,
         target
       ) do
    {user_message, send_content} = build_user_message(content)
    first_goal = first_goal(state, user_message)
    candidate = append_msg(state, user_message)

    case admit_fresh_prompt(
           state,
           candidate,
           {send_content, authored_text},
           draft_revision,
           request_id
         ) do
      {:ok, request, admitted} ->
        origin = build_turn_origin(request, send_content, authored_text, admitted, target)

        admitted =
          %{
            admitted
            | user_turn_started?: true,
              last_turn_origin: origin,
              round_retry_origin: nil
          }
          |> clear_send_error_recovery()
          |> record_user_message_event(user_message)
          |> announce_first_goal(first_goal)
          |> notify_messages_changed()
          |> bind_task_turn(request, target)

        dispatch_new_turn_request(admitted, request, execution, target)
        |> settle_task_dispatch_failure(request)
        |> acknowledge_consumed_draft(draft_revision)

      {:error, reason, failed_state} ->
        reply_to_prompt_admission_failure(
          %{failed_state | last_turn_origin: nil, round_retry_origin: nil},
          reason
        )
    end
  end

  @spec build_turn_origin(
          Request.t(),
          TurnExecution.content(),
          String.t() | nil,
          state(),
          TaskTurn.target() | nil
        ) :: map()
  defp build_turn_origin(request, send_content, authored_text, admitted, target \\ nil) do
    %{
      request_id: request.request_id,
      messages: request.messages,
      send_content: send_content,
      authored_text: authored_text,
      model_selection: admitted.model_selection,
      provider_id: admitted.provider.id,
      task_target: target,
      tool_activity?: false
    }
  end

  @spec bind_task_turn(state(), Request.t(), TaskTurn.target() | nil) :: state()
  defp bind_task_turn(state, _request, nil), do: state

  defp bind_task_turn(state, request, target),
    do: %{state | task_turn: TaskTurn.accepted(target, request.request_id)}

  @spec settle_task_dispatch_failure({:reply, term(), state()}, Request.t()) ::
          {:reply, term(), state()}
  defp settle_task_dispatch_failure(
         {:reply, {:error, reason} = reply, %{task_turn: %TaskTurn{}} = state},
         request
       ),
       do: {:reply, reply, settle_task_turn(state, request, :failed, format_error(reason))}

  defp settle_task_dispatch_failure(reply, _request), do: reply

  # The first meaningful prompt of an untitled conversation is its goal; the tasks drawer names the task by it.
  @spec first_goal(state(), Message.t()) :: String.t() | nil
  defp first_goal(%{custom_title: title}, _message) when is_binary(title), do: nil

  defp first_goal(state, message) do
    prior_title =
      state.transcript
      |> Transcript.messages()
      |> user_prompts()
      |> SessionMetadata.default_title_from_prompts()

    if is_nil(prior_title), do: readable_title(first_user_prompt([message])), else: nil
  end

  @spec announce_first_goal(state(), String.t() | nil) :: state()
  defp announce_first_goal(state, nil), do: state
  defp announce_first_goal(state, goal), do: broadcast(state, {:title_changed, goal})

  @spec acknowledge_consumed_draft({:reply, term(), state()}, draft_admission()) ::
          {:reply, term(), state()}
  defp acknowledge_consumed_draft(reply, :preserve), do: reply

  defp acknowledge_consumed_draft(reply, {:first_task, revision}),
    do: acknowledge_consumed_draft(reply, revision)

  defp acknowledge_consumed_draft(reply, {revision, _submission_id}),
    do: acknowledge_consumed_draft(reply, revision)

  defp acknowledge_consumed_draft({:reply, :ok, state}, revision),
    do: {:reply, {:ok, revision + 1}, state}

  defp acknowledge_consumed_draft({:reply, {:error, reason}, state}, revision),
    do: {:reply, {:accepted, revision + 1, reason}, state}

  @spec dispatch_new_turn_request(
          state(),
          Request.t(),
          TurnExecution.t(),
          TaskTurn.target() | nil
        ) ::
          {:reply, :ok | {:error, term()}, state()}
  defp dispatch_new_turn_request(state, request, execution, target) do
    result =
      if task_turn_scope?(state, target),
        do: send_admitted_prompt(state, request, execution),
        else: persist_provider_dispatch_failure(state, :project_mismatch)

    case result do
      {:ok, started} -> {:reply, :ok, started}
      {:error, reason, failed_state} -> reply_to_prompt_admission_failure(failed_state, reason)
    end
  end

  @spec send_admitted_prompt(state(), Request.t(), TurnExecution.t(), TurnExecution.t() | nil) ::
          {:ok, state()} | {:error, term(), state()}
  defp send_admitted_prompt(state, request, execution, previous_execution \\ nil) do
    case invoke_provider_turn(state, :send_prompt, request) do
      :ok ->
        state = announce_display_status(state, execution, previous_execution)

        {:ok,
         watch_admitted_external_turn(%{state | turn_execution: execution}, request.request_id)}

      {:error, reason} ->
        persist_provider_dispatch_failure(state, reason)

      :unconfirmed ->
        persist_unconfirmed_dispatch(state, request)
    end
  end

  @typep provider_turn_call :: :send_prompt | :continue | :abort
  @typep provider_turn_reply :: :ok | {:error, term()} | :unconfirmed

  @spec invoke_provider_turn(state(), provider_turn_call(), Request.t() | String.t()) ::
          provider_turn_reply()
  defp invoke_provider_turn(%{provider: provider} = state, operation, input)
       when is_registered_external_provider(provider) do
    case await_external_provider_call(state.external_turn_call_ms, fn ->
           call_provider_turn(provider, operation, input)
         end) do
      {:ok, :ok} -> :ok
      {:ok, {:error, reason}} -> confirmed_dispatch_refusal(reason)
      _unconfirmed -> :unconfirmed
    end
  end

  defp invoke_provider_turn(state, operation, input),
    do: call_provider_turn(state.provider, operation, input)

  @spec await_external_provider_call(pos_integer(), (-> result)) ::
          {:ok, result} | :unconfirmed
        when result: term()
  defp await_external_provider_call(timeout, callback) do
    task = Task.async(callback)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, _result} = reply -> reply
      _unconfirmed -> :unconfirmed
    end
  end

  # These replies are explicit refusals made before a provider takes work, including existing SDK providers.
  # A bare transport error is not such a receipt, so the original request remains fenced.
  @spec confirmed_dispatch_refusal(term()) :: {:error, term()} | :unconfirmed
  defp confirmed_dispatch_refusal({:request_admission_refused, reason}), do: {:error, reason}
  defp confirmed_dispatch_refusal({:missing_executable, _} = reason), do: {:error, reason}

  defp confirmed_dispatch_refusal(reason)
       when reason in [
              :busy,
              :already_streaming,
              :unsupported,
              :invalid_request,
              :invalid_model,
              :provider_not_ready,
              :session_not_ready
            ],
       do: {:error, reason}

  defp confirmed_dispatch_refusal(_unknown), do: :unconfirmed

  @spec call_provider_turn(ProviderLifecycle.t(), provider_turn_call(), Request.t() | String.t()) ::
          provider_turn_reply()
  defp call_provider_turn(provider, operation, input) do
    case apply(provider.module, operation, [ProviderLifecycle.pid(provider), input]) do
      :ok -> :ok
      {:error, _reason} = error when operation != :abort -> error
      _unconfirmed -> :unconfirmed
    end
  catch
    :exit, _reason -> :unconfirmed
  end

  @spec persist_unconfirmed_dispatch(state(), Request.t()) :: {:error, term(), state()}
  defp persist_unconfirmed_dispatch(state, request) do
    state
    |> fence_unconfirmed_provider(request.request_id)
    |> persist_provider_dispatch_failure(:provider_dispatch_unconfirmed)
  end

  @spec reply_to_prompt_admission_failure(state(), term()) ::
          {:reply, {:error, term()}, state()}
  defp reply_to_prompt_admission_failure(
         state,
         {:conversation_persistence_failed, _reason} = reason
       ) do
    # The failed write already published its error and scheduled a retry; this is not another transcript edit.
    execution =
      case TurnExecution.error(state.turn_execution) do
        nil -> TurnExecution.report_error(state.turn_execution, @boundary_save_failure_message)
        _existing_error -> state.turn_execution
      end

    state = announce_turn_status(state, execution)
    {:reply, {:error, reason}, %{state | turn_execution: execution}}
  end

  defp reply_to_prompt_admission_failure(state, reason) do
    message = prompt_admission_failure_message(reason)
    Minga.Log.error(:agent, "[Agent.Session] #{message}")

    state =
      state
      |> report_turn_error(message)
      |> install_send_error_recovery(classify_dispatch_failure_kind(reason))

    {:reply, {:error, reason}, state}
  end

  @spec prompt_admission_failure_message(term()) :: String.t()
  defp prompt_admission_failure_message(:provider_dispatch_unconfirmed),
    do: @unconfirmed_dispatch

  defp prompt_admission_failure_message(
         {:portable_context_transition_required, %{message: message}}
       )
       when is_binary(message),
       do: "#{message} Your draft was not sent and is preserved."

  defp prompt_admission_failure_message(reason) when is_binary(reason),
    do: "Prompt not sent: #{reason}. Your draft is preserved."

  defp prompt_admission_failure_message(reason),
    do: "Prompt not sent: #{inspect(reason)}. Your draft is preserved."

  @spec reply_to_prompt_veto(state(), HookResult.t()) :: {:reply, {:error, term()}, state()}
  defp reply_to_prompt_veto(state, result),
    do: {:reply, {:error, {:hook_veto, HookResult.message(result)}}, state}

  # ── Event handling ──────────────────────────────────────────────────────────

  @spec retain_task_delta(state(), binary()) :: state()
  defp retain_task_delta(%{task_turn: %TaskTurn{} = task} = state, delta),
    do: %{state | task_turn: TaskTurn.append(task, delta)}

  defp retain_task_delta(state, _delta), do: state
  @spec retain_task_tool_result(state(), Event.ToolEnd.t()) :: state()
  defp retain_task_tool_result(%{task_turn: %TaskTurn{} = task} = state, event) do
    %{state | task_turn: TaskTurn.observe_tool(task, event)}
  end

  defp retain_task_tool_result(state, _event), do: state

  @spec retain_task_touched_file(state(), String.t()) :: state()
  defp retain_task_touched_file(%{task_turn: %TaskTurn{} = task} = state, path)
       when is_binary(path),
       do: %{state | task_turn: TaskTurn.record_touched_file(task, path)}

  defp retain_task_touched_file(state, _path), do: state

  @spec retain_task_usage(state(), Event.token_usage()) :: state()
  defp retain_task_usage(%{task_turn: %TaskTurn{} = task} = state, usage),
    do: %{state | task_turn: TaskTurn.add_usage(task, usage)}

  defp retain_task_usage(state, _usage), do: state

  @spec maybe_retain_committed_file_change(state(), [FileChange.t()], [FileChange.t()]) :: state()
  defp maybe_retain_committed_file_change(state, same, same), do: state

  defp maybe_retain_committed_file_change(state, _previous, [%FileChange{path: path} | _rest]) do
    state = retain_task_touched_file(state, path)

    case state.reply_facts do
      nil -> state
      facts -> %{state | reply_facts: %{facts | files: MapSet.put(facts.files, path)}}
    end
  end

  defp maybe_retain_committed_file_change(state, _previous, _changes), do: state

  @spec handle_provider_event(Event.t(), state()) :: state()
  defp handle_provider_event(%Event.AgentStart{}, state) do
    state = clear_send_error_recovery(state)

    case TurnExecution.provider_started(state.turn_execution) do
      {:ok, execution} ->
        state = announce_turn_status(state, execution)
        %{state | turn_execution: execution}

      {:error, :invalid_phase} ->
        state
    end
  end

  defp handle_provider_event(%Event.AgentEnd{usage: usage, outcome: outcome}, state),
    do: complete_provider_turn(state, usage, outcome)

  defp handle_provider_event(%Event.TextDelta{delta: delta}, state) do
    state
    |> clear_send_error_recovery()
    |> retain_task_delta(delta)
    |> append_reply_delta(:assistant, delta)
    |> broadcast({:text_delta, delta})
  end

  # Waiting, not failed: the tasks drawer counts down to the retry.
  defp handle_provider_event(%Event.RetryScheduled{delay_ms: delay_ms, reason: reason}, state),
    do: broadcast(state, {:retry_scheduled, delay_ms, reason})

  defp handle_provider_event(%Event.ThinkingDelta{delta: delta}, state) do
    state
    |> append_reply_delta(:thinking, delta)
    |> broadcast({:thinking_delta, delta})
  end

  defp handle_provider_event(%Event.ToolStart{} = event, state) do
    if continuation_allows_tool_start?(state, event) do
      state
      |> mark_turn_tool_activity()
      |> start_admitted_tool(event)
    else
      state
    end
  end

  defp handle_provider_event(%Event.ToolExecuting{} = event, state) do
    {_, _, id} = key = event.invocation_key

    case Transcript.current_tool_call(state.transcript, id) do
      %ToolCall{invocation_key: ^key, status: :running, started_at: nil} = tool ->
        transcript =
          Transcript.update_tool_call(state.transcript, id, fn call ->
            ToolCall.begin_execution(call, event.monotonic_ms, event.unix_ms)
          end)

        %{state | transcript: transcript}
        |> mark_turn_tool_activity()
        |> broadcast({:tool_executing, id, tool.name, tool.args})
        |> notify_messages_changed()

      _already_started_ended_or_missing ->
        state
    end
  end

  defp handle_provider_event(%Event.ToolFileChanged{} = event, state) do
    tool_name =
      case TurnExecution.tool_name(state.turn_execution, event.tool_call_id) do
        {:ok, name} -> name
        {:error, :tool_not_active} -> "unknown"
      end

    handle_tool_file_changed(event, tool_name, state)
  end

  defp handle_provider_event(%Event.SystemMessage{} = event, state) do
    state
    |> append_system_message(event.message, event.level)
    |> notify_messages_changed()
  end

  defp handle_provider_event(%Event.TodoPlan{}, state), do: state

  defp handle_provider_event(%Event.ToolApproval{} = event, state) do
    case validate_approval_liveness(state, event.tool_call_id) do
      :ok ->
        state = ensure_worktree_views(state)
        {state, generation} = expire_stale_shell_trust(state, event)
        {rule_context, offer} = approval_terms(state, event)

        case {TurnExecution.error(state.turn_execution),
              TurnExecution.trusted_scope(state.turn_execution, event, rule_context)} do
          {message, _scope} when is_binary(message) ->
            send(event.reply_to, {:tool_approval_response, event.tool_call_id, :reject})
            broadcast(state, {:approval_rejected, event.tool_call_id, event.name, message})

          {nil, nil} ->
            request_tool_approval(event, {offer, generation}, forget_sandbox_denial(state, event))

          {nil, scope} ->
            auto_approve_tool(event, state, scope)
        end

      {:error, :approval_not_found} ->
        reject_stale_tool_approval(event, state)
    end
  end

  defp handle_provider_event(%Event.QuestionRequest{reply_to: reply_to} = event, state)
       when is_pid(reply_to) do
    with :ok <- validate_provider_tool_call_id(event.tool_call_id),
         :ok <- ensure_question_driver(state),
         {:ok, question} <- validate_provider_question(event.question),
         :ok <- ensure_question_phase(state.turn_execution),
         request_id when is_binary(request_id) <-
           active_turn_request_id(state) || {:error, :turn_not_active} do
      {question_id, state} = allocate_question_id(state)

      target = %QuestionTarget{
        session_id: state.session_id,
        request_id: request_id,
        checkpoint_id: "provider",
        tool_call_id: event.tool_call_id,
        question_id: question_id
      }

      {next_input, _, _, _} = TurnExecution.pending_inputs(state.turn_execution)
      monitor = Process.monitor(reply_to)

      pending = %PendingQuestion{
        question: question,
        target: target,
        reply_to: {:provider, reply_to, event.tool_call_id},
        monitor: monitor,
        queue_from: next_input
      }

      case TurnExecution.request_question(state.turn_execution, pending) do
        {:ok, execution} ->
          %{state | turn_execution: execution}
          |> sync_external_turn_watch(execution)
          |> broadcast({:question_requested, pending.target, pending.question})

        {:error, reason} ->
          Process.demonitor(monitor, [:flush])
          send(reply_to, {:question_error, event.tool_call_id, reason})
          state
      end
    else
      {:error, reason} ->
        send(reply_to, {:question_error, event.tool_call_id, reason})
        state
    end
  end

  defp handle_provider_event(%Event.QuestionRequest{}, state), do: state

  defp handle_provider_event(%Event.ToolUpdate{} = event, state) do
    handle_tool_update(event, state)
  end

  defp handle_provider_event(%Event.ToolWaitingForSave{} = event, state) do
    handle_tool_waiting_for_save(event, state)
  end

  defp handle_provider_event(%Event.ToolEnd{} = event, state) do
    state = %{
      state
      | save_waits: Map.delete(state.save_waits, event.tool_call_id),
        live_effects: Map.delete(state.live_effects, event.tool_call_id)
    }

    case Transcript.current_tool_call(state.transcript, event.tool_call_id) do
      %ToolCall{} = tool ->
        completed = record_tool_terminal(tool, event, active_request_authored_text(state))

        state
        |> note_sandbox_denial(tool, event)
        |> complete_provider_tool(event, completed)

      nil ->
        state
    end
  end

  defp handle_provider_event(%Event.ContextUsage{} = event, state) do
    broadcast(
      state,
      {:context_usage, event.estimated_tokens, event.context_limit, event.reported_tokens,
       event.estimation_method}
    )
  end

  defp handle_provider_event(%Event.TurnLimitReached{current: current, limit: limit}, state) do
    broadcast(state, {:turn_limit_reached, current, limit})
  end

  defp handle_provider_event(%Event.Error{} = event, state) do
    state = state |> retain_connection_error(event) |> note_overflow(event)
    observe_usage_limit(state, event)

    case effective_error_kind(event) do
      :timeout ->
        handle_timeout_provider_error(state, event)

      :overloaded ->
        handle_overload_provider_error(state, event)

      kind ->
        message = humanize_error(event, state)

        state
        |> report_turn_error(message)
        |> install_send_error_recovery(kind)
        |> announce_model_limit(event, message)
    end
  end

  @spec start_admitted_tool(state(), Event.ToolStart.t()) :: state()
  defp start_admitted_tool(state, event) do
    case TurnExecution.tool_started(state.turn_execution, event) do
      {:ok, scope, execution} ->
        state
        |> mark_turn_tool_activity()
        |> announce_turn_status(execution)
        |> append_tool_start(event, scope)
        |> Map.put(:turn_execution, execution)

      {:error, _reason} ->
        state
    end
  end

  @spec continuation_allows_tool_start?(state(), Event.ToolStart.t()) :: boolean()
  defp continuation_allows_tool_start?(
         %{provider: %ProviderLifecycle{module: MingaAgent.Providers.Native}} = state,
         event
       ),
       do: Continuation.tool_start_admitted?(state.continuation, event)

  defp continuation_allows_tool_start?(state, _event),
    do: not is_nil(state.continuation.active_request)

  # `/model` in every session shows the route as limit-reached until the reset passes or a later
  # request on it succeeds.
  # Losing the registry must not prevent the original provider error from being reported.
  @spec observe_usage_limit(state(), Event.Error.t()) :: :ok
  defp observe_usage_limit(state, %Event.Error{kind: :usage_limit_reached, usage_limit: limit}) do
    InferenceRouteRegistry.usage_limit_observed(
      route_registry(state),
      state.model_selection,
      limit
    )
  catch
    :exit, _reason -> :ok
  end

  defp observe_usage_limit(_state, %Event.Error{}), do: :ok

  # Only a usage-limit error offers a model switch; the draft stays as it is.
  @spec announce_model_limit(state(), Event.Error.t(), String.t()) :: state()
  defp announce_model_limit(state, %Event.Error{recovery: :choose_model}, message),
    do: broadcast(state, {:model_limit_reached, message})

  defp announce_model_limit(state, _event, _message), do: state

  @spec complete_provider_tool(state(), Event.ToolEnd.t(), ToolCall.t()) :: state()
  defp complete_provider_tool(
         state,
         %Event.ToolEnd{outcome: outcome, reason: reason, result: result, output: output} = event,
         %ToolCall{
           status: outcome,
           terminal_reason: reason,
           result: tool_result,
           output: output
         } = tool
       ) do
    if matching_tool_result?(tool_result, result) do
      settled_event = %{event | result: tool_result}

      case TurnExecution.tool_completed(state.turn_execution, settled_event) do
        {:ok, execution} ->
          state
          |> maybe_invalidate_worktree_views(event.name)
          |> retain_task_tool_result(settled_event)
          |> finish_tool(settled_event, tool)
          |> settle_completed_provider_tool(execution)

        {:error, :tool_not_active} ->
          state
      end
    else
      state
    end
  end

  defp complete_provider_tool(state, _conflicting_event, _unchanged_tool), do: state

  @spec maybe_invalidate_worktree_views(state(), String.t()) :: state()
  defp maybe_invalidate_worktree_views(state, name)
       when name in ["shell", "job_status", "job_cancel", "task_wait"],
       do: invalidate_session_worktree_views(state)

  defp maybe_invalidate_worktree_views(state, _name), do: state

  @spec settle_completed_provider_tool(state(), TurnExecution.t()) :: state()
  defp settle_completed_provider_tool(state, execution) do
    case TurnExecution.take_provider_end(execution) do
      {:ok, %Event.AgentEnd{usage: usage, outcome: outcome}, ready_execution} ->
        state
        |> cancel_external_tool_grace_timer()
        |> Map.put(:turn_execution, ready_execution)
        |> complete_provider_turn(usage, outcome)

      :none ->
        state = announce_display_status(state, execution)
        %{state | turn_execution: execution}
    end
  end

  @spec matching_tool_result?(String.t(), String.t()) :: boolean()
  defp matching_tool_result?(result, result), do: true

  defp matching_tool_result?(tool_result, event_result)
       when is_binary(tool_result) and is_binary(event_result) do
    String.starts_with?(tool_result, event_result <> "\n")
  end

  defp matching_tool_result?(_tool_result, _event_result), do: false

  defp reject_stale_tool_approval(%Event.ToolApproval{} = event, state) do
    reject_pending_approval(event)

    message = "This tool approval no longer has an active wait in its provider request."

    Minga.Log.warning(:agent, "Rejected stale tool approval for #{event.name}")
    broadcast(state, {:approval_rejected, event.tool_call_id, event.name, message})
  end

  defp reject_stale_tool_approval(%Event.QuestionRequest{reply_to: reply_to} = event, state)
       when is_pid(reply_to) do
    send(reply_to, {:question_error, event.tool_call_id, :stale_request})
    state
  end

  defp reject_stale_tool_approval(_event, state), do: state

  @spec validate_provider_tool_call_id(term()) :: :ok | {:error, {:invalid_question, String.t()}}
  defp validate_provider_tool_call_id(id) when is_binary(id) and id != "", do: :ok

  defp validate_provider_tool_call_id(_id),
    do: {:error, {:invalid_question, "tool_call_id must be a non-empty string"}}

  @spec ensure_question_driver(state()) :: :ok | {:error, :no_question_driver}
  defp ensure_question_driver(state) do
    if SubscriberLifecycle.driver_supports_questions?(state.subscriber_lifecycle),
      do: :ok,
      else: {:error, :no_question_driver}
  end

  @spec ensure_question_phase(TurnExecution.t()) :: :ok | {:error, :turn_not_active}
  defp ensure_question_phase(turn_execution) do
    if not TurnExecution.provider_ended?(turn_execution) and
         TurnExecution.phase(turn_execution) in [
           :thinking,
           :tool_execution,
           :approval_waiting,
           :question_waiting
         ],
       do: :ok,
       else: {:error, :turn_not_active}
  end

  @spec validate_provider_question(term()) ::
          {:ok, Question.t()} | {:error, {:invalid_question, String.t()}}
  defp validate_provider_question(question) do
    case Question.validate(question) do
      {:ok, validated} -> {:ok, validated}
      {:error, reason} -> {:error, {:invalid_question, reason}}
    end
  end

  @spec handle_tool_file_changed(Event.ToolFileChanged.t(), String.t(), state()) :: state()
  defp handle_tool_file_changed(event, tool_name, state) do
    short_path = shorten_file_change_path(state, event.path)

    state
    |> retain_task_touched_file(event.path)
    |> broadcast(
      {:file_changed, state.connection.conversation, event.path, event.before_content,
       event.after_content, event.tool_call_id, tool_name}
    )
    |> record_tool_file_preview(event)
    |> append_system_message("#{file_change_verb(tool_name)} #{short_path}", :info)
    |> notify_messages_changed()
  end

  @spec file_change_verb(String.t()) :: String.t()
  defp file_change_verb("write"), do: "Wrote"
  defp file_change_verb("edit"), do: "Edited"
  defp file_change_verb(_tool_name), do: "Modified"

  @spec shorten_file_change_path(state(), String.t()) :: String.t()
  defp shorten_file_change_path(state, path) do
    case session_root(state) || state.workdir do
      root when is_binary(root) -> Path.relative_to(path, root)
      _root -> Path.basename(path)
    end
  end

  @spec handle_tool_update(Event.ToolUpdate.t(), state()) :: state()
  defp handle_tool_update(event, state) do
    transcript =
      Transcript.update_tool_call(state.transcript, event.tool_call_id, fn tool_call ->
        ToolCall.update_partial(tool_call, event.partial_result)
      end)

    if Transcript.revision(transcript) == Transcript.revision(state.transcript) do
      state
    else
      %{state | transcript: transcript}
      |> broadcast({:tool_update, event.tool_call_id, event.name, event.partial_result})
    end
  end

  # The wait is the call's partial result, which the user sees; the model sees only the final result
  # (ADR-0012, decisions 4 and 13). The task shows it as waiting for you.
  @spec handle_tool_waiting_for_save(Event.ToolWaitingForSave.t(), state()) :: state()
  defp handle_tool_waiting_for_save(%Event.ToolWaitingForSave{} = event, state) do
    case Transcript.current_tool_call(state.transcript, event.tool_call_id) do
      %ToolCall{status: :running} ->
        update = %Event.ToolUpdate{
          tool_call_id: event.tool_call_id,
          name: event.name,
          partial_result: "Waiting for you to save #{event.path}"
        }

        waits = Map.put(state.save_waits, event.tool_call_id, {event.buffer, event.path})

        %{handle_tool_update(update, state) | save_waits: waits}
        |> broadcast({:tool_waiting_for_save, event.tool_call_id, event.path})

      _ended_or_unknown ->
        state
    end
  end

  # Seal every outstanding effect before waiting on any of them. Buffers and
  # the LSP client report their own receipts, so a dead worker cannot erase a
  # completed write or make Stop return while a claimed write can still land.
  @spec interrupt_live_effects(state(), interruption()) :: state()
  defp interrupt_live_effects(state, cause) do
    sealed = Map.new(state.live_effects, fn {id, effects} -> {id, LiveEffects.seal(effects)} end)

    Enum.reduce(sealed, %{state | live_effects: %{}}, fn {id, effects}, state ->
      effects = LiveEffects.settle_claimed(effects)
      status = LiveEffects.status(effects)
      report = LiveEffects.file_report(effects)

      report =
        case {cause, status, Map.get(state.save_waits, id)} do
          {:stopped, :not_executed, {_buffer, path}} ->
            "Stopped while waiting for the user to save #{path}; the edit was not made.\n  " <>
              report

          _ ->
            report
        end

      state = %{state | save_waits: Map.delete(state.save_waits, id)}
      stop_waiting_tool(state, id, report, status)
    end)
  end

  @spec settle_effect_result(state(), String.t(), ReqLLM.Message.t()) ::
          {state(), ReqLLM.Message.t()}
  defp settle_effect_result(state, id, message) do
    case Map.fetch(state.live_effects, id) do
      :error ->
        {state, message}

      {:ok, effects} ->
        effects = effects |> LiveEffects.seal() |> LiveEffects.settle_claimed()
        state = %{state | live_effects: Map.put(state.live_effects, id, effects)}
        status = LiveEffects.status(effects)

        if message.metadata[:is_error] and status != :not_executed do
          part = ReqLLM.Message.ContentPart.text("\n" <> LiveEffects.file_report(effects))

          message = %{
            message
            | content: Enum.concat(message.content, [part]),
              metadata: Map.put(message.metadata, :minga_effect_status, status)
          }

          {state, message}
        else
          {state, message}
        end
    end
  end

  # A stop drops the turn's edits that wait for the user to save at once, without waiting on the save
  # (ADR-0012, decision 12). A dropped edit was never made, so its call says so instead of an uncertain outcome.
  # An edit the buffer already wrote is not dropped, and keeps the outcome the interruption leaves.
  @spec stop_save_waits(state()) :: state()
  defp stop_save_waits(%{save_waits: waits} = state) when map_size(waits) == 0, do: state

  defp stop_save_waits(state) do
    dropped =
      state.save_waits
      |> Enum.map(fn {_id, {buffer, _path}} -> buffer end)
      |> Enum.uniq()
      |> Enum.flat_map(&drop_save_waits(&1, state.session_id))

    state.save_waits
    |> Map.take(dropped)
    |> Enum.reduce(%{state | save_waits: %{}}, fn {id, {_buffer, path}}, state ->
      stop_waiting_tool(
        state,
        id,
        "Stopped while waiting for the user to save #{path}; the edit was not made."
      )
    end)
  end

  @spec drop_save_waits(pid(), String.t()) :: [String.t()]
  defp drop_save_waits(buffer, task_id) do
    Minga.Buffer.drop_minga_waits(buffer, task_id)
  catch
    # A buffer that stopped already refused its waits.
    :exit, _reason -> []
  end

  @spec stop_waiting_tool(
          state(),
          String.t(),
          String.t(),
          :not_executed | :partially_executed | :indeterminate
        ) :: state()
  defp stop_waiting_tool(state, tool_call_id, text, status \\ :not_executed) do
    transcript =
      Transcript.update_tool_call(state.transcript, tool_call_id, &ToolCall.stop(&1, text))

    continuation =
      with %Continuation{
             active_request: %Request{request_id: request_id},
             tool_checkpoint: %{request_id: request_id, checkpoint_id: checkpoint_id}
           } <- state.continuation,
           {:ok, updated} <-
             Continuation.stop_waiting_tool(
               state.continuation,
               request_id,
               checkpoint_id,
               tool_call_id,
               text,
               status
             ) do
        updated
      else
        _not_admitted_or_stale -> state.continuation
      end

    %{state | transcript: transcript, continuation: continuation}
  end

  @spec append_error_message_once(state(), String.t()) :: state()
  defp append_error_message_once(state, message) do
    case Transcript.last_message(state.transcript) do
      {:system, ^message, :error} -> state
      _other -> append_system_message(state, message, :error)
    end
  end

  @spec request_tool_approval(
          Event.ToolApproval.t(),
          {Offer.t(), SandboxPolicy.generation() | nil},
          state()
        ) :: state()
  defp request_tool_approval(
         event,
         {offer, generation},
         %{tool_approval_policy: {:auto_approve, scope}} = state
       )
       when event.name != "move_to_project" do
    classification =
      classify_session_call(state, event.name, event.args, [], event.working_directory)

    if classification == :clear,
      do: auto_approve_tool(event, state, scope),
      else: prompt_tool_approval(event, {offer, generation}, state)
  end

  defp request_tool_approval(event, _offer, %{tool_approval_policy: {:reject, message}} = state) do
    send(event.reply_to, {:tool_approval_response, event.tool_call_id, {:reject, message}})
    broadcast(state, {:approval_rejected, event.tool_call_id, event.name, message})
  end

  defp request_tool_approval(event, {offer, generation}, state),
    do: prompt_tool_approval(event, {offer, generation}, state)

  @spec prompt_tool_approval(
          Event.ToolApproval.t(),
          {Offer.t(), SandboxPolicy.generation() | nil},
          state()
        ) :: state()
  defp prompt_tool_approval(event, {offer, generation}, state) do
    approval =
      ToolApproval.new(
        tool_call_id: event.tool_call_id,
        name: event.name,
        args: event.args,
        reply_to: event.reply_to,
        working_directory: event.working_directory,
        preview: event.preview,
        offer: offer,
        policy_generation: generation,
        move_binding: event.move_binding
      )

    case TurnExecution.request_approval(state.turn_execution, approval) do
      {:accepted, execution} ->
        state =
          state
          |> notify_hooks(:approval, "Approval needed: #{approval.name}")
          |> broadcast({:approval_pending, public_pending_approval(approval, state)})
          |> announce_display_status(execution)

        %{state | turn_execution: execution}

      :rejected ->
        reject_pending_approval(approval)
        state
    end
  end

  # Shell trust is bound to the sandbox settings it was granted under (#5234 AC 6). Before a shell command is
  # matched against trust, grants made under other settings are dropped, so it asks again. Project rules on disk
  # stay, and are matched against the current settings on every use.
  @spec expire_stale_shell_trust(state(), Event.ToolApproval.t()) ::
          {state(), SandboxPolicy.generation() | nil}
  defp expire_stale_shell_trust(state, %Event.ToolApproval{name: "shell"}) do
    generation = policy_generation(state)
    execution = TurnExecution.expire_trust(state.turn_execution, generation)
    {%{state | turn_execution: execution}, generation}
  end

  defp expire_stale_shell_trust(state, _event), do: {state, nil}

  # Settings that cannot be read match no earlier grant, so nothing granted under known settings is reused.
  @spec policy_generation(state()) :: SandboxPolicy.generation()
  defp policy_generation(state) do
    case Options.read_versioned(state.tool_authority.options, SandboxPolicy.generation_options()) do
      {:ok, values, _stamp} -> SandboxPolicy.generation(values)
      {:error, _unavailable} -> :crypto.strong_rand_bytes(32)
    end
  end

  @spec auto_approve_tool(Event.ToolApproval.t(), state(), trust_scope()) :: state()
  defp auto_approve_tool(event, state, scope) do
    case TurnExecution.auto_approve(state.turn_execution, event, scope) do
      {:approved, approval, execution} ->
        {state, _approval, _decision} =
          {state, approval, :approve}
          |> approve_prepared_invocation()
          |> begin_approved_tool_execution()
          |> send_approval_response()

        state = mark_tool_auto_approved(state, event, scope)
        %{state | turn_execution: execution}

      {:rejected, approval} ->
        reject_pending_approval(approval)
        state
    end
  end

  @spec completion_notification(state()) :: String.t()
  defp completion_notification(%{background_subagent: true, session_id: session_id}) do
    "Sub-agent #{session_id} finished"
  end

  defp completion_notification(_state), do: "Agent finished"

  # Runs the user's notification hooks. Desktop alerts are the editor's: it alerts when a task starts needing you while
  # Minga is in the background (MingaEditor.Agent.TaskWorkflow).
  @spec notify_hooks(state(), atom(), String.t()) :: state()
  defp notify_hooks(state, trigger, message) do
    dispatch_notification(state, trigger, message)
    state
  end

  # ── Message list helpers ────────────────────────────────────────────────────

  # Appends a live message and assigns it a new stable ID.
  @spec append_msg(state(), Message.t()) :: state()
  defp append_msg(state, message) do
    append_msgs(state, [live_payload(message)])
  end

  @spec live_payload(Message.t()) :: TranscriptEntry.payload()
  defp live_payload(message) when elem(message, 0) in [:user, :tool_call],
    do: TranscriptEntry.occurring(message, DateTime.utc_now())

  defp live_payload(message), do: message

  # Appends multiple messages with their supplied occurrence facts.
  @spec append_msgs(state(), [TranscriptEntry.payload()]) :: state()
  defp append_msgs(state, messages) do
    %{
      state
      | transcript:
          Transcript.append_many(state.transcript, messages, System.monotonic_time(:millisecond))
    }
  end

  @spec append_reply_delta(state(), Transcript.stream_kind(), String.t()) :: state()
  defp append_reply_delta(state, kind, delta) do
    transcript =
      Transcript.append_stream_tail(
        state.transcript,
        kind,
        delta,
        System.monotonic_time(:millisecond),
        &DateTime.utc_now/0
      )

    state = %{state | transcript: transcript}
    if delta == "", do: state, else: remember_reply_entry(state)
  end

  @spec remember_reply_entry(state()) :: state()
  defp remember_reply_entry(%{reply_facts: nil} = state), do: state

  defp remember_reply_entry(%{reply_facts: %{entry_id: previous} = facts} = state) do
    case Transcript.last_entry_id(state.transcript) do
      ^previous -> state
      id -> %{state | reply_facts: %{facts | entry_id: id}}
    end
  end

  @spec seed_payload(seed_message()) :: TranscriptEntry.payload()
  defp seed_payload({message, %DateTime{} = occurred_at}),
    do: TranscriptEntry.occurring(message, occurred_at)

  defp seed_payload(message), do: message

  # A finished tool call in the model's history: the assistant's call, then its result.
  @spec seeded_tool_call(ToolCall.t()) :: [ReqLLM.Message.t()]
  defp seeded_tool_call(%ToolCall{id: id, name: name, args: args, status: status} = call) do
    meta =
      seeded_reason(
        %{is_error: status != :complete, tool_outcome: status, output: call.output},
        call
      )

    [
      Context.assistant("", tool_calls: [{name, args, id: id}]),
      Context.tool_result_message(name, id, call.result, meta)
    ]
  end

  @spec seeded_reason(map(), ToolCall.t()) :: map()
  defp seeded_reason(meta, %ToolCall{terminal_reason: nil}), do: meta

  defp seeded_reason(meta, %ToolCall{terminal_reason: reason}),
    do: Map.put(meta, :tool_outcome_reason, reason)

  @spec model_seed_messages([seed_message()]) ::
          {:ok, [ReqLLM.Message.t()]} | {:error, {:unsupported_seed_message, term()}}
  defp model_seed_messages(messages) do
    messages
    |> Stream.map(fn
      {message, %DateTime{}} -> message
      message -> message
    end)
    |> Enum.reduce_while({:ok, []}, fn
      {:user, text}, {:ok, acc} when is_binary(text) ->
        {:cont, {:ok, [Context.user(text) | acc]}}

      {:assistant, text}, {:ok, acc} when is_binary(text) ->
        {:cont, {:ok, [Context.assistant(text) | acc]}}

      {:thinking, text, collapsed, duration_ms}, {:ok, acc}
      when is_binary(text) and is_boolean(collapsed) and
             (is_nil(duration_ms) or (is_integer(duration_ms) and duration_ms >= 0)) ->
        {:cont, {:ok, acc}}

      {:tool_call, %ToolCall{status: status} = call}, {:ok, acc} when status != :running ->
        {:cont, {:ok, Enum.reverse(seeded_tool_call(call), acc)}}

      message, {:ok, _acc} ->
        {:halt, {:error, {:unsupported_seed_message, message}}}
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      {:error, _reason} = error -> error
    end
  end

  @spec append_system_message(state(), String.t(), Message.system_level()) :: state()
  defp append_system_message(state, text, level) do
    record_critical_event(state, :system_message, %{message: text, level: level})

    msg = Message.system(text, level)
    append_msg(state, msg)
  end

  @spec execution_decision(approval_decision()) :: :approve | :reject
  defp execution_decision(:reject), do: :reject
  defp execution_decision(_decision), do: :approve

  @spec public_pending_approval(ToolApproval.t() | nil, state()) :: PublicApproval.t() | nil
  defp public_pending_approval(nil, _state), do: nil

  defp public_pending_approval(
         %ToolApproval{} = approval,
         %{
           session_id: session_id,
           continuation: %Continuation{active_request: %Request{request_id: request_id}}
         }
       ) do
    target = ApprovalTarget.new(session_id, request_id, approval.tool_call_id)
    ToolApproval.public(approval, target)
  end

  @spec record_tool_file_preview(state(), Event.ToolFileChanged.t()) :: state()
  defp record_tool_file_preview(state, %Event.ToolFileChanged{} = event) do
    transcript =
      Transcript.update_tool_call(state.transcript, event.tool_call_id, fn
        %ToolCall{invocation_key: nil} = tool_call ->
          preview =
            ToolApproval.build_file_diff_preview(
              event.path,
              event.before_content,
              event.after_content
            )

          ToolCall.set_preview(tool_call, preview)

        %ToolCall{status: :complete, diff_counts: counts} = tool_call ->
          # The receipt and any exact counts are already durable for checkpointed calls.
          preview =
            ToolApproval.build_file_diff_preview(
              event.path,
              event.before_content,
              event.after_content,
              counts
            )

          ToolCall.set_preview(tool_call, preview)

        tool_call ->
          tool_call
      end)

    %{state | transcript: transcript}
  end

  # ── Status management ──────────────────────────────────────────────────────

  @spec reject_pending_approval(
          pending_approval()
          | Event.tool_approval()
          | {state(), ToolApproval.t(), :interrupted}
        ) :: :ok | {state(), ToolApproval.t(), :interrupted}
  defp reject_pending_approval({_state, approval, :interrupted} = context) do
    reject_pending_approval(approval)
    context
  end

  defp reject_pending_approval(%{tool_call_id: tool_call_id, reply_to: reply_to}) do
    send(reply_to, {:tool_approval_response, tool_call_id, :reject})
    :ok
  end

  @spec plan_mode_message() :: String.t()
  defp plan_mode_message do
    "Plan mode enabled. Destructive tools are blocked before execution. Read-only and search tools still work. Use /exec when you are ready to make changes."
  end

  @spec exec_mode_message() :: String.t()
  defp exec_mode_message do
    "Execution mode enabled. Destructive tools can run again after normal approval checks. Use /plan to return to planning."
  end

  # ── JobOwner lifecycle ────────────────────────────────────────────────────

  @spec maybe_start_job_owner(state(), boolean()) :: state()
  defp maybe_start_job_owner(state, false), do: state
  defp maybe_start_job_owner(state, true), do: start_job_owner(state)

  # Each JobOwner runs under a new epoch, so a report from an earlier owner can never settle a newer job.
  @spec start_job_owner(state()) :: state()
  defp start_job_owner(state) do
    epoch = state.job_epoch + 1
    {:ok, pid} = JobOwner.start_link(session: self(), epoch: epoch)
    ref = Process.monitor(pid)
    %{state | job_owner: pid, job_owner_ref: ref, job_epoch: epoch}
  end

  # The dead owner's tasks died with it, so its running jobs have no observed end.
  @spec replace_job_owner(state()) :: state()
  defp replace_job_owner(state) do
    Enum.each(Map.keys(state.job_admissions), &Process.demonitor(&1, [:flush]))
    ledger = JobLedger.interrupt_running(state.job_ledger, :owner_down, DateTime.utc_now())

    %{state | job_owner: nil, job_owner_ref: nil, job_ledger: ledger, job_admissions: %{}}
    |> start_job_owner()
    |> schedule_save()
    |> publish_jobs()
  end

  # Installs the job ledger of the conversation that replaces the current one.
  #
  # Live jobs belong to the replaced conversation, so they are reaped. A replacement JobOwner runs
  # under a new epoch, so a report still in flight from the reaped owner is stale and cannot settle
  # a job of the installed ledger, even one that reuses an id.
  @spec install_job_ledger(state(), JobLedger.t()) :: state()
  defp install_job_ledger(state, %JobLedger{} = ledger) do
    Enum.each(Map.keys(state.job_admissions), &Process.demonitor(&1, [:flush]))
    state = %{state | job_ledger: ledger, job_admissions: %{}}

    state =
      case state.job_owner do
        nil ->
          state

        owner ->
          Process.demonitor(state.job_owner_ref, [:flush])
          reap_job_owner(owner)
          start_job_owner(%{state | job_owner: nil, job_owner_ref: nil})
      end

    publish_jobs(state)
  end

  # Tells subscribers about running and recent terminal/interrupted jobs and services.
  @spec publish_jobs(state()) :: state()
  defp publish_jobs(state),
    do: broadcast(state, {:jobs_changed, JobLedger.summary(state.job_ledger)})

  # The owner never calls the Session, so a Session call into it cannot deadlock; a dead owner means the job is gone.
  @spec owner_call((-> result)) :: result | {:error, :job_not_found} when result: term()
  defp owner_call(fun) do
    fun.()
  catch
    :exit, _reason -> {:error, :job_not_found}
  end

  @spec release_job_admission(state(), JobRecord.id(), JobRecord.epoch()) :: state()
  defp release_job_admission(state, job_id, epoch) do
    admission =
      if JobLedger.current_report?(state.job_ledger, job_id, epoch) do
        Enum.find(state.job_admissions, fn {_ref, id} -> id == job_id end)
      end

    case admission do
      {ref, _id} ->
        Process.demonitor(ref, [:flush])
        %{state | job_admissions: Map.delete(state.job_admissions, ref)}

      nil ->
        state
    end
  end

  # The caller exited before a background job started or before a foreground job ended. A start
  # it sent before exiting is already queued at the owner ahead of this cancel, so the owner
  # cancels the job and reports the end.
  @spec abandon_job(state(), JobRecord.id()) :: state()
  defp abandon_job(state, job_id) do
    case JobLedger.fetch(state.job_ledger, job_id) do
      {:ok, %JobRecord{status: :running}} ->
        case cancel_owned_job(state, job_id) do
          :ok ->
            state

          {:error, :already_terminal} ->
            # Anything the owner reported about this job is already queued ahead of this check.
            send(self(), {:job_unstarted, job_id})
            state
        end

      _ended_or_evicted ->
        state
    end
  end

  # Runs after every earlier owner report, so a job still running here never reached the owner.
  @spec settle_unstarted_job(state(), JobRecord.id()) :: state()
  defp settle_unstarted_job(state, job_id) do
    case JobLedger.fetch(state.job_ledger, job_id) do
      {:ok, %JobRecord{status: :running, epoch: epoch}} ->
        ledger =
          JobLedger.settle(
            state.job_ledger,
            job_id,
            epoch,
            :cancelled,
            nil,
            %{reference: nil, preview: nil},
            DateTime.utc_now()
          )

        %{state | job_ledger: ledger} |> schedule_save() |> publish_jobs()

      _ended_or_evicted ->
        state
    end
  end

  # A not-found owner reply means the job already ended and its settled report is queued here.
  @spec cancel_owned_job(state(), JobRecord.id()) :: :ok | {:error, :already_terminal}
  defp cancel_owned_job(%{job_owner: nil}, _job_id), do: {:error, :already_terminal}

  defp cancel_owned_job(%{job_owner: owner}, job_id) do
    case JobOwner.cancel(owner, job_id) do
      :ok -> :ok
      {:error, :job_not_found} -> {:error, :already_terminal}
    end
  catch
    # The owner died; its DOWN message interrupts the job.
    :exit, _reason -> {:error, :already_terminal}
  end

  @spec reap_job_owner(pid() | nil) :: :ok
  defp reap_job_owner(nil), do: :ok

  defp reap_job_owner(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      JobOwner.reap_all(pid)
      GenServer.stop(pid, :shutdown)
    end

    :ok
  end

  # Starts a host-origin request that carries every pending job notice, so an idle agent learns
  # that its background jobs ended without the user typing. The notices stay pending while a
  # turn, an approval, a question or a failure is outstanding; an active turn receives them at
  # its next checkpoint dispatch instead.
  @spec wake_for_job_notices(state()) :: state()
  defp wake_for_job_notices(state) do
    if notice_wake_ready?(state) and
         not MingaAgent.WorkingFolder.read_only?(state.working_folder) and
         not CancellationGate.task_halt_reserved?(state.session_id) do
      case pending_notices(state) do
        [] -> state
        records -> start_job_notice_turn(state, records)
      end
    else
      state
    end
  end

  @spec notice_wake_ready?(state()) :: boolean()
  defp notice_wake_ready?(%{route_rollback_failure: failure}) when failure != nil, do: false

  defp notice_wake_ready?(%{session_id: id, provider_turn_fence: {id, _}}), do: false
  defp notice_wake_ready?(%{credential_readiness: :checking}), do: false
  defp notice_wake_ready?(%{credentials_configured: false}), do: false

  defp notice_wake_ready?(%{provider: provider}) when ProviderLifecycle.is_detached(provider),
    do: false

  # A held turn waits for its compaction to resume or release it; notices wait with it and are
  # delivered when the compaction settles.
  defp notice_wake_ready?(%{compaction: %{}}), do: false

  defp notice_wake_ready?(
         %{
           continuation: %Continuation{
             active_request: nil,
             tool_checkpoint: nil,
             dispatch: nil
           }
         } = state
       ) do
    TurnExecution.phase(state.turn_execution) in [:idle, :stopped, :failure]
  end

  defp notice_wake_ready?(_state), do: false

  # Child runners start their sessions through the manager that owns this session, or the default one.
  @spec new_children(keyword()) :: Children.t()
  defp new_children(opts) do
    Children.new(
      Keyword.get(opts, :child_runner_supervisor, MingaAgent.Subagent.RunnerSupervisor),
      Keyword.get(opts, :session_manager) || SessionManager
    )
  end

  @spec child_tool_request(Invocation.t(), child_tool_operation()) ::
          {:ok, term()} | {:error, :stale_invocation}
  defp child_tool_request(%Invocation{name: "task"} = invocation, {:spawn, context, tasks}) do
    call = Invocation.key(invocation)
    {:ok, {:spawn_children, context, Enum.map(tasks, &Map.put(&1, :call, call))}}
  end

  defp child_tool_request(%Invocation{name: "task_wait"}, {:wait, ids, timeout}),
    do: {:ok, {:await_children, ids, timeout}}

  defp child_tool_request(%Invocation{name: "task_inspect"}, {:inspect, nil}),
    do: {:ok, :children}

  defp child_tool_request(%Invocation{name: "task_inspect"}, {:inspect, id}),
    do: {:ok, {:child, id}}

  defp child_tool_request(%Invocation{name: "task_message"}, {:message, id, text}),
    do: {:ok, {:message_child, id, text}}

  defp child_tool_request(%Invocation{name: "task_stop"}, {:stop, id}),
    do: {:ok, {:stop_child, id}}

  defp child_tool_request(_invocation, _operation), do: {:error, :stale_invocation}

  # Like jobs, child runners belong to the replaced conversation, not the Session process.
  @spec retire_conversation_children(state()) :: state()
  defp retire_conversation_children(state),
    do: %{state | children: Children.replace_conversation(state.children)}

  # Every ended shell job and child agent whose result the agent has not received, jobs first.
  @spec pending_notices(state()) :: [JobNotice.entry()]
  defp pending_notices(state),
    do: JobLedger.pending_notices(state.job_ledger) ++ Children.pending_notices(state.children)

  @spec start_job_notice_turn(state(), [JobNotice.entry(), ...]) :: state()
  defp start_job_notice_turn(state, records) do
    state = apply_queued_model(state)
    {:ok, execution} = TurnExecution.begin_turn(state.turn_execution)

    with {:ok, prepared} <- prepare_provider_request(state),
         turn_id = prepared.transcript.next_id,
         candidate = deliver_job_notices(prepared, records),
         {:ok, request, admitted} <-
           admit_host_request(prepared, candidate, JobNotice.message(records), turn_id) do
      case invoke_provider_turn(admitted, :send_prompt, request) do
        :ok ->
          admitted =
            admitted
            |> publish_job_notices(records)
            |> announce_display_status(execution)

          %{admitted | turn_execution: execution}
          |> watch_admitted_external_turn(request.request_id)
          |> maybe_schedule_idle_gc(execution)

        {:error, reason} ->
          retract_job_notice_request(prepared, admitted, reason)

        :unconfirmed ->
          {:error, reason, failed} = persist_unconfirmed_dispatch(admitted, request)
          report_turn_error(failed, prompt_admission_failure_message(reason))
      end
    else
      {:error, :task_rejecting, previous} -> previous
      {:error, reason} -> hold_job_notices(state, reason)
      {:error, reason, failed} -> hold_job_notices(failed, reason)
    end
  end

  # The provider refused the host request, so the model never saw the notices. The admission is
  # withdrawn as a whole: no active request, no notice entry, and the notices pending again. The
  # session reports a failure, so the notices wait for the next turn boundary instead of waking
  # the agent again at once.
  @spec retract_job_notice_request(state(), state(), term()) :: state()
  defp retract_job_notice_request(prepared, admitted, reason) do
    {:ok, cancelled} = Continuation.cancel(admitted.continuation)

    retracted = %{
      admitted
      | continuation: cancelled,
        job_ledger: prepared.job_ledger,
        children: prepared.children,
        transcript: prepared.transcript
    }

    state =
      case persist_session_transition(retracted) do
        {:ok, committed} -> committed
        {:error, save_reason} -> report_session_transition_failure(retracted, save_reason)
      end

    report_turn_error(
      state,
      "Could not deliver background job results to the agent: #{format_error(reason)}. They will be retried at the next turn boundary."
    )
  end

  # The admission did not commit, so the notices are still pending for the next boundary.
  @spec hold_job_notices(state(), term()) :: state()
  defp hold_job_notices(state, reason) do
    Minga.Log.warning(
      :agent,
      "[Agent.Session] background job notices held: #{inspect(reason)}"
    )

    state
  end

  # Marks the notices delivered and shows them as one system entry, in the state update that
  # freezes them into a dispatch or begins their host request, so they are saved together.
  @spec deliver_job_notices(state(), [JobNotice.entry()]) :: state()
  defp deliver_job_notices(state, []), do: state

  defp deliver_job_notices(state, records) do
    ids = Enum.map(records, & &1.id)
    ledger = JobLedger.mark_notices_delivered(state.job_ledger, ids)
    children = Children.mark_delivered(state.children, ids)
    state = %{state | job_ledger: ledger, children: children}

    {job_records, child_records} = Enum.split_with(records, &match?(%JobRecord{}, &1))

    {state, standalone_job_payloads} =
      Enum.reduce(job_records, {state, []}, fn record, {acc_state, acc_payloads} ->
        case Transcript.update_tool_call_by_key(
               acc_state.transcript,
               record.tool_call_key,
               &JobNotice.tool_call(record, &1)
             ) do
          {:ok, transcript} ->
            {%{acc_state | transcript: transcript}, acc_payloads}

          :not_found ->
            payload = live_payload({:tool_call, JobNotice.tool_call(record)})
            {acc_state, [payload | acc_payloads]}
        end
      end)

    reversed_payloads =
      case child_records do
        [] ->
          standalone_job_payloads

        _ ->
          [
            live_payload(Message.system(JobNotice.display_text(child_records)))
            | standalone_job_payloads
          ]
      end

    case Enum.reverse(reversed_payloads) do
      [] -> state
      payloads -> append_msgs(state, payloads)
    end
  end

  @spec publish_job_notices(state(), [JobNotice.entry()]) :: state()
  defp publish_job_notices(state, []), do: state

  defp publish_job_notices(state, records) do
    record_critical_event(state, :system_message, %{
      message: JobNotice.display_text(records),
      level: :info
    })

    notify_messages_changed(state)
  end

  @spec job_notice_message([JobNotice.entry()]) :: ReqLLM.Message.t() | nil
  defp job_notice_message([]), do: nil
  defp job_notice_message(records), do: JobNotice.message(records)

  # ── Subscriber lifecycle ──────────────────────────────────────────────────

  @spec subscribe_initial(state(), [{pid(), keyword()}], reference() | nil) :: state()
  defp subscribe_initial(state, [], _token), do: state

  defp subscribe_initial(state, subscribers, token) do
    Minga.Telemetry.span([:minga, :agent, :session_subscribe], %{}, fn ->
      Enum.reduce(subscribers, state, &attach_initial_subscriber(&2, &1, token))
    end)
  end

  @spec attach_initial_subscriber(state(), {pid(), keyword()}, reference() | nil) :: state()
  defp attach_initial_subscriber(state, {pid, opts}, token) when is_pid(pid) do
    if is_reference(token),
      do: send(pid, {:agent_event, self(), {:session_start_attached, token}})

    role = Keyword.get(opts, :role, SubscriberLifecycle.default_role(state.subscriber_lifecycle))

    case reply_to_subscribe(state, pid, role, Keyword.get(opts, :questions?, false) == true) do
      {:reply, {:ok, _attachment}, subscribed} -> subscribed
      {:reply, {:error, _reason}, unchanged} -> unchanged
    end
  end

  @spec reply_to_subscribe(state(), pid(), term(), boolean() | :remote) ::
          {:reply, {:ok, broker_attachment()} | {:error, :invalid_role | :already_reserved},
           state()}
  defp reply_to_subscribe(state, pid, role, questions?) do
    case SubscriberLifecycle.prepare_subscribe(state.subscriber_lifecycle, pid, role) do
      {:monitor, preparation} ->
        monitor_subscriber(state, pid, preparation, questions?)

      {:already_attached, lifecycle} ->
        lifecycle = maybe_support_questions(lifecycle, pid, questions?)
        state = %{state | subscriber_lifecycle: lifecycle}
        notify_subscriber_connected(pid, state)
        {:reply, {:ok, :existing}, state}

      {:error, reason} when reason in [:invalid_role, :already_reserved] ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec commit_editor_attachment(state(), pid(), reference()) ::
          {:reply, {:ok, broker_attachment()} | {:error, :stale_attachment}, state()}
  defp commit_editor_attachment(state, endpoint, reservation) do
    case SubscriberLifecycle.take_editor_reservation(
           state.subscriber_lifecycle,
           endpoint,
           reservation
         ) do
      {:ok, lifecycle, monitor} ->
        state = %{state | subscriber_lifecycle: lifecycle}

        commit_reserved_subscriber(state, endpoint, monitor)

      _retired_or_wrong ->
        {:reply, {:error, :stale_attachment}, state}
    end
  end

  @spec commit_reserved_subscriber(state(), pid(), reference()) ::
          {:reply, {:ok, broker_attachment()} | {:error, :stale_attachment}, state()}
  defp commit_reserved_subscriber(state, endpoint, monitor) do
    case SubscriberLifecycle.prepare_subscribe(state.subscriber_lifecycle, endpoint, :driver) do
      {:monitor, preparation} ->
        install_subscriber(state, endpoint, preparation, :remote, monitor)

      {:already_attached, _lifecycle} ->
        stale_reserved_attachment(state, monitor)

      {:error, :already_reserved} ->
        stale_reserved_attachment(state, monitor)
    end
  end

  @spec stale_reserved_attachment(state(), reference()) ::
          {:reply, {:error, :stale_attachment}, state()}
  defp stale_reserved_attachment(state, monitor) do
    Process.demonitor(monitor, [:flush])
    {:reply, {:error, :stale_attachment}, state}
  end

  @spec monitor_subscriber(
          state(),
          pid(),
          SubscriberLifecycle.subscription_preparation(),
          boolean() | :remote
        ) ::
          {:reply, {:ok, broker_attachment()}, state()}
  defp monitor_subscriber(state, pid, preparation, questions?) do
    install_subscriber(state, pid, preparation, questions?, Process.monitor(pid))
  end

  @spec install_subscriber(
          state(),
          pid(),
          SubscriberLifecycle.subscription_preparation(),
          boolean() | :remote,
          reference()
        ) :: {:reply, {:ok, broker_attachment()}, state()}
  defp install_subscriber(state, pid, preparation, questions?, monitor_ref) do
    case SubscriberLifecycle.complete_subscribe(
           state.subscriber_lifecycle,
           preparation,
           monitor_ref
         ) do
      {:ok, lifecycle, subscription_change, timer_ref} ->
        cancel_reclaim_timer(timer_ref)
        lifecycle = maybe_support_questions(lifecycle, pid, questions?)

        state =
          state
          |> Map.put(:subscriber_lifecycle, lifecycle)
          |> announce_subscription_change(pid, subscription_change)

        notify_subscriber_connected(pid, state)
        {:reply, {:ok, {:created, pid, monitor_ref}}, state}

      {:error, reason} ->
        Process.demonitor(monitor_ref, [:flush])
        raise "subscriber monitor installation failed: #{inspect(reason)}"
    end
  end

  @spec maybe_support_questions(SubscriberLifecycle.t(), pid(), term()) ::
          SubscriberLifecycle.t()
  defp maybe_support_questions(lifecycle, pid, true) when node(pid) == node(),
    do: SubscriberLifecycle.support_questions(lifecycle, pid)

  defp maybe_support_questions(lifecycle, pid, :remote) do
    {receipt, lifecycle} =
      SubscriberLifecycle.remote_question_access(lifecycle, pid, :crypto.strong_rand_bytes(32))

    if is_binary(receipt), do: send(pid, {:agent_question_attachment, self(), receipt})
    lifecycle
  end

  defp maybe_support_questions(lifecycle, _pid, _unsupported), do: lifecycle

  @spec announce_subscription_change(
          state(),
          pid(),
          SubscriberLifecycle.subscription_change()
        ) :: state()
  defp announce_subscription_change(state, pid, :driver_changed),
    do: broadcast(state, {:driver_changed, pid})

  defp announce_subscription_change(state, _pid, :driver_initialized), do: state

  defp announce_subscription_change(state, _pid, :viewer_attached), do: state

  @spec notify_subscriber_connected(pid(), state()) :: :ok
  defp notify_subscriber_connected(pid, state) do
    send(pid, {:agent_event, self(), {:credentials_status, state.credential_readiness}})
    send(pid, {:agent_event, self(), {:connection_changed, connection_snapshot(state)}})
    send(pid, {:agent_event, self(), transcript_activity(state)})

    # A subscriber that arrives during a turn learns which turn it can stop; later changes
    # are broadcast to every subscriber.
    if target = active_turn_target(state),
      do: send(pid, {:agent_event, self(), {:stop_target_changed, target}})

    if target = continue_target(state),
      do: send(pid, {:agent_event, self(), {:continue_target_changed, target}})

    if recovery = state.send_error_recovery,
      do: send(pid, {:agent_event, self(), {:send_error_recovery_changed, recovery}})

    # A late subscriber needs the status of an active or stopped turn too.
    if TurnExecution.active?(state.turn_execution) or
         TurnExecution.status(state.turn_execution) == :stopped,
       do:
         send(
           pid,
           {:agent_event, self(), {:status_changed, TurnExecution.status(state.turn_execution)}}
         )

    notify_retained_event_log_failure(pid, state.event_log_failure)
  end

  @spec reply_to_claim_driver(state(), pid()) ::
          {:reply, :ok | {:error, :driver_taken | :not_subscribed}, state()}
  defp reply_to_claim_driver(state, pid) do
    case SubscriberLifecycle.claim_driver(state.subscriber_lifecycle, pid) do
      {:changed, lifecycle} ->
        state = %{state | subscriber_lifecycle: lifecycle}
        {:reply, :ok, broadcast(state, {:driver_changed, pid})}

      :unchanged ->
        {:reply, :ok, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec detach_subscriber(state(), pid(), term()) :: state()
  defp detach_subscriber(state, pid, reason) do
    case SubscriberLifecycle.detach(state.subscriber_lifecycle, pid) do
      {:removed, lifecycle, %SubscriberAttachment{} = attachment} ->
        Process.demonitor(attachment.monitor_ref, [:flush])
        state = cancel_connection_for_owner(%{state | subscriber_lifecycle: lifecycle}, pid)
        record_user_disconnected(state, pid, attachment.role, reason)
        maybe_schedule_idle_gc(state)

      :unchanged ->
        cancel_connection_for_owner(state, pid)
    end
  end

  @spec handle_subscriber_down(state(), pid(), reference(), term()) :: state()
  defp handle_subscriber_down(state, pid, monitor_ref, reason) do
    case SubscriberLifecycle.subscriber_down(
           state.subscriber_lifecycle,
           pid,
           monitor_ref
         ) do
      {:removed, lifecycle, %SubscriberAttachment{} = attachment} ->
        state = cancel_connection_for_owner(%{state | subscriber_lifecycle: lifecycle}, pid)
        record_user_disconnected(state, pid, attachment.role, reason)
        maybe_schedule_idle_gc(state)

      {:reservation_removed, lifecycle} ->
        maybe_schedule_idle_gc(%{state | subscriber_lifecycle: lifecycle})

      {:error, :stale_monitor} ->
        state
    end
  end

  @spec record_user_disconnected(state(), pid(), attachment_role(), term()) ::
          EventLog.admission_result()
  defp record_user_disconnected(state, pid, role, reason) do
    record_critical_event(state, :user_disconnected, %{
      pid: inspect(pid),
      role: role,
      reason: inspect(reason)
    })
  end

  @spec maybe_schedule_idle_gc(state()) :: state()
  defp maybe_schedule_idle_gc(state),
    do: maybe_schedule_idle_gc(state, state.turn_execution)

  @spec maybe_schedule_idle_gc(state(), TurnExecution.t()) :: state()
  defp maybe_schedule_idle_gc(state, execution) do
    enabled? = state.idle_gc_timeout_ms > 0

    case SubscriberLifecycle.reconcile_reclaim(
           state.subscriber_lifecycle,
           enabled?,
           execution
         ) do
      {:start_timer, preparation} ->
        start_reclaim_timer(state, preparation)

      {:cancel_timer, timer_ref, lifecycle} ->
        cancel_reclaim_timer(timer_ref)
        %{state | subscriber_lifecycle: lifecycle}

      :unchanged ->
        state
    end
  end

  @spec start_reclaim_timer(state(), SubscriberLifecycle.reclaim_preparation()) :: state()
  defp start_reclaim_timer(state, preparation) do
    timer_ref = :erlang.start_timer(state.idle_gc_timeout_ms, self(), :idle_gc)

    case SubscriberLifecycle.complete_reclaim_schedule(
           state.subscriber_lifecycle,
           preparation,
           timer_ref
         ) do
      {:ok, lifecycle} ->
        %{state | subscriber_lifecycle: lifecycle}

      {:error, reason} ->
        Process.cancel_timer(timer_ref)
        raise "subscriber reclaim timer installation failed: #{inspect(reason)}"
    end
  end

  @spec handle_reclaim_timeout(state(), reference()) ::
          {:noreply, state()} | {:stop, :normal, state()}
  defp handle_reclaim_timeout(state, timer_ref) do
    case SubscriberLifecycle.reclaim_timeout(
           state.subscriber_lifecycle,
           timer_ref,
           state.turn_execution
         ) do
      {:reclaim, lifecycle} ->
        reclaim_idle_session(%{state | subscriber_lifecycle: lifecycle})

      {:keep, lifecycle} ->
        state = %{state | subscriber_lifecycle: lifecycle}
        {:noreply, maybe_schedule_idle_gc(state)}

      {:error, :stale_timer} ->
        {:noreply, state}
    end
  end

  @spec reclaim_idle_session(state()) :: {:noreply, state()} | {:stop, :normal, state()}
  defp reclaim_idle_session(state) do
    if save_blocked_checkpoint?(state) do
      Minga.Log.warning(
        :agent,
        "[Agent.Session] reclaiming blocked detached session #{state.session_id} without overwriting durable state"
      )

      {:stop, :normal, state}
    else
      reclaim_and_save_idle_session(state)
    end
  end

  @spec reclaim_and_save_idle_session(state()) :: {:noreply, state()} | {:stop, :normal, state()}
  defp reclaim_and_save_idle_session(state) do
    Minga.Log.info(
      :agent,
      "[Agent.Session] reclaiming idle detached session #{state.session_id}"
    )

    candidate = durable_save_candidate(state)

    case save_to_disk(candidate) do
      :ok ->
        {:stop, :normal, candidate}

      {:error, reason} ->
        Minga.Log.error(
          :agent,
          "[Agent.Session] failed to reclaim idle detached session #{state.session_id}: #{inspect(reason)}"
        )

        {:noreply, maybe_schedule_idle_gc(state)}
    end
  end

  @spec cancel_reclaim_timer(reference() | nil) :: :ok
  defp cancel_reclaim_timer(nil), do: :ok

  defp cancel_reclaim_timer(timer_ref) when is_reference(timer_ref) do
    Process.cancel_timer(timer_ref)
    :ok
  end

  @spec idle_gc_timeout_ms() :: non_neg_integer()
  defp idle_gc_timeout_ms do
    Options.get(:agent_session_idle_timeout_ms)
  end

  @spec editor_snapshot_from_state(state()) :: editor_snapshot()
  defp editor_snapshot_from_state(state) do
    active_tools =
      for {id, _name} = entry <- TurnExecution.active_tools(state.turn_execution),
          tool = Transcript.current_tool_call(state.transcript, id),
          ToolCall.executing?(tool),
          reduce: [] do
        acc -> [entry | acc]
      end

    active_tool_name =
      case active_tools do
        [{_id, name} | _] -> name
        [] -> nil
      end

    %{
      status: TurnExecution.status(state.turn_execution),
      conversation_title: state.custom_title,
      completed_turns: state.completed_turns,
      interrupted?: state.interrupted_on_restore?,
      working_folder: effective_working_folder(state),
      child_activity: Children.activity(state.children),
      created_at: state.created_at,
      display_status: TurnExecution.display_status(state.turn_execution),
      stop_target: active_turn_target(state),
      continue_target: continue_target(state),
      send_error_recovery: state.send_error_recovery,
      pending_approval:
        public_pending_approval(TurnExecution.pending_approval(state.turn_execution), state),
      pending_question: public_question(state.turn_execution),
      queue_target: displayed_queue_target(state),
      error: TurnExecution.error(state.turn_execution),
      active_tool_name: active_tool_name,
      active_tools: Enum.reverse(active_tools),
      jobs: JobLedger.summary(state.job_ledger),
      checklist: state.checklist,
      credentials_configured: state.credentials_configured,
      credential_readiness: state.credential_readiness,
      model_selection: state.model_selection,
      connection: connection_snapshot(state)
    }
  end

  @spec effective_working_folder(state()) :: WorkingFolder.t() | nil
  defp effective_working_folder(%{working_folder: {:unavailable, _reason} = unavailable}),
    do: unavailable

  defp effective_working_folder(%{tool_worktree: {:reset, _path}}),
    do: {:unavailable, :none}

  defp effective_working_folder(%{
         tool_worktree: {:selected, path},
         working_folder: {:project, root}
       })
       when path == root,
       do: {:project, root}

  defp effective_working_folder(%{tool_worktree: {:selected, path}})
       when is_binary(path) and path != "",
       do: {:folder, path}

  defp effective_working_folder(%{working_folder: folder}), do: folder

  @spec editor_arrival_transcript(state(), :snapshot | Transcript.Cursor.t()) ::
          editor_arrival_transcript()
  defp editor_arrival_transcript(state, cursor) do
    live_from = if transcript_turn_live?(state), do: Transcript.request_start(state.transcript)
    {live_from, editor_transcript_update(state.transcript, state.file_changes, cursor)}
  end

  # Compaction between tool rounds and overflow recovery both resume the same visible turn.
  @spec transcript_turn_live?(state()) :: boolean()
  defp transcript_turn_live?(%{compaction: %{then: {:resume, _request}}}), do: true
  defp transcript_turn_live?(%{compaction: %{then: :retry}}), do: true

  defp transcript_turn_live?(state),
    do: state.continuation.active_request != nil and TurnExecution.active?(state.turn_execution)

  @spec editor_transcript_update(
          Transcript.t(),
          [FileChange.t()],
          :snapshot | Transcript.Cursor.t()
        ) ::
          editor_transcript_update()
  defp editor_transcript_update(transcript, files, cursor) do
    case Transcript.since(transcript, cursor) do
      {:unchanged, cursor} ->
        {:unchanged, cursor}

      {:changes, %Transcript.Changes{entries: [], pin_changes: [], cursor: cursor}} ->
        {:unchanged, cursor}

      {:changes, %Transcript.Changes{} = changes} ->
        {:changes, changes}

      {:snapshot, snapshot} ->
        {:replace, :changed, snapshot, FileChange.changed_file_counts(files)}

      {:reset, _reason, snapshot} ->
        {:replace, :reset, snapshot, FileChange.changed_file_counts(files)}

      {:error, :invalid_cursor} ->
        {:snapshot, snapshot} = Transcript.since(transcript, :snapshot)
        {:replace, :reset, snapshot, nil}
    end
  end

  @spec driver_allowed?(state(), pid()) :: boolean()
  defp driver_allowed?(state, pid),
    do: SubscriberLifecycle.driver?(state.subscriber_lifecycle, pid)

  # ── Broadcasting ────────────────────────────────────────────────────────────

  # Connection setup is serialized here, immediately around the existing
  # credential writers. Network acquisition never runs in this process.
  @spec connection_target(state()) :: ConnectionTarget.t()
  defp connection_target(state) do
    ConnectionTarget.new(self(), state.session_id, state.model_selection, state.connection.epoch)
  end

  @spec connection_snapshot(state()) :: ConnectionSnapshot.t()
  defp connection_snapshot(state) do
    ConnectionSnapshot.new(
      connection_target(state),
      state.credential_readiness,
      state.model_selection,
      state.provider,
      Connection.activity(state.connection),
      Connection.problem(state.connection)
    )
    |> ConnectionSnapshot.project_conversation(state.connection.conversation)
    |> ConnectionSnapshot.project_creation_time(state.created_at)
    |> ConnectionSnapshot.project_draft_persistence(Persistence.enabled?(state.persistence))
    |> ConnectionSnapshot.project_queued_selection(state.queued_model_selection)
  end

  @spec validate_connection_target(state(), ConnectionTarget.t()) :: :ok | {:error, :stale_target}
  defp validate_connection_target(state, target) do
    case connection_target(state) do
      ^target -> :ok
      _current -> {:error, :stale_target}
    end
  end

  @spec admit_connection_method(state(), term()) ::
          {:ok, reference() | nil} | {:error, :unsupported_method | :stale_gateway}
  defp admit_connection_method(_state, {:api_key, provider}) when is_binary(provider) do
    case Credentials.env_var_for(provider) do
      env_var when is_binary(env_var) -> {:ok, nil}
      nil -> {:error, :unsupported_method}
    end
  end

  defp admit_connection_method(
         %{provider: %{module: MingaAgent.Providers.Native}} = state,
         {:gateway_token, %ModelGateway{} = gateway}
       ),
       do: ModelGateway.registration(gateway, route_registry(state))

  defp admit_connection_method(_state, method) when method in [:oauth_browser, :oauth_manual],
    do: {:ok, nil}

  defp admit_connection_method(_state, _method), do: {:error, :unsupported_method}

  @spec begin_connection_workflow(
          state(),
          ConnectionTarget.t(),
          Connection.method(),
          pid(),
          {pid(), term()} | nil
        ) ::
          {:reply, term(), state()}
  defp begin_connection_workflow(state, target, method, owner, notify) do
    with :ok <- validate_connection_target(state, target),
         :ok <- validate_connection_owner(state, owner),
         :ok <- validate_connection_notice(state, owner, notify),
         {:ok, registration} <- admit_connection_method(state, method) do
      retire_connection_dependencies(state.connection, :cancel)

      retired =
        case Connection.cancel(state.connection) do
          {:cancelled, cancelled} -> cancelled
          {:error, _not_pending} -> state.connection
        end

      owner_ref = Process.monitor(owner)

      {:ok, connection, ref} =
        Connection.begin(retired, target, method, {owner, owner_ref}, notify, registration)

      state = publish_connection(%{state | connection: connection})
      notify_connection_input(notify, target, ref, method)
      {:reply, {:ok, ref}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @spec validate_connection_notice(state(), pid(), Connection.notification()) ::
          :ok | {:error, :not_driver}
  defp validate_connection_notice(state, owner, nil) do
    case SubscriberLifecycle.driver(state.subscriber_lifecycle) do
      ^owner -> :ok
      _not_owner -> {:error, :not_driver}
    end
  end

  defp validate_connection_notice(state, _owner, {subscriber, _correlation}) do
    case SubscriberLifecycle.role(state.subscriber_lifecycle, subscriber) do
      :driver when node(subscriber) == node() -> :ok
      _not_driver -> {:error, :not_driver}
    end
  end

  @spec notify_connection_input(
          {pid(), term()} | nil,
          ConnectionTarget.t(),
          reference(),
          Connection.method()
        ) :: :ok
  defp notify_connection_input(nil, _target, _ref, _method), do: :ok

  defp notify_connection_input({subscriber, correlation}, target, ref, method) do
    send(
      subscriber,
      {:agent_event, self(), {:connection_input_requested, correlation, target, ref, method}}
    )

    :ok
  end

  @spec validate_connection_owner(state(), pid()) :: :ok | {:error, :not_driver}
  defp validate_connection_owner(state, owner) when node(owner) == node() do
    case SubscriberLifecycle.driver(state.subscriber_lifecycle) do
      driver when is_pid(driver) ->
        if SubscriberLifecycle.role(state.subscriber_lifecycle, owner) == :viewer do
          {:error, :not_driver}
        else
          :ok
        end

      nil ->
        {:error, :not_driver}
    end
  end

  defp validate_connection_owner(_state, _owner), do: {:error, :not_driver}

  @spec authorize_connection_actor(state(), pid(), :owner | :writer) :: :ok | {:error, atom()}
  defp authorize_connection_actor(state, caller, role) do
    {_ref, _target, _method, {{owner, _}, notify}, worker} = Connection.pending(state.connection)

    with :ok <- validate_connection_owner(state, owner),
         :ok <- validate_connection_notice(state, owner, notify) do
      case {role, worker} do
        {:owner, _worker} when caller == owner -> :ok
        {:writer, {^caller, _monitor}} -> :ok
        _unassigned -> {:error, :not_connection_actor}
      end
    end
  end

  @spec register_connection_worker_workflow(
          state(),
          ConnectionTarget.t(),
          reference(),
          pid(),
          pid()
        ) ::
          {:reply, term(), state()}
  defp register_connection_worker_workflow(state, target, ref, worker, caller) do
    with :ok <- Connection.authorize(state.connection, target, ref, connection_target(state)),
         :ok <- authorize_connection_actor(state, caller, :owner),
         :ok <- validate_local_connection_worker(worker),
         :ok <- validate_pending_connection_gateway(state) do
      register_connection_worker_monitor(state, worker)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @spec validate_local_connection_worker(pid()) :: :ok | {:error, :not_connection_actor}
  defp validate_local_connection_worker(worker) when node(worker) == node(), do: :ok
  defp validate_local_connection_worker(_worker), do: {:error, :not_connection_actor}

  @spec validate_pending_connection_gateway(state()) :: :ok | {:error, :stale_gateway}
  defp validate_pending_connection_gateway(state) do
    case Connection.pending(state.connection) do
      {_ref, _target, {:gateway_token, gateway}, _owner, _worker} ->
        registration = Connection.gateway_registration(state.connection)

        case ModelGateway.registration(gateway, route_registry(state)) do
          {:ok, ^registration} -> :ok
          _changed -> {:error, :stale_gateway}
        end

      _other ->
        :ok
    end
  end

  @spec register_connection_worker_monitor(state(), pid()) :: {:reply, term(), state()}
  defp register_connection_worker_monitor(state, worker) do
    monitor = Process.monitor(worker)

    case Connection.register_worker(state.connection, {worker, monitor}) do
      {:ok, connection} ->
        {:reply, :ok, %{state | connection: connection}}

      {:error, reason} ->
        Process.demonitor(monitor, [:flush])
        {:reply, {:error, reason}, state}
    end
  end

  @spec cancel_connection_workflow(state(), ConnectionTarget.t(), reference(), pid()) ::
          {:reply, term(), state()}
  defp cancel_connection_workflow(state, target, ref, caller) do
    with :ok <- Connection.authorize(state.connection, target, ref, connection_target(state)),
         :ok <- authorize_connection_actor(state, caller, :owner),
         {:cancelled, connection} <- Connection.cancel(state.connection) do
      retire_connection_dependencies(state.connection, :cancel)
      {:reply, :ok, publish_connection(%{state | connection: connection})}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @spec commit_api_key_workflow(
          state(),
          ConnectionTarget.t(),
          reference(),
          String.t(),
          Secret.t(),
          pid()
        ) ::
          {:reply, term(), state()}
  defp commit_api_key_workflow(state, target, ref, provider, secret, caller) do
    with :ok <- Connection.authorize(state.connection, target, ref, connection_target(state)),
         :ok <- authorize_connection_actor(state, caller, :writer),
         :ok <- Connection.match_method(state.connection, {:api_key, provider}) do
      result = Secret.write_api_key(secret, provider, connection_credential_opts(state))
      commit_connection_writer(state, ref, caller, {:api_key, provider}, result)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @spec commit_gateway_token_workflow(
          state(),
          ConnectionTarget.t(),
          reference(),
          ModelGateway.t(),
          [String.t()],
          Secret.t(),
          pid()
        ) :: {:reply, term(), state()}
  defp commit_gateway_token_workflow(state, target, ref, gateway, ids, secret, caller) do
    method = {:gateway_token, gateway}

    with :ok <- Connection.authorize(state.connection, target, ref, connection_target(state)),
         :ok <- authorize_connection_actor(state, caller, :writer),
         :ok <- Connection.match_method(state.connection, method) do
      result =
        Secret.install_gateway(
          secret,
          gateway,
          ids,
          connection_credential_opts(state),
          route_registry(state),
          Connection.gateway_registration(state.connection)
        )

      commit_connection_writer(state, ref, caller, method, result)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @spec commit_oauth_workflow(state(), ConnectionTarget.t(), reference(), Secret.t(), pid()) ::
          {:reply, term(), state()}
  defp commit_oauth_workflow(state, target, ref, secret, caller) do
    with :ok <- Connection.authorize(state.connection, target, ref, connection_target(state)),
         :ok <- authorize_connection_actor(state, caller, :writer),
         :ok <- Connection.match_method(state.connection, :oauth) do
      result =
        Secret.write_oauth(secret, connection_oauth_path(state), connection_oauth_account(state))

      commit_connection_writer(state, ref, caller, :oauth, result)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @spec connection_oauth_account(state()) :: String.t() | nil
  defp connection_oauth_account(%{
         model_selection: %ModelSelection{
           credential: %MingaAgent.ModelSelection.Credential.OAuth{account_id: account}
         }
       }),
       do: account

  defp connection_oauth_account(_state), do: nil

  @spec connection_oauth_path(state()) :: String.t()
  defp connection_oauth_path(%{
         model_selection: %ModelSelection{
           credential: %MingaAgent.ModelSelection.Credential.OAuth{oauth_path: path}
         }
       })
       when is_binary(path),
       do: path

  defp connection_oauth_path(state) do
    state
    |> connection_credential_opts()
    |> Keyword.get_lazy(:oauth_path, &Credentials.oauth_path/0)
  end

  @spec connection_credential_opts(state()) :: keyword()
  defp connection_credential_opts(state),
    do: Keyword.get(state.provider.opts, :credential_opts, [])

  @spec commit_connection_writer(
          state(),
          reference(),
          pid(),
          Connection.method() | :oauth,
          :ok | {:error, atom()}
        ) :: {:reply, term(), state()}
  defp commit_connection_writer(state, ref, writer, method, :ok) do
    {_ref, _target, admitted_method, {_owner, notify}, _worker} =
      Connection.pending(state.connection)

    case Connection.committed(
           state.connection,
           connection_target(state),
           ref,
           writer,
           method,
           :ok
         ) do
      {:committed, connection} ->
        retire_connection_dependencies(state.connection, :committed)

        {state, _readiness_result} =
          %{state | connection: connection}
          |> refresh_credentials_state_result()

        state = publish_connection(state)
        snapshot = connection_snapshot(state)
        notify_connection_saved(admitted_method, notify, snapshot.target, ref)
        {:reply, {:ok, snapshot}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp commit_connection_writer(state, _ref, _writer, _method, {:error, reason}),
    do: fail_connection_writer(state, reason)

  @spec fail_connection_writer(state(), atom()) :: {:reply, {:error, atom()}, state()}
  defp fail_connection_writer(state, reason) do
    {ref, target, method, {_owner, notify}, _worker} = Connection.pending(state.connection)

    if method in [:oauth_browser, :oauth_manual],
      do: notify_oauth_failure(notify, target, ref, reason)

    retire_connection_dependencies(state.connection, :cancel)
    {:failed, connection} = Connection.failed(state.connection)
    {:reply, {:error, reason}, publish_connection(%{state | connection: connection})}
  end

  @spec fail_oauth_workflow(state(), ConnectionTarget.t(), reference(), atom(), pid()) :: state()
  defp fail_oauth_workflow(state, target, ref, reason, caller) do
    with :ok <- Connection.authorize(state.connection, target, ref, connection_target(state)),
         :ok <- Connection.match_method(state.connection, :oauth),
         true <-
           authorize_connection_actor(state, caller, :writer) == :ok or
             authorize_connection_actor(state, caller, :owner) == :ok do
      {:reply, {:error, ^reason}, state} = fail_connection_writer(state, reason)
      state
    else
      _refused -> state
    end
  end

  @spec notify_oauth_failure(Connection.notification(), ConnectionTarget.t(), reference(), atom()) ::
          :ok
  defp notify_oauth_failure(nil, _target, _ref, _reason), do: :ok

  defp notify_oauth_failure({subscriber, correlation}, target, ref, reason) do
    send(
      subscriber,
      {:agent_event, self(), {:oauth_acquisition_failed, correlation, target, ref, reason}}
    )

    :ok
  end

  @spec notify_connection_saved(
          Connection.method(),
          Connection.notification(),
          ConnectionTarget.t(),
          reference()
        ) :: :ok
  defp notify_connection_saved(_method, nil, _target, _ref), do: :ok

  defp notify_connection_saved(method, {subscriber, correlation}, target, ref) do
    event =
      case method do
        {:api_key, _} -> :connection_api_key_saved
        {:gateway_token, _} -> :connection_gateway_saved
        oauth when oauth in [:oauth_browser, :oauth_manual] -> :connection_oauth_saved
      end

    send(
      subscriber,
      {:agent_event, self(), {event, correlation, target, ref}}
    )

    :ok
  end

  @spec retry_connection_workflow(state(), ConnectionTarget.t()) :: {:reply, term(), state()}
  defp retry_connection_workflow(state, target) do
    case validate_connection_target(state, target) do
      :ok -> restart_provider_workflow(state)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @spec restart_provider_workflow(state()) :: {:reply, term(), state()}
  defp restart_provider_workflow(%{session_id: id, provider_turn_fence: {id, _}} = state),
    do: {:reply, {:error, @unconfirmed_provider_turn}, state}

  defp restart_provider_workflow(state) do
    {lifecycle, retry_timer} = reset_retry_for_restart(state.provider)
    cancel_provider_timer(retry_timer)
    connection = Connection.provider_recovered(state.connection)

    {state, result} =
      %{state | provider: lifecycle, connection: connection}
      |> retry_model_discovery()
      |> refresh_credentials_state_result()

    state = publish_connection(state)

    case {ProviderLifecycle.pid(state.provider), result} do
      {provider, :ok} when is_pid(provider) ->
        {:reply, :ok, state}

      {_provider, :ok} when state.credentials_configured == false ->
        {:reply, {:error, :credentials_not_configured}, state}

      {_provider, :ok} ->
        {:reply, {:error, :provider_not_ready}, state}

      {_provider, {:error, reason}} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec reset_retry_for_restart(ProviderLifecycle.t()) ::
          {ProviderLifecycle.t(), ProviderLifecycle.retry_timer() | reference() | nil}
  defp reset_retry_for_restart(
         %ProviderLifecycle{phase: {:running, pid, _mon, _lease, _retry}, generation: gen} =
           lifecycle
       ) do
    {:reset, updated, health_timer} = ProviderLifecycle.reset_retry(lifecycle, {pid, gen})
    {updated, health_timer}
  end

  defp reset_retry_for_restart(lifecycle) do
    case ProviderLifecycle.reset_retry(lifecycle) do
      {:reset, updated, timer} -> {updated, timer}
      {:stale, unchanged} -> {unchanged, nil}
    end
  end

  @spec retire_connection_dependencies(Connection.t(), :cancel | :committed) :: :ok
  defp retire_connection_dependencies(connection, disposition) do
    case Connection.pending(connection) do
      {ref, target, method, {{owner, owner_monitor}, _notify}, worker} ->
        if disposition == :cancel and method in [:oauth_browser, :oauth_manual] do
          MingaAgent.OAuth.PendingFlow.cancel_operation(ref, {target.session_id, owner})
        end

        Process.demonitor(owner_monitor, [:flush])
        retire_connection_worker(worker, ref, disposition)

      nil ->
        :ok
    end
  end

  @spec cancel_connection_for_owner(state(), pid()) :: state()
  defp cancel_connection_for_owner(state, owner) do
    case Connection.pending(state.connection) do
      {_ref, _target, _method, {{pid, _monitor}, notify}, _worker}
      when pid == owner or elem(notify, 0) == owner ->
        {:cancelled, connection} = Connection.cancel(state.connection)
        retire_connection_dependencies(state.connection, :cancel)
        publish_connection(%{state | connection: connection})

      _unrelated_or_retired ->
        state
    end
  end

  @spec retire_connection_worker(Connection.dependency() | nil, reference(), :cancel | :committed) ::
          :ok
  defp retire_connection_worker({worker, monitor}, ref, :cancel) do
    send(worker, {:connection_cancelled, ref})
    Process.demonitor(monitor, [:flush])
    :ok
  end

  defp retire_connection_worker({_worker, monitor}, _ref, :committed) do
    Process.demonitor(monitor, [:flush])
    :ok
  end

  defp retire_connection_worker(nil, _ref, _disposition), do: :ok

  @spec connection_dependency_down(state(), pid(), reference(), term()) :: state()
  defp connection_dependency_down(state, pid, monitor, reason) do
    case Connection.dependency_down(state.connection, {pid, monitor}) do
      {:cancelled, connection} ->
        retire_connection_dependencies(state.connection, :cancel)
        publish_connection(%{state | connection: connection})

      :unrelated ->
        handle_subscriber_down(state, pid, monitor, reason)
    end
  end

  @spec set_model_workflow(state(), ModelResolver.intent(), pid()) :: {:reply, term(), state()}
  defp set_model_workflow(
         %{provider: %{module: MingaAgent.Providers.Native}} = state,
         intent,
         caller
       ) do
    if blocked_effect_state?(state) do
      {:reply, {:error, :effect_reconciliation_required}, state}
    else
      resolve_native_model_choice(state, intent, caller)
    end
  end

  defp set_model_workflow(%{provider: provider} = state, intent, caller)
       when is_registered_external_provider(provider) do
    case model_change_allowed(state) do
      :ok ->
        resolve_and_apply_model_choice(state, intent, caller)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp set_model_workflow(state, _intent, _caller) do
    if blocked_effect_state?(state) do
      {:reply, {:error, :effect_reconciliation_required}, state}
    else
      {:reply, {:error, "Model switching requires the Native provider."}, state}
    end
  end

  @spec resolve_native_model_choice(state(), ModelResolver.intent(), pid()) ::
          {:reply, term(), state()}
  defp resolve_native_model_choice(state, intent, caller) do
    opts = model_resolution_opts(state, require_apple_ready: false)

    case resolve_model_choice(intent, opts) do
      {:ok, %ModelSelection{route: %{request_provider: :apple}}} ->
        stage_apple_model_selection(state, intent, caller, opts)

      {:ok, selection} ->
        apply_model_choice(state, selection)

      {:error, reason} ->
        {:reply, {:error, ModelResolver.message(reason)}, state}
    end
  end

  @spec resolve_and_apply_model_choice(state(), ModelResolver.intent(), pid()) ::
          {:reply, term(), state()}
  defp resolve_and_apply_model_choice(state, intent, caller) do
    opts = model_resolution_opts(state, require_apple_ready: false)

    case resolve_model_choice(intent, opts) do
      {:ok, %ModelSelection{route: %{request_provider: :apple}}} ->
        stage_apple_model_selection(state, intent, caller, opts)

      {:ok, selection} ->
        switch_to_native_model(state, selection)

      {:error, reason} ->
        try_external_provider_set_model(state, intent, reason)
    end
  end

  @spec set_provider_workflow(state(), String.t(), keyword()) ::
          {:reply, :ok | {:error, term()}, state()}
  defp set_provider_workflow(state, provider_id, opts) do
    with :ok <- model_change_allowed(state),
         {:ok, entry} <- fetch_switchable_provider(state.provider_registry, provider_id) do
      switch_to_external_provider(state, entry, Keyword.get(opts, :model))
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @spec fetch_switchable_provider(GenServer.server(), String.t()) ::
          {:ok, ProviderRegistry.Entry.t()} | {:error, String.t()}
  defp fetch_switchable_provider(_registry, "native"),
    do: {:error, "Use /model to choose a native model."}

  defp fetch_switchable_provider(registry, provider_id) do
    case ProviderRegistry.lookup(registry, provider_id) do
      {:ok,
       %ProviderRegistry.Entry{
         status: %ProviderStatus{availability: {:unavailable, _, remedy}}
       }} ->
        {:error, remedy}

      {:ok, %ProviderRegistry.Entry{} = entry} ->
        {:ok, entry}

      {:error, :disabled} ->
        {:error, "Agent provider #{provider_id} is disabled."}

      {:error, :not_found} ->
        {:error, "Agent provider #{provider_id} is no longer available. Reopen /model."}
    end
  catch
    :exit, _reason -> {:error, "Agent provider registry is unavailable."}
  end

  @spec switch_to_external_provider(state(), ProviderRegistry.Entry.t(), String.t() | nil) ::
          {:reply, :ok | {:error, term()}, state()}
  defp switch_to_external_provider(
         %{provider: %ProviderLifecycle{id: id} = current} = state,
         %ProviderRegistry.Entry{spec: %{id: id}} = entry,
         model_id
       )
       when is_registered_external_provider(current) and
              not ProviderLifecycle.is_detached(current) do
    if is_nil(model_id) or model_id == current.model_name do
      {:reply, :ok, state}
    else
      {reported, resolved_id, suffix_level} = resolve_reported(entry, model_id)
      switch_external_provider_model(state, current, resolved_id, reported, suffix_level)
    end
  end

  defp switch_to_external_provider(state, %ProviderRegistry.Entry{spec: spec} = entry, model_id) do
    previous_provider = state.provider
    {reported, model_id, suffix_level} = resolve_reported(entry, model_id)
    model_name = model_id || spec.display_name

    {label, levels, level} =
      external_model(reported, suffix_level || current_thinking_level(state))

    provider_opts =
      state
      |> external_provider_opts(model_id)
      |> put_external_thinking_level(level)

    next_lifecycle =
      ProviderLifecycle.new(
        module: spec.module,
        id: spec.id,
        source: spec.source,
        registered_external?: spec.module != MingaAgent.Providers.Native,
        provider_opts: provider_opts,
        capabilities: spec.capabilities,
        model_name: model_name,
        model_label: label,
        thinking_levels: levels,
        provider_name: spec.display_name,
        lease: nil,
        restart: Map.to_list(previous_provider.restart_policy)
      )

    staged =
      %{
        state
        | provider: next_lifecycle,
          model_selection: nil,
          unresolved_route: nil,
          validate_initial_external_model?: false,
          initial_resolution_problem?: false
      }
      |> install_credential_readiness(:configured)

    case start_loaded_provider(staged) do
      {:ok, started} ->
        stop_detached_or_running_provider(previous_provider)
        ModelDiscovery.selection_changed(self(), nil)

        committed =
          started
          |> Map.put(:route_rollback_failure, nil)
          |> retain_resolution_problem(nil)
          |> invalidate_connection(:selection)
          |> finish_provider_attachment()
          |> append_system_message("Switched agent provider to #{spec.display_name}.", :info)
          |> broadcast_credential_readiness()
          |> notify_messages_changed()

        {:reply, :ok, committed}

      {:error, reason} ->
        {:reply, {:error, "Could not start #{spec.display_name}: #{inspect(reason)}"}, state}
    end
  end

  # The provider takes the model first, then the level Minga chose for it, so a provider that names
  # each model and level pair as its own model (as Antigravity does) ends on the pair Minga shows.
  @spec switch_external_provider_model(
          state(),
          ProviderLifecycle.t(),
          String.t(),
          ProviderRegistry.model_entry() | nil,
          String.t() | nil
        ) :: {:reply, :ok | {:error, term()}, state()}
  defp switch_external_provider_model(state, current, model_id, reported, suffix_level \\ nil) do
    pid = ProviderLifecycle.pid(current)

    {label, levels, level} =
      external_model(reported, suffix_level || current_thinking_level(state))

    case dispatch_optional(current.module, :set_model, [pid, model_id]) do
      :ok ->
        updated_opts = Keyword.put(current.opts, :model, model_id)

        updated_provider =
          current
          |> ProviderLifecycle.replace(model_id, current.provider_name, updated_opts)
          |> ProviderLifecycle.describe_model(label, levels)
          |> ProviderLifecycle.queue_thinking_level(nil)

        committed =
          %{state | provider: updated_provider}
          |> push_switched_thinking_level(level)
          |> invalidate_connection(:selection)
          |> publish_connection()
          |> schedule_save()

        {:reply, :ok, committed}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # A model with levels starts on the one Minga chose. A provider that refuses it keeps its own,
  # which Minga cannot name, so the header shows none rather than a wrong one.
  @spec push_switched_thinking_level(state(), String.t() | nil) :: state()
  defp push_switched_thinking_level(%{provider: provider} = state, nil),
    do: %{state | provider: ProviderLifecycle.put_thinking_level(provider, nil)}

  defp push_switched_thinking_level(%{provider: provider} = state, level) do
    case dispatch_optional(provider.module, :set_thinking_level, [
           ProviderLifecycle.pid(provider),
           level
         ]) do
      :ok ->
        %{state | provider: ProviderLifecycle.put_thinking_level(provider, level)}

      {:error, reason} ->
        %{state | provider: ProviderLifecycle.put_thinking_level(provider, nil)}
        |> append_system_message(
          "Could not set thinking to #{level}: #{Redaction.format_error(reason)}",
          :error
        )
        |> notify_messages_changed()
    end
  end

  # A level picked for an extension model that reports levels. Like a native thinking change, one
  # picked while a turn runs waits for the next model request: the header keeps the level in use and
  # names the waiting one, and the provider is told when that request starts (`apply_queued_model/1`).
  @spec set_external_thinking_level(state(), String.t()) ::
          {:ok | :queued, state()} | {:error, term()}
  defp set_external_thinking_level(%{provider: provider} = state, level) do
    cond do
      blocked_effect_state?(state) ->
        {:error, :effect_reconciliation_required}

      level not in provider.thinking_levels ->
        {:error,
         "#{provider.model_label || provider.model_name} offers thinking " <>
           Enum.join(provider.thinking_levels, ", ")}

      not is_nil(compaction_blocker(state)) ->
        queued =
          %{state | provider: ProviderLifecycle.queue_thinking_level(provider, level)}
          |> append_system_message("Thinking level #{level} at the next model request.", :info)
          |> notify_messages_changed()
          |> publish_connection()

        {:queued, queued}

      true ->
        with {:ok, updated} <- send_external_thinking_level(state, level),
             do: {:ok, updated |> publish_connection() |> schedule_save()}
    end
  end

  @spec send_external_thinking_level(state(), String.t()) :: {:ok, state()} | {:error, term()}
  defp send_external_thinking_level(%{provider: provider} = state, level) do
    case dispatch_optional(provider.module, :set_thinking_level, [
           ProviderLifecycle.pid(provider),
           level
         ]) do
      :ok ->
        updated =
          provider
          |> ProviderLifecycle.put_thinking_level(level)
          |> ProviderLifecycle.queue_thinking_level(nil)

        {:ok, %{state | provider: updated}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Tells the provider a level picked during the turn that just ended, before the next request.
  @spec apply_queued_thinking_level(state()) :: state()
  defp apply_queued_thinking_level(
         %{provider: %ProviderLifecycle{queued_thinking_level: level} = provider} = state
       )
       when is_binary(level) and not ProviderLifecycle.is_detached(provider) do
    case send_external_thinking_level(state, level) do
      {:ok, updated} ->
        updated |> publish_connection() |> schedule_save()

      {:error, reason} ->
        %{state | provider: ProviderLifecycle.queue_thinking_level(provider, nil)}
        |> append_system_message(
          "Could not change thinking to #{level}: #{Redaction.format_error(reason)}",
          :error
        )
        |> notify_messages_changed()
        |> publish_connection()
    end
  end

  defp apply_queued_thinking_level(state), do: state

  # Models and capabilities reported after the conversation started, or after it was restored,
  # refresh the active external provider: its declared capabilities, model name, levels, and the
  # level it keeps. A saved id that names a model and level (`gemini-4-carbon-high`) becomes the
  # model and that level.
  @spec refresh_external_model(state()) :: state()
  defp refresh_external_model(
         %{model_selection: nil, provider: %ProviderLifecycle{id: id} = provider} = state
       )
       when id != "native" do
    case ProviderRegistry.lookup(state.provider_registry, id) do
      {:ok, %ProviderRegistry.Entry{spec: spec} = entry} ->
        capabilities_changed? = spec.capabilities != provider.capabilities
        provider = ProviderLifecycle.put_capabilities(provider, spec.capabilities)
        state = %{state | provider: provider}

        refresh_external_model_entry(state, entry, capabilities_changed?)

      _other ->
        state
    end
  catch
    :exit, _reason -> state
  end

  defp refresh_external_model(state), do: state

  @spec refresh_external_model_entry(state(), ProviderRegistry.Entry.t(), boolean()) :: state()
  defp refresh_external_model_entry(
         %{provider: provider} = state,
         entry,
         capabilities_changed?
       ) do
    with explicit_model when is_binary(explicit_model) and explicit_model != "" <-
           Keyword.get(provider.opts, :model),
         {%{} = reported, model_id, suffix_level} <- resolve_reported(entry, explicit_model),
         {label, levels, level} =
           external_model(reported, suffix_level || ProviderLifecycle.thinking_level(provider)),
         false <-
           label == provider.model_label and levels == provider.thinking_levels and
             model_id == provider.model_name do
      previous_level = ProviderLifecycle.thinking_level(provider)
      opts = Keyword.put(provider.opts, :model, model_id)

      described =
        provider
        |> ProviderLifecycle.replace(model_id, provider.provider_name, opts)
        |> ProviderLifecycle.describe_model(label, levels)

      state = %{state | provider: described}

      state =
        if level != previous_level and not ProviderLifecycle.is_detached(described),
          do: push_switched_thinking_level(state, level),
          else: %{state | provider: ProviderLifecycle.put_thinking_level(described, level)}

      state |> publish_connection() |> schedule_save()
    else
      _unchanged ->
        if capabilities_changed?, do: publish_connection(state), else: state
    end
  end

  # Cycling starts from the level the next request will use, so a queued pick is not skipped.
  @spec next_external_thinking_level(ProviderLifecycle.t()) :: String.t()
  defp next_external_thinking_level(%ProviderLifecycle{thinking_levels: levels} = provider) do
    current = provider.queued_thinking_level || ProviderLifecycle.thinking_level(provider)

    case Enum.find_index(levels, &(&1 == current)) do
      nil -> hd(levels)
      index -> Enum.at(levels, rem(index + 1, length(levels)))
    end
  end

  @spec registered_model(state(), String.t()) :: ProviderRegistry.model_entry() | nil
  defp registered_model(state, model_id) do
    case ProviderRegistry.lookup(state.provider_registry, state.provider.id) do
      {:ok, %ProviderRegistry.Entry{} = entry} -> entry |> resolve_reported(model_id) |> elem(0)
      {:error, _reason} -> nil
    end
  catch
    :exit, _reason -> nil
  end

  # The reported model a model id names, the id to run it by, and the level the id names. An id
  # the extension reported is itself. An id saved before the extension reported levels, such as
  # `gemini-4-carbon-high`, names a reported model and one of its levels joined by `-`.
  @spec resolve_reported(ProviderRegistry.Entry.t(), String.t() | nil) ::
          {ProviderRegistry.model_entry() | nil, String.t() | nil, String.t() | nil}
  defp resolve_reported(_entry, nil), do: {nil, nil, nil}

  defp resolve_reported(%ProviderRegistry.Entry{models: models}, model_id) do
    case Enum.find(models, &(&1.id == model_id)) do
      %{} = model ->
        {model, model_id, nil}

      nil ->
        Enum.find_value(models, {nil, model_id, nil}, &suffixed_level(&1, model_id))
    end
  end

  @spec suffixed_level(ProviderRegistry.model_entry(), String.t()) ::
          {ProviderRegistry.model_entry(), String.t(), String.t()} | nil
  defp suffixed_level(model, model_id) do
    case Enum.find(Map.get(model, :thinking_levels, []), &(model.id <> "-" <> &1 == model_id)) do
      nil -> nil
      level -> {model, model.id, level}
    end
  end

  # The name and levels an extension reported for a model, and the level it starts on: the one in
  # use when the model offers it (or the nearest it offers), otherwise the model's default.
  @spec external_model(ProviderRegistry.model_entry() | nil, String.t() | nil) ::
          {String.t() | nil, [String.t()], String.t() | nil}
  defp external_model(nil, _current), do: {nil, [], nil}

  defp external_model(%{name: name} = model, current) do
    case Map.get(model, :thinking_levels, []) do
      [] ->
        {name, [], nil}

      levels ->
        default = Map.get(model, :default_thinking_level)
        requested = if(current in [nil, "off", "none", "default"], do: default, else: current)
        {name, levels, ModelSwitch.thinking_level(levels, nil, nil, requested)}
    end
  end

  @spec current_thinking_level(state()) :: String.t() | nil
  defp current_thinking_level(%{model_selection: %ModelSelection{} = selection}),
    do: selection.policy.reasoning.effort

  defp current_thinking_level(%{provider: provider}),
    do: provider.queued_thinking_level || ProviderLifecycle.thinking_level(provider)

  @spec put_external_thinking_level(keyword(), String.t() | nil) :: keyword()
  defp put_external_thinking_level(opts, nil), do: opts
  defp put_external_thinking_level(opts, level), do: Keyword.put(opts, :thinking_level, level)

  @spec saved_provider_thinking_level(state()) :: String.t() | nil
  defp saved_provider_thinking_level(%{provider: %ProviderLifecycle{id: "native"}}), do: nil

  defp saved_provider_thinking_level(%{provider: provider}),
    do: ProviderLifecycle.thinking_level(provider)

  @spec switch_to_native_model(state(), ModelSelection.t()) ::
          {:reply, :ok | {:error, term()}, state()}
  defp switch_to_native_model(state, selection) do
    case ProviderRegistry.lookup(state.provider_registry, "native") do
      {:ok, %ProviderRegistry.Entry{spec: spec}} ->
        selection = with_switch_thinking_level(state, selection)
        previous_provider = state.provider

        native_opts =
          state.native_provider_opts
          |> Keyword.put(:subscriber, self())
          |> Keyword.put(:model_selection, selection)
          |> Keyword.put_new(:workdir, state.workdir)

        next_lifecycle =
          ProviderLifecycle.new(
            module: spec.module,
            id: spec.id,
            source: spec.source,
            provider_opts: native_opts,
            model_name: selection.route.model_id,
            provider_name: selection.route.model_provider,
            lease: nil,
            restart: Map.to_list(previous_provider.restart_policy)
          )

        staged =
          %{state | provider: next_lifecycle}
          |> install_model_selection(selection)
          |> install_credential_readiness(:configured)

        with {:ok, admission} <- route_admission(staged, selection),
             {:ok, started} <- start_loaded_provider(staged) do
          start_and_commit_native_model(state, started, previous_provider, selection, admission)
        else
          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      {:error, _reason} ->
        {:reply, {:error, "Native agent provider is unavailable."}, state}
    end
  catch
    :exit, _reason -> {:reply, {:error, "Agent provider registry is unavailable."}, state}
  end

  @spec start_and_commit_native_model(
          state(),
          state(),
          ProviderLifecycle.t(),
          ModelSelection.t(),
          route_admission()
        ) :: {:reply, :ok | {:error, term()}, state()}
  defp start_and_commit_native_model(state, started, previous_provider, selection, admission) do
    case commit_model_selection(started, state, selection, admission) do
      {:ok, committed} ->
        stop_detached_or_running_provider(previous_provider)
        remember_model_defaults(committed)

        committed =
          committed
          |> Map.put(:route_rollback_failure, nil)
          |> finish_provider_attachment()
          |> append_system_message("Switched agent provider to native.", :info)
          |> notify_messages_changed()

        {:reply, :ok, committed}

      {:error, reason} ->
        stop_provider_lifecycle(started)
        {:reply, {:error, reason}, state}
    end
  end

  @spec try_external_provider_set_model(state(), ModelResolver.intent(), term()) ::
          {:reply, :ok | {:error, term()}, state()}
  defp try_external_provider_set_model(state, intent, resolve_reason) do
    pid = ProviderLifecycle.pid(state.provider)

    cond do
      is_pid(pid) and function_exported?(state.provider.module, :set_model, 2) ->
        dispatch_external_set_model(state, pid, intent)

      not is_nil(state.route_rollback_failure) and is_binary(intent) and intent != "" ->
        restart_external_provider_for_model(state, intent, resolve_reason)

      true ->
        {:reply, {:error, ModelResolver.message(resolve_reason)}, state}
    end
  end

  @spec restart_external_provider_for_model(state(), String.t(), term()) ::
          {:reply, :ok | {:error, term()}, state()}
  defp restart_external_provider_for_model(state, model_id, resolve_reason) do
    case ProviderRegistry.lookup(state.provider_registry, state.provider.id) do
      {:ok, %ProviderRegistry.Entry{} = entry} ->
        switch_to_external_provider(state, entry, model_id)

      {:error, _reason} ->
        {:reply, {:error, ModelResolver.message(resolve_reason)}, state}
    end
  catch
    :exit, _reason -> {:reply, {:error, ModelResolver.message(resolve_reason)}, state}
  end

  @spec dispatch_external_set_model(state(), pid(), ModelResolver.intent()) ::
          {:reply, :ok | {:error, term()}, state()}
  defp dispatch_external_set_model(state, _pid, intent) when is_binary(intent) and intent != "",
    do:
      switch_external_provider_model(
        state,
        state.provider,
        intent,
        registered_model(state, intent)
      )

  defp dispatch_external_set_model(state, pid, intent) do
    case state.provider.module.set_model(pid, intent) do
      :ok ->
        model_name = external_model_name(intent, state.provider.model_name)
        updated_opts = Keyword.put(state.provider.opts, :model, model_name)

        updated_provider =
          ProviderLifecycle.replace(
            state.provider,
            model_name,
            state.provider.provider_name,
            updated_opts
          )

        committed =
          %{state | provider: updated_provider}
          |> invalidate_connection(:selection)
          |> publish_connection()
          |> schedule_save()

        {:reply, :ok, committed}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec external_model_name(ModelResolver.intent(), String.t()) :: String.t()
  defp external_model_name(model, _fallback) when is_binary(model) and model != "", do: model

  defp external_model_name(%{"model" => model}, _fallback) when is_binary(model) and model != "",
    do: model

  defp external_model_name(%{model: model}, _fallback) when is_binary(model) and model != "",
    do: model

  defp external_model_name(_intent, fallback), do: fallback

  @spec initial_native_provider_opts(module(), keyword(), keyword(), keyword()) :: keyword()
  defp initial_native_provider_opts(
         MingaAgent.Providers.Native,
         provider_opts,
         _opts,
         _native_dependencies
       ),
       do: provider_opts

  defp initial_native_provider_opts(_provider_module, _provider_opts, opts, native_dependencies),
    do: Keyword.merge(Keyword.get(opts, :provider_opts, []), native_dependencies)

  @spec handle_external_provider_unloaded(state()) :: state()
  defp handle_external_provider_unloaded(state) do
    provider_name = state.provider.provider_name
    was_active? = TurnExecution.active?(state.turn_execution)
    notice = "Agent provider #{provider_name} was unloaded. Choose another model with /model."

    state =
      state
      |> end_admission_without_provider()
      |> stop_provider_lifecycle()
      |> maybe_fail_unloaded_turn(was_active?, notice)
      |> recover_interrupted_request()
      |> install_credential_readiness(:unconfigured)
      |> invalidate_connection(:selection)
      |> append_system_message(notice, :info)
      |> broadcast_credential_readiness()
      |> publish_connection()

    ModelDiscovery.selection_changed(self(), nil)
    notify_messages_changed(state)
  end

  @spec maybe_fail_unloaded_turn(state(), boolean(), String.t()) :: state()
  defp maybe_fail_unloaded_turn(state, false, _notice), do: state

  defp maybe_fail_unloaded_turn(state, true, notice) do
    state
    |> mark_provider_failed(notice)
    |> broadcast({:error, notice})
  end

  @spec external_provider_opts(state(), String.t() | nil) :: keyword()
  defp external_provider_opts(state, model_id) do
    opts = [subscriber: self()]
    opts = if is_binary(state.workdir), do: Keyword.put(opts, :workdir, state.workdir), else: opts
    if is_binary(model_id), do: Keyword.put(opts, :model, model_id), else: opts
  end

  @spec stop_detached_or_running_provider(ProviderLifecycle.t()) :: :ok
  defp stop_detached_or_running_provider(provider) do
    _stopped = stop_provider_process(provider)
    :ok
  end

  @spec maybe_subscribe_provider_status(Minga.Events.registry()) :: :ok
  defp maybe_subscribe_provider_status(events_registry) do
    if is_atom(events_registry) and Process.whereis(events_registry) != nil do
      Minga.Events.subscribe(:agent_provider_status_changed, events_registry)
    end

    :ok
  end

  # Resident candidate metadata avoids a full catalog traversal for opaque picker IDs.
  # Restore still validates the exact current route and credential before activation.
  @spec resolve_model_choice(ModelResolver.intent(), keyword()) ::
          {:ok, ModelSelection.t()} | {:error, ModelResolver.resolution_error()}
  defp resolve_model_choice("ms2_" <> _rest = id, opts) do
    with {:ok, candidates, _, {_validity, _versions, _route_version}} <-
           cached_available_models(self()),
         %ModelCandidate{selection: selection} <-
           Enum.find(candidates, &(ModelSelection.id(&1.selection) == id)) do
      ModelResolver.restore(selection, opts)
    else
      _unavailable -> ModelResolver.resolve(id, opts)
    end
  end

  defp resolve_model_choice(intent, opts), do: ModelResolver.resolve(intent, opts)

  @spec stage_apple_model_selection(state(), ModelResolver.intent(), pid(), keyword()) ::
          {:reply, term(), state()}
  defp stage_apple_model_selection(state, intent, caller, opts) do
    ref = make_ref()
    probe_opts = Keyword.take(opts, [:apple_availability_fn])
    pending = {ref, caller, connection_target(state), intent}
    {:reply, {:check_apple, ref, node(), probe_opts}, %{state | apple_selection_probe: pending}}
  end

  @spec finish_apple_model_selection(
          state(),
          ModelResolver.intent(),
          ModelResolver.apple_availability()
        ) ::
          {:reply, term(), state()}
  defp finish_apple_model_selection(state, _intent, {:error, reason}) do
    {:reply, {:error, ModelResolver.apple_unavailable_message(reason)},
     invalidate_apple_model_discovery(state)}
  end

  defp finish_apple_model_selection(state, intent, {:ok, limit})
       when is_integer(limit) and limit > 0 do
    opts =
      model_resolution_opts(state,
        require_apple_ready: true,
        apple_selection_readiness: {:ok, limit}
      )

    case ModelResolver.resolve(intent, opts) do
      {:ok, %ModelSelection{route: %{request_provider: :apple}} = selection} ->
        apply_apple_model_choice(state, selection)

      {:error, reason} when is_atom(reason) ->
        {:reply, {:error, reason}, state}

      {:error, reason} ->
        {:reply, {:error, ModelResolver.message(reason)}, state}

      {:ok, _other} ->
        {:reply, {:error, :stale_target}, state}
    end
  end

  # A native session queues a switch made during a turn, as any model choice does (`switch_model/2`);
  # replacing a registered external provider waits for an idle session.
  @spec apply_apple_model_choice(state(), ModelSelection.t()) :: {:reply, term(), state()}
  defp apply_apple_model_choice(%{provider: provider} = state, selection)
       when is_registered_external_provider(provider) do
    case model_change_allowed(state) do
      :ok -> switch_to_native_model(state, selection)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp apply_apple_model_choice(state, selection), do: apply_model_choice(state, selection)

  @spec apply_model_choice(state(), ModelSelection.t()) ::
          {:reply, :ok | {:error, term()}, state()}
  defp apply_model_choice(state, selection) do
    case switch_model(state, selection) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  # The one path for every model change: /model, the picker, a connection target and cycling.
  # As pi's `setModel` does, it refuses a model without usable credentials, starts the model at
  # its own thinking level, records the change with the session, and remembers the model for new
  # conversations. A switch is accepted at any time and takes effect at the next model request:
  # while a turn runs, the request in flight finishes on the model it started with and the switch
  # waits for the request to end (`apply_queued_model/1`).
  @spec switch_model(state(), ModelSelection.t()) :: {:ok, state()} | {:error, term()}
  defp switch_model(state, %ModelSelection{} = selection) do
    if blocked_effect_state?(state) do
      {:error, :effect_reconciliation_required}
    else
      perform_model_switch(state, selection)
    end
  end

  @spec perform_model_switch(state(), ModelSelection.t()) :: {:ok, state()} | {:error, term()}
  defp perform_model_switch(state, selection) do
    case ModelResolver.credential_usable(selection, model_resolution_opts(state)) do
      :ok ->
        selection = with_switch_thinking_level(state, selection)

        if is_nil(compaction_blocker(state)),
          do: commit_model_switch(%{state | queued_model_selection: nil}, selection),
          else: {:ok, queue_model_switch(state, selection)}

      {:error, reason} ->
        {:error, ModelResolver.message(reason)}
    end
  end

  @spec commit_model_switch(state(), ModelSelection.t()) :: {:ok, state()} | {:error, term()}
  defp commit_model_switch(state, selection) do
    previous = state.model_selection

    with {:ok, switched} <- apply_resolved_model_selection(state, selection) do
      remember_default_model(switched)

      {:ok,
       switched
       |> clear_send_error_recovery()
       |> record_model_change(previous)
       |> broadcast_context_usage(switched.continuation.messages)}
    end
  end

  # pi changes the model the next request uses, even mid-task. Here a turn's request owns its
  # model, so the switch waits for that request to end: at the next tool round, the request yields
  # and the turn continues on the new model; otherwise it applies when the request finishes.
  @spec queue_model_switch(state(), ModelSelection.t()) :: state()
  defp queue_model_switch(state, selection),
    do:
      queue_model_change(
        state,
        selection,
        "Switching to #{selection.route.display_name} at the next model request."
      )

  # The selection the next model request uses: a queued change, otherwise the current one.
  @spec next_model_selection(state()) :: ModelSelection.t()
  defp next_model_selection(%{queued_model_selection: %ModelSelection{} = queued}), do: queued
  defp next_model_selection(%{model_selection: %ModelSelection{} = selection}), do: selection

  # A thinking level, like a model switch, is accepted at any time and takes effect at the next
  # model request. While a turn runs it waits with any queued switch (`apply_queued_model/1`), and
  # the picked level becomes the default for new conversations at once, as an immediate pick does.
  @spec change_thinking_level(state(), String.t()) :: {:ok | :queued, state()} | {:error, term()}
  defp change_thinking_level(state, level) do
    if blocked_effect_state?(state) do
      {:error, :effect_reconciliation_required}
    else
      apply_thinking_level_selection(state, level)
    end
  end

  @spec apply_thinking_level_selection(state(), String.t()) ::
          {:ok | :queued, state()} | {:error, term()}
  defp apply_thinking_level_selection(state, level) do
    with {:ok, selection} <- ModelSelection.with_reasoning(next_model_selection(state), level) do
      if is_nil(compaction_blocker(state)),
        do: apply_thinking_change(state, selection),
        else: {:queued, queue_thinking_change(state, selection)}
    end
  end

  @spec apply_thinking_change(state(), ModelSelection.t()) :: {:ok, state()} | {:error, term()}
  defp apply_thinking_change(%{queued_model_selection: nil} = state, selection) do
    with {:ok, updated} <- apply_resolved_model_selection(state, selection) do
      remember_model_defaults(updated)
      {:ok, updated}
    end
  end

  # A switch still queued while nothing blocks it applies now, with the new level.
  defp apply_thinking_change(state, selection) do
    with {:ok, updated} <-
           commit_model_switch(%{state | queued_model_selection: nil}, selection) do
      remember_model_defaults(updated)
      {:ok, updated}
    end
  end

  @spec queue_thinking_change(state(), ModelSelection.t()) :: state()
  defp queue_thinking_change(state, selection) do
    effort = selection.policy.reasoning.effort
    remember_thinking_default(state, selection)
    queue_model_change(state, selection, "Thinking level #{effort} at the next model request.")
  end

  @spec queue_model_change(state(), ModelSelection.t(), String.t()) :: state()
  defp queue_model_change(state, selection, message) do
    %{state | queued_model_selection: selection}
    |> append_system_message(message, :info)
    |> notify_messages_changed()
    |> publish_connection()
  end

  # Applies a switch that waited for a request to end. One still blocked keeps waiting; one the
  # new model cannot take is reported, and the conversation stays on the current model.
  @spec apply_queued_model(state()) :: state()
  defp apply_queued_model(%{queued_model_selection: nil} = state),
    do: apply_queued_thinking_level(state)

  defp apply_queued_model(%{queued_model_selection: selection} = state) do
    case commit_model_switch(%{state | queued_model_selection: nil}, selection) do
      {:ok, switched} ->
        switched

      {:error, reason}
      when reason in [:request_active, :effect_reconciliation_required, :dispatch_active] ->
        state

      {:error, reason} ->
        %{state | queued_model_selection: nil}
        |> append_system_message(
          "#{queued_change_failure(state.model_selection, selection)}: #{Redaction.format_error(reason)}",
          :error
        )
        |> notify_messages_changed()
        |> publish_connection()
    end
  end

  # A change that keeps the route only changes the thinking level, so it does not claim a model switch.
  @spec queued_change_failure(ModelSelection.t() | nil, ModelSelection.t()) :: String.t()
  defp queued_change_failure(
         %ModelSelection{route: route},
         %ModelSelection{route: route} = selection
       ),
       do: "Could not change thinking to #{selection.policy.reasoning.effort}"

  defp queued_change_failure(_current, selection),
    do: "Could not switch to #{selection.route.display_name}"

  # pi's `_getThinkingLevelForModelSwitch`: the model's own level, then the default, then the
  # level in use, limited to what the model supports. A level chosen with the model comes first.
  @spec with_switch_thinking_level(state(), ModelSelection.t()) :: ModelSelection.t()
  defp with_switch_thinking_level(state, %ModelSelection{} = selection) do
    options = state.tool_authority.options

    model_level =
      state.switch_level || AgentConfig.model_thinking_level(options, model_level_key(selection))

    # The level in use is the one the next request would use, so a queued pick carries over.
    current =
      case state.queued_model_selection do
        %ModelSelection{policy: %{reasoning: %{effort: effort}}} -> effort
        nil -> current_thinking_level(state)
      end

    level =
      ModelSwitch.thinking_level(
        selection.policy.reasoning.options,
        model_level,
        AgentConfig.configured_thinking_level(options),
        current
      )

    case level && ModelSelection.with_reasoning(selection, level) do
      {:ok, leveled} -> leveled
      _unchanged -> selection
    end
  end

  # The session's model-change entry, like pi's `model_change` entry. The session record also
  # saves the selection, so resuming the conversation restores it.
  @spec record_model_change(state(), ModelSelection.t() | nil) :: state()
  defp record_model_change(%{model_selection: selection} = state, selection), do: state

  defp record_model_change(%{model_selection: %ModelSelection{} = selection} = state, _previous) do
    _admission =
      record_critical_event(state, :model_changed, %{
        model_id: ModelSelection.id(selection),
        provider: selection.route.model_provider,
        model: selection.route.model_id,
        route: selection.route.execution.wire_protocol,
        thinking_level: selection.policy.reasoning.effort
      })

    state
  end

  defp record_model_change(state, _previous), do: state

  # A model switch makes the model the default for new conversations. The thinking default
  # changes only when the user picks a level, as pi's model persistence leaves it alone.
  @spec remember_default_model(state()) :: :ok
  defp remember_default_model(%{
         model_defaults: {options, writer},
         model_selection: %ModelSelection{} = selection
       }) do
    Minga.Config.Writer.persist_options(writer, options, %{
      agent_model: ModelResolver.default_reference(selection)
    })
  end

  defp remember_default_model(_state), do: :ok

  @spec remember_model_defaults(state()) :: :ok
  defp remember_model_defaults(%{
         model_defaults: {options, writer},
         model_selection: %ModelSelection{} = selection
       }) do
    Minga.Config.Writer.persist_options(writer, options, %{
      agent_model: ModelResolver.default_reference(selection),
      agent_thinking_level: selection.policy.reasoning.effort,
      agent_thinking_level_model_overrides: remembered_levels(options, selection)
    })
  end

  defp remember_model_defaults(_state), do: :ok

  @spec remember_thinking_default(state(), ModelSelection.t()) :: :ok
  defp remember_thinking_default(%{model_defaults: {options, writer}}, selection) do
    Minga.Config.Writer.persist_options(writer, options, %{
      agent_thinking_level: selection.policy.reasoning.effort,
      agent_thinking_level_model_overrides: remembered_levels(options, selection)
    })
  end

  defp remember_thinking_default(_state, _selection), do: :ok

  # A level you pick is remembered for its model, so switching back to the model starts at it.
  @spec remembered_levels(Options.server(), ModelSelection.t()) :: %{String.t() => String.t()}
  defp remembered_levels(options, %ModelSelection{} = selection) do
    options
    |> AgentConfig.thinking_level_overrides()
    |> Map.put(model_level_key(selection), selection.policy.reasoning.effort)
  end

  # The `"provider/model"` key `:agent_thinking_level_model_overrides` names a model by.
  @spec model_level_key(ModelSelection.t()) :: String.t()
  defp model_level_key(%ModelSelection{route: route}),
    do: "#{route.model_provider}/#{route.model_id}"

  @spec invalidate_connection(state(), :conversation | :selection) :: state()
  defp invalidate_connection(state, reason) do
    retire_connection_dependencies(state.connection, :cancel)

    connection =
      case reason do
        :conversation -> Connection.invalidate(state.connection)
        :selection -> Connection.selection_changed(state.connection)
      end

    %{state | connection: connection, apple_selection_probe: nil}
  end

  @spec commit_connection_selection(state(), state()) :: state()
  defp commit_connection_selection(state, previous) do
    state = retain_resolution_problem(state, nil)

    case {state.model_selection, state.provider.model_name} do
      {selection, model}
      when selection == previous.model_selection and
             model == previous.provider.model_name ->
        state

      _changed ->
        ModelDiscovery.selection_changed(self(), state.model_selection)
        invalidate_connection(state, :selection)
    end
  end

  @spec retain_resolution_problem(state(), ModelResolver.resolution_error() | nil) :: state()
  defp retain_resolution_problem(state, reason),
    do: %{state | connection: Connection.resolved(state.connection, reason)}

  @spec retain_connection_error(state(), Event.Error.t()) :: state()
  defp retain_connection_error(state, event),
    do: %{state | connection: Connection.provider_failed(state.connection, event.kind)}

  @spec mark_connection_provider_failed(state()) :: state()
  defp mark_connection_provider_failed(state),
    do: %{state | connection: Connection.provider_failed(state.connection, :provider_error)}

  @spec publish_connection(state()) :: state()
  defp publish_connection(
         %{
           connection: %Connection{
             epoch: epoch,
             published: %ConnectionSnapshot{
               target: %ConnectionTarget{epoch: epoch},
               model_selection: previous_selection
             }
           }
         } = state
       )
       when previous_selection != state.model_selection do
    # Provider preview/start work can emit existing turn events while a model
    # candidate is staged. Publish its connection only after the model commits
    # and advances the target epoch; rejected candidates never escape.
    state
  end

  defp publish_connection(state) do
    if connection_projection_current?(state, state.connection.published) do
      state
    else
      snapshot = connection_snapshot(state)

      Enum.each(SubscriberLifecycle.subscribers(state.subscriber_lifecycle), fn subscriber ->
        send(subscriber, {:agent_event, self(), {:connection_changed, snapshot}})
      end)

      %{state | connection: Connection.published(state.connection, snapshot)}
    end
  end

  @spec connection_projection_current?(state(), ConnectionSnapshot.t() | nil) :: boolean()
  defp connection_projection_current?(state, %ConnectionSnapshot{} = snapshot) do
    snapshot.target.session == self() and
      snapshot.target.session_id == state.session_id and
      snapshot.target.epoch == state.connection.epoch and
      snapshot.created_at == state.created_at and
      snapshot.model_selection == state.model_selection and
      snapshot.queued_model_selection == state.queued_model_selection and
      provider_projection_current?(state, snapshot) and
      snapshot.credential_readiness == state.credential_readiness and
      snapshot.operation == Connection.activity(state.connection) and
      snapshot.problem == Connection.problem(state.connection)
  end

  defp connection_projection_current?(_state, nil), do: false

  @spec provider_projection_current?(state(), ConnectionSnapshot.t()) :: boolean()
  defp provider_projection_current?(state, snapshot) do
    snapshot.provider_id == state.provider.id and
      snapshot.provider_display_name ==
        if(state.provider.id != "native", do: state.provider.provider_name, else: nil) and
      snapshot.provider_model_name ==
        if(state.provider.id != "native", do: state.provider.model_name, else: nil) and
      external_model_projection_current?(state.provider, snapshot) and
      snapshot.provider_phase == ProviderLifecycle.phase(state.provider)
  end

  @spec external_model_projection_current?(ProviderLifecycle.t(), ConnectionSnapshot.t()) ::
          boolean()
  defp external_model_projection_current?(%ProviderLifecycle{id: "native"}, _snapshot), do: true

  defp external_model_projection_current?(provider, snapshot) do
    snapshot.provider_model_label == provider.model_label and
      snapshot.provider_thinking_levels == provider.thinking_levels and
      snapshot.provider_queued_thinking_level == provider.queued_thinking_level and
      snapshot.provider_images? == ProviderLifecycle.images?(provider) and
      snapshot.provider_thinking_level ==
        if(provider.thinking_levels == [],
          do: nil,
          else: ProviderLifecycle.thinking_level(provider)
        )
  end

  # A child may settle before it has a session to attach, and a follow-up can change a previous outcome back to working.
  @spec publish_child_activity(state(), Children.t()) :: state()
  defp publish_child_activity(%{children: children} = state, children), do: state

  defp publish_child_activity(state, children) do
    previous = Children.activity(state.children)
    updated = %{state | children: children}

    case Children.activity(children) do
      ^previous -> updated
      activity -> broadcast(updated, {:child_activity, state.session_id, activity})
    end
  end

  # Announces each settled request to subscribers that need a distinct completion event.
  @spec announce_child_settled(state(), ChildRecord.t()) :: state()
  defp announce_child_settled(state, %ChildRecord{
         session_id: session_id,
         status: {:ended, outcome},
         output: text
       })
       when is_binary(session_id),
       do: broadcast(state, {:child_agent_settled, session_id, outcome, text})

  defp announce_child_settled(state, %ChildRecord{}), do: state

  @spec broadcast(state(), term()) :: state()
  defp broadcast(state, event) do
    state = publish_connection(state)
    record_broadcast_event(state, event)
    session_pid = self()
    activity = if event == :messages_changed, do: transcript_activity(state)

    Enum.each(SubscriberLifecycle.subscribers(state.subscriber_lifecycle), fn pid ->
      if activity, do: send(pid, {:agent_event, session_pid, activity})
      send(pid, {:agent_event, session_pid, event})
    end)

    state
  end

  @spec transcript_activity(state()) :: {:transcript_activity, String.t(), integer()}
  defp transcript_activity(state) do
    at = state.transcript |> Transcript.last_changed_at() |> DateTime.to_unix(:millisecond)
    {:transcript_activity, state.session_id, at}
  end

  @spec relay_resident_models([pid()]) :: :ok
  defp relay_resident_models([]), do: :ok

  defp relay_resident_models(subscribers) do
    case ModelDiscovery.remote_cached(self()) do
      {:ok, rows, _notice, revision} ->
        ids = Enum.map(rows, &ModelSelection.id(&1.selection))

        Enum.each(
          subscribers,
          &send(&1, {:agent_event, self(), {:model_discovery_updated, revision, ids}})
        )

      :unavailable ->
        :ok
    end
  end

  @spec notify_event_log_failure(state(), Failure.t()) :: :ok
  defp notify_event_log_failure(state, failure) do
    session_pid = self()

    Enum.each(SubscriberLifecycle.subscribers(state.subscriber_lifecycle), fn pid ->
      send(pid, {:agent_event, session_pid, failure})
    end)
  end

  @spec notify_retained_event_log_failure(pid(), event_log_failure() | nil) :: :ok
  defp notify_retained_event_log_failure(_pid, nil), do: :ok

  defp notify_retained_event_log_failure(pid, failure) do
    send(pid, {:agent_event, self(), Failure.retained(failure)})
    :ok
  end

  @spec maybe_mark_interrupted_work(state(), boolean()) :: :ok
  defp maybe_mark_interrupted_work(_state, false), do: :ok

  defp maybe_mark_interrupted_work(state, true) do
    Minga.Telemetry.span(
      [:minga, :agent, :mark_interrupted_work],
      %{session_id: state.session_id},
      fn ->
        mark_interrupted_work(state)
      end
    )
  end

  @spec mark_interrupted_work(state()) :: :ok
  defp mark_interrupted_work(state) do
    case EventLog.open_read_connection() do
      {:ok, db} ->
        try do
          case interruption_events(db, state.session_id) do
            {:ok, events} ->
              record_interrupted_work(state, events)

            {:error, reason} ->
              log_interrupted_work_failure(state.session_id, reason)
          end
        after
          MingaAgent.EventLog.Store.close(db)
        end

      {:error, :database_not_found} ->
        :ok

      {:error, reason} ->
        log_interrupted_work_failure(state.session_id, reason)
    end
  end

  @spec log_interrupted_work_failure(String.t(), term()) :: :ok
  defp log_interrupted_work_failure(session_id, reason) do
    Minga.Log.warning(
      :agent,
      "[Session] mark_interrupted_work failed for #{session_id}: #{inspect(reason)}"
    )
  end

  @spec interruption_events(EventLog.Store.db(), String.t(), non_neg_integer(), [
          EventLog.EventRecord.t()
        ]) ::
          {:ok, [EventLog.EventRecord.t()]} | {:error, term()}
  defp interruption_events(db, session_id, last_seen_event_id \\ 0, acc \\ []) do
    with {:ok, events} <-
           EventLog.Store.interruption_events_after(db, session_id, last_seen_event_id, 1000) do
      case events do
        [] ->
          {:ok, Enum.reverse(acc)}

        _ ->
          interruption_events(
            db,
            session_id,
            Enum.at(events, -1).id,
            Enum.reverse(events) ++ acc
          )
      end
    end
  end

  @spec record_interrupted_work(state(), [EventLog.EventRecord.t()]) :: :ok
  defp record_interrupted_work(state, events) do
    tool_ids = open_tool_call_ids(events)
    approval_ids = open_approval_ids(events)

    Enum.each(tool_ids, fn tool_call_id ->
      record_critical_event(state, :tool_call_interrupted, %{tool_call_id: tool_call_id})
    end)

    Enum.each(approval_ids, fn approval_id ->
      record_critical_event(state, :approval_interrupted, %{
        approval_id: approval_id,
        tool_call_id: approval_id
      })
    end)
  end

  @spec open_tool_call_ids([EventLog.EventRecord.t()]) :: [String.t()]
  defp open_tool_call_ids(events) do
    started = ids_for(events, :tool_call_started, "tool_call_id")

    closed =
      ids_for(events, :tool_call_finished, "tool_call_id") ++
        ids_for(events, :tool_call_interrupted, "tool_call_id")

    started -- closed
  end

  @spec open_approval_ids([EventLog.EventRecord.t()]) :: [String.t()]
  defp open_approval_ids(events) do
    requested = ids_for(events, :approval_requested, "approval_id")

    closed =
      ids_for(events, :approval_resolved, "approval_id") ++
        ids_for(events, :approval_interrupted, "approval_id")

    requested -- closed
  end

  @spec ids_for([EventLog.EventRecord.t()], EventLog.EventRecord.event_type(), String.t()) :: [
          String.t()
        ]
  defp ids_for(events, event_type, key) do
    events
    |> Enum.filter(&(&1.event_type == event_type))
    |> Enum.map(&Map.get(&1.payload, key))
    |> Enum.filter(&is_binary/1)
  end

  @spec record_broadcast_event(state(), term()) ::
          EventLog.admission_result() | EventLog.best_effort_admission_result() | :ok
  defp record_broadcast_event(state, event) do
    case event_log_entry(event) do
      {event_type, payload} ->
        record_event_log_entry(state, event_type, payload)

      nil ->
        :ok
    end
  end

  @spec record_event_log_entry(state(), EventLog.EventRecord.event_type(), map()) ::
          EventLog.admission_result() | EventLog.best_effort_admission_result()
  defp record_event_log_entry(state, :assistant_delta, payload) do
    EventLog.record_best_effort(
      state.session_id,
      :assistant_delta,
      payload,
      state.event_log_server
    )
  end

  defp record_event_log_entry(state, :thinking_delta, payload) do
    EventLog.record_best_effort(
      state.session_id,
      :thinking_delta,
      payload,
      state.event_log_server
    )
  end

  defp record_event_log_entry(state, event_type, payload) do
    record_critical_event(state, event_type, payload)
  end

  @spec record_critical_event(state(), EventLog.EventRecord.event_type(), map()) ::
          EventLog.admission_result()
  defp record_critical_event(state, event_type, payload) do
    result = EventLog.record(state.session_id, event_type, payload, state.event_log_server)
    report_admission_failure(state, event_type, result)
    result
  end

  @spec report_admission_failure(
          state(),
          EventLog.EventRecord.event_type(),
          EventLog.admission_result()
        ) :: :ok
  defp report_admission_failure(_state, _event_type, {:queued, _receipt}), do: :ok

  defp report_admission_failure(_state, event_type, {:error, reason}) do
    send(self(), {:event_log_failure, Failure.admission(event_type, reason)})
    :ok
  end

  @spec event_log_entry(term()) :: {EventLog.EventRecord.event_type(), map()} | nil
  defp event_log_entry({:text_delta, delta}), do: {:assistant_delta, %{delta: delta}}
  defp event_log_entry({:thinking_delta, delta}), do: {:thinking_delta, %{delta: delta}}

  defp event_log_entry({:tool_started, %Event.ToolStart{}}), do: nil

  defp event_log_entry({:tool_update, tool_call_id, name, partial_result}),
    do:
      {:tool_call_updated,
       %{tool_call_id: tool_call_id, name: name, partial_result: partial_result}}

  defp event_log_entry({:tool_ended, %Event.ToolEnd{}}), do: nil

  defp event_log_entry(
         {:file_changed, _session_id, path, before_content, after_content, tool_call_id,
          tool_name}
       ),
       do:
         {:file_edit_proposed,
          EventLog.FileEditPayload.new(
            path,
            before_content,
            after_content,
            tool_call_id,
            tool_name
          )}

  defp event_log_entry({:approval_pending, %PublicApproval{target: target} = approval}) do
    {:approval_requested,
     %{
       approval_id: target.tool_call_id,
       tool_call_id: target.tool_call_id,
       session_id: target.session_id,
       request_id: target.request_id,
       name: approval.name,
       args: approval.args,
       preview: approval.preview
     }}
  end

  defp event_log_entry({:question_requested, %QuestionTarget{} = target, _question}),
    do: {:question_requested, Map.from_struct(target)}

  defp event_log_entry({event, %QuestionTarget{} = target})
       when event in [:question_answered, :question_cancelled, :question_interrupted],
       do: {event, Map.from_struct(target)}

  defp event_log_entry({:todo_plan_updated, todos}),
    do: {:todo_plan_updated, Checklist.event_payload(todos)}

  defp event_log_entry({:approval_resolved, _target, _decision}), do: nil

  defp event_log_entry({:system_message, _message, _level}), do: nil

  defp event_log_entry({:status_changed, :idle}), do: {:waiting_for_input, %{status: :idle}}
  defp event_log_entry({:status_changed, status}), do: {:status_changed, %{status: status}}

  defp event_log_entry({:prompt_queued, content, queue}),
    do: {:prompt_queued, %{content: content, queue: queue}}

  defp event_log_entry(:messages_changed), do: nil
  defp event_log_entry({:error, message}), do: {:error, %{message: message}}

  defp event_log_entry(
         {:context_usage, estimated_tokens, context_limit, reported_tokens, method}
       ),
       do:
         {:context_usage,
          %{
            estimated_tokens: estimated_tokens,
            context_limit: context_limit,
            reported_tokens: reported_tokens,
            estimation_method: method
          }}

  defp event_log_entry({:turn_limit_reached, current, limit}),
    do: {:turn_limit_reached, %{current: current, limit: limit}}

  defp event_log_entry({:driver_changed, pid}),
    do: {:driver_changed, %{driver_present: is_pid(pid)}}

  defp event_log_entry({:tool_auto_approved, tool_call_id, name, scope}),
    do:
      {:approval_resolved,
       %{
         approval_id: tool_call_id,
         tool_call_id: tool_call_id,
         name: name,
         decision: :approve,
         scope: scope
       }}

  defp event_log_entry(_event), do: nil

  # When content is a ContentPart list (images attached), extract the text
  # for the chat message and pass the full parts to the provider.
  @spec build_user_message(String.t() | [ReqLLM.Message.ContentPart.t()]) ::
          {Message.t(), String.t() | [ReqLLM.Message.ContentPart.t()]}
  defp build_user_message(content) when is_binary(content) do
    {Message.user(content), content}
  end

  defp build_user_message(parts) when is_list(parts) do
    {text_chunks, _offset, attachments} =
      Enum.reduce(parts, {[], 0, []}, fn
        %ReqLLM.Message.ContentPart{type: :text, text: piece}, {chunks, offset, atts}
        when is_binary(piece) ->
          {[piece | chunks], offset + byte_size(piece), atts}

        %ReqLLM.Message.ContentPart{type: type} = part, {chunks, offset, atts}
        when type in [:image, :image_url] ->
          att = build_image_attachment(part, chunks, offset)
          {chunks, offset, [att | atts]}

        _other, acc ->
          acc
      end)

    text = text_chunks |> Enum.reverse() |> IO.iodata_to_binary()
    {Message.user(text, Enum.reverse(attachments)), parts}
  end

  @spec build_image_attachment(ReqLLM.Message.ContentPart.t(), [String.t()], non_neg_integer()) ::
          Message.image_attachment()
  defp build_image_attachment(part, text_chunks, current_offset) do
    metadata = part.metadata || %{}
    filename = Path.basename(metadata[:filename] || "image")
    size_display = metadata[:size_display] || "?"

    case metadata do
      %{
        label: label,
        sha256: sha256,
        media_type: media_type,
        byte_size: byte_size
      }
      when is_binary(label) and is_binary(sha256) and is_binary(media_type) and
             is_integer(byte_size) and byte_size >= 0 ->
        {start_byte, end_byte} = trailing_label_span(text_chunks, current_offset, label)

        %{
          filename: filename,
          size_kb: div(byte_size + 1023, 1024),
          label: label,
          sha256: sha256,
          media_type: media_type,
          byte_size: byte_size,
          reference: metadata[:reference],
          start_byte: start_byte,
          end_byte: end_byte,
          available?: Map.get(metadata, :available?, true) == true
        }

      _legacy ->
        %{filename: filename, size_kb: parse_size_kb(size_display)}
    end
  end

  @spec trailing_label_span([String.t()], non_neg_integer(), String.t()) ::
          {non_neg_integer(), non_neg_integer()}
  defp trailing_label_span([last | _rest], current_offset, label)
       when is_binary(last) and is_binary(label) and label != "" do
    if String.ends_with?(last, label) do
      {current_offset - byte_size(label), current_offset}
    else
      {0, 0}
    end
  end

  defp trailing_label_span(_chunks, _current_offset, _label), do: {0, 0}

  @spec record_user_message_event(state(), Message.t()) :: state()
  defp record_user_message_event(state, {:user, text}) do
    record_critical_event(state, :user_message, %{text: text, attachments: []})
    state
  end

  defp record_user_message_event(state, {:user, text, attachments}) do
    record_critical_event(state, :user_message, %{
      text: text,
      attachments: Enum.map(attachments, &serialize_event_attachment/1)
    })

    state
  end

  defp record_user_message_event(state, {:user, text, attachments, :sent_now}),
    do: record_user_message_event(state, {:user, text, attachments})

  @spec serialize_event_attachment(Message.image_attachment() | term()) :: map()
  defp serialize_event_attachment(attachment) when is_map(attachment) do
    Enum.reduce(attachment, %{}, fn
      {:reference, %Reference{} = reference}, acc ->
        Map.put(acc, "reference", OutputCodec.encode_reference(reference))

      {"reference", %Reference{} = reference}, acc ->
        Map.put(acc, "reference", OutputCodec.encode_reference(reference))

      {key, value}, acc when is_atom(key) or is_binary(key) ->
        case json_safe_event_value(value) do
          {:ok, encoded} -> Map.put(acc, to_string(key), encoded)
          :drop -> acc
        end

      _other, acc ->
        acc
    end)
  end

  defp serialize_event_attachment(_other), do: %{}

  @spec json_safe_event_value(term()) :: {:ok, term()} | :drop
  defp json_safe_event_value(value) when is_binary(value) do
    if String.valid?(value), do: {:ok, value}, else: :drop
  end

  defp json_safe_event_value(value)
       when is_integer(value) or is_float(value) or is_boolean(value) or is_nil(value),
       do: {:ok, value}

  defp json_safe_event_value(value) when is_atom(value), do: {:ok, Atom.to_string(value)}

  defp json_safe_event_value(%Reference{} = reference),
    do: {:ok, OutputCodec.encode_reference(reference)}

  defp json_safe_event_value(list) when is_list(list) do
    encoded =
      Enum.flat_map(list, fn item ->
        case json_safe_event_value(item) do
          {:ok, safe} -> [safe]
          :drop -> []
        end
      end)

    {:ok, encoded}
  end

  defp json_safe_event_value(map) when is_map(map) and not is_struct(map) do
    encoded =
      Enum.reduce(map, %{}, fn
        {key, value}, acc when is_atom(key) or is_binary(key) ->
          case json_safe_event_value(value) do
            {:ok, safe} -> Map.put(acc, to_string(key), safe)
            :drop -> acc
          end

        _other, acc ->
          acc
      end)

    {:ok, encoded}
  end

  defp json_safe_event_value(_non_json), do: :drop

  @spec parse_size_kb(String.t()) :: non_neg_integer()
  defp parse_size_kb(display) do
    case Integer.parse(String.replace(display, "KB", "")) do
      {kb, _} -> kb
      :error -> 0
    end
  end

  @doc false
  @spec notify_messages_changed(state()) :: state()
  defp notify_messages_changed(state) do
    state
    |> Map.update!(:transcript, &Transcript.touch(&1, DateTime.utc_now()))
    |> publish_transcript_update()
  end

  # Presentation changes still need to refresh the transcript and be saved,
  # but only new conversation activity should call notify_messages_changed/1.
  @spec publish_transcript_update(state()) :: state()
  defp publish_transcript_update(state) do
    state
    |> broadcast(:messages_changed)
    |> schedule_save()
  end

  @spec begin_provider_request(
          state(),
          prompt_input()
        ) :: {:ok, Request.t(), state()} | {:error, term(), state()}
  defp begin_provider_request(state, content) do
    case prepare_provider_request(state) do
      {:ok, prepared} -> admit_provider_request(prepared, prepared, content, :preserve, nil)
      {:error, reason} -> {:error, reason, state}
    end
  end

  @spec prepare_provider_request(state(), :wait | :defer) ::
          {:ok, state()} | {:pending, reference()} | {:error, term()}
  defp prepare_provider_request(state, wait \\ :wait)

  defp prepare_provider_request(%{session_id: id, provider_turn_fence: {id, _}}, _wait),
    do: {:error, @unconfirmed_provider_turn}

  defp prepare_provider_request(state, wait) do
    with {:ok, prepared, _result} <- refresh_continuation_prefix(state, :current, wait) do
      {:ok, prepared}
    end
  end

  # A prompt gets its own recovery budget when it starts a turn, not when it queues.
  @spec admit_fresh_prompt(state(), state(), prompt_input(), draft_admission(), String.t() | nil) ::
          {:ok, Request.t(), state()} | {:error, term(), state()}
  defp admit_fresh_prompt(
         previous,
         candidate,
         input,
         draft_revision \\ :preserve,
         request_id \\ nil
       ) do
    admit_provider_request(
      previous,
      %{candidate | overflow_recovery: nil, interrupted_on_restore?: false},
      input,
      draft_revision,
      request_id
    )
    |> start_transcript_turn()
  end

  @spec admit_provider_request(
          state(),
          state(),
          prompt_input(),
          draft_admission(),
          String.t() | nil
        ) ::
          {:ok, Request.t(), state()} | {:error, term(), state()}
  defp admit_provider_request(
         previous,
         candidate,
         {content, authored_text},
         draft_revision,
         request_id
       ) do
    with {:ok, turn_id} <- request_turn_id(candidate),
         {:ok, request, continuation} <-
           Continuation.begin_request(
             candidate.continuation,
             request_id || new_request_id(),
             turn_id,
             content
           ) do
      candidate = put_request_authored_text(candidate, request.request_id, authored_text)
      commit_admitted_request(previous, candidate, request, continuation, draft_revision)
    else
      {:error, reason} -> {:error, reason, previous}
    end
  end

  # The turn id is the job-notice display entry, so a boundary recorded for this request never
  # points before an earlier boundary.
  @spec admit_host_request(state(), state(), ReqLLM.Message.t(), pos_integer()) ::
          {:ok, Request.t(), state()} | {:error, term(), state()}
  defp admit_host_request(previous, candidate, notice, turn_id) do
    case Continuation.begin_host_request(
           candidate.continuation,
           new_request_id(),
           turn_id,
           notice
         ) do
      {:ok, request, continuation} ->
        candidate = %{
          candidate
          | overflow_recovery: nil,
            request_authored_text: nil,
            last_turn_origin: nil,
            round_retry_origin: nil,
            round_recovery: nil,
            pending_error_recovery: nil,
            send_error_recovery: nil
        }

        previous
        |> clear_send_error_recovery()
        |> commit_admitted_request(candidate, request, continuation, :preserve)
        |> start_transcript_turn()

      {:error, reason} ->
        {:error, reason, previous}
    end
  end

  @spec start_transcript_turn({:ok, Request.t(), state()} | {:error, term(), state()}) ::
          {:ok, Request.t(), state()} | {:error, term(), state()}
  defp start_transcript_turn({:ok, request, state}),
    do: {:ok, request, %{state | transcript: Transcript.begin_request(state.transcript)}}

  defp start_transcript_turn(error), do: error

  @spec put_request_authored_text(state(), String.t(), String.t() | nil) :: state()
  defp put_request_authored_text(state, _request_id, nil),
    do: %{state | request_authored_text: nil}

  defp put_request_authored_text(state, request_id, text) when is_binary(text),
    do: %{state | request_authored_text: {request_id, text}}

  @spec active_request_authored_text(state()) :: String.t() | nil
  defp active_request_authored_text(
         %{continuation: %Continuation{active_request: %Request{request_id: request_id}}} = state
       ),
       do: request_authored_text(state, request_id)

  defp active_request_authored_text(_state), do: nil

  @spec request_authored_text(state(), String.t()) :: String.t() | nil
  defp request_authored_text(%{request_authored_text: {request_id, text}}, request_id), do: text
  defp request_authored_text(_state, _request_id), do: nil

  @spec new_request_id() :: String.t()
  defp new_request_id, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  @spec commit_admitted_request(
          state(),
          state(),
          Request.t(),
          Continuation.t(),
          draft_admission()
        ) ::
          {:ok, Request.t(), state()} | {:error, term(), state()}
  defp commit_admitted_request(previous, candidate, request, continuation, draft_revision) do
    if CancellationGate.task_halt_reserved?(candidate.session_id) do
      {:error, :task_rejecting, previous}
    else
      persist_admitted_request(
        previous,
        %{candidate | continuation: continuation},
        request,
        draft_revision
      )
    end
  end

  @spec persist_admitted_request(state(), state(), Request.t(), draft_admission()) ::
          {:ok, Request.t(), state()} | {:error, term(), state()}
  defp persist_admitted_request(previous, candidate, request, draft_revision) do
    {persisted, save_result} =
      if Persistence.enabled?(candidate.persistence) do
        durable = %{candidate | continuation: Continuation.mark_durable(candidate.continuation)}
        persist_boundary_candidate(previous, durable, draft_revision)
      else
        {candidate, :ok}
      end

    case save_result do
      :ok ->
        CancellationGate.ensure_turn_gate(
          self(),
          persisted.session_id,
          {persisted.session_id, request.request_id}
        )

        facts = %{
          started_at_ms: System.monotonic_time(:millisecond),
          entry_id: nil,
          files: MapSet.new()
        }

        {:ok, request, %{persisted | reply_facts: facts, live_request_id: request.request_id}}

      {:error, reason} ->
        {:error, {:conversation_persistence_failed, reason}, persisted}
    end
  end

  @spec request_turn_id(state()) :: {:ok, pos_integer()} | {:error, :no_user_prompt}
  defp request_turn_id(state) do
    id =
      state.transcript
      |> Transcript.messages_with_ids()
      |> Enum.reverse()
      |> Enum.find_value(fn
        {message_id, {:user, _text}} -> message_id
        {message_id, {:user, _text, _attachments}} -> message_id
        {message_id, {:user, _text, _attachments, :sent_now}} -> message_id
        _other -> nil
      end)

    case id do
      message_id when is_integer(message_id) -> {:ok, message_id}
      nil -> {:error, :no_user_prompt}
    end
  end

  @spec cancel_provider_request(state()) :: state()
  defp cancel_provider_request(state) do
    state = state |> cancel_external_tool_grace_timer() |> revoke_execution_authority()

    if effect_persistence_failed?(state),
      do: state,
      else: %{state | continuation: interrupted_continuation(state)}
  end

  @spec persist_provider_dispatch_failure(state(), term()) ::
          {:error, term(), state()}
  defp persist_provider_dispatch_failure(request_state, provider_reason) do
    interrupted = cancel_provider_request(request_state)

    CancellationGate.sync_turn(self(), request_state.session_id, active_turn_target(interrupted))

    case commit_session_transition(request_state, interrupted) do
      {:ok, committed} ->
        {:error, provider_reason, committed}

      {:error, persistence_reason, failed_state} ->
        {:error, {:conversation_persistence_failed, persistence_reason}, failed_state}
    end
  end

  # ── Provider startup ────────────────────────────────────────────────────────

  @spec ensure_provider_lease(
          Minga.Extension.ContributionCleanup.contribution_source(),
          module(),
          CodeLease.t() | nil
        ) :: {:ok, CodeLease.t()} | {:error, term()}
  defp ensure_provider_lease(_source, _module, %CodeLease{} = lease), do: {:ok, lease}

  defp ensure_provider_lease({:bundle, _name} = source, module, nil) do
    CodeLease.lease(source, module, :provider, owner: self())
  end

  defp ensure_provider_lease({:extension, _name} = source, module, nil) do
    CodeLease.lease(source, module, :provider, owner: self())
  end

  @spec measured_start_provider(state()) :: {:ok, pid(), state()} | {:error, term(), state()}
  defp measured_start_provider(state) do
    Minga.Telemetry.span([:minga, :agent, :provider_start], %{}, fn -> start_provider(state) end)
  end

  @spec start_provider(state()) :: {:ok, pid(), state()} | {:error, term(), state()}
  defp start_provider(%{provider: %ProviderLifecycle{source: {:bundle, _name}}} = state) do
    start_source_owned_provider(state)
  end

  defp start_provider(%{provider: %ProviderLifecycle{source: {:extension, _name}}} = state) do
    start_source_owned_provider(state)
  end

  defp start_provider(state), do: start_provider_process(state)

  @spec start_source_owned_provider(state()) :: {:ok, pid(), state()} | {:error, term(), state()}
  defp start_source_owned_provider(state) do
    with :ok <-
           validate_source_owned_provider_available(
             state.provider_registry,
             state.provider.source,
             state.provider.module,
             state.provider.id,
             startup_model_to_validate(state)
           ),
         {:ok, lease} <-
           ensure_source_provider_lease(
             state.provider.source,
             state.provider.module,
             ProviderLifecycle.lease(state.provider)
           ) do
      {:ok, lifecycle} = ProviderLifecycle.install_lease(state.provider, lease)

      start_provider_process(%{
        state
        | provider: lifecycle,
          validate_initial_external_model?: false
      })
    else
      {:error, {:provider_lease_unavailable, _reason} = reason} -> {:error, reason, state}
      {:error, reason} -> {:error, {:provider_unavailable, reason}, state}
    end
  end

  @spec startup_model_to_validate(state()) :: String.t() | nil
  defp startup_model_to_validate(%{validate_initial_external_model?: true, provider: provider}),
    do: Keyword.get(provider.opts, :model)

  defp startup_model_to_validate(_state), do: nil

  @spec validate_source_owned_provider_available(
          GenServer.server(),
          Minga.Extension.ContributionCleanup.contribution_source(),
          module(),
          String.t(),
          String.t() | nil
        ) :: :ok | {:error, term()}
  defp validate_source_owned_provider_available(registry, source, module, provider_id, model_id) do
    with {:ok, id} <- validate_provider_id(provider_id),
         {:ok, entry} <- lookup_provider_registry_entry(registry, id),
         :ok <- validate_provider_registry_entry(entry.spec, source, module),
         :ok <- validate_provider_registry_availability(entry) do
      validate_provider_registry_model(entry, model_id)
    end
  catch
    :exit, reason -> {:error, {:provider_registry_unavailable, provider_id, reason}}
  end

  @spec validate_provider_registry_availability(MingaAgent.ProviderRegistry.Entry.t()) ::
          :ok | {:error, term()}
  defp validate_provider_registry_availability(%ProviderRegistry.Entry{
         spec: %{id: id},
         status: %ProviderStatus{availability: {:unavailable, _reason, _remedy}} = status
       }) do
    {:error, {:provider_status_unavailable, id, status}}
  end

  defp validate_provider_registry_availability(%ProviderRegistry.Entry{}), do: :ok

  @spec validate_provider_registry_model(ProviderRegistry.Entry.t(), String.t() | nil) ::
          :ok | {:error, term()}
  defp validate_provider_registry_model(_entry, nil), do: :ok

  defp validate_provider_registry_model(%ProviderRegistry.Entry{} = entry, model_id)
       when is_binary(model_id) do
    if ProviderRegistry.model_offered?(entry, model_id) do
      :ok
    else
      {:error, {:provider_model_removed, entry.spec.id, entry.spec.display_name, model_id}}
    end
  end

  @spec validate_initial_contributed_before_dispatch(state()) ::
          {:ok, state()} | {:error, String.t()}
  defp validate_initial_contributed_before_dispatch(
         %{
           credentials_configured: true,
           model_selection:
             %ModelSelection{route: %{origin: {:contributed, route_id, _model_id}}} = selection,
           turn_execution: execution,
           user_turn_started?: false
         } = state
       ) do
    if TurnExecution.active?(execution) do
      {:ok, state}
    else
      validate_initial_contributed_entry(state, selection, route_id)
    end
  end

  defp validate_initial_contributed_before_dispatch(state), do: {:ok, state}

  @spec validate_initial_contributed_entry(state(), ModelSelection.t(), String.t()) ::
          {:ok, state()} | {:error, String.t()}
  defp validate_initial_contributed_entry(state, selection, route_id) do
    registry =
      state
      |> model_resolution_opts()
      |> Keyword.get(:inference_routes, InferenceRouteRegistry)

    case lookup_route_for_home_prompt(registry, route_id) do
      {:ok, entry} ->
        bound_selection = ModelResolver.bind_initial_contributed_account(selection, entry)

        with :ok <- ModelResolver.validate_contributed_selection(bound_selection, entry) do
          {:ok, persist_bound_initial_contributed(state, selection, bound_selection)}
        end

      {:error, :not_found} ->
        {:error, InferenceRouteRegistry.unregistered_message(route_id)}

      :unavailable ->
        {:ok, state}
    end
  end

  @spec persist_bound_initial_contributed(state(), ModelSelection.t(), ModelSelection.t()) ::
          state()
  defp persist_bound_initial_contributed(state, selection, selection), do: state

  defp persist_bound_initial_contributed(state, _previous, bound_selection) do
    sync_initial_contributed_provider(state.provider, bound_selection)

    state
    |> install_model_selection(bound_selection)
    |> commit_connection_selection(state)
  end

  @spec sync_initial_contributed_provider(ProviderLifecycle.t(), ModelSelection.t()) :: :ok
  defp sync_initial_contributed_provider(
         %{module: MingaAgent.Providers.Native} = provider,
         bound_selection
       ) do
    case ProviderLifecycle.pid(provider) do
      pid when is_pid(pid) ->
        GenServer.call(pid, {:bind_initial_contributed_selection, bound_selection})

      nil ->
        :ok
    end
  catch
    :exit, _reason -> :ok
  end

  defp sync_initial_contributed_provider(_provider, _bound_selection), do: :ok

  @spec validate_initial_external_model?(module(), String.t()) :: boolean()
  defp validate_initial_external_model?(MingaAgent.Providers.Native, _raw_model_name), do: false

  defp validate_initial_external_model?(_provider_module, raw_model_name),
    do: explicit_initial_model_name?(raw_model_name)

  @spec initial_resolution_problem?(
          module(),
          ModelSelection.t() | nil,
          ModelResolver.resolution_error() | nil,
          String.t()
        ) :: boolean()
  defp initial_resolution_problem?(MingaAgent.Providers.Native, nil, nil, _raw_model_name),
    do: false

  defp initial_resolution_problem?(MingaAgent.Providers.Native, nil, _problem, raw_model_name),
    do: explicit_initial_model_name?(raw_model_name)

  defp initial_resolution_problem?(_module, _selection, _problem, _raw_model_name), do: false

  @spec explicit_initial_model_name?(String.t()) :: boolean()
  defp explicit_initial_model_name?(raw_model_name),
    do: raw_model_name not in ["", AgentConfig.unconfigured_model()]

  @spec lookup_route_for_home_prompt(GenServer.server(), String.t()) ::
          {:ok, InferenceRouteRegistry.Entry.t()} | {:error, :not_found} | :unavailable
  defp lookup_route_for_home_prompt(registry, route_id) do
    InferenceRouteRegistry.lookup(registry, route_id)
  catch
    :exit, _reason -> :unavailable
  end

  @spec ensure_source_provider_lease(
          Minga.Extension.ContributionCleanup.contribution_source(),
          module(),
          CodeLease.t() | nil
        ) :: {:ok, CodeLease.t()} | {:error, {:provider_lease_unavailable, term()}}
  defp ensure_source_provider_lease(source, module, lease) do
    case ensure_provider_lease(source, module, lease) do
      {:ok, lease} -> {:ok, lease}
      {:error, reason} -> {:error, {:provider_lease_unavailable, reason}}
    end
  end

  @spec validate_source_owned_provider(
          GenServer.server(),
          Minga.Extension.ContributionCleanup.contribution_source(),
          module(),
          String.t()
        ) :: :ok | {:error, term()}
  defp validate_source_owned_provider(registry, source, module, provider_id) do
    with {:ok, id} <- validate_provider_id(provider_id),
         {:ok, entry} <- lookup_provider_registry_entry(registry, id) do
      validate_provider_registry_entry(entry.spec, source, module)
    end
  catch
    :exit, reason -> {:error, {:provider_registry_unavailable, provider_id, reason}}
  end

  @spec validate_provider_id(String.t()) :: {:ok, String.t()} | {:error, term()}
  defp validate_provider_id(provider_id) when is_binary(provider_id) do
    if String.trim(provider_id) == "" do
      {:error, {:missing_provider_id, provider_id}}
    else
      {:ok, provider_id}
    end
  end

  @spec lookup_provider_registry_entry(GenServer.server(), String.t()) ::
          {:ok, MingaAgent.ProviderRegistry.Entry.t()} | {:error, term()}
  defp lookup_provider_registry_entry(registry, id) do
    case ProviderRegistry.lookup(registry, id) do
      {:ok, entry} -> {:ok, entry}
      {:error, :disabled} -> {:error, {:provider_disabled, id}}
      {:error, :not_found} -> {:error, {:provider_not_found, id}}
    end
  end

  @spec validate_provider_registry_entry(
          MingaAgent.Provider.Spec.t(),
          Minga.Extension.ContributionCleanup.contribution_source(),
          module()
        ) :: :ok | {:error, term()}
  defp validate_provider_registry_entry(%{source: source, module: module}, source, module),
    do: :ok

  defp validate_provider_registry_entry(spec, source, module) do
    {:error,
     {:provider_registry_mismatch,
      %{
        expected_source: source,
        expected_module: module,
        source: spec.source,
        module: spec.module
      }}}
  end

  @spec start_provider_process(state()) :: {:ok, pid(), state()} | {:error, term(), state()}
  defp start_provider_process(state) do
    starting = bind_provider_help_generation(state)

    provider_opts =
      case {state.provider.module, state.session_manager} do
        {MingaAgent.Providers.Native, manager} ->
          state.provider.opts
          |> Keyword.put(:help_host_role, state.provider_help.host_role)
          |> Keyword.put(:session_checklist?, true)
          |> Keyword.put(:session_jobs?, true)
          |> Keyword.put(:session_worktree?, true)
          |> maybe_put_session_manager(manager)

        _provider ->
          external_start_opts(starting)
      end

    {selection, provider_opts} = Keyword.pop(provider_opts, :launch_folder)

    {admission, provider_opts} =
      case {state.provider.module, selection} do
        {MingaAgent.Providers.Native, {_folder, _identity} = selected} ->
          {:ok, Keyword.put(provider_opts, :launch_folder, selected)}

        _provider ->
          {admit_launch_folder(selection), provider_opts}
      end

    with :ok <- admission,
         {:ok, pid} <- state.provider.module.start_link(provider_opts) do
      {:ok, pid, starting}
    else
      {:stop, :launch_folder_changed} -> {:error, :launch_folder_changed, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  @spec bind_provider_help_generation(state()) :: state()
  defp bind_provider_help_generation(%{provider: provider} = state)
       when is_registered_external_provider(provider) do
    state = revoke_provider_help_calls(state)

    binding =
      case provider_help_registration(state) do
        {:ok, registration} -> {make_ref(), state.session_id, registration}
        {:error, _unavailable} -> nil
      end

    put_in(state.provider_help.binding, binding)
  end

  defp bind_provider_help_generation(state), do: state

  # Read at every start, because `/new` and session loads change the id.
  @spec external_start_opts(state()) :: keyword()
  defp external_start_opts(%{
         provider: provider,
         session_id: id,
         provider_help: %{binding: {binding, id, _registration}}
       })
       when is_registered_external_provider(provider) do
    provider.opts
    |> Keyword.put(:session_id, id)
    |> Keyword.put(:help_binding, binding)
  end

  defp external_start_opts(%{provider: provider} = state)
       when is_registered_external_provider(provider),
       do: Keyword.put(provider.opts, :session_id, state.session_id)

  defp external_start_opts(state), do: state.provider.opts

  @spec maybe_put_session_manager(keyword(), pid() | nil) :: keyword()
  defp maybe_put_session_manager(opts, manager) when is_pid(manager),
    do: Keyword.put(opts, :session_manager, manager)

  defp maybe_put_session_manager(opts, _manager), do: opts

  @spec release_provider_lease(CodeLease.t() | nil) :: :ok
  defp release_provider_lease(nil), do: :ok

  defp release_provider_lease(lease) do
    CodeLease.release(lease)
    :ok
  end

  @spec initial_system_message(String.t(), String.t() | nil) :: String.t()
  defp initial_system_message(timestamp, nil), do: "Session started · #{timestamp}"
  defp initial_system_message(timestamp, notice), do: "Session started · #{timestamp} · #{notice}"

  @spec build_subagent_context(state()) :: subagent_context()
  defp build_subagent_context(state) do
    provider_state = provider_state(state)

    SubagentContext.new(
      provider_module: state.provider.module,
      provider_name: provider_name(provider_state, state),
      provider_id: state.provider.id,
      provider_source: state.provider.source,
      model: provider_model(provider_state, state),
      thinking_level: provider_thinking_level(provider_state),
      active_skill_names:
        selected_skill_names(state, provider_active_skill_names(provider_state)),
      project_root: provider_project_root(provider_state, state),
      working_folder: subagent_working_folder(state)
    )
  end

  @spec subagent_working_folder(state()) :: MingaAgent.WorkingFolder.t() | nil
  defp subagent_working_folder(state) do
    state.working_folder || Keyword.get(state.provider.opts, :working_folder)
  end

  @spec selected_skill_names(state(), [String.t()]) :: [String.t()]
  defp selected_skill_names(%{provider: %{module: MingaAgent.Providers.Native}} = state, fallback) do
    case PrefixStore.resolve(state.continuation.prefixes, state.continuation.prefixes.selected) do
      %Prefix{skills: skills} -> skills
      :unknown -> fallback
    end
  end

  defp selected_skill_names(_state, fallback), do: fallback

  @spec provider_state(state()) :: map()
  defp provider_state(%{provider: provider}) when ProviderLifecycle.is_detached(provider),
    do: %{}

  defp provider_state(state) do
    case state.provider.module.get_state(ProviderLifecycle.pid(state.provider)) do
      {:ok, provider_state} when is_map(provider_state) -> provider_state
      _other -> %{}
    end
  catch
    :exit, reason ->
      Minga.Log.warning(
        :agent,
        "[Session] provider unreachable for subagent context: #{inspect(reason)}"
      )

      %{}
  end

  @spec provider_name(map(), state()) :: String.t()
  defp provider_name(
         _provider_state,
         %{
           provider: %ProviderLifecycle{
             module: MingaAgent.Providers.Native,
             provider_name: provider_name
           }
         }
       )
       when provider_name not in ["", "unknown"],
       do: provider_name

  defp provider_name(%{model: %{provider: provider}}, _state) when is_binary(provider),
    do: provider

  defp provider_name(%{provider: provider}, _state) when is_binary(provider), do: provider
  defp provider_name(_provider_state, state), do: state.provider.provider_name

  @spec provider_model(map(), state()) :: String.t() | nil
  defp provider_model(%{model: %{id: id}}, _state) when is_binary(id), do: id
  defp provider_model(%{model: model}, _state) when is_binary(model), do: model

  defp provider_model(
         _provider_state,
         %{provider: %ProviderLifecycle{model_name: "unknown"}}
       ),
       do: nil

  defp provider_model(_provider_state, state), do: state.provider.model_name

  @spec provider_thinking_level(map()) :: String.t() | nil
  defp provider_thinking_level(%{thinking_level: level}) when is_binary(level), do: level
  defp provider_thinking_level(_provider_state), do: nil

  @spec provider_active_skill_names(map()) :: [String.t()]
  defp provider_active_skill_names(%{active_skill_names: names}) when is_list(names) do
    Enum.filter(names, &is_binary/1)
  end

  defp provider_active_skill_names(_provider_state), do: []

  # The hook learns the folder the session was started in, or none. A session without a folder has no root to report.
  @spec session_start_root(state()) :: String.t() | nil
  defp session_start_root(state) do
    opts = state.provider.opts

    case Keyword.get(opts, :working_folder) do
      nil -> Keyword.get(opts, :project_root)
      working_folder -> MingaAgent.WorkingFolder.root(working_folder)
    end
  end

  @spec provider_project_root(map(), state()) :: String.t() | nil
  defp provider_project_root(%{project_root: project_root}, _state)
       when is_binary(project_root) do
    project_root
  end

  defp provider_project_root(_provider_state, state) do
    case Keyword.get(state.provider.opts, :project_root) do
      project_root when is_binary(project_root) -> project_root
      _other -> nil
    end
  end

  @spec format_error(term()) :: String.t()
  defp format_error({:spawn_failed, msg}), do: "Failed to start agent: #{msg}"

  defp format_error({:provider_unavailable, {:provider_status_unavailable, provider_id, status}}),
    do: external_unavailable_message(provider_id, {:provider_unavailable, status})

  defp format_error({:provider_unavailable, {:provider_model_removed, _id, display_name, model}}),
    do: "#{model} was removed from #{display_name}. Choose another model in /model."

  defp format_error({:provider_unavailable, {:provider_disabled, provider_id}}),
    do: external_unavailable_message(provider_id, :disabled)

  defp format_error({:provider_unavailable, {:provider_not_found, provider_id}}),
    do: external_unavailable_message(provider_id, :not_found)

  defp format_error(reason), do: inspect(reason)

  # Credential snapshots perform bounded filesystem and environment work without network I/O.
  @spec refresh_credentials_state(state()) :: state()
  defp refresh_credentials_state(state) do
    {state, _result} = refresh_credentials_state_result(state)
    state
  end

  @spec reset_credential_blocked_provider(state()) :: state()
  defp reset_credential_blocked_provider(
         %{
           provider:
             %ProviderLifecycle{
               phase: {:stopped, nil, %{failure_reason: :credentials_unconfigured}}
             } = lifecycle
         } = state
       ) do
    {:reset, reset, nil} = ProviderLifecycle.reset_retry(lifecycle)
    %{state | provider: reset}
  end

  defp reset_credential_blocked_provider(state), do: state

  @spec refresh_credentials_state_result(state()) ::
          {state(), :ok | {:error, term()}}
  defp refresh_credentials_state_result(state) do
    resolve_credentials_and_start(state, :from_stopped)
  end

  @spec refresh_credentials_for_due_retry(state()) ::
          {state(), :ok | {:error, term()}}
  defp refresh_credentials_for_due_retry(state) do
    resolve_credentials_and_start(state, :from_retrying)
  end

  @spec resolve_credentials_and_start(state(), :from_stopped | :from_retrying) ::
          {state(), :ok | {:error, term()}}
  defp resolve_credentials_and_start(%{route_rollback_failure: failure} = state, _start_mode)
       when failure != nil do
    {state, {:error, {:provider_route_restore_failed, failure}}}
  end

  defp resolve_credentials_and_start(
         %{provider: %{module: MingaAgent.Providers.Native}} = state,
         start_mode
       ) do
    snapshot = state.credentials_snapshot_fn.()
    opts = Keyword.put(model_resolution_opts(state), :credential_snapshot, snapshot)

    result =
      case state.model_selection do
        %ModelSelection{} = selection ->
          ModelResolver.restore(selection, opts)

        nil ->
          resolve_model_with_reasoning(
            state.provider.model_name,
            opts,
            state.pending_thinking_level
          )
      end

    case result do
      {:ok, selection} ->
        state =
          state
          |> install_model_selection(selection)
          |> commit_connection_selection(state)

        refresh_credentials_from_snapshot(state, snapshot, true, start_mode)

      {:error, :no_available_model} ->
        state =
          state
          |> retain_resolution_problem(:no_available_model)
          |> install_credential_readiness(:unconfigured)
          |> broadcast_credential_readiness()

        {state, {:error, ModelResolver.message(:no_available_model)}}

      {:error, reason} ->
        state =
          state
          |> retain_resolution_problem(reason)
          |> install_credential_readiness(:unconfigured)
          |> broadcast_credential_readiness()

        {state, {:error, ModelResolver.message(reason)}}
    end
  end

  defp resolve_credentials_and_start(state, start_mode) do
    snapshot = state.credentials_snapshot_fn.()

    configured? =
      session_credentials_configured?(
        state.provider.module,
        state.provider.opts,
        snapshot,
        state.credentials_configured_fn
      )

    refresh_credentials_from_snapshot(state, snapshot, configured?, start_mode)
  end

  @spec refresh_credentials_from_snapshot(
          state(),
          CredentialSnapshot.t(),
          boolean(),
          :from_stopped | :from_retrying
        ) :: {state(), :ok | {:error, term()}}
  defp refresh_credentials_from_snapshot(state, _snapshot, true, :from_stopped) do
    state = install_credential_readiness(state, :configured)
    {state, result} = maybe_start_provider_result(state)
    {broadcast_credential_readiness(state), result}
  end

  defp refresh_credentials_from_snapshot(state, _snapshot, true, :from_retrying) do
    state = install_credential_readiness(state, :configured)
    {state, result} = maybe_attempt_retry_due_provider_result(state)
    {broadcast_credential_readiness(state), result}
  end

  defp refresh_credentials_from_snapshot(state, _snapshot, false, _start_mode) do
    state =
      state
      |> install_credential_readiness(:unconfigured)
      |> broadcast_credential_readiness()

    {state, {:error, :no_available_model}}
  end

  @spec maybe_attempt_retry_due_provider_result(state()) :: {state(), :ok | {:error, term()}}
  defp maybe_attempt_retry_due_provider_result(
         %{provider: provider, credentials_configured: true} = state
       ) do
    if provider_startable?(provider.module, provider.opts, provider.model_name) do
      attempt_provider_start(state)
    else
      {:failed, stopped_lifecycle, nil} =
        ProviderLifecycle.failure(provider, :provider_not_startable)

      {%{state | provider: stopped_lifecycle}, :ok}
    end
  end

  defp maybe_attempt_retry_due_provider_result(state), do: {state, :ok}

  @spec install_credential_readiness(state(), Credentials.readiness()) :: state()
  defp install_credential_readiness(state, readiness) do
    %{
      state
      | credential_readiness: readiness,
        credentials_configured: readiness == :configured
    }
  end

  @spec broadcast_credential_readiness(state()) :: state()
  defp broadcast_credential_readiness(state) do
    broadcast(state, {:credentials_status, state.credential_readiness})
  end

  @spec initial_model_selection(
          ProviderResolver.resolved(),
          String.t(),
          keyword(),
          CredentialSnapshot.t(),
          String.t() | {:default, String.t() | nil} | nil,
          ModelSelection.t() | nil
        ) :: {ModelSelection.t() | nil, ModelResolver.resolution_error() | nil}
  defp initial_model_selection(
         %{module: MingaAgent.Providers.Native} = resolution,
         model,
         provider_opts,
         snapshot,
         thinking_level,
         preserved_selection
       ) do
    Minga.Telemetry.span([:minga, :agent, :session_model_resolve], %{}, fn ->
      resolve_initial_model(
        resolution,
        model,
        provider_opts,
        snapshot,
        thinking_level,
        preserved_selection
      )
    end)
  end

  defp initial_model_selection(
         _resolution,
         _model,
         _provider_opts,
         _snapshot,
         _thinking,
         _preserved
       ),
       do: {nil, nil}

  @spec resolve_initial_model(
          ProviderResolver.resolved(),
          String.t(),
          keyword(),
          CredentialSnapshot.t(),
          String.t() | {:default, String.t() | nil} | nil,
          ModelSelection.t() | nil
        ) :: {ModelSelection.t() | nil, ModelResolver.resolution_error() | nil}
  defp resolve_initial_model(
         resolution,
         model,
         provider_opts,
         snapshot,
         thinking_level,
         preserved_selection
       ) do
    config = native_agent_config(provider_opts)

    resolver_opts =
      [
        config: config,
        credential_snapshot: snapshot,
        backend_spec: resolution.spec
      ]
      |> Keyword.merge(Keyword.get(provider_opts, :model_resolver_opts, []))

    result =
      case preserved_selection do
        %ModelSelection{} = expected ->
          if model == ModelSelection.id(expected) do
            restore_preserved_model_with_reasoning(expected, resolver_opts, thinking_level)
          else
            resolve_model_with_reasoning(model, resolver_opts, thinking_level)
          end

        nil ->
          resolve_model_with_reasoning(model, resolver_opts, thinking_level)
      end

    case result do
      {:ok, selection} -> {selection, nil}
      {:error, reason} -> {nil, reason}
    end
  end

  @spec restore_preserved_model_with_reasoning(
          ModelSelection.t(),
          keyword(),
          String.t() | {:default, String.t() | nil} | nil
        ) :: {:ok, ModelSelection.t()} | {:error, ModelResolver.resolution_error()}
  defp restore_preserved_model_with_reasoning(expected, opts, thinking_level) do
    with {:ok, selection} <- ModelResolver.restore(expected, opts) do
      case maybe_apply_initial_reasoning(selection, thinking_level) do
        {:ok, selection} -> {:ok, selection}
        {:error, message} -> {:error, {:incompatible_selection, message}}
      end
    end
  end

  @spec resolve_model_with_reasoning(
          String.t(),
          keyword(),
          String.t() | {:default, String.t() | nil} | nil
        ) :: {:ok, ModelSelection.t()} | {:error, ModelResolver.resolution_error()}
  defp resolve_model_with_reasoning(model, opts, thinking_level) do
    with {:ok, selection} <- ModelResolver.resolve(model, opts) do
      case maybe_apply_initial_reasoning(selection, thinking_level) do
        {:ok, selection} -> {:ok, selection}
        {:error, message} -> {:error, {:incompatible_selection, message}}
      end
    end
  end

  @spec maybe_apply_initial_reasoning(
          ModelSelection.t(),
          String.t() | {:default, String.t() | nil} | nil
        ) ::
          {:ok, ModelSelection.t()} | {:error, String.t()}
  defp maybe_apply_initial_reasoning(selection, nil), do: {:ok, selection}

  defp maybe_apply_initial_reasoning(selection, {:default, level}) do
    if level in selection.policy.reasoning.options,
      do: ModelSelection.with_reasoning(selection, level),
      else: {:ok, selection}
  end

  defp maybe_apply_initial_reasoning(selection, level),
    do: ModelSelection.with_reasoning(selection, level)

  @spec selection_model_name(ModelSelection.t() | nil, String.t()) :: String.t()
  defp selection_model_name(%ModelSelection{} = selection, _fallback),
    do: ModelSelection.id(selection)

  defp selection_model_name(nil, fallback), do: fallback

  @spec maybe_put_model_selection(keyword(), ModelSelection.t() | nil) :: keyword()
  defp maybe_put_model_selection(opts, nil), do: Keyword.delete(opts, :model_selection)

  defp maybe_put_model_selection(opts, %ModelSelection{} = selection),
    do: opts |> Keyword.delete(:thinking_level) |> Keyword.put(:model_selection, selection)

  @spec discovery_context_opts(keyword(), keyword()) :: keyword()
  defp discovery_context_opts(opts, provider_opts) do
    [
      {:resolver_opts, Keyword.get(provider_opts, :model_resolver_opts, [])},
      {:credential_opts, Keyword.get(provider_opts, :credential_opts, [])},
      {:config, Keyword.get(provider_opts, :config)},
      {:snapshot_fn, Keyword.get(opts, :credentials_snapshot_fn)},
      {:events_registry, Keyword.get(opts, :events_registry)},
      {:context_id, Keyword.get(opts, :model_discovery_context_id)}
    ]
    |> Enum.reject(fn {_key, value} -> value in [nil, []] end)
  end

  @spec retry_model_discovery(state()) :: state()
  defp retry_model_discovery(state) do
    ModelDiscovery.retry(self())
    state
  end

  @spec invalidate_apple_model_discovery(state()) :: state()
  defp invalidate_apple_model_discovery(state) do
    ModelDiscovery.apple_unavailable(self())
    state
  end

  @spec discovered_model_candidates(state(), :list | :cycle) :: [ModelCandidate.t()]
  defp discovered_model_candidates(state, purpose) do
    candidates =
      case cached_available_models(self()) do
        # Cycling can precede the first publication. Fresh local API-key candidates
        # need no provider probe. Never revive an invalidated generation or a
        # contributed or OAuth row from an unverified snapshot.
        {:ok, [], _, {_, {0, 0, 0}, _}} when purpose == :cycle ->
          state
          |> local_catalog_candidates()
          |> Enum.filter(&match?(%ModelSelection.Credential.ApiKey{}, &1.selection.credential))

        {:ok, candidates, _, {_validity, _versions, _route_version}} ->
          annotate_session_candidates(candidates, state.model_selection)

        :unavailable ->
          local_catalog_candidates(state)
      end

    candidates =
      if purpose == :list,
        do: candidates,
        else: Enum.reject(candidates, &(&1.selection.route.request_provider == :apple))

    state
    |> observed_usage_limits()
    |> UsageLimits.annotate(candidates, DateTime.utc_now())
  end

  @spec local_catalog_candidates(state()) :: [ModelCandidate.t()]
  defp local_catalog_candidates(state) do
    ModelResolver.candidates(
      model_resolution_opts(state,
        current: state.model_selection,
        codex_models: {:error, :not_loaded}
      )
    )
  end

  @spec annotate_session_candidates([ModelCandidate.t()], ModelSelection.t() | nil) ::
          [ModelCandidate.t()]
  defp annotate_session_candidates(candidates, selection) do
    id = if selection, do: ModelSelection.id(selection)

    {current, rest} =
      Enum.split_with(candidates, &(ModelSelection.id(&1.selection) == id))

    Enum.map(current, &%{&1 | current: true, usage_limit: nil}) ++
      Enum.map(rest, fn candidate ->
        if candidate.current or not is_nil(candidate.usage_limit),
          do: %{candidate | current: false, usage_limit: nil},
          else: candidate
      end)
  end

  # The limits every session observed on catalog routes. Without the registry, no limit is known.
  @spec observed_usage_limits(state()) :: UsageLimits.t()
  defp observed_usage_limits(state) do
    InferenceRouteRegistry.usage_limits(route_registry(state))
  catch
    :exit, _reason -> UsageLimits.new()
  end

  @spec route_registry(state()) :: GenServer.server()
  defp route_registry(state) do
    state.provider.opts
    |> Keyword.get(:model_resolver_opts, [])
    |> inference_route_registry()
  end

  @spec model_resolution_opts(state(), keyword()) :: keyword()
  defp model_resolution_opts(state, extra \\ []) do
    base_opts =
      if state.provider.module == MingaAgent.Providers.Native,
        do: state.provider.opts,
        else: state.native_provider_opts

    base_opts
    |> Keyword.get(:model_resolver_opts, [])
    |> Keyword.merge(extra)
    |> Keyword.put_new_lazy(:config, fn -> native_agent_config(base_opts) end)
    |> Keyword.put_new_lazy(:credential_snapshot, state.credentials_snapshot_fn)
  end

  @spec native_agent_config(keyword()) :: AgentConfig.t()
  defp native_agent_config(opts) do
    Keyword.get_lazy(opts, :config, fn ->
      AgentConfig.resolve(
        Keyword.fetch!(opts, :options_server),
        Keyword.fetch!(opts, :hook_registry)
      )
    end)
  end

  @spec blocked_effect_state?(state()) :: boolean()
  defp blocked_effect_state?(%{continuation: continuation} = state) do
    effect_persistence_failed?(state) or
      Continuation.interrupted_checkpoint?(continuation) or
      (not is_nil(continuation.tool_checkpoint) and is_nil(continuation.active_request))
  end

  @spec model_change_allowed(state()) :: :ok | {:error, atom()}
  defp model_change_allowed(state) do
    cond do
      blocked_effect_state?(state) ->
        {:error, :effect_reconciliation_required}

      match?(%Request{}, state.continuation.active_request) ->
        {:error, :request_active}

      not is_nil(state.continuation.tool_checkpoint) ->
        {:error, :effect_reconciliation_required}

      match?({_owner, _dispatch}, state.continuation.dispatch) ->
        {:error, :dispatch_active}

      true ->
        :ok
    end
  end

  @typep route_admission :: ModelDiscovery.route_admission() | :not_required

  @spec apply_resolved_model_selection(state(), ModelSelection.t()) ::
          {:ok, state()} | {:error, term()}
  defp apply_resolved_model_selection(state, selection) do
    with :ok <- model_change_allowed(state),
         {:ok, admission} <- route_admission(state, selection) do
      apply_allowed_model_selection(state, selection, admission)
    end
  end

  @spec route_admission(state(), ModelSelection.t()) ::
          {:ok, route_admission()} | {:error, String.t()}
  defp route_admission(
         state,
         %ModelSelection{route: %{origin: {:contributed, _, _}}} = selection
       ),
       do: ModelDiscovery.route_admission(self(), selection, state.model_discovery_opts)

  defp route_admission(_state, _selection), do: {:ok, :not_required}

  @spec apply_allowed_model_selection(state(), ModelSelection.t(), route_admission()) ::
          {:ok, state()} | {:error, term()}
  defp apply_allowed_model_selection(%{provider: provider} = state, selection, admission)
       when ProviderLifecycle.is_detached(provider) do
    prepared =
      state |> install_model_selection(selection) |> install_credential_readiness(:configured)

    case start_loaded_provider(prepared) do
      {:ok, staged} ->
        case commit_model_selection(staged, state, selection, admission) do
          {:ok, committed} ->
            {:ok, finish_loaded_provider_attachment(committed, state.provider)}

          {:error, _reason} = error ->
            stop_provider_lifecycle(staged)
            error
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp apply_allowed_model_selection(state, selection, admission) do
    commit_model_selection(state, state, selection, admission)
  end

  @spec commit_model_selection(state(), state(), ModelSelection.t(), route_admission()) ::
          {:ok, state()} | {:error, term()}
  defp commit_model_selection(state, previous, selection, admission) do
    transition = ModelSwitch.transition(previous.model_selection, selection)
    operation = {:model, selection, transition, saved_model_selection(previous)}

    with {:ok, committed, :ok} <- refresh_continuation_prefix(state, operation, :wait, admission) do
      {:ok,
       %{committed | route_rollback_failure: nil}
       |> commit_connection_selection(previous)
       |> install_credential_readiness(:configured)
       |> broadcast_credential_readiness()
       |> publish_connection()}
    end
  end

  @spec install_model_selection(state(), ModelSelection.t()) :: state()
  defp install_model_selection(state, selection) do
    stable_id = ModelSelection.id(selection)
    provider_name = selection.route.model_provider

    provider_opts =
      state.provider.opts
      |> Keyword.put(:model, stable_id)
      |> Keyword.put(:provider, provider_name)
      |> maybe_put_model_selection(selection)

    lifecycle =
      ProviderLifecycle.replace(
        state.provider,
        stable_id,
        provider_name,
        provider_opts
      )

    %{
      state
      | provider: lifecycle,
        model_selection: selection,
        pending_thinking_level: nil,
        unresolved_route: nil,
        credentials_configured: true,
        initial_resolution_problem?: false
    }
  end

  @spec next_model_candidate([ModelCandidate.t()]) :: ModelCandidate.t() | nil
  defp next_model_candidate([]), do: nil

  defp next_model_candidate([first | _rest] = candidates) do
    case Enum.find_index(candidates, & &1.current) do
      nil -> first
      index -> Enum.at(candidates, index + 1, first)
    end
  end

  @spec provider_restart_options(keyword()) :: keyword()
  defp provider_restart_options(opts) do
    Enum.reduce(@provider_restart_options, [], fn {session_key, lifecycle_key}, restart_opts ->
      case Keyword.fetch(opts, session_key) do
        {:ok, value} -> Keyword.put(restart_opts, lifecycle_key, value)
        :error -> restart_opts
      end
    end)
  end

  @spec session_provider_configuration(module(), String.t(), keyword()) :: {String.t(), keyword()}
  defp session_provider_configuration(MingaAgent.Providers.Native, model, provider_opts) do
    provider = session_model_provider(model)

    provider_opts =
      provider_opts
      |> Keyword.put(:model, model)
      |> maybe_put_provider(provider)

    {session_provider_name(provider, provider_opts), provider_opts}
  end

  defp session_provider_configuration(_provider_module, model, provider_opts) do
    provider_opts =
      if model in ["", AgentConfig.unconfigured_model()] do
        Keyword.delete(provider_opts, :model)
      else
        Keyword.put(provider_opts, :model, model)
      end

    {session_provider_name(nil, provider_opts), provider_opts}
  end

  @spec external_provider_identity(
          ModelSelection.t() | nil,
          ProviderResolver.resolved(),
          String.t(),
          String.t()
        ) :: {String.t(), String.t()}
  defp external_provider_identity(
         %ModelSelection{route: %{model_provider: selected_provider}},
         _resolution,
         _provider_name,
         model_name
       ),
       do: {selected_provider, model_name}

  defp external_provider_identity(
         nil,
         %ProviderResolver.Resolved{module: module, id: id, display_name: display_name},
         _provider_name,
         model_name
       )
       when module != MingaAgent.Providers.Native and id not in ["explicit", "unconfigured"] do
    effective_model =
      if model_name in ["", AgentConfig.unconfigured_model()],
        do: display_name,
        else: model_name

    {display_name, effective_model}
  end

  defp external_provider_identity(nil, _resolution, provider_name, model_name),
    do: {provider_name, model_name}

  @spec session_model_provider(String.t()) :: String.t() | nil
  defp session_model_provider(model) do
    case AgentConfig.extract_provider_prefix(model) do
      "" -> nil
      provider -> String.downcase(provider)
    end
  end

  @spec session_provider_name(String.t() | nil, keyword()) :: String.t()
  defp session_provider_name(provider, _provider_opts) when is_binary(provider), do: provider

  # The editor passes an empty provider while no model is selected. A saved record requires a
  # provider name, so a blank one falls back to the same "unknown" name as an absent one.
  defp session_provider_name(_provider, provider_opts) do
    case provider_opts |> Keyword.get(:provider) |> to_string() do
      "" -> "unknown"
      provider -> provider
    end
  end

  @spec maybe_put_provider(keyword(), String.t() | nil) :: keyword()
  defp maybe_put_provider(provider_opts, nil), do: provider_opts
  defp maybe_put_provider(provider_opts, ""), do: provider_opts

  defp maybe_put_provider(provider_opts, provider) when is_binary(provider) do
    Keyword.put(provider_opts, :provider, provider)
  end

  @spec session_model_name(keyword(), keyword(), module()) :: String.t()
  defp session_model_name(opts, provider_opts, MingaAgent.Providers.Native) do
    unconfigured_model = AgentConfig.unconfigured_model()

    case Keyword.get(opts, :model_name) do
      model when is_binary(model) and model != "" and model != unconfigured_model ->
        model

      _ ->
        provider_model_name(provider_opts, unconfigured_model) ||
          AgentConfig.configured_model(Keyword.get(opts, :options_server, Options)) ||
          unconfigured_model
    end
  end

  defp session_model_name(opts, provider_opts, _provider_module) do
    unconfigured_model = AgentConfig.unconfigured_model()

    case Keyword.get(opts, :model_name) do
      model when is_binary(model) and model != "" and model != unconfigured_model ->
        model

      _ ->
        provider_model_name(provider_opts, unconfigured_model) || unconfigured_model
    end
  end

  @spec provider_model_name(keyword(), String.t()) :: String.t() | nil
  defp provider_model_name(provider_opts, unconfigured_model) do
    case Keyword.get(provider_opts, :model) do
      model when is_binary(model) and model != "" and model != unconfigured_model ->
        model

      _ ->
        nil
    end
  end

  @spec maybe_start_provider_result(state()) :: {state(), :ok | {:error, term()}}
  defp maybe_start_provider_result(%{session_id: id, provider_turn_fence: {id, _}} = state),
    do: {state, {:error, @unconfirmed_provider_turn}}

  defp maybe_start_provider_result(%{route_rollback_failure: failure} = state)
       when failure != nil do
    {state, {:error, {:provider_route_restore_failed, failure}}}
  end

  defp maybe_start_provider_result(%{provider: provider, credentials_configured: true} = state) do
    if provider_startable?(provider.module, provider.opts, provider.model_name) do
      case ProviderLifecycle.start(provider) do
        {:start, lifecycle} -> attempt_provider_start(%{state | provider: lifecycle})
        :unchanged -> {state, :ok}
      end
    else
      {state, :ok}
    end
  end

  defp maybe_start_provider_result(state), do: {state, :ok}

  @spec attempt_provider_start(state()) :: {state(), :ok | {:error, term()}}
  defp attempt_provider_start(state) do
    case measured_start_provider(state) do
      {:ok, pid, state} ->
        {attach_provider(state, pid), :ok}

      {:error, reason, state} ->
        state = report_provider_start_error(state, reason)

        state =
          if retryable_provider_failure?(reason),
            do: maybe_schedule_provider_restart(state),
            else: state

        broadcast(state, {:error, TurnExecution.error(state.turn_execution)})
        {state, {:error, TurnExecution.error(state.turn_execution)}}
    end
  end

  @spec attach_provider(state(), pid()) :: state()
  defp attach_provider(state, pid) do
    state |> attach_provider_process(pid) |> finish_provider_attachment()
  end

  # The provider decides where it works when it first starts.
  # The session reads that once and pins it into the provider's start options,
  # so a provider that starts again cannot decide again.
  # A conversation that began in this session works in the same place.
  # A restored conversation keeps the folder from its record.
  @spec capture_place(state()) :: state()
  defp capture_place(%{place: nil} = state) do
    case provider_working_folder(state) do
      nil -> state
      place -> state |> pin_place(place) |> place_conversation()
    end
  end

  defp capture_place(state), do: state

  @spec pin_place(state(), MingaAgent.WorkingFolder.t()) :: state()
  defp pin_place(state, place) do
    lifecycle = state.provider

    pinned =
      ProviderLifecycle.replace(
        lifecycle,
        lifecycle.model_name,
        lifecycle.provider_name,
        Keyword.put(lifecycle.opts, :working_folder, place)
      )

    %{state | place: place, provider: pinned}
  end

  # Decides the conversation's folder again now that the session's place is known.
  # A provider that starts after a restore must never give the restored conversation its own folder.
  @spec place_conversation(state()) :: state()
  defp place_conversation(state),
    do: %{state | working_folder: conversation_folder(state, state.recorded_folder)}

  # A conversation that began here, or a record that never ran a turn, works where the session does.
  # A restored one continues only when its folder is that place, and otherwise can only be read.
  @spec conversation_folder(state(), MingaAgent.WorkingFolder.t() | :undecided | :here) ::
          MingaAgent.WorkingFolder.t() | nil
  defp conversation_folder(state, recorded) when recorded in [:here, :undecided],
    do: state.place

  defp conversation_folder(state, {:unavailable, :not_recorded} = recorded) do
    # A record that names no folder, shown by a provider that has none: folders are not their concern.
    if declares_folder?(state.provider.module),
      do: MingaAgent.WorkingFolder.in_place(recorded, session_place(state)),
      else: nil
  end

  defp conversation_folder(state, recorded),
    do: MingaAgent.WorkingFolder.in_place(recorded, session_place(state))

  # Only a provider that declares a folder has one. For any other provider the session records none.
  @spec provider_working_folder(state()) :: MingaAgent.WorkingFolder.t() | nil
  defp provider_working_folder(state) do
    answer =
      dispatch_optional(state.provider.module, :working_folder, [
        ProviderLifecycle.pid(state.provider)
      ])

    case answer do
      {kind, root} = folder when kind in [:project, :folder, :scratch] and is_binary(root) ->
        folder

      {:unavailable, _reason} = unavailable ->
        unavailable

      _not_supported ->
        nil
    end
  catch
    :exit, _reason -> nil
  end

  @spec attach_provider_process(state(), pid()) :: state()
  defp attach_provider_process(state, pid) do
    Process.unlink(pid)
    monitor_ref = Process.monitor(pid)

    {:ok, lifecycle} = ProviderLifecycle.attach(state.provider, pid, monitor_ref)

    lifecycle =
      case ProviderLifecycle.health_check_delay(lifecycle) do
        nil ->
          lifecycle

        delay_ms ->
          timer_ref = :erlang.start_timer(delay_ms, self(), :provider_health)
          {:ok, lifecycle} = ProviderLifecycle.install_health_timer(lifecycle, timer_ref)
          lifecycle
      end

    %{state | provider: lifecycle}
  end

  @spec finish_provider_attachment(state()) :: state()
  defp finish_provider_attachment(state) do
    notify_provider_attachment(state, ProviderLifecycle.pid(state.provider))

    state = clear_provider_start_error(state)
    state = %{state | connection: Connection.provider_recovered(state.connection)}
    state = capture_place(state)

    state = apply_pending_thinking_level(state)
    state = maybe_show_auth_onboarding(state)
    dispatch_session_start(state)

    state
    |> publish_connection()
    |> warm_native_prefix()
  end

  @spec notify_provider_attachment(state(), pid()) :: :ok
  defp notify_provider_attachment(state, pid) do
    if is_pid(state.session_manager) do
      send(state.session_manager, {:session_provider_attached, state.session_id, self(), pid})
    end

    :ok
  end

  @spec clear_provider_start_error(state()) :: state()
  defp clear_provider_start_error(state) do
    if blocked_effect_state?(state) do
      state
    else
      case TurnExecution.recover(state.turn_execution) do
        {:changed, execution} ->
          state = announce_display_status(state, execution)
          %{state | turn_execution: execution}

        :unchanged ->
          state
      end
    end
  end

  @spec report_provider_start_error(state(), term()) :: state()
  defp report_provider_start_error(state, reason) do
    Minga.Log.error(:agent, "[Agent.Session] failed to start provider: #{inspect(reason)}")
    {:failed, lifecycle, lease} = ProviderLifecycle.failure(state.provider, reason)
    release_provider_lease(lease)

    state = %{
      state
      | provider: lifecycle,
        connection: Connection.provider_failed(state.connection, :startup_failed)
    }

    mark_provider_failed(state, format_error(reason))
  end

  @spec maybe_reset_provider_retry(ProviderLifecycle.t(), pid(), ProviderLifecycle.generation()) ::
          ProviderLifecycle.t()
  defp maybe_reset_provider_retry(lifecycle, pid, gen) do
    # A queued DOWN carries no uptime. The matching process must still be alive at the check.
    if Process.alive?(pid) do
      case ProviderLifecycle.reset_retry(lifecycle, {pid, gen}) do
        {:reset, healthy, nil} -> healthy
        {:stale, current} -> current
      end
    else
      lifecycle
    end
  end

  @spec handle_provider_death(state(), pid(), reference(), term()) :: state()
  defp handle_provider_death(state, pid, monitor_ref, reason) do
    case ProviderLifecycle.process_down(state.provider, pid, monitor_ref, reason) do
      {:failed, lifecycle, lease, health_timer} ->
        cancel_provider_timer(health_timer)
        state = cancel_external_tool_grace_timer(state)
        Minga.Log.warning(:agent, "[Agent.Session] provider process died: #{inspect(reason)}")
        state = end_admission_without_provider(state)
        release_provider_lease(lease)

        state = state |> Map.put(:provider, lifecycle) |> mark_connection_provider_failed()
        settle_provider_death(state)

      {:stopped, lifecycle, lease, health_timer} ->
        cancel_provider_timer(health_timer)
        release_provider_lease(lease)

        %{state | provider: lifecycle}
        |> settle_orphaned_external_tools(
          "Provider exited before reporting this tool's completion."
        )

      {:stale, _lifecycle} ->
        state
    end
  end

  @spec settle_provider_death(state()) :: state()
  defp settle_provider_death(%{session_id: id, provider_turn_fence: {id, _}} = state), do: state

  defp settle_provider_death(state) do
    message = "Agent provider crashed"

    state =
      if state.live_request_id,
        do: state |> append_error_message_once(message) |> notify_messages_changed(),
        else: state

    state = state |> mark_provider_failed(message) |> recover_interrupted_request()
    state = maybe_schedule_provider_restart(state)
    broadcast(state, {:error, TurnExecution.error(state.turn_execution)})
    state
  end

  @spec recover_interrupted_request(state()) :: state()
  defp recover_interrupted_request(state) do
    partial =
      case state.continuation.active_request do
        %Request{request_id: id} when state.live_request_id == id ->
          interrupted_reply(state)

        _not_live ->
          ""
      end

    state = revoke_execution_authority(state)

    cond do
      effect_persistence_failed?(state) ->
        state

      is_map(state.continuation.tool_checkpoint) ->
        {state, _notice?} = reconcile_interrupted_checkpoint_with_status(state, :aborted, partial)
        state

      true ->
        clear_interrupted_request(state, partial)
    end
  end

  @spec interrupted_reply(state()) :: String.t()
  defp interrupted_reply(%{
         provider: %{module: MingaAgent.Providers.Native},
         transcript: transcript
       }),
       do: Transcript.partial_answer(transcript)

  defp interrupted_reply(%{transcript: transcript}),
    do: Transcript.interrupted_reply(transcript)

  @spec interrupted_continuation(state()) :: Continuation.t()
  defp interrupted_continuation(state),
    do: Continuation.interrupt_request(state.continuation, saved_model_selection(state))

  @spec clear_interrupted_request(state(), String.t()) :: state()
  defp clear_interrupted_request(state, partial) do
    previous_continuation = state.continuation

    continuation =
      Continuation.interrupt_request(previous_continuation, saved_model_selection(state), partial)

    state = %{state | continuation: continuation}

    if continuation == previous_continuation do
      state
    else
      {persisted, _save_result} = persist_completed_boundary(state)
      persisted
    end
  end

  @spec retryable_provider_failure?(term()) :: boolean()
  defp retryable_provider_failure?(
         {:provider_unavailable, {:provider_status_unavailable, _id, _status}}
       ),
       do: false

  defp retryable_provider_failure?(
         {:provider_unavailable, {:provider_model_removed, _id, _display_name, _model}}
       ),
       do: false

  defp retryable_provider_failure?({:provider_unavailable, {:provider_disabled, _id}}), do: false
  defp retryable_provider_failure?({:provider_unavailable, {:provider_not_found, _id}}), do: false

  defp retryable_provider_failure?({:provider_unavailable, {:provider_registry_mismatch, _info}}),
    do: false

  defp retryable_provider_failure?(_reason), do: true

  @spec maybe_schedule_provider_restart(state()) :: state()
  defp maybe_schedule_provider_restart(state) do
    case ProviderLifecycle.retry(state.provider) do
      {:retry, lifecycle, delay_ms} ->
        token = make_ref()
        timer_ref = Process.send_after(self(), {:start_provider, token}, delay_ms)
        {:ok, lifecycle} = ProviderLifecycle.install_retry_timer(lifecycle, timer_ref, token)

        %{state | provider: lifecycle}
        |> put_provider_retrying_error(delay_ms)

      {:terminal_failure, lifecycle} ->
        state
        |> Map.put(:provider, lifecycle)
        |> put_provider_restart_exhausted_error()
    end
  end

  @spec await_provider_stop(pid(), reference()) :: :ok
  defp await_provider_stop(pid, monitor_ref) do
    Process.exit(pid, :shutdown)

    receive do
      {:DOWN, ^monitor_ref, :process, ^pid, _reason} ->
        :ok
    after
      @provider_stop_timeout_ms ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^monitor_ref, :process, ^pid, _reason} -> :ok
        end
    end
  end

  @spec cancel_provider_timer(ProviderLifecycle.retry_timer() | reference() | nil) :: :ok
  defp cancel_provider_timer(nil), do: :ok
  defp cancel_provider_timer({timer_ref, _token}), do: cancel_provider_timer(timer_ref)

  defp cancel_provider_timer(timer_ref) when is_reference(timer_ref) do
    _cancelled? = Process.cancel_timer(timer_ref)
    :ok
  end

  @spec stop_provider_lifecycle(state()) :: state()
  defp stop_provider_lifecycle(state) do
    state = state |> cancel_external_turn_watch() |> revoke_provider_help_calls()
    %{state | provider: stop_provider_process(state.provider)}
  end

  @spec stop_provider_process(ProviderLifecycle.t()) :: ProviderLifecycle.t()
  defp stop_provider_process(provider) do
    case ProviderLifecycle.stop(provider) do
      {:stop_provider, stopping, pid, monitor_ref, health_timer} ->
        cancel_provider_timer(health_timer)
        await_provider_stop(pid, monitor_ref)

        {:stopped, stopped, lease, _timer} =
          ProviderLifecycle.process_down(stopping, pid, monitor_ref)

        release_provider_lease(lease)
        stopped

      {:stop_detached, stopped, lease, retry_timer} ->
        cancel_provider_timer(retry_timer)
        release_provider_lease(lease)
        stopped
    end
  end

  @spec put_provider_retrying_error(state(), pos_integer()) :: state()
  defp put_provider_retrying_error(state, delay_ms) do
    seconds = Float.round(delay_ms / 1000, 1)
    attempts = ProviderLifecycle.retry_attempts(state.provider)
    max_attempts = state.provider.restart_policy.max_attempts
    cause = provider_restart_cause(state)

    message =
      "#{cause}. Retrying in #{seconds}s (attempt #{attempts}/#{max_attempts}). Press Ctrl-C to retry now, or run /clear to reset."

    {:ok, execution} = TurnExecution.update_failure(state.turn_execution, message)
    %{state | turn_execution: execution}
  end

  @spec put_provider_retry_blocked_error(state(), String.t()) :: state()
  defp put_provider_retry_blocked_error(state, message) do
    execution = TurnExecution.fail(state.turn_execution, message)
    broadcast(%{state | turn_execution: execution}, {:error, message})
  end

  @spec put_provider_restart_exhausted_error(state()) :: state()
  defp put_provider_restart_exhausted_error(state) do
    cause = provider_restart_cause(state)

    message =
      "#{cause}. Automatic restart stopped. Press Ctrl-C to retry now, or run /clear to reset."

    {:ok, execution} = TurnExecution.update_failure(state.turn_execution, message)
    %{state | turn_execution: execution}
  end

  @spec provider_restart_cause(state()) :: String.t()
  defp provider_restart_cause(state) do
    case TurnExecution.error(state.turn_execution) do
      message when is_binary(message) and message != "" -> String.trim_trailing(message, ".")
      nil -> "Agent provider unavailable"
    end
  end

  # Shows an onboarding message when no credentials are configured and the
  # native provider is active. Only fires once per session. Relies on the
  # `credentials_configured` flag set by `refresh_credentials_state/1`.
  @spec maybe_show_auth_onboarding(state()) :: state()
  defp maybe_show_auth_onboarding(state) do
    if state.provider.module == MingaAgent.Providers.Native and
         not state.credentials_configured do
      msg = onboarding_message()
      state = append_system_message(state, msg, :info)
      broadcast(state, {:system_message, msg, :info})
      state
    else
      state
    end
  end

  @spec onboarding_message() :: String.t()
  defp onboarding_message do
    """
    Welcome to Minga. Set up a provider to get started.

    Open a masked API key prompt for your provider:

      /auth anthropic           Anthropic Claude
      /auth openai              OpenAI GPT
      /auth google              Google Gemini
      /auth openrouter          OpenRouter (many models)
      /auth groq                Groq
      /auth deepseek            DeepSeek

    Or sign in with a ChatGPT subscription (OpenAI accounts only):

      /login                    Sign in via browser, no key needed
      /login --manual           Sign in by pasting a browser redirect

    Run /auth to see status for all providers.\
    """
  end

  @spec do_retry_send_error(state(), pos_integer(), pos_integer()) :: {:reply, term(), state()}
  defp do_retry_send_error(
         %{
           send_error_recovery: %SendErrorRecovery{
             offer: offer,
             message_id: message_id,
             kind: :retry,
             pending?: true
           }
         } = state,
         offer,
         message_id
       ) do
    {:reply, {:error, :retry_pending}, state}
  end

  defp do_retry_send_error(
         %{
           send_error_recovery:
             %SendErrorRecovery{
               offer: offer,
               message_id: message_id,
               kind: :retry,
               pending?: false
             } = recovery,
           round_recovery: %{offer: offer, message_id: message_id} = round
         } = state,
         offer,
         message_id
       ) do
    do_round_recovery(state, recovery, round)
  end

  defp do_retry_send_error(
         %{
           send_error_recovery:
             %SendErrorRecovery{
               offer: offer,
               message_id: message_id,
               kind: :retry,
               pending?: false
             } = recovery,
           last_turn_origin: origin
         } = state,
         offer,
         message_id
       ) do
    cond do
      blocked_effect_state?(state) ->
        {:reply, {:error, :effect_reconciliation_required}, state}

      TurnExecution.active?(state.turn_execution) ->
        {:reply, {:error, :turn_active}, state}

      is_nil(origin) or origin.tool_activity? or is_map(state.continuation.tool_checkpoint) or
          TurnExecution.active_tools(state.turn_execution) != [] ->
        state = downgrade_send_error_recovery_to_messages(state, recovery)
        {:reply, {:error, :unsafe_to_retry}, state}

      origin.model_selection != state.model_selection or origin.provider_id != state.provider.id ->
        {:reply, {:error, :provider_changed}, clear_send_error_recovery(state)}

      ProviderLifecycle.is_detached(state.provider) or
          not function_exported?(state.provider.module, :send_prompt, 2) ->
        {:reply, {:error, :provider_not_ready}, state}

      true ->
        execute_retry_send_error(state, recovery, origin)
    end
  end

  defp do_retry_send_error(state, _offer, _message_id),
    do: {:reply, {:error, :stale_offer}, state}

  @spec execute_retry_send_error(state(), SendErrorRecovery.t(), map()) ::
          {:reply, term(), state()}
  defp execute_retry_send_error(state, recovery, origin) do
    pending = SendErrorRecovery.mark_pending(recovery)

    state =
      %{state | send_error_recovery: pending}
      |> broadcast({:send_error_recovery_changed, pending})

    with {:ok, execution} <- TurnExecution.begin_turn(state.turn_execution),
         {:ok, prepared} <- prepare_provider_request(state),
         {:ok, turn_id} <- request_turn_id(prepared),
         retry_messages = retry_request_messages(prepared.continuation, origin),
         {:ok, request, continuation} <-
           Continuation.begin_exact_request(
             prepared.continuation,
             new_request_id(),
             turn_id,
             retry_messages
           ) do
      retry_origin = %{
        origin
        | request_id: request.request_id,
          messages: retry_messages,
          tool_activity?: false
      }

      candidate =
        %{prepared | continuation: continuation, last_turn_origin: retry_origin}
        |> put_request_authored_text(request.request_id, origin.authored_text)

      persist_and_dispatch_retry(state, candidate, request, execution)
    else
      {:pending, _token} ->
        {:reply, {:error, :provider_not_ready},
         install_send_error_recovery(state, :provider_error)}

      {:error, reason} ->
        {:reply, {:error, reason},
         install_send_error_recovery(state, classify_dispatch_failure_kind(reason))}
    end
  end

  # Reuse the retained history so gateway metadata stamped on interruption stays aligned with Continuation checks.
  @spec retry_request_messages(Continuation.t(), map()) :: [Message.t()]
  defp retry_request_messages(%Continuation{messages: [_ | _] = retained}, %{messages: original}) do
    if length(retained) == length(original), do: retained, else: original
  end

  defp retry_request_messages(_continuation, %{messages: original}), do: original

  @spec persist_and_dispatch_retry(state(), state(), Request.t(), TurnExecution.t()) ::
          {:reply, term(), state()}
  defp persist_and_dispatch_retry(previous, candidate, request, execution) do
    if CancellationGate.task_halt_reserved?(candidate.session_id) do
      {:reply, {:error, :task_rejecting}, clear_send_error_recovery(previous)}
    else
      do_persist_and_dispatch_retry(previous, candidate, request, execution)
    end
  end

  @spec do_persist_and_dispatch_retry(state(), state(), Request.t(), TurnExecution.t()) ::
          {:reply, term(), state()}
  defp do_persist_and_dispatch_retry(previous, candidate, request, execution) do
    {persisted, save_result} =
      if Persistence.enabled?(candidate.persistence) do
        durable = %{candidate | continuation: Continuation.mark_durable(candidate.continuation)}
        persist_boundary_candidate(previous, durable, :preserve)
      else
        {candidate, :ok}
      end

    case save_result do
      :ok ->
        CancellationGate.ensure_turn_gate(
          self(),
          persisted.session_id,
          {persisted.session_id, request.request_id}
        )

        facts = %{
          started_at_ms: System.monotonic_time(:millisecond),
          entry_id: nil,
          files: MapSet.new()
        }

        request_state = %{
          persisted
          | reply_facts: facts,
            live_request_id: request.request_id,
            transcript: Transcript.begin_request(persisted.transcript)
        }

        send_retry_request(request_state, request, execution)

      {:error, reason} ->
        {:reply, {:error, {:conversation_persistence_failed, reason}},
         install_send_error_recovery(persisted, :provider_error)}
    end
  end

  @spec send_retry_request(state(), Request.t(), TurnExecution.t()) :: {:reply, term(), state()}
  defp send_retry_request(request_state, request, execution) do
    case send_admitted_prompt(request_state, request, execution) do
      {:ok, started} ->
        {:reply, :ok, started}

      {:error, reason, failed_state} ->
        {:reply, {:error, reason},
         install_send_error_recovery(failed_state, classify_dispatch_failure_kind(reason))}
    end
  end

  @spec install_send_error_recovery(state(), Event.Error.kind()) :: state()
  defp install_send_error_recovery(state, error_kind) do
    case {Transcript.last_entry_id(state.transcript), send_error_recovery_kind(state, error_kind)} do
      {message_id, kind}
      when is_integer(message_id) and message_id > 0 and not is_nil(kind) ->
        offer = System.unique_integer([:positive, :monotonic]) + 1
        recovery = SendErrorRecovery.new(message_id, offer, kind)

        %{state | send_error_recovery: recovery}
        |> broadcast({:send_error_recovery_changed, recovery})

      _none ->
        clear_send_error_recovery(state)
    end
  end

  @timeout_continue_prompt "Your previous response was interrupted mid-stream. Please continue from where you left off. Do not repeat what you already said."

  @spec handle_overload_provider_error(state(), Event.Error.t()) :: state()
  defp handle_overload_provider_error(state, event) do
    kind = overload_recovery_kind(state)
    state = report_turn_error(state, humanize_error(event, state))
    message_id = Transcript.last_entry_id(state.transcript)
    %{state | pending_error_recovery: {:overloaded, message_id, kind}}
  end

  @spec overload_recovery_kind(state()) :: :retry | :open_messages
  # An external agent can run tools without reporting any effects to Session.
  defp overload_recovery_kind(%{provider: %{module: MingaAgent.Providers.Native}} = state) do
    if safe_to_retry_turn?(state), do: :retry, else: :open_messages
  end

  defp overload_recovery_kind(_state), do: :open_messages

  @spec handle_timeout_provider_error(state(), Event.Error.t()) :: state()
  defp handle_timeout_provider_error(state, event) do
    {mode, checkpoint_safety} = classify_timeout_recovery(state, event)

    partial_text =
      if mode == :continue_partial,
        do: Transcript.partial_answer(state.transcript),
        else: ""

    message = timeout_error_message(mode, checkpoint_safety, event)
    message = name_timeout_route(state, message)
    state = report_turn_error(state, message)
    error_message_id = Transcript.last_entry_id(state.transcript)

    pending = %{
      mode: mode,
      checkpoint_safety: checkpoint_safety,
      message_id: error_message_id,
      partial_text: partial_text
    }

    state = %{state | pending_error_recovery: pending}

    state =
      case {checkpoint_safety, mode} do
        {:no_checkpoint, :retry_round} ->
          install_send_error_recovery(state, :timeout)

        {safety, _mode}
        when safety in [
               :indeterminate,
               :incomplete,
               :tool_activity,
               :opaque_provider,
               :no_continue
             ] ->
          install_recovery_at(state, error_message_id, :open_messages)

        _await_reconciliation ->
          state
      end

    announce_model_limit(state, event, message)
  end

  @typep timeout_mode :: :retry_round | :continue_partial
  @typep timeout_safety ::
           :safe
           | :saved_round
           | :indeterminate
           | :incomplete
           | :tool_activity
           | :opaque_provider
           | :no_checkpoint
           | :no_continue

  @spec classify_timeout_recovery(state(), Event.Error.t()) :: {timeout_mode(), timeout_safety()}
  defp classify_timeout_recovery(state, event) do
    mode = if event.recovery == :continue, do: :continue_partial, else: :retry_round
    {mode, timeout_recovery_safety(state, mode)}
  end

  @spec timeout_recovery_safety(state(), timeout_mode()) :: timeout_safety()
  defp timeout_recovery_safety(state, mode) do
    cond do
      mode == :continue_partial and not function_exported?(state.provider.module, :continue, 2) ->
        :no_continue

      is_map(state.continuation.tool_checkpoint) ->
        checkpoint_recovery_safety(state.continuation.tool_checkpoint)

      TurnExecution.active_tools(state.turn_execution) != [] ->
        :indeterminate

      is_map(state.last_turn_origin) and state.last_turn_origin.tool_activity? ->
        :tool_activity

      mode == :retry_round and is_registered_external_provider(state.provider) ->
        :opaque_provider

      is_map(state.round_retry_origin) and not state.round_retry_origin.tool_activity? ->
        :saved_round

      true ->
        :no_checkpoint
    end
  end

  @spec checkpoint_recovery_safety(Continuation.tool_checkpoint()) ::
          :safe | :indeterminate | :incomplete
  defp checkpoint_recovery_safety(%{calls: calls}) do
    cond do
      Enum.any?(calls, &(&1.status == :admitted)) -> :indeterminate
      Enum.any?(calls, &(&1.status == :pending)) -> :incomplete
      true -> :safe
    end
  end

  @spec timeout_lead(Event.Error.t()) :: String.t()
  defp timeout_lead(%Event.Error{
         message: "The model stream stalled without progress for " <> _rest = message
       }) do
    String.trim_trailing(message, ".") <> " and timed out"
  end

  defp timeout_lead(_event), do: "The model response timed out"

  @spec timeout_error_message(timeout_mode(), timeout_safety(), Event.Error.t()) :: String.t()
  defp timeout_error_message(mode, safety, event),
    do: format_timeout_error_message(mode, safety, timeout_lead(event))

  @spec format_timeout_error_message(timeout_mode(), timeout_safety(), String.t()) :: String.t()
  defp format_timeout_error_message(_mode, :opaque_provider, lead),
    do:
      "#{lead}. Minga cannot safely retry because it cannot verify whether this provider ran any tools."

  defp format_timeout_error_message(_mode, :no_continue, lead),
    do: "#{lead}, and Continue is unavailable for this provider."

  defp format_timeout_error_message(_mode, :indeterminate, lead),
    do:
      "#{lead}, and automatic retry is unavailable because a tool call has an unknown outcome. Review the tool result before sending a follow-up."

  defp format_timeout_error_message(_mode, :incomplete, lead),
    do:
      "#{lead}, and automatic retry is unavailable because a tool call did not finish. Review the tool history before sending a follow-up."

  defp format_timeout_error_message(_mode, :tool_activity, lead),
    do: "#{lead}, and automatic retry is unavailable because tool actions may already have run."

  defp format_timeout_error_message(:continue_partial, :safe, lead),
    do:
      "#{lead} after completed tool work. Your partial response and tool history are preserved. Select Continue to ask the model to finish."

  defp format_timeout_error_message(:retry_round, :safe, lead),
    do:
      "#{lead} after completed tool work. Select Retry to run this model round again without rerunning completed tools."

  defp format_timeout_error_message(:retry_round, :saved_round, lead),
    do: "#{lead}. Select Retry to try this model round again."

  defp format_timeout_error_message(:continue_partial, safety, lead)
       when safety in [:saved_round, :no_checkpoint],
       do:
         "#{lead}. Your partial response is preserved. Select Continue to ask the model to finish."

  defp format_timeout_error_message(:retry_round, :no_checkpoint, lead),
    do: "#{lead}. Try again when you're ready."

  @spec resolve_reported_error_recovery(state()) :: state()
  defp resolve_reported_error_recovery(%{pending_error_recovery: nil} = state),
    do: ensure_send_error_recovery_safe(state)

  defp resolve_reported_error_recovery(%{pending_error_recovery: {:overloaded, id, kind}} = state) do
    kind = if kind == :retry, do: overload_recovery_kind(state), else: kind
    install_recovery_at(%{state | pending_error_recovery: nil}, id, kind)
  end

  defp resolve_reported_error_recovery(%{pending_error_recovery: pending} = state) do
    state = %{state | pending_error_recovery: nil}

    case {pending.checkpoint_safety, pending.mode} do
      {safety, _mode}
      when safety in [:indeterminate, :incomplete, :tool_activity, :opaque_provider, :no_continue] ->
        install_recovery_at(state, pending.message_id, :open_messages)

      {:no_checkpoint, :retry_round} ->
        ensure_send_error_recovery_safe(state)

      _safe_or_continue ->
        finalize_round_recovery(state, pending)
    end
  end

  @spec finalize_round_recovery(state(), map()) :: state()
  defp finalize_round_recovery(state, pending) do
    cond do
      blocked_effect_state?(state) or is_map(state.continuation.tool_checkpoint) ->
        downgrade_timeout_with_reason(
          state,
          "The model response timed out, and retry is unavailable because tool state could not be saved or reconciled."
        )

      TurnExecution.active_tools(state.turn_execution) != [] ->
        downgrade_timeout_with_reason(
          state,
          "The model response timed out, and automatic retry is unavailable because a tool call is still running."
        )

      ProviderLifecycle.is_detached(state.provider) or
          not round_recovery_provider_ready?(state, pending.mode) ->
        downgrade_timeout_with_reason(
          state,
          "The model response timed out, and automatic retry is unavailable because the provider is not ready."
        )

      not round_recovery_origin_matches?(state) ->
        downgrade_timeout_with_reason(
          state,
          "The model response timed out, and automatic retry is unavailable because the model changed."
        )

      pending.mode == :retry_round and state.continuation.messages == [] ->
        downgrade_timeout_with_reason(
          state,
          "The model response timed out, and automatic retry is unavailable because there is no saved round history to replay."
        )

      true ->
        install_round_recovery(state, pending.message_id, pending.mode, pending.partial_text)
    end
  end

  @spec downgrade_timeout_with_reason(state(), String.t()) :: state()
  defp downgrade_timeout_with_reason(state, message) do
    state = report_turn_error(state, name_timeout_route(state, message))
    install_recovery_at(state, Transcript.last_entry_id(state.transcript), :open_messages)
  end

  @spec name_timeout_route(state(), String.t()) :: String.t()
  defp name_timeout_route(
         %{
           model_selection: %ModelSelection{
             route: %{origin: {:contributed, id, _}, provider_label: label}
           }
         },
         message
       ) do
    if is_binary(label) and label != "" and label != id do
      "#{label}: #{message} (route: #{id})"
    else
      "#{id}: #{message}"
    end
  end

  defp name_timeout_route(
         %{
           model_selection: %ModelSelection{
             route: %{id: route_id, model_provider: provider, provider_label: label}
           }
         },
         message
       ) do
    prefix = label || provider

    cond do
      is_binary(prefix) and prefix != "" and prefix != route_id ->
        "#{prefix}: #{message} (route: #{route_id})"

      is_binary(route_id) and route_id != "" ->
        "#{route_id}: #{message}"

      true ->
        message
    end
  end

  defp name_timeout_route(_state, message), do: message

  @spec round_recovery_provider_ready?(state(), :retry_round | :continue_partial) :: boolean()
  defp round_recovery_provider_ready?(state, :retry_round),
    do: function_exported?(state.provider.module, :send_prompt, 2)

  defp round_recovery_provider_ready?(state, :continue_partial),
    do: function_exported?(state.provider.module, :continue, 2)

  @spec round_recovery_origin_matches?(state()) :: boolean()
  defp round_recovery_origin_matches?(state) do
    case state.round_retry_origin || state.last_turn_origin do
      nil ->
        true

      origin ->
        origin.model_selection == state.model_selection and
          origin.provider_id == state.provider.id
    end
  end

  @spec install_round_recovery(
          state(),
          pos_integer() | nil,
          :retry_round | :continue_partial,
          String.t()
        ) ::
          state()
  defp install_round_recovery(state, message_id, mode, partial_text)
       when is_integer(message_id) and message_id > 0 do
    offer = System.unique_integer([:positive, :monotonic]) + 1
    label = if mode == :continue_partial, do: "Continue", else: "Retry"
    recovery = SendErrorRecovery.new(message_id, offer, :retry, label)

    round = %{
      offer: offer,
      message_id: message_id,
      mode: mode,
      partial_text: partial_text,
      model_selection: state.model_selection,
      provider_id: state.provider.id
    }

    %{state | send_error_recovery: recovery, round_recovery: round}
    |> broadcast({:send_error_recovery_changed, recovery})
  end

  defp install_round_recovery(state, _message_id, _mode, _partial_text),
    do: clear_send_error_recovery(state)

  @spec timeout_continue_prompt(String.t()) :: String.t()
  defp timeout_continue_prompt(partial_text)
       when is_binary(partial_text) and partial_text != "" do
    "Your previous response was interrupted mid-stream after you wrote the following partial text:\n\n" <>
      partial_text <>
      "\n\nPlease continue from where you left off. Do not repeat what you already said."
  end

  defp timeout_continue_prompt(_empty), do: @timeout_continue_prompt

  @spec install_recovery_at(state(), pos_integer() | nil, SendErrorRecovery.kind()) :: state()
  defp install_recovery_at(state, message_id, kind)
       when is_integer(message_id) and message_id > 0 do
    offer = System.unique_integer([:positive, :monotonic]) + 1
    recovery = SendErrorRecovery.new(message_id, offer, kind)

    %{state | send_error_recovery: recovery, round_recovery: nil}
    |> broadcast({:send_error_recovery_changed, recovery})
  end

  defp install_recovery_at(state, _message_id, _kind), do: clear_send_error_recovery(state)

  @spec do_round_recovery(state(), SendErrorRecovery.t(), map()) :: {:reply, term(), state()}
  defp do_round_recovery(state, recovery, round) do
    cond do
      blocked_effect_state?(state) ->
        {:reply, {:error, :effect_reconciliation_required}, state}

      TurnExecution.active?(state.turn_execution) ->
        {:reply, {:error, :turn_active}, state}

      is_map(state.continuation.tool_checkpoint) or
          TurnExecution.active_tools(state.turn_execution) != [] ->
        state = downgrade_send_error_recovery_to_messages(state, recovery)
        {:reply, {:error, :unsafe_to_retry}, state}

      round.model_selection != state.model_selection or round.provider_id != state.provider.id ->
        {:reply, {:error, :provider_changed}, clear_send_error_recovery(state)}

      ProviderLifecycle.is_detached(state.provider) or
          not round_recovery_provider_ready?(state, round.mode) ->
        {:reply, {:error, :provider_not_ready}, state}

      true ->
        execute_round_recovery(state, recovery, round)
    end
  end

  @spec execute_round_recovery(state(), SendErrorRecovery.t(), map()) :: {:reply, term(), state()}
  defp execute_round_recovery(state, recovery, %{mode: :retry_round} = round) do
    pending = SendErrorRecovery.mark_pending(recovery)

    state =
      %{state | send_error_recovery: pending, round_recovery: nil}
      |> broadcast({:send_error_recovery_changed, pending})

    with {:ok, execution} <- TurnExecution.begin_turn(state.turn_execution),
         {:ok, prepared} <- prepare_provider_request(state),
         {:ok, turn_id} <- request_turn_id(prepared),
         [_ | _] = retry_messages <- prepared.continuation.messages,
         {:ok, request, continuation} <-
           Continuation.begin_exact_request(
             prepared.continuation,
             new_request_id(),
             turn_id,
             retry_messages
           ) do
      origin = %{
        request_id: request.request_id,
        model_selection: round.model_selection,
        provider_id: round.provider_id,
        tool_activity?: false
      }

      candidate = %{
        prepared
        | continuation: continuation,
          last_turn_origin: nil,
          round_retry_origin: origin,
          round_recovery: nil
      }

      persist_and_dispatch_retry(state, candidate, request, execution)
    else
      [] ->
        {:reply, {:error, :unsafe_to_retry},
         install_recovery_at(state, recovery.message_id, :open_messages)}

      {:pending, _token} ->
        {:reply, {:error, :provider_not_ready},
         install_send_error_recovery(state, :provider_error)}

      {:error, reason} ->
        {:reply, {:error, reason},
         install_send_error_recovery(state, classify_dispatch_failure_kind(reason))}
    end
  end

  defp execute_round_recovery(state, recovery, %{mode: :continue_partial} = round) do
    pending = SendErrorRecovery.mark_pending(recovery)

    state =
      %{state | send_error_recovery: pending, round_recovery: nil}
      |> broadcast({:send_error_recovery_changed, pending})

    case TurnExecution.begin_turn(state.turn_execution) do
      {:ok, execution} ->
        case continue_provider_request(
               %{state | overflow_recovery: nil, last_turn_origin: nil, round_recovery: nil},
               execution,
               timeout_continue_prompt(Map.get(round, :partial_text, ""))
             ) do
          {:reply, :ok, continued} ->
            origin = %{
              request_id: continued.continuation.active_request.request_id,
              model_selection: continued.model_selection,
              provider_id: continued.provider.id,
              tool_activity?: false
            }

            {:reply, :ok,
             %{
               continued
               | round_retry_origin: origin,
                 transcript: Transcript.begin_request(continued.transcript)
             }}

          {:reply, {:error, reason}, failed_state} ->
            {:reply, {:error, reason},
             install_send_error_recovery(failed_state, classify_dispatch_failure_kind(reason))}
        end

      {:error, reason} ->
        {:reply, {:error, reason},
         install_send_error_recovery(state, classify_dispatch_failure_kind(reason))}
    end
  end

  @spec send_error_recovery_kind(state(), Event.Error.kind()) ::
          SendErrorRecovery.kind() | nil
  defp send_error_recovery_kind(state, error_kind)
       when error_kind in [:timeout, :unreachable, :rate_limited] do
    if safe_to_retry_turn?(state), do: :retry, else: :open_messages
  end

  defp send_error_recovery_kind(_state, :auth_failed), do: :sign_in

  defp send_error_recovery_kind(_state, kind) when kind in [:usage_limit_reached, :invalid_model],
    do: :choose_model

  defp send_error_recovery_kind(_state, :context_transition_required), do: nil
  defp send_error_recovery_kind(_state, _other), do: :open_messages

  @spec safe_to_retry_turn?(state()) :: boolean()
  defp safe_to_retry_turn?(%{last_turn_origin: origin} = state) when is_map(origin) do
    not origin.tool_activity? and
      is_nil(state.continuation.tool_checkpoint) and
      TurnExecution.active_tools(state.turn_execution) == [] and
      not blocked_effect_state?(state) and
      origin.model_selection == state.model_selection and
      origin.provider_id == state.provider.id and
      function_exported?(state.provider.module, :send_prompt, 2)
  end

  defp safe_to_retry_turn?(_state), do: false

  @spec ensure_send_error_recovery_safe(state()) :: state()
  defp ensure_send_error_recovery_safe(
         %{send_error_recovery: %SendErrorRecovery{kind: :retry} = recovery} = state
       ) do
    if safe_to_retry_turn?(state),
      do: state,
      else: downgrade_send_error_recovery_to_messages(state, recovery)
  end

  defp ensure_send_error_recovery_safe(state), do: state

  @spec downgrade_send_error_recovery_to_messages(state(), SendErrorRecovery.t()) :: state()
  defp downgrade_send_error_recovery_to_messages(state, %SendErrorRecovery{message_id: msg_id}) do
    offer = System.unique_integer([:positive, :monotonic]) + 1
    recovery = SendErrorRecovery.new(msg_id, offer, :open_messages)

    %{state | send_error_recovery: recovery, round_recovery: nil}
    |> broadcast({:send_error_recovery_changed, recovery})
  end

  @spec clear_send_error_recovery(state()) :: state()
  defp clear_send_error_recovery(
         %{send_error_recovery: nil, round_recovery: nil, pending_error_recovery: nil} = state
       ),
       do: state

  defp clear_send_error_recovery(state) do
    %{state | send_error_recovery: nil, round_recovery: nil, pending_error_recovery: nil}
    |> broadcast({:send_error_recovery_changed, nil})
  end

  @spec announce_send_error_recovery_change(state(), state(), state()) :: state()
  defp announce_send_error_recovery_change(
         broadcast_state,
         %{send_error_recovery: previous},
         %{send_error_recovery: next}
       )
       when previous != next,
       do: broadcast(broadcast_state, {:send_error_recovery_changed, next})

  defp announce_send_error_recovery_change(broadcast_state, _previous, _next), do: broadcast_state

  @spec mark_turn_tool_activity(state()) :: state()
  defp mark_turn_tool_activity(state) do
    state =
      case state.last_turn_origin do
        %{} = origin -> %{state | last_turn_origin: %{origin | tool_activity?: true}}
        nil -> state
      end

    state =
      case state.round_retry_origin do
        %{} = origin -> %{state | round_retry_origin: %{origin | tool_activity?: true}}
        nil -> state
      end

    ensure_send_error_recovery_safe(state)
  end

  @spec effective_error_kind(Event.Error.t()) :: Event.Error.kind()
  defp effective_error_kind(%Event.Error{kind: :unknown, message: message})
       when is_binary(message) do
    case classify_legacy_error(message) do
      :timeout -> :timeout
      :unreachable -> :unreachable
      :rate_limited -> :rate_limited
      :auth_failed -> :auth_failed
      :usage_limit_reached -> :usage_limit_reached
      _other -> :unknown
    end
  end

  defp effective_error_kind(%Event.Error{kind: kind}), do: kind

  @spec classify_dispatch_failure_kind(term()) :: Event.Error.kind()
  defp classify_dispatch_failure_kind(:timeout), do: :timeout

  defp classify_dispatch_failure_kind(reason)
       when reason in [:nxdomain, :econnrefused, :closed, :enetunreach, :ehostunreach],
       do: :unreachable

  defp classify_dispatch_failure_kind({:http_streaming_failed, inner}),
    do: classify_dispatch_failure_kind(inner)

  defp classify_dispatch_failure_kind(%{status: 429}), do: :rate_limited
  defp classify_dispatch_failure_kind(%{"status" => 429}), do: :rate_limited

  defp classify_dispatch_failure_kind(%{status: status}) when status in [401, 403],
    do: :auth_failed

  defp classify_dispatch_failure_kind(%{"status" => status}) when status in [401, 403],
    do: :auth_failed

  defp classify_dispatch_failure_kind({:credential_unavailable, _}), do: :auth_failed
  defp classify_dispatch_failure_kind({:provider_build_failed, _}), do: :auth_failed
  defp classify_dispatch_failure_kind(:invalid_format), do: :invalid_model

  defp classify_dispatch_failure_kind(reason) when is_binary(reason) do
    case classify_legacy_error(reason) do
      :timeout -> :timeout
      :unreachable -> :unreachable
      :rate_limited -> :rate_limited
      :auth_failed -> :auth_failed
      :usage_limit_reached -> :usage_limit_reached
      _other -> :provider_error
    end
  end

  defp classify_dispatch_failure_kind(_other), do: :provider_error

  @spec humanize_error(Event.Error.t(), state()) :: String.t()
  defp humanize_error(%Event.Error{kind: :overloaded}, _state), do: Event.Error.overload_message()

  # A contributed route already turned its failure into one actionable sentence.
  defp humanize_error(%Event.Error{kind: kind, message: message}, %{
         model_selection: %ModelSelection{route: %{request_provider: :contributed}}
       })
       when kind not in [:unknown, :context_transition_required] and is_binary(message) and
              message != "",
       do: message

  defp humanize_error(%Event.Error{kind: kind, message: message}, %{provider: provider})
       when is_registered_external_provider(provider) and
              kind not in [:unknown, :context_transition_required] and is_binary(message) and
              message != "" do
    if raw_struct_dump?(message) do
      transcript_error_message(%Event.Error{kind: kind, message: message}, "provider")
    else
      message
    end
  end

  defp humanize_error(%Event.Error{provider: provider} = event, state) do
    transcript_error_message(event, provider || provider_slug(state))
  end

  # `:unknown` is the compatibility path for external providers and old persisted events.
  @doc false
  @spec transcript_error_message(Event.Error.t(), String.t()) :: String.t()
  def transcript_error_message(%Event.Error{kind: :unknown, message: message}, provider) do
    humanize_legacy_error(message, provider)
  end

  def transcript_error_message(%Event.Error{kind: kind, message: message}, provider) do
    humanize_error_kind(kind, message, provider)
  end

  @spec humanize_error_kind(Event.Error.kind(), String.t(), String.t()) :: String.t()
  defp humanize_error_kind(:auth_failed, _message, provider),
    do: "Couldn't authenticate with #{provider_label(provider)}. #{auth_hint(provider)}"

  defp humanize_error_kind(:rate_limited, _message, _provider),
    do: "The model provider is rate limiting requests. Wait a moment, then try again."

  defp humanize_error_kind(:overloaded, _message, _provider), do: Event.Error.overload_message()

  # The provider already named the plan and its local reset time.
  defp humanize_error_kind(:usage_limit_reached, message, _provider), do: message

  defp humanize_error_kind(:timeout, _message, _provider),
    do: "The model response timed out. Try again when you're ready."

  defp humanize_error_kind(:unreachable, _message, _provider),
    do: "Couldn't reach the model provider. Check your network connection, then try again."

  defp humanize_error_kind(:invalid_model, message, _provider), do: message

  defp humanize_error_kind(:context_transition_required, _message, _provider),
    do: Event.Error.context_transition_message()

  defp humanize_error_kind(:provider_error, message, "apple"), do: message
  defp humanize_error_kind(:request_admission_refused, message, _provider), do: message

  defp humanize_error_kind(:provider_error, _message, _provider) do
    "The model provider returned an unexpected error. Open Messages for details, or pick another configured model with /model."
  end

  defp humanize_error_kind(:tool_error, message, _provider), do: message

  defp humanize_error_kind(:internal_error, _message, _provider) do
    "The model provider returned an unexpected error. Open Messages for details, or pick another configured model with /model."
  end

  @type legacy_error_kind ::
          :auth_failed
          | :usage_limit_reached
          | :rate_limited
          | :timeout
          | :unreachable
          | :raw_dump
          | :passthrough

  @spec humanize_legacy_error(String.t(), String.t()) :: String.t()
  defp humanize_legacy_error(message, provider) when is_binary(message) do
    humanize_legacy_error_kind(classify_legacy_error(message), message, provider)
  end

  @spec classify_legacy_error(String.t()) :: legacy_error_kind()
  defp classify_legacy_error(message) do
    classify_legacy_error_checks([
      {:auth_failed,
       String.match?(message, ~r/\b(401|403)\b/) or
         String.contains?(message, [
           "unauthorized",
           "Unauthorized",
           "invalid_api_key",
           "api_key",
           "API_KEY",
           "provider_build_failed",
           "Failed to build",
           "Couldn't authenticate"
         ])},
      {:usage_limit_reached, UsageLimit.message_signal?(message)},
      {:rate_limited,
       String.match?(message, ~r/\b429\b/) or String.contains?(message, "rate limit")},
      {:timeout, String.contains?(message, ["timed out", "timeout"])},
      {:unreachable,
       String.contains?(message, [
         "http_streaming_failed",
         "econnrefused",
         "nxdomain"
       ])},
      {:raw_dump, raw_struct_dump?(message)}
    ])
  end

  @spec classify_legacy_error_checks([{legacy_error_kind(), boolean()}]) :: legacy_error_kind()
  defp classify_legacy_error_checks([{kind, true} | _rest]), do: kind

  defp classify_legacy_error_checks([{_kind, false} | rest]),
    do: classify_legacy_error_checks(rest)

  defp classify_legacy_error_checks([]), do: :passthrough

  @spec humanize_legacy_error_kind(legacy_error_kind(), String.t(), String.t()) :: String.t()
  defp humanize_legacy_error_kind(:auth_failed, _message, provider),
    do: "Couldn't authenticate with #{provider_label(provider)}. #{auth_hint(provider)}"

  # Text carries no reset time, so none is named.
  defp humanize_legacy_error_kind(:usage_limit_reached, _message, _provider),
    do: "Your plan's usage limit is reached. Choose another model with /model to continue now."

  defp humanize_legacy_error_kind(:rate_limited, _message, _provider),
    do: "The model provider is rate limiting requests. Wait a moment, then try again."

  defp humanize_legacy_error_kind(:timeout, _message, _provider),
    do: "The model response timed out. Try again when you're ready."

  defp humanize_legacy_error_kind(:unreachable, _message, _provider),
    do: "Couldn't reach the model provider. Check your network connection, then try again."

  defp humanize_legacy_error_kind(:raw_dump, _message, _provider),
    do:
      "The model provider returned an unexpected error. Open Messages for details, or pick another configured model with /model."

  defp humanize_legacy_error_kind(:passthrough, message, _provider), do: message

  @spec provider_slug(state()) :: String.t()
  defp provider_slug(%{provider: %ProviderLifecycle{provider_name: provider_name}})
       when is_binary(provider_name) and provider_name != "" do
    provider_name
  end

  defp provider_slug(%{provider: %ProviderLifecycle{model_name: model_name}})
       when is_binary(model_name) do
    case String.split(model_name, ":", parts: 2) do
      [provider | _rest] when provider != "" -> provider
      _other -> "provider"
    end
  end

  @spec provider_label(String.t()) :: String.t()
  defp provider_label("provider"), do: "the model provider"
  defp provider_label("openai_codex"), do: "OpenAI Codex"

  defp provider_label(provider) do
    provider
    |> String.replace("_", " ")
    |> String.split(" ", trim: true)
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  @spec auth_hint(String.t()) :: String.t()
  defp auth_hint("openai_codex") do
    "Sign in with /login for Codex models, or pick another configured model with /model."
  end

  defp auth_hint("provider"),
    do: "Run /auth to check credentials, or pick another configured model with /model."

  defp auth_hint(provider),
    do: "Run /auth #{provider} to enter a key, or pick another configured model with /model."

  # Detects an inspected Elixir struct/exception leaking into the message, so
  # we never show a raw `%ReqLLM.Error{...}`-style dump in the transcript.
  @spec raw_struct_dump?(String.t()) :: boolean()
  defp raw_struct_dump?(message) do
    String.contains?(message, ["%ReqLLM.", "Splode", "bread_crumbs", "stacktrace:", "#PID<"])
  end

  @spec apply_pending_thinking_level(state()) :: state()
  defp apply_pending_thinking_level(%{pending_thinking_level: nil} = state), do: state

  defp apply_pending_thinking_level(%{pending_thinking_level: level} = state) do
    try do
      dispatch_optional(state.provider.module, :set_thinking_level, [
        ProviderLifecycle.pid(state.provider),
        level
      ])
    catch
      :exit, _ -> :ok
    end

    %{state | pending_thinking_level: nil}
  end

  # Calls an optional callback on the provider module. Returns `{:error, :not_supported}`
  # if the provider doesn't implement the callback.
  @spec dispatch_optional(module(), atom(), [term()]) :: term()
  defp dispatch_optional(module, function, args) do
    if function_exported?(module, function, Enum.count(args)) do
      apply(module, function, args)
    else
      {:error, :not_supported}
    end
  end

  # Determines which provider module to use. If an explicit `:provider` option is
  # passed (common in tests and from existing code), use that as a config-owned provider. Otherwise, delegate
  # to the ProviderResolver which checks config and the provider registry.
  @spec initial_credentials_configured?(
          module(),
          ModelSelection.t() | nil,
          keyword(),
          CredentialSnapshot.t(),
          credentials_configured_fn() | nil
        ) :: boolean()
  defp initial_credentials_configured?(
         MingaAgent.Providers.Native,
         %ModelSelection{},
         _opts,
         _snapshot,
         _configured_fn
       ),
       do: true

  defp initial_credentials_configured?(
         MingaAgent.Providers.Native,
         nil,
         _opts,
         _snapshot,
         _configured_fn
       ),
       do: false

  defp initial_credentials_configured?(module, _selection, opts, snapshot, configured_fn),
    do: session_credentials_configured?(module, opts, snapshot, configured_fn)

  @spec session_credentials_configured?(
          module(),
          keyword(),
          CredentialSnapshot.t(),
          credentials_configured_fn() | nil
        ) :: boolean()
  defp session_credentials_configured?(
         provider_module,
         provider_opts,
         snapshot,
         credentials_configured_fn
       ) do
    provider_module != MingaAgent.Providers.Native or
      Keyword.has_key?(provider_opts, :llm_client) or
      configured_override?(credentials_configured_fn, snapshot)
  end

  @spec configured_override?(credentials_configured_fn() | nil, CredentialSnapshot.t()) ::
          boolean()
  defp configured_override?(configured_fn, _snapshot) when is_function(configured_fn, 0),
    do: configured_fn.()

  defp configured_override?(nil, snapshot), do: Credentials.any_configured?(snapshot)

  @spec provider_startable?(module(), keyword(), String.t()) :: boolean()
  defp provider_startable?(provider_module, provider_opts, model_name) do
    provider_module != MingaAgent.Providers.Native or
      Keyword.has_key?(provider_opts, :llm_client) or
      model_name != AgentConfig.unconfigured_model()
  end

  @spec unconfigured_provider_resolution() :: ProviderResolver.resolved()
  defp unconfigured_provider_resolution do
    %ProviderResolver.Resolved{
      id: "unconfigured",
      source: :config,
      module: MingaAgent.Providers.Native,
      name: "unconfigured",
      display_name: "Unconfigured",
      spec: nil
    }
  end

  @spec resolve_provider(keyword()) ::
          {:ok, ProviderResolver.resolved()} | {:error, ProviderResolver.fetch_error()}
  defp resolve_provider(opts) do
    case Keyword.fetch(opts, :provider) do
      {:ok, module} when is_atom(module) and not is_nil(module) ->
        provider_id = Keyword.get(opts, :provider_id) || "explicit"
        spec = lookup_explicit_provider_spec(opts, provider_id)

        {:ok,
         %ProviderResolver.Resolved{
           id: provider_id,
           source: Keyword.get(opts, :provider_source, :config),
           module: module,
           name: "explicit",
           display_name: "explicit",
           spec: spec
         }}

      _ ->
        case Keyword.get(opts, :provider_id) do
          provider_id when is_binary(provider_id) and provider_id != "" ->
            registry = Keyword.get(opts, :provider_registry, ProviderRegistry)
            ProviderResolver.fetch(provider_id, registry: registry)

          _other ->
            ProviderResolver.fetch()
        end
    end
  end

  @spec lookup_explicit_provider_spec(keyword(), String.t()) ::
          MingaAgent.Provider.Spec.t() | nil
  defp lookup_explicit_provider_spec(_opts, "explicit"), do: nil

  defp lookup_explicit_provider_spec(opts, provider_id) do
    registry = Keyword.get(opts, :provider_registry, ProviderRegistry)

    case ProviderRegistry.lookup(registry, provider_id) do
      {:ok, %ProviderRegistry.Entry{spec: spec}} -> spec
      _other -> nil
    end
  catch
    :exit, _reason -> nil
  end

  # `:defer` answers `{:pending, token}` when the provider is still counting the prefix, and
  # the provider's `{:prefix_preview_ready, token, reply}` finishes it; `:wait` waits for that
  # report for a short time and refuses after it.
  @spec refresh_continuation_prefix(state(), term(), :wait | :defer, route_admission()) ::
          {:ok, state(), term()} | {:pending, reference()} | {:error, term()}
  defp refresh_continuation_prefix(state, operation, wait \\ :wait, admission \\ :not_required)

  defp refresh_continuation_prefix(state, operation, wait, admission) do
    case ensure_prefix_transition_idle(state) do
      :ok -> do_refresh_continuation_prefix(state, operation, wait, admission)
      {:error, _reason} = error -> error
    end
  end

  @spec ensure_prefix_transition_idle(state()) ::
          :ok | {:error, :effect_reconciliation_required | :request_active}
  defp ensure_prefix_transition_idle(%{
         continuation: %Continuation{tool_checkpoint: %{}} = continuation
       }) do
    if Continuation.interrupted_checkpoint?(continuation) or is_nil(continuation.active_request),
      do: {:error, :effect_reconciliation_required},
      else: {:error, :request_active}
  end

  defp ensure_prefix_transition_idle(%{continuation: %Continuation{active_request: %Request{}}}),
    do: {:error, :request_active}

  defp ensure_prefix_transition_idle(%{admission: %{}}), do: {:error, :request_active}
  defp ensure_prefix_transition_idle(_state), do: :ok

  @spec do_refresh_continuation_prefix(state(), term(), :wait | :defer, route_admission()) ::
          {:ok, state(), term()} | {:pending, reference()} | {:error, term()}
  defp do_refresh_continuation_prefix(
         %{provider: %{module: MingaAgent.Providers.Native}} = state,
         operation,
         wait,
         admission
       ) do
    provider_pid = ProviderLifecycle.pid(state.provider)
    preview_operation = native_preview_operation(state, operation)

    case preview_native_prefix(
           provider_pid,
           preview_operation,
           wait,
           state.prefix_preview_timeout,
           state.prefix_count_wait
         ) do
      {:ok, candidate, token, result} ->
        commit_native_prefix_preview(state, operation, candidate, token, result, admission)

      {:pending, token} ->
        {:pending, token}

      {:error, _reason} = error ->
        error
    end
  end

  defp do_refresh_continuation_prefix(state, :current, _wait, _admission) do
    case read_provider_prefix_state(state) do
      {:ok, %{system_prompt: prompt}} when is_binary(prompt) ->
        identity = %{native_contract: :provider_owned, provider: state.provider.module}

        with {:ok, candidate} <- PrefixStore.candidate(prompt, [], identity),
             {:ok, status, continuation} <-
               Continuation.change_prefix(state.continuation, candidate),
             {:ok, committed} <-
               commit_prefix_transition(state, %{state | continuation: continuation}, status) do
          {:ok, announce_prefix_transition(committed, status), :ok}
        end

      {:error, _reason} = error ->
        error

      _provider_owned ->
        {:ok, state, :ok}
    end
  end

  defp do_refresh_continuation_prefix(_state, _operation, _wait, _admission),
    do: {:error, :provider_prefix_transition_unavailable}

  @spec read_provider_prefix_state(state()) :: {:ok, map()} | {:error, term()}
  defp read_provider_prefix_state(%{provider: provider} = state)
       when is_registered_external_provider(provider) do
    case await_external_provider_call(state.external_turn_call_ms, fn ->
           provider.module.get_state(ProviderLifecycle.pid(provider))
         end) do
      {:ok, result} -> result
      :unconfirmed -> {:error, :provider_not_ready}
    end
  end

  defp read_provider_prefix_state(%{provider: provider}) do
    provider.module.get_state(ProviderLifecycle.pid(provider))
  catch
    :exit, _reason -> {:error, :provider_not_ready}
  end

  @spec native_preview_operation(state(), term()) :: term()
  defp native_preview_operation(state, operation) do
    selected =
      PrefixStore.resolve(state.continuation.prefixes, state.continuation.prefixes.selected)

    preview_operation =
      case operation do
        {:model, selection, transition, _previous} -> {:model, selection, transition}
        {:working_folder, _selection, _previous, :refresh} -> :refresh_working_folder
        {:working_folder, _selection, _previous, :move} -> :current
        other -> other
      end

    preview_operation =
      case selected do
        %Prefix{skills: skills} -> {:selected, preview_operation, skills}
        :unknown -> preview_operation
      end

    preview_operation =
      if question_schema_enabled?(state, selected, operation),
        do: {:with_questions, preview_operation},
        else: preview_operation

    # This controls model guidance only. The captured schemas and per-invocation
    # authorization keep their existing contracts.
    with {:ok, _registration, requirement, _stamp, _timeout} <-
           authorize_provider_help(state, %{}),
         :ok <- provider_help_approval_path(state, requirement) do
      preview_operation
    else
      {:error, _reason} -> {:without_help_guidance, preview_operation}
    end
  end

  @spec question_schema_enabled?(state(), Prefix.t() | :unknown, term()) :: boolean()
  defp question_schema_enabled?(state, _selected, {:model, _selection, :handoff, _previous}),
    do: SubscriberLifecycle.driver_supports_questions?(state.subscriber_lifecycle)

  defp question_schema_enabled?(
         state,
         _selected,
         {:working_folder, _selection, _previous, _mode}
       ),
       do: SubscriberLifecycle.driver_supports_questions?(state.subscriber_lifecycle)

  defp question_schema_enabled?(
         %{continuation: %Continuation{boundaries: [], messages: []}} = state,
         _selected,
         _operation
       ),
       do: SubscriberLifecycle.driver_supports_questions?(state.subscriber_lifecycle)

  defp question_schema_enabled?(
         %{
           continuation: %Continuation{boundaries: [], messages: [%ReqLLM.Message{role: :system}]}
         } =
           state,
         _selected,
         _operation
       ),
       do: SubscriberLifecycle.driver_supports_questions?(state.subscriber_lifecycle)

  defp question_schema_enabled?(_state, %Prefix{schemas: schemas}, _operation),
    do: Enum.any?(schemas, &(&1.name == "ask_user"))

  defp question_schema_enabled?(_state, :unknown, _operation), do: false

  @spec preview_native_prefix(pid(), term(), :wait | :defer, timeout(), timeout()) :: term()
  defp preview_native_prefix(provider, operation, wait, timeout, count_wait) do
    token = make_ref()

    try do
      case GenServer.call(provider, {:preview_prefix, token, operation}, timeout) do
        {:pending, ^token} when wait == :wait -> await_native_prefix(provider, token, count_wait)
        reply -> reply
      end
    catch
      :exit, reason ->
        discard_native_prefix_preview(provider, token)
        {:error, {:provider_unavailable, reason}}
    end
  end

  @spec await_native_prefix(pid(), reference(), timeout()) :: term()
  defp await_native_prefix(provider, token, wait) do
    receive do
      {:prefix_preview_ready, ^token, reply} -> reply
    after
      wait ->
        discard_native_prefix_preview(provider, token)

        {:error,
         "The model is still counting its fixed instructions and tools. Try again in a moment"}
    end
  end

  # The session asks its provider to count the prefix before the first send needs it, so that
  # send finds it ready. Only the Native provider counts; the cast is ignored by the rest.
  @spec warm_native_prefix(state()) :: state()
  defp warm_native_prefix(
         %{
           provider: %{module: MingaAgent.Providers.Native} = provider,
           continuation: %Continuation{active_request: nil},
           admission: nil
         } = state
       ) do
    if pid = ProviderLifecycle.pid(provider),
      do: GenServer.cast(pid, {:warm_prefix, self(), native_preview_operation(state, :current)})

    state
  end

  defp warm_native_prefix(state), do: state

  @spec validate_native_prefix_preview(pid(), reference(), [ReqLLM.Message.t()]) ::
          :ok | {:error, term()}
  defp validate_native_prefix_preview(provider, token, messages) do
    GenServer.call(provider, {:validate_prefix_preview, token, messages})
  catch
    :exit, reason -> {:error, {:provider_unavailable, reason}}
  end

  @spec discard_native_prefix_preview(pid(), reference()) :: :ok
  defp discard_native_prefix_preview(provider, token) do
    GenServer.cast(provider, {:discard_prefix_preview, token, self()})
  end

  @typep working_folder_prefix_preview :: {pid(), reference(), Prefix.t()} | nil

  @spec prepare_working_folder_prefix(state(), :move | :refresh) ::
          {:ok, state(), :applied | :unchanged, working_folder_prefix_preview()}
          | {:error, term()}
  defp prepare_working_folder_prefix(state, mode \\ :move)

  defp prepare_working_folder_prefix(
         %{provider: %{module: MingaAgent.Providers.Native} = provider} = state,
         mode
       ) do
    case ProviderLifecycle.pid(provider) do
      provider_pid when is_pid(provider_pid) ->
        operation = {:working_folder, state.model_selection, saved_model_selection(state), mode}

        with :ok <- ensure_prefix_transition_idle(state),
             {:ok, prefix, token, _result} <-
               preview_native_prefix(
                 provider_pid,
                 native_preview_operation(state, operation),
                 :wait,
                 state.prefix_preview_timeout,
                 working_folder_prefix_count_wait(state)
               ),
             {:ok, status, candidate} <-
               stage_native_prefix_preview(state, operation, prefix, token) do
          {:ok, candidate, status, {provider_pid, token, prefix}}
        end

      nil ->
        prepare_detached_working_folder_prefix(state)
    end
  end

  defp prepare_working_folder_prefix(state, _mode), do: {:ok, state, :unchanged, nil}

  @spec working_folder_prefix_count_wait(state()) :: timeout()
  defp working_folder_prefix_count_wait(%{
         model_selection: %ModelSelection{route: %{request_provider: :apple}},
         prefix_count_wait: wait
       })
       when is_integer(wait),
       do: max(wait, MingaAgent.Providers.Apple.prefix_count_timeout() + 2_000)

  defp working_folder_prefix_count_wait(%{prefix_count_wait: wait}), do: wait

  @spec prepare_detached_working_folder_prefix(state()) ::
          {:ok, state(), :unchanged, nil} | {:error, term()}
  defp prepare_detached_working_folder_prefix(state) do
    with :ok <- ensure_prefix_transition_idle(state) do
      if native_continuation_requires_prefix_transition?(state.continuation),
        do: {:error, :provider_prefix_transition_unavailable},
        else: {:ok, state, :unchanged, nil}
    end
  end

  @spec native_continuation_requires_prefix_transition?(Continuation.t()) :: boolean()
  defp native_continuation_requires_prefix_transition?(%Continuation{
         messages: [],
         prefixes: %{selected: :unknown}
       }),
       do: false

  defp native_continuation_requires_prefix_transition?(%Continuation{}), do: true

  @spec commit_working_folder_prefix(
          state(),
          :applied | :unchanged,
          working_folder_prefix_preview()
        ) :: state()
  defp commit_working_folder_prefix(state, _status, nil), do: state

  defp commit_working_folder_prefix(state, status, {provider, token, _prefix}) do
    commit_native_provider_preview_best_effort(provider, token, state.prefix_preview_timeout)
    announce_prefix_transition(state, status)
  end

  @spec discard_working_folder_prefix(working_folder_prefix_preview()) :: :ok
  defp discard_working_folder_prefix(nil), do: :ok

  defp discard_working_folder_prefix({provider, token, _prefix}),
    do: discard_native_prefix_preview(provider, token)

  @spec append_working_folder_omission_notice(
          state(),
          :applied | :unchanged,
          working_folder_prefix_preview()
        ) :: state()
  defp append_working_folder_omission_notice(state, _status, nil), do: state

  defp append_working_folder_omission_notice(state, status, {_provider, _token, prefix}),
    do: elem(append_prefix_omission_notice(state, status, prefix), 0)

  @spec commit_native_provider_preview_best_effort(pid(), reference(), timeout()) :: :ok
  defp commit_native_provider_preview_best_effort(provider, token, timeout) do
    case GenServer.call(provider, {:commit_prefix_preview, token}, timeout) do
      :ok ->
        :ok

      other ->
        Minga.Log.warning(
          :agent,
          "[Agent.Session] unexpected commit_prefix_preview reply during working folder move: #{inspect(other)}"
        )

        :ok
    end
  catch
    :exit, reason ->
      Minga.Log.warning(
        :agent,
        "[Agent.Session] commit_prefix_preview exited during working folder move: #{inspect(reason)}"
      )

      :ok
  end

  @spec commit_native_prefix_preview(
          state(),
          term(),
          MingaAgent.Session.Prefix.t(),
          reference(),
          term(),
          route_admission()
        ) ::
          {:ok, state(), term()} | {:error, term()}
  defp commit_native_prefix_preview(
         state,
         operation,
         prefix,
         token,
         result,
         admission \\ :not_required
       ) do
    provider = ProviderLifecycle.pid(state.provider)

    with {:ok, status, candidate} <- stage_native_prefix_preview(state, operation, prefix, token),
         :ok <- validate_route_admission(admission),
         {:ok, committed} <- commit_prefix_transition(state, candidate, status),
         :ok <- GenServer.call(provider, {:commit_prefix_preview, token}) do
      committed =
        committed
        |> announce_prefix_transition(status)
        |> disclose_prefix_omission(status, prefix)

      {:ok, committed, result}
    else
      {:error, _reason} = error ->
        discard_native_prefix_preview(provider, token)
        error
    end
  end

  @spec stage_native_prefix_preview(state(), term(), Prefix.t(), reference()) ::
          {:ok, :applied | :unchanged, state()} | {:error, term()}
  defp stage_native_prefix_preview(state, operation, prefix, token) do
    provider = ProviderLifecycle.pid(state.provider)

    with {:ok, status, continuation} <-
           transition_model_prefix(state.continuation, operation, prefix),
         :ok <- validate_native_prefix_preview(provider, token, continuation.messages) do
      {:ok, status, prefix_transition_candidate(state, operation, continuation)}
    else
      {:error, _reason} = error ->
        discard_native_prefix_preview(provider, token)
        error
    end
  end

  @spec validate_route_admission(route_admission()) :: :ok | {:error, String.t()}
  defp validate_route_admission(:not_required), do: :ok
  defp validate_route_admission(admission), do: ModelDiscovery.validate_route_admission(admission)

  @spec transition_model_prefix(Continuation.t(), term(), Prefix.t()) ::
          {:ok, :applied | :unchanged, Continuation.t()} | {:error, term()}
  defp transition_model_prefix(
         continuation,
         {:model, selection, transition, previous},
         prefix
       ) do
    with :ok <- Continuation.validate_model_replay(continuation, previous, selection, prefix) do
      case Continuation.change_prefix(continuation, prefix) do
        {:error, {:portable_context_transition_required, _}} when transition == :handoff ->
          handoff_model_prefix(continuation, prefix)

        result ->
          result
      end
    end
  end

  defp transition_model_prefix(
         continuation,
         {:working_folder, selection, previous, _mode},
         prefix
       ) do
    with :ok <- validate_folder_model_replay(continuation, previous, selection, prefix) do
      case Continuation.change_prefix(continuation, prefix) do
        {:error, {:portable_context_transition_required, _}} ->
          handoff_model_prefix(continuation, prefix)

        result ->
          result
      end
    end
  end

  defp transition_model_prefix(continuation, _operation, prefix),
    do: Continuation.change_prefix(continuation, prefix)

  @spec validate_folder_model_replay(
          Continuation.t(),
          ModelSelection.t() | Stored.t() | nil,
          ModelSelection.t() | nil,
          Prefix.t()
        ) :: :ok | {:error, String.t()}
  defp validate_folder_model_replay(
         continuation,
         previous,
         %ModelSelection{} = selection,
         prefix
       ),
       do: Continuation.validate_model_replay(continuation, previous, selection, prefix)

  defp validate_folder_model_replay(_continuation, _previous, nil, _prefix), do: :ok

  @spec handoff_model_prefix(Continuation.t(), Prefix.t()) ::
          {:ok, :applied, Continuation.t()} | {:error, term()}
  defp handoff_model_prefix(continuation, prefix) do
    case Continuation.change_model_prefix(continuation, prefix) do
      {:error, :unportable_attachment} ->
        {:error, MingaAgent.Session.PortableHistory.message(:unportable_attachment)}

      result ->
        result
    end
  end

  @spec prefix_transition_candidate(state(), term(), Continuation.t()) :: state()
  defp prefix_transition_candidate(
         state,
         {:model, selection, _transition, _previous},
         continuation
       ) do
    candidate = install_model_selection(state, selection)
    %{candidate | continuation: continuation}
  end

  defp prefix_transition_candidate(state, _operation, continuation),
    do: %{state | continuation: continuation}

  @spec announce_prefix_transition(state(), :applied | :unchanged) :: state()
  defp announce_prefix_transition(state, :unchanged), do: state

  defp announce_prefix_transition(state, :applied),
    do:
      broadcast(
        state,
        {:prefix_changed, %{epoch_id: state.continuation.prefixes.selected, status: :applied}}
      )

  # A route that leaves instruction parts out of its prefix says so in the transcript.
  @spec disclose_prefix_omission(state(), :applied | :unchanged, Prefix.t()) :: state()
  defp disclose_prefix_omission(state, status, prefix) do
    case append_prefix_omission_notice(state, status, prefix) do
      {updated, true} -> notify_messages_changed(updated)
      {updated, false} -> updated
    end
  end

  @spec append_prefix_omission_notice(state(), :applied | :unchanged, Prefix.t()) ::
          {state(), boolean()}
  defp append_prefix_omission_notice(
         %{model_selection: %ModelSelection{route: route}} = state,
         :applied,
         %Prefix{} = prefix
       ) do
    case Prefix.omission_notice(prefix, route.display_name) do
      nil -> {state, false}
      notice -> {append_system_message(state, notice, :info), true}
    end
  end

  defp append_prefix_omission_notice(state, _status, _prefix), do: {state, false}

  @spec commit_prefix_transition(state(), state(), :unchanged | :applied) ::
          {:ok, state()} | {:error, term()}
  defp commit_prefix_transition(state, candidate, :unchanged)
       when state.model_selection == candidate.model_selection, do: {:ok, state}

  defp commit_prefix_transition(state, candidate, _status) do
    case commit_effect_snapshot(state, candidate) do
      {:ok, committed} -> {:ok, committed}
      {:error, reason} -> {:error, {:prefix_persistence_failed, reason}}
    end
  end

  # ── Session persistence ─────────────────────────────────────────────────────

  @save_debounce_ms 500

  @spec schedule_save(state()) :: state()
  defp schedule_save(state) do
    if save_blocked_checkpoint?(state) do
      cancel_save_timer(state)
    else
      {persistence, timer_to_cancel} = Persistence.changed(state.persistence)

      cancel_runtime_timer(timer_to_cancel)

      persistence = schedule_debounce_timer(persistence)
      %{state | persistence: persistence}
    end
  end

  @spec save_blocked_checkpoint?(state()) :: boolean()
  defp save_blocked_checkpoint?(%{continuation: continuation} = state) do
    Continuation.interrupted_checkpoint?(continuation) or
      effect_persistence_failed?(state) or
      (not is_nil(continuation.tool_checkpoint) and
         (is_nil(continuation.active_request) or not TurnExecution.active?(state.turn_execution)))
  end

  @spec record_effect_persistence_failure(state(), term()) :: state()
  defp record_effect_persistence_failure(state, reason) do
    %{state | tool_authority: %{state.tool_authority | persistence_failure: reason}}
  end

  @spec effect_persistence_failed?(state()) :: boolean()
  defp effect_persistence_failed?(%{
         tool_authority: %{persistence_failure: failure, invocations: invocations}
       }) do
    not is_nil(failure) or
      Enum.any?(invocations, fn {_key, entry} -> not is_nil(entry.failure) end)
  end

  @spec maybe_reschedule_dirty_save(state()) :: state()
  defp maybe_reschedule_dirty_save(state) do
    %{state | persistence: schedule_debounce_timer(state.persistence)}
  end

  @spec schedule_debounce_timer(Persistence.t()) :: Persistence.t()
  defp schedule_debounce_timer(persistence) do
    if Persistence.enabled?(persistence) and Persistence.dirty?(persistence) and
         not Persistence.saving?(persistence) do
      token = make_ref()
      timer_ref = Process.send_after(self(), {:save_session, token}, @save_debounce_ms)
      {:ok, scheduled} = Persistence.scheduled(persistence, token, timer_ref)
      scheduled
    else
      persistence
    end
  end

  @spec finish_synchronous_save(state()) :: state()
  defp finish_synchronous_save(candidate) do
    {:ok, saving_persistence, timer_to_cancel} = Persistence.begin_save(candidate.persistence)
    cancel_runtime_timer(timer_to_cancel)
    {:ok, saved_persistence} = Persistence.saved(saving_persistence)
    maybe_reschedule_dirty_save(%{candidate | persistence: saved_persistence})
  end

  @spec cancel_save_timer(state()) :: state()
  defp cancel_save_timer(state) do
    {persistence, timer_to_cancel} = Persistence.cancel(state.persistence)
    cancel_runtime_timer(timer_to_cancel)
    %{state | persistence: persistence}
  end

  @spec cancel_runtime_timer({reference(), reference()} | nil) :: :ok
  defp cancel_runtime_timer(nil), do: :ok

  defp cancel_runtime_timer({_token, timer_ref}) do
    Process.cancel_timer(timer_ref)
    :ok
  end

  @spec durable_save_candidate(state()) :: state()
  defp durable_save_candidate(%{continuation: %Continuation{active_request: nil}} = state) do
    %{state | continuation: Continuation.mark_durable(state.continuation)}
  end

  defp durable_save_candidate(state), do: state

  @spec recover_durable_retry(state()) :: {state(), boolean()}
  defp recover_durable_retry(state) do
    case {TurnExecution.error(state.turn_execution), TurnExecution.recover(state.turn_execution)} do
      {"The turn finished in memory but could not be saved. Its result is not yet durable.",
       {:changed, execution}} ->
        candidate =
          state
          |> Map.put(:turn_execution, execution)
          |> append_system_message("The completed turn is now saved and resumable.", :info)

        {candidate, true}

      _other ->
        {state, false}
    end
  end

  @spec maybe_publish_resumable_boundary(state(), non_neg_integer()) :: state()
  defp maybe_publish_resumable_boundary(state, previous_durable_revision) do
    if state.continuation.durable_revision > previous_durable_revision do
      broadcast(state, {:resumable_boundary, state.continuation.durable_revision})
    else
      state
    end
  end

  @spec commit_effect_snapshot(state(), state(), snapshot_write_mode()) ::
          {:ok, state()} | {:error, term()}
  defp commit_effect_snapshot(state, candidate, mode \\ :preserve) do
    if Persistence.enabled?(state.persistence) do
      candidate = %{candidate | continuation: Continuation.mark_durable(candidate.continuation)}

      mode = snapshot_write_mode(state, candidate, mode)

      case save_to_disk(candidate, mode) do
        :ok -> {:ok, finish_synchronous_save(candidate)}
        {:error, reason} -> {:error, reason}
      end
    else
      # Non-persistent sessions keep the checkpoint in Session memory. They
      # cannot be restored after a process restart, so no durable guarantee is
      # claimed for their effects.
      {:ok, candidate}
    end
  end

  @typep snapshot_write_mode ::
           draft_admission()
           | :queue_transition
           | {:queued_draft, non_neg_integer()}
           | {:recalled_draft, non_neg_integer(), DraftSnapshot.t()}

  @spec snapshot_write_mode(state(), state(), snapshot_write_mode()) :: snapshot_write_mode()
  defp snapshot_write_mode(previous, candidate, :preserve) do
    if TurnExecution.pending_inputs(previous.turn_execution) ==
         TurnExecution.pending_inputs(candidate.turn_execution) do
      :preserve
    else
      :queue_transition
    end
  end

  defp snapshot_write_mode(_previous, _candidate, mode), do: mode

  @spec begin_native_dispatch(state(), pid(), String.t(), Dispatch.source()) ::
          {:reply,
           {:ok, Dispatch.t(), [ReqLLM.Message.t()]}
           | {:yield, [ReqLLM.Message.t()]}
           | {:error, term()}, state()}
  defp begin_native_dispatch(state, worker, request_id, source) do
    {steering, notices, execution} = dispatch_inputs(state, source)
    {canonical, display} = steering_inputs(steering)
    notice = job_notice_message(notices)

    with :ok <- authorize_live_request(state, request_id),
         {:ok, dispatch, messages, continuation} <-
           Continuation.begin_dispatch(
             state.continuation,
             request_id,
             source,
             canonical,
             notice,
             worker
           ),
         candidate =
           state
           |> deliver_job_notices(notices)
           |> install_dispatch_source(continuation, execution, display)
           |> replace_request_authored_text(state.turn_execution, request_id, steering),
         {:ok, committed} <- persist_dispatch_source(state, candidate) do
      committed =
        committed
        |> publish_job_notices(notices)
        |> publish_dispatched_steering(display)
        |> broadcast_context_usage(messages)

      if round_compaction_due?(committed, source, messages) or
           round_switch_due?(committed, source) or
           round_drain_due?(committed, source),
         do: {:reply, {:yield, messages}, committed},
         else: {:reply, {:ok, dispatch, messages}, committed}
    else
      {:error, reason} -> {:reply, {:error, {:request_admission_failed, reason}}, state}
    end
  end

  @spec install_dispatch_source(state(), Continuation.t(), TurnExecution.t(), [Message.t()]) ::
          state()
  defp install_dispatch_source(state, continuation, execution, []),
    do: %{state | continuation: continuation, turn_execution: execution}

  defp install_dispatch_source(state, continuation, execution, display) do
    %{state | continuation: continuation, turn_execution: execution}
    |> append_msgs(Enum.map(display, &live_payload/1))
    |> Map.update!(:transcript, &Transcript.touch(&1, DateTime.utc_now()))
  end

  @spec replace_request_authored_text(
          state(),
          TurnExecution.t(),
          String.t(),
          [TurnExecution.content()]
        ) :: state()
  defp replace_request_authored_text(state, _execution, _request_id, []), do: state

  defp replace_request_authored_text(state, execution, request_id, [_ | _]) do
    put_request_authored_text(
      state,
      request_id,
      TurnExecution.queued_authored_text(execution, :steering)
    )
  end

  # The initial request and a retry's frozen source are already committed. Only new steering alters storage.
  @spec persist_dispatch_source(state(), state()) :: {:ok, state()} | {:error, term()}
  defp persist_dispatch_source(
         %{continuation: %Continuation{tool_checkpoint: %{version: 1}}} = state,
         %{continuation: %Continuation{tool_checkpoint: %{version: 2}}} = candidate
       ),
       do: commit_effect_snapshot(state, candidate)

  defp persist_dispatch_source(_state, candidate), do: {:ok, candidate}

  # Queued steering and pending job notices enter only the first dispatch after a checkpoint, which
  # freezes them once. A retry against the frozen checkpoint takes neither, so notices stay pending.
  @spec dispatch_inputs(state(), Dispatch.source()) ::
          {[TurnExecution.content()], [JobNotice.entry()], TurnExecution.t()}
  defp dispatch_inputs(
         %{continuation: %Continuation{tool_checkpoint: %{checkpoint_id: id, version: 1}}} = state,
         {:checkpoint, id}
       ) do
    {steering, execution} = TurnExecution.dequeue_steering(state.turn_execution)
    {steering, pending_notices(state), execution}
  end

  defp dispatch_inputs(state, _source), do: {[], [], state.turn_execution}

  @spec publish_dispatched_steering(state(), [Message.t()]) :: state()
  defp publish_dispatched_steering(state, []), do: state

  # Steering messages left the queue with this dispatch, so the queue's viewers are told too.
  defp publish_dispatched_steering(state, messages) do
    Enum.each(messages, &record_user_message_event(state, &1))
    state |> notify_messages_changed() |> broadcast(:queues_recalled)
  end

  @spec assess_native_dispatch(
          state(),
          Dispatch.t(),
          binary(),
          RequestCapacity.t()
        ) :: {:reply, :ok | {:error, term()}, state()}
  defp assess_native_dispatch(state, attempt, digest, %RequestCapacity{limits: limits} = evidence) do
    with :ok <- authorize_live_request(state, attempt.request_id),
         %ModelSelection{policy: %{limits: ^limits}} = selection <- state.model_selection,
         true <- ModelSelection.id(selection) == attempt.selection_id,
         {:ok, continuation} <-
           Continuation.assess_dispatch(state.continuation, attempt, digest, evidence) do
      {:reply, evidence.decision, %{state | continuation: continuation}}
    else
      _stale -> {:reply, {:error, :stale_dispatch}, state}
    end
  end

  @spec saved_model_selection(state()) :: ModelSelection.t() | Stored.t() | nil
  defp saved_model_selection(%{model_selection: nil, unresolved_route: {stored, _intent, _id}}),
    do: stored

  defp saved_model_selection(state), do: state.model_selection

  @spec saved_selection_intent(state()) :: map()
  defp saved_selection_intent(%{model_selection: nil, unresolved_route: {_stored, intent, _id}})
       when is_map(intent),
       do: intent

  defp saved_selection_intent(%{provider: provider})
       when is_registered_external_provider(provider) do
    case Keyword.get(provider.opts, :model) do
      model when is_binary(model) and model != "" ->
        %{"model" => model, "provider_default" => false}

      _default ->
        %{"provider" => provider.id, "provider_default" => true}
    end
  end

  defp saved_selection_intent(state), do: %{"model" => state.provider.model_name}

  @spec save_to_disk(state(), snapshot_write_mode(), keyword()) :: :ok | {:error, term()}

  defp save_to_disk(state, draft_revision \\ :preserve, save_opts \\ []) do
    # A session that can only show a conversation does not write its record.
    # What it adds to the transcript, the line that says where the conversation belongs and a refused prompt,
    # is said here and not kept.
    cond do
      Continuation.interrupted_checkpoint?(state.continuation) or
          not is_nil(state.tool_authority.persistence_failure) ->
        {:error, :effect_reconciliation_required}

      Persistence.enabled?(state.persistence) and
          not MingaAgent.WorkingFolder.read_only?(state.working_folder) ->
        now = DateTime.to_iso8601(DateTime.utc_now())
        last_message_at = DateTime.to_iso8601(Transcript.last_changed_at(state.transcript))
        {messages, message_ids, entry_facts} = Transcript.persistence_rows(state.transcript)

        data = %{
          id: state.session_id,
          timestamp: now,
          created_at: state.created_at,
          last_message_at: last_message_at,
          title: default_title_from_messages(messages),
          custom_title: state.custom_title,
          completed_turns: state.completed_turns,
          interrupted?: state.interrupted_on_restore?,
          model_name: state.provider.model_name,
          provider_name: state.provider.provider_name,
          provider_id: saved_provider_id(state),
          provider_thinking_level: saved_provider_thinking_level(state),
          model_selection: saved_model_selection(state),
          selection_intent: saved_selection_intent(state),
          messages: messages,
          message_ids: message_ids,
          entry_facts: entry_facts,
          pinned_ids: Transcript.pinned_ids(state.transcript),
          usage: Transcript.usage(state.transcript),
          branches: Transcript.branches(state.transcript),
          checklist: state.checklist,
          checklist_archive: state.checklist_archive,
          file_changes: state.file_changes,
          job_ledger: state.job_ledger,
          pending_inputs: TurnExecution.pending_inputs(state.turn_execution),
          continuation: state.continuation,
          # The conversation's folder, never the place of the session that happens to show it.
          working_folder: state.working_folder,
          # A session whose provider declares no folder writes back the entry its record had.
          stored_working_folder: state.stored_working_folder,
          tool_worktree: state.tool_worktree
        }

        case draft_revision do
          :preserve ->
            SessionStore.save(
              data,
              state.session_store_dir,
              save_opts ++ artifact_store_opts(state)
            )

          :queue_transition ->
            opts = [{:confirm_queue_commit, true} | artifact_store_opts(state)]
            confirm_queue_snapshot(SessionStore.save(data, state.session_store_dir, opts))

          {:queued_draft, revision} ->
            confirm_queue_snapshot(
              SessionStore.save_queued_draft(
                data,
                revision,
                state.session_store_dir,
                artifact_store_opts(state)
              )
            )

          {:recalled_draft, revision, draft} ->
            confirm_queue_snapshot(
              SessionStore.save_recalled_draft(
                data,
                revision,
                draft,
                state.session_store_dir,
                artifact_store_opts(state)
              )
            )

          revision ->
            SessionStore.save_submitted_draft(
              data,
              revision,
              state.session_store_dir,
              artifact_store_opts(state)
            )
        end

      true ->
        :ok
    end
  end

  @spec confirm_queue_snapshot(:ok | {:error, term()}) :: :ok | {:error, term()}
  defp confirm_queue_snapshot({:error, {:queue_commit_uncertain, _, _}}),
    do: exit(:queue_commit_uncertain)

  defp confirm_queue_snapshot(result), do: result

  @spec artifact_store_opts(state()) :: keyword()
  defp artifact_store_opts(state) do
    opts =
      case state.artifact_runtime do
        nil -> []
        %ArtifactRuntime{} = runtime -> [artifact_runtime: runtime]
      end

    case state.session_store_fault_injector do
      nil -> opts
      injector -> [{:fault_injector, injector} | opts]
    end
  end

  @spec rename_saved_conversation(state(), ConnectionTarget.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  defp rename_saved_conversation(state, target, title) do
    with :ok <- validate_connection_target(state, target),
         :ok <- validate_composer_record(state, state.session_id) do
      SessionStore.rename_conversation(
        state.session_id,
        title,
        state.session_store_dir,
        artifact_store_opts(state)
      )
    end
  end

  @spec set_saved_archive_status(state(), ConnectionTarget.t(), boolean()) ::
          :ok | {:error, term()}
  defp set_saved_archive_status(state, target, archived?) do
    with :ok <- validate_connection_target(state, target),
         :ok <- validate_composer_record(state, state.session_id) do
      SessionStore.set_archived(
        state.session_id,
        archived?,
        state.session_store_dir,
        artifact_store_opts(state)
      )
    end
  end

  @spec delete_saved_conversation(state(), ConnectionTarget.t()) ::
          :ok | {:unlinked, term()} | {:error, term()}
  defp delete_saved_conversation(state, target) do
    artifact_opts = artifact_store_opts(state)

    with :ok <- validate_connection_target(state, target),
         :ok <- validate_composer_record(state, state.session_id),
         :ok <-
           SessionStore.remove_transcript(
             state.session_id,
             state.session_store_dir,
             artifact_opts
           ) do
      case SessionStore.delete_artifacts(state.session_id, artifact_opts) do
        :ok -> :ok
        {:error, reason} -> {:unlinked, reason}
      end
    end
  end

  @spec validate_composer_record(state(), String.t()) ::
          :ok | {:error, :not_persistent | :stale_target}
  defp validate_composer_record(%{session_id: record_id} = state, record_id) do
    if Persistence.enabled?(state.persistence), do: :ok, else: {:error, :not_persistent}
  end

  defp validate_composer_record(_state, _record_id), do: {:error, :stale_target}

  @spec validate_writable_composer_record(state(), String.t()) ::
          :ok | {:error, :not_persistent | :stale_target | :effect_reconciliation_required}
  defp validate_writable_composer_record(state, record_id) do
    with :ok <- validate_composer_record(state, record_id) do
      if blocked_effect_state?(state),
        do: {:error, :effect_reconciliation_required},
        else: :ok
    end
  end

  @spec validate_composer_draft_access(state(), String.t(), term()) ::
          :ok | {:error, :not_persistent | :stale_target | :effect_reconciliation_required}
  defp validate_composer_draft_access(state, record_id, :read),
    do: validate_composer_record(state, record_id)

  defp validate_composer_draft_access(state, record_id, {:reconcile_queue, _, _, _}),
    do: validate_composer_record(state, record_id)

  defp validate_composer_draft_access(state, record_id, _write_operation),
    do: validate_writable_composer_record(state, record_id)

  @spec inspect_composer_attachment(state(), String.t(), DraftAttachment.identity()) ::
          {:ok, DraftSnapshot.attachment(), String.t()} | {:error, term()}
  defp inspect_composer_attachment(state, record_id, identity) do
    with :ok <- validate_composer_record(state, record_id) do
      SessionStore.read_draft_attachment(
        record_id,
        identity,
        state.session_store_dir,
        artifact_store_opts(state)
      )
    end
  end

  @spec handle_remote_composer(state(), String.t(), remote_composer_operation()) ::
          {:reply, composer_result(), state()} | {:stop, term(), composer_result(), state()}
  defp handle_remote_composer(
         state,
         record_id,
         {:submit, revision, submission_id, shown, content}
       )
       when is_integer(revision) and revision >= 0 and is_binary(submission_id) and
              byte_size(submission_id) == 24 and is_list(shown) and
              (is_binary(content) or is_list(content)) do
    authored = if is_binary(content), do: content, else: nil

    with :ok <- validate_writable_composer_record(state, record_id),
         {:ok, ^revision, prompt} <- remote_draft_prompt(state, record_id, shown, content) do
      handle_draft_prompt(state, {prompt, authored}, {revision, submission_id})
    else
      {:ok, current, _prompt} -> {:reply, {:error, {:stale_draft_revision, current}}, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp handle_remote_composer(
         state,
         record_id,
         {:send_recalled, content, authored_text}
       )
       when is_binary(content),
       do: handle_recalled_send(state, record_id, {content, authored_text}, nil)

  defp handle_remote_composer(state, _record_id, {:send_recalled, _, _}),
    do: {:reply, {:error, :invalid_recalled_input}, state}

  defp handle_remote_composer(
         state,
         record_id,
         {:queue_recalled, {record_id, _, _} = target, kind, content, authored_text}
       )
       when is_binary(content),
       do: handle_queued_recall(state, target, kind, {content, authored_text})

  defp handle_remote_composer(state, record_id, {:queue_recalled, {record_id, _, _}, _, _, _}),
    do: {:reply, {:error, :invalid_recalled_input}, state}

  defp handle_remote_composer(state, _record_id, {:queue_recalled, _, _, _, _}),
    do: {:reply, {:error, :stale_target}, state}

  defp handle_remote_composer(
         state,
         record_id,
         {:queue, {record_id, _, _} = target, kind, draft, content}
       ),
       do: handle_queued_draft(state, target, kind, draft, content)

  defp handle_remote_composer(state, _record_id, {:queue, _, _, _, _}),
    do: {:reply, {:error, :stale_target}, state}

  defp handle_remote_composer(state, record_id, {:confirm_queue_receipt, {_, _, _, _} = receipt}),
    do: acknowledge_queue_receipt(state, record_id, receipt)

  defp handle_remote_composer(state, record_id, {:reconcile_submission, revision, submission_id})
       when is_integer(revision) and revision >= 0 and is_binary(submission_id) and
              byte_size(submission_id) == 24 do
    result =
      SessionStore.composer_admission(
        record_id,
        revision,
        submission_id,
        state.session_store_dir,
        artifact_store_opts(state)
      )

    {:reply, result, state}
  end

  defp handle_remote_composer(
         state,
         record_id,
         {:inspect_attachment, {token, revision} = identity}
       )
       when is_binary(token) and is_binary(revision),
       do: {:reply, inspect_composer_attachment(state, record_id, identity), state}

  defp handle_remote_composer(state, _record_id, :read_queue),
    do: {:reply, {:ok, pending_input_summaries(state.turn_execution)}, state}

  defp handle_remote_composer(state, _record_id, :read_queue_contents),
    do: {:reply, {:ok, queue_contents_of(state.turn_execution)}, state}

  defp handle_remote_composer(state, record_id, {:place_queued_input, {id, revision}, placement})
       when is_integer(id) and id > 0 and is_integer(revision) and revision > 0,
       do: place_queued_input_reply(state, record_id, {id, revision}, placement)

  defp handle_remote_composer(state, record_id, {:send_queued_input_now, {id, revision}})
       when is_integer(id) and id > 0 and is_integer(revision) and revision > 0,
       do: send_queued_input_now_reply(state, record_id, {id, revision})

  defp handle_remote_composer(state, record_id, {:withdraw_queued_input, {id, revision}})
       when is_integer(id) and id > 0 and is_integer(revision) and revision > 0,
       do: change_queued_input_reply(state, record_id, id, revision, :remove)

  defp handle_remote_composer(state, record_id, {:read_queued_input_text, identity}),
    do: {:reply, queued_input_text_result(state, record_id, identity), state}

  defp handle_remote_composer(state, record_id, {:edit_queued_input, {id, revision}, text})
       when is_integer(id) and id > 0 and is_integer(revision) and revision > 0 and
              is_binary(text),
       do:
         change_queued_input_reply(state, record_id, id, revision, {:replace_prompt, text, text})

  defp handle_remote_composer(state, record_id, operation) do
    result =
      with :ok <- validate_composer_draft_access(state, record_id, operation) do
        composer_draft(state, record_id, operation)
      end

    {:reply, result, state}
  end

  @spec acknowledge_queue_receipt(state(), String.t(), TurnExecution.queue_receipt()) ::
          {:reply, :ok | {:error, term()}, state()}
  defp acknowledge_queue_receipt(state, record_id, receipt) do
    with :ok <- validate_writable_composer_record(state, record_id),
         {:ok, execution} <- TurnExecution.confirm_queue_receipt(state.turn_execution, receipt),
         {:ok, committed} <- commit_effect_snapshot(state, %{state | turn_execution: execution}) do
      {:reply, :ok, committed}
    else
      :unchanged -> {:reply, :ok, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  @spec remote_draft_prompt(state(), String.t(), [DraftAttachment.identity()], content) ::
          {:ok, SessionStore.draft_revision(), content} | {:error, term()}
        when content: String.t() | [ReqLLM.Message.ContentPart.t()]
  defp remote_draft_prompt(state, record_id, [], content) do
    case composer_draft(state, record_id, :read) do
      {:ok, revision, nil} -> {:ok, revision, content}
      {:ok, revision, %DraftSnapshot{attachments: []}} -> {:ok, revision, content}
      {:ok, _revision, _draft} -> {:error, :draft_attachments_changed}
      {:error, _reason} = error -> error
    end
  end

  defp remote_draft_prompt(state, record_id, shown, content) do
    with {:ok, revision, retained} <-
           SessionStore.resolve_draft_attachments(
             record_id,
             shown,
             state.session_store_dir,
             artifact_store_opts(state)
           ),
         {:ok, prompt} <-
           DraftAttachment.append_to_prompt(content, retained, state.model_selection) do
      {:ok, revision, prompt}
    end
  end

  @spec schedule_save_retry(state()) :: state()
  defp schedule_save_retry(state) do
    {:ok, persistence, delay_ms} = Persistence.failed(state.persistence)
    token = make_ref()
    timer_ref = Process.send_after(self(), {:save_session, token}, delay_ms)
    {:ok, scheduled} = Persistence.scheduled(persistence, token, timer_ref)
    %{state | persistence: scheduled}
  end

  @spec composer_draft(state(), String.t(), composer_draft_operation()) ::
          {:ok, SessionStore.draft_revision(), DraftSnapshot.t() | nil}
          | {:ok, SessionStore.draft_revision(), DraftSnapshot.attachment()}
          | {:ok, SessionStore.draft_revision()}
          | {:ok, TurnExecution.queue_receipt()}
          | {:error, term()}
  defp composer_draft(state, record_id, :read) do
    SessionStore.read_presentation(record_id, state.session_store_dir, artifact_store_opts(state))
  end

  defp composer_draft(state, record_id, {:reconcile_queue, sequence, token, previous}) do
    case TurnExecution.queued_submission(state.turn_execution, sequence, token) do
      {:queued, receipt} -> {:ok, receipt}
      _missing -> missing_queue_receipt(state, record_id, previous)
    end
  end

  defp composer_draft(state, record_id, {:save, expected, draft})
       when is_integer(expected) and expected >= 0 do
    SessionStore.save_presentation(
      record_id,
      expected,
      draft,
      state.session_store_dir,
      artifact_store_opts(state)
    )
  end

  defp composer_draft(state, record_id, {:remove_attachment, expected, draft})
       when is_integer(expected) and expected >= 0 do
    SessionStore.save_attachment_removal(
      record_id,
      expected,
      draft,
      state.session_store_dir,
      artifact_store_opts(state)
    )
  end

  defp composer_draft(state, record_id, {:attach_text, expected, draft, snapshot})
       when is_integer(expected) and expected >= 0 and is_struct(draft, DraftSnapshot) and
              is_list(draft.attachments) do
    SessionStore.attach_text(
      record_id,
      expected,
      draft,
      snapshot,
      state.session_store_dir,
      artifact_store_opts(state)
    )
  end

  defp composer_draft(state, record_id, {:attach_texts, expected, draft, [_ | _] = snapshots})
       when is_integer(expected) and expected >= 0 and is_struct(draft, DraftSnapshot) and
              is_list(draft.attachments) do
    SessionStore.attach_texts(
      record_id,
      expected,
      draft,
      snapshots,
      state.session_store_dir,
      artifact_store_opts(state)
    )
  end

  defp composer_draft(state, record_id, {:attach_images, expected, draft, [_ | _] = images})
       when is_integer(expected) and expected >= 0 and is_struct(draft, DraftSnapshot) do
    SessionStore.attach_images(
      record_id,
      expected,
      draft,
      images,
      state.session_store_dir,
      artifact_store_opts(state)
    )
  end

  defp composer_draft(_state, _record_id, _operation), do: {:error, :invalid_draft_operation}

  @spec missing_queue_receipt(state(), String.t(), SessionStore.draft_revision()) ::
          {:error, :queue_receipt_missing | :queue_receipt_unconfirmed}
  defp missing_queue_receipt(state, record_id, previous) do
    case composer_draft(state, record_id, :read) do
      {:ok, ^previous, _draft} -> {:error, :queue_receipt_missing}
      _changed_or_unavailable -> {:error, :queue_receipt_unconfirmed}
    end
  end

  @spec restore_draft_only_session(state(), String.t()) :: {:reply, term(), state()}
  defp restore_draft_only_session(state, record_id) do
    with true <- Persistence.enabled?(state.persistence) || {:error, :not_persistent},
         :ok <- persist_current_before_replacement(state, record_id),
         {:ok, reservation} <- reserve_session_identity(state, record_id) do
      case commit_session_identity(state, reservation) do
        :ok ->
          now = DateTime.utc_now()
          execution = TurnExecution.restore(state.turn_execution)

          state = remove_command_help(state)

          staged = %{
            state
            | session_id: record_id,
              custom_title: nil,
              archived?: false,
              completed_turns: 0,
              interrupted_on_restore?: false,
              created_at: now,
              transcript: state.transcript |> Transcript.reset([]) |> Transcript.touch(now),
              continuation: Continuation.reset(state.continuation),
              checklist: Checklist.new(),
              checklist_archive: ChecklistArchive.new(),
              file_changes: [],
              job_ledger: JobLedger.new(),
              # A record that holds only a draft has no conversation yet, so it begins in this session's place.
              # Nothing of the conversation shown before, its folder least of all, carries over.
              recorded_folder: :here,
              working_folder: state.place,
              stored_working_folder: nil,
              tool_worktree: nil,
              live_request_id: nil,
              stopped_request_id: nil,
              settled_usage_request_ids: MapSet.new(),
              tool_authority: %{
                state.tool_authority
                | revision: make_ref(),
                  invocations: %{},
                  persistence_failure: nil
              }
          }

          {:ok, restored} = install_loaded_session_state(state, staged, execution)
          {:reply, :ok, restart_external_provider(restored)}

        {:error, reason} ->
          abort_session_identity(state, reservation)
          {:reply, {:error, {:session_identity_commit_failed, reason}}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @spec begin_loaded_session_restore(
          state(),
          SessionStore.session_data(),
          GenServer.from()
        ) :: {:reply, term(), state()} | {:noreply, state()}
  defp begin_loaded_session_restore(state, data, _from) do
    route = resolve_saved_model_selection(restore_base(state, data), data)

    case restore_loaded_session(state, data, route) do
      {:ok, restored} -> {:reply, :ok, record_recovered_folder(restored, data)}
      {:error, reason, restored} -> {:reply, {:error, reason}, restored}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # A record without a folder entry gets one as soon as the restore is done, so the next restore reads the entry.
  # The save is this session's own next message.
  # A conversation that can only be read is not written.
  @spec record_recovered_folder(state(), SessionStore.session_data()) :: state()
  defp record_recovered_folder(%{working_folder: nil} = state, _data), do: state

  defp record_recovered_folder(state, data) do
    if Map.get(data, :stored_working_folder) == nil, do: send(self(), :save_session)
    state
  end

  @spec restore_loaded_session(state(), SessionStore.session_data(), saved_route()) ::
          {:ok, state()} | {:error, term(), state()} | {:error, term()}
  defp restore_loaded_session(state, data, route) do
    case persist_current_before_replacement(state, data.id) do
      :ok -> reserve_loaded_session(state, data, route)
      {:error, reason} -> {:error, {:save_current_failed, reason}}
    end
  end

  @spec reserve_loaded_session(state(), SessionStore.session_data(), saved_route()) ::
          {:ok, state()} | {:error, term(), state()} | {:error, term()}
  defp reserve_loaded_session(state, data, route) do
    case reserve_session_identity(state, data.id) do
      {:ok, reservation} -> restore_reserved_session(state, data, route, reservation)
      {:error, _reason} = error -> error
    end
  end

  @spec restore_reserved_session(
          state(),
          SessionStore.session_data(),
          saved_route(),
          SessionManager.identity_reservation() | :unchanged | :unmanaged
        ) :: {:ok, state()} | {:error, term(), state()} | {:error, term()}
  defp restore_reserved_session(state, data, route, reservation) do
    case restore_loaded_candidate(state, data, route, reservation) do
      {:ok, _restored} = result ->
        result

      {:error, {:checkpoint_reconciliation_uncertain, _reason}, _restored} = uncertain ->
        uncertain

      {:error, _reason, _restored} = fenced_error ->
        abort_session_identity(state, reservation)
        fenced_error

      {:error, _reason} = error ->
        abort_session_identity(state, reservation)
        error
    end
  end

  @typep staged_identity_commit ::
           SessionManager.staged_identity_commit() | :unchanged | :unmanaged

  @spec reserve_session_identity(state(), String.t()) ::
          {:ok, SessionManager.identity_reservation() | :unchanged | :unmanaged}
          | {:error, term()}
  defp reserve_session_identity(%{session_manager: nil}, _target_id), do: {:ok, :unmanaged}
  defp reserve_session_identity(%{session_id: target_id}, target_id), do: {:ok, :unchanged}

  defp reserve_session_identity(state, target_id) do
    SessionManager.reserve_session_identity(state.session_manager, target_id)
  end

  @spec commit_session_identity(
          state(),
          SessionManager.identity_reservation() | :unchanged | :unmanaged
        ) ::
          :ok | {:error, term()}
  defp commit_session_identity(_state, reservation) when reservation in [:unchanged, :unmanaged],
    do: :ok

  defp commit_session_identity(state, reservation) do
    SessionManager.commit_session_identity(state.session_manager, reservation)
  end

  @spec begin_session_identity_commit(
          state(),
          SessionManager.identity_reservation() | :unchanged | :unmanaged
        ) ::
          {:ok, staged_identity_commit()} | {:error, term()}
  defp begin_session_identity_commit(_state, reservation)
       when reservation in [:unchanged, :unmanaged],
       do: {:ok, reservation}

  defp begin_session_identity_commit(state, reservation) do
    SessionManager.begin_session_identity_commit(state.session_manager, reservation)
  end

  @spec finish_session_identity_commit(state(), staged_identity_commit()) ::
          :ok | {:error, term()}
  defp finish_session_identity_commit(_state, staged) when staged in [:unchanged, :unmanaged],
    do: :ok

  defp finish_session_identity_commit(state, staged) do
    SessionManager.finish_session_identity_commit(state.session_manager, staged)
  end

  @spec rollback_session_identity_commit(state(), staged_identity_commit()) :: :ok
  defp rollback_session_identity_commit(_state, staged) when staged in [:unchanged, :unmanaged],
    do: :ok

  defp rollback_session_identity_commit(state, staged) do
    SessionManager.rollback_session_identity_commit(state.session_manager, staged)
  end

  @spec abort_session_identity(
          state(),
          SessionManager.identity_reservation() | :unchanged | :unmanaged
        ) :: :ok
  defp abort_session_identity(_state, reservation) when reservation in [:unchanged, :unmanaged],
    do: :ok

  defp abort_session_identity(state, reservation) do
    SessionManager.abort_session_identity(state.session_manager, reservation)
  end

  # Only a registry provider is saved by id, because restore looks the id up in the registry.
  @spec saved_provider_id(state()) :: String.t() | nil
  defp saved_provider_id(%{unresolved_route: {_stored, _intent, id}}) when is_binary(id), do: id

  defp saved_provider_id(%{provider: provider}) when is_registered_external_provider(provider),
    do: provider.id

  defp saved_provider_id(_state), do: nil

  # A saved route that cannot resolve now (ambiguous, removed, or missing its credential) does not
  # block access to the saved history. The session opens without a selection and retains the
  # resolution problem, so the connection snapshot shows the route as unavailable with its remedy.
  @spec resolve_saved_model_selection(state(), SessionStore.session_data()) :: saved_route()
  defp resolve_saved_model_selection(state, data) do
    case Map.get(data, :provider_id) do
      provider_id when is_binary(provider_id) ->
        resolve_saved_external_provider(state.provider_registry, provider_id)

      nil ->
        resolve_saved_native_selection(state, data)
    end
  end

  @spec resolve_saved_external_provider(GenServer.server(), String.t()) :: saved_route()
  defp resolve_saved_external_provider(registry, provider_id) do
    case ProviderRegistry.lookup(registry, provider_id) do
      {:ok,
       %ProviderRegistry.Entry{
         status: %ProviderStatus{availability: {:unavailable, _reason, _remedy}} = status
       }} ->
        {:external_unavailable, provider_id, {:provider_unavailable, status}}

      {:ok, %ProviderRegistry.Entry{} = entry} ->
        {:external, entry}

      {:error, reason} ->
        {:external_unavailable, provider_id, reason}
    end
  catch
    :exit, _reason -> {:external_unavailable, provider_id, :registry_unavailable}
  end

  @spec resolve_saved_native_selection(state(), SessionStore.session_data()) :: saved_route()
  defp resolve_saved_native_selection(
         %{provider: %{module: MingaAgent.Providers.Native}} = state,
         data
       ) do
    opts = model_resolution_opts(state)

    result =
      case Map.get(data, :model_selection) do
        %ModelSelection{} = selection ->
          ModelResolver.restore(selection, opts)

        %Stored{} = stored ->
          ModelResolver.restore(stored, opts)

        nil ->
          intent = Map.get(data, :selection_intent, %{"model" => data.model_name})
          ModelResolver.resolve(intent, opts)
      end

    case result do
      {:ok, selection} -> {:resolved, selection}
      {:error, reason} -> {:unresolved, reason}
    end
  end

  defp resolve_saved_native_selection(_state, _data), do: {:resolved, nil}

  # Sessions saved before the selection problem moved to the connection snapshot stored it as a
  # permanent transcript error. A restore now retains any current selection problem in the
  # connection snapshot, so that old notice is never current and must not be shown.
  @spec drop_retired_selection_notices(Transcript.t()) :: Transcript.t()
  defp drop_retired_selection_notices(transcript) do
    retained =
      for {id, message} <- Transcript.messages_with_ids(transcript),
          not retired_selection_notice?(message),
          do: id

    Transcript.compact(transcript, retained)
  end

  @spec retired_selection_notice?(Message.t()) :: boolean()
  defp retired_selection_notice?({:system, "Model selection needs correction: " <> _, :error}),
    do: true

  defp retired_selection_notice?(_message), do: false

  @spec restore_loaded_candidate(
          state(),
          SessionStore.session_data(),
          saved_route(),
          SessionManager.identity_reservation() | :unchanged | :unmanaged
        ) :: {:ok, state()} | {:error, term(), state()} | {:error, term()}
  defp restore_loaded_candidate(state, data, route, reservation) do
    {selection, resolution_problem} = saved_route_selection(route)
    unresolved_route = saved_unresolved_route(route, data)
    loaded_at = parse_datetime(Map.get(data, :last_message_at)) || DateTime.utc_now()
    model_name = selection_model_name(selection, data.model_name)
    provider_name = saved_route_provider_name(route, selection, data)

    base = restore_base(state, data)

    lifecycle =
      restored_provider_lifecycle(base, data, route, model_name, provider_name, selection)

    transcript =
      Transcript.restore(
        state.transcript,
        data.messages,
        data.message_ids,
        Map.get(data, :branches, []),
        data.usage,
        Map.get(data, :pinned_ids, MapSet.new()),
        loaded_at,
        Map.get(data, :entry_facts, %{})
      )
      |> drop_retired_selection_notices()

    execution =
      TurnExecution.restore_pending_inputs(Map.get(data, :pending_inputs, {1, [], [], []}))

    {credential_readiness, credentials_configured} =
      loaded_selection_readiness(base, route, selection)

    recorded = recorded_folder(data)
    working = conversation_folder(state, recorded)
    {place, lifecycle} = restore_scratch_place(state.place, lifecycle, working)

    candidate = %{
      state
      | session_id: data.id,
        custom_title: Map.get(data, :custom_title),
        archived?: Map.get(data, :archived?, false),
        completed_turns: Map.get(data, :completed_turns),
        interrupted_on_restore?: Map.get(data, :interrupted?, false),
        transcript: transcript,
        continuation: data.continuation,
        checklist: Map.get(data, :checklist, Checklist.new()),
        checklist_archive: Map.get(data, :checklist_archive, ChecklistArchive.new()),
        file_changes: Map.get(data, :file_changes, []),
        job_ledger:
          JobLedger.restore(Map.get(data, :job_ledger, JobLedger.new()), DateTime.utc_now()),
        provider: lifecycle,
        provider_help: %{state.provider_help | binding: nil, calls: %{}},
        place: place,
        recorded_folder: recorded,
        working_folder: working,
        stored_working_folder: Map.get(data, :stored_working_folder),
        tool_worktree: Map.get(data, :tool_worktree),
        credential_readiness: credential_readiness,
        credentials_configured: credentials_configured,
        model_selection: selection,
        unresolved_route: unresolved_route,
        connection: Connection.resolved(state.connection, resolution_problem),
        turn_execution: execution,
        live_request_id: nil,
        stopped_request_id: nil,
        settled_usage_request_ids: MapSet.new(),
        tool_authority: %{
          state.tool_authority
          | revision: make_ref(),
            invocations: %{},
            persistence_failure: nil
        },
        queued_model_selection: nil,
        pending_thinking_level: nil,
        validate_initial_external_model?: false,
        initial_resolution_problem?: false,
        user_turn_started?: true,
        created_at: Map.get(data, :created_at)
    }

    candidate =
      Map.update!(
        candidate,
        :transcript,
        &Transcript.advance_next_id(&1, candidate.continuation.next_boundary_id)
      )

    with {:ok, staged, reconciled?} <- prepare_loaded_checkpoint_reconciliation(candidate),
         {:ok, staged} <- prepare_reconciliation_warning(staged, reconciled?),
         {:ok, staged} <- restore_loaded_route_provider(staged, state.model_selection, route) do
      finish_staged_session_restore(state, staged, execution, reservation, reconciled?)
    end
  end

  # A record without a provider id is native, so it must not restore into a running registry provider.
  @spec restore_base(state(), SessionStore.session_data()) :: state()
  defp restore_base(%{provider: provider} = state, data)
       when is_registered_external_provider(provider) do
    with nil <- Map.get(data, :provider_id),
         {:ok, %ProviderRegistry.Entry{spec: spec}} <-
           ProviderRegistry.lookup(state.provider_registry, "native") do
      %{state | provider: detached_native_lifecycle(state, spec)}
    else
      _external_or_unavailable -> state
    end
  catch
    :exit, _reason -> state
  end

  defp restore_base(state, _data), do: state

  @spec detached_native_lifecycle(state(), MingaAgent.Provider.Spec.t()) :: ProviderLifecycle.t()
  defp detached_native_lifecycle(state, spec) do
    opts =
      state.native_provider_opts
      |> Keyword.put(:subscriber, self())
      |> Keyword.put_new(:workdir, state.workdir)

    ProviderLifecycle.new(
      module: spec.module,
      id: spec.id,
      source: spec.source,
      provider_opts: opts,
      model_name: state.provider.model_name,
      provider_name: state.provider.provider_name,
      lease: nil,
      restart: Map.to_list(state.provider.restart_policy)
    )
  end

  # What the record holds decides: its folder entry, else the system instructions it ran with,
  # never its messages or tool output.
  @spec recorded_folder(SessionStore.session_data()) :: MingaAgent.WorkingFolder.t() | :undecided
  defp recorded_folder(data) do
    MingaAgent.WorkingFolder.of_record(
      Map.get(data, :stored_working_folder),
      captured_instructions(data),
      history?(data)
    )
  end

  @spec history?(SessionStore.session_data()) :: boolean()
  defp history?(%{continuation: %Continuation{messages: [_first | _rest]}}), do: true
  defp history?(_never_ran), do: false

  @spec captured_instructions(SessionStore.session_data()) :: [String.t()]
  defp captured_instructions(%{continuation: %Continuation{} = continuation}),
    do: Continuation.captured_instructions(continuation)

  # Where this session's provider works, or will work once it starts: what it decided,
  # else what its start options say.
  @spec session_place(state()) :: MingaAgent.WorkingFolder.t() | nil
  defp session_place(%{place: {_kind, _detail} = place}), do: place

  defp session_place(%{provider: %ProviderLifecycle{opts: opts}}) do
    case {Keyword.get(opts, :working_folder), Keyword.get(opts, :project_view),
          Keyword.get(opts, :project_root)} do
      {{_kind, _detail} = decided, _view, _root} -> decided
      {nil, %{project_root: root}, _root} when is_binary(root) -> {:project, root}
      {nil, nil, root} when is_binary(root) -> {:project, root}
      {nil, _view, _root} -> nil
    end
  end

  @spec declares_folder?(module()) :: boolean()
  defp declares_folder?(module),
    do: Code.ensure_loaded?(module) and function_exported?(module, :working_folder, 1)

  # A conversation that cannot continue here says so once, in its own transcript,
  # so a later restore of the same record does not say it again.
  # The Editor offers the next step from the event.
  @spec say_read_only(state()) :: state()
  defp say_read_only(state) do
    if MingaAgent.WorkingFolder.read_only?(state.working_folder),
      do: say_read_only_line(state),
      # A conversation that continues here replaces whatever the Editor still shows about one that could not.
      else: broadcast(state, :conversation_continues)
  end

  @spec say_read_only_line(state()) :: state()
  defp say_read_only_line(state) do
    line = MingaAgent.WorkingFolder.refusal(state.working_folder)
    broadcast(state, {:conversation_read_only, line})

    said? =
      Enum.any?(Transcript.messages(state.transcript), &match?({:system, ^line, _level}, &1))

    if said?, do: state, else: append_system_message(state, line, :info)
  end

  @spec saved_route_selection(saved_route()) ::
          {ModelSelection.t() | nil, ModelResolver.resolution_error() | nil}
  defp saved_route_selection({:resolved, selection}), do: {selection, nil}
  defp saved_route_selection({:unresolved, reason}), do: {nil, reason}
  defp saved_route_selection({:external, _entry}), do: {nil, nil}

  defp saved_route_selection({:external_unavailable, provider_id, reason}),
    do: {nil, {:route_unavailable, external_unavailable_message(provider_id, reason)}}

  @spec saved_route_provider_name(
          saved_route(),
          ModelSelection.t() | nil,
          SessionStore.session_data()
        ) :: String.t()
  defp saved_route_provider_name(_route, %ModelSelection{} = selection, _data),
    do: selection.route.model_provider

  defp saved_route_provider_name(
         {:external, %ProviderRegistry.Entry{spec: spec}},
         _selection,
         _data
       ),
       do: spec.display_name

  defp saved_route_provider_name(_route, _selection, data), do: data.provider_name

  @spec restored_provider_lifecycle(
          state(),
          SessionStore.session_data(),
          saved_route(),
          String.t(),
          String.t(),
          ModelSelection.t() | nil
        ) :: ProviderLifecycle.t()
  defp restored_provider_lifecycle(
         state,
         data,
         {:external, %ProviderRegistry.Entry{spec: spec} = entry},
         model_name,
         provider_name,
         _selection
       ) do
    restored_model = restored_external_model_id(data, entry)
    saved_level = Map.get(data, :provider_thinking_level)

    {reported, resolved_model, suffix_level} =
      case restored_model do
        nil -> {nil, nil, nil}
        id -> resolve_reported(entry, id)
      end

    {label, levels, level} = external_model(reported, suffix_level || saved_level)

    # Before the extension has reported this model, the saved level still reaches the provider and
    # stays in the record; `refresh_external_model/1` describes the model once it is reported.
    provider_opts =
      state
      |> external_provider_opts(resolved_model)
      |> put_external_thinking_level(if(reported, do: level, else: saved_level))

    lifecycle_model_name =
      cond do
        reported -> resolved_model
        is_nil(restored_model) -> spec.display_name
        true -> model_name
      end

    ProviderLifecycle.new(
      module: spec.module,
      id: spec.id,
      source: spec.source,
      registered_external?: spec.module != MingaAgent.Providers.Native,
      provider_opts: provider_opts,
      capabilities: spec.capabilities,
      model_name: lifecycle_model_name,
      model_label: label,
      thinking_levels: levels,
      provider_name: provider_name,
      lease: nil,
      restart: Map.to_list(state.provider.restart_policy)
    )
  end

  defp restored_provider_lifecycle(state, _data, _route, model_name, provider_name, selection) do
    provider_opts =
      state.provider.opts
      |> Keyword.put(:model, model_name)
      |> maybe_put_model_selection(selection)

    ProviderLifecycle.replace(
      state.provider,
      model_name,
      provider_name,
      provider_opts
    )
  end

  @spec restored_external_model_id(SessionStore.session_data(), ProviderRegistry.Entry.t()) ::
          String.t() | nil
  defp restored_external_model_id(%{selection_intent: %{"provider_default" => true}}, _entry),
    do: nil

  defp restored_external_model_id(
         %{selection_intent: %{"provider_default" => false, "model" => model}},
         _entry
       )
       when is_binary(model) and model != "",
       do: model

  defp restored_external_model_id(%{selection_intent: %{"model" => model}} = data, entry)
       when is_binary(model) and model != "",
       do: legacy_external_model_id(model, data, entry)

  defp restored_external_model_id(%{model_name: model_name} = data, entry)
       when is_binary(model_name) and model_name != "",
       do: legacy_external_model_id(model_name, data, entry)

  defp restored_external_model_id(_data, _entry), do: nil

  @spec legacy_external_model_id(
          String.t(),
          SessionStore.session_data(),
          ProviderRegistry.Entry.t()
        ) :: String.t() | nil
  defp legacy_external_model_id(model, data, %ProviderRegistry.Entry{spec: spec} = entry) do
    saved_provider = Map.get(data, :provider_name)

    placeholder? =
      model in ["", AgentConfig.unconfigured_model(), spec.display_name, saved_provider]

    cond do
      not placeholder? -> model
      reported_external_model?(entry, model) -> model
      true -> nil
    end
  end

  @spec reported_external_model?(ProviderRegistry.Entry.t(), String.t()) :: boolean()
  defp reported_external_model?(entry, model) do
    case resolve_reported(entry, model) do
      {%{}, _id, _suffix} -> true
      _unreported -> false
    end
  end

  @spec external_unavailable_message(String.t(), term()) :: String.t()
  defp external_unavailable_message(
         _provider_id,
         {:provider_unavailable, %ProviderStatus{availability: {:unavailable, _reason, remedy}}}
       ),
       do: remedy

  defp external_unavailable_message(provider_id, :disabled),
    do: "Agent provider #{provider_id} is disabled. Enable it or pick another model with /model."

  defp external_unavailable_message(provider_id, _reason),
    do: "Agent provider #{provider_id} is unavailable. Choose another model with /model."

  @spec saved_unresolved_route(saved_route(), SessionStore.session_data()) ::
          unresolved_route() | nil
  defp saved_unresolved_route({:resolved, _selection}, _data), do: nil
  defp saved_unresolved_route({:external, _entry}, _data), do: nil

  defp saved_unresolved_route({:external_unavailable, provider_id, _reason}, data) do
    {nil, Map.get(data, :selection_intent), provider_id}
  end

  defp saved_unresolved_route({:unresolved, _reason}, data) do
    stored =
      case Map.get(data, :model_selection) do
        %Stored{} = stored -> stored
        _absent -> nil
      end

    {stored, Map.get(data, :selection_intent), nil}
  end

  # An unresolved saved route has no exact selection to hand the provider, so the provider is
  # neither started nor retargeted here. Installation stops any previous provider once the
  # restore commits; prompts stay refused until the user chooses a route.
  @spec restore_loaded_route_provider(state(), ModelSelection.t() | nil, saved_route()) ::
          {:ok, state()} | {:error, {:provider_model_restore_failed, term()}}
  defp restore_loaded_route_provider(staged, current_selection, {:resolved, _selection}),
    do: restore_loaded_provider_model(staged, current_selection)

  defp restore_loaded_route_provider(staged, current_selection, {:external, _entry}),
    do: restore_loaded_provider_model(staged, current_selection)

  defp restore_loaded_route_provider(staged, _current_selection, {:unresolved, _reason}),
    do: {:ok, staged}

  defp restore_loaded_route_provider(
         staged,
         _current_selection,
         {:external_unavailable, _provider_id, _reason}
       ),
       do: {:ok, staged}

  @spec loaded_selection_readiness(state(), saved_route(), ModelSelection.t() | nil) ::
          {Credentials.readiness(), boolean()}
  defp loaded_selection_readiness(_state, {:external, _entry}, _selection),
    do: {:configured, true}

  defp loaded_selection_readiness(_state, {:external_unavailable, _id, _reason}, _selection),
    do: {:unconfigured, false}

  defp loaded_selection_readiness(_state, _route, %ModelSelection{}), do: {:configured, true}

  defp loaded_selection_readiness(
         %{provider: %{module: MingaAgent.Providers.Native}},
         _route,
         nil
       ) do
    {:unconfigured, false}
  end

  defp loaded_selection_readiness(state, _route, nil) do
    {state.credential_readiness, state.credentials_configured}
  end

  @spec finish_staged_session_restore(
          state(),
          state(),
          TurnExecution.t(),
          SessionManager.identity_reservation() | :unchanged | :unmanaged,
          boolean()
        ) :: {:ok, state()} | {:error, term(), state()} | {:error, term()}
  defp finish_staged_session_restore(
         state,
         staged,
         execution,
         reservation,
         reconciled?
       ) do
    if reconciled? and not Persistence.enabled?(staged.persistence) do
      rollback_loaded_restore(
        staged,
        state,
        {:checkpoint_reconciliation_failed, :session_persistence_disabled}
      )
    else
      case begin_session_identity_commit(state, reservation) do
        {:ok, identity_commit} ->
          persist_staged_session_restore(
            state,
            staged,
            execution,
            identity_commit,
            reconciled?
          )

        {:error, reason} ->
          rollback_loaded_restore(staged, state, {:session_identity_commit_failed, reason})
      end
    end
  end

  @spec persist_staged_session_restore(
          state(),
          state(),
          TurnExecution.t(),
          staged_identity_commit(),
          boolean()
        ) :: {:ok, state()} | {:error, term(), state()} | {:error, term()}
  defp persist_staged_session_restore(
         state,
         staged,
         execution,
         identity_commit,
         reconciled?
       ) do
    case maybe_commit_loaded_checkpoint_snapshot(staged, reconciled?) do
      {:ok, committed} ->
        finish_loaded_session_commit(
          state,
          staged,
          committed,
          execution,
          identity_commit,
          :ok
        )

      {:error, {:checkpoint_reconciliation_uncertain, reason}, committed} ->
        finish_loaded_session_commit(
          state,
          staged,
          committed,
          execution,
          identity_commit,
          {:uncertain, reason}
        )

      {:error, failure} ->
        :ok = rollback_session_identity_commit(state, identity_commit)
        rollback_loaded_restore(staged, state, failure)
    end
  end

  @typep loaded_commit_outcome :: :ok | {:uncertain, term()}

  @spec finish_loaded_session_commit(
          state(),
          state(),
          state(),
          TurnExecution.t(),
          staged_identity_commit(),
          loaded_commit_outcome()
        ) :: {:ok, state()} | {:error, term(), state()} | {:error, term()}
  defp finish_loaded_session_commit(
         state,
         staged,
         committed,
         execution,
         identity_commit,
         outcome
       ) do
    case finish_session_identity_commit(state, identity_commit) do
      :ok ->
        install_committed_loaded_session(committed, state, execution, outcome)

      {:error, commit_reason} ->
        failure =
          case outcome do
            :ok -> {:session_identity_commit_failed, commit_reason}
            {:uncertain, reason} -> {:session_identity_commit_failed, commit_reason, reason}
          end

        rollback_loaded_restore(staged, state, failure)
    end
  end

  @spec install_committed_loaded_session(
          state(),
          state(),
          TurnExecution.t(),
          loaded_commit_outcome()
        ) :: {:ok, state()} | {:error, {:checkpoint_reconciliation_uncertain, term()}, state()}
  defp install_committed_loaded_session(committed, previous, execution, :ok) do
    install_loaded_session_state(previous, committed, execution)
  end

  defp install_committed_loaded_session(
         committed,
         previous,
         execution,
         {:uncertain, reason}
       ) do
    {:ok, loaded} = install_loaded_session_state(previous, committed, execution)

    {:error, {:checkpoint_reconciliation_uncertain, reason},
     mark_uncertain_persistence(loaded, reason)}
  end

  @spec maybe_commit_loaded_checkpoint_snapshot(state(), boolean()) ::
          {:ok, state()}
          | {:error, {:checkpoint_reconciliation_uncertain, term()}, state()}
          | {:error, {:checkpoint_reconciliation_failed, term()}}
  defp maybe_commit_loaded_checkpoint_snapshot(staged, false), do: {:ok, staged}

  defp maybe_commit_loaded_checkpoint_snapshot(staged, true) do
    case commit_loaded_checkpoint_snapshot(staged, staged) do
      {:ok, committed} ->
        {:ok, committed}

      {:error, {:snapshot_commit_uncertain, reason}, committed} ->
        {:error, {:checkpoint_reconciliation_uncertain, reason}, committed}

      {:error, reason} ->
        {:error, {:checkpoint_reconciliation_failed, reason}}
    end
  end

  @spec mark_uncertain_persistence(state(), term()) :: state()
  defp mark_uncertain_persistence(state, reason) do
    Minga.Log.warning(
      :agent,
      "[Agent.Session] persistence sync uncertain for #{state.session_id}: #{inspect(reason)}"
    )

    {persistence, timer_to_cancel} = Persistence.changed(state.persistence)
    cancel_runtime_timer(timer_to_cancel)
    %{state | persistence: persistence}
  end

  @spec rollback_loaded_restore(state(), state(), term()) ::
          {:error, term()} | {:error, term(), state()}
  defp rollback_loaded_restore(staged, previous, primary_error) do
    case rollback_loaded_provider_model(staged, previous.model_selection, previous.provider) do
      :ok ->
        {:error, primary_error}

      {:error, provider_rollback_error} ->
        {:error, {:restore_rollback_failed, primary_error, provider_rollback_error},
         fence_unrestored_provider_route(previous, provider_rollback_error)}
    end
  end

  # A running provider whose model was switched to the aborted load target and
  # refused rollback cannot stay attached to the old conversation; stop it and
  # block further prompts until a valid route or session is chosen explicitly.
  @spec fence_unrestored_provider_route(state(), term()) :: state()
  defp fence_unrestored_provider_route(state, rollback_error) do
    message =
      "Failed to restore the original provider model after loading failed: #{inspect(rollback_error)}. Choose a model with /model or reload a conversation."

    state
    |> end_admission_without_provider()
    |> stop_provider_lifecycle()
    |> Map.put(:route_rollback_failure, rollback_error)
    |> mark_connection_provider_failed()
    |> mark_provider_failed(message)
    |> recover_interrupted_request()
    |> invalidate_connection(:selection)
    |> append_error_message_once(message)
    |> notify_messages_changed()
    |> broadcast({:error, message})
    |> publish_connection()
  end

  @spec restore_loaded_provider_model(state(), ModelSelection.t() | nil) ::
          {:ok, state()} | {:error, {:provider_model_restore_failed, term()}}
  defp restore_loaded_provider_model(state, current_selection) do
    case apply_loaded_model_to_provider(state, current_selection) do
      {:ok, state} -> {:ok, state}
      {:error, reason} -> {:error, {:provider_model_restore_failed, reason}}
    end
  end

  @spec install_loaded_session_state(state(), state(), TurnExecution.t()) :: {:ok, state()}
  defp install_loaded_session_state(state, staged, execution) do
    current =
      state
      |> cancel_compaction()
      |> cancel_save_timer()
      |> retire_conversation_children()
      |> revoke_provider_help_calls()
      |> remove_command_help()
      |> restore_turn_execution(execution)

    :ok = CancellationGate.register_task_session(staged.session_id, current.session_id)
    {persistence, timer_to_cancel} = Persistence.restored(current.persistence)
    cancel_runtime_timer(timer_to_cancel)

    loaded = %{
      current
      | session_id: staged.session_id,
        custom_title: staged.custom_title,
        archived?: staged.archived?,
        completed_turns: staged.completed_turns,
        interrupted_on_restore?: staged.interrupted_on_restore?,
        transcript: staged.transcript,
        continuation: staged.continuation,
        compaction_skip_revision: nil,
        checklist: staged.checklist,
        checklist_archive: staged.checklist_archive,
        file_changes: staged.file_changes,
        persistence: persistence,
        provider: staged.provider,
        provider_help: staged.provider_help,
        place: staged.place,
        recorded_folder: staged.recorded_folder,
        working_folder: staged.working_folder,
        stored_working_folder: staged.stored_working_folder,
        tool_worktree: staged.tool_worktree,
        credential_readiness: staged.credential_readiness,
        credentials_configured: staged.credentials_configured,
        model_selection: staged.model_selection,
        unresolved_route: staged.unresolved_route,
        turn_execution: execution,
        tool_authority: %{
          current.tool_authority
          | revision: make_ref(),
            invocations: %{},
            persistence_failure: nil
        },
        live_request_id: nil,
        stopped_request_id: nil,
        settled_usage_request_ids: MapSet.new(),
        last_turn_origin: nil,
        round_retry_origin: nil,
        round_recovery: nil,
        pending_error_recovery: nil,
        send_error_recovery: nil,
        queued_model_selection: nil,
        route_rollback_failure: nil,
        reply_facts: nil,
        created_at: staged.created_at
    }

    loaded = install_job_ledger(loaded, staged.job_ledger)
    loaded = invalidate_connection(loaded, :conversation)
    loaded = retain_resolution_problem(loaded, staged.connection.resolver_problem)
    loaded = settle_loaded_provider(loaded, state.provider)
    loaded = say_read_only(loaded)
    cleanup_replaced_scratch_folders(state, loaded)
    finish_loaded_session_restore(loaded)
  end

  # A restored route that did not resolve has no provider to attach. The previous session's
  # provider must not keep serving the restored conversation, so it stops; its retry timer and
  # lease go with it. No attachment effects (onboarding notice, SessionStart hook, manager
  # notification) run, because no provider started.
  @spec settle_loaded_provider(state(), ProviderLifecycle.t()) :: state()
  defp settle_loaded_provider(%{unresolved_route: {_stored, _intent, _id}} = state, previous) do
    if ProviderLifecycle.pid(previous) != ProviderLifecycle.pid(state.provider),
      do: stop_detached_or_running_provider(previous)

    stop_provider_lifecycle(state)
  end

  defp settle_loaded_provider(state, previous),
    do: finish_loaded_provider_attachment(state, previous)

  @spec finish_loaded_provider_attachment(state(), ProviderLifecycle.t()) :: state()
  defp finish_loaded_provider_attachment(state, previous) do
    if ProviderLifecycle.phase(previous) in [:running, :stopping] do
      if ProviderLifecycle.pid(state.provider) != ProviderLifecycle.pid(previous) do
        stop_detached_or_running_provider(previous)
        finish_provider_attachment(state)
      else
        state
      end
    else
      {:reset, _lifecycle, retry_timer} = ProviderLifecycle.reset_retry(previous)
      cancel_provider_timer(retry_timer)
      finish_provider_attachment(state)
    end
  end

  @spec finish_loaded_session_restore(state()) :: {:ok, state()}
  defp finish_loaded_session_restore(state) do
    ModelDiscovery.selection_changed(self(), state.model_selection)
    state = publish_connection(state)
    broadcast(state, {:status_changed, :idle})
    broadcast(state, :messages_changed)

    # A restored ledger can owe notices, for example for jobs that a restart interrupted.
    {:ok, state |> publish_checklist() |> wake_for_job_notices()}
  end

  @spec prepare_loaded_checkpoint_reconciliation(state()) ::
          {:ok, state(), boolean()} | {:error, {:checkpoint_reconciliation_failed, term()}}
  defp prepare_loaded_checkpoint_reconciliation(
         %{continuation: %Continuation{tool_checkpoint: nil, active_request: nil}} = state
       ) do
    {reconciled, changed?} = reconcile_non_checkpointed_running_tools(state)
    persist? = changed? and Persistence.enabled?(state.persistence)
    {:ok, reconciled, persist?}
  end

  defp prepare_loaded_checkpoint_reconciliation(
         %{continuation: %Continuation{tool_checkpoint: nil}} = state
       ) do
    interrupted = interrupted_continuation(state)

    {candidate, _changed?} =
      state
      |> Map.put(:continuation, interrupted)
      |> Map.update!(:transcript, &Transcript.advance_next_id(&1, interrupted.next_boundary_id))
      |> append_system_message(
        "Recovered an interrupted provider request. Its exact user prompt is preserved for the next continuation.",
        :error
      )
      |> reconcile_non_checkpointed_running_tools()

    {:ok, candidate, true}
  end

  defp prepare_loaded_checkpoint_reconciliation(state) do
    case reconciliation_outputs(state) do
      {:ok, outputs} ->
        {candidate, _entry_exists?} =
          build_reconciled_checkpoint_candidate(state, outputs, :aborted, fn
            indeterminate_count, not_executed_count ->
              message =
                "Recovered an interrupted provider tool-call group without replaying any call. " <>
                  "#{indeterminate_count} admitted call(s) now have an explicit indeterminate result; " <>
                  "#{not_executed_count} unadmitted call(s) are marked not executed. " <>
                  "The exact provider continuation was preserved for the next request."

              {message, if(indeterminate_count == 0, do: :info, else: :error)}
          end)

        {:ok, candidate, true}

      {:error, reason} ->
        {:error, {:checkpoint_reconciliation_failed, reason}}
    end
  end

  @spec commit_loaded_checkpoint_snapshot(state(), state()) ::
          {:ok, state()}
          | {:error, {:snapshot_commit_uncertain, term()}, state()}
          | {:error, term()}
  defp commit_loaded_checkpoint_snapshot(state, candidate) do
    if Persistence.enabled?(state.persistence) do
      candidate = %{
        candidate
        | continuation: Continuation.mark_durable(candidate.continuation)
      }

      case save_to_disk(candidate) do
        :ok ->
          {:ok, candidate}

        {:error, {:snapshot_commit_uncertain, _reason} = uncertain} ->
          {:error, uncertain, candidate}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :session_persistence_disabled}
    end
  end

  @spec prepare_reconciliation_warning(state(), boolean()) :: {:ok, state()} | {:error, term()}
  defp prepare_reconciliation_warning(state, true), do: {:ok, state}

  defp prepare_reconciliation_warning(state, false) do
    case EventLog.open_read_connection() do
      {:ok, db} ->
        try do
          case interruption_events(db, state.session_id) do
            {:ok, events} ->
              interrupted =
                Enum.filter(
                  events,
                  &(&1.event_type in [:tool_call_interrupted, :approval_interrupted])
                )

              case interrupted do
                [] ->
                  {:ok, state}

                _events ->
                  message =
                    "Earlier admitted work was interrupted. Its outcome is treated as indeterminate and Minga will not rerun it automatically."

                  {:ok, append_system_message(state, message, :error)}
              end

            {:error, reason} ->
              {:error, {:event_log_reconciliation_failed, reason}}
          end
        after
          MingaAgent.EventLog.Store.close(db)
        end

      {:error, :database_not_found} ->
        {:ok, state}

      {:error, reason} ->
        {:error, {:event_log_reconciliation_failed, reason}}
    end
  rescue
    _error -> {:error, :event_log_reconciliation_failed}
  end

  @spec apply_loaded_model_to_provider(state(), ModelSelection.t() | nil) ::
          {:ok, state()} | {:error, term()}
  defp apply_loaded_model_to_provider(%{provider: provider} = state, _current_selection)
       when ProviderLifecycle.is_detached(provider) do
    start_loaded_provider(state)
  end

  defp apply_loaded_model_to_provider(
         %{working_folder: {:scratch, _dir} = scratch} = state,
         current_selection
       ) do
    if provider_working_folder(state) == scratch,
      do: apply_loaded_model_in_place(state, current_selection),
      else: start_loaded_provider(state)
  end

  defp apply_loaded_model_to_provider(state, current_selection),
    do: apply_loaded_model_in_place(state, current_selection)

  @spec apply_loaded_model_in_place(state(), ModelSelection.t() | nil) ::
          {:ok, state()} | {:error, term()}
  defp apply_loaded_model_in_place(state, current_selection) do
    argument = provider_model_argument(state)

    case dispatch_optional(state.provider.module, :set_model, [
           ProviderLifecycle.pid(state.provider),
           argument
         ]) do
      :ok ->
        {:ok, state}

      {:error, :not_supported}
      when is_registered_external_provider(state.provider) or
             (current_selection != nil and current_selection == state.model_selection) ->
        {:ok, state}

      {:error, reason} ->
        {:error, reason}

      result ->
        {:error, {:unexpected_model_restore_result, result}}
    end
  catch
    :exit, reason -> {:error, {:provider_unavailable, reason}}
  end

  @spec start_loaded_provider(state()) :: {:ok, state()} | {:error, term()}
  defp start_loaded_provider(state) do
    lifecycle = state.provider

    if provider_startable?(lifecycle.module, lifecycle.opts, lifecycle.model_name) do
      # Start a fresh stopped candidate so a rejected load/switch preserves the caller's timer until commit.
      fresh =
        ProviderLifecycle.new(
          module: lifecycle.module,
          id: lifecycle.id,
          source: lifecycle.source,
          registered_external?: lifecycle.registered_external?,
          provider_opts: lifecycle.opts,
          capabilities: lifecycle.capabilities,
          model_name: lifecycle.model_name,
          model_label: lifecycle.model_label,
          thinking_levels: lifecycle.thinking_levels,
          provider_name: lifecycle.provider_name,
          restart: Map.to_list(lifecycle.restart_policy)
        )

      {:start, started_lifecycle} =
        ProviderLifecycle.start(%{
          fresh
          | queued_thinking_level: lifecycle.queued_thinking_level
        })

      candidate = %{state | provider: started_lifecycle}

      case start_provider(candidate) do
        {:ok, pid, started} ->
          {:ok, attach_provider_process(started, pid)}

        {:error, reason, failed} ->
          {:failed, lifecycle, lease} = ProviderLifecycle.failure(failed.provider, reason)
          release_provider_lease(lease)
          _failed = %{failed | provider: lifecycle}
          {:error, reason}
      end
    else
      {:error, :provider_not_startable}
    end
  end

  @spec rollback_loaded_provider_model(
          state(),
          ModelSelection.t() | nil,
          ProviderLifecycle.t()
        ) :: :ok | {:error, term()}
  defp rollback_loaded_provider_model(state, _current_selection, previous_provider)
       when ProviderLifecycle.is_detached(previous_provider) do
    _stopped = stop_provider_lifecycle(state)
    :ok
  end

  defp rollback_loaded_provider_model(state, current_selection, previous_provider) do
    pid = ProviderLifecycle.pid(state.provider)

    if is_pid(pid) and pid != ProviderLifecycle.pid(previous_provider) do
      _stopped = stop_provider_lifecycle(state)
      :ok
    else
      rollback_existing_provider_model(state, current_selection, previous_provider)
    end
  end

  @spec rollback_existing_provider_model(state(), ModelSelection.t() | nil, ProviderLifecycle.t()) ::
          :ok | {:error, term()}
  defp rollback_existing_provider_model(state, current_selection, previous_provider)
       when current_selection == state.model_selection and
              state.provider.model_name == previous_provider.model_name,
       do: :ok

  defp rollback_existing_provider_model(state, current_selection, previous_provider) do
    argument =
      if state.provider.module == MingaAgent.Providers.Native,
        do: current_selection,
        else: previous_provider.model_name

    case dispatch_optional(state.provider.module, :set_model, [
           ProviderLifecycle.pid(state.provider),
           argument
         ]) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
      result -> {:error, {:unexpected_model_rollback_result, result}}
    end
  catch
    :exit, reason -> {:error, {:provider_unavailable, reason}}
  end

  @spec provider_model_argument(state()) :: ModelSelection.t() | String.t() | nil
  defp provider_model_argument(%{
         provider: %{module: MingaAgent.Providers.Native},
         model_selection: selection
       }),
       do: selection

  defp provider_model_argument(state), do: state.provider.model_name

  @spec persist_current_before_replacement(state(), String.t()) :: :ok | {:error, term()}
  defp persist_current_before_replacement(%{session_id: target_id}, target_id), do: :ok

  defp persist_current_before_replacement(state, _target_id) do
    if save_blocked_checkpoint?(state),
      do: :ok,
      else: state |> durable_save_candidate() |> save_to_disk()
  end

  @spec parse_datetime(String.t() | nil) :: DateTime.t() | nil
  defp parse_datetime(nil), do: nil

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  @spec reconcile_non_checkpointed_running_tools(state()) :: {state(), boolean()}
  defp reconcile_non_checkpointed_running_tools(state) do
    has_running? =
      Enum.any?(
        Transcript.messages(state.transcript),
        &match?({:tool_call, %ToolCall{status: :running}}, &1)
      )

    if has_running? do
      transcript =
        Transcript.transform_messages(state.transcript, fn
          {:tool_call, %ToolCall{status: :running} = tool} ->
            {:tool_call, ToolCall.error(tool, indeterminate_tool_text(tool.result), tool.output)}

          message ->
            message
        end)

      {%{state | transcript: transcript, interrupted_on_restore?: true}, true}
    else
      {state, false}
    end
  end

  @spec increment_completed_turns(non_neg_integer() | nil) :: non_neg_integer() | nil
  defp increment_completed_turns(count) when is_integer(count) and count >= 0, do: count + 1
  defp increment_completed_turns(nil), do: nil

  @spec default_title_from_messages([Message.t()]) :: String.t() | nil
  defp default_title_from_messages(messages) do
    SessionMetadata.default_title_from_prompts(user_prompts(messages)) ||
      readable_title(first_assistant_text(messages))
  end

  @spec user_prompts([Message.t()]) :: [String.t()]
  defp user_prompts(messages) do
    Enum.flat_map(messages, fn
      {:user, text} when is_binary(text) -> [text]
      {:user, text, _attachments} when is_binary(text) -> [text]
      {:user, text, _attachments, :sent_now} when is_binary(text) -> [text]
      _ -> []
    end)
  end

  @spec readable_title(String.t() | nil) :: String.t() | nil
  defp readable_title(text), do: SessionMetadata.default_title(text)

  @spec first_assistant_text([Message.t()]) :: String.t() | nil
  defp first_assistant_text(messages) do
    Enum.find_value(messages, fn
      {:assistant, text} when is_binary(text) and text != "" -> text
      _ -> nil
    end)
  end

  @spec generate_session_id() :: String.t()
  @spec first_user_prompt([Message.t()]) :: String.t() | nil
  defp first_user_prompt(messages) do
    Enum.find_value(messages, fn
      {:user, text} when is_binary(text) -> text
      {:user, text, _attachments} when is_binary(text) -> text
      _ -> nil
    end)
  end

  @spec legacy_import_id(String.t()) :: String.t()
  defp legacy_import_id(source_id) do
    suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    "#{source_id}-portable-#{suffix}"
  end

  defp generate_session_id do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)

    [a, b, c, d, e]
    |> Enum.map_join("-", &Integer.to_string(&1, 16))
    |> String.downcase()
  end

  @spec log_turn_usage(map(), state()) :: :ok
  defp log_turn_usage(usage, state) do
    i = Map.get(usage, :input, 0)
    o = Map.get(usage, :output, 0)
    cr = Map.get(usage, :cache_read, 0)
    cw = Map.get(usage, :cache_write, 0)
    cost = Map.get(usage, :cost, 0.0)

    provider = titleize(state.provider.provider_name)

    model =
      state.provider.model_name |> AgentConfig.strip_provider_prefix() |> titleize()

    cache_part =
      if cr > 0 or cw > 0 do
        " cache:#{format_k(cr)}/#{format_k(cw)}"
      else
        ""
      end

    Minga.Events.broadcast(:log_message, %Minga.Events.LogMessageEvent{
      text:
        "[Agent] #{provider}/#{model} turn: in:#{format_k(i)} out:#{format_k(o)}#{cache_part} cost:$#{Float.round(cost, 4)}",
      level: :info
    })
  end

  @spec format_k(number()) :: String.t()
  defp format_k(n) when n >= 1000, do: "#{Float.round(n / 1000, 1)}k"
  defp format_k(n), do: "#{n}"

  @spec titleize(String.t()) :: String.t()
  defp titleize(str) do
    str
    |> String.split(~r/[-_\s]+/)
    |> Enum.map_join(" ", fn word ->
      {first, rest} = String.split_at(word, 1)
      String.upcase(first) <> rest
    end)
  end

  @impl GenServer
  @spec format_status(map()) :: map()
  def format_status(%{message: {:"$gen_call", _from, inner}} = status) do
    status |> Map.replace(:message, inner) |> format_status()
  end

  def format_status(%{message: {:"$gen_cast", inner}} = status) do
    status |> Map.replace(:message, inner) |> format_status()
  end

  def format_status(%{message: {operation, _, _, _}} = status)
      when operation in [:start_attached_task, :admit_attached_task] do
    status
    |> redact_status_state()
    |> Map.replace(:message, operation)
    |> Map.replace(:reason, :redacted)
  end

  def format_status(%{message: {:composer_send, {:first_task, _, _, _}, _, _}} = status) do
    status
    |> redact_status_state()
    |> Map.replace(:message, :admit_attached_task)
    |> Map.replace(:reason, :redacted)
  end

  def format_status(%{message: {:composer_send, intent, content, _}} = status)
      when is_list(content) or (is_tuple(intent) and elem(intent, 0) == :recalled) do
    status
    |> redact_status_state()
    |> Map.replace(:message, :composer_send)
    |> Map.replace(:reason, :redacted)
  end

  def format_status(status) do
    status = redact_status_state(status)

    case status do
      %{message: {:commit_gateway_token, _, _, _, _, _}} ->
        status |> Map.replace(:message, :commit_gateway_token) |> Map.replace(:reason, :redacted)

      %{message: {operation, _, _, _, _}}
      when operation in [:submit_queued_draft, :queue_recalled] ->
        status |> Map.replace(:message, operation) |> Map.replace(:reason, :redacted)

      %{message: {:composer_draft, _, _, _, {:queue, _, _, _, _}}} ->
        status |> Map.replace(:message, :submit_queued_draft) |> Map.replace(:reason, :redacted)

      %{message: {:composer_draft, _, _, _, {op, _, _, _}}}
      when op in [:attach_images, :attach_text, :attach_texts] ->
        status |> Map.replace(:message, op) |> Map.replace(:reason, :redacted)

      %{message: {:confirm_queue_receipt, _, _, _}} ->
        status |> Map.replace(:message, :confirm_queue_receipt) |> Map.replace(:reason, :redacted)

      %{message: {:composer_draft, _, _, _, {:recall, _, _, _}}} ->
        status |> Map.replace(:message, :recall_queued_draft) |> Map.replace(:reason, :redacted)

      %{message: {:composer_draft, _, _, _, {:recall_one, _, _, _}}} ->
        status |> Map.replace(:message, :recall_queued_draft) |> Map.replace(:reason, :redacted)

      %{message: {:change_queued_input, _, _, _}} ->
        status |> Map.replace(:message, :change_queued_input) |> Map.replace(:reason, :redacted)

      %{message: {:place_queued_input, _, _, _}} ->
        status |> Map.replace(:message, :place_queued_input) |> Map.replace(:reason, :redacted)

      %{message: {operation, _, _, _}}
      when operation in [:remote_composer, :recall_volatile_as, :ack_volatile_recall_as] ->
        status |> Map.replace(:message, operation) |> Map.replace(:reason, :redacted)

      _other ->
        status
    end
  end

  @spec redact_status_state(map()) :: map()
  defp redact_status_state(status) do
    status
    |> Map.replace(:state, :redacted)
    |> Map.replace(:log, :redacted)
    |> Map.replace(:queue, :redacted)
  end

  @impl GenServer
  @spec terminate(term(), state()) :: :ok
  def terminate(reason, state) do
    CancellationGate.retire_session(self())
    retire_edit_cursors(state)

    record_critical_event(state, :session_stopped, %{
      reason: inspect(reason),
      status: TurnExecution.status(state.turn_execution)
    })

    dispatch_session_end(state, reason)
    state = cancel_save_timer(state)
    state = cancel_external_tool_grace_timer(state)
    state = %{state | children: Children.teardown(state.children)}
    reap_job_owner(state.job_owner)
    retire_connection_dependencies(state.connection, :cancel)
    state = interrupt_question(state)
    state = release_subscriber_lifecycle(state)
    _stopped_state = stop_provider_lifecycle(state)
    cleanup_scratch_folders(state)

    case reason do
      :normal ->
        :ok

      :shutdown ->
        :ok

      {:shutdown, :conversation_deleted} ->
        _ = SessionStore.delete_artifacts(state.session_id, artifact_store_opts(state))
        :ok

      {:shutdown, _} ->
        :ok

      _ ->
        Minga.Log.error(
          :agent,
          "[Agent.Session] crashed: #{inspect(reason, pretty: true, limit: 1000)}"
        )
    end
  end

  @spec cleanup_scratch_folders(state()) :: :ok
  defp cleanup_scratch_folders(state) do
    state
    |> scratch_folders()
    |> Enum.each(&cleanup_unused_scratch_folder(state, &1))

    :ok
  end

  @spec cleanup_replaced_scratch_folders(state(), state()) :: :ok
  defp cleanup_replaced_scratch_folders(previous, loaded) do
    kept = MapSet.new(scratch_folders(loaded))

    previous
    |> scratch_folders()
    |> Enum.reject(&MapSet.member?(kept, &1))
    |> Enum.each(&cleanup_unused_scratch_folder(loaded, &1))

    :ok
  end

  @spec scratch_folders(state()) :: [MingaAgent.WorkingFolder.t()]
  defp scratch_folders(state) do
    [
      state.place,
      state.working_folder,
      Keyword.get(state.provider.opts, :working_folder)
    ]
    |> Enum.filter(&match?({:scratch, dir} when is_binary(dir), &1))
    |> Enum.uniq()
  end

  @spec cleanup_unused_scratch_folder(state(), MingaAgent.WorkingFolder.t()) :: :ok
  defp cleanup_unused_scratch_folder(state, {:scratch, dir} = scratch) do
    case SessionStore.scratch_cleanup_status(dir, state.session_store_dir) do
      {:ok, :unused} -> _ = MingaAgent.WorkingFolder.cleanup_if_empty(scratch)
      {:ok, :resumable} -> :ok
      {:error, _reason} -> :ok
    end

    :ok
  end

  @spec ensure_movable_folder(MingaAgent.WorkingFolder.t() | nil) :: :ok | {:error, :read_only}
  defp ensure_movable_folder(folder) do
    if MingaAgent.WorkingFolder.read_only?(folder), do: {:error, :read_only}, else: :ok
  end

  @spec current_move_fence(state()) ::
          {:ok, move_fence()} | {:error, :session_busy | :read_only | :no_session}
  defp current_move_fence(state) do
    folder = state.working_folder || Keyword.get(state.provider.opts, :working_folder)

    with :ok <- ensure_session_idle_for_move(state),
         :ok <- ensure_prefix_transition_idle(state),
         :ok <- ensure_movable_folder(folder) do
      if is_nil(folder),
        do: {:error, :no_session},
        else: {:ok, {folder, move_revision_token(state)}}
    end
  end

  @spec move_revision_token(state()) :: term()
  defp move_revision_token(state) do
    {
      state.session_id,
      state.transcript.generation,
      state.transcript.revision,
      state.transcript.next_id,
      state.continuation.revision,
      length(state.file_changes),
      state.stopped_request_id,
      TurnExecution.mode(state.turn_execution)
    }
  end

  @max_move_commit_receipts 64
  @max_pending_volatile_recalls 64

  @spec change_working_folder_workflow(
          state(),
          MingaAgent.WorkingFolder.t(),
          move_fence() | nil,
          integer() | nil,
          (-> :ok | {:error, term()}) | nil,
          {boolean(), term()},
          keyword()
        ) ::
          {:reply,
           :ok
           | {:ok, move_commit_receipt()}
           | {:error,
              :session_busy
              | :read_only
              | :invalid_folder
              | :move_target_changed
              | :session_changed
              | :source_folder_changed
              | :stale_move
              | :move_timed_out
              | term()}, state()}
  defp change_working_folder_workflow(
         state,
         new_folder,
         expected_fence,
         deadline_ms,
         before_commit,
         {receipt?, commit_token} = receipt_spec,
         binding_opts
       ) do
    with :ok <- ensure_move_deadline(deadline_ms),
         :ok <- verify_origin_session_and_source(state, binding_opts),
         :ok <- ensure_session_idle_for_move(state),
         :ok <- ensure_prefix_transition_idle(state),
         :ok <- ensure_movable_folder(state.working_folder),
         :ok <- ensure_matching_move_fence(state, expected_fence),
         :ok <- ensure_valid_move_destination(new_folder),
         :ok <- validate_move_binding_for_change(new_folder, binding_opts),
         :ok <- run_before_commit(before_commit) do
      current_folder = state.working_folder || Keyword.get(state.provider.opts, :working_folder)

      if WorkingFolder.same_place?(current_folder, new_folder) do
        receipt = {:unchanged, state.move_commit_seq}
        updated = record_move_commit_receipt(state, commit_token, receipt)
        {:reply, unchanged_move_reply(receipt, receipt?), updated}
      else
        perform_working_folder_change(
          state,
          new_folder,
          deadline_ms,
          before_commit,
          receipt_spec,
          binding_opts
        )
      end
    else
      {:error, :move_target_changed} ->
        {:reply, {:error, :move_target_changed}, append_stale_move_notice(state)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec verify_origin_session_and_source(state(), keyword()) ::
          :ok | {:error, :session_changed | :source_folder_changed}
  defp verify_origin_session_and_source(state, opts) do
    with :ok <-
           verify_expected_session_id(
             state.session_id,
             Keyword.fetch(opts, :expected_session_id)
           ) do
      current_source =
        state.working_folder || Keyword.get(state.provider.opts, :working_folder)

      verify_expected_source(current_source, Keyword.fetch(opts, :expected_source))
    end
  end

  @spec verify_expected_session_id(String.t(), {:ok, String.t()} | :error) ::
          :ok | {:error, :session_changed}
  defp verify_expected_session_id(_current, :error), do: :ok
  defp verify_expected_session_id(current, {:ok, current}), do: :ok
  defp verify_expected_session_id(_current, {:ok, _other}), do: {:error, :session_changed}

  @spec verify_expected_source(MingaAgent.WorkingFolder.t() | nil, {:ok, term()} | :error) ::
          :ok | {:error, :source_folder_changed}
  defp verify_expected_source(_current, :error), do: :ok
  defp verify_expected_source(current, {:ok, current}), do: :ok
  defp verify_expected_source(_current, {:ok, _other}), do: {:error, :source_folder_changed}

  @spec append_stale_move_notice(state()) :: state()
  defp append_stale_move_notice(state) do
    state
    |> append_system_message(
      "Not moved: the approved destination or its creation status changed before execution. Ask to move again to approve the current destination.",
      :info
    )
    |> notify_messages_changed()
  end

  @spec validate_move_binding_for_change(MingaAgent.WorkingFolder.t(), keyword()) ::
          :ok | {:error, :move_target_changed}
  defp validate_move_binding_for_change(new_folder, opts) do
    case Keyword.fetch(opts, :move_binding) do
      :error ->
        :ok

      {:ok, %MoveBinding{} = binding} ->
        MoveBinding.validate_for_folder_change(
          binding,
          new_folder,
          Keyword.get(opts, :created_identity)
        )

      {:ok, _invalid} ->
        {:error, :move_target_changed}
    end
  end

  @spec pin_validated_move_launch(MingaAgent.WorkingFolder.t(), keyword()) ::
          {:ok, MingaAgent.WorkingFolder.launch_selection()}
          | {:error, :move_target_changed}
  defp pin_validated_move_launch(new_folder, opts) do
    launch = MingaAgent.WorkingFolder.pin_launch(new_folder)

    with :ok <- validate_pinned_launch_identity(launch, opts) do
      {:ok, launch}
    end
  end

  @spec validate_pinned_launch_identity(
          MingaAgent.WorkingFolder.launch_selection(),
          keyword()
        ) :: :ok | {:error, :move_target_changed}
  defp validate_pinned_launch_identity(launch, opts) do
    case Keyword.get(opts, :move_binding) do
      nil ->
        :ok

      %MoveBinding{create?: true} ->
        expected = Keyword.get(opts, :created_identity)
        if match?({_, {:ok, _, ^expected}}, launch), do: :ok, else: {:error, :move_target_changed}

      %MoveBinding{create?: false, identity: expected} ->
        if match?({_, {:ok, _, ^expected}}, launch), do: :ok, else: {:error, :move_target_changed}
    end
  end

  @spec unchanged_move_reply(move_commit_receipt(), boolean()) ::
          :ok | {:ok, move_commit_receipt()}
  defp unchanged_move_reply(receipt, true), do: {:ok, receipt}
  defp unchanged_move_reply(_receipt, false), do: :ok

  @spec run_before_commit((-> :ok | {:error, term()}) | nil) :: :ok | {:error, term()}
  defp run_before_commit(nil), do: :ok

  defp run_before_commit(before_commit) when is_function(before_commit, 0) do
    case before_commit.() do
      :ok -> :ok
      {:error, _reason} = error -> error
      other -> {:error, {:before_commit_failed, other}}
    end
  rescue
    exception -> {:error, {:before_commit_failed, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {:before_commit_failed, {kind, reason}}}
  end

  @spec ensure_move_deadline(integer() | nil) :: :ok | {:error, :move_timed_out}
  defp ensure_move_deadline(nil), do: :ok

  defp ensure_move_deadline(deadline_ms) do
    if System.monotonic_time(:millisecond) <= deadline_ms,
      do: :ok,
      else: {:error, :move_timed_out}
  end

  @spec ensure_matching_move_fence(state(), move_fence() | nil) :: :ok | {:error, :stale_move}
  defp ensure_matching_move_fence(_state, nil), do: :ok

  defp ensure_matching_move_fence(state, expected_fence) do
    folder = state.working_folder || Keyword.get(state.provider.opts, :working_folder)

    if {folder, move_revision_token(state)} == expected_fence,
      do: :ok,
      else: {:error, :stale_move}
  end

  @spec ensure_session_idle_for_move(state()) :: :ok | {:error, :session_busy}
  defp ensure_session_idle_for_move(state) do
    if TurnExecution.active?(state.turn_execution) or not is_nil(state.admission) or
         not is_nil(state.compaction),
       do: {:error, :session_busy},
       else: :ok
  end

  @spec ensure_valid_move_destination(MingaAgent.WorkingFolder.t()) ::
          :ok | {:error, :invalid_folder}
  defp ensure_valid_move_destination(folder) do
    if MingaAgent.WorkingFolder.available?(folder), do: :ok, else: {:error, :invalid_folder}
  end

  @spec perform_working_folder_change(
          state(),
          MingaAgent.WorkingFolder.t(),
          integer() | nil,
          (-> :ok | {:error, term()}) | nil,
          {boolean(), term()},
          keyword()
        ) :: {:reply, :ok | {:ok, move_commit_receipt()} | {:error, term()}, state()}
  defp perform_working_folder_change(
         state,
         new_folder,
         deadline_ms,
         before_commit,
         receipt_spec,
         binding_opts
       ) do
    case destination_identity(new_folder) do
      :error ->
        {:reply, {:error, :invalid_folder}, state}

      dest_identity ->
        do_perform_working_folder_change(
          state,
          new_folder,
          {deadline_ms, before_commit, dest_identity, receipt_spec},
          binding_opts
        )
    end
  end

  @spec do_perform_working_folder_change(
          state(),
          MingaAgent.WorkingFolder.t(),
          {integer() | nil, (-> :ok | {:error, term()}) | nil,
           {:ok, String.t(), Minga.Core.FileIdentity.t()} | nil, {boolean(), term()}},
          keyword()
        ) :: {:reply, :ok | {:ok, move_commit_receipt()} | {:error, term()}, state()}
  defp do_perform_working_folder_change(
         state,
         new_folder,
         commit_guard,
         binding_opts
       ) do
    previous_provider_running? = is_pid(ProviderLifecycle.pid(state.provider))
    new_root = MingaAgent.WorkingFolder.root(new_folder)

    with {:ok, launch} <- pin_validated_move_launch(new_folder, binding_opts),
         {:ok, updated_opts} <-
           rebind_provider_folder_opts(
             state.provider.opts,
             new_folder,
             new_root,
             launch,
             binding_opts
           ) do
      stopped = stop_provider_lifecycle(state)

      replaced =
        ProviderLifecycle.replace(
          stopped.provider,
          stopped.provider.model_name,
          stopped.provider.provider_name,
          updated_opts
        )

      updated = %{
        stopped
        | provider: replaced,
          place: new_folder,
          working_folder: new_folder,
          recorded_folder: :here,
          stored_working_folder: MingaAgent.WorkingFolder.stored(new_folder),
          tool_worktree: nil,
          workdir: new_root
      }

      start_rebound_provider(
        state,
        updated,
        previous_provider_running?,
        new_folder,
        new_root,
        commit_guard,
        binding_opts
      )
    else
      {:error, :move_target_changed} ->
        {:reply, {:error, :move_target_changed}, append_stale_move_notice(state)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec start_rebound_provider(
          state(),
          state(),
          boolean(),
          MingaAgent.WorkingFolder.t(),
          String.t(),
          {integer() | nil, (-> :ok | {:error, term()}) | nil,
           {:ok, String.t(), Minga.Core.FileIdentity.t()} | nil, {boolean(), term()}},
          keyword()
        ) :: {:reply, :ok | {:ok, move_commit_receipt()} | {:error, term()}, state()}
  defp start_rebound_provider(
         previous,
         updated,
         previous_running?,
         new_folder,
         new_root,
         commit_guard,
         binding_opts
       ) do
    with :ok <- validate_move_binding_for_change(new_folder, binding_opts),
         {restarted, :ok} <- maybe_start_provider_result(updated) do
      commit_working_folder_change(
        previous,
        restarted,
        previous_running?,
        new_folder,
        new_root,
        commit_guard,
        binding_opts
      )
    else
      {:error, :move_target_changed} ->
        restored = rollback_working_folder_change(updated, previous, previous_running?)
        {:reply, {:error, :move_target_changed}, append_stale_move_notice(restored)}

      {failed, {:error, reason}} ->
        restored = rollback_working_folder_change(failed, previous, previous_running?)

        if ProviderLifecycle.failure_reason(failed.provider) == :launch_folder_changed and
             Keyword.has_key?(binding_opts, :move_binding) do
          {:reply, {:error, :move_target_changed}, append_stale_move_notice(restored)}
        else
          {:reply, {:error, reason}, restored}
        end
    end
  end

  @typep working_folder_prefix_transition ::
           {:applied | :unchanged, working_folder_prefix_preview()}

  @spec refresh_working_folder_prefix_workflow(state(), MingaAgent.WorkingFolder.t()) ::
          {:reply, :ok | {:error, term()}, state()}
  defp refresh_working_folder_prefix_workflow(state, expected_folder) do
    if WorkingFolder.same_place?(state.working_folder, expected_folder) do
      with :ok <- ensure_session_idle_for_move(state),
           {:ok, transitioned, status, preview_commit} <-
             prepare_working_folder_prefix(state, :refresh) do
        apply_refreshed_working_folder_prefix(state, transitioned, status, preview_commit)
      else
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    else
      {:reply, :ok, state}
    end
  end

  @spec apply_refreshed_working_folder_prefix(
          state(),
          state(),
          :applied | :unchanged,
          working_folder_prefix_preview()
        ) :: {:reply, :ok | {:error, term()}, state()}
  defp apply_refreshed_working_folder_prefix(_previous, transitioned, :unchanged, preview_commit) do
    {:reply, :ok, commit_working_folder_prefix(transitioned, :unchanged, preview_commit)}
  end

  defp apply_refreshed_working_folder_prefix(previous, transitioned, :applied, preview_commit) do
    candidate = append_working_folder_omission_notice(transitioned, :applied, preview_commit)

    case persist_session_transition(candidate) do
      {:ok, persisted} ->
        final =
          persisted
          |> commit_working_folder_prefix(:applied, preview_commit)
          |> notify_messages_changed()

        {:reply, :ok, final}

      {:error, {:snapshot_commit_uncertain, save_reason}} ->
        reconcile_uncertain_prefix_refresh_save(previous, candidate, preview_commit, save_reason)

      {:error, reason} ->
        discard_working_folder_prefix(preview_commit)
        {:reply, {:error, reason}, previous}
    end
  end

  @spec reconcile_uncertain_prefix_refresh_save(
          state(),
          state(),
          working_folder_prefix_preview(),
          term()
        ) :: {:reply, :ok | {:error, term()}, state()}
  defp reconcile_uncertain_prefix_refresh_save(previous, candidate, preview_commit, save_reason) do
    expected_selected = candidate.continuation.prefixes.selected
    previous_selected = previous.continuation.prefixes.selected

    case SessionStore.load(
           candidate.session_id,
           candidate.session_store_dir,
           artifact_store_opts(candidate)
         ) do
      {:ok, %{continuation: %{prefixes: %{selected: ^expected_selected}}}} ->
        persisted =
          if Persistence.saving?(candidate.persistence),
            do: candidate,
            else: finish_synchronous_save(durable_save_candidate(candidate))

        final =
          persisted
          |> commit_working_folder_prefix(:applied, preview_commit)
          |> notify_messages_changed()

        {:reply, :ok, final}

      {:ok, %{continuation: %{prefixes: %{selected: ^previous_selected}}}} ->
        discard_working_folder_prefix(preview_commit)
        {:reply, {:error, {:snapshot_commit_reverted, save_reason}}, previous}

      _unreadable_or_other ->
        uncertain =
          candidate
          |> commit_working_folder_prefix(:applied, preview_commit)
          |> mark_uncertain_persistence(save_reason)
          |> notify_messages_changed()

        {:reply, {:error, {:snapshot_commit_uncertain, save_reason}}, uncertain}
    end
  end

  @spec commit_working_folder_change(
          state(),
          state(),
          boolean(),
          MingaAgent.WorkingFolder.t(),
          String.t(),
          {integer() | nil, (-> :ok | {:error, term()}) | nil,
           {:ok, String.t(), Minga.Core.FileIdentity.t()} | nil, {boolean(), term()}},
          keyword()
        ) :: {:reply, :ok | {:ok, move_commit_receipt()} | {:error, term()}, state()}
  defp commit_working_folder_change(
         previous,
         restarted,
         previous_running?,
         new_folder,
         new_root,
         {deadline_ms, before_commit, dest_identity, receipt_spec},
         binding_opts
       ) do
    with :ok <- validate_move_binding_for_change(new_folder, binding_opts),
         {:ok, transitioned, status, preview_commit} <- prepare_working_folder_prefix(restarted) do
      notice = "Working folder changed to #{Minga.UserPaths.collapse_home(new_root)}."

      moved_state =
        transitioned
        |> append_working_folder_omission_notice(status, preview_commit)
        |> append_system_message(notice, :info)

      case CancellationGate.begin_task_halt(transitioned.session_id) do
        {:ok, halt} ->
          try do
            run_fenced_working_folder_commit(
              previous,
              restarted,
              moved_state,
              previous_running?,
              new_folder,
              {deadline_ms, before_commit, dest_identity, receipt_spec, binding_opts},
              {status, preview_commit},
              halt
            )
          after
            CancellationGate.end_task_halt(halt)
          end

        {:error, :busy} ->
          discard_working_folder_prefix(preview_commit)
          restored = rollback_working_folder_change(restarted, previous, previous_running?)
          {:reply, {:error, :stale_move}, restored}
      end
    else
      {:error, :move_target_changed} ->
        restored = rollback_working_folder_change(restarted, previous, previous_running?)
        {:reply, {:error, :move_target_changed}, append_stale_move_notice(restored)}

      {:error, reason} ->
        restored = rollback_working_folder_change(restarted, previous, previous_running?)
        {:reply, {:error, reason}, restored}
    end
  end

  @spec run_fenced_working_folder_commit(
          state(),
          state(),
          state(),
          boolean(),
          MingaAgent.WorkingFolder.t(),
          {integer() | nil, (-> :ok | {:error, term()}) | nil,
           {:ok, String.t(), Minga.Core.FileIdentity.t()} | nil, {boolean(), term()}, keyword()},
          working_folder_prefix_transition(),
          CancellationGate.task_halt() | nil
        ) :: {:reply, :ok | {:ok, move_commit_receipt()} | {:error, term()}, state()}
  defp run_fenced_working_folder_commit(
         previous,
         restarted,
         moved_state,
         previous_running?,
         new_folder,
         {deadline_ms, before_commit, dest_identity, receipt_spec, binding_opts},
         {status, preview_commit} = prefix_transition,
         halt
       ) do
    validate = fn ->
      with :ok <- ensure_move_deadline(deadline_ms),
           :ok <- ensure_no_pending_file_commit(halt, new_folder),
           :ok <- run_before_commit(before_commit),
           :ok <- validate_move_binding_for_change(new_folder, binding_opts),
           :ok <- ensure_destination_identity(new_folder, dest_identity),
           :ok <- ensure_no_pending_file_commit(halt, new_folder) do
        ensure_move_deadline(deadline_ms)
      end
    end

    with :ok <- validate.(),
         {:ok, persisted} <-
           persist_session_transition(moved_state, before_rename: validate) do
      persisted
      |> commit_working_folder_prefix(status, preview_commit)
      |> finish_moved_session(new_folder, receipt_spec)
    else
      {:error, {:snapshot_commit_uncertain, save_reason}} ->
        reconcile_uncertain_move_save(
          previous,
          moved_state,
          previous_running?,
          new_folder,
          save_reason,
          receipt_spec,
          prefix_transition
        )

      {:error, :move_target_changed} ->
        discard_working_folder_prefix(preview_commit)
        restored = rollback_working_folder_change(restarted, previous, previous_running?)
        {:reply, {:error, :move_target_changed}, append_stale_move_notice(restored)}

      {:error, reason} ->
        discard_working_folder_prefix(preview_commit)
        restored = rollback_working_folder_change(restarted, previous, previous_running?)
        {:reply, {:error, reason}, restored}
    end
  end

  @spec destination_identity(MingaAgent.WorkingFolder.t()) ::
          {:ok, String.t(), Minga.Core.FileIdentity.t()} | nil | :error
  defp destination_identity(folder) do
    case MingaAgent.WorkingFolder.root(folder) do
      root when is_binary(root) -> MingaAgent.WorkingFolder.directory_identity(root)
      nil -> nil
    end
  end

  @spec ensure_destination_identity(
          MingaAgent.WorkingFolder.t(),
          {:ok, String.t(), Minga.Core.FileIdentity.t()} | nil
        ) :: :ok | {:error, {:destination_changed, String.t()}}
  defp ensure_destination_identity(_folder, nil), do: :ok

  defp ensure_destination_identity(folder, {:ok, _path, _id} = expected) do
    root = MingaAgent.WorkingFolder.root(folder)

    if is_binary(root) and MingaAgent.WorkingFolder.directory_identity(root) == expected,
      do: :ok,
      else: {:error, {:destination_changed, root || ""}}
  end

  @spec ensure_no_pending_file_commit(
          CancellationGate.task_halt() | nil,
          MingaAgent.WorkingFolder.t()
        ) ::
          :ok | {:error, :stale_move}
  defp ensure_no_pending_file_commit(halt, _new_folder) do
    if CancellationGate.file_commit_pending?(halt), do: {:error, :stale_move}, else: :ok
  end

  @spec handle_set_thinking_level_request(state(), String.t()) :: {:reply, term(), state()}
  defp handle_set_thinking_level_request(state, level) do
    if blocked_effect_state?(state),
      do: {:reply, {:error, :effect_reconciliation_required}, state},
      else: apply_set_thinking_level(state, level)
  end

  @spec handle_cycle_thinking_level_request(state()) :: {:reply, term(), state()}
  defp handle_cycle_thinking_level_request(state) do
    if blocked_effect_state?(state),
      do: {:reply, {:error, :effect_reconciliation_required}, state},
      else: apply_cycle_thinking_level(state)
  end

  @spec deliver_command_event(state(), pid() | nil, term()) :: state()
  @spec deliver_direct_event(state(), pid() | nil, Event.t() | tuple()) :: state()
  defp deliver_direct_event(state, reply_to, event) when is_pid(reply_to) do
    send(reply_to, {:agent_event, self(), event})
    state
  end

  defp deliver_direct_event(state, nil, event), do: deliver_command_event(state, nil, event)

  @spec deliver_command_event(state(), pid() | nil, Event.t() | tuple()) :: state()
  defp deliver_command_event(state, reply_to, event) do
    state = broadcast(state, event)

    if SubscriberLifecycle.subscribers(state.subscriber_lifecycle) == [] and
         is_pid(reply_to) and node(reply_to) == node() do
      send(reply_to, {:agent_event, self(), event})
    end

    state
  end

  @spec finish_moved_session(state(), MingaAgent.WorkingFolder.t(), {boolean(), term()}) ::
          {:reply, :ok | {:ok, move_commit_receipt()}, state()}
  defp finish_moved_session(persisted, new_folder, {receipt?, commit_token}) do
    mark_project_destination_adopted(new_folder)
    commit_seq = persisted.move_commit_seq + 1
    receipt = {:committed, commit_seq}

    final =
      %{persisted | move_commit_seq: commit_seq}
      |> record_move_commit_receipt(commit_token, receipt)
      |> notify_messages_changed()
      |> broadcast({:working_folder_changed, persisted.session_id, new_folder})

    reply = if receipt?, do: {:ok, receipt}, else: :ok
    {:reply, reply, final}
  end

  @spec handle_volatile_queue_recall(state(), pid(), reference(), String.t(), keyword()) ::
          {:noreply, state()}
  defp handle_volatile_queue_recall(state, caller, conversation, owner, opts) do
    if state.connection.conversation == conversation and
         not Persistence.enabled?(state.persistence) do
      {{steering, follow_up}, execution} = TurnExecution.recall_queues(state.turn_execution)
      recalled = steering ++ follow_up

      reply =
        if opts == [],
          do: {:volatile_queue_recalled, self(), conversation, owner, recalled},
          else: {:volatile_queue_recalled, self(), conversation, owner, recalled, opts}

      send(caller, reply)
      {:noreply, broadcast(%{state | turn_execution: execution}, :queues_recalled)}
    else
      {:noreply, state}
    end
  end

  @spec do_recall_volatile_as(state(), {pid(), binary()}, reference(), reference()) ::
          {:reply, {:ok, reference(), [TurnExecution.content()]}, state()}
  defp do_recall_volatile_as(state, authority, conversation, recall_ref) do
    with nil <- Map.get(state.pending_volatile_recalls, recall_ref),
         nil <- Map.get(state.settled_volatile_recalls, recall_ref) do
      recall_fresh_volatile_queues(
        state,
        volatile_recall_owner(authority),
        conversation,
        recall_ref
      )
    else
      {^conversation, _owner, entries} ->
        {:reply, {:ok, recall_ref, entries}, state}

      ^conversation ->
        {:reply, {:ok, recall_ref, []}, state}

      _other_conversation ->
        {:reply, {:error, :stale_target}, state}
    end
  end

  @spec recall_fresh_volatile_queues(state(), {pid(), binary()}, reference(), reference()) ::
          {:reply, {:ok, reference(), [TurnExecution.content()]}, state()}
  defp recall_fresh_volatile_queues(state, owner, conversation, recall_ref) do
    {orphaned, state} = claim_unacked_volatile_recalls(state, conversation, owner)
    {{steering, follow_up}, execution} = TurnExecution.recall_queues(state.turn_execution)
    fresh = steering ++ follow_up
    combined = orphaned ++ fresh
    state = %{state | turn_execution: execution}

    if combined == [] do
      {:reply, {:ok, recall_ref, []},
       record_settled_volatile_recall(state, recall_ref, conversation)}
    else
      state = record_pending_volatile_recall(state, recall_ref, conversation, owner, combined)
      next = if fresh != [], do: broadcast(state, :queues_recalled), else: state
      {:reply, {:ok, recall_ref, combined}, next}
    end
  end

  @spec claim_unacked_volatile_recalls(state(), reference(), {pid(), binary()}) ::
          {[TurnExecution.content()], state()}
  defp claim_unacked_volatile_recalls(state, conversation, owner) do
    state.pending_volatile_recall_order
    |> Enum.reverse()
    |> Enum.reduce({[], state}, fn old_ref, {acc, acc_state} ->
      case Map.get(acc_state.pending_volatile_recalls, old_ref) do
        {^conversation, entry_owner, entries} when entry_owner != owner ->
          next_state = settle_volatile_recall(acc_state, old_ref, conversation)
          {acc ++ entries, next_state}

        _other ->
          {acc, acc_state}
      end
    end)
  end

  @spec volatile_recall_owner({pid(), binary()}) :: {pid(), binary()}
  defp volatile_recall_owner({driver, receipt}), do: {driver, :crypto.hash(:sha256, receipt)}

  @spec record_pending_volatile_recall(
          state(),
          reference(),
          reference(),
          {pid(), binary()},
          [TurnExecution.content()]
        ) :: state()
  defp record_pending_volatile_recall(state, recall_ref, conversation, owner, entries) do
    recalls =
      Map.put(state.pending_volatile_recalls, recall_ref, {conversation, owner, entries})

    order = [recall_ref | state.pending_volatile_recall_order]
    {kept_order, evicted} = Enum.split(order, @max_pending_volatile_recalls)

    %{
      state
      | pending_volatile_recalls: Map.drop(recalls, evicted),
        pending_volatile_recall_order: kept_order
    }
  end

  @spec settle_volatile_recall(state(), reference(), reference()) :: state()
  defp settle_volatile_recall(state, recall_ref, conversation) do
    state
    |> drop_pending_volatile_recall(recall_ref, conversation)
    |> record_settled_volatile_recall(recall_ref, conversation)
  end

  @spec drop_pending_volatile_recall(state(), reference(), reference()) :: state()
  defp drop_pending_volatile_recall(state, recall_ref, conversation) do
    case Map.get(state.pending_volatile_recalls, recall_ref) do
      {^conversation, _owner, _entries} ->
        %{
          state
          | pending_volatile_recalls: Map.delete(state.pending_volatile_recalls, recall_ref),
            pending_volatile_recall_order:
              List.delete(state.pending_volatile_recall_order, recall_ref)
        }

      _other ->
        state
    end
  end

  @spec record_settled_volatile_recall(state(), reference(), reference()) :: state()
  defp record_settled_volatile_recall(state, recall_ref, conversation) do
    case Map.get(state.settled_volatile_recalls, recall_ref) do
      ^conversation ->
        state

      _other ->
        settled = Map.put(state.settled_volatile_recalls, recall_ref, conversation)
        order = [recall_ref | state.settled_volatile_recall_order]
        {kept_order, evicted} = Enum.split(order, @max_pending_volatile_recalls)

        %{
          state
          | settled_volatile_recalls: Map.drop(settled, evicted),
            settled_volatile_recall_order: kept_order
        }
    end
  end

  @spec record_move_commit_receipt(state(), term(), move_commit_receipt()) :: state()
  defp record_move_commit_receipt(state, nil, _receipt), do: state

  defp record_move_commit_receipt(state, commit_token, receipt) do
    receipts = Map.put(state.move_commit_receipts, commit_token, receipt)

    {kept_order, evicted} =
      Enum.split([commit_token | state.move_commit_receipt_order], @max_move_commit_receipts)

    %{
      state
      | move_commit_receipts: Map.drop(receipts, evicted),
        move_commit_receipt_order: kept_order
    }
  end

  @spec mark_project_destination_adopted(MingaAgent.WorkingFolder.t()) :: :ok
  defp mark_project_destination_adopted({:project, root}) when is_binary(root) do
    Minga.Project.MoveCoordinator.mark_adopted(root)
  catch
    :exit, _reason -> :ok
  end

  defp mark_project_destination_adopted(_other), do: :ok

  @spec do_toggle_pin(state(), pos_integer()) :: state()
  defp do_toggle_pin(state, message_id) do
    state
    |> Map.update!(:transcript, &Transcript.toggle_pin(&1, message_id))
    |> publish_transcript_update()
  end

  @spec do_toggle_tool_collapse(state(), non_neg_integer()) :: state()
  defp do_toggle_tool_collapse(state, message_id) do
    transcript = Transcript.toggle_message_collapse(state.transcript, message_id)

    if transcript == state.transcript do
      state
    else
      publish_transcript_update(%{state | transcript: transcript})
    end
  end

  @spec do_toggle_all_tool_collapses(state()) :: state()
  defp do_toggle_all_tool_collapses(state) do
    any_collapsed =
      Enum.any?(Transcript.messages(state.transcript), fn
        {:tool_call, %ToolCall{collapsed: true}} -> true
        {:thinking, _, true, _} -> true
        _ -> false
      end)

    target = !any_collapsed

    transcript =
      Transcript.transform_messages(state.transcript, fn
        {:tool_call, %ToolCall{} = tool_call} ->
          {:tool_call, ToolCall.set_collapsed(tool_call, target)}

        {:thinking, text, _collapsed, duration_ms} ->
          {:thinking, text, target, duration_ms}

        other ->
          other
      end)

    publish_transcript_update(%{state | transcript: transcript})
  end

  @spec reconcile_uncertain_move_save(
          state(),
          state(),
          boolean(),
          MingaAgent.WorkingFolder.t(),
          term(),
          {boolean(), term()},
          working_folder_prefix_transition()
        ) :: {:reply, :ok | {:ok, move_commit_receipt()} | {:error, term()}, state()}
  defp reconcile_uncertain_move_save(
         previous,
         moved_state,
         previous_running?,
         new_folder,
         save_reason,
         receipt_spec,
         {status, preview_commit} = prefix_transition
       ) do
    stored_new = WorkingFolder.stored(new_folder)

    previous_folder =
      previous.working_folder || Keyword.get(previous.provider.opts, :working_folder)

    stored_previous =
      if previous_folder,
        do: WorkingFolder.stored(previous_folder),
        else: previous.stored_working_folder

    if (not is_nil(stored_previous) and stored_new == stored_previous) or
         WorkingFolder.same_place?(previous_folder, new_folder) do
      mark_project_destination_adopted(new_folder)

      uncertain =
        moved_state
        |> commit_working_folder_prefix(status, preview_commit)
        |> mark_uncertain_persistence(save_reason)

      {:reply, {:error, {:snapshot_commit_uncertain, save_reason}}, uncertain}
    else
      load_and_reconcile_move_save(
        previous,
        moved_state,
        previous_running?,
        new_folder,
        {stored_new, stored_previous, save_reason, receipt_spec, prefix_transition}
      )
    end
  end

  @spec load_and_reconcile_move_save(
          state(),
          state(),
          boolean(),
          WorkingFolder.t(),
          {WorkingFolder.stored(), WorkingFolder.stored(), term(), {boolean(), term()},
           working_folder_prefix_transition()}
        ) :: {:reply, :ok | {:ok, move_commit_receipt()} | {:error, term()}, state()}
  defp load_and_reconcile_move_save(
         previous,
         moved_state,
         previous_running?,
         new_folder,
         {stored_new, stored_previous, save_reason, receipt_spec, {status, preview_commit}}
       ) do
    expected_selected = moved_state.continuation.prefixes.selected
    previous_selected = previous.continuation.prefixes.selected

    case SessionStore.load(
           moved_state.session_id,
           moved_state.session_store_dir,
           artifact_store_opts(moved_state)
         ) do
      {:ok,
       %{
         stored_working_folder: ^stored_new,
         continuation: %{prefixes: %{selected: ^expected_selected}}
       }} ->
        persisted =
          if Persistence.saving?(moved_state.persistence),
            do: moved_state,
            else: finish_synchronous_save(durable_save_candidate(moved_state))

        persisted
        |> commit_working_folder_prefix(status, preview_commit)
        |> finish_moved_session(new_folder, receipt_spec)

      {:ok,
       %{
         stored_working_folder: ^stored_previous,
         continuation: %{prefixes: %{selected: ^previous_selected}}
       }} ->
        discard_working_folder_prefix(preview_commit)
        restored = rollback_working_folder_change(moved_state, previous, previous_running?)
        {:reply, {:error, {:snapshot_commit_reverted, save_reason}}, restored}

      _unreadable_or_other ->
        mark_project_destination_adopted(new_folder)

        uncertain =
          moved_state
          |> commit_working_folder_prefix(status, preview_commit)
          |> mark_uncertain_persistence(save_reason)

        {:reply, {:error, {:snapshot_commit_uncertain, save_reason}}, uncertain}
    end
  end

  @spec rollback_working_folder_change(state(), state(), boolean()) :: state()
  defp rollback_working_folder_change(failed, previous, restart_previous?) do
    stopped = stop_provider_lifecycle(failed)

    reverted_provider =
      ProviderLifecycle.replace(
        stopped.provider,
        previous.provider.model_name,
        previous.provider.provider_name,
        previous.provider.opts
      )

    reverted = %{
      previous
      | provider: reverted_provider,
        place: previous.place,
        working_folder: previous.working_folder,
        recorded_folder: previous.recorded_folder,
        stored_working_folder: previous.stored_working_folder,
        tool_worktree: previous.tool_worktree,
        workdir: previous.workdir
    }

    if restart_previous? do
      {restarted, _result} = maybe_start_provider_result(reverted)
      restarted
    else
      reverted
    end
  end

  @spec rebind_provider_folder_opts(
          keyword(),
          MingaAgent.WorkingFolder.t(),
          String.t(),
          MingaAgent.WorkingFolder.launch_selection(),
          keyword()
        ) :: {:ok, keyword()} | {:error, :move_target_changed | :invalid_folder}
  defp rebind_provider_folder_opts(opts, new_folder, new_root, launch, binding_opts) do
    opts =
      opts
      |> Keyword.put(:working_folder, new_folder)
      |> Keyword.put(:project_root, new_root)

    case new_folder do
      {:scratch, _dir} ->
        {:ok, Keyword.delete(opts, :project_view) |> Keyword.delete(:launch_folder)}

      {kind, ^new_root} when kind in [:project, :folder] ->
        case MingaAgent.ProjectView.direct(new_root, launch_folder: launch) do
          {:ok, view} ->
            {:ok,
             opts
             |> Keyword.put(:project_view, view)
             |> Keyword.put(:launch_folder, launch)}

          {:error, :launch_folder_changed} ->
            launch_folder_changed_error(binding_opts)

          {:error, _reason} ->
            {:ok, Keyword.delete(opts, :project_view) |> Keyword.delete(:launch_folder)}
        end
    end
  end

  @spec launch_folder_changed_error(keyword()) :: {:error, :move_target_changed | :invalid_folder}
  defp launch_folder_changed_error(binding_opts) do
    if Keyword.has_key?(binding_opts, :move_binding),
      do: {:error, :move_target_changed},
      else: {:error, :invalid_folder}
  end

  @spec restore_scratch_place(
          MingaAgent.WorkingFolder.t() | nil,
          ProviderLifecycle.t(),
          MingaAgent.WorkingFolder.t() | nil
        ) :: {MingaAgent.WorkingFolder.t() | nil, ProviderLifecycle.t()}
  defp restore_scratch_place(_current_place, lifecycle, {:scratch, dir} = scratch) do
    updated_opts =
      lifecycle.opts
      |> Keyword.put(:working_folder, scratch)
      |> Keyword.put(:project_root, dir)
      |> Keyword.delete(:project_view)
      |> Keyword.delete(:launch_folder)

    {scratch,
     ProviderLifecycle.replace(
       lifecycle,
       lifecycle.model_name,
       lifecycle.provider_name,
       updated_opts
     )}
  end

  defp restore_scratch_place(current_place, lifecycle, _other), do: {current_place, lifecycle}

  @spec release_subscriber_lifecycle(state()) :: state()
  defp release_subscriber_lifecycle(state) do
    {lifecycle, timer_ref, monitor_refs} = SubscriberLifecycle.stop(state.subscriber_lifecycle)
    cancel_reclaim_timer(timer_ref)
    Enum.each(monitor_refs, &Process.demonitor(&1, [:flush]))
    %{state | subscriber_lifecycle: lifecycle}
  end

  # ── Hook dispatching ──────────────────────────────────────────────────────

  @spec lifecycle_hooks(state()) :: [MingaAgent.Hooks.Hook.t()]
  defp lifecycle_hooks(state) do
    AgentConfig.agent_hooks(state.tool_authority.options, state.hook_registry)
  end

  @spec dispatch_session_start(state()) :: :ok
  defp dispatch_session_start(%{hooks_enabled?: false}), do: :ok
  defp dispatch_session_start(%{session_start_hook_enabled?: false}), do: :ok

  # SessionStart hooks are notification-only, so their result cannot change the
  # session. They run in a supervised task: a slow hook command never holds the
  # session process, and so never holds the Editor or Ingest calls queued on it.
  defp dispatch_session_start(state) do
    payload =
      state.session_id
      |> SessionStartPayload.new(
        state.provider.model_name,
        state.provider.provider_name,
        session_start_root(state)
      )
      |> SessionStartPayload.to_map()

    case start_session_hook(state, payload) do
      {:ok, pid} ->
        if is_pid(state.session_manager),
          do: send(state.session_manager, {:session_start_hook, self(), pid})

        send(pid, :run_session_start_hook)

        :ok

      {:error, reason} ->
        log_session_start_failure(reason)
    end
  catch
    :exit, reason -> log_session_start_failure(reason)
  end

  @spec start_session_hook(state(), map()) :: {:ok, pid()} | {:error, term()}
  defp start_session_hook(state, payload) do
    session = self()
    options = state.tool_authority.options
    hook_registry = state.hook_registry

    Task.Supervisor.start_child(state.hook_task_supervisor, fn ->
      ref = Process.monitor(session)

      receive do
        :run_session_start_hook ->
          Process.demonitor(ref, [:flush])
          run_session_start_hooks(payload, options, hook_registry)

        {:DOWN, ^ref, :process, ^session, _reason} ->
          :ok
      end
    end)
  end

  @spec run_session_start_hooks(map(), Options.server(), GenServer.server()) :: :ok
  defp run_session_start_hooks(payload, options, hook_registry) do
    Minga.Telemetry.span([:minga, :agent, :session_start_hooks], %{}, fn ->
      hooks =
        Minga.Telemetry.span([:minga, :agent, :session_start_hook_config], %{}, fn ->
          AgentConfig.agent_hooks(options, hook_registry)
        end)

      HookDispatcher.session_start(hooks, payload)
    end)
  rescue
    e -> Minga.Log.warning(:agent, "SessionStart hook dispatch failed: #{Exception.message(e)}")
  catch
    _, reason -> log_session_start_failure(reason)
  end

  @spec log_session_start_failure(term()) :: :ok
  defp log_session_start_failure(reason) do
    Minga.Log.warning(:agent, "SessionStart hook dispatch failed: #{inspect(reason)}")
  end

  @spec dispatch_session_end(state(), term()) :: :ok
  defp dispatch_session_end(%{hooks_enabled?: false}, _reason), do: :ok

  defp dispatch_session_end(state, reason) do
    payload =
      SessionEndPayload.new(state.session_id, reason, TurnExecution.status(state.turn_execution))

    HookDispatcher.session_end(
      lifecycle_hooks(state),
      SessionEndPayload.to_map(payload)
    )
  rescue
    e -> Minga.Log.warning(:agent, "SessionEnd hook dispatch failed: #{Exception.message(e)}")
  catch
    _, caught ->
      Minga.Log.warning(:agent, "SessionEnd hook dispatch failed: #{inspect(caught)}")
  end

  @spec dispatch_stop(state()) :: state()
  defp dispatch_stop(%{hooks_enabled?: false} = state), do: state

  defp dispatch_stop(state) do
    last_message = extract_last_assistant_text(Transcript.messages(state.transcript))
    payload = StopPayload.new(state.session_id, :end_turn, last_message)
    HookDispatcher.stop(lifecycle_hooks(state), StopPayload.to_map(payload))
    state
  rescue
    e ->
      Minga.Log.warning(:agent, "Stop hook dispatch failed: #{Exception.message(e)}")
      state
  catch
    _, reason ->
      Minga.Log.warning(:agent, "Stop hook dispatch failed: #{inspect(reason)}")
      state
  end

  # ── Compaction ──────────────────────────────────────────────────────────────
  #
  # Session owns the one compaction that may run at a time. The summary request runs in a task
  # under `hook_task_supervisor`, so the Session keeps answering while it runs; the compacted
  # history is installed and saved before any waiter hears success or a deferred prompt is sent.

  @overflow_retry_prompt "The previous request did not fit the context window, so older history was compacted into the summary above. Continue the work from where it stopped."

  @overflow_exhausted_message "The conversation still does not fit this model's context window after one compaction, so Minga stopped instead of retrying again. Completed tool results are kept. Run /compact with instructions to keep less, start a new conversation, or choose a model with a larger context window."

  @round_resume_prompt "Older history was compacted into the summary above to make room in the context window. Continue the work from where it stopped."

  # `/compact`: a waiter is answered when the compacted history is saved; without one the
  # caller hears `:ok` once the compaction has started.
  @spec request_compaction(state(), String.t() | nil, GenServer.from() | nil) ::
          {:reply, term(), state()} | {:noreply, state()}
  defp request_compaction(%{provider: provider} = state, _focus, _waiter)
       when ProviderLifecycle.is_detached(provider),
       do: {:reply, {:error, "No active provider"}, state}

  defp request_compaction(state, focus, waiter) do
    # A conversation that can only be read is not rewritten either.
    cond do
      MingaAgent.WorkingFolder.read_only?(state.working_folder) ->
        decline_read_only(state)

      blocker = compaction_blocker(state) ->
        {:reply, {:error, blocker}, state}

      true ->
        case {start_compaction(state, :manual, focus, waiter), waiter} do
          {{:ok, started}, nil} -> {:reply, :ok, started}
          {{:ok, started}, _waiter} -> {:noreply, started}
          {{:error, message, unchanged}, _waiter} -> {:reply, {:error, message}, unchanged}
        end
    end
  end

  @spec compaction_gate(term(), state()) ::
          {:pass, state()} | {:defer, state()} | {:refuse, state()}
  defp compaction_gate(request, %{compaction: %{}} = state) do
    case turn_start(request) do
      :deferrable -> {:defer, state}
      :immediate -> {:refuse, state}
      :other -> {:pass, state}
    end
  end

  defp compaction_gate(request, state) do
    if turn_start(request) == :deferrable and auto_compaction_due?(state) do
      case start_compaction(state, :auto, nil, nil) do
        {:ok, started} ->
          {:defer, started}

        {:error, reason, unchanged} ->
          Minga.Log.info(:agent, "[Agent.Session] automatic compaction skipped: #{reason}")
          {:pass, %{unchanged | compaction_skip_revision: unchanged.continuation.revision}}
      end
    else
      {:pass, state}
    end
  end

  # The calls that can begin a model request. A `:deferrable` call comes from a caller that waits
  # without a deadline (an editor request), so it can wait behind a compaction and starts the
  # automatic one. An `:immediate` call has a short caller timeout, so while a compaction runs it
  # is refused at once instead; the overflow recovery still covers its requests.
  @spec turn_start(term()) :: :deferrable | :immediate | :other
  defp turn_start({:composer_send, _kind, _content, _authored}), do: :deferrable
  defp turn_start({:task_prompt, _goal, _handle, _launch}), do: :deferrable
  defp turn_start({:mcp_prompt, _id, _prompt, _handle}), do: :deferrable
  defp turn_start({:start_attached_task, _record, _goal, _snapshots}), do: :deferrable
  defp turn_start({:admit_attached_task, _record, _revision, _shown}), do: :deferrable
  defp turn_start({:continue_stopped, _target}), do: :deferrable
  defp turn_start({:send_prompt_as, _client, _content}), do: :immediate
  defp turn_start({:send_prompt, _content}), do: :immediate
  defp turn_start({:send_idle_composer, _record, _content}), do: :immediate
  defp turn_start({:send_prompt_for_id, _id, _content}), do: :immediate
  defp turn_start({:send_attached_prompt, _record, _shown, _content}), do: :immediate
  defp turn_start({:remote_composer, _, _, {:send_recalled, _, _}}), do: :immediate
  defp turn_start({:send_follow_up, _content}), do: :immediate
  defp turn_start({:continue_stopped_as, _authority, _target}), do: :immediate
  defp turn_start(:continue), do: :immediate
  defp turn_start(_request), do: :other

  @spec starts_request?(term()) :: boolean()
  defp starts_request?({:queue_recalled, _, _, _, _}), do: true
  defp starts_request?({:send_queued_input_now, _, _}), do: true
  defp starts_request?({:remote_composer, _, _, {:submit, _, _, _, _}}), do: true
  defp starts_request?({:remote_composer, _, _, {:queue, _, _, _, _}}), do: true
  defp starts_request?({:remote_composer, _, _, {:queue_recalled, _, _, _, _}}), do: true
  defp starts_request?({:remote_composer, _, _, {:send_queued_input_now, _}}), do: true
  defp starts_request?(request), do: turn_start(request) != :other

  @spec task_halt_message() :: String.t()
  defp task_halt_message, do: "Not sent: the editor is rejecting this task's changes."

  @spec compaction_running_message() :: String.t()
  defp compaction_running_message,
    do: "Not sent: the conversation is being compacted. Send again when it finishes."

  @spec defer_call(state(), term(), GenServer.from()) :: state()
  defp defer_call(%{compaction: run} = state, request, from),
    do: %{state | compaction: %{run | deferred: [{request, from} | run.deferred]}}

  # The automatic trigger: an idle conversation whose estimate is over the window minus the
  # reserve, and that this history has not already failed or declined to compact.
  @spec auto_compaction_due?(state()) :: boolean()
  defp auto_compaction_due?(%{
         continuation: %Continuation{revision: revision},
         compaction_skip_revision: revision
       }),
       do: false

  defp auto_compaction_due?(state) do
    is_nil(compaction_blocker(state)) and is_pid(ProviderLifecycle.pid(state.provider)) and
      not MingaAgent.WorkingFolder.read_only?(state.working_folder) and
      Compaction.should_compact?(
        context_estimate(state),
        context_window(state),
        compaction_settings(state)
      )
  end

  @spec compaction_blocker(state()) :: String.t() | nil
  defp compaction_blocker(%{compaction: %{}}), do: "A compaction is already running."

  defp compaction_blocker(%{continuation: %Continuation{tool_checkpoint: %{}}}),
    do: "Compaction waits until the interrupted tool calls are reconciled."

  defp compaction_blocker(state) do
    cond do
      effect_persistence_failed?(state) ->
        "Compaction waits until the interrupted tool calls are reconciled."

      TurnExecution.active?(state.turn_execution) or not is_nil(state.admission) or
          not is_nil(state.continuation.active_request) ->
        "Compaction waits for the current turn. Stop it or let it finish first."

      true ->
        nil
    end
  end

  # The estimate the trigger compares with the window, as pi computes it: the last trusted
  # provider-reported total plus characters / 4 for every newer message.
  @spec context_estimate(state()) :: non_neg_integer()
  defp context_estimate(state), do: context_estimate(state, state.continuation.messages).tokens

  # The estimate measures what the current model reads: a provider compaction it can read stands
  # in for the history it replaced (`PortableHistory.view/2`).
  @spec context_estimate(state(), [ReqLLM.Message.t()]) :: Compaction.ContextEstimate.t()
  defp context_estimate(%{continuation: continuation} = state, messages),
    do:
      messages
      |> PortableHistory.view(state.model_selection)
      |> Compaction.estimate_context(
        instructions: Continuation.captured_instructions(continuation),
        epoch: continuation.prefixes.selected
      )

  # Tells subscribers how full the context is: the total, the provider-reported part (nil when
  # nothing reported is trusted), and the window (nil when the model's limit is unknown).
  @spec broadcast_context_usage(state(), [ReqLLM.Message.t()]) :: state()
  defp broadcast_context_usage(state, messages) do
    estimate = context_estimate(state, messages)

    {reported, method} =
      case estimate.last_usage_index do
        nil -> {nil, :estimated}
        _index -> {estimate.usage_tokens, :reported}
      end

    broadcast(
      state,
      {:context_usage, estimate.tokens, context_window(state), reported, method}
    )
  end

  # The breakdown `/context` and Session Details show.
  @spec context_usage_report(state(), keyword()) :: context_usage()
  defp context_usage_report(state, opts) do
    messages_view = PortableHistory.view(state.continuation.messages, state.model_selection)
    estimate = context_estimate(state, state.continuation.messages)
    settings = compaction_settings(state)
    window = context_window(state)

    {instructions, tool_schemas, prefix_available?} = context_prefix_inputs(state)

    breakdown =
      Compaction.budget_breakdown(messages_view,
        instructions: instructions,
        tool_schemas: tool_schemas,
        draft: Keyword.get(opts, :draft, %{}),
        reserve_tokens: settings.reserve_tokens,
        context_window: window
      )

    effective_tokens = max(estimate.tokens + breakdown.draft_tokens, breakdown.total_tokens)

    pressure_percent =
      if is_integer(window) and window > 0 do
        min(div(effective_tokens * 100, window), 100)
      else
        nil
      end

    headroom_tokens =
      if is_integer(window) and window > 0 and (prefix_available? or estimate.tokens > 0) do
        max(window - effective_tokens - settings.reserve_tokens, 0)
      else
        nil
      end

    %{
      tokens: estimate.tokens,
      reported_tokens: estimate.usage_tokens,
      estimated_tokens: estimate.trailing_tokens,
      reported?: not is_nil(estimate.last_usage_index),
      messages: length(state.continuation.messages),
      estimated_messages: estimated_message_count(state.continuation.messages, estimate),
      context_window: window,
      reserve_tokens: settings.reserve_tokens,
      auto_compaction?: settings.enabled,
      compacts_above: if(is_integer(window), do: max(window - settings.reserve_tokens, 0)),
      instructions_tokens: breakdown.instructions_tokens,
      tool_schemas_tokens: breakdown.tool_schemas_tokens,
      history_tokens: breakdown.history_tokens,
      draft_tokens: breakdown.draft_tokens,
      total_estimated_tokens: breakdown.total_tokens,
      headroom_tokens: headroom_tokens,
      pressure_percent: pressure_percent,
      pressure_high?: is_integer(pressure_percent) and pressure_percent >= 75,
      prefix_available?: prefix_available?
    }
  end

  @spec context_prefix_inputs(state()) :: {[String.t()], [map()], boolean()}
  defp context_prefix_inputs(state) do
    if Continuation.has_captured_prefix?(state.continuation) do
      {Continuation.captured_instructions(state.continuation),
       Continuation.captured_schemas(state.continuation), true}
    else
      uncommitted_prefix_inputs(state)
    end
  end

  @spec uncommitted_prefix_inputs(state()) :: {[String.t()], [map()], boolean()}
  defp uncommitted_prefix_inputs(%{
         provider: %{module: MingaAgent.Providers.Native} = provider
       }) do
    case ProviderLifecycle.pid(provider) do
      pid when is_pid(pid) ->
        case GenServer.call(pid, :prefix_estimate, 2_000) do
          {:ok, %{instructions: instructions, schemas: schemas}} ->
            {instructions, schemas, true}

          _other ->
            {[], [], false}
        end

      nil ->
        {[], [], false}
    end
  catch
    :exit, _reason -> {[], [], false}
  end

  defp uncommitted_prefix_inputs(%{continuation: continuation}) do
    case Continuation.captured_instructions(continuation) do
      [] -> {[], [], false}
      instructions -> {instructions, [], true}
    end
  end

  @spec build_usage_summary(state(), keyword()) :: usage_summary()
  defp build_usage_summary(state, opts) do
    messages = Transcript.messages(state.transcript)
    first_prompt = first_user_prompt(messages)

    title =
      state.custom_title ||
        readable_title(first_prompt) ||
        readable_title(first_assistant_text(messages))

    {tool_call_count, tool_error_count} =
      Enum.reduce(messages, {0, 0}, fn
        {:tool_call, %ToolCall{is_error: is_error, status: status}}, {calls, errors} ->
          err_inc = if is_error or status == :error, do: 1, else: 0
          {calls + 1, errors + err_inc}

        _other, acc ->
          acc
      end)

    elapsed_ms =
      case state.created_at do
        %DateTime{} = created_at ->
          max(DateTime.diff(DateTime.utc_now(), created_at, :millisecond), 0)

        nil ->
          0
      end

    %{
      session_id: state.session_id,
      title: title,
      created_at: state.created_at,
      elapsed_ms: elapsed_ms,
      turn_count: SessionMetadata.turn_count(messages),
      tool_call_count: tool_call_count,
      tool_error_count: tool_error_count,
      usage: Transcript.usage(state.transcript),
      context: context_usage_report(state, opts),
      model_routing: model_routing_info(state)
    }
  end

  @spec model_routing_info(state()) :: model_routing()
  defp model_routing_info(%{model_selection: %ModelSelection{} = selection}) do
    %{
      model_name: selection.route.display_name,
      provider_name: selection.route.provider_label || selection.route.model_provider,
      thinking_level: selection.policy.reasoning.effort,
      route_label: ModelSelection.route_label(selection),
      credential_profile: ModelSelection.credential_profile(selection),
      capabilities_label: ModelSelection.capabilities_label(selection)
    }
  end

  defp model_routing_info(%{provider: provider}) do
    native? = provider.id == "native"

    %{
      model_name: provider.model_label || provider.model_name,
      provider_name: provider.provider_name,
      thinking_level: ProviderLifecycle.thinking_level(provider),
      route_label: if(native?, do: "Unresolved", else: "Extension (#{provider.id})"),
      credential_profile: if(native?, do: "Unavailable", else: "Extension-managed"),
      capabilities_label:
        if(ProviderLifecycle.images?(provider),
          do: "Tools · Vision/Images",
          else: "Tools · No images"
        )
    }
  end

  @spec estimated_message_count([ReqLLM.Message.t()], Compaction.ContextEstimate.t()) ::
          non_neg_integer()
  defp estimated_message_count(messages, %{last_usage_index: nil}), do: length(messages)

  defp estimated_message_count(messages, %{last_usage_index: index}),
    do: length(messages) - index - 1

  @spec context_window(state()) :: pos_integer() | nil
  defp context_window(%{model_selection: %ModelSelection{policy: %{limits: %{context: context}}}})
       when is_integer(context) and context > 0,
       do: context

  defp context_window(_state), do: nil

  @spec compaction_settings(state()) :: Compaction.Settings.t()
  defp compaction_settings(state) do
    model_key =
      case state.model_selection do
        %ModelSelection{route: route} -> "#{route.model_provider}/#{route.model_id}"
        _none -> nil
      end

    Compaction.Settings.resolve(state.tool_authority.options, model_key)
  end

  @spec start_compaction(
          state(),
          compaction_trigger(),
          String.t() | nil,
          GenServer.from() | nil,
          compaction_then()
        ) :: {:ok, state()} | {:error, String.t(), state()}
  defp start_compaction(state, trigger, focus, waiter, then \\ :none) do
    # The summary request is authorized like a turn, so the route's prefix and credentials are
    # admitted first, as a /continue does.
    case refresh_continuation_prefix(state, :current, :wait) do
      {:ok, admitted, _result} -> begin_compaction(admitted, trigger, focus, waiter, then)
      {:error, reason} -> {:error, compaction_failure_text(reason), state}
    end
  end

  @spec begin_compaction(
          state(),
          compaction_trigger(),
          String.t() | nil,
          GenServer.from() | nil,
          compaction_then()
        ) :: {:ok, state()} | {:error, String.t(), state()}
  defp begin_compaction(state, trigger, focus, waiter, then) do
    # The portable summary reads the raw history, never a provider compaction's opaque payload.
    messages = PortableHistory.view(state.continuation.messages, nil)

    with {:ok, preparation} <- prepare_compaction(messages, compaction_settings(state)),
         {:ok, admit} <- compaction_summarizer(state) do
      server = server_compaction(state, focus)
      hooks = if state.hooks_enabled?, do: lifecycle_hooks(state), else: []

      payload =
        messages
        |> length()
        |> PreCompactPayload.new(state.session_id,
          trigger: Atom.to_string(trigger),
          messages_to_summarize:
            length(preparation.to_summarize) + length(preparation.turn_prefix),
          kept_messages: length(preparation.kept),
          tokens_before: preparation.tokens_before,
          instructions: focus
        )
        |> PreCompactPayload.to_map()

      task =
        Task.Supervisor.async_nolink(state.hook_task_supervisor, fn ->
          run_compaction(hooks, payload, preparation, admit, focus, server, messages)
        end)

      run = %{
        kind: :compaction,
        task: task,
        trigger: trigger,
        focus: focus,
        preparation: preparation,
        session_id: state.session_id,
        base_revision: state.continuation.revision,
        line_id: state.transcript.next_id,
        waiters: List.wrap(waiter),
        deferred: [],
        then: then
      }

      state =
        state
        |> append_system_message("Compacting the conversation...", :info)
        |> notify_messages_changed()

      {:ok, %{state | compaction: run}}
    else
      {:error, message} -> {:error, message, state}
    end
  end

  @spec prepare_compaction([ReqLLM.Message.t()], Compaction.Settings.t()) ::
          {:ok, Compaction.Preparation.t()} | {:error, String.t()}
  defp prepare_compaction(messages, settings) do
    case Compaction.prepare(messages, settings) do
      {:ok, preparation} ->
        {:ok, preparation}

      {:error, :nothing_to_compact} ->
        {:error,
         "Nothing to compact yet: the conversation fits in the recent history that is kept as it is."}
    end
  end

  @spec compaction_summarizer(state()) ::
          {:ok, MingaAgent.Providers.Native.summary_admission()} | {:error, String.t()}
  defp compaction_summarizer(%{provider: provider} = state) do
    pid = ProviderLifecycle.pid(provider)

    cond do
      is_nil(pid) ->
        {:error, "No active provider"}

      provider.module == MingaAgent.Providers.Native ->
        prefixes = state.continuation.prefixes
        prefix = PrefixStore.resolve(prefixes, prefixes.selected)
        native_summarizer(pid, prefix, state.session_id)

      function_exported?(provider.module, :compaction_summarizer, 1) ->
        provider_summarizer(provider.module, pid)

      true ->
        {:error, "Provider does not support compaction"}
    end
  end

  @spec native_summarizer(pid(), Prefix.t() | :unknown, String.t()) ::
          {:ok, MingaAgent.Providers.Native.summary_admission()} | {:error, String.t()}
  defp native_summarizer(pid, prefix, conversation_id) do
    case MingaAgent.Providers.Native.compaction_summarizer(pid, prefix, conversation_id) do
      {:ok, _summarizer} = success -> success
      {:error, reason} -> {:error, compaction_failure_text(reason)}
    end
  catch
    :exit, _reason -> {:error, "No active provider"}
  end

  @spec provider_summarizer(module(), pid()) ::
          {:ok, MingaAgent.Providers.Native.summary_admission()} | {:error, String.t()}
  defp provider_summarizer(module, pid) do
    case module.compaction_summarizer(pid) do
      {:ok, summarize} when is_function(summarize, 2) ->
        {:ok, fn _source -> {:ok, {summarize, nil}} end}

      {:error, reason} ->
        {:error, compaction_failure_text(reason)}
    end
  catch
    :exit, _reason -> {:error, "No active provider"}
  end

  # The provider's server compaction, on a route that has one, with the stored history it compacts.
  # `/compact <instructions>` uses the portable summary: the server compaction takes no instructions.
  @spec server_compaction(state(), String.t() | nil) ::
          {server_compact_fn(), [ReqLLM.Message.t()]} | nil
  defp server_compaction(%{provider: provider} = state, focus) do
    pid = ProviderLifecycle.pid(provider)

    cond do
      is_binary(focus) and String.trim(focus) != "" -> nil
      not is_pid(pid) -> nil
      not function_exported?(provider.module, :server_compactor, 1) -> nil
      true -> server_compactor(provider.module, pid, state.continuation.messages)
    end
  end

  @spec server_compactor(module(), pid(), [ReqLLM.Message.t()]) ::
          {server_compact_fn(), [ReqLLM.Message.t()]} | nil
  defp server_compactor(module, pid, messages) do
    case module.server_compactor(pid) do
      {:ok, compact} when is_function(compact, 1) -> {compact, messages}
      {:error, _unsupported} -> nil
    end
  catch
    :exit, _reason -> nil
  end

  # Runs in the compaction task: a PreCompact hook may cancel or supply the summary first. A route
  # with server compaction asks the provider first and falls back to the portable summary.
  @spec run_compaction(
          [MingaAgent.Hooks.Hook.t()],
          map(),
          Compaction.Preparation.t(),
          MingaAgent.Providers.Native.summary_admission(),
          String.t() | nil,
          {server_compact_fn(), [ReqLLM.Message.t()]} | nil,
          [ReqLLM.Message.t()]
        ) ::
          summary_result()
          | {:server, ReqLLM.Message.t(), non_neg_integer(), Compaction.usage()}
  defp run_compaction(hooks, payload, preparation, admit, focus, server, source) do
    case HookDispatcher.pre_compact(hooks, payload) do
      {:error, %HookResult{} = result} ->
        {:cancelled, HookResult.message(result)}

      {:summary, summary} ->
        if String.trim(summary) == "",
          do: {:error, :empty_summary},
          else: {:ok, String.trim(summary), %{}, :hook}

      :ok ->
        with :fallback <- run_server_compaction(server),
             {:ok, {summarize, producer}} <- admit.(source),
             {:ok, summary, usage} <- Compaction.summarize(preparation, summarize, focus),
             do: {:ok, summary, usage, {:model, producer}}
    end
  end

  @spec run_server_compaction({server_compact_fn(), [ReqLLM.Message.t()]} | nil) ::
          {:server, ReqLLM.Message.t(), non_neg_integer(), Compaction.usage()} | :fallback
  defp run_server_compaction(nil), do: :fallback

  defp run_server_compaction({compact, messages}) do
    case compact.(messages) do
      {:ok, %ReqLLM.Message{} = message, tokens, usage} ->
        {:server, message, tokens, usage}

      {:error, reason} ->
        Minga.Log.info(
          :agent,
          "[Agent.Session] server compaction failed, using the summary: #{Redaction.format_error(reason)}"
        )

        :fallback
    end
  end

  # The task finished. The summary is installed only over the exact history it summarized, and
  # it is saved before anyone hears success.
  @spec finish_compaction(state(), term()) :: {:noreply, state()} | {:stop, term(), state()}
  # Another conversation was loaded or a new one started while this one compacted: the result
  # and the calls waiting for it belong to a conversation that is no longer here.
  defp finish_compaction(
         %{compaction: %{session_id: id} = run, session_id: current} = state,
         _result
       )
       when id != current do
    changed = "The conversation changed while it was being compacted."
    Enum.each(run.waiters, &GenServer.reply(&1, {:error, changed}))

    Enum.each(run.deferred, fn {_request, from} ->
      GenServer.reply(from, {:error, admission_replaced_message()})
    end)

    {:noreply, stop_held_turn(%{state | compaction: nil}, run.then)}
  end

  defp finish_compaction(%{compaction: %{kind: {:branch, target}} = run} = state, result) do
    %{state | compaction: nil}
    |> finish_branch_switch(run, target, result)
    |> wake_for_job_notices()
    |> replay_compaction_deferred(Enum.reverse(run.deferred))
  end

  defp finish_compaction(%{compaction: run} = state, result) do
    {state, outcome} = install_compaction(%{state | compaction: nil}, run, result)
    state = settle_compaction(state, run, outcome)

    state =
      case {outcome, run.then} do
        {{:ok, _summary}, :retry} ->
          retry_after_overflow(state)

        {{:ok, _summary}, {:resume, request}} ->
          resume_after_round_compaction(state, request)

        {{:error, _message}, {:resume, request}} ->
          state |> put_round_compaction_floor() |> resume_after_round_compaction(request)

        {_outcome, :release_queue} ->
          release_held_queue(state)

        _no_retry ->
          state
      end

    state
    |> wake_for_job_notices()
    |> replay_compaction_deferred(Enum.reverse(run.deferred))
  end

  @spec install_compaction(state(), compaction_run(), term()) ::
          {state(), compaction_outcome()}
  defp install_compaction(state, run, {:server, message, tokens, usage}) do
    # The raw history stays before the provider compaction for models that cannot read it.
    message = Compaction.install_native(run.preparation, message, usage, tokens)
    messages = Enum.reverse([message | Enum.reverse(state.continuation.messages)])
    install_compacted(state, run, messages, {:server, message})
  end

  defp install_compaction(state, run, {:ok, summary, usage, source}) do
    messages = Compaction.install(run.preparation, summary, usage, from_hook: source == :hook)
    install_compacted(state, run, messages, {:ok, summary}, summary_gateway_producer(source))
  end

  defp install_compaction(state, _run, {:cancelled, message}),
    do: {state, {:error, "A PreCompact hook cancelled compaction: #{message}"}}

  defp install_compaction(state, _run, {:error, reason}),
    do: {state, {:error, compaction_failure_text(reason)}}

  defp install_compaction(state, _run, other),
    do: {state, {:error, compaction_failure_text(other)}}

  # A server compaction carries its stored message so the transcript can show its summary.
  @typep compaction_outcome ::
           {:ok, String.t()} | {:server, ReqLLM.Message.t()} | {:error, String.t()}

  # The compacted history is installed only over the exact history it summarized, and saved
  # before anyone hears success.
  @spec install_compacted(
          state(),
          compaction_run(),
          [ReqLLM.Message.t()],
          compaction_outcome(),
          PortableHistory.gateway_producer() | nil
        ) :: {state(), compaction_outcome()}
  defp install_compacted(state, run, messages, outcome, producer \\ nil) do
    continuation = state.continuation

    if continuation.revision != run.base_revision or not is_nil(compaction_blocker(state)) do
      {state,
       {:error,
        "The conversation changed while it was being compacted, so the summary was set aside."}}
    else
      with {:ok, compacted} <- Continuation.replace_messages(continuation, messages, producer),
           {persisted, :ok} <-
             persist_completed_boundary(%{
               state
               | continuation: compacted,
                 stopped_request_id: nil,
                 turn_execution: TurnExecution.clear_stopped(state.turn_execution)
             }) do
        {state
         |> announce_maintenance_transition(persisted)
         |> broadcast_context_usage(messages), outcome}
      else
        {persisted, {:error, _reason}} ->
          {%{
             persisted
             | continuation: continuation,
               stopped_request_id: state.stopped_request_id,
               turn_execution: state.turn_execution
           }, {:error, "The compacted conversation could not be saved, so it was not installed."}}

        {:error, reason} ->
          {state, {:error, compaction_failure_text(reason)}}
      end
    end
  end

  # Shows the outcome in place of the running line, answers waiters, and reports a failure.
  @spec settle_compaction(state(), compaction_run(), compaction_outcome()) :: state()
  defp settle_compaction(state, run, {:server, message}) do
    tokens = run.preparation.tokens_before
    summary = Compaction.entry(message)["summary"]

    line =
      "Context compacted on the provider's server from about #{tokens} tokens. The provider keeps the compacted history for this model; a model on another provider reads the full history since the last summary:\n\n#{summary}"

    settle_compacted(state, run, line, {:ok, summary})
  end

  defp settle_compaction(state, run, {:ok, summary} = outcome) do
    tokens = run.preparation.tokens_before

    line =
      "Context compacted from about #{tokens} tokens. Recent messages are kept as they were; this summary carries the older history:\n\n#{summary}"

    settle_compacted(state, run, line, outcome)
  end

  defp settle_compaction(state, run, {:error, message} = outcome) do
    Enum.each(run.waiters, &GenServer.reply(&1, outcome))
    dispatch_compact_failed(state, run.trigger, message)

    state
    |> replace_compaction_line(
      run.line_id,
      Message.system("#{message} The conversation is unchanged.", :error)
    )
    |> Map.put(:compaction_skip_revision, skip_revision(state, run))
    |> notify_messages_changed()
  end

  @spec settle_compacted(state(), compaction_run(), String.t(), {:ok, String.t()}) :: state()
  defp settle_compacted(state, run, line, outcome) do
    Enum.each(run.waiters, &GenServer.reply(&1, outcome))

    state
    |> replace_compaction_line(run.line_id, Message.system(line, :info))
    |> notify_messages_changed()
  end

  # A failed automatic or overflow compaction is not tried again on the same history.
  @spec skip_revision(state(), compaction_run()) :: non_neg_integer() | nil
  defp skip_revision(state, %{trigger: :manual}), do: state.compaction_skip_revision
  defp skip_revision(state, _run), do: state.continuation.revision

  @spec replace_compaction_line(state(), pos_integer(), Message.t()) :: state()
  defp replace_compaction_line(state, line_id, message) do
    index =
      state.transcript
      |> Transcript.messages_with_ids()
      |> Enum.find_index(fn {id, _message} -> id == line_id end)

    case index do
      nil ->
        append_msg(state, message)

      index ->
        %{state | transcript: Transcript.update_at(state.transcript, index, fn _ -> message end)}
    end
  end

  @spec compaction_failure_text(term()) :: String.t()
  defp compaction_failure_text(reason) when is_binary(reason), do: "Compaction failed: #{reason}"

  defp compaction_failure_text(:summary_truncated),
    do: "Compaction failed: the summary was cut off at its length limit."

  defp compaction_failure_text(:empty_summary),
    do: "Compaction failed: the model returned an empty summary."

  defp compaction_failure_text({:request_admission_refused, _reason}),
    do: "Compaction failed: the summary request does not fit this model."

  defp compaction_failure_text({:crashed, _reason}),
    do: "Compaction failed: the summary worker stopped unexpectedly."

  defp compaction_failure_text(reason),
    do: "Compaction failed: #{Redaction.format_error(reason)}"

  # Abort cancels a running compaction: nothing is installed and nothing is retried.
  @spec cancel_compaction(state()) :: state()
  defp cancel_compaction(%{compaction: nil} = state), do: state

  defp cancel_compaction(%{compaction: %{kind: {:branch, _target}} = run} = state) do
    Task.shutdown(run.task, :brutal_kill)

    Enum.each(run.deferred, fn {_request, from} ->
      GenServer.reply(
        from,
        {:error, "Stopped before the message was sent. Your draft is preserved."}
      )
    end)

    %{state | compaction: nil}
    |> fail_branch_switch(run, "The move to another branch was cancelled.")
    |> notify_messages_changed()
    |> maybe_notify_compaction_settled()
  end

  defp cancel_compaction(%{compaction: run} = state) do
    Task.shutdown(run.task, :brutal_kill)

    # A Stop also stops the prompts that were waiting for the compaction.
    Enum.each(run.deferred, fn {_request, from} ->
      GenServer.reply(
        from,
        {:error, "Stopped before the message was sent. Your draft is preserved."}
      )
    end)

    %{state | compaction: nil}
    |> settle_compaction(%{run | then: :none}, {:error, "Compaction was cancelled."})
    |> stop_held_turn(run.then)
    |> maybe_notify_compaction_settled()
  end

  # A turn that stopped between tool rounds for this compaction does not resume, so whoever
  # waits for its request hears that it stopped.
  @spec stop_held_turn(state(), term()) :: state()
  defp stop_held_turn(state, {:resume, request}) do
    message = "The task was stopped while its conversation was being compacted."

    state
    |> settle_task_turn(request, :stopped, message)
  end

  defp stop_held_turn(state, _then), do: state

  @spec replay_compaction_deferred(state(), [{term(), GenServer.from()}]) ::
          {:noreply, state()} | {:stop, term(), state()}
  defp replay_compaction_deferred(state, calls) do
    case replay_deferred_calls(state, calls) do
      {:noreply, next} -> {:noreply, maybe_notify_compaction_settled(next)}
      {:stop, reason, next} -> {:stop, reason, next}
    end
  end

  @spec maybe_notify_compaction_settled(state()) :: state()
  defp maybe_notify_compaction_settled(state) do
    if ensure_session_idle_for_move(state) == :ok do
      broadcast(state, :compaction_settled)
    else
      state
    end
  end

  # Calls deferred behind a compaction run in arrival order, as if they had just arrived.
  @spec replay_deferred_calls(state(), [{term(), GenServer.from()}]) ::
          {:noreply, state()} | {:stop, term(), state()}
  defp replay_deferred_calls(state, calls) do
    Enum.reduce_while(calls, {:noreply, state}, fn {request, from}, {:noreply, state} ->
      case handle_call(request, from, state) do
        {:reply, reply, next} ->
          GenServer.reply(from, reply)
          {:cont, {:noreply, next}}

        {:noreply, next} ->
          {:cont, {:noreply, next}}

        {:stop, reason, reply, next} ->
          GenServer.reply(from, reply)
          {:halt, {:stop, reason, next}}
      end
    end)
  end

  # A provider error that means the request did not fit the window asks for one compaction and
  # one retry. A retried request that overflows again is reported, not compacted again.
  @spec note_overflow(state(), Event.Error.t()) :: state()
  defp note_overflow(%{overflow_recovery: nil} = state, %Event.Error{recovery: :compact}),
    do: %{state | overflow_recovery: :pending}

  defp note_overflow(%{overflow_recovery: :retried} = state, %Event.Error{recovery: :compact}),
    do: %{state | overflow_recovery: :exhausted}

  defp note_overflow(state, %Event.Error{}), do: state

  @spec recover_overflow(state()) :: state()
  defp recover_overflow(%{overflow_recovery: :pending} = state) do
    state = %{state | overflow_recovery: nil}

    with nil <- compaction_blocker(state),
         {:ok, started} <- start_compaction(state, :overflow, nil, nil, :retry) do
      started
    else
      {:error, message, unchanged} ->
        dispatch_compact_failed(unchanged, :overflow, message)

        unchanged
        |> append_system_message(
          "#{message} The request was not retried.",
          :error
        )
        |> notify_messages_changed()

      _blocked ->
        state
        |> append_system_message(
          "The conversation could not be compacted to fit this model, so the request was not retried.",
          :error
        )
        |> notify_messages_changed()
    end
  end

  defp recover_overflow(%{overflow_recovery: :retried} = state),
    do: %{state | overflow_recovery: nil}

  # The retry after a compaction did not fit either: stop rather than compact again.
  defp recover_overflow(%{overflow_recovery: :exhausted} = state) do
    %{state | overflow_recovery: nil}
    |> append_system_message(@overflow_exhausted_message, :error)
    |> notify_messages_changed()
  end

  defp recover_overflow(state), do: state

  @spec retry_after_overflow(state()) :: state()
  defp retry_after_overflow(state) do
    if function_exported?(state.provider.module, :continue, 2),
      do: dispatch_overflow_retry(state),
      else: state
  end

  @spec dispatch_overflow_retry(state()) :: state()
  defp dispatch_overflow_retry(state) do
    with {:ok, execution} <- TurnExecution.begin_turn(state.turn_execution),
         {:reply, :ok, next} <-
           continue_provider_request(state, execution, @overflow_retry_prompt, :same_reply) do
      %{next | overflow_recovery: :retried}
    else
      {:reply, {:error, reason}, next} ->
        next
        |> append_system_message(
          "The request was not retried after compaction: #{Redaction.format_error(reason)}",
          :error
        )
        |> notify_messages_changed()

      {:error, _turn_active} ->
        state
    end
  end

  # pi compacts in `prepareNextTurn`, after a round's tool results are in and before the next
  # assistant request. Minga's request must extend its own messages, so the request stops at the
  # completed round instead (a yielded outcome), Session compacts the idle conversation, and a
  # continuation request resumes the work. At most one automatic compaction is tried per history
  # revision, so a compaction that fails or has nothing to cut does not stop every later round.
  @spec round_compaction_due?(state(), Dispatch.source(), [ReqLLM.Message.t()]) :: boolean()
  defp round_compaction_due?(state, {:checkpoint, _id}, messages) do
    settings = compaction_settings(state)
    tokens = context_estimate(state, messages).tokens

    is_nil(state.compaction) and is_pid(ProviderLifecycle.pid(state.provider)) and
      function_exported?(state.provider.module, :continue, 2) and
      not MingaAgent.WorkingFolder.read_only?(state.working_folder) and
      above_round_floor?(state, tokens, settings) and
      Compaction.should_compact?(tokens, context_window(state), settings)
  end

  defp round_compaction_due?(_state, _source, _messages), do: false

  # A model switch waiting on a running task takes effect at the task's next model request: the
  # request stops at its completed round, and the task resumes on the new model.
  @spec round_switch_due?(state(), Dispatch.source()) :: boolean()
  defp round_switch_due?(
         %{queued_model_selection: %ModelSelection{}} = state,
         {:checkpoint, _id}
       ),
       do:
         is_pid(ProviderLifecycle.pid(state.provider)) and
           function_exported?(state.provider.module, :continue, 2)

  defp round_switch_due?(_state, _source), do: false

  @spec round_drain_due?(state(), Dispatch.source()) :: boolean()
  defp round_drain_due?(%{drain_mode: :now}, {:checkpoint, _id}), do: true
  defp round_drain_due?(_state, _source), do: false

  @spec enter_drain_mode(state(), :settle | :now, pid()) :: state()
  defp enter_drain_mode(state, requested_mode, reply_to) do
    mode = merge_drain_mode(state.drain_mode, requested_mode)
    state = %{state | drain_mode: mode, drain_reply_to: reply_to}

    state =
      if mode == :now and
           TurnExecution.phase(state.turn_execution) in [
             :approval_waiting,
             :question_waiting,
             :admitting
           ] do
        abort_turn(state, :stopped)
      else
        state
      end

    if TurnExecution.active?(state.turn_execution) do
      send(reply_to, {:session_drain_state, state.session_id, true})
      state
    else
      maybe_notify_drain_settled(state)
    end
  end

  @spec merge_drain_mode(:settle | :now | nil, :settle | :now) :: :settle | :now
  defp merge_drain_mode(:now, _requested), do: :now
  defp merge_drain_mode(_current, requested), do: requested

  @spec pause_for_drain(state(), TurnExecution.t(), Request.t() | nil) :: state()
  defp pause_for_drain(state, completing, source_request) do
    {:ok, held} = TurnExecution.hold_completion(completing)

    state
    |> settle_task_turn(source_request, :stopped, "Session paused for daemon upgrade.")
    |> append_system_message("Session paused at tool-round boundary for daemon upgrade.", :info)
    |> notify_messages_changed()
    |> announce_turn_status(held)
    |> Map.put(:turn_execution, held)
  end

  @spec maybe_notify_drain_settled(state()) :: state()
  defp maybe_notify_drain_settled(%{drain_mode: mode, drain_reply_to: reply_to} = state)
       when mode != nil and is_pid(reply_to) do
    state = flush_persistence_for_drain(state)
    send(reply_to, {:session_drain_state, state.session_id, false})
    state
  end

  defp maybe_notify_drain_settled(state), do: state

  @spec flush_persistence_for_drain(state()) :: state()
  defp flush_persistence_for_drain(state) do
    if Persistence.enabled?(state.persistence) and Persistence.dirty?(state.persistence) and
         not save_blocked_checkpoint?(state) do
      case persist_session_transition(state) do
        {:ok, committed} -> committed
        {:error, _reason} -> state
      end
    else
      state
    end
  end

  # A round compaction that failed or had nothing to cut is tried again on the same history only
  # once the rounds since have added at least the kept span, so there is new history to summarize.
  @spec above_round_floor?(state(), non_neg_integer(), Compaction.Settings.t()) :: boolean()
  defp above_round_floor?(
         %{
           continuation: %Continuation{revision: revision},
           round_compaction_floor: {revision, floor}
         },
         tokens,
         settings
       ),
       do: tokens >= floor + settings.keep_recent_tokens

  defp above_round_floor?(_state, _tokens, _settings), do: true

  @spec put_round_compaction_floor(state()) :: state()
  defp put_round_compaction_floor(state),
    do: %{
      state
      | round_compaction_floor: {state.continuation.revision, context_estimate(state)}
    }

  # The yielded request is complete and saved. Its turn goes idle without the Stop hook or a
  # completion notice and keeps its queues and trust. A waiting model switch applies first; the
  # turn then resumes on that model, after a compaction when the history is over the threshold.
  @spec hold_for_round_compaction(state(), TurnExecution.t(), Request.t()) :: state()
  defp hold_for_round_compaction(state, completing, request) do
    {:ok, held} = TurnExecution.hold_completion(completing)
    switching? = not is_nil(state.queued_model_selection)
    state = apply_queued_model(%{state | turn_execution: held})

    if switching? and not auto_compaction_due?(state),
      do: resume_held_turn(state, request, nil),
      else: compact_held_turn(state, request)
  end

  @spec compact_held_turn(state(), Request.t()) :: state()
  defp compact_held_turn(state, request) do
    case start_compaction(state, :auto, nil, nil, {:resume, request}) do
      {:ok, started} ->
        started

      {:error, reason, unchanged} ->
        Minga.Log.info(
          :agent,
          "[Agent.Session] compaction between tool rounds skipped: #{reason}"
        )

        unchanged
        |> Map.put(:compaction_skip_revision, unchanged.continuation.revision)
        |> put_round_compaction_floor()
        |> resume_after_round_compaction(request)
    end
  end

  # Resume the same turn after round compaction without replenishing its overflow retry.
  # A switch made while it ran applies now, and the history is measured against the new window.
  @spec resume_after_round_compaction(state(), Request.t()) :: state()
  defp resume_after_round_compaction(
         %{queued_model_selection: %ModelSelection{}} = state,
         request
       ) do
    state = apply_queued_model(state)

    if is_nil(state.queued_model_selection) and auto_compaction_due?(state),
      do: compact_held_turn(state, request),
      else: resume_held_turn(state, request, @round_resume_prompt)
  end

  defp resume_after_round_compaction(state, request),
    do: resume_held_turn(state, request, @round_resume_prompt)

  # Resumes a held task with a new request. With no prompt it adds nothing and continues from the
  # completed tool results, as pi's next request after a model switch does.
  @spec resume_held_turn(state(), Request.t(), String.t() | nil) :: state()
  defp resume_held_turn(state, request, prompt) do
    with {:ok, execution} <- TurnExecution.begin_turn(state.turn_execution),
         {:reply, :ok, next} <- continue_provider_request(state, execution, prompt, :same_reply) do
      follow_resumed_request(next, request)
    else
      {:reply, {:error, reason}, next} ->
        message = "The task could not resume: #{Redaction.format_error(reason)}"

        next
        |> settle_task_turn(request, :failed, message)
        |> report_turn_error(message)

      {:error, reason} ->
        message = "The task could not resume: #{inspect(reason)}"
        Minga.Log.warning(:agent, "[Agent.Session] #{message}")

        state
        |> settle_task_turn(request, :failed, message)
    end
  end

  # The resumed request carries on the yielded one, so a task or subagent waiting for that
  # request hears when this one ends.
  @spec follow_resumed_request(state(), Request.t()) :: state()
  defp follow_resumed_request(
         %{continuation: %Continuation{active_request: %Request{request_id: resumed}}} = state,
         %Request{request_id: yielded}
       ) do
    task_turn =
      case state.task_turn do
        %TaskTurn{} = task ->
          if TaskTurn.observes?(task, yielded), do: TaskTurn.follow(task, resumed), else: task

        other ->
          other
      end

    %{state | task_turn: task_turn}
  end

  defp follow_resumed_request(state, _request), do: state

  # A finished turn with prompts queued behind it compacts first when the next request would
  # pass the threshold; the queue is sent when the compaction settles.
  @spec compact_before_queue(state(), TurnExecution.t()) :: {:ok, state()} | {:send, state()}
  defp compact_before_queue(state, completing) do
    with {:ok, held} <- TurnExecution.hold_completion(completing),
         held_state = %{state | turn_execution: held},
         {:due, true} <- {:due, auto_compaction_due?(held_state)},
         {:ok, started} <- start_compaction(held_state, :auto, nil, nil, :release_queue) do
      {:ok, announce_turn_status(started, held)}
    else
      # Not tried again on this history, as the prompt-time trigger does.
      {:error, reason, _unchanged} ->
        Minga.Log.info(
          :agent,
          "[Agent.Session] compaction before a queued prompt skipped: #{reason}"
        )

        {:send, %{state | compaction_skip_revision: state.continuation.revision}}

      _send_now ->
        {:send, state}
    end
  end

  @spec release_held_queue(state()) :: state()
  defp release_held_queue(state) do
    held = state.turn_execution

    case TurnExecution.release_queue(held) do
      {:send_next, contents, execution} ->
        authored_text = TurnExecution.queued_authored_text(held, :next_turn)
        send_queued_turn(state, contents, authored_text, execution)

      {:idle, execution} ->
        %{state | turn_execution: execution}

      {:error, :invalid_phase} ->
        state
    end
  end

  @spec dispatch_compact_failed(state(), compaction_trigger(), String.t()) :: :ok
  defp dispatch_compact_failed(%{hooks_enabled?: false}, _trigger, _message), do: :ok

  defp dispatch_compact_failed(state, trigger, message) do
    payload = CompactFailedPayload.new(state.session_id, Atom.to_string(trigger), message)
    HookDispatcher.compact_failed(lifecycle_hooks(state), CompactFailedPayload.to_map(payload))
  rescue
    e -> Minga.Log.warning(:agent, "CompactFailed hook dispatch failed: #{Exception.message(e)}")
  catch
    _, reason ->
      Minga.Log.warning(:agent, "CompactFailed hook dispatch failed: #{inspect(reason)}")
  end

  @spec dispatch_notification(state(), atom(), String.t()) :: :ok
  defp dispatch_notification(%{hooks_enabled?: false}, _trigger, _message), do: :ok

  defp dispatch_notification(state, trigger, message) do
    payload = NotificationPayload.new(state.session_id, trigger, message)

    HookDispatcher.notification(
      lifecycle_hooks(state),
      NotificationPayload.to_map(payload)
    )
  rescue
    e -> Minga.Log.warning(:agent, "Notification hook dispatch failed: #{Exception.message(e)}")
  catch
    _, reason ->
      Minga.Log.warning(:agent, "Notification hook dispatch failed: #{inspect(reason)}")
  end

  @spec dispatch_user_prompt_submit(state(), String.t() | [term()]) ::
          :ok | {:error, HookResult.t()}
  defp dispatch_user_prompt_submit(%{hooks_enabled?: false}, _content), do: :ok

  defp dispatch_user_prompt_submit(state, content) do
    payload = UserPromptSubmitPayload.new(state.session_id, content)

    HookDispatcher.user_prompt_submit(
      lifecycle_hooks(state),
      UserPromptSubmitPayload.to_map(payload)
    )
  rescue
    e ->
      Minga.Log.warning(:agent, "UserPromptSubmit hook dispatch failed: #{Exception.message(e)}")
      {:error, HookResult.dispatch_error(Exception.message(e))}
  catch
    _, caught ->
      Minga.Log.warning(:agent, "UserPromptSubmit hook dispatch failed: #{inspect(caught)}")
      {:error, HookResult.dispatch_error(inspect(caught))}
  end

  @spec extract_last_assistant_text([Message.t()]) :: String.t() | nil
  defp extract_last_assistant_text(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(fn
      {:assistant, content} when is_binary(content) -> content
      _ -> nil
    end)
  end
end
