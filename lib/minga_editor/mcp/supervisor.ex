defmodule MingaEditor.MCP.Supervisor do
  @moduledoc """
  `:one_for_all` supervisor for the BEAM MCP endpoint and its bounded connection task supervisor.

  Placed immediately after `:editor_owner` under `MingaEditor.GenerationSupervisor` with `restart: :transient` so an editor generation crash rotates the MCP identity, socket, and bearer token cleanly.
  """

  use Supervisor

  alias MingaEditor.MCP.Identity
  alias MingaEditor.MCP.Server

  @type start_opt ::
          {:name, GenServer.name() | nil}
          | {:generation, pid()}
          | {:task_supervisor_name, GenServer.name() | nil}
          | {:server_name, GenServer.name() | nil}
          | {:mode, Identity.mode()}
          | {:runtime_dir, String.t() | nil}
          | {:diagnostics_server, GenServer.server()}
          | {:messages_buffer, pid() | nil}

  @doc "Starts the MCP supervisor."
  @spec start_link([start_opt()]) :: Supervisor.on_start()
  def start_link(opts) when is_list(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> Supervisor.start_link(__MODULE__, opts)
      name -> Supervisor.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "Child specification with `restart: :transient` under `GenerationSupervisor`."
  @spec child_spec([start_opt()]) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      restart: :transient
    }
  end

  @impl true
  def init(opts) do
    sup_name = Keyword.get(opts, :name, __MODULE__)

    default_task_name =
      if sup_name == __MODULE__, do: MingaEditor.MCP.Tasks, else: nil

    default_server_name =
      if sup_name == __MODULE__, do: MingaEditor.MCP.Server, else: nil

    task_supervisor_name = Keyword.get(opts, :task_supervisor_name, default_task_name)
    server_name = Keyword.get(opts, :server_name, default_server_name)

    task_opts = if task_supervisor_name, do: [name: task_supervisor_name], else: []

    server_opts =
      opts
      |> Keyword.take([:generation, :mode, :runtime_dir, :diagnostics_server, :messages_buffer])
      |> Keyword.put(:mcp_supervisor, self())
      |> Keyword.put(:task_supervisor_name, task_supervisor_name)
      |> Keyword.put(:name, server_name)

    children = [
      Supervisor.child_spec({Task.Supervisor, task_opts}, id: :mcp_tasks),
      {Server, server_opts}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
