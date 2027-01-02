defmodule MingaEditor.Agent.SlashCommandTest do
  use ExUnit.Case, async: true

  alias Minga.Test.Call
  alias MingaAgent.Memory
  alias MingaAgent.ModelCandidate
  alias MingaAgent.Session
  alias MingaAgent.SessionStore
  alias MingaAgent.TurnUsage
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Agent.UIState
  alias MingaEditor.State, as: EditorState
  alias MingaAgent.RuntimeState
  alias MingaEditor.State.Agent, as: AgentState
  alias Minga.Test.ScopedInputHelpers
  alias MingaEditor.VimState

  @moduletag :tmp_dir

  defmodule NoopProvider do
    @behaviour MingaAgent.Provider

    use GenServer

    @impl MingaAgent.Provider
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl MingaAgent.Provider
    def send_prompt(_pid, _text), do: :ok

    @impl MingaAgent.Provider
    def abort(_pid, _request_id), do: :ok

    @impl MingaAgent.Provider
    def new_session(_pid), do: :ok

    @impl MingaAgent.Provider
    def get_state(_pid), do: {:ok, %{model: nil, is_streaming: false, token_usage: nil}}

    @impl MingaAgent.Provider
    def get_available_models(pid), do: Call.call(pid, :get_available_models)

    @impl MingaAgent.Provider
    def cycle_model(_pid), do: {:error, "Model cycling is unavailable"}

    @impl MingaAgent.Provider
    def set_model(_pid, _model), do: :ok

    @impl GenServer
    def init(opts), do: {:ok, Keyword.get(opts, :candidates, default_candidates())}

    @impl GenServer
    def handle_call(:get_available_models, _from, candidates),
      do: {:reply, {:ok, candidates}, candidates}

    defp default_candidates do
      [
        candidate("claude-sonnet-4", "Claude Sonnet 4", "anthropic"),
        candidate("gpt-4o", "GPT-4o", "openai")
      ]
    end

    defp candidate(model_id, display_name, provider) do
      selection =
        ModelSelectionFixture.selection(
          model_id: model_id,
          display_name: display_name,
          model_provider: provider
        )

      %ModelCandidate{selection: selection, favorite: false, current: false}
    end
  end

  # Stands in for a session whose conversation can only be read here.
  defmodule ReadOnlySession do
    use GenServer

    @line "This conversation can only be read here. Start a new conversation, or restore it in ~/code/api."

    def start_link(_opts), do: GenServer.start_link(__MODULE__, nil)

    @impl GenServer
    def init(nil), do: {:ok, nil}

    @impl GenServer
    def handle_call(request, _from, state)
        when request in [:continue, {:compact, nil, :start}],
        do: {:reply, {:error, {:conversation_read_only, @line}}, state}

    @impl GenServer
    def handle_cast({:compact, _focus, _reply_to}, state), do: {:noreply, state}
  end

  defp start_session(dir, opts \\ []) do
    event_log =
      start_supervised!(
        Supervisor.child_spec(
          {MingaAgent.EventLog,
           name: nil, db_dir: dir, retention_sweep?: false, health_check: :none},
          id: {MingaAgent.EventLog, make_ref()}
        )
      )

    session_opts =
      Keyword.merge(
        [
          provider: NoopProvider,
          provider_opts: [],
          persist?: false,
          hooks_enabled?: false,
          session_store_dir: dir,
          event_log_server: event_log
        ],
        opts
      )

    Minga.Test.SessionCase.start_test_session(session_opts)
  end

  defp start_native_models(dir, models) do
    resolver_opts = ModelSelectionFixture.resolver_opts()
    registry = :"slash_model_routes_#{System.unique_integer([:positive])}"
    start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry})

    models =
      Enum.flat_map(models, fn {id, name} ->
        ModelSelectionFixture.resolver_opts(model_id: id, display_name: name)[:models]
      end)

    session =
      start_session(dir,
        provider: MingaAgent.Providers.Native,
        model: "openai:no-such-model",
        credentials_snapshot_fn: fn ->
          MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil)
        end,
        provider_opts: [
          mcp_enabled?: false,
          model_resolver_opts:
            Keyword.merge(resolver_opts,
              models: models,
              inference_routes: registry,
              apple_availability_fn: fn -> {:error, :unsupported} end
            )
        ]
      )

    assert {:ok, _, _, _} = Session.discover_available_models(session)
    session
  end

  describe "slash_command?/1" do
    test "returns true for slash-prefixed text" do
      assert SlashCommand.slash_command?("/help")
      assert SlashCommand.slash_command?("/clear")
      assert SlashCommand.slash_command?("/")
    end

    test "returns false for non-slash text" do
      refute SlashCommand.slash_command?("hello")
      refute SlashCommand.slash_command?("")
      refute SlashCommand.slash_command?("not /a command")
    end
  end

  describe "sensitive_command?/1" do
    test "detects secret-bearing auth and login completion commands" do
      assert SlashCommand.sensitive_command?("/auth openai sk-test-secret")
      assert SlashCommand.sensitive_command?("/auth openai sk-test-secret extra")
      assert SlashCommand.sensitive_command?("/login --complete ref code")
      assert SlashCommand.sensitive_command?("/login openai --complete ref code")
      assert SlashCommand.sensitive_command?("/login openai --COMPLETE ref code")
      assert SlashCommand.sensitive_command?("/LOGIN --complete ref code")
      assert SlashCommand.sensitive_command?("/login   --complete ref code")
      assert SlashCommand.sensitive_command?("/login --complete")
      refute SlashCommand.sensitive_command?("/auth revoke")
      refute SlashCommand.sensitive_command?("/auth revoke openai")
      assert SlashCommand.sensitive_command?("/auth revoke openai extra-secret")
      assert SlashCommand.sensitive_command?("/auth openai\tpasted-value")
      assert SlashCommand.sensitive_command?("/login --complet ref pasted-value")
      refute SlashCommand.sensitive_command?("/auth openai")
      refute SlashCommand.sensitive_command?("/login --manual")
      refute SlashCommand.sensitive_command?("/help")
    end
  end

  describe "commands/0" do
    test "returns a list of command maps" do
      cmds = SlashCommand.commands()
      assert is_list(cmds)

      assert Enum.all?(cmds, fn cmd ->
               Map.has_key?(cmd, :name) and Map.has_key?(cmd, :description)
             end)
    end

    test "includes canonical core commands only" do
      names = SlashCommand.commands() |> Enum.map(& &1.name)
      assert "clear" in names
      assert "help" in names
      assert "stop" in names
      assert "thinking" in names
      assert "model" in names
      assert "trust" in names
      assert "plan" in names
      assert "exec" in names
      assert "resume" in names
      assert "memory" in names
      refute "new" in names
      refute "abort" in names
      refute "remember" in names
      refute "forget" in names
    end
  end

  describe "/context" do
    @usage %{
      tokens: 62_400,
      reported_tokens: 58_000,
      estimated_tokens: 4_400,
      reported?: true,
      messages: 12,
      estimated_messages: 2,
      context_window: 200_000,
      reserve_tokens: 16_384,
      auto_compaction?: true,
      compacts_above: 183_616
    }

    test "is a listed command" do
      assert "context" in Enum.map(SlashCommand.commands(), & &1.name)
    end

    test "breaks the total into reported and estimated tokens and names the compaction threshold" do
      assert SlashCommand.context_report(@usage) ==
               Enum.join(
                 [
                   "Context: 62,400 of 200,000 tokens (31%).",
                   "58,000 reported by the provider for the last response, plus 4,400 estimated for 2 newer messages.",
                   "Compacts automatically above 183,616 tokens (16,384 reserved for the response)."
                 ],
                 "\n"
               )
    end

    test "says when every token is estimated" do
      report =
        SlashCommand.context_report(%{
          @usage
          | reported?: false,
            reported_tokens: 0,
            estimated_tokens: 62_400
        })

      assert report =~ "All 62,400 are estimated (characters / 4) across 12 messages"
    end

    test "keeps an unknown model limit unknown" do
      report =
        SlashCommand.context_report(%{@usage | context_window: nil, compacts_above: nil})

      assert report =~ "This model's context limit is unknown"
      refute report =~ "Compacts automatically"
    end
  end

  describe "completions/1" do
    test "returns all commands for empty prefix" do
      all = SlashCommand.completions("")
      assert Enum.count(all) == Enum.count(SlashCommand.commands())
    end

    test "filters by prefix" do
      matches = SlashCommand.completions("/cl")
      names = Enum.map(matches, & &1.name)
      assert "clear" in names
      refute "help" in names
    end

    test "handles prefix with leading slash" do
      matches = SlashCommand.completions("/he")
      names = Enum.map(matches, & &1.name)
      assert "help" in names
    end

    test "returns empty list for no match" do
      assert SlashCommand.completions("/zzz") == []
    end
  end

  describe "known_command?/1 and unknown_command_message/1" do
    test "recognizes built-in and skill commands" do
      assert SlashCommand.known_command?("/model")
      assert SlashCommand.known_command?("/skill:plan")
      assert SlashCommand.known_command?("/skill:off:plan")
      refute SlashCommand.known_command?("/modle")
    end

    test "names the unknown command and suggests nothing, even for a near miss" do
      assert SlashCommand.unknown_command_message("/modle") == "Unknown command: /modle"
      assert SlashCommand.unknown_command_message("/mo") == "Unknown command: /mo"
      assert SlashCommand.unknown_command_message("/zzzz") == "Unknown command: /zzzz"
    end
  end

  describe "completion_candidates/2" do
    test "returns slash command candidates before an argument" do
      labels = SlashCommand.completion_candidates(mock_state(), "mo") |> Enum.map(& &1.label)
      assert "model" in labels
      refute "help" in labels
    end

    test "lists every command once, grouped by purpose, each with one line and no slash" do
      candidates = SlashCommand.completion_candidates(mock_state(), "")
      groups = candidates |> Enum.map(& &1.group) |> Enum.dedup()

      # Each group's commands sit together, so each group has one heading.
      assert groups == Enum.uniq(groups)
      assert Enum.take(groups, 4) == ["Conversation", "Agent", "Project", "Account"]

      for candidate <- candidates do
        refute candidate.label =~ "/"
        refute candidate.description =~ "/"
        refute candidate.description =~ "\n"
      end

      assert %{group: "Agent", description: "Change model and provider"} =
               Enum.find(candidates, &(&1.label == "model"))
    end

    test "marks the typed letters, which are each command's first ones" do
      candidates = SlashCommand.completion_candidates(mock_state(), "mo")
      assert [%{label: "model", matches: [0, 1]}] = candidates
      assert Enum.all?(SlashCommand.completion_candidates(mock_state(), ""), &(&1.matches == []))
    end

    test "after /thinking and a space, lists the levels the shown model supports and marks the current one" do
      state =
        update_in(mock_state().workspace.agent_ui.panel, fn panel ->
          %{panel | thinking_options: ["off", "low", "high"], thinking_level: "low"}
        end)

      assert [
               %{label: "off", insert: "thinking off", tag: ""},
               %{label: "low", insert: "thinking low", tag: "current"},
               %{label: "high", insert: "thinking high", tag: ""}
             ] = SlashCommand.completion_candidates(state, "thinking ")

      assert [%{label: "high", description: "High reasoning effort", matches: [0]}] =
               SlashCommand.completion_candidates(state, "thinking h")
    end

    test "the thinking levels sit under a heading naming the model and its provider" do
      state =
        update_in(mock_state().workspace.agent_ui.panel, fn panel ->
          %{
            panel
            | thinking_options: ["low"],
              thinking_level: "low",
              model_name: "Claude Sonnet 5",
              provider_label: "Anthropic"
          }
        end)

      assert [%{group: "Thinking · Claude Sonnet 5 on Anthropic"}] =
               SlashCommand.completion_candidates(state, "thinking ")

      state = update_in(state.workspace.agent_ui.panel, &%{&1 | provider_label: nil})

      assert [%{group: "Thinking · Claude Sonnet 5"}] =
               SlashCommand.completion_candidates(state, "thinking ")
    end

    test "a model with no thinking levels lists none" do
      assert SlashCommand.completion_candidates(mock_state(), "thinking ") == []
    end

    test "skill_argument_input?/1 recognizes /skill: completion queries" do
      assert SlashCommand.skill_argument_input?("skill:")
      assert SlashCommand.skill_argument_input?("skill:minga-t")
      refute SlashCommand.skill_argument_input?("skill")
      refute SlashCommand.skill_argument_input?("skills")
      refute SlashCommand.skill_argument_input?("model skill:")
    end

    test "skill_completion_candidates/2 filters, ranks prefixes first, highlights matches, and tags sources" do
      skills = [
        %{name: "my-ticket-helper", description: "Helper\nwith newline", source: :global},
        %{name: "minga-ticket-runner", description: "Run one ticket", source: :project},
        %{name: "minga-ux", description: "UX review", source: :extension}
      ]

      assert [
               %{
                 label: "minga-ticket-runner",
                 insert: "skill:minga-ticket-runner",
                 tag: "project",
                 group: "Skills",
                 matches: []
               },
               %{
                 label: "minga-ux",
                 insert: "skill:minga-ux",
                 tag: "extension",
                 group: "Skills",
                 matches: []
               },
               %{
                 label: "my-ticket-helper",
                 insert: "skill:my-ticket-helper",
                 description: "Helper with newline",
                 tag: "personal",
                 group: "Skills",
                 matches: []
               }
             ] = SlashCommand.skill_completion_candidates("skill:", skills)

      assert [
               %{label: "minga-ticket-runner", matches: [0, 1, 2, 3, 4, 5, 6]}
             ] = SlashCommand.skill_completion_candidates("skill:minga-t", skills)

      assert [
               %{label: "minga-ticket-runner", matches: [6, 7, 8, 9, 10, 11]},
               %{label: "my-ticket-helper", matches: [3, 4, 5, 6, 7, 8]}
             ] = SlashCommand.skill_completion_candidates("skill:ticket", skills)
    end

    test "completion_candidates/2 returns cached skills for the active session without blocking",
         %{tmp_dir: dir} do
      session = start_session(dir)
      state = mock_state(session: session)
      assert SlashCommand.completion_candidates(state, "skill:") == []

      skills = [%{name: "minga-ticket-runner", description: "Run one ticket", source: :project}]

      cached_state =
        put_in(state.workspace.agent_ui.panel.mention_completion, %{
          skill_session: session,
          skill_lookup: {:ready, session, skills}
        })

      assert [%{label: "minga-ticket-runner", insert: "skill:minga-ticket-runner"}] =
               SlashCommand.completion_candidates(cached_state, "skill:minga-t")

      other_session_state =
        put_in(state.workspace.agent_ui.panel.mention_completion, %{
          skill_session: self(),
          skill_lookup: {:ready, self(), skills}
        })

      assert SlashCommand.completion_candidates(other_session_state, "skill:") == []
    end

    test "returns exact model route candidates after model and a space", %{tmp_dir: dir} do
      session = start_native_models(dir, [{"gpt-4o", "GPT-4o"}])
      assert {:ok, [candidate], _, _} = Session.cached_available_models(session)

      assert [completion] =
               SlashCommand.completion_candidates(mock_state(session: session), "model gpt")

      id = MingaAgent.ModelSelection.id(candidate.selection)
      assert completion.label == "GPT-4o"
      assert completion.group == "OpenAI API"
      assert completion.insert == "model #{id}"
      assert completion.matches == [0, 1, 2]
      refute completion.description =~ "openai:env"
      refute completion.description =~ "tools"
      assert completion.description == "" or completion.description =~ "context"
    end

    test "formats thinking tags for multi-level, single-level, and non-thinking models", %{
      tmp_dir: dir
    } do
      alias MingaAgent.ModelCandidate
      alias MingaAgent.Test.ModelSelectionFixture

      multi =
        ModelSelectionFixture.selection(
          model_id: "sonnet",
          display_name: "Sonnet",
          model_provider: "anthropic",
          request_provider: :anthropic
        )

      fixed =
        put_in(
          ModelSelectionFixture.selection(
            model_id: "fixed",
            display_name: "Fixed",
            model_provider: "openai"
          ).policy.reasoning,
          %MingaAgent.ModelSelection.Policy.Reasoning{effort: "medium", options: ["medium"]}
        )

      none =
        put_in(
          ModelSelectionFixture.selection(
            model_id: "plain",
            display_name: "Plain",
            model_provider: "openai"
          ).policy.reasoning,
          %MingaAgent.ModelSelection.Policy.Reasoning{effort: nil, options: []}
        )

      entries =
        SlashCommand.model_entries([
          %ModelCandidate{selection: multi, favorite: false, current: false},
          %ModelCandidate{selection: fixed, favorite: false, current: false},
          %ModelCandidate{selection: none, favorite: false, current: false}
        ])

      session = start_native_models(dir, [{"gpt-4o", "GPT-4o"}])

      assert [c_multi, c_fixed, c_none] =
               SlashCommand.model_completion_candidates("model ", entries, session)

      assert c_multi.tag =~ "›"
      assert c_fixed.tag == "Medium"
      assert c_none.tag == ""
    end

    test "marks current models in the trailing tag across multi-level, fixed-level, and plain models",
         %{tmp_dir: dir} do
      alias MingaAgent.ModelCandidate
      alias MingaAgent.ModelSelection.Policy.Reasoning
      alias MingaAgent.Test.ModelSelectionFixture

      multi =
        ModelSelectionFixture.selection(
          model_id: "sonnet",
          display_name: "Sonnet",
          model_provider: "anthropic",
          request_provider: :anthropic
        )

      fixed =
        put_in(
          ModelSelectionFixture.selection(
            model_id: "fixed",
            display_name: "Fixed",
            model_provider: "openai"
          ).policy.reasoning,
          %Reasoning{effort: "medium", options: ["medium"]}
        )

      none =
        put_in(
          ModelSelectionFixture.selection(
            model_id: "plain",
            display_name: "Plain",
            model_provider: "openai"
          ).policy.reasoning,
          %Reasoning{effort: nil, options: []}
        )

      entries =
        SlashCommand.model_entries([
          %ModelCandidate{selection: multi, favorite: false, current: true},
          %ModelCandidate{selection: fixed, favorite: false, current: true},
          %ModelCandidate{selection: none, favorite: false, current: true}
        ])

      session = start_native_models(dir, [{"gpt-4o", "GPT-4o"}])

      assert [c_multi, c_fixed, c_none] =
               SlashCommand.model_completion_candidates("model ", entries, session)

      assert c_multi.tag ==
               "current · #{MingaEditor.Agent.ModelChoices.level_label(multi.policy.reasoning.effort)} ›"

      assert c_fixed.tag == "current · Medium"
      assert c_none.tag == "current"
    end

    test "gathers interleaved provider rows contiguously in first-seen order", %{tmp_dir: dir} do
      alias MingaAgent.ModelCandidate
      alias MingaAgent.Test.ModelSelectionFixture

      anthropic_current =
        ModelSelectionFixture.selection(
          model_id: "claude-sonnet",
          display_name: "Anthropic Current",
          model_provider: "anthropic",
          request_provider: :anthropic
        )

      openai_favorite =
        ModelSelectionFixture.selection(
          model_id: "gpt-4o",
          display_name: "OpenAI Favorite",
          model_provider: "openai",
          request_provider: :openai
        )

      anthropic_sibling =
        ModelSelectionFixture.selection(
          model_id: "claude-opus",
          display_name: "Anthropic Sibling",
          model_provider: "anthropic",
          request_provider: :anthropic
        )

      codex_model =
        ModelSelectionFixture.selection(
          model_id: "o3",
          display_name: "Codex Model",
          model_provider: "openai",
          request_provider: :openai_codex
        )

      entries =
        SlashCommand.model_entries([
          %ModelCandidate{selection: anthropic_current, favorite: false, current: true},
          %ModelCandidate{selection: openai_favorite, favorite: true, current: false},
          %ModelCandidate{selection: anthropic_sibling, favorite: false, current: false},
          %ModelCandidate{selection: codex_model, favorite: false, current: false}
        ])

      session = start_native_models(dir, [{"gpt-4o", "GPT-4o"}])

      rows = SlashCommand.model_completion_candidates("model ", entries, session)

      assert Enum.map(rows, &{&1.group, &1.label}) == [
               {"Anthropic API", "Anthropic Current"},
               {"Anthropic API", "Anthropic Sibling"},
               {"OpenAI API", "OpenAI Favorite"},
               {"ChatGPT", "Codex Model"}
             ]

      assert hd(rows).tag =~ "current · "
    end

    test "remembered_levels prefers queued_model_selection thinking effort over panel thinking_level" do
      alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
      alias MingaAgent.Test.ModelSelectionFixture

      queued =
        put_in(
          ModelSelectionFixture.selection(
            model_id: "gpt-4o",
            display_name: "GPT-4o",
            model_provider: "openai"
          ).policy.reasoning.effort,
          "xhigh"
        )

      state = mock_state()
      panel = %{state.workspace.agent_ui.panel | thinking_level: "low"}

      connection = %ConnectionSnapshot{
        target: ConnectionTarget.new(self(), "fixture-agent", nil, make_ref()),
        credential_readiness: :configured,
        provider_phase: :running,
        model_selection: nil,
        queued_model_selection: queued,
        operation: :idle,
        problem: nil
      }

      ui = %{state.workspace.agent_ui | panel: panel, connection: connection}
      state = put_in(state.workspace.agent_ui, ui)

      assert SlashCommand.remembered_levels(state).in_use == "xhigh"
    end

    test "remembered_levels reads default and overrides from state.interaction.options_server" do
      events = Module.concat(__MODULE__, "RememberedEvents#{System.unique_integer([:positive])}")
      start_supervised!({Registry, keys: :duplicate, name: events}, id: events)
      options = start_supervised!({Minga.Config.Options, name: nil, events_registry: events})
      {:ok, "high"} = Minga.Config.Options.set(options, :agent_thinking_level, "high")

      {:ok, _} =
        Minga.Config.Options.set(options, :agent_thinking_level_model_overrides, %{
          "openai/gpt-4o" => "low"
        })

      state = mock_state()
      state = %{state | interaction: %{state.interaction | options_server: options}}

      assert %{
               default: "high",
               overrides: %{"openai/gpt-4o" => "low"}
             } = SlashCommand.remembered_levels(state)
    end

    test "renders every exact route when many are available", %{tmp_dir: dir} do
      candidates =
        Enum.map(1..25, fn index ->
          model_id =
            index
            |> Integer.to_string()
            |> String.pad_leading(2, "0")
            |> then(&"zz-#{&1}")

          {model_id, model_id}
        end)

      session = start_native_models(dir, candidates)
      assert {:ok, models, _, _} = Session.cached_available_models(session)

      assert Enum.sort(Enum.map(models, & &1.selection.route.model_id)) ==
               Enum.sort(Enum.map(candidates, &elem(&1, 0)))

      inserts =
        SlashCommand.completion_candidates(mock_state(session: session), "model zz")
        |> Enum.map(& &1.insert)

      expected = Enum.map(models, &"model #{MingaAgent.ModelSelection.id(&1.selection)}")
      assert MapSet.new(inserts) == MapSet.new(expected)
    end

    test "an unsupported Session does not block argument completion", %{tmp_dir: dir} do
      session = start_session(dir)
      :sys.suspend(session)

      try do
        task =
          Task.async(fn ->
            SlashCommand.completion_candidates(mock_state(session: session), "model gpt")
          end)

        assert Task.await(task, wait_timeout()) == []
      after
        :sys.resume(session)
      end
    end
  end

  describe "execute/2" do
    # A session that refuses one call with `reason`, the way MingaAgent.Session answers a refused request.
    defp refusing_session(request, reason) do
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, ^request} -> GenServer.reply(from, {:error, reason})
        end
      end)
    end

    defp mock_state(opts \\ []) do
      session = Keyword.get(opts, :session)

      %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: nil},
        interaction:
          MingaEditor.State.Interaction.new(consent_store: Keyword.get(opts, :consent_store)),
        workspace: %MingaEditor.Session.State{editing: VimState.new(), agent_ui: UIState.new()}
      }
      |> ScopedInputHelpers.mount_conversation(session, Keyword.get(opts, :id, "fixture-agent"))
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_state(%AgentState{
        runtime: %RuntimeState{status: :idle},
        error: nil,
        spinner_timer: nil
      })
    end

    test "returns error for non-slash input" do
      assert {:error, "Not a slash command"} = SlashCommand.execute(mock_state(), "hello")
    end

    test "returns error for unknown command" do
      assert {:error, "Unknown command: /foobar"} = SlashCommand.execute(mock_state(), "/foobar")
    end

    test "/help returns ok and sets status message" do
      {:ok, state} = SlashCommand.execute(mock_state(), "/help")
      assert state.shell_runtime.state.notice.message == "Commands listed in chat"
    end

    test "/help keeps each command's usage, which the completion list leaves out" do
      {:ok, session} = Minga.Test.StubServer.start_link(notify: self())
      {:ok, _state} = SlashCommand.execute(mock_state(session: session), "/help")

      assert_receive {:stub_system_message, help, _level}
      assert help =~ "/thinking — Set the thinking level: /thinking <level>"
      assert help =~ "/clear — Start a fresh session\n"
    end

    for {reason, words} <- [
          {{:conversation_persistence_failed, :invalid_continuation_boundaries},
           "Could not continue: the conversation could not be saved (invalid continuation boundaries)"},
          {{:unexpected, 1}, "Could not continue: {:unexpected, 1}"}
        ] do
      test "/continue refused with #{inspect(reason)} reports words, never the raw term" do
        session = refusing_session(:continue, unquote(Macro.escape(reason)))

        assert {:error, unquote(words)} =
                 SlashCommand.execute(mock_state(session: session), "/continue")
      end
    end

    test "/switch refused while a turn runs reports words, never the raw term" do
      session =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:branch_leaving, {:branch, 1}}} ->
              GenServer.reply(from, {:ok, 0})
          end

          receive do
            {:"$gen_call", from, {:switch_branch, 1, []}} ->
              GenServer.reply(from, {:error, :request_active})
          end
        end)

      assert {:error, "Could not switch: request active"} =
               SlashCommand.execute(mock_state(session: session), "/switch 1")
    end

    test "/switch offers to summarize the branch it leaves, and the choice moves with it" do
      parent = self()

      session =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:branch_leaving, {:branch, 2}}} ->
              GenServer.reply(from, {:ok, 3})
          end

          receive do
            {:"$gen_call", from, request} ->
              send(parent, {:moved, request})
              GenServer.reply(from, {:ok, :started})
          end
        end)

      assert {:ok, state} = SlashCommand.execute(mock_state(session: session), "/switch 2")
      assert {:picker, %{picker_ui: picker_ui}} = state.shell_runtime.state.modal
      assert picker_ui.source == MingaEditor.UI.Picker.BranchSummarySource

      context = MingaEditor.UI.Picker.Context.from_editor_state(state)

      assert [summarize, skip] = MingaEditor.UI.Picker.BranchSummarySource.candidates(context)
      assert summarize.label == "Summarize and switch to branch 2"
      assert skip.label == "Switch to branch 2 without a summary"

      MingaEditor.UI.Picker.BranchSummarySource.on_select(summarize, state)
      assert_received {:moved, {:switch_branch, 2, [summarize: true]}}
    end

    test "/branch with text after the turn summarizes with that focus without asking" do
      parent = self()

      session =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:branch_leaving, _target}} -> GenServer.reply(from, {:ok, 4})
          end

          receive do
            {:"$gen_call", from, request} ->
              send(parent, {:moved, request})
              GenServer.reply(from, {:ok, :started})
          end
        end)

      assert {:ok, _state} =
               SlashCommand.execute(mock_state(session: session), "/branch 3 the parser work")

      assert_received {:moved,
                       {:branch_at, 3, [summarize: true, instructions: "the parser work"]}}
    end

    test "/stop aborts agent (no-op without session)" do
      {:ok, _state} = SlashCommand.execute(mock_state(), "/stop")
    end

    test "/clear without session starts a new session" do
      {:ok, _state} = SlashCommand.execute(mock_state(), "/clear")
    end

    test "removed aliases return unknown command errors" do
      assert {:error, "Unknown command: /abort"} = SlashCommand.execute(mock_state(), "/abort")
      assert {:error, "Unknown command: /new"} = SlashCommand.execute(mock_state(), "/new")
      assert {:error, "Unknown command: /?"} = SlashCommand.execute(mock_state(), "/?")
    end

    test "/thinking without args cycles level (no session = status msg)" do
      {:ok, state} = SlashCommand.execute(mock_state(), "/thinking")
      assert state.shell_runtime.state.notice.message != nil
    end

    test "/thinking with arg sets level (no session = status msg)" do
      {:ok, state} = SlashCommand.execute(mock_state(), "/thinking high")
      assert state.shell_runtime.state.notice.message == "No agent session"
    end

    test "/model without a name loads choices from the owning connection", %{tmp_dir: dir} do
      session = start_session(dir)
      connection = Session.editor_snapshot(session).connection
      state = mock_state(session: session, id: connection.target.session_id)
      ui = UIState.project_connection(state.workspace.agent_ui, connection)
      state = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)

      assert {:ok, opened} = SlashCommand.execute(state, "/model")
      context = MingaEditor.UI.Picker.Context.from_editor_state(opened)
      assert {:ok, items, _meta} = MingaEditor.UI.Picker.AgentModelSource.async_fetch(context)

      assert Enum.any?(items, fn item ->
               match?({:model, %{route: %{model_id: "gpt-4o"}}}, item.meta.intent)
             end)
    end

    test "/model with a name preserves the UI when no session can validate it" do
      state = mock_state()
      prior_model = state.workspace.agent_ui.panel.model_name
      {:ok, state} = SlashCommand.execute(state, "/model gpt-4o")

      assert state.workspace.agent_ui.panel.model_name == prior_model
      assert state.shell_runtime.state.notice.message =~ "No agent session"
    end

    test "command parsing is case-insensitive" do
      {:ok, state} = SlashCommand.execute(mock_state(), "/HELP")
      assert state.shell_runtime.state.notice.message == "Commands listed in chat"
    end

    test "command parsing trims whitespace" do
      {:ok, state} = SlashCommand.execute(mock_state(), "/help  ")
      assert state.shell_runtime.state.notice.message == "Commands listed in chat"
    end

    test "/resume opens the persisted agent session picker", %{tmp_dir: dir} do
      SessionStore.save(
        %{
          id: "resume-target",
          timestamp: "2026-01-01T00:00:00Z",
          last_message_at: "2026-01-01T00:00:00Z",
          title: "Resume target",
          model_name: "test-model",
          provider_name: "native",
          messages: [{:user, "Resume target"}],
          continuation: MingaAgent.Session.Continuation.new(),
          usage: %TurnUsage{}
        },
        dir
      )

      session = start_session(dir)
      {:ok, state} = SlashCommand.execute(mock_state(session: session), "/resume", dir)

      sidebar = MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.state(state)
      assert sidebar.visible?
      assert sidebar.focused?
      assert sidebar.config_dir == dir
    end

    test "/sessions opens the same Sessions sidebar", %{tmp_dir: dir} do
      session = start_session(dir)
      id = Session.session_id(session)
      {:ok, state} = SlashCommand.execute(mock_state(session: session, id: id), "/sessions")

      sidebar = MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.state(state)
      assert sidebar.visible?
      assert sidebar.focused?
    end

    test "/rename opens the shared AgentSessionRename prompt when given no title", %{tmp_dir: dir} do
      session = start_session(dir, persist?: true, session_store_dir: dir)
      id = Session.session_id(session)
      assert :ok = Session.send_prompt(session, "seed conversation")
      :sys.get_state(session, :infinity)
      snapshot = Session.editor_snapshot(session)

      base =
        mock_state(session: session, id: id)
        |> then(fn st ->
          ui = %{st.workspace.agent_ui | connection: snapshot.connection}
          %{st | workspace: %{st.workspace | agent_ui: ui}}
        end)

      {:ok, state} = SlashCommand.execute(base, "/rename")

      assert {:prompt,
              %MingaEditor.State.ModalOverlay.Prompt{
                prompt_ui: %{handler: MingaEditor.UI.Prompt.AgentSessionRename}
              }} = state.shell_runtime.state.modal
    end

    test "/rename <title> renames the active saved conversation via SessionOrganization", %{
      tmp_dir: dir
    } do
      session = start_session(dir, persist?: true, session_store_dir: dir)
      id = Session.session_id(session)
      assert :ok = Session.send_prompt(session, "seed conversation")
      :sys.get_state(session, :infinity)
      snapshot = Session.editor_snapshot(session)

      base =
        mock_state(session: session, id: id)
        |> then(fn st ->
          ui = %{st.workspace.agent_ui | connection: snapshot.connection}
          %{st | workspace: %{st.workspace | agent_ui: ui}}
        end)

      {:ok, _state} = SlashCommand.execute(base, "/rename Release prep")

      assert_receive {:agent_session_organization_result, _origin, {:rename, "Release prep"},
                      {:ok, "Release prep"}}

      assert Session.metadata(session).title == "Release prep"
    end

    test "/rename <title> refuses cleanly outside a saved local session" do
      {:ok, state} = SlashCommand.execute(mock_state(session: nil), "/rename Anything")

      assert state.shell_runtime.state.notice.message ==
               "Open a saved local agent to rename it."
    end

    test "/auth publishes hosted credential status synchronously", %{tmp_dir: dir} do
      session = start_session(dir)
      snapshot = MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil)

      state = SlashCommand.auth_status(mock_state(session: session), snapshot: snapshot)

      assert state.shell_runtime.state.notice.message == "API key status:"

      assert Enum.any?(Session.messages(session), fn
               {:system, message, :info} ->
                 message =~ "API key status" and message =~ "Openai (env)"

               _other ->
                 false
             end)
    end

    test "/plan enters plan mode for the active session", %{tmp_dir: dir} do
      session = start_session(dir)
      {:ok, state} = SlashCommand.execute(mock_state(session: session), "/plan")

      assert Session.status(session) == :plan
      assert state.shell_runtime.state.notice.message == "Plan mode enabled"

      assert MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state).runtime.status ==
               :plan

      assert Enum.any?(Session.messages(session), fn
               {:system, text, :info} -> text =~ "Plan mode" and text =~ "/exec"
               _ -> false
             end)
    end

    test "/exec leaves plan mode for the active session", %{tmp_dir: dir} do
      session = start_session(dir)
      :ok = Session.enter_plan(session)
      {:ok, state} = SlashCommand.execute(mock_state(session: session), "/exec")

      assert Session.status(session) == :idle
      assert state.shell_runtime.state.notice.message == "Execution mode enabled"

      assert MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state).runtime.status ==
               :idle

      assert Enum.any?(Session.messages(session), fn
               {:system, text, :info} -> text =~ "Execution mode" and text =~ "/plan"
               _ -> false
             end)
    end

    test "/skill:plan is rewritten to enter real plan mode", %{tmp_dir: dir} do
      session = start_session(dir)
      {:ok, _state} = SlashCommand.execute(mock_state(session: session), "/skill:plan")
      assert Session.status(session) == :plan
    end

    test "/skill:off:plan leaves plan mode", %{tmp_dir: dir} do
      session = start_session(dir)
      :ok = Session.enter_plan(session)
      {:ok, _state} = SlashCommand.execute(mock_state(session: session), "/skill:off:plan")
      assert Session.status(session) == :idle
    end

    test "/skills uses the conversation project_root and survives a stopped session", %{
      tmp_dir: dir
    } do
      skill_dir = Path.join(dir, ".agents/skills/standalone-skill")
      File.mkdir_p!(skill_dir)

      File.write!(Path.join(skill_dir, "SKILL.md"), """
      ---
      name: standalone-skill
      description: Skill from standalone folder
      ---

      Instructions.
      """)

      store = Path.join(dir, "trusted-projects.json")

      {:ok, _canon, _digest} =
        Minga.Project.Consent.trust!(dir, store_path: store, broadcast?: false)

      session = start_session(dir, consent_store: store)
      id = "skills-root-#{System.unique_integer([:positive])}"
      state = mock_state(session: session, id: id, consent_store: store)

      state =
        MingaEditor.State.Conversations.update(
          state,
          id,
          &MingaEditor.State.Conversation.in_project(&1, dir)
        )

      assert {:ok, listed_state} = SlashCommand.execute(state, "/skills")
      assert listed_state.shell_runtime.state.notice.message == "Available skills (1):"

      assert Enum.any?(Session.messages(session), fn
               {:system, text, :info} -> text =~ "/skill:standalone-skill"
               _ -> false
             end)

      GenServer.stop(session)

      assert {:ok, after_stop_state} = SlashCommand.execute(state, "/skills")
      assert after_stop_state.shell_runtime.state.notice.message == "Available skills (1):"
    end

    test "/skills queries a remote session off the editor process instead of using the desktop project_root",
         %{tmp_dir: dir} do
      desktop_dir = Path.join(dir, "desktop")
      remote_dir = Path.join(dir, "remote")

      File.mkdir_p!(Path.join(desktop_dir, ".agents/skills/desktop-only"))

      File.write!(Path.join(desktop_dir, ".agents/skills/desktop-only/SKILL.md"), """
      ---
      name: desktop-only
      description: Desktop skill
      ---

      Desktop instructions.
      """)

      File.mkdir_p!(Path.join(remote_dir, ".agents/skills/remote-only"))

      File.write!(Path.join(remote_dir, ".agents/skills/remote-only/SKILL.md"), """
      ---
      name: remote-only
      description: Remote skill
      ---

      Remote instructions.
      """)

      store = Path.join(dir, "trusted-projects.json")

      {:ok, _canon, _digest} =
        Minga.Project.Consent.trust!(remote_dir, store_path: store, broadcast?: false)

      session =
        start_session(remote_dir,
          provider: MingaAgent.Providers.Native,
          provider_opts: [project_root: remote_dir, consent_store: store],
          working_folder: {:folder, remote_dir}
        )

      id = "remote-skills-#{System.unique_integer([:positive])}"
      remote = MingaEditor.State.Conversation.RemoteSession.new("remote", id, :connected)

      state =
        mock_state(session: session, id: id)
        |> MingaEditor.State.Conversations.update(id, fn conv ->
          conv
          |> MingaEditor.State.Conversation.in_project(desktop_dir)
          |> MingaEditor.State.Conversation.set_remote_session(remote)
        end)

      assert {:ok, ^state} = SlashCommand.execute(state, "/skills")
      assert_receive {:remote_skills_report, ^id, ^session, result} = payload

      {:noreply, reported_state} = MingaEditor.handle_info(payload, state)
      assert {:ok, skills, _active} = result
      assert Enum.any?(skills, &(&1.name == "remote-only"))
      refute Enum.any?(skills, &(&1.name == "desktop-only"))
      assert reported_state.shell_runtime.state.notice.message == "Available skills (1):"

      assert Enum.any?(Session.messages(session), fn
               {:system, text, :info} ->
                 text =~ "/skill:remote-only" and not (text =~ "/skill:desktop-only")

               _ ->
                 false
             end)

      # Stale report for another session pid is ignored without overwriting notice.
      {:noreply, ignored_state} =
        MingaEditor.handle_info(
          {:remote_skills_report, id, self(), {:error, :unavailable}},
          reported_state
        )

      assert ignored_state.shell_runtime.state.notice.message == "Available skills (1):"

      GenServer.stop(session)

      assert {:ok, ^state} = SlashCommand.execute(state, "/skills")
      assert_receive {:remote_skills_report, ^id, ^session, {:error, :unavailable}} = err
      {:noreply, unavailable_state} = MingaEditor.handle_info(err, state)

      assert unavailable_state.shell_runtime.state.notice.message ==
               "Remote skills list is unavailable."
    end

    test "/trust list summarizes trusted tools", %{tmp_dir: dir} do
      session = start_session(dir)
      :ok = Session.set_tool_trust(session, "shell", :session)
      :ok = Session.set_tool_trust(session, "write_file", :turn)

      {:ok, state} = SlashCommand.execute(mock_state(session: session), "/trust list")

      assert state.shell_runtime.state.notice.message =~ "Trusted:"
      messages = Session.messages(session)
      assert Enum.any?(messages, &match?({:system, "Trusted:" <> _, :info}, &1))
    end

    test "/trust lists command rules by what they trust and revokes one by its number", %{
      tmp_dir: dir
    } do
      session = start_session(dir)

      rule =
        MingaAgent.ShellRules.Rule.new(
          ["gh", "pr", "view"],
          %MingaAgent.Tools.SandboxPolicy.Access{network: true}
        )

      :ok = Session.set_tool_trust(session, MingaAgent.ShellRules.Rule.to_key(rule), :session)
      :ok = Session.set_tool_trust(session, "write_file", :turn)

      {:ok, _state} = SlashCommand.execute(mock_state(session: session), "/trust list")

      assert [listing] =
               for(
                 {:system, "Trusted:" <> _ = text, :info} <- Session.messages(session),
                 do: text
               )

      assert listing =~ "1. commands like `gh pr view` with network (session)"
      assert listing =~ "2. write_file (turn)"

      {:ok, _state} = SlashCommand.execute(mock_state(session: session), "/trust revoke 1")
      assert Session.list_tool_trust(session) == %{"write_file" => :turn}

      assert {:error, "No trust entry 5. /trust list shows the numbers."} =
               SlashCommand.execute(mock_state(session: session), "/trust revoke 5")
    end

    test "/trust list ignores project-local rules in a scratch workspace", %{tmp_dir: dir} do
      scratch_dir = Path.join(dir, "scratch")
      File.mkdir_p!(scratch_dir)
      File.chmod!(scratch_dir, 0o700)

      rule =
        MingaAgent.ShellRules.Rule.new(
          ["echo"],
          %MingaAgent.Tools.SandboxPolicy.Access{network: true}
        )

      rules_path = MingaAgent.ProjectRules.path(scratch_dir)
      File.mkdir_p!(Path.dirname(rules_path))
      File.chmod!(Path.dirname(rules_path), 0o700)
      File.write!(rules_path, MingaAgent.ProjectRules.encode([rule]))
      File.chmod!(rules_path, 0o600)
      store = Path.join(dir, "trusted-projects.json")

      {:ok, _canon, _digest} =
        Minga.Project.Consent.trust!(scratch_dir, store_path: store, broadcast?: false)

      assert {:ok, [^rule]} = MingaAgent.ProjectRules.load(scratch_dir, store_path: store)

      scratch_session =
        start_session(dir,
          consent_store: store,
          provider: Minga.Test.ScriptedProvider,
          provider_opts: [
            owner: self(),
            working_folder: {:scratch, scratch_dir},
            consent_store: store
          ]
        )

      assert Session.working_folder(scratch_session) == {:scratch, scratch_dir}
      assert Session.source_project_root(scratch_session) == scratch_dir
      :ok = Session.set_tool_trust(scratch_session, "write_file", :turn)

      {:ok, _state} = SlashCommand.execute(mock_state(session: scratch_session), "/trust list")

      assert [listing] =
               for(
                 {:system, "Trusted:" <> _ = text, :info} <- Session.messages(scratch_session),
                 do: text
               )

      assert listing =~ "1. write_file (turn)"
      refute listing =~ "always, this project"
      refute listing =~ "echo"
    end

    test "/trust list includes project-local rules in a project workspace", %{tmp_dir: dir} do
      project_dir = Path.join(dir, "project")
      File.mkdir_p!(project_dir)
      File.chmod!(project_dir, 0o700)

      rule =
        MingaAgent.ShellRules.Rule.new(
          ["echo"],
          %MingaAgent.Tools.SandboxPolicy.Access{network: true}
        )

      rules_path = MingaAgent.ProjectRules.path(project_dir)
      File.mkdir_p!(Path.dirname(rules_path))
      File.chmod!(Path.dirname(rules_path), 0o700)
      File.write!(rules_path, MingaAgent.ProjectRules.encode([rule]))
      File.chmod!(rules_path, 0o600)

      store = Path.join(dir, "trusted-projects.json")

      {:ok, _canon, _digest} =
        Minga.Project.Consent.trust!(project_dir, store_path: store, broadcast?: false)

      project_session =
        start_session(dir,
          consent_store: store,
          provider: Minga.Test.ScriptedProvider,
          provider_opts: [
            owner: self(),
            working_folder: {:project, project_dir},
            consent_store: store
          ]
        )

      assert Session.working_folder(project_session) == {:project, project_dir}

      {:ok, _state} = SlashCommand.execute(mock_state(session: project_session), "/trust list")

      assert [listing] =
               for(
                 {:system, "Trusted:" <> _ = text, :info} <- Session.messages(project_session),
                 do: text
               )

      assert listing =~ "1. `echo` with network (always, this project)"
    end

    test "/trust revoke removes one trusted tool", %{tmp_dir: dir} do
      session = start_session(dir)
      :ok = Session.set_tool_trust(session, "shell", :session)
      :ok = Session.set_tool_trust(session, "write_file", :turn)

      {:ok, state} = SlashCommand.execute(mock_state(session: session), "/trust revoke shell")

      assert state.shell_runtime.state.notice.message == "Trust cleared for shell"
      assert Session.list_tool_trust(session) == %{"write_file" => :turn}
    end

    test "/trust clear removes all trusted tools", %{tmp_dir: dir} do
      session = start_session(dir)
      :ok = Session.set_tool_trust(session, "shell", :session)
      :ok = Session.set_tool_trust(session, "write_file", :turn)

      {:ok, state} = SlashCommand.execute(mock_state(session: session), "/trust clear")

      assert state.shell_runtime.state.notice.message =~ "All session trust cleared."
      assert Session.list_tool_trust(session) == %{}
    end

    test "/trust without an active session returns a clear error" do
      assert {:error, "No active agent session"} =
               SlashCommand.execute(mock_state(), "/trust list")
    end

    test "/trust usage errors clearly", %{tmp_dir: dir} do
      assert {:error, "Usage: /trust list|revoke <number or tool-name>|clear"} =
               SlashCommand.execute(mock_state(session: start_session(dir)), "/trust revoke")
    end

    test "/memory add and clear replace /remember and /forget", %{tmp_dir: dir} do
      {:ok, state} = SlashCommand.execute(mock_state(), "/memory add prefer small diffs", dir)
      assert state.shell_runtime.state.notice.message == "Saved to memory: prefer small diffs"
      assert Memory.read(dir) =~ "prefer small diffs"

      {:ok, state} = SlashCommand.execute(mock_state(), "/memory clear", dir)
      assert state.shell_runtime.state.notice.message == "Memory cleared."
      assert Memory.read(dir) == nil
    end

    test "/memory shows memory usage", %{tmp_dir: dir} do
      {:ok, state} = SlashCommand.execute(mock_state(), "/memory", dir)
      assert state.shell_runtime.state.notice.message =~ "No memory file found"
    end

    test "/memory rejects unknown subcommands" do
      assert {:error, "Usage: /memory, /memory add <text>, /memory clear"} =
               SlashCommand.execute(mock_state(), "/memory forget")
    end

    test "/remember and /forget are deleted" do
      assert {:error, "Unknown command: /remember"} =
               SlashCommand.execute(mock_state(), "/remember something")

      assert {:error, "Unknown command: /forget"} = SlashCommand.execute(mock_state(), "/forget")
    end

    test "/plan without an active session returns a clear error" do
      assert {:error, "No active agent session"} = SlashCommand.execute(mock_state(), "/plan")
    end
  end

  describe "dynamic commands from extension registry" do
    alias MingaEditor.Agent.SlashCommand.Registry, as: SlashRegistry

    setup do
      if Process.whereis(SlashRegistry) == nil do
        start_supervised!(SlashRegistry)
      end

      :ok =
        SlashRegistry.register_many({:extension, :test_ext_dynamic}, [
          {:greet, "Say hello", command: "/usr/bin/echo"},
          {:farewell, "Say goodbye", command: "/usr/bin/echo"}
        ])

      on_exit(fn ->
        SlashRegistry.unregister_source({:extension, :test_ext_dynamic})
        SlashRegistry.unregister_source({:extension, :test_ext_other})
      end)

      :ok
    end

    test "dynamic_commands/0 returns commands from extension manifests" do
      dynamic = SlashCommand.dynamic_commands()
      names = Enum.map(dynamic, & &1.name)
      assert "greet" in names
      assert "farewell" in names
    end

    test "dynamic command execution requires an active session" do
      assert {:error, "No active agent session"} =
               SlashCommand.execute(mock_state(), "/greet hello")
    end

    test "dynamic commands appear in commands/0" do
      names = SlashCommand.commands() |> Enum.map(& &1.name)
      assert "greet" in names

      # Core commands are still present
      assert "help" in names
      assert "clear" in names
    end

    test "dynamic commands appear in completions/1" do
      matches = SlashCommand.completions("gre")
      names = Enum.map(matches, & &1.name)
      assert "greet" in names
    end

    test "completions/1 filters dynamic commands by prefix" do
      matches = SlashCommand.completions("fare")
      names = Enum.map(matches, & &1.name)
      assert "farewell" in names
      refute "greet" in names
    end

    test "dynamic commands from multiple extensions are combined" do
      :ok =
        SlashRegistry.register_many({:extension, :test_ext_other}, [
          {:ext_b_cmd, "From ext B", command: "/usr/bin/echo"}
        ])

      dynamic = SlashCommand.dynamic_commands()
      names = Enum.map(dynamic, & &1.name)
      assert "greet" in names
      assert "ext_b_cmd" in names
    end

    test "extensions without manifests are excluded" do
      :ok = SlashRegistry.unregister_source({:extension, :test_ext_other})

      dynamic = SlashCommand.dynamic_commands()
      names = Enum.map(dynamic, & &1.name)
      # Only commands from test_ext_dynamic should appear
      assert "greet" in names
    end

    test "dispatch routes unknown command to dynamic commands" do
      # An unknown command returns an error when no dynamic command matches
      assert {:error, "Unknown command: /nonexistent"} =
               SlashCommand.execute(mock_state(), "/nonexistent")
    end

    test "dynamic_commands/0 returns empty list when no extensions are registered" do
      # Remove our test extension
      SlashRegistry.unregister_source({:extension, :test_ext_dynamic})

      dynamic = SlashCommand.dynamic_commands()
      # Should return empty (no extensions with slash commands)
      refute Enum.any?(dynamic, &(&1.name == "greet"))
    end
  end

  describe "a conversation that can only be read" do
    test "/compact and /continue change nothing and report no error: the conversation has said why" do
      state = mock_state(session: start_supervised!(ReadOnlySession))

      assert {:ok, ^state} = SlashCommand.execute(state, "/compact")
      assert {:ok, ^state} = SlashCommand.execute(state, "/continue")
    end
  end

  describe "non-blocking /context, /compact, and in-flight move guards" do
    test "/context and /compact cast without blocking and apply their async events through Events.dispatch",
         %{tmp_dir: dir} do
      session = start_session(dir)
      state = mock_state(session: session, id: "async-slash")

      assert {:ok, ^state} = SlashCommand.execute(state, "/context")
      assert_receive {:agent_event, ^session, {:context_usage_report, usage} = context_event}
      updated_context = MingaEditor.Agent.Events.dispatch(state, session, context_event)
      assert updated_context.shell_runtime.state.notice.message =~ "Context:"

      assert Enum.any?(Session.messages(session), fn
               {:system, text, :info} -> String.contains?(text, "Context: #{usage.tokens}")
               _other -> false
             end)

      assert {:ok, ^state} = SlashCommand.execute(state, "/compact")
      assert_receive {:agent_event, ^session, {:compact_error, reason} = compact_event}
      updated_compact = MingaEditor.Agent.Events.dispatch(state, session, compact_event)
      assert updated_compact.shell_runtime.state.notice.message == reason
    end

    test "routed /context, /compact, and /thinking results go to a backgrounded local conversation without polluting the newly active chat",
         %{tmp_dir: dir} do
      session_a = start_session(dir)
      session_b = start_session(dir)
      id_a = "bg-slash-a-#{System.unique_integer([:positive])}"
      id_b = "fg-slash-b-#{System.unique_integer([:positive])}"

      state_a = mock_state(session: session_a, id: id_a)

      assert {:ok, ^state_a} = SlashCommand.execute(state_a, "/context")
      assert_receive {:agent_event, ^session_a, {:context_usage_report, usage} = context_payload}

      assert {:ok, ^state_a} = SlashCommand.execute(state_a, "/compact")

      assert_receive {:agent_event, ^session_a,
                      {:compact_error, compact_reason} = compact_payload}

      entry_b =
        MingaEditor.State.Conversation.new(id_b, state_a.workspace.agent_ui)
        |> MingaEditor.State.Conversation.attach(session_b)

      switched_state =
        state_a
        |> MingaEditor.State.Conversations.open(entry_b)
        |> MingaEditor.State.Conversations.open_in_split(id_b)
        |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish("Active in Chat B")

      initial_messages_b = Session.messages(session_b)

      {:noreply, after_context} =
        MingaEditor.handle_info({:agent_event, session_a, context_payload}, switched_state)

      {:noreply, after_compact} =
        MingaEditor.handle_info({:agent_event, session_a, compact_payload}, after_context)

      {:noreply, after_thinking_err} =
        MingaEditor.handle_info(
          {:agent_event, session_a,
           {:thinking_level_result, {:set, "high", {:error, :unsupported}}}},
          after_compact
        )

      # Active Chat B notice and transcript remain untouched by Chat A's background results.
      assert after_thinking_err.shell_runtime.state.notice.message == "Active in Chat B"
      assert Session.messages(session_b) == initial_messages_b

      # Chat A's originating session transcript receives all three results.
      messages_a = Session.messages(session_a)

      assert Enum.any?(messages_a, fn
               {:system, text, :info} -> String.contains?(text, "Context: #{usage.tokens}")
               _other -> false
             end)

      assert Enum.any?(messages_a, &(&1 == {:system, compact_reason, :error}))
      assert Enum.any?(messages_a, &(&1 == {:system, "Error: :unsupported", :error}))
    end

    test "synchronous Session-backed slash commands and /model completions refuse without calling Session during an active move" do
      test_pid = self()

      session =
        spawn_link(fn ->
          receive do
            other -> send(test_pid, {:unexpected_session_message, other})
          end
        end)

      state = mock_state(session: session, id: "moving-session")

      workspace =
        MingaEditor.Session.State.put_feature_state(
          state.workspace,
          :builtin,
          :project_move_active_attempt,
          %{{"moving-session", session} => MapSet.new([make_ref()])}
        )

      moving_state = %{state | workspace: workspace}

      for cmd <- [
            "/continue",
            "/export",
            "/export html",
            "/skill:plan-check",
            "/skill:off:plan-check",
            "/trust list",
            "/trust revoke 1",
            "/trust clear",
            "/budget",
            "/budget 5.00",
            "/branches",
            "/branch 1",
            "/switch 1"
          ] do
        assert {:error, "Wait for the project move to finish before running this command."} =
                 SlashCommand.execute(moving_state, cmd)
      end

      assert {:ok, _mcp_state} = SlashCommand.execute(moving_state, "/mcp")

      assert_receive {:unexpected_session_message,
                      {:"$gen_cast", {:add_system_message, _, :info}}}

      assert [] = SlashCommand.completion_candidates(moving_state, "model claude")
      refute_receive {:unexpected_session_message, {:"$gen_call", _, _}}, 50
      refute_receive {:unexpected_session_message, _}, 50
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
