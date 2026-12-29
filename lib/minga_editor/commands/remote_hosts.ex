defmodule MingaEditor.Commands.RemoteHosts do
  @moduledoc """
  Command for opening the live remote Hosts bottom drawer (`:remote_hosts`).
  """

  use MingaEditor.Commands.Provider

  alias MingaEditor.Shell.Traditional.HostsDrawerWorkflow
  alias MingaEditor.State, as: EditorState

  @type state :: EditorState.t()

  command(:remote_hosts, "Manage and upgrade remote Minga hosts", requires_buffer: false)

  @doc "Executes `:remote_hosts` by opening the Hosts drawer."
  @spec execute(state(), :remote_hosts) :: state()
  def execute(%EditorState{} = state, :remote_hosts) do
    HostsDrawerWorkflow.open(state)
  end
end
