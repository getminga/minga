defmodule MingaEditor.Agent.Tasks.Entry do
  @moduledoc """
  One task Minga is working on: an agent session the editor follows, with what it is doing now.

  An entry is the editor's projection of one session's events. It never calls the session; `MingaEditor.Agent.Tasks` installs the transitions below as the session's events arrive, and the tasks drawer and the modeline read the derived `state/2` and `words/2`.

  A child agent is a separate entry whose `parent` names the task that started it. Its `spawn` records how the parent's `task` call started it: the id the parent knows it by, the parent's task record it was started in, the call, the full task text and the final answer of its latest request. The parent's `task_calls` maps each `task` call to the transcript row it drew, so that row can open the call's children.

  `jobs` are the bounded shell job ledger summary for the task's session (running plus recent terminal and interrupted records), as its last `{:jobs_changed, jobs}` event or `{:editor_snapshot, id, snapshot}` listed them.

  `save_waits` are the task's file edits that wait for you to save the file (ADR-0012, decision 4), by tool call, the latest first. While one waits, the task needs you, the way an approval does.

  `alert` is the last "needs you" alert the editor posted for the task (`MingaEditor.Agent.TaskWorkflow`): posted while it may still be on screen, withdrawn once the task stopped needing you. A withdrawn alert keeps its identity while the task is followed, so a click that arrives late still finds its task; once the task is forgotten, the click opens the drawer on the first task that needs you.

  `last_message_at` is the conversation's own transcript timestamp, not when the editor started following it or last saw a task status change.
  """

  alias MingaAgent.Session.JobLedger.Record, as: JobRecord
  alias MingaAgent.Tool.Output
  alias MingaAgent.ToolApproval.Public, as: PublicApproval
  alias MingaAgent.Checklist
  alias MingaAgent.TodoItem
  alias MingaEditor.Agent.Activity
  alias MingaEditor.Agent.PendingApproval

  @typedoc "The session status the task last reported."
  @type status :: :idle | :plan | :thinking | :tool_executing | :error | :stopped

  @typedoc """
  Why the task is waiting rather than working or failed.

  `{:retry, at_ms, reason}` while the provider waits to retry a request (`at_ms` is the wall-clock retry time); `{:limit, message}` when the plan's usage limit stopped the task until it resets.
  """
  @type waiting :: {:retry, integer(), String.t()} | {:limit, String.t()}

  @typedoc "What one of the task's tools reported when it finished: the tool's name and its result."
  @type output :: {name :: String.t(), result :: String.t()}

  @typedoc "The turn a task's session is working on, as its session names it for Stop; nil while no turn is active."
  @type stop_target :: {record_id :: String.t(), request_id :: String.t()}

  @typedoc "A file edit that waits for you to save `path`: its tool call and the file."
  @type save_wait :: {tool_call_id :: String.t(), path :: String.t()}

  @typedoc "The design-token state a task shows, or nil for a task that has not started work."
  @type state :: :needs_you | :working | :waiting | :failed | :done | :stopped

  @typedoc "The richer semantic task outcome distinguishing failed verification, blocked checklists, interrupted jobs, unknown history, and review-ready changes."
  @type outcome ::
          :needs_you
          | :working
          | :waiting
          | :failed
          | :verification_failed
          | :blocked
          | :interrupted
          | :stopped
          | :unknown
          | :needs_review
          | :done

  @typedoc "How a parent's `task` call started this child agent (`MingaAgent.Subagent.Handle`)."
  @type spawn :: %{
          optional(:parent_task) => String.t() | nil,
          optional(:kickoff) => String.t() | nil,
          child_id: String.t() | nil,
          call: MingaAgent.Tool.Invocation.key() | nil,
          session_id: String.t(),
          brief: String.t()
        }

  @typedoc "The last \"needs you\" alert posted for the task, by its opaque identity."
  @type alert :: {:posted, <<_::128>>} | {:withdrawn, <<_::128>>}

  @typedoc "Cached validated local `file:line` references keyed by the output evidence identity."
  @type output_refs :: {term(), %{non_neg_integer() => [tuple()]}}

  @type t :: %__MODULE__{
          pid: pid(),
          task_id: String.t() | nil,
          seq: non_neg_integer(),
          title: String.t() | nil,
          parent: pid() | nil,
          model: String.t() | nil,
          connection_model: String.t() | nil,
          thinking_level: String.t() | nil,
          thinking_options: [String.t()] | nil,
          host: String.t() | nil,
          remote_token: String.t() | nil,
          status: status(),
          approval: PendingApproval.t() | nil,
          question: {term(), term()} | nil,
          activity: Activity.t(),
          failure: String.t() | nil,
          waiting: waiting() | nil,
          save_waits: [save_wait()],
          jobs: [JobRecord.t()],
          check_failed?: boolean(),
          interrupted?: boolean(),
          stop_target: stop_target() | nil,
          continue_target: stop_target() | nil,
          turns: non_neg_integer(),
          completed_turns_unknown?: boolean(),
          observed_turn_done?: boolean(),
          turns_from_session?: boolean(),
          worked?: boolean(),
          outputs: [output()],
          output_commands: %{term() => String.t()},
          output_omitted?: boolean(),
          output_refs: output_refs() | nil,
          alert: alert() | nil,
          started_at: integer(),
          changed_at: integer(),
          last_message_at: integer() | nil,
          spawn: spawn() | nil,
          child_activity: MingaAgent.Session.Children.activity(),
          task_calls: %{MingaAgent.Tool.Invocation.key() => pos_integer()}
        }

  @derive {Inspect, except: [:remote_token]}
  @enforce_keys [:pid, :seq, :started_at, :changed_at]
  defstruct [
    :pid,
    :seq,
    :started_at,
    :changed_at,
    :last_message_at,
    task_id: nil,
    title: nil,
    parent: nil,
    model: nil,
    connection_model: nil,
    thinking_level: nil,
    thinking_options: nil,
    host: nil,
    remote_token: nil,
    status: :idle,
    approval: nil,
    question: nil,
    activity: %Activity{},
    failure: nil,
    waiting: nil,
    save_waits: [],
    jobs: [],
    check_failed?: false,
    interrupted?: false,
    stop_target: nil,
    continue_target: nil,
    turns: 0,
    completed_turns_unknown?: false,
    observed_turn_done?: false,
    turns_from_session?: false,
    worked?: false,
    outputs: [],
    output_commands: %{},
    output_omitted?: false,
    output_refs: nil,
    alert: nil,
    spawn: nil,
    child_activity: %{},
    task_calls: %{}
  ]

  @working [:thinking, :tool_executing]

  # A `task` call's transcript row opens the children it started.
  @spec record_task_call(
          %{MingaAgent.Tool.Invocation.key() => pos_integer()},
          MingaAgent.Event.ToolStart.t()
        ) :: %{MingaAgent.Tool.Invocation.key() => pos_integer()}
  defp record_task_call(calls, %{name: "task", invocation_key: {_, _, _} = key, entry_id: id})
       when is_integer(id),
       do: Map.put(calls, key, id)

  defp record_task_call(calls, _event), do: calls

  # The output view keeps the last few tool results, each cut to a size a drawer can show.
  @max_outputs 5
  @max_output_bytes 16_384

  @doc "A task the editor has just started following."
  @spec new(pid(), non_neg_integer(), integer()) :: t()
  def new(pid, seq, now) when is_pid(pid) and is_integer(seq) and is_integer(now),
    do: %__MODULE__{pid: pid, seq: seq, started_at: now, changed_at: now}

  @doc "Installs a fresh drawer row identity after the session leaves its previous conversation."
  @spec renew_row_identity(t(), non_neg_integer()) :: t()
  def renew_row_identity(%__MODULE__{} = entry, seq), do: %{entry | seq: seq}

  @doc "Names the task by its goal. A task keeps the first goal it is given; renaming goes through `rename/2`."
  @spec name(t(), String.t()) :: t()
  def name(%__MODULE__{title: nil} = entry, title) when is_binary(title) do
    case first_line(title) do
      "" -> entry
      line -> %{entry | title: line}
    end
  end

  def name(%__MODULE__{} = entry, _title), do: entry

  @spec bind_conversation(t(), String.t()) :: t()
  def bind_conversation(%__MODULE__{task_id: nil} = entry, id) when is_binary(id),
    do: %{entry | task_id: id}

  def bind_conversation(%__MODULE__{} = entry, _id), do: entry

  @doc "Replaces the task's title, for an explicit rename."
  @spec rename(t(), String.t()) :: t()
  def rename(%__MODULE__{} = entry, title) when is_binary(title) do
    case first_line(title) do
      "" -> entry
      line -> %{entry | title: line}
    end
  end

  @doc "Records the task that started this one, for a background subagent."
  @spec adopt(t(), pid()) :: t()
  def adopt(%__MODULE__{} = entry, parent) when is_pid(parent), do: %{entry | parent: parent}

  @doc "Records how the parent's `task` call started this child agent."
  @spec put_spawn(t(), spawn()) :: t()
  def put_spawn(%__MODULE__{} = entry, %{session_id: id, brief: brief} = spawn)
      when is_binary(id) and is_binary(brief),
      do: %{entry | spawn: spawn}

  @doc "Records the model a background subagent runs on, so its row can name it."
  @spec put_model(t(), String.t()) :: t()
  def put_model(%__MODULE__{} = entry, model) when is_binary(model), do: %{entry | model: model}

  @doc "Records the remote host name for a remote task or subagent."
  @spec put_host(t(), String.t()) :: t()
  def put_host(%__MODULE__{} = entry, host) when is_binary(host), do: %{entry | host: host}

  @doc "Records the broker session token for reading a remote subagent transcript."
  @spec put_remote_token(t(), String.t()) :: t()
  def put_remote_token(%__MODULE__{} = entry, token) when is_binary(token),
    do: %{entry | remote_token: token}

  @doc "Marks a remote subagent disconnected when its host drops mid-task."
  @spec disconnect_remote(t()) :: t()
  def disconnect_remote(%__MODULE__{} = entry) do
    reason =
      if is_binary(entry.host),
        do: "Disconnected from #{entry.host}",
        else: "Remote host disconnected"

    %{
      entry
      | status: :error,
        failure: reason,
        stop_target: nil,
        continue_target: nil,
        approval: nil,
        question: nil,
        waiting: nil
    }
  end

  @doc """
  Applies one session event at wall-clock time `now`.

  Events the task does not show are ignored, so the caller can pass every event the session sends.
  """
  @spec observe(t(), term(), integer()) :: t()
  # The turn to stop is bookkeeping, not progress: it does not move the task's last change.
  def observe(%__MODULE__{} = entry, {:stop_target_changed, target}, _now)
      when is_nil(target) or tuple_size(target) == 2,
      do: %{entry | stop_target: target}

  def observe(%__MODULE__{} = entry, {:continue_target_changed, target}, _now)
      when is_nil(target) or tuple_size(target) == 2,
      do: %{entry | continue_target: target}

  def observe(%__MODULE__{task_id: id} = entry, {:transcript_activity, id, at}, _now)
      when is_binary(id) and is_integer(at),
      do: %{entry | last_message_at: at}

  def observe(
        %__MODULE__{pid: pid, task_id: previous} = entry,
        {:connection_changed,
         %MingaAgent.Session.ConnectionSnapshot{target: %{session: pid, session_id: task_id}} =
           snapshot},
        _now
      )
      when task_id != previous do
    {connection_model, thinking_level, thinking_options} = connection_model_facts(snapshot)

    %{
      entry
      | task_id: task_id,
        connection_model: connection_model,
        thinking_level: thinking_level,
        thinking_options: thinking_options,
        last_message_at: nil,
        continue_target: nil,
        task_calls: %{},
        child_activity: %{},
        output_commands: %{},
        outputs: [],
        output_omitted?: false,
        output_refs: nil,
        failure: nil,
        jobs: [],
        check_failed?: false,
        interrupted?: false,
        turns: 0,
        completed_turns_unknown?: false,
        observed_turn_done?: false,
        turns_from_session?: false
    }
  end

  def observe(
        %__MODULE__{pid: pid} = entry,
        {:connection_changed,
         %MingaAgent.Session.ConnectionSnapshot{target: %{session: pid}} = snapshot},
        _now
      ) do
    {connection_model, thinking_level, thinking_options} = connection_model_facts(snapshot)

    %{
      entry
      | connection_model: connection_model,
        thinking_level: thinking_level,
        thinking_options: thinking_options
    }
  end

  def observe(%__MODULE__{task_id: id} = entry, {:child_activity, id, activity}, _now),
    do: %{entry | child_activity: Map.merge(entry.child_activity, activity)}

  def observe(%__MODULE__{} = entry, event, now) do
    case apply_event(entry, event, now) do
      ^entry -> entry
      changed -> %{changed | changed_at: now}
    end
  end

  @spec apply_event(t(), term(), integer()) :: t()
  defp apply_event(
         %__MODULE__{task_id: id} = entry,
         {:editor_snapshot, id,
          %{
            status: status,
            checklist: checklist,
            pending_approval: approval,
            pending_question: question
          } = snapshot},
         now
       )
       when is_binary(id) do
    {_revision, todos} = Checklist.snapshot(checklist)
    entry = change_status(%{entry | continue_target: Map.get(snapshot, :continue_target)}, status)

    # A capture replaces live offers, rather than replaying them as new requests.
    entry =
      case approval do
        nil -> %{entry | approval: nil}
        %PublicApproval{} -> apply_event(entry, {:approval_pending, approval}, now)
      end

    failure = Map.get(snapshot, :error)
    jobs = if Map.has_key?(snapshot, :jobs), do: Map.get(snapshot, :jobs) || [], else: entry.jobs

    {turns, turns_unknown?, turns_from_session?} =
      case Map.fetch(snapshot, :completed_turns) do
        {:ok, count} when is_integer(count) and count >= 0 -> {count, false, true}
        {:ok, nil} -> {0, true, true}
        _absent -> {entry.turns, entry.completed_turns_unknown?, entry.turns_from_session?}
      end

    interrupted? =
      if Map.get(snapshot, :interrupted?) == true, do: true, else: entry.interrupted?

    %{
      entry
      | question: question,
        activity: Activity.set_todos(entry.activity, todos),
        jobs: jobs,
        turns: turns,
        completed_turns_unknown?: turns_unknown?,
        turns_from_session?: turns_from_session?,
        interrupted?: interrupted?,
        failure: failure,
        output_refs: if(failure == entry.failure, do: entry.output_refs, else: nil),
        stop_target: Map.get(snapshot, :stop_target),
        child_activity: Map.merge(entry.child_activity, Map.get(snapshot, :child_activity, %{}))
    }
  end

  defp apply_event(%__MODULE__{completed_turns_unknown?: true} = entry, :turn_completed, _now),
    do: %{entry | observed_turn_done?: true, turns_from_session?: true}

  defp apply_event(entry, :turn_completed, _now),
    do: %{entry | turns: entry.turns + 1, turns_from_session?: true}

  defp apply_event(entry, {:status_changed, status}, _now), do: change_status(entry, status)

  defp apply_event(entry, {:display_status_changed, :approval_waiting}, _now), do: entry

  defp apply_event(entry, {:display_status_changed, status}, _now),
    do: change_status(entry, status)

  defp apply_event(entry, {:tool_started, %MingaAgent.Event.ToolStart{} = event}, _now) do
    entry = %{
      entry
      | waiting: nil,
        output_commands: remember_command(entry.output_commands, event),
        task_calls: record_task_call(entry.task_calls, event)
    }

    case event do
      %MingaAgent.Event.ToolStart{execution: :running} ->
        start_running_tool(entry, event.tool_call_id, event.name, event.args)

      %MingaAgent.Event.ToolStart{execution: :waiting} ->
        entry
    end
  end

  defp apply_event(entry, {:tool_executing, id, name, args}, _now),
    do: start_running_tool(entry, id, name, args)

  defp apply_event(entry, {:tool_waiting_for_save, tool_call_id, path}, _now)
       when is_binary(tool_call_id) and is_binary(path) do
    waits = List.keydelete(entry.save_waits, tool_call_id, 0)
    %{entry | save_waits: [{tool_call_id, path} | waits]}
  end

  defp apply_event(entry, {:tool_ended, %MingaAgent.Event.ToolEnd{} = ended}, _now) do
    {command, commands} = Map.pop(entry.output_commands, output_key(ended))
    {outputs, omitted?} = record_output(entry, ended, command)

    %{
      entry
      | save_waits: List.keydelete(entry.save_waits, ended.tool_call_id, 0),
        activity: Activity.finish_tool(entry.activity, ended.tool_call_id),
        check_failed?: entry.check_failed? or failed_verification_tool?(ended),
        outputs: outputs,
        output_commands: commands,
        output_omitted?: omitted?,
        output_refs:
          if(outputs == entry.outputs and omitted? == entry.output_omitted?,
            do: entry.output_refs,
            else: nil
          )
    }
  end

  defp apply_event(entry, {:tool_interrupted, id}, _now) do
    %{
      entry
      | save_waits: List.keydelete(entry.save_waits, id, 0),
        output_commands: Map.delete(entry.output_commands, id),
        activity: Activity.finish_tool(entry.activity, id)
    }
  end

  defp apply_event(entry, {:jobs_changed, jobs}, _now) when is_list(jobs),
    do: %{entry | jobs: jobs}

  defp apply_event(entry, {:todo_plan_updated, todos}, _now) when is_list(todos),
    do: %{entry | activity: Activity.set_todos(entry.activity, todos)}

  defp apply_event(
         %__MODULE__{approval: %PendingApproval{approval: approval}} = entry,
         {:approval_pending, approval},
         _now
       ),
       do: entry

  defp apply_event(entry, {:approval_pending, %PublicApproval{} = approval}, _now),
    do: %{entry | approval: PendingApproval.new(entry.pid, approval)}

  defp apply_event(entry, {:approval_resolved, target, _decision}, _now),
    do: resolve_approval(entry, target)

  defp apply_event(entry, {:title_changed, title}, _now) when is_binary(title),
    do: rename(entry, title)

  defp apply_event(entry, {:question_requested, target, question}, _now),
    do: %{entry | question: {target, question}}

  defp apply_event(%__MODULE__{question: {target, _question}} = entry, {event, target}, _now)
       when event in [:question_answered, :question_cancelled, :question_interrupted],
       do: %{entry | question: nil}

  defp apply_event(entry, {:error, message}, _now) when is_binary(message),
    do: %{entry | status: :error, failure: message, output_refs: nil, waiting: nil}

  defp apply_event(entry, {:model_limit_reached, message}, _now) when is_binary(message),
    do: %{entry | waiting: {:limit, message}}

  defp apply_event(entry, {:retry_scheduled, delay_ms, reason}, now)
       when is_integer(delay_ms) and is_binary(reason),
       do: %{entry | waiting: {:retry, now + delay_ms, reason}}

  # A retried request that streams output is working again; a usage limit stays until the next turn.
  defp apply_event(%__MODULE__{waiting: {:retry, _at, _reason}} = entry, :output_streamed, _now),
    do: %{entry | waiting: nil}

  defp apply_event(entry, _event, _now), do: entry

  @spec start_running_tool(t(), String.t(), String.t(), map()) :: t()
  defp start_running_tool(entry, id, name, args) do
    %{entry | activity: Activity.start_tool(entry.activity, id, name, args), waiting: nil}
  end

  # A tool's start and end both carry its call id, so a command is found again when the call ends.
  @spec output_key(MingaAgent.Event.ToolStart.t() | MingaAgent.Event.ToolEnd.t()) :: term()
  defp output_key(event), do: event.tool_call_id

  @spec remember_command(map(), MingaAgent.Event.ToolStart.t()) :: map()
  defp remember_command(commands, %{name: "shell", args: %{"command" => command}} = event)
       when is_binary(command),
       do: Map.put(commands, output_key(event), command)

  defp remember_command(commands, _event), do: commands

  @spec record_output(t(), MingaAgent.Event.ToolEnd.t(), String.t() | nil) ::
          {[output()], boolean()}
  defp record_output(entry, %{name: name, result: result, outcome: outcome} = ended, command)
       when is_binary(result) and (result != "" or is_binary(command) or outcome == :error) do
    {identity, command_omitted?} = command_identity(name, command)

    identity =
      case ended.output do
        %{job_verdict: {verdict, code}} when is_integer(code) ->
          "#{identity} (#{verdict}, exit #{code})"

        _ ->
          identity
      end

    outputs = [{identity, cut(result)} | entry.outputs]

    omitted? =
      entry.output_omitted? or length(outputs) > @max_outputs or
        byte_size(result) > @max_output_bytes or command_omitted?

    {Enum.take(outputs, @max_outputs), omitted?}
  end

  defp record_output(entry, _ended, _command), do: {entry.outputs, entry.output_omitted?}

  # Command identity is additional metadata, not another unbounded output store.
  @spec command_identity(String.t(), String.t() | nil) :: {String.t(), boolean()}
  defp command_identity(name, nil), do: {name, false}

  defp command_identity(name, command) when byte_size(command) <= 4096,
    do: {"#{name}: #{command}", false}

  defp command_identity(name, command) do
    prefix = command |> binary_part(0, 4096) |> String.replace_invalid()
    {"#{name}: #{prefix}…", true}
  end

  @spec cut(String.t()) :: String.t()
  defp cut(result) when byte_size(result) <= @max_output_bytes, do: result

  defp cut(result) do
    kept = binary_part(result, byte_size(result) - @max_output_bytes, @max_output_bytes)
    "…" <> String.replace_invalid(kept)
  end

  @doc "What the task's tools reported, oldest first, for the output view."
  @spec outputs(t()) :: [output()]
  def outputs(%__MODULE__{outputs: outputs}), do: Enum.reverse(outputs)

  @doc "Stores validated local `file:line` references keyed by the output evidence identity."
  @spec put_output_refs(t(), output_refs() | nil) :: t()
  def put_output_refs(%__MODULE__{} = entry, nil), do: %{entry | output_refs: nil}

  def put_output_refs(%__MODULE__{} = entry, {key, refs_by_line}) when is_map(refs_by_line),
    do: %{entry | output_refs: {key, refs_by_line}}

  @doc "Clears the approval this task is waiting on when `target` names it."
  @spec resolve_approval(t(), MingaAgent.ToolApproval.Target.t()) :: t()
  def resolve_approval(
        %__MODULE__{approval: %PendingApproval{approval: %PublicApproval{target: target}}} =
          entry,
        target
      ),
      do: %{entry | approval: nil}

  def resolve_approval(%__MODULE__{} = entry, _target), do: entry

  @doc """
  Moves the task to the session that replaced its crashed one.

  The new session starts at rest and announces nothing until it works again, so the crashed session's turn, wait and request end here.
  """
  @spec restart(t(), pid(), integer()) :: t()
  def restart(%__MODULE__{} = entry, new_pid, now) when is_pid(new_pid) do
    # The crashed session's alert was withdrawn when it went down.
    %{
      withdraw_alert(entry)
      | pid: new_pid,
        status: :idle,
        approval: nil,
        question: nil,
        waiting: nil,
        save_waits: [],
        stop_target: nil,
        continue_target: nil,
        jobs: [],
        check_failed?: verification_failed?(entry),
        interrupted?: entry.interrupted? or interrupted_by_restart?(entry),
        activity: Activity.finish_turn(entry.activity),
        output_commands: %{},
        changed_at: now
    }
  end

  @doc "Follows the parent task to the session that replaced its crashed one."
  @spec reparent(t(), pid(), pid()) :: t()
  def reparent(%__MODULE__{parent: old} = entry, old, new) when is_pid(new),
    do: %{entry | parent: new}

  def reparent(%__MODULE__{} = entry, _old, _new), do: entry

  @doc "Records the \"needs you\" alert just posted for the task."
  @spec post_alert(t(), <<_::128>>) :: t()
  def post_alert(%__MODULE__{} = entry, <<_::128>> = id), do: %{entry | alert: {:posted, id}}

  @doc "Records that the task's posted alert was withdrawn. It keeps the identity, for a late click."
  @spec withdraw_alert(t()) :: t()
  def withdraw_alert(%__MODULE__{alert: {:posted, id}} = entry),
    do: %{entry | alert: {:withdrawn, id}}

  def withdraw_alert(%__MODULE__{} = entry), do: entry

  @doc "Marks the task stopped: its session ended or the user stopped it."
  @spec stop(t(), integer()) :: t()
  def stop(%__MODULE__{} = entry, now),
    do: %{
      entry
      | status: :stopped,
        approval: nil,
        question: nil,
        waiting: nil,
        save_waits: [],
        jobs: [],
        output_commands: %{},
        changed_at: now
    }

  @spec change_status(t(), term()) :: t()
  defp change_status(%__MODULE__{status: old} = entry, :idle) when old in @working do
    next_turns =
      if entry.completed_turns_unknown? or entry.turns_from_session?,
        do: entry.turns,
        else: entry.turns + 1

    %{
      entry
      | status: :idle,
        continue_target: nil,
        turns: next_turns,
        activity: Activity.finish_turn(entry.activity),
        waiting: nil,
        output_commands: %{},
        save_waits: []
    }
  end

  # A new turn starts from rest, so the last turn's failure or wait is over. While a turn runs, the session
  # re-announces its status (for example on queue changes), and that must not erase a scheduled retry.
  defp change_status(%__MODULE__{status: old} = entry, status)
       when status in @working and old not in @working do
    %{
      entry
      | status: status,
        continue_target: nil,
        worked?: true,
        failure: nil,
        check_failed?: false,
        interrupted?: false,
        output_refs: if(is_nil(entry.failure), do: entry.output_refs, else: nil),
        waiting: nil,
        activity: Activity.apply_status(entry.activity, status)
    }
  end

  defp change_status(entry, status) when status in @working do
    %{
      entry
      | status: status,
        failure: nil,
        output_refs: if(is_nil(entry.failure), do: entry.output_refs, else: nil),
        activity: Activity.apply_status(entry.activity, status)
    }
  end

  defp change_status(entry, :error),
    do: %{entry | status: :error, continue_target: nil, waiting: nil}

  # Stopped means a working turn was stopped. A session at rest that reports :stopped (a restored conversation
  # that never ran a turn, for example) stays at rest.
  defp change_status(%__MODULE__{status: old, continue_target: target} = entry, :stopped)
       when old in @working or is_tuple(target),
       do: %{entry | status: :stopped, save_waits: []}

  defp change_status(entry, :stopped), do: entry

  defp change_status(entry, status) when status in [:idle, :plan],
    do: %{entry | status: status, continue_target: nil}

  defp change_status(entry, _status), do: entry

  @doc """
  True once the session has a goal, so it is a task: it has a title (its first prompt, a goal typed into New task, or a name), or it has started a turn, even one that then failed or was stopped (a resumed conversation announces no first goal).

  An opened conversation that was never prompted is not a task yet, so it shows no row and the drawer can still be empty.
  """
  @spec goal?(t()) :: boolean()
  def goal?(%__MODULE__{title: title}) when is_binary(title), do: true
  def goal?(%__MODULE__{turns: turns}) when turns > 0, do: true
  def goal?(%__MODULE__{worked?: true}), do: true
  def goal?(%__MODULE__{approval: %PendingApproval{}}), do: true
  def goal?(%__MODULE__{question: {_target, _question}}), do: true
  def goal?(%__MODULE__{}), do: false

  @doc "True when the entry's checklist holds any blocked item."
  @spec blocked_checklist?(t()) :: boolean()
  def blocked_checklist?(%__MODULE__{activity: %Activity{todos: todos}}) do
    Enum.any?(todos, &match?(%TodoItem{status: :blocked}, &1))
  end

  @doc "True when any retained job record on the entry was interrupted before an observed end."
  @spec interrupted_job?(t()) :: boolean()
  def interrupted_job?(%__MODULE__{jobs: jobs}) do
    Enum.any?(jobs, &match?(%JobRecord{status: {:interrupted, _reason}}, &1))
  end

  @doc "True when the entry was restarted mid-work or holds any interrupted job record."
  @spec interrupted?(t()) :: boolean()
  def interrupted?(%__MODULE__{interrupted?: true}), do: true
  def interrupted?(%__MODULE__{} = entry), do: interrupted_job?(entry)

  @spec interrupted_by_restart?(t()) :: boolean()
  defp interrupted_by_restart?(%__MODULE__{} = entry) do
    entry.status in @working or not is_nil(entry.approval) or not is_nil(entry.question) or
      entry.save_waits != [] or not is_nil(entry.waiting) or running_job?(entry) or
      interrupted_job?(entry)
  end

  @doc "True when any retained job record on the entry is currently running."
  @spec running_job?(t()) :: boolean()
  def running_job?(%__MODULE__{jobs: jobs}), do: Enum.any?(jobs, &JobRecord.running?/1)

  @doc "True when any job command or service failed, timed out, or crashed without a later completed exit-0 verdict."
  @spec failed_verification_job?(t()) :: boolean()
  def failed_verification_job?(%__MODULE__{jobs: jobs}) do
    jobs
    |> MingaAgent.Session.JobLedger.unresolved_failed_records()
    |> map_size()
    |> Kernel.>(0)
  end

  @doc "True when the entry has a failed shell verification verdict or a failed latest background job."
  @spec verification_failed?(t()) :: boolean()
  def verification_failed?(%__MODULE__{check_failed?: true}), do: true
  def verification_failed?(%__MODULE__{} = entry), do: failed_verification_job?(entry)

  @doc """
  The state the task shows, derived in one place so the drawer, the modeline and notifications agree.

  An open approval needs you before anything else, and so does a question or a file edit that waits for you to save; a retry or a usage limit is waiting, not failed; a finished turn with a failed shell verification check or failed job verdict is `:failed`, with a blocked checklist item is `:waiting`, and with an interrupted job is `:stopped`, never `:done`.
  """
  @spec state(t()) :: state() | nil
  def state(%__MODULE__{approval: %PendingApproval{}}), do: :needs_you
  def state(%__MODULE__{question: {_target, _question}}), do: :needs_you

  def state(%__MODULE__{status: status, save_waits: [_ | _]}) when status in @working,
    do: :needs_you

  def state(%__MODULE__{status: :stopped}), do: :stopped
  def state(%__MODULE__{waiting: {_kind, _detail}}), do: :waiting
  def state(%__MODULE__{waiting: {_kind, _at, _reason}}), do: :waiting
  def state(%__MODULE__{status: :error}), do: :failed
  def state(%__MODULE__{status: status}) when status in @working, do: :working

  def state(%__MODULE__{} = entry) do
    cond do
      verification_failed?(entry) ->
        :failed

      blocked_checklist?(entry) ->
        :waiting

      interrupted?(entry) ->
        :stopped

      (entry.turns > 0 and not entry.completed_turns_unknown?) or entry.observed_turn_done? ->
        :done

      true ->
        nil
    end
  end

  @doc """
  The richer semantic outcome for status projections that distinguish failed verification, blocked checklists, interrupted jobs, and review-ready edits from plain completion.
  """
  @spec outcome(t()) :: outcome() | nil
  def outcome(%__MODULE__{} = entry), do: entry |> state() |> outcome_for_state(entry)

  @spec outcome_for_state(state() | nil, t()) :: outcome() | nil
  defp outcome_for_state(:failed, %__MODULE__{status: status} = entry) do
    if status != :error and verification_failed?(entry), do: :verification_failed, else: :failed
  end

  defp outcome_for_state(:waiting, %__MODULE__{waiting: nil} = entry) do
    if blocked_checklist?(entry), do: :blocked, else: :waiting
  end

  defp outcome_for_state(:stopped, %__MODULE__{status: status} = entry) do
    if status != :stopped and interrupted?(entry), do: :interrupted, else: :stopped
  end

  defp outcome_for_state(nil, %__MODULE__{completed_turns_unknown?: true}), do: :unknown
  defp outcome_for_state(other, _entry), do: other

  @doc "True when the task is currently `:waiting` on a scheduled retry countdown."
  @spec retrying?(t()) :: boolean()
  def retrying?(%__MODULE__{waiting: {:retry, _, _}} = entry), do: state(entry) == :waiting
  def retrying?(%__MODULE__{}), do: false

  @type retry_action :: :retry_start | {:retry_waiting | :continue, stop_target()}

  @doc "The local task's recovery action, if there is one. A failed admitted turn is not a failed start."
  @spec retry_action(t(), MapSet.t({pid(), String.t()})) :: retry_action() | nil
  def retry_action(%__MODULE__{pid: pid} = entry, retryable_starts) when node(pid) == node() do
    case state(entry) do
      :waiting ->
        case entry.stop_target do
          {_, _} = target -> {:retry_waiting, target}
          nil -> nil
        end

      :stopped ->
        case entry.continue_target do
          {_, _} = target -> {:continue, target}
          nil -> nil
        end

      :failed ->
        if MapSet.member?(retryable_starts, {pid, entry.task_id}), do: :retry_start

      _other ->
        nil
    end
  end

  def retry_action(%__MODULE__{}, _retryable_starts), do: nil

  @doc "The task's title, or the words a task without a goal shows."
  @spec title(t()) :: String.t()
  def title(%__MODULE__{title: nil}), do: "New agent"
  def title(%__MODULE__{title: title}), do: title

  @doc """
  What the task is doing, in words, after its state word: "Editing chrome_state.ex · step 2 of 3", "Waiting · rate limited, retry in 40 s".

  `now` is the wall-clock time the words are for, so a retry counts down.
  """
  @spec words(t(), integer()) :: String.t()
  def words(%__MODULE__{} = entry, now) when is_integer(now) do
    entry
    |> state()
    |> state_words(entry, now)
  end

  @spec state_words(state() | nil, t(), integer()) :: String.t()
  defp state_words(state, entry, now) when state in [:needs_you, :waiting, :failed],
    do: join([word(state), reason(entry, now)])

  defp state_words(:working, entry, _now),
    do: join([entry.activity.active_action, step_words(Activity.progress(entry.activity))])

  defp state_words(:stopped, %__MODULE__{status: status} = entry, _now)
       when status != :stopped do
    if interrupted?(entry), do: "Interrupted", else: word(:stopped)
  end

  defp state_words(:stopped, _entry, _now), do: word(:stopped)
  defp state_words(:done, _entry, _now), do: word(:done)

  # A task with a goal that has not begun its first turn, like a drawer-started task before its prompt lands.
  defp state_words(nil, _entry, _now), do: "Starting"

  @doc "The actual reason a task needs attention, is waiting or failed, without its state word."
  @spec reason(t(), integer()) :: String.t() | nil
  def reason(%__MODULE__{} = entry, now), do: state_reason(state(entry), entry, now)

  @doc """
  The actual reason a task needs attention, is waiting or failed, without its state word.

  When `order` is `:countdown_first`, retry waiting rows place `retry in <n> s` before any reason so narrow sidebars never clip the countdown.
  """
  @spec reason(t(), integer(), :reason_first | :countdown_first) :: String.t() | nil
  def reason(%__MODULE__{waiting: {:retry, at, raw_reason}} = entry, now, :countdown_first) do
    if state(entry) == :waiting do
      countdown = "retry in #{seconds_until(at, now)} s"

      case retry_reason(raw_reason) do
        text when is_binary(text) and text != "" -> "#{countdown} · #{text}"
        _empty -> countdown
      end
    else
      reason(entry, now)
    end
  end

  def reason(%__MODULE__{} = entry, now, _order), do: reason(entry, now)

  @spec state_reason(state() | nil, t(), integer()) :: String.t() | nil
  defp state_reason(:needs_you, %__MODULE__{approval: nil, question: nil} = entry, _now),
    do: save_wait_words(entry)

  defp state_reason(:needs_you, %__MODULE__{approval: nil}, _now), do: "has a question"
  defp state_reason(:needs_you, entry, _now), do: request_words(entry.approval)

  defp state_reason(:waiting, %__MODULE__{waiting: {:retry, at, reason}}, now) do
    countdown = "retry in #{seconds_until(at, now)} s"

    case retry_reason(reason) do
      "rate limited" -> "rate limited, #{countdown}"
      other -> "#{countdown} · #{other}"
    end
  end

  defp state_reason(:waiting, %__MODULE__{waiting: {:limit, message}}, _now), do: message

  defp state_reason(:waiting, %__MODULE__{waiting: nil} = entry, _now) do
    if blocked_checklist?(entry), do: "checklist item blocked"
  end

  defp state_reason(:failed, %__MODULE__{status: :error} = entry, _now), do: entry.failure

  defp state_reason(:failed, %__MODULE__{} = entry, _now) do
    if verification_failed?(entry), do: "verification failed", else: entry.failure
  end

  defp state_reason(_state, _entry, _now), do: nil

  @spec failed_verification_tool?(MingaAgent.Event.ToolEnd.t()) :: boolean()
  defp failed_verification_tool?(%MingaAgent.Event.ToolEnd{
         name: "shell",
         output: %Output{job_verdict: {outcome, code}}
       }) do
    not (outcome == :completed and code == 0)
  end

  defp failed_verification_tool?(_ended), do: false

  @doc "What a task that waits for you to save a file says, naming the latest file: \"Waiting for you to save lib/a.ex\", or nil when it does not wait."
  @spec save_wait_words(t()) :: String.t() | nil
  def save_wait_words(%__MODULE__{save_waits: [{_id, path} | _rest]}),
    do: "Waiting for you to save #{path}"

  def save_wait_words(%__MODULE__{}), do: nil

  @spec request_words(PendingApproval.t()) :: String.t()
  defp request_words(%PendingApproval{approval: %PublicApproval{name: name, preview: preview}}),
    do: request_verb(approval_operation(preview, name))

  @typedoc "What a pending approval asks to do: a file change by its kind, a command, a project move, or another tool by name."
  @type operation ::
          :create
          | :write
          | :edit
          | :change
          | :run
          | :move_create
          | :move_existing
          | :move_refused
          | {:use, String.t()}

  @doc "What the task's pending approval asks to do, or nil when it asks for no approval."
  @spec operation(t()) :: operation() | nil
  def operation(%__MODULE__{
        approval: %PendingApproval{approval: %PublicApproval{name: name, preview: preview}}
      }),
      do: approval_operation(preview, name)

  def operation(%__MODULE__{}), do: nil

  # A write names whether it creates its file, as the preview found the file when the request was presented.
  @spec approval_operation(MingaAgent.ToolApproval.Preview.t(), String.t()) :: operation()
  defp approval_operation(%{kind: :diff}, "edit_file"), do: :edit
  defp approval_operation(%{kind: :diff, creates_file?: true}, "write_file"), do: :create
  defp approval_operation(%{kind: :diff}, "write_file"), do: :write
  defp approval_operation(%{kind: :diff}, _name), do: :change
  defp approval_operation(%{kind: :command}, _name), do: :run
  defp approval_operation(%{move_status: :create}, "move_to_project"), do: :move_create
  defp approval_operation(%{move_status: :existing}, "move_to_project"), do: :move_existing
  defp approval_operation(%{move_status: :refused}, "move_to_project"), do: :move_refused
  defp approval_operation(_preview, "move_to_project"), do: :move_existing
  defp approval_operation(_preview, name), do: {:use, name}

  @spec request_verb(operation()) :: String.t()
  defp request_verb(:edit), do: "wants to edit a file"
  defp request_verb(:create), do: "wants to create a file"
  defp request_verb(:write), do: "wants to write a file"
  defp request_verb(:change), do: "wants to change a file"
  defp request_verb(:run), do: "wants to run a command"
  defp request_verb(:move_create), do: "wants to create and move to a project"
  defp request_verb(:move_existing), do: "wants to move to a project"
  defp request_verb(:move_refused), do: "wants to move to an unavailable project"
  defp request_verb({:use, name}), do: "wants to use #{name}"

  @doc "What the task is asking about, or nil when it asks nothing: an approval's preview summary, such as the path `test/a_test.exs` a write targets, or a question's first prompt."
  @spec request(t()) :: String.t() | nil
  def request(%__MODULE__{
        approval: %PendingApproval{approval: %PublicApproval{preview: preview}}
      }),
      do: preview.summary

  def request(%__MODULE__{question: {_target, question}}) do
    [%{prompt: prompt} | _] = MingaAgent.Question.items(question)
    prompt
  end

  def request(%__MODULE__{}), do: nil

  # The provider's reason is a status or an error message; the drawer names the common one in words.
  @spec retry_reason(String.t()) :: String.t()
  defp retry_reason(reason) do
    if Regex.match?(~r/\b429\b|rate.?limit/i, reason), do: "rate limited", else: reason
  end

  @spec step_words({non_neg_integer(), pos_integer()} | nil) :: String.t() | nil
  defp step_words({step, steps}), do: "step #{max(step, 1)} of #{steps}"
  defp step_words(nil), do: nil

  @spec word(state()) :: String.t()
  defp word(state), do: Minga.Design.Tokens.state_word(state)

  @spec join([String.t() | nil]) :: String.t()
  defp join(parts), do: parts |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ")

  @spec seconds_until(integer(), integer()) :: non_neg_integer()
  defp seconds_until(at, now), do: max(0, div(at - now + 999, 1000))

  @spec first_line(String.t()) :: String.t()
  defp first_line(text), do: text |> String.split("\n", parts: 2) |> hd() |> String.trim()

  @spec connection_model_facts(MingaAgent.Session.ConnectionSnapshot.t()) ::
          {String.t() | nil, String.t() | nil, [String.t()] | nil}
  defp connection_model_facts(%MingaAgent.Session.ConnectionSnapshot{
         model_selection: %MingaAgent.ModelSelection{} = selection
       }) do
    {selection.route.display_name, selection.policy.reasoning.effort,
     selection.policy.reasoning.options}
  end

  defp connection_model_facts(
         %MingaAgent.Session.ConnectionSnapshot{
           provider_id: provider_id,
           provider_display_name: display_name,
           provider_model_name: model_name,
           provider_model_label: model_label,
           provider_thinking_level: level
         } = snapshot
       )
       when is_binary(provider_id) and provider_id != "native" do
    model = model_label || model_name || non_empty_string(display_name)
    options = MingaAgent.Session.ConnectionSnapshot.provider_thinking_options(snapshot)
    {model, level, options}
  end

  defp connection_model_facts(%MingaAgent.Session.ConnectionSnapshot{}), do: {nil, nil, nil}

  @spec non_empty_string(String.t() | nil) :: String.t() | nil
  defp non_empty_string(value) when is_binary(value) and value != "", do: value
  defp non_empty_string(_value), do: nil
end
