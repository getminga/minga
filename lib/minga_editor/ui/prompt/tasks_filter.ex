defmodule MingaEditor.UI.Prompt.TasksFilter do
  @moduledoc "The Agents drawer's query prompt. An empty query restores the full tree."
  @behaviour MingaEditor.UI.Prompt.Handler

  alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow
  alias MingaEditor.State

  @impl true
  @spec label() :: String.t()
  def label, do: "Filter agents › "

  @impl true
  @spec on_submit(String.t(), State.t()) :: State.t()
  def on_submit(query, state), do: TasksDrawerWorkflow.apply_filter(state, query)
end
