defmodule MingaEditor.Agent.CommandHelp do
  @moduledoc "Owns the editor side of a conversation's revocable command Help attachment."

  alias Minga.Help.Lookup
  alias MingaAgent.CommandHelp, as: Grant
  alias MingaAgent.CommandHelp.Freshness
  alias MingaEditor.Help.CommandFacts
  alias MingaEditor.State
  alias MingaEditor.State.{Conversation, Conversations}

  @type origin :: {CommandFacts.origin(), String.t() | nil}
  @type request ::
          {:read, CommandFacts.selection()} | {:verify, CommandFacts.selection(), tuple()}

  @doc "Captures the actual launcher before the new conversation takes focus."
  @spec start_origin(State.t()) :: CommandFacts.origin() | nil
  def start_origin(state) do
    case Conversations.focused_id(state) do
      nil ->
        CommandFacts.capture(state)

      id ->
        with {:ok, %Conversation{command_help_origin: {pane, _}}} <-
               Conversations.fetch(state, id),
             :ok <- check_pane(state, pane),
             do: pane
    end
    |> case do
      %{} = pane -> pane
      _ -> nil
    end
  end

  @doc "Records the launcher before a start can wait on provider discovery."
  @spec record_start_origin(State.t(), String.t(), CommandFacts.origin() | nil) :: State.t()
  def record_start_origin(state, _id, nil), do: state

  def record_start_origin(state, id, pane) do
    pane = CommandFacts.collapse_empty_launcher(state, pane, id)

    Conversations.update(state, id, fn entry ->
      Conversation.attach_command_help(entry, {pane, nil}, nil)
    end)
  end

  @doc "Returns the recorded origin and the working folder confirmed for this start."
  @spec capture(State.t(), String.t(), keyword()) :: origin() | nil
  def capture(state, id, session_opts) do
    with {:ok, %Conversation{command_help_origin: {pane, _}}} <- Conversations.fetch(state, id),
         :ok <- check_pane(state, pane) do
      {pane, Grant.workspace_root(get_in(session_opts, [:provider_opts, :working_folder]))}
    else
      _ -> nil
    end
  end

  @doc "Verifies the original saved launcher before capture marks it for Help restoration."
  @spec persisted_launcher?(State.t(), Conversation.t(), MingaEditor.Window.id()) :: boolean()
  def persisted_launcher?(
        state,
        %Conversation{
          command_help_origin: {%{window: launcher, content: {:buffer, _}} = pane, _}
        },
        launcher
      ),
      do: CommandFacts.available?(state, pane)

  def persisted_launcher?(_state, _entry, _launcher), do: false

  @doc "Recovers the exact saved launcher pane when its conversation and layout have been restored."
  @spec restored_origin(State.t(), Conversation.t()) :: origin() | nil
  def restored_origin(state, %Conversation{id: id, project_root: project, remote_session: nil}) do
    with %{launched_from: launcher} when is_integer(launcher) <-
           restored_conversation_pane(state, id),
         %{project: ^project} = pane <- CommandFacts.capture(state, {:window, launcher}) do
      {pane, project}
    else
      _ -> nil
    end
  end

  def restored_origin(_state, _conversation), do: nil

  @spec restored_conversation_pane(State.t(), String.t()) :: MingaEditor.Window.t() | nil
  defp restored_conversation_pane(state, id) do
    Enum.find_value(state.workspace.windows.map, fn
      {_id, %{content: {:agent_chat, ^id}} = window} -> window
      _ -> nil
    end)
  end

  @doc "Binds one local Session to the exact pane that authorized it."
  @spec bind(State.t(), String.t(), origin() | nil) :: State.t()
  def bind(%State{frontend: %{backend: :headless}} = state, _id, _origin), do: state
  def bind(state, _id, nil), do: state

  def bind(state, id, {pane, working_root} = origin) do
    case Conversations.fetch(state, id) do
      {:ok,
       %Conversation{
         project_root: project,
         session: session,
         remote_session: nil,
         read_only_peek: nil
       }}
      when is_pid(session) and node(session) == node() and project == pane.project ->
        if CommandFacts.available?(state, pane) do
          install(state, id, session, origin, working_root)
        else
          state
        end

      _unattached_or_restricted ->
        state
    end
  end

  @doc "Revokes the current attachment while retaining its original pane for revalidation."
  @spec detach(State.t(), String.t()) :: State.t()
  def detach(state, id) do
    Conversations.update(state, id, fn entry ->
      Grant.revoke(entry.command_help_grant)
      Conversation.attach_command_help(entry, entry.command_help_origin, nil)
    end)
  end

  @doc "Reissues an attachment after the supervisor replaced an associated local Session."
  @spec rebind(State.t(), String.t()) :: State.t()
  def rebind(state, id) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{command_help_origin: origin}} -> bind(state, id, origin)
      :error -> state
    end
  end

  @spec install(State.t(), String.t(), pid(), origin(), String.t() | nil) :: State.t()
  defp install(state, id, session, origin, working_root) do
    grant = Grant.new(id, working_root)

    state =
      Conversations.update(state, id, fn entry ->
        Grant.revoke(entry.command_help_grant)
        Conversation.attach_command_help(entry, origin, grant)
      end)

    :ok = Grant.attach(session, grant)
    state
  end

  @doc "Publishes changes to the inspected pane before an Editor callback returns."
  @spec observe_transition(term(), State.t()) :: term()
  def observe_transition({:reply, _reply, %State{} = next} = result, previous) do
    observe_panes(previous, next)
    result
  end

  def observe_transition({:noreply, %State{} = next} = result, previous) do
    observe_panes(previous, next)
    result
  end

  def observe_transition(result, _previous), do: result

  @spec observe_panes(State.t(), State.t()) :: :ok
  defp observe_panes(previous, next) do
    Enum.each(previous.conversations, fn
      {id, %Conversation{command_help_grant: %Grant{} = grant, command_help_origin: {pane, _}}} ->
        observe_pane(previous, next, id, pane, grant)

      _unattached ->
        :ok
    end)
  end

  @spec observe_pane(State.t(), State.t(), String.t(), CommandFacts.origin(), Grant.t()) ::
          :ok | nil
  defp observe_pane(previous, next, id, pane, grant) do
    case Conversations.fetch(next, id) do
      {:ok, %Conversation{command_help_grant: ^grant}} ->
        if CommandFacts.pane_stamp(previous, pane) != CommandFacts.pane_stamp(next, pane),
          do: Grant.advance_pane(grant)

      _retired ->
        Grant.revoke(grant)
    end
  end

  @doc "Resolves a worker's private grant against the editor's current local association."
  @spec read(State.t(), pid(), reference(), pid(), request()) ::
          {:ok, [Lookup.command_fact()], tuple()}
          | {:ok, Freshness.t()}
          | {:error, CommandFacts.reason()}
  def read(state, session, generation, worker, request)
      when is_pid(session) and node(session) == node() and is_pid(worker) and
             node(worker) == node() do
    with id when is_binary(id) <- Conversations.id_for_session(state, session),
         {:ok,
          %Conversation{
            command_help_grant: %Grant{generation: ^generation, conversation: ^id} = grant,
            command_help_origin: {pane, _},
            project_root: project,
            remote_session: nil,
            read_only_peek: nil
          }} <- Conversations.fetch(state, id),
         :ok <- check_attachment(grant, pane.project, project) do
      lookup(state, pane, request, grant)
    else
      _revoked -> {:error, :no_subject}
    end
  end

  def read(_state, _session, _generation, _worker, _request), do: {:error, :no_subject}

  @spec check_pane(State.t(), CommandFacts.origin()) :: :ok | :error
  defp check_pane(state, pane),
    do: if(CommandFacts.available?(state, pane), do: :ok, else: :error)

  @spec check_attachment(Grant.t(), String.t() | nil, String.t() | nil) :: :ok | :error
  defp check_attachment(grant, project, project),
    do: if(Grant.active?(grant), do: :ok, else: :error)

  defp check_attachment(_grant, _stored, _current), do: :error

  @spec lookup(State.t(), CommandFacts.origin(), request(), Grant.t()) ::
          {:ok, [Lookup.command_fact()], tuple()}
          | {:ok, Freshness.t()}
          | {:error, CommandFacts.reason()}
  defp lookup(state, pane, {:read, selection}, grant) do
    with {:ok, snapshot} <- CommandFacts.read(state, pane, :agent, selection) do
      {:ok, Enum.map(snapshot.commands, &public_fact/1), receipt(snapshot, grant)}
    end
  end

  defp lookup(state, pane, {:verify, selection, previous}, grant) do
    with {:ok, snapshot} <- CommandFacts.read(state, pane, :agent, selection) do
      if receipt(snapshot, grant) == previous,
        do: {:ok, %{snapshot.witness | pane_revision: Grant.pane_revision(grant)}},
        else: {:error, :unverified}
    end
  end

  @spec receipt(CommandFacts.snapshot(), Grant.t()) :: tuple()
  defp receipt(snapshot, grant) do
    registrations = Enum.map(snapshot.commands, &{&1.registration, &1.keys, &1.eligibility})

    {snapshot.config, snapshot.keymap, snapshot.routing, snapshot.witness.filetype,
     Grant.pane_revision(grant), registrations}
  end

  @spec public_fact(CommandFacts.detail()) :: Lookup.command_fact()
  defp public_fact(command) do
    %{
      id: command.id,
      name: Atom.to_string(command.name),
      description: command.description,
      origin: command.origin,
      keys: command.keys,
      dispatch: CommandFacts.explain_eligibility(command.eligibility)
    }
  end
end
