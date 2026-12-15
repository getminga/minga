defmodule MingaAgent.MemoryTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Memory

  setup do
    tmp_config = Path.join(System.tmp_dir!(), "minga_test_config_#{:rand.uniform(100_000)}")
    File.mkdir_p!(Path.join(tmp_config, "minga"))
    memory_path = Path.join([tmp_config, "minga", "MEMORY.md"])

    on_exit(fn -> File.rm_rf(tmp_config) end)

    %{config_dir: tmp_config, memory_path: memory_path}
  end

  describe "read/1" do
    test "returns nil when no memory file exists", %{config_dir: dir} do
      assert Memory.read(dir) == nil
    end

    test "returns content when memory file exists", %{config_dir: dir, memory_path: path} do
      File.write!(path, "- some memory entry\n")
      assert Memory.read(dir) == "- some memory entry\n"
    end

    test "returns nil for empty file", %{config_dir: dir, memory_path: path} do
      File.write!(path, "")
      assert Memory.read(dir) == nil
    end
  end

  describe "append/2" do
    test "creates file and appends entry", %{config_dir: dir, memory_path: path} do
      assert :ok = Memory.append("user prefers tabs", dir)
      content = File.read!(path)
      assert content =~ "user prefers tabs"
      assert content =~ "[20"
    end

    test "appends to existing file", %{config_dir: dir, memory_path: path} do
      File.write!(path, "- existing entry\n")
      assert :ok = Memory.append("new entry", dir)
      content = File.read!(path)
      assert content =~ "existing entry"
      assert content =~ "new entry"
    end
  end

  describe "for_prompt/1" do
    test "returns nil when no memory exists", %{config_dir: dir} do
      assert Memory.for_prompt(dir) == nil
    end

    test "returns formatted prompt section with content", %{config_dir: dir, memory_path: path} do
      File.write!(path, "- user likes Elixir\n- use pattern matching\n")
      result = Memory.for_prompt(dir)
      assert result =~ "User Memory"
      assert result =~ "user likes Elixir"
    end
  end

  describe "clear/1" do
    test "removes the memory file", %{config_dir: dir, memory_path: path} do
      File.write!(path, "content")
      assert :ok = Memory.clear(dir)
      refute File.exists?(path)
    end

    test "succeeds when file doesn't exist", %{config_dir: dir} do
      assert :ok = Memory.clear(dir)
    end
  end

  describe "summary/1" do
    test "shows path when no file exists", %{config_dir: dir} do
      result = Memory.summary(dir)
      assert result =~ "No memory file"
    end

    test "shows stats when file exists", %{config_dir: dir, memory_path: path} do
      File.write!(path, "- entry one\n- entry two\n")
      result = Memory.summary(dir)
      assert result =~ "Entries: 2"
      assert result =~ "entry one"
    end
  end

  describe "stage_snapshot/3 and rollback_snapshot/3 concurrency" do
    test "stage_snapshot serializes concurrent append until staging commits, then rollback detects the conflict",
         %{config_dir: dir, memory_path: path} do
      assert :ok = Memory.append("initial entry", dir)
      initial = File.read!(path)
      test_pid = self()

      stage_task =
        Task.async(fn ->
          Memory.stage_snapshot(dir, "staged target memory\n",
            after_read: fn previous ->
              send(test_pid, {:stage_after_read, self(), previous})

              receive do
                :continue_stage -> :ok
              end
            end
          )
        end)

      assert_receive {:stage_after_read, stage_pid, {:present, ^initial}}

      append_task = Task.async(fn -> Memory.append("concurrent entry", dir) end)
      assert Task.yield(append_task, 100) == nil
      assert File.read!(path) == initial

      send(stage_pid, :continue_stage)

      assert {:ok,
              {:mutated, {:present, ^initial}, {:present, "staged target memory\n"}} =
                change} =
               Task.await(stage_task)

      assert :ok = Task.await(append_task)

      after_append = File.read!(path)
      assert after_append =~ "staged target memory\n"
      assert after_append =~ "concurrent entry"

      assert {:error, :memory_rollback_conflict} = Memory.rollback_snapshot(dir, change)
      assert File.read!(path) == after_append
    end

    test "rollback_snapshot serializes concurrent append and clear until rollback restores prior bytes",
         %{config_dir: dir, memory_path: path} do
      assert :ok = Memory.append("initial entry", dir)
      initial = File.read!(path)

      assert {:ok, change} = Memory.stage_snapshot(dir, "staged target memory\n")
      assert File.read!(path) == "staged target memory\n"
      test_pid = self()

      rollback_task =
        Task.async(fn ->
          Memory.rollback_snapshot(dir, change,
            after_read: fn current ->
              send(test_pid, {:rollback_after_read, self(), current})

              receive do
                :continue_rollback -> :ok
              end
            end
          )
        end)

      assert_receive {:rollback_after_read, rollback_pid, {:present, "staged target memory\n"}}

      append_task = Task.async(fn -> Memory.append("appended while rolling back", dir) end)
      assert Task.yield(append_task, 100) == nil
      assert File.read!(path) == "staged target memory\n"

      send(rollback_pid, :continue_rollback)

      assert :ok = Task.await(rollback_task)
      assert :ok = Task.await(append_task)

      restored_with_append = File.read!(path)
      assert String.starts_with?(restored_with_append, initial)
      assert restored_with_append =~ "appended while rolling back"

      # A concurrent clear also serializes behind rollback rather than being resurrected by the rename.
      assert {:ok, clear_change} = Memory.stage_snapshot(dir, "staged before clear\n")

      clear_rollback_task =
        Task.async(fn ->
          Memory.rollback_snapshot(dir, clear_change,
            after_read: fn current ->
              send(test_pid, {:clear_rollback_after_read, self(), current})

              receive do
                :continue_clear_rollback -> :ok
              end
            end
          )
        end)

      assert_receive {:clear_rollback_after_read, clear_rollback_pid,
                      {:present, "staged before clear\n"}}

      clear_task = Task.async(fn -> Memory.clear(dir) end)
      assert Task.yield(clear_task, 100) == nil

      send(clear_rollback_pid, :continue_clear_rollback)

      assert :ok = Task.await(clear_rollback_task)
      assert :ok = Task.await(clear_task)
      assert Memory.read(dir) == nil
    end
  end
end
