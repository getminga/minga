defmodule MingaEditor.Remote.SessionClient do
  @moduledoc "Editor-side client for brokered remote agent session calls."

  alias MingaAgent.RemoteAPI
  alias MingaAgent.RemoteAPI.AttachResult
  alias MingaAgent.RemoteAPI.SessionInfo
  alias MingaAgent.Session
  alias MingaAgent.Session.{ConnectionTarget, Transcript}
  alias MingaAgent.SessionStore
  alias MingaAgent.ArtifactStore.Fetched
  alias MingaAgent.Tool.Output.{Range, Reference}
  alias MingaEditor.Remote.SessionClient.Attachment
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.Remote
  alias MingaEditor.Effect.{Outcome, Request}
  alias MingaEditor.EffectScheduler

  @type remote_node :: node()
  @type session_id :: String.t()
  @type token :: String.t()
  @type dispatch :: {pid(), Minga.Distribution.Work.target(), pid(), String.t()} | nil

  @doc "Returns the transient driver for the exact attached remote Session."
  @spec driver(MingaEditor.State.t(), pid()) :: Attachment.t() | nil
  def driver(state, session) when is_pid(session) do
    with id when is_binary(id) <- Conversations.id_for_session(state, session),
         {:ok, %{remote_session: %{connection_status: :connected}, remote_driver: driver}} <-
           Conversations.fetch(state, id) do
      driver
    else
      _unattached -> nil
    end
  end

  @spec target(Attachment.t() | nil, pid()) :: Minga.Distribution.Work.target()
  def target(%Attachment{destination: row}, _) when is_map(row), do: row
  def target(_, session), do: node(session)

  @doc "Runs a driver operation through the attachment held by the conversation."
  @spec drive(Attachment.t() | nil, Attachment.operation()) :: term()
  def drive(%Attachment{} = attachment, operation) do
    if Minga.Distribution.Work.current?(target(attachment, attachment.session)),
      do: Attachment.run(attachment, operation),
      else: {:error, :not_driver}
  end

  def drive(nil, _operation), do: {:error, :not_driver}

  @doc "Starts a private attachment to the exact broker record, or reuses its attached driver for catch-up."
  @spec attach_editor(
          pid(),
          String.t(),
          pid(),
          token() | nil,
          non_neg_integer(),
          Attachment.t() | nil,
          {String.t(), Remote.attach_request(), Attachment.t() | nil} | nil,
          Minga.Distribution.Work.target()
          | {:attaching, Minga.Distribution.ConnectionManager.destination(), pos_integer()}
          | nil
        ) ::
          {:ok, Attachment.t(), RemoteAPI.attach_result()} | {:error, term()}
  def attach_editor(
        editor,
        id,
        session,
        token,
        cursor,
        existing \\ nil,
        request \\ nil,
        destination \\ nil
      )

  def attach_editor(
        _editor,
        id,
        session,
        token,
        cursor,
        %Attachment{id: id, session: session, destination: granted} = driver,
        _request,
        destination
      )
      when is_nil(destination) or granted == destination or
             (is_nil(granted) and destination == node(session)) do
    case Attachment.catch_up(driver, token, cursor) do
      {:ok, result} -> {:ok, driver, result}
      {:error, _reason} = error -> error
    end
  end

  def attach_editor(editor, id, session, token, cursor, _replaced, request, target) do
    {destination, offer} =
      case target do
        {:attaching, row, offer} -> {row, offer}
        destination -> {destination, nil}
      end

    authorize = fn -> authorize_attach(destination, session, editor, offer) end

    with :ok <- authorize.(),
         {:ok, token} <- attachment_token(token, id, session, request),
         :ok <- authorize.(),
         :ok <- fence(request, token),
         {:ok, driver} <- Attachment.start(editor, id, session) do
      attach_new_driver(
        editor,
        %{driver | destination: destination},
        token,
        cursor,
        request,
        authorize
      )
    end
  end

  defp authorize_attach(nil, _session, _editor, nil), do: :ok

  defp authorize_attach(%{node: peer} = row, session, editor, offer)
       when peer == node(session) and is_integer(offer),
       do: Minga.Distribution.ConnectionManager.authorize_attachment(row, {editor, offer})

  defp authorize_attach(%{node: peer} = row, session, _, nil) when peer == node(session),
    do: Minga.Distribution.Work.authorize(row)

  defp authorize_attach(peer, session, _, nil) when peer == node(session),
    do: Minga.Distribution.Work.authorize(peer)

  defp authorize_attach(_, _, _, _), do: {:error, :destination_changed}

  @spec attachment_token(token() | nil, String.t(), pid(), term()) ::
          {:ok, token() | nil} | {:error, term()}
  defp attachment_token(nil, id, session, {_server, _request, _fenced}),
    do: session_token(node(session), id)

  defp attachment_token(token, _id, _session, _request), do: {:ok, token}

  @spec fence({String.t(), Remote.attach_request(), Attachment.t() | nil} | nil, token() | nil) ::
          :ok | {:error, term()}
  defp fence({_server, _request, %Attachment{reservation: nil}}, _token),
    do: {:error, :legacy_retirement}

  defp fence(
         {_server, _request,
          %Attachment{pid: endpoint, id: id, session: session, reservation: ref}},
         token
       ) do
    case erpc(
           node(session),
           :detach,
           [{id, session}, token, {:editor_reservation, endpoint, ref}],
           5_000
         ) do
      {:error, :not_driver} -> {:error, :retirement_pending}
      result -> result
    end
  end

  defp fence(_request, _token), do: :ok

  @spec attach_new_driver(pid(), Attachment.t(), token() | nil, non_neg_integer(), term(), (-> :ok
                                                                                               | {:error,
                                                                                                  term()})) ::
          {:ok, Attachment.t(), RemoteAPI.attach_result()} | {:error, term()}
  defp attach_new_driver(
         editor,
         %Attachment{pid: endpoint, id: id, session: session} = driver,
         token,
         cursor,
         request,
         authorize
       ) do
    with :ok <- authorize.(),
         {:ok, prepared} <- prepare(driver, token, request),
         :ok <- stage(editor, request, prepared),
         :ok <- authorize.(),
         {:ok, result} <-
           attach_snapshot(endpoint, id, session, token, cursor, prepared.reservation),
         :ok <- Attachment.bind(prepared, result.pid, Map.get(result, :token)) do
      {:ok, prepared, result}
    else
      {:error, _reason} = error ->
        Attachment.retire(driver)
        error
    end
  end

  @spec prepare(Attachment.t(), token() | nil, term()) :: {:ok, Attachment.t()} | {:error, term()}
  defp prepare(driver, _token, nil), do: {:ok, driver}

  defp prepare(%Attachment{pid: endpoint, id: id, session: session} = driver, token, _request) do
    case erpc(node(session), :prepare_editor_attachment, [{id, session}, token, endpoint], 5_000) do
      {:ok, reservation} -> {:ok, Attachment.prepared(driver, reservation)}
      {:error, :unsupported} -> {:ok, driver}
      {:error, _reason} = error -> error
    end
  end

  @spec stage(
          pid(),
          {String.t(), Remote.attach_request(), Attachment.t() | nil} | nil,
          Attachment.t()
        ) ::
          :ok | {:error, term()}
  defp stage(_editor, nil, _driver), do: :ok

  defp stage(editor, {server, request, fenced}, %Attachment{id: id, session: session} = driver) do
    GenServer.call(
      editor,
      {:stage_remote_attachment, request, {server, id, session, driver}, fenced}
    )
  catch
    :exit, _reason -> {:error, :attachment_unavailable}
  end

  @doc "Admits an effect whose worker may acquire private remote driver endpoints."
  @spec schedule_attachment(MingaEditor.State.t(), Request.t(), atom()) ::
          {:ok, MingaEditor.State.t()} | {:error, term()}
  def schedule_attachment(state, %Request{effect: effect} = request, context_key) do
    key = {request.resource, request.id}
    effect = Map.update!(effect, context_key, &Map.put(&1, :attach_request, key))
    request = %{request | effect: effect}

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _, _} ->
        {remote, obsolete} = Remote.begin_attach(state.remote, key)
        for {_server, _id, _session, endpoint} <- obsolete, do: Attachment.retire(endpoint)
        {:ok, %{state | remote: remote}}

      {:error, _reason} = error ->
        error
    end
  end

  @doc "Retires endpoints in a finished attempt that were not adopted by the exact registry entry."
  @spec finish_attachment(MingaEditor.State.t(), Outcome.t()) :: MingaEditor.State.t()
  def finish_attachment(state, %Outcome{request: request} = outcome) do
    if Outcome.terminal?(outcome) do
      {remote, staged} = Remote.finish_attach(state.remote, {request.resource, request.id})

      for {server, id, session, %Attachment{pid: endpoint} = prepared} <- staged,
          driver(state, session) != prepared,
          not Remote.releasing?(remote, {id, server}, endpoint),
          do: Attachment.retire(prepared)

      %{state | remote: remote}
    else
      state
    end
  end

  @doc "An attachment outcome may only use this request's prepared driver or its exact existing driver."
  @spec current_attachment?(MingaEditor.State.t(), Request.t(), String.t(), Attachment.t()) ::
          boolean()
  def current_attachment?(
        state,
        request,
        server,
        %Attachment{id: id, session: session} = driver
      ) do
    driver(state, session) == driver or
      Remote.staged?(state.remote, {request.resource, request.id}, {server, id, session, driver})
  end

  @doc "Fetches a replay snapshot only if the remote reply names the expected session."
  @spec attach_snapshot(
          pid(),
          String.t(),
          pid(),
          token() | nil,
          non_neg_integer(),
          reference() | nil
        ) ::
          {:ok, RemoteAPI.attach_result()} | {:error, term()}
  def attach_snapshot(endpoint, id, session, token, cursor, reservation \\ nil) do
    node = node(session)

    reply =
      case reservation do
        nil when is_nil(token) ->
          attach_driver(node, id, cursor, endpoint)

        nil ->
          attach_driver(node, id, token, cursor, endpoint)

        ref ->
          attach_driver_with(node, id, token, cursor, endpoint,
            editor_reservation: {session, ref}
          )
      end

    case reply do
      {:ok, %{session_id: ^id, pid: ^session} = result} -> {:ok, result}
      {:ok, _replaced} -> {:error, :attachment_changed}
      {:error, _reason} = error -> error
    end
  end

  @doc "Releases the broker authority of the exact remote driver."
  @spec release(pid(), String.t(), token(), {pid(), binary()}, pos_integer()) ::
          :ok | {:error, term()}
  def release(session, id, token, authority, timeout) do
    erpc(node(session), :detach, [id, token, authority], timeout)
  end

  @doc "Lists live registrations on a remote node with explicit metadata availability."
  @spec list_sessions(remote_node()) :: {:ok, [RemoteAPI.session_info()]} | {:error, term()}
  def list_sessions(remote_node) when is_atom(remote_node) do
    case erpc(remote_node, :list_sessions, [], 5_000) do
      sessions when is_list(sessions) -> SessionInfo.normalize_all(sessions)
      {:error, _reason} = error -> error
      other -> {:error, other}
    end
  end

  @doc "Starts a new session on a remote node."
  @spec start_session(remote_node(), keyword()) :: {:ok, SessionInfo.t()} | {:error, term()}
  def start_session(remote_node, opts) when is_atom(remote_node) and is_list(opts) do
    case erpc(remote_node, :start_session, [opts], 10_000) do
      {:ok, %SessionInfo{} = info} -> {:ok, info}
      {:ok, %{session_id: _session_id, pid: _pid, token: _token} = info} -> {:ok, info}
      {:error, _reason} = error -> error
      other -> {:error, other}
    end
  end

  @doc "Attaches as the driver to a remote session by id."
  @spec attach_driver(remote_node(), session_id(), non_neg_integer(), pid()) ::
          {:ok, AttachResult.t()} | {:error, term()}
  def attach_driver(remote_node, session_id, last_seen_event_id, client_pid \\ self())
      when is_atom(remote_node) and is_binary(session_id) and is_integer(last_seen_event_id) and
             last_seen_event_id >= 0 and is_pid(client_pid) do
    with {:ok, token} <- session_token(remote_node, session_id) do
      attach_driver(remote_node, session_id, token, last_seen_event_id, client_pid)
    end
  end

  @doc "Attaches as the driver to a remote session with a known token."
  @spec attach_driver(remote_node(), session_id(), token(), non_neg_integer(), pid()) ::
          {:ok, AttachResult.t()} | {:error, term()}
  def attach_driver(remote_node, session_id, token, last_seen_event_id, client_pid)
      when is_atom(remote_node) and is_binary(session_id) and is_binary(token) and
             is_integer(last_seen_event_id) and last_seen_event_id >= 0 and is_pid(client_pid) do
    attach_driver_with(remote_node, session_id, token, last_seen_event_id, client_pid, [])
  end

  @spec attach_driver_with(
          remote_node(),
          session_id(),
          token(),
          non_neg_integer(),
          pid(),
          keyword()
        ) ::
          {:ok, AttachResult.t()} | {:error, term()}
  defp attach_driver_with(remote_node, session_id, token, last_seen_event_id, client_pid, extra) do
    opts = [role: :driver, last_seen_event_id: last_seen_event_id, questions?: true] ++ extra

    case erpc(remote_node, :attach, [session_id, token, client_pid, opts], 10_000) do
      {:ok, %AttachResult{role: :driver} = result} -> {:ok, result}
      {:ok, %{role: :driver} = result} -> {:ok, result}
      {:ok, %{role: :viewer}} -> {:error, :not_driver}
      {:error, _reason} = error -> error
      other -> {:error, other}
    end
  end

  @doc "Sends a prompt through the remote broker as the attached driver."
  @spec send_prompt(pid(), String.t() | [ReqLLM.Message.ContentPart.t()], pid(), dispatch()) ::
          :ok | {:queued, :steering} | {:error, term()}
  def send_prompt(remote_pid, prompt, client_pid \\ self(), dispatch \\ nil)
      when is_pid(remote_pid) and is_pid(client_pid) and (is_binary(prompt) or is_list(prompt)) do
    with {:ok, session_id, token} <- driver_credentials(remote_pid, dispatch) do
      erpc(node(remote_pid), :send_prompt, [session_id, token, client_pid, prompt], 10_000)
    end
  end

  @doc "Continues the exact stopped request through the broker using the captured driver receipt."
  @spec continue_stopped(pid(), {String.t(), String.t()}, {pid(), binary()}, dispatch()) ::
          :ok | {:error, term()}
  def continue_stopped(
        session,
        {id, _request} = target,
        {driver, receipt} = authority,
        dispatch \\ nil
      )
      when is_pid(session) and is_binary(id) and is_pid(driver) and is_binary(receipt) do
    remote_node = node(session)

    with {:ok, token} <- driver_token(remote_node, id, dispatch) do
      erpc(remote_node, :continue_stopped, [session, token, authority, target], 10_000)
    end
  end

  @doc "Recalls volatile queued input idempotently through the broker using the captured driver receipt."
  @spec recall_volatile(
          {pid(), String.t()},
          {pid(), binary()},
          reference(),
          reference(),
          dispatch()
        ) ::
          {:ok, reference(), [String.t() | [ReqLLM.Message.ContentPart.t()]]}
          | {:error, term()}
  def recall_volatile(
        {session, id},
        {driver, receipt} = authority,
        conversation,
        recall_ref,
        dispatch \\ nil
      )
      when is_pid(session) and is_binary(id) and is_pid(driver) and is_binary(receipt) and
             is_reference(conversation) and is_reference(recall_ref) do
    remote_node = node(session)

    with {:ok, token} <- driver_token(remote_node, id, dispatch) do
      erpc(
        remote_node,
        :recall_volatile,
        [session, token, authority, id, conversation, recall_ref],
        10_000
      )
    end
  end

  @doc "Acknowledges a remote volatile recall receipt through the broker after installation."
  @spec ack_volatile_recall(
          {pid(), String.t()},
          {pid(), binary()},
          reference(),
          reference(),
          dispatch()
        ) ::
          :ok | {:error, term()}
  def ack_volatile_recall(
        {session, id},
        {driver, receipt} = authority,
        conversation,
        recall_ref,
        dispatch \\ nil
      )
      when is_pid(session) and is_binary(id) and is_pid(driver) and is_binary(receipt) and
             is_reference(conversation) and is_reference(recall_ref) do
    remote_node = node(session)

    with {:ok, token} <- driver_token(remote_node, id, dispatch) do
      erpc(
        remote_node,
        :ack_volatile_recall,
        [session, token, authority, id, conversation, recall_ref],
        10_000
      )
    end
  end

  @doc "Runs an exact saved-composer operation through the authenticated original remote Session."
  @spec composer(
          {pid(), String.t()},
          {pid(), binary()},
          Session.remote_composer_operation(),
          dispatch()
        ) ::
          Session.composer_result()
  def composer({session, id}, {driver, receipt} = authority, operation, dispatch \\ nil)
      when is_pid(session) and is_binary(id) and is_pid(driver) and is_binary(receipt) do
    remote_node = node(session)

    with {:ok, token} <- driver_token(remote_node, id, dispatch) do
      erpc(
        remote_node,
        :composer,
        [id, token, session, authority, operation],
        composer_timeout(operation)
      )
    end
  catch
    :error, {:exception, _reason, _stack} ->
      {:error, {:remote_unavailable, :composer_exception}}

    :throw, _reason ->
      {:error, {:remote_unavailable, :composer_exception}}
  end

  @spec composer_timeout(Session.remote_composer_operation()) :: pos_integer()
  defp composer_timeout({:attach_images, _, _, _}), do: 35_000
  defp composer_timeout({:submit, _, _, _, _}), do: 20_000
  defp composer_timeout({:queue, _, _, _, _}), do: 20_000
  defp composer_timeout({:send_recalled, _, _}), do: 20_000
  defp composer_timeout({:queue_recalled, _, _, _, _}), do: 20_000
  defp composer_timeout(_operation), do: 10_000

  @doc "Responds to a remote tool approval as the attached driver."
  @spec approve(pid(), Session.approval_target(), Session.approval_decision(), pid(), dispatch()) ::
          :ok | {:error, term()}
  def approve(
        remote_pid,
        %MingaAgent.ToolApproval.Target{} = target,
        decision,
        client_pid \\ self(),
        dispatch \\ nil
      )
      when is_pid(remote_pid) and
             decision in [
               :approve,
               :approve_session,
               :approve_turn,
               :approve_rule_session,
               :approve_rule_project,
               :reject
             ] and
             is_pid(client_pid) do
    with {:ok, session_id, token} <- driver_credentials(remote_pid, dispatch) do
      erpc(
        node(remote_pid),
        :approve,
        [session_id, token, client_pid, target, decision],
        10_000
      )
    end
  end

  @doc "Resolves the exact remote question as the attached driver."
  @spec respond_to_question(
          pid(),
          MingaAgent.Question.Target.t(),
          MingaAgent.Question.response(),
          {pid(), binary()},
          dispatch()
        ) ::
          :ok | {:error, term()}
  def respond_to_question(
        remote_pid,
        target,
        response,
        {driver, receipt} = authority,
        dispatch \\ nil
      )
      when is_pid(remote_pid) and is_pid(driver) and is_binary(receipt) do
    with {:ok, session_id, token} <- driver_credentials(remote_pid, dispatch) do
      erpc(
        node(remote_pid),
        :respond_to_question,
        [session_id, token, authority, target, response],
        10_000
      )
    end
  end

  @doc "Detaches a client from a remote session by id."
  @spec detach(remote_node(), session_id(), pid() | {pid(), binary()}, dispatch()) ::
          :ok | {:error, term()}
  def detach(remote_node, session_id, authority \\ self(), dispatch \\ nil)
      when is_atom(remote_node) and is_binary(session_id) do
    with {:ok, token} <- driver_token(remote_node, session_id, dispatch) do
      erpc(remote_node, :detach, [session_id, token, authority], 5_000)
    end
  end

  @doc "Stops a remote session by pid."
  @spec stop_session_pid(pid()) :: :ok | {:error, term()}
  def stop_session_pid(remote_pid) when is_pid(remote_pid),
    do: stop_session_pid(remote_pid, node(remote_pid))

  @spec stop_session_pid(pid(), Minga.Distribution.Work.target()) :: :ok | {:error, term()}
  def stop_session_pid(remote_pid, target) when is_pid(remote_pid) do
    peer = node(remote_pid)

    with {:ok, entries} <- list_sessions(peer),
         %{session_id: id, token: token} <- Enum.find(entries, &(&1.pid == remote_pid)),
         :ok <- Minga.Distribution.Work.authorize(target) do
      erpc(peer, :stop_session, [id, token], 5_000)
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  @doc "Stops a remote session by id."
  @spec stop_session(remote_node(), session_id()) :: :ok | {:error, term()}
  def stop_session(remote_node, session_id) when is_atom(remote_node) and is_binary(session_id) do
    with {:ok, token} <- session_token(remote_node, session_id) do
      erpc(remote_node, :stop_session, [session_id, token], 5_000)
    end
  end

  @doc "Reads a bounded retained transcript page through the remote session broker."
  @spec transcript_history_before(
          ConnectionTarget.t(),
          ConnectionTarget.t() | Transcript.Cursor.t(),
          pos_integer() | :tail,
          1..64
        ) :: Transcript.history_result() | {:error, term()}
  def transcript_history_before(
        %ConnectionTarget{session: pid, session_id: id} = target,
        source,
        anchor,
        limit
      ) do
    with {:ok, token} <- session_token(node(pid), id) do
      erpc(node(pid), :transcript_history_before, [target, token, source, anchor, limit], 5_000)
    end
  end

  @doc "Begins a server-side manual or browser-assisted OAuth flow for a remote attached driver."
  @spec begin_oauth(pid(), pid(), dispatch(), keyword()) ::
          {:ok, String.t(), String.t()} | {:error, term()}
  def begin_oauth(remote_pid, client_pid \\ self(), dispatch \\ nil, opts \\ [])
      when is_pid(remote_pid) and is_pid(client_pid) and is_list(opts) do
    with {:ok, session_id, token} <- driver_credentials(remote_pid, dispatch) do
      begin_session_oauth(node(remote_pid), session_id, token, client_pid, opts)
    end
  end

  @doc "Completes a server-side manual or browser-assisted OAuth flow for a remote attached driver."
  @spec complete_oauth(pid(), String.t(), String.t(), pid(), dispatch()) ::
          {:ok, :openai} | {:error, term()}
  def complete_oauth(remote_pid, ref, pasted, client_pid \\ self(), dispatch \\ nil)
      when is_pid(remote_pid) and is_binary(ref) and is_binary(pasted) and is_pid(client_pid) do
    with {:ok, session_id, token} <- driver_credentials(remote_pid, dispatch) do
      erpc(
        node(remote_pid),
        :complete_oauth,
        [session_id, token, client_pid, ref, pasted],
        15_000
      )
    end
  end

  @doc "Begins a host-level OpenAI OAuth flow on a connected remote node without dialing disconnected hosts."
  @spec begin_host_oauth(remote_node(), pid(), keyword()) ::
          {:ok, String.t(), String.t()} | {:error, term()}
  def begin_host_oauth(remote_node, client_pid \\ self(), opts \\ [])
      when is_atom(remote_node) and is_pid(client_pid) and is_list(opts) do
    case verify_node_connected(remote_node) do
      :ok -> erpc(remote_node, :begin_host_oauth, [client_pid, opts], 10_000)
      {:error, :destination_changed} -> {:error, {:remote_unavailable, :noconnection}}
    end
  end

  @doc "Completes a host-level OpenAI OAuth flow on a connected remote node without dialing disconnected hosts."
  @spec complete_host_oauth(remote_node(), String.t(), String.t(), pid()) ::
          {:ok, :openai} | {:error, term()}
  def complete_host_oauth(remote_node, ref, pasted, client_pid \\ self())
      when is_atom(remote_node) and is_binary(ref) and is_binary(pasted) and is_pid(client_pid) do
    case verify_node_connected(remote_node) do
      :ok -> erpc(remote_node, :complete_host_oauth, [client_pid, ref, pasted], 15_000)
      {:error, :destination_changed} -> {:error, {:remote_unavailable, :noconnection}}
    end
  end

  @spec begin_session_oauth(remote_node(), session_id(), token(), pid(), keyword()) ::
          {:ok, String.t(), String.t()} | {:error, term()}
  defp begin_session_oauth(remote_node, session_id, token, client_pid, []) do
    erpc(remote_node, :begin_oauth, [session_id, token, client_pid], 10_000)
  end

  defp begin_session_oauth(remote_node, session_id, token, client_pid, opts) do
    default_port = MingaAgent.OAuth.openai_config().port

    case erpc(remote_node, :begin_oauth, [session_id, token, client_pid, opts], 10_000) do
      {:error, :unsupported} ->
        if Keyword.get(opts, :port) in [nil, default_port] do
          erpc(remote_node, :begin_oauth, [session_id, token, client_pid], 10_000)
        else
          {:error, :unsupported}
        end

      other ->
        other
    end
  end

  @doc "Adds a system message through the broker for a remote attached driver."
  @spec add_system_message(pid(), String.t(), :info | :error, pid(), dispatch()) ::
          :ok | {:error, term()}
  def add_system_message(remote_pid, message, level, client_pid \\ self(), dispatch \\ nil)
      when is_pid(remote_pid) and is_binary(message) and level in [:info, :error] and
             is_pid(client_pid) do
    with {:ok, session_id, token} <- driver_credentials(remote_pid, dispatch) do
      erpc(
        node(remote_pid),
        :add_system_message,
        [session_id, token, client_pid, message, level],
        5_000
      )
    end
  end

  @doc "Loads persisted session data, using a token when the session is still live."
  @spec session_data(remote_node(), session_id()) ::
          {:ok, SessionStore.session_data()} | {:error, term()}
  def session_data(remote_node, session_id) when is_atom(remote_node) and is_binary(session_id) do
    case session_token(remote_node, session_id) do
      {:ok, token} -> erpc(remote_node, :session_data, [session_id, token], 5_000)
      {:error, :not_found} -> erpc(remote_node, :session_data, [session_id], 5_000)
      {:error, _reason} = error -> error
    end
  end

  @doc "Reads retained output through the broker without changing the originating session."
  @spec read_retained_output(
          ConnectionTarget.t(),
          token(),
          pos_integer(),
          Reference.t(),
          Range.t()
        ) ::
          {:ok, Fetched.t()} | {:error, term()}
  def read_retained_output(
        %ConnectionTarget{session: remote_pid} = target,
        token,
        id,
        reference,
        range
      ) do
    erpc(
      node(remote_pid),
      :read_retained_output,
      [target, token, id, reference, range],
      5_000
    )
  end

  @image_read_timeout_ms 30_000

  @doc "Reads stored image bytes for a remote session through the broker without dialing disconnected hosts."
  @spec read_image_bytes(pid(), Reference.t(), Attachment.t() | nil) ::
          {:ok, binary()} | {:error, term()}
  def read_image_bytes(remote_pid, reference, driver \\ nil)

  def read_image_bytes(remote_pid, %Reference{} = reference, driver) when is_pid(remote_pid) do
    with :ok <- verify_driver_session(driver, remote_pid),
         :ok <- verify_node_connected(node(remote_pid)),
         target = target(driver, remote_pid),
         :ok <- Minga.Distribution.Work.authorize(target),
         {:ok, session_id, token} <- image_read_credentials(remote_pid, driver),
         :ok <- Minga.Distribution.Work.authorize(target),
         :ok <- verify_node_connected(node(remote_pid)) do
      erpc(
        node(remote_pid),
        :read_image_bytes,
        [session_id, token, remote_pid, reference],
        @image_read_timeout_ms
      )
    end
  end

  def read_image_bytes(_remote_pid, _reference, _driver), do: {:error, :invalid_image_reference}

  @spec verify_node_connected(node()) :: :ok | {:error, :destination_changed}
  defp verify_node_connected(remote_node) do
    if remote_node == node() or remote_node in Node.list(:connected),
      do: :ok,
      else: {:error, :destination_changed}
  end

  @spec verify_driver_session(Attachment.t() | nil, pid()) ::
          :ok | {:error, :stale_target | :destination_changed}
  defp verify_driver_session(nil, _remote_pid), do: :ok

  defp verify_driver_session(%Attachment{session: session, destination: %{node: peer}}, session)
       when peer != node(session),
       do: {:error, :destination_changed}

  defp verify_driver_session(%Attachment{session: session}, session), do: :ok
  defp verify_driver_session(%Attachment{}, _remote_pid), do: {:error, :stale_target}

  @spec image_read_credentials(pid(), Attachment.t() | nil) ::
          {:ok, session_id(), token()} | {:error, term()}
  defp image_read_credentials(remote_pid, %Attachment{id: id, session: remote_pid}) do
    with {:ok, token} <- session_token(node(remote_pid), id), do: {:ok, id, token}
  end

  defp image_read_credentials(remote_pid, nil), do: credentials_for_pid(remote_pid)

  @doc "Returns the session id for a remote session pid."
  @spec session_id_for_pid(remote_node(), pid()) :: {:ok, session_id()} | {:error, term()}
  def session_id_for_pid(remote_node, remote_pid)
      when is_atom(remote_node) and is_pid(remote_pid) do
    with {:ok, sessions} <- list_sessions(remote_node) do
      Enum.find_value(sessions, {:error, :not_found}, fn
        %{session_id: session_id, pid: ^remote_pid} -> {:ok, session_id}
        _session -> nil
      end)
    end
  end

  @doc "Returns the session pid for a remote session id."
  @spec session_pid(remote_node(), session_id()) :: {:ok, pid()} | {:error, term()}
  def session_pid(remote_node, session_id) when is_atom(remote_node) and is_binary(session_id) do
    with {:ok, sessions} <- list_sessions(remote_node) do
      Enum.find_value(sessions, {:error, :not_found}, fn
        %{session_id: ^session_id, pid: pid} -> {:ok, pid}
        _session -> nil
      end)
    end
  end

  @doc "Returns the broker token for a live remote session."
  @spec session_token(remote_node(), session_id()) :: {:ok, token()} | {:error, term()}
  def session_token(remote_node, session_id)
      when is_atom(remote_node) and is_binary(session_id) do
    with {:ok, sessions} <- list_sessions(remote_node) do
      Enum.find_value(sessions, {:error, :not_found}, fn
        %{session_id: ^session_id, token: token} -> {:ok, token}
        _session -> nil
      end)
    end
  end

  @doc "Returns id and token for a remote session pid."
  @spec credentials_for_pid(pid()) :: {:ok, session_id(), token()} | {:error, term()}
  def credentials_for_pid(remote_pid) when is_pid(remote_pid) do
    remote_node = node(remote_pid)

    with {:ok, sessions} <- list_sessions(remote_node) do
      Enum.find_value(sessions, {:error, :not_found}, fn
        %{session_id: session_id, token: token, pid: ^remote_pid} -> {:ok, session_id, token}
        _session -> nil
      end)
    end
  end

  # A lookup may take longer than its owning request. Never use an earlier check
  # to authorize a mutation after the broker has finally answered.
  defp driver_credentials(session, nil), do: credentials_for_pid(session)

  defp driver_credentials(session, {caller, target, session, id}) do
    with {:ok, ^id, token} <- credentials_for_pid(session),
         :ok <- Minga.Distribution.Work.authorize(target) do
      if Process.alive?(caller), do: {:ok, id, token}, else: {:error, :not_driver}
    else
      _ -> {:error, :not_driver}
    end
  end

  defp driver_token(peer, id, nil), do: session_token(peer, id)

  defp driver_token(peer, id, {_, _, session, id} = dispatch) when node(session) == peer do
    with {:ok, ^id, token} <- driver_credentials(session, dispatch), do: {:ok, token}
  end

  defp driver_token(_, _, _), do: {:error, :not_driver}

  @spec erpc(remote_node(), atom(), [term()], pos_integer()) :: term() | {:error, term()}
  defp erpc(remote_node, function, args, timeout)
       when is_atom(remote_node) and is_atom(function) and is_list(args) and is_integer(timeout) do
    :erpc.call(remote_node, RemoteAPI, function, args, timeout)
  catch
    :exit, reason ->
      {:error, {:remote_unavailable, sanitize_exit_reason(reason)}}

    :error, {:erpc, reason} when reason in [:timeout, :noconnection] ->
      {:error, {:remote_unavailable, reason}}

    :error, {:erpc, _reason} ->
      {:error, {:remote_unavailable, :erpc_error}}

    :error, {:exception, :undef, [{RemoteAPI, ^function, _arity_or_args, _loc} | _rest]} ->
      {:error, :unsupported}

    :error, :undef ->
      {:error, :unsupported}

    :error, {:exception, _reason, _stack} ->
      {:error, {:remote_unavailable, :remote_exception}}

    :error, _reason ->
      {:error, {:remote_unavailable, :remote_error}}

    :throw, _reason ->
      {:error, {:remote_unavailable, :remote_throw}}
  end

  @spec sanitize_exit_reason(term()) :: atom()
  defp sanitize_exit_reason(:timeout), do: :timeout
  defp sanitize_exit_reason({:timeout, _mfa}), do: :timeout
  defp sanitize_exit_reason(:noconnection), do: :noconnection
  defp sanitize_exit_reason({:noconnection, _mfa}), do: :noconnection
  defp sanitize_exit_reason(:noproc), do: :noproc
  defp sanitize_exit_reason({:noproc, _mfa}), do: :noproc
  defp sanitize_exit_reason(:killed), do: :killed
  defp sanitize_exit_reason({:killed, _mfa}), do: :killed
  defp sanitize_exit_reason({:normal, _mfa}), do: :noproc
  defp sanitize_exit_reason({:shutdown, _mfa}), do: :noproc
  defp sanitize_exit_reason({{:shutdown, _}, _mfa}), do: :noproc
  defp sanitize_exit_reason(_other), do: :remote_error
end
