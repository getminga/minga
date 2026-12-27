defmodule MingaEditor.UI.Prompt.AgentSessionRename do
  @moduledoc "Renames the saved conversation selected when the shared prompt opened."

  @behaviour MingaEditor.UI.Prompt.Handler

  alias MingaEditor.Agent.SessionOrganization
  alias MingaEditor.PromptUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State

  @spec open(State.t()) :: State.t()
  def open(state) do
    case SessionOrganization.origin(state) do
      nil -> NoticeWorkflow.publish(state, "Open a saved local agent to rename it.")
      origin -> PromptUI.open(state, __MODULE__, context: origin)
    end
  end

  @impl true
  @spec label() :: String.t()
  def label, do: "Rename agent: "

  @impl true
  @spec on_submit(String.t(), State.t()) :: State.t()
  def on_submit(title, state), do: on_submit(title, state, nil)

  @impl true
  @spec on_submit(
          String.t(),
          State.t(),
          SessionOrganization.origin() | {:saved, String.t(), String.t() | nil} | nil
        ) :: State.t()
  def on_submit(title, state, %{target: _target} = displayed) do
    if SessionOrganization.origin_current?(state, displayed),
      do: SessionOrganization.start(state, displayed, {:rename, title}),
      else: on_submit(title, state, nil)
  end

  def on_submit(title, state, {:saved, session_id, config_dir}) when is_binary(session_id) do
    case MingaAgent.SessionStore.rename_conversation(session_id, title, config_dir, []) do
      {:ok, saved_title} ->
        refresh_opts = if is_binary(config_dir), do: [config_dir: config_dir], else: []

        state
        |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.refresh_after_session_change(
          refresh_opts
        )
        |> NoticeWorkflow.publish("Agent session renamed: #{saved_title}")

      {:error, :invalid_session_title} ->
        NoticeWorkflow.publish(state, "Enter a single-line name of 1 to 256 bytes.")

      {:error, _reason} ->
        NoticeWorkflow.publish(state, "Could not rename agent session.")
    end
  end

  def on_submit(_title, state, nil),
    do: NoticeWorkflow.publish(state, "Agent changed. Reopen Rename agent.")
end
