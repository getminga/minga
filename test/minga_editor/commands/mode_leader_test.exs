defmodule MingaEditor.Commands.ModeLeaderTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Keymap.Active, as: ActiveKeymap
  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Defaults
  alias Minga.Keymap.Scope
  alias MingaEditor.Agent.SessionOrganization
  alias MingaEditor.Commands
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers

  defp build_state(scope, filetype) do
    {:ok, buf} =
      DynamicSupervisor.start_child(
        Minga.Buffer.Supervisor,
        {BufferProcess, content: "defmodule Foo do\nend\n", buffer_name: "foo.ex"}
      )

    BufferProcess.set_filetype(buf, filetype)
    {:ok, keymap} = ActiveKeymap.start_link(name: nil)
    {:ok, options} = Options.start_link(name: nil)

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      interaction: %MingaEditor.State.Interaction{keymap_server: keymap, options_server: options},
      workspace: %MingaEditor.Session.State{
        buffers: %Buffers{active: buf, list: [buf]},
        keymap_scope: scope
      }
    }
  end

  describe "mode_leader_for/1" do
    test "returns the active scope's localleader trie and display label when defined" do
      state = build_state(:agent, :elixir)

      {trie, label} = Commands.mode_leader_for(state)

      assert label == "Agent"

      for {key, command} <- [
            {?m, :agent_pick_model},
            {?t, :agent_pick_thinking},
            {?r, :agent_session_rename},
            {?a, :agent_session_archive},
            {?k, :agent_checklist},
            {?q, :agent_queued_inputs},
            {?h, :agent_retained_history},
            {?l, :agent_start_session_picker},
            {?x, :agent_stop_session}
          ] do
        assert {:command, ^command} = Bindings.lookup(trie, {key, 0})
      end
    end

    test "falls back to the active buffer's filetype trie with nil label in editor scope" do
      state = build_state(:editor, :elixir)

      {trie, label} = Commands.mode_leader_for(state)

      assert label == nil
      assert {:command, :alternate_file} = Bindings.lookup(trie, {?a, 0})
      assert {:prefix, _} = Bindings.lookup(trie, {?t, 0})
    end
  end

  describe "SPC m which-key and dispatch" do
    test "leader_start labels SPC m as Agent and replaces its bindings in agent scope" do
      state = build_state(:agent, :elixir)
      root = Defaults.leader_trie()

      updated = Commands.execute(state, {:leader_start, root})

      {:prefix, m_node} =
        Bindings.lookup(updated.workspace.editing.mode_state.leader_node, {?m, 0})

      assert m_node.description == "Agent"
      assert {:command, :agent_pick_model} = Bindings.lookup(m_node, {?m, 0})
      assert {:command, :agent_session_archive} = Bindings.lookup(m_node, {?a, 0})
    end

    test "CUA leader_progress with raw SPC m node uses Agent label and bindings in agent scope" do
      state = build_state(:agent, :elixir)
      {:prefix, raw_m} = Bindings.lookup(Defaults.leader_trie(), {?m, 0})
      assert raw_m.description == "Filetype"

      updated = Commands.execute(state, {:leader_progress, raw_m, ["SPC", "m"]})
      whichkey = updated.shell_runtime.state.whichkey

      assert whichkey.labels == ["Agent"]
      assert {:command, :agent_pick_model} = Bindings.lookup(whichkey.node, {?m, 0})
    end
  end

  describe "Scope.mode_leader_trie/2 and Scope.mode_leader_label/1" do
    test "scopes without localleader_keymap default to empty trie" do
      assert Bindings.children(Scope.mode_leader_trie(:editor)) == []
      assert Scope.mode_leader_label(:agent) == "Agent"
      assert Scope.mode_leader_label(:nonexistent_scope) == nil
      assert Bindings.children(Scope.mode_leader_trie(:nonexistent_scope)) == []
    end
  end

  describe "agent session switcher and archive toggle" do
    test ":agent_session_history opens Sessions sidebar and is bound to SPC a a and SPC '" do
      assert {:ok, command} =
               Minga.Command.Registry.lookup(Minga.Command.Registry, :agent_session_history)

      assert command.execute == (&SessionsSidebarWorkflow.open/1)

      assert {:command, :agent_session_history, _} =
               Bindings.lookup_sequence(Defaults.leader_trie(), [{?a, 0}, {?a, 0}])

      assert {:command, :agent_session_history, _} =
               Bindings.lookup_sequence(Defaults.leader_trie(), [{?', 0}])
    end

    test ":agent_session_archive is registered and publishes a notice when no saved local agent is displayed" do
      state = build_state(:agent, :elixir)
      assert SessionOrganization.origin(state) == nil

      next = Commands.execute(state, :agent_session_archive)

      assert next.shell_runtime.state.notice.message ==
               "Open a saved local agent to change its archive status."
    end

    test "Sessions sidebar shows an empty state offering New session when no sessions exist" do
      state = build_state(:editor, :elixir)

      dir =
        Path.join(System.tmp_dir!(), "minga-empty-sessions-#{System.unique_integer([:positive])}")

      opened = SessionsSidebarWorkflow.open(state, config_dir: dir)
      sidebar = SessionsSidebarWorkflow.state(opened)
      assert sidebar.visible?
      assert sidebar.focused?

      list =
        MingaEditor.RenderModel.UI.SessionsSidebarBuilder.build_for_editor(opened, true,
          config_dir: dir
        )

      assert list.empty.title == "No sessions yet."

      assert Enum.any?(
               list.empty.actions,
               &(&1.id == "new_session" and &1.label == "New session")
             )
    end
  end

  describe "SPC h k describe_key with resolved SPC m trie" do
    defp describe_keys(state, keys) do
      state = Commands.execute(state, :describe_key)

      Enum.reduce_while(keys, state, fn key, acc ->
        ms = acc.workspace.editing.mode_state

        case Minga.Mode.Normal.handle_key(key, ms) do
          {:continue, new_ms} ->
            {:cont, MingaEditor.Editing.update_mode_state(acc, fn _ -> new_ms end)}

          {:execute, cmd, _new_ms} ->
            {:halt, cmd}
        end
      end)
    end

    test "reports Agent SPC m bindings in :agent scope" do
      state = build_state(:agent, :elixir)

      assert {:describe_key_result, "SPC m m", :agent_pick_model, "Pick model"} =
               describe_keys(state, [{?\s, 0}, {?m, 0}, {?m, 0}])

      assert {:describe_key_result, "SPC m a", :agent_session_archive,
              "Archive or unarchive agent"} =
               describe_keys(state, [{?\s, 0}, {?m, 0}, {?a, 0}])
    end

    test "reports filetype SPC m bindings in :editor scope" do
      state = build_state(:editor, :elixir)

      assert {:describe_key_result, "SPC m a", :alternate_file, "Alternate file"} =
               describe_keys(state, [{?\s, 0}, {?m, 0}, {?a, 0}])
    end
  end
end
