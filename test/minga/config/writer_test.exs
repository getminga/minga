defmodule Minga.Config.WriterTest do
  # Spawns the real minga-atomic-save executable through a Port during clear, flush, and preflight checks.
  use ExUnit.Case, async: false

  import Bitwise, only: [band: 2]

  @moduletag timeout: 30_000

  alias Minga.Config.Writer
  alias Minga.Config.WriterHistory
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

    test "model defaults accepted during reload survive Writer restart and reapply when reload completes" do
      alias Minga.Config.Options

      ledger = WriterHistory.create_ledger()
      on_exit(fn -> WriterHistory.delete_ledger(ledger) end)

      # Subcase A: replacement Writer has dirty?: true and timer != nil when set_reloading(false) runs.
      path_a = tmp_path("gui_settings_model_reload_restart_a.exs")
      options_a = start_supervised!({Options, name: nil}, id: :opts_reload_a)

      {:ok, writer_a1} =
        GenServer.start(Writer,
          name: nil,
          path: path_a,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: path_a
        )

      assert :ok = Writer.set_reloading(writer_a1, true)

      assert :ok =
               Writer.persist_options(writer_a1, options_a, %{
                 agent_model: "ms2_selected",
                 agent_thinking_level: "high"
               })

      assert {:ok, _} = Options.set(options_a, :agent_model, "openai:old")
      assert {:ok, _} = Options.set(options_a, :agent_thinking_level, "low")

      ref_a1 = Process.monitor(writer_a1)
      Process.exit(writer_a1, :kill)
      assert_receive {:DOWN, ^ref_a1, :process, ^writer_a1, :killed}

      {:ok, writer_a2} =
        GenServer.start(Writer,
          name: nil,
          path: path_a,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: path_a
        )

      on_exit(fn ->
        if Process.alive?(writer_a2), do: GenServer.stop(writer_a2, :normal, 1_000)
      end)

      assert Writer.pending?(writer_a2)

      assert %{^options_a => %{agent_model: {"ms2_selected", _}}} =
               WriterHistory.queued_pending_options(ledger, path_a)

      assert :ok = Writer.set_reloading(writer_a2, false)
      assert Options.get(options_a, :agent_model) == "ms2_selected"
      assert Options.get(options_a, :agent_thinking_level) == "high"
      assert WriterHistory.queued_pending_options(ledger, path_a) == %{}

      assert :ok = Writer.flush(writer_a2)
      content_a = File.read!(path_a)
      assert content_a =~ ~s(set :agent_model, "ms2_selected")
      assert content_a =~ ~s(set :agent_thinking_level, "high")
      assert WriterHistory.queued_edits(ledger, path_a) == %{}

      # Subcase B: replacement Writer flushed (dirty?: false, timer == nil) before set_reloading(false).
      path_b = tmp_path("gui_settings_model_reload_restart_b.exs")
      options_b = start_supervised!({Options, name: nil}, id: :opts_reload_b)

      {:ok, writer_b1} =
        GenServer.start(Writer,
          name: nil,
          path: path_b,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: path_b
        )

      assert :ok = Writer.set_reloading(writer_b1, true)
      assert :ok = Writer.persist_options(writer_b1, options_b, %{agent_model: "ms2_selected"})
      assert {:ok, _} = Options.set(options_b, :agent_model, "openai:old")

      ref_b1 = Process.monitor(writer_b1)
      Process.exit(writer_b1, :kill)
      assert_receive {:DOWN, ^ref_b1, :process, ^writer_b1, :killed}

      {:ok, writer_b2} =
        GenServer.start(Writer,
          name: nil,
          path: path_b,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: path_b
        )

      on_exit(fn ->
        if Process.alive?(writer_b2), do: GenServer.stop(writer_b2, :normal, 1_000)
      end)

      assert :ok = Writer.flush(writer_b2)
      refute Writer.pending?(writer_b2)
      assert :ok = Writer.set_reloading(writer_b2, false)
      assert Options.get(options_b, :agent_model) == "ms2_selected"
      assert WriterHistory.queued_pending_options(ledger, path_b) == %{}
    end

    test "newer live model choice accepted after Writer restart is not overwritten when reload completes" do
      alias Minga.Config.Options

      ledger = WriterHistory.create_ledger()
      on_exit(fn -> WriterHistory.delete_ledger(ledger) end)

      path = tmp_path("gui_settings_newer_model_after_restart.exs")
      options = start_supervised!({Options, name: nil}, id: :opts_newer_model)

      {:ok, writer_1} =
        GenServer.start(Writer,
          name: nil,
          path: path,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: path
        )

      assert :ok = Writer.set_reloading(writer_1, true)

      assert :ok =
               Writer.persist_options(writer_1, options, %{
                 agent_model: "ms1_old",
                 agent_thinking_level: "low"
               })

      ref_1 = Process.monitor(writer_1)
      Process.exit(writer_1, :kill)
      assert_receive {:DOWN, ^ref_1, :process, ^writer_1, :killed}

      {:ok, writer_2} =
        GenServer.start(Writer,
          name: nil,
          path: path,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: path
        )

      on_exit(fn ->
        if Process.alive?(writer_2), do: GenServer.stop(writer_2, :normal, 1_000)
      end)

      # Newer live choices arrive on the restarted Writer before set_reloading(false).
      assert :ok = Writer.persist_options(writer_2, options, %{agent_model: "ms2_newer"})
      assert :ok = Writer.persist(writer_2, :agent_thinking_level, "high")
      assert {:ok, _} = Options.set(options, :agent_thinking_level, "high")

      assert :ok = Writer.set_reloading(writer_2, false)
      assert Options.get(options, :agent_model) == "ms2_newer"
      assert Options.get(options, :agent_thinking_level) == "high"
      assert WriterHistory.queued_pending_options(ledger, path) == %{}

      assert :ok = Writer.flush(writer_2)
      content = File.read!(path)
      assert content =~ ~s(set :agent_model, "ms2_newer")
      assert content =~ ~s(set :agent_thinking_level, "high")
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
      assert Writer.pending?(writer) == false
    end

    test "clear_options/2 does not create an empty file when none exists" do
      path = tmp_path("missing_gui_settings.exs")
      {:ok, writer} = start_supervised({Writer, name: nil, path: path, debounce_ms: 10_000})

      assert :ok = Writer.clear_options(writer, [:theme, :font_size])
      refute File.exists?(path)
    end

    test "preserves symlinks and restrictive permissions when persisting and clearing options" do
      root = tmp_dir("writer-symlink")
      dotfiles = Path.join(root, "dotfiles")
      config_dir = Path.join(root, "config")
      File.mkdir_p!(dotfiles)
      File.mkdir_p!(config_dir)
      File.chmod!(dotfiles, 0o755)
      File.chmod!(config_dir, 0o755)

      target_path = Path.join(dotfiles, "gui_settings.exs")
      link_path = Path.join(config_dir, "gui_settings.exs")

      File.write!(target_path, "use Minga.Config\n\nset :theme, :astrodark\nset :wrap, true\n")
      File.chmod!(target_path, 0o600)
      File.ln_s!("../dotfiles/gui_settings.exs", link_path)
      link_lstat = File.lstat!(link_path)

      {:ok, writer} = start_supervised({Writer, name: nil, path: link_path, debounce_ms: 10})

      assert :ok = Writer.persist(writer, :font_size, 16)
      assert :ok = Writer.flush(writer)

      assert File.lstat!(link_path).type == :symlink
      assert File.lstat!(link_path).inode == link_lstat.inode
      assert File.read_link!(link_path) == "../dotfiles/gui_settings.exs"
      assert band(File.stat!(target_path).mode, 0o7777) == 0o600
      assert File.read!(target_path) =~ "set :font_size, 16"

      assert :ok = Writer.clear_options(writer, [:theme, :font_size])

      assert File.lstat!(link_path).type == :symlink
      assert File.read_link!(link_path) == "../dotfiles/gui_settings.exs"
      assert band(File.stat!(target_path).mode, 0o7777) == 0o600
      content = File.read!(target_path)
      refute content =~ "set :theme"
      refute content =~ "set :font_size"
      assert content =~ "set :wrap, true"
    end

    test "declines unsupported targets before making changes" do
      root = tmp_dir("writer-unsupported")

      # Read-only 0o400 file
      ro_path = Path.join(root, "ro_gui_settings.exs")
      File.write!(ro_path, "use Minga.Config\n\nset :theme, :astrodark\n")
      File.chmod!(ro_path, 0o400)

      ro_writer =
        start_supervised!({Writer, name: nil, path: ro_path, debounce_ms: 10_000}, id: :ro)

      assert {:error, :eacces} = Writer.clear_options(ro_writer, [:theme])
      assert band(File.stat!(ro_path).mode, 0o7777) == 0o400
      assert File.read!(ro_path) =~ "set :theme, :astrodark"

      # Write-only 0o200 unreadable overlay must be declined before discarding existing settings
      wo_path = Path.join(root, "wo_gui_settings.exs")
      wo_original = "use Minga.Config\n\nset :wrap, true\n"
      File.write!(wo_path, wo_original)
      File.chmod!(wo_path, 0o200)
      on_exit(fn -> File.chmod(wo_path, 0o600) end)

      wo_writer =
        start_supervised!({Writer, name: nil, path: wo_path, debounce_ms: 10_000}, id: :wo)

      assert {:error, :eacces} = Writer.preflight_clear(wo_writer, [:theme], wo_path)
      assert {:error, :eacces} = Writer.clear_options(wo_writer, [:theme])
      assert band(File.stat!(wo_path).mode, 0o7777) == 0o200
      File.chmod!(wo_path, 0o600)

      # Even after chmod 0o600, a writer that failed initial read must not clobber existing settings on flush.
      assert :ok = Writer.persist(wo_writer, :font_size, 14)
      assert :ok = Writer.flush(wo_writer)
      assert File.read!(wo_path) == wo_original

      # Hard-linked file
      hard_a = Path.join(root, "hard_a.exs")
      hard_b = Path.join(root, "hard_b.exs")
      File.write!(hard_a, "use Minga.Config\n\nset :theme, :astrodark\n")
      File.ln!(hard_a, hard_b)
      hard_inode = File.stat!(hard_a).inode

      hard_writer =
        start_supervised!({Writer, name: nil, path: hard_b, debounce_ms: 10_000}, id: :hard)

      assert {:error, :hard_link_unsupported} = Writer.clear_options(hard_writer, [:theme])
      assert File.stat!(hard_a).inode == hard_inode
      assert File.stat!(hard_b).inode == hard_inode
      assert File.stat!(hard_b).links == 2
      assert File.read!(hard_b) =~ "set :theme, :astrodark"

      # Symlink loop
      loop_a = Path.join(root, "loop_a.exs")
      loop_b = Path.join(root, "loop_b.exs")
      File.ln_s!(loop_b, loop_a)
      File.ln_s!(loop_a, loop_b)

      loop_writer =
        start_supervised!({Writer, name: nil, path: loop_a, debounce_ms: 10_000}, id: :loop)

      assert {:error, :eloop} = Writer.clear_options(loop_writer, [:theme])

      # Directory at target path
      dir_target = Path.join(root, "dir_target.exs")
      File.mkdir_p!(dir_target)

      dir_writer =
        start_supervised!({Writer, name: nil, path: dir_target, debounce_ms: 10_000}, id: :dir)

      assert {:error, :eisdir} = Writer.clear_options(dir_writer, [:theme])
    end

    test "clear_options/2 unwraps :noproc when writer is stopped" do
      {:ok, writer} = Writer.start_link(name: nil, path: tmp_path("stopped.exs"))
      ref = Process.monitor(writer)
      GenServer.stop(writer, :normal)
      assert_receive {:DOWN, ^ref, :process, ^writer, :normal}

      assert {:error, :noproc} = Writer.clear_options(writer, [:theme])
      assert {:error, :noproc} = Writer.preflight_clear(writer, [:theme])
    end

    test "preflight_clear/3 detects path mismatch and read-only parent directories when a create is needed" do
      root = tmp_dir("writer-preflight")
      gui_path = Path.join(root, "gui_settings.exs")
      other_path = Path.join(root, "other_gui_settings.exs")

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      assert {:ok, %{target_info: _target_info, expected_bytes: expected, write_needed?: false}} =
               Writer.preflight_clear(writer, [:theme], gui_path)

      assert expected =~ "use Minga.Config"

      assert {:error, {:path_mismatch, ^gui_path}} =
               Writer.preflight_clear(writer, [:theme], other_path)

      ro_dir = Path.join(root, "ro_dir")
      File.mkdir_p!(ro_dir)
      on_exit(fn -> File.chmod(ro_dir, 0o755) end)
      ro_gui = Path.join(ro_dir, "gui_settings.exs")

      ro_writer =
        start_supervised!({Writer, name: nil, path: ro_gui, debounce_ms: 10_000}, id: :ro_dir_w)

      assert :ok = Writer.persist(ro_writer, :wrap, true)
      File.chmod!(ro_dir, 0o555)
      assert {:error, :eacces} = Writer.preflight_clear(ro_writer, [:theme], ro_gui)

      # Missing parent under a group-writable (0o775) ancestor is refused without creating child dir
      unsafe_ancestor = Path.join(root, "unsafe_0775_ancestor")
      File.mkdir_p!(unsafe_ancestor)
      File.chmod!(unsafe_ancestor, 0o775)
      missing_sub = Path.join(unsafe_ancestor, "missing_sub")
      missing_gui = Path.join(missing_sub, "gui_settings.exs")

      unsafe_writer =
        start_supervised!({Writer, name: nil, path: missing_gui, debounce_ms: 10_000},
          id: :unsafe_missing_parent
        )

      assert :ok = Writer.persist(unsafe_writer, :wrap, true)

      assert {:error, :unsafe_staging} =
               Writer.preflight_clear(unsafe_writer, [:theme], missing_gui)

      refute File.exists?(missing_sub)

      # Missing parent under a 0o200 (no +x) ancestor returns :eacces promptly without hanging
      no_exec_ancestor = Path.join(root, "no_exec_0200_ancestor")
      File.mkdir_p!(no_exec_ancestor)
      File.chmod!(no_exec_ancestor, 0o200)
      on_exit(fn -> File.chmod(no_exec_ancestor, 0o755) end)
      no_exec_missing_gui = Path.join(no_exec_ancestor, "missing_sub/gui_settings.exs")

      no_exec_writer =
        start_supervised!({Writer, name: nil, path: no_exec_missing_gui, debounce_ms: 10_000},
          id: :no_exec_missing_parent
        )

      assert :ok = Writer.persist(no_exec_writer, :wrap, true)

      assert {:error, :eacces} =
               Writer.preflight_clear(no_exec_writer, [:theme], no_exec_missing_gui)
    end

    test "write_target_preserving/4 aborts rename and cleans temp file when target changes before commit" do
      root = tmp_dir("writer-before-commit")
      target = Path.join(root, "gui_settings.exs")
      other = Path.join(root, "other.exs")
      File.write!(target, "original\n")
      File.write!(other, "other\n")

      assert {:ok, target_info} = Writer.inspect_target(target)

      assert {:error, :write_target_changed} =
               Writer.write_target_preserving(target_info, "replacement\n", nil,
                 before_commit: fn ->
                   File.rm!(target)
                   File.ln_s!(other, target)
                 end
               )

      assert File.lstat!(target).type == :symlink
      assert File.read!(other) == "other\n"
      assert Enum.sort(File.ls!(root)) == ["gui_settings.exs", "other.exs"]
    end

    test "inspect_target/1 declines links with unresolved parent traversal over missing directories" do
      root = tmp_dir("writer-dangling-traversal")
      unrelated = Path.join(root, "unrelated.exs")
      link = Path.join(root, "link.exs")

      File.write!(unrelated, "do not overwrite\n")
      File.ln_s!("missing_dir/../unrelated.exs", link)

      assert {:error, :enoent} = Writer.inspect_target(link)
      assert File.read!(unrelated) == "do not overwrite\n"
    end

    test "inspect_target/1 preserves trailing-slash directory semantics for symlinks" do
      root = tmp_dir("writer-trailing-slash")
      real_file = Path.join(root, "real.exs")
      subdir = Path.join(root, "subdir")
      File.write!(real_file, "keep me\n")
      File.mkdir_p!(subdir)

      file_slash_link = Path.join(root, "file_slash.exs")
      dir_slash_link = Path.join(root, "dir_slash.exs")
      missing_slash_link = Path.join(root, "missing_slash.exs")

      File.ln_s!("real.exs/", file_slash_link)
      File.ln_s!("subdir/", dir_slash_link)
      File.ln_s!("missing/", missing_slash_link)

      assert {:error, :enotdir} = Writer.inspect_target(file_slash_link)
      assert {:error, :eisdir} = Writer.inspect_target(dir_slash_link)
      assert {:error, :enoent} = Writer.inspect_target(missing_slash_link)
      assert File.read!(real_file) == "keep me\n"
    end

    test "verify_cleared_overlay/3 reconciles preflight revision, exact bytes, and helper termination vs lost worker" do
      root = tmp_dir("writer-verify-overlay")
      gui_path = Path.join(root, "gui_settings.exs")
      sentinel = Path.join(root, "eval_sentinel")

      original =
        "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"

      File.write!(gui_path, original)
      assert {:ok, target_info} = Writer.inspect_target(gui_path)
      pre_stamp = Minga.Project.WriteTarget.regular_stamp(target_info.stat)

      expected_bytes =
        "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :wrap, true\n"

      # Unchanged file skips eval; :worker_lost stays :ambiguous while :helper_terminated/:noproc are :not_committed.
      evil_content = original <> "File.write!(#{inspect(sentinel)}, \"pwned\")\n"
      File.write!(gui_path, evil_content)
      assert {:ok, evil_info} = Writer.inspect_target(gui_path)
      evil_stamp = Minga.Project.WriteTarget.regular_stamp(evil_info.stat)

      evil_preflight = %{
        target_info: evil_info,
        expected_bytes: expected_bytes,
        write_needed?: true,
        expected_stamp: evil_stamp,
        expected_content_hash: :crypto.hash(:sha256, evil_content)
      }

      assert :ambiguous == Writer.verify_cleared_overlay(gui_path, evil_preflight, :worker_lost)

      assert :not_committed ==
               Writer.verify_cleared_overlay(gui_path, evil_preflight, :helper_terminated)

      assert :not_committed == Writer.verify_cleared_overlay(gui_path, evil_preflight, :noproc)
      refute File.exists?(sentinel)

      # Non-matching bytes (even without cleared keys) are ambiguous rather than falsely committed or rolled back.
      preflight = %{
        target_info: target_info,
        expected_bytes: expected_bytes,
        write_needed?: true,
        expected_stamp: pre_stamp,
        expected_content_hash: :crypto.hash(:sha256, original)
      }

      File.write!(gui_path, expected_bytes <> "# extra unverified line\n")
      assert :ambiguous == Writer.verify_cleared_overlay(gui_path, preflight, :helper_terminated)

      # Exact expected bytes with advanced POSIX stamp are confirmed committed even on :worker_lost.
      File.write!(gui_path, expected_bytes)
      assert :committed == Writer.verify_cleared_overlay(gui_path, preflight, :worker_lost)
      assert :committed == Writer.verify_cleared_overlay(gui_path, preflight, :helper_terminated)

      # Retargeted symlink or mode mismatch fails place verification in verify_cleared_overlay/3
      # and in reconcile_cleared_options/3 even when bytes match and stamp advances.
      sym_target_a = Path.join(root, "sym_target_a.exs")
      sym_target_b = Path.join(root, "sym_target_b.exs")
      sym_link = Path.join(root, "sym_gui_settings.exs")
      File.write!(sym_target_a, original)
      File.chmod!(sym_target_a, 0o600)
      File.ln_s!(sym_target_a, sym_link)

      sym_writer =
        start_supervised!({Writer, name: nil, path: sym_link, debounce_ms: 10_000}, id: :sym_ver)

      assert {:ok, sym_preflight} = Writer.preflight_clear(sym_writer, [:theme], sym_link)

      # Matching bytes at a repointed target must not verify as committed.
      File.write!(sym_target_b, sym_preflight.expected_bytes)
      File.chmod!(sym_target_b, 0o600)
      File.rm!(sym_link)
      File.ln_s!(sym_target_b, sym_link)

      assert :ambiguous == Writer.verify_cleared_overlay(sym_link, sym_preflight, :worker_lost)

      assert :ambiguous ==
               Writer.verify_cleared_overlay(sym_link, sym_preflight, :helper_terminated)

      assert :ok = Writer.reconcile_cleared_options(sym_writer, [:theme], sym_preflight)

      # Mode mismatch (0o600 -> 0o644) at the original target also fails verification.
      File.rm!(sym_link)
      File.ln_s!(sym_target_a, sym_link)

      assert :ok =
               Writer.write_target_preserving(
                 sym_preflight.target_info,
                 sym_preflight.expected_bytes
               )

      File.chmod!(sym_target_a, 0o644)

      assert :ambiguous ==
               Writer.verify_cleared_overlay(sym_link, sym_preflight, :helper_terminated)

      assert :ok = Writer.reconcile_cleared_options(sym_writer, [:theme], sym_preflight)

      # Restore original target bytes + mode; since reconcile rejected both mismatches,
      # live Writer state still holds :theme when flushing a subsequent unrelated edit.
      File.write!(sym_target_a, original)
      File.chmod!(sym_target_a, 0o600)
      assert :ok = Writer.persist(sym_writer, :tab_width, 4)
      assert :ok = Writer.flush(sym_writer)
      assert File.read!(sym_target_a) =~ "set :theme, :catppuccin_latte"
      assert File.read!(sym_target_a) =~ "set :tab_width, 4"
    end

    test "preflight_clear/3 binds stamp and content hash so in-place edits after preflight are refused" do
      root = tmp_dir("writer-preflight-inplace")
      gui_path = Path.join(root, "gui_settings.exs")
      initial = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(gui_path, initial)
      inode = File.stat!(gui_path).inode

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      assert {:ok, preflight} = Writer.preflight_clear(writer, [:theme], gui_path)

      edited = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      File.write!(gui_path, edited)
      assert File.stat!(gui_path).inode == inode

      assert {:error, :write_target_changed} =
               Writer.clear_options(
                 writer,
                 [:theme],
                 expected_target: preflight.target_info,
                 expected_stamp: preflight.expected_stamp,
                 expected_content_hash: preflight.expected_content_hash
               )

      assert File.read!(gui_path) == edited
    end

    test "preflight_clear/3 and clear_options/3 refuse when gui_settings.exs is edited externally after Writer.init/1" do
      root = tmp_dir("writer-stale-loaded-rev")
      gui_path = Path.join(root, "gui_settings.exs")

      File.write!(
        gui_path,
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :tab_width, 2\n"
      )

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      # External edit changes an unrelated setting on disk after Writer.init/1.
      edited = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :tab_width, 4\n"
      File.write!(gui_path, edited)

      assert {:error, :write_target_changed} = Writer.preflight_clear(writer, [:theme], gui_path)
      assert {:error, :write_target_changed} = Writer.clear_options(writer, [:theme])
      assert File.read!(gui_path) == edited

      # External file creation when Writer.init/1 observed :missing is also refused.
      missing_gui = Path.join(root, "created_later.exs")

      missing_writer =
        start_supervised!({Writer, name: nil, path: missing_gui, debounce_ms: 10_000},
          id: :created_later
        )

      external_new = "use Minga.Config\n\nset :tab_width, 8\n"
      File.write!(missing_gui, external_new)

      assert {:error, :write_target_changed} =
               Writer.preflight_clear(missing_writer, [:theme], missing_gui)

      assert File.read!(missing_gui) == external_new

      # Own writes via Writer.flush/1 update loaded_revision so preflight_clear/3 still succeeds.
      own_gui = Path.join(root, "own_writes.exs")

      own_writer =
        start_supervised!({Writer, name: nil, path: own_gui, debounce_ms: 10_000},
          id: :own_writes
        )

      assert :ok = Writer.persist(own_writer, :theme, :catppuccin_latte)
      assert :ok = Writer.persist(own_writer, :wrap, true)
      assert :ok = Writer.flush(own_writer)

      assert {:ok, preflight} = Writer.preflight_clear(own_writer, [:theme], own_gui)

      assert :ok =
               Writer.clear_options(
                 own_writer,
                 [:theme],
                 expected_target: preflight.target_info,
                 expected_stamp: preflight.expected_stamp,
                 expected_content_hash: preflight.expected_content_hash
               )

      assert File.read!(own_gui) =~ "set :wrap, true"
      refute File.read!(own_gui) =~ "set :theme"
    end

    test "queued debounce flush rebases pending edits onto an external edit without overwriting it" do
      root = tmp_dir("writer-queued-flush-rebase")
      gui_path = Path.join(root, "gui_settings.exs")

      File.write!(
        gui_path,
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :tab_width, 2\n"
      )

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      assert :ok = Writer.persist(writer, :wrap, true)
      assert Writer.pending?(writer)

      edited = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :tab_width, 4\n"
      File.write!(gui_path, edited)

      assert {:error, :write_target_changed} = Writer.preflight_clear(writer, [:theme], gui_path)

      send(writer, :flush)
      Call.state(writer)

      content = File.read!(gui_path)
      assert content =~ "set :tab_width, 4"
      assert content =~ "set :wrap, true"
      refute content =~ "set :tab_width, 2"
    end

    test "two Writer instances sharing gui_settings.exs rebase and continue saving after external writes" do
      root = tmp_dir("writer-two-instances")
      gui_path = Path.join(root, "gui_settings.exs")

      File.write!(
        gui_path,
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :tab_width, 2\n"
      )

      writer1 =
        start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000}, id: :w1)

      writer2 =
        start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000}, id: :w2)

      # Instance 2 saves an unrelated setting change.
      assert :ok = Writer.persist(writer2, :tab_width, 4)
      assert :ok = Writer.flush(writer2)

      # Instance 1 applies and flushes its own edit afterward (and again after config reload):
      # it preserves Instance 2's edit and keeps working instead of disabling saves.
      assert :ok = Writer.persist(writer1, :wrap, true)
      assert :ok = Writer.flush(writer1)

      after_first = File.read!(gui_path)
      assert after_first =~ "set :tab_width, 4"
      assert after_first =~ "set :wrap, true"
      refute after_first =~ "set :tab_width, 2"

      assert :ok = Writer.set_reloading(writer1, true)
      assert :ok = Writer.set_reloading(writer1, false)
      assert :ok = Writer.persist(writer1, :font_size, 18)
      assert :ok = Writer.flush(writer1)

      after_second = File.read!(gui_path)
      assert after_second =~ "set :tab_width, 4"
      assert after_second =~ "set :wrap, true"
      assert after_second =~ "set :font_size, 18"

      # Read-only 0o400 targets are still declined without overwriting.
      File.chmod!(gui_path, 0o400)
      on_exit(fn -> File.chmod(gui_path, 0o600) end)
      assert :ok = Writer.persist(writer1, :font_size, 20)
      assert :ok = Writer.flush(writer1)
      assert File.read!(gui_path) == after_second
    end

    test "flush on one Writer retires only its persisted sequence and keeps newer queued edit from another Writer" do
      root = tmp_dir("writer-two-instances-history")
      gui_path = Path.join(root, "gui_settings.exs")

      File.write!(
        gui_path,
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :tab_width, 2\n"
      )

      ledger = WriterHistory.create_ledger()
      on_exit(fn -> WriterHistory.delete_ledger(ledger) end)

      writer1 =
        start_supervised!(
          {Writer, name: nil, path: gui_path, debounce_ms: 10_000, history_ledger: ledger},
          id: :w_seq1
        )

      writer2 =
        start_supervised!(
          {Writer, name: nil, path: gui_path, debounce_ms: 10_000, history_ledger: ledger},
          id: :w_seq2
        )

      assert :ok = Writer.persist(writer1, :tab_width, 4)
      assert :ok = Writer.persist(writer2, :tab_width, 8)
      assert :ok = Writer.flush(writer1)

      assert File.read!(gui_path) =~ "set :tab_width, 4"
      scope = :sys.get_state(writer1).history_scope
      assert %{tab_width: {8, _seq}} = WriterHistory.queued_edits(ledger, scope)

      assert :ok = Writer.flush(writer2)
      assert File.read!(gui_path) =~ "set :tab_width, 8"
      assert WriterHistory.queued_edits(ledger, scope) == %{}
    end

    test "rebase declines hand-written, invalid, or syntax-error external overlay edits without overwriting" do
      root = tmp_dir("writer-strict-rebase")

      for {name, external_content} <- [
            {"handwritten.exs", "use Minga.Config\nbind :normal, \"SPC x\", :custom_cmd\n"},
            {"unknown_opt.exs", "use Minga.Config\nset :nonexistent_option, 1\n"},
            {"invalid_val.exs", "use Minga.Config\nset :tab_width, -5\n"},
            {"syntax_err.exs", "use Minga.Config\nset :tab_width, (\n"},
            {"map_update.exs", "use Minga.Config\nset :tab_width, %{a | b: 1}\n"},
            {"improper_list.exs", "use Minga.Config\nset :tab_width, [1 | 2]\n"}
          ] do
        gui_path = Path.join(root, name)
        File.write!(gui_path, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")

        writer =
          start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000},
            id: {:strict, name}
          )

        ref = Process.monitor(writer)
        File.write!(gui_path, external_content)
        assert :ok = Writer.persist(writer, :wrap, true)
        assert :ok = Writer.flush(writer)
        refute_receive {:DOWN, ^ref, :process, ^writer, _reason}, 0
        Process.demonitor(ref, [:flush])
        assert File.read!(gui_path) == external_content

        # Pending edit is still preserved in memory: if the overlay returns to a valid state,
        # a subsequent flush saves the pending edit without losing it.
        File.write!(gui_path, "use Minga.Config\n\nset :tab_width, 4\n")
        assert :ok = Writer.flush(writer)
        recovered = File.read!(gui_path)
        assert recovered =~ "set :tab_width, 4"
        assert recovered =~ "set :wrap, true"
      end
    end

    test "refused clear_options keeps queued unrelated Settings debounce so rebase still saves it" do
      root = tmp_dir("writer-refused-clear-keeps-debounce")
      gui_path = Path.join(root, "gui_settings.exs")

      File.write!(
        gui_path,
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :tab_width, 2\n"
      )

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      assert {:ok, preflight} = Writer.preflight_clear(writer, [:theme], gui_path)

      # Queue an unrelated Settings edit, then change the overlay externally between preflight and clear.
      assert :ok = Writer.persist(writer, :wrap, true)
      assert Writer.pending?(writer)

      File.write!(
        gui_path,
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :tab_width, 4\n"
      )

      assert {:error, :write_target_changed} =
               Writer.clear_options(
                 writer,
                 [:theme],
                 expected_target: preflight.target_info,
                 expected_stamp: preflight.expected_stamp,
                 expected_content_hash: preflight.expected_content_hash
               )

      assert Writer.pending?(writer)

      send(writer, :flush)
      Call.state(writer)

      content = File.read!(gui_path)
      assert content =~ "set :tab_width, 4"
      assert content =~ "set :wrap, true"
      refute content =~ "set :tab_width, 2"
    end

    test "reconcile_cleared_options/3 preserves and reschedules a queued unrelated Settings change" do
      root = tmp_dir("writer-reconcile-queued")
      gui_path = Path.join(root, "gui_settings.exs")

      File.write!(
        gui_path,
        "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      )

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      assert {:ok, preflight} = Writer.preflight_clear(writer, [:theme], gui_path)

      # Queue an unrelated Settings edit before reconciliation runs.
      assert :ok = Writer.persist(writer, :tab_width, 4)
      assert Writer.pending?(writer)

      assert :ok =
               Writer.write_target_preserving(
                 preflight.target_info,
                 preflight.expected_bytes,
                 nil,
                 expected_stamp: preflight.expected_stamp,
                 expected_content_hash: preflight.expected_content_hash
               )

      assert :ok = Writer.reconcile_cleared_options(writer, [:theme], preflight)
      assert Writer.pending?(writer)

      assert :ok = Writer.flush(writer)
      content = File.read!(gui_path)
      assert content =~ "set :tab_width, 4"
      assert content =~ "set :wrap, true"
      refute content =~ "set :theme"
    end

    test "reconcile_cleared_options/3 updates live Writer cache so later saves do not restore cleared overrides" do
      root = tmp_dir("writer-reconcile-cleared")
      gui_path = Path.join(root, "gui_settings.exs")

      File.write!(
        gui_path,
        "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      )

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      assert {:ok, preflight} = Writer.preflight_clear(writer, [:theme], gui_path)

      # Simulate an unconfirmed clear commit where disk already has expected_bytes.
      assert :ok =
               Writer.write_target_preserving(
                 preflight.target_info,
                 preflight.expected_bytes,
                 nil,
                 expected_stamp: preflight.expected_stamp,
                 expected_content_hash: preflight.expected_content_hash
               )

      assert :ok = Writer.reconcile_cleared_options(writer, [:theme], preflight)

      # Later unrelated Settings save must keep :theme cleared.
      assert :ok = Writer.persist(writer, :tab_width, 4)
      assert :ok = Writer.flush(writer)

      content = File.read!(gui_path)
      assert content =~ "set :tab_width, 4"
      assert content =~ "set :wrap, true"
      refute content =~ "set :theme"
    end

    test "preserves parenthesized set(:wrap, true) and declines unsupported hand-written overlays at startup" do
      root = tmp_dir("writer-hand-edited-startup")

      # Valid parenthesized overlay directive is loaded and preserved when clearing :theme.
      paren_gui = Path.join(root, "paren_gui_settings.exs")

      File.write!(
        paren_gui,
        "use Minga.Config\n\nset(:theme, :catppuccin_latte)\nset(:wrap, true)\n"
      )

      paren_writer =
        start_supervised!({Writer, name: nil, path: paren_gui, debounce_ms: 10_000}, id: :paren)

      assert :ok = Writer.clear_options(paren_writer, [:theme])
      paren_content = File.read!(paren_gui)
      assert paren_content =~ "set :wrap, true"
      refute paren_content =~ "set :theme"

      # Hand-written or unsupported directive at startup is declined rather than discarded.
      hand_gui = Path.join(root, "hand_gui_settings.exs")

      hand_original =
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nbind :normal, \"SPC x\", :custom_cmd\n"

      File.write!(hand_gui, hand_original)

      hand_writer =
        start_supervised!({Writer, name: nil, path: hand_gui, debounce_ms: 10_000}, id: :hand)

      assert {:error, :unsupported_overlay} =
               Writer.preflight_clear(hand_writer, [:theme], hand_gui)

      assert {:error, :unsupported_overlay} = Writer.clear_options(hand_writer, [:theme])
      assert :ok = Writer.persist(hand_writer, :wrap, true)
      assert :ok = Writer.flush(hand_writer)
      assert File.read!(hand_gui) == hand_original

      # Invalid UTF-8 bytes at startup (and during rebase) fail closed without crashing Writer.
      bad_utf8_gui = Path.join(root, "bad_utf8_gui_settings.exs")
      bad_bytes = <<0xFF, 0xFE, "set :theme, :catppuccin_latte\n"::binary>>
      File.write!(bad_utf8_gui, bad_bytes)

      bad_writer =
        start_supervised!({Writer, name: nil, path: bad_utf8_gui, debounce_ms: 10_000},
          id: :bad_utf8
        )

      ref = Process.monitor(bad_writer)

      assert {:error, :unsupported_overlay} =
               Writer.preflight_clear(bad_writer, [:theme], bad_utf8_gui)

      assert :ok = Writer.persist(bad_writer, :wrap, true)
      assert :ok = Writer.flush(bad_writer)
      refute_receive {:DOWN, ^ref, :process, ^bad_writer, _reason}, 0
      Process.demonitor(ref, [:flush])
      assert File.read!(bad_utf8_gui) == bad_bytes
    end

    test "same-second chmod refuses in-flight clear/write while fresh preflight_clear reloads supported 0o640 permission change" do
      root = tmp_dir("writer-same-second-chmod")
      gui_path = Path.join(root, "gui_settings.exs")

      original =
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"

      File.write!(gui_path, original)
      File.chmod!(gui_path, 0o600)

      writer_a =
        start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000}, id: :wa)

      assert {:ok, preflight} = Writer.preflight_clear(writer_a, [:theme], gui_path)

      # Mode change within the same second keeps mtime/ctime second on POSIX, so mode must be checked.
      File.chmod!(gui_path, 0o640)

      assert {:error, :write_target_changed} =
               Writer.clear_options(writer_a, [:theme],
                 expected_target: preflight.target_info,
                 expected_stamp: preflight.expected_stamp,
                 expected_content_hash: preflight.expected_content_hash
               )

      assert {:error, :write_target_changed} =
               Writer.write_target_preserving(
                 preflight.target_info,
                 preflight.expected_bytes,
                 nil,
                 expected_stamp: preflight.expected_stamp,
                 expected_content_hash: preflight.expected_content_hash
               )

      # A fresh preflight reloads the supported 0o640 permission revision while the older preflight remains rejected.
      assert {:ok, preflight2} = Writer.preflight_clear(writer_a, [:theme], gui_path)
      assert band(preflight2.target_info.stat.mode, 0o7777) == 0o640

      assert {:error, :write_target_changed} =
               Writer.clear_options(writer_a, [:theme],
                 expected_target: preflight.target_info,
                 expected_stamp: preflight.expected_stamp,
                 expected_content_hash: preflight.expected_content_hash
               )

      assert :ok =
               Writer.clear_options(writer_a, [:theme],
                 expected_target: preflight2.target_info,
                 expected_stamp: preflight2.expected_stamp,
                 expected_content_hash: preflight2.expected_content_hash
               )

      assert band(File.stat!(gui_path).mode, 0o7777) == 0o640
      saved = File.read!(gui_path)
      assert saved =~ "set :wrap, true"
      refute saved =~ "set :theme"
    end

    test "restore_cleared_overlay/3 conditions rollback on exact clear_receipt, handles concurrent persist, and removes originally missing overlays" do
      root = tmp_dir("writer-restore-receipt")

      # Subcase 1: External identical-bytes atomic replacement after clear refuses restore_cleared_overlay.
      gui1 = Path.join(root, "gui1.exs")
      original1 = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      File.write!(gui1, original1)
      File.chmod!(gui1, 0o600)

      writer1 = start_supervised!({Writer, name: nil, path: gui1, debounce_ms: 10_000}, id: :w_r1)
      token1 = make_ref()
      assert :ok = Writer.clear_options(writer1, [:theme], commit_observer: {self(), token1})
      assert_receive {:clear_receipt, ^token1, receipt1}
      cleared_bytes1 = receipt1.bytes
      refute cleared_bytes1 =~ "set :theme"

      {:ok, info1} = Writer.inspect_target(gui1)
      assert :ok = Writer.write_target_preserving(info1, cleared_bytes1)
      assert {:error, :write_target_changed} = Writer.restore_cleared_overlay(writer1, receipt1)
      assert File.read!(gui1) == cleared_bytes1

      # Subcase 2: Concurrent Writer.persist between preflight_clear and clear_options is included in clear_receipt
      # and still conditionally restores cleanly.
      gui2 = Path.join(root, "gui2.exs")
      original2 = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      File.write!(gui2, original2)
      File.chmod!(gui2, 0o600)

      writer2 = start_supervised!({Writer, name: nil, path: gui2, debounce_ms: 10_000}, id: :w_r2)
      assert {:ok, preflight2} = Writer.preflight_clear(writer2, [:theme], gui2)
      assert :ok = Writer.persist(writer2, :tab_width, 4)

      token2 = make_ref()

      assert :ok =
               Writer.clear_options(writer2, [:theme],
                 expected_target: preflight2.target_info,
                 expected_stamp: preflight2.expected_stamp,
                 expected_content_hash: preflight2.expected_content_hash,
                 commit_observer: {self(), token2}
               )

      assert_receive {:clear_receipt, ^token2, receipt2}
      assert receipt2.bytes != preflight2.expected_bytes
      assert receipt2.bytes =~ "set :tab_width, 4"

      assert :ok = Writer.restore_cleared_overlay(writer2, receipt2)
      assert File.read!(gui2) == original2

      # Subcase 3: Originally missing overlay created during dirty clear is removed conditionally.
      gui3 = Path.join(root, "gui3.exs")
      writer3 = start_supervised!({Writer, name: nil, path: gui3, debounce_ms: 10_000}, id: :w_r3)
      assert :ok = Writer.persist(writer3, :wrap, true)
      token3 = make_ref()
      assert :ok = Writer.clear_options(writer3, [:theme], commit_observer: {self(), token3})
      assert_receive {:clear_receipt, ^token3, receipt3}
      assert receipt3.created?
      refute receipt3.pre_exists?
      assert File.exists?(gui3)

      # External edit to newly created file is preserved rather than removed.
      File.write!(gui3, "use Minga.Config\n\nset :tab_width, 8\n")
      assert {:error, :write_target_changed} = Writer.restore_cleared_overlay(writer3, receipt3)
      assert File.exists?(gui3)

      # When disk matches clear_receipt for a newly created overlay, rollback leaves it in place
      # and reports incomplete rollback with the exact target path.
      gui4 = Path.join(root, "gui4.exs")
      {:ok, %{target_path: resolved_gui4}} = Writer.resolve_target_location(gui4)
      writer4 = start_supervised!({Writer, name: nil, path: gui4, debounce_ms: 10_000}, id: :w_r4)
      assert :ok = Writer.persist(writer4, :wrap, true)
      token4 = make_ref()
      assert :ok = Writer.clear_options(writer4, [:theme], commit_observer: {self(), token4})
      assert_receive {:clear_receipt, ^token4, receipt4}
      assert File.exists?(gui4)

      assert {:error, {:incomplete_rollback, ^resolved_gui4}} =
               Writer.restore_cleared_overlay(writer4, receipt4)

      assert File.exists?(gui4)
      assert File.read!(gui4) =~ "set :wrap, true"

      # Subcase 4: Verified no-op clear emits noop? receipt and fails verify_clear_receipt if retargeted.
      gui5 = Path.join(root, "gui5.exs")
      writer5 = start_supervised!({Writer, name: nil, path: gui5, debounce_ms: 10_000}, id: :w_r5)
      assert {:ok, preflight5} = Writer.preflight_clear(writer5, [:theme], gui5)
      token5 = make_ref()
      assert :ok = Writer.clear_options(writer5, [:theme], commit_observer: {self(), token5})
      assert_receive {:clear_receipt, ^token5, receipt5}
      assert receipt5.noop?
      assert :ok = Writer.verify_clear_receipt(gui5, receipt5, preflight5)

      File.write!(gui5, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")

      assert {:error, :write_target_changed} =
               Writer.verify_clear_receipt(gui5, receipt5, preflight5)
    end

    test "clear_options reconciles {:ok, nil} post-commit stamp failure via staged_identity and handles unverified disk" do
      root = tmp_dir("writer-clear-nil-stamp")

      # Subcase A: post-commit stamp_fn fails after commit -> reconciled via staged_identity, Writer updates cleanly.
      gui1 = Path.join(root, "gui1.exs")
      File.write!(gui1, "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n")
      File.chmod!(gui1, 0o600)

      writer1 =
        start_supervised!({Writer, name: nil, path: gui1, debounce_ms: 10_000}, id: :w_nil1)

      token1 = make_ref()

      assert :ok =
               Writer.clear_options(writer1, [:theme],
                 commit_observer: {self(), token1},
                 stamp_fn: fn _path -> {:error, :eacces} end
               )

      assert_receive {:staged_identity, ^token1, staged_id1}
      assert_receive {:clear_receipt, ^token1, receipt1}
      assert receipt1.staged_identity == staged_id1
      refute Writer.pending?(writer1)
      refute File.read!(gui1) =~ "set :theme"

      assert :ok = Writer.persist(writer1, :tab_width, 4)
      assert :ok = Writer.flush(writer1)
      assert File.read!(gui1) =~ "set :tab_width, 4"
      refute File.read!(gui1) =~ "set :theme"

      # Subcase B: post-commit stamp_fn fails AND disk was replaced before reconciliation ->
      # Writer stays alive with dirty?: false and returns {:error, :write_outcome_unconfirmed} without clobbering.
      gui2 = Path.join(root, "gui2.exs")
      File.write!(gui2, "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n")
      File.chmod!(gui2, 0o600)

      writer2 =
        start_supervised!({Writer, name: nil, path: gui2, debounce_ms: 10_000}, id: :w_nil2)

      external2 = "use Minga.Config\n\nset :tab_width, 12\n"

      assert {:error, :write_outcome_unconfirmed} =
               Writer.clear_options(writer2, [:theme],
                 stamp_fn: fn _path ->
                   File.write!(gui2, external2)
                   {:error, :eacces}
                 end
               )

      refute Writer.pending?(writer2)
      assert File.read!(gui2) == external2
    end

    test "verify_cleared_overlay_with_receipt rejects identical-bytes external replacement on :worker_lost when staged_identity differs" do
      root = tmp_dir("writer-staged-identity-mismatch")
      gui_path = Path.join(root, "gui_settings.exs")

      File.write!(
        gui_path,
        "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      )

      File.chmod!(gui_path, 0o600)
      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      assert {:ok, preflight} = Writer.preflight_clear(writer, [:theme], gui_path)

      # Replace the file externally via a separate atomic save with identical expected_bytes.
      token = make_ref()

      assert :ok =
               Writer.write_target_preserving(
                 preflight.target_info,
                 preflight.expected_bytes,
                 nil,
                 expected_stamp: preflight.expected_stamp,
                 expected_content_hash: preflight.expected_content_hash,
                 commit_observer: {self(), token}
               )

      assert_receive {:staged_identity, ^token, actual_identity}
      other_identity = {0, 0, 999_999_999, :regular}
      refute actual_identity == other_identity

      assert {:committed, _receipt} =
               Writer.verify_cleared_overlay_with_receipt(
                 gui_path,
                 preflight,
                 :worker_lost,
                 {:known, actual_identity}
               )

      assert :ambiguous =
               Writer.verify_cleared_overlay_with_receipt(
                 gui_path,
                 preflight,
                 :worker_lost,
                 {:known, other_identity}
               )

      assert :ambiguous =
               Writer.verify_cleared_overlay_with_receipt(
                 gui_path,
                 preflight,
                 :worker_lost,
                 :missing
               )
    end

    test "restore_cleared_overlay preserves queued pre-clear edits and newer in-memory edits without losing restored options" do
      root = tmp_dir("writer-restore-pending-edits")

      # Subcase A: Queue wrap: true BEFORE clear_options([:theme]), then restore clear_receipt and flush.
      # Restored :theme AND acknowledged :wrap change must both survive on disk.
      gui1 = Path.join(root, "gui1.exs")
      original1 = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(gui1, original1)
      File.chmod!(gui1, 0o600)

      writer1 = start_supervised!({Writer, name: nil, path: gui1, debounce_ms: 10_000}, id: :w_p1)
      assert :ok = Writer.persist(writer1, :wrap, true)
      token1 = make_ref()
      assert :ok = Writer.clear_options(writer1, [:theme], commit_observer: {self(), token1})
      assert_receive {:clear_receipt, ^token1, receipt1}
      assert receipt1.pre_dirty_values == %{wrap: true}

      assert :ok = Writer.restore_cleared_overlay(writer1, receipt1)
      assert File.read!(gui1) == original1
      assert Writer.pending?(writer1)
      assert :ok = Writer.flush(writer1)

      flushed1 = File.read!(gui1)
      assert flushed1 =~ "set :theme, :catppuccin_latte"
      assert flushed1 =~ "set :wrap, true"

      # Subcase B: Clear [:theme], queue newer in-memory tab_width: 4 before restore_cleared_overlay, then flush.
      # Restored :theme AND newer :tab_width edit must both survive on disk.
      gui2 = Path.join(root, "gui2.exs")
      original2 = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(gui2, original2)
      File.chmod!(gui2, 0o600)

      writer2 = start_supervised!({Writer, name: nil, path: gui2, debounce_ms: 10_000}, id: :w_p2)
      token2 = make_ref()
      assert :ok = Writer.clear_options(writer2, [:theme], commit_observer: {self(), token2})
      assert_receive {:clear_receipt, ^token2, receipt2}

      assert :ok = Writer.persist(writer2, :tab_width, 4)
      assert :ok = Writer.restore_cleared_overlay(writer2, receipt2)
      assert File.read!(gui2) == original2
      assert Writer.pending?(writer2)
      assert :ok = Writer.flush(writer2)

      flushed2 = File.read!(gui2)
      assert flushed2 =~ "set :theme, :catppuccin_latte"
      assert flushed2 =~ "set :tab_width, 4"

      # Subcase C: Originally missing overlay with wrap: true queued before clear_options ->
      # restore_cleared_overlay leaves the created file in place (already holding wrap: true)
      # and returns {:incomplete_rollback, target_path}.
      gui3 = Path.join(root, "gui3.exs")
      {:ok, %{target_path: resolved_gui3}} = Writer.resolve_target_location(gui3)
      writer3 = start_supervised!({Writer, name: nil, path: gui3, debounce_ms: 10_000}, id: :w_p3)
      assert :ok = Writer.persist(writer3, :wrap, true)
      token3 = make_ref()
      assert :ok = Writer.clear_options(writer3, [:theme], commit_observer: {self(), token3})
      assert_receive {:clear_receipt, ^token3, receipt3}
      assert receipt3.created?
      refute receipt3.pre_exists?

      assert {:error, {:incomplete_rollback, ^resolved_gui3}} =
               Writer.restore_cleared_overlay(writer3, receipt3)

      assert File.exists?(gui3)
      assert File.read!(gui3) =~ "set :wrap, true"

      # Subcase D: Queued change to a setup-managed key (:theme) BEFORE clear_options is dropped
      # when clear succeeds, but preserved across restore_cleared_overlay and flushed cleanly.
      gui4 = Path.join(root, "gui4.exs")
      original4 = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(gui4, original4)
      File.chmod!(gui4, 0o600)

      writer4 = start_supervised!({Writer, name: nil, path: gui4, debounce_ms: 10_000}, id: :w_p4)
      assert :ok = Writer.persist(writer4, :theme, :catppuccin_frappe)
      token4 = make_ref()
      assert :ok = Writer.clear_options(writer4, [:theme], commit_observer: {self(), token4})
      assert_receive {:clear_receipt, ^token4, receipt4}
      assert receipt4.pre_dirty_values == %{theme: :catppuccin_frappe}
      refute Writer.pending?(writer4)
      refute File.read!(gui4) =~ "set :theme"

      assert :ok = Writer.restore_cleared_overlay(writer4, receipt4)
      assert File.read!(gui4) == original4
      assert Writer.pending?(writer4)
      assert :ok = Writer.flush(writer4)

      flushed4 = File.read!(gui4)
      assert flushed4 =~ "set :theme, :catppuccin_frappe"
      refute flushed4 =~ ":catppuccin_latte"

      # When clear succeeds without rollback, a subsequent unrelated save keeps :theme dropped.
      gui5 = Path.join(root, "gui5.exs")
      File.write!(gui5, original4)
      File.chmod!(gui5, 0o600)

      writer5 = start_supervised!({Writer, name: nil, path: gui5, debounce_ms: 10_000}, id: :w_p5)
      assert :ok = Writer.persist(writer5, :theme, :catppuccin_frappe)
      assert :ok = Writer.clear_options(writer5, [:theme])
      assert :ok = Writer.persist(writer5, :wrap, true)
      assert :ok = Writer.flush(writer5)

      flushed5 = File.read!(gui5)
      assert flushed5 =~ "set :wrap, true"
      refute flushed5 =~ "set :theme"

      # Subcase E: When symlink retargets before restore_cleared_overlay, Writer restores gui_a,
      # keeps gui_link -> gui_b, and requeues pre-clear edits to rebase cleanly onto gui_b on flush.
      gui6_a = Path.join(root, "gui6_a.exs")
      gui6_b = Path.join(root, "gui6_b.exs")
      gui6_link = Path.join(root, "gui6.exs")
      original6_a = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      original6_b = "use Minga.Config\n\nset :tab_width, 4\n"

      File.write!(gui6_a, original6_a)
      File.write!(gui6_b, original6_b)
      File.chmod!(gui6_a, 0o600)
      File.chmod!(gui6_b, 0o600)
      File.ln_s!(gui6_a, gui6_link)

      writer6 =
        start_supervised!({Writer, name: nil, path: gui6_link, debounce_ms: 10_000}, id: :w_p6)

      assert :ok = Writer.persist(writer6, :wrap, true)
      token6 = make_ref()
      assert :ok = Writer.clear_options(writer6, [:theme], commit_observer: {self(), token6})
      assert_receive {:clear_receipt, ^token6, receipt6}

      File.rm!(gui6_link)
      File.ln_s!(gui6_b, gui6_link)

      assert :ok = Writer.restore_cleared_overlay(writer6, receipt6)
      assert File.read!(gui6_a) == original6_a
      assert File.read_link!(gui6_link) == gui6_b
      assert Writer.pending?(writer6)
      assert :ok = Writer.flush(writer6)

      assert File.read!(gui6_a) == original6_a
      assert File.read_link!(gui6_link) == gui6_b
      flushed6_b = File.read!(gui6_b)
      assert flushed6_b =~ "set :tab_width, 4"
      assert flushed6_b =~ "set :wrap, true"
      refute flushed6_b =~ "set :theme"

      # Subcase F: When a newer Settings edit (wrap: false) is persisted and already flushed to
      # the retargeted target before restore_cleared_overlay, rollback must NOT replay the older
      # pre-clear wrap: true over it (while preserving other unreplaced pre-clear edits).
      gui7_a = Path.join(root, "gui7_a.exs")
      gui7_b = Path.join(root, "gui7_b.exs")
      gui7_link = Path.join(root, "gui7.exs")
      original7_a = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      original7_b = "use Minga.Config\n\nset :tab_width, 4\n"

      File.write!(gui7_a, original7_a)
      File.write!(gui7_b, original7_b)
      File.chmod!(gui7_a, 0o600)
      File.chmod!(gui7_b, 0o600)
      File.ln_s!(gui7_a, gui7_link)

      writer7 =
        start_supervised!({Writer, name: nil, path: gui7_link, debounce_ms: 10_000}, id: :w_p7)

      assert :ok = Writer.persist(writer7, :wrap, true)
      assert :ok = Writer.persist(writer7, :font_size, 15)
      token7 = make_ref()
      assert :ok = Writer.clear_options(writer7, [:theme], commit_observer: {self(), token7})
      assert_receive {:clear_receipt, ^token7, receipt7}

      File.rm!(gui7_link)
      File.ln_s!(gui7_b, gui7_link)

      assert :ok = Writer.persist(writer7, :wrap, false)
      assert :ok = Writer.flush(writer7)
      assert File.read!(gui7_b) =~ "set :wrap, false"

      assert :ok = Writer.restore_cleared_overlay(writer7, receipt7)
      assert File.read!(gui7_a) == original7_a
      assert File.read_link!(gui7_link) == gui7_b
      assert Writer.pending?(writer7)
      assert :ok = Writer.flush(writer7)

      flushed7_b = File.read!(gui7_b)
      assert flushed7_b =~ "set :tab_width, 4"
      assert flushed7_b =~ "set :wrap, false"
      assert flushed7_b =~ "set :font_size, 15"
      refute flushed7_b =~ "set :wrap, true"

      # When the only pre-clear edit was replaced and flushed to gui_b, rollback leaves no pending flush
      # and a subsequent unrelated flush keeps wrap: false.
      gui8_a = Path.join(root, "gui8_a.exs")
      gui8_b = Path.join(root, "gui8_b.exs")
      gui8_link = Path.join(root, "gui8.exs")

      File.write!(gui8_a, original7_a)
      File.write!(gui8_b, original7_b)
      File.chmod!(gui8_a, 0o600)
      File.chmod!(gui8_b, 0o600)
      File.ln_s!(gui8_a, gui8_link)

      writer8 =
        start_supervised!({Writer, name: nil, path: gui8_link, debounce_ms: 10_000}, id: :w_p8)

      assert :ok = Writer.persist(writer8, :wrap, true)
      token8 = make_ref()
      assert :ok = Writer.clear_options(writer8, [:theme], commit_observer: {self(), token8})
      assert_receive {:clear_receipt, ^token8, receipt8}

      File.rm!(gui8_link)
      File.ln_s!(gui8_b, gui8_link)

      assert :ok = Writer.persist(writer8, :wrap, false)
      assert :ok = Writer.flush(writer8)
      assert :ok = Writer.restore_cleared_overlay(writer8, receipt8)
      refute Writer.pending?(writer8)

      assert :ok = Writer.persist(writer8, :font_size, 16)
      assert :ok = Writer.flush(writer8)
      flushed8_b = File.read!(gui8_b)
      assert flushed8_b =~ "set :wrap, false"
      assert flushed8_b =~ "set :font_size, 16"
      refute flushed8_b =~ "set :wrap, true"

      # Subcase G: sync_restored_overlay preserves unreplaced pre-clear edits even if an unrelated
      # flush already advanced Writer's loaded_revision between verified disk restore and sync.
      gui9_a = Path.join(root, "gui9_a.exs")
      gui9_b = Path.join(root, "gui9_b.exs")
      gui9_link = Path.join(root, "gui9.exs")

      File.write!(gui9_a, original7_a)
      File.write!(gui9_b, original7_b)
      File.chmod!(gui9_a, 0o600)
      File.chmod!(gui9_b, 0o600)
      File.ln_s!(gui9_a, gui9_link)

      writer9 =
        start_supervised!({Writer, name: nil, path: gui9_link, debounce_ms: 10_000}, id: :w_p9)

      assert :ok = Writer.persist(writer9, :wrap, true)
      token9 = make_ref()
      assert :ok = Writer.clear_options(writer9, [:theme], commit_observer: {self(), token9})
      assert_receive {:clear_receipt, ^token9, receipt9}

      File.rm!(gui9_link)
      File.ln_s!(gui9_b, gui9_link)

      assert :ok = Writer.restore_cleared_overlay_target(receipt9)
      assert File.read!(gui9_a) == original7_a

      # Unrelated flush advances Writer's loaded_revision to gui9_b before sync_restored_overlay runs.
      assert :ok = Writer.persist(writer9, :tab_width, 8)
      assert :ok = Writer.flush(writer9)

      assert :ok = Writer.sync_restored_overlay(writer9, receipt9)
      assert Writer.pending?(writer9)
      assert :ok = Writer.flush(writer9)

      flushed9_b = File.read!(gui9_b)
      assert flushed9_b =~ "set :tab_width, 8"
      assert flushed9_b =~ "set :wrap, true"

      # Same-target sync after a post-restore flush also keeps the newer flushed baseline and requeues wrap.
      gui9c = Path.join(root, "gui9c.exs")
      File.write!(gui9c, original7_a)
      File.chmod!(gui9c, 0o600)

      writer9c =
        start_supervised!({Writer, name: nil, path: gui9c, debounce_ms: 10_000}, id: :w_p9c)

      assert :ok = Writer.persist(writer9c, :wrap, true)
      token9c = make_ref()
      assert :ok = Writer.clear_options(writer9c, [:theme], commit_observer: {self(), token9c})
      assert_receive {:clear_receipt, ^token9c, receipt9c}

      assert :ok = Writer.restore_cleared_overlay_target(receipt9c)
      assert :ok = Writer.persist(writer9c, :tab_width, 8)
      assert :ok = Writer.flush(writer9c)

      assert :ok = Writer.sync_restored_overlay(writer9c, receipt9c)
      assert Writer.pending?(writer9c)
      assert :ok = Writer.flush(writer9c)

      flushed9c = File.read!(gui9c)
      assert flushed9c =~ "set :theme, :catppuccin_latte"
      assert flushed9c =~ "set :tab_width, 8"
      assert flushed9c =~ "set :wrap, true"

      # Subcase H: Restarting Writer keeps transaction-scoped ledger versions so unreplaced
      # edits (font_size: 15) survive across restarts while newer wrap: false is preserved.
      gui10_a = Path.join(root, "gui10_a.exs")
      gui10_b = Path.join(root, "gui10_b.exs")
      gui10_link = Path.join(root, "gui10.exs")

      File.write!(gui10_a, original7_a)
      File.write!(gui10_b, original7_b)
      File.chmod!(gui10_a, 0o600)
      File.chmod!(gui10_b, 0o600)
      File.ln_s!(gui10_a, gui10_link)

      writer10_a =
        start_supervised!({Writer, name: nil, path: gui10_link, debounce_ms: 10_000}, id: :w_p10a)

      assert :ok = Writer.persist(writer10_a, :wrap, true)
      assert :ok = Writer.persist(writer10_a, :font_size, 15)
      token10 = make_ref()
      assert :ok = Writer.clear_options(writer10_a, [:theme], commit_observer: {self(), token10})
      assert_receive {:clear_receipt, ^token10, receipt10}

      File.rm!(gui10_link)
      File.ln_s!(gui10_b, gui10_link)
      :ok = stop_supervised(:w_p10a)

      writer10_b =
        start_supervised!({Writer, name: nil, path: gui10_link, debounce_ms: 10_000}, id: :w_p10b)

      assert :ok = Writer.persist(writer10_b, :wrap, false)
      assert :ok = Writer.flush(writer10_b)

      assert :ok = Writer.restore_cleared_overlay(writer10_b, receipt10)
      assert File.read!(gui10_a) == original7_a
      assert Writer.pending?(writer10_b)
      assert :ok = Writer.flush(writer10_b)

      flushed10_b = File.read!(gui10_b)
      assert flushed10_b =~ "set :tab_width, 4"
      assert flushed10_b =~ "set :wrap, false"
      assert flushed10_b =~ "set :font_size, 15"
      refute flushed10_b =~ "set :wrap, true"

      # Same-target Writer restart without intervening edit preserves queued font_size: 15.
      gui10s = Path.join(root, "gui10s.exs")
      File.write!(gui10s, original7_a)
      File.chmod!(gui10s, 0o600)

      writer10s_a =
        start_supervised!({Writer, name: nil, path: gui10s, debounce_ms: 10_000}, id: :w_p10sa)

      assert :ok = Writer.persist(writer10s_a, :font_size, 15)
      token10s = make_ref()

      assert :ok =
               Writer.clear_options(writer10s_a, [:theme], commit_observer: {self(), token10s})

      assert_receive {:clear_receipt, ^token10s, receipt10s}
      :ok = stop_supervised(:w_p10sa)

      writer10s_b =
        start_supervised!({Writer, name: nil, path: gui10s, debounce_ms: 10_000}, id: :w_p10sb)

      assert :ok = Writer.restore_cleared_overlay(writer10s_b, receipt10s)
      assert Writer.pending?(writer10s_b)
      assert :ok = Writer.flush(writer10s_b)
      flushed10s = File.read!(gui10s)
      assert flushed10s =~ "set :theme, :catppuccin_latte"
      assert flushed10s =~ "set :font_size, 15"

      # Subcase I: Across writer_a -> writer_b -> writer_c restarts, a clear or external delete
      # of :wrap never resurrects :wrap while preserving unreplaced font_size: 15.
      gui11_a = Path.join(root, "gui11_a.exs")
      gui11_b = Path.join(root, "gui11_b.exs")
      gui11_link = Path.join(root, "gui11.exs")

      File.write!(gui11_a, original7_a)
      File.write!(gui11_b, original7_b)
      File.chmod!(gui11_a, 0o600)
      File.chmod!(gui11_b, 0o600)
      File.ln_s!(gui11_a, gui11_link)

      writer11_a =
        start_supervised!({Writer, name: nil, path: gui11_link, debounce_ms: 10_000}, id: :w_p11a)

      assert :ok = Writer.persist(writer11_a, :wrap, true)
      token11 = make_ref()
      assert :ok = Writer.clear_options(writer11_a, [:theme], commit_observer: {self(), token11})
      assert_receive {:clear_receipt, ^token11, receipt11}

      File.rm!(gui11_link)
      File.ln_s!(gui11_b, gui11_link)
      :ok = stop_supervised(:w_p11a)

      writer11_b =
        start_supervised!({Writer, name: nil, path: gui11_link, debounce_ms: 10_000}, id: :w_p11b)

      assert :ok = Writer.persist(writer11_b, :wrap, false)
      assert :ok = Writer.flush(writer11_b)
      :ok = stop_supervised(:w_p11b)

      writer11_c =
        start_supervised!({Writer, name: nil, path: gui11_link, debounce_ms: 10_000}, id: :w_p11c)

      assert :ok = Writer.restore_cleared_overlay(writer11_c, receipt11)
      refute Writer.pending?(writer11_c)
      assert :ok = Writer.flush(writer11_c)

      flushed11_b = File.read!(gui11_b)
      assert flushed11_b =~ "set :tab_width, 4"
      assert flushed11_b =~ "set :wrap, false"
      refute flushed11_b =~ "set :wrap, true"

      # Post-restart clear_options([:wrap]) in writer_b followed by restart into writer_c
      # must not resurrect :wrap, while still keeping unreplaced font_size: 15.
      gui12_a = Path.join(root, "gui12_a.exs")
      gui12_b = Path.join(root, "gui12_b.exs")
      gui12_link = Path.join(root, "gui12.exs")

      File.write!(gui12_a, original7_a)
      File.write!(gui12_b, "use Minga.Config\n\nset :tab_width, 4\nset :wrap, true\n")
      File.chmod!(gui12_a, 0o600)
      File.chmod!(gui12_b, 0o600)
      File.ln_s!(gui12_a, gui12_link)

      writer12_a =
        start_supervised!({Writer, name: nil, path: gui12_link, debounce_ms: 10_000}, id: :w_p12a)

      assert :ok = Writer.persist(writer12_a, :wrap, true)
      assert :ok = Writer.persist(writer12_a, :font_size, 15)
      token12 = make_ref()
      assert :ok = Writer.clear_options(writer12_a, [:theme], commit_observer: {self(), token12})
      assert_receive {:clear_receipt, ^token12, receipt12}

      File.rm!(gui12_link)
      File.ln_s!(gui12_b, gui12_link)
      :ok = stop_supervised(:w_p12a)

      writer12_b =
        start_supervised!({Writer, name: nil, path: gui12_link, debounce_ms: 10_000}, id: :w_p12b)

      assert :ok = Writer.clear_options(writer12_b, [:wrap])
      :ok = stop_supervised(:w_p12b)

      writer12_c =
        start_supervised!({Writer, name: nil, path: gui12_link, debounce_ms: 10_000}, id: :w_p12c)

      assert :ok = Writer.restore_cleared_overlay(writer12_c, receipt12)
      assert File.read!(gui12_a) == original7_a
      assert Writer.pending?(writer12_c)
      assert :ok = Writer.flush(writer12_c)

      flushed12_b = File.read!(gui12_b)
      assert flushed12_b =~ "set :tab_width, 4"
      assert flushed12_b =~ "set :font_size, 15"
      refute flushed12_b =~ "set :wrap"

      # External deletion of :wrap from gui_b while writer_b is down also bumps :wrap on writer_c startup.
      gui12e_a = Path.join(root, "gui12e_a.exs")
      gui12e_b = Path.join(root, "gui12e_b.exs")
      gui12e_link = Path.join(root, "gui12e.exs")

      File.write!(gui12e_a, original7_a)
      File.write!(gui12e_b, "use Minga.Config\n\nset :tab_width, 4\nset :wrap, true\n")
      File.chmod!(gui12e_a, 0o600)
      File.chmod!(gui12e_b, 0o600)
      File.ln_s!(gui12e_a, gui12e_link)

      writer12e_a =
        start_supervised!({Writer, name: nil, path: gui12e_link, debounce_ms: 10_000},
          id: :w_12ea
        )

      assert :ok = Writer.persist(writer12e_a, :wrap, true)
      assert :ok = Writer.persist(writer12e_a, :font_size, 15)
      token12e = make_ref()

      assert :ok =
               Writer.clear_options(writer12e_a, [:theme], commit_observer: {self(), token12e})

      assert_receive {:clear_receipt, ^token12e, receipt12e}

      File.rm!(gui12e_link)
      File.ln_s!(gui12e_b, gui12e_link)
      :ok = stop_supervised(:w_12ea)

      _writer12e_b =
        start_supervised!({Writer, name: nil, path: gui12e_link, debounce_ms: 10_000},
          id: :w_12eb
        )

      :ok = stop_supervised(:w_12eb)
      # Externally remove :wrap from gui12e_b before writer12e_c starts.
      File.write!(gui12e_b, "use Minga.Config\n\nset :tab_width, 4\n")

      writer12e_c =
        start_supervised!({Writer, name: nil, path: gui12e_link, debounce_ms: 10_000},
          id: :w_12ec
        )

      assert :ok = Writer.restore_cleared_overlay(writer12e_c, receipt12e)
      assert :ok = Writer.flush(writer12e_c)
      flushed12e_b = File.read!(gui12e_b)
      assert flushed12e_b =~ "set :font_size, 15"
      refute flushed12e_b =~ "set :wrap"

      # Subcase J: Same-instance later clear_options([:wrap]) or reconcile_cleared_options([:wrap])
      # bumps key_versions[:wrap] so rolling back an earlier receipt does not resurrect wrap: true.
      gui13_a = Path.join(root, "gui13_a.exs")
      gui13_b = Path.join(root, "gui13_b.exs")
      gui13_link = Path.join(root, "gui13.exs")

      File.write!(gui13_a, original7_a)
      File.write!(gui13_b, "use Minga.Config\n\nset :tab_width, 4\nset :wrap, true\n")
      File.chmod!(gui13_a, 0o600)
      File.chmod!(gui13_b, 0o600)
      File.ln_s!(gui13_a, gui13_link)

      writer13 =
        start_supervised!({Writer, name: nil, path: gui13_link, debounce_ms: 10_000}, id: :w_p13)

      assert :ok = Writer.persist(writer13, :wrap, true)
      token13 = make_ref()
      assert :ok = Writer.clear_options(writer13, [:theme], commit_observer: {self(), token13})
      assert_receive {:clear_receipt, ^token13, receipt13}

      File.rm!(gui13_link)
      File.ln_s!(gui13_b, gui13_link)

      assert :ok = Writer.persist(writer13, :tab_width, 8)
      assert :ok = Writer.flush(writer13)
      assert :ok = Writer.clear_options(writer13, [:wrap])
      refute File.read!(gui13_b) =~ "set :wrap"

      assert :ok = Writer.restore_cleared_overlay(writer13, receipt13)
      assert File.read!(gui13_a) == original7_a
      refute Writer.pending?(writer13)
      assert :ok = Writer.flush(writer13)
      flushed13_b = File.read!(gui13_b)
      assert flushed13_b =~ "set :tab_width, 8"
      refute flushed13_b =~ "set :wrap"

      # Reconcile path (reconcile_cleared_options) also bumps key_versions for cleared keys.
      gui14_a = Path.join(root, "gui14_a.exs")
      gui14_b = Path.join(root, "gui14_b.exs")
      gui14_link = Path.join(root, "gui14.exs")

      File.write!(gui14_a, original7_a)
      File.write!(gui14_b, "use Minga.Config\n\nset :tab_width, 4\nset :wrap, true\n")
      File.chmod!(gui14_a, 0o600)
      File.chmod!(gui14_b, 0o600)
      File.ln_s!(gui14_a, gui14_link)

      writer14 =
        start_supervised!({Writer, name: nil, path: gui14_link, debounce_ms: 10_000}, id: :w_p14)

      assert :ok = Writer.persist(writer14, :wrap, true)
      token14 = make_ref()
      assert :ok = Writer.clear_options(writer14, [:theme], commit_observer: {self(), token14})
      assert_receive {:clear_receipt, ^token14, receipt14}

      File.rm!(gui14_link)
      File.ln_s!(gui14_b, gui14_link)

      assert :ok = Writer.persist(writer14, :tab_width, 8)
      assert :ok = Writer.flush(writer14)
      assert {:ok, preflight14} = Writer.preflight_clear(writer14, [:wrap], gui14_link)

      {:ok, target_info14} = Writer.inspect_target(gui14_link)
      :ok = Writer.write_target_preserving(target_info14, preflight14.expected_bytes)
      assert :ok = Writer.reconcile_cleared_options(writer14, [:wrap], preflight14)

      assert :ok = Writer.restore_cleared_overlay_target(receipt14)
      assert :ok = Writer.sync_restored_overlay(writer14, receipt14)
      refute Writer.pending?(writer14)
      assert :ok = Writer.flush(writer14)
      flushed14_b = File.read!(gui14_b)
      assert flushed14_b =~ "set :tab_width, 8"
      refute flushed14_b =~ "set :wrap"

      # Subcase K: Missing or mismatched history_epoch with queued pre-clear edits fails closed
      # and returns {:sync_failed, :history_unavailable, lost_keys} after restoring disk bytes.
      gui15_a = Path.join(root, "gui15_a.exs")
      gui15_b = Path.join(root, "gui15_b.exs")
      gui15_link = Path.join(root, "gui15.exs")

      File.write!(gui15_a, original7_a)
      File.write!(gui15_b, original7_b)
      File.chmod!(gui15_a, 0o600)
      File.chmod!(gui15_b, 0o600)
      File.ln_s!(gui15_a, gui15_link)

      ledger15_a = WriterHistory.create_ledger()
      ledger15_b = WriterHistory.create_ledger()

      on_exit(fn ->
        WriterHistory.delete_ledger(ledger15_a)
        WriterHistory.delete_ledger(ledger15_b)
      end)

      writer15_a =
        start_supervised!(
          {Writer, name: nil, path: gui15_link, debounce_ms: 10_000, history_ledger: ledger15_a},
          id: :w_p15a
        )

      assert :ok = Writer.persist(writer15_a, :wrap, true)
      assert :ok = Writer.persist(writer15_a, :font_size, 15)
      token15 = make_ref()
      assert :ok = Writer.clear_options(writer15_a, [:theme], commit_observer: {self(), token15})
      assert_receive {:clear_receipt, ^token15, receipt15}

      File.rm!(gui15_link)
      File.ln_s!(gui15_b, gui15_link)
      :ok = stop_supervised(:w_p15a)

      writer15_b =
        start_supervised!(
          {Writer, name: nil, path: gui15_link, debounce_ms: 10_000, history_ledger: ledger15_b},
          id: :w_p15b
        )

      assert {:error, {:sync_failed, :history_unavailable, [:font_size, :wrap]}} =
               Writer.restore_cleared_overlay(writer15_b, receipt15)

      assert File.read!(gui15_a) == original7_a
      refute Writer.pending?(writer15_b)
      assert File.read!(gui15_b) == original7_b

      # Subcase L: Retargeted sync with verified_restored?: true still requeues unreplaced edits
      # even when the former target received a harmless later edit after restore succeeded.
      gui16_a = Path.join(root, "gui16_a.exs")
      gui16_b = Path.join(root, "gui16_b.exs")
      gui16_link = Path.join(root, "gui16.exs")

      File.write!(gui16_a, original7_a)
      File.write!(gui16_b, original7_b)
      File.chmod!(gui16_a, 0o600)
      File.chmod!(gui16_b, 0o600)
      File.ln_s!(gui16_a, gui16_link)

      writer16 =
        start_supervised!({Writer, name: nil, path: gui16_link, debounce_ms: 10_000}, id: :w_p16)

      assert :ok = Writer.persist(writer16, :wrap, true)
      token16 = make_ref()
      assert :ok = Writer.clear_options(writer16, [:theme], commit_observer: {self(), token16})
      assert_receive {:clear_receipt, ^token16, receipt16}

      File.rm!(gui16_link)
      File.ln_s!(gui16_b, gui16_link)

      assert :ok = Writer.restore_cleared_overlay_target(receipt16)
      assert File.read!(gui16_a) == original7_a

      # Harmless edit lands on former target gui16_a AFTER restore succeeded.
      File.write!(gui16_a, "# harmless later comment\n" <> original7_a)

      assert :ok = Writer.sync_restored_overlay(writer16, receipt16, verified_restored?: true)
      assert Writer.pending?(writer16)
      assert :ok = Writer.flush(writer16)
      assert File.read!(gui16_b) =~ "set :wrap, true"

      # Restoring gui_a after writer_b loaded gui_b must not clobber gui_b's loaded snapshot in
      # WriterHistory: a subsequent external deletion of :wrap on gui_b + restart into writer_c
      # still bumps :wrap and preserves unreplaced font_size: 15 without resurrecting wrap: true.
      gui17_a = Path.join(root, "gui17_a.exs")
      gui17_b = Path.join(root, "gui17_b.exs")
      gui17_link = Path.join(root, "gui17.exs")

      File.write!(gui17_a, original7_a)
      File.write!(gui17_b, "use Minga.Config\n\nset :tab_width, 4\nset :wrap, false\n")
      File.chmod!(gui17_a, 0o600)
      File.chmod!(gui17_b, 0o600)
      File.ln_s!(gui17_a, gui17_link)

      writer17_a =
        start_supervised!({Writer, name: nil, path: gui17_link, debounce_ms: 10_000}, id: :w_p17a)

      assert :ok = Writer.persist(writer17_a, :wrap, true)
      assert :ok = Writer.persist(writer17_a, :font_size, 15)
      token17 = make_ref()
      assert :ok = Writer.clear_options(writer17_a, [:theme], commit_observer: {self(), token17})
      assert_receive {:clear_receipt, ^token17, receipt17}

      File.rm!(gui17_link)
      File.ln_s!(gui17_b, gui17_link)
      :ok = stop_supervised(:w_p17a)

      _writer17_b =
        start_supervised!({Writer, name: nil, path: gui17_link, debounce_ms: 10_000}, id: :w_p17b)

      :ok = stop_supervised(:w_p17b)
      assert :ok = Writer.restore_cleared_overlay_target(receipt17)
      assert File.read!(gui17_a) == original7_a

      # Externally delete :wrap from gui17_b before writer17_c starts.
      File.write!(gui17_b, "use Minga.Config\n\nset :tab_width, 4\n")

      writer17_c =
        start_supervised!({Writer, name: nil, path: gui17_link, debounce_ms: 10_000}, id: :w_p17c)

      assert :ok = Writer.sync_restored_overlay(writer17_c, receipt17, verified_restored?: true)
      assert Writer.pending?(writer17_c)
      assert :ok = Writer.flush(writer17_c)
      flushed17_b = File.read!(gui17_b)
      assert flushed17_b =~ "set :tab_width, 4"
      assert flushed17_b =~ "set :font_size, 15"
      refute flushed17_b =~ "set :wrap"

      # Subcase M: Writer.restore_cleared_overlay returns {:ok, :disk_only} when Writer is :noproc.
      gui18 = Path.join(root, "gui18.exs")
      original18 = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(gui18, original18)
      File.chmod!(gui18, 0o600)

      writer18 =
        start_supervised!({Writer, name: nil, path: gui18, debounce_ms: 10_000}, id: :w_p18)

      token18 = make_ref()
      assert :ok = Writer.clear_options(writer18, [:theme], commit_observer: {self(), token18})
      assert_receive {:clear_receipt, ^token18, receipt18}
      :ok = stop_supervised(:w_p18)
      assert {:ok, :disk_only} = Writer.restore_cleared_overlay(writer18, receipt18)
      assert File.read!(gui18) == original18

      # Subcase N: Pending rollback expectation in WriterHistory prevents a replacement Writer that
      # starts before finish_restored_snapshot runs from treating our own disk restore as an external edit,
      # while still catching genuinely external deletions that differ from expected restored values.
      gui19 = Path.join(root, "gui19.exs")
      File.write!(gui19, original18)
      File.chmod!(gui19, 0o600)

      writer19_a =
        start_supervised!({Writer, name: nil, path: gui19, debounce_ms: 10_000}, id: :w_19a)

      assert :ok = Writer.persist(writer19_a, :font_size, 15)
      token19 = make_ref()
      assert :ok = Writer.clear_options(writer19_a, [:theme], commit_observer: {self(), token19})
      assert_receive {:clear_receipt, ^token19, receipt19}
      :ok = stop_supervised(:w_19a)

      WriterHistory.record_pending_restore(
        WriterHistory.default_ledger(),
        receipt19.history_scope,
        receipt19.target_path,
        %{theme: :catppuccin_latte}
      )

      # Disk restore completes without old Writer calling finish_restored_snapshot.
      File.write!(gui19, original18)

      writer19_b =
        start_supervised!({Writer, name: nil, path: gui19, debounce_ms: 10_000}, id: :w_19b)

      assert :ok = Writer.sync_restored_overlay(writer19_b, receipt19, verified_restored?: true)
      assert Writer.pending?(writer19_b)
      assert :ok = Writer.flush(writer19_b)
      flushed19 = File.read!(gui19)
      assert flushed19 =~ "set :theme, :catppuccin_latte"
      assert flushed19 =~ "set :font_size, 15"

      # When disk differs from expected restored snapshot (e.g. external deletion of :wrap),
      # startup still bumps :wrap so an earlier receipt does not resurrect it.
      gui19e = Path.join(root, "gui19e.exs")
      original19e = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      File.write!(gui19e, original19e)
      File.chmod!(gui19e, 0o600)

      writer19e_a =
        start_supervised!({Writer, name: nil, path: gui19e, debounce_ms: 10_000}, id: :w_19ea)

      assert :ok = Writer.persist(writer19e_a, :wrap, true)
      assert :ok = Writer.persist(writer19e_a, :font_size, 15)
      token19e = make_ref()

      assert :ok =
               Writer.clear_options(writer19e_a, [:theme], commit_observer: {self(), token19e})

      assert_receive {:clear_receipt, ^token19e, receipt19e}
      :ok = stop_supervised(:w_19ea)

      WriterHistory.record_pending_restore(
        WriterHistory.default_ledger(),
        receipt19e.history_scope,
        receipt19e.target_path,
        %{theme: :catppuccin_latte, wrap: true}
      )

      # External edit deleted :wrap after rollback, so disk no longer matches expected_values.
      File.write!(gui19e, original18)

      writer19e_b =
        start_supervised!({Writer, name: nil, path: gui19e, debounce_ms: 10_000}, id: :w_19eb)

      assert :ok = Writer.sync_restored_overlay(writer19e_b, receipt19e, verified_restored?: true)
      assert :ok = Writer.flush(writer19e_b)
      flushed19e = File.read!(gui19e)
      assert flushed19e =~ "set :font_size, 15"
      refute flushed19e =~ "set :wrap"

      # Subcase O: Flushing onto a retargeted overlay via rebase_onto_target records versions for
      # external keys imported from gui_b (wrap: false) so rollback does not overwrite wrap: false
      # with stale queued wrap: true, while preserving unrelated queued font_size: 15.
      gui20_a = Path.join(root, "gui20_a.exs")
      gui20_b = Path.join(root, "gui20_b.exs")
      gui20_link = Path.join(root, "gui20.exs")

      File.write!(gui20_a, original7_a)
      File.write!(gui20_b, "use Minga.Config\n\nset :wrap, false\n")
      File.chmod!(gui20_a, 0o600)
      File.chmod!(gui20_b, 0o600)
      File.ln_s!(gui20_a, gui20_link)

      writer20 =
        start_supervised!({Writer, name: nil, path: gui20_link, debounce_ms: 10_000}, id: :w_p20)

      assert :ok = Writer.persist(writer20, :wrap, true)
      assert :ok = Writer.persist(writer20, :font_size, 15)
      token20 = make_ref()
      assert :ok = Writer.clear_options(writer20, [:theme], commit_observer: {self(), token20})
      assert_receive {:clear_receipt, ^token20, receipt20}

      File.rm!(gui20_link)
      File.ln_s!(gui20_b, gui20_link)

      assert :ok = Writer.persist(writer20, :tab_width, 8)
      assert :ok = Writer.flush(writer20)

      assert :ok = Writer.restore_cleared_overlay(writer20, receipt20)
      assert File.read!(gui20_a) == original7_a
      assert Writer.pending?(writer20)
      assert :ok = Writer.flush(writer20)

      flushed20_b = File.read!(gui20_b)
      assert flushed20_b =~ "set :wrap, false"
      assert flushed20_b =~ "set :tab_width, 8"
      assert flushed20_b =~ "set :font_size, 15"
      refute flushed20_b =~ "set :wrap, true"
    end

    test "pending_clear in WriterHistory preserves queued edits across post-rename restart matched by staged_identity" do
      root = tmp_dir("writer-pending-clear-recovery")
      ledger = WriterHistory.create_ledger()
      on_exit(fn -> WriterHistory.delete_ledger(ledger) end)

      gui_path = Path.join(root, "gui.exs")
      original = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(gui_path, original)
      File.chmod!(gui_path, 0o600)
      scope = gui_path

      writer_a =
        start_supervised!(
          {Writer,
           name: nil,
           path: gui_path,
           debounce_ms: 10_000,
           history_ledger: ledger,
           history_scope: scope},
          id: :w_pclear_a
        )

      assert :ok = Writer.persist(writer_a, :font_size, 15)
      token = make_ref()
      assert :ok = Writer.clear_options(writer_a, [:theme], commit_observer: {self(), token})
      assert_receive {:clear_intent, ^token, intent}
      assert_receive {:clear_receipt, ^token, receipt}
      :ok = stop_supervised(:w_pclear_a)

      # Simulate Writer exiting after native rename committed on disk but before post-commit history update.
      WriterHistory.record_snapshot(
        ledger,
        scope,
        receipt.target_path,
        %{theme: :catppuccin_latte}
      )

      WriterHistory.record_pending_clear(ledger, scope, %{
        target_path: receipt.target_path,
        expected_values: %{font_size: 15},
        names: [:theme],
        clear_seq: intent.clear_seq,
        staged_identity: intent.staged_identity,
        content_hash: intent.content_hash
      })

      writer_b =
        start_supervised!(
          {Writer,
           name: nil,
           path: gui_path,
           debounce_ms: 10_000,
           history_ledger: ledger,
           history_scope: scope},
          id: :w_pclear_b
        )

      # Roll back disk file to original and sync replacement Writer.
      File.write!(gui_path, original)

      WriterHistory.finish_restored_snapshot(
        ledger,
        scope,
        receipt.target_path,
        %{theme: :catppuccin_latte},
        true
      )

      assert :ok = Writer.sync_restored_overlay(writer_b, receipt, verified_restored?: true)
      assert Writer.pending?(writer_b)
      assert :ok = Writer.flush(writer_b)

      flushed = File.read!(gui_path)
      assert flushed =~ "set :theme, :catppuccin_latte"
      assert flushed =~ "set :font_size, 15"
      :ok = stop_supervised(:w_pclear_b)

      # Negative check: an external file with identical bytes but a mismatched inode must not match pending_clear.
      gui_spoof = Path.join(root, "gui_spoof.exs")
      File.write!(gui_spoof, receipt.bytes)
      File.chmod!(gui_spoof, 0o600)
      spoof_scope = gui_spoof
      {:ok, %{target_path: spoof_target}} = Writer.inspect_target(gui_spoof)

      WriterHistory.record_snapshot(
        ledger,
        spoof_scope,
        spoof_target,
        %{theme: :catppuccin_latte}
      )

      WriterHistory.record_pending_clear(ledger, spoof_scope, %{
        target_path: spoof_target,
        expected_values: %{font_size: 15},
        names: [:theme],
        clear_seq: intent.clear_seq,
        staged_identity: intent.staged_identity,
        content_hash: intent.content_hash
      })

      writer_spoof =
        start_supervised!(
          {Writer,
           name: nil,
           path: gui_spoof,
           debounce_ms: 10_000,
           history_ledger: ledger,
           history_scope: spoof_scope},
          id: :w_pclear_spoof
        )

      assert WriterHistory.key_version(ledger, spoof_scope, :font_size) > intent.clear_seq

      spoof_receipt = %{
        receipt
        | requested_path: gui_spoof,
          target_path: spoof_target,
          history_scope: spoof_scope
      }

      File.write!(gui_spoof, original)

      WriterHistory.finish_restored_snapshot(
        ledger,
        spoof_scope,
        spoof_target,
        %{theme: :catppuccin_latte},
        true
      )

      assert :ok =
               Writer.sync_restored_overlay(writer_spoof, spoof_receipt, verified_restored?: true)

      refute Writer.pending?(writer_spoof)
      assert :ok = Writer.flush(writer_spoof)
      refute File.read!(gui_spoof) =~ "set :font_size"
    end

    test "retarget compensation ahead of first flush imports active target before filtering receipt edits" do
      root = tmp_dir("writer-retarget-before-flush")
      gui_a = Path.join(root, "gui_a.exs")
      gui_b = Path.join(root, "gui_b.exs")
      gui_link = Path.join(root, "gui_settings.exs")

      original_a = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      original_b = "use Minga.Config\n\nset :wrap, false\n"
      File.write!(gui_a, original_a)
      File.write!(gui_b, original_b)
      File.chmod!(gui_a, 0o600)
      File.chmod!(gui_b, 0o600)
      File.ln_s!(gui_a, gui_link)

      writer =
        start_supervised!({Writer, name: nil, path: gui_link, debounce_ms: 10_000},
          id: :w_rt_no_flush
        )

      assert :ok = Writer.persist(writer, :wrap, true)
      assert :ok = Writer.persist(writer, :font_size, 15)
      token = make_ref()
      assert :ok = Writer.clear_options(writer, [:theme], commit_observer: {self(), token})
      assert_receive {:clear_receipt, ^token, receipt}

      # Retarget symlink to gui_b without any prior Writer.flush/1.
      File.rm!(gui_link)
      File.ln_s!(gui_b, gui_link)

      assert :ok = Writer.restore_cleared_overlay(writer, receipt)
      assert File.read!(gui_a) == original_a
      assert Writer.pending?(writer)
      assert :ok = Writer.flush(writer)

      flushed_b = File.read!(gui_b)
      assert flushed_b =~ "set :wrap, false"
      assert flushed_b =~ "set :font_size, 15"
      refute flushed_b =~ "set :wrap, true"
    end

    test "WriterHistory updates snapshot and retires pending_restore atomically in one ETS record" do
      root = tmp_dir("writer-history-atomic-snapshot")
      ledger = WriterHistory.create_ledger()
      on_exit(fn -> WriterHistory.delete_ledger(ledger) end)

      gui_path = Path.join(root, "gui.exs")
      original = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(gui_path, original)
      File.chmod!(gui_path, 0o600)

      writer_a =
        start_supervised!(
          {Writer,
           name: nil,
           path: gui_path,
           debounce_ms: 10_000,
           history_ledger: ledger,
           history_scope: gui_path},
          id: :w_atomic_a
        )

      assert :ok = Writer.persist(writer_a, :font_size, 15)
      token = make_ref()
      assert :ok = Writer.clear_options(writer_a, [:theme], commit_observer: {self(), token})
      assert_receive {:clear_receipt, ^token, receipt}
      :ok = stop_supervised(:w_atomic_a)

      target_path = receipt.target_path

      WriterHistory.record_pending_restore(
        ledger,
        gui_path,
        target_path,
        %{theme: :catppuccin_latte}
      )

      File.write!(gui_path, original)

      WriterHistory.finish_restored_snapshot(
        ledger,
        gui_path,
        target_path,
        %{theme: :catppuccin_latte},
        true
      )

      assert [{{:snapshot_state, ^gui_path}, snapshot_state}] =
               :ets.lookup(ledger, {:snapshot_state, gui_path})

      assert snapshot_state.pending_restore == nil
      assert snapshot_state.pending_clear == nil
      assert snapshot_state.loaded == {target_path, %{theme: :catppuccin_latte}}
      assert :ets.lookup(ledger, {:pending_restore, gui_path}) == []
      assert :ets.lookup(ledger, {:loaded_snapshot, gui_path}) == []

      # Also verify startup consumption retires pending_restore and installs loaded atomically.
      WriterHistory.record_pending_restore(
        ledger,
        gui_path,
        target_path,
        %{theme: :catppuccin_latte}
      )

      writer_b =
        start_supervised!(
          {Writer,
           name: nil,
           path: gui_path,
           debounce_ms: 10_000,
           history_ledger: ledger,
           history_scope: gui_path},
          id: :w_atomic_b
        )

      assert [{{:snapshot_state, ^gui_path}, after_startup}] =
               :ets.lookup(ledger, {:snapshot_state, gui_path})

      assert after_startup.pending_restore == nil
      assert after_startup.loaded == {target_path, %{theme: :catppuccin_latte}}
      assert :ok = Writer.sync_restored_overlay(writer_b, receipt, verified_restored?: true)
      assert :ok = Writer.flush(writer_b)
      assert File.read!(gui_path) =~ "set :font_size, 15"
    end

    test "fresh preflight_clear revalidates and reloads repaired 0o400 and 0o200 overlays while refusing mid-save changes" do
      root = tmp_dir("writer-repair-preflight")

      # Case 1: Loaded at mode 0o400 -> refused -> chmod 0o600 -> fresh preflight succeeds, mid-save change refused.
      gui_400 = Path.join(root, "gui_400.exs")
      original_400 = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      File.write!(gui_400, original_400)
      File.chmod!(gui_400, 0o400)

      writer_400 =
        start_supervised!({Writer, name: nil, path: gui_400, debounce_ms: 10_000},
          id: :w_400_repair
        )

      assert {:error, :eacces} = Writer.preflight_clear(writer_400, [:theme], gui_400)

      File.chmod!(gui_400, 0o600)
      assert {:ok, preflight_400} = Writer.preflight_clear(writer_400, [:theme], gui_400)
      assert preflight_400.expected_bytes =~ "set :wrap, true"
      refute preflight_400.expected_bytes =~ "set :theme"

      # A change during that save is still refused.
      File.chmod!(gui_400, 0o640)

      assert {:error, :write_target_changed} =
               Writer.clear_options(
                 writer_400,
                 [:theme],
                 expected_target: preflight_400.target_info,
                 expected_stamp: preflight_400.expected_stamp,
                 expected_content_hash: preflight_400.expected_content_hash
               )

      assert File.read!(gui_400) == original_400

      # Case 2: Clean retry after 0o400 -> 0o600 repair commits cleanly and preserves :wrap.
      gui_400_ok = Path.join(root, "gui_400_ok.exs")
      File.write!(gui_400_ok, original_400)
      File.chmod!(gui_400_ok, 0o400)

      writer_400_ok =
        start_supervised!({Writer, name: nil, path: gui_400_ok, debounce_ms: 10_000},
          id: :w_400_ok
        )

      assert {:error, :eacces} = Writer.preflight_clear(writer_400_ok, [:theme], gui_400_ok)
      File.chmod!(gui_400_ok, 0o600)
      assert {:ok, preflight_ok} = Writer.preflight_clear(writer_400_ok, [:theme], gui_400_ok)

      assert :ok =
               Writer.clear_options(
                 writer_400_ok,
                 [:theme],
                 expected_target: preflight_ok.target_info,
                 expected_stamp: preflight_ok.expected_stamp,
                 expected_content_hash: preflight_ok.expected_content_hash
               )

      saved_400 = File.read!(gui_400_ok)
      assert saved_400 =~ "set :wrap, true"
      refute saved_400 =~ "set :theme"

      # Case 3: Loaded at unreadable mode 0o200 -> refused -> chmod 0o600 -> fresh preflight reloads and succeeds.
      gui_200 = Path.join(root, "gui_200.exs")
      File.write!(gui_200, original_400)
      File.chmod!(gui_200, 0o200)
      on_exit(fn -> File.chmod(gui_200, 0o600) end)

      writer_200 =
        start_supervised!({Writer, name: nil, path: gui_200, debounce_ms: 10_000},
          id: :w_200_repair
        )

      assert {:error, :eacces} = Writer.preflight_clear(writer_200, [:theme], gui_200)
      File.chmod!(gui_200, 0o600)
      assert {:ok, preflight_200} = Writer.preflight_clear(writer_200, [:theme], gui_200)

      assert :ok =
               Writer.clear_options(
                 writer_200,
                 [:theme],
                 expected_target: preflight_200.target_info,
                 expected_stamp: preflight_200.expected_stamp,
                 expected_content_hash: preflight_200.expected_content_hash
               )

      saved_200 = File.read!(gui_200)
      assert saved_200 =~ "set :wrap, true"
      refute saved_200 =~ "set :theme"
    end

    test "reconcile_cleared_options preserves original clear_seq when replacement starts before clear publication" do
      root = tmp_dir("writer-reconcile-before-pub")
      ledger = WriterHistory.create_ledger()
      on_exit(fn -> WriterHistory.delete_ledger(ledger) end)

      gui_path = Path.join(root, "gui.exs")
      original = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(gui_path, original)
      File.chmod!(gui_path, 0o600)

      # Subcase A: replacement Writer starts before helper publishes clear, reconciles after publication,
      # and keeps original clear_seq so rollback + sync preserves pre-clear queued :theme and :font_size.
      writer_a =
        start_supervised!(
          {Writer,
           name: nil,
           path: gui_path,
           debounce_ms: 10_000,
           history_ledger: ledger,
           history_scope: gui_path},
          id: :w_prepub_a
        )

      assert :ok = Writer.persist(writer_a, :theme, :nord)
      assert :ok = Writer.persist(writer_a, :font_size, 15)
      assert {:ok, preflight} = Writer.preflight_clear(writer_a, [:theme], gui_path)

      token = make_ref()
      assert :ok = Writer.clear_options(writer_a, [:theme], commit_observer: {self(), token})
      assert_receive {:clear_intent, ^token, intent}
      assert_receive {:clear_receipt, ^token, receipt}
      committed_bytes = File.read!(gui_path)
      :ok = stop_supervised(:w_prepub_a)

      # Rewind disk + history to pre-publication state (writer_a exited before helper published clear).
      File.write!(gui_path, original)

      WriterHistory.record_snapshot(ledger, gui_path, receipt.target_path, %{
        theme: :catppuccin_latte
      })

      writer_b =
        start_supervised!(
          {Writer,
           name: nil,
           path: gui_path,
           debounce_ms: 10_000,
           history_ledger: ledger,
           history_scope: gui_path},
          id: :w_prepub_b
        )

      # Helper publishes the clear after writer_b already started on pre-clear disk.
      File.write!(gui_path, committed_bytes)
      preflight_with_intent = Map.put(preflight, :clear_intent, intent)
      assert :ok = Writer.reconcile_cleared_options(writer_b, [:theme], preflight_with_intent)
      assert WriterHistory.key_version(ledger, gui_path, :theme) == intent.clear_seq

      # Roll back overlay and sync replacement Writer: both :theme => :nord and :font_size => 15 survive.
      File.write!(gui_path, original)

      WriterHistory.finish_restored_snapshot(
        ledger,
        gui_path,
        receipt.target_path,
        %{theme: :catppuccin_latte},
        true
      )

      assert :ok = Writer.sync_restored_overlay(writer_b, receipt, verified_restored?: true)
      assert Writer.pending?(writer_b)
      assert :ok = Writer.flush(writer_b)
      flushed = File.read!(gui_path)
      assert flushed =~ "set :theme, :nord"
      assert flushed =~ "set :font_size, 15"
      :ok = stop_supervised(:w_prepub_b)

      # Subcase B: genuine newer edit to :theme persisted on writer_b before publication is preserved
      # across reconcile_cleared_options and wins over pre-clear :nord on rollback.
      gui_b = Path.join(root, "gui_b.exs")
      File.write!(gui_b, original)
      File.chmod!(gui_b, 0o600)

      writer_b1 =
        start_supervised!(
          {Writer,
           name: nil,
           path: gui_b,
           debounce_ms: 10_000,
           history_ledger: ledger,
           history_scope: gui_b},
          id: :w_prepub_b1
        )

      assert :ok = Writer.persist(writer_b1, :theme, :nord)
      assert {:ok, preflight_b} = Writer.preflight_clear(writer_b1, [:theme], gui_b)
      token_b = make_ref()
      assert :ok = Writer.clear_options(writer_b1, [:theme], commit_observer: {self(), token_b})
      assert_receive {:clear_intent, ^token_b, intent_b}
      assert_receive {:clear_receipt, ^token_b, receipt_b}
      committed_b = File.read!(gui_b)
      :ok = stop_supervised(:w_prepub_b1)

      File.write!(gui_b, original)

      WriterHistory.record_snapshot(ledger, gui_b, receipt_b.target_path, %{
        theme: :catppuccin_latte
      })

      writer_b2 =
        start_supervised!(
          {Writer,
           name: nil,
           path: gui_b,
           debounce_ms: 10_000,
           history_ledger: ledger,
           history_scope: gui_b},
          id: :w_prepub_b2
        )

      assert :ok = Writer.persist(writer_b2, :theme, :doom_one)
      File.write!(gui_b, committed_b)

      assert :ok =
               Writer.reconcile_cleared_options(
                 writer_b2,
                 [:theme],
                 Map.put(preflight_b, :clear_intent, intent_b)
               )

      assert WriterHistory.key_version(ledger, gui_b, :theme) > intent_b.clear_seq

      File.write!(gui_b, original)

      WriterHistory.finish_restored_snapshot(
        ledger,
        gui_b,
        receipt_b.target_path,
        %{theme: :catppuccin_latte},
        true
      )

      assert :ok = Writer.sync_restored_overlay(writer_b2, receipt_b, verified_restored?: true)
      assert :ok = Writer.flush(writer_b2)
      assert File.read!(gui_b) =~ "set :theme, :doom_one"
    end

    test "flush parks edits without dropping them when overlay resolves to blocked config_path and re-allows flush once repaired" do
      root = tmp_dir("writer-shared-config-park")
      config_path = Path.join(root, "config.exs")
      gui_a = Path.join(root, "gui_a.exs")
      gui_link = Path.join(root, "gui_settings.exs")

      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)
      File.write!(gui_a, original_gui)
      File.chmod!(config_path, 0o600)
      File.chmod!(gui_a, 0o600)
      File.ln_s!(gui_a, gui_link)

      writer =
        start_supervised!(
          {Writer, name: nil, path: gui_link, config_path: config_path, debounce_ms: 10_000},
          id: :w_shared_park
        )

      assert :ok = Writer.persist(writer, :font_size, 15)
      assert Writer.pending?(writer)

      # Retarget gui_settings.exs symlink onto config.exs, flush is refused and parked safely.
      File.rm!(gui_link)
      File.ln_s!(config_path, gui_link)
      assert :ok = Writer.flush(writer)
      assert File.read!(config_path) == original_config
      refute Writer.pending?(writer)

      # Also verify clear_options before_commit retargeting onto config.exs is refused before commit.
      File.rm!(gui_link)
      File.ln_s!(gui_a, gui_link)

      assert {:error, :write_target_changed} =
               Writer.clear_options(writer, [:theme],
                 before_commit: fn ->
                   File.rm!(gui_link)
                   File.ln_s!(config_path, gui_link)
                 end
               )

      assert File.read!(config_path) == original_config

      # Repair symlink back to gui_a and verify parked :font_size => 15 was retained and flushes cleanly.
      File.rm!(gui_link)
      File.ln_s!(gui_a, gui_link)
      assert :ok = Writer.flush(writer)
      assert File.read!(gui_a) =~ "set :font_size, 15"
    end

    test "preflight_clear captures writer_instance and queued edits and clear_options refuses :writer_restarted" do
      root = tmp_dir("writer-preflight-fence")
      gui_path = Path.join(root, "gui_settings.exs")

      File.write!(
        gui_path,
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      )

      File.chmod!(gui_path, 0o600)

      {:ok, writer_a} = GenServer.start(Writer, path: gui_path, debounce_ms: 10_000)

      on_exit(fn ->
        if Process.alive?(writer_a), do: GenServer.stop(writer_a, :normal, 1_000)
      end)

      assert :ok = Writer.persist(writer_a, :tab_width, 4)

      assert {:ok, preflight} = Writer.preflight_clear(writer_a, [:theme], gui_path)
      assert is_integer(preflight.writer_instance)
      assert preflight.pre_dirty_values == %{tab_width: 4}

      Process.exit(writer_a, :kill)
      ref = Process.monitor(writer_a)
      assert_receive {:DOWN, ^ref, :process, ^writer_a, _reason}

      writer_b =
        start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000},
          id: :writer_fence_b
        )

      assert {:error, :writer_restarted} =
               Writer.clear_options(writer_b, [:theme],
                 expected_writer_instance: preflight.writer_instance,
                 expected_target: preflight.target_info,
                 expected_stamp: preflight.expected_stamp,
                 expected_content_hash: preflight.expected_content_hash
               )

      assert File.read!(gui_path) =~ "set :theme, :catppuccin_latte"
    end

    test "restore_cleared_overlay_target for newly-created overlay leaves file in place with incomplete rollback and preserves newer replacements" do
      root = tmp_dir("writer-restore-created-race")
      gui_path = Path.join(root, "gui_settings.exs")
      {:ok, %{target_path: resolved_gui}} = Writer.resolve_target_location(gui_path)
      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      assert :ok = Writer.persist(writer, :wrap, true)
      token = make_ref()
      assert :ok = Writer.clear_options(writer, [:theme], commit_observer: {self(), token})
      assert_receive {:clear_receipt, ^token, %{pre_exists?: false, created?: true} = receipt}

      assert {:error, {:incomplete_rollback, ^resolved_gui}} =
               Writer.restore_cleared_overlay_target(receipt)

      assert File.read!(gui_path) =~ "set :wrap, true"

      newer = "use Minga.Config\n\nset :font_size, 19\n"
      {:ok, info} = Writer.inspect_target(gui_path)
      :ok = Writer.write_target_preserving(info, newer)

      assert {:error, :write_target_changed} = Writer.restore_cleared_overlay_target(receipt)
      assert File.read!(gui_path) == newer
    end

    test "retargeted restore re-records restored edits into WriterHistory for later restarts without beating newer edits" do
      root = tmp_dir("writer-restore-rehistory")
      ledger = WriterHistory.create_ledger()
      on_exit(fn -> WriterHistory.delete_ledger(ledger) end)

      gui_a = Path.join(root, "gui_a.exs")
      gui_b = Path.join(root, "gui_b.exs")
      gui_link = Path.join(root, "gui.exs")
      original_a = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      original_b = "use Minga.Config\n\nset :tab_width, 4\n"

      File.write!(gui_a, original_a)
      File.write!(gui_b, original_b)
      File.chmod!(gui_a, 0o600)
      File.chmod!(gui_b, 0o600)
      File.ln_s!(gui_a, gui_link)
      scope = gui_link

      {:ok, writer_1} =
        GenServer.start(Writer,
          name: nil,
          path: gui_link,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: scope
        )

      assert :ok = Writer.persist(writer_1, :font_size, 15)
      token = make_ref()
      assert :ok = Writer.clear_options(writer_1, [:theme], commit_observer: {self(), token})
      assert_receive {:clear_receipt, ^token, receipt}
      :ok = GenServer.stop(writer_1, :normal)

      File.rm!(gui_link)
      File.ln_s!(gui_b, gui_link)

      {:ok, writer_2} =
        GenServer.start(Writer,
          name: nil,
          path: gui_link,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: scope
        )

      assert :ok = Writer.restore_cleared_overlay(writer_2, receipt)
      assert File.read!(gui_a) == original_a
      assert Writer.pending?(writer_2)
      assert %{font_size: {15, _seq}} = WriterHistory.queued_edits(ledger, scope)

      # Kill the first replacement Writer before debounce and verify a second replacement
      # recovers and flushes :font_size, then retires it from WriterHistory.
      ref_2 = Process.monitor(writer_2)
      Process.exit(writer_2, :kill)
      assert_receive {:DOWN, ^ref_2, :process, ^writer_2, :killed}

      {:ok, writer_3} =
        GenServer.start(Writer,
          name: nil,
          path: gui_link,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: scope
        )

      on_exit(fn -> if Process.alive?(writer_3), do: GenServer.stop(writer_3, :normal, 1_000) end)

      assert Writer.pending?(writer_3)
      assert :ok = Writer.flush(writer_3)
      flushed_b = File.read!(gui_b)
      assert flushed_b =~ "set :font_size, 15"
      assert flushed_b =~ "set :tab_width, 4"
      assert WriterHistory.queued_edits(ledger, scope) == %{}

      # A newer edit already recorded in WriterHistory is never beaten by re-recording an older receipt.
      newer_seq = System.unique_integer([:monotonic, :positive])
      WriterHistory.record_queued_edits(ledger, scope, %{font_size: 20}, newer_seq)
      assert :ok = Writer.sync_restored_overlay(writer_3, receipt, verified_restored?: true)
      assert %{font_size: {20, ^newer_seq}} = WriterHistory.queued_edits(ledger, scope)
    end

    test "same-Writer restore of a managed edit uses recovered sequence in WriterHistory while newer local edits win" do
      root = tmp_dir("writer-same-managed-restore")
      ledger = WriterHistory.create_ledger()
      on_exit(fn -> WriterHistory.delete_ledger(ledger) end)

      gui_path = Path.join(root, "gui.exs")
      original = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(gui_path, original)
      File.chmod!(gui_path, 0o600)
      scope = gui_path

      {:ok, writer_1} =
        GenServer.start(Writer,
          name: nil,
          path: gui_path,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: scope
        )

      assert :ok = Writer.persist(writer_1, :theme, :astrodark)
      token = make_ref()
      assert :ok = Writer.clear_options(writer_1, [:theme], commit_observer: {self(), token})
      assert_receive {:clear_receipt, ^token, receipt}
      assert WriterHistory.queued_edits(ledger, scope) == %{}

      assert :ok = Writer.restore_cleared_overlay(writer_1, receipt)
      assert Writer.pending?(writer_1)
      assert %{theme: {:astrodark, _seq}} = WriterHistory.queued_edits(ledger, scope)

      ref_1 = Process.monitor(writer_1)
      Process.exit(writer_1, :kill)
      assert_receive {:DOWN, ^ref_1, :process, ^writer_1, :killed}

      {:ok, writer_2} =
        GenServer.start(Writer,
          name: nil,
          path: gui_path,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: scope
        )

      assert Writer.pending?(writer_2)
      assert :ok = Writer.flush(writer_2)
      assert File.read!(gui_path) =~ "set :theme, :astrodark"
      assert WriterHistory.queued_edits(ledger, scope) == %{}

      # If a newer explicit edit is queued after clear_options, restore preserves that newer edit and seq.
      assert :ok = Writer.persist(writer_2, :theme, :catppuccin_latte)
      token2 = make_ref()
      assert :ok = Writer.clear_options(writer_2, [:theme], commit_observer: {self(), token2})
      assert_receive {:clear_receipt, ^token2, receipt2}
      assert :ok = Writer.persist(writer_2, :theme, :catppuccin_frappe)
      assert :ok = Writer.restore_cleared_overlay(writer_2, receipt2)
      assert %{theme: {:catppuccin_frappe, _seq2}} = WriterHistory.queued_edits(ledger, scope)

      ref_2 = Process.monitor(writer_2)
      Process.exit(writer_2, :kill)
      assert_receive {:DOWN, ^ref_2, :process, ^writer_2, :killed}

      {:ok, writer_3} =
        GenServer.start(Writer,
          name: nil,
          path: gui_path,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: scope
        )

      on_exit(fn -> if Process.alive?(writer_3), do: GenServer.stop(writer_3, :normal, 1_000) end)

      assert :ok = Writer.flush(writer_3)
      assert File.read!(gui_path) =~ "set :theme, :catppuccin_frappe"
      assert WriterHistory.queued_edits(ledger, scope) == %{}
    end

    test "preflight_clear recovers eligible WriterHistory edits after repairing an unwritable overlay without clobbering newer local edits" do
      root = tmp_dir("writer-repair-recover-history")
      ledger = WriterHistory.create_ledger()
      on_exit(fn -> WriterHistory.delete_ledger(ledger) end)

      gui_path = Path.join(root, "gui.exs")
      original = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(gui_path, original)
      File.chmod!(gui_path, 0o600)
      scope = gui_path

      {:ok, writer_1} =
        GenServer.start(Writer,
          name: nil,
          path: gui_path,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: scope
        )

      assert :ok = Writer.persist(writer_1, :tab_width, 8)
      assert :ok = Writer.persist(writer_1, :wrap, true)
      ref_1 = Process.monitor(writer_1)
      Process.exit(writer_1, :kill)
      assert_receive {:DOWN, ^ref_1, :process, ^writer_1, :killed}

      File.chmod!(gui_path, 0o400)

      {:ok, writer_2} =
        GenServer.start(Writer,
          name: nil,
          path: gui_path,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: scope
        )

      refute Writer.pending?(writer_2)
      assert :ok = Writer.persist(writer_2, :wrap, false)

      File.chmod!(gui_path, 0o600)

      assert {:ok, preflight} = Writer.preflight_clear(writer_2, [:theme], gui_path)
      assert Writer.pending?(writer_2)
      assert preflight.pre_dirty_values == %{tab_width: 8, wrap: false}
      assert preflight.expected_bytes =~ "set :tab_width, 8"
      assert preflight.expected_bytes =~ "set :wrap, false"

      assert :ok =
               Writer.clear_options(writer_2, [:theme],
                 expected_target: preflight.target_info,
                 expected_stamp: preflight.expected_stamp,
                 expected_content_hash: preflight.expected_content_hash,
                 expected_mode: 0o600,
                 started_seq: preflight.clear_seq,
                 expected_writer_instance: preflight.writer_instance
               )

      ref_2 = Process.monitor(writer_2)
      Process.exit(writer_2, :kill)
      assert_receive {:DOWN, ^ref_2, :process, ^writer_2, :killed}

      {:ok, writer_3} =
        GenServer.start(Writer,
          name: nil,
          path: gui_path,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: scope
        )

      on_exit(fn -> if Process.alive?(writer_3), do: GenServer.stop(writer_3, :normal, 1_000) end)

      assert :ok = Writer.flush(writer_3)
      flushed = File.read!(gui_path)
      assert flushed =~ "set :tab_width, 8"
      assert flushed =~ "set :wrap, false"
      refute flushed =~ "set :theme"
      assert WriterHistory.queued_edits(ledger, scope) == %{}
    end

    test "repairing a malformed overlay preserves live locally queued edits across subsequent Writer restart" do
      root = tmp_dir("writer-repair-malformed-live")
      ledger = WriterHistory.create_ledger()
      on_exit(fn -> WriterHistory.delete_ledger(ledger) end)

      gui_path = Path.join(root, "gui.exs")
      File.write!(gui_path, "use Minga.Config\n\nset :tab_width, 4\n")
      File.chmod!(gui_path, 0o600)
      scope = gui_path

      {:ok, writer_1} =
        GenServer.start(Writer,
          name: nil,
          path: gui_path,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: scope
        )

      :ok = GenServer.stop(writer_1, :normal)

      File.write!(gui_path, "use Minga.Config\nset :tab_width, (\n")
      File.chmod!(gui_path, 0o600)

      {:ok, writer_2} =
        GenServer.start(Writer,
          name: nil,
          path: gui_path,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: scope
        )

      assert :ok = Writer.persist(writer_2, :tab_width, 8)

      File.write!(gui_path, "use Minga.Config\n\nset :tab_width, 6\n")
      File.chmod!(gui_path, 0o600)

      assert {:ok, preflight} = Writer.preflight_clear(writer_2, [:theme], gui_path)
      assert preflight.pre_dirty_values == %{tab_width: 8}
      assert preflight.expected_bytes =~ "set :tab_width, 8"
      assert %{tab_width: {8, _seq}} = WriterHistory.queued_edits(ledger, scope)

      ref_2 = Process.monitor(writer_2)
      Process.exit(writer_2, :kill)
      assert_receive {:DOWN, ^ref_2, :process, ^writer_2, :killed}

      {:ok, writer_3} =
        GenServer.start(Writer,
          name: nil,
          path: gui_path,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: scope
        )

      on_exit(fn -> if Process.alive?(writer_3), do: GenServer.stop(writer_3, :normal, 1_000) end)

      assert Writer.pending?(writer_3)
      assert :ok = Writer.flush(writer_3)
      flushed = File.read!(gui_path)
      assert flushed =~ "set :tab_width, 8"
      refute flushed =~ "set :tab_width, 6"
      assert WriterHistory.queued_edits(ledger, scope) == %{}
    end

    test "repairing a malformed overlay preserves original acceptance sequence so pre-Finish overrides still clear" do
      root = tmp_dir("writer-repair-preserve-persist-seq")
      ledger = WriterHistory.create_ledger()
      on_exit(fn -> WriterHistory.delete_ledger(ledger) end)

      gui_path = Path.join(root, "gui.exs")
      File.write!(gui_path, "use Minga.Config\nset :tab_width, (\n")
      File.chmod!(gui_path, 0o600)
      scope = gui_path

      {:ok, writer} =
        GenServer.start(Writer,
          name: nil,
          path: gui_path,
          debounce_ms: 10_000,
          history_ledger: ledger,
          history_scope: scope
        )

      on_exit(fn -> if Process.alive?(writer), do: GenServer.stop(writer, :normal, 1_000) end)

      assert :ok = Writer.persist(writer, :theme, :astrodark)
      assert :ok = Writer.persist(writer, :tab_width, 8)
      started_seq = System.unique_integer([:monotonic, :positive])

      # Post-Finish choice accepted after started_seq should still be preserved, while pre-Finish :theme clears.
      assert :ok = Writer.persist(writer, :editing_model, :cua)

      assert {:error, :unsupported_overlay} =
               Writer.preflight_clear(writer, [:theme, :editing_model], gui_path)

      File.write!(
        gui_path,
        "use Minga.Config\n\nset :tab_width, 6\nset :theme, :catppuccin_latte\n"
      )

      File.chmod!(gui_path, 0o600)

      assert {:ok, preflight} =
               Writer.preflight_clear(writer, [:theme, :editing_model], gui_path,
                 started_seq: started_seq
               )

      assert preflight.expected_bytes =~ "set :tab_width, 8"
      assert preflight.expected_bytes =~ "set :editing_model, :cua"
      refute preflight.expected_bytes =~ "set :theme"

      assert :ok =
               Writer.clear_options(writer, [:theme, :editing_model],
                 expected_target: preflight.target_info,
                 expected_stamp: preflight.expected_stamp,
                 expected_content_hash: preflight.expected_content_hash,
                 expected_mode: 0o600,
                 started_seq: started_seq,
                 expected_writer_instance: preflight.writer_instance
               )

      cleared = File.read!(gui_path)
      assert cleared =~ "set :tab_width, 8"
      assert cleared =~ "set :editing_model, :cua"
      refute cleared =~ "set :theme"
    end
  end

  defp tmp_dir(prefix) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    dir = Path.join(System.tmp_dir!(), "#{prefix}-#{suffix}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o755)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp tmp_path(name) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    dir = Path.join(System.tmp_dir!(), "minga-writer-test-#{suffix}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o755)
    on_exit(fn -> File.rm_rf(dir) end)
    Path.join(dir, name)
  end
end
