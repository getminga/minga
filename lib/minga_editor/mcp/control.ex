defmodule MingaEditor.MCP.Control do
  @moduledoc """
  Whether an outside tool may run Minga's named commands over the BEAM MCP server right now.

  Outside control has two conditions and this module is the one place that combines them: the generation's MCP server is live (in any mode), and the separate `:mcp_commands` option is on. The option is read from the Editor's own options server on every check, so turning the option off (a config reload) or stopping the server (`:mcp-stop`) refuses the next command without any cached copy to clear. The modeline indicator and the `run_command` gate both ask this module, so the editor never shows one state while enforcing another.
  """

  alias Minga.Config.Options
  alias MingaEditor.Control.Screen
  alias MingaEditor.Input.Router
  alias MingaEditor.MCP.Commands
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Session, as: SessionState

  @doc "Returns true when the `:mcp_commands` opt-in is on, whether or not the MCP server is running."
  @spec enabled?(EditorState.t()) :: boolean()
  def enabled?(%EditorState{interaction: %{options_server: server}}) do
    Options.get(server, :mcp_commands) == true
  catch
    :error, _reason -> false
  end

  @doc "Returns true while outside control is active: the MCP server is live and `:mcp_commands` is on."
  @spec active?(EditorState.t()) :: boolean()
  def active?(%EditorState{session: session} = state) do
    SessionState.mcp_server(session) != nil and enabled?(state)
  end

  @doc """
  Runs one validated MCP command in the Editor process and returns the reply for the tool and the next state.

  The command runs like a key press: the same before-and-after snapshot and post-action housekeeping (`MingaEditor.Input.Router`), which also renders. `*Messages*` records every command that reaches here, run or refused. The reply carries the screen the command left, read through `MingaEditor.Control.Screen`.
  """
  @spec run_command(EditorState.t(), Commands.t(), non_neg_integer()) ::
          {{:ok, map()} | {:error, atom()}, EditorState.t()}
  def run_command(%EditorState{} = state, command, transcript_limit) do
    if active?(state) do
      snapshot = Router.capture_snapshot(state)

      case Commands.run(state, command) do
        {:ok, next} ->
          Minga.Log.message(:info, :editor, "MCP command: #{Commands.describe(command)}")
          next = Router.post_action_housekeeping(next, snapshot)

          {{:ok,
            %{
              "command" => command.name,
              "status" => "ran",
              "screen" =>
                Screen.read(next, transcript_limit: transcript_limit, composer_text: true)
            }}, next}

        {:error, code} ->
          refuse(state, command, code)
      end
    else
      refuse(state, command, :commands_disabled)
    end
  end

  @spec refuse(EditorState.t(), Commands.t(), atom()) :: {{:error, atom()}, EditorState.t()}
  defp refuse(state, command, code) do
    Minga.Log.message(
      :warning,
      :editor,
      "MCP command refused: #{Commands.describe(command)} (#{code})"
    )

    {{:error, code}, state}
  end
end
