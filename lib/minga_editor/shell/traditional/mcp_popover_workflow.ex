defmodule MingaEditor.Shell.Traditional.McpPopoverWorkflow do
  @moduledoc """
  Editor-state workflow for the anchored MCP status popover (`gui_popover_card`, `surface_id = 132`).

  The popover is opened from the modeline MCP indicator and exposes truthful mode, connected client count, active explicit grants, and safe `MCP Setup…` / `Stop MCP` / `Dismiss` actions bound to the displayed `offer`.
  """

  alias MingaEditor.Commands.MCP, as: MCPCommands
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Session, as: SessionState

  @doc "Toggles the MCP status popover when an MCP server is active; closes it otherwise."
  @spec toggle(EditorState.t()) :: EditorState.t()
  def toggle(%EditorState{session: session} = state) do
    cond do
      SessionState.mcp_server(session) == nil ->
        dismiss(state)

      current_offer(state) != nil ->
        dismiss(state)

      true ->
        offer = System.unique_integer([:positive, :monotonic])
        update_shell_state(state, &ShellState.open_mcp_popover(&1, offer))
    end
  end

  @doc "Dismisses the MCP status popover if open."
  @spec dismiss(EditorState.t()) :: EditorState.t()
  def dismiss(%EditorState{} = state),
    do: update_shell_state(state, &ShellState.dismiss_mcp_popover/1)

  @doc "Returns the active MCP popover offer, or `nil` when hidden."
  @spec current_offer(EditorState.t()) :: pos_integer() | nil
  def current_offer(%EditorState{
        shell_runtime: %Runtime{state: %ShellState{mcp_popover_offer: offer}}
      }),
      do: offer

  def current_offer(%EditorState{}), do: nil

  @doc "Handles a `surface_action` (`0x89`) targeting `surface_id = 132` (`mcp_status`)."
  @spec handle_surface_action(EditorState.t(), pos_integer(), binary(), non_neg_integer()) ::
          EditorState.t()
  def handle_surface_action(%EditorState{} = state, offer, action_id, 0)
      when is_integer(offer) and offer > 0 do
    if current_offer(state) == offer and SessionState.mcp_server(state.session) != nil do
      dispatch_offered_action(state, action_id)
    else
      state
    end
  end

  def handle_surface_action(%EditorState{} = state, _offer, _action_id, _row_id), do: state

  @spec dispatch_offered_action(EditorState.t(), binary()) :: EditorState.t()
  defp dispatch_offered_action(state, "dismiss"), do: dismiss(state)

  defp dispatch_offered_action(state, "mcp_stop") do
    state
    |> dismiss()
    |> MCPCommands.execute(:mcp_stop)
  end

  defp dispatch_offered_action(state, "mcp_setup") do
    state
    |> dismiss()
    |> MCPCommands.execute(:mcp_setup)
  end

  defp dispatch_offered_action(state, _unknown), do: state

  @spec update_shell_state(EditorState.t(), (ShellState.t() -> ShellState.t())) :: EditorState.t()
  defp update_shell_state(
         %EditorState{shell_runtime: %Runtime{state: %ShellState{} = shell_state} = runtime} =
           state,
         fun
       ) do
    next_shell = fun.(shell_state)
    %{state | shell_runtime: Runtime.install_traditional_state(runtime, next_shell)}
  end

  defp update_shell_state(%EditorState{} = state, _fun), do: state
end
