defmodule MingaEditor.Agent.SubagentPeekSession do
  @moduledoc """
  Tracks the visible peek's child independently of the parent Agent transcript.

  The child is a task of its own, so the editor already follows its session; the peek reads that session's transcript and rereads it when the child's events say it changed.
  """

  alias MingaAgent.RemoteAPI
  alias MingaAgent.Session
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Agent.Tasks.Subagent
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.State

  @typep link :: {:live, pid()} | {:unavailable, term()}
  @type t :: %__MODULE__{
          identity: Subagent.identity(),
          link: link(),
          read: {:gen_server.request_id(), boolean()} | nil,
          remote_read: {reference(), reference(), boolean()} | nil,
          transcript: TranscriptProjection.t(),
          prefix: Minga.Keymap.Bindings.node_t() | nil,
          brief_open?: boolean()
        }

  @enforce_keys [:identity, :link, :transcript]
  defstruct [:identity, :link, :transcript, :read, :remote_read, :prefix, brief_open?: false]

  @doc "Selects the child and starts reading its transcript, without a Session call on the Editor mailbox."
  @spec select(State.t(), Subagent.identity()) :: State.t()
  def select(
        %State{agent_connection: %{peek_session: %__MODULE__{identity: identity}}} = state,
        identity
      ),
      do: state

  def select(%State{} = state, identity) do
    link =
      case Tasks.subagent(state.agent_connection.tasks, identity) do
        %Subagent{pid: pid} -> {:live, pid}
        nil -> {:unavailable, :subagent_unavailable}
      end

    state
    |> close()
    |> State.install_subagent_peek_session(%__MODULE__{
      identity: identity,
      link: link,
      transcript: TranscriptProjection.new()
    })
    |> refresh_live()
  end

  @doc "Returns the peek-only pending key sequence."
  @spec prefix(State.t()) :: Minga.Keymap.Bindings.node_t() | nil
  def prefix(%State{agent_connection: %{peek_session: %__MODULE__{prefix: prefix}}}), do: prefix
  def prefix(%State{}), do: nil

  @doc "Remembers or clears a pending peek-only key sequence."
  @spec remember_prefix(State.t(), Minga.Keymap.Bindings.node_t() | nil) :: State.t()
  def remember_prefix(
        %State{agent_connection: %{peek_session: %__MODULE__{prefix: prefix}}} = state,
        prefix
      ),
      do: state

  def remember_prefix(
        %State{agent_connection: %{peek_session: %__MODULE__{} = peek}} = state,
        prefix
      ),
      do: State.install_subagent_peek_session(state, %{peek | prefix: prefix})

  def remember_prefix(%State{} = state, _prefix), do: state

  @doc "Toggles the Brief in the selected child without changing its transcript."
  @spec toggle_brief(State.t()) :: State.t()
  def toggle_brief(%State{agent_connection: %{peek_session: %__MODULE__{} = peek}} = state),
    do: State.install_subagent_peek_session(state, %{peek | brief_open?: not peek.brief_open?})

  def toggle_brief(%State{} = state), do: state

  @doc "Releases the visible reader, not the retained child Session."
  @spec close(State.t()) :: State.t()
  def close(
        %State{agent_connection: %{peek_session: %__MODULE__{remote_read: {_ref, mon, _}}}} =
          state
      ) do
    Process.demonitor(mon, [:flush])
    State.install_subagent_peek_session(state, nil)
  end

  def close(%State{agent_connection: %{peek_session: %__MODULE__{read: {request, _}}}} = state) do
    _ = :gen_server.receive_response(request, 0)
    State.install_subagent_peek_session(state, nil)
  end

  def close(%State{agent_connection: %{peek_session: %__MODULE__{}}} = state),
    do: State.install_subagent_peek_session(state, nil)

  def close(%State{} = state), do: state

  @doc "Rereads the visible child when its transcript changes or its request ends."
  @spec observe(State.t(), pid(), term()) :: State.t()
  def observe(%State{} = state, pid, :messages_changed), do: refresh(state, pid)
  def observe(%State{} = state, pid, {:stop_target_changed, nil}), do: refresh(state, pid)
  def observe(%State{} = state, _pid, _event), do: state

  @doc "Retires the visible child when its session stops, without installing any later reads from it."
  @spec session_stopped(State.t(), pid()) :: State.t()
  def session_stopped(
        %State{agent_connection: %{peek_session: %__MODULE__{link: {:live, pid}} = peek}} = state,
        pid
      ),
      do: retire(state, peek)

  def session_stopped(%State{} = state, _pid), do: state

  @doc "Retires a live remote child in the peek when its node disconnects, keeping its loaded transcript."
  @spec node_disconnected(State.t(), node()) :: State.t()
  def node_disconnected(
        %State{agent_connection: %{peek_session: %__MODULE__{link: {:live, pid}} = peek}} = state,
        node
      )
      when is_atom(node) and node(pid) == node do
    maybe_demonitor_remote_read(peek.remote_read)

    State.install_subagent_peek_session(state, %{
      peek
      | read: nil,
        remote_read: nil,
        link: {:unavailable, :subagent_disconnected}
    })
  end

  def node_disconnected(%State{} = state, _node), do: state

  @doc "Coalesces the visible child's stream updates behind one cursor read."
  @spec refresh(State.t(), pid()) :: State.t()
  def refresh(
        %State{
          agent_connection: %{
            peek_session: %__MODULE__{link: {:live, pid}, remote_read: {ref, mon, _}} = peek
          }
        } = state,
        pid
      ),
      do: State.install_subagent_peek_session(state, %{peek | remote_read: {ref, mon, true}})

  def refresh(
        %State{
          agent_connection: %{
            peek_session: %__MODULE__{link: {:live, pid}, read: {request, _}} = peek
          }
        } = state,
        pid
      ),
      do: State.install_subagent_peek_session(state, %{peek | read: {request, true}})

  def refresh(
        %State{
          agent_connection: %{
            peek_session: %__MODULE__{link: {:live, pid}, remote_read: nil} = peek
          }
        } = state,
        pid
      )
      when node(pid) != node() do
    cursor = peek.transcript.source_cursor || :snapshot

    case start_remote_read(state, pid, cursor) do
      {:ok, {ref, mon}} ->
        State.install_subagent_peek_session(state, %{peek | remote_read: {ref, mon, false}})

      {:error, _reason} ->
        State.install_subagent_peek_session(state, %{
          peek
          | remote_read: nil,
            link: {:unavailable, :subagent_stopped}
        })
    end
  end

  def refresh(
        %State{
          agent_connection: %{
            peek_session: %__MODULE__{link: {:live, pid}, read: nil} = peek
          }
        } = state,
        pid
      ) do
    cursor = peek.transcript.source_cursor || :snapshot
    request = Session.request_editor_transcript(pid, cursor)
    State.install_subagent_peek_session(state, %{peek | read: {request, false}})
  end

  def refresh(%State{} = state, _pid), do: state

  @doc "Installs the correlated reply from the selected Session, without updating the parent's display."
  @spec response(State.t(), term()) :: {:handled, State.t()} | :unrelated
  def response(
        %State{
          agent_connection: %{
            peek_session: %__MODULE__{link: {:live, pid}, remote_read: {ref, mon, dirty?}} = peek
          }
        } = state,
        message
      ) do
    case message do
      {:remote_peek_transcript, ^ref, {:ok, reply}} ->
        Process.demonitor(mon, [:flush])
        transcript = apply_read(peek.transcript, reply, state.appearance.theme.syntax)

        state =
          State.install_subagent_peek_session(state, %{
            peek
            | transcript: transcript,
              remote_read: nil
          })

        {:handled, if(dirty?, do: refresh(state, pid), else: state)}

      {:remote_peek_transcript, ^ref, {:error, _reason}} ->
        Process.demonitor(mon, [:flush])

        {:handled,
         State.install_subagent_peek_session(state, %{
           peek
           | remote_read: nil,
             link: {:unavailable, :subagent_stopped}
         })}

      {:DOWN, ^mon, :process, _task_pid, _reason} ->
        {:handled,
         State.install_subagent_peek_session(state, %{
           peek
           | remote_read: nil,
             link: {:unavailable, :subagent_stopped}
         })}

      _other ->
        :unrelated
    end
  end

  def response(
        %State{
          agent_connection: %{
            peek_session: %__MODULE__{link: {:live, pid}, read: {request, dirty?}} = peek
          }
        } = state,
        message
      ) do
    case :gen_server.check_response(message, request) do
      :no_reply ->
        :unrelated

      {:reply, reply} ->
        transcript = apply_read(peek.transcript, reply, state.appearance.theme.syntax)

        state =
          State.install_subagent_peek_session(state, %{peek | transcript: transcript, read: nil})

        {:handled, if(dirty?, do: refresh(state, pid), else: state)}

      {:error, {_reason, _server}} ->
        {:handled,
         State.install_subagent_peek_session(state, %{
           peek
           | read: nil,
             link: {:unavailable, :subagent_stopped}
         })}
    end
  end

  def response(%State{}, _message), do: :unrelated

  @spec refresh_live(State.t()) :: State.t()
  defp refresh_live(
         %State{agent_connection: %{peek_session: %__MODULE__{link: {:live, pid}}}} = state
       ),
       do: refresh(state, pid)

  defp refresh_live(state), do: state

  @spec start_remote_read(State.t(), pid(), term()) ::
          {:ok, {reference(), reference()}} | {:error, term()}
  defp start_remote_read(state, pid, cursor) do
    case Tasks.fetch(state.agent_connection.tasks, pid) do
      {:ok, %Entry{task_id: session_id, remote_token: token}}
      when is_binary(session_id) and is_binary(token) ->
        remote_node = node(pid)
        caller = self()
        ref = make_ref()

        fun = fn ->
          result =
            try do
              :erpc.call(
                remote_node,
                RemoteAPI,
                :editor_transcript,
                [session_id, token, pid, cursor],
                10_000
              )
            rescue
              error in ErlangError -> {:error, error.original}
              error -> {:error, error}
            catch
              :exit, reason -> {:error, {:exit, reason}}
            end

          send(caller, {:remote_peek_transcript, ref, result})
        end

        case start_remote_read_task(fun) do
          {:ok, task_pid} ->
            mon = Process.monitor(task_pid)
            {:ok, {ref, mon}}

          {:error, reason} ->
            {:error, reason}
        end

      _missing ->
        {:error, :missing_remote_credentials}
    end
  end

  @spec start_remote_read_task((-> term())) :: {:ok, pid()} | {:error, term()}
  defp start_remote_read_task(fun) do
    if Process.whereis(Minga.Eval.TaskSupervisor) do
      Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, fun)
    else
      Task.start(fun)
    end
  end

  @spec maybe_demonitor_remote_read({reference(), reference(), boolean()} | nil) :: :ok
  defp maybe_demonitor_remote_read({_ref, mon, _}) when is_reference(mon) do
    Process.demonitor(mon, [:flush])
    :ok
  end

  defp maybe_demonitor_remote_read(_read), do: :ok

  @spec retire(State.t(), t()) :: State.t()
  defp retire(state, peek) do
    state
    |> close()
    |> State.install_subagent_peek_session(%{
      peek
      | read: nil,
        remote_read: nil,
        link: {:unavailable, :subagent_stopped}
    })
  end

  @spec apply_read(TranscriptProjection.t(), Session.editor_arrival_transcript(), map()) ::
          TranscriptProjection.t()
  defp apply_read(projection, {live_from, {:unchanged, cursor}}, syntax) do
    {next, :follow} =
      TranscriptProjection.set_live_from(
        projection,
        :follow,
        live_from,
        {nil, syntax, &MingaEditor.AgentLifecycle.style_message/3}
      )

    TranscriptProjection.advance_source_cursor(next, cursor)
  end

  defp apply_read(projection, {live_from, {:replace, _outcome, snapshot, _files}}, syntax) do
    TranscriptProjection.replace(
      projection,
      snapshot.entries,
      snapshot.pinned_ids,
      snapshot.cursor,
      {nil, syntax, &MingaEditor.AgentLifecycle.style_message/3},
      live_from
    )
  end

  defp apply_read(projection, {live_from, {:changes, changes}}, syntax) do
    {next, _reading} =
      TranscriptProjection.apply_changes(
        projection,
        changes,
        :follow,
        {nil, syntax, &MingaEditor.AgentLifecycle.style_message/3},
        live_from
      )

    next
  end
end
