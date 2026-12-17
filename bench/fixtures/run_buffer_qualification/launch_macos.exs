# Native AppKit adaptation only. Workload, telemetry, and scalar watchdog are identical to Linux.
["--", "gui", file, output, scenario, seconds, source_rows] = System.argv()
Code.require_file("probe.exs", __DIR__)
dir = Path.dirname(output)
startup_watchdog = BenchProbe.startup_watchdog(dir, 15_000)

for name <- ["XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME"] do
  System.put_env(name, System.fetch_env!("BENCH_" <> name))
end

if :os.type() != {:unix, :darwin}, do: raise("native benchmark is macOS-only")
if not Minga.CLI.source_profile_env?(System.get_env()), do: raise("private native development profile required")
renderer_path = System.fetch_env!("MINGA_GUI_RENDERER")
socket_path = System.fetch_env!("MINGA_DRIVER_SOCKET")
if byte_size(socket_path) >= 104 or File.exists?(socket_path), do: raise("driver requires a fresh private short Unix socket")

Minga.SafeMode.put(false)
Application.put_env(:minga, :start_editor, true)
Application.put_env(:minga, :backend, :gui)
Application.put_env(:minga, :port_mode, :spawn)
Application.put_env(:propcheck, :counter_examples, output <> ".ctex")
if Application.get_env(:minga, :git_module) != Minga.Git.Stub or
     Application.get_env(:minga, :test_provider_module) != Minga.Test.StubProvider or
     Application.get_env(:minga, :agent_model_discovery_network) != false or
     Application.get_env(:minga, :agent_catalog_preload) != false or
     Application.get_env(:minga, :load_extensions) != false,
  do: raise("hermetic test backend/provider configuration required")
# mix run does not load test_helper.exs; the launcher must own this ETS table.
:ok = Minga.Git.Stub.ensure_table()
true = :ets.info(Minga.Git.Stub, :owner) == self()
:ok = Minga.CLI.prepare_startup([], {:terminal, Path.dirname(file)})
{:ok, _} = Application.ensure_all_started(:minga)
editor = Process.whereis(MingaEditor)
%{frontend: %{port_manager: manager}, render: %{renderer: renderer}} = :sys.get_state(editor, 5000)
send(startup_watchdog, {:stage, :frontend_handshake, %{editor: editor, renderer: renderer, manager: manager}})

# The BEAM owns this actual native executable port, not an embedded-core app or proxy.
port = case :sys.get_state(manager, 5000) do
  %{port_mode: :spawn, renderer_path: ^renderer_path, port: port} when is_port(port) -> port
  _ ->
    BenchProbe.diagnostic(Path.join(dir, "native-port-unavailable.json"), %{reason: :no_expected_spawn_port, manager: BenchProbe.process(manager)})
    raise "frontend is not the expected native spawn port"
end
native_pid = case Port.info(port, :os_pid) do
  {:os_pid, pid} when is_integer(pid) and pid > 1 -> pid
  _ ->
    BenchProbe.diagnostic(Path.join(dir, "native-port-unavailable.json"), %{reason: :port_has_no_os_pid, manager: BenchProbe.process(manager)})
    raise "native port has no live OS PID"
end
# Port.info proves the owned spawn identity, not that dyld/AppKit has run.
# Publish this scalar immediately, before any visibility or readiness probe.
BenchProbe.diagnostic(Path.join(dir, "native-port.json"), %{pid: native_pid, executable: renderer_path, port_mode: :spawn, beam_pid: System.pid()})
spawn(fn ->
  ref = :erlang.monitor(:port, port)
  receive do
    {:DOWN, ^ref, :port, ^port, reason} ->
      BenchProbe.diagnostic(Path.join(dir, "native-port-down.json"), %{pid: native_pid, reason: if(is_atom(reason), do: reason, else: :non_atom), at_us: BenchProbe.now()})
  end
end)
:ok = MingaEditor.Frontend.Manager.subscribe(manager)
ps = try do
  {message, status} = System.cmd("/bin/ps", ["-o", "lstart=", "-p", Integer.to_string(native_pid)], stderr_to_stdout: true)
  %{status: status, output: String.slice(String.trim(message), 0, 240)}
rescue
  error -> %{error: error.__struct__ |> Atom.to_string()}
