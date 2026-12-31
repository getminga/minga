defmodule MingaEditor.Input.CUA.SpaceTarget do
  @moduledoc """
  Where a CUA space-leader space goes, derived once from the focused surface when SPC arrives.

  `CUA.SpaceLeader` records the focused surface when a native Space press begins. `CUA.TUISpaceLeader` uses it to decide whether to insert immediately or wait for a literal Space before replacing a selection. A file hidden behind another surface is never the target.

  - `{:buffer, pid}`: the focused file window takes the space as text.
  - `{:composer, pid}`: the focused Agent composer takes the space into that prompt buffer (nil before the composer has one).
  - `:overlay`: a picker, prompt, search, completion or other overlay owns the key and its text.
  - `:no_text`: the focused surface takes no text (Agent chat navigation, a focused drawer, a focused sidebar such as the BEAM Observatory, the file tree, Git status, the empty state).
  """

  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.FocusOwner
  alias MingaEditor.State, as: EditorState

  @type t :: {:buffer, pid()} | {:composer, pid() | nil} | :overlay | :no_text

  # FocusOwner surfaces that own their keys below the overlays.
  @surfaces [
    :editor,
    :agent,
    :file_tree,
    :empty_state,
    :queue,
    :tasks,
    :diagnostics,
    :quickfix,
    :install_output,
    :snapshot_drawer,
    :output
  ]

  @doc """
  Resolves where a space typed now would go.

  The clauses follow the claim order of `MingaEditor.Input` surface handlers, so a change to that order must change this function too.
  """
  @spec resolve(EditorState.t()) :: t()
  def resolve(%EditorState{} = state) do
    if Minga.Editing.prompt_mode?(state),
      do: :overlay,
      else: resolve_surface(state, FocusOwner.derive(state).surface)
  end

  @spec resolve_surface(EditorState.t(), atom()) :: t()
  defp resolve_surface(state, :sessions_sidebar) do
    if generic_sidebar_focused?(state), do: :no_text, else: :overlay
  end

  defp resolve_surface(_state, surface) when surface not in @surfaces, do: :overlay

  defp resolve_surface(%EditorState{workspace: workspace} = state, surface) do
    cond do
      # The focused list drawers take keys ahead of other surfaces and do not take text.
      surface in [:tasks, :diagnostics, :quickfix, :install_output, :snapshot_drawer, :output] ->
        :no_text

      surface == :queue ->
        :no_text

      workspace.keymap_scope == :subagent_peek ->
        :no_text

      question_owns_space?(state) ->
        :overlay

      side_panel_composer?(workspace) ->
        {:composer, workspace.agent_ui.panel.prompt_buffer}

      generic_sidebar_focused?(state) ->
        :no_text

      surface == :empty_state ->
        :no_text

      agent_composer?(workspace) ->
        {:composer, workspace.agent_ui.panel.prompt_buffer}

      true ->
        file_target(workspace)
    end
  end

  @spec question_owns_space?(EditorState.t()) :: boolean()
  defp question_owns_space?(state) do
    case MingaEditor.Agent.QuestionResponse.focused(state) do
      %MingaEditor.Agent.PendingQuestion{} = pending ->
        MingaEditor.Agent.PendingQuestion.owns_space?(pending)

      nil ->
        false
    end
  end

  # Input.AgentPanel (priority 40) claims keys for a focused side panel composer unless another surface owns them.
  @spec side_panel_composer?(MingaEditor.Session.State.t()) :: boolean()
  defp side_panel_composer?(%{keymap_scope: scope, agent_ui: %{panel: panel}}),
    do: scope not in [:file_tree, :subagent_peek] and panel.visible and panel.input_focused

  # Input.Sidebar (priority 45) claims every key for a focused left sidebar without its own input handler,
  # such as the BEAM Observatory, and hands it to the sidebar's action handler.
  @spec generic_sidebar_focused?(EditorState.t()) :: boolean()
  defp generic_sidebar_focused?(%EditorState{} = state) do
    case Sidebar.active_in_editor(state) do
      %{focused?: true, input_handler: handler} -> handler in [nil, MingaEditor.Input.Sidebar]
      _no_focused_sidebar -> false
    end
  end

  # Input.Scoped (priority 100) claims keys for a focused composer in the Agent scope.
  @spec agent_composer?(MingaEditor.Session.State.t()) :: boolean()
  defp agent_composer?(%{keymap_scope: scope, agent_ui: %{panel: panel}}),
    do: scope == :agent and panel.input_focused

  # The mode FSM types into the active buffer only when the file window has focus.
  @spec file_target(MingaEditor.Session.State.t()) :: t()
  defp file_target(%{keymap_scope: :editor, buffers: %{active: buf}}) when is_pid(buf),
    do: {:buffer, buf}

  defp file_target(_workspace), do: :no_text
end
