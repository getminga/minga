defmodule MingaEditor.CommandFindingsTest do
  use ExUnit.Case, async: false

  import Minga.Config, only: [command: 3]

  alias Minga.API
  alias Minga.Buffer
  alias Minga.Command.Registry
  alias MingaEditor.Commands
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.Router
  alias MingaEditor.QuickfixWorkflow
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.ResultList
  alias MingaEditor.ResultListWorkflow
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow, as: Drawer
  alias MingaEditor.Window

  @rows [%{line: 1, column: 4, message: "TODO"}, %{line: 3, column: 4, message: "TODO"}]

  setup do
    on_exit(fn -> Registry.unregister(Registry, :command_findings_test) end)

    state =
      TestHelpers.base_state(content: "header\n雪 TODO\nspacer\n雪 TODO\n", rendering: :disabled)

    %{state: state, buffer: state.workspace.buffers.active}
  end

  test "preserves order and duplicates, with one-based rows and exact UTF-8 byte columns", ctx do
    command(:command_findings_test, "Check unfinished comments", fn input ->
      with {:ok, "header\n雪 TODO\nspacer\n雪 TODO\n"} <- API.content(input) do
        API.findings(input, "Unfinished comments", [
          %{line: 1, column: 4, message: "TODO"},
          %{line: 3, column: 4, message: "TODO"}
        ])
      end
    end)

    state = ctx.state |> Commands.execute(:command_findings_test) |> receive_result()
    assert state.interaction.quickfix.labels == {{"[no file]:2", "TODO"}, {"[no file]:4", "TODO"}}
    assert Drawer.focused?(state)

    window = SessionState.active_window_struct(state.workspace)
    detached = %{window | scroll_detach_cursor: {0, 0}}

    state = %{
      state
      | workspace: SessionState.replace_window(state.workspace, window.id, detached)
    }

    state = Router.route_key(state, 13, 0)
    assert Buffer.cursor(ctx.buffer) == {1, 4}
    visited = SessionState.active_window_struct(state.workspace)
    assert Window.authoritative_scroll_seq(visited) > Window.authoritative_scroll_seq(detached)
    assert visited.scroll_detach_cursor == nil

    state = click(state, 2)
    assert Buffer.cursor(ctx.buffer) == {3, 4}
    assert state.interaction.quickfix.current == 1

    state = QuickfixWorkflow.step(state, :next)
    assert Buffer.cursor(ctx.buffer) == {1, 4}
    QuickfixWorkflow.step(state, :previous)
    assert Buffer.cursor(ctx.buffer) == {3, 4}
  end

  test "a failed scan preserves its preceding rows and a successful empty scan clears them",
       ctx do
    register_barrier()
    {state, worker} = start_scan(ctx.state)
    state = finish(state, worker, "Prior check", @rows)
    prior_list = state.interaction.quickfix
    [first, second] = @rows

    for {reply, reason} <- [
          {{:return, :ok}, nil},
          {{:return, {:error, "could not parse"}}, "could not parse"},
          {{:raise, "callback raised"}, "callback raised"},
          {{:findings, " ", @rows}, "title"},
          {{:findings, "Bad point", [first, second, %{line: 1, column: 1, message: "bad"}]},
           "row 3"},
          {{:findings, "Bad point", [%{line: 99, column: 0, message: "bad"}]}, "position"},
          {{:findings, "Bad label", [%{line: 0, column: 0, message: "bad\nlabel"}]}, "message"},
          {{:findings, "Injected destination", [Map.put(hd(@rows), :path, "elsewhere")]},
           "fields"}
        ] do
      {awaiting, worker} = start_scan(state)
      send(worker, reply)
      next = receive_result(awaiting)
      assert next.interaction.quickfix == prior_list
      if reason, do: assert(notice(next) =~ "failed" and notice(next) =~ reason)
    end

    {awaiting, worker} = start_scan(state)
    ref = awaiting.interaction.command_findings.task.ref
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed} = down
    assert {:noreply, failed} = MingaEditor.handle_info(down, awaiting)
    assert failed.interaction.quickfix == prior_list
    assert notice(failed) =~ "the worker stopped"
    assert failed.interaction.command_findings == nil

    {awaiting, worker} = start_scan(state)
    empty = finish(awaiting, worker, "Empty check", [])
    assert empty.interaction.quickfix.labels == {}
    assert empty.interaction.quickfix.id != prior_list.id
    assert notice(empty) =~ "Empty check: 0 findings"
    refute Drawer.focused?(empty)
  end

  test "the latest dispatch wins when overlapping scans finish in either order", ctx do
    register_barrier()

    for first_to_finish <- [:older, :newer] do
      {older, old_worker} = start_scan(ctx.state)
      {newer, new_worker} = start_scan(older)

      final =
        case first_to_finish do
          :older ->
            state = finish_retired(newer, older, old_worker)
            assert state == newer
            finish(state, new_worker, "Newest check", @rows)

          :newer ->
            current = finish(newer, new_worker, "Newest check", @rows)
            assert finish_retired(current, older, old_worker) == current
            current
        end

      assert final.interaction.command_findings == nil
      assert final.interaction.quickfix.origin =~ "Newest check"
      assert Drawer.focused?(final)
      assert Buffer.cursor(ctx.buffer) == {0, 0}
    end
  end

  @tag :tmp_dir
  test "the picker can replace the shared list while a scan is pending", %{
    state: state,
    tmp_dir: dir
  } do
    register_barrier()
    {state, worker} = start_scan(state)
    path = Path.join(dir, "picker.txt")
    File.write!(path, "foo\nbar\n")
    list = ResultList.new(:locations, "Picker locations", [{{path, {1, 1}, :file}, "bar"}])
    picker = ResultListWorkflow.send_to_quickfix(state, list)

    final = finish(picker, worker, "Old check", @rows)
    assert final.interaction.quickfix == picker.interaction.quickfix
    assert Drawer.focused?(final)
    jumped = click(final, 1)
    assert Buffer.file_path(jumped.workspace.buffers.active) == path
    assert Buffer.cursor(jumped.workspace.buffers.active) == {1, 1}
  end

  test "an edit followed by undo retires the earlier revision before or after publication", ctx do
    register_barrier()
    {state, worker} = start_scan(ctx.state)
    original = Buffer.content(ctx.buffer)
    :ok = Buffer.insert_text(ctx.buffer, "changed ")
    Buffer.undo(ctx.buffer)
    assert Buffer.content(ctx.buffer) == original

    obsolete = finish(state, worker, "Old check", @rows)
    assert obsolete.interaction.quickfix.id == 0
    assert notice(obsolete) =~ "obsolete: the checked buffer changed"
    refute Drawer.focused?(obsolete)

    {state, worker} = start_scan(obsolete)
    published = finish(state, worker, "Fresh check", @rows)
    :ok = Buffer.insert_text(ctx.buffer, "changed again ")
    before = Buffer.cursor(ctx.buffer)
    clicked = click(published, 2)
    assert Buffer.cursor(ctx.buffer) == before
    assert clicked.workspace.windows == published.workspace.windows
    assert clicked.interaction.quickfix == published.interaction.quickfix
    assert Drawer.focused?(clicked)
    assert notice(clicked) =~ "finding is obsolete"

    stepped = QuickfixWorkflow.step(published, :previous)
    assert Buffer.cursor(ctx.buffer) == before
    assert notice(stepped) =~ "finding is obsolete"

    batched = QuickfixWorkflow.each(published, "normal x")
    assert Buffer.cursor(ctx.buffer) == before
    assert Buffer.content(ctx.buffer) == "changed again " <> original
    assert notice(batched) =~ "finding is obsolete"
  end

  test "replacement of the registration and an interrupt both retire a held result", ctx do
    register_barrier()
    {old, worker} = start_scan(ctx.state)
    register_barrier()
    rejected = finish(old, worker, "Replaced check", @rows)
    assert rejected.interaction.quickfix.id == 0
    assert notice(rejected) =~ "the command was replaced or removed"

    {awaiting, worker} = start_scan(rejected)
    interrupted = Router.route_key(awaiting, 7, 0)
    assert notice(interrupted) =~ "was interrupted"
    assert interrupted.interaction.command_findings == nil
    assert finish_retired(interrupted, awaiting, worker) == interrupted
  end

  test "a background completion leaves the new pane and its input alone", ctx do
    register_barrier()
    {state, worker} = start_scan(ctx.state)
    moved = state |> Commands.execute(:split_vertical) |> Commands.execute(:window_right)
    assert moved.workspace.windows.active != state.workspace.windows.active
    drafting = moved |> Router.route_key(?:, 0) |> Router.route_key(?x, 0)
    completed = finish(drafting, worker, "Background check", @rows)

    assert completed.workspace == drafting.workspace
    assert completed.shell_runtime.state.modal == drafting.shell_runtime.state.modal
    refute Drawer.focused?(completed)
    assert completed.interaction.quickfix.origin =~ "Background check"
    assert notice(completed) =~ "Background check: 2 findings"
  end

  test "returning to the original pane does not give a held scan the keyboard", ctx do
    register_barrier()
    split = Commands.execute(ctx.state, :split_vertical)
    assert split.interaction.ordered_input.focus == nil
    {awaiting, worker} = start_scan(split)
    original_pane = awaiting.workspace.windows.active
    from = {self(), make_ref()}

    assert {:reply, :ok, away} =
             MingaEditor.handle_call({:api_execute_command, :window_right}, from, awaiting)

    assert away.workspace.windows.active != original_pane

    assert {:reply, :ok, returned} =
             MingaEditor.handle_call({:api_execute_command, :window_left}, from, away)

    assert returned.workspace.windows.active == original_pane
    completed = finish(returned, worker, "Round trip check", @rows)
    assert completed.interaction.quickfix.origin =~ "Round trip check"
    assert completed.workspace == returned.workspace
    refute Drawer.focused?(completed)
  end

  test "an empty scan clears rows without closing a focused drawer during an input wait", ctx do
    register_barrier()
    {state, worker} = start_scan(ctx.state)
    shown = finish(state, worker, "Previous check", @rows)
    assert Drawer.focused?(shown)
    {pending, worker} = start_scan(shown)
    key = {:navigation, make_ref()}

    waiting =
      Ordered.admit(pending, {:key_press, ?d, 0}, fn _event, state ->
        Ordered.await(state, key, 30_000, fn state, _reason -> state end)
      end)

    queued = Ordered.admit(waiting, {:key_press, ?j, 0}, fn _event, state -> state end)
    completed = finish(queued, worker, "Empty check", [])

    assert completed.interaction.quickfix.labels == {}
    assert notice(completed) =~ "Empty check: 0 findings"
    assert Drawer.focused?(completed)
    assert completed.interaction.ordered_input == queued.interaction.ordered_input
    Ordered.invalidate_wait(completed, key)
  end

  @tag :tmp_dir
  test "renaming and reopening identical bytes cannot transfer an answer to another revision",
       ctx do
    alias MingaEditor.Handlers.BufferRegistry

    register_barrier()
    path = Path.join(ctx.tmp_dir, "checked.txt")
    File.write!(path, Buffer.content(ctx.buffer))
    state = BufferRegistry.open_path_in_focused_window(ctx.state, path)
    original_buffer = state.workspace.buffers.active
    on_exit(fn -> close_fixture_buffer(original_buffer) end)
    {pending, worker} = start_scan(state)
    renamed = Path.join(ctx.tmp_dir, "renamed.txt")
    assert :ok = Buffer.save_as(original_buffer, renamed)
    rejected = finish(pending, worker, "Old path", @rows)
    assert rejected.interaction.quickfix.id == 0
    assert notice(rejected) =~ "the checked buffer changed"

    {pending, worker} = start_scan(rejected)
    published = finish(pending, worker, "Renamed path", @rows)
    {pending, worker} = start_scan(published)
    assert {:ok, ^renamed} = close_fixture_buffer(original_buffer)
    reopened = BufferRegistry.open_path_in_focused_window(pending, renamed)
    new_buffer = reopened.workspace.buffers.active
    on_exit(fn -> close_fixture_buffer(new_buffer) end)
    assert new_buffer != original_buffer and Buffer.content(new_buffer) == File.read!(renamed)
    ignored = finish(reopened, worker, "Closed buffer", @rows)
    assert ignored.interaction.quickfix == published.interaction.quickfix
    assert notice(ignored) =~ "original pane no longer shows the checked buffer"
    clicked = click(ignored, 2)
    assert Buffer.cursor(new_buffer) == {0, 0}
    assert notice(clicked) =~ "finding is obsolete"
  end

  test "no-buffer input and a result from another invocation fail visibly", ctx do
    register_barrier()
    empty = TestHelpers.base_state(buffer: nil, rendering: :disabled)
    {waiting, worker} = start_scan(empty)
    assert_receive {:input, ^worker, input}
    assert API.content(input) == {:error, :no_buffer}
    failed = finish(waiting, worker, "No source", [])
    assert failed.interaction.quickfix.id == 0
    assert notice(failed) =~ "no active buffer"

    {waiting, worker} = start_scan(ctx.state)
    send(worker, {:return, API.findings(input, "Wrong input", @rows)})
    failed = receive_result(waiting)
    assert failed.interaction.quickfix.id == 0
    assert notice(failed) =~ "different command input"
  end

  test "published labels keep only their own bytes when the callback slices the source" do
    label = String.duplicate("unfinished ", 20) <> "comment"
    text = label <> "\n" <> String.duplicate("another line\n", 300)
    state = TestHelpers.base_state(content: text, rendering: :disabled)
    tester = self()

    command(:command_findings_test, "Check unfinished comments", fn input ->
      {:ok, source} = API.content(input)
      message = :binary.part(source, 0, byte_size(label))
      send(tester, {:original_label_storage, :binary.referenced_byte_size(message)})
      API.findings(input, message, [%{line: 0, column: 0, message: message}])
    end)

    state = Commands.execute(state, :command_findings_test)
    assert_receive {:original_label_storage, original_bytes}
    assert original_bytes > byte_size(label)

    assert_receive {_ref, {:command_findings, _id, {:ok, title, [%{message: published}]}}} =
                     completion

    assert title == label
    assert :binary.referenced_byte_size(title) == byte_size(label)
    assert :binary.referenced_byte_size(published) == byte_size(label)
    assert {:noreply, state} = MingaEditor.handle_info(completion, state)
    assert {{"[no file]:1", ^label}} = state.interaction.quickfix.labels
  end

  @tag :tmp_dir
  test "stale trial input cannot replace the list from a previous buffer", %{
    buffer: buffer,
    tmp_dir: dir
  } do
    alias Minga.LiveDefinition.{Admission, Artifact}

    {:ok, dir} = Minga.Project.Root.canonical_path(dir)
    unit = "Elixir.Minga.LiveDefinition.Units.FindingsReceipt"
    file = Path.join(dir, "trial.ex")
    declaration = Path.join(dir, "trial.review.json")

    File.write!(
      file,
      "defmodule Minga.LiveDefinition.Units.FindingsReceipt do\n  def check(_text), do: {:ok, \"Findings\", []}\nend\n"
    )

    File.write!(
      declaration,
      JSON.encode!(%{
        kind: "buffer_check",
        command: "trial_findings_receipt",
        description: "Check trial findings receipts",
        files: ["trial.ex"],
        modules: [unit],
        entry: [unit, "check", 1]
      })
    )

    {:ok, owner} =
      start_supervised(
        {Admission,
         name: nil,
         journal: {fn -> %{} end, fn _ -> :ok end},
         prepare: fn frozen ->
           {:ok, %Artifact{entry: {__MODULE__, :check}, modules: [], revision: frozen.revision}}
         end,
         install: fn _ -> :ok end,
         loaded?: fn _ -> true end,
         invoke: fn _artifact, _text -> {:ok, "Findings", []} end}
      )

    scope = %{editor: self(), session: self(), workspace: dir, origin: "Test"}
    assert {:ok, %{ref: ref}} = Admission.inspect_source(scope, declaration, owner)
    assert :ok = Admission.authorize(ref, owner)
    assert_receive {:live_definition_notice, "Active review check:" <> _}
    assert [offer] = Admission.offers(dir, owner)
    snapshot = Buffer.file_sync_revision(buffer)
    invocation = make_ref()
    assert {:ok, ticket} = Admission.reserve(offer, dir, invocation, owner)
    assert {:ok, "Findings", []} = Admission.run(ticket, "old", owner)
    assert :ok = Admission.commit_findings(ticket, invocation, 11, {buffer, snapshot}, owner)

    invocation = make_ref()
    assert {:ok, ticket} = Admission.reserve(offer, dir, invocation, owner)
    assert {:ok, "Findings", []} = Admission.run(ticket, "old", owner)
    assert :ok = Buffer.insert_text(buffer, "new edit")

    assert {:error, :obsolete_trial} =
             Admission.commit_findings(ticket, invocation, 12, {buffer, snapshot}, owner)

    assert Admission.current_list?(11, dir, owner)
    refute_receive {:live_definition_retired, 11}
  end

  defp register_barrier do
    tester = self()

    command(:command_findings_test, "Check unfinished comments", fn input ->
      send(tester, {:started, self()})
      send(tester, {:input, self(), input})

      receive do
        {:findings, title, rows} -> API.findings(input, title, rows)
        {:return, result} -> result
        {:raise, reason} -> raise reason
      after
        30_000 -> raise "test did not release callback"
      end
    end)
  end

  defp start_scan(state) do
    state = Commands.execute(state, :command_findings_test)
    assert_receive {:started, worker}
    {state, worker}
  end

  defp finish(state, worker, title, rows) do
    send(worker, {:findings, title, rows})
    receive_result(state)
  end

  defp finish_retired(state, retired, worker) do
    %{task: %Task{ref: ref}, id: id} = retired.interaction.command_findings
    monitor = Process.monitor(worker)
    send(worker, {:findings, "Retired check", @rows})
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}

    assert {:noreply, next} =
             MingaEditor.handle_info(
               {ref, {:command_findings, id, {:ok, "Retired check", @rows}}},
               state
             )

    next
  end

  defp click(state, row) do
    GuiActionHandler.dispatch(
      state,
      {:surface_action, 1, state.interaction.quickfix.id, "visit", row}
    )
  end

  defp notice(state), do: state.shell_runtime.state.notice.message

  defp close_fixture_buffer(buffer) do
    monitor = Process.monitor(buffer)
    result = Buffer.close_if_clean(buffer)
    assert match?({:ok, _path}, result) or result == :already_closed
    assert_receive {:DOWN, ^monitor, :process, ^buffer, _reason}
    result
  end

  defp receive_result(state) do
    assert_receive {ref, {:command_findings, _id, _}} = message
    assert is_reference(ref)
    assert {:noreply, state} = MingaEditor.handle_info(message, state)
    state
  end
end
