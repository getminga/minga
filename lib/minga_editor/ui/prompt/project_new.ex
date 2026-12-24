defmodule MingaEditor.UI.Prompt.ProjectNew do
  @moduledoc """
  Prompt handler for creating a new project directory (`mkdir_p` + `git init`), registering it in known projects, and activating it in the editor.
  """

  @behaviour MingaEditor.UI.Prompt.Handler

  alias Minga.Project
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Prompt.ProjectAdd

  @impl true
  @spec label() :: String.t()
  def label, do: "New project: "

  @impl true
  @spec on_submit(String.t(), EditorState.t()) :: EditorState.t()
  def on_submit(text, state) do
    case ProjectMove.create_project(state, text) do
      {:ok, canonical, true, updated} ->
        NoticeWorkflow.publish(updated, "Created project: #{Project.collapse_home(canonical)}")

      {:ok, canonical, false, updated} ->
        NoticeWorkflow.publish(updated, "Activated project: #{Project.collapse_home(canonical)}")

      {:error, reason} ->
        NoticeWorkflow.publish(state, ProjectMove.format_error(reason))
    end
  end

  @impl true
  @spec on_tab(String.t()) :: String.t()
  def on_tab(text), do: ProjectAdd.on_tab(text)
end
