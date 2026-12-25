defmodule MingaEditor.State.LaunchpadTest do
  use ExUnit.Case, async: true

  alias MingaEditor.State.Launchpad

  @moduletag :tmp_dir

  defp home(opts) do
    defaults = [project_root: "/work/minga", place: :project, git: nil, recents: [], projects: []]
    Launchpad.new(Keyword.merge(defaults, opts))
  end

  describe "item_ids/2" do
    test "recent files, then Minga's tasks, then the next actions, then All sessions" do
      lp = home(recents: ["a.ex", "b.ex"])

      assert Launchpad.item_ids(lp, ["task-7"]) == [
               "recent-1",
               "recent-2",
               "task-7",
               "action-project_find_file",
               "action-toggle_file_tree",
               "action-git_status",
               "action-project_switch",
               "action-agent_session_history"
             ]
    end

    test "outside a project the rows are recent projects" do
      lp = home(project_root: nil, place: :outside, projects: ["/a", "/b"])

      assert Launchpad.item_ids(lp, []) == [
               "project-1",
               "project-2",
               "action-project_new",
               "action-project_switch",
               "action-find_file",
               "action-agent_session_history"
             ]
    end

    test "an empty home still includes All sessions at the end of the focus order" do
      lp = home(recents: [])

      assert Launchpad.item_ids(lp, []) == [
               "action-project_find_file",
               "action-toggle_file_tree",
               "action-git_status",
               "action-project_switch",
               "action-agent_session_history"
             ]
    end

    test "a folder that is not a project offers the file tree first" do
      lp = home(project_root: "/tmp/notes", place: :folder)
      assert lp.focused_id == "action-toggle_file_tree"
    end
  end

  describe "activation resolution" do
    test "number keys select the recent collection for the current place" do
      project = home(recents: ["lib/a.ex"], projects: ["/other"])
      outside = home(project_root: nil, place: :outside, recents: ["a.ex"], projects: ["/other"])

      assert Launchpad.numbered_activation(project, 1) == {:edit, "/work/minga/lib/a.ex"}
      assert Launchpad.numbered_activation(project, 2) == nil
      assert Launchpad.numbered_activation(outside, 1) == {:open_project, "/other"}
    end

    test "IDs name their own collection and malformed or unoffered items do not resolve" do
      lp = home(recents: ["lib/a.ex"], projects: ["/other"])

      for {id, expected} <- [
            {"recent-+01", {:edit, "/work/minga/lib/a.ex"}},
            {"project-1", {:open_project, "/other"}},
            {"task-session-0", {:conversation, "session-0"}},
            {"task-session-37", {:conversation, "session-37"}},
            {"action-project_find_file", {:command, :project_find_file}},
            {"action-find_file", {:command, :find_file}},
            {"recent-0", nil},
            {"recent--1", nil},
            {"recent-9", nil},
            {"project-1x", nil},
            {"task-", nil},
            {"unknown", nil}
          ] do
        assert Launchpad.activation(lp, id) == expected
      end
    end
  end

  describe "move_focus/3" do
    test "moves over rows and tasks and clamps at the edges" do
      lp = home(recents: ["a.ex"])
      assert lp.focused_id == "recent-1"

      assert Launchpad.move_focus(lp, :prev, []).focused_id == "recent-1"
      assert Launchpad.move_focus(lp, :next, ["task-3"]).focused_id == "task-3"
      assert Launchpad.move_focus(lp, :last, []).focused_id == "action-agent_session_history"
    end

    test "gg goes to the first row" do
      lp = home(recents: ["a.ex"]) |> Launchpad.move_focus(:last, [])
      lp = lp |> Launchpad.press_g([]) |> Launchpad.press_g([])

      assert lp.focused_id == "recent-1"
      refute lp.pending_g?
    end

    test "blur_composer resets stale focus when the previously focused chat is no longer retained" do
      lp =
        home(recents: ["a.ex"], composer_focused?: true)
        |> Map.put(:focused_id, "task-trimmed")
        |> Launchpad.blur_composer(["task-kept"])

      refute lp.composer_focused?
      assert lp.focused_id == "recent-1"
    end

    test "numbered_activation_for_chat_ids ignores chats omitted from retained_chat_ids" do
      lp = home(recents: ["a.ex"])

      assert Launchpad.numbered_activation_for_chat_ids(lp, 1, ["task-c1"]) ==
               {:edit, "/work/minga/a.ex"}

      assert Launchpad.numbered_activation_for_chat_ids(lp, 2, ["task-c1"]) ==
               {:conversation, "c1"}

      assert Launchpad.numbered_activation_for_chat_ids(lp, 3, ["task-c1"]) == nil
    end
  end

  describe "new/1 reads the root" do
    test "a root with a project marker is a project, any other directory a folder", %{
      tmp_dir: dir
    } do
      project = Path.join(dir, "project")
      folder = Path.join(dir, "folder")
      File.mkdir_p!(project)
      File.mkdir_p!(folder)
      File.write!(Path.join(project, "mix.exs"), "")

      assert Launchpad.new(project_root: project, recents: [], git: nil).place == :project
      assert Launchpad.new(project_root: folder, recents: [], git: nil).place == :folder
      assert Launchpad.new(project_root: nil, projects: []).place == :outside
    end
  end

  describe "tasks/3" do
    alias MingaEditor.Agent.Tasks
    alias MingaEditor.Agent.UIState
    alias MingaEditor.State.Conversation

    defp followed(specs) do
      Enum.reduce(specs, {Tasks.new(), %{}}, fn {id, root}, {tasks, conversations} ->
        pid = start_supervised!({Minga.Test.StubServer, []}, id: id)
        conversation = Conversation.new(id, UIState.new(), root) |> Conversation.attach(pid)
        tasks = Tasks.follow(tasks, pid, 0, session_id: id, title: "Goal #{id}")
        {tasks, Map.put(conversations, id, conversation)}
      end)
    end

    defp listed(tasks, conversations, home),
      do: tasks |> Launchpad.tasks(conversations, home) |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    test "a project's home lists that project's tasks and tasks tied to no project" do
      {tasks, conversations} = followed([{"a", "/work/minga"}, {"b", "/work/other"}, {"c", nil}])

      assert listed(tasks, conversations, home([])) == ["a", "c"]
    end

    test "an aliased home lists the project's tasks and keeps its open path", %{tmp_dir: dir} do
      project = Path.join(dir, "project")
      alias_root = Path.join(dir, "alias")
      other = Path.join(project, "other")
      File.mkdir_p!(other)
      File.ln_s!(project, alias_root)
      {:ok, project_root} = Minga.Project.Root.canonical_path(project)
      {:ok, other_root} = Minga.Project.Root.canonical_path(other)

      {tasks, conversations} = followed([{"a", project_root}, {"b", other_root}])
      home = home(project_root: alias_root, recents: ["note.txt"])

      assert listed(tasks, conversations, home) == ["a"]
      assert home.root == alias_root
      assert Launchpad.numbered_activation(home, 1) == {:edit, Path.join(alias_root, "note.txt")}
    end

    test "remote task associations still use the original local tree spelling", %{tmp_dir: dir} do
      project = Path.join(dir, "project")
      alias_root = Path.join(dir, "alias")
      File.mkdir_p!(project)
      File.ln_s!(project, alias_root)
      {:ok, project_root} = Minga.Project.Root.canonical_path(project)

      {tasks, conversations} = followed([{"a", alias_root}, {"b", project_root}])

      conversations =
        Map.new(conversations, fn {id, conversation} ->
          remote = Conversation.RemoteSession.new("server", id)
          {id, Conversation.set_remote_session(conversation, remote)}
        end)

      assert listed(tasks, conversations, home(project_root: alias_root)) == ["a"]
    end

    test "outside a project every task is listed" do
      {tasks, conversations} = followed([{"a", "/work/minga"}, {"b", "/work/other"}])

      assert listed(tasks, conversations, home(project_root: nil, place: :outside)) == ["a", "b"]
    end

    test "a conversation that was opened and never prompted is not listed" do
      pid = start_supervised!({Minga.Test.StubServer, []})
      conversation = Conversation.new("unprompted", UIState.new(), "/work/minga")
      conversations = %{"unprompted" => Conversation.attach(conversation, pid)}

      tasks = Tasks.follow(Tasks.new(), pid, 0, session_id: "unprompted")

      assert listed(tasks, conversations, home([])) == []
    end

    test "a task with no matching conversation is not listed" do
      {tasks, _conversations} = followed([{"a", "/work/minga"}])

      assert listed(tasks, %{}, home([])) == []
    end
  end

  describe "mark_waiting/2" do
    test "marks the recent projects with unsaved text waiting, comparing canonical roots", %{
      tmp_dir: dir
    } do
      waiting = Path.join(dir, "waiting")
      clean = Path.join(dir, "clean")
      File.mkdir_p!(waiting)
      File.mkdir_p!(clean)
      outside = home(project_root: nil, place: :outside, projects: [waiting, clean])

      marked =
        Launchpad.mark_waiting(outside, [
          %{root: waiting <> "/", files: 2},
          %{root: nil, files: 1}
        ])

      assert Launchpad.waiting?(marked, waiting)
      refute Launchpad.waiting?(marked, clean)
    end
  end

  test "a cold project Home with no open buffer learns the repository's real status", %{
    tmp_dir: dir
  } do
    registry = :"home_git_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: registry})
    Minga.Events.subscribe(:git_status_changed, registry)
    Minga.Git.Stub.set_root(dir, dir)
    Minga.Git.Stub.set_branch(dir, "main")
    entry = %Minga.Git.StatusEntry{path: "lib/a.ex", status: :modified, staged: false}
    Minga.Git.Stub.set_status(dir, [entry])
    at = System.system_time(:second) - 7_500
    Minga.Git.Stub.set_head_commit(dir, String.duplicate("1", 40), "Fixture commit", at)

    on_exit(fn ->
      if pid = Minga.Git.Repo.lookup(dir) do
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end

      Minga.Git.Stub.clear(dir)
    end)

    launchpad =
      Launchpad.new(
        project_root: dir,
        place: :project,
        recents: ["lib/a.ex"],
        projects: [],
        events_registry: registry
      )

    assert_receive {:minga_event, :git_status_changed,
                    %Minga.Events.GitStatusEvent{
                      git_root: ^dir,
                      branch: "main",
                      entries: [^entry],
                      last_commit_at: ^at
                    } = event}

    expected = %{branch: "main", changed: 1, last_commit_at: at}
    assert Launchpad.accept_git(launchpad, event).git == expected

    assert Launchpad.new(project_root: dir, place: :project, recents: [], projects: []).git ==
             expected
  end

  describe "accept_git/2" do
    test "takes the branch and change count of the repository the root is in" do
      event = %Minga.Events.GitStatusEvent{
        git_root: "/work/minga",
        entries: [:a, :b],
        branch: "main",
        ahead: 0,
        behind: 0
      }

      assert Launchpad.accept_git(home([]), event).git == %{branch: "main", changed: 2}

      other = %{event | git_root: "/work/other"}
      assert Launchpad.accept_git(home([]), other).git == nil
    end
  end

  describe "readiness and model summary isolation" do
    test "isolated provider_opts ignores global ModelDiscovery shared snapshot" do
      options = start_supervised!({Minga.Config.Options, name: nil})

      state =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> then(fn st ->
          %{
            st
            | interaction: %{st.interaction | options_server: options},
              agent_connection: %{
                st.agent_connection
                | agent_provider_module: MingaAgent.Providers.Native,
                  agent_provider_opts: [
                    credential_opts: [env: %{}, credentials_reader: fn _ -> {:ok, %{}} end],
                    model_resolver_opts: [
                      inference_routes: :"isolated_routes_#{System.unique_integer([:positive])}",
                      models: [],
                      providers: []
                    ]
                  ]
              }
          }
        end)
        |> MingaEditor.State.enter_empty_state()

      assert {:none, "", ""} = Launchpad.home_summary(state, state.workspace.launchpad)
    end

    test "default_candidate/2 skips Apple and Codex OAuth candidates to match ModelResolver.default_selection/1" do
      apple =
        MingaAgent.ModelCandidate.new(
          MingaAgent.Test.ModelSelectionFixture.selection(
            request_provider: :apple,
            origin: {:local, "apple", "system"},
            route_id: "apple/system",
            model_id: "system",
            model_provider: "apple",
            display_name: "Apple Intelligence (On Device)",
            credential: :none
          ),
          [],
          nil
        )

      codex =
        MingaAgent.ModelCandidate.new(
          MingaAgent.Test.ModelSelectionFixture.selection(
            request_provider: :openai_codex,
            model_id: "gpt-5.4",
            model_provider: "openai",
            display_name: "GPT 5.4",
            credential:
              MingaAgent.ModelSelection.Credential.OAuth.new("acct-1", "/work/minga/oauth.json")
          ),
          [],
          nil
        )

      openai =
        MingaAgent.ModelCandidate.new(
          MingaAgent.Test.ModelSelectionFixture.selection(
            request_provider: :openai,
            model_id: "gpt-6.1-sol",
            model_provider: "openai",
            display_name: "GPT 6.1 Sol"
          ),
          [],
          nil
        )

      assert Launchpad.default_candidate([apple, codex]) == nil
      assert Launchpad.default_candidate([apple, codex, openai]) == openai
    end

    test "an unavailable selected Native model reports :none even when another Native provider is configured" do
      options = start_supervised!({Minga.Config.Options, name: nil})

      apple_selection =
        MingaAgent.Test.ModelSelectionFixture.selection(
          request_provider: :apple,
          origin: {:local, "apple", "system"},
          route_id: "apple/system",
          model_id: "system",
          model_provider: "apple",
          display_name: "Apple Intelligence (On Device)",
          credential: :none
        )

      state =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> then(fn st ->
          %{
            st
            | interaction: %{st.interaction | options_server: options},
              agent_connection: %{
                st.agent_connection
                | agent_provider_module: MingaAgent.Providers.Native,
                  agent_provider_opts: [
                    credential_opts: [
                      env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
                      credentials_reader: fn _ -> {:ok, %{}} end
                    ],
                    model_resolver_opts: [
                      inference_routes:
                        :"apple_unavail_routes_#{System.unique_integer([:positive])}",
                      apple_discovery: {:error, :unsupported},
                      models: [],
                      providers: []
                    ]
                  ]
              }
          }
        end)
        |> MingaEditor.State.enter_empty_state()
        |> MingaEditor.Commands.Launchpad.select_model(apple_selection)

      assert {:none, "", ""} = Launchpad.home_summary(state, state.workspace.launchpad)
      assert Launchpad.any_provider_ready?(state)
      assert Launchpad.unavailable_reason(state) =~ "Apple Intelligence is unavailable"
    end

    test "authoritative empty :shared snapshot keeps Home :none even if a contributed route reports :ready with models: []" do
      defmodule EmptyModelsRoute do
        @behaviour MingaAgent.InferenceRoute

        @impl true
        def models(_config), do: []

        @impl true
        def discover(_config, _cred), do: {{:ready, "acct"}, []}

        @impl true
        def stream(_req), do: {:error, :unused}

        @impl true
        def classify_error(_err), do: {:provider_error, "unused"}
      end

      registry = :"empty_models_routes_#{System.unique_integer([:positive])}"
      start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry})

      {:ok, reporter} =
        MingaAgent.InferenceRouteRegistry.register(registry,
          source: {:extension, :empty_models},
          id: "empty_models",
          module: EmptyModelsRoute,
          display_name: "Empty Models Route"
        )

      :ok =
        MingaAgent.InferenceRouteRegistry.report_status(registry, reporter, {:ready, "acct"})

      options = start_supervised!({Minga.Config.Options, name: nil})

      state =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> then(fn st ->
          %{
            st
            | interaction: %{st.interaction | options_server: options},
              agent_connection: %{
                st.agent_connection
                | agent_provider_module: MingaAgent.Providers.Native,
                  agent_provider_opts: [
                    shared_discovery_fn: fn -> {:ok, [], nil, nil} end,
                    model_resolver_opts: [
                      inference_routes: registry,
                      models: [],
                      providers: []
                    ]
                  ]
              }
          }
        end)
        |> MingaEditor.State.enter_empty_state()

      assert {:none, "", ""} = Launchpad.home_summary(state, state.workspace.launchpad)
      refute Launchpad.any_provider_ready?(state)
    end

    test "mismatched extension_lookup ID and inconsistent discovery/route snapshots cannot produce send_ready?: true with empty selected_model_opts" do
      defmodule InconsistentRouteFixture do
        @behaviour MingaAgent.InferenceRoute

        @impl true
        def models(config), do: Keyword.get(config, :models, [])

        @impl true
        def discover(_config, _cred), do: {:unknown, []}

        @impl true
        def stream(_req), do: {:error, :unused}

        @impl true
        def classify_error(_err), do: {:provider_error, "unused"}
      end

      options = start_supervised!({Minga.Config.Options, name: nil})
      other_id = "other-ext-#{System.unique_integer([:positive])}"
      other_source = {:extension, String.to_atom(other_id)}

      assert {:ok, reporter} =
               MingaAgent.ProviderRegistry.register_with_reporter(
                 id: other_id,
                 source: other_source,
                 module: Minga.Test.StubProvider,
                 display_name: "Other Ext"
               )

      on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(other_source) end)
      :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "signed in"})
      {:ok, other_entry} = MingaAgent.ProviderRegistry.cached_lookup(other_id)

      {:ok, _} = Minga.Config.Options.set(options, :agent_provider, "missing-ext")

      mismatched_state =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> then(fn st ->
          %{
            st
            | interaction: %{st.interaction | options_server: options},
              agent_connection: %{
                st.agent_connection
                | agent_provider_module: MingaAgent.Providers.Native,
                  agent_provider_opts: []
              }
          }
        end)
        |> MingaEditor.State.enter_empty_state()
        |> then(fn st ->
          cache = %{
            st.workspace.launchpad.readiness_cache
            | provider_id: "missing-ext",
              extension_lookup: {:ok, other_entry},
              extension_ready?: true,
              send_ready?: true,
              resolved_choice: {:provider, "missing-ext", "Other Ext"}
          }

          home = %{st.workspace.launchpad | readiness_cache: cache}
          %{st | workspace: MingaEditor.Session.State.set_launchpad(st.workspace, home)}
        end)

      refute Launchpad.send_ready?(mismatched_state)
      assert Launchpad.resolved_model_choice(mismatched_state) == nil
      assert MingaEditor.Commands.Launchpad.selected_model_opts(mismatched_state) == []

      assert Launchpad.unavailable_reason(mismatched_state) ==
               "missing-ext is no longer available."

      {:ok, _} = Minga.Config.Options.set(options, :agent_provider, :auto)

      inconsistent_native_cache =
        mismatched_state
        |> Launchpad.refresh_readiness()
        |> then(fn st ->
          cache = %{
            st.workspace.launchpad.readiness_cache
            | native?: true,
              send_ready?: true,
              resolved_choice: nil,
              provider_id: nil,
              extension_lookup: nil
          }

          home =
            %{st.workspace.launchpad | readiness_cache: cache}
            |> Launchpad.set_composer_text("Keep inconsistent draft")

          %{st | workspace: MingaEditor.Session.State.set_launchpad(st.workspace, home)}
        end)

      refute Launchpad.send_ready?(inconsistent_native_cache)
      assert Launchpad.resolved_model_choice(inconsistent_native_cache) == nil
      assert MingaEditor.Commands.Launchpad.selected_model_opts(inconsistent_native_cache) == []

      after_submit = MingaEditor.Commands.Launchpad.submit_composer(inconsistent_native_cache)
      assert after_submit.workspace.launchpad.composer_text == "Keep inconsistent draft"
      assert after_submit.conversations == %{}

      # Discovery returning a contributed candidate whose route status is :unknown must not become send_ready?.
      registry = :"inconsistent_routes_#{System.unique_integer([:positive])}"
      start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry})

      {:ok, _route_reporter} =
        MingaAgent.InferenceRouteRegistry.register(
          registry,
          source: {:extension, :inconsistent_route},
          id: "inconsistent_route",
          module: InconsistentRouteFixture,
          display_name: "Inconsistent Route"
        )

      contributed_candidate =
        MingaAgent.ModelCandidate.new(
          MingaAgent.Test.ModelSelectionFixture.selection(
            request_provider: :contributed,
            origin: {:contributed, "inconsistent_route", "m1"},
            route_id: "inconsistent_route/m1",
            model_id: "m1",
            model_provider: "inconsistent_route",
            provider_label: "Inconsistent Route",
            display_name: "Route Model",
            credential:
              MingaAgent.ModelSelection.Credential.RouteOwned.new("inconsistent_route", "acct")
          ),
          [],
          nil
        )

      unready_route_state =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> then(fn st ->
          %{
            st
            | interaction: %{st.interaction | options_server: options},
              agent_connection: %{
                st.agent_connection
                | agent_provider_module: MingaAgent.Providers.Native,
                  agent_provider_opts: [
                    shared_discovery_fn: fn -> {:ok, [contributed_candidate], nil, nil} end,
                    model_resolver_opts: [
                      inference_routes: registry,
                      models: [],
                      providers: []
                    ]
                  ]
              }
          }
        end)
        |> MingaEditor.State.enter_empty_state()
        |> Launchpad.refresh_readiness()

      refute Launchpad.send_ready?(unready_route_state)
      assert Launchpad.resolved_model_choice(unready_route_state) == nil
      assert MingaEditor.Commands.Launchpad.selected_model_opts(unready_route_state) == []

      # Refreshing readiness captures shared_discovery once so a changing fn cannot split send_ready? from opts.
      openai_candidate =
        MingaAgent.ModelCandidate.new(
          MingaAgent.Test.ModelSelectionFixture.selection(
            request_provider: :openai,
            model_id: "gpt-once",
            model_provider: "openai",
            display_name: "GPT Once"
          ),
          [],
          nil
        )

      counter = start_supervised!({Agent, fn -> 0 end}, id: :single_snapshot_counter)

      single_snapshot_state =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> then(fn st ->
          %{
            st
            | interaction: %{st.interaction | options_server: options},
              agent_connection: %{
                st.agent_connection
                | agent_provider_module: MingaAgent.Providers.Native,
                  agent_provider_opts: [
                    shared_discovery_fn: fn ->
                      n = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})

                      if n == 1,
                        do: {:ok, [openai_candidate], nil, nil},
                        else: {:ok, [], nil, nil}
                    end,
                    model_resolver_opts: [
                      inference_routes: registry,
                      models: [],
                      providers: []
                    ]
                  ]
              }
          }
        end)
        |> MingaEditor.State.enter_empty_state()

      assert Agent.get(counter, & &1) == 1
      assert Launchpad.send_ready?(single_snapshot_state) == true
      assert %MingaAgent.ModelSelection{} = Launchpad.resolved_model_choice(single_snapshot_state)

      assert [model: %MingaAgent.ModelSelection{}, provider_id: "native"] =
               MingaEditor.Commands.Launchpad.selected_model_opts(single_snapshot_state)
    end
  end
end
