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

  import Bitwise

  alias MingaEditor.Agent.TranscriptNav
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.State, as: EditorState

  @ctrl MingaEditor.Input.mod_ctrl()

  # Normal-mode keys the chat hands to the mode FSM: leader, command line,
  # eval line, and transcript search.
  @mode_fsm_entry_keys [{?\s, 0}, {?:, 0}, {?/, 0}, {?n, 0}, {?N, 0}]

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(%{workspace: %{keymap_scope: :agent}} = state, cp, mods) do
    panel = state.workspace.agent_ui.panel

    # A focused draft, a pending sequence (leader, describe-key), and an open
    # command line, search, or eval prompt all own the key before navigation.
    if panel.input_focused or Minga.Editing.owns_next_key?(state) do
      {:passthrough, state}
    else
      handle_transcript_key(state, cp, mods)
    end
  end

  def handle_key(state, _cp, _mods), do: {:passthrough, state}

  # ── Chat navigation ─────────────────────────────────────────────────────

  @spec handle_chat_nav(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_chat_nav(state, cp, mods) do
    case chat_nav_command(cp, mods) do
      {:step, direction} -> {:handled, step_transcript_item(state, direction)}
      :bottom -> {:handled, jump_to_bottom(state)}
      {:page, fun} -> {:handled, page_chat(state, fun)}
      :passthrough -> {:passthrough, state}
    end
  end

  @spec handle_transcript_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp handle_transcript_key(state, cp, mods) do
    binding_state = Minga.Editing.binding_state(state)

    case chat_nav_command(cp, mods) do
      # Visual and insert input belong to the mode FSM.
      _command when binding_state not in [:normal, :cua] -> {:passthrough, state}
      {:step, direction} -> {:handled, step_transcript_item(state, direction)}
      :bottom -> {:handled, jump_to_bottom(state)}
      {:page, fun} -> {:handled, page_chat(state, fun)}
      :passthrough -> unclaimed_key(state, binding_state, {cp, mods})
    end
  end

  @spec unclaimed_key(EditorState.t(), :normal | :cua, {non_neg_integer(), non_neg_integer()}) ::
          MingaEditor.Input.Handler.result()
  defp unclaimed_key(state, :normal, key) when key in @mode_fsm_entry_keys,
    do: {:passthrough, state}

  # CUA editing shortcuts (Cmd+Z and friends) stop here too: the surface does
  # not edit the file behind it. Cmd+S still saves through the macOS menu.
  defp unclaimed_key(state, _binding_state, _key), do: {:handled, state}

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
          {:step, :next | :prev} | :bottom | {:page, :page_down | :page_up} | :passthrough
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
