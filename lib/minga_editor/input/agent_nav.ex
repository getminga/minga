defmodule MingaEditor.Input.AgentNav do
  @moduledoc """
  Thin input handler for agent chat navigation.

  When the agent chat window is focused and the prompt input is not
  focused, this handler maps common Vim navigation keys onto the
  semantic transcript scroll state.

  Domain-specific bindings (collapse, copy, focus input, session, etc.)
  are handled by the agent scope trie in `Scoped`, which runs earlier
  in the handler chain.

  ## Unclaimed keys

  Unclaimed keys stop on the transcript instead of editing the source behind it. The leader, command line, and search keys pass through to the mode FSM, as do all keys while a sequence or prompt owns input.

  ## Side panel usage

  `AgentPanel` uses the same transcript navigation while handling panel input.
  """

  @behaviour MingaEditor.Input.Handler

  @type state :: MingaEditor.Input.Handler.handler_state()
  @typep navigation :: {:step, :next | :prev} | :bottom | {:page, :page_down | :page_up}
  @typep route :: navigation() | :consume | :passthrough | :start_search_passthrough

  import Bitwise

  alias MingaEditor.Agent.TranscriptNav
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Commands.AgentSubStates
  alias MingaEditor.State, as: EditorState

  @ctrl MingaEditor.Input.mod_ctrl()

  # Normal-mode keys the chat hands to the mode FSM: leader, command line,
  # eval line, and transcript search.
  @mode_fsm_entry_keys [{?\s, 0}, {?:, 0}, {?/, 0}, {?n, 0}, {?N, 0}]

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(state, cp, mods), do: apply_route(state, route_key(state, {cp, mods}))

  @doc "Checks whether transcript navigation prevents a key from reaching the mode FSM."
  @spec consumes_key?(EditorState.t(), Minga.Keymap.Bindings.key()) :: boolean()
  def consumes_key?(state, key),
    do: route_key(state, key) not in [:passthrough, :start_search_passthrough]

  # ── Chat navigation ─────────────────────────────────────────────────────

  @spec handle_chat_nav(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_chat_nav(state, cp, mods), do: apply_route(state, chat_nav_command(cp, mods))

  @spec route_key(EditorState.t(), Minga.Keymap.Bindings.key()) :: route()
  defp route_key(%{workspace: %{keymap_scope: :agent}} = state, key) do
    binding_state = Minga.Editing.binding_state(state)

    # A focused draft, pending sequence, or mode prompt owns input before navigation.
    if state.workspace.agent_ui.panel.input_focused or Minga.Editing.owns_next_key?(state) or
         binding_state not in [:normal, :cua] do
      :passthrough
    else
      transcript_route(binding_state, key)
    end
  end

  defp route_key(_state, _key), do: :passthrough

  @spec transcript_route(:normal | :cua, Minga.Keymap.Bindings.key()) :: route()
  defp transcript_route(:normal, {?/, 0}), do: :start_search_passthrough
  defp transcript_route(:normal, key) when key in @mode_fsm_entry_keys, do: :passthrough

  # CUA editing shortcuts (Cmd+Z and friends) stop here too. Cmd+S still saves through the macOS menu.
  defp transcript_route(_binding_state, {cp, mods}) do
    case chat_nav_command(cp, mods) do
      :passthrough -> :consume
      command -> command
    end
  end

  @spec apply_route(EditorState.t(), route()) ::
          MingaEditor.Input.Handler.result()
  defp apply_route(state, {:step, direction}),
    do: {:handled, step_transcript_item(state, direction)}

  defp apply_route(state, :bottom), do: {:handled, jump_to_bottom(state)}
  defp apply_route(state, {:page, fun}), do: {:handled, page_chat(state, fun)}
  defp apply_route(state, :consume), do: {:handled, state}
  defp apply_route(state, :passthrough), do: {:passthrough, state}

  defp apply_route(state, :start_search_passthrough),
    do: {:passthrough, AgentSubStates.start_search(state)}

  @spec step_transcript_item(EditorState.t(), :next | :prev) :: EditorState.t()
  defp step_transcript_item(state, direction) do
    ui = state.workspace.agent_ui
    items = TranscriptNav.items(ui.panel.transcript)

    if items == [] do
      scroll_fun =
        if direction == :next, do: &UIState.scroll_down(&1, 1), else: &UIState.scroll_up(&1, 1)

      state
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(scroll_fun.(ui))
      |> unpin_agent_chat_window()
    else
      seed =
        cond do
          ui.panel.focused_transcript_item != nil ->
            ui.panel.focused_transcript_item

          ui.panel.scroll.pinned ->
            nil

          ui.panel.viewport_anchor != nil ->
            TranscriptNav.resolve_anchor(items, ui.panel.transcript, ui.panel.viewport_anchor)

          true ->
            TranscriptNav.item_at_scroll(ui.panel.transcript, items, ui.panel.scroll)
        end

      next = TranscriptNav.step(items, seed, direction)
      updated_ui = ui |> UIState.focus_transcript_item(next) |> sync_scroll_to_item(next)

      state
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(updated_ui)
      |> unpin_agent_chat_window()
    end
  end

  @spec jump_to_bottom(EditorState.t()) :: EditorState.t()
  defp jump_to_bottom(state) do
    ui = state.workspace.agent_ui
    items = TranscriptNav.items(ui.panel.transcript)

    updated_ui =
      ui
      |> UIState.focus_latest_transcript_item(items)
      |> UIState.scroll_to_bottom()
      |> UIState.trigger_scroll_command(:bottom)

    state
    |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(updated_ui)
    |> unpin_agent_chat_window()
  end

  @spec page_chat(EditorState.t(), :page_down | :page_up) :: EditorState.t()
  defp page_chat(state, :page_down) do
    ui = state.workspace.agent_ui

    updated_ui =
      if ui.panel.scroll.pinned do
        UIState.clear_transcript_focus(ui)
      else
        ui
        |> UIState.scroll_down(10)
        |> UIState.clear_transcript_focus()
        |> UIState.trigger_scroll_command(:page_down)
      end

    state
    |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(updated_ui)
    |> unpin_agent_chat_window()
  end

  defp page_chat(state, :page_up) do
    updated_ui =
      state.workspace.agent_ui
      |> UIState.scroll_up(10)
      |> UIState.clear_transcript_focus()
      |> UIState.trigger_scroll_command(:page_up)

    state
    |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(updated_ui)
    |> unpin_agent_chat_window()
  end

  @spec sync_scroll_to_item(UIState.t(), TranscriptNav.target() | nil) :: UIState.t()
  defp sync_scroll_to_item(ui, {entry_id, _block_index}) do
    case TranscriptProjection.start_line(ui.panel.transcript, entry_id) do
      line when is_integer(line) -> UIState.set_scroll(ui, line)
      nil -> ui
    end
  end

  defp sync_scroll_to_item(ui, nil), do: ui

  @spec chat_nav_command(non_neg_integer(), non_neg_integer()) ::
          navigation() | :passthrough
  defp chat_nav_command(?j, 0), do: {:step, :next}
  defp chat_nav_command(?k, 0), do: {:step, :prev}

  defp chat_nav_command(?d, mods) when band(mods, @ctrl) != 0,
    do: {:page, :page_down}

  defp chat_nav_command(?u, mods) when band(mods, @ctrl) != 0,
    do: {:page, :page_up}

  defp chat_nav_command(?G, 0), do: :bottom
  defp chat_nav_command(_cp, _mods), do: :passthrough

  @spec unpin_agent_chat_window(EditorState.t()) :: EditorState.t()
  defp unpin_agent_chat_window(state) do
    case MingaEditor.State.Windows.active_struct(state.workspace.windows) do
      %{id: win_id, content: {:agent_chat, _id}} ->
        %{
          state
          | workspace:
              MingaEditor.Session.State.set_windows(
                state.workspace,
                MingaEditor.State.Windows.set_pinned(state.workspace.windows, win_id, false)
              )
        }

      _other ->
        state
    end
  end
end
