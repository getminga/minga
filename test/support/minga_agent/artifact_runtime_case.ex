defmodule MingaAgent.ArtifactRuntimeCase do
  @moduledoc "Starts a private artifact store runtime so a test never touches the application-wide one."

  alias MingaAgent.ArtifactSupervisor

  @doc "Starts a supervised artifact runtime rooted at `root`, owned by the calling test."
  @spec start_artifact_runtime(String.t()) :: MingaAgent.ArtifactStores.Runtime.t()
  def start_artifact_runtime(root) do
    suffix = System.unique_integer([:positive])

    opts = [
      name: Module.concat(__MODULE__, "Supervisor#{suffix}"),
      root: root,
      quota: Module.concat(__MODULE__, "Quota#{suffix}"),
      registry: Module.concat(__MODULE__, "Registry#{suffix}"),
      store_supervisor: Module.concat(__MODULE__, "Stores#{suffix}")
    ]

    child =
      Supervisor.child_spec({ArtifactSupervisor, opts},
        id: {:artifact_runtime, suffix},
        restart: :temporary
      )

    _supervisor = ExUnit.Callbacks.start_supervised!(child)
    {:ok, runtime} = ArtifactSupervisor.runtime(opts)
    runtime
  end
end
