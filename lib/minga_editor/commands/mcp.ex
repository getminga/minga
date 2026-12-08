defmodule MingaEditor.Commands.MCP do
  @moduledoc """
  Commands for controlling the BEAM MCP server (`:mcp-stop`).
  """

  use MingaEditor.Commands.Provider

  alias MingaEditor.MCP.Server
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Session, as: SessionState

  @type state :: EditorState.t()

  command(:mcp_stop, "Stop the active BEAM MCP server", requires_buffer: false)

  @doc "Executes an MCP lifecycle command."
  @spec execute(state(), :mcp_stop) :: state()
  def execute(%EditorState{} = state, :mcp_stop) do
    case SessionState.mcp_server(state.session) do
      %{pid: pid} when is_pid(pid) ->
        :ok = Server.stop_endpoint(pid)

        state
        |> EditorState.clear_mcp_server()
        |> NoticeWorkflow.publish("MCP server stopped")

      nil ->
        NoticeWorkflow.publish(state, "MCP server is not running")
    end
  end
end
