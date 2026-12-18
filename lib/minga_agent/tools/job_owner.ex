defmodule MingaAgent.Tools.JobOwner do
  @moduledoc """
  Supervises the running shell jobs of one agent session.

  The Session admits each job in its `MingaAgent.Session.JobLedger` and passes the admitted record here. The owner runs the command in a linked task through the injected process backend, reports `{:job_started, id, epoch}` once the task exists, and reports exactly one `{:job_settled, id, epoch, outcome, exit_code, output}` for every job, foreground, background or service. It also reports `{:job_backgrounded, id, epoch}` when a foreground job moves to the background, and `{:job_readiness, id, epoch, :ready | :timed_out}` when a service's readiness wait ends. It keeps only live task bookkeeping; job identity and recorded status belong to the Session.

  Every job runs through the same backend call with the same options, so a background job or a service is confined by the same sandbox as a foreground command. The owner keeps a bounded live view of each running job's output (`MingaAgent.Tools.OutputSink`), which `output/2` reads without consuming anything, and the input writer of a job that reads standard input, which `send_input/4` uses.

  When an artifact store is available, job output is retained through it and the settled report carries the output reference. A foreground job captures under its tool call's capture key, because the job's output is the call's result. A background job or service captures under a key derived from its job id, because the start call stores its own handle text under the call's key.

  Foreground starts block the caller until the job ends and return the shell result; a foreground job still running after the auto-background threshold (60 seconds) is moved to the background and its caller gets `{:backgrounded, id}`. Background starts return once the task is running. Service starts return once the service is ready, its readiness wait timed out (30 seconds), or it exited. Job tasks are linked, so they die with the owner, and `terminate/2` kills any still running.

  Stopping a job kills its task. The native runner that owns the command's process group then sends TERM to the group and KILL one second later; a timeout and session teardown stop jobs the same way.

  The owner only sends to the Session and never calls it, so Session calls into the owner (cancel, reap) cannot deadlock.
  """

  use GenServer

  alias MingaAgent.Session.JobLedger.Record
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tools.OutputCapture
  alias MingaAgent.Tools.OutputSink
  alias MingaAgent.Tools.ProcessBackend.System, as: SystemProcessBackend
  alias MingaAgent.Tools.Shell

  @auto_background_ms 60_000
  @readiness_timeout_ms 30_000
  @port_probe_interval_ms 250
  @port_probe_timeout_ms 200
  @pattern_carry_bytes 4_096

  @typedoc "Options for running a job."
  @type start_opts :: [
          process_backend: module(),
          working_directory_check: (-> :ok | {:error, String.t()}),
          on_output: (String.t() -> :ok),
          env: [{String.t(), String.t()}],
          artifact_store: GenServer.server() | nil,
          capture_key: term() | nil,
          helper_path: String.t(),
          register_group: Shell.Operation.register_group(),
          auto_background_ms: pos_integer(),
          readiness_timeout_ms: pos_integer()
        ]

  @typedoc "Why the owner refused to run an admitted record."
  @type start_error :: :stale_epoch | :already_running | :cancelled | :session_terminated

  @typedoc "What a service start reports: running with its readiness, or the settled end of a service that exited first."
  @type service_start ::
          {:running, Record.readiness()} | {:settled, Shell.result(), Output.job_verdict()}

  @typedoc "Why input could not be sent to a job."
  @type input_error :: :job_not_found | :no_input | :input_closed

  @typedoc "Message sent to the Session when a job's task is running."
  @type started_message :: {:job_started, Record.id(), Record.epoch()}

  @typedoc "Message sent to the Session when a job ends."
  @type settled_message ::
          {:job_settled, Record.id(), Record.epoch(), Record.outcome(), integer() | nil,
           Record.output()}

  @type init_opts :: [
          session: pid(),
          epoch: Record.epoch(),
          register_group: Shell.Operation.register_group()
        ]

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc "Starts a JobOwner that reports to `session` under the given epoch."
  @spec start_link(init_opts()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc """
  Runs an admitted foreground job and blocks until it ends or moves to the background.

  Returns the shell result and observed job verdict; the Session also receives the settled report. A job still running after `:auto_background_ms` (60 seconds by default) returns `{:backgrounded, id}` and keeps running as a background job.
  """
  @spec start_foreground(GenServer.server(), Record.t(), start_opts()) ::
          {:settled, Shell.result(), Output.job_verdict()}
          | {:backgrounded, Record.id()}
          | {:error, start_error()}
  def start_foreground(owner, %Record{background?: false} = record, opts \\ []) do
    GenServer.call(owner, {:start, record, opts}, call_timeout(record))
  end

  @doc "Runs an admitted background job and returns once its task is running."
  @spec start_background(GenServer.server(), Record.t(), start_opts()) ::
          :ok | {:error, start_error()}
  def start_background(owner, %Record{background?: true, name: nil} = record, opts \\ []) do
    GenServer.call(owner, {:start, record, opts})
  end

  @doc """
  Runs an admitted service and returns once it is ready, its readiness wait timed out, or it exited.

  A service without a readiness condition returns `{:running, :none}` as soon as it runs. A readiness timeout leaves the service running.
  """
  @spec start_service(GenServer.server(), Record.t(), start_opts()) ::
          service_start() | {:error, start_error()}
  def start_service(owner, %Record{name: name} = record, opts \\ []) when is_binary(name) do
    wait = Keyword.get(opts, :readiness_timeout_ms, @readiness_timeout_ms)
    GenServer.call(owner, {:start, record, opts}, wait + 10_000)
  end

  @doc "Returns the bounded live view of a running job's output. Reading it consumes nothing."
  @spec output(GenServer.server(), Record.id()) ::
          {:ok, String.t(), OutputSink.summary()} | {:error, :job_not_found}
  def output(owner, job_id) when is_binary(job_id), do: GenServer.call(owner, {:output, job_id})

  @doc """
  Writes `data` to a running job's standard input; with `close?`, closes its input afterwards.

  Only a job started in the background or as a service reads input; a foreground job reads `/dev/null`.
  """
  @spec send_input(GenServer.server(), Record.id(), binary(), boolean()) ::
          :ok | {:error, input_error()}
  def send_input(owner, job_id, data, close? \\ false)
      when is_binary(job_id) and is_binary(data) and is_boolean(close?) do
    GenServer.call(owner, {:input, job_id, data, close?})
  end

  @doc "Stops a running job. The Session receives a `:cancelled` settled report."
  @spec cancel(GenServer.server(), Record.id()) :: :ok | {:error, :job_not_found}
  def cancel(owner, job_id) when is_binary(job_id) do
    GenServer.call(owner, {:cancel, job_id})
  end

  @doc "Stops every running job without reporting. Called during session teardown."
  @spec reap_all(GenServer.server()) :: :ok
  def reap_all(owner) do
    GenServer.call(owner, :reap_all)
  end

  @spec call_timeout(Record.t()) :: timeout()
  defp call_timeout(%Record{timeout_secs: :infinity}), do: :infinity
  defp call_timeout(%Record{timeout_secs: secs}), do: (secs + 5) * 1_000

  # ── Server callbacks ────────────────────────────────────────────────────────

  @typep placement :: :foreground | :background | :service

  @typep readiness_wait :: %{
           pattern: Regex.t() | nil,
           port: 1..65_535 | nil,
           pattern_met?: boolean(),
           port_met?: boolean(),
           carry: binary(),
           prober: pid() | nil
         }

  @typep live_entry :: %{
           record: Record.t(),
           placement: placement(),
           task_pid: pid(),
           monitor_ref: reference(),
           from: GenServer.from() | nil,
           sink: OutputSink.t(),
           input: Minga.ExternalCommand.input_writer() | {:pending, [{binary(), boolean()}]},
           streaming: :atomics.atomics_ref() | nil,
           timer: reference() | nil,
           readiness: readiness_wait() | nil
         }

  @typep state :: %{
           session: pid(),
           epoch: Record.epoch(),
           register_group: Shell.Operation.register_group() | nil,
           live: %{Record.id() => live_entry()},
           tasks: MapSet.t(pid()),
           cancelled_unstarted: MapSet.t(Record.id())
         }

  @impl GenServer
  @spec init(init_opts()) :: {:ok, state()}
  def init(opts) do
    # Job tasks and port probes are linked so they die with the owner; trapping keeps their exits from stopping it.
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       session: Keyword.fetch!(opts, :session),
       epoch: Keyword.fetch!(opts, :epoch),
       register_group: Keyword.get(opts, :register_group),
       live: %{},
       tasks: MapSet.new(),
       cancelled_unstarted: MapSet.new()
     }}
  end

  @impl GenServer
  def handle_call({:start, %Record{epoch: epoch}, _opts}, _from, %{epoch: current} = state)
      when epoch != current do
    {:reply, {:error, :stale_epoch}, state}
  end

  def handle_call({:start, %Record{id: id} = record, opts}, from, state) do
    cond do
      Map.has_key?(state.live, id) ->
        {:reply, {:error, :already_running}, state}

      MapSet.member?(state.cancelled_unstarted, id) ->
        cancelled = MapSet.delete(state.cancelled_unstarted, id)
        {:reply, {:error, :cancelled}, %{state | cancelled_unstarted: cancelled}}

      true ->
        start_job(state, record, opts, from)
    end
  end

  def handle_call({:output, job_id}, _from, state) do
    case Map.fetch(state.live, job_id) do
      {:ok, entry} ->
        {:reply, {:ok, OutputSink.view(entry.sink), OutputSink.summary(entry.sink)}, state}

      :error ->
        {:reply, {:error, :job_not_found}, state}
    end
  end

  def handle_call({:input, job_id, data, close?}, _from, state) do
    {reply, state} =
      case Map.fetch(state.live, job_id) do
        {:ok, %{record: %Record{input?: false}}} ->
          {{:error, :no_input}, state}

        {:ok, %{input: {:pending, queued}} = entry} ->
          queue_input(state, entry, queued, data, close?)

        {:ok, %{input: writer}} ->
          {write_input(writer, data, close?), state}

        :error ->
          {{:error, :job_not_found}, state}
      end

    {:reply, reply, state}
  end

  def handle_call({:cancel, job_id}, _from, state) do
    case Map.fetch(state.live, job_id) do
      {:ok, entry} ->
        Process.exit(entry.task_pid, :kill)

        {:reply, :ok,
         settle(state, entry, :cancelled, nil, no_output(), {:error, "job cancelled"})}

      # Session cancels a job whose caller died; if its start has not arrived yet, refuse it later.
      :error ->
        cancelled = MapSet.put(state.cancelled_unstarted, job_id)
        {:reply, {:error, :job_not_found}, %{state | cancelled_unstarted: cancelled}}
    end
  end

  def handle_call(:reap_all, _from, state) do
    Enum.each(state.live, fn {_job_id, entry} ->
      Process.exit(entry.task_pid, :kill)
      Process.demonitor(entry.monitor_ref, [:flush])
      stop_waits(entry)
      if entry.from, do: GenServer.reply(entry.from, {:error, :session_terminated})
    end)

    {:reply, :ok, %{state | live: %{}}}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case find_live_by_monitor(state, ref) do
      %{task_pid: ^pid} = entry ->
        result = {:error, "job process exited: #{inspect(reason)}"}
        {:noreply, settle(state, entry, :crashed, nil, no_output(), result)}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:job_result, job_id, result, exit_code}, state) do
    case Map.fetch(state.live, job_id) do
      {:ok, entry} ->
        result = preserve_capture_failure(result, exit_code, entry.sink)
        outcome = job_outcome(result, exit_code)
        {:noreply, settle(state, entry, outcome, exit_code, result_output(result), result)}

      :error ->
        {:noreply, state}
    end
  end

  def handle_info({:job_output, job_id, data}, state) do
    {:noreply, update_live(state, job_id, &observe_output(state, &1, data))}
  end

  def handle_info({:job_input_ready, job_id, writer}, state) do
    {:noreply, update_live(state, job_id, &flush_input(&1, writer))}
  end

  def handle_info({:auto_background, job_id}, state) do
    case Map.fetch(state.live, job_id) do
      {:ok, %{placement: :foreground} = entry} -> {:noreply, move_to_background(state, entry)}
      _ended_or_background -> {:noreply, state}
    end
  end

  def handle_info({:job_port_open, job_id}, state) do
    {:noreply,
     update_live(state, job_id, fn entry ->
       entry |> met(:port_met?) |> maybe_ready(state)
     end)}
  end

  def handle_info({:readiness_timeout, job_id}, state) do
    {:noreply,
     update_live(state, job_id, fn
       %{readiness: %{} = wait} = entry ->
         stop_prober(wait)
         report_readiness(state, entry, :timed_out)
         reply_waiter(%{entry | readiness: nil, timer: nil}, {:running, :timed_out})

       entry ->
         entry
     end)}
  end

  def handle_info({:EXIT, pid, reason}, state) do
    if MapSet.member?(state.tasks, pid) do
      {:noreply, %{state | tasks: MapSet.delete(state.tasks, pid)}}
    else
      {:stop, reason, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  @spec terminate(term(), state()) :: :ok
  def terminate(_reason, state) do
    Enum.each(state.live, fn {_job_id, entry} -> Process.exit(entry.task_pid, :kill) end)
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  # Foreground and service callers wait for the job; background callers get :ok once the task runs.
  @spec start_job(state(), Record.t(), start_opts(), GenServer.from()) ::
          {:noreply, state()} | {:reply, term(), state()}
  defp start_job(state, record, opts, from) do
    placement = placement(record)
    streaming = if placement == :foreground, do: :atomics.new(1, []), else: nil
    if streaming, do: :atomics.put(streaming, 1, 1)

    backend_opts = job_opts(record, opts, streaming)

    backend_opts =
      if state.register_group,
        do: Keyword.put(backend_opts, :register_group, state.register_group),
        else: backend_opts

    {state, entry} = spawn_job(state, record, backend_opts, streaming)
    send(state.session, {:job_started, record.id, record.epoch})

    case placement do
      :foreground ->
        ms = Keyword.get(opts, :auto_background_ms, @auto_background_ms)
        timer = Process.send_after(self(), {:auto_background, record.id}, ms)
        {:noreply, put_live(state, %{entry | from: from, timer: timer})}

      :background ->
        {:reply, :ok, put_live(state, entry)}

      :service ->
        start_service_wait(state, entry, record, opts, from)
    end
  end

  @spec placement(Record.t()) :: placement()
  defp placement(%Record{name: name}) when is_binary(name), do: :service
  defp placement(%Record{background?: true}), do: :background
  defp placement(%Record{background?: false}), do: :foreground

  @spec start_service_wait(state(), live_entry(), Record.t(), start_opts(), GenServer.from()) ::
          {:noreply, state()} | {:reply, service_start(), state()}
  defp start_service_wait(state, entry, %Record{ready: nil}, _opts, _from),
    do: {:reply, {:running, :none}, put_live(state, entry)}

  defp start_service_wait(state, entry, %Record{ready: ready} = record, opts, from) do
    {pattern, port} = {ready.pattern, ready.port}
    prober = if port, do: start_prober(record.id, port)
    state = if prober, do: %{state | tasks: MapSet.put(state.tasks, prober)}, else: state
    ms = Keyword.get(opts, :readiness_timeout_ms, @readiness_timeout_ms)
    timer = Process.send_after(self(), {:readiness_timeout, record.id}, ms)

    wait = %{
      pattern: compile_pattern(pattern),
      port: port,
      pattern_met?: pattern == nil,
      port_met?: port == nil,
      carry: "",
      prober: prober
    }

    {:noreply, put_live(state, %{entry | from: from, timer: timer, readiness: wait})}
  end

  # The tool validated the pattern before admitting the job.
  @spec compile_pattern(String.t() | nil) :: Regex.t() | nil
  defp compile_pattern(nil), do: nil
  defp compile_pattern(pattern), do: Regex.compile!(pattern)

  @spec spawn_job(state(), Record.t(), start_opts(), :atomics.atomics_ref() | nil) ::
          {state(), live_entry()}
  defp spawn_job(state, record, opts, streaming) do
    owner = self()
    %Record{id: job_id, command: command, cwd: cwd, timeout_secs: timeout_secs} = record

    # Link and monitor atomically: a task that crashes at once must report its own reason, not `:noproc`.
    {task_pid, monitor_ref} =
      Process.spawn(
        fn ->
          task = self()

          report_exit = fn code ->
            send(task, {:job_exit_status, code})
            :ok
          end

          result = run_checked_shell(command, cwd, timeout_secs, opts, report_exit)

          send(owner, {:job_result, job_id, result, received_exit_status()})
        end,
        [:link, :monitor]
      )

    entry = %{
      record: record,
      placement: placement(record),
      task_pid: task_pid,
      monitor_ref: monitor_ref,
      from: nil,
      sink: OutputSink.new(),
      input: {:pending, []},
      streaming: streaming,
      timer: nil,
      readiness: nil
    }

    {%{state | tasks: MapSet.put(state.tasks, task_pid)}, entry}
  end

  # Every job sends its raw output to the owner for the live view, and a job that reads input hands over its input
  # writer. A background job or service outlives the tool call that started it, and that call stores its own result
  # under the call's capture key, so the job captures under a key derived from its id, in the same checkpoint. A
  # foreground job streams to its call only while the call waits for it.
  @spec job_opts(Record.t(), start_opts(), :atomics.atomics_ref() | nil) :: start_opts()
  defp job_opts(%Record{id: id} = record, opts, streaming) do
    owner = self()

    opts
    |> Keyword.drop([:auto_background_ms, :readiness_timeout_ms])
    |> Keyword.put(:on_data, fn data ->
      send(owner, {:job_output, id, data})
      :ok
    end)
    |> Keyword.put(:input?, record.input?)
    |> Keyword.put(:on_input_ready, fn writer ->
      send(owner, {:job_input_ready, id, writer})
      :ok
    end)
    |> stream_while_waited(streaming)
    |> job_capture_key(record)
  end

  @spec stream_while_waited(start_opts(), :atomics.atomics_ref() | nil) :: start_opts()
  defp stream_while_waited(opts, nil), do: Keyword.delete(opts, :on_output)

  defp stream_while_waited(opts, streaming) do
    case Keyword.get(opts, :on_output) do
      callback when is_function(callback, 1) ->
        Keyword.put(opts, :on_output, &stream_if_waited(streaming, callback, &1))

      _none ->
        opts
    end
  end

  @spec stream_if_waited(:atomics.atomics_ref(), (binary() -> term()), binary()) :: term()
  defp stream_if_waited(streaming, callback, chunk),
    do: if(:atomics.get(streaming, 1) == 1, do: callback.(chunk), else: :ok)

  @spec job_capture_key(start_opts(), Record.t()) :: start_opts()
  defp job_capture_key(opts, %Record{background?: false}), do: opts

  defp job_capture_key(opts, %Record{id: id}) do
    case Keyword.get(opts, :capture_key) do
      {:delivery, checkpoint, _call_id} ->
        Keyword.put(opts, :capture_key, {:delivery, checkpoint, "job:" <> id})

      _no_capture ->
        opts
    end
  end

  # The waiting call gets the job id; the job keeps running and its end becomes a notice.
  @spec move_to_background(state(), live_entry()) :: state()
  defp move_to_background(state, %{record: record} = entry) do
    if entry.streaming, do: :atomics.put(entry.streaming, 1, 0)

    # Tell the session first: once the caller has its reply it may exit, and the session cancels a waited-on job
    # whose caller is gone unless it already knows the job moved to the background.
    send(state.session, {:job_backgrounded, record.id, record.epoch})
    if entry.from, do: GenServer.reply(entry.from, {:backgrounded, record.id})

    put_live(state, %{
      entry
      | placement: :background,
        from: nil,
        timer: nil,
        record: Record.background(record)
    })
  end

  @spec observe_output(state(), live_entry(), binary()) :: live_entry()
  defp observe_output(state, entry, data) do
    entry = %{entry | sink: OutputSink.write(entry.sink, data)}

    case entry.readiness do
      %{pattern_met?: false, pattern: %Regex{} = pattern, carry: carry} = wait ->
        text = carry <> data

        if Regex.match?(pattern, text) do
          entry |> met(:pattern_met?) |> maybe_ready(state)
        else
          %{entry | readiness: %{wait | carry: tail_bytes(text, @pattern_carry_bytes)}}
        end

      _no_pattern_wait ->
        entry
    end
  end

  @spec tail_bytes(binary(), non_neg_integer()) :: binary()
  defp tail_bytes(text, limit) when byte_size(text) <= limit, do: text
  defp tail_bytes(text, limit), do: binary_part(text, byte_size(text) - limit, limit)

  @spec met(live_entry(), :pattern_met? | :port_met?) :: live_entry()
  defp met(%{readiness: %{} = wait} = entry, key),
    do: %{entry | readiness: Map.put(wait, key, true)}

  defp met(entry, _key), do: entry

  @spec maybe_ready(live_entry(), state()) :: live_entry()
  defp maybe_ready(%{readiness: %{pattern_met?: true, port_met?: true} = wait} = entry, state) do
    stop_prober(wait)
    cancel_timer(entry.timer)
    report_readiness(state, entry, :ready)
    reply_waiter(%{entry | readiness: nil, timer: nil}, {:running, :ready})
  end

  defp maybe_ready(entry, _state), do: entry

  @spec report_readiness(state(), live_entry(), :ready | :timed_out) :: :ok
  defp report_readiness(state, %{record: %Record{id: id, epoch: epoch}}, outcome) do
    send(state.session, {:job_readiness, id, epoch, outcome})
    :ok
  end

  @spec reply_waiter(live_entry(), term()) :: live_entry()
  defp reply_waiter(%{from: nil} = entry, _reply), do: entry

  defp reply_waiter(entry, reply) do
    GenServer.reply(entry.from, reply)
    %{entry | from: nil}
  end

  # Polls 127.0.0.1:port until a connection succeeds, then tells the owner. The owner kills it when the wait ends.
  @spec start_prober(Record.id(), 1..65_535) :: pid()
  defp start_prober(job_id, port) do
    owner = self()
    spawn_link(fn -> probe_port(owner, job_id, port) end)
  end

  @spec probe_port(pid(), Record.id(), 1..65_535) :: :ok
  defp probe_port(owner, job_id, port) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], @port_probe_timeout_ms) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        send(owner, {:job_port_open, job_id})
        :ok

      {:error, _reason} ->
        receive do
        after
          @port_probe_interval_ms -> probe_port(owner, job_id, port)
        end
    end
  end

  @spec stop_waits(live_entry()) :: :ok
  defp stop_waits(entry) do
    cancel_timer(entry.timer)
    if entry.readiness, do: stop_prober(entry.readiness)
    :ok
  end

  @spec stop_prober(readiness_wait()) :: :ok
  defp stop_prober(%{prober: nil}), do: :ok

  defp stop_prober(%{prober: pid}) do
    Process.exit(pid, :kill)
    :ok
  end

  @spec cancel_timer(reference() | nil) :: :ok
  defp cancel_timer(nil), do: :ok

  defp cancel_timer(timer) do
    Process.cancel_timer(timer)
    :ok
  end

  # Input sent before the command starts waits here, newest first, until the job hands over its input writer.
  @spec queue_input(state(), live_entry(), [{binary(), boolean()}], binary(), boolean()) ::
          {:ok | {:error, :input_closed}, state()}
  defp queue_input(state, entry, queued, data, close?) do
    if Enum.any?(queued, fn {_data, closed?} -> closed? end) do
      {{:error, :input_closed}, state}
    else
      entry = %{entry | input: {:pending, [{data, close?} | queued]}}
      {:ok, put_live(state, entry)}
    end
  end

  @spec flush_input(live_entry(), Minga.ExternalCommand.input_writer()) :: live_entry()
  defp flush_input(%{input: {:pending, queued}} = entry, writer) do
    queued
    |> Enum.reverse()
    |> Enum.each(fn {data, close?} -> write_input(writer, data, close?) end)

    %{entry | input: writer}
  end

  defp flush_input(entry, _writer), do: entry

  @spec write_input(Minga.ExternalCommand.input_writer(), binary(), boolean()) ::
          :ok | {:error, :input_closed}
  defp write_input(writer, data, close?) do
    case writer.(data, close?) do
      :ok -> :ok
      {:error, :closed} -> {:error, :input_closed}
    end
  end

  # A backend that returns text instead of a retained Output still has its bytes stored through the artifact store
  # when one is available, so the settled record and the caller share one reference.
  @spec retain_text_result(Shell.result(), start_opts()) :: Shell.result()
  defp retain_text_result({:ok, text} = result, opts) when is_binary(text),
    do: capture_text(result, text, [], opts)

  defp retain_text_result({:error, {:incomplete, reason, text}} = result, opts)
       when is_atom(reason) and is_binary(text),
       do: capture_text(result, text, [capture_status: {:incomplete, reason}], opts)

  defp retain_text_result(result, _opts), do: result

  @spec capture_text(Shell.result(), String.t(), OutputCapture.capture_opts(), start_opts()) ::
          Shell.result()
  defp capture_text(result, text, capture_opts, opts) do
    case {Keyword.get(opts, :artifact_store), Keyword.get(opts, :capture_key)} do
      {nil, _key} -> result
      {_store, nil} -> result
      {store, key} -> OutputCapture.bytes(store, key, text, capture_opts)
    end
  catch
    :exit, reason -> {:error, {:retention_unavailable, reason}}
  end

  # Shell reports the exit code through its callback in this same process before it returns.
  @spec received_exit_status() :: integer() | nil
  defp received_exit_status do
    receive do
      {:job_exit_status, code} -> code
    after
      0 -> nil
    end
  end

  @spec run_shell(String.t(), String.t(), Shell.timeout_secs(), start_opts()) :: Shell.result()
  defp run_shell(command, cwd, timeout_secs, opts) do
    {backend, opts} = Keyword.pop(opts, :process_backend, SystemProcessBackend)
    backend.shell(command, cwd, timeout_secs, opts)
  end

  @spec run_checked_shell(
          String.t(),
          String.t(),
          Shell.timeout_secs(),
          start_opts(),
          (integer() -> :ok)
        ) :: Shell.result()
  defp run_checked_shell(command, cwd, timeout_secs, opts, report_exit) do
    {check, opts} = Keyword.pop(opts, :working_directory_check)

    with :ok <- check_working_directory(check) do
      command
      |> run_shell(cwd, timeout_secs, Keyword.put(opts, :on_exit_status, report_exit))
      |> retain_text_result(opts)
    end
  end

  @spec check_working_directory((-> :ok | {:error, String.t()}) | nil) ::
          :ok | {:error, String.t()}
  defp check_working_directory(nil), do: :ok
  defp check_working_directory(check), do: check.()

  # A failed finalization can leave no retained reference. Keep the bounded preview and the
  # capture error so the caller can record the observed exit without trying to capture it again.
  @spec preserve_capture_failure(Shell.result(), integer() | nil, OutputSink.t()) ::
          Shell.result()
  defp preserve_capture_failure({:error, %Output{}} = result, _exit_code, _sink), do: result

  defp preserve_capture_failure(
         {:error, {:incomplete, _reason, _text}} = result,
         _exit_code,
         _sink
       ),
       do: result

  defp preserve_capture_failure({:error, reason}, exit_code, sink) when is_integer(exit_code),
    do: {:error, OutputCapture.unretained_failure(OutputSink.view(sink), reason)}

  defp preserve_capture_failure(result, _exit_code, _sink), do: result

  @spec job_outcome(Shell.result(), integer() | nil) :: Record.outcome()
  defp job_outcome(_result, 0), do: :completed
  defp job_outcome(_result, exit_code) when is_integer(exit_code), do: :failed
  defp job_outcome({:error, {:incomplete, :timeout, _text}}, nil), do: :timeout
  defp job_outcome({:error, %Output{capture: {:incomplete, :timeout}}}, nil), do: :timeout
  defp job_outcome(_result, nil), do: :failed

  @spec result_output(Shell.result()) :: Record.output()
  defp result_output({_tag, %Output{reference: reference, view: view}}),
    do: %{reference: reference, preview: view}

  defp result_output({_tag, text}) when is_binary(text), do: %{reference: nil, preview: text}

  defp result_output({:error, {:incomplete, _reason, text}}) when is_binary(text),
    do: %{reference: nil, preview: text}

  defp result_output({:error, _reason}), do: no_output()

  @spec no_output() :: Record.output()
  defp no_output, do: %{reference: nil, preview: nil}

  # Reports the end to the Session before replying, so a caller that queries the Session next sees it.
  @spec settle(
          state(),
          live_entry(),
          Record.outcome(),
          integer() | nil,
          Record.output(),
          Shell.result()
        ) :: state()
  defp settle(state, entry, outcome, exit_code, output, result) do
    %Record{id: id, epoch: epoch} = entry.record
    Process.demonitor(entry.monitor_ref, [:flush])
    stop_waits(entry)
    send(state.session, {:job_settled, id, epoch, outcome, exit_code, output})
    if entry.from, do: GenServer.reply(entry.from, {:settled, result, {outcome, exit_code}})
    %{state | live: Map.delete(state.live, id)}
  end

  @spec put_live(state(), live_entry()) :: state()
  defp put_live(state, %{record: %Record{id: id}} = entry),
    do: %{state | live: Map.put(state.live, id, entry)}

  @spec update_live(state(), Record.id(), (live_entry() -> live_entry())) :: state()
  defp update_live(state, job_id, fun) do
    case Map.fetch(state.live, job_id) do
      {:ok, entry} -> put_live(state, fun.(entry))
      :error -> state
    end
  end

  @spec find_live_by_monitor(state(), reference()) :: live_entry() | nil
  defp find_live_by_monitor(state, ref) do
    Enum.find_value(state.live, fn {_id, entry} -> if entry.monitor_ref == ref, do: entry end)
  end
end
