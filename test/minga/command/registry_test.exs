defmodule Minga.Command.RegistryTest do
  use ExUnit.Case, async: true

  alias Minga.Command
  alias Minga.Command.Registry
  alias Minga.Test.Call

  # Each test gets its own named registry to avoid cross-test pollution.
  setup do
    name = :"registry_#{System.unique_integer([:positive])}"
    {:ok, pid} = Registry.start_link(name: name)
    Call.state(pid)
    {:ok, registry: name}
  end

  describe "built-in commands" do
    test "restores only selected panel commands whose names still belong to their source", %{
      registry: registry
    } do
      assert :ok =
               Registry.register_command(
                 registry,
                 :config,
                 %Command{
                   name: :missing,
                   description: "Missing",
                   execute: &Function.identity/1
                 },
                 :user
               )

      assert :ok =
               Registry.register_command(
                 registry,
                 :config,
                 %Command{
                   name: :claimed,
                   description: "Claimed",
                   execute: &Function.identity/1
                 },
                 :user
               )

      assert {:ok, missing, missing_id} = Registry.lookup_registered(registry, :missing)
      assert {:ok, builtin, builtin_id} = Registry.lookup_registered(registry, :save)
      assert {:ok, unrelated, unrelated_id} = Registry.lookup_registered(registry, :quit)

      bindings = Registry.bind_panel_commands(registry, MapSet.new([:missing, :claimed, :save]))
      snapshot = Registry.snapshot_panel_commands(registry, bindings)

      assert :ok = Registry.reset(registry)

      source = {:extension, :other}

      assert :ok =
               Registry.register(registry, source, :claimed, "New owner", &Function.identity/1)

      assert {:ok, ^source, claimed, claimed_id} = Registry.lookup_owned(registry, :claimed)

      assert :ok = Registry.finish_panel_commands(snapshot, {:restore, nil})
      assert {:ok, ^missing, ^missing_id} = Registry.lookup_registered(registry, :missing)
      assert {:ok, ^builtin, ^builtin_id} = Registry.lookup_registered(registry, :save)
      assert {:ok, ^source, ^claimed, ^claimed_id} = Registry.lookup_owned(registry, :claimed)
      assert {:ok, ^unrelated, new_id} = Registry.lookup_registered(registry, :quit)
      assert new_id != unrelated_id
    end

    test "panel restore requires the original project and respects a different visibility", %{
      registry: registry
    } do
      register = fn name, root ->
        command = %Command{name: name, description: root, execute: &Function.identity/1}
        Registry.register_command(registry, :config, command, {:project, root})
      end

      assert :ok = register.(:leaving, "/project-a")
      assert :ok = register.(:shared, "/project-a")
      assert :ok = register.(:retained, "/project-b")
      assert {:ok, retained, retained_id} = Registry.lookup_registered(registry, :retained)

      bindings =
        Registry.bind_panel_commands(registry, MapSet.new([:leaving, :shared, :retained]))

      snapshot = Registry.snapshot_panel_commands(registry, bindings)

      assert :ok = Registry.reset(registry)
      assert :ok = register.(:shared, "/project-b")
      assert {:ok, shared, shared_id} = Registry.lookup_registered(registry, :shared)

      assert :ok = Registry.finish_panel_commands(snapshot, {:restore, "/project-b"})
      assert :error = Registry.lookup_registered(registry, :leaving)
      assert {:ok, ^shared, ^shared_id} = Registry.lookup_registered(registry, :shared)
      assert {:ok, ^retained, ^retained_id} = Registry.lookup_registered(registry, :retained)

      snapshot =
        Registry.snapshot_panel_commands(registry, %{shared: shared_id, retained: retained_id})

      assert :ok = Registry.reset(registry)

      replacement = %Command{
        name: :shared,
        description: "User command",
        execute: &Function.identity/1
      }

      assert :ok = Registry.register_command(registry, :config, replacement, :user)
      assert {:ok, ^replacement, user_id} = Registry.lookup_registered(registry, :shared)

      assert :ok = Registry.finish_panel_commands(snapshot, {:restore, "/project-b"})
      assert {:ok, ^replacement, ^user_id} = Registry.lookup_registered(registry, :shared)
      assert {:ok, ^retained, ^retained_id} = Registry.lookup_registered(registry, :retained)
    end

    test "only the original caller can consume a captured registration", %{registry: registry} do
      assert :ok =
               Registry.register_command(
                 registry,
                 :config,
                 %Command{
                   name: :saved,
                   description: "Saved",
                   execute: &Function.identity/1
                 },
                 :user
               )

      assert {:ok, saved, saved_id} = Registry.lookup_registered(registry, :saved)
      snapshot = Registry.snapshot_panel_commands(registry, %{saved: saved_id})
      assert :ok = Registry.reset(registry)

      assert :ok =
               Task.await(
                 Task.async(fn -> Registry.finish_panel_commands(snapshot, {:restore, nil}) end)
               )

      assert :error = Registry.lookup_registered(registry, :saved)

      assert :ok = Registry.finish_panel_commands(snapshot, {:restore, nil})
      assert {:ok, ^saved, ^saved_id} = Registry.lookup_registered(registry, :saved)
      assert :ok = Registry.reset(registry)
      assert :ok = Registry.finish_panel_commands(snapshot, {:restore, nil})
      assert :error = Registry.lookup_registered(registry, :saved)
    end

    test "each insertion gets a fresh identity without changing execution lookup", %{registry: r} do
      {:ok, builtin, builtin_id} = Registry.lookup_registered(r, :save)
      assert Registry.lookup(r, :save) == {:ok, builtin}
      assert :ok = Registry.reset(r)
      assert {:ok, ^builtin, new_builtin_id} = Registry.lookup_registered(r, :save)
      assert new_builtin_id != builtin_id

      assert :ok = Registry.register(r, :registration_test, "Test", &Function.identity/1)
      assert {:ok, command, first} = Registry.lookup_registered(r, :registration_test)
      assert :ok = Registry.register_command(r, command)
      assert {:ok, ^command, second} = Registry.lookup_registered(r, :registration_test)
      assert first != second

      assert {:error, _collision} = Registry.register_command(r, {:extension, :example}, command)
      assert {:ok, ^command, ^second} = Registry.lookup_registered(r, :registration_test)

      assert :ok = Registry.unregister_source(r, :config)
      assert :error = Registry.lookup_registered(r, :registration_test)
    end

    test "all built-in commands are registered on start", %{registry: r} do
      names = r |> Registry.all() |> Enum.map(& &1.name) |> Enum.sort()

      # Core commands that must always be present (not exhaustive, but covers
      # all major categories). New commands are expected to be added over time.
      required_commands =
        [
          # Buffer management
          :save,
          :quit,
          :force_quit,
          :quit_all,
          :force_quit_all,
          :abort_quit,
          :buffer_list,
          :buffer_list_all,
          :buffer_next,
          :buffer_prev,
          :kill_buffer,
          :new_buffer,
          :force_kill_buffer,
          :view_messages,
          :view_warnings,
          :open_config,
          :reload_config,

          # Movement
          :move_left,
          :move_right,
          :move_up,
          :move_down,
          :half_page_down,
          :half_page_up,
          :page_down,
          :page_up,

          # Editing
          :delete_before,
          :delete_at,
          :delete_chars_at,
          :delete_chars_before,
          :insert_newline,
          :undo,
          :redo,
          :paste_after,
          :paste_before,
          :delete_line,
          :yank_line,

          # Search & UI
          :command_palette,
          :find_file,
          :search_project,
          :search_buffer,
          :search_and_replace,
          :theme_picker,
          :set_language,
          :diagnostics_list,
          :filetype_menu,

          # LSP
          :lsp_info,
          :lsp_restart,
          :lsp_start,
          :lsp_stop,
          :goto_definition,
          :hover,

          # Folding
          :fold_toggle,
          :fold_close,
          :fold_open,
          :fold_close_recursive,
          :fold_open_recursive,
          :fold_close_all,
          :fold_open_all,

          # Agent
          :toggle_agent_split,
          :agent_abort,
          :agent_new_session,
          :agent_start_session_picker,
          :agent_pick_model,
          :agent_pick_thinking,
          :agent_cycle_thinking,
          :agent_thinking_off,
          :agent_thinking_low,
          :agent_thinking_medium,
          :agent_thinking_high,

          # Line display
          :cycle_line_numbers,
          :toggle_wrap,
          :toggle_comment_line,
          :toggle_comment_selection,

          # Format & alternate
          :format_buffer,
          :alternate_file,

          # Diagnostics
          :next_diagnostic,
          :prev_diagnostic,

          # Tests
          :test_file,
          :test_all,
          :test_at_point,
          :test_rerun,
          :test_output
        ]
        |> Enum.sort()

      for cmd <- required_commands do
        assert cmd in names, "Expected command #{cmd} to be registered"
      end

      # Verify we have at least as many commands as the required set
      assert Enum.count(names) >= Enum.count(required_commands)
    end

    test "looking up :save returns the built-in save command", %{registry: r} do
      assert {:ok, %Command{name: :save, description: desc}} = Registry.lookup(r, :save)
      assert is_binary(desc) and byte_size(desc) > 0
    end

    test "agent scoped collapse surface keeps only the all-toggle command", %{registry: r} do
      assert {:ok,
              %Command{
                name: :agent_toggle_all_collapse,
                description: description,
                requires_buffer: false,
                scope: :agent
              }} = Registry.lookup(r, :agent_toggle_all_collapse)

      assert description =~ "Toggle"
      assert description =~ "all"

      removed_commands =
        for suffix <- [
              "toggle_collapse",
              "expand_at_cursor",
              "collapse_at_cursor",
              "collapse_all",
              "expand_all",
              "next_message",
              "next_tool_call",
              "prev_message",
              "prev_tool_call"
            ] do
          String.to_atom("agent_" <> suffix)
        end

      for removed <- removed_commands do
        assert :error = Registry.lookup(r, removed)
      end
    end

    test "all built-in commands have non-empty descriptions", %{registry: r} do
      for cmd <- Registry.all(r) do
        assert is_binary(cmd.description) and byte_size(cmd.description) > 0,
               "Command #{cmd.name} has an empty description"
      end
    end

    test "all built-in commands have callable execute functions", %{registry: r} do
      for cmd <- Registry.all(r) do
        assert is_function(cmd.execute),
               "Command #{cmd.name} has a non-function execute field"
      end
    end

    test "requires_buffer is set correctly for buffer-dependent commands", %{registry: r} do
      # Commands that need a buffer
      for name <- [:save, :move_left, :delete_before, :undo] do
        {:ok, cmd} = Registry.lookup(r, name)

        assert cmd.requires_buffer,
               "Expected #{name} to require a buffer"
      end

      # Commands that work without a buffer
      for name <- [:command_palette, :find_file, :toggle_agent_split, :new_buffer] do
        {:ok, cmd} = Registry.lookup(r, name)

        refute cmd.requires_buffer,
               "Expected #{name} to NOT require a buffer"
      end
    end
  end

  describe "register/4" do
    test "registers a new custom command", %{registry: r} do
      noop = fn state -> state end
      :ok = Registry.register(r, :my_cmd, "Do something", noop)

      assert {:ok, %Command{name: :my_cmd, description: "Do something", execute: ^noop}} =
               Registry.lookup(r, :my_cmd)
    end

    test "overwriting a command from the same source replaces it", %{registry: r} do
      first = fn state -> Map.put(state, :first, true) end
      second = fn state -> Map.put(state, :second, true) end

      :ok = Registry.register(r, :same_source_cmd, "First", first)
      :ok = Registry.register(r, :same_source_cmd, "Second", second)

      assert {:ok, %Command{description: "Second", execute: ^second}} =
               Registry.lookup(r, :same_source_cmd)
    end

    test "rejects duplicate command names from different sources", %{registry: r} do
      assert {:error, {:duplicate_name, :save, :builtin, :config}} =
               Registry.register(r, :save, "Custom save", fn s -> s end)
    end

    test "registered command appears in all/1", %{registry: r} do
      :ok = Registry.register(r, :unique_cmd, "Unique", fn s -> s end)
      names = r |> Registry.all() |> Enum.map(& &1.name)
      assert :unique_cmd in names
    end

    test "registering multiple distinct commands keeps all of them", %{registry: r} do
      :ok = Registry.register(r, :alpha, "Alpha", fn s -> s end)
      :ok = Registry.register(r, :beta, "Beta", fn s -> s end)

      assert {:ok, %Command{name: :alpha}} = Registry.lookup(r, :alpha)
      assert {:ok, %Command{name: :beta}} = Registry.lookup(r, :beta)
    end
  end

  describe "lookup/2" do
    test "returns :error for unknown command names", %{registry: r} do
      assert :error = Registry.lookup(r, :definitely_not_registered)
    end

    test "lookup is case-sensitive — :Save differs from :save", %{registry: r} do
      assert :error = Registry.lookup(r, :Save)
      assert {:ok, _} = Registry.lookup(r, :save)
    end
  end

  describe "all/1" do
    test "returns a list of Command structs", %{registry: r} do
      cmds = Registry.all(r)
      assert is_list(cmds)
      for cmd <- cmds, do: assert(%Command{} = cmd)
    end

    test "count grows when a new command is registered", %{registry: r} do
      before_count = Enum.count(Registry.all(r))
      :ok = Registry.register(r, :extra, "Extra", fn s -> s end)
      assert Enum.count(Registry.all(r)) == before_count + 1
    end

    test "count stays the same when an existing same-source command is overwritten", %{
      registry: r
    } do
      :ok = Registry.register(r, :extra, "Extra", fn s -> s end)
      before_count = Enum.count(Registry.all(r))
      :ok = Registry.register(r, :extra, "New extra description", fn s -> s end)
      assert Enum.count(Registry.all(r)) == before_count
    end
  end

  describe "reset/1" do
    test "removes commands outside the defaults and restores replaced built-ins", %{registry: r} do
      :ok = Registry.register(r, :custom_cmd, "Custom", fn s -> s end)
      :ok = Registry.register(r, :builtin, :retired_builtin, "Retired", fn s -> s end)
      :ok = Registry.unregister(r, :save)
      :ok = Registry.register(r, :save, "Temporary replacement", fn s -> s end)

      :ok = Registry.reset(r)

      assert :error = Registry.lookup(r, :custom_cmd)
      assert :error = Registry.lookup(r, :retired_builtin)
      assert {:ok, %Command{description: "Save the current file"}} = Registry.lookup(r, :save)
    end

    test "keeps built-in descriptions after rejected duplicate registration", %{registry: r} do
      assert {:error, {:duplicate_name, :save, :builtin, :config}} =
               Registry.register(r, :save, "Overridden save", fn s -> s end)

      :ok = Registry.reset(r)

      {:ok, cmd} = Registry.lookup(r, :save)
      assert cmd.description == "Save the current file"
    end

    test "count returns to built-in count after reset", %{registry: r} do
      built_in_count = Enum.count(Registry.all(r))
      :ok = Registry.register(r, :extra1, "E1", fn s -> s end)
      :ok = Registry.register(r, :extra2, "E2", fn s -> s end)
      assert Enum.count(Registry.all(r)) == built_in_count + 2

      :ok = Registry.reset(r)
      assert Enum.count(Registry.all(r)) == built_in_count
    end
  end

  describe "register_command/2" do
    test "registers a pre-built Command struct", %{registry: r} do
      cmd = %Command{
        name: :struct_cmd,
        description: "From struct",
        execute: fn s -> s end,
        requires_buffer: true
      }

      :ok = Registry.register_command(r, cmd)

      assert {:ok, registered} = Registry.lookup(r, :struct_cmd)
      assert registered.name == :struct_cmd
      assert registered.description == "From struct"
      assert registered.requires_buffer == true
    end

    test "preserves requires_buffer and option_toggle fields", %{registry: r} do
      cmd = %Command{
        name: :scoped_cmd,
        description: "Scopeable",
        execute: fn s -> s end,
        requires_buffer: true,
        option_toggle: :wrap
      }

      :ok = Registry.register_command(r, cmd)

      assert {:ok, registered} = Registry.lookup(r, :scoped_cmd)
      assert registered.requires_buffer == true
      assert registered.option_toggle == :wrap
    end
  end

  describe "unregister_source/2" do
    test "treats match-pattern atoms in a source as literals when removing commands", %{
      registry: r
    } do
      ext_source = {:extension, :_}
      other_source = {:extension, :other}

      ext_cmd = %Command{name: :ext_cmd, description: "Extension", execute: fn s -> s end}
      other_cmd = %Command{name: :other_cmd, description: "Other", execute: fn s -> s end}

      :ok = Registry.register_command(r, ext_source, ext_cmd)
      :ok = Registry.register_command(r, other_source, other_cmd)
      :ok = Registry.unregister_source(r, ext_source)

      assert :error = Registry.lookup(r, :ext_cmd)
      assert {:ok, %Command{name: :other_cmd}} = Registry.lookup(r, :other_cmd)
      assert {:ok, %Command{name: :save}} = Registry.lookup(r, :save)
    end
  end

  describe "unregister/2" do
    test "removes a registered command", %{registry: r} do
      :ok = Registry.register(r, :temp_cmd, "Temporary", fn s -> s end)
      assert {:ok, _} = Registry.lookup(r, :temp_cmd)

      :ok = Registry.unregister(r, :temp_cmd)
      assert :error = Registry.lookup(r, :temp_cmd)
    end

    test "no-op for unknown command names", %{registry: r} do
      assert :ok = Registry.unregister(r, :nonexistent_cmd)
    end

    test "does not affect other commands", %{registry: r} do
      :ok = Registry.register(r, :keep_me, "Keep", fn s -> s end)
      :ok = Registry.register(r, :remove_me, "Remove", fn s -> s end)

      :ok = Registry.unregister(r, :remove_me)

      assert {:ok, _} = Registry.lookup(r, :keep_me)
      assert :error = Registry.lookup(r, :remove_me)
    end
  end

  describe "execute function" do
    test "user-registered execute functions work correctly", %{registry: r} do
      :ok = Registry.register(r, :my_cmd, "Test", fn state -> Map.put(state, :ran, true) end)
      {:ok, cmd} = Registry.lookup(r, :my_cmd)
      result = cmd.execute.(%{})
      assert result == %{ran: true}
    end
  end
end
