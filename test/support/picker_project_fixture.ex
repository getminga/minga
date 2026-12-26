defmodule Minga.Test.PickerProjectFixture do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 2]

  alias Minga.Config.Options
  alias Minga.Events
  alias Minga.Events.ProjectRebuiltEvent
  alias Minga.Project
  alias Minga.Project.{Root, SlowFileFind, WorkspaceSnapshot}
  alias Minga.Test.Call
  alias MingaEditor.State
  alias MingaEditor.State.ExtensionSurfaces

  @type t :: %{project_server: pid(), options_server: pid(), events_registry: Events.registry()}

  @spec start() :: t()
  def start do
    events = Module.concat(__MODULE__, "Events#{System.unique_integer([:positive, :monotonic])}")
    start_supervised!({Events, name: events}, id: events)
    :ok = Events.subscribe(:project_rebuilt, events)

    options = start_supervised!({Options, name: nil, events_registry: events}, id: make_ref())
    {:ok, false} = Options.set(options, :persist_known_projects, false)
    {:ok, false} = Options.set(options, :persist_recent_files, false)

    project =
      start_supervised!(
        {Project,
         name: nil,
         command_frecency: %{},
         options_server: options,
         events_registry: events,
         file_find_module: SlowFileFind},
        id: make_ref()
      )

    %{project_server: project, options_server: options, events_registry: events}
  end

  @spec attach(State.t(), t()) :: State.t()
  def attach(%State{} = state, fixture) do
    %{
      state
      | interaction: %{
          state.interaction
          | project_server: fixture.project_server,
            options_server: fixture.options_server
        },
        extension_surfaces:
          ExtensionSurfaces.install_events_registry(
            state.extension_surfaces,
            fixture.events_registry
          )
    }
  end

  @spec activate!(%{required(:project_server) => pid(), optional(atom()) => term()}, Root.t()) ::
          WorkspaceSnapshot.t()
  def activate!(%{project_server: project}, %Root{path: path} = root) do
    assert {:ok, %WorkspaceSnapshot{activation_id: activation_id} = workspace} =
             Project.activate(project, root)

    if workspace.rebuilding? do
      %{rebuild_pid: worker} = Call.state(project)
      :ok = SlowFileFind.complete(worker, {:ok, files(path)})
      assert_receive {:minga_event, :project_rebuilt, %ProjectRebuiltEvent{root: ^path}}
    end

    assert %WorkspaceSnapshot{activation_id: ^activation_id, rebuilding?: false} =
             loaded = Project.snapshot(project)

    loaded
  end

  @spec files(String.t()) :: [String.t()]
  defp files(path) do
    path
    |> Path.join("**/*")
    |> Path.wildcard()
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, path))
  end
end
