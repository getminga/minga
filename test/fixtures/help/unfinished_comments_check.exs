alias Minga.API
alias Minga.Buffer
alias MingaEditor.FocusOwner
alias MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow, as: Drawer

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

editor = Process.whereis(MingaEditor)
tester = self()

:ok =
  :sys.install(
    editor,
    {fn
       state, {:in, {_monitor, {:command_findings, _id, result}}}, _name ->
         send(tester, {:command_findings, result})
         state

       state, _event, _name ->
         state
     end, nil}
  )

file = Path.expand("review.txt")
original = "one\ntwo\n雪 TODO\nfour\nfive\n雪 TODO\n"
File.write!(file, original)
:ok = API.open(file)
{:ok, buffer} = GenServer.call(editor, :api_active_buffer)
{:ok, 0} = Buffer.set_option(buffer, :auto_save_delay_ms, 0)
:ok = API.move_to(0, 0)
:ok = Buffer.insert_text(buffer, "unsaved\n")

for <<key <- " :unfinished_comments\r">> do
  send(editor, {:minga_input, {:key_press, key, 0}})
end

receive do
  {:command_findings, {:ok, "Unfinished comments", [_, _]}} -> :ok
  {:command_findings, result} -> raise "unexpected result #{inspect(result)}"
after
  5_000 -> raise "the command from Help never finished"
end

state = :sys.get_state(editor)
{{first, "TODO"}, {second, "TODO"}} = state.interaction.quickfix.labels
"review.txt:4" = Path.basename(first)
"review.txt:7" = Path.basename(second)
:quickfix = FocusOwner.derive(state).surface

send(editor, {:minga_input, {:key_press, 13, 0}})
state = :sys.get_state(editor)
{3, 4} = Buffer.cursor(buffer)
false = Drawer.focused?(state)

send(
  editor,
  {:minga_input, {:gui_action, {:surface_action, 1, state.interaction.quickfix.id, "visit", 2}}}
)

state = :sys.get_state(editor)
{6, 4} = Buffer.cursor(buffer)
1 = state.interaction.quickfix.current
^original = File.read!(file)

IO.puts("Verified Quickfix lines 4 and 7, exact multibyte column, unchanged disk bytes")
