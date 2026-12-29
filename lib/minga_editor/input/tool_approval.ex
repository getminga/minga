defmodule MingaEditor.Input.ToolApproval do
  @moduledoc """
  Input handler for the tool approval sub-state.

  Active when `agent.pending_approval` is non-nil, the panel
  input is not focused, and neither the queue, a command line, search, an eval prompt, nor a pending key sequence owns the key. Enter approves once. Every other key answers with the decision the displayed card offers on it, as the Session built the card: a standard card offers y (approve), a (trust this tool for the session), t (trust it for the current turn) and n (deny); a shell command that needs more than the sandbox's defaults offers y (run once), l (**Trust like this** for the session), a (**Always for this project**) and n (deny). A key the card does not offer is not a decision. Esc defers: it continues through normal editor routing and leaves the request pending, so it stays answerable. Unrelated keys continue the same way.
  """

  @behaviour MingaEditor.Input.Handler

  @type state :: MingaEditor.Input.Handler.handler_state()

  alias MingaEditor.Commands
  alias MingaEditor.Commands.AgentSubStates
  alias MingaEditor.State, as: EditorState

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(%{workspace: %{keymap_scope: :queue}} = state, _cp, _mods),
    do: {:passthrough, state}

  def handle_key(state, cp, 0) do
    agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

    # An open command line or pending sequence owns every key, so typing `:qa`
    # or `SPC h k a` never trusts a tool.
    if is_map(agent.pending_approval) and not state.workspace.agent_ui.panel.input_focused and
         not Minga.Editing.owns_next_key?(state) and
         not MingaEditor.State.Remote.answering?(state.remote, agent.pending_approval) do
      dispatch_approval(state, cp)
    else
      {:passthrough, state}
    end
  end

  def handle_key(state, _cp, _mods), do: {:passthrough, state}

  @spec dispatch_approval(EditorState.t(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp dispatch_approval(state, 13), do: {:handled, Commands.execute(state, :agent_approve_tool)}

  defp dispatch_approval(state, cp) when cp in ?a..?z do
    case AgentSubStates.displayed_decision(state, <<cp::utf8>>) do
      nil -> {:passthrough, state}
      decision -> {:handled, AgentSubStates.respond_to_displayed(state, decision)}
    end
  end

  defp dispatch_approval(state, _cp), do: {:passthrough, state}
end
