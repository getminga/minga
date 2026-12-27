defmodule MingaEditor.Handlers.ToolHandler do
  @moduledoc """
  Owns tool installation/management transitions and external actions.

  `dispatch/2` updates tool prompts/notices first, then applies focused actions in list order.
  Picker refreshes, logs, and renders run in the Editor process.
  Installer supervision remains with the tool service; this workflow only presents its ordered events. Unknown/stale events are ignored, and install failures are logged and rendered.
  """

  alias Minga.Tool.Recipe
  alias Minga.Tool.Recipe.Registry, as: RecipeRegistry
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.Shell.Traditional.InstallOutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.ToolPrompts
  alias MingaEditor.Shell.Traditional.ToolPromptWorkflow
  alias MingaEditor.Shell.Traditional.ToolsDrawerWorkflow
  alias MingaEditor.State, as: EditorState

  @typedoc "Effects that the tool handler may return."
  @type tool_effect ::
          :render
          | {:log_message, String.t()}
          | {:log, :editor, :debug, String.t()}
          | {:refresh_tools_drawer}
          | {:record_tool_progress, atom(), {reference(), pos_integer()}, pos_integer(), atom(),
             String.t()}
          | {:record_tool_complete, atom(), {reference(), pos_integer()}, pos_integer(),
             String.t()}
          | {:record_tool_failed, atom(), {reference(), pos_integer()}, pos_integer(), term()}
          | {:report_missing_tool, String.t()}

  @doc "Applies one tool event and its focused actions."
  @spec dispatch(EditorState.t(), term()) :: EditorState.t()
  def dispatch(%EditorState{} = state, message) do
    {state, effects} = handle(state, message)
    apply_effects(state, effects)
  end

  @doc "Handles one tool event, returning updated state and deferred tool-local effects."
  @spec handle(EditorState.t(), term()) :: {EditorState.t(), [tool_effect()]}

  def handle(state, {:minga_event, :tool_install_started, %{name: name}}) do
    new_state =
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Installing #{name}...")

    {new_state, [{:refresh_tools_drawer}, :render]}
  end

  def handle(state, {:minga_event, :tool_install_progress, %{name: name, message: msg} = payload}) do
    stage = Map.get(payload, :stage, :installing)
    new_state = MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "#{name}: #{msg}")

    record =
      progress_effect(name, Map.get(payload, :run), Map.get(payload, :seq), stage, msg)

    {new_state, record ++ [{:refresh_tools_drawer}, :render]}
  end

  def handle(
        state,
        {:minga_event, :tool_install_complete, %{name: name, version: version} = payload}
      ) do
    new_state =
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "\u2713 #{name} v#{version} installed"
      )

    record =
      complete_effect(name, Map.get(payload, :run), Map.get(payload, :seq), version)

    {new_state,
     record ++
       [
         {:log_message, "Tool installed: #{name} v#{version}"},
         {:refresh_tools_drawer},
         :render
       ]}
  end

  def handle(
        state,
        {:minga_event, :tool_install_failed, %{name: name, reason: reason} = payload}
      ) do
    reason_str = if is_binary(reason), do: reason, else: inspect(reason)

    new_state =
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "\u2715 #{name} install failed: #{reason_str}"
      )

    record =
      failed_effect(name, Map.get(payload, :run), Map.get(payload, :seq), reason)

    {new_state,
     record ++
       [
         {:log_message, "Tool install failed: #{name} - #{reason_str}"},
         {:refresh_tools_drawer},
         :render
       ]}
  end

  def handle(state, {:minga_event, :tool_uninstall_complete, %{name: name}}) do
    {state,
     [
       {:log_message, "Tool uninstalled: #{name}"},
       {:refresh_tools_drawer},
       :render
     ]}
  end

  def handle(state, {:minga_event, :tool_update_check_complete, %{updates: updates}}) do
    {state,
     [
       {:log, :editor, :debug, "Tool update check complete: #{length(updates)} update(s)"},
       {:refresh_tools_drawer},
       :render
     ]}
  end

  # Missing language servers report a notice, not a keyboard mode.

  def handle(
        state,
        {:minga_event, :tool_missing, %Minga.Events.ToolMissingEvent{command: command}}
      ) do
    prompts = ToolPromptWorkflow.prompts(state)
    handle_tool_missing(state, command, ToolPrompts.suppressed?(prompts))
  end

  # ── Catch-all ────────────────────────────────────────────────────────────

  def handle(state, _msg) do
    {state, []}
  end

  # ── Private helpers ──────────────────────────────────────────────────────

  @spec apply_effects(EditorState.t(), [tool_effect()]) :: EditorState.t()
  defp apply_effects(state, []), do: state

  defp apply_effects(state, [effect | rest]) do
    state = apply_effect(state, effect)
    apply_effects(state, rest)
  end

  @spec apply_effect(EditorState.t(), tool_effect()) :: EditorState.t()
  defp apply_effect(state, :render), do: MingaEditor.schedule_render(state, 16)

  defp apply_effect(state, {:log_message, message}) do
    Minga.Log.info(:editor, message)
    state
  end

  defp apply_effect(state, {:log, :editor, :debug, message}) do
    Minga.Log.debug(:editor, message)
    state
  end

  defp apply_effect(state, {:refresh_tools_drawer}),
    do: ToolsDrawerWorkflow.tools_changed(state)

  defp apply_effect(state, {:record_tool_progress, name, run, seq, stage, msg}),
    do: InstallOutputDrawerWorkflow.tool_progress(state, name, run, seq, stage, msg)

  defp apply_effect(state, {:record_tool_complete, name, run, seq, version}),
    do: InstallOutputDrawerWorkflow.tool_complete(state, name, run, seq, version)

  defp apply_effect(state, {:record_tool_failed, name, run, seq, reason}),
    do: InstallOutputDrawerWorkflow.tool_failed(state, name, run, seq, reason)

  defp apply_effect(state, {:report_missing_tool, command}) do
    case RecipeRegistry.for_command(command) do
      %Recipe{name: name, label: label} ->
        if ToolPromptWorkflow.skip?(state, name) do
          state
        else
          actions = EmptyStateBuilder.next_steps([{:tool_manage, "manage tools"}])

          state
          |> NoticeWorkflow.publish("Language server not found: #{label}", actions)
          |> MingaEditor.schedule_render(16)
        end

      nil ->
        state
    end
  end

  @spec progress_effect(term(), term(), term(), atom(), String.t()) :: [tool_effect()]
  defp progress_effect(name, {_owner, _attempt} = run, seq, stage, msg)
       when is_atom(name) and is_integer(seq) and seq > 0,
       do: [{:record_tool_progress, name, run, seq, stage, msg}]

  defp progress_effect(_name, _run, _seq, _stage, _msg), do: []

  @spec complete_effect(term(), term(), term(), String.t()) :: [tool_effect()]
  defp complete_effect(name, {_owner, _attempt} = run, seq, version)
       when is_atom(name) and is_integer(seq) and seq > 0,
       do: [{:record_tool_complete, name, run, seq, version}]

  defp complete_effect(_name, _run, _seq, _version), do: []

  @spec failed_effect(term(), term(), term(), term()) :: [tool_effect()]
  defp failed_effect(name, {_owner, _attempt} = run, seq, reason)
       when is_atom(name) and is_integer(seq) and seq > 0,
       do: [{:record_tool_failed, name, run, seq, reason}]

  defp failed_effect(_name, _run, _seq, _reason), do: []

  @spec handle_tool_missing(EditorState.t(), String.t(), boolean()) ::
          {EditorState.t(), [tool_effect()]}
  defp handle_tool_missing(state, command, true) do
    {state, [{:log, :editor, :debug, "[Editor] tool_missing suppressed for #{command}"}]}
  end

  defp handle_tool_missing(state, command, false),
    do: {state, [{:report_missing_tool, command}]}
end
