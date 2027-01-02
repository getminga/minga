defmodule MingaEditor.Commands.MCP do
  @moduledoc """
  Commands for controlling and setting up the BEAM MCP server (`:mcp-stop`, `:mcp-setup`, `:mcp-doctor`).
  """

  use MingaEditor.Commands.Provider

  alias MingaEditor.EffectScheduler
  alias MingaEditor.Effects.McpSetup, as: McpSetupEffect
  alias MingaEditor.MCP.Server
  alias MingaEditor.Session.State, as: SessionWorkspace
  alias MingaEditor.Shell.Traditional.McpPopoverWorkflow
  alias MingaEditor.Shell.Traditional.McpSetupDrawerWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Session, as: SessionState

  @type state :: EditorState.t()

  command(:mcp_stop, "Stop the active BEAM MCP server", requires_buffer: false)

  command(:mcp_setup, "Connect external MCP harnesses", requires_buffer: false)

  command(:mcp_doctor, "Inspect MCP config, live instances, and external harness registrations",
    requires_buffer: false
  )

  @doc "Executes an MCP lifecycle or setup command."
  @spec execute(state(), :mcp_stop | :mcp_setup | :mcp_doctor) :: state()
  def execute(%EditorState{} = state, :mcp_stop) do
    case SessionState.mcp_server(state.session) do
      %{pid: pid} when is_pid(pid) ->
        :ok = Server.stop_endpoint(pid)

        state
        |> EditorState.clear_mcp_server()
        |> McpPopoverWorkflow.dismiss()
        |> NoticeWorkflow.publish("MCP server stopped")

      nil ->
        NoticeWorkflow.publish(state, "MCP server is not running")
    end
  end

  def execute(%EditorState{} = state, :mcp_setup) do
    McpSetupDrawerWorkflow.open(state)
  end

  def execute(%EditorState{} = state, :mcp_doctor) do
    run_doctor(state, [])
  end

  @doc "Schedules `minga-mcp doctor` off the Editor GenServer with optional overrides."
  @spec run_doctor(state(), keyword()) :: state()
  def run_doctor(%EditorState{effect_scheduler: nil} = state, _opts) do
    NoticeWorkflow.publish(state, "Cannot run MCP doctor: effect scheduler unavailable")
  end

  def run_doctor(%EditorState{} = state, opts) do
    project_dir =
      Keyword.get_lazy(opts, :project_dir, fn ->
        SessionWorkspace.project_root(state.workspace)
      end)

    request =
      McpSetupEffect.doctor_request(
        Keyword.merge([project_dir: project_dir], Keyword.delete(opts, :project_dir))
      )

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _id, _disposition} ->
        NoticeWorkflow.publish(state, "Running MCP doctor...")

      {:error, reason} ->
        NoticeWorkflow.publish(state, "Cannot schedule MCP doctor: #{inspect(reason)}")
    end
  catch
    :exit, reason ->
      NoticeWorkflow.publish(state, "Cannot schedule MCP doctor: #{inspect(reason)}")
  end
end
