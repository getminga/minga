# Real editor and native Go frontend, isolated test profile. No ExUnit or production edits.
["--", "tui", file, output, scenario, seconds, source_rows] = System.argv()
Code.require_file("probe.exs", __DIR__)
dir = Path.dirname(output)
startup_watchdog = BenchProbe.startup_watchdog(dir, 15_000)

for name <- ["XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME"] do
  System.put_env(name, System.fetch_env!("BENCH_" <> name))
end

Minga.SafeMode.put(false)
Application.put_env(:minga, :start_editor, true)
Application.put_env(:minga, :backend, :tui)
Application.put_env(:propcheck, :counter_examples, output <> ".ctex")
# config/test.exs selects the inert git backend; unlike mix test, mix run does
# not execute test_helper.exs. Initialize the documented ETS lifecycle here.
:ok = Minga.Git.Stub.ensure_table()
true = :ets.info(Minga.Git.Stub, :owner) == self()
:ok = Minga.CLI.prepare_startup([], {:terminal, Path.dirname(file)})
{:ok, _} = Application.ensure_all_started(:minga)
editor = Process.whereis(MingaEditor)
%{frontend: %{port_manager: manager}, render: %{renderer: renderer}} = :sys.get_state(editor, 5000)
send(startup_watchdog, {:stage, :frontend_handshake, %{editor: editor, renderer: renderer, manager: manager}})
:ok = MingaEditor.Frontend.Manager.subscribe(manager)
receive do
  {:minga_input, {:ready, 160, 50, _text_inset, _origin}} -> :ok
  {:minga_input, {:ready, width, height, _text_inset, _origin}} -> raise "unexpected PTY size #{width}x#{height}"
after
  5000 -> raise "no real frontend ready handshake"
end
# The first report can contain pending terminal probes. Wait for the final
# settled report event, not an arbitrary delay or the provisional report.
terminal_deadline = BenchProbe.now() + 5_000_000
await_terminal = fn recur ->
  receive do
    {:minga_input, {:terminal_report, report}} ->
      if MingaEditor.Frontend.TerminalReport.settled?(report),
        do: :ok,
        else: recur.(recur)
  after
    BenchProbe.remaining(terminal_deadline) -> raise "no settled terminal capability report"
  end
end
await_terminal.(await_terminal)
_ = GenServer.call(editor, :api_mode, 5000)
:ok = MingaEditor.open_file(editor, file)
%{workspace: %{buffers: %{active: buffer}}} = :sys.get_state(editor, 5000)
if Minga.Buffer.file_path(buffer) != file, do: raise("wrong active source file")
source_rows = String.to_integer(source_rows)
if Minga.Buffer.line_count(buffer) != source_rows + 1, do: raise("initial source row count mismatch")
send(startup_watchdog, {:stage, :fixture_setup, %{buffer: buffer}})

bench = Path.join(__DIR__, "run_buffer_live_remote.exs")
binding = [scenario: scenario, hz: 30, seconds: String.to_integer(seconds), source_rows: source_rows, mid: div(source_rows + 1, 5), startup_watchdog: startup_watchdog, manager: manager]
{result, _} = Code.eval_string(File.read!(bench), binding, file: bench)
if result.frames_acknowledged == 0 or result.writes == 0, do: raise("no measured frontend acknowledgements or writes")
File.write!(output, JSON.encode!(Map.put(result, :frontend, "tui")))
