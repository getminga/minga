defmodule Minga.CLI.InstallerTest do
  use ExUnit.Case, async: true

  alias Minga.CLI.Installer

  defp stat(type), do: %File.Stat{type: type}

  defp base_opts(overrides) do
    Keyword.merge(
      [
        install_dir: "/home/dev/.local/bin",
        path_dirs: ["/usr/local/bin", "/usr/bin", "/home/dev/.local/bin"],
        target_path: "/Applications/Minga.app/Contents/Resources/bin/minga",
        env_fun: fn _key -> nil end,
        root_dir_fun: fn -> "" end,
        stat_fun: fn _path -> {:ok, %File.Stat{type: :regular, mode: 0o100755}} end,
        lstat_fun: fn _path -> {:error, :enoent} end,
        read_link_fun: fn _path -> {:error, :enoent} end,
        mkdir_p_fun: fn _dir -> :ok end,
        ln_s_fun: fn _target, _path -> :ok end,
        rm_fun: fn _path -> :ok end,
        rename_fun: fn _from, _to -> :ok end,
        expand_fun: &Path.expand/1
      ],
      overrides
    )
  end

  describe "inspect_cli/1 and install/1 package-managed detection" do
    test "recognizes Homebrew symlink as already installed and never overwrites it" do
      test_pid = self()

      opts =
        base_opts(
          path_dirs: ["/opt/homebrew/bin", "/usr/bin"],
          lstat_fun: fn
            "/opt/homebrew/bin/minga" -> {:ok, stat(:symlink)}
            _other -> {:error, :enoent}
          end,
          read_link_fun: fn
            "/opt/homebrew/bin/minga" -> {:ok, "../Cellar/minga/0.5.0/bin/minga"}
          end,
          ln_s_fun: fn target, path ->
            send(test_pid, {:ln_s, target, path})
            :ok
          end,
          rm_fun: fn path ->
            send(test_pid, {:rm, path})
            :ok
          end
        )

      status = Installer.inspect_cli(opts)
      assert status == {:already_installed, "/opt/homebrew/bin/minga", :homebrew}
      assert Installer.status_note(status, opts) =~ "Homebrew"

      assert {:ok, {:already_installed, "/opt/homebrew/bin/minga", :homebrew}} =
               Installer.install(opts)

      refute_received {:ln_s, _, _}
      refute_received {:rm, _}
    end

    test "recognizes distro package-managed launcher symlink as already installed and never overwrites it" do
      test_pid = self()

      opts =
        base_opts(
          path_dirs: ["/usr/bin"],
          lstat_fun: fn
            "/usr/bin/minga" -> {:ok, stat(:symlink)}
            _other -> {:error, :enoent}
          end,
          read_link_fun: fn
            "/usr/bin/minga" -> {:ok, "../lib/minga/launchers/minga"}
          end,
          ln_s_fun: fn target, path ->
            send(test_pid, {:ln_s, target, path})
            :ok
          end
        )

      status = Installer.inspect_cli(opts)
      assert status == {:already_installed, "/usr/bin/minga", :package_manager}
      assert Installer.status_note(status, opts) =~ "package manager"

      assert {:ok, {:already_installed, "/usr/bin/minga", :package_manager}} =
               Installer.install(opts)

      refute_received {:ln_s, _, _}
    end
  end

  describe "owned symlink replacement and clean creation" do
    test "reports owned symlink pointing at current target as already installed" do
      opts =
        base_opts(
          lstat_fun: fn
            "/home/dev/.local/bin/minga" -> {:ok, stat(:symlink)}
            _other -> {:error, :enoent}
          end,
          read_link_fun: fn
            "/home/dev/.local/bin/minga" ->
              {:ok, "/Applications/Minga.app/Contents/Resources/bin/minga"}
          end
        )

      assert {:already_installed, "/home/dev/.local/bin/minga", :owned_symlink} =
               Installer.inspect_cli(opts)

      assert {:ok, {:already_installed, "/home/dev/.local/bin/minga", :owned_symlink}} =
               Installer.install(opts)
    end

    test "replaces outdated installer-owned symlink atomically" do
      test_pid = self()

      opts =
        base_opts(
          lstat_fun: fn
            "/home/dev/.local/bin/minga" -> {:ok, stat(:symlink)}
            _other -> {:error, :enoent}
          end,
          read_link_fun: fn
            "/home/dev/.local/bin/minga" ->
              {:ok, "/Applications/Minga.app/Contents/Resources/old-bin/minga"}
          end,
          ln_s_fun: fn target, path ->
            send(test_pid, {:ln_s, target, path})
            :ok
          end,
          rename_fun: fn from, to ->
            send(test_pid, {:rename, from, to})
            :ok
          end
        )

      assert {:owned_outdated, "/home/dev/.local/bin/minga", _old} = Installer.inspect_cli(opts)

      assert {:ok,
              {:replaced, "/home/dev/.local/bin/minga",
               "/Applications/Minga.app/Contents/Resources/bin/minga"}} =
               Installer.install(opts)

      assert_received {:ln_s, "/Applications/Minga.app/Contents/Resources/bin/minga", tmp_path}
      assert_received {:rename, ^tmp_path, "/home/dev/.local/bin/minga"}
    end

    test "cleans up temporary symlink when atomic rename fails" do
      test_pid = self()

      opts =
        base_opts(
          lstat_fun: fn
            "/home/dev/.local/bin/minga" -> {:ok, stat(:symlink)}
            _other -> {:error, :enoent}
          end,
          read_link_fun: fn
            "/home/dev/.local/bin/minga" ->
              {:ok, "/Applications/Minga.app/Contents/Resources/old-bin/minga"}
          end,
          rename_fun: fn _from, _to -> {:error, :eacces} end,
          rm_fun: fn path ->
            send(test_pid, {:rm_tmp, path})
            :ok
          end
        )

      assert {:error, {:permission_denied, "/home/dev/.local/bin/minga", :eacces} = err} =
               Installer.install(opts)

      assert Installer.format_error(err) =~ "eacces"
      assert_received {:rm_tmp, tmp_path}
      assert tmp_path =~ ".minga."
    end

    test "creates a new symlink cleanly when no conflicting binary exists and notes missing PATH dir" do
      test_pid = self()

      opts =
        base_opts(
          path_dirs: ["/usr/bin"],
          mkdir_p_fun: fn dir ->
            send(test_pid, {:mkdir_p, dir})
            :ok
          end,
          ln_s_fun: fn target, path ->
            send(test_pid, {:ln_s, target, path})
            :ok
          end
        )

      status = Installer.inspect_cli(opts)
      assert status == {:not_installed, "/home/dev/.local/bin/minga"}
      assert Installer.status_note(status, opts) =~ "PATH"

      assert {:ok,
              {:installed, "/home/dev/.local/bin/minga",
               "/Applications/Minga.app/Contents/Resources/bin/minga"}} =
               Installer.install(opts)

      assert_received {:mkdir_p, "/home/dev/.local/bin"}

      assert_received {:ln_s, "/Applications/Minga.app/Contents/Resources/bin/minga",
                       "/home/dev/.local/bin/minga"}
    end
  end

  describe "conflict and permission error handling" do
    test "refuses to overwrite an unrelated symlink or regular file" do
      symlink_opts =
        base_opts(
          lstat_fun: fn
            "/home/dev/.local/bin/minga" -> {:ok, stat(:symlink)}
            _other -> {:error, :enoent}
          end,
          read_link_fun: fn "/home/dev/.local/bin/minga" -> {:ok, "/opt/other/bin/minga"} end
        )

      assert {:error, {:conflict, "/home/dev/.local/bin/minga", _detail} = sym_err} =
               Installer.install(symlink_opts)

      assert Installer.format_error(sym_err) =~ "Remove or rename"

      file_opts =
        base_opts(
          lstat_fun: fn
            "/home/dev/.local/bin/minga" -> {:ok, stat(:regular)}
            _other -> {:error, :enoent}
          end
        )

      assert {:error, {:conflict, "/home/dev/.local/bin/minga", _detail} = file_err} =
               Installer.install(file_opts)

      assert Installer.format_error(file_err) =~ "unrelated file"
    end

    test "returns actionable EACCES error when install directory is not writable" do
      opts = base_opts(mkdir_p_fun: fn _dir -> {:error, :eacces} end)

      assert {:error, {:permission_denied, "/home/dev/.local/bin", :eacces} = err} =
               Installer.install(opts)

      msg = Installer.format_error(err)
      assert msg =~ "Permission denied"
      assert msg =~ "eacces"
      assert msg =~ "/home/dev/.local/bin"
    end

    test "returns actionable error when launcher target binary is missing" do
      opts = base_opts(target_path: nil)
      assert {:error, {:missing_target, ""} = err} = Installer.install(opts)
      assert Installer.format_error(err) =~ "launcher binary"
    end

    test "fails cleanly without creating a dangling symlink when target_path does not exist" do
      test_pid = self()

      opts =
        base_opts(
          target_path: "/missing/minga",
          stat_fun: fn "/missing/minga" -> {:error, :enoent} end,
          ln_s_fun: fn target, path ->
            send(test_pid, {:ln_s, target, path})
            :ok
          end
        )

      assert {:error, {:missing_target, "/missing/minga"} = err} = Installer.install(opts)
      assert Installer.format_error(err) =~ "/missing/minga"
      refute_received {:ln_s, _, _}
    end

    test "fails cleanly when target_path is not executable" do
      test_pid = self()

      opts =
        base_opts(
          target_path: "/opt/minga/bin/minga",
          stat_fun: fn "/opt/minga/bin/minga" ->
            {:ok, %File.Stat{type: :regular, mode: 0o100644}}
          end,
          ln_s_fun: fn target, path ->
            send(test_pid, {:ln_s, target, path})
            :ok
          end
        )

      assert {:error, {:not_executable, "/opt/minga/bin/minga"} = err} = Installer.install(opts)
      assert Installer.format_error(err) =~ "not executable"
      refute_received {:ln_s, _, _}
    end

    test "never replaces an outdated symlink outside the configured install_dir" do
      test_pid = self()

      opts =
        base_opts(
          install_dir: "/home/dev/.local/bin",
          path_dirs: ["/custom/bin", "/home/dev/.local/bin"],
          lstat_fun: fn
            "/custom/bin/minga" -> {:ok, stat(:symlink)}
            _other -> {:error, :enoent}
          end,
          read_link_fun: fn
            "/custom/bin/minga" ->
              {:ok, "/Applications/Minga.app/Contents/Resources/old-bin/minga"}
          end,
          rename_fun: fn from, to ->
            send(test_pid, {:rename, from, to})
            :ok
          end
        )

      assert {:conflict, "/custom/bin/minga", _detail} = Installer.inspect_cli(opts)
      assert {:error, {:conflict, "/custom/bin/minga", _detail}} = Installer.install(opts)
      refute_received {:rename, _, _}
    end

    test "discovers shipped launcher from release root_dir when MINGA_CLI_TARGET is unset" do
      test_pid = self()

      opts =
        base_opts(
          root_dir_fun: fn -> "/Applications/Minga.app/Contents/Resources/release" end,
          stat_fun: fn
            "/Applications/Minga.app/Contents/Resources/bin/minga" ->
              {:ok, %File.Stat{type: :regular, mode: 0o100755}}

            _other ->
              {:error, :enoent}
          end,
          ln_s_fun: fn target, path ->
            send(test_pid, {:ln_s, target, path})
            :ok
          end
        )
        |> Keyword.delete(:target_path)

      assert {:ok,
              {:installed, "/home/dev/.local/bin/minga",
               "/Applications/Minga.app/Contents/Resources/bin/minga"}} =
               Installer.install(opts)

      assert_received {:ln_s, "/Applications/Minga.app/Contents/Resources/bin/minga",
                       "/home/dev/.local/bin/minga"}
    end
  end
end
