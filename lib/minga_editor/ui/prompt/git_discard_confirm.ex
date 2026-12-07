defmodule MingaEditor.UI.Prompt.GitDiscardConfirm do
  @moduledoc "Confirms discarding the exact offered Git Status row through the existing generation-addressed prompt."

  @behaviour MingaEditor.UI.Prompt.Handler

  alias MingaEditor.GitStatus.Panel
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.PromptUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.State, as: EditorState

  @doc "Admits only the displayed working-tree row, before opening a confirmation."
  @spec open(EditorState.t(), Panel.id(), String.t(), 0..3) :: EditorState.t()
  def open(%{shell_runtime: %{state: %{modal: :none}}} = state, panel_id, path, section) do
    panel = SidebarWorkflow.git_status_panel(state)

    case Panel.entry(panel, panel_id, path, section) do
      %{staged: false} ->
        if SidebarWorkflow.active_id(state) == "git_status" do
          PromptUI.open(state, __MODULE__,
            kind: :review_confirm,
            label: "Discard changes to #{path}? This cannot be undone.",
            context: %{panel_id: panel_id, path: path, section: section}
          )
        else
          state
        end

      _stale_or_staged ->
        NoticeWorkflow.publish(state, "Git status target is no longer available")
    end
  end

  def open(state, _panel_id, _path, _section), do: state

  @doc "Retires a discard prompt when the panel that offered it is replaced or closed."
  @spec retire(EditorState.t(), Panel.id() | nil) :: EditorState.t()
  def retire(
        %{
          shell_runtime: %{
            state: %{
              modal:
                {:prompt, %{prompt_ui: %{handler: __MODULE__, context: %{panel_id: offered}}}}
            }
          }
        } = state,
        current_id
      )
      when offered != current_id,
      do: PromptUI.close(state)

  def retire(state, _current_id), do: state

  @impl true
  @spec label() :: String.t()
  def label, do: "Discard changes?"

  @impl true
  @spec on_submit(String.t(), EditorState.t()) :: EditorState.t()
  def on_submit(_text, state), do: state

  @impl true
  @spec on_submit(String.t(), EditorState.t(), map() | nil) :: EditorState.t()
  def on_submit(_text, state, %{panel_id: panel_id, path: path, section: section}) do
    if SidebarWorkflow.active_id(state) == "git_status" do
      GuiActionHandler.dispatch(state, {:git_discard_file, panel_id, path, section})
    else
      state
    end
  end

  def on_submit(text, state, _context), do: on_submit(text, state)
end
