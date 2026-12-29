defmodule MingaEditor.Agent.SessionFollowUp do
  @moduledoc """
  Work the Editor sent to an Agent session and has not seen answered.

  After a session binds, the Editor can submit its first task or seed an answered Inline Ask. The Sessions sidebar can also request an explicit import. These operations send requests without blocking input and monitor the exact Session until it answers.
  """

  alias MingaAgent.Session
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.SessionStart
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Commands.InlineAsk
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations, Launchpad}
  alias ReqLLM.Message.ContentPart

  @timeout_ms 15_000
  @pending_connect_key :pending_connects

  @typedoc "Work a session start can carry until the session binds. `{:prompt, goal}` starts a task from the tasks drawer."
  @type work ::
          {:seed, [{:user | :assistant, String.t()}]}
          | {:home_prompt, Launchpad.composer_submission()}
          | {:prompt, String.t(), reference()}
          | {:attached_task, String.t(), reference(),
             [MingaAgent.DraftAttachment.text_snapshot()]}
          | {:task_prompt, String.t(), reference(), String.t(), WorkingFolder.launch_selection()}
          | {:mcp_session, String.t() | nil, String.t() | nil}
          | {:connect, MingaAgent.Session.Connection.method()}

  @typedoc "An explicit copy of a legacy saved record, leaving the current conversation intact."
  @type import_request :: {:import, String.t()}

  @typedoc "Work in flight."
  @type pending ::
          work()
          | import_request()
          | :first_task

  @typedoc "Awaiting or overdue requests may still answer; only a definite refusal permits retry."
  @type phase :: {:awaiting, reference()} | :overdue | :refused | :uncertain

  @type t :: %__MODULE__{
          token: reference(),
          request: :gen_server.request_id() | nil,
          conversation: String.t(),
          session: pid(),
          work: pending(),
          phase: phase()
        }

  @enforce_keys [:token, :request, :conversation, :session, :work, :phase]
  @derive {Inspect, except: [:work]}
  defstruct @enforce_keys

  @doc """
  Sends `work` to the exact attached Session and returns at once. A remote Session cannot accept local startup or import work.
  """
  @spec run(
          EditorState.t(),
          String.t(),
          pid(),
          SessionStart.follow_up() | import_request()
        ) ::
          EditorState.t()
  def run(state, _workspace_id, _session, nil), do: state

  def run(state, _workspace_id, _session, {:mcp_session, _label, _model}), do: state

  def run(state, workspace_id, session, {:connect, method})
      when is_pid(session) and node(session) == node() do
    case Conversations.fetch(state, workspace_id) do
      {:ok,
       %Conversation{
         session: ^session,
         ui: %{
           connection: %MingaAgent.Session.ConnectionSnapshot{
             target: %{session: ^session, session_id: ^workspace_id} = target
           }
         }
       }} ->
        MingaEditor.Agent.ConnectionSetup.start(state, target, method)

      {:ok, %Conversation{session: ^session}} ->
        put_pending_connect(state, workspace_id, session, method)

      _unavailable ->
        state
    end
  end

  def run(state, workspace_id, session, {:seed, messages} = work)
      when is_pid(session) and node(session) == node(),
      do:
        track(
          state,
          workspace_id,
          session,
          work,
          Session.request_seed_messages(session, messages)
        )

  def run(state, workspace_id, session, {:home_prompt, draft} = work)
      when is_pid(session) and node(session) == node() do
    {content, text} = home_prompt_content(draft)

    state
    |> MingaEditor.Commands.AgentSession.clear_matching_home_draft(workspace_id, text)
    |> MingaEditor.Commands.AgentSession.track_pending_home_draft(workspace_id, session, draft)
    |> track(
      workspace_id,
      session,
      work,
      Session.request_composer_send(session, :prompt, content, text)
    )
  end

  def run(state, workspace_id, session, {:prompt, goal, id} = work)
      when is_pid(session) and node(session) == node() do
    state
    |> TaskWorkflow.bound(id, session)
    |> track(workspace_id, session, work, Session.request_send_prompt(session, goal))
  end

  def run(state, conversation, session, {:attached_task, goal, id, snapshots} = work)
      when is_pid(session) and node(session) == node() do
    request = Session.request_start_attached_task(session, conversation, goal, snapshots)

    state
    |> TaskWorkflow.bound(id, session)
    |> track(conversation, session, work, request)
  end

  def run(state, conversation, session, {:task_prompt, goal, id, handle, launch} = work)
      when is_pid(session) and node(session) == node() do
    if TaskWorkflow.in_launch_scope?(state, launch) do
      case TaskWorkflow.watch_receipt(state, handle, session) do
        {:ok, state} ->
          request = Session.request_task_prompt(session, goal, handle, launch)
          state |> TaskWorkflow.bound(id, session) |> track(conversation, session, work, request)

        :stale ->
          state
      end
    else
      TaskWorkflow.start_failed(state, work, "The editor no longer has the launch checkout open.")
    end
  end

  def run(state, id, session, {:import, source_id} = work)
      when is_pid(session) and node(session) == node() do
    request = Session.request_copy_legacy_session(session, source_id, id)
    track(state, id, session, work, request)
  end

  def run(state, _, session, {:task_prompt, _, _, _, _} = work) when is_pid(session),
    do: TaskWorkflow.start_failed(state, work, "A task starts only in a local Agent session.")

  def run(state, _conversation, session, {:attached_task, _, _, _} = work) when is_pid(session) do
    message = remote_message(work)
    state |> TaskWorkflow.start_failed(work, message) |> NoticeWorkflow.publish(message)
  end

  def run(state, workspace_id, session, {:home_prompt, draft} = work) when is_pid(session) do
    state
    |> MingaEditor.Commands.AgentSession.restore_home_draft(workspace_id, draft)
    |> NoticeWorkflow.publish(remote_message(work))
  end

  def run(state, _workspace_id, session, work) when is_pid(session),
    do: NoticeWorkflow.publish(state, remote_message(work))

  @spec home_prompt_content(Launchpad.composer_submission()) ::
          {String.t() | [ContentPart.t()], String.t()}
  defp home_prompt_content(text) when is_binary(text), do: {text, text}

  defp home_prompt_content(%{text: text, images: images}) do
    parts =
      Enum.map(images, fn {_id, image} ->
        ContentPart.image(image.bytes, image.media_type, %{filename: Path.basename(image.path)})
      end)

    {if(String.trim(text) == "", do: parts, else: [ContentPart.text(text) | parts]), text}
  end

  @doc "Returns the deferred `{session, method}` waiting for `workspace_id`'s connection snapshot, or nil."
  @spec pending_connect(EditorState.t(), String.t()) ::
          {pid(), MingaAgent.Session.Connection.method()} | nil
  def pending_connect(%EditorState{} = state, workspace_id) when is_binary(workspace_id) do
    state.workspace
    |> SessionState.get_feature_state(:builtin, @pending_connect_key, %{})
    |> Map.get(workspace_id)
  end

  @doc "Runs a deferred standalone `{:connect, method}` once the started session reports its connection target."
  @spec run_pending_connect(
          EditorState.t(),
          pid(),
          MingaAgent.Session.ConnectionTarget.t()
        ) :: EditorState.t()
  def run_pending_connect(
        state,
        session,
        %MingaAgent.Session.ConnectionTarget{session: session, session_id: workspace_id} = target
      )
      when is_pid(session) and node(session) == node() do
    case pop_pending_connect(state, workspace_id, session) do
      {nil, next_state} ->
        next_state

      {method, next_state} ->
        MingaEditor.Agent.ConnectionSetup.start(next_state, target, method)
    end
  end

  def run_pending_connect(state, _session, _target), do: state

  @spec put_pending_connect(
          EditorState.t(),
          String.t(),
          pid(),
          MingaAgent.Session.Connection.method()
        ) :: EditorState.t()
  defp put_pending_connect(state, workspace_id, session, method) do
    pending =
      SessionState.get_feature_state(
        state.workspace,
        :builtin,
        @pending_connect_key,
        %{}
      )

    workspace =
      SessionState.put_feature_state(
        state.workspace,
        :builtin,
        @pending_connect_key,
        Map.put(pending, workspace_id, {session, method})
      )

    %{state | workspace: workspace}
  end

  @spec pop_pending_connect(EditorState.t(), String.t(), pid()) ::
          {MingaAgent.Session.Connection.method() | nil, EditorState.t()}
  defp pop_pending_connect(state, workspace_id, session) do
    pending =
      SessionState.get_feature_state(
        state.workspace,
        :builtin,
        @pending_connect_key,
        %{}
      )

    case Map.get(pending, workspace_id) do
      {^session, method} ->
        remaining = Map.delete(pending, workspace_id)

        workspace =
          if remaining == %{} do
            SessionState.drop_feature_state(
              state.workspace,
              :builtin,
              @pending_connect_key
            )
          else
            SessionState.put_feature_state(
              state.workspace,
              :builtin,
              @pending_connect_key,
              remaining
            )
          end

        {method, %{state | workspace: workspace}}

      _other ->
        {nil, state}
    end
  end

  @doc "Handles a follow-up reply or request monitor without intercepting unrelated messages."
  @spec response(EditorState.t(), term()) :: {:handled, EditorState.t()} | :unrelated
  def response(%EditorState{agent_connection: %{session_follow_ups: follow_ups}} = state, message) do
    Enum.find_value(follow_ups, :unrelated, fn
      {_token, %{request: nil}} ->
        nil

      {_token, follow_up} ->
        case :gen_server.check_response(message, follow_up.request) do
          :no_reply -> nil
          reply -> {:handled, settle(state, follow_up, reply)}
        end
    end)
  end

  @doc "Reports a follow-up the session has not answered by its deadline; a later reply still settles it."
  @spec timeout(EditorState.t(), reference()) :: EditorState.t()
  def timeout(%EditorState{agent_connection: %{session_follow_ups: follow_ups}} = state, token) do
    case Map.get(follow_ups, token) do
      %__MODULE__{phase: {:awaiting, _timer}} = follow_up ->
        state
        |> EditorState.track_agent_session_follow_up(%{follow_up | phase: :overdue})
        |> NoticeWorkflow.publish(overdue_message(follow_up.work))

      _settled_or_overdue ->
        state
    end
  end

  @spec track(
          EditorState.t(),
          String.t(),
          pid(),
          pending(),
          :gen_server.request_id() | nil
        ) ::
          EditorState.t()
  @spec track(
          EditorState.t(),
          String.t(),
          pid(),
          pending(),
          :gen_server.request_id() | nil,
          reference()
        ) :: EditorState.t()
  defp track(state, workspace_id, session, work, request, token \\ make_ref()) do
    timer = Process.send_after(self(), {:agent_session_follow_up_timeout, token}, @timeout_ms)

    EditorState.track_agent_session_follow_up(state, %__MODULE__{
      token: token,
      request: request,
      conversation: workspace_id,
      session: session,
      work: work,
      phase: {:awaiting, timer}
    })
  end

  @doc "Whether the conversation's first attached turn is still being adopted or admitted."
  @spec attached_task_pending?(EditorState.t(), String.t() | nil) :: boolean()
  def attached_task_pending?(
        %EditorState{agent_connection: %{session_follow_ups: follow_ups}},
        id
      ) do
    Enum.any?(follow_ups, fn
      {_, %{conversation: ^id, work: {:attached_task, _, _, _}}} ->
        true

      {_, %{conversation: ^id, work: :first_task, phase: phase}} ->
        phase != :refused

      _other ->
        false
    end)
  end

  @doc "Whether the adopted, editable first turn still awaits admission."
  @spec first_task_open?(EditorState.t(), String.t() | nil) :: boolean()
  def first_task_open?(state, record) do
    match?(%{work: :first_task, phase: :refused}, first_task(state, record))
  end

  @doc "Claims the exact adopted first turn before a canonical composer request leaves the Editor."
  @spec claim_composer(EditorState.t(), String.t(), pid(), Session.composer_send(), reference()) ::
          {:ok, EditorState.t(), Session.composer_send()} | {:error, String.t()}
  def claim_composer(state, record, session, send, token) do
    case first_task(state, record) do
      nil ->
        {:ok, state, send}

      %{work: :first_task, phase: :refused, session: ^session} = follow_up ->
        with {:attached, ^record, shown} <- send,
             {:ok, revision, ^shown} when is_integer(revision) <-
               MingaEditor.Agent.DraftWorkflow.first_task_offer(state, record, session),
             :ok <- confirm_current_session(state, follow_up) do
          claimed =
            state
            |> EditorState.finish_agent_session_follow_up(follow_up.token)
            |> track(record, session, :first_task, nil, token)

          {:ok, claimed, {:first_task, record, revision, shown}}
        else
          _changed ->
            {:error,
             "The first task's saved draft changed or is not ready. Review it and send again."}
        end

      _pending ->
        {:error, "The first task has not been confirmed on this session. Do not send again."}
    end
  end

  @doc "Settles only the correlated first-turn claim, before the composer releases another press."
  @spec composer_answered(EditorState.t(), MingaEditor.Agent.TurnRequest.t(), term()) ::
          {EditorState.t(), term()}
  def composer_answered(
        state,
        %{
          token: token,
          conversation: record,
          session: session,
          work: {:send, {:first_task, record, revision, _}, _, _}
        },
        answer
      ) do
    case Map.get(state.agent_connection.session_follow_ups, token) do
      %{conversation: ^record, session: ^session, work: :first_task, request: nil, phase: phase} =
          claim
      when phase == :overdue or elem(phase, 0) == :awaiting ->
        cancel_timer(phase)
        state = EditorState.finish_agent_session_follow_up(state, token)

        if current_session?(state, claim) do
          settle_composer_answer(state, claim, revision, answer)
        else
          {first_task_uncertain(state, claim), :session_down}
        end

      _stale ->
        {state, :session_down}
    end
  end

  def composer_answered(state, _request, answer), do: {state, answer}

  @spec confirm_current_session(EditorState.t(), t()) :: :ok | {:error, :session_changed}
  defp confirm_current_session(state, follow_up) do
    if current_session?(state, follow_up), do: :ok, else: {:error, :session_changed}
  end

  @spec settle_composer_answer(EditorState.t(), t(), non_neg_integer(), term()) ::
          {EditorState.t(), term()}
  defp settle_composer_answer(state, claim, revision, answer) do
    case answer do
      {:ok, consumed} when consumed == revision + 1 ->
        {state, answer}

      {:accepted, consumed, _} when consumed == revision + 1 ->
        {state, answer}

      {:error, {:conversation_persistence_failed, {:draft_commit_uncertain, _, _, _}}} ->
        {first_task_uncertain(state, claim), answer}

      {:error, reason} ->
        {first_task_refused(state, claim, reason), answer}

      _unconfirmed ->
        {first_task_uncertain(state, claim), :session_down}
    end
  end

  @spec first_task(EditorState.t(), String.t() | nil) :: t() | nil
  defp first_task(state, record) do
    Enum.find_value(state.agent_connection.session_follow_ups, fn
      {_, %{conversation: ^record, work: :first_task} = follow_up} -> follow_up
      {_, %{conversation: ^record, work: {:attached_task, _, _, _}} = follow_up} -> follow_up
      _ -> nil
    end)
  end

  @spec current_session?(EditorState.t(), t()) :: boolean()
  defp current_session?(state, %{conversation: record, session: session}) do
    case Conversations.fetch(state, record) do
      {:ok, %Conversation{session: ^session}} ->
        true

      {:ok, _replacement} ->
        false

      :error ->
        match?(
          {:ok, _},
          MingaEditor.Agent.Tasks.fetch(state.agent_connection.tasks, session, record)
        )
    end
  end

  @doc "Identifies definitely refused attached starts still bound to their original session."
  @spec retryable_attached_tasks(EditorState.t()) :: MapSet.t({pid(), String.t()})
  def retryable_attached_tasks(state) do
    Enum.reduce(state.agent_connection.session_follow_ups, MapSet.new(), fn
      {_, %{phase: :refused, session: session, conversation: record, work: work} = follow_up},
      retries
      when node(session) == node() and
             (work == :first_task or (is_tuple(work) and elem(work, 0) == :attached_task)) ->
        if current_session?(state, follow_up),
          do: MapSet.put(retries, {session, record}),
          else: retries

      _, retries ->
        retries
    end)
  end

  @doc "Retries only a definitely refused first attached turn, on its original session."
  @spec retry_attached_task(EditorState.t(), pid(), String.t() | nil) ::
          {:handled, EditorState.t()} | :unrelated
  def retry_attached_task(state, session, record) do
    follow_up =
      Enum.find_value(state.agent_connection.session_follow_ups, fn
        {_, %{work: {:attached_task, _, _, _}} = follow_up} ->
          matching_task(follow_up, session, record)

        {_, %{work: :first_task} = follow_up} ->
          matching_task(follow_up, session, record)

        _other ->
          nil
      end)

    case follow_up do
      nil ->
        :unrelated

      %{phase: :refused, session: ^session} ->
        if current_session?(state, follow_up),
          do: {:handled, retry_refused(state, follow_up)},
          else:
            {:handled,
             NoticeWorkflow.publish(
               state,
               "The original first-task session changed. Do not send again."
             )}

      _pending_or_uncertain ->
        {:handled,
         NoticeWorkflow.publish(
           state,
           "The first task has not been confirmed on this session. Do not send again."
         )}
    end
  end

  @spec matching_task(t(), pid(), String.t() | nil) :: t() | nil
  defp matching_task(follow_up, session, record) do
    if follow_up.conversation == record or (is_nil(record) and follow_up.session == session),
      do: follow_up
  end

  @spec retry_refused(EditorState.t(), t()) :: EditorState.t()
  defp retry_refused(state, %{
         token: token,
         session: session,
         conversation: record,
         work: {:attached_task, goal, _, snapshots} = work
       }) do
    state
    |> EditorState.finish_agent_session_follow_up(token)
    |> track(
      record,
      session,
      work,
      Session.request_start_attached_task(session, record, goal, snapshots)
    )
  end

  defp retry_refused(
         state,
         %{session: session, conversation: record, work: :first_task} = follow_up
       ) do
    case MingaEditor.Agent.DraftWorkflow.first_task_offer(state, record, session) do
      {:ok, revision, shown} ->
        state
        |> EditorState.finish_agent_session_follow_up(follow_up.token)
        |> track(
          record,
          session,
          :first_task,
          Session.request_admit_attached_task(session, record, revision, shown)
        )

      {:error, message} ->
        NoticeWorkflow.publish(state, message)
    end
  end

  @spec settle(EditorState.t(), t(), {:reply, term()} | {:error, {term(), term()}}) ::
          EditorState.t()
  defp settle(state, follow_up, reply) do
    cancel_timer(follow_up.phase)
    state = EditorState.finish_agent_session_follow_up(state, follow_up.token)

    if (follow_up.work == :first_task or match?({:attached_task, _, _, _}, follow_up.work)) and
         not current_session?(state, follow_up) do
      first_task_uncertain(state, follow_up)
    else
      case reply do
        {:reply, result} -> answered(state, follow_up, result)
        {:error, {_reason, _session}} -> exited(state, follow_up)
      end
    end
  end

  @spec exited(EditorState.t(), t()) :: EditorState.t()
  defp exited(state, %__MODULE__{work: {:import, _source_id}}),
    do: SessionsSidebarWorkflow.imported(state, {:error, :stale_session})

  defp exited(state, %__MODULE__{work: {:task_prompt, _goal, _id, handle, _launch}}),
    do:
      TaskWorkflow.refuse_receipt(
        state,
        handle,
        :failed,
        "The session exited before accepting the task."
      )

  defp exited(state, %{work: {:attached_task, _, _, _}} = follow_up),
    do: first_task_uncertain(state, follow_up)

  defp exited(state, %{work: :first_task} = follow_up),
    do: first_task_uncertain(state, follow_up)

  defp exited(state, %__MODULE__{work: {:home_prompt, draft}} = follow_up) do
    message = exited_message(follow_up.work)

    state
    |> MingaEditor.Commands.AgentSession.restore_pending_home_draft_for(
      follow_up.conversation,
      follow_up.session,
      draft,
      message
    )
    |> NoticeWorkflow.publish(message)
  end

  defp exited(state, %__MODULE__{work: work}),
    do: NoticeWorkflow.publish(state, exited_message(work))

  @spec answered(EditorState.t(), t(), term()) :: EditorState.t()
  defp answered(state, %__MODULE__{work: {:import, _source_id}} = follow_up, {:ok, id}) do
    if shown?(state, follow_up),
      do: MingaEditor.Commands.Agent.open_session(state, id),
      else: NoticeWorkflow.publish(state, "Imported conversation saved in Sessions.")
  end

  defp answered(state, %__MODULE__{work: {:import, _source_id}}, {:error, _} = error),
    do: SessionsSidebarWorkflow.imported(state, error)

  defp answered(state, %__MODULE__{work: {:home_prompt, _draft}}, :ok), do: state

  defp answered(state, %__MODULE__{work: {:home_prompt, _draft}} = follow_up, {:queued, _kind}) do
    MingaEditor.Commands.AgentSession.clear_pending_home_draft(state, follow_up.session)
  end

  defp answered(
         state,
         %__MODULE__{work: {:home_prompt, _draft}} = follow_up,
         {:sent, {_record, _request, _next} = target}
       ) do
    MingaEditor.Agent.StatusEventWorkflow.queue_target_changed(state, follow_up.session, target)
  end

  defp answered(state, %__MODULE__{work: {:home_prompt, _draft}}, {:sent, _target}), do: state

  defp answered(
         state,
         %__MODULE__{work: {:home_prompt, draft}} = follow_up,
         {:error, reason}
       ) do
    message = "Could not send prompt: #{prompt_error(reason)}"

    state
    |> MingaEditor.Commands.AgentSession.restore_pending_home_draft_for(
      follow_up.conversation,
      follow_up.session,
      draft,
      message
    )
    |> NoticeWorkflow.publish(message)
  end

  defp answered(state, %__MODULE__{work: {:prompt, _goal, _id}}, :ok), do: state

  defp answered(state, %__MODULE__{work: {:prompt, _goal, _id}}, {:queued, _kind}), do: state

  defp answered(state, %{work: {:attached_task, _, _, _}} = follow_up, {:ok, revision, shown}) do
    # The durable draft becomes the only editable authority. Keep no original revision or attachment list for retry.
    track(
      state,
      follow_up.conversation,
      follow_up.session,
      :first_task,
      Session.request_admit_attached_task(
        follow_up.session,
        follow_up.conversation,
        revision,
        shown
      )
    )
  end

  defp answered(state, %{work: :first_task} = follow_up, {:ok, revision}),
    do: finish_adopted_task(state, follow_up, revision)

  defp answered(state, %{work: :first_task} = follow_up, {:accepted, revision, _}),
    do: finish_adopted_task(state, follow_up, revision)

  defp answered(
         state,
         %{work: {:attached_task, _, _, _}} = follow_up,
         {:error, {:draft_commit_uncertain, _, _, _}}
       ),
       do: first_task_uncertain(state, follow_up)

  defp answered(
         state,
         %{work: :first_task} = follow_up,
         {:error, {:conversation_persistence_failed, {:draft_commit_uncertain, _, _, _}}}
       ),
       do: first_task_uncertain(state, follow_up)

  defp answered(state, %{work: {:attached_task, _, _, _}} = follow_up, {:error, reason}),
    do: first_task_refused(state, follow_up, reason)

  defp answered(state, %{work: :first_task} = follow_up, {:error, reason}) do
    state
    |> first_task_refused(follow_up, reason)
    |> bind_adopted_draft(follow_up)
    |> MingaEditor.Agent.DraftWorkflow.rearm_first_task(follow_up.conversation)
  end

  defp answered(state, %__MODULE__{work: {:task_prompt, _, _, _, _}}, :ok), do: state

  defp answered(state, %__MODULE__{work: {:task_prompt, _, _, _, _}}, {:sent, _target}), do: state

  defp answered(
         state,
         %__MODULE__{work: {:task_prompt, _, _, handle, _}},
         {:error, :task_stopped}
       ),
       do:
         TaskWorkflow.refuse_receipt(
           state,
           handle,
           :stopped,
           "The task was stopped before it started."
         )

  defp answered(
         state,
         %__MODULE__{work: {:task_prompt, _, _, handle, _}, session: session},
         {:error, reason}
       ) do
    message = "did not start: #{prompt_error(reason)}"

    state
    |> TaskWorkflow.refuse_receipt(handle, :failed, message)
    |> TaskWorkflow.observe(session, {:error, message})
  end

  # The task's row says why it did not start, so the drawer never shows a task that is quietly doing nothing.
  defp answered(state, %__MODULE__{work: {:prompt, _goal, _id}} = follow_up, {:error, reason}) do
    message = "did not start: #{prompt_error(reason)}"

    state
    |> MingaEditor.Agent.TaskWorkflow.observe(follow_up.session, {:error, message})
    |> NoticeWorkflow.publish("The new task " <> message)
  end

  defp answered(state, %__MODULE__{work: {:seed, _messages}} = follow_up, :ok),
    do: InlineAsk.show_seeded_session(state, follow_up.session)

  defp answered(state, %__MODULE__{work: {:seed, _messages}} = follow_up, {:error, reason}),
    do: report_in_session(state, follow_up.session, InlineAsk.seed_failure_message(reason))

  @spec first_task_refused(EditorState.t(), t(), term()) :: EditorState.t()
  defp first_task_refused(state, follow_up, reason) do
    message = "did not start: #{prompt_error(reason)}"

    state
    |> EditorState.track_agent_session_follow_up(%{follow_up | request: nil, phase: :refused})
    |> TaskWorkflow.observe(follow_up.session, {:error, message})
    |> NoticeWorkflow.publish("The new task " <> message)
  end

  @spec first_task_uncertain(EditorState.t(), t()) :: EditorState.t()
  defp first_task_uncertain(state, follow_up) do
    message = "The new task could not be confirmed. Do not send again."

    state
    |> EditorState.track_agent_session_follow_up(%{follow_up | request: nil, phase: :uncertain})
    |> TaskWorkflow.observe(follow_up.session, {:error, message})
    |> NoticeWorkflow.publish(message)
  end

  # The failure appears in the conversation that asked for the work.
  @spec report_in_session(EditorState.t(), pid(), String.t()) :: EditorState.t()
  defp report_in_session(state, session, message) do
    Minga.Log.warning(:agent, "[Agent] #{message}")
    Session.add_system_message(session, message, :error)
    state
  end

  @spec shown?(EditorState.t(), t()) :: boolean()
  defp shown?(state, %__MODULE__{conversation: id, session: session}) do
    Conversations.focused_id(state) == id and
      match?({:ok, %Conversation{session: ^session}}, Conversations.fetch(state, id))
  end

  @spec finish_adopted_task(EditorState.t(), t(), non_neg_integer()) :: EditorState.t()
  defp finish_adopted_task(
         state,
         %{conversation: id, session: session, work: :first_task} = follow_up,
         revision
       ) do
    state
    |> MingaEditor.Agent.DraftWorkflow.first_task_admitted(
      id,
      {session, id},
      revision - 1,
      revision
    )
    |> bind_adopted_draft(follow_up)
  end

  @spec bind_adopted_draft(EditorState.t(), t()) :: EditorState.t()
  defp bind_adopted_draft(%{last_conversation: id} = state, %__MODULE__{
         conversation: id,
         session: session
       }) do
    if Conversations.session(state) == session,
      do: MingaEditor.Agent.DraftWorkflow.bind(state),
      else: state
  end

  defp bind_adopted_draft(state, _follow_up), do: state

  @spec overdue_message(pending()) :: String.t()
  defp overdue_message({:import, _source_id}),
    do: "Could not confirm that the legacy conversation was imported."

  defp overdue_message({:seed, _messages}),
    do: "Inline Ask history has not been added to the agent session after 15 seconds."

  defp overdue_message({:home_prompt, _}), do: "The session has not yet answered the prompt."

  defp overdue_message({:prompt, _, _}), do: "The session has not yet answered the new task."

  defp overdue_message({:attached_task, _, _, _}),
    do: "The session has not yet confirmed captured context. Do not send again."

  defp overdue_message(:first_task),
    do: "The session has not yet answered the new task. Do not send again."

  defp overdue_message({:task_prompt, _, _, _, _}),
    do: "The session has not yet answered the new task."

  @spec remote_message(work() | import_request()) :: String.t()
  defp remote_message({:home_prompt, _}),
    do: "A prompt can be sent only in a local Agent session."

  defp remote_message({:prompt, _goal, _id}),
    do: "A task starts only in a local Agent session."

  defp remote_message({:attached_task, _, _, _}),
    do: "A task with captured context starts only in a local Agent session."

  defp remote_message({:seed, _messages}),
    do: "Inline Ask history can be added only to a local Agent session."

  defp remote_message({:import, _source_id}),
    do: "Legacy sessions can be imported only from a local conversation."

  @spec exited_message(pending()) :: String.t()

  defp exited_message({:seed, _messages}),
    do: "The agent session stopped before Inline Ask history was added."

  defp exited_message({:home_prompt, _}),
    do: "The agent session stopped before the prompt was sent."

  defp exited_message({:prompt, _goal, _id}),
    do: "The agent session stopped before the new task started."

  @spec prompt_error(term()) :: String.t()
  defp prompt_error(reason) when is_binary(reason), do: reason
  defp prompt_error(:credentials_not_configured), do: "no model is set up (SPC m m picks one)"
  defp prompt_error(:credentials_pending), do: "sign-in has not finished"
  defp prompt_error(:provider_not_ready), do: "the model was still starting"
  defp prompt_error(:project_mismatch), do: "the working folder did not match the launch checkout"
  defp prompt_error(:task_session_busy), do: "the conversation already had an active turn"
  defp prompt_error(:not_persistent), do: "the conversation does not support saved context"

  defp prompt_error(:attachment_route_unsupported),
    do: "the selected model cannot accept text attachments"

  defp prompt_error({:images_unsupported, _count}), do: "the selected model cannot accept images"

  defp prompt_error(:draft_attachments_too_large), do: "context exceeds the model's prompt limit"
  defp prompt_error({:stale_draft_revision, _}), do: "the new conversation's draft changed"
  defp prompt_error(:draft_attachments_changed), do: "the saved first draft changed"

  defp prompt_error(reason) when reason in [:eisdir, :enospc, :eacces, :erofs, :disk_full],
    do: "the captured context could not be saved to disk"

  defp prompt_error({:hook_veto, message}), do: message
  defp prompt_error(:draining), do: "the session is closing"
  defp prompt_error(:effect_reconciliation_required), do: "tool changes need reconciliation"
  defp prompt_error(:prompt_queue_full), do: "the prompt queue is full"

  defp prompt_error({:provider_route_restore_failed, detail}),
    do: MingaEditor.Agent.ErrorWords.describe(detail)

  defp prompt_error(reason) do
    Minga.Log.warning(:agent, "[Agent] prompt refused: #{inspect(reason)}")
    MingaEditor.Agent.ErrorWords.describe(reason)
  end

  @spec cancel_timer(phase()) :: :ok
  defp cancel_timer({:awaiting, timer}) do
    Process.cancel_timer(timer, async: true, info: false)
    :ok
  end

  defp cancel_timer(:overdue), do: :ok
end