end
BenchProbe.diagnostic(Path.join(dir, "native-port-ps.json"), ps)
# Only wait for the private parent's atomic libproc identity receipt. Never
# require sandboxed ps visibility and never poll production state here.
send(startup_watchdog, {:stage, :external_owned_pid_identity, %{}})
identity_deadline = BenchProbe.now() + 3_000_000
await_identity = fn recur ->
  case File.read(Path.join(dir, "native-external-identity.json")) do
    {:ok, json} ->
      case JSON.decode!(json) do
        %{"state" => "verified", "identity" => %{"pid" => ^native_pid, "executable" => ^renderer_path}} -> :ok
        _ -> raise "parent could not verify the actual owned native process identity"
      end
    {:error, :enoent} ->
      if BenchProbe.now() >= identity_deadline, do: raise("external owned PID receipt deadline")
      Process.sleep(20)
      recur.(recur)
    {:error, _} -> raise "external owned PID receipt unreadable"
  end
end
await_identity.(await_identity)
send(startup_watchdog, {:stage, :native_ready_handshake, %{}})
{ready_cols, ready_rows} = receive do
  {:minga_input, {:ready, cols, rows, _text_inset, _origin}} when cols > 0 and rows > 0 -> {cols, rows}
after
  5000 -> raise "no real native frontend ready handshake"
end
BenchProbe.diagnostic(Path.join(dir, "native-ready.json"), %{cols: ready_cols, rows: ready_rows, native_pid: native_pid})

# Record only actual grid notifications, not renderer state or ACK payloads.
# This separates pre-fixture grid changes from changes after the shared writer marker.
parent = self()
geometry_observer = spawn(fn ->
  :ok = MingaEditor.Frontend.Manager.subscribe(manager)
  send(parent, :geometry_observer_ready)
  loop = fn recur, events ->
    receive do
      {:minga_input, {:ready, cols, rows, _text_inset, _origin}} ->
        recur.(recur, [{BenchProbe.now(), cols, rows} | events])
      {:minga_input, {:resize, cols, rows, _text_inset}} ->
        recur.(recur, [{BenchProbe.now(), cols, rows} | events])
      {:finish_geometry, caller} ->
        send(caller, {:native_geometry_events, Enum.reverse(events)})
      _ -> recur.(recur, events)
    end
  end
  loop.(loop, [])
end)
receive do
  :geometry_observer_ready -> :ok
after
  1000 -> raise "native geometry subscription failed"
end

# Native reports no terminal capability event. The private debug driver verifies
# prohibited activation, optionally resizes this one parked window, then waits
# for a real presented frame. It never uses global pointer, focus, or AX grants.
send(startup_watchdog, {:stage, :native_background_geometry, %{}})
python = System.fetch_env!("BENCH_PYTHON")
driver = Path.join(__DIR__, "driver_probe.py")
probe = fn args ->
  case System.cmd(python, [driver | args], stderr_to_stdout: true) do
    {json, 0} -> JSON.decode!(json)
    {detail, code} -> raise "private native driver failed (#{code}): #{String.slice(detail, 0, 300)}"
  end
end
before = probe.(["before", socket_path, Integer.to_string(native_pid), "--cols", Integer.to_string(ready_cols), "--rows", Integer.to_string(ready_rows), "--size", System.fetch_env!("BENCH_NATIVE_SIZE")])
_ = GenServer.call(editor, :api_mode, 5000)
{grid_cols, grid_rows} = MingaEditor.Frontend.Manager.terminal_size(manager)
if grid_cols <= 0 or grid_rows <= 0, do: raise("invalid native grid after driver phase")
BenchProbe.diagnostic(Path.join(dir, "native-startup.json"), %{ready: %{cols: ready_cols, rows: ready_rows}, effective_grid: %{cols: grid_cols, rows: grid_rows}, driver: before})

