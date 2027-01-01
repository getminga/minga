defmodule MingaAgent.Session.TurnExecution do
  @moduledoc """
  Owns one session's execution mode, runtime phase, and turn-scoped resources.

  Transitions are pure. They return the next owned value or a domain outcome; `MingaAgent.Session` remains responsible for provider calls, notifications, broadcasts, transcript updates, and persistence.
  """

  alias Minga.Project.ProtectedPaths
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.EditBoundary
  alias MingaAgent.Event
  alias MingaAgent.Question
  alias MingaAgent.Question.Pending, as: PendingQuestion
  alias MingaAgent.Question.Target, as: QuestionTarget
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.ShellRules
  alias MingaAgent.ShellRules.Rule
  alias MingaAgent.ToolApproval
  alias MingaAgent.ToolApproval.Offer
  alias MingaAgent.ToolApproval.Public, as: PublicApproval
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.SandboxPolicy.Access

  @typedoc "Execution mode, independent of whether a provider turn is active."
  @type mode :: :exec | :plan

  @typedoc "Tool trust lifetime."
  @type trust_scope :: :session | :turn

  @typedoc "Why a queued message cannot move back into the composer."
  @type recall_refusal :: :queue_content_not_recallable | :queued_images_not_recallable

  @typedoc "Prompt content admitted to steering and follow-up queues."
  @type content :: String.t() | [ReqLLM.Message.ContentPart.t()]

  @typedoc "How an active turn should admit an additional prompt."
  @type prompt_kind :: :steering | :follow_up

  @typedoc "Whether a prompt starts a turn now or joins one of the active turn's queues."
  @type prompt_admission :: {:send_now, t()} | {:queued, t()} | {:error, :prompt_queue_full}

  @type queued_input ::
          {id :: pos_integer(), revision :: pos_integer(), content(),
           [DraftSnapshot.attachment()], queued_source()}

  # `true` proves the content binary itself was authored; `nil` leaves its
  # provenance unknown. A separate string is needed only when content differs.
  @type queued_source :: String.t() | true | nil
  @type queue_receipt ::
          {id :: pos_integer(), submission_id :: String.t(), prompt_kind(),
           committed_revision :: pos_integer()}
  @type pending_inputs ::
          {next_id :: pos_integer(), [queued_input()], [queued_input()], [queue_receipt()]}
  @typedoc """
  A queued input its user removed from a queue, newest first, with the queue it left.

  It is held in memory only so the removal can be taken back (`place_queued_input/3`). It is in no queue, so it is never sent, and it is not saved with the pending inputs.
  """
  @type withdrawn_input :: {prompt_kind(), queued_input()}

  @type queue_position ::
          {:before | :after, anchor :: {pos_integer(), pos_integer()}} | :end

  @type restore_position ::
          queue_position() | {:empty_queue, anchor :: {pos_integer(), pos_integer()} | nil}

  @typedoc "A position, optionally requiring the displayed source to still be removed."
  @type queue_placement :: queue_position() | {:removed, restore_position()}
  @max_pending_inputs 32
  @max_withdrawn_inputs 8
  @max_pending_bytes 16 * 1024 * 1024
  @max_queue_receipts 64

  @typedoc "An active provider tool identified by its stable call ID."
  @type active_tool :: {tool_call_id :: String.t(), name :: String.t()}

  @typedoc """
  Provider activity within one active turn.

  `:admitting` is a turn whose first prompt was pressed and whose provider request is still being prepared. It is active: it can be stopped, and further prompts queue into it. `end_admission/1` leaves it, whether the request then starts (`begin_turn/1`) or is refused.
  """
  @type activity ::
          :admitting
          | :starting
          | :thinking
          | :completion
          | {:tool_execution, [active_tool(), ...]}

  @type interaction :: ToolApproval.t() | PendingQuestion.t() | nil

  @typedoc """
  Runtime phase. A turn has one blocking interaction slot, independent of provider activity and nonterminal errors.

  `:stopped` is inactive like `:idle`, after you stopped a running turn; the next turn leaves it. Queued input stays queued.
  """
  @type phase ::
          :idle
          | :stopped
          | {:active, activity(), interaction(), String.t() | nil}
          | {:failure, String.t()}

  @typedoc "Public status retained at the Session API boundary."
  @type status :: :idle | :stopped | :plan | :thinking | :tool_executing | :error
  @type display_status :: status() | :approval_waiting

  @typedoc "Supported approval response."
  @type approval_decision :: Offer.decision()

  @typedoc """
  How an approval is judged against trust rules and protected-path policy.

  `%{protected?: true}` refuses all session, turn, tool-name, and shell-rule trust so protected files always ask per call. `nil` means rules do not apply (the sandbox is off, approval is `:all`, or a per-tool permission decides), and only tool-name and exact-command trust count, as before rules existed. Otherwise `access` is the normalized access the command runs with and `project_rules` the rules saved for the project.
  """
  @type rule_context ::
          %{access: Access.t(), project_rules: [Rule.t()]}
          | %{protected?: boolean()}
          | %{access: Access.t(), project_rules: [Rule.t()], protected?: boolean()}
          | nil

  @typedoc "Canonical turn execution state."
  @type t :: %__MODULE__{
          mode: mode(),
          phase: phase(),
          provider_end: Event.agent_end() | nil,
          trust_levels: %{String.t() => trust_scope()},
          trust_generations: %{String.t() => SandboxPolicy.generation()},
          pending_auto_approvals: %{String.t() => trust_scope()},
          next_prompt_id: pos_integer(),
          steering_queue: [queued_input()],
          follow_up_queue: [queued_input()],
          queue_receipts: [queue_receipt()],
          withdrawn: [withdrawn_input()],
          boundaries: %{String.t() => EditBoundary.t()}
        }

  @shell_access_key_prefix "shell+access:"

  defstruct mode: :exec,
            phase: :idle,
            provider_end: nil,
            trust_levels: %{},
            trust_generations: %{},
            pending_auto_approvals: %{},
            next_prompt_id: 1,
            steering_queue: [],
            follow_up_queue: [],
            queue_receipts: [],
            withdrawn: [],
            boundaries: %{}

  @doc "Builds an idle execution state."
  @spec new(mode()) :: t()
  def new(mode \\ :exec) when mode in [:exec, :plan], do: %__MODULE__{mode: mode}

  @doc "Returns the current execution mode."
  @spec mode(t()) :: mode()
  def mode(%__MODULE__{mode: mode}), do: mode

  @doc "Returns the current runtime phase name. A stopped turn reports `:stopped`, so nothing treats it as an idle Session that may start work by itself."
  @spec phase(t()) ::
          :idle
          | :stopped
          | :admitting
          | :starting
          | :thinking
          | :approval_waiting
          | :question_waiting
          | :tool_execution
          | :completion
          | :failure
  def phase(%__MODULE__{phase: {:active, _activity, %ToolApproval{}, _error}}),
    do: :approval_waiting

  def phase(%__MODULE__{phase: {:active, _activity, %PendingQuestion{}, _error}}),
    do: :question_waiting

  def phase(%__MODULE__{phase: {:active, activity, nil, _error}}),
    do: activity_phase(activity)

  def phase(%__MODULE__{phase: {:failure, _message}}), do: :failure
  def phase(%__MODULE__{phase: :idle}), do: :idle
  def phase(%__MODULE__{phase: :stopped}), do: :stopped

  @doc "Derives the stable public Session status."
  @spec status(t()) :: status()
  def status(%__MODULE__{mode: :plan}), do: :plan
  def status(%__MODULE__{phase: :idle}), do: :idle
  def status(%__MODULE__{phase: :stopped}), do: :stopped

  def status(%__MODULE__{phase: {:active, _activity, _approval, message}})
      when is_binary(message),
      do: :error

  def status(%__MODULE__{phase: {:active, activity, _approval, nil}}),
    do: activity_status(activity)

  def status(%__MODULE__{phase: {:failure, _message}}), do: :error

  @doc "Projects authoritative approval waiting without changing execution status."
  @spec display_status(t()) :: display_status()
  def display_status(%__MODULE__{phase: {:active, _activity, %ToolApproval{}, _error}}),
    do: :approval_waiting

  def display_status(%__MODULE__{} = execution), do: status(execution)

  @doc "Projects foreground values, preserving an absent runtime, without querying a Session."
  @spec display_status(status() | nil, PublicApproval.t() | nil) :: display_status() | nil
  def display_status(_raw_status, %PublicApproval{}), do: :approval_waiting
  def display_status(raw_status, nil), do: raw_status

  @doc "Returns true once `AgentEnd` arrived while active provider tools remained unsettled."
  @spec provider_ended?(t()) :: boolean()
  def provider_ended?(%__MODULE__{provider_end: %Event.AgentEnd{}}), do: true
  def provider_ended?(%__MODULE__{}), do: false

  @doc "Returns true while provider work belongs to the current turn."
  @spec active?(t()) :: boolean()
  def active?(%__MODULE__{phase: {:active, _activity, _approval, _error}}), do: true
  def active?(%__MODULE__{}), do: false

  @doc "Returns the current pending approval, if any."
  @spec pending_approval(t()) :: ToolApproval.t() | nil
  def pending_approval(%__MODULE__{
        phase: {:active, _activity, %ToolApproval{} = approval, _error}
      }),
      do: approval

  def pending_approval(%__MODULE__{}), do: nil

  @doc "Returns the current question and its tool call identity without changing the turn."
  @spec pending_question(t()) :: PendingQuestion.t() | nil
  def pending_question(%__MODULE__{phase: {:active, _, %PendingQuestion{} = wait, _}}),
    do: wait

  def pending_question(%__MODULE__{}), do: nil

  @doc "Returns the current error message, if any."
  @spec error(t()) :: String.t() | nil
  def error(%__MODULE__{phase: {:active, _activity, _approval, message}})
      when is_binary(message),
      do: message

  def error(%__MODULE__{phase: {:failure, message}}), do: message
  def error(%__MODULE__{}), do: nil

  @doc "Returns active tools in provider start order."
  @spec active_tools(t()) :: [active_tool()]
  def active_tools(%__MODULE__{
        phase: {:active, {:tool_execution, tools}, _approval, _error}
      }),
      do: tools

  def active_tools(%__MODULE__{}), do: []

  @doc "Returns the most recently started active tool name."
  @spec active_tool_name(t()) :: String.t() | nil
  def active_tool_name(%__MODULE__{
        phase: {:active, {:tool_execution, tools}, _approval, _error}
      }) do
    # The collection preserves provider start order and stays bounded by active tool calls.
    # credo:disable-for-next-line ExSlop.Check.Refactor.ListLast
    case List.last(tools) do
      {_id, name} -> name
      nil -> nil
    end
  end

  def active_tool_name(%__MODULE__{}), do: nil

  @doc "Returns the name for one active tool call."
  @spec tool_name(t(), String.t()) :: {:ok, String.t()} | {:error, :tool_not_active}
  def tool_name(
        %__MODULE__{phase: {:active, {:tool_execution, tools}, _approval, _error}},
        tool_call_id
      )
      when is_binary(tool_call_id) do
    case List.keyfind(tools, tool_call_id, 0) do
      {_id, name} -> {:ok, name}
      nil -> {:error, :tool_not_active}
    end
  end

  def tool_name(%__MODULE__{}, tool_call_id) when is_binary(tool_call_id),
    do: {:error, :tool_not_active}

  @doc """
  Begins admitting a prompt from an inactive state, while the provider prepares its request.

  The turn is active from here, so a Stop ends it and a further prompt queues into it.
  """
  @spec begin_admission(t()) :: {:ok, t()} | {:error, :turn_active}
  def begin_admission(%__MODULE__{phase: inactive} = execution)
      when inactive in [:idle, :stopped],
      do: {:ok, activate(execution, :admitting)}

  def begin_admission(%__MODULE__{phase: {:failure, _message}} = execution),
    do: {:ok, activate(execution, :admitting)}

  def begin_admission(%__MODULE__{phase: {:active, _activity, _approval, _error}}),
    do: {:error, :turn_active}

  @doc """
  Ends an admission once the provider has answered: the execution is idle again and keeps every input queued meanwhile. The caller then begins the turn (`begin_turn/1`) or reports the refusal.
  """
  @spec end_admission(t()) :: {:ok, t()} | {:error, :not_admitting}
  def end_admission(%__MODULE__{phase: {:active, :admitting, nil, _error}} = execution),
    do: {:ok, %{execution | phase: :idle, provider_end: nil}}

  def end_admission(%__MODULE__{}), do: {:error, :not_admitting}

  @doc "Begins a provider turn from an inactive state."
  @spec begin_turn(t()) :: {:ok, t()} | {:error, :turn_active}
  def begin_turn(%__MODULE__{phase: inactive} = execution) when inactive in [:idle, :stopped],
    do: {:ok, activate(execution, :starting)}

  def begin_turn(%__MODULE__{phase: {:failure, _message}} = execution),
    do: {:ok, activate(execution, :starting)}

  def begin_turn(%__MODULE__{phase: {:active, _activity, _approval, _error}}),
    do: {:error, :turn_active}

  @doc "Continues a stopped turn; rejects idle, failed, and active phases."
  @spec continue_turn(t()) :: {:ok, t()} | {:error, :turn_active | :turn_not_stopped}
  def continue_turn(%__MODULE__{phase: :stopped} = execution),
    do: {:ok, activate(execution, :starting)}

  def continue_turn(%__MODULE__{phase: {:active, _activity, _approval, _error}}),
    do: {:error, :turn_active}

  def continue_turn(%__MODULE__{}),
    do: {:error, :turn_not_stopped}

  @doc "Returns whether the provider still owes a start, even if an interaction covers it."
  @spec awaiting_provider_start?(t()) :: boolean()
  def awaiting_provider_start?(%__MODULE__{phase: {:active, :starting, _interaction, _error}}),
    do: true

  def awaiting_provider_start?(%__MODULE__{}), do: false

  @doc "Accepts the provider's turn-start event."
  @spec provider_started(t()) :: {:ok, t()} | {:error, :invalid_phase}
  def provider_started(%__MODULE__{phase: {:active, :starting, nil, _error}} = execution),
    do: {:ok, activate(execution, :thinking)}

  def provider_started(%__MODULE__{}),
    do: {:error, :invalid_phase}

  @doc "Moves an active turn into approval waiting."
  @spec request_approval(t(), ToolApproval.t()) :: {:accepted, t()} | :rejected
  def request_approval(
        %__MODULE__{phase: {:active, activity, nil, error}} = execution,
        %ToolApproval{} = approval
      ),
      do: {:accepted, %{execution | phase: {:active, activity, approval, error}}}

  def request_approval(%__MODULE__{}, %ToolApproval{}), do: :rejected

  @doc "Installs an admitted clarification when the active turn has no blocking interaction."
  @spec request_question(t(), PendingQuestion.t()) ::
          {:ok, t()} | {:error, :turn_not_active | :interaction_pending}
  def request_question(
        %__MODULE__{phase: {:active, activity, nil, error}, provider_end: nil} = execution,
        %PendingQuestion{} = wait
      )
      when activity == :thinking or
             (is_tuple(activity) and elem(activity, 0) == :tool_execution),
      do: {:ok, %{execution | phase: {:active, activity, wait, error}}}

  def request_question(
        %__MODULE__{phase: {:active, _, %_{}, _}, provider_end: nil},
        %PendingQuestion{}
      ),
      do: {:error, :interaction_pending}

  def request_question(%__MODULE__{}, %PendingQuestion{}), do: {:error, :turn_not_active}

  @doc "Resolves only the named question. Invalid answers leave the wait active."
  @spec resolve_question(t(), QuestionTarget.t(), Question.response()) ::
          {:ok, PendingQuestion.t(), Question.outcome(), t()}
          | {:error, :question_not_found | :invalid_answer}
  def resolve_question(
        %__MODULE__{phase: {:active, activity, %PendingQuestion{target: target} = wait, error}} =
          execution,
        target,
        response
      ) do
    with {:ok, outcome} <- Question.resolve(wait.question, response) do
      {:ok, wait, outcome, %{execution | phase: {:active, activity, nil, error}}}
    end
  end

  def resolve_question(%__MODULE__{}, _target, _response), do: {:error, :question_not_found}

  @doc "Withdraws a question without treating interruption as an answer or cancellation."
  @spec interrupt_question(t()) :: {:interrupted, PendingQuestion.t(), t()} | :no_question
  def interrupt_question(
        %__MODULE__{phase: {:active, activity, %PendingQuestion{} = wait, error}} = execution
      ),
      do: {:interrupted, wait, %{execution | phase: {:active, activity, nil, error}}}

  def interrupt_question(%__MODULE__{}), do: :no_question

  @doc "Withdraws only an external provider question without touching a native `ask_user` wait."
  @spec interrupt_provider_question(t()) ::
          {:interrupted, PendingQuestion.t(), t()} | :no_question
  def interrupt_provider_question(
        %__MODULE__{
          phase: {:active, activity, %PendingQuestion{reply_to: {:provider, _, _}} = wait, error}
        } = execution
      ),
      do: {:interrupted, wait, %{execution | phase: {:active, activity, nil, error}}}

  def interrupt_provider_question(%__MODULE__{}), do: :no_question

  @doc "Records `AgentEnd` arriving while provider tools are active, retiring a pending provider question, preserving the terminal event, and fencing further admissions."
  @spec record_provider_end(t(), Event.agent_end()) ::
          {:interrupted, PendingQuestion.t(), t()} | {:ok, t()}
  def record_provider_end(
        %__MODULE__{provider_end: %Event.AgentEnd{}} = execution,
        %Event.AgentEnd{}
      ),
      do: {:ok, execution}

  def record_provider_end(
        %__MODULE__{
          phase:
            {:active, {:tool_execution, _tools} = activity,
             %PendingQuestion{reply_to: {:provider, _, _}} = wait, error}
        } = execution,
        %Event.AgentEnd{} = ended
      ) do
    {:interrupted, wait,
     %{execution | phase: {:active, activity, nil, error}, provider_end: ended}}
  end

  def record_provider_end(
        %__MODULE__{phase: {:active, {:tool_execution, _tools}, %PendingQuestion{}, _error}} =
          execution,
        %Event.AgentEnd{}
      ),
      do: {:ok, execution}

  def record_provider_end(
        %__MODULE__{phase: {:active, {:tool_execution, _tools}, _interaction, _error}} = execution,
        %Event.AgentEnd{} = ended
      ),
      do: {:ok, %{execution | provider_end: ended}}

  def record_provider_end(%__MODULE__{} = execution, %Event.AgentEnd{}), do: {:ok, execution}

  @doc "Consumes a deferred `AgentEnd` once all active provider tools have settled."
  @spec take_provider_end(t()) :: {:ok, Event.agent_end(), t()} | :none
  def take_provider_end(
        %__MODULE__{
          phase: {:active, :thinking, _interaction, _error},
          provider_end: %Event.AgentEnd{} = ended
        } = execution
      ),
      do: {:ok, ended, %{execution | provider_end: nil}}

  def take_provider_end(%__MODULE__{}), do: :none

  @doc "Withdraws a pending approval without resolving or trusting it."
  @spec interrupt_approval(t()) :: {:interrupted, ToolApproval.t(), t()} | :no_approval
  def interrupt_approval(
        %__MODULE__{phase: {:active, activity, %ToolApproval{} = approval, error}} = execution
      ),
      do: {:interrupted, approval, %{execution | phase: {:active, activity, nil, error}}}

  def interrupt_approval(%__MODULE__{}), do: :no_approval

  @doc """
  Resolves the matching pending approval and restores the active runtime phase.

  `generation` is the current sandbox policy generation. A card shown under another generation is not resolved (`:policy_changed`) unless the answer is `:reject`: what it showed, and what it would grant, no longer describe the settings commands run under.
  """
  @spec resolve_approval(t(), String.t(), approval_decision(), SandboxPolicy.generation() | nil) ::
          {:ok, ToolApproval.t(), t()}
          | {:error,
             :approval_not_found | :no_pending_approval | :decision_not_offered | :policy_changed}
  def resolve_approval(execution, approval_id, decision, generation \\ nil)

  def resolve_approval(
        %__MODULE__{
          phase: {:active, activity, %ToolApproval{} = approval, error}
        } = execution,
        approval_id,
        decision,
        generation
      )
      when is_binary(approval_id) and is_atom(decision) do
    cond do
      approval.tool_call_id != approval_id ->
        {:error, :approval_not_found}

      decision != :reject and approval.policy_generation not in [nil, generation] ->
        {:error, :policy_changed}

      Offer.offered?(approval.offer, decision) ->
        resolve_matching_approval(execution, activity, approval, error, approval_id, decision)

      true ->
        {:error, :decision_not_offered}
    end
  end

  def resolve_approval(%__MODULE__{}, _approval_id, _decision, _generation),
    do: {:error, :no_pending_approval}

  @doc "Records a trusted approval in starting, thinking, or tool execution without disturbing an unrelated pending approval."
  @spec auto_approve(t(), Event.ToolApproval.t(), trust_scope()) ::
          {:approved, ToolApproval.t(), t()} | {:rejected, ToolApproval.t()}
  def auto_approve(
        %__MODULE__{phase: {:active, activity, interaction, _error}} = execution,
        %Event.ToolApproval{} = event,
        scope
      )
      when scope in [:session, :turn] and
             (is_nil(interaction) or is_struct(interaction, ToolApproval)) and
             (activity in [:starting, :thinking] or
                (is_tuple(activity) and elem(activity, 0) == :tool_execution)) do
    next = %{
      execution
      | pending_auto_approvals:
          Map.put(execution.pending_auto_approvals, event.tool_call_id, scope)
    }

    {:approved, approval_from_event(event), next}
  end

  def auto_approve(%__MODULE__{}, %Event.ToolApproval{} = event, _scope),
    do: {:rejected, approval_from_event(event)}

  @doc "Starts one tool after provider start when no blocking interaction is pending, recording its stable identity."
  @spec tool_started(t(), Event.ToolStart.t()) ::
          {:ok, trust_scope() | nil, t()} | {:error, :invalid_phase | :tool_already_active}
  def tool_started(
        %__MODULE__{
          phase: {:active, {:tool_execution, tools}, nil, error},
          provider_end: nil
        } = execution,
        %Event.ToolStart{} = event
      ),
      do: start_tool(execution, tools, nil, error, event)

  def tool_started(
        %__MODULE__{phase: {:active, activity, nil, error}, provider_end: nil} = execution,
        %Event.ToolStart{} = event
      )
      when activity in [:thinking, :completion],
      do: start_tool(execution, [], nil, error, event)

  def tool_started(
        %__MODULE__{
          phase:
            {:active, {:tool_execution, tools},
             %PendingQuestion{reply_to: {:provider, _, _}} = question, error},
          provider_end: nil
        } = execution,
        %Event.ToolStart{} = event
      ),
      do: start_tool(execution, tools, question, error, event)

  def tool_started(
        %__MODULE__{
          phase:
            {:active, :thinking, %PendingQuestion{reply_to: {:provider, _, _}} = question, error},
          provider_end: nil
        } = execution,
        %Event.ToolStart{} = event
      ),
      do: start_tool(execution, [], question, error, event)

  def tool_started(%__MODULE__{}, %Event.ToolStart{}),
    do: {:error, :invalid_phase}

  @doc "Completes one matching active tool and rejects stale or duplicate completions."
  @spec tool_completed(t(), Event.ToolEnd.t()) ::
          {:ok, t()} | {:error, :tool_not_active}
  def tool_completed(
        %__MODULE__{
          phase: {:active, {:tool_execution, tools}, approval, error}
        } = execution,
        %Event.ToolEnd{} = event
      ) do
    case List.keytake(tools, event.tool_call_id, 0) do
      {{_id, _name}, remaining} ->
        next = %{
          execution
          | phase: {:active, completed_tool_activity(remaining), approval, error},
            pending_auto_approvals:
              Map.delete(execution.pending_auto_approvals, event.tool_call_id)
        }

        {:ok, next}

      nil ->
        {:error, :tool_not_active}
    end
  end

  def tool_completed(%__MODULE__{}, %Event.ToolEnd{}),
    do: {:error, :tool_not_active}

  @doc "Admits a prompt by starting an inactive turn or queueing behind an active turn."
  @spec admit_prompt(t(), prompt_kind(), content()) :: prompt_admission()
  @spec admit_prompt(t(), prompt_kind(), content(), String.t() | nil) :: prompt_admission()
  def admit_prompt(execution, kind, content, authored_text \\ nil)

  def admit_prompt(
        %__MODULE__{phase: {:active, _activity, _approval, _error}} = execution,
        kind,
        content,
        authored_text
      )
      when kind in [:steering, :follow_up] do
    queue_active_prompt(execution, kind, content, authored_text)
  end

  def admit_prompt(%__MODULE__{} = execution, kind, _content, _authored_text)
      when kind in [:steering, :follow_up] do
    {:ok, next} = begin_turn(execution)
    {:send_now, next}
  end

  @doc "Queues independent input only while a turn is active."
  @spec queue_active_prompt(t(), prompt_kind(), content(), String.t() | nil) ::
          {:queued, t()} | {:error, :prompt_queue_full | :turn_not_active}
  def queue_active_prompt(
        %__MODULE__{phase: {:active, _, _, _}} = execution,
        kind,
        content,
        authored_text
      )
      when kind in [:steering, :follow_up],
      do: queue_prompt(execution, kind, content, [], authored_text)

  def queue_active_prompt(%__MODULE__{}, _kind, _content, _authored_text),
    do: {:error, :turn_not_active}

  @doc "Recognizes an original admission before checking the current queue fence or turn."
  @spec queued_submission(t(), pos_integer(), String.t()) ::
          {:queued, queue_receipt()} | :new | {:error, :queue_submission_stale}
  def queued_submission(%__MODULE__{} = execution, expected, submission_id) do
    case List.keyfind(execution.queue_receipts, submission_id, 1) do
      {^expected, ^submission_id, _kind, _revision} = receipt -> {:queued, receipt}
      nil when expected == execution.next_prompt_id -> :new
      _old -> {:error, :queue_submission_stale}
    end
  end

  @doc "Queues one exact active-turn submission and retains its original receipt."
  @spec admit_queued_submission(
          t(),
          prompt_kind(),
          content(),
          pos_integer(),
          {String.t(), pos_integer()},
          [DraftSnapshot.attachment()],
          String.t() | nil
        ) ::
          {:ok, queue_receipt(), t()}
          | {:queued, queue_receipt()}
          | {:error,
             :queue_submission_stale
             | :queue_receipts_full
             | :prompt_queue_full
             | :turn_not_active}
  def admit_queued_submission(
        %__MODULE__{} = execution,
        kind,
        content,
        expected,
        {submission_id, committed_revision},
        attachments \\ [],
        source \\ nil
      ) do
    with :new <- queued_submission(execution, expected, submission_id),
         true <- active?(execution) || {:error, :turn_not_active},
         :ok <- available_receipt_slot(execution.queue_receipts),
         {:queued, queued} <- queue_prompt(execution, kind, content, attachments, source) do
      receipt = {expected, submission_id, kind, committed_revision}
      {:ok, receipt, %{queued | queue_receipts: [receipt | queued.queue_receipts]}}
    end
  end

  @spec available_receipt_slot([queue_receipt()]) :: :ok | {:error, :queue_receipts_full}
  defp available_receipt_slot(receipts) do
    if Enum.count_until(receipts, @max_queue_receipts) == @max_queue_receipts,
      do: {:error, :queue_receipts_full},
      else: :ok
  end

  @doc "Retires only a receipt the original caller confirmed it received."
  @spec confirm_queue_receipt(t(), queue_receipt()) :: {:ok, t()} | :unchanged
  def confirm_queue_receipt(%__MODULE__{} = execution, {id, _, _, _} = receipt) do
    case List.keytake(execution.queue_receipts, id, 0) do
      {^receipt, remaining} -> {:ok, %{execution | queue_receipts: remaining}}
      _other -> :unchanged
    end
  end

  @type queued_edit ::
          :remove | {:replace_text, String.t()} | {:replace_prompt, String.t(), content()}
  @type queued_edit_error ::
          :already_consumed
          | :queued_input_not_found
          | :stale_queue_revision
          | :prompt_queue_full
          | :invalid_queue_text
          | :queue_content_not_recallable
          | :queued_images_not_recallable

  @doc "Changes a single pending entry at the displayed revision without moving other inputs."
  @spec change_queued_input(t(), pos_integer(), pos_integer(), queued_edit()) ::
          {:ok, t()} | {:error, queued_edit_error()}
  def change_queued_input(%__MODULE__{} = execution, id, revision, operation) do
    with {:ok, field, queue, entry} <- find_pending_entry(execution, id),
         {:ok, updated} <- change_queue_entry(queue, entry, revision, operation) do
      next = %{execution | field => updated}

      if pending_size_allowed?(next),
        do: {:ok, keep_removed(next, field, entry, operation)},
        else: {:error, :prompt_queue_full}
    end
  end

  @type queue_place_error ::
          :already_consumed
          | :queued_input_not_found
          | :stale_queue_revision
          | :not_removed
          | :anchor_gone
          | :different_queue
          | :destination_changed
          | :prompt_queue_full

  @doc """
  Puts a queued input at a place in its own queue, at the displayed revision.

  A pending input moves. An input its user removed goes back into the queue it left with a new revision. Both the source and its anchor must match the displayed revisions. A cross-queue anchor is allowed only when restoring into a queue that was displayed empty and is still empty. Nothing changes on a refusal.
  """
  @spec place_queued_input(t(), {pos_integer(), pos_integer()}, queue_placement()) ::
          {:ok, t()} | {:error, queue_place_error()}
  def place_queued_input(%__MODULE__{} = execution, identity, {:removed, position}),
    do: place_queued_input(execution, identity, position, :withdrawn)

  def place_queued_input(%__MODULE__{} = execution, identity, position),
    do: place_queued_input(execution, identity, position, :either)

  @spec place_queued_input(
          t(),
          {pos_integer(), pos_integer()},
          restore_position(),
          :either | :withdrawn
        ) ::
          {:ok, t()} | {:error, queue_place_error()}
  defp place_queued_input(execution, {id, revision} = identity, placement, source) do
    case find_pending_entry(execution, id) do
      {:ok, _field, _queue, _entry} when source == :withdrawn ->
        {:error, :not_removed}

      {:ok, field, queue, {^id, ^revision, _, _, _} = entry} ->
        move_pending_input(execution, field, queue, entry, placement)

      {:ok, _field, _queue, _changed} ->
        {:error, :stale_queue_revision}

      {:error, _reason} = not_pending ->
        place_withdrawn_input(execution, identity, placement, not_pending)
    end
  end

  @spec move_pending_input(
          t(),
          :steering_queue | :follow_up_queue,
          [queued_input()],
          queued_input(),
          restore_position()
        ) :: {:ok, t()} | {:error, queue_place_error()}
  # A pending input placed beside itself stays where it is.
  defp move_pending_input(
         execution,
         _field,
         _queue,
         {id, revision, _, _, _},
         {side, {id, anchor_revision}}
       )
       when side in [:before, :after] do
    if revision == anchor_revision, do: {:ok, execution}, else: {:error, :stale_queue_revision}
  end

  defp move_pending_input(execution, field, queue, {id, _, _, _, _} = entry, placement) do
    %{execution | field => List.keydelete(queue, id, 0)}
    |> place_in_queue(queue_kind(field), entry, placement)
  end

  @spec place_withdrawn_input(
          t(),
          {pos_integer(), pos_integer()},
          restore_position(),
          {:error, :already_consumed | :queued_input_not_found}
        ) :: {:ok, t()} | {:error, queue_place_error()}
  defp place_withdrawn_input(execution, {id, revision}, placement, not_pending) do
    case Enum.find(execution.withdrawn, fn {_kind, entry} -> elem(entry, 0) == id end) do
      nil ->
        not_pending

      {kind, {^id, ^revision, _, _, _} = entry} = found ->
        entry = put_elem(entry, 1, revision + 1)

        with {:ok, placed} <- place_in_queue(execution, kind, entry, placement) do
          {:ok, %{placed | withdrawn: List.delete(execution.withdrawn, found)}}
        end

      {_kind, _changed} ->
        {:error, :stale_queue_revision}
    end
  end

  @spec place_in_queue(t(), prompt_kind(), queued_input(), restore_position()) ::
          {:ok, t()} | {:error, queue_place_error()}
  defp place_in_queue(execution, kind, entry, placement) do
    with {:ok, placed} <- insert_placed(execution, kind, entry, placement) do
      if pending_size_allowed?(placed), do: {:ok, placed}, else: {:error, :prompt_queue_full}
    end
  end

  @doc """
  Withdraws one pending input at the displayed revision so it can be sent immediately as a new turn.

  Both `:steering` and `:follow_up` entries can be withdrawn; remaining queued inputs keep their order. Nothing changes on a refusal.
  """
  @spec send_queued_now(t(), {pos_integer(), pos_integer()}) ::
          {:ok, queued_input(), t()}
          | {:error, :already_consumed | :queued_input_not_found | :stale_queue_revision}
  def send_queued_now(%__MODULE__{} = execution, {id, revision}) do
    case find_pending_entry(execution, id) do
      {:ok, field, queue, {^id, ^revision, _, _, _} = entry} ->
        {:ok, entry, %{execution | field => List.keydelete(queue, id, 0)}}

      {:ok, _field, _queue, _changed} ->
        {:error, :stale_queue_revision}

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Moves one pending input out of its queue and into the composer draft, at the displayed revision.

  It is `recall_draft/2` for a single input: its text goes before the draft's text and its attachments join the draft's. The input leaves the queue for good; it is not kept as a removed input.
  """
  @spec recall_queued_input(t(), {pos_integer(), pos_integer()}, DraftSnapshot.t() | nil) ::
          {:ok, DraftSnapshot.t(), t()} | {:error, term()}
  def recall_queued_input(%__MODULE__{} = execution, {id, revision}, draft) do
    case find_pending_entry(execution, id) do
      {:ok, field, queue, {^id, ^revision, _, _, _} = entry} ->
        with {:ok, text, attachments} <- recall_inputs([entry], [], []),
             {:ok, restored} <- DraftSnapshot.prepend_recalled(draft, text, attachments) do
          {:ok, restored, %{execution | field => List.keydelete(queue, id, 0)}}
        end

      {:ok, _field, _queue, _changed} ->
        {:error, :stale_queue_revision}

      {:error, _reason} = error ->
        error
    end
  end

  @doc "Returns the inputs their user removed and can still put back, newest first, each with the queue it left."
  @spec withdrawn_inputs(t()) :: [withdrawn_input()]
  def withdrawn_inputs(%__MODULE__{withdrawn: withdrawn}), do: withdrawn

  # A removed input is kept, newest first, so the removal can be taken back. The oldest ones fall off the end.
  @spec keep_removed(t(), :steering_queue | :follow_up_queue, queued_input(), queued_edit()) ::
          t()
  defp keep_removed(execution, field, entry, :remove) do
    withdrawn = bound_withdrawn([{queue_kind(field), entry} | execution.withdrawn])
    %{execution | withdrawn: withdrawn}
  end

  defp keep_removed(execution, _field, _entry, _operation), do: execution

  @spec bound_withdrawn([withdrawn_input()]) :: [withdrawn_input()]
  defp bound_withdrawn(withdrawn) do
    kept = Enum.take(withdrawn, @max_withdrawn_inputs)

    if :erlang.external_size(kept) <= @max_pending_bytes or kept == [],
      do: kept,
      else: kept |> Enum.drop(-1) |> bound_withdrawn()
  end

  @spec queue_kind(:steering_queue | :follow_up_queue) :: prompt_kind()
  defp queue_kind(:steering_queue), do: :steering
  defp queue_kind(:follow_up_queue), do: :follow_up

  @spec queue_field(prompt_kind()) :: :steering_queue | :follow_up_queue
  defp queue_field(:steering), do: :steering_queue
  defp queue_field(:follow_up), do: :follow_up_queue

  @spec insert_placed(t(), prompt_kind(), queued_input(), restore_position()) ::
          {:ok, t()} | {:error, queue_place_error()}
  defp insert_placed(execution, kind, entry, :end) do
    field = queue_field(kind)
    {:ok, %{execution | field => List.insert_at(Map.fetch!(execution, field), -1, entry)}}
  end

  defp insert_placed(execution, kind, entry, {side, {anchor_id, revision}})
       when side in [:before, :after] do
    field = queue_field(kind)
    queue = Map.fetch!(execution, field)

    case Enum.find_index(queue, &match?({^anchor_id, ^revision, _, _, _}, &1)) do
      nil ->
        {:error, missing_anchor(execution, field, anchor_id)}

      index ->
        {:ok, %{execution | field => List.insert_at(queue, placed_index(index, side), entry)}}
    end
  end

  defp insert_placed(execution, kind, entry, {:empty_queue, anchor}) do
    field = queue_field(kind)

    with :ok <- validate_restore_anchor(execution, anchor) do
      case Map.fetch!(execution, field) do
        [] -> {:ok, %{execution | field => [entry]}}
        [_ | _] -> {:error, :destination_changed}
      end
    end
  end

  @spec validate_restore_anchor(t(), {pos_integer(), pos_integer()} | nil) ::
          :ok | {:error, :anchor_gone | :stale_queue_revision}
  defp validate_restore_anchor(_execution, nil), do: :ok

  defp validate_restore_anchor(execution, {id, revision}) do
    case find_pending_entry(execution, id) do
      {:ok, _field, _queue, {^id, ^revision, _, _, _}} -> :ok
      {:ok, _field, _queue, _changed} -> {:error, :stale_queue_revision}
      {:error, _reason} -> {:error, :anchor_gone}
    end
  end

  @spec placed_index(non_neg_integer(), :before | :after) :: non_neg_integer()
  defp placed_index(index, :before), do: index
  defp placed_index(index, :after), do: index + 1

  @spec missing_anchor(t(), :steering_queue | :follow_up_queue, pos_integer()) ::
          :anchor_gone | :different_queue | :stale_queue_revision
  defp missing_anchor(execution, field, anchor_id) do
    case find_pending_entry(execution, anchor_id) do
      {:ok, ^field, _queue, _entry} -> :stale_queue_revision
      {:ok, _other_field, _queue, _entry} -> :different_queue
      {:error, _reason} -> :anchor_gone
    end
  end

  @doc "Reads editable source only at the displayed pending revision."
  @spec queued_editable_text(t(), pos_integer(), pos_integer()) ::
          {:ok, String.t()} | {:error, term()}
  def queued_editable_text(%__MODULE__{} = execution, id, revision) do
    case find_pending_entry(execution, id) do
      {:ok, _field, _queue, {^id, ^revision, content, attachments, source}} ->
        with {:ok, text} <- recall_editable_text(source, content, attachments),
             do: {:ok, IO.iodata_to_binary(text)}

      {:ok, _field, _queue, _changed} ->
        {:error, :stale_queue_revision}

      {:error, _reason} = error ->
        error
    end
  end

  @spec find_pending_entry(t(), pos_integer()) ::
          {:ok, :steering_queue | :follow_up_queue, [queued_input()], queued_input()}
          | {:error, :already_consumed | :queued_input_not_found}
  defp find_pending_entry(execution, id) do
    case List.keyfind(execution.steering_queue, id, 0) do
      nil -> find_follow_up_entry(execution, id)
      entry -> {:ok, :steering_queue, execution.steering_queue, entry}
    end
  end

  @spec find_follow_up_entry(t(), pos_integer()) ::
          {:ok, :follow_up_queue, [queued_input()], queued_input()}
          | {:error, :already_consumed | :queued_input_not_found}
  defp find_follow_up_entry(execution, id) do
    case List.keyfind(execution.follow_up_queue, id, 0) do
      nil when id < execution.next_prompt_id -> {:error, :already_consumed}
      nil -> {:error, :queued_input_not_found}
      entry -> {:ok, :follow_up_queue, execution.follow_up_queue, entry}
    end
  end

  @spec change_queue_entry([queued_input()], queued_input(), pos_integer(), queued_edit()) ::
          {:ok, [queued_input()]} | {:error, :stale_queue_revision | :invalid_queue_text}
  defp change_queue_entry(queue, {id, revision, _, _, _}, revision, :remove),
    do: {:ok, List.keydelete(queue, id, 0)}

  defp change_queue_entry(
         queue,
         {id, revision, content, refs, source},
         revision,
         {:replace_text, text}
       ) do
    if byte_size(text) <= @max_pending_bytes and String.valid?(text) do
      replacement = replace_queued_text(content, text)
      editable = if is_nil(source), do: nil, else: queue_source(replacement, text)
      entry = {id, revision + 1, replacement, refs, editable}
      {:ok, List.keyreplace(queue, id, 0, entry)}
    else
      {:error, :invalid_queue_text}
    end
  end

  defp change_queue_entry(
         queue,
         {id, revision, content, refs, _source},
         revision,
         {:replace_prompt, text, resolved}
       ) do
    with true <-
           (byte_size(text) <= @max_pending_bytes and String.valid?(text)) ||
             {:error, :invalid_queue_text},
         {:ok, replacement} <- replace_prompt_content(content, refs, resolved) do
      entry = {id, revision + 1, replacement, refs, queue_source(replacement, text)}
      {:ok, List.keyreplace(queue, id, 0, entry)}
    end
  end

  defp change_queue_entry(_queue, _entry, _revision, _operation),
    do: {:error, :stale_queue_revision}

  @spec replace_queued_text(content(), String.t()) :: content()
  defp replace_queued_text(content, text) when is_binary(content), do: text

  defp replace_queued_text([%ReqLLM.Message.ContentPart{type: :text} = head | rest], text),
    do: [%{head | text: text} | rest]

  defp replace_queued_text(parts, text), do: [ReqLLM.Message.ContentPart.text(text) | parts]

  @spec replace_prompt_content(content(), [DraftSnapshot.attachment()], content()) ::
          {:ok, content()} | {:error, :queue_content_not_recallable}
  defp replace_prompt_content(_old, [], resolved), do: {:ok, resolved}

  defp replace_prompt_content(old, attachments, resolved) when is_list(old) do
    count = length(attachments)

    if length(old) >= count do
      suffix = Enum.take(old, -count)

      parts =
        if is_binary(resolved), do: [ReqLLM.Message.ContentPart.text(resolved)], else: resolved

      {:ok, parts ++ suffix}
    else
      {:error, :queue_content_not_recallable}
    end
  end

  defp replace_prompt_content(_old, _attachments, _resolved),
    do: {:error, :queue_content_not_recallable}

  @doc "Transfers pending inputs to a candidate draft without dropping captured attachments or non-text input."
  @spec recall_draft(t(), DraftSnapshot.t() | nil) ::
          {:ok, DraftSnapshot.t(), t()} | {:error, term()}
  def recall_draft(%__MODULE__{steering_queue: [], follow_up_queue: []}, _draft),
    do: {:error, :no_pending_inputs}

  def recall_draft(%__MODULE__{} = execution, draft) do
    with {:ok, text, attachments} <-
           recall_inputs(execution.steering_queue ++ execution.follow_up_queue, [], []),
         {:ok, restored} <- DraftSnapshot.prepend_recalled(draft, text, attachments) do
      {:ok, restored, clear_queue_values(execution)}
    end
  end

  @spec recall_inputs([queued_input()], [iodata()], [[DraftSnapshot.attachment()]]) ::
          {:ok, iodata(), [DraftSnapshot.attachment()]} | {:error, recall_refusal()}
  defp recall_inputs([], text, attachments),
    do:
      {:ok, text |> Enum.reverse() |> Enum.intersperse("\n\n"),
       Enum.concat(Enum.reverse(attachments))}

  defp recall_inputs([{_id, _revision, content, attachments, source} | rest], text, retained) do
    with {:ok, editable} <- recall_editable_text(source, content, attachments) do
      text = if IO.iodata_length(editable) == 0, do: text, else: [editable | text]
      recall_inputs(rest, text, [attachments | retained])
    end
  end

  @spec recall_editable_text(queued_source(), content(), [DraftSnapshot.attachment()]) ::
          {:ok, iodata()} | {:error, recall_refusal()}
  # A queued message with images keeps them only in its content; its source has their
  # labels. Moving it into the composer would leave the labels without the images, so it
  # stays queued, where it still sends with them.
  defp recall_editable_text(source, content, _attachments) when is_binary(source) do
    if carries_image?(content), do: {:error, :queued_images_not_recallable}, else: {:ok, source}
  end

  defp recall_editable_text(true, text, []), do: {:ok, text}

  defp recall_editable_text(nil, content, attachments),
    do: recall_editable_text(content, attachments)

  @spec carries_image?(content()) :: boolean()
  defp carries_image?(parts) when is_list(parts),
    do: Enum.any?(parts, &match?(%ReqLLM.Message.ContentPart{type: :image}, &1))

  defp carries_image?(_text), do: false

  @spec recall_editable_text(content(), [DraftSnapshot.attachment()]) ::
          {:ok, iodata()} | {:error, :queue_content_not_recallable}
  defp recall_editable_text(text, []) when is_binary(text), do: {:ok, text}

  defp recall_editable_text(parts, attachments) when is_list(parts) do
    editable = if attachments == [], do: parts, else: Enum.drop(parts, -length(attachments))

    Enum.reduce_while(editable, {:ok, []}, fn
      %ReqLLM.Message.ContentPart{type: :text, text: text}, {:ok, acc} when is_binary(text) ->
        {:cont, {:ok, [text | acc]}}

      _part, _acc ->
        {:halt, {:error, :queue_content_not_recallable}}
    end)
    |> recalled_text()
  end

  defp recall_editable_text(_content, _attachments), do: {:error, :queue_content_not_recallable}

  @spec recalled_text({:ok, [binary()]} | {:error, recall_refusal()}) ::
          {:ok, iodata()} | {:error, recall_refusal()}
  defp recalled_text({:ok, reversed}), do: {:ok, Enum.reverse(reversed)}
  defp recalled_text({:error, _reason} = error), do: error

  @doc "Dequeues steering prompts without changing follow-up admission."
  @spec dequeue_steering(t()) :: {[content()], t()}
  def dequeue_steering(%__MODULE__{} = execution) do
    {prompt_contents(execution.steering_queue), %{execution | steering_queue: []}}
  end

  @doc "Returns and clears both prompt queues."
  @spec recall_queues(t()) :: {{[content()], [content()]}, t()}
  def recall_queues(%__MODULE__{} = execution),
    do: {queues(execution), clear_queue_values(execution)}

  @doc "Clears both prompt queues."
  @spec clear_queues(t()) :: t()
  def clear_queues(%__MODULE__{} = execution), do: clear_queue_values(execution)

  @doc "Returns steering and follow-up queues in FIFO order."
  @spec queues(t()) :: {[content()], [content()]}
  def queues(%__MODULE__{} = execution),
    do: {prompt_contents(execution.steering_queue), prompt_contents(execution.follow_up_queue)}

  @doc "Returns proven authored text only when a dispatch consumes exactly one queued prompt."
  @spec queued_authored_text(t(), :steering | :next_turn) :: String.t() | nil
  def queued_authored_text(%__MODULE__{steering_queue: steering}, :steering),
    do: single_queued_source(steering)

  def queued_authored_text(
        %__MODULE__{steering_queue: [], follow_up_queue: follow_up},
        :next_turn
      ),
      do: single_queued_source(follow_up)

  def queued_authored_text(
        %__MODULE__{steering_queue: steering, follow_up_queue: []},
        :next_turn
      ),
      do: single_queued_source(steering)

  def queued_authored_text(%__MODULE__{}, :next_turn), do: nil

  @spec single_queued_source([queued_input()]) :: String.t() | nil
  defp single_queued_source([{_, _, content, _, true}]), do: content
  defp single_queued_source([{_, _, _, _, source}]) when is_binary(source), do: source
  defp single_queued_source(_entries), do: nil

  @doc "Captures the durable input queues without session trust or runtime phase."
  @spec pending_inputs(t()) :: pending_inputs()
  def pending_inputs(%__MODULE__{} = execution),
    do: {
      execution.next_prompt_id,
      execution.steering_queue,
      execution.follow_up_queue,
      execution.queue_receipts
    }

  @doc "Restores admitted inputs in an idle session without starting a provider request."
  @spec restore_pending_inputs(pending_inputs()) :: t()
  def restore_pending_inputs({next_id, steering, follow_up, receipts}),
    do: %__MODULE__{
      next_prompt_id: next_id,
      steering_queue: steering,
      follow_up_queue: follow_up,
      queue_receipts: receipts
    }

  @doc "Validates a restored queue's bounded entries and non-reusable IDs."
  @spec valid_pending_inputs?(term()) :: boolean()
  def valid_pending_inputs?({next, steering, follow_up, receipts})
      when is_integer(next) and next > 0 and is_list(steering) and is_list(follow_up) and
             is_list(receipts) do
    pending_size_allowed?(steering, follow_up) and
      valid_pending_entries?(steering, follow_up, next) and
      length(receipts) <= @max_queue_receipts + @max_pending_inputs and
      valid_queue_receipts?(receipts, next, %{})
  end

  def valid_pending_inputs?(_invalid), do: false

  @spec valid_pending_entries?(list(), list(), pos_integer()) :: boolean()
  defp valid_pending_entries?(steering, follow_up, next) do
    case validate_entries(steering, next, %{}) do
      {:ok, seen} -> match?({:ok, _}, validate_entries(follow_up, next, seen))
      :invalid -> false
    end
  end

  @spec valid_queue_receipts?(list(), pos_integer(), %{optional(String.t()) => true}) :: boolean()
  defp valid_queue_receipts?([], _next, _seen), do: true

  defp valid_queue_receipts?([{id, submission_id, kind, revision} | rest], next, seen)
       when is_integer(id) and id > 0 and id < next and is_binary(submission_id) and
              byte_size(submission_id) == 24 and kind in [:steering, :follow_up] and
              is_integer(revision) and revision > 0 do
    not is_map_key(seen, submission_id) and
      valid_queue_receipts?(rest, id, Map.put(seen, submission_id, true))
  end

  defp valid_queue_receipts?(_invalid, _next, _seen), do: false

  # A queue's order is its user's order, so its ids need not ascend.
  # Each id is used once and is below the next one to give out.
  @spec validate_entries(list(), pos_integer(), %{optional(pos_integer()) => true}) ::
          {:ok, %{optional(pos_integer()) => true}} | :invalid
  defp validate_entries([], _next, seen), do: {:ok, seen}

  defp validate_entries([{id, revision, content, attachments, source} | rest], next, seen)
       when is_integer(id) and id > 0 and id < next and is_integer(revision) and
              revision > 0 and is_list(attachments) do
    if valid_queue_content?(content) and valid_queue_attachments?(attachments) and
         valid_queue_source?(source, content, attachments) and
         not is_map_key(seen, id) do
      validate_entries(rest, next, Map.put(seen, id, true))
    else
      :invalid
    end
  end

  defp validate_entries(_invalid, _next, _seen), do: :invalid

  @spec valid_queue_source?(term(), content(), [DraftSnapshot.attachment()]) :: boolean()
  defp valid_queue_source?(nil, _content, _attachments), do: true
  defp valid_queue_source?(true, content, []), do: is_binary(content)

  defp valid_queue_source?(source, _content, _attachments) when is_binary(source),
    do: String.valid?(source)

  defp valid_queue_source?(_source, _content, _attachments), do: false

  @spec valid_queue_attachments?([term()]) :: boolean()
  defp valid_queue_attachments?(attachments) do
    Enum.all?(attachments, &match?({_, _, _, _, {:snapshot, %Reference{}}}, &1))
  end

  @spec valid_queue_content?(term()) :: boolean()
  defp valid_queue_content?(text) when is_binary(text), do: String.valid?(text)

  defp valid_queue_content?(parts) when is_list(parts),
    do: Enum.all?(parts, &is_struct(&1, ReqLLM.Message.ContentPart))

  defp valid_queue_content?(_invalid), do: false

  @spec prompt_contents([queued_input()]) :: [content()]
  defp prompt_contents(entries),
    do: Enum.map(entries, fn {_id, _revision, content, _references, _source} -> content end)

  @doc "Switches to plan mode while preserving the runtime phase."
  @spec enter_plan(t()) :: t()
  def enter_plan(%__MODULE__{} = execution) do
    execution
    |> clear_approval()
    |> transition_mode(:plan)
  end

  @doc "Switches from plan mode to execution mode."
  @spec enter_exec(t()) :: {:changed, t()} | :unchanged
  def enter_exec(%__MODULE__{mode: :exec}), do: :unchanged

  def enter_exec(%__MODULE__{mode: :plan} = execution),
    do: {:changed, transition_mode(execution, :exec)}

  @doc "Aborts provider and tool work before returning to an inactive phase."
  @spec abort(t()) :: t()
  def abort(%__MODULE__{} = execution) do
    %{
      execution
      | phase: :idle,
        provider_end: nil,
        trust_levels: drop_turn_trust(execution.trust_levels),
        pending_auto_approvals: %{}
    }
  end

  @doc "Stops a running turn at your request: like `abort/1`, but the turn says it was stopped until the next one starts. An inactive turn is unchanged."
  @spec stop(t()) :: t()
  def stop(%__MODULE__{phase: {:active, _activity, _interaction, _error}} = execution),
    do: %{abort(execution) | phase: :stopped}

  def stop(%__MODULE__{} = execution), do: execution

  @doc "Moves any runtime phase into failure and clears turn-owned active resources."
  @spec fail(t(), String.t()) :: t()
  def fail(%__MODULE__{} = execution, message) when is_binary(message) do
    %{
      execution
      | phase: {:failure, message},
        provider_end: nil,
        trust_levels: drop_turn_trust(execution.trust_levels),
        pending_auto_approvals: %{}
    }
  end

  @doc "Records a provider-reported error without discarding active turn work."
  @spec report_error(t(), String.t()) :: t()
  def report_error(
        %__MODULE__{phase: {:active, activity, approval, _old_error}} = execution,
        message
      )
      when is_binary(message),
      do: %{execution | phase: {:active, activity, approval, message}}

  def report_error(%__MODULE__{} = execution, message) when is_binary(message),
    do: fail(execution, message)

  @doc "Updates the current provider failure presentation without changing its phase."
  @spec update_failure(t(), String.t()) :: {:ok, t()} | {:error, :invalid_phase}
  def update_failure(%__MODULE__{phase: {:failure, _old}} = execution, message)
      when is_binary(message),
      do: {:ok, %{execution | phase: {:failure, message}}}

  def update_failure(%__MODULE__{}, _message),
    do: {:error, :invalid_phase}

  @doc "Clears a provider failure after provider recovery."
  @spec recover(t()) :: {:changed, t()} | :unchanged
  def recover(%__MODULE__{phase: {:failure, _message}} = execution),
    do: {:changed, %{execution | phase: :idle}}

  def recover(%__MODULE__{}), do: :unchanged

  @doc "Resets a stopped turn back to `:idle` after history maintenance."
  @spec clear_stopped(t()) :: t()
  def clear_stopped(%__MODULE__{phase: :stopped} = execution),
    do: %{execution | phase: :idle}

  def clear_stopped(%__MODULE__{} = execution), do: execution

  @doc "Returns true when completion can begin after retiring orphaned interactions."
  @spec can_begin_completion_retiring_interactions?(t()) :: boolean()
  def can_begin_completion_retiring_interactions?(%__MODULE__{
        phase: {:active, :thinking, _interaction, _error}
      }),
      do: true

  def can_begin_completion_retiring_interactions?(%__MODULE__{}), do: false

  @doc "Moves a thinking turn without pending interactions into completion."
  @spec begin_completion(t()) :: {:ok, t()} | {:error, :invalid_phase}
  def begin_completion(%__MODULE__{phase: {:active, :thinking, nil, _error}} = execution),
    do: {:ok, activate(execution, :completion)}

  def begin_completion(%__MODULE__{}), do: {:error, :invalid_phase}

  @doc "Finishes completion, clearing turn trust before admitting queued work."
  @spec finish_completion(t()) ::
          {:idle, t()}
          | {:send_next, [content(), ...], t()}
          | {:error, :invalid_phase}
  def finish_completion(%__MODULE__{phase: {:active, :completion, nil, _error}} = execution) do
    {steering, follow_up} = queues(execution)
    pending = steering ++ follow_up

    next = %{
      execution
      | provider_end: nil,
        trust_levels: drop_turn_trust(execution.trust_levels),
        pending_auto_approvals: %{},
        steering_queue: [],
        follow_up_queue: []
    }

    finish_completion_result(next, pending)
  end

  def finish_completion(%__MODULE__{}),
    do: {:error, :invalid_phase}

  @doc """
  Ends a turn's completion without starting its queued prompts, so a compaction can run before the conversation goes on.

  The turn goes idle and keeps both queues and its turn trust: a turn that resumes after the compaction keeps what it was trusted with, and `release_queue/1` starts the queued prompts once the compaction settles.
  """
  @spec hold_completion(t()) :: {:ok, t()} | {:error, :invalid_phase}
  def hold_completion(%__MODULE__{phase: {:active, :completion, nil, _error}} = execution),
    do: {:ok, %{execution | phase: :idle, provider_end: nil, pending_auto_approvals: %{}}}

  def hold_completion(%__MODULE__{}), do: {:error, :invalid_phase}

  @doc "Starts the prompts an idle turn holds in its queues, as `finish_completion/1` would have, and clears its turn trust."
  @spec release_queue(t()) ::
          {:idle, t()} | {:send_next, [content(), ...], t()} | {:error, :invalid_phase}
  def release_queue(%__MODULE__{phase: :idle} = execution) do
    {steering, follow_up} = queues(execution)

    execution
    |> Map.merge(%{
      trust_levels: drop_turn_trust(execution.trust_levels),
      pending_auto_approvals: %{},
      steering_queue: [],
      follow_up_queue: []
    })
    |> finish_completion_result(steering ++ follow_up)
  end

  def release_queue(%__MODULE__{}), do: {:error, :invalid_phase}

  @doc "Returns a failed queued-send transition to idle without restoring consumed entries."
  @spec queued_send_failed(t()) :: {:ok, t()} | {:error, :invalid_phase}
  def queued_send_failed(%__MODULE__{phase: {:active, :starting, nil, _error}} = execution),
    do: {:ok, %{execution | phase: :idle, provider_end: nil}}

  def queued_send_failed(%__MODULE__{}),
    do: {:error, :invalid_phase}

  @doc "Resets every turn resource for a fresh session."
  @spec reset(t()) :: t()
  def reset(%__MODULE__{}), do: new()

  @doc "Restores an idle execution value after live work is cleaned up."
  @spec restore(t()) :: t()
  def restore(%__MODULE__{}), do: new()

  @doc "Adds or replaces one tool trust decision."
  @spec put_trust(t(), String.t(), trust_scope()) :: t()
  def put_trust(%__MODULE__{} = execution, "move_to_project", _scope), do: execution

  def put_trust(%__MODULE__{} = execution, name, scope)
      when is_binary(name) and scope in [:session, :turn] do
    %{
      execution
      | trust_levels: Map.put(execution.trust_levels, name, scope),
        trust_generations: Map.delete(execution.trust_generations, name)
    }
  end

  @doc "Removes one or all tool trust decisions."
  @spec revoke_trust(t(), String.t() | :all) :: t()
  def revoke_trust(%__MODULE__{} = execution, :all),
    do: %{execution | trust_levels: %{}, trust_generations: %{}}

  def revoke_trust(%__MODULE__{} = execution, name) when is_binary(name) do
    %{
      execution
      | trust_levels: Map.delete(execution.trust_levels, name),
        trust_generations: Map.delete(execution.trust_generations, name)
    }
  end

  @doc """
  Drops every trust grant made under another sandbox policy generation: shell trust rules and exact-command shell trust. The next matching command asks again. Grants that record no generation are kept.
  """
  @spec expire_trust(t(), SandboxPolicy.generation()) :: t()
  def expire_trust(%__MODULE__{} = execution, generation) when is_binary(generation) do
    stale =
      for {key, granted} <- execution.trust_generations, granted != generation, do: key

    %{
      execution
      | trust_levels: Map.drop(execution.trust_levels, stale),
        trust_generations: Map.drop(execution.trust_generations, stale)
    }
  end

  @doc """
  Adds or replaces one trust decision bound to the sandbox policy generation it was made under, so `expire_trust/2` drops it when the sandbox settings change. A nil generation binds nothing, like `put_trust/3`.
  """
  @spec put_bound_trust(t(), String.t(), trust_scope(), SandboxPolicy.generation() | nil) :: t()
  def put_bound_trust(%__MODULE__{} = execution, "move_to_project", _scope, _generation),
    do: execution

  def put_bound_trust(execution, key, scope, nil), do: put_trust(execution, key, scope)

  def put_bound_trust(%__MODULE__{} = execution, key, scope, generation)
      when is_binary(key) and is_binary(generation) do
    execution = put_trust(execution, key, scope)
    %{execution | trust_generations: Map.put(execution.trust_generations, key, generation)}
  end

  @doc "Returns all current tool trust decisions."
  @spec trust_levels(t()) :: %{String.t() => trust_scope()}
  def trust_levels(%__MODULE__{trust_levels: trust_levels}), do: trust_levels

  @doc """
  Returns the matching trust scope for one provider approval event.

  Trust for the tool's name always counts. With a `rule_context` a shell command is matched against the session's rules and the project's rules through `MingaAgent.ShellRules`: every stage must be covered with at least the access it runs with. Exact-command trust then counts only for a command the parser cannot classify. Without one, the exact-command key counts as it always did.
  """
  @spec trusted_scope(t(), Event.ToolApproval.t(), rule_context()) :: trust_scope() | nil
  def trusted_scope(execution, event, rule_context \\ nil)

  def trusted_scope(%__MODULE__{}, %Event.ToolApproval{}, %{protected?: true}), do: nil

  def trusted_scope(%__MODULE__{}, %Event.ToolApproval{name: "move_to_project"}, _ctx), do: nil

  def trusted_scope(%__MODULE__{} = execution, %Event.ToolApproval{} = event, rule_context) do
    cond do
      protected_event?(event, rule_context) ->
        nil

      match?(
        %{access: %Access{}, project_rules: _rules},
        rule_context
      ) and event.name == "shell" and is_binary(event.args["command"]) ->
        %{access: access, project_rules: project_rules} = rule_context
        rules = session_rules(execution) ++ project_rules
        command = event.args["command"]

        cond do
          scope = shell_tool_scope(execution.trust_levels, event.args) ->
            scope

          ShellRules.covered?(command, access, rules) ->
            :session

          ShellRules.analyze(command) == :unclassifiable ->
            exact_scope(execution.trust_levels, event)

          true ->
            nil
        end

      true ->
        exact_scope(execution.trust_levels, event)
    end
  end

  @spec protected_event?(Event.ToolApproval.t(), rule_context()) :: boolean()
  defp protected_event?(_event, %{protected?: false}), do: false

  defp protected_event?(%Event.ToolApproval{name: name, args: args, working_directory: wd}, _ctx)
       when is_binary(wd) and wd != "" do
    ProtectedPaths.for_tool_call(name, args, project_root: wd) != nil
  end

  defp protected_event?(%Event.ToolApproval{name: name, args: args}, _ctx),
    do: ProtectedPaths.for_tool_call(name, args, []) != nil

  # Trust for the whole `shell` tool covers only calls that ask for nothing beyond the sandbox's defaults: a call
  # asking for network, extra write paths or to run unconfined needs a grant that names that access.
  @spec shell_tool_scope(%{String.t() => trust_scope()}, map()) :: trust_scope() | nil
  defp shell_tool_scope(trust_levels, args) do
    if default_shell_access?(args), do: Map.get(trust_levels, "shell")
  end

  @spec default_shell_access?(map()) :: boolean()
  defp default_shell_access?(args) do
    case Access.from_args(args) do
      {:ok, {access, _reason}} -> Access.default?(access)
      {:error, _message} -> false
    end
  end

  @doc "The shell trust rules granted for this session, from `trust_levels`."
  @spec session_rules(t()) :: [Rule.t()]
  def session_rules(%__MODULE__{trust_levels: trust_levels}) do
    Enum.flat_map(trust_levels, fn {key, _scope} ->
      case Rule.from_key(key) do
        {:ok, rule} -> [rule]
        :error -> []
      end
    end)
  end

  @spec exact_scope(%{String.t() => trust_scope()}, Event.ToolApproval.t()) ::
          trust_scope() | nil
  defp exact_scope(trust_levels, %Event.ToolApproval{name: "shell"} = event),
    do:
      Map.get(trust_levels, trust_key("shell", event.args)) ||
        shell_tool_scope(trust_levels, event.args)

  defp exact_scope(trust_levels, event),
    do:
      Map.get(trust_levels, trust_key(event.name, event.args)) ||
        Map.get(trust_levels, event.name)

  @doc "Validates and stores an edit boundary by absolute path."
  @spec set_boundary(t(), String.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, t()} | {:error, String.t()}
  def set_boundary(%__MODULE__{} = execution, path, start_line, end_line)
      when is_binary(path) and is_integer(start_line) and is_integer(end_line) do
    case EditBoundary.new(start_line, end_line) do
      {:ok, boundary} ->
        abs_path = Path.expand(path)
        {:ok, %{execution | boundaries: Map.put(execution.boundaries, abs_path, boundary)}}

      {:error, _message} = error ->
        error
    end
  end

  @doc "Clears one edit boundary."
  @spec clear_boundary(t(), String.t()) :: t()
  def clear_boundary(%__MODULE__{} = execution, path) when is_binary(path) do
    %{execution | boundaries: Map.delete(execution.boundaries, Path.expand(path))}
  end

  @doc "Clears every edit boundary."
  @spec clear_boundaries(t()) :: t()
  def clear_boundaries(%__MODULE__{} = execution), do: %{execution | boundaries: %{}}

  @doc "Returns one edit boundary as its public line tuple."
  @spec boundary(t(), String.t()) :: {non_neg_integer(), non_neg_integer()} | nil
  def boundary(%__MODULE__{} = execution, path) when is_binary(path) do
    case Map.get(execution.boundaries, Path.expand(path)) do
      nil -> nil
      %EditBoundary{start_line: start_line, end_line: end_line} -> {start_line, end_line}
    end
  end

  @doc "Returns true when turn state does not prevent detached-session reclamation."
  @spec reclaimable?(t()) :: boolean()
  def reclaimable?(%__MODULE__{} = execution) do
    not active?(execution) and execution.pending_auto_approvals == %{} and
      execution.steering_queue == [] and execution.follow_up_queue == []
  end

  @spec resolve_matching_approval(
          t(),
          activity(),
          ToolApproval.t(),
          String.t() | nil,
          String.t(),
          approval_decision()
        ) ::
          {:ok, ToolApproval.t(), t()} | {:error, :approval_not_found}
  defp resolve_matching_approval(
         _execution,
         _activity,
         approval,
         _error,
         approval_id,
         _decision
       )
       when approval.tool_call_id != approval_id,
       do: {:error, :approval_not_found}

  defp resolve_matching_approval(
         execution,
         activity,
         %ToolApproval{tool_call_id: approval_id} = approval,
         error,
         approval_id,
         decision
       ) do
    execution = maybe_put_decision_trust(execution, approval, decision)
    {:ok, approval, %{execution | phase: {:active, activity, nil, error}}}
  end

  @spec approval_from_event(Event.ToolApproval.t()) :: ToolApproval.t()
  defp approval_from_event(event) do
    ToolApproval.new(
      tool_call_id: event.tool_call_id,
      name: event.name,
      args: event.args,
      reply_to: event.reply_to,
      working_directory: event.working_directory,
      preview: event.preview
    )
  end

  @spec maybe_put_decision_trust(t(), ToolApproval.t(), approval_decision()) :: t()
  defp maybe_put_decision_trust(execution, %ToolApproval{name: "move_to_project"}, _decision),
    do: execution

  # A shell card's grants are bound to the sandbox policy generation it was shown under.
  defp maybe_put_decision_trust(execution, approval, :approve_session),
    do:
      put_bound_trust(
        execution,
        approval_trust_key(approval),
        :session,
        approval.policy_generation
      )

  defp maybe_put_decision_trust(execution, approval, :approve_turn),
    do:
      put_bound_trust(execution, approval_trust_key(approval), :turn, approval.policy_generation)

  # A rule is granted exactly as the card showed it. "Always for this project" also trusts it for this session:
  # the Session saves it to the project's rules file.
  defp maybe_put_decision_trust(execution, %ToolApproval{offer: offer} = approval, decision)
       when decision in [:approve_rule_session, :approve_rule_project] do
    Enum.reduce(
      offer.rules,
      execution,
      &put_bound_trust(&2, Rule.to_key(&1), :session, approval.policy_generation)
    )
  end

  defp maybe_put_decision_trust(execution, _approval, _decision), do: execution

  @spec queue_prompt(
          t(),
          prompt_kind(),
          content(),
          [DraftSnapshot.attachment()],
          String.t() | nil
        ) ::
          prompt_admission()
  defp queue_prompt(%__MODULE__{} = execution, kind, content, attachments, source) do
    entry = {execution.next_prompt_id, 1, content, attachments, queue_source(content, source)}
    candidate = put_queued_input(execution, kind, entry)

    if pending_size_allowed?(candidate) do
      {:queued, %{candidate | next_prompt_id: execution.next_prompt_id + 1}}
    else
      {:error, :prompt_queue_full}
    end
  end

  @spec queue_source(content(), String.t() | nil) :: queued_source()
  defp queue_source(content, source) when source == content, do: true
  defp queue_source(_content, source), do: source

  @spec pending_size_allowed?(t()) :: boolean()
  defp pending_size_allowed?(%__MODULE__{steering_queue: steering, follow_up_queue: follow_up}),
    do: pending_size_allowed?(steering, follow_up)

  @spec pending_size_allowed?(list(), list()) :: boolean()
  defp pending_size_allowed?(steering, follow_up) do
    length(steering) + length(follow_up) <= @max_pending_inputs and
      :erlang.external_size({steering, follow_up}) <= @max_pending_bytes
  end

  @spec put_queued_input(t(), prompt_kind(), queued_input()) :: t()
  defp put_queued_input(execution, :steering, entry),
    do: %{execution | steering_queue: List.insert_at(execution.steering_queue, -1, entry)}

  defp put_queued_input(execution, :follow_up, entry),
    do: %{execution | follow_up_queue: List.insert_at(execution.follow_up_queue, -1, entry)}

  @spec clear_approval(t()) :: t()
  defp clear_approval(
         %__MODULE__{phase: {:active, activity, %ToolApproval{}, error}} = execution
       ),
       do: %{execution | phase: {:active, activity, nil, error}}

  defp clear_approval(%__MODULE__{} = execution), do: execution

  @spec start_tool(t(), [active_tool()], interaction(), String.t() | nil, Event.ToolStart.t()) ::
          {:ok, trust_scope() | nil, t()} | {:error, :tool_already_active}
  defp start_tool(execution, tools, approval, error, event) do
    if List.keymember?(tools, event.tool_call_id, 0) do
      {:error, :tool_already_active}
    else
      {scope, pending_auto_approvals} =
        Map.pop(execution.pending_auto_approvals, event.tool_call_id)

      # Active tool calls are bounded by provider concurrency and exposed in start order.
      # credo:disable-for-next-line Credo.Check.Refactor.AppendSingleItem
      active_tools = tools ++ [{event.tool_call_id, event.name}]

      next = %{
        execution
        | phase: {:active, {:tool_execution, active_tools}, approval, error},
          pending_auto_approvals: pending_auto_approvals
      }

      {:ok, scope, next}
    end
  end

  @spec activate(t(), activity()) :: t()
  defp activate(%__MODULE__{} = execution, activity),
    do: %{execution | phase: {:active, activity, nil, nil}, provider_end: nil}

  @spec completed_tool_activity([active_tool()]) ::
          :thinking | {:tool_execution, [active_tool(), ...]}
  defp completed_tool_activity([]), do: :thinking
  defp completed_tool_activity([_tool | _rest] = tools), do: {:tool_execution, tools}

  @spec activity_phase(activity()) ::
          :admitting | :starting | :thinking | :tool_execution | :completion
  defp activity_phase(:admitting), do: :admitting
  defp activity_phase(:starting), do: :starting
  defp activity_phase(:thinking), do: :thinking
  defp activity_phase(:completion), do: :completion
  defp activity_phase({:tool_execution, [_tool | _rest]}), do: :tool_execution

  @spec activity_status(activity()) :: :thinking | :tool_executing
  # Admission and starting are shown as working: the prompt was pressed and the turn has begun.
  defp activity_status(:admitting), do: :thinking
  defp activity_status(:starting), do: :thinking
  defp activity_status(:thinking), do: :thinking
  defp activity_status(:completion), do: :tool_executing
  defp activity_status({:tool_execution, [_tool | _rest]}), do: :tool_executing

  @spec transition_mode(t(), mode()) :: t()
  defp transition_mode(%__MODULE__{} = execution, mode), do: struct!(execution, mode: mode)

  @spec finish_completion_result(t(), [content()]) ::
          {:idle, t()} | {:send_next, [content(), ...], t()}
  defp finish_completion_result(next, []) do
    {:idle, %{next | phase: :idle}}
  end

  defp finish_completion_result(next, [_entry | _rest] = pending) do
    {:send_next, pending, activate(next, :starting)}
  end

  @spec clear_queue_values(t()) :: t()
  defp clear_queue_values(execution),
    do: %{execution | steering_queue: [], follow_up_queue: []}

  @spec drop_turn_trust(%{String.t() => trust_scope()}) :: %{String.t() => trust_scope()}
  defp drop_turn_trust(trust_levels),
    do: Map.reject(trust_levels, fn {_name, scope} -> scope == :turn end)

  @spec approval_trust_key(ToolApproval.t()) :: String.t()
  defp approval_trust_key(%ToolApproval{name: name, args: args}), do: trust_key(name, args)

  @spec trust_key(String.t(), map()) :: String.t()
  defp trust_key("shell", args) when is_map(args), do: shell_trust_key(args)

  defp trust_key("call_mcp_tool", args) when is_map(args),
    do: hashed_trust_key("call_mcp_tool", args)

  defp trust_key("list_mcp_tools", args) when is_map(args),
    do: hashed_trust_key("list_mcp_tools", args)

  defp trust_key("mcp_" <> _rest = name, args) when is_map(args), do: hashed_trust_key(name, args)
  defp trust_key(name, _args), do: name

  @spec shell_trust_key(map()) :: String.t()
  # Exact-command trust is bound to the access the call asked for: it covers the same command asking for the same
  # access, never more. A call with the sandbox's defaults keeps the plain `shell:<command>` key; one that asks for
  # more gets a `shell+access:` key naming the command and the access, so the two can never collide.
  defp shell_trust_key(args) do
    string_args = Map.new(args, fn {key, value} -> {to_string(key), value} end)

    with command when is_binary(command) <- Map.get(string_args, "command"),
         {:ok, {access, _reason}} <- Access.from_args(string_args) do
      if Access.default?(access),
        do: "shell:" <> command,
        else: @shell_access_key_prefix <> JSON.encode!([command | access_key_terms(access)])
    else
      _malformed -> hashed_trust_key("shell", args)
    end
  end

  @spec access_key_terms(Access.t()) :: [boolean() | [String.t()]]
  defp access_key_terms(%Access{} = access),
    do: [access.network, access.write_paths |> Enum.uniq() |> Enum.sort(), access.unconfined]

  @doc """
  The command and access an exact-command shell key names, for listing it, or `:error` for any other key.
  """
  @spec shell_access_key(String.t()) :: {:ok, String.t(), Access.t()} | :error
  def shell_access_key(@shell_access_key_prefix <> json) do
    case JSON.decode(json) do
      {:ok, [command, network, paths, unconfined]}
      when is_binary(command) and is_boolean(network) and is_list(paths) and
             is_boolean(unconfined) ->
        {:ok, command, %Access{network: network, write_paths: paths, unconfined: unconfined}}

      _invalid ->
        :error
    end
  end

  def shell_access_key(_key), do: :error

  @spec hashed_trust_key(String.t(), map()) :: String.t()
  defp hashed_trust_key(name, args) do
    hash =
      :sha256
      |> :crypto.hash(:erlang.term_to_binary(args))
      |> Base.encode16(case: :lower)

    "#{name}:#{hash}"
  end
end
