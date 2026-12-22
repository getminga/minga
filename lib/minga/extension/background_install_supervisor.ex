defmodule Minga.Extension.BackgroundInstallSupervisor do
  @moduledoc """
  Supervises `Minga.Extension.BackgroundInstall` and the task supervisor its installs run under.

  The two restart together, so an install task never outlives the process that tracks it.
  """

  use Supervisor

  @doc "Starts the background install tree."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  @spec init(keyword()) :: {:ok, {Supervisor.sup_flags(), [Supervisor.child_spec()]}}
  def init(_opts) do
    children = [
      {Task.Supervisor, name: Minga.Extension.BackgroundInstall.Tasks},
      Minga.Extension.BackgroundInstall
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
