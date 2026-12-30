defmodule Minga.Tool.Installer.Stub do
  @moduledoc """
  Test installer with optional test-owned scripts and call history.

  Create a handle with `new/0` and start the Manager with `installer: {Stub, table}`.
  A `nil` context uses the fixed default results with no gating or history.
  """

  @behaviour Minga.Tool.Installer

  alias Minga.Tool.Recipe

  @typedoc "Unnamed ETS handle owned by the test process."
  @type table :: :ets.tid()

  @typedoc """
  Scripted `latest_version/2` behavior for one recipe.

  `{:gate, test_pid}` blocks the lookup, sends `{:latest_version_blocked, name, worker_pid}`
  to `test_pid`, and returns the result passed to `release_scripted/2`.
  """
  @type latest_version_script :: {:ok, String.t()} | {:error, term()} | :crash | {:gate, pid()}

  @doc "Creates an unnamed table that is discarded when the calling test process exits."
  @spec new() :: table()
  def new do
    :ets.new(__MODULE__, [:public, :ordered_set])
  end

  @doc "Sets the result that `install/4` will return."
  @spec set_install_result(table(), {:ok, String.t()} | {:error, term()}) :: :ok
  def set_install_result(table, result) do
    :ets.insert(table, {:install_result, result})
    :ok
  end

  @doc "Blocks the next install until the calling test releases it."
  @spec block_next_install(table()) :: reference()
  def block_next_install(table) do
    ref = make_ref()
    :ets.insert(table, {:install_gate, self(), ref})
    ref
  end

  @doc "Releases a blocked install task."
  @spec release_install(pid(), reference()) :: :ok
  def release_install(installer_pid, ref) when is_pid(installer_pid) and is_reference(ref) do
    send(installer_pid, {ref, :continue})
    :ok
  end

  @doc "Scripts `latest_version/2` for one recipe name."
  @spec script_latest_version(table(), atom(), latest_version_script()) :: :ok
  def script_latest_version(table, name, script) when is_atom(name) do
    :ets.insert(table, {{:latest_version_script, name}, script})
    :ok
  end

  @doc "Releases a lookup blocked by a `{:gate, pid}` script with the result it should return."
  @spec release_scripted(pid(), {:ok, String.t()} | {:error, term()}) :: :ok
  def release_scripted(worker_pid, result) when is_pid(worker_pid) do
    send(worker_pid, {:scripted_latest_version, result})
    :ok
  end

  @doc "Returns tool names for install attempts, in attempt order."
  @spec installs(table()) :: [atom()]
  def installs(table), do: history(table, :install)

  @doc "Returns tool names for uninstall attempts, in attempt order."
  @spec uninstalls(table()) :: [atom()]
  def uninstalls(table), do: history(table, :uninstall)

  @impl true
  @spec install(Recipe.t(), String.t(), Minga.Tool.Installer.progress_callback(), table() | nil) ::
          {:ok, String.t()} | {:error, term()}
  def install(%Recipe{name: name}, dest_dir, progress, table) do
    record_attempt(table, :install, name)

    # Create the directory structure so Manager can create symlinks.
    File.mkdir_p!(Path.join(dest_dir, "bin"))

    progress.(:installing, "Stub installing #{name}...")

    with :ok <- maybe_gate_install(table, name) do
      progress.(:verifying, "Stub verifying #{name}...")
      get_value(table, :install_result, {:ok, "1.0.0-stub"})
    end
  end

  @impl true
  @spec uninstall(Recipe.t(), String.t(), table() | nil) :: :ok
  def uninstall(%Recipe{name: name}, _dest_dir, table) do
    record_attempt(table, :uninstall, name)
  end

  @impl true
  @spec installed_version(Recipe.t(), String.t(), table() | nil) :: {:ok, String.t()}
  def installed_version(_recipe, _dest_dir, _table), do: {:ok, "1.0.0-stub"}

  @impl true
  @spec latest_version(Recipe.t(), table() | nil) :: {:ok, String.t()} | {:error, term()}
  def latest_version(%Recipe{name: name}, table) do
    script = get_value(table, {:latest_version_script, name}, {:ok, "2.0.0-stub"})
    run_latest_version_script(name, script)
  end

  @spec run_latest_version_script(atom(), latest_version_script()) ::
          {:ok, String.t()} | {:error, term()}
  defp run_latest_version_script(_name, :crash), do: raise("simulated crash in latest_version")

  defp run_latest_version_script(name, {:gate, test_pid}) do
    send(test_pid, {:latest_version_blocked, name, self()})

    receive do
      {:scripted_latest_version, result} -> result
    end
  end

  defp run_latest_version_script(_name, result), do: result

  @spec maybe_gate_install(table() | nil, atom()) :: :ok | {:error, :installer_fixture_owner_down}
  defp maybe_gate_install(nil, _name), do: :ok

  defp maybe_gate_install(table, name) do
    case :ets.take(table, :install_gate) do
      [{:install_gate, test_pid, ref}] ->
        monitor_ref = Process.monitor(test_pid)
        send(test_pid, {:install_blocked, ref, self(), name})

        receive do
          {^ref, :continue} ->
            Process.demonitor(monitor_ref, [:flush])
            :ok

          {:DOWN, ^monitor_ref, :process, ^test_pid, _reason} ->
            {:error, :installer_fixture_owner_down}
        end

      [] ->
        :ok
    end
  end

  @spec record_attempt(table() | nil, :install | :uninstall, atom()) :: :ok
  defp record_attempt(nil, _operation, _name), do: :ok

  defp record_attempt(table, operation, name) do
    seq = System.unique_integer([:monotonic])
    :ets.insert(table, {{operation, seq}, name})
    :ok
  end

  @spec history(table(), :install | :uninstall) :: [atom()]
  defp history(table, operation) do
    :ets.select(table, [{{{operation, :_}, :"$1"}, [], [:"$1"]}])
  end

  @spec get_value(table() | nil, term(), term()) :: term()
  defp get_value(nil, _key, default), do: default
  defp get_value(table, key, default), do: :ets.lookup_element(table, key, 2, default)
end
