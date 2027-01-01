defmodule MingaEditor.Handlers.GuiActionHandlerTest do
  @moduledoc """
  Pure-function tests for `MingaEditor.Handlers.GuiActionHandler`.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Minga.Events
  alias Minga.Editing.Completion
  alias Minga.Editing.Completion.Item, as: CompletionItem
  alias Minga.Extension.{CodeLease, InvocationContext, Publication}
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Text
  alias Minga.RenderModel.UI.StructuredList.Control
  alias Minga.Test.FileTreeCopyFixture, as: CopyFixture
  alias MingaEditor.FocusOwner
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Agent.FileChange
  alias MingaEditor.Agent.SemanticUI.Registry, as: SemanticUIRegistry
  alias MingaEditor.Commands
  alias MingaEditor.Editing
  alias MingaEditor.Extension.{PanelOffers, Sidebar}
  alias MingaEditor.Extension.Sidebar.{Snapshot, View}
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Test.SidebarActionProbe
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Observatory
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.Window
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.ModalOverlay.Completion, as: CompletionPayload
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload
  alias MingaEditor.State.Frontend, as: FrontendState
  alias MingaEditor.State.ResourcePressure
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.Windows
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
  alias MingaEditor.UI.Notification
  alias MingaEditor.UI.NotificationCenter
  alias MingaEditor.UI.Popup.Active, as: PopupActive
  alias Minga.Popup.Rule
  alias Minga.Project.FileTree, as: ProjectFileTree
  alias MingaEditor.WindowTree

  setup do
    table = Module.concat(__MODULE__, "Sidebar#{System.unique_integer([:positive])}")
    semantic_table = Module.concat(__MODULE__, "SemanticUI#{System.unique_integer([:positive])}")
    start_supervised!({Sidebar, name: table, notify: false})
    pid = start_supervised!({Minga.Extension.Publication, name: semantic_table})
    {:ok, host} = Minga.Extension.Publication.host(pid)
    %{sidebar_registry: table, semantic_registry: host}
  end

  describe "Home and New project surface actions" do
    setup %{sidebar_registry: table} do
      editor = base_state(table, backend: :gui, rendering: :disabled)

      home =
        SessionState.enter_home(editor.workspace,
          place: :outside,
          git: nil,
          recents: [],
          projects: []
        )

      %{editor: editor, home: %{editor | workspace: home}}
    end

    test "payloads acknowledge accepted edit sequences and resets invalidate older edits", %{
      home: home
    } do
      assert %{composer_generation: 0, composer_acknowledged_edit_seq: 0} =
               home.workspace.launchpad

      change = {:surface_action_payload, 192, 1, "composer_change", 0, 5, "hello"}
      edited = GuiActionHandler.dispatch(home, change)

      assert %{composer_text: "hello", composer_generation: 0, composer_acknowledged_edit_seq: 5} =
               edited.workspace.launchpad

      oversized = String.duplicate("a", Minga.RenderModel.UI.EmptyState.max_composer_bytes() + 1)

      rejected =
        GuiActionHandler.dispatch(
          edited,
          {:surface_action_payload, 192, 1, "composer_change", 0, 6, oversized}
        )

      assert %{composer_text: "hello", composer_generation: 1, composer_acknowledged_edit_seq: 0} =
               rejected.workspace.launchpad

      assert %{composer_text: "", composer_generation: 2, composer_acknowledged_edit_seq: 0} =
               MingaEditor.State.Launchpad.clear_composer(rejected.workspace.launchpad)

      opened = Commands.Project.execute(rejected, :project_new)

      assert {:new_project, %{generation: generation, acknowledged_edit_seq: 0}} =
               opened.shell_runtime.state.modal

      assert generation > 0

      edited =
        GuiActionHandler.dispatch(opened, {:surface_action_payload, 193, 1, "change", 0, 3, "/"})

      assert {:new_project,
              %{path_text: "/", error: error, generation: ^generation, acknowledged_edit_seq: 3}} =
               edited.shell_runtime.state.modal

      assert error != ""

      rejected = GuiActionHandler.dispatch(edited, {:surface_action, 193, 1, "submit", 0})

      assert {:new_project, %{generation: ^generation, acknowledged_edit_seq: 3} = modal} =
               rejected.shell_runtime.state.modal

      failed = NewProjectPayload.fail(modal, "Could not create /.")
      assert failed.generation == generation + 1
      assert failed.acknowledged_edit_seq == 0
    end

    test "an incorrect surface offer cannot change or submit Home or New project", %{home: home} do
      home =
        GuiActionHandler.dispatch(
          home,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep"}
        )

      assert home.workspace.launchpad.composer_text == "Keep"

      assert_ignored_actions(home, [
        {:surface_action_payload, 192, 2, "composer_change", 0, 0, "Ignored"},
        {:surface_action, 192, 2, "composer_submit", 0}
      ])

      modal = Commands.Project.execute(home, :project_new)
      assert {:new_project, %NewProjectPayload{}} = modal.shell_runtime.state.modal

      assert_ignored_actions(modal, [
        {:surface_action_payload, 193, 2, "change", 0, 0, "~"},
        {:surface_action, 193, 2, "submit", 0},
        {:surface_action, 193, 2, "cancel", 0}
      ])
    end

    test "delayed actions cannot change Home after leaving or while Setup covers it", %{
      editor: editor,
      home: home
    } do
      home =
        GuiActionHandler.dispatch(
          home,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep draft"}
        )

      assert home.workspace.launchpad.composer_text == "Keep draft"

      departed = %{
        editor
        | workspace: SessionState.set_launchpad(editor.workspace, home.workspace.launchpad)
      }

      covered = Commands.Onboarding.open(home, origin: :setup, probe_async?: false)
      assert {:onboarding, _} = covered.shell_runtime.state.modal
      refute EmptyStateBuilder.home_displayed?(departed)
      assert EmptyStateBuilder.home_displayed?(covered)
      refute EmptyStateBuilder.home_actionable?(covered)

      actions = [
        {:surface_action, 192, 1, "pick_model", 0},
        {:surface_action, 192, 1, "review", 0},
        {:surface_action, 192, 1, "composer_submit", 0},
        {:surface_action, 192, 1, "composer_focus", 1},
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Overwritten"}
      ]

      assert_ignored_actions(departed, actions)
      assert_ignored_actions(covered, actions)
    end
  end

  defp assert_ignored_actions(state, actions) do
    for action <- actions, do: assert(GuiActionHandler.dispatch(state, action) == state)
  end

  test "scroll_to_line is state-only and outer housekeeping submits exactly one render", %{
    sidebar_registry: table
  } do
    state = base_state(table, backend: :gui)
    state = %{state | render: MingaEditor.State.Render.connect_renderer(state.render, self())}
    snapshot = MingaEditor.Input.Router.capture_snapshot(state)
    revision = state.render.render_correlation.latest_intent_revision

    window = state.workspace.windows.map[state.workspace.windows.active]

    handled =
      GuiActionHandler.dispatch(
        state,
        {:scroll_to_line, window.id, window.accessibility_generation, 1}
      )

    assert handled.render.render_correlation.latest_intent_revision == revision

    window = Map.fetch!(handled.workspace.windows.map, handled.workspace.windows.active)
    assert window.viewport.top == 1
    assert window.scroll_echo_anchor == {1, 0, 0}
    assert window.scroll_detach_cursor == {0, 0}
    refute_receive {:"$gen_cast", {:render, _, _, _}}, 0

    rendered = MingaEditor.Input.Router.post_action_housekeeping(handled, snapshot)

    assert rendered.render.render_correlation.latest_intent_revision == revision + 1

    assert_receive {:"$gen_cast", {:render, %MingaEditor.Renderer.Submission{}, _seq, _pushed_at}}

    refute_receive {:"$gen_cast", {:render, _, _, _}}, 0
  end

  test "config_query refreshes settings and submits a framed keyframe response", %{
    sidebar_registry: table
  } do
    capabilities = %Capabilities{frontend_type: :native_gui, semantic_ui: true}
    owner = self()
    renderer = spawn(fn -> renderer_probe(owner) end)
    on_exit(fn -> Process.exit(renderer, :kill) end)
    state = base_state(table, backend: :gui, capabilities: capabilities)
    state = %{state | render: MingaEditor.State.Render.connect_renderer(state.render, renderer)}
    snapshot = MingaEditor.Input.Router.capture_snapshot(state)

    handled = GuiActionHandler.dispatch(state, :config_query)

    assert handled.appearance.gui_config_state != nil
    assert handled.render.render_correlation.keyframe_pending?

    MingaEditor.Input.Router.post_action_housekeeping(handled, snapshot)

    assert_receive {:renderer_reset,
                    %MingaEditor.RenderPipeline.Intent{
                      frame: %MingaEditor.RenderPipeline.FrameIntent{
                        force_keyframe?: false,
                        gui_config_state: config_state
                      }
                    }}

    assert config_state == handled.appearance.gui_config_state
  end

  test "space leader replay is key-local and outer housekeeping submits exactly one render", %{
    sidebar_registry: table
  } do
    state = base_state(table, backend: :gui)
    state = %{state | render: MingaEditor.State.Render.connect_renderer(state.render, self())}
    snapshot = MingaEditor.Input.Router.capture_snapshot(state)
    revision = state.render.render_correlation.latest_intent_revision

    original = Minga.Buffer.content(state.workspace.buffers.active)

    held = GuiActionHandler.dispatch(state, {:space_leader_gesture, :begin})
    handled = GuiActionHandler.dispatch(held, {:space_leader_gesture, {:chord, ?j, 0}})

    # Vim Normal: the withheld SPC replays as a leader key, never as text.
    assert Minga.Buffer.content(handled.workspace.buffers.active) == original
    assert Minga.Buffer.cursor(handled.workspace.buffers.active) == {0, 0}
    assert MingaEditor.KeystrokeHistory.size(handled.interaction.keystroke_history) == 2
    assert handled.render.render_correlation.latest_intent_revision == revision
    refute_receive {:"$gen_cast", {:render, _, _, _}}, 0

    rendered = MingaEditor.Input.Router.post_action_housekeeping(handled, snapshot)

    assert rendered.render.render_correlation.latest_intent_revision == revision + 1

    assert_receive {:"$gen_cast", {:render, %MingaEditor.Renderer.Submission{}, _seq, _pushed_at}}

    refute_receive {:"$gen_cast", {:render, _, _, _}}, 0
  end

  describe "space leader gesture in CUA mode" do
    test "a chord that matches a leader binding enters the leader and types nothing", %{
      sidebar_registry: table
    } do
      state = cua_state(table)
      original = Minga.Buffer.content(state.workspace.buffers.active)

      held = GuiActionHandler.dispatch(state, {:space_leader_gesture, :begin})
      handled = GuiActionHandler.dispatch(held, {:space_leader_gesture, {:chord, ?f, 0}})

      assert Minga.Buffer.content(handled.workspace.buffers.active) == original
      assert Runtime.state(handled.shell_runtime).whichkey.node != nil
    end

    test "a chord with no leader binding types the withheld space and the key", %{
      sidebar_registry: table
    } do
      state = cua_state(table)

      held = GuiActionHandler.dispatch(state, {:space_leader_gesture, :begin})
      handled = GuiActionHandler.dispatch(held, {:space_leader_gesture, {:chord, ?~, 0}})

      assert Minga.Buffer.content(handled.workspace.buffers.active) ==
               " ~line one\nline two\nline three"
    end
  end

  test "stale and unknown completion identities cannot mutate the active completion", %{
    sidebar_registry: table
  } do
    item = CompletionItem.from_fields(:test, %{label: "candidate"})
    completion = Completion.new([item], {0, 0})
    state = base_state(table)
    payload = completion_payload(state, completion)
    generation = CompletionPayload.presentation_generation(payload)

    state =
      state
      |> then(&%{&1 | workspace: SessionState.transition_mode(&1.workspace, :insert)})
      |> ModalWorkflow.open({:completion, payload})

    original_text = Minga.Buffer.content(state.workspace.buffers.active)

    stale =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :completion,
          intent: :accept,
          generation: generation + 1,
          item_id: CompletionItem.wire_id(item)
        }
      )

    assert ModalWorkflow.completion(stale) == completion
    assert Minga.Buffer.content(stale.workspace.buffers.active) == original_text
    assert stale.render.render_correlation.keyframe_pending?

    unknown =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :completion,
          intent: :accept,
          generation: generation,
          item_id: "unknown-item"
        }
      )

    assert ModalWorkflow.completion(unknown) == completion
    assert Minga.Buffer.content(unknown.workspace.buffers.active) == original_text
    assert unknown.render.render_correlation.keyframe_pending?
  end

  test "notification dismiss removes only the selected notification", %{sidebar_registry: table} do
    state =
      table
      |> base_state()
      |> then(fn state ->
        %{
          state
          | feedback:
              MingaEditor.State.Feedback.upsert_notification(
                state.feedback,
                Notification.new(
                  id: "build:test",
                  level: :progress,
                  title: "Building Minga",
                  created_at: 1_715_000_000
                )
              )
        }
      end)
      |> then(fn state ->
        %{
          state
          | feedback:
              MingaEditor.State.Feedback.upsert_notification(
                state.feedback,
                Notification.new(
                  id: "other",
                  level: :info,
                  title: "Still here",
                  created_at: 1_715_000_010
                )
              )
        }
      end)

    state = GuiActionHandler.dispatch(state, {:notification_dismiss, "build:test"})

    assert NotificationCenter.find(state.feedback.notifications, "build:test") == nil
    assert [%{id: "other"}] = NotificationCenter.list(state.feedback.notifications)
  end

  test "output close only dismisses the identified offer", %{sidebar_registry: table} do
    state = OutputDrawerWorkflow.open(base_state(table), :warnings)
    {offer, stream} = OutputDrawerWorkflow.target(state)

    stale = GuiActionHandler.dispatch(state, {:surface_action, 2, offer + 1, "close", 0})
    assert OutputDrawerWorkflow.target(stale) == {offer, stream}

    closed = GuiActionHandler.dispatch(state, {:surface_action, 2, offer, "close", 0})
    assert OutputDrawerWorkflow.target(closed) == nil
  end

  test "accessibility pane focus uses the window focus workflow", %{sidebar_registry: table} do
    state = OutputDrawerWorkflow.open(base_state(table), :messages)

    active_id = state.workspace.windows.active

    generation =
      state.workspace.windows.map |> Map.fetch!(active_id) |> Window.accessibility_generation()

    focused = GuiActionHandler.dispatch(state, {:focus_window, active_id, generation})

    refute FocusOwner.derive(focused).surface == :output
    assert focused.workspace.windows.active == state.workspace.windows.active
  end

  @tag :tmp_dir
  test "admitted pane focus leaves the visible file tree, but stale focus does not", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    state = base_state(table)
    other = Window.new(2, state.workspace.buffers.active, 24, 40)
    {:ok, tree} = WindowTree.split(state.workspace.windows.tree, 1, :vertical, other.id)

    windows = state.workspace.windows |> Windows.add_window(other) |> Windows.set_tree(tree)
    tree = ProjectFileTree.new(root) |> ProjectFileTree.put_entries([])
    file_tree = FileTreeState.open(state.workspace.file_tree, tree, nil)

    workspace =
      state.workspace
      |> SessionState.set_windows(windows)
      |> SessionState.set_file_tree(file_tree)

    state = Commands.FileTree.focus_tree(%{state | workspace: workspace})
    assert state.workspace.keymap_scope == :file_tree
    assert FileTreeState.focused?(state.workspace.file_tree)

    for id <- [1, 2] do
      generation = Window.accessibility_generation(Map.fetch!(windows.map, id))
      stale = GuiActionHandler.dispatch(state, {:focus_window, id, generation + 1})
      assert stale.workspace.windows.active == 1
      assert stale.workspace.keymap_scope == :file_tree
      assert FileTreeState.focused?(stale.workspace.file_tree)

      focused = GuiActionHandler.dispatch(state, {:focus_window, id, generation})
      assert focused.workspace.windows.active == id
      assert focused.workspace.keymap_scope == :editor
      assert FileTreeState.visible?(focused.workspace.file_tree)
      refute FileTreeState.focused?(focused.workspace.file_tree)
    end
  end

  test "admitted native :focus_window releases extension sidebar focus while keeping it visible and lets j reach the editor",
       %{sidebar_registry: table} do
    assert :ok =
             Sidebar.register(table, :config, %{
               id: "ext_git",
               display_name: "Git Status",
               priority: 20,
               visible?: true,
               focused?: true
             })

    buffer = start_supervised!({Minga.Buffer.Process, content: "first\nsecond"})
    state = table |> base_state(buffer: buffer, rendering: :disabled) |> View.capture()
    active_id = state.workspace.windows.active
    window = Map.fetch!(state.workspace.windows.map, active_id)
    generation = Window.accessibility_generation(window)

    assert %{id: "ext_git", focused?: true} = Sidebar.active_left(state)

    stale = GuiActionHandler.dispatch(state, {:focus_window, active_id, generation + 1})
    assert Sidebar.active_left(stale).focused?
    assert stale.workspace.windows.active == active_id

    focused = GuiActionHandler.dispatch(state, {:focus_window, active_id, generation})
    assert %{id: "ext_git", visible?: true, focused?: false} = Sidebar.active_left(focused)
    MingaEditor.Input.Router.route_key(focused, ?j, 0)
    assert Minga.Buffer.cursor(buffer) == {1, 0}
  end

  @tag :tmp_dir
  test "queued accessibility focus cannot target replacement content", %{sidebar_registry: table} do
    state = OutputDrawerWorkflow.open(base_state(table), :messages)
    active_id = state.workspace.windows.active
    old_window = Map.fetch!(state.workspace.windows.map, active_id)
    old_generation = Window.accessibility_generation(old_window)
    replacement = Window.show_empty_state(old_window)
    refute Window.accessibility_generation(replacement) == old_generation

    state = %{
      state
      | workspace: SessionState.replace_window(state.workspace, active_id, replacement)
    }

    stale = GuiActionHandler.dispatch(state, {:focus_window, active_id, old_generation})
    assert FocusOwner.derive(stale).surface == :output

    current_generation = Window.accessibility_generation(replacement)
    focused = GuiActionHandler.dispatch(state, {:focus_window, active_id, current_generation})
    refute FocusOwner.derive(focused).surface == :output
  end

  test "output resize accepts 10..60 and ignores out-of-range values", %{sidebar_registry: table} do
    state = OutputDrawerWorkflow.open(base_state(table), :messages)
    {offer, _stream} = OutputDrawerWorkflow.target(state)
    initial = state.shell_runtime.state.output.height_percent

    assert GuiActionHandler.dispatch(state, {:surface_action, 2, offer, "resize", 5}).shell_runtime.state.output.height_percent ==
             initial

    assert GuiActionHandler.dispatch(state, {:surface_action, 2, offer, "resize", 80}).shell_runtime.state.output.height_percent ==
             initial

    low = GuiActionHandler.dispatch(state, {:surface_action, 2, offer, "resize", 10})
    high = GuiActionHandler.dispatch(state, {:surface_action, 2, offer, "resize", 60})

    assert low.shell_runtime.state.output.height_percent == 10
    assert high.shell_runtime.state.output.height_percent == 60
  end

  test "surface_action and surface_action_payload route Output (surface 2) and reject stale offers",
       %{sidebar_registry: table} do
    state = OutputDrawerWorkflow.open(base_state(table), :messages)
    {offer, _stream} = OutputDrawerWorkflow.target(state)

    stale =
      GuiActionHandler.dispatch(state, {:surface_action, 2, offer + 1, "close", 0})

    assert OutputDrawerWorkflow.target(stale) != nil

    resized =
      GuiActionHandler.dispatch(state, {:surface_action, 2, offer, "resize", 25})

    assert resized.shell_runtime.state.output.height_percent == 25

    filtered =
      GuiActionHandler.dispatch(
        resized,
        {:surface_action_payload, 2, offer, "set_query", 0, 0, "warn"}
      )

    assert filtered.shell_runtime.state.output.query == "warn"

    bad_utf8 =
      GuiActionHandler.dispatch(
        filtered,
        {:surface_action_payload, 2, offer, "set_query", 0, 0, <<255>>}
      )

    assert bad_utf8.shell_runtime.state.output.query == "warn"

    reset =
      GuiActionHandler.dispatch(filtered, {:surface_action, 2, offer, "reset_filters", 0})

    assert reset.shell_runtime.state.output.query == ""

    closed =
      GuiActionHandler.dispatch(reset, {:surface_action, 2, offer, "close", 0})

    assert OutputDrawerWorkflow.target(closed) == nil
  end

  test "surface_action routes Install Output (surface 3) with stale-offer close allowed", %{
    sidebar_registry: table
  } do
    state = base_state(table)

    drawer =
      MingaEditor.Shell.Traditional.InstallOutputDrawer.new(
        :minga_example,
        42,
        {make_ref(), 1},
        1,
        "line 1\nline 2\n"
      )

    state = %{
      state
      | shell_runtime:
          Runtime.install_traditional_state(
            state.shell_runtime,
            MingaEditor.Shell.Traditional.State.open_install_output_drawer(
              Runtime.state(state.shell_runtime),
              drawer
            )
          )
    }

    stale_select =
      GuiActionHandler.dispatch(state, {:surface_action, 3, 999, "select", 2})

    assert stale_select.shell_runtime.state.install_output_drawer.selected == nil

    selected =
      GuiActionHandler.dispatch(state, {:surface_action, 3, 42, "select", 2})

    assert selected.shell_runtime.state.install_output_drawer.selected == 2

    alias MingaEditor.Shell.Traditional.ToolsDrawerWorkflow

    tools = ToolsDrawerWorkflow.open(selected, :all, statuses: [], check_updates?: false)
    offer = ToolsDrawerWorkflow.shown(tools).offer

    assert GuiActionHandler.dispatch(tools, {:surface_action, 3, 999, "close", 0}) == tools

    assert GuiActionHandler.dispatch(tools, {:surface_action, 8, offer + 100, "close", 0}) ==
             tools

    restored = GuiActionHandler.dispatch(tools, {:surface_action, 8, offer, "close", 0})
    assert restored.shell_runtime.state.install_output_drawer.selected == 2

    closed =
      GuiActionHandler.dispatch(restored, {:surface_action, 3, 999, "close", 0})

    assert closed.shell_runtime.state.install_output_drawer == nil
  end

  @tag :tmp_dir
  test "activating visible sidebars updates focus and keyboard scope", %{
    sidebar_registry: table,
    tmp_dir: directory
  } do
    file_tree_state =
      %FileTreeState{}
      |> FileTreeState.open(ProjectFileTree.new(directory), nil)
      |> FileTreeState.hide()

    state = base_state(table)
    state = %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree_state)}

    assert {:ok, file_tree_active} = Sidebar.select(state, :builtin, "file_tree")

    assert file_tree_active.workspace.file_tree.visibility == :focused
    assert file_tree_active.workspace.keymap_scope == :file_tree
    assert SidebarWorkflow.active_id(file_tree_active) == "file_tree"

    observatory_state = SidebarWorkflow.open_observatory(state, nil)
    assert {:ok, with_tree} = Sidebar.select(observatory_state, :builtin, "file_tree")
    assert with_tree.workspace.keymap_scope == :file_tree
    assert FileTreeState.focused?(with_tree.workspace.file_tree)

    assert {:ok, observatory_active} = Sidebar.select(with_tree, :builtin, "observatory")

    refute FileTreeState.focused?(observatory_active.workspace.file_tree)
    assert observatory_active.workspace.keymap_scope == :editor
    assert SidebarWorkflow.active_id(observatory_active) == "observatory"
  end

  test "the native Sessions launcher invokes the same advice as the shortcuts", %{
    sidebar_registry: table
  } do
    alias Minga.Config.Advice

    advice_table = Module.concat(__MODULE__, "SessionsAdvice")
    start_supervised!({Advice, name: advice_table})

    state = base_state(table)
    state = %{state | interaction: %{state.interaction | advice_table: advice_table}}
    caller = self()

    for command <- [:agent_session_history, :agent_tasks] do
      assert :ok =
               Advice.register(advice_table, :override, command, fn state ->
                 send(caller, {:sessions_launch, command})
                 state
               end)
    end

    entry = Sidebar.get(state, "sessions")
    assert {:ok, _state} = Sidebar.select(state, :builtin, "sessions")
    assert_received {:sessions_launch, :agent_session_history}

    Sidebar.dispatch_action_for_entry(state, entry, "toggle", %{})
    assert_received {:sessions_launch, :agent_tasks}
  end

  @tag :tmp_dir
  test "file tree sidebar actions use the registered FileTree action handler", %{
    sidebar_registry: table,
    tmp_dir: tmp_dir
  } do
    state = base_state(table)

    file_tree =
      %FileTreeState{}
      |> FileTreeState.open(ProjectFileTree.new(tmp_dir) |> ProjectFileTree.put_entries([]), nil)
      |> FileTreeState.hide()

    state = %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}

    assert {:ok, opened} = Sidebar.select(state, :builtin, "file_tree")

    assert FileTreeState.tree(opened.workspace.file_tree) != nil
    assert FileTreeState.focused?(opened.workspace.file_tree)
    assert SidebarWorkflow.active_id(opened) == "file_tree"
    assert %{visible?: true, focused?: true} = Sidebar.get(opened, "file_tree")

    focused =
      Sidebar.dispatch_action_for_entry(
        %{opened | workspace: %{opened.workspace | keymap_scope: :editor}},
        Sidebar.get(opened, "file_tree"),
        "activate",
        %{}
      )

    assert FileTreeState.focused?(focused.workspace.file_tree)
    assert focused.workspace.keymap_scope == :file_tree
    assert SidebarWorkflow.active_id(focused) == "file_tree"

    assert {:ok, hidden} = Sidebar.select(focused, :builtin, "file_tree")

    # Closing hides the sidebar and keeps the loaded tree ready to reopen (#2626).
    hidden_state = hidden.workspace.file_tree
    assert FileTreeState.tree(hidden_state) != nil
    refute FileTreeState.visible?(hidden_state)
    refute FileTreeState.focused?(hidden_state)
    assert SidebarWorkflow.active_id(hidden) == nil
    assert %{visible?: false, focused?: false} = Sidebar.get(hidden, "file_tree")
  end

  @tag :tmp_dir
  test "stale and unknown file-tree identities cannot move the current selection", %{
    sidebar_registry: table,
    tmp_dir: tmp_dir
  } do
    entries = [
      %{
        name: "a.ex",
        path: Path.join(tmp_dir, "a.ex"),
        dir?: false,
        depth: 0,
        last_child?: false,
        guides: []
      },
      %{
        name: "b.ex",
        path: Path.join(tmp_dir, "b.ex"),
        dir?: false,
        depth: 0,
        last_child?: true,
        guides: []
      }
    ]

    file_tree =
      %FileTreeState{}
      |> FileTreeState.open(
        ProjectFileTree.new(tmp_dir) |> ProjectFileTree.put_entries(entries),
        nil
      )

    generation = FileTreeState.presentation_generation(file_tree)
    state = base_state(table)
    state = %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}

    stale =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :file_tree,
          intent: :primary,
          generation: generation + 1,
          item_id: Path.expand(Path.join(tmp_dir, "b.ex"))
        }
      )

    assert FileTreeState.tree(stale.workspace.file_tree).cursor == 0
    assert stale.render.render_correlation.keyframe_pending?

    unknown =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :file_tree,
          intent: :primary,
          generation: generation,
          item_id: "missing-row"
        }
      )

    assert FileTreeState.tree(unknown.workspace.file_tree).cursor == 0
    assert unknown.render.render_correlation.keyframe_pending?

    # Toggling a named file is a no-op, not an implicit selection or open.
    resolved =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :file_tree,
          intent: :toggle,
          generation: generation,
          item_id: Path.expand(Path.join(tmp_dir, "b.ex"))
        }
      )

    assert FileTreeState.tree(resolved.workspace.file_tree).cursor == 0
  end

  test "the Git panel toggle routes to :git_status_toggle when registered and is a no-op otherwise",
       %{sidebar_registry: table} do
    state = base_state(table)

    toggled = GuiActionHandler.dispatch(state, {:toggle_panel, 2})

    assert toggled == state

    activated = Sidebar.dispatch_action(table, state, "git_status", "activate", %{})

    assert activated == state

    command_registry = Module.concat(__MODULE__, "Cmds#{System.unique_integer([:positive])}")
    start_supervised!({Minga.Command.Registry, name: command_registry})
    test_pid = self()

    :ok =
      Minga.Command.Registry.register(
        command_registry,
        {:extension, :git_extended_test},
        :git_status_toggle,
        "Toggle git status",
        fn current_state ->
          send(test_pid, :git_status_toggle_ran)
          current_state
        end
      )

    registered = %{
      state
      | interaction: %{state.interaction | command_registry: command_registry}
    }

    assert %MingaEditor.State{} = GuiActionHandler.dispatch(registered, {:toggle_panel, 2})
    assert_receive :git_status_toggle_ran
  end

  test "dashboard actions execute the command offered by the projected card",
       %{
         sidebar_registry: table,
         semantic_registry: semantic_table
       } do
    :ok =
      SemanticUIRegistry.register(semantic_table, {:bundle, :gui_action_test}, %{
        id: "gui-action-test",
        surface: :dashboard_section,
        payload: [%Text{text: "GUI action test"}],
        actions: [
          %{
            id: "choose_register",
            label: "Choose register",
            editor_action: {:select_register, "g"}
          }
        ]
      })

    {state, offer} = captured_panel(table, semantic_table)

    new_state =
      GuiActionHandler.dispatch(
        state,
        {:surface_action, 131, offer, "choose_register", 0}
      )

    assert Editing.active_register(new_state) == "g"
  end

  test "extension panel surface actions ignore unknown offers", %{sidebar_registry: table} do
    state = base_state(table)

    assert GuiActionHandler.dispatch(state, {:surface_action, 131, 999_999, "refresh", 0}) ==
             state
  end

  test "font size actions mark retained window state reset-pending", %{sidebar_registry: table} do
    state = table |> base_state() |> clear_window_reset_pending()

    new_state = GuiActionHandler.dispatch(state, {:font_size_adjust, :increase})

    assert new_state.appearance.font_size_override != nil

    assert Enum.all?(Map.values(new_state.workspace.windows.map), fn %Window{} = window ->
             match?(%MingaEditor.Window.RenderCache{}, window.render_cache)
           end)
  end

  test "font size reset clears override and marks retained state reset-pending", %{
    sidebar_registry: table
  } do
    state =
      table
      |> base_state()
      |> clear_window_reset_pending()
      |> Map.put(:font_size_override, 18)

    new_state = GuiActionHandler.dispatch(state, {:font_size_adjust, :reset})

    assert new_state.appearance.font_size_override == nil

    assert Enum.all?(Map.values(new_state.workspace.windows.map), fn %Window{} = window ->
             match?(%MingaEditor.Window.RenderCache{}, window.render_cache)
           end)
  end

  test "sidebar selection routes to extension-owned sidebars", %{sidebar_registry: table} do
    source = {:extension, :gui_action_test}
    {:ok, host} = Publication.host(table)
    lease = start_supervised!({CodeLease, name: nil})

    {:ok, origin} =
      CodeLease.prepare_publication(source, [SidebarActionProbe], host, server: lease)

    :ok = CodeLease.activate_source(source, [SidebarActionProbe], server: lease)

    InvocationContext.with_publication(source, origin, fn ->
      assert :ok =
               Sidebar.register(host, source, %{
                 id: "outline",
                 display_name: "Outline",
                 semantic_kind: "generic_tree",
                 action_handler: {SidebarActionProbe, :publish_notice}
               })
    end)

    state = base_state(table)

    assert {:ok, new_state} = Sidebar.select(state, source, "outline")

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(new_state) ==
             "activate:generic_tree"
  end

  test "command-opened observatory replaces stale active sidebar id", %{sidebar_registry: table} do
    state = base_state(table)

    frontend =
      FrontendState.accept_capabilities(
        state.frontend,
        %Capabilities{frontend_type: :native_gui, semantic_ui: true}
      )

    file_tree = state.workspace.file_tree |> FileTreeState.loading() |> FileTreeState.focus()

    workspace =
      state.workspace
      |> SessionState.set_file_tree(file_tree)
      |> SessionState.set_keymap_scope(:file_tree)

    state =
      %{state | frontend: frontend, workspace: workspace}
      |> SidebarWorkflow.select("file_tree")

    new_state = Commands.execute(state, :toggle_beam_observatory)

    assert SidebarWorkflow.active_id(new_state) == "observatory"
    assert SidebarWorkflow.observatory_visible?(new_state)
    refute FileTreeState.focused?(new_state.workspace.file_tree)
    assert new_state.workspace.keymap_scope == :editor
  end

  test "routes extension sidebar toolbar and row actions through Sidebar.dispatch_action", %{
    sidebar_registry: table
  } do
    test_pid = self()

    handler = fn editor_state, action, context ->
      send(test_pid, {:ext_sidebar_action, action, context})
      editor_state
    end

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "custom_outline",
               display_name: "Outline",
               visible?: true,
               focused?: true,
               action_handler: handler,
               snapshot:
                 Snapshot.new(
                   controls: [%Control{kind: :toolbar, label: "Refresh", action_id: "refresh"}],
                   rows: [
                     %{
                       id: "sym_1",
                       text: "foo/1",
                       actions: [%Control{kind: :row_action, label: "Pin", action_id: "pin"}]
                     }
                   ]
                 )
             })

    {state, offer} = table |> base_state() |> display_sidebar()

    assert GuiActionHandler.dispatch(state, {:surface_action, 7, offer, "refresh", 0}) == state
    assert_receive {:ext_sidebar_action, "refresh", %{row_id: 0}}

    assert GuiActionHandler.dispatch(state, {:surface_action, 7, offer, "pin", 1}) == state
    assert_receive {:ext_sidebar_action, "pin", %{row_id: 1, item_id: "sym_1"}}
  end

  test "host close action hides an extension sidebar without invoking a custom action handler",
       %{sidebar_registry: table} do
    test_pid = self()

    handler = fn
      editor_state, action, context when action in ["visit", "refresh"] ->
        send(test_pid, {:custom_sidebar_action, action, context})
        editor_state
    end

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "custom_close_test",
               display_name: "Custom",
               visible?: true,
               focused?: true,
               action_handler: handler,
               snapshot:
                 Snapshot.new(
                   controls: [%Control{kind: :toolbar, label: "Refresh", action_id: "refresh"}],
                   rows: [
                     %{id: "item_1", text: "One"}
                   ]
                 )
             })

    {state, offer} = table |> base_state() |> display_sidebar()

    assert GuiActionHandler.dispatch(state, {:surface_action, 7, offer, "visit", 1}) == state
    assert_receive {:custom_sidebar_action, "visit", %{row_id: 1, item_id: "item_1"}}
    assert Sidebar.get(table, "custom_close_test").visible?

    assert GuiActionHandler.dispatch(state, {:surface_action, 7, offer, "refresh", 0}) == state
    assert_receive {:custom_sidebar_action, "refresh", %{row_id: 0}}
    assert Sidebar.get(table, "custom_close_test").visible?

    closed = GuiActionHandler.dispatch(state, {:surface_action, 7, offer, "close", 0})
    refute_receive {:custom_sidebar_action, "close", _}
    refute Sidebar.get(table, "custom_close_test").visible?
    assert Sidebar.active_left(closed) == nil
  end

  test "rejects extension sidebar actions for visible sidebars that did not win active_left", %{
    sidebar_registry: table
  } do
    test_pid = self()

    handler = fn id ->
      fn editor_state, action, context ->
        send(test_pid, {:sidebar_action, id, action, context})
        editor_state
      end
    end

    snapshot =
      Snapshot.new(controls: [%Control{kind: :toolbar, label: "Refresh", action_id: "refresh"}])

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "ext_loser",
               display_name: "Loser",
               priority: 50,
               visible?: true,
               focused?: false,
               action_handler: handler.("ext_loser"),
               snapshot: snapshot
             })

    {previous, loser_offer} = table |> base_state() |> display_sidebar()

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "ext_winner",
               display_name: "Winner",
               priority: 10,
               visible?: true,
               focused?: false,
               action_handler: handler.("ext_winner"),
               snapshot: snapshot
             })

    {state, winner_offer} = display_sidebar(previous)

    assert GuiActionHandler.dispatch(state, {:surface_action, 7, loser_offer, "refresh", 0}) ==
             state

    refute_receive {:sidebar_action, "ext_loser", _, _}

    updated = GuiActionHandler.dispatch(state, {:surface_action, 7, winner_offer, "refresh", 0})
    assert %{id: "ext_winner"} = Sidebar.active_left(updated)
    assert_receive {:sidebar_action, "ext_winner", "refresh", %{row_id: 0}}
  end

  test "ignores Edit Timeline surface actions when active window is not Agent Chat", %{
    sidebar_registry: table
  } do
    alias MingaEditor.Agent.{EditTimeline, FileChange}

    state = base_state(table)

    timeline =
      EditTimeline.new()
      |> EditTimeline.record_edit(%FileChange{
        path: "lib/a.ex",
        before_content: "old",
        after_content: "new",
        tool_call_id: "1",
        tool_name: :edit_file
      })

    offer = timeline.generation
    agent_ui = %{state.workspace.agent_ui | edit_timeline: timeline}
    state = %{state | workspace: %{state.workspace | agent_ui: agent_ui}}

    # Base state's active window is a normal buffer window, not Agent Chat.
    assert GuiActionHandler.dispatch(state, {:surface_action, 5, offer, "browse_files", 0}) ==
             state

    assert GuiActionHandler.dispatch(state, {:surface_action, 5, offer, "review_file", 1}) ==
             state

    assert GuiActionHandler.dispatch(
             state,
             {:surface_action_payload, 5, offer, "navigate", 0, 0, "1"}
           ) == state
  end

  test "float popup close surface action clears a visible observatory inspection float (#2338)",
       %{
         sidebar_registry: table
       } do
    # The observatory inspection is the higher-priority float source
    # (FloatPopupBuilder checks it first), so dismissing the float clears it back
    # to nil, the same effect inspect_process(state, "") produces.
    inspection = MingaEditor.Observatory.Inspection.visible("Process <0.1.0>", ["Class: worker"])

    state = base_state(table) |> SidebarWorkflow.inspect_observatory(inspection)

    new_state =
      GuiActionHandler.dispatch(state, {:surface_action, 130, inspection.offer_id, "close", 0})

    assert new_state |> SidebarWorkflow.observatory() |> Observatory.inspection() == nil
  end

  test "float popup close surface action closes the open :float popup window (#2338)", %{
    sidebar_registry: table
  } do
    # A window carrying a :float popup rule is the second float source; dismissing
    # the float removes that window from the workspace, the same effect the popup
    # lifecycle close produces (and the keyboard quit key reaches).
    state = base_state(table)
    main_id = state.workspace.windows.active
    popup_id = state.workspace.windows.next_id

    {:ok, popup_buf} = Minga.Buffer.Process.start_link(content: "help")

    popup_window =
      %Window{
        Window.new(popup_id, popup_buf, 10, 40)
        | popup_meta: PopupActive.new(Rule.new("*Help*", display: :float), main_id)
      }

    state =
      %{
        state
        | workspace:
            MingaEditor.Session.State.set_windows(
              state.workspace,
              then(state.workspace.windows, fn windows ->
                %{
                  windows
                  | map: Map.put(windows.map, popup_id, popup_window),
                    active: popup_id,
                    next_id: popup_id + 1
                }
              end)
            )
      }

    assert Map.has_key?(state.workspace.windows.map, popup_id)

    new_state =
      GuiActionHandler.dispatch(
        state,
        {:surface_action, 130, popup_window.popup_meta.offer_id, "close", 0}
      )

    refute Map.has_key?(new_state.workspace.windows.map, popup_id)
  end

  test "float popup close surface action is a no-op when no float popup is visible (#2338)", %{
    sidebar_registry: table
  } do
    state = base_state(table)

    assert GuiActionHandler.dispatch(state, {:surface_action, 130, 1, "close", 0}) == state
  end

  test "power thermal gui action updates resource pressure and broadcasts the event", %{
    sidebar_registry: table
  } do
    registry = power_thermal_events_registry()
    start_supervised!({Events, name: registry})
    Events.subscribe(:power_thermal_state_changed, registry: registry)

    state = base_state(table)

    state = %{
      state
      | extension_surfaces:
          ExtensionSurfaces.install_events_registry(state.extension_surfaces, registry)
    }

    assert {:ok, {:power_thermal_state, true, {:unknown, 255}}} =
             ProtocolGUI.decode_gui_action(0x47, <<1, 255>>)

    new_state = GuiActionHandler.dispatch(state, {:power_thermal_state, true, {:unknown, 255}})

    assert new_state.frontend.resource_pressure ==
             ResourcePressure.update(ResourcePressure.new(), true, {:unknown, 255})

    assert_receive {:minga_event, :power_thermal_state_changed,
                    %Events.PowerThermalStateEvent{
                      low_power?: true,
                      thermal_state: {:unknown, 255}
                    }}
  end

  describe "agent chat pin intents (#2654)" do
    alias MingaEditor.Agent.UIState

    test "chat_scrolled_away_from_bottom unpins without moving the offset", %{
      sidebar_registry: table
    } do
      # Seed a pinned scroll that sits at a concrete offset so the test can prove
      # the offset a round-trip frontend relies on is left untouched.
      seeded =
        base_state(table)
        |> then(fn state ->
          MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
            state,
            (fn ui ->
               %{
                 ui
                 | panel: %{
                     ui.panel
                     | scroll: Minga.Editing.set_pinned(Minga.Editing.Scroll.new(5), true)
                   }
               }
             end).(state.workspace.agent_ui)
          )
        end)

      assert seeded.workspace.agent_ui.panel.scroll.pinned == true

      scrolled = GuiActionHandler.dispatch(seeded, :chat_scrolled_away_from_bottom)
      scroll = scrolled.workspace.agent_ui.panel.scroll

      assert scroll.pinned == false
      assert scroll.offset == 5
    end

    test "chat_returned_to_bottom re-pins without moving the offset", %{
      sidebar_registry: table
    } do
      seeded =
        base_state(table)
        |> then(fn state ->
          MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
            state,
            (fn ui -> %{ui | panel: %{ui.panel | scroll: Minga.Editing.Scroll.new(9)}} end).(
              state.workspace.agent_ui
            )
          )
        end)

      assert seeded.workspace.agent_ui.panel.scroll.pinned == false

      returned = GuiActionHandler.dispatch(seeded, :chat_returned_to_bottom)
      scroll = returned.workspace.agent_ui.panel.scroll

      assert scroll.pinned == true
      assert scroll.offset == 9
    end

    test "UIState.set_pinned toggles the pin flag without touching the offset" do
      state = UIState.new()
      unpinned = %{state | panel: %{state.panel | scroll: Minga.Editing.Scroll.new(3)}}

      assert UIState.set_pinned(unpinned, true).panel.scroll == %{
               unpinned.panel.scroll
               | pinned: true
             }

      assert UIState.set_pinned(unpinned, true).panel.scroll.offset == 3
    end

    test "chat_visible_anchor sets and clears viewport_anchor for matching epoch and ignores stale epochs",
         %{sidebar_registry: table} do
      seeded =
        base_state(table)
        |> then(fn state ->
          MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
            state,
            %{
              state.workspace.agent_ui
              | panel: %{
                  state.workspace.agent_ui.panel
                  | scroll: Minga.Editing.set_pinned(Minga.Editing.Scroll.new(5), true)
                }
            }
          )
        end)

      stale = GuiActionHandler.dispatch(seeded, {:chat_visible_anchor, 999, 42, 3})
      assert stale.workspace.agent_ui.panel.viewport_anchor == nil
      assert stale.workspace.agent_ui.panel.scroll.pinned == true
      assert stale.workspace.agent_ui.panel.scroll.offset == 5

      anchored = GuiActionHandler.dispatch(seeded, {:chat_visible_anchor, 0, 42, 3})
      assert anchored.workspace.agent_ui.panel.viewport_anchor == {42, 3}
      assert anchored.workspace.agent_ui.panel.scroll.pinned == false
      assert anchored.workspace.agent_ui.panel.scroll.offset == 5

      cleared = GuiActionHandler.dispatch(anchored, {:chat_visible_anchor, 0, 0, -1})
      assert cleared.workspace.agent_ui.panel.viewport_anchor == nil
    end
  end

  @tag :tmp_dir
  test "named tree operations leave the unrelated selected row untouched", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    for intent <- [:rename, :delete, :duplicate, :new_file, :new_folder] do
      directory = Path.join(root, Atom.to_string(intent))
      File.mkdir_p!(directory)
      {state, target} = targeted_tree_state(table, directory)
      state = if intent == :duplicate, do: CopyFixture.install_scheduler(state), else: state
      generation = FileTreeState.presentation_generation(state.workspace.file_tree)
      selected = ProjectFileTree.selected_entry(FileTreeState.tree(state.workspace.file_tree))

      result =
        GuiActionHandler.dispatch(
          state,
          %MingaEditor.Target{
            surface: :file_tree,
            intent: intent,
            generation: generation,
            item_id: target.path
          }
        )

      result = if intent == :duplicate, do: CopyFixture.complete_copy(result), else: result

      assert ProjectFileTree.selected_entry(FileTreeState.tree(result.workspace.file_tree)).path ==
               selected.path

      assert result.workspace.buffers.active == state.workspace.buffers.active

      assert Minga.Buffer.content(result.workspace.buffers.active) ==
               Minga.Buffer.content(state.workspace.buffers.active)

      case intent do
        :rename ->
          assert FileTreeState.editing(result.workspace.file_tree).source_path == target.path

          assert %{surface: :inline_edit, responder: :inline_edit, generation: token} =
                   FocusOwner.derive(result)

          assert token == FileTreeState.editing(result.workspace.file_tree).token

        :delete ->
          assert result.workspace.editing.mode == :delete_confirm
          assert result.workspace.editing.mode_state.path == target.path

        :duplicate ->
          assert File.read!(Path.join(directory, "target copy/inside.txt")) == "target"
          assert File.read!(Path.join(target.path, "inside.txt")) == "target"

        creation when creation in [:new_file, :new_folder] ->
          editing = FileTreeState.editing(result.workspace.file_tree)
          assert editing.parent_path == target.path
          assert editing.type == creation

          assert %{surface: :inline_edit, responder: :inline_edit, generation: token} =
                   FocusOwner.derive(result)

          assert token == editing.token
      end
    end
  end

  @tag :tmp_dir
  test "header creation admits root independently of the selected nested parent", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    {state, target} = targeted_tree_state(table, root)
    tree = FileTreeState.tree(state.workspace.file_tree)
    {:ok, tree} = ProjectFileTree.select_path(tree, target.path)
    file_tree = FileTreeState.set_tree(state.workspace.file_tree, tree)

    state = %{
      state
      | workspace: SessionState.set_file_tree(state.workspace, FileTreeState.unfocus(file_tree))
    }

    assert %{surface: :editor} = FocusOwner.derive(state)
    generation = FileTreeState.presentation_generation(file_tree)

    for intent <- [:new_file, :new_folder] do
      result =
        GuiActionHandler.dispatch(
          state,
          %MingaEditor.Target{
            surface: :file_tree,
            intent: intent,
            generation: generation,
            item_id: ""
          }
        )

      editing = FileTreeState.editing(result.workspace.file_tree)
      assert editing.parent_path == root

      assert %{surface: :inline_edit, responder: :inline_edit, generation: token} =
               FocusOwner.derive(result)

      assert token == editing.token
      assert result.workspace.buffers.active == state.workspace.buffers.active

      assert ProjectFileTree.selected_entry(FileTreeState.tree(result.workspace.file_tree)).path ==
               target.path

      if intent == :new_folder do
        confirmed =
          GuiActionHandler.dispatch(result, {:file_tree_edit_confirm, editing.token, "at-root"})

        assert File.dir?(Path.join(root, "at-root"))
        refute File.exists?(Path.join(target.path, "at-root"))
        assert %{surface: :file_tree} = FocusOwner.derive(confirmed)
        refute FileTreeState.editing(confirmed.workspace.file_tree)

        assert ProjectFileTree.selected_entry(FileTreeState.tree(confirmed.workspace.file_tree)).path ==
                 target.path
      else
        cancelled = GuiActionHandler.dispatch(result, :file_tree_edit_cancel)
        assert %{surface: :file_tree} = FocusOwner.derive(cancelled)
        refute FileTreeState.editing(cancelled.workspace.file_tree)
        assert cancelled.workspace.buffers.active == state.workspace.buffers.active
      end
    end
  end

  @tag :tmp_dir
  test "identical failed native creates publish a new result under the same edit token", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    {state, _target} = targeted_tree_state(table, root)
    generation = FileTreeState.presentation_generation(state.workspace.file_tree)

    state =
      GuiActionHandler.dispatch(state, %MingaEditor.Target{
        surface: :file_tree,
        intent: :new_file,
        generation: generation,
        item_id: ""
      })

    token = FileTreeState.editing(state.workspace.file_tree).token
    text = "active.txt/child.txt"
    attempt = {:file_tree_edit_confirm, token, text}

    state = GuiActionHandler.dispatch(state, attempt)
    first_generation = FileTreeState.presentation_generation(state.workspace.file_tree)
    assert first_generation != generation
    assert %{token: ^token, text: ^text} = FileTreeState.editing(state.workspace.file_tree)

    state = GuiActionHandler.dispatch(state, attempt)
    second_generation = FileTreeState.presentation_generation(state.workspace.file_tree)
    assert second_generation != first_generation
    assert %{token: ^token, text: ^text} = FileTreeState.editing(state.workspace.file_tree)
    assert %{surface: :inline_edit, generation: ^token} = FocusOwner.derive(state)
    assert File.read!(Path.join(root, "active.txt")) == "active"
    refute File.exists?(Path.join(root, text))

    stale = GuiActionHandler.dispatch(state, {:file_tree_edit_confirm, token + 1, "wrong.txt"})
    assert FileTreeState.presentation_generation(stale.workspace.file_tree) == second_generation
    assert %{token: ^token, text: ^text} = FileTreeState.editing(stale.workspace.file_tree)
    refute File.exists?(Path.join(root, "wrong.txt"))

    cancelled = GuiActionHandler.dispatch(state, :file_tree_edit_cancel)
    assert %{surface: :file_tree} = FocusOwner.derive(cancelled)
    refute FileTreeState.editing(cancelled.workspace.file_tree)
  end

  test "completion acceptance uses the named candidate instead of the highlighted candidate", %{
    sidebar_registry: table
  } do
    active = CompletionItem.from_fields(:test, %{label: "active"})
    target = CompletionItem.from_fields(:test, %{label: "target"})
    completion = Completion.new([active, target], {0, 0})
    state = base_state(table)
    payload = completion_payload(state, completion)

    state =
      %{state | workspace: SessionState.transition_mode(state.workspace, :insert)}
      |> ModalWorkflow.open({:completion, payload})

    result =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :completion,
          intent: :accept,
          generation: CompletionPayload.presentation_generation(payload),
          item_id: CompletionItem.wire_id(target)
        }
      )

    assert Minga.Buffer.content(result.workspace.buffers.active) =~ "target"
    refute Minga.Buffer.content(result.workspace.buffers.active) =~ "active"
    assert ModalWorkflow.completion(result) == nil
  end

  test "clicking a candidate scrolled out of the current offer does not edit the buffer", %{
    sidebar_registry: table
  } do
    items = for i <- 10..21, do: CompletionItem.from_fields(:test, %{label: "candidate_#{i}"})
    completion = Completion.new(items, {0, 0})
    state = base_state(table)
    payload = completion_payload(state, completion)
    {[first | _], _offset} = Completion.visible_items(completion)

    state =
      %{state | workspace: SessionState.transition_mode(state.workspace, :insert)}
      |> ModalWorkflow.open({:completion, payload})
      |> ModalWorkflow.update_completion(&Completion.move_up/1)

    {visible, _offset} = state |> ModalWorkflow.completion() |> Completion.visible_items()
    refute first in visible
    original_text = Minga.Buffer.content(state.workspace.buffers.active)

    result =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :completion,
          intent: :accept,
          generation: CompletionPayload.presentation_generation(payload),
          item_id: CompletionItem.wire_id(first)
        }
      )

    assert Minga.Buffer.content(result.workspace.buffers.active) == original_text
    assert ModalWorkflow.completion(result) == ModalWorkflow.completion(state)
  end

  defp completion_payload(state, completion) do
    ModalWorkflow.new_completion_payload(1,
      buffer: state.workspace.buffers.active,
      completion: completion
    )
  end

  test "command completion accepts a named nonselected label and invalidates the old offer", %{
    sidebar_registry: table
  } do
    state = command_target_state(base_state(table))
    payload = ModalWorkflow.command_completion(state)
    target = Enum.at(payload.candidates, 1)
    assert target

    result =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :command_completion,
          intent: :accept,
          generation: payload.generation,
          item_id: target.label
        }
      )

    assert result.workspace.editing.mode_state.input == target.label

    assert Minga.Buffer.content(result.workspace.buffers.active) ==
             Minga.Buffer.content(state.workspace.buffers.active)

    assert ModalWorkflow.command_completion(result).generation != payload.generation
  end

  @tag :tmp_dir
  test "timeline navigation opens the named path, independently of the active buffer", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    state = base_state(table)
    path = Path.join(root, "named.ex")
    File.write!(path, "named document")

    timeline =
      MingaEditor.Agent.EditTimeline.record_edit(
        MingaEditor.Agent.EditTimeline.new(),
        %FileChange{
          path: path,
          before_content: "before",
          after_content: "after",
          tool_call_id: "tool",
          tool_name: "edit"
        }
      )

    [entry] = MingaEditor.Agent.EditTimeline.entries_for(timeline, path)
    ui = MingaEditor.Agent.UIState.replace_edit_timeline(state.workspace.agent_ui, timeline)
    state = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)
    original = Minga.Buffer.content(state.workspace.buffers.active)

    result =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :timeline,
          intent: :navigate,
          generation: timeline.generation,
          item_id: MingaEditor.Agent.EditTimeline.entry_id(path, entry)
        }
      )

    assert Minga.Buffer.file_path(result.workspace.buffers.active) == path

    assert MingaEditor.Agent.EditTimeline.viewing_index(
             result.workspace.agent_ui.edit_timeline,
             path
           ) == entry.index

    assert Minga.Buffer.content(state.workspace.buffers.active) == original
    assert File.read!(path) == "named document"
  end

  @tag :tmp_dir
  test "every surface rejects stale or missing identities with reason, no semantic changes, and render reset",
       %{sidebar_registry: table, tmp_dir: root} do
    state = base_state(table)
    {trees, target} = targeted_tree_state(table, root)
    tree_generation = FileTreeState.presentation_generation(trees.workspace.file_tree)
    item = CompletionItem.from_fields(:test, %{label: "candidate"})
    completion = Completion.new([item], {0, 0})
    payload = completion_payload(state, completion)

    completions =
      %{state | workspace: SessionState.transition_mode(state.workspace, :insert)}
      |> ModalWorkflow.open({:completion, payload})

    commands = command_target_state(state)
    command_payload = ModalWorkflow.command_completion(commands)

    picker_state =
      %MingaEditor.State.Picker{
        picker:
          MingaEditor.UI.Picker.new([%MingaEditor.UI.Picker.Item{id: :named, label: "Named"}])
      }
      |> MingaEditor.State.Picker.begin_query_session()

    pickers =
      ModalWorkflow.open(
        state,
        {:picker, MingaEditor.State.ModalOverlay.Picker.new(picker_state)}
      )

    [{picker_id, _, _}] = picker_state.activation_offer.items

    timeline =
      MingaEditor.Agent.EditTimeline.record_edit(
        MingaEditor.Agent.EditTimeline.new(),
        %FileChange{
          path: target.path,
          before_content: "old",
          after_content: "new",
          tool_call_id: "tool",
          tool_name: "edit"
        }
      )

    [entry] = MingaEditor.Agent.EditTimeline.entries_for(timeline, target.path)

    timelines =
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        state,
        MingaEditor.Agent.UIState.replace_edit_timeline(state.workspace.agent_ui, timeline)
      )

    window = state.workspace.windows.map[1]

    drop =
      MingaEditor.FileTree.DropIntent.new(
        source_paths: [],
        target_index: 999,
        target_id: target.path,
        target_path_hash: :erlang.phash2(Path.expand(target.path), 0xFFFFFFFF),
        target_path: target.path,
        target_dir?: true,
        modifiers: 0,
        generation: tree_generation + 1
      )

    cases = [
      {state, {:focus_window, 1, window.accessibility_generation + 1}, :window,
       :stale_generation},
      {state, {:scroll_to_line, 1, window.accessibility_generation + 1, 2}, :window,
       :stale_generation},
      {state, {:fold_toggle_at_line, 1, window.accessibility_generation + 1, 0}, :window,
       :stale_generation},
      {completions,
       %MingaEditor.Target{
         surface: :completion,
         intent: :accept,
         generation: CompletionPayload.presentation_generation(payload) + 1,
         item_id: CompletionItem.wire_id(item)
       }, :completion, :stale_generation},
      {pickers,
       %MingaEditor.Target{
         surface: :picker,
         intent: :activate_item,
         generation: picker_state.activation_offer.generation + 1,
         item_id: <<picker_id::32>>
       }, :picker, :stale_generation},
      {trees,
       %MingaEditor.Target{
         surface: :file_tree,
         intent: :delete,
         generation: tree_generation + 1,
         item_id: target.path
       }, :file_tree, :stale_generation},
      {trees, {:file_tree_drop, drop}, :file_tree, :stale_generation},
      {commands,
       %MingaEditor.Target{
         surface: :command_completion,
         intent: :accept,
         generation: command_payload.generation + 1,
         item_id: hd(command_payload.candidates).label
       }, :command_completion, :stale_generation},
      {timelines,
       %MingaEditor.Target{
         surface: :timeline,
         intent: :navigate,
         generation: timeline.generation + 1,
         item_id: MingaEditor.Agent.EditTimeline.entry_id(target.path, entry)
       }, :timeline, :stale_generation},
      {trees,
       %MingaEditor.Target{
         surface: :file_tree,
         intent: :delete,
         generation: tree_generation,
         item_id: ""
       }, :file_tree, :target_mismatch}
    ]

    for {snapshot, action, surface, reason} <- cases do
      log =
        capture_log(fn ->
          result = GuiActionHandler.dispatch(snapshot, action)
          assert Map.delete(result, :render) == Map.delete(snapshot, :render)
          assert result.render.render_correlation.keyframe_pending?

          assert Minga.Buffer.content(result.workspace.buffers.active) ==
                   Minga.Buffer.content(snapshot.workspace.buffers.active)
        end)

      assert log =~ "surface=#{surface}"
      assert log =~ "generation="
      assert log =~ "id="
      assert log =~ "reason=#{reason}"
    end
  end

  @tag :tmp_dir
  test "nonactive window scroll modifies only the named window and retains focus", %{
    sidebar_registry: table,
    tmp_dir: _root
  } do
    state = base_state(table)
    target = Window.new(2, state.workspace.buffers.active, 24, 80)
    windows = %{state.workspace.windows | map: Map.put(state.workspace.windows.map, 2, target)}
    state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}

    result =
      GuiActionHandler.dispatch(
        state,
        {:scroll_to_line, target.id, target.accessibility_generation, 2}
      )

    assert result.workspace.windows.active == state.workspace.windows.active
    assert result.workspace.windows.map[1] == state.workspace.windows.map[1]
    assert result.workspace.windows.map[2].viewport.top == 2
  end

  defp command_target_state(state) do
    workspace =
      SessionState.transition_mode(state.workspace, :command, Minga.Mode.CommandState.new("e"))

    %{state | workspace: workspace} |> MingaEditor.KeyDispatch.refresh_command_completion()
  end

  defp targeted_tree_state(table, root) do
    target_path = Path.join(root, "target")
    File.mkdir_p!(target_path)
    File.write!(Path.join(target_path, "inside.txt"), "target")
    File.write!(Path.join(root, "active.txt"), "active")

    active = %{
      path: Path.join(root, "active.txt"),
      name: "active.txt",
      dir?: false,
      depth: 0,
      last_child?: false,
      guides: []
    }

    target = %{
      path: target_path,
      name: "target",
      dir?: true,
      identity: Minga.Core.FileIdentity.from_stat(File.lstat!(target_path, time: :posix)),
      depth: 0,
      last_child?: true,
      guides: []
    }

    tree =
      root
      |> ProjectFileTree.new()
      |> ProjectFileTree.expand_path(target_path)
      |> ProjectFileTree.put_entries([active, target])

    file_tree = FileTreeState.open(%FileTreeState{}, tree, nil)
    state = base_state(table)
    {%{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}, target}
  end

  @tag :tmp_dir
  test "named primary and split opens navigate to the resolved file", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    for intent <- [:primary, :open_in_split] do
      state = base_state(table)
      first_path = Path.join(root, "#{intent}-active.txt")
      target_path = Path.join(root, "#{intent}-named.txt")
      File.write!(first_path, "active")
      File.write!(target_path, "named")

      entries = [
        %{
          path: first_path,
          name: Path.basename(first_path),
          dir?: false,
          depth: 0,
          last_child?: false,
          guides: []
        },
        %{
          path: target_path,
          name: Path.basename(target_path),
          dir?: false,
          depth: 0,
          last_child?: true,
          guides: []
        }
      ]

      tree = ProjectFileTree.new(root) |> ProjectFileTree.put_entries(entries)
      file_tree = FileTreeState.open(%FileTreeState{}, tree, nil)
      state = %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}

      result =
        GuiActionHandler.dispatch(
          state,
          %MingaEditor.Target{
            surface: :file_tree,
            intent: intent,
            generation: file_tree.presentation_generation,
            item_id: target_path
          }
        )

      assert Minga.Buffer.file_path(result.workspace.buffers.active) == target_path
      assert Minga.Buffer.content(result.workspace.buffers.active) == "named"

      assert Minga.Buffer.content(state.workspace.buffers.active) ==
               "line one\nline two\nline three"

      assert FileTreeState.tree(result.workspace.file_tree).cursor ==
               if(intent == :primary, do: 1, else: 0)

      if intent == :open_in_split, do: assert(map_size(result.workspace.windows.map) == 2)
    end
  end

  test "nonactive gutter folding changes the named pane without changing focus", %{
    sidebar_registry: table
  } do
    state = base_state(table)

    target =
      Window.new(2, state.workspace.buffers.active, 24, 80)
      |> Window.set_extension_fold_ranges([Minga.Editing.Fold.Range.new!(0, 2)], [])

    windows = %{state.workspace.windows | map: Map.put(state.workspace.windows.map, 2, target)}
    state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}

    result =
      GuiActionHandler.dispatch(
        state,
        {:fold_toggle_at_line, 2, target.accessibility_generation, 0}
      )

    assert result.workspace.windows.active == 1
    assert result.workspace.windows.map[1] == state.workspace.windows.map[1]
    assert MingaEditor.FoldMap.fold_at(result.workspace.windows.map[2].fold_map, 0) != :none
    assert result.workspace.buffers.active == state.workspace.buffers.active
  end

  @tag :tmp_dir
  test "drop uses its named destination even when the frontend index names another row", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    project_root = Path.join(root, "project")
    {state, target} = targeted_tree_state(table, project_root)
    state = CopyFixture.install_scheduler(state)
    source_root = Path.join(root, "external")
    File.mkdir_p!(source_root)
    source = Path.join(source_root, "copy.txt")
    File.write!(source, "external")
    generation = FileTreeState.presentation_generation(state.workspace.file_tree)

    intent =
      MingaEditor.FileTree.DropIntent.new(
        source_paths: [source],
        target_index: 0,
        target_id: target.path,
        target_path_hash: :erlang.phash2(Path.expand(target.path), 0xFFFFFFFF),
        target_path: target.path,
        target_dir?: true,
        modifiers: 0,
        generation: generation
      )

    result =
      state
      |> GuiActionHandler.dispatch({:file_tree_drop, intent})
      |> CopyFixture.complete_copy()

    assert File.read!(Path.join(target.path, "copy.txt")) == "external"
    assert FileTreeState.tree(result.workspace.file_tree).cursor == 0
    assert result.workspace.buffers.active == state.workspace.buffers.active
    refute File.exists?(Path.join(project_root, "copy.txt"))
  end

  defp base_state(sidebar_registry, opts \\ []) do
    TestHelpers.base_state(Keyword.put(opts, :sidebar_registry, sidebar_registry))
  end

  defp display_sidebar(state) do
    {:ok, host} = Publication.host(Sidebar.table_for(state))

    state =
      View.capture(%{
        state
        | extension_surfaces: %{state.extension_surfaces | panel_publication: host}
      })

    {%{offer: offer}, target} = View.frame(state)
    {PanelOffers.frame_applied(state, PanelOffers.frame_binding(state, target)), offer}
  end

  defp captured_panel(sidebar_registry, host) do
    state =
      base_state(sidebar_registry, panel_publication: host)
      |> PanelOffers.capture()

    [%{offer: offer}] =
      state
      |> MingaEditor.Frontend.Emit.Context.from_editor_state()
      |> MingaEditor.RenderModel.UI.PopoverCardBuilder.build()
      |> Enum.filter(&(&1.surface_id == :extension_panel))

    binding = PanelOffers.frame_binding(state)
    {PanelOffers.frame_applied(state, binding), offer}
  end

  defp cua_state(sidebar_registry) do
    state = base_state(sidebar_registry, backend: :gui)
    %{state | interaction: MingaEditor.State.Interaction.new(editing_model: :cua)}
  end

  defp clear_window_reset_pending(state), do: state

  defp renderer_probe(owner) do
    receive do
      {:"$gen_cast", {:recover, :keyframe, submission, _seq, _pushed_at}} ->
        {intent, _, _} = MingaEditor.Renderer.Submission.materialize(submission, %{}, %{})
        send(owner, {:renderer_reset, intent})
        renderer_probe(owner)
    end
  end

  defp power_thermal_events_registry do
    :"power_thermal_events_#{System.unique_integer([:positive])}"
  end

  test "pane_row_fit updates window row_fit when generation matches and ignores stale reports", %{
    sidebar_registry: table
  } do
    capabilities = %Capabilities{frontend_type: :native_gui, semantic_ui: true}
    state = base_state(table, backend: :gui, capabilities: capabilities)
    state = MingaEditor.RenderPipeline.compute_layout(state)
    win_id = state.workspace.windows.active
    win = Map.fetch!(state.workspace.windows.map, win_id)

    stale =
      GuiActionHandler.dispatch(
        state,
        {:pane_row_fit, win_id, win.accessibility_generation + 1, 18}
      )

    assert stale.workspace == state.workspace
    assert Map.fetch!(stale.workspace.windows.map, win_id).row_fit == nil

    handled =
      GuiActionHandler.dispatch(
        state,
        {:pane_row_fit, win_id, win.accessibility_generation, 18}
      )

    updated = Map.fetch!(handled.workspace.windows.map, win_id)
    assert {_cols, _rows, false, 18} = updated.row_fit
    assert updated.viewport.rows == 18
  end

  describe "popover card surface_action dispatch (129..131)" do
    test "signature help (129) closes only when the offered ID matches", %{
      sidebar_registry: table
    } do
      sh =
        MingaEditor.SignatureHelp.from_response(
          %{"signatures" => [%{"label" => "foo(x)", "parameters" => [%{"label" => "x"}]}]},
          2,
          4
        )

      state =
        table
        |> base_state()
        |> MingaEditor.Shell.Traditional.SignatureHelpWorkflow.show(sh)

      stale =
        GuiActionHandler.dispatch(state, {:surface_action, 129, sh.offer_id + 1, "close", 0})

      assert Runtime.state(stale.shell_runtime).signature_help == sh

      closed = GuiActionHandler.dispatch(state, {:surface_action, 129, sh.offer_id, "close", 0})
      assert Runtime.state(closed.shell_runtime).signature_help == nil
    end

    test "float popup (130) closes observatory inspection only when the offer matches", %{
      sidebar_registry: table
    } do
      inspection = MingaEditor.Observatory.Inspection.visible("Process", ["line 1"])

      state =
        table
        |> base_state()
        |> SidebarWorkflow.inspect_observatory(inspection)

      stale =
        GuiActionHandler.dispatch(
          state,
          {:surface_action, 130, inspection.offer_id + 1, "close", 0}
        )

      assert SidebarWorkflow.observatory(stale)
             |> MingaEditor.Shell.Traditional.Observatory.inspection() ==
               inspection

      closed =
        GuiActionHandler.dispatch(state, {:surface_action, 130, inspection.offer_id, "close", 0})

      assert SidebarWorkflow.observatory(closed)
             |> MingaEditor.Shell.Traditional.Observatory.inspection() ==
               nil
    end

    test "extension panel (131) accepts only the exact offered row and input form", %{
      sidebar_registry: table,
      semantic_registry: semantic_table
    } do
      :ok =
        SemanticUIRegistry.register(semantic_table, {:bundle, :gui_action_popover}, %{
          id: "gui-action-popover",
          surface: :dashboard_section,
          payload: [%Text{text: "Popover panel action test"}],
          actions: [
            %{
              id: "choose_register",
              label: "Choose register",
              editor_action: {:select_register, "p"}
            },
            %{
              id: "payload_register",
              label: "Choose register",
              editor_action: {:select_register, "q"},
              native_input: {:payload, 3, 6, ""}
            }
          ]
        })

      {state, offer} = captured_panel(table, semantic_table)

      for input <- [
            {:surface_action, 131, offer, "choose_register", 1},
            {:surface_action_payload, 131, offer, "choose_register", 0, 0, ""},
            {:surface_action_payload, 131, offer, "choose_register", 0, 1, ""},
            {:surface_action_payload, 131, offer, "choose_register", 0, 0, "unexpected"}
          ] do
        assert GuiActionHandler.dispatch(state, input) == state
      end

      stale =
        GuiActionHandler.dispatch(state, {:surface_action, 131, offer + 1, "choose_register", 0})

      assert Editing.active_register(stale) != "p"

      handled =
        GuiActionHandler.dispatch(
          state,
          {:surface_action, 131, offer, "choose_register", 0}
        )

      assert Editing.active_register(handled) == "p"

      payload = {:surface_action_payload, 131, offer, "payload_register", 3, 6, ""}
      assert Editing.active_register(GuiActionHandler.dispatch(state, payload)) == "q"

      modal = ModalWorkflow.open(state, {:new_project, NewProjectPayload.new()})
      assert_ignored_actions(modal, [payload])
    end
  end
end

defmodule MingaEditor.Handlers.GuiActionHandlerPublicTargetTest do
  use ExUnit.Case, async: true
  use Minga.Test.EditorCase

  test "typing between render and command acceptance rejects the old identity without replacing input" do
    ctx = start_editor("unchanged")
    send_keys_sync(ctx, ":e")
    offered = MingaEditor.MinibufferData.from_state(editor_state(ctx))
    candidate = hd(offered.candidates)
    send_keys_sync(ctx, "d")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send_gui_action(
          ctx,
          %MingaEditor.Target{
            surface: :command_completion,
            intent: :accept,
            generation: offered.generation,
            item_id: candidate.label
          }
        )
      end)

    assert minibuffer(ctx) == ":ed"
    assert buffer_content(ctx) == "unchanged"
    assert log =~ "surface=command_completion"
    assert log =~ "reason=stale_generation"
  end

  test "picker activates the named unhighlighted buffer through the editor" do
    root = Minga.Test.TempDir.create!()
    first_path = Path.join(root, "first.txt")
    target_path = Path.join(root, "named.txt")
    File.write!(first_path, "first buffer")
    File.write!(target_path, "named buffer")
    ctx = start_editor("first buffer", file_path: first_path, rendering: :disabled)
    assert :ok = MingaEditor.open_file(ctx.editor, target_path)
    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "buffer_list"}}})
    await_picker_fetch(ctx)

    if MingaEditor.UI.Picker.selected_item(picker_state(ctx)).label == "named.txt" do
      send_keys_sync(ctx, "<C-j>")
    end

    payload = modal_picker!(ctx)
    offer = payload.picker_ui.activation_offer

    {id, index, _item} =
      Enum.find(offer.items, fn {_id, _index, item} -> item.label == "named.txt" end)

    refute index == payload.picker_ui.picker.selected

    send(
      ctx.editor,
      {:minga_input,
       {:gui_action,
        %MingaEditor.Target{
          surface: :picker,
          intent: :activate_item,
          generation: offer.generation,
          item_id: <<id::32>>
        }}}
    )

    assert active_content(ctx) == "named buffer"
    assert buffer_content(ctx) == "first buffer"
    refute picker_open?(ctx)
  end
end
