defmodule MingaEditor.Input.Router do
  @moduledoc """
  Dispatches key presses through the active shell's overlay and surface
  handler lists.

  `route_key/3` runs only key-local routing: notice preclear, pending-quit
  key handling, shell availability, overlay/surface handler walking,
  keystroke history, and keyboard-specific completion/signature-help updates.

  `dispatch/3` is the full keyboard event convenience wrapper: it captures the
  pre-action snapshot, calls `route_key/3`, then runs universal housekeeping
  through `post_action_housekeeping/2`.
  """

  import MingaEditor.Input.Interrupt, only: [is_interrupt_key: 2]

  alias Minga.Buffer
  alias Minga.Editing
  alias Minga.Extension.{CallbackInvoker, InvocationContext, Publication}
  alias MingaEditor
  alias MingaEditor.Extension.{NativeFocus, Sidebar}
  alias MingaEditor.FocusOwner
  alias MingaEditor.FocusTree
  alias MingaEditor.FocusTree.Node, as: FocusNode
  alias MingaEditor.Input.CUA.Dispatch, as: CUADispatch
  alias MingaEditor.Input.ExtensionShortcuts
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.SessionsSidebar, as: SessionsSidebarInput
  alias MingaEditor.Input.Sidebar, as: SidebarInput
  alias MingaEditor.Input.Target
  alias MingaEditor.KeystrokeHistory
  alias MingaEditor.LspActions
  alias MingaEditor.Mouse.HitTest
  alias MingaEditor.Mouse.Target.Buffer, as: BufferTarget
  alias MingaEditor.Shell.Entry
  alias MingaEditor.Shell.Traditional
  alias MingaEditor.Shell.Traditional.BlockedReviewWorkflow
  alias MingaEditor.Shell.Traditional.CodeHoverWorkflow
  alias MingaEditor.Shell.Traditional.HoverPopupWorkflow
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Frontend
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.Mouse, as: MouseState

  @type key_capture ::
          ExtensionShortcuts.captured()
          | {:native_escape, NativeFocus.occurrence()}
          | {:reported_rail_space, ExtensionShortcuts.captured() | nil}
          | nil

  @typedoc "Pre-action snapshot for housekeeping comparisons."
  @type snapshot :: %{
          old_buffer: pid() | nil,
          old_mode: atom(),
          old_cursor: {non_neg_integer(), non_neg_integer()} | nil
        }

  @typep mouse_event :: %{
           row: integer(),
           col: integer(),
           button: atom(),
           mods: non_neg_integer(),
           event_type: atom(),
           click_count: pos_integer()
         }

  @doc """
  Captures a snapshot of the editor state before an action runs.

  Call this before dispatching any action (key press, mouse event, GUI action)
  and pass the result to `post_action_housekeeping/2` afterward.
  """
  @spec capture_snapshot(EditorState.t()) :: snapshot()
  def capture_snapshot(state) do
    buffer = state.workspace.buffers.active
    cursor = if not InFileReview.rejecting_buffer?(state, buffer), do: safe_cursor(buffer)
    %{old_buffer: buffer, old_mode: Editing.mode(state), old_cursor: cursor}
  end

  @doc """
  Dispatches a full key press event and runs universal post-action housekeeping.
  """
  @spec dispatch(
          EditorState.t(),
          non_neg_integer(),
          non_neg_integer(),
          MingaEditor.Input.SnapshotDrawer.KeyBinding.displayed()
        ) :: EditorState.t()
  def dispatch(state, codepoint, modifiers, drawer_binding \\ :legacy),
    do:
      dispatch(
        state,
        codepoint,
        modifiers,
        ExtensionShortcuts.capture_key(state, {codepoint, modifiers}),
        drawer_binding
      )

  @doc "Dispatches a physical key with its captured extension and snapshot drawer witnesses."
  @spec dispatch(
          EditorState.t(),
          non_neg_integer(),
          non_neg_integer(),
          key_capture(),
          MingaEditor.Input.SnapshotDrawer.KeyBinding.displayed()
        ) :: EditorState.t()
  def dispatch(state, codepoint, modifiers, shortcut, drawer_binding) do
    snapshot = capture_snapshot(state)

    state
    |> route_key_with_shortcut(codepoint, modifiers, {0, false}, shortcut, drawer_binding)
    |> post_action_housekeeping(snapshot)
  end

  @doc "Runs ordered Escape and echoes its input sequence only after its owner settles."
  @spec dispatch_native_escape(
          EditorState.t(),
          NativeFocus.occurrence(),
          non_neg_integer(),
          MingaEditor.Input.SnapshotDrawer.KeyBinding.displayed()
        ) :: EditorState.t()
  def dispatch_native_escape(state, focus, seq, drawer_binding \\ :legacy) do
    snapshot = capture_snapshot(state)

    next =
      route_key_with_shortcut(state, 27, 0, {0, false}, {:native_escape, focus}, drawer_binding)

    next =
      if Ordered.waiting_for(next) == nil do
        correlate(next, seq)
      else
        Ordered.on_settle(next, fn editor, _result ->
          editor |> correlate(seq) |> MingaEditor.do_render()
        end)
      end

    post_action_housekeeping(next, snapshot)
  end

  @spec correlate(EditorState.t(), non_neg_integer()) :: EditorState.t()
  defp correlate(state, seq),
    do: %{state | frontend: Frontend.correlate_input(state.frontend, seq)}

  @doc """
  Returns the first shell handler that claims a key, discarding its returned state.

  Like dispatch, this invokes handlers, including their effects. It is a test
  oracle, not a side-effect-free ownership query for the render path.
  """
  @spec claiming_handler(EditorState.t(), non_neg_integer(), non_neg_integer()) :: module() | nil
  def claiming_handler(%EditorState{} = state, codepoint, modifiers) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)
    shortcut = ExtensionShortcuts.capture_key(state, {codepoint, modifiers})

    %{overlay: handlers} =
      MingaEditor.Shell.Runtime.module(state.shell_runtime).input_handlers(state)

    case find_claiming_handler(
           key_overlay_handlers(state, handlers),
           state,
           codepoint,
           modifiers
         ) do
      {:claimed, handler} ->
        handler

      {:passthrough, state} ->
        %{surface: handlers} =
          MingaEditor.Shell.Runtime.module(state.shell_runtime).input_handlers(state)

        case find_claiming_handler(
               key_surface_handlers(state, handlers, shortcut),
               state,
               codepoint,
               modifiers
             ) do
          {:claimed, handler} -> handler
          {:passthrough, _state} -> nil
        end
    end
  end

  defp find_claiming_handler([], state, _codepoint, _modifiers), do: {:passthrough, state}

  defp find_claiming_handler([handler | rest], state, codepoint, modifiers) do
    case invoke_key_handler(handler, state, codepoint, modifiers) do
      {:handled, _state} -> {:claimed, handler_module(handler)}
      {:passthrough, state} -> find_claiming_handler(rest, state, codepoint, modifiers)
    end
  end

  defp handler_module({handler, _source}), do: handler
  defp handler_module(handler) when is_atom(handler), do: handler

  @doc """
  Dispatches a decoded paste event to the focused input owner and runs universal post-action housekeeping.
  """
  @spec dispatch_paste(
          EditorState.t(),
          String.t(),
          MingaEditor.Input.SnapshotDrawer.KeyBinding.displayed()
        ) :: EditorState.t()
  def dispatch_paste(state, text, drawer_binding \\ :legacy) do
    snapshot = capture_snapshot(state)

    state
    |> route_paste(text, drawer_binding)
    |> post_action_housekeeping(snapshot)
  end

  @doc """
  Routes a decoded paste event through shell-provided handlers without universal housekeeping.
  """
  @spec route_paste(
          EditorState.t(),
          String.t(),
          MingaEditor.Input.SnapshotDrawer.KeyBinding.displayed()
        ) :: EditorState.t()
  def route_paste(state, text, drawer_binding \\ :legacy),
    do: state |> NoticeWorkflow.acknowledge() |> route_replay_paste(text, drawer_binding)

  @doc "Routes an admitted paste without acknowledging a later notice."
  @spec route_replay_paste(
          EditorState.t(),
          String.t(),
          MingaEditor.Input.SnapshotDrawer.KeyBinding.displayed()
        ) :: EditorState.t()
  def route_replay_paste(state, text, drawer_binding \\ :legacy) do
    if state.session.pending_quit != nil and not conflict_or_picker_active?(state) do
      state
    else
      dispatch_paste_split(state, text, drawer_binding)
    end
  end

  @doc """
  Routes a key press through shell-provided handlers without universal housekeeping.
  """
  @spec route_key(EditorState.t(), non_neg_integer(), non_neg_integer()) :: EditorState.t()
  def route_key(state, codepoint, modifiers),
    do: route_key(state, codepoint, modifiers, {0, false})

  @doc "Routes a key with the identity and visibility of the request that Tasks displayed."
  @spec route_key(
          EditorState.t(),
          non_neg_integer(),
          non_neg_integer(),
          {non_neg_integer(), boolean()},
          MingaEditor.Input.SnapshotDrawer.KeyBinding.displayed()
        ) ::
          EditorState.t()
  def route_key(state, codepoint, modifiers, tasks_offer, drawer_binding \\ :legacy),
    do: route_key_with_shortcut(state, codepoint, modifiers, tasks_offer, nil, drawer_binding)

  @doc "Routes a native gesture's physical key with its existing scoped shortcut capture, if any."
  @spec route_admitted_key(
          EditorState.t(),
          non_neg_integer(),
          non_neg_integer(),
          ExtensionShortcuts.captured() | nil
        ) :: EditorState.t()
  def route_admitted_key(state, codepoint, modifiers, shortcut),
    do: route_key_with_shortcut(state, codepoint, modifiers, {0, false}, shortcut)

  @spec route_key_with_shortcut(
          EditorState.t(),
          non_neg_integer(),
          non_neg_integer(),
          {non_neg_integer(), boolean()},
          key_capture(),
          MingaEditor.Input.SnapshotDrawer.KeyBinding.displayed()
        ) :: EditorState.t()
  defp route_key_with_shortcut(
         state,
         codepoint,
         modifiers,
         tasks_offer,
         shortcut,
         drawer_binding \\ :legacy
       ) do
    # Ctrl-G owns explicit notice dismissal in Interrupt. Every other keyboard
    # command acknowledges an ordinary notice before any handler runs.
    state =
      state
      |> InFileReview.resume_ready()
      |> BlockedReviewWorkflow.before_key(codepoint, modifiers)
      |> preclear_notice(codepoint, modifiers)

    # The quit prompt takes s, d and Escape; every other key is ignored while it shows.
    # Conflict and picker overlays precede pending_quit per FocusPriorityLaws.
    if state.session.pending_quit != nil and not conflict_or_picker_active?(state) do
      answer_quit_prompt(state, codepoint, modifiers)
    else
      route_key_normal(state, codepoint, modifiers, tasks_offer, shortcut, drawer_binding)
    end
  end

  @doc "Routes a replayed key to its current owner without consuming physical-key notices or history."
  @spec route_replay_key(EditorState.t(), non_neg_integer(), non_neg_integer()) :: EditorState.t()
  def route_replay_key(state, codepoint, modifiers) do
    if state.session.pending_quit != nil and not conflict_or_picker_active?(state),
      do: answer_quit_prompt(state, codepoint, modifiers),
      else: dispatch_split(state, codepoint, modifiers, {0, false}, nil)
  end

  @spec conflict_or_picker_active?(EditorState.t()) :: boolean()
  defp conflict_or_picker_active?(%{shell_runtime: %{state: %{modal: modal}}}),
    do: ModalOverlay.tag(modal) in [:conflict, :picker]

  defp conflict_or_picker_active?(_state), do: false

  @spec preclear_notice(EditorState.t(), non_neg_integer(), non_neg_integer()) :: EditorState.t()
  defp preclear_notice(state, codepoint, modifiers) when is_interrupt_key(codepoint, modifiers),
    do: state

  defp preclear_notice(
         %{shell_runtime: %{state: %{modal: modal}}} = state,
         _codepoint,
         _modifiers
       ) do
    if ModalOverlay.match(modal, :conflict),
      do: state,
      else: NoticeWorkflow.acknowledge(state)
  end

  defp preclear_notice(state, _codepoint, _modifiers),
    do: NoticeWorkflow.acknowledge(state)

  @spec answer_quit_prompt(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          EditorState.t()
  defp answer_quit_prompt(state, codepoint, 0) do
    case MingaEditor.State.QuitPrompt.key_choice(codepoint) do
      {:ok, choice} ->
        MingaEditor.Commands.execute(state, MingaEditor.State.QuitPrompt.command(choice))

      :ignore ->
        state
    end
  end

  defp answer_quit_prompt(state, _codepoint, _modifiers), do: state

  @spec route_key_normal(
          EditorState.t(),
          non_neg_integer(),
          non_neg_integer(),
          {non_neg_integer(), boolean()},
          key_capture(),
          MingaEditor.Input.SnapshotDrawer.KeyBinding.displayed()
        ) :: EditorState.t()
  defp route_key_normal(state, codepoint, modifiers, tasks_offer, shortcut, drawer_binding) do
    old_mode = Editing.mode(state)
    was_inserting = Editing.inserting?(state)
    record? = not MingaEditor.PromptUI.sensitive_input?(state)

    # A key the open leader panel takes (a group, a command, Backspace) types nothing, and neither does a key that
    # leaves a leader panel open (the terminal's space leader starts one), so neither arms completion. A key the panel
    # does not know passes through and types, and arms completion as usual.
    leader_key? = leader_panel_takes?(state, {codepoint, modifiers})

    state
    |> dispatch_split(codepoint, modifiers, tasks_offer, shortcut, drawer_binding)
    |> record_keystroke(codepoint, modifiers, old_mode, record?)
    |> then(fn state ->
      if leader_key? or leader_panel_open?(state) or
           InFileReview.document_write_pending?(state, state.workspace.buffers.active),
         do: state,
         else: maybe_handle_completion(state, was_inserting, codepoint, modifiers)
    end)
  end

  @spec leader_panel_takes?(EditorState.t(), Minga.Keymap.Bindings.key()) :: boolean()
  defp leader_panel_takes?(
         %{
           shell_runtime: %{
             state: %{whichkey: %MingaEditor.State.WhichKey{node: node, owner: :leader}}
           }
         },
         key
       )
       when node != nil,
       do: panel_key?(key) or Minga.Keymap.Bindings.lookup(node, key) != :not_found

  defp leader_panel_takes?(_state, _key), do: false

  # The panel's own keys: Escape (with any modifiers) closes it, and Backspace goes up a level.
  @spec panel_key?(Minga.Keymap.Bindings.key()) :: boolean()
  defp panel_key?({27, _modifiers}), do: true
  defp panel_key?({127, 0}), do: true
  defp panel_key?(_key), do: false

  @spec leader_panel_open?(EditorState.t()) :: boolean()
  defp leader_panel_open?(%{
         shell_runtime: %{
           state: %{whichkey: %MingaEditor.State.WhichKey{node: node, owner: :leader}}
         }
       }),
       do: node != nil

  defp leader_panel_open?(_state), do: false

  @spec dispatch_split(
          EditorState.t(),
          non_neg_integer(),
          non_neg_integer(),
          {non_neg_integer(), boolean()},
          key_capture(),
          MingaEditor.Input.SnapshotDrawer.KeyBinding.displayed()
        ) :: EditorState.t()
  defp dispatch_split(
         %EditorState{} = state,
         codepoint,
         modifiers,
         tasks_offer,
         captured,
         drawer_binding \\ :legacy
       ) do
    {shortcut, escape, reported_rail_space?} =
      case captured do
        {:native_escape, focus} -> {nil, focus, false}
        {:reported_rail_space, shortcut} -> {shortcut, nil, true}
        shortcut -> {shortcut, nil, false}
      end

    dispatch_to_handlers(
      state,
      fn
        MingaEditor.Input.WhichKey, state ->
          MingaEditor.Input.WhichKey.handle_admitted_key(state, codepoint, modifiers, shortcut)

        handler, state when handler in [SessionsSidebarInput, {SessionsSidebarInput, :builtin}] ->
          if match?({:card, _, _}, escape) or ExtensionShortcuts.card_input?(state, shortcut),
            do: {:passthrough, state},
            else: invoke_key_handler(handler, state, codepoint, modifiers)

        handler, state when handler in [SidebarInput, {SidebarInput, :builtin}] ->
          ExtensionShortcuts.handle_admitted_key(state, {codepoint, modifiers}, shortcut)

        MingaEditor.Input.SnapshotDrawer, state ->
          MingaEditor.Input.SnapshotDrawer.handle_native_key(
            state,
            codepoint,
            modifiers,
            drawer_binding
          )

        {MingaEditor.Input.SnapshotDrawer, source}, state ->
          InvocationContext.with_source(source, fn ->
            MingaEditor.Input.SnapshotDrawer.handle_native_key(
              state,
              codepoint,
              modifiers,
              drawer_binding
            )
          end)

        MingaEditor.Input.TasksDrawer, state ->
          MingaEditor.Input.TasksDrawer.handle_key(state, codepoint, modifiers, tasks_offer)

        {MingaEditor.Input.TasksDrawer, source}, state ->
          InvocationContext.with_source(source, fn ->
            MingaEditor.Input.TasksDrawer.handle_key(state, codepoint, modifiers, tasks_offer)
          end)

        handler, state
        when codepoint == ?\s and handler in [CUADispatch, {CUADispatch, :builtin}] ->
          if reported_rail_space? or NativeFocus.rail_reported?(state),
            do: CUADispatch.handle_reported_rail_space(state, modifiers),
            else: CUADispatch.handle_key(state, codepoint, modifiers)

        handler, state ->
          if escape != nil and native_escape_fallback?(state, handler),
            do: {:handled, NativeFocus.release(state, escape)},
            else: invoke_key_handler(handler, state, codepoint, modifiers)
      end,
      :key,
      shortcut
    )
  end

  # Overlays and surface handlers get their ordinary chance first. The editing
  # model still owns pending sequences, selections and non-Normal modes.
  @spec native_escape_fallback?(EditorState.t(), MingaEditor.Input.dispatch_handler()) ::
          boolean()
  defp native_escape_fallback?(state, handler) do
    handler_module(handler) == MingaEditor.Input.editing_dispatch_handler(state) and
      not MingaEditor.Editing.owns_escape?(state)
  end

  @spec dispatch_paste_split(
          EditorState.t(),
          String.t(),
          MingaEditor.Input.SnapshotDrawer.KeyBinding.displayed()
        ) :: EditorState.t()
  defp dispatch_paste_split(%EditorState{} = state, text, drawer_binding) do
    dispatch_to_handlers(
      state,
      fn
        MingaEditor.Input.SnapshotDrawer, state ->
          MingaEditor.Input.SnapshotDrawer.handle_native_paste(state, text, drawer_binding)

        {MingaEditor.Input.SnapshotDrawer, source}, state ->
          InvocationContext.with_source(source, fn ->
            MingaEditor.Input.SnapshotDrawer.handle_native_paste(state, text, drawer_binding)
          end)

        handler, state ->
          invoke_paste_handler(handler, state, text)
      end,
      :paste
    )
  end

  @typep handler_invocation ::
           (MingaEditor.Input.dispatch_handler(), EditorState.t() ->
              MingaEditor.Input.Handler.result())

  @spec dispatch_to_handlers(
          EditorState.t(),
          handler_invocation(),
          :key | :paste,
          ExtensionShortcuts.captured() | nil
        ) ::
          EditorState.t()
  defp dispatch_to_handlers(state, invoke, kind, shortcut \\ nil) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)

    %{overlay: overlays} =
      MingaEditor.Shell.Runtime.module(state.shell_runtime).input_handlers(state)

    overlays = if kind == :key, do: key_overlay_handlers(state, overlays), else: overlays

    case walk_handlers(overlays, state, invoke) do
      {:handled, next} ->
        next

      {:passthrough, next} ->
        %{surface: surface} =
          MingaEditor.Shell.Runtime.module(next.shell_runtime).input_handlers(next)

        surface =
          if kind == :key, do: key_surface_handlers(next, surface, shortcut), else: surface

        {_result, next} = walk_handlers(surface, next, invoke)
        next
    end
  end

  # After Normal r, the document owns one target key. Passive overlays and
  # global/surface commands cannot claim it first; foreground modal owners
  # and the global Ctrl-G interrupt retain their ordinary precedence.
  @spec key_overlay_handlers(EditorState.t(), [MingaEditor.Input.dispatch_handler()]) ::
          [MingaEditor.Input.dispatch_handler()]
  defp key_overlay_handlers(state, handlers) do
    cond do
      document_replace_pending?(state) ->
        Enum.reject(handlers, fn handler ->
          handler_module(handler) in [
            MingaEditor.Input.Hover,
            MingaEditor.Input.SignatureHelp,
            MingaEditor.Input.OperationCancellation
          ]
        end)

      vim_search_pending?(state) ->
        Enum.reject(handlers, fn handler ->
          handler_module(handler) in [
            MingaEditor.Input.WhichKey,
            MingaEditor.Input.InlineEdit,
            MingaEditor.Input.InlineAsk,
            MingaEditor.Input.Completion,
            MingaEditor.Input.AgentHelp,
            MingaEditor.Input.SessionDetails,
            MingaEditor.Input.Hover,
            MingaEditor.Input.SignatureHelp,
            MingaEditor.Input.OperationCancellation
          ]
        end)

      active_completion?(state) ->
        Enum.reject(handlers, fn handler ->
          handler_module(handler) == MingaEditor.Input.WhichKey
        end)

      true ->
        handlers
    end
  end

  @spec active_completion?(EditorState.t()) :: boolean()
  defp active_completion?(state) do
    Editing.inserting?(state) and
      Minga.Editing.Completion.has_candidates?(
        MingaEditor.Shell.Traditional.ModalWorkflow.completion(state)
      )
  end

  @spec key_surface_handlers(
          EditorState.t(),
          [MingaEditor.Input.dispatch_handler()],
          ExtensionShortcuts.captured() | nil
        ) ::
          [MingaEditor.Input.dispatch_handler()]
  defp key_surface_handlers(state, handlers, shortcut) do
    cond do
      document_replace_pending?(state) or vim_search_pending?(state) ->
        [MingaEditor.Input.ModeFSM]

      ExtensionShortcuts.card_input?(state, shortcut) ->
        # A drawer can stay open while the frontend moves keyboard focus to a card.
        {card, rest} = Enum.split_with(handlers, &(handler_module(&1) == SidebarInput))
        card ++ rest

      true ->
        handlers
    end
  end

  @spec vim_search_pending?(EditorState.t()) :: boolean()
  defp vim_search_pending?(
         %{
           interaction: %{editing_model: :vim},
           workspace: %{editing: %{mode: :search}}
         } = state
       ) do
    not MingaEditor.State.Search.gui_search_active?(state.workspace.search)
  end

  defp vim_search_pending?(_state), do: false

  @spec document_replace_pending?(EditorState.t()) :: boolean()
  defp document_replace_pending?(
         %{workspace: %{editing: %{mode: :normal, mode_state: %{pending: :replace}}}} = state
       ),
       do: FocusOwner.buffer_edit_target(state) == :document

  defp document_replace_pending?(_state), do: false

  @doc """
  Universal post-action housekeeping shared by all input paths (keyboard,
  mouse, GUI actions).

  Runs selection range cleanup, document highlight scheduling, inlay hint
  scheduling, and render. Call after any action that mutates editor state.

  Render even when buffer text is unchanged. A mode transition can change what the user sees.
  """
  @spec post_action_housekeeping(EditorState.t(), snapshot()) :: EditorState.t()
  def post_action_housekeeping(state, snapshot) do
    # The rejected file's Buffer owns the disk transaction. Do not wait for its
    # cursor or document while the admitted decision still owns this context.
    if InFileReview.rejecting_buffer?(state, state.workspace.buffers.active),
      do: state,
      else: finish_action_housekeeping(state, snapshot)
  end

  @spec finish_action_housekeeping(EditorState.t(), snapshot()) :: EditorState.t()
  defp finish_action_housekeeping(state, snapshot) do
    state
    |> InFileReview.resume_ready()
    |> MingaEditor.Shell.Traditional.TaskReviewWorkflow.sync_cursor()
    |> CodeHoverWorkflow.reconcile_source()
    |> ModalWorkflow.reconcile_completion_buffer()
    |> NoticeWorkflow.reconcile_source()
    |> HoverPopupWorkflow.clear_finished_act_prefix()
    |> LspActions.reconcile_selection()
    |> maybe_schedule_document_highlight(snapshot.old_buffer, snapshot.old_cursor)
    |> LspActions.schedule_inlay_hints_on_scroll()
    |> MingaEditor.Commands.Extensions.resume_update_confirmation()
    |> MingaEditor.Agent.ProjectMove.resume_pending_confirm(notify_if_blocked?: false)
    |> MingaEditor.do_render()
  end

  @spec maybe_handle_completion(EditorState.t(), boolean(), non_neg_integer(), non_neg_integer()) ::
          EditorState.t()
  defp maybe_handle_completion(
         %EditorState{shell_runtime: %{entry: %Entry{module: Traditional}}} = state,
         was_inserting,
         codepoint,
         modifiers
       ),
       do: MingaEditor.do_maybe_handle_completion(state, was_inserting, codepoint, modifiers)

  defp maybe_handle_completion(state, _was_inserting, _codepoint, _modifiers), do: state

  # Schedules a debounced document highlight request when the cursor moves
  # in normal mode. Clears highlights on buffer switch or mode change.
  # Only schedules when the cursor actually moved (avoids timer churn on
  # keystrokes that don't change position, like failed motions or `zz`).
  @spec maybe_schedule_document_highlight(
          EditorState.t(),
          pid() | nil,
          {non_neg_integer(), non_neg_integer()} | nil
        ) :: EditorState.t()
  defp maybe_schedule_document_highlight(state, old_buffer, old_cursor)

  # Buffer changed: clear highlights
  defp maybe_schedule_document_highlight(
         %EditorState{workspace: %{buffers: %{active: current}}} = state,
         old_buffer,
         _old_cursor
       )
       when current != old_buffer do
    LspActions.clear_document_highlights(state)
  end

  # Normal mode, no buffer: no-op
  defp maybe_schedule_document_highlight(
         %EditorState{workspace: %{buffers: %{active: nil}}} = state,
         _old_buffer,
         _old_cursor
       ) do
    state
  end

  # Same buffer: check mode and cursor
  defp maybe_schedule_document_highlight(state, _old_buffer, old_cursor) do
    if Editing.mode(state) != :normal do
      # Not normal mode: clear highlights
      LspActions.clear_document_highlights(state)
    else
      # Normal mode with a live buffer: schedule only if cursor moved
      new_cursor = safe_cursor(state.workspace.buffers.active)

      if new_cursor != old_cursor do
        state = LspActions.schedule_document_highlight(state)
        LspActions.schedule_inlay_hints_on_scroll(state)
      else
        state
      end
    end
  end

  @spec safe_cursor(pid() | nil) :: {non_neg_integer(), non_neg_integer()} | nil
  defp safe_cursor(nil), do: nil

  defp safe_cursor(buf) do
    Buffer.cursor(buf)
  catch
    :exit, _ -> nil
  end

  @doc """
  Dispatches a mouse event through the focus tree.

  Hit-testing resolves `(row, col)` to the deepest visible node. Dispatch starts at that node's handler and bubbles to ancestors when a handler returns `{:passthrough, state}`. Scroll-wheel events start at the deepest scrollable node under the cursor, so hover location controls scrolling independently of keyboard focus.
  """
  @spec dispatch_mouse(
          EditorState.t(),
          integer(),
          integer(),
          atom(),
          non_neg_integer(),
          atom(),
          pos_integer()
        ) :: EditorState.t()
  def dispatch_mouse(
        %{workspace: %{mouse: %MouseState{drag: {:active, _}}}} = state,
        row,
        col,
        :left,
        mods,
        event_type,
        click_count
      )
      when event_type in [:drag, :release] do
    direct_mouse(state, row, col, :left, mods, event_type, click_count)
  end

  def dispatch_mouse(
        %{workspace: %{mouse: %MouseState{resize: {:active, _}}}} = state,
        row,
        col,
        :left,
        mods,
        event_type,
        click_count
      )
      when event_type in [:drag, :release] do
    direct_mouse(state, row, col, :left, mods, event_type, click_count)
  end

  def dispatch_mouse(state, -1, -1, :none, 0, :motion, _click_count),
    do: MingaEditor.Mouse.clear_cmd_hover_link(state)

  def dispatch_mouse(state, row, col, _button, _mods, _event_type, _click_count)
      when row < 0 or col < 0 do
    state
  end

  def dispatch_mouse(state, row, col, button, mods, event_type, click_count) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)

    event = %{
      row: row,
      col: col,
      button: button,
      mods: mods,
      event_type: event_type,
      click_count: click_count
    }

    state
    |> FocusTree.get()
    |> mouse_path(row, col, button)
    |> dispatch_mouse_path(state, event)
  end

  defp direct_mouse(state, row, col, button, mods, event_type, click_count) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)
    MingaEditor.Mouse.handle(state, row, col, button, mods, event_type, click_count)
  end

  @doc "Stamps the routed hit path and the geometry that turns its cell into a source position."
  @spec mouse_target(EditorState.t(), integer(), integer(), atom(), atom()) :: tuple()
  def mouse_target(state, row, col, button, event_type) do
    path = state |> FocusTree.get() |> mouse_path(row, col, button)

    window_id =
      Enum.find_value(path, fn
        %FocusNode{content_type: type, ref: id} when type in [:window, :agent_chat_window] -> id
        _node -> nil
      end)

    {Enum.map(path, &{&1.id, &1.rect, &1.source, &1.target_version}),
     Target.pane(state, window_id),
     mouse_subject(state, List.first(path), row, col, button, event_type)}
  end

  @spec mouse_subject(EditorState.t(), FocusNode.t() | nil, integer(), integer(), atom(), atom()) ::
          term()
  defp mouse_subject(
         %{shell_runtime: %{state: %{modal: {:picker, %{picker_ui: picker}}}}},
         %FocusNode{content_type: :picker},
         _row,
         _col,
         _button,
         _type
       ),
       do: {picker.activation_offer.generation, picker.picker}

  defp mouse_subject(state, %FocusNode{content_type: :file_tree}, _row, _col, _button, _type),
    do: state.workspace.file_tree.presentation_generation

  defp mouse_subject(state, %FocusNode{content_type: :buffer_content}, row, col, button, :press)
       when button in [:left, :middle, :right] do
    case HitTest.resolve_click(state, row, col) do
      {:buffer, %BufferTarget{buffer: buffer, line: line} = target} ->
        {target, Buffer.lines(buffer, line, 1)}

      target ->
        target
    end
  catch
    :exit, _reason -> :unavailable
  end

  defp mouse_subject(_state, _node, _row, _col, _button, _type), do: nil

  @spec mouse_path(FocusTree.t(), integer(), integer(), atom()) :: FocusTree.path()
  defp mouse_path(tree, row, col, button)
       when button in [:wheel_down, :wheel_up, :wheel_left, :wheel_right] do
    case FocusTree.scroll_path(tree, row, col) do
      [] -> FocusTree.hit_path(tree, row, col)
      path -> path
    end
  end

  defp mouse_path(tree, row, col, _button), do: FocusTree.hit_path(tree, row, col)

  @spec dispatch_mouse_path(FocusTree.path(), EditorState.t(), mouse_event()) :: EditorState.t()
  defp dispatch_mouse_path(path, state, event) do
    Enum.reduce_while(path, state, fn node, acc ->
      case dispatch_mouse_to_node(node, acc, event) do
        {:handled, new_state} -> {:halt, new_state}
        {:passthrough, new_state} -> {:cont, new_state}
      end
    end)
  end

  @spec dispatch_mouse_to_node(FocusNode.t(), EditorState.t(), mouse_event()) ::
          MingaEditor.Input.Handler.result()
  defp dispatch_mouse_to_node(%FocusNode{handler: nil}, state, _event) do
    {:passthrough, state}
  end

  defp dispatch_mouse_to_node(
         %FocusNode{
           content_type: {:custom, :sidebar},
           ref: id,
           source: source,
           target_version: version
         } = node,
         state,
         event
       )
       when is_reference(version) do
    with %{id: ^id, source: ^source, revision: ^version} <- Sidebar.active_in_editor(state),
         %{origin: origin, key: key, revision: revision} = slot <-
           state.extension_surfaces.sidebar_view.slot do
      if Publication.current?(origin.host, key, revision),
        do: dispatch_current_sidebar_mouse(node, slot, state, event),
        else: {:handled, state}
    else
      _withdrawn -> {:handled, state}
    end
  end

  defp dispatch_mouse_to_node(node, state, event), do: dispatch_mouse_handler(node, state, event)

  @spec dispatch_current_sidebar_mouse(
          FocusNode.t(),
          Publication.slot(),
          EditorState.t(),
          mouse_event()
        ) :: MingaEditor.Input.Handler.result()
  defp dispatch_current_sidebar_mouse(
         %FocusNode{
           source: {:extension, _},
           handler: handler,
           ref: id,
           target_version: version
         } = node,
         slot,
         state,
         event
       )
       when handler != MingaEditor.Input.Sidebar do
    focused =
      if event.button == :left and event.event_type == :press,
        do: Sidebar.pointer_focus(state, id),
        else: state

    with %{id: ^id, revision: ^version} <- Sidebar.active_in_editor(focused),
         {function, arguments} <- mouse_callback(handler, node, focused, event) do
      call_sidebar_mouse(slot, handler, function, arguments, focused, state)
    else
      nil -> {:passthrough, state}
      _withdrawn -> {:handled, state}
    end
  end

  defp dispatch_current_sidebar_mouse(node, _slot, state, event),
    do: dispatch_mouse_handler(node, state, event)

  @spec call_sidebar_mouse(
          Publication.slot(),
          module(),
          atom(),
          list(),
          EditorState.t(),
          EditorState.t()
        ) ::
          MingaEditor.Input.Handler.result()
  defp call_sidebar_mouse(
         %{origin: origin, key: key, revision: revision},
         handler,
         function,
         arguments,
         focused,
         state
       ) do
    result =
      Sidebar.with_editor_selection(focused, fn ->
        invoke_sidebar_mouse(origin, {key, revision}, handler, function, arguments)
      end)

    case result do
      {:ok, {action, %EditorState{} = next}} when action in [:handled, :passthrough] ->
        {action, next}

      {:ok, invalid} ->
        CallbackInvoker.invalid_return(origin.source, handler, function, invalid)
        {:handled, state}

      {:error, _reason} ->
        {:handled, state}
    end
  end

  @spec invoke_sidebar_mouse(
          Publication.origin(),
          {Publication.key(), reference()},
          module(),
          atom(),
          list()
        ) :: {:ok, term()} | {:error, term()}
  defp invoke_sidebar_mouse(origin, binding, handler, function, arguments) do
    InvocationContext.with_panel({origin, binding}, {:action, nil}, fn ->
      CallbackInvoker.invoke_in_activation(
        origin.source,
        origin.activation,
        handler,
        function,
        arguments,
        :sidebar_mouse,
        origin.admission
      )
    end)
  end

  @spec dispatch_mouse_handler(FocusNode.t(), EditorState.t(), mouse_event()) ::
          MingaEditor.Input.Handler.result()
  defp dispatch_mouse_handler(%FocusNode{handler: handler, source: source} = node, state, event) do
    Code.ensure_loaded(handler)

    with_invocation_source(source, fn ->
      case mouse_callback(handler, node, state, event) do
        {function, arguments} -> apply(handler, function, arguments)
        nil -> {:passthrough, state}
      end
    end)
  end

  @spec mouse_callback(module(), FocusNode.t(), EditorState.t(), mouse_event()) ::
          {atom(), list()} | nil
  defp mouse_callback(handler, node, state, event) do
    arguments = [
      event.row,
      event.col,
      event.button,
      event.mods,
      event.event_type,
      event.click_count
    ]

    cond do
      function_exported?(handler, :handle_mouse_at_node, 8) ->
        {:handle_mouse_at_node, [state, node | arguments]}

      function_exported?(handler, :handle_mouse, 7) ->
        {:handle_mouse, [state | arguments]}

      true ->
        nil
    end
  end

  @spec with_invocation_source(
          Minga.Extension.ContributionCleanup.contribution_source() | nil,
          (-> result)
        ) :: result
        when result: var
  defp with_invocation_source(nil, fun), do: fun.()
  defp with_invocation_source(source, fun), do: InvocationContext.with_source(source, fun)

  @spec walk_handlers(
          [MingaEditor.Input.dispatch_handler()],
          EditorState.t(),
          handler_invocation()
        ) ::
          MingaEditor.Input.Handler.result()
  defp walk_handlers([], state, _invoke), do: {:passthrough, state}

  defp walk_handlers([handler | rest], state, invoke) do
    case invoke.(handler, state) do
      {:handled, _state} = result -> result
      {:passthrough, next} -> walk_handlers(rest, next, invoke)
    end
  end

  @spec invoke_paste_handler(
          MingaEditor.Input.dispatch_handler(),
          EditorState.t(),
          String.t()
        ) :: MingaEditor.Input.Handler.result()
  defp invoke_paste_handler({handler, source}, state, text) do
    Code.ensure_loaded!(handler)

    InvocationContext.with_source(source, fn ->
      call_paste_handler(handler, state, text)
    end)
  end

  defp invoke_paste_handler(handler, state, text) when is_atom(handler) do
    Code.ensure_loaded!(handler)
    call_paste_handler(handler, state, text)
  end

  @spec call_paste_handler(module(), EditorState.t(), String.t()) ::
          MingaEditor.Input.Handler.result()
  defp call_paste_handler(handler, state, text) do
    if function_exported?(handler, :handle_paste, 2) do
      handler.handle_paste(state, text)
    else
      {:passthrough, state}
    end
  end

  @spec invoke_key_handler(
          MingaEditor.Input.dispatch_handler(),
          EditorState.t(),
          non_neg_integer(),
          non_neg_integer()
        ) :: MingaEditor.Input.Handler.result()
  defp invoke_key_handler({handler, source}, state, codepoint, modifiers) do
    Code.ensure_loaded!(handler)

    InvocationContext.with_source(source, fn ->
      call_key_handler(handler, state, codepoint, modifiers)
    end)
  end

  defp invoke_key_handler(handler, state, codepoint, modifiers) when is_atom(handler) do
    Code.ensure_loaded!(handler)
    call_key_handler(handler, state, codepoint, modifiers)
  end

  @spec call_key_handler(module(), EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp call_key_handler(handler, state, codepoint, modifiers) do
    if function_exported?(handler, :handle_key, 3) do
      handler.handle_key(state, codepoint, modifiers)
    else
      {:passthrough, state}
    end
  end

  @spec record_keystroke(EditorState.t(), non_neg_integer(), non_neg_integer(), atom(), boolean()) ::
          EditorState.t()
  defp record_keystroke(state, _codepoint, _modifiers, _mode_before, false), do: state

  defp record_keystroke(state, codepoint, modifiers, mode_before, true) do
    entry = %KeystrokeHistory.Entry{
      key: {codepoint, modifiers},
      mode_before: mode_before,
      mode_after: Editing.mode(state),
      timestamp: :os.system_time(:millisecond)
    }

    history = MingaEditor.KeystrokeHistory.record(state.interaction.keystroke_history, entry)

    %{
      state
      | interaction:
          MingaEditor.State.Interaction.accept_keystroke_history(state.interaction, history)
    }
  end
end
