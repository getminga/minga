defmodule Minga.Extension.CodeLeaseTest do
  # The path-source stop test starts real disposable BEAM OS processes.
  use ExUnit.Case, async: false

  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Extension.ArtifactAdmission
  alias Minga.Extension.CodeLease
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Extension.Supervisor, as: ExtSupervisor
  alias Minga.Keymap.Active, as: KeymapActive
  alias Minga.Test.ExtensionFixture

  @moduletag timeout: 60_000

  setup do
    lease_name = :"ext_code_lease_#{System.unique_integer([:positive])}"
    {:ok, _lease} = CodeLease.start_link(name: lease_name)
    {:ok, code_lease: lease_name}
  end

  test "a deferred callback cannot borrow a lease from a later activation", %{code_lease: server} do
    source = {:extension, :lease_test}
    opts = [server: server]
    :ok = CodeLease.activate_source(source, [__MODULE__], opts)
    {:ok, first} = CodeLease.activation(source, __MODULE__, opts)
    {:ok, token} = CodeLease.quiesce_source(source, opts)
    :ok = CodeLease.abort_unload(token, opts)
    assert {:ok, ^first} = CodeLease.activation(source, __MODULE__, opts)

    {:ok, token} = CodeLease.quiesce_source(source, opts)
    :ok = CodeLease.complete_unload(token, opts)
    :ok = CodeLease.activate_source(source, [__MODULE__], opts)

    assert {:error, {:source_reactivated, ^source}} =
             CodeLease.admit_callback(source, __MODULE__, :test, [activation: first] ++ opts)

    {:ok, current} = CodeLease.activation(source, __MODULE__, opts)

    assert {:ok, lease} =
             CodeLease.admit_callback(source, __MODULE__, :test, [activation: current] ++ opts)

    CodeLease.release(lease)
  end

  test "a completed setup cannot promote a later editorless preparation", %{code_lease: server} do
    source = {:extension, :stale_preparation}
    opts = [server: server]
    assert {:ok, {first, nil}} = CodeLease.prepare_activation(source, [__MODULE__], nil, opts)
    assert {:ok, token} = CodeLease.quiesce_source(source, opts)
    assert :ok = CodeLease.complete_unload(token, opts)

    assert {:ok, {latest, nil}} = CodeLease.prepare_activation(source, [__MODULE__], nil, opts)
    refute latest == first

    assert {:error, {:source_not_preparing, ^source}} =
             CodeLease.arm_startup(source, first, self(), opts)

    {dead, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^dead, :normal}

    assert {:error, :runtime_exited_during_start} =
             CodeLease.arm_startup(source, latest, dead, opts)

    assert :preparing = CodeLease.source_status(source, opts)
    assert {:ok, startup} = CodeLease.arm_startup(source, latest, self(), opts)

    assert {:error, {:source_not_active, ^source}} =
             CodeLease.activation(source, __MODULE__, opts)

    assert CodeLease.accept_startup(startup)
    assert :preparing = CodeLease.source_status(source, opts)

    assert {:error, {:source_not_active, ^source}} =
             CodeLease.lease(source, __MODULE__, :provider, opts)

    assert :ok = CodeLease.open_startup(startup)
    assert :ok = CodeLease.claim_startup(startup, :local)
    assert {:ok, ^latest} = CodeLease.activation(source, __MODULE__, opts)
  end

  test "withdrawal fences a pending start success even after the Editor wake", %{
    code_lease: server
  } do
    source = {:extension, :fenced_startup}
    opts = [server: server]
    assert {:ok, {first, nil}} = CodeLease.prepare_activation(source, [__MODULE__], nil, opts)
    assert {:ok, startup} = CodeLease.arm_startup(source, first, self(), opts)
    assert CodeLease.accept_startup(startup)
    assert :ok = CodeLease.open_startup(startup)
    assert :ok = CodeLease.wake_startup(startup)

    assert {:ok, token} = CodeLease.quiesce_source(source, opts)
    assert {:error, {:source_quiescing, ^source}} = CodeLease.activation(source, __MODULE__, opts)
    assert {:error, :startup_withdrawn} = CodeLease.claim_startup(startup, :publication)

    assert :ok = CodeLease.abort_unload(token, opts)
    assert {:ok, ^first} = CodeLease.activation(source, __MODULE__, opts)
    assert {:error, :startup_withdrawn} = CodeLease.claim_startup(startup, :publication)
    assert {:ok, token} = CodeLease.quiesce_source(source, opts)
    assert :ok = CodeLease.complete_unload(token, opts)

    assert {:ok, {latest, nil}} = CodeLease.prepare_activation(source, [__MODULE__], nil, opts)
    assert {:ok, successor} = CodeLease.arm_startup(source, latest, self(), opts)
    refute CodeLease.accept_startup(startup)
    assert {:error, :startup_withdrawn} = CodeLease.open_startup(startup)
    assert {:error, :startup_withdrawn} = CodeLease.wake_startup(startup)
    assert :preparing = CodeLease.source_status(source, opts)
    assert CodeLease.accept_startup(successor)
    assert :ok = CodeLease.open_startup(successor)
    assert :ok = CodeLease.claim_startup(successor, :local)
  end

  test "withdrawal of an armed reservation rejects a later Registry decision", %{
    code_lease: server
  } do
    source = {:extension, :retired_startup}
    opts = [server: server]

    assert {:ok, {activation, nil}} =
             CodeLease.prepare_activation(source, [__MODULE__], nil, opts)

    assert {:ok, startup} = CodeLease.arm_startup(source, activation, self(), opts)
    assert {:ok, token} = CodeLease.quiesce_source(source, opts)
    refute CodeLease.accept_startup(startup)
    assert :ok = CodeLease.abort_unload(token, opts)

    assert {:error, {:source_not_active, ^source}} =
             CodeLease.activation(source, __MODULE__, opts)

    refute CodeLease.accept_startup(startup)
  end

  test "quiescing unless busy leaves a busy source open and closes an idle one", %{
    code_lease: server
  } do
    source = {:extension, :quiesce_unless_busy}
    opts = [server: server]
    :ok = CodeLease.activate_source(source, [__MODULE__], opts)
    {:ok, stream} = CodeLease.lease(source, __MODULE__, :inference_route, opts)
    {:ok, provider} = CodeLease.lease(source, __MODULE__, :provider, opts)

    assert {:error, {:source_busy, ^source, [%{reason: :inference_route}]}} =
             CodeLease.quiesce_source_unless_busy(source, [:inference_route], opts)

    assert CodeLease.source_status(source, opts) == :active
    assert {:ok, callback} = CodeLease.admit_callback(source, __MODULE__, :command, opts)
    :ok = CodeLease.release(callback)

    # Only a lease of a reason that does not count is left, so the same call now closes admission.
    :ok = CodeLease.release(stream)
    assert {:ok, token} = CodeLease.quiesce_source_unless_busy(source, [:inference_route], opts)
    assert CodeLease.source_status(source, opts) == {:quiescing, token}

    assert {:error, {:source_quiescing, ^source}} =
             CodeLease.admit_callback(source, __MODULE__, :command, opts)

    :ok = CodeLease.release(provider)
    :ok = CodeLease.abort_unload(token, opts)
  end

  test "leases expose callback ownership until explicitly released", ctx do
    module = Minga.TestExtensions.LeasedCallback

    {:ok, lease} =
      CodeLease.lease({:extension, :leased_callback}, module, :tool, server: ctx.code_lease)

    assert [summary] =
             CodeLease.active_leases(module: module, server: ctx.code_lease)

    assert summary.source == {:extension, :leased_callback}
    assert summary.module == module
    assert summary.reason == :tool

    assert :ok = CodeLease.release(lease)
    assert CodeLease.active_leases(module: module, server: ctx.code_lease) == []
  end

  test "owner exit releases leases for provider tool hook mcp and ui action owners", ctx do
    owner =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    module = Minga.TestExtensions.OwnerReleased

    for reason <- [:provider, :tool, :hook, :mcp, :ui_action] do
      assert {:ok, _lease} =
               CodeLease.lease({:extension, :owner_released}, module, reason,
                 owner: owner,
                 server: ctx.code_lease
               )
    end

    assert Enum.count(CodeLease.active_leases(module: module, server: ctx.code_lease)) == 5

    drained = make_ref()
    source = {:extension, :owner_released}
    :ok = CodeLease.notify_when_drained(source, self(), drained, server: ctx.code_lease)
    Process.exit(owner, :kill)
    assert_receive {CodeLease, :drained, ^source, ^drained}
    assert CodeLease.active_leases(module: module, server: ctx.code_lease) == []
  end

  test "registered command callback holds a lease while executing", ctx do
    ext_ctx = start_extension_context()

    module =
      ExtensionFixture.resident!("""
      defmodule Minga.TestExtensions.LeasedCommand do
        use Minga.Extension

        command :leased_command_run, "Run leased command", execute: {__MODULE__, :run}

        @impl true
        def name, do: :leased_command

        @impl true
        def description, do: "Leased command"

        @impl true
        def version, do: "1.0.0"

        @impl true
        def init(_config), do: {:ok, %{}}

        @spec run(map()) :: map()
        def run(%{test_pid: test_pid} = state) do
          send(test_pid, {:callback_entered, self()})

          receive do
            :continue -> state
          end
        end
      end
      """)

    :ok = ExtRegistry.register_module(ext_ctx.registry, :leased_command, module, [])
    {:ok, entry} = ExtRegistry.get(ext_ctx.registry, :leased_command)

    assert {:ok, _pid} =
             ExtSupervisor.start_extension(
               ext_ctx.supervisor,
               ext_ctx.registry,
               :leased_command,
               entry,
               command_registry: ext_ctx.command_registry,
               keymap: ext_ctx.keymap,
               code_lease: ctx.code_lease,
               artifact_admission: ext_ctx.artifact_admission
             )

    {:ok, running_entry} = ExtRegistry.get(ext_ctx.registry, :leased_command)
    {:ok, command} = CommandRegistry.lookup(ext_ctx.command_registry, :leased_command_run)

    state = %{test_pid: self()}
    task = Task.async(fn -> command.execute.(state) end)
    # The invoker admits the callback lease synchronously before it enters the callback.
    assert_receive {:callback_entered, callback_pid}

    assert [_lease] =
             CodeLease.active_leases(module: running_entry.module, server: ctx.code_lease)

    stop_task =
      Task.async(fn ->
        ExtSupervisor.stop_extension(
          ext_ctx.supervisor,
          ext_ctx.registry,
          :leased_command,
          running_entry,
          command_registry: ext_ctx.command_registry,
          keymap: ext_ctx.keymap,
          code_lease: ctx.code_lease,
          artifact_admission: ext_ctx.artifact_admission
        )
      end)

    assert Task.yield(stop_task, 20) == nil
    send(callback_pid, :continue)
    callback_module = running_entry.module

    assert {:extension_callback, {:extension, :leased_command}, ^callback_module, :run,
            {:ok, ^state}} = Task.await(task, wait_timeout())

    assert :ok = Task.await(stop_task, wait_timeout())
    assert Code.ensure_loaded?(running_entry.module)
    {:ok, stopped_entry} = ExtRegistry.get(ext_ctx.registry, :leased_command)
    assert stopped_entry.status == :stopped
    assert stopped_entry.module == running_entry.module
    # The invoker releases its lease synchronously before the callback result returns.
    assert CodeLease.active_leases(module: running_entry.module, server: ctx.code_lease) == []
  end

  test "extension stop retains admitted code while callback module is leased", ctx do
    ext_ctx = start_extension_context()

    {path, cleanup} =
      make_extension("LeasedStop", """
      defmodule Minga.TestExtensions.LeasedStop do
        use Minga.Extension

        @impl true
        def name, do: :leased_stop

        @impl true
        def description, do: "Leased stop"

        @impl true
        def version, do: "1.0.0"

        @impl true
        def init(_config), do: {:ok, %{}}
      end
      """)

    on_exit(fn ->
      cleanup.()
      :code.purge(Minga.TestExtensions.LeasedStop)
      :code.delete(Minga.TestExtensions.LeasedStop)
    end)

    :ok = ExtRegistry.register(ext_ctx.registry, :leased_stop, path, [])
    {:ok, entry} = ExtRegistry.get(ext_ctx.registry, :leased_stop)

    assert {:ok, _pid} =
             ExtSupervisor.start_extension(
               ext_ctx.supervisor,
               ext_ctx.registry,
               :leased_stop,
               entry,
               command_registry: ext_ctx.command_registry,
               keymap: ext_ctx.keymap,
               code_lease: ctx.code_lease,
               artifact_admission: ext_ctx.artifact_admission
             )

    {:ok, running_entry} = ExtRegistry.get(ext_ctx.registry, :leased_stop)

    assert {:ok, lease} =
             CodeLease.lease({:extension, :leased_stop}, running_entry.module, :tool,
               server: ctx.code_lease
             )

    stop_task =
      Task.async(fn ->
        ExtSupervisor.stop_extension(
          ext_ctx.supervisor,
          ext_ctx.registry,
          :leased_stop,
          running_entry,
          command_registry: ext_ctx.command_registry,
          keymap: ext_ctx.keymap,
          code_lease: ctx.code_lease,
          artifact_admission: ext_ctx.artifact_admission
        )
      end)

    assert Task.yield(stop_task, 20) == nil
    assert Code.ensure_loaded?(running_entry.module)

    assert [_summary] =
             CodeLease.active_leases(module: running_entry.module, server: ctx.code_lease)

    assert :ok = CodeLease.release(lease)
    assert :ok = Task.await(stop_task, wait_timeout())

    {:ok, stopped} = ExtRegistry.get(ext_ctx.registry, :leased_stop)
    assert stopped.status == :stopped
    assert stopped.module == running_entry.module
    assert Code.ensure_loaded?(running_entry.module)
  end

  @spec start_extension_context() :: map()
  defp start_extension_context do
    reg_name = :"ext_code_lease_reg_#{System.unique_integer([:positive])}"
    sup_name = :"ext_code_lease_sup_#{System.unique_integer([:positive])}"
    cmd_reg_name = :"ext_code_lease_cmd_#{System.unique_integer([:positive])}"
    keymap_name = :"ext_code_lease_keymap_#{System.unique_integer([:positive])}"

    {:ok, _registry} = ExtRegistry.start_link(name: reg_name)
    {:ok, _supervisor} = ExtSupervisor.start_link(name: sup_name)
    {:ok, _command_registry} = CommandRegistry.start_link(name: cmd_reg_name)
    {:ok, _keymap} = KeymapActive.start_link(name: keymap_name)
    {:ok, artifact_admission} = ArtifactAdmission.start_link(name: nil)

    %{
      registry: reg_name,
      supervisor: sup_name,
      command_registry: cmd_reg_name,
      keymap: keymap_name,
      artifact_admission: artifact_admission
    }
  end

  @spec make_extension(String.t(), String.t()) :: {String.t(), (-> :ok)}
  defp make_extension(dir_name, source) do
    dir =
      Path.join(System.tmp_dir!(), "minga_ext_#{dir_name}_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "extension.ex"), source)
    {dir, fn -> File.rm_rf!(dir) end}
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
