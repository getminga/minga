defmodule MingaAgent.ArtifactRuntimeCase do
  @moduledoc """
  Starts a private artifact store runtime so a test never touches the application-wide one.

  The application-wide store admits a fixed number of record namespaces, so every session a test starts that keeps images or tool output must use a runtime the test owns.
  """

  alias MingaAgent.ArtifactSupervisor

  @doc "Starts a supervised artifact runtime rooted at `root`, owned by the calling test."
  @spec start_artifact_runtime(String.t(), keyword()) :: MingaAgent.ArtifactStores.Runtime.t()
  def start_artifact_runtime(root, extra_opts \\ []) do
    suffix = System.unique_integer([:positive])

    opts =
      Keyword.merge(
        [
          name: Module.concat(__MODULE__, "Supervisor#{suffix}"),
          root: root,
          quota: Module.concat(__MODULE__, "Quota#{suffix}"),
          registry: Module.concat(__MODULE__, "Registry#{suffix}"),
          store_supervisor: Module.concat(__MODULE__, "Stores#{suffix}"),
          synchronous: :off
        ],
        extra_opts
      )

    child =
      Supervisor.child_spec({ArtifactSupervisor, opts},
        id: {:artifact_runtime, suffix},
        restart: :temporary
      )

    _supervisor = ExUnit.Callbacks.start_supervised!(child)
    {:ok, runtime} = ArtifactSupervisor.runtime(opts)
    runtime
  end

  @doc "Starts an artifact runtime in a fresh temporary directory that is removed when the test exits."
  @spec start_temporary_artifact_runtime() :: MingaAgent.ArtifactStores.Runtime.t()
  def start_temporary_artifact_runtime do
    root =
      Path.join(
        System.tmp_dir!(),
        "minga-test-artifacts-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(root) end)
    start_artifact_runtime(root)
  end

  @doc """
  Starts a session manager whose sessions run under a private supervisor and keep artifacts in a private runtime.

  Pass it to an editor as `agent_session_manager` so the sessions the editor starts stay out of the application-wide store. `opts` are extra `MingaAgent.SessionManager` options, and may name an `artifact_runtime` to share.
  """
  @spec start_session_manager(keyword()) :: pid()
  def start_session_manager(opts \\ []) do
    suffix = System.unique_integer([:positive])
    runtime = Keyword.get_lazy(opts, :artifact_runtime, &start_temporary_artifact_runtime/0)

    sessions =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec({DynamicSupervisor, strategy: :one_for_one},
          id: {:agent_sessions, suffix}
        )
      )

    manager_opts =
      Keyword.merge([name: nil, session_supervisor: sessions, artifact_runtime: runtime], opts)

    ExUnit.Callbacks.start_supervised!(
      Supervisor.child_spec({MingaAgent.SessionManager, manager_opts},
        id: {:agent_session_manager, suffix}
      )
    )
  end
end
