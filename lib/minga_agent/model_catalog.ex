defmodule MingaAgent.ModelCatalog do
  @moduledoc """
  Runs the one model catalog load and lets every caller share it.

  `llm_db` loads its packaged catalog lazily, and the first load takes seconds. Concurrent loaders serialize on a `:global` lock whose retry backoff can add seconds to a caller that arrives while another load runs. This owner starts at most one load at a time in a low-priority task and replies to every waiter when it finishes, so a session start that arrives during the launch preload waits only for the remainder of that load.

  `preload/1` starts a load without waiting. `load/2` waits for the current or a new load. Neither ever runs the load in the caller's process.
  """

  use GenServer

  @typedoc "Why a load began; recorded on the `[:minga, :agent, :catalog_load]` span."
  @type trigger :: :preload | :start

  @type result :: {:ok, :ready} | {:error, :model_catalog_unavailable}

  @typedoc "Monotonic store version carrying a fresh non-zero 64-bit random epoch and revision."
  @type version :: {pos_integer(), pos_integer()}

  @typep state :: %{
           table: :ets.table(),
           epoch: pos_integer(),
           rev: pos_integer(),
           events_registry: Minga.Events.registry(),
           task_supervisor: GenServer.server(),
           load: {reference(), [GenServer.from()]} | nil,
           loader: (-> result()),
           loaded?: (-> boolean())
         }

  @doc """
  Starts the catalog load owner.

  Options: `:name`, `:table` (ETS table name, defaults to `:name`), `:events_registry`, `:task_supervisor`, `:loader` (the load function) and `:loaded?` (the readiness probe the owner checks before starting a load).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    opts = Keyword.put_new(opts, :table, name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Returns the current `{epoch, rev}` version in `O(1)` via `:ets.lookup_element/4`, or `nil` when unavailable."
  @spec version(:ets.table()) :: version() | nil
  def version(table \\ __MODULE__) do
    :ets.lookup_element(table, :snapshot, 2, nil)
  rescue
    ArgumentError -> nil
  end

  @doc "Tells whether the catalog is loaded. Reads only the catalog's load epoch."
  @spec loaded?() :: boolean()
  def loaded?, do: LLMDB.epoch() != 0

  @doc "Starts a background load unless the catalog is loaded or already loading."
  @spec preload(GenServer.server()) :: :ok
  def preload(server \\ __MODULE__), do: GenServer.cast(server, :preload)

  @doc "Waits for the catalog, joining a load in progress. Call it off the Editor."
  @spec load(GenServer.server(), timeout()) :: result()
  def load(server \\ __MODULE__, timeout \\ :infinity) do
    GenServer.call(server, :load, timeout)
  catch
    :exit, reason ->
      Minga.Log.warning(:agent, fn ->
        "[Agent] Model catalog owner unavailable: #{inspect(reason)}"
      end)

      {:error, :model_catalog_unavailable}
  end

  @impl GenServer
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    loaded_fn = Keyword.get(opts, :loaded?, &loaded?/0)
    epoch = new_epoch()

    table =
      case Keyword.get(opts, :table, __MODULE__) do
        name when is_atom(name) and not is_nil(name) ->
          :ets.new(name, [:named_table, :set, :protected, read_concurrency: true])

        _unnamed ->
          :ets.new(__MODULE__, [:set, :protected, read_concurrency: true])
      end

    :ets.insert(table, {:snapshot, {epoch, 1}, loaded_fn.()})

    {:ok,
     %{
       table: table,
       epoch: epoch,
       rev: 1,
       events_registry: Keyword.get(opts, :events_registry, Minga.Events.default_registry()),
       task_supervisor: Keyword.get(opts, :task_supervisor, Minga.Eval.TaskSupervisor),
       load: nil,
       loader: Keyword.get(opts, :loader, &load_packaged_catalog/0),
       loaded?: loaded_fn
     }}
  end

  @impl GenServer
  def handle_cast(:preload, %{load: {_ref, _waiters}} = state), do: {:noreply, state}

  def handle_cast(:preload, state) do
    if state.loaded?.(),
      do: {:noreply, state},
      else: {:noreply, begin_load(state, :preload, nil)}
  end

  @impl GenServer
  def handle_call(:load, from, %{load: {_ref, _waiters}} = state),
    do: {:noreply, begin_load(state, :start, from)}

  def handle_call(:load, from, state) do
    if state.loaded?.(),
      do: {:reply, {:ok, :ready}, state},
      else: {:noreply, begin_load(state, :start, from)}
  end

  @impl GenServer
  def handle_info({ref, result}, %{load: {ref, waiters}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(state, waiters, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{load: {ref, waiters}} = state) do
    Minga.Log.error(:agent, fn -> "[Agent] Model catalog load crashed: #{inspect(reason)}" end)
    {:noreply, finish(state, waiters, {:error, :model_catalog_unavailable})}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @spec begin_load(state(), trigger(), GenServer.from() | nil) :: state()
  defp begin_load(%{load: {ref, waiters}} = state, _trigger, from),
    do: %{state | load: {ref, add_waiter(waiters, from)}}

  defp begin_load(%{load: nil} = state, trigger, from) do
    loader = state.loader

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        # Background work: the Editor, renderer and input keep their priority.
        Process.flag(:priority, :low)

        Minga.Telemetry.span([:minga, :agent, :catalog_load], %{trigger: trigger}, fn ->
          run_loader(loader)
        end)
      end)

    %{state | load: {task.ref, add_waiter([], from)}}
  end

  @spec add_waiter([GenServer.from()], GenServer.from() | nil) :: [GenServer.from()]
  defp add_waiter(waiters, nil), do: waiters
  defp add_waiter(waiters, from), do: [from | waiters]

  @spec finish(state(), [GenServer.from()], result()) :: state()
  defp finish(state, waiters, result) do
    ready? = result == {:ok, :ready} or state.loaded?.()
    rev = state.rev + 1
    version = {state.epoch, rev}
    :ets.insert(state.table, {:snapshot, version, ready?})

    Minga.Events.broadcast(
      :model_catalog_changed,
      %Minga.Events.ModelCatalogChangedEvent{version: version, ready?: ready?},
      state.events_registry
    )

    Enum.each(waiters, &GenServer.reply(&1, result))
    %{state | load: nil, rev: rev}
  end

  @spec new_epoch() :: pos_integer()
  defp new_epoch do
    case :crypto.strong_rand_bytes(8) do
      <<0::64>> -> new_epoch()
      <<epoch::64>> -> epoch
    end
  end

  # llm_db raises its load failure on the first query. Callers see only the
  # public error; the cause goes to the log.
  @spec run_loader((-> result())) :: result()
  defp run_loader(loader) do
    loader.()
  rescue
    error in LLMDB.LoadError ->
      Minga.Log.error(:agent, fn ->
        "[Agent] Model catalog load failed: #{Exception.message(error)}"
      end)

      {:error, :model_catalog_unavailable}
  end

  @spec load_packaged_catalog() :: result()
  defp load_packaged_catalog do
    # A provider lookup reads the packaged index but no longer publishes the load epoch.
    case LLMDB.load() do
      {:ok, _snapshot} ->
        MingaAgent.ModelResolver.prepare_catalog()
        {:ok, :ready}

      {:error, reason} ->
        raise LLMDB.LoadError, reason: reason
    end
  end
end
