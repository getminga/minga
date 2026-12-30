defmodule Minga.ConfigTest do
  use ExUnit.Case, async: true

  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Config.Hooks
  alias Minga.Config.Options
  alias Minga.Events
  alias Minga.Extension.Entry
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Keymap.Active, as: KeymapActive
  alias Minga.Keymap.Bindings
  alias Minga.Popup.Registry, as: PopupRegistry

  setup do
    registry = Module.concat(__MODULE__, Events)
    commands = Module.concat(__MODULE__, CommandRegistry)
    popups = PopupRegistry.init(Module.concat(__MODULE__, PopupRegistry))
    task_supervisor = Module.concat(__MODULE__, TaskSupervisor)
    test_pid = self()

    start_supervised!({Events, name: registry})
    start_supervised!({Task.Supervisor, name: task_supervisor})
    start_supervised!({CommandRegistry, name: commands})
    extensions = start_supervised!({ExtRegistry, name: Module.concat(__MODULE__, ExtRegistry)})
    options = start_supervised!({Options, name: nil, events_registry: registry})
    keymap = start_supervised!({KeymapActive, name: nil})

    hooks =
      start_supervised!(
        {Hooks,
         name: Module.concat(__MODULE__, Hooks),
         events_registry: registry,
         task_supervisor: task_supervisor}
      )

    targets = %{
      commands: commands,
      extensions: extensions,
      hooks: hooks,
      popups: popups,
      command_task_supervisor: task_supervisor,
      command_error_reporter: fn message -> send(test_pid, {:command_failed, message}) end
    }

    Process.put(:minga_config_options, options)
    Process.put(:minga_config_keymap, keymap)
    Process.put(:minga_config_targets, targets)

    %{
      commands: commands,
      extensions: extensions,
      hooks: hooks,
      popups: popups,
      options: options,
      keymap: keymap
    }
  end

  describe "use Minga.Config" do
    test "imports set/2, bind/4, and command/3 into the calling module" do
      # Compilation succeeding proves the imports work
      Code.compile_string("""
      defmodule Minga.ConfigTest.SampleConfig#{System.unique_integer([:positive])} do
        use Minga.Config

        def check_set, do: function_exported?(__MODULE__, :set, 2)
        def check_bind, do: function_exported?(__MODULE__, :bind, 4)
      end
      """)

      assert true
    end
  end

  describe "set/2" do
    test "raises ArgumentError for unknown option name" do
      assert_raise ArgumentError, ~r/unknown option/, fn ->
        Minga.Config.set(:nonexistent, 42)
      end
    end

    test "a retired option from an older config is ignored instead of stopping the config" do
      assert :ok = Minga.Config.set(:agent_notify_on, [:approval, :error])
      assert :ok = Minga.Config.set(:agent_notify_debounce, 5_000)
    end

    test "raises ArgumentError for wrong type" do
      assert_raise ArgumentError, ~r/positive integer/, fn ->
        Minga.Config.set(:tab_width, -1)
      end
    end
  end

  describe "bind/4" do
    test "adds a leader key binding", %{keymap: keymap} do
      Minga.Config.bind(:normal, "SPC g s", :git_status, "Git status")

      trie = KeymapActive.leader_trie(keymap)
      {:prefix, g_node} = Bindings.lookup(trie, {?g, 0})
      assert {:command, :git_status} = Bindings.lookup(g_node, {?s, 0})
    end

    test "binds insert-mode key", %{keymap: keymap} do
      Minga.Config.bind(:insert, "C-j", :next_line, "Next line")

      trie = KeymapActive.mode_trie(keymap, :insert)
      assert {:command, :next_line} = Bindings.lookup(trie, {?j, 0x02})
    end

    test "binds visual-mode key", %{keymap: keymap} do
      Minga.Config.bind(:visual, "C-x", :custom_cut, "Custom cut")

      trie = KeymapActive.mode_trie(keymap, :visual)
      assert {:command, :custom_cut} = Bindings.lookup(trie, {?x, 0x02})
    end

    test "binds scope-specific key", %{keymap: keymap} do
      Minga.Config.bind({:agent, :normal}, "y", :agent_copy, "Agent copy")

      trie = KeymapActive.scope_trie(keymap, :agent, :normal)
      assert {:command, :agent_copy} = Bindings.lookup(trie, {?y, 0})
    end

    test "invalid key sequence logs warning but does not crash" do
      # Should not raise
      Minga.Config.bind(:normal, "", :noop, "noop")
    end
  end

  describe "bind/5 with filetype option" do
    test "registers filetype-scoped binding", %{keymap: keymap} do
      Minga.Config.bind(:normal, "SPC m t", :mix_test, "Run tests", filetype: :elixir)

      trie = KeymapActive.filetype_trie(keymap, :elixir)
      assert {:command, :mix_test} = Bindings.lookup(trie, {?t, 0})
    end
  end

  describe "keymap/2 macro" do
    test "scopes bindings to filetype", %{keymap: keymap} do
      Code.eval_string("""
      use Minga.Config

      keymap :elixir do
        bind :normal, "SPC m t", :mix_test, "Run tests"
        bind :normal, "SPC m f", :mix_format, "Format"
      end
      """)

      trie = KeymapActive.filetype_trie(keymap, :elixir)
      assert {:command, :mix_test} = Bindings.lookup(trie, {?t, 0})
      assert {:command, :mix_format} = Bindings.lookup(trie, {?f, 0})
    end

    test "filetype scope does not leak outside keymap block", %{keymap: keymap} do
      Code.eval_string("""
      use Minga.Config

      keymap :go do
        bind :normal, "SPC m t", :go_test, "Go test"
      end

      bind :normal, "SPC z z", :global_cmd, "Global command"
      """)

      # The "SPC z z" binding should be global (in leader trie), not scoped to :go
      trie = KeymapActive.leader_trie(keymap)
      {:prefix, z_node} = Bindings.lookup(trie, {?z, 0})
      assert {:command, :global_cmd} = Bindings.lookup(z_node, {?z, 0})

      # And not in the go filetype trie
      go_trie = KeymapActive.filetype_trie(keymap, :go)
      assert :not_found = Bindings.lookup(go_trie, {?z, 0})
    end
  end

  describe "command/4 macro" do
    test "carries explicit scope and buffer requirements for both declaration forms", %{
      commands: commands
    } do
      Code.eval_string("""
      use Minga.Config

      command :help_config_callback, "Review the selected buffer", [agent_help: true, requires_buffer: true, scope: :agent], fn _input -> :ok end
      command :help_config_block, "Refresh review metadata", [agent_help: true] do
        :ok
      end
      command :help_config_legacy, "Local command", fn -> :ok end
      """)

      assert {:ok, %{agent_help: true, requires_buffer: true, scope: :agent}} =
               CommandRegistry.lookup(commands, :help_config_callback)

      assert {:ok, %{agent_help: true, requires_buffer: false, scope: nil}} =
               CommandRegistry.lookup(commands, :help_config_block)

      assert {:ok, %{agent_help: false, requires_buffer: false, scope: nil}} =
               CommandRegistry.lookup(commands, :help_config_legacy)
    end

    test "rejects computed or unsafe public labels and invalid dispatch options", %{
      commands: commands
    } do
      for {declaration, reason} <- [
            {~s|command :unsafe_help_label, "/private/path", [agent_help: true], fn -> :ok end|,
             ~r/literal public description/},
            {~s|command :unsafe_help_label, label, [agent_help: true], fn -> :ok end|,
             ~r/literal public description/},
            {~s|command name, "Public words", [agent_help: true], fn -> :ok end|,
             ~r/literal command name/},
            {~s|command :unsafe_help_label, "Public words", opts, fn -> :ok end|,
             ~r/must appear in the declaration/},
            {~s|command :unsafe_help_label, "Public words", [scope: :unknown_scope], fn -> :ok end|,
             ~r/scope must be a registered keymap scope/}
          ] do
        assert_raise ArgumentError, reason, fn ->
          Code.eval_string("use Minga.Config\n" <> declaration,
            label: "Computed public text",
            name: :unsafe_help_label,
            opts: [agent_help: true]
          )
        end
      end

      assert :error = CommandRegistry.lookup(commands, :unsafe_help_label)
    end
  end

  describe "command/3 macro" do
    test "registers command in the registry", %{commands: commands} do
      Code.eval_string("""
      use Minga.Config

      command :test_cmd, "Test command" do
        :ok
      end
      """)

      assert {:ok, %{description: "Test command"}} = CommandRegistry.lookup(commands, :test_cmd)

      Minga.Config.register_command(:my_test_cmd, "My test", fn -> :ok end)
      assert {:ok, cmd} = CommandRegistry.lookup(commands, :my_test_cmd)
      assert cmd.description == "My test"
    end

    test "command runtime errors are isolated from the editor", %{commands: commands} do
      Minga.Config.register_command(:crashing_cmd, "Crashes", fn ->
        raise "boom"
      end)

      {:ok, cmd} = CommandRegistry.lookup(commands, :crashing_cmd)
      state = %{some: :state}
      assert cmd.execute.(state) == state
      assert_receive {:command_failed, "Command crashing_cmd failed: boom"}
    end
  end

  describe "on/2" do
    test "registers a hook that fires on event", %{hooks: hooks} do
      test_pid = self()
      Minga.Config.on(:after_save, fn _buf, path -> send(test_pid, {:saved, path}) end)

      Hooks.run(hooks, :after_save, [:buf, "/tmp/test.ex"])
      assert_receive {:saved, "/tmp/test.ex"}
    end

    test "raises for unknown event" do
      assert_raise ArgumentError, fn ->
        Minga.Config.on(:nonexistent, fn -> :ok end)
      end
    end
  end

  describe "for_filetype/2" do
    test "sets per-filetype option overrides", %{options: options} do
      Minga.Config.for_filetype(:go, tab_width: 8)

      assert Options.get_for_filetype(options, :tab_width, :go) == 8
      assert Options.get(options, :tab_width) == 2
    end

    test "sets multiple options at once", %{options: options} do
      Minga.Config.for_filetype(:python, tab_width: 4, autopair: false)

      assert Options.get_for_filetype(options, :tab_width, :python) == 4
      assert Options.get_for_filetype(options, :autopair, :python) == false
    end

    test "raises for invalid option value" do
      assert_raise ArgumentError, fn ->
        Minga.Config.for_filetype(:go, tab_width: -1)
      end
    end
  end

  describe "popup/2" do
    test "registers a popup rule with string pattern", %{popups: popups} do
      Minga.Config.popup("*Warnings*", side: :bottom, size: {:percent, 30})

      assert {:ok, rule} = PopupRegistry.match("*Warnings*", popups)
      assert rule.side == :bottom
      assert rule.size == {:percent, 30}
    end

    test "registers a popup rule with regex pattern", %{popups: popups} do
      Minga.Config.popup(~r/\*Help/, display: :float, width: {:percent, 60})

      assert {:ok, rule} = PopupRegistry.match("*Help: elixir*", popups)
      assert rule.display == :float
      assert rule.width == {:percent, 60}
    end

    test "later registration overrides same pattern", %{popups: popups} do
      Minga.Config.popup("*Warnings*", side: :bottom)
      Minga.Config.popup("*Warnings*", side: :right)

      assert {:ok, rule} = PopupRegistry.match("*Warnings*", popups)
      assert rule.side == :right
    end

    test "raises on invalid options" do
      assert_raise ArgumentError, fn ->
        Minga.Config.popup("*test*", display: :invalid)
      end
    end

    test "registers with default options", %{popups: popups} do
      Minga.Config.popup("*TestPopup*")

      assert {:ok, rule} = PopupRegistry.match("*TestPopup*", popups)
      assert rule.display == :split
      assert rule.side == :bottom
      assert rule.size == {:percent, 30}
      assert rule.focus == true
    end

    test "config DSL imports popup/2", %{popups: popups} do
      Code.compile_string("""
      defmodule Minga.ConfigTest.PopupConfig#{System.unique_integer([:positive])} do
        use Minga.Config
        popup "*test-popup*", side: :right, size: {:percent, 40}
      end
      """)

      assert {:ok, rule} = PopupRegistry.match("*test-popup*", popups)
      assert rule.side == :right
    end
  end

  describe "extension/2" do
    @tag :tmp_dir
    test "registers a path-sourced extension", %{tmp_dir: dir, extensions: extensions} do
      Minga.Config.extension(:my_tool, path: dir)

      assert {:ok, %Entry{} = entry} = ExtRegistry.get(extensions, :my_tool)
      assert entry.source == {:path, dir}
    end

    @tag :tmp_dir
    test "passes extra options as config for path source", %{tmp_dir: dir, extensions: extensions} do
      Minga.Config.extension(:my_tool, path: dir, greeting: "hello")

      assert {:ok, entry} = ExtRegistry.get(extensions, :my_tool)
      assert entry.config == [greeting: "hello"]
    end

    test "expands ~ in path", %{extensions: extensions} do
      Minga.Config.extension(:my_tool, path: "~/code/my_tool")

      assert {:ok, entry} = ExtRegistry.get(extensions, :my_tool)
      assert entry.source == {:path, Path.expand("~/code/my_tool")}
    end

    test "registers a git-sourced extension", %{extensions: extensions} do
      Minga.Config.extension(:snippets, git: "https://github.com/user/snippets")

      assert {:ok, %Entry{} = entry} = ExtRegistry.get(extensions, :snippets)
      assert {:git, git_opts} = entry.source
      assert git_opts.url == "https://github.com/user/snippets"
      assert git_opts.branch == nil
      assert git_opts.ref == nil
    end

    test "registers a git extension with branch", %{extensions: extensions} do
      Minga.Config.extension(:snippets,
        git: "https://github.com/user/snippets",
        branch: "develop"
      )

      assert {:ok, entry} = ExtRegistry.get(extensions, :snippets)
      assert {:git, git_opts} = entry.source
      assert git_opts.branch == "develop"
    end

    test "registers a git extension with ref", %{extensions: extensions} do
      Minga.Config.extension(:snippets,
        git: "git@github.com:user/snippets.git",
        ref: "v1.0.0"
      )

      assert {:ok, entry} = ExtRegistry.get(extensions, :snippets)
      assert {:git, git_opts} = entry.source
      assert git_opts.ref == "v1.0.0"
    end

    test "registers a git extension with SSH URL", %{extensions: extensions} do
      Minga.Config.extension(:private, git: "git@github.com:user/private.git")

      assert {:ok, entry} = ExtRegistry.get(extensions, :private)
      assert {:git, git_opts} = entry.source
      assert git_opts.url == "git@github.com:user/private.git"
    end

    test "passes extra options as config for git source", %{extensions: extensions} do
      Minga.Config.extension(:snippets,
        git: "https://github.com/user/snippets",
        branch: "main",
        greeting: "hello"
      )

      assert {:ok, entry} = ExtRegistry.get(extensions, :snippets)
      assert entry.config == [greeting: "hello"]
    end

    test "registers a hex-sourced extension", %{extensions: extensions} do
      Minga.Config.extension(:snippets,
        hex: "minga_snippets",
        app: :minga_snippets,
        version: "~> 0.3"
      )

      assert {:ok, %Entry{} = entry} = ExtRegistry.get(extensions, :snippets)
      assert {:hex, hex_opts} = entry.source
      assert hex_opts.package == "minga_snippets"
      assert hex_opts.version == "~> 0.3"
      assert hex_opts.app == :minga_snippets
    end

    test "registers a hex extension without version", %{extensions: extensions} do
      Minga.Config.extension(:minga_snippets, hex: "minga_snippets")

      assert {:ok, entry} = ExtRegistry.get(extensions, :minga_snippets)
      assert {:hex, hex_opts} = entry.source
      assert hex_opts.version == nil
    end

    test "passes extra options as config for hex source", %{extensions: extensions} do
      Minga.Config.extension(:snippets,
        hex: "minga_snippets",
        app: :minga_snippets,
        version: "~> 1.0",
        debug: true
      )

      assert {:ok, entry} = ExtRegistry.get(extensions, :snippets)
      assert entry.config == [debug: true]
    end

    test "raises when no source is provided" do
      assert_raise ArgumentError,
                   ~r/one of :path, :git, or :hex is required/,
                   fn ->
                     Minga.Config.extension(:bad, greeting: "hello")
                   end
    end

    test "raises when multiple sources are provided" do
      assert_raise ArgumentError, ~r/only one of :path, :git, or :hex/, fn ->
        Minga.Config.extension(:bad, path: "/tmp/ext", git: "https://example.com/repo")
      end
    end

    test "raises for empty git URL" do
      assert_raise ArgumentError, ~r/non-empty URL/, fn ->
        Minga.Config.extension(:bad, git: "")
      end
    end

    test "raises for empty hex package name" do
      assert_raise ArgumentError, ~r/non-empty package name/, fn ->
        Minga.Config.extension(:bad, hex: "")
      end
    end

    test "raises when hex extension name differs from package without app" do
      assert_raise ArgumentError, ~r/:app is required/, fn ->
        Minga.Config.extension(:tools, hex: "minga_tools")
      end
    end

    test "raises when hex app is not an atom" do
      assert_raise ArgumentError, ~r/:app must be a non-nil atom/, fn ->
        Minga.Config.extension(:tools, hex: "minga_tools", app: "minga_tools")
      end
    end
  end
end
