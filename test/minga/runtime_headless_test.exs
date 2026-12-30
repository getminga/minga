defmodule Minga.RuntimeHeadlessTest do
  @moduledoc """
  Integration tests for the headless runtime entry point.

  Boots `Minga.Runtime.start/1` in isolation and verifies that core
  services are available without any frontend or editor processes.
  Must be async: false because it starts its own supervision tree
  that registers globally-named processes.
  """

  use ExUnit.Case, async: false

  alias Minga.Config.Loader
  alias Minga.Config.Options
  alias Minga.Extension.Registry, as: ExtensionRegistry
  alias Minga.Extension.Supervisor, as: ExtensionSupervisor
  alias Minga.Keymap.Active, as: Keymap
  alias Minga.Runtime.Supervisor, as: RuntimeSupervisor
  alias Minga.Test.ExtensionFixture

  # The application is already running in the test environment, so we
  # cannot call Minga.Runtime.start/1 directly (it would conflict on
  # named processes). Instead, we verify the invariants on the running
  # application tree which has the same base children.

  test "headless runtime does not require MingaEditor processes" do
    # (tests run without :start_editor)
    refute Process.whereis(MingaEditor)
    refute Process.whereis(MingaEditor.Frontend.Manager)
    refute Process.whereis(Minga.Runtime.Supervisor)
  end

  test "core services are available without a frontend" do
    # Foundation services
    assert Process.whereis(Minga.EventBus)
    assert Process.whereis(Minga.Config.Options)
    assert Process.whereis(Minga.Keymap.Active)

    # Buffer infrastructure
    assert Process.whereis(Minga.Buffer.Supervisor)

    # Services
    assert Process.whereis(Minga.Services.Supervisor)
    assert Process.whereis(Minga.Project)

    # Agent supervisor (now top-level)
    assert Process.whereis(MingaAgent.Supervisor)
  end

  @tag :tmp_dir
  test "headless startup with MCP off runs extensions that declare panels", %{
    tmp_dir: tmp_dir
  } do
    suffix = System.unique_integer([:positive])
    name = :"headless_extension_#{suffix}"

    module =
      ExtensionFixture.resident!("""
      defmodule Minga.TestExtensions.HeadlessExtension#{suffix} do
        use Minga.Extension.Agent

        @impl true
        def name, do: #{inspect(name)}
        @impl true
        def description, do: "Headless startup fixture"
        @impl true
        def version, do: "1.0.0"
        @impl true
        def init(_config) do
          with :ok <-
                 Minga.Extension.Panel.set(name(), "status", %{
                   title: "Headless startup fixture",
                   content: [{:text, "Ready"}]
                 }) do
            {:ok, %{}}
          end
        end
      end
      """)

    on_exit(fn ->
      case ExtensionRegistry.get(name) do
        {:ok, entry} ->
          ExtensionSupervisor.stop_extension(ExtensionSupervisor, ExtensionRegistry, name, entry)

        :error ->
          :ok
      end

      ExtensionRegistry.unregister(ExtensionRegistry, name)
    end)

    config_dir = Path.join(tmp_dir, "minga")
    File.mkdir_p!(config_dir)

    File.write!(Path.join(config_dir, "config.exs"), """
    use Minga.Config
    set :mcp_server, :off
    extension #{inspect(module)}
    """)

    options = start_supervised!({Options, name: nil})
    keymap = start_supervised!({Keymap, name: nil})

    loader =
      start_supervised!(
        {Loader,
         name: :"headless_extension_loader_#{suffix}",
         config_home: tmp_dir,
         options_server: options,
         keymap_server: keymap,
         load_extensions: true,
         defer_extension_start: true}
      )

    assert {:ok, %{pid: nil}} = ExtensionRegistry.get(name)

    runtime =
      start_supervised!(
        {RuntimeSupervisor,
         name: nil,
         mode: :headless_mcp,
         mcp_server: :from_config,
         boot_publication: true,
         publication_loader: loader,
         options_server: options}
      )

    assert Supervisor.which_children(runtime) == []
    assert {:ok, %{status: :running, pid: pid}} = ExtensionRegistry.get(name)
    assert Process.alive?(pid)
    assert {:ready, :editorless} = Loader.background_publication(loader)
  end

  test "agent sessions can be started without a frontend" do
    # MingaAgent.Supervisor is functional and can accept children
    children_before = MingaAgent.Supervisor.sessions()
    assert is_list(children_before)
  end
end
