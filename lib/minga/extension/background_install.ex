defmodule Minga.Extension.BackgroundInstall do
  @moduledoc """
  Installs the extensions that were not installed when Minga started, after the editor opens, and starts each one as it finishes.

  Startup leaves those extensions declared but not started (`Minga.Config.Loader.pending_installs/1`), so the first frame never waits on a download or a compile. This process then installs them one batch at a time: every Hex extension goes in one batch, because Mix builds the whole Hex list as one unit and the next start looks for that build, and each Git extension is its own batch. A Hex install never runs `Mix.install/2` in this VM; it runs in a disposable OS process (see `Minga.Extension.Hex`). When an install finishes, the extension starts through `Minga.Extension.Supervisor.activate/4`, which adds its commands, keys and panels with no restart.

  Activation and a config reload never overlap. Activation runs under the reload lock (`Minga.Config.Loader.between_reloads/1`), and the install's Ready or Failed is recorded here before that lock is released, so a reload that follows always sees the finished state. A reload leaves alone what is still installing and restarts what finished (`ownership/1`).

  Each try at an install is one attempt (`Minga.Extension.InstallJob`). A running batch remembers the attempts it started, and its reports and its end only ever touch those, so a retry queued while the batch that failed it is still finishing is never mistaken for that batch's work.

  Output is kept under one limit, whether or not anyone shows it: the newest text up to `:max_output_bytes`, older lines dropped first (`Minga.Extension.InstallOutputLines`). Installer output arrives here as whole lines with URL credentials redacted, and every failure reason is redacted again before it is kept; a crash of the install itself becomes a plain sentence, never the crash term. New output is published at most every `:flush_ms` as `:extension_install_output` (`Minga.Extension.InstallOutputEvent`), numbered per install run (this process and the attempt, so a restarted installer's runs never pass for its predecessor's), and `output/2` answers with the output kept so far and the number of the last chunk it includes, so a reader that starts from it and then follows the events never misses or repeats a chunk.

  It owns each install's `Minga.Extension.InstallJob` and the installer's output, and publishes every change as `:extension_install_changed` (`Minga.Extension.InstallChangedEvent`), so the modeline and the extensions list update by identity instead of asking. It also publishes where every install stands when it starts, so after a restart of this process the editor drops installs the old process was running. A finished install adds one line to `*Messages*`; a failed one is presented by the editor, which also records it there. `retry/2` runs a failed extension's install again, and `output/2` returns an install's output for the Show output drawer.

  The work runs in a supervised task, so a slow network never blocks this process and its callers.
  """

  use GenServer

  alias Minga.Extension.Entry
  alias Minga.Extension.Git
  alias Minga.Extension.Hex
  alias Minga.Extension.HexIsolatedInstall
  alias Minga.Extension.InstallChangedEvent
  alias Minga.Extension.InstallJob
  alias Minga.Extension.InstallOutputEvent
  alias Minga.Extension.InstallProgress
  alias Minga.Extension.Publication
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

  # The output kept per extension; past it, the oldest lines go first, down to three quarters of it, so trimming is
  # occasional rather than on every line.
  @max_output_bytes Minga.Extension.InstallOutputLines.max_bytes()
  @flush_ms 100
  # The longest line kept waiting for its end while Mix's steps are read.
  @max_partial_bytes 16 * 1024

  # Lines the installers wrap a failure in, which say nothing about why it failed.
  @wrapper_lines ["Hex extension install failed.", "Installer output:"]

  @typep running :: %{
           ref: Task.ref(),
           batch: batch(),
           attempts: %{atom() => pos_integer()},
           apps: %{atom() => atom()},
           partial: String.t()
         }

  @typedoc "Monotonic store version carrying a fresh non-zero 64-bit random epoch and revision."
  @type version :: {pos_integer(), pos_integer()}

  @typep state :: %{
           installer: InstallJob.installer(),
           table: :ets.table(),
           epoch: pos_integer(),
           rev: pos_integer(),
           jobs: %{atom() => InstallJob.t()},
           order: [atom()],
           queue: :queue.queue(batch()),
           running: running() | nil,
           output: %{atom() => String.t()},
           published: %{atom() => non_neg_integer()},
           unpublished: %{atom() => iodata()},
           flush_timer: reference() | nil,
           max_output_bytes: pos_integer(),
           flush_ms: non_neg_integer(),
           registry: GenServer.server(),
           tasks: GenServer.server(),
           runner: runner(),
           events_registry: Minga.Events.registry(),
           clock: (-> integer())
         }

  # ── Client API ──────────────────────────────────────────────────────────────

  @doc """
  Starts the background installer.

  Options: `:name`; `:table`, the ETS table name (defaults to `:name`); `:pending`, the extensions to install (default: the config loader's `pending_installs/1`); `:registry` and `:supervisor`, the extension registry and lifecycle supervisor; `:tasks`, the `Task.Supervisor` the work runs under; `:runner`, which replaces the install itself in tests; `:events_registry`; `:clock`, a monotonic millisecond clock; and `:max_output_bytes` and `:flush_ms`, the output limit and how often new output is published.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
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

  @doc "Queues the loader's pending installs after the primary publication is ready."
  @spec start_pending() :: :ok
  def start_pending, do: GenServer.cast(__MODULE__, :install_loader_pending)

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

  @typedoc "An install's output so far: its run (`Minga.Extension.InstallJob.run/1`), the number of the last published chunk it includes, and the text."
  @type output :: %{run: InstallJob.run(), seq: non_neg_integer(), text: String.t()}

  @doc """
  Returns `name`'s install output kept so far, after publishing any output not yet published, so the `:extension_install_output` events that follow carry exactly the chunks after `seq`.
  """
  @spec output(GenServer.server(), atom()) :: {:ok, output()} | {:error, :unknown}
  def output(server \\ __MODULE__, name) when is_atom(name),
    do: GenServer.call(server, {:output, name})

  @doc """
  Which extensions this process owns, for a config reload: `installing`, still waiting or running, which the reload leaves to this process; and `installed`, the Hex extensions started here after an install that finished, which the reload restarts like any installed extension even when the build of the whole Hex list is not on disk (a partial Hex install loads only the build of the extensions that installed). A Git extension needs no such entry: its own verified checkout says whether it is installed, so a changed URL or pin is installed again.
  """
  @spec ownership(GenServer.server()) :: %{installing: [atom()], installed: [atom()]}
  def ownership(server \\ __MODULE__), do: GenServer.call(server, :ownership)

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
    epoch = new_epoch()

    table =
      case Keyword.get(opts, :table, __MODULE__) do
        name when is_atom(name) and not is_nil(name) ->
          :ets.new(name, [:named_table, :set, :protected, read_concurrency: true])

        _unnamed ->
          :ets.new(__MODULE__, [:set, :protected, read_concurrency: true])
      end

    :ets.insert(table, {:snapshot, {epoch, 1}, []})

    state = %{
      installer: make_ref(),
      table: table,
      epoch: epoch,
      rev: 1,
      jobs: %{},
      order: [],
      queue: :queue.new(),
      running: nil,
      output: %{},
      published: %{},
      unpublished: %{},
      flush_timer: nil,
      max_output_bytes: Keyword.get(opts, :max_output_bytes, @max_output_bytes),
      flush_ms: Keyword.get(opts, :flush_ms, @flush_ms),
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
          not Map.has_key?(state.jobs, name),
          do: {name, source}

    state = add_jobs(state, pending)
    {:noreply, state |> publish_all() |> run_next()}
  end

  @impl true
  def handle_call(:jobs, _from, state), do: {:reply, ordered_jobs(state), state}

  def handle_call(:ownership, _from, state) do
    jobs = ordered_jobs(state)

    {:reply,
     %{
       installing: for(job <- jobs, InstallJob.active?(job), do: job.name),
       installed: for(%InstallJob{stage: :ready, source: :hex} = job <- jobs, do: job.name)
     }, state}
  end

  # Reports are calls, so the task waits until each one is recorded: a Ready recorded under the reload lock is
  # visible to the reload that takes the lock next.
  def handle_call({:install_report, ref, report}, _from, %{running: %{ref: ref}} = state),
    do: {:reply, :ok, apply_report(state, report)}

  def handle_call({:install_report, _stale_ref, _report}, _from, state), do: {:reply, :ok, state}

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

  def handle_call({:output, name}, _from, state) do
    case Map.fetch(state.jobs, name) do
      {:ok, job} ->
        state = flush_output(state)

        {:reply,
         {:ok,
          %{
            run: InstallJob.run(job),
            seq: Map.get(state.published, name, 0),
            text: Map.get(state.output, name, "")
          }}, state}

      :error ->
        {:reply, {:error, :unknown}, state}
    end
  end

  @impl true
  def handle_cast(:install_loader_pending, state),
    do: {:noreply, state, {:continue, {:install, :from_loader}}}

  @impl true
  def handle_info({ref, result}, %{running: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, state |> finish_batch(result) |> run_next()}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{running: %{ref: ref}} = state),
    do: {:noreply, state |> finish_batch(:killed) |> run_next()}

  def handle_info(:flush_output, state), do: {:noreply, flush_output(%{state | flush_timer: nil})}

  def handle_info(_message, state), do: {:noreply, state}

  # ── Jobs ────────────────────────────────────────────────────────────────────

  @spec loader_pending() :: [atom()]
  defp loader_pending do
    Minga.Config.Loader.background_pending()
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
        put_job(acc, InstallJob.new(name, source, acc.installer))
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
    jobs = ordered_jobs(state)
    state = write_snapshot(state, jobs)
    event = InstallChangedEvent.new(job, jobs)
    Minga.Events.broadcast(:extension_install_changed, event, state.events_registry)
    state
  end

  # Where every install stands, with no single install that moved: the first word of a process that may have replaced
  # one that crashed, whose last word the editor still shows.
  @spec publish_all(state()) :: state()
  defp publish_all(state) do
    jobs = ordered_jobs(state)
    state = write_snapshot(state, jobs)
    event = InstallChangedEvent.snapshot(jobs)
    Minga.Events.broadcast(:extension_install_changed, event, state.events_registry)
    state
  end

  @spec write_snapshot(state(), [InstallJob.t()]) :: state()
  defp write_snapshot(state, jobs) do
    rev = state.rev + 1
    :ets.insert(state.table, {:snapshot, {state.epoch, rev}, jobs})
    %{state | rev: rev}
  end

  @spec new_epoch() :: pos_integer()
  defp new_epoch do
    case :crypto.strong_rand_bytes(8) do
      <<0::64>> -> new_epoch()
      <<epoch::64>> -> epoch
    end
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

        run_safely(runner, batch, fn report ->
          GenServer.call(server, {:install_report, ref, report}, :infinity)
        end)
      end)

    send(task.pid, {holder, task.ref})
    now = state.clock.()
    names = batch_names(batch)

    state =
      Enum.reduce(names, state, fn name, acc ->
        Map.update!(acc, :jobs, &Map.update!(&1, name, fn job -> InstallJob.start(job, now) end))
      end)

    attempts = Map.new(names, &{&1, state.jobs[&1].attempt})

    %{
      state
      | running: %{
          ref: task.ref,
          batch: batch,
          attempts: attempts,
          apps: apps(state, batch),
          partial: ""
        }
    }
  end

  # The task ends with a plain value whatever the install does, so no crash report carries an exception's message or a
  # term from the installer into the log; the batch ends with a sentence that names only what kind of failure it was.
  @spec run_safely(runner(), batch(), (report() -> :ok)) :: :finished | {:crashed, String.t()}
  defp run_safely(runner, batch, report) do
    runner.(batch, report)
    :finished
  rescue
    exception -> {:crashed, inspect(exception.__struct__)}
  catch
    kind, _reason -> {:crashed, Atom.to_string(kind)}
  end

  # Whether `name`'s current attempt is the one the running batch started.
  @spec own_attempt?(state(), atom()) :: boolean()
  defp own_attempt?(%{running: %{attempts: attempts}, jobs: jobs}, name) do
    case {Map.fetch(attempts, name), Map.fetch(jobs, name)} do
      {{:ok, attempt}, {:ok, %InstallJob{attempt: attempt}}} -> true
      _other -> false
    end
  end

  defp own_attempt?(_state, _name), do: false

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
    names
    |> Enum.filter(&own_attempt?(state, &1))
    |> Enum.reduce(state, &update_job(&2, &1, fn job -> InstallJob.advance(job, stage) end))
  end

  defp apply_report(state, {:output, names, chunk}) do
    state =
      names
      |> Enum.filter(&own_attempt?(state, &1))
      |> Enum.reduce(state, &append_output(&2, &1, chunk))

    read_progress(state, chunk)
  end

  defp apply_report(state, {:done, name, result}) do
    if own_attempt?(state, name) and InstallJob.active?(state.jobs[name]),
      do: state |> flush_output() |> finish_job(name, result),
      else: state
  end

  # Mix prints a line at each step; complete lines move the batch's installs forward.
  @spec read_progress(state(), String.t()) :: state()
  defp read_progress(%{running: %{batch: {:hex, names}} = running} = state, chunk) do
    {lines, partial} = InstallProgress.lines(running.partial <> chunk)
    partial = if byte_size(partial) > @max_partial_bytes, do: "", else: partial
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
    update_job(state, name, &InstallJob.fail(&1, redact(reason_text(reason)), now))
  end

  # A batch that ends with its own attempts still running failed without saying so: its task crashed or returned
  # early. Attempts started since, such as a retry queued behind it, are not its own and are left alone.
  @spec finish_batch(state(), :finished | {:crashed, String.t()} | :killed | term()) :: state()
  defp finish_batch(%{running: %{batch: batch}} = state, end_reason) do
    unfinished =
      batch
      |> batch_names()
      |> Enum.filter(
        &(own_attempt?(state, &1) and InstallJob.active?(Map.fetch!(state.jobs, &1)))
      )

    message =
      case end_reason do
        :finished -> "The install stopped before it finished."
        {:crashed, kind} -> "The install crashed (#{kind})."
        _killed -> "The install stopped unexpectedly."
      end

    state = flush_output(state)
    Enum.reduce(unfinished, %{state | running: nil}, &finish_job(&2, &1, {:error, message}))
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
    text = retain(Map.get(state.output, name, "") <> chunk, state.max_output_bytes)

    state
    |> put_in([:output, name], text)
    |> put_in([:unpublished, name], [Map.get(state.unpublished, name, []), chunk])
    |> schedule_flush()
  end

  # Keeps the newest text under `max`. Past it, it drops whole lines from the start down to three quarters of `max`, so
  # trimming is occasional rather than on every line.
  @spec retain(String.t(), pos_integer()) :: String.t()
  defp retain(text, max) when byte_size(text) <= max, do: text

  defp retain(text, max) do
    keep = div(max * 3, 4)
    tail = binary_part(text, byte_size(text) - keep, keep)

    case :binary.match(tail, "\n") do
      {at, 1} -> binary_part(tail, at + 1, byte_size(tail) - at - 1)
      :nomatch -> String.replace_invalid(tail)
    end
  end

  @spec schedule_flush(state()) :: state()
  defp schedule_flush(%{flush_timer: nil} = state),
    do: %{state | flush_timer: Process.send_after(self(), :flush_output, state.flush_ms)}

  defp schedule_flush(state), do: state

  # Publishes each install's output since the last flush as one numbered chunk of its current attempt.
  @spec flush_output(state()) :: state()
  defp flush_output(state) do
    published =
      Enum.reduce(state.unpublished, state.published, fn {name, text}, acc ->
        seq = Map.get(acc, name, 0) + 1
        publish_output(state, name, seq, IO.iodata_to_binary(text))
        Map.put(acc, name, seq)
      end)

    if state.flush_timer, do: Process.cancel_timer(state.flush_timer)
    %{state | published: published, unpublished: %{}, flush_timer: nil}
  end

  @spec publish_output(state(), atom(), pos_integer(), String.t()) :: :ok
  defp publish_output(state, name, seq, text) do
    run = state.jobs |> Map.fetch!(name) |> InstallJob.run()
    event = %InstallOutputEvent{name: name, run: run, seq: seq, text: text}
    Minga.Events.broadcast(:extension_install_output, event, state.events_registry)
  end

  # A new attempt starts its output, and its chunk numbers, over.
  @spec clear_output(state(), atom()) :: state()
  defp clear_output(state, name) do
    %{
      state
      | output: Map.put(state.output, name, ""),
        unpublished: Map.delete(state.unpublished, name),
        published: Map.delete(state.published, name)
    }
  end

  # ── The default runner ──────────────────────────────────────────────────────

  @spec bind_runner(runner() | (batch(), (report() -> :ok), map() -> term()), term(), term()) ::
          runner()
  defp bind_runner(runner, registry, supervisor) when is_function(runner, 3),
    do: fn batch, report ->
      runner.(batch, report, %{registry: registry, supervisor: supervisor})
    end

  defp bind_runner(runner, _registry, _supervisor) when is_function(runner, 2), do: runner

  @doc "Installs one batch, reports its progress, and activates its extensions when their publication is ready."
  @spec run_batch(batch(), (report() -> :ok), run_context()) :: :ok
  def run_batch({:hex, names}, report, %{registry: registry} = ctx) do
    # Mix always builds the full Hex list. Report and start only the members of this batch.
    report.({:stage, names, :resolving})
    on_output = fn chunk -> report.({:output, names, chunk}) end
    opts = Keyword.put(Map.get(ctx, :hex_opts, []), :on_output, on_output)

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
    ensure_cloned = Map.get(ctx, :ensure_cloned, &Git.ensure_cloned(&1, &2))

    declared = Minga.Config.Loader.between_reloads(fn -> ExtRegistry.get(registry, name) end)

    with {:ok, %Entry{source: {:git, git_opts}}} <- declared,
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
  # undeclared or have it stopped under it. Activation waits for the reload to finish, and its result is recorded before
  # the lock is released, so the next reload sees a Ready extension as installed and restarts it.
  @spec activate(atom(), (report() -> :ok), map()) :: :ok
  defp activate(name, report, %{registry: registry, supervisor: supervisor}) do
    report.({:stage, [name], :compiling})

    :ok = Minga.Events.subscribe(:extension_publications_ready)

    try do
      activate_when_ready(
        name,
        report,
        registry,
        supervisor,
        System.monotonic_time(:millisecond) + 30_000
      )
    after
      Minga.Events.unsubscribe(:extension_publications_ready)
    end
  end

  @spec activate_when_ready(
          atom(),
          (report() -> :ok),
          GenServer.server(),
          GenServer.server(),
          integer()
        ) ::
          :ok
  defp activate_when_ready(name, report, registry, supervisor, deadline) do
    result =
      Minga.Config.Loader.between_reloads(fn ->
        activate_with_publication(
          Minga.Config.Loader.background_publication(),
          name,
          report,
          registry,
          supervisor
        )
      end)

    case result do
      {:done, :ok} ->
        :ok

      :pending ->
        receive do
          {:minga_event, :extension_publications_ready, _} ->
            activate_when_ready(name, report, registry, supervisor, deadline)
        after
          max(deadline - System.monotonic_time(:millisecond), 0) ->
            report.({:done, name, {:error, :publication_host_unavailable}})
        end
    end
  end

  @spec activate_with_publication(
          {:ready, Publication.t() | :editorless | nil} | :pending,
          atom(),
          (report() -> :ok),
          GenServer.server(),
          GenServer.server()
        ) :: {:done, :ok} | :pending
  defp activate_with_publication(:pending, _name, _report, _registry, _supervisor), do: :pending

  defp activate_with_publication({:ready, owner}, name, report, registry, supervisor) do
    opts = if owner, do: [publication_owner: owner], else: []
    {:done, report.({:done, name, ExtSupervisor.activate(supervisor, registry, name, opts)})}
  end
end
