defmodule Minga.Extension.LifecycleContractTest do
  use ExUnit.Case, async: true

  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Extension.ArtifactAdmission
  alias Minga.Extension.ArtifactGenerationState
  alias Minga.Extension.CallbackInvoker
  alias Minga.Extension.CallbackRegistry
  alias Minga.Extension.CodeLease
  alias Minga.Extension.DeferredBatchCompleteEvent
  alias Minga.Extension.Instance
  alias Minga.Extension.Instance.Source
  alias Minga.Extension.Instance.Worker
  alias Minga.Extension.InstanceRegistry
  alias Minga.Extension.Lazy
  alias Minga.Extension.Panel
  alias Minga.Extension.Publication
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Extension.RuntimeSupervisor
  alias Minga.Extension.Supervisor, as: ExtSupervisor
  alias Minga.Keymap.Active, as: KeymapActive
  alias Minga.Test.Call
  alias Minga.Test.EditorCase
  alias Minga.Test.HandledObserver
  alias MingaEditor.Editing
  alias MingaEditor.Extension.PanelOffers
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Extension.Sidebar.View, as: SidebarView
  alias MingaEditor.Extension.SourceFinalizer
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.RenderPipeline.TestHelpers

  defmodule Runtime do
    use Minga.Extension

    @impl true
    def name, do: :instance_runtime
    @impl true
    def description, do: "Instance lifecycle runtime"
    @impl true
    def version, do: "1.0.0"

    @impl true
    def init(config) do
      case Keyword.get(config, :init_gate) do
        {test_pid, result} ->
          send(test_pid, {:init_entered, self()})

          receive do
            :continue_init -> resolve_init_result(result)
          end

        nil ->
          {:ok, %{}}
      end
    end

    @spec resolve_init_result(term()) :: term()
    defp resolve_init_result(result) when is_function(result, 0), do: result.()
    defp resolve_init_result(result), do: result

    @impl true
    def child_spec(config) do
      restart = Keyword.get(config, :restart, :permanent)
      test_pid = Keyword.get(config, :runtime_test_pid)

      %{
        id: __MODULE__,
        start: {__MODULE__, :start_runtime, [test_pid]},
        restart: restart,
        type: :worker
      }
    end

    @spec start_runtime(pid() | nil) :: Agent.on_start()
    def start_runtime(test_pid) do
      result = Agent.start_link(fn -> %{test_pid: test_pid} end)
      if is_pid(test_pid), do: send(test_pid, {:runtime_child_started, elem(result, 1)})
      result
    end

    @spec publish_test_panel(atom(), String.t()) :: :ok | {:error, term()}
    def publish_test_panel(name, title), do: Panel.set(name, "status", %{title: title})

    @spec failed_panel_action(MingaEditor.State.t(), String.t(), map()) :: MingaEditor.State.t()
    def failed_panel_action(state, "run", _context),
      do: MingaEditor.Editing.set_active_register(state, "f")
  end

  defmodule RuntimeTwo do
    use Minga.Extension

    @impl true
    def name, do: :instance_runtime_two
    @impl true
    def description, do: "Second Instance lifecycle runtime"
    @impl true
    def version, do: "1.0.0"
    @impl true
    def init(_config), do: {:ok, %{}}

    @impl true
    def child_spec(config) do
      %{
        id: __MODULE__,
        start: {__MODULE__, :start_runtime, [Keyword.get(config, :runtime_test_pid)]},
        restart: Keyword.get(config, :restart, :permanent),
        type: :worker
      }
    end

    @spec start_runtime(pid() | nil) :: Agent.on_start()
    def start_runtime(test_pid) do
      result = Agent.start_link(fn -> :runtime_two end)
      if is_pid(test_pid), do: send(test_pid, {:runtime_child_started, elem(result, 1)})
      result
    end
  end

  defmodule ChildSpecFailure do
    use Minga.Extension

    @impl true
    def name, do: :child_spec_failure
    @impl true
    def description, do: "Child spec failure"
    @impl true
    def version, do: "1.0.0"
    @impl true
    def init(_config), do: {:ok, %{}}
    @impl true
    def child_spec(_config), do: raise("child spec exploded")
  end

  defmodule BlockedThenStarts do
    use Minga.Extension

    @impl true
    def name, do: :blocked_then_starts

    command(:start_ready_panel, "Run after the child starts",
      execute: {__MODULE__, :run_panel_command}
    )

    @impl true
    def description, do: "Blocks its first child start MFA"
    @impl true
    def version, do: "1.0.0"
    @impl true
    def init(config) do
      if name = Keyword.get(config, :panel_owner_name) do
        :ok =
          Panel.set(name, "status", %{
            title: "Starting",
            actions: [%{id: "run", label: "Run", editor_action: :start_ready_panel}]
          })
      end

      {:ok, %{}}
    end

    @spec run_panel_command(MingaEditor.State.t()) :: MingaEditor.State.t()
    def run_panel_command(state), do: MingaEditor.Editing.set_active_register(state, "p")

    @impl true
    def child_spec(config) do
      %{
        id: __MODULE__,
        start:
          {__MODULE__, :start_runtime,
           [Keyword.fetch!(config, :attempts), Keyword.fetch!(config, :runtime_test_pid)]},
        restart: :temporary,
        type: :worker
      }
    end

    @spec start_runtime(Agent.agent(), pid()) :: Agent.on_start()
    def start_runtime(attempts, test_pid) do
      case Agent.get_and_update(attempts, &{&1, &1 + 1}) do
        0 ->
          send(test_pid, {:blocked_child_start_mfa, self()})

          receive do
            :release_first_child_start -> Runtime.start_runtime(test_pid)
          end

        _attempt ->
          send(test_pid, {:retry_child_start_mfa, self()})

          receive do
            :release_retry_child_start -> Runtime.start_runtime(test_pid)
          end
      end
    end
  end

  defmodule InfiniteShutdownThenStops do
    use Minga.Extension

    @impl true
    def name, do: :infinite_shutdown_then_stops
    @impl true
    def description, do: "Ignores its first shutdown request"
    @impl true
    def version, do: "1.0.0"
    @impl true
    def init(_config), do: {:ok, %{}}

    @impl true
    def child_spec(config) do
      %{
        id: __MODULE__,
        start:
          {__MODULE__, :start_runtime,
           [Keyword.fetch!(config, :attempts), Keyword.fetch!(config, :runtime_test_pid)]},
        restart: :temporary,
        shutdown: :infinity,
        type: :worker
      }
    end

    @spec start_runtime(Agent.agent(), pid()) :: {:ok, pid()} | Agent.on_start()
    def start_runtime(attempts, test_pid) do
      case Agent.get_and_update(attempts, &{&1, &1 + 1}) do
        0 ->
          pid = spawn_link(fn -> ignore_shutdown(test_pid) end)
          send(test_pid, {:runtime_child_started, pid})
          {:ok, pid}

        _attempt ->
          Runtime.start_runtime(test_pid)
      end
    end

    @spec ignore_shutdown(pid()) :: no_return()
    defp ignore_shutdown(test_pid) do
      Process.flag(:trap_exit, true)
      send(test_pid, {:infinite_shutdown_ready, self()})

      receive do
        {:EXIT, _from, :shutdown} -> ignore_shutdown(test_pid)
        _message -> ignore_shutdown(test_pid)
      end
    end
  end

  defmodule ChildStartFailure do
    use Minga.Extension

    @impl true
    def name, do: :child_start_failure
    @impl true
    def description, do: "Child start failure"
    @impl true
    def version, do: "1.0.0"
    @impl true
    def init(_config), do: {:ok, %{}}

    @impl true
    def child_spec(_config) do
      %{
        id: __MODULE__,
        start: {__MODULE__, :refuse_start, []},
        restart: :temporary,
        type: :worker
      }
    end

    @spec refuse_start() :: {:error, :child_refused_start}
    def refuse_start, do: {:error, :child_refused_start}
  end

  defmodule CommandRegistrationFailure do
    use Minga.Extension

    command(:authority_duplicate_command, "Duplicate authority command",
      execute: {__MODULE__, :run}
    )

    @impl true
    def name, do: :command_registration_failure
    @impl true
    def description, do: "Command registration failure"
    @impl true
    def version, do: "1.0.0"
    @impl true
    def init(_config), do: {:ok, %{}}
    @spec run(term()) :: term()
    def run(state), do: state
  end

  defmodule OptionFailure do
    use Minga.Extension

    option(:positive_count, :pos_integer, default: 1, description: "Positive count")

    @impl true
    def name, do: :option_failure
    @impl true
    def description, do: "Option failure"
    @impl true
    def version, do: "1.0.0"
    @impl true
    def init(_config), do: {:ok, %{}}
  end

  defmodule ModelineFailure do
    use Minga.Extension

    modeline_segment :mode do
      _context = ctx
      {" invalid ", :default, :default, [], nil}
    end

    @impl true
    def name, do: :modeline_failure
    @impl true
    def description, do: "Modeline failure"
    @impl true
    def version, do: "1.0.0"
    @impl true
    def init(_config), do: {:ok, %{}}
  end

  defmodule KeybindRuntime do
    use Minga.Extension

    keybind(:normal, "SPC z z", :noop, "Keybind registration probe")

    command(:keybind_normal_shift_tab, "Normal Shift+Tab",
      execute: {__MODULE__, :normal_shift_tab}
    )

    command(:keybind_insert_shift_tab, "Insert Shift+Tab",
      execute: {__MODULE__, :insert_shift_tab}
    )

    keybind(:normal, "S-TAB", :keybind_normal_shift_tab, "Normal Shift+Tab", filetype: :org)
    keybind(:insert, "S-TAB", :keybind_insert_shift_tab, "Insert Shift+Tab", filetype: :org)

    @spec normal_shift_tab(MingaEditor.State.t()) :: MingaEditor.State.t()
    def normal_shift_tab(state), do: insert_marker(state, "N")

    @spec insert_shift_tab(MingaEditor.State.t()) :: MingaEditor.State.t()
    def insert_shift_tab(state), do: insert_marker(state, "I")

    @spec insert_marker(MingaEditor.State.t(), String.t()) :: MingaEditor.State.t()
    defp insert_marker(state, marker) do
      state |> MingaEditor.Extension.EditorAPI.active_buffer() |> Minga.Buffer.insert_char(marker)
      state
    end

    @impl true
    def name, do: :keybind_runtime
    @impl true
    def description, do: "Keybind runtime"
    @impl true
    def version, do: "1.0.0"
    @impl true
    def init(_config), do: {:ok, %{}}
  end

  defmodule EventRuntime do
    use Minga.Extension

    editor_event_handler(__MODULE__, [:buffer_saved])

    @impl true
    def name, do: :event_runtime
    @impl true
    def description, do: "Event runtime"
    @impl true
    def version, do: "1.0.0"
    @impl true
    def init(_config), do: {:ok, %{}}

    @spec handle_editor_event(term(), term()) :: {:handled, term()}
    def handle_editor_event(state, _event), do: {:handled, state}
  end

  defmodule CrashContributionRuntime do
    use Minga.Extension

    command(:crash_contribution_command, "Crash contribution command",
      execute: {__MODULE__, :run},
      agent_help: true
    )

    editor_event_handler(__MODULE__, [:buffer_saved])

    @impl true
    def name, do: :crash_contribution_runtime
    @impl true
    def description, do: "Crash contribution runtime"
    @impl true
    def version, do: "1.0.0"
    @impl true
    def init(_config), do: {:ok, %{}}

    @impl true
    def child_spec(config) do
      %{
        id: __MODULE__,
        start: {__MODULE__, :start_runtime, [Keyword.get(config, :runtime_test_pid)]},
        restart: :temporary,
        type: :worker
      }
    end

    @spec start_runtime(pid() | nil) :: Agent.on_start()
    def start_runtime(test_pid) do
      result = Agent.start_link(fn -> :crash_contribution_runtime end)
      if is_pid(test_pid), do: send(test_pid, {:runtime_child_started, elem(result, 1)})
      result
    end

    @spec run(term()) :: term()
    def run(state), do: state

    @spec handle_editor_event(term(), term()) :: {:handled, term()}
    def handle_editor_event(state, _event), do: {:handled, state}
  end

  defmodule LeaseRuntime do
    use Minga.Extension

    @impl true
    def name, do: :lease_runtime
    @impl true
    def description, do: "Lease runtime"
    @impl true
    def version, do: "1.0.0"
    @impl true
    def init(_config), do: {:ok, %{}}
  end

  defmodule RuntimeThree do
    use Minga.Extension

    @impl true
    def name, do: :instance_runtime_three
    @impl true
    def description, do: "Third Instance lifecycle runtime"
    @impl true
    def version, do: "1.0.0"
    @impl true
    def init(_config), do: {:ok, %{}}

    @impl true
    def child_spec(config) do
      %{
        id: __MODULE__,
        start: {Agent, :start_link, [fn -> :runtime_three end]},
        restart: Keyword.get(config, :restart, :permanent),
        type: :worker
      }
    end
  end

  setup do
    suffix = System.unique_integer([:positive])
    registry = :"instance_contract_registry_#{suffix}"
    roots = :"instance_contract_roots_#{suffix}"
    commands = :"instance_contract_commands_#{suffix}"
    keymap = :"instance_contract_keymap_#{suffix}"
    callback_registry = :"instance_contract_callbacks_#{suffix}"
    owner = :"instance_contract_artifacts_#{suffix}"
    persistence_key = {__MODULE__, suffix}
    runtime_application = :"instance_contract_app_#{suffix}"

    :ok =
      :application.load(
        {:application, runtime_application,
         [
           description: ~c"instance contract",
           vsn: ~c"1",
           modules: [Runtime, RuntimeTwo, RuntimeThree],
           registered: [],
           applications: [:kernel, :stdlib]
         ]}
      )

    fixture_applications =
      Enum.map(
        [
          ChildSpecFailure,
          BlockedThenStarts,
          InfiniteShutdownThenStops,
          ChildStartFailure,
          CommandRegistrationFailure,
          OptionFailure,
          ModelineFailure,
          KeybindRuntime,
          EventRuntime,
          CrashContributionRuntime,
          LeaseRuntime
        ],
        fn module ->
          application =
            :"instance_contract_#{module |> Module.split() |> List.last() |> Macro.underscore()}_#{suffix}"

          :ok =
            :application.load(
              {:application, application,
               [
                 description: ~c"instance contract fixture",
                 vsn: ~c"1",
                 modules: [module],
                 registered: [],
                 applications: [:kernel, :stdlib]
               ]}
            )

          application
        end
      )

    on_exit(fn ->
      :application.unload(runtime_application)
      Enum.each(fixture_applications, &:application.unload/1)
    end)

    start_supervised!({ExtRegistry, name: registry})
    {:ok, _root_pid} = ExtSupervisor.start_link(name: roots)
    start_supervised!({CommandRegistry, name: commands})
    start_supervised!({KeymapActive, name: keymap})
    start_supervised!({CallbackRegistry, name: callback_registry})

    start_supervised!(
      {ArtifactGenerationState, name: owner, persistence_key: persistence_key},
      id: {ArtifactGenerationState, suffix}
    )

    admission =
      start_supervised!(
        {ArtifactAdmission, name: nil, state_owner: owner},
        id: {ArtifactAdmission, suffix}
      )

    code_lease = start_supervised!({CodeLease, name: nil}, id: {CodeLease, suffix})

    on_exit(fn -> ArtifactGenerationState.reset_for_test(persistence_key) end)

    opts = [
      command_registry: commands,
      keymap: keymap,
      callback_registry: callback_registry,
      artifact_admission: admission,
      code_lease: code_lease
    ]

    {:ok,
     registry: registry,
     roots: roots,
     commands: commands,
     keymap: keymap,
     callback_registry: callback_registry,
     admission: admission,
     code_lease: code_lease,
     runtime_application: runtime_application,
     opts: opts}
  end

  test "module and path declarations publish lifecycle through their Instance", ctx do
    module_name = unique_name(:module_source)
    module_entry = register_module(ctx, module_name, [])
    assert {:ok, module_pid} = start_extension(ctx, module_name, module_entry)
    assert InstanceRegistry.whereis(instance_registry(ctx), :instance, module_name)
    assert {:ok, module_projection} = ExtRegistry.get(ctx.registry, module_name)
    assert module_projection.status == :running
    assert module_projection.pid == module_pid
    assert module_projection.module == Runtime
    assert module_projection.manifest.source == :module
    assert :ok = stop_extension(ctx, module_name, ctx.opts)

    path_name = unique_name(:path_source)
    path_dir = Minga.Test.TempDir.create!()
    path_module = Module.concat(Minga.TestExtensions, Macro.camelize(Atom.to_string(path_name)))

    File.write!(Path.join(path_dir, "extension.ex"), """
    defmodule #{inspect(path_module)} do
      use Minga.Extension
      @impl true
      def name, do: #{inspect(path_name)}
      @impl true
      def description, do: "Path lifecycle"
      @impl true
      def version, do: "1.0.0"
      @impl true
      def init(_config), do: {:ok, %{}}
    end
    """)

    :ok = ExtRegistry.register(ctx.registry, path_name, path_dir, [])
    {:ok, path_entry} = ExtRegistry.get(ctx.registry, path_name)
    assert {:ok, path_pid} = start_extension(ctx, path_name, path_entry)
    assert InstanceRegistry.whereis(instance_registry(ctx), :instance, path_name)
    assert {:ok, path_projection} = ExtRegistry.get(ctx.registry, path_name)
    assert path_projection.status == :running
    assert path_projection.pid == path_pid
    assert path_projection.module == path_module
    assert path_projection.manifest.source == :path
    assert :ok = stop_extension(ctx, path_name, ctx.opts)
  end

  test "a path extension can edit and undo Unicode ranges and batches", ctx do
    name = unique_name(:sdk_bulk_edit)
    module = Module.concat(Minga.TestExtensions, Macro.camelize(Atom.to_string(name)))
    fixture_dir = Minga.Test.TempDir.create!()

    source =
      "../../../sdk/fixtures/sdk_bulk_edit/extension.ex"
      |> Path.expand(__DIR__)
      |> File.read!()
      |> String.replace(
        "defmodule Minga.TestExtensions.SdkBulkEdit do",
        "defmodule #{inspect(module)} do"
      )
      |> String.replace("def name, do: :sdk_bulk_edit", "def name, do: #{inspect(name)}")

    File.write!(Path.join(fixture_dir, "extension.ex"), source)
    assert :ok = ExtRegistry.register(ctx.registry, name, fixture_dir, [])
    assert {:ok, entry} = ExtRegistry.get(ctx.registry, name)
    assert {:ok, _pid} = start_extension(ctx, name, entry)

    fixture = Minga.Test.PickerProjectFixture.start()
    original = "* éøx\n* z"

    {editor, _advice} =
      EditorCase.start_advised_editor(original,
        command_registry: ctx.commands,
        events_registry: fixture.events_registry,
        keymap_server: ctx.keymap,
        options_server: fixture.options_server,
        project_server: fixture.project_server,
        rendering: :disabled
      )

    EditorCase.send_keys_sync(editor, " ze")
    assert EditorCase.buffer_content(editor) == "* é字x\n* z"
    assert :ok = Minga.Buffer.undo(editor.buffer)
    assert EditorCase.buffer_content(editor) == original

    EditorCase.send_keys_sync(editor, " zb")
    assert EditorCase.buffer_content(editor) == "+ éøx\n+ z"
    assert :ok = Minga.Buffer.undo(editor.buffer)
    assert EditorCase.buffer_content(editor) == original

    assert :ok = Minga.Buffer.set_read_only(editor.buffer, true)

    for keys <- [" ze", " zb"] do
      EditorCase.send_keys_sync(editor, keys)
      assert EditorCase.notice_message(editor) == "Edit refused: :read_only"
      assert EditorCase.buffer_content(editor) == original
    end

    assert :ok = Minga.Buffer.set_read_only(editor.buffer, false)
    assert :ok = stop_extension(ctx, name, ctx.opts)
    assert :error = CommandRegistry.lookup(ctx.commands, :sdk_bulk_edit_batch)
    EditorCase.send_keys_sync(editor, " ze")
    assert EditorCase.buffer_content(editor) == original

    assert {:ok, _pid} = start_extension(ctx, name, entry)
    EditorCase.send_keys_sync(editor, " ze")
    assert EditorCase.buffer_content(editor) == "* é字x\n* z"
    assert :ok = stop_extension(ctx, name, ctx.opts)
  end

  test "an undeclared actionable path sidebar fails before a live runtime starts", ctx do
    {:ok, host} = Publication.host(start_supervised!({Publication, name: nil}))

    {name, entry, _dir} =
      path_sidebar_extension(ctx, shortcut: "different-sidebar", pause: :before_action)

    task = Task.async(fn -> start_extension(ctx, name, entry, publication_owner: host) end)
    assert_receive {:sdk_sidebar_setup_paused, worker, ^name}
    assert Publication.sidebar_ids(host) == []
    send(worker, :resume_setup)

    assert {:error, message} = Task.await(task, wait_timeout())
    assert message =~ "extension #{name} sidebar \"sdk-sidebar\""
    assert message =~ "focused keybind"
    assert message =~ "pointer_only?: true"
    assert Publication.sidebar_ids(host) == []
    assert :inactive = CodeLease.source_status({:extension, name}, server: ctx.code_lease)
    assert :error = CommandRegistry.lookup(ctx.commands, :sdk_sidebar_probe)
    refute_received {:sdk_sidebar_child_started, ^name}
  end

  test "a broad SDK requirement cannot bypass editorless setup or be replaced on disk", ctx do
    {name, entry, dir} = path_sidebar_extension(ctx, requirement: ">= 0.2.0")
    opts = [publication_owner: :editorless]

    assert {:error, message} = start_extension(ctx, name, entry, opts)
    assert message =~ "pointer_only?: true"
    refute_received {:sdk_sidebar_child_started, ^name}

    write_sidebar_sdk_requirement(dir, "~> 0.3.0")

    assert Source.pending_restart?(name, entry, ctx.opts)
    assert {:error, ^message} = start_extension(ctx, name, entry, opts)
    refute_received {:sdk_sidebar_child_started, ^name}
  end

  test "sidebar setup publishes none of its draft if another owner claims an ID", ctx do
    {:ok, host} = Publication.host(start_supervised!({Publication, name: nil}))
    {name, entry, _dir} = path_sidebar_extension(ctx, pointer_only?: true, pause: :after_action)

    task = Task.async(fn -> start_extension(ctx, name, entry, publication_owner: host) end)
    assert_receive {:sdk_sidebar_setup_paused, worker, ^name}
    assert Publication.sidebar_ids(host) == []
    assert :ok = Sidebar.register(host, :config, id: "sdk-sidebar", display_name: "Other owner")

    send(worker, :resume_setup)
    assert {:error, message} = Task.await(task, wait_timeout())
    assert message =~ "duplicate_sidebar_id"
    assert Publication.sidebar_ids(host) == ["sdk-sidebar"]
    assert %{value: %{display_name: "Other owner"}} = Publication.sidebar(host, "sdk-sidebar")
    assert_receive {:sdk_sidebar_child_started, ^name}
  end

  test "accepted sidebar setup remains invisible through a failed runtime child start", ctx do
    {:ok, host} = Publication.host(start_supervised!({Publication, name: nil}))
    {name, entry, _dir} = path_sidebar_extension(ctx, pointer_only?: true, fail_child?: true)

    task = Task.async(fn -> start_extension(ctx, name, entry, publication_owner: host) end)
    assert_receive {:sdk_sidebar_child_entered, child, ^name}
    assert Publication.sidebar_ids(host) == []
    send(child, :fail_child)

    assert {:error, _reason} = Task.await(task, wait_timeout())
    assert Publication.sidebar_ids(host) == []
    refute_received {:sdk_sidebar_child_started, ^name}
  end

  test "current SDK sidebar setup stays private until startup is accepted", ctx do
    {:ok, host} = Publication.host(start_supervised!({Publication, name: nil}))

    {name, entry, _dir} =
      path_sidebar_extension(ctx, requirement: "~> 0.3.0", fail_child?: true)

    task = Task.async(fn -> start_extension(ctx, name, entry, publication_owner: host) end)
    assert_receive {:sdk_sidebar_child_entered, child, ^name}
    assert Publication.sidebar_ids(host) == []
    send(child, :fail_child)

    assert {:error, _reason} = Task.await(task, wait_timeout())
    assert Publication.sidebar_ids(host) == []
  end

  test "callbacks remain unavailable while accepted sidebar setup waits to publish", ctx do
    owner = start_supervised!({Publication, name: nil})
    {:ok, host} = Publication.host(owner)
    {name, entry, _dir} = path_sidebar_extension(ctx, pointer_only?: true, pause: :after_action)
    source = {:extension, name}

    task = Task.async(fn -> start_extension(ctx, name, entry, publication_owner: host) end)
    assert_receive {:sdk_sidebar_setup_paused, worker, ^name}

    trace = :trace.session_create(__MODULE__, self(), [])
    assert 1 = :trace.process(trace, worker, true, [:send])
    :ok = :sys.suspend(owner)

    try do
      send(worker, :resume_setup)

      assert_receive {:trace, ^worker, :send,
                      {:"$gen_call", _from, {:mutate, _origin, {:refresh_commands, _}, nil}},
                      ^owner}

      assert :preparing == CodeLease.source_status(source, server: ctx.code_lease)
      assert {:ok, command} = CommandRegistry.lookup(ctx.commands, :sdk_sidebar_probe)

      assert {:extension_callback, ^source, _module, :probe, {:error, _reason}} =
               command.execute.(%{})

      assert Publication.sidebar_ids(host) == []
    after
      :sys.resume(owner)
      :trace.session_destroy(trace)
    end

    assert {:ok, _runtime} = Task.await(task, wait_timeout())
    assert :active == CodeLease.source_status(source, server: ctx.code_lease)
    assert %{value: %{id: "sdk-sidebar"}} = Publication.sidebar(host, "sdk-sidebar")
    assert :ok = stop_extension(ctx, name, ctx.opts)
  end

  test "a rejected lease arm cannot project running or publish a staged sidebar", ctx do
    owner = start_supervised!({Publication, name: nil})
    {:ok, host} = Publication.host(owner)
    {name, entry, _dir} = path_sidebar_extension(ctx, pointer_only?: true, pause: :after_action)
    source = {:extension, name}

    task = Task.async(fn -> start_extension(ctx, name, entry, publication_owner: host) end)
    assert_receive {:sdk_sidebar_setup_paused, worker, ^name}
    authority = instance_pid(ctx, name)

    # Keep the Publication origin available while rejecting the captured activation at arming.
    :sys.replace_state(ctx.code_lease, fn state ->
      put_in(state.sources[source].activation, make_ref())
    end)

    trace = :trace.session_create(__MODULE__, self(), [])
    assert 1 = :trace.process(trace, owner, true, [:send])
    assert 1 = :trace.process(trace, authority, true, [:send])
    :ok = :sys.suspend(ctx.registry)

    try do
      send(worker, :resume_setup)

      # Only the Instance's rollback may write to Registry. Publication must never queue running.
      assert_receive {:trace, ^authority, :send, {:"$gen_call", _from, {:get_and_update, _}},
                      _target}

      refute_received {:trace, ^owner, :send, {:"$gen_call", _, {:get_and_update, _}}, _}
      assert Process.alive?(owner)
      assert Publication.sidebar_ids(host) == []

      assert {:ok, command} = CommandRegistry.lookup(ctx.commands, :sdk_sidebar_probe)
      assert {:extension_callback, ^source, _, :probe, {:error, _}} = command.execute.(%{})
    after
      :sys.resume(ctx.registry)
      :trace.session_destroy(trace)
    end

    assert {:error, {:source_not_preparing, ^source}} = Task.await(task, wait_timeout())
    assert {:ok, %{pid: nil, status: :load_error}} = ExtRegistry.get(ctx.registry, name)
    assert Publication.sidebar_ids(host) == []
  end

  test "a queued registry projection cannot activate after its Instance dies", ctx do
    owner = start_supervised!({Publication, name: nil})
    {:ok, host} = Publication.host(owner)
    {name, entry, _dir} = path_sidebar_extension(ctx, pointer_only?: true, pause: :after_action)
    source = {:extension, name}

    task = Task.async(fn -> start_extension(ctx, name, entry, publication_owner: host) end)
    assert_receive {:sdk_sidebar_setup_paused, worker, ^name}
    authority = instance_pid(ctx, name)

    trace = :trace.session_create(__MODULE__, self(), [])
    assert 1 = :trace.process(trace, owner, true, [:send])
    :ok = :sys.suspend(ctx.registry)

    try do
      send(worker, :resume_setup)
      assert_receive {:trace, ^owner, :send, {:"$gen_call", _from, {:get_and_update, _}}, _target}
      assert :preparing == CodeLease.source_status(source, server: ctx.code_lease)

      ref = Process.monitor(authority)
      Process.exit(authority, :kill)
      assert_receive {:DOWN, ^ref, :process, ^authority, :killed}
    after
      :sys.resume(ctx.registry)
      :trace.session_destroy(trace)
    end

    assert {:error, _reason} = Task.await(task, wait_timeout())
    _replacement = await_new_instance(ctx, name, authority)
    assert_eventually_phase(ctx, name, :load_error)
    assert {:ok, %{pid: nil, status: :load_error}} = ExtRegistry.get(ctx.registry, name)
    assert :inactive == CodeLease.source_status(source, server: ctx.code_lease)
    assert Process.alive?(owner)
    assert Publication.sidebar_ids(host) == []
  end

  test "a queued registry projection cannot activate after publication owner death", ctx do
    owner = start_supervised!({Publication, name: nil})
    {:ok, host} = Publication.host(owner)
    {name, entry, _dir} = path_sidebar_extension(ctx, pointer_only?: true, pause: :after_action)
    source = {:extension, name}

    task = Task.async(fn -> start_extension(ctx, name, entry, publication_owner: host) end)
    assert_receive {:sdk_sidebar_setup_paused, worker, ^name}

    trace = :trace.session_create(__MODULE__, self(), [])
    assert 1 = :trace.process(trace, owner, true, [:send])
    :ok = :sys.suspend(ctx.registry)

    try do
      send(worker, :resume_setup)
      assert_receive {:trace, ^owner, :send, {:"$gen_call", _from, {:get_and_update, _}}, _target}

      ref = Process.monitor(owner)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^owner, :killed}
    after
      :sys.resume(ctx.registry)
      :trace.session_destroy(trace)
    end

    assert {:error, _reason} = Task.await(task, wait_timeout())
    assert {:ok, %{pid: nil, status: :load_error}} = ExtRegistry.get(ctx.registry, name)
    assert :inactive == CodeLease.source_status(source, server: ctx.code_lease)
  end

  test "withdrawal after Registry acceptance suppresses the startup Editor wake", ctx do
    %{task: task, host: host, name: name, authority: authority, editor: editor} =
      pause_at_accepted_sidebar(ctx)

    source = {:extension, name}
    epoch = host.epoch

    try do
      try do
        # Registry accepted, but Publication has been suspended before the sidebar insert.
        assert :preparing == CodeLease.source_status(source, server: ctx.code_lease)
        assert Publication.sidebar_ids(host) == []
        assert {:ok, _token} = CodeLease.quiesce_source(source, server: ctx.code_lease)
      after
        :erlang.resume_process(host.owner)
      end

      # Ask Publication itself to send the observer a barrier after it handled startup.
      # With the Instance still suspended, it cannot have requested the later withdrawal wake.
      barrier = make_ref()

      :sys.replace_state(host.owner, fn state ->
        send(editor, {:startup_observer_barrier, barrier})
        state
      end)

      assert_receive {:startup_observer_barrier, ^barrier}
      refute_received {:extension_publication_changed, ^epoch}
      assert %{value: %{id: "sdk-sidebar"}} = Publication.sidebar(host, "sdk-sidebar")
    after
      if Process.alive?(authority), do: :erlang.resume_process(authority)
    end

    assert {:error, :startup_withdrawn} = Task.await(task, wait_timeout())
    assert_receive {:extension_publication_changed, ^epoch}
    assert Publication.sidebar_ids(host) == []
    assert {:ok, %{pid: nil, status: :load_error}} = ExtRegistry.get(ctx.registry, name)
  end

  test "withdrawal after the real Editor wake fences the pending Instance success", ctx do
    {task, host, name, _authority} =
      interrupt_start_after_sidebar_wake(ctx, fn _host, name, _authority, _runtime ->
        assert :active == CodeLease.source_status({:extension, name}, server: ctx.code_lease)

        assert {:ok, _token} =
                 CodeLease.quiesce_source({:extension, name}, server: ctx.code_lease)
      end)

    assert {:error, :startup_withdrawn} = Task.await(task, wait_timeout())
    assert {:ok, %{pid: nil, status: :load_error}} = ExtRegistry.get(ctx.registry, name)
    assert Publication.sidebar_ids(host) == []
  end

  test "a child exit after the real Editor wake cannot produce startup success", ctx do
    {task, host, name, _authority} =
      interrupt_start_after_sidebar_wake(ctx, fn _host, _name, _authority, runtime ->
        ref = Process.monitor(runtime)
        Process.exit(runtime, :kill)
        assert_receive {:DOWN, ^ref, :process, ^runtime, :killed}
      end)

    assert {:error, :runtime_exited_during_start} = Task.await(task, wait_timeout())
    assert {:ok, %{pid: nil, status: :load_error}} = ExtRegistry.get(ctx.registry, name)
    assert Publication.sidebar_ids(host) == []
  end

  test "Instance recovery settles an unclaimed start so later runtime replacement stays callable",
       ctx do
    {task, host, name, authority} =
      interrupt_start_after_sidebar_wake(ctx, fn host, _name, authority, runtime ->
        send(self(), {:woken_runtime, runtime})
        assert Process.alive?(host.owner)
        Process.exit(authority, :kill)
      end)

    assert_receive {:woken_runtime, runtime}
    assert {:error, _reason} = Task.await(task, wait_timeout())
    successor = await_new_instance(ctx, name, authority)

    assert {:ok, ^runtime} = Instance.start(successor)
    assert %{value: %{id: "sdk-sidebar"}} = Publication.sidebar(host, "sdk-sidebar")
    assert :active == CodeLease.source_status({:extension, name}, server: ctx.code_lease)

    Process.exit(runtime, :kill)
    replacement = await_runtime_replacement(ctx, name, runtime)
    assert Process.alive?(replacement)
    assert {:ok, command} = CommandRegistry.lookup(ctx.commands, :sdk_sidebar_probe)

    assert {:extension_callback, {:extension, ^name}, _, :probe, {:ok, %{}}} =
             command.execute.(%{})
  end

  test "Instance recovery cannot adopt a pending start whose Publication died after the wake",
       ctx do
    {task, host, name, authority} =
      interrupt_start_after_sidebar_wake(ctx, fn host, name, authority, _runtime ->
        ref = Process.monitor(host.owner)
        Process.exit(host.owner, :kill)
        assert_receive {:DOWN, ^ref, :process, _, :killed}

        assert :preparing ==
                 CodeLease.source_status({:extension, name}, server: ctx.code_lease)

        Process.exit(authority, :kill)
      end)

    assert {:error, _reason} = Task.await(task, wait_timeout())
    _replacement = await_new_instance(ctx, name, authority)
    assert_eventually_phase(ctx, name, :load_error)
    assert {:ok, %{pid: nil, status: :load_error}} = ExtRegistry.get(ctx.registry, name)
    assert :inactive == CodeLease.source_status({:extension, name}, server: ctx.code_lease)
    assert Publication.sidebar_ids(host) == []
  end

  test "a replaced declaration cannot publish the old runtime or sidebar draft", ctx do
    {:ok, host} = Publication.host(start_supervised!({Publication, name: nil}))
    {name, entry, dir} = path_sidebar_extension(ctx, pointer_only?: true, fail_child?: true)
    task = Task.async(fn -> start_extension(ctx, name, entry, publication_owner: host) end)
    assert_receive {:sdk_sidebar_child_entered, child, ^name}

    assert :ok = ExtRegistry.register(ctx.registry, name, dir, replacement: true)
    send(child, :resume_child)

    assert {:error, reason} = Task.await(task, wait_timeout())
    assert inspect(reason) =~ "extension_declaration_changed"
    assert Publication.sidebar_ids(host) == []

    assert {:ok, %{status: :stopped, pid: nil, config: [replacement: true]}} =
             ExtRegistry.get(ctx.registry, name)
  end

  test "a sidebar setup draft reports live ownership errors on updates and withdrawals", ctx do
    {:ok, host} = Publication.host(start_supervised!({Publication, name: nil}))
    assert :ok = Sidebar.register(host, :config, id: "owner-probe", display_name: "Other owner")
    {name, entry, _dir} = path_sidebar_extension(ctx, pointer_only?: true, check_owner?: true)
    opts = Keyword.put(ctx.opts, :publication_owner, host)

    assert {:ok, _pid} = start_extension(ctx, name, entry, opts)

    assert_receive {:sdk_sidebar_ownership, {:error, {:owned_by, :config}},
                    {:error, {:owned_by, :config}}}

    assert %{value: %{display_name: "Other owner"}} = Publication.sidebar(host, "owner-probe")
    assert :ok = stop_extension(ctx, name, opts)
  end

  test "pointer-only path sidebars accept clicks and reject undeclared updates", ctx do
    {:ok, host} = Publication.host(start_supervised!({Publication, name: nil}))
    {name, entry, _dir} = path_sidebar_extension(ctx, pointer_only?: true)
    opts = Keyword.put(ctx.opts, :publication_owner, host)

    assert {:ok, _pid} = start_extension(ctx, name, entry, opts)
    assert_receive {:sdk_sidebar_child_started, ^name}

    state = host |> then(&TestHelpers.base_state(panel_publication: &1)) |> SidebarView.capture()
    {%{offer: offer}, target} = SidebarView.frame(state)
    state = PanelOffers.frame_applied(state, PanelOffers.frame_binding(state, target))

    result = GuiActionHandler.dispatch(state, {:surface_action, 7, offer, "refresh", 0})
    assert Editing.active_register(result) == "p"
    assert %{value: %{display_name: "SDK sidebar"}} = Publication.sidebar(host, "sdk-sidebar")
    refute Map.has_key?(Publication.sidebar(host, "sdk-sidebar").value, :pointer_only?)

    focused = Sidebar.pointer_focus(result, "sdk-sidebar")
    assert %{focused?: true} = Sidebar.active_in_editor(focused)
    assert {:passthrough, unchanged} = MingaEditor.Input.Sidebar.handle_key(focused, ?r, 0)
    assert Editing.active_register(unchanged) == "p"
    assert :ok = stop_extension(ctx, name, opts)
  end

  test "a broad requirement with the exact scoped shortcut can activate", ctx do
    {name, entry, _dir} =
      path_sidebar_extension(ctx,
        requirement: ">= 0.2.0",
        shortcut: "sdk-sidebar"
      )

    opts = Keyword.put(ctx.opts, :publication_owner, :editorless)

    assert {:ok, _pid} = start_extension(ctx, name, entry, opts)
    assert_receive {:sdk_sidebar_child_started, ^name}
    assert :ok = stop_extension(ctx, name, opts)
  end

  test "a current-only SDK requirement can activate an actionable sidebar", ctx do
    {name, entry, _dir} = path_sidebar_extension(ctx, requirement: "~> 0.3.0")
    opts = Keyword.put(ctx.opts, :publication_owner, :editorless)

    assert {:ok, _pid} = start_extension(ctx, name, entry, opts)
    assert_receive {:sdk_sidebar_child_started, ^name}
    assert :ok = stop_extension(ctx, name, opts)
  end

  test "a Hex declaration cannot start a resident app without an admitted build", ctx do
    name = unique_name(:hex_application_source)

    :ok =
      ExtRegistry.register_hex(ctx.registry, name, Atom.to_string(ctx.runtime_application),
        app: ctx.runtime_application
      )

    {:ok, entry} = ExtRegistry.get(ctx.registry, name)
    assert {:error, message} = start_extension(ctx, name, entry)
    assert message =~ "no SDK metadata for the selected build"
    refute List.keymember?(Application.started_applications(), ctx.runtime_application, 0)
    assert :error = ArtifactAdmission.source_modules({:extension, name}, server: ctx.admission)
  end

  test "JSON and resolved Git declarations use the same Instance lifecycle", ctx do
    json_name = unique_name(:json_source)
    json_dir = Minga.Test.TempDir.create!()

    File.write!(Path.join(json_dir, "plugin.json"), """
    {"name":"#{json_name}","version":"1.0.0","description":"JSON lifecycle"}
    """)

    :ok = ExtRegistry.register(ctx.registry, json_name, json_dir, [])
    {:ok, json_entry} = ExtRegistry.get(ctx.registry, json_name)
    assert {:ok, json_pid} = start_extension(ctx, json_name, json_entry)
    assert InstanceRegistry.whereis(instance_registry(ctx), :instance, json_name)
    assert {:ok, json_projection} = ExtRegistry.get(ctx.registry, json_name)
    assert json_projection.pid == json_pid
    assert json_projection.manifest.source == :path
    assert :ok = stop_extension(ctx, json_name, ctx.opts)
    refute Process.alive?(json_pid)

    git_name = unique_name(:resolved_git_source)
    git_dir = Minga.Test.TempDir.create!()
    git_module = Module.concat(Minga.TestExtensions, Macro.camelize(Atom.to_string(git_name)))

    File.write!(Path.join(git_dir, "extension.ex"), """
    defmodule #{inspect(git_module)} do
      use Minga.Extension
      @impl true
      def name, do: #{inspect(git_name)}
      @impl true
      def description, do: "Resolved Git lifecycle"
      @impl true
      def version, do: "1.0.0"
      @impl true
      def init(_config), do: {:ok, %{}}
    end
    """)

    assert {_, 0} = System.cmd("git", ["init", "--quiet"], cd: git_dir)
    assert {_, 0} = System.cmd("git", ["add", "--", "extension.ex"], cd: git_dir)

    identity = ~w(-c user.email=test@example.com -c user.name=Test -c commit.gpgsign=false)

    assert {_, 0} =
             System.cmd("git", identity ++ ~w(commit -q --no-verify -m fixture), cd: git_dir)

    :ok = ExtRegistry.register_git(ctx.registry, git_name, "https://example.invalid/repo", [])

    :ok =
      ExtRegistry.update_entry(
        ctx.registry,
        git_name,
        &Minga.Extension.Entry.resolve_git_path(&1, git_dir)
      )

    {:ok, git_entry} = ExtRegistry.get(ctx.registry, git_name)
    git_file = Path.join(git_dir, "extension.ex")
    committed = File.read!(git_file)
    File.write!(git_file, committed <> "\n# Source-first checkout change\n")

    assert {:error, message} = Source.prepare(git_name, git_entry, ctx.opts)
    assert message =~ "extension_git_source_changed"

    File.write!(git_file, committed)
    assert {:ok, git_pid} = start_extension(ctx, git_name, git_entry)
    assert InstanceRegistry.whereis(instance_registry(ctx), :instance, git_name)
    assert {:ok, git_projection} = ExtRegistry.get(ctx.registry, git_name)
    assert git_projection.pid == git_pid
    assert git_projection.manifest.source == :git
    assert :ok = stop_extension(ctx, git_name, ctx.opts)
    refute Process.alive?(git_pid)
  end

  test "first concurrent callers synchronize through root and Instance registration", ctx do
    name = unique_name(:concurrent_root_start)
    entry = register_module(ctx, name, init_gate: {self(), {:ok, %{}}})
    parent = self()

    callers =
      for _index <- 1..12 do
        Task.async(fn ->
          send(parent, {:root_start_ready, self()})
          receive do: (:start_now -> start_extension(ctx, name, entry))
        end)
      end

    caller_pids =
      Enum.map(callers, fn _caller ->
        assert_receive {:root_start_ready, caller_pid}
        caller_pid
      end)

    Enum.each(caller_pids, &send(&1, :start_now))
    assert_receive {:init_entered, workflow}
    send(workflow, :continue_init)

    results = Enum.map(callers, &Task.await(&1, wait_timeout()))
    assert [{:ok, runtime}] = Enum.uniq(results)
    assert is_pid(runtime)
    refute Enum.any?(results, &match?({:error, {:instance_not_started, _}}, &1))
    refute_receive {:init_entered, _duplicate_workflow}, 0
  end

  test "concurrent starts join one transition and return the same runtime PID", ctx do
    name = unique_name(:concurrent_start)
    config = [init_gate: {self(), {:ok, %{}}}]
    entry = register_module(ctx, name, config)

    first = Task.async(fn -> start_extension(ctx, name, entry) end)
    assert_receive {:init_entered, workflow}

    second = Task.async(fn -> start_extension(ctx, name, entry) end)

    assert {:starting, %{waiters: [_, _]}} =
             await_phase(ctx, name, fn
               {:starting, %{waiters: [_, _]}} = phase -> phase
               _phase -> nil
             end)

    send(workflow, :continue_init)
    assert {:ok, pid} = Task.await(first, wait_timeout())
    assert {:ok, ^pid} = Task.await(second, wait_timeout())
    assert {:running, %{pid: ^pid}} = Instance.phase(instance(ctx, name))
  end

  test "concurrent failed starts converge through one rollback", ctx do
    name = unique_name(:failed_start)
    config = [init_gate: {self(), {:error, :boom}}]
    entry = register_module(ctx, name, config)

    first = Task.async(fn -> start_extension(ctx, name, entry) end)
    assert_receive {:init_entered, workflow}
    second = Task.async(fn -> start_extension(ctx, name, entry) end)

    assert {:starting, %{waiters: [_, _]}} =
             await_phase(ctx, name, fn
               {:starting, %{waiters: [_, _]}} = phase -> phase
               _phase -> nil
             end)

    send(workflow, :continue_init)

    assert {:error, reason} = Task.await(first, wait_timeout())
    assert {:error, ^reason} = Task.await(second, wait_timeout())
    assert {:load_error, %{reason: ^reason}} = Instance.phase(instance(ctx, name))
    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == :empty
  end

  test "child-spec and child-start failures keep exact facade tuples and safe retry state", ctx do
    child_spec_name = unique_name(:child_spec_failure)
    child_spec_entry = register_module(ctx, child_spec_name, [], ChildSpecFailure)

    assert {:error, {:child_spec_failed, "child spec exploded"}} =
             start_extension(ctx, child_spec_name, child_spec_entry)

    assert {:ok,
            %{
              status: :load_error,
              pid: nil,
              last_error: {:child_spec_failed, "child spec exploded"}
            }} = ExtRegistry.get(ctx.registry, child_spec_name)

    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, child_spec_name)) == :empty

    child_start_name = unique_name(:child_start_failure)
    child_start_entry = register_module(ctx, child_start_name, [], ChildStartFailure)

    assert {:error, :child_refused_start} =
             start_extension(ctx, child_start_name, child_start_entry)

    assert {:ok, %{status: :load_error, pid: nil, last_error: :child_refused_start}} =
             ExtRegistry.get(ctx.registry, child_start_name)

    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, child_start_name)) == :empty
  end

  test "contribution registration failure rolls back exactly once and retry is safe", ctx do
    name = unique_name(:command_registration_failure)
    entry = register_module(ctx, name, [], CommandRegistrationFailure)

    assert :ok =
             CommandRegistry.register(
               ctx.commands,
               :config,
               :authority_duplicate_command,
               "Existing command",
               fn state -> state end
             )

    reason =
      {:duplicate_name, :authority_duplicate_command, :config, {:extension, name}}

    assert {:error, ^reason} = start_extension(ctx, name, entry)

    assert {:ok, %{status: :load_error, pid: nil, last_error: ^reason}} =
             ExtRegistry.get(ctx.registry, name)

    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == :empty
    assert :ok = CommandRegistry.unregister(ctx.commands, :authority_duplicate_command)
    assert {:ok, runtime} = start_extension(ctx, name, entry)
    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == {:ok, runtime}
    assert {:ok, _command} = CommandRegistry.lookup(ctx.commands, :authority_duplicate_command)
  end

  test "failed stub cleanup blocks activation until cleanup retry succeeds", ctx do
    name = unique_name(:stub_cleanup_failure)

    entry =
      register_module(
        ctx,
        name,
        [load_policy: {:on_command, [:authority_duplicate_command]}],
        CommandRegistrationFailure
      )

    assert :ok =
             CommandRegistry.register(
               ctx.commands,
               :config,
               :authority_duplicate_command,
               "Existing command",
               fn state -> state end
             )

    cleanup = fn _source -> {:error, :stub_cleanup_busy} end
    opts = Keyword.put(ctx.opts, :callbacks, %{stub_cleanup_failure: cleanup})

    assert {:error, {:cleanup_failed, _stub_reason, failures}} =
             ExtSupervisor.register_lazy_extension(
               ctx.roots,
               ctx.registry,
               name,
               entry,
               opts
             )

    assert Enum.any?(failures, &match?(%{family: :stub_cleanup_failure}, &1))
    assert {:cleanup_failed, _context} = Instance.phase(instance(ctx, name))

    assert {:error, {:cleanup_retry_required, _reason}} =
             start_extension(ctx, name, entry, opts)

    assert :ok = stop_extension(ctx, name, Keyword.put(ctx.opts, :callbacks, %{}))
    assert :ok = CommandRegistry.unregister(ctx.commands, :authority_duplicate_command)

    assert :ok =
             ExtSupervisor.register_lazy_extension(
               ctx.roots,
               ctx.registry,
               name,
               entry,
               ctx.opts
             )
  end

  test "an extension's Shift+Tab runs different commands in Normal and Insert only in Org", ctx do
    name = unique_name(:shift_tab_keybind)
    entry = register_module(ctx, name, [], KeybindRuntime)
    assert {:ok, _runtime} = start_extension(ctx, name, entry)

    fixture = Minga.Test.PickerProjectFixture.start()

    editor =
      EditorCase.start_editor("body",
        command_registry: ctx.commands,
        events_registry: fixture.events_registry,
        keymap_server: ctx.keymap,
        options_server: fixture.options_server,
        project_server: fixture.project_server,
        rendering: :disabled
      )

    assert :ok = Minga.Buffer.set_filetype(editor.buffer, :org)

    EditorCase.send_key_sync(editor, ?t)
    EditorCase.send_key_sync(editor, ?\t, 0x01)
    assert EditorCase.buffer_content(editor) == "body"

    EditorCase.send_key_sync(editor, ?\t, 0x01)
    assert EditorCase.buffer_content(editor) == "Nbody"

    EditorCase.send_key_sync(editor, ?i)
    assert EditorCase.editor_mode(editor) == :insert
    EditorCase.send_key_sync(editor, ?\t, 0x01)
    assert EditorCase.buffer_content(editor) == "NIbody"

    assert :ok = Minga.Buffer.set_filetype(editor.buffer, :text)
    EditorCase.send_key_sync(editor, ?\t, 0x01)
    EditorCase.send_key_sync(editor, 27)
    EditorCase.send_key_sync(editor, ?\t, 0x01)
    assert EditorCase.buffer_content(editor) == "NIbody"

    assert :ok = stop_extension(ctx, name, ctx.opts)
  end

  test "keybind event and lease registration failures retain exact projection and retry safely",
       ctx do
    cases = [
      {:keybind, KeybindRuntime, [keymap: :missing_keymap_authority]},
      {:event, EventRuntime, [callback_registry: :missing_callback_authority]},
      {:lease, LeaseRuntime, [code_lease: :missing_lease_authority]}
    ]

    Enum.each(cases, fn {family, module, failing_opts} ->
      name = unique_name(family)
      entry = register_module(ctx, name, [], module)
      opts = Keyword.merge(ctx.opts, failing_opts)
      assert {:error, reason} = start_extension(ctx, name, entry, opts)
      assert {:ok, projection} = ExtRegistry.get(ctx.registry, name)
      assert projection.status == :load_error
      assert projection.last_error == reason

      case projection.pid do
        pid when is_pid(pid) ->
          assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == {:ok, pid}

        nil ->
          assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == :empty
      end

      if match?({:cleanup_failed, _, _}, reason) do
        assert :ok = stop_extension(ctx, name, ctx.opts)
      end

      assert {:ok, runtime} = start_extension(ctx, name, entry, ctx.opts)
      assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == {:ok, runtime}
      assert :ok = stop_extension(ctx, name, ctx.opts)
    end)
  end

  test "a safely rolled back failed start can retry through the same Instance", ctx do
    name = unique_name(:failed_start_retry)
    attempts = start_supervised!({Agent, fn -> 0 end})

    init_result = fn ->
      Agent.get_and_update(attempts, fn
        0 -> {{:error, :first_attempt_failed}, 1}
        count -> {{:ok, %{}}, count + 1}
      end)
    end

    entry = register_module(ctx, name, init_gate: {self(), init_result})
    first = Task.async(fn -> start_extension(ctx, name, entry) end)
    assert_receive {:init_entered, first_workflow}
    send(first_workflow, :continue_init)
    assert {:error, _reason} = Task.await(first, wait_timeout())
    assert {:load_error, _context} = Instance.phase(instance(ctx, name))
    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == :empty

    second = Task.async(fn -> start_extension(ctx, name, entry) end)
    assert_receive {:init_entered, second_workflow}
    send(second_workflow, :continue_init)
    assert {:ok, replacement} = Task.await(second, wait_timeout())
    assert {:running, %{pid: ^replacement}} = Instance.phase(instance(ctx, name))
  end

  test "stop during a successful start replies both callers and cleans once", ctx do
    name = unique_name(:stop_during_successful_start)
    entry = register_module(ctx, name, init_gate: {self(), {:ok, %{}}})
    parent = self()

    cleanup = fn source ->
      send(parent, {:stop_during_start_cleanup, source})
      :ok
    end

    opts = Keyword.put(ctx.opts, :callbacks, %{cleanup_probe: cleanup})
    start_task = Task.async(fn -> start_extension(ctx, name, entry, opts) end)
    assert_receive {:init_entered, workflow}
    stop_task = Task.async(fn -> stop_extension(ctx, name, opts) end)

    assert await_phase(ctx, name, &match?({:starting, %{stop_waiters: [_]}}, &1))

    send(workflow, :continue_init)

    assert {:ok, runtime} = Task.await(start_task, wait_timeout())
    runtime_ref = Process.monitor(runtime)
    assert :ok = Task.await(stop_task, wait_timeout())
    assert_receive {:stop_during_start_cleanup, {:extension, ^name}}
    refute_receive {:stop_during_start_cleanup, {:extension, ^name}}, 0
    assert_receive {:DOWN, ^runtime_ref, :process, ^runtime, _reason}
  end

  test "stop during a failed start reports incomplete rollback to both callers", ctx do
    name = unique_name(:stop_during_failed_start)
    entry = register_module(ctx, name, init_gate: {self(), {:error, :start_failed}})

    cleanup = fn _source -> {:error, :rollback_cleanup_failed} end
    opts = Keyword.put(ctx.opts, :callbacks, %{cleanup_failure: cleanup})
    start_task = Task.async(fn -> start_extension(ctx, name, entry, opts) end)
    assert_receive {:init_entered, workflow}
    stop_task = Task.async(fn -> stop_extension(ctx, name, opts) end)

    assert await_phase(ctx, name, &match?({:starting, %{stop_waiters: [_]}}, &1))

    send(workflow, :continue_init)

    assert {:error, {:cleanup_failed, "init failed: :start_failed", failures}} =
             Task.await(start_task, wait_timeout())

    assert Enum.any?(failures, &match?(%{family: :cleanup_failure}, &1))

    assert {:error, {:cleanup_failed, "init failed: :start_failed", ^failures}} =
             Task.await(stop_task, wait_timeout())

    assert {:cleanup_failed, _context} = Instance.phase(instance(ctx, name))
  end

  test "concurrent stops finalize once", ctx do
    name = unique_name(:concurrent_stop)
    entry = register_module(ctx, name, [])
    assert {:ok, _pid} = start_extension(ctx, name, entry)
    test_pid = self()

    finalizer = fn source ->
      send(test_pid, {:finalizer_entered, self(), source})

      receive do
        :finish_finalizer -> :ok
      end
    end

    opts = Keyword.put(ctx.opts, :callbacks, %{editor_effects: finalizer})
    first = Task.async(fn -> stop_extension(ctx, name, opts) end)
    assert_receive {:finalizer_entered, finalizer_pid, {:extension, ^name}}
    second = Task.async(fn -> stop_extension(ctx, name, opts) end)
    refute Task.yield(second, 50)
    send(finalizer_pid, :finish_finalizer)

    assert :ok = Task.await(first, wait_timeout())
    assert :ok = Task.await(second, wait_timeout())
    refute_receive {:finalizer_entered, _, _}, 0
    assert :stopped = Instance.phase(instance(ctx, name))
  end

  test "start during stop queues one deterministic intent", ctx do
    name = unique_name(:start_during_stop)
    entry = register_module(ctx, name, [])
    assert {:ok, first_pid} = start_extension(ctx, name, entry)
    test_pid = self()

    finalizer = fn _source ->
      send(test_pid, {:stop_barrier, self()})
      receive do: (:release -> :ok)
    end

    opts = Keyword.put(ctx.opts, :callbacks, %{editor_effects: finalizer})
    stop_task = Task.async(fn -> stop_extension(ctx, name, opts) end)
    assert_receive {:stop_barrier, barrier}
    start_task = Task.async(fn -> start_extension(ctx, name, entry, opts) end)
    refute Task.yield(start_task, 50)
    send(barrier, :release)

    assert :ok = Task.await(stop_task, wait_timeout())
    assert {:ok, replacement} = Task.await(start_task, wait_timeout())
    refute replacement == first_pid
    assert {:running, %{pid: ^replacement}} = Instance.phase(instance(ctx, name))
  end

  test "failed finalization keeps retry context and start cannot bypass it", ctx do
    name = unique_name(:finalizer_retry)
    entry = register_module(ctx, name, [])
    assert {:ok, runtime} = start_extension(ctx, name, entry)
    attempts = start_supervised!({Agent, fn -> 0 end})

    finalizer = fn _source ->
      Agent.get_and_update(attempts, fn
        0 -> {{:error, :editor_busy}, 1}
        count -> {:ok, count + 1}
      end)
    end

    opts = Keyword.put(ctx.opts, :callbacks, %{editor_effects: finalizer})

    assert {:error, {:source_quiesce_failed, %{reason: :editor_busy}}} =
             stop_extension(ctx, name, opts)

    assert {:error, {:cleanup_retry_required, _reason}} = start_extension(ctx, name, entry, opts)
    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == {:ok, runtime}
    assert :ok = stop_extension(ctx, name, opts)
    assert :stopped = Instance.phase(instance(ctx, name))
  end

  test "second unload finalizer failure preserves an exact retry contract", ctx do
    name = unique_name(:unload_finalizer_retry)
    entry = register_module(ctx, name, [])
    attempts = start_supervised!({Agent, fn -> 0 end})

    unload_finalizer = fn _source ->
      Agent.get_and_update(attempts, fn
        0 -> {{:error, :unload_editor_busy}, 1}
        count -> {:ok, count + 1}
      end)
    end

    opts = Keyword.put(ctx.opts, :callbacks, %{editor_extension_unload: unload_finalizer})
    assert {:ok, runtime} = start_extension(ctx, name, entry, opts)

    assert {:error, {:source_quiesce_failed, %{reason: :unload_editor_busy}}} =
             stop_extension(ctx, name, opts)

    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == {:ok, runtime}
    assert CodeLease.source_status({:extension, name}, server: ctx.code_lease) == :active
    assert {:error, {:cleanup_retry_required, _reason}} = start_extension(ctx, name, entry, opts)
    assert :ok = stop_extension(ctx, name, opts)
    assert :stopped = Instance.phase(instance(ctx, name))
  end

  test "cleanup failure blocks start until a successful stop retry", ctx do
    name = unique_name(:cleanup_retry)
    entry = register_module(ctx, name, [])
    assert {:ok, _runtime} = start_extension(ctx, name, entry)
    attempts = start_supervised!({Agent, fn -> 0 end})

    cleanup = fn _source ->
      Agent.get_and_update(attempts, fn
        0 -> {{:error, :cleanup_busy}, 1}
        count -> {:ok, count + 1}
      end)
    end

    opts = Keyword.put(ctx.opts, :callbacks, %{custom_cleanup: cleanup})
    assert {:error, {:cleanup_failed, _failures}} = stop_extension(ctx, name, opts)
    assert {:error, {:cleanup_retry_required, _reason}} = start_extension(ctx, name, entry, opts)
    assert :ok = stop_extension(ctx, name, opts)
    assert {:ok, _replacement} = start_extension(ctx, name, entry, opts)
  end

  test "Help reads a dormant admitted command and follows activation and removal", ctx do
    name = unique_name(:command_help_lazy)
    command = :crash_contribution_command
    project = "/project/extension"

    register_module(
      ctx,
      name,
      [load_policy: {:on_command, [command]}, runtime_test_pid: self()],
      CrashContributionRuntime
    )

    assert :ok =
             ExtRegistry.update_entry(
               ctx.registry,
               name,
               &Minga.Extension.Entry.with_command_visibility(&1, {:project, project})
             )

    assert :ok = ExtSupervisor.start_all(ctx.roots, ctx.registry, ctx.opts)
    authority = instance(ctx, name)

    assert {:ok,
            %{
              origin: "Admitted extension",
              description: "Crash contribution command",
              registration: lazy_registration
            }} =
             CommandRegistry.detail(ctx.commands, {:agent, project}, Atom.to_string(command))

    assert :error =
             CommandRegistry.detail(
               ctx.commands,
               {:agent, "/other/project"},
               Atom.to_string(command)
             )

    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == :empty
    refute_received {:runtime_child_started, _}

    assert {:ok, runtime} = Instance.start(authority)
    assert_receive {:runtime_child_started, ^runtime}

    assert {:ok, %{registration: live_registration}} =
             CommandRegistry.detail(ctx.commands, {:agent, project}, Atom.to_string(command))

    refute live_registration == lazy_registration

    assert :ok = stop_extension(ctx, name, ctx.opts)

    assert :error =
             CommandRegistry.detail(ctx.commands, {:agent, project}, Atom.to_string(command))
  end

  test "racing lazy triggers activate one captured artifact", ctx do
    name = unique_name(:lazy_race)
    config = [load_policy: {:on_command, [:lazy_race]}, init_gate: {self(), {:ok, %{}}}]
    _entry = register_module(ctx, name, config)
    assert :ok = ExtSupervisor.start_all(ctx.roots, ctx.registry, ctx.opts)
    authority = instance(ctx, name)

    first = Task.async(fn -> Instance.start(authority) end)
    assert_receive {:init_entered, workflow}
    second = Task.async(fn -> Instance.start(authority) end)
    send(workflow, :continue_init)

    assert {:ok, pid} = Task.await(first, wait_timeout())
    assert {:ok, ^pid} = Task.await(second, wait_timeout())
  end

  test "deferred batch logs one authority exit and continues later declarations", ctx do
    name = unique_name(:deferred_continues)
    entry = register_module(ctx, name, load_policy: :deferred, runtime_test_pid: self())
    assert :ok = stop_extension(ctx, name, ctx.opts)
    Minga.Events.subscribe(:extension_deferred_batch_complete)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok =
                 Lazy.schedule_deferred_loads([
                   {:missing_deferred_authority, :missing_deferred, entry},
                   {instance(ctx, name), name, entry}
                 ])

        assert_receive {:runtime_child_started, _runtime}

        assert_receive {:minga_event, :extension_deferred_batch_complete,
                        %DeferredBatchCompleteEvent{count: 2}}
      end)

    assert log =~ "Extension missing_deferred deferred load failed"
    assert log =~ "instance_call_exit"
  end

  test "deferred activation rejects a re-registered declaration identity", ctx do
    name = unique_name(:deferred_identity)
    original = register_module(ctx, name, load_policy: :deferred)
    assert :ok = ExtSupervisor.start_all(ctx.roots, ctx.registry, ctx.opts)
    authority = instance(ctx, name)

    :ok = ExtRegistry.register_module(ctx.registry, name, RuntimeTwo, load_policy: :deferred)
    {:ok, replacement} = ExtRegistry.get(ctx.registry, name)
    assert :ok = Instance.declare(authority, replacement, ctx.registry, ctx.opts)
    assert {:error, :stale_deferred_declaration} = Instance.start_deferred(authority, original)

    _ = :sys.get_state(authority)

    assert :stopped = Instance.phase(authority)
    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == :empty
  end

  test "stale monitor and acknowledgement messages cannot alter a later runtime", ctx do
    name = unique_name(:stale_messages)
    entry = register_module(ctx, name, [])
    assert {:ok, pid} = start_extension(ctx, name, entry)
    authority = instance(ctx, name)
    authority_pid = instance_pid(ctx, name)

    send(authority_pid, {:DOWN, make_ref(), :process, pid, :kill})
    send(authority_pid, {:extension_finalizer_ack, make_ref(), :editor_effects, {:error, :stale}})
    send(authority_pid, {CodeLease, :drained, {:extension, name}, make_ref()})
    _ = Instance.phase(authority)

    assert {:running, %{pid: ^pid}} = Instance.phase(authority)
    assert {:ok, ^pid} = Instance.start(authority)
  end

  test "lifecycle spans preserve phases and structured failure metadata", ctx do
    telemetry_id = {__MODULE__, unique_name(:lifecycle_spans)}
    recipient = self()

    :telemetry.attach(
      telemetry_id,
      [:minga, :extension, :lifecycle, :stop],
      fn event, measurements, metadata, test_pid ->
        send(test_pid, {:lifecycle_span, event, measurements, metadata})
      end,
      recipient
    )

    on_exit(fn -> :telemetry.detach(telemetry_id) end)
    success_name = unique_name(:span_success)
    success_entry = register_module(ctx, success_name, [], Runtime)
    assert {:ok, _runtime} = start_extension(ctx, success_name, success_entry)
    assert :ok = stop_extension(ctx, success_name, ctx.opts)

    for phase <- [:init, :child_start, :load, :stop, :cleanup] do
      assert_receive {:lifecycle_span, [:minga, :extension, :lifecycle, :stop],
                      %{duration: _duration},
                      %{extension: ^success_name, phase: ^phase, outcome: :ok}}
    end

    failure_name = unique_name(:span_failure)
    failure_entry = register_module(ctx, failure_name, [], ChildStartFailure)
    assert {:error, :child_refused_start} = start_extension(ctx, failure_name, failure_entry)

    assert_receive {:lifecycle_span, [:minga, :extension, :lifecycle, :stop],
                    %{duration: _duration},
                    %{
                      extension: ^failure_name,
                      phase: :child_start,
                      outcome: :error,
                      reason: :child_refused_start
                    }}

    assert_receive {:lifecycle_span, [:minga, :extension, :lifecycle, :stop],
                    %{duration: _duration},
                    %{
                      extension: ^failure_name,
                      phase: :load,
                      outcome: :error,
                      reason: :child_refused_start
                    }}
  end

  test "permanent runtime crashes publish replacement telemetry before the next request", ctx do
    name = unique_name(:permanent_restart)
    telemetry_id = {__MODULE__, name}
    test_pid = self()

    :telemetry.attach(
      telemetry_id,
      [:minga, :extension, :lifecycle, :crash_restart_count],
      fn _event, measurements, metadata, recipient ->
        send(recipient, {:restart_telemetry, measurements, metadata})
      end,
      test_pid
    )

    on_exit(fn -> :telemetry.detach(telemetry_id) end)
    entry = register_module(ctx, name, restart: :permanent)
    assert {:ok, pid} = start_extension(ctx, name, entry)
    assert_receive {:restart_telemetry, %{count: 0}, %{extension: ^name}}
    Process.exit(pid, :kill)

    replacement = await_runtime_replacement(ctx, name, pid)
    assert_receive {:restart_telemetry, %{count: 1}, %{extension: ^name}}

    assert {:ok, ^replacement} = Instance.start(instance(ctx, name))
    assert {:ok, projected} = ExtRegistry.get(ctx.registry, name)
    assert projected.pid == replacement
  end

  test "temporary and transient policies are interpreted only by Instance", ctx do
    temporary = unique_name(:temporary_runtime)
    temporary_entry = register_module(ctx, temporary, restart: :temporary)
    assert {:ok, temporary_pid} = start_extension(ctx, temporary, temporary_entry)
    Process.exit(temporary_pid, :kill)
    assert_eventually_phase(ctx, temporary, :crashed)
    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, temporary)) == :empty

    transient = unique_name(:transient_runtime)
    transient_entry = register_module(ctx, transient, [restart: :transient], RuntimeTwo)
    assert {:ok, transient_pid} = start_extension(ctx, transient, transient_entry)
    assert :ok = Agent.stop(transient_pid, :normal)
    assert_eventually_phase(ctx, transient, :stopped)
    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, transient)) == :empty
  end

  test "transient policy replaces an abnormally exited runtime", ctx do
    name = unique_name(:transient_runtime_crash)
    entry = register_module(ctx, name, [restart: :transient], RuntimeTwo)
    assert {:ok, crashed_pid} = start_extension(ctx, name, entry)
    Process.exit(crashed_pid, :kill)
    replacement = await_runtime_replacement(ctx, name, crashed_pid)
    assert {:ok, ^replacement} = Instance.start(instance(ctx, name))
  end

  test "Instance death cancels blocked start work before a child exists", ctx do
    name = unique_name(:blocked_start_crash)
    entry = register_module(ctx, name, init_gate: {self(), {:ok, %{}}})
    parent = self()

    caller =
      spawn(fn ->
        result = start_extension(ctx, name, entry)
        send(parent, {:blocked_start_caller, result})
      end)

    caller_ref = Process.monitor(caller)
    assert_receive {:init_entered, worker}
    worker_ref = Process.monitor(worker)
    authority = instance_pid(ctx, name)
    Process.exit(authority, :kill)

    assert_receive {:DOWN, ^worker_ref, :process, ^worker, reason}
    assert reason in [:killed, :noproc]
    assert_receive {:blocked_start_caller, {:error, {:authority_unavailable, ^name, _reason}}}
    assert_receive {:DOWN, ^caller_ref, :process, ^caller, :normal}
    assert :ok = stop_extension(ctx, name, ctx.opts)
    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == :empty
  end

  test "Instance and RuntimeSupervisor death after child start clean without duplication", ctx do
    for crash_target <- [:instance, :runtime_supervisor] do
      name = unique_name(:"child_started_crash_#{crash_target}")
      module = if crash_target == :instance, do: Runtime, else: RuntimeTwo
      entry = register_module(ctx, name, [runtime_test_pid: self()], module)
      callback_registry = Process.whereis(ctx.callback_registry)
      :ok = :sys.suspend(callback_registry)
      parent = self()

      _caller =
        spawn(fn ->
          result = start_extension(ctx, name, entry)
          send(parent, {:child_started_caller, crash_target, result})
        end)

      assert_receive {:runtime_child_started, runtime}
      runtime_ref = Process.monitor(runtime)

      target =
        case crash_target do
          :instance -> instance_pid(ctx, name)
          :runtime_supervisor -> runtime_supervisor_pid(ctx, name)
        end

      Process.exit(target, :kill)

      assert_receive {:child_started_caller, ^crash_target,
                      {:error, {:authority_unavailable, ^name, _reason}}}

      assert_receive {:DOWN, ^runtime_ref, :process, ^runtime, _reason}
      refute_receive {:runtime_child_started, _duplicate}, 0

      :ok = :sys.resume(callback_registry)
      assert :ok = stop_extension(ctx, name, ctx.opts)
      assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == :empty

      assert {:ok, replacement} = start_extension(ctx, name, entry)
      assert_receive {:runtime_child_started, ^replacement}
      refute_receive {:runtime_child_started, _duplicate}, 0
      assert :ok = stop_extension(ctx, name, ctx.opts)
    end
  end

  test "child replacement preserves panel publications; disable retires their exact activation",
       ctx do
    {:ok, host} = Publication.host(start_supervised!({Publication, name: nil}))
    name = unique_name(:panel_lifecycle)
    source = {:extension, name}
    entry = register_module(ctx, name, runtime_test_pid: self())
    opts = Keyword.put(ctx.opts, :publication_owner, host)

    assert {:ok, first} = start_extension(ctx, name, entry, opts)
    assert_receive {:runtime_child_started, ^first}

    assert {:ok, :ok} =
             CallbackInvoker.invoke(
               source,
               Runtime,
               :publish_test_panel,
               [name, "Published"],
               :test,
               ctx.code_lease
             )

    assert {_, [slot]} = Publication.visible_panels(host)
    authority = instance(ctx, name)
    assert {:running, %{monitor: ref}} = Instance.phase(authority)

    Process.exit(first, :kill)
    assert_receive {:runtime_child_started, second}
    assert first != second
    assert {:ok, ^second} = Instance.start(authority)

    send(instance_pid(ctx, name), {:DOWN, ref, :process, first, :killed})
    assert {:running, %{pid: ^second}} = Instance.phase(authority)
    assert {_, [^slot]} = Publication.visible_panels(host)

    assert :ok = stop_extension(ctx, name, opts)
    assert {_, []} = Publication.visible_panels(host)
    assert {:ok, third} = start_extension(ctx, name, entry, opts)
    assert_receive {:runtime_child_started, ^third}

    assert {:ok, :ok} =
             CallbackInvoker.invoke(
               source,
               Runtime,
               :publish_test_panel,
               [name, "Replacement"],
               :test,
               ctx.code_lease
             )

    assert :ok = Publication.retire(slot.origin)
    assert {_, [%{value: %{panel: %{title: "Replacement"}}}]} = Publication.visible_panels(host)
    assert :ok = stop_extension(ctx, name, opts)
  end

  test "Instance and RuntimeSupervisor crashes resume a blocked stop without leaks", ctx do
    for crash_target <- [:instance, :runtime_supervisor] do
      name = unique_name(crash_target)
      module = if crash_target == :instance, do: Runtime, else: RuntimeTwo
      entry = register_module(ctx, name, [], module)
      assert {:ok, runtime} = start_extension(ctx, name, entry)
      runtime_ref = Process.monitor(runtime)
      parent = self()

      finalizer = fn _source ->
        send(parent, {:blocked_finalizer, crash_target, self()})
        receive do: (:release -> :ok)
      end

      opts = Keyword.put(ctx.opts, :callbacks, %{editor_effects: finalizer})

      caller =
        spawn(fn ->
          result = stop_extension(ctx, name, opts)
          send(parent, {:blocked_stop_caller, crash_target, result})
        end)

      caller_ref = Process.monitor(caller)
      assert_receive {:blocked_finalizer, ^crash_target, worker}
      worker_ref = Process.monitor(worker)

      target =
        case crash_target do
          :instance -> instance_pid(ctx, name)
          :runtime_supervisor -> runtime_supervisor_pid(ctx, name)
        end

      Process.exit(target, :kill)
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, _worker_reason}

      assert_receive {:blocked_stop_caller, ^crash_target,
                      {:error, {:authority_unavailable, ^name, _reason}}}

      assert_receive {:DOWN, ^caller_ref, :process, ^caller, :normal}
      assert_receive {:DOWN, ^runtime_ref, :process, ^runtime, _reason}
      assert :ok = stop_extension(ctx, name, ctx.opts)
      assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == :empty
    end
  end

  test "runtime DOWN before start completion rolls back queued lifecycle requests", ctx do
    name = unique_name(:runtime_down_during_start)
    source = {:extension, name}
    parent = self()

    cleanup = fn cleanup_source ->
      send(parent, {:runtime_down_start_cleanup, cleanup_source})
      :ok
    end

    entry = register_module(ctx, name, [runtime_test_pid: self()], CrashContributionRuntime)
    callback_registry = Process.whereis(ctx.callback_registry)
    :ok = :sys.suspend(callback_registry)
    opts = Keyword.put(ctx.opts, :callbacks, %{runtime_down_cleanup: cleanup})

    first_start = Task.async(fn -> start_extension(ctx, name, entry, opts) end)
    assert_receive {:runtime_child_started, runtime}
    authority = instance(ctx, name)

    assert {:starting, %{runtime: %{pid: ^runtime}, worker: %Worker{pid: start_worker}}} =
             await_phase(ctx, name, fn
               {:starting, %{runtime: %{pid: ^runtime}, worker: %Worker{}}} = phase -> phase
               _phase -> nil
             end)

    worker_ref = Process.monitor(start_worker)
    second_start = Task.async(fn -> Instance.start(authority) end)
    stop = Task.async(fn -> stop_extension(ctx, name, opts) end)

    assert {:starting, %{waiters: [_, _] = waiters, stop_waiters: [_] = stop_waiters}} =
             await_phase(ctx, name, fn
               {:starting, %{waiters: [_, _], stop_waiters: [_]}} = phase -> phase
               _phase -> nil
             end)

    assert [_, _] = waiters
    assert [_] = stop_waiters

    runtime_ref = Process.monitor(runtime)
    Process.exit(runtime, :kill)
    assert_receive {:DOWN, ^runtime_ref, :process, ^runtime, :killed}

    assert {:stopping, _context} =
             await_phase(ctx, name, fn
               {:stopping, _context} = phase -> phase
               _phase -> nil
             end)

    assert_receive {:DOWN, ^worker_ref, :process, ^start_worker, :killed}
    assert {:stopping, _context} = Instance.phase(authority)
    :ok = :sys.resume(callback_registry)

    assert {:error, :killed} = Task.await(first_start, wait_timeout())
    assert {:error, :killed} = Task.await(second_start, wait_timeout())
    assert :ok = Task.await(stop, wait_timeout())
    assert_receive {:runtime_down_start_cleanup, ^source}
    refute_receive {:runtime_down_start_cleanup, ^source}, 0

    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == :empty
    assert :error = CommandRegistry.lookup(ctx.commands, :crash_contribution_command)

    assert CallbackRegistry.callbacks_for_source(:buffer_saved, source, ctx.callback_registry) ==
             []

    assert {:error, _} =
             CodeLease.activation(source, CrashContributionRuntime, server: ctx.code_lease)

    assert CodeLease.active_leases(source: source, server: ctx.code_lease) == []
    assert {:load_error, %{reason: :killed}} = Instance.phase(authority)

    assert {:ok, %{status: :load_error, pid: nil, last_error: :killed}} =
             ExtRegistry.get(ctx.registry, name)

    retry_opts = Keyword.put(ctx.opts, :callbacks, %{})
    assert {:ok, replacement} = start_extension(ctx, name, entry, retry_opts)
    assert_receive {:runtime_child_started, ^replacement}
    assert {:running, %{pid: ^replacement}} = Instance.phase(authority)
    assert :ok = stop_extension(ctx, name, retry_opts)
  end

  test "transition timeout after child start rolls back the known runtime without duplication",
       ctx do
    name = unique_name(:known_runtime_timeout)
    entry = register_module(ctx, name, [runtime_test_pid: self()], CrashContributionRuntime)
    callback_registry = Process.whereis(ctx.callback_registry)
    :ok = :sys.suspend(callback_registry)

    timeout_ms = 5_000
    opts = Keyword.put(ctx.opts, :transition_timeout_ms, timeout_ms)
    start_task = Task.async(fn -> start_extension(ctx, name, entry, opts) end)
    assert_receive {:runtime_child_started, runtime}
    runtime_ref = Process.monitor(runtime)
    authority = instance_pid(ctx, name)

    worker_id =
      HandledObserver.await(authority, fn
        %{phase: {:starting, %{runtime: %{pid: ^runtime}, worker: %Worker{id: id}}}} -> id
        _state -> nil
      end)

    send(authority, {Worker, :timeout, worker_id, :start})
    _barrier = Call.state(authority)
    :ok = :sys.resume(callback_registry)

    assert {:error, {:transition_timeout, :start, ^timeout_ms}} =
             Task.await(start_task, wait_timeout())

    assert_receive {:DOWN, ^runtime_ref, :process, ^runtime, _reason}
    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == :empty
    assert :error = CommandRegistry.lookup(ctx.commands, :crash_contribution_command)
    assert {:ok, projection} = ExtRegistry.get(ctx.registry, name)
    assert projection.status == :load_error
    assert projection.pid == nil

    assert {:ok, replacement} = start_extension(ctx, name, entry)
    assert_receive {:runtime_child_started, ^replacement}
    assert {:ok, _command} = CommandRegistry.lookup(ctx.commands, :crash_contribution_command)
    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == {:ok, replacement}
    assert :ok = stop_extension(ctx, name, ctx.opts)
  end

  test "a panel-only startup cannot succeed after losing its captured Publication owner", ctx do
    name = unique_name(:panel_publication_owner_lost)
    owner = start_supervised!({Publication, name: nil})
    {:ok, host} = Publication.host(owner)
    attempts = start_supervised!({Agent, fn -> 0 end})

    entry =
      register_module(
        ctx,
        name,
        [attempts: attempts, runtime_test_pid: self(), panel_owner_name: name],
        BlockedThenStarts
      )

    task = Task.async(fn -> start_extension(ctx, name, entry, publication_owner: host) end)
    assert_receive {:blocked_child_start_mfa, child_start}
    assert [%{panel: %{title: "Starting"}}] = PanelOffers.cards(panel_state(ctx, host))
    assert Publication.sidebar_ids(host) == []
    authority = instance_pid(ctx, name)

    trace = :trace.session_create(__MODULE__, self(), [])
    assert 1 = :trace.process(trace, owner, true, [:send])
    assert 1 = :trace.process(trace, authority, true, [:send])
    :ok = :sys.suspend(ctx.registry)

    try do
      send(child_start, :release_first_child_start)

      assert_receive {:trace, publisher, :send, {:"$gen_call", _from, {:get_and_update, _}}, _}
                     when publisher in [owner, authority]

      ref = Process.monitor(owner)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^owner, :killed}
    after
      :sys.resume(ctx.registry)
      :trace.session_destroy(trace)
    end

    assert {:error, _reason} = Task.await(task, wait_timeout())
    assert {:ok, %{pid: nil, status: :load_error}} = ExtRegistry.get(ctx.registry, name)
    assert :inactive == CodeLease.source_status({:extension, name}, server: ctx.code_lease)
  end

  test "a real blocked child start turns its disabled panel command into a fresh offer", ctx do
    name = unique_name(:panel_command_startup)

    endpoint =
      EditorCase.start_editor("Starting", command_registry: ctx.commands, rendering: :disabled)

    host = EditorCase.editor_state(endpoint).extension_surfaces.panel_publication
    attempts = start_supervised!({Agent, fn -> 0 end})

    entry =
      register_module(
        ctx,
        name,
        [attempts: attempts, runtime_test_pid: self(), panel_owner_name: name],
        BlockedThenStarts
      )

    opts = Keyword.put(ctx.opts, :publication_owner, host)
    start = Task.async(fn -> start_extension(ctx, name, entry, opts) end)
    assert_receive {:blocked_child_start_mfa, child_start}

    state = editor_with_action(endpoint, "")
    assert [%{actions: [%{action_id: ""}]} = disabled] = PanelOffers.cards(state)

    send(child_start, :release_first_child_start)
    assert {:ok, _runtime} = Task.await(start, wait_timeout())

    ready = editor_with_action(endpoint, "run")
    assert [%{actions: [%{action_id: "run"}]} = available] = PanelOffers.cards(ready)
    assert available.offer != disabled.offer
    ready = PanelOffers.frame_applied(ready, PanelOffers.frame_binding(ready))
    assert PanelOffers.dispatch(ready, {:simple, disabled.offer, "run", 0}) == ready

    assert ready
           |> PanelOffers.dispatch({:simple, available.offer, "run", 0})
           |> Editing.active_register() == "p"

    assert :ok = stop_extension(ctx, name, opts)
  end

  test "failed start rollback cannot activate a panel published by init", ctx do
    name = unique_name(:failed_start_panel)
    {:ok, host} = Publication.host(start_supervised!({Publication, name: nil}))

    init = fn ->
      :ok =
        Panel.set(name, "status", %{
          title: "Preparing",
          actions: [%{id: "run", label: "Run"}],
          action_handler: {Runtime, :failed_panel_action}
        })

      {:error, :start_failed}
    end

    entry = register_module(ctx, name, init_gate: {self(), init})

    opts =
      ctx.opts
      |> Keyword.put(:publication_owner, host)
      |> Keyword.put(:callbacks, %{editor_effects: fn _ -> {:error, :rollback_failed} end})

    start = Task.async(fn -> start_extension(ctx, name, entry, opts) end)
    assert_receive {:init_entered, worker}
    send(worker, :continue_init)

    assert {:error, {:cleanup_failed, "init failed: :start_failed", _failure}} =
             Task.await(start, wait_timeout())

    assert :preparing = CodeLease.source_status({:extension, name}, server: ctx.code_lease)
    state = panel_state(ctx, host)
    [panel] = PanelOffers.cards(state)
    state = PanelOffers.frame_applied(state, PanelOffers.frame_binding(state))
    assert PanelOffers.dispatch(state, {:simple, panel.offer, "run", 0}) == state
  end

  @spec editor_with_action(map(), String.t()) :: MingaEditor.State.t()
  defp editor_with_action(endpoint, id) do
    HandledObserver.await(endpoint.editor, fn state ->
      case PanelOffers.cards(state) do
        [%{actions: [%{action_id: ^id}]}] -> state
        _ -> nil
      end
    end)
  end

  @spec panel_state(map(), Publication.t()) :: MingaEditor.State.t()
  defp panel_state(ctx, host) do
    state = TestHelpers.base_state(panel_publication: host)

    %{state | interaction: %{state.interaction | command_registry: ctx.commands}}
    |> PanelOffers.capture()
  end

  test "blocked child start MFA replaces the wedged runtime branch within the authority deadline",
       ctx do
    name = unique_name(:blocked_child_start)
    attempts = start_supervised!({Agent, fn -> 0 end})

    entry =
      register_module(
        ctx,
        name,
        [attempts: attempts, runtime_test_pid: self()],
        BlockedThenStarts
      )

    timeout_ms = 5_000

    opts =
      ctx.opts
      |> Keyword.put(:transition_timeout_ms, timeout_ms)
      |> Keyword.put(:runtime_query_timeout_ms, 10)

    start_task = Task.async(fn -> start_extension(ctx, name, entry, opts) end)
    assert_receive {:blocked_child_start_mfa, old_runtime_supervisor}
    old_instance = instance_pid(ctx, name)
    supervisor_ref = Process.monitor(old_runtime_supervisor)

    worker_id =
      HandledObserver.await(old_instance, fn
        %{phase: {:starting, %{worker: %Worker{id: id}}}} -> id
        _state -> nil
      end)

    send(old_instance, {Worker, :timeout, worker_id, :start})
    _barrier = Call.state(old_instance)

    assert {:error, {:transition_timeout, :start, ^timeout_ms}} =
             Task.await(start_task, wait_timeout())

    assert_receive {:DOWN, ^supervisor_ref, :process, ^old_runtime_supervisor, :killed}
    _new_instance = await_new_instance(ctx, name, old_instance)

    # The replacement Instance recovers the failed start through cleanup before it settles.
    assert {:load_error, %{reason: {:transition_timeout, :start, ^timeout_ms}}} =
             await_phase(ctx, name, fn
               {:load_error, _failure} = phase -> phase
               _phase -> nil
             end)

    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == :empty

    assert {:ok, retry_entry} = ExtRegistry.get(ctx.registry, name)
    retry_task = Task.async(fn -> start_extension(ctx, name, retry_entry) end)
    assert_receive {:retry_child_start_mfa, retry_runtime_supervisor}
    assert Agent.get(attempts, & &1) == 2
    refute Task.yield(retry_task, 50)

    send(retry_runtime_supervisor, :release_retry_child_start)
    assert {:ok, runtime} = Task.await(retry_task, wait_timeout())
    assert_receive {:runtime_child_started, ^runtime}
    refute_receive {:retry_child_start_mfa, _duplicate_retry}, 0
    refute_receive {:runtime_child_started, _duplicate_runtime}, 0
    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == {:ok, runtime}
    assert :ok = stop_extension(ctx, name, ctx.opts)
  end

  test "infinite runtime shutdown returns a typed failure and replaces the wedged branch", ctx do
    name = unique_name(:infinite_shutdown)
    attempts = start_supervised!({Agent, fn -> 0 end})

    entry =
      register_module(
        ctx,
        name,
        [attempts: attempts, runtime_test_pid: self()],
        InfiniteShutdownThenStops
      )

    assert {:ok, runtime} = start_extension(ctx, name, entry)
    assert_receive {:runtime_child_started, ^runtime}
    assert_receive {:infinite_shutdown_ready, ^runtime}
    runtime_ref = Process.monitor(runtime)
    old_instance = instance_pid(ctx, name)
    old_runtime_supervisor = runtime_supervisor_pid(ctx, name)
    supervisor_ref = Process.monitor(old_runtime_supervisor)
    timeout_ms = 5_000
    opts = Keyword.put(ctx.opts, :callback_timeout_ms, timeout_ms)

    stop_task = Task.async(fn -> stop_extension(ctx, name, opts) end)
    assert_receive {:infinite_shutdown_ready, ^runtime}

    worker_id =
      HandledObserver.await(old_instance, fn
        %{phase: {:stopping, %{worker: %Worker{id: id, kind: :terminate}}}} -> id
        _state -> nil
      end)

    # Exercise the correlated deadline after termination starts, not a scheduler-dependent wall-clock race.
    send(old_instance, {Worker, :timeout, worker_id, :terminate})

    assert {:error, {:runtime_termination_failed, {:transition_timeout, :terminate, ^timeout_ms}}} =
             Task.await(stop_task, wait_timeout())

    assert_receive {:DOWN, ^runtime_ref, :process, ^runtime, :killed}
    assert_receive {:DOWN, ^supervisor_ref, :process, ^old_runtime_supervisor, :killed}
    _new_instance = await_new_instance(ctx, name, old_instance)

    # The replacement Instance finishes recovering the failed stop before it accepts a start.
    assert {:load_error, _failure} =
             await_phase(ctx, name, fn
               {:load_error, _failure} = phase -> phase
               _phase -> nil
             end)

    assert {:ok, replacement} = start_extension(ctx, name, entry)

    assert_receive {:runtime_child_started, ^replacement}
    refute replacement == runtime
    refute_receive {:runtime_child_started, _duplicate}, 0
    assert :ok = stop_extension(ctx, name, ctx.opts)
  end

  test "bounded finalizer and cleanup workers reply queued callers with typed failures", ctx do
    finalizer_name = unique_name(:finalizer_timeout)
    finalizer_entry = register_module(ctx, finalizer_name, [])
    assert {:ok, runtime} = start_extension(ctx, finalizer_name, finalizer_entry)
    parent = self()

    blocked_finalizer = fn _source ->
      send(parent, {:timeout_worker, :finalizer, self()})
      receive do: (:never -> :ok)
    end

    # Deliver the deadline only after the finalizer starts, as for cleanup below.
    finalizer_timeout_ms = 5_000

    finalizer_opts =
      ctx.opts
      |> Keyword.put(:callback_timeout_ms, finalizer_timeout_ms)
      |> Keyword.put(:callbacks, %{editor_effects: blocked_finalizer})

    finalizer_stop = Task.async(fn -> stop_extension(ctx, finalizer_name, finalizer_opts) end)
    assert_receive {:timeout_worker, :finalizer, finalizer_worker}
    finalizer_ref = Process.monitor(finalizer_worker)
    authority = instance_pid(ctx, finalizer_name)

    assert {:stopping,
            %{
              worker: %Worker{
                id: finalizer_worker_id,
                kind: {:finalizer, :editor_effects},
                pid: ^finalizer_worker
              }
            }} =
             Instance.phase(authority)

    send(authority, {Worker, :timeout, finalizer_worker_id, {:finalizer, :editor_effects}})

    assert {:error,
            {:source_quiesce_failed,
             {:transition_timeout, {:finalizer, :editor_effects}, ^finalizer_timeout_ms}}} =
             Task.await(finalizer_stop, wait_timeout())

    assert_receive {:DOWN, ^finalizer_ref, :process, ^finalizer_worker, :killed}

    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, finalizer_name)) ==
             {:ok, runtime}

    assert :ok = stop_extension(ctx, finalizer_name, Keyword.put(ctx.opts, :callbacks, %{}))

    cleanup_name = unique_name(:cleanup_timeout)
    cleanup_entry = register_module(ctx, cleanup_name, [], RuntimeTwo)
    assert {:ok, _runtime} = start_extension(ctx, cleanup_name, cleanup_entry)

    blocked_cleanup = fn _source ->
      send(parent, {:timeout_worker, :cleanup, self()})
      receive do: (:never -> :ok)
    end

    # The cleanup worker runs shared global cleanup families before reaching this probe.
    # The deadline is delivered explicitly once the probe proves the blocked callback is running.
    cleanup_timeout_ms = 5_000

    cleanup_opts =
      ctx.opts
      |> Keyword.put(:callback_timeout_ms, cleanup_timeout_ms)
      |> Keyword.put(:callbacks, %{blocked_cleanup: blocked_cleanup})

    cleanup_stop = Task.async(fn -> stop_extension(ctx, cleanup_name, cleanup_opts) end)
    assert_receive {:timeout_worker, :cleanup, cleanup_worker}
    cleanup_ref = Process.monitor(cleanup_worker)
    authority = instance_pid(ctx, cleanup_name)

    assert %{
             phase:
               {:stopping,
                %{worker: %Worker{id: cleanup_worker_id, kind: :cleanup, pid: ^cleanup_worker}}}
           } = Call.state(authority)

    send(authority, {Worker, :timeout, cleanup_worker_id, :cleanup})

    assert {:error,
            {:cleanup_failed,
             [
               %{
                 family: :cleanup_worker,
                 reason: {:transition_timeout, :cleanup, ^cleanup_timeout_ms}
               }
             ]}} = Task.await(cleanup_stop, wait_timeout())

    assert_receive {:DOWN, ^cleanup_ref, :process, ^cleanup_worker, :killed}
    assert :ok = stop_extension(ctx, cleanup_name, Keyword.put(ctx.opts, :callbacks, %{}))
  end

  test "declaration removal after child start fails projection and rolls back", ctx do
    name = unique_name(:projection_removal)
    entry = register_module(ctx, name, runtime_test_pid: self())
    callback_registry = Process.whereis(ctx.callback_registry)
    :ok = :sys.suspend(callback_registry)
    start_task = Task.async(fn -> start_extension(ctx, name, entry) end)
    assert_receive {:runtime_child_started, runtime}
    runtime_ref = Process.monitor(runtime)
    :ok = ExtRegistry.unregister(ctx.registry, name)
    :ok = :sys.resume(callback_registry)

    assert {:error, {:extension_not_declared, ^name}} = Task.await(start_task, wait_timeout())
    assert_receive {:DOWN, ^runtime_ref, :process, ^runtime, _reason}
    assert :error = ExtRegistry.get(ctx.registry, name)
    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == :empty
  end

  test "restart policies cover normal shutdown tuple-shutdown and abnormal reasons", ctx do
    telemetry_id = {__MODULE__, unique_name(:restart_matrix)}
    recipient = self()

    :telemetry.attach_many(
      telemetry_id,
      [
        [:minga, :extension, :lifecycle, :crash_restart_count],
        [:minga, :extension, :lifecycle, :stop],
        [:minga, :extension, :lifecycle, :terminal]
      ],
      fn event, measurements, metadata, test_pid ->
        send(test_pid, {:policy_telemetry, event, measurements, metadata})
      end,
      recipient
    )

    on_exit(fn -> :telemetry.detach(telemetry_id) end)

    permanent = unique_name(:permanent_matrix)
    transient = unique_name(:transient_matrix)
    temporary = unique_name(:temporary_matrix)

    permanent_entry = register_module(ctx, permanent, [restart: :permanent], Runtime)
    transient_entry = register_module(ctx, transient, [restart: :transient], RuntimeTwo)
    temporary_entry = register_module(ctx, temporary, [restart: :temporary], RuntimeThree)

    assert_policy_matrix(ctx, permanent, permanent_entry, :permanent)
    assert_policy_matrix(ctx, transient, transient_entry, :transient)
    assert_policy_matrix(ctx, temporary, temporary_entry, :temporary)
  end

  test "an Instance crash adopts only its own local runtime", ctx do
    first = unique_name(:adopt_first)
    second = unique_name(:adopt_second)
    first_entry = register_module(ctx, first, [])
    second_entry = register_module(ctx, second, [], RuntimeTwo)
    assert {:ok, first_runtime} = start_extension(ctx, first, first_entry)
    assert {:ok, second_runtime} = start_extension(ctx, second, second_entry)

    old_instance = instance_pid(ctx, first)
    Process.exit(old_instance, :kill)
    new_instance = await_new_instance(ctx, first, old_instance)

    assert {:ok, ^first_runtime} = Instance.start(new_instance)
    refute first_runtime == second_runtime
    assert {:ok, ^second_runtime} = Instance.start(instance(ctx, second))
  end

  test "RuntimeSupervisor replacement restarts Instance after an empty local supervisor", ctx do
    name = unique_name(:runtime_supervisor_crash)
    entry = register_module(ctx, name, [])
    assert {:ok, runtime} = start_extension(ctx, name, entry)
    old_instance = instance_pid(ctx, name)
    old_runtime_supervisor = runtime_supervisor_pid(ctx, name)

    Process.exit(old_runtime_supervisor, :kill)
    new_instance = await_new_instance(ctx, name, old_instance)

    # The replacement Instance cleans up after the runtime it lost before it accepts a start.
    await_phase(ctx, name, fn
      {:stopping, _context} -> false
      _settled -> true
    end)

    assert {:ok, replacement} = Instance.start(new_instance)

    refute replacement == runtime
    refute runtime_supervisor_pid(ctx, name) == old_runtime_supervisor
  end

  test "live CodeLease owner triggers a bounded retryable drain failure", ctx do
    name = unique_name(:lease_drain_timeout)
    entry = register_module(ctx, name, [])
    assert {:ok, runtime} = start_extension(ctx, name, entry)
    owner = spawn(fn -> receive do: (:done -> :ok) end)
    on_exit(fn -> if Process.alive?(owner), do: Process.exit(owner, :kill) end)

    assert {:ok, lease} =
             CodeLease.admit_callback({:extension, name}, Runtime, :editor_event,
               server: ctx.code_lease,
               owner: owner
             )

    opts = Keyword.put(ctx.opts, :drain_timeout_ms, 25)

    assert {:error, {:code_lease_drain_timeout, 25}} =
             stop_extension(ctx, name, opts)

    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == {:ok, runtime}
    assert CodeLease.source_status({:extension, name}, server: ctx.code_lease) == :active

    assert {:error, {:cleanup_retry_required, {:code_lease_drain_timeout, 25}}} =
             start_extension(ctx, name, entry, opts)

    assert :ok = CodeLease.release(lease)
    send(owner, :done)
    assert :ok = stop_extension(ctx, name, opts)
  end

  test "stop unless busy leaves an extension whose code is in use running and untouched", ctx do
    name = unique_name(:busy_stop)
    source = {:extension, name}
    entry = register_module(ctx, name, [], CrashContributionRuntime)
    assert {:ok, runtime} = start_extension(ctx, name, entry)
    owner = spawn(fn -> receive do: (:done -> :ok) end)
    on_exit(fn -> if Process.alive?(owner), do: Process.exit(owner, :kill) end)

    assert {:ok, lease} =
             CodeLease.lease(source, CrashContributionRuntime, :inference_route,
               server: ctx.code_lease,
               owner: owner
             )

    assert {:error, {:extension_busy, [%{reason: :inference_route, owner: ^owner}]}} =
             Instance.stop_unless_busy(instance(ctx, name), ctx.opts)

    assert {:running, %{pid: ^runtime}} = Instance.phase(instance(ctx, name))
    assert CodeLease.source_status(source, server: ctx.code_lease) == :active
    assert {:ok, _command} = CommandRegistry.lookup(ctx.commands, :crash_contribution_command)

    assert :ok = CodeLease.release(lease)
    assert :ok = Instance.stop_unless_busy(instance(ctx, name), ctx.opts)
    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, name)) == :empty
  end

  test "stop unless busy does not count leases on work the stop itself ends", ctx do
    name = unique_name(:stop_ended_lease)
    entry = register_module(ctx, name, [])
    assert {:ok, _runtime} = start_extension(ctx, name, entry)
    owner = spawn(fn -> receive do: (:done -> :ok) end)
    on_exit(fn -> if Process.alive?(owner), do: Process.exit(owner, :kill) end)
    lease_opts = [server: ctx.code_lease, owner: owner]

    # The stop releases a provider lease by finalizing agent providers, and ends picker work by cancelling the
    # extension's editor effects.
    assert {:ok, provider} = CodeLease.lease({:extension, name}, Runtime, :provider, lease_opts)

    assert {:ok, picker} =
             CodeLease.admit_callback({:extension, name}, Runtime, :picker_callback, lease_opts)

    # The stop goes ahead and waits for the leases. This owner never releases them, and this test has no finalizer
    # that would, so the drain times out.
    opts = Keyword.put(ctx.opts, :drain_timeout_ms, 25)

    assert {:error, {:code_lease_drain_timeout, 25}} =
             Instance.stop_unless_busy(instance(ctx, name), opts)

    assert :ok = CodeLease.release(provider)
    assert :ok = CodeLease.release(picker)
    assert :ok = stop_extension(ctx, name, opts)
  end

  test "stopping all extensions unless busy stops idle ones and reports busy ones", ctx do
    idle = unique_name(:idle_reload)
    busy = unique_name(:busy_reload)
    idle_entry = register_module(ctx, idle, [])
    busy_entry = register_module(ctx, busy, [], RuntimeTwo)
    assert {:ok, _idle_runtime} = start_extension(ctx, idle, idle_entry)
    assert {:ok, busy_runtime} = start_extension(ctx, busy, busy_entry)
    owner = spawn(fn -> receive do: (:done -> :ok) end)
    on_exit(fn -> if Process.alive?(owner), do: Process.exit(owner, :kill) end)

    assert {:ok, lease} =
             CodeLease.lease({:extension, busy}, RuntimeTwo, :hook,
               server: ctx.code_lease,
               owner: owner
             )

    assert {:error, [%{extension: ^busy, reason: {:extension_busy, [%{reason: :hook}]}}]} =
             ExtSupervisor.stop_all_unless_busy(ctx.roots, ctx.registry, ctx.opts)

    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, idle)) == :empty
    assert RuntimeSupervisor.local_child(runtime_supervisor(ctx, busy)) == {:ok, busy_runtime}

    assert :ok = CodeLease.release(lease)
    assert :ok = stop_extension(ctx, busy, ctx.opts)
  end

  test "a running extension registers its commands again after a config reload reset them", ctx do
    name = unique_name(:restore_contributions)
    entry = register_module(ctx, name, [], CrashContributionRuntime)
    assert {:ok, _runtime} = start_extension(ctx, name, entry)

    :ok = CommandRegistry.reset(ctx.commands)
    assert :error = CommandRegistry.lookup(ctx.commands, :crash_contribution_command)

    assert :ok = ExtSupervisor.restore_contributions(ctx.roots, name, ctx.opts)
    assert {:ok, _command} = CommandRegistry.lookup(ctx.commands, :crash_contribution_command)

    assert :ok = stop_extension(ctx, name, ctx.opts)

    assert {:error, {:not_running, :stopped}} =
             ExtSupervisor.restore_contributions(ctx.roots, name, ctx.opts)
  end

  test "terminal crash replies queued stop and start waiters exactly once", ctx do
    name = unique_name(:terminal_queued_waiters)
    parent = self()

    finalizer = fn _source ->
      send(parent, {:terminal_finalizer_blocked, self()})

      receive do
        :release -> {:error, :terminal_editor_failure}
      end
    end

    opts = Keyword.put(ctx.opts, :callbacks, %{editor_effects: finalizer})
    entry = register_module(ctx, name, restart: :temporary)
    assert {:ok, runtime} = start_extension(ctx, name, entry, opts)
    GenServer.stop(runtime, :abnormal)
    assert_receive {:terminal_finalizer_blocked, finalizer_worker}

    start_task = Task.async(fn -> start_extension(ctx, name, entry, opts) end)
    stop_task = Task.async(fn -> stop_extension(ctx, name, opts) end)
    refute Task.yield(start_task, 25)
    refute Task.yield(stop_task, 25)
    send(finalizer_worker, :release)

    expected =
      {:terminal_crash_cleanup_failed,
       [
         quiesce: %{
           family: :editor_effects,
           source: {:extension, name},
           reason: :terminal_editor_failure
         }
       ]}

    assert {:error, ^expected} = Task.await(start_task, wait_timeout())
    assert {:error, ^expected} = Task.await(stop_task, wait_timeout())
    assert {:load_error, %{reason: ^expected}} = Instance.phase(instance(ctx, name))
    refute_receive {:terminal_finalizer_blocked, _duplicate}, 0
  end

  test "non-restarting abnormal crash removes contributions and publishes exact crash", ctx do
    name = unique_name(:terminal_crash_projection)
    entry = register_module(ctx, name, [], CrashContributionRuntime)
    source = {:extension, name}
    assert {:ok, runtime} = start_extension(ctx, name, entry)
    assert {:ok, _command} = CommandRegistry.lookup(ctx.commands, :crash_contribution_command)

    assert CallbackRegistry.callbacks_for_source(:buffer_saved, source, ctx.callback_registry) !=
             []

    GenServer.stop(runtime, :abnormal)

    assert {:crashed, %{reason: :abnormal}} =
             await_phase(ctx, name, fn
               {:crashed, %{reason: :abnormal}} = phase -> phase
               _phase -> nil
             end)

    assert {:ok, projection} = ExtRegistry.get(ctx.registry, name)
    assert projection.status == :crashed
    assert projection.pid == nil
    assert projection.last_error == :abnormal
    assert :error = CommandRegistry.lookup(ctx.commands, :crash_contribution_command)

    assert CallbackRegistry.callbacks_for_source(:buffer_saved, source, ctx.callback_registry) ==
             []

    assert CodeLease.source_status(source, server: ctx.code_lease) == :inactive
  end

  test "CodeLease drain completion is event-driven", ctx do
    source = {:extension, unique_name(:lease_drain)}
    assert :ok = CodeLease.activate_source(source, [Runtime], server: ctx.code_lease)
    owner = spawn(fn -> receive do: (:done -> :ok) end)

    assert {:ok, lease} =
             CodeLease.admit_callback(source, Runtime, :editor_event,
               server: ctx.code_lease,
               owner: owner
             )

    assert {:ok, _token} = CodeLease.quiesce_source(source, server: ctx.code_lease)
    ref = make_ref()
    assert :ok = CodeLease.notify_when_drained(source, self(), ref, server: ctx.code_lease)
    refute_receive {CodeLease, :drained, ^source, ^ref}, 0
    assert :ok = CodeLease.release(lease)
    assert_receive {CodeLease, :drained, ^source, ^ref}
    send(owner, :done)
  end

  @spec assert_policy_matrix(
          map(),
          atom(),
          ExtRegistry.entry(),
          :permanent | :transient | :temporary
        ) :: :ok
  defp assert_policy_matrix(ctx, name, entry, policy) do
    assert {:ok, initial_pid} = start_extension(ctx, name, entry)

    assert_receive {:policy_telemetry, [:minga, :extension, :lifecycle, :crash_restart_count],
                    %{count: 0}, %{extension: ^name}}

    final_pid =
      Enum.reduce([:normal, :shutdown, {:shutdown, :policy}, :abnormal], initial_pid, fn reason,
                                                                                         pid ->
        terminate_with_reason(pid, reason)

        assert_policy_transition(
          ctx,
          name,
          entry,
          reason,
          pid,
          restart_expected?(policy, reason)
        )
      end)

    assert is_pid(final_pid)
    assert :ok = stop_extension(ctx, name, ctx.opts)
    :ok
  end

  @spec assert_policy_transition(
          map(),
          atom(),
          ExtRegistry.entry(),
          term(),
          pid(),
          boolean()
        ) :: pid()
  defp assert_policy_transition(ctx, name, _entry, _reason, pid, true) do
    assert_receive {:policy_telemetry, [:minga, :extension, :lifecycle, :crash_restart_count],
                    %{count: _count}, %{extension: ^name}}

    assert {:ok, replacement} = Instance.start(instance(ctx, name))
    refute replacement == pid
    replacement
  end

  defp assert_policy_transition(ctx, name, entry, reason, _pid, false) do
    assert_receive {:policy_telemetry, [:minga, :extension, :lifecycle, :stop],
                    %{duration: _duration}, %{extension: ^name, phase: :cleanup, outcome: :ok}}

    expected_phase = terminal_policy_phase(reason)

    assert_receive {:policy_telemetry, [:minga, :extension, :lifecycle, :terminal], %{count: 1},
                    %{extension: ^name, phase: ^expected_phase}}

    assert {:ok, replacement} = start_extension(ctx, name, entry)

    assert_receive {:policy_telemetry, [:minga, :extension, :lifecycle, :crash_restart_count],
                    %{count: _count}, %{extension: ^name}}

    replacement
  end

  @spec terminal_policy_phase(term()) :: Minga.Extension.Instance.State.phase()
  defp terminal_policy_phase(:abnormal), do: {:crashed, %{reason: :abnormal}}
  defp terminal_policy_phase(_reason), do: :stopped

  @spec terminate_with_reason(pid(), term()) :: :ok
  defp terminate_with_reason(pid, :normal), do: Agent.stop(pid, :normal)
  defp terminate_with_reason(pid, reason), do: GenServer.stop(pid, reason)

  @spec restart_expected?(:permanent | :transient | :temporary, term()) :: boolean()
  defp restart_expected?(:permanent, _reason), do: true
  defp restart_expected?(:transient, :abnormal), do: true
  defp restart_expected?(_policy, _reason), do: false

  @spec interrupt_start_after_sidebar_wake(map(), (Publication.t(), atom(), pid(), pid() ->
                                                     term())) ::
          {Task.t(), Publication.t(), atom(), pid()}
  defp interrupt_start_after_sidebar_wake(ctx, interrupt) do
    %{task: task, host: host, name: name, authority: authority, runtime: runtime} =
      pause_at_accepted_sidebar(ctx)

    try do
      :erlang.resume_process(host.owner)
      epoch = host.epoch
      assert_receive {:extension_publication_changed, ^epoch}
      assert %{value: %{id: "sdk-sidebar"}} = Publication.sidebar(host, "sdk-sidebar")
      interrupt.(host, name, authority, runtime)
    after
      if Process.alive?(authority), do: :erlang.resume_process(authority)
    end

    {task, host, name, authority}
  end

  @spec pause_at_accepted_sidebar(map()) :: %{
          task: Task.t(),
          host: Publication.t(),
          name: atom(),
          authority: pid(),
          runtime: pid(),
          editor: pid()
        }
  defp pause_at_accepted_sidebar(ctx) do
    owner = start_supervised!({Publication, name: nil})
    {:ok, host} = Publication.host(owner)
    test = self()
    editor = start_supervised!({Task, fn -> observe_startup_editor(test) end})
    assert :ok = Publication.attach(host, editor)

    {name, entry, _dir} = path_sidebar_extension(ctx, pointer_only?: true, pause: :after_action)

    callbacks = %{
      editor_effects: &SourceFinalizer.unregister_source/2,
      editor_extension_unload: &SourceFinalizer.unload_source/2
    }

    task =
      Task.async(fn ->
        start_extension(ctx, name, entry, publication_owner: host, callbacks: callbacks)
      end)

    assert_receive {:sdk_sidebar_setup_paused, worker, ^name}
    authority = instance_pid(ctx, name)

    trace = :trace.session_create(__MODULE__, self(), [])
    assert 1 = :trace.process(trace, owner, true, [:send])
    :ok = :sys.suspend(ctx.registry)

    # Publication is blocked in its Registry call, and Instance is blocked in its Publication call.
    try do
      send(worker, :resume_setup)
      assert_receive {:trace, ^owner, :send, {:"$gen_call", _from, {:get_and_update, _}}, _target}
      assert :erlang.suspend_process(authority)
      assert :erlang.suspend_process(owner)
    after
      :sys.resume(ctx.registry)
      :trace.session_destroy(trace)
    end

    assert {:ok, %{pid: runtime, status: :running}} = ExtRegistry.get(ctx.registry, name)

    %{
      task: task,
      host: host,
      name: name,
      authority: authority,
      runtime: runtime,
      editor: editor
    }
  end

  @spec observe_startup_editor(pid()) :: no_return()
  defp observe_startup_editor(test) do
    receive do
      {:extension_publication_changed, _epoch} = wake ->
        send(test, wake)

      {:startup_observer_barrier, _ref} = barrier ->
        send(test, barrier)

      {:"$gen_cast", {request, _source, _context, {sender, ref}}}
      when request in [:finalize_extension_source_request, :unload_extension_source_request] ->
        send(sender, {:extension_source_finalized, ref, :ok})
    end

    observe_startup_editor(test)
  end

  @spec path_sidebar_extension(map(), keyword()) :: {atom(), ExtRegistry.entry(), String.t()}
  defp path_sidebar_extension(ctx, opts) do
    name = unique_name(:sdk_sidebar_probe)
    dir = Minga.Test.TempDir.create!()
    module = Module.concat(Minga.TestExtensions, Macro.camelize(Atom.to_string(name)))
    pointer_only? = Keyword.get(opts, :pointer_only?, false)
    pause = opts |> Keyword.get(:pause) |> inspect()
    fail_child? = Keyword.get(opts, :fail_child?, false)
    check_owner? = Keyword.get(opts, :check_owner?, false)

    shortcut =
      if id = Keyword.get(opts, :shortcut) do
        """
        keybind {{:sidebar, #{inspect(id)}}, :normal}, "r", :sdk_sidebar_refresh, "Refresh",
          sidebar_action: "refresh", default: true
        """
      end

    if requirement = Keyword.get(opts, :requirement),
      do: write_sidebar_sdk_requirement(dir, requirement)

    File.mkdir!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "lib/extension.ex"), """
    defmodule #{inspect(module)} do
      use Minga.Extension
      alias MingaEditor.Extension.Sidebar

      #{shortcut}
      command :sdk_sidebar_probe, "Sidebar probe", execute: {__MODULE__, :probe}

      @impl true
      def name, do: #{inspect(name)}
      @impl true
      def description, do: "SDK sidebar probe"
      @impl true
      def version, do: "1.0.0"

      @impl true
      def init(config) do
        source = {:extension, name()}
        :ok = Sidebar.register(source, id: "passive", display_name: "Passive")
        pause_setup(#{pause}, :before_action, config)

        if :ok == Sidebar.register(source, attrs(#{pointer_only?})) do
          :ok = Sidebar.publish_snapshot(source, "sdk-sidebar", %{
            controls: [%{action_id: "refresh", label: "Refresh"}]
          })

          if #{pause} == :after_action do
            {:ok, %{visible?: true}} = Sidebar.state(source, "sdk-sidebar")
          end
        end

        if #{check_owner?} do
          update = Sidebar.set_visible(source, "owner-probe", false)
          withdraw = Sidebar.unregister(source, "owner-probe")
          send(Keyword.fetch!(config, :test_pid), {:sdk_sidebar_ownership, update, withdraw})
        end

        pause_setup(#{pause}, :after_action, config)
        {:ok, %{}}
      end

      defp pause_setup(phase, phase, config) do
        send(Keyword.fetch!(config, :test_pid), {:sdk_sidebar_setup_paused, self(), name()})
        receive do: (:resume_setup -> :ok)
      end

      defp pause_setup(_pause, _phase, _config), do: :ok

      @impl true
      def child_spec(config) do
        %{id: __MODULE__, start: {__MODULE__, :start_runtime, [Keyword.fetch!(config, :test_pid), #{fail_child?}]}}
      end

      def start_runtime(test_pid, true) do
        send(test_pid, {:sdk_sidebar_child_entered, self(), name()})
        receive do
          :fail_child -> {:error, :sdk_probe_failed}
          :resume_child -> start_runtime(test_pid, false)
        end
      end

      def start_runtime(test_pid, false) do
        send(test_pid, {:sdk_sidebar_child_started, name()})
        Agent.start_link(fn -> nil end)
      end

      def probe(state), do: state

      def act(state, "refresh", _context) do
        result = Sidebar.register({:extension, name()}, %{attrs(false) | display_name: "Updated"})
        register = if match?({:error, _}, result), do: "p", else: "n"
        MingaEditor.Editing.set_active_register(state, register)
      end

      def act(state, "key", _context), do: MingaEditor.Editing.set_active_register(state, "k")
      def act(state, _action, _context), do: state

      defp attrs(pointer_only?) do
        %{
          id: "sdk-sidebar",
          display_name: "SDK sidebar",
          visible?: true,
          focused?: true,
          pointer_only?: pointer_only?,
          action_handler: {__MODULE__, :act}
        }
      end
    end
    """)

    :ok = ExtRegistry.register(ctx.registry, name, dir, test_pid: self())
    {:ok, entry} = ExtRegistry.get(ctx.registry, name)
    {name, entry, dir}
  end

  @spec write_sidebar_sdk_requirement(String.t(), String.t()) :: :ok
  defp write_sidebar_sdk_requirement(dir, requirement) do
    File.write!(Path.join(dir, "mix.exs"), """
    defmodule SidebarSdkProbe.MixProject do
      use Mix.Project
      def project, do: [app: :sidebar_sdk_probe, version: "1.0.0", deps: [{:minga_sdk, #{inspect(requirement)}}]]
    end
    """)
  end

  @spec register_module(map(), atom(), keyword(), module()) :: ExtRegistry.entry()
  defp register_module(ctx, name, config, module \\ Runtime) do
    :ok = ExtRegistry.register_module(ctx.registry, name, module, config)
    {:ok, entry} = ExtRegistry.get(ctx.registry, name)
    entry
  end

  @spec start_extension(map(), atom(), ExtRegistry.entry(), keyword()) ::
          {:ok, pid()} | {:error, term()}
  defp start_extension(ctx, name, entry, opts \\ []) do
    ExtSupervisor.start_extension(
      ctx.roots,
      ctx.registry,
      name,
      entry,
      Keyword.merge(ctx.opts, opts)
    )
  end

  @spec stop_extension(map(), atom(), keyword()) :: :ok | {:error, term()}
  defp stop_extension(ctx, name, opts) do
    {:ok, entry} = ExtRegistry.get(ctx.registry, name)
    ExtSupervisor.stop_extension(ctx.roots, ctx.registry, name, entry, opts)
  end

  @spec instance_registry(map()) :: atom()
  defp instance_registry(ctx), do: InstanceRegistry.registry_for_root(ctx.roots)

  @spec instance(map(), atom()) :: GenServer.server()
  defp instance(ctx, name) do
    InstanceRegistry.via(instance_registry(ctx), :instance, name)
  end

  @spec instance_pid(map(), atom()) :: pid()
  defp instance_pid(ctx, name) do
    InstanceRegistry.whereis(InstanceRegistry.registry_for_root(ctx.roots), :instance, name)
  end

  @spec runtime_supervisor(map(), atom()) :: GenServer.server()
  defp runtime_supervisor(ctx, name) do
    InstanceRegistry.via(InstanceRegistry.registry_for_root(ctx.roots), :runtime, name)
  end

  @spec runtime_supervisor_pid(map(), atom()) :: pid()
  defp runtime_supervisor_pid(ctx, name) do
    InstanceRegistry.whereis(InstanceRegistry.registry_for_root(ctx.roots), :runtime, name)
  end

  # Waits until the Instance has handled the runtime's replacement and is running it.
  @spec await_runtime_replacement(map(), atom(), pid()) :: pid()
  defp await_runtime_replacement(ctx, name, old_pid) do
    await_phase(ctx, name, fn
      {:running, %{pid: pid}} when pid != old_pid -> pid
      _phase -> nil
    end)
  end

  # Waits until a replacement Instance registers, through the registry's registration notice.
  @spec await_new_instance(map(), atom(), pid()) :: GenServer.server()
  defp await_new_instance(ctx, name, old_pid) do
    registry = instance_registry(ctx)
    watch = InstanceRegistry.watch(registry, :instance, name)

    case instance_pid(ctx, name) do
      pid when is_pid(pid) and pid != old_pid ->
        :ok

      _old_or_none ->
        assert_receive {InstanceRegistry, :registered, :instance, ^name, pid}
                       when pid != old_pid
    end

    :ok = InstanceRegistry.unwatch(registry, watch)
    instance(ctx, name)
  end

  @spec assert_eventually_phase(map(), atom(), atom()) :: :ok
  defp assert_eventually_phase(ctx, name, tag) do
    await_phase(ctx, name, fn
      {^tag, _context} -> true
      ^tag -> true
      _phase -> false
    end)

    :ok
  end

  # Returns `fun`'s first truthy result for the Instance phase, waiting on each handled message.
  @spec await_phase(map(), atom(), (Instance.State.phase() -> result)) :: result
        when result: term()
  defp await_phase(ctx, name, fun) do
    HandledObserver.await(instance(ctx, name), fn %{phase: phase} -> fun.(phase) end)
  end

  @spec unique_name(atom()) :: atom()
  defp unique_name(prefix), do: :"#{prefix}_#{System.unique_integer([:positive])}"

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
