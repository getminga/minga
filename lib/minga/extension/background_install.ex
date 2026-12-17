defmodule Minga.Extension.BackgroundInstall do
  @moduledoc """
  Installs the extensions that were not installed when Minga started, after the editor opens, and starts each one as it finishes.

  Startup leaves those extensions declared but not started (`Minga.Config.Loader.pending_installs/1`), so the first frame never waits on a download or a compile. This process then installs them one batch at a time: every Hex extension goes in one batch, because Mix builds the whole Hex list as one unit and the next start looks for that build, and each Git extension is its own batch. A Hex install never runs `Mix.install/2` in this VM, which would change the working directory and the Mix state of the editor while you work; it runs in a disposable OS process (`isolated: true`, see `Minga.Extension.Hex`). When an install finishes, the extension starts through `Minga.Extension.Supervisor.activate/4`, which adds its commands, keys and panels with no restart. Activation waits for a config reload in progress, and a reload leaves alone the extensions this process is still installing (`installing/1`), so the two never start the same extension.

  It owns each install's `Minga.Extension.InstallJob` and the installer's output, and publishes every change as `:extension_install_changed` (`Minga.Extension.InstallChangedEvent`), so the modeline and the extensions list update by identity instead of asking. It also publishes where every install stands when it starts, so after a restart of this process the editor drops installs the old process was running. A finished install adds one line to `*Messages*`; a failed one is presented by the editor, which also records it there. `retry/2` runs a failed extension's install again, and `output_buffer/2` opens a read-only buffer, `*install <name>*`, that shows the installer's output and follows it while it runs.

  The work runs in a supervised task, so a slow network never blocks this process and its callers.
  """

  use GenServer

  alias Minga.Extension.Entry
  alias Minga.Extension.Git
  alias Minga.Extension.Hex
  alias Minga.Extension.HexIsolatedInstall
  alias Minga.Extension.InstallChangedEvent
  alias Minga.Extension.InstallJob
  alias Minga.Extension.InstallProgress
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Extension.Supervisor, as: ExtSupervisor
  alias Minga.Log

  @typedoc "One install run: every Hex extension together, or one Git extension."
  @type batch :: {:hex, [atom()]} | {:git, atom()}

  @typedoc "What a running batch reports back."
  @type report ::
          {:stage, [atom()], :resolving | :downloading | :compiling}
          | {:output, [atom()], String.t()}
          | {:done, atom(), :ok | {:error, term()}}

  @typedoc "Runs one batch, calling `report` as it goes. Replaceable in tests."
  @type runner :: (batch(), (report() -> :ok) -> term())

  @typedoc """
  What the default runner works with: the extension registry and lifecycle supervisor, and in tests `:hex_opts` for `Minga.Extension.Hex.install_all/2` (such as `:installer`) and `:ensure_cloned` in place of `Minga.Extension.Git.ensure_cloned/2`.
  """
  @type run_context :: %{
          required(:registry) => term(),
          required(:supervisor) => term(),
          optional(:hex_opts) => keyword(),
          optional(:ensure_cloned) => (atom(), map() -> {:ok, String.t()} | {:error, term()})
        }

  # The output kept per extension; the oldest text goes first when an install prints more.
  @max_output_bytes 512 * 1024

  # Lines the installers wrap a failure in, which say nothing about why it failed.
  @wrapper_lines ["Hex extension install failed.", "Installer output:"]

  @typep running :: %{
           ref: reference(),
           batch: batch(),
           apps: %{atom() => atom()},
           partial: String.t()
         }

  @typep state :: %{
           jobs: %{atom() => InstallJob.t()},
           order: [atom()],
           queue: :queue.queue(batch()),
           running: running() | nil,
           output: %{atom() => String.t()},
           buffers: %{atom() => {pid(), reference()}},
           registry: GenServer.server(),
           tasks: GenServer.server(),
           runner: runner(),
           events_registry: Minga.Events.registry(),
           clock: (-> integer())
         }

  # ── Client API ──────────────────────────────────────────────────────────────

  @doc """
  Starts the background installer.

  Options: `:name`; `:pending`, the extensions to install (default: the config loader's `pending_installs/1`); `:registry` and `:supervisor`, the extension registry and lifecycle supervisor; `:tasks`, the `Task.Supervisor` the work runs under; `:runner`, which replaces the install itself in tests; `:events_registry`; and `:clock`, a monotonic millisecond clock.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Every install this process knows, in config order."
  @spec jobs(GenServer.server()) :: [InstallJob.t()]
  def jobs(server \\ __MODULE__), do: GenServer.call(server, :jobs)

  @doc """
  Runs one failed extension's install again.

  A Git extension clones again. A Hex extension installs the whole Hex list again, so the build is the one the next start looks for, and then only the retried extension starts; the ones already running are left as they are. Retries of several Hex extensions that are still waiting share one install.
  """
  @spec retry(GenServer.server(), atom()) :: :ok | {:error, :not_failed}
  def retry(server \\ __MODULE__, name) when is_atom(name),
    do: GenServer.call(server, {:retry, name})

  @doc """
  Returns the read-only buffer `*install <name>*` with the installer's output for `name`, creating it on first use. It follows the install while it runs.
  """
  @spec output_buffer(GenServer.server(), atom()) :: {:ok, pid()} | {:error, :unknown}
  def output_buffer(server \\ __MODULE__, name) when is_atom(name),
    do: GenServer.call(server, {:output_buffer, name})

  @doc "The extensions whose install has not finished yet: waiting, or running. A config reload leaves them to this process."
  @spec installing(GenServer.server()) :: [atom()]
  def installing(server \\ __MODULE__), do: GenServer.call(server, :installing)

  @doc "The name of the buffer that shows `name`'s install output."
  @spec buffer_name(atom()) :: String.t()
  def buffer_name(name) when is_atom(name), do: "*install #{name}*"

  @doc """
  The one line a failure card shows for `reason`: the installer's own words, without the output that follows them.
  """
  @spec reason_line(InstallJob.t()) :: String.t()
  def reason_line(%InstallJob{reason: nil}), do: "The install failed."

  def reason_line(%InstallJob{source: source, reason: reason}) do
    if source == :hex and reason =~ ~r/failed_connect|nxdomain|econnrefused/ do
      "repo.hex.pm did not answer."
    else
      reason
      |> String.split("\n", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, @wrapper_lines)))
      |> List.first("The install failed.")
      |> String.replace_prefix("Mix.install failed: ", "")
    end
  end

  # ── Server ──────────────────────────────────────────────────────────────────

  @impl true
  @spec init(keyword()) :: {:ok, state(), {:continue, {:install, [atom()] | :from_loader}}}
  def init(opts) do
    state = %{
      jobs: %{},
      order: [],
      queue: :queue.new(),
      running: nil,
      output: %{},
      buffers: %{},
      registry: Keyword.get(opts, :registry, ExtRegistry),
      tasks: Keyword.get(opts, :tasks, Minga.Extension.BackgroundInstall.Tasks),
      runner: Keyword.get(opts, :runner, &run_batch/3),
      events_registry: Keyword.get(opts, :events_registry, Minga.Events.default_registry()),
      clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end)
    }

    supervisor = Keyword.get(opts, :supervisor, ExtSupervisor)
    state = Map.put(state, :runner, bind_runner(state.runner, state.registry, supervisor))
    {:ok, state, {:continue, {:install, Keyword.get(opts, :pending, :from_loader)}}}
  end

  @impl true
  def handle_continue({:install, :from_loader}, state),
    do: handle_continue({:install, loader_pending()}, state)

  def handle_continue({:install, names}, state) do
    entries = ExtRegistry.in_config_order(state.registry)

    pending =
      for {name, entry} <- entries,
          name in names,
          source = install_source(entry),
          source != nil,
          entry.status != :running,
          do: {name, source}

    state = add_jobs(state, pending)
    {:noreply, state |> publish_all() |> run_next()}
  end

  @impl true
  def handle_call(:jobs, _from, state), do: {:reply, ordered_jobs(state), state}

  def handle_call(:installing, _from, state) do
    {:reply, for(job <- ordered_jobs(state), InstallJob.active?(job), do: job.name), state}
  end

  def handle_call({:retry, name}, _from, state) do
    case Map.fetch(state.jobs, name) do
      {:ok, %InstallJob{stage: :failed} = job} ->
        job = InstallJob.retry(job)

        state =
          state
          |> put_job(job)
          |> clear_output(name)
          |> enqueue(batch_for(job))
          |> publish(job)
          |> run_next()

        {:reply, :ok, state}

      _other ->
        {:reply, {:error, :not_failed}, state}
    end
  end

  def handle_call({:output_buffer, name}, _from, state) do
    case Map.fetch(state.jobs, name) do
      {:ok, _job} ->
        {pid, state} = ensure_buffer(state, name)
        {:reply, {:ok, pid}, state}

      :error ->
        {:reply, {:error, :unknown}, state}
    end
  end

  @impl true
  def handle_info({:install_report, ref, report}, %{running: %{ref: ref}} = state),
    do: {:noreply, apply_report(state, report)}

  def handle_info({:install_report, _stale_ref, _report}, state), do: {:noreply, state}

  def handle_info({ref, _result}, %{running: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, state |> finish_batch(:normal) |> run_next()}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{running: %{ref: ref}} = state),
    do: {:noreply, state |> finish_batch(reason) |> run_next()}

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    buffers =
      state.buffers
      |> Enum.reject(fn {_name, {_pid, buffer_monitor}} -> buffer_monitor == monitor end)
      |> Map.new()

    {:noreply, %{state | buffers: buffers}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # ── Jobs ────────────────────────────────────────────────────────────────────

  @spec loader_pending() :: [atom()]
  defp loader_pending do
    Minga.Config.Loader.pending_installs()
  catch
    :exit, _reason -> []
  end

  @spec install_source(Entry.t()) :: InstallJob.source() | nil
  defp install_source(%Entry{source: {:hex, _opts}}), do: :hex
  defp install_source(%Entry{source: {:git, _opts}}), do: :git
  defp install_source(%Entry{}), do: nil

  @spec add_jobs(state(), [{atom(), InstallJob.source()}]) :: state()
  defp add_jobs(state, []), do: state

  defp add_jobs(state, pending) do
    hex = for {name, :hex} <- pending, do: name
    git = for {name, :git} <- pending, do: name
    batches = if(hex == [], do: [], else: [{:hex, hex}]) ++ Enum.map(git, &{:git, &1})

    state =
      Enum.reduce(pending, state, fn {name, source}, acc ->
        put_job(acc, InstallJob.new(name, source))
      end)

    state = %{state | order: state.order ++ Enum.map(pending, &elem(&1, 0))}

    state = Enum.reduce(batches, state, &enqueue(&2, &1))
    Enum.reduce(pending, state, fn {name, _source}, acc -> publish(acc, acc.jobs[name]) end)
  end

  @spec batch_for(InstallJob.t()) :: batch()
  defp batch_for(%InstallJob{source: :hex, name: name}), do: {:hex, [name]}
  defp batch_for(%InstallJob{source: :git, name: name}), do: {:git, name}

  @spec batch_names(batch()) :: [atom()]
  defp batch_names({:hex, names}), do: names
  defp batch_names({:git, name}), do: [name]

  # A Hex retry joins a Hex batch that is still waiting, since each Hex batch installs the whole Hex list anyway.
  @spec enqueue(state(), batch()) :: state()
  defp enqueue(state, {:hex, names} = batch) do
    queued = :queue.to_list(state.queue)

    case Enum.find_index(queued, &match?({:hex, _names}, &1)) do
      nil ->
        %{state | queue: :queue.in(batch, state.queue)}

      index ->
        merged = List.update_at(queued, index, fn {:hex, waiting} -> {:hex, waiting ++ names} end)
        %{state | queue: :queue.from_list(merged)}
    end
  end

  defp enqueue(state, batch), do: %{state | queue: :queue.in(batch, state.queue)}

  @spec put_job(state(), InstallJob.t()) :: state()
  defp put_job(state, %InstallJob{name: name} = job), do: put_in(state.jobs[name], job)

  @spec ordered_jobs(state()) :: [InstallJob.t()]
  defp ordered_jobs(state), do: Enum.map(state.order, &Map.fetch!(state.jobs, &1))

  @spec publish(state(), InstallJob.t()) :: state()
  defp publish(state, %InstallJob{} = job) do
    event = InstallChangedEvent.new(job, ordered_jobs(state))
    Minga.Events.broadcast(:extension_install_changed, event, state.events_registry)
    state
  end

  # Where every install stands, with no single install that moved: the first word of a process that may have replaced
  # one that crashed, whose last word the editor still shows.
  @spec publish_all(state()) :: state()
  defp publish_all(state) do
    event = InstallChangedEvent.snapshot(ordered_jobs(state))
    Minga.Events.broadcast(:extension_install_changed, event, state.events_registry)
    state
  end

  @spec update_job(state(), atom(), (InstallJob.t() -> InstallJob.t())) :: state()
  defp update_job(state, name, fun) do
    case Map.fetch(state.jobs, name) do
      {:ok, job} ->
        case fun.(job) do
          ^job -> state
          changed -> state |> put_job(changed) |> publish(changed)
        end

      :error ->
        state
    end
  end

  # ── Running batches ─────────────────────────────────────────────────────────

  @spec run_next(state()) :: state()
  defp run_next(%{running: nil} = state) do
    case :queue.out(state.queue) do
      {{:value, batch}, queue} -> start_batch(%{state | queue: queue}, batch)
      {:empty, _queue} -> state
    end
  end

  defp run_next(state), do: state

  @spec start_batch(state(), batch()) :: state()
  defp start_batch(state, batch) do
    server = self()
    runner = state.runner
    holder = make_ref()

    task =
      Task.Supervisor.async_nolink(state.tasks, fn ->
        ref =
          receive do
            {^holder, ref} -> ref
          end

        runner.(batch, fn report ->
          send(server, {:install_report, ref, report})
          :ok
        end)
      end)

    send(task.pid, {holder, task.ref})
    now = state.clock.()

    state = %{
      state
      | running: %{ref: task.ref, batch: batch, apps: apps(state, batch), partial: ""}
    }

    Enum.reduce(batch_names(batch), state, fn name, acc ->
      Map.update!(acc, :jobs, &Map.update!(&1, name, fn job -> InstallJob.start(job, now) end))
    end)
  end

  @spec apps(state(), batch()) :: %{atom() => atom()}
  defp apps(state, {:hex, names}) do
    for name <- names,
        {:ok, %Entry{source: {:hex, %{app: app}}}} <- [ExtRegistry.get(state.registry, name)],
        into: %{},
        do: {app, name}
  end

  defp apps(_state, {:git, _name}), do: %{}

  @spec apply_report(state(), report()) :: state()
  defp apply_report(state, {:stage, names, stage}) do
    Enum.reduce(names, state, &update_job(&2, &1, fn job -> InstallJob.advance(job, stage) end))
  end

  defp apply_report(state, {:output, names, chunk}) do
    state = Enum.reduce(names, state, &append_output(&2, &1, chunk))
    read_progress(state, chunk)
  end

  defp apply_report(state, {:done, name, result}), do: finish_job(state, name, result)

  # Mix prints a line at each step; complete lines move the batch's installs forward.
  @spec read_progress(state(), String.t()) :: state()
  defp read_progress(%{running: %{batch: {:hex, names}} = running} = state, chunk) do
    {lines, partial} = InstallProgress.lines(running.partial <> chunk)
    state = %{state | running: %{running | partial: partial}}
    apps = Map.keys(running.apps)

    Enum.reduce(lines, state, fn line, acc ->
      case InstallProgress.step(line, apps) do
        {:all, stage} -> apply_report(acc, {:stage, names, stage})
        {:app, app, stage} -> apply_report(acc, {:stage, [Map.fetch!(running.apps, app)], stage})
        nil -> acc
      end
    end)
  end

  defp read_progress(state, _chunk), do: state

  @spec finish_job(state(), atom(), :ok | {:error, term()}) :: state()
  defp finish_job(state, name, :ok) do
    now = state.clock.()
    state = update_job(state, name, &InstallJob.ready(&1, now))
    announce_installed(state, Map.fetch!(state.jobs, name))
    state
  end

  defp finish_job(state, name, {:error, reason}) do
    now = state.clock.()
    update_job(state, name, &InstallJob.fail(&1, reason_text(reason), now))
  end

  # A batch that ends with installs still running failed without saying so: its task crashed or returned early.
  @spec finish_batch(state(), term()) :: state()
  defp finish_batch(%{running: %{batch: batch}} = state, reason) do
    unfinished =
      batch
      |> batch_names()
      |> Enum.filter(&InstallJob.active?(Map.fetch!(state.jobs, &1)))

    message =
      case reason do
        :normal -> "The install stopped before it finished."
        other -> "The install crashed: #{inspect(other)}"
      end

    state = %{state | running: nil}
    Enum.reduce(unfinished, state, &finish_job(&2, &1, {:error, message}))
  end

  @spec announce_installed(state(), InstallJob.t()) :: :ok
  defp announce_installed(state, %InstallJob{name: name, duration_ms: duration}) do
    version =
      case List.keyfind(ExtSupervisor.list_extensions(state.registry), name, 0) do
        {^name, version, _status} when version != "unknown" -> " #{version}"
        _other -> ""
      end

    seconds = if duration, do: " in #{max(round(duration / 1000), 1)} s", else: ""
    Log.message(:info, :config, "#{name}#{version} installed#{seconds}.")
  end

  @spec reason_text(term()) :: String.t()
  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason), do: inspect(reason)

  # ── Output ──────────────────────────────────────────────────────────────────

  @spec append_output(state(), atom(), String.t()) :: state()
  defp append_output(state, name, chunk) do
    text = Map.get(state.output, name, "") <> chunk

    text =
      if byte_size(text) > @max_output_bytes,
        do: binary_part(text, byte_size(text) - @max_output_bytes, @max_output_bytes),
        else: text

    with {pid, _monitor} <- Map.get(state.buffers, name), do: append_buffer(pid, chunk)
    put_in(state.output[name], text)
  end

  @spec clear_output(state(), atom()) :: state()
  defp clear_output(state, name) do
    with {pid, _monitor} <- Map.get(state.buffers, name), do: replace_buffer(pid, "")
    put_in(state.output[name], "")
  end

  @spec ensure_buffer(state(), atom()) :: {pid(), state()}
  defp ensure_buffer(state, name) do
    case Map.fetch(state.buffers, name) do
      {:ok, {pid, _monitor}} ->
        {pid, state}

      :error ->
        {:ok, pid} =
          DynamicSupervisor.start_child(
            Minga.Buffer.Supervisor,
            {Minga.Buffer,
             buffer_name: buffer_name(name),
             events_registry: state.events_registry,
             content: Map.get(state.output, name, ""),
             read_only: true,
             unlisted: true,
             persistent: true}
          )

        {pid, put_in(state.buffers[name], {pid, Process.monitor(pid)})}
    end
  end

  @spec append_buffer(pid(), String.t()) :: :ok
  defp append_buffer(pid, chunk) do
    Minga.Buffer.append(pid, chunk)
  catch
    :exit, _reason -> :ok
  end

  @spec replace_buffer(pid(), String.t()) :: :ok
  defp replace_buffer(pid, text) do
    Minga.Buffer.replace_generated_content(pid, text)
  catch
    :exit, _reason -> :ok
  end

  # ── The default runner ──────────────────────────────────────────────────────

  @spec bind_runner(runner() | (batch(), (report() -> :ok), map() -> term()), term(), term()) ::
          runner()
  defp bind_runner(runner, registry, supervisor) when is_function(runner, 3),
    do: fn batch, report ->
      runner.(batch, report, %{registry: registry, supervisor: supervisor})
    end

  defp bind_runner(runner, _registry, _supervisor) when is_function(runner, 2), do: runner

  # Mix builds the whole Hex list as one unit, and the next start looks for that build, so even a retry of one extension
  # installs the whole list. Only the batch's own extensions are reported and started; the others already run.
  @doc false
  @spec run_batch(batch(), (report() -> :ok), run_context()) :: :ok
  def run_batch({:hex, names}, report, %{registry: registry} = ctx) do
    report.({:stage, names, :resolving})
    on_output = fn chunk -> report.({:output, names, chunk}) end
    opts = Keyword.merge(Map.get(ctx, :hex_opts, []), isolated: true, on_output: on_output)

    failed =
      case Hex.install_all(registry, opts) do
        :ok -> %{}
        {_partial_or_error, failures} -> Map.new(failures, &{&1.extension, &1.reason})
      end

    Enum.each(names, fn name ->
      case Map.fetch(failed, name) do
        {:ok, reason} -> report.({:done, name, {:error, reason}})
        :error -> activate(name, report, ctx)
      end
    end)
  end

  def run_batch({:git, name}, report, %{registry: registry} = ctx) do
    report.({:stage, [name], :downloading})
    ensure_cloned = Map.get(ctx, :ensure_cloned, &Git.ensure_cloned/2)

    with {:ok, %Entry{source: {:git, git_opts}}} <- ExtRegistry.get(registry, name),
         :ok <- report.({:output, [name], "Cloning #{redact(git_opts.url)}\n"}),
         {:ok, path} <- ensure_cloned.(name, Map.take(git_opts, [:url, :branch, :ref])) do
      report.({:output, [name], "Cloned into #{path}\n"})
      activate(name, report, ctx)
    else
      {:error, reason} ->
        # Git repeats the URL in its errors, and the reason reaches the output, the card and *Messages*.
        reason = redact(reason_text(reason))
        report.({:output, [name], reason <> "\n"})
        report.({:done, name, {:error, reason}})

      _not_git ->
        report.({:done, name, {:error, "#{name} is no longer declared as a Git extension."}})
    end
  end

  # A Git URL may carry a user name and token; the installer output only ever shows the URL without them.
  @spec redact(String.t()) :: String.t()
  defp redact(text), do: HexIsolatedInstall.redact_url_credentials(text)

  # A config reload stops, forgets and declares again every extension, so starting one in the middle of it would find it
  # undeclared or have it stopped under it. Activation waits for the reload to finish, and holds the next one off.
  @spec activate(atom(), (report() -> :ok), map()) :: :ok
  defp activate(name, report, %{registry: registry, supervisor: supervisor}) do
    report.({:stage, [name], :compiling})

    result =
      Minga.Config.Loader.between_reloads(fn ->
        ExtSupervisor.activate(supervisor, registry, name)
      end)

    report.({:done, name, result})
  end
end
