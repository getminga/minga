defmodule Drive.Instance do
  @moduledoc "Owns one private driver socket, launcher and process tree."
  use GenServer

  # The launch worker can copy a project or wait for a first frame while the owner
  # continues to accept stop. Only the owner can start an OS process or send on
  # the socket, so a cancelled launch cannot leave an unowned process behind.
  @poll_ms 100
  @reply_grace_ms 30_000
  @max_timeout_ms 0xFFFF_FFFF - @reply_grace_ms
  @quit_grace_ms 20_000
  @term_grace_ms 5_000
  @stopped "the instance was stopped while it launched"
  @no_socket "the instance is not answering (it stopped, or an earlier action timed out); quit it and launch another"

  @typep from :: GenServer.from()
  @typep result ::
           {:ok, term()} | {:error, String.t()} | {:raised, Exception.t(), Exception.stacktrace()}
  @typep identity :: {pos_integer(), String.t()}
  @typep destination :: from() | :quit
  @typep phase :: :quit | :grace | :term | :kill | :done

  @spec new(String.t(), String.t(), String.t(), timeout(), keyword()) :: pid()
  def new(root, workspace, out, timeout_ms, opts \\ []) do
    {:ok, pid} = GenServer.start(__MODULE__, {root, workspace, out, timeout_ms, opts})
    pid
  end

  @spec start(pid(), map()) :: map()
  def start(pid, launch), do: pid |> call({:start, launch}) |> unwrap!()

  @spec request(pid(), map()) :: map()
  def request(pid, request) do
    timeout = Map.get(request, "timeoutMs", 15_000)
    validate_timeout!(timeout)
    pid |> call({:request, request, timeout + @reply_grace_ms}) |> unwrap!()
  end

  @spec validate_timeout!(term()) :: :ok
  def validate_timeout!(timeout) when is_integer(timeout) and timeout in 1..@max_timeout_ms,
    do: :ok

  def validate_timeout!(_timeout) do
    raise ArgumentError, "timeoutMs must be an integer between 1 and #{@max_timeout_ms}"
  end

  @spec note(pid(), map()) :: :ok
  def note(pid, entry), do: pid |> call({:note, entry}) |> unwrap!()

  @spec running?(pid()) :: boolean()
  def running?(pid), do: call(pid, :running?, false)

  @spec exited(pid()) :: String.t() | nil
  def exited(pid), do: call(pid, :exited, "the instance was stopped")

  @spec stop(pid(), boolean()) :: :ok
  def stop(pid, force \\ false), do: pid |> call({:stop, force}, {:ok, :ok}) |> unwrap!()

  @doc "Runs a benchmark launcher. Sending `:stop_external` to the caller stops it and returns 143."
  @spec run_external!(
          String.t(),
          String.t(),
          String.t(),
          map(),
          String.t(),
          [String.t()],
          pos_integer()
        ) :: integer()
  def run_external!(root, workspace, out, env, executable, argv, timeout_ms) do
    pid = new(root, workspace, out, timeout_ms)

    try do
      await_external!(pid, env, executable, argv, timeout_ms)
    after
      stop(pid, true)
    end
  end

  @doc "Runs a command in a registered instance. The caller owns teardown, including when interrupted."
  @spec await_external!(pid(), map(), String.t(), [String.t()], timeout()) :: integer()
  def await_external!(pid, env, executable, argv, timeout_ms) do
    monitor = Process.monitor(pid)
    ref = make_ref()

    try do
      receive do
        :stop_external -> 143
      after
        0 ->
          GenServer.cast(pid, {:external, self(), ref, env, executable, argv})

          receive do
            :stop_external ->
              143

            {^ref, result} ->
              unwrap!(result)

            {:DOWN, ^monitor, :process, ^pid, reason} ->
              raise RuntimeError, "the launcher owner exited: #{inspect(reason)}"
          after
            timeout_ms ->
              raise RuntimeError, "the launcher is still running #{seconds(timeout_ms)} s later"
          end
      end
    after
      Process.demonitor(monitor, [:flush])

      # The owner may have sent the exit status while cancellation won the receive.
      receive do
        {^ref, _result} -> :ok
      after
        0 -> :ok
      end
    end
  end

  @impl true
  @spec init(tuple()) :: {:ok, map()}
  def init({root, workspace, out, timeout, opts}) do
    Process.flag(:trap_exit, true)
    workspace = Path.expand(workspace)

    {:ok,
     %{
       root: Path.expand(root),
       workspace: workspace,
       out: Path.expand(out),
       timeout: timeout,
       socket_path: Path.join(workspace, "driver.sock"),
       quit_grace: Keyword.get(opts, :quit_grace_ms, @quit_grace_ms),
       term_grace: Keyword.get(opts, :term_grace_ms, @term_grace_ms),
       launch: :new,
       external: nil,
       stop: nil,
       os: :os.type(),
       launcher: nil,
       app: nil,
       socket: nil,
       transcript: nil,
       quit_sent: false,
       pending: nil,
       requests: :queue.new(),
       exits: %{}
     }}
  end

  @impl true
  @spec handle_call(term(), from(), map()) :: tuple()
  def handle_call({:start, launch}, from, %{launch: :new, stop: nil} = state) do
    owner = self()

    {_worker, monitor} =
      spawn_monitor(fn ->
        result =
          protect(fn -> launch!(owner, state.root, state.workspace, state.timeout, launch) end)

        send(owner, {:launch_result, result})
      end)

    {:noreply, %{state | launch: {:starting, from, monitor}}}
  end

  def handle_call({:start, _launch}, _from, state) do
    {:reply, {:error, "the instance has already been started or stopped"}, state}
  end

  def handle_call({:launch, profile}, _from, %{stop: nil} = state) do
    result =
      protect(fn ->
        File.mkdir_p!(state.out)
        transcript_path = Path.join(state.out, "transcript.jsonl")
        transcript = File.open!(transcript_path, [:write, :binary, :raw])
        executable = Path.join(state.root, "bin/lib/minga-mac")

        case protect(fn ->
               File.chmod!(transcript_path, 0o600)

               spawn_launcher!(
                 state,
                 profile.project,
                 profile.env,
                 executable,
                 [profile.opened || profile.project],
                 "minga.log"
               )
             end) do
          {:ok, launcher} ->
            {transcript, launcher}

          error ->
            File.close(transcript)
            unwrap!(error)
        end
      end)

    case result do
      {:ok, {transcript, launcher}} ->
        {:reply, {:ok, :ok},
         %{state | transcript: transcript, launcher: launcher, socket_path: profile.socket_path}}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:launch, _profile}, _from, state), do: {:reply, {:error, @stopped}, state}

  def handle_call(:connect, _from, %{stop: nil, launcher: %{status: :running}} = state) do
    # Use the inet backend for the raw getsockopt below; no request can block the
    # owner waiting for a reply. Start only arms the socket when it sends a line.
    opts = [{:inet_backend, :inet}, :binary, active: false, send_timeout: 1_000]

    case :gen_tcp.connect({:local, state.socket_path}, 0, opts, @poll_ms) do
      {:ok, socket} ->
        app = peer_identity(socket, state.os)
        {:reply, :connected, %{state | socket: socket, app: app}}

      {:error, reason} when reason in [:enoent, :econnrefused, :eagain, :timeout] ->
        {:reply, :retry, state}

      {:error, reason} ->
        {:reply, {:error, "could not open the driver socket: #{:inet.format_error(reason)}"},
         state}
    end
  end

  def handle_call(
        :connect,
        _from,
        %{stop: nil, launcher: %{status: {:port_error, reason}}} = state
      ) do
    {:reply,
     {:error, "Minga's launcher port failed before its socket opened: #{inspect(reason)}"}, state}
  end

  def handle_call(:connect, _from, %{stop: nil, launcher: %{status: status}} = state) do
    {:reply, {:error, "Minga exited with status #{status} before its socket opened"}, state}
  end

  def handle_call(:connect, _from, state), do: {:reply, {:error, @stopped}, state}

  def handle_call({:request, request, timeout}, from, %{stop: nil, socket: socket} = state)
      when not is_nil(socket) do
    {:noreply, ready(%{state | requests: :queue.in({from, request, timeout}, state.requests)})}
  end

  def handle_call({:request, _request, _timeout}, _from, state),
    do: {:reply, {:error, @no_socket}, state}

  def handle_call({:note, entry}, _from, state),
    do: {:reply, protect(fn -> write_note!(state.transcript, entry) end), state}

  def handle_call(:running?, _from, state), do: {:reply, running_launcher?(state.launcher), state}

  def handle_call(:exited, _from, %{launcher: nil} = state),
    do: {:reply, "the app never started", state}

  def handle_call(:exited, from, %{launcher: %{status: :running}, stop: nil} = state) do
    token = make_ref()
    timer = Process.send_after(self(), {:exit_wait, token}, state.timeout)
    {:noreply, put_in(state.exits[token], {from, timer})}
  end

  def handle_call(:exited, _from, %{launcher: %{status: status}} = state),
    do: {:reply, exit_problem(status), state}

  def handle_call({:stop, force}, from, state), do: finish_stop(begin_stop(state, from, force))

  @impl true
  @spec handle_cast(term(), map()) :: tuple()
  def handle_cast({:external, owner, ref, env, executable, argv}, %{stop: nil} = state) do
    monitor = Process.monitor(owner)

    state = %{
      state
      | external: {owner, ref, monitor},
        socket_path: Map.get(env, "MINGA_DRIVER_SOCKET", state.socket_path)
    }

    case protect(fn ->
           File.mkdir_p!(state.out)
           spawn_launcher!(state, state.root, env, executable, argv, "launcher.log")
         end) do
      {:ok, launcher} ->
        {:noreply, %{state | launcher: launcher}}

      error ->
        send(owner, {ref, error})
        {:noreply, state}
    end
  end

  def handle_cast({:external, owner, ref, _env, _executable, _argv}, state) do
    send(owner, {ref, {:error, @stopped}})
    {:noreply, state}
  end

  @impl true
  @spec handle_info(term(), map()) :: tuple()
  def handle_info({:launch_result, result}, %{launch: {:starting, from, monitor}} = state) do
    Process.demonitor(monitor, [:flush])
    launch_finished(from, result, state)
  end

  def handle_info(
        {:DOWN, monitor, :process, _pid, reason},
        %{launch: {:starting, from, monitor}} = state
      ) do
    launch_finished(from, {:error, "launch preparation failed: #{inspect(reason)}"}, state)
  end

  def handle_info(
        {:DOWN, monitor, :process, _pid, _reason},
        %{external: {_owner, _ref, monitor}} = state
      ) do
    finish_stop(begin_stop(%{state | external: nil}, nil, true))
  end

  def handle_info({port, {:exit_status, status}}, %{launcher: %{port: port}} = state) do
    {:noreply, launcher_finished(state, status, {:ok, status})}
  end

  def handle_info({:EXIT, port, reason}, %{launcher: %{port: port, status: :running}} = state)
      when reason != :normal do
    status = {:port_error, reason}
    {:noreply, launcher_finished(state, status, {:error, exit_problem(status)})}
  end

  def handle_info({:exit_wait, token}, state) do
    case Map.pop(state.exits, token) do
      {nil, _exits} ->
        {:noreply, state}

      {{from, _timer}, exits} ->
        GenServer.reply(from, "the app is still running #{seconds(state.timeout)} s later")
        {:noreply, %{state | exits: exits}}
    end
  end

  def handle_info({:tcp, socket, chunk}, %{socket: socket, pending: pending} = state)
      when not is_nil(pending) do
    case :binary.match(chunk, "\n") do
      :nomatch ->
        case :inet.setopts(socket, active: :once) do
          :ok -> {:noreply, put_in(state.pending.chunks, [chunk | pending.chunks])}
          {:error, reason} -> finish_stop(disconnect(state, socket_error(reason)))
        end

      {last, 1} when last + 1 == byte_size(chunk) ->
        line =
          case pending.chunks do
            [] -> chunk
            chunks -> chunks |> Enum.reverse([chunk]) |> IO.iodata_to_binary()
          end

        finish_stop(receive_reply(state, line))

      _extra ->
        finish_stop(disconnect(state, {:error, "the instance sent more than one driver reply"}))
    end
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state) do
    finish_stop(disconnect(state, {:error, "the instance closed its socket"}))
  end

  def handle_info({:tcp_error, socket, reason}, %{socket: socket} = state) do
    finish_stop(disconnect(state, socket_error(reason)))
  end

  def handle_info({:request_timeout, token}, %{pending: %{token: token} = pending} = state) do
    action = pending.request["action"]

    error =
      "the instance did not answer #{action} within #{seconds(pending.timeout)} s and is unresponsive; quit it and launch another"

    finish_stop(disconnect(state, {:error, error}))
  end

  def handle_info({:sweep, token}, %{stop: %{token: token}} = state),
    do: finish_stop(sweep(state))

  def handle_info(_stale_message, state), do: {:noreply, state}

  defp receive_reply(%{pending: pending} = state, line) do
    result =
      protect(fn ->
        case JSON.decode(line) do
          {:ok, reply} when is_map(reply) ->
            write_note!(state.transcript, %{
              "request" => pending.request,
              "reply" => Map.delete(reply, "nativePrompt")
            })

            reply

          _invalid ->
            raise RuntimeError, "the instance sent an invalid driver reply"
        end
      end)

    state =
      case {pending.request, result} do
        {%{"action" => "quit"}, {:ok, %{"ok" => true}}} -> %{state | quit_sent: true}
        _other -> state
      end

    complete_exchange(state, result)
  end

  defp socket_error(reason),
    do: {:error, "the instance's socket failed: #{:inet.format_error(reason)}"}

  defp launch!(owner, root, workspace, timeout, launch) do
    profile = Drive.Profile.prepare!(root, workspace, launch)
    unwrap!(call(owner, {:launch, profile}))
    connect!(owner, now() + timeout, timeout)

    first =
      exchange!(
        owner,
        %{"action" => "waitFrame", "timeoutMs" => timeout, "quietMs" => 500},
        timeout + 5_000
      )

    unless first["ok"],
      do: raise(RuntimeError, "the first frame never presented: #{first["error"]}")

    case launch do
      %{"width" => width, "height" => height} ->
        sized =
          exchange!(owner, %{"action" => "resize", "width" => width, "height" => height}, 30_000)

        settled = exchange!(owner, %{"action" => "waitFrame", "quietMs" => 300}, 30_000)

        unless sized["ok"] and settled["ok"] do
          raise RuntimeError,
                "the window could not take the launch size: #{JSON.encode!(sized)} #{JSON.encode!(settled)}"
        end

        settled

      _unsized ->
        first
    end
  end

  defp launch_finished(from, result, state) do
    if from, do: GenServer.reply(from, result)
    finish_stop(%{state | launch: :started})
  end

  defp connect!(owner, deadline, timeout) do
    case call(owner, :connect) do
      :connected ->
        :ok

      :retry ->
        remaining = deadline - now()
        if remaining <= 0, do: raise(RuntimeError, "no driver socket after #{seconds(timeout)} s")

        receive do
        after
          min(remaining, @poll_ms) -> connect!(owner, deadline, timeout)
        end

      error ->
        unwrap!(error)
    end
  end

  defp exchange!(owner, request, timeout),
    do: owner |> call({:request, request, timeout}) |> unwrap!()

  defp ready(%{pending: nil, stop: nil} = state) do
    case :queue.out(state.requests) do
      {{:value, {from, request, timeout}}, rest} ->
        send_exchange(%{state | requests: rest}, from, request, timeout)

      {:empty, _requests} ->
        state
    end
  end

  defp ready(state), do: state

  @spec send_exchange(map(), destination(), map(), pos_integer()) :: map()
  defp send_exchange(state, destination, request, timeout) do
    token = make_ref()
    timer = Process.send_after(self(), {:request_timeout, token}, timeout)

    state = %{
      state
      | pending: %{
          to: destination,
          request: request,
          timeout: timeout,
          token: token,
          timer: timer,
          chunks: []
        }
    }

    case protect(fn ->
           case :gen_tcp.send(state.socket, [JSON.encode_to_iodata!(request), "\n"]) do
             :ok -> :inet.setopts(state.socket, active: :once)
             error -> error
           end
         end) do
      {:ok, :ok} ->
        state

      {:ok, {:error, reason}} ->
        disconnect(state, socket_error(reason))

      error ->
        disconnect(state, error)
    end
  end

  defp complete_exchange(%{pending: nil} = state, _result), do: state

  defp complete_exchange(%{pending: pending} = state, result) do
    Process.cancel_timer(pending.timer)
    state = %{state | pending: nil}

    case pending.to do
      :quit ->
        state |> close_socket() |> enter_phase(:grace, state.quit_grace)

      from ->
        GenServer.reply(from, result)
        ready(state)
    end
  end

  defp disconnect(state, error) do
    for {from, _request, _timeout} <- :queue.to_list(state.requests),
        do: GenServer.reply(from, {:error, @no_socket})

    state |> close_socket() |> Map.put(:requests, :queue.new()) |> complete_exchange(error)
  end

  defp close_socket(%{socket: nil} = state), do: state

  defp close_socket(state) do
    :gen_tcp.close(state.socket)
    %{state | socket: nil}
  end

  defp begin_stop(%{stop: nil} = state, from, force) do
    state = %{state | stop: %{phase: :quit, waiters: List.wrap(from), deadline: nil, token: nil}}

    state =
      case state.launch do
        {:starting, starter, monitor} ->
          GenServer.reply(starter, {:error, @stopped})
          %{state | launch: {:starting, nil, monitor}}

        _other ->
          state
      end

    state = reply_to_exits(state, "the instance was stopped")

    cond do
      force ->
        force_stop(state)

      state.socket && !state.pending && !state.quit_sent && running_launcher?(state.launcher) ->
        send_exchange(state, :quit, %{"action" => "quit"}, 10_000)

      true ->
        state
        |> disconnect({:error, "the instance was stopped"})
        |> enter_phase(:grace, state.quit_grace)
    end
  end

  defp begin_stop(state, from, force) do
    state = update_in(state.stop.waiters, &(List.wrap(from) ++ &1))
    if force and state.stop.phase in [:quit, :grace], do: force_stop(state), else: state
  end

  defp force_stop(state),
    do: state |> disconnect({:error, "the instance was stopped"}) |> enter_phase(:grace, 0)

  @spec enter_phase(map(), phase(), non_neg_integer()) :: map()
  defp enter_phase(state, phase, grace_ms) do
    stop = %{state.stop | phase: phase, deadline: now() + grace_ms}
    schedule_sweep(%{state | stop: stop}, 0)
  end

  defp schedule_sweep(state, delay) do
    token = make_ref()
    Process.send_after(self(), {:sweep, token}, delay)
    put_in(state.stop.token, token)
  end

  defp sweep(%{launcher: nil} = state), do: put_in(state.stop.phase, :done)

  defp sweep(state) do
    %{launcher: launcher, stop: stop} = state
    group = group_alive?(launcher, state.os)
    strays = strays(state)
    alive = running_launcher?(launcher) || group || strays != []
    remaining = stop.deadline - now()

    cond do
      not alive ->
        put_in(state.stop.phase, :done)

      remaining > 0 ->
        schedule_sweep(state, min(remaining, @poll_ms))

      stop.phase == :grace ->
        signal_tree(state, group, strays, "TERM")
        enter_phase(state, :term, state.term_grace)

      stop.phase == :term ->
        signal_tree(state, group, strays, "KILL")
        enter_phase(state, :kill, state.term_grace)

      stop.phase == :kill ->
        IO.puts(
          :stderr,
          "minga-drive: instance in #{state.workspace} still has a process after SIGKILL"
        )

        put_in(state.stop.phase, :done)
    end
  end

  defp finish_stop(%{stop: %{phase: :done, waiters: waiters}, launch: launch} = state)
       when not is_tuple(launch) do
    if state.transcript, do: File.close(state.transcript)

    result =
      protect(fn ->
        try do
          preserve_logs!(state.workspace, state.out)
        after
          File.rm_rf!(state.workspace)
        end
      end)

    Enum.each(waiters, &GenServer.reply(&1, result))
    {:stop, :normal, state}
  end

  defp finish_stop(state), do: {:noreply, state}

  defp spawn_launcher!(state, cwd, env, executable, argv, logname) do
    log = Path.join(state.out, logname)
    # The OTP Unix port launcher creates a group with the Port's OS pid as its
    # leader. This shell only arranges the descriptors; exec keeps that pid, and
    # writing to the file directly lets OTP reap the leader even if an orphan
    # still holds the log open. Port env entries set to false remove inheritance.
    explicit = for {key, value} <- env, do: {String.to_charlist(key), String.to_charlist(value)}

    port_env =
      for {key, _} <- System.get_env(), not is_map_key(env, key), reduce: explicit do
        entries -> [{String.to_charlist(key), false} | entries]
      end

    # sh synthesizes these exports. Remove them unless the caller supplied them,
    # and restore any supplied values exactly before starting the actual command.
    shell_keys = ["PWD", "OLDPWD", "SHLVL", "_", "PATH", "IFS"]
    unset = Enum.flat_map(shell_keys, &["-u", &1])

    restore =
      for key <- shell_keys, Map.has_key?(env, key), do: key <> "=" <> Map.fetch!(env, key)

    # Wait for the owner to record the identity before a fast leader can exit.
    script = ~S'''
    run() { shift; exec /usr/bin/env "$@"; }
    IFS= read -r _ || exit 1
    umask 077
    run "$@" </dev/null >"$1" 2>&1
    '''

    # env treats operands containing '=' as assignments. A no-op nice(1) exec
    # preserves the PID and allows even a checkout path containing '='.
    command = ["/usr/bin/nice", "-n", "0", executable | argv]

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:cd, cwd},
        {:env, port_env},
        {:args, ["-c", script, "minga-drive", log | unset ++ restore ++ command]}
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    started = process_start(pid, state.os)
    true = Port.command(port, "\n")
    %{port: port, pid: pid, started: started, status: :running}
  end

  defp launcher_finished(state, status, result) do
    if state.external do
      {owner, ref, _monitor} = state.external
      # A build tool can exit successfully on TERM. Never start another step during teardown.
      send(owner, {ref, if(state.stop, do: {:error, @stopped}, else: result)})
    end

    state |> reply_to_exits(exit_problem(status)) |> put_in([:launcher, :status], status)
  end

  defp running_launcher?(%{status: :running}), do: true
  defp running_launcher?(_launcher), do: false

  defp reply_to_exits(state, result) do
    for {_token, {from, timer}} <- state.exits do
      Process.cancel_timer(timer)
      GenServer.reply(from, result)
    end

    %{state | exits: %{}}
  end

  defp exit_problem(0), do: nil
  defp exit_problem(:running), do: "the instance was stopped"
  defp exit_problem({:port_error, reason}), do: "the launcher's port failed: #{inspect(reason)}"
  defp exit_problem(status), do: "the app exited with status #{status}"

  defp preserve_logs!(workspace, out) do
    profile = Path.join(workspace, "profile")

    case File.lstat(profile) do
      {:ok, %File.Stat{type: :directory}} -> copy_logs!(profile, Path.join(out, "profile-logs"))
      _absent -> :ok
    end

    :ok
  end

  defp copy_logs!(source, target) do
    for name <- File.ls!(source) do
      child = Path.join(source, name)

      case File.lstat!(child).type do
        :directory ->
          copy_logs!(child, Path.join(target, name))

        :regular ->
          if String.ends_with?(name, ".log") do
            File.mkdir_p!(target)
            File.cp!(child, Path.join(target, name))
          end

        _other ->
          :ok
      end
    end
  end

  defp write_note!(nil, _entry), do: :ok

  defp write_note!(transcript, entry) do
    case :file.write(transcript, [JSON.encode_to_iodata!(entry), "\n"]) do
      :ok ->
        :ok

      {:error, reason} ->
        raise File.Error,
          action: "write driver transcript",
          reason: reason,
          path: "transcript.jsonl"
    end
  end

  defp peer_identity(socket, os) do
    {level, option, bytes} = if os == {:unix, :darwin}, do: {0, 2, 4}, else: {1, 17, 12}
    own_pid = String.to_integer(System.pid())

    case :inet.getopts(socket, [{:raw, level, option, bytes}]) do
      {:ok, [{:raw, ^level, ^option, <<pid::signed-native-32, _::binary>>}]}
      when pid > 1 and pid != own_pid ->
        if started = process_start(pid, os), do: {pid, started}

      _unsupported ->
        nil
    end
  end

  defp process_start(pid, {:unix, :darwin}) do
    case System.cmd("/bin/ps", ["-o", "state=,lstart=", "-p", Integer.to_string(pid)],
           env: [{"LC_ALL", "C"}],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        case String.split(output, ~r/\s+/, trim: true, parts: 2) do
          [<<"Z", _::binary>>, _started] -> nil
          [_state, started] -> started |> String.split() |> Enum.join(" ")
          _gone -> nil
        end

      _gone ->
        nil
    end
  end

  defp process_start(pid, {:unix, :linux}) do
    # The command (field 2) may contain spaces or parentheses. The fields
    # after its last closing parenthesis start with state; starttime is field 22.
    with {:ok, stat} <- File.read("/proc/#{pid}/stat"),
         [_, rest] <- Regex.run(~r/^.*\) (.*)$/s, stat),
         [status | fields] when status != "Z" <- String.split(rest),
         started when is_binary(started) <- Enum.at(fields, 18) do
      started
    else
      _gone -> nil
    end
  end

  @spec strays(map()) :: [identity()]
  defp strays(state) do
    own_pid = String.to_integer(System.pid())
    known = if state.app, do: %{elem(state.app, 0) => elem(state.app, 1)}, else: %{}

    state.socket_path
    |> socket_identities(state.os)
    |> Enum.reduce(known, fn {pid, started}, found ->
      if pid > 1 and pid != own_pid and pid != state.launcher.pid,
        do: Map.put_new(found, pid, started),
        else: found
    end)
    |> Enum.filter(fn {pid, started} -> process_start(pid, state.os) == started end)
  end

  defp socket_identities(socket_path, {:unix, :darwin}) do
    token = " MINGA_DRIVER_SOCKET=" <> socket_path <> " "

    # Match the environment and start time from one ps row, not a second query
    # which might already describe a process that reused the original PID.
    case System.cmd("/bin/ps", ["-xwwE", "-o", "pid=,state=,lstart=,command="],
           env: [{"LC_ALL", "C"}],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        for line <- :binary.split(output, "\n", [:global]),
            :binary.match(line <> " ", token) != :nomatch,
            [pid, <<status, _::binary>>, weekday, month, day, time, year, _command] <-
              [String.split(line, ~r/\s+/, trim: true, parts: 8)],
            status != ?Z,
            {pid, ""} <- [Integer.parse(pid)],
            do: {pid, Enum.join([weekday, month, day, time, year], " ")}

      _unavailable ->
        []
    end
  end

  defp socket_identities(socket_path, {:unix, :linux} = os) do
    token = "MINGA_DRIVER_SOCKET=" <> socket_path

    for path <- Path.wildcard("/proc/[0-9]*/environ"),
        pid = path |> Path.dirname() |> Path.basename() |> String.to_integer(),
        started = process_start(pid, os),
        started != nil,
        {:ok, env} <- [File.read(path)],
        token in :binary.split(env, <<0>>, [:global]),
        do: {pid, started}
  end

  defp group_alive?(launcher, os) do
    case process_start(launcher.pid, os) do
      nil -> orphan_group_alive?(launcher.pid)
      started when started == launcher.started -> signal_os("0", -launcher.pid)
      _reused -> false
    end
  end

  defp orphan_group_alive?(pgid) do
    group_id = Integer.to_string(pgid)
    # kill(-pgid, 0) may recognize a group containing only zombies; none of
    # them can hold files open or respond to a signal.
    case System.cmd("/bin/ps", ["-A", "-o", "pgid=,stat="], stderr_to_stdout: true) do
      {rows, 0} ->
        rows
        |> String.split("\n", trim: true)
        |> Enum.any?(fn row ->
          case String.split(row) do
            [_group, <<"Z", _::binary>>] -> false
            [group, _status] -> group == group_id
            _invalid -> false
          end
        end)

      _unavailable ->
        signal_os("0", -pgid)
    end
  end

  defp signal_tree(state, group, strays, signal) do
    for {pid, started} <- strays,
        process_start(pid, state.os) == started,
        do: signal_os(signal, pid)

    if group and group_alive?(state.launcher, state.os),
      do: signal_os(signal, -state.launcher.pid)

    :ok
  end

  defp signal_os(signal, pid) do
    {_output, status} =
      System.cmd("/bin/kill", ["-#{signal}", "--", Integer.to_string(pid)],
        stderr_to_stdout: true
      )

    status == 0
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp seconds(ms) do
    whole = div(ms, 1_000)

    case rem(ms, 1_000) do
      500 -> whole + rem(whole, 2)
      remainder when remainder > 500 -> whole + 1
      _remainder -> whole
    end
  end

  defp call(pid, message, stopped \\ {:error, "the instance was stopped"}) do
    GenServer.call(pid, message, :infinity)
  catch
    :exit, {reason, {GenServer, :call, _args}} when reason in [:noproc, :normal] -> stopped
  end

  @spec protect((-> term())) :: result()
  defp protect(operation) do
    {:ok, operation.()}
  rescue
    error -> {:raised, error, __STACKTRACE__}
  end

  defp unwrap!({:ok, value}), do: value
  defp unwrap!({:error, message}), do: raise(RuntimeError, message)
  defp unwrap!({:raised, error, stack}), do: reraise(error, stack)
end
