defmodule MingaEditor.GenerationSupervisor do
  @moduledoc """
  Couples one Editor authority to its effect scheduler and worker supervisor.

  The `:one_for_all` generation boundary starts the task supervisor and
  scheduler before the Editor. If any member fails, all three are torn down
  before a replacement Editor can acquire authority, so an old worker cannot
  mutate resources after an Editor restart.
  """

  use Supervisor

  @typedoc "Options for the generation-owned process names and Editor child."
  @type start_opt ::
          {:name, GenServer.name() | nil}
          | {:task_supervisor_name, GenServer.name()}
          | {:scheduler_name, GenServer.name()}
          | {:max_admitted, pos_integer()}
          | {:editor, {module(), keyword()}}
          | {:mcp_server, Minga.CLI.mcp_server_mode() | :from_config | keyword() | nil}
          | {:task_mcp, Minga.CLI.task_mcp_launch() | nil}
          | {:observer, pid()}

  @spec start_link([start_opt()]) :: Supervisor.on_start()
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> Supervisor.start_link(__MODULE__, opts)
      name -> Supervisor.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "Starts an Editor generation for an enclosing supervisor to own."
  @spec start_editor_generation_link(keyword()) :: Supervisor.on_start()
  def start_editor_generation_link(editor_opts) do
    generation_id = make_ref()
    {mcp_server, editor_opts} = Keyword.pop(editor_opts, :mcp_server)

    start_link(
      name: nil,
      task_supervisor_name: {:global, {__MODULE__, generation_id, :tasks}},
      scheduler_name: {:global, {__MODULE__, generation_id, :scheduler}},
      mcp_server: mcp_server,
      editor: {MingaEditor, editor_opts}
    )
  end

  @impl true
  @spec init(keyword()) :: {:ok, {Supervisor.sup_flags(), [Supervisor.child_spec()]}}
  def init(opts) do
    task_name = Keyword.get(opts, :task_supervisor_name, MingaEditor.EffectTaskSupervisor)
    scheduler_name = Keyword.get(opts, :scheduler_name, MingaEditor.EffectScheduler)
    {editor_module, editor_opts} = Keyword.get(opts, :editor, {MingaEditor, []})

    scheduler_opts =
      [
        name: scheduler_name,
        task_supervisor: task_name,
        max_admitted: Keyword.get(opts, :max_admitted, 64)
      ]
      |> maybe_put_observer(opts)

    owner_opts = Keyword.put(editor_opts, :effect_scheduler, scheduler_name)

    mcp_children = mcp_server_children(opts)

    task_children =
      case Keyword.get(opts, :task_mcp) do
        nil -> []
        launch -> [{MingaEditor.TaskMCP, {self(), launch}}]
      end

    children =
      [
        Supervisor.child_spec({Task.Supervisor, name: task_name}, id: :effect_task_supervisor),
        Supervisor.child_spec({MingaEditor.EffectScheduler, scheduler_opts},
          id: :effect_scheduler
        ),
        editor_child_spec(editor_module, owner_opts)
      ] ++ mcp_children ++ task_children

    Supervisor.init(children, strategy: :one_for_all)
  end

  @doc "Returns the Editor endpoint owned by a running generation."
  @spec editor_owner(Supervisor.supervisor()) ::
          {:ok, pid()} | {:error, :editor_owner_not_started}
  def editor_owner(generation) do
    case List.keyfind(Supervisor.which_children(generation), :editor_owner, 0) do
      {:editor_owner, editor, :worker, _modules} when is_pid(editor) -> {:ok, editor}
      _missing -> {:error, :editor_owner_not_started}
    end
  end

  @spec editor_child_spec(module(), keyword()) :: Supervisor.child_spec()
  defp editor_child_spec(MingaEditor, owner_opts) do
    %{
      id: :editor_owner,
      start: {MingaEditor, :start_owner_link, [owner_opts]},
      restart: :permanent,
      shutdown: 5_000,
      type: :worker,
      modules: [MingaEditor]
    }
  end

  defp editor_child_spec(editor_module, owner_opts) do
    Supervisor.child_spec({editor_module, owner_opts}, id: :editor_owner)
  end

  @spec maybe_put_observer(keyword(), keyword()) :: keyword()
  defp maybe_put_observer(scheduler_opts, opts) do
    case Keyword.fetch(opts, :observer) do
      {:ok, observer} -> Keyword.put(scheduler_opts, :observer, observer)
      :error -> scheduler_opts
    end
  end

  @spec mcp_server_children(keyword()) :: [Supervisor.child_spec()]
  defp mcp_server_children(opts) do
    unnamed_generation? = Keyword.get(opts, :name, __MODULE__) == nil

    case Keyword.get(opts, :mcp_server) do
      :from_config ->
        case Minga.CLI.effective_mcp_server() do
          mode when mode in [:read_only, :sessions] ->
            [build_mcp_child(mode, [], unnamed_generation?)]

          _disabled ->
            []
        end

      mode when mode in [:read_only, :sessions] ->
        [build_mcp_child(mode, [], unnamed_generation?)]

      mcp_opts when is_list(mcp_opts) ->
        case Keyword.get(mcp_opts, :mode, :off) do
          mode when mode in [:read_only, :sessions] ->
            [build_mcp_child(mode, mcp_opts, unnamed_generation?)]

          _disabled ->
            []
        end

      _disabled ->
        []
    end
  end

  @spec build_mcp_child(MingaEditor.MCP.Identity.mode(), keyword(), boolean()) ::
          Supervisor.child_spec()
  defp build_mcp_child(mode, extra_opts, unnamed_generation?) do
    base_opts =
      if unnamed_generation? do
        [name: nil, task_supervisor_name: nil, server_name: nil]
      else
        []
      end

    mcp_opts =
      base_opts
      |> Keyword.merge(extra_opts)
      |> Keyword.put(:mode, mode)
      |> Keyword.put(:generation, self())

    MingaEditor.MCP.Supervisor.child_spec(mcp_opts)
  end
end
