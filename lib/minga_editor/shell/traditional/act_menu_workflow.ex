defmodule MingaEditor.Shell.Traditional.ActMenuWorkflow do
  @moduledoc "Opens and applies the shared menu using the original input source."

  alias Minga.Buffer
  alias Minga.Buffer.CursorContext
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.TextSnapshot
  alias Minga.Buffer.UndoHistory
  alias Minga.Buffer.ReviewRibbon
  alias Minga.Clipboard
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.Keymap.Scope
  alias Minga.LSP.SyncServer
  alias Minga.Project.FileTree
  alias Minga.Project.Root
  alias Minga.Mode.VisualState
  alias Minga.RenderModel.AgentLabel
  alias Minga.RenderModel.UI.ActMenu, as: Model
  alias MingaAgent.ToolApproval.Target, as: ApprovalTarget
  alias MingaEditor.Agent.DraftSave
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.PromptInput
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.Entry, as: TaskEntry
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Commands
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Commands.AgentSubStates
  alias MingaEditor.Commands.Editing
  alias MingaEditor.Commands.Folding
  alias MingaEditor.Commands.Launchpad, as: LaunchpadCommands
  alias MingaEditor.Effects.ActMenuReviewDiff
  alias MingaEditor.FileTree.EmptyFolder
  alias MingaEditor.FileTree.Row, as: FileTreeRow
  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.HoverPopup
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.Router
  alias MingaEditor.PickerUI
  alias MingaEditor.PinWorkflow
  alias MingaEditor.PromptUI
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.RenderModel.UI.SessionsSidebarBuilder
  alias MingaEditor.Renderer.TextInteractionIndex.Reader
  alias MingaEditor.ResultListWorkflow
  alias MingaEditor.UI.Picker.MatchEffect
  alias MingaEditor.UI.Picker.ProjectSource
  alias MingaEditor.UI.Picker.Source, as: PickerSource
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.CodeHoverWorkflow
  alias MingaEditor.Shell.Traditional.DiagnosticsDrawerWorkflow
  alias MingaEditor.Shell.Traditional.ExtensionsDrawerWorkflow
  alias MingaEditor.Shell.Traditional.HoverPopupWorkflow
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow
  alias MingaEditor.Shell.Traditional.WhichKeyWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.Launchpad
  alias MingaEditor.State.Pins
  alias MingaEditor.State.Prompt
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar
  alias MingaEditor.UI.Picker.DiagnosticAttachmentSource
  alias MingaEditor.UI.Prompt.RejectReviewSelection
  alias MingaEditor.Target
  alias MingaEditor.VimState
  alias MingaEditor.VimState.PendingKeep
  alias MingaEditor.Window
  alias MingaEditor.WindowFocus

  @spec current(State.t()) :: ActMenu.t() | nil
  def current(%State{} = state) do
    case installed_menu(state) do
      nil ->
        nil

      menu ->
        if FocusOwner.exclusive_modal(state) in [:conflict, :new_project, :onboarding],
          do: nil,
          else: menu
    end
  end

  @doc "Returns the exact presented menu only while it owns keyboard input."
  @spec bound_keyboard_menu(State.t(), pos_integer()) :: ActMenu.t() | nil
  def bound_keyboard_menu(%State{} = state, offer) do
    case installed_menu(state) do
      nil ->
        nil

      menu ->
        if ActMenu.owns_bound_key?(menu, offer) and FocusOwner.exclusive_modal(state) == :act_menu,
          do: menu
    end
  end

  @spec installed_menu(State.t()) :: ActMenu.t() | nil
  defp installed_menu(%State{shell_runtime: %Runtime{state: %ShellState{act_menu: menu}}}),
    do: menu

  defp installed_menu(%State{}), do: nil

  @spec replace(State.t(), ActMenu.t() | nil) :: State.t()
  def replace(
        %State{shell_runtime: %Runtime{state: %ShellState{} = shell} = runtime} = state,
        menu
      ) do
    %{
      state
      | shell_runtime:
          Runtime.install_traditional_state(runtime, ShellState.put_act_menu(shell, menu))
    }
  end

  def replace(%State{} = state, _menu), do: state

  @spec open(State.t()) :: State.t()
  def open(
        %State{
          workspace: %{editing: %{mode: :normal}},
          shell_runtime: %Runtime{
            state: %ShellState{
              hover_act_origin: id,
              hover_popup: %HoverPopup{code_id: id, code_source: source}
            }
          }
        } = state
      )
      when is_integer(id),
      do: open_hover(state, source)

  def open(%State{shell_runtime: %Runtime{state: %ShellState{hover_act_origin: origin}}} = state)
      when is_integer(origin),
      do: stale(state)

  def open(%State{workspace: %{keymap_scope: :file_tree, file_tree: file_tree}} = state) do
    with %FileTree{} = tree <- FileTreeState.resident_tree(file_tree),
         %{path: _path} = entry <- FileTree.selected_entry(tree) do
      open_target(
        state,
        {:file_tree, FileTreeState.presentation_generation(file_tree), FileTreeRow.id_for(entry)}
      )
    else
      _no_entry -> state
    end
  end

  def open(
        %State{workspace: %{keymap_scope: :agent, agent_ui: %{panel: %{input_focused: true}}}} =
          state
      ),
      do: open_composer(state)

  def open(
        %State{
          workspace: %{keymap_scope: :agent},
          shell_runtime: %Runtime{state: %ShellState{} = shell}
        } = state
      ) do
    case ShellState.agent(shell).pending_approval do
      %{approval: %{target: %ApprovalTarget{} = target}} ->
        open_target(state, {:approval, target})

      nil ->
        state
    end
  end

  def open(%State{} = state), do: open_file(state, :caret)

  @doc "Opens on an existing prompt or typing surface without editing that surface."
  @spec open_for_typing(State.t()) :: {:handled, State.t()} | :unbound
  def open_for_typing(
        %State{
          shell_runtime: %Runtime{
            state: %ShellState{modal: {:prompt, %{prompt_ui: %Prompt{} = prompt}}}
          }
        } = state
      ) do
    {role, lead, rows} = prompt_choices(prompt.kind)

    source =
      if prompt.kind == :review_confirm,
        do: {:review_confirmation, prompt.generation},
        else: {:prompt, prompt.generation}

    next =
      state
      |> WhichKeyWorkflow.dismiss_scope()
      |> replace(ActMenu.new(prompt.label, role, nil, source, lead, rows))

    {:handled, next}
  end

  def open_for_typing(%State{shell_runtime: %Runtime{state: %ShellState{modal: {:picker, _}}}}),
    do: :unbound

  def open_for_typing(%State{shell_runtime: %Runtime{state: %ShellState{modal: {:conflict, _}}}}),
    do: :unbound

  def open_for_typing(%State{
        shell_runtime: %Runtime{state: %ShellState{modal: {:new_project, _}}}
      }),
      do: :unbound

  def open_for_typing(%State{
        shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, _}}}
      }),
      do: :unbound

  def open_for_typing(%State{workspace: %{editing: %{mode: mode, mode_state: input}}} = state)
      when mode in [:command, :search] do
    title = if mode == :command, do: "Command line", else: "Search"
    lead = [{"This prompt", "↩", "Submit", "↩", "", false, {:input, 13}}]
    rows = [{"This prompt", "c", "Cancel", "esc", "", false, {:input, 27}}]
    source = {:input, mode, input, state.workspace.windows.active}

    next =
      state
      |> WhichKeyWorkflow.dismiss_scope()
      |> replace(ActMenu.new(title, :neutral, nil, source, lead, rows))

    {:handled, next}
  end

  def open_for_typing(
        %State{workspace: %{keymap_scope: :agent, agent_ui: %{panel: %{input_focused: true}}}} =
          state
      ),
      do: {:handled, open_composer(state)}

  def open_for_typing(%State{workspace: %{editing: %{mode: mode}}} = state)
      when mode in [:insert, :replace],
      do: {:handled, open(state)}

  def open_for_typing(%State{}), do: :unbound

  @spec open_composer(State.t()) :: State.t()
  defp open_composer(state) do
    if available?(state) do
      case MingaEditor.Agent.InlineObjects.at_cursor(state) do
        {:ok, object_id, image} ->
          open_chrome(state, {:inline_object, object_id, "Image #{image.number}"})

        :error ->
          open_composer_draft(state)
      end
    else
      state
    end
  catch
    :exit, _gone -> stale(state)
  end

  @spec open_composer_draft(State.t()) :: State.t()
  defp open_composer_draft(state) do
    case composer_source(state) do
      {:composer, _, _, _, _} = source ->
        {lead, rows} =
          composer_choices(PromptBuffer.prompt_text(state.workspace.agent_ui.panel))

        replace(state, ActMenu.new("Minga draft", :neutral, :caret, source, lead, rows))

      nil ->
        state
    end
  end

  @spec composer_choices(String.t()) :: {[ActMenu.choice()], [ActMenu.choice()]}
  defp composer_choices(text) do
    newline = {"Draft", "l", "Insert newline", "⌥↩", "", false, {:composer, :newline}}

    if String.trim(text) == "" do
      {[newline], []}
    else
      submit =
        {"Draft", "↩", "Submit draft", "↩",
         "Sends now; while Minga works, it reads it after this step", false, {:composer, :submit}}

      {[submit], [newline]}
    end
  end

  @spec composer_source(State.t()) :: ActMenu.source() | nil
  defp composer_source(state) do
    ui = state.workspace.agent_ui

    with %Window{id: window, content: {:agent_chat, _conversation_id}} <-
           SessionState.active_window_struct(state.workspace),
         %{input_focused: true} <- ui.panel,
         buffer when is_pid(buffer) <- MingaEditor.Agent.UIState.Panel.input_buffer(ui.panel),
         %CursorContext{} = cursor <- Buffer.cursor_context(buffer) do
      owner = PromptInput.current_owner(state)
      attachment = DraftSave.attachment_offer(ui.draft_save)

      {:composer, {window, buffer, cursor.version, CursorContext.position(cursor)}, owner,
       attachment, cursor.sequence}
    else
      _outside -> nil
    end
  end

  @spec prompt_choices(Prompt.kind()) :: {Model.role(), [ActMenu.choice()], [ActMenu.choice()]}
  defp prompt_choices(kind) when kind in [:confirm, :review_confirm] do
    {:neutral,
     [
       {"This prompt", "n", "No", "n / esc", "Leaves things unchanged", false, {:prompt, "No"}},
       {"This prompt", "y", "Yes", "y", "Carries out the requested action", true,
        {:prompt, "Yes"}}
     ], []}
  end

  defp prompt_choices(:text) do
    {:neutral, [{"This prompt", "↩", "Submit", "↩", "", false, {:prompt, "Submit"}}],
     [{"This prompt", "c", "Cancel", "esc", "", false, {:prompt, "Cancel"}}]}
  end

  defp prompt_choices(:new_task) do
    {:neutral, [{"New background agent", "↩", "Start", "↩", "", false, {:prompt, "Start"}}],
     [
       {"New background agent", "@", "Add or inspect context", "@", "", false,
        {:prompt, "Context"}},
       {"New background agent", "c", "Cancel", "esc", "", false, {:prompt, "Cancel"}}
     ]}
  end

  @spec open_file(State.t(), Model.anchor() | nil) :: State.t()
  def open_file(%State{} = state, anchor) do
    if available?(state), do: open_current_file(state, anchor), else: state
  end

  @doc "Opens the existing Act menu on an exact presented modeline change."
  @spec open_presented(State.t(), Window.id(), pid(), BufferProcess.review_selection()) ::
          State.t()
  def open_presented(
        state,
        window,
        buffer,
        {:presented_cursor, version, sequence, _revision, _point} = selection
      ) do
    if available?(state) do
      with {:ok, _, _, _, _} = offer <- Buffer.prepare_review_with_extent(buffer, selection),
           %CursorContext{version: ^version, sequence: ^sequence} = cursor <-
             Buffer.cursor_context(buffer) do
        source = {window, buffer, version, CursorContext.position(cursor)}
        open_review(state, :caret, source, offer, :notice, CursorContext.identity(cursor))
      else
        _stale -> stale(state)
      end
    else
      state
    end
  catch
    :exit, _gone -> stale(state)
  end

  @doc "Opens the normal file Act menu on the exact position offered by a code hover."
  @spec open_hover(State.t(), HoverPopup.code_source()) :: State.t()
  def open_hover(state, source) do
    state = HoverPopupWorkflow.dismiss(state)

    %{
      window: window,
      buffer: buffer,
      version: version,
      sequence: sequence,
      path: path,
      position: point,
      anchor: anchor
    } = source

    snapshot = {path, version, sequence}

    with :ok <- hover_file_current(state, source),
         {:ok, prepared} <- WindowFocus.prepare_buffer_focus_result(state, window, buffer),
         {:ok, ^point} <- Buffer.move_to_if_snapshot(buffer, snapshot, point),
         %CursorContext{version: ^version, sequence: ^sequence} = cursor <-
           Buffer.cursor_context(buffer),
         ^point <- CursorContext.position(cursor) do
      focused = WindowFocus.prepared_buffer_focus_state(prepared)
      file = {window, buffer, version, point}
      selection = {{:cursor, 1}, :notice, {:file, file}}

      next =
        present_file(
          focused,
          anchor,
          file,
          cursor,
          selection,
          Map.get(source, :review_offer, :unobserved)
        )

      WindowFocus.commit_prepared_buffer_focus(prepared, next)
    else
      _stale -> stale(state)
    end
  catch
    :exit, _gone -> stale(state)
  end

  @spec hover_file_current(State.t(), HoverPopup.code_source()) :: :ok | {:error, :stale}
  defp hover_file_current(state, source) do
    if available?(state) and CodeHoverWorkflow.source_live?(state, source),
      do: :ok,
      else: {:error, :stale}
  end

  @spec open_current_file(State.t(), Model.anchor() | nil) :: State.t()
  defp open_current_file(state, anchor) do
    with %Window{id: window, content: {:buffer, buffer}} <-
           SessionState.active_window_struct(state.workspace),
         %{version: version, sequence: sequence} = cursor <- Buffer.cursor_context(buffer) do
      point = CursorContext.position(cursor)
      source = {window, buffer, version, point}

      case ResultListWorkflow.open_menu(state, anchor, source, sequence) do
        :not_a_list ->
          present_file(state, anchor, source, cursor, file_selection(state, source, sequence))

        next ->
          next
      end
    else
      _outside -> state
    end
  catch
    :exit, _gone -> stale(state)
  end

  @spec present_file(
          State.t(),
          Model.anchor() | nil,
          ActMenu.file_source(),
          CursorContext.t(),
          {BufferProcess.review_selection(), PendingKeep.continuation(), ActMenu.source()},
          BufferProcess.review_target() | nil | :unobserved
        ) :: State.t()
  defp present_file(
         state,
         anchor,
         {_, buffer, _, _} = source,
         cursor,
         {selection, continuation, ordinary_source},
         expected \\ :unobserved
       ) do
    case Buffer.prepare_review_with_extent(buffer, selection) do
      {:ok, target, _, _, _} = offer ->
        if review_target_matches?(expected, target),
          do:
            open_review(
              state,
              anchor,
              source,
              offer,
              continuation,
              CursorContext.identity(cursor)
            ),
          else: stale(state)

      {:empty, selection_extent} ->
        show_file(state, anchor, ordinary_source, buffer, cursor, selection_extent)

      empty_or_invalid when empty_or_invalid in [:empty, {:error, :invalid_range}] ->
        if review_target_matches?(expected, nil),
          do: show_file(state, anchor, ordinary_source, buffer, cursor),
          else: stale(state)

      _changed ->
        stale(state)
    end
  end

  @spec review_target_matches?(
          BufferProcess.review_target() | nil | :unobserved,
          BufferProcess.review_target() | nil
        ) :: boolean()
  defp review_target_matches?(:unobserved, _actual), do: true
  defp review_target_matches?(nil, nil), do: true
  defp review_target_matches?(nil, _actual), do: false
  defp review_target_matches?(_expected, nil), do: false

  defp review_target_matches?(expected, actual),
    do: BufferProcess.same_review_target?(expected, actual)

  @spec open_ribbon(State.t(), Window.id(), pos_integer(), ReviewRibbon.head(), Model.anchor()) ::
          State.t()
  def open_ribbon(%State{} = state, window, revision, head, anchor) do
    if available?(state) do
      with {:ok, {buffer, version, _} = lease, {version, sequence}} <-
             Reader.gutter_source(state.render.text_interaction_reader, window, revision),
           %Window{content: {:buffer, ^buffer}} <- Map.get(state.workspace.windows.map, window),
           {_, ^version, ^sequence} = snapshot <- Buffer.file_sync_revision(buffer),
           {:ok, _, _, _, _} = offer <-
             Buffer.prepare_review_with_extent(buffer, {:presented_ribbon, lease, head}),
           {:ok, focused} <- WindowFocus.focus_buffer_result(state, window, buffer) do
        source = {window, buffer, version, elem(head, 2)}
        open_review(focused, anchor, source, offer, :notice, snapshot)
      else
        :empty -> state
        _stale -> stale(state)
      end
    else
      state
    end
  catch
    :exit, _gone -> stale(state)
  end

  @type chrome_target ::
          {:picker, non_neg_integer(), pos_integer()}
          | {:fold, Window.id(), pos_integer(), non_neg_integer()}
          | {:file_tree, non_neg_integer(), String.t()}
          | {:home, String.t()}
          | {:approval, ApprovalTarget.t()}
          | {:task, String.t(), non_neg_integer()}
          | {:inline_object, pos_integer(), String.t()}

  @doc "Returns true when `item_id` resolves to an actionable `*home*` row with an Act Menu."
  @spec home_row_actionable?(State.t(), String.t()) :: boolean()
  def home_row_actionable?(%State{} = state, item_id) when is_binary(item_id) do
    EmptyStateBuilder.home_actionable?(state) and resolve_home_target(state, item_id) != nil
  end

  @spec open_target(State.t(), chrome_target()) :: State.t()
  def open_target(state, {:picker, _, _} = target) do
    if FocusOwner.exclusive_modal(state) == :picker, do: open_chrome(state, target), else: state
  end

  def open_target(state, target) do
    if available?(state), do: open_chrome(state, target), else: state
  end

  @spec open_chrome(State.t(), chrome_target()) :: State.t()
  defp open_chrome(state, {:picker, generation, id}),
    do: PickerUI.open_act_menu(state, generation, id)

  defp open_chrome(state, {:task, id, offer}),
    do: TasksDrawerWorkflow.open_act_menu(state, id, offer)

  defp open_chrome(state, {:approval, target}) do
    case AgentState.approval_for(ShellState.agent(state.shell_runtime.state), target) do
      {:ok, %{approval: %{offer: offer} = approval}} ->
        {lead, rows} = approval_choices(offer, :approval)
        title = approval_menu_title(approval)

        replace(
          state,
          ActMenu.new(title, :minga, nil, {:approval, target}, lead, rows)
        )

      {:error, _refused} ->
        stale(state)
    end
  end

  defp open_chrome(state, {:file_tree, generation, id}) do
    target = %Target{surface: :file_tree, intent: :primary, generation: generation, item_id: id}

    case Target.resolve(state, target) do
      {:ok, {:file_tree, _tree, %{name: name, dir?: dir?}}} ->
        {lead, rest} = tree_choices(state, dir?)
        replace(state, ActMenu.new(name, :neutral, nil, {:file_tree, target}, lead, rest))

      _removed ->
        stale(state)
    end
  end

  defp open_chrome(state, {:home, item_id}) do
    if EmptyStateBuilder.home_actionable?(state) do
      case resolve_home_target(state, item_id) do
        {:project, root} ->
          {lead, rows} = home_project_choices(state)

          replace(
            state,
            ActMenu.new(
              Path.basename(root),
              :neutral,
              nil,
              {:home, item_id, {:project, root}},
              lead,
              rows
            )
          )

        {:file, abs_path, rel_path} ->
          {lead, rows} = home_file_choices(state, abs_path, rel_path)

          replace(
            state,
            ActMenu.new(
              Path.basename(abs_path),
              :neutral,
              nil,
              {:home, item_id, {:file, abs_path, rel_path}},
              lead,
              rows
            )
          )

        {:chat, session_meta} ->
          {lead, rows} = SessionsSidebarWorkflow.session_act_menu_choices(session_meta, :home)

          replace(
            state,
            ActMenu.new(
              session_meta.title,
              :neutral,
              nil,
              {:home, item_id, {:chat, session_meta}},
              lead,
              rows
            )
          )

        nil ->
          state
      end
    else
      state
    end
  end

  defp open_chrome(state, {:inline_object, object_id, title}) do
    case state.workspace.agent_ui do
      %{panel: %{prompt_buffer: buffer}} when is_pid(buffer) ->
        lead = [{title, "o", "Open image", "", "", false, {:inline_object, :open}}]
        rows = [{title, "x", "Remove image", "", "", false, {:inline_object, :remove}}]
        source = {:inline_object, buffer, object_id}
        replace(state, ActMenu.new(title, :neutral, nil, source, lead, rows))

      _no_composer ->
        stale(state)
    end
  end

  defp open_chrome(state, {:fold, window, generation, line}) do
    case Target.resolve(state, {:window, window, generation}) do
      {:ok, {:window, %Window{content: {:buffer, buffer}}}} ->
        {_, version, _} = snapshot = Buffer.file_sync_revision(buffer)
        lead = [{"This fold", "f", "Toggle fold", "za", "", false, {:fold, :toggle}}]
        source = {:fold, window, generation, line, buffer, version}

        menu =
          ActMenu.new("Fold at line #{line + 1}", :neutral, nil, source, lead, [])
          |> ActMenu.with_file_snapshot(snapshot)

        replace(state, menu)

      _gone ->
        stale(state)
    end
  catch
    :exit, _gone -> stale(state)
  end

  @spec tree_choices(State.t(), boolean()) :: {[ActMenu.choice()], [ActMenu.choice()]}
  defp tree_choices(state, dir?) do
    vim_state = if state.interaction.editing_model == :cua, do: :cua, else: :normal

    bindings =
      Scope.single_key_bindings(:file_tree, vim_state,
        keymap_server: state.interaction.keymap_server
      )

    hint = &EmptyFolder.key_hint(bindings, &1)

    lead = [
      {"This entry", "↩", if(dir?, do: "Toggle folder", else: "Open"),
       hint.(:tree_open_or_toggle), "", false, {:file_tree, :primary}}
    ]

    entry =
      if dir? do
        [
          {"This folder", "f", "New file…", hint.(:tree_new_file), "", false,
           {:file_tree, :new_file}},
          {"This folder", "d", "New folder…", hint.(:tree_new_folder), "", false,
           {:file_tree, :new_folder}}
        ]
      else
        [{"This entry", "s", "Open in split", "", "", false, {:file_tree, :open_in_split}}]
      end

    common = [
      {"This entry", "r", "Rename", hint.(:tree_rename), "", false, {:file_tree, :rename}},
      {"This entry", "u", "Duplicate", "", "", false, {:file_tree, :duplicate}},
      {"This entry", "p", "Copy path", hint.(:tree_copy_path), "", false,
       {:file_tree, :copy_path}},
      {"This entry", "l", "Copy relative path", "", "", false, {:file_tree, :copy_relative}},
      {"This entry", "x", "Move to Trash", hint.(:tree_delete),
       "Removes this entry from the project", true, {:file_tree, :delete}}
    ]

    native =
      case reveal_label(state.frontend.capabilities) do
        nil ->
          []

        label ->
          [
            {"This entry", "v", label, "", "", false, {:file_tree, :reveal}},
            {"This entry", "t", "Open in Terminal", "", "", false, {:file_tree, :terminal}}
          ]
      end

    {lead, entry ++ common ++ native}
  end

  @spec reveal_label(Capabilities.t()) :: String.t() | nil
  defp reveal_label(%Capabilities{platform: :macos}), do: "Reveal in Finder"

  defp reveal_label(%Capabilities{frontend_type: :native_gui, platform: :gtk4}),
    do: "Reveal in File Manager"

  defp reveal_label(%Capabilities{}), do: nil

  @spec click(State.t(), non_neg_integer(), non_neg_integer(), boolean()) :: State.t()
  def click(state, offer, action, visible? \\ false) do
    case current(state) do
      nil ->
        state

      menu when action == 0 ->
        if ActMenu.same_offer?(menu, offer), do: replace(state, nil), else: state

      menu when action == 0xFFFF ->
        if ActMenu.same_offer?(menu, offer),
          do: replace(state, ActMenu.begin_filter(menu)),
          else: state

      menu ->
        choose_presented(state, menu, ActMenu.action(menu, offer, action), visible?)
    end
  end

  @doc "Chooses a presented menu action only if the request it would answer was visible."
  @spec choose_presented(State.t(), ActMenu.t(), ActMenu.action() | nil, boolean()) :: State.t()
  def choose_presented(state, _menu, {:approval, _}, false), do: state
  def choose_presented(state, _menu, {:task_approval, _}, false), do: state

  def choose_presented(state, menu, {:prompt, "Yes"} = action, visible?) do
    case ActMenu.source(menu) do
      {:review_confirmation, _generation} when not visible? -> state
      _source -> choose(state, menu, action)
    end
  end

  def choose_presented(state, menu, action, _visible?), do: choose(state, menu, action)

  @spec choose(State.t(), ActMenu.t(), ActMenu.action() | nil) :: State.t()
  def choose(state, _menu, nil), do: state

  def choose(state, menu, {:picker, _} = action) do
    case choose_picker(state, menu, action) do
      {:ok, next} -> next
      {:pending, next, effect} -> start_picker_match(next, effect)
      {:error, :choice_not_found} -> state |> replace(nil) |> stale()
    end
  end

  def choose(state, menu, action) do
    snapshot = ActMenu.file_snapshot(menu)
    state = replace(state, nil)
    choose_source(state, ActMenu.source(menu), action, snapshot)
  catch
    :exit, _gone -> stale(state)
  end

  @spec start_picker_match(State.t(), MatchEffect.t()) :: State.t()
  defp start_picker_match(state, effect) do
    case MatchEffect.start(state, effect) do
      :ok ->
        state

      {:error, :picker_action_unavailable} ->
        NoticeWorkflow.publish_failure(state, "Could not start the picker action")
    end
  end

  @doc "Applies an exact picker choice or prepares its match effect for the caller to schedule."
  @spec choose_picker(State.t(), ActMenu.t(), {:picker, PickerUI.menu_action()}) ::
          PickerUI.action_result()
  def choose_picker(state, menu, {:picker, action}) do
    case ActMenu.source(menu) do
      {:picker, source} -> PickerUI.act_on_item(replace(state, nil), source, action)
      _other -> {:error, :choice_not_found}
    end
  catch
    :exit, _gone -> {:error, :choice_not_found}
  end

  @spec choose_source(
          State.t(),
          ActMenu.source(),
          ActMenu.action(),
          TextSnapshot.identity() | nil
        ) :: State.t()
  defp choose_source(state, {:prompt, generation}, {:prompt, action}, _snapshot),
    do: PromptUI.activate(state, generation, action)

  defp choose_source(state, {:review_confirmation, generation}, {:prompt, action}, _snapshot),
    do: PromptUI.activate(state, generation, action)

  defp choose_source(state, {:approval, target}, {:approval, action}, _snapshot),
    do: AgentSubStates.respond_to_tool_approval(state, target, action)

  defp choose_source(
         state,
         {:task, _row, {session, target, _offer}},
         {:task_approval, action},
         _snapshot
       ),
       do: TaskWorkflow.answer_presented(state, session, target, action)

  defp choose_source(state, {:task, row, {_session, _target, offer}}, {:task, action}, _snapshot),
    do: TasksDrawerWorkflow.click(state, row, action, {offer, false})

  defp choose_source(state, {:task, row, nil}, {:task, action}, _snapshot),
    do: TasksDrawerWorkflow.click(state, row, action)

  defp choose_source(
         state,
         {:sessions_sidebar, row_key, meta},
         {:sessions_sidebar, action},
         _snapshot
       ),
       do:
         MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.run_act_menu_action(
           state,
           row_key,
           meta,
           action
         )

  defp choose_source(state, {:result_list, source}, {:result_list, action}, _snapshot),
    do: ResultListWorkflow.choose(state, source, action)

  defp choose_source(
         %State{
           workspace: %{windows: %{active: window}, editing: %{mode: mode, mode_state: input}}
         } = state,
         {:input, mode, input, window},
         {:input, codepoint},
         _snapshot
       ),
       do: Router.route_key(state, codepoint, 0)

  defp choose_source(state, {:input, _, _, _}, {:input, _}, _snapshot), do: stale(state)

  defp choose_source(
         state,
         {:composer, _file, _owner, attachment, _sequence} = source,
         {:composer, action},
         _snapshot
       ) do
    if composer_source(state) == source do
      case action do
        :newline ->
          AgentCommands.scope_insert_newline(state)

        :submit ->
          PromptInput.with_offer(state, attachment, &AgentCommands.scope_submit_or_newline/1)
      end
    else
      stale(state)
    end
  end

  defp choose_source(state, {:file_tree, target}, {:file_tree, action}, _snapshot)
       when action in [:copy_path, :copy_relative, :reveal, :terminal] do
    case Target.resolve(state, target) do
      {:ok, {:file_tree, tree, %{path: path, dir?: dir?}}} ->
        tree_path_action(state, action, tree.root, path, dir?)

      _removed ->
        stale(state)
    end
  end

  defp choose_source(state, {:file_tree, target}, {:file_tree, action}, _snapshot),
    do: GuiActionHandler.dispatch(state, %{target | intent: action})

  defp choose_source(state, {:home, _item_id, _target} = source, {:home, action}, snapshot) do
    if source_current?(state, source, snapshot),
      do: perform_home(state, source, action),
      else: stale(state)
  end

  defp choose_source(
         state,
         {:inline_object, buffer, object_id},
         {:inline_object, action},
         _snapshot
       ) do
    case state.workspace.agent_ui do
      %{panel: %{prompt_buffer: ^buffer}} ->
        MingaEditor.Agent.InlineObjects.run(state, object_id, action)

      _replaced ->
        stale(state)
    end
  end

  defp choose_source(
         state,
         {:fold, window, generation, line, buffer, version},
         {:fold, :toggle},
         snapshot
       ) do
    case Target.resolve(state, {:window, window, generation}) do
      {:ok, {:window, %Window{content: {:buffer, ^buffer}}}} ->
        if file_revision_current?(buffer, version, snapshot),
          do: Folding.execute_at_line(state, window, line),
          else: stale(state)

      _gone ->
        stale(state)
    end
  end

  defp choose_source(state, source, action, snapshot) do
    if source_current?(state, source, snapshot),
      do: perform(state, source, action, snapshot),
      else: stale(state)
  end

  @spec tree_path_action(
          State.t(),
          :copy_path | :copy_relative | :reveal | :terminal,
          String.t(),
          String.t(),
          boolean()
        ) :: State.t()
  defp tree_path_action(state, action, root, path, _dir?)
       when action in [:copy_path, :copy_relative] do
    value = if action == :copy_path, do: path, else: Path.relative_to(path, root)
    Minga.Clipboard.write_async(value)
    state
  end

  defp tree_path_action(state, action, _root, path, dir?) do
    path = if action == :terminal and not dir?, do: Path.dirname(path), else: path

    if Capabilities.gui?(state.frontend.capabilities) and state.frontend.port_manager do
      Frontend.send_commands(state.frontend.port_manager, [
        Protocol.encode_file_location_action(action, path)
      ])
    end

    state
  end

  @spec available?(State.t()) :: boolean()
  defp available?(%State{} = state), do: FocusOwner.exclusive_modal(state) == :none

  @spec file_selection(State.t(), ActMenu.file_source(), non_neg_integer()) ::
          {Minga.Buffer.Process.review_selection(), PendingKeep.continuation(), ActMenu.source()}
  defp file_selection(
         %State{workspace: %{editing: %{mode: :visual, mode_state: %VisualState{} = visual}}},
         source,
         sequence
       ) do
    {_, _, version, cursor} = source

    selection = {:visual, visual.visual_type, visual.visual_anchor, cursor, {version, sequence}}
    {selection, {:visual, visual, cursor}, {:selection, source, visual}}
  end

  defp file_selection(_state, source, _sequence),
    do: {{:cursor, 1}, :notice, {:file, source}}

  @spec open_review(
          State.t(),
          Model.anchor() | nil,
          ActMenu.file_source(),
          {:ok, Minga.Buffer.Process.review_target(), UndoHistory.review_scope(), pos_integer(),
           BufferProcess.review_extent()},
          PendingKeep.continuation(),
          TextSnapshot.identity() | nil
        ) :: State.t()
  defp open_review(
         state,
         anchor,
         {_, buffer, _, _} = file,
         {:ok, target, scope, count, {extent, selection_extent, reversal}},
         continuation,
         snapshot
       ) do
    # The target already owns the whole history decision. At a twist, its
    # several underlying units are one visible action and one receipt.
    count = if continuation == :notice, do: 1, else: count
    owner_label = review_owner_label(state, buffer, scope)
    {subject, changes} = review_subject(count, owner_label)
    selection? = not is_nil(selection_extent)
    section = if selection?, do: "This selection", else: "This change"
    title = review_title(subject, extent, selection_extent, count)

    exact_shortcuts? = direct_review_target?(file, target, continuation, snapshot)

    keep_hint =
      if exact_shortcuts?, do: InFileReview.source_key(state, :keep_minga_change), else: ""

    reject_hint =
      if exact_shortcuts?, do: InFileReview.source_key(state, :reject_minga_change), else: ""

    lead = [
      {section, "y", "Keep #{changes}", keep_hint, keep_consequence(extent, reversal, selection?),
       false, {:review, :keep}},
      {section, "n", "Reject #{changes}", reject_hint, reject_consequence(reversal, selection?),
       true, {:review, :reject}}
    ]

    source = {:review, file, target, count, continuation}
    rows = review_rows(state, file, scope, continuation, section)

    menu =
      ActMenu.new(title, :minga, anchor, source, lead, rows)
      |> ActMenu.with_file_snapshot(snapshot)

    replace(state, menu)
  end

  @spec direct_review_target?(
          ActMenu.file_source(),
          BufferProcess.review_target(),
          PendingKeep.continuation(),
          TextSnapshot.identity() | nil
        ) :: boolean()
  defp direct_review_target?(
         {_, buffer, version, cursor},
         target,
         {:visual, visual, _},
         {_, version, sequence}
       ) do
    case Buffer.prepare_review(
           buffer,
           {:visual, visual.visual_type, visual.visual_anchor, cursor, {version, sequence}}
         ) do
      {:ok, direct, _, _} -> BufferProcess.same_review_target?(direct, target)
      _ -> false
    end
  end

  defp direct_review_target?(_file, _target, {:visual, _visual, _}, _snapshot), do: false

  defp direct_review_target?({_, buffer, _, cursor}, target, :notice, _snapshot) do
    if Buffer.cursor(buffer) == cursor do
      case Buffer.prepare_review(buffer, {:cursor, 1}) do
        {:ok, direct, _, _} -> BufferProcess.same_review_target?(direct, target)
        _ -> false
      end
    else
      false
    end
  end

  @spec review_owner_label(State.t(), pid(), UndoHistory.review_scope()) :: String.t() | nil
  defp review_owner_label(state, buffer, {:minga, task_id}) when is_binary(task_id) do
    if multiple_agents_in_buffer?(buffer) do
      label =
        state.agent_connection.tasks
        |> Tasks.title_for(task_id)
        |> AgentLabel.short()

      if label == "Minga", do: nil, else: label
    end
  end

  defp review_owner_label(_state, _buffer, _scope), do: nil

  @spec multiple_agents_in_buffer?(pid()) :: boolean()
  defp multiple_agents_in_buffer?(buffer) do
    %{minga_cursors: cursors, pending_task_ids: pending_ids} =
      Buffer.render_snapshot(buffer, 0, 0)

    distinct =
      Enum.reduce(cursors, MapSet.new(pending_ids), fn {id, _pos}, acc ->
        MapSet.put(acc, id)
      end)

    MapSet.size(distinct) >= 2
  catch
    :exit, _gone -> false
  end

  @spec review_subject(pos_integer(), String.t() | nil) :: {String.t(), String.t()}
  defp review_subject(1, nil), do: {"Minga’s change", "change"}
  defp review_subject(count, nil), do: {"#{count} Minga changes", "#{count} changes"}
  defp review_subject(1, label), do: {"Minga · #{label}", "change"}

  defp review_subject(count, label),
    do: {"Minga · #{label} · #{count} changes", "#{count} changes"}

  @spec review_size(ReviewRibbon.extent()) :: String.t()
  defp review_size({:lines, 1}), do: " · 1 line"
  defp review_size({:lines, lines}), do: " · #{lines} lines"
  defp review_size({:removed_bytes, 1}), do: " · 1 byte removed"
  defp review_size({:removed_bytes, bytes}), do: " · #{bytes} bytes removed"
  defp review_size(:none), do: ""

  @spec review_title(
          String.t(),
          ReviewRibbon.extent(),
          BufferProcess.selection_extent() | nil,
          pos_integer()
        ) ::
          String.t()
  defp review_title(subject, extent, nil, _count),
    do: "○ " <> subject <> review_size(extent) <> " · unreviewed"

  defp review_title(_subject, _extent, {selected_lines, your_lines}, count) do
    changes = if count == 1, do: "1 whole Minga change", else: "#{count} whole Minga changes"
    "○ Selection · #{line_count(selected_lines)} · #{changes} · #{your_lines} of your lines"
  end

  @spec keep_consequence(
          ReviewRibbon.extent(),
          Minga.Buffer.Provenance.reversal_extent() | :blocked,
          boolean()
        ) :: String.t()
  defp keep_consequence({:lines, lines}, {removed, 0, _}, false) when removed > 0,
    do: "Accept added text on #{line_count(lines)}"

  defp keep_consequence({:lines, lines}, {_, _, true}, false),
    do: "Accept replacement on #{line_count(lines)}"

  defp keep_consequence({:lines, lines}, reversal, _selection?) do
    detail = "Accept Minga text on #{line_count(lines)}"

    if match?({_, restored, _} when restored > 0, reversal),
      do: detail <> "; leave removals",
      else: detail
  end

  defp keep_consequence({:removed_bytes, bytes}, _reversal, _selection?),
    do: "Leave #{byte_count(bytes)} removed"

  defp keep_consequence(:none, _reversal, _selection?), do: "Keep current text"

  @spec reject_consequence(Minga.Buffer.Provenance.reversal_extent() | :blocked, boolean()) ::
          String.t()
  defp reject_consequence(:blocked, _selection?), do: "Blocked by overlapping edits"

  defp reject_consequence(reversal, selection?) do
    detail =
      case reversal do
        {removed, restored, _} when removed > 0 and restored > 0 ->
          "Remove Minga text; restore #{byte_count(restored)}"

        {removed, 0, _} when removed > 0 ->
          "Remove Minga text"

        {0, restored, _} when restored > 0 ->
          "Restore #{byte_count(restored)}"

        {0, 0, _} ->
          "Undo Minga’s change only"
      end

    if selection?, do: detail <> "; your edits stay", else: detail
  end

  @spec line_count(pos_integer()) :: String.t()
  defp line_count(1), do: "1 line"
  defp line_count(lines), do: "#{lines} lines"

  @spec byte_count(pos_integer()) :: String.t()
  defp byte_count(1), do: "1 byte"
  defp byte_count(bytes), do: "#{bytes} bytes"

  @spec review_rows(
          State.t(),
          ActMenu.file_source(),
          UndoHistory.review_scope(),
          PendingKeep.continuation(),
          String.t()
        ) :: [ActMenu.choice()]
  defp review_rows(state, {_, buffer, _, _}, scope, continuation, section) do
    rows = [{section, "=", "Show diff", "", "", false, {:review, :preview}}]

    conversation =
      case scope do
        {:minga, task} when is_binary(task) ->
          # The global chord toggles the remembered split and focuses input;
          # this action unconditionally opens the captured task at its transcript.
          [{section, "o", "Open agent", "", "", false, {:review, {:conversation, task}}}]

        _multiple ->
          []
      end

    selection? = match?({:visual, _, _}, continuation)
    selection = if selection?, do: selection_rows(state, buffer, true), else: []

    file_rows =
      case Buffer.file_path(buffer) do
        path when is_binary(path) ->
          [
            {"This file", "l", "Copy file:line link", "", "", false, {:review, :copy_link}},
            attach_file_diagnostics(state)
          ] ++ if(selection?, do: [], else: blame_rows(state, buffer, "b"))

        nil ->
          []
      end

    minga =
      if selection?,
        do: [],
        else: [
          {"Anywhere", "a", "Ask Minga about this", InFileReview.source_key(state, :inline_ask),
           "", false, {:review, :ask}}
        ]

    rows ++ conversation ++ selection ++ file_rows ++ minga
  end

  @spec show_file(
          State.t(),
          Model.anchor() | nil,
          ActMenu.source(),
          pid(),
          CursorContext.t(),
          BufferProcess.selection_extent() | nil
        ) :: State.t()
  defp show_file(state, anchor, source, buffer, cursor, selection_extent \\ nil) do
    selection? = match?({:selection, _, _}, source)

    title =
      case selection_extent do
        {lines, yours} ->
          "Selection · #{line_count(lines)} · 0 whole Minga changes · #{yours} of your lines"

        nil ->
          if is_binary(cursor.file_path), do: Path.basename(cursor.file_path), else: "Editor"
      end

    language_server? = is_binary(cursor.file_path) and SyncServer.clients_for_buffer(buffer) != []
    diagnostic = at_cursor_diagnostic(cursor)
    ask = {"Anywhere", "?", "Ask Minga about this", "SPC a ?", "", false, {:command, :inline_ask}}
    {role, lead, more} = file_lead(selection?, language_server?, diagnostic, ask)

    editing =
      if selection? do
        [
          {"This file", "b", "Attach buffer to Agent draft", "SPC a x b", "", false,
           {:command, :agent_attach_buffer}}
        ]
      else
        [
          {"This file", "s", "Select all", "", "", false, {:command, :select_all}},
          {"This file", "b", "Attach buffer to Agent draft", "SPC a x b", "", false,
           {:command, :agent_attach_buffer}}
        ] ++
          if Buffer.read_only?(buffer) do
            []
          else
            [
              {"This file", "p", "Paste", "p", "", false, {:clipboard, :paste}},
              {"This file", "t", "Toggle comment", "gcc", "", false,
               {:command, :toggle_comment_line}},
              {"This file", "m", "Format document", "SPC c f", "", false,
               {:command, :format_buffer}}
            ]
          end
      end

    editing =
      if is_binary(cursor.file_path),
        do: [attach_file_diagnostics(state) | editing],
        else: editing

    links =
      if language_server? and not selection? do
        [
          {"At the cursor", "g", "Go to definition", "SPC c d", "", false,
           {:command, :goto_definition}},
          {"At the cursor", "e", "Peek definition", "", "", false, {:command, :peek_definition}},
          {"At the cursor", "r", "Find references", "SPC c D", "", false,
           {:command, :find_references}},
          {"At the cursor", "R", "Rename symbol", "SPC c r", "Changes references to this symbol",
           true, {:command, :rename_symbol}}
        ]
      else
        []
      end

    selection = if selection?, do: selection_rows(state, buffer, false), else: []
    blame = if selection?, do: [], else: blame_rows(state, buffer, "B")

    replace(
      state,
      ActMenu.new(
        title,
        role,
        anchor,
        source,
        lead,
        selection ++ links ++ editing ++ blame ++ more
      )
      |> ActMenu.with_file_snapshot(CursorContext.identity(cursor))
    )
  end

  @spec file_lead(boolean(), boolean(), Diagnostic.t() | nil, ActMenu.choice()) ::
          {Model.role(), [ActMenu.choice()], [ActMenu.choice()]}
  defp file_lead(true, _server, _diagnostic, _ask),
    do:
      {:neutral, [{"This selection", "C", "Copy selection", "y", "", false, {:clipboard, :copy}}],
       []}

  defp file_lead(false, true, diagnostic, ask) do
    case diagnostic do
      %Diagnostic{message: message, severity: severity} ->
        role = if severity == :error, do: :failure, else: :neutral
        detail = String.slice(message, 0, 160)

        {role,
         [{"This diagnostic", "f", "Fix", "SPC c a", detail, false, {:command, :code_action}}],
         [ask]}

      nil ->
        {:neutral,
         [{"This file", "f", "Code actions", "SPC c a", "", false, {:command, :code_action}}],
         [ask]}
    end
  end

  defp file_lead(false, false, _diagnostic, ask), do: {:neutral, [ask], []}

  @spec selection_rows(State.t(), pid(), boolean()) :: [ActMenu.choice()]
  defp selection_rows(state, buffer, copy?) do
    copy =
      if copy?,
        do: [{"This selection", "C", "Copy selection", "y", "", false, {:clipboard, :copy}}],
        else: []

    ask =
      {"This selection", "a", "Ask Minga about selection",
       InFileReview.source_key(state, :inline_ask), "", false, {:command, :inline_ask}}

    attach =
      {"This selection", "A", "Attach selection to Agent draft", "", "", false,
       {:command, :agent_attach_selection}}

    mutable =
      if Buffer.read_only?(buffer) do
        []
      else
        [
          {"This selection", "e", "Rewrite selection",
           InFileReview.source_key(state, :inline_edit), "", false, {:command, :inline_edit}},
          {"This selection", "c", "Comment", "gc", "", false,
           {:command, :comment_visual_selection}},
          {"This selection", "f", "Format selection", "=", "Reindent selected lines", false,
           {:command, :reindent_visual_selection}}
        ]
      end

    cut =
      if not copy? and not Buffer.read_only?(buffer),
        do: [
          {"This selection", "x", "Cut selection", "d", "Removes the selected text", true,
           {:clipboard, :cut}}
        ],
        else: []

    [ask] ++ mutable ++ copy ++ [attach] ++ cut
  end

  @spec blame_rows(State.t(), pid(), String.t()) :: [ActMenu.choice()]
  defp blame_rows(state, buffer, key) do
    if Minga.Git.Tracker.tracked?(buffer) and
         match?({:ok, _}, Minga.Command.lookup(:git_blame_line)) do
      [
        {"This file", key, "Blame this line", InFileReview.source_key(state, :git_blame_line), "",
         false, {:command, :git_blame_line}}
      ]
    else
      []
    end
  end

  @spec attach_file_diagnostics(State.t()) :: ActMenu.choice()
  defp attach_file_diagnostics(state) do
    {"This file", "d", "Attach file diagnostics to Agent draft",
     InFileReview.source_key(state, :agent_attach_diagnostics), "", false,
     :attach_file_diagnostics}
  end

  @spec at_cursor_diagnostic(CursorContext.t()) :: Diagnostic.t() | nil
  defp at_cursor_diagnostic(%CursorContext{file_path: nil}), do: nil

  defp at_cursor_diagnostic(%CursorContext{file_path: path, line: line, line_text: text} = cursor) do
    point = CursorContext.position(cursor)

    path
    |> SyncServer.path_to_uri()
    |> Diagnostics.for_uri()
    |> Enum.find(fn diagnostic ->
      %{start_line: first, end_line: last} = diagnostic.range

      first <= line and last >= line and
        (first < line or Diagnostic.start_position(diagnostic, text) <= point) and
        (last > line or Diagnostic.end_position(diagnostic, text) >= point)
    end)
  end

  @spec source_current?(State.t(), ActMenu.source(), TextSnapshot.identity() | nil) ::
          boolean()
  defp source_current?(
         state,
         {:review, {_, buffer, version, _} = file, target, _count, :notice},
         {_, version, sequence} = snapshot
       ),
       do:
         file_current?(state, file, snapshot) and
           Buffer.review_offer_current(buffer, {version, sequence}, target) == :ok

  defp source_current?(
         state,
         {:review, {_, buffer, version, _} = file, target, _count, {:visual, visual, _cursor}},
         {_, version, sequence} = snapshot
       ),
       do:
         source_current?(state, {:selection, file, visual}, snapshot) and
           Buffer.review_offer_current(buffer, {version, sequence}, target) == :ok

  defp source_current?(state, {:selection, {_, buffer, _, cursor} = file, visual}, snapshot),
    do:
      file_current?(state, file, snapshot) and state.workspace.editing.mode == :visual and
        state.workspace.editing.mode_state == visual and Buffer.cursor(buffer) == cursor

  defp source_current?(state, {:file, {_, buffer, _, cursor} = file}, snapshot),
    do: file_current?(state, file, snapshot) and Buffer.cursor(buffer) == cursor

  defp source_current?(state, {:home, item_id, target}, _snapshot) do
    EmptyStateBuilder.home_actionable?(state) and
      home_target_matches?(target, resolve_home_target(state, item_id))
  end

  defp source_current?(state, {:diagnostics_drawer, offer_id, row_id}, _snapshot),
    do: DiagnosticsDrawerWorkflow.act_source_current?(state, offer_id, row_id)

  defp source_current?(state, {:quickfix_drawer, list_id, index, entry}, _snapshot),
    do: QuickfixDrawerWorkflow.act_source_current?(state, list_id, index, entry)

  defp source_current?(state, {:extensions_drawer, offer, row_id, name, group}, _snapshot),
    do: ExtensionsDrawerWorkflow.act_source_current?(state, offer, row_id, name, group)

  defp source_current?(state, {:output_drawer, offer, stream_instance, row_id}, _snapshot),
    do: OutputDrawerWorkflow.act_source_current?(state, offer, stream_instance, row_id)

  defp source_current?(_state, _source, _snapshot), do: false

  @spec home_target_matches?(ActMenu.home_target(), ActMenu.home_target() | nil) :: boolean()
  defp home_target_matches?({:project, root}, {:project, root}), do: true
  defp home_target_matches?({:file, abs_path, rel_path}, {:file, abs_path, rel_path}), do: true

  defp home_target_matches?({:chat, expected}, {:chat, actual}) do
    expected.session_id == actual.session_id and
      expected.cross_project? == actual.cross_project? and
      expected.unreviewed? == actual.unreviewed? and
      expected.archived? == actual.archived?
  end

  defp home_target_matches?(_expected, _actual), do: false

  @spec perform_home(State.t(), {:home, String.t(), ActMenu.home_target()}, atom()) :: State.t()
  defp perform_home(state, {:home, _item_id, {:project, root}}, :open),
    do: LaunchpadCommands.open_project(state, root)

  defp perform_home(state, {:home, _item_id, {:project, root}}, action)
       when action in [:copy_path, :reveal, :terminal, :remove],
       do: ProjectSource.run_project_action(action, root, state)

  defp perform_home(state, {:home, _item_id, {:file, abs_path, _rel}}, :open),
    do: Commands.execute(state, {:execute_ex_command, {:edit, abs_path}})

  defp perform_home(state, {:home, _item_id, {:file, abs_path, _rel}}, :open_split) do
    state
    |> PickerSource.split_vertical_focused()
    |> BufferRegistry.open_path_in_focused_window(abs_path)
  end

  defp perform_home(state, {:home, _item_id, {:file, abs_path, _rel}}, :toggle_pin),
    do: PinWorkflow.toggle(state, abs_path)

  defp perform_home(state, {:home, _item_id, {:file, abs_path, _rel}}, :copy_path) do
    Clipboard.write_async(abs_path)
    NoticeWorkflow.publish(state, "Copied #{abs_path}")
  end

  defp perform_home(state, {:home, _item_id, {:file, _abs_path, rel_path}}, :copy_relative)
       when is_binary(rel_path) do
    Clipboard.write_async(rel_path)
    NoticeWorkflow.publish(state, "Copied #{rel_path}")
  end

  defp perform_home(state, {:home, _item_id, {:file, abs_path, _rel}}, :reveal),
    do: ProjectSource.run_project_action(:reveal, abs_path, state)

  defp perform_home(state, {:home, _item_id, {:chat, session_meta}}, action),
    do: SessionsSidebarWorkflow.run_session_action(state, session_meta, action)

  defp perform_home(state, _source, _action), do: state

  @spec file_current?(State.t(), ActMenu.file_source(), TextSnapshot.identity() | nil) ::
          boolean()
  defp file_current?(state, {window, buffer, version, _cursor}, snapshot) do
    case SessionState.active_window_struct(state.workspace) do
      %Window{id: ^window, content: {:buffer, ^buffer}} ->
        file_revision_current?(buffer, version, snapshot)

      _retargeted ->
        false
    end
  end

  @spec file_revision_current?(pid(), non_neg_integer(), TextSnapshot.identity() | nil) ::
          boolean()
  defp file_revision_current?(buffer, version, {_, version, _} = snapshot),
    do: Buffer.file_sync_revision(buffer) == snapshot

  defp file_revision_current?(_buffer, _version, _missing), do: false

  @doc "Applies a confirmed rejection only if the exact selection still exists."
  @spec confirm_review_reject(State.t(), ActMenu.source(), TextSnapshot.identity() | nil) ::
          State.t()
  def confirm_review_reject(
        state,
        {:review, {_, buffer, _, _}, target, count, continuation} = source,
        {_, _, _} = snapshot
      ) do
    if source_current?(state, source, snapshot) do
      MingaEditor.Shell.Traditional.RejectWorkflow.reject_offer(
        state,
        buffer,
        target,
        count,
        continuation
      )
    else
      stale(state)
    end
  catch
    :exit, _gone -> stale(state)
  end

  def confirm_review_reject(state, _source, _missing_snapshot), do: stale(state)

  @spec perform(State.t(), ActMenu.source(), ActMenu.action(), TextSnapshot.identity() | nil) ::
          State.t()
  defp perform(
         state,
         {:review, _file, _target, count, {:visual, _, _}} = source,
         {:review, :reject},
         snapshot
       )
       when count > 1 do
    PromptUI.open(state, RejectReviewSelection,
      kind: :confirm,
      label: "Reject #{count} Minga changes? Your edits stay.",
      context: %{review: source, snapshot: snapshot}
    )
  end

  defp perform(
         state,
         {:review, {_, buffer, _, _}, target, count, continuation},
         {:review, :keep},
         _snapshot
       ),
       do: InFileReview.decide_offer(state, buffer, target, :keep, count, continuation)

  defp perform(
         state,
         {:review, {_, buffer, _, _}, target, count, continuation},
         {:review, :reject},
         _snapshot
       ),
       do:
         MingaEditor.Shell.Traditional.RejectWorkflow.reject_offer(
           state,
           buffer,
           target,
           count,
           continuation
         )

  defp perform(state, {:review, file, target, _, _}, {:review, :preview}, snapshot),
    do: ActMenuReviewDiff.open(state, file, target, snapshot)

  defp perform(
         state,
         {:review, {_, buffer, _, {line, column}}, _, _, _},
         {:review, :copy_link},
         _snapshot
       ) do
    case Buffer.file_path(buffer) do
      path when is_binary(path) ->
        Minga.Clipboard.write_async("#{path}:#{line + 1}:#{column + 1}")
        NoticeWorkflow.publish(state, "Copied file:line link")

      nil ->
        stale(state)
    end
  end

  defp perform(state, {:review, file, _, _, continuation}, {:review, action}, snapshot) do
    case review_position(file, continuation, snapshot) do
      :ok ->
        case action do
          :ask -> MingaEditor.dispatch_command(state, :inline_ask)
          {:conversation, task} -> AgentCommands.open_session(state, task)
        end

      :stale ->
        stale(state)
    end
  end

  defp perform(state, {:review, {_, buffer, _, _}, _, _, _}, :attach_file_diagnostics, _snapshot),
    do: DiagnosticAttachmentSource.open_buffer(state, buffer)

  defp perform(state, {:selection, {_, buffer, _, _}, _}, :attach_file_diagnostics, _snapshot),
    do: DiagnosticAttachmentSource.open_buffer(state, buffer)

  defp perform(state, {:file, {_, buffer, _, _}}, :attach_file_diagnostics, _snapshot),
    do: DiagnosticAttachmentSource.open_buffer(state, buffer)

  defp perform(
         state,
         {:review, file, _, _, continuation},
         {:command, :git_blame_line},
         snapshot
       ) do
    case review_position(file, continuation, snapshot) do
      :ok -> MingaEditor.dispatch_command(state, :git_blame_line)
      :stale -> stale(state)
    end
  end

  defp perform(state, _source, {:command, command}, _snapshot)
       when command in [:comment_visual_selection, :reindent_visual_selection] do
    visual = state.workspace.editing.mode_state
    next = MingaEditor.dispatch_command(state, command)

    # Reindent's parser replies must still see the Visual state that issued them.
    if Ordered.waiting?(next) do
      tab_id = active_tab_id(state)

      Ordered.on_settle(next, fn state, _outcome ->
        finish_selection_action(state, tab_id, visual)
      end)
    else
      finish_selection_action(next, visual)
    end
  end

  defp perform(state, _source, {:command, command}, _snapshot),
    do: MingaEditor.dispatch_command(state, command)

  defp perform(state, _source, {:clipboard, :cut}, _snapshot),
    do: Editing.execute(state, :cmd_cut)

  defp perform(state, _source, {:clipboard, :copy}, _snapshot),
    do: Editing.execute(state, :cmd_copy)

  defp perform(state, _source, {:clipboard, :paste}, _snapshot) do
    case Minga.Clipboard.read(state.interaction.clipboard_server) do
      text when is_binary(text) and text != "" -> Router.route_paste(state, text)
      _ -> NoticeWorkflow.publish(state, "The clipboard has no text")
    end
  end

  defp perform(
         state,
         {:diagnostics_drawer, offer_id, row_id},
         {:diagnostics_drawer, action},
         _snapshot
       ),
       do: DiagnosticsDrawerWorkflow.run_act_menu_action(state, offer_id, row_id, action)

  defp perform(
         state,
         {:quickfix_drawer, list_id, index, entry},
         {:quickfix_drawer, action},
         _snapshot
       ),
       do: QuickfixDrawerWorkflow.run_act_menu_action(state, list_id, index, entry, action)

  defp perform(
         state,
         {:extensions_drawer, offer, row_id, name, _group},
         {:extensions_drawer, action},
         _snapshot
       ),
       do: ExtensionsDrawerWorkflow.run_act_menu_action(state, offer, row_id, name, action)

  defp perform(
         state,
         {:output_drawer, offer, stream_instance, row_id},
         {:output_drawer, action},
         _snapshot
       ),
       do: OutputDrawerWorkflow.run_act_menu_action(state, offer, stream_instance, row_id, action)

  @spec finish_selection_action(State.t(), Tab.id() | nil, Minga.Mode.state()) :: State.t()
  defp finish_selection_action(state, tab_id, visual) do
    if active_tab_id(state) == tab_id,
      do: finish_selection_action(state, visual),
      else: finish_saved_selection(state, tab_id, visual)
  end

  @spec finish_selection_action(State.t(), Minga.Mode.state()) :: State.t()
  defp finish_selection_action(
         %{workspace: %{editing: %{mode: :visual, mode_state: visual}} = workspace} = state,
         visual
       ),
       do: %{state | workspace: SessionState.transition_mode(workspace, :normal)}

  defp finish_selection_action(state, _visual), do: state

  @spec active_tab_id(State.t()) :: Tab.id() | nil
  defp active_tab_id(state) do
    case Runtime.active_tab(state.shell_runtime) do
      %Tab{id: id} -> id
      nil -> nil
    end
  end

  @spec finish_saved_selection(State.t(), Tab.id() | nil, Minga.Mode.state()) :: State.t()
  defp finish_saved_selection(state, tab_id, visual) when is_integer(tab_id) do
    with %ShellState{tab_bar: %TabBar{} = tab_bar} = shell <- Runtime.state(state.shell_runtime),
         %Tab{
           context:
             %TabContext{editing: %VimState{mode: :visual, mode_state: ^visual} = vim} = context
         } <-
           TabBar.get(tab_bar, tab_id) do
      context = TabContext.put_fields(context, editing: VimState.transition(vim, :normal))
      shell = ShellState.install_tab_bar(shell, TabBar.update_context(tab_bar, tab_id, context))
      %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell)}
    else
      _closed_or_changed -> state
    end
  end

  defp finish_saved_selection(state, nil, _visual), do: state

  @spec review_position(
          ActMenu.file_source(),
          PendingKeep.continuation(),
          TextSnapshot.identity() | nil
        ) :: :ok | :stale
  defp review_position(_file, {:visual, _, _}, _snapshot), do: :ok

  defp review_position({_, buffer, version, position}, _continuation, {_, version, _} = snapshot) do
    case Buffer.move_to_if_snapshot(buffer, snapshot, position) do
      {:ok, _position} -> :ok
      {:error, _stale} -> :stale
    end
  end

  defp review_position({_, _buffer, _version, _position}, _continuation, _missing), do: :stale

  @spec stale(State.t()) :: State.t()
  defp stale(state),
    do: NoticeWorkflow.publish(state, "The target changed. Open the act menu again.")

  @spec approval_menu_title(MingaAgent.ToolApproval.Public.t()) :: String.t()
  defp approval_menu_title(%{name: "move_to_project", preview: preview, offer: offer}) do
    case offer.access_lines do
      [_ | _] = lines ->
        "Needs you · " <> Enum.join(lines, " · ")

      [] ->
        case preview.move_status do
          :create -> "Needs you · #{preview.summary} · Will create and initialize with git init"
          :existing -> "Needs you · #{preview.summary} · Existing directory"
          :refused -> "Needs you · #{preview.summary} · Refused destination"
          nil -> "Needs you · #{preview.summary}"
        end
    end
  end

  defp approval_menu_title(%{offer: %{access_lines: [_ | _] = lines}}),
    do: "Needs you · " <> Enum.join(lines, " · ")

  defp approval_menu_title(_approval), do: "Needs you · Tool approval"

  @doc """
  The act menu rows for an approval card, from the decisions its offer shows: allow once and deny lead, and the trust choices follow, each with the key the card shows and what it allows. `tag` wraps each decision for the menu that runs it.
  """
  @spec approval_choices(MingaAgent.ToolApproval.Offer.t(), atom()) :: {[tuple()], [tuple()]}
  def approval_choices(%MingaAgent.ToolApproval.Offer{actions: actions}, tag) do
    {lead, trust} = Enum.split_with(actions, &(&1.decision in [:approve, :reject]))

    {Enum.map(lead, &approval_choice(&1, tag)), Enum.map(trust, &approval_choice(&1, tag))}
  end

  @spec approval_choice(map(), atom()) :: tuple()
  defp approval_choice(%{key: key, decision: decision, label: label}, tag) do
    {approval_group(decision), key, label, key, approval_effect(decision), decision != :approve,
     {tag, decision}}
  end

  @spec approval_group(atom()) :: String.t()
  defp approval_group(decision) when decision in [:approve, :reject], do: "This request"

  defp approval_group(decision) when decision in [:approve_session, :approve_turn],
    do: "This tool"

  defp approval_group(_rule_decision), do: "Commands like this"

  @spec approval_effect(atom()) :: String.t()
  defp approval_effect(:approve), do: "Runs this tool call once"
  defp approval_effect(:reject), do: "Does not run this tool call"
  defp approval_effect(:approve_turn), do: "Allows future calls in this turn"
  defp approval_effect(:approve_session), do: "Allows future calls in this session"

  defp approval_effect(:approve_rule_session),
    do: "Runs commands like this without asking until the session ends"

  defp approval_effect(:approve_rule_project),
    do: "Runs commands like this without asking in every session in this project"

  @spec resolve_home_target(State.t(), String.t()) :: ActMenu.home_target() | nil
  defp resolve_home_target(%State{workspace: %{launchpad: %Launchpad{} = home}} = state, item_id)
       when is_binary(item_id) do
    chat_ids = EmptyStateBuilder.retained_chat_ids(state)
    home = Launchpad.put_git_status_available(home, Launchpad.git_status_available?(state))

    if item_id in Launchpad.item_ids(home, chat_ids) do
      do_resolve_home_target(state, home, item_id)
    else
      nil
    end
  end

  defp resolve_home_target(_state, _item_id), do: nil

  @spec do_resolve_home_target(State.t(), Launchpad.t(), String.t()) ::
          ActMenu.home_target() | nil
  defp do_resolve_home_target(_state, home, "project-" <> _ = item_id) do
    case Launchpad.activation(home, item_id) do
      {:open_project, root} when is_binary(root) -> {:project, root}
      _other -> nil
    end
  end

  defp do_resolve_home_target(_state, home, "recent-" <> _ = item_id) do
    case Launchpad.activation(home, item_id) do
      {:edit, abs_path} when is_binary(abs_path) ->
        {:file, abs_path, home_relative_path(home, abs_path)}

      _other ->
        nil
    end
  end

  defp do_resolve_home_target(state, home, "task-" <> conv_id) when byte_size(conv_id) > 0 do
    %{agent_connection: %{tasks: tasks}, conversations: conversations} = state

    case Enum.find(Launchpad.tasks(tasks, conversations, home), &match?({^conv_id, _, _}, &1)) do
      {^conv_id, %TaskEntry{} = entry, conv_root} ->
        {:chat, home_chat_meta(state, home, conv_id, entry, conv_root)}

      nil ->
        nil
    end
  end

  defp do_resolve_home_target(_state, _home, _item_id), do: nil

  @spec home_relative_path(Launchpad.t(), String.t()) :: String.t() | nil
  defp home_relative_path(%Launchpad{place: place, root: root}, abs_path)
       when place in [:project, :folder] and is_binary(root) and root != "" do
    rel = Path.relative_to(abs_path, root)
    if rel != abs_path and not String.starts_with?(rel, ".."), do: rel, else: nil
  end

  defp home_relative_path(_home, _abs_path), do: nil

  @spec home_project_choices(State.t()) :: {[ActMenu.choice()], [ActMenu.choice()]}
  defp home_project_choices(state) do
    caps = state.frontend.capabilities
    file_location_actions? = Capabilities.supports_file_location_actions?(caps)
    os_type = if caps.platform == :macos, do: {:unix, :darwin}, else: {:unix, :linux}

    lead = [{"This project", "↩", "Open project", "↩", "", false, {:home, :open}}]

    rows =
      ProjectSource.project_actions(
        file_location_actions?: file_location_actions?,
        os_type: os_type
      )
      |> Enum.reject(fn {_label, action} -> action in [:switch, :open_home] end)
      |> Enum.map(fn {label, action} ->
        {key, destructive?} = home_project_action_meta(action)
        {"This project", key, label, "", "", destructive?, {:home, action}}
      end)

    {lead, rows}
  end

  @spec home_project_action_meta(atom()) :: {String.t(), boolean()}
  defp home_project_action_meta(:copy_path), do: {"p", false}
  defp home_project_action_meta(:reveal), do: {"v", false}
  defp home_project_action_meta(:terminal), do: {"t", false}
  defp home_project_action_meta(:remove), do: {"x", true}
  defp home_project_action_meta(_action), do: {"", false}

  @spec home_file_choices(State.t(), String.t(), String.t() | nil) ::
          {[ActMenu.choice()], [ActMenu.choice()]}
  defp home_file_choices(state, abs_path, rel_path) do
    lead = [{"This file", "↩", "Open", "↩", "", false, {:home, :open}}]
    pinned? = home_file_pinned?(state, abs_path)
    pin_label = if pinned?, do: "Unpin", else: "Pin"

    base = [
      {"This file", "s", "Open in split", "", "", false, {:home, :open_split}},
      {"This file", "i", pin_label, "", "", false, {:home, :toggle_pin}},
      {"This file", "p", "Copy path", "", "", false, {:home, :copy_path}}
    ]

    relative =
      if is_binary(rel_path),
        do: [{"This file", "l", "Copy relative path", "", "", false, {:home, :copy_relative}}],
        else: []

    native =
      case reveal_label(state.frontend.capabilities) do
        nil -> []
        label -> [{"This file", "v", label, "", "", false, {:home, :reveal}}]
      end

    {lead, base ++ relative ++ native}
  end

  @spec home_file_pinned?(State.t(), String.t()) :: boolean()
  defp home_file_pinned?(%State{pins: %Pins{} = pins}, abs_path) do
    canonical =
      case Root.canonical_path(abs_path) do
        {:ok, path} -> path
        {:error, _reason} -> Path.expand(abs_path)
      end

    Pins.pinned?(pins, canonical) or Pins.pinned?(pins, abs_path)
  end

  @spec home_chat_meta(State.t(), Launchpad.t(), String.t(), TaskEntry.t(), String.t() | nil) ::
          map()
  defp home_chat_meta(state, home, conv_id, %TaskEntry{} = entry, conv_root) do
    cross? = home_chat_cross_project?(state, home, conv_root)

    project =
      if is_binary(conv_root) and conv_root != "", do: Path.basename(conv_root), else: "Scratch"

    %{
      key: "session:#{conv_id}",
      session_id: conv_id,
      pid: entry.pid,
      title: TaskEntry.title(entry),
      project: project,
      project_path: conv_root,
      cross_project?: cross?,
      archived?: home_chat_archived?(conv_id),
      unreviewed?: TaskEntry.state(entry) == :done and not cross?
    }
  end

  @spec home_chat_cross_project?(State.t(), Launchpad.t(), String.t() | nil) :: boolean()
  defp home_chat_cross_project?(_state, _home, nil), do: false
  defp home_chat_cross_project?(_state, _home, ""), do: false

  defp home_chat_cross_project?(state, %Launchpad{root: home_root}, conv_root)
       when is_binary(conv_root) do
    active_root = home_root || state.workspace.file_tree.project_root

    case {canonical_home_root(active_root), canonical_home_root(conv_root)} do
      {nil, _conv} -> true
      {active, conv} -> active != conv
    end
  end

  @spec canonical_home_root(String.t() | nil) :: String.t() | nil
  defp canonical_home_root(root) when is_binary(root) and root != "" do
    case Root.canonical_path(root) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> Path.expand(root)
    end
  end

  defp canonical_home_root(_root), do: nil

  @spec home_chat_archived?(String.t()) :: boolean()
  defp home_chat_archived?(conv_id) when is_binary(conv_id) do
    SessionsSidebarBuilder.load_saved_sessions()
    |> Enum.any?(fn meta ->
      Map.get(meta, :id) == conv_id and Map.get(meta, :archived?) == true
    end)
  end
end
