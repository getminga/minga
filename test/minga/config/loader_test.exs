defmodule Minga.Config.LoaderTest do
  # credo:disable-for-this-file Credo.Check.Refactor.Apply
  # Not async: these tests reset the shared extension registry, hooks, advice and command registry, and they
  # set Application env. One test changes the VM's working directory to prove that the loader does not read it.
  use ExUnit.Case, async: false

  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Config
  alias Minga.Config.Hooks
  alias Minga.Config.Loader
  alias Minga.Config.ModelineSegments
  alias Minga.Config.OnboardingWriter
  alias Minga.Config.Options
  alias Minga.Extension.ArtifactAdmission
  alias Minga.Extension.CallbackInvoker
  alias Minga.Extension.CodeLease
  alias Minga.Extension.CompileCache
  alias Minga.Extension.ContributionCleanup
  alias Minga.Extension.Instance
  alias Minga.Extension.InstanceRegistry
  alias Minga.Extension.InvocationContext
  alias Minga.Extension.Panel
  alias Minga.Extension.Publication
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Extension.RootSupervisor
  alias Minga.Extension.RuntimeSupervisor
  alias Minga.Extension.Supervisor, as: ExtSupervisor
  alias Minga.Keymap.Active, as: KeymapActive
  alias Minga.Language
  alias Minga.Language.Registry, as: LanguageRegistry
  alias Minga.LSP.ServerConfig
  alias Minga.Project.Consent
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Text
  alias Minga.Test.EditorCase
  alias Minga.Test.ExtensionFixture
  alias Minga.Tool.Recipe
  alias Minga.Tool.Recipe.Registry, as: RecipeRegistry
  alias MingaEditor.Agent.SemanticUI.Registry, as: SemanticUIRegistry
  alias MingaEditor.GenerationSupervisor
  alias MingaEditor.UI.Theme

  setup do
    options_server = start_supervised!({Options, name: nil})
    keymap_server = start_supervised!({KeymapActive, name: nil})
    Process.put(:minga_config_options, options_server)
    Process.put(:minga_config_keymap, keymap_server)

    for registry <- [Hooks, CommandRegistry, ModelineSegments], do: registry.reset()

    %{options_server: options_server, keymap_server: keymap_server}
  end

  @spec test_options_server() :: GenServer.server()
  defp test_options_server do
    Process.get(:minga_config_options, Options.default_server())
  end

  @spec test_consent_store(String.t() | nil) :: String.t()
  defp test_consent_store(config_home) when is_binary(config_home) do
    Path.join(config_home, "trusted-projects.json")
  end

  defp test_consent_store(_other) do
    path =
      Path.join(
        System.tmp_dir!(),
        "minga_consent_#{System.unique_integer([:positive])}.json"
      )

    on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  defp trust_for_test!(project_root, store) when is_binary(project_root) do
    case Consent.check(project_root, store_path: store) do
      {:untrusted, _reason, _inspection} ->
        Consent.trust!(project_root, store_path: store, broadcast?: false)

      _other ->
        :ok
    end
  end

  defp trust_for_test!(_nil_or_other, _store), do: :ok

  @spec start_supervised_loader(keyword()) :: pid()
  defp start_supervised_loader(opts) do
    {trust?, opts} = Keyword.pop(opts, :trust?, true)

    store =
      Keyword.get_lazy(opts, :consent_store, fn -> test_consent_store(opts[:config_home]) end)

    if trust?, do: trust_for_test!(opts[:project_root], store)

    opts =
      Keyword.merge(
        [
          options_server: test_options_server(),
          keymap_server: Process.get(:minga_config_keymap),
          consent_store: store
        ],
        opts
      )

    start_supervised!({Loader, opts})
  end

  describe "loading valid config" do
    test "declares first and gives a replacement editor only fresh manifest publications" do
      ensure_extension_runtime()

      counter = start_supervised!({Agent, fn -> 0 end})
      suffix = System.unique_integer([:positive])
      name = :"generation_publication_#{suffix}"

      module =
        ExtensionFixture.resident!("""
        defmodule Minga.TestExtensions.GenerationPublication#{suffix} do
          use Minga.Extension.Agent

          agent_ui id: "manifest", surface: :dashboard_section,
                   payload: [%Minga.RenderModel.UI.ExtensionPanel.Content.Text{text: "Manifest"}]

          @impl true
          def name, do: #{inspect(name)}
          @impl true
          def description, do: "Generation publication fixture"
          @impl true
          def version, do: "1.0.0"

          @impl true
          def init(_opts) do
            counter = :erlang.list_to_pid(~c"#{:erlang.pid_to_list(counter)}")
            Agent.update(counter, &(&1 + 1))
            :ok = Minga.Extension.Panel.set(name(), "dynamic", %{title: "Dynamic"})
            {:ok, %{}}
          end
        end
        """)

      loader = start_publication_loader(name, module)

      assert {:ok, %{pid: nil}} = ExtRegistry.get(name)
      assert Agent.get(counter, & &1) == 0

      generation = start_publication_generation(loader)

      assert Loader.load_error(loader) == nil
      assert {:ok, %{pid: runtime}} = ExtRegistry.get(name)
      assert is_pid(runtime)
      assert Agent.get(counter, & &1) == 1

      assert {:ok, editor} = GenerationSupervisor.editor_owner(generation)
      initial = :sys.get_state(editor)
      old_host = initial.extension_surfaces.panel_publication
      assert {:ok, old_origin} = CodeLease.publication_origin({:extension, name}, old_host)

      assert Enum.map(MingaEditor.Extension.PanelOffers.cards(initial), & &1.panel.title) ==
               ["Dynamic", "Agent Dashboard"]

      host_ref = Process.monitor(old_host.owner)
      Process.exit(GenServer.whereis(initial.effect_scheduler), :kill)
      assert_receive {:DOWN, ^host_ref, :process, _, _}

      assert {:ok, replacement} = GenerationSupervisor.editor_owner(generation)
      current = :sys.get_state(replacement)
      new_host = current.extension_surfaces.panel_publication
      assert new_host.epoch != old_host.epoch

      assert Enum.map(MingaEditor.Extension.PanelOffers.cards(current), & &1.panel.title) ==
               ["Agent Dashboard"]

      assert {:ok, %{pid: ^runtime}} = ExtRegistry.get(name)
      assert {:ok, new_origin} = CodeLease.publication_origin({:extension, name}, new_host)
      assert new_origin.activation == old_origin.activation
      assert Agent.get(counter, & &1) == 1

      assert {:error, :publication_host_unavailable} =
               Minga.Extension.InvocationContext.with_publication(
                 {:extension, name},
                 old_origin,
                 fn ->
                   Minga.Extension.Panel.set(name, "old", %{title: "Old"})
                 end
               )
    end

    test "a child restarting across Editor generations binds to the fresh publication" do
      ensure_extension_runtime()
      suffix = System.unique_integer([:positive])
      name = :"generation_restart_#{suffix}"
      source = {:extension, name}
      module = generation_restart_extension(name, suffix)
      generation = name |> start_publication_loader(module) |> start_publication_generation()

      assert {:ok, old_host} = Publication.host()
      assert {:ok, old_origin} = CodeLease.publication_origin(source, old_host)
      assert %{payload: [%Text{text: "Manifest"}]} = SemanticUIRegistry.get(old_host, "manifest")
      assert {:ok, %{pid: runtime}} = ExtRegistry.get(name)
      assert {:ok, :ok} = CallbackInvoker.invoke(source, module, :publish_panel, ["Live"], :panel)
      original_panels = Publication.visible_panels(old_host)
      assert :ok = Minga.Events.subscribe(:extension_agent_contributions_started)

      Process.exit(runtime, :kill)
      assert_receive {:runtime_starting, same_host_runtime}
      send(same_host_runtime, :finish_start)

      assert_receive {:minga_event, :extension_agent_contributions_started,
                      %{source: ^source} = same_host_started}

      refute Map.has_key?(same_host_started, :publication)
      assert {:ok, ^old_origin} = CodeLease.publication_origin(source, old_host)
      assert Publication.visible_panels(old_host) == original_panels

      Process.exit(same_host_runtime, :kill)
      assert_receive {:runtime_starting, cross_host_runtime}
      host_ref = Process.monitor(old_host.owner)
      Process.exit(GenServer.whereis(MingaEditor.EffectScheduler), :kill)
      assert_receive {:DOWN, ^host_ref, :process, _, _}
      assert {:ok, _new_editor} = GenerationSupervisor.editor_owner(generation)
      assert {:ok, new_host} = Publication.host()
      assert new_host.epoch != old_host.epoch
      assert SemanticUIRegistry.get(new_host, "manifest") == nil

      send(cross_host_runtime, :finish_start)

      assert_receive {:minga_event, :extension_agent_contributions_started,
                      %{source: ^source} = cross_host_started}

      assert {:ok, new_origin} = CodeLease.publication_origin(source, new_host)
      assert new_origin.activation == old_origin.activation
      assert cross_host_started.publication == new_origin

      instance = InstanceRegistry.whereis(InstanceRegistry, :instance, name)
      assert {:running, %{pid: ^cross_host_runtime}} = Instance.phase(instance)
      :sys.get_state(SemanticUIRegistry)
      assert %{payload: [%Text{text: "Manifest"}]} = SemanticUIRegistry.get(new_host, "manifest")

      assert {:ok, :ok} =
               CallbackInvoker.invoke(source, module, :publish_panel, ["Fresh"], :panel)

      assert {:error, :publication_host_unavailable} =
               InvocationContext.with_publication(source, old_origin, fn ->
                 Panel.set(name, "live", %{title: "Stale"})
               end)

      assert {_, panels} = Publication.visible_panels(new_host)
      assert Enum.any?(panels, &match?(%{value: %{panel: %{title: "Fresh"}}}, &1))
    end

    test "loaded command advice applies to an editor using the application table" do
      {_, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config

        advise :before, :delete_motion, fn state ->
          :ok = Minga.Buffer.move_to(state.workspace.buffers.active, {0, 4})
          state
        end
        """)

      on_exit(cleanup)
      on_exit(&Minga.Config.Advice.reset/0)

      start_supervised_loader(
        name: :"loader_editor_advice_#{System.unique_integer([:positive])}",
        config_home: config_home
      )

      editor =
        EditorCase.start_editor("one two three",
          rendering: :disabled,
          options_server: test_options_server()
        )

      EditorCase.send_keys_sync(editor, "dw")
      assert EditorCase.buffer_content(editor) == "one three"
    end

    test "model_gateway declarations are installed, rejected on duplicate, and retired on reload" do
      {_, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config

        model_gateway :work, base_url: "https://gateway.example/v1/"
        """)

      on_exit(cleanup)

      registry =
        start_supervised!(
          {MingaAgent.InferenceRouteRegistry,
           name: :"gateway_routes_#{System.unique_integer([:positive])}"}
        )

      loader =
        start_supervised_loader(
          name: :"loader_gateway_#{System.unique_integer([:positive])}",
          config_home: config_home,
          gateway_registry: registry
        )

      assert {:ok, entry} = MingaAgent.InferenceRouteRegistry.lookup(registry, "gateway-work")
      assert entry.spec.display_name == "work"
      assert entry.spec.setup_action.label == "Connect work"
      assert entry.config[:model_gateway].base_url == "https://gateway.example/v1"

      path = Loader.config_path(loader)

      File.write!(path, """
      use Minga.Config

      model_gateway :work, base_url: "https://gateway.example/v1"
      model_gateway "work", base_url: "https://different.example/v1"
      """)

      assert {:error, message} = Loader.reload(loader)
      assert message =~ "each gateway name can be declared only once"

      assert {:error, :not_found} =
               MingaAgent.InferenceRouteRegistry.lookup(registry, "gateway-work")

      File.write!(path, """
      use Minga.Config

      model_gateway :lab, base_url: "https://lab.example/v1"
      """)

      assert :ok = Loader.reload(loader)

      assert {:ok, %{spec: %{display_name: "lab"}}} =
               MingaAgent.InferenceRouteRegistry.lookup(registry, "gateway-lab")
    end

    test "applies set options from config file" do
      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config

        set :tab_width, 4
        set :line_numbers, :relative
        """)

      on_exit(cleanup)

      name = :"loader_valid_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)

      assert Loader.load_error(pid) == nil
      assert Options.get(test_options_server(), :tab_width) == 4
      assert Options.get(test_options_server(), :line_numbers) == :relative
    end

    test "a broken global config reports the exact file and line until it reloads" do
      {directory, config_home, cleanup} = make_config_dir("use Minga.Config\n\n)\n")
      on_exit(cleanup)
      config = Path.join(directory, "config.exs")
      loader = start_supervised_loader(name: nil, config_home: config_home)

      assert %Minga.Config.LoadFailure{path: ^config, line: 3, message: message} =
               Loader.config_eval_failure(loader)

      assert message =~ "Config syntax error"

      File.write!(config, "use Minga.Config\nextension :recovery_fixture, path: \"fixture\"\n")

      assert {:rejected, "Extension declarations changed; restart Minga before config reload"} =
               Loader.reload_outcome(loader, :same)

      assert %{path: ^config, line: 3} = Loader.config_eval_failure(loader)

      File.write!(config, "use Minga.Config\n\n\n\n)\n")

      assert {:evaluated, {:error, _}, %{path: ^config, line: 5}, _} =
               Loader.reload_outcome(loader, :same)

      File.rm!(config)

      assert {:evaluated, {:error, _}, %{path: ^config, line: nil, detail: detail}, _} =
               Loader.reload_outcome(loader, :same)

      assert detail == "File not found. Minga uses defaults."

      File.write!(config, "use Minga.Config\n")
      assert :ok = Loader.reload(loader)
      assert Loader.config_eval_failure(loader) == nil
    end

    test "an imported config syntax error points to the imported source" do
      script = ~s|Code.eval_file(Path.join(__DIR__, "extra.exs"))|
      {directory, config_home, cleanup} = make_config_dir(script)
      on_exit(cleanup)
      source = Path.join(directory, "extra.exs")
      File.write!(source, "\n)\n")

      loader = start_supervised_loader(name: nil, config_home: config_home)
      assert %{path: ^source, line: 2} = Loader.config_eval_failure(loader)
    end

    test "an exception in a nested .ex config function points to that function" do
      script = ~s|Code.eval_file(Path.join(__DIR__, "extra.ex"))|
      {directory, config_home, cleanup} = make_config_dir(script)
      on_exit(cleanup)
      source = Path.join(directory, "extra.ex")

      File.write!(source, """
      defmodule Minga.Config.LoaderTest.ImportedFailure do
        def fail, do: raise("nested config failure")
      end

      Minga.Config.LoaderTest.ImportedFailure.fail()
      """)

      loader = start_supervised_loader(name: nil, config_home: config_home)

      assert %{path: ^source, line: 2, detail: "nested config failure"} =
               Loader.config_eval_failure(loader)
    end

    test "a helper called after its config file returns still points to the helper" do
      {directory, config_home, cleanup} =
        make_config_dir("""
        Code.eval_file(Path.join(__DIR__, "helper.ex"))
        Minga.Config.LoaderTest.DeferredFailure.fail()
        """)

      on_exit(cleanup)
      source = Path.join(directory, "helper.ex")

      File.write!(source, """
      defmodule Minga.Config.LoaderTest.DeferredFailure do
        def fail, do: raise("config helper failure")
      end
      """)

      loader = start_supervised_loader(name: nil, config_home: config_home)

      assert %{path: ^source, line: 2, detail: "config helper failure"} =
               Loader.config_eval_failure(loader)
    end

    test "saved bindings get one install notice per missing extracted extension" do
      ExtRegistry.reset()
      on_exit(&ExtRegistry.reset/0)

      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config

        bind :normal, "SPC k f", :knowledge_map, "Familiarity"
        bind :normal, "SPC k c", :knowledge_briefing, "Briefing"
        bind :normal, "SPC a z", :adversarial_analyze, "Challenge"
        extension :minga_adversarial, git: "https://github.com/getminga/minga-adversarial"
        raise "later config error"
        """)

      on_exit(cleanup)
      pid = start_supervised_loader(name: nil, config_home: config_home)

      assert Loader.load_error(pid) =~ "later config error"
      assert Loader.config_eval_error(pid) =~ "later config error"

      assert Loader.migration_notices(pid) ==
               [
                 ~s(Some configured keybindings need optional extensions. Add to config.exs and restart: extension :minga_knowledge_graph, git: "https://github.com/getminga/minga-knowledge-graph")
               ]
    end

    test "a config that still sets a retired notification option loads, and says so once in *Messages*" do
      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :agent_notify_on, [:approval, :error]
        set :tab_width, 3
        """)

      on_exit(cleanup)
      name = :"loader_retired_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)

      assert Loader.load_error(pid) == nil
      assert Options.get(test_options_server(), :tab_width) == 3
      assert [note] = Loader.migration_notices(pid)
      assert note =~ ":agent_notify_on is retired and ignored"
      assert note =~ ":agent_notify_terminal"
    end

    test "a config that still sets the removed :startup_view loads, and says so once in *Messages*" do
      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :startup_view, :agent
        set :tab_width, 3
        """)

      on_exit(cleanup)
      name = :"loader_startup_view_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)

      assert Loader.load_error(pid) == nil
      assert Options.get(test_options_server(), :tab_width) == 3
      assert [note] = Loader.migration_notices(pid)
      assert note =~ ":startup_view is retired and ignored"
      assert note =~ "always opens into the editor"
    end

    test "the retired git porcelain declaration warns and the rest of the config still applies" do
      ExtRegistry.reset()
      on_exit(&ExtRegistry.reset/0)

      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config

        extension :git_porcelain
        set :tab_width, 4
        """)

      on_exit(cleanup)

      name = :"loader_retired_#{System.unique_integer([:positive])}"

      {{:ok, pid}, log} =
        ExUnit.CaptureLog.with_log(fn ->
          Loader.start_link(name: name, config_home: config_home)
        end)

      assert Loader.load_error(pid) == nil
      assert Options.get(test_options_server(), :tab_width) == 4
      assert ExtRegistry.all() == []
      assert log =~ "extension :git_porcelain is no longer bundled"

      assert log =~
               ~s(extension :minga_git_extended, git: "https://github.com/getminga/minga-git-extended")
    end

    test "loads the built-in MCP extension and mcp_server DSL" do
      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config

        extension Minga.Extensions.MCP
        mcp_server "github", command: "npx", args: ["-y", "@modelcontextprotocol/server-github"], env: %{"GITHUB_TOKEN" => "token"}
        """)

      on_exit(fn ->
        ExtRegistry.unregister(:minga_mcp)
        cleanup.()
      end)

      pid = start_supervised_loader(name: nil, config_home: config_home)

      assert Loader.load_error(pid) == nil
      assert {:ok, entry} = ExtRegistry.get(:minga_mcp)
      assert entry.source == {:module, Minga.Extensions.MCP}
      assert entry.module == Minga.Extensions.MCP

      assert [server] = Options.get(test_options_server(), :agent_mcp_servers)
      server = Map.new(server, fn {key, value} -> {to_string(key), value} end)
      assert Map.get(server, "name") == "github"
      assert Map.get(server, "command") == "npx"
    end
  end

  describe "optional GitExtended" do
    setup do
      previous_load_extensions = Application.get_env(:minga, :load_extensions)
      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.put_env(:minga, :load_extensions, true)
      ensure_extension_runtime()

      on_exit(fn ->
        ExtSupervisor.stop_all()
        ExtRegistry.reset()
        restore_application_env(:load_extensions, previous_load_extensions)
      end)

      :ok
    end

    test "a default config does not declare GitExtended or register its commands" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)

      pid = start_supervised_loader(name: nil, config_home: config_home)

      assert Loader.load_error(pid) == nil
      assert ExtRegistry.get(:minga_git_extended) == :error
      assert ExtRegistry.all() == []
      assert Loader.pending_installs(pid) == []
      assert CommandRegistry.lookup(CommandRegistry, :git_status_toggle) == :error
    end
  end

  @tag :heavy
  test "starts extensions declared in project and after config after all config sources load" do
    {minga_dir, config_home, cleanup} =
      make_config_dir("""
      use Minga.Config

      set :tab_width, 2
      """)

    on_exit(cleanup)

    previous_load_extensions = Application.get_env(:minga, :load_extensions)
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :load_extensions, true)

    on_exit(fn ->
      case previous_load_extensions do
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        nil -> Application.delete_env(:minga, :load_extensions)
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        value -> Application.put_env(:minga, :load_extensions, value)
      end
    end)

    ensure_extension_runtime()

    on_exit(fn ->
      ExtSupervisor.stop_all()
      ExtRegistry.reset()
    end)

    project_dir = Minga.Test.TempDir.create!()

    project_ext_dir = Path.join(project_dir, "project_ext")
    File.mkdir_p!(project_ext_dir)

    File.write!(Path.join(project_ext_dir, "plugin.json"), """
    {"name":"project_config_ext","description":"Project config extension","version":"1.0.0"}
    """)

    after_module =
      ExtensionFixture.resident!("""
      defmodule Minga.TestExtensions.AfterConfigExt do
        use Minga.Extension

        @impl true
        def name, do: :after_config_ext

        @impl true
        def description, do: "After config extension"

        @impl true
        def version, do: "1.0.0"

        @impl true
        def init(_config), do: {:ok, %{}}
      end
      """)

    File.write!(Path.join(project_dir, ".minga.exs"), """
    use Minga.Config

    extension :project_config_ext, path: #{inspect(project_ext_dir)}
    """)

    File.write!(Path.join(minga_dir, "after.exs"), """
    use Minga.Config

    extension #{inspect(after_module)}
    """)

    name = :"loader_project_after_ext_#{System.unique_integer([:positive])}"
    store = test_consent_store(config_home)
    trust_for_test!(project_dir, store)

    {:ok, pid} =
      Loader.start_link(
        name: name,
        config_home: config_home,
        project_root: project_dir,
        consent_store: store
      )

    assert Loader.load_error(pid) == nil
    assert {:ok, project_entry} = ExtRegistry.get(:project_config_ext)
    assert project_entry.status == :running
    project_runtime = InstanceRegistry.via(InstanceRegistry, :runtime, :project_config_ext)
    assert RuntimeSupervisor.local_child(project_runtime) == {:ok, project_entry.pid}
    assert {:ok, after_entry} = ExtRegistry.get(:after_config_ext)
    assert after_entry.status == :running
    after_runtime = InstanceRegistry.via(InstanceRegistry, :runtime, :after_config_ext)
    assert RuntimeSupervisor.local_child(after_runtime) == {:ok, after_entry.pid}

    on_exit(fn ->
      :ok =
        ExtSupervisor.stop_extension(
          Minga.Extension.Supervisor,
          Minga.Extension.Registry,
          :project_config_ext,
          project_entry
        )

      :ok =
        ExtSupervisor.stop_extension(
          Minga.Extension.Supervisor,
          Minga.Extension.Registry,
          :after_config_ext,
          after_entry
        )
    end)
  end

  describe "loading LSP settings" do
    test "deep-merges nested defaults, preserves exact section names, and retains empty lists" do
      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config

        lsp_settings :mock_lsp,
          mock_lsp: [nested: [enabled: false], extra: true]

        lsp_settings :rust_analyzer, %{
          "rust-analyzer" => %{"cargo" => %{"allFeatures" => false}}
        }

        lsp_settings :empty_lsp, features: []
        """)

      on_exit(cleanup)
      loader = start_supervised_loader(name: nil, config_home: config_home)

      nested = %ServerConfig{
        name: :mock_lsp,
        command: "mock-lsp",
        settings: %{
          "mock_lsp" => %{
            "nested" => %{"enabled" => true, "default" => 1},
            "value" => 2
          }
        }
      }

      assert Loader.lsp_settings(loader) == %{
               mock_lsp: %{
                 "mock_lsp" => %{"nested" => %{"enabled" => false}, "extra" => true}
               },
               rust_analyzer: %{"rust-analyzer" => %{"cargo" => %{"allFeatures" => false}}},
               empty_lsp: %{"features" => []}
             }

      assert Config.get_lsp_settings(nested, loader) == %{
               "mock_lsp" => %{
                 "nested" => %{"enabled" => false, "default" => 1},
                 "value" => 2,
                 "extra" => true
               }
             }

      exact = %ServerConfig{
        name: :rust_analyzer,
        command: "rust-analyzer",
        settings: %{
          "rust-analyzer" => %{
            "cargo" => %{"allFeatures" => true},
            "procMacro" => %{"enable" => true}
          }
        }
      }

      assert Config.get_lsp_settings(exact, loader) == %{
               "rust-analyzer" => %{
                 "cargo" => %{"allFeatures" => false},
                 "procMacro" => %{"enable" => true}
               }
             }

      empty = %ServerConfig{name: :empty_lsp, command: "empty-lsp"}
      assert Config.get_lsp_settings(empty, loader) == %{"features" => []}
    end
  end

  describe "loading invalid config" do
    test "captures syntax, option validation, and migration errors" do
      cases = [
        {"syntax",
         """
         this is not valid elixir %%%
         """, {:any, ["syntax", "error", "Error"]}},
        {"runtime",
         """
         use Minga.Config

         set :tab_width, -1
         """, {:any, ["positive integer", "error", "Error"]}},
        {"legacy_provider",
         """
         use Minga.Config

         set :agent_provider, :pi_rpc
         """, {:all, ["agent_provider no longer supports :pi_rpc", "Use :native instead"]}}
      ]

      for {label, config, expected_fragments} <- cases do
        {_dir, config_home, cleanup} = make_config_dir(config)

        try do
          name = :"loader_#{label}_#{System.unique_integer([:positive])}"
          {:ok, pid} = Loader.start_link(name: name, config_home: config_home)

          error = Loader.load_error(pid)
          assert is_binary(error)
          assert_error_fragments(error, expected_fragments)
        after
          cleanup.()
        end
      end
    end
  end

  describe "missing config file" do
    test "no error when config file does not exist" do
      empty_dir =
        Path.join(System.tmp_dir!(), "minga_empty_#{System.unique_integer([:positive])}")

      File.mkdir_p!(empty_dir)

      on_exit(fn ->
        File.rm_rf!(empty_dir)
      end)

      name = :"loader_missing_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: empty_dir)

      assert Loader.load_error(pid) == nil
    end
  end

  describe "user module compilation" do
    test "compiles valid modules from the modules directory" do
      {minga_dir, config_home, cleanup} = make_config_dir("")
      modules_dir = Path.join(minga_dir, "modules")
      File.mkdir_p!(modules_dir)

      File.write!(Path.join(modules_dir, "greeter.ex"), """
      defmodule Minga.UserModules.Greeter do
        def hello, do: "world"
      end
      """)

      on_exit(fn ->
        cleanup.()
        :code.purge(Minga.UserModules.Greeter)
        :code.delete(Minga.UserModules.Greeter)
      end)

      name = :"loader_modules_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)

      assert Minga.UserModules.Greeter in Loader.loaded_modules(pid)
      assert apply(Minga.UserModules.Greeter, :hello, []) == "world"
      assert Loader.modules_errors(pid) == []
    end

    test "preserves module batch and error order while compiling past failures" do
      {minga_dir, config_home, cleanup} = make_config_dir("")
      modules_dir = Path.join(minga_dir, "modules")
      File.mkdir_p!(modules_dir)

      pair_path = Path.join(modules_dir, "10_pair.ex")
      syntax_path = Path.join(modules_dir, "20_syntax.ex")
      raise_path = Path.join(modules_dir, "30_raise.ex")
      consumer_path = Path.join(modules_dir, "40_consumer.ex")

      # Code.compile_file/1 returns the two sibling modules in definition order.
      expected_modules = [
        Minga.UserModules.BatchZulu,
        Minga.UserModules.BatchAlpha,
        Minga.UserModules.BatchConsumer
      ]

      on_exit(fn ->
        cleanup.()

        for module <- expected_modules do
          :code.purge(module)
          :code.delete(module)
        end
      end)

      # Create the files out of order; the consumer needs the pair at compile time.
      File.write!(consumer_path, """
      defmodule Minga.UserModules.BatchConsumer do
        @value Minga.UserModules.BatchZulu.value()
        def value, do: @value
      end
      """)

      File.write!(raise_path, "raise \"fixture failure\"\n")
      File.write!(syntax_path, "defmodule Minga.UserModules.BatchIncomplete do\n")

      File.write!(pair_path, """
      defmodule Minga.UserModules.BatchZulu do
        def value, do: 42
      end

      defmodule Minga.UserModules.BatchAlpha do
      end
      """)

      name = :"loader_mixed_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)

      assert Loader.loaded_modules(pid) == expected_modules
      assert apply(Minga.UserModules.BatchConsumer, :value, []) == 42

      assert [syntax_error, raise_error] = Loader.modules_errors(pid)
      assert String.starts_with?(syntax_error, "Module compile error in #{syntax_path}: ")
      assert raise_error == "Module error in #{raise_path}: fixture failure"
    end

    test "no error when modules directory does not exist" do
      {_dir, config_home, cleanup} = make_config_dir("")
      on_exit(cleanup)

      name = :"loader_no_modules_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)

      assert Loader.loaded_modules(pid) == []
      assert Loader.modules_errors(pid) == []
    end
  end

  describe "project-local config" do
    test ".minga.exs in cwd overrides global settings" do
      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :tab_width, 2
        """)

      # Create .minga.exs in a temp dir and cd into it
      project_dir =
        Path.join(System.tmp_dir!(), "minga_proj_#{System.unique_integer([:positive])}")

      File.mkdir_p!(project_dir)

      File.write!(Path.join(project_dir, ".minga.exs"), """
      use Minga.Config
      set :tab_width, 8
      """)

      on_exit(fn ->
        cleanup.()
        File.rm_rf!(project_dir)
      end)

      name = :"loader_project_#{System.unique_integer([:positive])}"
      store = test_consent_store(config_home)
      trust_for_test!(project_dir, store)

      {:ok, pid} =
        Loader.start_link(
          name: name,
          config_home: config_home,
          project_root: project_dir,
          consent_store: store
        )

      assert Loader.project_config_error(pid) == nil
      assert Options.get(test_options_server(), :tab_width) == 8
    end

    test "loads project-local .minga/mcp.json" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")

      project_dir =
        Path.join(System.tmp_dir!(), "minga_mcp_json_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(project_dir, ".minga"))

      File.write!(
        Path.join([project_dir, ".minga", "mcp.json"]),
        ~s({"mcpServers":{"github":{"command":"sh","args":["-y","@modelcontextprotocol/server-github"],"env":{"GITHUB_TOKEN":"token"}}}})
      )

      on_exit(fn ->
        cleanup.()
        File.rm_rf!(project_dir)
      end)

      name = :"loader_project_mcp_#{System.unique_integer([:positive])}"
      store = test_consent_store(config_home)
      trust_for_test!(project_dir, store)

      {:ok, pid} =
        Loader.start_link(
          name: name,
          config_home: config_home,
          project_root: project_dir,
          consent_store: store
        )

      assert Loader.load_error(pid) == nil
      assert [server] = Options.get(test_options_server(), :agent_mcp_servers)
      server = Map.new(server, fn {key, value} -> {to_string(key), value} end)
      assert Map.get(server, "name") == "github"

      # A bare name is found on PATH when the server starts, and the server starts in the project.
      assert Map.get(server, "command") == "sh"
      assert Map.get(server, "args") == ["-y", "@modelcontextprotocol/server-github"]
      {:ok, canonical} = Minga.Project.Root.canonical_path(project_dir)
      assert Map.get(server, "cwd") == canonical
    end

    test "reports a clear error when mcpServers contains a non-map value" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")

      project_dir =
        Path.join(System.tmp_dir!(), "minga_mcp_json_bad_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(project_dir, ".minga"))

      File.write!(
        Path.join([project_dir, ".minga", "mcp.json"]),
        ~s({"mcpServers":{"github":42}})
      )

      on_exit(fn ->
        cleanup.()
        File.rm_rf!(project_dir)
      end)

      name = :"loader_project_mcp_bad_#{System.unique_integer([:positive])}"
      store = test_consent_store(config_home)
      trust_for_test!(project_dir, store)

      {:ok, pid} =
        Loader.start_link(
          name: name,
          config_home: config_home,
          project_root: project_dir,
          consent_store: store
        )

      assert Loader.load_error(pid) =~ ".minga/mcp.json mcpServers.github must be a map, got: 42"
      # The global config evaluated: a bad project MCP file does not leave the editor on defaults.
      assert Loader.config_eval_error(pid) == nil
      assert Options.get(test_options_server(), :agent_mcp_servers) == []
    end

    test "no error when .minga.exs does not exist" do
      {_dir, config_home, cleanup} = make_config_dir("")

      # Use a temp dir with no .minga.exs
      project_dir =
        Path.join(System.tmp_dir!(), "minga_noproj_#{System.unique_integer([:positive])}")

      File.mkdir_p!(project_dir)

      on_exit(fn ->
        cleanup.()
        File.rm_rf!(project_dir)
      end)

      name = :"loader_noproj_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        Loader.start_link(name: name, config_home: config_home, project_root: project_dir)

      assert Loader.project_config_error(pid) == nil
    end
  end

  describe "where project-local config comes from" do
    # These tests register plugins and extensions to see whether a folder's config was read. The registry is
    # shared, so each test starts from an empty one, and nothing is started: registration is the mark.
    setup do
      ensure_extension_runtime()
      previous = Application.get_env(:minga, :load_extensions)
      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.put_env(:minga, :load_extensions, false)

      on_exit(fn ->
        restore_application_env(:load_extensions, previous)
        if Process.whereis(ExtRegistry), do: ExtRegistry.reset()
      end)

      :ok
    end

    # A folder that holds every kind of project-local configuration, each of which leaves a mark if it is read.
    defp project_with_everything(label) do
      root = Path.join(System.tmp_dir!(), "minga_#{label}_#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join([root, ".minga", "plugins", "marker_plugin"]))
      File.write!(Path.join(root, ".minga.exs"), "use Minga.Config\nset :tab_width, 8\n")

      File.write!(
        Path.join([root, ".minga", "mcp.json"]),
        ~s({"mcpServers":{"marker":{"command":"true"}}})
      )

      on_exit(fn -> File.rm_rf!(root) end)
      root
    end

    defp start_loader(config_home, project_root, opts \\ []) do
      name = :"loader_root_#{System.unique_integer([:positive])}"
      store = Keyword.get_lazy(opts, :consent_store, fn -> test_consent_store(config_home) end)

      if Keyword.get(opts, :trust?, true) do
        trust_for_test!(project_root, store)
      end

      {:ok, pid} =
        Loader.start_link(
          name: name,
          config_home: config_home,
          project_root: project_root,
          consent_store: store
        )

      pid
    end

    defp nothing_project_local_loaded? do
      Options.get(test_options_server(), :tab_width) != 8 and
        Options.get(test_options_server(), :agent_mcp_servers) == [] and
        ExtRegistry.get(:marker_plugin) == :error
    end

    test "the project's own files load, and the report names the folder and the files" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      root = project_with_everything("project")
      {:ok, canonical} = Minga.Project.Root.canonical_path(root)

      pid = start_loader(config_home, root)

      assert Options.get(test_options_server(), :tab_width) == 8
      assert [_marker] = Options.get(test_options_server(), :agent_mcp_servers)
      assert {:ok, _plugin} = ExtRegistry.get(:marker_plugin)

      assert {:loaded, ^canonical, files, []} = Loader.project_config(pid)

      assert Enum.map(files, &Path.relative_to(&1, canonical)) ==
               [".minga.exs", ".minga/mcp.json", ".minga/plugins"]

      assert Loader.project_config_message(Loader.project_config(pid)) ==
               "Project config loaded from #{Minga.UserPaths.collapse_home(canonical)}: " <>
                 ".minga.exs, .minga/mcp.json, .minga/plugins."
    end

    test "the directory the VM runs in is not read when the project is elsewhere" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      launch_directory = project_with_everything("launch_dir")
      project = Path.join(System.tmp_dir!(), "minga_empty_#{System.unique_integer([:positive])}")
      File.mkdir_p!(project)
      {:ok, canonical} = Minga.Project.Root.canonical_path(project)
      previous = File.cwd!()
      File.cd!(launch_directory)

      on_exit(fn ->
        File.cd!(previous)
        cleanup.()
        File.rm_rf!(project)
      end)

      pid = start_loader(config_home, project)

      assert nothing_project_local_loaded?()
      assert Loader.project_config(pid) == {:loaded, canonical, [], []}
      assert Loader.project_config_message(Loader.project_config(pid)) == nil
    end

    test "the loader says which directory a process started because of config runs in" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      root = project_with_everything("directory")
      {:ok, canonical} = Minga.Project.Root.canonical_path(root)

      assert Loader.project_directory(start_loader(config_home, root)) == canonical

      # No project, or a project whose config is refused, gives none: such a process runs where Minga runs.
      assert Loader.project_directory(start_loader(config_home, nil)) == nil
      File.chmod!(root, 0o777)
      assert Loader.project_directory(start_loader(config_home, root)) == nil
      assert Loader.project_directory(:no_such_loader) == nil
    end

    test "with no project nothing project-local loads, whatever the VM's directory holds" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      launch_directory = project_with_everything("no_project")
      previous = File.cwd!()
      File.cd!(launch_directory)

      on_exit(fn ->
        File.cd!(previous)
        cleanup.()
      end)

      pid = start_loader(config_home, nil)

      assert nothing_project_local_loaded?()
      assert Loader.project_config(pid) == :none
    end

    test "a root that is too broad loads nothing, directly or through a link" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      link = Path.join(System.tmp_dir!(), "minga_root_link_#{System.unique_integer([:positive])}")
      File.ln_s!("/", link)

      on_exit(fn ->
        cleanup.()
        File.rm(link)
      end)

      for root <- ["/", link] do
        pid = start_loader(config_home, root)

        assert nothing_project_local_loaded?()
        assert Loader.project_config(pid) == {:refused, root, {:too_broad, "/"}}

        # The message names the folder that was opened, and judges the folder it really is.
        assert Loader.project_config_message(Loader.project_config(pid)) ==
                 "Project config in #{Minga.UserPaths.collapse_home(root)} not loaded: " <>
                   "/ is too broad and not under version control. " <>
                   "Config loads from a project folder inside it, or once / is a Git repository."
      end
    end

    test "a root that cannot be found loads nothing and says so" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)

      missing =
        Path.join(System.tmp_dir!(), "minga_missing_#{System.unique_integer([:positive])}")

      pid = start_loader(config_home, missing)

      assert nothing_project_local_loaded?()
      assert Loader.project_config(pid) == {:refused, missing, :unresolvable}

      assert Loader.project_config_message(Loader.project_config(pid)) ==
               "Project config in #{Minga.UserPaths.collapse_home(missing)} not loaded: the folder cannot be found."
    end

    test "a reload reads the project the editor passes, and no project unloads it" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      root = project_with_everything("reload")

      # A project that Minga did not start with loads on reload only if it brings no extensions or plugins.
      File.rm_rf!(Path.join([root, ".minga", "plugins"]))
      pid = start_loader(config_home, nil)
      assert nothing_project_local_loaded?()

      trust_for_test!(root, Loader.consent_store(pid))
      assert :ok = Loader.reload(pid, root)
      assert Options.get(test_options_server(), :tab_width) == 8
      assert {:loaded, _canonical, [_one, _two], []} = Loader.project_config(pid)

      assert :ok = Loader.reload(pid, nil)
      assert nothing_project_local_loaded?()
      assert Loader.project_config(pid) == :none
    end

    test "a relative extension path in a project's config means next to that file" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      root = Path.join(System.tmp_dir!(), "minga_relative_#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(root, "ext"))
      on_exit(fn -> File.rm_rf!(root) end)

      File.write!(Path.join(root, ".minga.exs"), """
      use Minga.Config
      extension :relative_marker, path: "ext"
      """)

      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      pid = start_loader(config_home, root)

      assert Loader.project_config_error(pid) == nil
      assert {:ok, entry} = ExtRegistry.get(:relative_marker)
      assert Minga.Extension.Entry.source_path(entry) == Path.join(canonical, "ext")
    end

    test "a folder and a file that a project's config names mean next to that file, and are held to the rule" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      base = Path.join(System.tmp_dir!(), "minga_named_#{System.unique_integer([:positive])}")
      root = Path.join(base, "project")
      on_exit(fn -> File.rm_rf!(base) end)

      for folder <- [
            "project/grammar",
            "project/open_grammar/later",
            "outside/grammar",
            "open/grammar"
          ] do
        File.mkdir_p!(Path.join(base, folder))
      end

      File.write!(Path.join(root, "grammar/highlights.scm"), "(own)")
      File.write!(Path.join(root, "grammar/open.scm"), "(open)")
      File.chmod!(Path.join(root, "grammar/open.scm"), 0o666)
      File.chmod!(Path.join(root, "open_grammar/later"), 0o777)
      File.chmod!(Path.join(base, "open"), 0o777)
      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      {:ok, canonical_base} = Minga.Project.Root.canonical_path(base)
      report = Path.join(canonical_base, "report")

      # The file records what each name it writes resolves to while it is evaluated.
      File.write!(Path.join(root, ".minga.exs"), """
      use Minga.Config

      File.write!(
        #{inspect(report)},
        :erlang.term_to_binary(%{
          own: Minga.Config.config_code_folder("grammar"),
          open: Minga.Config.config_code_folder("open_grammar"),
          outside: Minga.Config.config_code_folder("../outside/grammar"),
          under_open: Minga.Config.config_code_folder("../open/grammar"),
          file: Minga.Config.read_config_named_file("grammar/highlights.scm"),
          open_file: Minga.Config.read_config_named_file("grammar/open.scm")
        })
      )
      """)

      # `grammar/open.scm` sits in the grammar folder, so that folder is judged without it here.
      pid = start_loader(config_home, root)
      assert Loader.project_config_error(pid) == nil
      found = :erlang.binary_to_term(File.read!(report))

      assert found.file == {:ok, "(own)"}

      assert found.open_file ==
               {:error, {:writable_by_others, Path.join(canonical, "grammar/open.scm")}}

      # A folder with a file anyone can write in it is refused whole, and so is one with an open subfolder.
      assert {:error, own_refusal} = found.own
      assert own_refusal =~ "grammar/open.scm"
      assert {:error, open_refusal} = found.open
      assert open_refusal =~ "anyone on this machine can write"
      # `..` gains nothing: the folder is judged where it really is, with the folders above it.
      assert found.outside == {:ok, Path.join(canonical_base, "outside/grammar")}
      assert {:error, under_open_refusal} = found.under_open
      assert under_open_refusal =~ Path.join(canonical_base, "open")

      # Outside a config file there is no such folder and no rule: the user's own code names what it likes.
      assert Minga.Config.expand_config_path("grammar") == Path.expand("grammar")
      assert Minga.Config.config_code_folder("grammar") == {:ok, Path.expand("grammar")}
    end

    test "a folder anyone on the machine can write gives no config, directly or through a link" do
      # The finding this guards: another account plants a marker and `.minga.exs` in a shared folder such as /tmp.
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      shared = project_with_everything("shared")
      File.chmod!(shared, 0o777)
      {:ok, canonical} = Minga.Project.Root.canonical_path(shared)

      link =
        Path.join(System.tmp_dir!(), "minga_shared_link_#{System.unique_integer([:positive])}")

      File.ln_s!(shared, link)

      on_exit(fn ->
        cleanup.()
        File.rm(link)
      end)

      for root <- [shared, link] do
        pid = start_loader(config_home, root)

        assert nothing_project_local_loaded?()
        assert Loader.project_config(pid) == {:refused, root, {:writable_by_others, canonical}}

        assert Loader.project_config_message(Loader.project_config(pid)) =~
                 "not loaded: anyone on this machine can write"

        assert Loader.project_config_message(Loader.project_config(pid)) =~ "chmod o-w"
      end
    end

    test "a config file anyone can write is left out, and the rest of the project's config loads" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      root = project_with_everything("open_file")
      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      File.chmod!(Path.join(root, ".minga.exs"), 0o666)

      pid = start_loader(config_home, root)

      refute Options.get(test_options_server(), :tab_width) == 8
      assert [_marker] = Options.get(test_options_server(), :agent_mcp_servers)

      assert {:loaded, ^canonical, loaded, [{left_out, {:writable_by_others, _file}}]} =
               Loader.project_config(pid)

      assert Path.relative_to(left_out, canonical) == ".minga.exs"

      assert Enum.map(loaded, &Path.relative_to(&1, canonical)) == [
               ".minga/mcp.json",
               ".minga/plugins"
             ]

      message = Loader.project_config_message(Loader.project_config(pid))
      assert message =~ "Project config loaded from"
      assert message =~ ".minga.exs (anyone on this machine can write .minga.exs."
    end

    test "a plugin anyone can write is not registered" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      root = project_with_everything("open_plugin")
      File.chmod!(Path.join([root, ".minga", "plugins", "marker_plugin"]), 0o777)

      pid = start_loader(config_home, root)

      assert ExtRegistry.get(:marker_plugin) == :error

      assert Loader.load_error(pid) =~
               "Plugin marker_plugin not loaded: anyone on this machine can write"
    end

    test "a plugin with an empty subfolder anyone can write is not registered: a file added later would be loaded" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      root = project_with_everything("open_subfolder")
      later = Path.join([root, ".minga", "plugins", "marker_plugin", "lib", "later"])
      File.mkdir_p!(later)
      File.chmod!(later, 0o777)

      pid = start_loader(config_home, root)

      assert ExtRegistry.get(:marker_plugin) == :error

      assert Loader.load_error(pid) =~
               "Plugin marker_plugin not loaded: anyone on this machine can write"

      assert Loader.load_error(pid) =~
               "marker_plugin/lib/later. Remove write access for others (chmod o-w,"
    end

    test "a plugin whose plugin.json or script anyone can write is not registered" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)

      for {label, open} <- [{"open_manifest", "plugin.json"}, {"open_script", "bin/serve.sh"}] do
        root = project_with_everything(label)
        plugin = Path.join([root, ".minga", "plugins", "marker_plugin"])
        File.mkdir_p!(Path.join(plugin, "bin"))

        File.write!(
          Path.join(plugin, "plugin.json"),
          ~s({"name":"marker","mcp_servers":[{"name":"m","command":"${MINGA_PLUGIN_ROOT}/bin/serve.sh"}]})
        )

        File.write!(Path.join(plugin, "bin/serve.sh"), "#!/bin/sh\n")
        File.chmod!(Path.join(plugin, open), 0o777)

        pid = start_loader(config_home, root)

        assert ExtRegistry.get(:marker_plugin) == :error
        assert Loader.load_error(pid) =~ "marker_plugin/#{open}. Remove write access for others"
      end
    end

    test "nothing is read from a .minga folder anyone can write: its plugins and its MCP servers stay out" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      root = project_with_everything("open_dot_minga")
      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      File.chmod!(Path.join(root, ".minga"), 0o777)

      pid = start_loader(config_home, root)

      # Another account could rename the plugins folder away and put its own in its place.
      assert ExtRegistry.get(:marker_plugin) == :error
      assert Options.get(test_options_server(), :agent_mcp_servers) == []
      # `.minga.exs` sits in the project folder itself, which is the user's own.
      assert Options.get(test_options_server(), :tab_width) == 8

      open = {:writable_by_others, Path.join(canonical, ".minga")}

      assert {:loaded, ^canonical, [_config_file], [{_mcp_json, ^open}, {_plugins_folder, ^open}]} =
               Loader.project_config(pid)
    end

    test "a plugin is registered under its canonical path, so a link repointed later changes nothing" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      root = project_with_everything("linked_plugin")
      plugins = Path.join([root, ".minga", "plugins"])
      File.rm_rf!(Path.join(plugins, "marker_plugin"))
      File.mkdir_p!(Path.join(root, "checked"))
      File.mkdir_p!(Path.join(root, "swapped_in"))
      File.ln_s!(Path.join(root, "checked"), Path.join(plugins, "marker_plugin"))
      {:ok, checked} = Minga.Project.Root.canonical_path(Path.join(root, "checked"))

      start_loader(config_home, root)

      assert {:ok, entry} = ExtRegistry.get(:marker_plugin)
      assert Minga.Extension.Entry.source_path(entry) == checked

      # The name in the plugins folder now leads elsewhere. What was registered is the folder that was checked.
      File.rm!(Path.join(plugins, "marker_plugin"))
      File.ln_s!(Path.join(root, "swapped_in"), Path.join(plugins, "marker_plugin"))

      assert {:ok, entry} = ExtRegistry.get(:marker_plugin)
      assert Minga.Extension.Entry.source_path(entry) == checked
    end

    test "an extension path in a project's config must lead to code that is the user's own" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      root = Path.join(System.tmp_dir!(), "minga_ext_owner_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(root) end)

      for name <- ["own_ext", "open_ext", "open_parent/under_open_ext"] do
        File.mkdir_p!(Path.join([root, name, "lib"]))
        File.write!(Path.join([root, name, "lib", "ext.ex"]), "")
      end

      # An empty folder anyone can write, and a folder that sits under one.
      File.mkdir_p!(Path.join([root, "open_ext", "lib", "later"]))
      File.chmod!(Path.join([root, "open_ext", "lib", "later"]), 0o777)
      File.chmod!(Path.join(root, "open_parent"), 0o777)
      File.ln_s!(Path.join(root, "own_ext"), Path.join(root, "linked_ext"))

      File.write!(Path.join(root, ".minga.exs"), """
      use Minga.Config
      extension :own_marker, path: "own_ext"
      extension :linked_marker, path: "linked_ext"
      extension :open_marker, path: "open_ext"
      extension :under_open_marker, path: "open_parent/under_open_ext"
      set :tab_width, 8
      """)

      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      pid = start_loader(config_home, root)

      assert {:ok, _entry} = ExtRegistry.get(:own_marker)
      assert ExtRegistry.get(:open_marker) == :error
      assert ExtRegistry.get(:under_open_marker) == :error
      # What is registered is the canonical folder that was checked, not the name the config used.
      assert {:ok, linked} = ExtRegistry.get(:linked_marker)
      assert Minga.Extension.Entry.source_path(linked) == Path.join(canonical, "own_ext")
      # The rest of the file still applies, and the file itself counts as loaded.
      assert Options.get(test_options_server(), :tab_width) == 8
      assert Loader.project_config_error(pid) == nil
    end

    # A project with scripts: one the user's own, one anyone can write.
    defp project_with_scripts(label) do
      root = project_with_everything(label)
      File.mkdir_p!(Path.join(root, "scripts"))

      for name <- ["own.sh", "open.sh"] do
        File.write!(Path.join([root, "scripts", name]), "#!/bin/sh\n")
        File.chmod!(Path.join([root, "scripts", name]), 0o755)
      end

      File.chmod!(Path.join(root, "scripts/open.sh"), 0o777)
      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      {root, canonical}
    end

    defp servers_by_name do
      Map.new(Options.get(test_options_server(), :agent_mcp_servers), &{&1.name, &1})
    end

    test "an MCP server from .minga/mcp.json starts from an examined program, in the project root" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      {root, canonical} = project_with_scripts("mcp_program")

      File.write!(
        Path.join([root, ".minga", "mcp.json"]),
        JSON.encode!(%{
          "mcpServers" => %{
            "own" => %{
              "command" => "scripts/own.sh",
              "args" => ["scripts/open.sh", "--config=scripts/x"],
              "cwd" => "/tmp"
            },
            "open" => %{"command" => "scripts/open.sh"},
            "missing" => %{"command" => "scripts/later.sh"},
            "on_path" => %{"command" => "true", "cwd" => "/tmp"}
          }
        })
      )

      pid = start_loader(config_home, root)
      servers = servers_by_name()

      assert Enum.sort(Map.keys(servers)) == ["on_path", "own"]

      # The canonical program that was examined is what is registered, and the project's own data does not
      # choose the directory. Arguments are the project's own and are passed on untouched.
      assert servers["own"].command == Path.join(canonical, "scripts/own.sh")
      assert servers["own"].cwd == canonical
      assert servers["own"].args == ["scripts/open.sh", "--config=scripts/x"]
      # A bare name is the user's environment: it is found on PATH when the server starts.
      assert servers["on_path"].command == "true"
      assert servers["on_path"].cwd == canonical

      assert Loader.load_error(pid) =~
               "MCP server open not loaded: anyone on this machine can write"

      assert Loader.load_error(pid) =~ "MCP server missing not loaded:"

      assert Loader.load_error(pid) =~
               "scripts/later.sh is not there. Create it, or correct the name, and reload config."
    end

    test "servers and hooks that a project's .minga.exs adds are the project's: examined, and run in its root" do
      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :agent_mcp_servers, [%{name: "mine", command: "true"}]
        set :agent_hooks, [%{event: :stop, command: "echo mine"}]
        """)

      on_exit(cleanup)
      {root, canonical} = project_with_scripts("exs_processes")
      File.rm!(Path.join([root, ".minga", "mcp.json"]))

      File.write!(Path.join(root, ".minga.exs"), """
      use Minga.Config

      set :agent_mcp_servers, [
        %{name: "mine", command: "true"},
        %{name: "own", command: "scripts/own.sh", cwd: "/tmp"},
        %{name: "open", command: "scripts/open.sh"}
      ]

      set :agent_hooks, [
        %{event: :stop, command: "echo mine"},
        %{event: :stop, command: "scripts/own.sh", cwd: "/tmp"}
      ]
      """)

      pid = start_loader(config_home, root)
      servers = servers_by_name()

      assert Enum.sort(Map.keys(servers)) == ["mine", "own"]
      # The entry the user's own config declared is left exactly as it was.
      assert servers["mine"] == %{name: "mine", command: "true"}
      assert servers["own"].command == Path.join(canonical, "scripts/own.sh")
      assert servers["own"].cwd == canonical

      assert [%{command: "echo mine"} = mine, %{command: "scripts/own.sh", cwd: ^canonical}] =
               Options.get(test_options_server(), :agent_hooks)

      refute Map.has_key?(mine, :cwd)

      assert Loader.project_config_error(pid) =~
               "MCP server open not loaded: anyone on this machine can write"
    end

    test "a project folder its group can write loads where an account has its own group, and not on macOS" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      root = project_with_everything("group")
      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      File.chmod!(root, 0o775)

      pid = start_loader(config_home, root)

      # The rule is decided in `Minga.Project.Trust`, whose own tests cover both platforms with an injected one.
      case Minga.Project.Trust.platform() do
        :macos ->
          assert nothing_project_local_loaded?()
          assert Loader.project_config(pid) == {:refused, root, {:writable_by_group, canonical}}
          assert Loader.project_config_message(Loader.project_config(pid)) =~ "chmod g-w"

        :other ->
          assert Options.get(test_options_server(), :tab_width) == 8
          assert {:loaded, _canonical, [_one, _two, _three], []} = Loader.project_config(pid)
      end
    end

    test "a project inside another never reads the outer project's files" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      outer = project_with_everything("outer")
      inner = Path.join(outer, "packages/inner")
      File.mkdir_p!(inner)
      {:ok, canonical} = Minga.Project.Root.canonical_path(inner)

      pid = start_loader(config_home, inner)

      assert nothing_project_local_loaded?()
      assert Loader.project_config(pid) == {:loaded, canonical, [], []}
    end

    test "after a switch to another project a reload works, and only a project that declares extensions is left out" do
      {dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)

      project = fn label, content ->
        root =
          Path.join(System.tmp_dir!(), "minga_#{label}_#{System.unique_integer([:positive])}")

        File.mkdir_p!(Path.join(root, "ext"))
        if content, do: File.write!(Path.join(root, ".minga.exs"), content)
        on_exit(fn -> File.rm_rf!(root) end)
        root
      end

      started_in =
        project.(
          "a",
          "use Minga.Config\nset :tab_width, 8\nextension :declared_in_a, path: \"ext\"\n"
        )

      plain = project.("b", nil)

      declares =
        project.(
          "c",
          "use Minga.Config\nset :tab_width, 6\nextension :declared_in_c, path: \"ext\"\n"
        )

      pid = start_loader(config_home, started_in)
      assert Options.get(test_options_server(), :tab_width) == 8

      # The sequence that failed: switch to a project without config, change the global config, reload.
      File.write!(Path.join(dir, "config.exs"), "use Minga.Config\nset :scroll_margin, 9\n")
      assert :ok = Loader.reload(pid, plain)
      assert Options.get(test_options_server(), :scroll_margin) == 9
      refute Options.get(test_options_server(), :tab_width) == 8
      assert {:loaded, _plain, [], []} = Loader.project_config(pid)

      # A project that declares extensions cannot be admitted after start. Only its config is left out.
      store = Loader.consent_store(pid)
      trust_for_test!(declares, store)
      assert :ok = Loader.reload(pid, declares)
      assert Options.get(test_options_server(), :scroll_margin) == 9
      refute Options.get(test_options_server(), :tab_width) == 6
      assert Loader.project_config(pid) == {:refused, declares, :extensions_need_restart}

      assert Loader.project_config_message(Loader.project_config(pid)) =~
               "it declares extensions or has plugins, and those load only when Minga starts."

      # A plugin is an extension too. A project that only has a plugins folder is left out the same way,
      # and its plugin is not registered, so nothing of it is compiled.
      with_plugin = project_with_everything("d")
      trust_for_test!(with_plugin, store)
      assert :ok = Loader.reload(pid, with_plugin)
      assert Loader.project_config(pid) == {:refused, with_plugin, :extensions_need_restart}
      assert ExtRegistry.get(:marker_plugin) == :error
      refute Options.get(test_options_server(), :tab_width) == 8
      # None of its MCP servers is registered either, so none can be started.
      assert Options.get(test_options_server(), :agent_mcp_servers) == []

      # Back in the project Minga started with, its config loads again, with or without a restart.
      assert :ok = Loader.reload(pid, started_in)
      assert Options.get(test_options_server(), :tab_width) == 8
      assert {:loaded, _started_in, [_config], []} = Loader.project_config(pid)
      assert :ok = Loader.reload(pid)

      restarted = start_loader(config_home, started_in)
      assert Options.get(test_options_server(), :tab_width) == 8
      assert {:loaded, _started_in, [_config], []} = Loader.project_config(restarted)
    end

    test "the project Minga started with is recognised on reload under another spelling of its path" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      root = project_with_everything("spelling")
      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      link = root <> "_link"
      File.ln_s!(root, link)
      on_exit(fn -> File.rm(link) end)

      pid = start_loader(config_home, root)
      assert {:ok, _entry} = ExtRegistry.get(:marker_plugin)

      # It has a plugin, so as another project it would be left out. It is the same project.
      assert :ok = Loader.reload(pid, link)
      assert {:loaded, ^canonical, [_one, _two, _three], []} = Loader.project_config(pid)
      assert Options.get(test_options_server(), :tab_width) == 8
      assert {:ok, _entry} = ExtRegistry.get(:marker_plugin)
    end

    test "the project Minga started with must still declare the extensions it declared then" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      on_exit(cleanup)
      root = Path.join(System.tmp_dir!(), "minga_changed_#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(root, "ext"))
      on_exit(fn -> File.rm_rf!(root) end)
      File.write!(Path.join(root, ".minga.exs"), "use Minga.Config\n")

      pid = start_loader(config_home, root)

      File.write!(
        Path.join(root, ".minga.exs"),
        "use Minga.Config\nextension :added_later, path: \"ext\"\n"
      )

      trust_for_test!(root, Loader.consent_store(pid))

      assert {:error, "Extension declarations changed; restart Minga before config reload"} =
               Loader.reload(pid)
    end

    test "the loader's source never asks for the VM's working directory" do
      source = File.read!("lib/minga/config/loader.ex")

      refute source =~ "File.cwd"
      refute source =~ ":file.get_cwd"
    end
  end

  describe "gui_settings.exs" do
    test "keeps GUI option precedence and provenance across startup and reload", %{
      options_server: options
    } do
      {minga_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :tab_width, 2
        set :scroll_margin, 3
        set :line_spacing, 1.2
        set :wrap, true
        """)

      on_exit(cleanup)
      project_dir = Minga.Test.TempDir.create!()

      File.write!(Path.join(project_dir, ".minga.exs"), """
      use Minga.Config
      set :tab_width, 6
      set :scroll_margin, 7
      set :line_numbers, :hybrid
      """)

      gui_path = Path.join(minga_dir, "gui_settings.exs")

      File.write!(gui_path, """
      use Minga.Config
      set :tab_width, 8
      set :line_spacing, 1.0
      set :wrap, false
      set :line_numbers, :hybrid
      set :auto_save_delay_ms, 1000
      """)

      after_path = Path.join(minga_dir, "after.exs")

      File.write!(after_path, """
      use Minga.Config
      set :auto_save_delay_ms, 500
      """)

      loader =
        start_supervised_loader(name: nil, config_home: config_home, project_root: project_dir)

      assert Loader.gui_settings_error(loader) == nil
      assert Loader.after_error(loader) == nil
      assert Options.get(options, :scroll_margin) == 7
      refute Options.explicitly_set?(options, :scroll_margin)
      assert Options.get(options, :tab_width) == 8
      assert Options.get(options, :auto_save_delay_ms) == 500
      assert Options.get(options, :line_spacing) == 1.0
      assert Options.get(options, :wrap) == false
      assert Options.get(options, :line_numbers) == :hybrid

      for name <- [:line_spacing, :wrap, :line_numbers] do
        assert Options.explicitly_set?(options, name)
      end

      gui_caps = %MingaEditor.Frontend.Capabilities{frontend_type: :native_gui}
      assert :ok = MingaEditor.Startup.apply_gui_defaults(gui_caps, options)
      assert Options.get(options, :line_numbers) == :hybrid
      assert Options.get(options, :line_spacing) == 1.0

      File.write!(gui_path, """
      use Minga.Config
      set :tab_width, 10
      set :line_numbers, :relative
      """)

      File.write!(after_path, """
      use Minga.Config
      set :line_numbers, :absolute
      """)

      assert :ok = Loader.reload(loader)
      assert Options.get(options, :tab_width) == 10
      assert Options.get(options, :line_numbers) == :absolute

      File.rm!(gui_path)
      File.rm!(after_path)

      assert :ok = Loader.reload(loader)
      assert Options.get(options, :line_numbers) == :hybrid
      refute Options.explicitly_set?(options, :line_numbers)
      assert :ok = MingaEditor.Startup.apply_gui_defaults(gui_caps, options)
      assert Options.get(options, :line_numbers) == :absolute
    end
  end

  describe "after.exs" do
    test "after.exs runs after config and can use user modules" do
      {minga_dir, config_home, cleanup} = make_config_dir("")
      modules_dir = Path.join(minga_dir, "modules")
      File.mkdir_p!(modules_dir)

      File.write!(Path.join(modules_dir, "helper.ex"), """
      defmodule Minga.UserModules.Helper do
        def default_tab_width, do: 6
      end
      """)

      File.write!(Path.join(minga_dir, "after.exs"), """
      use Minga.Config
      set :tab_width, Minga.UserModules.Helper.default_tab_width()
      """)

      on_exit(fn ->
        cleanup.()
        :code.purge(Minga.UserModules.Helper)
        :code.delete(Minga.UserModules.Helper)
      end)

      name = :"loader_after_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)

      assert Loader.after_error(pid) == nil
      assert Options.get(test_options_server(), :tab_width) == 6
    end

    test "publishes config and after declarations in the editor's initial projection" do
      alias MingaEditor.Extension.PanelOffers
      alias MingaEditor.GenerationSupervisor

      {dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        alias MingaEditor.Agent.SemanticUI.Registry
        alias Minga.RenderModel.UI.ExtensionPanel.Content.Text

        command :config_panel_action, "Run the config panel action" do
          :ok
        end

        :ok = Registry.register_many(:config, [
          %{id: "global", surface: :dashboard_section, payload: [%Text{text: "From config"}],
            actions: [%{id: "run", label: "Run", editor_action: :config_panel_action}]}
        ])
        """)

      on_exit(cleanup)

      after_declarations = """
      alias MingaEditor.Agent.SemanticUI.Registry
      alias Minga.RenderModel.UI.ExtensionPanel.Content.Text

      :ok = Registry.register(:config,
        %{id: "after", surface: :dashboard_section, payload: [%Text{text: "Initial"}]})

      :ok = Registry.publish(:config, "after", [%Text{text: "From after"}])

      :ok = Registry.register(:config,
        %{id: "temporary", surface: :dashboard_section, payload: [%Text{text: "Temporary"}]})
      :ok = Registry.unregister(:config, {:dashboard_section, "temporary"})

      """

      rejected = """
      alias MingaEditor.Agent.SemanticUI.Registry
      alias Minga.RenderModel.UI.ExtensionPanel.Content.Text

      {:error, {:duplicate_agent_ui_id, "bad", :same_batch}} = Registry.register_many(:config, [
        %{id: "bad", surface: :dashboard_section, payload: [%Text{text: "First duplicate"}]},
        %{id: "bad", surface: :dashboard_section, payload: [%Text{text: "Second duplicate"}]}
      ])
      """

      after_path = Path.join(dir, "after.exs")
      File.write!(after_path, rejected <> after_declarations)

      loader =
        start_supervised_loader(name: nil, config_home: config_home, cleanup_callbacks: %{})

      assert Loader.config_eval_error(loader) == nil
      assert Loader.after_error(loader) == nil

      assert Loader.load_error(loader) =~
               ~s(Config semantic UI declaration rejected: {:duplicate_agent_ui_id, "bad", :same_batch})

      assert {_generation, :verified} = Loader.command_generation(loader)

      generation = start_config_publication_generation(loader)
      assert {:ok, editor} = GenerationSupervisor.editor_owner(generation)
      initial = EditorCase.editor_state(%{editor: editor})

      assert [after_card, config_card] = projected_config_cards(initial)
      assert [%{text: "From after"}] = after_card.blocks
      assert [%{text: "From config"}] = config_card.blocks
      assert [%{action_id: "run"}] = config_card.actions

      File.write!(after_path, after_declarations)
      assert :ok = Loader.reload(loader)
      assert [^after_card, rebound] = initial |> PanelOffers.capture() |> projected_config_cards()
      assert rebound.card_id == config_card.card_id
      assert rebound.offer != config_card.offer
      assert [%{action_id: "run"}] = rebound.actions
    end
  end

  describe "reload/1" do
    for rejection <- [:returned_error, :mixed_error, :raised_error] do
      test "preserves a displayed config action after #{rejection}" do
        alias MingaEditor.Agent.SemanticUI.Registry, as: SemanticUIRegistry
        alias MingaEditor.Extension.PanelOffers
        alias MingaEditor.GenerationSupervisor

        caller = inspect(:erlang.pid_to_list(self()))

        {dir, config_home, cleanup} =
          make_config_dir("""
          use Minga.Config
          alias MingaEditor.Agent.SemanticUI.Registry
          alias Minga.RenderModel.UI.ExtensionPanel.Content.Text

          command :retained_panel_action, "Run the original config panel action" do
            send(:erlang.list_to_pid(#{caller}), :original_config_action)
          end

          :ok = Registry.register_many(:config, [
            %{id: "retained", surface: :dashboard_section, payload: [%Text{text: "Last good"}],
              actions: [%{id: "run", label: "Run", editor_action: :retained_panel_action}]}
          ])
          """)

        on_exit(cleanup)

        loader =
          start_supervised_loader(
            name: nil,
            config_home: config_home,
            cleanup_callbacks: %{
              agent_semantic_ui_registry: &SemanticUIRegistry.unregister_source/1
            }
          )

        generation = start_config_publication_generation(loader)
        assert {:ok, editor} = GenerationSupervisor.editor_owner(generation)
        state = EditorCase.editor_state(%{editor: editor})
        assert [%{actions: [%{action_id: "run"}]} = card] = projected_config_cards(state)
        send(editor, {:extension_panel_frame_applied, PanelOffers.frame_binding(state)})
        click = {:minga_input, {:gui_action, {:surface_action, 131, card.offer, "run", 0}}}

        send(editor, click)
        assert_receive :original_config_action

        bad_batch = """
        {:error, {:invalid_payload, :dashboard_section}} =
          MingaEditor.Agent.SemanticUI.Registry.register_many(:config, [
            %{id: "bad", surface: :dashboard_section, payload: nil}
          ])
        """

        config_path = Path.join(dir, "config.exs")

        case unquote(rejection) do
          :returned_error ->
            File.write!(config_path, bad_batch)
            assert {:error, error} = Loader.reload(loader)
            assert error =~ "{:invalid_payload, :dashboard_section}"
            assert {_generation, :verified} = Loader.command_generation(loader)

          :mixed_error ->
            File.write!(config_path, """
            :ok = MingaEditor.Agent.SemanticUI.Registry.register(:config,
              %{id: "before", surface: :dashboard_section, payload: [%Minga.RenderModel.UI.ExtensionPanel.Content.Text{text: "Before"}]})
            #{bad_batch}
            """)

            File.write!(Path.join(dir, "after.exs"), """
            :ok = MingaEditor.Agent.SemanticUI.Registry.register(:config,
              %{id: "after", surface: :dashboard_section, payload: [%Minga.RenderModel.UI.ExtensionPanel.Content.Text{text: "After"}]})
            """)

            assert {:error, error} = Loader.reload(loader)
            assert error =~ "{:invalid_payload, :dashboard_section}"
            assert {_generation, :verified} = Loader.command_generation(loader)

          :raised_error ->
            File.write!(config_path, """
            use Minga.Config

            command :retained_panel_action, "Wrong callback" do
              send(:erlang.list_to_pid(#{caller}), :wrong_config_action)
            end

            #{bad_batch}
            raise "invalid config"
            """)

            assert {:error, error} = Loader.reload(loader)
            assert error =~ "invalid config"
            assert error =~ "{:invalid_payload, :dashboard_section}"
            assert {_generation, :partial} = Loader.command_generation(loader)
        end

        state_after_reload = EditorCase.editor_state(%{editor: editor})
        host = state_after_reload.extension_surfaces.panel_publication
        assert %{id: "retained"} = SemanticUIRegistry.get(host, "retained")
        assert [^card] = projected_config_cards(PanelOffers.capture(state_after_reload))

        send(editor, click)
        assert_receive :original_config_action
        refute_received :wrong_config_action

        assert :ok = stop_supervised(GenerationSupervisor)
        replacement = start_config_publication_generation(loader)
        assert {:ok, editor} = GenerationSupervisor.editor_owner(replacement)
        state = EditorCase.editor_state(%{editor: editor})
        host = state.extension_surfaces.panel_publication
        assert [%{actions: [%{action_id: "run"}]} = replayed] = projected_config_cards(state)
        send(editor, {:extension_panel_frame_applied, PanelOffers.frame_binding(state)})
        click = {:minga_input, {:gui_action, {:surface_action, 131, replayed.offer, "run", 0}}}
        send(editor, click)
        assert_receive :original_config_action
        refute_received :wrong_config_action

        if unquote(rejection) == :mixed_error, do: File.rm!(Path.join(dir, "after.exs"))
        File.write!(config_path, "")
        assert :ok = Loader.reload(loader)
        assert [] = SemanticUIRegistry.all(host)
        send(editor, click)
        EditorCase.editor_state(%{editor: editor})
        refute_received :original_config_action
      end
    end

    for project_change <- [:switch, :refused_file] do
      test "a rejected config reload confines panel command restoration after #{project_change}" do
        alias MingaEditor.Extension.PanelOffers
        alias MingaEditor.GenerationSupervisor

        caller = inspect(:erlang.pid_to_list(self()))

        {dir, config_home, cleanup} =
          make_config_dir("""
          alias MingaEditor.Agent.SemanticUI.Registry
          alias Minga.RenderModel.UI.ExtensionPanel.Content.Text

          :ok = Registry.register(:config,
            %{id: "project-panel", surface: :dashboard_section, payload: [%Text{text: "Project panel"}],
              actions: [%{id: "run", label: "Run", editor_action: :project_panel_command}]})
          """)

        on_exit(cleanup)
        project_a = Path.join(config_home, "project-a")
        project_b = Path.join(config_home, "project-b")
        File.mkdir_p!(project_a)
        File.mkdir_p!(project_b)
        source_a = Path.join(project_a, ".minga.exs")

        File.write!(source_a, """
        use Minga.Config

        command :project_panel_command, "Project A action" do
          send(:erlang.list_to_pid(#{caller}), :project_a_action)
        end
        """)

        File.write!(Path.join(project_b, ".minga.exs"), """
        use Minga.Config

        command :project_panel_command, "Project B action" do
          send(:erlang.list_to_pid(#{caller}), :project_b_action)
        end
        """)

        loader =
          start_supervised_loader(
            name: nil,
            config_home: config_home,
            project_root: project_a,
            cleanup_callbacks: %{}
          )

        generation = start_config_publication_generation(loader)
        assert {:ok, editor} = GenerationSupervisor.editor_owner(generation)
        state = EditorCase.editor_state(%{editor: editor})
        assert [%{actions: [%{action_id: "run"}]} = card] = projected_config_cards(state)
        send(editor, {:extension_panel_frame_applied, PanelOffers.frame_binding(state)})
        send(editor, {:minga_input, {:gui_action, {:surface_action, 131, card.offer, "run", 0}}})
        assert_receive :project_a_action

        assert {:ok, %{description: "Project A action"}, old_id} =
                 CommandRegistry.lookup_registered(CommandRegistry, :project_panel_command)

        File.write!(Path.join(dir, "config.exs"), """
        {:error, {:invalid_payload, :dashboard_section}} =
          MingaEditor.Agent.SemanticUI.Registry.register_many(:config, [
            %{id: "project-panel", surface: :dashboard_section, payload: nil}
          ])
        """)

        case unquote(project_change) do
          :switch ->
            trust_for_test!(project_b, Loader.consent_store(loader))
            assert {:error, error} = Loader.reload(loader, project_b)
            assert error =~ "{:invalid_payload, :dashboard_section}"

            assert {:ok, %{description: "Project B action"}, new_id} =
                     CommandRegistry.lookup_registered(CommandRegistry, :project_panel_command)

            refute new_id == old_id

          :refused_file ->
            File.chmod!(source_a, 0o666)
            assert {:error, error} = Loader.reload(loader, project_a)
            assert error =~ "{:invalid_payload, :dashboard_section}"

            assert :error =
                     CommandRegistry.lookup_registered(CommandRegistry, :project_panel_command)
        end

        assert :ok = stop_supervised(GenerationSupervisor)
        replacement = start_config_publication_generation(loader)
        assert {:ok, editor} = GenerationSupervisor.editor_owner(replacement)
        state = EditorCase.editor_state(%{editor: editor})

        assert [%{actions: [%{action_id: "", label: "Run"}]} = retained] =
                 projected_config_cards(state)

        send(editor, {:extension_panel_frame_applied, PanelOffers.frame_binding(state)})

        send(
          editor,
          {:minga_input, {:gui_action, {:surface_action, 131, retained.offer, "run", 0}}}
        )

        EditorCase.editor_state(%{editor: editor})
        refute_received :project_a_action
        refute_received :project_b_action
      end
    end

    test "preserves the last good semantic batch on failed eval and replays it to a new owner" do
      alias Minga.Extension.Publication
      alias MingaEditor.Agent.SemanticUI.Registry, as: SemanticUIRegistry
      alias MingaEditor.GenerationSupervisor

      declaration = fn id ->
        """
        :ok = MingaEditor.Agent.SemanticUI.Registry.register(:config,
          %{id: #{inspect(id)}, surface: :transcript_enrichment, payload: {:assistant, "Body"}})
        """
      end

      {dir, config_home, cleanup} = make_config_dir(declaration.("last-good"))
      on_exit(cleanup)

      loader =
        start_supervised_loader(
          name: nil,
          config_home: config_home,
          cleanup_callbacks: %{
            agent_semantic_ui_registry: &SemanticUIRegistry.unregister_source/1
          }
        )

      start_config_publication_generation(loader)
      {:ok, old_host} = Publication.host()

      assert %{id: "last-good"} = SemanticUIRegistry.get(old_host, "last-good")

      config_path = Path.join(dir, "config.exs")
      File.write!(config_path, declaration.("partial") <> ~S(raise "invalid config"))
      assert {:error, error} = Loader.reload(loader)
      assert error =~ "invalid config"
      assert [%{id: "last-good"}] = SemanticUIRegistry.all(old_host)

      assert :ok = stop_supervised(GenerationSupervisor)
      start_config_publication_generation(loader)
      {:ok, new_host} = Publication.host()

      assert new_host.epoch != old_host.epoch
      assert [%{id: "last-good"}] = SemanticUIRegistry.all(new_host)

      File.write!(config_path, declaration.("replacement"))
      assert :ok = Loader.reload(loader)
      assert [%{id: "replacement"}] = SemanticUIRegistry.all(new_host)

      File.write!(config_path, "")
      assert :ok = Loader.reload(loader)
      assert [] = SemanticUIRegistry.all(new_host)
    end

    test "startup config can register, show and focus its sidebar in one load" do
      alias MingaEditor.Extension.Sidebar

      declaration = """
      alias MingaEditor.Extension.Sidebar
      :ok = Sidebar.register(:config, %{id: "config_outline", display_name: "Outline"})
      :ok = Sidebar.set_visible(:config, "config_outline", true)
      :ok = Sidebar.set_focused(:config, "config_outline", true)
      """

      {dir, config_home, cleanup} = make_config_dir(declaration)
      on_exit(cleanup)
      loader = start_supervised_loader(name: nil, config_home: config_home)
      start_config_publication_generation(loader)
      assert {:ok, host} = Publication.host()

      assert {:ok, %{visible?: true, focused?: true}} =
               Sidebar.state(host, :config, "config_outline")

      rejected =
        String.replace(
          declaration,
          "set_visible(:config, \"config_outline\", true)",
          "set_visible(:config, \"config_outline\", false)"
        )

      File.write!(Path.join(dir, "config.exs"), rejected)
      assert {:error, error} = Loader.reload(loader)
      assert error =~ "sidebar_hidden"

      assert {:ok, %{visible?: true, focused?: true}} =
               Sidebar.state(host, :config, "config_outline")
    end

    test "config sidebar focus follows evaluation order and a later after.exs override" do
      alias MingaEditor.Extension.Sidebar

      declaration = """
      alias MingaEditor.Extension.Sidebar
      :ok = Sidebar.register(:config, %{id: "alpha_outline", display_name: "Outline", visible?: true})
      :ok = Sidebar.register(:config, %{id: "zulu_tasks", display_name: "Tasks", visible?: true})
      :ok = Sidebar.set_focused(:config, "zulu_tasks", true)
      :ok = Sidebar.set_focused(:config, "alpha_outline", true)
      """

      {dir, config_home, cleanup} = make_config_dir(declaration)
      on_exit(cleanup)
      loader = start_supervised_loader(name: nil, config_home: config_home)
      start_config_publication_generation(loader)
      assert {:ok, host} = Publication.host()

      assert {:ok, %{focused?: true}} = Sidebar.state(host, :config, "alpha_outline")

      assert {:ok, %{visible?: true, focused?: false}} =
               Sidebar.state(host, :config, "zulu_tasks")

      File.write!(Path.join(dir, "after.exs"), """
      :ok = MingaEditor.Extension.Sidebar.set_focused(:config, "zulu_tasks", true)
      """)

      assert :ok = Loader.reload(loader)
      assert {:ok, %{focused?: true}} = Sidebar.state(host, :config, "zulu_tasks")

      assert {:ok, %{visible?: true, focused?: false}} =
               Sidebar.state(host, :config, "alpha_outline")

      assert :ok = stop_supervised(GenerationSupervisor)
      start_config_publication_generation(loader)
      assert {:ok, replacement} = Publication.host()
      assert {:ok, %{focused?: true}} = Sidebar.state(replacement, :config, "zulu_tasks")
    end

    test "installs sidebar replacements before providers start and replays only accepted config" do
      alias Minga.Extension.Publication
      alias MingaEditor.Extension.Sidebar
      alias MingaEditor.GenerationSupervisor

      declaration = ~S|:ok = MingaEditor.Extension.Sidebar.replace("sessions", "team_sessions")|
      {dir, config_home, cleanup} = make_config_dir(declaration)
      on_exit(cleanup)

      loader = start_supervised_loader(name: nil, config_home: config_home)
      start_config_publication_generation(loader)
      {:ok, first} = Publication.host()

      assert Publication.sidebar_replacement(first, :slot, "sessions") == "team_sessions"
      assert Sidebar.replacement(first, "sessions") == nil

      config_path = Path.join(dir, "config.exs")

      File.write!(
        config_path,
        ~S|:ok = MingaEditor.Extension.Sidebar.replace("sessions", "other")| <>
          "\n" <> ~S(raise "failed sidebar config")
      )

      assert {:error, error} = Loader.reload(loader)
      assert error =~ "failed sidebar config"
      assert Publication.sidebar_replacement(first, :slot, "sessions") == "team_sessions"

      assert :ok = stop_supervised(GenerationSupervisor)
      start_config_publication_generation(loader)
      {:ok, replacement} = Publication.host()

      assert replacement.epoch != first.epoch
      assert Publication.sidebar_replacement(replacement, :slot, "sessions") == "team_sessions"

      assert :ok =
               Sidebar.register(replacement, :config, %{
                 id: "team_sessions",
                 display_name: "Team Sessions",
                 visible?: true,
                 action_handler: fn editor, _action, _context -> editor end
               })

      assert %{id: "team_sessions"} = Sidebar.replacement(replacement, "sessions")
      File.write!(config_path, "")
      assert :ok = Loader.reload(loader)
      assert Publication.sidebar_replacement(replacement, :slot, "sessions") == nil
      assert Sidebar.replacement(replacement, "sessions") == nil
      assert Sidebar.active_left(replacement) == nil
    end

    test "loads modeline_segment declarations from config" do
      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config

        modeline_segment :loader_words, side: :left, priority: 42 do
          {" WORDS ", ctx.info_fg, ctx.bar_bg, [], nil}
        end
        """)

      on_exit(cleanup)

      name = :"loader_modeline_segment_#{System.unique_integer([:positive])}"
      {:ok, _pid} = Loader.start_link(name: name, config_home: config_home)

      assert %{side: :left, priority: 42, source: :config} =
               ModelineSegments.lookup(:loader_words)
    end

    test "reload replaces stale config modeline segments" do
      {minga_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config

        modeline_segment :loader_stale_segment, side: :right do
          {" OLD ", ctx.info_fg, ctx.bar_bg, [], nil}
        end
        """)

      on_exit(cleanup)

      name = :"loader_reload_modeline_segment_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)
      assert ModelineSegments.lookup(:loader_stale_segment) != nil

      File.write!(Path.join(minga_dir, "config.exs"), """
      use Minga.Config

      modeline_segment :loader_fresh_segment, side: :left do
        {" NEW ", ctx.info_fg, ctx.bar_bg, [], nil}
      end
      """)

      assert :ok = Loader.reload(pid)
      assert ModelineSegments.lookup(:loader_stale_segment) == nil
      assert %{side: :left, source: :config} = ModelineSegments.lookup(:loader_fresh_segment)
    end

    test "reload clears stale config-owned keybinds, themes, languages, recipes, and scopes",
         ctx do
      ContributionCleanup.unregister_source(:config,
        keymap: ctx.keymap_server,
        callbacks: %{themes: &Theme.unregister_source/1}
      )

      {minga_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config

        bind :insert, "C-j", :loader_reload_keybind, "Loader reload keybind"

        doom = MingaEditor.UI.Theme.get!(:catppuccin_frappe)

        MingaEditor.UI.Theme.register_themes(%{
          loader_reload_theme: %{doom | name: :loader_reload_theme, editor: %{doom.editor | fg: 0x111111}}
        }, :config)

        Minga.Language.Registry.register(%Minga.Language{
          name: :loader_reload_language,
          label: "Loader Reload Language",
          comment_token: "// ",
          extensions: ["loader_reload_language"]
        })

        Minga.Tool.Recipe.Registry.register(%Minga.Tool.Recipe{
          name: :loader_reload_recipe,
          label: "Loader Reload Recipe",
          description: "Loader reload recipe",
          provides: ["loader-reload-recipe"],
          method: :npm,
          package: "loader-reload-recipe",
          homepage: "https://example.invalid/loader-reload-recipe",
          category: :formatter,
          languages: [:elixir]
        })

        Minga.Keymap.Scope.register(:config, :loader_reload_scope, Minga.Keymap.Scope.Editor)
        """)

      on_exit(cleanup)

      on_exit(fn ->
        ContributionCleanup.unregister_source(:config,
          keymap: ctx.keymap_server,
          callbacks: %{themes: &Theme.unregister_source/1}
        )

        Theme.unregister_source(:config)
      end)

      name = :"loader_reload_registry_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)

      {:ok, keys} = Minga.Keymap.KeyParser.parse("C-j")

      assert {:command, :loader_reload_keybind, _desc} =
               KeymapActive.mode_trie(ctx.keymap_server, :insert)
               |> Minga.Keymap.Bindings.lookup_sequence(keys)

      assert {:ok, %Theme{name: :loader_reload_theme, editor: %{fg: 0x111111}}} =
               Theme.get(:loader_reload_theme)

      assert %Language{name: :loader_reload_language} =
               LanguageRegistry.get(:loader_reload_language)

      assert %Recipe{name: :loader_reload_recipe} = RecipeRegistry.get(:loader_reload_recipe)
      assert Minga.Keymap.Scope.module_for(:loader_reload_scope) == Minga.Keymap.Scope.Editor

      File.write!(Path.join(minga_dir, "config.exs"), """
      use Minga.Config

      bind :insert, "C-k", :loader_reload_keybind, "Loader reload keybind"

      doom = MingaEditor.UI.Theme.get!(:catppuccin_frappe)

      MingaEditor.UI.Theme.register_themes(%{
        loader_reload_theme: %{doom | name: :loader_reload_theme, editor: %{doom.editor | fg: 0x222222}}
      }, :config)

      Minga.Language.Registry.register(%Minga.Language{
        name: :loader_reload_language_fresh,
        label: "Loader Reload Fresh Language",
        comment_token: "// ",
        extensions: ["loader_reload_language_fresh"]
      })

      Minga.Tool.Recipe.Registry.register(%Minga.Tool.Recipe{
        name: :loader_reload_recipe_fresh,
        label: "Loader Reload Fresh Recipe",
        description: "Loader reload fresh recipe",
        provides: ["loader-reload-recipe-fresh"],
        method: :npm,
        package: "loader-reload-recipe-fresh",
        homepage: "https://example.invalid/loader-reload-recipe-fresh",
        category: :formatter,
        languages: [:elixir]
      })

      Minga.Keymap.Scope.register(:config, :loader_reload_scope_fresh, Minga.Keymap.Scope.Editor)
      """)

      assert :ok = Loader.reload(pid)

      {:ok, keys} = Minga.Keymap.KeyParser.parse("C-j")

      assert :not_found =
               KeymapActive.mode_trie(ctx.keymap_server, :insert)
               |> Minga.Keymap.Bindings.lookup_sequence(keys)

      {:ok, keys} = Minga.Keymap.KeyParser.parse("C-k")

      assert {:command, :loader_reload_keybind, _desc} =
               KeymapActive.mode_trie(ctx.keymap_server, :insert)
               |> Minga.Keymap.Bindings.lookup_sequence(keys)

      assert {:ok, %Theme{name: :loader_reload_theme, editor: %{fg: 0x222222}}} =
               Theme.get(:loader_reload_theme)

      assert LanguageRegistry.get(:loader_reload_language) == nil

      assert %Language{name: :loader_reload_language_fresh} =
               LanguageRegistry.get(:loader_reload_language_fresh)

      assert RecipeRegistry.get(:loader_reload_recipe) == nil

      assert %Recipe{name: :loader_reload_recipe_fresh} =
               RecipeRegistry.get(:loader_reload_recipe_fresh)

      assert Minga.Keymap.Scope.module_for(:loader_reload_scope) == nil

      assert Minga.Keymap.Scope.module_for(:loader_reload_scope_fresh) ==
               Minga.Keymap.Scope.Editor
    end

    test "reload surfaces config cleanup failures in the loader error state" do
      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :tab_width, 2
        """)

      on_exit(cleanup)

      fail_cleanup = :atomics.new(1, [])

      cleanup_callbacks = %{
        loader_reload_cleanup_failure: fn
          :config ->
            case :atomics.get(fail_cleanup, 1) do
              0 -> :ok
              1 -> raise "cleanup failure"
            end

          _source ->
            :ok
        end
      }

      name = :"loader_reload_cleanup_failure_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        Loader.start_link(
          name: name,
          config_home: config_home,
          cleanup_callbacks: cleanup_callbacks
        )

      assert Loader.load_error(pid) == nil

      :ok = :atomics.put(fail_cleanup, 1, 1)

      assert {:error, msg} = Loader.reload(pid)
      assert msg =~ "Config reload cleanup for :config failed"
      assert msg =~ "cleanup failure"
      assert Loader.load_error(pid) =~ "Config reload cleanup for :config failed"

      :ok = :atomics.put(fail_cleanup, 1, 0)
      assert :ok = Loader.reload(pid)
      assert Loader.load_error(pid) == nil
    end

    @tag :heavy
    test "reload surfaces start_all failures with cleanup details" do
      previous_load_extensions = Application.get_env(:minga, :load_extensions)
      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.put_env(:minga, :load_extensions, false)

      on_exit(fn ->
        restore_application_env(:load_extensions, previous_load_extensions)
      end)

      ensure_extension_runtime()
      suffix = System.unique_integer([:positive])
      extension_name = :"loader_start_all_failure_#{suffix}"
      ext_module = Module.concat(["LoaderStartAllFailure#{suffix}"])

      ^ext_module =
        ExtensionFixture.resident!("""
        defmodule #{inspect(ext_module)} do
          use Minga.Extension

          @impl true
          def name, do: #{inspect(extension_name)}

          @impl true
          def description, do: "Loader start_all failure test"

          @impl true
          def version, do: "1.0.0"

          @impl true
          def init(_config), do: {:error, :intentional_failure}
        end
        """)

      on_exit(fn ->
        if Process.whereis(RootSupervisor) do
          RootSupervisor.terminate_root(RootSupervisor, extension_name)
        end

        if Process.whereis(ExtRegistry), do: ExtRegistry.unregister(extension_name)
      end)

      cleanup_callbacks = %{
        loader_reload_start_all_cleanup: fn
          {:extension, ^extension_name} ->
            raise "cleanup failure"

          _source ->
            :ok
        end
      }

      {_minga_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        extension #{inspect(ext_module)}
        """)

      on_exit(cleanup)

      name = :"loader_reload_start_all_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        Loader.start_link(
          name: name,
          cleanup_callbacks: cleanup_callbacks,
          config_home: config_home
        )

      assert Loader.load_error(pid) == nil
      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.put_env(:minga, :load_extensions, true)

      on_exit(fn ->
        ExtSupervisor.stop_all()
        ExtRegistry.reset()
      end)

      assert {:error, msg} = Loader.reload(pid)
      assert msg =~ "Extension #{inspect(extension_name)} did not start"
      assert msg =~ "cleanup_failed"
      assert msg =~ "intentional_failure"
      assert msg =~ "cleanup failure"
      assert Loader.load_error(pid) =~ "Extension #{inspect(extension_name)} did not start"
    end

    test "reload publishes settings in order, without announcing a default for an option still configured" do
      options = start_option_events_server!()

      {_minga_dir, config_home, cleanup} =
        make_config_dir("use Minga.Config\nset :mcp_server, :read_only\nset :tab_width, 4\n")

      on_exit(cleanup)

      loader =
        start_supervised_loader(name: nil, options_server: options, config_home: config_home)

      assert_option_event(options, :mcp_server, :read_only)
      assert_option_event(options, :tab_width, 4)

      assert :ok = Loader.reload(loader)
      assert_option_event(options, :mcp_server, :read_only)
      assert_option_event(options, :tab_width, 4)
      refute_received {:minga_event, :option_changed, %{source: ^options}}

      File.write!(Loader.config_path(loader), "use Minga.Config\nset :tab_width, 4\n")
      assert :ok = Loader.reload(loader)

      assert_option_event(options, :tab_width, 4)
      assert_option_event(options, :mcp_server, :off)
      refute_received {:minga_event, :option_changed, %{source: ^options}}
      assert Options.get(options, :mcp_server) == :off
    end

    @tag :heavy
    test "reload turns the MCP server option on and off when an extension fails to start" do
      previous_load_extensions = Application.get_env(:minga, :load_extensions)
      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.put_env(:minga, :load_extensions, false)
      on_exit(fn -> restore_application_env(:load_extensions, previous_load_extensions) end)

      ensure_extension_runtime()
      suffix = System.unique_integer([:positive])
      extension_name = :"loader_mcp_reload_failure_#{suffix}"
      ext_module = Module.concat(["LoaderMcpReloadFailure#{suffix}"])

      ^ext_module =
        ExtensionFixture.resident!("""
        defmodule #{inspect(ext_module)} do
          use Minga.Extension

          @impl true
          def name, do: #{inspect(extension_name)}

          @impl true
          def description, do: "Loader MCP reload failure test"

          @impl true
          def version, do: "1.0.0"

          @impl true
          def init(_config), do: {:error, :intentional_failure}
        end
        """)

      on_exit(fn ->
        if Process.whereis(RootSupervisor) do
          RootSupervisor.terminate_root(RootSupervisor, extension_name)
        end

        if Process.whereis(ExtRegistry), do: ExtRegistry.unregister(extension_name)
      end)

      options = start_option_events_server!()
      declaration = "use Minga.Config\nextension #{inspect(ext_module)}\n"
      {minga_dir, config_home, cleanup} = make_config_dir(declaration)
      on_exit(cleanup)
      config = Path.join(minga_dir, "config.exs")

      loader =
        start_supervised_loader(name: nil, options_server: options, config_home: config_home)

      assert Loader.load_error(loader) == nil

      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.put_env(:minga, :load_extensions, true)

      on_exit(fn ->
        ExtSupervisor.stop_all()
        ExtRegistry.reset()
      end)

      File.write!(config, declaration <> "set :mcp_server, :sessions\n")
      assert {:error, enable_message} = Loader.reload(loader)
      assert enable_message =~ "intentional_failure"
      assert Options.get(options, :mcp_server) == :sessions
      assert_receive {:minga_event, :option_changed, %{name: :mcp_server, value: :sessions}}

      File.write!(config, declaration)
      assert {:error, disable_message} = Loader.reload(loader)
      assert disable_message =~ "intentional_failure"
      assert Options.get(options, :mcp_server) == :off
      assert_receive {:minga_event, :option_changed, %{name: :mcp_server, value: :off}}
    end

    @tag :heavy
    test "reload applies settings while a busy extension keeps running with its commands" do
      suffix = System.unique_integer([:positive])
      busy_name = :"loader_busy_ext_#{suffix}"
      idle_name = :"loader_idle_ext_#{suffix}"
      busy_command = :"loader_busy_command_#{suffix}"

      busy_module =
        reload_fixture_extension!("LoaderBusy#{suffix}", busy_name, busy_command, "SPC z 9")

      idle_module =
        reload_fixture_extension!("LoaderIdle#{suffix}", idle_name, :"loader_idle_#{suffix}")

      config_dir = start_extensions_for_reload([busy_module, idle_module])

      # The reload resets the keymap it is given; extensions bind into the shared one, so the loader gets that one.
      loader =
        start_supervised_loader(
          name: nil,
          config_home: config_dir.config_home,
          keymap_server: KeymapActive
        )

      assert Loader.load_error(loader) == nil
      assert KeymapActive.leader_keys_for(KeymapActive, busy_command) != nil
      assert {:ok, %{status: :running, pid: busy_pid}} = ExtRegistry.get(busy_name)
      assert {:ok, %{status: :running, pid: idle_pid}} = ExtRegistry.get(idle_name)

      owner = spawn(fn -> receive do: (:done -> :ok) end)
      on_exit(fn -> if Process.alive?(owner), do: Process.exit(owner, :kill) end)

      assert {:ok, lease} =
               CodeLease.lease({:extension, busy_name}, busy_module, :inference_route,
                 owner: owner
               )

      File.write!(config_dir.config_path, config_dir.config.(4))

      assert {:evaluated, {:error, message}, nil, _project} = Loader.reload_outcome(loader, :same)
      assert Options.get(test_options_server(), :tab_width) == 4

      assert message ==
               "Extension #{inspect(busy_name)} was not reloaded because it is in use " <>
                 "(a model response is streaming), so it keeps its previous settings. " <>
                 "The rest of the config was reloaded. " <>
                 "To reload it, wait for that to finish or stop it, then reload config again."

      assert {:ok, %{status: :running, pid: ^busy_pid}} = ExtRegistry.get(busy_name)
      assert {:ok, _command} = CommandRegistry.lookup(CommandRegistry, busy_command)
      assert KeymapActive.leader_keys_for(KeymapActive, busy_command) != nil
      assert {:ok, %{status: :running, pid: restarted_idle}} = ExtRegistry.get(idle_name)
      refute restarted_idle == idle_pid

      # Once the stream ends, reloading again reloads the extension that was busy.
      :ok = CodeLease.release(lease)
      assert :ok = Loader.reload(loader)
      assert {:ok, %{status: :running, pid: restarted_busy}} = ExtRegistry.get(busy_name)
      refute restarted_busy == busy_pid
    end

    @tag :heavy
    test "a busy extension the reloaded config fails to declare again keeps running" do
      suffix = System.unique_integer([:positive])
      busy_name = :"loader_undeclared_busy_#{suffix}"
      busy_command = :"loader_undeclared_busy_#{suffix}"

      busy_module =
        reload_fixture_extension!("LoaderUndeclaredBusy#{suffix}", busy_name, busy_command)

      config_dir = start_extensions_for_reload([busy_module])
      loader = start_supervised_loader(name: nil, config_home: config_dir.config_home)
      assert Loader.load_error(loader) == nil
      assert {:ok, %{status: :running, pid: busy_pid}} = ExtRegistry.get(busy_name)

      owner = spawn(fn -> receive do: (:done -> :ok) end)
      on_exit(fn -> if Process.alive?(owner), do: Process.exit(owner, :kill) end)
      source = {:extension, busy_name}
      assert {:ok, lease} = CodeLease.lease(source, busy_module, :inference_route, owner: owner)

      # The config raises before its `extension` line, so the reload declares nothing.
      File.write!(config_dir.config_path, config_dir.raising_config.(4))

      assert {:evaluated, {:error, message}, %Minga.Config.LoadFailure{}, _project} =
               Loader.reload_outcome(loader, :same)

      assert message =~ "Extension #{inspect(busy_name)} was not reloaded because it is in use"
      assert Options.get(test_options_server(), :tab_width) == 4
      assert {:ok, %{status: :running, pid: ^busy_pid}} = ExtRegistry.get(busy_name)
      runtime = InstanceRegistry.via(InstanceRegistry, :runtime, busy_name)
      assert RuntimeSupervisor.local_child(runtime) == {:ok, busy_pid}
      assert CodeLease.source_status(source) == :active

      assert [%{reason: :inference_route, owner: ^owner}] =
               CodeLease.active_leases(source: source)

      assert {:ok, _command} = CommandRegistry.lookup(CommandRegistry, busy_command)

      :ok = CodeLease.release(lease)
    end

    @tag :heavy
    test "a busy git extension keeps running and stays listed as running" do
      ensure_extension_runtime()
      suffix = System.unique_integer([:positive])
      busy_name = :"loader_busy_git_#{suffix}"
      busy_module = Module.concat(["LoaderBusyGit#{suffix}"])
      repo = Minga.Test.TempDir.create!()

      File.write!(Path.join(repo, "extension.ex"), """
      defmodule #{inspect(busy_module)} do
        use Minga.Extension
        @impl true
        def name, do: #{inspect(busy_name)}
        @impl true
        def description, do: "Busy git reload fixture"
        @impl true
        def version, do: "1.0.0"
        @impl true
        def init(_config), do: {:ok, %{}}
      end
      """)

      git = fn args ->
        {_output, 0} = System.cmd("git", args, cd: repo, stderr_to_stdout: true)
      end

      git.(["init", "-q"])
      git.(["add", "extension.ex"])

      git.(
        ~w(-c user.email=test@example.com -c user.name=Test -c commit.gpgsign=false commit -q --no-verify -m init)
      )

      on_exit(fn -> File.rm_rf!(Minga.Extension.Git.extension_path(busy_name)) end)

      # Keep the real checkout, but this test starts with a version whose code was already admitted.
      assert {:ok, checkout} =
               Minga.Extension.Git.ensure_cloned(busy_name, %{url: repo, branch: nil, ref: nil})

      assert ^busy_module = admit_reload_source!(busy_name, checkout)

      config_dir = start_extensions_for_reload(["#{inspect(busy_name)}, git: #{inspect(repo)}"])
      loader = start_supervised_loader(name: nil, config_home: config_dir.config_home)
      assert Loader.load_error(loader) == nil
      assert {:ok, %{status: :running, pid: busy_pid}} = ExtRegistry.get(busy_name)

      assert {:ok, lease} =
               CodeLease.lease({:extension, busy_name}, busy_module, :inference_route)

      File.write!(config_dir.config_path, config_dir.config.(4))

      assert {:evaluated, {:error, message}, nil, _project} = Loader.reload_outcome(loader, :same)
      assert message =~ "Extension #{inspect(busy_name)} was not reloaded because it is in use"
      assert message =~ "The rest of the config was reloaded."
      refute message =~ "did not start:"
      assert Options.get(test_options_server(), :tab_width) == 4

      assert {:ok, %{status: :running, pid: ^busy_pid, module: ^busy_module} = entry} =
               ExtRegistry.get(busy_name)

      assert Minga.Extension.Entry.source_type(entry) == :git
      assert Minga.Extension.Entry.source_path(entry) == checkout
      runtime = InstanceRegistry.via(InstanceRegistry, :runtime, busy_name)
      assert RuntimeSupervisor.local_child(runtime) == {:ok, busy_pid}

      :ok = CodeLease.release(lease)
    end

    @tag :heavy
    test "a reload rejected because an extension failed to stop starts the others again" do
      suffix = System.unique_integer([:positive])
      failing_name = :"loader_stop_fails_#{suffix}"
      other_name = :"loader_stop_other_#{suffix}"

      failing_module =
        reload_fixture_extension!(
          "LoaderStopFails#{suffix}",
          failing_name,
          :"loader_stop_fails_#{suffix}"
        )

      other_module =
        reload_fixture_extension!(
          "LoaderStopOther#{suffix}",
          other_name,
          :"loader_other_#{suffix}"
        )

      config_dir = start_extensions_for_reload([failing_module, other_module])

      cleanup_callbacks = %{
        loader_reload_stop_failure: fn
          {:extension, ^failing_name} -> raise "cleanup failure"
          _source -> :ok
        end
      }

      loader =
        start_supervised_loader(
          name: nil,
          config_home: config_dir.config_home,
          cleanup_callbacks: cleanup_callbacks
        )

      assert Loader.load_error(loader) == nil
      assert {:ok, %{status: :running, pid: other_pid}} = ExtRegistry.get(other_name)
      File.write!(config_dir.config_path, config_dir.config.(4))

      assert {:rejected, message} = Loader.reload_outcome(loader, :same)
      assert message =~ "Extension #{inspect(failing_name)} did not stop"
      assert Options.get(test_options_server(), :tab_width) == 2
      assert {:ok, %{status: :running, pid: restarted}} = ExtRegistry.get(other_name)
      refute restarted == other_pid
    end

    test "reload detects one-argument module declaration changes" do
      {minga_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        extension Minga.Extensions.MCP
        """)

      on_exit(fn ->
        ExtRegistry.reset()
        cleanup.()
      end)

      name = :"loader_module_declaration_reload_#{System.unique_integer([:positive])}"
      {:ok, loader} = Loader.start_link(name: name, config_home: config_home)
      assert Loader.load_error(loader) == nil
      assert {:ok, %{module: Minga.Extensions.MCP}} = ExtRegistry.get(:minga_mcp)

      File.write!(Path.join(minga_dir, "config.exs"), "use Minga.Config\n")

      assert {:error, message} = Loader.reload(loader)
      assert message == "Extension declarations changed; restart Minga before config reload"
      assert Loader.load_error(loader) == message
      # A rejected reload keeps the last loaded config, which evaluated.
      assert Loader.config_eval_error(loader) == nil
      assert {:ok, %{module: Minga.Extensions.MCP}} = ExtRegistry.get(:minga_mcp)
    end

    test "reload detects byte changes after a dynamic declaration in quoted syntax" do
      source = """
      use Minga.Config

      _ =
        quote do
          OtherConfig.extension(name, options)
        end

      set :tab_width, 4
      """

      {minga_dir, config_home, cleanup} = make_config_dir(source <> "# original suffix\n")
      on_exit(cleanup)

      name = :"loader_dynamic_declaration_#{System.unique_integer([:positive])}"
      loader = start_supervised_loader(name: name, config_home: config_home)
      assert Loader.load_error(loader) == nil
      assert Options.get(test_options_server(), :tab_width) == 4

      File.write!(Path.join(minga_dir, "config.exs"), source <> "# changed suffix\n")

      assert {:error, message} = Loader.reload(loader)
      assert message == "Extension declarations changed; restart Minga before config reload"
    end

    test "reload detects a newly created project extension declaration" do
      {_minga_dir, config_home, cleanup_config} = make_config_dir("use Minga.Config\n")

      project_dir =
        Path.join(
          System.tmp_dir!(),
          "minga-loader-new-project-config-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(project_dir)
      extension_name = :loader_new_project_extension

      on_exit(fn ->
        File.rm_rf!(project_dir)
        ExtRegistry.unregister(extension_name)
        cleanup_config.()
      end)

      name = :"loader_new_project_config_#{System.unique_integer([:positive])}"
      store = test_consent_store(config_home)

      {:ok, loader} =
        Loader.start_link(
          name: name,
          config_home: config_home,
          project_root: project_dir,
          consent_store: store
        )

      assert Loader.load_error(loader) == nil

      File.write!(Path.join(project_dir, ".minga.exs"), """
      use Minga.Config
      extension #{inspect(extension_name)}, path: "/tmp/new-project-extension"
      """)

      trust_for_test!(project_dir, store)
      assert {:error, message} = Loader.reload(loader)
      assert message == "Extension declarations changed; restart Minga before config reload"
      assert :error = ExtRegistry.get(extension_name)
    end

    @tag :heavy
    test "reload rejects changed extension declarations before stopping the admitted runtime" do
      ensure_extension_runtime()
      suffix = System.unique_integer([:positive])
      extension_name = String.to_atom("loader_declaration_pinned_#{suffix}")

      extension_module =
        Module.concat(Minga.Extension.Plugin, Macro.camelize(Atom.to_string(extension_name)))

      original_dir = Minga.Test.TempDir.create!()
      replacement_dir = Minga.Test.TempDir.create!()

      manifest = """
      {"name":"#{extension_name}","version":"1.0.0","description":"Config declaration generation fixture"}
      """

      File.write!(Path.join(original_dir, "plugin.json"), manifest)
      File.write!(Path.join(replacement_dir, "plugin.json"), manifest)

      {minga_dir, config_home, cleanup_config} =
        make_config_dir("""
        use Minga.Config
        extension #{inspect(extension_name)}, path: #{inspect(original_dir)}
        """)

      on_exit(fn ->
        ExtSupervisor.stop_all()
        ExtRegistry.reset()
        cleanup_config.()
        :code.purge(extension_module)
        :code.delete(extension_module)
      end)

      loader_name = String.to_atom("loader_declaration_reload_#{suffix}")
      {:ok, loader} = Loader.start_link(name: loader_name, config_home: config_home)
      assert Loader.load_error(loader) == nil
      assert {:ok, declared} = ExtRegistry.get(extension_name)

      assert {:ok, runtime_pid} =
               ExtSupervisor.start_extension(
                 Minga.Extension.Supervisor,
                 ExtRegistry,
                 extension_name,
                 declared
               )

      File.write!(Path.join(minga_dir, "config.exs"), """
      use Minga.Config
      extension #{inspect(extension_name)}, path: #{inspect(replacement_dir)}
      """)

      assert {:error, message} = Loader.reload(loader)
      assert message == "Extension declarations changed; restart Minga before config reload"

      assert {:ok, unchanged} = ExtRegistry.get(extension_name)
      assert Minga.Extension.Entry.source_path(unchanged) == Path.expand(original_dir)
      assert unchanged.pid == runtime_pid

      runtime_supervisor = InstanceRegistry.via(InstanceRegistry, :runtime, extension_name)
      assert RuntimeSupervisor.local_child(runtime_supervisor) == {:ok, runtime_pid}
    end

    @tag :heavy
    test "reload reports changed path artifacts without replacing the admitted runtime" do
      ensure_extension_runtime()
      suffix = System.unique_integer([:positive])
      extension_name = String.to_atom("loader_generation_pinned_#{suffix}")
      extension_module = Module.concat(["LoaderGenerationPinned#{suffix}"])
      extension_dir = Minga.Test.TempDir.create!()
      source_path = Path.join(extension_dir, "extension.ex")
      compile_log = Path.join(extension_dir, "compiled.log")

      source = """
      defmodule #{inspect(extension_module)} do
        use Minga.Extension
        @impl true
        def name, do: #{inspect(extension_name)}
        @impl true
        def description, do: "Config reload generation fixture"
        @impl true
        def version, do: "1.0.0"
        @impl true
        def init(_config), do: {:ok, %{}}
      end
      """

      File.write!(source_path, source)
      assert ^extension_module = admit_reload_source!(extension_name, extension_dir)

      declaration = "extension #{inspect(extension_name)}, path: #{inspect(extension_dir)}"

      {minga_dir, config_home, cleanup_config} =
        make_config_dir("use Minga.Config\nset :tab_width, 2\n#{declaration}\n")

      on_exit(fn ->
        ExtSupervisor.stop_all()
        ExtRegistry.reset()
        cleanup_config.()
      end)

      loader = start_supervised_loader(name: nil, config_home: config_home)
      assert Loader.load_error(loader) == nil
      assert {:ok, declared} = ExtRegistry.get(extension_name)

      assert {:ok, runtime_pid} =
               ExtSupervisor.start_extension(
                 Minga.Extension.Supervisor,
                 ExtRegistry,
                 extension_name,
                 declared
               )

      assert {:ok, admitted} = ExtRegistry.get(extension_name)
      assert admitted.pid == runtime_pid
      assert admitted.module == extension_module
      assert admitted.manifest.version == "1.0.0"
      assert ExtSupervisor.pending_artifact_restarts(ExtRegistry) == []
      assert Options.get(test_options_server(), :tab_width) == 2

      Minga.Events.subscribe(:extension_restart_required)

      staged =
        "File.write!(#{inspect(compile_log)}, \"staged\")\n" <>
          String.replace(source, "\"1.0.0\"", "\"2.0.0\"")

      File.write!(source_path, staged)

      File.write!(
        Path.join(minga_dir, "config.exs"),
        "use Minga.Config\nset :tab_width, 4\n#{declaration}\n"
      )

      assert {:rejected, message} = Loader.reload_outcome(loader, :same)
      assert message =~ "Extension restart required before config reload"
      assert message =~ Atom.to_string(extension_name)

      assert_receive {:minga_event, :extension_restart_required,
                      %Minga.Events.ExtensionRestartRequiredEvent{
                        extension: ^extension_name,
                        reason: :source_changed
                      }}

      assert {:ok, unchanged} = ExtRegistry.get(extension_name)
      assert unchanged.pid == runtime_pid
      assert unchanged.module == extension_module
      assert unchanged.manifest.version == "1.0.0"
      assert Options.get(test_options_server(), :tab_width) == 2
      refute File.exists?(compile_log)

      runtime_supervisor =
        InstanceRegistry.via(InstanceRegistry, :runtime, extension_name)

      assert RuntimeSupervisor.local_child(runtime_supervisor) == {:ok, runtime_pid}
    end

    test "reload keeps using the injected config home across consecutive edits" do
      {minga_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :tab_width, 3
        """)

      on_exit(cleanup)

      config_path = Path.join(minga_dir, "config.exs")
      gui_settings_path = Path.join(minga_dir, "gui_settings.exs")

      File.write!(gui_settings_path, """
      use Minga.Config
      set :line_numbers, :relative
      """)

      name = :"loader_reload_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)
      options_server = test_options_server()

      assert Options.get(options_server, :tab_width) == 3
      assert Options.get(options_server, :line_numbers) == :relative
      assert Loader.config_path(pid) == config_path
      assert Loader.gui_settings_path(pid) == gui_settings_path

      for tab_width <- [7, 5] do
        File.write!(config_path, """
        use Minga.Config
        set :tab_width, #{tab_width}
        """)

        assert :ok = Loader.reload(pid)
        assert Options.get(options_server, :tab_width) == tab_width
        assert Options.get(options_server, :line_numbers) == :relative
        assert Loader.config_path(pid) == config_path
        assert Loader.gui_settings_path(pid) == gui_settings_path
      end
    end

    test "reload rejects changed user modules and keeps admitted code resident" do
      {minga_dir, config_home, cleanup} = make_config_dir("")
      modules_dir = Path.join(minga_dir, "modules")
      File.mkdir_p!(modules_dir)

      module_path = Path.join(modules_dir, "reloadable.ex")

      admitted_source = """
      defmodule Minga.UserModules.Reloadable do
        def version, do: 1
      end
      """

      File.write!(module_path, admitted_source)

      on_exit(fn ->
        cleanup.()
        :code.purge(Minga.UserModules.Reloadable)
        :code.delete(Minga.UserModules.Reloadable)
      end)

      name = :"loader_reload_mod_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)
      assert apply(Minga.UserModules.Reloadable, :version, []) == 1

      File.write!(module_path, """
      defmodule Minga.UserModules.Reloadable do
        def version, do: 2
      end
      """)

      assert {:error, "User module restart required before config reload"} = Loader.reload(pid)
      assert Loader.load_error(pid) == "User module restart required before config reload"
      assert Loader.loaded_modules(pid) == [Minga.UserModules.Reloadable]
      assert apply(Minga.UserModules.Reloadable, :version, []) == 1

      File.write!(module_path, admitted_source)
      assert :ok = Loader.reload(pid)
      assert Loader.load_error(pid) == nil
      assert Loader.loaded_modules(pid) == [Minga.UserModules.Reloadable]
    end

    test "reload clears stale user commands" do
      {minga_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        command :my_custom, "Custom command" do
          :ok
        end
        """)

      on_exit(cleanup)

      name = :"loader_reload_cmd_#{System.unique_integer([:positive])}"
      {:ok, _pid} = Loader.start_link(name: name, config_home: config_home)
      assert {:ok, _} = CommandRegistry.lookup(CommandRegistry, :my_custom)

      File.write!(Path.join(minga_dir, "config.exs"), """
      use Minga.Config
      set :tab_width, 2
      """)

      assert :ok = Loader.reload(name)
      assert :error = CommandRegistry.lookup(CommandRegistry, :my_custom)
    end

    test "reload returns error tuple when config has errors" do
      {minga_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :tab_width, 2
        """)

      on_exit(cleanup)

      name = :"loader_reload_err_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)

      # Break the config
      File.write!(Path.join(minga_dir, "config.exs"), """
      this is broken %%%
      """)

      message = "Extension declarations changed; restart Minga before config reload"
      assert {:error, ^message} = Loader.reload(pid)
      assert Loader.load_error(pid) == message
    end
  end

  describe "pdict bridge isolation" do
    test "Loader.start_link does not leak :minga_config_options into the caller pdict" do
      # The bridge mutations happen inside the Agent process running load_all,
      # not in the calling process. Verify nothing leaks back: the test's own
      # pdict value (set by setup) must be unchanged after Loader runs.
      {_dir, config_home, cleanup} = make_config_dir("")
      on_exit(cleanup)

      caller_before = Process.get(:minga_config_options)

      name = :"loader_pdict_isolation_#{System.unique_integer([:positive])}"
      {:ok, _pid} = Loader.start_link(name: name, config_home: config_home)

      assert Process.get(:minga_config_options) == caller_before
    end

    test "user config raise during eval still completes the load with an error" do
      # The Loader's try/after restores the pdict bridge regardless of whether
      # eval_config_file's rescue caught the user-config raise. This test drives
      # the raise path and confirms (a) the loader still starts cleanly and
      # (b) the error is captured rather than crashing the Agent. If the bridge
      # had leaked, subsequent Loader.load_error/1 calls would fail.
      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        raise "intentional config-eval failure"
        """)

      on_exit(cleanup)

      caller_before = Process.get(:minga_config_options)

      name = :"loader_raise_pdict_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)

      assert is_binary(Loader.load_error(pid))
      assert Process.get(:minga_config_options) == caller_before
    end
  end

  describe "apply_log_level (via Loader)" do
    test "raises Logger level when config sets a more restrictive level" do
      # apply_log_level/1 only applies the config value when it's *more*
      # restrictive than the current Logger level. Mix test config sets
      # :warning, so :error is :gt :warning and should be applied.
      original_level = Logger.level()
      Logger.configure(level: :info)

      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :log_level, :error
        """)

      on_exit(fn ->
        Logger.configure(level: original_level)
        cleanup.()
      end)

      name = :"loader_log_level_raise_#{System.unique_integer([:positive])}"
      {:ok, _pid} = Loader.start_link(name: name, config_home: config_home)

      assert Logger.level() == :error
    end

    test "leaves Logger level alone when config is less restrictive than current" do
      original_level = Logger.level()
      Logger.configure(level: :error)

      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :log_level, :debug
        """)

      on_exit(fn ->
        Logger.configure(level: original_level)
        cleanup.()
      end)

      name = :"loader_log_level_keep_#{System.unique_integer([:positive])}"
      {:ok, _pid} = Loader.start_link(name: name, config_home: config_home)

      # :debug is not :gt :error, so Logger.configure must not have been
      # called: the existing :error level wins.
      assert Logger.level() == :error
    end

    test "rescues ArgumentError when Options ETS table does not exist" do
      # Pointing the loader at a registered name with no backing ETS table
      # would otherwise crash apply_log_level/1 on :ets.lookup. The narrow
      # rescue keeps loader startup unaffected; everything else still runs.
      {_dir, config_home, cleanup} = make_config_dir("")
      on_exit(cleanup)

      name = :"loader_log_level_rescue_#{System.unique_integer([:positive])}"

      assert {:ok, _pid} =
               Loader.start_link(
                 name: name,
                 options_server: :nonexistent_options_server,
                 config_home: config_home
               )
    end
  end

  describe "--config CLI flag" do
    test "loader uses the custom config path when config_file flag is set" do
      custom_dir =
        Path.join(System.tmp_dir!(), "minga_custom_#{System.unique_integer([:positive])}")

      File.mkdir_p!(custom_dir)
      custom_path = Path.join(custom_dir, "my_config.exs")

      File.write!(custom_path, """
      use Minga.Config
      set :tab_width, 42
      """)

      # Also set up a standard XDG config with a different value so we can
      # confirm the custom one wins
      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :tab_width, 2
        """)

      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.put_env(:minga, :cli_startup_flags, %{
        no_context: false,
        config_file: custom_path
      })

      on_exit(fn ->
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        Application.delete_env(:minga, :cli_startup_flags)
        cleanup.()
        File.rm_rf!(custom_dir)
      end)

      name = :"loader_custom_cfg_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)

      # The custom config should have been loaded (tab_width = 42)
      assert Options.get(test_options_server(), :tab_width) == 42
      # config_path should return the custom path
      assert Loader.config_path(pid) == custom_path
      # No load errors
      assert Loader.load_error(pid) == nil
    end

    test "nonexistent --config path warns in status bar but does not crash" do
      custom_path = "/tmp/minga_nonexistent_#{System.unique_integer([:positive])}.exs"

      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.put_env(:minga, :cli_startup_flags, %{
        no_context: false,
        config_file: custom_path
      })

      empty_dir =
        Path.join(System.tmp_dir!(), "minga_empty_#{System.unique_integer([:positive])}")

      File.mkdir_p!(empty_dir)

      on_exit(fn ->
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        Application.delete_env(:minga, :cli_startup_flags)
        File.rm_rf!(empty_dir)
      end)

      name = :"loader_missing_custom_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: empty_dir)

      # User explicitly requested a file that doesn't exist: warn them
      assert Loader.load_error(pid) =~ "Custom config not found"
      assert Loader.load_error(pid) =~ custom_path
      # config_path still reports the custom path
      assert Loader.config_path(pid) == custom_path
    end

    test "--config with non-.exs extension warns about potentially invalid file" do
      custom_dir =
        Path.join(System.tmp_dir!(), "minga_noexs_#{System.unique_integer([:positive])}")

      File.mkdir_p!(custom_dir)
      custom_path = Path.join(custom_dir, "my_config.txt")

      File.write!(custom_path, """
      use Minga.Config
      set :tab_width, 7
      """)

      {_dir, config_home, cleanup} = make_config_dir("")

      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.put_env(:minga, :cli_startup_flags, %{
        no_context: false,
        config_file: custom_path
      })

      on_exit(fn ->
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        Application.delete_env(:minga, :cli_startup_flags)
        cleanup.()
        File.rm_rf!(custom_dir)
      end)

      name = :"loader_noexs_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)

      # The file was loaded (tab_width changed), but a warning is shown
      assert Options.get(test_options_server(), :tab_width) == 7
      assert Loader.load_error(pid) =~ "does not end in .exs"
      assert Loader.load_error(pid) =~ custom_path
    end

    test "project-local .minga.exs still loads after custom --config" do
      custom_dir =
        Path.join(System.tmp_dir!(), "minga_custom2_#{System.unique_integer([:positive])}")

      File.mkdir_p!(custom_dir)
      custom_path = Path.join(custom_dir, "my_config.exs")

      File.write!(custom_path, """
      use Minga.Config
      set :tab_width, 10
      """)

      # Set up XDG (even though it won't be used for global config)
      {_dir, config_home, cleanup} = make_config_dir("")

      # Create .minga.exs in a temp project dir
      project_dir =
        Path.join(System.tmp_dir!(), "minga_proj_custom_#{System.unique_integer([:positive])}")

      File.mkdir_p!(project_dir)

      File.write!(Path.join(project_dir, ".minga.exs"), """
      use Minga.Config
      set :tab_width, 99
      """)

      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.put_env(:minga, :cli_startup_flags, %{
        no_context: false,
        config_file: custom_path
      })

      on_exit(fn ->
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        Application.delete_env(:minga, :cli_startup_flags)
        cleanup.()
        File.rm_rf!(custom_dir)
        File.rm_rf!(project_dir)
      end)

      name = :"loader_custom_proj_#{System.unique_integer([:positive])}"
      store = test_consent_store(config_home)
      trust_for_test!(project_dir, store)

      {:ok, pid} =
        Loader.start_link(
          name: name,
          config_home: config_home,
          project_root: project_dir,
          consent_store: store
        )

      # Project-local config overrides the custom global config (last writer wins)
      assert Options.get(test_options_server(), :tab_width) == 99
      assert Loader.project_config_error(pid) == nil
    end

    test "without --config flag, loader uses the default XDG path" do
      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.delete_env(:minga, :cli_startup_flags)

      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :tab_width, 5
        """)

      on_exit(fn ->
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        Application.delete_env(:minga, :cli_startup_flags)
        cleanup.()
      end)

      name = :"loader_no_flag_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)

      assert Options.get(test_options_server(), :tab_width) == 5
      # config_path should be the standard XDG path
      assert Loader.config_path(pid) =~ "minga/config.exs"
    end

    test "reload preserves the custom config path" do
      custom_dir =
        Path.join(System.tmp_dir!(), "minga_reload_#{System.unique_integer([:positive])}")

      File.mkdir_p!(custom_dir)
      custom_path = Path.join(custom_dir, "my_config.exs")

      File.write!(custom_path, """
      use Minga.Config
      set :tab_width, 11
      """)

      {_dir, config_home, cleanup} = make_config_dir("")

      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.put_env(:minga, :cli_startup_flags, %{
        no_context: false,
        config_file: custom_path
      })

      on_exit(fn ->
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        Application.delete_env(:minga, :cli_startup_flags)
        cleanup.()
        File.rm_rf!(custom_dir)
      end)

      name = :"loader_reload_custom_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)
      assert Options.get(test_options_server(), :tab_width) == 11

      # Change the custom config
      File.write!(custom_path, """
      use Minga.Config
      set :tab_width, 22
      """)

      assert :ok = Loader.reload(pid)
      assert Options.get(test_options_server(), :tab_width) == 22
      # Path should still be the custom one
      assert Loader.config_path(pid) == custom_path
    end
  end

  describe "safe mode" do
    test "skips user modules and all config eval stages" do
      {minga_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :tab_width, 42
        """)

      modules_dir = Path.join(minga_dir, "modules")
      File.mkdir_p!(modules_dir)

      File.write!(
        Path.join(modules_dir, "broken_module.ex"),
        "raise \"module should not compile\""
      )

      File.write!(
        Path.join(minga_dir, "gui_settings.exs"),
        "use Minga.Config\nset :tab_width, 43\n"
      )

      File.write!(Path.join(minga_dir, "after.exs"), "use Minga.Config\nset :tab_width, 44\n")

      project_dir =
        Path.join(System.tmp_dir!(), "minga_safe_project_#{System.unique_integer([:positive])}")

      File.mkdir_p!(project_dir)
      File.write!(Path.join(project_dir, ".minga.exs"), "use Minga.Config\nset :tab_width, 45\n")

      Minga.SafeMode.put(true)

      on_exit(fn ->
        Minga.SafeMode.put(false)
        cleanup.()
        File.rm_rf!(project_dir)
      end)

      name = :"loader_safe_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        Loader.start_link(name: name, config_home: config_home, project_root: project_dir)

      assert Options.get(test_options_server(), :tab_width) == 2
      assert Loader.loaded_modules(pid) == []
      assert Loader.modules_errors(pid) == []
      assert Loader.load_error(pid) == nil
      assert Loader.project_config_error(pid) == nil
      assert Loader.gui_settings_error(pid) == nil
      assert Loader.after_error(pid) == nil
    end

    test "skips bundled extension registration and startup" do
      {_minga_dir, config_home, cleanup} = make_config_dir("use Minga.Config\n")
      previous_load_extensions = Application.get_env(:minga, :load_extensions)

      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.put_env(:minga, :load_extensions, true)
      Minga.SafeMode.put(true)
      ensure_extension_runtime()

      on_exit(fn ->
        Minga.SafeMode.put(false)
        restore_application_env(:load_extensions, previous_load_extensions)
        cleanup.()
      end)

      name = :"loader_safe_extensions_#{System.unique_integer([:positive])}"
      {:ok, _pid} = Loader.start_link(name: name, config_home: config_home)

      assert ExtRegistry.all() == []
    end

    test "reload loads user config even when startup safe mode remains active" do
      {_minga_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :tab_width, 46
        """)

      Minga.SafeMode.put(true)

      on_exit(fn ->
        Minga.SafeMode.put(false)
        cleanup.()
      end)

      name = :"loader_safe_reload_#{System.unique_integer([:positive])}"
      {:ok, pid} = Loader.start_link(name: name, config_home: config_home)
      assert Options.get(test_options_server(), :tab_width) == 2

      assert :ok = Loader.reload(pid)
      assert Options.get(test_options_server(), :tab_width) == 46
    end
  end

  describe "loading onboarding-managed configs" do
    test "loads empty and comments-only config.exs files after OnboardingWriter writes managed options" do
      choices = %{
        editing_model: :cua,
        theme: :astrodark,
        font_family: "JetBrains Mono",
        font_size: 15,
        font_ligatures: false
      }

      for {label, initial} <- [
            {"empty", ""},
            {"comments-only", "# User config\n# Keep these comments\n"}
          ] do
        {minga_dir, config_home, cleanup} = make_config_dir(initial)
        on_exit(cleanup)
        config_path = Path.join(minga_dir, "config.exs")

        assert :ok = OnboardingWriter.write(choices, path: config_path, mode: :managed)

        options = start_supervised!({Options, name: nil}, id: {:options, label})
        keymap = start_supervised!({KeymapActive, name: nil}, id: {:keymap, label})

        loader =
          start_supervised!(
            {Loader,
             name: nil, config_home: config_home, options_server: options, keymap_server: keymap},
            id: {:loader, label}
          )

        assert Loader.load_error(loader) == nil
        assert Loader.config_eval_failure(loader) == nil
        assert Options.get(options, :editing_model) == :cua
        assert Options.get(options, :theme) == :astrodark
        assert Options.get(options, :font_family) == "JetBrains Mono"
        assert Options.get(options, :font_size) == 15
        assert Options.get(options, :font_ligatures) == false

        if initial != "" do
          assert File.read!(config_path) =~ "# Keep these comments"
        end
      end
    end

    test "loads hand-written non-DSL config.exs and preserves unrelated code" do
      initial = """
      # Hand-written config without `use Minga.Config`
      computed_width = 3 * 2
      Minga.Config.set(:tab_width, computed_width)
      Minga.Config.bind(:normal, "SPC y", :yank_all, "Yank all")
      """

      {minga_dir, config_home, cleanup} = make_config_dir(initial)
      on_exit(cleanup)
      config_path = Path.join(minga_dir, "config.exs")

      choices = %{
        editing_model: :cua,
        theme: :catppuccin_latte,
        font_family: "Menlo",
        font_size: 16,
        font_ligatures: true
      }

      assert :ok = OnboardingWriter.write(choices, path: config_path, mode: :managed)

      written = File.read!(config_path)
      assert written =~ "computed_width = 3 * 2"
      assert written =~ "Minga.Config.set(:tab_width, computed_width)"
      assert written =~ ~s|Minga.Config.bind(:normal, "SPC y", :yank_all, "Yank all")|

      loader = start_supervised_loader(name: nil, config_home: config_home)

      assert Loader.load_error(loader) == nil
      assert Loader.config_eval_failure(loader) == nil
      assert Options.get(test_options_server(), :tab_width) == 6
      assert Options.get(test_options_server(), :editing_model) == :cua
      assert Options.get(test_options_server(), :theme) == :catppuccin_latte
      assert Options.get(test_options_server(), :font_family) == "Menlo"
      assert Options.get(test_options_server(), :font_size) == 16
      assert Options.get(test_options_server(), :font_ligatures) == true

      trie = KeymapActive.leader_trie(Process.get(:minga_config_keymap))

      assert {:command, :yank_all} =
               Minga.Keymap.Bindings.lookup(trie, {?y, 0})
    end

    test "loads hand-written config that aliases Minga.Config as Minga without resolving through the alias" do
      initial = """
      alias Minga.Config, as: Minga
      Minga.set(:tab_width, 6)
      """

      {minga_dir, config_home, cleanup} = make_config_dir(initial)
      on_exit(cleanup)
      config_path = Path.join(minga_dir, "config.exs")

      choices = %{
        editing_model: :cua,
        theme: :astrodark,
        font_family: "Menlo",
        font_size: 16,
        font_ligatures: true
      }

      assert :ok = OnboardingWriter.write(choices, path: config_path, mode: :managed)

      written = File.read!(config_path)
      assert written =~ "alias Minga.Config, as: Minga"
      assert written =~ "Minga.set(:tab_width, 6)"
      assert written =~ "Elixir.Minga.Config.set(:editing_model, :cua)"

      loader = start_supervised_loader(name: nil, config_home: config_home)

      assert Loader.load_error(loader) == nil
      assert Loader.config_eval_failure(loader) == nil
      assert Options.get(test_options_server(), :tab_width) == 6
      assert Options.get(test_options_server(), :editing_model) == :cua
      assert Options.get(test_options_server(), :theme) == :astrodark
      assert Options.get(test_options_server(), :font_family) == "Menlo"
      assert Options.get(test_options_server(), :font_size) == 16
      assert Options.get(test_options_server(), :font_ligatures) == true
    end

    test "repeating setup replaces the existing managed block and keeps non-DSL config loadable" do
      initial = """
      # Before managed block (no `use Minga.Config`)
      Minga.Config.set(:tab_width, 4)

      # BEGIN minga onboarding (managed by :setup)
      set :editing_model, :vim
      set :theme, :catppuccin_frappe
      # END minga onboarding

      # After managed block
      Minga.Config.set(:scroll_margin, 9)
      """

      {minga_dir, config_home, cleanup} = make_config_dir(initial)
      on_exit(cleanup)
      config_path = Path.join(minga_dir, "config.exs")

      first = %{editing_model: :cua, theme: :astrodark, font_size: 15}
      assert :ok = OnboardingWriter.write(first, path: config_path, mode: :managed)

      loader = start_supervised_loader(name: nil, config_home: config_home)
      assert Loader.load_error(loader) == nil
      assert Loader.config_eval_failure(loader) == nil
      assert Options.get(test_options_server(), :tab_width) == 4
      assert Options.get(test_options_server(), :scroll_margin) == 9
      assert Options.get(test_options_server(), :editing_model) == :cua
      assert Options.get(test_options_server(), :theme) == :astrodark
      assert Options.get(test_options_server(), :font_size) == 15

      second = %{editing_model: :vim, theme: :catppuccin_latte, font_size: 18}
      assert :ok = OnboardingWriter.write(second, path: config_path, mode: :managed)

      content = File.read!(config_path)
      assert [_single_begin] = Regex.scan(~r/# BEGIN minga onboarding/, content)
      assert [_single_end] = Regex.scan(~r/# END minga onboarding/, content)
      assert content =~ "# Before managed block"
      assert content =~ "# After managed block"
      refute content =~ ":astrodark"

      assert :ok = Loader.reload(loader)
      assert Loader.load_error(loader) == nil
      assert Loader.config_eval_failure(loader) == nil
      assert Options.get(test_options_server(), :tab_width) == 4
      assert Options.get(test_options_server(), :scroll_margin) == 9
      assert Options.get(test_options_server(), :editing_model) == :vim
      assert Options.get(test_options_server(), :theme) == :catppuccin_latte
      assert Options.get(test_options_server(), :font_size) == 18
    end

    test "preserves marker text inside a multiline string and applies new settings via Loader" do
      initial = """
      example = \"\"\"
      # BEGIN minga onboarding (managed by :setup)
      set :theme, :catppuccin_frappe
      # END minga onboarding
      \"\"\"

      Minga.Config.set(:tab_width, if(String.contains?(example, "set :theme, :catppuccin_frappe"), do: 6, else: 2))
      """

      {minga_dir, config_home, cleanup} = make_config_dir(initial)
      on_exit(cleanup)
      config_path = Path.join(minga_dir, "config.exs")

      choices = %{
        editing_model: :cua,
        theme: :astrodark,
        font_size: 17
      }

      assert :ok = OnboardingWriter.write(choices, path: config_path, mode: :managed)

      written = File.read!(config_path)
      assert written =~ "set :theme, :catppuccin_frappe"
      assert written =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert written =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert written =~ "Elixir.Minga.Config.set(:font_size, 17)"

      loader = start_supervised_loader(name: nil, config_home: config_home)

      assert Loader.load_error(loader) == nil
      assert Loader.config_eval_failure(loader) == nil
      assert Options.get(test_options_server(), :tab_width) == 6
      assert Options.get(test_options_server(), :editing_model) == :cua
      assert Options.get(test_options_server(), :theme) == :astrodark
      assert Options.get(test_options_server(), :font_size) == 17
    end

    test "preserves string interpolation containing marker comments, replaces the real managed block, and reloads cleanly" do
      initial = """
      banner = \"\"\"
      sample \#{
      # BEGIN minga onboarding (managed by :setup)
      "interpolated_marker_value"
      # END minga onboarding
      }
      \"\"\"

      Minga.Config.set(:tab_width, if(String.contains?(banner, "interpolated_marker_value"), do: 6, else: 2))

      # BEGIN minga onboarding (managed by :setup)
      set :editing_model, :vim
      set :theme, :catppuccin_frappe
      # END minga onboarding
      """

      {minga_dir, config_home, cleanup} = make_config_dir(initial)
      on_exit(cleanup)
      config_path = Path.join(minga_dir, "config.exs")

      choices = %{
        editing_model: :cua,
        theme: :astrodark,
        font_size: 17
      }

      assert :ok = OnboardingWriter.write(choices, path: config_path, mode: :managed)

      written = File.read!(config_path)
      assert written =~ ~s|"interpolated_marker_value"|
      refute written =~ "set :editing_model, :vim"
      refute written =~ "set :theme, :catppuccin_frappe"
      assert written =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert written =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert written =~ "Elixir.Minga.Config.set(:font_size, 17)"

      loader = start_supervised_loader(name: nil, config_home: config_home)
      assert Loader.load_error(loader) == nil
      assert Loader.config_eval_failure(loader) == nil
      assert Options.get(test_options_server(), :tab_width) == 6
      assert Options.get(test_options_server(), :editing_model) == :cua
      assert Options.get(test_options_server(), :theme) == :astrodark
      assert Options.get(test_options_server(), :font_size) == 17

      assert :ok =
               OnboardingWriter.write(
                 %{editing_model: :vim, theme: :catppuccin_latte, font_size: 14},
                 path: config_path,
                 mode: :managed
               )

      assert :ok = Loader.reload(loader)
      assert Loader.load_error(loader) == nil
      assert Loader.config_eval_failure(loader) == nil
      assert Options.get(test_options_server(), :tab_width) == 6
      assert Options.get(test_options_server(), :editing_model) == :vim
      assert Options.get(test_options_server(), :theme) == :catppuccin_latte
      assert Options.get(test_options_server(), :font_size) == 14
    end

    test "preserves parenthesized dotted-call receiver containing marker comments, replaces the real block, and loads cleanly" do
      initial = """
      custom = (
      # BEGIN minga onboarding (managed by :setup)
      %{tab_width: 6}
      # END minga onboarding
      ).tab_width

      Minga.Config.set(:tab_width, custom)

      # BEGIN minga onboarding (managed by :setup)
      set :editing_model, :vim
      set :font_size, 12
      # END minga onboarding
      """

      {minga_dir, config_home, cleanup} = make_config_dir(initial)
      on_exit(cleanup)
      config_path = Path.join(minga_dir, "config.exs")

      choices = %{
        editing_model: :cua,
        theme: :astrodark,
        font_size: 16
      }

      assert :ok = OnboardingWriter.write(choices, path: config_path, mode: :managed)

      written = File.read!(config_path)
      assert written =~ "%{tab_width: 6}"
      assert written =~ ").tab_width"
      refute written =~ "set :editing_model, :vim"
      refute written =~ "set :font_size, 12"
      assert written =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert written =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert written =~ "Elixir.Minga.Config.set(:font_size, 16)"

      loader = start_supervised_loader(name: nil, config_home: config_home)
      assert Loader.load_error(loader) == nil
      assert Loader.config_eval_failure(loader) == nil
      assert Options.get(test_options_server(), :tab_width) == 6
      assert Options.get(test_options_server(), :editing_model) == :cua
      assert Options.get(test_options_server(), :theme) == :astrodark
      assert Options.get(test_options_server(), :font_size) == 16
    end

    test "preserves parenthesized unary expression with continuation-backslash lines and no trailing newline through Loader" do
      initial =
        "(\n# BEGIN minga onboarding\n\\\nnot\n(Minga.Config.set(:tab_width, 6) != :ok)\n# END minga onboarding\n\\\n)"

      {minga_dir, config_home, cleanup} = make_config_dir(initial)
      on_exit(cleanup)
      config_path = Path.join(minga_dir, "config.exs")

      choices = %{editing_model: :cua, theme: :astrodark, font_size: 16}
      assert :ok = OnboardingWriter.write(choices, path: config_path, mode: :managed)

      written = File.read!(config_path)
      assert written =~ "Minga.Config.set(:tab_width, 6)"
      assert written =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert written =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert written =~ "Elixir.Minga.Config.set(:font_size, 16)"

      loader = start_supervised_loader(name: nil, config_home: config_home)
      assert Loader.load_error(loader) == nil
      assert Loader.config_eval_failure(loader) == nil
      assert Options.get(test_options_server(), :tab_width) == 6
      assert Options.get(test_options_server(), :editing_model) == :cua
      assert Options.get(test_options_server(), :theme) == :astrodark
      assert Options.get(test_options_server(), :font_size) == 16
    end

    test "replaces a managed block immediately after a trailing continuation backslash on repeat setup and loads cleanly" do
      initial =
        "Minga.Config.set(:tab_width, 6) \\\n" <>
          "# BEGIN minga onboarding (managed by :setup)\n" <>
          "set :editing_model, :vim\n" <>
          "set :theme, :catppuccin_frappe\n" <>
          "# END minga onboarding\n"

      {minga_dir, config_home, cleanup} = make_config_dir(initial)
      on_exit(cleanup)
      config_path = Path.join(minga_dir, "config.exs")

      assert :ok =
               OnboardingWriter.write(%{editing_model: :cua, theme: :astrodark, font_size: 16},
                 path: config_path,
                 mode: :managed
               )

      assert :ok =
               OnboardingWriter.write(
                 %{editing_model: :vim, theme: :catppuccin_latte, font_size: 15},
                 path: config_path,
                 mode: :managed
               )

      written = File.read!(config_path)
      assert [_single_begin] = Regex.scan(~r/# BEGIN minga onboarding/, written)
      assert [_single_end] = Regex.scan(~r/# END minga onboarding/, written)
      assert written =~ "Minga.Config.set(:tab_width, 6) \\"
      refute written =~ "set :theme, :catppuccin_frappe"
      refute written =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert written =~ "Elixir.Minga.Config.set(:theme, :catppuccin_latte)"

      loader = start_supervised_loader(name: nil, config_home: config_home)
      assert Loader.load_error(loader) == nil
      assert Loader.config_eval_failure(loader) == nil
      assert Options.get(test_options_server(), :tab_width) == 6
      assert Options.get(test_options_server(), :editing_model) == :vim
      assert Options.get(test_options_server(), :theme) == :catppuccin_latte
      assert Options.get(test_options_server(), :font_size) == 15
    end
  end

  describe "explicit project trust consent (#4340)" do
    test "untrusted project loads only user config, reports calm message, and loads once explicitly trusted" do
      {_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :tab_width, 2
        set :agent_mcp_servers, [%{name: "global_srv", command: "true"}]
        """)

      on_exit(cleanup)

      root =
        Path.join(System.tmp_dir!(), "minga_consent_proj_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(root, ".minga"))
      File.write!(Path.join(root, ".minga.exs"), "use Minga.Config\nset :tab_width, 8\n")

      File.write!(
        Path.join([root, ".minga", "mcp.json"]),
        ~s({"mcpServers":{"project_srv":{"command":"true"}}})
      )

      on_exit(fn -> File.rm_rf!(root) end)

      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      store = test_consent_store(config_home)
      pid = start_loader(config_home, root, consent_store: store, trust?: false)

      # Only user config loaded; project config and MCP server were not loaded.
      assert Options.get(test_options_server(), :tab_width) == 2
      assert [%{name: "global_srv"}] = Options.get(test_options_server(), :agent_mcp_servers)
      assert Loader.project_config(pid) == {:untrusted, canonical, :never_trusted}

      assert Loader.project_config_message(Loader.project_config(pid)) =~
               "is not trusted yet. Run :trust to inspect and load it."

      # Explicit consent + reload loads project config and MCP server.
      {:ok, ^canonical, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)
      assert :ok = Loader.reload(pid)
      assert Options.get(test_options_server(), :tab_width) == 8

      server_names =
        Options.get(test_options_server(), :agent_mcp_servers)
        |> Enum.map(& &1.name)
        |> Enum.sort()

      assert server_names == ["global_srv", "project_srv"]
      assert {:loaded, ^canonical, files, []} = Loader.project_config(pid)

      assert Enum.map(files, &Path.relative_to(&1, canonical)) == [
               ".minga.exs",
               ".minga/mcp.json"
             ]

      # Changing .minga.exs invalidates the stored digest and blocks project load on reload.
      File.write!(Path.join(root, ".minga.exs"), "use Minga.Config\nset :tab_width, 4\n")
      assert :ok = Loader.reload(pid)
      assert Options.get(test_options_server(), :tab_width) == 2
      assert [%{name: "global_srv"}] = Options.get(test_options_server(), :agent_mcp_servers)
      assert Loader.project_config(pid) == {:untrusted, canonical, :changed}

      assert Loader.project_config_message(Loader.project_config(pid)) =~
               "changed since you trusted it. Run :trust to inspect and reload it."

      # Re-trusting reloads the modified config; revoking trust unloads it cleanly.
      {:ok, ^canonical, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)
      assert :ok = Loader.reload(pid)
      assert Options.get(test_options_server(), :tab_width) == 4

      :ok = Consent.untrust!(root, store_path: store, broadcast?: false)
      assert :ok = Loader.reload(pid)
      assert Options.get(test_options_server(), :tab_width) == 2
      assert Loader.project_config(pid) == {:untrusted, canonical, :never_trusted}
    end

    test "untrusted startup project with plugins never registers plugins and does not block global reload" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\nset :tab_width, 2\n")
      on_exit(cleanup)

      root =
        Path.join(
          System.tmp_dir!(),
          "minga_consent_plugin_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(Path.join([root, ".minga", "plugins", "untrusted_marker_plugin"]))
      File.write!(Path.join(root, ".minga.exs"), "use Minga.Config\nset :tab_width, 8\n")
      on_exit(fn -> File.rm_rf!(root) end)

      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      store = test_consent_store(config_home)
      pid = start_loader(config_home, root, consent_store: store, trust?: false)

      assert ExtRegistry.get(:untrusted_marker_plugin) == :error
      assert Options.get(test_options_server(), :tab_width) == 2
      assert Loader.project_config(pid) == {:untrusted, canonical, :never_trusted}

      # Global reload stays clean; trusting mid-session admits restart notice for plugins while preserving trust.
      {:ok, ^canonical, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)
      assert :ok = Loader.reload(pid)
      assert ExtRegistry.get(:untrusted_marker_plugin) == :error
      assert Loader.project_config(pid) == {:refused, root, :extensions_need_restart}

      # A fresh start with the stored trust loads the project and plugin.
      restarted = start_loader(config_home, root, consent_store: store, trust?: false)
      assert Options.get(test_options_server(), :tab_width) == 8
      assert {:ok, _entry} = ExtRegistry.get(:untrusted_marker_plugin)
      assert {:loaded, ^canonical, _files, []} = Loader.project_config(restarted)
    end

    test "revoking trust on a startup project that declares an extension withdraws settings and hooks on reload" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\nset :tab_width, 2\n")
      on_exit(cleanup)

      root =
        Path.join(
          System.tmp_dir!(),
          "minga_revoke_ext_#{System.unique_integer([:positive])}"
        )

      ext_dir = Path.join([root, "ext"])
      File.mkdir_p!(ext_dir)
      on_exit(fn -> File.rm_rf!(root) end)

      File.write!(Path.join(ext_dir, "ext.ex"), "defmodule RevokedExtProbe, do: :ok\n")

      File.write!(
        Path.join(root, ".minga.exs"),
        """
        use Minga.Config
        set :tab_width, 8
        extension :revoked_ext_probe, path: "ext"
        on :after_save, fn _buf -> :ok end
        """
      )

      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      store = test_consent_store(config_home)
      {:ok, ^canonical, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)

      pid = start_loader(config_home, root, consent_store: store, trust?: false)
      assert Options.get(test_options_server(), :tab_width) == 8
      assert {:loaded, ^canonical, _files, []} = Loader.project_config(pid)

      :ok = Consent.untrust!(root, store_path: store, broadcast?: false)
      assert :ok = Loader.reload(pid)
      assert Options.get(test_options_server(), :tab_width) == 2
      assert ExtRegistry.get(:revoked_ext_probe) == :error
      assert Loader.project_config(pid) == {:untrusted, canonical, :never_trusted}
    end

    test "removing the last trusted .minga.exs that declared an extension withdraws its settings and hooks on reload" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\nset :tab_width, 2\n")
      on_exit(cleanup)

      root =
        Path.join(
          System.tmp_dir!(),
          "minga_remove_ext_#{System.unique_integer([:positive])}"
        )

      ext_dir = Path.join([root, "ext"])
      File.mkdir_p!(ext_dir)
      on_exit(fn -> File.rm_rf!(root) end)

      File.write!(Path.join(ext_dir, "ext.ex"), "defmodule RemovedExtProbe, do: :ok\n")

      File.write!(
        Path.join(root, ".minga.exs"),
        """
        use Minga.Config
        set :tab_width, 8
        extension :removed_ext_probe, path: "ext"
        on :after_save, fn _buf -> :ok end
        """
      )

      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      store = test_consent_store(config_home)
      {:ok, ^canonical, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)

      pid = start_loader(config_home, root, consent_store: store, trust?: false)
      assert Options.get(test_options_server(), :tab_width) == 8
      assert {:loaded, ^canonical, _files, []} = Loader.project_config(pid)

      File.rm!(Path.join(root, ".minga.exs"))
      assert :ok = Loader.reload(pid)
      assert Options.get(test_options_server(), :tab_width) == 2
      assert ExtRegistry.get(:removed_ext_probe) == :error
      assert {:loaded, ^canonical, [], []} = Loader.project_config(pid)
    end

    test "revoking trust after editing a running local extension still withdraws settings and extension contributions" do
      ensure_extension_runtime()
      suffix = System.unique_integer([:positive])
      ext_name = :"edited_revoke_ext_#{suffix}"
      ext_module = Module.concat(["EditedRevokeExt#{suffix}"])
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\nset :tab_width, 2\n")
      on_exit(cleanup)

      root = Path.join(System.tmp_dir!(), "minga_edited_revoke_#{suffix}")
      ext_dir = Path.join(root, "ext")
      ext_file = Path.join(ext_dir, "extension.ex")
      File.mkdir_p!(ext_dir)
      on_exit(fn -> File.rm_rf!(root) end)

      ext_source = """
      defmodule #{inspect(ext_module)} do
        use Minga.Extension
        @impl true
        def name, do: #{inspect(ext_name)}
        @impl true
        def description, do: "Edited revoked local extension"
        @impl true
        def version, do: "1.0.0"
        @impl true
        def init(_config), do: {:ok, %{}}
      end
      """

      File.write!(ext_file, ext_source)

      File.write!(
        Path.join(root, ".minga.exs"),
        """
        use Minga.Config
        set :tab_width, 8
        extension #{inspect(ext_name)}, path: "ext"
        """
      )

      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      store = test_consent_store(config_home)
      {:ok, ^canonical, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)

      pid =
        start_supervised_loader(
          name: nil,
          config_home: config_home,
          project_root: root,
          consent_store: store,
          load_extensions: true
        )

      assert Options.get(test_options_server(), :tab_width) == 8
      assert {:ok, %{status: :running}} = ExtRegistry.get(ext_name)

      # Edit the running local extension source before revoking trust and reloading.
      File.write!(ext_file, ext_source <> "# harmless edit\n")
      :ok = Consent.untrust!(root, store_path: store, broadcast?: false)

      assert :ok = Loader.reload(pid)
      assert Options.get(test_options_server(), :tab_width) == 2
      assert ExtRegistry.get(ext_name) == :error
      assert Loader.project_config(pid) == {:untrusted, canonical, :never_trusted}
    end

    test "revoking trust withdraws commands and inference routes from an in-use project extension while its lease drains" do
      ensure_extension_runtime()
      suffix = System.unique_integer([:positive])
      ext_name = :"revoked_busy_ext_#{suffix}"
      ext_module = Module.concat(["RevokedBusyExt#{suffix}"])
      cmd_name = :"revoked_busy_cmd_#{suffix}"
      route_id = "revoked-busy-route-#{suffix}"
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\nset :tab_width, 2\n")
      on_exit(cleanup)

      root = Path.join(System.tmp_dir!(), "minga_revoke_busy_#{suffix}")
      ext_dir = Path.join(root, "ext")
      File.mkdir_p!(ext_dir)
      on_exit(fn -> File.rm_rf!(root) end)

      File.write!(Path.join(ext_dir, "extension.ex"), """
      defmodule #{inspect(ext_module)} do
        use Minga.Extension
        @impl true
        def name, do: #{inspect(ext_name)}
        @impl true
        def description, do: "Revoked busy project extension"
        @impl true
        def version, do: "1.0.0"
        @impl true
        def init(_config) do
          cmd = %Minga.Command{
            name: #{inspect(cmd_name)},
            description: "Busy project command",
            execute: fn state -> state end
          }

          :ok =
            Minga.Command.Registry.register_command(
              Minga.Command.Registry,
              {:extension, #{inspect(ext_name)}},
              cmd
            )

          {:ok, _reporter} =
            MingaAgent.InferenceRouteRegistry.register(
              MingaAgent.InferenceRouteRegistry,
              [
                source: {:extension, #{inspect(ext_name)}},
                id: #{inspect(route_id)},
                module: MingaAgent.Test.FixtureInferenceRoute,
                display_name: "Revoked busy route"
              ],
              config: [models: [MingaAgent.Test.FixtureInferenceRoute.model(id: "revoked-model")]]
            )

          {:ok, %{}}
        end
      end
      """)

      File.write!(
        Path.join(root, ".minga.exs"),
        """
        use Minga.Config
        set :tab_width, 8
        extension #{inspect(ext_name)}, path: "ext"
        """
      )

      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      store = test_consent_store(config_home)
      {:ok, ^canonical, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)

      pid =
        start_supervised_loader(
          name: nil,
          config_home: config_home,
          project_root: root,
          consent_store: store,
          load_extensions: true
        )

      _generation = start_publication_generation(pid)

      assert Options.get(test_options_server(), :tab_width) == 8
      assert {:ok, %{status: :running, pid: ext_pid}} = ExtRegistry.get(ext_name)
      assert {:ok, _cmd} = CommandRegistry.lookup(CommandRegistry, cmd_name)

      assert {:ok, _route} =
               MingaAgent.InferenceRouteRegistry.lookup(
                 MingaAgent.InferenceRouteRegistry,
                 route_id
               )

      source = {:extension, ext_name}
      assert {:ok, host} = Publication.host()
      assert {:ok, origin} = CodeLease.publication_origin(source, host)

      assert :ok =
               Minga.Extension.InvocationContext.with_publication(
                 source,
                 origin,
                 fn ->
                   Minga.Extension.Panel.set(ext_name, "busy_panel", %{title: "Live"})
                 end
               )

      assert {_ver, [_ | _] = panels_before} = Publication.visible_panels(host)
      assert Enum.any?(panels_before, fn slot -> slot.origin.source == source end)

      assert {:ok, lease} = CodeLease.lease(source, ext_module, :inference_route)

      on_exit(fn ->
        _ = CodeLease.release(lease)
      end)

      :ok = Consent.untrust!(root, store_path: store, broadcast?: false)
      assert {:error, message} = Loader.reload(pid)
      assert message =~ "Withdrew commands and contributions for untrusted project extensions"
      assert Options.get(test_options_server(), :tab_width) == 2
      assert CommandRegistry.lookup(CommandRegistry, cmd_name) == :error

      assert {:error, :not_found} =
               MingaAgent.InferenceRouteRegistry.lookup(
                 MingaAgent.InferenceRouteRegistry,
                 route_id
               )

      # Callback admission is closed for new panel actions while the old lease remains held.
      assert {:error, _reason} = CodeLease.lease(source, ext_module, :panel)

      # Mounted panel publication is retired and unavailable.
      assert {_ver, panels_after} = Publication.visible_panels(host)
      refute Enum.any?(panels_after, fn slot -> slot.origin.source == source end)

      assert {:error, :stale_activation} =
               Minga.Extension.InvocationContext.with_publication(
                 source,
                 origin,
                 fn ->
                   Minga.Extension.Panel.set(ext_name, "busy_panel", %{title: "After revoke"})
                 end
               )

      assert Process.alive?(ext_pid)
      assert Loader.project_config(pid) == {:untrusted, canonical, :never_trusted}

      # Release the lease and reload while the publication context is still live so the revoked fixture stops cleanly.
      :ok = CodeLease.release(lease)
      assert :ok = Loader.reload(pid)
      assert ExtRegistry.get(ext_name) == :error
      refute Process.alive?(ext_pid)
    end

    test "dynamic uninspectable mcp_server declaration in .minga.exs is withheld on load" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\nset :tab_width, 2\n")
      on_exit(cleanup)

      root =
        Path.join(
          System.tmp_dir!(),
          "minga_dyn_mcp_#{System.unique_integer([:positive])}"
        )

      scripts = Path.join(root, "scripts")
      exe = Path.join(scripts, "dyn_srv.sh")
      File.mkdir_p!(scripts)
      File.write!(exe, "#!/bin/sh\nexit 0\n")
      File.chmod!(exe, 0o755)
      on_exit(fn -> File.rm_rf!(root) end)

      File.write!(
        Path.join(root, ".minga.exs"),
        """
        use Minga.Config
        cmd = Path.join("scripts", "dyn_srv.sh")
        mcp_server "dyn_srv", command: cmd
        """
      )

      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      store = test_consent_store(config_home)
      {:ok, ^canonical, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)

      pid = start_loader(config_home, root, consent_store: store, trust?: false)
      assert Options.get(test_options_server(), :agent_mcp_servers) == []

      assert Loader.project_config_error(pid) =~
               "could not be matched to approved project trust inspection"
    end

    test "Loader withholds unreadable file-backed MCP executables for both mcp.json and mcp_server" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\nset :tab_width, 2\n")
      on_exit(cleanup)

      root =
        Path.join(
          System.tmp_dir!(),
          "minga_unreadable_mcp_#{System.unique_integer([:positive])}"
        )

      scripts = Path.join(root, "scripts")
      exe = Path.join(scripts, "locked_srv.sh")
      File.mkdir_p!(scripts)
      File.mkdir_p!(Path.join(root, ".minga"))
      File.write!(exe, "#!/bin/sh\nexit 0\n")
      File.chmod!(exe, 0o100)

      on_exit(fn ->
        File.chmod(exe, 0o755)
        File.rm_rf!(root)
      end)

      store = test_consent_store(config_home)

      # 1. .minga/mcp.json
      File.write!(
        Path.join([root, ".minga", "mcp.json"]),
        ~s({"mcpServers":{"locked_srv":{"command":"scripts/locked_srv.sh"}}})
      )

      {:ok, _canon, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)
      pid_json = start_loader(config_home, root, consent_store: store, trust?: false)
      assert Options.get(test_options_server(), :agent_mcp_servers) == []
      assert Loader.load_error(pid_json) =~ "locked_srv not loaded"

      # 2. .minga.exs mcp_server helper
      File.rm!(Path.join([root, ".minga", "mcp.json"]))

      File.write!(
        Path.join(root, ".minga.exs"),
        ~s(use Minga.Config\nmcp_server "locked_srv", command: "scripts/locked_srv.sh"\n)
      )

      {:ok, _canon, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)
      pid_dsl = start_loader(config_home, root, consent_store: store, trust?: false)
      assert Options.get(test_options_server(), :agent_mcp_servers) == []
      assert Loader.project_config_error(pid_dsl) =~ "locked_srv not loaded"
    end

    test "Loader admits and digests a readable system-owned absolute MCP executable" do
      {_dir, config_home, cleanup} = make_config_dir("use Minga.Config\nset :tab_width, 2\n")
      on_exit(cleanup)

      root =
        Path.join(
          System.tmp_dir!(),
          "minga_sys_mcp_#{System.unique_integer([:positive])}"
        )

      system_exe = System.find_executable("true")
      assert is_binary(system_exe)
      File.mkdir_p!(Path.join(root, ".minga"))
      on_exit(fn -> File.rm_rf!(root) end)

      File.write!(
        Path.join([root, ".minga", "mcp.json"]),
        ~s({"mcpServers":{"sys_srv":{"command":#{JSON.encode!(system_exe)}}}})
      )

      store = test_consent_store(config_home)
      {:ok, _canon, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)
      pid = start_loader(config_home, root, consent_store: store, trust?: false)
      assert Loader.load_error(pid) == nil

      assert [%{name: "sys_srv", executable_digest: digest}] =
               Options.get(test_options_server(), :agent_mcp_servers)

      assert is_binary(digest)
    end

    test "revoking trust withdraws project settings and hooks even when global extension declaration changed" do
      {minga_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :tab_width, 2
        """)

      on_exit(cleanup)

      root =
        Path.join(
          System.tmp_dir!(),
          "minga_withdraw_pending_global_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)

      File.write!(
        Path.join(root, ".minga.exs"),
        """
        use Minga.Config
        set :tab_width, 8
        on :after_save, fn pid -> send(pid, :revoked_hook_ran) end
        """
      )

      store = test_consent_store(config_home)
      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      {:ok, ^canonical, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)

      pid = start_loader(config_home, root, consent_store: store, trust?: false)
      assert {:loaded, ^canonical, [_], []} = Loader.project_config(pid)
      assert Options.get(test_options_server(), :tab_width) == 8
      Minga.Config.Hooks.run(:after_save, [self()])
      assert_receive :revoked_hook_ran

      # Edit global config.exs to add an extension declaration that requires restart, and set a sentinel option.
      File.write!(
        Path.join(minga_dir, "config.exs"),
        """
        use Minga.Config
        set :tab_width, 6
        extension :pending_global_ext, path: "/nonexistent/pending_global_ext"
        """
      )

      :ok = Consent.untrust!(root, store_path: store, broadcast?: false)

      assert {:error, error} = Loader.reload(pid)
      assert error =~ "Extension declarations changed; restart Minga before config reload"
      assert {:untrusted, ^canonical, :never_trusted} = Loader.project_config(pid)
      assert Options.get(test_options_server(), :tab_width) == 2
      Minga.Config.Hooks.run(:after_save, [self()])
      :sys.get_state(Minga.Config.Hooks)
      refute_received :revoked_hook_ran
      assert :error = ExtRegistry.get(:pending_global_ext)
    end

    test "revoking trust withdraws project settings and hooks even when a user module changed" do
      {minga_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :tab_width, 2
        """)

      on_exit(cleanup)

      modules_dir = Path.join(minga_dir, "modules")
      File.mkdir_p!(modules_dir)
      module_path = Path.join(modules_dir, "helper.ex")
      mod = :"Minga.UserModuleWithdrawTest#{System.unique_integer([:positive])}"
      File.write!(module_path, "defmodule #{inspect(mod)}, do: def(version, do: 1)\n")

      root =
        Path.join(
          System.tmp_dir!(),
          "minga_withdraw_user_mod_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)

      File.write!(
        Path.join(root, ".minga.exs"),
        """
        use Minga.Config
        set :tab_width, 8
        on :after_save, fn pid -> send(pid, :revoked_mod_hook_ran) end
        """
      )

      store = test_consent_store(config_home)
      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      {:ok, ^canonical, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)

      pid = start_loader(config_home, root, consent_store: store, trust?: false)
      assert {:loaded, ^canonical, [_], []} = Loader.project_config(pid)
      assert Options.get(test_options_server(), :tab_width) == 8
      Minga.Config.Hooks.run(:after_save, [self()])
      assert_receive :revoked_mod_hook_ran

      # Edit the user module on disk (and global config sentinel) so reload requires restart.
      File.write!(module_path, "defmodule #{inspect(mod)}, do: def(version, do: 2)\n")
      File.write!(Path.join(minga_dir, "config.exs"), "use Minga.Config\nset :tab_width, 6\n")

      :ok = Consent.untrust!(root, store_path: store, broadcast?: false)

      assert {:error, error} = Loader.reload(pid)
      assert error =~ "User module restart required before config reload"
      assert {:untrusted, ^canonical, :never_trusted} = Loader.project_config(pid)
      assert Options.get(test_options_server(), :tab_width) == 2
      Minga.Config.Hooks.run(:after_save, [self()])
      :sys.get_state(Minga.Config.Hooks)
      refute_received :revoked_mod_hook_ran

      # A subsequent ordinary reload must still report the pending user module restart.
      assert {:error, "User module restart required before config reload"} = Loader.reload(pid)
    end

    test "revoking trust does not evaluate pending after.exs edits" do
      {minga_dir, config_home, cleanup} =
        make_config_dir("""
        use Minga.Config
        set :tab_width, 2
        """)

      on_exit(cleanup)

      after_path = Path.join(minga_dir, "after.exs")
      File.write!(after_path, "use Minga.Config\nset :tab_width, 4\n")

      root =
        Path.join(
          System.tmp_dir!(),
          "minga_withdraw_after_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)
      File.write!(Path.join(root, ".minga.exs"), "use Minga.Config\nset :tab_width, 8\n")

      store = test_consent_store(config_home)
      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      {:ok, ^canonical, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)

      pid = start_loader(config_home, root, consent_store: store, trust?: false)
      assert {:loaded, ^canonical, [_], []} = Loader.project_config(pid)
      assert Options.get(test_options_server(), :tab_width) == 4

      # Edit after.exs AND global config.exs so reload hits the restart guard.
      File.write!(after_path, "use Minga.Config\nset :tab_width, 12\n")

      File.write!(
        Path.join(minga_dir, "config.exs"),
        """
        use Minga.Config
        set :tab_width, 2
        extension :pending_after_ext, path: "/nonexistent/pending_after_ext"
        """
      )

      :ok = Consent.untrust!(root, store_path: store, broadcast?: false)

      assert {:error, error} = Loader.reload(pid)
      assert error =~ "Extension declarations changed; restart Minga before config reload"
      assert {:untrusted, ^canonical, :never_trusted} = Loader.project_config(pid)
      # Replayed the admitted after.exs (4), not the pending edit (12).
      assert Options.get(test_options_server(), :tab_width) == 4
    end

    @tag :heavy
    test "revoking trust keeps an unrelated global extension with a pending restart running" do
      ensure_extension_runtime()
      suffix = System.unique_integer([:positive])
      extension_name = String.to_atom("retained_global_ext_#{suffix}")
      extension_module = Module.concat(["RetainedGlobalExt#{suffix}"])
      cmd_name = String.to_atom("retained_global_cmd_#{suffix}")
      extension_dir = Minga.Test.TempDir.create!()
      source_path = Path.join(extension_dir, "extension.ex")

      source = """
      defmodule #{inspect(extension_module)} do
        use Minga.Extension.Editor
        command(#{inspect(cmd_name)}, "Retained global command", execute: {#{inspect(extension_module)}, :noop})

        def noop(state), do: state

        @impl true
        def name, do: #{inspect(extension_name)}
        @impl true
        def description, do: "Retained global extension fixture"
        @impl true
        def version, do: "1.0.0"
        @impl true
        def init(_config), do: {:ok, %{}}
      end
      """

      File.write!(source_path, source)
      assert ^extension_module = admit_reload_source!(extension_name, extension_dir)

      declaration = "extension #{inspect(extension_name)}, path: #{inspect(extension_dir)}"

      {_minga_dir, config_home, cleanup_config} =
        make_config_dir("use Minga.Config\nset :tab_width, 2\n#{declaration}\n")

      root =
        Path.join(
          System.tmp_dir!(),
          "minga_withdraw_retained_global_#{suffix}"
        )

      File.mkdir_p!(root)
      File.write!(Path.join(root, ".minga.exs"), "use Minga.Config\nset :tab_width, 8\n")

      on_exit(fn ->
        ExtSupervisor.stop_all()
        ExtRegistry.reset()
        File.rm_rf!(root)
        cleanup_config.()
      end)

      store = test_consent_store(config_home)
      {:ok, canonical} = Minga.Project.Root.canonical_path(root)
      {:ok, ^canonical, _digest} = Consent.trust!(root, store_path: store, broadcast?: false)

      pid = start_loader(config_home, root, consent_store: store, trust?: false)
      assert {:loaded, ^canonical, [_], []} = Loader.project_config(pid)
      assert Options.get(test_options_server(), :tab_width) == 8
      assert {:ok, declared} = ExtRegistry.get(extension_name)

      assert {:ok, runtime_pid} =
               ExtSupervisor.start_extension(
                 Minga.Extension.Supervisor,
                 ExtRegistry,
                 extension_name,
                 declared
               )

      assert Process.alive?(runtime_pid)
      assert {:ok, _cmd} = Minga.Command.Registry.lookup(Minga.Command.Registry, cmd_name)

      # Stage an updated artifact on disk so the global extension has a pending restart.
      File.write!(source_path, String.replace(source, "\"1.0.0\"", "\"2.0.0\""))
      assert extension_name in ExtSupervisor.pending_artifact_restarts(ExtRegistry)

      :ok = Consent.untrust!(root, store_path: store, broadcast?: false)

      assert {:error, error} = Loader.reload(pid)
      assert error =~ "Extension restart required before config reload: #{extension_name}"
      assert {:untrusted, ^canonical, :never_trusted} = Loader.project_config(pid)
      assert Options.get(test_options_server(), :tab_width) == 2

      # Running global extension copy and its command remain active until Minga restarts.
      assert Process.alive?(runtime_pid)

      assert {:ok, %{pid: ^runtime_pid, manifest: %{version: "1.0.0"}}} =
               ExtRegistry.get(extension_name)

      assert {:ok, _cmd} = Minga.Command.Registry.lookup(Minga.Command.Registry, cmd_name)
    end
  end

  # ── Helpers ─────────────────────────────────────────────────────────────────

  defp assert_error_fragments(error, {:any, fragments}) do
    assert Enum.any?(fragments, &String.contains?(error, &1))
  end

  defp assert_error_fragments(error, {:all, fragments}) do
    for fragment <- fragments, do: assert(error =~ fragment)
  end

  # Creates a temporary directory structure that mimics XDG_CONFIG_HOME with
  # a minga/config.exs file. Returns `{minga_dir, config_home, cleanup_fn}`.
  # Pass `config_home` as `config_home:` to `Loader.start_link/1`.
  @spec make_config_dir(String.t()) :: {String.t(), String.t(), (-> :ok)}
  defp make_config_dir(config_content) do
    base = Path.join(System.tmp_dir!(), "minga_cfg_#{System.unique_integer([:positive])}")
    minga_dir = Path.join(base, "minga")
    File.mkdir_p!(minga_dir)
    File.write!(Path.join(minga_dir, "config.exs"), config_content)

    cleanup = fn ->
      File.rm_rf!(base)
    end

    {minga_dir, base, cleanup}
  end

  @spec start_config_publication_generation(GenServer.server()) :: pid()
  defp start_config_publication_generation(loader) do
    start_supervised!(
      {MingaEditor.GenerationSupervisor,
       boot_publication: true,
       publication_loader: loader,
       mcp_server: :off,
       editor: {MingaEditor, [backend: :headless, rendering: :disabled]}}
    )
  end

  @spec projected_config_cards(MingaEditor.State.t()) :: [Minga.RenderModel.UI.PopoverCard.t()]
  defp projected_config_cards(state) do
    state
    |> MingaEditor.Frontend.Emit.Context.from_editor_state()
    |> MingaEditor.RenderModel.UI.PopoverCardBuilder.build()
    |> Enum.filter(&(&1.surface_id == :extension_panel))
  end

  @spec restore_application_env(atom(), term()) :: :ok
  # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
  defp restore_application_env(key, nil), do: Application.delete_env(:minga, key)
  # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
  defp restore_application_env(key, value), do: Application.put_env(:minga, key, value)

  # A resident extension with one command and, given `keys`, a normal-mode binding for it, so a test can see whether
  # its contributions survive a reload.
  @spec reload_fixture_extension!(String.t(), atom(), atom(), String.t() | nil) :: module()
  defp reload_fixture_extension!(module_suffix, name, command, keys \\ nil) do
    keybind =
      if keys,
        do: "keybind :normal, #{inspect(keys)}, #{inspect(command)}, \"Reload fixture\"",
        else: ""

    ExtensionFixture.resident!("""
    defmodule Minga.TestExtensions.#{module_suffix} do
      use Minga.Extension

      command #{inspect(command)}, "Reload fixture command", execute: {__MODULE__, :run}
      #{keybind}

      @impl true
      def name, do: #{inspect(name)}
      @impl true
      def description, do: "Config reload fixture"
      @impl true
      def version, do: "1.0.0"
      @impl true
      def init(_config), do: {:ok, %{}}

      def run(state), do: state
    end
    """)
  end

  defp admit_reload_source!(name, path) do
    file = Path.join(path, "extension.ex")
    module = file |> File.read!() |> ExtensionFixture.resident!()
    assert application = Application.get_application(module)
    assert {:ok, fingerprint} = CompileCache.source_fingerprint(path, [file])

    assert {:ok, claim} =
             ArtifactAdmission.claim_source_modules({:extension, name}, [module], fingerprint,
               trusted_application: application,
               exclusive_adoption: true
             )

    assert :ok = ArtifactAdmission.commit_attempt(claim)
    module
  end

  # Declares the extensions in a config that sets `tab_width` to 2, with extension loading on. A module is declared
  # by name; a string is a declaration's arguments as written in config. `config.(tab_width)` writes the same
  # declarations with another width, and `raising_config.(tab_width)` sets the width, then raises before declaring.
  @spec start_extensions_for_reload([module() | String.t()]) :: %{
          config_home: String.t(),
          config_path: String.t(),
          config: (pos_integer() -> String.t()),
          raising_config: (pos_integer() -> String.t())
        }
  defp start_extensions_for_reload(declarations) do
    previous_load_extensions = Application.get_env(:minga, :load_extensions)
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :load_extensions, true)
    ensure_extension_runtime()

    extension_lines =
      Enum.map_join(declarations, "\n", fn
        declaration when is_binary(declaration) -> "extension #{declaration}"
        module -> "extension #{inspect(module)}"
      end)

    config = fn tab_width ->
      "use Minga.Config\nset :tab_width, #{tab_width}\n#{extension_lines}\n"
    end

    raising_config = fn tab_width ->
      "use Minga.Config\nset :tab_width, #{tab_width}\nif true, do: raise(\"config broke\")\n" <>
        "#{extension_lines}\n"
    end

    {minga_dir, config_home, cleanup} = make_config_dir(config.(2))

    on_exit(fn ->
      ExtSupervisor.stop_all()
      ExtRegistry.reset()
      restore_application_env(:load_extensions, previous_load_extensions)
      cleanup.()
    end)

    %{
      config_home: config_home,
      config_path: Path.join(minga_dir, "config.exs"),
      config: config,
      raising_config: raising_config
    }
  end

  defp assert_option_event(options, name, value) do
    assert_receive {:minga_event, :option_changed, %{source: ^options} = event}
    assert %{name: ^name, value: ^value} = event
  end

  # An options server that publishes `:option_changed` to this test alone, through its own event registry.
  @spec start_option_events_server!() :: pid()
  defp start_option_events_server! do
    registry = :"#{__MODULE__}.option_events.#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})

    options =
      start_supervised!({Options, name: nil, events_registry: registry}, id: {:options, registry})

    Minga.Events.subscribe(:option_changed, registry)
    Process.put(:minga_config_options, options)
    options
  end

  @spec start_publication_loader(atom(), module()) :: pid()
  defp start_publication_loader(name, module) do
    {_dir, config_home, cleanup} =
      make_config_dir("use Minga.Config\nextension #{inspect(module)}\n")

    on_exit(fn ->
      case ExtRegistry.get(name) do
        {:ok, entry} -> ExtSupervisor.stop_extension(ExtSupervisor, ExtRegistry, name, entry)
        :error -> :ok
      end

      ExtRegistry.unregister(ExtRegistry, name)
      cleanup.()
    end)

    start_supervised_loader(
      name: :"#{name}_loader",
      config_home: config_home,
      load_extensions: true,
      defer_extension_start: true
    )
  end

  @spec start_publication_generation(pid()) :: pid()
  defp start_publication_generation(loader) do
    start_supervised!(
      {GenerationSupervisor,
       boot_publication: true,
       publication_loader: loader,
       mcp_server: :off,
       editor: {MingaEditor, [backend: :headless, rendering: :disabled]}}
    )
  end

  @spec generation_restart_extension(atom(), pos_integer()) :: module()
  defp generation_restart_extension(name, suffix) do
    observer = :erlang.pid_to_list(self())
    started = start_supervised!({Agent, fn -> false end}) |> :erlang.pid_to_list()

    ExtensionFixture.resident!("""
    defmodule Minga.TestExtensions.GenerationRestart#{suffix} do
      use Minga.Extension.Agent

      agent_ui id: "manifest", surface: :dashboard_section,
               payload: [%Minga.RenderModel.UI.ExtensionPanel.Content.Text{text: "Manifest"}]

      @impl true
      def name, do: #{inspect(name)}
      @impl true
      def description, do: "Generation restart fixture"
      @impl true
      def version, do: "1.0.0"
      @impl true
      def init(_opts), do: {:ok, %{}}
      @impl true
      def child_spec(opts), do: %{super(opts) | start: {__MODULE__, :start_child, []}}

      def start_child do
        Agent.start_link(fn ->
          started = :erlang.list_to_pid(~c"#{started}")

          if Agent.get_and_update(started, &{&1, true}) do
            observer = :erlang.list_to_pid(~c"#{observer}")
            monitor = Process.monitor(observer)
            send(observer, {:runtime_starting, self()})

            receive do
              :finish_start -> Process.demonitor(monitor, [:flush])
              {:DOWN, ^monitor, :process, ^observer, _} -> exit(:shutdown)
            end
          end

          :ok
        end)
      end

      def publish_panel(title), do: Minga.Extension.Panel.set(name(), "live", %{title: title})
    end
    """)
  end

  @spec ensure_extension_runtime() :: :ok
  defp ensure_extension_runtime do
    if Process.whereis(ExtRegistry) == nil do
      start_supervised!({ExtRegistry, name: ExtRegistry})
    end

    if Process.whereis(RootSupervisor) == nil do
      start_supervised!({ExtSupervisor, name: RootSupervisor})
    end

    ExtSupervisor.stop_all()
    ExtRegistry.reset()
    :ok
  end
end
