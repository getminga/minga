alias Minga.API
alias Minga.Buffer
alias Minga.Events

Application.load(:minga)

Application.put_all_env(
  propcheck: [counter_examples: Path.expand("propcheck.ctex")],
  minga: [
    start_editor: false,
    agent_catalog_preload: false,
    agent_model_discovery_network: false,
    load_extensions: false,
    infer_startup_project_root: false,
    git_module: Minga.Git.Stub
  ]
)

Minga.Git.Stub.ensure_table()
{:ok, _} = Application.ensure_all_started(:minga)

{:ok, _} =
  MingaEditor.GenerationSupervisor.start_editor_generation_link(
    name: MingaEditor,
    backend: :headless,
    rendering: :disabled,
    editing_model: :vim,
    parser_manager: nil,
    port_manager: nil,
    suppress_tool_prompts: true
  )

:ok = Events.subscribe(:log_message)

run_example = fn ->
  for <<key <- " :count_nonblank\r">> do
    send(Process.whereis(MingaEditor), {:minga_input, {:key_press, key, 0}})
    :sys.get_state(MingaEditor)
  end
end

expect_message = fn text ->
  receive do
    {:minga_event, :log_message, %Events.LogMessageEvent{text: ^text}} -> :ok
  after
    5_000 -> raise "missing command message #{inspect(text)}"
  end
end

test = self()

# Register through the config macro and hold the task before it reads.
import Minga.Config, only: [command: 3]

command(:hold_snapshot, "Hold a command input", fn input ->
  send(test, {:started, self()})

  receive do
    :read -> send(test, {:captured, API.content(input)})
  end
end)

hold_snapshot = fn ->
  :ok = API.execute(:hold_snapshot)

  receive do
    {:started, pid} -> pid
  after
    5_000 -> raise "snapshot callback was never started"
  end
end

expect_capture = fn pid, result ->
  send(pid, :read)

  receive do
    {:captured, ^result} -> :ok
  after
    5_000 -> raise "missing captured result #{inspect(result)}"
  end
end

run_example.()
expect_message.("No active buffer")
empty_task = hold_snapshot.()

original = "alpha\n\n  \nbeta\n"
file_a = Path.expand("a.txt")
File.write!(file_a, original)
:ok = API.open(file_a)
expect_capture.(empty_task, {:error, :no_buffer})

run_example.()
expect_message.("Nonblank lines: 2")

{:ok, buffer_a} = GenServer.call(MingaEditor, :api_active_buffer)
{:ok, 0} = Buffer.set_option(buffer_a, :auto_save_delay_ms, 0)
:ok = API.move_to(4, 0)
:ok = Buffer.insert_text(buffer_a, "gamma\n")
captured_text = original <> "gamma\n"
{:ok, ^captured_text} = API.content()

run_example.()
expect_message.("Nonblank lines: 3")

held_task = hold_snapshot.()
:ok = Buffer.insert_text(buffer_a, "delta\n")
file_b = Path.expand("b.txt")
File.write!(file_b, "other\n")
:ok = API.open(file_b)
{:ok, "other\n"} = API.content()
expect_capture.(held_task, {:ok, captured_text})

^original = File.read!(file_a)

IO.puts(
  "Verified no active buffer, 2 and 3 nonblank lines, captured text and unchanged disk bytes"
)
