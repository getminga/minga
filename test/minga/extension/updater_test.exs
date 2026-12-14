defmodule Minga.Extension.UpdaterTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.Git, as: ExtGit
  alias Minga.Extension.Registry, as: ExtRegistry

  setup do
    name = :"updater_test_registry_#{System.unique_integer([:positive])}"
    {:ok, _} = ExtRegistry.start_link(name: name)
    {:ok, registry: name}
  end

  describe "fetch_updates/2" do
    test "returns error when extension is not cloned" do
      name = :"uncached_ext_#{System.unique_integer([:positive])}"

      result =
        ExtGit.fetch_updates(name, %{
          url: "https://example.com/repo.git",
          branch: nil,
          ref: nil
        })

      assert {:error, msg} = result
      assert msg =~ "not cloned"
    end

    @tag :tmp_dir
    test "pinned ref extensions are always up to date", %{tmp_dir: _tmp_dir} do
      ext_name = :"pinned_test_#{System.unique_integer([:positive])}"
      dest = ExtGit.extension_path(ext_name)
      File.mkdir_p!(Path.join(dest, ".git"))
      on_exit(fn -> File.rm_rf!(dest) end)

      result =
        ExtGit.fetch_updates(ext_name, %{
          url: "https://example.com/repo.git",
          branch: nil,
          ref: "v1.0.0"
        })

      assert :up_to_date = result
    end
  end

  describe "registry entries" do
    test "path extensions have no update mechanism", %{registry: r} do
      ExtRegistry.register(r, :path_ext, "/tmp/ext", [])
      {:ok, entry} = ExtRegistry.get(r, :path_ext)
      assert Minga.Extension.Entry.source_type(entry) == :path
    end

    test "hex extensions track package and version", %{registry: r} do
      ExtRegistry.register_hex(r, :minga_tools, "minga_tools", version: "~> 1.0")
      {:ok, entry} = ExtRegistry.get(r, :minga_tools)
      assert {:hex, hex_opts} = entry.source
      assert hex_opts.package == "minga_tools"
    end

    test "git extensions track url and branch", %{registry: r} do
      ExtRegistry.register_git(r, :git_ext, "https://github.com/user/repo", branch: "develop")
      {:ok, entry} = ExtRegistry.get(r, :git_ext)
      assert {:git, git_opts} = entry.source
      assert git_opts.url == "https://github.com/user/repo"
      assert git_opts.branch == "develop"
    end
  end

  describe "check_all/1 and apply_accepted/2 for Hex extensions" do
    test "check_all/1 broadcasts available Hex update with old and new versions", %{registry: r} do
      Minga.Events.subscribe(:extension_updates_available)
      ExtRegistry.register_hex(r, :minga_snippets, "minga_snippets", version: "~> 0.3")

      hex_checker = fn "minga_snippets", _installed, "~> 0.3", _opts ->
        {:ok, %{installed_version: "0.3.0", latest_version: "0.3.2"}}
      end

      assert :ok = Minga.Extension.Updater.check_all(registry: r, hex_checker: hex_checker)

      assert_receive {:minga_event, :extension_updates_available,
                      %Minga.Extension.UpdatesAvailableEvent{
                        updates: [
                          %{
                            name: :minga_snippets,
                            source_type: :hex,
                            new_ref: "0.3.2",
                            pinned: false
                          }
                        ]
                      }}
    end

    test "check_all/1 does not report up to date when Hex check fails", %{registry: r} do
      Minga.Events.subscribe(:log_message)
      ExtRegistry.register_hex(r, :minga_snippets, "minga_snippets", [])

      hex_checker = fn _pkg, _installed, _req, _opts -> {:error, "timeout"} end

      assert :ok = Minga.Extension.Updater.check_all(registry: r, hex_checker: hex_checker)

      assert_receive {:minga_event, :log_message,
                      %Minga.Events.LogMessageEvent{
                        text: "Extension update check failed: minga_snippets: timeout",
                        level: :warning
                      }}
    end

    test "apply_accepted/2 stages accepted Hex updates and broadcasts restart required", %{
      registry: r
    } do
      Minga.Events.subscribe(:extension_restart_required)
      Minga.Events.subscribe(:log_message)

      ExtRegistry.register_hex(r, :minga_snippets, "minga_snippets", version: "~> 0.3")

      ms = %Minga.Mode.ExtensionConfirmState{
        updates: [
          %{
            name: :minga_snippets,
            source_type: :hex,
            old_ref: "0.3.0",
            new_ref: "0.3.2",
            commit_count: 0,
            branch: nil,
            pinned: false
          }
        ],
        accepted: [0]
      }

      reinstaller = fn _reg, _opts -> :ok end

      assert :ok =
               Minga.Extension.Updater.apply_accepted(ms,
                 registry: r,
                 hex_reinstaller: reinstaller
               )

      assert_receive {:minga_event, :extension_restart_required,
                      %Minga.Events.ExtensionRestartRequiredEvent{
                        extension: :minga_snippets,
                        reason: :updated,
                        old_ref: "0.3.0",
                        new_ref: "0.3.2"
                      }}

      assert_receive {:minga_event, :log_message,
                      %Minga.Events.LogMessageEvent{
                        text: msg,
                        level: :info
                      }}

      assert msg =~ "minga_snippets: staged 0.3.0 -> 0.3.2; restart Minga to activate"
    end
  end
end
