defmodule Minga.Remote.Maintenance do
  @moduledoc """
  Periodic disk-retention maintenance for long-lived headless Minga daemons.

  While running in `--headless` mode, periodically prunes expired session transcripts (and their retained artifact records) while skipping live sessions, and prunes old side-by-side release directories under `~/.local/share/minga/server/` to keep only `current` plus one previous version.
  """

  use GenServer

  alias Minga.Config
  alias Minga.Remote.ServerReleases
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionStore

  @default_interval_ms 6 * 3_600_000

  @type state :: %{
          enabled?: boolean(),
          interval_ms: pos_integer(),
          server_dir: String.t(),
          session_store_dir: String.t() | nil,
          artifact_runtime: MingaAgent.ArtifactStores.Runtime.t() | nil,
          retention_days_fun: (-> pos_integer()),
          current_version: String.t(),
          active_session_ids_fun: (-> [String.t()]),
          timer_ref: reference() | nil,
          in_flight_ref: reference() | nil,
          idle_waiters: [GenServer.from()]
        }

  @doc "Starts the headless maintenance GenServer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    case Keyword.fetch(opts, :name) do
      {:ok, nil} -> GenServer.start_link(__MODULE__, opts, [])
      {:ok, name} -> GenServer.start_link(__MODULE__, opts, name: name)
      :error -> GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    end
  end

  @doc "Triggers an immediate asynchronous maintenance sweep on `server`."
  @spec sweep_now(GenServer.server()) :: :ok
  def sweep_now(server \\ __MODULE__) do
    GenServer.cast(server, :sweep_now)
  end

  @doc "Returns once no sweep is running on `server`, immediately if it is already idle."
  @spec await_idle(GenServer.server(), timeout()) :: :ok
  def await_idle(server \\ __MODULE__, timeout \\ :infinity) do
    GenServer.call(server, :await_idle, timeout)
  end

  @impl GenServer
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    enabled? = Keyword.get_lazy(opts, :enabled?, fn -> Minga.CLI.startup_flags().headless end)
    interval_ms = Keyword.get(opts, :interval_ms, @default_interval_ms)

    state = %{
      enabled?: enabled?,
      interval_ms: interval_ms,
      server_dir: Keyword.get_lazy(opts, :server_dir, &ServerReleases.default_server_dir/0),
      session_store_dir: Keyword.get(opts, :session_store_dir),
      artifact_runtime: Keyword.get(opts, :artifact_runtime),
      retention_days_fun:
        Keyword.get(opts, :retention_days_fun, fn -> Config.get(:agent_session_retention_days) end),
      current_version: Keyword.get(opts, :current_version, Minga.version()),
      active_session_ids_fun: Keyword.get(opts, :active_session_ids_fun, &active_session_ids/0),
      timer_ref: nil,
      in_flight_ref: nil,
      idle_waiters: []
    }

    state =
      if enabled? do
        if Keyword.get(opts, :run_on_init, false), do: send(self(), :sweep)
        schedule_next_sweep(state)
      else
        state
      end

    {:ok, state}
  end

  @impl GenServer
  def handle_call(:await_idle, _from, %{in_flight_ref: nil} = state), do: {:reply, :ok, state}

  def handle_call(:await_idle, from, state) do
    {:noreply, %{state | idle_waiters: [from | state.idle_waiters]}}
  end

  @impl GenServer
  def handle_cast(:sweep_now, state) do
    {:noreply, start_sweep(state)}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    state = %{state | timer_ref: nil}
    state = start_sweep(state)
    {:noreply, schedule_next_sweep(state)}
  end

  def handle_info({ref, result}, %{in_flight_ref: ref} = state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    log_sweep_result(result)
    {:noreply, finish_sweep(state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{in_flight_ref: ref} = state)
      when is_reference(ref) do
    if reason != :normal do
      Minga.Log.warning(
        :agent,
        "[RemoteMaintenance] sweep exited unexpectedly: #{inspect(reason)}"
      )
    end

    {:noreply, finish_sweep(state)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @spec schedule_next_sweep(state()) :: state()
  defp schedule_next_sweep(%{enabled?: true, timer_ref: nil, interval_ms: interval_ms} = state) do
    %{state | timer_ref: Process.send_after(self(), :sweep, interval_ms)}
  end

  defp schedule_next_sweep(state), do: state

  @spec finish_sweep(state()) :: state()
  defp finish_sweep(state) do
    Enum.each(state.idle_waiters, &GenServer.reply(&1, :ok))
    %{state | in_flight_ref: nil, idle_waiters: []}
  end

  @spec start_sweep(state()) :: state()
  defp start_sweep(%{in_flight_ref: ref} = state) when is_reference(ref), do: state

  defp start_sweep(state) do
    task =
      Task.async(fn ->
        run_sweep(
          state.retention_days_fun,
          state.session_store_dir,
          state.artifact_runtime,
          state.server_dir,
          state.current_version,
          state.active_session_ids_fun
        )
      end)

    %{state | in_flight_ref: task.ref}
  end

  @spec run_sweep(
          (-> pos_integer()),
          String.t() | nil,
          MingaAgent.ArtifactStores.Runtime.t() | nil,
          String.t(),
          String.t(),
          (-> [String.t()])
        ) :: %{pruned_sessions: non_neg_integer(), pruned_releases: [String.t()]}
  defp run_sweep(
         retention_days_fun,
         session_store_dir,
         artifact_runtime,
         server_dir,
         current_version,
         active_session_ids_fun
       ) do
    retention_days = retention_days_fun.()
    skip_ids = active_session_ids_fun.()

    prune_opts =
      [skip_ids: skip_ids]
      |> maybe_put(:artifact_runtime, artifact_runtime)

    pruned_sessions = SessionStore.prune(retention_days, session_store_dir, prune_opts)

    pruned_releases =
      case ServerReleases.prune(server_dir, keep_versions: [current_version]) do
        {:ok, removed} -> removed
        {:error, _reason} -> []
      end

    %{pruned_sessions: pruned_sessions, pruned_releases: pruned_releases}
  end

  @spec active_session_ids() :: [String.t()]
  defp active_session_ids do
    if Process.whereis(SessionManager) do
      SessionManager.list_sessions() |> Enum.map(& &1.id)
    else
      []
    end
  catch
    :exit, _reason -> []
  end

  @spec maybe_put(keyword(), atom(), term()) :: keyword()
  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  @spec log_sweep_result(%{pruned_sessions: non_neg_integer(), pruned_releases: [String.t()]}) ::
          :ok
  defp log_sweep_result(%{pruned_sessions: sessions, pruned_releases: releases}) do
    if sessions > 0 do
      Minga.Log.info(:agent, "[RemoteMaintenance] pruned #{sessions} expired session(s)")
    end

    if releases != [] do
      Minga.Log.info(
        :agent,
        "[RemoteMaintenance] pruned old server release directories: #{Enum.join(releases, ", ")}"
      )
    end

    :ok
  end
end
