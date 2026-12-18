defmodule MingaEditor.Shell.Traditional.RejectWorkflow do
  @moduledoc """
  `SPC a d` and `SPC a u`: a reject restores the file on disk, and `SPC a u` rejects a task in every file it edited, open or not (ADR-0012, decision 6).

  A buffer writes its file on a reject only when it has nothing unsaved, so a reject never writes your unsaved text. So `SPC a d` in a buffer with unsaved edits asks "Save <file> and reject the change? (y/n)", and `SPC a u` with unsaved files asks "Save N files and reject the task? (y/n)". `y` drops the task's edits parked on those buffers (and stops a task that is still running), saves through the normal save path, then rejects. A save that stops at its own prompt, or fails, stops the reject for that file.

  `SPC a u` rejects file by file through `Minga.Buffer.TaskReject`: the buffers you have open and the files of the project's review index. The file you pressed it in goes last, deciding exactly the changes the prompt named, and only when every other file succeeded, so pressing `SPC a u` there again finishes the task. *Messages* names each file that was not rejected and why.
  """

  @behaviour MingaEditor.Effect

  alias Minga.Buffer
  alias Minga.Buffer.CancellationGate
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.TaskReject
  alias Minga.Core.Plural
  alias Minga.Session.ReviewIndex
  alias MingaAgent.Session, as: AgentSession
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionStore
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.FocusOwner
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.MessageLog
  alias MingaEditor.PromptUI
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.TaskRejectWrite
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.Prompt.RejectTask
  alias MingaEditor.UI.Prompt.SaveAndRejectChange
  alias MingaEditor.Window

  @typep origin ::
           {MingaEditor.State.Tab.id() | nil, Minga.RenderModel.UI.FocusOwner.t(), pid() | nil,
            Path.t() | nil, Minga.Buffer.Document.position() | nil}
  @enforce_keys [:offer, :task, :title, :count, :buffers, :origin, :generation, :options]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          offer: TaskReject.offer(),
          task: Minga.Buffer.UndoHistory.task(),
          title: String.t() | nil,
          count: pos_integer(),
          buffers: [pid()],
          origin: origin(),
          generation: non_neg_integer(),
          options: [TaskReject.option()]
        }

  @typedoc "The `SPC a d` decision to run once the buffer is saved: its selection and how Vim state settles after it."
  @type change_request ::
          {Buffer.Process.review_selection(), MingaEditor.VimState.PendingKeep.continuation()}

  @typedoc "A confirmed `SPC a d` in a buffer with unsaved edits."
  @type change_context :: %{
          offer: BufferProcess.task_reject_offer(),
          tasks: [String.t()],
          count: pos_integer(),
          continuation: MingaEditor.VimState.PendingKeep.continuation()
        }

  @typep failed_save :: {TaskReject.offer(), term()}

  @typedoc "A confirmed `SPC a u`: the task, the buffer it was pressed in with the exact target the prompt named, and the files to save first."
  @type task_context :: %{
          task: Minga.Buffer.UndoHistory.task(),
          title: String.t() | nil,
          origin: origin(),
          offer: TaskReject.offer(),
          entries: [TaskReject.entry()],
          options: [TaskReject.option()],
          count: pos_integer(),
          unsaved: [TaskReject.offer()],
          saved: %{optional(pid()) => TaskReject.offer()},
          not_saved: [failed_save()],
          halt: CancellationGate.task_halt() | nil
        }

  # ── SPC a d ─────────────────────────────────────────────────────────────

  @doc "Rejects the change `selection` names, asking to save the buffer first when it has unsaved edits."
  @spec reject_change(EditorState.t(), pid(), change_request()) :: EditorState.t()
  def reject_change(state, buffer, {selection, continuation}) do
    case unsaved_file?(buffer) && BufferProcess.prepare_selection_reject(buffer, selection) do
      {:ok, offer, count} ->
        prompt_change(state, offer, count, continuation)

      _clean_or_nothing_to_reject ->
        InFileReview.decide(state, buffer, selection, :reject, continuation)
    end
  catch
    :exit, _reason -> unavailable(state)
  end

  @doc "Rejects an exact Act menu offer, saving unsaved text through the same confirmation."
  @spec reject_offer(
          EditorState.t(),
          pid(),
          BufferProcess.review_target(),
          pos_integer(),
          MingaEditor.VimState.PendingKeep.continuation()
        ) ::
          EditorState.t()
  def reject_offer(state, buffer, target, count, continuation) do
    if unsaved_file?(buffer) do
      case BufferProcess.prepare_selection_reject(buffer, {:offer, target}) do
        {:ok, offer, _units} -> prompt_change(state, offer, count, continuation)
        _stale -> NoticeWorkflow.publish(state, "The change moved. Inspect it again.")
      end
    else
      InFileReview.decide_offer(state, buffer, target, :reject, count, continuation)
    end
  catch
    :exit, _reason -> unavailable(state)
  end

  @spec prompt_change(
          EditorState.t(),
          BufferProcess.task_reject_offer(),
          pos_integer(),
          MingaEditor.VimState.PendingKeep.continuation()
        ) ::
          EditorState.t()
  defp prompt_change(state, offer, count, continuation) do
    target = BufferProcess.selection_reject_target(offer)

    PromptUI.open(state, SaveAndRejectChange,
      kind: :confirm,
      label: SaveAndRejectChange.label(file_name(state, offer.buffer)),
      context: %{
        offer: offer,
        tasks: Buffer.review_target_tasks(target),
        count: count,
        continuation: continuation
      }
    )
  end

  @doc "`y` on the save prompt of `SPC a d`: drops the task's parked edits on the buffer, saves it, then rejects."
  @spec confirm_change(EditorState.t(), change_context()) :: EditorState.t()
  def confirm_change(state, %{offer: offer, tasks: tasks} = context),
    do:
      BufferManagement.save_then_reject(
        state,
        offer,
        {__MODULE__, :change_saved, [context]},
        tasks
      )

  @doc "Runs after the save, acting on the reissued exact offer or naming why it was not saved."
  @spec change_saved(
          EditorState.t(),
          {:saved, BufferProcess.task_reject_offer()} | {:not_saved, term()},
          change_context()
        ) ::
          EditorState.t()
  def change_saved(
        %{workspace: %{buffers: %{active: buffer}}} = state,
        {:saved, %{buffer: buffer} = offer},
        %{count: count, continuation: continuation}
      ),
      do:
        InFileReview.decide_offer(
          state,
          buffer,
          BufferProcess.selection_reject_target(offer),
          :reject,
          count,
          continuation
        )

  def change_saved(state, {:saved, _offer}, _context),
    do:
      NoticeWorkflow.publish(state, "Nothing rejected: the original buffer is no longer focused.")

  def change_saved(state, {:not_saved, reason}, %{offer: %{buffer: buffer}}),
    do:
      not_saved(
        state,
        "Nothing rejected: #{file_name(state, buffer)} #{not_saved_reason(reason)}.",
        reason
      )

  # ── SPC a u ─────────────────────────────────────────────────────────────

  @doc "Offers to reject the task that edited `buffer` most recently, in every file it edited."
  @spec reject_task(EditorState.t(), pid()) :: EditorState.t()
  def reject_task(%EditorState{effect_scheduler: nil} = state, _buffer), do: unavailable(state)

  def reject_task(state, buffer) do
    case BufferProcess.prepare_task_reject(buffer, :latest) do
      {:ok, offer, task, count} -> observe(state, offer, task, count)
      :empty -> NoticeWorkflow.publish(state, "No Minga changes to reject in this buffer")
    end
  catch
    :exit, _reason -> unavailable(state)
  end

  @spec observe(
          EditorState.t(),
          TaskReject.offer(),
          Minga.Buffer.UndoHistory.task(),
          pos_integer()
        ) ::
          EditorState.t()
  defp observe(state, offer, task, count) do
    effect = %__MODULE__{
      offer: offer,
      task: task,
      title: task_title(state, task),
      count: count,
      buffers: BufferRegistry.buffer_inventory(state),
      origin: origin(state),
      generation: state.interaction.generation,
      options: [
        skip: [offer.buffer],
        events_registry: state.extension_surfaces.events_registry,
        acquire_opts: MingaEditor.State.Session.swap_opts(state.session)
      ]
    }

    request = Request.new(effect, :reject_task_scope, Policy.latest_wins(), timeout_ms: 30_000)

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _, _} -> state
      {:error, _reason} -> NoticeWorkflow.publish(state, "Could not inspect the task's changes.")
    end
  end

  @impl true
  @spec run(t()) :: {:ok, {task_context(), TaskReject.scope()}}
  def run(%__MODULE__{} = effect) do
    scope = scope(effect)
    unsaved = for %{unsaved?: true} = offer <- [effect.offer | scope.entries], do: offer

    context = %{
      origin: effect.origin,
      task: effect.task,
      title: effect.title || stored_task_title(effect.task),
      offer: effect.offer,
      count: scope.changes,
      entries: scope.entries,
      options: effect.options,
      unsaved: unsaved,
      saved: %{},
      not_saved: [],
      halt: nil
    }

    {:ok, {context, scope}}
  end

  @spec scope(t()) :: TaskReject.scope()
  defp scope(%__MODULE__{task: {:minga, :untasked}, offer: offer, count: count}),
    do: %{changes: count, files: file_count(offer), complete?: true, entries: []}

  defp scope(%__MODULE__{origin: {_, _, _, root, _cursor}} = effect) do
    scope = TaskReject.scope(effect.task, effect.buffers ++ index_files(root), effect.options)

    %{
      scope
      | changes: scope.changes + effect.count,
        files: scope.files + file_count(effect.offer)
    }
  end

  @spec file_count(TaskReject.offer()) :: 0 | 1
  defp file_count(offer), do: if(is_binary(offer.path), do: 1, else: 0)

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(state, %Outcome{request: %{effect: effect}} = outcome) do
    if Outcome.terminal?(outcome) and not current_observation?(state, effect) do
      {state, Outcome.stale(outcome, :reject_origin_changed)}
    else
      {install_offer(state, outcome.value), outcome}
    end
  end

  @spec current_observation?(EditorState.t(), t()) :: boolean()
  defp current_observation?(state, effect) do
    state.interaction.generation == effect.generation and
      not PromptUI.open?(state) and origin(state) == effect.origin and
      current_offer?(effect.offer)
  end

  @spec current_offer?(TaskReject.offer()) :: boolean()
  defp current_offer?(offer) do
    BufferProcess.task_reject_current?(offer.buffer, offer)
  catch
    :exit, _reason -> false
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {status, _}}) when status in [:completed, :failed], do: true
  def render?(%Outcome{}), do: false

  @spec install_offer(EditorState.t(), Outcome.value()) :: EditorState.t()
  defp install_offer(state, {:completed, {context, scope}}) do
    title = task_title(state, context.task) || context.title

    presentation = RejectTask.presentation(context.task, title, scope, length(context.unsaved))
    PromptUI.open(state, RejectTask, [kind: :review_confirm, context: context] ++ presentation)
  end

  defp install_offer(state, {:failed, _reason}),
    do: NoticeWorkflow.publish(state, "Could not inspect the task's changes.")

  defp install_offer(state, _value), do: state

  @spec origin(EditorState.t()) :: origin()
  defp origin(state) do
    tab =
      case Runtime.traditional_tab_bar(state.shell_runtime) do
        %{active_id: active_id} -> active_id
        _ -> nil
      end

    cursor =
      case Windows.active_struct(state.workspace.windows) do
        %Window{cursor: position} -> position
        _ -> nil
      end

    {tab, FocusOwner.derive(state), state.workspace.buffers.active,
     SessionState.project_root(state.workspace), cursor}
  end

  @doc """
  `y` on the `SPC a u` prompt. Stops the task if it is still running, saves any unsaved files one by one, and then rejects the task in every file.
  """
  @spec confirm_task(EditorState.t(), task_context()) :: EditorState.t()
  def confirm_task(state, context) do
    if origin(state) == context.origin and current_offer?(context.offer) do
      case CancellationGate.begin_task_halt(task_id(context.task)) do
        {:ok, halt} ->
          confirm_halt(state, %{context | halt: halt})

        {:error, :busy} ->
          NoticeWorkflow.publish(
            state,
            "Nothing rejected: another task rejection is still writing."
          )
      end
    else
      NoticeWorkflow.publish(state, "Nothing rejected: the changes moved; run SPC a u again.")
    end
  end

  @spec confirm_halt(EditorState.t(), task_context()) :: EditorState.t()
  defp confirm_halt(state, context) do
    case stop_running(state, context.halt) do
      :ok ->
        if CancellationGate.file_commit_pending?(context.halt),
          do: refuse_halt(state, context.halt),
          else: save_next(state, context)

      {:error, :stop_unconfirmed} ->
        refuse_halt(state, context.halt)
    end
  end

  @spec refuse_halt(EditorState.t(), CancellationGate.task_halt() | nil) :: EditorState.t()
  defp refuse_halt(state, halt) do
    CancellationGate.end_task_halt(halt)

    NoticeWorkflow.publish(
      state,
      "Nothing rejected: couldn't confirm the agent stopped. Run SPC a u again."
    )
  end

  @doc "Runs after each of `SPC a u`'s saves: saves the next unsaved file, then rejects the task in every file."
  @spec task_saved(
          EditorState.t(),
          {:saved, TaskReject.offer()} | {:not_saved, term()},
          task_context()
        ) :: EditorState.t()
  def task_saved(state, result, context) do
    if CancellationGate.task_halt_current?(context.halt),
      do: advance_task_save(state, result, context),
      else: state
  end

  defp advance_task_save(state, {:saved, offer}, %{unsaved: [_saved | rest]} = context) do
    save_next(state, %{
      context
      | unsaved: rest,
        saved: Map.put(context.saved, offer.buffer, offer)
    })
  end

  defp advance_task_save(state, {:not_saved, reason}, %{unsaved: [offer | rest]} = context),
    do:
      save_next(state, %{
        context
        | unsaved: rest,
          not_saved: [{offer, reason} | context.not_saved]
      })

  @spec save_next(EditorState.t(), task_context()) :: EditorState.t()
  defp save_next(state, context) do
    case context.unsaved do
      [] ->
        reject_everywhere(state, context)

      [offer | _rest] ->
        then = {__MODULE__, :task_saved, [context]}

        BufferManagement.save_then_reject(
          state,
          offer,
          then,
          List.wrap(task_id(context.task)),
          {:task, context.halt}
        )
    end
  catch
    kind, reason ->
      CancellationGate.end_task_halt(context.halt)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @spec reject_everywhere(EditorState.t(), task_context()) :: EditorState.t()
  defp reject_everywhere(state, %{offer: origin, not_saved: not_saved} = context) do
    skipped = for {%{buffer: buffer}, _reason} <- not_saved, do: buffer
    options = Keyword.put(context.options, :skip, skipped)

    entries =
      Enum.map(context.entries, fn
        {:unavailable, _} = result -> result
        offer -> Map.get(context.saved, offer.buffer, offer)
      end)

    {last, held} =
      cond do
        origin.buffer in skipped -> {nil, []}
        not_saved != [] -> {nil, [{origin.path, :held}]}
        true -> {Map.get(context.saved, origin.buffer, origin), []}
      end

    finish_or_schedule(state, entries, last, options, held, context)
  end

  @spec finish_or_schedule(
          EditorState.t(),
          [TaskReject.entry()],
          TaskReject.offer() | nil,
          [TaskReject.option()],
          [TaskReject.result()],
          task_context()
        ) :: EditorState.t()
  defp finish_or_schedule(state, [], nil, _options, held, context),
    do: task_rejected(state, context, held)

  defp finish_or_schedule(state, entries, last, options, held, context) do
    case TaskRejectWrite.schedule(
           state,
           context.halt,
           {:decide, entries, last, options, held, context}
         ) do
      :ok ->
        state

      {:error, :write_not_started} ->
        CancellationGate.end_task_halt(context.halt)
        NoticeWorkflow.publish(state, "Could not start Reject all. Run SPC a u again.")

      {:error, :write_outcome_unconfirmed} ->
        task_write_lost(state, context.halt)
    end
  end

  @doc "Releases the halt only after the last confirmed write produces its exact result."
  @spec task_rejected(EditorState.t(), task_context(), [TaskReject.result()]) :: EditorState.t()
  def task_rejected(state, context, results) do
    CancellationGate.end_task_halt(context.halt)
    report(state, context, results, context.not_saved)
  end

  @doc "Stops the sequence when its worker cannot return a confirmed result."
  @spec task_write_lost(EditorState.t(), CancellationGate.task_halt() | nil) :: EditorState.t()
  def task_write_lost(state, halt) do
    CancellationGate.end_task_halt(halt)

    NoticeWorkflow.publish(
      state,
      "Could not confirm the task rejection's writes. Inspect the files before retrying."
    )
  end

  @spec report(EditorState.t(), task_context(), [TaskReject.result()], [failed_save()]) ::
          EditorState.t()
  defp report(state, context, results, not_saved) do
    rejected = for {_path, {:rejected, _steps}} <- results, do: :ok
    failures = known_failures(state, results, not_saved)
    unconfirmed = unconfirmed_writes(state, results, not_saved)
    task_name = RejectTask.task_label(context.task)

    cond do
      unconfirmed != [] ->
        state
        |> log_refusals(task_name, failures)
        |> report_unconfirmed(unconfirmed)

      failures == [] and match?([{_path, {:rejected, _steps}}], results) ->
        NoticeWorkflow.publish(
          state,
          "Rejected #{Plural.count(context.count, "change", "changes")}"
        )

      failures == [] ->
        files = Plural.count(length(rejected), "file", "files")
        NoticeWorkflow.publish(state, "Rejected #{task_name} in #{files}")

      match?([_one], failures) and match?([{_path, _outcome}], results) and rejected == [] ->
        [{_path, outcome}] = results
        NoticeWorkflow.publish(state, single_refusal(outcome))

      true ->
        state = log_refusals(state, task_name, failures)
        NoticeWorkflow.publish(state, summary(task_name, rejected, failures))
    end
  end

  @spec log_refusals(EditorState.t(), String.t(), [String.t()]) :: EditorState.t()
  defp log_refusals(state, _task_name, []), do: state

  defp log_refusals(state, task_name, failures) do
    line = "Did not reject #{task_name} in " <> Enum.join(failures, ", ") <> "."
    MessageLog.append_to_store(state, line, :warning)
  end

  @spec known_failures(EditorState.t(), [TaskReject.result()], [failed_save()]) :: [String.t()]
  defp known_failures(state, results, not_saved) do
    rejects =
      for {path, outcome} <- results,
          not match?({:rejected, _}, outcome),
          outcome != {:error, :write_outcome_unconfirmed},
          do: "#{display(state, path)} (#{why(outcome)})"

    saves =
      for {%{path: path}, reason} <- not_saved,
          reason != :write_outcome_unconfirmed,
          do: "#{display(state, path)} (#{not_saved_reason(reason)})"

    rejects ++ saves
  end

  @spec unconfirmed_writes(EditorState.t(), [TaskReject.result()], [failed_save()]) :: [
          String.t()
        ]
  defp unconfirmed_writes(state, results, not_saved) do
    rejects =
      for {path, {:error, :write_outcome_unconfirmed}} <- results,
          do: "reject in #{display(state, path)}"

    saves =
      for {%{path: path}, :write_outcome_unconfirmed} <- not_saved,
          do: "save in #{display(state, path)}"

    rejects ++ saves
  end

  @spec report_unconfirmed(EditorState.t(), [String.t()]) :: EditorState.t()
  defp report_unconfirmed(state, writes) do
    message = "Could not confirm: #{Enum.join(writes, ", ")}. Inspect the files before retrying."

    state
    |> MessageLog.append_to_store(message, :warning)
    |> NoticeWorkflow.publish(message)
  end

  # Only the file you pressed it in was involved; the buffer already wrote its own line to *Messages*.
  @spec single_refusal(TaskReject.outcome()) :: String.t()
  defp single_refusal({:blocked, :you}), do: "Nothing rejected. Your edit overlaps this task."

  defp single_refusal({:error, :stale_review}),
    do: "Nothing rejected. The changes moved. Open Reject all again."

  defp single_refusal({:error, {:blocked, {:overlaps, _key}}}),
    do: "Nothing rejected. A later Minga task rewrote this task's text. See *Messages*."

  defp single_refusal(outcome), do: "Nothing rejected: #{why(outcome)}"

  @spec summary(String.t(), [:ok], [String.t()]) :: String.t()
  defp summary(_task_name, [], _failures), do: "Nothing rejected. See *Messages*."

  defp summary(task_name, rejected, failures) do
    total = Plural.count(length(rejected) + length(failures), "file", "files")
    "Rejected #{task_name} in #{length(rejected)} of #{total}. See *Messages*."
  end

  @spec why(TaskReject.outcome()) :: String.t()
  defp why(:held), do: "kept until the other files are rejected; run SPC a u here again"
  defp why(:deleted_text_lost), do: "Minga deleted it and its text was not kept after a restart"
  defp why({:blocked, :you}), do: "your edit holds it"
  defp why({:error, :stale_review}), do: "the changes moved; run SPC a u again"
  defp why({:error, :unsaved_edits}), do: "it has unsaved edits"

  defp why({:error, :remote_reject_unfenced}),
    do: "confirmed rejection is unavailable for remote files"

  defp why({:error, {:blocked, {:overlaps, _key}}}), do: "a later Minga task rewrote its text"
  defp why({:error, reason}), do: inspect(reason)

  @spec not_saved_reason(term()) :: String.t()
  defp not_saved_reason(:file_changed), do: "was not saved: the file changed on disk"
  defp not_saved_reason(:formatter_failed), do: "was not saved: the formatter failed"
  defp not_saved_reason(:changed_during_format), do: "was not saved: it changed during formatting"
  defp not_saved_reason(:buffer_closed), do: "was not saved: the buffer closed"
  defp not_saved_reason(reason), do: "was not saved: #{inspect(reason)}"

  @spec index_files(Path.t() | nil) :: [String.t()]
  defp index_files(root) when is_binary(root), do: ReviewIndex.project_files(root)
  defp index_files(nil), do: []

  # The reservation precedes discovery, so even a Session starting under this ID must wait.
  @typep halt_result :: :ok | {:error, :stop_unconfirmed}
  @spec stop_running(EditorState.t(), CancellationGate.task_halt() | nil) :: halt_result()
  defp stop_running(_state, nil), do: :ok

  defp stop_running(state, token) do
    id = CancellationGate.task_halt_id(token)

    if Tasks.remote_task?(state.agent_connection.tasks, id) do
      {:error, :stop_unconfirmed}
    else
      sessions = CancellationGate.task_sessions(id)
      # minga:allow-blocking — Check for a manager-owned shutdown still draining effects.
      registration = SessionManager.session_for_halt(state.agent_connection.session_manager, id)
      confirm_session_halt(registration, sessions, token)
    end
  catch
    :exit, _reason -> {:error, :stop_unconfirmed}
  end

  defp confirm_session_halt({:ok, session}, [], token), do: halt_session(session, token)
  defp confirm_session_halt({:ok, session}, [session], token), do: halt_session(session, token)

  defp confirm_session_halt({:error, :not_found}, [session], token),
    do: halt_session(session, token)

  defp confirm_session_halt({:error, :not_found}, [], _token), do: :ok
  defp confirm_session_halt(_registration, _sessions, _token), do: {:error, :stop_unconfirmed}

  @spec halt_session(pid(), CancellationGate.task_halt()) :: halt_result()
  defp halt_session(session, token) do
    # minga:allow-blocking — Wait for claimed effects and parked edits to settle before saving or rejecting.
    case AgentSession.halt_for_reject(session, token) do
      # The turn has halted and further execution is blocked until reload.
      {:error, :effect_reconciliation_failed} -> :ok
      result -> result
    end
  end

  @spec task_title(EditorState.t(), Minga.Buffer.UndoHistory.task()) :: String.t() | nil
  defp task_title(state, task) do
    case task_id(task) do
      nil -> nil
      id -> Tasks.title_for(state.agent_connection.tasks, id)
    end
  end

  @spec stored_task_title(Minga.Buffer.UndoHistory.task()) :: String.t() | nil
  defp stored_task_title(task) do
    case task_id(task) do
      nil -> nil
      id -> SessionStore.stored_title(id)
    end
  end

  @spec task_id(Minga.Buffer.UndoHistory.task()) :: String.t() | nil
  defp task_id({:minga, id}) when is_binary(id), do: id
  defp task_id(_untasked), do: nil

  @spec unsaved_file?(pid()) :: boolean()
  defp unsaved_file?(buffer), do: Buffer.dirty?(buffer) and Buffer.file_path(buffer) != nil

  @spec not_saved(EditorState.t(), String.t(), term()) :: EditorState.t()
  defp not_saved(state, line, :file_changed) do
    # The save's own warning stays on screen; the reason goes to *Messages*.
    MessageLog.append_to_store(state, line, :warning)
  end

  defp not_saved(state, line, _reason), do: NoticeWorkflow.publish(state, line)

  @spec file_name(EditorState.t(), pid()) :: String.t()
  defp file_name(state, buffer), do: display(state, Buffer.file_path(buffer))

  @spec display(EditorState.t(), String.t() | nil) :: String.t()
  defp display(_state, nil), do: "[no file]"

  defp display(state, path) do
    case SessionState.project_root(state.workspace) do
      root when is_binary(root) -> Path.relative_to(path, root)
      nil -> Path.basename(path)
    end
  end

  @spec unavailable(EditorState.t()) :: EditorState.t()
  defp unavailable(state),
    do: NoticeWorkflow.publish(state, "Nothing rejected. The original buffer is unavailable.")
end
