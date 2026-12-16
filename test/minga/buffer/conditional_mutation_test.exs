defmodule Minga.Buffer.ConditionalMutationTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation

  @source EditSource.minga("task-1", "call-1")

  describe "buffer conditional mutation" do
    setup do
      server = start_supervised!({Buffer, content: "one\ntwo\nthree"})
      %{server: server, identity: {:buffer, "/owned-file"}}
    end

    test "commits a whole ordered batch with one version increment", ctx do
      expected = revision(ctx)
      edits = [{"one", "first\nextra"}, {"three", "last"}]

      assert :ok = mutate(ctx, expected, {:edit, edits})
      assert Buffer.content_with_version(ctx.server) == {"first\nextra\ntwo\nlast", 1}
      assert Buffer.dirty?(ctx.server)
    end

    test "a failing middle edit discards the entire preparation", ctx do
      edits = [{"one", "ONE"}, {"missing", "TWO"}, {"three", "THREE"}]

      assert {:error, {:edit_failed, 2, :not_found}} =
               mutate(ctx, revision(ctx), {:edit, edits})

      assert Buffer.content_with_version(ctx.server) == {"one\ntwo\nthree", 0}
      refute Buffer.dirty?(ctx.server)
    end

    test "rejects ambiguous, overlapping, invalid and empty batches without mutation", ctx do
      for {edits, reason} <- [
            {[{"one", "two"}, {"two", "second"}], {:edit_failed, 2, :ambiguous_match}},
            {[{"one", "first"}, {"first", "again"}], {:edit_failed, 2, :overlapping_edit}},
            {[{"", ""}], {:edit_failed, 1, :empty_edit}},
            {[{"one", <<255>>}], {:edit_failed, 1, :invalid_text}},
            {[], :invalid_operation}
          ] do
        assert {:error, ^reason} = mutate(ctx, revision(ctx), {:edit, edits})
        assert Buffer.content_with_version(ctx.server) == {"one\ntwo\nthree", 0}
        refute Buffer.dirty?(ctx.server)
      end
    end

    test "rejects a duplicated original target", ctx do
      assert :ok = mutate(ctx, revision(ctx), {:replace, "same\nsame"})
      before = Buffer.content_with_version(ctx.server)

      assert {:error, {:edit_failed, 1, :ambiguous_match}} =
               mutate(ctx, revision(ctx), {:edit, [{"same", "different"}]})

      assert Buffer.content_with_version(ctx.server) == before
    end

    test "handles Unicode and empty whole-file content in bulk", ctx do
      assert :ok = mutate(ctx, revision(ctx), {:replace, "café 👩🏽‍💻\n茶"})

      assert :ok =
               mutate(ctx, revision(ctx), {:edit, [{"café", "☕"}, {"茶", "お茶"}]})

      assert Buffer.content_with_version(ctx.server) == {"☕ 👩🏽‍💻\nお茶", 2}
      assert :ok = mutate(ctx, revision(ctx), {:replace, ""})
      assert Buffer.content_with_version(ctx.server) == {"", 3}
      assert :ok = mutate(ctx, revision(ctx), {:replace, "filled"})
      assert Buffer.content_with_version(ctx.server) == {"filled", 4}
    end

    test "an intervening owner edit invalidates already prepared content", ctx do
      {content, generation} = Buffer.content_with_version(ctx.server)
      expected = revision(ctx)
      operation = {:replace, "agent\n"}

      assert {:ok, "agent\n", :whole} =
               FileMutation.prepare(
                 {:ok, content},
                 generation,
                 ctx.identity,
                 expected,
                 operation
               )

      assert :ok = Buffer.replace_content(ctx.server, "human\n", :user)
      before = Buffer.content_with_version(ctx.server)

      assert {:error, :stale_revision} = mutate(ctx, expected, operation)
      assert Buffer.content_with_version(ctx.server) == before
      assert Buffer.content(ctx.server) == "human\n"
    end

    test "two concurrent edits of the same revision have exactly one winner", ctx do
      expected = revision(ctx)
      test = self()

      tasks =
        for replacement <- ["agent A", "agent B"] do
          Task.async(fn ->
            send(test, {:ready, self()})

            receive do
              :commit -> mutate(ctx, expected, {:replace, replacement})
            end
          end)
        end

      for task <- tasks do
        pid = task.pid
        assert_receive {:ready, ^pid}
      end

      for task <- tasks, do: send(task.pid, :commit)
      results = Enum.map(tasks, &Task.await(&1, wait_timeout()))

      assert Enum.count(results, &(&1 == :ok)) == 1
      assert Enum.count(results, &(&1 == {:error, :stale_revision})) == 1
      assert {content, 1} = Buffer.content_with_version(ctx.server)
      assert content in ["agent A", "agent B"]
    end

    test "supports project view tokens without a generation", ctx do
      identity = {:project_view, "project/source"}
      expected = FileMutation.revision(Buffer.content(ctx.server), nil, identity)

      assert {:ok, %FileMutation.Receipt{after: "view"}} =
               Buffer.conditional_mutate(
                 ctx.server,
                 expected,
                 {:replace, "view"},
                 identity,
                 @source
               )

      assert Buffer.content_with_version(ctx.server) == {"view", 1}
    end

    test "requires a revision and never creates over a present file", ctx do
      assert {:error, :revision_required} = mutate(ctx, :absent, {:replace, "bad"})

      assert {:error, :unsupported_operation} = mutate(ctx, :absent, {:create, "bad"})
      assert Buffer.content_with_version(ctx.server) == {"one\ntwo\nthree", 0}
      refute Buffer.dirty?(ctx.server)
    end
  end

  test "a successful buffer batch is one Minga step, and neither it nor a failure clears your redo" do
    server = start_supervised!({Buffer, content: "one two three"})
    ctx = %{server: server, identity: {:buffer, "/undo-file"}}
    assert :ok = Buffer.insert_text(server, "> ")
    assert :ok = Buffer.undo(server)

    assert :ok = mutate(ctx, revision(ctx), {:edit, [{"one", "1"}, {"three", "3"}]})
    assert Buffer.content(server) == "1 two 3"

    assert {{:minga, "task-1"}, @source, first_at, :unreviewed} =
             Buffer.attribution_at(server, {0, 0}, Buffer.version(server))

    assert Buffer.attribution_at(server, {0, 2}, Buffer.version(server)) == nil

    assert {{:minga, "task-1"}, @source, ^first_at, :unreviewed} =
             Buffer.attribution_at(server, {0, 6}, Buffer.version(server))

    assert [{@source, [_one, _three]}] = Minga.Buffer.Process.minga_changes(server, "task-1")

    assert {:error, {:edit_failed, 2, :not_found}} =
             mutate(ctx, revision(ctx), {:edit, [{"1", "ONE"}, {"missing", "X"}]})

    assert :ok = Buffer.redo(server)
    assert Buffer.content(server) == "> 1 two 3"
    assert {:ok, 1} = Buffer.undo_agent_session(server)
    assert :ok = Buffer.undo(server)
    assert Buffer.content(server) == "one two three"
  end

  test "read-only buffers reject conditional edits without changing their revision" do
    server = start_supervised!({Buffer, content: "one", read_only: true})
    ctx = %{server: server, identity: {:buffer, "/read-only"}}

    assert {:error, :read_only} = mutate(ctx, revision(ctx), {:edit, [{"one", "two"}]})
    assert Buffer.content_with_version(server) == {"one", 0}
    refute Buffer.dirty?(server)
  end

  @tag :tmp_dir
  test "the saved fingerprint does not describe the initial revision after undo", %{tmp_dir: dir} do
    path = Path.join(dir, "versions.txt")
    File.write!(path, "original")
    buffer = start_supervised!({Buffer, file_path: path})
    original = :crypto.hash(:sha256, "original")
    saved = :crypto.hash(:sha256, "updated")

    assert :ok = Buffer.replace_content(buffer, "updated")
    assert :ok = Buffer.save(buffer)
    assert {:ok, 1} = Buffer.version_for_content(buffer, saved, nil)

    assert :ok = Buffer.undo(buffer)
    assert File.read!(path) == "updated"
    assert {:error, :stale} = Buffer.version_for_content(buffer, saved, nil)
    assert {:ok, 0} = Buffer.version_for_content(buffer, original, nil)
  end

  @tag :tmp_dir
  test "snapshot_for_content rejects integer version bypass and stale {version, sequence} after undo",
       %{tmp_dir: dir} do
    path = Path.join(dir, "snapshot_alias.txt")
    File.write!(path, "original")
    buffer = start_supervised!({Buffer, file_path: path})
    original_fp = :crypto.hash(:sha256, "original")
    {ver0, seq0} = Buffer.sync_revision(buffer)

    assert :ok = Buffer.insert_text(buffer, "!")
    assert :ok = Buffer.undo(buffer)
    {^ver0, seq_after} = Buffer.sync_revision(buffer)
    assert seq_after > seq0

    assert {:error, :stale} = Buffer.snapshot_for_content(buffer, original_fp, ver0)
    assert {:error, :stale} = Buffer.snapshot_for_content(buffer, original_fp, {ver0, seq0})

    assert {:ok, {^path, ^ver0, ^seq_after}} =
             Buffer.snapshot_for_content(buffer, original_fp, {ver0, seq_after})
  end

  test "queued conditional mutations have no caller deadline" do
    server = start_supervised!({Buffer, content: "original"})
    ctx = %{server: server, identity: {:buffer, "/queued-buffer"}}
    expected = revision(ctx)
    :sys.suspend(server)
    trace = :trace.session_create(__MODULE__, self(), [])

    pending =
      try do
        1 = :trace.function(trace, {GenServer, :call, 3}, true, [:local])

        pending =
          Task.async(fn ->
            receive do
              :mutate -> mutate(ctx, expected, {:replace, "agent"})
            end
          end)

        1 = :trace.process(trace, pending.pid, true, [:call])
        send(pending.pid, :mutate)
        pid = pending.pid
        assert_receive {:trace, ^pid, :call, {GenServer, :call, [^server, request, :infinity]}}
        assert elem(request, 0) == :conditional_mutate
        pending
      after
        :trace.session_destroy(trace)
        :sys.resume(server)
      end

    assert Task.await(pending, wait_timeout()) == :ok
    assert Buffer.content_with_version(server) == {"agent", 1}
  end

  defp revision(ctx) do
    {content, generation} = Buffer.content_with_version(ctx.server)
    FileMutation.revision(content, generation, ctx.identity)
  end

  defp mutate(ctx, expected, operation) do
    case Buffer.conditional_mutate(ctx.server, expected, operation, ctx.identity, @source) do
      {:ok, %FileMutation.Receipt{}} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
