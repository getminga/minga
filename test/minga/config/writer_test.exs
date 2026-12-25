defmodule Minga.Config.WriterTest do
  use ExUnit.Case, async: true

  alias Minga.Config.Writer
  alias Minga.Test.Call

  describe "GUI settings overlay" do
    test "writes explicit GUI values using the config DSL" do
      path = tmp_path("gui_settings.exs")
      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10})

      assert :ok = Writer.persist(writer, :theme, :astrodark)
      assert :ok = Writer.persist(writer, :font_size, 16)
      assert :ok = Writer.persist(writer, :wrap, true)
      assert :ok = Writer.flush(writer)

      content = File.read!(path)
      assert content =~ "use Minga.Config"
      assert content =~ "set :theme, :astrodark"
      assert content =~ "set :font_size, 16"
      assert content =~ "set :wrap, true"
    end

    test "keeps existing GUI settings when writing another option" do
      path = tmp_path("gui_settings_existing.exs")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "use Minga.Config\n\nset :font_size, 18\n")

      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10})

      assert :ok = Writer.persist(writer, :wrap, true)
      assert :ok = Writer.flush(writer)

      content = File.read!(path)
      assert content =~ "set :font_size, 18"
      assert content =~ "set :wrap, true"
    end

    test "persists explicit hybrid line_numbers selections" do
      path = tmp_path("gui_settings_hybrid.exs")
      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10})

      assert :ok = Writer.persist(writer, :line_numbers, :hybrid)
      assert :ok = Writer.flush(writer)

      content = File.read!(path)
      assert content =~ "set :line_numbers, :hybrid"
    end

    test "persists explicit default-valued selections" do
      path = tmp_path("gui_settings_defaults.exs")
      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10})

      assert :ok = Writer.persist(writer, :line_numbers, :hybrid)
      assert :ok = Writer.persist(writer, :line_spacing, 1.0)
      assert :ok = Writer.persist(writer, :wrap, false)
      assert :ok = Writer.flush(writer)

      content = File.read!(path)
      assert content =~ "set :line_numbers, :hybrid"
      assert content =~ "set :line_spacing, 1.0"
      assert content =~ "set :wrap, false"
    end

    test "pending writes flush before reload starts" do
      path = tmp_path("gui_settings_reload_start.exs")
      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10_000})

      assert :ok = Writer.persist(writer, :wrap, true)
      assert :ok = Writer.set_reloading(writer, true)

      content = File.read!(path)
      assert content =~ "set :wrap, true"
    end

    test "reload guard skips a flush during reload and reschedules it after reload ends" do
      path = tmp_path("gui_settings_reloading.exs")
      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10})

      assert :ok = Writer.set_reloading(writer, true)
      assert :ok = Writer.persist(writer, :wrap, true)
      send(writer, :flush)
      Call.state(writer)

      refute File.exists?(path)

      assert :ok = Writer.set_reloading(writer, false)
      assert Writer.pending?(writer)

      send(writer, :flush)
      Call.state(writer)

      content = File.read!(path)
      assert content =~ "set :wrap, true"
    end

    test "model defaults accepted during reload remain active after the old overlay is read" do
      alias Minga.Config.Options

      path = tmp_path("gui_settings_model_reload.exs")
      options = start_supervised!({Options, name: nil})
      writer = start_supervised!({Writer, name: nil, path: path})

      assert :ok = Writer.set_reloading(writer, true)

      assert :ok =
               Writer.persist_options(writer, options, %{
                 agent_model: "ms2_selected",
                 agent_thinking_level: "high"
               })

      # The loader may replace live options after the selection was accepted.
      assert {:ok, _} = Options.set(options, :agent_model, "openai:old")
      assert {:ok, _} = Options.set(options, :agent_thinking_level, "low")
      assert :ok = Writer.set_reloading(writer, false)

      assert Options.get(options, :agent_model) == "ms2_selected"
      assert Options.get(options, :agent_thinking_level) == "high"
      assert :ok = Writer.flush(writer)
      assert File.read!(path) =~ ~s(set :agent_thinking_level, "high")
    end

    test "write errors do not crash the writer" do
      file_parent = tmp_path("not_a_directory")
      File.mkdir_p!(Path.dirname(file_parent))
      File.write!(file_parent, "not a directory")

      {:ok, writer} =
        start_supervised(
          {Writer, name: nil, path: Path.join(file_parent, "gui_settings.exs"), debounce_ms: 10}
        )

      ref = Process.monitor(writer)
      assert :ok = Writer.persist(writer, :wrap, true)
      assert :ok = Writer.flush(writer)
      refute_receive {:DOWN, ^ref, :process, ^writer, _reason}, 0
      Process.demonitor(ref, [:flush])
    end

    test "normal shutdown flushes pending writes before the debounce fires" do
      path = tmp_path("gui_settings_shutdown.exs")
      {:ok, writer} = Writer.start_link(name: nil, path: path, debounce_ms: 10_000)

      assert :ok = Writer.persist(writer, :wrap, true)
      GenServer.stop(writer, :normal)

      content = File.read!(path)
      assert content =~ "set :wrap, true"
    end

    test "clear_options/2 removes overlapping keys synchronously and cancels pending debounce" do
      path = tmp_path("gui_settings_clear.exs")
      File.mkdir_p!(Path.dirname(path))

      File.write!(
        path,
        "use Minga.Config\n\nset :theme, :astrodark\nset :font_size, 18\nset :wrap, true\n"
      )

      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10_000})

      assert :ok = Writer.persist(writer, :editing_model, :cua)
      assert Writer.pending?(writer)

      assert :ok = Writer.clear_options(writer, [:editing_model, :theme, :font_size])
      refute Writer.pending?(writer)

      content = File.read!(path)
      refute content =~ "set :editing_model"
      refute content =~ "set :theme"
      refute content =~ "set :font_size"
      assert content =~ "set :wrap, true"
    end

    test "clear_options/2 returns {:error, reason} without dropping in-memory values on write failure" do
      file_parent = tmp_path("not_a_dir")
      File.mkdir_p!(Path.dirname(file_parent))
      File.write!(file_parent, "not a directory")
      path = Path.join(file_parent, "gui_settings.exs")

      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10_000})

      assert :ok = Writer.persist(writer, :theme, :astrodark)
      assert {:error, _reason} = Writer.clear_options(writer, [:theme])
      assert Writer.pending?(writer) == true
    end

    test "clear_options/2 does not create an empty file when none exists" do
      path = tmp_path("missing_gui_settings.exs")
      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10_000})

      assert :ok = Writer.clear_options(writer, [:theme, :font_size])
      refute File.exists?(path)
    end

    test "two Writer instances preserve unrelated settings across clear and flush" do
      path = tmp_path("shared_gui_settings.exs")

      {:ok, writer1} =
        start_supervised({Writer, name: nil, path: path, debounce_ms: 10_000}, id: :w1)

      {:ok, writer2} =
        start_supervised({Writer, name: nil, path: path, debounce_ms: 10_000}, id: :w2)

      assert :ok = Writer.persist(writer1, :font_size, 21)
      assert :ok = Writer.flush(writer1)

      assert :ok = Writer.clear_options(writer2, [:theme])
      contents = File.read!(path)
      assert contents =~ "set :font_size, 21"
      refute contents =~ "set :theme"

      assert :ok = Writer.persist(writer2, :tab_width, 6)
      assert :ok = Writer.flush(writer2)

      final_contents = File.read!(path)
      assert final_contents =~ "set :font_size, 21"
      assert final_contents =~ "set :tab_width, 6"
    end

    test "clear_options_with_compensation preserves pending unflushed value over older disk value" do
      path = tmp_path("pending_comp_gui_settings.exs")
      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10_000})

      assert :ok = Writer.persist(writer, :theme, :one_dark_pro)
      assert :ok = Writer.flush(writer)
      assert File.read!(path) =~ "set :theme, :one_dark_pro"

      assert :ok = Writer.persist(writer, :theme, :astrodark)
      assert {:ok, comp} = Writer.clear_options_with_compensation(writer, [:theme])
      refute File.read!(path) =~ "set :theme"

      assert :ok = Writer.compensate_overlay(writer, comp)
      assert File.read!(path) =~ "set :theme, :astrodark"
    end

    test "clear_options_with_compensation waits past 5s when FileLock is held instead of timing out" do
      path = tmp_path("slow_lock_gui_settings.exs")
      File.mkdir_p!(Path.dirname(path))
      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10_000})

      assert :ok = Writer.persist(writer, :theme, :astrodark)
      assert :ok = Writer.flush(writer)

      parent = self()

      holder =
        Task.async(fn ->
          Minga.FileLock.with_lock(path, fn ->
            send(parent, :lock_held)

            receive do
              :release -> :released
            end
          end)
        end)

      assert_receive :lock_held

      clear_task =
        Task.async(fn ->
          Writer.clear_options_with_compensation(writer, [:theme])
        end)

      Process.send_after(holder.pid, :release, 5_200)
      assert :released = Task.await(holder, 10_000)
      assert {:ok, _comp} = Task.await(clear_task, 10_000)
      refute File.read!(path) =~ "set :theme"
    end

    test "clear_options_with_compensation aborts on deadline without mutating after lock release" do
      path = tmp_path("deadline_gui_settings.exs")
      File.mkdir_p!(Path.dirname(path))
      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10_000})

      assert :ok = Writer.persist(writer, :theme, :astrodark)
      assert :ok = Writer.flush(writer)

      parent = self()

      holder =
        Task.async(fn ->
          Minga.FileLock.with_lock(path, fn ->
            send(parent, :lock_held)

            receive do
              :release -> :released
            end
          end)
        end)

      assert_receive :lock_held

      assert {:error, _reason} = Writer.clear_options_with_compensation(writer, [:theme], 100)

      send(holder.pid, :release)
      assert :released = Task.await(holder)
      assert File.read!(path) =~ "set :theme, :astrodark"
    end

    test "failed clear_options_with_compensation reschedules flush timer for dirty options" do
      path = tmp_path("reschedule_gui_settings.exs")
      File.mkdir_p!(Path.dirname(path))
      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 80})

      assert :ok = Writer.persist(writer, :tab_width, 6)
      assert Writer.pending?(writer)

      parent = self()

      holder =
        Task.async(fn ->
          Minga.FileLock.with_lock(path, fn ->
            send(parent, :lock_held)

            receive do
              :release -> :released
            end
          end)
        end)

      assert_receive :lock_held
      assert {:error, _reason} = Writer.clear_options_with_compensation(writer, [:theme], 50)
      assert Writer.pending?(writer)

      send(holder.pid, :release)
      assert :released = Task.await(holder)
      assert_receive_file_contains(path, "set :tab_width, 6", 50)
    end

    test "clear_options_with_compensation propagates unreadable overlay error instead of erasing settings" do
      path = tmp_path("unreadable_gui_settings.exs")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "use Minga.Config\nset :font_size, 19\n")
      File.chmod!(path, 0o200)
      on_exit(fn -> File.chmod(path, 0o600) end)

      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10_000})

      if File.read(path) == {:error, :eacces} do
        assert {:error, :eacces} = Writer.clear_options_with_compensation(writer, [:theme])
        File.chmod!(path, 0o600)
        assert File.read!(path) =~ "set :font_size, 19"
      end
    end

    test "failed compensate_overlay retains pending compensation and restores prior value on retry flush" do
      path = tmp_path("comp_retry_gui_settings.exs")
      File.mkdir_p!(Path.dirname(path))
      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 80})

      assert :ok = Writer.persist(writer, :theme, :astrodark)
      assert :ok = Writer.flush(writer)
      assert {:ok, comp} = Writer.clear_options_with_compensation(writer, [:theme])
      refute File.read!(path) =~ "set :theme"

      parent = self()

      holder =
        Task.async(fn ->
          Minga.FileLock.with_lock(path, fn ->
            send(parent, :lock_held)

            receive do
              :release -> :released
            end
          end)
        end)

      assert_receive :lock_held
      assert {:error, _reason} = Writer.compensate_overlay(writer, comp, 50)
      assert Writer.pending?(writer)

      send(holder.pid, :release)
      assert :released = Task.await(holder)
      assert_receive_file_contains(path, "set :theme, :astrodark", 50)
    end

    test "successful clear_options_with_compensation discards stale queued compensations" do
      path = tmp_path("stale_comp_gui_settings.exs")
      File.mkdir_p!(Path.dirname(path))
      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10_000})

      assert :ok = Writer.persist(writer, :theme, :astrodark)
      assert :ok = Writer.flush(writer)
      assert {:ok, comp} = Writer.clear_options_with_compensation(writer, [:theme])

      parent = self()

      holder =
        Task.async(fn ->
          Minga.FileLock.with_lock(path, fn ->
            send(parent, :lock_held)

            receive do
              :release -> :released
            end
          end)
        end)

      assert_receive :lock_held
      assert {:error, _reason} = Writer.compensate_overlay(writer, comp, 50)
      send(holder.pid, :release)
      assert :released = Task.await(holder)

      # A later successful clear consumes the queued compensation.
      assert {:ok, _comp2} = Writer.clear_options_with_compensation(writer, [:theme])
      refute File.read!(path) =~ "set :theme"

      # Flushing an unrelated setting must NOT restore the stale :theme compensation.
      assert :ok = Writer.persist(writer, :tab_width, 6)
      assert :ok = Writer.flush(writer)
      contents = File.read!(path)
      assert contents =~ "set :tab_width, 6"
      refute contents =~ "set :theme"
    end
  end

  defp assert_receive_file_contains(_path, expected, 0),
    do: flunk("timed out waiting for file to contain #{inspect(expected)}")

  defp assert_receive_file_contains(path, expected, attempts) do
    case File.read(path) do
      {:ok, content} ->
        if content =~ expected do
          :ok
        else
          receive do
          after
            25 -> assert_receive_file_contains(path, expected, attempts - 1)
          end
        end

      {:error, _reason} ->
        receive do
        after
          25 -> assert_receive_file_contains(path, expected, attempts - 1)
        end
    end
  end

  defp tmp_path(name) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)

    Path.join(
      System.tmp_dir!(),
      "minga-writer-test-#{suffix}/#{name}"
    )
  end
end
