defmodule Minga.Buffer.LiveEditsModelTest do
  # Keep observes the real Git worktree in a subprocess, even for a file outside a repo.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation.Receipt
  alias Minga.Test.TempDir
  alias MingaAgent.ArtifactQuota
  alias MingaAgent.ArtifactStore
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Revision
  alias MingaAgent.ToolRouter

  @events __MODULE__.Events
  @slots [{"cedar", "E\u0301桜庭"}, {"tulip", "海"}]
  @step "edit"

  setup_all do
    start_supervised!({Registry, keys: :duplicate, name: @events})
    :ok
  end

  setup do
    dir = TempDir.create!()
    root = Path.join(dir, "artifacts")
    quota = start_supervised!({ArtifactQuota, root: root, name: nil, synchronous: :off})

    store =
      start_supervised!(
        {ArtifactStore, root: root, quota: quota, session_id: "live-edits", synchronous: :off}
      )

    %{dir: dir, store: store, writers: start_supervised!(Task.Supervisor)}
  end

  property "live file edits agree with a reference model after each command", context do
    selectors = tuple({integer(0..255), integer(0..255), member_of(["x", "é", "界", "z"])})

    check all(choices <- list_of(selectors, min_length: 10, max_length: 28), max_runs: 40) do
      # Interpret each choice against the current model so the walk exercises enabled operations.
      run_trace(context, Enum.map(choices, &{:choose, &1}))
    end
  end

  test "a parked exact edit survives more typing but a parked whole-file edit does not",
       context do
    run_trace(context, [
      :agent_read,
      {:insert, 0, "é"},
      # Already stale on arrival: it must not even park.
      {:agent_propose_edit, 0, :edit},
      :agent_read,
      {:agent_propose_edit, 0, :edit},
      {:insert, 1, "x"},
      :save,
      {:accept_mark, 0},
      {:insert, 0, "界"},
      :agent_read,
      {:agent_propose_edit, 1, :replace},
      {:delete, 0},
      :save,
      :agent_read,
      {:agent_propose_edit, 1, :edit},
      :external_file_change,
      :undo,
      {:reject_mark, 1}
    ])
  end

  test "reviewing either Unicode replacement first preserves the other mark", context do
    for [first, second] <- [[0, 1], [1, 0]],
        left <- [:accept_mark, :reject_mark],
        right <- [:accept_mark, :reject_mark] do
      run_trace(context, [
        :agent_read,
        {:agent_propose_edit, 0, :edit},
        :agent_read,
        {:agent_propose_edit, 1, :edit},
        {left, first},
        {right, second}
      ])
    end
  end

  test "undo restores a content version without rewinding the change sequence", context do
    run_trace(context, [
      :agent_read,
      {:insert, 0, "é"},
      {:delete, 0},
      # Identical bytes alone do not make a read current.
      {:agent_propose_edit, 0, :edit},
      :undo,
      :undo,
      # The full file token refers to bytes and version, not to the change sequence.
      {:agent_propose_edit, 0, :edit},
      {:reject_mark, 0},
      {:insert, 1, "界"},
      :agent_read,
      {:agent_propose_edit, 1, :edit},
      # Returning to the saved version can release an actual parked writer without a save.
      :undo
    ])
  end

  defp run_trace(context, commands) do
    model = initial_model()
    name = "trace-#{System.unique_integer([:positive])}"
    path = Path.join(context.dir, name <> ".txt")
    File.write!(path, model.disk)

    buffer =
      start_supervised!(
        {Buffer,
         file_path: path, swap_dir: Path.join(context.dir, "swap"), events_registry: @events},
        id: name,
        restart: :temporary
      )

    try do
      for {option, value} <- [
            auto_save_delay_ms: 0,
            trim_trailing_whitespace: false,
            insert_final_newline: false,
            format_on_save: false
          ] do
        assert {:ok, ^value} = Buffer.set_option(buffer, option, value)
      end

      live = Map.merge(context, %{buffer: buffer, path: path, read: nil, writer: nil})
      assert_state(live, model, :open)

      {model, live} =
        commands
        |> Enum.with_index(1)
        |> Enum.reduce({model, live}, fn {command, index}, {model, live} ->
          compare_step(model, live, choose(model, command), index)
        end)

      if model.parked, do: compare_step(model, live, :save, length(commands) + 1)
    after
      stop_supervised!(name)
    end
  end

  defp compare_step(model, live, command, index) do
    {next, expected} = transition(model, command, index)
    {live, result} = execute(live, command, index)
    step = {index, command}
    assert result == expected, "command #{inspect(step)}"

    {next, live} =
      if next.parked && not dirty?(next) do
        {resolved, expected} = resume(next)

        assert receipt(Task.await(live.writer, wait_timeout())) == expected,
               "resuming at #{inspect(step)}"

        {resolved, %{live | writer: nil}}
      else
        {next, live}
      end

    assert_state(live, next, step)
    {next, live}
  end

  defp assert_state(live, model, step) do
    snapshot = Buffer.text_snapshot(live.buffer)

    assert {snapshot.file_path, snapshot.content, snapshot.version, snapshot.sequence} ==
             {live.path, content(model), model.version, model.sequence},
           "state after #{inspect(step)}"

    assert Buffer.dirty?(live.buffer) == dirty?(model), "dirty state after #{inspect(step)}"
    assert File.read!(live.path) == model.disk, "disk after #{inspect(step)}"

    pending = for {_slot, {task, :unreviewed}} <- model.marks, do: task
    assert Enum.sort(Buffer.pending_task_ids(live.buffer)) == Enum.sort(pending)

    for {{_, replacement}, slot} <- Enum.with_index(@slots) do
      row = slot + 2
      actual = Buffer.attribution_at(live.buffer, {row, 0}, snapshot.version)

      case Map.fetch(model.marks, slot) do
        {:ok, {task, status}} ->
          assert {{:minga, ^task}, {:minga, ^task, @step}, _, ^status} = actual

          assert_review_span(live.buffer, task, status, row, replacement)

        :error ->
          assert actual == nil
      end
    end
  end

  defp assert_review_span(buffer, task, :unreviewed, row, replacement) do
    span = {{row, 0}, {row, byte_size(replacement)}}
    assert {[{_, _, [^span], _}], _, _} = Buffer.task_review_entries(buffer, task)
  end

  defp assert_review_span(buffer, task, :kept, _row, _replacement) do
    assert {[], nil, _} = Buffer.task_review_entries(buffer, task)
  end

  # The model uses independent text lanes: a grapheme list for user edits, an outside
  # line, and two independently reviewable replacements. Its undo stack needs only
  # the previous user line, not patches, coordinates, or production provenance.
  defp initial_model do
    model = %{
      user: String.graphemes("mine"),
      outside: "outside",
      marks: %{},
      read: nil,
      parked: nil,
      undo: [],
      last_agent: nil,
      point: {:text, 0},
      version: 0,
      newest: 0,
      saved: 0,
      sequence: 0
    }

    Map.put(model, :disk, content(model))
  end

  defp choose(model, {:choose, {selector, offset, text}}) do
    insert = {:insert, rem(offset, length(model.user) + 1), text}
    delete = if model.user != [], do: [{:delete, rem(offset, length(model.user))}], else: []
    outside = if dirty?(model), do: [], else: [:external_file_change]

    proposals =
      if model.read && is_nil(model.parked) do
        for {_, slot} <- Enum.with_index(@slots),
            not Map.has_key?(model.marks, slot),
            kind <- [:edit, :replace],
            do: {:agent_propose_edit, slot, kind}
      else
        []
      end

    accepts = for {slot, {_, :unreviewed}} <- Enum.sort(model.marks), do: {:accept_mark, slot}
    rejects = for {:accept_mark, slot} <- accepts, not dirty?(model), do: {:reject_mark, slot}

    enabled =
      [insert, :save, :agent_read, :undo] ++ delete ++ outside ++ proposals ++ accepts ++ rejects

    Enum.at(enabled, rem(selector, length(enabled)))
  end

  defp choose(_model, command), do: command

  defp transition(model, {:insert, offset, text}, _index),
    do: {user_edit(model, List.insert_at(model.user, offset, text)), :ok}

  defp transition(model, {:delete, offset}, _index),
    do: {user_edit(model, List.delete_at(model.user, offset)), :ok}

  defp transition(model, :save, _index), do: {save(model), :ok}

  defp transition(model, :external_file_change, _index) do
    next = %{model | outside: model.outside <> "!", undo: [], last_agent: nil}
    {next |> change() |> save(), :reloaded}
  end

  defp transition(model, :agent_read, _index) do
    observation = {content(model), model.version}
    {%{model | read: observation}, observation}
  end

  defp transition(model, {:agent_propose_edit, slot, kind}, index) do
    {bytes, version} = model.read

    cond do
      {bytes, version} != {content(model), model.version} ->
        {model, {:error, :stale_revision}}

      dirty?(model) ->
        {%{model | parked: {slot, kind, task_id(index), bytes}}, :parked}

      true ->
        commit_agent(model, slot, task_id(index), false)
    end
  end

  defp transition(model, {:accept_mark, slot}, index) do
    {task, :unreviewed} = Map.fetch!(model.marks, slot)

    {%{
       model
       | marks: Map.put(model.marks, slot, {task, :kept}),
         point: {:keep, index},
         last_agent: nil
     }, :ok}
  end

  defp transition(model, {:reject_mark, slot}, _index) do
    {task, :unreviewed} = Map.fetch!(model.marks, slot)
    next = %{model | marks: Map.delete(model.marks, slot), last_agent: nil}

    next =
      case model.last_agent do
        {^task, before, point} when point == model.point -> rewind(next, before)
        _ -> change(next)
      end

    {save(next), :ok}
  end

  defp transition(%{undo: []} = model, :undo, _index), do: {model, :ok}

  defp transition(%{undo: [{user, before, point} | rest]} = model, :undo, _index) do
    next = %{model | user: user, undo: rest}
    next = if model.point == point, do: rewind(next, before), else: change(next)
    {next, :ok}
  end

  defp resume(%{parked: {slot, kind, task, bytes}} = model) do
    model = %{model | parked: nil}

    if kind == :replace and bytes != content(model),
      do: {model, {:error, :changed_while_waiting}},
      else: commit_agent(model, slot, task, true)
  end

  defp commit_agent(model, slot, task, waited?) do
    next = change(%{model | marks: Map.put(model.marks, slot, {task, :unreviewed})})
    next = save(%{next | last_agent: {task, {model.version, model.point}, next.point}})
    {next, {:written, content(model), next.disk, waited?}}
  end

  defp user_edit(model, user) do
    next = change(%{model | user: user})
    entry = {model.user, {model.version, model.point}, next.point}
    %{next | undo: [entry | model.undo]}
  end

  # Text versions can be restored; the sequence records every published change.
  # The logical history point also distinguishes Keep, which changes no bytes.
  defp change(model) do
    sequence = model.sequence + 1
    version = model.newest + 1
    %{model | point: {:text, sequence}, sequence: sequence, version: version, newest: version}
  end

  defp rewind(model, {version, point}),
    do: %{model | point: point, version: version, sequence: model.sequence + 1}

  defp dirty?(model), do: model.version != model.saved
  defp save(model), do: %{model | saved: model.version, disk: content(model)}

  defp content(model) do
    agent_lines =
      for {{before, after_text}, slot} <- Enum.with_index(@slots),
          do: if(Map.has_key?(model.marks, slot), do: after_text, else: before)

    Enum.join([Enum.join(model.user), model.outside | agent_lines], "\n") <> "\n"
  end

  defp execute(live, {:insert, offset, text}, _index) do
    :ok = Buffer.break_undo_coalescing(live.buffer)
    :ok = Buffer.move_to(live.buffer, user_position(live.buffer, offset))
    {live, Buffer.insert_text(live.buffer, text)}
  end

  defp execute(live, {:delete, offset}, _index) do
    :ok = Buffer.break_undo_coalescing(live.buffer)
    :ok = Buffer.move_to(live.buffer, user_position(live.buffer, offset))
    {live, Buffer.delete_at(live.buffer)}
  end

  defp execute(live, :save, _index), do: {live, Buffer.save(live.buffer)}
  defp execute(live, :undo, _index), do: {live, Buffer.undo(live.buffer)}

  defp execute(live, :external_file_change, _index) do
    lines = live.path |> File.read!() |> String.split("\n")
    File.write!(live.path, Enum.join(List.update_at(lines, 1, &(&1 <> "!")), "\n"))
    {live, Buffer.reconcile_disk_change(live.buffer, live.path, :native)}
  end

  defp execute(live, :agent_read, index) do
    key = {:delivery, Path.basename(live.path), Integer.to_string(index)}

    assert {:ok, %Output{view: bytes, capture: :complete, revision: revision}} =
             ToolRouter.capture_file(ToolRouter.context(), live.path, live.store, key)

    assert Revision.full_source?(revision)
    assert {revision.source_kind, revision.source_id} == {:buffer, live.path}
    {%{live | read: {bytes, Revision.token(revision)}}, {bytes, revision.generation}}
  end

  defp execute(live, {:agent_propose_edit, slot, kind}, index) do
    {bytes, token} = live.read
    {old, new} = Enum.at(@slots, slot)

    operation =
      if kind == :edit,
        do: {:edit, [{old, new}]},
        else: {:replace, String.replace(bytes, old, new)}

    owner = self()

    call =
      Task.Supervisor.async_nolink(live.writers, fn ->
        Buffer.conditional_mutate(
          live.buffer,
          token,
          operation,
          {:buffer, live.path},
          EditSource.minga(task_id(index), @step),
          on_wait: fn _ -> send(owner, {:parked, self()}) end
        )
      end)

    %Task{pid: pid, ref: ref} = call

    # on_wait runs only after the buffer has admitted and parked the request.
    # The test can now edit the same buffer while the writer's call is outstanding.
    receive do
      {:parked, ^pid} ->
        {%{live | writer: call}, :parked}

      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        {live, receipt(result)}

      {:DOWN, ^ref, :process, ^pid, reason} ->
        flunk("writer exited: #{inspect(reason)}")
    after
      wait_timeout() -> flunk("writer did not complete or park")
    end
  end

  defp execute(live, {decision, slot}, _index) when decision in [:accept_mark, :reject_mark] do
    point = Buffer.byte_offset_for_line(live.buffer, slot + 2)
    assert {:ok, target, _, 1} = Buffer.prepare_review(live.buffer, {:at_byte, point})

    case decision do
      :accept_mark -> assert :ok = Buffer.decide_review(live.buffer, target, :keep)
      :reject_mark -> assert {:ok, [_]} = Buffer.decide_review(live.buffer, target, :reject)
    end

    {live, :ok}
  end

  defp user_position(buffer, offset) do
    [first] = Buffer.lines(buffer, 0, 1)
    {0, byte_size(String.slice(first, 0, offset))}
  end

  defp task_id(index), do: "proposal-#{index}"

  defp receipt({:ok, %Receipt{before: before, after: after_text, waited?: waited?}}),
    do: {:written, before, after_text, waited?}

  defp receipt({:error, _} = error), do: error
  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
