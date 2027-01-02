defmodule MingaAgent.Session.ProviderHelpTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Buffer.CancellationGate
  alias Minga.Config.Options
  alias Minga.Test.Call
  alias Minga.Test.EditorCase
  alias Minga.Command
  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Keymap.Active
  alias MingaAgent.CommandHelp, as: Grant
  alias MingaEditor.Agent.{CommandHelp, UIState}
  alias MingaEditor.State.{Conversation, Conversations}
  alias Minga.Help.Lookup
  alias MingaAgent.Event
  alias MingaAgent.Provider.Help
  alias MingaAgent.ProviderRegistry
  alias MingaAgent.Session
  alias MingaAgent.ToolApproval.Public

  @moduletag :share_null_journal
  @moduletag :share_artifact_runtime
  @moduletag :share_builtin_tool_registry

  defmodule RecordingProvider do
    @behaviour MingaAgent.Provider
    use GenServer

    @impl MingaAgent.Provider
    def start_link(opts) do
      if owner = opts[:owner] do
        send(owner, {:provider_binding, opts[:subscriber], opts[:help_binding]})
      end

      GenServer.start_link(__MODULE__, opts)
    end

    @impl MingaAgent.Provider
    def send_prompt(pid, request), do: GenServer.cast(pid, {:request, request})

    @impl MingaAgent.Provider
    def continue(pid, request), do: send_prompt(pid, request)

    @impl MingaAgent.Provider
    def abort(_pid, _request_id), do: :ok

    @impl MingaAgent.Provider
    def new_session(_pid), do: :ok

    @impl MingaAgent.Provider
    def get_state(_pid), do: {:ok, %{model: nil, is_streaming: false, token_usage: nil}}

    @impl GenServer
    def init(opts), do: {:ok, opts}

    @impl GenServer
    def handle_call({:record_for, owner}, _from, opts) do
      {:reply, opts[:help_binding], Keyword.put(opts, :owner, owner)}
    end

    @impl GenServer
    def handle_cast({:request, request}, opts) do
      send(opts[:subscriber], {:agent_provider_event, request.request_id, %Event.AgentStart{}})
      send(opts[:owner], {:provider_request, request.request_id})
      {:noreply, opts}
    end
  end

  test "registered providers get exactly the shared lookup before their first request", context do
    {session, binding} = start_provider(context)
    assert Help.list_for_session(session, binding) == {:ok, [Lookup.descriptor()]}
    assert {:error, :stale_provider} = Help.list_for_session(session, make_ref())
    assert {:error, :stale_request} = call(session, binding, "guessed", "Minga.Config.command/3")

    request = start_request(session)

    for query <- [
          "Minga.Config.command/3",
          "read active unsaved buffer",
          "Minga.Buffer.content/1"
        ] do
      assert call(session, binding, request, query) == Lookup.call(%{"query" => query}, :host)
    end

    assert {:ok, %{"text" => text}} = call(session, binding, request, "Minga.Config.command/3")
    assert text =~ "```elixir\nuse Minga.Config"
    assert text =~ "Minga.API.message(\"No active buffer\")\n  end\nend\n```"

    assert {:error, :invalid_arguments} =
             Help.call_for_session(session, binding, request, "minga_help", %{
               "query" => "Minga.Config.command/3",
               "extra" => true
             })

    assert {:error, :unknown_tool} =
             Help.call_for_session(session, binding, request, "get_context", %{})
  end

  test "replacement and empty allowlists survive provider switches and loading a saved session",
       context do
    for restriction <- [[tool_allowlist: []], [tools: []]] do
      {session, binding} = start_provider(context, restriction, persist?: true)
      assert {:ok, []} = Help.list_for_session(session, binding)
      request = start_request(session)

      assert {:error, :tool_not_permitted} =
               call(session, binding, request, "Minga.API.content/0")

      record = Session.session_id(session)
      assert :ok = Session.stop_turn(session, {record, request})
      assert :ok = Session.new_session(session)
      assert_receive {:provider_binding, ^session, _reset_binding}
      assert :ok = Session.set_provider(session, "help_other")
      replacement = Call.call(Session.get_provider(session), {:record_for, self()})
      assert is_reference(replacement)
      assert {:error, :stale_provider} = Help.list_for_session(session, binding)
      assert {:ok, []} = Help.list_for_session(session, replacement)
      request = start_request(session)

      assert {:error, :tool_not_permitted} =
               call(session, replacement, request, "Minga.API.content/0")

      assert :ok = Session.stop_turn(session, {Session.session_id(session), request})
      assert :ok = Session.load_session(session, record)
      loaded_binding = Call.call(Session.get_provider(session), {:record_for, self()})
      assert {:ok, []} = Help.list_for_session(session, loaded_binding)
      assert {:error, :stale_provider} = Help.list_for_session(session, replacement)
      request = start_request(session)

      assert {:error, :tool_not_permitted} =
               call(session, loaded_binding, request, "Minga.API.content/0")

      assert :ok = stop_supervised({:provider_help_session, context.suffix})
    end
  end

  test "interactive approval is required under an explicit ask rule and rechecked after a denial",
       context do
    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"minga_help" => :ask})

    {session, binding} = start_provider(context)
    :ok = Session.subscribe(session)
    request = start_request(session)
    query = "Minga.Config.command/3"
    lookup = Task.async(fn -> call(session, binding, request, query) end)
    assert_receive {:agent_event, ^session, {:approval_pending, %Public{target: target}}}

    assert :ok = Session.respond_to_approval(session, target, :approve)
    assert Task.await(lookup) == Lookup.call(%{"query" => query}, :host)

    lookup = Task.async(fn -> call(session, binding, request, query) end)
    assert_receive {:agent_event, ^session, {:approval_pending, %Public{target: target}}}

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"minga_help" => :deny})

    assert :ok = Session.respond_to_approval(session, target, :approve)
    assert {:error, :permission_denied} = Task.await(lookup)
    assert {:ok, []} = Help.list_for_session(session, binding)
    assert {:error, :permission_denied} = call(session, binding, request, query)
  end

  test "an explicit approval without a driver fails and cancellation retires an outstanding lookup",
       context do
    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"minga_help" => :ask})

    {session, binding} = start_provider(context)
    assert {:ok, []} = Help.list_for_session(session, binding)
    request = start_request(session)

    assert {:error, :approval_unavailable} =
             call(session, binding, request, "Minga.API.content/0")

    :ok = Session.subscribe(session)
    lookup = Task.async(fn -> call(session, binding, request, "Minga.API.content/0") end)
    assert_receive {:agent_event, ^session, {:approval_pending, %Public{target: target}}}
    assert :ok = Session.stop_turn(session, {Session.session_id(session), request})
    assert {:error, :stale_invocation} = Task.await(lookup)
    assert {:error, _reason} = Session.respond_to_approval(session, target, :approve)
    assert {:error, :stale_request} = call(session, binding, request, "Minga.API.content/0")
    assert :ok = Session.new_session(session)
    assert_receive {:provider_binding, ^session, new_binding}
    assert new_binding != binding
    assert {:error, :stale_provider} = Help.list_for_session(session, binding)
    assert {:ok, [_help]} = Help.list_for_session(session, new_binding)
  end

  test "an approval policy that rejects every request hides Help when it requires approval",
       context do
    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"minga_help" => :ask})

    {session, binding} =
      start_provider(context, [], tool_approval_policy: {:reject, "No approval channel"})

    assert :ok = Session.subscribe(session)
    assert {:ok, []} = Help.list_for_session(session, binding)
    request = start_request(session)

    assert {:error, :approval_unavailable} =
             call(session, binding, request, "Minga.API.content/0")
  end

  test "blanket all approval lets canonical registered-provider Help read docs and continuations without prompting",
       context do
    assert {:ok, :all} = Options.set(context.options_name, :agent_tool_approval, :all)

    {session, binding} =
      start_provider(context, [], tool_approval_policy: {:reject, "No approval channel"})

    assert :ok = Session.subscribe(session)
    assert {:ok, [descriptor]} = Help.list_for_session(session, binding)
    assert descriptor == Lookup.descriptor()
    request = start_request(session)

    for query <- ["Minga.Config.command/3", "Minga.Config.command/3#example"] do
      assert call(session, binding, request, query) == Lookup.call(%{"query" => query}, :host)
    end

    refute_received {:agent_event, ^session, {:approval_pending, _}}

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"minga_help" => :deny})

    assert {:ok, []} = Help.list_for_session(session, binding)
    assert {:error, :permission_denied} = call(session, binding, request, "Minga.API.content/0")
  end

  test "blanket all approval still prompts for an external provider's own tool named minga_help",
       context do
    assert {:ok, :all} = Options.set(context.options_name, :agent_tool_approval, :all)
    {session, _binding} = start_provider(context)
    assert :ok = Session.subscribe(session)
    request = start_request(session)
    assert is_binary(request)

    send(
      session,
      {:agent_provider_event, request,
       %Event.ToolApproval{
         tool_call_id: "provider-own-help",
         name: "minga_help",
         args: %{"query" => "Minga.API.content/0"},
         reply_to: self()
       }}
    )

    assert_receive {:agent_event, ^session, {:approval_pending, %Public{target: target}}}
    assert target.tool_call_id == "provider-own-help"
    assert :ok = Session.respond_to_approval(session, target, :reject)
    assert_receive {:tool_approval_response, "provider-own-help", :reject}
  end

  test "continuing after a stop binds Help to the resumed request", context do
    {session, binding} = start_provider(context)
    request = start_request(session)
    target = {Session.session_id(session), request}
    assert :ok = Session.stop_turn(session, target)
    assert :ok = Session.continue(session)
    assert_receive {:provider_request, resumed}
    assert resumed != request
    assert {:error, :stale_request} = call(session, binding, request, "Minga.API.content/0")
    assert {:ok, %{"status" => "entry"}} = call(session, binding, resumed, "Minga.API.content/0")
  end

  test "a completed lookup is withheld when Stop closes the gate before Session handles it",
       context do
    {session, binding} = start_provider(context)
    request = start_request(session)
    target = {Session.session_id(session), request}
    owner = self()

    observe_delivery = fn
      state, {:in, {:provider_help_result, _ticket, _worker, {:ok, _answer}}}, _extra ->
        :ok = CancellationGate.cancel_turn(session, target)
        send(owner, :help_completed_before_stop)
        state

      state, _event, _extra ->
        state
    end

    assert :ok = :sys.install(session, {:help_delivery, observe_delivery, nil})
    assert {:error, :stale_request} = call(session, binding, request, "Minga.API.content/0")
    assert_received :help_completed_before_stop
    assert {:error, :stale_request} = call(session, binding, request, "Minga.API.content/0")
    assert :ok = Session.stop_turn(session, target)
  end

  test "the provider receives only permitted facts and a delayed result is withheld after revocation",
       context do
    root = context.project
    folder = {:project, root}
    {session, binding} = start_provider(context, project_root: root, working_folder: folder)
    request = start_request(session)
    registry = :provider_help_editor_command_registry
    start_supervised!({CommandRegistry, name: registry}, id: registry)
    keymap = start_supervised!({Active, name: nil})

    %{editor: editor} =
      EditorCase.start_editor("Disposable buffer sentinel",
        backend: :tui,
        rendering: :disabled,
        project_root: context.project,
        file_path: Path.join(context.project, "review.ex"),
        command_registry: registry,
        keymap_server: keymap
      )

    owner = self()

    callback = fn next ->
      send(owner, :unexpected_command_execution)
      next
    end

    command = %Command{
      name: :review_provider,
      description: "Summarize the approved review",
      execute: callback,
      agent_help: true
    }

    hidden = %Command{
      name: :review_private,
      description: "/private/disposable sentinel buffer",
      execute: callback
    }

    foreign = %Command{
      name: :review_foreign,
      description: "Summarize a separate review",
      execute: callback,
      agent_help: true
    }

    assert :ok = CommandRegistry.register_command(registry, :config, command, {:project, root})
    assert :ok = CommandRegistry.register_command(registry, :config, hidden, :user)

    assert :ok =
             CommandRegistry.register_command(
               registry,
               :config,
               foreign,
               {:project, root <> "/other"}
             )

    assert :ok = Active.bind(keymap, :normal, "SPC h z", :review_provider, command.description)

    id = Session.session_id(session)

    state =
      :sys.replace_state(editor, fn state ->
        entry = Conversation.new(id, UIState.new(), root) |> Conversation.attach(session)
        state = Conversations.open(state, entry)

        state =
          CommandHelp.record_start_origin(state, id, MingaEditor.Help.CommandFacts.capture(state))

        origin = CommandHelp.capture(state, id, provider_opts: [working_folder: folder])
        CommandHelp.bind(state, id, origin)
      end)

    grant = state.conversations[id].command_help_grant
    assert Grant.active?(grant)
    assert {:ok, [descriptor]} = Help.list_for_session(session, binding)
    assert descriptor == Lookup.descriptor()

    assert {:ok, %{"text" => answer}} =
             call(session, binding, request, "Summarize the approved review")

    assert answer =~ "command:review_provider"
    assert answer =~ "Project config"
    assert answer =~ "SPC h z"
    refute answer =~ "review_foreign"
    refute answer =~ root
    assert byte_size(answer) <= 2_048

    assert {:ok, %{"status" => "not_found"}} =
             call(session, binding, request, "command:review_foreign")

    queries = ["command:review_private", "disposable sentinel buffer"]
    present = Enum.map(queries, &call(session, binding, request, &1))
    :ok = CommandRegistry.unregister(registry, :review_private)
    assert present == Enum.map(queries, &call(session, binding, request, &1))
    refute inspect(present) =~ "/private/disposable"

    replace_before_retention = fn
      state,
      {:in, {:provider_help_result, _ticket, _worker, {:ok, %{generation: generation}}}},
      _extra
      when is_reference(generation) ->
        :ok = CommandRegistry.register_command(registry, :config, command, {:project, root})
        send(owner, :registration_replaced_before_retention)
        state

      state, _event, _extra ->
        state
    end

    assert :ok = :sys.install(session, {:replace_command, replace_before_retention, nil})

    assert {:ok, %{"status" => "unavailable", "text" => changed}} =
             call(session, binding, request, "command:review_provider")

    assert_received :registration_replaced_before_retention
    refute changed =~ "Summarize the approved review"
    :ok = :sys.remove(session, :replace_command)

    revoke_before_retention = fn
      state,
      {:in, {:provider_help_result, _ticket, _worker, {:ok, %{generation: generation}}}},
      _extra
      when is_reference(generation) ->
        Grant.revoke(grant)
        send(owner, :help_revoked_before_retention)
        state

      state, _event, _extra ->
        state
    end

    assert :ok = :sys.install(session, {:revoke_help, revoke_before_retention, nil})

    assert {:ok, %{"status" => "unavailable", "text" => stale}} =
             call(session, binding, request, "command:review_provider")

    assert_received :help_revoked_before_retention
    assert stale =~ "could not be verified"
    refute stale =~ "Summarize the approved review"
    refute_received :unexpected_command_execution
  end

  test "re-registering the same provider withdraws the old registration's Help authority",
       context do
    {session, binding} = start_provider(context)
    assert {:ok, [_help]} = Help.list_for_session(session, binding)
    request = start_request(session)

    register_provider(Call.state(session).provider_registry, "help_test")
    assert {:error, :stale_provider} = Help.list_for_session(session, binding)
    assert {:error, :stale_provider} = call(session, binding, request, "Minga.API.content/0")
  end

  test "the configured timeout retires an unanswered Help approval after its driver leaves",
       context do
    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"minga_help" => :ask})

    assert {:ok, 100} = Options.set(context.options_name, :agent_approval_timeout, 100)
    {session, binding} = start_provider(context)
    driver = spawn_link(fn -> receive do: (:close -> :ok) end)
    assert :ok = Session.subscribe(session, driver, role: :driver)
    assert :ok = Session.subscribe(session, self(), role: :viewer)
    request = start_request(session)

    lookup = Task.async(fn -> call(session, binding, request, "Minga.API.content/0") end)
    assert_receive {:agent_event, ^session, {:approval_pending, %Public{target: target}}}
    send(driver, :close)
    assert {:error, :approval_timeout} = Task.await(lookup)
    assert_receive {:agent_event, ^session, {:approval_resolved, ^target, :approval_timeout}}
    assert {:error, :no_pending_approval} = Session.respond_to_approval(session, target, :approve)
  end

  defp call(session, binding, request, query) do
    Help.call_for_session(session, binding, request, "minga_help", %{"query" => query})
  end

  defp start_request(session) do
    assert :ok = Session.send_prompt(session, "Look up installed Help")
    assert_receive {:provider_request, request}
    request
  end

  defp start_provider(context, opts \\ [], session_opts \\ []) do
    registry =
      Module.concat(__MODULE__, "Registry#{context.suffix}#{System.unique_integer([:positive])}")

    start_supervised!({ProviderRegistry, name: registry, events: nil}, id: registry)
    register_provider(registry, "help_test")
    register_provider(registry, "help_other")

    options = [
      provider: RecordingProvider,
      provider_id: "help_test",
      provider_source: :config,
      provider_registry: registry,
      provider_opts: [owner: self(), tool_registry: context.registry] ++ opts,
      artifact_runtime: context.runtime,
      event_log_server: context.journal,
      session_store_dir: context.store_dir,
      options_server: context.options_name,
      persist?: false,
      start_job_owner?: false
    ]

    session =
      start_supervised!({Session, Keyword.merge(options, session_opts)},
        id: {:provider_help_session, context.suffix}
      )

    assert_receive {:provider_binding, ^session, binding}
    assert is_reference(binding)
    {session, binding}
  end

  defp register_provider(registry, id) do
    assert :ok =
             ProviderRegistry.register(registry,
               id: id,
               source: :config,
               module: RecordingProvider,
               display_name: "Help recording provider"
             )
  end
end