if System.get_env("BENCH_STARTUP_ONLY") == "1" do
  # No file open, no fixture evaluation, no writers. Verify the driver's
  # presented-frame barrier against the real frame_applied event from Manager.
  %{"frameSeq" => presented_seq} = before["wait_frame"]
  ack_deadline = BenchProbe.now() + 2_000_000
  await_ack = fn recur ->
    receive do
      {:minga_input, {:frame_applied, generation, ^presented_seq}} -> {generation, presented_seq}
      {:minga_input, {:frame_applied, _, _}} -> recur.(recur)
    after
      BenchProbe.remaining(ack_deadline) -> raise "no matching committed ACK for driver-presented frame"
    end
  end
  {generation, seq} = await_ack.(await_ack)
  true = GenServer.call(manager, :ready?, 1000)
  _ = GenServer.call(editor, :api_mode, 1000)
  {committed_generation, committed_seq} = GenServer.call(renderer, :acknowledgement_state, 1000)
  idle = not GenServer.call(renderer, :rendering?, 1000)
  if committed_generation != generation or committed_seq < seq or not idle,
    do: raise("native startup did not reach a committed idle frame")
  BenchProbe.diagnostic(Path.join(dir, "native-diagnostic.json"), %{startup_only: true, writes: 0, pid: native_pid, actual_ack_generation: generation, actual_ack_seq: seq, renderer_ack_seq: committed_seq, renderer_idle: idle, actual_grid: %{cols: grid_cols, rows: grid_rows}, driver_background_verified: true})
  BenchProbe.stop_startup(startup_watchdog)
  :ok = Application.stop(:minga)
  System.halt(0)
end

:ok = MingaEditor.open_file(editor, file)
%{workspace: %{buffers: %{active: buffer}, windows: %{active: run_window}}} = :sys.get_state(editor, 5000)
if Minga.Buffer.file_path(buffer) != file, do: raise("wrong active source file")
source_rows = String.to_integer(source_rows)
if Minga.Buffer.line_count(buffer) != source_rows + 1, do: raise("initial source row count mismatch")
send(startup_watchdog, {:stage, :fixture_setup, %{buffer: buffer}})

# Byte-for-byte authoritative fixture: explicit wrap=false, acknowledged source
# residence, folds/split, exact post-setup resident/idle/ack, and 500ms measured
# progress watchdog. No driver actions during the workload.
bench = Path.join(__DIR__, "run_buffer_live_remote.exs")
binding = [scenario: scenario, hz: 30, seconds: String.to_integer(seconds), source_rows: source_rows, mid: div(source_rows + 1, 5), startup_watchdog: startup_watchdog, manager: manager]
{result, _} = Code.eval_string(File.read!(bench), binding, file: bench)
if result.frames_acknowledged == 0 or result.writes == 0, do: raise("no measured frontend acknowledgements or writes")
File.write!(output, JSON.encode!(Map.merge(result, %{frontend: "gui", native_frontend: "macos"})))
measurement_end = BenchProbe.now()
{end_cols, end_rows} = MingaEditor.Frontend.Manager.terminal_size(manager)
send(geometry_observer, {:finish_geometry, self()})
events = receive do
  {:native_geometry_events, events} -> events
after
  1000 -> raise "native geometry observer did not finish"
end
case Enum.find(Enum.reverse(events), fn {at, _, _} -> at <= result.measurement_started_us end) do
  {_, cols, rows} ->
    changes = Enum.count(events, fn {at, w, h} -> at >= result.measurement_started_us and at <= measurement_end and {w, h} != {cols, rows} end)
    BenchProbe.diagnostic(Path.join(dir, "native-measured-grid.json"), %{before: %{cols: cols, rows: rows}, after: %{cols: end_cols, rows: end_rows}, measured_grid_changes: changes, observed_geometry_events: length(events)})
  nil -> raise "no actual native grid observation before writers"
end

# Post-measurement observation only; the shared fixture has stopped its watchdog,
# confirmed final ACK and detached telemetry. Preserve measured output even if
# this separate observation fails. Report actual native grid and held pane.
post = probe.(["after", socket_path, Integer.to_string(native_pid), "--window-id", Integer.to_string(run_window)])
%{workspace: %{windows: %{map: windows}}} = :sys.get_state(editor, 5000)
window = Map.fetch!(windows, run_window)
{:buffer, ^buffer} = window.content
viewport = window.viewport
{final_cols, final_rows} = MingaEditor.Frontend.Manager.terminal_size(manager)
BenchProbe.diagnostic(Path.join(dir, "native-final-geometry.json"), %{ready: %{cols: ready_cols, rows: ready_rows}, initial_grid: %{cols: grid_cols, rows: grid_rows}, final_grid: %{cols: final_cols, rows: final_rows}, held_window_id: run_window, beam_viewport: %{top: viewport.top, rows: viewport.rows, cols: viewport.cols, reserved: viewport.reserved, left: viewport.left}, driver: post})
