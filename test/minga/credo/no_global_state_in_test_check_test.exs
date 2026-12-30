Code.require_file("credo/checks/no_global_state_in_test_check.exs")

defmodule Minga.Credo.NoGlobalStateInTestCheckTest do
  use Credo.Test.Case, async: true

  alias Minga.Credo.NoGlobalStateInTestCheck

  @moduletag :credo
  @file_path "test/example_test.exs"

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  test "reports shared reads and writes by canonical name even in a synchronous test" do
    """
    defmodule ExampleTest do
      use ExUnit.Case, async: false
      alias Minga.Config, as: Config
      alias Config.{Hooks, Options}
      alias Minga.Extension.Registry, as: Extensions

      test "uses the application owners" do
        Minga.Config.Loader.command_generation()
        Hooks.reset(Hooks)
        Options.set(:tab_width, 8)
        Minga.Config.Advice.advised?(:save)
        Extensions.get(Extensions, :theme_pack)
        Minga.Config.ThemeRegistry.available()
        Minga.Command.Registry.lookup(:"Elixir.Minga.Command.Registry", :save)
      end
    end
    """
    |> assert_calls([
      {8, "Minga.Config.Loader.command_generation/0"},
      {9, "Minga.Config.Hooks.reset/1"},
      {10, "Minga.Config.Options.set/2"},
      {11, "Minga.Config.Advice.advised?/1"},
      {12, "Minga.Extension.Registry.get/2"},
      {13, "Minga.Config.ThemeRegistry.available/0"},
      {14, "Minga.Command.Registry.lookup/2"}
    ])
  end

  test "uses exported arities and the actual owner position, including pipes and default getters" do
    """
    alias Minga.Config.{Loader, Options}
    alias Minga.Popup.Registry, as: Popups
    alias Minga.Keymap
    alias Keymap.Active

    Loader.pending_restart_reason()
    Loader.pending_restart_reason(Loader)
    Loader.pending_restart_reason(Loader, source)
    Loader.reload_outcome(Loader, :same)
    Loader.reload_outcome(Loader, :same, digest)
    Options.get(Options.default_server(), :theme)
    :theme |> Options.get()
    Options |> Options.get(:theme)
    Popups.match("scratch", Popups)
    Active.leader_key(:save, Keymap.default_server())
    Active.bind(:normal, "Q", :noop, "Do nothing", [])
    Active.unbind(:normal, "Q", filetype: :elixir)
    """
    |> assert_calls([
      {6, "Minga.Config.Loader.pending_restart_reason/0"},
      {7, "Minga.Config.Loader.pending_restart_reason/1"},
      {8, "Minga.Config.Loader.pending_restart_reason/2"},
      {9, "Minga.Config.Loader.reload_outcome/2"},
      {10, "Minga.Config.Loader.reload_outcome/3"},
      {11, "Minga.Config.Options.get/2"},
      {12, "Minga.Config.Options.get/1"},
      {13, "Minga.Config.Options.get/2"},
      {14, "Minga.Popup.Registry.match/2"},
      {15, "Minga.Keymap.Active.leader_key/2"},
      {16, "Minga.Keymap.Active.bind/5"},
      {17, "Minga.Keymap.Active.unbind/3"}
    ])
  end

  test "covers shared background publication and ownership reads plus variable keymap options" do
    """
    alias Minga.Config.Loader
    alias Minga.Command.Registry
    alias Minga.Keymap.Active

    Loader.background_pending()
    Loader.background_publication()
    Loader.background_publication(Loader)
    Loader.background_publication(loader)
    Registry.lookup_owned(Registry, :save)
    Registry.lookup_owned(commands, :save)
    Active.bind(:normal, "Q", :noop, "No-op", opts)
    Active.unbind(:normal, "Q", opts)
    Active.bind(keymap, :normal, "Q", :noop, "No-op")
    Active.unbind(keymap, :normal, "Q")
    """
    |> assert_calls([
      {5, "Minga.Config.Loader.background_pending/0"},
      {6, "Minga.Config.Loader.background_publication/0"},
      {7, "Minga.Config.Loader.background_publication/1"},
      {9, "Minga.Command.Registry.lookup_owned/2"},
      {11, "Minga.Keymap.Active.bind/5"},
      {12, "Minga.Keymap.Active.unbind/3"}
    ])
  end

  test "reports Loader publication defaults and accepts a private Loader" do
    """
    alias Minga.Config.Loader

    Loader.start_without_publication()
    Loader.start_without_publication(Loader)
    Loader.start_without_publication(loader)
    Loader.start_publications(host, publish_manifest)
    Loader.start_publications(host, publish_manifest, Loader)
    Loader.start_publications(host, publish_manifest, loader)
    """
    |> assert_calls([
      {3, "Minga.Config.Loader.start_without_publication/0"},
      {4, "Minga.Config.Loader.start_without_publication/1"},
      {6, "Minga.Config.Loader.start_publications/2"},
      {7, "Minga.Config.Loader.start_publications/3"}
    ])
  end

  test "distinguishes default and private keymap binding with a variable key and options" do
    """
    alias Minga.Keymap.Active

    Active.bind(:normal, key, :noop, description, opts)
    Active.bind(:normal, key, command, "No-op", opts)
    Active.bind(keymap, :normal, key, :noop, "No-op")
    """
    |> assert_calls([
      {3, "Minga.Keymap.Active.bind/5"},
      {4, "Minga.Keymap.Active.bind/5"}
    ])
  end

  test "allows explicit private owners, pure calls and references that do not invoke an owner" do
    """
    alias Minga.Config.{Advice, Hooks, Loader, Options}
    alias Minga.Keymap.Active
    alias Minga.Popup.Registry, as: Popups

    Loader.start_link(name: :private_loader)
    Loader.pending_restart_reason(loader)
    Loader.pending_restart_reason(loader, source)
    Loader.reload_outcome(loader, :same)
    Hooks.reset(:private_hooks)
    Options.get(:private_options, :theme)
    options |> Options.get(:theme)
    Advice.register(table, :before, :save, fun)
    Popups.match("scratch", :private_popups)
    Active.bind(keymap, :normal, "Q", :noop, "Do nothing")
    Active.unbind(keymap, :normal, "Q")
    Options.default(:theme)
    Options.default_server()
    Hooks.valid_events()
    Loader.command_visibility()
    Loader.project_config_message(project_config)
    &Loader.command_generation/0
    quote do: Loader.reload()
    """
    |> check()
    |> refute_issues()
  end

  test "uses aliases in source order without leaking across functions, branches or modules" do
    """
    defmodule ExampleTest do
      Loader.command_generation()
      alias Minga.Config.Loader
      Loader.command_generation()

      def shadow(context) do
        alias Other.Loader
        Loader.command_generation()
        if context do
          alias Minga.Config.Loader
          Loader.command_generation()
        else
          Loader.command_generation()
        end
        Loader.command_generation()
        Elixir.Minga.Config.Loader.command_generation()
      end

      def sibling, do: Loader.command_generation()
      defmodule Nested do
        alias Other.Loader
        Loader.command_generation()
      end
      Loader.command_generation()
    end

    defmodule OtherExampleTest do
      Loader.command_generation()
    end
    """
    |> assert_calls([
      {4, "Minga.Config.Loader.command_generation/0"},
      {11, "Minga.Config.Loader.command_generation/0"},
      {16, "Minga.Config.Loader.command_generation/0"},
      {19, "Minga.Config.Loader.command_generation/0"},
      {24, "Minga.Config.Loader.command_generation/0"}
    ])
  end

  test "resolves require aliases without treating plain require as an alias" do
    """
    defmodule ExampleTest do
      require Minga.Config.Hooks, as: UserHooks
      UserHooks.reset()

      def isolated do
        require Other.Hooks, as: UserHooks
        UserHooks.reset()
      end

      UserHooks.reset(UserHooks)
      require Minga.Config.Hooks
      Hooks.reset()
    end
    """
    |> assert_calls([
      {3, "Minga.Config.Hooks.reset/0"},
      {10, "Minga.Config.Hooks.reset/1"}
    ])
  end

  test "reports obvious shared starts without treating all start options as global" do
    """
    alias Minga.Config.{Hooks, Loader, ThemeRegistry}

    Hooks.start_link()
    Loader.start_link(config_home: home)
    Loader.start_link(name: Loader, config_home: home)
    Loader.start_link(name: private_name, config_home: home)
    Loader.start_link(opts)
    ThemeRegistry.start_link(name: :ignored_by_this_owner)
    """
    |> assert_calls([
      {3, "Minga.Config.Hooks.start_link/0"},
      {4, "Minga.Config.Loader.start_link/1"},
      {5, "Minga.Config.Loader.start_link/1"},
      {8, "Minga.Config.ThemeRegistry.start_link/1"}
    ])
  end

  test "config rollout leaves legacy mutation counts and stale baseline findings intact" do
    source = """
    Application.put_env(:minga, :foo, :one)
    Minga.Config.Hooks.reset()
    Application.put_env(:minga, :foo, :two)
    :ets.insert(table, {:foo, :value})
    :ets.insert(:global_table, {:foo, :value})
    """

    legacy = %{@file_path => %{"Application.put_env" => 1, "Application.delete_env" => 1}}

    source
    |> check(legacy: legacy, config_owners: false)
    |> assert_issues(fn issues ->
      assert issues
             |> Enum.map(&{&1.line_no, &1.trigger})
             |> Enum.reject(&is_nil(elem(&1, 0)))
             |> Enum.sort() ==
               [{3, "Application.put_env"}, {5, ":ets.insert"}]

      assert Enum.any?(
               issues,
               &(&1.message =~ "Remove 1 stale baseline count(s) for Application.delete_env")
             )
    end)
  end

  defp assert_calls(source, expected) do
    source
    |> check()
    |> assert_issues(fn issues ->
      assert Enum.sort(Enum.map(issues, &{&1.line_no, &1.trigger})) == expected
    end)
  end

  defp check(source, params \\ []) do
    source
    |> to_source_file(@file_path)
    |> run_check(NoGlobalStateInTestCheck, Keyword.put_new(params, :config_owners, true))
  end
end
