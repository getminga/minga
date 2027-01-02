defmodule MingaEditor.Agent.ConversationRestore do
  @moduledoc "Reattaches saved local or remote conversations outside the Editor mailbox."

  @behaviour MingaEditor.Effect

  alias Minga.Distribution.ConnectionManager
  alias Minga.Project.Root
  alias MingaAgent.{ModelCatalog, Session, SessionManager, SessionStore, WorkingFolder}
  alias MingaEditor.Agent.{ConversationWorkflow, DraftWorkflow, PromptBuffer, UIState}
  alias MingaEditor.AgentLifecycle
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.Remote.{EventReplay, SessionClient}
  alias MingaEditor.Remote.SessionClient.Attachment
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.{Conversation, Conversations, Remote, Windows}
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.Window

  @type reference_key :: {String.t(), String.t() | nil}
  @type context :: %{
          optional(:destination) =>
            Minga.Distribution.Work.target()
            | {:attaching, ConnectionManager.destination(), pos_integer()}
            | nil,
          manager: GenServer.server(),
          remote_manager: GenServer.server(),
          editor: pid(),
          subscriber: pid(),
          drivers: %{String.t() => Attachment.t() | nil},
          attach_request: MingaEditor.State.Remote.attach_request() | nil,
          withdrawing: Remote.withdrawals(),
          opts: keyword()
        }
  @type replay :: %{
          transcript: MingaAgent.Session.editor_transcript_snapshot(),
          snapshot: MingaAgent.Session.editor_snapshot(),
          events: [MingaAgent.EventLog.EventRecord.t()],
          latest_event_id: non_neg_integer()
        }
  @type local_attachment :: {:local, String.t() | nil} | {:local, String.t() | nil, String.t()}
  @type attachment ::
          {Conversation.t(), local_attachment() | replay()}
  @type t :: %__MODULE__{
          context: context(),
          destination: Minga.Distribution.Work.target() | nil,
          key: reference_key(),
          origin: {Window.id(), Window.Content.t()} | nil,
          last_seen: non_neg_integer(),
          tool_call: String.t() | nil,
          source: MingaEditor.Agent.ProvenanceJump.origin() | nil,
          remote_offer: {pid(), String.t()} | nil,
          activation: RemoteSession.t() | nil,
          reload_local?: boolean(),
          command_help_origin: MingaEditor.Agent.CommandHelp.origin() | nil
        }
  @enforce_keys [:context, :key, :origin]
  @derive {Inspect, except: [:remote_offer, :command_help_origin]}
  defstruct [
    :context,
    :key,
    :origin,
    :tool_call,
    :source,
    :remote_offer,
    :destination,
    :activation,
    :command_help_origin,
    last_seen: 0,
    reload_local?: false
  ]

  @spec context(State.t()) :: context()
  def context(state) do
    connection = state.agent_connection
    folder = WorkingFolder.at(state.workspace.file_tree.project_root)

    provider_opts =
      Keyword.merge(connection.agent_provider_opts,
        working_folder: folder,
        project_root: WorkingFolder.root(folder)
      )

    opts = [
      provider_opts: provider_opts,
      session_start_hook_enabled?: false,
      options_server: state.interaction.options_server,
      model_defaults: MingaEditor.Agent.SessionStart.model_defaults(state)
    ]

    opts =
      if connection.agent_provider_module,
        do: Keyword.put(opts, :provider, connection.agent_provider_module),
        else: opts

    %{
      manager: connection.session_manager,
      remote_manager: state.remote.manager,
      editor: self(),
      subscriber: connection.agent_ingest || self(),
      drivers: Map.new(state.conversations, fn {id, entry} -> {id, entry.remote_driver} end),
      opts: opts,
      withdrawing: state.remote.withdrawing,
      attach_request: nil
    }
  end

  @spec schedule(
          State.t(),
          reference_key(),
          String.t() | nil,
          MingaEditor.Agent.ProvenanceJump.origin() | nil
        ) :: State.t()
  def schedule(%State{effect_scheduler: nil} = state, _key, _call, _source),
    do: ConversationWorkflow.unavailable(state)

  def schedule(%State{} = state, {id, server} = key, call, source) do
    case Conversations.fetch(state, id) do
      {:ok,
       %{remote_session: %RemoteSession{server_name: ^server, connection_status: :disconnected}}} ->
        ConversationWorkflow.open(state, id, :remote_snapshot)

      _ ->
        schedule_selection(state, key, call, source)
    end
  end

  defp schedule_selection(state, key, call, source) do
    schedule_open(state, %__MODULE__{
      context: context(state),
      key: key,
      origin: origin(state),
      command_help_origin: local_command_help_origin(state, key),
      tool_call: call,
      source: source
    })
  end

  @doc "Reopens a local saved conversation after stopping any stale session registered under its ID."
  @spec schedule_reload(State.t(), String.t(), keyword()) :: State.t()
  def schedule_reload(state, id, opts \\ [])

  def schedule_reload(%State{effect_scheduler: nil} = state, _id, _opts),
    do: ConversationWorkflow.unavailable(state)

  def schedule_reload(%State{} = state, id, opts) when is_binary(id) do
    ctx = context(state)

    ctx =
      case Keyword.get(opts, :session_store_dir) do
        dir when is_binary(dir) ->
          %{ctx | opts: Keyword.put(ctx.opts, :session_store_dir, dir)}

        _other ->
          ctx
      end

    schedule_open(state, %__MODULE__{
      context: ctx,
      key: {id, nil},
      origin: origin(state),
      command_help_origin: local_command_help_origin(state, {id, nil}),
      reload_local?: true
    })
  end

  @spec local_command_help_origin(State.t(), reference_key()) ::
          MingaEditor.Agent.CommandHelp.origin() | nil
  defp local_command_help_origin(state, {id, nil}) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{command_help_origin: {_, _} = origin}} -> origin
      _ -> nil
    end
  end

  defp local_command_help_origin(_state, _key), do: nil

  @doc "Defers terminal readiness until the exact requested driver has authority."
  @spec attach_terminal(State.t(), Remote.attachment_key(), pid(), String.t(), GenServer.from()) ::
          State.t()
  def attach_terminal(state, key, session, token, from) do
    if is_nil(state.remote.terminal_wait) and accepts_identity?(state, key) do
      next = schedule_remote(state, key, session, token, 0)

      case next.remote.pending_open do
        {request, %{key: ^key, expected_session: ^session}} ->
          %{next | remote: Remote.wait_for_terminal(next.remote, request, from)}

        _ ->
          terminal_reply(next, from, {:error, :unavailable})
      end
    else
      GenServer.reply(from, {:error, :unavailable})
      state
    end
  end

  @doc "Completes an explicit terminal launch only for its installed broker endpoint."
  @spec terminal_ready(State.t(), pid(), pid()) :: State.t()
  def terminal_ready(%{remote: %{terminal_wait: {endpoint, from}}} = state, session, endpoint) do
    case SessionClient.driver(state, session) do
      %Attachment{pid: ^endpoint} -> terminal_reply(state, from, :ok)
      _ -> terminal_reply(state, from, {:error, :unavailable})
    end
  end

  def terminal_ready(state, _, _), do: state

  defp terminal_reply(state, from, result) do
    GenServer.reply(from, result)
    %{state | remote: Remote.finish_terminal(state.remote)}
  end

  @doc "Opens the exact offered remote registration without blocking the editor."
  @spec schedule_remote(State.t(), reference_key(), pid(), String.t(), non_neg_integer()) ::
          State.t()
  def schedule_remote(%State{effect_scheduler: nil} = state, _key, _pid, _token, _cursor),
    do: ConversationWorkflow.unavailable(state)

  def schedule_remote(%State{} = state, key, pid, token, cursor) do
    schedule_open(state, %__MODULE__{
      context: context(state),
      key: key,
      origin: origin(state),
      last_seen: cursor,
      remote_offer: {pid, token}
    })
  end

  @spec origin(State.t()) :: {Window.id(), Window.Content.t()} | nil
  defp origin(state) do
    case Windows.active_struct(state.workspace.windows) do
      %Window{id: id, content: content} -> {id, content}
      nil -> nil
    end
  end

  @spec schedule_open(State.t(), t()) :: State.t()
  defp schedule_open(state, %__MODULE__{origin: nil}), do: ConversationWorkflow.unavailable(state)

  defp schedule_open(state, %__MODULE__{key: {_id, nil}} = effect),
    do: admit_open(state, effect, nil)

  defp schedule_open(state, effect) do
    intent = %{
      key: effect.key,
      expected_session: offered_session(effect.remote_offer),
      origin: effect.origin,
      tool_call: effect.tool_call,
      source: effect.source
    }

    case Remote.join_open(state.remote, intent) do
      {:ok, remote} -> %{state | remote: remote}
      :different -> admit_open(state, effect, intent)
    end
  end

  @spec offered_session({pid(), String.t()} | nil) :: pid() | nil
  defp offered_session({session, _token}), do: session
  defp offered_session(nil), do: nil

  @spec admit_open(State.t(), t(), Remote.open_intent() | nil) :: State.t()
  defp admit_open(state, effect, intent) do
    remote = Remote.withdraw_open(state.remote)
    state = %{state | remote: remote}

    case intent do
      nil ->
        schedule_request(state, effect, :open_conversation, nil)

      %{key: key, expected_session: expected} ->
        state = cancel_attach(Remote.pending_request(state.remote, :open_conversation), state)

        if Remote.blocked?(remote, key, expected) and
             is_nil(Remote.recovery_fence(remote.withdrawing, key, expected)) do
          ConversationWorkflow.unavailable(state)
        else
          schedule_request(state, effect, {:open_remote_conversation, key}, intent)
        end
    end
  end

  @spec schedule_request(State.t(), t(), Request.resource(), Remote.open_intent() | nil) ::
          State.t()
  defp schedule_request(state, effect, resource, intent) do
    request = attachment_request(effect, resource)

    case SessionClient.schedule_attachment(state, request, :context) do
      {:ok, state} when is_nil(intent) ->
        state

      {:ok, state} ->
        %{state | remote: Remote.put_open(state.remote, {resource, request.id}, intent)}

      {:error, _reason} ->
        ConversationWorkflow.unavailable(state)
    end
  end

  @doc "Cancels foreground navigation without killing an in-flight broker call."
  @spec cancel_open(State.t()) :: {:ok, State.t()} | :none
  def cancel_open(%State{remote: %{pending_open: nil}}), do: :none

  def cancel_open(%State{} = state),
    do: {:ok, %{state | remote: Remote.withdraw_open(state.remote)}}

  @doc "Cancels this session's pending open and catch-up after its driver detached."
  @spec cancel_remote(State.t(), Remote.attachment_key()) :: State.t()
  def cancel_remote(state, key) do
    state =
      if Remote.open_request(state.remote, key),
        do: %{state | remote: Remote.withdraw_open(state.remote)},
        else: state

    cancel_attach(Remote.pending_request(state.remote, {:refresh_conversation, key}), state)
  end

  @spec cancel_attach(Remote.attach_request() | nil, State.t()) :: State.t()
  defp cancel_attach(nil, state), do: state

  defp cancel_attach({_lane, ref} = key, state) do
    MingaEditor.EffectScheduler.cancel(state.effect_scheduler, ref)
    {remote, staged} = Remote.finish_attach(state.remote, key)
    for {_server, _id, _session, endpoint} <- staged, do: Attachment.retire(endpoint)
    %{state | remote: remote}
  end

  @doc "Refreshes an attached conversation from its last applied remote event without moving focus."
  @spec refresh(State.t(), RemoteSession.t()) :: State.t()
  def refresh(%State{effect_scheduler: nil} = state, %RemoteSession{}), do: state

  def refresh(%State{} = state, %RemoteSession{connection_status: :connected} = remote),
    do: schedule_refresh(state, remote, nil)

  def refresh(state, %RemoteSession{}), do: state

  @spec reconnect(State.t(), RemoteSession.t()) :: State.t()
  def reconnect(state, %RemoteSession{activation: {:attaching, _}} = remote),
    do: schedule_refresh(state, remote, remote)

  defp schedule_refresh(state, remote, activation) do
    key = {remote.session_id, remote.server_name}

    effect = %__MODULE__{
      context: context(state),
      origin: nil,
      key: key,
      activation: activation,
      last_seen: remote.last_seen_event_id
    }

    request = attachment_request(effect, {:refresh_conversation, key})

    case SessionClient.schedule_attachment(state, request, :context) do
      {:ok, scheduled} -> scheduled
      {:error, _reason} -> fail_activation(state, activation)
    end
  end

  defp attachment_request(%{key: {_, nil}} = effect, resource),
    do: Request.new(effect, resource, Policy.latest_wins())

  defp attachment_request(%{key: {id, server}} = effect, resource) do
    row =
      case effect do
        %{activation: %{activation: {:attaching, row}}} ->
          row

        _ ->
          ConnectionManager.connected(
            server,
            Map.get(effect.context, :remote_manager, ConnectionManager)
          )
      end

    target =
      case {row, effect.remote_offer, Map.get(effect.context.drivers, id)} do
        {nil, {pid, _}, _} -> node(pid)
        {nil, _, %Attachment{destination: nil, session: session}} -> node(session)
        _ -> row
      end

    peer = if is_map(target), do: target.node, else: target || :disconnected

    %{effect | destination: target}
    |> Request.new(resource, Policy.latest_wins())
    |> Request.remote(peer)
  end

  @impl true
  @spec run(t()) :: {:ok, attachment()} | {:error, term()}
  def run(%__MODULE__{key: {_, nil}} = effect), do: run_current(effect)

  def run(%__MODULE__{destination: destination} = effect) do
    if authorized?(effect) do
      run_current(%{effect | context: Map.put(effect.context, :destination, destination)})
    else
      {:error, :disconnected}
    end
  end

  defp authorized?(%{key: {_, nil}}), do: true

  defp authorized?(%{activation: %{activation: {:attaching, row}}}),
    do: ConnectionManager.current?(row)

  defp authorized?(%{destination: nil}), do: false

  defp authorized?(%{destination: target, remote_offer: offer}) do
    peer = if is_map(target), do: target.node, else: target
    (is_nil(offer) or node(elem(offer, 0)) == peer) and Minga.Distribution.Work.current?(target)
  end

  defp run_current(%__MODULE__{
         context: context,
         key: {id, server},
         last_seen: cursor,
         remote_offer: {session, token}
       }),
       do: acquire_remote(context, id, server, session, token, cursor)

  defp run_current(%__MODULE__{
         activation: %RemoteSession{activation: {:attaching, row}} = remote,
         context: context
       }) do
    with :ok <- ConnectionManager.authorize_attachment(row, {context.editor, remote.offer}),
         {:ok, session} <- SessionClient.session_pid(row.node, remote.session_id),
         :ok <- verify_peer(row, session) do
      acquire_remote(
        Map.put(context, :destination, {:attaching, row, remote.offer}),
        remote.session_id,
        row.name,
        session,
        nil,
        remote.last_seen_event_id
      )
    end
  end

  defp run_current(%__MODULE__{
         context: context,
         key: key,
         last_seen: cursor,
         reload_local?: reload?
       }),
       do: acquire(context, key, cursor, reload?)

  defp verify_peer(row, session) do
    if node(session) == row.node and ConnectionManager.current?(row),
      do: :ok,
      else: {:error, :disconnected}
  end

  @spec acquire(context(), reference_key(), non_neg_integer(), boolean()) ::
          {:ok, attachment()} | {:error, term()}
  def acquire(context, key, last_seen \\ 0, reload_local? \\ false)

  def acquire(context, {id, nil}, _last_seen, reload_local?) do
    with {:ok, session, durability_warning} <- local_session(context, id, reload_local?),
         # minga:allow-blocking — acquisition runs in the conversation or startup recovery effect worker
         :ok <- Session.subscribe(session, context.subscriber, questions?: true) do
      maybe_record_local_durability_warning(session, id, durability_warning)

      # minga:allow-blocking — acquisition runs in the conversation or startup recovery effect worker
      root = canonical_source_root(Session.source_project_root(session))

      # minga:allow-blocking — acquisition runs in the conversation or startup recovery effect worker
      folder = Session.working_folder(session)

      # minga:allow-blocking — acquisition runs in the conversation or startup recovery effect worker
      title = Session.metadata(session).title

      # minga:allow-blocking — acquisition runs in the conversation or startup recovery effect worker
      messages = Session.messages(session)

      conv =
        entry(id, session)
        |> Conversation.in_project(root)
        |> Conversation.set_working_folder(folder)

      hydrated =
        Conversation.set_ui(conv, PromptBuffer.hydrate_history_messages(conv.ui, messages))

      {:ok, {hydrated, local_receipt(title, durability_warning)}}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  def acquire(context, {id, server}, last_seen, _reload_local?) do
    target =
      Map.get_lazy(context, :destination, fn ->
        ConnectionManager.connected(server, Map.get(context, :remote_manager, ConnectionManager))
      end)

    peer = if is_map(target), do: target.node, else: target

    with :ok <- Minga.Distribution.Work.offered(target),
         {:ok, session} when node(session) == peer <- SessionClient.session_pid(peer, id),
         :ok <- Minga.Distribution.Work.authorize(target) do
      acquire_remote(Map.put(context, :destination, target), id, server, session, nil, last_seen)
    else
      {:ok, _changed} -> {:error, :disconnected}
      error -> error
    end
  end

  @spec canonical_source_root(String.t() | nil) :: String.t() | nil
  defp canonical_source_root(nil), do: nil

  defp canonical_source_root(root) do
    case Root.canonical_path(root) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> nil
    end
  end

  @spec acquire_remote(
          context(),
          String.t(),
          String.t(),
          pid(),
          String.t() | nil,
          non_neg_integer()
        ) ::
          {:ok, attachment()} | {:error, term()}
  defp acquire_remote(context, id, server, session, token, cursor) do
    request =
      if key = Map.get(context, :attach_request) do
        fenced = Remote.recovery_fence(context.withdrawing, {id, server}, session)
        {server, key, fenced}
      end

    with {:ok, driver, result} <-
           SessionClient.attach_editor(
             context.editor,
             id,
             session,
             token,
             cursor,
             get_in(context, [:drivers, id]),
             request,
             context[:destination]
           ) do
      {entry, result} = remote_attachment(id, server, session, cursor, result)
      {:ok, {Conversation.set_remote_driver(entry, driver), result}}
    end
  end

  @spec remote_attachment(
          String.t(),
          String.t(),
          pid(),
          non_neg_integer(),
          MingaAgent.RemoteAPI.attach_result()
        ) :: attachment()
  def remote_attachment(
        id,
        server,
        session,
        cursor,
        %{events: events, latest_event_id: latest} = result
      ) do
    applied = if events == [], do: max(cursor, latest), else: cursor

    remote =
      RemoteSession.new(server, id, :connected, applied)
      |> RemoteSession.at(Atom.to_string(node(session)))

    folder = Conversation.snapshot_working_folder(Map.get(result, :snapshot))

    attached =
      entry(id, session)
      |> Conversation.set_remote_session(remote)
      |> Conversation.set_working_folder(folder)

    {attached, Map.take(result, [:transcript, :snapshot, :events, :latest_event_id])}
  end

  @spec entry(String.t(), pid()) :: Conversation.t()
  defp entry(id, session),
    do: id |> Conversation.new(UIState.toggle(UIState.new())) |> Conversation.attach(session)

  @spec local_session(context(), String.t(), boolean()) ::
          {:ok, pid(), String.t() | nil} | {:error, term()}
  defp local_session(context, id, true) do
    case SessionManager.get_session(context.manager, id) do
      {:ok, existing} ->
        if writable_in_target_project?(existing, context) do
          {:ok, existing, nil}
        else
          _ = SessionManager.stop_session(context.manager, id)
          SessionManager.await_stopped(context.manager, id)
          load_local_session(context, id)
        end

      {:error, :not_found} ->
        SessionManager.await_stopped(context.manager, id)
        load_local_session(context, id)
    end
  end

  defp local_session(context, id, false) do
    case SessionManager.get_session(context.manager, id) do
      {:ok, session} -> {:ok, session, nil}
      {:error, :not_found} -> load_local_session(context, id)
    end
  end

  @spec writable_in_target_project?(pid(), context()) :: boolean()
  defp writable_in_target_project?(session, context) do
    expected_root =
      context.opts
      |> Keyword.get(:provider_opts, [])
      |> Keyword.get(:project_root)
      |> canonical_source_root()

    # minga:allow-blocking — acquisition runs in the conversation or startup recovery effect worker
    folder = Session.working_folder(session)

    # minga:allow-blocking — acquisition runs in the conversation or startup recovery effect worker
    source_root = canonical_source_root(Session.source_project_root(session))

    is_binary(expected_root) and not WorkingFolder.read_only?(folder) and
      source_root == expected_root
  end

  @spec load_local_session(context(), String.t()) ::
          {:ok, pid(), String.t() | nil} | {:error, term()}
  defp load_local_session(context, id) do
    with {:ok, _saved} <- SessionStore.load_recoverable(id, context.opts[:session_store_dir]),
         {:ok, :ready} <- load_catalog(context.opts),
         {:ok, ^id, session} <-
           SessionManager.start_or_get_session(context.manager, id, context.opts),
         {:ok, durability_warning} <- load_installed_local_session(session, id) do
      {:ok, session, durability_warning}
    end
  end

  @spec load_installed_local_session(pid(), String.t()) ::
          {:ok, String.t() | nil} | {:error, term()}
  defp load_installed_local_session(session, id) do
    # minga:allow-blocking — local hydration runs in the conversation or startup recovery effect worker
    case Session.load_session(session, id, id) do
      :ok ->
        {:ok, nil}

      {:error, {:checkpoint_reconciliation_uncertain, reason}} ->
        {:ok, local_durability_warning(reason)}

      {:error, _reason} = error ->
        error
    end
  end

  @spec local_durability_warning(term()) :: String.t()
  defp local_durability_warning(reason) do
    "Opened conversation, but disk durability after checkpoint reconciliation could not be confirmed: #{inspect(reason)}"
  end

  @spec maybe_record_local_durability_warning(pid(), String.t(), String.t() | nil) :: :ok
  defp maybe_record_local_durability_warning(_session, _id, nil), do: :ok

  defp maybe_record_local_durability_warning(session, id, warning) do
    Minga.Log.warning(:editor, "[ConversationRestore] #{id}: #{warning}")
    Session.add_system_message_for_id(session, id, warning, :error)
  end

  @spec local_receipt(String.t() | nil, String.t() | nil) :: local_attachment()
  defp local_receipt(title, nil), do: {:local, title}
  defp local_receipt(title, warning), do: {:local, title, warning}

  @spec load_catalog(keyword()) :: {:ok, :ready} | {:error, term()}
  defp load_catalog(opts) do
    case opts[:provider] do
      provider when provider in [nil, MingaAgent.Providers.Native] -> ModelCatalog.load()
      _custom -> {:ok, :ready}
    end
  end

  @impl true
  @spec apply(State.t(), Outcome.t()) :: {State.t(), Outcome.t()}
  def apply(
        state,
        %Outcome{
          request: %{
            effect: %{activation: %RemoteSession{activation: {:attaching, row}} = remote}
          },
          value: {:completed, attachment}
        } = outcome
      ) do
    check =
      if current_candidate?(state, remote, outcome.request, attachment),
        do: MingaEditor.Effects.RemoteAttachmentCheck.schedule(state, outcome, row),
        else: :error

    case check do
      {:ok, pending} -> {pending, outcome}
      :error -> {confirm(state, outcome, {:failed, :unavailable}), outcome}
    end
  end

  def apply(state, %Outcome{} = outcome) do
    {state, outcome} =
      if match?({:completed, _}, outcome.value) and not authorized?(outcome.request.effect) do
        {retire_unused(state, outcome.value), Outcome.stale(outcome, :disconnected)}
      else
        {state, outcome}
      end

    {updated, result} = apply_result(state, outcome)
    next = SessionClient.finish_attachment(updated, result)
    {finish_terminal(next, result), result}
  end

  defp finish_terminal(
         %{remote: %{terminal_wait: {{lane, ref}, from}}} = state,
         %Outcome{request: %{resource: lane, id: ref}} = outcome
       ) do
    if Outcome.terminal?(outcome), do: await_authority(state, from, outcome.value), else: state
  end

  defp finish_terminal(state, _), do: state

  defp await_authority(
         state,
         from,
         {:completed, {%Conversation{session: session, remote_driver: %Attachment{} = driver}, _}}
       ) do
    if SessionClient.driver(state, session) == driver do
      %{state | remote: Remote.wait_for_terminal(state.remote, driver.pid, from)}
    else
      terminal_reply(state, from, {:error, :unavailable})
    end
  end

  defp await_authority(state, from, _), do: terminal_reply(state, from, {:error, :unavailable})

  defp fail_activation(state, remote, reason \\ :unavailable)
  defp fail_activation(state, nil, _reason), do: state

  defp fail_activation(state, %RemoteSession{activation: {:attaching, row}} = remote, reason) do
    ConnectionManager.cancel({:session, remote}, row.owner)

    Conversations.update(state, remote.session_id, fn
      %Conversation{remote_session: ^remote} = entry ->
        message =
          case reason do
            :registry_busy -> "Cannot lock servers.exs. Check directory permissions and retry."
            :destination_changed -> "Check the destination in Remote Hosts and retry."
            _ -> "Session #{remote.session_id} is unavailable on #{remote.server_name}."
          end

        failure = RemoteSession.activation(remote, {:failed, message})

        Conversation.set_remote_session(entry, failure)

      entry ->
        entry
    end)
  end

  @doc "Adopts only the driver still staged for this pane after the fresh registry check."
  @spec confirm(State.t(), Outcome.t(), Outcome.value()) :: State.t()
  def confirm(state, %Outcome{value: {:completed, attachment}} = outcome, result) do
    %RemoteSession{activation: {:attaching, row}} = remote = outcome.request.effect.activation

    updated =
      case result do
        {:completed, grant} ->
          if current_candidate?(state, remote, outcome.request, attachment) and
               accept_driver(row, remote.offer, grant, attachment) do
            state |> register(attachment) |> present(attachment)
          else
            Minga.Distribution.AttachmentGrant.release(grant)
            fail_activation(state, remote, :destination_changed)
          end

        {_, reason} ->
          fail_activation(state, remote, reason)
      end

    SessionClient.finish_attachment(updated, outcome)
  end

  defp accept_driver(row, offer, grant, {%Conversation{remote_driver: driver}, _}) do
    ref = :erlang.monitor(:process, driver.pid, [{:tag, {:remote_driver_down, driver.session}}])

    if ConnectionManager.accept(row, offer, grant) do
      true
    else
      Process.demonitor(ref, [:flush])
      false
    end
  end

  defp current_candidate?(state, remote, request, attachment) do
    match?({:ok, %{remote_session: ^remote}}, Conversations.fetch(state, remote.session_id)) and
      Conversations.mounted?(state, remote.session_id) and
      current_attachment?(state, request, attachment)
  end

  @spec apply_result(State.t(), Outcome.t()) :: {State.t(), Outcome.t()}
  defp apply_result(
         state,
         %Outcome{request: %{effect: %{activation: %RemoteSession{} = remote}}} = outcome
       ) do
    if Outcome.terminal?(outcome),
      do: {fail_activation(state, remote), outcome},
      else: {state, outcome}
  end

  defp apply_result(
         state,
         %Outcome{request: %{effect: %__MODULE__{origin: nil, key: {id, server}}}} = outcome
       ) do
    with {:ok, %Conversation{remote_session: %RemoteSession{server_name: ^server}}} <-
           Conversations.fetch(state, id),
         :connected <- Remote.server_status(state.remote, server),
         {:completed, attachment} <- outcome.value do
      if current_attachment?(state, outcome.request, attachment) do
        {state |> register(attachment) |> present(attachment), outcome}
      else
        {retire_unused(state, outcome.value), outcome}
      end
    else
      _stale_or_unavailable -> {retire_unused(state, outcome.value), outcome}
    end
  end

  defp apply_result(state, %Outcome{request: %{effect: %__MODULE__{} = effect}} = outcome) do
    intent = open_intent(state, outcome.request, effect)

    if intent && intent.origin == origin(state) && not failed_remote?(effect.key, outcome) do
      apply_open_result(state, outcome, intent)
    else
      apply_non_front_result(state, effect, outcome, intent)
    end
  end

  @spec apply_non_front_result(State.t(), t(), Outcome.t(), t() | Remote.open_intent() | nil) ::
          {State.t(), Outcome.t()}
  defp apply_non_front_result(state, effect, outcome, intent) do
    case non_front_tab_id(state, effect, outcome, intent) do
      {:ok, tab_id} ->
        apply_background_open_result(state, outcome, intent, tab_id)

      :error ->
        if is_binary(elem(effect.key, 1)) && Outcome.terminal?(outcome),
          do: settle_inactive_open(state, effect.key, outcome, intent),
          else: {state, outcome}
    end
  end

  @spec non_front_tab_id(State.t(), t(), Outcome.t(), t() | Remote.open_intent() | nil) ::
          {:ok, MingaEditor.State.Tab.id()} | :error
  defp non_front_tab_id(_state, _effect, _outcome, nil), do: :error

  defp non_front_tab_id(state, effect, outcome, intent) do
    if failed_remote?(effect.key, outcome),
      do: :error,
      else: background_tab_origin(state, intent.origin)
  end

  @spec background_tab_origin(State.t(), {Window.id(), Window.Content.t()} | nil) ::
          {:ok, MingaEditor.State.Tab.id()} | :error
  defp background_tab_origin(_state, nil), do: :error

  defp background_tab_origin(%State{} = state, target_origin) do
    case MingaEditor.Shell.Runtime.traditional_tab_bar(state.shell_runtime) do
      %{tabs: tabs, active_id: active_id} ->
        Enum.find_value(tabs, :error, &matching_tab_id(&1, active_id, target_origin))

      nil ->
        :error
    end
  end

  @spec matching_tab_id(
          MingaEditor.State.Tab.t(),
          MingaEditor.State.Tab.id() | nil,
          {Window.id(), Window.Content.t()}
        ) :: {:ok, MingaEditor.State.Tab.id()} | nil
  defp matching_tab_id(
         %{id: tab_id, context: %{windows: %Windows{} = windows}},
         active_id,
         target
       )
       when tab_id != active_id do
    case Windows.active_struct(windows) do
      %Window{id: win_id, content: content} when {win_id, content} == target -> {:ok, tab_id}
      _other -> nil
    end
  end

  defp matching_tab_id(_tab, _active_id, _target), do: nil

  @spec open_intent(State.t(), Request.t(), t()) :: t() | Remote.open_intent() | nil
  defp open_intent(_state, _request, %__MODULE__{key: {_id, nil}} = effect), do: effect

  defp open_intent(state, request, %__MODULE__{}),
    do: Remote.requested_open(state.remote, {request.resource, request.id})

  @spec settle_inactive_open(
          State.t(),
          Remote.attachment_key(),
          Outcome.t(),
          Remote.open_intent() | nil
        ) :: {State.t(), Outcome.t()}
  defp settle_inactive_open(state, key, outcome, intent) do
    remote = if intent, do: Remote.withdraw_open(state.remote), else: state.remote
    {state, result} = settle_withdrawal(%{state | remote: remote}, key, outcome)

    if intent && intent.origin == origin(state) && match?({:failed, _}, outcome.value) do
      {id, _server} = key

      failed =
        state
        |> report_open_failure(outcome.value)
        |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.fail_pending_review(id)

      {failed, result}
    else
      {state, result}
    end
  end

  @spec failed_remote?(reference_key(), Outcome.t()) :: boolean()
  defp failed_remote?({_id, server}, %Outcome{value: {status, _}}),
    do: is_binary(server) and status in [:failed, :canceled, :stale]

  defp failed_remote?(_key, _outcome), do: false

  @spec settle_withdrawal(State.t(), Remote.attachment_key(), Outcome.t()) ::
          {State.t(), Outcome.t()}
  defp settle_withdrawal(state, key, %Outcome{request: request, value: value} = outcome) do
    state =
      if Remote.withdrawn?(state.remote, key, request.id) do
        finish_withdrawn_attach(state, key, request, value)
      else
        retire_unused(state, value)
      end

    {state, outcome}
  end

  @spec finish_withdrawn_attach(State.t(), Remote.attachment_key(), Request.t(), Outcome.value()) ::
          State.t()
  defp finish_withdrawn_attach(
         state,
         {id, server} = key,
         request,
         {:completed, {%Conversation{remote_driver: %Attachment{} = driver}, _replay}}
       ) do
    req = {request.resource, request.id}
    %{pid: endpoint, session: session} = driver

    if Remote.staged?(state.remote, req, {server, id, session, driver}) do
      completion = Process.monitor(endpoint)
      remote = Remote.settling_open(state.remote, key, request.id, completion)
      Attachment.release(driver, server, completion)
      %{state | remote: remote}
    else
      %{state | remote: Remote.withdrawal_result(state.remote, key, request.id, :detached)}
    end
  end

  defp finish_withdrawn_attach(state, key, request, value) do
    staged = Remote.staged_driver(state.remote, {request.resource, request.id}, key)

    status =
      if is_nil(staged) or value in [{:failed, :not_driver}, {:failed, :invalid_event_cursor}],
        do: :detached,
        else: :uncertain

    %{state | remote: Remote.withdrawal_result(state.remote, key, request.id, status)}
  end

  @spec apply_open_result(State.t(), Outcome.t(), t() | Remote.open_intent()) ::
          {State.t(), Outcome.t()}
  defp apply_open_result(
         state,
         %Outcome{request: request, value: {:completed, {%Conversation{id: id}, _} = attach}} =
           outcome,
         intent
       ) do
    if accepts_identity?(state, intent.key) and current_attachment?(state, request, attach) do
      state =
        state
        |> flush_replaced_background_origin(intent.origin, id)
        |> register(attach, command_help_origin(intent))
        |> ConversationWorkflow.open(id, arrival(attach))
        |> present_opened(attach, intent)
        |> maybe_publish_durability_warning(attach)

      {state, outcome}
    else
      {id, _server} = intent.key

      failed =
        state
        |> retire_unused(outcome.value)
        |> ConversationWorkflow.unavailable()
        |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.fail_pending_review(id)

      {failed, outcome}
    end
  end

  defp apply_open_result(state, %Outcome{value: {:failed, _reason}} = outcome, intent) do
    {id, _server} = intent.key

    failed =
      state
      |> ConversationWorkflow.unavailable()
      |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.fail_pending_review(id)

    {failed, outcome}
  end

  defp apply_open_result(state, outcome, _intent), do: {state, outcome}

  @spec apply_background_open_result(
          State.t(),
          Outcome.t(),
          t() | Remote.open_intent(),
          MingaEditor.State.Tab.id()
        ) :: {State.t(), Outcome.t()}
  defp apply_background_open_result(
         state,
         %Outcome{request: request, value: {:completed, {%Conversation{id: id}, _} = attach}} =
           outcome,
         intent,
         tab_id
       ) do
    if accepts_identity?(state, intent.key) and current_attachment?(state, request, attach) do
      state =
        state
        |> flush_replaced_background_origin(intent.origin, id)
        |> register(attach, command_help_origin(intent))
        |> Conversations.update(id, &Conversation.mark_arrival_pending(&1, true))
        |> DraftWorkflow.ensure_background_composer(id)
        |> DraftWorkflow.bind(id)
        |> arm_background_provenance_jump(id, intent.tool_call, intent.source)
        |> ConversationWorkflow.open_in_background_tab(tab_id, id)

      {state, outcome}
    else
      {id, _server} = intent.key

      failed =
        state
        |> retire_unused(outcome.value)
        |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.fail_pending_review(id)

      {failed, outcome}
    end
  end

  defp apply_background_open_result(
         state,
         %Outcome{value: {:failed, _reason}} = outcome,
         intent,
         _tab_id
       ) do
    {id, _server} = intent.key

    {MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.fail_pending_review(state, id),
     outcome}
  end

  defp apply_background_open_result(state, outcome, _intent, _tab_id), do: {state, outcome}

  @spec flush_replaced_background_origin(
          State.t(),
          {Window.id(), Window.Content.t()} | nil,
          Conversation.id()
        ) :: State.t()
  defp flush_replaced_background_origin(state, {_win_id, {:agent_chat, old_id}}, id)
       when is_binary(old_id) and old_id != id,
       do: DraftWorkflow.flush_background(state, old_id)

  defp flush_replaced_background_origin(state, _origin, _id), do: state

  @spec arm_background_provenance_jump(
          State.t(),
          Conversation.id(),
          String.t() | nil,
          MingaEditor.Agent.ProvenanceJump.origin() | nil
        ) :: State.t()
  defp arm_background_provenance_jump(state, _id, nil, _source), do: state

  defp arm_background_provenance_jump(state, id, tool_call_id, origin) do
    jump = MingaEditor.Agent.ProvenanceJump.request({:tool_call_id, tool_call_id}, origin)

    Conversations.update(state, id, fn %Conversation{ui: ui} = conv ->
      panel = UIState.Panel.set_provenance_jump(ui.panel, jump)
      Conversation.set_ui(conv, UIState.replace_panel(ui, panel))
    end)
  end

  @spec command_help_origin(t() | Remote.open_intent()) ::
          MingaEditor.Agent.CommandHelp.origin() | nil
  defp command_help_origin(%__MODULE__{command_help_origin: origin}), do: origin
  defp command_help_origin(_remote_intent), do: nil

  @spec present_opened(State.t(), attachment(), t() | Remote.open_intent()) :: State.t()
  defp present_opened(state, {%Conversation{id: id}, _snapshot} = attachment, intent) do
    if Conversations.focused_id(state) == id do
      state
      |> present(attachment)
      |> MingaEditor.Commands.Agent.arm_provenance_jump(intent.tool_call, intent.source)
      |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.continue_pending_review(id)
    else
      state
    end
  end

  @spec report_open_failure(State.t(), Outcome.value()) :: State.t()
  defp report_open_failure(state, {:failed, :legacy_retirement}),
    do:
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "Reopen the editor to reconnect this conversation"
      )

  defp report_open_failure(state, {:failed, :retirement_pending}),
    do:
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "The old connection is still closing. Open the conversation again once it has closed."
      )

  defp report_open_failure(state, _failure), do: ConversationWorkflow.unavailable(state)

  @spec maybe_publish_durability_warning(State.t(), attachment()) :: State.t()
  defp maybe_publish_durability_warning(state, {_entry, {:local, _title, warning}}),
    do: NoticeWorkflow.publish(state, warning)

  defp maybe_publish_durability_warning(state, _attach), do: state

  @spec arrival(attachment()) :: ConversationWorkflow.arrival()
  defp arrival({_entry, {:local, _title}}), do: :fetch
  defp arrival({_entry, {:local, _title, _warning}}), do: :fetch
  defp arrival({_entry, _receipt}), do: :remote_snapshot

  @doc "Rejects a remote result whose prepared driver no longer belongs to the request."
  @spec current_attachment?(State.t(), Request.t(), attachment()) :: boolean()
  def current_attachment?(_state, _request, {%Conversation{remote_session: nil}, _result}),
    do: true

  def current_attachment?(
        state,
        request,
        {%Conversation{
           remote_session: %{server_name: server},
           remote_driver: %Attachment{} = driver
         }, _result}
      ) do
    SessionClient.current_attachment?(state, request, server, driver)
  end

  def current_attachment?(_state, _request, _unbound), do: false

  @spec retire_unused(State.t(), Outcome.value()) :: State.t()
  defp retire_unused(
         state,
         {:completed, {%Conversation{remote_driver: %Attachment{} = driver}, _}}
       ) do
    if SessionClient.driver(state, driver.session) != driver, do: Attachment.retire(driver)
    state
  end

  defp retire_unused(state, _value), do: state

  @doc "A session ID cannot select a record belonging to a different server."
  @spec accepts_identity?(State.t(), reference_key()) :: boolean()
  def accepts_identity?(state, {id, server}) do
    case Conversations.fetch(state, id) do
      :error -> true
      {:ok, %Conversation{remote_session: nil}} -> is_nil(server)
      {:ok, %Conversation{remote_session: %RemoteSession{server_name: owner}}} -> owner == server
    end
  end

  @spec register(State.t(), attachment(), MingaEditor.Agent.CommandHelp.origin() | nil) ::
          State.t()
  def register(
        state,
        {%Conversation{id: id, session: session, remote_session: remote} = entry, result},
        command_help_origin \\ nil
      ) do
    driver = entry.remote_driver

    case Conversations.fetch(state, id) do
      {:ok, %{remote_driver: %Attachment{} = old}} when old != driver -> Attachment.retire(old)
      _unchanged -> :ok
    end

    if driver, do: Attachment.commit(driver)

    state =
      case remote do
        %RemoteSession{server_name: server} ->
          %{state | remote: Remote.confirm_replacement(state.remote, {id, server}, session)}

        nil ->
          state
      end

    root = if is_nil(remote), do: entry.project_root, else: state.workspace.file_tree.project_root

    state =
      case Conversations.fetch(state, id) do
        {:ok, %Conversation{session: old_session}}
        when is_nil(remote) and old_session != session ->
          DraftWorkflow.reset_reopened_ui(state, id, session, entry.ui.panel.prompt_history)

        _new_or_same_session ->
          state
      end

    state
    |> Conversations.open(Conversation.in_project(entry, root))
    |> MingaEditor.Agent.CommandHelp.detach(id)
    |> Conversations.update(id, fn current ->
      current
      |> restore_conversation_folder(remote, root, entry.working_folder)
      |> Conversation.attach(session)
      |> update_applied_remote(remote)
      |> Conversation.set_remote_driver(driver)
      |> remember_remote_replay(result)
    end)
    |> MingaEditor.Agent.CommandHelp.bind(id, command_help_origin)
    |> MingaEditor.Agent.TaskWorkflow.follow(session,
      session_id: id,
      title: title(result)
    )
  end

  @spec restore_conversation_folder(
          Conversation.t(),
          RemoteSession.t() | nil,
          String.t() | nil,
          WorkingFolder.t() | nil
        ) :: Conversation.t()
  defp restore_conversation_folder(current, nil, root, folder) do
    current
    |> Conversation.in_project(root)
    |> Conversation.set_working_folder(folder)
  end

  defp restore_conversation_folder(current, _remote, _root, nil), do: current

  defp restore_conversation_folder(current, _remote, _root, folder),
    do: Conversation.set_working_folder(current, folder)

  @spec remember_remote_replay(
          Conversation.t(),
          local_attachment() | replay()
        ) ::
          Conversation.t()
  defp remember_remote_replay(entry, {:local, _title}), do: entry
  defp remember_remote_replay(entry, {:local, _title, _warning}), do: entry

  defp remember_remote_replay(%Conversation{} = entry, %{events: events, snapshot: snapshot}) do
    pending =
      case {entry.pending_catchup_events, events} do
        {pending, []} -> pending
        {[], events} -> events
        {pending, events} -> Enum.uniq_by(pending ++ events, & &1.id)
      end

    entry
    |> Conversation.set_pending_catchup_events(pending)
    |> project_remote_connection(snapshot)
  end

  @spec update_applied_remote(Conversation.t(), RemoteSession.t() | nil) :: Conversation.t()
  defp update_applied_remote(
         %Conversation{
           remote_session: %RemoteSession{server_name: server, last_seen_event_id: cursor},
           pending_catchup_events: [_ | _]
         } = entry,
         %RemoteSession{server_name: server} = remote
       ) do
    Conversation.set_remote_session(entry, RemoteSession.set_last_seen_event_id(remote, cursor))
  end

  defp update_applied_remote(entry, remote), do: Conversation.set_remote_session(entry, remote)

  @spec project_remote_connection(Conversation.t(), MingaAgent.Session.editor_snapshot()) ::
          Conversation.t()
  defp project_remote_connection(entry, %{
         connection: %MingaAgent.Session.ConnectionSnapshot{} = connection
       }),
       do: Conversation.set_ui(entry, UIState.project_connection(entry.ui, connection))

  defp project_remote_connection(entry, _snapshot), do: entry

  @spec title(local_attachment() | replay()) ::
          String.t() | nil
  defp title({:local, title}), do: title
  defp title({:local, title, _warning}), do: title
  defp title(%{snapshot: snapshot}), do: Map.get(snapshot, :conversation_title)

  @spec present(State.t(), attachment()) :: State.t()
  def present(state, {_entry, {:local, _title}}), do: state
  def present(state, {_entry, {:local, _title, _warning}}), do: state

  def present(state, {%Conversation{id: id}, _snapshot} = attachment) do
    if state.last_conversation == id and Conversations.focused_id(state) == id,
      do: present_attached(state, attachment),
      else: state
  end

  @spec present_attached(State.t(), attachment()) :: State.t()
  defp present_attached(
         state,
         {%Conversation{id: id, session: session},
          %{transcript: transcript, snapshot: snapshot, latest_event_id: latest}}
       ) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{session: ^session, pending_catchup_events: events}} ->
        state
        |> AgentLifecycle.restore_remote_transcript(transcript)
        |> EventReplay.replay_active(session, events)
        |> AgentLifecycle.apply_session_snapshot(session, snapshot)
        |> Conversations.update(id, &mark_replay_applied(&1, latest))

      _stale ->
        state
    end
  end

  @spec mark_replay_applied(Conversation.t(), non_neg_integer()) :: Conversation.t()
  defp mark_replay_applied(
         %Conversation{remote_session: remote, pending_catchup_events: events} = entry,
         latest
       ) do
    cursor = Enum.reduce(events, max(remote.last_seen_event_id, latest), &max(&1.id, &2))

    entry
    |> Conversation.set_remote_session(RemoteSession.set_last_seen_event_id(remote, cursor))
    |> Conversation.set_pending_catchup_events([])
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {tag, _}}) when tag in [:completed, :failed], do: true
  def render?(%Outcome{}), do: false
end
