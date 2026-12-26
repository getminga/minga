defmodule MingaEditor.FocusOwnerTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Editing.Completion
  alias Minga.Keymap.Scope
  alias Minga.Project.FileTree
  alias Minga.Project.FileTree.BufferSync
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.InlineAsk
  alias MingaEditor.Commands.InlineEdit
  alias MingaEditor.CompletionTrigger
  alias MingaEditor.FileWatcherHelpers
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input
  alias MingaEditor.Input.Router
  alias MingaEditor.PickerUI
  alias MingaEditor.PromptUI
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.WhichKeyWorkflow
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.QuitPrompt
  alias MingaEditor.State.Search
  alias MingaEditor.UI.Picker.CommandSource
  alias MingaEditor.UI.Prompt.ProjectAdd

  @modal_rows %{
    none: {:editor_view, :scope},
    conflict: {:editor_view, :conflict},
    prompt: {:editor_view, :prompt},
    picker: {:picker_query, :picker},
    completion: {:editor_view, :completion},
    command_completion: {:editor_view, :command_completion},
    new_project: {:editor_view, :prompt},
    onboarding: {:editor_view, :prompt}
  }
  @scope_rows %{
    editor: :editor,
    file_tree: :file_tree,
    agent: :agent,
    subagent_peek: :agent,
    queue: :queue,
    git_status: :git_status,
    task_review: :editor,
    result_list: :editor
  }

  # Every current modal has a producing workflow below. A future tag with no
  # public producing path must be recorded here with its missing path, not
  # manufactured with a raw modal/state update.
  @unreachable_tags %{}

  @handler_surfaces %{
    Input.ConflictPrompt => :conflict,
    Input.InlineEdit => :inline_edit,
    Input.InlineAsk => :inline_ask,
    Input.Prompt => :prompt,
    Input.NewProjectModal => :prompt,
    Input.Onboarding => :prompt,
    Input.Picker => :picker,
    Input.Completion => :completion,
    Input.FileTreeHandler => :file_tree,
    Input.Scoped => :scoped,
    Input.AgentPanel => :agent,
    Input.AgentNav => :agent,
    Input.SubagentPeek => :agent,
    Input.Queue => :queue,
    Input.ModeFSM => :editor,
    Input.CUA.Dispatch => :editor,
    Input.GitStatus => :git_status,
    Input.TaskReview => :editor
  }

  @tag :tmp_dir
  test "every real modal tag crossed with every registered scope agrees with dispatch", %{
    tmp_dir: root
  } do
    tags = [:none | ModalOverlay.variants()]
    scopes = Scope.surface_scopes()

    for tag <- tags do
      assert Map.has_key?(@modal_rows, tag) or Map.has_key?(@unreachable_tags, tag),
             "missing focus agreement row for modal #{inspect(tag)}"
    end

    for scope <- scopes do
      assert Map.has_key?(@scope_rows, scope),
             "missing focus agreement row for registered scope #{inspect(scope)}"
    end

    for tag <- tags, not Map.has_key?(@unreachable_tags, tag) do
      path = Path.join(root, "#{tag}.txt")
      File.write!(path, "original\nsecond")
      ctx = start_editor("original\nsecond", file_path: path, project_root: root)
      modal_state = activate_modal(ctx, tag, path)
      assert ModalOverlay.tag(modal_state.shell_runtime.state.modal) == tag

      # Scope only changes what gets to claim the key. Inspect every scope against the same workflow-produced modal.
      {responder, expected_surface} = Map.fetch!(@modal_rows, tag)
      probe = probe_key(tag)

      for scope <- scopes do
        state = activate_scope(modal_state, scope, root)
        surface = resolve_surface(expected_surface, scope)
        assert_owner_agrees(state, responder, surface, probe, {tag, scope})
      end
    end
  end

  @tag :tmp_dir
  test "ordinary prompts own the keyboard above inline edit and ask in every scope", %{
    tmp_dir: root
  } do
    for variant <- [:inline_edit, :inline_ask] do
      path = Path.join(root, "#{variant}.txt")
      File.write!(path, "original\nsecond")
      ctx = start_editor("original\nsecond", file_path: path, project_root: root)
      prompted = ctx |> activate_inline(variant) |> PromptUI.open(ProjectAdd)

      for scope <- Scope.surface_scopes() do
        state = activate_scope(prompted, scope, root)
        assert_owner_agrees(state, :editor_view, :prompt, 27, {variant, scope})
      end
    end
  end

  @tag :tmp_dir
  test "conflict precedes inline edit, which precedes inline ask", %{tmp_dir: root} do
    path = Path.join(root, "precedence.txt")
    File.write!(path, "original\nsecond")
    ctx = start_editor("original\nsecond", file_path: path, project_root: root)
    state = ctx |> activate_inline(:inline_edit) |> InlineAsk.open()
    assert_owner_agrees(state, :inline_edit, :inline_edit, 27, :edit_before_ask)

    BufferProcess.insert_text(ctx.buffer, "local")
    File.write!(path, "external change that is longer than original")
    state = FileWatcherHelpers.handle_file_change(state, path)
    assert ModalOverlay.tag(state.shell_runtime.state.modal) == :conflict
    assert_owner_agrees(state, :editor_view, :conflict, 27, :conflict_before_inline)
  end

  @tag :tmp_dir
  test "active native search owns its field in every scope and yields to a modal", %{
    tmp_dir: root
  } do
    ctx = start_editor("search me", project_root: root)
    state = editor_state(ctx)
    search = Search.focus_gui_search(state.workspace.search, false)
    searching = %{state | workspace: SessionState.set_search(state.workspace, search)}

    for scope <- Scope.surface_scopes() do
      state = activate_scope(searching, scope, root)

      # Search-field keys never reach Input.Router; only the ownership half of
      # agreement applies to this row. Native query edits use gui_action instead.
      assert %{responder: :search_query, surface: :search, generation: 0} =
               FocusOwner.derive(state)

      state = PromptUI.open(state, ProjectAdd)
      assert_owner_agrees(state, :editor_view, :prompt, 27, {:prompt_before_search, scope})
    end
  end

  test "prompt activation owns its source generation" do
    ctx = start_editor("hello")
    state = PromptUI.open(editor_state(ctx), ProjectAdd)
    {:prompt, %{prompt_ui: prompt}} = state.shell_runtime.state.modal

    assert FocusOwner.derive(state).generation == prompt.generation
    assert prompt.generation > 0

    reopened = state |> ModalWorkflow.dismiss() |> PromptUI.open(ProjectAdd)
    assert FocusOwner.derive(reopened).generation != prompt.generation
  end

  test "picker activation and insert completion use their source-owned generations" do
    ctx = start_editor("hello")
    first = ctx |> editor_state() |> PickerUI.open(CommandSource)
    {:picker, %{picker_ui: picker}} = first.shell_runtime.state.modal
    assert FocusOwner.derive(first).generation == picker.activation_offer.generation
    assert picker.activation_offer.generation > 0

    reopened = first |> ModalWorkflow.dismiss() |> PickerUI.open(CommandSource)
    assert FocusOwner.derive(reopened).generation != FocusOwner.derive(first).generation

    completion_state = activate_modal(ctx, :completion, nil)

    assert FocusOwner.derive(completion_state).generation ==
             ModalWorkflow.completion_generation(completion_state)

    assert FocusOwner.derive(completion_state).generation > 0
  end

  test "command completion retains its source-owned presentation generation" do
    ctx = start_editor("hello")
    send_keys_sync(ctx, ":")
    state = editor_state(ctx)
    payload = ModalWorkflow.command_completion(state)
    owner = FocusOwner.derive(state)
    assert owner.surface == :command_completion
    assert owner.generation == payload.generation
    assert owner.generation > 0

    send_keys_sync(ctx, "w")
    changed = editor_state(ctx)

    assert FocusOwner.derive(changed).generation ==
             ModalWorkflow.command_completion(changed).generation

    assert FocusOwner.derive(changed).generation != owner.generation
  end

  test "completion trigger bookkeeping without a populated popup does not own keyboard input" do
    ctx = start_editor("hello")
    send_keys_sync(ctx, "i")
    state = editor_state(ctx)

    trigger = %CompletionTrigger{phase: {:pending, {0, 0}}}
    state = ModalWorkflow.put_completion_trigger(state, trigger)
    assert ModalOverlay.tag(state.shell_runtime.state.modal) == :completion
    assert ModalWorkflow.completion(state) == nil
    assert_owner_agrees(state, :editor_view, :editor, 13, :pending_completion)

    empty_completion =
      ModalWorkflow.put_completion(state, Minga.Editing.Completion.new([], {0, 0}))

    assert_owner_agrees(empty_completion, :editor_view, :editor, 13, :empty_completion)
  end

  test "delete_confirm owns prompt input even with a pending completion trigger, while higher-priority modals still win" do
    ctx = start_editor("hello")
    base = editor_state(ctx)

    delete_confirm_state = %{
      base
      | workspace:
          SessionState.transition_mode(
            base.workspace,
            :delete_confirm,
            Minga.Mode.DeleteConfirmState.new(
              "/tmp/example.ex",
              "example.ex",
              false,
              {1, 0, 123, :regular}
            )
          )
    }

    assert_owner_agrees(
      delete_confirm_state,
      :editor_view,
      :prompt,
      ?y,
      :delete_confirm_no_modal
    )

    payload = ModalWorkflow.new_completion_payload(nil)
    rejected_completion = ModalWorkflow.open(delete_confirm_state, {:completion, payload})
    assert ModalOverlay.tag(rejected_completion.shell_runtime.state.modal) == :none

    assert_owner_agrees(
      rejected_completion,
      :editor_view,
      :prompt,
      ?y,
      :delete_confirm_blocks_completion
    )

    with_prompt = PromptUI.open(delete_confirm_state, ProjectAdd)
    {:prompt, %{prompt_ui: prompt}} = with_prompt.shell_runtime.state.modal
    owner = FocusOwner.derive(with_prompt)
    assert owner.responder == :editor_view
    assert owner.surface == :prompt
    assert owner.generation == prompt.generation
  end

  @tag :tmp_dir
  test "file-tree rename admits the native field and confirm or cancel restores tree routing", %{
    tmp_dir: root
  } do
    path = Path.join(root, "original.swift")
    File.write!(path, "original\n")
    ctx = start_editor("original\n", file_path: path, project_root: root)
    state = ctx |> editor_state() |> activate_scope(:file_tree, root)

    for completion <- [:confirm_editing, :cancel_editing] do
      editing = MingaEditor.Commands.FileTree.rename(state)
      token = FileTreeState.editing(editing.workspace.file_tree).token

      assert %{responder: :inline_edit, surface: :inline_edit, generation: ^token} =
               FocusOwner.derive(editing)

      finished = apply(MingaEditor.Commands.FileTree, completion, [editing])
      assert FileTreeState.editing(finished.workspace.file_tree) == nil
      assert finished.workspace.keymap_scope == :file_tree
      assert %{responder: :editor_view, surface: :file_tree} = FocusOwner.derive(finished)
    end
  end

  test "focused hover and empty launchpad name the actual BEAM-routed surface" do
    alias Mix.Tasks.Conformance.FocusScenarios
    base = %MingaEditor.State{workspace: %SessionState{}}
    hover = FocusScenarios.transition(base, :hover_open)
    assert %{responder: :editor_view, surface: :hover_popup} = FocusOwner.derive(hover)
    search = FocusScenarios.transition(hover, :search_open)
    assert %{responder: :search_query, surface: :search} = FocusOwner.derive(search)
    empty = FocusScenarios.transition(base, :empty_state)
    assert %{responder: :editor_view, surface: :empty_state} = FocusOwner.derive(empty)
  end

  @tag :tmp_dir
  test "normal leader ownership follows the launchpad and sidebar admission rules", %{
    tmp_dir: root
  } do
    ctx = start_editor("leader target")
    send_keys_sync(ctx, " ")
    leader = editor_state(ctx)
    assert Minga.Editing.in_leader?(leader)

    launchpad =
      MingaEditor.State.Launchpad.new(recents: [], session_file_count: 0, crashed?: false)

    empty = %{leader | workspace: SessionState.set_launchpad(leader.workspace, launchpad)}
    assert {:passthrough, _} = MingaEditor.Input.EmptyState.handle_key(empty, 0xF701, 0)
    assert %{responder: :editor_view, surface: :editor, generation: 0} = FocusOwner.derive(empty)

    file_tree = activate_scope(leader, :file_tree, root)

    assert %{responder: :editor_view, surface: :editor, generation: 0} =
             FocusOwner.derive(file_tree)

    assert {:handled, after_down} =
             MingaEditor.Input.FileTreeHandler.handle_key(file_tree, 0xF701, 0)

    refute Minga.Editing.in_leader?(after_down)

    git_status = activate_scope(leader, :git_status, root)

    assert %{responder: :editor_view, surface: :editor, generation: 0} =
             FocusOwner.derive(git_status)
  end

  @tag :tmp_dir
  test "leader projection preserves higher-priority native edit and hover admission", %{
    tmp_dir: root
  } do
    path = Path.join(root, "original.swift")
    File.write!(path, "original\n")
    ctx = start_editor("original\n", file_path: path, project_root: root)
    send_keys_sync(ctx, " ")
    leader = editor_state(ctx)
    assert Minga.Editing.in_leader?(leader)

    editing = leader |> activate_scope(:file_tree, root) |> MingaEditor.Commands.FileTree.rename()
    token = FileTreeState.editing(editing.workspace.file_tree).token

    assert %{responder: :inline_edit, surface: :inline_edit, generation: ^token} =
             FocusOwner.derive(editing)

    hover = Mix.Tasks.Conformance.FocusScenarios.transition(leader, :hover_open)
    assert %{responder: :editor_view, surface: :hover_popup} = FocusOwner.derive(hover)
    assert {:handled, _} = MingaEditor.Input.Hover.handle_key(hover, ?j, 0)
  end

  test "agent leader input yields to ModeFSM unless the composer is focused" do
    ctx = start_editor("agent leader")
    send_keys_sync(ctx, " ")
    agent = activate_scope(editor_state(ctx), :agent, nil)
    assert Minga.Editing.in_leader?(agent)
    assert {:passthrough, _} = MingaEditor.Input.Scoped.handle_key(agent, ?j, 0)
    assert {:passthrough, _} = MingaEditor.Input.AgentNav.handle_key(agent, ?j, 0)
    assert %{responder: :editor_view, surface: :editor} = FocusOwner.derive(agent)

    composer =
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        agent,
        MingaEditor.Agent.PromptBuffer.set_input_focused(agent.workspace.agent_ui, true)
      )

    assert %{responder: :editor_view, surface: :agent} = FocusOwner.derive(composer)
  end

  @tag :tmp_dir
  test "focusing the file tree from an Insert composer hands every key to the tree", %{
    tmp_dir: root
  } do
    ctx = start_editor("composer", project_root: root)
    agent = activate_scope(editor_state(ctx), :agent, nil)

    composer =
      agent
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        agent.workspace.agent_ui
        |> MingaEditor.Agent.UIState.toggle()
        |> MingaEditor.Agent.PromptBuffer.set_input_focused(true)
      )
      |> then(&%{&1 | workspace: SessionState.transition_mode(&1.workspace, :insert)})

    assert composer.workspace.agent_ui.panel.visible

    # A composer focus that survives into the tree scope must not claim keys.
    stale = activate_scope(composer, :file_tree, root)
    assert_owner_agrees(stale, :editor_view, :file_tree, ?j, :stale_composer_focus)

    focused = MingaEditor.Commands.FileTree.focus_tree(stale)
    refute focused.workspace.agent_ui.panel.input_focused
    assert focused.workspace.editing.mode == :normal
    assert_owner_agrees(focused, :editor_view, :file_tree, ?j, :file_tree_focus)
  end

  @tag :tmp_dir
  test "FocusPriorityLaws: conflict supersedes pending_quit, confirm/prompt modes own prompt, and Vim search owns search",
       %{tmp_dir: root} do
    path = Path.join(root, "priority.txt")
    File.write!(path, "hello\nworld")
    ctx = start_editor("hello\nworld", file_path: path, project_root: root)
    state = editor_state(ctx)

    quit_prompt = MingaEditor.State.QuitPrompt.at_stake(:editor, 1, [])

    with_quit = %{
      state
      | session: MingaEditor.State.Session.request_quit(state.session, quit_prompt)
    }

    assert %{responder: :editor_view, surface: :prompt} = FocusOwner.derive(with_quit)

    # Conflict supersedes pending_quit per OverlayBlocksQuit / ConflictSticky
    BufferProcess.insert_text(ctx.buffer, "local")
    File.write!(path, "external change longer than original")
    with_conflict = FileWatcherHelpers.handle_file_change(with_quit, path)
    assert with_conflict.session.pending_quit == nil
    assert %{responder: :editor_view, surface: :conflict} = FocusOwner.derive(with_conflict)

    # Quit prompt is blocked while conflict holds (OverlayBlocksQuit)
    refute MingaEditor.Commands.BufferManagement.execute(with_conflict, :quit).session.pending_quit

    # PromptAndConfirmModes derive :prompt and block :completion
    for mode <- [
          :command,
          :eval,
          :search_prompt,
          :delete_confirm,
          :substitute_confirm,
          :extension_confirm,
          :tool_confirm
        ] do
      ms =
        case mode do
          :command ->
            %Minga.Mode.CommandState{}

          :eval ->
            %Minga.Mode.EvalState{}

          :search_prompt ->
            %Minga.Mode.SearchPromptState{}

          :delete_confirm ->
            Minga.Mode.DeleteConfirmState.new(path, "priority.txt", false, {1, 0, 1, :regular})

          :substitute_confirm ->
            Minga.Mode.SubstituteConfirmState.new(
              [Minga.Editing.Search.Match.new(0, 0, 1)],
              "a",
              "b",
              "hello",
              ctx.buffer,
              0
            )

          :extension_confirm ->
            %Minga.Mode.ExtensionConfirmState{updates: []}

          :tool_confirm ->
            %Minga.Mode.ToolConfirmState{pending: [], declined: MapSet.new()}
        end

      mode_state = %{state | workspace: SessionState.transition_mode(state.workspace, mode, ms)}
      assert %{responder: :editor_view, surface: :prompt} = FocusOwner.derive(mode_state)
    end

    # Vim :search (without GUI search) derives {:editor_view, :search, 0}
    vim_search = %{
      state
      | workspace:
          SessionState.transition_mode(
            state.workspace,
            :search,
            %Minga.Mode.SearchState{direction: :forward, original_cursor: {0, 0}}
          )
    }

    assert %{responder: :editor_view, surface: :search, generation: 0} =
             FocusOwner.derive(vim_search)
  end

  @tag :tmp_dir
  test "active completion claims all navigation/accept/Escape keys and blocks WhichKey", %{
    tmp_dir: root
  } do
    ctx = start_editor("hello world", project_root: root)
    state = activate_modal(ctx, :completion, nil)

    wk_trie =
      Minga.Keymap.Bindings.new() |> Minga.Keymap.Bindings.bind([{?j, 0}], :move_down, "j")

    with_wk = state |> WhichKeyWorkflow.begin(wk_trie, ["SPC"]) |> reveal_whichkey()

    assert Input.WhichKey.open(with_wk) == with_wk

    for {cp, mods} <- [
          {?n, 0x02},
          {?p, 0x02},
          {57_353, 0},
          {57_352, 0},
          {9, 0},
          {13, 0},
          {27, 0}
        ] do
      assert Router.claiming_handler(with_wk, cp, mods) == Input.Completion
    end
  end

  @tag :tmp_dir
  test "Vim :search claims keys across scopes and blocks WhichKey", %{tmp_dir: root} do
    ctx = start_editor("search me", project_root: root)
    state = editor_state(ctx)

    wk_trie =
      Minga.Keymap.Bindings.new() |> Minga.Keymap.Bindings.bind([{?a, 0}], :list_buffers, "a")

    searching =
      %{
        state
        | workspace:
            SessionState.transition_mode(
              state.workspace,
              :search,
              %Minga.Mode.SearchState{direction: :forward, original_cursor: {0, 0}}
            )
      }
      |> WhichKeyWorkflow.begin(wk_trie, ["SPC"])
      |> reveal_whichkey()

    for scope <- Scope.surface_scopes() do
      vim_search = activate_scope(searching, scope, root)
      assert Input.WhichKey.open(vim_search) == vim_search
      assert %{responder: :editor_view, surface: :search} = FocusOwner.derive(vim_search)
      assert Router.claiming_handler(vim_search, ?a, 0) == Input.ModeFSM
      assert Router.claiming_handler(vim_search, 27, 0) == Input.ModeFSM
    end
  end

  test "picker precedes pending_quit in FocusOwner, claiming_handler, and route_key" do
    ctx = start_editor("hello")
    with_picker = PickerUI.open(editor_state(ctx), CommandSource)
    quit_prompt = QuitPrompt.at_stake(:editor, 1, [])

    both = %{
      with_picker
      | session: MingaEditor.State.Session.request_quit(with_picker.session, quit_prompt)
    }

    assert_owner_agrees(both, :picker_query, :picker, 27, :picker_before_quit)

    after_esc = Router.route_key(both, 27, 0)
    assert ModalOverlay.tag(after_esc.shell_runtime.state.modal) == :none
    assert after_esc.session.pending_quit == quit_prompt
  end

  @tag :tmp_dir
  test "handle_paste/2 respects FocusPriorityLaws and claims PromptAndConfirmModes", %{
    tmp_dir: root
  } do
    path = Path.join(root, "paste-priority.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path, project_root: root)
    base = editor_state(ctx)

    # Focus an agent composer in editor scope so any passthrough paste would leak into it.
    composer_state =
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        base,
        base.workspace.agent_ui
        |> PromptBuffer.ensure()
        |> UIState.toggle()
        |> PromptBuffer.set_input_focused(true)
      )

    # 1. Conflict consumes paste without editing buffer or composer.
    BufferProcess.insert_text(ctx.buffer, "local")
    File.write!(path, "external conflict text")
    conflict_state = FileWatcherHelpers.handle_file_change(composer_state, path)

    assert {:handled, after_conflict} =
             Input.ConflictPrompt.handle_paste(conflict_state, "PASTED")

    refute BufferProcess.content(ctx.buffer) =~ "PASTED"
    assert PromptBuffer.prompt_text(after_conflict.workspace.agent_ui) == ""

    # 2. Picker (even over pending_quit) appends paste into picker query.
    quit_prompt = QuitPrompt.at_stake(:editor, 1, [])
    picker_state = PickerUI.open(composer_state, CommandSource)

    picker_and_quit = %{
      picker_state
      | session: MingaEditor.State.Session.request_quit(picker_state.session, quit_prompt)
    }

    after_picker_paste = Router.route_paste(picker_and_quit, "findme")
    {:picker, %{picker_ui: %{picker: picker}}} = after_picker_paste.shell_runtime.state.modal
    assert picker.query == "findme"
    assert PromptBuffer.prompt_text(after_picker_paste.workspace.agent_ui) == ""

    # 3. pending_quit ignores paste across Prompt.handle_paste, Paste.handle, and Router.route_paste.
    quit_state = %{
      composer_state
      | session: MingaEditor.State.Session.request_quit(composer_state.session, quit_prompt)
    }

    assert {:handled, ^quit_state} = Input.Prompt.handle_paste(quit_state, "PASTED")
    assert Input.Paste.handle(quit_state, "PASTED") == quit_state
    after_quit_paste = Router.route_paste(quit_state, "PASTED")
    assert PromptBuffer.prompt_text(after_quit_paste.workspace.agent_ui) == ""

    # 4. Prompt modal consumes paste.
    prompt_state = PromptUI.open(composer_state, ProjectAdd)
    assert {:handled, after_prompt_paste} = Input.Prompt.handle_paste(prompt_state, "proj")
    {:prompt, %{prompt_ui: pui}} = after_prompt_paste.shell_runtime.state.modal
    assert pui.text == "proj"
    assert PromptBuffer.prompt_text(after_prompt_paste.workspace.agent_ui) == ""

    # 5. All 7 PromptAndConfirmModes claim paste in Input.Prompt without leaking to composer/buffer.
    text_modes = [
      {:command, %Minga.Mode.CommandState{}},
      {:eval, %Minga.Mode.EvalState{}},
      {:search_prompt, %Minga.Mode.SearchPromptState{}}
    ]

    confirm_modes = [
      {:delete_confirm,
       Minga.Mode.DeleteConfirmState.new(path, "paste-priority.txt", false, {1, 0, 1, :regular})},
      {:substitute_confirm,
       Minga.Mode.SubstituteConfirmState.new(
         [Minga.Editing.Search.Match.new(0, 0, 1)],
         "a",
         "b",
         "hello",
         ctx.buffer,
         0
       )},
      {:extension_confirm, %Minga.Mode.ExtensionConfirmState{updates: []}},
      {:tool_confirm, %Minga.Mode.ToolConfirmState{pending: [], declined: MapSet.new()}}
    ]

    for {mode, ms} <- text_modes do
      s = %{
        composer_state
        | workspace: SessionState.transition_mode(composer_state.workspace, mode, ms)
      }

      assert {:handled, pasted} = Input.Prompt.handle_paste(s, "xyz")
      assert pasted.workspace.editing.mode_state.input == "xyz"
      assert Router.route_paste(s, "xyz").workspace.editing.mode_state.input == "xyz"
      refute BufferProcess.content(ctx.buffer) =~ "xyz"
      assert PromptBuffer.prompt_text(s.workspace.agent_ui) == ""
    end

    for {mode, ms} <- confirm_modes do
      s = %{
        composer_state
        | workspace: SessionState.transition_mode(composer_state.workspace, mode, ms)
      }

      assert {:handled, ^s} = Input.Prompt.handle_paste(s, "xyz")
      after_confirm_paste = Router.route_paste(s, "xyz")
      assert PromptBuffer.prompt_text(after_confirm_paste.workspace.agent_ui) == ""
    end
  end

  defp reveal_whichkey(state) do
    WhichKeyWorkflow.reveal(state, state.shell_runtime.state.whichkey.generation)
  end

  defp activate_modal(ctx, :none, _path), do: editor_state(ctx)
  defp activate_modal(ctx, :prompt, _path), do: PromptUI.open(editor_state(ctx), ProjectAdd)

  defp activate_modal(ctx, :new_project, _path),
    do: MingaEditor.Commands.Project.execute(editor_state(ctx), :project_new)

  defp activate_modal(ctx, :onboarding, _path),
    do:
      MingaEditor.Commands.Onboarding.open(editor_state(ctx), origin: :setup, probe_async?: false)

  defp activate_modal(ctx, :picker, _path), do: PickerUI.open(editor_state(ctx), CommandSource)

  defp activate_modal(ctx, :conflict, path) do
    BufferProcess.insert_text(ctx.buffer, "local")
    File.write!(path, "external change that is longer than original")
    FileWatcherHelpers.handle_file_change(editor_state(ctx), path)
  end

  defp activate_modal(ctx, :completion, _path) do
    send_keys_sync(ctx, "i")
    state = editor_state(ctx)
    completion = Completion.new([%{label: "hello", insert_text: "hello"}], {0, 0})
    payload = ModalWorkflow.new_completion_payload(nil, completion: completion)
    ModalWorkflow.open(state, {:completion, payload})
  end

  # ':' is the real KeyDispatch producing path for :command_completion. Its
  # keys are claimed by ModeFSM (or FileTreeHandler delegating to ModeFSM),
  # unlike insert completion, which Input.Completion claims directly.
  defp activate_modal(ctx, :command_completion, _path) do
    send_keys_sync(ctx, ":")
    editor_state(ctx)
  end

  defp activate_inline(ctx, :inline_edit) do
    send_keys_sync(ctx, "v")
    InlineEdit.open(editor_state(ctx))
  end

  defp activate_inline(ctx, :inline_ask), do: InlineAsk.open(editor_state(ctx))

  defp activate_scope(state, :file_tree, root) do
    tree = root |> FileTree.new() |> FileTree.ensure_entries()
    buffer = start_supervised!({BufferProcess, content: ""}, id: make_ref())
    BufferSync.sync(buffer, tree)
    file_tree = FileTreeState.open(state.workspace.file_tree, tree, buffer)
    workspace = SessionState.set_file_tree(state.workspace, file_tree)
    %{state | workspace: SessionState.set_keymap_scope(workspace, :file_tree)}
  end

  defp activate_scope(state, scope, _root),
    do: %{state | workspace: SessionState.set_keymap_scope(state.workspace, scope)}

  defp assert_owner_agrees(state, responder, surface, probe, row) do
    owner = FocusOwner.derive(state)
    assert {owner.responder, owner.surface} == {responder, surface}, inspect(row)
    assert owner.window_id == state.workspace.windows.active, inspect(row)
    handler = Router.claiming_handler(state, probe, 0)

    assert handler_surface(handler, state) == surface,
           "#{inspect(row)} claimed by #{inspect(handler)}"
  end

  defp handler_surface(Input.Prompt, %{
         shell_runtime: %{state: %{modal: {:command_completion, _}}}
       }),
       do: :command_completion

  defp handler_surface(Input.ModeFSM, %{workspace: %{editing: %{mode: :search}}}), do: :search
  defp handler_surface(Input.Scoped, %{workspace: %{keymap_scope: :agent}}), do: :agent
  defp handler_surface(handler, _state), do: Map.fetch!(@handler_surfaces, handler)

  defp resolve_surface(:scope, scope), do: Map.fetch!(@scope_rows, scope)
  defp resolve_surface(surface, _scope), do: surface
  defp probe_key(:none), do: ?j
  defp probe_key(_modal), do: 27
end
