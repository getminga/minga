defmodule MingaEditor.Input.SessionDetails do
  @moduledoc "Consumes covered editing input while Session Details is visible without changing the underlying workspace or composer focus."

  @behaviour MingaEditor.Input.Handler

  alias MingaEditor.Agent.SessionDetails
  alias MingaEditor.Commands.Agent, as: AgentCommands

  @type state :: MingaEditor.Input.Handler.handler_state()

  @doc "Reports whether the conversation's Session Details popover covers input."
  @spec active?(state() | MingaEditor.RenderPipeline.Input.t()) :: boolean()
  def active?(%{workspace: %{agent_ui: %{panel: %{session_details: %SessionDetails{}}}}}),
    do: true

  def active?(_state), do: false

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(state, codepoint, modifiers) do
    if active?(state),
      do: handle_details_key(state, codepoint, modifiers),
      else: {:passthrough, state}
  end

  @impl true
  @spec handle_paste(state(), String.t()) :: MingaEditor.Input.Handler.result()
  def handle_paste(state, _text) do
    if active?(state), do: {:handled, state}, else: {:passthrough, state}
  end

  @spec handle_details_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp handle_details_key(state, codepoint, 0) when codepoint in [27, ?q],
    do: {:handled, AgentCommands.close_session_details(state)}

  defp handle_details_key(state, _codepoint, _modifiers), do: {:handled, state}
end
