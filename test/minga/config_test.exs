defmodule Minga.ConfigTest do
  # async: false because the test setup calls `PopupRegistry.clear()` on the
  # global Minga.Popup.Registry ETS table, which would race with any
  # concurrent test that depends on default popup rules being present (e.g.
  # MessagesBufferTest's `*Messages*` toggle).
  use ExUnit.Case, async: false

  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Config.Hooks
  alias Minga.Config.Options
  alias Minga.Extension.Entry
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Keymap.Active, as: KeymapActive
  alias Minga.Keymap.Bindings
  alias Minga.Popup.Registry, as: PopupRegistry
  alias Minga.Test.HelpArtifacts

  setup do
    # Per-test isolated singletons keep this suite async-safe. Tests that
    # mutate global state (Options, Keymap.Active, Hooks, ExtRegistry,
    # PopupRegistry, CommandRegistry) all read the test's process-dictionary
    # bridge — Process.get(:minga_config_options) and :minga_config_keymap —
    # via Minga.Config.{set,bind,for_filetype,…}.
    options_server = start_supervised!({Options, name: nil})
    keymap_server = start_supervised!({KeymapActive, name: nil})
    previous_options_server = Process.put(:minga_config_options, options_server)
    previous_keymap_server = Process.put(:minga_config_keymap, keymap_server)

    case CommandRegistry.start_link() do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    case Hooks.start_link() do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> Hooks.reset()
    end

    case ExtRegistry.start_link() do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> ExtRegistry.reset()
    end

    PopupRegistry.init()
    previous_popup_rules = PopupRegistry.list()
    PopupRegistry.clear()

    on_exit(fn ->
      PopupRegistry.clear()
      Enum.each(previous_popup_rules, &PopupRegistry.register/1)

      for mod <- [Hooks] do
        try do
          mod.reset()
        catch
          :exit, _ -> :ok
        end
      end

      try do
        ExtRegistry.reset()
      catch
        :exit, _ -> :ok
      end

      if is_nil(previous_keymap_server) do
        Process.delete(:minga_config_keymap)
      else
        Process.put(:minga_config_keymap, previous_keymap_server)
      end

      if is_nil(previous_options_server) do
        Process.delete(:minga_config_options)
      else
        Process.put(:minga_config_options, previous_options_server)
      end
    end)

    %{keymap_server: keymap_server, options_server: options_server}
  end

  @spec test_keymap_server() :: GenServer.server()
  defp test_keymap_server do
    Process.get(:minga_config_keymap, Minga.Keymap.default_server())
  end

  @spec test_options_server() :: GenServer.server()
  defp test_options_server do
    Process.get(:minga_config_options, Options.default_server())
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
    test "adds a leader key binding" do
      Minga.Config.bind(:normal, "SPC g s", :git_status, "Git status")

      trie = KeymapActive.leader_trie(test_keymap_server())
      {:prefix, g_node} = Bindings.lookup(trie, {?g, 0})
      assert {:command, :git_status} = Bindings.lookup(g_node, {?s, 0})
    end

    test "binds insert-mode key" do
      Minga.Config.bind(:insert, "C-j", :next_line, "Next line")

      trie = KeymapActive.mode_trie(test_keymap_server(), :insert)
      assert {:command, :next_line} = Bindings.lookup(trie, {?j, 0x02})
    end

    test "binds visual-mode key" do
      Minga.Config.bind(:visual, "C-x", :custom_cut, "Custom cut")

      trie = KeymapActive.mode_trie(test_keymap_server(), :visual)
      assert {:command, :custom_cut} = Bindings.lookup(trie, {?x, 0x02})
    end

    test "binds scope-specific key" do
      Minga.Config.bind({:agent, :normal}, "y", :agent_copy, "Agent copy")

      trie = KeymapActive.scope_trie(test_keymap_server(), :agent, :normal)
      assert {:command, :agent_copy} = Bindings.lookup(trie, {?y, 0})
    end

    test "invalid key sequence logs warning but does not crash" do
      # Should not raise
      Minga.Config.bind(:normal, "", :noop, "noop")
    end
  end

  describe "bind/5 with filetype option" do
    test "registers filetype-scoped binding" do
      Minga.Config.bind(:normal, "SPC m t", :mix_test, "Run tests", filetype: :elixir)

      trie = KeymapActive.filetype_trie(test_keymap_server(), :elixir)
      assert {:command, :mix_test} = Bindings.lookup(trie, {?t, 0})
    end
  end

  describe "keymap/2 macro" do
    test "scopes bindings to filetype" do
      Code.eval_string("""
      use Minga.Config

      keymap :elixir do
        bind :normal, "SPC m t", :mix_test, "Run tests"
        bind :normal, "SPC m f", :mix_format, "Format"
      end
      """)

      trie = KeymapActive.filetype_trie(test_keymap_server(), :elixir)
      assert {:command, :mix_test} = Bindings.lookup(trie, {?t, 0})
      assert {:command, :mix_format} = Bindings.lookup(trie, {?f, 0})
    end

    test "filetype scope does not leak outside keymap block" do
      Code.eval_string("""
      use Minga.Config

      keymap :go do
        bind :normal, "SPC m t", :go_test, "Go test"
      end

      bind :normal, "SPC z z", :global_cmd, "Global command"
      """)

      # The "SPC z z" binding should be global (in leader trie), not scoped to :go
      trie = KeymapActive.leader_trie(test_keymap_server())
      {:prefix, z_node} = Bindings.lookup(trie, {?z, 0})
      assert {:command, :global_cmd} = Bindings.lookup(z_node, {?z, 0})

      # And not in the go filetype trie
      go_trie = KeymapActive.filetype_trie(test_keymap_server(), :go)
      assert :not_found = Bindings.lookup(go_trie, {?z, 0})
    end
  end

  describe "command/4 macro" do
    test "carries explicit scope and buffer requirements for both declaration forms" do
      Code.eval_string("""
      use Minga.Config

      command :help_config_callback, "Review the selected buffer", [agent_help: true, requires_buffer: true, scope: :agent], fn _input -> :ok end
      command :help_config_block, "Refresh review metadata", [agent_help: true] do
        :ok
      end
      command :help_config_legacy, "Local command", fn -> :ok end
      """)

      assert {:ok, %{agent_help: true, requires_buffer: true, scope: :agent}} =
               CommandRegistry.lookup(CommandRegistry, :help_config_callback)

      assert {:ok, %{agent_help: true, requires_buffer: false, scope: nil}} =
               CommandRegistry.lookup(CommandRegistry, :help_config_block)

      assert {:ok, %{agent_help: false, requires_buffer: false, scope: nil}} =
               CommandRegistry.lookup(CommandRegistry, :help_config_legacy)
    end

    test "rejects computed or unsafe public labels and invalid dispatch options" do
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

      assert :error = CommandRegistry.lookup(CommandRegistry, :unsafe_help_label)
    end
  end

  describe "command/3 macro" do
    test "registers command in the registry" do
      Code.eval_string("""
      use Minga.Config

      command :test_cmd_#{System.unique_integer([:positive])}, "Test command" do
        :ok
      end
      """)

      # The command was registered (we can't easily look up a dynamic name,
      # so we test with a known name)
      Minga.Config.register_command(:my_test_cmd, "My test", fn -> :ok end)
      assert {:ok, cmd} = CommandRegistry.lookup(CommandRegistry, :my_test_cmd)
      assert cmd.description == "My test"
    end

    test "command runtime errors are isolated from the editor" do
      Minga.Config.register_command(:crashing_cmd, "Crashes", fn ->
        raise "boom"
      end)

      {:ok, cmd} = CommandRegistry.lookup(CommandRegistry, :crashing_cmd)
      # Executing the command should not raise (it runs in a Task)
      state = %{some: :state}
      result = cmd.execute.(state)
      assert result == state
    end
  end

  @tag :tmp_dir
  test "runs the exact Help example in an isolated disposable profile", %{tmp_dir: dir} do
    alias Minga.Help.Reference

    assert {:ok, reference} = Reference.load()
    assert {:ok, command} = Reference.lookup(reference, "Minga.Config.command/3")
    config_dir = Path.join(dir, "config/minga")
    File.mkdir_p!(config_dir)
    File.write!(Path.join(config_dir, "config.exs"), command["examples"]["count_nonblank"])

    fixture = Path.expand("../fixtures/help/count_nonblank_check.exs", __DIR__)
    {output, status} = run_isolated_elixir([fixture], dir)
    assert status == 0, output
    assert output =~ "2 and 3 nonblank lines, captured text and unchanged disk bytes"
  end

  @tag :tmp_dir
  test "runs findings from the exact Help example without saving the source file", %{tmp_dir: dir} do
    alias Minga.Help.Reference

    assert {:ok, reference} = Reference.load()
    assert {:ok, findings} = Reference.lookup(reference, "Minga.API.findings/3")
    config_dir = Path.join(dir, "config/minga")
    File.mkdir_p!(config_dir)
    File.write!(Path.join(config_dir, "config.exs"), findings["examples"]["unfinished_comments"])

    fixture = Path.expand("../fixtures/help/unfinished_comments_check.exs", __DIR__)
    {output, status} = run_isolated_elixir([fixture], dir)
    assert status == 0, output
    assert output =~ "Quickfix lines 4 and 7, exact multibyte column, unchanged disk bytes"
  end

  @tag :tmp_dir
  test "the stripped runtime requires the exact reference bytes and a valid receipt", %{
    tmp_dir: dir
  } do
    alias Minga.Help.Reference
    alias Minga.Help.Search

    version = to_string(Application.spec(:minga, :vsn))
    original_ebin = Application.app_dir(:minga, "ebin")
    app_dir = Path.join(dir, "lib/minga-#{version}")
    ebin = Path.join(app_dir, "ebin")
    File.mkdir_p!(ebin)
    File.mkdir_p!(Path.join(app_dir, "priv"))

    {json, inventory} = HelpArtifacts.package()

    names = Enum.map(JSON.decode!(json)["modules"], & &1["module"])

    for name <- Enum.map([Reference, Search, Search.Index], &inspect/1) ++ names do
      filename = "Elixir.#{name}.beam"
      original = File.read!(Path.join(original_ebin, filename))
      {:ok, {_module, stripped}} = :beam_lib.strip(original)
      assert :beam_lib.md5(original) == :beam_lib.md5(stripped)
      File.write!(Path.join(ebin, filename), stripped)
    end

    File.cp!(Path.join(original_ebin, "minga.app"), Path.join(ebin, "minga.app"))

    json_path = Path.join(app_dir, "priv/help-reference.json")
    receipt_path = Path.join(app_dir, "help-reference.sha256")
    File.write!(Path.join(app_dir, "help-reference.inventory.json"), inventory)

    probe = ~S"""
    alias Minga.Help.Reference
    alias Minga.Help.Search
    :ok = Application.load(:minga)
    {:error, :chunk_not_found} = Code.fetch_docs(Minga.Config)

    case Reference.load() do
      {:ok, reference} ->
        {:ok, %{"kind" => "macro"}} = Reference.lookup(reference, "Minga.Config.command/3")
        {:ok, content} = Reference.lookup(reference, "Minga.API.content/0")
        {:ok, ^content} = Reference.lookup(reference, "Minga.API.content/1")
        {:matches, [^content]} = Search.query(reference, "read unsaved text", 1)
        IO.puts("reference loaded")

      {:error, :reference_unavailable} ->
        IO.puts("reference unavailable")
    end
    """

    digest = fn bytes -> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) end
    receipt = digest.(json)
    changed = String.replace(json, "Nonblank lines:", "Count:")
    malformed = ~s({"format_version":1)
    payload = JSON.decode!(json)

    incomplete =
      put_in(
        payload["entries"],
        Enum.reject(payload["entries"], &(&1["id"] == "guide:minga/projects"))
      )
      |> JSON.encode!()

    for {data, stored_digest, expected} <- [
          {json, receipt, "reference loaded"},
          {changed, receipt, "reference unavailable"},
          {incomplete, digest.(incomplete), "reference unavailable"},
          {malformed, digest.(malformed), "reference unavailable"},
          {json, "corrupt", "reference unavailable"},
          {json, nil, "reference unavailable"},
          {nil, nil, "reference unavailable"}
        ] do
      for {path, content} <- [{json_path, data}, {receipt_path, stored_digest}] do
        if content, do: File.write!(path, content), else: File.rm(path)
      end

      {output, status} =
        run_isolated_elixir(["-pa", ebin, "-e", probe], dir,
          extra_env: [{"RELEASE_ROOT", dir}],
          exclude_ebin: original_ebin
        )

      assert status == 0, output
      assert output =~ expected
    end
  end

  defp run_isolated_elixir(args, dir, opts \\ []) do
    elixir = Path.expand("../../bin/elixir", to_string(:code.lib_dir(:elixir)))
    build_lib = Application.app_dir(:minga) |> Path.dirname()
    excluded = Keyword.get(opts, :exclude_ebin)

    paths =
      Enum.flat_map(Path.wildcard(Path.join([build_lib, "*", "ebin"])), fn
        ^excluded -> []
        path -> ["-pa", path]
      end)

    profile =
      for {variable, folder} <- [
            {"XDG_CONFIG_HOME", "config"},
            {"XDG_DATA_HOME", "data"},
            {"XDG_CACHE_HOME", "cache"},
            {"XDG_STATE_HOME", "state"}
          ],
          do: {variable, Path.join(dir, folder)}

    System.cmd(elixir, ["--erl", "+S 2:2" | paths] ++ args,
      cd: dir,
      env: profile ++ Keyword.get(opts, :extra_env, []),
      stderr_to_stdout: true
    )
  end

  describe "on/2" do
    test "registers a hook that fires on event" do
      test_pid = self()
      Minga.Config.on(:after_save, fn _buf, path -> send(test_pid, {:saved, path}) end)

      Hooks.run(:after_save, [:buf, "/tmp/test.ex"])
      assert_receive {:saved, "/tmp/test.ex"}
    end

    test "raises for unknown event" do
      assert_raise ArgumentError, fn ->
        Minga.Config.on(:nonexistent, fn -> :ok end)
      end
    end
  end

  describe "for_filetype/2" do
    test "sets per-filetype option overrides" do
      Minga.Config.for_filetype(:go, tab_width: 8)

      assert Options.get_for_filetype(test_options_server(), :tab_width, :go) == 8
      assert Options.get(test_options_server(), :tab_width) == 2
    end

    test "sets multiple options at once" do
      Minga.Config.for_filetype(:python, tab_width: 4, autopair: false)

      assert Options.get_for_filetype(test_options_server(), :tab_width, :python) == 4
      assert Options.get_for_filetype(test_options_server(), :autopair, :python) == false
    end

    test "raises for invalid option value" do
      assert_raise ArgumentError, fn ->
        Minga.Config.for_filetype(:go, tab_width: -1)
      end
    end
  end

  describe "popup/2" do
    test "registers a popup rule with string pattern" do
      Minga.Config.popup("*Warnings*", side: :bottom, size: {:percent, 30})

      assert {:ok, rule} = PopupRegistry.match("*Warnings*")
      assert rule.side == :bottom
      assert rule.size == {:percent, 30}
    end

    test "registers a popup rule with regex pattern" do
      Minga.Config.popup(~r/\*Help/, display: :float, width: {:percent, 60})

      assert {:ok, rule} = PopupRegistry.match("*Help: elixir*")
      assert rule.display == :float
      assert rule.width == {:percent, 60}
    end

    test "later registration overrides same pattern" do
      Minga.Config.popup("*Warnings*", side: :bottom)
      Minga.Config.popup("*Warnings*", side: :right)

      assert {:ok, rule} = PopupRegistry.match("*Warnings*")
      assert rule.side == :right
    end

    test "raises on invalid options" do
      assert_raise ArgumentError, fn ->
        Minga.Config.popup("*test*", display: :invalid)
      end
    end

    test "registers with default options" do
      Minga.Config.popup("*TestPopup*")

      assert {:ok, rule} = PopupRegistry.match("*TestPopup*")
      assert rule.display == :split
      assert rule.side == :bottom
      assert rule.size == {:percent, 30}
      assert rule.focus == true
    end

    test "config DSL imports popup/2" do
      Code.compile_string("""
      defmodule Minga.ConfigTest.PopupConfig#{System.unique_integer([:positive])} do
        use Minga.Config
        popup "*test-popup*", side: :right, size: {:percent, 40}
      end
      """)

      assert {:ok, rule} = PopupRegistry.match("*test-popup*")
      assert rule.side == :right
    end
  end

  describe "extension/2" do
    test "registers a path-sourced extension" do
      dir = System.tmp_dir!() |> Path.expand()
      Minga.Config.extension(:my_tool, path: dir)

      assert {:ok, %Entry{} = entry} = ExtRegistry.get(:my_tool)
      assert entry.source == {:path, dir}
    end

    test "passes extra options as config for path source" do
      dir = System.tmp_dir!() |> Path.expand()
      Minga.Config.extension(:my_tool, path: dir, greeting: "hello")

      assert {:ok, entry} = ExtRegistry.get(:my_tool)
      assert entry.config == [greeting: "hello"]
    end

    test "expands ~ in path" do
      Minga.Config.extension(:my_tool, path: "~/code/my_tool")

      assert {:ok, entry} = ExtRegistry.get(:my_tool)
      assert entry.source == {:path, Path.expand("~/code/my_tool")}
    end

    test "registers a git-sourced extension" do
      Minga.Config.extension(:snippets, git: "https://github.com/user/snippets")

      assert {:ok, %Entry{} = entry} = ExtRegistry.get(:snippets)
      assert {:git, git_opts} = entry.source
      assert git_opts.url == "https://github.com/user/snippets"
      assert git_opts.branch == nil
      assert git_opts.ref == nil
    end

    test "registers a git extension with branch" do
      Minga.Config.extension(:snippets,
        git: "https://github.com/user/snippets",
        branch: "develop"
      )

      assert {:ok, entry} = ExtRegistry.get(:snippets)
      assert {:git, git_opts} = entry.source
      assert git_opts.branch == "develop"
    end

    test "registers a git extension with ref" do
      Minga.Config.extension(:snippets,
        git: "git@github.com:user/snippets.git",
        ref: "v1.0.0"
      )

      assert {:ok, entry} = ExtRegistry.get(:snippets)
      assert {:git, git_opts} = entry.source
      assert git_opts.ref == "v1.0.0"
    end

    test "registers a git extension with SSH URL" do
      Minga.Config.extension(:private, git: "git@github.com:user/private.git")

      assert {:ok, entry} = ExtRegistry.get(:private)
      assert {:git, git_opts} = entry.source
      assert git_opts.url == "git@github.com:user/private.git"
    end

    test "passes extra options as config for git source" do
      Minga.Config.extension(:snippets,
        git: "https://github.com/user/snippets",
        branch: "main",
        greeting: "hello"
      )

      assert {:ok, entry} = ExtRegistry.get(:snippets)
      assert entry.config == [greeting: "hello"]
    end

    test "registers a hex-sourced extension" do
      Minga.Config.extension(:snippets,
        hex: "minga_snippets",
        app: :minga_snippets,
        version: "~> 0.3"
      )

      assert {:ok, %Entry{} = entry} = ExtRegistry.get(:snippets)
      assert {:hex, hex_opts} = entry.source
      assert hex_opts.package == "minga_snippets"
      assert hex_opts.version == "~> 0.3"
      assert hex_opts.app == :minga_snippets
    end

    test "registers a hex extension without version" do
      Minga.Config.extension(:minga_snippets, hex: "minga_snippets")

      assert {:ok, entry} = ExtRegistry.get(:minga_snippets)
      assert {:hex, hex_opts} = entry.source
      assert hex_opts.version == nil
    end

    test "passes extra options as config for hex source" do
      Minga.Config.extension(:snippets,
        hex: "minga_snippets",
        app: :minga_snippets,
        version: "~> 1.0",
        debug: true
      )

      assert {:ok, entry} = ExtRegistry.get(:snippets)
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
