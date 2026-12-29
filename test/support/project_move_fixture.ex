defmodule Minga.Test.ProjectMoveFixture do
  @moduledoc "Private project, buffer, and Session fixtures shared by the move and event-routing tests."

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 2]

  alias Minga.Project
  alias Minga.Test.SessionMockProvider
  alias MingaAgent.EventLog
  alias MingaAgent.Session
  alias MingaAgent.Test.NullEventLogBackend
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.State
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversations
  alias MingaEditor.UI.Prompt.MoveToProjectConfirm

  defmodule GitFixture do
    @moduledoc false

    @spec init_repo(Path.t()) :: :ok | {:error, String.t()}
    def init_repo(path) do
      git = Path.join(path, ".git")

      result =
        with :ok <- File.mkdir_p(Path.join(git, "objects")),
             :ok <- File.mkdir_p(Path.join(git, "refs")) do
          File.write(Path.join(git, "HEAD"), "ref: refs/heads/main\n")
        end

      case result do
        :ok -> :ok
        {:error, reason} -> {:error, inspect(reason)}
      end
    end

    @spec root_for(Path.t()) :: {:ok, Path.t()} | :not_git
    def root_for(path) do
      git = Path.join(path, ".git")

      if File.regular?(Path.join(git, "HEAD")) and File.dir?(Path.join(git, "objects")) and
           File.dir?(Path.join(git, "refs")),
         do: {:ok, path},
         else: :not_git
    end
  end

  @spec portable_io(GenServer.server()) :: AgentConnection.project_move_io()
  def portable_io(coordinator) do
    [
      git_backend: GitFixture,
      preserve_darwin_metadata?: false,
      move_coordinator: coordinator,
      sync_dir_fn: &portable_directory_sync/1
    ]
  end

  # Native scratch-transfer tests cover flush failures. Routing tests verify the staged bytes and paths.
  defp portable_directory_sync(_path), do: :ok

  @spec portable_state(Path.t(), GenServer.server(), atom(), pid() | nil) :: State.t()
  def portable_state(tmp_dir, coordinator, live_buffer_registry, buffer \\ nil) do
    state = make_state(tmp_dir, buffer)
    io = [{:live_buffer_registry, live_buffer_registry} | portable_io(coordinator)]
    connection = AgentConnection.with_project_move_io(state.agent_connection, io)

    %{state | agent_connection: connection}
  end

  @spec make_state(Path.t(), pid() | nil) :: State.t()
  def make_state(tmp_dir, buffer \\ nil) do
    base = TestHelpers.base_state(buffer: buffer, rendering: :disabled)

    project_server =
      start_supervised!(
        {Project,
         name: nil,
         subscribe: false,
         command_frecency: %{},
         file_find_module: Minga.Project.SlowFileFind},
        id: {:project, tmp_dir, make_ref()}
      )

    %{base | interaction: %{base.interaction | project_server: project_server}}
  end

  @spec start_session(keyword()) :: pid()
  def start_session(opts) do
    base_opts = [
      provider: SessionMockProvider,
      persist?: false,
      hooks_enabled?: false,
      session_start_hook_enabled?: false,
      recover_interrupted_work?: false,
      start_job_owner?: false,
      model_name: "anthropic/claude-sonnet-4",
      credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end
    ]

    opts = Keyword.put_new_lazy(opts, :session_store_dir, &Minga.Test.TempDir.create!/0)
    opts = Keyword.put_new_lazy(opts, :event_log_server, fn -> start_journal(opts) end)

    start_supervised!(
      {Session, Keyword.merge(base_opts, opts)},
      id: {:session, System.unique_integer([:positive])}
    )
  end

  @spec start_move_journal!(atom()) :: pid()
  def start_move_journal!(name), do: start_journal(name, Minga.Test.TempDir.create!())

  defp start_journal(opts), do: start_journal(nil, Keyword.fetch!(opts, :session_store_dir))

  defp start_journal(name, dir) do
    start_supervised!(
      {EventLog,
       name: name,
       db_dir: dir,
       retention_sweep?: false,
       health_check: :none,
       store_backend: NullEventLogBackend},
      id: {:project_move_journal, make_ref()}
    )
  end

  @spec attach_session(State.t(), String.t(), pid()) :: State.t()
  def attach_session(state, session_id, session_pid) do
    entry =
      Conversation.new(session_id, state.workspace.agent_ui)
      |> Conversation.attach(session_pid)

    state
    |> Conversations.open(entry)
    |> Conversations.open_in_split(session_id)
  end

  @spec move_confirmation_context(State.t()) :: map()
  def move_confirmation_context(state) do
    assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: context}}} =
             state.shell_runtime.state.modal

    context
  end

  @spec dispatch_editor_event(State.t(), term()) :: State.t()
  def dispatch_editor_event(state, msg) do
    {:noreply, next} = MingaEditor.handle_info(msg, state)
    next
  end

  @spec await_event(State.t()) :: State.t()
  def await_event(state) do
    assert_receive {:project_move_event, event}
    ProjectMove.receive_event(state, event)
  end

  @spec await_editor_move_event(State.t()) :: State.t()
  def await_editor_move_event(state) do
    assert_receive {:project_move_event, _event} = msg
    dispatch_editor_event(state, msg)
  end

  @spec stop_blocked_peer_on_exit(pid(), pid()) :: :ok
  def stop_blocked_peer_on_exit(peer, worker) do
    on_exit(fn ->
      ref = Process.monitor(worker)
      send(peer, :stop)
      assert_receive {:DOWN, ^ref, :process, ^worker, _reason}
    end)
  end

  @spec run_before_commit((-> term()) | nil) :: term()
  def run_before_commit(fun) when is_function(fun, 0), do: _ = fun.()
  def run_before_commit(_), do: :ok

  @spec normalize_blocking_cwf(tuple()) :: {WorkingFolder.t(), (-> term()) | nil, boolean()}
  def normalize_blocking_cwf({:change_working_folder, new_folder}),
    do: {new_folder, nil, false}

  def normalize_blocking_cwf({:change_working_folder, new_folder, _fence}),
    do: {new_folder, nil, false}

  def normalize_blocking_cwf({:change_working_folder, new_folder, _fence, _deadline}),
    do: {new_folder, nil, false}

  def normalize_blocking_cwf(
        {:change_working_folder, new_folder, _fence, _deadline, before_commit}
      ),
      do: {new_folder, before_commit, false}

  def normalize_blocking_cwf(
        {:change_working_folder, new_folder, _fence, _deadline, before_commit, _receipt}
      ),
      do: {new_folder, before_commit, true}
end
