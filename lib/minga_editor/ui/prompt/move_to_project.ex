defmodule MingaEditor.UI.Prompt.MoveToProject do
  @moduledoc """
  Prompt handler for moving the current chat into a new or existing project directory (`SPC m p`).

  Supports `~` expansion and shell-style directory Tab completion. Delegates validation, scratch-file confirmation, `mkdir_p` + `git init`, and project activation to `MingaEditor.Agent.ProjectMove`.
  """

  @behaviour MingaEditor.UI.Prompt.Handler

  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Prompt.ProjectAdd

  @impl true
  @spec label() :: String.t()
  def label, do: "Move chat to project: "

  @impl true
  @spec on_submit(String.t(), EditorState.t()) :: EditorState.t()
  def on_submit(text, state), do: ProjectMove.submit_target(state, text)

  @impl true
  @spec on_tab(String.t()) :: String.t()
  def on_tab(text), do: ProjectAdd.on_tab(text)
end
