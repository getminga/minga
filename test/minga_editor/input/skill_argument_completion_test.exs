defmodule MingaEditor.Input.SkillArgumentCompletionTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  import Minga.Test.ScopedInputHelpers

  alias MingaAgent.Session
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Commands.AgentSubStates
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Input.MentionCompletion
  alias MingaEditor.Remote.SessionClient.Attachment
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.Target

  defmodule DeferredSkills do
    use GenServer

    @spec start_link(pid()) :: GenServer.on_start()
    def start_link(owner), do: GenServer.start_link(__MODULE__, owner)

    @impl true
    @spec init(pid()) :: {:ok, pid()}
    def init(owner), do: {:ok, owner}

    @impl true
    @spec handle_call(:list_skills, GenServer.from(), pid()) :: {:noreply, pid()}
    def handle_call(:list_skills, from, owner) do
      send(owner, {:skill_lookup, self(), from})
      {:noreply, owner}
    end
  end

  defp skill(name, description, source \\ :project) do
    %{
      name: name,
      description: description,
      activates_on: [],
      instructions: "Instructions for #{name}.",
      path: "/skills/#{name}/SKILL.md",
      source: source
    }
  end

  test "typing /skill: loads repo skills asynchronously and narrows on /skill:minga-t", %{
    tmp_dir: dir
  } do
    repo_root = Path.join(dir, "repo")
    skill_src = Path.join([File.cwd!(), ".agents", "skills", "minga-ticket-runner", "SKILL.md"])
    skill_dst = Path.join([repo_root, ".agents", "skills", "minga-ticket-runner", "SKILL.md"])
    File.mkdir_p!(Path.dirname(skill_dst))
    File.cp!(skill_src, skill_dst)

    session = start_native_session(dir, repo_root)
    {state, scheduler} = composer(session)

    state = type(state, "/skill:")
    assert completion(state).prefix == "skill:"
    assert completion(state).candidates == []

    state = land_lookup(state, scheduler)
    assert "skill:minga-ticket-runner" in completion(state).candidates

    {label, description} =
      Enum.zip(completion(state).candidates, completion(state).slash_candidates)
      |> Enum.find_value(fn {insert, row} ->
        if insert == "skill:minga-ticket-runner", do: row
      end)

    assert label == "minga-ticket-runner"
    assert description =~ "Build one Minga ticket end to end"

    state = type(state, "minga-t")
    assert completion(state).prefix == "skill:minga-t"
    assert completion(state).candidates == ["skill:minga-ticket-runner"]

    # Submitting the selected suggestion loads the skill in that chat.
    {:handled, state} = walk_surface_handlers(state, 13, 0)
    assert PromptBuffer.input_text(state.workspace.agent_ui) == "/skill:minga-ticket-runner "
    assert completion(state) == nil

    after_submit = AgentCommands.submit_slash_command(state, "/skill:minga-ticket-runner ")
    assert after_submit.shell_runtime.state.notice.message =~ "Loaded skill: minga-ticket-runner"
    assert {:ok, _skills, ["minga-ticket-runner"]} = Session.list_skills(session)

    assert Enum.any?(Session.messages(session), fn
             {:system, text, :info} -> text =~ "Loaded skill: minga-ticket-runner"
             _other -> false
           end)
  end

  test "lookup runs once on a worker, preserves source tags, and filters locally" do
    session = start_supervised!({DeferredSkills, self()})
    {state, scheduler} = composer(session)

    state = type(state, "/skill:")
    assert completion(state).candidates == []
    assert_receive {:skill_lookup, ^session, from}
    assert elem(from, 0) != self()

    # Additional typing while pending updates the query without scheduling a second lookup.
    state = type(state, "al")
    assert completion(state).prefix == "skill:al"
    refute_received {:skill_lookup, ^session, _}

    skills = [
      skill("alpha-project", "Project skill", :project),
      skill("alpha-personal", "Personal skill", :global),
      skill("alpha-extension", "Extension skill", :extension),
      skill("beta-other", "Other skill", :project)
    ]

    GenServer.reply(from, {:ok, skills, []})
    state = land_lookup(state, scheduler)

    assert completion(state).candidates == [
             "skill:alpha-extension",
             "skill:alpha-personal",
             "skill:alpha-project"
           ]

    tags = Enum.map(completion(state).slash_presentation, & &1.tag)
    assert tags == ["extension", "personal", "project"]

    # Filtering and backspacing against the fetched catalog never calls the Session again.
    state = type(state, "zzz")
    assert completion(state).candidates == []
    {:handled, state} = walk_surface_handlers(state, 127, 0)
    {:handled, state} = walk_surface_handlers(state, 127, 0)
    {:handled, state} = walk_surface_handlers(state, 127, 0)
    assert Enum.count(completion(state).candidates) == 3
    refute_receive {:skill_lookup, ^session, _}, 50
  end

  test "mouse click and Tab select via the existing slash-command completion flow" do
    session = start_supervised!({DeferredSkills, self()})

    skills = [
      skill("alpha-one", "First skill", :project),
      skill("beta-two", "Second skill", :project)
    ]

    # Mouse click resolves the offered candidate id and fills it in without running it.
    {mouse_state, mouse_scheduler} = composer(session)
    mouse_state = type(mouse_state, "/skill:")
    assert_receive {:skill_lookup, ^session, from}
    GenServer.reply(from, {:ok, skills, []})
    mouse_state = land_lookup(mouse_state, mouse_scheduler)

    target = %Target{
      surface: :agent_prompt_completion,
      intent: :activate,
      generation: 0,
      item_id: "skill:beta-two"
    }

    assert {:ok, {:agent_prompt_completion, 1}} = Target.resolve(mouse_state, target)
    clicked = AgentSubStates.accept_completion_at(mouse_state, 1)
    assert PromptBuffer.input_text(clicked.workspace.agent_ui) == "/skill:beta-two "
    assert completion(clicked) == nil

    # Keyboard Down + Tab selects the same row into the composer.
    {key_state, key_scheduler} = composer(session)
    key_state = type(key_state, "/skill:")
    assert_receive {:skill_lookup, ^session, key_from}
    GenServer.reply(key_from, {:ok, skills, []})
    key_state = land_lookup(key_state, key_scheduler)

    {:handled, moved} = walk_surface_handlers(key_state, 57_353, 0)
    {:handled, tabbed} = walk_surface_handlers(moved, 9, 0)
    assert PromptBuffer.input_text(tabbed.workspace.agent_ui) == "/skill:beta-two "
    assert completion(tabbed) == nil
  end

  test "remote chat uses the remote catalog instead of the desktop conversation project_root", %{
    tmp_dir: dir
  } do
    desktop_dir = Path.join(dir, "desktop")
    remote_dir = Path.join(dir, "remote")
    write_skill(desktop_dir, "desktop-only", "Desktop skill")
    write_skill(remote_dir, "remote-only", "Remote skill")

    remote_session = start_native_session(remote_dir, remote_dir)
    {state, scheduler} = composer(remote_session)
    id = state.last_conversation
    driver = %Attachment{pid: self(), id: id, session: remote_session, capability: make_ref()}

    state =
      Conversations.update(state, id, fn conv ->
        conv
        |> Conversation.in_project(desktop_dir)
        |> Conversation.set_remote_session(RemoteSession.new("remote", id, :connected))
        |> Conversation.set_remote_driver(driver)
      end)

    state = type(state, "/skill:")
    state = land_lookup(state, scheduler)

    assert "skill:remote-only" in completion(state).candidates
    refute "skill:desktop-only" in completion(state).candidates
  end

  test "switching chats prevents stale skill results from leaking across projects" do
    session_a = start_supervised!({DeferredSkills, self()}, id: :session_a)
    session_b = start_supervised!({DeferredSkills, self()}, id: :session_b)
    {state, scheduler} = composer(session_a)
    conv_a = state.last_conversation

    state = type(state, "/skill:")
    assert_receive {:skill_lookup, ^session_a, from_a}

    # Switch to conversation B before A's lookup settles.
    conv_b = "conv-b"
    ui_b = MingaEditor.Agent.UIState.new()
    buffer_b = start_supervised!({Minga.Buffer, content: ""}, id: :buffer_b)
    ui_b = MingaEditor.Agent.UIState.attach_prompt_buffer(ui_b, buffer_b)
    ui_b = MingaEditor.Agent.UIState.set_input_focused(ui_b, true)

    state =
      state
      |> Conversations.put_ui(conv_a, state.workspace.agent_ui)
      |> Conversations.open(Conversation.new(conv_b, ui_b) |> Conversation.attach(session_b))
      |> Map.put(:last_conversation, conv_b)
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui_b)

    assert completion(state) == nil
    assert SlashCommand.completion_candidates(state, "skill:") == []

    # A's late response is retired on A and never appears in B.
    GenServer.reply(from_a, {:ok, [skill("proj-a-only", "From project A")], []})
    assert_receive {:effect_result, ^scheduler, %Outcome{value: {:completed, _}} = outcome_a}
    {:noreply, state} = MingaEditor.handle_info({:effect_result, scheduler, outcome_a}, state)
    assert completion(state) == nil

    assert {:ok, %Conversation{ui: %{panel: %{mention_completion: nil}}}} =
             Conversations.fetch(state, conv_a)

    # B gets only B's catalog.
    state = type(state, "/skill:")
    assert_receive {:skill_lookup, ^session_b, from_b}
    GenServer.reply(from_b, {:ok, [skill("proj-b-only", "From project B")], []})
    state = land_lookup(state, scheduler)
    assert completion(state).candidates == ["skill:proj-b-only"]
  end

  test "dismissing while pending ignores late results and Enter passes through when empty" do
    session = start_supervised!({DeferredSkills, self()})
    {state, scheduler} = composer(session)

    state = type(state, "/skill:plan")
    assert_receive {:skill_lookup, ^session, from}
    assert completion(state).candidates == []

    # Manual Enter while pending dismisses the popup and passes through.
    assert {:passthrough, after_enter} = MentionCompletion.handle_key(state, 13, 0)
    assert completion(after_enter) == nil

    # Escape while pending does not let the late result reopen the popup.
    {:handled, dismissed} = MentionCompletion.handle_key(state, 27, 0)
    assert completion(dismissed) == nil
    GenServer.reply(from, {:ok, [skill("plan", "Plan mode")], []})
    dismissed = land_lookup(dismissed, scheduler)
    assert completion(dismissed) == nil
  end

  test "hand-typed /skill:plan still routes to plan mode", %{tmp_dir: dir} do
    session = start_native_session(dir, dir)
    {state, _scheduler} = composer(session)

    {:ok, _after_plan} = SlashCommand.execute(state, "/skill:plan")
    assert Session.status(session) == :plan
  end

  test "plain Enter on /skill:plan submits plan mode even when a longer skill matches while Tab and mouse still select",
       %{tmp_dir: dir} do
    write_skill(dir, "planning-review", "Review a plan")
    session = start_native_session(dir, dir)

    {enter_state, enter_scheduler} = composer(session)
    enter_state = type(enter_state, "/skill:plan")
    enter_state = land_lookup(enter_state, enter_scheduler)
    assert completion(enter_state).candidates == ["skill:planning-review"]

    # Plain Enter dismisses the popup and submits /skill:plan to enter plan mode.
    {:handled, after_enter} = walk_surface_handlers(enter_state, 13, 0)
    assert completion(after_enter) == nil
    assert Session.status(session) == :plan

    # Tab still selects the matching skill into the composer.
    {tab_state, tab_scheduler} = composer(session)
    tab_state = type(tab_state, "/skill:plan")
    tab_state = land_lookup(tab_state, tab_scheduler)
    {:handled, after_tab} = walk_surface_handlers(tab_state, 9, 0)
    assert PromptBuffer.input_text(after_tab.workspace.agent_ui) == "/skill:planning-review "
    assert completion(after_tab) == nil

    # Mouse click still selects the matching skill into the composer.
    {mouse_state, mouse_scheduler} = composer(session)
    mouse_state = type(mouse_state, "/skill:plan")
    mouse_state = land_lookup(mouse_state, mouse_scheduler)
    after_click = AgentSubStates.accept_completion_at(mouse_state, 0)
    assert PromptBuffer.input_text(after_click.workspace.agent_ui) == "/skill:planning-review "
    assert completion(after_click) == nil
  end

  test "moving session schedules no skill lookup" do
    session = start_supervised!({DeferredSkills, self()})
    {state, _scheduler} = composer(session)
    id = state.last_conversation

    workspace =
      MingaEditor.Session.State.put_feature_state(
        state.workspace,
        :builtin,
        :project_move_active_attempt,
        %{{id, session} => MapSet.new([make_ref()])}
      )

    moving_state = %{state | workspace: workspace}
    after_typing = type(moving_state, "/skill:")
    assert completion(after_typing) == nil
    refute_receive {:skill_lookup, ^session, _}, 50
  end

  test "typing : after dismissing /skill reopens skill completion" do
    session = start_supervised!({DeferredSkills, self()})
    {state, scheduler} = composer(session)

    state = type(state, "/skill")
    {:handled, state} = MentionCompletion.handle_key(state, 27, 0)
    assert completion(state) == nil

    state = type(state, ":")
    assert_receive {:skill_lookup, ^session, from}
    GenServer.reply(from, {:ok, [skill("reopened", "Reopened skill")], []})
    state = land_lookup(state, scheduler)
    assert completion(state).candidates == ["skill:reopened"]
  end

  defp write_skill(root, name, description) do
    skill_dir = Path.join([root, ".agents", "skills", name])
    File.mkdir_p!(skill_dir)

    File.write!(Path.join(skill_dir, "SKILL.md"), """
    ---
    name: #{name}
    description: #{description}
    ---

    Instructions for #{name}.
    """)
  end

  defp start_native_session(db_dir, project_root) do
    consent_store = Path.join(db_dir, "trusted-projects.json")

    case Minga.Project.Consent.check(project_root, store_path: consent_store) do
      {:untrusted, _reason, _inspection} ->
        {:ok, _canon, _digest} =
          Minga.Project.Consent.trust!(project_root,
            store_path: consent_store,
            broadcast?: false
          )

      _other ->
        :ok
    end

    event_log =
      start_supervised!(
        Supervisor.child_spec(
          {MingaAgent.EventLog,
           name: nil, db_dir: db_dir, retention_sweep?: false, health_check: :none},
          id: {MingaAgent.EventLog, make_ref()}
        )
      )

    credential_opts = [
      config_dir: db_dir,
      env: %{"OPENAI_API_KEY" => "sk-fixture"},
      oauth_path: Path.join(db_dir, "oauth.json")
    ]

    Minga.Test.SessionCase.start_test_session(
      provider: MingaAgent.Providers.Native,
      model: ModelSelectionFixture.model_intent(),
      provider_opts: [
        project_root: project_root,
        consent_store: consent_store,
        mcp_enabled?: false,
        credential_opts: credential_opts,
        model_resolver_opts:
          ModelSelectionFixture.resolver_opts()
          |> Keyword.delete(:credential_snapshot)
      ],
      working_folder: {:folder, project_root},
      persist?: false,
      hooks_enabled?: false,
      session_store_dir: db_dir,
      event_log_server: event_log,
      credentials_snapshot_fn: fn -> MingaAgent.Credentials.snapshot(credential_opts) end
    )
  end

  defp composer(session) do
    supervisor = start_supervised!({Task.Supervisor, []}, id: make_ref())
    scheduler = start_supervised!({EffectScheduler, task_supervisor: supervisor}, id: make_ref())
    :ok = EffectScheduler.attach(scheduler, self())

    state =
      base_state(keymap_scope: :agent, input_focused: true)
      |> mount_conversation(session)

    {%{state | effect_scheduler: scheduler, frontend: %{state.frontend | rendering: :disabled}},
     scheduler}
  end

  defp type(state, text) do
    Enum.reduce(String.to_charlist(text), state, fn cp, state ->
      {:handled, state} = walk_surface_handlers(state, cp, 0)
      state
    end)
  end

  defp completion(state), do: state.workspace.agent_ui.panel.mention_completion

  defp land_lookup(state, scheduler) do
    assert_receive {:effect_result, ^scheduler, %Outcome{value: {:completed, _}} = outcome}
    {:noreply, state} = MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)
    state
  end
end
