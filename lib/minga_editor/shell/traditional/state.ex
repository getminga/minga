defmodule MingaEditor.Shell.Traditional.State do
  @moduledoc """
  Presentation state for the traditional tab-based editor shell.

  This value coordinates focused owners for sidebar, agent-surface, input,
  and existing independent transient lifecycles. Effects and Editor-root
  transitions remain in their focused workflows and handlers.
  """

  alias MingaEditor.OutputDrawer
  alias MingaEditor.HoverPopup
  alias MingaEditor.SignatureHelp
  alias MingaEditor.Shell.Traditional.AgentSurfaces
  alias MingaEditor.Shell.Traditional.ClickRegions
  alias MingaEditor.Shell.Traditional.DiagnosticsDrawer
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.Flashes
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.InputState
  alias MingaEditor.Shell.Traditional.SnapshotDrawer
  alias MingaEditor.Shell.Traditional.InstallOutputDrawer
  alias MingaEditor.Shell.Traditional.Notice
  alias MingaEditor.Shell.Traditional.Observatory
  alias MingaEditor.Shell.Traditional.QuickfixDrawer
  alias MingaEditor.Shell.Traditional.Sidebars
  alias MingaEditor.Shell.Traditional.SpaceLeader
  alias MingaEditor.Shell.Traditional.ToolPrompts
  alias MingaEditor.Shell.Traditional.YankFlash
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.InlineAsk
  alias MingaEditor.State.InlineEdit
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.ModalOverlay.Completion, as: CompletionPayload
  alias MingaEditor.State.ModalOverlay.Conflict, as: ConflictPayload
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.WhichKey
  alias MingaEditor.Window
  alias MingaEditor.UI.Panel.MessageStore
  alias MingaEditor.UI.Picker.SwitcherSource

  @type blocked_review :: {pid(), Minga.Buffer.Process.review_target(), Path.t() | nil}

  @type t :: %__MODULE__{
          flashes: Flashes.t(),
          hover_popup: HoverPopup.t() | nil,
          pending_hover: HoverPopup.t() | nil,
          hover_act_origin: pos_integer() | nil,
          notice: Notice.t(),
          blocked_review: blocked_review() | nil,
          whichkey: WhichKey.t(),
          output: OutputDrawer.t() | nil,
          drawers: Drawers.t(),
          diagnostics_drawer: DiagnosticsDrawer.t() | nil,
          quickfix_drawer: QuickfixDrawer.t() | nil,
          snapshot_drawers: %{module() => SnapshotDrawer.t()},
          project_trust_prompted: {String.t(), String.t()} | nil,
          install_output_drawer: InstallOutputDrawer.t() | nil,
          sidebars: Sidebars.t(),
          tab_bar: TabBar.t() | nil,
          agent_surfaces: AgentSurfaces.t(),
          modal: ModalOverlay.t(),
          act_menu: ActMenu.t() | nil,
          input: InputState.t(),
          signature_help: SignatureHelp.t() | nil,
          mcp_popover_offer: pos_integer() | nil,
          tool_prompts: ToolPrompts.t()
        }

  defstruct flashes: %Flashes{},
            hover_popup: nil,
            pending_hover: nil,
            hover_act_origin: nil,
            notice: %Notice{},
            blocked_review: nil,
            whichkey: %WhichKey{},
            output: nil,
            drawers: %Drawers{},
            diagnostics_drawer: nil,
            quickfix_drawer: nil,
            snapshot_drawers: %{},
            project_trust_prompted: nil,
            install_output_drawer: nil,
            sidebars: %Sidebars{},
            tab_bar: nil,
            agent_surfaces: %AgentSurfaces{},
            modal: :none,
            act_menu: nil,
            input: %InputState{},
            signature_help: nil,
            mcp_popover_offer: nil,
            tool_prompts: %ToolPrompts{}

  @doc "Returns presentation state safe to retain outside the input owner."
  @spec render_snapshot(t()) :: t()
  def render_snapshot(%__MODULE__{modal: modal} = state) do
    state = if state.act_menu == nil, do: state, else: %{state | act_menu: nil}

    case ModalOverlay.render_snapshot(modal) do
      ^modal -> state
      snapshot -> %{state | modal: snapshot}
    end
  end

  @doc "Installs or dismisses only the act menu, leaving its parent input surface intact."
  @spec put_act_menu(t(), ActMenu.t() | nil) :: t()
  def put_act_menu(%__MODULE__{} = state, menu) do
    state = %{state | act_menu: menu}
    if is_nil(menu), do: state, else: retire_snapshot_filter(state)
  end

  @doc "Installs the configured missing-tool prompt suppression policy."
  @spec install_tool_prompt_suppression(t(), boolean()) :: t()
  def install_tool_prompt_suppression(%__MODULE__{} = state, suppress?)
      when is_boolean(suppress?) do
    %{state | tool_prompts: ToolPrompts.suppress(state.tool_prompts, suppress?)}
  end

  # ── Focused transient owners ──────────────────────────────────────────────

  @doc "Stores the last exact blocked-history review offer or clears it."
  @spec put_blocked_review(t(), blocked_review() | nil) :: t()
  def put_blocked_review(%__MODULE__{} = state, offer), do: %{state | blocked_review: offer}

  @doc "Applies the notice publish transition, with the next steps the notice names."
  @spec publish_notice(
          t(),
          String.t(),
          [Minga.RenderModel.UI.EmptyList.Action.t()],
          Notice.action_source() | nil,
          reference() | nil
        ) :: t()
  def publish_notice(
        %__MODULE__{} = state,
        message,
        actions \\ [],
        action_source \\ nil,
        owner \\ nil
      ),
      do: %{state | notice: Notice.publish(state.notice, message, actions, action_source, owner)}

  @doc "Records a notice timer for the matching notice identity."
  @spec record_notice_timer(t(), Notice.id(), reference()) :: t()
  def record_notice_timer(%__MODULE__{} = state, id, timer),
    do: %{state | notice: Notice.record_timer(state.notice, id, timer)}

  @doc "Acknowledges the current notice."
  @spec acknowledge_notice(t()) :: t()
  def acknowledge_notice(%__MODULE__{} = state),
    do: %{state | notice: Notice.acknowledge(state.notice)}

  @doc "Dismisses the current notice."
  @spec dismiss_notice(t()) :: t()
  def dismiss_notice(%__MODULE__{} = state), do: %{state | notice: Notice.dismiss(state.notice)}

  @doc "Applies a matching notice timeout."
  @spec timeout_notice(t(), Notice.id()) :: t()
  def timeout_notice(%__MODULE__{} = state, id),
    do: %{state | notice: Notice.timeout(state.notice, id)}

  @doc "Replaces only the navigation flash."
  @spec replace_nav_flash(t(), non_neg_integer()) :: t()
  def replace_nav_flash(%__MODULE__{} = state, line),
    do: %{state | flashes: Flashes.replace_nav(state.flashes, line)}

  @doc "Records only the matching navigation flash timer."
  @spec record_nav_flash_timer(t(), non_neg_integer(), reference()) :: t()
  def record_nav_flash_timer(%__MODULE__{} = state, generation, timer),
    do: %{state | flashes: Flashes.record_nav_timer(state.flashes, generation, timer)}

  @doc "Advances only the matching navigation flash generation."
  @spec advance_nav_flash(t(), non_neg_integer()) :: {:continue | :done | :stale, t()}
  def advance_nav_flash(%__MODULE__{} = state, generation) do
    case Flashes.advance_nav(state.flashes, generation) do
      {result, flashes} -> {result, %{state | flashes: flashes}}
    end
  end

  @doc "Cancels only the navigation flash."
  @spec cancel_nav_flash(t()) :: t()
  def cancel_nav_flash(%__MODULE__{} = state),
    do: %{state | flashes: Flashes.cancel_nav(state.flashes)}

  @doc "Replaces only the yank flash."
  @spec replace_yank_flash(
          t(),
          pid(),
          YankFlash.position(),
          YankFlash.position(),
          YankFlash.range_type()
        ) :: t()
  def replace_yank_flash(%__MODULE__{} = state, buf, start_pos, end_pos, range_type),
    do: %{
      state
      | flashes: Flashes.replace_yank(state.flashes, buf, start_pos, end_pos, range_type)
    }

  @doc "Records only the matching yank flash timer."
  @spec record_yank_flash_timer(t(), non_neg_integer(), reference()) :: t()
  def record_yank_flash_timer(%__MODULE__{} = state, generation, timer),
    do: %{state | flashes: Flashes.record_yank_timer(state.flashes, generation, timer)}

  @doc "Advances only the matching yank flash generation."
  @spec advance_yank_flash(t(), non_neg_integer()) :: {:continue | :done | :stale, t()}
  def advance_yank_flash(%__MODULE__{} = state, generation) do
    case Flashes.advance_yank(state.flashes, generation) do
      {result, flashes} -> {result, %{state | flashes: flashes}}
    end
  end

  @doc "Cancels only the yank flash."
  @spec cancel_yank_flash(t()) :: t()
  def cancel_yank_flash(%__MODULE__{} = state),
    do: %{state | flashes: Flashes.cancel_yank(state.flashes)}

  # ── Hover popup ────────────────────────────────────────────────────────────

  @doc "Returns the hover popup state, or nil when not showing."
  @spec hover_popup(t()) :: HoverPopup.t() | nil
  def hover_popup(%__MODULE__{hover_popup: popup}), do: popup

  @doc "Shows newly produced hover content, replacing prior content and any hover still awaiting content."
  @spec show_hover_popup(t(), HoverPopup.t()) :: t()
  def show_hover_popup(%__MODULE__{} = state, %HoverPopup{} = popup),
    do: %{state | hover_popup: HoverPopup.replace(state.hover_popup, popup), pending_hover: nil}

  @doc """
  Holds a hover that has nothing to show yet, replacing any shown hover.

  The pending hover is never drawn. It is shown only if its documentation arrives with content.
  """
  @spec await_hover(t(), HoverPopup.t()) :: t()
  def await_hover(%__MODULE__{} = state, %HoverPopup{pending_code: {_ref, _sections}} = popup),
    do: %{state | hover_popup: HoverPopup.dismiss(state.hover_popup), pending_hover: popup}

  @doc "Returns the shown or pending hover that is waiting for the documentation request `ref`."
  @spec awaiting_hover(t(), reference()) :: HoverPopup.t() | nil
  def awaiting_hover(%__MODULE__{hover_popup: %HoverPopup{pending_code: {ref, _}} = popup}, ref),
    do: popup

  def awaiting_hover(
        %__MODULE__{pending_hover: %HoverPopup{pending_code: {ref, _}} = popup},
        ref
      ),
      do: popup

  def awaiting_hover(%__MODULE__{}, _ref), do: nil

  @doc "Dismisses the hover popup and any hover still awaiting content."
  @spec dismiss_hover_popup(t()) :: t()
  def dismiss_hover_popup(%__MODULE__{} = state),
    do: %{state | hover_popup: HoverPopup.dismiss(state.hover_popup), pending_hover: nil}

  @doc "Binds the pending `g` prefix to this hover, even if the popup leaves before the next key."
  @spec capture_hover_act(t()) :: t()
  def capture_hover_act(%__MODULE__{hover_popup: %HoverPopup{code_id: id}} = state),
    do: %{state | hover_act_origin: id}

  @doc "Releases the captured hover when the normal prefix completes or is interrupted."
  @spec clear_hover_act(t()) :: t()
  def clear_hover_act(%__MODULE__{} = state), do: %{state | hover_act_origin: nil}

  @doc "Shows newly produced signature-help content."
  @spec show_signature_help(t(), SignatureHelp.t()) :: t()
  def show_signature_help(%__MODULE__{} = state, %SignatureHelp{} = signature_help),
    do: %{state | signature_help: SignatureHelp.replace(state.signature_help, signature_help)}

  @doc "Cycles to the next signature through its value owner."
  @spec next_signature_help(t()) :: t()
  def next_signature_help(%__MODULE__{signature_help: %SignatureHelp{} = signature_help} = state),
    do: %{state | signature_help: SignatureHelp.next_signature(signature_help)}

  def next_signature_help(%__MODULE__{} = state), do: state

  @doc "Cycles to the previous signature through its value owner."
  @spec previous_signature_help(t()) :: t()
  def previous_signature_help(
        %__MODULE__{signature_help: %SignatureHelp{} = signature_help} = state
      ),
      do: %{state | signature_help: SignatureHelp.prev_signature(signature_help)}

  def previous_signature_help(%__MODULE__{} = state), do: state

  @doc "Dismisses signature help through its value owner."
  @spec dismiss_signature_help(t()) :: t()
  def dismiss_signature_help(%__MODULE__{} = state),
    do: %{state | signature_help: SignatureHelp.dismiss(state.signature_help)}

  @doc "Opens the anchored MCP status popover with the given offer identity."
  @spec open_mcp_popover(t(), pos_integer()) :: t()
  def open_mcp_popover(%__MODULE__{} = state, offer) when is_integer(offer) and offer > 0,
    do: %{state | mcp_popover_offer: offer}

  @doc "Dismisses the anchored MCP status popover."
  @spec dismiss_mcp_popover(t()) :: t()
  def dismiss_mcp_popover(%__MODULE__{mcp_popover_offer: nil} = state), do: state
  def dismiss_mcp_popover(%__MODULE__{} = state), do: %{state | mcp_popover_offer: nil}

  @doc "Suppresses hover and signature help below a higher interactive surface."
  @spec suppress_lower_transients(t()) :: t()
  def suppress_lower_transients(%__MODULE__{} = state) do
    state
    |> dismiss_hover_popup()
    |> dismiss_signature_help()
    |> dismiss_mcp_popover()
  end

  # ── Which-key ──────────────────────────────────────────────────────────────

  @doc "Returns the which-key popup state."
  @spec whichkey(t()) :: WhichKey.t()
  def whichkey(%__MODULE__{whichkey: whichkey}), do: whichkey

  @doc "Begins a hidden which-key lifecycle generation."
  @spec begin_whichkey(t(), Minga.Keymap.Bindings.node_t(), [String.t()], :leader | :mode_prefix) ::
          t()
  def begin_whichkey(%__MODULE__{} = state, node, prefix_keys, owner \\ :leader),
    do: %{state | whichkey: WhichKey.begin(state.whichkey, node, prefix_keys, owner)}

  @doc "Opens the keys of a prompt or picker scope in which-key at once."
  @spec open_whichkey_scope(
          t(),
          Minga.Keymap.Bindings.node_t(),
          String.t(),
          MingaEditor.Input.ExtensionShortcuts.shortcut() | nil
        ) :: t()
  def open_whichkey_scope(%__MODULE__{} = state, node, name, extension_scope),
    do: %{state | whichkey: WhichKey.open_scope(state.whichkey, node, name, extension_scope)}

  @doc "Advances the which-key leader prefix."
  @spec progress_whichkey(t(), Minga.Keymap.Bindings.node_t(), [String.t()], String.t() | nil) ::
          t()
  def progress_whichkey(%__MODULE__{} = state, node, prefix_keys, label \\ nil),
    do: %{state | whichkey: WhichKey.progress(state.whichkey, node, prefix_keys, label)}

  @doc "Records a which-key timer for the matching generation."
  @spec record_whichkey_timer(t(), WhichKey.generation(), reference()) :: t()
  def record_whichkey_timer(%__MODULE__{} = state, generation, timer),
    do: %{state | whichkey: WhichKey.record_timer(state.whichkey, generation, timer)}

  @doc "Reveals only the matching which-key generation."
  @spec reveal_whichkey(t(), WhichKey.generation()) :: t()
  def reveal_whichkey(%__MODULE__{} = state, generation),
    do: %{state | whichkey: WhichKey.reveal(state.whichkey, generation)}

  @doc "Dismisses which-key through its value owner."
  @spec dismiss_whichkey(t()) :: t()
  def dismiss_whichkey(%__MODULE__{} = state),
    do: %{state | whichkey: WhichKey.dismiss(state.whichkey)}

  # ── Output drawer ──────────────────────────────────────────────────────────

  @doc "Projects the visible offer without materializing rows or exposing source paths."
  @spec output_drawer(t(), MessageStore.t()) :: Minga.RenderModel.UI.OutputDrawer.t() | nil
  def output_drawer(%__MODULE__{output: %OutputDrawer{} = drawer} = state, store) do
    if Drawers.showing?(state.drawers, :output) do
      OutputDrawer.view(drawer, store, Drawers.focused?(state.drawers, :output))
    end
  end

  def output_drawer(%__MODULE__{}, _store), do: nil

  @doc "Shows a fresh preset with keyboard focus, preserving the drawer underneath it."
  @spec open_output(t(), OutputDrawer.offer(), OutputDrawer.preset(), MessageStore.t()) :: t()
  def open_output(%__MODULE__{} = state, offer, preset, store) do
    height =
      if state.output,
        do: state.output.height_percent,
        else: OutputDrawer.default_height_percent()

    %{open_drawer(state, :output) | output: OutputDrawer.open(offer, preset, height, store)}
  end

  @doc "Closes output and reveals the covered drawer; history is not modified."
  @spec close_output(t()) :: t()
  def close_output(%__MODULE__{} = state), do: close_drawer(state, :output, nil)

  @doc "Maintains selection and reading position for open or covered output."
  @spec output_appended(t(), MessageStore.t()) :: t()
  def output_appended(%__MODULE__{output: %OutputDrawer{} = drawer} = state, store) do
    if :output in state.drawers.stack do
      {:value, row} = MessageStore.row(store, store.next_id - 1)
      %{state | output: OutputDrawer.appended(drawer, store, row)}
    else
      state
    end
  end

  def output_appended(%__MODULE__{} = state, _store), do: state

  @doc "Installs a transition for the visible output drawer without modifying the stack."
  @spec update_output(t(), OutputDrawer.t()) :: t()
  def update_output(%__MODULE__{} = state, %OutputDrawer{} = drawer),
    do: %{state | output: drawer}

  # ── Drawers ────────────────────────────────────────────────────────────────

  @doc "Returns the bottom drawers."
  @spec drawers(t()) :: Drawers.t()
  def drawers(%__MODULE__{drawers: drawers}), do: drawers

  @doc "Returns the title owned by the drawer immediately underneath visible Tasks."
  @spec tasks_cover_title(t()) :: String.t() | nil
  def tasks_cover_title(%__MODULE__{} = state) do
    case Drawers.hidden_under(state.drawers, :tasks) do
      :output -> OutputDrawer.title(state.output)
      :diagnostics -> DiagnosticsDrawer.title(state.diagnostics_drawer)
      :quickfix -> "Quickfix"
      nil -> nil
    end
  end

  @doc "Returns the offered diagnostics only while their drawer is on screen."
  @spec diagnostics_drawer(t()) :: DiagnosticsDrawer.t() | nil
  def diagnostics_drawer(%__MODULE__{} = state) do
    if Drawers.showing?(state.drawers, :diagnostics), do: state.diagnostics_drawer
  end

  @doc "Installs a newer diagnostic offer without changing the stack or its focus."
  @spec replace_diagnostics_offer(t(), DiagnosticsDrawer.t()) :: t()
  def replace_diagnostics_offer(%__MODULE__{} = state, drawer),
    do: %{state | diagnostics_drawer: drawer}

  @doc "Offers diagnostics in the bottom drawer for the captured buffer."
  @spec open_diagnostics_drawer(t(), DiagnosticsDrawer.t()) :: t()
  def open_diagnostics_drawer(%__MODULE__{} = state, drawer) do
    %{open_drawer(state, :diagnostics) | diagnostics_drawer: drawer}
  end

  @doc "Closes the diagnostics drawer and restores the drawer it covered."
  @spec close_diagnostics_drawer(t(), OutputDrawer.offer() | nil) :: t()
  def close_diagnostics_drawer(%__MODULE__{} = state, revealed_offer) do
    %{close_drawer(state, :diagnostics, revealed_offer) | diagnostics_drawer: nil}
  end

  @doc "Moves the selection in the visible diagnostics drawer."
  @spec move_diagnostic_selection(t(), :previous | :next) :: t()
  def move_diagnostic_selection(%__MODULE__{} = state, direction) do
    case diagnostics_drawer(state) do
      nil -> state
      drawer -> %{state | diagnostics_drawer: DiagnosticsDrawer.move(drawer, direction)}
    end
  end

  @doc "Returns the quickfix drawer's presentation state only while it is on screen."
  @spec quickfix_drawer(t()) :: QuickfixDrawer.t() | nil
  def quickfix_drawer(%__MODULE__{} = state) do
    if Drawers.showing?(state.drawers, :quickfix), do: state.quickfix_drawer
  end

  @doc "Shows the quickfix drawer with the keyboard, highlighting the list's current entry."
  @spec open_quickfix_drawer(t()) :: t()
  def open_quickfix_drawer(%__MODULE__{} = state),
    do: %{open_drawer(state, :quickfix) | quickfix_drawer: QuickfixDrawer.new()}

  @doc "Closes the quickfix drawer and restores the drawer it covered. The list itself stays."
  @spec close_quickfix_drawer(t(), OutputDrawer.offer() | nil) :: t()
  def close_quickfix_drawer(%__MODULE__{} = state, revealed_offer),
    do: %{close_drawer(state, :quickfix, revealed_offer) | quickfix_drawer: nil}

  @doc "Moves the visible quickfix drawer's highlight one row in `list`."
  @spec move_quickfix_selection(t(), MingaEditor.Quickfix.t(), :previous | :next) :: t()
  def move_quickfix_selection(%__MODULE__{} = state, list, direction) do
    case quickfix_drawer(state) do
      nil -> state
      drawer -> %{state | quickfix_drawer: QuickfixDrawer.move(drawer, list, direction)}
    end
  end

  @doc "Drops a manual quickfix highlight after the shared list moves."
  @spec clear_quickfix_selection(t()) :: t()
  def clear_quickfix_selection(%__MODULE__{quickfix_drawer: nil} = state), do: state

  def clear_quickfix_selection(%__MODULE__{} = state),
    do: %{state | quickfix_drawer: QuickfixDrawer.clear_choice(state.quickfix_drawer)}

  @doc "Returns the descriptor and offer bound to the visible snapshot list slot."
  @spec snapshot_drawer(t()) :: SnapshotDrawer.t() | nil
  def snapshot_drawer(%__MODULE__{} = state) do
    case Drawers.top(state.drawers) do
      {:snapshot, module} -> Map.fetch!(state.snapshot_drawers, module)
      _other -> nil
    end
  end

  @doc "Returns a snapshot drawer's data, including while covered."
  @spec snapshot_drawer(t(), module()) :: SnapshotDrawer.data() | nil
  def snapshot_drawer(%__MODULE__{} = state, module) do
    case Map.get(state.snapshot_drawers, module) do
      %SnapshotDrawer{data: data} -> data
      nil -> nil
    end
  end

  @doc "Opens an ordinary snapshot drawer on the shared stack."
  @spec open_snapshot_drawer(t(), module(), SnapshotDrawer.data()) :: t()
  def open_snapshot_drawer(%__MODULE__{} = state, module, drawer) do
    state = open_drawer(state, {:snapshot, module})

    binding = module |> SnapshotDrawer.new_presentation(drawer) |> SnapshotDrawer.offer_filter()

    %{state | snapshot_drawers: Map.put(state.snapshot_drawers, module, binding)}
  end

  @doc "Updates an open snapshot drawer without moving it or changing focus."
  @spec update_snapshot_drawer(t(), module(), SnapshotDrawer.data()) :: t()
  def update_snapshot_drawer(%__MODULE__{} = state, module, drawer) do
    case Map.get(state.snapshot_drawers, module) do
      %SnapshotDrawer{data: ^drawer} ->
        state

      %SnapshotDrawer{} = binding ->
        updated = SnapshotDrawer.update(binding, drawer)

        updated =
          if Drawers.focused?(state.drawers, {:snapshot, module}),
            do: SnapshotDrawer.offer_filter(updated),
            else: updated

        %{state | snapshot_drawers: Map.replace!(state.snapshot_drawers, module, updated)}

      nil ->
        state
    end
  end

  @doc "Issues a filter offer for the visible snapshot drawer if its filter is eligible."
  @spec offer_snapshot_filter(t()) :: t()
  def offer_snapshot_filter(%__MODULE__{} = state),
    do: update_visible_snapshot(state, &SnapshotDrawer.offer_filter/1)

  @doc "Ends the visible snapshot drawer's native filter edit and withdraws its offer."
  @spec retire_snapshot_filter(t()) :: t()
  def retire_snapshot_filter(%__MODULE__{} = state),
    do: update_visible_snapshot(state, &SnapshotDrawer.end_edit/1)

  @doc "Withdraws row and filter authority belonging to a previous frontend connection."
  @spec expire_snapshot_connection(t()) :: t()
  def expire_snapshot_connection(%__MODULE__{} = state) do
    update_visible_snapshot(state, fn binding ->
      SnapshotDrawer.new_presentation(binding.descriptor, binding.data)
    end)
  end

  @spec update_visible_snapshot(t(), (SnapshotDrawer.t() -> SnapshotDrawer.t())) :: t()
  defp update_visible_snapshot(state, update) do
    case Drawers.top(state.drawers) do
      {:snapshot, module} ->
        binding = Map.fetch!(state.snapshot_drawers, module)

        case update.(binding) do
          ^binding -> state
          next -> %{state | snapshot_drawers: Map.replace!(state.snapshot_drawers, module, next)}
        end

      _other ->
        state
    end
  end

  @doc "Withdraws the drawer and restores the previous occupant of the stack."
  @spec close_snapshot_drawer(t(), module(), OutputDrawer.offer() | nil) :: t()
  def close_snapshot_drawer(%__MODULE__{} = state, module, revealed_offer) do
    state = close_drawer(state, {:snapshot, module}, revealed_offer)
    %{state | snapshot_drawers: Map.delete(state.snapshot_drawers, module)}
  end

  @doc "Returns the Show output drawer's presentation state only while it is on screen."
  @spec install_output_drawer(t()) :: InstallOutputDrawer.t() | nil
  def install_output_drawer(%__MODULE__{} = state) do
    if Drawers.showing?(state.drawers, :install_output), do: state.install_output_drawer
  end

  @doc "Shows `drawer` in the Show output drawer with the keyboard."
  @spec open_install_output_drawer(t(), InstallOutputDrawer.t()) :: t()
  def open_install_output_drawer(%__MODULE__{} = state, %InstallOutputDrawer{} = drawer),
    do: %{open_drawer(state, :install_output) | install_output_drawer: drawer}

  @doc "Installs a transition of the Show output drawer, on screen or covered by another drawer."
  @spec update_install_output_drawer(t(), InstallOutputDrawer.t()) :: t()
  def update_install_output_drawer(
        %__MODULE__{install_output_drawer: %InstallOutputDrawer{}} = state,
        drawer
      ),
      do: %{state | install_output_drawer: drawer}

  def update_install_output_drawer(%__MODULE__{} = state, _drawer), do: state

  @doc "Closes the Show output drawer and restores the drawer it covered."
  @spec close_install_output_drawer(t(), OutputDrawer.offer() | nil) :: t()
  def close_install_output_drawer(%__MODULE__{} = state, revealed_offer),
    do: %{close_drawer(state, :install_output, revealed_offer) | install_output_drawer: nil}

  @doc "Opens the tasks drawer with keyboard focus."
  @spec open_tasks_drawer(t()) :: t()
  def open_tasks_drawer(%__MODULE__{} = state), do: open_drawer(state, :tasks)

  @spec open_drawer(t(), Drawers.kind()) :: t()
  defp open_drawer(state, kind) do
    {drawers, hidden} = Drawers.open(state.drawers, kind)
    end_snapshot_edit(%{state | drawers: drawers}, hidden)
  end

  @doc "Closes the tasks drawer and brings back the drawer it covered."
  @spec close_tasks_drawer(t(), OutputDrawer.offer() | nil) :: t()
  def close_tasks_drawer(%__MODULE__{} = state, revealed_offer),
    do: close_drawer(state, :tasks, revealed_offer)

  @spec close_drawer(t(), Drawers.kind(), OutputDrawer.offer() | nil) :: t()
  defp close_drawer(state, kind, revealed_offer) do
    {drawers, revealed} = Drawers.close(state.drawers, kind)

    output =
      if revealed == :output,
        do: OutputDrawer.reveal(state.output, revealed_offer),
        else: state.output

    snapshots =
      case revealed do
        {:snapshot, module} ->
          Map.update!(state.snapshot_drawers, module, fn binding ->
            module
            |> SnapshotDrawer.new_presentation(binding.data)
            |> SnapshotDrawer.offer_filter()
          end)

        _other ->
          state.snapshot_drawers
      end

    %{state | drawers: drawers, output: output, snapshot_drawers: snapshots}
  end

  @doc "Gives the keyboard back to the editor while the drawer stays on screen."
  @spec blur_drawer(t()) :: t()
  def blur_drawer(%__MODULE__{} = state) do
    end_snapshot_edit(%{state | drawers: Drawers.blur(state.drawers)}, Drawers.top(state.drawers))
  end

  @spec end_snapshot_edit(t(), Drawers.kind() | nil) :: t()
  defp end_snapshot_edit(state, {:snapshot, module}) do
    %{
      state
      | snapshot_drawers: Map.update!(state.snapshot_drawers, module, &SnapshotDrawer.end_edit/1)
    }
  end

  defp end_snapshot_edit(state, _kind), do: state

  @doc "Gives the drawer on screen the keyboard."
  @spec focus_drawer(t()) :: t()
  def focus_drawer(%__MODULE__{} = state),
    do: offer_snapshot_filter(%{state | drawers: Drawers.focus(state.drawers)})

  @doc "Selects a tasks drawer row by its identity."
  @spec select_task_row(t(), String.t() | nil) :: t()
  def select_task_row(%__MODULE__{} = state, row_id),
    do: %{state | drawers: Drawers.select(state.drawers, row_id)}

  @doc "Applies the Tasks list query and its resolved selection."
  @spec filter_tasks(t(), String.t(), String.t() | nil) :: t()
  def filter_tasks(%__MODULE__{} = state, query, row),
    do: %{state | drawers: Drawers.filter_tasks(state.drawers, query, row)}

  @doc "Selects one of the empty tasks drawer's next steps by its index."
  @spec select_drawer_empty_action(t(), non_neg_integer()) :: t()
  def select_drawer_empty_action(%__MODULE__{} = state, index),
    do: %{state | drawers: Drawers.select_empty(state.drawers, index)}

  @doc "Shows the tasks drawer's list, or one row's diff or output."
  @spec show_drawer_view(t(), Drawers.view()) :: t()
  def show_drawer_view(%__MODULE__{} = state, view),
    do: %{state | drawers: Drawers.show(state.drawers, view)}

  @doc "Scrolls the tasks drawer's diff or output view, optionally selecting a reference on that row."
  @spec scroll_drawer(t(), non_neg_integer(), non_neg_integer()) :: t()
  def scroll_drawer(%__MODULE__{} = state, offset, reference \\ 0),
    do: %{state | drawers: Drawers.scroll(state.drawers, offset, reference)}

  @doc "Asks the tasks drawer to confirm stopping a row's task, or clears the question."
  @spec confirm_drawer_stop(t(), {String.t(), {String.t(), String.t()}} | nil) :: t()
  def confirm_drawer_stop(%__MODULE__{} = state, row_id),
    do: %{state | drawers: Drawers.confirm_stop(state.drawers, row_id)}

  @doc "Remembers the start of a two-key drawer binding, or clears it with nil."
  @spec await_drawer_key(t(), Minga.Keymap.Bindings.node_t() | nil) :: t()
  def await_drawer_key(%__MODULE__{} = state, prefix),
    do: %{state | drawers: Drawers.await_key(state.drawers, prefix)}

  @doc "Ignores the drawer's single-letter actions until `until_ms` (or clears arming when nil)."
  @spec arm_drawer(t(), integer() | nil) :: t()
  def arm_drawer(%__MODULE__{} = state, until_ms),
    do: %{state | drawers: Drawers.arm(state.drawers, until_ms)}

  @doc "Remembers the last `{canonical_root, digest}` pair that auto-opened the Project Trust drawer."
  @spec record_project_trust_prompted(t(), {String.t(), String.t()}) :: t()
  def record_project_trust_prompted(%__MODULE__{} = state, {root, digest})
      when is_binary(root) and is_binary(digest),
      do: %{state | project_trust_prompted: {root, digest}}

  @doc "Clears any remembered Project Trust auto-prompt deduplication."
  @spec clear_project_trust_prompted(t()) :: t()
  def clear_project_trust_prompted(%__MODULE__{} = state),
    do: %{state | project_trust_prompted: nil}

  # ── Sidebar and Observatory lifecycle ─────────────────────────────────────

  @doc "Returns the focused sidebar aggregate."
  @spec sidebars(t()) :: Sidebars.t()
  def sidebars(%__MODULE__{sidebars: sidebars}), do: sidebars

  @doc "Returns the active native sidebar id."
  @spec sidebar_active_id(t()) :: String.t() | nil
  def sidebar_active_id(%__MODULE__{sidebars: sidebars}), do: Sidebars.active_id(sidebars)

  @doc "Selects the active native sidebar id."
  @spec select_sidebar(t(), String.t() | nil) :: t()
  def select_sidebar(%__MODULE__{} = state, id),
    do: %{state | sidebars: Sidebars.select(state.sidebars, id)}

  @doc "Returns the BEAM Observatory lifecycle value."
  @spec observatory(t()) :: Observatory.t()
  def observatory(%__MODULE__{sidebars: sidebars}), do: Sidebars.observatory(sidebars)

  @doc "Returns true when the BEAM Observatory sidebar is visible."
  @spec observatory_visible?(t()) :: boolean()
  def observatory_visible?(%__MODULE__{} = state),
    do: state |> observatory() |> Observatory.visible?()

  @doc "Opens and selects the BEAM Observatory sidebar."
  @spec open_observatory(t(), Observatory.timer() | nil) :: t()
  def open_observatory(%__MODULE__{} = state, timer),
    do: %{state | sidebars: Sidebars.open_observatory(state.sidebars, timer)}

  @doc "Closes the BEAM Observatory sidebar."
  @spec close_observatory(t()) :: t()
  def close_observatory(%__MODULE__{} = state),
    do: %{state | sidebars: Sidebars.close_observatory(state.sidebars)}

  @doc "Returns the Sessions sidebar presentation state."
  @spec sessions_sidebar(t()) :: MingaEditor.State.SessionsSidebar.t()
  def sessions_sidebar(%__MODULE__{sidebars: sidebars}), do: Sidebars.sessions_sidebar(sidebars)

  @doc "Returns true when the Sessions sidebar is visible."
  @spec sessions_sidebar_visible?(t()) :: boolean()
  def sessions_sidebar_visible?(%__MODULE__{} = state),
    do: sessions_sidebar(state).visible?

  @doc "Returns true when the Sessions sidebar is visible and holds focus."
  @spec sessions_sidebar_focused?(t()) :: boolean()
  def sessions_sidebar_focused?(%__MODULE__{} = state) do
    sidebar = sessions_sidebar(state)
    sidebar.visible? and sidebar.focused?
  end

  @doc "Replaces the Sessions sidebar presentation state."
  @spec put_sessions_sidebar(t(), MingaEditor.State.SessionsSidebar.t()) :: t()
  def put_sessions_sidebar(%__MODULE__{} = state, %MingaEditor.State.SessionsSidebar{} = sidebar),
    do: %{state | sidebars: Sidebars.put_sessions_sidebar(state.sidebars, sidebar)}

  @doc "Expires a matching Observatory refresh token."
  @spec expire_observatory_refresh(t(), reference()) :: {:collect | :stale, t()}
  def expire_observatory_refresh(%__MODULE__{} = state, token) do
    case Sidebars.expire_observatory(state.sidebars, token) do
      {result, sidebars} -> {result, %{state | sidebars: sidebars}}
    end
  end

  @doc "Completes a matching Observatory refresh and installs the next timer."
  @spec complete_observatory_refresh(
          t(),
          reference(),
          MingaEditor.Observatory.Data.t(),
          Observatory.timer()
        ) :: {:accepted | :stale, t()}
  def complete_observatory_refresh(%__MODULE__{} = state, token, data, next_timer) do
    case Sidebars.complete_observatory(state.sidebars, token, data, next_timer) do
      {result, sidebars} -> {result, %{state | sidebars: sidebars}}
    end
  end

  @doc "Replaces Observatory data without changing refresh correlation."
  @spec replace_observatory_data(t(), MingaEditor.Observatory.Data.t() | nil) :: t()
  def replace_observatory_data(%__MODULE__{} = state, data),
    do: %{state | sidebars: Sidebars.replace_observatory_data(state.sidebars, data)}

  @doc "Shows or dismisses the Observatory process inspection."
  @spec inspect_observatory(t(), MingaEditor.Observatory.Inspection.t() | nil) :: t()
  def inspect_observatory(%__MODULE__{} = state, inspection),
    do: %{state | sidebars: Sidebars.inspect_observatory(state.sidebars, inspection)}

  @doc "Toggles expansion for an Observatory supervisor node."
  @spec toggle_observatory_node(t(), pid()) :: t()
  def toggle_observatory_node(%__MODULE__{} = state, pid) when is_pid(pid),
    do: %{state | sidebars: Sidebars.toggle_observatory_node(state.sidebars, pid)}

  @doc "Selects an Observatory process node without changing its offer."
  @spec select_observatory_node(t(), pid()) :: t()
  def select_observatory_node(%__MODULE__{} = state, pid) when is_pid(pid),
    do: %{state | sidebars: Sidebars.select_observatory_node(state.sidebars, pid)}

  @spec refresh_observatory_offer(t()) :: t()
  def refresh_observatory_offer(%__MODULE__{} = state),
    do: %{state | sidebars: Sidebars.refresh_observatory_offer(state.sidebars)}

  # ── Tab bar ────────────────────────────────────────────────────────────────

  @doc "Returns the tab bar state, or nil."
  @spec tab_bar(t()) :: TabBar.t() | nil
  def tab_bar(%__MODULE__{tab_bar: tab_bar}), do: tab_bar

  @doc "Installs the ordinary tab bar."
  @spec install_tab_bar(t(), TabBar.t() | nil) :: t()
  def install_tab_bar(%__MODULE__{} = state, %TabBar{} = tab_bar), do: %{state | tab_bar: tab_bar}
  def install_tab_bar(%__MODULE__{} = state, nil), do: %{state | tab_bar: nil}

  @doc "Retires every exact reference to a dead buffer from the Traditional shell state."
  @spec retire_buffer(t(), pid()) :: t()
  def retire_buffer(%__MODULE__{tab_bar: %TabBar{} = tab_bar} = state, buffer_pid)
      when is_pid(buffer_pid) do
    %{state | tab_bar: TabBar.scrub_dead_buffer(tab_bar, buffer_pid)}
    |> retire_modal_for_buffer(buffer_pid)
  end

  def retire_buffer(%__MODULE__{} = state, buffer_pid) when is_pid(buffer_pid) do
    retire_modal_for_buffer(state, buffer_pid)
  end

  @spec retire_modal_for_buffer(t(), pid()) :: t()
  defp retire_modal_for_buffer(
         %__MODULE__{modal: {:conflict, %ConflictPayload{buffer: buffer_pid}}} = state,
         buffer_pid
       ) do
    state
    |> dismiss_modal(nil)
    |> dismiss_notice()
  end

  defp retire_modal_for_buffer(
         %__MODULE__{modal: {:completion, %CompletionPayload{buffer: buffer_pid}}} = state,
         buffer_pid
       ) do
    dismiss_modal(state, nil)
  end

  defp retire_modal_for_buffer(%__MODULE__{} = state, _buffer_pid), do: state

  # ── Agent presentation and inline surfaces ────────────────────────────────

  @doc "Returns the focused agent-surface owner."
  @spec agent_surfaces(t()) :: AgentSurfaces.t()
  def agent_surfaces(%__MODULE__{agent_surfaces: surfaces}), do: surfaces

  @doc "Returns the agent presentation cache."
  @spec agent(t()) :: AgentState.t()
  def agent(%__MODULE__{agent_surfaces: surfaces}),
    do: AgentSurfaces.presentation(surfaces)

  @doc "Replaces the agent presentation cache."
  @spec replace_agent(t(), AgentState.t()) :: t()
  def replace_agent(%__MODULE__{} = state, %AgentState{} = agent),
    do: %{state | agent_surfaces: AgentSurfaces.replace_presentation(state.agent_surfaces, agent)}

  # ── Modal overlay ──────────────────────────────────────────────────────────

  @doc "Returns the active modal overlay value (`:none` when no modal is open)."
  @spec modal(t()) :: ModalOverlay.t()
  def modal(%__MODULE__{modal: modal}), do: modal

  @doc "Opens an exact modal value through the non-overwriting modal gate."
  @spec open_modal(t(), ModalOverlay.active(), OutputDrawer.offer() | nil) :: t()
  def open_modal(%__MODULE__{} = state, modal, revealed_offer) do
    next = ModalOverlay.open(state.modal, modal)
    if next == modal, do: install_modal(state, next, revealed_offer), else: state
  end

  @doc "Transitions to an exact modal value while keeping conflict sticky."
  @spec transition_modal(t(), ModalOverlay.active(), OutputDrawer.offer() | nil) :: t()
  def transition_modal(%__MODULE__{} = state, modal, revealed_offer) do
    next = ModalOverlay.transition(state.modal, modal)

    if ModalOverlay.match(state.modal, :conflict) and next == state.modal,
      do: state,
      else: install_modal(state, next, revealed_offer)
  end

  @doc "Closes a completed modal."
  @spec close_modal(t(), OutputDrawer.offer() | nil) :: t()
  def close_modal(%__MODULE__{} = state, revealed_offer),
    do: %{install_modal(state, ModalOverlay.close(state.modal), revealed_offer) | act_menu: nil}

  @doc "Dismisses a canceled modal."
  @spec dismiss_modal(t(), OutputDrawer.offer() | nil) :: t()
  def dismiss_modal(%__MODULE__{} = state, revealed_offer),
    do: install_modal(state, ModalOverlay.dismiss(state.modal), revealed_offer)

  @spec install_modal(t(), ModalOverlay.t(), OutputDrawer.offer() | nil) :: t()
  defp install_modal(state, modal, revealed_offer) do
    state =
      case {switcher_modal?(state.modal), switcher_modal?(modal)} do
        {false, true} ->
          open_drawer(state, :switcher)

        {true, false} ->
          close_drawer(state, :switcher, revealed_offer)

        _unchanged ->
          state
      end

    put_modal(state, modal)
  end

  @doc "True when this modal occupies the switcher drawer slot."
  @spec switcher_modal?(ModalOverlay.t()) :: boolean()
  def switcher_modal?({:picker, %{picker_ui: %{source: SwitcherSource}}}), do: true
  def switcher_modal?(_modal), do: false

  @spec put_modal(t(), ModalOverlay.t()) :: t()
  defp put_modal(
         %__MODULE__{modal: {:picker, %{picker_ui: %{query_generation: generation}}}} = state,
         {:picker, %{picker_ui: %{query_generation: generation}}} = modal
       ),
       do: %{state | modal: modal}

  # Completion responses can arrive while the menu owns input. They can update
  # or retire their own surface, not the menu layered over it.
  defp put_modal(%__MODULE__{modal: :none} = state, {:completion, _} = modal),
    do: %{state | modal: modal}

  defp put_modal(%__MODULE__{modal: {:completion, _}} = state, {:completion, _} = modal),
    do: %{state | modal: modal}

  defp put_modal(%__MODULE__{modal: {:completion, _}} = state, :none),
    do: %{state | modal: :none}

  defp put_modal(state, modal) do
    state = %{state | modal: modal, act_menu: nil}
    if modal == :none, do: state, else: retire_snapshot_filter(state)
  end

  @doc "Installs or replaces the active completion value."
  @spec put_modal_completion(t(), Minga.Editing.Completion.t()) :: t()
  def put_modal_completion(%__MODULE__{} = state, %Minga.Editing.Completion{} = completion),
    do: %{state | modal: ModalOverlay.put_completion(state.modal, completion)}

  @doc "Updates the active completion value."
  @spec update_modal_completion(t(), (Minga.Editing.Completion.t() ->
                                        Minga.Editing.Completion.t())) ::
          t()
  def update_modal_completion(%__MODULE__{} = state, update),
    do: %{state | modal: ModalOverlay.update_completion(state.modal, update)}

  @doc "Updates completion and records explicit user navigation."
  @spec navigate_modal_completion(t(), (Minga.Editing.Completion.t() ->
                                          Minga.Editing.Completion.t())) ::
          t()
  def navigate_modal_completion(%__MODULE__{} = state, update),
    do: %{state | modal: ModalOverlay.navigate_completion(state.modal, update)}

  @doc "Records completion trigger lifecycle with explicit tab, pane, and buffer context."
  @spec put_modal_completion_trigger(
          t(),
          MingaEditor.CompletionTrigger.t(),
          Tab.id() | nil,
          pos_integer(),
          Window.id() | nil,
          pid() | nil
        ) :: t()
  def put_modal_completion_trigger(
        %__MODULE__{} = state,
        trigger,
        active_tab_id,
        presentation_generation,
        active_window_id \\ nil,
        active_buffer \\ nil
      ),
      do: %{
        state
        | modal:
            ModalOverlay.put_completion_trigger(
              state.modal,
              trigger,
              active_tab_id,
              presentation_generation,
              active_window_id,
              active_buffer
            )
      }

  @doc "Dismisses stale completion using the now-active tab, pane, and buffer context."
  @spec dismiss_stale_modal_completion(t(), Tab.id() | nil, Window.id() | nil, pid() | nil) ::
          t()
  def dismiss_stale_modal_completion(
        %__MODULE__{} = state,
        active_tab_id,
        active_window_id \\ nil,
        active_buffer \\ nil
      ),
      do: %{
        state
        | modal:
            ModalOverlay.dismiss_if_stale(
              state.modal,
              active_tab_id,
              active_window_id,
              active_buffer
            )
      }

  # ── Inline agent surfaces ──────────────────────────────────────────────────

  @doc "Returns the inline ask store."
  @spec inline_asks(t()) :: InlineAsk.store()
  def inline_asks(%__MODULE__{agent_surfaces: surfaces}), do: AgentSurfaces.asks(surfaces)

  @doc "Activates or replaces an inline ask."
  @spec activate_inline_ask(t(), InlineAsk.t()) :: t()
  def activate_inline_ask(%__MODULE__{} = state, %InlineAsk{} = ask),
    do: %{state | agent_surfaces: AgentSurfaces.activate_ask(state.agent_surfaces, ask)}

  @doc "Replaces an inline ask after a leaf transition."
  @spec replace_inline_ask(t(), InlineAsk.t()) :: t()
  def replace_inline_ask(%__MODULE__{} = state, %InlineAsk{} = ask),
    do: %{state | agent_surfaces: AgentSurfaces.replace_ask(state.agent_surfaces, ask)}

  @doc "Cancels an inline ask and returns its session pid."
  @spec cancel_inline_ask(t(), pid() | nil) :: {t(), pid() | nil}
  def cancel_inline_ask(%__MODULE__{} = state, buffer_pid) do
    {surfaces, session_pid} = AgentSurfaces.cancel_ask(state.agent_surfaces, buffer_pid)
    {%{state | agent_surfaces: surfaces}, session_pid}
  end

  @doc "Returns the inline edit store."
  @spec inline_edits(t()) :: InlineEdit.store()
  def inline_edits(%__MODULE__{agent_surfaces: surfaces}), do: AgentSurfaces.edits(surfaces)

  @doc "Activates or replaces an inline edit."
  @spec activate_inline_edit(t(), InlineEdit.t()) :: t()
  def activate_inline_edit(%__MODULE__{} = state, %InlineEdit{} = edit),
    do: %{state | agent_surfaces: AgentSurfaces.activate_edit(state.agent_surfaces, edit)}

  @doc "Replaces an inline edit after a leaf transition."
  @spec replace_inline_edit(t(), InlineEdit.t()) :: t()
  def replace_inline_edit(%__MODULE__{} = state, %InlineEdit{} = edit),
    do: %{state | agent_surfaces: AgentSurfaces.replace_edit(state.agent_surfaces, edit)}

  @doc "Cancels an inline edit and returns its session pid."
  @spec cancel_inline_edit(t(), pid() | nil) :: {t(), pid() | nil}
  def cancel_inline_edit(%__MODULE__{} = state, buffer_pid) do
    {surfaces, session_pid} = AgentSurfaces.cancel_edit(state.agent_surfaces, buffer_pid)
    {%{state | agent_surfaces: surfaces}, session_pid}
  end

  # ── Tool prompt lifecycle ──────────────────────────────────────────────────

  @doc "Returns the focused tool-prompt owner."
  @spec tool_prompts(t()) :: ToolPrompts.t()
  def tool_prompts(%__MODULE__{tool_prompts: prompts}), do: prompts

  @doc "Returns whether a tool was declined or is already queued."
  @spec tool_prompt_decided?(t(), atom()) :: boolean()
  def tool_prompt_decided?(%__MODULE__{} = state, tool_name),
    do: ToolPrompts.decided?(state.tool_prompts, tool_name)

  @doc "Queues a missing tool once."
  @spec enqueue_tool_prompt(t(), atom()) :: t()
  def enqueue_tool_prompt(%__MODULE__{} = state, tool_name),
    do: %{state | tool_prompts: ToolPrompts.enqueue(state.tool_prompts, tool_name)}

  @doc "Replaces tool-prompt decisions and pending queue atomically."
  @spec replace_tool_prompts(t(), [atom()], MapSet.t(atom())) :: t()
  def replace_tool_prompts(%__MODULE__{} = state, queue, %MapSet{} = declined)
      when is_list(queue),
      do: %{state | tool_prompts: ToolPrompts.replace(state.tool_prompts, queue, declined)}

  @doc "Advances to the next missing-tool prompt."
  @spec advance_tool_prompt(t()) :: t()
  def advance_tool_prompt(%__MODULE__{} = state),
    do: %{state | tool_prompts: ToolPrompts.advance(state.tool_prompts)}

  # ── Input lifecycle ────────────────────────────────────────────────────────

  @doc "Returns Traditional input state."
  @spec input(t()) :: InputState.t()
  def input(%__MODULE__{input: input}), do: input

  @doc "Returns the renderer-authored click-region value."
  @spec click_regions(t()) :: ClickRegions.t()
  def click_regions(%__MODULE__{input: input}), do: InputState.click_regions(input)

  @doc "Installs the modeline click regions from one render, or one already-correlated click-region value."
  @spec install_click_regions(
          t(),
          [MingaEditor.Shell.Traditional.Modeline.click_region()] | ClickRegions.t()
        ) :: t()
  def install_click_regions(%__MODULE__{} = state, regions),
    do: %{state | input: InputState.install_click_regions(state.input, regions)}

  @doc "Returns the modeline command under a rendered column."
  @spec modeline_command_at(t(), non_neg_integer()) :: atom() | nil
  def modeline_command_at(%__MODULE__{input: input}, col),
    do: InputState.modeline_command_at(input, col)

  @doc "Resets all renderer-authored click regions."
  @spec reset_click_regions(t()) :: t()
  def reset_click_regions(%__MODULE__{} = state),
    do: %{state | input: InputState.reset_click_regions(state.input)}

  @doc "Begins a new space-leader generation for its original editing target."
  @spec begin_space_leader(t(), SpaceLeader.target()) :: {SpaceLeader.generation(), t()}
  def begin_space_leader(%__MODULE__{} = state, target) do
    {generation, input} = InputState.begin_space_leader(state.input, target)
    {generation, %{state | input: input}}
  end

  @doc "Records the current space-leader timer."
  @spec install_space_leader_timer(t(), SpaceLeader.generation(), reference()) :: t()
  def install_space_leader_timer(%__MODULE__{} = state, generation, timer),
    do: %{state | input: InputState.install_space_leader_timer(state.input, generation, timer)}

  @doc "Expires only the matching space-leader generation."
  @spec expire_space_leader(t(), SpaceLeader.generation()) :: {:expired | :stale, t()}
  def expire_space_leader(%__MODULE__{} = state, generation) do
    case InputState.expire_space_leader(state.input, generation) do
      {result, input} -> {result, %{state | input: input}}
    end
  end

  @doc "Returns whether the space-leader window is pending."
  @spec space_leader_pending?(t()) :: boolean()
  def space_leader_pending?(%__MODULE__{input: input}),
    do: InputState.space_leader_pending?(input)

  @doc "Returns the editing target captured at the start of the pending space gesture."
  @spec space_leader_target(t()) :: SpaceLeader.target()
  def space_leader_target(%__MODULE__{input: input}), do: InputState.space_leader_target(input)

  @doc "Returns the current space-leader timer handle."
  @spec space_leader_timer(t()) :: reference() | nil
  def space_leader_timer(%__MODULE__{input: input}), do: InputState.space_leader_timer(input)

  @doc "Resets the current space-leader window."
  @spec reset_space_leader(t()) :: t()
  def reset_space_leader(%__MODULE__{} = state),
    do: %{state | input: InputState.reset_space_leader(state.input)}
end
