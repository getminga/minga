defmodule MingaEditor.Journeys.QuestionGuardTest do
  @moduledoc """
  Verifies end-to-end against the real BEAM (`MingaEditor` + `MingaAgent.Session` + `PendingQuestion`)
  that `PendingQuestion`'s 300 ms arrival guard (`@guard_ms`) swallows single-key answers pressed
  within 300 ms of `ask_user` card arrival while allowing navigation, and accepts answer keys
  once the 300 ms window elapses (#5612).
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Config.Options
  alias Minga.Test.Storyboard.QuestionProvider
  alias Minga.Test.TempDir
  alias MingaAgent.ModelCatalog
  alias MingaAgent.Session
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaEditor.Agent.PendingQuestion
  alias MingaEditor.Agent.QuestionResponse
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Shell.Traditional.Workflow

  @capabilities %Capabilities{frontend_type: :native_gui, semantic_ui: true}

  setup_all do
    assert {:ok, :ready} = ModelCatalog.load()
    :ok
  end

  setup do
    dir = TempDir.create!()
    path = Path.join(dir, "journey.txt")
    File.write!(path, "A file beside the conversation")
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, 1_000)

    provider_opts = QuestionProvider.opts(QuestionProvider.questions(:single))
    {manager, _children} = isolated_session_manager(provider_opts)

    ctx =
      start_editor("A file beside the conversation",
        file_path: path,
        project_root: dir,
        shell: :traditional,
        capabilities: @capabilities,
        options_server: options,
        input_only: true,
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: provider_opts,
        agent_session_manager: manager,
        agent_arrival_budget_ms: 4_000,
        agent_monotonic_clock: fn -> :atomics.get(clock, 1) end
      )

    send_keys_sync(ctx, "<SPC>av")
    session = await_session(ctx)
    configure_model(ctx, session)

    %{editor_ctx: ctx, session: session, clock: clock}
  end

  test "BEAM guard ignores answer keys within 300 ms of card arrival and accepts them after", %{
    editor_ctx: ctx,
    session: session,
    clock: clock
  } do
    Minga.Test.AgentWorkflowDriver.focus_prompt(ctx)
    send_keys_sync(ctx, "Clarify<CR><Esc><Esc>")

    state =
      wait_until(
        ctx,
        fn s -> match?(%PendingQuestion{}, QuestionResponse.focused(s)) end,
        observe: [session],
        message: "expected ask_user to present a focused question card"
      )

    assert %PendingQuestion{opened_at: 1_000} = QuestionResponse.focused(state)

    # At 299 ms elapsed (still inside @guard_ms 300), an answer key does not answer.
    :atomics.put(clock, 1, 1_299)
    send_key_sync(ctx, ?1, 0)
    assert QuestionResponse.waiting?(editor_state(ctx))
    assert {_target, _question} = Session.pending_question(session)

    # Navigation keys work immediately even inside the 300 ms guard window.
    send_key_sync(ctx, ?j, 0)

    assert %{highlight: 1} =
             ctx |> editor_state() |> QuestionResponse.focused() |> PendingQuestion.card(true)

    # At 300 ms elapsed (once @guard_ms elapses), the answer key resolves the question.
    :atomics.put(clock, 1, 1_300)
    send_key_sync(ctx, ?1, 0)

    wait_until(
      ctx,
      fn s -> not QuestionResponse.waiting?(s) and Session.pending_question(session) == nil end,
      observe: [session],
      message: "expected answer key at 300 ms to answer the pending question"
    )
  end

  defp isolated_session_manager(provider_opts) do
    suffix = System.unique_integer([:positive])
    sessions_id = make_ref()
    manager_id = make_ref()
    artifacts_id = make_ref()
    artifact_root = TempDir.create!()

    artifact_opts = [
      name: nil,
      root: artifact_root,
      quota: :"question_guard_quota_#{suffix}",
      registry: :"question_guard_registry_#{suffix}",
      store_supervisor: :"question_guard_stores_#{suffix}"
    ]

    start_supervised!(
      Supervisor.child_spec({MingaAgent.ArtifactSupervisor, artifact_opts}, id: artifacts_id)
    )

    {:ok, artifact_runtime} = MingaAgent.ArtifactSupervisor.runtime(artifact_opts)

    sessions =
      start_supervised!(
        Supervisor.child_spec(
          {DynamicSupervisor, name: :"question_guard_sessions_#{suffix}", strategy: :one_for_one},
          id: sessions_id
        )
      )

    manager =
      start_supervised!(
        Supervisor.child_spec(
          {MingaAgent.SessionManager,
           [
             name: :"question_guard_manager_#{suffix}",
             session_supervisor: sessions,
             artifact_runtime: artifact_runtime,
             background_provider_opts: provider_opts
           ]},
          id: manager_id
        )
      )

    {manager, [manager_id, sessions_id, artifacts_id]}
  end

  defp await_session(ctx) do
    state =
      wait_until(
        ctx,
        fn state ->
          session = MingaEditor.State.Conversations.session(state)

          is_pid(session) and
            match?(
              %{
                connection: %{target: %{session: ^session}},
                draft_save: %{target: {^session, _}, request: {:ready, _, _}}
              },
              state.workspace.agent_ui
            )
        end,
        message: "expected SPC a v to attach a session with its draft loaded"
      )

    MingaEditor.State.Conversations.session(state)
  end

  defp configure_model(%{editor: editor}, session) do
    selection =
      ModelSelectionFixture.selection(
        capabilities: %{tools: true, images: false, streaming: true}
      )

    Minga.Test.Call.replace_state(session, &%{&1 | model_selection: selection})

    Minga.Test.Call.replace_state(editor, fn state ->
      ui = state.workspace.agent_ui
      ui = %{ui | connection: %{ui.connection | model_selection: selection}}
      Workflow.install_agent_ui(state, ui)
    end)

    :ok
  end
end
