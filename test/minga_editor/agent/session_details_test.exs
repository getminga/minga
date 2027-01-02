defmodule MingaEditor.Agent.SessionDetailsTest do
  use ExUnit.Case, async: true

  alias Minga.Test.ScopedInputHelpers
  alias MingaAgent.TurnUsage
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaEditor.Agent.{Events, SessionDetails, SlashCommand, UIState}
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Router
  alias MingaEditor.Layout.FooterOverlays
  alias MingaEditor.RenderModel.UI.PopoverCardBuilder
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaAgent.RuntimeState
  alias MingaEditor.VimState

  @moduletag :tmp_dir

  defmodule MinimalProvider do
    @behaviour MingaAgent.Provider
    use GenServer

    @impl true
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    @impl true
    def send_prompt(_pid, _text), do: :ok
    @impl true
    def abort(_pid, _request_id), do: :ok
    @impl true
    def new_session(_pid), do: :ok
    @impl true
    def get_state(_pid), do: {:ok, %{model: nil, is_streaming: false, token_usage: nil}}
    @impl true
    def get_available_models(_pid), do: {:ok, []}
    @impl true
    def cycle_model(_pid), do: {:error, "unavailable"}
    @impl true
    def set_model(_pid, _model), do: :ok
    @impl true
    def init(opts), do: {:ok, opts}
  end

  defp start_session(dir) do
    event_log =
      start_supervised!(
        Supervisor.child_spec(
          {MingaAgent.EventLog,
           name: nil, db_dir: dir, retention_sweep?: false, health_check: :none},
          id: {MingaAgent.EventLog, make_ref()}
        )
      )

    selection = ModelSelectionFixture.selection()

    Minga.Test.SessionCase.start_test_session(
      provider: MinimalProvider,
      provider_opts: [],
      working_folder: {:folder, dir},
      session_store_dir: dir,
      event_log_server: event_log,
      model_selection: selection,
      persist?: false,
      hooks_enabled?: false
    )
  end

  defp editor_with_session(dir, draft_text) do
    session = start_session(dir)
    prompt = start_supervised!({Minga.Buffer, content: draft_text}, id: {:prompt, make_ref()})

    state =
      %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: nil},
        workspace: %MingaEditor.Session.State{editing: VimState.new(), agent_ui: UIState.new()}
      }
      |> ScopedInputHelpers.mount_conversation(session, "conv-1")
      |> Workflow.install_agent_state(%AgentState{
        runtime: %RuntimeState{status: :idle},
        error: nil,
        spinner_timer: nil
      })

    panel = %{
      state.workspace.agent_ui.panel
      | visible: true,
        input_focused: true,
        prompt_buffer: prompt
    }

    state =
      state
      |> Workflow.install_agent_ui(%{state.workspace.agent_ui | panel: panel})

    workspace = SessionState.transition_mode(state.workspace, :insert)
    {%{state | workspace: workspace}, session, prompt}
  end

  test "draft_input/1 measures unsent composer text, and /usage and :agent_session_details open PopoverCard :float_popup",
       %{tmp_dir: dir} do
    {state, session, prompt} = editor_with_session(dir, String.duplicate("word ", 20))

    draft = SessionDetails.draft_input(state)
    assert draft.text_chars == 100
    refute Map.has_key?(draft, :text)
    assert draft.image_count == 0
    assert draft.attachment_chars == 0

    {:ok, token} = MingaAgent.Tool.Output.Reference.token("sess-1", String.duplicate("a", 32))

    {:ok, ref} =
      MingaAgent.Tool.Output.Reference.new(
        token: token,
        media_type: "text/plain",
        bytes: 420,
        sha256: MingaAgent.Tool.Output.Reference.digest("payload")
      )

    draft_save = %MingaEditor.Agent.DraftSave{
      target: {session, "conv-1"},
      buffer: prompt,
      request: {:ready, 1, nil},
      attachments: [
        {:file, "lib/foo.ex", "foo.ex", "rev1", {:snapshot, ref}},
        {:buffer, "scratch", "scratch", "rev2", :live}
      ]
    }

    state_with_attachment =
      Workflow.install_agent_ui(state, %{state.workspace.agent_ui | draft_save: draft_save})

    assert SessionDetails.draft_input(state_with_attachment).attachment_chars == 420

    for trigger <- [
          fn s ->
            {:ok, s2} = SlashCommand.execute(s, "/usage")
            s2
          end,
          fn s ->
            {:ok, s2} = SlashCommand.execute(s, "/session")
            s2
          end,
          fn s -> AgentCommands.open_session_details(s) end
        ] do
      _ = trigger.(state)
      assert_receive {:agent_event, ^session, {:usage_summary, _summary} = event}

      opened = Events.dispatch(state, session, event)
      assert %SessionDetails{} = opened.workspace.agent_ui.panel.session_details
      assert {:float_popup, :max} in FooterOverlays.visible(opened)

      cards = PopoverCardBuilder.build(Context.from_editor_state(opened))
      float = Enum.find(cards, &(&1.surface_id == :float_popup))

      assert float.offer > 0
      assert float.blocks != []
      assert float.title == "Session Details"
      assert Enum.any?(float.actions, &(&1.action_id == "close"))

      text_dump = Enum.map_join(float.blocks, "\n", fn b -> "#{b.label} #{b.text}" end)

      assert text_dump =~ "Unknown (no usage reported)"
      assert text_dump =~ "Cost Unknown"
      assert text_dump =~ "System instructions"
      assert text_dump =~ "Tool declarations"
      assert text_dump =~ "Unsent draft"
      assert text_dump =~ "Remaining headroom"
      refute text_dump =~ "$0.00"

      # Esc and q dismiss without mutating the draft, input focus, or editing mode
      for key <- [27, ?q] do
        closed = Router.route_key(opened, key, 0)
        assert closed.workspace.agent_ui.panel.session_details == nil
        assert closed.workspace.agent_ui.panel.input_focused
        assert closed.workspace.editing == opened.workspace.editing
        assert Minga.Buffer.content(prompt) == String.duplicate("word ", 20)
      end

      # Clicking Close via surface_action(130, offer, "close", 0) also dismisses cleanly
      offer = float.offer

      closed_via_gui =
        GuiActionHandler.dispatch(opened, {:surface_action, 130, offer, "close", 0})

      assert closed_via_gui.workspace.agent_ui.panel.session_details == nil

      # Non-observatory shell (SidebarWorkflow.observatory(state) == nil) also dismisses cleanly
      no_observatory = %{
        opened
        | shell_runtime: %{opened.shell_runtime | state: %{}}
      }

      assert MingaEditor.Shell.Traditional.SidebarWorkflow.observatory(no_observatory) == nil

      closed_no_obs =
        GuiActionHandler.dispatch(no_observatory, {:surface_action, 130, offer, "close", 0})

      assert closed_no_obs.workspace.agent_ui.panel.session_details == nil
    end

    # A shared subscriber must not receive another requester's draft-dependent reply
    other =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    :ok = MingaAgent.Session.subscribe(session, other)
    other_ref = Process.monitor(other)

    _ = AgentCommands.open_session_details(state)
    assert_receive {:agent_event, ^session, {:usage_summary, _summary}}
    {:messages, other_messages} = Process.info(other, :messages)
    refute Enum.any?(other_messages, &match?({:agent_event, _, {:usage_summary, _}}, &1))

    send(other, :stop)
    assert_receive {:DOWN, ^other_ref, :process, ^other, _}
  end

  test "context progress bar uses effective tokens when reported tokens exceed estimated total" do
    summary = %{
      session_id: "sess-progress",
      title: "Reported exceeds estimated",
      created_at: nil,
      elapsed_ms: 1_000,
      turn_count: 1,
      tool_call_count: 0,
      tool_error_count: 0,
      usage:
        TurnUsage.new(50_000, 10_000, 0, 0, 0.000022,
          tokens_provenance: :reported,
          cost_provenance: :estimated
        ),
      context: %{
        tokens: 80_000,
        reported_tokens: 78_000,
        estimated_tokens: 2_000,
        reported?: true,
        messages: 6,
        estimated_messages: 1,
        context_window: 100_000,
        reserve_tokens: 10_000,
        auto_compaction?: true,
        compacts_above: 90_000,
        instructions_tokens: 1_000,
        tool_schemas_tokens: 1_000,
        history_tokens: 40_000,
        draft_tokens: 500,
        total_estimated_tokens: 42_500,
        headroom_tokens: 47_500,
        pressure_percent: 80,
        pressure_high?: true
      },
      model_routing: %{
        model_name: "Sonnet",
        provider_name: "Anthropic",
        thinking_level: nil,
        route_label: "Anthropic Messages",
        credential_profile: "anthropic · API key (env)",
        capabilities_label: "Tools · Vision/Images"
      }
    }

    state =
      ScopedInputHelpers.base_state(backend: :gui)
      |> Workflow.install_agent_ui(
        %UIState{panel: %UIState.Panel{visible: true}}
        |> UIState.open_session_details(summary)
      )

    cards = PopoverCardBuilder.build(Context.from_editor_state(state))
    float = Enum.find(cards, &(&1.surface_id == :float_popup))
    progress = Enum.find(float.blocks, &(&1.kind == :progress))

    assert progress.value == 8_050
    assert progress.text == "80,500 / 100,000 (80%)"

    text_dump = Enum.map_join(float.blocks, "\n", &"#{&1.label} #{&1.text}")
    assert text_dump =~ "~$0.000022"
  end

  test "Session Details displays partial reported counts and cost when an earlier round omitted usage" do
    partial =
      TurnUsage.add(
        TurnUsage.unknown_round(),
        TurnUsage.new(150, 30, 0, 0, 0.02,
          tokens_provenance: :reported,
          cost_provenance: :reported
        )
      )

    summary = %{
      session_id: "sess-partial",
      title: "Partial usage",
      created_at: nil,
      elapsed_ms: 0,
      turn_count: 1,
      tool_call_count: 1,
      tool_error_count: 0,
      usage: partial,
      context: %{
        tokens: 180,
        reported_tokens: 180,
        estimated_tokens: 0,
        reported?: true,
        messages: 2,
        estimated_messages: 0,
        context_window: 200_000,
        reserve_tokens: 16_384,
        auto_compaction?: true,
        compacts_above: 183_616,
        instructions_tokens: 100,
        tool_schemas_tokens: 50,
        history_tokens: 30,
        draft_tokens: 0,
        total_estimated_tokens: 180,
        headroom_tokens: 183_436,
        pressure_percent: 0,
        pressure_high?: false,
        prefix_available?: true
      },
      model_routing: %{
        model_name: "gpt-6.1-sol",
        provider_name: "OpenAI",
        thinking_level: nil,
        route_label: "Catalog · OpenAI",
        credential_profile: "OAuth (fixture)",
        capabilities_label: "Tools · Streaming"
      }
    }

    state =
      ScopedInputHelpers.base_state(backend: :gui)
      |> Workflow.install_agent_ui(
        %UIState{panel: %UIState.Panel{visible: true}}
        |> UIState.open_session_details(summary)
      )

    cards = PopoverCardBuilder.build(Context.from_editor_state(state))
    float = Enum.find(cards, &(&1.surface_id == :float_popup))
    text_dump = Enum.map_join(float.blocks, "\n", &"#{&1.label} #{&1.text}")
    assert text_dump =~ "in 150 · out 30 · cache r unavailable / w unavailable (partial)"
    assert text_dump =~ "Cost Unknown (partial: $0.02)"

    one_direction =
      TurnUsage.new(10, 0, 0, 0, 0.0,
        tokens_provenance: :unknown,
        cost_provenance: :unknown,
        cache_read_reported?: false,
        cache_write_reported?: false
      )

    one_dir_state =
      ScopedInputHelpers.base_state(backend: :gui)
      |> Workflow.install_agent_ui(
        %UIState{panel: %UIState.Panel{visible: true}}
        |> UIState.open_session_details(%{summary | usage: one_direction})
      )

    one_dir_float =
      one_dir_state
      |> Context.from_editor_state()
      |> PopoverCardBuilder.build()
      |> Enum.find(&(&1.surface_id == :float_popup))

    one_dir_text = Enum.map_join(one_dir_float.blocks, "\n", &"#{&1.label} #{&1.text}")

    assert one_dir_text =~
             "in 10 · out unavailable · cache r unavailable / w unavailable (partial)"

    reported_zero =
      TurnUsage.new(10, 0, 0, 0, 0.0,
        tokens_provenance: :reported,
        cost_provenance: :reported,
        cache_read_reported?: true,
        cache_write_reported?: true
      )

    reported_state =
      ScopedInputHelpers.base_state(backend: :gui)
      |> Workflow.install_agent_ui(
        %UIState{panel: %UIState.Panel{visible: true}}
        |> UIState.open_session_details(%{summary | usage: reported_zero})
      )

    reported_float =
      reported_state
      |> Context.from_editor_state()
      |> PopoverCardBuilder.build()
      |> Enum.find(&(&1.surface_id == :float_popup))

    reported_text = Enum.map_join(reported_float.blocks, "\n", &"#{&1.label} #{&1.text}")
    assert reported_text =~ "in 10 · out 0 · cache r 0 / w 0"
  end

  test "Session Details renders unavailable prefix components and unreported cache counts honestly" do
    summary = %{
      session_id: "sess-unprepared",
      title: "Before first send",
      created_at: nil,
      elapsed_ms: 0,
      turn_count: 0,
      tool_call_count: 0,
      tool_error_count: 0,
      usage:
        TurnUsage.new(100, 50, 0, 0, 0.002,
          tokens_provenance: :reported,
          cost_provenance: :reported,
          cache_read_reported?: false,
          cache_write_reported?: false
        ),
      context: %{
        tokens: 0,
        reported_tokens: 0,
        estimated_tokens: 0,
        reported?: false,
        messages: 0,
        estimated_messages: 0,
        context_window: 200_000,
        reserve_tokens: 16_384,
        auto_compaction?: true,
        compacts_above: 183_616,
        instructions_tokens: 0,
        tool_schemas_tokens: 0,
        history_tokens: 0,
        draft_tokens: 100,
        total_estimated_tokens: 100,
        headroom_tokens: nil,
        pressure_percent: 0,
        pressure_high?: false,
        prefix_available?: false
      },
      model_routing: %{
        model_name: "Sonnet",
        provider_name: "Anthropic",
        thinking_level: nil,
        route_label: "Anthropic Messages",
        credential_profile: "anthropic · API key (env)",
        capabilities_label: "Tools · Vision/Images"
      }
    }

    state =
      ScopedInputHelpers.base_state(backend: :gui)
      |> Workflow.install_agent_ui(
        %UIState{panel: %UIState.Panel{visible: true}}
        |> UIState.open_session_details(summary)
      )

    cards = PopoverCardBuilder.build(Context.from_editor_state(state))
    float = Enum.find(cards, &(&1.surface_id == :float_popup))
    text_dump = Enum.map_join(float.blocks, "\n", &"#{&1.label} #{&1.text}")

    assert text_dump =~ "cache r unavailable / w unavailable"
    assert text_dump =~ "System instructions Unavailable (before first send)"
    assert text_dump =~ "Tool declarations Unavailable (before first send)"
    assert text_dump =~ "Remaining headroom Unavailable (prefix not yet prepared)"
  end

  test "Input.SessionDetails swallows typing and paste while preserving underlying state" do
    summary = %{
      session_id: "sess-1",
      title: "Inspect",
      created_at: nil,
      elapsed_ms: 4_500,
      turn_count: 2,
      tool_call_count: 3,
      tool_error_count: 1,
      usage:
        TurnUsage.new(1_000, 250, 500, 0, 0.0125,
          tokens_provenance: :reported,
          cost_provenance: :estimated
        ),
      context: %{
        tokens: 2_000,
        reported_tokens: 1_500,
        estimated_tokens: 500,
        reported?: true,
        messages: 4,
        estimated_messages: 1,
        context_window: 200_000,
        reserve_tokens: 16_384,
        auto_compaction?: true,
        compacts_above: 183_616,
        instructions_tokens: 300,
        tool_schemas_tokens: 400,
        history_tokens: 1_200,
        draft_tokens: 100,
        total_estimated_tokens: 2_000,
        headroom_tokens: 181_616,
        pressure_percent: 1,
        pressure_high?: false
      },
      model_routing: %{
        model_name: "Sonnet",
        provider_name: "Anthropic",
        thinking_level: "high",
        route_label: "Anthropic Direct",
        credential_profile: "Configured API key",
        capabilities_label: "Tools · Vision/Images"
      }
    }

    prompt = start_supervised!({Minga.Buffer, content: "keep me"}, id: {:keep_prompt, make_ref()})

    state =
      ScopedInputHelpers.base_state(backend: :gui)
      |> Workflow.install_agent_ui(
        %UIState{
          panel: %UIState.Panel{visible: true, input_focused: true, prompt_buffer: prompt}
        }
        |> UIState.open_session_details(summary)
      )

    typed = Router.route_key(state, ?x, 0)
    assert typed.workspace.agent_ui == state.workspace.agent_ui
    pasted = Router.route_paste(state, "ignored paste")
    assert pasted.workspace.agent_ui == state.workspace.agent_ui
    assert Minga.Buffer.content(prompt) == "keep me"

    cards = PopoverCardBuilder.build(Context.from_editor_state(state))
    float = Enum.find(cards, &(&1.surface_id == :float_popup))
    text_dump = Enum.map_join(float.blocks, "\n", &"#{&1.label} #{&1.text}")
    assert text_dump =~ "in 1,000 · out 250 · cache r 500 / w 0"
    refute text_dump =~ "1,750"
    assert text_dump =~ "~$0.01"
    assert text_dump =~ "Anthropic Direct"
  end

  test "context_report includes pre-send breakdown when present" do
    report =
      SlashCommand.context_report(%{
        tokens: 10_000,
        reported_tokens: 9_000,
        estimated_tokens: 1_000,
        reported?: true,
        messages: 5,
        estimated_messages: 1,
        context_window: 100_000,
        reserve_tokens: 10_000,
        auto_compaction?: true,
        compacts_above: 90_000,
        instructions_tokens: 400,
        tool_schemas_tokens: 800,
        history_tokens: 8_500,
        draft_tokens: 300,
        headroom_tokens: 80_000
      })

    assert report =~
             "Pre-send breakdown (estimated): 400 instructions, 800 tool declarations, 8,500 history, 300 unsent draft, 80,000 remaining headroom."
  end
end
