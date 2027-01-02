defmodule MingaEditor.Agent.TurnRequest do
  @moduledoc """
  A composer send or a stop the Editor asked an Agent session for and has not seen answered.

  A Session admits a send only after its provider has prepared the request, which can take seconds, and it handles a stop only between its other work. The Editor therefore never calls the Session for either (#4296). It sends one `:gen_server.send_request/2` and keeps this record until the reply arrives. The request monitors the Session, so a Session that exits answers with its exit. A Session on another node is asked by a worker under the effect scheduler, which the record monitors in the same way.

  A send belongs to the composer it was pressed in. While it is out, that composer counts the pressed text as taken (`MingaEditor.Agent.DraftWorkflow.begin_send/3`), so a second press never sends the same text again. The answer is applied to that conversation's composer whether or not it is still in front; `MingaEditor.Commands.Agent.settle_turn_request/3` says what each answer means. A send that never got an answer keeps its text.
  """

  alias Minga.Distribution.Work
  alias MingaAgent.Session
  alias MingaAgent.Session.TurnExecution
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.QuestionResponse
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState

  @typedoc "Standalone admission of a recalled prompt."
  @type recall_delivery ::
          {:send, String.t()} | {:queue, Session.queue_target(), TurnExecution.prompt_kind()}

  @typedoc "A composer send, or an operation on an exact turn."
  @type work ::
          {:send, Session.composer_send(), TurnExecution.content(), raw :: String.t()}
          | {:recall, recall_delivery(), TurnExecution.content(), String.t(), reference()}
          | {:stop, {String.t(), String.t()}}
          | {:stop_child, String.t()}
          | {:continue, {String.t(), String.t()}}
          | {:retry_send_error, pos_integer(), pos_integer()}

  @typedoc "How the answer comes back: a local Session's reply, or a worker asking a Session on another node. `:unsent` until the request has started."
  @type transport ::
          {:request, :gen_server.request_id()} | {:worker, reference()} | :unsent

  @typedoc "What the Session answered, or `:session_down` when it exited or could not be asked."
  @type answer :: term() | :session_down

  @type t :: %__MODULE__{
          token: reference(),
          transport: transport(),
          conversation: String.t() | nil,
          session: pid(),
          work: work(),
          draft_adoption: reference() | nil
        }

  @enforce_keys [:token, :transport, :conversation, :session, :work]
  defstruct [:draft_adoption | @enforce_keys]

  @doc """
  Sends `content` from the composer in front to `session` and returns at once. `raw` is the composer text the press took, or `:all` for a press that takes everything the composer holds.

  The composer keeps its text until the Session answers. A composer that already has a send out is refused with one line, and its text stays.
  """
  @spec deliver(
          EditorState.t(),
          pid(),
          Session.composer_send(),
          TurnExecution.content(),
          String.t() | :all
        ) :: EditorState.t()
  def deliver(%EditorState{} = state, session, send, content, raw) when is_pid(session) do
    owner = DraftWorkflow.front_owner(state)

    if is_binary(owner) and not sending_from?(state, owner),
      do: begin_send(state, owner, session, {send, content}, raw),
      else: refuse_second_send(state)
  end

  @doc "Submits the displayed recall independently of the conversation's saved draft."
  @spec recall(EditorState.t(), pid(), recall_delivery(), TurnExecution.content()) ::
          EditorState.t()
  def recall(state, session, delivery, content) when is_pid(session) do
    owner = DraftWorkflow.front_owner(state)
    ui = state.workspace.agent_ui
    selection = ui.panel.history_selection

    cond do
      not is_binary(owner) or not is_reference(selection) ->
        state

      MingaEditor.Agent.SessionFollowUp.first_task_open?(state, owner) or
          MingaEditor.Agent.SessionFollowUp.attached_task_pending?(state, owner) ->
        NoticeWorkflow.publish(
          state,
          "Edit the recalled prompt to use it as the first task's draft."
        )

      sending_from?(state, owner) ->
        refuse_second_send(state)

      true ->
        ask(state, %__MODULE__{
          token: make_ref(),
          transport: :unsent,
          conversation: owner,
          session: session,
          work: {:recall, delivery, content, PromptBuffer.input_text(ui), selection}
        })
    end
  end

  @spec begin_send(
          EditorState.t(),
          String.t(),
          pid(),
          {Session.composer_send(), TurnExecution.content()},
          String.t() | :all
        ) :: EditorState.t()
  defp begin_send(state, owner, session, {send, content}, pressed) do
    token = make_ref()
    # A first turn consumes the entire exact saved draft, never a held prefix of it.
    if MingaEditor.Agent.SessionFollowUp.first_task_open?(state, owner) and
         pressed != :all and not DraftWorkflow.only_pressed_text?(state, pressed) do
      NoticeWorkflow.publish(
        state,
        "The first task's saved draft changed. Review it and send again."
      )
    else
      begin_exact_send(state, owner, session, send, content, pressed, token)
    end
  end

  @spec begin_exact_send(
          EditorState.t(),
          String.t(),
          pid(),
          Session.composer_send(),
          TurnExecution.content(),
          String.t() | :all,
          reference()
        ) :: EditorState.t()
  defp begin_exact_send(state, owner, session, send, content, pressed, token) do
    with {:ok, claimed, exact_send} <-
           MingaEditor.Agent.SessionFollowUp.claim_composer(state, owner, session, send, token),
         {:ok, raw, save} <- DraftWorkflow.prepare_send(claimed, token, pressed) do
      request = %__MODULE__{
        token: token,
        transport: :unsent,
        conversation: owner,
        session: session,
        work: {:send, exact_send, content, raw}
      }

      start_exact_send(claimed, request, save)
    else
      {:error, message} -> NoticeWorkflow.publish(state, message)
      :pending -> refuse_second_send(state)
    end
  end

  @spec start_exact_send(EditorState.t(), t(), MingaEditor.Agent.DraftSave.t() | nil) ::
          EditorState.t()
  defp start_exact_send(
         state,
         %__MODULE__{token: token, session: session, work: work} = request,
         save
       ) do
    case start(state, token, session, work) do
      {:ok, transport} ->
        state = DraftWorkflow.accept_send(state, save)

        request = %{
          request
          | transport: transport,
            draft_adoption: state.workspace.agent_ui.draft_adoption
        }

        EditorState.track_agent_turn_request(state, request)

      :error ->
        AgentCommands.settle_turn_request(state, request, :session_down)
    end
  end

  @spec refuse_second_send(EditorState.t()) :: EditorState.t()
  defp refuse_second_send(state),
    do:
      NoticeWorkflow.publish(
        state,
        "Wait for the earlier message to be sent. The draft was kept."
      )

  @doc "Returns true when a stop request for `session` and `target` is already awaiting reply."
  @spec stopping?(EditorState.t(), pid() | nil, {String.t(), String.t()} | nil) :: boolean()
  def stopping?(
        %EditorState{agent_connection: %{turn_requests: requests}},
        session,
        {_, _} = target
      )
      when is_pid(session) do
    Enum.any?(requests, fn {_token, request} ->
      request.session == session and request.work == {:stop, target}
    end)
  end

  def stopping?(%EditorState{}, _session, _target), do: false

  @doc "Asks `session` to stop the turn `target` and returns at once. Deduplicates repeated stops while `{:stop, target}` is already in flight."
  @spec stop(EditorState.t(), pid(), {String.t(), String.t()}) :: EditorState.t()
  def stop(%EditorState{} = state, session, {_, _} = target) when is_pid(session) do
    if stopping?(state, session, target) do
      state
    else
      ask(state, %__MODULE__{
        token: make_ref(),
        transport: :unsent,
        conversation: DraftWorkflow.front_owner(state),
        session: session,
        work: {:stop, target}
      })
    end
  end

  @doc "Asks `session` to stop the child agent `child_id` and returns at once."
  @spec stop_child(EditorState.t(), pid(), String.t()) :: EditorState.t()
  def stop_child(%EditorState{} = state, session, child_id)
      when is_pid(session) and is_binary(child_id) do
    ask(state, %__MODULE__{
      token: make_ref(),
      transport: :unsent,
      conversation: DraftWorkflow.front_owner(state),
      session: session,
      work: {:stop_child, child_id}
    })
  end

  @doc "Asks `session` to continue the stopped turn `target` and returns at once."
  @spec continue(EditorState.t(), pid(), {String.t(), String.t()}) :: EditorState.t()
  def continue(%EditorState{} = state, session, {_, _} = target) when is_pid(session) do
    if MingaEditor.Agent.SessionFollowUp.attached_task_pending?(
         state,
         DraftWorkflow.front_owner(state)
       ) or
         MingaEditor.Agent.SessionFollowUp.first_task_open?(
           state,
           DraftWorkflow.front_owner(state)
         ) do
      NoticeWorkflow.publish(state, "Send the first task before continuing.")
    else
      ask(state, %__MODULE__{
        token: make_ref(),
        transport: :unsent,
        conversation: DraftWorkflow.front_owner(state),
        session: session,
        work: {:continue, target}
      })
    end
  end

  @doc "Asks `session` to retry the exact failed send offer without touching the composer draft."
  @spec retry_send_error(EditorState.t(), pid(), pos_integer(), pos_integer()) :: EditorState.t()
  def retry_send_error(%EditorState{} = state, session, offer, message_id)
      when is_pid(session) and is_integer(offer) and offer > 0 and is_integer(message_id) and
             message_id > 0 do
    owner = DraftWorkflow.front_owner(state)

    if Enum.any?(state.agent_connection.turn_requests, fn {_token, request} ->
         request.session == session and
           match?({:retry_send_error, ^offer, ^message_id}, request.work)
       end) do
      state
    else
      ask(state, %__MODULE__{
        token: make_ref(),
        transport: :unsent,
        conversation: owner,
        session: session,
        work: {:retry_send_error, offer, message_id}
      })
    end
  end

  # A request that could not be started is settled at once, as a Session that never answered.
  @spec ask(EditorState.t(), t()) :: EditorState.t()
  defp ask(state, %__MODULE__{token: token, session: session, work: work} = request) do
    case start(state, token, session, work) do
      {:ok, transport} ->
        EditorState.track_agent_turn_request(state, %{request | transport: transport})

      :error ->
        AgentCommands.settle_turn_request(state, request, :session_down)
    end
  end

  @doc "Handles a request's reply, its worker's result or its monitor; anything else is unrelated."
  @spec response(EditorState.t(), term()) :: {:handled, EditorState.t()} | :unrelated
  def response(%EditorState{agent_connection: %{turn_requests: requests}} = state, message) do
    Enum.find_value(requests, :unrelated, fn {_token, request} ->
      case answer(request, message) do
        :no_reply -> nil
        {:answer, answer} -> {:handled, settle(state, request, answer)}
      end
    end)
  end

  @spec settle(EditorState.t(), t(), answer()) :: EditorState.t()
  defp settle(state, %__MODULE__{token: token} = request, answer) do
    state
    |> EditorState.finish_agent_turn_request(token)
    |> AgentCommands.settle_turn_request(request, answer)
  end

  @spec answer(t(), term()) :: {:answer, answer()} | :no_reply
  defp answer(%__MODULE__{transport: {:request, request}}, message) do
    case :gen_server.check_response(message, request) do
      :no_reply -> :no_reply
      {:reply, reply} -> {:answer, reply}
      {:error, {_reason, _server}} -> {:answer, :session_down}
    end
  end

  defp answer(
         %__MODULE__{token: token, transport: {:worker, ref}},
         {:remote_result, ref, {:turn, token}, reply}
       ) do
    case Work.accept(ref, reply) do
      {:error, :disconnected} -> {:answer, :session_down}
      result -> {:answer, result}
    end
  end

  defp answer(
         %__MODULE__{token: token, transport: {:worker, ref}},
         {{:remote_failed, {:turn, token}}, ref, :process, _, _reason}
       ),
       do: {:answer, :session_down}

  defp answer(%__MODULE__{}, _message), do: :no_reply

  @spec sending_from?(EditorState.t(), String.t()) :: boolean()
  defp sending_from?(%EditorState{agent_connection: %{turn_requests: requests}}, owner) do
    Enum.any?(requests, fn {_token, request} ->
      request.conversation == owner and
        (match?({:send, _, _, _}, request.work) or match?({:recall, _, _, _, _}, request.work))
    end)
  end

  @spec start(EditorState.t(), reference(), pid(), work()) :: {:ok, transport()} | :error
  defp start(state, _token, session, {:send, send, content, raw})
       when node(session) == node() do
    if Process.alive?(session) do
      authored = PromptBuffer.expand_text(state.workspace.agent_ui, raw)
      {:ok, {:request, Session.request_composer_send(session, send, content, authored)}}
    else
      :error
    end
  end

  defp start(_state, _token, session, {:recall, delivery, content, text, _selection})
       when node(session) == node() do
    if Process.alive?(session),
      do: {:ok, {:request, start_recall(session, delivery, content, text)}},
      else: :error
  end

  defp start(_state, _token, session, {:stop, target}) when node(session) == node(),
    do: {:ok, {:request, Session.request_stop_turn(session, target)}}

  defp start(_state, _token, session, {:stop_child, child_id}) when node(session) == node(),
    do: {:ok, {:request, Session.request_stop_child(session, child_id)}}

  defp start(_state, _token, session, {:continue, target}) when node(session) == node(),
    do: {:ok, {:request, Session.request_continue_stopped(session, target)}}

  defp start(_state, _token, session, {:retry_send_error, offer, message_id})
       when node(session) == node(),
       do: {:ok, {:request, Session.request_retry_send_error(session, offer, message_id)}}

  defp start(%EditorState{effect_scheduler: nil}, _token, _session, _work), do: :error

  defp start(%EditorState{} = state, token, session, work) do
    driver = SessionClient.driver(state, session)

    case Work.start(SessionClient.target(driver, session), {:turn, token}, fn ->
           ask_remote(session, work, driver)
         end) do
      {:ok, ref} -> {:ok, {:worker, ref}}
      _not_started -> :error
    end
  catch
    :exit, _reason -> :error
  end

  @spec start_recall(pid(), recall_delivery(), TurnExecution.content(), String.t()) ::
          :gen_server.request_id()
  defp start_recall(session, {:send, record}, content, text),
    do: Session.request_composer_send(session, {:recalled, record}, content, text)

  defp start_recall(session, {:queue, target, kind}, content, text),
    do: Session.request_queued_recall(session, target, kind, content, text)

  # A Session on another node has no saved composer for this Editor.
  @spec ask_remote(pid(), work(), QuestionResponse.authority()) :: answer()
  defp ask_remote(_session, {:send, :prompt, content, _raw}, driver),
    do: SessionClient.drive(driver, {:prompt, content})

  defp ask_remote(_session, {:send, :follow_up, content, _raw}, driver),
    do: SessionClient.drive(driver, {:volatile_follow_up, content})

  defp ask_remote(_session, {:recall, {:send, _record}, content, text, _selection}, driver),
    do: SessionClient.drive(driver, {:composer, {:send_recalled, content, text}})

  defp ask_remote(_session, {:recall, {:queue, target, kind}, content, text, _selection}, driver),
    do: SessionClient.drive(driver, {:composer, {:queue_recalled, target, kind, content, text}})

  defp ask_remote(_session, {:stop, target}, driver),
    do: SessionClient.drive(driver, {:stop, target})

  defp ask_remote(_session, {:continue, target}, driver),
    do: SessionClient.drive(driver, {:continue, target})

  defp ask_remote(_session, {:retry_send_error, _offer, _message_id}, _driver),
    do: {:error, :retry_not_supported_remote}
end
