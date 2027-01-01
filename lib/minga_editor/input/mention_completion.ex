defmodule MingaEditor.Input.MentionCompletion do
  @moduledoc """
  Input handler for @-mention file completion in the agent prompt.

  Active when `panel.mention_completion` is non-nil and the panel input is focused. Handles Up and Down (move), Tab (select: fill the row in without running it), Shift+Tab (previous), Enter (accept), Escape (cancel), Backspace (narrow/cancel), and printable chars (narrow candidates). `MingaEditor.Agent.MentionCompletion.key_hints/1` names these keys on the composer's border.

  Enter with a modifier (⌥↩ queue, ⌘↩ send) is the composer's own key, not the popup's: it closes the completion and passes through, so a press right after typing a mention is never swallowed (#4260).
  """

  @behaviour MingaEditor.Input.Handler

  @type state :: MingaEditor.Input.Handler.handler_state()

  alias MingaEditor.Commands.Agent, as: AgentCommands

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()

  # Agent scope: mention completion active in insert mode
  def handle_key(%{workspace: %{keymap_scope: :agent}} = state, cp, mods) do
    panel = state.workspace.agent_ui.panel

    if panel.input_focused and panel.mention_completion != nil do
      complete_or_pass(state, cp, mods)
    else
      {:passthrough, state}
    end
  end

  # Editor scope: mention completion active in side panel
  def handle_key(%{workspace: %{keymap_scope: :editor}} = state, cp, mods) do
    panel = state.workspace.agent_ui.panel

    if panel.visible and panel.input_focused and panel.mention_completion != nil do
      complete_or_pass(state, cp, mods)
    else
      {:passthrough, state}
    end
  end

  def handle_key(state, _cp, _mods) do
    {:passthrough, state}
  end

  @enter 13
  @escape 27
  @alt 0x04
  @cmd 0x08

  # Modified Enter closes the popup and reaches the composer's binding.
  @spec complete_or_pass(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp complete_or_pass(state, @enter, mods) when mods != 0,
    do: {:passthrough, AgentCommands.handle_mention_key(state, @escape, 0)}

  # An empty/pending model or skill inventory must not swallow a manual submission.
  defp complete_or_pass(
         %{
           workspace: %{
             agent_ui: %{panel: %{mention_completion: %{model_session: _, candidates: []}}}
           }
         } = state,
         cp,
         0
       )
       when cp in [@enter, 9],
       do: {:passthrough, AgentCommands.handle_mention_key(state, @escape, 0)}

  defp complete_or_pass(
         %{
           workspace: %{
             agent_ui: %{panel: %{mention_completion: %{skill_session: _, candidates: []}}}
           }
         } = state,
         cp,
         0
       )
       when cp in [@enter, 9],
       do: {:passthrough, AgentCommands.handle_mention_key(state, @escape, 0)}

  # Plain Enter on an exact reserved /skill:plan or /skill:off:plan command must submit it
  # instead of replacing it with a longer matching skill name; Tab and mouse click still select.
  defp complete_or_pass(
         %{
           workspace: %{
             agent_ui: %{panel: %{mention_completion: %{skill_session: _, prefix: prefix}}}
           }
         } = state,
         @enter,
         0
       )
       when is_binary(prefix) do
    if String.downcase(prefix) in ["skill:plan", "skill:off:plan"] do
      {:passthrough, AgentCommands.handle_mention_key(state, @escape, 0)}
    else
      {:handled, AgentCommands.handle_mention_key(state, @enter, 0)}
    end
  end

  # In model completion, → opens the selected model's thinking levels, and ← returns from them.
  defp complete_or_pass(
         %{workspace: %{agent_ui: %{panel: %{mention_completion: %{model_level_choice: _}}}}} =
           state,
         cp,
         0
       )
       when cp in [57_350, 0xF702, 0x445B1B],
       do: {:handled, AgentCommands.handle_mention_key(state, cp, 0)}

  defp complete_or_pass(
         %{workspace: %{agent_ui: %{panel: %{mention_completion: %{model_session: _}}}}} = state,
         cp,
         0
       )
       when cp in [57_351, 0xF703, 0x435B1B],
       do: {:handled, AgentCommands.handle_mention_key(state, cp, 0)}

  # Horizontal movement belongs to the composer, not the completion query.
  defp complete_or_pass(state, cp, _mods)
       when cp in [57_350, 57_351, 0xF702, 0xF703, 0x435B1B, 0x445B1B],
       do: {:passthrough, AgentCommands.handle_mention_key(state, @escape, 0)}

  # A ⌘ chord is the composer's or the agent's key, never text for the query: ⌘. must still stop the agent.
  defp complete_or_pass(state, cp, mods)
       when cp >= 32 and Bitwise.band(mods, @cmd) != 0,
       do: {:passthrough, AgentCommands.handle_mention_key(state, @escape, 0)}

  # ⌥. is the Linux/terminal CUA Stop chord: close completion and pass through to Stop.
  defp complete_or_pass(state, ?., @alt),
    do: {:passthrough, AgentCommands.handle_mention_key(state, @escape, 0)}

  defp complete_or_pass(state, cp, mods),
    do: {:handled, AgentCommands.handle_mention_key(state, cp, mods)}
end
